# F12/F14, the third cause: the release attempt waited the SMO lock out behind a GrowRing tick

2026-12-04, strixhalo, 7.4.0-rc5 (the ring-abort fix as a swapped module).
The first gate on cause 2's fix (`641fee28`, `f12-f14-cadence-kick-under-
park.md`) missed F14 at 08:55Z — and for the first time the row's counters
spoke: `slot_cadence_passes 703, slot_cadence_idle_candidates 3,
slot_cadence_release_attempts 1, slot_cadence_busy 1, slot_handover_
deferrals 0`, no "did not land this tick" line. The cadence ran (the tick's
kick works), judged the slot idle, attempted the release ONCE — and the
attempt never returned. The cadence is one pass at a time (`cadence_busy`),
so that pass hid every later release for the rest of the window.

## The mechanism (read from the code)

`handover.transfer` step 2 cycles until the tail passes the slot's
frontier: `cycleOnce` → `KvBackend.checkpointNow` → `smo_lock.
lockUncancelable`. The checkpoint task holds that very lock through its
whole `runOnce` — the cycle AND `afterTick` (`task.serial = &be.smo_lock`;
`CheckpointTask.runUntilStopped`). On a joiner under a succession hold,
`afterTick` → `growRingIfDue` makes the GrowRing wire call to the stopped
manager, which parks 10 s to its reply bound, every tick (J's log: `grow_ring
… got no reply within 10000 ms`; `joined_ring_grow_deferrals` 987). The
cadence's pass sat behind those 10 s calls; whether it ever got the lock
between two ticks was the toss that made ~1 in 15 gates red. (Cause 1,
`1932d3fe`: a late door admission refreshed the slot's idle clock. Cause
2, `641fee28`: the tick kicked no cadence without the growth flag. Each
fix exposed the next layer; the counters landed with cause 2 made this one
readable at once.)

## The fix (red-first)

`KvBackend.checkpointNowWithin(deadline_ns)`: the SMO lock polled
(`tryLockWithin`, 5 ms) until the deadline, `SmoHeld` past it — the
precedent is `checkpointPast`, which never waits for the lock from the
lane. The cadence's `cycleOnce` uses it with the handover's drain bound
(`HANDOVER_DRAIN_MS`) and maps `SmoHeld` to `HandoverDeferred`: the door
reopens, the next tick retries, `slot_cadence_smo_waits` counts it. The
tie test ("the bounded SMO-lock pass …") covers the free lock, the held
lock past the deadline with nothing held afterwards, and the lock taken
once released.

## Observability

On a miss the F12/F14 rows now also print J's threads — every thread's
name, state, wchan and kernel stack, then the user stacks through the
daemon's SIGQUIT handler — through `core/testkit_threads.printWedge`, the
smoke's matrix-wedge capture moved to a shared module. A fourth cause would
name its step directly.

## Proof

The tie test; the F12 and F14 rows alone on the fix (the landing commit's
run2 log); the full gate before landing; the ledger row leaves
`docs/gates/flakes.md` after the train's three greens.
