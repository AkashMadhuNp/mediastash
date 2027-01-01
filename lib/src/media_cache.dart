import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'cache_config.dart';
import 'cache_exception.dart';
import 'cache_source.dart';
import 'cache_stats.dart';
import 'cancel_token.dart';
import 'disk/partial_store.dart';
import 'download_task.dart';
import 'file_lease.dart';
import 'internal/progress_feed.dart';
import 'network/downloader.dart';
import 'tiered/tiered_cache.dart';
import 'write_outcome.dart';

/// Content returned by [MediaCache.getOrFetch].
@immutable
final class CachedMedia {
  const CachedMedia._(
      this.bytes, this.source, this.isCached, this.storageError);

  /// The content. It cannot be modified.
  final Uint8List bytes;

  /// Where the content came from.
  final CacheSource source;

  /// Whether the cache held this content when the call ended.
  ///
  /// False for a download that was not stored: it did not fit, storing failed,
  /// or the key was changed or removed while it ran.
  final bool isCached;

  /// A disk failure that did not stop the content from being returned.
  final CacheStorageException? storageError;
}

/// A cache for media fetched over HTTP, kept in memory and on disk.
///
/// A key identifies content. It is the URL unless one is given, so pass `key`
/// for URLs that change while their content does not, such as signed ones.
///
/// One instance may use a directory at a time. It works within one isolate.
final class MediaCache {
  MediaCache._(this._cache, this._downloader);

  final TieredCache _cache;
  final Downloader _downloader;

  /// Opens a cache inside [directory], which is created if needed.
  ///
  /// Throws [CacheStorageException] if it cannot be used or is already open.
  static Future<MediaCache> open({
    required Directory directory,
    CacheConfig? config,
  }) =>
      openForTest(directory: directory, config: config);

  /// Counts and sizes at this moment.
  CacheStats get stats => _cache.stats;

  /// The cached content for [key], or null. It never downloads and does not
  /// wait for a running download.
  ///
  /// The bytes cannot be modified.
  Future<Uint8List?> getBytes(String key) => _cache.get(key);

  /// A lease on the cached file for [key], or null if disk has no fresh entry.
  ///
  /// The cache does not delete the file until the lease is released, so call
  /// [CacheFileLease.release] when done with it. It never downloads: use
  /// [prefetch] first. [getBytes] can still answer from memory where this
  /// returns null.
  ///
  /// Throws [CacheStorageException] if disk cannot be read,
  /// [CacheClosedException] once closed and an [ArgumentError] for an empty key.
  Future<CacheFileLease?> acquireFile(String key) => _cache.acquire(key);

  /// Runs [action] with the cached file for [key], or with null if there is
  /// none, and releases it afterwards, also if [action] throws.
  ///
  /// Do not keep the file, or anything that has it open, past [action].
  Future<T> withFile<T>(
    String key,
    FutureOr<T> Function(File? file) action,
  ) async {
    final lease = await acquireFile(key);
    try {
      return await action(lease?.file);
    } finally {
      await lease?.release();
    }
  }

  /// The content for [url] from the cache, downloading it if needed.
  ///
  /// Callers asking for one [key] at the same time share one download, made
  /// with the URL and [headers] of the first of them. Content that differs by
  /// user needs a key that differs by user.
  ///
  /// [headers] are not sent to another origin after a redirect.
  ///
  /// [put], [remove] and [clear] stop a running download from being stored.
  /// Callers already waiting still receive it.
  ///
  /// Throws an [ArgumentError] for an unusable URL, key or header, and a
  /// [CacheException] if there is no content to return: [CacheHttpException],
  /// [CacheNetworkException], [CacheTimeoutException],
  /// [CacheTooLargeException], [CacheCancelledException] or
  /// [CacheClosedException]. A failed download stores and removes nothing.
  ///
  /// Cancelling [cancel] fails this call at any time before it has answered,
  /// also once the whole response has arrived, in which case the content may
  /// still be stored. A [download] task differs: see [DownloadTask.cancel].
  Future<CachedMedia> getOrFetch(
    Uri url, {
    String? key,
    Map<String, String> headers = const {},
    CancelToken? cancel,
  }) async {
    Downloader.checkUrl(url);
    return _fetch(url, key ?? url.toString(), headers, cancel: cancel);
  }

  /// Starts what [getOrFetch] does and returns a handle to watch and cancel it.
  ///
  /// It shares downloads with [getOrFetch], [prefetch] and other tasks. A
  /// cached entry completes the task without a request.
  ///
  /// Cancelling [cancel] does what [DownloadTask.cancel] does, so it has no
  /// effect once the whole response has arrived, unlike in [getOrFetch].
  ///
  /// A completed task has the content, which is not necessarily cached: see
  /// [CachedMedia.isCached].
  ///
  /// Throws an [ArgumentError] for an unusable URL or key. Every other error
  /// comes through [DownloadTask.result].
  DownloadTask download(
    Uri url, {
    String? key,
    Map<String, String> headers = const {},
    CancelToken? cancel,
  }) {
    Downloader.checkUrl(url);
    final name = key ?? url.toString();
    if (name.isEmpty) {
      throw ArgumentError.value(name, 'key', 'must not be empty');
    }
    final task = TaskController(url);
    if (cancel != null) task.follow(cancel);
    // With a task already cancelled this stops before doing anything.
    unawaited(_fetch(url, name, headers, cancel: task.token, joined: task.watch)
        .then(task.complete, onError: task.fail));
    return task;
  }

  Future<CachedMedia> _fetch(
    Uri url,
    String key,
    Map<String, String> headers, {
    CancelToken? cancel,
    void Function(ProgressFeed feed)? joined,
  }) async {
    final sent = Map<String, String>.of(headers);
    final abort = CancelToken();
    final feed = ProgressFeed();
    var current = () => false;
    final result = await _cache.getOrLoad(
      key,
      () => _downloader.fetch(url,
          headers: sent,
          abort: abort,
          onProgress: feed.report,
          onReceived: feed.markBodyReceived,
          partial: () =>
              _cache.claimPartial(key, url, abort: abort, current: current)),
      starting: (check) => current = check,
      cancel: cancel,
      abandoned: abort,
      progress: feed,
      joined: joined,
    );
    return CachedMedia._(
      result.bytes,
      result.source,
      result.source != CacheSource.network ||
          result.outcome == WriteOutcome.stored,
      result.storageError,
    );
  }

  /// Downloads [url] so that a later call finds it cached. Returns whether the
  /// cache held it when the call ended.
  ///
  /// Content that only memory still holds is written back to disk, so that
  /// [acquireFile] finds it. The answer then says whether disk holds it: it is
  /// false where disk has no room, though [getBytes] still answers.
  ///
  /// It behaves as [getOrFetch] does, cancellation included, and shares
  /// downloads with it. A disk
  /// failure that left the content uncached is thrown as
  /// [CacheStorageException].
  Future<bool> prefetch(
    Uri url, {
    String? key,
    Map<String, String> headers = const {},
    CancelToken? cancel,
  }) async {
    final media =
        await getOrFetch(url, key: key, headers: headers, cancel: cancel);
    final error = media.storageError;
    if (!media.isCached && error != null) throw error;
    if (media.source != CacheSource.memory) return media.isCached;
    return _cache.persist(key ?? url.toString());
  }

  /// Stores a copy of [bytes] under [key].
  ///
  /// Anything but [WriteOutcome.stored] means the new content is not cached.
  /// [WriteOutcome.empty] removes the older content; otherwise it stays.
  ///
  /// Throws [CacheStorageException] if disk could not store it, keeping the
  /// older content.
  ///
  /// Other entries are evicted to make room before the content is written, so
  /// some may be gone even when this does not store it.
  Future<WriteOutcome> put(String key, Uint8List bytes) =>
      _cache.put(key, bytes);

  /// Removes [key]. Returns whether it was on disk.
  ///
  /// A leased file is kept until released, but the entry is gone at once.
  ///
  /// A download started earlier cannot bring it back.
  Future<bool> remove(String key) => _cache.remove(key);

  /// Removes everything. Downloads started earlier are not stored. Leased files
  /// are kept until released.
  Future<void> clear() => _cache.clear();

  /// Removes stale entries, which otherwise take up space until they are next
  /// looked up. Returns how many were removed from disk.
  Future<int> removeExpired() => _cache.removeExpired();

  /// Fails every waiting download with [CacheClosedException], aborts its
  /// request, lets earlier storage calls finish and releases the directory.
  ///
  /// It does not wait for leases, which stay valid. See [CacheFileLease].
  ///
  /// Calling it again is allowed.
  Future<void> close() {
    // In this order: callers are told the cache closed before requests fail.
    final closed = _cache.close();
    _downloader.close();
    return closed;
  }
}

/// The layers behind [cache], for tests. It is not exported.
@visibleForTesting
TieredCache tieredForTest(MediaCache cache) => cache._cache;

/// [MediaCache.open] with the retry wait and the clock replaced. It is not
/// exported.
Future<MediaCache> openForTest({
  required Directory directory,
  CacheConfig? config,
  Duration retryDelay = const Duration(milliseconds: 500),
  DateTime Function() clock = DateTime.now,
  int resumeFrom = PartialStore.defaultMinBytes,
}) async {
  final settings = config ?? CacheConfig();
  final cache = await TieredCache.open(directory,
      config: settings, clock: clock, resumeFrom: resumeFrom);
  return MediaCache._(cache, Downloader(settings, retryDelay: retryDelay));
}
