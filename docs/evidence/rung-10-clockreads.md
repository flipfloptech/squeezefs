# Rung 10 — one fine clock read where a time is genuinely fine (clockreads; perf-baseline lever 3)

> **Reverted for the move checkpoint (2026-10-16).** The two-daemon teardown wedge (`docs/gates/flakes.md`, "THE TWO-DAEMON MATRIX") appeared only after these cuts — 3 of ~9 VM gates vs 0 of ~88 before — while `lanepark`'s audit found no stall in the clock arithmetic: the cuts most likely expose an older teardown race by changing timing. Re-land `57d9090` + `fa3fe60` (`git revert` the revert) after that wedge is root-caused and fixed; the numbers below are what to expect back.

**Why.** kamrui's clocksource is HPET, which has no vDSO mode. Every `monotonicNs` is a
`clock_gettime` syscall plus a device read (~1 µs). Before this change a 4 KiB read cost the
transport 11 such reads and a 4 KiB write 40. `read_hpet` was 30–38 % of the daemon's samples on
the 4k write rows.

**What changed.** `src/core/clock.zig` gains three clocks. `monotonicCoarseNs` is
CLOCK_MONOTONIC_COARSE: the vDSO's last tick, never the clocksource. `fineNear(deadline, horizon)`
reads the fine clock only when the deadline may be within one coarse tick plus `horizon`. `phaseNs`
reads the CPU's counter (the TSC when CPUID leaf `0x8000_0007` EDX bit 8 says it is invariant;
CNTVCT on aarch64), scaled by this process's own calibration against `monotonicNs`: a 100 ms
window, with both read brackets ≤ 1/1000 of the span. Until then it is `monotonicNs`. Callers:
- the coarse clock for ages judged in ms or more: the worker pass's watchdog stamp and census, the
  owed stamp, the lease's 1 s rule, the bridge's 30 s deadlines, read admission and prefetch epochs;
- the phase clock for spans on one thread: fiber `poll_ns`, the read serve and fill phases, and the
  write Prof legs;
- a lane or worker timer check reads the fine clock only near its deadline; REGISTER retries read
  it only while one is pending; the governor's completion reads it once (BDP sample and epochs).
- `fine_reads` (test builds only) counts fine reads; `scripts/perf/clockreads.sh` breaks them down
  by call site (the `sys_enter_clock_gettime` tracepoint, frame-pointer call graphs; `-Dframe-pointers`).

**Fine reads per op** (kamrui, RAM nvmet-loop, dist + frame pointers, QD1, 4000 ops; measured on
the cut before the rebase onto `e36aa06`, same diff):

| row | A (dev) | B | left in B |
|---|---:|---:|---|
| 4k randread | 11.2 (worker 11.0) | **1.15** (worker 1.0) | op_guard tryAcquire |
| 4k randwrite | 39.7 (lane 20.0, worker 19.2) | **9.9** (worker 0.0, lane 9.0) | op_trace 2, dlm 2, op_guard 2, futex deadline, writeFixed |
| 1M write | 47.3 | **23.9** | as 4k write + mintPermit |

**Red → green.** The e2e test `the transport's clock budget` (session.zig) does 128 O_DIRECT 4 KiB
pwrite+pread pairs and allows ≤ 1 fine read per FUSE request, process-wide. Red: the red commit
alone, run on kamrui on dev `9205013`: `clock budget: 3892 fine reads over 256 requests`, so
`error.ClockBudgetExceeded` (15.2 per request). Green: passes on the landed head (0 skipped). The full
gate on kamrui (`-Dfresh=true`): `55/55 steps succeeded; 3002/3085 tests passed (83 skipped)`.

**A/B** (kamrui RAM nvmet-loop, `matrix.sh`, dist builds, 15 s rows, 1 GiB regions, A = dev
`e36aa06`, B = this branch, legs A B A B; IOPS):

| row | A | B | Δ | p50 µs A → B |
|---|---|---|---|---|
| rr4k-q1j1 | 19,720 / 19,284 | 25,542 / 27,247 | +35 % | 47 → 34 |
| rr4k-q32j4 | 254,363 / 254,526 | 321,306 / 317,087 | +25 % | 469 → 373 |
| rw4k-q1j1 | 8,834 / 9,474 | 12,003 / 11,891 | +31 % | 100 → 77 |
| rw4k-q32j4 | 71,660 / 75,837 | 94,494 / 96,495 | +29 % | 1,516 → 1,163 |
| rr64k-q16j4 | 103,173 / 102,164 | 111,025 / 109,301 | +7 % | 557 → 514 |
| rw64k-q16j4 | 55,376 / 55,364 | 61,067 / 58,175 | +8 % | 1,012 → 938 |

No row's ranges overlap. `read_hpet` self share of the daemon's threads (`MX_PROFILE=1`, 10 s
`perf record -a -g` mid-row) falls from 29.8 % to 13.6 % on rw4k-q1j1 and from 37.8 % to 20.0 % on
rw4k-q32j4. Box-wide it falls from 37.8 % to 27.9 % on q32j4 and stays flat on q1j1 (18.1 → 18.9 %),
where the kernel's own `ktime_get` grows with the op rate. HPET is kamrui's quirk. On a TSC host
every read is a ~20 ns vDSO call, so the gain there is the syscall-free phase spans, not these
numbers.

**Risks.**
- Read admission and prefetch epochs run on the coarse clock. The epochs are seconds long, and a
  tick (4 ms at HZ=250) is noise against them.
- A lane or worker timer whose deadline is far bounds its wait from the coarse side
  (`d − (coarse + coarseLagNs)`). So it may wake up to the lag bound early, re-check and park
  again. It does not fire late, because a deadline that is near is always judged on the fine clock.
  The lag bound is 3 ticks, not the one tick `clock_getres` reports. The timekeeper accumulates
  whole tick intervals, so the coarse clock trails the fine one by up to 2 ticks. On kamrui
  (HZ=1000) the lag reached 2.01 ms, and 18 % of reads lagged by more than one tick. The first full
  gate caught this: `fineNear(now, 0)` returned null under load. The third tick absorbs a late tick
  interrupt. A longer timekeeping stall (no CPU ticking) could make a far timer late by the stall's
  excess.
- A phase clock shortcut: a thread that migrates mid-span between CPUs whose counters are not
  synchronized skews that one span, clamped at 0 by the callers' `-|`. Both venues are
  single-socket. A phase stamp is never a deadline and is never compared across threads.
- Not cut (left fine on purpose): op_trace begin/finish (the op's latency), op_guard/dlm hold
  timing, the futex-wait deadline, uring_fs's cross-thread device stamps, and the accumulator's
  born/touch stamps. Those stamps order fsyncs and need their own review before they can move to
  the coarse clock.

## Re-landed 2026-12-05: the owed spin on the phase clock, the budget's attribution

The cuts were reverted for the move on 2026-10-16 (`286152b9`). Re-applied onto `dev` on
2026-12-04 the budget test was red at **6807 fine reads over 256 requests (~27 per 4 KiB O_DIRECT
request; ~50 in later runs)**: `dev` had grown the owed spin (`worker.spinForOwed`) since, whose
loop read the fine clock per iteration for its deadline. October's attribution needs a host whose
clock reads are syscalls (kamrui's HPET); on this TSC host `clock_gettime` never enters the
kernel. `clock.FineSites` attributes by CALL SITE in test builds instead (the return address into
the caller of `monotonicNs`/`boottimeNs`/`fineNear`, an open-addressed table; the failing budget
prints its top sites as source lines through `std.debug.dumpStackTrace`), and named the spin for
91 % of the reads, the pass stamp, the spin's accounting and `sampleBridgeRoundTrip` for the rest.

The October cuts had also put the bridge's births (`Deadlines.born_ns`) on the coarse clock — a
semantic conflict with the owed spin's µs round-trip predictions, which landed after them and which
a 4 ms stamp cannot feed. The re-landing (`9e2626ea`) puts the births, the spin's now and deadline,
the round-trip samples and the deadline scan's ages on the PHASE clock (every reader is the ring's
own worker thread), keeps the scan's period coarse, and adds a coarse twin
(`Deadlines.born_coarse_ns`) for the one span against another thread's coarse stamp
(`held_write_to_store_ns` against `owed_since_ns`). The worker's last fine pass stamp joins the
others on the coarse clock.

**The budget test is green (≤ 1 fine read per request).** Perf, `ram-sqz` with `MX_ENGINE=psync`,
the branch (`-rcc1`) back to back against today's `dev` (`-rdev5`) under the same thermal state (the
governor capped the host at 4.0 GHz through both; the Dec-2 baseline `-rk74` ran uncapped and sits
1.25–1.33× above both, so it is not the comparison):

| row | dev5 IOPS | cc1 IOPS | cc1/dev5 | cpu dev5 → cc1 |
|---|---|---|---|---|
| rr4k-q1j1 | 81,399 | 83,201 | 1.02 | 2.31 → 2.14 |
| rr4k-q32j1 | 620,255 | 591,880 | 0.95 | 19.3 → 19.7 |
| rr4k-q32j4 | 532,766 | 505,919 | 0.95 | 19.3 → 20.1 |
| rr64k-q16j4 | 561,808 | 492,069 | 0.88 | 18.8 → 18.8 |
| rw4k-q1j1 | 39,654 | 53,820 | 1.36 | 2.58 → 2.13 |
| rw4k-q32j1 | 497,914 | 470,361 | 0.94 | 20.4 → 20.3 |
| rw4k-q32j4 | 447,972 | 420,935 | 0.94 | 20.8 → 20.7 |
| rw64k-q16j4 | 353,459 | 351,999 | 1.00 | 19.9 → 19.8 |
| sr1m-q16j1 | 69,334 | 72,689 | 1.05 | 18.0 → 17.9 |
| sw1m-q16j4 | 37,562 | 37,296 | 0.99 | 25.5 → 25.6 |
| sw4m-q4j4 | 7,905 | 8,127 | 1.03 | 24.1 → 24.3 |

Parity within the single-sample noise (one 20 s run per row, the governor stepping between
levels 0 and 1 during both sessions), and 7–17 % less CPU per IO at QD1. The full gate on the
branch: 75/75. Risks as above; one more: the phase clock's first 100 ms (its calibration window)
read the fine clock, so a daemon's first spins after start pay the old cost.
