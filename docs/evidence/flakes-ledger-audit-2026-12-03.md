# The flakes ledger audited against the train (2026-12-03/04)

Owner ruling 2026-12-02: a known flake is a known rare bug and gets fixed;
`docs/gates/flakes.md` is a defect queue. This note is the audit of that
queue against `.gate-train/ledger-v2.tsv` and the per-run logs on the local
venue (strixhalo, 7.4.0-rc5 with the ring-abort fix as a swapped module),
and what each row's numbers decided.

## The train's reds since 2026-10-24: 22 in 124 runs, 101 green, 43 heads

Every red has a landed fix except one: F6 ×2 (`97de559a`), F7a ×3
(`724c0368`), F12 ×4 and F14 ×2 (`1932d3fe`), the frozen-daemon row ×2 (the
kernel patch), the jobs matrix (`89213ca2`, `12d36322`), the control arm
(`7b08d513`), the quiesce test (`2fb0a087`), the kTLS blanks (`76777027`),
the lane test (`db942f80`), the re-joined member's sideband (`d4f93d24`), the
replay proof (`75bcfd22`), and — after it reset the count once more — the
arrival-stamp door test of the F12/F14 fix itself (`63ec7de7`: it read the
real clock, and in the first quarter of a 550 s epoch its arrival fell two
epochs back; one run in four). The exception is one red of "THE SHARED HOT
DIRECTORY ACROSS DAEMONS" (2026-11-29, `c418023e`), now a ledger row.

## Row by row

- **F12/F14** — fixed `1932d3fe` (`f12-f14-idle-clock-at-admission.md`),
  3/3 on `bac04e2c`; the rows green in all 11 gates on the fix across three
  heads. Retired 2026-12-04.
- **A DEAD MANAGER HOLDING A STRIPED HOT DIRECTORY** — fix `13e3334`
  (2026-10-24); neither of its two shapes in the 131 logs since
  (`xv_cross_owner_steps_rejected`, `StatsUnreadable`, a HUNG TEST on the
  row: 0). Retired on those numbers (owner 2026-12-03).
- **THE TWO-DAEMON MATRIX — umount A wedged 32 s** — never on the local
  venue: `has not exited` in 0 of 218 local logs (every local gate since
  2026-10-16). Its three sightings were the aarch64 `vm`'s, only after the
  clock-read cuts (`57d9090`, `fa3fe60`; reverted in `286152b9`). With the
  cuts re-applied on today's `dev` (`fix/clock-read-cuts`,
  `~/tmp/wt-clockcuts`; conflicts resolved to `dev`'s code on the coarse
  clock) both matrix rows ran 40 times alone, 150 beside a full gate, 60
  beside two concurrent smoke loops, and 150 beside a second full gate:
  **0 wedges** (the rig prints every thread's user stack on one). Retired
  2026-12-04 as unreproducible on the product venue, the capture armed for a
  next sighting; B's block-129 tripwire of the same row was fixed in October
  (0003 §AU).
- **THE SHARED HOT DIRECTORY ACROSS DAEMONS, phase 4** — in 101 passing
  runs the listing exceeds the counted names by 0 (57) or 1 (44), never 2,
  so the red most likely fell SHORT: a counted (acked) name missing after
  the supplier's kill (the C17 class). Alone the row passed twice at 100–106
  k entries. `reportHotCounts` (`bac04e2c`) names the missing and the
  uncounted entries and prints A's recovery and cross-owner counters on a
  failed bound; it rides the train, whose contention produced the one red.

## What the clock-cuts branch found on the way

The budget test (`57d9090`) is red on today's `dev` + the cuts: **6807 fine
clock reads over 256 4 KiB O_DIRECT requests, ~27 per request** (October: ~6–10
before the cuts, ≤ 1 after). `dev` has added fine reads on the request path
since the revert (e.g. `worker.zig` stamps each pass with the fine clock while
the other pass stamps are coarse). Re-landing the cuts is therefore a perf
item of its own, and the attribution needs a new tool on this TSC host
(October's `scripts/perf/clockreads.sh` counts a `clock_gettime` tracepoint,
which a vDSO clock never reaches): a test-build call-site histogram in
`clock.read` is the host-independent way.

The branch's first full gate (beside the 150-run loop) was red on three
tests: the budget test (expected), the pre-`63ec7de7` door test (the branch
predated the fix), and **"FALLOCATE — EVERY MODE'S LAW"** stage 6: after the
store filled (`filled 20`) the 4 MiB write into the pre-sized `hole` was not
refused. `dev`: 0 of 124 gates. The branch: 0 of 5 shard runs alone, 0 of 8
under load beside `dev`'s 0 of 8 (an A/B under the same load), and the
second full gate (the branch rebased onto `bac04e2c`, the 150-run loop
beside it again) red on the budget test ALONE: 1 sighting in 2 branch gates
is not attributable to the cuts. The stage's script said only `0` — the
hole's write not refused, or refused with another errno — and `sh -e`
stopped before the reservation's write; it now prints `df` after the fill,
dd's own message (`hole: dd: error writing 'hole': No space left on device`)
and runs the reservation's write either way. Settled 2026-12-04 10:3xZ at
its second sighting (a full gate on `dev` + the F12 cause-3 fix): `filled
20; df 376832 0` then `hole: written` — the write SUCCEEDED on a store with
nothing available, because the `rm -f fill$j` of the partial last fill file
a line earlier frees its blocks asynchronously and the slower `dd` under
contention ran after that free landed. A correct write, a wrong assumption:
the partial file now stays and the hole's write is refused every time. Not
a product defect.

## Outcome

The queue holds ONE row (the shared-hot directory's phase 4), with its
diagnostic in the train. Retired this round: F12/F14 (fixed), the dead
manager (fixed, 124 runs clean), the matrix wedge (unreproducible on the
venue, 400 runs with the cuts). Owed: the clock budget (a perf rung), and
the `fix/clock-read-cuts` worktree stays for it.
