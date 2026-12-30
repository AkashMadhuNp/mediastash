import 'dart:async';

/// Serialises work per key, with an exclusive mode that waits for all keys.
///
/// Calls take their place in the queue at the moment they are made. It only
/// orders work within one isolate.
final class KeyLock {
  final Map<String, Future<void>> _tails = {};
  Future<void> _barrier = Future<void>.value();
  int _exclusivePending = 0;

  /// Runs [action] after earlier work on [key] and earlier exclusive work.
  Future<T> withKey<T>(String key, Future<T> Function() action) async {
    final previous = _tails[key] ?? _barrier;
    final done = Completer<void>();
    _tails[key] = done.future;
    try {
      await previous;
      return await action();
    } finally {
      done.complete();
      if (identical(_tails[key], done.future)) _tails.remove(key)?.ignore();
    }
  }

  /// Runs [action] alone: after all earlier work, and before any later work.
  Future<T> exclusive<T>(Future<T> Function() action) async {
    final previous = [_barrier, ..._tails.values];
    final done = Completer<void>();
    _barrier = done.future;
    _tails.clear();
    _exclusivePending++;
    try {
      await Future.wait(previous);
      return await action();
    } finally {
      _exclusivePending--;
      done.complete();
    }
  }

  /// Whether new work on [key] would have to wait.
  bool isBusy(String key) => _exclusivePending > 0 || _tails.containsKey(key);

  /// Keys with work running or waiting.
  int get busyKeys => _tails.length;
}
