import 'package:mediastash/src/internal/cache_entry.dart';
import 'package:test/test.dart';

void main() {
  final now = DateTime.utc(2026, 1, 1);
  const ttl = Duration(hours: 1);

  CacheEntry entry({Duration? ttl}) =>
      CacheEntry.stored(key: 'k', sizeBytes: 3, now: now, ttl: ttl);

  test('expires exactly when the TTL has passed', () {
    final stored = entry(ttl: ttl);
    expect(stored.isExpiredAt(now.add(ttl - const Duration(microseconds: 1))),
        isFalse);
    expect(stored.isExpiredAt(now.add(ttl)), isTrue);
  });

  test('never expires without a TTL', () {
    expect(entry().isExpiredAt(DateTime.utc(9999)), isFalse);
  });

  group('a TTL reaching past the last representable date', () {
    final latest =
        DateTime.fromMicrosecondsSinceEpoch(8640000000000000000, isUtc: true);
    final untilLatest = latest.difference(now);

    test('still expires when it ends exactly on that date', () {
      expect(entry(ttl: untilLatest).expiresAt, latest);
    });

    test('never expires when it ends after it', () {
      const tick = Duration(microseconds: 1);
      for (final ttl in [
        untilLatest + tick,
        const Duration(days: 100000000),
        const Duration(microseconds: 9223372036854775807),
      ]) {
        final stored = entry(ttl: ttl);
        expect(stored.expiresAt, isNull, reason: '$ttl');
        expect(stored.isExpiredAt(latest), isFalse, reason: '$ttl');
      }
    });
  });

  test('reading it does not extend its life', () {
    final later = now.add(const Duration(minutes: 30));
    final read = entry(ttl: ttl).accessedAt(later);
    expect(read.lastAccessedAt, later);
    expect(read.createdAt, now);
    expect(read.expiresAt, now.add(ttl));
  });
}
