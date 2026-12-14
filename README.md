# SqueezeFS

SqueezeFS is a shared-disk parallel filesystem for Linux, written in Zig, built for ML/AI, fintech,
genomics and general HPC workloads. A client daemon on every node mounts the same **volume set** —
one or more **metadata volumes** and one or more **data volumes**, local NVMe or NVMe-oF
namespaces — and every read-write mount is an equal metadata writer. There is no lock server,
directory service or database: the volumes are the coordination plane, and thousands of
simultaneously mounted clients read and write both independent and shared files under GPFS-style
token coherence and automatic directory striping.

If you know Lustre: a metadata volume plays the MDT, a data volume the OST, and there is no MDS/OSS
tier in between — every client talks to the devices directly. Reading and writing follow the GPFS
shared-disk model.

- **Fast by construction.** FUSE-over-io_uring on the request path, io_uring with fixed files for
  block I/O, zero-copy and latch-free hot paths (lock-free warm-read seqlock, worker-inline held W1
  writes, kernel directory page caching via `FOPEN_CACHE_DIR`, and a RAM read cache covering both
  striped blocks and packed small files), and a per-core executor. Every sizing default is derived
  from the machine (cores, RAM, device geometry), never a hand-picked constant.
- **Simple to run.** One binary (`squeezefs`), two URIs (`sqmeta://`, `sqdata://`), one block size.
  Files place themselves: tiny files live inline in their metadata record, small files pack many to a
  block, large files stripe in 4 MiB blocks over every healthy data volume with fill- and
  health-weighted placement. There are no per-file layout knobs to get wrong.
- **Scales metadata too.** Directories spread over the metadata volumes by depth (default: the first
  three levels round-robin; everything below follows its parent), so a single project tree uses every
  metadata volume. The depth is one set-level setting.
- **Durable the way you expect.** A metadata operation is acknowledged once applied and durable at the
  next commit (50 ms); `fsync` and `fdatasync` are durable on return, including small writes that
  live in the write cache — and `syncfs`/`sync` too, which Linux ≥ 7.4 forwards to the daemon
  (every mount probes it and says so). On a supervised mount a `kill -9` of the daemon loses nothing synced
  or acknowledged: the supervisor keeps the journal tail and the write cache across the crash and the
  next daemon replays them. A power cut can lose only the unsynced work of the last commit interval.
- **Operable.** Online `fsck`, `scrub` and `defrag` (including live `--rekey`); unified multi-MDT/OST
  `status`, `df`, `clients` / `clients detail`, `config show`; instant online and offline copy-on-write
  cloning (`squeezefs clone`, `copy_file_range(2)` / `cp` across all layouts including multi-GiB
  tree-mapped `kvmap` files); volume add/remove/migrate with background jobs; NVMe-oF sharing and
  fencing with persistent reservations; optional lz4/zstd compression, AES-256-GCM or
  ChaCha20-Poly1305 encryption at rest, and mutual TLS (kTLS) on the cluster wire.
- **Strict distributed quotas.** User, group, and Lustre/XFS-style project quotas (`squeezefs quota`,
  `squeezefs project`, `chattr +P -p`, `xfs_io chproj`) enforced across every mounted node with zero
  hard overage and immediate delete-credit reuse (local corpse-drain valve + on-demand TCP grant
  recall, no Lustre-style delete delay). Quotas charge **allocated store bytes pre-compression** on a
  4 KiB grain (`st_blocks = alloc_bytes / 512`), support explicit per-ID hard (`EDQUOT`) and advisory
  soft limits with true rule deletion (no `0/0/0/0` ghosts), account root while bypassing enforcement,
  enable project-scoped `df`/`statfs` by default, and include online `quota recount` jobs plus `fsck`
  Class C18 consistency checks and repair.
- **A bypass for the fast lane.** An `LD_PRELOAD` interposer (`libsqueezefs_il.so`) and a C SDK
  (`libsqueezefs_sdk`, `include/squeezefs_sdk.h`) move data operations over a shared-memory ring to the
  daemon, skipping the kernel FUSE round trip. FIEMAP (`filefrag`, `xfs_io fiemap`) is answered for
  preloaded programs.

## Status

Release train `0.3.2` (tag `v0.3.2`, 2026-12-12 — judged on Linux 7.4-rc5 with the FUSE module
rebuilt for the abort fix named below: full venue gate `75/75`, full `pjdfstest` `8,798/8,798`,
full `LTP` `fs` + `syscalls`, and full `xfstests -g auto` `798` tests passing with zero
unadjudicated failures and clean `fsck --offline --scrub`, `docs/evidence/v0.3.2-conformance.md`;
`v0.3.1` of 2026-12-07 added lazy binding in the `LD_PRELOAD` shim over `v0.3.0` of 2026-12-06;
`v0.2.0` of 2026-11-29 was the last train judged on 7.3.1). The on-disk format and the wire
protocol are forward-only: an older binary refuses a newer volume, and a mount refuses an unknown
format bit loudly. Treat it as pre-production software: releases run xfstests (`-g auto`), LTP,
pjdfstest, mdtest and the project's own smoke and crash-consistency rows on the floor kernel (the
few adjudicated exceptions are listed with their reasons in `docs/gates/`), and the NVMe-oF fencing
rows once more across two guests under the kernel's default native multipath (`scripts/dev/y-rig
cross`) — but it has not seen a production fleet yet.
Over `v0.3.1`, `v0.3.2` adds cross-node shared-file sub-block coherence and `kvmap` foreign writes
(`docs/evidence/cross-node-shared-writes.md`), online and offline CoW cloning across all layouts
(`docs/evidence/cow-clone-online-kvmap.md`), unified multi-MDT/OST CLI reporting (`status`, `df`,
`clients` / `clients detail`), fixes landed for all remaining rare flake rows in
`docs/gates/flakes.md` (awaiting 3/3 gate-train retirement), Waves 1–3 of read/write path
simplification and profile-guided lifts (`docs/evidence/rw-kiss-waves-1-2.md`,
`docs/evidence/rw-kiss-wave-3.md`), kernel directory page caching (`FOPEN_CACHE_DIR` with
`relatime` and peer-join invalidation) plus packed small-file `ReadCache`/`WarmLadder` serving
(`docs/evidence/dir-and-packed-read-cache.md`), and PR-8 retirement of the pre-WEAR migration-only
paths (`error.FencerNode`, `claim convert-pr`, and appender-page layout-1;
`docs/evidence/pr8-retire-migration-code.md`). On `dev` since `v0.3.2`, distributed user, group, and
project quotas (`QUOTAS` incompat bit 5, pre-compression `alloc_bytes`, `Qmt`/`Qsd` grant-based
enforcement, `squeezefs quota` and `squeezefs project` CLIs, online `quota recount`, and `fsck` Class
C18; `docs/evidence/phase1-quota-format.md`–`phase4-quota-cli-fsck.md`) and retirement of the legacy
`--single-writer` flat format (`docs/evidence/phase0-retire-single-writer.md`) have landed.

Indicative rates for `v0.3.2` (`e798897e`, code head `ebf98140`, 2026-12-11 — single clean
`-Dprofile=dist` build covering Waves 1–3, `FOPEN_CACHE_DIR`, and packed small-file `ReadCache`,
`docs/evidence/perf-dev-2026-12-11.md`) on the development workstation (32 threads, RAM-backed NVMe
namespaces, 2 metadata + 2 data volumes, Linux 7.4-rc5 with the rebuilt FUSE module; data rows `fio`
`psync` 10 s under `scripts/perf/quiet.sh`, p50 latency on QD1, FUSE `io_uring` shown in
parentheses; `mdtest -n 10000 -u -i 1` 32 ranks; GiB/s = 1024 MiB/s), by the way an application
reaches the daemon — the kernel FUSE mount, the `LD_PRELOAD` shim's shared-memory ring, and the
shim's direct arm (a trusted client reading and writing the data devices itself under leases):

| | FUSE mount | ring | direct |
|---|---|---|---|
| 4 KiB random read, queue depth 1 | 105 k IOPS · 7.9 µs | 659 k IOPS · 1.4 µs | 190 k IOPS · 4.8 µs |
| 4 KiB random read, depth 32 | 688 k IOPS (883 k `io_uring`; 1.32 M QD32×4) | 4.79 M IOPS | 2.46 M IOPS |
| 4 KiB random write, queue depth 1 | 95 k IOPS · 8.9 µs | 176 k IOPS · 4.9 µs | 179 k IOPS · 5.2 µs |
| 4 KiB random write, depth 32 | 665 k IOPS (759 k `io_uring`; 1.25 M QD32×4) | 1.25 M IOPS | 2.44 M IOPS |
| 64 KiB random write, depth 16 × 4 | 28.6 GiB/s (43.0 GiB/s `io_uring`) | 37.6 GiB/s | 70.1 GiB/s |
| 1 MiB sequential read, depth 16 × 4 | 84.7 GiB/s | 85.7 GiB/s | 91.3 GiB/s |
| 1 MiB sequential write, depth 16 × 4 | 49.9 GiB/s | 50.6 GiB/s | 80.5 GiB/s |
| `mdtest` open + close, 32 ranks | 862 k ops/s | 854 k ops/s | 831 k ops/s |
| `mdtest` file creation, 32 ranks | 233 k ops/s | 206 k ops/s | 211 k ops/s |
| `mdtest` file stat, 32 ranks | 8.97 M ops/s | 8.71 M ops/s | 9.22 M ops/s |
| `mdtest` file removal, 32 ranks | 307 k ops/s | 274 k ops/s | 274 k ops/s |

With lazy binding (`docs/evidence/il-lazy-binding.md`) and the Waves 1–3 hot-path cuts
(`docs/evidence/rw-kiss-waves-1-2.md`, `docs/evidence/rw-kiss-wave-3.md`), preloaded `mdtest`
open+close runs within 1–4 % of plain FUSE (854 k ring / 831 k direct against 862 k plain; up from
197 k / 215 k before lazy binding) and file creation reaches 206–211 k ops/s against 233 k plain
(273 k mkdir/s, 277 k rmdir/s, 251 k dir rename/s, 10.6 M dir stat/s on plain FUSE). For large
directory trees on isolated read-write mounts, `FOPEN_CACHE_DIR` plus packed small-file
`ReadCache`/`WarmLadder` serving (`docs/evidence/dir-and-packed-read-cache.md`) cuts a 2,000-file
`os.walk` from 7.07 ms cold to 0.47 ms warm (15× faster, 0 daemon `READDIR` entries) and lifts
repeated `O_DIRECT` reads of 2,000 × 12 KiB packed files from 22.7 k to 66.4 k files/s (2.9× faster,
0 device reads). Comparison against ext4 and xfs on the same substrate lives in
`docs/evidence/rung-10-localfs-comparison.md`. Those are RAM figures:
a mount on image files over one consumer SSD runs at the device's own latency — 4 KiB random reads
at queue depth 1 measured 16.1 k IOPS through SqueezeFS against 16.3 k for a plain file on the same
SSD (2026-12-06) — so judge the filesystem at depth, or through the bypass, and put image files on
a `chattr +C` (nodatacow) directory on btrfs.

## Requirements

- **Linux ≥ 7.4, stock** with FUSE-over-io_uring buffer pools (`CONFIG_FUSE_IO_URING`; the daemon
  switches `fuse.enable_uring` on itself). A kernel without them refuses the mount, naming what is
  missing. No kernel patch is needed or carried; `scripts/kernel/build-host-kernel` builds
  kernel.org's release unpatched with the config the development venue uses. What a kernel lacks
  is stated, never worked around silently (each mount probes `syncfs(2)` reaching the daemon and says
  so; 7.4 is the first release that forwards it), and under
  native NVMe multipath two host identities on one NVMe-oF subsystem would share one path set, so
  a second identity on a subsystem the host already serves is refused (`nvme_core.multipath=N`
  lifts it). Every kernel feature is probed at runtime and a missing one is reported by name. One
  kernel defect is known: Linux 7.4-rc5's FUSE-over-io_uring cannot abort a request bound to a
  stopped server's pending send, so a daemon frozen mid-request holds a `sync` for the request
  timeout (45 s) instead of the abort (15 s); the fix is submitted upstream
  (`docs/evidence/k74-fuse-uring-abort-gap.md`) and the development venue runs it as a rebuilt
  module. Nothing in the product depends on it.
- **Root.** The daemon mounts with FUSE-over-io_uring and opens devices `O_DIRECT`.
- **Block devices** for anything you measure. Image files work for trying it out (see QUICKSTART),
  but then you are measuring the host filesystem.
- **Zig 0.17.0** to build. No other build dependency; zstd is vendored.
- Optional: `nvme-cli` and the `nvmet` modules for NVMe-oF; OpenMPI + `mdtest`/`ior` for the metadata
  and bandwidth rows; `fio` for the bandwidth rows.

## Build

```sh
zig build                          # the gate profile (ReleaseSafe + thin LTO) → zig-out/bin/squeezefs
zig build -Dprofile=dist dist      # the release artefact + split debug info
zig build shim                     # libsqueezefs_il.so, the LD_PRELOAD interposer
zig build sdk                      # libsqueezefs_sdk.{a,so} + include/squeezefs_sdk.h
zig build test                     # unit tests (the portable modules run on any host)
zig build gate                     # fmt + unit tests + static rails + the smoke rows (Linux, root)
```

`squeezefs --version` names the train, the commit and the profile. The daemon and the shim refuse to
pair across different builds.

Then read [QUICKSTART.md](QUICKSTART.md) to format a set and mount it.

## How it is put together

```
                 ┌──────────────────────────────────────────────────────┐
  applications ─►│ squeezefs daemon (one per mount)                     │◄─ LD_PRELOAD shim / SDK
                 │  FUSE-over-io_uring · per-core handler lanes         │   (shared-memory ring)
                 │  routing by layout · write cache · read cache        │
                 └──────────┬───────────────────────────┬───────────────┘
                 metadata, leases, tokens           block data I/O (io_uring, O_DIRECT)
                            ▼                                   ▼
            ┌──────────────────────────────┐    ┌──────────────────────────────┐
            │ Metadata volumes             │    │ Data volumes (NVMe / NVMe-oF)│
            │ copy-on-write KV trees       │    │ 4 MiB striped blocks         │
            │ per-writer journals          │    │ packed small-file blocks     │
            │ leases, membership, jobs     │    │ PR-fenced, per-volume bitmap │
            └──────────────────────────────┘    └──────────────────────────────┘
```

One law holds everywhere: a node appends only to metadata trees it leases, journals only into its own
log, allocates only from its own grants, and runs every structural change of its trees itself. Everyone
else reads under tokens the lessee grants and recalls.

| Directory | What it holds |
|---|---|
| `src/fuse/` | the FUSE-over-io_uring transport and the request handlers |
| `src/meta/` | the metadata engine: KV trees, the commit conveyor, journals, leases, placement, distributed quotas (`Qmt`/`Qsd`) |
| `src/data/` | the data plane: layouts, allocation, the write and read caches, routing |
| `src/io/` | block device I/O (io_uring, `O_DIRECT`, NVMe PR / `nvme_dev`) |
| `src/mem/` | memory budget authority and shared sharded LRU cache core |
| `src/wire/` | cluster wire protocol, framing, and mutual TLS / kTLS transport |
| `src/exec/`, `src/sync/` | the executor (an `std.Io` implementation) and its primitives |
| `src/ipc/`, `src/shim/`, `src/sdk/` | the client bypass: shared-memory ring, `LD_PRELOAD` interposer, C SDK |
| `src/ops/` | fsck, scrub, defrag, jobs, keys, NVMe-oF target/fabric |
| `src/stats/` | `.stats` JSON aggregator and ledger-closure checks |
| `src/cli/` | every `squeezefs` verb, the supervisor, the smoke rows |
| `src/model/` | the exhaustive model checker every lock-free core is proven with |
| `src/core/` | knobs registry, counters, logging, clocks, checksums (`sqzhash`) |
| `tests/` | the test runner, the static rails, cost tables, soak suites, fuzz targets |
| `scripts/` | `venue` (run things on a Linux venue), `gate-train`, `dev/` (`provision-local-venue`, `y-rig`), `perf/`, `suites/`, `kernel/`, `release.sh` |
| `docs/` | see below |

## Documentation

- `docs/charter.md` — **the specification.** Mechanisms, invariants, derivations, the delivery plan.
  Read it before touching core logic.
- `docs/decisions/` — why things are the way they are, including every deliberate departure from the
  Rust reference implementation (`0002`, `0003`).
- `docs/evidence/` — one note per landed rung or lever: what changed, why, the red test, the numbers.
- `docs/porting/` — compact specs extracted from the reference implementation.
- `docs/gates/` — the test ledgers: known flakes, suite exceptions with their reasons.
- `docs/handoff/` — the latest state of the work and its open items.
- `AGENTS.md` — how we work: venues, the gate, landing tiers, conventions.

## Contributing

Work lands through `AGENTS.md`'s process: a named branch off `dev`, a red test first, the targeted
runs on a Linux venue, the full gate for anything that touches the format, the wire, a lock-free core
or a durability law, then a fast-forward onto `dev`. Every `SQUEEZEFS_*` knob is a registry row in
`src/core/knobs.zig`; every "cannot happen" is a tripwire counter; no dead code.
