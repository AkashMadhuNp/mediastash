import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../cache_exception.dart';
import '../cancel_token.dart';
import '../file_lease.dart';
import '../internal/cache_entry.dart';
import '../internal/invalidation_tracker.dart';
import '../internal/key_lock.dart';
import '../network/resume.dart';
import '../write_outcome.dart';
import 'disk_layout.dart';
import 'disk_metadata.dart';
import 'disk_recovery.dart';
import 'partial_store.dart';

export '../file_lease.dart' show CacheFileLease;
export '../write_outcome.dart';

/// The points of a write at which tests can intervene.
enum WriteStep {
  /// The content is in a temporary file.
  dataWritten,

  /// The content has its final name, but no metadata points to it.
  dataRenamed,

  /// The new metadata is in a temporary file.
  metaWritten,

  /// The entry is committed; the older data file still exists.
  committed,
}

/// A stored entry.
///
/// The file can be replaced or removed by a later call.
typedef DiskEntry = ({File file, int sizeBytes, DateTime? expiresAt});

/// Content read into memory.
typedef DiskContent = ({Uint8List bytes, DateTime? expiresAt});

/// Cached content in files, safe to reopen after a crash.
///
/// When new content of a known length does not fit, entries are evicted: stale
/// ones first, then the least recently used.
///
/// A leased data file is not deleted: see [acquire].
///
/// A metadata rename is what commits an entry. Nothing here guarantees that a
/// committed entry survives a power cut.
///
/// One instance may use a directory at a time. Use from several isolates is
/// not supported.
final class DiskCache {
  DiskCache._(this._layout, this.maxBytes, this._invalidations, this._clock,
      this._identity, this._lockHandle);

  /// Directories open in this isolate. File locks alone do not stop a second
  /// open within one process on every platform.
  static final Set<String> _openDirectories = {};

  /// How often a use is written to disk. [close] writes the rest.
  static const _recencyWriteInterval = Duration(minutes: 1);

  static const _renameDelays = [
    Duration(milliseconds: 10),
    Duration(milliseconds: 50),
  ];

  final DiskLayout _layout;

  /// The most content bytes on disk, counting writes in progress and files
  /// that are no longer entries but still there.
  final int maxBytes;

  final InvalidationTracker _invalidations;
  final Clock _clock;
  final String _identity;
  final RandomAccessFile _lockHandle;
  final KeyLock _lock = KeyLock();

  /// Leases outlive this instance; see [LeaseBook].
  late final LeaseBook _leases = LeaseBook(_deleteReleased);

  /// Unfinished downloads, which take from the same budget.
  late final PartialStore partials = PartialStore(
    _layout,
    _clock,
    reserve: _reservePartial,
    free: () => _freeBytes,
  );

  final Map<String, DiskMetadata> _index = {};

  /// When each entry was last used, least recently used first.
  final Map<String, DateTime> _recency = {};

  /// The use time each data file carries, to know what is left to write.
  final Map<String, DateTime> _written = {};

  /// Held while space is found and reserved, so that writers take turns.
  final KeyLock _space = KeyLock();

  /// Files that could not be deleted, with the bytes they take up.
  final Map<String, int> _stuck = {};

  /// Writes in progress for each hash. Their entries are not evicted.
  final Map<String, int> _writing = {};

  /// The entry about to be evicted, and whether it was used meanwhile.
  String? _victim;
  bool _victimUsed = false;
  final Map<String, int> _held = {};
  final Set<_ActiveWrite> _writes = {};
  int _sizeBytes = 0;
  int _heldBytes = 0;
  int _pendingBytes = 0;
  int _stuckBytes = 0;
  int _removingBytes = 0;

  /// Completed when a file counted in [_removingBytes] has been dealt with.
  Completer<void>? _removal;
  int _evictions = 0;
  Future<void>? _closing;

  /// Awaited at the end of [open], once it has taken over any leases. It is
  /// static because there is no cache to set it on yet.
  @visibleForTesting
  static Future<void> Function()? onAttached;

  /// Called at each [WriteStep].
  @visibleForTesting
  Future<void> Function(WriteStep step)? onStep;

  /// Called after [close] releases the lock file.
  @visibleForTesting
  Future<void> Function()? onRelease;

  /// Called before an entry or one of its files is deleted. Throwing a
  /// [FileSystemException] makes the deletion fail.
  @visibleForTesting
  Future<void> Function(File file)? onDelete;

  /// Called once an entry is chosen for eviction, before its lock is taken.
  @visibleForTesting
  void Function(String hash)? onVictim;

  /// Opens the cache inside [directory] and repairs what an earlier run left.
  static Future<DiskCache> open(
    Directory directory, {
    required int maxBytes,
    InvalidationTracker? invalidations,
    Clock clock = DateTime.now,
  }) async {
    if (maxBytes <= 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'must be positive');
    }
    // Absolute, so that a change of working directory moves nothing.
    final layout = DiskLayout(directory.absolute);
    final identity =
        await _storage('Could not prepare the cache directory', () async {
      for (final folder in [
        layout.root,
        layout.entries,
        layout.data,
        layout.temp,
        layout.partial,
      ]) {
        await _requireAbsentOr(FileSystemEntityType.directory, folder.path);
        await folder.create(recursive: true);
      }
      await _requireAbsentOr(FileSystemEntityType.file, layout.lockFile.path);
      final resolved = await layout.root.resolveSymbolicLinks();
      return p.canonicalize(resolved);
    });

    if (!_openDirectories.add(identity)) {
      throw const CacheStorageException('The cache directory is already open');
    }
    RandomAccessFile? handle;
    DiskCache? opened;
    try {
      return await _storage('Could not open the cache', () async {
        handle = await layout.lockFile.open(mode: FileMode.append);
        await handle!.lock(FileLock.exclusive);
        final cache = DiskCache._(layout, maxBytes,
            invalidations ?? InvalidationTracker(), clock, identity, handle!);
        opened = cache;
        final recovered = await recover(layout,
            isLeased: LeaseBook.isLeased, isRetired: LeaseBook.isRetired);
        cache._index.addAll(recovered.entries);
        cache._held.addAll(recovered.held);
        for (final metadata in recovered.entries.values) {
          cache._sizeBytes += metadata.sizeBytes;
        }
        for (final size in recovered.held.values) {
          cache._heldBytes += size;
        }
        for (final MapEntry(key: path, value: size)
            in recovered.stuck.entries) {
          cache._markStuck(File(path), size);
        }
        await cache.partials.load(cache._index.keys.toSet());
        await cache._loadRecency();
        final entries = {
          for (final entry in cache._index.values) entry.dataName,
        };
        await cache._leases.attach(
          isEntry: entries.contains,
          isHeld: (name) =>
              recovered.held.containsKey(DiskLayout.hashOfDataName(name)),
          locate: layout.dataFile,
        );
        await onAttached?.call();
        return cache;
      });
    } catch (_) {
      // Leases it took over must be free for the next open.
      opened?._leases.detach();
      _openDirectories.remove(identity);
      await handle?.close();
      rethrow;
    }
  }

  /// Content bytes of the entries that can be served.
  int get sizeBytes => _sizeBytes;

  /// Entries that can be served, including stale ones not yet dropped.
  int get length => _index.length;

  /// Fresh entries dropped to make room.
  int get evictions => _evictions;

  /// Whether there is an entry for [key], fresh or not.
  bool contains(String key) => _index.containsKey(_checkedHash(key));

  /// Marks the entry for [key] as just used, if there is one. For a use that
  /// did not come through this class, such as a hit in memory.
  void touch(String key) {
    final hash = _checkedHash(key);
    if (_index.containsKey(hash)) _use(hash);
  }

  /// The entry for [key], or null if there is none or it is stale.
  Future<DiskEntry?> lookup(String key) async {
    final hash = _checkedHash(key);
    return _lock.withKey(hash, () async {
      final entry = await _fresh(hash);
      if (entry != null) _use(hash);
      return entry;
    });
  }

  /// The content for [key] read into memory, or null.
  Future<DiskContent?> read(String key) async {
    final hash = _checkedHash(key);
    return _lock.withKey(hash, () async {
      final entry = await _fresh(hash);
      if (entry == null) return null;
      final bytes = await _storage(
          'Could not read an entry', () => entry.file.readAsBytes());
      _use(hash);
      return (bytes: bytes, expiresAt: entry.expiresAt);
    });
  }

  /// A lease on the file of the entry for [key], or null if there is none or
  /// it is stale.
  ///
  /// The file is not deleted until every lease on it is released, whatever
  /// happens to the entry.
  Future<CacheFileLease?> acquire(String key) async {
    final hash = _checkedHash(key);
    // Eviction, removal and replacement of this key take the same lock, so
    // none of them can come between finding the file and claiming it.
    return _lock.withKey(hash, () async {
      final entry = await _fresh(hash);
      if (entry == null) return null;
      _use(hash);
      return _leases.lease(entry.file, entry.sizeBytes);
    });
  }

  /// A hold on the kept bytes of an unfinished download of [key] from [url], or
  /// null if nothing may be kept. See [PartialStore.claim].
  Future<PartialBody?> claimPartial(
    String key,
    Uri url, {
    required CancelToken abort,
    required bool Function() current,
  }) async {
    if (_closing != null) return null;
    return partials.claim(key, url, abort: abort, current: current);
  }

  Future<bool> _reservePartial(
    String key,
    String hash,
    int extra,
    void Function() granted,
  ) async {
    if (_closing != null) return false;
    final active = _ActiveWrite();
    _writes.add(active);
    final ticket = _invalidations.begin(key);
    try {
      if (await _reserve(hash, extra, active, ticket) != null) return false;
      // From the writes in progress to the kept bytes, with nothing between.
      _pendingBytes -= extra;
      granted();
      return true;
    } on CacheClosedException {
      return false;
    } finally {
      _invalidations.release(ticket);
      _writes.remove(active);
      active.finished.complete();
    }
  }

  /// Streams [content] to disk and makes it the entry for [key].
  ///
  /// [ticket] is one taken before the content was requested; without it, only
  /// removals made after this call are noticed. Errors from [content] are
  /// passed through unchanged. File errors throw [CacheStorageException]. In
  /// both cases the older entry is kept.
  Future<WriteOutcome> write(
    String key,
    Stream<List<int>> content, {
    DateTime? expiresAt,
    int? expectedLength,
    WriteTicket? ticket,
  }) async {
    final hash = _checkedHash(key);
    final ownTicket = ticket == null ? _invalidations.begin(key) : null;
    final active = _ActiveWrite();
    _writes.add(active);
    try {
      // Counted between evictions, not during one: an entry that became
      // protected part way could leave earlier evictions for nothing.
      await _space.exclusive(() async {
        _writing[hash] = (_writing[hash] ?? 0) + 1;
      });
      // Older than what is being written, and its space may be needed.
      await partials.drop(hash);
      return await _write(hash, content, active, (ticket ?? ownTicket)!,
          expiresAt, expectedLength);
    } finally {
      if (ownTicket != null) _invalidations.release(ownTicket);
      _writes.remove(active);
      final others = _writing[hash]! - 1;
      if (others == 0) {
        _writing.remove(hash);
      } else {
        _writing[hash] = others;
      }
      active.finished.complete();
    }
  }

  /// Removes [key], and any unfinished download of it. Returns whether there
  /// was an entry.
  ///
  /// Writes of [key] already running will store nothing.
  Future<bool> remove(String key) async {
    final hash = _checkedHash(key);
    _invalidations.invalidate(key);
    return _lock.withKey(hash, () async {
      await partials.drop(hash);
      return _drop(hash);
    });
  }

  /// Removes every entry. Writes already running will store nothing.
  Future<void> clear() async {
    _checkOpen();
    _invalidations.invalidateAll();
    return _lock.exclusive(() async {
      await partials.dropAll();
      final metas = await _storage('Could not list the cache',
          () => _layout.entries.list(followLinks: false).toList());
      final hashes = {
        ..._index.keys,
        ..._held.keys,
        for (final entity in metas)
          if (entity is File)
            if (DiskLayout.hashOfMetaName(p.basename(entity.path))
                case final hash?)
              hash,
      };
      CacheStorageException? failure;
      for (final hash in hashes) {
        try {
          await _drop(hash);
        } on CacheStorageException catch (error) {
          failure = error;
        }
      }
      if (failure != null) throw failure;
    });
  }

  /// Removes every stale entry. Returns how many there were.
  Future<int> removeExpired() async {
    _checkOpen();
    return _lock.exclusive(() async {
      await partials.removeExpired();
      final now = _clock();
      final stale = [
        for (final MapEntry(:key, :value) in _index.entries)
          if (value.expiresAt case final at? when !now.isBefore(at)) key,
      ];
      var removed = 0;
      CacheStorageException? failure;
      for (final hash in stale) {
        try {
          if (await _drop(hash)) removed++;
        } on CacheStorageException catch (error) {
          failure = error;
        }
      }
      if (failure != null) throw failure;
      return removed;
    });
  }

  /// Stops running writes, waits for commits and releases the directory.
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    final writes = _writes.toList();
    for (final write in writes) {
      write.abort();
    }
    await Future.wait([for (final write in writes) write.finished.future]);
    await _lock.exclusive(() async {
      await partials.close();
      for (final hash in _index.keys.toList()) {
        await _writeRecency(hash);
      }
      try {
        await _storage('Could not release the cache directory', () async {
          await _lockHandle.close();
          await onRelease?.call();
        });
      } finally {
        // Before the directory can be opened again.
        _leases.detach();
        _openDirectories.remove(_identity);
      }
    });
  }

  Future<WriteOutcome> _write(
    String hash,
    Stream<List<int>> content,
    _ActiveWrite active,
    WriteTicket ticket,
    DateTime? expiresAt,
    int? expectedLength,
  ) async {
    var reserved = 0;
    if (expectedLength != null && expectedLength > 0) {
      var granted = false;
      try {
        final refusal = await _reserve(hash, expectedLength, active, ticket);
        if (refusal != null) return refusal;
        granted = true;
        reserved = expectedLength;
      } finally {
        // Listen and cancel, so that the source can release its resources.
        if (!granted) unawaited(content.listen(null).cancel());
      }
    }

    final temp = _layout.newTempFile(hash);
    final source = StreamIterator(content);
    RandomAccessFile? output;
    var written = 0;
    try {
      output = await _storage('Could not create a temporary file',
          () => temp.open(mode: FileMode.writeOnly));
      while (await active.next(source)) {
        final chunk = source.current;
        final end = written + chunk.length;
        final extra = end - reserved;
        if (extra > 0) {
          // Only content of unknown or understated length gets here. Nothing
          // is evicted for it, as its size is not known.
          if (end > maxBytes) return WriteOutcome.tooLarge;
          if (extra > _freeBytes) return WriteOutcome.full;
          // Reserve before awaiting, so parallel writes see each other.
          reserved += extra;
          _pendingBytes += extra;
        }
        written = end;
        await _storage(
            'Could not write an entry', () => output!.writeFrom(chunk));
      }
      if (active.aborted) throw const CacheClosedException();

      await _storage('Could not write an entry', () async {
        await output!.flush();
        await output!.close();
        output = null;
        await onStep?.call(WriteStep.dataWritten);
      });

      if (expectedLength != null && written != expectedLength) {
        return WriteOutcome.incomplete;
      }
      return await _lock.withKey(hash, () async {
        if (!ticket.isValid) return WriteOutcome.discarded;
        if (written == 0) {
          await _drop(hash);
          return WriteOutcome.empty;
        }
        await _commit(hash, temp, written, expiresAt, onCommitted: () {
          _pendingBytes -= reserved;
          reserved = 0;
        });
        return WriteOutcome.stored;
      });
    } finally {
      // Not awaited: cancelling a stalled generator never completes.
      source.cancel().ignore();
      try {
        await output?.close();
      } on FileSystemException {
        // The original error matters more.
      }
      // The space is given back only once the file is gone.
      if (!await _discard(temp)) _markStuck(temp, written);
      _pendingBytes -= reserved;
    }
  }

  /// What is left of [maxBytes]. Negative after the budget was lowered.
  int get _freeBytes =>
      maxBytes -
      _sizeBytes -
      _heldBytes -
      _stuckBytes -
      _removingBytes -
      _pendingBytes -
      partials.bytes -
      _leases.retiredBytes;

  /// Reserves [length] bytes, evicting if needed. Returns why it could not, or
  /// null once reserved.
  Future<WriteOutcome?> _reserve(
    String hash,
    int length,
    _ActiveWrite active,
    WriteTicket ticket,
  ) async {
    if (length > maxBytes) return WriteOutcome.tooLarge;
    return _space.exclusive(() async {
      // A write that will be discarded must not cost other entries.
      if (length > _freeBytes) {
        await _makeRoom(length, active, ticket);
      }
      if (active.aborted) throw const CacheClosedException();
      if (length > _freeBytes) {
        return ticket.isValid ? WriteOutcome.full : WriteOutcome.discarded;
      }
      // Nothing is awaited since the check, so no one else can take this.
      _pendingBytes += length;
      return null;
    });
  }

  /// Evicts until [length] bytes are free. It stops, or does not start, when
  /// evicting every entry still open to it would not be enough. Entries being
  /// written are left alone. Files already being deleted are waited for first.
  /// Must run under [_space].
  Future<void> _makeRoom(
      int length, _ActiveWrite active, WriteTicket ticket) async {
    await _retryStuck();
    // Unfinished downloads nobody is working on go before any entry.
    bool wanted() => length > _freeBytes && !active.aborted && ticket.isValid;
    if (wanted()) await partials.waitForEnding();
    await partials.dropIdle(() => !wanted());
    final tried = <String>{};
    final usedOnce = <String>{};
    var evicted = false;
    while (wanted()) {
      var evictable = 0;
      for (final MapEntry(:key, :value) in _index.entries) {
        if (!tried.contains(key) &&
            !_writing.containsKey(key) &&
            !_isLeased(value)) {
          evictable += value.sizeBytes;
        }
      }
      // Checked every time: a file that would not go lowers what is possible.
      if (length > _freeBytes + _removingBytes + evictable) return;
      // Space on its way may be enough, so nothing is evicted before it is in.
      if (_removingBytes > 0) {
        await (_removal ??= Completer<void>()).future;
        continue;
      }
      final victim = _nextVictim(tried);
      if (victim == null) return;

      _victim = victim;
      _victimUsed = false;
      onVictim?.call(victim);
      await _lock.withKey(victim, () async {
        final metadata = _index[victim];
        // Removed, or no longer needed, while this waited its turn.
        if (metadata == null || !wanted() || _removingBytes > 0) return;
        // Leased after it was chosen.
        if (_isLeased(metadata)) {
          tried.add(victim);
          return;
        }
        if (_victimUsed) {
          if (usedOnce.add(victim)) return;
          // In use every time. It stays only if nothing has gone yet; giving
          // up on it later could leave the other evictions for nothing.
          if (!evicted) {
            tried.add(victim);
            return;
          }
        }
        tried.add(victim);
        final stale = _isStale(metadata);
        try {
          if (await _drop(victim)) {
            evicted = true;
            if (!stale) _evictions++;
          }
        } on CacheStorageException {
          // It stays an entry; the next one is tried.
        }
      });
      _victim = null;
    }
  }

  /// The stale entry used longest ago, or failing that the entry used longest
  /// ago, leaving out [excluded].
  String? _nextVictim(Set<String> excluded) {
    String? oldest;
    for (final hash in _recency.keys) {
      if (excluded.contains(hash) || _writing.containsKey(hash)) continue;
      if (_isLeased(_index[hash]!)) continue;
      if (_isStale(_index[hash]!)) return hash;
      oldest ??= hash;
    }
    return oldest;
  }

  bool _isLeased(DiskMetadata metadata) =>
      LeaseBook.isLeased(_layout.dataFile(metadata.dataName));

  bool _isStale(DiskMetadata metadata) {
    final expiresAt = metadata.expiresAt;
    return expiresAt != null && !_clock().isBefore(expiresAt);
  }

  void _use(String hash) {
    if (hash == _victim) _victimUsed = true;
    final now = _clock();
    // Removed first, so that it moves to the most recently used end.
    _recency.remove(hash);
    _recency[hash] = now;
    final written = _written[hash];
    if (_closing == null &&
        (written == null || now.difference(written) >= _recencyWriteInterval)) {
      // Claimed now, so that a burst of hits queues one write.
      _written[hash] = now;
      unawaited(_lock.withKey(hash, () => _writeRecency(hash, force: true)));
    }
  }

  /// Puts the time of last use on the data file, where it survives a restart.
  /// Must run under the key's lock.
  Future<void> _writeRecency(String hash, {bool force = false}) async {
    final metadata = _index[hash];
    final used = _recency[hash];
    if (metadata == null || used == null) return;
    if (!force && _written[hash] == used) return;
    _written[hash] = used;
    await _stamp(_layout.dataFile(metadata.dataName), used);
  }

  static Future<void> _stamp(File file, DateTime time) async {
    try {
      // Setting the time follows a link, which could lead anywhere.
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type != FileSystemEntityType.file) return;
      await file.setLastModified(time);
    } on FileSystemException {
      // Recency only steers eviction; losing some of it is harmless.
    }
  }

  /// Orders the recovered entries by the times on their data files, and by
  /// creation where those are equal, as they have whole seconds only.
  Future<void> _loadRecency() async {
    final used = <String, DateTime>{};
    for (final MapEntry(:key, :value) in _index.entries) {
      try {
        used[key] = await _layout.dataFile(value.dataName).lastModified();
      } on FileSystemException {
        used[key] = value.createdAt;
      }
    }
    final order = used.keys.toList()
      ..sort((a, b) {
        final byUse = used[a]!.compareTo(used[b]!);
        return byUse != 0
            ? byUse
            : _index[a]!.createdAt.compareTo(_index[b]!.createdAt);
      });
    for (final hash in order) {
      _recency[hash] = used[hash]!;
      _written[hash] = used[hash]!;
    }
  }

  Future<void> _commit(
    String hash,
    File temp,
    int size,
    DateTime? expiresAt, {
    required void Function() onCommitted,
  }) async {
    final metadata = DiskMetadata(
      dataName: _layout.newDataName(hash),
      sizeBytes: size,
      createdAt: _clock().toUtc(),
      expiresAt: expiresAt?.toUtc(),
    );
    final data = _layout.dataFile(metadata.dataName);
    final tempMeta = _layout.newTempFile(hash);
    final old = _index[hash];
    var committed = false;
    try {
      await _storage('Could not commit an entry', () async {
        await temp.rename(data.path);
        await _stamp(data, metadata.createdAt);
        await onStep?.call(WriteStep.dataRenamed);
        await tempMeta.writeAsBytes(metadata.encode(), flush: true);
        await onStep?.call(WriteStep.metaWritten);
        // Replaces the older metadata, which stays in place if this fails.
        await _renameWithRetry(tempMeta, _layout.metaFile(hash).path);
        committed = true;
        _index[hash] = metadata;
        _recency.remove(hash);
        _recency[hash] = metadata.createdAt;
        _written[hash] = metadata.createdAt;
        _sizeBytes += size - (old?.sizeBytes ?? 0);
        // The old file takes up space until it is gone.
        _removingBytes += old?.sizeBytes ?? 0;
        onCommitted();
        await onStep?.call(WriteStep.committed);
      });
    } finally {
      if (!committed) {
        if (!await _discard(data)) _markStuck(data, size);
        await _discard(tempMeta);
      } else if (old != null) {
        // Also after an error, or eviction would wait for these bytes for ever.
        await _discardData(old);
      }
    }
    await _releaseHeld(hash, keep: metadata.dataName);
  }

  static Future<void> _renameWithRetry(File file, String path) async {
    for (final delay in _renameDelays) {
      try {
        await file.rename(path);
        return;
      } on FileSystemException {
        // Windows refuses while a scanner or reader has the target open.
        await Future<void>.delayed(delay);
      }
    }
    await file.rename(path);
  }

  /// Must run under the key's lock.
  Future<DiskEntry?> _fresh(String hash) async {
    final metadata = _index[hash];
    if (metadata == null) return null;
    final file = _layout.dataFile(metadata.dataName);
    final entry = CacheEntry(
      key: hash,
      sizeBytes: metadata.sizeBytes,
      createdAt: metadata.createdAt,
      lastAccessedAt: metadata.createdAt,
      expiresAt: metadata.expiresAt,
    );
    if (entry.isExpiredAt(_clock())) {
      await _drop(hash);
      return null;
    }
    final intact = await _storage('Could not check an entry', () async {
      try {
        return !await FileSystemEntity.isLink(file.path) &&
            await file.length() == metadata.sizeBytes;
      } on PathNotFoundException {
        return false;
      }
    });
    if (!intact) {
      await _drop(hash);
      return null;
    }
    return (
      file: file,
      sizeBytes: metadata.sizeBytes,
      expiresAt: metadata.expiresAt,
    );
  }

  /// Deletes the metadata, which removes the entry, and then the data.
  /// Must run under the key's lock.
  Future<bool> _drop(String hash) async {
    final meta = _layout.metaFile(hash);
    final ours = await _storage('Could not remove an entry', () async {
      final type = await FileSystemEntity.type(meta.path, followLinks: false);
      // A link or folder with this name is not ours to delete.
      if (type == FileSystemEntityType.link ||
          type == FileSystemEntityType.directory) {
        return false;
      }
      try {
        await onDelete?.call(meta);
        await meta.delete();
      } on PathNotFoundException {
        // Already gone.
      }
      return true;
    });
    if (!ours) return false;
    final old = _index.remove(hash);
    _recency.remove(hash);
    _written.remove(hash);
    if (old != null) {
      _sizeBytes -= old.sizeBytes;
      _removingBytes += old.sizeBytes;
      await _discardData(old);
    }
    await _releaseHeld(hash);
    return old != null;
  }

  /// Deletes data that was held for unreadable metadata, now that the metadata
  /// has been replaced or removed.
  Future<void> _releaseHeld(String hash, {String? keep}) async {
    var size = _held.remove(hash);
    if (size == null) return;
    try {
      final kept = <File>[];
      await for (final entity in _layout.data.list(followLinks: false)) {
        final name = p.basename(entity.path);
        if (entity is! File ||
            name == keep ||
            DiskLayout.hashOfDataName(name) != hash ||
            // Counted by the lease book already.
            LeaseBook.isRetired(entity)) {
          continue;
        }
        if (LeaseBook.isLeased(entity)) {
          final length = await entity.length();
          if (_leases.retire(entity)) {
            // From the held count to the retired count, with nothing awaited
            // between, so that it is never counted twice.
            _heldBytes -= length;
            size = size! - length;
            continue;
          }
        }
        if (!await _discard(entity)) kept.add(entity);
      }
      for (final file in kept) {
        _markStuck(file, await file.length());
      }
      _heldBytes -= size!;
    } on FileSystemException {
      // They stay counted; recovery will deal with them.
    }
  }

  /// Deletes a replaced or removed data file, whose size is counted as being
  /// removed, unless it is leased.
  Future<void> _discardData(DiskMetadata old) async {
    final file = _layout.dataFile(old.dataName);
    if (_leases.retire(file)) {
      // Counted by the lease book from here on.
      _removingBytes -= old.sizeBytes;
      _wakeEviction();
      return;
    }
    await _deleteCounted(file, old.sizeBytes);
  }

  /// Deletes a retired file whose last lease has just been released.
  Future<void> _deleteReleased(File file, int size, [Future<void>? after]) {
    // Counted at once, so that the space is not taken for free.
    _removingBytes += size;
    return _deleteCounted(file, size, after);
  }

  /// Deletes a file counted in [_removingBytes]. One that stays because it is
  /// in use is counted as stuck.
  Future<void> _deleteCounted(File file, int size,
      [Future<void>? after]) async {
    var gone = false;
    try {
      if (after != null) await after;
      gone = await _discard(file);
    } finally {
      _removingBytes -= size;
      if (!gone) _markStuck(file, size);
      _wakeEviction();
    }
  }

  void _wakeEviction() {
    _removal?.complete();
    _removal = null;
  }

  void _markStuck(File file, int size) {
    _stuckBytes += size - (_stuck[file.path] ?? 0);
    _stuck[file.path] = size;
  }

  /// Tries again to delete what was in use before.
  Future<void> _retryStuck() async {
    for (final path in _stuck.keys.toList()) {
      if (await _discard(File(path))) _stuckBytes -= _stuck.remove(path) ?? 0;
    }
  }

  /// Deletes a regular file that no longer matters, and returns false if it is
  /// still there. Recovery deals with what is left.
  Future<bool> _discard(File file) async {
    // The last guard: whatever led here, a leased name is not deleted.
    if (LeaseBook.isLeased(file)) return false;
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.file) {
        await onDelete?.call(file);
        await file.delete();
      }
      return true;
    } on PathNotFoundException {
      return true;
    } on FileSystemException {
      // Another delete of the same file may have got there first, which Windows
      // can report as access denied.
      return await FileSystemEntity.type(file.path, followLinks: false) ==
          FileSystemEntityType.notFound;
    }
  }

  String _checkedHash(String key) {
    _checkOpen();
    if (key.isEmpty) {
      throw ArgumentError.value(key, 'key', 'must not be empty');
    }
    return DiskLayout.hashOf(key);
  }

  void _checkOpen() {
    if (_closing != null) throw const CacheClosedException();
  }

  static Future<void> _requireAbsentOr(
      FileSystemEntityType expected, String path) async {
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type != FileSystemEntityType.notFound && type != expected) {
      throw const CacheStorageException(
          'The cache directory contains a link or an unexpected object');
    }
  }

  static Future<T> _storage<T>(
      String message, Future<T> Function() action) async {
    try {
      return await action();
    } on FileSystemException catch (error) {
      throw CacheStorageException(message, cause: error);
    }
  }
}

/// Lets [DiskCache.close] interrupt a write that is waiting for content.
final class _ActiveWrite {
  final Completer<void> finished = Completer<void>();
  Completer<bool>? _waiting;
  bool aborted = false;

  /// Like [StreamIterator.moveNext], but returns false once aborted.
  Future<bool> next(StreamIterator<List<int>> source) {
    if (aborted) return Future.value(false);
    final waiting = _waiting = Completer<bool>();
    source.moveNext().then(
      (hasNext) {
        if (!waiting.isCompleted) waiting.complete(hasNext);
      },
      onError: (Object error, StackTrace stack) {
        if (!waiting.isCompleted) waiting.completeError(error, stack);
      },
    );
    return waiting.future;
  }

  void abort() {
    aborted = true;
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) waiting.complete(false);
  }
}
