import 'dart:typed_data';

import 'package:mediastash/src/memory/memory_cache.dart';
import 'package:test/test.dart';

void main() {
  late DateTime now;
  setUp(() => now = DateTime.utc(2026, 1, 1));

  MemoryCache cache([int maxBytes = 40]) =>
      MemoryCache(maxBytes: maxBytes, clock: () => now);

  Uint8List bytes(int length, [int fill = 1]) =>
      Uint8List(length)..fillRange(0, length, fill);

  /// A full 40-byte cache holding a, b, c and d, oldest first.
  MemoryCache full() {
    final full = cache();
    for (final key in ['a', 'b', 'c', 'd']) {
      full.put(key, bytes(10));
    }
    return full;
  }

  test('returns what was stored, and null for unknown keys', () {
    final memory = cache();
    expect(memory.put('a', Uint8List.fromList([1, 2, 3])), isTrue);
    expect(memory.get('a'), [1, 2, 3]);
    expect(memory.get('b'), isNull);
    expect(memory.length, 1);
    expect(memory.sizeBytes, 3);
  });

  group('least recently used order', () {
    test('evicts the oldest first', () {
      final memory = full()..put('e', bytes(10));
      expect(memory.get('a'), isNull);
      expect(memory.get('b'), isNotNull);
      expect(memory.evictions, 1);
      expect(memory.sizeBytes, 40);
    });

    test('a successful read protects an entry', () {
      final memory = full()
        ..get('a')
        ..put('e', bytes(10));
      expect(memory.get('a'), isNotNull);
      expect(memory.get('b'), isNull);
    });

    test('replacing an entry makes it the newest', () {
      final memory = full()
        ..put('a', bytes(10, 2))
        ..put('e', bytes(10));
      expect(memory.get('a'), everyElement(2));
      expect(memory.get('b'), isNull);
    });

    test('evicts as many as needed to fit', () {
      final memory = cache()
        ..put('a', bytes(4))
        ..put('b', bytes(4));
      for (var i = 0; i < 3; i++) {
        memory.put('big$i', bytes(10));
      }
      memory.put('c', bytes(2));
      expect(memory.sizeBytes, 40);
      memory.put('d', bytes(8));
      expect(memory.get('a'), isNull);
      expect(memory.get('b'), isNull);
      expect(memory.sizeBytes, 40);
      expect(memory.evictions, 2);
    });
  });

  group('per-entry limit', () {
    test('accepts a quarter of the budget and rejects one byte more', () {
      final memory = cache(43);
      expect(memory.maxEntryBytes, 10);
      expect(memory.put('a', bytes(10)), isTrue);
      expect(memory.put('b', bytes(11)), isFalse);
      expect(memory.length, 1);
    });

    test('a rejected replacement removes the older content', () {
      final memory = cache()..put('a', bytes(10));
      expect(memory.put('a', bytes(11)), isFalse);
      expect(memory.get('a'), isNull);
      expect(memory.sizeBytes, 0);
      expect(memory.evictions, 0);
    });

    test('budgets under four bytes keep nothing', () {
      for (var budget = 0; budget < 4; budget++) {
        final memory = cache(budget);
        expect(memory.put('a', bytes(1)), isFalse, reason: '$budget');
        expect(memory.length, 0, reason: '$budget');
      }
    });

    test('a budget of four bytes holds four one-byte entries', () {
      final memory = cache(4);
      for (var i = 0; i < 5; i++) {
        expect(memory.put('$i', bytes(1)), isTrue);
      }
      expect(memory.length, 4);
      expect(memory.sizeBytes, 4);
    });

    test('works with the largest integer as the budget', () {
      const largest = 9223372036854775807;
      final memory = cache(largest)..put('a', bytes(10));
      expect(memory.maxEntryBytes, largest ~/ 4);
      expect(memory.get('a'), hasLength(10));
      expect(memory.evictions, 0);
    });
  });

  group('expiry', () {
    const tick = Duration(microseconds: 1);
    late DateTime expiresAt;
    setUp(() => expiresAt = now.add(const Duration(hours: 1)));

    test('is served until exactly the expiry time', () {
      final memory = cache()..put('a', bytes(10), expiresAt: expiresAt);
      now = expiresAt.subtract(tick);
      expect(memory.get('a'), isNotNull);
      now = expiresAt;
      expect(memory.get('a'), isNull);
      expect(memory.length, 0);
      expect(memory.sizeBytes, 0);
      expect(memory.evictions, 0);
    });

    test('reading does not extend it', () {
      final memory = cache()..put('a', bytes(10), expiresAt: expiresAt);
      now = expiresAt.subtract(tick);
      memory.get('a');
      now = expiresAt;
      expect(memory.get('a'), isNull);
    });

    test('content without an expiry stays', () {
      final memory = cache()..put('a', bytes(10));
      now = DateTime.utc(9999);
      expect(memory.get('a'), isNotNull);
    });

    test('content already stale is not stored and replaces nothing', () {
      final memory = cache()..put('a', bytes(10));
      expect(memory.put('a', bytes(10), expiresAt: now), isFalse);
      expect(memory.length, 0);
      expect(memory.sizeBytes, 0);
    });

    test('removeExpired drops only stale entries', () {
      final memory = cache()
        ..put('a', bytes(10), expiresAt: expiresAt)
        ..put('b', bytes(5), expiresAt: expiresAt.add(tick))
        ..put('c', bytes(3));
      now = expiresAt;
      expect(memory.removeExpired(), 1);
      expect(memory.removeExpired(), 0);
      expect(memory.length, 2);
      expect(memory.sizeBytes, 8);
      expect(memory.evictions, 0);
    });

    test('a stale entry pushed out by size is not counted as evicted', () {
      final memory = cache()..put('a', bytes(10), expiresAt: expiresAt);
      for (final key in ['b', 'c', 'd']) {
        memory.put(key, bytes(10));
      }
      now = expiresAt;
      memory.put('e', bytes(10));
      expect(memory.evictions, 0);
      expect(memory.sizeBytes, 40);
    });
  });

  group('byte accounting', () {
    test('follows replacements in both directions', () {
      final memory = cache()..put('a', bytes(10));
      memory.put('a', bytes(3));
      expect(memory.sizeBytes, 3);
      memory.put('a', bytes(8));
      expect(memory.sizeBytes, 8);
      expect(memory.length, 1);
      expect(memory.evictions, 0);
    });

    test('follows removal, and ignores a second one', () {
      final memory = cache()
        ..put('a', bytes(10))
        ..put('b', bytes(5));
      expect(memory.remove('a'), isTrue);
      expect(memory.remove('a'), isFalse);
      expect(memory.sizeBytes, 5);
    });

    test('clear empties the cache and keeps the eviction count', () {
      final memory = full()
        ..put('e', bytes(10))
        ..clear();
      expect(memory.length, 0);
      expect(memory.sizeBytes, 0);
      expect(memory.evictions, 1);
    });
  });

  group('cached bytes cannot be changed from outside', () {
    test('through the list that was stored', () {
      final source = Uint8List.fromList([1, 2, 3]);
      final memory = cache()..put('a', source);
      source[0] = 9;
      expect(memory.get('a'), [1, 2, 3]);
    });

    test('through the list that was returned, or its buffer', () {
      final memory = cache()..put('a', Uint8List.fromList([1, 2, 3]));
      final view = memory.get('a')!;
      expect(() => view[0] = 9, throwsUnsupportedError);
      expect(() => view.buffer.asUint8List()[0] = 9, throwsUnsupportedError);
      expect(memory.get('a'), [1, 2, 3]);
    });

    test('a slice of a large buffer is copied, not kept', () {
      final slice = Uint8List.sublistView(Uint8List(1000), 0, 4);
      final memory = cache()..put('a', slice);
      expect(memory.get('a')!.buffer.lengthInBytes, 4);
    });
  });

  test('rejects an empty key and a negative budget', () {
    expect(() => cache().put('', bytes(1)), throwsArgumentError);
    expect(() => MemoryCache(maxBytes: -1), throwsArgumentError);
  });

  test('empty content is not stored', () {
    final memory = cache()..put('a', bytes(10));
    expect(memory.put('a', bytes(0)), isFalse);
    expect(memory.length, 0);
  });
}
