import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/media_cache.dart' show openForTest;
import 'package:test/test.dart';

import 'disk_test_support.dart';
import 'http_test_support.dart';

void main() {
  late TestServer server;
  late Directory directory;
  late DiskLayout layout;
  late DateTime now;
  setUp(() async {
    server = await TestServer.start();
    directory = await sandbox();
    layout = DiskLayout(directory);
    now = DateTime.utc(2026, 1, 1);
  });

  Future<MediaCache> open({
    int memory = 4000,
    int disk = 10000,
    int limit = 100,
    int retries = 0,
    int slots = 4,
    Duration response = const Duration(seconds: 5),
  }) async {
    final cache = await openForTest(
      directory: directory,
      config: CacheConfig(
        maxMemoryBytes: memory,
        maxDiskBytes: disk,
        maxDownloadBytes: limit,
        maxRetries: retries,
        maxConcurrentDownloads: slots,
        responseTimeout: response,
        ttl: const Duration(hours: 1),
      ),
      retryDelay: const Duration(milliseconds: 1),
      clock: () => now,
    ).soon;
    addTearDown(() => cache.close().soon);
    return cache;
  }

  /// Holds every response until [release] is completed.
  Completer<void> hold({List<int> body = const [1, 2, 3], int status = 200}) {
    final release = Completer<void>();
    server.handle = (request) async {
      await release.future;
      await reply(request, body, status: status);
    };
    return release;
  }

  Uint8List bytes(List<int> values) => Uint8List.fromList(values);

  Future<void> arrived(int count) =>
      eventually(() => server.requests.length == count);

  final cancelled = throwsA(isA<CacheCancelledException>());
  final closedError = throwsA(isA<CacheClosedException>());

  /// Nothing half written is ever left behind.
  void expectNoTemporaryFiles() => expect(names(layout.temp), isEmpty);

  group('fetching', () {
    test('works through the public opener', () async {
      final cache = await MediaCache.open(directory: directory).soon;
      addTearDown(() => cache.close().soon);
      expect((await cache.getOrFetch(server.url()).soon).bytes, [1, 2, 3]);
    });

    test('downloads once, then answers from memory and from disk', () async {
      var cache = await open();
      final first = await cache.getOrFetch(server.url()).soon;
      expect(first.bytes, [1, 2, 3]);
      expect(first.source, CacheSource.network);
      expect(first.isCached, isTrue);
      expect(first.storageError, isNull);
      expect(() => first.bytes[0] = 9, throwsUnsupportedError);

      final second = await cache.getOrFetch(server.url()).soon;
      expect((second.source, second.isCached), (CacheSource.memory, true));
      expect(await cache.getBytes('${server.url()}'), [1, 2, 3]);

      await cache.close().soon;
      cache = await open();
      final third = await cache.getOrFetch(server.url()).soon;
      expect((third.source, third.isCached), (CacheSource.disk, true));
      expect(server.requests, hasLength(1));
      expectNoTemporaryFiles();
    });

    test('shares one download among callers of a key', () async {
      final cache = await open();
      final release = hold();
      final calls = [
        for (var i = 0; i < 5; i++) cache.getOrFetch(server.url())
      ];
      await arrived(1);
      release.complete();
      for (final media in await Future.wait(calls).soon) {
        expect(media.bytes, [1, 2, 3]);
      }
      expect(server.requests, hasLength(1));
      expect(cache.stats.misses, 5);
    });

    test('runs downloads of different keys side by side', () async {
      final cache = await open();
      final release = hold();
      final calls = [
        cache.getOrFetch(server.url('/a')),
        cache.getOrFetch(server.url('/b')),
      ];
      await arrived(2);
      release.complete();
      await Future.wait(calls).soon;
    });

    test('lets the first URL win for a shared key', () async {
      final cache = await open();
      server.handle =
          (request) => reply(request, [request.uri.path == '/a' ? 1 : 2]);
      final first = cache.getOrFetch(server.url('/a'), key: 'k');
      final second = cache.getOrFetch(server.url('/b'), key: 'k');
      expect((await first.soon).bytes, [1]);
      expect((await second.soon).bytes, [1]);
      final third = await cache.getOrFetch(server.url('/b'), key: 'k').soon;
      expect(third.bytes, [1]);
      expect(server.requests, hasLength(1));
    });

    test('downloads again once an entry is stale', () async {
      final cache = await open(memory: 0);
      await cache.getOrFetch(server.url()).soon;
      now = now.add(const Duration(hours: 2));
      final again = await cache.getOrFetch(server.url()).soon;
      expect(again.source, CacheSource.network);
      expect(server.requests, hasLength(2));
    });

    test('keeps the headers given at the time of the call', () async {
      final cache = await open();
      final headers = {'x-key': 'one'};
      final call = cache.getOrFetch(server.url(), headers: headers);
      headers['x-key'] = 'two';
      await call.soon;
      expect(server.requests.single.headers.value('x-key'), 'one');
    });

    test('refuses a bad URL or key before doing anything', () async {
      final cache = await open();
      await expectLater(
          cache.getOrFetch(Uri.parse('file:///a')).soon, throwsArgumentError);
      await expectLater(
          cache.getOrFetch(server.url(), key: '').soon, throwsArgumentError);
      expect(server.requests, isEmpty);
    });
  });

  group('a failed download', () {
    for (final code in [404, 500]) {
      test('with status $code reaches every caller and is not cached',
          () async {
        final cache = await open();
        final release = hold(status: code);
        final calls = [
          for (var i = 0; i < 2; i++)
            expectLater(
                cache.getOrFetch(server.url()).soon,
                throwsA(isA<CacheHttpException>()
                    .having((e) => e.statusCode, 'status', code)))
        ];
        await arrived(1);
        release.complete();
        await Future.wait(calls);
        expect(await cache.getBytes('${server.url()}'), isNull);
        expect(cache.stats.diskEntries, 0);
        server.handle = (request) => reply(request, [4]);
        expect((await cache.getOrFetch(server.url()).soon).bytes, [4]);
      });
    }

    test('that cannot connect is a network error', () async {
      final cache = await open();
      await expectLater(cache.getOrFetch(await deadUrl()).soon,
          throwsA(isA<CacheNetworkException>()));
    });

    test('that times out stores nothing', () async {
      final cache = await open(response: const Duration(milliseconds: 200));
      final release = hold();
      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheTimeoutException>()));
      release.complete();
      expect(cache.stats.diskEntries, 0);
      expectNoTemporaryFiles();
    });

    for (final (name, response, error) in [
      (
        'too large',
        'transfer-encoding: chunked\r\n\r\n65\r\n${'x' * 101}\r\n',
        isA<CacheTooLargeException>()
      ),
      (
        'cut short',
        'content-length: 9\r\n\r\nabc',
        isA<CacheNetworkException>()
      ),
    ]) {
      test('that is $name stores nothing', () async {
        final cache = await open();
        final raw =
            await RawServer.start('HTTP/1.1 200 OK\r\n$response', hangUp: true);
        await expectLater(cache.getOrFetch(raw.url).soon, throwsA(error));
        expect(cache.stats.diskEntries, 0);
        expect(names(layout.data), isEmpty);
        expectNoTemporaryFiles();
      });
    }

    test('leaves content put while it ran', () async {
      final cache = await open();
      final release = hold(status: 500);
      final call = expectLater(cache.getOrFetch(server.url(), key: 'k').soon,
          throwsA(isA<CacheHttpException>()));
      await arrived(1);
      expect(await cache.put('k', bytes([7])).soon, WriteOutcome.stored);
      release.complete();
      await call;
      expect(await cache.getBytes('k'), [7]);
    });
  });

  group('changing a key while it downloads', () {
    for (final (name, change, left) in [
      ('put', (MediaCache c) => c.put('k', Uint8List.fromList([7])), [7]),
      ('remove', (MediaCache c) => c.remove('k'), null),
      ('clear', (MediaCache c) => c.clear(), null),
    ]) {
      test('by $name keeps the download out of the cache', () async {
        final cache = await open();
        final release = hold();
        final waiting = cache.getOrFetch(server.url(), key: 'k');
        await arrived(1);
        await change(cache).soon;
        release.complete();
        final media = await waiting.soon;
        expect(media.bytes, [1, 2, 3]);
        expect(media.isCached, isFalse);
        expect(await cache.getBytes('k'), left);
      });
    }
  });

  group('when content cannot be stored', () {
    test('a full disk evicts to make room', () async {
      final cache = await open(disk: 4);
      await cache.put('other', bytes([1, 2])).soon;
      final media = await cache.getOrFetch(server.url()).soon;
      expect(media.bytes, [1, 2, 3]);
      expect(media.isCached, isTrue);
      expect(cache.stats.diskEvictions, 1);
      expect((cache.stats.diskEntries, cache.stats.diskBytes), (1, 3));
    });

    test('content over the disk capacity is returned', () async {
      final cache = await open(disk: 2);
      final media = await cache.getOrFetch(server.url()).soon;
      expect((media.bytes.length, media.isCached), (3, false));
      expect(await cache.prefetch(server.url()).soon, isFalse);
    });

    test('content too large for memory is still cached on disk', () async {
      final cache = await open(memory: 8);
      expect((await cache.getOrFetch(server.url()).soon).isCached, isTrue);
      final again = await cache.getOrFetch(server.url()).soon;
      expect(again.source, CacheSource.disk);
    });

    test('a disk failure is reported, and thrown by prefetch', () async {
      final cache = await open();
      await layout.data.delete(recursive: true);
      await File(layout.data.path).create();
      final media = await cache.getOrFetch(server.url()).soon;
      expect(media.bytes, [1, 2, 3]);
      expect(media.isCached, isFalse);
      expect(media.storageError, isNotNull);
      await expectLater(cache.prefetch(server.url()).soon,
          throwsA(isA<CacheStorageException>()));
    });
  });

  group('prefetch', () {
    test('caches content for a later call', () async {
      final cache = await open();
      expect(await cache.prefetch(server.url(), key: 'k').soon, isTrue);
      expect(await cache.getBytes('k'), [1, 2, 3]);
      expect(server.requests, hasLength(1));
    });

    test('shares its download and keeps it wanted', () async {
      final cache = await open();
      final release = hold();
      final token = CancelToken();
      final ahead = cache.prefetch(server.url());
      final caller = cache.getOrFetch(server.url(), cancel: token);
      final expectation = expectLater(caller.soon, cancelled);
      await arrived(1);
      token.cancel();
      await expectation;
      release.complete();
      expect(await ahead.soon, isTrue);
      expect(server.requests, hasLength(1));
    });

    test('throws what the download threw', () async {
      final cache = await open();
      server.handle = (request) => reply(request, [], status: 404);
      await expectLater(cache.prefetch(server.url()).soon,
          throwsA(isA<CacheHttpException>()));
    });
  });

  group('cancelling', () {
    test('one caller leaves the others and the download alone', () async {
      final cache = await open();
      final release = hold();
      final token = CancelToken();
      final leaving = cache.getOrFetch(server.url(), cancel: token);
      final staying = cache.getOrFetch(server.url());
      final expectation = expectLater(leaving.soon, cancelled);
      await arrived(1);
      token.cancel();
      token.cancel();
      // The answer does not wait for the network.
      await expectation;
      release.complete();
      expect((await staying.soon).isCached, isTrue);
      expect(server.requests, hasLength(1));
    });

    test('the last caller aborts the request', () async {
      final cache = await open();
      final raw = await RawServer.start(
          'HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nx');
      final token = CancelToken();
      final calls = [
        for (var i = 0; i < 2; i++)
          expectLater(cache.getOrFetch(raw.url, cancel: token).soon, cancelled)
      ];
      await eventually(() => raw.received == 1);
      token.cancel();
      await Future.wait(calls);
      await eventually(() => raw.closed == 1);
      expect(cache.stats.diskEntries, 0);
      expect(cache.stats.misses, 0);
      expectNoTemporaryFiles();
    });

    test('everyone lets a later call start a new download', () async {
      final cache = await open();
      final release = hold();
      final token = CancelToken();
      final expectation = expectLater(
          cache.getOrFetch(server.url(), cancel: token).soon, cancelled);
      await arrived(1);
      token.cancel();
      final later = cache.getOrFetch(server.url());
      await expectation;
      await arrived(2);
      release.complete();
      expect((await later.soon).bytes, [1, 2, 3]);
    });

    test('before the call sends nothing and reads nothing', () async {
      final cache = await open();
      await cache.getOrFetch(server.url()).soon;
      final token = CancelToken()..cancel();
      await expectLater(
          cache.getOrFetch(server.url(), cancel: token).soon, cancelled);
      await expectLater(
          cache.prefetch(server.url('/b'), cancel: token).soon, cancelled);
      expect(server.requests, hasLength(1));
    });

    test('after the answer does nothing', () async {
      final cache = await open();
      final token = CancelToken();
      final media = await cache.getOrFetch(server.url(), cancel: token).soon;
      token.cancel();
      expect(media.isCached, isTrue);
      expect(await cache.getBytes('${server.url()}'), isNotNull);
    });

    test('a queued download means it never starts', () async {
      final cache = await open(slots: 1);
      final release = hold();
      final first = cache.getOrFetch(server.url('/a'));
      await arrived(1);
      final token = CancelToken();
      final expectation = expectLater(
          cache.getOrFetch(server.url('/b'), cancel: token).soon, cancelled);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      token.cancel();
      await expectation;
      release.complete();
      await first.soon;
      await cache.getOrFetch(server.url('/c')).soon;
      expect([for (final r in server.requests) r.path], ['/a', '/c']);
    });
  });

  group('closing', () {
    test('fails waiting callers, aborts requests and releases everything',
        () async {
      final cache = await open(slots: 1);
      final raw = await RawServer.start(
          'HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nx');
      final calls = [
        expectLater(cache.getOrFetch(raw.url).soon, closedError),
        expectLater(cache.prefetch(raw.url).soon, closedError),
        // Still queued behind the first.
        expectLater(cache.getOrFetch(server.url()).soon, closedError),
      ];
      await eventually(() => raw.received == 1);
      await cache.close().soon;
      await Future.wait(calls);
      await eventually(() => raw.closed == 1);
      expect(server.requests, isEmpty);
      expectNoTemporaryFiles();
      expect((await open()).stats.diskEntries, 0);
    });

    test('drops the connections kept for reuse', () async {
      final cache = await open();
      await cache.getOrFetch(server.url()).soon;
      expect(server.connections, 1);
      await cache.close().soon;
      await eventually(() => server.connections == 0);
    });

    test('refuses later calls', () async {
      final cache = await open();
      await cache.close().soon;
      await cache.close().soon;
      await expectLater(cache.getOrFetch(server.url()).soon, closedError);
      await expectLater(cache.prefetch(server.url()).soon, closedError);
      await expectLater(cache.getBytes('k').soon, closedError);
      await expectLater(cache.put('k', bytes([1])).soon, closedError);
      await expectLater(cache.remove('k').soon, closedError);
      await expectLater(cache.clear().soon, closedError);
      await expectLater(cache.removeExpired().soon, closedError);
      expect(cache.stats.diskEntries, 0);
    });
  });

  group('callers in different error zones', () {
    Future<Object> inZone(Future<Object> Function() action) {
      final out = Completer<Object>();
      runZonedGuarded(() async {
        try {
          out.complete(await action());
        } catch (error) {
          out.complete(error);
        }
      }, (error, stack) => fail('uncaught: $error'));
      return out.future.soon;
    }

    test('all receive a shared failure and a shared success', () async {
      final cache = await open();
      var release = hold(status: 404);
      Future<Object> fetch() async =>
          (await cache.getOrFetch(server.url())).bytes;
      var calls = [inZone(fetch), inZone(fetch)];
      await arrived(1);
      release.complete();
      expect(await Future.wait(calls), everyElement(isA<CacheHttpException>()));

      release = hold();
      calls = [inZone(fetch), inZone(fetch)];
      await arrived(2);
      release.complete();
      expect(await Future.wait(calls), everyElement([1, 2, 3]));
    });

    test('can reuse one connection', () async {
      final cache = await open();
      for (final path in ['/a', '/b', '/c']) {
        expect(
            await inZone(
                () async => (await cache.getOrFetch(server.url(path))).bytes),
            [1, 2, 3]);
      }
    });
  });

  group('removing stale entries', () {
    test('frees disk space and leaves the rest', () async {
      final cache = await open();
      await cache.put('old', bytes([1, 2])).soon;
      now = now.add(const Duration(minutes: 40));
      await cache.put('new', bytes([3])).soon;
      now = now.add(const Duration(minutes: 30));
      expect(await cache.removeExpired().soon, 1);
      expect((cache.stats.diskEntries, cache.stats.diskBytes), (1, 1));
      expect(await cache.getBytes('new'), [3]);
      expect(await cache.removeExpired().soon, 0);
    });

    test('does not stop a running download from storing', () async {
      final cache = await open();
      final release = hold();
      final call = cache.getOrFetch(server.url());
      await arrived(1);
      await cache.removeExpired().soon;
      release.complete();
      expect((await call.soon).isCached, isTrue);
    });
  });
}
