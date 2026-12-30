# mediastash

A media cache engine for Dart and Flutter.

> **Under development. It does not cache anything yet** and is not published.

## Goals

- Memory and disk caching with limits in bytes, LRU eviction and expiry.
- One download for many callers asking for the same thing.
- Limited concurrency, timeouts, retries and cancellation.
- Removal that an older, slower download cannot undo.

It will not include widgets, HLS streaming, resumed downloads, HTTP
`Cache-Control` handling or web support in 1.0.

## Available now

```dart
import 'package:mediastash/mediastash.dart';

final config = CacheConfig(
  maxDiskBytes: 200 * 1024 * 1024,
  ttl: const Duration(days: 3),
);
```

`CacheStats` and the `CacheException` types are also defined.

## Planned use

**This API does not exist yet** and may change.

```dart
final cache = await MediaCache.open(directory: directory, config: config);

final lease = await cache.acquireFile(url);
try {
  await use(lease.file);
} finally {
  await lease.release();
}

await cache.close();
```

Release a lease in `finally`. A leased file is never evicted, so a lease that
is not released keeps its space for as long as the cache is open.

The rules for cancellation and removal are in
[doc/design.md](doc/design.md).

## Licence

MIT. See [LICENSE](LICENSE).
