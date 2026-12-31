import 'package:meta/meta.dart';

import '../download_task.dart';

/// The progress of one download, shared by everyone waiting for it.
final class ProgressFeed {
  /// The least advance that is passed on while the size is unknown.
  static const unknownStep = 64 * 1024;

  final Set<void Function(DownloadProgress)> _listeners = {};
  DownloadProgress? _latest;
  bool _bodyReceived = false;

  /// Whether the whole body has arrived, so that it is now being stored.
  bool get bodyReceived => _bodyReceived;

  /// Notes that the whole body has arrived.
  void markBodyReceived() => _bodyReceived = true;

  /// How many are listening.
  @visibleForTesting
  int get listeners => _listeners.length;

  /// Passes on [received] of [total], unless too little has changed.
  ///
  /// The first value, the last one of a known size, a new size and a restart
  /// are always passed on. Otherwise it takes 1% of the size, or
  /// [unknownStep].
  void report(int received, int? total) {
    final last = _latest;
    final next = DownloadProgress(received, total);
    if (next == last) return;
    if (last != null &&
        total == last.totalBytes &&
        received != total &&
        received >= last.receivedBytes) {
      final step = total == null ? unknownStep : (total + 99) ~/ 100;
      if (received - last.receivedBytes < step) return;
    }
    _latest = next;
    for (final listener in _listeners.toList()) {
      listener(next);
    }
  }

  /// Calls [listener] with the latest value, if any, and each one after.
  /// Returns a function that stops it. [listener] must not throw.
  void Function() listen(void Function(DownloadProgress) listener) {
    _listeners.add(listener);
    final latest = _latest;
    if (latest != null) listener(latest);
    return () => _listeners.remove(listener);
  }
}
