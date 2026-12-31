/// A media cache engine for Dart and Flutter.
///
/// Start with [MediaCache.open].
library;

export 'src/cache_config.dart';
export 'src/cache_exception.dart';
export 'src/cache_source.dart';
export 'src/cache_stats.dart';
export 'src/cancel_token.dart';
export 'src/download_task.dart'
    show DownloadProgress, DownloadState, DownloadTask;
export 'src/file_lease.dart' show CacheFileLease;
export 'src/media_cache.dart' show CachedMedia, MediaCache;
export 'src/write_outcome.dart';
