import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import '../cache_config.dart';
import '../cache_exception.dart';
import '../cache_source.dart';
import '../cache_stats.dart';
import '../cancel_token.dart';
import '../disk/disk_cache.dart';
import '../disk/partial_store.dart';
import '../internal/cache_entry.dart';
import '../internal/invalidation_tracker.dart';
import '../internal/key_lock.dart';
import '../internal/progress_feed.dart';
import '../memory/memory_cache.dart';
import '../network/resume.dart';

/// The answer to [TieredCache.getOrLoad].
///
/// [bytes] is read-only. [outcome] says what happened when loaded content was
/// stored, and is null if nothing was attempted or storing failed.
/// [storageError] is a disk failure that did not stop the content from being
/// returned.
typedef CacheResult = ({
  Uint8List bytes,
  CacheSource source,
  WriteOutcome? outcome,
  CacheStorageException? storageError,
});

/// Memory over disk, behaving as one cache.
///
/// Disk is the source of truth: memory only ever takes content that disk has
/// committed, and may keep it after disk has evicted it. Operations on one key
/// take effect in the order they are called.
///
/// Locks are always taken here first and then inside [DiskCache], which never
/// calls back, so the two cannot deadlock.
final class TieredCache {
  TieredCache._(this._memory, this._disk, this._ttl, this._clock);

  final MemoryCache _memory;
  final DiskCache _disk;
  final Duration? _ttl;
  final Clock _clock;

  final KeyLock _lock = KeyLock();
  final InvalidationTracker _loads = InvalidationTracker();
  final Map<String, _Load> _inFlight = {};
  final Set<_Load> _waiting = {};

  int _memoryHits = 0;
  int _diskHits = 0;
  int _misses = 0;
  bool _closed = false;
  Future<void Function()>? _closing;

  /// Opens a cache inside [directory].
  static Future<TieredCache> open(
    Directory directory, {
    CacheConfig? config,
    Clock clock = DateTime.now,
    @visibleForTesting Clock? memoryClock,
    int resumeFrom = PartialStore.defaultMinBytes,
  }) async {
    final settings = config ?? CacheConfig();
    final memory = MemoryCache(
      maxBytes: settings.maxMemoryBytes,
      clock: memoryClock ?? clock,
    );
    final disk = await DiskCache.open(
      directory,
      maxBytes: settings.maxDiskBytes,
      clock: clock,
    );
    disk.partials.minBytes = resumeFrom;
    return TieredCache._(memory, disk, settings.ttl, clock);
  }

  /// The disk layer, for tests.
  @visibleForTesting
  DiskCache get disk => _disk;

  /// A hold on the kept bytes of an unfinished download. See
  /// [DiskCache.claimPartial].
  Future<PartialBody?> claimPartial(
    String key,
    Uri url, {
    required CancelToken abort,
    required bool Function() current,
  }) =>
      _disk.claimPartial(key, url, abort: abort, current: current);

  /// Counts and sizes at this moment.
  CacheStats get stats => CacheStats(
        memoryHits: _memoryHits,
        diskHits: _diskHits,
        misses: _misses,
        evictions: _memory.evictions,
        diskEvictions: _disk.evictions,
        memoryBytes: _memory.sizeBytes,
        diskBytes: _disk.sizeBytes,
        diskEntries: _disk.length,
      );

  /// The content for [key] from memory, then disk, or null.
  ///
  /// It does not wait for a running [getOrLoad]. A disk failure throws
  /// [CacheStorageException].
  Future<Uint8List?> get(String key) async {
    _check(key);
    // Skip the queue only when nothing earlier could change the answer.
    if (!_lock.isBusy(key)) {
      final held = _memory.get(key);
      if (held != null) {
        _memoryHits++;
        _disk.touch(key);
        return held;
      }
    }
    final found = await _lock.withKey(key, () => _lookup(key));
    _count(found?.source);
    return found?.bytes;
  }

  /// A lease on the file disk holds for [key], or null if it has none.
  ///
  /// It does not wait for a running [getOrLoad], and memory is not used.
  Future<CacheFileLease?> acquire(String key) async {
    _check(key);
    final lease = await _lock.withKey(key, () => _disk.acquire(key));
    _count(lease == null ? null : CacheSource.disk);
    return lease;
  }

  /// Writes content that only memory holds back to disk, keeping its expiry.
  /// Returns whether disk then has an entry for [key].
  Future<bool> persist(String key) async {
    _check(key);
    return _lock.withKey(key, () async {
      if (_disk.contains(key)) return true;
      // Drops it if stale.
      if (_memory.get(key) == null) return false;
      final held = _memory.take(key)!;
      try {
        final outcome = await _disk.write(
          key,
          Stream.value(held.bytes),
          expiresAt: held.expiresAt,
          expectedLength: held.bytes.length,
        );
        return outcome == WriteOutcome.stored;
      } finally {
        _memory.put(key, held.bytes, expiresAt: held.expiresAt);
      }
    });
  }

  /// The content for [key], calling [load] if it is not cached.
  ///
  /// Callers asking for one key while this is running share a single lookup
  /// and a single call to [load], and receive the same answer or error.
  /// Failed loads are not cached.
  ///
  /// [put], [remove] and [clear] stop a running load from storing what it
  /// returns. Its callers still receive it, and later callers do not join it.
  ///
  /// [load] must not call this method for the same key, which would wait for
  /// itself.
  ///
  /// Cancelling [cancel] fails this caller with [CacheCancelledException] and
  /// leaves the others alone. When the last caller of a load cancels before it
  /// has returned, it stores nothing and later callers do not join it.
  ///
  /// [abandoned] is for this caller's own [load]: it is cancelled when nobody
  /// is waiting for that load any more, or the cache closes, so that the work
  /// can be stopped. It is ignored if this caller joins a running load.
  ///
  /// [progress] is likewise fed by this caller's own [load]. [joined] is given
  /// the feed of whichever load this caller waits for, if it waits for one.
  ///
  /// [starting] is called just before this caller's own [load], with a check
  /// that turns false once [put], [remove], [clear] or [close] supersede it.
  Future<CacheResult> getOrLoad(
    String key,
    Future<Uint8List> Function() load, {
    CancelToken? cancel,
    CancelToken? abandoned,
    ProgressFeed? progress,
    void Function(ProgressFeed feed)? joined,
    void Function(bool Function() current)? starting,
  }) async {
    _check(key);
    if (cancel != null && cancel.isCancelled) {
      throw const CacheCancelledException();
    }
    if (!_lock.isBusy(key)) {
      final held = _memory.get(key);
      if (held != null) {
        _memoryHits++;
        _disk.touch(key);
        return _result(held, CacheSource.memory);
      }
    }
    var flight = _inFlight[key];
    if (flight == null) {
      flight = _Load(abandoned, progress ?? ProgressFeed());
      _inFlight[key] = flight;
      _waiting.add(flight);
      unawaited(_run(key, flight, load, starting));
    }
    joined?.call(flight.progress);
    try {
      final answer = await _wait(key, flight, cancel);
      final result = answer();
      _count(result.source);
      return result;
    } on CacheCancelledException {
      rethrow;
    } catch (_) {
      _misses++;
      rethrow;
    }
  }

  /// The answer of [flight], or a cancellation for this caller alone.
  Future<CacheResult Function()> _wait(
    String key,
    _Load flight,
    CancelToken? cancel,
  ) async {
    flight.callers++;
    if (cancel == null) return flight.answer.future;
    final mine = Completer<CacheResult Function()>();
    unawaited(flight.answer.future.then((answer) {
      if (!mine.isCompleted) mine.complete(answer);
    }));
    final unlisten = cancel.listen(() {
      if (mine.isCompleted) return;
      mine.complete(() => throw const CacheCancelledException());
      if (--flight.callers == 0) _abandon(key, flight);
    });
    try {
      return await mine.future;
    } finally {
      unlisten();
    }
  }

  /// Gives up a load that nobody waits for. One that has its content still
  /// stores it.
  void _abandon(String key, _Load flight) {
    if (flight.loaded || flight.answer.isCompleted) return;
    flight.abandoned = true;
    if (identical(_inFlight[key], flight)) _inFlight.remove(key);
    flight.stop?.cancel();
  }

  /// Stores a copy of [bytes] under [key].
  ///
  /// On [WriteOutcome.stored] both layers hold the new content. On
  /// [WriteOutcome.empty] neither holds anything. On any other outcome, and if
  /// disk could not commit the content ([CacheStorageException]), the older
  /// content stays. In every case a load already running stores nothing.
  Future<WriteOutcome> put(String key, Uint8List bytes) async {
    _check(key);
    // Copied now: the caller may reuse the list while this waits its turn.
    final copy = Uint8List.fromList(bytes);
    _supersede(key);
    return _lock.withKey(key, () => _store(key, copy));
  }

  /// Removes [key] from both layers. Returns whether disk had an entry.
  ///
  /// If this throws [CacheStorageException], the entry is still there.
  Future<bool> remove(String key) async {
    _check(key);
    _supersede(key);
    return _lock.withKey(key, () {
      _memory.remove(key);
      return _disk.remove(key);
    });
  }

  /// Removes everything from both layers.
  ///
  /// If this throws [CacheStorageException], memory is empty and some entries
  /// may remain on disk.
  Future<void> clear() async {
    _checkOpen();
    _loads.invalidateAll();
    _inFlight.clear();
    return _lock.exclusive(() async {
      _memory.clear();
      await _disk.clear();
    });
  }

  /// Removes stale entries from both layers. Returns how many disk had.
  ///
  /// It does not stop running loads.
  Future<int> removeExpired() async {
    _checkOpen();
    return _lock.exclusive(() {
      _memory.removeExpired();
      return _disk.removeExpired();
    });
  }

  /// Fails every caller waiting on a load, lets earlier [get], [put], [remove],
  /// [clear] and [removeExpired] calls finish and releases the directory.
  ///
  /// A caller waiting on [getOrLoad] fails even if the content is on disk. A
  /// running loader cannot be interrupted. What it returns is ignored.
  ///
  /// Throws [CacheStorageException] if the directory cannot be released.
  Future<void> close() async {
    // The first call runs _close at once. Its result is delivered as a value,
    // because a future's error never reaches a listener in another error zone.
    final answer = await (_closing ??= _close().then<void Function()>(
      (_) => () {},
      onError: (Object error, StackTrace stack) =>
          () => Error.throwWithStackTrace(error, stack),
    ));
    answer();
  }

  Future<void> _close() {
    _closed = true;
    _loads.invalidateAll();
    _inFlight.clear();
    for (final flight in _waiting.toList()) {
      flight.fail(const CacheClosedException(), StackTrace.current);
      // After the failure, so that callers see the closing, not its effects.
      flight.stop?.cancel();
    }
    _waiting.clear();
    return _lock.exclusive(() async {
      _memory.clear();
      await _disk.close();
    });
  }

  Future<void> _run(
    String key,
    _Load flight,
    Future<Uint8List> Function() load,
    void Function(bool Function() current)? starting,
  ) async {
    // Taken before anything is awaited, so no later change can be missed.
    final ticket = _loads.begin(key);
    try {
      CacheStorageException? storageError;
      try {
        final found = await _lock.withKey(key, () => _lookup(key));
        if (found != null) {
          flight.succeed(_result(found.bytes, found.source));
          return;
        }
      } on CacheStorageException catch (error) {
        storageError = error;
      }
      if (_closed || flight.abandoned) return;

      starting?.call(() => ticket.isValid);
      // Copied once, so that the loader's buffer is not shared with callers.
      final bytes = Uint8List.fromList(await load()).asUnmodifiableView();
      flight.loaded = true;
      WriteOutcome? outcome;
      try {
        outcome = await _lock.withKey(key, () async {
          if (_closed || flight.abandoned || !ticket.isValid) {
            return WriteOutcome.discarded;
          }
          return _store(key, bytes);
        });
      } on CacheStorageException catch (error) {
        storageError = error;
      }
      flight.succeed((
        bytes: bytes,
        source: CacheSource.network,
        outcome: outcome,
        storageError: storageError,
      ));
    } catch (error, stack) {
      flight.fail(error, stack);
    } finally {
      _loads.release(ticket);
      _waiting.remove(flight);
      if (identical(_inFlight[key], flight)) _inFlight.remove(key);
    }
  }

  /// Memory, then disk. Must run under the key's lock.
  ///
  /// It is only queued by calls made while open, so it runs before [close]
  /// releases the disk.
  Future<({Uint8List bytes, CacheSource source})?> _lookup(String key) async {
    final held = _memory.get(key);
    if (held != null) {
      _disk.touch(key);
      return (bytes: held, source: CacheSource.memory);
    }
    final stored = await _disk.read(key);
    if (stored == null) return null;
    // The entry keeps the expiry it has on disk.
    _memory.put(key, stored.bytes, expiresAt: stored.expiresAt);
    return (
      bytes: stored.bytes.asUnmodifiableView(),
      source: CacheSource.disk,
    );
  }

  /// Writes through to disk. Must run under the key's lock.
  Future<WriteOutcome> _store(String key, Uint8List bytes) async {
    // Dropped first, so that no outcome or failure can leave memory stale.
    final older = _memory.take(key);
    var replaced = false;
    final expiresAt = CacheEntry.stored(
      key: key,
      sizeBytes: bytes.length,
      now: _clock(),
      ttl: _ttl,
    ).expiresAt;
    try {
      final outcome = await _disk.write(
        key,
        Stream.value(bytes),
        expiresAt: expiresAt,
        expectedLength: bytes.length,
      );
      replaced =
          outcome == WriteOutcome.stored || outcome == WriteOutcome.empty;
      if (outcome == WriteOutcome.stored) {
        _memory.put(key, bytes, expiresAt: expiresAt);
      }
      return outcome;
    } finally {
      // Refused or failed: memory may be the only place left with the older
      // content, if disk evicted it. Where disk has an entry, that one counts.
      if (!replaced && older != null && !_disk.contains(key)) {
        _memory.put(key, older.bytes, expiresAt: older.expiresAt);
      }
    }
  }

  /// Stops a running load of [key] from storing, and from being joined.
  void _supersede(String key) {
    _loads.invalidate(key);
    _inFlight.remove(key);
  }

  CacheResult _result(Uint8List bytes, CacheSource source) =>
      (bytes: bytes, source: source, outcome: null, storageError: null);

  void _count(CacheSource? source) {
    switch (source) {
      case CacheSource.memory:
        _memoryHits++;
      case CacheSource.disk:
        _diskHits++;
      case CacheSource.network || null:
        _misses++;
    }
  }

  void _check(String key) {
    _checkOpen();
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'must not be empty');
    }
  }

  void _checkOpen() {
    if (_closed) throw const CacheClosedException();
  }
}

/// One load shared by its callers.
final class _Load {
  _Load(this.stop, this.progress);

  /// How much of the content has arrived.
  final ProgressFeed progress;

  /// Cancelled to stop the work of this load.
  final CancelToken? stop;

  /// Callers that have not cancelled.
  int callers = 0;

  /// Whether the content has arrived.
  bool loaded = false;

  /// Whether every caller cancelled before the content arrived.
  bool abandoned = false;

  /// Completes with a function that returns the result or throws the error.
  ///
  /// The error is not put on the future itself: Dart does not pass a future's
  /// error to a listener in another error zone, which would then wait for ever.
  final Completer<CacheResult Function()> answer = Completer();

  void succeed(CacheResult value) {
    if (!answer.isCompleted) answer.complete(() => value);
  }

  void fail(Object error, StackTrace stack) {
    if (!answer.isCompleted) {
      answer.complete(() => Error.throwWithStackTrace(error, stack));
    }
  }
}
