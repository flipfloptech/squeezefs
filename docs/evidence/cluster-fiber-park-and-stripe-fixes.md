# Cluster fiber-park, warm-ladder try-only, stripe migration & contended-write fixes (3-node Slurm IO500)

Follow-up profiling and root-cause analysis on the live 3-node Slurm cluster (`4 ranks/node × 3 nodes = 12 ranks`, 2 MDT + 2 OST NVMe-oF TCP in Incus project `sqz-slurm`) resolved six performance and correctness defects observed after `shared-file-extend-coherence.md`:

## Root causes & fixes

1. **`WarmLadder.probeWith` / `resolveDirectLeg` parked driven FUSE worker threads on foreign/cold reads** (`src/data/warm_ladder.zig`, `src/data/read_path.zig`, `src/data/kvmap.zig`, `src/data/plane.zig`, `src/meta/sym/wire_plane.zig`, `src/ops/fsck/classes.zig`):
   - `WarmLadder.probeRead` and `directLegFor` run off-fiber on the driven `sqz-fuse-ur*` drain worker thread without setting `node_cache.try_only = true`, and `wire_plane.foreignLayoutOf` / `foreignMapRecordOf` dialed remote token holders directly on that thread. Under `mdtest-hard-read`, `exec_driven_owner_queued_parks` hit 3,795 (`node1`) / 2,163+ (`node3`), `lock_ticked_reregisters` hit 251, `stalest_worker_pass_ms` reached 9.1 s, and `mdtest-hard-read` crawled at 0.165 kIOPS (143.0 s).
   - Set `node_cache.try_only = true` in `probeWith` and `resolveDirectLeg`, added `if (node_cache.try_only and divert.isForeign(ino)) return error.WouldBlock` in `foreignLayoutOf` / `foreignMapRecordOf`, preserved `WouldBlock` cleanly through `kvmap.Error` / `DataPlane.resolveAt` / `kvmapLookup`, and changed `Meta.inline_data` to return `?usize` so try-only misses demote `.miss` to a handler lane fiber instead of zero-filling.
2. **`dialer.Mux.call` blocked cooperative FUSE lanes in raw kernel futex & `SharedLink` aliased a thread-local `ReplyBuf`** (`src/wire/dialer.zig`, `src/exec/fiber.zig`, `src/exec/lane.zig`, `src/meta/sym/joined.zig`, `src/wire/tcp_e2e_linux.zig`):
   - `Mux.call` called raw `futex.waitTimeout` / `futex.wait` (and `Mux.poison` called raw `futex.wakeAll`), freezing cooperative `sqz-fuse-ur*` worker threads across remote RPCs and stranding sibling fibers (including self-applied journal windows) for 25–28 s.
   - Switched `Mux.call`, `deliver`, and `poison` to `self.io` (`futex.ioWaitTimeout`, `futexWaitUncancelable`, `futex.ioWake`).
   - Once `Mux.call` yielded cooperatively, two sibling fibers on the same worker thread shared `SharedLink`'s `threadlocal` `PerThread(REPLY_CAP)` buffer, overwriting in-flight `GrantPage` slices (`panic: attempt to unwrap error: Malformed` in `token_cache.fetchOnce`). Added lazily-mapped per-fiber `Fiber.wire_reply_buf` (trimmed with `MADV_DONTNEED` on `Lane.trimIdleStacks`, freed in `Lane.deinit`), falling back to `PerThread(REPLY_CAP)` off a lane.
3. **Contended foreign sub-block writes fetched a fresh token before shortcutting to `shipForeignWrite`** (`src/fuse/handler/kv_fs.zig`):
   - `writeArm` checked `isContendedForeign` only inside `writeStriped` after `layoutKindView` / `readLayout`, triggering thousands of grant/recall + `landForGrant` NVMe-oF flushes per `ior-hard` run (10 MiB/s). Moved the contended foreign sub-block `shipForeignWrite` shortcut ahead of `(3.7)` `layout_lock` and `layoutKindView`/`readLayout`.
4. **Striped-directory `migrateOne` resurrected unlinked dentries** (`src/meta/sym/xv/stripe.zig`, `src/meta/sym/xv/two_holders.zig`):
   - `migrateOne` acquired `(D, name)` and `(stripe, name)` guards without revalidating that `(D, name)` still existed with `rec.child` (nor revalidating `stripe` for a concurrent LWW winner), causing `planMigrateOne` (`InsertDentry(stripe)` before `RemoveDentry(D)`) to resurrect unlinked files as `[C10]` dangling dentries (`fuse_dentry_without_inode`, `rmdir ENOTEMPTY`, directory `nlink` underflow). Revalidated both `map.dir` and `stripe` under guards.
5. **Stale clean cached recycled extent looped 256× on `child.node_seq != iv.childSeq()`** (`src/meta/node_cache.zig`, `src/meta/tree.zig`):
   - `NodeCache.loadForSlot` ignored `slot` on cache hits and `tree.descend` retried 256× without evicting a stale clean `CachedNode` from a recycled extent (`node2` `tree 0 slot 97 child-seq=256`, `RetryBudgetExhausted`, false online fsck `[C1] torn`). Added `NodeCache.evictIfClean`, slot-mismatch check in `loadForSlot`, and clean eviction on `attempt >= 1` in `tree.descend`.
6. **Non-empty foreign `promoteToStriped` lacked `write_epoch` CAS & `SHIP_WRITE_MAX` exceeded `CONTROL_CAP`** (`src/wire/verbs.zig`, `src/meta/sym/xv/record_ship.zig`, `src/meta/sym/wire_plane.zig`, `src/data/plane.zig`, `src/fuse/handler/kv_fs.zig`):
   - Caught by the multi-host `IOR-HARD` smoke test (`FAIL A s=0 r=1 abs=[47008..94013) zeros=47005`): `promoteLayoutConflicts` allowed a foreign promotion when `prev.kind` was `.packed_`/`.inline_` and `prev.size == new.size`, so a foreign node copying an older tenant into `ownBlock` could clobber a holder's size-neutral rewrite + repack at the same size.
   - Carried `expected_write_epoch` on `RECORD_SHIP_PUBLISH_PROMOTE`, bumped `writeEpoch` on `writeInline` / `writeStaged` / `promoteStaged`, and required matching non-zero `write_epoch` in `promoteLayoutConflicts` when `p.size > 0` (preserving uncontended foreign inline promotions per charter §5.5 while rejecting stale-token races).
   - Fixed `SHIP_WRITE_MAX` from `1 << 20` (which overflowed `frame.CONTROL_CAP = 1 << 20` once the 24 B `ShipWriteHead` was added, poisoning TCP sessions on 1 MiB `shipForeignWrite` calls) to `frame.CONTROL_CAP - @sizeOf(ShipWriteHead) - codec.TAIL_ALIGN` with a `comptime` size assertion.

7. **`servedMergeBlocks` mapped transient `SlotBusy` / `Deferred` commits to `error.Io` + `cluster_wire_service_refusals` tripwire** (`src/data/plane.zig`):
   - Caught by full-gate smoke shard `6/16` (`A LIVE MEMBER EVICTED WITH NOTHING UN-LANDED RE-JOINS IN PLACE`): right after A evicted B and recovered B's slot, B re-joined in place and sent `merge_blocks` while A's slot was under the coherence hold / handover (`KvBackend.commit` returning `error.SlotBusy`). `mergeLocked` / `crossing` / `kvmapMerge` / `barrierSweep` logged `log.err` and collapsed `SlotBusy`/`Deferred` into `error.Transient`, which `servedMergeBlocks` turned into `error.Io` and 24 `cluster_wire_service_refusals` tripwires.
   - Preserved `SlotBusy` and `Deferred` through `MergeLockedError` without `log.err`, mapping `SlotBusy` → `error.SlotMoved` (matching `record_ship.zig` decision 0003 §CQ so the caller refreshes its holder cache and retries cleanly) and `Deferred` → `error.Deferred` in `mapServedMergeError`.

## Verification & Before/After Numbers (3-node 12-rank Slurm IO500, `--stonewall 5`)

- **Red-first unit tests (all verified RED → GREEN):**
  - `data.warm_ladder`: `WarmLadder.probe and resolveDirectLeg set node_cache.try_only` (plus inline-miss demotion).
  - `meta.sym.wire_plane`: `foreignLayoutOf and foreignMapRecordOf refuse WouldBlock without dialing under node_cache.try_only`.
  - `wire.tcp_e2e_linux`: `Mux.call parks only its fiber`, `Mux.poison wakes a parked cooperative fiber immediately`.
  - `meta.sym.joined`: `SharedLink.call gives each cooperative fiber on the same lane its own reply buffer`.
  - `fuse.handler.kv_fs`: `contended foreign sub-block write shortcuts to shipForeignWrite before layoutKindView/readLayout`.
  - `meta.sym.xv.two_holders`: `stripe migrateOne revalidates under guards`.
  - `meta.tree`: `descend evicts a stale clean cached child node`.
  - `data.plane`: `servedMergeBlocks maps SlotBusy and Deferred commits to SlotMoved/Deferred instead of Io tripwire`.
- **Static checks & targeted suites:** `zig build fmt`, `zig build rails`, unit suites (`exec.lane`, `wire`, `meta.sym.joined`, `meta.sym.xv`, `meta.tree`, `data.warm_ladder`, `fuse.handler.kv_fs`), and multi-host smoke rows (`IOR-HARD`, `THE SHARED HOT DIRECTORY ACROSS DAEMONS`, `THE TWO-DAEMON MATRIX`) all PASS.
- **Live 3-node Slurm cluster (2 MDT + 2 OST, NVMe-oF TCP):**
  - Standalone 3-node `ior-hard` (200 segs × 3): **39.3–51.0 MiB/s** write (2.1–2.7 s vs 10.0 MiB/s / 10.5 s before — **4.8–5.1× faster**), 257–371 MiB/s read, **0 read mismatches**.
  - Standalone 3-node `mdtest -n 500 -F -C -T -r` (6,000 files): **442 creates/s, 58.2k stats/s, 378.6 removals/s** (vs 79 removals/s / 77 s before — **4.8× faster**), `exit=0`, `rm -rf exit=0`, **0 dangling dentries**.
  - Full 3-node 12-rank IO500 (`blockSize=256m`, `segmentCount=4000`, `mdtest-easy n=40000`, `mdtest-hard n=10000`, `stonewall=5`):

| Phase / Metric | Before (`slurm-5`) | After (`job 84`) | Change |
|---|---:|---:|---:|
| `ior-easy-write` | 1.232 GiB/s (2.47 s) | **2.794 GiB/s** (1.60 s) | **2.27×** |
| `ior-hard-write` | 0.0094 GiB/s (16.82 s) | **0.0548 GiB/s** (25.88 s) | **5.83×** |
| `mdtest-hard-read` | 0.204 kIOPS (114.60 s) | **7.611 kIOPS** (4.13 s) | **37.4×** (46× vs pre-fix Job 83) |
| `find` | 5.877 kIOPS (4.88 s) | **9.273 kIOPS** (6.13 s) | **1.58×** |
| `mdtest-easy-delete` | 0.498 kIOPS | **0.559 kIOPS** | **1.12×** |
| **IO500 Bandwidth / IOPS / TOTAL** | 0.318 GiB/s / 1.526 kIOPS / 0.697 | **0.478 GiB/s / 2.280 kIOPS / 1.044** | **+50% TOTAL** |
| `fuse_op_watchdog_overdue` (`node1..3`) | 12–18+ | **0 / 0 / 0** | clean |
| `lock_ticked_reregisters` (`node1..3`) | 198–251 | **0 / 0 / 0** | clean |
| `exec_driven_owner_queued_parks` (`node1..3`) | 2,163–3,795 | **0 / 4 / 3** | −99.9% |
| `invariant_tripwires` / `lock_order_inversions` (`node1..3`) | >100 | **0 / 0 / 0** | clean |
| Online `fsck` new findings | 35+ `[C10]` / `[C1]` | **0 new findings** | clean |
