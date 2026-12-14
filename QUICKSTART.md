# SqueezeFS quickstart

Everything below runs as root on Linux ≥ 7.4 with FUSE-over-io_uring buffer pools in the
kernel (`CONFIG_FUSE_IO_URING`). Build the binary once:

```sh
zig build -Dprofile=dist dist          # → zig-out/bin/squeezefs
zig-out/bin/squeezefs --version
```

The examples write `squeezefs`; put `zig-out/bin` on your `PATH` or spell the path out.

## 1. Try it in five minutes, on image files

Image files are fine for a first look. Any number you measure on them is the host filesystem's,
so use real devices (section 2) before you benchmark.

```sh
D=/var/tmp/sqz; mkdir -p $D/mnt
truncate -s 2G  $D/meta0 $D/meta1          # two metadata volumes
truncate -s 16G $D/data0 $D/data1          # two data volumes (sparse)

# Format the set: every metadata volume in ONE sqmeta:// URI; data volumes as one or more sqdata:// URIs.
squeezefs format sqmeta://$D/meta0,$D/meta1 sqdata://$D/data0 sqdata://$D/data1

# Mount it supervised, as a daemon, logging to a file.
squeezefs mount --daemon --log-file $D/daemon.log --supervise sqmeta://$D/meta0,$D/meta1 $D/mnt

# Use it like any filesystem (including instant copy-on-write clones).
mkdir -p $D/mnt/projects/alpha
cp /etc/hostname $D/mnt/projects/alpha/
dd if=/dev/urandom of=$D/mnt/projects/alpha/big bs=1M count=64
squeezefs clone $D/mnt /projects/alpha/big /projects/alpha/big.clone

# Look at it.
squeezefs status $D/mnt                    # unified health & usage of metadata and data volumes
squeezefs df $D/mnt                        # metadata heap first, then data volume capacity
squeezefs clients $D/mnt                   # unified client list (`clients detail <id>` for per-volume detail)
squeezefs config show $D/mnt

# Unmount and check.
squeezefs umount $D/mnt
squeezefs fsck --offline sqmeta://$D/meta0,$D/meta1      # "findings: 0 (clean)"
```

What the `format` line tells you: the format version, the member count, the node size, the journal
size (derived from the volume size), the block size (4 MiB) and `dir spread depth 3`.

`--supervise` matters. A supervised mount keeps a **write cache** in RAM (a kernel-held memory file
the supervisor hands to the next daemon after a crash) and a journal tail the supervisor replays, so
a `kill -9` of the daemon loses nothing that was acknowledged. A mount without a supervisor runs
without the write cache: small writes go straight to the data volumes. `sync` and `syncfs(2)` reach
the daemon on Linux ≥ 7.4 and make cached writes durable like `fsync` does (each mount probes it and
its log says so; `.stats` reports `fuse_syncfs_reaches`).

## 2. On real devices

Metadata and data volumes are block devices: local NVMe namespaces, partitions, or NVMe-oF
namespaces. `squeezefs storage list` shows what the host sees; `squeezefs storage validate <path>`
says whether a path is usable. `format` refuses a device that carries another filesystem unless you
pass `--force`.

```sh
squeezefs format sqmeta:///dev/nvme0n1,/dev/nvme1n1 sqdata:///dev/nvme2n1 sqdata:///dev/nvme3n1
squeezefs mount --daemon --log-file /var/log/squeezefs.log --supervise \
    sqmeta:///dev/nvme0n1,/dev/nvme1n1 /mnt/sqz
```

Sizing: a metadata volume of a few GiB holds millions of files; its journal is derived from its size
(`clamp(volume/64, 8 MiB, 32 MiB)`). Data volumes can be any size and any count; capacity is added
later with `squeezefs volume add-data`. Two metadata volumes double the metadata rate for a tree that
spreads over them (section 4); one is plenty for a small set.

Format-time choices, all optional:

| Flag | Meaning |
|---|---|
| `--meta-node-kib 64\|128\|256\|512\|1024` | metadata tree node size in KiB (default `256`) |
| `--meta-journal-mb N` | metadata journal ring size override in MiB (default derived `clamp(volume/64, 8 MiB, 32 MiB)`) |
| `--block-size BYTES` | the data block, default 4 MiB |
| `--dir-spread-depth N` | how many directory levels round-robin over the metadata volumes, default 3 (section 4) |
| `--compress none\|lz4\|zstd` | transparent compression of data blocks |
| `--encrypt aes-256-gcm\|chacha20-poly1305 --encrypt-key PATH\|-` | encryption at rest; the key is a file of ≥ 32 bytes, mode 0600 |

## 3. Mount options and the caches

```sh
squeezefs mount [-o opt,opt…] [--daemon --log-file PATH [--supervise]] [--encrypt-key PATH|-] sqmeta://… <mountpoint>
```

`-o` takes the usual words — `ro`, `noatime`, `nodiratime`, `relatime`, `strictatime` — plus
`interception` or `interception=direct`, which arms the client bypass (section 6). Without
`--daemon` the daemon runs in the foreground, which is handy for a first look at its log.

The daemon keeps two RAM caches, each sized as a percentage of system RAM and each defaulting to 25 %:

- `SQUEEZEFS_WRITE_CACHE_PCT` — the write cache (supervised mounts only). Small writes land here and
  are promoted to the data volumes at `fsync`, when the cache fills, or on the flush cadence — and
  at `syncfs`/`sync` where the kernel forwards them (Linux ≥ 7.4).
- `SQUEEZEFS_READ_CACHE_PCT` — the read cache of device grains, covering both striped data blocks
  and passthrough packed small files (served lock-free inline from `WarmLadder`), kept coherent by a
  per-file lease epoch.

Set either to `0` to turn it off. Both are environment variables of the `mount` command, like every
other `SQUEEZEFS_*` setting; a misspelt or out-of-range one refuses the mount by name.

On isolated read-write mounts (not `strictatime`), `opendir` also enables the kernel's directory page
cache (`FOPEN_CACHE_DIR`), eliminating daemon `READDIR` round trips on repeated walks of large trees
(`ls`, `find`, `git status`) while honouring `relatime` and `O_NOATIME`. Local directory mutations
invalidate cached pages immediately through the VFS, and when a peer joins the mount switches off
`FOPEN_CACHE_DIR` and invalidates all cached directories (including the root).

## 4. Spreading a tree over several metadata volumes

A file always lives on the metadata volume of its directory. A directory at depth 1–3 (counting from
the filesystem root) is placed round-robin over the healthy metadata volumes; a deeper directory
follows its parent. So `/projects`, `/projects/alpha` and `/projects/alpha/src` spread, and everything
below `/projects/alpha/src` stays with it. With two metadata volumes a tree of per-user or per-job
directories uses both; a single process extracting an archive stays on one.

The depth is a property of the set, so every mount follows the same rule:

```sh
squeezefs format --dir-spread-depth 10 sqmeta://… sqdata://…          # at format
squeezefs config set-dir-spread-depth 10 sqmeta://…                    # later, with the set unmounted
squeezefs config show sqmeta://…                                       # "dir spread depth 10"
```

A change applies to directories created from the next mount on; existing directories keep their
homes. `0` keeps every directory below the root's children on its parent's volume. If you run Lustre,
the depth is `lfs setdirstripe -D -i -1 --max-inherit-rr=N`.

## 5. Several nodes on one set

Every node that can see the same devices can mount the same set, and every read-write mount is an
equal writer. Over a network the devices are NVMe-oF namespaces:

```sh
# On the host that owns the devices: a kernel NVMe-oF target, one share per device.
squeezefs nvmeof target setup
squeezefs nvmeof share --transport tcp --ip 10.0.0.1 --port 4420 /dev/nvme0n1
#   → "shared <subnqn>" and the exact `squeezefs nvmeof connect …` line for the clients
squeezefs nvmeof list

# On every client: connect, then mount the set by the device paths that appear.
squeezefs nvmeof connect --ip 10.0.0.1 --port 4420 <subnqn>
squeezefs storage list
squeezefs mount --daemon --log-file /var/log/squeezefs.log --supervise sqmeta://… /mnt/sqz
```

The second and later mounts find the set's manager through the set itself and join it; `--join
host:port` is only needed when a manager moved its listener before that record landed. Concurrent
readers and writers can work on both independent and shared files across nodes under token coherence,
sub-block delta merging, and `kvmap` foreign writes. `squeezefs clients <mnt>` shows one unified
client list across metadata volumes (`squeezefs clients detail <mnt> <id>` for per-volume detail).
To encrypt cluster-wire traffic with mutual TLS (kernel TLS), issue a CA and node certificates with
`squeezefs key tls-init` / `squeezefs key tls-issue` and set `SQUEEZEFS_WIRE_CHANNEL=mutual_tls`.
Each host presents one NVMe host identity (`/etc/nvme/hostnqn`
and `hostid`, or `SQUEEZEFS_HOSTNQN`/`SQUEEZEFS_HOSTID`); the metadata volumes and the data volumes are
reserved with NVMe persistent reservations (Write Exclusive – All Registrants) and every member host
registers on them under a key derived from that identity, so a node that loses its lease loses its
access to all of them. `squeezefs nvmeof resv-report <dev>` shows the reservations. Under the kernel's
default native multipath (`nvme_core.multipath=Y`) one identity per host is the rule; a second
identity on a subsystem the host already serves is refused.

The manager's own client fences a dead member (Write Exclusive – All Registrants, a preempt-and-abort
of that member's key).

## 6. The bypass: skipping the kernel round trip

For applications on the same host as the daemon, the `LD_PRELOAD` interposer moves `read`, `write`
and friends over a shared-memory ring to the daemon; metadata operations keep going through the
kernel mount.

```sh
zig build shim                                  # → zig-out/lib/libsqueezefs_il.so
squeezefs mount -o interception --daemon --log-file … --supervise sqmeta://… /mnt/sqz
LD_PRELOAD=$PWD/zig-out/lib/libsqueezefs_il.so your-application /mnt/sqz/…
```

The shim finds the mount by itself and pairs only with a daemon of the same build. FIEMAP (`filefrag`,
`xfs_io fiemap`) is answered for preloaded programs. `-o
interception=direct` additionally lets a trusted client (one that may open the data devices) read
(including multi-block reads across 4 MiB boundaries) and write striped files on the devices
directly, under leases the daemon grants. The C SDK
(`zig build sdk`, `include/squeezefs_sdk.h`) offers the same path to programs you can link.

What each arm buys, measured on `dev` (`e798897e`, code head `ebf98140`, 2026-12-11 — the
development workstation, RAM-backed NVMe namespaces, `fio` `psync`, p50 latency on QD1, GiB/s =
1024 MiB/s; full snapshot in `docs/evidence/perf-dev-2026-12-11.md`):

| | kernel mount | `-o interception` (ring) | `-o interception=direct` |
|---|---|---|---|
| 4 KiB random read, queue depth 1 | 105 k IOPS, 7.9 µs | 659 k IOPS, 1.4 µs | 190 k IOPS, 4.8 µs |
| 4 KiB random read, depth 32 | 688 k IOPS (883 k `io_uring`; 1.32 M QD32×4) | 4.79 M IOPS | 2.46 M IOPS |
| 4 KiB random write, queue depth 1 | 95 k IOPS, 8.9 µs | 176 k IOPS, 4.9 µs | 179 k IOPS, 5.2 µs |
| 4 KiB random write, depth 32 | 665 k IOPS (759 k `io_uring`; 1.25 M QD32×4) | 1.25 M IOPS | 2.44 M IOPS |
| 64 KiB random write, depth 16 × 4 jobs | 28.6 GiB/s (43.0 GiB/s `io_uring`) | 37.6 GiB/s | 70.1 GiB/s |
| 1 MiB sequential read, depth 16 × 4 jobs | 84.7 GiB/s | 85.7 GiB/s | 91.3 GiB/s |
| 1 MiB sequential write, depth 16 × 4 jobs | 49.9 GiB/s | 50.6 GiB/s | 80.5 GiB/s |

The ring is the small-read fast path: a resident 4 KiB read runs lock-free in daemon RAM with no
kernel round trip and near-zero futex wakes. Writes and large I/O reach device speed only on the
direct arm. Operations larger than the
kernel-lane gate (`SQUEEZEFS_IL_KERNEL_LANE_MIN`, derived from memory bandwidth; ~60 KiB here) go
through the kernel mount even under the ring, where FUSE's zero-copy path wins over a ring copy, so
64 KiB and 1 MiB reads/writes under the ring match the plain mount's. Metadata operations (open,
stat, mkdir, rename) take the kernel path in every arm, so a metadata-heavy workload gains nothing
from the shim. An `open` under the preload costs no round trip: the shim binds a file to the daemon
at its first read or write (lazy binding, `docs/evidence/il-lazy-binding.md`), so a program that
opens, stats and closes without moving data runs within 1–4 % of the plain mount (`mdtest`
open+close 854 k ring / 831 k direct against 862 k/s plain; before, a bind at every `open` put it
at a quarter).

## 7. Looking after a set

Run `squeezefs --help` for the complete alphabetically sorted verb list. The day-to-day commands:

| | |
|---|---|
| `squeezefs status <mnt\|sqmeta://…>` | unified status of every metadata volume, data volume, and the set |
| `squeezefs df [--json] <mnt\|sqmeta://…>` | metadata heap first, then data volume capacity and allocation |
| `squeezefs clients [--json] <mnt\|sqmeta://…>` | unified client list: live, stale, dead; `clients detail <mnt> <id>` for per-volume details |
| `squeezefs clone <mnt\|sqmeta://…> /src /dest` | instant online or offline CoW clone across all layouts (inline, packed, striped, `kvmap`); `cp` / `copy_file_range(2)` also CoW-clones live on a mount |
| `squeezefs config show <mnt\|sqmeta://…>` | set geometry, `dir spread depth`, transform, and fabric endpoints |
| `cat <mnt>/.stats` | every counter, gauge and histogram of the daemon, as JSON |
| `squeezefs fsck --online <mnt>` | a consistency check while mounted; `--offline` on the URIs when not; `--scrub` reads every block; `--repair --apply` fixes what it can |
| `squeezefs scrub …` | data checksums only |
| `squeezefs defrag --data\|--pack\|--meta <mnt>` | background compaction (`--report-only` first); `defrag --rekey --encrypt-key … <mnt>` rekeys live |
| `squeezefs key show\|check\|install\|tls-init\|tls-issue …` | encryption key inspection/install and mTLS CA/node certificate provisioning |
| `squeezefs quota {status,enable,disable,set,delete,get,list,report,config,recount} <mnt\|sqmeta://…>` | user, group, and project quotas (strict zero-overage, pre-compression allocated bytes, explicit per-ID hard/soft limits, true deletion) |
| `squeezefs project {set,clear,check,get} [-r] [-p ID] <path>` | assign, verify, or clear Lustre/XFS-style project IDs and `PROJINHERIT` directory trees |
| `squeezefs job list <mnt>` | long-running jobs (rebalance, drains, quota recount); `status`, `pause`, `resume`, `cancel`, `throttle` |
| `squeezefs volume add-data <mnt> <device>` | more capacity; `remove-data` drains a volume first, `undrain` cancels |
| `squeezefs volume add-meta --take-slots K sqmeta://… <device>` | add/remove metadata volumes (`remove-meta`, `migrate-meta-slot`, `repair-set`) |
| `squeezefs tune [--apply]` | check or apply host sysctl / device tuning; `squeezefs bench <mnt>` runs built-in microbenchmarks |
| `squeezefs umount [--lazy\|-l] [--force] <mnt>` | unmount; `--lazy` detaches a busy mount and lets the daemon finish |

The daemon's log (`--log-file`) is the first place to look when something refuses. Refusals name their
cause: an unknown format bit, a knob out of range, a device another filesystem owns, a kernel feature
the probe did not find. Interactive query/admin commands (`quota`, `project`, `df`, `status`,
`clients`, `job list`, etc.) keep internal reader-open `info` logs quiet on stderr by default; set
`SQUEEZEFS_LOG_LEVEL=info` (or `debug`) when you want them printed.

## 8. User, group, and project quotas

SqueezeFS enforces user, group, and Lustre/XFS-style project quotas cluster-wide across every mounted
node with **strict zero hard overage** and **immediate delete-credit reuse** (a local corpse-drain
valve plus on-demand TCP grant recall across nodes — no Lustre-style lazy delete delay).

Key rules:

- **What is charged:** **allocated store bytes pre-compression** (`st_blocks = alloc_bytes / 512`), so
  a user's quota never fluctuates with compression ratios. Inline, staged, and packed small files
  charge on a uniform 4 KiB grain (`ceil(size, 4 KiB)`, 0 for empty files); striped files charge full
  4 MiB blocks. Copy-on-write clones charge both files (no surprise `EDQUOT` on future CoW writes),
  hard links do not double-count, and internal directory stripes are excluded from inode counts.
- **Hard vs soft limits:** Hard limits enforce strictly (`EDQUOT`). Soft limits are advisory warning,
  reporting, and filter thresholds with **no grace period** — crossing a soft limit logs once per
  episode to the daemon log and increments `quota_soft_crossings` in `.stats`, resetting when usage
  drops below the soft threshold.
- **Explicit per-ID rules & true deletion:** There are no default quota templates. Every rule is set
  explicitly per user, group, or project ID; `quota delete` (or setting all four limits to `0`)
  physically removes the rule from metadata (never leaving `0/0/0/0` ghosts), and usage rows that drop
  to `(0, 0)` with no limit are pruned automatically.
- **Root (`uid == 0`):** Accounted in usage totals so reports stay exact, but never blocked by
  enforcement.
- **Projects & `df`:** Assigning a directory with `project set -r -p <id>` sets both `projid` and
  `FS_PROJINHERIT_FL` so new files and subdirectories inherit the project automatically (compatible
  with `chattr +P -p <id>`, `lsattr -p`, and `xfs_io -c chproj`). Cross-project `rename` and `link`
  return `EXDEV` (matching ext4/XFS/Lustre). Project-scoped `df`/`statfs` is **on by default**, so
  `df` inside a hard-limited project directory shows that project's quota capacity and remaining space.

```sh
# Enable enforcement (online on any mountpoint, or offline on sqmeta://…).
# Pick specific axes (--user, --group, --project) or --all.
# Transitioning from disabled automatically recounts existing files; --wait blocks until done,
# --no-recount skips the automatic scan.
squeezefs quota enable --all --wait /mnt/sqz
squeezefs quota status /mnt/sqz

# Assign a directory tree to project 42 (sets projid + PROJINHERIT recursively) and verify it.
mkdir -p /mnt/sqz/teams/ml
squeezefs project set -r -p 42 /mnt/sqz/teams/ml
squeezefs project get /mnt/sqz/teams/ml
squeezefs project check -r -p 42 /mnt/sqz/teams/ml

# Set explicit hard + soft limits (online via any mounted node, or offline on sqmeta://…).
# Omitted axes on an existing rule are preserved; changes take effect live across all nodes.
squeezefs quota set -p 42 --bytes-soft=80G --bytes-hard=100G --inodes-hard=100000 /mnt/sqz
squeezefs quota set -u alice --bytes-soft=10G --bytes-hard=12G /mnt/sqz
squeezefs quota set -g research --inodes-soft=50000 --inodes-hard=60000 /mnt/sqz

# `df /mnt/sqz/teams/ml` reflects project 42's 100 GiB hard limit (toggle with `quota config`).
df -h /mnt/sqz/teams/ml

# Inspect usage, filter reports, tune cluster quota settings, or physically delete a rule.
squeezefs quota get -p 42 /mnt/sqz
squeezefs quota report --type all /mnt/sqz
squeezefs quota report --over-soft --json /mnt/sqz     # also: --over-hard, --over-only, --limits-only
squeezefs quota list --type project /mnt/sqz           # subjects with explicit limit rules only
squeezefs quota config --statfs-project=false /mnt/sqz # also: --grant-unit-bytes, --grant-unit-inodes, --sync-interval-ms
squeezefs quota delete -p 42 /mnt/sqz
squeezefs quota disable --user /mnt/sqz                # or --group, --project, --all

# Clear project assignment recursively when retiring a project directory.
squeezefs project clear -r /mnt/sqz/teams/ml

# Reconcile usage from ground-truth inodes (online background job or offline) & verify with fsck.
squeezefs quota recount --wait /mnt/sqz                # tracked in `squeezefs job list /mnt/sqz`
squeezefs quota recount sqmeta://…                     # offline on an unmounted set
squeezefs fsck --offline sqmeta://…                    # Class C18 checks alloc_bytes, usage totals, and limits
squeezefs fsck --offline --repair --apply sqmeta://…   # repairs any C18 drift in one pass
```

Live quota metrics (`quota_enforced_mask`, `quota_acquire_rpcs`, `quota_sync_rpcs`,
`quota_recalls_sent`/`acked`, `quota_valve_corpse_kicks`, `quota_edquot_refusals_{user,group,project}`,
`quota_soft_crossings`, `quota_root_bypass_ops`, plus four must-stay-0 tripwires) are exposed under
the `"quota"` family of `cat /mnt/sqz/.stats`.

## 9. Running the tests

```sh
zig build test                 # unit tests; the Linux-only ones need Linux
zig build gate                 # the per-commit gate: fmt, units, static rails, the smoke rows (root)
scripts/venue zig build gate   # the same, on the configured Linux venue
```

`scripts/dev/provision-local-venue` checks and (with `--apply`) installs what a Linux workstation
needs to run the gate; `AGENTS.md` describes the venues, the gate and how changes land.
