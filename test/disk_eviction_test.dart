import 'dart:async';
import 'dart:io';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/disk/disk_cache.dart';
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/internal/invalidation_tracker.dart';
import 'package:test/test.dart';

import 'disk_test_support.dart';

void main() {
  late Directory directory;
  late DiskLayout layout;
  late DateTime now;
  setUp(() async {
    directory = await sandbox();
    layout = DiskLayout(directory);
    now = DateTime.utc(2026, 1, 1);
  });

  Future<DiskCache> open(
      {int maxBytes = 10, InvalidationTracker? tracker}) async {
    final cache = await DiskCache.open(directory,
        maxBytes: maxBytes, invalidations: tracker, clock: () => now);
    addTearDown(() => closeInTime(cache));
    return cache;
  }

  void later([Duration by = const Duration(seconds: 2)]) => now = now.add(by);

  /// Writes [size] bytes of known length, as the cache above does.
  Future<WriteOutcome> put(DiskCache cache, String key, int size,
      {Duration? ttl}) async {
    later();
    return cache
        .write(key, Stream.value(List.filled(size, 1)),
            expectedLength: size, expiresAt: ttl == null ? null : now.add(ttl))
        .timeout(const Duration(seconds: 5));
  }

  /// Which of [keys] are entries, without counting as a use of them.
  List<String> kept(List<String> keys) => [
        for (final key in keys)
          if (layout.metaFile(DiskLayout.hashOf(key)).existsSync()) key,
      ];

  /// Bytes of content actually on disk, in committed and temporary files.
  ///
  /// Metadata being written is not content. It is told apart by its size, as
  /// opening a file that a writer is working on can fail on Windows.
  int bytesOnDisk() {
    var total = 0;
    for (final folder in [layout.data, layout.temp]) {
      for (final file in folder.listSync().whereType<File>()) {
        try {
          final length = file.lengthSync();
          if (folder == layout.data || length < 64) total += length;
        } on FileSystemException {
          // Gone since it was listed.
        }
      }
    }
    return total;
  }

  File dataOf(String key) => layout.data
      .listSync()
      .whereType<File>()
      .singleWhere((f) => f.path.contains(DiskLayout.hashOf(key)));

  /// Makes deleting the files of [keys] fail: their data, or their metadata.
  void refuseToDelete(DiskCache cache, Iterable<String> keys,
      {String suffix = '.data'}) {
    final hashes = [for (final key in keys) DiskLayout.hashOf(key)];
    cache.onDelete = (file) async {
      if (file.path.endsWith(suffix) && hashes.any(file.path.contains)) {
        throw const FileSystemException('in use');
      }
    };
  }

  group('what is evicted', () {
    test('is the least recently used, and only as much as needed', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      expect(await put(cache, 'd', 4), WriteOutcome.stored);
      expect(kept(['a', 'b', 'c', 'd']), ['b', 'c', 'd']);
      expect(cache.sizeBytes, 10);
      expect(cache.evictions, 1);
      expect(bytesOnDisk(), 10);
    });

    for (final (name, use) in <(String, Future<void> Function(DiskCache))>[
      ('read', (c) => c.read('a')),
      ('lookup', (c) => c.lookup('a')),
      ('touch', (c) async => c.touch('a')),
    ]) {
      test('takes account of a $name', () async {
        final cache = await open();
        await put(cache, 'a', 3);
        await put(cache, 'b', 3);
        await put(cache, 'c', 3);
        later();
        await use(cache);
        await put(cache, 'd', 4);
        expect(kept(['a', 'b', 'c', 'd']), ['a', 'c', 'd']);
      });
    }

    test('counts a replacement as a use', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'a', 3);
      await put(cache, 'c', 5);
      expect(kept(['a', 'b', 'c']), ['a', 'c']);
    });

    test('is a stale entry first, however recently used', () async {
      final cache = await open();
      await put(cache, 'old', 3);
      await put(cache, 'stale', 3, ttl: const Duration(minutes: 1));
      later();
      cache.touch('stale');
      later(const Duration(minutes: 2));
      await put(cache, 'new', 5);
      expect(kept(['old', 'stale', 'new']), ['old', 'new']);
      // Removing something stale is not counted as an eviction.
      expect(cache.evictions, 0);
    });

    test('is stale entries first, then fresh ones', () async {
      final cache = await open();
      await put(cache, 'old', 3);
      await put(cache, 'stale', 3, ttl: const Duration(seconds: 1));
      await put(cache, 'newer', 3);
      await put(cache, 'big', 7);
      expect(kept(['old', 'stale', 'newer', 'big']), ['newer', 'big']);
      expect(cache.evictions, 1);
    });

    test('is never the key being written', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      // 'a' is the oldest, but 'b' goes.
      expect(await put(cache, 'a', 6), WriteOutcome.stored);
      expect(kept(['a', 'b']), ['a']);
    });

    test('brings a lowered budget back within its limit', () async {
      var cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      await closeInTime(cache);
      cache = await open(maxBytes: 5);
      expect(await put(cache, 'c', 1), WriteOutcome.stored);
      expect(kept(['a', 'b', 'c']), ['b', 'c']);
    });
  });

  group('nothing is evicted', () {
    test('for content over the capacity', () async {
      final cache = await open();
      await put(cache, 'a', 8);
      expect(await put(cache, 'b', 11), WriteOutcome.tooLarge);
      expect(await cache.write('b', Stream.value(List.filled(11, 1))),
          WriteOutcome.tooLarge);
      expect(kept(['a', 'b']), ['a']);
      expect(cache.evictions, 0);
    });

    test('when even everything evictable would not be enough', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      final source = StreamController<List<int>>();
      final running = cache.write('slow', source.stream, expectedLength: 6);
      // Its space is taken before any content arrives.
      await pumpEventQueue();
      expect(await put(cache, 'b', 5), WriteOutcome.full);
      expect(kept(['a', 'b']), ['a']);
      expect(cache.evictions, 0);
      source.add(List.filled(6, 1));
      await source.close();
      expect(await running, WriteOutcome.stored);
    });

    test('when only the old value of the key stands in the way', () async {
      final cache = await open();
      await put(cache, 'a', 6);
      await put(cache, 'b', 2);
      expect(await put(cache, 'a', 5), WriteOutcome.full);
      expect(kept(['a', 'b']), ['a', 'b']);
    });

    test('for content of unknown length', () async {
      final cache = await open();
      await put(cache, 'a', 8);
      expect(
          await cache.write('b', Stream.value([1, 2, 3])), WriteOutcome.full);
      expect(kept(['a', 'b']), ['a']);
    });

    test('for a write that was already removed', () async {
      final tracker = InvalidationTracker();
      final cache = await open(tracker: tracker);
      await put(cache, 'a', 8);
      final ticket = tracker.begin('b');
      tracker.invalidate('b');
      expect(
          await cache.write('b', Stream.value([1, 1, 1, 1, 1]),
              expectedLength: 5, ticket: ticket),
          isNot(WriteOutcome.stored));
      expect(kept(['a']), ['a']);
    });

    test('further once the write is removed', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      cache.onVictim = (_) => unawaited(cache.remove('x'));
      expect(await put(cache, 'x', 8), isNot(WriteOutcome.stored));
      expect(kept(['a', 'b', 'x']), ['a', 'b']);
    });

    test('for unreadable metadata, whose data counts but stays', () async {
      var cache = await open();
      await put(cache, 'held', 3);
      await put(cache, 'a', 3);
      await closeInTime(cache);
      final meta = layout.metaFile(DiskLayout.hashOf('held'))..deleteSync();
      Directory(meta.path).createSync();

      cache = await open();
      expect(await put(cache, 'b', 8), WriteOutcome.full);
      expect(kept(['a']), ['a']);
      // With room for it beside the held data, eviction does happen.
      expect(await put(cache, 'b', 7), WriteOutcome.stored);
      expect(kept(['a', 'b']), ['b']);
      expect(bytesOnDisk(), 10);
    });
  });

  group('a file that cannot be deleted', () {
    test('still counts, and the next entry is evicted', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      refuseToDelete(cache, ['a']);
      expect(await put(cache, 'd', 4), WriteOutcome.stored);
      expect(kept(['a', 'b', 'c', 'd']), ['c', 'd']);
      expect(bytesOnDisk(), 10);
      // The stuck bytes of 'a' leave room for 7 only.
      expect(await put(cache, 'e', 8), WriteOutcome.full);
      expect(kept(['c', 'd']), ['c', 'd']);
    });

    test('is deleted by a later eviction once it can be', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      refuseToDelete(cache, ['a']);
      await cache.remove('a');
      expect(dataOf('a').existsSync(), isTrue);
      cache.onDelete = null;
      expect(await put(cache, 'c', 6), WriteOutcome.stored);
      expect(kept(['b', 'c']), ['b', 'c']);
      expect(bytesOnDisk(), 10);
    });

    test('that is metadata keeps its entry, and the next one goes', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      refuseToDelete(cache, ['a'], suffix: '.meta');
      expect(await put(cache, 'c', 4), WriteOutcome.stored);
      expect(kept(['a', 'b', 'c']), ['a', 'c']);
      expect(cache.evictions, 1);
    });

    test('ends in full when there is no other', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      refuseToDelete(cache, ['a', 'b'], suffix: '.meta');
      expect(await put(cache, 'c', 4), WriteOutcome.full);
      expect(kept(['a', 'b', 'c']), ['a', 'b']);
      expect(bytesOnDisk(), 8);
    });

    test('stops an eviction that can no longer succeed', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      refuseToDelete(cache, ['a'], suffix: '.meta');
      // Both would have to go; 'a' cannot, so 'b' stays.
      expect(await put(cache, 'c', 8), WriteOutcome.full);
      expect(kept(['a', 'b']), ['a', 'b']);
      expect(cache.evictions, 0);
    });

    test('stops once stuck data makes it impossible', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      refuseToDelete(cache, ['a', 'b', 'c']);
      expect(await put(cache, 'd', 7), WriteOutcome.full);
      // Two are tried before it is certain; the third is spared.
      expect(kept(['a', 'b', 'c']), ['c']);
    });

    test('that is a temporary file still counts', () async {
      final cache = await open();
      refuseToDelete(cache, ['a'], suffix: '.tmp');
      later();
      expect(
          await cache.write('a', Stream.value([1, 1, 1, 1]), expectedLength: 5),
          WriteOutcome.incomplete);
      expect(await put(cache, 'b', 7), WriteOutcome.full);
      expect(await put(cache, 'b', 6), WriteOutcome.stored);
    });

    test('left by a failed commit still counts', () async {
      final cache = await open();
      refuseToDelete(cache, ['a']);
      cache.onStep = (step) async {
        if (step == WriteStep.metaWritten) {
          throw const FileSystemException('no');
        }
      };
      await expectLater(
          put(cache, 'a', 4), throwsA(isA<CacheStorageException>()));
      cache.onStep = null;
      expect(await put(cache, 'b', 7), WriteOutcome.full);
      expect(await put(cache, 'b', 6), WriteOutcome.stored);
    });

    test('at the next open still counts', () async {
      var cache = await open();
      await put(cache, 'a', 6);
      final handle = dataOf('a').openSync();
      addTearDown(handle.closeSync);
      await cache.remove('a');
      await closeInTime(cache);
      cache = await open();
      expect(await put(cache, 'b', 9), WriteOutcome.full);
      expect(await put(cache, 'b', 4), WriteOutcome.stored);
    }, testOn: 'windows');

    test('because a reader holds it open', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      final handle = dataOf('a').openSync();
      addTearDown(handle.closeSync);
      expect(await put(cache, 'c', 4), WriteOutcome.stored);
      expect(kept(['a', 'b', 'c']), ['c']);
      expect(bytesOnDisk(), 8);
    }, testOn: 'windows');
  });

  group('an entry being replaced', () {
    test('is not evicted, and survives a replacement that fails', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      final source = StreamController<List<int>>();
      final replacing = cache.write('a', source.stream, expectedLength: 2);
      await pumpEventQueue();
      expect(await put(cache, 'x', 4), WriteOutcome.stored);
      expect(kept(['a', 'b', 'x']), ['a', 'x']);
      await source.close();
      expect(await replacing, WriteOutcome.incomplete);
      expect(kept(['a', 'x']), ['a', 'x']);
    });

    test('only once a running eviction is over', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      final sources = <StreamController<List<int>>>[];
      final replacing = <Future<WriteOutcome>>[];
      cache.onVictim = (hash) {
        if (hash != DiskLayout.hashOf('a') || replacing.isNotEmpty) return;
        for (final key in ['b', 'c']) {
          final source = StreamController<List<int>>();
          sources.add(source);
          replacing.add(cache.write(key, source.stream, expectedLength: 1));
        }
      };
      expect(await put(cache, 'x', 7), WriteOutcome.stored);
      expect(kept(['a', 'b', 'c', 'x']), ['c', 'x']);
      // The budget is full by now, so these may well be refused.
      for (final source in sources) {
        await source.close();
      }
      await Future.wait(replacing);
    });

    test('a victim that is always in use is given up on', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      var chosen = 0;
      cache.onVictim = (_) {
        chosen++;
        cache.touch('a');
      };
      expect(await put(cache, 'x', 8), WriteOutcome.full);
      expect(chosen, 2);
      expect(kept(['a', 'x']), ['a']);
    });

    test('a victim always in use goes if others already have', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      cache.onVictim = (hash) {
        if (hash == DiskLayout.hashOf('c')) cache.touch('c');
      };
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
      expect(kept(['a', 'b', 'c', 'x']), ['x']);
    });

    test('a victim used once chosen is passed over', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      var used = false;
      cache.onVictim = (hash) {
        if (!used) cache.touch('a');
        used = true;
      };
      expect(await put(cache, 'x', 4), WriteOutcome.stored);
      expect(kept(['a', 'b', 'x']), ['a', 'x']);
    });
  });

  group('writers at the same time', () {
    test('never take more than the capacity', () async {
      final cache = await open();
      var most = 0;
      Future<void> measure() async {
        final size = bytesOnDisk();
        if (size > most) most = size;
      }

      cache.onStep = (_) => measure();
      cache.onDelete = (_) => measure();
      final outcomes = await Future.wait(
          [for (var i = 0; i < 30; i++) put(cache, 'k$i', 3)]);
      await measure();
      expect(most, lessThanOrEqualTo(10));
      expect(outcomes.toSet(),
          everyElement(isIn([WriteOutcome.stored, WriteOutcome.full])));
      expect(outcomes, contains(WriteOutcome.stored));
      expect(cache.sizeBytes, bytesOnDisk());
    });

    test('take turns at evicting', () async {
      final cache = await open();
      await put(cache, 'a', 5);
      await put(cache, 'b', 5);
      final chosen = <String>[];
      cache.onVictim = chosen.add;
      final gate = Completer<void>();
      cache.onDelete = (file) async {
        await gate.future;
      };
      final first = put(cache, 'c', 5);
      final second = put(cache, 'd', 5);
      await pumpEventQueue();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // The second writer has not yet looked for anything to evict.
      expect(chosen, hasLength(1));
      gate.complete();
      expect(await first, WriteOutcome.stored);
      expect(await second, WriteOutcome.stored);
    });

    test('of known length each find room in turn', () async {
      final cache = await open();
      await put(cache, 'a', 5);
      await put(cache, 'b', 5);
      final outcomes =
          await Future.wait([put(cache, 'c', 5), put(cache, 'd', 5)]);
      expect(outcomes, everyElement(WriteOutcome.stored));
      expect(kept(['a', 'b', 'c', 'd']), ['c', 'd']);
    });

    test('cannot use space whose temporary file is still there', () async {
      final cache = await open();
      final deleting = Completer<void>();
      final gate = Completer<void>();
      cache.onDelete = (file) async {
        if (!file.path.endsWith('.tmp') || deleting.isCompleted) return;
        deleting.complete();
        await gate.future;
      };
      later();
      final failing =
          cache.write('a', Stream.value([1, 1, 1, 1, 1, 1]), expectedLength: 7);
      await deleting.future;
      expect(await put(cache, 'b', 5), WriteOutcome.full);
      gate.complete();
      expect(await failing, WriteOutcome.incomplete);
      expect(await put(cache, 'b', 5), WriteOutcome.stored);
    });

    test('waits for a file still being deleted, then evicts nothing', () async {
      final cache = await open();
      await put(cache, 'a', 5);
      await put(cache, 'b', 5);
      final deleting = Completer<void>();
      final gate = Completer<void>();
      cache.onDelete = (file) async {
        if (!file.path.endsWith('.data')) return;
        deleting.complete();
        await gate.future;
      };
      // So that a failure does not leave close waiting for the removal.
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      final removing = cache.remove('b');
      await deleting.future;
      var done = false;
      final writing = put(cache, 'x', 5).whenComplete(() => done = true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      // The space is not free until the file is gone.
      expect(done, isFalse);
      gate.complete();
      await removing;
      expect(await writing, WriteOutcome.stored);
      expect(kept(['a', 'b', 'x']), ['a', 'x']);
      expect(cache.evictions, 0);
    });
  });

  group('during an eviction', () {
    /// Starts a write that needs room and holds its first eviction.
    Future<(Future<WriteOutcome>, Completer<void>)> held(
        DiskCache cache) async {
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      final reached = Completer<void>();
      final gate = Completer<void>();
      cache.onDelete = (_) async {
        if (!reached.isCompleted) reached.complete();
        await gate.future;
      };
      final writing = put(cache, 'd', 10);
      await reached.future;
      return (writing, gate);
    }

    test('close stops the write and evicts no further', () async {
      final cache = await open();
      final (writing, gate) = await held(cache);
      final failure =
          expectLater(writing, throwsA(isA<CacheClosedException>()));
      final closing = closeInTime(cache);
      gate.complete();
      await closing;
      await failure;
      expect(kept(['a', 'b', 'c', 'd']), ['b', 'c']);
      expect(names(layout.temp), isEmpty);
    });

    test('clear waits for it without deadlock', () async {
      final cache = await open();
      final (writing, gate) = await held(cache);
      final clearing = cache.clear();
      gate.complete();
      await clearing.timeout(const Duration(seconds: 5));
      expect(await writing, WriteOutcome.discarded);
      expect(bytesOnDisk(), 0);
    });
  });

  group('recency after reopening', () {
    Future<DiskCache> reopen(DiskCache cache) async {
      await closeInTime(cache);
      return open();
    }

    test('keeps the order of use, not of creation', () async {
      var cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      later();
      await cache.read('a');
      cache = await reopen(cache);
      await put(cache, 'd', 4);
      expect(kept(['a', 'b', 'c', 'd']), ['a', 'c', 'd']);
    });

    test('is written during use, not only on close', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      later(const Duration(minutes: 2));
      cache.touch('a');
      // Waits for the queued write of the time.
      await cache.lookup('a');
      expect(
          dataOf('a')
              .lastModifiedSync()
              .isAfter(dataOf('b').lastModifiedSync()),
          isTrue);
    });

    test('is not written for every hit', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      final before = dataOf('a').lastModifiedSync();
      later(const Duration(seconds: 30));
      cache.touch('a');
      await cache.lookup('a');
      expect(dataOf('a').lastModifiedSync(), before);
      await closeInTime(cache);
      expect(dataOf('a').lastModifiedSync().isAfter(before), isTrue);
    });

    test('is never written through a link', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      final outside = File('${directory.path}/outside')
        ..writeAsBytesSync([1, 2, 3])
        ..setLastModifiedSync(DateTime.utc(2025));
      final before = outside.lastModifiedSync();
      final data = dataOf('a')..deleteSync();
      if (!await linkFile(data.path, outside)) return;
      later(const Duration(minutes: 2));
      cache.touch('a');
      await closeInTime(cache);
      expect(outside.lastModifiedSync(), before);
    });

    test('is by creation where the file times are equal', () async {
      var cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      await closeInTime(cache);
      for (final key in ['a', 'b', 'c']) {
        dataOf(key).setLastModifiedSync(DateTime.utc(2025));
      }
      cache = await open();
      await put(cache, 'd', 4);
      expect(kept(['a', 'b', 'c', 'd']), ['b', 'c', 'd']);
    });
  });
}
