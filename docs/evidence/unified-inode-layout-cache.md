# Unified inode-layout cache (`HeadTable` + `BlockTable` in `read_view`)

## Why
`src/data/read_view.zig` already cached up to 256 hot inline-map files (`64 × 4` wide 64 KiB slots), validated by `ino_witness` + the slot-move epoch. Three lookup gaps remained outside that 256-file wide table:

1. **FUSE `KvFs.read` / `KvFs.writeArm` / `KvFs.writeStriped`** still hit `TREE_INODES` (`readHeld`) and `TREE_XATTRS` (`layoutKindView`) before entering `DataPlane`, even on warm local files.
2. **> 256 concurrently active striped files** thrashed the 256-slot wide table (paying 64 KiB body copies / KV fallback) and fell out of `DataPlane.sharedProbe`'s `Shared` write path.
3. **`kvmap` (> ~5.2 GiB) files** hit `WindowCache.probe`'s per-ino `SpinLock` + shared-line `tick.fetchAdd` RMW (or `TREE_BLOCK_MAP` KV descent) on every block lookup.

## What changed
- **`src/meta/ino_witness.zig`**: extended `inoOfViewedKey` to watch `key.TREE_BLOCK_MAP` in addition to `TREE_INODES` and `TREE_XATTRS`. Because `CachedNode.applyLockedClass` and `removeOverlayRecordsLocked` already feed every non-structural level-0 forest-slot record to `inoOfViewedKey`, every `TREE_BLOCK_MAP` apply/replay/publish/rollback now bumps `ino_witness.genOf(ino)` automatically.
- **`src/data/read_view.zig`**: added two lazily materialized (`mem/lazy.zig`, 0 B resident until touched), acquire-only, seqlock-protected tables alongside the 256-slot wide table under the same `(ino_witness, moves)` validation protocol (`read_view_model.zig`):
  - **`HeadTable`**: `1,024 × 4 = 4,096` slots (`HeadSlot` = 256 B on 128 B cache-line targets, ~1 MiB virtual) holding per-ino `size`, `flags`, `atime`, `mtime`, `ctime`, layout `kind`, `file_id`, `durable_copy`, and `kvmap` head — populated with zero 64 KiB body copy on header-only resolves (`fillHead`) and alongside every wide-table `fill`.
  - **`BlockTable`**: `4,096 × 4 = 16,384` slots (`BlockSlot` = 128 B, ~2.25 MiB virtual) caching `(ino, block) → hole | Mapping` (including `unwritten`). `forget(ino)` clears wide + head slots and calls `ino_witness.touch(ino)` for O(1) `BlockTable` invalidation.
  - Exported `read_view_head_{hits,misses,fills}` and `read_view_block_{hits,misses,fills}` in `writeStatsJson` and updated `totalPoolBytes` (`read_view_bytes`).
- **`src/data/plane.zig`**:
  - `resolveAt`: header-only (`block == null`) queries hit `lookupHead`; block queries check the wide table first (preserving `THE READ VIEW` exact counters) and fall back to `lookupHead` + `lookupBlock` for > 256 hot files; `PointQuery.visit` populates `fillHead` / `fillBlock`.
  - `kvmapLookup`: checks `lookupBlock(ino, block)` immediately after the sweep-cursor check (lock-free, zero `WindowCache.lock` / `tick.fetchAdd` RMW) and populates `fillBlock` on miss for local writers.
  - `sharedProbe`: switched from `lookup(ino, null)` to `lookupHead(ino)` so > 256 hot striped files stay on the `Shared` write path.
  - Exposed `cachedReadHead(ino)` and `cachedLayoutKind(ino)` (returning `null` on miss, stale, foreign, or `-o ro` reader).
- **`src/fuse/handler/kv_fs.zig`**:
  - `KvFs.read`: warm local non-inline files resolve `size`, `atime/mtime/ctime`, and `kind` off `cachedReadHead(local)`, fold `pending` times/claims, and run `fileAccessed` identically across every atime posture (`noatime`, `relatime`, `strictatime`, `ro`, `O_NOATIME`) with zero KV lookups.
  - `KvFs.writeArm` / `KvFs.writeStriped`: warm local striped files resolve layout kind, pre-write `size`/`flags`, and post-write parked-times `size` off `cachedLayoutKind` / `cachedReadHead` (zero KV lookups on warm overwrites).

## Verification
- **Red-first**: `meta.ino_witness` test for `TREE_BLOCK_MAP` failed (`expected 3, found 2`) before adding `TREE_BLOCK_MAP` to `inoOfViewedKey`, then passed.
- **Unit & race tests**: `data.read_view` 512-file unified test (`HeadTable` + `BlockTable`, `unwritten` + `atime/mtime/ctime` round-trip, `ino_witness` / `moves` / `forget` invalidation) and 4-reader vs 1-filler multithreaded `BlockTable` seqlock race test (0 mixed mappings); `meta.ino_witness`, `data.plane`, `data.kvmap`, `fuse.handler.kv_fs`, and all 31 static `rails` green.
- **Targeted smoke**: `THE READ VIEW` (1024 wide hits, 0 misses/fills/stale over 512 O_DIRECT reads), `ATIME — RELATIME` (exact `fuse_atime_touches` 9 and 2 across all remount postures), `THE BLOCK-MAP TREE` (1788 MB/s rewrite, 825 MB/s cold read, C8/C11 clean).
- **Full venue gate** (`7.4.0-rc5-1-mainline-sqz-rc` with rebuilt `fuse.ko` abort-gap fix, Zig 0.17.0): **75/75 steps succeeded; 3932/4162 tests passed (230 skipped)** in 25m40s (pjdfstest 7968/7968 PASS, `fsck --offline --scrub` 0 findings, 0 invariant tripwires).
