// Each operation on a download, at each stage the download can be in.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/disk/disk_cache.dart' show WriteStep;
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/media_cache.dart'
    show openForTest, tieredForTest;
import 'package:test/test.dart';

import 'close_test.dart' show PendingConnects;
import 'disk_test_support.dart';
import 'http_test_support.dart';
import 'lifecycle_test_support.dart';

const disk = 3000;
const retryDelay = Duration(hours: 1);
const patience = Duration(minutes: 10);

final content = List<int>.generate(1000, (i) => (i * 7) % 251);

enum Stage { queued, connecting, retrying, reserving, receiving, storing }

enum Op { cancel, close, remove, clear }

/// A cache with one download slot, and one download held at a stage.
final class World {
  World._(this.server, this.directory, this.cache, this.timers);

  final ManualServer server;
  final Directory directory;
  final MediaCache cache;
  final Timers timers;

  /// Lets the held download go on, and waits for nothing.
  late Future<void> Function() release;

  /// The other download holding the only slot, when there is one.
  DownloadTask? other;

  var _closed = false;

  Uri get url => server.url();
  String get key => url.toString();

  static Future<World> open({int retries = 0}) async {
    final server = await ManualServer.start();
    final directory = await sandbox();
    final timers = Timers();
    final cache = await timers
        .run(() => openForTest(
              directory: directory,
              config: CacheConfig(
                maxDiskBytes: disk,
                maxConcurrentDownloads: 1,
                maxRetries: retries,
                responseTimeout: patience,
                idleTimeout: patience,
              ),
              retryDelay: retryDelay,
              resumeFrom: 1,
            ))
        .soon;
    final world = World._(server, directory, cache, timers);
    addTearDown(() => world.close());
    return world;
  }

  DownloadTask download([Uri? from]) =>
      timers.run(() => cache.download(from ?? url));

  Future<void> close() {
    _closed = true;
    return timers.run(cache.close).soon;
  }

  /// Opens a world and starts a download that stops at [stage].
  static Future<(World, DownloadTask)> at(Stage stage) async {
    final world = await open(retries: stage == Stage.retrying ? 1 : 0);
    final server = world.server;
    late DownloadTask task;
    switch (stage) {
      case Stage.queued:
        world.other = world.download(server.url('/other'));
        final first = await server.request();
        task = world.download();
        // Long enough to pass its lookup and join the queue.
        await pumpEventQueue();
        await _settle();
        world.release = () async {
          await server.answerRest(content);
          await first.answer(content);
        };
      case Stage.connecting:
        task = world.download();
        final request = await server.request();
        world.release = () => request.answer(content);
      case Stage.retrying:
        task = world.download();
        final request = await server.request();
        request.head(0, status: '503 Service Unavailable');
        await request.end();
        await eventually(() => world.timers.pending.contains(retryDelay));
        // The wait is an hour: nothing but the operation under test ends it.
        world.release = () async {};
      case Stage.reserving:
        await world.timers
            .run(() => world.cache.put('old', Uint8List(2000)))
            .soon;
        final disk = tieredForTest(world.cache).disk;
        final abort = CancelToken();
        final hold = (await world.timers
            .run(() => disk.claimPartial('blocker', world.url,
                abort: abort, current: () => true))
            .soon)!;
        abort.cancel();
        // Takes the lock on space, and waits for the cancelled holder. It
        // leaves room, so the reservation behind it is still granted.
        unawaited(world.timers
            .run(() => world.cache.put('big', Uint8List(1500)))
            .then<void>((_) {}, onError: (Object _) {}));
        await _settle();
        final asked = Completer<void>();
        task = watchingFile('.part', asked, () => world.download());
        final request = await server.request();
        request.head(content.length);
        request.send(content);
        await asked.future.soon;
        await pumpEventQueue();
        world.release = () async {
          await hold.release().soon;
          await request.end();
        };
      case Stage.receiving:
        task = world.download();
        final request = await server.request();
        request.head(content.length);
        request.send(content.sublist(0, 100));
        await eventually(() => task.progress.receivedBytes == 100);
        world.release = () async {
          request.send(content.sublist(100));
          await request.end();
        };
      case Stage.storing:
        final reached = Completer<void>();
        final resume = Completer<void>();
        tieredForTest(world.cache).disk.onStep = (step) async {
          if (step != WriteStep.dataWritten || reached.isCompleted) return;
          reached.complete();
          await resume.future;
        };
        task = world.download();
        await (await server.request()).answer(content);
        await reached.future.soon;
        world.release = () async {
          if (!resume.isCompleted) resume.complete();
        };
    }
    world._expectAt(stage, task);
    return (world, task);
  }

  /// That the download really is where its name says, so that a test cannot
  /// pass by having missed the stage.
  void _expectAt(Stage stage, DownloadTask task) {
    final paths = [for (final request in server.requests) request.path];
    final received = task.progress.receivedBytes;
    expect(task.state.isFinished, isFalse);
    switch (stage) {
      case Stage.queued:
        expect(paths, ['/other']);
      case Stage.connecting:
        expect(paths, ['/a']);
        expect(received, 0);
        expect(timers.pending, contains(patience));
      case Stage.retrying:
        expect(paths, ['/a']);
        expect(timers.pending, [retryDelay]);
      case Stage.reserving:
        // The whole body has been sent, and none of it is being read.
        expect(paths, ['/a']);
        expect(received, 0);
        expect(task.state, DownloadState.pending);
      case Stage.receiving:
        expect(received, 100);
      case Stage.storing:
        expect(received, content.length);
        expect(task.state, DownloadState.downloading);
    }
  }

  static Future<void> _settle() =>
      Future<void>.delayed(const Duration(milliseconds: 50));

  /// That nothing is left over: no timer, connection, slot, reserved space or
  /// open file, and what is kept on disk is what is counted.
  Future<void> expectClean() async {
    server.stopAnswering();
    if (!_closed) {
      await eventually(() => server.open == 0);
      await eventually(() => timers.pending.isEmpty);
      // The only slot is free.
      final before = server.requests.length;
      final probe = download(server.url('/probe'));
      await (await server.request(before)).answer(content);
      await probe.result.soon;
      // No space is reserved: content the size of the whole budget fits.
      await timers.run(cache.clear).soon;
      expect(await timers.run(() => cache.put('all', Uint8List(disk))).soon,
          WriteOutcome.stored);
      await close();
    }
    await eventually(() => server.open == 0);
    await eventually(() => timers.pending.isEmpty);

    final layout = DiskLayout(directory);
    final left = layout.partial
        .listSync()
        .whereType<File>()
        .where((file) => file.path.endsWith('.part'))
        .fold(0, (sum, file) => sum + file.lengthSync());
    final again = await openForTest(directory: directory, resumeFrom: 1).soon;
    expect(tieredForTest(again).disk.partials.bytes, left);
    await again.close().soon;
    // On Windows this fails while any file in it is open.
    await directory.delete(recursive: true);
  }
}

/// Applies [op] to the download of [world] and lets everything finish.
Future<void> apply(World world, DownloadTask task, Op op,
    {Stage? drops}) async {
  Future<void>? running;
  switch (op) {
    case Op.cancel:
      task.cancel();
    case Op.close:
      running = world.close();
    case Op.remove:
      running = world.timers.run(() => world.cache.remove(world.key));
    case Op.clear:
      running = world.timers.run(world.cache.clear);
  }
  // A request under way is dropped at once: the server has sent no more.
  if (drops == Stage.connecting || drops == Stage.receiving) {
    await eventually(() => world.server.open == 0);
  }
  // remove and clear leave a waiting retry waiting, so it would take the hour.
  await world.release();
  await running?.soon;
}

Matcher get cancelled => throwsA(isA<CacheCancelledException>());
Matcher get cacheClosed => throwsA(isA<CacheClosedException>());

void main() {
  for (final stage in Stage.values) {
    group('while ${stage.name}', () {
      test('cancel ends the task and leaves nothing', () async {
        final (world, task) = await World.at(stage);

        await apply(world, task, Op.cancel, drops: stage);

        if (stage == Stage.storing) {
          // The whole response has arrived, so it is too late.
          expect((await task.result.soon).bytes, content);
          expect(task.state, DownloadState.completed);
        } else {
          await expectLater(task.result.soon, cancelled);
          expect(task.state, DownloadState.cancelled);
        }
        await expectLater(task.progressUpdates.drain<void>().soon, completes);
        if (stage == Stage.queued) {
          await world.other!.result.soon;
          expect([for (final r in world.server.requests) r.path], ['/other']);
        }
        await world.expectClean();
      });

      test('close fails every caller and leaves nothing', () async {
        final (world, task) = await World.at(stage);
        final shared = world.download();

        await apply(world, task, Op.close, drops: stage);

        await expectLater(task.result.soon, cacheClosed);
        await expectLater(shared.result.soon, cacheClosed);
        if (world.other != null) {
          await expectLater(world.other!.result.soon, cacheClosed);
        }
        await expectLater(task.progressUpdates.drain<void>().soon, completes);
        await world.expectClean();
      });

      for (final op in [Op.remove, Op.clear]) {
        test('${op.name} answers the caller and stores nothing', () async {
          final (world, task) = await World.at(stage);

          if (stage == Stage.retrying) {
            // The wait goes on; only cancel or close would end it.
            await world.timers
                .run(() => op == Op.remove
                    ? world.cache.remove(world.key)
                    : world.cache.clear())
                .soon;
            expect(task.state, DownloadState.pending);
            expect(world.timers.pending, [retryDelay]);
            task.cancel();
            await expectLater(task.result.soon, cancelled);
          } else {
            await apply(world, task, op);
            expect((await task.result.soon).bytes, content);
          }
          await world.other?.result.soon;

          expect(
              await world.timers
                  .run(() => world.cache.getBytes(world.key))
                  .soon,
              isNull);
          expect(File(_partPath(world)).existsSync(), isFalse);
          await world.expectClean();
        });
      }

      test('one of two callers cancelling leaves the other its answer',
          () async {
        final (world, task) = await World.at(stage);
        final shared = world.download();
        await pumpEventQueue();

        task.cancel();

        if (stage == Stage.retrying) {
          await World._settle();
          // The wait goes on for the caller that is left.
          expect(shared.state, DownloadState.pending);
          expect(world.timers.pending, [retryDelay]);
          shared.cancel();
          await expectLater(shared.result.soon, cancelled);
        } else {
          await world.release();
          expect((await shared.result.soon).bytes, content);
        }
        if (stage != Stage.storing) {
          await expectLater(task.result.soon, cancelled);
        }
        await world.other?.result.soon;
        await world.expectClean();
      });

      test('both of two callers cancelling stops the work', () async {
        final (world, task) = await World.at(stage);
        final shared = world.download();
        await pumpEventQueue();

        task.cancel();
        shared.cancel();
        await world.release();

        if (stage != Stage.storing) {
          await expectLater(task.result.soon, cancelled);
          await expectLater(shared.result.soon, cancelled);
        }
        await world.other?.result.soon;
        await world.expectClean();
      });

      for (final (first, second) in [
        (Op.cancel, Op.close),
        (Op.remove, Op.cancel),
        (Op.clear, Op.close),
      ]) {
        test('${first.name} then ${second.name} leaves nothing', () async {
          final (world, task) = await World.at(stage);
          final running = <Future<void>>[];
          for (final op in [first, second]) {
            switch (op) {
              case Op.cancel:
                task.cancel();
              case Op.close:
                running.add(world.close());
              case Op.remove:
                running
                    .add(world.timers.run(() => world.cache.remove(world.key)));
              case Op.clear:
                running.add(world.timers.run(world.cache.clear));
            }
          }
          await world.release();
          await Future.wait(running).soon;

          await task.result.then<void>((_) {}, onError: (Object _) {}).soon;
          expect(task.state.isFinished, isTrue);
          await world.other?.result
              .then<void>((_) {}, onError: (Object _) {})
              .soon;
          await world.expectClean();
        });
      }
    });
  }

  group('a connection that is still being made', () {
    Future<(MediaCache, PendingConnects, Timers)> open() async {
      final connects = PendingConnects();
      final timers = Timers();
      final directory = await sandbox();
      final cache = await timers
          .run(() => connects.run(() => openForTest(
                directory: directory,
                config: CacheConfig(
                    responseTimeout: patience, idleTimeout: patience),
              )))
          .soon;
      addTearDown(() => cache.close().soon);
      return (cache, connects, timers);
    }

    final url = Uri.parse('http://127.0.0.1:9/a');

    test('is dropped by close', () async {
      final (cache, connects, timers) = await open();
      final task = timers.run(() => cache.download(url));
      await connects.pending();

      await timers.run(cache.close).soon;

      await expectLater(task.result.soon, cacheClosed);
      await eventually(() => timers.pending.isEmpty);
      expect(connects.cancelled, 1);
    });

    test('ends for the caller at once when cancelled', () async {
      final (cache, connects, timers) = await open();
      final task = timers.run(() => cache.download(url));
      await connects.pending();

      task.cancel();

      await expectLater(task.result.soon, cancelled);
    });

    test('is dropped by cancel', () async {
      final (cache, connects, timers) = await open();
      final task = timers.run(() => cache.download(url));
      await connects.pending();

      task.cancel();
      await expectLater(task.result.soon, cancelled);
      await pumpEventQueue();

      expect(connects.cancelled, 1, reason: 'the connect attempts goes on');
      expect(timers.pending, isEmpty);
    }, skip: 'Known defect: cancel leaves the connection attempt running');
  });

  group('space', () {
    test('a cancelled download does not go on to evict', () async {
      final world = await World.open();
      Future<void> put(String key, int size) =>
          world.timers.run(() => world.cache.put(key, Uint8List(size))).soon;
      await put('first', 1200);
      await put('second', 1200);
      final layer = tieredForTest(world.cache).disk;
      final abort = CancelToken();
      final hold = (await layer
          .claimPartial('blocker', world.url, abort: abort, current: () => true)
          .soon)!;
      abort.cancel();
      final blocked = put('x', 700);
      await World._settle();
      final asked = Completer<void>();
      final task = watchingFile('.part', asked, () => world.download());
      final request = await world.server.request();
      request.head(1500);
      await asked.future.soon;
      await pumpEventQueue();

      task.cancel();
      await hold.release().soon;
      await blocked;
      await expectLater(task.result.soon, cancelled);
      await World._settle();

      expect(layer.contains('second'), isTrue);
    }, skip: 'Known defect: a reservation under way is not interrupted');
  });
}

String _partPath(World world) => '${DiskLayout(world.directory).partial.path}'
    '/${DiskLayout.hashOf(world.key)}.part';
