import 'package:mediastash/mediastash.dart';
import 'package:test/test.dart';

void main() {
  test('has the documented defaults', () {
    final config = CacheConfig();
    expect(config.maxMemoryBytes, 50 * 1024 * 1024);
    expect(config.maxDiskBytes, 500 * 1024 * 1024);
    expect(config.ttl, const Duration(days: 7));
    expect(config.maxConcurrentDownloads, 4);
    expect(config.responseTimeout, const Duration(seconds: 30));
    expect(config.idleTimeout, const Duration(seconds: 30));
    expect(config.maxRetries, 2);
  });

  test('accepts the boundary values', () {
    final config = CacheConfig(
      maxMemoryBytes: 0,
      maxDiskBytes: 1,
      ttl: null,
      maxConcurrentDownloads: 1,
      maxRetries: 0,
    );
    expect(config.ttl, isNull);
    expect(config.maxMemoryBytes, 0);
  });

  test('rejects values out of range', () {
    final invalid = <String, CacheConfig Function()>{
      'maxMemoryBytes': () => CacheConfig(maxMemoryBytes: -1),
      'maxDiskBytes': () => CacheConfig(maxDiskBytes: 0),
      'ttl': () => CacheConfig(ttl: Duration.zero),
      'maxConcurrentDownloads': () => CacheConfig(maxConcurrentDownloads: 0),
      'responseTimeout': () => CacheConfig(responseTimeout: Duration.zero),
      'idleTimeout': () => CacheConfig(idleTimeout: Duration.zero),
      'maxRetries': () => CacheConfig(maxRetries: -1),
    };
    for (final MapEntry(key: name, value: build) in invalid.entries) {
      expect(
        build,
        throwsA(isA<ArgumentError>().having((e) => e.name, 'name', name)),
        reason: name,
      );
    }
  });
}
