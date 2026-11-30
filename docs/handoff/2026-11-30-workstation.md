# Handoff — 2026-11-30

Supersedes `docs/handoff/2026-11-25-workstation.md` for next action; that
note keeps the PR-6 landing, the §DO rows, the conformance pass, the
v0.2.0 release window and the flake investigations in detail.

## Current state

**`dev` = `origin/dev` = `75bcfd22`, tree clean, `v0.2.0` tagged at
`c8671bea` and pushed.** Every commit since has had its train count or is
under it now (`.gate-train/ledger-v2.tsv`; the train dies with the session
— after a landing, `scripts/gate-train` again).

Since the release (newest first):
- `75bcfd22` the landing-hold seam holds the checkpoint's node flush too
  (the replay proof's foreground arm found an acked create KEPT once: the
  write-back cache's flush carried it ahead of the held journal window).
- `66256d50` F14 shares F12's no-handover diagnostics.
- `ed3032c7` F7a's readers are four staggered streams (streams started
  together ran in lockstep on the 60 ms device and missed the drain as a
  cluster).
- `5032a952` **perf: the hybrid lane gate's floor is half the slab**, with
  an `MX_SWEEP=1` row set (`docs/evidence/perf-v020-rebaseline.md`).
- `bbab4f60` **fix: a slot release's drain of admitted commits is bounded**
  (`HANDOVER_DRAIN_MS`; the F12/F14 blocking point).
- `94c13e56` **fix: a rename that replaces a directory takes its `..` off
  the parent** (fstests generic/510).

## Performance (the re-baseline, 2026-11-29)

One day, one build, one kernel (stock 7.3.1), psync, 32 jobs, RAM-backed
NVMe: **the direct arm (`-o interception=direct`) is at 75–100 % of ext4
on every row, reads and writes** (wave 3's write lease is in). The ring
(default shim) is ahead of FUSE on every 4k row (4.3× reads ×32, 1.5×
writes) and was behind on exactly the 64k rows; with the gate's floor at
half the slab a 64k op routes kernel on this class: 64k reads 517 k →
645–654 k (FUSE's 656 k), 64k writes neutral inside the day's spread,
32k and below on the ring. Plain FUSE lost ground since October on the
same rows (4k read ×32 683 k against 1.19 M) with the venue's move from
the patched 7.2.8 kernel to stock 7.3.1 in between — a row set to repeat
on 7.4.

Next on the perf list: the inode-layout cache (the per-op KV lookups,
≈ 3 µs in the svc and part of the FUSE worker's 13 µs — the lever that
lifts the ring's ceiling and plain FUSE together); the 64k write row's
session-to-session spread (377–479 k either lane) wants a cause before
anyone leans on it; `scripts/perf/quiet.sh <session> <rep>` with
`MX_ENGINE=psync MX_COOL_C=70` is the shape, `MX_SWEEP=1` adds the
block-size rows.

## Open flakes (recorded, each with its last log)

- **F12/F14 (the idle rotor slot's handover never attempted while the
  member is held unregistered).** The unbounded drain was one real
  blocking point and is fixed (`bbab4f60`); F14 missed again after it
  (2026-11-30T05:55Z, `ed3032c7`), so another remains. Both rows now
  print the cadence's slot counters and J's slot-lease/membership needles
  on the miss (`printNoHandoverDiagnostics`); read those on the next one.
  Candidates: `holderOps` never 0 (two 40 s epochs; noted at door entry),
  `M` moved, the cadence not running, `transfer` blocked past step 1b
  (`drainTimes`, `beginRelease`).
- **The shared-hot-directory kill row**, once (2026-11-29T14:26Z,
  `c418023e`): its phase-4 entry-count bound.
- **The replay proof's foreground arm**, once (2026-11-30T08:11Z,
  `66256d50`): fixed by `75bcfd22` if the cause was the flush; watch it.
- Rate: about one flake per 8–10 train runs across these; none repeats
  on the same head twice in a row so far except F12/F14.

## Owed to the owner (unchanged)

The release gate's venue question (`-Drelease-gate=true` fails 13 venue
skips here by design: `FUSE_SYNCFS` ×7, `multipath=Y` ×1, harness-armed
×5 — a 7.4 kernel plus the multipath=Y posture and the seam knobs, or a
ruling exempting probe-named kernel-floor skips on the floor kernel); the
60 s idle-session hazard (`onManagerLinkLost` parks a registered host it
can never clear); the pinned slot-root memory observation (one 256 KiB
root per touched mint slot, outside the budget); the optional 16-loop
load; mdtest/tar-x ran at `SUITE_RUNS=3` (clean) but outside
`gate-release`.

## Kernel 7.4-rc5 is installed as the third boot entry (2026-11-30)

`scripts/kernel/build-host-kernel --local --flavour stock --kver 7.4-rc5`
(`921991f9`: an rc builds from the git tag Linus signs, verified by
makepkg's `?signed`; `c3f05838`: the stock flavour takes Omarchy's recipe
at the series' pin — HEAD grew out-of-tree modules and the first build
died in `make modules` of a source the derived package does not carry).
Installed: `linux-mainline-sqz-rc 7.4rc5-1` (+ headers), modules under
`/usr/lib/modules/7.4.0-rc5-1-mainline-sqz-rc`, the UKI
`/boot/EFI/Linux/omarchy_linux-mainline-sqz-rc.efi`, Limine's order
`linux-omarchy-mainline` (7.3.1, the default), `linux-mainline-sqz`
(7.3.1 stock), `linux-mainline-sqz-rc`. The venue's config checklist held
on 7.4 (FUSE_DAX is FUSE_VDAX there; 77 new options took defaults). The
build log: `/build/kernel/mainline-rc/build.log`. **Nothing rebooted: the
owner picks the third entry.**

**After the reboot into 7.4.0-rc5-1-mainline-sqz-rc, in this order:**
1. `uname -r`; `cat /sys/module/fuse/parameters/enable_uring` (Y);
   `cat /sys/module/nvme_core/parameters/multipath` (N — the drop-in is a
   cmdline, so it should hold); `scripts/venue status`;
   `scripts/dev/provision-local-venue` (the nvmet/brd/null_blk modules of
   the new kernel; it should no longer say the kernel lacks FUSE_SYNCFS).
2. `scripts/venue zig build --cache-dir /build/zig-cache-v2 gate --summary all`:
   the 7 `no_kernel_feature` rows on `FUSE_SYNCFS` run for real now (the
   two host-wide `sync` rows among them are `[venue-exclusive]`); the
   skip ledger should show 1 `no_kernel_feature` (multipath=Y). Then
   `scripts/gate-train` for the count.
3. The suites: pjdfstest, LTP, fstests `-g auto` once each (`SUITE_RUNS=1`,
   `SQZ_VENUE_TIMEOUT=28800` for fstests) — the probe should read
   `fuse_syncfs_reaches 1`, so generic/065, 341, 342 run; expect them to
   pass (their bytes were persisted by the sync alone).
4. The perf row set (`quiet.sh ram-ext4 / ram-sqz / ram-sqz-il /
   ram-sqz-il-direct`, psync): whether plain FUSE recovers any of the 4k
   ground lost since October (683 k against 1.19 M on the patched 7.2.8).
5. The release gate's in-process half (`-Drelease-gate=true`) then wants
   only `multipath=Y` (PR-7's posture) and the 5 seam knobs.

## Next

1. The post-reboot checklist above.
2. The inode-layout cache (perf step 3).
3. F12/F14's next miss, with the diagnostics.
