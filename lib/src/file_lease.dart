import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

/// A claim on a cached file: the cache does not delete it until the claim is
/// released.
///
/// Eviction skips the file. If its key is replaced, removed, cleared or
/// expires, the cache stops serving this file but keeps it until the last lease
/// on it is released. Until then it counts against the disk budget.
///
/// Release every lease, after closing whatever has the file open. A forgotten
/// lease keeps its file until the process ends.
///
/// Treat the file as read-only. Leases work within one isolate; they do not
/// stop other processes or your own code from deleting the file.
abstract interface class CacheFileLease {
  /// The cached file, as an absolute path.
  ///
  /// Throws a [StateError] once released, as the file may then disappear.
  File get file;

  /// Whether [release] has been called.
  bool get isReleased;

  /// Gives up the claim. Calling it again does nothing.
  ///
  /// The claim ends as soon as this is called. The future completes once a
  /// file that was waiting for this lease has been deleted. It never fails: a
  /// file that cannot be deleted is tried again later.
  Future<void> release();
}

/// One cache's view of the leased files. Not exported.
///
/// The leases themselves are shared by the whole isolate. They so outlive the
/// cache, and are found again however the directory is spelled when it is next
/// opened. They are kept by data file name, which is unique to one write, and no
/// file whose name is leased is deleted.
///
/// A copy of a cache directory has the same names. That is not supported: its
/// bytes may be miscounted or stay on disk, but nothing leased is deleted.
///
/// Every method is synchronous, so calls cannot interleave.
final class LeaseBook {
  /// The view for one cache. [_delete] deletes a retired file of that cache
  /// once nothing leases it, and accounts for its bytes.
  LeaseBook(this._delete);

  static final Map<String, _Leased> _all = {};

  final Future<void> Function(File file, int size, [Future<void>? after])
      _delete;

  int _retiredBytes = 0;

  /// Bytes of this cache's leased files that are no longer entries.
  int get retiredBytes => _retiredBytes;

  /// Whether the name of [file] has a lease, in this cache or another.
  static bool isLeased(File file) =>
      (_all[p.basename(file.path)]?.count ?? 0) > 0;

  /// Whether [file] has stopped being an entry and its bytes are for the lease
  /// book to count, not the directory holding it.
  static bool isRetired(File file) {
    final leased = _all[p.basename(file.path)];
    if (leased == null || !leased.retired) return false;
    // Not a copy of the file the record is about.
    return !leased.file.existsSync() || _same(leased.file, file);
  }

  /// A new lease on [file], which holds an entry of this cache.
  CacheFileLease lease(File file, int sizeBytes) {
    final name = p.basename(file.path);
    final leased = _all[name] ??= _Leased(name, file, sizeBytes);
    leased.count += 1;
    // A retired file stays with whoever counts its bytes.
    if (!leased.retired) leased.owner = this;
    return _Lease(leased, file);
  }

  /// Notes that [file] is no longer an entry. Returns false if its name has no
  /// lease, and so it may be deleted.
  bool retire(File file) {
    if (!isLeased(file)) return false;
    final leased = _all[p.basename(file.path)]!;
    if (!leased.retired) {
      leased
        ..file = file
        ..owner = this
        ..retired = true;
      _retiredBytes += leased.sizeBytes;
    }
    return true;
  }

  /// Takes over the leased files of a directory just opened. [isEntry] says
  /// whether a name is an entry's data, [isHeld] whether it is kept because its
  /// metadata cannot be read, and [locate] gives the path of a data file.
  ///
  /// Held data may be an entry or not, so it stays as it was: a file already
  /// known to be discarded is still discarded.
  ///
  /// Completes once the discarded files left behind are deleted, apart from those
  /// whose release is still deleting them.
  Future<void> attach({
    required bool Function(String name) isEntry,
    required bool Function(String name) isHeld,
    required File Function(String name) locate,
  }) {
    final deletes = <Future<void>>[];
    for (final leased in _all.values.toList()) {
      // Its delete failed, and the file has gone since.
      if (leased.owner == null &&
          leased.count == 0 &&
          !leased.file.existsSync() &&
          // Still to be dealt with if the directory has only moved.
          !locate(leased.name).existsSync()) {
        _forget(leased);
        continue;
      }
      final file = locate(leased.name);
      // In another directory, or removed from outside and taking up nothing.
      if (leased.owner != null || !file.existsSync()) continue;
      // Still there under its old path, so this one is a copy, not counted.
      if (leased.file.existsSync() && !_same(leased.file, file)) continue;
      leased
        ..file = file
        ..owner = this;
      final discarded =
          !isEntry(leased.name) && (!isHeld(leased.name) || leased.retired);
      if (leased.count == 0) {
        // Could not be deleted while no cache was open.
        _forget(leased);
        // After any delete still running: two at once can fail on Windows.
        if (discarded) {
          final running = leased.deletion;
          final delete = _delete(file, leased.sizeBytes, running);
          if (running == null) deletes.add(delete);
        }
        continue;
      }
      leased.retired = discarded;
      if (leased.retired) _retiredBytes += leased.sizeBytes;
    }
    return Future.wait(deletes);
  }

  /// Called when the cache closes. Its leases stay.
  void detach() {
    for (final leased in _all.values) {
      if (identical(leased.owner, this)) leased.owner = null;
    }
    _retiredBytes = 0;
  }

  /// Whether two paths lead to one file.
  static bool _same(File a, File b) =>
      a.path == b.path || FileSystemEntity.identicalSync(a.path, b.path);

  static void _forget(_Leased leased) {
    if (identical(_all[leased.name], leased)) _all.remove(leased.name);
  }

  static Future<void> _release(_Leased leased) {
    if (leased.count == 0 || --leased.count > 0) return Future.value();
    final owner = leased.owner;
    if (!leased.retired) {
      _forget(leased);
      return Future.value();
    }
    if (owner == null) {
      return leased.deletion =
          _deleteUnowned(leased).whenComplete(() => leased.deletion = null);
    }
    _forget(leased);
    owner._retiredBytes -= leased.sizeBytes;
    return owner._delete(leased.file, leased.sizeBytes);
  }

  /// Awaited before a file is deleted with no cache open.
  @visibleForTesting
  static Future<void> Function()? onUnownedDelete;

  /// With no cache to account for the file. One that stays is remembered for
  /// the next open of its directory.
  static Future<void> _deleteUnowned(_Leased leased) async {
    try {
      await onUnownedDelete?.call();
      final type =
          await FileSystemEntity.type(leased.file.path, followLinks: false);
      if (type == FileSystemEntityType.file) await leased.file.delete();
    } on PathNotFoundException {
      // Already gone.
    } on FileSystemException {
      return;
    }
    // A copy may have leased the name while this was deleting.
    if (leased.count == 0) {
      _forget(leased);
    } else {
      leased.retired = false;
    }
  }
}

final class _Leased {
  _Leased(this.name, this.file, this.sizeBytes);

  final String name;
  File file;
  final int sizeBytes;
  int count = 0;
  bool retired = false;

  /// The delete started by a release with no cache open.
  Future<void>? deletion;

  /// The open cache whose directory holds the file, if any.
  LeaseBook? owner;
}

final class _Lease implements CacheFileLease {
  _Lease(this._record, this._file);

  final _Leased _record;
  final File _file;
  Future<void>? _released;

  @override
  File get file {
    if (isReleased) throw StateError('The lease has been released');
    return _file;
  }

  @override
  bool get isReleased => _released != null;

  @override
  Future<void> release() => _released ??= LeaseBook._release(_record);
}
