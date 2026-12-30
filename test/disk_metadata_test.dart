import 'dart:convert';

import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/disk/disk_metadata.dart';
import 'package:test/test.dart';

void main() {
  final hash = DiskLayout.hashOf('a');
  final name = '$hash-0123456789abcdef.data';
  final created = DateTime.utc(2026, 1, 1);

  Map<String, Object?> valid() => {
        'v': 1,
        'file': name,
        'size': 3,
        'created': created.microsecondsSinceEpoch,
        'expires': null,
      };

  DiskMetadata? decode(Object? json) =>
      DiskMetadata.decode(utf8.encode(jsonEncode(json)), hash: hash);

  test('uses the SHA-256 of the key', () {
    expect(DiskLayout.hashOf('abc'),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad');
  });

  test('round-trips, with and without an expiry', () {
    for (final expiresAt in [null, created.add(const Duration(days: 1))]) {
      final bytes = DiskMetadata(
        dataName: name,
        sizeBytes: 3,
        createdAt: created,
        expiresAt: expiresAt,
      ).encode();
      final read = DiskMetadata.decode(bytes, hash: hash)!;
      expect(read.dataName, name);
      expect(read.sizeBytes, 3);
      expect(read.createdAt, created);
      expect(read.expiresAt, expiresAt);
    }
  });

  test('rejects malformed content', () {
    for (final bytes in [
      <int>[],
      utf8.encode('{'),
      utf8.encode('[1]'),
      [0xff, 0xfe, 0x00],
      utf8.encode('${jsonEncode(valid())}${' ' * 5000}'),
    ]) {
      expect(DiskMetadata.decode(bytes, hash: hash), isNull);
    }
  });

  test('rejects wrong or missing fields', () {
    expect(decode(valid()), isNotNull);
    final changes = <String, List<Object?>>{
      'v': [0, 2, '1'],
      'size': [0, -1, 1.5, '3'],
      'created': ['x', 9223372036854775807],
      'expires': ['x', -9223372036854775807],
    };
    changes.forEach((field, values) {
      for (final value in values) {
        expect(decode(valid()..[field] = value), isNull,
            reason: '$field=$value');
      }
      expect(decode(valid()..remove(field)), isNull, reason: 'no $field');
    });
  });

  test('rejects data names that are not this key\'s own', () {
    for (final file in [
      '../../victim',
      '..\\..\\victim',
      '/etc/passwd',
      'C:\\victim',
      '../data/$name',
      '$name/..',
      '${DiskLayout.hashOf('b')}-0123456789abcdef.data',
      '$hash.data',
    ]) {
      expect(decode(valid()..['file'] = file), isNull, reason: file);
    }
  });
}
