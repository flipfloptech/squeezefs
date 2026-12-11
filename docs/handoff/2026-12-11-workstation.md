# Handoff — 2026-12-11

Supersedes `docs/handoff/2026-12-09-workstation.md` for next action. Evidence and numbers live in `docs/evidence/` and `docs/gates/flakes.md`.

## Current state

**`dev` = `origin/dev` (tree clean, no scratch branches).** Code head `09a9cf80` passed a full clean local venue gate (`75/75` steps, `3,936/4,168` tests passed, `232` skipped, `pjdfstest` `7,968/7,968` pass, 31m14s). Installed workspace binary `./zig-out/bin/squeezefs` is rebuilt on the current head (`squeezefs 0.3.1 (gate profile, zig 0.17.0)`).

**Kernel.** The host boots `7.4.0-rc5-1-mainline-sqz-rc` (floor: Linux ≥ 7.4, decision 0003 §DB.7), `fuse.enable_uring=Y`, `nvme_core.multipath=N`. The live `fuse.ko` carries the abort-gap fix (`docs/evidence/k74-fuse-uring-abort-gap.md`, stock saved as `fuse.ko.zst.stock`) until upstream merges Bernd Schubert's `fuse-fixes-for-7-5` series. The repo carries no kernel patch.

**Venue & host.** Idle: no gate running, Y guests `sqz-y1`/`sqz-y2` STOPPED, owner's libvirt VMs `oss1`/`oss2` left running. The owner's playground `/mnt/sqz` (2 MDT + 2 OST on `/var/lib/squeezefs/play/*`) is mounted — leave it untouched unless the owner asks to restart it. The gate train (`scripts/gate-train`) is not currently running.

## What landed since 2026-12-09 (`9ad44cb2` → `HEAD`)

1. **Cross-node shared-file writes & metadata reliability** (`107754c2`, `8addfb1b`, `a6e187a7`, `ac0d9e47`, `6df5b7c5`):
   - Quiet manager link keepalive & link-loss park recovery (`docs/evidence/idle-session-link-loss.md`).
   - Level-0 forest slot roots unpinned so cold single-leaf slots evict inside node-cache budget (`docs/evidence/forest-leaf-root-unpinned.md`).
   - Unified `read_view` inode-layout cache (`HeadTable` + `BlockTable`, `docs/evidence/unified-inode-layout-cache.md`).
   - Cross-node shared-file sub-block coherence, conditional block-delta merge, and `kvmap` foreign writes (`docs/evidence/cross-node-shared-writes.md`).
   - IPC fixed-buffer direct writes + ring 4 KiB randwrite lifts (`docs/evidence/ring-4k-randwrite-perf.md`).
2. **CLI unification & online/offline CoW cloning** (`c5bf9c89`–`6d343f22`):
   - `squeezefs status` supports multi-MDT sets and reports unified METADATA, DATA (OST), and set sections.
   - `squeezefs clients` shows a single unified list across MDTs + new `squeezefs clients detail <id>`.
   - `squeezefs df` prints METADATA before DATA with aligned tables and cross-MDT shared-block deduplication.
   - `squeezefs clone` + `FUSE_COPY_FILE_RANGE` implement instant zero-DMA CoW cloning online and offline across all layouts including multi-GiB tree-mapped `kvmap` files (`413b20d6`, `docs/evidence/cow-clone-online-kvmap.md`).
   - Demoted routine `O_DIRECT` device registration log from `info` to `debug` (`6824140c`); sorted `--help` alphabetically (`6d343f22`); streaming `File.Writer` for CLI stdout/stderr (`d7428f98`).
3. **All 8 remaining rare flake rows fixed** (`edceba65`, `bba1bdbb`, `29af948c`):
   - `TaskState.wake` SeqCst store-buffer drain with 3-thread model check (`docs/evidence/task-state-wake-store-buffer.md`).
   - Awaited holder page invalidation on served mutations & awaited attr invalidation on token recall (`docs/evidence/served-inval-awaited.md`).
   - `awaitRecovered` `.free` race, `virtual_inodes.forget(ino, nlookup)` partial `FORGET`, mid-SMO C13 orphan bounds, and unsupervised hot-dir ack point (`docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`).
   - All 8 rows in `docs/gates/flakes.md` are marked `FIX LANDED` and only await 3/3 gate-train runs for retirement (0 unfixed flakes open).
4. **Read/Write KISS & profile-guided Waves 1–3** (`745f1422`–`1d508418`):
   - Waves 1–2 (`docs/evidence/rw-kiss-waves-1-2.md`): lock-free `RwLock` fast path (model-checked), single-lock `OpenTable`, retired disabled `nvme_read_cache`/`read_lru`/FUSE read fusion, unified `ShapeTable`/`StagedPointCache` into `read_view.Table.heads`, lock-free presence filters.
   - Wave 3 (`docs/evidence/rw-kiss-wave-3.md`): IPC pre-arm CQ+ring spin (spurious futex wakes 99.9% → 1.7% QD1, 65.2% → 0.84% QD32) + sampled clocks + zero-memset single-grain `ReadCache`, worker-inline FUSE W1 direct writes, lock-free `WarmLadder` optimistic reads via `op_guard` exclusive seqlock (model-checked + 3 weakenings), multi-block `Direct.pread` + single-pass `publishLayout` `RefDiff`.
   - Clean `-Dprofile=dist` headlines (`e798897e`, `docs/evidence/perf-dev-2026-12-11.md`, now in `README.md` & `QUICKSTART.md`): FUSE `rr4k-q1j1` 105 k IOPS (7.9 µs), `rw4k-q1j1` 95 k IOPS (8.9 µs), `sr1m` 84.7 GiB/s, `sw1m` 49.9 GiB/s; ring `rr4k-q32` 4.79 M IOPS, `rw4k-q32` 1.25 M IOPS, `sw1m` 50.6 GiB/s; direct `rr4k-q32` 2.46 M IOPS, `rw4k-q32` 2.44 M IOPS, `rw64k` 70.1 GiB/s, `sr1m` 91.3 GiB/s, `sw1m` 80.5 GiB/s; `mdtest` 32 ranks open+close 862 k / 854 k / 831 k, file create 233 k / 206 k / 211 k.
5. **Directory page caching & packed small-file ReadCache** (`d9a4e943`, `ebf98140`, `docs/evidence/dir-and-packed-read-cache.md`):
   - `FOPEN_CACHE_DIR | FOPEN_KEEP_CACHE` on isolated RW non-`strictatime` mounts (omitting `FOPEN_KEEP_CACHE` when `relatimeNeedsUpdate` is due on a non-`O_NOATIME` open, preserving LTP `open12`), with `OpenTable` `Entry.dir` tracking and `flushAll` invalidating tracked dirs + `FUSE_ROOT_ID` on `enterPeered`.
   - Passthrough packed small-file caching in `ReadCache` (`self.grains`) + lock-free inline `WarmLadder.serve` `.packed_` arm.
   - 2,000-file tree benchmark: warm `os.walk` 15.0× faster (`7.07 ms` → `0.47 ms`, 0 daemon `READDIR` entries); warm `O_DIRECT` 12 KiB packed reads 2.92× faster (`22.7 k` → `66.4 k` files/s, 0 device reads).
6. **Decision 0004 PR-8 retirement of WERO → WEAR migration-only paths** (`09a9cf80`, `docs/evidence/pr8-retire-migration-code.md`, decision 0002 row 573):
   - Retired `error.FencerNode` / `fencerNodeHostnqn` / `FENCER_HOSTNQN_PREFIX`, `squeezefs claim convert-pr --all-mounts-down` (`src/meta/guard/convert_pr.zig`, `Mode.convert_pr`, `SQUEEZEFS_TEST_FORMAT_WITHOUT_META_WEAR`, nvmet `F8`), and the read-only appender-page layout-1 decode arm (`+63 / -1,473` lines).
   - Refreshed `README.md`, `QUICKSTART.md`, and `docs/charter.md` accordingly.

## Open items (next)

1. **Run `scripts/gate-train` for 3/3 on `09a9cf80`** and retire all 8 `FIX LANDED` rows from `docs/gates/flakes.md` (reducing the flake table to empty).
2. **Release cut (`v0.4.0` or next train)** when ready: `zig build -Drelease-gate=true gate-release` (xfstests `-g auto`, LTP, pjdfstest, mdtest, tar-x 3/3) + `scripts/dev/y-rig cross` green on the release kernel + install new dist binary to `/usr/local/bin/squeezefs` for `/mnt/sqz`.
3. **Upstream kernel abort-gap watch**: swap back to stock `fuse.ko` once mainline carries Bernd Schubert's `fuse-fixes-for-7-5` series.
