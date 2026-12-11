# Read/Write Path KISS Simplification & Hot-Path Unblocking (Waves 1–2)

## Why
Audit of the FUSE `io_uring`, IPC ring, and IPC direct read/write paths found two classes of waste that did not serve any charter invariant:
1. **Unnecessary hot-path synchronization, clocks, and scans**: global spinlocks on `PipelineTable` and empty-tier purge checks, `interior` mutex on uncontended `RwLock` read/write paths (`op_guard`), 64-shard `ShardedCounter` scans per write, fine `monotonicNs()` reads on every FUSE/IPC op, double-locked `OpenTable` / `Direct` O(N) scan, false-shared 16 B write-lease slots, and heap allocations on steady-state small-file staging overwrites.
2. **Dead / redundant read/write layers**: disabled `nvme_read_cache.zig` (−670 lines), orphaned `read_lru.zig` (−279 lines), retired `SQUEEZEFS_FUSE_READ_FUSION` / `FusedQueue`, dead `WriteSide` vtable no-ops, duplicate shape/staged-point tables (`shape_table.zig` −331 lines + 256 KiB `StagedPointCache`) alongside `read_view.Table.heads`, redundant `KvFs.read` → `ReadPath.read` metadata and tier probes, and `Table.lock` holding `Pool`/`gpa` work.

## What changed (9 commits, 42 files, +1,219 / −2,432 = **−1,213 net lines**)
- **Wave 1A (`745f1422`)**: atomic `active == 0`/`live == 0` SeqCst Dekker fast returns in `block_alloc`, `read_hold`, `hot_tier`, `mem/cache`; lock-free `PipelineTable` scan; `Probe.dueOrArm` gating 64-shard scans + cache-line-aligned `Lane` in `write_pipeline`; cached `idxs` in `mem/cache.lookupMany`; removed duplicate `hold.credit`.
- **Wave 1B (`b118eb7d`, `6d662c16`)**: single-word atomic `state` (`WRITER_BIT | WAITERS_BIT | READERS_MASK`) lock-free uncontended fast path on `sync/rwlock.zig` (model-checked in `sync/rwlock_model.zig`); cut hot fine clocks (`op_guard`, `op_trace`, `write_seams`, `write_admit`); fixed mixed clock-domain subtraction in `worker.zig`, missing `.shared_size` in `service.zig`, and atomic `HeartbeatWatch` + pre-heartbeat alignment check in `rendezvous.zig`/`client.zig`.
- **Wave 1C (`97e3d347`)**: single-lock `OpenTable.noteWrite`; lock-/clock-free `Written.durable` fast path; `PendingTimes.hasAtimeHint` before `now()`; 64 B-padded `write_lease_core.Words` + single-load `exitWriteVerdict`; hash-indexed O(1) `Direct.rowOf`/`install`; `tls_slot_cursor` & edge-gated `last_op_parked` reset in `client.zig`; sharded `zc_bridge_pends`; zero-copy `seedGaps`; single-decode `promotePacked`.
- **Wave 2A (`8b2b222e`, `18142d30`)**: deleted `nvme_read_cache.zig`, `read_lru.zig`, dead `WriteSide` no-ops, and retired `SQUEEZEFS_FUSE_READ_FUSION`; added `WarmLadder.probeCopy` (skipping `fd_source` undo on IPC ring); threaded `pre_info` from `KvFs.read` into `ReadPath.read` with `already_probed`.
- **Wave 2B (`e76143e0`, `6078208f`)**: deleted `shape_table.zig` and `StagedPointCache`; unified into `read_view.Table.heads` via witness-validated `lookupShape` (`sharedProbe`) and advisory `lookupShapeHint` (`writeHoldEligible`, preventing 4 MiB block-map merge witness bumps from spiking `hold_gate_declines`: 50,511 → 29); fused `KvFs.write` head lookups.
- **Wave 2C (`d2b6c34e`)**: lock-free `mayHoldIno` / `presence` filters on `accumulate.Table.get` and `device_overlay.Registry`; moved `Pool.acquire`/`release` and extent `gpa.free` outside `Table.lock`; deduplicated in-place drains with zero extra stack arrays; stack-computed `ValueHash` in `staging.Segment.overwriteInPlace` (zero heap alloc/free; fixed latent `errdefer` double-release on `error.Stale`).

## Model check & A/B verification
- **Lock-free `RwLock` model (`src/sync/rwlock_model.zig`)**: exhaustive 3-thread `fast_path_racing_waiter` model passes (`expectHolds`); weakening `.check_before_waiters_bit` (checking `readers == 0` before setting `WAITERS_BIT`, letting a fast-path reader drop `1 → 0` without waking the queued writer) proven to fail (`expectFails`).
- **A/B (`MX_RUNTIME=10 MX_COOL_C=70`, 2 MDT + 2 OST RAM NVMe, `fsck --offline: 0 findings` on every run)**: Leg A (`29af948c`) vs Leg B2 (`6078208f`), `/build/perf/mx/results.tsv`:

| Suite / Row | Leg A IOPS / MiB/s | Leg B2 IOPS / MiB/s | Delta | p50 µs (A→B2) | p99 µs (A→B2) | Daemon c (A→B2) |
|---|---:|---:|---:|---:|---:|---:|
| **FUSE `rr4k-q1j1`** | 85,134 | **88,088** | **+3.5%** | 8.6→8.4 | 35.6→33.5 | 0.52→0.53 |
| **FUSE `rr4k-q32j4`** | 1,321,388 | **1,329,489** | **+0.6%** | 88.6→87.6 | 181.2→181.2 | 10.83→10.81 |
| **FUSE `rw4k-q1j1`** | 69,187 | **71,334** | **+3.1%** | 10.2→9.5 | 47.4→44.8 | 0.57→0.61 |
| **FUSE `rw4k-q32j1`** | 544,588 | **583,164** | **+7.1%** | 48.4→43.8 | 181.2→171.0 | 2.85→2.87 |
| **FUSE `rw4k-q32j4`** | 1,071,705 | **1,153,502** | **+7.6%** | 100.9→91.6 | 358.4→313.3 | 10.80→11.45 |
| **FUSE `sw1m-q16j4`** | 39,724 MiB/s | **39,736 MiB/s** | **+0.0%** | 1106→1139 | **8454→7569** | 4.02→**3.65 (−9.2%)** |
| **IPC ring `rr4k-q1j1`** | 581,654 | **598,506** | **+2.9%** | 1.6→1.5 | 2.4→2.3 | 1.02→1.02 |
| **IPC ring `rr4k-q32j1`** | 3,433,773 | **4,169,171** | **+21.4%** | 4.8→**4.0** | 26.2→**18.6 (−29%)** | 10.16→**9.98** |
| **IPC ring `rr4k-q32j4`** | 3,453,362 | **4,170,754** | **+20.8%** | 4.8→**3.9** | 26.5→**18.8 (−29%)** | 10.15→**10.03** |
| **IPC ring `rw4k-q32j1`** | 1,149,233 | **1,172,219** | **+2.0%** | 23.4→23.2 | 72.2→70.1 | 9.34→9.28 |
| **IPC direct `rr4k-q32j1`** | 2,329,807 | **2,386,295** | **+2.4%** | 12.5→12.1 | 30.6→30.1 | 0.04→0.04 |
| **IPC direct `rw4k-q32j1`** | 2,262,317 | **2,291,710** | **+1.3%** | 12.9→12.6 | 33.0→32.6 | 0.43→0.42 |
| **IPC direct `sr1m-q16j4`** | 91,494 MiB/s | **91,815 MiB/s** | **+0.4%** | 309.2→309.2 | 987.1→978.9 | 0.08→0.08 |
| **IPC direct `sw1m-q16j4`** | 81,952 MiB/s | **82,245 MiB/s** | **+0.4%** | 317.4→317.4 | 1187.8→1155.1 | 0.22→0.22 |

- **Full venue gate** (`7.4.0-rc5-1-mainline-sqz-rc` with the rebuilt `fuse.ko` abort-gap fix [`docs/evidence/k74-fuse-uring-abort-gap.md`], Zig 0.17.0): **75/75 steps succeeded; 3941/4174 tests passed (233 skipped)** in 31m32s (`fmt`, `rails` 31/31, `shim-census` 3/3, `unit` 16 shards + exclusive, `smoke` 16 shards + exclusive 2/2, `bench-smoke` 42/42, `shim-smoke` 45/45, `nvmet-smoke` 91/94, `sdk-smoke`, `suites-smoke`).
