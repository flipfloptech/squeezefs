# F12/F14, the fourth cause: "must not wait" was a threadlocal, and the cadence is a fiber

2026-12-04, strixhalo, 7.4.0-rc5 (the ring-abort fix as a swapped module).
F12 missed on `e4adf7f2` (15:53Z) with cause 3's fix in: `slot_cadence_passes
656, idle_candidates 3, release_attempts 1, slot_cadence_busy 1,
slot_cadence_smo_waits 0` — the attempt stuck again, and NOT on the SMO lock.
J's log then said where: when the park outlived `T_park_max` (90 s) and
poisoned the mount, `kv_fs: the handover's step-0 times drain of slot 65
failed (VolumeFailed)` followed at once by `the cadence's release … did not
land this tick (HandoverDeferred)` — the attempt had been inside **step 0,
the slot's time-refinement drain**, for the whole hold, and only the poison
freed it (the row's awaited line came 10 s past its window).

## The mechanism

The drain's commit (`drainTimesBatch` → `commit` → the conveyor's
`admitUserBudget` → `ParkGate.preAdmission`) is a committer, and a FUSE
committer waits out a succession park. `cadenceRun` knew this and set
`park_reclaim.serve_must_not_wait = true` so the gate answers `Retired`
instead — but that flag is a **threadlocal**, and the cadence pass is a
**fiber** on the meta lane, which has two threads (`sqz-meta0`,
`sqz-meta1`). `releaseForCadence` suspends on the handover lock before step
0; when the fiber resumed on the other thread the flag was not set there,
the drain's commit waited the park out like any committer, and — one pass
at a time — every later release was hidden. (And the `defer` cleared the
flag on whichever thread the pass ended on: a thread could keep `true`
and refuse a later serve spuriously.) Whether the pass happened to resume
on its first thread was the toss.

Causes 1–3 (`1932d3fe`, `641fee28`, `1e123a3c`) each removed the layer
above this one: the idle clock stamped late, no kick under the hold, the
SMO lock behind the GrowRing tick. The counters landed with cause 2 made
cause 3 readable; the `smo_waits 0` of cause 3's counter plus the log's
step-0 line made this one readable. The thread dump added for the miss
showed its limit: a parked fiber's frames are not on any thread's stack.

## The fix (red-first)

`Fiber.no_park_wait` (`src/exec/fiber.zig`): the intent rides the fiber.
`park_reclaim.mustNotWait()` reads either carrier — the thread's flag (a
wire serve thread) or the running fiber's (`exec.lane.currentFiber()`) —
and `preAdmission` asks it. `cadenceRun` sets the fiber's flag for its pass
(`setFiberMustNotWait`), falling back to the threadlocal only off a lane
(a unit harness's plain thread). The test "the slot cadence's must-not-wait
rides the FIBER …" runs a committer as a lane fiber: with the fiber's flag
set and the thread's unset, a parked gate answers `Retired`; red against
the old predicate (the thread's flag alone), green with the new.

## Proof

The tie test; F12 and F14 alone on the fix; the full gate before landing;
the ledger row leaves after the train's three greens. A parked-fiber census
(each lane fiber's wait site) would be the tool for a fifth layer, should
one exist.
