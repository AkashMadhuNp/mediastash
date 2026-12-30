# mediastash

A media cache for Dart and Flutter: fetch over HTTP once, then answer from
memory or disk.

> **Under development** and not published. The API may still change. Tested on
> Windows only.

## Use

```dart
import 'dart:io';

import 'package:mediastash/mediastash.dart';

Future<void> main() async {
  final cache = await MediaCache.open(
    directory: Directory('cache'),
    config: CacheConfig(
      maxDiskBytes: 200 * 1024 * 1024,
      ttl: const Duration(days: 3),
    ),
  );

  try {
    final media = await cache.getOrFetch(
      Uri.parse('https://example.com/picture.jpg'),
    );
    print('${media.bytes.length} bytes from ${media.source.name}');
  } on CacheHttpException catch (error) {
    print('The server answered ${error.statusCode}');
  } on CacheException catch (error) {
    print(error);
  } finally {
    await cache.close();
  }
}
```

The directory must be one the app may write to. The cache keeps its files in a
`mediastash-v1` subfolder and touches nothing else. One instance may use a
directory at a time, within one isolate.

## API

| Member | Does |
|---|---|
| `MediaCache.open` | Opens a cache in a directory and repairs it after a crash |
| `getOrFetch(url)` | Returns cached content, downloading it if needed |
| `prefetch(url)` | The same, returning only whether it is now cached |
| `getBytes(key)` | Returns cached content or null; never downloads |
| `put(key, bytes)` | Stores content of your own |
| `remove(key)`, `clear()` | Removes content; an older download cannot restore it |
| `removeExpired()` | Frees the space of stale entries |
| `stats` | Hits, misses and sizes |
| `close()` | Stops downloads and releases the directory |

### Keys

The key is the URL unless you pass one. Pass `key` when the URL changes but the
content does not, and when content differs by user:

```dart
await cache.getOrFetch(signedUrl, key: 'user42/avatar');
```

Callers asking for one key at the same time share one download, made with the
first caller's URL and headers.

### Cancelling

```dart
final token = CancelToken();
final request = cache.getOrFetch(url, cancel: token);
token.cancel(); // request completes with CacheCancelledException
```

Cancelling affects only your call. The download is aborted when nobody else
wants it.

### When content is not cached

`getOrFetch` still returns it. `isCached` is false if it did not fit, the disk
failed (see `storageError`), or the key was changed while it downloaded.

### Eviction

When the disk cache is full, stale entries are removed first, then the least
recently used, until the new content fits. `stats.diskEvictions` counts the
fresh ones. An evicted entry can still be answered from memory until it leaves
that too.

Room is made before the content is written, so entries can be evicted even
though the new content ends up not stored: the disk fails, the key is removed
meanwhile, or a file that was to be evicted cannot be deleted.

## Errors

All errors but a bad argument are subtypes of `CacheException`. Keep a fallback
case; more may be added.

| Type | Meaning |
|---|---|
| `CacheHttpException` | The server answered with a status other than 200 or 203 |
| `CacheNetworkException` | No usable response: connection, TLS, redirect, empty or compressed body |
| `CacheTimeoutException` | The server did not answer, or stopped sending |
| `CacheTooLargeException` | Larger than `maxDownloadBytes` |
| `CacheStorageException` | The cache files could not be read or written |
| `CacheCancelledException` | You cancelled |
| `CacheClosedException` | The cache is closed |
| `ArgumentError` | An unusable URL, key, header or setting |

A failed download stores and removes nothing. Error text leaves out query
strings and user info.

## Downloading

- Only `http` and `https`. Up to 5 redirects; your headers are not sent to
  another origin, and HTTPS is never downgraded.
- Compressed responses are refused; `identity` is requested.
- A download is held in memory, up to `maxDownloadBytes` (32 MiB) each, with 4
  requests at a time. Lower these on small devices.
- `responseTimeout` covers connecting and the headers; `idleTimeout` covers each
  gap in the body. There is no total time limit.
- Connection errors, timeouts and statuses 408, 500, 502, 503 and 504 are
  retried twice by default.
- `Cache-Control` and `ETag` are ignored; expiry comes from `ttl`.

## Not yet

File access to cached content, resumed downloads, HLS,
widgets and web support.

The rules behind the behaviour are in [doc/design.md](doc/design.md).

## Licence

MIT. See [LICENSE](LICENSE).
