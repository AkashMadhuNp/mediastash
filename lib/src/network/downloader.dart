import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import '../cache_config.dart';
import '../cache_exception.dart';
import '../cancel_token.dart';

/// Fetches one resource over HTTP into memory. It knows nothing about caching.
///
/// Only a complete, non-empty response with status 200 or 203 is returned.
/// Everything else throws a [CacheException], except a bad argument.
final class Downloader {
  /// Creates a downloader with the limits and timeouts of [config].
  Downloader(this.config, {this.retryDelay = const Duration(milliseconds: 500)})
      : _client = HttpClient()
          ..autoUncompress = false
          ..connectionTimeout = config.responseTimeout;

  /// The most redirects followed for one request.
  static const maxRedirects = 5;

  static const _redirects = {301, 302, 303, 307, 308};
  static const _retryStatuses = {408, 500, 502, 503, 504};

  /// Limits and timeouts.
  final CacheConfig config;

  /// The wait before the first retry. It doubles for each one after.
  final Duration retryDelay;

  final HttpClient _client;

  /// Where the client connects, sends and closes.
  ///
  /// Closing the client adds an error handler to each pending connection, and
  /// a future's error does not cross into another error zone: it is reported as
  /// unhandled instead. So both ends must be in one zone, whichever zones
  /// [fetch] and [close] are called from. Errors nothing handles go on to the
  /// zone this downloader was created in.
  final Zone _zone = Zone.current.fork(
    specification: ZoneSpecification(
      handleUncaughtError: (self, parent, zone, error, stack) =>
          parent.handleUncaughtError(zone, error, stack),
    ),
  );

  final Queue<Completer<void>> _queue = Queue();
  int _running = 0;

  /// Requests in progress.
  int get running => _running;

  /// Downloads waiting for a free slot.
  int get queued => _queue.length;

  /// Throws an [ArgumentError] if [url] cannot be downloaded.
  static void checkUrl(Uri url) {
    if (!_isHttp(url)) {
      // The URL itself is left out: it may carry a token.
      throw ArgumentError('must be an http or https URL with a host', 'url');
    }
  }

  static bool _isHttp(Uri url) =>
      (url.isScheme('http') || url.isScheme('https')) &&
      url.host.isNotEmpty &&
      url.port <= 65535;

  /// Refuses headers that would change how the request itself is framed.
  static void _checkHeaders(Map<String, String> headers) {
    for (final name in headers.keys) {
      final lower = name.toLowerCase();
      if (lower == 'content-length' || lower == 'transfer-encoding') {
        throw ArgumentError('cannot set $lower', 'headers');
      }
    }
  }

  /// The content at [url].
  ///
  /// [headers] are sent to the origin of [url] only: a redirect elsewhere
  /// drops all of them. Cancelling [abort] ends the request with
  /// [CacheCancelledException].
  ///
  /// [onProgress] is given the bytes received and the size, or null, when a
  /// body starts and after each chunk. A retry starts again from zero.
  /// [onReceived] is called once, as soon as a body has arrived complete;
  /// [abort] can no longer stop the request from then on.
  Future<Uint8List> fetch(
    Uri url, {
    Map<String, String> headers = const {},
    CancelToken? abort,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived,
  }) async {
    checkUrl(url);
    _checkHeaders(headers);
    final signal = abort ?? CancelToken();
    for (var attempt = 0;; attempt++) {
      // A slot for each attempt, so that a retry wait holds none.
      await _acquire(signal, url);
      try {
        return await _attempt(url, headers, signal, onProgress, onReceived);
      } on _Transient catch (failure) {
        if (attempt >= config.maxRetries) {
          Error.throwWithStackTrace(failure.error, failure.stack);
        }
      } finally {
        _release();
      }
      await _pause(retryDelay * (1 << attempt.clamp(0, 6)), signal, url);
    }
  }

  /// Closes every connection. Running requests fail.
  void close() => _zone.run(() => _client.close(force: true));

  Future<void> _acquire(CancelToken abort, Uri url) async {
    if (abort.isCancelled) throw CacheCancelledException(uri: url);
    if (_running < config.maxConcurrentDownloads) {
      _running++;
      return;
    }
    final turn = Completer<void>();
    _queue.add(turn);
    var aborted = false;
    final unlisten = abort.listen(() {
      // Too late once a slot was handed over.
      if (_queue.remove(turn)) {
        aborted = true;
        turn.complete();
      }
    });
    await turn.future;
    unlisten();
    if (aborted) throw CacheCancelledException(uri: url);
  }

  void _release() {
    if (_queue.isEmpty) {
      _running--;
    } else {
      // The slot passes to the next in line.
      _queue.removeFirst().complete();
    }
  }

  Future<void> _pause(Duration delay, CancelToken abort, Uri url) async {
    final done = Completer<void>();
    final timer = Timer(delay, done.complete);
    final unlisten = abort.listen(() {
      timer.cancel();
      if (!done.isCompleted) done.complete();
    });
    await done.future;
    unlisten();
    if (abort.isCancelled) throw CacheCancelledException(uri: url);
  }

  /// One try, following redirects.
  Future<Uint8List> _attempt(
    Uri url,
    Map<String, String> headers,
    CancelToken abort,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived,
  ) async {
    var target = url;
    var send = headers;
    for (var hop = 0;; hop++) {
      final response = await _request(target, send, abort, url);
      final status = response.statusCode;
      if (status == 200 || status == 203) {
        return _body(response, abort, url, onProgress, onReceived);
      }
      // Read as a list: value() throws if the header is repeated.
      final locations = response.headers[HttpHeaders.locationHeader];
      _drop(response);
      if (!_redirects.contains(status) || locations == null) {
        final error = CacheHttpException(status, uri: url);
        if (_retryStatuses.contains(status)) {
          throw _Transient(error, StackTrace.current);
        }
        throw error;
      }
      if (hop >= maxRedirects) {
        throw CacheNetworkException('Too many redirects', uri: url);
      }
      if (locations.length != 1) {
        throw CacheNetworkException('The redirect is not a valid URL',
            uri: url);
      }
      final next = resolveRedirect(target, locations.single, url);
      // Credentials meant for one origin must not reach another.
      if (next.origin != target.origin) send = const {};
      target = next;
    }
  }

  /// Where [location], sent by [from], leads. [url] is what was asked for.
  ///
  /// Public for tests.
  static Uri resolveRedirect(Uri from, String location, Uri url) {
    final Uri next;
    try {
      next = from.resolve(location);
    } on FormatException catch (error) {
      throw CacheNetworkException('The redirect is not a valid URL',
          uri: url, cause: error);
    }
    if (!_isHttp(next)) {
      throw CacheNetworkException('The redirect is not to an HTTP URL',
          uri: url);
    }
    if (from.isScheme('https') && !next.isScheme('https')) {
      throw CacheNetworkException('The redirect leaves HTTPS', uri: url);
    }
    return next;
  }

  /// Sends the request and waits for the response headers.
  Future<HttpClientResponse> _request(
    Uri target,
    Map<String, String> headers,
    CancelToken abort,
    Uri url,
  ) {
    if (abort.isCancelled) throw CacheCancelledException(uri: url);
    final result = Completer<HttpClientResponse>();
    HttpClientRequest? request;
    late final Timer timer;
    late final void Function() unlisten;
    var over = false;

    void finish() {
      over = true;
      timer.cancel();
      unlisten();
    }

    void fail(Object error, StackTrace stack) {
      if (over) return;
      finish();
      final pending = request;
      if (pending != null) _abort(pending);
      result.completeError(error, stack);
    }

    timer = Timer(config.responseTimeout, () {
      final error = CacheTimeoutException('The server did not respond',
          timeout: config.responseTimeout, uri: url);
      fail(_Transient(error, StackTrace.current), StackTrace.current);
    });
    unlisten = abort.listen(() {
      fail(CacheCancelledException(uri: url), StackTrace.current);
    });

    Future<void> send() async {
      try {
        final opened = await _client.getUrl(target);
        if (over) return _abort(opened);
        request = opened;
        opened.followRedirects = false;
        try {
          headers.forEach(opened.headers.set);
        } on FormatException {
          // Its text would quote the value.
          throw ArgumentError('holds an invalid name or value', 'headers');
        }
        // Compressed bodies are refused, so none is asked for.
        opened.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
        final response = await opened.close();
        if (over) return _drop(response);
        finish();
        result.complete(response);
      } on TlsException catch (error, stack) {
        // A bad certificate does not get better by trying again.
        fail(
            CacheNetworkException('The secure connection failed',
                uri: url, cause: error),
            stack);
      } on IOException catch (error, stack) {
        fail(_Transient.network(error, url, stack), stack);
      } catch (error, stack) {
        fail(error, stack);
      }
    }

    // The result belongs to the caller's zone and may be completed from any.
    unawaited(_zone.run(send));
    return result.future;
  }

  /// Reads the whole body, within the size and idle limits.
  Future<Uint8List> _body(
    HttpClientResponse response,
    CancelToken abort,
    Uri url,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived,
  ) {
    final limit = config.maxDownloadBytes;
    final encodings =
        response.headers[HttpHeaders.contentEncodingHeader] ?? const [];
    const uncompressed = {'', 'identity'};
    if (encodings.any((e) => !uncompressed.contains(e.trim().toLowerCase()))) {
      _drop(response);
      throw CacheNetworkException('The response is compressed', uri: url);
    }
    final announced = response.contentLength;
    if (announced > limit) {
      _drop(response);
      throw CacheTooLargeException(limit: limit, uri: url);
    }

    final total = announced < 0 ? null : announced;
    final result = Completer<Uint8List>();
    final buffer = BytesBuilder(copy: false);
    StreamSubscription<List<int>>? subscription;
    Timer? idle;
    void Function()? unlisten;
    var over = false;

    void finish() {
      over = true;
      idle?.cancel();
      unlisten?.call();
      // Not awaited: it may never complete on a broken connection.
      subscription?.cancel().ignore();
    }

    void fail(Object error, StackTrace stack) {
      if (over) return;
      finish();
      buffer.clear();
      result.completeError(error, stack);
    }

    void restartIdle() {
      idle?.cancel();
      idle = Timer(config.idleTimeout, () {
        final error = CacheTimeoutException('The server stopped sending',
            timeout: config.idleTimeout, uri: url);
        fail(_Transient(error, StackTrace.current), StackTrace.current);
      });
    }

    subscription = response.listen(
      (chunk) {
        if (over) return;
        if (chunk.length > limit - buffer.length) {
          return fail(CacheTooLargeException(limit: limit, uri: url),
              StackTrace.current);
        }
        buffer.add(chunk);
        restartIdle();
        onProgress?.call(buffer.length, total);
      },
      onError: (Object error, StackTrace stack) {
        fail(_Transient.network(error, url, stack), stack);
      },
      onDone: () {
        if (over) return;
        if (announced >= 0 && buffer.length != announced) {
          final error =
              CacheNetworkException('The response was cut short', uri: url);
          return fail(
              _Transient(error, StackTrace.current), StackTrace.current);
        }
        if (buffer.isEmpty) {
          return fail(
              CacheNetworkException('The server sent an empty response',
                  uri: url),
              StackTrace.current);
        }
        finish();
        // Here, not later: nothing can abort the request after finish().
        onReceived?.call();
        result.complete(buffer.takeBytes());
      },
      cancelOnError: true,
    );
    restartIdle();
    unlisten = abort.listen(() {
      fail(CacheCancelledException(uri: url), StackTrace.current);
    });
    if (!over) onProgress?.call(0, total);
    return result.future;
  }

  /// Abandons a response that will not be read, closing its connection.
  static void _drop(HttpClientResponse response) {
    response.listen(null, onError: (Object _) {}).cancel().ignore();
  }

  static void _abort(HttpClientRequest request) {
    // Aborting fails this future, which may have no other listener.
    request.done.ignore();
    request.abort();
  }
}

/// A failure that is worth another try.
final class _Transient implements Exception {
  _Transient(this.error, this.stack);

  _Transient.network(Object cause, Uri url, StackTrace stack)
      : this(
          CacheNetworkException('The request failed', uri: url, cause: cause),
          stack,
        );

  final CacheException error;
  final StackTrace stack;
}
