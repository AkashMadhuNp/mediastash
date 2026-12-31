import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/disk/disk_cache.dart';
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/download_task.dart';
import 'package:mediastash/src/internal/progress_feed.dart';
import 'package:mediastash/src/media_cache.dart'
    show openForTest, tieredForTest;
import 'package:test/test.dart';

import 'disk_test_support.dart';
import 'http_test_support.dart';

void main() {
  late TestServer server;
  late Directory directory;
  late DiskLayout layout;
  setUp(() async {
    server = await TestServer.start();
    directory = await sandbox();
    layout = DiskLayout(directory);
  });

  Future<MediaCache> open({
    int limit = 1000,
    int retries = 0,
    int slots = 4,
    Duration retryDelay = const Duration(milliseconds: 1),
  }) async {
    final cache = await openForTest(
      directory: directory,
      config: CacheConfig(
        maxDownloadBytes: limit,
        maxRetries: retries,
        maxConcurrentDownloads: slots,
        responseTimeout: hangLimit,
        idleTimeout: hangLimit,
      ),
      retryDelay: retryDelay,
    ).soon;
    addTearDown(() => cache.close().soon);
    return cache;
  }

  /// Answers with a body sent one part at a time, as the test adds them.
  /// Closing it ends the body. Without [length] the response is chunked.
  StreamController<List<int>> parts({int? length}) {
    final body = StreamController<List<int>>();
    server.handle = (request) async {
      final response = request.response..bufferOutput = false;
      if (length != null) response.contentLength = length;
      await for (final part in body.stream) {
        response.add(part);
        await response.flush();
      }
      await response.close();
    };
    addTearDown(() {
      if (!body.isClosed) unawaited(body.close());
    });
    return body;
  }

  List<int> filled(int length) => List.filled(length, 5);

  Uint8List bytes(List<int> values) => Uint8List.fromList(values);

  Future<void> received(DownloadTask task, int count) =>
      eventually(() => task.progress.receivedBytes == count);

  Future<void> arrived(int count) =>
      eventually(() => server.requests.length == count);

  final cancelledError = throwsA(isA<CacheCancelledException>());

  /// Nothing of the download is on disk.
  void expectNothingStored(MediaCache cache) {
    expect(cache.stats.diskEntries, 0);
    expect(names(layout.data), isEmpty);
    expect(names(layout.temp), isEmpty);
  }

  Future<RawServer> stalled([String response = '']) =>
      RawServer.start(response);

  const partial = 'HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nx';

  group('progress', () {
    test('of a known size is determinate and ends at all of it', () async {
      final cache = await open();
      final body = parts(length: 10);
      final task = cache.download(server.url());
      final seen = task.progressUpdates.toList();
      expect(task.state, DownloadState.pending);
      expect(task.progress.isDeterminate, isFalse);
      expect(task.progress.percent, isNull);

      body.add(filled(4));
      await received(task, 4);
      expect(task.state, DownloadState.downloading);
      expect(task.progress.totalBytes, 10);
      expect(task.progress.fraction, 0.4);
      expect(task.progress.percent, 40);
      body.add(filled(6));
      unawaited(body.close());

      final media = await task.result.soon;
      expect(media.bytes, hasLength(10));
      expect(media.isCached, isTrue);
      expect(media.source, CacheSource.network);
      expect(task.state, DownloadState.completed);
      final events = await seen.soon;
      expect(events.first, const DownloadProgress(0, null));
      expect(events.last, const DownloadProgress(10, 10));
      expect(events.last.percent, 100);
      final counts = [for (final e in events) e.receivedBytes];
      expect(counts, [...counts]..sort());
    });

    test('of a chunked response has no size until it is complete', () async {
      final cache = await open(limit: 200 * 1024);
      final body = parts();
      final task = cache.download(server.url());
      final seen = task.progressUpdates.toList();
      body.add(filled(70 * 1024));
      // Published in steps, so it may trail what has arrived.
      await eventually(
          () => task.progress.receivedBytes >= ProgressFeed.unknownStep);
      expect(task.progress.isDeterminate, isFalse);
      expect(task.progress.fraction, isNull);
      body.add(filled(10));
      unawaited(body.close());
      await task.result.soon;
      expect(task.progress,
          const DownloadProgress(70 * 1024 + 10, 70 * 1024 + 10));
      expect((await seen.soon).last, task.progress);
    });

    test('of a cached entry is complete without a request', () async {
      final cache = await open();
      await cache.getOrFetch(server.url()).soon;
      final task = cache.download(server.url());
      final media = await task.result.soon;
      expect(media.source, CacheSource.memory);
      expect(task.state, DownloadState.completed);
      expect(task.progress, const DownloadProgress(3, 3));
      // A late listener gets where it ended.
      expect(await task.progressUpdates.toList().soon, [task.progress]);
      expect(server.requests, hasLength(1));
    });

    test('starts again when a request is retried', () async {
      final cache = await open(retries: 1);
      final cut = Completer<void>();
      server.handle = (request) async {
        if (server.requests.length > 1) return reply(request, filled(10));
        request.response.contentLength = 10;
        final socket = await request.response.detachSocket();
        socket.add(filled(4));
        await socket.flush();
        await cut.future;
        socket.destroy();
      };
      final task = cache.download(server.url());
      final seen = task.progressUpdates.toList();
      await received(task, 4);
      cut.complete();
      await task.result.soon;
      final counts = [for (final e in await seen.soon) e.receivedBytes];
      expect(counts.sublist(counts.indexOf(4) + 1), contains(0));
      expect(counts.last, 10);
    });

    test('is passed on in steps, not for every chunk', () {
      final known = <DownloadProgress>[];
      final sized = ProgressFeed()..listen(known.add);
      for (var i = 0; i <= 10000; i++) {
        sized.report(i, 10000);
      }
      expect(known, hasLength(101));
      expect(known.last, const DownloadProgress(10000, 10000));

      final unknown = <DownloadProgress>[];
      final open = ProgressFeed()..listen(unknown.add);
      for (var i = 0; i <= 1024; i++) {
        open.report(i * 1024, null);
      }
      expect(unknown, hasLength(1024 * 1024 ~/ ProgressFeed.unknownStep + 1));
    });
  });

  group('cancelling a task', () {
    test('at once sends no request', () async {
      final cache = await open();
      final task = cache.download(server.url())..cancel();
      expect(task.state, DownloadState.cancelled);
      await expectLater(task.result.soon, cancelledError);
      await cache.getOrFetch(server.url('/b')).soon;
      expect([for (final r in server.requests) r.path], ['/b']);
    });

    test('with a token already cancelled does nothing at all', () async {
      final cache = await open();
      await cache.getOrFetch(server.url()).soon;
      final token = CancelToken()..cancel();
      final task = cache.download(server.url(), cancel: token);
      expect(task.state, DownloadState.cancelled);
      await expectLater(task.result.soon, cancelledError);
      expect(cache.stats.memoryHits, 0);
      expect(server.requests, hasLength(1));
    });

    test('by its token is the same as by the task', () async {
      final cache = await open();
      final token = CancelToken();
      parts(length: 10).add(filled(4));
      final task = cache.download(server.url(), cancel: token);
      await received(task, 4);
      token.cancel();
      expect(task.state, DownloadState.cancelled);
      await expectLater(task.result.soon, cancelledError);
    });

    test('while waiting for a slot means it never starts', () async {
      final cache = await open(slots: 1);
      final body = parts(length: 10);
      final first = cache.download(server.url('/a'));
      body.add(filled(1));
      await received(first, 1);
      final queued = cache.download(server.url('/b'))..cancel();
      await expectLater(queued.result.soon, cancelledError);
      body.add(filled(9));
      unawaited(body.close());
      await first.result.soon;
      server.handle = (request) => reply(request, [1]);
      await cache.download(server.url('/c')).result.soon;
      expect([for (final r in server.requests) r.path], ['/a', '/c']);
    });

    for (final (stage, response) in [
      ('before the server answers', ''),
      ('while the body arrives', partial),
    ]) {
      test('$stage closes the connection and stores nothing', () async {
        final cache = await open(slots: 1);
        final raw = await stalled(response);
        final task = cache.download(raw.url);
        final done = task.progressUpdates.toList();
        await eventually(() => raw.received == 1);
        if (response.isNotEmpty) await received(task, 1);
        task.cancel();
        task.cancel();
        await expectLater(task.result.soon, cancelledError);
        await done.soon;
        await eventually(() => raw.closed == 1);
        expectNothingStored(cache);
        expect(cache.stats.misses, 0);
        // The slot is free again.
        await cache.download(server.url()).result.soon;
      });
    }

    test('after the last byte but before the end stores nothing', () async {
      final cache = await open();
      final body = parts();
      final task = cache.download(server.url());
      body.add(filled(10));
      // All the content is here; only the end of the response is missing.
      await eventually(() => task.state == DownloadState.downloading);
      task.cancel();
      await expectLater(task.result.soon, cancelledError);
      unawaited(body.close());
      await cache.close().soon;
      expectNothingStored(await open());
    });

    for (final step in WriteStep.values) {
      test('during the commit, at ${step.name}, is too late', () async {
        final cache = await open();
        final reached = Completer<void>();
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        tieredForTest(cache).disk.onStep = (at) async {
          if (at != step) return;
          reached.complete();
          await release.future;
        };
        final token = CancelToken();
        final task = cache.download(server.url(), cancel: token);
        await reached.future.soon;
        // Joining now is no way to cancel either.
        final late = cache.download(server.url())..cancel();
        task.cancel();
        token.cancel();
        expect(task.state, DownloadState.downloading);
        expect(late.state, DownloadState.downloading);
        release.complete();
        for (final each in [task, late]) {
          final media = await each.result.soon;
          expect(media.bytes, [1, 2, 3]);
          expect(media.isCached, isTrue);
          expect(each.state, DownloadState.completed);
        }
        expect(cache.stats.diskEntries, 1);
        expect(names(layout.temp), isEmpty);
        expect(server.requests, hasLength(1));
      });
    }

    test('stops being possible once the whole body is here', () async {
      final feed = ProgressFeed();
      final early = TaskController(server.url())..watch(feed);
      early.cancel();
      expect(early.state, DownloadState.cancelled);
      final task = TaskController(server.url())..watch(feed);
      feed.markBodyReceived();
      task.cancel();
      expect(task.state, DownloadState.pending);
      expect(task.token.isCancelled, isFalse);
    });

    test('too late completes a task even if the content did not fit', () async {
      final cache = await openForTest(
        directory: directory,
        config: CacheConfig(maxDiskBytes: 2),
      ).soon;
      addTearDown(() => cache.close().soon);
      final task = cache.download(server.url());
      await eventually(() => task.state == DownloadState.completed);
      task.cancel();
      expect(task.state, DownloadState.completed);
      expect((await task.result.soon).isCached, isFalse);
    });

    test('between retries sends no more requests', () async {
      final cache =
          await open(retries: 2, retryDelay: const Duration(seconds: 2));
      server.handle = (request) => reply(request, [], status: 503);
      final task = cache.download(server.url());
      await arrived(1);
      task.cancel();
      await expectLater(task.result.soon, cancelledError);
      // Past the time the retry would have been sent.
      await Future<void>.delayed(const Duration(milliseconds: 2500));
      expect(server.requests, hasLength(1));
    });

    test('that has completed does nothing', () async {
      final cache = await open();
      final token = CancelToken();
      final task = cache.download(server.url(), cancel: token);
      await task.result.soon;
      task.cancel();
      token.cancel();
      expect(task.state, DownloadState.completed);
      expect((await task.result.soon).bytes, [1, 2, 3]);
    });

    test('keeps what was already cached', () async {
      final cache = await open();
      await cache.put('other', bytes([8])).soon;
      parts(length: 10).add(filled(4));
      final task = cache.download(server.url(), key: 'k');
      await received(task, 4);
      await cache.put('k', bytes([7])).soon;
      task.cancel();
      await expectLater(task.result.soon, cancelledError);
      expect(await cache.getBytes('k'), [7]);
      expect(await cache.getBytes('other'), [8]);
    });

    test('stops listening to the download', () async {
      final feed = ProgressFeed();
      final task = TaskController(server.url())..watch(feed);
      expect(feed.listeners, 1);
      task.cancel();
      expect(feed.listeners, 0);
      feed.report(1, 2);
      expect(task.progress, const DownloadProgress(0, null));
    });
  });

  group('a shared download', () {
    test('goes on for those who did not cancel', () async {
      final cache = await open();
      final body = parts(length: 10);
      final leaving = cache.download(server.url());
      final staying = cache.download(server.url());
      final plain = cache.getOrFetch(server.url());
      body.add(filled(4));
      await received(leaving, 4);
      await received(staying, 4);

      // One that joins late is told where the download is.
      final late = cache.download(server.url());
      expect(late.progress, const DownloadProgress(4, 10));
      expect(late.state, DownloadState.downloading);

      leaving.cancel();
      await expectLater(leaving.result.soon, cancelledError);
      body.add(filled(6));
      unawaited(body.close());
      expect((await staying.result.soon).isCached, isTrue);
      expect((await late.result.soon).bytes, hasLength(10));
      expect((await plain.soon).bytes, hasLength(10));
      expect(staying.progress, const DownloadProgress(10, 10));
      // The cancelled one stayed where it left.
      expect(leaving.progress, const DownloadProgress(4, 10));
      expect(server.requests, hasLength(1));
    });

    test('is not cancelled by a task when a plain call waits', () async {
      final cache = await open();
      final body = parts(length: 10);
      final plain = cache.getOrFetch(server.url());
      final task = cache.download(server.url());
      body.add(filled(4));
      await received(task, 4);
      task.cancel();
      body.add(filled(6));
      unawaited(body.close());
      expect((await plain.soon).bytes, hasLength(10));
      expect(cache.stats.diskEntries, 1);
    });

    test('is aborted once every task has cancelled', () async {
      final cache = await open();
      final raw = await stalled(partial);
      final tasks = [for (var i = 0; i < 3; i++) cache.download(raw.url)];
      await received(tasks.last, 1);
      for (final task in tasks) {
        expect(raw.closed, 0);
        task.cancel();
      }
      await eventually(() => raw.closed == 1);
      expect(raw.received, 1);
      expectNothingStored(cache);
    });
  });

  group('a task that fails', () {
    for (final code in [404, 500]) {
      test('with status $code says so', () async {
        final cache = await open();
        server.handle = (request) => reply(request, [1], status: code);
        final task = cache.download(server.url());
        await expectLater(
            task.result.soon,
            throwsA(isA<CacheHttpException>()
                .having((e) => e.statusCode, 'status', code)));
        expect(task.state, DownloadState.failed);
        await task.progressUpdates.toList().soon;
        expectNothingStored(cache);
      });
    }

    test('that cannot connect is a network error', () async {
      final cache = await open();
      final task = cache.download(await deadUrl());
      await expectLater(
          task.result.soon, throwsA(isA<CacheNetworkException>()));
      expect(task.state, DownloadState.failed);
    });

    for (final (name, response, error) in [
      (
        'announced as too large',
        'content-length: 2000\r\n\r\n',
        isA<CacheTooLargeException>()
      ),
      (
        'found to be too large',
        'transfer-encoding: chunked\r\n\r\n3e9\r\n${'x' * 1001}\r\n',
        isA<CacheTooLargeException>()
      ),
      ('empty', 'content-length: 0\r\n\r\n', isA<CacheNetworkException>()),
      (
        'cut short',
        'content-length: 9\r\n\r\nabc',
        isA<CacheNetworkException>()
      ),
    ]) {
      test('with a body $name stores nothing', () async {
        final cache = await open();
        final raw =
            await RawServer.start('HTTP/1.1 200 OK\r\n$response', hangUp: true);
        final task = cache.download(raw.url);
        await expectLater(task.result.soon, throwsA(error));
        expect(task.state, DownloadState.failed);
        expectNothingStored(cache);
      });
    }

    test('that nobody awaits raises nothing', () async {
      final uncaught = <Object>[];
      final finished = Completer<void>();
      server.handle = (request) => reply(request, [], status: 404);
      final cache = await open();
      unawaited(runZonedGuarded(() async {
        final failing = cache.download(server.url('/a'));
        final cancelled = cache.download(server.url('/b'))..cancel();
        await eventually(() => failing.state.isFinished);
        expect(cancelled.state, DownloadState.cancelled);
        // Taking a result without listening to it must raise nothing either.
        final unread = [failing.result, cancelled.result];
        expect(unread, hasLength(2));
        finished.complete();
      }, (error, stack) => uncaught.add(error)));
      await finished.future.soon;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(uncaught, isEmpty);
    });

    for (final (name, status) in [('success', 200), ('failure', 404)]) {
      test('delivers its $name to a listener in another error zone', () async {
        final cache = await open();
        final release = Completer<void>();
        server.handle = (request) async {
          await release.future;
          await reply(request, [1], status: status);
        };
        final uncaught = <Object>[];
        late DownloadTask task;
        runZonedGuarded(() => task = cache.download(server.url()),
            (error, stack) => uncaught.add(error));
        final seen = Completer<Object>();
        runZonedGuarded(() {
          unawaited(task.result.then<void>(seen.complete,
              onError: (Object error) => seen.complete(error)));
        }, (error, stack) => uncaught.add(error));
        release.complete();
        expect(await seen.future.soon,
            status == 200 ? isA<CachedMedia>() : isA<CacheHttpException>());
        expect(uncaught, isEmpty);
      });
    }

    test('to store still completes with the content', () async {
      final cache = await open();
      await layout.data.delete(recursive: true);
      await File(layout.data.path).create();
      final task = cache.download(server.url());
      final media = await task.result.soon;
      expect(task.state, DownloadState.completed);
      expect(media.isCached, isFalse);
      expect(media.storageError, isNotNull);
      expect(names(layout.temp), isEmpty);
    });

    test('is refused at once for a bad URL or key', () async {
      final cache = await open();
      expect(() => cache.download(Uri.parse('file:///a')), throwsArgumentError);
      expect(() => cache.download(server.url(), key: ''), throwsArgumentError);
      expect(server.requests, isEmpty);
    });

    test('for a bad header reports it through the result', () async {
      final cache = await open();
      final task =
          cache.download(server.url(), headers: {'content-length': '1'});
      await expectLater(task.result.soon, throwsArgumentError);
      expect(task.state, DownloadState.failed);
    });
  });

  group('while a task runs', () {
    for (final (name, change) in [
      ('remove', (MediaCache c) => c.remove('k')),
      ('clear', (MediaCache c) => c.clear()),
    ]) {
      test('$name keeps its content out of the cache', () async {
        final cache = await open();
        final body = parts(length: 10);
        final task = cache.download(server.url(), key: 'k');
        body.add(filled(4));
        await received(task, 4);
        await change(cache).soon;
        body.add(filled(6));
        unawaited(body.close());
        final media = await task.result.soon;
        expect(media.bytes, hasLength(10));
        expect(media.isCached, isFalse);
        expect(await cache.getBytes('k'), isNull);
      });
    }

    test('close fails it and releases the connection', () async {
      final cache = await open();
      final raw = await stalled(partial);
      final task = cache.download(raw.url);
      final done = task.progressUpdates.toList();
      await received(task, 1);
      await cache.close().soon;
      await expectLater(task.result.soon, throwsA(isA<CacheClosedException>()));
      expect(task.state, DownloadState.failed);
      await done.soon;
      await eventually(() => raw.closed == 1);
      final later = cache.download(raw.url);
      await expectLater(
          later.result.soon, throwsA(isA<CacheClosedException>()));
      expectNothingStored(await open());
    });
  });
}
