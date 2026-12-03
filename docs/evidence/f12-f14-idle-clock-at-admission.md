# F12/F14: the slot's idle clock was stamped at the door's ADMISSION, not the op's arrival

2026-12-03, strixhalo, 7.4.0-rc5 (the ring-abort fix as a swapped module),
dev `be8f269d`. The `docs/gates/flakes.md` row "pr5 F12 … / F14": the train's
red about once in 15 runs (F14 2026-11-29; F12 2026-12-02 on `99c0f745` and
2026-12-03 on `be8f269d`), always the same diagnostics — `slot_offers 0
slot_forced_shrinks 0 slot_lru_releases 0 slot_handover_deferrals 0`, the
grow deferrals ~1125 (vs ~730 in a pass), "burst_end+102 s / stop+112 s".

## What the row asks

The joiner J holds its rotor slot and one spilled slot. After the burst, the
manager is SIGSTOPped, S succeeds it, and J is held unregistered. J's
cadence must still pick the surplus slot once it is IDLE (`holderOps == 0`
over the last T_idle) and attempt its release — the handover that answers
`HandoverDeferred` under the hold, within burst_end + 82 s + 20 s.

## What the passes showed (64/64 standalone, 5 tier passes; traces in `~/tmp/suites/k74/f12logs/`)

`holderOps` is two half-window buckets of T_idle/2 = 40 s: a slot turns
idle 40–80 s after its LAST noted op. Every pass: the last door op was the
burst's, both slots flipped idle ~79 s later, the release was attempted on
the next tick. One pass carried the clue: a 10 s gap and then ONE more
door op — 10 s is the wire timeout. That committer had waited on a call to
the stopped manager before its commit entered the door, and the door
stamped the op at ADMISSION.

## The mechanism

`Door.enterOne` noted every admitted entry with `now`. A committer whose
commit was preceded by wire calls to a dead manager (renew, census,
extent_grant, job_enroll, shard_assign — the failing runs show them timing
out in series, 10 s each) is admitted tens of seconds after its client's
op, and that late stamp keeps the slot's idle clock running: the flip lands
past the row's window and the cadence never attempts the release. The
contention of a full gate stacks more timeouts, which is why only the train
saw it. In production the same stamp keeps a surplus slot leased for as long
as a member keeps waiting on an unreachable manager — the resource law
(forced shrink to M, the LRU release past the page budget) stalls with it.

## The fix (red-first)

- `LeaseTable.noteHolderOp(slot, at_ns, …)` takes the op's ARRIVAL and
  accepts a timestamp behind the window: one epoch back counts in `prev`,
  older has no bearing on idleness and is dropped; the window never rolls
  backwards (it did: the red test "holder ops stamped in the past" read 1
  where 2 were due).
- `Door.enterSince(slots, me, out, since_ns)`; `enter` keeps "now".
  `tx.DoorTokens.since_ns` is the committer's first take (`enterSlot`,
  before its staging reads) and the commit-time `enterFor` reuses it, so
  every note on one op's path carries the client's time. The red test in
  `door.zig`: an admission one epoch after its arrival counts in `prev` and
  the slot is idle at arrival + T_idle, not admission + T_idle.

## Proof

Both red tests red then green; the slot plane's rows (132) green; the
F12/F14 rows 5/5 on the fix; the full gate on the tree: see the landing
commit. The ledger row leaves `docs/gates/flakes.md` after the train's three
greens on the fix.
