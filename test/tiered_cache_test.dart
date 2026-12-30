import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/disk/disk_cache.dart';
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/tiered/tiered_cache.dart';
import 'package:test/test.dart';

import 'disk_test_support.dart';

/// Fails instead of waiting for ever.
extension<T> on Future<T> {
  Future<T> get soon => timeout(const Duration(seconds: 5));
}

void main() {
  late Directory directory;
  late DiskLayout layout;
  late DateTime now;
  setUp(() async {
    directory = await sandbox();
    layout = DiskLayout(directory);
    now = DateTime.utc(2026, 1, 1);
  });

  // With 40 bytes of memory, items over 10 bytes are kept on disk only.
  Future<TieredCache> open({
    int memory = 40,
    int disk = 100,
    Duration? ttl = const Duration(hours: 1),
    DateTime Function()? memoryClock,
  }) async {
    final cache = await TieredCache.open(
      directory,
      config: CacheConfig(maxMemoryBytes: memory, maxDiskBytes: disk, ttl: ttl),
      clock: () => now,
      memoryClock: memoryClock,
    );
    addTearDown(() => cache.close().soon);
    return cache;
  }

  Uint8List bytes(int length, [int fill = 1]) =>
      Uint8List(length)..fillRange(0, length, fill);

  /// A loader that waits until told what to return.
  ({
    Future<Uint8List> Function() load,
    Completer<Uint8List> value,
    Future<void> started,
    int Function() calls
  }) gated() {
    final value = Completer<Uint8List>();
    final started = Completer<void>();
    var calls = 0;
    return (
      load: () {
        calls++;
        if (!started.isCompleted) started.complete();
        return value.future;
      },
      value: value,
      started: started.future,
      calls: () => calls,
    );
  }

  Future<Uint8List> never() => fail('the loader must not be called');

  /// Holds the next disk write at [step] until the returned gate completes.
  ({Future<void> reached, Completer<void> release}) pause(
      TieredCache cache, WriteStep step) {
    final reached = Completer<void>();
    final release = Completer<void>();
    cache.disk.onStep = (current) async {
      if (current != step || reached.isCompleted) return;
      reached.complete();
      await release.future;
    };
    return (reached: reached.future, release: release);
  }

  void failDiskWrites(TieredCache cache) => cache.disk.onStep = (step) async {
        if (step == WriteStep.metaWritten) {
          throw const FileSystemException('No space left on device');
        }
      };

  group('lookup', () {
    test('a full miss returns null and counts it', () async {
      final cache = await open();
      expect(await cache.get('a'), isNull);
      expect(cache.stats.misses, 1);
      expect(cache.stats.hits, 0);
    });

    test('a stored item is answered from memory', () async {
      final cache = await open();
      expect(await cache.put('a', bytes(5)), WriteOutcome.stored);
      cache.disk.onStep = (_) async => fail('no write expected');
      final result = await cache.getOrLoad('a', never);
      expect(result.source, CacheSource.memory);
      expect(result.bytes, bytes(5));
      expect(cache.stats.memoryHits, 1);
      expect(cache.stats.memoryBytes, 5);
      expect(cache.stats.diskBytes, 5);
    });

    test('after a restart it comes from disk, then from memory', () async {
      var cache = await open();
      await cache.put('a', bytes(5));
      await cache.close().soon;
      cache = await open();
      expect((await cache.getOrLoad('a', never)).source, CacheSource.disk);
      expect((await cache.getOrLoad('a', never)).source, CacheSource.memory);
      expect(cache.stats.diskHits, 1);
      expect(cache.stats.memoryHits, 1);
    });

    test('promotion keeps the expiry the entry has on disk', () async {
      var cache = await open();
      await cache.put('a', bytes(5));
      await cache.close().soon;
      now = now.add(const Duration(minutes: 59));
      cache = await open();
      expect(await cache.get('a'), isNotNull);
      now = now.add(const Duration(minutes: 1));
      expect(await cache.get('a'), isNull);
      expect(cache.stats.diskEntries, 0);
    });

    test('returned and stored bytes cannot be changed from outside', () async {
      var cache = await open();
      final source = bytes(5);
      final put = cache.put('a', source);
      source[0] = 9;
      await put;
      for (var round = 0; round < 2; round++) {
        final found = (await cache.get('a'))!;
        expect(found, bytes(5));
        expect(() => found[0] = 9, throwsUnsupportedError);
        await cache.close().soon;
        cache = await open();
      }
      // From disk, without memory.
      await cache.close().soon;
      cache = await open(memory: 0);
      final found = (await cache.get('a'))!;
      expect(() => found[0] = 9, throwsUnsupportedError);
    });
  });

  group('loading', () {
    test('loads once, stores, and serves from memory afterwards', () async {
      final cache = await open();
      final buffer = bytes(5);
      final first = await cache.getOrLoad('a', () async => buffer);
      expect(first.source, CacheSource.network);
      expect(first.outcome, WriteOutcome.stored);
      expect(first.storageError, isNull);
      buffer[0] = 9;
      expect(first.bytes, bytes(5));
      expect((await cache.getOrLoad('a', never)).bytes, bytes(5));
    });

    test('callers for one key share a single load', () async {
      final cache = await open();
      final loader = gated();
      final calls = [
        for (var i = 0; i < 20; i++) cache.getOrLoad('a', loader.load),
      ];
      await loader.started.soon;
      await pumpEventQueue();
      expect(loader.calls(), 1);
      loader.value.complete(bytes(5));
      final results = await Future.wait(calls).soon;
      expect(results.map((r) => r.bytes), everyElement(bytes(5)));
      expect(cache.stats.misses, 20);
      expect(cache.stats.diskEntries, 1);
    });

    test('different keys load independently', () async {
      final cache = await open();
      final a = gated();
      final b = gated();
      final first = cache.getOrLoad('a', a.load);
      final second = cache.getOrLoad('b', b.load);
      b.value.complete(bytes(2, 2));
      expect((await second.soon).bytes, bytes(2, 2));
      a.value.complete(bytes(1));
      expect((await first.soon).bytes, bytes(1));
    });

    test('an error reaches every caller and is not cached', () async {
      final cache = await open();
      final loader = gated();
      final calls = [
        cache.getOrLoad('a', loader.load),
        cache.getOrLoad('a', loader.load),
      ];
      final errors = [
        for (final call in calls) expectLater(call, throwsStateError),
      ];
      await loader.started.soon;
      loader.value.completeError(StateError('offline'));
      await Future.wait(errors).soon;
      expect(cache.stats.misses, 2);
      final retried = await cache.getOrLoad('a', () async => bytes(1));
      expect(retried.source, CacheSource.network);
    });

    test('a caller in another error zone receives the shared error too',
        () async {
      final cache = await open();
      final loader = gated();
      final first =
          expectLater(cache.getOrLoad('a', loader.load), throwsStateError);
      final seen = Completer<Object>();
      unawaited(runZonedGuarded(() async {
        try {
          await cache.getOrLoad('a', loader.load);
        } catch (error) {
          seen.complete(error);
        }
      }, (error, stack) {}));
      await loader.started.soon;
      loader.value.completeError(StateError('offline'));
      await first.soon;
      expect(await seen.future.soon, isStateError);
      expect(loader.calls(), 1);
    });

    test('a loader that throws at once behaves the same', () async {
      final cache = await open();
      await expectLater(cache.getOrLoad('a', () => throw StateError('no')).soon,
          throwsStateError);
    });

    test('an expired entry is loaded again', () async {
      final cache = await open();
      await cache.put('a', bytes(1));
      now = now.add(const Duration(hours: 1));
      final result = await cache.getOrLoad('a', () async => bytes(1, 2));
      expect(result.source, CacheSource.network);
      expect(await cache.get('a'), bytes(1, 2));
    });
  });

  group('the two layers agree', () {
    test('too large for memory, disk keeps it and drops the old copy',
        () async {
      final cache = await open();
      await cache.put('a', bytes(5));
      expect(await cache.put('a', bytes(20, 2)), WriteOutcome.stored);
      expect(cache.stats.memoryBytes, 0);
      expect(await cache.get('a'), bytes(20, 2));
      expect(cache.stats.diskHits, 1);
    });

    for (final (name, size, outcome) in [
      ('larger than the disk', 101, WriteOutcome.tooLarge),
      ('not fitting beside the old value', 96, WriteOutcome.full),
    ]) {
      test('a replacement $name keeps the old value in both', () async {
        var cache = await open(memory: 1000);
        await cache.put('a', bytes(5));
        await cache.put('b', bytes(60));
        expect(await cache.put('a', bytes(size, 2)), outcome);
        expect(await cache.get('a'), bytes(5));
        await cache.close().soon;
        cache = await open(memory: 1000);
        expect(await cache.get('a'), bytes(5));
      });
    }

    test('an entry evicted from disk may stay in memory', () async {
      var cache = await open(memory: 1000, disk: 10);
      await cache.put('a', bytes(8));
      expect(await cache.put('b', bytes(5)), WriteOutcome.stored);
      expect(cache.stats.diskEvictions, 1);
      expect(await cache.get('a'), bytes(8));
      await cache.close().soon;
      cache = await open(memory: 1000, disk: 10);
      expect(await cache.get('a'), isNull);
      expect(await cache.get('b'), bytes(5));
    });

    test('a refused replacement keeps a value only memory holds', () async {
      final cache = await open(memory: 1000, disk: 10);
      await cache.put('a', bytes(8));
      await cache.put('b', bytes(5));
      expect(cache.stats.diskEntries, 1);
      expect(await cache.put('a', bytes(11, 2)), WriteOutcome.tooLarge);
      expect(await cache.get('a'), bytes(8));
    });

    test('empty content removes the entry from both', () async {
      final cache = await open();
      await cache.put('a', bytes(5));
      expect(await cache.put('a', bytes(0)), WriteOutcome.empty);
      expect(await cache.get('a'), isNull);
      expect(cache.stats.memoryBytes, 0);
      expect(cache.stats.diskEntries, 0);
    });

    test('loaded content that disk refuses is returned but not cached',
        () async {
      final cache = await open(disk: 10);
      for (final (size, outcome) in [
        (11, WriteOutcome.tooLarge),
        (0, WriteOutcome.empty),
      ]) {
        final result = await cache.getOrLoad('a', () async => bytes(size));
        expect(result.bytes, hasLength(size));
        expect(result.outcome, outcome);
        expect(await cache.get('a'), isNull);
      }
    });

    test('a failed disk write keeps the old value in both', () async {
      final cache = await open();
      await cache.put('a', bytes(5));
      failDiskWrites(cache);
      await expectLater(
          cache.put('a', bytes(5, 2)), throwsA(isA<CacheStorageException>()));
      cache.disk.onStep = null;
      expect(await cache.get('a'), bytes(5));
    });

    test('a failure after the commit leaves no stale copy in memory', () async {
      final cache = await open();
      await cache.put('a', bytes(5));
      cache.disk.onStep = (step) async {
        if (step == WriteStep.committed) {
          throw const FileSystemException('late failure');
        }
      };
      await expectLater(
          cache.put('a', bytes(5, 2)), throwsA(isA<CacheStorageException>()));
      cache.disk.onStep = null;
      expect(await cache.get('a'), bytes(5, 2));
    });

    test('a failed store still returns the loaded content, with the error',
        () async {
      final cache = await open();
      failDiskWrites(cache);
      final result = await cache.getOrLoad('a', () async => bytes(5));
      expect(result.bytes, bytes(5));
      expect(result.outcome, isNull);
      expect(result.storageError, isNotNull);
      expect(await cache.get('a'), isNull);
    });

    test('a memory failure leaves no stale copy and no stuck load', () async {
      var broken = false;
      final cache = await open(
          memoryClock: () => broken ? throw StateError('memory') : now);
      await cache.put('a', bytes(5));
      broken = true;
      await expectLater(cache.put('a', bytes(5, 2)).soon, throwsStateError);
      await expectLater(
          cache.getOrLoad('b', () async => bytes(1)).soon, throwsStateError);
      broken = false;
      expect(await cache.get('a'), bytes(5, 2));
      expect((await cache.getOrLoad('b', never).soon).source, CacheSource.disk);
    });
  });

  group('a write that does not succeed during a load', () {
    for (final (name, size, fails) in [
      ('refused', 101, false),
      ('failing', 2, true),
    ]) {
      test('a $name put still stops the load from storing', () async {
        final cache = await open();
        final loader = gated();
        final waiting = cache.getOrLoad('a', loader.load);
        await loader.started.soon;
        if (fails) {
          failDiskWrites(cache);
          await expectLater(cache.put('a', bytes(size)),
              throwsA(isA<CacheStorageException>()));
          cache.disk.onStep = null;
        } else {
          expect(await cache.put('a', bytes(size)), WriteOutcome.tooLarge);
        }
        loader.value.complete(bytes(1));
        final result = await waiting.soon;
        expect(result.bytes, bytes(1));
        expect(result.outcome, WriteOutcome.discarded);
        expect(await cache.get('a'), isNull);
      });
    }
  });

  group('cancelling', () {
    test('after the content arrived still stores it', () async {
      final cache = await open();
      final gate = pause(cache, WriteStep.dataWritten);
      final token = CancelToken();
      final abandoned = CancelToken();
      final expectation = expectLater(
          cache
              .getOrLoad('a', () async => bytes(2),
                  cancel: token, abandoned: abandoned)
              .soon,
          throwsA(isA<CacheCancelledException>()));
      await gate.reached.soon;
      token.cancel();
      await expectation;
      expect(abandoned.isCancelled, isFalse);
      gate.release.complete();
      expect(await cache.get('a').soon, bytes(2));
    });

    test('before the content arrived stores nothing', () async {
      final cache = await open();
      final loader = gated();
      final token = CancelToken();
      final abandoned = CancelToken();
      final expectation = expectLater(
          cache
              .getOrLoad('a', loader.load, cancel: token, abandoned: abandoned)
              .soon,
          throwsA(isA<CacheCancelledException>()));
      await loader.started.soon;
      token.cancel();
      await expectation;
      expect(abandoned.isCancelled, isTrue);
      // A loader that ignores the signal and returns anyway.
      loader.value.complete(bytes(2));
      await pumpEventQueue();
      expect(await cache.get('a'), isNull);
    });
  });

  group('abandoning', () {
    test('during the lookup never calls the loader', () async {
      final cache = await open();
      final gate = pause(cache, WriteStep.dataWritten);
      // A write that fails, so that the lookup behind it misses.
      final writing = expectLater(
          cache.put('a', bytes(2)).soon, throwsA(isA<CacheStorageException>()));
      await gate.reached.soon;
      final loader = gated();
      final token = CancelToken();
      final expectation = expectLater(
          cache.getOrLoad('a', loader.load, cancel: token).soon,
          throwsA(isA<CacheCancelledException>()));
      token.cancel();
      await expectation;
      gate.release.completeError(const FileSystemException('disk'));
      await writing;
      await cache.clear().soon;
      await pumpEventQueue();
      expect(loader.calls(), 0);
    });

    test('happens to every waiting load on close', () async {
      final cache = await open();
      final loader = gated();
      final abandoned = CancelToken();
      final expectation = expectLater(
          cache.getOrLoad('a', loader.load, abandoned: abandoned).soon,
          throwsA(isA<CacheClosedException>()));
      await loader.started.soon;
      await cache.close().soon;
      await expectation;
      expect(abandoned.isCancelled, isTrue);
    });
  });

  group('a memory hit protects the entry on disk', () {
    for (final (name, hit) in <(String, Future<void> Function(TieredCache))>[
      ('get', (c) => c.get('a')),
      ('getOrLoad', (c) => c.getOrLoad('a', () => fail('not called'))),
      (
        'get behind queued work',
        (c) async {
          // While this waits, a get cannot take the fast path.
          final sweeping = c.removeExpired();
          final got = c.get('a');
          await Future.wait([sweeping, got]);
        }
      ),
    ]) {
      test('through $name', () async {
        var cache = await open(memory: 1000, disk: 10);
        for (final key in ['a', 'b', 'c']) {
          await cache.put(key, bytes(3));
          now = now.add(const Duration(seconds: 2));
        }
        await hit(cache);
        expect(cache.stats.memoryHits, greaterThan(0));
        await cache.put('d', bytes(4));
        await cache.close().soon;
        cache = await open(memory: 1000, disk: 10);
        expect(await cache.get('b'), isNull);
        expect(await cache.get('a'), bytes(3));
      });
    }
  });

  group('writing and removing', () {
    test('writes to one key apply in the order called', () async {
      final cache = await open();
      final writes = [
        for (var i = 1; i <= 20; i++) cache.put('a', bytes(1, i)),
      ];
      final read = cache.get('a');
      await Future.wait(writes).soon;
      expect(await read, bytes(1, 20));
      expect(await cache.get('a'), bytes(1, 20));
      expect(names(layout.data), hasLength(1));
    });

    test('writes to different keys all land', () async {
      final cache = await open(memory: 1000);
      await Future.wait([
        for (var i = 0; i < 20; i++) cache.put('$i', bytes(2, i)),
      ]).soon;
      for (var i = 0; i < 20; i++) {
        expect(await cache.get('$i'), bytes(2, i));
      }
      expect(cache.stats.diskBytes, 40);
    });

    test('a read called after a write sees it', () async {
      final cache = await open();
      await cache.put('a', bytes(1));
      final write = cache.put('a', bytes(1, 2));
      final read = cache.get('a');
      final loaded = cache.getOrLoad('a', never);
      expect(await read.soon, bytes(1, 2));
      expect((await loaded.soon).bytes, bytes(1, 2));
      await write;
    });

    test('remove and clear empty both layers, also after a restart', () async {
      var cache = await open();
      await cache.put('a', bytes(1));
      await cache.put('b', bytes(1));
      await cache.put('c', bytes(1));
      expect(await cache.remove('a'), isTrue);
      expect(await cache.remove('a'), isFalse);
      expect(await cache.get('a'), isNull);
      await cache.clear();
      expect(await cache.get('b'), isNull);
      expect(cache.stats.memoryBytes, 0);
      await cache.close().soon;
      cache = await open();
      expect(await cache.get('c'), isNull);
    });
  });

  group('changes during a load', () {
    for (final (name, change, left) in [
      ('remove', (TieredCache c) => c.remove('a'), null),
      ('clear', (TieredCache c) => c.clear(), null),
      ('put', (TieredCache c) => c.put('a', Uint8List.fromList([7])), [7]),
    ]) {
      test('$name wins over what the loader returns', () async {
        var cache = await open();
        final old = gated();
        final waiting = cache.getOrLoad('a', old.load);
        await old.started.soon;
        await change(cache).then((_) {}).soon;
        old.value.complete(bytes(1));
        final result = await waiting.soon;
        expect(result.bytes, bytes(1));
        expect(result.outcome, WriteOutcome.discarded);
        expect(await cache.get('a'), left);
        await cache.close().soon;
        cache = await open();
        expect(await cache.get('a'), left);
      });
    }

    test('a caller after remove starts a new load, not joining the old one',
        () async {
      final cache = await open();
      final old = gated();
      final fresh = gated();
      final first = cache.getOrLoad('a', old.load);
      await old.started.soon;
      await cache.remove('a');
      final second = cache.getOrLoad('a', fresh.load);
      await fresh.started.soon;
      expect(fresh.calls(), 1);
      // The old load finishing must not detach the new one.
      old.value.complete(bytes(1));
      await first.soon;
      final third = cache.getOrLoad('a', never);
      fresh.value.complete(bytes(1, 2));
      expect((await second.soon).bytes, bytes(1, 2));
      expect((await third.soon).bytes, bytes(1, 2));
      expect(await cache.get('a'), bytes(1, 2));
    });

    for (final (name, change) in [
      ('remove', (TieredCache c) => c.remove('a')),
      ('clear', (TieredCache c) => c.clear()),
    ]) {
      test('$name during the commit of a load still wins', () async {
        final cache = await open();
        final paused = pause(cache, WriteStep.dataRenamed);
        final loading = cache.getOrLoad('a', () async => bytes(1));
        await paused.reached.soon;
        final changed = change(cache).then((_) {});
        final read = cache.get('a');
        paused.release.complete();
        await changed.soon;
        expect(await read.soon, isNull);
        expect((await loading.soon).bytes, bytes(1));
        expect(cache.stats.memoryBytes, 0);
        expect(cache.stats.diskEntries, 0);
      });
    }

    test('put during the commit of a load ends with the put', () async {
      final cache = await open();
      final paused = pause(cache, WriteStep.dataRenamed);
      final loading = cache.getOrLoad('a', () async => bytes(1));
      await paused.reached.soon;
      final put = cache.put('a', bytes(1, 2));
      paused.release.complete();
      await put.soon;
      await loading.soon;
      expect(await cache.get('a'), bytes(1, 2));
    });
  });

  group('closing', () {
    test('fails waiting callers and ignores a loader that finishes late',
        () async {
      var cache = await open();
      final loader = gated();
      final calls = [
        for (var i = 0; i < 3; i++)
          expectLater(cache.getOrLoad('a', loader.load),
              throwsA(isA<CacheClosedException>())),
      ];
      await loader.started.soon;
      await cache.close().soon;
      await Future.wait(calls).soon;
      loader.value.complete(bytes(1));
      await pumpEventQueue();
      cache = await open();
      expect(await cache.get('a'), isNull);
    });

    test('a loader is not started once closed', () async {
      final cache = await open();
      final loader = gated();
      final waiting = expectLater(cache.getOrLoad('a', loader.load),
          throwsA(isA<CacheClosedException>()));
      await cache.close().soon;
      await waiting.soon;
      await pumpEventQueue();
      expect(loader.calls(), 0);
    });

    test('also fails callers of a load that was superseded', () async {
      final cache = await open();
      final loader = gated();
      final waiting = expectLater(cache.getOrLoad('a', loader.load),
          throwsA(isA<CacheClosedException>()));
      await loader.started.soon;
      await cache.remove('a');
      await cache.close().soon;
      await waiting.soon;
    });

    test('lets writes and removals that were already called finish', () async {
      var cache = await open();
      await cache.put('gone', bytes(1));
      final queued = <Future<Object>>[
        cache.put('a', bytes(1)),
        cache.put('a', bytes(1, 2)),
        cache.remove('gone'),
      ];
      final cleared = cache.clear();
      final after = cache.put('b', bytes(1));
      final closing = cache.close();
      await cleared.soon;
      expect(await after.soon, WriteOutcome.stored);
      expect(await Future.wait(queued).soon,
          [WriteOutcome.stored, WriteOutcome.stored, true]);
      await closing.soon;
      cache = await open();
      expect(await cache.get('a'), isNull);
      expect(await cache.get('b'), bytes(1));
      expect(await cache.get('gone'), isNull);
    });

    test('lets a read that was already called find the entry', () async {
      var cache = await open();
      await cache.put('a', bytes(1));
      await cache.close().soon;
      cache = await open();
      final reads = [cache.get('a'), cache.get('a')];
      final closing = cache.close();
      expect(await Future.wait(reads).soon, [bytes(1), bytes(1)]);
      await closing.soon;
    });

    test('lets a write that has started finish', () async {
      var cache = await open();
      final paused = pause(cache, WriteStep.dataRenamed);
      final write = cache.put('a', bytes(1));
      await paused.reached.soon;
      var closed = false;
      final closing = cache.close().soon.then((_) => closed = true);
      await pumpEventQueue();
      expect(closed, isFalse);
      paused.release.complete();
      expect(await write.soon, WriteOutcome.stored);
      await closing;
      cache = await open();
      expect(await cache.get('a'), bytes(1));
    });

    test('a failure to close reaches callers in every error zone', () async {
      // Not open(): its tear-down would report the same failure again.
      final cache = await TieredCache.open(directory);
      cache.disk.onRelease =
          () async => throw const FileSystemException('cannot release');
      final first = expectLater(
          cache.close().soon, throwsA(isA<CacheStorageException>()));
      final seen = Completer<Object>();
      unawaited(runZonedGuarded(() async {
        try {
          await cache.close();
        } catch (error) {
          seen.complete(error);
        }
      }, (error, stack) {}));
      await first;
      expect(await seen.future.soon, isA<CacheStorageException>());
      // The directory can be opened again.
      await (await open()).close().soon;
    });

    test('refuses later calls, and can be called twice', () async {
      final cache = await open();
      await cache.put('a', bytes(1));
      await cache.close().soon;
      await cache.close().soon;
      for (final call in <Future<Object?> Function()>[
        () => cache.get('a'),
        () => cache.getOrLoad('a', never),
        () => cache.put('a', bytes(1)),
        () => cache.remove('a'),
        cache.clear,
      ]) {
        await expectLater(call(), throwsA(isA<CacheClosedException>()));
      }
    });

    test('rejects an empty key', () async {
      final cache = await open();
      await expectLater(cache.get(''), throwsArgumentError);
      await expectLater(cache.getOrLoad('', never), throwsArgumentError);
      await expectLater(cache.put('', bytes(1)), throwsArgumentError);
      await expectLater(cache.remove(''), throwsArgumentError);
    });
  });

  group('disk read failures', () {
    /// Stores 'a' and locks its data file, with memory off.
    Future<(TieredCache, Future<void> Function())> locked() async {
      final cache = await open(memory: 0);
      await cache.put('a', bytes(5));
      final entry = (await cache.disk.lookup('a'))!;
      final handle = await entry.file.open(mode: FileMode.append);
      await handle.lock(FileLock.exclusive, 0, 1 << 30);
      var released = false;
      Future<void> release() async {
        if (released) return;
        released = true;
        await handle.unlock(0, 1 << 30);
        await handle.close();
      }

      addTearDown(release);
      return (cache, release);
    }

    test('get reports the failure and the entry survives', () async {
      final (cache, release) = await locked();
      await expectLater(
          cache.get('a').soon, throwsA(isA<CacheStorageException>()));
      await release();
      expect(await cache.get('a'), bytes(5));
    });

    test('getOrLoad falls back to the loader and reports the failure',
        () async {
      final (cache, _) = await locked();
      final result = await cache.getOrLoad('a', () async => bytes(5, 2)).soon;
      expect(result.source, CacheSource.network);
      expect(result.bytes, bytes(5, 2));
      expect(result.storageError, isNotNull);
    });
  }, testOn: 'windows');

  test('a removal the disk refuses leaves the entry in place', () async {
    final cache = await open();
    await cache.put('a', bytes(5));
    final handle = layout.metaFile(DiskLayout.hashOf('a')).openSync();
    await expectLater(cache.remove('a'), throwsA(isA<CacheStorageException>()));
    expect(await cache.get('a'), bytes(5));
    await expectLater(cache.clear(), throwsA(isA<CacheStorageException>()));
    expect(cache.stats.memoryBytes, 0);
    expect(await cache.get('a'), bytes(5));
    handle.closeSync();
  }, testOn: 'windows');
}
