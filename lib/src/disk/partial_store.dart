import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../cancel_token.dart';
import '../internal/key_lock.dart';
import '../network/resume.dart';
import 'disk_layout.dart';

/// Reserves [extra] bytes of the disk budget for the kept bytes of [hash],
/// evicting if needed. [granted] is called in the same step as the space is
/// taken. Returns whether it was.
typedef PartialReservation = Future<bool> Function(
    String key, String hash, int extra, void Function() granted);

/// The unfinished downloads of a disk cache.
///
/// [bytes] is what they take of its budget. All file work on the kept bytes of
/// one hash runs under a lock of its own, and nothing else is awaited under it,
/// so it can be waited for while any lock of the cache is held.
final class PartialStore {
  /// A store in [layout], asking [reserve] and [free] for space.
  PartialStore(
    this._layout,
    this._clock, {
    required PartialReservation reserve,
    required int Function() free,
  })  : _reserve = reserve,
        _free = free;

  /// Kept bytes unused for this long are deleted.
  static const maxAge = Duration(days: 7);

  /// The smallest content worth keeping.
  static const defaultMinBytes = 64 * 1024;

  static const _version = 1;
  static const _maxMetaBytes = 4096;

  final DiskLayout _layout;
  final DateTime Function() _clock;
  final PartialReservation _reserve;
  final int Function() _free;
  final KeyLock _files = KeyLock();

  /// Kept bytes nobody holds, by hash.
  final Map<String, ({int size, DateTime used})> _idle = {};
  final Map<String, _Hold> _holds = {};
  int _bytes = 0;
  bool _closed = false;

  /// Content smaller than this is not kept.
  int minBytes = defaultMinBytes;

  /// Called before kept bytes are appended. Throwing a [FileSystemException]
  /// makes the append fail.
  @visibleForTesting
  Future<void> Function()? onAppend;

  /// Bytes of the disk budget taken.
  int get bytes => _bytes;

  /// The file holding the bytes of [hash].
  File dataFile(String hash) =>
      File(p.join(_layout.partial.path, '$hash.part'));

  /// The metadata of [hash].
  File metaFile(String hash) =>
      File(p.join(_layout.partial.path, '$hash.meta'));

  /// Takes what an earlier run left, deleting what cannot be used. Hashes in
  /// [committed] have an entry, so nothing is left to resume.
  Future<void> load(Set<String> committed) async {
    final found = await _layout.partial.list(followLinks: false).toList();
    final hashes = <String>{
      for (final entity in found)
        if (entity is File)
          if (DiskLayout.hashOfPartialName(p.basename(entity.path))
              case final hash?)
            hash,
    };
    for (final hash in hashes) {
      final meta = committed.contains(hash) ? null : await _readMeta(hash);
      var size = 0;
      DateTime? used;
      try {
        final data = dataFile(hash);
        if (await FileSystemEntity.type(data.path, followLinks: false) ==
            FileSystemEntityType.file) {
          size = await data.length();
          used = await data.lastModified();
        }
      } on FileSystemException {
        size = 0;
      }
      final usable = meta != null &&
          used != null &&
          size > 0 &&
          (meta.total == null || size <= meta.total!) &&
          _clock().difference(used) < maxAge;
      if (usable) {
        _idle[hash] = (size: size, used: used);
        _bytes += size;
      } else if (!await _delete(hash) && size > 0) {
        _idle[hash] = (size: size, used: DateTime.utc(1970));
        _bytes += size;
      }
    }
  }

  /// A hold on the kept bytes of [key], to be downloaded from [url], or null if
  /// nothing may be kept.
  ///
  /// A holder whose [abort] was cancelled is waited for. [current] says whether
  /// the caller's download may still store what it gets.
  Future<PartialBody?> claim(
    String key,
    Uri url, {
    required CancelToken abort,
    required bool Function() current,
  }) async {
    final hash = DiskLayout.hashOf(key);
    for (var other = _holds[hash]; other != null; other = _holds[hash]) {
      if (_closed || !other._ending) return null;
      await other._done.future;
    }
    if (_closed || abort.isCancelled || !current()) return null;
    final kept = _idle.remove(hash);
    final source = sha256
        .convert(utf8.encode('${url.scheme}://${url.host}:${url.port}'
            '${url.path}'))
        .toString();
    final hold = _Hold(this, key, hash, source, abort);
    _holds[hash] = hold;
    if (kept != null) await hold._load(kept);
    return hold;
  }

  /// Drops what is kept for [hash]. A running download keeps nothing more.
  Future<void> drop(String hash) async {
    final hold = _holds.remove(hash);
    if (hold != null) {
      await hold._kill();
      return;
    }
    final kept = _idle.remove(hash);
    if (kept != null) await _discardIdle(hash, kept);
  }

  /// Drops everything kept.
  Future<void> dropAll() async {
    for (final hash in {..._idle.keys, ..._holds.keys}) {
      await drop(hash);
    }
  }

  /// Waits for cancelled downloads to give up what they hold. Not for one that
  /// is preparing, which may be waiting for space itself.
  Future<void> waitForEnding() => Future.wait([
        for (final hold in _holds.values)
          if (hold._ending && !hold._preparing) hold._done.future,
      ]);

  /// Drops what nobody holds, oldest first, until [enough].
  Future<void> dropIdle(bool Function() enough) async {
    final order = _idle.keys.toList()
      ..sort((a, b) => _idle[a]!.used.compareTo(_idle[b]!.used));
    for (final hash in order) {
      if (enough()) return;
      final kept = _idle.remove(hash);
      if (kept != null) await _discardIdle(hash, kept);
    }
  }

  /// Drops what has not been used for [maxAge].
  Future<void> removeExpired() async {
    for (final hash in _idle.keys.toList()) {
      final kept = _idle[hash];
      if (kept == null || _clock().difference(kept.used) < maxAge) continue;
      _idle.remove(hash);
      await _discardIdle(hash, kept);
    }
  }

  /// Stops all keeping and waits for the file work. What is kept stays.
  Future<void> close() async {
    _closed = true;
    await Future.wait([for (final hold in _holds.values) hold._stop()]);
    await _files.exclusive(() async {});
  }

  Future<void> _discardIdle(
          String hash, ({int size, DateTime used}) kept) async =>
      _files.withKey(hash, () async {
        if (await _delete(hash)) {
          _bytes -= kept.size;
          return;
        }
        // Still there, so still counted: by the download that has claimed the
        // key since, if one has.
        final hold = _holds[hash];
        if (hold != null) {
          hold._reserved += kept.size;
        } else {
          _count(hash, kept.size, kept.size, kept.used);
        }
      });

  /// Counts [size] for the files of [hash], in place of [held] and of anything
  /// listed for them before. They are the same files, so never counted twice.
  void _count(String hash, int held, int size, DateTime used) {
    final listed = _idle.remove(hash);
    _bytes += size - held - (listed?.size ?? 0);
    if (size > 0) _idle[hash] = (size: size, used: used);
  }

  /// Deletes the files of [hash]. Returns false if the data is still there.
  Future<bool> _delete(String hash) async {
    for (final file in [metaFile(hash), dataFile(hash)]) {
      try {
        if (await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.file) {
          await file.delete();
        }
      } on PathNotFoundException {
        // Already gone.
      } on FileSystemException {
        if (file.path.endsWith('.part')) return false;
      }
    }
    return true;
  }

  Future<_Meta?> _readMeta(String hash) async {
    try {
      final file = metaFile(hash);
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() > _maxMetaBytes) {
        return null;
      }
      final json = jsonDecode(utf8.decode(await file.readAsBytes()));
      if (json
          case {
            'v': _version,
            'source': final String source,
            'etag': final Object? etag,
            'modified': final Object? modified,
            'total': final Object? total,
          }
          when (etag == null ||
                  etag is String && Validators.isStrongTag(etag)) &&
              (modified == null ||
                  modified is String && Validators.isDate(modified)) &&
              (etag != null || modified != null) &&
              (total == null || total is int && total > 0)) {
        return _Meta(
          source,
          Validators(etag: etag as String?, lastModified: modified as String?),
          total as int?,
        );
      }
      return null;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }
}

final class _Meta {
  _Meta(this.source, this.validators, this.total);

  final String source;
  final Validators validators;
  final int? total;
}

/// The one [PartialBody] of a hash that may write.
final class _Hold implements PartialBody {
  _Hold(this._store, this._key, this._hash, this._source, CancelToken abort) {
    _unlisten = abort.listen(() => _ending = true);
  }

  final PartialStore _store;
  final String _key;
  final String _hash;
  final String _source;
  final Completer<void> _done = Completer();
  late final void Function() _unlisten;

  /// Cancelled: what follows may wait for this hold.
  bool _ending = false;

  /// Dropped or closed: no more file work.
  bool _dead = false;

  bool _recording = false;

  /// Inside [begin] or [resume], which may wait for space.
  bool _preparing = false;
  RandomAccessFile? _output;

  /// When the kept bytes last grew, while this hold has added none: a download
  /// that brings nothing must not put off their expiry.
  DateTime? _used;

  /// Bytes counted in the store for this hold.
  int _reserved = 0;

  /// Bytes in the file.
  int _written = 0;

  /// Bytes accepted, on disk or on their way.
  int _accepted = 0;

  /// Chunks waiting for enough of them to be worth a file.
  final List<List<int>> _early = [];

  @override
  Validators? validators;

  @override
  int? total;

  @override
  int get length => validators == null ? 0 : _written;

  Future<T> _locked<T>(Future<T> Function() action) =>
      _store._files.withKey(_hash, action);

  @override
  Future<void> settle() => _locked(() async {});

  Future<void> _load(({int size, DateTime used}) kept) async {
    _reserved = kept.size;
    final usable = await _locked(() async {
      final meta = await _store._readMeta(_hash);
      if (meta == null ||
          meta.source != _source ||
          _store._clock().difference(kept.used) >= PartialStore.maxAge) {
        return false;
      }
      try {
        final size = await _store.dataFile(_hash).length();
        if (size != kept.size) return false;
      } on FileSystemException {
        return false;
      }
      validators = meta.validators;
      total = meta.total;
      _used = kept.used;
      _written = _accepted = kept.size;
      return true;
    });
    if (!usable) await discard();
  }

  @override
  Future<Uint8List?> read() => _locked(() async {
        if (_dead) return null;
        try {
          final bytes = await _store.dataFile(_hash).readAsBytes();
          return bytes.length == _written ? bytes : null;
        } on FileSystemException {
          return null;
        }
      });

  @override
  Future<void> begin(Validators validators, int? total) =>
      _prepare(() => _begin(validators, total));

  @override
  Future<void> resume(int? total) => _prepare(() => _resume(total));

  Future<void> _prepare(Future<void> Function() action) async {
    // A write holding the lock on space may be waiting for this hold to end, so
    // one that is ending must not ask for any.
    if (_ending) return;
    _preparing = true;
    try {
      await action();
    } finally {
      _preparing = false;
    }
  }

  /// Whether the data may be opened: a link there would be written through.
  Future<bool> _writable() async {
    final type = await FileSystemEntity.type(_store.dataFile(_hash).path,
        followLinks: false);
    return type == FileSystemEntityType.notFound ||
        type == FileSystemEntityType.file;
  }

  Future<void> _begin(Validators validators, int? total) async {
    await discard();
    // Still counted means still there: new metadata must not describe it.
    if (_dead || _reserved > 0) return;
    if (total != null && total < _store.minBytes) return;
    if (total != null && !await _grow(total)) return;
    await _locked(() async {
      if (_dead) return;
      try {
        if (!await _writable()) return;
        final temp = _store._layout.newTempFile(_hash);
        await temp.writeAsBytes(
          utf8.encode(jsonEncode({
            'v': PartialStore._version,
            'source': _source,
            'etag': validators.etag,
            'modified': validators.lastModified,
            'total': total,
          })),
          flush: true,
        );
        await temp.rename(_store.metaFile(_hash).path);
        _output = await _store.dataFile(_hash).open(mode: FileMode.writeOnly);
        this.validators = validators;
        this.total = total;
        _recording = true;
      } on FileSystemException {
        // Nothing is kept. What is left goes with the hold.
      }
    });
  }

  Future<void> _resume(int? total) async {
    _recording = false;
    if (_dead || length == 0) return;
    // What an earlier try brought and never wrote comes again.
    _early.clear();
    _accepted = _written;
    if (total != null && total > _reserved && !await _grow(total - _reserved)) {
      return;
    }
    await _locked(() async {
      // An earlier try may have left it open.
      await _closeOutput();
      if (_dead) return;
      try {
        if (!await _writable()) return;
        _output =
            await _store.dataFile(_hash).open(mode: FileMode.writeOnlyAppend);
        this.total = total;
        _recording = true;
      } on FileSystemException {
        // What is there stays usable.
      }
    });
  }

  /// Reserves [extra] more bytes, evicting if needed.
  Future<bool> _grow(int extra) => _store._reserve(_key, _hash, extra, () {
        // A dropped hold gives nothing back, so it must take nothing.
        if (_dead) return;
        _reserved += extra;
        _store._bytes += extra;
      });

  @override
  void add(List<int> chunk) {
    if (!_recording || _dead) return;
    _accepted += chunk.length;
    if (total == null) {
      // Only free space is used: there is no size to make room for.
      final extra = _accepted - _reserved;
      if (extra > 0) {
        if (extra > _store._free()) {
          unawaited(discard());
          return;
        }
        _reserved += extra;
        _store._bytes += extra;
      }
      if (_accepted < _store.minBytes) {
        _early.add(chunk);
        return;
      }
    }
    final chunks = [..._early, chunk];
    _early.clear();
    unawaited(_locked(() => _append(chunks)));
  }

  Future<void> _append(List<List<int>> chunks) async {
    for (final chunk in chunks) {
      final output = _output;
      if (output == null || _dead) return;
      try {
        await _store.onAppend?.call();
        await output.writeFrom(chunk);
        _written += chunk.length;
        _used = null;
      } on FileSystemException {
        // The file may hold part of the chunk, so none of it can be trusted.
        _recording = false;
        await _closeOutput();
        validators = null;
        if (await _store._delete(_hash)) _written = 0;
        return;
      }
    }
  }

  @override
  Future<void> discard() async {
    _recording = false;
    _early.clear();
    await _locked(() async {
      await _closeOutput();
      // Forgotten even if it cannot be deleted, so it is not asked from again.
      validators = null;
      total = null;
      _used = null;
      _written = _accepted = 0;
      if (_dead || !await _store._delete(_hash)) return;
      _store._bytes -= _reserved;
      _reserved = 0;
    });
  }

  @override
  Future<void> release() async {
    // At once, so that a next download waits for this one and resumes.
    _ending = true;
    _recording = false;
    _unlisten();
    await _locked(() async {
      await _closeOutput();
      if (_dead) return;
      var size = length;
      var used = _used ?? _store._clock();
      if (size == 0 && !await _store._delete(_hash)) {
        // Still there: kept as the first to be tried again.
        size = _reserved;
        used = DateTime.utc(1970);
      }
      // Counted by what is on disk from here on.
      _store._count(_hash, _reserved, size, used);
      _reserved = 0;
    });
    if (identical(_store._holds[_hash], this)) _store._holds.remove(_hash);
    if (!_done.isCompleted) _done.complete();
  }

  /// Drops the files; the download goes on without keeping anything.
  Future<void> _kill() async {
    _dead = true;
    _recording = false;
    final taken = _reserved;
    _reserved = 0;
    await _locked(() async {
      await _closeOutput();
      validators = null;
      // What cannot be deleted stays counted as it was, never as less.
      // An eviction that failed since may have listed more than this hold had.
      final gone = await _store._delete(_hash);
      final listed = _store._idle[_hash]?.size ?? 0;
      final left = gone ? 0 : max(taken, listed);
      _store._count(_hash, taken, left, DateTime.utc(1970));
    });
    if (!_done.isCompleted) _done.complete();
  }

  /// Closes the file, keeping it.
  Future<void> _stop() {
    _ending = true;
    _recording = false;
    return _locked(() async {
      _dead = true;
      await _closeOutput();
      if (!_done.isCompleted) _done.complete();
    });
  }

  Future<void> _closeOutput() async {
    final output = _output;
    _output = null;
    try {
      await output?.close();
    } on FileSystemException {
      // Nothing to do about it.
    }
  }
}
