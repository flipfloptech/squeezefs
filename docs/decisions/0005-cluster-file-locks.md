# Decision 0005 — cluster-wide `flock` / `fcntl` locks

| | |
|---|---|
| Date | 2026-12-30 |
| Status | Revision 3 (2026-12-30): every ruling asked for so far is applied (§12): there is no `local` mode, and a close releases its locks before `close(2)` returns. PR-1 landed (`5deb6b4f`). |
| Amends (if accepted) | charter §4 "Bring-up" (never advertise the lock flags), §4 zero-message opens and the FLUSH latch (decision 0003 §AF, §AJ), §5.5 (a lock plane beside the token plane) |
| Repo state read | `dev` = `f751b6f3` |
| Kernel read | `7.4.0-rc5`, `/build/kernel/mainline-rc/linux-mainline-sqz-rc/src/linux`. Line numbers below are from that tree |
| Evidence | Code reading, plus two spikes: the recycle (§4.5) and the close mark (§4.8). Everything else is unprototyped; other numbers are quoted from the repo or marked as estimates |

## 1. Summary

Today `flock(2)` and `fcntl(2)` locks exclude processes on ONE mount. The daemon never advertises
`FUSE_POSIX_LOCKS` or `FUSE_FLOCK_LOCKS` (`src/fuse/codec.zig:914`), so the kernel keeps the locks
itself. Two nodes can both hold an "exclusive" lock on one file, and nothing tells them.

This design makes every lock cluster-wide, on every mount. There is no mode to choose: a single mount is
its own authority. In short:

* The **lock authority** for a file is the lessee of its inode's slot, the node that already grants
  its tokens and serves its shipped mutations. No central lock server.
* The **client mount** keeps the record of every lock it holds. The authority's table is RAM only
  and is rebuilt from the clients after a slot moves or its holder dies.
* A lock is released only after the holder's writes are visible to the next holder.
* A dead node's locks are released only after it is fenced and its journal is recovered.

The distributed half is mostly existing machinery. **The hard part is the FUSE boundary**: the
kernel's lock forwarding conflicts with three things this daemon relies on (§3), one of which
aborts the whole mount if ignored.

## 2. Goals and non-goals

**Goals**

* G1. `flock`, POSIX `fcntl` (`F_SETLK`, `F_SETLKW`, `F_GETLK`) and OFD locks exclude across all mounts.
* G2. Lock then read sees everything written before the conflicting unlock, on any node.
* G3. No lock outlives its owner: close, exit, `kill -9`, daemon death, node death.
* G4. No two live, unfenced nodes ever hold conflicting locks, across handover, failover and partition.
* G5. When `close(2)` or `exit(2)` returns, every lock it ends is gone for every later caller, on any node.
* G6. A lock on a slot this mount leases costs no RPC.

**Non-goals**

* Locks on a **directory**. The kernel never sends them to a FUSE daemon (`fuse_dir_operations` has no lock hook, `dir.c`), so
  `flock` on a directory keeps excluding within one mount only, and succeeds. Only a kernel patch could change it.
* Mandatory locking and cross-node file leases (`F_SETLEASE`; the kernel serves it locally, `file.c:3179`).
* Locks through a re-exporting knfsd: `fuse_setlk` refuses NLM's asynchronous locks with ENOLCK (`file.c:2595`).
* Coherence of dirty `mmap` pages at an explicit unlock. The application calls `msync` first.
* Locks surviving a daemon restart. The FUSE connection dies with the daemon, and every fd with it.

## 3. What the kernel imposes

These findings decide the design. K1–K3 are conflicts with shipped behaviour.

### K1. Release on close needs the messages we elide

With the flags on, the kernel records nothing locally. `locks_remove_posix` and `locks_remove_flock`
return early on their empty lists (`fs/locks.c:2781`, `:2810`), so the daemon learns of a close only by message:

| Lock | Released by | Today |
|---|---|---|
| POSIX | `FUSE_FLUSH{lock_owner}` on every `close(2)` | answered ENOSYS, so `fc->no_flush` latches for the connection (§AJ); CREATE replies `FOPEN_NOFLUSH` |
| `flock` | `FUSE_RELEASE` with `FUSE_RELEASE_FLOCK_UNLOCK` at last close (`file.c:370`) | under no-open the kernel drops the RELEASE (`file.c:116`) |
| OFD | **nothing names it**: the owner is the `struct file`, FLUSH carries `current->files`, and RELEASE carries an owner only for `flock` | — |

Advertising the flags without changing this would leak every lock an application does not explicitly
unlock. Both latches are per connection and cannot be undone, so this posture is fixed at mount.

### K2. The request timeout aborts the mount under a long wait

The INIT reply asks for a request timeout of `T_owner + T_park_max` = 135 s (§Z,
`src/fuse/geometry.zig` `requestTimeoutS`). The kernel ends the **whole connection** when any request in
userspace is older (`dev_uring.c:290`). A blocked `F_SETLKW` is such a request: one process waiting
over two minutes for a lock would take the mount down with ENOTCONN for everyone.

A reply alone cannot end a wait early. `fuse_setlk` turns the daemon's EINTR into `-ERESTARTSYS`
(`file.c:2604`), which restarts the call only if the task has a signal or a task-work notification
pending; otherwise the raw 512 would reach the application. FUSE has no "retry later" reply for locks.
§4.5 supplies the notification.

### K3. A blocked waiter holds a ring entry

A queue has 4–32 entries, chosen by the submitter's CPU (`task_cpu`, `dev_uring.c:1830`). A waiter
keeps its entry until answered. If waiters fill a queue, the unlock that would wake them is queued behind
them and never delivered: a deadlock. `SETLKW` has no payload, so it takes no pool buffer
(`fuse_uring_prep_buffer`); the scarce resource is the entry (header memory), not the 1 MiB buffer.

### K4. Interrupts arrive elsewhere, and can be lost

`FUSE_INTERRUPT` for a ring request comes through `/dev/fuse` (`dev_uring.c:1968`), which the sideband
reads and today only counts. Two races follow:

* The interrupt can reach the sideband before the worker has registered the waiter. The usual
  EAGAIN reply does not help: the ring request is not in the device's processing list, so it gets ENOENT.
* **A kernel gap:** `dev.c:1542` re-checks `FR_INTERRUPTED` after setting `FR_SENT`; the ring path
  (`dev_uring.c:1103`) does not. A signal landing before `FR_SENT` queues no interrupt at all. The
  task then waits for the reply, and even SIGKILL cannot end it.

### K5. Smaller facts

* `lock_owner` is a scrambled kernel pointer, unique only within one connection, and reused after free.
  A leaked lock could later be inherited by an unrelated process.
* The `fcntl`/`close` race cleanup in `fcntl_setlk` also relies on the empty local list, so it does nothing.
* RELEASE is asynchronous: `close(2)` can return before the daemon hears that a `flock` or OFD lock ended.
  §4.8 closes this. The kernel sends it synchronously only for virtiofs (`fuse_file_release`).
* A `GETLK` reply's pid is looked up in the local pid namespace. A remote pid could name an unrelated local process.
* `/proc/locks` no longer lists these locks.
* No message says whether an `fcntl` lock is OFD or POSIX: same opcode, flags and pid (found in PR-2). §4.9.

## 4. The mount

**4.1 Flags and messages.** Advertise both lock flags and force this posture:

| | Today | With this design |
|---|---|---|
| OPEN | ENOSYS (or served on a zero-copy session) | served, with a unique `fh` from `mintFh` |
| RELEASE | none under no-open | releases every lock taken through that `fh` |
| FLUSH | ENOSYS | answered OK; releases the owner's POSIX locks on the inode |
| CREATE | `FOPEN_NOFLUSH` | without `FOPEN_NOFLUSH` |

The write-back timer keeps its law: this FLUSH is not a durability point and drains nothing
unless it releases a lock (§6). A FLUSH whose owner holds no lock is answered inline by the ring worker.

**4.2 Cost** (measured, `docs/evidence/cluster-locks-costs.md`). Zero-copy sessions, the default for a privileged mount, already
serve OPEN and RELEASE. They gain one FLUSH per close: 1–2 µs, about 30 % off a 16-thread loop that only opens and
closes, and nothing measurable on create + write. A copying session gains the OPEN as well, which is dear: 1 → 11 µs per open + close.

A mount that answers every lock call ENOLCK (Q6) can hold no lock, so it has nothing to release at close and **keeps today's
posture**: zero-message opens and no FLUSH. That covers nearly every copying session, since both lack privilege. The dear case is
left to a daemon given `CAP_BPF` and `CAP_PERFMON` but not `CAP_SYS_ADMIN`.

**4.3 Releasing by `fh` (closes K1's OFD row).** The client records the `fh` each lock was taken through.
RELEASE means every descriptor of that open file is gone, so every lock taken through it is dead:
OFD and `flock` by definition, and POSIX because each process that closed it already sent a FLUSH.
This also covers the `fcntl`/`close` race, except where the file was `dup`ed; there the lock lasts
until the process next closes a descriptor of that file.

**4.4 Backstop.** The final FORGET of an inode proves no file is open. Any lock still recorded is
dropped and counted in `cluster_lock_stranded`.

**4.5 Blocking waits (K2, K3).**

* A waiting `SETLKW` registers and returns its fiber. It holds no op guard, lane or slot-door token,
  and is excluded from the deadline watchdog's overdue report.
* Each queue registers `W` extra entries beyond its data depth, without pool buffers, and parks at most
  `W` waiters. Data depth is never reduced. The next waiter gets ENOLCK, counted. `W = 64` is a placeholder.
  Entries may outnumber pool buffers (`cluster-locks-costs.md`); an entry costs its 288-byte header and an SQE slot.
* **The 135 s request timeout stays.** No request is allowed to reach it: the daemon *recycles* each wait
  every `R` = 60 s (under half the timeout, so one failed attempt can be retried).

**Recycling a wait.** The daemon makes the kernel restart the waiting system call, which the application
cannot observe:

1. The daemon runs a small BPF program that calls `bpf_task_work_schedule_signal` on the waiting thread. This
   sets `TIF_NOTIFY_SIGNAL`: no signal is sent, no handler runs, nothing is queued to the process.
2. The kernel's wait counts that as pending (`signal_pending`, `include/linux/sched/signal.h:408`), so FUSE sends an INTERRUPT.
3. The daemon answers EINTR, which becomes `-ERESTARTSYS`. On the way out the kernel clears the notification
   and, with no signal to deliver, re-executes the call (`arch_do_signal_or_restart`; x86-64 and arm64 alike).
4. The same `SETLKW` arrives as a new request with a new timeout. The authority holds the waiter's place in
   the queue for a short grace period, granting nothing to it meanwhile, then drops it if the call does not return.

If step 2's INTERRUPT does not arrive within 1 s, the daemon answers EINTR anyway only if the program reported
success, since the notification is then set.

This is a stock kernel interface (`kernel/bpf/helpers.c:4858`), callable from a `BPF_PROG_TYPE_SYSCALL` program. It needs
`CAP_BPF` + `CAP_PERFMON`, BTF, and no confidentiality lockdown. The mount probes it on one of its own threads and
if it fails, the mount comes up, names what is missing, and answers every lock call ENOLCK (Q6, §12). These are this repo's first BPF programs.

**Spike result** (2026-12-30, `7.4.0-rc5-1-mainline-sqz-rc` with the venue's patched `fuse.ko`, x86-64, as root). A stand-alone FUSE
server held the lock requests, once over `/dev/fuse` and once over io_uring with per-entry buffers. Both gave the same results:

| Case | Result |
|---|---|
| Control: EINTR with no notification | the raw 512 reached the application, as K2 predicts |
| `flock`, `F_SETLKW`, `F_OFD_SETLKW`, 20 recycles each, then granted | one successful call; no EINTR, no signal |
| 2,000 back-to-back recycles, two runs | every one restarted; every INTERRUPT arrived; worst turnaround 1.4 ms on the ring |
| Waiter on a second thread; waiter with all signals blocked | works; the other thread's sleep was not disturbed |
| Control: a wait held past a 15 s request timeout | connection aborted at 15.4 s (ECONNABORTED) |
| The same timeout, recycled every 5 s for 50 s | survived and was granted |
| A real signal after a recycle; SIGKILL | EINTR with the handler run once; the process died at once |

Not covered: arm64, buffer-pool queues, waiters in another pid namespace, the lost-interrupt window (K4), and this daemon itself.

**No supervisor is involved** (owner ruling, 2026-12-30). A frozen daemon is covered by two mechanisms every node already has:

* *For the cluster:* nodes watch each other. A daemon that stops renewing its membership lease is evicted at
  `T_owner` (45 s) and fenced, and its locks are released (§7).
* *For processes on that host:* the kernel aborts the connection after the 135 s timeout.

**4.6 Interrupts (K4).**

* The sideband looks up the interrupted `unique`. A registered waiter is cancelled at the
  authority, then answered EINTR; a signal is pending, so the kernel restarts or returns correctly.
* An unknown `unique` goes into a small, bounded, time-limited table that registration re-checks.
  The pair is a Dekker handshake and gets a model.
* A lost interrupt is bounded by the recycle: the next one answers EINTR and the pending signal, SIGKILL
  included, is delivered. The delay is at most `R` plus the 1 s wait. The real fix is upstream (§11).

**4.7 A grant is never undone.** A cancel that loses to a grant reports success, not EINTR. POSIX locks
merge with ranges the owner already holds, so reversing a merged grant could drop an older lock.

**4.8 A close is never late (K5; owner ruling, 2026-12-30).** A conflict must not be reported for a lock whose
file was already closed. The final `fput` runs `fuse_release()` before `close(2)` or process exit returns; only the
message to the daemon is asynchronous. So the daemon records the close there:

1. When an `fh` is about to take its first `flock` or OFD lock, the client puts `(device, fh)` in a BPF hash map,
   before the lock is asked for.
2. A small program on `fuse_release` (`fentry`) marks that entry. It changes nothing for an `fh` with no lock.
3. Before an authority answers "would block", or reports a holder to `F_GETLK`, for a `flock` or OFD lock, it asks the holder's client,
   `lock_verify`. That client reads the mark. If the file is closed it lands the writes (§6), releases, and says so;
   the authority judges the request again.
4. RELEASE, when it arrives, does the same work and removes the entry. Whichever comes first wins; the other finds nothing.

The caller that saw `close(2)` return asks afterwards, so the mark is already there. The cost falls on conflicts alone:
a map lookup if the holder is on the authority's node, one RPC if not. A blocking request is queued without
asking: RELEASE will free it. A holder that does not answer still holds, until it is evicted (§7).
POSIX locks need none of this: FLUSH is synchronous, and is answered only after the authority has acknowledged the release.

**Spike result** (2026-12-30, same kernel and host as §4.5, as root). A stand-alone FUSE server on `/dev/fuse`, the mark read straight after the close:

| Case | Closes | Marks missed | Marked too early | RELEASE not yet seen by the daemon |
|---|---|---|---|---|
| `close` | 100,000 | 0 | 0 | 99,320 |
| `dup`: only the last close counts | 20,000 | 0 | 0 | 19,883 |
| Two threads close two `dup`s at once | 10,000 | 0 | not checked | 1,001 |
| Last holder exits or is SIGKILLed, then `waitpid` | 2,000 | 0 | 0 | 222 |
| A mapping keeps the file open; `munmap` ends it | 5,000 | 0 | 0 | 5,000 |

The program ran in 38 ns on average; open + close stayed at ≈ 6.2 µs with or without it. Not covered: arm64, the ring transport,
a descriptor passed over a socket, and this daemon itself. `fuse_release` is not a stable interface: the mount must probe
that the mark works on its own mount, as it probes the recycle, with the same outcome if it does not.

*Rejected:* a synchronous RELEASE (a kernel patch, and the kernel avoids it because the closing thread can be the server's own);
waiting a grace period before answering "would block" (a guess, and it slows every honest conflict).

**4.9 What PR-2 changed.**

* **OFD and POSIX are one kind** to the table, since the daemon cannot tell them apart. The close mark of §4.8 therefore covers
  every lock; for POSIX it is redundant and harmless. Only deadlock detection must know (§8), and only when a call waits: a third
  program, `fentry` on `fuse_file_lock`, notes the threads that block in an OFD call. `F_GETLK` names an OFD holder's pid, where local Linux says -1.
* **A missing mark is not an open file.** The RELEASE that ends a lock removes the mark too, and can do so between a conflict and
  its look at the mark. A file counts as open only if its record is still there after the look; `lock_verify` (PR-3) answers by the same rule.
* **Threads are named in the daemon's pid namespace.** A caller outside it arrives as pid 0 and cannot be restarted: its lock
  is granted if free, else ENOLCK. In a nested pid namespace the OFD note misses, and that wait is not exempt from EDEADLK.
* **A wait that cannot be restarted is refused ENOLCK** after two periods, before the kernel's timeout would end the mount.
  The period is 4/9 of the request timeout, at most 60 s.
* **Teardown answers ENOTCONN, never EINTR**: with no signal pending, EINTR reaches the application as a raw 512 (K2).
* **`CAP_BPF` and `CAP_PERFMON` are not enough** where fuse is a module: finding its type information takes `CAP_SYS_ADMIN`.
  §4.2's dear case then exists only where fuse is built in.

## 5. The lock plane

**5.1 Authority.** The slot's lessee, found by the existing resolver (`slots/resolve.zig`) with its one
redirect. A lock on an unleased slot takes the normal first-touch lease. A `-o ro` member cannot lease,
so it ships to the volume's manager, which first-touches the slot. A quiescent `-o ro` mount has no authority and answers ENOLCK.

**5.2 State.**

* *Authority, RAM only:* per inode, a POSIX/OFD range list, a `flock` list and a FIFO wait queue. An owner is
  `(member id, member epoch, lock_owner, kind)`. The two lists never conflict with each other, as on local Linux.
* *Client, RAM only, the source of truth:* per inode, each held lock with its owner, `fh` set and pid, plus its waits.
* *Durable:* one bit per slot, `locks_present` (§7).

Range semantics (merge, split, upgrade, downgrade) are `posix_lock_inode`'s. A `flock` conversion drops the
old lock before waiting, as Linux does.

**5.3 Verbs.** A new block, `0x09xx`, with its own schema number. No RPC is held open across a wait.

| Verb | Direction | Purpose |
|---|---|---|
| `lock_set` | client → authority | lock or unlock a range; answers `granted`, `conflict`, `queued{ticket}`, `deferred` or `slot_moved` |
| `lock_granted` | authority → client | a queued ticket was granted; resent until acknowledged or the member is dead |
| `lock_cancel` | client → authority | answers `cancelled` or `already_granted` (§4.7) |
| `lock_test` | client → authority | `F_GETLK`; a remote holder is reported with pid 0 |
| `lock_drop` | client → authority | FLUSH, RELEASE or FORGET: drop everything of an owner on an inode |
| `lock_reassert` | authority → client | rebuild (§7): return every lock held in slot `s` |
| `lock_verify` | authority → holder's client | is the file this lock was taken through still open? (§4.8) |
| `lock_probe` | authority → authority | deadlock detection (§8) |

Every request carries a sequence number per `(member epoch, inode, owner)`. The client sends one at a time per
stream and the authority ignores old numbers, so a delayed duplicate of a lock cannot land after its
unlock. An unlock is answered to the application only after the authority acknowledges it.

**5.4 Ordering.** Every lock operation enters the slot's commit door, as a commit does, so a release drains
it before the slot moves. The table's lock is a leaf in charter §2's order. A parked waiter holds nothing.

**5.5 No mode** (owner ruling, 2026-12-30). One mount keeping its locks to itself would silently break exclusion for
all, so there is nothing to configure. A new incompat bit makes a binary without cluster locks refuse the set; it is stamped by `format`,
and on an existing set by the first writer mount of the new release. Old and new binaries therefore cannot serve one set together.

## 6. Data visibility at lock handoff

A lock is useless if the next holder reads old data. **The law: a mount lands an inode's write custody
before it gives up any write lock on it**, whether by unlock, downgrade, FLUSH or RELEASE.

* "Lands" means visible, not durable: the drain a foreign grant already runs (`landForGrant`), with no
  device barrier. Its commit recalls other nodes' tokens, and their kernel pages, before it completes.
* It applies on the slot's holder too. Acknowledged writes may stay parked for up to `T_wb` ≈ 1.1 s, and
  `docs/evidence/cross-node-shared-writes.md` records a holder-side visibility lag that was fixed for one write path only.
* With nothing parked it is one lookup. A lock/write/unlock loop pays one publish per cycle.
* Acquiring needs no invalidation: the releasing side's recalls have already completed.
* If the landing fails, the unlock still happens, because the process may be exiting. The error is
  reported through the existing write-error path.
* Writes through the interposer: the shim already flushes and unbinds on `F_SETLK` (`src/shim/e2e.zig:411`).
  PR-5 must verify the same for `flock`, OFD locks and the direct arm's leases.

## 7. Handover, failover and partition

**One mechanism: rebuild.** The table is never copied between authorities. Every new lessee of a slot
whose `locks_present` bit is set rebuilds it:

1. Snapshot the live members from the census.
2. Send each a `lock_reassert{slot, g}`. The client answers with its locks and from then on
   ignores any authority with a lower lease generation `g`. It re-sends its waits.
3. Until every member has answered, or is dead **and recovered**, grant nothing. Unlocks are accepted.
   Other requests wait; a try-lock is never answered with a false "would block".
4. Open for service.

Slots that never had a lock skip all of this.

**The bit.** The first lock under a lease sets `locks_present` in the slot's appender-page entry and waits
for the barrier before the grant is answered. That is one page write per slot per lease (page writes measured
at 0.15–0.18 ms in the handover path). A release copies it into tree 0's `slot_state`. It clears only
when a slot is released with an empty table.

**Fencing by event:**

| Event | Rule |
|---|---|
| Slot handover | The door drains lock operations, the old holder stops, the new one rebuilds. A slot with locks is not released merely for being idle |
| Authority dies | The new lessee exists only after death recovery, then rebuilds. Clients keep their locks; new requests stall for the failover (`T_owner` = 45 s plus recovery) |
| Authority is parked (`T_self` passed) | It **grants nothing**, to local processes either, because a successor may be taking over. It accepts unlocks |
| Client writer dies | Its locks drop only after it is fenced on the devices **and** `recovered` on every volume, so the next holder sees its synced data and it can no longer write |
| Client `-o ro` member dies | Its locks drop at eviction; it cannot write |
| Clean unmount | Nothing should be held; leftovers are dropped and counted |

**Locks lost to a partition.** A member evicted while alive can re-join in place (decision 0003 §BS) with its
applications still running, but its locks were given away. Those applications must not continue as if they
held them. On re-join, every inode where the old incarnation held a lock is marked lost: the kernel's pages
for it are invalidated, and read, write and lock calls through any `fh` opened before the loss answer
EIO until it is closed. New opens work. Linux NFS takes the same line by default for lost locks.

## 8. Deadlock detection

`F_SETLKW` must keep returning EDEADLK on one node, as LTP `fcntl17` tests.

* **Within a mount:** the client sees all its owners' held locks and waits, so it checks for a cycle before queueing.
* **Across mounts:** the authority of a blocked request sends `lock_probe` along the wait chain, via each
  blocker's mount, which knows what that owner waits for. A probe that returns to its origin fails that waiter with
  EDEADLK. Depth is capped at 10, matching Linux's own limit; a longer cycle is not detected.
* OFD and `flock` locks are exempt, as in Linux.

Until PR-6 lands, a deadlock spanning nodes hangs until a signal arrives. That must be in the release notes.

## 9. Performance expectations

| Operation | Expected cost |
|---|---|
| Lock or unlock, slot leased here | one FUSE round trip, no RPC |
| Lock or unlock, foreign slot | plus one RPC (≈ 0.3 ms per ship in `slots/handover.zig`'s notes) |
| Unlock after writing | plus the publish (§6) |
| Close | one FLUSH round trip |

A mount repeatedly locking a file in a foreign slot pays an RPC each time. If a workload needs it, the authority could
**delegate** a file's whole lock space to one mount and recall it on conflict. It is left out because it
adds a second recall protocol. Lock operations also do not feed the handover dominance window in v1.

## 10. Verification

**Models** (`src/model/explorer.zig`), each with weakenings that must fail:

| Model | Property | Weakenings |
|---|---|---|
| `lock_authority_model` | no conflicting grants across handover, park and rebuild | grant while parked; open before all answered; skip the `g` check; set the bit after the grant |
| `lock_wait_model` | grant, cancel, recycle and duplicate delivery lose no lock and strand none | undo a merged grant; no sequence number; grant during the recycle gap |
| `lock_interrupt_model` | an interrupt racing registration is never lost | no re-check after registration |
| `lock_release_model` | the next holder sees the last holder's writes | release before landing; drop a dead member's locks before recovery |
| `lock_close_model` (PR-2) | no caller after a close is refused for the closed file, and one release happens | answer without verifying; take a missing mark for an open file; enter the `fh` after the lock; release before landing |

**Red-first smoke rows**, two or three daemons:

* Exclusion for all three lock kinds, blocking and non-blocking. This row fails today.
* A counter file incremented under a lock from three nodes ends exact.
* Release by close, `kill -9`, last `dup` close, and an OFD close. A try-lock on another node straight after `close(2)` returns never fails (a loop, with RELEASE held back by a test seam).
* Waiters above the data depth on one CPU, with the unlock issued from that CPU.
* A wait held past 135 s: the mount survives, the application sees one uninterrupted call, and its queue place is kept.
* A frozen (`SIGSTOP`) unsupervised daemon: local callers are released by the kernel, and other nodes get its locks.
* Kill the authority, kill a holder, move the slot under held locks, and partition then re-join (EIO on old handles).

**Suites.** LTP `fcntl*`/`flock*`, and fstests' lock tests, against one mount and a joined one. fstests generic/504 greps
`/proc/locks` and will fail; it needs an adjudicated exception. PR-5 also
runs the cross-host rig.

**Observability.** A `meta.sym.locks` stats family: held, waiting, grants, conflicts, queue-cap refusals,
wait and rebuild histograms, lost locks. Must-stay-0: `cluster_lock_stranded`, `cluster_lock_rebuild_conflicts`,
`cluster_lock_grants_while_parked`.

## 11. Delivery

| PR | Content | Tier |
|---|---|---|
| 0 | ~~Spikes: the recycle (§4.5), the close mark (§4.8), FLUSH and OPEN cost (§4.2), entries beyond pool buffers (§4.5)~~ done | light |
| 1 | ~~Portable lock table and range algebra; the four models~~ landed, `docs/evidence/cluster-locks-table.md` | light |
| 2 | ~~FUSE side: codecs to handlers, `fh` tracking, wait entries, interrupts, the BPF programs, `lock_close_model`. One mount as its own authority~~ done behind `SQUEEZEFS_TEST_CLUSTER_LOCKS`, `docs/evidence/cluster-locks-single-mount.md` | full |
| 3 | `0x09xx` verbs, remote grants, `lock_verify`, the visibility law | full |
| 4 | `locks_present`, rebuild, park, death, lost locks; the incompat bit | full |
| 5 | Switched on for every mount; the per-mount path, its warning and `status` line deleted; suites and cross-host rows; charter amended | full |
| 6 | Cross-node EDEADLK | full |

Until PR-5 the lock flags are advertised only under a `SQUEEZEFS_TEST_*` seam: exclusion that fails during failover is worse than
none. Until then every mount keeps today's per-mount locks and the warning that says so.

**Upstream kernel patches.** None is carried (charter §1.2); each would remove a workaround:

1. Re-check `FR_INTERRUPTED` in `fuse_uring_prepare_send` (K4). A small bug fix.
2. Exempt `FUSE_SETLKW` from the request timeout (K2). Removes the need to recycle, and so that BPF program (not §4.8's).
3. Send the lock owner on RELEASE for OFD locks (K1). Our `fh` tracking makes this optional.

**Alternatives rejected**

* *Raise the request timeout and rely on `--supervise`* (revision 1). Ruled out by the owner: no supervisor.
* *Raise the timeout without one.* A frozen daemon would hang local processes, and the host's `sync`, for up to 18 h.
* *Wake the waiter with a real signal.* An ignored signal does not wake it; a handled one is visible to the application.
* *Freeze and thaw its cgroup.* It restarts the call, but stops every process in the container.
* *Advertise the flags and change nothing else.* Leaks locks on close (K1) and aborts the mount (K2).
* *A lock server on volume 0's manager.* Simpler recovery, but breaks "zero per-op work" (§5.5) and adds an RPC to
  every lock. The slot holder already has routing, fencing and failover.
* *Durable lock records.* A journal write per lock, for state that dies with its client anyway.
* *Copy the table at handover.* A second path beside rebuild, which failover needs regardless.
* *Lock through the interposer only.* Misses every process not running under it.
* *`flock` only.* Avoids FLUSH, but keeps K2–K4 and leaves out databases and MPI-IO. Possible as a first release.

## 12. Rulings

| # | Question | Status |
|---|---|---|
| Q1 | How do blocking waits outlive the 135 s timeout? | **Ruled 2026-12-30: no dependence on a supervisor.** §4.5's recycle is the proposal; the spike passed |
| Q2 | Stay `local` by default? | **Ruled 2026-12-30: no, and remove `local`** (§5.5). Every mount that serves locks pays §4.2's cost, used or not |
| Q3 | Locks lost to a partition: EIO on the affected handles, or fail the whole mount? | **Ruled 2026-12-30: only the handles** (§7) |
| Q4 | Until locks are cluster-wide, should a multi-node set warn that they are per mount? | **Ruled 2026-12-30: yes.** Landed (`50cf3b02`); PR-5 deletes it |
| Q5 | Accept that `flock`/OFD release at close is asynchronous (K5)? | **Ruled 2026-12-30: no.** §4.8; the spike passed |
| Q6 | What does a mount do where the BPF programs cannot load (an unprivileged `fusermount3` mount, a locked-down kernel)? | **Ruled 2026-12-30: it mounts, and every lock call fails with ENOLCK**, with one log line and a `status` line naming what is missing. Never per-mount locks: that would be `local` again, silently |

## 13. Main risks

* **Every mount that serves locks pays for them**, used or not: a FLUSH per close (§4.2).
* **The recycle joins three kernel mechanisms not designed together.** The spike passed, but nothing upstream promises the
  combination. It needs a venue test that fails loudly on a kernel that breaks it, and the upstream exemption (§11) to retire it.
* **The FUSE posture change is the largest regression risk**, more than the protocol. §AF and §AJ removed OPEN and
  FLUSH for measured gains; §4.2 prices putting them back.
* **Failover stalls locks** for 45 s or more. That follows from the membership lease, not this design, but
  lock users will notice it first.
* **Rebuild fan-out** is one RPC per live member per slot. With many locked slots on a dead node and
  thousands of members it needs batching by member; PR-4 should batch from the start.
* **Lock-heavy small writes** pay a publish per unlock (§6). Correct, but possibly slow; measure in PR-3.
