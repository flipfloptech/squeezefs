# The v0.2.0 perf re-baseline and the lane gate's floor (2026-11-29)

The four columns of `rung-10-client-bypass-rows.md` and the direct arm of
`rung-10-client-direct.md` / `-writes.md` measured again on one day, one
build and one kernel: v0.2.0 dist (`24ae9ccc`), stock 7.3.1
(`7.3.1-1-omarchy-mainline`, `fuse.enable_uring=Y`), the workstation
(32 threads, 109 GiB), `scripts/perf/quiet.sh` holding the whole venue,
psync, 20 s rows, Tctl ≤ 70 °C before every row. Sessions
`/build/perf/mx/{ram-ext4,ram-sqz,ram-sqz-il,ram-sqz-il-direct}-rv020`.

| row (psync; 32 jobs unless QD1) | ext4 | FUSE | ring | direct | ring ÷ FUSE | direct ÷ ext4 |
|---|---|---|---|---|---|---|
| 4k randread QD1 (IOPS, p50 µs) | 188,375 (4.8) | 95,851 (9.2) | 475,905 (1.8) † | 172,500 (5.0) | 4.96× | 92 % |
| 4k randread ×32 | 2,232,210 | 682,767 | 2,907,508 | 2,229,137 | 4.26× | 100 % |
| 4k randwrite QD1 | 194,046 | 75,420 | 107,579 | 145,178 | 1.43× | 75 % |
| 4k randwrite ×32 | 2,666,475 | 593,437 | 888,409 | 2,151,653 | 1.50× | 81 % |
| 64k randread ×32 | 1,211,447 | 656,233 | 511,862 | 1,146,519 | **0.78×** | 95 % |
| 64k randwrite ×32 | 1,160,065 | 501,517 | 441,227 | 1,077,359 | **0.88×** | 93 % |
| 1 MiB seq read ×32 (MiB/s) | 94,525 | 88,769 | 88,874 ‡ | 93,384 | — | 99 % |
| 1 MiB seq write ×32 | 82,564 | 48,003 | 45,484 ‡ | 81,241 | — | 98 % |
| 4 MiB seq write | 63,719 | 40,699 | 40,068 ‡ | 59,916 | — | 94 % |

† the ring's resident fast path (reads: `fast_path` ≫ `dd` in the
engagement line); ‡ kernel-routed by the lane gate.

**What stands.** The direct arm is at 75–100 % of ext4 on every row,
reads and writes (wave 3's write lease is in this build). The ring is
ahead of FUSE on every 4k row and behind it on exactly the 64k rows.

**What moved since October.** Plain FUSE lost ground on the same rows
(4k read ×32 683 k against 1.19 M; 4k write 593 k against 789 k) and ext4
less (2.23 M against 3.05 M on 4k read ×32): the venue moved from the
patched 7.2.8-sqz kernel, which carried a FUSE series, to stock 7.3.1
in between. Part of the FUSE loss is the kernel; the 7.4 work should
measure this row set again.

## The block-size sweep and the gate (`MX_SWEEP=1`)

New rows at 8k/16k/32k/128k, both directions, the 64k row's shape
(q16 × j4): ring ÷ FUSE reads 2.25× / 1.87× / 1.22× / (kernel-routed),
writes 1.30× / 1.37× / 1.23× / (kernel-routed). The crossover is between
32 and 64 KiB for both directions. `kernelLaneMinDefault`'s model
(memBW × 2.3 µs / 2 copies) read ≈ 60 KiB on this box's 54 GB/s probe,
which already routes a 64k op to the kernel; the clamp's floor at the
slab (64 KiB) overrode it. The floor is now half the slab
(`perf/lane-gate-floor`): single-flight holds for any op ≤ slab.

Measured with the rebuilt shim (sessions `ram-sqz-il-rgate{2,3,4}`, the
64k rows kernel-routed, the 32k rows on the ring): 64k reads 517 k →
645 / 653 / 654 k (plain FUSE 656 k). 64k writes sit inside the day's
session-to-session spread either way: kernel-routed 377 / 380 / 460 /
479 k, ring 377–441 k over five sessions; an A-B-B-A within one window
(`ram-sqz-il-rw64-{A1,B1,B2,A2}`, the B legs under an explicit
`SQUEEZEFS_IL_KERNEL_LANE_MIN=32768`) read kernel +14 % (479 / 460
against 412 / 410 k). A per-direction gate (writes at one copy, twice the
size) was tried on a single 377 k kernel-routed reading and withdrawn by
that A-B-B-A. 32k rows stay on the ring (843–863 k reads, 526–580 k
writes).

## Next

The direct write arm closes writes for trusted clients; for the default
ring the 4k write rows (0.33× ext4) are the remaining gap, and the
per-op metadata cost (≈ 3 µs of KV lookups in the svc, ≈ 13 µs in the
FUSE worker) is the lever that helps both paths — an inode-layout cache
with a per-inode generation for the recheck. The 64k write row's spread
wants a cause before it is a number anyone leans on.
