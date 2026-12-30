import 'dart:io';

import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/network/downloader.dart';
import 'package:test/test.dart';

import 'http_test_support.dart';

void main() {
  late TestServer server;
  setUp(() async => server = await TestServer.start());

  Downloader downloader({
    int limit = 100,
    int retries = 0,
    int slots = 4,
    Duration response = const Duration(seconds: 5),
    Duration idle = const Duration(seconds: 5),
    Duration retryDelay = const Duration(milliseconds: 1),
  }) {
    final result = Downloader(
      CacheConfig(
        maxDownloadBytes: limit,
        maxRetries: retries,
        maxConcurrentDownloads: slots,
        responseTimeout: response,
        idleTimeout: idle,
      ),
      retryDelay: retryDelay,
    );
    addTearDown(result.close);
    return result;
  }

  Matcher network(String message) =>
      isA<CacheNetworkException>().having((e) => e.message, 'message', message);

  Matcher status(int code) =>
      isA<CacheHttpException>().having((e) => e.statusCode, 'status', code);

  const short = Duration(milliseconds: 200);

  /// A response with headers and one byte, then silence.
  const stalled = 'HTTP/1.1 200 OK\r\ncontent-length: 10\r\n\r\nx';

  group('a response', () {
    test('returns the body and sends the headers', () async {
      final bytes = await downloader()
          .fetch(server.url(), headers: {'x-key': 'value'}).soon;
      expect(bytes, [1, 2, 3]);
      expect(server.requests.single.headers.value('x-key'), 'value');
    });

    test('of unknown length is read to its end', () async {
      server.handle = (request) async {
        final response = request.response..bufferOutput = false;
        for (var i = 0; i < 5; i++) {
          response.add([i]);
          await response.flush();
        }
        await response.close();
      };
      expect(await downloader().fetch(server.url()).soon, [0, 1, 2, 3, 4]);
    });

    test('asks for no compression, whatever the caller asks', () async {
      await downloader()
          .fetch(server.url(), headers: {'Accept-Encoding': 'gzip, br'}).soon;
      expect(server.requests.single.headers['accept-encoding'], ['identity']);
    });

    for (final encoding in ['identity', '']) {
      test('with the content encoding "$encoding" is accepted', () async {
        final raw = await RawServer.start(
            'HTTP/1.1 200 OK\r\ncontent-encoding: $encoding\r\n'
            'content-length: 1\r\n\r\nx');
        expect(await downloader().fetch(raw.url).soon, [120]);
      });
    }

    // dart:io takes a truncated gzip stream for a complete one.
    final zipped = gzip.encode(List.generate(2000, (i) => i % 251));
    for (final (name, encoding, body) in [
      ('gzip', 'gzip', zipped),
      ('truncated gzip', 'gzip', zipped.sublist(0, zipped.length ~/ 2)),
      ('br', 'br', [1, 2, 3]),
    ]) {
      test('encoded as $name is refused', () async {
        server.handle = (request) =>
            reply(request, body, headers: {'content-encoding': encoding});
        await expectLater(
            downloader(limit: 10000, retries: 2).fetch(server.url()).soon,
            throwsA(network('The response is compressed')));
        expect(server.requests, hasLength(1));
      });
    }

    test('of exactly the limit is accepted', () async {
      server.handle = (request) => reply(request, List.filled(100, 1));
      expect(await downloader().fetch(server.url()).soon, hasLength(100));
    });

    test('announced as too large is refused without reading it', () async {
      final raw = await RawServer.start(
          'HTTP/1.1 200 OK\r\ncontent-length: 101\r\n\r\n');
      await expectLater(downloader(retries: 2).fetch(raw.url).soon,
          throwsA(isA<CacheTooLargeException>()));
      await eventually(() => raw.closed == 1);
      expect(raw.received, 1);
    });

    test('that grows past the limit in pieces is cut off', () async {
      final piece = '3c\r\n${'x' * 60}\r\n';
      final raw = await RawServer.start(
          'HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n'
          '$piece${piece}0\r\n\r\n');
      await expectLater(downloader().fetch(raw.url).soon,
          throwsA(isA<CacheTooLargeException>()));
    });

    test('that grows past the limit is cut off', () async {
      final raw = await RawServer.start(
          'HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n'
          '65\r\n${'x' * 101}\r\n');
      await expectLater(downloader().fetch(raw.url).soon,
          throwsA(isA<CacheTooLargeException>()));
      await eventually(() => raw.closed == 1);
    });

    test('that is empty is an error and is not retried', () async {
      server.handle = (request) => reply(request, []);
      await expectLater(downloader(retries: 2).fetch(server.url()).soon,
          throwsA(network('The server sent an empty response')));
      expect(server.requests, hasLength(1));
    });

    for (final (name, response) in [
      ('its announced length', 'content-length: 10\r\n\r\nabc'),
      ('its last chunk', 'transfer-encoding: chunked\r\n\r\n3\r\nabc\r\n'),
    ]) {
      test('cut off before $name is an error and is retried', () async {
        final raw =
            await RawServer.start('HTTP/1.1 200 OK\r\n$response', hangUp: true);
        await expectLater(downloader(retries: 1).fetch(raw.url).soon,
            throwsA(isA<CacheNetworkException>()));
        expect(raw.received, 2);
      });
    }
  });

  group('a status', () {
    for (final code in [204, 206, 304, 400, 401, 404, 429, 501]) {
      test('$code is an error and is not retried', () async {
        server.handle = (request) => reply(request, [], status: code);
        await expectLater(downloader(retries: 2).fetch(server.url()).soon,
            throwsA(status(code)));
        expect(server.requests, hasLength(1));
      });
    }

    for (final code in [408, 500, 502, 503, 504]) {
      test('$code is retried the configured number of times', () async {
        server.handle = (request) => reply(request, [9], status: code);
        await expectLater(downloader(retries: 2).fetch(server.url()).soon,
            throwsA(status(code)));
        expect(server.requests, hasLength(3));
      });
    }

    test('that recovers on a retry succeeds', () async {
      server.handle = (request) =>
          reply(request, [1], status: server.requests.length == 1 ? 503 : 200);
      expect(await downloader(retries: 1).fetch(server.url()).soon, [1]);
    });
  });

  group('a failure to reach the server', () {
    test('is a network error', () async {
      final url = await deadUrl();
      await expectLater(downloader(retries: 1).fetch(url).soon,
          throwsA(network('The request failed')));
    });

    test('of TLS is a network error and is not retried', () async {
      final raw = await RawServer.start('not TLS\r\n', hangUp: true);
      await expectLater(
          downloader(retries: 2).fetch(raw.url.replace(scheme: 'https')).soon,
          throwsA(network('The secure connection failed')));
      expect(raw.received, 1);
    });
  });

  group('a timeout', () {
    test('without response headers is reported, retried and cleaned up',
        () async {
      final raw = await RawServer.start('');
      await expectLater(
          downloader(retries: 1, response: short).fetch(raw.url).soon,
          throwsA(isA<CacheTimeoutException>()
              .having((e) => e.timeout, 'timeout', short)));
      expect(raw.received, 2);
      await eventually(() => raw.closed == 2);
    });

    test('in a stalled body is reported and cleaned up', () async {
      final raw = await RawServer.start(stalled);
      await expectLater(downloader(idle: short).fetch(raw.url).soon,
          throwsA(isA<CacheTimeoutException>()));
      await eventually(() => raw.closed == 1);
    });

    test('does not limit a slow body that keeps arriving', () async {
      server.handle = (request) async {
        final response = request.response..bufferOutput = false;
        for (var i = 0; i < 8; i++) {
          response.add([i]);
          await response.flush();
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        await response.close();
      };
      final bytes = await downloader(idle: const Duration(milliseconds: 500))
          .fetch(server.url())
          .soon;
      expect(bytes, hasLength(8));
    });
  });

  group('a redirect', () {
    Future<void> redirect(HttpRequest request, int code, String? location) =>
        reply(request, [],
            status: code,
            headers: {if (location != null) 'location': location});

    for (final code in [301, 302, 303, 307, 308]) {
      test('$code is followed', () async {
        server.handle = (request) => request.uri.path == '/a'
            ? redirect(request, code, 'b')
            : reply(request, [5]);
        expect(await downloader().fetch(server.url()).soon, [5]);
        expect([for (final r in server.requests) r.path], ['/a', '/b']);
      });
    }

    test('keeps headers on the same origin only', () async {
      final other = await TestServer.start();
      server.handle = (request) => request.uri.path == '/a'
          ? redirect(request, 302, '/b')
          : redirect(request, 302, '${other.url('/c')}');
      await downloader().fetch(server.url(), headers: {
        'authorization': 'secret',
        'x-api-key': 'secret',
      }).soon;
      expect(server.requests[1].headers.value('x-api-key'), 'secret');
      expect(other.requests.single.headers.value('x-api-key'), isNull);
      expect(other.requests.single.headers.value('authorization'), isNull);
    });

    test('five times is followed, six times is not', () async {
      var hops = 5;
      server.handle = (request) => server.requests.length <= hops
          ? redirect(request, 302, '/next')
          : reply(request, [1]);
      expect(await downloader().fetch(server.url()).soon, [1]);
      server.requests.clear();
      hops = 6;
      await expectLater(downloader(retries: 2).fetch(server.url()).soon,
          throwsA(network('Too many redirects')));
      expect(server.requests, hasLength(6));
    });

    test('to something other than HTTP is refused', () async {
      server.handle = (request) => redirect(request, 302, 'file:///etc/passwd');
      await expectLater(downloader().fetch(server.url()).soon,
          throwsA(network('The redirect is not to an HTTP URL')));
    });

    test('that is malformed is refused', () async {
      server.handle = (request) => redirect(request, 302, 'http://[bad');
      await expectLater(downloader().fetch(server.url()).soon,
          throwsA(network('The redirect is not a valid URL')));
    });

    for (final code in [302, 404]) {
      test('$code with two locations is a typed error', () async {
        final raw = await RawServer.start(
            'HTTP/1.1 $code X\r\nlocation: /b\r\nlocation: /c\r\n'
            'content-length: 5\r\n\r\n');
        await expectLater(
            downloader(retries: 2).fetch(raw.url).soon,
            throwsA(code == 302
                ? network('The redirect is not a valid URL')
                : status(404)));
        await eventually(() => raw.closed == 1);
        expect(raw.received, 1);
      });
    }

    test('to a port that does not exist is refused', () async {
      server.handle =
          (request) => redirect(request, 302, 'http://127.0.0.1:99999999/x');
      await expectLater(downloader().fetch(server.url()).soon,
          throwsA(network('The redirect is not to an HTTP URL')));
    });

    test('never leaves HTTPS', () {
      final from = Uri.parse('https://host/a');
      expect(() => Downloader.resolveRedirect(from, 'http://host/a', from),
          throwsA(network('The redirect leaves HTTPS')));
      expect(Downloader.resolveRedirect(from, '/b', from),
          Uri.parse('https://host/b'));
      expect(
          Downloader.resolveRedirect(
              Uri.parse('http://host/a'), 'https://host/a', from),
          from);
    });

    test('without a location is a status error', () async {
      server.handle = (request) => redirect(request, 302, null);
      await expectLater(
          downloader().fetch(server.url()).soon, throwsA(status(302)));
    });
  });

  group('arguments', () {
    for (final url in [
      'file:///a',
      'ftp://host/a',
      '/a',
      'http:///a',
      'http://host:99999999/a',
    ]) {
      test('refuses the URL $url', () async {
        await expectLater(
            downloader().fetch(Uri.parse(url)).soon, throwsArgumentError);
      });
    }

    for (final name in ['Content-Length', 'transfer-encoding']) {
      test('refuses to set $name', () async {
        await expectLater(
            downloader(retries: 2)
                .fetch(server.url(), headers: {name: '5'}).soon,
            throwsArgumentError);
        expect(server.requests, isEmpty);
      });
    }

    test('refuses a header value without repeating it', () async {
      await expectLater(
          downloader(retries: 2)
              .fetch(server.url(), headers: {'x': 'secret\n'}).soon,
          throwsA(isArgumentError.having(
              (e) => '$e', 'text', isNot(contains('secret')))));
      expect(server.requests, isEmpty);
    });

    test('errors leave query strings out of their text', () async {
      server.handle = (request) => reply(request, [], status: 403);
      await expectLater(downloader().fetch(server.url('/a?token=secret')).soon,
          throwsA(predicate((e) => !'$e'.contains('secret'))));
    });
  });

  group('aborting', () {
    final cancelled = throwsA(isA<CacheCancelledException>());

    test('before the start sends nothing', () async {
      final abort = CancelToken()..cancel();
      await expectLater(
          downloader().fetch(server.url(), abort: abort).soon, cancelled);
      expect(server.requests, isEmpty);
    });

    for (final (name, response) in [
      ('headers', ''),
      ('the body', stalled),
    ]) {
      test('while waiting for $name closes the connection', () async {
        final raw = await RawServer.start(response);
        final abort = CancelToken();
        final downloads = downloader();
        final expectation =
            expectLater(downloads.fetch(raw.url, abort: abort).soon, cancelled);
        await eventually(() => raw.received == 1);
        // Lets the client read what was sent.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        abort.cancel();
        await expectation;
        await eventually(() => raw.closed == 1);
        expect(downloads.running, 0);
      });
    }

    test('during a retry wait ends at once', () async {
      server.handle = (request) => reply(request, [9], status: 503);
      final abort = CancelToken();
      final downloads =
          downloader(retries: 1, retryDelay: const Duration(minutes: 1));
      final expectation = expectLater(
          downloads.fetch(server.url(), abort: abort).soon, cancelled);
      await eventually(() => server.requests.length == 1);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      abort.cancel();
      await expectation;
      expect(downloads.running, 0);
    });
  });

  group('the concurrency limit', () {
    test('holds back the rest and runs them in turn', () async {
      final raw = await RawServer.start(stalled);
      final downloads = downloader(slots: 2);
      final aborts = List.generate(4, (_) => CancelToken());
      final results = [
        for (final abort in aborts)
          expectLater(downloads.fetch(raw.url, abort: abort).soon,
              throwsA(isA<CacheCancelledException>()))
      ];
      await eventually(() => raw.received == 2);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(raw.received, 2);
      expect((downloads.running, downloads.queued), (2, 2));

      // A queued download that gives up never reaches the server.
      aborts[2].cancel();
      await results[2];
      expect((downloads.running, downloads.queued), (2, 1));

      aborts[0].cancel();
      await eventually(() => raw.received == 3);
      expect((downloads.running, downloads.queued), (2, 0));
      aborts[1].cancel();
      aborts[3].cancel();
      await Future.wait(results);
      expect((downloads.running, downloads.queued), (0, 0));
    });

    test('is not held while waiting to retry', () async {
      server.handle = (request) =>
          reply(request, [9], status: request.uri.path == '/bad' ? 503 : 200);
      final downloads = downloader(
          slots: 1, retries: 1, retryDelay: const Duration(minutes: 1));
      final abort = CancelToken();
      final waiting = expectLater(
          downloads.fetch(server.url('/bad'), abort: abort).soon,
          throwsA(isA<CacheCancelledException>()));
      await eventually(() => server.requests.length == 1);
      expect(await downloads.fetch(server.url()).soon, [9]);
      abort.cancel();
      await waiting;
    });

    test('is released by failures', () async {
      final downloads = downloader(slots: 1);
      server.handle = (request) => reply(request, [], status: 404);
      for (var i = 0; i < 3; i++) {
        await expectLater(
            downloads.fetch(server.url()).soon, throwsA(status(404)));
      }
      expect(downloads.running, 0);
    });
  });
}
