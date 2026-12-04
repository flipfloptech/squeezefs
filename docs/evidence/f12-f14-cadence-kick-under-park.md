# F12/F14, the second cause: the slot cadence got no pass while the member was parked

2026-12-04, strixhalo, 7.4.0-rc5 (the ring-abort fix as a swapped module).
`1932d3fe` (`f12-f14-idle-clock-at-admission.md`) was followed by 13
consecutive green gates, then F12 missed again on `cd1e0cf9`
(2026-12-04T05:54Z) with the same diagnostics: `slot_offers 0
slot_forced_shrinks 0 slot_handover_deferrals 0`, no "did not land this
tick" line in J's log, a series of 10 s wire timeouts to the stopped
manager, `joined_ring_grow_deferrals` 1132 (a pass: ~730).

## The mechanism (read from the code)

On a joiner the slot cadence is kicked from `JoinedSet.onCheckpoint`. A
HELD page write — `writePages` → `error.Held`: the member is fenced or
unregistered at the device, which is F12's state for the whole hold — ends
`onCheckpoint` before `kickCadence()`. The tick (`afterTick`) kicked the
cadence only under `succession_reassert_growth`, a flag the member-fence
beat sets only when `member_fence.wantsRegister(...)` is true: a readable
reservation report AND `pool.writesOutstanding() == 0` (the PR semantics
rule). With ring growth deferred (the 1132 deferrals: writes outstanding),
the flag never set, so the cadence ran NOT ONCE during the hold and the
idle surplus slot was never offered. In the passing runs the pool went
quiet, the flag set, and the tick's kick found the slot idle in time. The
code said so in its own comment ("Held returns before onCheckpoint … so the
hold kicks off the flag") — the flag was the wrong condition: the cadence
is the resource law (the forced shrink to `M`, the LRU release past the
page budget) and owes the registration path nothing; a held member's
transfer simply defers (`HandoverDeferred`), which is what the row waits
for.

## The fix (red-first)

`JoinedSet.tickKicksCadence(cycle_landed, succession_pending, growth_hold)`
is the tick's decision, pure: `growth_hold or (!cycle_landed and
succession_pending)` — a tick under a succession park with no landed cycle
kicks the cadence itself. The tie test in `joined.zig` ("the tick kicks the
slot cadence under a succession park when no cycle landed …") was red on
the parked-no-cycle case with the old rule (`growth_hold` alone) and is
green with the new one. The other rows of the table are unchanged: a landed
cycle's kick came from `onCheckpoint`; a running member with no cycle this
tick waits for the next checkpoint's kick.

## Observability

`acquire.stats` gains `slot_cadence_passes`, `slot_cadence_idle_candidates`
(held slots a pass judged idle; the forced shrink's victims are idle ROTOR
slots beyond `M`), `slot_cadence_release_attempts`
(`releaseForCadence` calls — a deferred or Busy transfer counts here and in
no arm) and the gauge `slot_cadence_busy`. The F12 row prints them on a
miss (`printNoHandoverDiagnostics`) and on its done line ("cadence under
the hold: passes a -> b, idle candidates, release attempts"), so the next
miss, if any, says which of "no pass", "never idle" and "attempt failed" it
is.

## Proof

The tie test red then green. The F12 row with the fix, alone:
"cadence under the hold: passes 120 -> 850, release attempts 322" — the
tick's kick gave the cadence ~730 passes over the hold, and from the idle
flip on every pass attempted the release and met `HandoverDeferred` (the
line the row waits for); after the hold the slot was released and the ring
grew (`grows 2 -> 3 shrinks 0 -> 1`). The full gate before landing: 74/75 —
the F12 row green ("passes 120 -> 850, idle candidates 1493, release
attempts 746"), the one red "A MOUNT THAT RACES THE PREVIOUS UNMOUNT WAITS,
THEN SERVES" (single-writer arm): the racing mount refused EBUSY in the
exiting holder's last milliseconds, a `proc.flockExclusive` judgement
outside this change (0 of 224 train runs before; a ledger row with its
diagnosis). The ledger row leaves
`docs/gates/flakes.md` after the train's three greens — and this time with
the counters on the row, a fourth sighting would be diagnosable at once.
