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

Retired 2026-12-08 (the train 3/3 on `a47e9951`, 08:03Z–09:26Z): smoke "A FULL DATA STORE ANSWERS ENOSPC — NEVER EIO …" —
opened 2026-12-06 after one miss in ~271 train runs (3,670 of ≥ 3,800 files, 17 MiB of `df` afterwards, on the write right
after the write cache's drain armed). Two theories fell (the open packs' room — one pack scope; the `writeCacheAdmits`
diagnostic — the wrong site for the reproduced miss). Reproduced under synthetic load with the pinned-budget row (1 miss in
~5 runs) and traced at the refusal: each data volume's writer window EMPTY with its first top-up in flight — the holder had
carved the 64-block grant (bits set, population 65 of 191) and the writer had not installed it, the carve's record riding
the journal lane — so `freeSupplyBlocks = remaining + (bitmap − population)` read 64 blocks short per volume for the length
of one record; the first top-up is the drain's first pack at the high water, where the fill's headroom is ~22 MiB. Fixed
`a47e9951`: the holder counts its own writer's carve as pending from the bits to the hand-over
(`HolderGrants.own_carve_pending` → `HolderView` → `freeSupplyBlocks`/`usedBlocks`); the loaded loop 40/40 clean;
`docs/evidence/enospc-own-carve-pending.md`.

Retired 2026-12-07 (the train 3/3 on `a3d3d24b`, 00:00Z–00:48Z; BACK at 02:17Z with a thirteenth miss; retired AGAIN the same day, the train 3/3 on `8b3512a4`, 02:55Z–04:17Z): nvmet "pr5 F12 / F14" — BACK on 2026-12-05 after the
retirement below, with TWO more causes under the five (misses 7–12, ~1 in 25 train runs): `c93c278e` (cause 6: the slot
handover's step-0 times drain parked in `lockPlan` behind the mount's TICK drain, which held the same inode guards while
parked on the ring's admission under the hold — the drain now takes its guard plan try-only, `fuse_times_drain_lock_busy`;
the first parked-fiber dump named it, `f12-f14-handover-drain-guard.md`) and `29772fa7` (cause 7: `transfer` step 1b
waited, bounded, for a commit admitted at the slot's door that was the succession park's own — "N commit(s) in flight
(acks held)" until the re-registration — and deferred every release of the hold; under a park the release now goes on to
the device, meets Held and releases its locks as decision 0004 §8.2 says, `slot_handover_drains_under_park`, with a new
step 2c re-checking the door before the page; `f12-f14-handover-drain-under-park.md`) and `f1640327` (cause 7b: the thirteenth miss — `drains_under_park 19, deferrals 19, handover 0` — deferred at step 2c without touching the device because the slot's tree was quiescent with its commits stuck and step 2 ran no cycle; under a park ONE cycle now runs regardless, where the fenced device answers Held: 488 handover Held returns in the row's hold against 0). The pattern over all seven: one
hold-time wait at a time surfacing in the cadence's single pass, each hidden by the one before it. Read on a miss:
the row's cadence counters (`printNoHandoverDiagnostics`, now in every shape) and the SIGQUIT parked-fiber dump.

Retired 2026-12-05 (the train 3/3 on `41a2f9ae`) — and BACK the same day (the paragraph above; a seventh miss at 18:27Z): nvmet "pr5 F12 / F14" — FIVE stacked causes, each
hidden by the one above and each fix exposing the next: `1932d3fe` (the idle clock stamped at the door's admission),
`641fee28` (no cadence kick under a hold without the growth flag), `1e123a3c` (the release's cover cycle waited the SMO
lock out behind the GrowRing tick), `e370d56f` ("must not wait" was a threadlocal; the cadence pass is a fiber),
`41a2f9ae` + the commit after it (the drain commit stalled on a full ring that could not grow under the hold —
`conveyor.Deps.must_not_wait`; `41a2f9ae` asked it on the PASS's fiber and never fired — a sixth miss at 06:24Z in the
author's idle-train gates —, the second asks at `commit` on the COMMITTER's fiber with `JournalCore.wouldAdmit`).
Evidence: `f12-f14-idle-clock-at-admission.md`, `f12-f14-cadence-kick-under-park.md`, `f12-f14-cadence-smo-lock-bound.md`,
`f12-f14-cadence-fiber-flag.md`, `f12-f14-full-ring-must-not-wait.md`. The counters landed with cause 2 made each next one
readable from the row's own line; ~1 in 15 train runs before, 0 of 3 on the last fix.

Retired 2026-12-05 (the same 3/3): nvmet "pr5 F7a"'s new shape ("drain refusal, inflight writes 0", 2 of 2 gates with two
idle Y guests on the host) — a 60 ms window observed from outside; `e370d56f` judges it from inside the flood
(`FloodCtl.inflight_at_refusal`). The guests stay stopped between `y-rig cross` runs.

Retired 2026-12-04 (the train 3/3 on `1e123a3c`): nvmet "pr5 F12 — a member held unregistered through a slot handover, a
GrowRing and a node read" and "pr5 F14 — a held handover beside the member" — THREE causes, each exposed by the last fix:
`1932d3fe` (the door stamped a holder op at ADMISSION, so a committer that had waited out a dead manager's wire timeouts
refreshed the slot's idle clock late — `f12-f14-idle-clock-at-admission.md`; 13 greens, then a miss); `641fee28` (under a
succession hold the tick kicked the cadence only with the growth flag, which needs a quiet pool — the cadence got NO pass;
`f12-f14-cadence-kick-under-park.md`; the cadence counters landed with it); `1e123a3c` (the counters on the next miss read
"one attempt, stuck": the release's cover cycle waited the SMO lock out behind the checkpoint task's tick, where the
joiner's GrowRing call to the stopped manager parks 10 s — now a bounded wait that defers; `f12-f14-cadence-smo-lock-
bound.md`; a miss prints J's threads). ~1 in 15 train runs before; 0 of 3 on the fix with the rows' done lines reading
hundreds of passes and deferred attempts under the hold.

Retired 2026-12-04 (the same 3/3): smoke "A MOUNT THAT RACES THE PREVIOUS UNMOUNT WAITS, THEN SERVES (xfstests
generic/604)", the single-writer arm — the racing mount refused EBUSY in the exiting holder's last milliseconds (a round
whose `/proc` reads tore judged it live); `27116ed0` `proc.stickyExiting`: a pid once judged exiting keeps the judgement
while it holds the lock, under the 36 s ceiling. 1 sighting (a full gate on 2026-12-04), 0 of 224 train runs before; the
row 40/40 on the fix.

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
| nvmet "pr5 F3 — a superseded manager never wins the hold back (decision 0004 §4.12, §8.2) nor writes over its successor" | 2026-12-06T08:31Z (`611e11cd`): the successor S never printed `ready: ` in 60 s. THE FIRST PARKED-FIBER DUMP NAMED THE WAIT: S's one parked fiber, on the main lane — `mountMain → meta_set.open → backend.open → coverBringUpResidue → cycleManaged → writeSlotStateEntry → smo.commitEntry → smo.writeEntry → journal_lane.wait → park`: the bring-up's residue-cover cycle waits, unbounded, for a slot-state SMO write the journal lane never submitted — S's log ends at "preempt-all removed 1 other host id(s) under WEAR" and the lane's thread sleeps in `io_cqring_wait` with nothing in flight. The journal lane's stage-B fiber (the one that should have woken to admit the cell) was outside that dump; since the commit after `611e11cd` the dump walks EVERY live lane (132 in a daemon) with each lane's inbox depth, ready length and wake words (`armed`/`written`/`consumed`). A request in the inbox but not yet admitted is covered by the wake alone — `tickFor` arms no backstop tick for it (`owesCompletion` false) — so a wake lost at the publish boundary parks the submitter forever. The first sighting (2026-12-04 20:53Z, under the author's loops) read `writer_guard_fenced never reached 1` 30 s after M0's SIGCONT; the two bring-up rows ("the early claim probes", twice) are very likely this path too LOADED CAMPAIGN 2026-12-08 (`~/tmp/suites/rows/loop.sh` under `load.sh`, 25 rounds + 10 + 3): the hang did NOT appear in 38 runs; what failed 13 times was the row's own assertion — the continued M0 fail-stopped by appender 0's page naming the successor's term (`writer_guard_identity_failures`, decision 0004 §4.4.2) before any write could meet the reservation conflict the row waited for (`writer_guard_fenced`); both are the guard's paths and M0 wrote nothing. The row accepts either since `84509d9f` (10/10 loaded) | 2 of ~260 local train runs (2026-12-04 under extra load; 2026-12-06 under the oss VMs) | Justin — next: the stage-B fiber's state and the lane's inbox/wake words from the next dump, then the fix (the lost publish→wake step, or a backstop tick that covers an admitted-nothing inbox) red-first | product (bring-up: a mount's first journal-lane write never submitted — a lost wake between the publisher and the lane's fiber) |
| smoke "A LIVE MEMBER EVICTED WITH UN-LANDED STATE FAIL-STOPS (the re-join's negative arm, decision 0003 §BS)" | the eviction verdict was `poisoned` (right) but B's log lacked the exact reason the row asserts, "cannot re-join in place — write-side custody on 1 ino(s)" (`smoke.zig:7928`): under load the un-landed custody at eviction time read differently (another count, or another reason first). The row now prints B's re-join / custody / poison lines on that miss | 1 of ~257 local train runs (2026-12-06T06:17Z, `21500b72`, a gate run with the oss VMs and a Y guest up) | Justin — next: the lines on the next sighting; likely the row's assertion pinned to one count where the law is "any un-landed custody fail-stops" | test rig (an assertion on the reason's exact count) until the lines say otherwise |
| nvmet "the early claim probes' cost on a large ring, as counter deltas (review 4 minor 6)" | the second mount (`pc-a2`, after `kill -9` of the first) never printed `ready: ` in 60 s: its log ends at "reclaiming the writer claim of a provably dead same-host holder (pid …, 1 s old)" — a bring-up stuck (or silent and slow) between the reclaim and the 256 MiB ring's replay. The timeout path printed the log only; `awaitLog` now dumps a live daemon's threads and parked fibers on a timeout — very likely the F3 row's path (a bring-up SMO write waiting on the journal lane; the dump will say) | 1 of ~255 local train runs (2026-12-06T05:05Z, `7416f88f`, `.gate-train/local-7416f88f0cd1-20261206T042959Z.log`) | Justin — next: the dump on the next sighting (a bring-up wait after a claim reclaim is the self-request-deadlock family, `k74-bringup-self-request-deadlock.md`) | product (bring-up: a mount after a dead same-host holder's reclaim does not come ready) until the dump says otherwise |
| smoke "THE KILL ROWS (a) — kill -9 B mid-`tar -x` into A's directory ⇒ A evicts B at T_owner, records the death, recovers its region …" | `dead_appender_orphans` expected 0, found 1 (`smoke.zig:5396`): A's recovery of B's region found ONE image B had written that no name reaches (recovery.zig step 7c, the census by content, C13) and returned it — no leak, every other count as the row states (evictions 1, recorded 1, acted 1, recoveries 1, rollbacks 0; fsck clean). The row's claim is that a kill mid-`tar` leaves no orphan (an unacked entry's bytes are RAM's, a refill is returned unnamed): the sighting says a data image can land before the commit that names it, or the census judged an unclaimed extent as written | 1 of ~232 local train runs (2026-12-04T22:45Z, `a6e0c10f`, `.gate-train/local-a6e0c10fbaa0-20261204T224552Z.log`) | Justin — next: the census names the orphan's extent and the inode it would have belonged to (the tar entry) on a miss; then the ordering question — whether a data image may land before its naming commit (§AL.5 says a claim's bytes land first) and the row's claim adjusted or the ordering enforced | product (recovery accounting: an orphan image after a member's kill — a leak-free return, but the row's law says none) |
| smoke "32 CONCURRENT READERS OF .stats UNDER A CREATE STORM NEVER WEDGE THE MOUNT (decision 0003 §CC, §CO)" | `922188 of 923171 reads bad`, `0 renders`, `daemon document UNREADABLE` at the end: the supervised daemon stopped serving `.stats` early in the herd and never came back (its death or wedge; the reads' error text and the daemon's log were not kept — the row now prints the bad reads by error text and the daemon's last 80 lines on a miss). Both Y guests were running idle on the host at the time (one at a third of a core) | 1 of ~230 local train runs (2026-12-04T21:47Z, `c84b5fc3`, `.gate-train/local-c84b5fc39d8c-20261204T212135Z.log`) | Justin — next: the next sighting's diagnostics; the guests stopped between `y-rig cross` runs from now on | product (the stats inode under a herd: the daemon stopped answering) until the diagnostics say otherwise |
| smoke "A FILE ANOTHER MEMBER DELETED ANSWERS ESTALE ON A JOINED MEMBER'S OPEN DESCRIPTORS — NEVER ZEROS, NEVER SUCCESS, NEVER ANOTHER FILE'S BYTES" | phase "B unlinked, open on A": B wrote 4096 B into its open descriptor of `d/g` (ok), A's read of its own open descriptor of the same file returned 4096 B of OTHER bytes (`sha f52af7ee…`, zeros 0; wanted B's `725bcd6c…`) — `MISMATCH`, `book.misses 1` (`smoke.zig:18150`). Every ESTALE/EIO/SIGBUS arm of the row held; B's counters `fuse_estale_record_gone 62 ship_gone 6`, A's `dlm_token_grants_deleted 55 record_ships_gone 6` | 1 of ~228 local train runs (2026-12-04T18:53Z, `e370d56f`, `.gate-train/local-e370d56f6c37-20261204T182831Z.log`) | Justin — next: loop the row under load with both members' token/ship counters and the read's source (cache, staged, map) printed at the miss; a stale read of an unlinked-but-open file across members is a token-coherence question (the writer's token should recall A's cached bytes before B's write lands) | product (coherence: a joined member's open descriptor reads stale bytes after another member's write to the unlinked file) |
| shim smoke "RING APPENDS ACROSS TWO MEMBERS LOSE NOTHING — A (the manager) and B JOINED, both `-o interception` …" | after B's deliberate eviction (`SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD`, UnknownLease, retired and re-joined in place, §BS) the file B appended through its ring differs from the expected image at byte 1048603 — 27 bytes into the appended region (`RingAppendBytesLost`, `shim/smoke.zig:903`): an acked append lost or misordered across the eviction and the re-join. The ring served 16 writes, 30 reads; sessions 2 → 2 | 1 of ~226 local train runs (2026-12-04T16:53Z, `e4adf7f2`, `.gate-train/local-e4adf7f2b604-20261204T162548Z.log`) | Justin — next: the row looped under load with the appended image dumped on a miss (which bytes, whose ack); the §BS judgement of what the retired incarnation held | product (durability: an acked ring append across a live member's eviction) |
| smoke "THE SHARED HOT DIRECTORY ACROSS DAEMONS — A (the manager) mkdirs `hot`; B JOINED storms creates into it …" | phase 4 (C, a supplier of 21 stripes, killed mid-storm): the entry count of `hot` at A outside its bound (`smoke.zig` "listed >= counted and listed <= counted + 4"); A's log: a create on `hot` parked 5 s past `meta_backend_done` across C's death (the FUSE op watchdog), `mux session failed on TransportFailed`. In 101 passing train runs the overshoot past the counted names is 0 (57) or 1 (44), never 2, so the red most likely fell SHORT: a counted (acked) name missing after C's kill — the C17 class (a stripe record in the dead supplier's slot). The failing run printed no numbers; since the commit that adds this row the rig names the missing and the uncounted entries and prints A's recovery and cross-owner counters when the bound fails (`reportHotCounts`) — and a SECOND shape 2026-12-05T15:45Z (`cfe2165f`, `.gate-train/local-cfe2165fc0a9-20261205T151912Z.log`): phase 2's flip — B's two supply RPCs sent, `dir_stripe_supplied` 21 of 42 (`smoke.zig:6970`): one supplier (A or C) answered no stripes — `supplyRemote` → 0 (unreachable: no link yet, a reply timeout, or a refusal) and its batch stayed with the holder, by the law. Since the commit that adds this, the miss prints B's supply counters, each supplier's `supplies_served`/`dying_refusals` and the three logs' supply/stripe/wire lines THIRD sighting 2026-12-08 (an orphaned gate on `fe41fbfe`, `.gate-train/local-fe41fbfea420-20261208T163337Z.log`), the second shape WITH its diagnostic: `B: rpcs 2 supplied 21 declined 1; A: supplies_served 1 dying_refusals 0; C: supplies_served 1 dying_refusals 0` — both suppliers answered, one SHORT (not unreachable). A supplier answers short when its minter dries mid-batch (its own slot mid-handover in this storm) or its records cannot be written (0); the holder mints the remainder, which the protocol states as the law. Since `6541eabf` the supplier counts the cause (`dir_stripe_supply_short_mint` / `_short_write`), the miss prints them, and the row asserts the law (≥ one share supplied, ≤ one decline, the flip whole) instead of the exact split; 12/12 under synthetic load. The FIRST shape (phase 4's entry count after C's kill) stays open | 2 of ~240 local train runs (2026-11-29 phase 4; 2026-12-05 phase 2) | Justin — next: loop the row with the diagnostic; the lost name's stripe decides between a durability gap at the supplier (an ack before its journal landed) and a compensation of a visible insert | product (recovery: a supplier's death loses or duplicates an entry of a striped directory) |

## Retired 2026-10-23 (owner: "retire both" — the ledgered symptoms unseen in 61 local train runs, `rung-10-adjudication-audit.md` §5)

- smoke "THE `-o ro` READER OF A LIVE SET" — C's daemon not exiting 32 s after its umount signal; once C fail-stopped (ESTALE ×2) without the `ledger_advance` line in its log (`smoke.zig:4836`)
- unit `meta.sym.handover_moves` "THE MOVE MATRIX — offer pushed, stand raised (0003 §X.1) …" — `move matrix offered: rename answered HolderUnresolved` (`handover_moves.zig:737`): B's rename into A's directory while A's offer stands resolves no holder
