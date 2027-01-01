import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'disk_test_support.dart';

/// Every timer made by code run inside [run], until it fires or is cancelled.
final class Timers {
  final Set<_Tracked> _live = {};

  /// How long each timer still pending was set for.
  List<Duration> get pending => [for (final timer in _live) timer.duration];

  T run<T>(T Function() body) => runZoned(
        body,
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final tracked = _Tracked(this, duration);
            tracked._inner = parent.createTimer(zone, duration, () {
              _live.remove(tracked);
              callback();
            });
            _live.add(tracked);
            return tracked;
          },
          createPeriodicTimer: (self, parent, zone, period, callback) {
            final tracked = _Tracked(this, period);
            tracked._inner = parent.createPeriodicTimer(zone, period, (_) {
              callback(tracked);
            });
            _live.add(tracked);
            return tracked;
          },
        ),
      );
}

final class _Tracked implements Timer {
  _Tracked(this._timers, this.duration);

  final Timers _timers;
  final Duration duration;
  late final Timer _inner;

  @override
  void cancel() {
    _timers._live.remove(this);
    _inner.cancel();
  }

  @override
  bool get isActive => _inner.isActive;

  @override
  int get tick => _inner.tick;
}

/// One request, answered by the test step by step.
final class Request {
  Request._(this._socket, this.path);

  final Socket _socket;

  /// The path asked for.
  final String path;

  /// Sends the headers of an answer [length] bytes long.
  void head(int length, {String status = '200 OK', String? etag = '"v1"'}) {
    _socket.add(latin1.encode('HTTP/1.1 $status\r\n'
        'content-length: $length\r\n'
        '${etag == null ? '' : 'etag: $etag\r\n'}'
        'connection: close\r\n\r\n'));
  }

  void send(List<int> bytes) => _socket.add(bytes);

  Future<void> end() async {
    try {
      await _socket.flush();
      await _socket.close();
    } on IOException {
      // The client went away first.
    }
  }

  /// A whole answer holding [bytes].
  Future<void> answer(List<int> bytes) {
    head(bytes.length);
    send(bytes);
    return end();
  }
}

/// A server that does nothing on its own, and knows which of its connections
/// the client still has open.
final class ManualServer {
  ManualServer._(this._server);

  final ServerSocket _server;

  /// Requests, in the order they arrived.
  final List<Request> requests = [];

  /// Once set, what any request after the first is answered with as it
  /// arrives.
  List<int>? _rest;

  /// Answers every request after the first with [bytes], now or when it comes.
  Future<void> answerRest(List<int> bytes) async {
    _rest = bytes;
    for (final request in requests.skip(1).toList()) {
      await request.answer(bytes);
    }
  }

  /// Leaves requests to the test again.
  void stopAnswering() => _rest = null;

  /// Connections the client has not closed.
  int open = 0;

  static Future<ManualServer> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final result = ManualServer._(server);
    final sockets = <Socket>[];
    server.listen((socket) {
      sockets.add(socket);
      socket.done.ignore();
      result.open++;
      var gone = false;
      void closed() {
        if (gone) return;
        gone = true;
        result.open--;
      }

      final received = <int>[];
      var read = false;
      socket.listen((data) {
        if (read) return;
        received.addAll(data);
        final text = latin1.decode(received);
        if (!text.contains('\r\n\r\n')) return;
        read = true;
        final request =
            Request._(socket, text.split('\r\n').first.split(' ')[1]);
        result.requests.add(request);
        final rest = result._rest;
        if (rest != null) unawaited(request.answer(rest));
      }, onDone: closed, onError: (Object _) => closed());
    });
    addTearDown(() async {
      for (final socket in sockets) {
        socket.destroy();
      }
      await server.close();
    });
    return result;
  }

  Uri url([String path = '/a']) =>
      Uri.parse('http://127.0.0.1:${_server.port}$path');

  /// The request number [index], once it has arrived.
  Future<Request> request([int index = 0]) async {
    final watch = Stopwatch()..start();
    while (requests.length <= index) {
      if (watch.elapsed > hangLimit) fail('request $index never arrived');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    return requests[index];
  }
}

/// Runs [body] so that [queried] completes once the type of a file ending in
/// [suffix] has been asked for and answered.
T watchingFile<T>(String suffix, Completer<void> queried, T Function() body) {
  final outside = Zone.current;
  return IOOverrides.runZoned(body, fseGetType: (path, followLinks) async {
    final type = await outside
        .run(() => FileSystemEntity.type(path, followLinks: followLinks));
    if (path.endsWith(suffix) && !queried.isCompleted) queried.complete();
    return type;
  });
}
