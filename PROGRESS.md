# Progress

## Status (30 Dec 2026)

Phase 6 is implemented and awaiting review: `MediaCache` caches and downloads.
Phase 5 is committed locally and not pushed.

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
- `acquireFile` waits for leases in Phase 7.

## Test results (30 Dec 2026, Windows)

| Check | Dart 3.10.8 | Dart 3.5.0 |
|---|---|---|
| `dart analyze` | no issues | no issues |
| `dart test` | 269 passed, none skipped | 269 passed |
| `dart format` | applied | no changes needed |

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

## Known limitations

- Files of cached content cannot be opened directly yet.
- A download is held in memory.
- Compressed responses are refused, `Cache-Control` is ignored, and there is no
  total download time limit.
- Connection timeout is covered by `responseTimeout` and not tested on its own.
- Real HTTPS servers, proxies and mobile platforms are not tested.
- No disk eviction: a full disk cache refuses new content.
- Disk access times are not recorded yet.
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

## Remaining tasks

- Phase 7: disk eviction, expiry, leases.
- Phase 8: invalidation and close races.
- Phase 9: stress tests and benchmarks.
- Phase 10: example app and documentation.
- Phase 11: publishing: add `repository`, remove `publish_to`, confirm the name.
