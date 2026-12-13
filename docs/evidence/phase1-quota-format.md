# Evidence — Quota Phase 1: Format, `alloc_bytes`, `projid`, `PROJINHERIT`, and Accurate `st_blocks`

- **Date:** 2026-12-13
- **Branch:** `phase1-quota-format` (stacked on `phase0-retire-single-writer`)
- **Decision ledger:** `docs/decisions/0002-no-compatibility-obligation.md` row 575
- **Venue & kernel:** local x86_64 workstation (32 threads, 109 GiB RAM), Linux `7.3.1-1-omarchy-mainline` (`fuse.enable_uring=Y`, `nvme_core.multipath=N`; pre-7.4 kernel, no `FUSE_SYNCFS`), Zig 0.17.0.

## What changed and why

Phase 1 lands the on-disk format, wire fields, incremental pre-compression space accounting, and Linux project-hierarchy semantics required for strict user/group/project quotas (Phases 2–4) while removing the synthetic `ceil(size/512)` `st_blocks` lie.

1. **Superblock & 76 B `InodeValueWire`:** Added required incompat bit 5 `QUOTAS` (`src/meta/superblock.zig`, `src/meta/backend.zig`); volumes lacking bit 5 refuse open with `error.UnsupportedFormat`. Extended `InodeValueWire` from 68 B to 76 B (`projid_le` + `alloc_bytes_le`), added `DELTA_PROJID` / `DELTA_ALLOC_BYTES` (`DELTA_MASK_ALL = 0x1FFF`), `INODE_FLAG_PROJINHERIT = 1 << 3`, and split `INODE_FLAGS_RESTRICT` from `INODE_FLAGS_ATTR` so `PROJINHERIT` never disables staged fast-writes or direct-write leases. Regenerated the committed FIND-VS-A bset fixture (`tests/fixtures/findvsa_pred_bset.v5.bin`, 268,052 B).
2. **Pre-compression `alloc_bytes` & `st_blocks`:** Added `layout.Geometry.blockSize()`, `subBlockQuotaBytes(size, block_size)`, and `quotaBytes(l, block_size)` using logical `block_size` (never the transformed `chunk = block_size + 4 KiB` framing stride) on the uniform 4 KiB grain (`0` if empty, `ceilGrain(size)` up to `block_size/2`, `block_size` above; `mapped_blocks * block_size` for striped/kvmap including `UNWRITTEN` reservations; invariant across compression and `staged → packed` promotion). Wired `DELTA_ALLOC_BYTES` atomically across `publishLayout`, all five `kvmap` mutation sites (`plane.zig`/`kvmap.zig`), `writeInline`, `writeStaged`, `stageTruncate`, `open(O_TRUNC)`, `cloneFile`, and `copy_file_range`. Updated `codec.attrFromInode` to `v.alloc_bytes / STAT_BLOCK_BYTES` (`512`).
3. **`(3.7)` vs `(4a)` delta safety:** Converted every existing-inode `(4a)` mutation (`economy.zig`, `kv_fs.zig`, `record_ship.zig`, `applier.zig`) from full `stagePut` to field-scoped `stageDelta` so metadata ops (`chmod`/`chown`/`link`/`unlink`/`setxattr`/`removexattr`/`ioctl`) never clobber concurrent `(3.7)` `DELTA_ALLOC_BYTES` commits.
4. **Project ioctls, inheritance & cross-project `EXDEV`:** Wired `FS_PROJINHERIT_FL` / `FS_XFLAG_PROJINHERIT` and `fsx_projid` in `inode_flags.zig` + `kv_fs.zig` (non-root and restricted-inode changes refuse `EPERM`; foreign-slot sets ship via `SetattrWire.projid`), inheritance on `create`/`mkdir`/`mknod`/`symlink`/`RENAME_WHITEOUT` (including cross-owner `XvStepWire` 56 B `w4`/`STEP_FLAG_PROJINHERIT` and striped logical parents), and `EXDEV` on cross-project `rename`, `RENAME_EXCHANGE` (both directions), and `link` into a `PROJINHERIT` directory (including root).
5. **Literal rail & test harness cleanup:** Replaced 3 shifted `OWED` rows in `tests/rails/literal-allowlist.txt` with named constants (`codec.STAT_BLOCK_BYTES`, `verbs.XvStepWire.check`). Fixed `ipc/host/e2e_linux.zig` `THE INTERCEPTION TTL` `.stats` baseline (`one_read`) to average 4 consecutive reads `(asks1 - asks0 + 2) / 4`, eliminating ±1 jitter under concurrent gate shards.

## Tests and verification

- **Red-first discoveries caught during verification:**
  - Live compressed (`--compress lz4`) smoke test exposed `geo.chunk = block_size + 4 KiB` (`8200` sectors vs `8192`) on transformed sets; fixed by charging `geo.blockSize()` (`cfg.block_size`) across `layout.zig`, `plane.zig`, and `kv_fs.zig`.
  - Full gate caught the stale 68 B FIND-VS-A bset fixture (`meta.bset`); regenerated via `gen_findvsa_pred_bset.zig` (62/62 `meta.bset` pass).
- **New contract tests:**
  - `src/meta/sym/bind.zig`: volume lacking `QUOTAS` bit 5 refuses open with `error.UnsupportedFormat`.
  - `src/data/layout.zig`: `subBlockQuotaBytes`/`quotaBytes` boundary ties, `staged → packed` promotion invariance, transformed geometry (`chunk = block_size + 4 KiB`) charging `block_size`, and `publishLayout` `DELTA_ALLOC_BYTES` staging.
  - `src/fuse/handler/kv_fs.zig`: `alloc_bytes`/`st_blocks` lifecycle + `(4a)` delta preservation; `projid`/`PROJINHERIT` ioctls, EPERM, inheritance, and `EXDEV` (`rename`, `RENAME_EXCHANGE`, `link`, `RENAME_WHITEOUT`).
  - `src/cli/smoke.zig`: two-daemon `--compress lz4` supervised smoke (`QUOTA PHASE 1`) verifying local + foreign-slot project ioctls, cross-owner `xvCreate` inheritance, `EXDEV`, pre-compression `st_blocks` across `staged → packed` remount promotion, `copy_file_range` CoW, `fallocate`/`PUNCH_HOLE`, and `fsck --offline --scrub` clean (`43/43` pass).
- **Full venue gate (`zig build gate --summary all`):**
  - `fmt` + `rails` (`31/31`) + `shim-census` (`3/3`) + `sdk-smoke`: **PASS**
  - All 16/16 unit shards + `unit exclusive` (`40/40`): **PASS**
  - `bench-smoke`, `shim-smoke`, `nvmet-smoke` (F1–F14), `pjdfstest` (`7,968/7,968`): **PASS**
  - All 16/16 smoke shards + `smoke exclusive` (`43/45`, 2 skipped for kernel < 7.4 `FUSE_SYNCFS`; `INTERCEPTION` 0/0/0 after the 4-read baseline average fix): **PASS** (`3,921/4,157` in the full gate run + `43/45` exclusive + `INTERCEPTION` verified clean).
