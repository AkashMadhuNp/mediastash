import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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

  Future<DiskCache> open({
    int maxBytes = 100,
    InvalidationTracker? tracker,
  }) async {
    final cache = await DiskCache.open(directory,
        maxBytes: maxBytes, invalidations: tracker, clock: () => now);
    addTearDown(() => closeInTime(cache));
    return cache;
  }

  Stream<List<int>> of(List<int> bytes) => Stream.value(bytes);
  List<int> filled(int length, [int value = 1]) => List.filled(length, value);

  Future<List<int>?> read(DiskCache cache, String key) async =>
      (await cache.read(key))?.bytes;

  group('storing and reading', () {
    test('returns what was written, also after reopening', () async {
      var cache = await open();
      expect(await cache.write('a', of([1, 2, 3])), WriteOutcome.stored);
      expect(await read(cache, 'a'), [1, 2, 3]);
      expect(await read(cache, 'b'), isNull);
      final entry = (await cache.lookup('a'))!;
      expect(entry.sizeBytes, 3);
      expect(await entry.file.readAsBytes(), [1, 2, 3]);
      await cache.close();

      cache = await open();
      expect(await read(cache, 'a'), [1, 2, 3]);
      expect(cache.sizeBytes, 3);
      expect(cache.length, 1);
    });

    test('never writes the key to disk', () async {
      const key = 'https://example.com/a.jpg?token=top-secret';
      final cache = await open();
      await cache.write(key, of([1]));
      final meta = layout.metaFile(DiskLayout.hashOf(key)).readAsStringSync();
      expect(meta, isNot(contains('secret')));
      expect((jsonDecode(meta) as Map).keys,
          unorderedEquals(['v', 'file', 'size', 'created', 'expires']));
    });

    test('keys that look like paths stay inside the cache', () async {
      final cache = await open();
      await cache.write('../../escape', of([1]));
      expect(await read(cache, '../../escape'), [1]);
      expect(names(directory), [DiskLayout.folderName]);
    });

    test('replaces an entry and deletes the old file', () async {
      final cache = await open();
      await cache.write('a', of(filled(10)));
      await cache.write('a', of(filled(4, 2)));
      expect(await read(cache, 'a'), filled(4, 2));
      expect(cache.sizeBytes, 4);
      expect(names(layout.data), hasLength(1));
      expect(names(layout.temp), isEmpty);
    });

    test('remove and clear delete files', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      await cache.write('b', of([2]));
      expect(await cache.remove('a'), isTrue);
      expect(await cache.remove('a'), isFalse);
      expect(await read(cache, 'b'), [2]);
      await cache.clear();
      expect(cache.length, 0);
      expect(cache.sizeBytes, 0);
      expect(names(layout.entries), isEmpty);
      expect(names(layout.data), isEmpty);
    });

    test('drops an entry once it expires', () async {
      final cache = await open();
      final expiresAt = now.add(const Duration(hours: 1));
      await cache.write('a', of([1]), expiresAt: expiresAt);
      now = expiresAt.subtract(const Duration(microseconds: 1));
      expect((await cache.read('a'))!.expiresAt, expiresAt);
      now = expiresAt;
      expect(await cache.read('a'), isNull);
      expect(names(layout.data), isEmpty);
    });

    test('a data file swapped for a link is not followed', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      final outside = File('${(await sandbox()).path}/mine')
        ..writeAsBytesSync([9]);
      final file = (await cache.lookup('a'))!.file..deleteSync();
      if (!await linkFile(file.path, outside)) return;
      expect(await cache.read('a'), isNull);
      expect(outside.readAsBytesSync(), [9]);
    });

    test('a truncated or missing data file is a miss', () async {
      final cache = await open();
      await cache.write('a', of([1, 2, 3]));
      await cache.write('b', of([1]));
      (await cache.lookup('a'))!.file.writeAsBytesSync([1]);
      (await cache.lookup('b'))!.file.deleteSync();
      expect(await cache.read('a'), isNull);
      expect(await cache.read('b'), isNull);
      expect(cache.length, 0);
      expect(names(layout.entries), isEmpty);
    });
  });

  group('rejected content', () {
    test('empty content removes the older entry', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      expect(await cache.write('a', const Stream.empty()), WriteOutcome.empty);
      expect(await cache.read('a'), isNull);
      expect(names(layout.temp), isEmpty);
    });

    for (final expected in [0, null]) {
      test('empty content is empty on an over-budget cache, length $expected',
          () async {
        var cache = await open(maxBytes: 10);
        await cache.write('a', of(filled(6)));
        await cache.write('b', of(filled(4)));
        await closeInTime(cache);
        cache = await open(maxBytes: 3);
        expect(
          await cache.write('a', of(<int>[]), expectedLength: expected),
          WriteOutcome.empty,
        );
        expect(await cache.read('a'), isNull);
      });
    }

    test('a wrong length keeps the older entry', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      for (final expected in [2, 4]) {
        expect(
          await cache.write('a', of([7, 7, 7]), expectedLength: expected),
          WriteOutcome.incomplete,
        );
      }
      expect(await read(cache, 'a'), [1]);
      expect(names(layout.temp), isEmpty);
      expect(names(layout.data), hasLength(1));
    });
  });

  group('capacity', () {
    test('accepts exactly the maximum', () async {
      final cache = await open(maxBytes: 10);
      expect(await cache.write('a', of(filled(10))), WriteOutcome.stored);
    });

    test('stops reading as soon as the limit is passed', () async {
      final cache = await open(maxBytes: 10);
      await cache.write('a', of([1]));
      var sent = 0;
      var largestTemp = 0;
      var cancelled = false;
      Stream<List<int>> endless() async* {
        try {
          while (true) {
            for (final file in layout.temp.listSync().whereType<File>()) {
              final length = file.lengthSync();
              if (length > largestTemp) largestTemp = length;
            }
            sent++;
            yield filled(4);
          }
        } finally {
          cancelled = true;
        }
      }

      expect(await cache.write('a', endless()), WriteOutcome.tooLarge);
      await pumpEventQueue();
      expect(sent, 3);
      expect(largestTemp, lessThanOrEqualTo(10));
      expect(cancelled, isTrue);
      expect(await read(cache, 'a'), [1]);
      expect(names(layout.temp), isEmpty);
    });

    test('refuses a declared length without reading', () async {
      final cache = await open(maxBytes: 10);
      var listened = false;
      final source = StreamController<List<int>>(onListen: () {
        listened = true;
      });
      expect(await cache.write('a', source.stream, expectedLength: 11),
          WriteOutcome.tooLarge);
      expect(listened, isTrue);
      expect(source.hasListener, isFalse);
      expect(names(layout.temp), isEmpty);
    });

    test('counts stored entries against the space left', () async {
      final cache = await open(maxBytes: 10);
      await cache.write('a', of(filled(6)));
      expect(await cache.write('b', of(filled(5))), WriteOutcome.full);
      expect(await cache.write('b', of(filled(4))), WriteOutcome.stored);
      await cache.remove('a');
      expect(await cache.write('c', of(filled(6))), WriteOutcome.stored);
    });

    test('counts writes in progress against the space left', () async {
      final cache = await open(maxBytes: 10);
      final slow = StreamController<List<int>>();
      final first = cache.write('a', slow.stream);
      slow.add(filled(6));
      // Content reaches the temporary file only once its space is taken. The
      // file is opened first, which pumping the event queue does not wait for.
      while (!DiskLayout(directory)
          .temp
          .listSync()
          .any((file) => file is File && file.lengthSync() == 6)) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      expect(await cache.write('b', of(filled(5))), WriteOutcome.full);
      await slow.close();
      expect(await first, WriteOutcome.stored);
      expect(await cache.write('b', of(filled(4))), WriteOutcome.stored);
      expect(cache.sizeBytes, 10);
    });

    test('a failed write gives its space back', () async {
      final cache = await open(maxBytes: 10);
      Stream<List<int>> failing() async* {
        yield filled(8);
        throw StateError('lost connection');
      }

      await expectLater(cache.write('a', failing()), throwsStateError);
      expect(await cache.write('b', of(filled(10))), WriteOutcome.stored);
    });

    test('streams a large file in chunks', () async {
      const chunks = 128;
      final chunk = Uint8List(64 * 1024)..fillRange(0, 64 * 1024, 7);
      final cache = await open(maxBytes: chunks * chunk.length);
      final outcome = await cache.write(
        'big',
        Stream.fromIterable(List.filled(chunks, chunk)),
        expectedLength: chunks * chunk.length,
      );
      expect(outcome, WriteOutcome.stored);
      final bytes = (await read(cache, 'big'))!;
      expect(bytes, hasLength(chunks * chunk.length));
      expect(bytes.every((byte) => byte == 7), isTrue);
    });
  });

  group('interrupted writes', () {
    for (final step in WriteStep.values) {
      test('after ${step.name}, recovery leaves one whole version', () async {
        final cache = await open();
        await cache.write('a', of([1]));
        final crashed = await sandbox();
        cache.onStep = (reached) async {
          if (reached == step) snapshot(directory, crashed);
        };
        await cache.write('a', of([2, 2]));

        final recovered = await DiskCache.open(crashed, maxBytes: 100);
        addTearDown(() => closeInTime(recovered));
        final crashedLayout = DiskLayout(crashed);
        expect(await read(recovered, 'a'),
            step == WriteStep.committed ? [2, 2] : [1]);
        expect(names(crashedLayout.temp), isEmpty);
        expect(names(crashedLayout.data), hasLength(1));
        expect(names(crashedLayout.entries), hasLength(1));
      });

      test('an error at ${step.name} leaves a consistent cache', () async {
        final cache = await open();
        await cache.write('a', of([1]));
        cache.onStep = (reached) async {
          if (reached == step) {
            throw const FileSystemException('No space left on device');
          }
        };
        await expectLater(cache.write('a', of([2, 2])),
            throwsA(isA<CacheStorageException>()));
        cache.onStep = null;
        expect(
            await read(cache, 'a'), step == WriteStep.committed ? [2, 2] : [1]);
        expect(names(layout.temp), isEmpty);
      });
    }

    test('a crash during streaming leaves the old version', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      final crashed = await sandbox();
      Stream<List<int>> content() async* {
        yield [2];
        yield [2];
        snapshot(directory, crashed);
      }

      await cache.write('a', content());
      expect(names(DiskLayout(crashed).temp), hasLength(1));
      final recovered = await DiskCache.open(crashed, maxBytes: 100);
      addTearDown(() => closeInTime(recovered));
      expect(await read(recovered, 'a'), [1]);
      expect(names(DiskLayout(crashed).temp), isEmpty);
    });

    test('a failing metadata replacement keeps the old entry', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      final meta = layout.metaFile(DiskLayout.hashOf('a'));
      final original = meta.readAsBytesSync();
      cache.onStep = (step) async {
        // A folder in the way makes the rename fail on every platform.
        if (step == WriteStep.metaWritten) {
          meta.deleteSync();
          Directory(meta.path).createSync();
        }
      };
      await expectLater(
          cache.write('a', of([2, 2])), throwsA(isA<CacheStorageException>()));
      expect(names(layout.data), hasLength(1));
      expect(names(layout.temp), isEmpty);
      Directory(meta.path).deleteSync();
      meta.writeAsBytesSync(original);
      expect(await read(cache, 'a'), [1]);
    });

    test('a failed replacement leaves the old metadata on disk', () async {
      var cache = await open();
      await cache.write('a', of([1]));
      final meta = layout.metaFile(DiskLayout.hashOf('a'));
      final original = meta.readAsBytesSync();
      cache.onStep = (step) async {
        // Without its temporary file, the rename cannot happen.
        if (step == WriteStep.metaWritten) {
          layout.temp.listSync().single.deleteSync();
        }
      };
      await expectLater(
          cache.write('a', of([2, 2])), throwsA(isA<CacheStorageException>()));
      expect(meta.readAsBytesSync(), original);

      // Reopen, so that nothing is answered from memory.
      await closeInTime(cache);
      cache = await open();
      expect(await read(cache, 'a'), [1]);
    });

    test('a source error passes through and keeps the old entry', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      const error = FileSystemException('from the source, not the cache');
      await expectLater(
          cache.write('a', Stream.error(error)), throwsA(same(error)));
      expect(await read(cache, 'a'), [1]);
      expect(names(layout.temp), isEmpty);
    });
  });

  group('concurrency', () {
    test('remove during a write wins', () async {
      final cache = await open();
      final source = StreamController<List<int>>();
      final write = cache.write('a', source.stream);
      source.add([1]);
      await cache.remove('a');
      await source.close();
      expect(await write, WriteOutcome.discarded);
      expect(await cache.read('a'), isNull);
      expect(names(layout.data), isEmpty);
      expect(names(layout.temp), isEmpty);
    });

    test('remove during the commit wins', () async {
      final cache = await open();
      late Future<bool> removed;
      cache.onStep = (step) async {
        if (step == WriteStep.dataRenamed) removed = cache.remove('a');
      };
      await cache.write('a', of([1]));
      await removed;
      expect(await cache.read('a'), isNull);
      expect(names(layout.data), isEmpty);
    });

    test('a ticket voided before the write stores nothing', () async {
      final tracker = InvalidationTracker();
      final cache = await open(tracker: tracker);
      final ticket = tracker.begin('a');
      await cache.remove('a');
      expect(await cache.write('a', of([1]), ticket: ticket),
          WriteOutcome.discarded);
    });

    test('clear during writes wins', () async {
      final cache = await open();
      await cache.write('old', of([1]));
      final source = StreamController<List<int>>();
      final write = cache.write('a', source.stream);
      source.add([1]);
      await cache.clear();
      await source.close();
      expect(await write, WriteOutcome.discarded);
      expect(cache.length, 0);
    });

    test('the write that finishes last wins', () async {
      final cache = await open();
      final slow = StreamController<List<int>>();
      final first = cache.write('a', slow.stream);
      await cache.write('a', of([2]));
      slow.add([3]);
      await slow.close();
      await first;
      expect(await read(cache, 'a'), [3]);
      expect(names(layout.data), hasLength(1));
    });

    test('many parallel writes of one key leave one file', () async {
      final cache = await open();
      await Future.wait([
        for (var i = 1; i <= 20; i++) cache.write('a', of([i])),
      ]);
      expect(await read(cache, 'a'), hasLength(1));
      expect(cache.sizeBytes, 1);
      expect(names(layout.data), hasLength(1));
    });

    test('a slow download does not block reading the old entry', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      final source = StreamController<List<int>>();
      final write = cache.write('a', source.stream);
      expect(await read(cache, 'a'), [1]);
      await source.close();
      await write;
    });
  });

  group('closing', () {
    test('interrupts a stalled write and releases the directory', () async {
      final cache = await open();
      final never = Completer<void>();
      Stream<List<int>> stalled() async* {
        yield [1];
        await never.future;
      }

      final write = expectLater(
          cache.write('a', stalled()), throwsA(isA<CacheClosedException>()));
      await pumpEventQueue();
      await closeInTime(cache);
      await write;
      expect(names(layout.temp), isEmpty);
      expect((await open()).length, 0);
    });

    test('interrupts a source that never sends anything', () async {
      final cache = await open();
      final silent = StreamController<List<int>>();
      final write = expectLater(cache.write('a', silent.stream),
          throwsA(isA<CacheClosedException>()));
      await pumpEventQueue();
      await closeInTime(cache);
      await write;
      expect(silent.hasListener, isFalse);
      expect(names(layout.temp), isEmpty);
    });

    test('interrupts a write that has only just been called', () async {
      final cache = await open();
      final silent = StreamController<List<int>>();
      final write = expectLater(cache.write('a', silent.stream),
          throwsA(isA<CacheClosedException>()));
      await closeInTime(cache);
      await write;
      expect(names(layout.temp), isEmpty);
    });

    test('lets a write queued behind a commit finish', () async {
      final cache = await open();
      final gate = Completer<void>();
      final reached = Completer<void>();
      final streamed = Completer<void>();
      var written = 0;
      cache.onStep = (step) async {
        if (step == WriteStep.dataWritten && ++written == 2) {
          streamed.complete();
        }
        if (step == WriteStep.dataRenamed && !reached.isCompleted) {
          reached.complete();
          await gate.future;
        }
      };
      final first = cache.write('a', of([1]));
      await reached.future;
      final second = cache.write('a', of([2]));
      // Once the second has finished streaming it goes on to queue for the lock.
      await streamed.future;
      await pumpEventQueue();
      final closing = closeInTime(cache);
      gate.complete();
      expect(await first, WriteOutcome.stored);
      expect(await second, WriteOutcome.stored);
      await closing;
      expect(await read(await open(), 'a'), [2]);
    });

    test('waits for a commit that has started', () async {
      final cache = await open();
      final gate = Completer<void>();
      final reached = Completer<void>();
      cache.onStep = (step) async {
        if (step == WriteStep.dataRenamed) {
          reached.complete();
          await gate.future;
        }
      };
      final write = cache.write('a', of([1]));
      await reached.future;
      var closed = false;
      final closing = closeInTime(cache).then((_) => closed = true);
      await pumpEventQueue();
      expect(closed, isFalse);
      gate.complete();
      expect(await write, WriteOutcome.stored);
      await closing;
      expect(await read(await open(), 'a'), [1]);
    });

    test('refuses later calls, and can be called twice', () async {
      final cache = await open();
      await cache.close();
      await cache.close();
      for (final call in <Future<Object?> Function()>[
        () => cache.lookup('a'),
        () => cache.read('a'),
        () => cache.write('a', of([1])),
        () => cache.remove('a'),
        cache.clear,
      ]) {
        await expectLater(call(), throwsA(isA<CacheClosedException>()));
      }
    });
  });

  group('opening', () {
    test('refuses a second instance until the first closes', () async {
      final first = await open();
      await expectLater(open(), throwsA(isA<CacheStorageException>()));
      await first.close();
      await open();
    });

    test('rejects bad arguments', () async {
      await expectLater(open(maxBytes: 0), throwsArgumentError);
      final cache = await open();
      await expectLater(cache.read(''), throwsArgumentError);
    });

    test('refuses a linked folder and leaves its target alone', () async {
      final outside = await sandbox();
      File('${outside.path}/keep').writeAsStringSync('keep');
      layout.root.createSync(recursive: true);
      await Link(layout.data.path).create(outside.absolute.path);
      await expectLater(open(), throwsA(isA<CacheStorageException>()));
      expect(names(outside), ['keep']);
    });

    test('reports a file where the folder should be', () async {
      File(layout.root.path).writeAsStringSync('mine');
      await expectLater(open(), throwsA(isA<CacheStorageException>()));
      expect(File(layout.root.path).readAsStringSync(), 'mine');
    });
  });

  group('Windows file locking', () {
    test('a data file in use is left, still counted, and cleaned up later',
        () async {
      var cache = await open(maxBytes: 10);
      await cache.write('a', of(filled(6)));
      final file = (await cache.lookup('a'))!.file;
      final handle = file.openSync();
      expect(await cache.remove('a'), isTrue);
      expect(await cache.read('a'), isNull);
      expect(file.existsSync(), isTrue);
      expect(await cache.write('b', of(filled(5))), WriteOutcome.full);
      handle.closeSync();
      await cache.close();
      cache = await open(maxBytes: 10);
      expect(file.existsSync(), isFalse);
      expect(await cache.write('b', of(filled(5))), WriteOutcome.stored);
    });

    test('metadata held open keeps the old entry', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      final handle = layout.metaFile(DiskLayout.hashOf('a')).openSync();
      await expectLater(
          cache.write('a', of([2, 2])), throwsA(isA<CacheStorageException>()));
      await expectLater(
          cache.remove('a'), throwsA(isA<CacheStorageException>()));
      expect(await read(cache, 'a'), [1]);
      handle.closeSync();
      expect(await cache.write('a', of([2, 2])), WriteOutcome.stored);
    });

    test('a replacement succeeds once a brief reader lets go', () async {
      final cache = await open();
      await cache.write('a', of([1]));
      late RandomAccessFile handle;
      cache.onStep = (step) async {
        if (step != WriteStep.metaWritten) return;
        handle = layout.metaFile(DiskLayout.hashOf('a')).openSync();
        Timer(const Duration(milliseconds: 5), handle.closeSync);
      };
      expect(await cache.write('a', of([2])), WriteOutcome.stored);
    });
  }, testOn: 'windows');
}
