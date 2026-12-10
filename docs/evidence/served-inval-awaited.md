# Awaited holder page invalidation & client attr invalidation (`A FILE ANOTHER MEMBER DELETED ANSWERS ESTALE`, `RING APPENDS ACROSS TWO MEMBERS LOSE NOTHING`)

## Why
Two `docs/gates/flakes.md` rows raced kernel cache invalidation against an immediate local read/stat:
1. **`smoke: A FILE ANOTHER MEMBER DELETED ANSWERS ESTALE` (phase `"B unlinked, open on A"`)**: SqueezeFS negotiates `FUSE_EXPLICIT_INVAL_DATA` (not `FUSE_AUTO_INVAL_DATA`), so only `FUSE_NOTIFY_INVAL_INODE(ino, 0, 0)` evicts cached pages. When peer B wrote `d/g` via holder A's `RecordShipService`, `ServedSink.noteServed` / `noteServedData` queued `FUSE_NOTIFY_INVAL_INODE(ino, 0, 0)` fire-and-forget on `io-wq` (`Sideband.notify(..., sleeps = true)`) and replied to B immediately. A's immediate buffered `pread` then hit A's stale kernel page cache before `io-wq` finished `fuse_reverse_inval_inode`.
2. **`shim smoke: RING APPENDS ACROSS TWO MEMBERS LOSE NOTHING`**: In round 2, B cached `own/f`'s size in its kernel attr cache, A appended `a-line-2\n` and sent `token_recall` to B, and B's `KernelInvalidator.noteRecalled` queued `FUSE_NOTIFY_INVAL_INODE(ino, 0, 0)` fire-and-forget on `io-wq` and immediately acked the recall. B's subsequent `stat -c %s own/f` read the stale size before `io-wq` ran and `dd seek=$n` overwrote `a-line-2\n`.

## What changed
- **`src/fuse/transport/session.zig`**:
  - Added `SbCell.in_flight` and `Sideband.exited` so `Sideband.finish()` cancels and completes any surviving in-flight write SQEs with `-ENOTCONN` and wakes any awaited caller (`Sideband.awaitCell`, `Sideband.takeCellUntilStop`).
  - Added `Sideband.notifyAwaited` and `Session.notifyInvalInodeAwaited` (`off < 0` on a reserved non-sleeping cell; `off >= 0` on a shared cell via `io-wq`, awaited until completion; `-ENOENT` counted as `notify_enoent` and treated as success since the inode is not cached in the kernel).
  - Exposed `Session.servedNotifySeam()` for the holder's `RecordShipService` (which holds no local inode/layout locks and never blocks on local FUSE reads, so awaiting `io-wq` page eviction is deadlock-free).
  - Updated `Session.tokenNotifySeam()`'s `notifyInvalInodeFn` to synchronously call `Sideband.notifyNbAwaitedOutcome(ino, -1, 0)` first (reserved non-sleeping cell, takes no folio lock or `i_rwsem` — 100% deadlock-free even while a local FUSE read holds a folio lock), and then issue `off >= 0` page eviction asynchronously on `io-wq` (skipping it when `(-1, 0)` already answered `-ENOENT`).
  - Added unit test `sideband notifyAwaited` verifying both normal `IOSQE_ASYNC` completion and teardown abort (`finish()` waking an in-flight blocked write with `error.QueueFull`).
- **`src/cli/mount.zig`**:
  - Wired `wp.record_svc.sink.kernel` to `session.servedNotifySeam()`.

## Verification
- Kernel: stock Linux `7.4.0-rc5-1-mainline-sqz-rc` with the rebuilt `fuse.ko` abort-gap fix (`docs/evidence/k74-fuse-uring-abort-gap.md`), Zig 0.17.0.
- `scripts/venue test "fuse.transport.session"`: pass (including `sideband notifyAwaited`).
- `scripts/venue 'zig build fmt rails'`: pass.
- `shim-smoke -Dshim-filter="RING APPENDS ACROSS TWO MEMBERS LOSE NOTHING"`: 5/5 pass.
- `smoke -Dtest-filter="A FILE ANOTHER MEMBER DELETED ANSWERS ESTALE"`: 5/5 pass.
