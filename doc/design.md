# Design rules

These bind the later phases. Only the building blocks exist so far.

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

## Open points

- What `acquireFile` returns for rule 3, where nothing was stored. Proposed: a
  lease on the temporary file, deleted on release. Decide in Phase 7.
- How leases left over from a crash are cleaned up. Proposed: delete files with
  no metadata on `open`. Decide in Phase 4.

## Disk layout (proposed, Phase 4)

A metadata file per key, named by the SHA-256 of the key, pointing to a data
file with a unique name. Both are written to temporary files and renamed. The
metadata rename is the commit.
