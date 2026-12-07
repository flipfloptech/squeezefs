# F12/F14, cause 7: a release under a park does not wait for the park's own commit

**Date:** 2026-12-06. **Tier:** full (the slot handover protocol, decision 0004 §8.2). **Ledger row:**
`docs/gates/flakes.md`, "pr5 F12 / pr5 F14".

## The miss

The twelfth miss (F14, the train's 22:10Z run on `58a6b26d`, the head WITH cause 6) came in a new
shape: `F14 held: handover 0 checkpoint 0 grow_ring 985 total 985` → `HeldReturnsShort`. The
release WAS attempted — J's log carries "the cadence's release of slot 65 did not land this tick
(HandoverDeferred)" twice — but `meta_pr_held_returns.handover` stayed 0: the release never
reached the fenced device, so something before step 2's cycle answered Deferred on every tick of
the hold. The 985 GrowRing Held returns in the same window say the checkpoint task cycled fast,
so the SMO lock (cause 3's bound) was mostly free.

## The cause

`handover.transfer` step 1b, `door.drain(slot, HANDOVER_DRAIN_MS)`, waits for every commit
already admitted at the slot's door to reach its outcome. The committer in the tenth and eleventh
misses' dumps — the mount's tick drain, `conveyor.park → recvUncancelable` — is such a commit: it
waits for its pass, and the pass is parked at the ring's admission because the ring is full and the
fenced device refuses the growth. That is exactly one of the "N commit(s) in flight (acks held)"
a succession park announces: held until this host re-registers. Step 1b's bound passes every tick,
the release defers, the door reopens, and the cadence tries again next tick — for the whole hold.
Cause 6 made the cadence reach step 1b (its step-0 drain no longer parks behind that committer's
guards); step 1b then met the same committer through the door.

Decision 0004 §8.2 wants the release to meet the device under the hold ("the handover and the cycle
answer Held and release their locks"), and a release can never complete under a park anyway (step 4
needs the manager), so waiting on the park's own commit buys nothing and costs every release of the
hold.

## The fix

- `handover.Steps.parkHoldsCommits`: the member's park gate is PARKED — what it saw in flight are
  the acks the hold keeps (`ParkGate.park`). The plane answers `be.joined.?.park_gate.isParked()`;
  a manager has no gate (false).
- `transfer` step 1b: past the bound, unparked → `HandoverDeferred` as before; parked → the release
  goes on (counted `slot_handover_drains_under_park`), step 2's cycle meets the fenced device and
  answers Held (`cycleOnceFn` counts the `.handover` Held return), the locks are released and the
  retry after the re-registration finds the commit landed.
- Step 2c (new): the door re-checked, bounded, before any page names the slot Releasing — a park
  lifted during the cycles lets its commits land; one still without an outcome defers the release
  as step 1b does unparked. So a release still completes only with no admitted commit in flight.
- The F14 row prints the cadence's counters in the `HeldReturnsShort` shape too (they were printed
  only when no attempt was logged), with `slot_handover_drains_under_park` and
  `fuse_times_drain_lock_busy` added.

## The thirteenth miss and the forced cycle

Cause 7 landed (`29772fa7`), the train went 3/3 and the row retired — and the fourth gate on the
retirement commit missed F14 again, now with the counters printed in this shape:
`slot_cadence_release_attempts 20, slot_handover_drains_under_park 19, slot_handover_deferrals 19,
slot_cadence_smo_waits 0`, `handover 0` Held returns. The release passed step 1b under the park 19
times and deferred 19 times at the new step 2c without touching the device: with the fill's commits
stuck, the slot's tree was quiescent (the tail past the frontier, the root published, nothing dirty),
step 2 needed no cycle, and 2c met the same parked commit. The device is "met" only by a cycle or a
page write, and a release under a park must never complete (its words would predate the park's
commit), so under a park ONE cycle now runs regardless of the tree's state: the fenced device answers
Held there (`cycleOnceFn` counts it), the locks are released, and 2c keeps the completion safe for a
park lifted mid-release. The handover test's quiescent-tree case: red without the forced cycle
(`expected 3, found 2` cycles), green with it.

## Red → green

`handover` "a release under a PARK does not wait for the park's own commit …": one admitted commit
without an outcome, the fixture parked, the tail below the frontier; the release reaches the cycle
(cycles 1, the counter +1, no deferral counted, nothing paged); the park lifted with the commit still
in → step 2c defers, nothing paged; unparked → step 1b defers before any cycle; the commit out → the
release lands. Red with step 1b ignoring the park (`expected 1, found 0` cycles), green with the
fix; the three existing transfer tests stay green. F14 and F12 rows and the full gate: below.
