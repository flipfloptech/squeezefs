# Linux 7.4-rc5: the FUSE request-timeout abort cannot free a request a stopped ring server holds

2026-11-30, strixhalo, stock `7.4.0-rc5-1-mainline-sqz-rc` (unpatched, the venue
config fragment), `fuse.enable_uring=Y`, dev `479a4bde`.

## The red

`[venue-exclusive] A FROZEN DAEMON NEVER HANGS THE HOST'S sync (0003 §Z)`
(`src/cli/smoke.zig`): a foreground mount under the 15 s request-timeout seam,
the daemon SIGSTOPped, a host-wide `sync` from another process. The contract:
the kernel aborts the frozen mount's FUSE_SYNCFS within the timeout + one
check period and the sync returns. On 7.4 the sync stayed held 45 s (the row's
whole allowance) in three train runs and twice alone, and was freed only by
SIGCONT (`error.HostSyncHeld`; `~/tmp/k74/frozen/run{1,2,3}.log`). The row
never ran on 7.3: a plain server got no FUSE_SYNCFS there. 7.4 commit
`989db66818a4` ("fuse: allow FUSE_SYNCFS for privileged userspace servers")
forwards `sync(2)` to a CAP_SYS_ADMIN server that opts in with
`FUSE_HAS_SYNCFS`, as ours does.

## What the capture showed (`~/tmp/k74/frozen/cap2.log`, 47 samples over the hold)

- `sync`: `ksys_sync → __iterate_supers → fuse_sync_fs → fuse_chan_send →
  request_wait_answer`, every sample; the connection's fusectl `waiting` 1.
- Every daemon thread in state T at `exit_to_user_mode_loop → get_signal →
  do_signal_stop` (the ring threads `sqz-fuse-ur*` included).
- The kernel's own witness in dmesg, 20 lines/s from abort + 5 s until SIGCONT:
  ` ent-req-queue ring=… qid=10 ent=… state=3` — `fuse_uring_log_ent_state`,
  an entry on `ent_w_req_queue` in `FRRS_FUSE_REQ` (3), the abort's teardown
  spinning on it (`fuse_uring_async_stop_queues`, every `HZ/20`).

Timeline: sync waiting at +0 s; abort at +30 s (15 s timeout + one 15 s check
period); teardown log from +35 s (`FUSE_URING_TEARDOWN_TIMEOUT`); SIGCONT at
+45 s frees it.

## The mechanism (fs/fuse/dev_uring.c at v7.4-rc5; 6 lines differ from 7.3.1)

1. `fuse_uring_queue_fuse_req`: an idle server has every ring entry on
   `ent_avail_queue`, so a new request is bound to one at once
   (`fuse_uring_add_req_to_ring_ent` → `ent_w_req_queue`, `FRRS_FUSE_REQ`) and
   dispatched with `io_uring_cmd_complete_in_task` → **task work in the
   server's thread**.
2. A SIGSTOPped thread runs no task work (`set_notify_signal` wakes
   `TASK_INTERRUPTIBLE`, never `TASK_STOPPED`), so the entry stays in
   `ent_w_req_queue`.
3. `fuse_check_timeout` → `fuse_uring_request_expired` **does** see it
   (`ent_list_request_expired(&queue->ent_w_req_queue)`) and aborts the
   channel. But `fuse_uring_abort_end_requests` ends only `fuse_req_queue`,
   and `fuse_uring_teardown_entries` tears down only `ent_in_userspace` and
   `ent_avail_queue`. Nothing ends the request; the async teardown retries
   until the task work runs — at SIGCONT, or never.
4. Task death is covered: io_uring runs the pending task work with
   `tw.cancel`, and `fuse_uring_send_in_task`'s cancel branch ends the request
   (`fuse_uring_req_end`). Measured: SIGKILL of the frozen daemon freed the
   held sync in 45 ms (`~/tmp/k74/frozen/kill-frees.log`).

So on the ring transport the request timeout is ineffective for the common
freeze (a server stopped while idle): every new request binds an entry and
waits for the server's own thread. Classic `/dev/fuse` leaves the request on
`fiq->pending`, which the abort ends. `sync(2)` makes it host-wide. A control
on the classic transport is not possible with our daemon: it writes `Y` to
`enable_uring` itself and refuses a kernel without the ring's buffer pools.

## Reproducers

Ours (`~/tmp/k74/frozen/kill-frees.sh`): format → `mount` with
`SQUEEZEFS_TEST_FUSE_REQUEST_TIMEOUT_S=15` → `kill -STOP` → `sync &` →
`/proc/<sync>/stack` shows `fuse_sync_fs` after 53 ms → at +38 s still held,
54 ` ent-req-queue` lines in dmesg → `kill -KILL` → sync returns in 45 ms.

Generic (`~/tmp/k74/libfuse/repro2.sh`, in the patch mail): libfuse 3.18's
`example/passthrough_ll -f -o io_uring` (its io-uring runs in the
multi-threaded loop — `hello_ll`'s single-threaded loop never uses the
ring), the timeout from `fs.fuse.default_request_timeout=10`, `kill -STOP`
while idle, `stat` from another shell. Stock 7.4-rc5 (the `sqz-y1` VM,
`enable_uring=Y`): held 45 s until SIGCONT, 484 ` ent-req-queue` lines;
ftrace shows queue 5's `fuse_uring_send_in_task` only after SIGCONT.
Patched (this host): ECONNABORTED after 15.4 s, the server still stopped.

## What it means for the product

- Supervised mounts (`--daemon --supervise`, the write cache's posture): the
  supervisor's ladder (`stat(<mp>/.config)` every 5 s; 30 s unanswered → dump
  → SIGABRT → 2 s → SIGKILL) kills a frozen daemon, and the kill frees every
  request it held (4. above). The hang is bounded at ~32 s + ε, below the
  lattice's 135 s abort either way.
- Foreground mounts have no such belt: a frozen one holds its callers, and
  every host-wide `sync`, until it resumes or is killed. Owner rulings
  (2026-11-30): the row stays red until the kernel is fixed locally; we
  author the fix and send it upstream. The repo carries no patch (decision
  0003 §DB); this host runs the fix as one swapped module until a kernel with
  it ships.

## The fix (`/build/kernel/mainline-rc/fix`, branch `fuse-uring-abort-pending-send`, `0001-fuse-io-uring-end-the-request-of-a-pending-send-on-a.patch`)

On v7.4-rc5, `fs/fuse/dev_uring.c` + `dev_uring_i.h`, 80/15 lines,
`checkpatch --strict` clean, builds clean with `W=1`:

- a state `FRRS_FUSE_REQ_PENDING_SEND` for an entry whose send waits on the
  server's task work, set under the queue lock by the two dispatching paths
  (`fuse_uring_queue_fuse_req`, `fuse_uring_queue_bq_req`); the synchronous
  send (`fuse_uring_get_next_fuse_req`) keeps `FRRS_FUSE_REQ`;
- `fuse_uring_abort_end_requests` detaches and ends those entries' requests
  (`fuse_dev_end_requests`, as for `fuse_req_queue`); the entries stay for
  their task work;
- `fuse_uring_send_in_task` takes the queue lock first: on a live queue it
  claims the entry (`FRRS_FUSE_REQ`) and proceeds; on a stopped queue, or on
  cancel, it releases the entry as the cancel branch did, ending the request
  only if the abort has not;
- `ent_list_request_expired` tolerates a detached entry (a fusectl abort can
  race the timeout check).

`Fixes: c2c9af9a0b13` (the ring's fg dispatch, 6.14), `Cc: stable`. The
`Signed-off-by` address is a placeholder the owner replaces before
`git send-email` (To: Bernd Schubert, Joanne Koong, Miklos Szeredi; Cc:
fuse-devel@lists.linux.dev, linux-fsdevel@vger.kernel.org, io-uring@vger.kernel.org).

Installed on strixhalo as a module swap (`fuse.ko.zst` built in the
package's tree with `make M=fs/fuse`, stripped, signed with the build key;
stock kept as `fuse.ko.zst.stock`; `~/tmp/k74/fuse-patched/restore.sh`),
active since the reboot of 2026-11-30 17:01 EST (`srcversion
2EDFECACFAF96CEFF627B2E`, the module carries the out-of-tree taint).

**Proof**: `kill-frees2.sh` — the sync returned **15.07 s** after it began
waiting, the daemon still stopped (the abort at the 15 s timeout ended it);
SIGKILL afterwards released the entry in 1.5 ms; no kernel warning. The row
(`-Dfresh=true`): "the host-wide sync returned 15101 ms after it began
waiting on the frozen mount (bound 45 s)", 41/41. The train runs on the
patched module from `26878356` on.

## Upstream (2026-12-08)

Bernd Schubert reworked the patch for his "fuse fixes for 7.5" series (base `d14d00a5` on
torvalds master, change-id `20261208-fuse-fixes-for-7-5-79288c4b8f8c`; the series also carries a
selftest "test an abort while a request send is queued"), keeping the authorship and asking whether
the reworked form is fine. His two changes: pending-send entries live on their own list
(`ent_pending_send`) and the abort marks them `FRRS_TEARDOWN` inside the existing
`fuse_uring_abort_end_queue_requests` (one walk, no second function, no state `WARN_ON_ONCE`), and
the task work decides from the entry state alone — our `!queue->stopped` check is not needed
because `fuse_uring_abort()` runs `abort_end_requests` before `stop_queues`: a task work that
claims between `stopped = true` and the marking sends to the stopped server and the teardown of
`ent_in_userspace` ends that request (the 50 ms async teardown retry covers a send still in
`prepare_send`). The aborted entry's cmd completes with `-ECANCELED` (ours: `-ENOTCONN`).

**Tested** (his diff applied to v7.4-rc5 with offsets, `make M=fs/fuse W=1` clean, srcversion
`383DA65A0742BA1E104F369`, installed in the stock `sqz-y1` guest, `enable_uring=Y`, libfuse 3.18
`passthrough_ll -o io_uring`, request timeout 10 s; `~/tmp/k74/fuse-bernd/`, script `repro3.sh`):
`stat` on the stopped server returned `ECONNABORTED` after 15.27 s with the server still stopped;
a second `stat` on the aborted connection `ENOTCONN`; after `SIGCONT` the server exited by itself
0.10 s later (libfuse takes the `-ECANCELED` completion cleanly); no `WARNING`, no "entry
teardown" line, no `ent-req-queue` line in dmesg. The guest's stock module was restored afterwards;
strixhalo keeps running our build of the fix until a kernel.org release carries the series.
