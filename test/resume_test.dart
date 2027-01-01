import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mediastash/mediastash.dart';
import 'package:mediastash/src/disk/disk_layout.dart';
import 'package:mediastash/src/disk/partial_store.dart';
import 'package:mediastash/src/media_cache.dart'
    show openForTest, tieredForTest;
import 'package:mediastash/src/network/resume.dart';
import 'package:test/test.dart';

import 'disk_test_support.dart';
import 'http_test_support.dart';
import 'resume_test_support.dart';

void main() {
  late RangeServer server;
  late Directory directory;
  late DiskLayout layout;
  late DateTime now;

  setUp(() async {
    server = await RangeServer.start();
    directory = await sandbox();
    layout = DiskLayout(directory);
    now = DateTime.now();
  });

  Future<MediaCache> open({
    int disk = 100000,
    int limit = 4000,
    int retries = 0,
    int resumeFrom = 1,
    Duration timeout = hangLimit,
  }) async {
    final cache = await openForTest(
      directory: directory,
      config: CacheConfig(
        maxDiskBytes: disk,
        maxDownloadBytes: limit,
        maxRetries: retries,
        responseTimeout: timeout,
        idleTimeout: timeout,
      ),
      retryDelay: const Duration(milliseconds: 1),
      clock: () => now,
      resumeFrom: resumeFrom,
    ).soon;
    addTearDown(() => cache.close().soon);
    return cache;
  }

  PartialStore partials(MediaCache cache) => tieredForTest(cache).disk.partials;

  File part(String key) =>
      File('${layout.partial.path}/${DiskLayout.hashOf(key)}.part');
  File meta(String key) =>
      File('${layout.partial.path}/${DiskLayout.hashOf(key)}.meta');

  List<String> partialFiles() => layout.partial.existsSync()
      ? [for (final entity in layout.partial.listSync()) entity.path]
      : [];

  /// Puts the files of an unfinished download in place, as a crash leaves them.
  Future<void> plant(
    String key,
    List<int> bytes, {
    Uri? url,
    String? etag = '"v1"',
    String? modified,
    int? total = 1000,
  }) async {
    final from = url ?? server.url();
    await layout.partial.create(recursive: true);
    await meta(key).writeAsString(jsonEncode({
      'v': 1,
      'source': sha256
          .convert(utf8
              .encode('${from.scheme}://${from.host}:${from.port}${from.path}'))
          .toString(),
      'etag': etag,
      'modified': modified,
      'total': total,
    }));
    await part(key).writeAsBytes(bytes);
  }

  /// Downloads until the server hangs up after [count] bytes.
  Future<void> interrupt(MediaCache cache, {int count = 400}) async {
    server.handle = server.cutAfter(count);
    await expectLater(cache.getOrFetch(server.url()).soon,
        throwsA(isA<CacheNetworkException>()));
    server.handle = server.serve;
  }

  /// Fetches and expects [server]'s content, stored.
  Future<void> expectContent(MediaCache cache, {Uri? url, String? key}) async {
    final media = await cache.getOrFetch(url ?? server.url(), key: key).soon;
    expect(media.bytes, server.content);
    expect(media.isCached, isTrue);
  }

  group('resuming', () {
    test('a whole download keeps nothing', () async {
      final cache = await open();
      await expectContent(cache);
      expect(server.requests.single.headers, isNot(contains('range')));
      await cache.close().soon;
      expect(partialFiles(), isEmpty);
    });

    test('asks only for the rest, and joins it', () async {
      final cache = await open();
      await interrupt(cache);

      final task = cache.download(server.url());
      final seen = <int>[];
      final done = task.progressUpdates
          .listen((progress) => seen.add(progress.receivedBytes))
          .asFuture<void>();
      final media = await task.result.soon;
      await done.soon;

      expect(media.bytes, server.content);
      expect(media.isCached, isTrue);
      expect(server.requests.last.headers['range'], 'bytes=400-');
      expect(server.requests.last.headers['if-range'], '"v1"');
      // Before the answer nothing is known; then it starts from what was kept.
      expect(seen.where((received) => received != 0).first, 400);
      expect(task.progress, const DownloadProgress(1000, 1000));
      await cache.close().soon;
      expect(partialFiles(), isEmpty);
    });

    test('keeps what arrived on disk, apart from the entries', () async {
      final cache = await open();
      await interrupt(cache);

      expect(await cache.getBytes(server.url().toString()).soon, isNull);
      expect(await cache.acquireFile(server.url().toString()).soon, isNull);
      expect(cache.stats.diskEntries, 0);
      expect(cache.stats.diskBytes, 0);
      await cache.close().soon;
      expect(part(server.url().toString()).readAsBytesSync(),
          server.content.sublist(0, 400));
      expect(meta(server.url().toString()).readAsStringSync(),
          isNot(contains('127.0.0.1')));
    });

    test('a retry goes on from where the last try stopped', () async {
      final cache = await open(retries: 1);
      server.handle = (exchange) => exchange.offset == null
          ? server.cutAfter(400)(exchange)
          : server.serve(exchange);

      await expectContent(cache);

      expect([for (final r in server.requests) r.offset], [null, 400]);
    });

    test('several interruptions add up', () async {
      final cache = await open(retries: 2);
      server.handle = (exchange) async {
        final offset = exchange.offset;
        if (offset == null) return server.cutAfter(300)(exchange);
        if (offset == 300) {
          exchange.head('206 Partial Content', server.rangeHeaders(300));
          exchange.body(server.content.sublist(300, 700));
          return exchange.close();
        }
        return server.serve(exchange);
      };

      await expectContent(cache);

      expect([for (final r in server.requests) r.offset], [null, 300, 700]);
    });

    test('a retry waits for the disk before saying where it is', () async {
      final cache = await open(retries: 1);
      // Far slower than the retry wait.
      partials(cache).onAppend =
          () => Future<void>.delayed(const Duration(milliseconds: 200));
      server.handle = (exchange) => exchange.offset == null
          ? server.cutAfter(400)(exchange)
          : server.serve(exchange);

      await expectContent(cache);

      expect([for (final r in server.requests) r.offset], [null, 400]);
    });

    test('works by Last-Modified when the date is a strong one', () async {
      server
        ..etag = null
        ..lastModified = 'Thu, 01 Jan 2026 10:00:00 GMT'
        ..date = 'Thu, 01 Jan 2026 11:00:00 GMT';
      final cache = await open();
      await interrupt(cache);

      await expectContent(cache);

      expect(server.requests.last.offset, 400);
      expect(server.requests.last.headers['if-range'], server.lastModified);
    });

    test('works without a known size', () async {
      final cache = await open();
      server.handle = (exchange) async {
        exchange.head(
            '200 OK', {'transfer-encoding': 'chunked', ...server.validators});
        exchange.chunk(server.content.sublist(0, 400));
        await exchange.close();
      };
      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));
      server.handle = server.serve;

      await expectContent(cache);

      expect(server.requests.last.offset, 400);
    });

    test('keeps a chunked rest that ends early and goes on again', () async {
      final cache = await open();
      await interrupt(cache);
      server.handle = (exchange) async {
        exchange.head('206 Partial Content', {
          'transfer-encoding': 'chunked',
          'content-range': 'bytes 400-999/1000',
          ...server.validators,
        });
        exchange.chunk(server.content.sublist(400, 600));
        exchange.lastChunk();
        await exchange.close();
      };
      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));
      server.handle = server.serve;

      await expectContent(cache);

      expect(server.requests.last.offset, 600);
    });

    test('with everything kept, a 416 gives the content', () async {
      final cache = await open();
      await plant(server.url().toString(), server.content);
      await cache.close().soon;

      final reopened = await open();
      await expectContent(reopened);

      expect(server.requests.single.offset, 1000);
      await reopened.close().soon;
      expect(partialFiles(), isEmpty);
    });

    test('a signed URL with a new query resumes under its key', () async {
      final cache = await open();
      server.handle = server.cutAfter(400);
      await expectLater(
          cache.getOrFetch(server.url('/a?sig=one'), key: 'k').soon,
          throwsA(isA<CacheNetworkException>()));
      server.handle = server.serve;

      await expectContent(cache, url: server.url('/a?sig=two'), key: 'k');

      expect(server.requests.last.offset, 400);
      await cache.close().soon;
    });

    test('another path under the same key starts over', () async {
      final cache = await open();
      server.handle = server.cutAfter(400);
      await expectLater(cache.getOrFetch(server.url('/a'), key: 'k').soon,
          throwsA(isA<CacheNetworkException>()));
      server.handle = server.serve;

      await expectContent(cache, url: server.url('/b'), key: 'k');

      expect(server.requests.last.offset, isNull);
    });
  });

  group('a server that does not go on', () {
    test('ignores the range: the whole content is taken', () async {
      final cache = await open();
      await interrupt(cache);
      server.handle = (exchange) async {
        exchange.head('200 OK', server.fullHeaders);
        exchange.body(server.content);
        await exchange.close();
      };

      await expectContent(cache);

      expect(server.requests, hasLength(2));
    });

    for (final (name, etag) in [('changed', '"v2"'), ('dropped', null)]) {
      test('honours If-Range after the content $name', () async {
        final cache = await open();
        await interrupt(cache);
        server
          ..content = bytesOf(2)
          ..etag = etag;

        await expectContent(cache);
      });
    }

    final wrong = <String, Map<String, String> Function()>{
      'another start': () => {'content-range': 'bytes 399-999/1000'},
      'another end': () => {'content-range': 'bytes 400-998/1000'},
      'another size': () => {'content-range': 'bytes 400-1099/1100'},
      'no size': () => {'content-range': 'bytes 400-999/*'},
      'nonsense': () => {'content-range': 'bytes later on'},
      'no range header': () => {'content-range': ''},
      'another length': () => {'content-length': '599'},
      'another tag': () => {'etag': '"v2"'},
      'a weak tag': () => {'etag': 'W/"v1"'},
    };
    wrong.forEach((name, change) {
      test('sends a range with $name: it is not appended', () async {
        final cache = await open();
        await interrupt(cache);
        server.handle = (exchange) async {
          if (exchange.offset == null) return server.serve(exchange);
          final headers = {...server.rangeHeaders(400), ...change()}
            ..removeWhere((_, value) => value.isEmpty);
          exchange.head('206 Partial Content', headers);
          exchange.body(bytesOf(2).sublist(400, 999));
          await exchange.close();
        };

        await expectContent(cache);

        expect([for (final r in server.requests) r.offset], [null, 400, null]);
      });
    });

    test('sends new content as a range: nothing is mixed', () async {
      final cache = await open();
      await interrupt(cache);
      server
        ..content = bytesOf(2)
        ..etag = '"v2"'
        // Does not look at If-Range.
        ..handle = (exchange) async {
          final offset = exchange.offset;
          if (offset == null) return server.serve(exchange);
          exchange.head('206 Partial Content', server.rangeHeaders(offset));
          exchange.body(server.content.sublist(offset));
          await exchange.close();
        };

      await expectContent(cache);
    });

    test('sends another Last-Modified with a range', () async {
      server
        ..etag = null
        ..lastModified = 'Thu, 01 Jan 2026 10:00:00 GMT'
        ..date = 'Thu, 01 Jan 2026 11:00:00 GMT';
      final cache = await open();
      await interrupt(cache);
      server
        ..content = bytesOf(2)
        ..lastModified = 'Thu, 01 Jan 2026 10:30:00 GMT'
        ..handle = (exchange) async {
          final offset = exchange.offset;
          if (offset == null) return server.serve(exchange);
          exchange.head('206 Partial Content', server.rangeHeaders(offset));
          exchange.body(server.content.sublist(offset));
          await exchange.close();
        };

      await expectContent(cache);
    });

    test('sends more than its range promised', () async {
      final cache = await open();
      await interrupt(cache);
      server.handle = (exchange) async {
        exchange.head('206 Partial Content', {
          'transfer-encoding': 'chunked',
          'content-range': 'bytes 400-999/1000',
          ...server.validators,
        });
        exchange.chunk(List.filled(700, 0));
        exchange.lastChunk();
        await exchange.close();
      };

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));
      expect(partialFiles(), isEmpty);
      server.handle = server.serve;
      await expectContent(cache);
      expect(server.requests.last.offset, isNull);
    });

    test('sends a range of another size that adds up', () async {
      final cache = await open();
      await interrupt(cache);
      server.handle = (exchange) async {
        if (exchange.offset == null) return server.serve(exchange);
        exchange.head('206 Partial Content', {
          ...server.rangeHeaders(400),
          'content-range': 'bytes 400-1099/1100',
          'content-length': '700',
        });
        exchange.body(List.filled(700, 0));
        await exchange.close();
      };

      await expectContent(cache);
    });

    for (final size in [1000, 900]) {
      test('answers 416 of size $size with more than is kept', () async {
        final cache = await open();
        await interrupt(cache);
        server.handle = (exchange) async {
          if (exchange.offset == null) return server.serve(exchange);
          exchange.head('416 Range Not Satisfiable', {
            'content-range': 'bytes */$size',
            'content-length': '0',
            ...server.validators,
          });
          await exchange.close();
        };

        await expectContent(cache);
      });
    }

    for (final status in ['416 Range Not Satisfiable', '412 Precondition']) {
      test('answers $status: it starts over', () async {
        final cache = await open();
        await interrupt(cache);
        server.handle = (exchange) async {
          if (exchange.offset == null) return server.serve(exchange);
          exchange.head(
              status, {'content-range': 'bytes */1000', 'content-length': '0'});
          await exchange.close();
        };

        await expectContent(cache);

        expect([for (final r in server.requests) r.offset], [null, 400, null]);
      });
    }

    for (final (status, kept) in [
      ('404 Not Found', false),
      ('410 Gone', false),
      ('403 Forbidden', true),
      ('500 Internal Server Error', true),
    ]) {
      test('answers $status: kept is $kept', () async {
        final cache = await open();
        await interrupt(cache);
        server.handle = (exchange) async {
          exchange.head(status, {'content-length': '0'});
          await exchange.close();
        };
        await expectLater(cache.getOrFetch(server.url()).soon,
            throwsA(isA<CacheHttpException>()));
        server.handle = server.serve;

        await expectContent(cache);

        expect(server.requests.last.offset, kept ? 400 : null);
      });
    }
  });

  group('bytes kept by their date', () {
    const date = 'Thu, 01 Jan 2026 10:00:00 GMT';

    setUp(() => server
      ..etag = null
      ..lastModified = date
      ..date = 'Thu, 01 Jan 2026 11:00:00 GMT');

    for (final tag in ['"v2"', 'W/"v2"']) {
      test('are not joined to a range with the tag $tag', () async {
        final cache = await open();
        await interrupt(cache);
        server
          ..etag = tag
          ..content = bytesOf(2);

        await expectContent(cache);

        expect(server.requests.last.offset, isNull);
      });

      test('are not the content after a 416 with the tag $tag', () async {
        await plant(server.url().toString(), server.content,
            etag: null, modified: date);
        server
          ..etag = tag
          ..content = bytesOf(2);
        final cache = await open();

        await expectContent(cache);
      });
    }
  });

  test('a try leaves nothing it had not written to the next', () async {
    await plant(server.url().toString(), server.content.sublist(0, 100),
        total: null);
    final cache = await open(retries: 1, resumeFrom: 500);
    var tries = 0;
    server.handle = (exchange) async {
      exchange.head(
          '200 OK', {'transfer-encoding': 'chunked', ...server.validators});
      exchange.chunk(server.content.sublist(0, ++tries == 1 ? 300 : 600));
      await exchange.close();
    };

    await expectLater(cache.getOrFetch(server.url()).soon,
        throwsA(isA<CacheNetworkException>()));

    expect(part(server.url().toString()).readAsBytesSync(),
        server.content.sublist(0, 600));
    server.handle = server.serve;
    await expectContent(cache);
  });

  group('what is not kept', () {
    final cases = <String, void Function()>{
      'no validator': () => server.etag = null,
      'a weak tag': () => server.etag = 'W/"v1"',
      'a date too close to the response': () => server
        ..etag = null
        ..lastModified = 'Thu, 01 Jan 2026 10:00:00 GMT'
        ..date = 'Thu, 01 Jan 2026 10:00:30 GMT',
      'a date without a response date': () => server
        ..etag = null
        ..lastModified = 'Thu, 01 Jan 2026 10:00:00 GMT',
    };
    cases.forEach((name, arrange) {
      test('content with $name', () async {
        arrange();
        final cache = await open();
        await interrupt(cache);
        await expectContent(cache);
        expect(server.requests.last.offset, isNull);
      });
    });

    test('content the server says it cannot send in ranges', () async {
      final cache = await open();
      server.handle = (exchange) async {
        exchange
            .head('200 OK', {...server.fullHeaders, 'accept-ranges': 'none'});
        exchange.body(server.content.sublist(0, 400));
        await exchange.close();
      };
      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));
      await cache.close().soon;
      expect(partialFiles(), isEmpty);
    });

    test('content smaller than is worth it', () async {
      final cache = await open(resumeFrom: 1001);
      await interrupt(cache);
      await cache.close().soon;
      expect(partialFiles(), isEmpty);
    });

    test('a request the caller put a condition on', () async {
      final cache = await open();
      server.handle = server.cutAfter(400);
      await expectLater(
          cache.getOrFetch(server.url(),
              headers: {'If-None-Match': '"other"'}).soon,
          throwsA(isA<CacheNetworkException>()));
      await cache.close().soon;
      expect(partialFiles(), isEmpty);
    });
  });

  group('after a restart', () {
    test('goes on from the kept bytes', () async {
      final cache = await open();
      await interrupt(cache);
      await cache.close().soon;

      final reopened = await open();
      await expectContent(reopened);

      expect(server.requests.last.offset, 400);
    });

    test('goes on from a shortened file', () async {
      await plant(server.url().toString(), server.content.sublist(0, 123));
      final cache = await open();

      await expectContent(cache);

      expect(server.requests.single.offset, 123);
    });

    final damage = <String, Future<void> Function(String key)>{
      'metadata that is not JSON': (key) => meta(key).writeAsString('{'),
      'metadata that is not UTF-8': (key) => meta(key).writeAsBytes([255, 254]),
      'oversized metadata': (key) => meta(key).writeAsString(' ' * 5000),
      'a weak tag in the metadata': (key) async => meta(key).writeAsString(
          (await meta(key).readAsString())
              .replaceFirst(r'"\"v1\""', r'"W/\"v1\""')),
      'a header injected into the metadata': (key) async => meta(key)
          .writeAsString((await meta(key).readAsString())
              .replaceFirst(r'"\"v1\""', r'"\"v1\"\r\nx: y"')),
      'no metadata': (key) => meta(key).delete(),
      'no data': (key) => part(key).delete(),
      'empty data': (key) => part(key).writeAsBytes([]),
      'more data than the size': (key) =>
          part(key).writeAsBytes(bytesOf(1) + [1]),
    };
    damage.forEach((name, apply) {
      test('with $name, starts over', () async {
        final key = server.url().toString();
        await plant(key, server.content.sublist(0, 400));
        await apply(key);

        final cache = await open();
        expect(partialFiles(), isEmpty);
        expect(partials(cache).bytes, 0);
        await expectContent(cache);
        expect(server.requests.single.offset, isNull);
      });
    });

    test('drops what a week has passed over, and leaves strangers', () async {
      await plant('old', server.content.sublist(0, 400));
      await File('${layout.partial.path}/notes.txt').writeAsString('mine');
      now = now.add(const Duration(days: 8));

      await open();

      expect(part('old').existsSync(), isFalse);
      expect(File('${layout.partial.path}/notes.txt').existsSync(), isTrue);
    });

    test('removeExpired drops what a week has passed over', () async {
      await plant('old', server.content.sublist(0, 400));
      final cache = await open();
      now = now.add(const Duration(days: 8));

      await cache.removeExpired().soon;

      expect(partialFiles(), isEmpty);
      expect(partials(cache).bytes, 0);
    });
  });

  group('a failed append', () {
    test('drops the kept bytes without failing the download', () async {
      final cache = await open();
      partials(cache).onAppend =
          () async => throw const FileSystemException('full');

      await expectContent(cache);

      expect(partials(cache).bytes, 0);
    });

    test('part way: the next download starts over', () async {
      final cache = await open(retries: 1);
      partials(cache).onAppend =
          () async => throw const FileSystemException('full');
      server.handle = (exchange) => server.requests.length == 1
          ? server.cutAfter(400)(exchange)
          : server.serve(exchange);

      await expectContent(cache);

      expect([for (final r in server.requests) r.offset], [null, null]);
      await cache.close().soon;
      expect(partialFiles(), isEmpty);
    });
  });

  group('one append failing among others', () {
    test('leaves no file with a gap in it', () async {
      final cache = await open();
      var appends = 0;
      partials(cache).onAppend = () async {
        if (++appends == 2) throw const FileSystemException('full');
      };
      final steps = [Completer<void>(), Completer<void>()];
      server.handle = (exchange) async {
        exchange.head('200 OK', server.fullHeaders);
        exchange.body(server.content.sublist(0, 200));
        await steps[0].future;
        exchange.body(server.content.sublist(200, 400));
        await steps[1].future;
        exchange.body(server.content.sublist(400, 600));
        await exchange.close();
      };
      final task = cache.download(server.url());
      await eventually(() => task.progress.receivedBytes == 200);
      steps[0].complete();
      await eventually(() => task.progress.receivedBytes == 400);
      steps[1].complete();
      await expectLater(
          task.result.soon, throwsA(isA<CacheNetworkException>()));
      server.handle = server.serve;

      await expectContent(cache);

      expect(server.requests.last.offset, isNull);
    });
  });

  group('cancelling', () {
    /// Starts a download that stops after [count] bytes, with them on the way
    /// to disk.
    Future<DownloadTask> stalled(MediaCache cache, {int count = 400}) async {
      server.handle = server.holdAfter(count);
      final task = cache.download(server.url());
      await eventually(() => task.progress.receivedBytes == count);
      return task;
    }

    test('keeps the bytes, and the next download goes on at once', () async {
      final cache = await open();
      final task = await stalled(cache);

      task.cancel();
      server.handle = server.serve;
      await expectContent(cache);

      expect(server.requests.last.offset, 400);
      expect(task.state, DownloadState.cancelled);
    });

    test('by every caller keeps them too', () async {
      final cache = await open();
      final first = await stalled(cache);
      final second = cache.download(server.url());

      first.cancel();
      second.cancel();
      await cache.close().soon;

      expect(part(server.url().toString()).lengthSync(), 400);
      expect(cache.stats.diskEntries, 0);
    });

    test('by one caller leaves the shared download to the other', () async {
      final cache = await open();
      await interrupt(cache);
      final release = Completer<void>();
      server.handle = server.holdAfter(200, release);
      final first = cache.download(server.url());
      final second = cache.download(server.url());
      await eventually(() => second.progress.receivedBytes == 600);

      first.cancel();
      release.complete();

      expect((await second.result.soon).bytes, server.content);
      expect(server.requests, hasLength(2));
    });

    test('closing during a resumed download keeps what it added', () async {
      final cache = await open();
      await interrupt(cache);
      server.handle = server.holdAfter(200);
      final task = cache.download(server.url());
      await eventually(() => task.progress.receivedBytes == 600);

      await cache.close().soon;

      await expectLater(task.result, throwsA(isA<CacheClosedException>()));
      expect(part(server.url().toString()).lengthSync(), 600);
      final reopened = await open();
      server.handle = server.serve;
      await expectContent(reopened);
      expect(server.requests.last.offset, 600);
    });
  });

  group('found by review', () {
    for (final (status, retries) in [
      ('501 Not Implemented', 0),
      ('400 Bad Request', 0),
      ('403 Forbidden', 2),
      ('500 Internal Server Error', 0),
      ('500 Internal Server Error', 2),
    ]) {
      test('a range refused with $status, $retries retries', () async {
        final cache = await open(retries: retries);
        server.handle = server.cutAfter(400);
        await expectLater(cache.getOrFetch(server.url()).soon,
            throwsA(isA<CacheNetworkException>()));
        server.requests.clear();
        server.handle = (exchange) async {
          if (exchange.offset == null) return server.serve(exchange);
          exchange.head(status, {'content-length': '0'});
          await exchange.close();
        };

        await expectContent(cache);

        expect(server.requests.last.offset, isNull);
      });
    }

    final puts = <String, (int, int, WriteOutcome)>{
      'stores': (1000, 200, WriteOutcome.stored),
      'has nothing': (1500, 0, WriteOutcome.empty),
      'is too large': (1500, 2000, WriteOutcome.tooLarge),
    };
    puts.forEach((name, sizes) {
      final (disk, size, outcome) = sizes;
      test('a put that $name replaces a running download', () async {
        final cache = await open(disk: disk);
        final release = Completer<void>();
        server.handle = server.holdAfter(400, release);
        final task = cache.download(server.url());
        await eventually(() => task.progress.receivedBytes == 400);

        final answer =
            await cache.put(server.url().toString(), Uint8List(size)).soon;

        expect(answer, outcome);
        expect(partialFiles(), isEmpty);
        release.complete();
        await task.result.soon;
        expect(partials(cache).bytes, 0);
        await cache.close().soon;
        expect(partialFiles(), isEmpty);
      });
    });

    test('a write right after a cancel has the space it held', () async {
      final cache = await open(disk: 1000);
      server.handle = server.holdAfter(100);
      final task = cache.download(server.url());
      await eventually(() => task.progress.receivedBytes == 100);

      task.cancel();

      expect(
          await cache.put('other', Uint8List(500)).soon, WriteOutcome.stored);
    });

    test('a weak tag keeps a date from standing in', () async {
      server
        ..etag = 'W/"v1"'
        ..lastModified = 'Thu, 01 Jan 2026 10:00:00 GMT'
        ..date = 'Thu, 01 Jan 2026 11:00:00 GMT';
      final cache = await open();
      await interrupt(cache);

      await expectContent(cache);

      expect(server.requests.last.offset, isNull);
    });

    test('a link in the place of the data is not written through', () async {
      final target = File('${directory.path}/precious.txt')
        ..writeAsStringSync('precious');
      final cache = await open();
      if (!await linkFile(part(server.url().toString()).path, target)) return;

      await expectContent(cache);

      expect(target.readAsStringSync(), 'precious');
    });

    test('data that cannot be deleted is tried again', () async {
      final key = server.url().toString();
      final cache = await open();
      await interrupt(cache);
      // Windows refuses to delete a file that is open.
      final held = await part(key).open();
      server
        ..etag = null
        ..handle = server.serve;
      await expectContent(cache);
      expect(partials(cache).bytes, 400);
      await held.close();

      await cache.remove(key).soon;

      expect(partialFiles(), isEmpty);
      expect(partials(cache).bytes, 0);
    }, testOn: 'windows');
  });

  group('found by the second review', () {
    final steps = <String, Future<void> Function(PartialBody)>{
      'resume': (hold) => hold.resume(1000),
      'begin': (hold) => hold.begin(const Validators(etag: '"v2"'), 1000),
    };
    steps.forEach((name, step) {
      test('a cancelled download does not $name past a waiting write',
          () async {
        await plant('k', server.content.sublist(0, 400));
        final cache = await open(disk: 1500);
        final abort = CancelToken();
        final hold = (await tieredForTest(cache)
            .claimPartial('k', server.url(), abort: abort, current: () => true)
            .soon)!;
        abort.cancel();
        // Fits only once the cancelled download gives up its bytes, so it
        // waits for that while other requests for space queue behind it.
        final write = cache.put('other', Uint8List(1400));
        await pumpEventQueue();

        await step(hold).soon;
        await hold.release().soon;

        expect(await write.soon, WriteOutcome.stored);
        await cache.close().soon;
      });
    });

    for (final retries in [0, 2]) {
      test('a range the server hangs up on, $retries retries', () async {
        final cache = await open(retries: retries);
        server.handle = server.cutAfter(400);
        await expectLater(cache.getOrFetch(server.url()).soon,
            throwsA(isA<CacheNetworkException>()));
        server.requests.clear();
        server.handle = (exchange) =>
            exchange.offset == null ? server.serve(exchange) : exchange.close();

        await expectContent(cache);

        expect([for (final r in server.requests) r.offset],
            [...List.filled(retries + 1, 400), null]);
      });
    }
  });

  group('removal during a download', () {
    final removals = <String, Future<void> Function(MediaCache, String)>{
      'remove': (cache, key) => cache.remove(key),
      'clear': (cache, key) => cache.clear(),
    };
    removals.forEach((name, apply) {
      test('by $name keeps nothing of it', () async {
        final cache = await open();
        await interrupt(cache);
        final release = Completer<void>();
        server.handle = server.holdAfter(200, release);
        final task = cache.download(server.url());
        await eventually(() => task.progress.receivedBytes == 600);

        await apply(cache, server.url().toString()).soon;

        expect(partialFiles(), isEmpty);
        release.complete();
        final media = await task.result.soon;
        expect(media.bytes, server.content);
        expect(media.isCached, isFalse);
        await cache.close().soon;
        expect(partialFiles(), isEmpty);
      });
    });

    test('a later download beside the old one has its own', () async {
      final cache = await open();
      final release = Completer<void>();
      server.handle = server.holdAfter(400, release);
      final old = cache.download(server.url());
      await eventually(() => old.progress.receivedBytes == 400);
      await cache.remove(server.url().toString()).soon;

      server.handle = server.cutAfter(300);
      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));
      release.complete();
      await old.result.soon;
      server.handle = server.serve;

      await expectContent(cache);
      expect(server.requests.last.offset, 300);
    });

    test('put drops the kept bytes', () async {
      final cache = await open();
      await interrupt(cache);

      await cache.put(server.url().toString(), Uint8List.fromList([1])).soon;

      expect(partialFiles(), isEmpty);
      expect(partials(cache).bytes, 0);
    });
  });

  group('disk budget', () {
    test('counts kept bytes, and gives them up before any entry', () async {
      final cache = await open(disk: 1500);
      await interrupt(cache);
      await cache.put('a', Uint8List(600)).soon;
      expect(partials(cache).bytes, 400);

      // 600 + 400 are taken, so this fits only without the kept bytes.
      await cache.put('b', Uint8List(700)).soon;

      expect(partials(cache).bytes, 0);
      expect(cache.stats.diskEvictions, 0);
      expect(cache.stats.diskBytes, 1300);
    });

    test('reserves the whole size of a running download', () async {
      final cache = await open(disk: 1500);
      await cache.put('a', Uint8List(600)).soon;
      final release = Completer<void>();
      server.handle = server.holdAfter(100, release);
      final task = cache.download(server.url());
      await eventually(() => task.progress.receivedBytes == 100);

      expect(partials(cache).bytes, 1000);
      expect(cache.stats.diskEvictions, 1);
      release.complete();

      expect((await task.result.soon).isCached, isTrue);
      expect(partials(cache).bytes, 0);
      expect(cache.stats.diskBytes, 1000);
    });

    test('too small for the content: downloads and keeps nothing', () async {
      final cache = await open(disk: 500);
      await interrupt(cache);

      expect(partials(cache).bytes, 0);
      final media = await cache.getOrFetch(server.url()).soon;
      expect(media.bytes, server.content);
      expect(media.isCached, isFalse);
      expect(server.requests.last.offset, isNull);
    });

    test('a failed resume leaves other entries alone', () async {
      final cache = await open();
      await cache.put('a', Uint8List.fromList([1, 2, 3])).soon;
      await interrupt(cache);
      server.handle = server.cutAfter(0);

      await expectLater(
          cache.getOrFetch(server.url()).soon, throwsA(isA<CacheException>()));

      expect(await cache.getBytes('a').soon, [1, 2, 3]);
    });

    test('kept bytes over the download limit are dropped', () async {
      await plant(server.url().toString(), server.content.sublist(0, 400));
      final cache = await open(limit: 500);

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheTooLargeException>()));

      await cache.close().soon;
      expect(partialFiles(), isEmpty);
    });
  });

  /// Answers requests for a range with [range], and for the whole with [whole].
  Future<void> Function(Exchange) split({
    required Future<void> Function(Exchange) range,
    Future<void> Function(Exchange)? whole,
  }) =>
      (exchange) => exchange.offset != null
          ? range(exchange)
          : (whole ?? server.serve)(exchange);

  Future<void> hangUp(Exchange exchange) => exchange.close();

  Future<void> never(Exchange exchange) => Completer<void>().future;

  Future<void> unavailable(Exchange exchange) async {
    exchange.head('503 Service Unavailable', {'content-length': '0'});
    await exchange.close();
  }

  group('a fallback that is cut short', () {
    for (final (name, refusal) in [
      ('a refusal', unavailable),
      ('a hang up', hangUp),
    ]) {
      for (final (arrived, left) in [(100, 900), (950, 950)]) {
        test('after $name, at $arrived bytes, leaves $left kept', () async {
          final cache = await open();
          await interrupt(cache, count: 900);
          server.handle =
              split(range: refusal, whole: server.cutAfter(arrived));

          await expectLater(cache.getOrFetch(server.url()).soon,
              throwsA(isA<CacheException>()));

          final kept = part(server.url().toString());
          expect(kept.readAsBytesSync(), server.content.sublist(0, left));
          expect(partials(cache).bytes, left);
          server.handle = server.serve;
          await expectContent(cache);
          expect(server.requests.last.offset, left);
        });
      }
    }

    test('without an announced size, leaves them kept', () async {
      final cache = await open();
      await interrupt(cache, count: 900);
      server.handle = split(
        range: hangUp,
        whole: (exchange) async {
          exchange.head(
              '200 OK', {'transfer-encoding': 'chunked', ...server.validators});
          exchange.chunk(server.content.sublist(0, 100));
          await exchange.close();
        },
      );

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));

      expect(part(server.url().toString()).lengthSync(), 900);
      server.handle = server.serve;
      await expectContent(cache);
      expect(server.requests.last.offset, 900);
    });

    test('longer than the size they were taken at fails once', () async {
      final cache = await open();
      await interrupt(cache, count: 900);
      server.handle = split(
        range: hangUp,
        whole: (exchange) async {
          exchange.head(
              '200 OK', {'transfer-encoding': 'chunked', ...server.validators});
          exchange.chunk(server.content);
          exchange.chunk(const [1]);
          exchange.lastChunk();
          await exchange.close();
        },
      );

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));

      expect(partials(cache).bytes, 0);
      server.handle = server.serve;
      await expectContent(cache);
    });

    test('with a new tag and the old date, replaces them', () async {
      server
        ..etag = null
        ..lastModified = 'Thu, 01 Jan 2026 10:00:00 GMT'
        ..date = 'Thu, 01 Jan 2026 11:00:00 GMT';
      final cache = await open();
      await interrupt(cache, count: 900);
      server
        ..etag = '"v2"'
        ..content = bytesOf(2)
        ..handle = split(range: hangUp, whole: server.cutAfter(950));

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));

      expect(part(server.url().toString()).readAsBytesSync(),
          server.content.sublist(0, 950));
    });

    test('with another version, replaces them', () async {
      final cache = await open();
      await interrupt(cache, count: 900);
      server
        ..etag = '"v2"'
        ..content = bytesOf(2)
        ..handle = split(range: hangUp, whole: server.cutAfter(100));

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));

      expect(part(server.url().toString()).readAsBytesSync(),
          server.content.sublist(0, 100));
    });
  });

  group('a server that stalls on a range', () {
    const stall = Duration(milliseconds: 300);

    for (final retries in [0, 1]) {
      test('without answering is asked for the whole, $retries retries',
          () async {
        final cache = await open(retries: retries, timeout: stall);
        await interrupt(cache);
        server.requests.clear();
        server.handle = split(range: never);

        await expectContent(cache);

        expect([for (final r in server.requests) r.offset],
            [...List.filled(retries + 1, 400), null]);
      });
    }

    for (final retries in [0, 1]) {
      test('after the headers is asked for the whole, $retries retries',
          () async {
        final cache = await open(retries: retries, timeout: stall);
        await interrupt(cache);
        server.requests.clear();
        server.handle = split(range: (exchange) {
          exchange.head('206 Partial Content', server.rangeHeaders(400));
          return never(exchange);
        });

        await expectContent(cache);

        expect([for (final r in server.requests) r.offset],
            [...List.filled(retries + 1, 400), null]);
      });
    }

    test('after some bytes keeps them and is not asked again', () async {
      final cache = await open(timeout: stall);
      await interrupt(cache);
      server.requests.clear();
      server.handle = split(range: server.holdAfter(1, Completer<void>()));

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheTimeoutException>()));

      expect(server.requests, hasLength(1));
      expect(part(server.url().toString()).lengthSync(), 401);
    });

    test('a download that adds nothing does not put off expiry', () async {
      final cache = await open();
      await interrupt(cache);
      now = now.add(const Duration(days: 6));
      server.handle = unavailable;
      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheHttpException>()));

      now = now.add(const Duration(days: 2));
      await cache.removeExpired().soon;

      expect(partialFiles(), isEmpty);
      expect(partials(cache).bytes, 0);
    });

    test('a download that adds bytes does put off expiry', () async {
      final cache = await open();
      await interrupt(cache);
      now = now.add(const Duration(days: 6));
      await interrupt(cache, count: 500);

      now = now.add(const Duration(days: 2));
      await cache.removeExpired().soon;

      expect(partials(cache).bytes, 500);
    });
  });

  group('no fallback', () {
    test('with nothing kept: a hang up is the answer', () async {
      final cache = await open();
      server.handle = hangUp;

      await expectLater(cache.getOrFetch(server.url()).soon,
          throwsA(isA<CacheNetworkException>()));

      expect(server.requests, hasLength(1));
    });

    test('when the connection cannot be made', () async {
      await plant(server.url().toString(), server.content.sublist(0, 400));
      var connects = 0;
      Future<ConnectionTask<Socket>> refuse(dynamic host, int port,
          {dynamic sourceAddress, int sourcePort = 0}) async {
        connects++;
        throw const SocketException('Connection refused');
      }

      // Without this, dart:io says inside an override that no file is there.
      final outside = Zone.current;
      Future<FileSystemEntityType> type(String path, bool followLinks) =>
          outside
              .run(() => FileSystemEntity.type(path, followLinks: followLinks));

      await IOOverrides.runZoned(() async {
        final cache = await open();
        await expectLater(cache.getOrFetch(server.url()).soon,
            throwsA(isA<CacheNetworkException>()));
        expect(partials(cache).bytes, 400);
      }, socketStartConnect: refuse, fseGetType: type);

      expect(connects, 1);
    });
  });

  group('space and cancelled downloads', () {
    test('one cancelled while waiting for space is not waited for', () async {
      final cache = await open(disk: 1500);
      final abort = CancelToken();
      final hold = (await tieredForTest(cache)
          .claimPartial('k', server.url(), abort: abort, current: () => true)
          .soon)!;
      final write = cache.put('other', Uint8List(1400));
      // Asks for space behind the write, and is cancelled before it has any.
      final begun = hold
          .begin(const Validators(etag: '"v1"'), 1000)
          .then((_) => hold.release());
      abort.cancel();

      expect(await write.soon, WriteOutcome.stored);
      await begun.soon;
    });
  });

  // Windows refuses to delete a file that is open.
  group('counting what cannot be deleted', () {
    test('when the download holding it is dropped', () async {
      final key = server.url().toString();
      final cache = await open();
      await interrupt(cache);
      final held = await part(key).open();
      final hold = (await tieredForTest(cache)
          .claimPartial(key, server.url(),
              abort: CancelToken(), current: () => true)
          .soon)!;
      await hold.discard().soon;

      await cache.remove(key).soon;

      expect(partials(cache).bytes, 400);
      await held.close();
      await cache.removeExpired().soon;
      expect(partials(cache).bytes, 0);
      expect(partialFiles(), isEmpty);
    });

    test('when it is claimed while being evicted, only once', () async {
      final key = server.url().toString();
      final cache = await open();
      await interrupt(cache);
      final held = await part(key).open();

      final dropping = partials(cache).dropIdle(() => false);
      final claiming = partials(cache)
          .claim(key, server.url(), abort: CancelToken(), current: () => true);
      await dropping.soon;
      final hold = (await claiming.soon)!;
      await hold.begin(const Validators(etag: '"v1"'), 1000).soon;
      hold.add(server.content.sublist(0, 400));
      await hold.release().soon;

      expect(partials(cache).bytes, 400);
      await held.close();
      await cache.removeExpired().soon;
      expect(partials(cache).bytes, 0);
    });
    test('when it is removed while a failing eviction is still running',
        () async {
      final key = server.url().toString();
      final cache = await open();
      await interrupt(cache);
      final held = await part(key).open();

      final dropping = partials(cache).dropIdle(() => false);
      final claiming = partials(cache)
          .claim(key, server.url(), abort: CancelToken(), current: () => true);
      final removing = partials(cache).drop(DiskLayout.hashOf(key));
      await dropping.soon;
      await removing.soon;
      await (await claiming.soon)!.release().soon;

      expect(partials(cache).bytes, 400);
      await held.close();
      await cache.removeExpired().soon;
      expect(partials(cache).bytes, 0);
    });
  }, testOn: 'windows');
}
