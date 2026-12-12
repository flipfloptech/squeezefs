# Handoff — 2026-12-12

Supersedes `docs/handoff/2026-12-11-workstation.md`. Evidence and numbers live in `docs/evidence/` and `docs/gates/`.

## Current state

**Released `v0.3.2` on `dev` (`dev` == `origin/dev`, tag `v0.3.2` pushed, tree clean, no scratch branches).**

- **Conformance verdict (`docs/evidence/v0.3.2-conformance.md`, evidence binary `78487a35dae2` / code head `09a9cf80`):**
  - Full venue gate: `75/75` steps, `3,936/4,168` tests passed (`232` skipped), 31m14s.
  - Full `pjdfstest` (1/1): `238` files, `8,798/8,798` tests PASS, `0` exceptions, `fsck --offline --scrub: 0 findings` (2m52s).
  - Full `LTP` (1/1): `fs` `73/73` pass (`0` exceptions); `syscalls` `1,435` pass, `2` adjudicated FUSE exceptions (`epoll_ctl06`, `ioctl_loop05`), `0` unadjudicated, `fsck --offline --scrub: 0 findings` (52m52s).
  - Full `xfstests -g auto` (1/1): `fuse_syncfs_reaches 1` (`generic/065`, `341`, `342` ran and passed), `798` ran, `6` adjudicated by-design exceptions (`generic/424`, `441`, `484`, `563`, `741`, `798`), `0` unadjudicated, `0` stale, `fsck --offline --scrub` test + scratch: `0 findings` (1h32m08s).
  - Performance (`docs/evidence/perf-dev-2026-12-11.md`, single clean `-Dprofile=dist` build on `e798897e`/`ebf98140`): FUSE 105 k/7.9 µs QD1, 84.7/49.9 GiB/s; ring 4.79 M rr4k, 1.25 M rw4k, 85.7/50.6 GiB/s; direct 2.46 M rr4k, 2.44 M rw4k, 70.1/91.3/80.5 GiB/s; 32-rank `mdtest` open+close 862 k/854 k/831 k, create 233 k/206 k/211 k.
- **Kernel.** The host boots `7.4.0-rc5-1-mainline-sqz-rc` (floor: Linux ≥ 7.4, decision 0003 §DB.7), `fuse.enable_uring=Y`, `nvme_core.multipath=N`. The live `fuse.ko` carries the abort-gap fix (`docs/evidence/k74-fuse-uring-abort-gap.md`, stock saved as `fuse.ko.zst.stock`) until upstream merges Bernd Schubert's `fuse-fixes-for-7-5` series.
- **Venue & host.** Idle: Y guests `sqz-y1`/`sqz-y2` STOPPED, owner's libvirt VMs `oss1`/`oss2` left running, owner's playground `/mnt/sqz` (`/usr/local/bin/squeezefs`) untouched.

## What shipped in `v0.3.2` (over `v0.3.1`, 56 commits)

1. **Cross-node shared-file writes & metadata reliability** (`107754c2`–`6df5b7c5`): quiet manager keepalive & link-loss park recovery; unpinned level-0 forest slot roots; unified `read_view` inode-layout cache (`HeadTable` + `BlockTable`); cross-node shared-file sub-block coherence, conditional block-delta merge, and `kvmap` foreign writes (`docs/evidence/cross-node-shared-writes.md`); IPC fixed-buffer direct writes.
2. **CLI unification & online/offline CoW cloning** (`c5bf9c89`–`6d343f22`): multi-MDT + OST `status`, unified `clients` + `clients detail`, MDT-first aligned `df`, online + offline zero-DMA CoW cloning across all layouts including multi-GiB `kvmap` (`docs/evidence/cow-clone-online-kvmap.md`), alphabetically sorted `--help`, streaming CLI `File.Writer`, routine `O_DIRECT` log demoted to `debug`.
3. **All 8 rare flake rows fixed** (`edceba65`, `bba1bdbb`, `29af948c`): `TaskState.wake` SeqCst store-buffer drain (model-checked), awaited holder/attr invalidation on served mutations & token recall, `awaitRecovered` `.free` race, `virtual_inodes.forget(ino, nlookup)` partial `FORGET`, mid-SMO C13 orphan bounds, unsupervised hot-dir ack point.
4. **Read/Write KISS & profile-guided Waves 1–3** (`745f1422`–`1d508418`): lock-free `RwLock` fast path (model-checked), single-lock `OpenTable`, retired dead caches/read fusion, unified `read_view.Table.heads`, IPC pre-arm CQ+ring spin, sampled clocks, zero-memset single-grain `ReadCache`, worker-inline FUSE W1 direct writes, lock-free `WarmLadder` optimistic reads via `op_guard` seqlock (model-checked), multi-block `Direct.pread`, single-pass `RefDiff`.
5. **Directory page caching & packed small-file `ReadCache`** (`d9a4e943`, `ebf98140`): `FOPEN_CACHE_DIR` with `relatime` preservation and peer-join invalidation (15× faster warm `os.walk`); passthrough packed small-file caching in `ReadCache` + lock-free `WarmLadder` serving (2.9× faster warm `O_DIRECT` 12 KiB packed reads).
6. **Decision 0004 PR-8 migration cleanup** (`09a9cf80`, decision 0002 row 573): retired `error.FencerNode`, `squeezefs claim convert-pr`, `SQUEEZEFS_TEST_FORMAT_WITHOUT_META_WEAR`, and the appender-page layout-1 decode arm (`+63 / -1,473` lines).

## Open items (next)

1. **Run `scripts/gate-train` for 3/3 on `v0.3.2`** and retire all 8 `FIX LANDED` rows from `docs/gates/flakes.md` (reducing the flake table to empty).
2. **Optional full 3/3 release window + `scripts/dev/y-rig cross`** (if desired for a full charter §11 stamp or next minor `v0.4.0`).
3. **Optional playground upgrade:** install the `v0.3.2` `-Dprofile=dist` binary (`zig-out-linux/bin/squeezefs`) to `/usr/local/bin/squeezefs` when the owner wants to restart `/mnt/sqz`.
4. **Upstream kernel abort-gap watch:** swap back to stock `fuse.ko` once mainline carries Bernd Schubert's `fuse-fixes-for-7-5` series.
