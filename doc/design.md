# Design rules

The rules below bind later phases too. `MediaCache` is the public entry point;
the classes beneath it are internal.

```
MediaCache            public facade: keys, URLs, results
  ├── Downloader      HTTP only; knows nothing about caching
  └── TieredCache     shared loads, cancellation, consistency
        ├── MemoryCache
        └── DiskCache
```

`Downloader` and `TieredCache` do not know each other. `MediaCache` passes a
download to `TieredCache.getOrLoad` as the loader.

## Cancellation

Several callers can wait on one shared download. Cancelling is about a caller,
not the download.

1. Cancelling completes that caller's future with `CacheCancelledException`
   without waiting for the network. Other callers are unaffected.
2. The download continues while at least one caller still waits. `prefetch`
   counts as a caller.
3. When the last caller cancels, the request is aborted, its slot is freed, and
   it stops being joinable at once. A later call starts a new download, which
   can go on from the bytes received: see "Resumable downloads".
4. If the whole body has already arrived, the commit finishes and the entry is
   stored. The cancelled caller still gets the exception.
5. A token cancelled before the call makes it fail at once, with no lookup and
   no request.
6. One token may cover several calls. Cancelling twice, or after a future has
   completed, does nothing.
7. `acquireFile` takes no token: it never waits for the network.
8. `close()` fails every waiting caller with `CacheClosedException`.

Callers with the same key share one download, which uses the first caller's
headers. Content that differs by user needs a key that differs by user.

## Removal

`remove(key)` and `clear()` promise that an older download cannot bring data
back.

1. A call made after removal returns never sees the old data, and never joins a
   download that started before it.
2. A download that started earlier holds a `WriteTicket`, which removal voids.
   A download with a void ticket stores nothing, in memory or on disk.
3. Callers already waiting on it still receive the result: they asked before
   the removal.
4. The ticket check and the commit run in one per-key queue with removal, so a
   removal cannot slip between them. `clear()` holds back all commits while it
   runs.
5. A removed entry that is leased stops being visible at once. Its file is
   deleted when the last lease is released, and a new download of the same key
   must not overwrite it.

Rule 5 means data files need a unique name per write, not only per key.

## Disk cache

Implemented in `lib/src/disk`. It does no networking and is internal.

### Layout

```
<directory>/mediastash-v1/
  .lock                          held while the cache is open
  entries/<hash>.meta            hash = SHA-256 of the key
  data/<hash>-<random16>.data    a new name on every write
  tmp/<hash>-<random16>.tmp
```

Metadata is JSON: format version, data file name, size, creation time and
expiry (UTC microseconds). The key is not stored, because keys are often URLs
that carry tokens. Metadata over 4 KiB is invalid, and the data file name must
carry the same hash as the metadata file.

### Write order

1. Stream into `tmp/`, flush, close. No lock is held, so reads continue.
2. Under the key's lock, check the ticket, then rename into `data/`.
3. Write the metadata into `tmp/`.
4. Rename it over `entries/<hash>.meta`. This is the commit.
5. Delete the older data file.

The older metadata is never deleted before the new one replaces it. A crash
before step 4 leaves the older entry; after it, the new one.

On Windows, renaming over an existing file works, but fails while the target is
open. The rename is retried twice, 10 and 50 ms apart; after that the write
throws and the older entry stays.

### Results of a write

| Outcome | Older entry |
|---|---|
| `stored` | Replaced |
| `discarded`: the key was removed while writing | Removed by that removal |
| `empty`: no content | Removed |
| `incomplete`: length differs from the expected one | Kept |
| `tooLarge`: more than `maxBytes` | Kept |
| `full`: does not fit beside what is already there | Kept |

An error from the content stream is passed on unchanged, and a file error
becomes `CacheStorageException`. Both keep the older entry.

### Capacity

Stored entries, writes in progress and files not yet gone never take more than
`maxBytes` together. A write of known length reserves all of it before it
starts.

Not counted: metadata (under 4 KiB an entry) and metadata temporary files. A
file that cannot be deleted stays counted until it can.

### Eviction

When new content of a known length does not fit, entries are evicted until it
does: stale ones first, then the least recently used. `MediaCache` always knows
the length. Content of unknown length evicts nothing and answers `full`.

- Content over `maxBytes` is `tooLarge`, and nothing is evicted.
- If evicting every open entry would not be enough, the answer is `full` and
  nothing is evicted. This is checked again before each eviction.
- Files already being deleted are waited for before anything is evicted or
  refused.
- Entries with a write in progress are never evicted, so a failed replacement
  keeps the old value. Replacing an entry therefore needs room for both. This
  covers writes still waiting their turn, so replacements made together can be
  answered `full` where one after the other they would fit.
- A write that arrives during an eviction counts as in progress only once that
  eviction ends. Its old value may be evicted first.
- An entry used just as it was chosen is passed over. Used again when next
  chosen, it stays only if nothing has been evicted yet.
- A file that cannot be deleted still counts; the next entry is tried. Stuck
  files are tried again at the next eviction and the next open.
- Writers take turns at finding and reserving space. A write that is removed
  meanwhile stops evicting.
- A budget lowered between runs is met at the next write that needs room.

**Limit:** that a file cannot be deleted is found only by trying. On Windows,
where a file in use cannot be deleted, a write can then evict entries and still
answer `full`.

Eviction happens before the content is written. Entries can therefore be gone
although the new content is not stored: a key removed or cleared meanwhile
(`discarded`), the cache closing, or content that cannot be written or
committed (`CacheStorageException`).

### Recency

A read, a lookup, a write and a hit in memory count as use. The order is held in
memory and saved as the modification time of each data file: when a use is over
a minute after the last one saved, and on `close`. Those times have whole
seconds, so within one second the older entry goes first after a restart. A
crash loses the latest uses. Tools that rewrite file times change the order.

### Recovery

Runs on every `open`. All three folders are listed before anything is deleted.

| Found | Action |
|---|---|
| Temporary file with our naming pattern | Delete, or count it if it cannot be |
| Data file that no metadata refers to | Delete, or count it if it cannot be |
| Metadata pointing to a missing or wrong-sized file | Delete both |
| Metadata that reads but is invalid | Delete it, and its data |
| Metadata that cannot be read, or is a link or folder | Keep it and all data of its hash |
| Valid entry, even if expired | Keep; expiry applies on lookup |
| Unknown name, folder or link | Leave alone |

Data kept for unreadable metadata is not served but does count against
`maxBytes`. It becomes usable if a later open can read the metadata. Removing or
rewriting the key releases it.

Only regular files with the cache's own names are deleted, one at a time. There
is no recursive delete. `open` fails if the owned folder or one of its
subfolders is a link or junction.

### Lifecycle

- `remove` and `clear` void tickets immediately and then wait their turn.
- `close` interrupts writes still waiting for content, which fail with
  `CacheClosedException` and leave no temporary file. A write that has all its
  content finishes its commit. `close` waits for both, then releases the lock.
- `close` does not wait for the content stream to finish cancelling, so a
  stalled source cannot hang it. A file system call that never returns, as on a
  dead network drive, still would.
- Two writes to one key both run; the one that finishes last wins.

### What is not guaranteed

- **Power loss.** Files are flushed, but Dart cannot flush a folder. A recent
  entry may vanish, or a removed one may return. Damage shows up as a miss.
- **Integrity.** Only the size is checked. A change that keeps the size is not
  detected.
- **Several instances.** A second `open` of the same folder is refused within an
  isolate, and by a file lock between processes. Use from several isolates is
  not supported and not tested.
- **Changes from outside while open.** Folders are checked for links at `open`
  only.
- **Returned files.** A file from the internal `lookup` can be replaced, removed
  or evicted by a later call. A leased file cannot; see "File leases".
- **Platforms.** Tested on Windows only.

## Memory over disk

`lib/src/tiered/tiered_cache.dart`, internal.

**Rule:** disk is the source of truth. Memory only holds content that disk has
committed, so the two cannot disagree about a value. Memory may keep an entry
that disk has since evicted. It is still the latest value, and `put`, `remove`
and `clear` drop it as usual.

A write drops the memory copy, writes to disk, and fills memory again only if
the answer is `stored`.

| Case | Memory | Disk | Caller sees |
|---|---|---|---|
| Both accept | New | New | `stored` |
| Too large for memory | Nothing | New | `stored` |
| `tooLarge` or `full` on disk | Nothing, or the older value if disk had evicted it | Older, unless evicted | That outcome |
| Disk could not commit | As above | Older, unless evicted | `CacheStorageException` |
| Empty content | Nothing | Nothing | `empty` |
| Memory itself fails after the commit | Nothing | New | The error |

So while disk has no room, new content is not cached anywhere, even if it would
fit in memory. Eviction makes that rare.

### Reading

Memory, then disk. A disk hit is copied into memory with the expiry it has on
disk. A memory hit is returned at once unless earlier work on the key is still
queued, so operations on one key take effect in call order.

A memory hit does not check the disk again. Files changed from outside while the
cache is open are not noticed until the memory copy goes.

### Shared loads

`getOrLoad(key, load)` shares one lookup and one `load` among all callers of a
key. `load` runs without a lock. Errors reach every caller, including those in
other error zones, and are not cached.

`put`, `remove` and `clear` mark a running load as superseded: it stores
nothing, later callers do not join it, and its callers still receive what it
loaded. This holds even if the `put` then fails or is refused.

### Disk failures

`get` and `put` throw. `remove` and `clear` throw and the entries that could not
be removed stay. `getOrLoad` still returns the content: a failed read counts as
a miss, and a failed read or store is reported in `storageError`.

### Closing

Callers waiting on `getOrLoad` fail with `CacheClosedException`. `get`, `put`,
`remove` and `clear` already called finish. A running loader cannot be
interrupted; it is not waited for and its result is ignored. A waiting caller
fails even if disk already has the content. If the directory cannot be released,
every caller of `close` gets the same `CacheStorageException`.

### Locks

This layer's per-key lock is always taken before the disk cache's, and the disk
cache never calls back, so they cannot deadlock.

### Limits

- A loader that asks for its own key with `getOrLoad` waits for itself.
- A loader that returns a future created in another error zone never completes
  if that future fails, as with any Dart future.
- A loader that never finishes keeps its callers waiting until they cancel or
  the cache closes. The downloader's timeouts keep HTTP loads from doing that,
  except for a server that keeps sending very slowly.
- The number of loads is not limited here; the downloader limits requests.

## Downloading

`lib/src/network/downloader.dart`, internal. It fetches one URL into memory and
returns only a complete, non-empty body with status 200 or 203.

| Response or failure | Result | Retried |
|---|---|---|
| 200 or 203 | Content | |
| 408, 500, 502, 503, 504 | `CacheHttpException` | Yes |
| Any other status, including 204 and a 206 nobody asked for | `CacheHttpException` | No |
| Cannot connect, or the connection breaks | `CacheNetworkException` | Yes |
| TLS failure | `CacheNetworkException` | No |
| No headers within `responseTimeout` | `CacheTimeoutException` | Yes |
| No data for `idleTimeout` | `CacheTimeoutException` | Yes |
| Body shorter than announced | `CacheNetworkException` | Yes |
| Over `maxDownloadBytes` | `CacheTooLargeException` | No |
| Empty body | `CacheNetworkException` | No |
| Compressed body | `CacheNetworkException` | No |
| Bad redirect, or more than 5 | `CacheNetworkException` | No |

- **Compression** is refused. `dart:io` takes a truncated gzip stream for a
  complete one, and it would be cached as such. `identity` is requested.
- **Redirects** (301, 302, 303, 307, 308) are followed here, not by `dart:io`,
  so that all caller headers are dropped on a change of origin and HTTPS is
  never left.
- **Size** is checked against the announced length, and again as data arrives.
- **Retries** wait 500 ms, doubling each time, and hold no slot while waiting.
  `Retry-After` is not read, and 429 is not retried. A connection lost during
  the TLS handshake counts as a TLS failure.
- **Slots.** At most `maxConcurrentDownloads` requests run; the rest wait in
  order. Cache hits use none. Waiting for a slot counts towards no timeout.
- **Memory.** A body is buffered, not streamed to disk, because it is returned
  to the caller as bytes even when disk cannot store it. Streaming to disk is
  for Phase 7, with leases.

A body with neither a length nor chunked framing ends when the connection does,
so a cut there cannot be told from the end.

## Download tasks

`lib/src/download_task.dart` and `lib/src/internal/progress_feed.dart`.

`MediaCache.download` runs the same path as `getOrFetch` and wraps it in a
handle. It adds no second way to fetch or store.

```
pending -> downloading -> completed | cancelled | failed
pending ----------------> completed | cancelled | failed
```

- **State is per caller.** Each task has its own cancel token, passed to the
  shared load as that caller's `cancel`.
- **`cancel` is final at once, or has no effect.** The task ends before the load
  hears of it, so a cancelled task cannot later complete. The boundary is the end
  of the response: the downloader marks the feed in the same step that stops
  listening for an abort, and from then on a task ignores `cancel`. A cancelled
  task therefore never causes a new entry. This applies to tasks only: a token on
  `getOrFetch` or `prefetch` behaves as under "Cancellation".
- **Progress is per load.** Each load has one `ProgressFeed`, created by whoever
  starts it, `getOrFetch` included, so a task that joins later sees the current
  value. A task stops listening when it finishes.
- **Throttling** is in the feed: the first value, the last of a known size, a new
  size and a restart pass; otherwise an advance of 1% or of 64 KiB.
- **`progressUpdates`** is a stream per listener that starts with the current
  value. It never carries an error, so ignoring it cannot raise one. An error on
  `result` that nobody awaits is ignored too.
- **Error zones.** As with shared loads, the task keeps a function that returns
  or throws, and `result` is made in the caller's zone.

### Where cancelling takes effect

| When the last caller cancels | Result |
|---|---|
| Before the request | None is sent |
| Waiting for a slot | It never starts |
| Connecting, or waiting for headers | The request is aborted |
| While the body arrives | The connection is closed; nothing is stored |
| Between retries | No further request |
| The body is complete, or being written | No effect: the task completes |

A download is held in memory, and may also be kept in `partial/` to resume from.
The entry is written once the content is complete, in the usual write order.

## Resumable downloads

`lib/src/network/resume.dart` (HTTP rules) and `lib/src/disk/partial_store.dart`
(kept bytes). The downloader sees only the `PartialBody` interface, so it still
knows nothing about caching. There is no public API for this.

### What is kept

```
mediastash-v1/partial/<hash>.part    the bytes received so far
mediastash-v1/partial/<hash>.meta    format, hash of the URL, validators, size
```

`<hash>` is that of the key. The metadata holds no key, URL or header: it has a
SHA-256 of the URL's scheme, host, port and path. The query is left out, so that
a re-signed URL under the same key can resume; the validators decide whether the
content is still the same.

The metadata is written once, to `tmp/` and renamed, before any data. The bytes
are then only appended, so the resume offset is the length of the `.part` file.

A body is kept only if all of these hold:

- The status is 200 and the server does not send `Accept-Ranges: none`.
- It has a strong `ETag`, or no `ETag` and a `Last-Modified` at least 60 seconds
  before its `Date`.
- It is at least 64 KiB, or its size is unknown and that much has arrived.
- The caller sent no `Range` or `If-` header of their own.

### Resuming

The request carries `Range: bytes=<offset>-` and `If-Range`.

| Answer | Effect |
|---|---|
| 206 with a matching `Content-Range` and validators | The rest is appended |
| 206 with anything else | Kept bytes deleted; asked again without a range |
| 200 | This response is the content. Kept bytes of the same version stay and are extended past their length; otherwise they are deleted |
| 416 saying the size is exactly what is kept, with a matching validator | The kept bytes are the content |
| Any other 416, or 412 | Kept bytes deleted; asked again without a range |
| 404 or 410 | Kept bytes deleted; the error reaches the caller |
| Any other error status | Asked again without a range: a success replaces the kept bytes; an error keeps them and reaches the caller, after any retries |
| A connection closed or a timeout before an answer, or a 206 that fails before any byte | Retried with the range; the last try asks without it |

A 206 matches if its range starts at the offset and ends at the last byte, the
size equals the one recorded, `Content-Length` (if given) equals the range, the
validator sent in `If-Range` comes back unchanged and no other one differs.
Bytes kept by their date alone match only an answer without any `ETag`; the
same holds for a 416 and a 200.

Asking without a range cannot lose progress: if that answer is of the same
version and is cut short, what was kept is still there. A server that never
answers a range costs one extra timeout on each such download.

### When bytes are kept or dropped

| Event | Kept bytes |
|---|---|
| Last caller cancels, `close`, network failure, timeout, process death | Kept |
| The body completes | Deleted, before the entry is written |
| `remove`, `clear`, `put` of the key | Deleted |
| The body is over `maxDownloadBytes`, compressed or too long | Deleted |
| 7 days without gaining a byte | Deleted on `open`, `removeExpired` or next use |
| Room is needed | Deleted, oldest first, before any entry is evicted |

A load superseded by `remove`, `clear` or `put` writes nothing more.

### Ownership

One download at a time may hold the kept bytes of a key. A new one waits for a
holder that has been cancelled, and then continues from what it left. Beside a
holder that is still running, which happens only after a removal or a `put`, it
downloads without keeping anything.

### Disk budget

Kept bytes count against `maxDiskBytes`. A download of known size reserves all
of it, evicting as the write of the finished content would, so a download that
is then cancelled can have evicted entries for nothing. Unknown sizes use free
space only. If there is no room, or the disk fails, the download goes on without
keeping anything; that failure is not reported.

The space a running download holds cannot be taken by others, so while large
downloads run, `put` of another key can answer `full`, and their content can fail
to be stored. A write waits for cancelled downloads to give theirs back.

### Failure modes not covered

- **Power loss** can leave a `.part` file of the right length with wrong bytes.
  Only sizes are checked, as for entries.
- **A server with wrong validators** (the same strong `ETag` for different
  content) would have its two versions joined.
- A download is still held in memory as well, up to `maxDownloadBytes`.

## File leases

`lib/src/file_lease.dart`, with the disk cache. A lease is a claim on **one data
file**, not on a key: while it is held the cache does not delete that file.

```
acquireFile(key) -> lease on the key's current data file, or null
lease.release()  -> gives up the claim; the last one frees a retired file
```

A leased file is in one of two states:

| State | Meaning | Counted as |
|---|---|---|
| current | The entry for its key | that entry |
| retired | Replaced, removed, expired or cleared while leased | retired bytes |

A retired file is never served again and cannot be leased again. It is deleted
when its last lease is released. Both states count against `maxBytes`.

### What each operation does to a leased file

| Operation | Effect |
|---|---|
| Eviction | The entry is skipped and is not counted as evictable |
| `put` or download of the key | New file and entry; the old file is retired |
| `remove`, `clear`, expiry | Entry gone at once; the file is retired |
| `close` | Completes; leases stay valid in this isolate |
| Open again, same isolate | Retired files are kept and counted |
| Open under another path (link, junction) | The same |
| Release after `close` | A retired file is deleted |
| Process ends | Leases are gone; the next `open` deletes retired files |

`close` neither waits for leases nor refuses: a forgotten lease would make either
one hang or fail for good. So leases are held in one registry for the isolate,
which outlives the cache and does not depend on how the directory is spelled. It
is kept by data file name, which is unique to one write, and **no file whose name
is leased is deleted**.

When a key's metadata cannot be read at `open`, its data is held: kept and
counted, because any of it may be the entry. A file already known to be retired
is the exception. It stays retired, is counted as such and not as held, and is
deleted on release.

A copy of a cache directory has the same names. Using copies in the same isolate
is not supported: bytes may be miscounted against `maxBytes`, and a copied file
may stay on disk until a later open. Nothing leased is deleted.

A forgotten lease keeps its bytes until the process ends, and can make writes
answer `full`. There are no timers or finalizers: releasing a file because the
lease object was collected would delete a file a player may still have open.

### Locks

Order: `TieredCache` key lock, `_space`, disk key lock. The registry is only
touched synchronously and needs no lock.

- A lease is taken under the disk key lock, with nothing awaited between finding
  the entry and recording the claim. Eviction, removal and replacement of that
  key hold the same lock, so each runs wholly before (no file to lease) or
  wholly after (they see the claim).
- Taking a lease does not wait for `_space`, so it is not held up by writes or
  evictions of other keys.
- Release is synchronous bookkeeping followed, for a retired file, by one
  delete. It takes no lock: nothing else refers to a retired file.

**Limit:** an entry leased or removed while leased *during* an eviction can
leave that eviction short. Entries already evicted stay gone and the write is
answered `full`. The leased file itself is safe.

### Scope

Protection is logical and local to one isolate. It does not stop another
process, another isolate or the application from deleting the file, and after
`close` another process that opens the directory will delete retired files. On
Linux, macOS, Android and iOS file locks belong to the process, so another
isolate could open the directory even before `close`; several isolates are not
supported. On
Windows an open file cannot be deleted anyway; on Linux, macOS, Android and iOS
it can, and only the lease prevents it.

### Not yet validated

- **`.data` extension.** A leased file keeps its internal name,
  `<hash>-<random>.data`, whatever it holds. Players and libraries that choose a
  decoder by extension may refuse it. No player has been tried.
- **Android, iOS, macOS and Linux.** Nothing has been run there. Each needs the
  test suite, a check that an open leased file survives eviction, removal and
  reopening, and a check that the intended players open a `.data` file. Windows
  refuses to delete an open file, so its results cannot stand in for the others.

## Public API

- The key is the URL unless `key` is given. A key identifies content: callers
  sharing one share a download, made with the first caller's URL and headers.
- An empty response is an error. As a value it would remove an older entry.
- `getOrFetch` returns content even if it cannot be cached; `isCached` says so.
  A disk failure comes back in `storageError`. `prefetch` throws it, having
  nothing else to show.
- `removeExpired` removes stale entries from both layers without stopping
  downloads.
- `close` fails waiting callers, aborts their requests, closes connections and
  lets earlier storage calls finish.
- `acquireFile` returns a lease, or null if disk has no fresh entry. It never
  downloads. Memory may still hold content that has no file; `prefetch` writes
  such content back.
- `withFile` releases for the caller, including when the action throws.

## Open points

- Downloading straight to a leased file (`acquireOrFetchFile`), including what it
  returns when the content cannot be stored.
- Data files end in `.data`. Some players choose a decoder by extension.
