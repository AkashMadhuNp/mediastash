import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../cache_exception.dart';
import '../internal/cache_entry.dart';
import '../internal/invalidation_tracker.dart';
import '../internal/key_lock.dart';
import '../write_outcome.dart';
import 'disk_layout.dart';
import 'disk_metadata.dart';
import 'disk_recovery.dart';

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

  static const _renameDelays = [
    Duration(milliseconds: 10),
    Duration(milliseconds: 50),
  ];

  final DiskLayout _layout;

  /// The most content bytes on disk, counting writes in progress.
  final int maxBytes;

  final InvalidationTracker _invalidations;
  final Clock _clock;
  final String _identity;
  final RandomAccessFile _lockHandle;
  final KeyLock _lock = KeyLock();

  final Map<String, DiskMetadata> _index = {};
  final Map<String, int> _held = {};
  final Set<_ActiveWrite> _writes = {};
  int _sizeBytes = 0;
  int _heldBytes = 0;
  int _pendingBytes = 0;
  int _stuckBytes = 0;
  Future<void>? _closing;

  /// Called at each [WriteStep].
  @visibleForTesting
  Future<void> Function(WriteStep step)? onStep;

  /// Called after [close] releases the lock file.
  @visibleForTesting
  Future<void> Function()? onRelease;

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
    final layout = DiskLayout(directory);
    final identity =
        await _storage('Could not prepare the cache directory', () async {
      for (final folder in [
        layout.root,
        layout.entries,
        layout.data,
        layout.temp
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
    try {
      return await _storage('Could not open the cache', () async {
        handle = await layout.lockFile.open(mode: FileMode.append);
        await handle!.lock(FileLock.exclusive);
        final cache = DiskCache._(layout, maxBytes,
            invalidations ?? InvalidationTracker(), clock, identity, handle!);
        final recovered = await recover(layout);
        cache._index.addAll(recovered.entries);
        cache._held.addAll(recovered.held);
        for (final metadata in recovered.entries.values) {
          cache._sizeBytes += metadata.sizeBytes;
        }
        for (final size in recovered.held.values) {
          cache._heldBytes += size;
        }
        return cache;
      });
    } catch (_) {
      _openDirectories.remove(identity);
      await handle?.close();
      rethrow;
    }
  }

  /// Content bytes of the entries that can be served.
  int get sizeBytes => _sizeBytes;

  /// Entries that can be served, including stale ones not yet dropped.
  int get length => _index.length;

  /// The entry for [key], or null if there is none or it is stale.
  Future<DiskEntry?> lookup(String key) async {
    final hash = _checkedHash(key);
    return _lock.withKey(hash, () => _fresh(hash));
  }

  /// The content for [key] read into memory, or null.
  Future<DiskContent?> read(String key) async {
    final hash = _checkedHash(key);
    return _lock.withKey(hash, () async {
      final entry = await _fresh(hash);
      if (entry == null) return null;
      final bytes = await _storage(
          'Could not read an entry', () => entry.file.readAsBytes());
      return (bytes: bytes, expiresAt: entry.expiresAt);
    });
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
      return await _write(hash, content, active, (ticket ?? ownTicket)!,
          expiresAt, expectedLength);
    } finally {
      if (ownTicket != null) _invalidations.release(ownTicket);
      _writes.remove(active);
      active.finished.complete();
    }
  }

  /// Removes [key]. Returns whether there was an entry.
  ///
  /// Writes of [key] already running will store nothing.
  Future<bool> remove(String key) async {
    final hash = _checkedHash(key);
    _invalidations.invalidate(key);
    return _lock.withKey(hash, () => _drop(hash));
  }

  /// Removes every entry. Writes already running will store nothing.
  Future<void> clear() async {
    _checkOpen();
    _invalidations.invalidateAll();
    return _lock.exclusive(() async {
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
      try {
        await _storage('Could not release the cache directory', () async {
          await _lockHandle.close();
          await onRelease?.call();
        });
      } finally {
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
    if (expectedLength != null) {
      final refusal = _refusal(0, expectedLength);
      if (refusal != null) {
        // Listen and cancel, so that the source can release its resources.
        unawaited(content.listen(null).cancel());
        return refusal;
      }
    }

    final temp = _layout.newTempFile(hash);
    final source = StreamIterator(content);
    RandomAccessFile? output;
    var written = 0;
    var reserved = 0;
    try {
      output = await _storage('Could not create a temporary file',
          () => temp.open(mode: FileMode.writeOnly));
      while (await active.next(source)) {
        final chunk = source.current;
        final refusal = _refusal(written, chunk.length);
        if (refusal != null) return refusal;
        // Reserve before awaiting, so parallel writes see each other.
        written += chunk.length;
        reserved += chunk.length;
        _pendingBytes += chunk.length;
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
      _pendingBytes -= reserved;
      try {
        await output?.close();
      } on FileSystemException {
        // The original error matters more.
      }
      await _discard(temp);
    }
  }

  /// Why [more] bytes may not be written after [written], or null if they may.
  WriteOutcome? _refusal(int written, int more) {
    // No bytes always fit, even when a smaller budget has left no room.
    if (more <= 0) return null;
    // Subtracting cannot overflow, unlike adding.
    if (more > maxBytes - written) return WriteOutcome.tooLarge;
    if (more >
        maxBytes - _sizeBytes - _heldBytes - _stuckBytes - _pendingBytes) {
      return WriteOutcome.full;
    }
    return null;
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
        await onStep?.call(WriteStep.dataRenamed);
        await tempMeta.writeAsBytes(metadata.encode(), flush: true);
        await onStep?.call(WriteStep.metaWritten);
        // Replaces the older metadata, which stays in place if this fails.
        await _renameWithRetry(tempMeta, _layout.metaFile(hash).path);
        committed = true;
        _index[hash] = metadata;
        _sizeBytes += size - (old?.sizeBytes ?? 0);
        onCommitted();
        await onStep?.call(WriteStep.committed);
      });
    } finally {
      if (!committed) {
        await _discard(data);
        await _discard(tempMeta);
      }
    }
    if (old != null) await _discardData(old);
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
        await meta.delete();
      } on PathNotFoundException {
        // Already gone.
      }
      return true;
    });
    if (!ours) return false;
    final old = _index.remove(hash);
    if (old != null) {
      _sizeBytes -= old.sizeBytes;
      await _discardData(old);
    }
    await _releaseHeld(hash);
    return old != null;
  }

  /// Deletes data that was held for unreadable metadata, now that the metadata
  /// has been replaced or removed.
  Future<void> _releaseHeld(String hash, {String? keep}) async {
    final size = _held.remove(hash);
    if (size == null) return;
    _heldBytes -= size;
    try {
      await for (final entity in _layout.data.list(followLinks: false)) {
        final name = p.basename(entity.path);
        if (entity is File &&
            name != keep &&
            DiskLayout.hashOfDataName(name) == hash) {
          await _discard(entity);
        }
      }
    } on FileSystemException {
      // Recovery will remove them.
    }
  }

  /// Deletes a replaced or removed data file. One that stays because it is in
  /// use still takes up space, so it keeps counting until the next open.
  Future<void> _discardData(DiskMetadata old) async {
    if (!await _discard(_layout.dataFile(old.dataName))) {
      _stuckBytes += old.sizeBytes;
    }
  }

  /// Deletes a regular file that no longer matters, and returns false if it is
  /// still there. Recovery deals with what is left.
  static Future<bool> _discard(File file) async {
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.file) await file.delete();
      return true;
    } on PathNotFoundException {
      return true;
    } on FileSystemException {
      return false;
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
