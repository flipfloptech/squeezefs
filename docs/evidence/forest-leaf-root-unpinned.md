# Forest slot roots: unpin level-0 leaf roots inside the node-cache budget

**Date:** 2026-12-09. **Tier:** full (metadata node-cache eviction and btree root lifecycle;
`src/meta/tree.zig`, `src/meta/smo.zig`, `src/meta/leaf_merge.zig`).

## The observation

On a forest, every mint slot is its own `KvTree`. Before this change, `KvTree.create`,
`KvTree.openVerified`, `smoReplace` (single-part root compaction) and `smoRootCollapse`
unconditionally pinned every tree's root — even a level-0 leaf root of a forest slot tree. Touching
65 small mint slots pinned 65 × 256 KiB ≈ 17 MiB outside a 1 MiB node-cache budget (observed during
F7a, `docs/handoff/2026-11-25-workstation.md`); at production slot counts thousands of cold
single-leaf slot trees stayed permanently unevictable.

Charter §5.1 / §5.3 specifies pinning **interior** nodes (`level > 0`), dirty nodes (already
protected by `NodeState`'s clean-only eviction CAS) and the control/ledger plane — not cold
single-leaf slot roots. `KvTree.descendCounted` already demand-loads a missing root through
`self.fetch(root.addr)` → `cache.loadForSlot(addr, self.forest_slot)`.

## The change

- **`src/meta/tree.zig`:** `KvTree.create` passes `pinned = (identity.forestSlot() == null)`;
  `KvTree.openVerified` calls `n.pin()` iff `n.level > 0 or identity.forestSlot() == null`. Control
  and non-slot roots stay pinned; forest slot roots pin iff they are interior (`level > 0`).
- **`src/meta/smo.zig`:** `smoReplace` sets
  `pinned = n.level > 0 or (t.forest_slot == null and is_root and parts.len == 1)`.
- **`src/meta/leaf_merge.zig`:** `smoRootCollapse` pins the surviving child iff
  `child.level > 0 or t.forest_slot == null`. `siblingOf`, `collapseRootChain`, and
  `smoRootCollapse` load through `t.getNode` instead of `cache.get` so any demand reload on a forest
  slot tree applies the slot frame screen and stamps `forest_slot`.

## Red → green & verification

- **Red:** `tree.zig` `"forest slot roots: level-0 leaf roots stay unpinned inside the node-cache
  budget …"` created the control tree plus 20 single-leaf forest slot trees on a 4-node budget and
  failed before the fix with `pinned_nodes`: expected `1`, found `21`.
- **Green:**
  - `tree.zig` test passes: `pinned_nodes == 1`, `cachedBytes() <= budget_bytes`, evicted slot roots
    demand-reload with `forestSlot()` stamped, compaction keeps the level-0 root unpinned,
    `KvTree.open` leaves level-0 slot roots unpinned (`evictAllClean` evicts them while keeping the
    control root), splitting to height 2 pins the level-1 interior (`pinned_nodes == 2`), and
    collapsing back to level 0 restores `pinned_nodes == 1`.
  - Targeted sweep: `fmt`, `meta.tree`, `meta.smo`, `meta.leaf_merge`, `meta.node_cache` (1m14s).
  - Full venue gate on `7.4.0-rc5-1-mainline-sqz-rc` (rebuilt `fuse.ko` abort-gap fix): **75/75
    steps, 3930/4160 passed (230 skipped), 31m21s**. In F7a (1 MiB budget), fill-time node-cache
    evictions rose from **19 → 48** as the cold single-leaf slot roots evicted inside the budget.
