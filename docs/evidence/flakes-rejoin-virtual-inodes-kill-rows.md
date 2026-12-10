# Flakes batch 2: `awaitRecovered` `.free` race, `virtual_inodes` partial `FORGET`, mid-SMO C13 orphans, and unsupervised hot-dir ack point

## Why
Four remaining `docs/gates/flakes.md` rows had distinct root causes traced from `.gate-train/` logs and code:
1. **`smoke: A LIVE MEMBER EVICTED WITH UN-LANDED STATE FAIL-STOPS`** (`local-21500b72:3105-3110`):
   - Under load, `own/g`'s un-landed 64 KiB started flushing/minting a data block before `judgeUnlanded` ran, so `w.holdsInflight()` (`"a data block minted and not yet published"`) fired before `h.unlanded()` (`"write-side custody on 1 ino(s)"`). Both name the same un-landed data of `own/g`, while `smoke.zig:8142` asserted only the second literal string.
   - Code inspection of `awaitRecovered` (`src/meta/sym/joined.zig:2124`) beside it uncovered a real product race: for any evicted member holding no `alloc_lease:`, A's second death-ledger poll runs `recovery.releaseRecovered` (`recovery.zig:486`), transitioning the page `.recovered → .free` while preserving `identity`, `term`, `head_hint`, and `ledger_tail_seq == ring.head`. `awaitRecovered` checked only `p.state == .recovered`, so it treated that `.free` page as `.pending(.free)` and spun the full 48 s `T_park_max` — causing false fail-stops on clean idle re-joins as well.
2. **`smoke: 32 CONCURRENT READERS OF .stats UNDER A CREATE STORM`** (`local-c84b5fc3`):
   - `kv_fs.zig:3614-3615` gated `virtuals.forget(a.ino)` on `open_table`'s `a.evicted` flag, and `virtual_inodes.Registry.forget` zeroed `g.kernel` wholesale. Under concurrent shared `.stats` lookups, a leader's `FUSE_FORGET(ino, 1)` arriving before a waiter reached `lifecycle.noteEntry` (`opens.noteLookup`) saw `opens.nlookup: 1 → 0` (`evicted = true`) and wiped every waiter's `g.kernel` pin at once, risking premature eviction (`ESTALE`).
   - `VirtualSource.build` also offloads onto `SqzIo.runBlocking`, whose completion wake is covered by `TaskState.wake`'s store-buffer drain (`docs/evidence/task-state-wake-store-buffer.md`).
3. **`smoke: THE KILL ROWS (a)` (`dead_appender_orphans` = 1)** (`local-a6e0c10f:1793`):
   - `orphanImagesFn` (`volume_bind.zig:1031`) inspects metadata B-tree node extents (`node.residueStampedBy`), not data blocks. `smoReplace` (`smo.zig:22-27`, P1–P4 / P5) writes and barriers freshly stamped CoW B-tree node extents BEFORE journaling the pointer/alloc record (and parks replaced nodes before returning them). A `kill -9` mid-`tar` legitimately catches 1 in-flight SMO node extent; recovery step 7c detects it as C13 (`dead_appender_orphans = 1`), floors `be.seq`, and reclaims it with 0 leaks (`fsck --offline --scrub` 0 findings).
4. **`smoke: THE SHARED HOT DIRECTORY ACROSS DAEMONS` (phase 4)** (`local-c418023e:2948`):
   - `b` and `c` were spawned unsupervised (`c.spawn(&.{})`) with default `SQUEEZEFS_META_ACK_POINT=apply` (`mount.zig:1237`: 50 ms flush-window exposure without `--supervise`). While `xv_step` barriers remote creates (`ops.zig:1365`), `storm_c3` creates directly into C's own 21 local stripes, so `kill -9 C` could drop a local create that had acked at RAM apply and been counted in `nc3` before its O_DIRECT journal write landed.

## What changed
- **`src/meta/sym/membership/recovery.zig`, `src/meta/sym/joined.zig`, `src/meta/sym/membership/volume_bind.zig`**:
  - `releaseRecovered` now preserves `freed.recovered_by_term = p.recovered_by_term`.
  - Added pure `JoinedSet.classifyRecoveredPage`, used by `awaitRecovered`, accepting `.free` carrying `p.identity.eql(self_identity) and p.term == self_term` as `.recovered` immediately (while still returning `.foreign` for clean leaves whose identity is `.none` and `.pending` for other incarnations); added unit test in `joined.zig` and end-to-end assertions in `volume_bind.zig`.
  - `recoverRegion` step 7c logs reclaimed C13 orphan metadata node extents (`log.info`).
- **`src/fuse/handler/virtual_inodes.zig`, `src/fuse/handler/kv_fs.zig`**:
  - Changed `Registry.forget(ino, nlookup)` to subtract `@min(nlookup, g.kernel)` on every `FUSE_FORGET` for a virtual ino (`kv_fs.forget` routes virtual inos before `if (!a.evicted) return;`). Updated tests and pinned partial `FORGET` survival past ring eviction.
- **`src/cli/smoke.zig`**:
  - `A LIVE MEMBER EVICTED WITH UN-LANDED STATE FAIL-STOPS`: accepts either un-landed data reason for `own/g` (`write-side custody on 1 ino(s)` or `a data block minted and not yet published`).
  - `THE KILL ROWS (a)`: bounds mid-`tar` in-flight SMO C13 orphans (`<= 4`, printing the count, `fsck` 0 findings) and pins `dead_appender_orphans == 0` on the quiet 1-file kill row.
  - `THE SHARED HOT DIRECTORY ACROSS DAEMONS`: spawns unsupervised `b` and `c` with `SQUEEZEFS_META_ACK_POINT=landing`.
- **`src/main.zig`, `src/ops/nvmet/fidelity.zig`** (caught by Gate #1 on `pr5 F8`):
  - Switched `stdout_writer` and `stderr_writer` from positional `std.Io.File.Writer.init` (`pwrite` at offset `0`) to `.initStreaming` (streaming `write(2)` respecting the kernel fd offset). Once `6824140c` removed the leading `O_DIRECT` info line, flushing `stderr_writer` had overwritten bytes `0..151` of `std.log` output in redirected log files (erasing `no META_PR_ALL_REGISTRANTS` in `pr5 F8`).

## Verification
- Venue: stock Linux `7.4.0-rc5-1-mainline-sqz-rc` with rebuilt `fuse.ko` abort-gap fix (`docs/evidence/k74-fuse-uring-abort-gap.md`), Zig 0.17.0.
- Unit tests (`virtual_inodes`, `classifyRecoveredPage`, `meta.sym.membership.volume_bind`, `exec.task_state`, `fuse.transport.session`): all pass.
- Targeted smoke rows (`UN-LANDED STATE FAIL-STOPS`, `THE KILL ROWS (a)`, `32 CONCURRENT READERS` — 4,417 reads, 0 failed, `THE SHARED HOT DIRECTORY ACROSS DAEMONS` — 120,953 entries, 0 findings) and `nvmet-smoke -Dnvmet-filter="pr5 F8"`: all pass.
- Full venue gate (`zig build gate --summary all`): **75/75 steps succeeded; 3,950/4,184 tests passed (234 skipped)** in 25m30s (`rails` 31/31, `pjdfstest` 7,968 tests 0 failures, `bench-smoke` 42/42, `shim-smoke` 45/45, `nvmet-smoke` 91 pass / 3 skip).
