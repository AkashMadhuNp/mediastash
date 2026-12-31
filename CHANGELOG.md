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
