import 'package:meta/meta.dart';

/// Returns the current time. Tests pass their own.
typedef Clock = DateTime Function();

/// What the cache knows about one stored item.
@immutable
final class CacheEntry {
  /// Creates an entry.
  const CacheEntry({
    required this.key,
    required this.sizeBytes,
    required this.createdAt,
    required this.lastAccessedAt,
    this.expiresAt,
  })  : assert(key != ''),
        assert(sizeBytes >= 0);

  /// Creates an entry stored at [now] that expires after [ttl].
  factory CacheEntry.stored({
    required String key,
    required int sizeBytes,
    required DateTime now,
    Duration? ttl,
  }) {
    return CacheEntry(
      key: key,
      sizeBytes: sizeBytes,
      createdAt: now,
      lastAccessedAt: now,
      expiresAt: ttl == null ? null : _expiry(now, ttl),
    );
  }

  /// The last instant a [DateTime] can hold.
  static const _latestMicros = 8640000000000000000;

  /// [now] plus [ttl], or null if that is past what a [DateTime] can hold.
  static DateTime? _expiry(DateTime now, Duration ttl) {
    // Subtracting from the limit cannot overflow. Adding to [now] could.
    if (ttl > Duration.zero &&
        now.microsecondsSinceEpoch > _latestMicros - ttl.inMicroseconds) {
      return null;
    }
    return now.add(ttl);
  }

  /// The cache key, or an identifier derived from it where the key itself must
  /// not be kept.
  final String key;

  /// Size of the content.
  final int sizeBytes;

  /// When the content was stored.
  final DateTime createdAt;

  /// When the content was last read.
  final DateTime lastAccessedAt;

  /// When the content stops being fresh, or null for never.
  final DateTime? expiresAt;

  /// Whether the entry is stale at [now].
  bool isExpiredAt(DateTime now) {
    final expiresAt = this.expiresAt;
    return expiresAt != null && !now.isBefore(expiresAt);
  }

  /// A copy that was last read at [now]. Expiry does not move.
  CacheEntry accessedAt(DateTime now) => CacheEntry(
        key: key,
        sizeBytes: sizeBytes,
        createdAt: createdAt,
        lastAccessedAt: now,
        expiresAt: expiresAt,
      );
}
