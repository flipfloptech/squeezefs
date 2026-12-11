# Read/Write Path Profile-Guided Lifts (Wave 3)

## Why
Post-Wave 1–2 `perf record` profiles at `4f3f04ff` (`-Dprofile=dist -Dframe-pointers=true`, `ram-sqz` and `ram-sqz-il`) isolated four concrete hot-path costs:
1. **IPC ring spurious futex wakes & hot clocks/memsets**: `Owner.run` skipped spinning whenever `inflight != 0` and armed `daemon_parked = 1` before spinning on the device CQ, triggering unnecessary client `futex_wake` syscalls on **99.9%** (`rw4k-q1j1`) and **65.2%** (`rw4k-q32j1`) of ops (>15% kernel scheduler/futex CPU). `__vdso_clock_gettime` took **5.19%** on `rr4k-q32j1` (ingress + per-sweep stamps), and `ReadCache.get`/`purgeRange` paid ~1.5–2 KiB `ReleaseSafe` `= undefined` stack fills (`fastMemset`) on every 4 KiB op.
2. **FUSE W1 write fiber ceremony**: `rw4k-q32j4` spent 2.6× more daemon CPU than `rr4k-q32j4` (13.5% vs 5.2%), routing held W1 writes through `PayloadLease` + `Dispatcher` + handler fiber spawn + `storeFromForeign` + `commit_queue` round trip.
3. **Warm-read `op_guard` RMWs**: `WarmLadder.probeWith` executed two atomic RMWs per read (`tryAcquire(.shared)` / `release`) on every cached FUSE and IPC ring read.
4. **Block-straddling direct reads & duplicate `RefDiff` walks**: `Direct.pread` bounced 4 MiB-straddling reads back to the IPC ring, and `publishLayout` walked `RefDiff` twice even for single-block updates.

## What changed (4 commits, 16 files, +780 / −67 lines)
- **Wave 3A (`c804503e`)**: added `Engine.pollReady` + `Owner.spinInflight()` BEFORE `park.arm()` so in-flight device CQEs complete with `daemon_parked == 0`; 1-in-64 sampled client ingress + service drain clocks and single coarse sweep timestamp; dedicated single-key `mem/cache.lookup` and single-grain `ReadCache.get`/`purgeRange` fast paths (zero stack array fills).
- **Wave 3B (`3885b785`)**: added optional `Filesystem.VTable.direct_write` and worker-inline `Group.tryDirectWrite` (`WRITE_FIXED` straight from held zc slot / registered pool buffer onto the worker ring, writing the 8 B `fuse_write_out` at CQE and pushing `COMMIT_AND_FETCH` directly — zero fiber spawn, zero `OutBuf` memset, zero commit-queue hop; full parity on `(1) op_guard` + `(3) block_lock` handoff, `PendingTimes`, `opens.noteDurableWrite`, and write ledgers).
- **Wave 3C (`e3379fec`)**: added cache-line-isolated per-stripe `excl_seq` seqlock (`tryBeginOptimistic` / `validateOptimistic`) to `op_guard.Table`, untouched by `.shared` guards; `WarmLadder.probeWith` now runs lock-free with zero atomic RMWs and withdraws `.miss` (unpinning any fd-source slot) if an exclusive guard runs concurrently.
- **Wave 3D (`40a87944`)**: multi-block `Direct.pread` loop with upfront hole check and single post-read epoch recheck (tested live across a 4 MiB block boundary in `THE DIRECT ARM`); single-pass stack-buffered `RefDiff` (`DIFF_INLINE_CAP = 8`) in `layout.publishLayout`.

## Model check & A/B verification
- **Optimistic read seqlock model (`src/fuse/handler/op_guard.zig`)**: exhaustive 2-thread `OptimisticReadModel` with explicit writer store buffering passes (`expectHolds`); all three weakenings (`.no_odd_check`, `.no_odd_fence`, `.no_post_validate`) proven to fail (`error.InvariantViolated`).
- **A/B (`MX_RUNTIME=10 MX_COOL_C=70`, clean `-Dprofile=dist` build without frame pointers, 2 MDT + 2 OST RAM NVMe, `fsck --offline: 0 findings` on every run)**: Leg A (`29af948c`) → Leg B2 (`6078208f`, Waves 1–2) → Leg B3 (`40a87944`, Wave 3), `/build/perf/mx/results.tsv`:

| Suite / Row | Leg A (pre) | Leg B2 (W1–2) | Leg B3 (W3) | B3 vs B2 | B3 vs A | p99 µs (A→B2→B3) |
|---|---:|---:|---:|---:|---:|---:|
| **FUSE `rr4k-q1j1`** | 85,134 | 88,088 | **96,584** | **+9.6%** | **+13.4%** | 35.6→33.5→**22.1** |
| **FUSE `rr4k-q32j1`** | 764,558 | 766,673 | **834,615** | **+8.9%** | **+9.2%** | 102.9→100.9→**85.5** |
| **FUSE `rr4k-q32j4`** | 1,321,388 | 1,329,489 | **1,327,252** | −0.2% | +0.4% | 181.2→181.2→**173.1** |
| **FUSE `rw4k-q1j1`** | 69,187 | 71,334 | **87,949** | **+23.3%** | **+27.1%** | 47.4→44.8→**24.4** |
| **FUSE `rw4k-q32j1`** | 544,588 | 583,164 | **726,589** | **+24.6%** | **+33.4%** | 181.2→171.0→**109.1** |
| **FUSE `rw4k-q32j4`** | 1,071,705 | 1,153,502 | **1,240,191** | **+7.5%** | **+15.7%** | 358.4→313.3→**238.6** |
| **FUSE `sr1m-q16j4`** | 64,965 MiB/s | 63,805 MiB/s | **65,147 MiB/s** | **+2.1%** | +0.3% | 2474→2507→**2376** |
| **FUSE `sw1m-q16j4`** | 39,724 MiB/s | 39,736 MiB/s | **40,151 MiB/s** | +1.0% | +1.1% | 8454→7569→**7242** |
| **IPC ring `rr4k-q1j1`** | 581,654 | 598,506 | **666,399** | **+11.3%** | **+14.6%** | 2.4→2.3→**1.9** |
| **IPC ring `rr4k-q32j1`** | 3,433,773 | 4,169,171 | **4,553,857** | **+9.2%** | **+32.6%** | 26.2→18.6→**14.5** |
| **IPC ring `rr4k-q32j4`** | 3,453,362 | 4,170,754 | **4,564,053** | **+9.4%** | **+32.2%** | 26.5→18.8→**14.5** |
| **IPC ring `rw4k-q1j1`** | 153,959 | 155,997 | **166,843** | **+7.0%** | **+8.4%** | 24.2→22.7→**19.3** |
| **IPC ring `rw4k-q32j1`** | 1,149,233 | 1,172,219 | **1,236,572** | **+5.5%** | **+7.6%** | 72.2→70.1→73.2 |
| **IPC ring `rw4k-q32j4`** | 1,085,063 | 1,092,326 | **1,154,711** | **+5.7%** | **+6.4%** | 77.3→76.3→79.4 |
| **IPC direct `rr4k-q32j1`** | 2,329,807 | 2,386,295 | **2,451,698** | **+2.7%** | **+5.2%** | 30.6→30.1→**27.0** |
| **IPC direct `rw4k-q32j1`** | 2,262,317 | 2,291,710 | **2,409,248** | **+5.1%** | **+6.5%** | 33.0→32.6→**29.1** |
| **IPC direct `sr1m-q16j4`** | 91,494 MiB/s | 91,815 MiB/s | **91,588 MiB/s** | −0.2% | +0.1% | 987→979→**897** |
| **IPC direct `sw1m-q16j4`** | 81,952 MiB/s | 82,245 MiB/s | **81,648 MiB/s** | −0.7% | −0.4% | 1188→1155→**979** |

- **IPC ring spurious wake collapse (`ram-sqz-il-rB3`)**: `rw4k-q1j1` wakes dropped **99.9% → 1.7%** (28,365 / 1,670,270, 59× reduction); `rw4k-q32j1` wakes dropped **65.2% → 0.84%** (104,211 / 12,391,687, 78× reduction). On FUSE `ram-sqz-rB3`, `rw4k-*` ran with **`sqz-fuse-ln: 0.00c`** (zero handler-lane CPU).
- **`fio psync` README/QUICKSTART parity rows (`1d508418`, `fsck --offline: 0 findings`)**: FUSE `rr4k-q1j1` **103,709** IOPS (p50 8.8 / p99 15.4 µs), `rr4k-q32j1` **725,907**, `rw4k-q1j1` **89,470** (p50 8.8 / p99 21.9 µs), `rw4k-q32j1` **674,172**, `rw64k-q16j4` **37,923 MiB/s** (37.0 GiB/s; ring **39,488 MiB/s** / 38.6 GiB/s; direct **66,882 MiB/s** / 65.3 GiB/s), `sr1m-q16j4` **86,492 MiB/s** (84.5 GiB/s), `sw1m-q16j4` **47,689 MiB/s** (46.6 GiB/s).
- **Full venue gate** (`7.4.0-rc5-1-mainline-sqz-rc` with the rebuilt `fuse.ko` abort-gap fix [`docs/evidence/k74-fuse-uring-abort-gap.md`], Zig 0.17.0): **75/75 steps succeeded; 3913/4146 tests passed (233 skipped)** in 31m40s (`fmt`, `rails`, `shim-census`, `unit` 16 shards + exclusive, `smoke` 16 shards + exclusive 2/2, `bench-smoke`, `shim-smoke`, `nvmet-smoke`, `sdk-smoke`, `suites-smoke`).
