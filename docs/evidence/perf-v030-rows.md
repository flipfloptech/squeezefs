# v0.3.0 perf rows (dev `127953e2`, 2026-12-07)

**Question:** any major performance regression in 0.3.0 and the post-release fixes (the jobs lane,
the clock-read cuts, the times-drain guard, the handover changes)? **Answer: none visible.** Every
arm is within the thermal cap's cost of the recorded v0.2.0 and Dec 2 sessions, and above the last
sessions run under the same cap.

## Setup

`scripts/perf/quiet.sh` on the local venue (strixhalo, kernel 7.4-rc5 + the rebuilt fuse module,
RAM-backed NVMe namespaces, psync, 20 s rows, the venue held alone): `ram-sqz` (the FUSE path,
two sessions `030-r1/-r2`), `ram-sqz-il` (the ring, `-o interception`, the shim built with the
daemon), `ram-sqz-il-direct` (the direct arm); plus QD1-only sessions from a cold start (`030-q1`).
Results: `/build/perf/mx/results.tsv`. Compared against `*-rk74` (Dec 2, this kernel, before the
thermal governor: uncapped) and `*-rv020` (Nov 29, stock 7.3.1, uncapped), and for the FUSE path
`ram-sqz-rcc1` (Dec 5, under the governor's level 1).

**The thermal governor shaped every session** (`journalctl -u sqz-thermal-governor`): level 1
(4.0 GHz) at Tctl ≥ 76 °C, level 2 (3.2 GHz) at ≥ 82 °C, full clocks again only below ~60–65 °C;
the ×32 rows reached level 2 repeatedly and even the QD1 rows touched level 1. The matrix resumes
at 70 °C, so a row after a hot one starts capped. The rule stands: account for the level before
calling a delta a regression (`docs/evidence/perf-v020-rebaseline.md`'s successor note of Dec 5).

## FUSE path (`ram-sqz`, mean of two sessions; r1/r2 spread 1–8 % except the 64k write row's 22 %)

| row | 0.3.0 | vs `cc1` (capped) | vs `k74` (uncapped) | vs v0.2.0 |
|---|---|---|---|---|
| 4k randread QD1 / ×32 / ×32×4 | 87.5k / 714k / 600k IOPS | 1.05 / 1.21 / 1.19 | 0.84 / 0.95 / 0.84 | 0.91 / 0.90 / 0.88 |
| 4k randwrite QD1 / ×32 / ×32×4 | 57.2k (71.9k cold) / 564k / 545k | 1.06 / 1.20 / 1.29 | 0.98 / 0.88 / 0.93 | 0.76 (0.95 cold) / 0.89 / 0.92 |
| 64k randread / randwrite ×16×4 | 38.6 / 25.4 GB/s | 1.26 / 1.15 | 0.93 / 0.91 | 0.94 / 0.81 (noisy row) |
| 1 MiB seq read ×1 / ×4 | 80.4 / 86.1 GB/s | 1.11 / 1.10 | 1.05 / 1.03 | 1.01 / 0.97 |
| 1 MiB seq write ×1 / ×4 | 47.7 / 43.1 GB/s | 1.07 / 1.16 | 1.04 / 1.02 | 0.90 / 0.90 |

The QD1 write row shows the cap plainly: 57k after the hot ×32 rows, 72k from a cold start.

## The shim (100 % engagement on every row)

| row | ring 0.3.0 | ring vs k74 / v0.2.0 | direct 0.3.0 | direct vs k74 / v0.2.0 |
|---|---|---|---|---|
| 4k randread QD1 / ×32 / ×32×4 | 472k (470k cold) / 2.61M / 2.98M | 0.93 / 0.95 / 0.97 — 0.99 / 1.01 / 1.03 | 184k / 2.30M / 2.23M | 0.97 / 0.90 / 0.96 — 1.07 / 1.01 / 1.00 |
| 4k randwrite QD1 / ×32 / ×32×4 | 89k (99k cold) / 915k / 832k | 0.81 (0.90) / 0.87 / 0.90 — 0.83 (0.92) / 1.01 / 0.94 | 149k / 2.20M / 2.17M | 0.83 / 0.94 / 0.96 — 1.03 / 1.01 / 1.01 |
| 64k randread / randwrite | 38.7 / 30.4 GB/s | 0.93 / 1.00 — 1.21 / 1.10 | 71.9 / 68.5 GB/s | 0.97 / 0.97 — 1.00 / 1.02 |
| 1 MiB seq read ×1 / ×4 | 79.7 / 86.3 GB/s | 0.96 / 0.97 — 1.02 / 0.97 | 79.5 / 88.5 GB/s | 0.87 / 0.93 — 0.90 / 0.95 |
| 1 MiB seq write ×1 / ×4 | 51.4 / 45.3 GB/s | 0.97 / 0.78 — 0.96 / 1.00 | 79.1 / 77.6 GB/s | 0.94 / 0.96 — 1.05 / 0.95 |

## The FUSE mount under fio's io_uring engine (`ram-sqz-r030-uring`)

Every other column is psync because the shim interposes libc (io_uring never enters it); this session
asks what an application submitting through io_uring gets on the plain kernel mount.

| row | psync | io_uring engine | ratio |
|---|---|---|---|
| 4k randread QD1 / QD32 / QD32 ×4 | 88k / 714k / 600k | 41k (11.5 µs) / 453k / 1.05M | 0.47 / 0.63 / 1.74 |
| 4k randwrite QD1 / QD32 / QD32 ×4 | 57k / 564k / 545k | 50k / 412k / 792k | 0.87 / 0.73 / 1.45 |
| 64k randread / randwrite ×4 | 37.7 / 24.8 GB/s | 38.0 / 30.0 GB/s | 1.01 / 1.21 |
| 1 MiB seq read ×1 / ×4 | 78.5 / 84.0 GB/s | 38.8 / 56.6 GB/s | 0.49 / 0.67 |
| 1 MiB seq write ×1 / ×4 | 46.6 / 42.1 GB/s | 20.8 / 38.5 GB/s | 0.45 / 0.91 |

FUSE files do not advertise `FMODE_NOWAIT`, so io_uring punts every request to an io-wq worker before
it reaches FUSE: one thread hop per I/O (QD1 0.47), a worker pool that caps what one submitter gets
(QD32 single job 0.63–0.73) and wins only with four submitters keeping ~128 requests in flight
(1.45–1.74). The daemon already echoes `FUSE_ASYNC_DIO` (`codec.echo_if_offered`), the one INIT flag
that bears on this. An io_uring application wanting the ring uses the SDK.

RESOLVED (2026-12-08, `/build/perf/mx/pins/`): single-stream 1 MiB sequential at half of psync is
the ONE-RING shape, and the cost is the submitter's kernel CPU, not the data path. Pinned pages per
MiB (`nr_foll_pin_acquired`) are exactly 256 in every configuration — no double pin from a failed
NOWAIT attempt (FUSE never sees one: it has no `FMODE_NOWAIT`, so io_uring punts at once). The
daemon's counters are identical per request (every read a zero-copy reply, one bridge, one direct
leg). What differs is the ring count: one ring at QD16 reads 46.4 GiB/s at 78 % sys (85 % with
`nowait=0`), one ring at QD4 32.5 GiB/s at 40 % sys, while SIXTEEN rings at QD1 read 71.7 GiB/s at
8 % sys — psync's 16 threads sit between. Each punted request runs on an io-wq worker and its
completion funnels back as task work to the one submitting task, which serializes on it; sixteen
submitters spread the funnel. The remedy is kernel-side — FUSE honouring `IOCB_NOWAIT` on its
async direct-I/O path so io_uring submits inline — and belongs with the fuse maintainers; on our
side the matrix's single-ring io_uring rows (`q16j1`, `q32j1`) are read as that shape, and an
io_uring application wanting bandwidth through the kernel mount uses a ring per thread.

### Depth sweep: where the kernel FUSE path saturates (`/build/perf/mx/depth-030/`)

4 KiB random reads on the plain mount, equal in-flight counts across the engines (one-off through
`perf_mount.sh --ram --fresh` under the gate lock, 20 s rows, cooled to 70 °C before each):

| in flight | io_uring, 4 jobs | psync, N threads |
|---|---|---|
| 32 / 64 | — | 788k (p50 28 µs) / 829k (44 µs) |
| 128 | 1.16M (p50 101 µs) | 897k (77 µs) |
| 256 / 512 / 1024 | 1.16M (200 µs) / 1.18M (428 µs) / 1.17M (872 µs) | — |

The FUSE path's ceiling on this machine is ≈ 1.17M 4 KiB reads/s; io_uring reaches it from 128 in
flight and more depth only adds queueing latency, while psync climbs more slowly with threads (each
op pays a thread sleep and wake). The matrix's psync rows cap at `nproc` = 32 threads, so its
"QD32 × 4" psync cell is 32 in flight against io_uring's 128 — the engine comparison in the matrix
is also a concurrency comparison. The ring's 2.6–3.0M is ~2.5× the FUSE ceiling. (The psync rows
ran at 78–79 °C, inside the governor's level-1 band.)

## mdtest with and without the shim (`/build/perf/mx/mdtest-030/`)

`mdtest -n 10000 -u -i 1`, 32 ranks (`--oversubscribe`: Open MPI 5 counts the 16 cores), 320k files,
one iteration (±10 % is noise), each leg from ≤ 70 °C on a fresh set; "+4 KiB" = `-w 4096 -e 4096`.
k ops/s; October = `rung-10-perf-matrix-9811f84.md` (7.3.0-sqz, uncapped).

| op | FUSE | ring | direct | FUSE +4 KiB | ring +4 KiB | direct +4 KiB | Oct: FUSE / FUSE +4 KiB / shim +4 KiB |
|---|---|---|---|---|---|---|---|
| Directory creation | 217 | 209 | 226 | 183 | 202 | 240 | 281 / 283 / 295 |
| Directory stat | 4,141 | 6,464 | 11,493 | 8,268 | 8,695 | 14,857 | 9,537 / 8,693 / 78 |
| Directory rename | 208 | 187 | 200 | 183 | 171 | 219 | 265 / 271 / 34 |
| Directory removal | 216 | 213 | 203 | 208 | 186 | 225 | 274 / 279 / 37 |
| File creation | 204 | 110 | 88 | 71 | 44 | 41 | 241 / 25 / 23 |
| File stat | 9,105 | 5,145 | 9,123 | 1,466 | 1,391 | 1,081 | 9,643 / 1,977 / 1,849 |
| File read (open+close) | 841 | 197 | 215 | 709 | 183 | 158 | 875 / 889 / 245 |
| File removal | 249 | 214 | 280 | 237 | 203 | 194 | 304 / 333 / 281 |

- Plain FUSE against October: mutations 0.77–0.85×, stat and open/close 0.94–0.96× — the legs ran at
  76–83 °C (the governor's levels 1–2) where October was uncapped; the same ~0.8× the cap costs on
  every CPU-bound row today. File creation WITH data is 2.8× October (71k vs 25k).
- The shim's October collapse on directory stat/rename/removal (78k/34k/37k) is gone: parity now.
- THE FINDING: under the shim, open+close runs at 0.23–0.26× of the kernel mount (unchanged since
  October's 0.28×) and file creation at 0.43–0.54×. Per rank ≈ 160 µs per open+close against ≈ 38 µs
  plain: every `open` of a regular file on the mount pays `classify.classifyAndBind` — `fstat`,
  `F_GETFL`, then a synchronous BIND to the daemon carrying the fd over `SCM_RIGHTS` (the daemon
  installs it, screens it, closes it, replies; serialized on the session's ctl lock), `lseek` for
  the offset mirror — and an UNBIND at close, whether or not the file is ever read or written.
  mdtest's open/close and create phases never are. Not a regression; a limitation October named
  ("the shim's open path needs to get cheap before mdtest-style workloads can use it") and this
  measures. The fix: bind at the FIRST DATA OPERATION (the charter §7 screen unchanged, just later),
  with the open recording only a candidate cell and a negative verdict cached per fd — a rung on the
  shim's fd table (a model-checked core: dup siblings, the fork epoch and the offset mirror all key
  off bind time).

## The "parky leg" resolved: the first timed row paid a cold read cache (2026-12-08)

In the lazy-binding A-B-B-A one ring QD1 leg per side ran 20–35 % low (eager A3 373k, lazy B6 291k)
with the service thread parking 2–5× more per op. Three experiments on fresh mounts
(`~/tmp/suites/perf030/placement*.sh`, `/build/perf/mx/placement/`): ten fio sessions on one daemon
— the FIRST slow (329k, the client parking on 6 % of ops), the next nine 470–509k with none; CPU
sampling of the fio thread and `sqz-ipc-svc` — shared-core samples 0–11 %, so not placement;
quiescing the daemon after the lay-down (`sync -f`, staged bytes 0 at once — the O_DIRECT lay-down
never entered the write cache) — no change. The per-leg counter deltas named it: the first leg made
`ipc_fast_path_miss_demotions` = `ipc_dd_read_serves` = **262,144** device reads, exactly the 1 GiB
file's block count, with 6,468 ring parks; legs two and three made none. The lay-down's O_DIRECT
writes land on the device, the daemon's read cache is cold, and the first pass over the file misses
every grain: ~10 % of a QD1 leg's ops at a ~20 µs device round trip each, on which the client parks
(past its spin window) and the service thread parks on CQEs. The matrix's `rr4k-q1j1` is always the
first row after the lay-down, so every such cell carried the drag, by an amount set by the file size,
the row length and how the misses interleaved.

Fix (`fe41fbfe`): `matrix.sh` runs a warm pass after the lay-down (`MX_WARM`, default on) —
sequential **4 KiB** reads at depth through the row's path, because the read cache deposits ranged
windows ≤ 64 KiB and leaves whole-block fills to the hot tier (`read_cache.zig`), so a 1 MiB pass
would warm a different tier than the 4k rows read. Six fresh-mount ring QD1 legs with it:
478k / 467k / 466k / 466k / 462k / 450k — a 6 % spread, the client parking on 0.000 of ops in every
leg, the service thread sleeping on 0.5 %. Not a daemon mode; a measurement artefact, closed.

## Reading

- The direct arm is at v0.2.0 parity on every row (0.90–1.07). The ring is at parity on 4k reads,
  above on 64k, at parity on sequential.
- The one row below both references on both the FUSE path and the ring is 4k randwrite QD1. It
  runs right after the hottest ×32 read rows; its number rises with a colder start (FUSE 57k → 72k,
  ring 89k → 99k) and the governor still capped part of each cold row, so what remains (ring 0.90–
  0.92 of the references) is within the cap's cost. A same-day A-B-B-A against v0.2.0 (the dist
  binary is built in `.wt-v020`) is the only way to separate code from clocks on that row; not run —
  the owner asked for 0.3.0 rows, the references are on record.
- Not measured: mdtest (metadata) under either arm.
