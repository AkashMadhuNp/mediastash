# Progress

## Status (30 Dec 2026)

Phase 2 is complete. Phase 3 has not started. Nothing is cached yet.

## Completed phases

- Phase 1: architecture approved.
- Phase 2: `pubspec.yaml`, library entry point, `CacheConfig`, `CacheStats`,
  `CacheException` with six subtypes, internal `CacheEntry` and
  `InvalidationTracker`, tests, README, CHANGELOG, MIT licence,
  `doc/design.md`.

## Architecture decisions

- Name `mediastash`, provisional. Free on pub.dev on 30 Dec 2026.
- Pure Dart, MIT, SDK `^3.5.0`.
- `publish_to: none` until publishing preparation.
- `CacheException` is `abstract base`, not `sealed`; subtypes are `final`.
- `CacheConfig` is not `const`, so it can validate in release builds.
- Exception text omits URL query, fragment and user info.
- `http`, `crypto` and `path` are added in the phase that first uses them.
- Cancellation and removal rules are in [doc/design.md](doc/design.md).

## Test results (30 Dec 2026, Windows)

| Check | Dart 3.10.8 | Dart 3.5.0 |
|---|---|---|
| `dart analyze` | no issues | no issues |
| `dart test` | 17 passed | 17 passed |
| `dart format` | applied | no changes needed |

- Dart 3.5.0 resolves `test` 1.26.3 and `lints` 5.0.0.
- `http` 1.7.0, `crypto` 3.0.0, `path` 1.9.1 and `fake_async` 1.3.3 resolve on
  3.5.0 (resolution only).

## Known limitations

- No caching, downloading or eviction yet.
- With the lowest allowed dependency versions (`dart pub downgrade`) on Dart
  3.5.0, analysis passes but the test runner does not compile, because
  `pub_semver` 2.0.0 (a transitive dev dependency) uses `FallThroughError`.
  Raising `test` to 1.26.0 did not help. Users of the package are not affected.
- Not tested on Linux or macOS.
- Two open design points are listed in [doc/design.md](doc/design.md).

## Remaining tasks

- Phase 3: memory cache with LRU and TTL.
- Phase 4: disk cache, atomic writes, recovery.
- Phase 5: fetcher, single-flight, public facade.
- Phase 6: concurrency, timeout, retry, `CancelToken`.
- Phase 7: disk eviction, expiry, leases.
- Phase 8: invalidation and close races.
- Phase 9: stress tests and benchmarks.
- Phase 10: example app and documentation.
- Phase 11: publishing: add `repository`, remove `publish_to`, confirm the name.
