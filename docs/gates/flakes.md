# Known rare bugs seen as gate rows — each has ONE owner and is owed a FIX

Owner ruling 2026-12-02: a "known flake" is a known rare bug, and a known bug gets fixed. A
row listed here is a DEFECT under investigation, never a tolerance: it still runs and reports
in every gate, a failure of it does not block an unrelated landing, and its owner is working
it (the row names the lead). A row leaves this list when its owner lands the fix with a red
test and the gate train (`scripts/gate-train`) shows it green in three consecutive runs. Add
a row the first time a failure is attributed away from the change that met it (with the repro
rate, where it was seen and the lead); a row without a lead is the next thing to reproduce.

Retired 2026-10-17: 20 rows whose fixes the train gated green three times in a row on `0d6633b`
(the Omarchy workstation, x86_64: 75/75 steps, 3,010 tests); their causes, red tests and numbers
are in `git log -p -- docs/gates/flakes.md` and the evidence notes they cite.

Retired 2026-10-18: xfstests generic/112's truncate-vs-landing size race — `482300c` (the times drain
journals the claim as it stands under its guards) and `2250ca9` (the per-inode size epoch;
`docs/evidence/rung-10-size-epoch.md`), the train green three times in a row on `f30e184` and on
`5a8299e`.

Retired 2026-12-03 (owner, 2026-12-03 "no objections run with it"): smoke "A DEAD MANAGER HOLDING A STRIPED HOT
DIRECTORY (rung 10 recovery item 6)" — both shapes' trigger (a live B evicted at T_owner while its member beat sat
in an inline wire call) fixed by `13e3334` (the beat renews and waits on nothing else, `rung-10-recovery-double-park.md`);
neither shape in the 124 local train runs (101 green, 43 heads) from 2026-10-24 to 2026-12-03 nor in any of their logs
(`xv_cross_owner_steps_rejected`, `StatsUnreadable`, a HUNG TEST on the row: 0 of 131 logs).

| Row | Symptom | Rate / where seen | Owner | Class |
|---|---|---|---|---|
| smoke "THE TWO-DAEMON MATRIX — mount A (the manager) → mount B as a SECOND PROCESS …" | `umount A`: `daemon N has not exited 32 s after the signal` (A's teardown wedged); beside it B's `REFUSED begin_free of block 129` | 2 of 5 VM gates since the clock cuts (`.gate-train/vm-715450e21fc3-20261016T171010Z.log`, `vm-e540b776a1b3-20261016T180836Z.log`), 0 in the VM history before; 0 of 88 isolated VM runs, 3 full VM smokes, 1 diagnostic VM gate; never on kamrui | orchestrator (matrixwedge): B's tripwire fixed (0003 §AU, every run); the wedge is OPEN — the rig now prints A's threads (name, state, wchan, kernel stack) and its log's tail when umount gives up (`rung-10-matrixwedge.md`). A 3rd sighting, in the sibling row "`volume enable-symmetric`" on shimpreload's VM gate (B joined, `umount A`), captured: A's log ends at both data volumes' "dismount teardown completed" — the session and the data plane were down — and nothing after; alive: the main thread (futex), sqz-ckpt (futex), sqz-jrnl0, sqz-meta0/1, the FUSE lanes (io_cqring_wait), sqz-uring-fs0..3 (futex), sqz-timer; the cluster wire and job fabric threads were gone. So a later teardown step waits on something — likely the joined peer B (A is the manager). Kernel stacks are all generic futex waits; since the commit that adds this sentence the capture also takes every thread's USER stack (the daemon's SIGQUIT handler writes the signalled thread's frames to its log; `printWedge` sends one per thread, serialized, ~0.1 s each; checked by hand on a live daemon: 80 threads, 8 s, every frame symbolized), on `umount A`, on every peer's umount and on every exit wait — the next sighting names the step. The clock cuts (`57d9090`, `fa3fe60`) were reverted for the move checkpoint: the wedge appeared only after them (3 of ~9 VM gates vs 0 of ~88 before) though lanepark's audit found no stall in the clock arithmetic — they most likely expose an older teardown race by changing timing; re-land them once the wedge is fixed | hang |
| smoke "THE SHARED HOT DIRECTORY ACROSS DAEMONS — A (the manager) mkdirs `hot`; B JOINED storms creates into it …" | phase 4 (C, a supplier of 21 stripes, killed mid-storm): the entry count of `hot` at A outside its bound (`smoke.zig` "listed >= counted and listed <= counted + 4"); A's log: a create on `hot` parked 5 s past `meta_backend_done` across C's death (the FUSE op watchdog), `mux session failed on TransportFailed`. In 101 passing train runs the overshoot past the counted names is 0 (57) or 1 (44), never 2, so the red most likely fell SHORT: a counted (acked) name missing after C's kill — the C17 class (a stripe record in the dead supplier's slot). The failing run printed no numbers; since the commit that adds this row the rig names the missing and the uncounted entries and prints A's recovery and cross-owner counters when the bound fails (`reportHotCounts`) | 1 of ~124 local train runs (2026-11-29T14:26Z on `c418023e`, `.gate-train/local-c418023e6444-20261129T140139Z.log` line 2948) | Justin — next: loop the row with the diagnostic; the lost name's stripe decides between a durability gap at the supplier (an ack before its journal landed) and a compensation of a visible insert | product (recovery: a supplier's death loses or duplicates an entry of a striped directory) |
| nvmet "pr5 F12 — a member held unregistered through a slot handover, a GrowRing and a node read" (and its sibling F14) | FIXED `1932d3fe`: the door stamped a holder op at ADMISSION; a committer that waited on a dead manager's wire timeouts before its commit refreshed the slot's idle clock tens of seconds after its client's op, and the cadence's release landed past the row's window (`docs/evidence/f12-f14-idle-clock-at-admission.md`). The note now carries the op's arrival (`tx.DoorTokens.since_ns`, `Door.enterSince`, `noteHolderOp` tolerant of a past stamp). Leaves this list after the train's three greens | ~1 in 15 train runs before; F12/F14 rows 5/5 on the fix | Justin | — |

## Retired 2026-10-23 (owner: "retire both" — the ledgered symptoms unseen in 61 local train runs, `rung-10-adjudication-audit.md` §5)

- smoke "THE `-o ro` READER OF A LIVE SET" — C's daemon not exiting 32 s after its umount signal; once C fail-stopped (ESTALE ×2) without the `ledger_advance` line in its log (`smoke.zig:4836`)
- unit `meta.sym.handover_moves` "THE MOVE MATRIX — offer pushed, stand raised (0003 §X.1) …" — `move matrix offered: rename answered HolderUnresolved` (`handover_moves.zig:737`): B's rename into A's directory while A's offer stands resolves no holder
