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

Partly fixed 2026-12-04: nvmet "pr5 F12 / F14" — `1932d3fe` (the door stamped a holder op at ADMISSION; the note now
carries the op's arrival — `docs/evidence/f12-f14-idle-clock-at-admission.md`) was followed by 13 consecutive green
gates, then F12 missed again on `cd1e0cf9` (2026-12-04T05:54Z) with the same diagnostics. The row stays open below.

Retired 2026-12-04 (owner 2026-12-03 "no objections run with it"): smoke "THE TWO-DAEMON MATRIX — mount A (the manager)
→ mount B as a SECOND PROCESS …" — `umount A`: `daemon N has not exited 32 s after the signal`. Never on the product
venue: 0 of 218 local train logs (every local gate since 2026-10-16); its three sightings were the aarch64 `vm`'s
(2026-10-16), only after the clock-read cuts `57d9090`/`fa3fe60`, and that venue no longer exists (it needs a ≥ 7.3 arm64
kernel). With the cuts re-applied on `dev` (`fix/clock-read-cuts`) both matrix rows ran 400 times — 40 alone, 300 beside a
full gate, 60 beside two concurrent smoke loops — with 0 wedges (`docs/evidence/flakes-ledger-audit-2026-12-03.md`). The
capture stays armed: a daemon whose teardown outlives the umount verb's 32 s wait prints every thread's name, state,
wchan, kernel and user stack and its log's tail before the rig kills it (`rung-10-matrixwedge.md`), so a next sighting
names the step. B's block-129 tripwire of the same row was fixed in October (0003 §AU). The cuts' re-landing is a perf
item of its own now: the budget test reads ~27 fine clock reads per 4 KiB request on today's `dev`.

Retired 2026-12-03 (owner, 2026-12-03 "no objections run with it"): smoke "A DEAD MANAGER HOLDING A STRIPED HOT
DIRECTORY (rung 10 recovery item 6)" — both shapes' trigger (a live B evicted at T_owner while its member beat sat
in an inline wire call) fixed by `13e3334` (the beat renews and waits on nothing else, `rung-10-recovery-double-park.md`);
neither shape in the 124 local train runs (101 green, 43 heads) from 2026-10-24 to 2026-12-03 nor in any of their logs
(`xv_cross_owner_steps_rejected`, `StatsUnreadable`, a HUNG TEST on the row: 0 of 131 logs).

| Row | Symptom | Rate / where seen | Owner | Class |
|---|---|---|---|---|
| smoke "A MOUNT THAT RACES THE PREVIOUS UNMOUNT WAITS, THEN SERVES (xfstests generic/604) …", the single-writer arm | the racing mount waited behind the exiting holder (`writer lock: pid N holds it and is exiting (a squeezefs umount of its mountpoint is in flight) — waiting for its release`), the holder's supervisor logged the daemon's exit and `writer guard released` at t+.228, and at t+.234 the racing mount REFUSED: `another squeezefs process, pid N (exited), holds the writer lock — … EBUSY` (`racedUnmountCycle`, `smoke.zig:9832`: the second mount exited 1). `proc.flockExclusive` re-judges the locker every round; in the holder's own exit window (session closed, mount gone, process not yet reaped) `judgeExiting` can no longer classify it (its `/proc` cmdline/exe read empty, the main thread not yet Z) and answers null — a LIVE holder of this binary — so the loop refused at once instead of waiting out the exit. An exiting holder never comes back: a pid once judged exiting (`waiting_on`) should keep that judgement until the flock succeeds or the 36 s ceiling | 1 of 1 full gate on the F12 cadence-fix tree (2026-12-04T07:0xZ, `~/tmp/suites/k74/f12c/gate.log`); 0 of 224 train runs | Justin — FIXED `27116ed0`: `proc.stickyExiting` — a pid once judged exiting keeps the judgement while it holds the lock, under the ceiling (tie test red→green; the row 40/40 on the fix). Leaves this list after the train's three greens | product (mount: a mount racing an orderly unmount is refused EBUSY in the holder's last milliseconds) |
| nvmet "pr5 F12 — a member held unregistered through a slot handover, a GrowRing and a node read" / "pr5 F14 — a held handover beside the member" | J's cadence never attempts the release of its idle surplus slot within burst_end + 82 s + 20 s: `slot_offers 0 slot_forced_shrinks 0 slot_handover_deferrals 0`, no "did not land this tick" line, J's log a series of 10 s wire timeouts to the stopped manager, `joined_ring_grow_deferrals` ~1130 (a pass: ~730). `1932d3fe` removed one cause (a late door admission refreshing the slot's idle clock). The remaining one, read from the code 2026-12-04: on a joiner the cadence's kick rides `onCheckpoint`, which a HELD page write (`error.Held`: the member fenced/unregistered — F12's state) ends before `kickCadence()`; the tick's kick (`afterTick`) runs only under `succession_reassert_growth`, set by the member-fence beat only when `wantsRegister` — a readable report AND `pool.writesOutstanding() == 0`. With growth deferred (writes outstanding) the flag never sets and the cadence gets NO pass during the hold. Cause 2 fixed `641fee28` (`docs/evidence/f12-f14-cadence-kick-under-park.md`): `JoinedSet.tickKicksCadence` — a tick under a succession park with no landed cycle kicks the cadence itself (tie test red→green); the row alone with the fix: "cadence under the hold: passes 120 -> 850, release attempts 322". `slot_cadence_passes / idle_candidates / release_attempts / busy` count it from now on (printed on a miss and on the done line) — and on its FIRST gate F14 missed with the counters on: `slot_cadence_passes 703 idle_candidates 3 release_attempts 1 slot_cadence_busy 1 deferrals 0`: the cadence ran, judged the slot idle, attempted ONCE and the attempt is STUCK. Cause 3 (the commit after `27116ed0`): the attempt's cover cycle (`cycleOnce` → `be.checkpointNow`) took the SMO lock uncancelably, and the checkpoint task holds that lock through its cycle AND `afterTick` — where a joiner under a succession hold makes its GrowRing wire call to the stopped manager, 10 s a tick (987 grow deferrals); the cadence is one pass at a time, so that wait hid every later release. Fix: `checkpointNowWithin` — the lock polled until the handover's drain bound, else `HandoverDeferred` (`slot_cadence_smo_waits` counts it; tie test for the bounded pass). On a miss the row now also prints J's threads (`testkit_threads.printWedge`, the matrix-wedge capture shared) | ~1 in 15 train runs: F14 2026-11-29; F12 2026-12-02 (`99c0f745`), 2026-12-03 (`be8f269d`), 2026-12-04 (`cd1e0cf9`, after 13 greens on `1932d3fe`); F14 2026-12-04T08:55Z (`641fee28`, the first gate on cause 2's fix); never red alone (64/64; 5/5 traced tier passes) | Justin — leaves this list after the train's three greens on the fix | product (resource law: a held member's surplus slot stays leased for as long as its registration is held) |
| smoke "THE SHARED HOT DIRECTORY ACROSS DAEMONS — A (the manager) mkdirs `hot`; B JOINED storms creates into it …" | phase 4 (C, a supplier of 21 stripes, killed mid-storm): the entry count of `hot` at A outside its bound (`smoke.zig` "listed >= counted and listed <= counted + 4"); A's log: a create on `hot` parked 5 s past `meta_backend_done` across C's death (the FUSE op watchdog), `mux session failed on TransportFailed`. In 101 passing train runs the overshoot past the counted names is 0 (57) or 1 (44), never 2, so the red most likely fell SHORT: a counted (acked) name missing after C's kill — the C17 class (a stripe record in the dead supplier's slot). The failing run printed no numbers; since the commit that adds this row the rig names the missing and the uncounted entries and prints A's recovery and cross-owner counters when the bound fails (`reportHotCounts`) | 1 of ~124 local train runs (2026-11-29T14:26Z on `c418023e`, `.gate-train/local-c418023e6444-20261129T140139Z.log` line 2948) | Justin — next: loop the row with the diagnostic; the lost name's stripe decides between a durability gap at the supplier (an ack before its journal landed) and a compensation of a visible insert | product (recovery: a supplier's death loses or duplicates an entry of a striped directory) |

## Retired 2026-10-23 (owner: "retire both" — the ledgered symptoms unseen in 61 local train runs, `rung-10-adjudication-audit.md` §5)

- smoke "THE `-o ro` READER OF A LIVE SET" — C's daemon not exiting 32 s after its umount signal; once C fail-stopped (ESTALE ×2) without the `ledger_advance` line in its log (`smoke.zig:4836`)
- unit `meta.sym.handover_moves` "THE MOVE MATRIX — offer pushed, stand raised (0003 §X.1) …" — `move matrix offered: rename answered HolderUnresolved` (`handover_moves.zig:737`): B's rename into A's directory while A's offer stands resolves no holder
