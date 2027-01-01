import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

/// Where the cache keeps its files, and which names it recognises as its own.
///
/// Nothing outside [root] is ever touched, and inside it only names matched
/// here are ever deleted.
final class DiskLayout {
  /// The layout inside [directory].
  DiskLayout(Directory directory)
      : root = Directory(p.join(directory.path, folderName));

  /// The subfolder the cache owns. A new format gets a new name.
  static const folderName = 'mediastash-v1';

  static final _metaName = RegExp(r'^([0-9a-f]{64})\.meta$');
  static final _dataName = RegExp(r'^([0-9a-f]{64})-[0-9a-f]{16}\.data$');
  static final _partialName = RegExp(r'^([0-9a-f]{64})\.(?:part|meta)$');
  static final _tempName = RegExp(r'^[0-9a-f]{64}-[0-9a-f]{16}\.tmp$');

  final Random _random = Random.secure();

  /// The owned folder.
  final Directory root;

  /// Metadata, one file per key.
  late final Directory entries = Directory(p.join(root.path, 'entries'));

  /// Content.
  late final Directory data = Directory(p.join(root.path, 'data'));

  /// Files still being written.
  late final Directory temp = Directory(p.join(root.path, 'tmp'));

  /// Unfinished downloads.
  late final Directory partial = Directory(p.join(root.path, 'partial'));

  /// Held locked while the cache is open.
  late final File lockFile = File(p.join(root.path, '.lock'));

  /// The name used on disk for [key].
  static String hashOf(String key) =>
      sha256.convert(utf8.encode(key)).toString();

  /// The metadata file for [hash].
  File metaFile(String hash) => File(p.join(entries.path, '$hash.meta'));

  /// The data file called [name].
  File dataFile(String name) => File(p.join(data.path, name));

  /// A data file name for [hash] that has not been used before.
  String newDataName(String hash) => '$hash-${_randomHex()}.data';

  /// A temporary file that has not been used before.
  File newTempFile(String hash) =>
      File(p.join(temp.path, '$hash-${_randomHex()}.tmp'));

  /// The hash in a metadata file name, or null if the name is not ours.
  static String? hashOfMetaName(String name) =>
      _metaName.firstMatch(name)?.group(1);

  /// The hash in a data file name, or null if the name is not ours.
  static String? hashOfDataName(String name) =>
      _dataName.firstMatch(name)?.group(1);

  /// The hash in the name of a file of an unfinished download, or null if the
  /// name is not ours.
  static String? hashOfPartialName(String name) =>
      _partialName.firstMatch(name)?.group(1);

  /// Whether [name] is one of our temporary files.
  static bool isTempName(String name) => _tempName.hasMatch(name);

  String _randomHex() => [
        for (var i = 0; i < 8; i++)
          _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ].join();
}
