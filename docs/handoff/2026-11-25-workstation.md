# Handoff — 2026-11-25

Supersedes `docs/handoff/2026-11-20-workstation.md` for next action.
PR-5 remains on `dev` and `origin/dev` at `1c060920`. This work is PR-6
(decision 0004 §8.3). Do not start PR-7. Never push `feat/pr6` unless the
owner asks.

## Current state

**PR-6 landed on `dev` at `04c8990f` (2026-11-25), then the gate train
went red twice on it, both on F6; the fix `fix/succession-peer-key` is
fast-forwarded on top.** Load, eviction rows, the §DM churn unit, both
20-succession soaks and the landing gate (gate 6, 75/75 steps, 31 min)
are in `docs/evidence/pr6-load-and-soak.md`. Raw logs: `~/tmp/pr6-soak/`,
`~/tmp/pr6-gate/gate{1..6}.log`, `~/tmp/pr6-gate/f7a-*.log`.

**The F6 deadlock the train found** (`.gate-train/ledger-v2.tsv`
2026-11-25T21:56Z and 22:24Z; F6 passes alone and passed gates 5–6):
`parkForSuccession` marked every peer volume `reregister_pending`, and
only `successionReregister` clears it, which never runs for a registered
host. S preempts v0, J re-registers on v0, S preempts v1, v1's park marks
v0 again — forever. Decision 0004 §4.10 releases "once every joined volume
where the host was unregistered has re-registered", so a volume that
already did owes nothing: `JoinedSet.post_preempt_registered`, set by a
successful re-registration, cleared when the volume observes itself
unregistered; such a peer is still parked (the cross-volume hold) but not
marked. Red unit in `joined.zig`, F6 ×3, one full gate with `-Dfresh=true`
(75/75, `~/tmp/pr6-gate/gate8-f6fix.log`). The train re-gates `dev` from
here; it is running (`scripts/gate-train`, started this session).

**The F7a misses the train then found (2026-11-26, `9348ef6e` and
`724c0368`):** one run in three, `barriers 0, retries 0, read ok`, the
shape of every F7a miss since gate 5. Not timing: instrumented, the
drain reads made 20,077 getxattrs a second against 5 node loads, and
J's 65 mapped nodes were all PINNED with the seam's clock empty. On a
forest every mint slot is its own tree with a pinned root; the rotor
spread the fill's files over ~60 slots, so a file's slot tree was a
single root-leaf, pinned and unevictable. The fill now gives the two
files the drain reads twelve 60 KiB xattrs each so their trees split and
`user.p` lives in an evictable leaf; the reader runs one serial stream
per file from before the preempt-all until 1 s after; the F7a line
prints the node-cache and divert deltas. Alone 5/5 with 36–41 real
loads. **Observation for the owner:** a forest pins one 256 KiB root per
touched mint slot regardless of the node-cache budget — 65 roots, 17 MiB
resident, on a 1 MiB budget after 88 small files. By design (pinned
classes are exempt), but worth a look at production slot counts.

**The train's three greens (2026-11-27T00:03Z, 00:28Z, 00:56Z) stand on
`5b2f0ef7`** (`.gate-train/ledger-v2.tsv`; 1830 / 1476 / 1673 s). On the
way there `dev` moved four times after PR-6's landing: the F6 fix
(`97de559a`), the F7a storm (`9348ef6e`), the F7a pinned-root fix
(`724c0368`), the handoff (`49a77e87`) and F12's diagnostics
(`5b2f0ef7`); each move restarts the count. Across the 14 train runs of
2026-11-26 F6 never recurred and F7a never missed after `724c0368`.

**F12 flaked twice in four runs on `49a77e87`** (2026-11-26T21:43Z,
22:33Z), both at the wait for `did not land this tick (HandoverDeferred)`:
the cadence made no release attempt on the idle rotor slot inside the
20 s after the idle instant. A PR-5 row untouched this week (ten earlier
train runs and every gate passed it; alone it passes), so it is a flake
under a loaded gate, cause unknown — the 40-line tail was all growth-
drain spam. `5b2f0ef7` makes the failure path print the cadence's slot
stats (`slot_rotor`, forced shrinks, LRU releases, handovers, deferrals,
door parks/resumes, ring grows/deferrals, journal stalls) and J's slot-
lease and membership needles. Next miss: read those; the candidates are
the slot never idle (`holderOps` is noted at door entry, two 40 s epochs),
M moved, or the cadence not running. Not in `docs/gates/flakes.md` yet;
the owner's call whether to list it with an owner.

**The conformance suites on stock 7.3.1, first pass (2026-11-26 evening,
binary `7bb79dc9`, `SUITE_RUNS=1`, logs `~/tmp/suites/`):**
- pjdfstest (full): clean — 0 failures, 0 unadjudicated, 0 stale rows.
- LTP `fs` + `syscalls` (clone + build on first run): clean — 2 failure
  ids, both adjudicated ledger rows; 9 venue failures (fail on ext4 too).
- fstests `-g auto`: two harness fixes first. (1) xfstests `d07dca7` now
  guards `struct delegation` with configure's `HAVE_STRUCT_DELEGATION`;
  our glibc-2.43 edit on top broke the preprocessor — `fstests_patch_locktest`
  restores upstream's file and edits only an older clone. (2) The charter's
  "a row whose law is syncfs's durability skips by the probe": the harness
  mounts the TEST set once before `check`, reads `fuse_syncfs_reaches`
  (0 here: no FUSE_SYNCFS before 7.4) and adds `fstests-syncfs-exclude.txt`
  to `-E`. Its three rows came from running all 45 flakey rows that
  `_scratch_sync` before the drop, one harness run each: generic/065, 341,
  342 lose bytes persisted by the sync alone (zeros after replay; every
  fsynced byte and link count right). The other 42 pass.
- **First product finding: generic/510 — FIXED 2026-11-28
  (`fix/rename-replaced-dir-nlink`, `94c13e56`).** `mkdir testdir/{A,B};
  touch B/bar; mv B/bar A/bar; mv -T A B; fsync B/bar; drop; remount` →
  the tree was right and fsck said `[C10] directory ino 3 — nlink 4 vs
  2 + 1 subdirectories`. Live, not replay: `economy.stageRename` moved
  the parents' counts only for the MOVED directory's `..`; a replaced
  directory's `..` stayed in its parent's count (the cross-owner plan
  already dropped it). The parents' law now sits in one place (old −1 a
  directory leaves, new +1 one arrives, new −1 one is replaced; a moving
  count is the exclusive Put, a zero net the shared Δtimes). Red: the
  economy unit and the new smoke row (`fstests generic/510` in its name:
  the sequence through a mount read nlink 4 live); green with the fix,
  fsck clean after kill -9. fstests on the fixed binary: 510, `-g rename`
  6/6, the 22 dm-flakey rows that rename directories 22/22.
- The whole `-g auto` (`~/tmp/suites/night/`: the pass to 510 in 3627 s,
  then `FSTESTS_AFTER=generic/510` to the end in 1654 s): 795 ran, 498 not
  run by their requirements, 6 failures all existing by-design rows
  (424, 441, 484, 563, 741, 798), the 3 syncfs-law rows skipped by the
  probe, and ONE unadjudicated failure — generic/510, fixed above. So
  the external suites have no known red left on this kernel.
- **The release gate cannot pass on THIS venue, by design.**
  `-Drelease-gate=true` turns every skip into a failure except
  `other_step` and `needs_reference_hardware` (`core/testkit.zig`,
  charter §11), and the per-commit gate here carries 13 others: 7
  `no_kernel_feature` rows on `FUSE_SYNCFS` (upstream from 7.4; stock
  7.3.1 is the floor, decision 0003 §DB), 1 on `nvme_core.multipath=Y`
  (the PR-7 posture; the venue runs `N`, §DF), and 5 `no_seam` rows that
  a harness knob arms (`SQUEEZEFS_TEST_SMOKE_STAGE_LOOPS`,
  `_RECOVERY_RACE_LOOPS`, the kill-9 matrix marker,
  `_NVMET_FATAL_TEARDOWN` — disposable venues only —, `_SOAK_CYCLES`).
  So `gate-release` was NOT launched. **Owner's call:** (a) a 7.4 kernel
  for the venue (no `build-host-kernel` recipe yet) plus the
  multipath=Y posture and the seam knobs set for the release act; or
  (b) a ruling that probe-named kernel-floor skips are exempt in release
  mode on the floor kernel.
- **The suites' half of the release gate stands on `b205c487`
  (2026-11-29, `~/tmp/suites/count3/`):** pjdfstest 3 consecutive clean
  runs; LTP `fs` + `syscalls` 3 consecutive clean runs per file (`fs`
  0 failures ×3, `syscalls` the same 2 adjudicated rows ×3); fstests
  `-g auto` 3 consecutive clean runs (each 795 ran, 498 not run by their
  requirements, the 6 adjudicated by-design rows, 0 unadjudicated; the
  3 syncfs-law rows skipped by the probe). Mechanics: the count is per
  invocation, and `scripts/venue` kills a command at `SQZ_VENUE_TIMEOUT`
  (default 2 h) — LTP's three runs need ~2.5 h (`14400`), fstests' ~4.5 h
  (`28800`); the first LTP attempt was cut at 2 h after four clean
  verdicts, not by a failure.
- **mdtest and tar-x (2026-11-29, `~/tmp/suites/release-rows/`):** mdtest
  (`-np 32` and `-np 64`, `-n 10000 -u`) 3 consecutive clean runs; tar-x
  (2452-entry linux 7.3.1 `fs/` corpus; A-B-B-A ×3 and 8 parallel
  extractions) 3 consecutive clean runs, the joined writer at 0.96–1.00×
  of the manager's own extract (gate ≤ 1.10×). The corpus: the headers
  packages under `/usr/src/linux*/fs` are 143 entries, so the row needs a
  source tree — `linux-7.3.1.tar.xz` from kernel.org (sha256 checked
  against its `sha256sums.asc`) sits in `/build/kernel/sources/`, the
  build script's own cache, with only `fs/` extracted to
  `/build/kernel/linux-7.3.1/fs`, which the corpus search scans.

## v0.2.0 is tagged (2026-11-29)

`c8671bea` `release: train v0.2.0` on `dev`, tag `v0.2.0` pushed to origin
with the verdict in its message (the `v0.1.0` shape). The act is
`scripts/release.sh 0.2.0` after its dry run; two script fixes landed
first (`77738c2b`, `540a7ec6`): the pairing judgement read the venue's
`failed command:` footer and the runner's own `0 failed` as reds, and a
dry run that stopped early left a root-owned worktree the user-side
teardown could not remove (it now goes through the venue). The hook
pushes `dev`; the tag is pushed by hand (`git push origin v0.2.0`).

**Next: kernel 7.4.** Upstream on 2026-11-29: stable 7.3.6, mainline
7.4-rc4 (2026-11-22). `scripts/kernel/build-host-kernel` pins
`KVER=7.3.1` and checks the signed release tarball from
`cdn.kernel.org/pub/linux/kernel/v7.x/`; an rc is an unsigned snapshot
(`git.kernel.org/torvalds/t/linux-7.4-rc4.tar.gz`) — the script needs
an rc path (tarball + a recorded sha256 instead of the signature, the
`stock` flavour only: Omarchy's series is 7.3's). Then a third boot
entry, and on it: the per-commit gate (the 7 `FUSE_SYNCFS` rows run for
real), the suites with `fuse_syncfs_reaches 1` (generic/065, 341, 342
run), and the release gate's in-process half — still short of
`multipath=Y` (PR-7's posture) and the 5 seam rows unless their knobs
are set for the release act.

## The release window (v0.2.0)

Every row the charter names for a release stands on one binary,
`b205c487` (the generic/510 fix; `dev` carries only docs after it), on
the venue `7.3.1-1-omarchy-mainline` (stock 7.3.1 plus Omarchy's series,
`fuse.enable_uring=Y`, `nvme_core.multipath=N`, Zig 0.17.0): the gate
train 3/3 on `b205c487`, `c418023e`, `0089d29f`; pjdfstest, LTP
(`fs`, `syscalls`), fstests `-g auto`, mdtest, tar-x each 3 consecutive
clean runs. Not run, by design impossible here: `gate-release
-Drelease-gate=true` (the 13 venue skips above). The train is 0.1.0 →
0.2.0 by `scripts/release.sh` (no ABI bump: the SDK header and
`SDK_ABI_CURRENT` are unchanged since v0.1.0; the IL's two FIEMAP verbs
pair by commit). What 0.2.0 carries over 0.1.0: decision 0004's PR-4
(the succession re-admission), PR-5 (metadata WEAR: one
preempt-all-and-abort per takeover, incompat bit 4
`META_PR_ALL_REGISTRANTS` — a volume formatted before it is held WERO
and refused by name until `squeezefs claim convert-pr --all-mounts-down`),
PR-6 (the load and soak rows), and the fixes above.

**F12/F14's flake found and fixed (2026-11-29, `fix/handover-drain-bound`):**
the third occurrence (F14 on the v0.2.0 commit, 19:43Z) had the same
shape, and the cause is in `handover.transfer`: step 1b drained the
slot's admitted commits with no bound (`door.drain(slot, maxInt)`). A
burst write parked at ring admission behind a growth the device refuses
for the whole hold never reaches its outcome, so the one cadence thread
sat in that drain, `cadence_busy` stayed set, every later kick was a
no-op, and the deferral was never logged; when the ring had grown before
the hold the drain returned at once — the load lottery. Now
`HANDOVER_DRAIN_MS` (the checkpoint's max age, 1 s) bounds it and the
release defers like step 2. Red unit in `handover.zig` (the transfer on a
thread never returned); F12/F13/F14 alone 6/6; the train is the proof.

**One more single flake (2026-11-29T14:26Z, `c418023e`):** the smoke row
"THE SHARED HOT DIRECTORY ACROSS DAEMONS" failed its phase-4 entry-count
bound (`smoke.zig:7143`, `listed` within +4 of the counted creates after
C is killed mid-storm); A's log shows a create parked 5 s at
`meta_backend_done` across C's death. ~30 train runs and every gate this
week passed it before and after; `.gate-train/local-c418023e6444-20261129T140139Z.log`.
Not chased; not in `docs/gates/flakes.md`.

**Residual hazard, not fixed:** `SESSION_IDLE_TIMEOUT_MS` (60 s) reaps a
quiet membership session; the dialer's EOF fires `on_lost`, and
`onManagerLinkLost` parks the self volume with `reregister_pending`,
which a registered host can never clear. Both F6 failures showed that
line ~65–85 s into the stuck park (a parked member after a granted
reclaim sends nothing). Renewals every `min(T_self/3, SHIPPED_BEAT_MS)`
keep a running member's link warm, so it needs a long post-grant park,
which the fix removes; it stays reachable. Directions: the reader treats
an EOF with no cell armed as a retire, not a loss; or the parked member
keeps the link warm. Owner's call before PR-7.

Eight product fixes landed with PR-6 (`3f9f1dec`, `7bb598ca`,
`8c7c15bb`, `e06771bb` on the fence beat and the retired mux, found by the
gates; `511498a0`, `fa4caabe`, `d11e0a96`, `18d6ee54` for the clean
unmount soak), and the ninth above after it. They are the full tier (the
coherence and fencing laws), so each had its full gate before landing;
the gate train runs the three post-landing greens.

The official 16-loop `cpu+smoke` load was not run (thermal derating;
`load.sh` used `CPU_LOAD=4`).

## Next action, in this order

1. Done 2026-11-25 on the owner's word: decision 0003 §DO.34–§DO.43 record
   PR-4, PR-5 and PR-6 as built (the table stopped at DO.32; DO.33 is
   PR-4's premise resolution), and `feat/pr6` is fast-forwarded onto `dev`
   (the local hook publishes `origin/dev`). The gate train ran the
   post-landing greens; a red on these commits is fixed within the hour
   or reverted.
2. **The conformance suites on the current venue and kernel.** Every gate
   runs the pjdfstest subset (`suites-smoke`, ledger verdict 0/0/0 in
   gate 6). The release gate (`scripts/venue zig build -Drelease-gate=true
   gate-release`: full pjdfstest, LTP fs+syscalls, fstests `-g auto`,
   mdtest, tar-x; 3 clean runs each, hours, venue-exclusive) last ran in
   the rung-9/10 notes on kernel 7.2.x; stock 7.3.1 (no `FUSE_SYNCFS`),
   PR-5 and PR-6 have not been through it. Suggested order: one
   `SUITE_RUNS=1` pass per suite through `scripts/venue` to find the delta,
   red in-process repro-ports and ledger rows (`docs/gates/*-exceptions.md`;
   a syncfs-only failure on 7.3.1 cites decision 0003 §DB), then the 3-run
   count. Never beside a gate.
3. Optional: official 16-loop `cpu+smoke` load, on a cooler box or after a
   long cool-down.

## What F7a taught (for the other nvmet rows)

A `python3 -c` one-liner lists its cwd at startup, and a relative path is a
lookup in the root; ino 1 is the manager's, so with the manager frozen
either op parks at `meta_backend_start` until the successor admits the
reclaim. A row that reads during a succession opens its fd while the
manager is alive and uses the fd (F7a, F7b). A re-mount under a dead
sibling's identity while its lease is live also parked a root readdirplus
with the manager alive — not pursued (not PR-6), noted here.
