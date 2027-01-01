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
| `download(url)` | The same, returning a task with progress and cancellation |
| `getBytes(key)` | Returns cached content or null; never downloads |
| `acquireFile(key)` | Returns a lease on the cached file, or null; never downloads |
| `withFile(key, action)` | Runs `action` with the file and releases it afterwards |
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

### Progress and cancellation

`download` does what `getOrFetch` does and returns a `DownloadTask` to watch and
cancel it:

```dart
final task = cache.download(Uri.parse('https://example.com/clip.mp4'));
final watching = task.progressUpdates.listen((progress) {
  final percent = progress.percent;
  // Null while the server has not given a size.
  print(percent == null
      ? '${progress.receivedBytes} bytes'
      : '${percent.round()}%');
});

// Later, for example when the screen closes:
// task.cancel();

try {
  final media = await task.result;
  print('${media.bytes.length} bytes, cached: ${media.isCached}');
} on CacheCancelledException {
  // You cancelled.
} on CacheException catch (error) {
  print(error);
} finally {
  await watching.cancel();
}
```

| `task.state` | Meaning |
|---|---|
| `pending` | Looking in the cache, waiting for a slot or for the server |
| `downloading` | The content is arriving, or is being stored |
| `completed` | `result` has the content, from the network or the cache |
| `cancelled` | You cancelled |
| `failed` | `result` has the error |

Progress:

- `progressUpdates` gives the current value, then changes, and ends when the
  task finishes. It carries no errors; use `result` or `state`.
- A known size is reported in steps of at least 1%, an unknown one in steps of
  at least 64 KiB, so it can trail what has arrived.
- On completion `received` and `total` both equal the content's length.
- A download that resumes starts from the bytes already kept; one that cannot
  starts again from zero.

Cancelling:

- Until the whole response has arrived, `task.cancel()` takes effect at once:
  the state is `cancelled` and `result` fails with `CacheCancelledException`.
  Before or during the request and between retries, it stops the network work
  if nobody else is waiting.
- Once the whole response has arrived, the content is being stored and
  `task.cancel()` does nothing: the task completes. Check `isCached`, as storing
  can still fail. On a finished task it does nothing either.
- Tasks and calls for one key share a download. Cancelling yours leaves the
  others alone; the request is aborted only when nobody is waiting.
- Nothing incomplete is ever served. A cancelled task never causes a new entry,
  though another caller sharing the download still can. The bytes received may
  be kept to [resume](#resuming) from.
- An existing entry is never removed by cancelling.

The two ways of fetching differ once the whole response has arrived:

| Cancelling then | Effect |
|---|---|
| A `download` task, or the token given to `download` | None: the task completes |
| The token given to `getOrFetch` or `prefetch` | That call throws `CacheCancelledException`; the content may still be stored |

A `completed` task has the content. That does not mean it is on disk: check
`isCached`.

### Resuming

A download that is interrupted, or that every caller cancels, goes on from where
it stopped the next time it is asked for, also after a restart. There is nothing
to call: `getOrFetch`, `prefetch` and `download` all do it, and so do retries.

It needs all of these, and otherwise downloads from the start:

- The server sends a strong `ETag`, or no `ETag` and a `Last-Modified` at least
  a minute older than its `Date`, and answers range requests.
- The content is at least 64 KiB.
- You pass no `Range` or `If-` header of your own.
- The key is the same, and so are the URL's scheme, host, port and path. The
  query may differ, so a re-signed URL resumes under its `key`.

The request then carries `Range` and `If-Range`. Bytes are appended only to a
response that proves to be of the same version; content that changed is
downloaded whole.

Kept bytes count against `maxDiskBytes`. A download of known size reserves all
of it, so it can evict entries even if it is then cancelled. They are dropped
first when room is needed, after 7 days, and by `remove`, `clear` and `put`.
While a download runs its space is taken, so a `put` of something else can answer
`full`.
`stats` does not include them.

Only sizes are checked. A power cut can leave wrong bytes in a kept file, and a
server that sends one `ETag` for two different contents would have them joined.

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

### Using a cached file

To hand a file to a player or anything else that reads from disk, lease it. The
cache does not delete a leased file.

```dart
final url = Uri.parse('https://example.com/clip.mp4');
await cache.prefetch(url);

final lease = await cache.acquireFile(url.toString());
if (lease == null) {
  // Not on disk: it did not fit, or has been evicted or removed since.
  return;
}
try {
  await play(lease.file); // Your code. Close the file before returning.
} finally {
  await lease.release();
}
```

For a use that fits in one function, `withFile` releases for you:

```dart
final size = await cache.withFile(url.toString(), (file) async {
  if (file == null) return null;
  return file.length();
});
```

- **Release every lease**, after closing whatever has the file open. A lease
  kept by a long-lived object such as a player is released when that object is
  disposed. A forgotten one keeps its file until the process ends.
- Releasing twice does nothing. After release, `lease.file` throws.
- Several leases on one file are independent; the file stays until the last goes.
- Eviction skips leased files. If there is no room without them, a write answers
  `full`.
- `put`, a download, `remove`, `clear` and expiry change the entry at once. A
  leased file is kept for its holders and deleted on release. Until then it
  counts against `maxDiskBytes`, so replacing it needs room for both.
- `close` neither waits for leases nor ends them.
- Treat the file as read-only. Leases work within one isolate and do not stop
  other processes or your own code from deleting files.
- **The file name ends in `.data`,** whatever the content is, and there is no
  way to choose another. A player or library that picks a decoder by extension
  may refuse the file or misread it. Check yours with the real media first.
- Leases have been tested on Windows only. Validate on Android, iOS, macOS and
  Linux before relying on them there.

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
- `Cache-Control` is ignored and entries are never revalidated; expiry comes
  from `ttl`. `ETag` is used only to resume.

## Not yet

Downloading straight to a file, parallel range requests, background downloads,
HLS, widgets and web support.

The rules behind the behaviour are in [doc/design.md](doc/design.md).

## Licence

MIT. See [LICENSE](LICENSE).
