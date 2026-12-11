# Evidence — Decision 0004 PR-8: Retire WERO → WEAR Migration-Only Paths

- **Date:** 2026-12-11
- **Code commit:** `09a9cf80` (`chore(guard,meta,cli): retire PR-8 migration-only paths`, 19 files, `+63 / -1,473` lines)
- **Decision ledger:** `docs/decisions/0002-no-compatibility-obligation.md` row 573; `docs/decisions/0004-metadata-wear-preempt-all.md` PR-8
- **Venue & kernel:** local x86_64 workstation (32 threads, 109 GiB RAM), Linux `7.4.0-rc5-1-mainline-sqz-rc` with the rebuilt `fuse.ko` abort-gap fix (`docs/evidence/k74-fuse-uring-abort-gap.md`, stock `fuse.ko.zst.stock` kept beside it), `fuse.enable_uring=Y`, `nvme_core.multipath=N`, Zig 0.17.0.

## What changed and why

The WERO → WEAR migration (decision 0004 PR-1–PR-7) left three migration-only compatibility artifacts past PR-5 (which deleted the fencing registrant) and `v0.2.0`+ (which formats symmetric volumes directly with `META_PR_ALL_REGISTRANTS` incompat bit 4 and layout-2 appender pages). Keeping dead migration paths violates the no-dead-code rule, so PR-8 retires all three:

1. **Fencer-prefix refusal (`error.FencerNode`).** Deleted `FENCER_HOSTNQN_PREFIX` and `fencerNodeHostnqn` (`src/io/align_probe.zig`), removed the refusal branch in `registerDeviceKind` (`src/io/uring_fs.zig`), removed `FencerNode` from `core/errors.zig`, and deleted the fencer-prefixed controller test in `src/ops/nvmet/fidelity.zig`.
2. **Offline PR conversion (`squeezefs claim convert-pr --all-mounts-down`).** Deleted `src/meta/guard/convert_pr.zig` (1,051 lines), `Mode.convert_pr` (`src/meta/guard/gate.zig`), now-dead `pr.acquireTyped`/`pr.preemptTyped` (`src/meta/guard/pr.zig`), `SQUEEZEFS_TEST_FORMAT_WITHOUT_META_WEAR` (`src/core/knobs.zig`), `FormatOptions.stamp_meta_pr` (`src/meta/format.zig`, `src/meta/geometry.zig`), CLI verb/dispatch (`src/cli/args.zig`, `src/cli/claim.zig`, `src/cli/cli.zig`), and nvmet `F8` (`src/ops/nvmet/fidelity.zig`). `META_PR_ALL_REGISTRANTS` (incompat bit 4) remains required on symmetric volumes; unconverted symmetric volumes still refuse with `error.UnsupportedFormat` directing reformat.
3. **Appender-page layout-1 decode arm.** Deleted `LAYOUT_VERSION_V1`, `FIXED_LEN_V1`, and the read-only layout-1 branch in `src/meta/sym/appender_page.zig`; layout-1 pages now classify as `ForeignLayout`.

Updated `README.md`, `QUICKSTART.md`, `docs/charter.md`, and `docs/decisions/0002-no-compatibility-obligation.md` (row 573) to remove every stale reference.

## Tests and verification

- **Negative contract tests added/updated:**
  - `src/meta/sym/appender_page.zig`: `a retired layout-1 page classifies as ForeignLayout (decision 0004 PR-8)` — asserts layout-1 page classifies as `.ForeignLayout` and returns `error.ForeignLayout`.
  - `src/cli/args.zig`: asserts `claim convert-pr --all-mounts-down sqmeta:///dev/m` returns `.unknown_subverb`.
  - `src/meta/backend.zig`: asserts unconverted symmetric superblock (missing bit 4) refuses with `error.UnsupportedFormat` directing reformat.
- **Static rails (`zig build rails`):** 31/31 `squeezefs-rails` + 3/3 `squeezefs-shim-census` pass (zero dead knobs, zero stale `SQUEEZEFS_*` literals).
- **Targeted unit tests:** `450/452` passed (`2` skipped).
- **Full `nvmet-smoke`:** `89/92` passed (`3` skipped, 24m56s) — all loop & tcp PR-matrix legs and F1–F14 (minus retired F8/fencer-prefix tests) green.
- **Full venue gate (`09a9cf80`, Linux `7.4.0-rc5-1-mainline-sqz-rc` + rebuilt `fuse.ko` abort-gap fix):**
  - `Build Summary: 75/75 steps succeeded; 3936/4168 tests passed (232 skipped)` in 31m14s.
  - `pjdfstest`: `Files=141, Tests=7968` PASS (`0` failing, `9` suite-declared TODO, `0` unadjudicated).
