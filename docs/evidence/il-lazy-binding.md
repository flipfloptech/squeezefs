# The interposer binds at the first data op (lazy binding)

**Date:** 2026-12-07. **Tier:** full (the shim's fd table is a model-checked core; charter §7).
**Owner's words:** "if we have regressions or serious issues they need to be fixed" → "start the
lazy-binding rung now!". **Spec:** `docs/porting/il_shim.md` §2 (the divergence paragraph), charter
§7 (amended), decision 0002 row 572.

## The finding

mdtest with and without the shim on 0.3.0 (`perf-v030-rows.md` §mdtest): under the preload,
open+close ran at 0.23–0.26× of the kernel mount's rate and file creation at 0.43–0.54× — the same
ratio the October matrix measured (0.28×). Per rank ≈ 160 µs per open+close against ≈ 38 µs plain.
The cause was structural: every `open` of a regular file on the mount ran the whole ladder —
`fstat`, `F_GETFL`, a synchronous BIND carrying the fd itself over `SCM_RIGHTS` (the daemon installs
the descriptor, screens it, closes its copy and replies; serialized on the session's ctl lock),
`lseek` for the mirror seed — and every close an UNBIND, whether or not the file was ever read or
written. mdtest's open/close and create phases never are.

## The change

- **`open` installs a CANDIDATE cell** (`Table.candidate`): no syscall, no ctl traffic. The cell
  carries the fork-epoch snapshot taken before the open (the rule `ForkEpochBind` already pinned:
  the snapshot is the open's, however late the bind) and displaces a stale entry as before.
- **The first data op binds it in place** (`classify.resolve` → `bindCandidate`): the ladder's
  steps 2–8 unchanged, now under the description's offset lock. An offsetful op (`read`/`write`/
  `readv`/`writev`) takes the lock and waits for a bind in flight — its serve takes that lock
  anyway; a positional op (`pread`/`pwrite`/aio) try-locks and takes the real call once if another
  thread holds it (`bind_in_progress`, reason 23: AS-safe, a handler's pread never parks). The
  mirror is seeded from `f_pos` under the lock and armed iff the open-time snapshot is still the
  table's epoch.
- **A negative verdict sticks**: not ours, the screen, a refusal → the cell turns FOREIGN; later
  ops answer the real call off one atomic load, no `fstat`. The one transient answer (an establish
  in flight on another thread) leaves the candidate for the next op.
- **Dup siblings of a candidate share the cell**: one binding serves the description, one mirror,
  one UNBIND on the last close. `Drop.bound` tells `State.release` whether there is anything to
  send.
- **Lifecycle paths act on bound cells only** (`lookupBound`): `lseek`, `fcntl`, `fsync`, `mmap`
  on a candidate are the kernel's. `isBound`/`boundCount` count bound fds; `hasEntry`/`entryCount`
  count every state. `unbindIno` skips cells that name no inode.
- `State.probes` carries the ladder's probes (the real syscalls; a rig injects its mount), since a
  data op has no caller to hand them in. The eager form `classifyAndBind` remains for the
  linked-mode `squeezefs_il_bind` and the ladder's tests.
- The daemon is unchanged; the wire is unchanged.

## The model

`fd_table_model.LazySeed`: the binder takes the lock, seeds from `f_pos`, arms and serves; a
concurrent offsetful op takes the lock too and serves from the mirror if armed, else passes through.
Holds: the authoritative position counts both ops. WEAKENING: the op on a still-unbound candidate
passing through WITHOUT the lock — its kernel advance lands after the seed and before the arm, and
the mirror never sees it: `FinalViolated`. `ForkEpochBind` stands as the rule for the snapshot.

## Red → green

- `fd_table` "LAZY BINDING: a candidate is an entry, not a binding …" — candidate/bound/foreign,
  the shared dup cell, the arm against the epoch, `Drop.bound`, `unbindIno` skipping candidates.
- `e2e` "LAZY BINDING — an open installs a candidate and sends no BIND …" against the stub host:
  eight open+close pairs send nothing; the first pread establishes and binds (one BIND); a dup made
  before it rides the same binding; the mirror arms off the open-time snapshot; a fork between the
  open and the first op leaves it unarmed and the offsetful op kernel-seeded; a foreign fd (procfs)
  pays one `fstat` and never another; the last close sends the one UNBIND.
- The existing e2e rows, the ladder's unit tests and the LD_PRELOAD battery (`shim-smoke`: the
  plain battery, the direct write arm, ring appends across two members) are green unchanged.

## The numbers

mdtest `-n 10000 -u -i 1`, 32 ranks, one iteration each (±10–15 % between runs: single
iterations, 76–85 °C under the governor), the same rig and shapes as `perf-v030-rows.md` §mdtest;
"eager" = 0.3.0 at `127953e2`, "lazy" = this tree (a clean commit: the shim refuses to pair with a
`-dirty` build, which cost one rerun). k ops/s. The shim engaged 100 % on every row that moves data.

| op | FUSE | ring eager → lazy | direct eager → lazy | FUSE +4 KiB | ring +4 KiB eager → lazy | direct +4 KiB eager → lazy |
|---|---|---|---|---|---|---|
| File read (open+close) | 841 | 197 → **657** (3.3×) | 215 → **723** (3.4×) | 709 | 183 → 170 | 158 → 203 |
| File creation | 204 | 110 → **150** (1.4×) | 88 → **179** (2.0×) | 71 | 44 → 38 | 41 → 31 |
| File removal | 249 | 214 → 242 | 280 → 244 | 237 | 203 → 190 | 194 → 224 |
| File stat | 9,105 | 5,145 → 6,907 | 9,123 → 5,205 | 1,466 | 1,391 → 1,411 | 1,081 → 1,722 |
| Directory creation / stat / rename / removal | 217 / 4,141 / 208 / 216 | 209 / 6,464 / 187 / 213 → 173 / 6,570 / 167 / 165 | 226 / 11,493 / 200 / 203 → 150 / 6,640 / 197 / 223 | 183 / 8,268 / 183 / 208 | 202 / 8,695 / 171 / 186 → 172 / 9,061 / 166 / 149 | 240 / 14,857 / 219 / 225 → 145 / 6,330 / 127 / 143 |

- The open path is the result: open+close under the shim went from a quarter of the kernel mount's
  rate to 0.78–0.86 of it; creation from 0.43–0.54× to 0.74–0.88×. What remains is the interposer's
  per-call overhead (the guard, the symbol dispatch, the candidate cell).
- The +4 KiB shapes pay the same bind as before, at the first write instead of the open: parity
  within the run-to-run spread (creation 38/31 vs 44/41 is within it; the two legs ran at 79–85 °C).
- Directory and `stat` phases never enter the shim (`mkdir`/`rename`/`rmdir`/`stat` are not
  interposed, a directory fd never gets a data op): their deltas, both ways, are the single
  iterations' variance under the governor — the cool rerun of the direct arm put them back at
  parity (224 / 9,520 / 194 / 208).

## A defect the proof found: the client's spin regime stuck parky for a session's life

The first fio check on the ring arm came back WORSE under lazy binding — an A-B-B-A against the
eager shim (`.wt-train` at `813c88f2`), 4 KiB random reads, psync: QD1 418k/435k eager against
192k/318k lazy (p50 1.96 → 2.2–3.5 µs), QD32 ×4 1.65M/1.80M against 1.31M/1.59M; the daemon's
read path identical (all fast-path, one service thread), but the service thread parking 9× more per
op and the client making 3× the context switches. Not thermal, not the one atomic load the lazy
path adds per op.

The cause is in `ipc/client.zig`'s `waitDone`: the spin before a park is `WAIT_SPINS_DEFAULT`
(4096) or `WAIT_SPINS_PARKY` (256) "when the session's LAST op parked" — but `last_op_parked` was
set on a park and NEVER cleared. One park and the session spun 256 for the rest of its life: too
short for a ~2 µs round trip when the service thread must be woken, so every op parked on the
futex and the service thread parked with it — a regime, not a cost. Lazy binding exposed it because
the session's first op now fires the instant the daemon admits it, while the service thread is still
being spawned, so that first op parks; under eager binding the service thread was ready long before
the job's first op — and in production any stall past the window (a daemon pause, a scheduler
hiccup) would have latched a session the same way, permanently.

The fix makes "LAST op" literal: an op that completes inside its spin window clears the flag
(`client.zig`, one store). Test: "the spin regime follows the LAST op …" against the stub host
(a 5 ms held op parks and leaves the floor; a busy-polled fast op puts the full window back; red
with the clear removed — the flag stuck for 2 s of fast ops — green with it). The SDK's client is
the same `Session`, so it inherits the fix.

fio, the ring arm (`ram-sqz-il`), psync, 20 s rows, 4 KiB random reads, back to back against the
eager shim (`.wt-train` at `813c88f2`; every leg 100 % engaged; a `-dirty` build refuses to pair, so
the lazy legs run from a committed tree):

| leg | QD1 IOPS (p50) | client parks/op | svc sleeps/op | QD32 ×4 IOPS |
|---|---|---|---|---|
| eager A1 / A2 / A3 / A4 / A5 | 418k (1.96) / 435k (1.93) / 373k (2.13) / 462k (1.85) / 464k (1.83) | 0.016 / 0.014 / 0.019 / 0.013 / 0.014 | 0.015 / – / 0.033 / – / 0.018 | 1.65M / 1.80M / 1.64M / 1.53M / 1.65M |
| lazy, the latch in place: B1 / B2 | 192k (3.47) / 318k (2.19) | 0.043 / 0.026 | 0.135 / – | 1.31M / 1.59M |
| eager A6 | 442k (1.82) | 0.017 | 0.019 | 1.85M |
| lazy + the regime fix: B5 / B6 / B7 / B8 | **465k (1.85)** / 291k (2.19) / **448k (1.88)** / **452k (1.88)** | **0.001** / 0.003 / 0.001 / 0.002 | 0.013 / 0.074 / 0.014 / 0.012 | **1.78M** / 1.19M / **1.82M** / 1.52M |

With the fix the lazy shim is at parity with eager on both rows (QD1 448–465k against 442–464k;
depth 1.52–1.82M against 1.53–1.85M) and the client has stopped parking (0.1–0.2 % of ops against
eager's 1.3–1.9 %). The one low leg on each side (B6; eager's A3 at 373k) coincides with the
daemon's service thread parking 2–5× more per op — resolved 2026-12-08 as the first timed row's
cold read cache after the O_DIRECT lay-down (`perf-v030-rows.md` §"The parky leg resolved"); the
matrix warms the files now.
