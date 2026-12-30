import 'dart:typed_data';

import '../internal/cache_entry.dart';

/// Encoded bytes held in memory, evicting the least recently used first.
///
/// Every method is synchronous, so calls cannot interleave within an isolate.
/// Stale entries are dropped when they are next touched or by [removeExpired];
/// there are no timers.
///
/// Only content bytes count towards the budget, not keys or bookkeeping.
final class MemoryCache {
  /// Creates a cache holding at most [maxBytes] of content.
  MemoryCache({required this.maxBytes, Clock clock = DateTime.now})
      : _clock = clock {
    if (maxBytes < 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'must not be negative');
    }
  }

  /// One item may use at most this fraction of the budget: 1 / [_entryShare].
  static const _entryShare = 4;

  /// The most content bytes held.
  final int maxBytes;

  final Clock _clock;

  // A map literal keeps insertion order: the first key is the least recently
  // used one.
  final Map<String, ({CacheEntry entry, Uint8List bytes})> _slots = {};
  int _sizeBytes = 0;
  int _evictions = 0;

  /// The largest item that is stored.
  int get maxEntryBytes => maxBytes ~/ _entryShare;

  /// Content bytes held, including stale entries not yet dropped.
  int get sizeBytes => _sizeBytes;

  /// Entries held, including stale ones not yet dropped.
  int get length => _slots.length;

  /// Fresh entries dropped to stay within [maxBytes].
  int get evictions => _evictions;

  /// A read-only view of the content for [key], or null if it is not held or
  /// is stale. A hit makes it the most recently used.
  Uint8List? get(String key) {
    final slot = _slots[key];
    if (slot == null) return null;
    final now = _clock();
    if (slot.entry.isExpiredAt(now)) {
      remove(key);
      return null;
    }
    _slots.remove(key);
    _slots[key] = (entry: slot.entry.accessedAt(now), bytes: slot.bytes);
    return slot.bytes.asUnmodifiableView();
  }

  /// Stores a copy of [bytes] under [key], fresh until [expiresAt], or for good
  /// if that is null.
  ///
  /// Returns false, and removes any older content for [key], if [bytes] is
  /// empty or larger than [maxEntryBytes], or [expiresAt] has already passed.
  bool put(String key, Uint8List bytes, {DateTime? expiresAt}) {
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'must not be empty');
    }
    remove(key);
    final size = bytes.length;
    if (size == 0 || size > maxEntryBytes) return false;

    final now = _clock();
    final entry = CacheEntry(
      key: key,
      sizeBytes: size,
      createdAt: now,
      lastAccessedAt: now,
      expiresAt: expiresAt,
    );
    if (entry.isExpiredAt(now)) return false;

    // Subtracting cannot overflow, unlike adding size to the total.
    while (_sizeBytes > maxBytes - size) {
      _evictOldest(now);
    }
    _slots[key] = (entry: entry, bytes: Uint8List.fromList(bytes));
    _sizeBytes += size;
    return true;
  }

  /// Removes [key] and returns what was held, stale or not, to be [put] back.
  ({Uint8List bytes, DateTime? expiresAt})? take(String key) {
    final slot = _slots[key];
    if (slot == null) return null;
    remove(key);
    return (bytes: slot.bytes, expiresAt: slot.entry.expiresAt);
  }

  /// Removes [key]. Returns whether it was held.
  bool remove(String key) {
    final slot = _slots.remove(key);
    if (slot == null) return false;
    _sizeBytes -= slot.entry.sizeBytes;
    return true;
  }

  /// Removes everything. [evictions] is kept.
  void clear() {
    _slots.clear();
    _sizeBytes = 0;
  }

  /// Removes every stale entry and returns how many there were.
  int removeExpired() {
    final now = _clock();
    final stale = [
      for (final MapEntry(:key, :value) in _slots.entries)
        if (value.entry.isExpiredAt(now)) key,
    ];
    stale.forEach(remove);
    return stale.length;
  }

  void _evictOldest(DateTime now) {
    final oldest = _slots.keys.first;
    if (!_slots[oldest]!.entry.isExpiredAt(now)) _evictions++;
    remove(oldest);
  }
}
