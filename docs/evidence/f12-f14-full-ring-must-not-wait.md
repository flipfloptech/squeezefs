# F12/F14, the fifth cause: the drain commit stalled on a full ring that could not grow

2026-12-04, strixhalo, 7.4.0-rc5 (the ring-abort fix as a swapped module).
F12 missed on `c84b5fc3` (22:45Z) with causes 1–4 in — the same counters
as causes 3 and 4 (one attempt, `slot_cadence_busy 1`, `smo_waits 0`) and
one more tell on the row's line: **`meta_kv_journal_full_stalls 2`** with
`joined_ring_grow_deferrals 1120`.

## The mechanism

Cause 4 put "must not wait" on the fiber and the park gate honours it. But
in F12 the park gate is RUNNING when the attempt comes: the successor
admitted J's reclaim ("admitted the reclaim (epoch 1)"), which releases the
park; only the PR re-registration is held. So the step-0 drain's commit
passed `pre_admission` and went on to the ring: J's journal ring was FULL,
and its growth — the GrowRing to a manager that does not answer, deferred
1120 times — cannot land while the hold stands. `Conveyor.admitUserBudget`
then stalls for ring space: one stall per park entry, waiting on the
checkpoint's `space` notify and a tick, escalating through the
journal-failure lattice only at `PARK_ESCALATION_NS`. The cadence's one
pass sat in that stall until the park outlived `T_park_max` and the poison
failed the volume (`VolumeFailed` freed it — the same ending cause 4's run
showed, read then as the park gate's wait).

Five layers, each hidden by the one above: the idle clock stamped late
(`1932d3fe`); no kick under the hold (`641fee28`); the SMO lock behind the
GrowRing tick (`1e123a3c`); the threadlocal that did not ride the fiber
(`e370d56f`); the full ring's stall (this commit). The counters landed with
cause 2 and 3 made each next one readable from the row's own line.

## The fix (red-first), and its first version's blind spot

`conveyor.Deps.must_not_wait: ?*const fn () bool`, installed by the
backend from `park_reclaim.mustNotWait` (either carrier: the thread's flag
for a wire serve, the running fiber's for the cadence), counted in
`meta_conveyor_must_not_wait_refusals`. The first version (`41a2f9ae`)
asked it inside `admitUserBudget`, right before the stall — and F12 missed
a SIXTH time (the fourth of four full gates run while the train idled,
06:24Z) with the same counters and no refusal counted. The stall runs on
the conveyor PASS: the lane's leader admits a whole batch and the
committer only waits for its ack, so the predicate was asked on the
pass's fiber, which never carries the cadence's intent. The conveyor
harness runs the pass inline on the committer's thread and could not tell
the two apart.

The fix proper asks at `Conveyor.commit`, on the COMMITTER's fiber, after
`build` knows the transaction's length: `JournalCore.wouldAdmit(len,
.user)` (the admission's arithmetic without the claim, advisory) false
and the predicate true → `Deferred` before the transaction is handed to
any pass. The conveyor test "a committer that must not wait meets a ring
too full for its batch …" fills the harness's tiny ring, turns the
predicate on, and expects the first refused commit to answer `Deferred`
with no stall and no park kick; predicate off, the same commit parks and
lands as before — red against a conveyor without the refusal
(`expect(deferred)` after 20 000 landed commits), green with it; its doc
names the blind spot.

For the cadence the refused drain is the already-handled shape: the
times-drain seam logs "step-0 times drain … failed (Deferred)" and answers
0, the transfer goes on to step 2, the cover cycle answers Held →
`HandoverDeferred`, the row's awaited line.

## Proof

The tie test; F12 and F14 alone on the fix; the full gate before landing;
the ledger row leaves after the train's three greens.
