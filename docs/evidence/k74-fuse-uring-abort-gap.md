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

## Reproducer outside the harness (`~/tmp/k74/frozen/kill-frees.sh`)

format → `mount` with `SQUEEZEFS_TEST_FUSE_REQUEST_TIMEOUT_S=15` → `kill -STOP`
→ `sync &` → `/proc/<sync>/stack` shows `fuse_sync_fs` after 53 ms → at +38 s
still held, 54 ` ent-req-queue` lines in dmesg → `kill -KILL` → sync returns
in 45 ms. Any FUSE-over-io_uring server reproduces it with
`FUSE_REQUEST_TIMEOUT` negotiated (libfuse ≥ 3.17 `--io-uring`): stop it
while idle, then `stat` anything on the mount from another process.

## What it means for the product

- Supervised mounts (`--daemon --supervise`, the write cache's posture): the
  supervisor's ladder (`stat(<mp>/.config)` every 5 s; 30 s unanswered → dump
  → SIGABRT → 2 s → SIGKILL) kills a frozen daemon, and the kill frees every
  request it held (4. above). The hang is bounded at ~32 s + ε, below the
  lattice's 135 s abort either way.
- Foreground mounts have no such belt: a frozen one holds its callers, and
  every host-wide `sync`, until it resumes or is killed. That is the kernel's
  defect to fix (decision 0003 §DB: no kernel patches here); the report is
  below. The row's posture on a kernel with the gap is an owner call (the
  handoff names the options).

## Upstream report (draft; linux-fsdevel, fuse-devel, Bernd Schubert, Joanne Koong, Miklos Szeredi)

Subject: fuse: io-uring: request timeout abort cannot end a request bound to
a ring entry whose task work is pending (stopped server)

On v7.4-rc5 (CONFIG_FUSE_IO_URING=y, enable_uring=Y) a FUSE-over-io_uring
server that negotiated FUSE_REQUEST_TIMEOUT and is then SIGSTOPped while idle
holds every new request past the timeout. fuse_uring_queue_fuse_req binds the
request to an available entry (ent_w_req_queue, FRRS_FUSE_REQ) and dispatches
via io_uring_cmd_complete_in_task; the stopped task runs no task work.
fuse_check_timeout sees it (ent_list_request_expired on ent_w_req_queue) and
aborts, but fuse_uring_abort_end_requests ends only fuse_req_queue and
fuse_uring_teardown_entries handles only ent_in_userspace / ent_avail_queue,
so the request is never ended; fuse_uring_async_stop_queues logs
" ent-req-queue … state=3" every 50 ms until SIGCONT. With FUSE_HAS_SYNCFS
(989db66818a4) the caller is sync(2), so one stopped server pins every
host-wide sync in D state. Killing the server frees it (the tw.cancel branch
ends the request). Reproducer: libfuse example with --io-uring and a request
timeout; kill -STOP it while idle; `sync` or `stat` from another shell; wait
past the timeout + fuse_timeout_timer_freq. Expected: the caller returns
ENOTCONN after the abort, as on the classic transport. A fix would end (or
detach and end) the fuse_req of ent_w_req_queue entries in
fuse_uring_abort_end_requests and let the later task work see ent->fuse_req
== NULL / queue->stopped and release the entry with -ENOTCONN.
