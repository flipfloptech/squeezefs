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
  `c418023e`): its phase-4 entry-count bound. 2026-12-03: a ledger row
  (`docs/gates/flakes.md`) and a diagnostic (below); most likely a LOST
  acked name after the supplier's kill.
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

**F12/F14 fixed (2026-12-03 20:5xZ)**: `docs/evidence/f12-f14-idle-clock-at-admission.md`.
The door stamped a holder op at ADMISSION; a committer that had waited on
a dead manager's wire timeouts (10 s each, in series under a gate's
contention) before its commit refreshed the slot's idle clock tens of
seconds after its client's op, so the idle flip (two 40 s epochs) landed
past the row's window and the cadence never attempted the release. The
note now carries the op's ARRIVAL (`tx.DoorTokens.since_ns` from the first
take, `Door.enterSince`, `noteHolderOp` counting a past stamp in `prev` and
never rolling the window back). Two red tests; the slot plane green; the
F12/F14 rows 5/5; the full gate 75/75. Landed as `1932d3fe` (+ `126283d1`,
the row's hash); the ledger row leaves after the train's three greens.

**The ledger is a defect queue (owner ruling 2026-12-02), audited
2026-12-03.** The train's 22 reds in the 124 runs since 2026-10-24 all have
a landed fix except ONE: the shared-hot-directory row's phase-4 bound
(above). Of the two old rows: "A DEAD MANAGER HOLDING A STRIPED HOT
DIRECTORY" — 0 of 131 logs since its fix `13e3334` (124 runs, 101 green,
43 heads) — is retired on those numbers (owner: "no objections run with
it"); "THE TWO-DAEMON MATRIX … umount A wedged 32 s" was never seen on the
local venue (218 logs) — its three sightings were the aarch64 VM's, after
the clock-read cuts (`57d9090`, `fa3fe60`, reverted for the move in
`286152b9` and owed a re-landing). The shared-hot row: in 101 passing runs
the phase-4 listing exceeds the counted names by 0 (57) or 1 (44), never
2, so the red most likely fell SHORT — a counted (acked) name missing
after C's kill, the C17 class; the failing run printed nothing, so
`reportHotCounts` now names each storm's missing and the uncounted
entries, stats the missing on A and prints A's recovery/cross-owner
counters when a bound fails (red-first is not possible without a repro:
the diagnostic is the first step). The clock cuts are re-applied on
`fix/clock-read-cuts` (`~/tmp/wt-clockcuts`; the conflicts were `dev`'s
`boottimeNs`, the RELEASE-never-meets-a-full-lane test, and three stamps
`dev` added — resolved to `dev`'s code on the coarse clock); `dev` has
added fine reads on the hot path since (`worker.zig:2934` stamps each
pass fine while the other pass stamps are coarse), so expect the budget
test red there first. Plan: after the train's 3/3, loop the shared-hot
row (~35 s each) with the diagnostic; build the clock-cuts branch, run its
budget test and the clock tests, loop both matrix rows a few hundred times
(the rig captures every thread's user stack on a wedge); a sighting names
the step, a clean loop retires the row and re-lands the cuts (full tier).
The row alone passed twice with the diagnostic in (phase 4 at 100–106 k
entries; `~/tmp/suites/k74/hotrow/`); its one red came under a full gate's
contention, which every train run supplies — so the diagnostic rides the
train. Observation: `zig build smoke -Dtest-filter="smoke: THE SHARED HOT
…"` ended "failed command" with every test passing and no error text,
while the same binary run directly exits 0 (41/41): a runner/listen-mode
quirk with a filtered smoke step, not chased (seen again on the
clock-cuts branch's matrix build: both rows' content printed, "failed
command", no error text).

**The clock budget on today's `dev` (2026-12-04, `fix/clock-read-cuts` =
`dev` + `57d9090` + `fa3fe60`):** the budget test is RED at **6807 fine
clock reads over 256 requests — ~27 per 4 KiB O_DIRECT request** (October:
~6–10 before the cuts, ≤ 1 after them). `dev` has grown fine reads on
the request path since the revert, so re-landing the two cuts alone is far
from the budget: a perf item of its own. October attributed reads by call
site with `scripts/perf/clockreads.sh` (a perf tracepoint on
`clock_gettime`), which needs a host whose clocksource has no vDSO mode
(kamrui's HPET); on this TSC host the reads never enter the kernel. Two
ways forward: switch the clocksource to `hpet` for the measurement window
(`/sys/devices/system/clocksource/clocksource0/current_clocksource`; host-
wide, so between gates only), or a test-build call-site histogram in
`clock.read` (`@returnAddress()` into a small table, the budget test
printing the top sites on failure, symbolized with `llvm-symbolizer`
against the test binary) — host-independent, preferable. The matrix-wedge
loop ran on the branch regardless: **400 runs of both matrix rows, 0
wedges** (40 alone, 150 beside a full gate, 60 beside two smoke loops, 150
beside a second gate) — the row is retired as unreproducible on the venue,
its capture armed (`docs/evidence/flakes-ledger-audit-2026-12-03.md`). The
branch's two gates: the first red on the budget test, the then-unfixed
door test and ONCE on "FALLOCATE — EVERY MODE'S LAW" stage 6 (the hole's
write on the full store not refused); the second (rebased onto
`bac04e2c`) red on the budget test alone. The FALLOCATE sighting is not
attributable to the cuts (`dev` 0/124 gates; an A/B of the shard under
load 8/8 vs 8/8); the stage's script now says how the hole's write ended
and runs the reservation's write either way. F12/F14 were retired after
3/3 on `bac04e2c` — and **F12 missed again on `cd1e0cf9`
(2026-12-04T05:54Z)**, after 13 consecutive greens on `1932d3fe`: the
same diagnostics, so a second cause. Read from the code
(`docs/evidence/f12-f14-cadence-kick-under-park.md`): on a joiner the
cadence's kick rides `onCheckpoint`, which a HELD page write ends before
the kick; the tick kicked only under `succession_reassert_growth`, set by
the member-fence beat only when `wantsRegister` (a readable report AND no
writes outstanding) — with growth deferred the flag never set and the
cadence got NO pass during the hold. Fix: `JoinedSet.tickKicksCadence`
(pure; tie test red→green) — a tick under a succession park with no landed
cycle kicks the cadence. Counters `slot_cadence_passes /
idle_candidates / release_attempts / busy` ride the row's diagnostics and
its done line; the row alone with the fix: "cadence under the hold: passes
120 -> 850, release attempts 322". The row is back in the ledger until the
train's three greens on the fix. The queue: that row and the shared-hot
directory's phase 4.

**Cause 3 (2026-12-04 ~09:00Z):** the first gate on `641fee28` missed F14,
and the counters said it all — `passes 703, idle_candidates 3,
release_attempts 1, slot_cadence_busy 1, deferrals 0`: the attempt is
STUCK. `cycleOnce` → `checkpointNow` takes the SMO lock uncancelably, and
the checkpoint task holds it through its cycle AND `afterTick`, where the
joiner's GrowRing wire call to the stopped manager parks 10 s a tick.
Fix: `checkpointNowWithin` (the lock polled to the handover's drain bound,
else `HandoverDeferred`; `slot_cadence_smo_waits`; tie test);
`docs/evidence/f12-f14-cadence-smo-lock-bound.md`. On a miss the rows now
print J's threads (`core/testkit_threads.printWedge`, the matrix-wedge
capture shared). Also landed in the same push: the racing-mount fix
(`proc.stickyExiting`, below), 40/40 on the row.

**"A MOUNT THAT RACES THE PREVIOUS UNMOUNT" (generic/604), the
single-writer arm**, red once in the full gate on the cause-2 tree (0 of
224 train runs): the racing mount refused EBUSY 6 ms before the exiting
holder's supervisor released the lock. The refusal text proves the last
round judged the holder LIVE (`squeezefs` true, not exiting) — a round in
the holder's last milliseconds whose `/proc` reads tore (the verb's cmdline
or the mount table). `proc.stickyExiting`: a pid once judged exiting keeps
the judgement while it holds the lock, under the 36 s ceiling (tie test
red→green). Note: the user-level `zig` on this host is now 0.17.1 (mise);
root's — the venue's — is 0.17.0, which the gates use.

**"FALLOCATE — EVERY MODE'S LAW" stage 6, settled (2026-12-04 10:3xZ):**
the full gate on the cause-3 tree met it a second time, with the clearer
script in: `filled 20; df 376832 0` then `hole: written` — the 4 MiB write
into the sparse hole SUCCEEDED on a store with nothing available. The space
was the `rm -f fill$j` of the partial last fill file a line earlier: its
landed blocks and staged bytes free asynchronously, and under contention
the slower `dd` ran after that free landed. A correct write; the row's
assumption was wrong. The partial file now stays (nothing in flight, the
store exactly as full as the fill left it); the row passes with `hole: dd:
error writing 'hole': No space left on device`. Not a product defect; no
ledger row.

**12:45Z: the train 3/3 on `1e123a3c`** (`eca44a7f`). F12/F14 (three
causes) and the racing-mount row retired; the ledger holds ONE row, the
shared-hot directory's phase 4, its diagnostic riding the train.

**15:53Z: F12 missed on `e4adf7f2` — a FOURTH cause**
(`docs/evidence/f12-f14-cadence-fiber-flag.md`): `smo_waits 0`, the attempt
stuck in step 0 (the time-refinement drain) until the park's poison freed
it. `park_reclaim.serve_must_not_wait` is a threadlocal and the cadence
pass is a fiber on the two-thread meta lane: it suspended on the handover
lock, resumed on the other thread without the flag, and its drain commit
waited the park out. Fix: `Fiber.no_park_wait` rides the fiber;
`park_reclaim.mustNotWait()` reads either carrier; tie test red→green. The
thread dump showed its limit (a parked fiber's frames are on no thread's
stack); the log's step-0 line named the step. The row is back in the
ledger until the train's three greens on the fix. F12 and F14 green alone
and in the full gate on the fix (74/75).

**Two more reds on `e4adf7f2` (16:53Z), the train parked:** (1) **F7a** in a
NEW shape — `drain refusal, inflight writes 0` → `DrainWindowMissed` —
twice in two full gates since the Y guests came up (0 of 224 before): the
rig polled the flood's refusal and then read null_blk's in-flight count, a
60 ms window observed from outside under load. Now judged from INSIDE the
flood (`FloodCtl.inflight_at_refusal`; F7b the same; the guest flood
reports its live threads): 31 at the refusal where the outside view read
30, 11 and 0. (2) **shim "RING APPENDS ACROSS TWO MEMBERS LOSE NOTHING"**,
first red in ~226 runs: after B's deliberate eviction and re-join the
appended image differs 27 bytes in — an acked ring append lost or
misordered across the eviction (§BS). A ledger row; a product durability
class to chase next: the row looped under load with the image dumped on a
miss. The two Y guests stay up (the venue's load now includes them).

**20:00–21:00Z, the loops:** the shim row 660 runs and the cross-member
delete row 150 runs, both directly beside the train's gates (the
`matrix-loop.sh` pattern; `~/tmp/suites/k74/{shimring,estale}/`): ALL
clean. Neither reproduces alone under load; both single sightings were
inside a gate SHARD, so the next lever is the shard's context — the
neighbouring rows in the same process (the shim shard's eviction and kill
rows; the smoke shard's) — looped whole when the train idles. The cost:
while those loops ran beside the train, `c84b5fc3`'s third gate went red
on **F3** ("writer_guard_fenced never reached 1" 30 s after M0's SIGCONT,
M0's log silent after bring-up): one sighting under the author's extra
load, not a ledger row unless the train sees it unloaded. Lesson re-learnt:
do not loop beside a train that is counting a head's three greens.

**22:45Z: F12 a fifth time (`c84b5fc3`, causes 1–4 in)** — the same
counters plus `meta_kv_journal_full_stalls 2`: the park gate was RUNNING
(the reclaim admitted; only the PR re-registration held), so the drain's
commit passed pre-admission and stalled on J's FULL ring, whose growth
cannot land under the hold (`admitUserBudget`'s full-ring stall). Cause 5:
`conveyor.Deps.must_not_wait` asked before the stall → `Deferred`
(`meta_conveyor_must_not_wait_refusals`); installed by the backend from
`park_reclaim.mustNotWait`; conveyor tie test red→green;
`docs/evidence/f12-f14-full-ring-must-not-wait.md`. Cause 4's reading
("the park gate's wait") was one layer short: the poison freed the drain in
both runs, and the park gate was only the first of two waits on that path.

**Dec 5, 04:12–07:15Z (the train idle at 3/3 on `34a8861a`):** 12 rounds of
the smoke+shim phase alone (green) and 4 full gates — gates 1–3 green,
gate 4 **F12 a sixth time**, same counters, no refusal counted:
`41a2f9ae` had asked the predicate on the conveyor PASS's fiber (the pass
parks the batch; the committer waits for its ack). `991bc3ce` asks at
`Conveyor.commit` on the committer's fiber (`JournalCore.wouldAdmit`);
F12/F14 green alone and in a full gate (75/75). The conveyor harness runs
the pass inline and cannot tell the fibers apart — the row is the proof;
the train's three greens on `991bc3ce` retire it. None of the other five
open rows missed in those 4 gates + 12 rounds.

**The clock-read cuts re-landed (`198a38a9`, `54f71c22`, `1df5d03f`;
`docs/evidence/rung-10-clockreads.md` §Re-landed).** The budget test was
red at ~27–50 fine reads per request; `clock.FineSites` (call-site
attribution in test builds) named `spinForOwed`'s loop for 91 %. The
October cuts had put the bridge births on the coarse clock, which the
owed spin's µs predictions cannot feed; now the births, the spin, the
round trips and the scan's ages are on the phase clock, with a coarse twin
for the one cross-thread span. Budget green (≤ 1 per request); perf A/B
back to back against today's `dev` under the same thermal cap: parity,
7–17 % less CPU per IO at QD1; the full gate 75/75. Note: today's `dev`
measured 0.75–0.80× the Dec-2 baseline because the thermal governor held
the host at 4.0 GHz (level 1) through the sessions — perf baselines need
a governor at level 0 (`journalctl -u sqz-thermal-governor` in LOCAL time).

**PR-7 item 3's second half landed (2026-12-04):** the cross-host Y rig —
`docs/evidence/pr7-cross-host-y-rig.md`. The rig and the nvmet target on the
laptop (identity A), identities B and C in `sqz-y1`/`sqz-y2` (one NVMe host
identity each under Y) over tcp on `incusbr0`'s address; a `Host` routing
tag on the fidelity rig's connections and daemons, every guest action
through `incus exec`; one knob `SQUEEZEFS_TEST_FIDELITY_HOSTS` (off in the
gate); `scripts/dev/y-rig cross` runs F1–F5, F7a, F13. All seven green
across the hosts and in the gate's shape; no product defect surfaced. The
release criterion (§8.4 item 4): `y-rig cross` green once per release on
the shipped kernel. The guests stay up (`y-rig down` removes them).

## The v0.3.0 window (2026-12-05/06, on 7.4-rc5 + the ring-abort fix as a rebuilt module)

The owner's rulings: "we don't care about 7.3.1 anymore. we are 7.4 and
forward now" (the floor moved: `b44b64a3`, decision 0003 §DB.7) and "run
the v0.3.0 window". The suites on `b44b64a3`'s gate-profile binary
(`~/tmp/suites/v030/`): **pjdfstest, mdtest, tarx, LTP fs, LTP syscalls
(2 adjudicated ids), xfstests `-g auto` (6 adjudicated ids) — three
consecutive clean runs each.** `y-rig cross`: **all seven rows green**
(F1 F2, then F3 F4 F5 F7a F13 alone). What is NOT yet there: the train's
three greens — F12/F14 missed four more times (seven and eight; the
eighth a NEW shape: a `create` at the move gate 90 s then EIO), the
"early claim probes" bring-up bound twice, the evicted-unlanded reason
text once, all under load. The load: the libvirt VMs **`oss1`/`oss2`**
(the owner's), up since Dec 3 10:29 local at ~60 % of a core combined and
~13 GB — the venue's steady load factor since the timing reds began; asked
the owner to stop them for the window. The Y guests are now up ONLY inside
`y-rig cross`'s venue slot (it held the venue between rows before, and a
gate ran beside the guests). Tools landed for the next miss: the
parked-fiber dump on SIGQUIT (`595d13b4`, every lane fiber's frames from
its saved context — a thread dump cannot see a parked fiber), run by the
F12/F14 diagnostics, the fill failures and every `awaitLog` timeout. The
release act waits for the train's 3/3; v0.3.0's evidence binary for the
suites is `b44b64a3`, with diagnostic-only commits after it.

**Released 2026-12-06 13:30Z: `v0.3.0` = `162e1e43`** (the train 3/3 on its
parent `ab1bd81b`; `scripts/release.sh 0.3.0` dry-run then real; the tag's
message carries the verdict, the kernel's one named deviation, the
evidence binary, "over v0.2.0" and the open rows). Between the floor commit
and the 3/3, 15 gates ran with 9 reds across five rows under the oss VMs'
load; the dumps built on the way (parked fibers across every lane, the
journal-lane census) named the bring-up hang's wait: a mount parked on a
journal-lane write the lane never submitted — the first thing to fix after
the release. The play mount (`/mnt/sqz`, `squeezefs-play.service`) runs
the v0.3.0 dist binary.

**The play mount's empty remount (2026-12-06 13:4xZ) — investigated, not a
loss finding so far.** After `systemctl stop` (the orderly umount REFUSED:
"busy, 1 holder: pid … (fish) cwd") systemd killed daemon AND supervisor;
the next mount came up with 1 inode, 0 dentries (fsck on the preserved
images, `/var/lib/squeezefs/play-evidence-20261206T1343Z/`). The same shape
on a scratch set — create, 20 s of checkpoints, `kill -9` daemon +
supervisor, remount — keeps every file. The root directory's mtime is
2 h after my creates and the set grew to 66 trees: the owner's own
session in that mount is the author of the empty root — the owner
confirmed ("I was playing on the mount … had removed the majority of the
data"); no loss, the evidence copies removed. The
unit now stops with `squeezefs umount --lazy` (drains and exits; a cgroup
kill after a refused umount throws the write cache's RAM residents away —
the ext4 posture's unsynced tail) and `TimeoutStopSec=180`. Note the
`next_ino 2` in a mount line is the slot's own counter, not the set's
population.

**F12/F14, cause 6 (2026-12-06 ~20:00Z).** The first parked-fiber dump
(the tenth miss, F14 on `6c8e8bc7`) named the wait the counters could not:
the cadence pass parked in `releaseForCadence → transfer →
drainPendingTimesOfSlot → drainTimesBatch → lockPlan →
acquireGuardUncancelable`, behind the mount's TICK drain holding the same
inode guards while parked on the ring's admission (full under the hold).
The handover's step-0 drain now takes its guards try-only (`tryLockPlan` →
`dlm.tryLockMany`; a contended batch stays parked for the next drain,
`fuse_times_drain_lock_busy`); kv_fs test red→green;
`docs/evidence/f12-f14-handover-drain-guard.md`. The eleventh miss (the
train's 19:31Z run, same head, no fix) dumped the SAME two fibers. F12 and
F14 passed on the fix, and its full gate ran before landing.

**F12/F14, cause 7 (2026-12-06 ~22:40Z).** The train's third gate on
`58a6b26d` (cause 6 in) missed F14 in a new shape: `handover 0` Held
returns over 985 GrowRing ones — the release attempted every tick
(`HandoverDeferred`) but never met the device. `transfer` step 1b waits,
bounded, for every commit admitted at the slot's door; the one in flight
is the succession park's own (the tick drain's commit, its pass parked at
the ring's admission behind the growth the fenced device refuses: "N
commit(s) in flight (acks held)"), so step 1b deferred for the hold's
duration. Cause 6 let the cadence reach step 1b; step 1b met the same
parked committer through the door. Fix: under a park the release goes on
to the device (`Steps.parkHoldsCommits` = `be.joined.?.park_gate.isParked()`,
counter `slot_handover_drains_under_park`), meets Held and releases its
locks as decision 0004 §8.2 says; a new step 2c re-checks the door before
the page so a release still completes only with nothing in flight; handover
test red→green (`docs/evidence/f12-f14-handover-drain-under-park.md`); the
F14 row prints the cadence's counters in the `HeldReturnsShort` shape too.
Seven causes now, each exposed by the previous fix; the pattern is one
hold-time wait at a time surfacing in the cadence's single pass. The train
went 3/3 on `a3d3d24b` (00:00Z–00:48Z Dec 7): the row was RETIRED (the
dated paragraph in `docs/gates/flakes.md`) — and came BACK at 02:17Z, a
thirteenth miss, with the counters now readable in this shape:
`drains_under_park 19, deferrals 19, handover 0`. The release passed step
1b under the park and deferred at the new step 2c without touching the
device: the slot's tree was quiescent (the fill's commits stuck), step 2
needed no cycle. CAUSE 7b: under a park one cycle now runs regardless —
the fenced device answers Held there (the row's expectation) and 2c keeps
a release from ever completing with the park's commit in flight. Test
(quiescent-tree case) red→green; F14 (488 handover Held returns) and
F12 green, the full gate 75/75; landed `f1640327`. The train 3/3 on
`8b3512a4` (02:55Z–04:17Z Dec 7): the row is RETIRED again.

**The ENOSPC full-store row (the same red gate, 2026-12-06T19:31Z): a new
product row, cause OPEN.** The fill refused ENOSPC at 3,670 files with
17 MiB available afterwards — the write right after the drain armed (3,670
× 132 KiB is exactly 7/8 of the 540 MiB bound; the bound is fleet-shared, so
the loaded venue put it at the fill's edge). My first cause — the open
packs' room double-counted at a pass's start — is RULED OUT: the plane
promotes under one pack scope (one open pack per data volume, under 2 MiB)
and the 32 evictors promote inline (≤ 4 blocks in flight) against a
≈ 22 MiB deficit; two repros with the drain inside the fill (pinned budgets
840 and 1520 MiB) passed on the idle venue. Landed instead: one "write cache
claim:" line per refusal episode in the daemon's log with the arithmetic
(claim, resident, reachable free, each volume's supply words, packs,
promotions) and the row prints them on a miss. The open-room branch
(`fix/enospc-open-room`, worktree `.wt-enospc`: `roomCoversClaim`, a
`SQUEEZEFS_MEM_BUDGET_MB=840` drain-in-fill smoke row, the fill factored
into `fullStoreFill`) is shelved, not landed — a ≤ one-block honesty gain
that does not explain the miss; the red worktree `.wt-enospc-red` carries
the same row on `6c8e8bc7`. The ledger row says what is known and ruled
out.

**v0.3.0 perf rows (2026-12-07, `docs/evidence/perf-v030-rows.md`).** The
FUSE path (two sessions), the ring and the direct arm on dev `127953e2`,
psync 20 s rows, against the recorded `rk74` (Dec 2, uncapped) and `rv020`
sessions: no major regression. Direct at v0.2.0 parity on every row; ring
at parity on 4k reads, above on 64k; FUSE 1.05–1.29× the Dec 5 capped
sessions and 0.84–1.05 of the uncapped ones — the thermal governor (level
1 at 76 °C, level 2 at 82 °C, full clocks only below ~60 °C) capped every
×32 row and parts of the QD1 rows. The one row below both references is 4k
randwrite QD1 (FUSE 0.76 hot → 0.95 cold; ring 0.83 → 0.92), tracking the
start temperature; a same-day A-B-B-A against v0.2.0 (its dist binary is in
`.wt-v020`) would settle it. mdtest not measured. The playground runs the
same binary (`/usr/local/bin/squeezefs` = dist `127953e2`).

**mdtest with and without the shim (2026-12-07, `perf-v030-rows.md` §mdtest).**
Plain FUSE 0.77–0.96× October under the thermal cap; the shim's October
collapse on directory ops is gone; the finding: open+close under the shim
at 0.23–0.26× of the kernel mount and file creation at ~0.5×, because every
`open` of a regular file pays a synchronous BIND round trip (the fd over
`SCM_RIGHTS`) and every close an UNBIND. Owner: "if we have regressions or
serious issues they need to be fixed" → the next rung is LAZY BINDING in
the shim: `open` records a candidate cell (no syscalls), the first data op
runs `classifyAndBind`, a negative verdict is cached per fd; dup siblings
of a candidate share the cell so one binding serves the description; the
fork-epoch snapshot taken at open travels in the cell (a fork before the
bind leaves the mirror unarmed, as the model test says it must). Extend
`fd_table_model.zig` first, then the table, the e2e rows, then re-run the
mdtest legs for the proof. The gate train was stopped at 16:29Z for the
perf work (owner: perf first) and is not running; restart it after.

**Lazy binding, DONE (2026-12-07, `docs/evidence/il-lazy-binding.md`).**
`open` installs a candidate cell; the first data op binds under the
description lock (`classify.resolve` → `bindCandidate`); a negative verdict
sticks per fd; dup siblings share the cell; `State.probes` carries the
ladder's probes; the model `LazySeed` (its weakening fails). mdtest under
the shim: open+close 197k → 657k (ring) / 215k → 723k (direct), file
creation 110k → 150k / 88k → 179k. THE PROOF FOUND A SECOND DEFECT: the
client's spin regime (`client.zig` `last_op_parked`) was a one-way latch —
one park and the session spun the 256 floor for life, every op on the futex;
lazy binding exposed it (the first op races the service thread's spawn),
production stalls would have too. Fixed: an op that completes inside its
window clears the flag (test against the stub host, red→green). fio ring
4k reads, nine legs back to back against the eager shim: parity (QD1
448–465k vs 442–464k; depth 1.52–1.82M vs 1.53–1.85M), the client parking
10× less. Pitfalls met: a `-dirty` tree (ANY uncommitted file, docs too)
makes the shim refuse to pair → engagement 0 % → commit WIP on a branch
before any shim perf; a wrapper holding the gate lock must release it
before `quiet.sh`. Open: the daemon's service thread occasionally runs a
"parky" leg (2–5× sleeps/op; eager A3 373k, lazy B6 291k) — a daemon-side
mode for the perf queue.

**v0.3.1 (2026-12-07).** The owner: "tag this one 0.3.1 and push it once it
passes its gate." Landed `2983fb97` (gate 75/75), release commit `78f0008b`,
tag `v0.3.1` pushed with the verdict message — the full gate and the perf
proof; xfstests/LTP/pjdfstest and the cross-host rig NOT rerun for a
client-side point release, as the tag says. The train then went 3/3 on
`78f0008b` (20:23Z–21:53Z). The playground runs the 0.3.1 dist binary
(`/usr/local/bin/squeezefs`, `78f0008b300b`) since 21:01Z.

**The ENOSPC full-store row: CAUSE FOUND AND FIXED (2026-12-08,
`docs/evidence/enospc-own-carve-pending.md`).** Reproduced under synthetic
load (`~/tmp/suites/perf030/load.sh` + the pinned-budget row in
`.wt-enospc-red`, 1 miss in ~5 runs) and traced at the striped arm's
refusal: each volume's writer window empty with its first top-up in flight
— the holder had carved 64 blocks (population 65) that the writer had not
installed — so the supply read 64 blocks short per volume for the length
of the carve's journal record; the drain's first pack at the high water is
that first top-up. Fix: `HolderGrants.own_carve_pending` → `HolderView` →
`freeSupplyBlocks`/`usedBlocks`. Tests red→green; the loaded loop 40/40.
Pitfalls: a per-iteration `zig build` under load exceeded its timeout for
five hours (build once, unloaded); a scratch trace that cast the grant
source's ctx to `*WriterArm` crashed the daemon (production's ctx is
`plane_arm.ArmSource`, first field the arm). `fix/enospc-open-room` deleted
with this landing (owner: kept until the cause lands).
The train went 3/3 on `a47e9951` (08:03Z–09:26Z): the row is RETIRED.

**The eight open rows under load (2026-12-08, 13:00Z–14:40Z).** The ENOSPC
reproduction showed synthetic load provokes what the train sees once in
hundreds of runs, so every open row ran 25 rounds under `load.sh` (20 CPU
burners + 4 zram writers; `~/tmp/suites/rows/loop.sh`). Results: F3 failed
13/25 — NOT the ledger's bring-up hang but the row's own over-specified
assertion (the continued manager fenced by the page's term check instead of
a write's reservation conflict; both are the guard's designed paths; fixed
`84509d9f`, 10/10 loaded after). The shared hot directory failed 1/25 early
(8 s) and 0/15 on a loaded recapture — stays instrumented. The other six
(probes, evicted-unlanded, kill rows (a), the .stats herd, the
cross-member-delete ESTALE, the shim ring appends) 25/25 clean. The bring-up
hang shape did not appear in 38 loaded F3 runs. Pitfall: the loop's `~`
under `sudo` resolved to /root (no such dir) and the first campaign's
failure outputs were lost — absolute paths now.

**The two perf items (2026-12-08, `perf-v030-rows.md`).** (1) The service
thread's "parky leg" is the daemon's cold read cache after the O_DIRECT
lay-down: the first QD1 leg on a fresh mount read every block of the file
off the device once (262,144 `ipc_dd_read_serves`), ~10 % of its ops at
~20 µs; not placement, not the governor, not promotions. `matrix.sh` now
warms the files with a 4 KiB pass (`MX_WARM`, `fe41fbfe`); six fresh legs
450–478k with zero client parks. (2) The io_uring-on-FUSE single-stream
1 MiB gap is the one-ring submitter's task-work funnel (78 % sys at QD16 on
one ring vs 8 % on sixteen rings at QD1, pins/MiB 256 everywhere, the
daemon identical per request) — kernel-side; a FUSE `IOCB_NOWAIT` patch
would be the remedy. Both closed; the perf queue is empty.

**The shared hot directory's second shape (2026-12-08).** An orphaned gate
(the train monitor's ceiling killed the script mid-gate on `fe41fbfe`)
went red on it WITH the diagnostic: both suppliers served, one short —
`supplied 21 of 42, declined 1`. The protocol's law lets a decliner's batch
fall to the holder; the row demanded the exact split. `6541eabf`: the
supplier counts why a batch came short (`dir_stripe_supply_short_mint` /
`_short_write`), the miss prints both suppliers' counters, the row asserts
the law. 12/12 under load. The first shape (phase 4's count after C's
kill) stays open and instrumented. NOTE the monitor-ceiling hazard: a
train killed mid-gate leaves an orphan whose result reaches no ledger —
restart the train before its monitor's 10 h are up.

## Next

1. The shared-hot row: its next train sighting carries the lost names
   (`reportHotCounts`); then the fix, red-first.
2. (done 2026-12-05) The clock budget — re-landed, see above.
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
