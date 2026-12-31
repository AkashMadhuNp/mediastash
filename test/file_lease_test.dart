@Timeout(Duration(seconds: 60))
library;

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/file_lease.dart';
import 'package:mediastash/src/disk/disk_cache.dart' show DiskCache, WriteStep;
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'disk_test_support.dart';

// No file is held open while the cache might delete it: Windows would refuse,
// which would hide a lease that protects nothing.
void main() {
  late Directory directory;
  late DiskLayout layout;
  var now = DateTime.utc(2026);

  setUp(() async {
    directory = await sandbox();
    layout = DiskLayout(directory);
    now = DateTime.utc(2026);
  });

  Future<DiskCache> open({int maxBytes = 10}) async {
    final cache =
        await DiskCache.open(directory, maxBytes: maxBytes, clock: () => now);
    addTearDown(() => closeInTime(cache));
    return cache;
  }

  Future<WriteOutcome> put(DiskCache cache, String key, int length,
          {int fill = 1, DateTime? expiresAt}) =>
      cache.write(key, Stream.value(List.filled(length, fill)),
          expectedLength: length, expiresAt: expiresAt);

  Future<CacheFileLease> acquire(DiskCache cache, String key) async {
    final lease = (await cache.acquire(key))!;
    addTearDown(lease.release);
    return lease;
  }

  int dataFiles() => names(layout.data).length;

  group('a lease', () {
    test('gives the file of the entry', () async {
      final cache = await open();
      await put(cache, 'a', 4, fill: 7);
      final lease = await acquire(cache, 'a');
      expect(lease.isReleased, isFalse);
      expect(lease.file.readAsBytesSync(), [7, 7, 7, 7]);
    });

    test('is not given for a missing, removed or stale entry', () async {
      final cache = await open();
      expect(await cache.acquire('a'), isNull);
      await put(cache, 'a', 4);
      await cache.remove('a');
      expect(await cache.acquire('a'), isNull);
      await put(cache, 'b', 4, expiresAt: now.add(const Duration(hours: 1)));
      now = now.add(const Duration(hours: 2));
      expect(await cache.acquire('b'), isNull);
      expect(dataFiles(), 0);
    });

    test('hides its file once released, and can be released again', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      final first = lease.release();
      expect(lease.isReleased, isTrue);
      expect(() => lease.file, throwsStateError);
      expect(identical(lease.release(), first), isTrue);
      await first;
      expect(file.existsSync(), isTrue);
    });

    test('counts one release per lease, however often it is called', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      final one = await acquire(cache, 'a');
      final two = await acquire(cache, 'a');
      final file = two.file;
      await cache.remove('a');
      var deletions = 0;
      cache.onDelete = (_) async => deletions++;
      await Future.wait([one.release(), one.release(), one.release()]);
      expect(file.existsSync(), isTrue);
      await Future.wait([two.release(), two.release()]);
      expect(file.existsSync(), isFalse);
      expect(deletions, 1);
    });
  });

  group('eviction', () {
    test('passes over leased entries and keeps the order of the rest',
        () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      final lease = await acquire(cache, 'a');
      // Acquiring is a use, so make 'a' the oldest again.
      cache.touch('b');
      cache.touch('c');
      final chosen = <String>[];
      cache.onVictim = chosen.add;
      expect(await put(cache, 'x', 4), WriteOutcome.stored);
      expect(chosen, [DiskLayout.hashOf('b')]);
      expect(lease.file.existsSync(), isTrue);
      expect(await cache.read('a'), isNotNull);
      expect(await cache.read('b'), isNull);
      expect(await cache.read('c'), isNotNull);
    });

    test('answers full, evicting nothing, when the rest is leased', () async {
      final cache = await open();
      await put(cache, 'a', 6);
      await put(cache, 'b', 3);
      final lease = await acquire(cache, 'a');
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      expect(cache.evictions, 0);
      expect(cache.length, 2);
      expect(lease.file.existsSync(), isTrue);
    });

    test('takes the entry after its last release, not before', () async {
      final cache = await open();
      await put(cache, 'a', 8);
      final one = await acquire(cache, 'a');
      final two = await acquire(cache, 'a');
      await one.release();
      expect(await put(cache, 'x', 8), WriteOutcome.full);
      await two.release();
      expect(await put(cache, 'x', 8), WriteOutcome.stored);
      expect(await cache.read('a'), isNull);
    });

    test('does not drop a stale entry that is leased', () async {
      final cache = await open();
      await put(cache, 'a', 6, expiresAt: now.add(const Duration(hours: 1)));
      await put(cache, 'b', 3);
      final lease = await acquire(cache, 'a');
      now = now.add(const Duration(hours: 2));
      expect(await put(cache, 'x', 4), WriteOutcome.stored);
      expect(lease.file.existsSync(), isTrue);
      expect(cache.length, 2);
    });
  });

  group('a leased entry that goes', () {
    test('by removal is gone at once, and its file on release', () async {
      final cache = await open();
      await put(cache, 'a', 6, fill: 7);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      expect(await cache.remove('a'), isTrue);
      expect(await cache.read('a'), isNull);
      expect(await cache.acquire('a'), isNull);
      expect(cache.sizeBytes, 0);
      expect(file.readAsBytesSync(), List.filled(6, 7));
      // Its bytes still count.
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      await lease.release();
      expect(file.existsSync(), isFalse);
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
    });

    test('by clear', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await cache.clear();
      expect(cache.length, 0);
      expect(dataFiles(), 1);
      expect(file.existsSync(), isTrue);
      await lease.release();
      expect(dataFiles(), 0);
    });

    test('by replacement keeps the old content beside the new', () async {
      final cache = await open();
      await put(cache, 'a', 3, fill: 1);
      final old = await acquire(cache, 'a');
      final oldFile = old.file;
      expect(await put(cache, 'a', 4, fill: 2), WriteOutcome.stored);
      final fresh = await acquire(cache, 'a');
      expect(oldFile.readAsBytesSync(), [1, 1, 1]);
      expect(fresh.file.readAsBytesSync(), [2, 2, 2, 2]);
      await old.release();
      expect(oldFile.existsSync(), isFalse);
      expect(fresh.file.existsSync(), isTrue);
    });

    test('by replacement needs room for both', () async {
      final cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      expect(await put(cache, 'a', 5), WriteOutcome.full);
      expect(await cache.read('a'), isNotNull);
      expect(lease.file.existsSync(), isTrue);
    });

    test('by expiry, empty content or a failed check', () async {
      final cache = await open(maxBytes: 100);
      await put(cache, 'a', 3, expiresAt: now.add(const Duration(hours: 1)));
      await put(cache, 'b', 3, expiresAt: now.add(const Duration(hours: 1)));
      await put(cache, 'c', 3);
      await put(cache, 'd', 3);
      final leases = [
        for (final key in ['a', 'b', 'c', 'd']) await acquire(cache, key),
      ];
      // 'd' is damaged from outside, which lookup notices.
      leases[3].file.writeAsBytesSync([1]);
      now = now.add(const Duration(hours: 2));
      expect(await cache.lookup('a'), isNull);
      expect(await cache.removeExpired(), 1);
      await cache.write('c', const Stream.empty());
      expect(await cache.lookup('d'), isNull);
      expect(cache.length, 0);
      expect(dataFiles(), 4);
      for (final lease in leases) {
        await lease.release();
      }
      expect(dataFiles(), 0);
    });

    test('is counted as stuck if its file then cannot be deleted', () async {
      final cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await cache.remove('a');
      cache.onDelete = (_) async => throw const FileSystemException('in use');
      await lease.release();
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      cache.onDelete = null;
      expect(await put(cache, 'x', 5), WriteOutcome.stored);
      expect(file.existsSync(), isFalse);
    });
  });

  group('at the same moment', () {
    test('a lease taken as its entry is chosen wins', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      Future<CacheFileLease?>? leasing;
      cache.onVictim = (hash) {
        if (hash == DiskLayout.hashOf('a')) leasing ??= cache.acquire('a');
      };
      expect(await put(cache, 'x', 4), WriteOutcome.stored);
      final lease = (await leasing)!;
      expect(lease.file.existsSync(), isTrue);
      expect(await cache.read('b'), isNull);
      await lease.release();
    });

    test('a lease asked for while its entry is being evicted is refused',
        () async {
      final cache = await open();
      await put(cache, 'a', 8);
      final deleting = Completer<void>();
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      cache.onDelete = (file) async {
        if (!file.path.endsWith('.meta') || deleting.isCompleted) return;
        deleting.complete();
        await gate.future;
      };
      final writing = put(cache, 'x', 8);
      await deleting.future;
      final leasing = cache.acquire('a');
      gate.complete();
      expect(await leasing, isNull);
      expect(await writing, WriteOutcome.stored);
    });

    test('a lease on another key is not held up by an eviction', () async {
      final cache = await open();
      await put(cache, 'a', 4);
      await put(cache, 'b', 4);
      final deleting = Completer<void>();
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      cache.onDelete = (file) async {
        if (!file.path.endsWith('.data') || deleting.isCompleted) return;
        deleting.complete();
        await gate.future;
      };
      final writing = put(cache, 'x', 4);
      await deleting.future;
      final lease = await cache.acquire('b').timeout(hangLimit);
      expect(lease, isNotNull);
      gate.complete();
      expect(await writing, WriteOutcome.stored);
      await lease!.release();
    });

    test('a lease taken during an eviction can leave it short', () async {
      final cache = await open();
      await put(cache, 'a', 5);
      await put(cache, 'b', 5);
      Future<CacheFileLease?>? leasing;
      cache.onVictim = (hash) {
        if (hash == DiskLayout.hashOf('a')) leasing ??= cache.acquire('b');
      };
      // Needs both; 'a' is gone before 'b' is found to be leased.
      expect(await put(cache, 'x', 10), WriteOutcome.full);
      final lease = (await leasing)!;
      expect(lease.file.existsSync(), isTrue);
      expect(await cache.read('b'), isNotNull);
      await lease.release();
    });

    test('a lease beats eviction of an entry already passed over once',
        () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      await put(cache, 'c', 3);
      var chosen = 0;
      Future<CacheFileLease?>? leasing;
      cache.onVictim = (hash) {
        if (hash != DiskLayout.hashOf('b')) return;
        // Used the first time it is chosen, leased the second.
        if (chosen++ == 0) {
          cache.touch('b');
        } else {
          leasing = cache.acquire('b');
        }
      };
      expect(await put(cache, 'x', 10), WriteOutcome.full);
      final lease = (await leasing)!;
      expect(await cache.read('b'), isNotNull);
      await lease.release();
    });

    test('lease and removal take effect in call order', () async {
      final cache = await open();
      await put(cache, 'a', 3);
      await put(cache, 'b', 3);
      final leasedFirst = cache.acquire('a');
      final removedAfter = cache.remove('a');
      final removedFirst = cache.remove('b');
      final leasedAfter = cache.acquire('b');
      final lease = (await leasedFirst)!;
      expect(await removedAfter, isTrue);
      expect(await removedFirst, isTrue);
      expect(await leasedAfter, isNull);
      expect(lease.file.existsSync(), isTrue);
      await lease.release();
      expect(dataFiles(), 0);
    });

    test('a release is waited for by a write that needs the space', () async {
      final cache = await open();
      await put(cache, 'a', 5);
      await put(cache, 'b', 5);
      final lease = await acquire(cache, 'b');
      await cache.remove('b');
      final deleting = Completer<void>();
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      cache.onDelete = (_) async {
        if (deleting.isCompleted) return;
        deleting.complete();
        await gate.future;
      };
      final releasing = lease.release();
      await deleting.future;
      var done = false;
      final writing = put(cache, 'x', 5).whenComplete(() => done = true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(done, isFalse);
      gate.complete();
      await releasing;
      expect(await writing, WriteOutcome.stored);
      expect(cache.evictions, 0);
    });

    test('a release during a write lets the entry be evicted', () async {
      final cache = await open();
      await put(cache, 'a', 5);
      await put(cache, 'b', 5);
      final lease = await acquire(cache, 'a');
      cache.onVictim = (_) => unawaited(lease.release());
      expect(await put(cache, 'x', 5), WriteOutcome.stored);
    });
  });

  group('closing', () {
    test('neither waits for a lease nor ends it', () async {
      final cache = await open();
      await put(cache, 'a', 3, fill: 7);
      await put(cache, 'b', 3);
      final current = await acquire(cache, 'a');
      final retired = await acquire(cache, 'b');
      final retiredFile = retired.file;
      await cache.remove('b');
      await closeInTime(cache);
      expect(current.file.readAsBytesSync(), [7, 7, 7]);
      expect(retiredFile.existsSync(), isTrue);
      await current.release();
      await retired.release();
      expect(retiredFile.existsSync(), isFalse);
      expect(dataFiles(), 1);
    });

    test('lets an acquire already called finish, and refuses later ones',
        () async {
      final cache = await open();
      await put(cache, 'a', 3);
      final leasing = cache.acquire('a');
      final closing = cache.close();
      await expectLater(
          cache.acquire('a'), throwsA(isA<CacheClosedException>()));
      expect(await leasing, isNotNull);
      await closing;
      await (await leasing)!.release();
    });

    test('and opening again keeps and counts a retired file', () async {
      var cache = await open();
      await put(cache, 'a', 6, fill: 7);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await cache.remove('a');
      await closeInTime(cache);

      cache = await open();
      expect(file.readAsBytesSync(), List.filled(6, 7));
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      await lease.release();
      expect(file.existsSync(), isFalse);
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
    });

    test('and opening again still protects a current entry', () async {
      var cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      await closeInTime(cache);

      cache = await open();
      expect(await put(cache, 'x', 6), WriteOutcome.full);
      await cache.remove('a');
      expect(lease.file.existsSync(), isTrue);
      await lease.release();
      expect(dataFiles(), 0);
    });

    test('and opening again forgets a file removed from outside', () async {
      var cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await cache.remove('a');
      await closeInTime(cache);
      file.deleteSync();

      cache = await open();
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
      await lease.release();
      expect(await cache.read('x'), isNotNull);
    });
  });

  group('a lease outliving its cache', () {
    test('released while the directory reopens leaves later leases safe',
        () async {
      for (var delay = 0; delay < 6; delay++) {
        var cache = await open();
        await put(cache, 'a', 2);
        final first = await acquire(cache, 'a');
        await closeInTime(cache);

        final opening = DiskCache.open(directory, maxBytes: 10);
        await Future<void>.delayed(Duration(milliseconds: delay));
        await first.release();
        cache = await opening;
        await put(cache, 'b', 2);
        final second = await acquire(cache, 'b');
        await cache.remove('b');
        await closeInTime(cache);

        cache = await open();
        expect(second.file.existsSync(), isTrue, reason: 'delay $delay');
        await second.release();
        await closeInTime(cache);
      }
    });

    test('holds when the directory is next opened under another path',
        () async {
      final real = Directory(p.join(directory.path, 'real'))..createSync();
      final alias = Link(p.join(directory.path, 'alias'));
      // A junction on Windows, which needs no special rights.
      final made = Platform.isWindows
          ? (await Process.run('cmd', [
                '/c',
                'mklink',
                '/J',
                alias.absolute.path,
                real.absolute.path,
              ]))
                  .exitCode ==
              0
          : await alias.create(real.absolute.path).then((_) => true);
      expect(made, isTrue);

      var cache = await DiskCache.open(Directory(alias.path), maxBytes: 10);
      await put(cache, 'a', 6);
      await put(cache, 'b', 2);
      final retired = (await cache.acquire('a'))!;
      final current = (await cache.acquire('b'))!;
      await cache.remove('a');
      await closeInTime(cache);
      await alias.delete();

      for (var i = 0; i < 2; i++) {
        cache = await DiskCache.open(real, maxBytes: 10);
        // Both are found and counted, so nothing else fits.
        expect(await put(cache, 'x', 3), WriteOutcome.full);
        await closeInTime(cache);
      }
      cache = await DiskCache.open(real, maxBytes: 10);
      await cache.remove('b');
      final data = DiskLayout(real).data;
      expect(names(data), hasLength(2));
      await retired.release();
      await current.release();
      expect(names(data), isEmpty);
      await closeInTime(cache);
    });

    test('retires a file whose entry went while the cache was closed',
        () async {
      var cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await closeInTime(cache);
      // As another process removing the entry would.
      layout.metaFile(DiskLayout.hashOf('a')).deleteSync();

      cache = await open();
      expect(file.existsSync(), isTrue);
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      await lease.release();
      expect(file.existsSync(), isFalse);
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
    });

    Future<void> linkDirectory(Link alias, Directory target) async {
      // A junction on Windows, which needs no special rights.
      if (Platform.isWindows) {
        final made = await Process.run('cmd', [
          '/c',
          'mklink',
          '/J',
          alias.absolute.path,
          target.absolute.path,
        ]);
        expect(made.exitCode, 0, reason: '${made.stderr}');
      } else {
        await alias.create(target.absolute.path);
      }
    }

    test('is recognised through a second path that still exists', () async {
      final real = Directory(p.join(directory.path, 'real'))..createSync();
      final alias = Link(p.join(directory.path, 'alias'));
      await linkDirectory(alias, real);
      addTearDown(alias.delete);

      var cache = await DiskCache.open(Directory(alias.path), maxBytes: 10);
      await put(cache, 'a', 6);
      final lease = (await cache.acquire('a'))!;
      await cache.remove('a');
      await closeInTime(cache);

      cache = await DiskCache.open(real, maxBytes: 10);
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      await lease.release();
      expect(names(DiskLayout(real).data), isEmpty);
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
      await closeInTime(cache);
    });

    test('keeps apart the files of a copied cache open beside it', () async {
      final other = await sandbox();
      final first = await open();
      await put(first, 'a', 6);
      snapshot(directory, other);
      final second = await DiskCache.open(other, maxBytes: 10);
      addTearDown(() => closeInTime(second));

      final one = await acquire(first, 'a');
      await first.remove('a');
      final two = await acquire(second, 'a');
      await one.release();
      await two.release();

      expect(names(layout.data), isEmpty);
      expect(await put(first, 'x', 10), WriteOutcome.stored);
      // Its own entry of 6 bytes is still counted, so this has to evict it.
      expect(await put(second, 'y', 5), WriteOutcome.stored);
      expect(second.evictions, 1);
    });

    test('stays with its file when a copy is opened first', () async {
      final other = await sandbox();
      var cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await cache.remove('a');
      await closeInTime(cache);
      snapshot(directory, other);

      final copy = await DiskCache.open(other, maxBytes: 10);
      addTearDown(() => closeInTime(copy));
      // The name is leased, so even the unreferenced copy is left alone.
      expect(DiskLayout(other).data.listSync(), hasLength(1));
      cache = await open();
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      await lease.release();
      expect(file.existsSync(), isFalse);
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
    });

    test('is not taken over by a copy that holds the same entry', () async {
      final other = await sandbox();
      var cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      await closeInTime(cache);
      snapshot(directory, other);

      final copy = await DiskCache.open(other, maxBytes: 10);
      addTearDown(() => closeInTime(copy));
      cache = await open();
      await cache.remove('a');
      expect(lease.file.existsSync(), isTrue);
      await lease.release();
      expect(names(layout.data), isEmpty);
      expect(await copy.read('a'), isNotNull);
    });

    // Copies are not supported for accounting, but none of these may delete a
    // file that is leased.
    test('survives the deletion of a copy that was leased too', () async {
      final other = await sandbox();
      var cache = await open();
      await put(cache, 'a', 6);
      snapshot(directory, other);
      final copy = await DiskCache.open(other, maxBytes: 10);
      final one = await acquire(cache, 'a');
      final two = (await copy.acquire('a'))!;
      await cache.remove('a');
      await closeInTime(cache);
      await closeInTime(copy);
      DiskLayout(other).root.deleteSync(recursive: true);

      cache = await open();
      await two.release();
      expect(one.file.existsSync(), isTrue);
      await one.release();
    });

    test('survives a copy put where its directory was', () async {
      final base = await sandbox();
      final here = Directory(p.join(base.path, 'here'))..createSync();
      final there = Directory(p.join(base.path, 'there'));
      var cache = await DiskCache.open(here, maxBytes: 10);
      await put(cache, 'a', 6);
      final lease = (await cache.acquire('a'))!;
      final name = p.basename(lease.file.path);
      await cache.remove('a');
      await closeInTime(cache);
      here.renameSync(there.path);
      here.createSync();
      snapshot(there, here);

      cache = await DiskCache.open(there, maxBytes: 10);
      final moved = File(p.join(DiskLayout(there).data.path, name));
      expect(moved.existsSync(), isTrue);
      await closeInTime(cache);
      await lease.release();
    });

    test('survives a copy opened first after its directory moved', () async {
      final base = await sandbox();
      final here = Directory(p.join(base.path, 'here'))..createSync();
      final there = Directory(p.join(base.path, 'there'));
      final other = Directory(p.join(base.path, 'other'))..createSync();
      var cache = await DiskCache.open(here, maxBytes: 10);
      await put(cache, 'a', 6);
      final lease = (await cache.acquire('a'))!;
      final name = p.basename(lease.file.path);
      await closeInTime(cache);
      here.renameSync(there.path);
      snapshot(there, other);
      await closeInTime(await DiskCache.open(other, maxBytes: 10));

      cache = await DiskCache.open(there, maxBytes: 10);
      await cache.remove('a');
      final moved = File(p.join(DiskLayout(there).data.path, name));
      expect(moved.existsSync(), isTrue);
      await closeInTime(cache);
      await lease.release();
    });

    test('keeps a lease a copy takes while the original is being deleted',
        () async {
      final other = await sandbox();
      var cache = await open();
      await put(cache, 'a', 6);
      snapshot(directory, other);
      final copy = await DiskCache.open(other, maxBytes: 10);
      addTearDown(() => closeInTime(copy));
      final original = await acquire(cache, 'a');
      await cache.remove('a');
      await closeInTime(cache);

      final leasing = copy.acquire('a');
      final releasing = original.release();
      final lease = (await leasing)!;
      await releasing;
      final file = lease.file;
      await copy.remove('a');
      expect(file.existsSync(), isTrue);
      await lease.release();
    });

    test('never leaves a count that lets the budget be passed', () async {
      final other = await sandbox();
      final first = await open();
      await put(first, 'a', 6);
      snapshot(directory, other);
      final second = await DiskCache.open(other, maxBytes: 10);
      final two = (await second.acquire('a'))!;
      await second.remove('a');
      await closeInTime(second);
      DiskLayout(other).root.deleteSync(recursive: true);

      final one = await acquire(first, 'a');
      await one.release();
      await two.release();
      expect(await put(first, 'x', 10), WriteOutcome.stored);
      expect(await put(first, 'y', 10), WriteOutcome.stored);
      expect(names(layout.data), hasLength(1));
    });

    // A folder in place of the metadata is one way it cannot be read.
    Future<(CacheFileLease, File, Directory)> leaseThenHideMetadata() async {
      final cache = await open();
      await put(cache, 'a', 6, fill: 7);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await closeInTime(cache);
      final meta = layout.metaFile(DiskLayout.hashOf('a'));
      meta.renameSync('${meta.path}.kept');
      return (lease, file, Directory(meta.path)..createSync());
    }

    test('keeps data whose metadata cannot be read for the moment', () async {
      final (lease, file, hidden) = await leaseThenHideMetadata();
      var cache = await open();
      // Counted once: 4 more bytes fit without evicting.
      expect(await put(cache, 'x', 4), WriteOutcome.stored);
      expect(cache.evictions, 0);
      await lease.release();
      expect(file.existsSync(), isTrue);
      await cache.remove('x');
      await closeInTime(cache);

      hidden.deleteSync();
      File('${hidden.path}.kept').renameSync(hidden.path);
      cache = await open();
      expect((await cache.read('a'))!.bytes, List.filled(6, 7));
    });

    test('still counts such data once its key is written again', () async {
      final (lease, file, hidden) = await leaseThenHideMetadata();
      final cache = await open();
      hidden.deleteSync();
      expect(await put(cache, 'a', 4), WriteOutcome.stored);
      expect(file.existsSync(), isTrue);
      // The old 6 bytes are leased, so only 4 are left.
      expect(await put(cache, 'x', 5), WriteOutcome.full);
      await lease.release();
      expect(file.existsSync(), isFalse);
      expect(await put(cache, 'x', 5), WriteOutcome.stored);
    });

    /// A key with a replaced file of 4 bytes still leased, an entry of 2, and
    /// metadata that cannot be read.
    Future<(CacheFileLease, File, Directory)> replaceThenHideMetadata() async {
      final cache = await open();
      await put(cache, 'a', 4);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await put(cache, 'a', 2);
      await closeInTime(cache);
      final meta = layout.metaFile(DiskLayout.hashOf('a'));
      meta.renameSync('${meta.path}.kept');
      return (lease, file, Directory(meta.path)..createSync());
    }

    test('still discards a replaced file when its key cannot be read',
        () async {
      final (lease, file, _) = await replaceThenHideMetadata();
      final cache = await open();
      // Counted once, as 4 retired and 2 held.
      expect(await put(cache, 'x', 4), WriteOutcome.stored);
      expect(cache.evictions, 0);
      await cache.remove('x');
      await lease.release();
      expect(file.existsSync(), isFalse);
      expect(await put(cache, 'x', 8), WriteOutcome.stored);
    });

    test('keeps the budget when released as such a directory opens', () async {
      for (var delay = 0; delay < 6; delay++) {
        final (lease, file, hidden) = await replaceThenHideMetadata();
        final opening = DiskCache.open(directory, maxBytes: 10);
        await Future<void>.delayed(Duration(milliseconds: delay));
        await lease.release();
        final cache = await opening;
        expect(file.existsSync(), isFalse, reason: 'delay $delay');
        expect(await put(cache, 'x', 8), WriteOutcome.stored,
            reason: 'delay $delay');
        expect(await put(cache, 'y', 1), WriteOutcome.stored);
        expect(cache.evictions, 1, reason: 'delay $delay');
        await cache.clear();
        await closeInTime(cache);
        hidden.deleteSync();
        File('${hidden.path}.kept').deleteSync();
      }
    });

    test('moves held bytes over one file at a time', () async {
      final (lease, file, hidden) = await leaseThenHideMetadata();
      // A second file of the same key, listed after the leased one.
      final other = layout
          .dataFile('${DiskLayout.hashOf('a')}-${'f' * 16}.data')
        ..writeAsBytesSync([1, 1]);
      final cache = await open();
      hidden.deleteSync();
      final gate = Completer<void>();
      final deleting = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      cache.onDelete = (deleted) async {
        if (p.basename(deleted.path) != p.basename(other.path)) return;
        deleting.complete();
        await gate.future;
      };
      final removing = cache.remove('a');
      await deleting.future.timeout(hangLimit);
      // 6 retired and 2 not yet gone leave 2.
      expect(await put(cache, 'x', 2), WriteOutcome.stored);
      expect(cache.evictions, 0);
      gate.complete();
      await removing;
      expect(file.existsSync(), isTrue);
      await lease.release();
    });

    test('does not take a replaced file out of the held count', () async {
      final (lease, file, hidden) = await replaceThenHideMetadata();
      // A third file of the key, listed after the other two.
      final other = layout
          .dataFile('${DiskLayout.hashOf('a')}-${'f' * 16}.data')
        ..writeAsBytesSync([1, 1]);
      final cache = await open();
      hidden.deleteSync();
      final gate = Completer<void>();
      final deleting = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      cache.onDelete = (deleted) async {
        if (p.basename(deleted.path) != p.basename(other.path)) return;
        deleting.complete();
        await gate.future;
      };
      final removing = cache.remove('a');
      await deleting.future.timeout(hangLimit);
      // 4 retired and 4 still counted as held leave 2.
      expect(await put(cache, 'x', 3), WriteOutcome.full);
      gate.complete();
      await removing;
      expect(file.existsSync(), isTrue);
      await lease.release();
    });

    test('does not delete a file while its release is still deleting it',
        () async {
      for (final hide in [true, false]) {
        var cache = await open();
        await put(cache, 'a', 4);
        final lease = await acquire(cache, 'a');
        final file = lease.file;
        await put(cache, 'a', 2);
        await closeInTime(cache);
        final meta = layout.metaFile(DiskLayout.hashOf('a'));
        if (hide) {
          meta.renameSync('${meta.path}.kept');
          Directory(meta.path).createSync();
        }

        final gate = Completer<void>();
        LeaseBook.onUnownedDelete = () => gate.future;
        addTearDown(() {
          LeaseBook.onUnownedDelete = null;
          if (!gate.isCompleted) gate.complete();
        });
        final releasing = lease.release();
        cache = await open();
        var done = false;
        final writing = put(cache, 'x', 8).whenComplete(() => done = true);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        // Still the release's to delete, so the write waits for the space.
        expect(file.existsSync(), isTrue, reason: 'hidden $hide');
        expect(done, isFalse, reason: 'hidden $hide');
        gate.complete();
        await releasing;
        expect(await writing, WriteOutcome.stored, reason: 'hidden $hide');
        expect(file.existsSync(), isFalse, reason: 'hidden $hide');
        LeaseBook.onUnownedDelete = null;
        await cache.clear();
        await closeInTime(cache);
        if (hide) {
          Directory(meta.path).deleteSync();
          File('${meta.path}.kept').deleteSync();
        }
      }
    });

    test('gives a path that survives a change of working directory', () async {
      final cache = await open();
      await put(cache, 'a', 2);
      final lease = await acquire(cache, 'a');
      expect(p.isAbsolute(lease.file.path), isTrue);
    });

    test('that could not delete its file leaves it to the next open', () async {
      var cache = await open();
      await put(cache, 'a', 6);
      final lease = await acquire(cache, 'a');
      final file = lease.file;
      await cache.remove('a');
      await closeInTime(cache);

      // Windows refuses to delete a file that is open; elsewhere it succeeds.
      final reader = file.openSync();
      await lease.release();
      reader.closeSync();
      cache = await open();
      expect(file.existsSync(), isFalse);
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
    });

    test('that could not delete its file is found after a rename', () async {
      final before = Directory(p.join(directory.path, 'before'))..createSync();
      var cache = await DiskCache.open(before, maxBytes: 10);
      await put(cache, 'a', 6);
      final lease = (await cache.acquire('a'))!;
      final name = p.basename(lease.file.path);
      await cache.remove('a');
      await closeInTime(cache);

      // Windows refuses to delete a file that is open; elsewhere it succeeds.
      final reader = lease.file.openSync();
      await lease.release();
      reader.closeSync();
      final after = before.renameSync(p.join(directory.path, 'after'));
      cache = await DiskCache.open(after, maxBytes: 10);
      addTearDown(() => closeInTime(cache));
      expect(DiskLayout(after).dataFile(name).existsSync(), isFalse);
      expect(await put(cache, 'x', 10), WriteOutcome.stored);
    });

    test('are freed for the next open when an open fails after taking them',
        () async {
      for (final releaseFirst in [false, true]) {
        var cache = await open();
        await put(cache, 'a', 4);
        await put(cache, 'b', 3);
        final retired = await acquire(cache, 'a');
        final current = await acquire(cache, 'b');
        final oldFile = retired.file;
        final entryFile = current.file;
        await cache.remove('a');
        await closeInTime(cache);

        var reached = false;
        DiskCache.onAttached = () async {
          reached = true;
          throw const FileSystemException('injected');
        };
        addTearDown(() => DiskCache.onAttached = null);
        await expectLater(DiskCache.open(directory, maxBytes: 10),
            throwsA(isA<CacheStorageException>()));
        DiskCache.onAttached = null;
        expect(reached, isTrue);
        // The failure cost neither leased file.
        expect(oldFile.existsSync(), isTrue);
        expect(entryFile.existsSync(), isTrue);

        if (releaseFirst) {
          await retired.release();
          expect(oldFile.existsSync(), isFalse);
        }
        // The lock and the directory are free again.
        cache = await open();
        expect((await cache.read('b'))!.bytes, hasLength(3));
        if (!releaseFirst) {
          // 4 retired and 3 current are counted, so only 3 are left.
          expect(await put(cache, 'x', 4), WriteOutcome.full);
          expect(await put(cache, 'x', 3), WriteOutcome.stored);
          await cache.remove('x');
          expect(oldFile.existsSync(), isTrue);
          await retired.release();
          expect(oldFile.existsSync(), isFalse);
        }
        expect(await put(cache, 'x', 7), WriteOutcome.stored);
        expect(cache.evictions, 0);
        expect(entryFile.existsSync(), isTrue);
        await current.release();
        // A current entry stays after its release.
        expect(entryFile.existsSync(), isTrue);
        await cache.clear();
        await closeInTime(cache);
      }
    });
  });

  test('after a process ends without releasing, the next open cleans up',
      () async {
    final script = File(p.join(directory.path, 'holder.dart'));
    await script.writeAsString('''
import 'dart:io';
import 'dart:typed_data';

import 'package:mediastash/mediastash.dart';

Future<void> main(List<String> args) async {
  final cache = await MediaCache.open(directory: Directory(args.single));
  await cache.put('a', Uint8List(5));
  final lease = (await cache.acquireFile('a'))!;
  await cache.remove('a');
  stdout.write(lease.file.existsSync());
  await stdout.flush();
  exit(0);
}
''');
    final child = await Process.run(Platform.resolvedExecutable, [
      '--packages=${p.join('.dart_tool', 'package_config.json')}',
      script.path,
      directory.path,
    ]);
    expect(child.stdout, 'true', reason: '${child.stderr}');
    expect(dataFiles(), 1);

    final cache = await open();
    expect(dataFiles(), 0);
    expect(cache.length, 0);
  });

  group('MediaCache', () {
    Future<MediaCache> openPublic() async {
      final cache = await MediaCache.open(
        directory: directory,
        config: CacheConfig(maxMemoryBytes: 100, maxDiskBytes: 10),
      );
      addTearDown(cache.close);
      return cache;
    }

    test('leases a file and counts the lookup', () async {
      final cache = await openPublic();
      expect(await cache.acquireFile('a'), isNull);
      await cache.put('a', Uint8List.fromList([1, 2]));
      final lease = (await cache.acquireFile('a'))!;
      expect(lease.file.readAsBytesSync(), [1, 2]);
      expect(cache.stats.diskHits, 1);
      expect(cache.stats.misses, 1);
      await lease.release();
    });

    test('has no file for content only memory still holds', () async {
      final cache = await openPublic();
      await cache.put('a', Uint8List(2));
      await cache.put('b', Uint8List(9));
      expect(await cache.getBytes('a'), isNotNull);
      expect(await cache.acquireFile('a'), isNull);
    });

    test('prefetch gives a file again to content only memory holds', () async {
      final cache = await openPublic();
      await cache.put('https://example.com/a', Uint8List(2));
      await cache.put('b', Uint8List(9));
      expect(await cache.acquireFile('https://example.com/a'), isNull);
      // Served from memory, so nothing is requested.
      expect(await cache.prefetch(Uri.parse('https://example.com/a')), isTrue);
      final lease = (await cache.acquireFile('https://example.com/a'))!;
      expect(lease.file.lengthSync(), 2);
      // With the rest leased, there is no room to write 'b' back.
      expect(await cache.put('c', Uint8List(2)), WriteOutcome.stored);
      await lease.release();
    });

    test('prefetch answers false where disk has no room for a file', () async {
      final cache = await openPublic();
      final url = Uri.parse('https://example.com/a');
      await cache.put('$url', Uint8List(2));
      await cache.put('b', Uint8List(9));
      final lease = (await cache.acquireFile('b'))!;
      expect(await cache.prefetch(url), isFalse);
      expect(await cache.getBytes('$url'), isNotNull);
      await lease.release();
    });

    test('takes its turn behind a put of the same key', () async {
      final cache = await openPublic();
      final storing = cache.put('a', Uint8List(3));
      final lease = await cache.acquireFile('a');
      expect(lease, isNotNull);
      await storing;
      await lease!.release();
    });

    test('withFile releases after the action, also when it throws', () async {
      final cache = await openPublic();
      await cache.put('a', Uint8List(6));
      File? seen;
      expect(
          await cache.withFile('a', (file) {
            seen = file;
            return file!.lengthSync();
          }),
          6);
      await expectLater(
          cache.withFile<void>('a', (_) => throw StateError('player')),
          throwsStateError);
      await cache.remove('a');
      expect(seen!.existsSync(), isFalse);
    });

    test('withFile keeps the file for as long as the action runs', () async {
      final cache = await openPublic();
      await cache.put('a', Uint8List(6));
      late File seen;
      await cache.withFile('a', (file) async {
        seen = file!;
        await cache.remove('a');
        expect(seen.existsSync(), isTrue);
      });
      expect(seen.existsSync(), isFalse);
    });

    test('withFile passes null when there is no file', () async {
      final cache = await openPublic();
      expect(await cache.withFile('a', (file) => file == null), isTrue);
    });
  });

  test('random use never deletes a leased file or passes the budget', () async {
    for (var seed = 0; seed < 60; seed++) {
      final random = Random(seed);
      final dir = await sandbox();
      final files = DiskLayout(dir);
      var cache = await DiskCache.open(dir, maxBytes: 20);
      final held = <CacheFileLease>[];
      final broken = <String>[];
      var most = 0;

      void check(String when) {
        for (final lease in held) {
          if (!lease.file.existsSync()) broken.add('$when: gone');
        }
      }

      void watch(DiskCache cache) {
        cache.onDelete = (file) async {
          final name = p.basename(file.path);
          if (held.any((l) => p.basename(l.file.path) == name)) {
            broken.add('deleting $name');
          }
        };
        cache.onStep = (step) async {
          if (step != WriteStep.committed) return;
          var total = 0;
          for (final file in files.data.listSync().whereType<File>()) {
            try {
              total += file.lengthSync();
            } on FileSystemException {
              // Gone since it was listed.
            }
          }
          most = max(most, total);
        };
        cache.onVictim = (_) {
          if (held.isNotEmpty && random.nextInt(3) == 0) {
            unawaited(held.removeLast().release());
          }
        };
      }

      watch(cache);
      for (var round = 0; round < 3; round++) {
        final ops = <Future<void>>[];
        for (var i = 0; i < 30; i++) {
          final key = 'k${random.nextInt(5)}';
          final size = 1 + random.nextInt(9);
          switch (random.nextInt(10)) {
            case 0:
              ops.add(cache.remove(key));
            case 1 || 2:
              ops.add(cache.acquire(key).then((lease) {
                if (lease != null) held.add(lease);
              }));
            case 3 when held.isNotEmpty:
              ops.add(held.removeAt(random.nextInt(held.length)).release());
            case 4 when random.nextInt(4) == 0:
              ops.add(cache.clear());
            default:
              ops.add(put(cache, key, size));
          }
          if (random.nextBool()) await Future<void>.delayed(Duration.zero);
        }
        // Only to catch a deadlock: a flush alone can stall for many seconds.
        await Future.wait(ops).timeout(const Duration(seconds: 60),
            onTimeout: () => fail('seed $seed hung'));
        check('seed $seed round $round');
        await closeInTime(cache);
        cache = await DiskCache.open(dir, maxBytes: 20);
        watch(cache);
        check('seed $seed reopened after round $round');
      }
      // Off the list first: a released lease no longer gives its file.
      final last = held.toList();
      held.clear();
      await Future.wait([for (final lease in last) lease.release()]);
      expect(broken, isEmpty, reason: 'seed $seed');
      expect(most, lessThanOrEqualTo(20), reason: 'seed $seed');
      // With no leases left, the whole budget can be used again.
      expect(await put(cache, 'all', 20), WriteOutcome.stored,
          reason: 'seed $seed');
      expect(files.data.listSync(), hasLength(1), reason: 'seed $seed');
      await closeInTime(cache);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
