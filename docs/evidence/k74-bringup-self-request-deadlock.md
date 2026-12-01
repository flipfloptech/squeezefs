# The bring-up's self-requests deadlock the main lane (7.4's FUSE_SYNCFS reach)

2026-11-30/12-01, strixhalo, 7.4.0-rc5 with the ring-abort fix as a swapped
module (`k74-fuse-uring-abort-gap.md`), dev `57c7c108`.

## The red

`THE JOBS MATRIX` (`src/cli/smoke.zig`), at the remount after `kill -9`
mid-drain: the new daemon printed "mounted at" and in the same millisecond
its supervisor's first `stat` failed ENOTCONN and the daemon logged "the
kernel ended the FUSE connection under the live mount" (`DIAG`: the
sideband's `/dev/fuse` read answered ENODEV). Twice in the train's first 7.4
runs; alone, 13 hangs in ~110 runs (`~/tmp/k74/jobs/loop*.log`); with
`SQUEEZEFS_TEST_FUSE_SYNCFS_UNOFFERED=1` (the daemon declines FUSE_SYNCFS,
the 7.3 posture) 20/20 clean. Never seen on 7.3.

## What the captures showed

- ftrace (`fuse_chan_abort` with stacks): the connection was ended by a
  kworker running the request-timeout check (`fuse_check_timeout`'s tail
  call to `fuse_chan_abort`), 138 s after the mount — the 135 s lattice
  timeout plus check-period slack. No fusectl abort, no umount, no release.
- The daemon's main thread sat the whole time in `fuse_sync_fs →
  request_wait_answer`: the bring-up's FUSE_SYNCFS probe (`probeSyncfs`,
  `mount.zig` step 6, a `syncfs(2)` on its own mountpoint). ftrace placed
  the request's enqueue (`fuse_uring_queue_fuse_req`) and the worker's
  `fuse_uring_send_in_task` 11 µs apart, at the instant the transport
  armed; the handler then ran for 10 s inside `DataPlane.syncfs` before
  committing at the metadata conveyor and parking there (the watchdog:
  `syncfs (ino 1) … parked past station [meta_backend_start]`).
- The meta census: `leader=false pass=idle, queued=0 parked=2, windows=2;
  oldest open <pos>: a window of 1 (claimed 0, pending 1, self)`. `.stats`
  read through FUSE from another CPU during the hang: 4 txs drained, 3
  windows handed to their members, 3 turns, 3 applies, 2 acks.
- Conveyor `DIAG` lines (temporary, `~/tmp/k74/diag.patch`): a committer
  parked **on the main thread** (`squeezefs (<pid>)`) while `mountMain`
  waited in the arm barrier; the pass on `sqz-jrnl0` handed it window 1 and
  sent its turn; it never took it. Ten seconds later the probe's syncfs
  handler committed window 2 on `sqz-meta0`, took its turn, applied,
  submitted and awaited the landing forever.

## The mechanism

`Node.start` (`ops/jobs/coordinator.zig`) spawns the job fabric's 8
`workerMain` fibers and its sweeper with `io.concurrent` from `mountMain`'s
context; `SqzIo.pickLane` places a `concurrent` spawn from a non-fuse lane
on the caller's own lane — the **main lane** (`main_capacity_default` 16).
A worker fiber picked up the adopted drain as the data plane armed,
committed its first record and parked for its conveyor turn. `mountMain`
resumed, reached the probe and blocked the main lane's OS thread in a raw
`syncfs(2)`. The turn arrived; nothing runs a parked fiber of a lane whose
thread is in the kernel. The ring lands in order, so the probe's own
FUSE_SYNCFS commit queued behind window 1 and the syscall never returned:
a deadlock between a fiber and its lane's thread, broken only by the
kernel's request timeout. The race is the order of the two commits (~1 in
10). On 7.3 the probe's `syncfs(2)` returned at once (no FUSE_SYNCFS to a
plain server) and `mountMain` was back in an `Io` wait within a
millisecond, scheduling the worker. The same shape applies to every raw
syscall `mountMain` makes into its own mount: `latchNoOpen`'s open of
`.stats` and `mountDevice`'s `O_PATH` open.

## The fix (`src/cli/mount.zig`)

The three self-requests run on the blocking pool (`sqz.runBlocking`,
`SelfRequest.{openSyncfsClose, openClose, deviceOf}`): the main task's fiber
parks while our own workers answer, and the main lane keeps scheduling its
other fibers. A refused pool skips the step loudly (the probe publishes
"not shown", the latch is left to the first application open) instead of
risking the thread. 40 runs of the row with the fix: 40 green
(`~/tmp/k74/jobs/loop8.log`); the probe still answers within ~90 ms of INIT
(`FUSE_SYNCFS reaches this daemon`).

## The placement (owner ruling 2026-12-01: "jobs lane")

The job fabric's fibers on the main lane were the deeper exposure: any
blocking call from `mountMain` (`holders.censusAt`'s `/proc` walk at a stop
request, `umount2`, a stats dump) froze them for its duration, and the
census of a hang showed the main lane at 12 live fibers, ten of them the
fabric's (8 workers, the sweeper, the fleet task). Chosen over re-homing
onto the meta lanes: a lane class of its own, `jobs` (`sqz-jobs`, capacity
64, 8× stack floor — the fleet worker runs the fsck body's read runner),
built by the daemon (`jobs_lane = true`; a CLI verb has none and
`spawnJobs` refuses with `ConcurrencyUnavailable`). `Node.start` itself
runs on it (`sqz.spawnJobs(Node.start, …)`, awaited from `mountMain`), so
its spawns through the portable `Io` — the `TaskSet` of workers, the
sweeper, the fleet task — stay there by `pickLane`'s same-lane rule and the
node needs no change. The unit test runs a `start`-shaped task on the lane
and proves 10 of 10 spawns land on `sqz-jobs` and none on `main`. Live: one
`sqz-jobs` thread; `exec_fibers_live` `jobs: 9, main: 3` (from 12). The
jobs-matrix row 5/5. Owner ruling the same day ("accounting jobs
separately is important"): `sqz-jobs` joins charter §9's naming contract
as a CPU accounting class of its own (decision 0003 §DO.44); live,
`daemon_cpu_ns_by_class` books it (`sqz-jobs: 436172` ns after a 64 MiB
write), where `sqz-lease` stays under `other`.
