# Phase 2: Portable Quota Core, Kind-10 Journal Delta & Lock-Free Models

**Branch:** `phase2-quota-core` (stacked on `phase1-quota-format` `12237ff1`)
**Venue:** local Linux x86_64 (`7.3.1-1-omarchy-mainline`, Zig 0.17.0, stock `fuse.ko` + upstream abort fix)

## What changed & why

Implemented the portable quota state machines, on-disk control records, kind-10 journal-only delta record path, and exhaustive lock-free concurrency proofs prior to distributed wire and FUSE wiring (Phase 3):

- **Portable types & derivations** ([types.zig](file:///home/justin/Source/squeezefs-zig/src/meta/quota/types.zig)): `QuotaType` (`user`, `group`, `project`), `QuotaKey`, `QuotaTriplet`, `QuotaLimits` (hard + soft, no grace period, explicit per-ID limits only, soft-only allowed, `soft > hard` refused), saturating `QuotaUsage` with `quota_negative_usage` tripwire, zero-alloc coalescing `QuotaDeltaBatch` (`MAX_DELTA_ITEMS = 6`), pure sizing derivations (`derivedGrantUnitBytes`, `adaptiveByteGrant`, `adaptiveInodeGrant`), and the `quota` stats family (12 counters/gauges + 4 must-stay-0 tripwires wired into [stats.zig](file:///home/justin/Source/squeezefs-zig/src/stats/stats.zig)).
- **Control records** ([control_records.zig](file:///home/justin/Source/squeezefs-zig/src/meta/sym/control_records.zig)): added tags 17–20 (`quota_config` 40 B, `quota_limit` 40 B refusing `0/0/0/0` ghosts and `soft > hard`, `quota_usage` 24 B, `quota_ckpt` 16 B) and wired all 4 into `checkDecodersTotal` (fuzzed + 20k PRNG).
- **Journal-only kind-10 delta path** ([key.zig](file:///home/justin/Source/squeezefs-zig/src/meta/key.zig), [journal.zig](file:///home/justin/Source/squeezefs-zig/src/meta/journal.zig), [delta_codec.zig](file:///home/justin/Source/squeezefs-zig/src/meta/quota/delta_codec.zig), [conveyor.zig](file:///home/justin/Source/squeezefs-zig/src/meta/conveyor.zig), [heap_law.zig](file:///home/justin/Source/squeezefs-zig/src/meta/heap_law.zig), [backend.zig](file:///home/justin/Source/squeezefs-zig/src/meta/backend.zig), [meta_set.zig](file:///home/justin/Source/squeezefs-zig/src/meta/meta_set.zig)): `TREE_QUOTA_DELTA = 10` (`isJournalOnlyKind`) rides the exact same journal entry/CRC/seq/barrier as inode/layout mutations with `NO_LEAF` (zero B-tree leaf locks or mutations) across both normal and `leafwise` commits; `KvBackend.keptQuotaDeltas()` retains replayed kind-10 frames for QMT crash recovery fold (`DeltaFold` strictly above `ckpt_seq`).
- **QSD & QMT state machines** ([qsd.zig](file:///home/justin/Source/squeezefs-zig/src/meta/quota/qsd.zig), [qmt.zig](file:///home/justin/Source/squeezefs-zig/src/meta/quota/qmt.zig)): lock-free CAS `GrantCell`, RAII `QuotaReservation`, contiguous `safe_seq` `QuotaSyncTracker`, disabled 1-atomic-load fast path, canonical `U -> G -> P` reserve + rollback, Local Quota Valve (`CorpseKickSeam`), root bypass & `over_hard` reuse suppression, strict `used + Σ grants <= hard` QMT carving, on-demand `QuotaRecall` sweep outside mutex, true deletion (removing `quota_limit` + clearing RAM grants), zero-usage pruning, idempotent `applySync`, dead-appender recovery fold, and failover `adoptPeerGrant`.

## Exhaustive model checks & bugs caught

Explored via [explorer.zig](file:///home/justin/Source/squeezefs-zig/src/model/explorer.zig) in [grant_model.zig](file:///home/justin/Source/squeezefs-zig/src/meta/quota/grant_model.zig) — **4 models, 8 proven-failing weakenings**:

| Model | States | Max depth | Proven-failing weakenings |
| --- | ---: | ---: | --- |
| `GrantRecallModel` (quiescent/acyclic) | 153 | 12 | `recall_enabled=false` (`FinalViolated`), `kick_corpses_on_recall=false` (`FinalViolated`), `credit_delta_first=false` (`InvariantViolated`), `qmt_upsert_grant_on_neg=false` (`InvariantViolated`) |
| `LocalCasModel` | 13 | 4 | `atomic_cas=false` (`InvariantViolated`) |
| `TripletReserveModel` (quiescent/acyclic) | 28 | 8 | `rollback_on_fail=false` (`FinalViolated`) |
| `FailoverWatermarkModel` | 35 | 8 | `contiguous_watermark=false` (`FinalViolated`), `idempotent_sync=false` (`FinalViolated`) |

Modeling `GrantRecallModel` with split atomic `credit` and `handleRecall` steps caught two real defects before integration:
1. `Qsd.credit` must decrement `grant_dbytes` BEFORE adding to `bytes_avail` (paired with `handleRecall` swapping `bytes_avail` BEFORE `grant_dbytes`), else a concurrent recall returns phantom grant and underflows QMT's grant ledger.
2. `Qmt.updateAppenderGrantLocked` must upsert a positive grant entry when a peer at `cur == 0` sends a negative `grant_delta` (local delete reuse), else QMT double-grants freed space past `hard_limit`.

## Verification

- `scripts/venue zig build test -Dtest-filter=meta.quota -Dtest-filter=control_records -Dtest-filter=meta.key -Dtest-filter=meta.journal -Dtest-filter=meta.heap_law -Dtest-filter=stats. -Dtest-filter=TREE_QUOTA_DELTA`: **252/252 pass** (incl. fuzzers & conveyor normal + leafwise kind-10 replay test).
- `scripts/venue zig build fmt rails --summary all`: **31/31 rails + 3/3 shim-census pass** (stats inverse census, fuzz census, literal rail, knob rail).
- Full venue gate (`scripts/venue zig build gate --summary all`): **75/75 steps succeeded; 3,945/4,184 tests passed (239 skipped)** in 30m 13s — all 16/16 unit shards, 16/16 smoke shards + exclusive smoke, `nvmet-smoke` (F1–F14), `pjdfstest`, `bench-smoke`, `shim-smoke`, `sdk-smoke`, `fmt`, and `rails` 100% green.
