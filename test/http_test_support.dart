import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'disk_test_support.dart';

/// Fails instead of waiting for ever.
extension Soon<T> on Future<T> {
  Future<T> get soon => timeout(hangLimit);
}

/// Waits until [condition] holds.
Future<void> eventually(bool Function() condition) async {
  final watch = Stopwatch()..start();
  while (!condition()) {
    if (watch.elapsed > hangLimit) fail('never happened');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// A local HTTP server that answers with [handle].
final class TestServer {
  TestServer._(this._server);

  final HttpServer _server;

  /// What has been asked for, in order.
  final List<({String path, HttpHeaders headers})> requests = [];

  /// Answers a request. The default sends the bytes 1, 2, 3.
  Future<void> Function(HttpRequest request) handle =
      (request) => reply(request, [1, 2, 3]);

  static Future<TestServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final result = TestServer._(server);
    server.listen((request) async {
      result.requests.add((path: request.uri.path, headers: request.headers));
      try {
        await result.handle(request);
      } on IOException {
        // The client went away, as some tests intend.
      } on StateError {
        // The response was already closed.
      }
    });
    addTearDown(() => server.close(force: true));
    return result;
  }

  /// Connections currently open to this server.
  int get connections => _server.connectionsInfo().total;

  Uri url([String path = '/a']) =>
      Uri.parse('http://127.0.0.1:${_server.port}$path');
}

/// Sends [body] with a status, with its length announced unless [chunked].
Future<void> reply(
  HttpRequest request,
  List<int> body, {
  int status = 200,
  bool chunked = false,
  Map<String, String> headers = const {},
}) {
  final response = request.response..statusCode = status;
  headers.forEach(response.headers.set);
  if (!chunked && status != 204) response.contentLength = body.length;
  response.add(body);
  return response.close();
}

/// A server below the HTTP layer, to send what a real one should not and to
/// see the client hang up.
final class RawServer {
  RawServer._(this._server);

  final ServerSocket _server;

  /// Connections that received a request.
  int received = 0;

  /// Connections the client has closed.
  int closed = 0;

  /// Sends [response] to each request, then closes the connection if
  /// [hangUp].
  static Future<RawServer> start(String response, {bool hangUp = false}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final result = RawServer._(server);
    final sockets = <Socket>[];
    server.listen((socket) {
      sockets.add(socket);
      var answered = false;
      var gone = false;
      void left() {
        if (!gone) result.closed++;
        gone = true;
        socket.destroy();
      }

      socket.listen((_) async {
        if (answered) return;
        answered = true;
        result.received++;
        socket.add(latin1.encode(response));
        if (hangUp) {
          await socket.flush();
          await socket.close();
        }
      }, onDone: left, onError: (Object _) => left());
      socket.done.ignore();
    });
    addTearDown(() async {
      for (final socket in sockets) {
        socket.destroy();
      }
      await server.close();
    });
    return result;
  }

  Uri get url => Uri.parse('http://127.0.0.1:${_server.port}/raw');
}

/// An address that refuses connections.
Future<Uri> deadUrl() async {
  final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final port = socket.port;
  await socket.close();
  return Uri.parse('http://127.0.0.1:$port/a');
}
