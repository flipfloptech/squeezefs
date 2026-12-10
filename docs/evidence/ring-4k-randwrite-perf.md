# Ring 4 KiB random-write performance (`direct.Shard`, `SpinGovernor`, `client.waitDone`)

## Why
Profiling `ram-sqz-il` (`psync`, `MX_PROFILE=1`, `a6e187a7`, dist, Linux `7.4.0-rc5-1-mainline-sqz-rc` with rebuilt `fuse.ko` abort-gap fix per `docs/evidence/k74-fuse-uring-abort-gap.md`, Zig 0.17.0) exposed four dominant hotspots on 4 KiB random writes (`rw4k-q1j1`: 130.1k IOPS, p50 5.5 / p99 29.1 µs; `rw4k-q32j1`: 915.4k IOPS, p50 21.4 / p99 244.7 µs):
1. **Per-iteration `clock_gettime` in spin loops (~19.6% daemon CPU)**: `direct.Engine.parkInRing` (`__vdso_clock_gettime` 16.8% self) and `service.Owner.spinWindow` called `clock.monotonicNs()` on every spin iteration, plus `Owner.run` wrote `SessionHeader.heartbeat` every pass (sharing line 0 with `generation`, which every client op reads).
2. **`SpinGovernor` & client `waitDone` feedback loop (40.2% host CPU in `fio` `waitDone`, 3.64M `futex_waitv` parks)**: `SpinGovernor.windowUs` disengaged on `q1j1` (`lane_sessions < 2`, parking 99.6% of ops during the 1–2 µs client turnaround gap) and at `q32j1` (`busy_pct > 62%`, 3.76M disengages); on the client side, `WAIT_SPINS_PARKY = 256` (~2 µs) burned CPU before still parking, and `4096` (~22 µs) flapped contended 18 µs writes back into spinning.
3. **Per-op GUP on `memfd` arenas (~8–10% daemon CPU)**: `direct.Shard` issued plain `WRITE`/`READ` against session arenas, paying `gup_fast_fallback` (4.5%) + `bio_iov_iter_get_pages` / `iov_iter_extract_pages` on every 4 KiB op.
4. **Redundant `io_uring_enter` syscalls & per-CQE lock/memset overhead**: `Shard.submitLocked` entered without `IORING_ENTER_GETEVENTS` (forcing a second enter in `inlineReap`), `drainCq` locked `shard.state` per CQE, and `ReleaseSafe` `= undefined` stack arrays (`cqes`, `popped`, `ones`) emitted ~15 KiB of `compiler_rt.fastMemset` per op (8.1% `q1j1` / 4.6% `q32j1`).

## What changed
- **Clock & line-0 hygiene (`src/ipc/host/direct.zig`, `src/ipc/host/service.zig`, `src/ipc/ring_core.zig`)**: poll CQ / waiters before reading the clock and throttle `clock.monotonicNs()` to once per 32 spin iterations (`SPIN_CLOCK_MASK = 31`); throttle `stampHeartbeat` to 50 ms (`HEARTBEAT_STAMP_NS`, immediate on membership change); peek `Consumer.hasPending` in `spinWindow` so ops are caught before the doorbell rings.
- **Turnaround micro-spin & client `waitDone` (`src/ipc/doorbell.zig`, `src/ipc/client.zig`, `src/sdk/session.zig`, `src/core/knobs.zig`)**:
  - Added `SpinGovernor.turnaroundWindowUs` (up to 8 µs when `ewma_park_ns ≤ 20 µs`, 0 µs on idle or real-SSD latencies) when `inflight == 0` and `windowUs` declines.
  - Tuned client adaptive spin to `WAIT_SPINS_DEFAULT = 2048` / `WAIT_SPINS_PARKY = 0` with a 1-in-64 `WAIT_SPINS_PROBE = 512` probe (`SQUEEZEFS_IL_SPINS` sweep: `0` = 1,215.5k vs `256` = 937.0k vs `4096` = 711.3k IOPS at 32 jobs), and reordered `parkPrepare` ahead of `clock.monotonicNs()` (1 clock read per parked op instead of 2). Preserved `WAIT_SPINS_BATCH = 256` for `sdk/session.zig`.
- **Sparse fixed-buffer `WRITE_FIXED` / `READ_FIXED` (`src/io/uring128.zig`, `src/ipc/host/direct.zig`, `src/ipc/host/session.zig`, `src/ipc/host/service.zig`, `src/ipc/host/stats.zig`, `src/core/knobs.zig`)**: added `Ring128.unregisterBufferSlot`, A/B knob `SQUEEZEFS_IPC_DD_FIXED_BUFS` (default `1`), counter `ipc_dd_fixed_buf_ops`, lazy per-session arena pinning into each shard's 128-slot sparse fixed-buffer table (`ensureSessionBuf`, guarding `dd_buf_shard`), and diffed `Owner.refresh` teardown (`releaseSessionBuf` before `SessionMap.releaseRef`).
- **Syscall, lock & scratch-buffer batching (`src/ipc/host/direct.zig`)**: combined submit + `IORING_ENTER_GETEVENTS` (`min_complete = 0`) in `submitLocked` under `COOP_TASKRUN`, batched `drainCq` slab pops under one `shard.state` lock + one `inflight.fetchSub`, and moved `cqes`/`popped`/`park_waiters` onto `Shard`.

## Results (`ram-sqz-il`, `psync`, 20 s rows, dist profile, 2 MDT + 2 OST RAM NVMe)
| Row | Baseline (`a6e187a7`, `MX_PROFILE=1`) | After (`MX_PROFILE=1`) | After (`MX_PROFILE=0`) | Delta (profiled) |
|---|---:|---:|---:|---:|
| `rw4k-q1j1` | 130,108 IOPS (5.5 / 29.1 µs) | **153,956 IOPS (5.1 / 23.7 µs)** | **155,006 IOPS (5.1 / 23.7 µs)** | **+18.3% IOPS, p99 −18.6%** |
| `rw4k-q32j1` | 915,442 IOPS (21.4 / 244.7 µs, 24.8 cores) | **1,125,527 IOPS (24.7 / 71.2 µs, 20.8 cores)** | **1,155,571 IOPS (23.4 / 72.2 µs, peak 1.30M)** | **+22.9% IOPS, p99 −70.9%, −4.0 cores** |
| `rr4k-q1j1` | — | **592,107 IOPS (1.5 / 2.3 µs)** | **592,125 IOPS (1.5 / 2.3 µs)** | — |
| `rr4k-q32j1` | — | **3,441,577 IOPS (4.8 / 26.8 µs)** | **3,442,241 IOPS (13.45 GiB/s, 4.9 / 26.2 µs)** | — |

Profile deltas on `rw4k-q32j1`: `__vdso_clock_gettime` (16.8% → <2.8%), `gup_fast_fallback` + `bio_iov_iter_get_pages` (~10% → gone; 100.0% `ipc_dd_fixed_buf_ops`), `compiler_rt.fastMemset` (4.6% → gone), `ipc_service_parks` (3.64M → 560k, −84.6%; `q1j1` 2.59M → 75.8k, −97.1%), `fio` `waitDone` share of host CPU (40.2% → 16.8%). `fsck --offline` clean (0 findings), 100.0% ring engagement.

## Verification
- Unit tests: `io.uring128` (`unregisterBufferSlot` clear + reuse), `ipc.` (162 pass, 0 leaks; including `SpinGovernor.turnaroundWindowUs`, `direct.Shard` fixed-buffer write + slot reuse, and `client` spin recovery), `sdk.` pass.
- Static rails + smoke: `zig build fmt rails` (31/31 rails + `squeezefs` safe + `libsqueezefs_il.so` + `shim-census`), `squeezefs-shim-smoke`, and interception e2e smoke rows pass.
