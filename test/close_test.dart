import 'dart:async';
import 'dart:io';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/media_cache.dart' show openForTest;
import 'package:mediastash/src/network/downloader.dart';
import 'package:test/test.dart';

import 'disk_test_support.dart';
import 'http_test_support.dart';

/// Stands in for the socket layer, so that a connection stays pending until
/// the test fails it or the client cancels it.
///
/// It applies to whatever is opened inside [run].
final class PendingConnects {
  final List<Completer<Socket>> _sockets = [];
  final Map<int, Completer<void>> _waiters = {};

  /// Connections asked for.
  int get started => _sockets.length;

  /// Connections the client cancelled.
  int cancelled = 0;

  /// If set, called for each new connection, with its number from zero.
  void Function(int number)? onConnect;

  Future<T> run<T>(Future<T> Function() body) =>
      IOOverrides.runZoned(body, socketStartConnect: _connect);

  Future<ConnectionTask<Socket>> _connect(
    dynamic host,
    int port, {
    dynamic sourceAddress,
    int sourcePort = 0,
  }) {
    final socket = Completer<Socket>();
    final number = _sockets.length;
    _sockets.add(socket);
    onConnect?.call(number);
    _waiters.remove(number)?.complete();
    return Future.value(ConnectionTask.fromSocket(socket.future, () {
      if (socket.isCompleted) return;
      cancelled++;
      // What dart:io completes a cancelled connection with.
      socket
          .completeError(const SocketException('Connection attempt cancelled'));
    }));
  }

  void refuse(int number) => _sockets[number]
      .completeError(const SocketException('Connection refused'));

  /// Waits until the client is waiting for connection [number].
  Future<void> pending([int number = 0]) async {
    if (_sockets.length <= number) {
      await (_waiters[number] ??= Completer<void>()).future.soon;
    }
    // dart:io takes note of the connection in microtasks, which all run before
    // this does.
    await Future<void>.delayed(Duration.zero);
  }
}

/// An error zone of its own, as an application might run a download in.
final class Guarded {
  /// Errors nothing handled.
  final List<Object> unhandled = [];

  /// What [start] came to, the value or the error, listened to inside the zone.
  Future<Object?> run<T>(Future<T> Function() start) {
    final outcome = Completer<Object?>();
    runZonedGuarded(() {
      start().then<void>(outcome.complete, onError: outcome.complete);
    }, (error, stack) => unhandled.add(error));
    return outcome.future;
  }
}

/// Lets anything already on its way arrive.
Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 50));

final url = Uri.parse('http://127.0.0.1:9/a');

void main() {
  late Directory directory;
  late PendingConnects connects;
  late Guarded guarded;

  setUp(() async {
    directory = await sandbox();
    connects = PendingConnects();
    guarded = Guarded();
  });

  Future<MediaCache> open({
    int retries = 0,
    Duration retryDelay = const Duration(milliseconds: 1),
  }) async {
    final cache = await openForTest(
      directory: directory,
      config: CacheConfig(maxRetries: retries, responseTimeout: hangLimit),
      retryDelay: retryDelay,
    ).soon;
    addTearDown(() => cache.close().soon);
    return cache;
  }

  group('close while connecting', () {
    test('fails the caller and leaves no unhandled error', () async {
      await connects.run(() async {
        final cache = await open();
        final outcome = guarded.run(() => cache.getOrFetch(url));
        await connects.pending();

        await cache.close().soon;

        expect(await outcome.soon, isA<CacheClosedException>());
        await settle();
        expect(connects.cancelled, 1);
        expect(guarded.unhandled, isEmpty);
      });
    });

    test('from another zone than the download started in', () async {
      await connects.run(() async {
        final cache = await open();
        final outcome = cache
            .getOrFetch(url)
            .then<Object>((media) => media, onError: (Object e) => e);
        await connects.pending();

        await guarded.run(cache.close).soon;

        expect(await outcome.soon, isA<CacheClosedException>());
        await settle();
        expect(connects.cancelled, 1);
        expect(guarded.unhandled, isEmpty);
      });
    });

    test('after the only caller has cancelled', () async {
      await connects.run(() async {
        final cache = await open();
        final cancel = CancelToken();
        final outcome =
            guarded.run(() => cache.getOrFetch(url, cancel: cancel));
        await connects.pending();
        cancel.cancel();
        expect(await outcome.soon, isA<CacheCancelledException>());

        await cache.close().soon;

        await settle();
        expect(connects.cancelled, 1);
        expect(guarded.unhandled, isEmpty);
      });
    });

    test('tells every caller sharing the request', () async {
      await connects.run(() async {
        final cache = await open();
        final other = Guarded();
        final fetched = guarded.run(() => cache.getOrFetch(url));
        final prefetched = other.run(() => cache.prefetch(url));
        late DownloadTask task;
        final downloaded =
            guarded.run(() => (task = cache.download(url)).result);
        await connects.pending();

        await cache.close().soon;

        for (final outcome in [fetched, prefetched, downloaded]) {
          expect(await outcome.soon, isA<CacheClosedException>());
        }
        expect(task.state, DownloadState.failed);
        await settle();
        expect(connects.started, 1);
        expect(connects.cancelled, 1);
        expect([...guarded.unhandled, ...other.unhandled], isEmpty);
      });
    });

    test('during a retry', () async {
      await connects.run(() async {
        final cache = await open(retries: 2);
        final outcome = guarded.run(() => cache.getOrFetch(url));
        await connects.pending();
        connects.refuse(0);
        await connects.pending(1);

        await cache.close().soon;

        expect(await outcome.soon, isA<CacheClosedException>());
        await settle();
        expect(connects.started, 2);
        expect(connects.cancelled, 1);
        expect(guarded.unhandled, isEmpty);
      });
    });

    test('during a TLS handshake, with real sockets', () async {
      // A server that takes the connection and never answers the handshake.
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      Socket? accepted;
      var greeted = false;
      server.listen((socket) {
        accepted = socket;
        socket.listen((_) => greeted = true, onError: (Object _) {});
        socket.done.ignore();
      });
      addTearDown(() => accepted?.destroy());
      final cache = await open();
      final outcome = guarded.run(() =>
          cache.getOrFetch(Uri.parse('https://127.0.0.1:${server.port}/a')));
      await eventually(() => greeted);

      await cache.close().soon;
      expect(await outcome.soon, isA<CacheClosedException>());

      // The handshake, which dart:io cannot cancel, now fails.
      accepted!.destroy();
      await settle();
      expect(guarded.unhandled, isEmpty);
    });

    test('releases every download slot', () async {
      await connects.run(() async {
        final downloader = Downloader(CacheConfig(maxConcurrentDownloads: 1));
        final abort = CancelToken();
        final first = guarded.run(() => downloader.fetch(url, abort: abort));
        final second = guarded.run(() => downloader.fetch(url, abort: abort));
        await connects.pending();
        expect((downloader.running, downloader.queued), (1, 1));

        // The order MediaCache.close works in.
        abort.cancel();
        downloader.close();

        expect(await first.soon, isA<CacheCancelledException>());
        expect(await second.soon, isA<CacheCancelledException>());
        await settle();
        expect((downloader.running, downloader.queued), (0, 0));
        expect(connects.started, 1);
        expect(connects.cancelled, 1);
        expect(guarded.unhandled, isEmpty);
      });
    });
  });

  group('close at other moments', () {
    test('before a connection is asked for', () async {
      await connects.run(() async {
        final cache = await open();
        final outcome = guarded.run(() => cache.getOrFetch(url));

        await cache.close().soon;

        expect(await outcome.soon, isA<CacheClosedException>());
        await settle();
        expect(connects.started, 0);
        expect(guarded.unhandled, isEmpty);
      });
    });

    test('while waiting for the response headers', () async {
      final server = await RawServer.start('');
      final cache = await open();
      final outcome = guarded.run(() => cache.getOrFetch(server.url));
      await eventually(() => server.received == 1);

      await cache.close().soon;

      expect(await outcome.soon, isA<CacheClosedException>());
      await eventually(() => server.closed == 1);
      await settle();
      expect(guarded.unhandled, isEmpty);
    });

    test('while the response is streaming', () async {
      final server = await RawServer.start(
          'HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nabc');
      final cache = await open();
      late DownloadTask task;
      final outcome =
          guarded.run(() => (task = cache.download(server.url)).result);
      await eventually(() => task.progress.receivedBytes == 3);

      await cache.close().soon;

      expect(await outcome.soon, isA<CacheClosedException>());
      await eventually(() => server.closed == 1);
      await settle();
      expect(guarded.unhandled, isEmpty);
    });

    test('while waiting to retry', () async {
      final server = await TestServer.start();
      server.handle = (request) => reply(request, [1], status: 503);
      final cache =
          await open(retries: 2, retryDelay: const Duration(minutes: 1));
      final outcome = guarded.run(() => cache.getOrFetch(server.url()));
      await eventually(() => server.requests.length == 1);
      // The response is back at the client and the wait has begun.
      await settle();

      await cache.close().soon;

      expect(await outcome.soon, isA<CacheClosedException>());
      await settle();
      expect(server.requests, hasLength(1));
      expect(guarded.unhandled, isEmpty);
    });

    test('with nothing running, and again', () async {
      await connects.run(() async {
        final cache = await open();
        await guarded.run(cache.close).soon;
        await cache.close().soon;
        await guarded.run(cache.close).soon;
        await settle();
        expect(connects.started, 0);
        expect(guarded.unhandled, isEmpty);
      });
    });

    test('repeatedly while connecting', () async {
      await connects.run(() async {
        final cache = await open();
        final outcome = guarded.run(() => cache.getOrFetch(url));
        await connects.pending();

        await Future.wait([cache.close(), cache.close()]).soon;
        await cache.close().soon;

        expect(await outcome.soon, isA<CacheClosedException>());
        await settle();
        expect(connects.cancelled, 1);
        expect(guarded.unhandled, isEmpty);
      });
    });
  });

  group('errors that are not from closing', () {
    test('a refused connection still reaches the caller', () async {
      await connects.run(() async {
        final cache = await open();
        final outcome = guarded.run(() => cache.getOrFetch(url));
        await connects.pending();

        connects.refuse(0);

        final error = await outcome.soon;
        expect(
            error,
            isA<CacheNetworkException>()
                .having((e) => e.cause, 'cause', isA<SocketException>()));
        await settle();
        expect(guarded.unhandled, isEmpty);
      });
    });

    test('a stray error goes to the zone that opened the cache', () async {
      await connects.run(() async {
        final opener = Guarded();
        late MediaCache cache;
        await opener.run(() async => cache = await open()).soon;
        connects.onConnect =
            (_) => scheduleMicrotask(() => throw StateError('stray'));
        final outcome = guarded.run(() => cache.getOrFetch(url));
        await connects.pending();

        await cache.close().soon;

        expect(await outcome.soon, isA<CacheClosedException>());
        await settle();
        expect(opener.unhandled, [isA<StateError>()]);
        expect(guarded.unhandled, isEmpty);
      });
    });
  });
}
