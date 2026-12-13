# Evidence — Quota Phase 0: Retire `--single-writer` Flat Format Class

- **Date:** 2026-12-13
- **Code commits:** `4cd0f819` (`chore(meta,guard,cli): retire --single-writer flat format class and volume enable-symmetric`, 32 code/script files, `+363 / -2,015` lines, plus regenerated Linux cost tables); `deea6598` (`fix(ipc): prevent unsigned underflow in interception-ttl .stats baseline`)
- **Decision ledger:** `docs/decisions/0002-no-compatibility-obligation.md` row 574
- **Venue & kernel:** local x86_64 workstation (32 threads, 109 GiB RAM), Linux `7.3.1-1-omarchy-mainline` (`fuse.enable_uring=Y`, `nvme_core.multipath=N`; pre-7.4 kernel, no `FUSE_SYNCFS`), Zig 0.17.0.

## What changed and why

Retiring the `--single-writer` flat format class removes a duplicate format/guard/admin posture ahead of implementing distributed user/group/project quotas (which share the symmetric control tree, wire plane, and `admin_lane.zig`). A solo symmetric mount already runs with zero DLM RPCs (`dlm_token_grants: 0`) while keeping the manager lease and online admin lane live.

1. **Superblock & knob retirement:** Marked `SYMMETRIC_PLANE` (incompat bit 0) `.presence = .required` alongside `META_PR_ALL_REGISTRANTS` (bit 4) in `src/meta/superblock.zig`; flat volumes now refuse at open with `error.UnsupportedFormat` directing reformat. Retired `SQUEEZEFS_SYMMETRIC_META` in `src/core/knobs.zig`.
2. **Dead code deleted:** Deleted `src/meta/sym/enable_symmetric.zig` (582 lines), `src/meta/sym/enable_symmetric_bind.zig` (473 lines), `FormatOptions.class` (`src/meta/format.zig`, `src/meta/geometry.zig`), `Early.takeHold`'s non-WEAR branch (`src/meta/guard/host_fence.zig`, `src/meta/guard/gate.zig`), CLI `--single-writer` and `volume enable-symmetric` (`src/cli/args.zig`, `format.zig`, `volume.zig`, `status.zig`).
3. **Tests & scripts:** Converted remaining flat smoke/fidelity/fsck/benchmark/suite scripts to symmetric WEAR; regenerated `tests/costs/squeezefs-unit.linux.tsv` and `tests/costs/squeezefs-smoke.linux.tsv`. Updated `QUICKSTART.md`, `docs/charter.md`, and `docs/decisions/0002-no-compatibility-obligation.md` (row 574).
4. **Gate finding fixed (`deea6598`):** `ipc.host.e2e_linux` `THE INTERCEPTION TTL` panicked on `u64` underflow when a concurrent shard's `drop_caches` inflated its single `.stats` baseline read (`one_read`). Fixed by taking `@min` of two consecutive `.stats` reads and saturating subtraction (`-|`).

## Tests and verification

- **Negative contract tests (`src/meta/sym/bind.zig`, `src/cli/args.zig`):**
  - Flat superblock lacking `SYMMETRIC_PLANE` refuses open with `error.UnsupportedFormat`.
  - Setting retired `SQUEEZEFS_SYMMETRIC_META=0` fails `knobs.validateVars`.
  - `--single-writer` and `volume enable-symmetric` refuse at CLI argument parsing.
- **Format & static rails (`zig build fmt rails`):** `20/20` steps succeeded; `31/31` `squeezefs-rails` + `3/3` `squeezefs-shim-census` pass.
- **Cost-table regeneration run (`zig build costs`, all unit + smoke + exclusive + bench + shim + nvmet + pjdfstest):** `59/59` steps succeeded (`0` failures; `pjdfstest` `Files=141, Tests=7968` PASS, `fsck --offline --scrub` 0 findings; `nvmet-smoke` 89/92 with 3 skipped).
- **Full venue gate (`zig build gate` on `4cd0f819`):** `3,885/4,120` tests passed (`234` skipped, `1` crashed on the pre-existing `e2e_linux.zig` baseline underflow above); `fmt`, `rails`, `sdk-smoke`, `pjdfstest`, all 16 unit shards, 15/16 smoke shards, `bench-smoke` (42/42), `shim-smoke` (45/45), and `nvmet-smoke` (89/92) green.
- **Targeted repro after `deea6598`:** `zig build fmt smoke -Dtest-filter=INTERCEPTION` PASS (0 LOOKUP/GETATTR across 48 stats, 24 removals, and 2 idle binds/unbinds).
