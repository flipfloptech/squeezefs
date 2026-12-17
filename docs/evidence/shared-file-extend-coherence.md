# Shared-file coherence & multi-MDT cluster fixes (3-node Slurm IO500 / IOR-hard)

Live 3-node IO500 (`4 ranks/node × 3 nodes = 12 ranks`, 2 MDT + 2 OST NVMe-oF TCP in Incus project `sqz-slurm`) and 3-node `ior-hard` (`-t 47008 -b 47008 -s 200 -C -Q 1 -e -w -r -R`) surfaced nine cluster defects across shared-file extending writes, foreign block-device writes, multi-MDT token recall/membership, and cross-node create/handover paths.

## Root causes & fixes

1. **Served RPCs bypassed Level-1 `op_guard`** (`src/fuse/handler/kv_fs.zig`, `src/cli/mount.zig`):
   - `servedWrite`, `servedTruncateAs`, and `servedStaleClaim` ran without Level-1 `op_guard`, racing local extending writes' `old_size` read → `zeroExtension` → `parkWriteTimes` and zeroing in-flight bytes at 4 KiB boundaries.
   - Wired `op_guards`, `op_probe`, `op_shared_enabled`, and `opens` into `KvFs`; acquired Level-1 `op_guard` on all three served paths.
2. **Foreign promotion blind overwrite & C2/C8/pack leak** (`src/wire/verbs.zig`, `src/meta/sym/xv/record_ship.zig`, `src/data/plane.zig`, `src/meta/sym/wire_plane.zig`, `src/fuse/handler/kv_fs.zig`):
   - Concurrent foreign `promoteToStriped` overwrote active striped/staged/resized layouts at the holder.
   - Bumped `META_SHIP_SCHEMA` 4→5, added `RECORD_SHIP_PUBLISH_PROMOTE` and `RecordShipReplyKind.conflict`, bracketed `.publish_layout` under `(1) op_guard` + `(3.7) layout_lock`, rejected conflicting promotions via `promoteLayoutConflicts`, and fell back to `shipForeignWrite`.
3. **`servedMergeBlocks` races** (`src/data/plane.zig`, `src/data/write_seams.zig`, `src/data/write_admit.zig`):
   - Acquired Level-1 exclusive `op_guard` in `servedMergeBlocks`, rejected `expected_write_epoch == 0` on sub-block merges, bumped `writeEpoch`, and tracked `foreign_reach` (`zeroCovered`) so `zeroExtension` never zeroes freshly merged foreign bytes before `shipSizeClaim`.
4. **Foreign in-place NVMe-oF overwrites & `.shared` foreign `op_guard` / `BlockConflict` drop** (`src/data/write_admit.zig`, `src/data/plane.zig`, `src/data/accumulate.zig`, `src/meta/sym/wire_plane.zig`, `src/fuse/handler/kv_fs.zig`, `src/cli/mount.zig`):
   - `WritePath.uploadDeps`/`patchDeps` left `CustodyProbe.sole_owner = null`, allowing foreign nodes to run W1 `tryPatch`, W2 `foldInPlaceLocked`, and §AK/§AJ.7 in-place drains directly onto NVMe-oF blocks they had previously allocated — bypassing the holder's Level-3 lock, `merge_blocks`, and token recall (observed live: >700 foreign in-place drains/folds on `node2`/`node3`, causing ~1-in-35 `ior-hard` 11-error read mismatches).
   - Wired `MapSeam.isForeign` → `DataPlane.ForeignLayout.isForeign` → `WirePlane.divert.isForeign`: `soleOwnerCheck` now declines `.foreign_custody` on all in-place arms, `DataPlane.sharedProbe` declines foreign files so local foreign writers serialize on exclusive `op_guard`, `accumulate.zig` keeps superseded entries parked on `BlockConflict`, `kv_fs.zig` refreshes `CONTENDED_TTL_NS` on `shipForeignWrite` and refuses to ack discarded or still-parked foreign custody, and `mount.zig:grantPending` checks `hasWriteCustody` for size-neutral writes in the grant Dekker window.
5. **`join_ladder.zig` `u8 * 16` overflow on rejoin** (`src/meta/sym/membership/join_ladder.zig`):
   - Widened `ring_segments.len` / `n_grant` offset arithmetic in `packJoinTails` to `usize`.
6. **Multi-MDT `liveOnEveryJoined` / `evictedOnEveryJoined` term mismatch** (`src/meta/sym/joined.zig`):
   - Checked peer volumes using `self`'s appender term instead of each peer volume's own `(appender_id, writer_id, node_token, term)`, causing false self-fencing on 2-MDT joiners whose volumes had diverged terms. Added `peerSelfView`.
7. **Multi-MDT `Holder.recallAndWait` dropped recalls & `serveGrant` post-`buildPage` race** (`src/meta/sym/tokens/token_table.zig`):
   - Multi-MDT conveyors sharing one `Holder` appended objects onto an already-copied `Client.frame`, stranding stale cached tokens across nodes (`mdtest-hard-read` missed 110/6000 files on `node1`).
   - Replaced `Client.frame: ?Frame` with `Client.frames` (one immutable frame per pass per client + waiting on `already_outstanding`), added `Grant.recall_gen` / `grantUnrecalledLocked` in `serveGrant`, and made `last_ack_ns` atomic.
8. **`KvFs.shipSizeClaim` spun `SlotMoved` after foreign→local handover** (`src/fuse/handler/kv_fs.zig`):
   - When a slot moved to this mount before `shipSizeClaim` (`write_landed`), `shipRecord` returned `SlotMoved` for 90 s until EIO (`partial write(), 128 of 47008 bytes`). Added `applyLandedSizeClaimLocal`.
9. **Cross-node `FUSE_CREATE` without `O_EXCL` returned `EEXIST`** (`src/fuse/handler/kv_fs.zig`):
   - When two nodes raced `open(path, O_CREAT|O_RDWR)` without `O_EXCL`, the loser failed `EEXIST`. `create` now opens (and truncates if `O_TRUNC`) the existing regular file, still failing `EEXIST` on `O_EXCL` and `EISDIR` on directories.

## Verification

- **Red-first unit tests (all verified RED → GREEN):**
  - `kv_fs`: `servedWrite acquires level-1 op_guard`, `servedTruncateAs acquires level-1 exclusive op_guard`, `shipSizeClaim applies write_landed locally`, `create with O_CREAT (without O_EXCL)`.
  - `data`: `promoteLayoutConflicts`, `zeroExtension skips bytes`, `foreign-slot files decline all in-place write arms`, `sharedProbe declines foreign-slot files`, `BlockConflict on a superseded upload`.
  - `meta.sym`: `serveJoin packs`, `liveOnEveryJoined and evictedOnEveryJoined`, `never drops a recall onto an already-copied frame`, `serveGrant re-reads when a full recall`.
- **Static checks & targeted suites:** `zig build fmt`, `zig build rails`, and full unit suites (`data.write_admit`, `data.accumulate`, `data.plane`, `fuse.handler.kv_fs`, `meta.sym.tokens`, `meta.sym.joined`, `meta.sym.membership`, `meta.sym.xv`) all PASS.
- **Multi-host smoke (`scripts/venue zig build smoke`):** new 3-host `IOR-HARD` (12 writers × 20 segs × 47,008 B from 0 B, RED before with C2/C8 + `pack_release_untracked_noops`, GREEN after with 0 findings), `CONCURRENT MULTI-HOST SHARED-FILE WRITES`, `FOREIGN_CLAIM_HOLD`, `THE TWO-DAEMON MATRIX`, and `BLOCK-MAP` all PASS (37 s).
- **Live 3-node Slurm cluster (2 MDT + 2 OST, NVMe-oF TCP):**
  - **10/10** consecutive 3-node 12-rank 200-segment `ior-hard` runs: **0 read mismatches**, **0 `EEXIST`**, ~10.1–11.6 s write / 0.22–0.43 s read, **0 tripwires**, **0 lock-order inversions**.
  - **Full 3-node 12-rank IO500 (`--stonewall 5`):** every phase (`ior-easy`, `mdtest-easy`, `ior-hard`, `mdtest-hard`, `find`, `ior-rnd4K-easy-read`) **0 errors**, **0 read mismatches**, **0 missing files**, **0 record refusals**, **0 unresolved slot moves**.
  - Two pre-existing unrelated observations noted for separate follow-up: `node2` logged a transient in-memory `tree 0 slot 97 child-seq=256` during live distributed online fsck (disk verified clean after unmount/remount on `node1`), and `mdtest-easy-delete` occasionally triggered slow `FUSE_NOTIFY_INVAL_ENTRY` recall contention under heavy multi-node unlink.
