# Handoff — 2026-12-19

Supersedes `docs/handoff/2026-12-12-workstation.md`. Evidence and numbers live in `docs/evidence/` and `docs/gates/`.

## Current state

**Released `v0.3.3` on `dev` (`dev` == `origin/dev`, tag `v0.3.3` pushed, tree clean, no scratch worktrees/branches).**

- **Conformance verdict (`docs/evidence/v0.3.3-conformance.md`, evidence binary `32045da7396d`):**
  - Full venue gate: `75/75` steps, `4,027/4,262` tests passed (`235` skipped, `0` failed), `nvmet-smoke` `90/93` (`3` skipped), 31m49s.
  - Full `pjdfstest` (1/1): `238` files, `8,798/8,798` tests PASS, `0` exceptions, `0` daemon alerts, `fsck --offline --scrub: 0 findings` (2m44s).
  - Full `LTP` (1/1): `fs` `73/73` pass (`0` exceptions); `syscalls` `1,435` pass, `2` adjudicated FUSE exceptions (`epoll_ctl06`, `ioctl_loop05`), `0` unadjudicated, `0` daemon alerts, `fsck --offline --scrub: 0 findings` (53m47s).
  - Full `xfstests -g auto` (1/1): `fuse_syncfs_reaches 1` (`generic/065`, `341`, `342` ran and passed), `798` ran, `6` adjudicated by-design exceptions (`generic/424`, `441`, `484`, `563`, `741`, `798`), `0` unadjudicated, `0` stale, `fsck --offline --scrub` test + scratch: `0 findings` (1h27m42s).
  - Cross-host Y-rig (`scripts/dev/y-rig cross`): all 7 cross-host NVMe-oF TCP rows green under native multipath `Y` (`F1`, `F2`, `F3`, `F4`, `F5`, `F7a`, `F13`; 16m53s; guests `sqz-y1`/`sqz-y2` stopped).
  - Performance (`docs/evidence/perf-dev-2026-12-19.md`, `-Dprofile=dist` on `32fed727`): FUSE `psync` 111 k / 7.8 µs QD1, 766 k rr4k / 754 k rw4k, 36.0 / 87.0 / 52.0 GiB/s; ring 691 k QD1 (1.3 µs), 4.78 M rr4k, 1.25 M rw4k, 87.5 / 51.3 GiB/s; direct 2.52 M rr4k, 2.49 M rw4k, 71.2 / 92.7 / 80.5 GiB/s; 32-rank `mdtest` open+close 956 k / 787 k / 858 k, create 234 k / 209 k / 211 k, file stat 9.79 M / 9.22 M / 11.82 M; 3-node Slurm IO500 (`job 141`) TOTAL `2.530` (**2.42×** baseline, BW `0.908 GiB/s`, IOPS `7.048 kIOPS`, `0` findings, `0` tripwires).
- **Kernel.** The host boots `7.4.0-rc5-1-mainline-sqz-rc` (floor: Linux ≥ 7.4, decision 0003 §DB.7), `fuse.enable_uring=Y`, `nvme_core.multipath=N`. The live `fuse.ko` carries the abort-gap fix (`docs/evidence/k74-fuse-uring-abort-gap.md`, stock saved as `fuse.ko.zst.stock`) until upstream merges Bernd Schubert's `fuse-fixes-for-7-5` series.
- **Venue & host.** Idle: Y guests `sqz-y1`/`sqz-y2` STOPPED, Slurm lab VMs (`--project sqz-slurm`) STOPPED, owner's libvirt VMs `oss1`/`oss2` and `/mnt/sqz` untouched.

## What shipped in `v0.3.3` (over `v0.3.2`, 32 commits)

1. **Single-writer flat format retirement (`4cd0f819`–`033a690b`):** retired `--single-writer`, `volume enable-symmetric`, `SUITE_SINGLE_WRITER`, and stale single-writer docs (`docs/evidence/phase0-retire-single-writer.md`).
2. **Distributed user, group, and project quotas (`12237ff1`–`16cbda07`):** `QUOTAS` incompat bit 5, pre-compression `alloc_bytes` / `st_blocks`, `projid`/`PROJINHERIT`, portable quota core + kind-10 journal delta + exhaustive lock-free models, distributed `Qmt`/`Qsd` enforcement + project-scoped `statfs`, `squeezefs quota`/`project` CLI, online `quota recount`, `fsck` Class C18, live `set_limit` grant recall, and `SQUEEZEFS_LOG_LEVEL` (`docs/evidence/phase1-quota-format.md`–`phase4-quota-cli-fsck.md`).
3. **Multi-MDT & shared-file cluster coherence and performance (`9d2a5215`–`e595db70`):** fixed multi-MDT `join_ladder` overflow, peer term checks, concurrent token recalls, shared-file extend/foreign-overwrite/create-handover races, stale clean node cache eviction, cooperative wire RPCs, try-only warm ladder, stripe revalidation, and `promote` `write_epoch` CAS; added 3-host IOR-hard smoke test (`0fcaa76d`); cut shared-file and shared-dir multi-node IO500 contention (2.42× TOTAL score lift, 5.87× `ior-hard-write`, 2.18× `mdtest-hard-write`) via lock-free slot resolution, per-lane `SlotWriteGate`, zero-copy staged writes, direct-IO contended foreign writes, shared dir guards, exact hot-dir lookups, full-cluster stripe supply, and fast bidirectional multi-MDT handovers.
4. **Pack scoping, handover safety, CLI diagnostics, and multi-volume teardown (`669fd5f7`, `32fed727`, `01876f5a`, `32045da7`):** distinguished `StaleClaim`, `ManagerUnreachable`, `PredecessorLive`, `Capacity`, and `HostAdmissionRefused` from `Busy` on mount (preserving WEAR manager-race `LostRace` -> `openJoined`); implemented KD-SYM-8 per-slot pack scoping on peered sets (scope 0 solo, single-volume scope pinning, cross-slot handover refcount folding/restoration) and `Reclaimer` Step 0½ untracked release arbiter (model-checked); added `-EINVAL` unaligned `FOPEN_DIRECT_IO` bounce fallback, non-transferable manager native slot guard (`sym_slot_leases.md` §4.6), and two-phase multi-volume `MetaSet.closeJudged` teardown fixing a `JoinedSet.peers` UAF.
5. **5-VM Incus RAM-backed NVMe-oF + Slurm + IO500 lab (`e77471cf`, `fa04e7bc`):** added `scripts/dev/slurm-lab.sh` (`--project sqz-slurm`, `brd` RAM backing, 2 MDT/OST storage VMs + 3 Slurm compute nodes, MTU 9000).

## Open items (next)

1. **Run `scripts/gate-train` for 3/3 on `v0.3.3`** and retire all 8 `FIX LANDED` rows from `docs/gates/flakes.md` (reducing the flake table to empty).
2. **Optional playground upgrade:** install the `v0.3.3` `-Dprofile=dist` binary (`zig-out-linux/bin/squeezefs`) to `/usr/local/bin/squeezefs` when the owner wants to restart `/mnt/sqz`.
3. **Upstream kernel abort-gap watch:** swap back to stock `fuse.ko` once mainline carries Bernd Schubert's `fuse-fixes-for-7-5` series.
