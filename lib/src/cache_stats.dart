import 'package:meta/meta.dart';

/// A snapshot of what a cache holds and how well it is doing.
@immutable
final class CacheStats {
  /// Creates a snapshot.
  const CacheStats({
    this.memoryHits = 0,
    this.diskHits = 0,
    this.misses = 0,
    this.evictions = 0,
    this.diskEvictions = 0,
    this.memoryBytes = 0,
    this.diskBytes = 0,
    this.diskEntries = 0,
  });

  /// Lookups answered from memory.
  final int memoryHits;

  /// Lookups answered from disk.
  final int diskHits;

  /// Lookups that nothing cached could answer, including those that joined a
  /// download already running.
  final int misses;

  /// Fresh entries dropped from memory to stay under its size limit.
  final int evictions;

  /// Fresh entries dropped from disk to make room. Stale ones removed for the
  /// same reason are not counted.
  final int diskEvictions;

  /// Bytes currently held in memory.
  final int memoryBytes;

  /// Bytes of cached media currently on disk.
  final int diskBytes;

  /// Entries currently on disk.
  final int diskEntries;

  /// Lookups answered without a download.
  int get hits => memoryHits + diskHits;

  /// [hits] as a fraction of all lookups, or 0 before the first lookup.
  double get hitRate {
    final lookups = hits + misses;
    return lookups == 0 ? 0 : hits / lookups;
  }

  @override
  String toString() => 'CacheStats(memoryHits: $memoryHits, '
      'diskHits: $diskHits, misses: $misses, evictions: $evictions, '
      'diskEvictions: $diskEvictions, '
      'memoryBytes: $memoryBytes, diskBytes: $diskBytes, '
      'diskEntries: $diskEntries)';
}
