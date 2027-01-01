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
| nvmet "pr5 F3 — a superseded manager never wins the hold back (decision 0004 §4.12, §8.2) nor writes over its successor" | 2026-12-06T08:31Z (`611e11cd`): the successor S never printed `ready: ` in 60 s (`coverBringUpResidue → writeSlotStateEntry → journal_lane.wait → park` while `sqz-jrnl0` slept with nothing in flight). Root cause: `TaskState.wake()` plain `.acquire` load on `.scheduled`/`.notified` reordered ahead of `inbound` publish under x86_64 TSO (`docs/evidence/task-state-wake-store-buffer.md`). Fixed with SeqCst no-op CAS store-buffer drain + 3-thread exhaustive model | 2 of ~260 local train runs (2026-12-04 under extra load; 2026-12-06 under the oss VMs) | Justin — FIX LANDED (`TaskState.wake` SeqCst drain, `docs/evidence/task-state-wake-store-buffer.md`); awaiting 3/3 train retirement | product (bring-up: lost wake between producer publish and `TaskState.wake` under x86_64 TSO) |
| smoke "A LIVE MEMBER EVICTED WITH UN-LANDED STATE FAIL-STOPS (the re-join's negative arm, decision 0003 §BS)" | 2026-12-06T05:33Z (`21500b72`, `local-21500b726e81-20261206T053307Z.log:3105-3110`): `own/g`'s un-landed 64 KiB started flushing/minting a block before `judgeUnlanded`, so `w.holdsInflight()` (`a data block minted and not yet published`) fired before `h.unlanded()` (`write-side custody on 1 ino(s)`). Fixed in `smoke.zig` (accepts either un-landed data reason for `own/g`) plus real product fix in `joined.classifyRecoveredPage` + `recovery.releaseRecovered` so a `.free` page carrying our exact identity/term never spins 48 s to `T_park_max` (`docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`) | 1 of ~257 local train runs (2026-12-06T05:33Z, `21500b72`) | Justin — FIX LANDED (`joined.classifyRecoveredPage` + `recovery.releaseRecovered` + `smoke.zig`, `docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`); awaiting 3/3 train retirement | test rig + product (`awaitRecovered` `.free` race) |
| nvmet "the early claim probes' cost on a large ring, as counter deltas (review 4 minor 6)" | 2026-12-06T05:05Z (`7416f88f`): second mount (`pc-a2`) never printed `ready: ` in 60 s after reclaiming dead same-host claim — same `TaskState.wake()` x86_64 TSO store-buffer lost wake on bring-up's first journal-lane write (`docs/evidence/task-state-wake-store-buffer.md`) | 1 of ~255 local train runs (2026-12-06T05:05Z, `7416f88f`) | Justin — FIX LANDED (`TaskState.wake` SeqCst drain, `docs/evidence/task-state-wake-store-buffer.md`); awaiting 3/3 train retirement | product (bring-up: lost wake between producer publish and `TaskState.wake` under x86_64 TSO) |
| smoke "THE KILL ROWS (a) — kill -9 B mid-`tar -x` into A's directory ⇒ A evicts B at T_owner, records the death, recovers its region …" | `dead_appender_orphans` expected 0, found 1 (`local-a6e0c10f:1793`): `orphanImagesFn` checks CoW metadata B-tree node extents (`node.residueStampedBy`), not data blocks; `kill -9 B` mid-`tar` legitimately catches 1 in-flight `smoReplace` P1–P4/P5 node extent, which step 7c reclaims as C13 (`fsck --offline --scrub` 0 findings). Fixed: C13 logs reclaimed orphan extent, mid-`tar` kill bounds in-flight SMO orphans (`<= 4`), and the quiet 1-file kill row pins `0` orphans (`docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`) | 1 of ~232 local train runs (2026-12-04T22:45Z, `a6e0c10f`) | Justin — FIX LANDED (`recovery.zig` + `smoke.zig`, `docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`); awaiting 3/3 train retirement | test rig (mid-`tar` SMO CoW orphan legitimately reclaimed by C13) |
| smoke "32 CONCURRENT READERS OF .stats UNDER A CREATE STORM NEVER WEDGE THE MOUNT (decision 0003 §CC, §CO)" | `922188 of 923171 reads bad`, `daemon document UNREADABLE` (`local-c84b5fc3`). Fixed `virtual_inodes.Registry.forget(ino, nlookup)` + `kv_fs.forget` to decrement exact `nlookup` on every `FUSE_FORGET` (no longer wiping shared waiters' `g.kernel` refs on an early `open_table` eviction) plus `TaskState.wake` SeqCst drain covering `VirtualSource.build`'s `runBlocking` (`docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`) | 1 of ~230 local train runs (2026-12-04T21:47Z, `c84b5fc3`, with Y guests running) | Justin — FIX LANDED (`virtual_inodes.forget(ino, nlookup)` + `TaskState.wake` drain, `docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`); awaiting 3/3 train retirement | product (`virtual_inodes` partial `FORGET` refcount race + `TaskState.wake` lost wake) |
| smoke "A FILE ANOTHER MEMBER DELETED ANSWERS ESTALE ON A JOINED MEMBER'S OPEN DESCRIPTORS — NEVER ZEROS, NEVER SUCCESS, NEVER ANOTHER FILE'S BYTES" | phase "B unlinked, open on A": A read stale cached bytes after B's write because `ServedSink` queued `FUSE_NOTIFY_INVAL_INODE(ino, 0, 0)` fire-and-forget on `io-wq` before replying to B. Fixed by awaiting `Session.notifyInvalInodeAwaited` on `RecordShipService` (`docs/evidence/served-inval-awaited.md`) | 1 of ~228 local train runs (2026-12-04T18:53Z, `e370d56f`) | Justin — FIX LANDED (`servedNotifySeam` awaited invalidation, `docs/evidence/served-inval-awaited.md`); awaiting 3/3 train retirement | product (coherence: fire-and-forget holder page invalidation on served mutations) |
| shim smoke "RING APPENDS ACROSS TWO MEMBERS LOSE NOTHING — A (the manager) and B JOINED, both `-o interception` …" | `RingAppendBytesLost` (`shim/smoke.zig:903`): B's `token_recall` queued `FUSE_NOTIFY_INVAL_INODE` fire-and-forget on `io-wq` before acking, so B's `stat -c %s` read a stale size and `dd seek=$n` overwrote A's append. Fixed by awaiting non-sleeping `FUSE_NOTIFY_INVAL_INODE(ino, -1, 0)` synchronously in `tokenNotifySeam` before acking the recall (`docs/evidence/served-inval-awaited.md`) | 1 of ~226 local train runs (2026-12-04T16:53Z, `e4adf7f2`) | Justin — FIX LANDED (`tokenNotifySeam` awaited attr invalidation, `docs/evidence/served-inval-awaited.md`); awaiting 3/3 train retirement | product (coherence: fire-and-forget attr invalidation on token recall) |
| smoke "THE SHARED HOT DIRECTORY ACROSS DAEMONS — A (the manager) mkdirs `hot`; B JOINED storms creates into it …" | phase 4 (kill -9 C mid-storm): unsupervised `c` ran with default `SQUEEZEFS_META_ACK_POINT=apply` (50 ms flush-window exposure without `--supervise`, `mount.zig:1237`) while `storm_c3` created directly into C's own 21 local stripes, so `kill -9 C` could lose a counted local create before its O_DIRECT journal write landed. Fixed by spawning unsupervised `b`/`c` with `SQUEEZEFS_META_ACK_POINT=landing` (`docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`) | 2 of ~240 local train runs (2026-11-29 phase 4; 2026-12-05 phase 2, already fixed `6541eabf`) | Justin — FIX LANDED (`SQUEEZEFS_META_ACK_POINT=landing` on unsupervised `b`/`c`, `docs/evidence/flakes-rejoin-virtual-inodes-kill-rows.md`); awaiting 3/3 train retirement | test rig (unsupervised kill-9 under `ack_point=apply`) |
| smoke "ONLINE FSCK THROUGH THE ADMIN LANE …" | the two-daemon set's `scrub --online` from A: `[C3] … refcount 62 vs 64 reference(s)`, 1 or 2 BELOW the references, on a pack of the fill (mostly the sealed 64-tenant one); the older `37 vs 36` (`rung-10-c3-open-pack.md`) was above. Not known: whether the live count is wrong (then the block can be freed under its last tenants) or the merged census counts an inode in both members' views. Lead: 0–2 is what B's leased slots hold of the fill, and it needs the fill promoted by a syncfs before the scrub (215 blocks read, not 15) | 1 gate (2026-12-30, `feat/locks-fuse`, beside another project's suites). With `sync -f` on the rig's mounts every 200 ms, 2+2 at once: **17 of 24 on `dev` `27143d28`**, 13 of 24 on `feat/locks-fuse` | FIX LANDED 2026-12-31 (`docs/evidence/cross-slot-index.md`): the live count was wrong, and blocks were freed under live files. A block of two slot trees is counted by a durable token per slot held elsewhere; awaiting 3/3 train retirement | DATA LOSS on `dev` before it |
| smoke "FILE LOCKS SERVED BY THE MOUNT …" | `cluster_lock_unmarked_closes` 2: a RELEASE of a file with a lock found no close mark. Lead, not shown: the mark is an fentry program, and the kernel skips one that is already running on that CPU (`recursion_misses`); a program preempted mid-run lets another close on the CPU go unmarked. Read `recursion_misses` at the failure; an LSM program has no such guard (`CONFIG_BPF_LSM`) | 1 gate (2026-12-31, `fix/pack-refcount-below`, beside another project's LTP); 0 of 3 reruns of the row, the first two beside the same LTP | open | product, behind `SQUEEZEFS_TEST_CLUSTER_LOCKS`: a lock may be freed at the RELEASE, not the close; owed before PR-3 |
| smoke "THE KILL ROWS (b) — kill -9 A (the manager) mid-storm on B …" | `ParkedStatsUnreadable`: the parked joiner's `.stats` did not answer in time; B's watchdog shows a `getattr` of the root parked at `meta_backend_start` from 5 s to past 25 s, though the root's read should land from the last entry while parked | 1 gate (2026-12-31, the same run); 0 of 3 reruns | open | product (a parked joiner's root read) or load: not known |
| smoke "A DELETED FILE'S WRITE-CACHE RESIDENT LEAVES WITH ITS CLAIM, NEVER PROMOTED …" | `c3.evictions > c1.evictions` (`smoke.zig:17946`): 40 MB staged into the 64 MiB cache, 0 evicted, so the row never reached what it judges. Lead, not shown: the 5 s reclaim of deleted files ran in a different place among the batches under load | 1 gate (2026-12-31, `5f7a4ff2`, beside another project's LTP); 0 of 3 quiet reruns | open | test rig or product: not known |
| smoke "KILL -9 BETWEEN A PROMOTION'S COMMIT AND ITS RING RELEASE …" | arm (a), the clean unmount after `rm`: 0 corpse records, 1 expected (`smoke.zig:14670`); nothing failed or unnamed. Lead, not shown: the 5 s reclaim destroyed the corpse before the unmount could | 1 gate (the same run); 0 of 3 quiet reruns | open | test rig or product: not known |
| shim smoke "A RE-JOIN IN PLACE UNDER THE INTERPOSER (decision 0003 §BS) …" | `error.Timeout` feeding the `dd` writer's FIFO (`smoke.zig:8469`, `:8540`); `dd` had ENOTCONN from the write and the fsync. B's log stops at "retiring the incarnation and judging what it holds un-landed". No lead yet: start with why B's connection ended | 1 gate (the same run); 0 of 3 quiet reruns | open | not known |

## Retired 2026-10-23 (owner: "retire both" — the ledgered symptoms unseen in 61 local train runs, `rung-10-adjudication-audit.md` §5)

- smoke "THE `-o ro` READER OF A LIVE SET" — C's daemon not exiting 32 s after its umount signal; once C fail-stopped (ESTALE ×2) without the `ledger_advance` line in its log (`smoke.zig:4836`)
- unit `meta.sym.handover_moves` "THE MOVE MATRIX — offer pushed, stand raised (0003 §X.1) …" — `move matrix offered: rename answered HolderUnresolved` (`handover_moves.zig:737`): B's rename into A's directory while A's offer stands resolves no holder
