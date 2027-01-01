import 'dart:async';

import 'package:meta/meta.dart';

import 'cache_exception.dart';
import 'cancel_token.dart';
import 'internal/progress_feed.dart';
import 'media_cache.dart' show CachedMedia;

/// Where a [DownloadTask] stands.
enum DownloadState {
  /// Waiting: for the cache lookup, a free slot or the server's answer.
  pending,

  /// The content is arriving, or has arrived and is being stored.
  downloading,

  /// The content is here. It may have come from the cache.
  completed,

  /// Cancelled by the holder of this task.
  cancelled,

  /// No content, for any other reason.
  failed;

  /// Whether the state will not change again.
  bool get isFinished => index >= completed.index;
}

/// How much of a download has arrived.
@immutable
final class DownloadProgress {
  /// Creates a progress value of [receivedBytes] out of [totalBytes].
  const DownloadProgress(this.receivedBytes, this.totalBytes);

  /// Bytes received so far.
  final int receivedBytes;

  /// The size of the content, or null while the server has not said.
  final int? totalBytes;

  /// Whether [totalBytes] is known.
  bool get isDeterminate => totalBytes != null;

  /// From 0 to 1, or null while the size is unknown.
  double? get fraction {
    final total = totalBytes;
    return total == null || total == 0 ? null : receivedBytes / total;
  }

  /// From 0 to 100, or null while the size is unknown.
  double? get percent {
    final part = fraction;
    return part == null ? null : part * 100;
  }

  @override
  bool operator ==(Object other) =>
      other is DownloadProgress &&
      other.receivedBytes == receivedBytes &&
      other.totalBytes == totalBytes;

  @override
  int get hashCode => Object.hash(receivedBytes, totalBytes);

  @override
  String toString() =>
      'DownloadProgress($receivedBytes of ${totalBytes ?? 'unknown'})';
}

/// One caller's view of a download, from [MediaCache.download].
///
/// Tasks for one key share one download. Each has its own state and
/// cancellation.
abstract interface class DownloadTask {
  /// Where this task stands.
  DownloadState get state;

  /// The latest progress.
  DownloadProgress get progress;

  /// The current [progress] on listening, then each change, ending when the
  /// task finishes. It carries no errors: see [result] and [state].
  ///
  /// It may be listened to more than once. A download that goes on from kept
  /// bytes counts them; one that cannot starts from zero, a retry included.
  Stream<DownloadProgress> get progressUpdates;

  /// The content, as [MediaCache.getOrFetch] returns it, or its error.
  ///
  /// An error nobody listens for is ignored.
  Future<CachedMedia> get result;

  /// Gives up this task. [result] fails with [CacheCancelledException] and
  /// [state] is [DownloadState.cancelled] at once.
  ///
  /// It has no effect once the whole response has arrived: the content is then
  /// being stored, and the task goes on to complete. Nothing happens to a
  /// finished task either.
  ///
  /// Other callers of the same download are not affected. The request is
  /// aborted only when nobody is left waiting.
  void cancel();
}

/// The [DownloadTask] that the cache drives. It is not exported.
final class TaskController implements DownloadTask {
  /// Creates a pending task for [url].
  TaskController(this.url);

  /// What is being downloaded.
  final Uri url;

  /// Cancelled when this task is.
  final CancelToken token = CancelToken();

  /// A function that returns the content or throws. An error put on a future
  /// itself never reaches a listener in another error zone.
  final Completer<CachedMedia Function()> _result = Completer();
  final Set<MultiStreamController<DownloadProgress>> _listeners = {};
  DownloadState _state = DownloadState.pending;
  DownloadProgress _progress = const DownloadProgress(0, null);
  ProgressFeed? _feed;
  void Function()? _leaveFeed;
  void Function()? _leaveToken;

  @override
  DownloadState get state => _state;

  @override
  DownloadProgress get progress => _progress;

  @override
  Future<CachedMedia> get result =>
      _result.future.then((answer) => answer())..ignore();

  @override
  Stream<DownloadProgress> get progressUpdates => Stream.multi(
        (listener) {
          listener.add(_progress);
          if (_state.isFinished) {
            listener.close();
            return;
          }
          _listeners.add(listener);
          listener.onCancel = () {
            _listeners.remove(listener);
          };
        },
        isBroadcast: true,
      );

  /// Cancels this task when [other] is cancelled.
  void follow(CancelToken other) {
    final leave = other.listen(cancel);
    if (_state.isFinished) {
      leave();
    } else {
      _leaveToken = leave;
    }
  }

  /// Takes progress from the download this task waits for.
  void watch(ProgressFeed feed) {
    if (_state.isFinished) return;
    _feed = feed;
    _leaveFeed = feed.listen((progress) {
      _state = DownloadState.downloading;
      _update(progress);
    });
  }

  /// Ends the task with [media].
  void complete(CachedMedia media) {
    if (_state.isFinished) return;
    final length = media.bytes.length;
    _update(DownloadProgress(length, length));
    _finish(DownloadState.completed);
    _result.complete(() => media);
  }

  /// Ends the task with [error].
  void fail(Object error, StackTrace stack) {
    if (_state.isFinished) return;
    _finish(error is CacheCancelledException
        ? DownloadState.cancelled
        : DownloadState.failed);
    _result.complete(() => Error.throwWithStackTrace(error, stack));
  }

  @override
  void cancel() {
    if (_state.isFinished || (_feed?.bodyReceived ?? false)) return;
    // Decided here, whatever the download goes on to do.
    fail(CacheCancelledException(uri: url), StackTrace.current);
    token.cancel();
  }

  void _update(DownloadProgress progress) {
    if (progress == _progress) return;
    _progress = progress;
    for (final listener in _listeners.toList()) {
      listener.add(progress);
    }
  }

  void _finish(DownloadState state) {
    _state = state;
    _leaveFeed?.call();
    _leaveFeed = null;
    _leaveToken?.call();
    _leaveToken = null;
    final listeners = _listeners.toList();
    _listeners.clear();
    for (final listener in listeners) {
      listener.close();
    }
  }
}
