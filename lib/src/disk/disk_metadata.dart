import 'dart:convert';

import 'disk_layout.dart';

/// What is stored about one entry. The cache key is deliberately absent.
final class DiskMetadata {
  /// Creates a record.
  const DiskMetadata({
    required this.dataName,
    required this.sizeBytes,
    required this.createdAt,
    this.expiresAt,
  });

  /// The format written by this version.
  static const version = 1;

  /// Longer metadata files are treated as invalid without being parsed.
  static const maxEncodedBytes = 4096;

  static const _latestMicros = 8640000000000000000;

  /// Name of the data file.
  final String dataName;

  /// Size the data file must have.
  final int sizeBytes;

  /// When the content was stored.
  final DateTime createdAt;

  /// When the content stops being fresh, or null for never.
  final DateTime? expiresAt;

  /// The bytes to write.
  List<int> encode() => utf8.encode(jsonEncode({
        'v': version,
        'file': dataName,
        'size': sizeBytes,
        'created': createdAt.microsecondsSinceEpoch,
        'expires': expiresAt?.microsecondsSinceEpoch,
      }));

  /// Reads the metadata of [hash], or null if [bytes] are not valid for it.
  ///
  /// The data file name must belong to [hash], so that damaged or edited
  /// metadata cannot point anywhere else.
  static DiskMetadata? decode(List<int> bytes, {required String hash}) {
    if (bytes.length > maxEncodedBytes) return null;
    final Object? json;
    try {
      json = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return null;
    }
    if (json
        case {
          'v': version,
          'file': final String file,
          'size': final int size,
          'created': final int created,
          'expires': final Object? expires,
        }
        when DiskLayout.hashOfDataName(file) == hash &&
            size > 0 &&
            _isInstant(created) &&
            (expires == null || expires is int && _isInstant(expires))) {
      return DiskMetadata(
        dataName: file,
        sizeBytes: size,
        createdAt: _instant(created),
        expiresAt: expires == null ? null : _instant(expires as int),
      );
    }
    return null;
  }

  static bool _isInstant(int micros) =>
      micros >= -_latestMicros && micros <= _latestMicros;

  static DateTime _instant(int micros) =>
      DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true);
}
