# PR-7 item 3: the cross-host Y rig — F1–F5, F7a and F13 across two guests

2026-12-04, strixhalo (7.4.0-rc5 with the ring-abort fix as a swapped
module, `nvme_core.multipath=N`) and two Incus guests `sqz-y1`, `sqz-y2`
from the image `sqz-y-guest` (Arch, the same 7.4.0-rc5 package, mainline's
default `multipath=Y`, this repo shared at the same path, a `/build` each).

## What the rows could not be on one kernel

Under `multipath=Y` the kernel merges every path to a subsystem into one
head whatever host identity opened it, so a row that stands two identities
up on one kernel is not what it says it is; since PR-7 steps 1–2 those rows
skip by name on a Y kernel (`secondIdentityUnderY`). The production posture
is Y, and the rows that judge per-host fencing — F1 (succession
re-registration), F2 (two successors), F3 (a superseded manager), F4
(member death, no fencer), F5 (a lapse inside the succession window), F7a
(a joiner's node read during a preempt-all drain), F13 (a registry-blind
superseded manager) — had never run with their identities on different
kernels.

## The topology (decision 0004 §8.4 item 3)

The rig and the nvmet target stay on the laptop: identity A is the rig's
own, as in every gate. Identities B and C are the guests, one NVMe host
identity each. The rig's shares listen on `incusbr0`'s address
(10.41.166.1) instead of 127.0.0.1, every identity connects there over tcp
(a loop-written row runs on tcp: `hostTransport`), and the staged
`squeezefs` binary is copied under the repo's `.zig-cache` (the repo is a
virtiofs share; its zram `.zig-cache/tmp` is a submount the share does not
cross, which the first run found as `exit 127`).

## The host layer (`src/ops/nvmet/fidelity.zig`, no product code)

Every per-identity action of the rig was already a `squeezefs` process
(`nvmeof connect`, `mount`, `umount`, `nvmeof disconnect`) or a shell in
the mountpoint, so `Host` (`.local` or `.guest`) is a routing tag on
`Connected` and `Daemon`, resolved from the identity
(`hostOf`/`hostOfHostnqn` — the explicit-env spawns carry it as
`SQUEEZEFS_HOSTNQN`). A guest's process runs through `incus exec <guest>
--env K=V… --`: the daemon's output streams into the local log (the log
readers are unchanged), a shell prelude prints the daemon's pid (`rig:
remote pid`) for `signal` (`STOP`/`CONT`/`KILL`), the run root
(`/build/fideli-<pid>`: state, host registries, mountpoints) is made on each
guest under ITS `/build` — a real host's own `/run` semantics —, `.stats`
is a `cat` there, `onMount`/`shOn` run `sh` there, seam FIFOs are made and
released on the daemon's host (`mkfifoFor`/`releaseFifoFor`), helper
processes spawn there (`spawnOn`: F7a's reader), existence checks ask there
(`existsOn`), and the controller census spans the hosts
(`controllersOfEverywhere`). F7a's write flood, an io_uring writer in the
rig process, becomes on a guest a python writer there (32 threads of 4 KiB
O_DIRECT `pwrite`s) whose markers land in the shared directory so the rig
reads them at once (the drain window is ~60 ms). `bindDataForFsck` on tcp
binds nothing: an identity's association to a target is one, the set's
own (reused by the daemon) is still the stored device after the daemon's
death. The guest's disconnect verb answering "no connected controller
found" counts as 0, as the local sysfs walk does.

One knob, off by default: `SQUEEZEFS_TEST_FIDELITY_HOSTS="guests=<B>,<C>
ip=<addr> share=<dir>"`. `scripts/dev/y-rig cross [ROW…]` runs the rows
with it from the laptop through the venue.

## The numbers

Cross-host, one run each after the layer settled (`~/tmp/suites/k74/cross/`):

| row | result | what it showed |
|---|---|---|
| F1 | green 68 s | one preempt-all, 2 victims, rtype 5; J's bytes back through S; J's key back; early settle; debt 1, reconcile 0; fsck clean |
| F2 | green 445 s | two successors across two guests; the arbitrated gate held on P1's host |
| F3 | green 56 s | |
| F4 | green 10 s | regctl 1, M's key; the census 2 across the hosts |
| F5 | green 73 s | |
| F7a | green 577 s | drain refusal with 14 writes in flight on the target; the reader's 23 reads all served; preempt-all 70 ms |
| F13 | green 76 s | |

The same seven rows with the knob off (the per-commit gate's shape): all
green (F1 68 s, F2 111 s, F3 58 s, F4 10 s, F5 69 s, F7a 257 s, F13 79 s).
Both guests and the laptop clean of controllers, mounts, roots and
subsystems after every run.

## What the first runs found on the way

Each failure was the rig's, not the product's: the zram submount invisible
to the guests; a loop row's port 0 on tcp (the share's port is the rig's
to supply); the explicit-env spawns not routed; `bindDataForFsck`'s second
association refused on tcp; a seam FIFO made on the wrong host (P1 became
manager at once); a local census of a controller that lives on a guest;
the flood writing a device name that is another host's. No product defect
surfaced: the fencing rows hold with their identities on different kernels.
