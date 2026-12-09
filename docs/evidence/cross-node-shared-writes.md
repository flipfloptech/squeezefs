# Cross-node concurrent shared-file writes (`merge_blocks`, `ship_write`, `ship_fsync`)

## Why
Four multi-client write gaps existed on shared files (ML/AI checkpoints, fintech ledgers, genomics/HPC shared outputs):
1. **Whole-layout blind overwrite**: `DataPlane.shipMerge` shipped an entire inline layout via `record_ship(publish_layout)` and `servedPublishStage` overwrote `prev` wholesale — clobbering concurrent disjoint-block writers and concurrent same-block writers.
2. **No sub-block cross-node coherence**: concurrent sub-4-MiB writes from the holder (A) and foreign peers (B, C) into the same 4 MiB block had neither a CAS nor a holder-serialized fallback, silently losing updates.
3. **Foreign `kvmap` (> ~5.2 GiB) refusal**: `DataPlane.mergeLocked` rejected foreign writes to block-map-tree files (`refuseForeignKvmap`).
4. **Holder W1 remote-reader visibility lag**: holder W1 in-place patches did not recall remote reader tokens until the 50 ms times-drain committed mtime/ctime.

## What changed
- **Wire protocol (`src/wire/verbs.zig`, `src/wire/loopback.zig`)**: bumped `META_SHIP_SCHEMA` (`3 → 4`) and `TOKEN_SCHEMA` (`1 → 2`); added `write_epoch: u64` to `GrantPageHead`; added `ship_write` (`0x0307`, bulk, 1 MiB cap), `merge_blocks` (`0x0308`, control, 512 entries cap), and `ship_fsync` (`0x0309`, control) with canonical `extern struct` codecs and full loopback echo coverage.
- **Holder-side conditional block-delta merge (`src/data/plane.zig`, `src/data/write_seams.zig`, `src/data/write_epoch.zig`, `src/data/accumulate.zig`, `src/data/device_overlay.zig`, `src/data/writeback.zig`, `src/data/write_admit.zig`)**:
  - Foreign writers track `whole_block_overwrite` (true only when app writes themselves cover `[0..block_size)`) and capture the token's `expected` binding + `write_epoch`.
  - `shipMergeBlocks` ships only the modified block deltas with their DMA proofs and expected state; the holder's `servedMergeBlocks` acquires sorted deduplicated level-3 `BlockLocks` stripes before the `(3.7)` layout lock, verifies local custody, `write_epoch` (for sub-block writes), and per-block expected bindings on both inline maps and `kvmap`, merges via `mergeLocked`, and frees authoritative displaced bindings after releasing locks (RES-1; `freed_by_holder` prevents double-free in `closeEpoch`).
  - Disjoint-block and whole-block foreign writes keep zero-hop direct DMA on both inline-map and `kvmap` files (0 `foreign_publish_kvmap_refusals`).
- **Contended sub-block coherence & crash durability (`src/meta/sym/xv/record_ship.zig`, `src/meta/sym/wire_plane.zig`, `src/fuse/handler/kv_fs.zig`, `src/cli/mount.zig`)**:
  - A `BlockConflict` reply discards/frees the speculative local upload, marks the inode contended in a 256-slot 2 s TTL table (`contended_foreign`), and routes subsequent writes to `ship_write` (holder-serialized under its block lock, W1/W2 path). `O_APPEND` writes serialize through `ship_write` with `SHIP_WRITE_APPEND`.
  - Foreign `fsync`/`fdatasync` ships `ship_fsync` to the holder so `ship_write` bytes are crash-durable across nodes.
  - Holder W1 in-place patches bump per-ino `write_epoch` lazily once any remote peer has been granted a token (`remote_peers_seen` stays `false` on solo mounts: zero atomic RMWs) and invoke `recallIfWatched` (`may_hold` fast check: zero RPCs on unshared files) so remote readers see W1 patches immediately.

## Models & verification
- **Exhaustive models (`src/meta/sym/xv/shared_write_model.zig`)**:
  - `SameBlockCoherence` (3 threads: Holder A W1 + Foreign B + Foreign C writing disjoint bits of one block): `cas_and_epoch` holds; weakenings `blind_overwrite` and `no_write_epoch` both proven to fail (`error.FinalViolated`).
  - `W1Watch` (2 threads, explicit store buffering between `write_epoch` and `watch`): `seq_cst` holds; weakening `relaxed_no_fence` proven to fail (`error.FinalViolated`).
- **Red-first repro (`src/cli/smoke.zig`)**:
  - `CONCURRENT MULTI-HOST SHARED-FILE WRITES`: failed before the fix (`FAIL A: 32/96 slices lost or mismatched`, `error.SameBlockLostUpdate`). After the fix: 3-way 96×4 KiB same-block concurrent writes (A, B, C), 2-way 8×4 MiB disjoint concurrent writes (B, C), and immediate W1 remote-reader visibility all pass byte-exact on A, B, and C; `fsck --offline --scrub` 0 findings, 0 tripwires.
  - `A JOINED MEMBER WRITES TO A HOLDER'S BLOCK-MAP TREE FILE`: B overwrites block 100 and appends 512 KiB past EOF on A's 192 MiB `kvmap` file (0 `foreign_publish_kvmap_refusals`), byte-exact on A and B, `fsck` 0 findings.
- **Full venue gate** (`7.4.0-rc5-1-mainline-sqz-rc` with rebuilt `fuse.ko` abort-gap fix per `docs/evidence/k74-fuse-uring-abort-gap.md`, Zig 0.17.0): **75/75 steps succeeded; 3936/4168 tests passed (232 skipped)** in 31m16s (`squeezefs-rails` 31/31, all 16 `squeezefs-unit` + 16 `squeezefs-smoke` + exclusive shards, `squeezefs-bench-smoke` 42/42, `squeezefs-shim-smoke` 45/45, `squeezefs-nvmet-smoke` 91/94 with 3 skips, `suites-smoke`/pjdfstest PASS, `sdk-smoke` PASS).
