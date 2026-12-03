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

## On 7.4.0-rc5 (rebooted 2026-11-30 11:34 EST): what the first gates found

- The seven `FUSE_SYNCFS` rows run for real and pass (the per-commit gate's
  skip ledger: 1 `no_kernel_feature`, multipath-tcp). The provisioning
  check is clean; `fuse.enable_uring=Y`, `multipath=N` held.
- **nvmet 7.4 changed P7** (`pr.c`: `holder == reg` → `holder == reg &&
  prkey == holder->rkey`): a holder's PRKEY-0 preempt under a single-holder
  type is Invalid Field now (the spec's arms) where 7.3 re-typed the hold.
  No product path sends that shape (takeovers are a non-holder's
  preempt-all under rtype 5 or keyed; convert-pr re-types with its own
  key); the matrix leg names the arm it finds (`edefdb2e`).
- **PR-7 step 1 and 2 landed** (`9aa48f68`, `cf83ca63`, `479a4bde`): the Y
  posture rule, provisioning, `scripts/dev/y-rig`, the image `sqz-y-guest`;
  `sqz-y1` runs 7.4.0-rc5 with native `multipath=Y`; **multipath-tcp
  passed in it** (the production posture's first green; R7 closed).
- **Two reds in the train's 7.4 runs** (the train is parked: red twice on
  `479a4bde`, it waits for `dev` to move):
  1. `[venue-exclusive] A FROZEN DAEMON NEVER HANGS THE HOST'S sync`
     (`edefdb2e` 18:00Z, `479a4bde` 18:56Z, and twice alone) — **diagnosed,
     a kernel defect**: `docs/evidence/k74-fuse-uring-abort-gap.md`. On the
     ring transport a request to an idle, stopped server is bound to a ring
     entry and dispatched as task work in the server's thread; the timeout
     abort sees it but tears down only `ent_in_userspace`/`ent_avail_queue`,
     so the sync is held until SIGCONT (the kernel's own ` ent-req-queue …
     state=3` log every 50 ms says so). The gap is older than 7.4 (6 lines
     differ in `dev_uring.c`); 7.4's FUSE_SYNCFS reach (`989db66818a4`) made
     a host-wide `sync` the caller. SIGKILL frees it in 45 ms, so a
     supervised mount's ladder bounds it (~32 s); a foreground mount is
     exposed. No classic-transport control is possible with our daemon (it
     writes `enable_uring=Y` itself). **Owner calls owed**: (a) send the
     upstream report (drafted at the end of the evidence note); (b) the
     row's posture on a kernel with the gap — recommended: when the hold
     passes the bound AND SIGCONT frees the sync AND the daemon logs the
     abort, the row names the gap and skips `no_kernel_feature` (the train
     tolerates it, `-Drelease-gate` does not: a release on such a kernel
     stays an explicit ruling); the contract stays live for a fixed kernel.
     Reproducer and captures: `~/tmp/k74/frozen/` (`kill-frees.sh`,
     `capture.sh`, `cap2.log`, `run{1,2,3}.log`).
     **Owner rulings (2026-11-30 evening)**: the row stays red until the
     kernel is fixed locally; we author the fix and the report. **Done**:
     the fix (`/build/kernel/mainline-rc/fix`, branch
     `fuse-uring-abort-pending-send`, the `0001-*.patch` beside it;
     described in the evidence note) runs on this host as a swapped
     `fuse.ko.zst` since the 17:01 EST reboot (stock kept as
     `fuse.ko.zst.stock`; `~/tmp/k74/fuse-patched/restore.sh`), and the row
     passes on it (sync back after 15.1 s; bound 45 s). So this host's 7.4
     venue runs ONE patched module until a kernel with the fix ships; the
     repo carries no patch (decision 0003 §DB). **Owed to the owner**: send
     the patch — replace the placeholder `Signed-off-by` address (the
     worktree's `git config user.email` too), then from the worktree
     `git send-email --to "Bernd Schubert <bernd@bsbernd.com>" --to "Joanne
     Koong <joannelkoong@gmail.com>" --to "Miklos Szeredi <miklos@szeredi.hu>"
     --cc fuse-devel@lists.linux.dev --cc linux-fsdevel@vger.kernel.org
     --cc io-uring@vger.kernel.org 0001-*.patch` (the `Cc: stable` trailer
     rides along).
  2. `THE JOBS MATRIX` (`479a4bde`, 18:31Z; the 18:00Z-start log): after
     `kill -9 mid-drain` and a clean `umount2`, the remount printed
     "mounted at" (pid 878946) and at the same millisecond its supervisor's
     first `stat(mp)` failed and the daemon's sideband `/dev/fuse` read
     returned a disconnect under the live mount ("the kernel ended the FUSE
     connection", the 135 s timeout nowhere near) — fail-stopped. (The
     `errno 19 (NODEV) is outside the table` lines in that log are the zcrx
     unit tests', unrelated.) Once in five 7.4 runs; the timeout machinery
     (`req_timeout.c`) is identical to 7.3.1, so no kernel-side lead yet.
     **Diagnosed and fixed (2026-12-01 early)**:
     `docs/evidence/k74-bringup-self-request-deadlock.md`. The bring-up's
     FUSE_SYNCFS probe (a `syncfs(2)` on our own mountpoint from the main
     task) blocked the main lane's OS thread while a job-fabric worker
     fiber on that same lane held a conveyor turn the probe's own commit
     then queued behind in the ring: a fiber/thread deadlock the kernel's
     135 s request timeout ended as a connection abort. 7.3 never
     forwarded the syscall. The three self-requests of the bring-up
     (`probeSyncfs`, `latchNoOpen`, `mountDevice`) now run on the
     blocking pool (`SelfRequest`, `sqz.runBlocking`): 40/40 green against
     13 hangs in ~110 runs before; the `SYNCFS_UNOFFERED` control was
     20/20. **Owner call owed**: the job fabric's fibers live on the main
     lane (`pickLane` keeps a `concurrent` spawn on its caller's lane) —
     any blocking call from `mountMain` freezes them; the note names two
     placement options. Captures and the temporary conveyor diagnostics:
     `~/tmp/k74/jobs/` (`hangs/`, `diag.patch`).
- `~/tmp/k74/gate1.log` (the first gate), `.gate-train/local-edefdb2e*`,
  `local-479a4bde*` (the train's runs).

## 7.4 train: 3/3 (2026-12-01 ~04:20Z)

`89213ca2` green three times in a row on `7.4.0-rc5-1-mainline-sqz-rc` with
the swapped fuse module (75/75 steps, 3904/4134 passed, 230 skipped each:
1945 s, 1506 s, 1549 s) — the release criterion on the new kernel, with
both 7.4 reds closed (the kernel's ring-abort gap by the local fix, the
bring-up's self-request deadlock by `89213ca2`). `.gate-train/ledger-v2.tsv`.

**One more red on the docs head `edba1116` (05:00Z), then 3/3 on it**: `THE
CONTROL ARM'S CLOSE DRAIN` — the remounted daemon panicked (integer
overflow) in `wire_plane.zig` `PeerLinks.count()` while rendering `.stats`
on a blocking-pool thread during its stop: the `umount` verb polls `.stats`
while the daemon stops, and a render handed to the pool before
`session.close()` outlived `wp.stop()` (the peer maps freed under it).
Fixed by `stats.Renderer.quiesce(io)` (an in-flight count + a closed latch,
Dekker-paired SeqCst; a unit test holds a render and proves the ordering)
called right after `session.close()` in the teardown, before any source a
render reads is stopped. The row ×3 green after. **`7b08d513` 3/3 on the
train (07:44Z)**: `dev` carries all three fixes with the release criterion
met on 7.4-rc5 (the swapped fuse module).

**2026-12-01 ~14:00 EST: an Omarchy update and reboot (not a crash)** applied
Omarchy's `99-omarchy-desktop.conf` for the first time: `net.ipv4.tcp_notsent_lowat
= 131072` (default unlimited). The kTLS e2e unit row (a single-threaded
1 MiB + 80 B frame written before it is read) then hung in
`sk_stream_wait_memory` every time (the train red twice on `5f2e9764`, whose
code was green before the reboot). Fixed by the wire owning its write
admission: `TcpLink.tune` (was `setNoDelay`; the dialer, the listener and
the e2e pairs all use it) sets `TCP_NOTSENT_LOWAT` back to unlimited per
socket beside `TCP_NODELAY`. The TLS e2e rows 3/3 under the host's 128 KiB
sysctl; the jobs-matrix row (remote worker over TCP) green. Lesson for the
venue: Omarchy's sysctl drop-ins apply at the next boot, after the update
that installs them.

## 7.4 re-verification (2026-12-02, chain `~/tmp/suites/k74/`)

pjdfstest, mdtest, tar-x 3/3 clean; LTP fs 3/3 and syscalls 3/3 (after a
venue artifact: an amdgpu `WARNING` tainted the kernel under `setsockopt06`,
a taint-watching test — not ours). fstests `-g auto`: the syncfs-law rows
(generic/065, 341, 342) ran for the first time and PASSED; **generic/627
FAILED** (fail-early at test 618 of 998) — a DATA-INTEGRITY defect, open:

- The test: fio libaio DIO random writes 4 KiB–8 MiB at iodepth 128 into a
  5 GiB `fallocate`d file with concurrent async verify. The verify read
  finds a 4 KiB header of ZEROS inside a block that was written. Four
  instances so far, every one a portion of ONE sub-4-MiB-block write
  (e.g. the last 64 KiB of a 940 KiB write; a stretch from +620 KiB of a
  2340 KiB write), the rest of the write intact.
- Not the kernel: the FUSE DIO path is identical between 7.3.1 and
  7.4-rc5 (a rename and one attr_version line); the ring code differs by a
  SETXATTR errno. Not the shim (the suite runs without `FSTESTS_PRELOAD`).
  Not the zero-copy hold-in-slot arm (`SQUEEZEFS_ZC_HOLD_OVERLAY=0` fails
  too: 1/60). Rate: ~1 in 7 under the harness's first-run-on-a-fresh-set
  (loop2 run 7), ~1 in 60 in the standalone fresh-format-per-iteration
  loop (`~/tmp/suites/k74/fio627.sh`), 0 in 41 on one persistent mount.
  So it is a latent race of ours that 3 clean v0.2.0 runs on 7.3.1 did not
  disprove (p ≈ 0.63 of three clean passes at 1/7).
- Fingerprint at failure (`.stats` kept under
  `/build/suites-disk/g627-manual-*/fail-*/`): every failing daemon logged
  the ONE `transport_lease_overlong` episode (a FUSE_WRITE payload lease
  held ≥ 1 s = admission backpressure), `write_pipeline_admission_waits`
  ~700, `mem_budget_pressure_bytes` 2.5 GB, overlay-class writes with ~500
  `overlay_gap_seeds` (150–175 MB of them RANGED from the device),
  `read_view_stale` ~1400, `rewrite_shadow_swaps` 3–4. The epoch module's
  own history names the shape ("its gap seeded zeros over acked bytes").
- **Decided (09:10Z): a STALE DIO READ, the data is intact.** At the moment
  fio reports the zeros the same 4 KiB reads back correctly (`ca ac 81 05
  …`, fio's header) buffered, direct, after `sync -f` and after a remount —
  two failures, both the same. No write is lost; a DIO read of an already
  ACKNOWLEDGED write (fio verifies completed I/Os) returned zeros for part
  of it: a read-after-write visibility defect on the DIO read path.
- **The trigger is concurrent host load**, not the kernel and not heat:
  0 in 210 fresh-mount iterations on an idle host (dense or sparse image,
  write cache 100 % or 1 %), then 4/80 and 2/80 with a gate running beside
  the loop. Reproducer: `~/tmp/suites/k74/fio627.sh 80` while
  `scripts/gate-train` (or any full gate) runs; each failure keeps the
  daemon log, `.stats` and the re-read verdict under
  `/build/suites-disk/g627-manual-<pid>/fail-<i>/`.
- **Found and fixed (11:5xZ)**: `docs/evidence/k74-generic-627-stale-dio-read.md`.
  A reader that had acquired the block's overlay record before its settle
  and saw it terminal after got `settle` from `Overlay.serve` for EVERY
  terminal state, including `fed` (the bytes now the epoch's shadow, the
  map flipped only at the epoch's save); the plane drained nothing and
  read the MAP — a fallocated block's reservation, zeros. Fix: a terminal
  record answers `none` (the seam's next step, the shadow's redirect, is
  the authority), and the plane asks the write side again after a drain.
  Red test in `write_side_view.zig`; the reproducer under a gate 0/200
  (4/80, 2/80 before); the full gate 75/75.
- Harness levers added for this (uncommitted): `SUITE_DAEMON_ENV` (knobs
  for the daemons a run starts, through the helpers' env file) and no
  stale-row verdict for an `FSTESTS_TESTS` subset.

**fstests `-g auto` 3/3 on 7.4 with `99c0f745` (16:16Z)**: 798 tests per run
(84–87 min each), the 6 adjudicated by-design rows each time, 0
unadjudicated; generic/627 and the syncfs-law rows pass. Every release suite
row is 3/3 on 7.4-rc5 (the swapped fuse module): pjdfstest, LTP fs +
syscalls, fstests, mdtest, tar-x. `~/tmp/suites/k74/*.log`.

**Perf on 7.4 (19:07Z, `c4a0ca20`, sessions `*-rk74` in
`/build/perf/mx/results.tsv`)**: the direct arm at parity with ext4 on every
row but 4k randwrite QD1 (81 %, as on 7.3.1) — 4k randread ×32 2.56M vs
2.61M, 64k randread 1.19M vs 1.24M, 64k randwrite 1.13M vs 1.04M, 1 MiB
seq read 95.4 vs 95.1 GB/s, seq write 81.2 vs 79.8; the ring 505k 4k QD1,
3.06M ×32×4; FUSE's 4k rows ~10 % above 7.3.1 (7.4's FUSE work). 4 MiB seq
write is down ~12 % in EVERY arm, ext4 included (host/kernel, not ours).
**The 7.4 re-verification is complete**: every suite row 3/3, perf at
parity, `dev` 3/3 on the train.

**Fixed (2026-12-03 01:2xZ)**: the sideband panic at unmount after a
re-join — `docs/evidence/sideband-finish-wake-cqe.md`. `finish`'s drain met
the ring's own wake CQE (requestStop's eventfd write landing after the
loop's last reap) and cast its `user_data` as a write cell. `finish` now
consumes the wake first and both drains name cells through `cellOf` (inside
the cells' range, never a cast of a foreign user_data). Red test in
`session.zig`; the row's binary ×1051 under contention clean (2/781 before).

**F12/F14 in progress (2026-12-03)**: the miss is the slots' IDLE FLIP
landing after the row's window. The cadence releases a held slot (forced
shrink to M=1 / LRU) only once `holderOps` is 0, and `holderOps` is
quantized in two T_idle/2 = 40 s epochs: a slot turns idle 40–80 s after
its last credited op. Passing runs (64/64 standalone, even beside a load
loop; `~/tmp/suites/k74/f12logs/`): the last op is the burst's, both slots
flip idle ~79 s later, the release is attempted on the next tick
("HandoverDeferred" under the hold) — inside burst_end + 102 s. The failing
train run (`local-99c0f7453fb9-20261202T112135Z.log`, "burst_end+102 s /
stop+112 s", 1128 drain deferrals vs ~730 in a pass) shows what passes do
not: J's wire calls to the STOPPED manager timing out in series (renew,
census, extent_grant, job_enroll, grow_ring, join — 10 s each) before the
T_self park and the reclaim against S. Hypothesis: ops credited AFTER the
burst (FUSE committers released from the succession park, or the reclaim's
own traffic) refresh the slots' idle clock late, so the flip lands past the
window. Needs a failing run with the per-tick trace: diagnostics are in the
tree (UNCOMMITTED, revert before any commit: `plane.zig` change-only
cadence trace, `handover.zig` credit-site trace, `door.zig` door-op
trace) and the whole nvmet tier loops with them beside a log copier
(`~/tmp/suites/k74/tier-loop.sh`, `f12-logcopy.sh`, logs under
`f12logs/fideli-<pid>/`). Candidate fixes once confirmed: the idle clock
must not count succession/reclaim traffic as holder ops (a product law), or
the row's window must cover T_idle + an epoch of jitter.

## Next

1. The F12/F14 no-handover miss (`docs/gates/flakes.md`: the grow loop's
   deferrals starve the slot handover under a full journal).
2. PR-7 item 3's second half: cross-host rows on two guests (`y-rig up 2`).
3. A v0.3.0 window when the owner wants one: the 7.4 rows above, the three
   fixes since v0.2.0 and the kernel patch's status upstream.
2. Done 2026-12-01: the kernel patch went out through b4's kernel.org
   relay (`b4 send`, identity `joberdorf@ddn.com`; the worktree
   `/build/kernel/mainline-rc/fix` is b4-enrolled; the O365 tenant blocks
   SMTP basic auth, so `sendemail.*` stays unset); the job fabric moved to
   its own `sqz-jobs` lane (the evidence note's last section), and
   `sqz-jobs` is a CPU accounting class (charter §9 amended, §DO.44).
2. The rest of the post-reboot checklist: the suites with
   `fuse_syncfs_reaches 1`, the perf row set on 7.4.
2. PR-7 item 3's second half: the cross-host rows across two guests
   (`y-rig up 2`; the target on the laptop's bridges or in a guest).
4. The inode-layout cache (perf step 3); F12/F14's next miss.
