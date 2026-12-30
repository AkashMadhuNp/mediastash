## 0.1.0-dev.1

Unreleased.

- `MediaCache`: `open`, `getOrFetch`, `prefetch`, `getBytes`, `put`, `remove`,
  `clear`, `removeExpired`, `stats` and `close`.
- Memory and disk caching with size limits and expiry.
- HTTP downloading with shared requests, a concurrency limit, timeouts,
  retries, a size limit and cancellation with `CancelToken`.
- `CacheConfig`, `CacheStats` and the `CacheException` types.
