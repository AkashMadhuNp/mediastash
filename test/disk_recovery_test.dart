import 'dart:io';

import 'package:mediastash/src/disk/disk_cache.dart';
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/disk/disk_recovery.dart';
import 'package:test/test.dart';

import 'disk_test_support.dart';

void main() {
  late Directory directory;
  late DiskLayout layout;
  final a = DiskLayout.hashOf('a');

  setUp(() async {
    directory = await sandbox();
    layout = DiskLayout(directory);
    final cache = await DiskCache.open(directory, maxBytes: 100);
    await cache.write('a', Stream.value([1, 2, 3]));
    await cache.close();
  });

  File dataOfA() => layout.data.listSync().whereType<File>().single;
  File put(Directory folder, String name, [String content = 'x']) =>
      File('${folder.path}/$name')..writeAsStringSync(content);

  test('keeps a valid entry and changes nothing', () async {
    final result = await recover(layout);
    expect(result.entries.keys, [a]);
    expect(result.deleted, 0);
  });

  test('removes temporary files and orphaned data, once', () async {
    final b = DiskLayout.hashOf('b');
    put(layout.temp, '$b-0000000000000000.tmp');
    put(layout.data, '$b-0000000000000000.data');
    put(layout.data, '$a-0000000000000000.data');
    expect((await recover(layout)).deleted, 3);
    expect((await recover(layout)).deleted, 0);
    expect(names(layout.data), hasLength(1));
    expect((await recover(layout)).entries.keys, [a]);
  });

  test('removes metadata whose data is missing', () async {
    dataOfA().deleteSync();
    expect((await recover(layout)).entries, isEmpty);
    expect(names(layout.entries), isEmpty);
  });

  test('removes an entry whose data has the wrong size', () async {
    dataOfA().writeAsBytesSync([1]);
    expect((await recover(layout)).entries, isEmpty);
    expect(names(layout.entries), isEmpty);
    expect(names(layout.data), isEmpty);
  });

  test('removes malformed metadata and its data', () async {
    for (final content in [
      <int>[],
      'not json'.codeUnits,
      [0xff, 0xfe],
      List.filled(5000, 32),
    ]) {
      layout.metaFile(a).writeAsBytesSync(content);
      put(layout.data, '$a-0000000000000000.data');
      expect((await recover(layout)).entries, isEmpty);
      expect(names(layout.entries), isEmpty);
      expect(names(layout.data), isEmpty);
    }
  });

  test('a traversing data name deletes nothing outside', () async {
    final victim = put(directory, 'victim', 'mine');
    layout.metaFile(a).writeAsStringSync(
        '{"v":1,"file":"../../victim","size":4,"created":0,"expires":null}');
    await recover(layout);
    expect(victim.readAsStringSync(), 'mine');
    expect(names(layout.entries), isEmpty);
  });

  test('leaves unknown files and folders alone', () async {
    final upper = '${a.toUpperCase()}-0000000000000000.data';
    final kept = [
      put(directory, 'mine.txt'),
      put(layout.root, 'notes.txt'),
      put(layout.entries, 'notes.meta'),
      put(layout.data, 'photo.jpg'),
      put(layout.data, '$a.data'),
      put(layout.data, upper),
      put(layout.temp, 'download.tmp'),
    ];
    final folder = Directory('${layout.data.path}/album')..createSync();
    kept.add(put(folder, '$a-0000000000000000.data'));
    Directory('${layout.temp.path}/$a-0000000000000000.tmp').createSync();

    expect((await recover(layout)).deleted, 0);
    for (final file in kept) {
      expect(file.existsSync(), isTrue, reason: file.path);
    }
    expect(names(layout.temp), hasLength(2));

    final cache = await DiskCache.open(directory, maxBytes: 100);
    await cache.clear();
    await cache.close();
    for (final file in kept) {
      expect(file.existsSync(), isTrue, reason: 'clear: ${file.path}');
    }
  });

  test('never follows links out of the cache', () async {
    final outside = await sandbox();
    final b = DiskLayout.hashOf('b');
    final kept = put(outside, '$b-0000000000000000.data', 'mine');
    final links = [
      Link('${layout.data.path}/$b-1111111111111111.data'),
      Link('${layout.temp.path}/$b-0000000000000000.tmp'),
      Link(layout.metaFile(b).path),
      Link('${layout.data.path}/elsewhere'),
    ];
    for (final link in links) {
      await link.create(outside.absolute.path);
    }
    expect((await recover(layout)).deleted, 0);
    expect(kept.readAsStringSync(), 'mine');
    for (final link in links) {
      expect(FileSystemEntity.isLinkSync(link.path), isTrue, reason: link.path);
    }

    final cache = await DiskCache.open(directory, maxBytes: 100);
    expect(await cache.read('b'), isNull);
    expect(await cache.remove('b'), isFalse);
    await cache.clear();
    await cache.close();
    expect(kept.readAsStringSync(), 'mine');
    expect(FileSystemEntity.isLinkSync(layout.metaFile(b).path), isTrue);
  });

  test('leaves links to files alone, even under its own names', () async {
    final outside = await sandbox();
    final b = DiskLayout.hashOf('b');
    final target = put(outside, 'target', 'mine');
    final links = [
      '${layout.temp.path}/$b-0000000000000000.tmp',
      '${layout.data.path}/$a-1111111111111111.data',
    ];
    for (final link in links) {
      if (!await linkFile(link, target)) return;
    }
    expect((await recover(layout)).deleted, 0);
    for (final link in links) {
      expect(FileSystemEntity.isLinkSync(link), isTrue, reason: link);
    }
    expect(target.readAsStringSync(), 'mine');
  });

  test('does not serve metadata reached through a link', () async {
    final b = DiskLayout.hashOf('b');
    final name = '$b-0000000000000000.data';
    put(layout.data, name, 'x');
    final outside = put(await sandbox(), 'meta',
        '{"v":1,"file":"$name","size":1,"created":0,"expires":null}');
    if (!await linkFile(layout.metaFile(b).path, outside)) return;

    final result = await recover(layout);
    expect(result.entries.keys, [a]);
    expect(result.held, {b: 1});
    expect(result.deleted, 0);
    expect(FileSystemEntity.isLinkSync(layout.metaFile(b).path), isTrue);
    expect(outside.existsSync(), isTrue);
  });

  group('metadata that cannot be read as a file', () {
    test('keeps the data, serves nothing and counts its size', () async {
      final data = dataOfA();
      final meta = layout.metaFile(a)..deleteSync();
      Directory(meta.path).createSync();

      final result = await recover(layout);
      expect(result.entries, isEmpty);
      expect(result.held, {a: 3});
      expect(data.existsSync(), isTrue);

      final cache = await DiskCache.open(directory, maxBytes: 4);
      addTearDown(() => closeInTime(cache));
      expect(await cache.read('a'), isNull);
      expect(await cache.remove('a'), isFalse);
      expect(data.existsSync(), isTrue);
      expect(await cache.write('b', Stream.value([1, 2])), WriteOutcome.full);
    });

    test('a locked file is kept with its data, and works once unlocked',
        () async {
      final data = dataOfA();
      final handle = layout.metaFile(a).openSync(mode: FileMode.append);
      await handle.lock(FileLock.exclusive, 0, 1 << 30);

      final result = await recover(layout);
      expect(result.entries, isEmpty);
      expect(result.held, {a: 3});
      expect(result.deleted, 0);
      expect(data.existsSync(), isTrue);

      await handle.unlock(0, 1 << 30);
      await handle.close();
      expect((await recover(layout)).entries.keys, [a]);
    }, testOn: 'windows');

    test('removing the key afterwards releases the kept data', () async {
      final data = dataOfA();
      final meta = layout.metaFile(a);
      final handle = meta.openSync(mode: FileMode.append);
      await handle.lock(FileLock.exclusive, 0, 1 << 30);
      final cache = await DiskCache.open(directory, maxBytes: 100);
      addTearDown(() => closeInTime(cache));
      await handle.unlock(0, 1 << 30);
      await handle.close();

      expect(await cache.remove('a'), isFalse);
      expect(meta.existsSync(), isFalse);
      expect(data.existsSync(), isFalse);
    }, testOn: 'windows');
  });
}
