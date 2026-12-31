import 'dart:io';

import 'package:path/path.dart' as p;

import 'disk_layout.dart';
import 'disk_metadata.dart';

/// What recovery found and did.
final class RecoveryResult {
  /// Committed entries that can be served, by hash.
  final Map<String, DiskMetadata> entries = {};

  /// Data kept because its metadata could not be read or is not a normal file,
  /// as bytes by hash. It is not served, but it does use disk space.
  final Map<String, int> held = {};

  /// Files that should have been deleted but could not be, as bytes by path.
  /// They use disk space.
  final Map<String, int> stuck = {};

  /// Files deleted.
  int deleted = 0;
}

/// Brings the folder back to a consistent state after an interrupted run.
///
/// Only regular files with the cache's own names are deleted, one at a time.
/// Links, folders and unknown names are never touched or followed. Anything
/// that cannot be read is kept, together with the data it might refer to.
/// Running it again changes nothing.
///
/// Data files that [isLeased] are in use and are not deleted. It is asked at the
/// moment of deleting. Those that [isRetired] are counted by whoever holds the
/// leases, so they are neither counted as held nor deleted here.
Future<RecoveryResult> recover(
  DiskLayout layout, {
  bool Function(File file)? isLeased,
  bool Function(File file)? isRetired,
}) async {
  // List everything before deleting anything: a failed listing must not make
  // files look unreferenced.
  Future<List<FileSystemEntity>> list(Directory directory) =>
      directory.list(followLinks: false).toList();
  final temp = await list(layout.temp);
  final metas = await list(layout.entries);
  final data = await list(layout.data);

  final result = RecoveryResult();

  Future<bool> delete(File file) async {
    try {
      await file.delete();
      result.deleted++;
      return true;
    } on FileSystemException {
      // Probably in use. The next run tries again.
      return false;
    }
  }

  Future<void> deleteOrCount(File file) async {
    if (await delete(file)) return;
    try {
      result.stuck[file.path] = await file.length();
    } on FileSystemException {
      // Unknown size; it cannot be counted.
    }
  }

  for (final entity in temp) {
    if (entity is File && DiskLayout.isTempName(p.basename(entity.path))) {
      await deleteOrCount(entity);
    }
  }

  final dataFiles = <String, File>{
    for (final entity in data)
      if (entity is File &&
          DiskLayout.hashOfDataName(p.basename(entity.path)) != null)
        p.basename(entity.path): entity,
  };
  final dataNames = {for (final entity in data) p.basename(entity.path)};

  /// Hashes whose data must be left alone.
  final protected = <String>{};

  for (final entity in metas) {
    final hash = DiskLayout.hashOfMetaName(p.basename(entity.path));
    if (hash == null) continue;
    if (entity is! File) {
      protected.add(hash);
      continue;
    }

    final DiskMetadata? metadata;
    try {
      // Read as bytes: a decoding failure is damage, not an unreadable file.
      metadata = await entity.length() > DiskMetadata.maxEncodedBytes
          ? null
          : DiskMetadata.decode(await entity.readAsBytes(), hash: hash);
    } on FileSystemException {
      protected.add(hash);
      continue;
    }

    if (metadata != null) {
      final file = dataFiles[metadata.dataName];
      if (file != null) {
        try {
          if (await file.length() == metadata.sizeBytes) {
            result.entries[hash] = metadata;
            continue;
          }
        } on FileSystemException {
          protected.add(hash);
          continue;
        }
      } else if (dataNames.contains(metadata.dataName)) {
        // Something other than a regular file has that name.
        protected.add(hash);
        continue;
      }
    }
    // Invalid, or its data is missing or the wrong size.
    if (!await delete(entity)) protected.add(hash);
  }

  for (final MapEntry(key: name, value: file) in dataFiles.entries) {
    final hash = DiskLayout.hashOfDataName(name)!;
    if (result.entries[hash]?.dataName == name) continue;
    if (protected.contains(hash)) {
      if (isRetired?.call(file) ?? false) continue;
      var size = 0;
      try {
        size = await file.length();
      } on FileSystemException {
        // Unknown size; it cannot be counted.
      }
      result.held[hash] = (result.held[hash] ?? 0) + size;
    } else if (!(isLeased?.call(file) ?? false) &&
        !(isRetired?.call(file) ?? false)) {
      // A retired one may be in the middle of being deleted by its release.
      await deleteOrCount(file);
    }
  }
  return result;
}
