import 'dart:io';

import 'package:mediastash/src/disk/disk_cache.dart';
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A new directory under `.dart_tool`, removed after the test.
Future<Directory> sandbox() async {
  final base = Directory(p.join('.dart_tool', 'mediastash_test'));
  await base.create(recursive: true);
  final directory = await base.createTemp('t_');
  addTearDown(() async {
    // Links are deleted as links; what they point to is not followed.
    if (await directory.exists()) await directory.delete(recursive: true);
  });
  return directory;
}

/// How long to wait before calling something hung. Far longer than anything
/// should take: flushed writes and renames can stall for many seconds on a
/// busy machine, and these limits are only there to catch a deadlock.
const hangLimit = Duration(seconds: 30);

/// Closes [cache], failing instead of waiting for ever if it cannot.
Future<void> closeInTime(DiskCache cache) => cache.close().timeout(hangLimit);

/// Creates a link to a file, or returns false where that is not allowed, as on
/// Windows without developer mode.
Future<bool> linkFile(String path, File target) async {
  try {
    await Link(path).create(target.absolute.path);
    return true;
  } on FileSystemException {
    markTestSkipped('File links cannot be created on this machine');
    return false;
  }
}

/// Names of the files in [directory], sorted.
List<String> names(Directory directory) => [
      for (final entity in directory.listSync(followLinks: false))
        p.basename(entity.path),
    ]..sort();

/// Copies the cache folder as it is now, as a crash would leave it.
void snapshot(Directory from, Directory to) {
  final source = DiskLayout(from).root;
  final target = DiskLayout(to).root..createSync(recursive: true);
  for (final entity in source.listSync(recursive: true, followLinks: false)) {
    final path =
        p.join(target.path, p.relative(entity.path, from: source.path));
    if (entity is Directory) {
      Directory(path).createSync(recursive: true);
    } else if (entity is File && p.basename(entity.path) != '.lock') {
      File(path)
        ..createSync(recursive: true)
        ..writeAsBytesSync(entity.readAsBytesSync());
    }
  }
}
