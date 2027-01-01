## 0.1.0-dev.1

Unreleased.

- `MediaCache`: `open`, `getOrFetch`, `prefetch`, `getBytes`, `put`, `remove`,
  `clear`, `removeExpired`, `stats` and `close`.
- Memory and disk caching with size limits and expiry.
- Disk eviction, stale entries first and then the least recently used, with
  recency kept across restarts and counted in `CacheStats.diskEvictions`.
- File leases: `acquireFile` and `withFile`. A leased file is not deleted by
  eviction, replacement, removal or clearing until it is released.
- HTTP downloading with shared requests, a concurrency limit, timeouts,
  retries, a size limit and cancellation with `CancelToken`.
- Download tasks: `download` returns a `DownloadTask` with state, progress and
  cancellation.
- `CacheConfig`, `CacheStats` and the `CacheException` types.
- Interrupted and cancelled downloads resume with HTTP range requests, also
  after a restart, for content of 64 KiB or more with a strong validator.
- Changed by that: unfinished downloads take from `maxDiskBytes` and can cause
  eviction, and a retry goes on from the bytes received instead of from zero.
- Fixed: `close` while a request was still connecting could raise an unhandled
  `SocketException` or `HandshakeException`, if the request had been started in
  another error zone.
- Changed by that fix: errors `dart:io` cannot give to any request, and
  zone-scoped socket or proxy overrides, now belong to the zone that opened the
  cache, not the one that started the download.
