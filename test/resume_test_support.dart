import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// One request to a [RangeServer], answered by writing to the socket.
final class Exchange {
  Exchange._(this._socket, this.path, this.headers);

  final Socket _socket;

  /// The path asked for, query included.
  final String path;

  /// The request headers, by lower case name.
  final Map<String, String> headers;

  /// The offset of a `Range: bytes=<offset>-` header, or null.
  int? get offset {
    final range = headers['range'];
    return range == null
        ? null
        : int.parse(range.substring('bytes='.length, range.length - 1));
  }

  /// Sends a status line and headers. Without a `content-length` or chunked
  /// framing the body ends when the connection does.
  void head(String status, Map<String, String> fields) {
    final out = StringBuffer('HTTP/1.1 $status\r\n');
    fields.forEach((name, value) => out.write('$name: $value\r\n'));
    out.write('connection: close\r\n\r\n');
    _socket.add(latin1.encode(out.toString()));
  }

  void body(List<int> bytes) => _socket.add(bytes);

  /// Sends [bytes] as one chunk of a chunked body.
  void chunk(List<int> bytes) {
    _socket.add(latin1.encode('${bytes.length.toRadixString(16)}\r\n'));
    _socket.add(bytes);
    _socket.add(latin1.encode('\r\n'));
  }

  /// Ends a chunked body.
  void lastChunk() => _socket.add(latin1.encode('0\r\n\r\n'));

  Future<void> close() async {
    await _socket.flush();
    await _socket.close();
  }
}

/// A server of one resource that understands ranges, unless told otherwise.
final class RangeServer {
  RangeServer._(this._server) {
    handle = serve;
  }

  final ServerSocket _server;

  /// What has been asked, in order.
  final List<Exchange> requests = [];

  /// The content.
  List<int> content = bytesOf(1);

  /// Sent as `etag`, unless null.
  String? etag = '"v1"';

  /// Sent as `last-modified`, unless null.
  String? lastModified;

  /// Sent as `date`, unless null.
  String? date;

  /// Answers a request. The default is [serve].
  late Future<void> Function(Exchange exchange) handle;

  static Future<RangeServer> start() async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final result = RangeServer._(server);
    final sockets = <Socket>[];
    server.listen((socket) {
      sockets.add(socket);
      socket.done.ignore();
      final received = <int>[];
      var answered = false;
      socket.listen((data) async {
        if (answered) return;
        received.addAll(data);
        final text = latin1.decode(received);
        if (!text.contains('\r\n\r\n')) return;
        answered = true;
        final lines = text.split('\r\n');
        final exchange = Exchange._(socket, lines.first.split(' ')[1], {
          for (final line in lines.skip(1))
            if (line.contains(':'))
              line.substring(0, line.indexOf(':')).toLowerCase():
                  line.substring(line.indexOf(':') + 1).trim(),
        });
        result.requests.add(exchange);
        try {
          await result.handle(exchange);
        } on IOException {
          // The client went away, as some tests intend.
        }
      }, onError: (Object _) {});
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

  /// The validator headers of the content.
  Map<String, String> get validators => {
        if (etag != null) 'etag': etag!,
        if (lastModified != null) 'last-modified': lastModified!,
        if (date != null) 'date': date!,
      };

  /// Headers of a whole answer.
  Map<String, String> get fullHeaders =>
      {'content-length': '${content.length}', ...validators};

  /// Headers of the answer from [offset] on.
  Map<String, String> rangeHeaders(int offset) => {
        'content-length': '${content.length - offset}',
        'content-range':
            'bytes $offset-${content.length - 1}/${content.length}',
        ...validators,
      };

  /// Answers as a server should: the range if `If-Range` still holds.
  Future<void> serve(Exchange exchange) async {
    final offset = exchange.offset;
    final ifRange = exchange.headers['if-range'];
    final holds = ifRange == null || ifRange == etag || ifRange == lastModified;
    if (offset == null || !holds) {
      exchange.head('200 OK', fullHeaders);
      exchange.body(content);
    } else if (offset >= content.length) {
      exchange.head('416 Range Not Satisfiable', {
        'content-range': 'bytes */${content.length}',
        'content-length': '0',
        ...validators,
      });
    } else {
      exchange.head('206 Partial Content', rangeHeaders(offset));
      exchange.body(content.sublist(offset));
    }
    await exchange.close();
  }

  /// Sends the first [count] bytes of the whole content, then hangs up.
  Future<void> Function(Exchange) cutAfter(int count) => (exchange) async {
        exchange.head('200 OK', fullHeaders);
        exchange.body(content.sublist(0, count));
        await exchange.close();
      };

  /// Answers as [serve] would, but stops after [count] bytes of the body and
  /// waits for [release].
  Future<void> Function(Exchange) holdAfter(int count,
          [Completer<void>? release]) =>
      (exchange) async {
        final offset = exchange.offset ?? 0;
        if (exchange.offset == null) {
          exchange.head('200 OK', fullHeaders);
        } else {
          exchange.head('206 Partial Content', rangeHeaders(offset));
        }
        exchange.body(content.sublist(offset, offset + count));
        if (release == null) return;
        await release.future;
        exchange.body(content.sublist(offset + count));
        await exchange.close();
      };
}

/// A thousand bytes that differ between versions at every position.
List<int> bytesOf(int version) =>
    List.generate(1000, (i) => (i * 7 + version * 101) % 251);
