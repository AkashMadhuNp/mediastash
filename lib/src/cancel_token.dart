import 'package:meta/meta.dart';

/// Lets a caller stop waiting for a download.
///
/// Cancelling is about a caller, not the download: others waiting for the same
/// content are not affected, and the request is aborted only when nobody is
/// left waiting. One token may cover several calls.
final class CancelToken {
  final Set<void Function()> _listeners = {};
  bool _cancelled = false;

  /// Whether [cancel] has been called.
  bool get isCancelled => _cancelled;

  /// Cancels every call using this token. Calling it again does nothing.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final listeners = _listeners.toList();
    _listeners.clear();
    for (final listener in listeners) {
      listener();
    }
  }

  /// Calls [listener] on [cancel], or at once if already cancelled. Returns a
  /// function that removes it again. [listener] must not throw.
  @internal
  void Function() listen(void Function() listener) {
    if (_cancelled) {
      listener();
      return () {};
    }
    // A new closure each time, so that one function can be registered twice.
    void entry() => listener();
    _listeners.add(entry);
    return () => _listeners.remove(entry);
  }
}
