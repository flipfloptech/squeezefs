# F12/F14, the sixth cause: the handover's step-0 drain parked on a guard a ring-parked committer held

2026-12-06, strixhalo, 7.4.0-rc5 (the ring-abort fix as a rebuilt module).
The first miss with the parked-fiber dump across every lane — F14 on
`6c8e8bc7`, 19:59Z — printed the cadence's one pass, on `sqz-meta0`
slot 249:

    cadenceRun → runCadence → releaseForCadence → handover.transfer
      → drainPendingTimesFn → drainPendingTimesOfSlot → drainTimesBatch
      → lockPlan → dlm.lockManyUncancelable → rwlock.acquireGuardUncancelable → park

and, on the same lane, slot 2, who held what it waited for:

    mount.tick → drainPendingTimes → drainTimesBatch → kv_fs.commit
      → backend.commit → conveyor.park

The mount's periodic times drain — an ordinary committer, with every
committer's right to wait — had taken its plan's inode guards
(`lockPlan`, the canonical 4a set) and then parked on the ring's admission:
under the registration hold the joiner's ring is full and cannot grow, so
that park lasts as long as the hold. The cadence's release attempt drains
the same slot's stamps, needs the same guards, and `lockManyUncancelable`
has no bound and no "must not wait" to ask. Neither the park gate (cause 4)
nor the ring refusal (cause 5) ever saw it: the wait was a lock.

The journal-lane census in the same dump read clean (inbound 0, nothing
pending, the last scan at the last publish): this is not the bring-up
hang of F3 and "the early claim probes", which is a different wait (a
journal-lane publish whose wake is lost) and stays open.

## The fix (red-first)

`drainTimesBatch` takes a locking mode. The handover's drain
(`drainPendingTimesOfSlot`, the cadence's one pass) takes its guards
`try_only` through `tryLockPlan` → `dlm.tryLockMany` (the non-parking form
of the same canonical plan: null, nothing held, at the first contended
guard); a contended batch stays parked for the next drain — nothing had
been taken from `pending` (the claim reads before the guards are snapshots)
— and `fuse_times_drain_lock_busy` counts it. The tick's drain, the
fsync's and the lookup's keep the parking form. The kv_fs test "the slot
handover's step-0 drain never waits for a guard …" holds the file's guard in
a write's postlude and expects the handover drain done at once, the counter
up by one, and the cadence drain of the same file parked as before; red
with the handover drain in parking mode (`expect(early)`), green try-only.

## Six causes, in the order the fixes exposed them

1. `1932d3fe` the idle clock stamped at the door's admission;
2. `641fee28` no cadence kick under a hold without the growth flag;
3. `1e123a3c` the cover cycle waited the SMO lock out behind the GrowRing tick;
4. `e370d56f` "must not wait" was a threadlocal; the cadence pass is a fiber;
5. `41a2f9ae`/`991bc3ce` the full ring's stall, refused on the committer's fiber;
6. this commit: the step-0 drain's guards, taken try-only.

Causes 3–6 are one principle applied to one path: the cadence's single pass
may wait for nothing a held member can block — a lock, a ring, a gate. The
counters (cause 2) said "stuck"; the thread dump said "not on a thread"; the
parked-fiber dump across every lane said where.

## Proof

The tie test; F12 and F14 alone on the fix; the full gate before landing;
the ledger row leaves after the train's three greens.
