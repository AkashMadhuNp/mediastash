import 'package:meta/meta.dart';

/// Limits and timing rules for a media cache.
///
/// Values are validated on construction, in release builds too.
@immutable
final class CacheConfig {
  /// Creates a configuration.
  ///
  /// Throws an [ArgumentError] if a value is out of range.
  CacheConfig({
    this.maxMemoryBytes = 50 * 1024 * 1024,
    this.maxDiskBytes = 500 * 1024 * 1024,
    this.ttl = const Duration(days: 7),
    this.maxConcurrentDownloads = 4,
    this.maxDownloadBytes = 32 * 1024 * 1024,
    this.responseTimeout = const Duration(seconds: 30),
    this.idleTimeout = const Duration(seconds: 30),
    this.maxRetries = 2,
  }) {
    if (maxMemoryBytes < 0) {
      throw ArgumentError.value(
          maxMemoryBytes, 'maxMemoryBytes', 'must not be negative');
    }
    if (maxDiskBytes <= 0) {
      throw ArgumentError.value(
          maxDiskBytes, 'maxDiskBytes', 'must be positive');
    }
    final ttl = this.ttl;
    if (ttl != null && ttl <= Duration.zero) {
      throw ArgumentError.value(ttl, 'ttl', 'must be positive, or null');
    }
    if (maxConcurrentDownloads < 1) {
      throw ArgumentError.value(maxConcurrentDownloads,
          'maxConcurrentDownloads', 'must be at least 1');
    }
    if (maxDownloadBytes <= 0) {
      throw ArgumentError.value(
          maxDownloadBytes, 'maxDownloadBytes', 'must be positive');
    }
    if (responseTimeout <= Duration.zero) {
      throw ArgumentError.value(
          responseTimeout, 'responseTimeout', 'must be positive');
    }
    if (idleTimeout <= Duration.zero) {
      throw ArgumentError.value(idleTimeout, 'idleTimeout', 'must be positive');
    }
    if (maxRetries < 0) {
      throw ArgumentError.value(
          maxRetries, 'maxRetries', 'must not be negative');
    }
  }

  /// Most encoded bytes kept in memory. Zero turns the memory cache off.
  ///
  /// A single item may use at most a quarter of this, rounded down, so that
  /// one large file cannot push everything else out. Larger items are not
  /// kept in memory, and a budget under 4 bytes therefore keeps nothing.
  final int maxMemoryBytes;

  /// Most bytes of cached media kept on disk. Stale and then least recently
  /// used entries are evicted to make room for new content.
  final int maxDiskBytes;

  /// How long an entry stays fresh after it is stored, or null for no expiry.
  final Duration? ttl;

  /// Most downloads that run at the same time.
  final int maxConcurrentDownloads;

  /// The largest response that is downloaded.
  ///
  /// A download is held in memory until it is stored. [maxConcurrentDownloads]
  /// limits only those still being received: finished ones waiting for a slow
  /// disk come on top, as do short-lived copies.
  final int maxDownloadBytes;

  /// Longest wait for a server to send its response headers, connecting
  /// included. It applies to each redirect on its own.
  final Duration responseTimeout;

  /// Longest gap between two chunks of a response body.
  ///
  /// There is no limit on the total download time.
  final Duration idleTimeout;

  /// Extra attempts after a failure that is worth retrying.
  final int maxRetries;
}
