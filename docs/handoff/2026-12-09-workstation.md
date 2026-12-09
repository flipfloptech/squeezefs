# Handoff — 2026-12-09

Supersedes `docs/handoff/2026-11-30-workstation.md` for next action. That
note keeps the chronology: the 7.4 bring-up, F12/F14's seven causes, the
v0.3.0 window, the ENOSPC carve, lazy binding, and the loaded-row
campaign. Evidence and numbers live in `docs/evidence/` and
`docs/gates/flakes.md`.

## Current state

**`dev` = `origin/dev` = `9ad44cb2` (docs) over code head `6541eabf`,
tree clean.** Tags `v0.3.0` (`162e1e43`) and `v0.3.1` (`78f0008b`) are
pushed. The only worktree is `.wt-train` (detached at `6541eabf`). No
scratch branches.

The train's last count is **3/3 green on `6541eabf`** (2026-12-08
18:08Z / 18:34Z / 18:59Z; 1878 / 1534 / 1517 s). `9ad44cb2` is
documentation over that head, so it inherits the verdict
(`scripts/gate-train` gates the newest first-parent commit whose diff
touches anything outside `docs/` and `*.md`; AGENTS.md Landing). **The
train is not running** — the previous session's monitors died with the
session. Restart it (`scripts/gate-train`) as the first resume step. A
monitor has a 10 h ceiling; a kill mid-gate leaves an orphan whose
result never reaches the ledger (that happened once on `fe41fbfe` and
is how the shared-hot second shape got its diagnostic). Restart the
monitor before the ceiling, and sweep leftovers if a gate is killed
(`squeezefs` mounts/daemons, nvmet subsystems, `fideli-*/smoke-*` under
`/build/tmp`).

**Kernel.** The host boots `7.4.0-rc5-1-mainline-sqz-rc` (the floor is
Linux ≥ 7.4, decision 0003 §DB.7). `fuse.enable_uring=Y`,
`nvme_core.multipath=N`. The live `fuse.ko` is our abort-gap rebuild
(`srcversion 2EDFECACFAF96CEFF627B2E`); stock is kept as
`fuse.ko.zst.stock`. It stays until kernel.org carries Bernd Schubert's
`fuse-fixes-for-7-5` series (change-id
`20261208-fuse-fixes-for-7-5-79288c4b8f8c`, base `d14d00a5`, the rework
of our patch as `dd29a8cb`). The series was tested on his exact diff in
the stock `sqz-y1` guest (`docs/evidence/k74-fuse-uring-abort-gap.md`).
The repo carries no kernel patch.

**Venue.** Idle at the time of this note: no gate, no loops, no perf
rig, no fio/mdtest, no squeezefs daemons, no nvmet subsystems. The
thermal governor is live (`/run/sqz-thermal-governor/`; level 1 = 4.0
GHz at ≥ 76 °C, level 2 = 3.2 GHz at ≥ 82 °C). Perf baselines need
level 0 (`journalctl -u sqz-thermal-governor` is LOCAL time). User zig
is 0.17.1; the venue (root) is 0.17.0. Scratch lives under `~/tmp/`.
A few stale `sqz-set-*` images from 2026-12-02 remain in `/build/tmp`
(optional cleanup; not from a live run).

**Playground (`/mnt/sqz`).** Down. The unit stopped cleanly at 2026-12-09
09:08 EST: `squeezefs umount --lazy`, no holders, journals healthy
(meta0 checkpoint 48847, meta1 48759), supervisor wait 0. It had been
up 1 d 17 h on the v0.3.1 dist binary, which is still installed:
`/usr/local/bin/squeezefs` = `squeezefs 0.3.1 (78f0008b300b, dist
profile, zig 0.17.0)`, `.debug` beside it. The unit is enabled. To
bring it back: `sudo systemctl start squeezefs-play && sudo chown
justin:justin /mnt/sqz`. Ask the owner to leave the mount before a
stop; a cgroup kill after a refused umount throws the write cache's
RAM residents away. The shim that pairs with this binary is
`zig-out-linux/lib/libsqueezefs_il.so`.

**Guests and VMs.** `sqz-y1` and `sqz-y2` are STOPPED (stock fuse
module restored in the guest). Keep them stopped between `y-rig cross`
runs. The owner's libvirt VMs `oss1` and `oss2` are running; leave
them up (owner ruling).

## What is on this head

Since the 11-30 note, in short:

- **v0.3.0** (`162e1e43`, 2026-12-06) — suites 3/3 on 7.4-rc5 (pjdfstest,
  LTP fs + syscalls, xfstests `-g auto`, mdtest, tar-x) and `y-rig
  cross` green; the train 3/3 on its parent. The kernel's one named
  deviation is the local fuse-module abort fix.
- **v0.3.1** (`78f0008b`, 2026-12-07) — lazy binding of the IL fd table
  plus the client's spin-regime reset (`2983fb97`;
  `docs/evidence/il-lazy-binding.md`). The train 3/3 after the tag.
  xfstests/LTP/pjdfstest and the cross-host rig were not rerun for this
  client-side point release (the tag says so).
- **F12/F14 retired** after seven stacked hold-time waits, the last
  three `c93c278e` / `29772fa7` / `f1640327` (causes 6, 7, 7b). The
  train 3/3 on `8b3512a4`; nine clean gates followed. On a miss, read
  the cadence counters and the SIGQUIT parked-fiber dump.
- **ENOSPC full-store row retired** (`a47e9951`: the holder's own carve
  is supply from the bits to the hand-over). Train 3/3; loaded loop
  40/40. `docs/evidence/enospc-own-carve-pending.md`.
- **F3's assertion** accepts either of the writer-guard's fail-stop
  detections (`84509d9f`). The bring-up hang the ledger names is a
  different shape and is still open.
- **Shared-hot directory, second shape** asserts the protocol's law
  (`6541eabf`): a short supplier batch falls to the holder; the
  supplier counts why (`dir_stripe_supply_short_mint` /
  `_short_write`). 12/12 under load. The first shape (phase 4 after
  C's kill) stays open.
- **Docs-only train rule** (`813c88f2`): the train gates the code head;
  docs commits inherit the verdict. Never run a full gate on a
  docs-only commit (owner ruling).
- **Clock-read cuts** re-landed (`198a38a9` and follow-ons); budget
  ≤ 1 fine read per request.

## Performance

The v0.3.0 data-rate tables (FUSE psync, FUSE io_uring, ring, direct),
the depth sweep, the mdtest legs, and the lazy-binding proof are in
`docs/evidence/perf-v030-rows.md`. README and QUICKSTART carry the
0.3.0 tables; QUICKSTART states that the shim is not free for
metadata. The 0.3.1 lazy-binding numbers (open+close 197k → 657k ring
/ 215k → 723k direct) live in the evidence note and have not been
folded into the README Status or tables.

The two items that were on the queue are closed:

1. The service thread's "parky" QD1 leg was the daemon's cold read
   cache after the matrix's O_DIRECT lay-down (262,144
   `ipc_dd_read_serves` = the 1 GiB file's blocks). `scripts/perf`
   now warms with a 4 KiB pass after lay-down (`MX_WARM=0` skips;
   `fe41fbfe`). Six fresh-mount QD1 legs: 450–478k, zero client parks.
2. The io_uring-on-FUSE single-stream 1 MiB sequential gap is the one
   ring's submitter: every punted request's completion funnels as task
   work to one task (46 GB/s at 78 % sys on one ring × QD16 vs 72 GB/s
   at 8 % sys on sixteen rings × QD1; pins/MiB exactly 256 in every
   shape; the daemon is identical per request). A FUSE `IOCB_NOWAIT`
   kernel patch would be the remedy. It is recorded, not pursued — the
   repo carries no kernel patch.

The perf queue has no product item. A known lever, not a defect: an
inode-layout cache for the per-op KV lookups (~3 µs in the service
thread, part of the FUSE worker's 13 µs). The daemon park governor's
window of 0 for single-session lanes is measured design; changing it
needs its own A-B-B-A. Harness: `sudo MX_RUNTIME=20 MX_ENGINE=psync
MX_COOL_C=70 scripts/perf/quiet.sh <arm> <rep>` (holds the gate lock
and every build slot).

## Open ledger rows

Eight rows in `docs/gates/flakes.md`, all instrumented, all waiting on
a sighting. Nothing to chase until a miss lands. A loaded campaign
(25 rounds each under `~/tmp/suites/rows/loop.sh` + `load.sh`,
2026-12-08) left six of them 25/25 clean; the F3 hang did not appear
in 38 loaded runs; the shared-hot first shape missed once early and
then 0/15 on a loaded recapture. **Do not loop these beside a train
that is counting a head's three greens** (owner-adjacent lesson,
recorded).

| Row | Class | Next on a miss |
|---|---|---|
| nvmet F3 bring-up hang (journal-lane write never submitted; S parked in `journal_lane.wait`) | product (lost wake between publish and the stage-B fiber, or a backstop tick for an admitted-nothing inbox) | the dump's stage-B state and the lane's inbox/wake words (`armed`/`written`/`consumed`) |
| nvmet "early claim probes" — second mount never `ready:` after a same-host reclaim | product (bring-up); very likely the F3 path | the `awaitLog` thread + parked-fiber dump |
| smoke "THE SHARED HOT DIRECTORY" — **first shape only** (phase 4 entry count after C's kill) | product (recovery of a striped directory) | `reportHotCounts`: the lost names and A's recovery / cross-owner counters |
| smoke "THE KILL ROWS (a)" — `dead_appender_orphans` 1 after a mid-`tar` kill (fsck clean, no leak) | product (recovery accounting) | the census's orphan extent and the inode it would have belonged to |
| smoke "32 CONCURRENT READERS OF .stats …" — daemon stopped serving `.stats` under the herd | product until the diagnostics say otherwise | the bad-read error texts and the daemon's last 80 lines (the row prints them now) |
| smoke "A FILE ANOTHER MEMBER DELETED …" — A's open descriptor read another file's bytes after B's write to the unlinked file | product (token coherence) | both members' token/ship counters and the read's source (cache, staged, map) |
| shim "RING APPENDS ACROSS TWO MEMBERS LOSE NOTHING" — 27 bytes into the appended region after B's eviction and re-join | product (durability). Lead: the old stash `fix/alternating-appends` ("B appends at a stale EOF") | the dumped image (which bytes, whose ack) and the §BS judgement of the retired incarnation |
| smoke "A LIVE MEMBER EVICTED WITH UN-LANDED STATE FAIL-STOPS" — verdict `poisoned` (right), reason text not the exact string | test rig (assertion pinned to one count) until the lines say otherwise | B's re-join / custody / poison lines (the row prints them) |

F12/F14 and the ENOSPC full-store row are retired. If either returns,
the counters and the dump (F12/F14) or the `write cache claim:` line
(ENOSPC) are the first things to read.

## Owed to the owner

- **Bernd's fuse-fixes series.** The guest test of his rework is in
  the evidence note. A 1–2 line `Tested-by` reply was drafted in the
  previous session and not sent. The owner sends it.
- **README Status** still names release train `0.3.0`. `v0.3.1` is
  tagged; the Status and the data-rate tables have not been bumped.
  Leave them until the owner asks.
- **Release-gate in-process half** (`-Drelease-gate=true`): on this
  7.4 kernel the seven `FUSE_SYNCFS` rows run and pass. What remains
  are the `multipath=Y` skip (the Y posture, covered by `y-rig cross`
  once per release) and the five harness-armed seam knobs — a ruling
  or a Y-host run.
- **Standing observations, still open:** the 60 s idle-session hazard
  (`onManagerLinkLost` parks a registered host it can never clear);
  a forest pins one 256 KiB slot-root per touched mint slot, outside
  the node-cache budget.

## Standing rules (so they are not re-learnt)

- Never amend or force-push landed `dev`. Recover a bad local commit
  with `git reset --soft origin/dev`. Never push a branch; tags are
  pushed by hand (`git push origin v<tag>`).
- One full gate at a time (`scripts/venue` holds every build slot and
  the gate lock). Heavy non-gate commands take `SQZ_VENUE_SLOT=1`.
- Build a test binary once, then loop it; a per-iteration `zig build`
  under load will starve and silently exceed its timeout.
- `zig build smoke -Dtest-filter=…` can print "failed command" with
  every row passing — read the rows; the same binary run directly is
  the exit status.
- Y guests are STOPPED between `y-rig cross` runs. `oss1`/`oss2` stay
  up. Those VMs are the owner's; do not stop them.
- Ask the owner before treating an empty `/mnt/sqz` as data loss; they
  experiment there.
- The ledger is a defect queue: a listed row is a rare bug owed a
  fix, never a tolerance (owner ruling 2026-12-02).

## Resume

1. Restart the train: `scripts/gate-train`. It should idle at 3/3 on
   `6541eabf` (docs head inherits). Keep a monitor on its output and
   restart that monitor before its 10 h ceiling. Pair it with the
   thermal guard (`Tctl ≥ 92` or level ≥ 4).
2. Remount the playground if the owner wants it: `sudo systemctl
   start squeezefs-play && sudo chown justin:justin /mnt/sqz`. The
   installed binary is already v0.3.1. Confirm with a write, `sync -f
   /mnt/sqz`, and a read.
3. The eight ledger rows wait on a sighting. When the train (or a
   loaded campaign the owner has approved) produces one, start from
   the "Next on a miss" column above and the row's own printout. Do
   not start a loop beside a counting train.
4. Confirm with the owner before starting new product work. The last
   explicit work order — the two perf items and the eight instrumented
   rows — is done.
