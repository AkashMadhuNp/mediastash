import 'package:mediastash/mediastash.dart';
import 'package:test/test.dart';

void main() {
  test('an empty snapshot has a hit rate of zero', () {
    expect(const CacheStats().hits, 0);
    expect(const CacheStats().hitRate, 0);
  });

  test('counts memory and disk hits together', () {
    const stats = CacheStats(memoryHits: 2, diskHits: 1, misses: 1);
    expect(stats.hits, 3);
    expect(stats.hitRate, 0.75);
  });
}
