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

  test('reading it does not extend its life', () {
    final later = now.add(const Duration(minutes: 30));
    final read = entry(ttl: ttl).accessedAt(later);
    expect(read.lastAccessedAt, later);
    expect(read.createdAt, now);
    expect(read.expiresAt, now.add(ttl));
  });
}
