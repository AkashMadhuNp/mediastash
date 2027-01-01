import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:typed_data';

import '../cache_config.dart';
import '../cache_exception.dart';
import '../cancel_token.dart';
import 'resume.dart';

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

  /// Headers with which a caller takes over what [fetch] would do to resume.
  static const _conditions = {
    'range',
    'if-range',
    'if-match',
    'if-none-match',
    'if-modified-since',
    'if-unmodified-since',
  };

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
  /// [partial] claims the place where an unfinished body is kept. With one, a
  /// retry or a later call asks only for what is missing, if the server allows
  /// it. It is not used if [headers] hold a range or a condition.
  ///
  /// [onProgress] is given the bytes received and the size, or null, when a
  /// body starts and after each chunk. It starts from the bytes that were kept,
  /// and from zero when nothing was.
  /// [onReceived] is called once, as soon as a body has arrived complete;
  /// [abort] can no longer stop the request from then on.
  Future<Uint8List> fetch(
    Uri url, {
    Map<String, String> headers = const {},
    CancelToken? abort,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived,
    Future<PartialBody?> Function()? partial,
  }) async {
    checkUrl(url);
    _checkHeaders(headers);
    final signal = abort ?? CancelToken();
    final conditional =
        headers.keys.any((name) => _conditions.contains(name.toLowerCase()));
    final kept = partial == null || conditional ? null : await partial();
    try {
      return await _fetch(url, headers, signal, onProgress, onReceived, kept);
    } finally {
      // Awaited, so that what is kept is on disk and counted by the time the
      // download has failed. A caller that cancelled was answered already.
      await kept?.release();
    }
  }

  Future<Uint8List> _fetch(
    Uri url,
    Map<String, String> headers,
    CancelToken signal,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived,
    PartialBody? kept,
  ) async {
    for (var attempt = 0;; attempt++) {
      // A slot for each attempt, so that a retry wait holds none.
      await _acquire(signal, url);
      try {
        // Null when kept bytes turned out to be useless and were dropped.
        for (;;) {
          final body = await _attempt(
              url, headers, signal, onProgress, onReceived, kept,
              lastTry: attempt >= config.maxRetries);
          if (body != null) return body;
        }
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

  /// One try, following redirects. It asks for the rest of what is [kept], if
  /// anything is, and returns null if that cannot be joined to what the server
  /// has, having dropped it.
  Future<Uint8List?> _attempt(
    Uri url,
    Map<String, String> headers,
    CancelToken abort,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived,
    PartialBody? kept, {
    required bool lastTry,
    bool ranged = true,
  }) async {
    var target = url;
    var send = headers;
    // Or an earlier try's bytes, still being written, would be missed.
    await kept?.settle();
    final offset = ranged ? kept?.length ?? 0 : 0;
    final version = offset > 0 ? kept!.validators : null;
    final range = version == null
        ? const <String, String>{}
        : {
            HttpHeaders.rangeHeader: 'bytes=$offset-',
            HttpHeaders.ifRangeHeader: version.ifRange,
          };
    for (var hop = 0;; hop++) {
      final HttpClientResponse response;
      try {
        response = await _request(target, {...send, ...range}, abort, url);
      } on _Transient catch (failure) {
        // A server or proxy may hang up on a range, or never answer it, rather
        // than refuse it.
        final error = failure.error;
        final hungUp =
            error is CacheNetworkException && error.cause is HttpException;
        if (version == null ||
            !lastTry ||
            !(hungUp || error is CacheTimeoutException)) {
          rethrow;
        }
        return _attempt(url, headers, abort, onProgress, onReceived, kept,
            lastTry: lastTry, ranged: false);
      }
      final status = response.statusCode;
      if (version != null && (status == 206 || status == 416)) {
        try {
          return await _rest(response, version, kept!, offset, abort, url,
              onProgress, onReceived);
        } on _Transient {
          // Headers and then nothing is a server not answering the range too.
          await kept!.settle();
          if (!lastTry || kept.length > offset) rethrow;
          return _attempt(url, headers, abort, onProgress, onReceived, kept,
              lastTry: lastTry, ranged: false);
        }
      }
      if (version != null && status == 412) {
        _drop(response);
        await kept!.discard();
        return null;
      }
      if (status == 200 || status == 203) {
        final held = await _keep(response, status, kept);
        if (abort.isCancelled) {
          _drop(response);
          throw CacheCancelledException(uri: url);
        }
        // A kept size stands in for one this answer does not announce.
        return _body(response, abort, url, onProgress, onReceived,
            kept: kept,
            held: held,
            size: held > 0 && response.contentLength < 0 ? kept!.total : null);
      }
      // Read as a list: value() throws if the header is repeated.
      final locations = response.headers[HttpHeaders.locationHeader];
      _drop(response);
      final gone = status == 404 || status == 410;
      if (gone) await kept?.discard();
      if (!_redirects.contains(status) || locations == null) {
        // The range may be what is refused, so the whole is asked for before
        // giving up. What is kept stays until a whole answer replaces it.
        if (version != null &&
            !gone &&
            (lastTry || !_retryStatuses.contains(status))) {
          return _attempt(url, headers, abort, onProgress, onReceived, kept,
              lastTry: lastTry, ranged: false);
        }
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

  /// Sets up keeping the body of a whole response. Returns how many of its
  /// first bytes are kept already: what was kept stays if this is the version it
  /// was taken from, or this answer could be cut short and lose it. Otherwise it
  /// is dropped.
  Future<int> _keep(
      HttpClientResponse response, int status, PartialBody? kept) async {
    if (kept == null) return 0;
    final accepts =
        response.headers[HttpHeaders.acceptRangesHeader] ?? const [];
    final announced = response.contentLength;
    final version = Validators.of(response.headers);
    if (status != 200 ||
        version == null ||
        accepts.any((value) => value.trim().toLowerCase() == 'none') ||
        announced > config.maxDownloadBytes ||
        _isCompressed(response)) {
      await kept.discard();
      return 0;
    }
    final held = kept.length;
    final recorded = kept.total;
    final total = announced < 0 ? recorded : announced;
    if (held > 0 &&
        kept.validators!.matches(response.headers) &&
        (recorded == null || total == recorded) &&
        (total == null || total >= held)) {
      await kept.resume(total);
      return held;
    }
    await kept.begin(version, announced < 0 ? null : announced);
    return 0;
  }

  /// The answer to a request for the rest of the kept bytes. Null if it cannot
  /// be joined to them, after dropping them.
  Future<Uint8List?> _rest(
    HttpClientResponse response,
    Validators version,
    PartialBody kept,
    int offset,
    CancelToken abort,
    Uri url,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived,
  ) async {
    Future<Null> restart() async {
      _drop(response);
      await kept.discard();
      return null;
    }

    final range = ContentRange.of(response.headers);
    final recorded = kept.total;
    if (range == null ||
        (recorded != null && range.total != recorded) ||
        range.total > config.maxDownloadBytes ||
        !version.matches(response.headers)) {
      return restart();
    }
    if (response.statusCode == 416) {
      // Everything had arrived, and only storing it was left to do.
      if (range.first != null || range.total != offset) return restart();
      _drop(response);
      final bytes = await kept.read();
      await kept.discard();
      if (bytes == null) return null;
      if (abort.isCancelled) throw CacheCancelledException(uri: url);
      onProgress?.call(bytes.length, bytes.length);
      onReceived?.call();
      return bytes;
    }
    final announced = response.contentLength;
    if (range.first != offset ||
        range.last != range.total - 1 ||
        (announced >= 0 && announced != range.total - offset) ||
        _isCompressed(response)) {
      return restart();
    }
    final prefix = await kept.read();
    if (prefix == null || prefix.length != offset) return restart();
    await kept.resume(range.total);
    if (abort.isCancelled) {
      _drop(response);
      throw CacheCancelledException(uri: url);
    }
    return _body(response, abort, url, onProgress, onReceived,
        kept: kept, prefix: prefix, size: range.total);
  }

  static bool _isCompressed(HttpClientResponse response) {
    const uncompressed = {'', 'identity'};
    final encodings =
        response.headers[HttpHeaders.contentEncodingHeader] ?? const [];
    return encodings.any((e) => !uncompressed.contains(e.trim().toLowerCase()));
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

  /// Reads the whole body, within the size and idle limits. It follows [prefix]
  /// in a content [size] long, when it is the rest of an earlier one. The first
  /// [held] bytes it brings are kept already.
  Future<Uint8List> _body(
    HttpClientResponse response,
    CancelToken abort,
    Uri url,
    void Function(int received, int? total)? onProgress,
    void Function()? onReceived, {
    PartialBody? kept,
    Uint8List? prefix,
    int? size,
    int held = 0,
  }) {
    final limit = config.maxDownloadBytes;
    if (_isCompressed(response)) {
      _drop(response);
      throw CacheNetworkException('The response is compressed', uri: url);
    }
    final announced = size ?? response.contentLength;
    if (announced > limit) {
      _drop(response);
      throw CacheTooLargeException(limit: limit, uri: url);
    }

    final total = announced < 0 ? null : announced;
    final result = Completer<Uint8List>();
    final buffer = BytesBuilder(copy: false);
    if (prefix != null) buffer.add(prefix);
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
          unawaited(kept?.discard());
          return fail(CacheTooLargeException(limit: limit, uri: url),
              StackTrace.current);
        }
        // Only a range can be longer than announced; dart:io sees to the rest.
        if (size != null && chunk.length > size - buffer.length) {
          unawaited(kept?.discard());
          return fail(
              CacheNetworkException('The response is too long', uri: url),
              StackTrace.current);
        }
        final before = buffer.length;
        buffer.add(chunk);
        if (buffer.length > held) {
          kept?.add(before >= held ? chunk : chunk.sublist(held - before));
        }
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
        final bytes = buffer.takeBytes();
        // Dropped before the content is stored, so it is not counted twice.
        kept == null
            ? result.complete(bytes)
            : kept
                .discard()
                .whenComplete(() => result.complete(bytes))
                .ignore();
      },
      cancelOnError: true,
    );
    restartIdle();
    unlisten = abort.listen(() {
      fail(CacheCancelledException(uri: url), StackTrace.current);
    });
    if (!over) onProgress?.call(prefix?.length ?? 0, total);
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
