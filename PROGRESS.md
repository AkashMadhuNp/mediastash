# Progress

## Status (31 Dec 2026)

Phases 1 to 8A and 8A.1 (the shutdown fix below) are committed and pushed.
Phase 8B (resumable downloads) followed them.

## Completed phases

- Phase 1: architecture approved.
- Phase 2: `pubspec.yaml`, library entry point, `CacheConfig`, `CacheStats`,
  `CacheException` with six subtypes, internal `CacheEntry` and
  `InvalidationTracker`, tests, README, CHANGELOG, MIT licence,
  `doc/design.md`.
- Phase 3: internal `MemoryCache` (LRU by bytes, expiry, per-entry limit,
  copies on write and read-only views on read), and a fix for `CacheEntry`
  throwing on a very large TTL.
- Phase 4: internal `DiskCache` (streaming writes, metadata commit by rename,
  startup recovery, capacity limit, single-instance lock) and `KeyLock`. Adds
  `crypto` and `path`. Details and limits are in [doc/design.md](doc/design.md).
- Phase 5: internal `TieredCache` (memory over disk, shared loads, invalidation,
  close), and a fix so an empty write answers `empty` on an over-budget disk
  cache.
- Phase 6: public `MediaCache`, internal `Downloader`, `CancelToken`,
  cancellation per caller, `removeExpired`, `maxDownloadBytes` and
  `CacheTooLargeException`.
- Phase 7a: disk eviction (stale first, then least recently used), recency
  saved as file times, and `CacheStats.diskEvictions`.
- Phase 7b: file leases with `acquireFile`, `withFile` and
  `CacheFileLease`; `prefetch` writes content only memory holds back to disk.
- Phase 8A: `download`, `DownloadTask`, `DownloadProgress`
  and `DownloadState`.

## Architecture decisions

- Name `mediastash`, provisional. Free on pub.dev on 30 Dec 2026.
- Pure Dart, MIT, SDK `^3.5.0`.
- `publish_to: none` until publishing preparation.
- `CacheException` is `abstract base`, not `sealed`; subtypes are `final`.
- `CacheConfig` is not `const`, so it can validate in release builds.
- Exception text omits URL query, fragment and user info.
- `crypto` and `path` are the only added dependencies; HTTP uses `dart:io`.
- Cancellation and removal rules are in [doc/design.md](doc/design.md).
- One item may use at most `maxMemoryBytes ~/ 4`, so budgets under 4 bytes
  keep nothing in memory.
- Empty content is not held in memory.
- A TTL ending after the last date `DateTime` can hold means no expiry.
- LRU order comes from map insertion order, so there is no separate policy file.
- Cache keys are never written to disk.
- Disk integrity is checked by size only.
- `maxDiskBytes` covers stored entries and writes in progress.
- Metadata that cannot be read is kept, with its data.
- Disk is the source of truth; memory only holds what disk committed.
- Phase 5 takes a loader callback. Networking is not part of it.
- Downloads are buffered up to `maxDownloadBytes`, not streamed to disk.
- Compressed responses are refused.
- `acquireFile` returns a lease, never a bare file.
- Recency is the data file's modification time, not a metadata field.
- Memory may keep an entry that disk has evicted.
- Entries being written are not evicted.
- A download task is a handle on the existing shared load; progress belongs to
  the load, state and cancellation to the task.
- A task cannot be cancelled once the whole response has arrived, so it ends
  cancelled with no entry of its own, or completed. `getOrFetch` is unchanged.
- A lease is on a data file, not on a key. A leased file that stops being an
  entry is kept until released.
- Leases are held for the whole isolate, keyed by data file name, so that they
  outlive the cache and do not depend on how the directory is spelled.
- `close` does not wait for leases. No timers or finalizers release them.

## Test results (1 Jan 2027, Windows)

| Check | Dart 3.10.8 | Dart 3.5.0 |
|---|---|---|
| `dart analyze` | no issues | no issues |
| `dart test` | 546 passed, none skipped | 546 passed |
| `dart format` | no changes needed | no changes needed |

- Phase 8B final validation, on both versions: the full suite passed 3 times
  (546 tests each time), and the resume, close, download task, tiered cache and
  media cache tests passed 25 times in a row (263 tests each time).
- The last Phase 8B review reproduced two ways to return and store wrong
  content: bytes kept by date joined to an answer with a new `ETag`, and a retry
  writing an earlier try's buffered bytes again. Both are fixed, with regression
  tests. Its randomized stress test is not part of the repository.

- Phase 8B safeguards were also broken on purpose. Some first went unnoticed;
  tests were added until each was caught.
- Dart 3.5.0 resolves `test` 1.26.3 and `lints` 5.0.0.
- In Phase 4, the tests also passed with `crypto` 3.0.0 and `path` 1.9.0.
- Ten safeguards were each broken on purpose in a copy of the source; a test
  failed every time.
- Phase 5: eighteen integration safeguards were broken the same way; a test
  failed every time.
- Final review of Phase 5: a failed `close` now reaches every caller as a
  `CacheStorageException`. Each new test failed with its bug put back.

- Phase 6: safeguards in the downloader, facade and cancellation were broken
  the same way. A test failed each time, except where a second safeguard
  covers the first: the length check behind `dart:io`'s own, and automatic
  decompression behind the `Content-Encoding` check.

- Phase 8A: the new safeguards were broken on purpose in a copy; a test failed
  for each. Independent review found that `result` never completed for a
  listener in another error zone; fixed.
- Phase 7b: 27 lease safeguards were broken the same way. A test failed for 23.
  The other four are a second guard against deleting a leased file, two cleanup
  branches with nothing to observe, and the check for a delete that lost a race,
  which a test cannot force.
  Independent reviews found ways to delete a leased file, to pass the budget and
  to miscount it; those reproduced are fixed.
- Phase 8A.1: fixed an unhandled `SocketException` or `HandshakeException`
  when `close` ran while a request was still connecting and the request had been
  started in another error zone. `dart:io` adds an error handler to a pending
  connection from whichever zone closes the client, so the downloader now
  connects, sends and closes in one zone of its own. Older than Phase 8A.
  Two consequences, both because the zone is that of whoever opened the cache
  rather than whoever started the download. `IOOverrides` for connections and
  the `HttpOverrides` proxy lookup are taken from it. And an error that belongs
  to no request, such as an unexpected response on an idle connection, goes to
  it: a guard around the download no longer catches that, and in a command-line
  program with no guard around `open` it ends the process.
- Phase 8B: resumable downloads with `Range` and `If-Range`, kept in
  `partial/` beside the entries, with no public API change. Rules and failure
  modes are in [doc/design.md](doc/design.md).
- Flushed writes and renames can stall for many seconds on the test machine.
  The tests' hang guard is 30 seconds (`hangLimit`), with a 60 second limit per
  test. It was 5 and 30. Two tests also assumed that file work finishes within a
  few turns of the event queue; they now wait for the state they need.

## Known limitations

- Leases are local to one isolate. They do not stop another process, or another
  isolate, from deleting files; after `close`, another process that opens the
  directory deletes retired ones.
- A forgotten lease keeps its bytes until the process ends.
- Copied cache directories used in the same isolate as their originals are not
  supported: bytes may be miscounted and copied files left until a later open.
- An entry leased or removed while leased during an eviction can leave it short:
  entries already evicted stay gone and the write answers `full`.
- A leased file is named `<hash>-<random>.data` whatever it holds. Players that
  choose a decoder by extension may refuse it. No player has been tried.
- Android, iOS, macOS and Linux all need validation before leases are relied on
  there: the suite, an open leased file through eviction, removal and reopening,
  and the intended players opening a `.data` file.
- Leases on an open file were tested on Windows only, which also refuses to
  delete an open file. Protection on POSIX rests on the same code, untested.
- When two deletes of one file overlap, Windows fails one of them. If the file
  still seems to be there at that moment its bytes stay counted until the next
  write of known length that needs the space.
- A delete that fails with no cache open, followed by the directory being
  renamed and unreadable metadata, leaves the file uncounted until the open
  after. Found by reading the code.
- A download cannot go straight to a leased file.
- A download is held in memory.
- Resuming needs a strong validator, 64 KiB and a server that answers ranges.
  The limits are not configurable.
- Resuming is tested against a scripted local server only, not a real server or
  CDN.
- Kept bytes are checked by size only, and a disk failure while keeping them is
  not reported.
- A download whose size is known reserves it at once, and can evict entries and
  then be cancelled.
- Content being kept is written to disk twice: as it arrives and as the entry.
- Progress is in steps, and restarts from zero when a request cannot resume.
- Compressed responses are refused, `Cache-Control` is ignored, and there is no
  total download time limit.
- Connection timeout is covered by `responseTimeout` and not tested on its own.
- `dart:io` cannot abandon a TLS handshake. If the server never finishes one,
  the socket stays open after a timeout or `close` until the server drops it,
  and can keep a command-line program from exiting.
- Real HTTPS servers, proxies and mobile platforms are not tested.
- A file that cannot be deleted is found only by trying, so a write can evict
  entries and still answer `full`.
- Room is made before content is written, so a write that fails, or whose key
  is removed, can have evicted entries for nothing.
- Follow-up: an entry whose metadata is still being deleted (`remove`,
  `removeExpired`) is not yet counted as space on its way. A write that needs
  room just then can evict entries it did not need to. Found by reading the
  code; not reproduced or tested.
- Content of unknown length evicts nothing; `MediaCache` never writes any.
- Recency is saved in whole seconds and at most once a minute per entry until
  `close`.
- Opening reads the time of every data file; not measured with large caches.
- No power-loss guarantee, size-only integrity checks, and no support for use
  from several isolates.
- The memory budget counts content bytes only, not keys or bookkeeping.
- Stale entries occupy memory until read, evicted or removed by
  `removeExpired()`.
- With the lowest allowed dependency versions (`dart pub downgrade`) on Dart
  3.5.0, analysis passes but the test runner does not compile, because
  `pub_semver` 2.0.0 (a transitive dev dependency) uses `FallThroughError`.
  Raising `test` to 1.26.0 did not help. Users of the package are not affected.
- Not tested on Linux or macOS.
- Open design points are listed in [doc/design.md](doc/design.md).

### Found by the Phase 8B review, not fixed

All come from reading the code. None was reproduced.

- A connection reset on a range request does not lead to a request without
  `Range`, as a timeout or a closed connection does. A server that always resets
  ranges would keep the URL failing until the kept bytes expire or are removed.
- Room is made by dropping unfinished downloads nobody holds even when the write
  then cannot fit.
- Cancelling does not interrupt a space reservation already under way, which
  can still evict entries.
- Theoretical, Windows only: after a failed delete, removal can leave a count
  for a key that a new download already holds, and the disk count stays wrong
  until those bytes are dropped.
- A server that sends an `ETag` with a range but not with the whole content
  costs one extra full download when the bytes were kept by date. The content
  is still correct.
- The review found no deadlock, hang, or open file handle or socket left behind.
  It did not count timers.

## Remaining tasks

- Phase 8: invalidation and close races.
- Phase 9: stress tests and benchmarks.
- Phase 10: example app and documentation.
- Phase 11: publishing: add `repository`, remove `publish_to`, confirm the name.
