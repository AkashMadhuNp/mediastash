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
3. When the last caller cancels, the request is aborted, its temporary file is
   deleted, its slot is freed, and it stops being joinable at once. A later
   call starts a new download.
4. If the whole body has already arrived, the commit finishes and the entry is
   stored. The cancelled caller still gets the exception.
5. A token cancelled before the call makes it fail at once, with no lookup and
   no request.
6. One token may cover several calls. Cancelling twice, or after a future has
   completed, does nothing.
7. A cancelled `acquireFile` never creates a lease, so there is nothing to
   release.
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
- **Returned files.** A file from `lookup` can be replaced or removed by a later
  call, or evicted. Leases (Phase 7b) address this.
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
| Any other status, including 204 and 206 | `CacheHttpException` | No |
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
- `acquireFile` is not offered yet. Without leases a returned file could be
  deleted while in use.

## Open points

- What `acquireFile` returns for removal rule 3, where nothing was stored. The
  disk cache currently deletes the temporary file. Decide in Phase 7.
- Rule 5 of "Removal" and rule 7 of "Cancellation" concern leases, which do not
  exist yet.
