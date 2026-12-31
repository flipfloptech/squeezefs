//! THE DATA PLANE of one mount (charter §6 end to end; §13 rung 4): what
//! a mounted data plane IS — per data volume an `nvme_dev.Device` with its
//! identity re-read through the opened device, a `block_alloc` allocator
//! seeded from the durable reference ledger, the router's placement table,
//! the reclaimer with its device targets; the staging ring and the NVMe
//! read tier under the FORMAT-declared cache paths (none declared ⇒ both
//! OFF, said loud at mount: every write ≤ `inline_max` stays inline and a
//! larger one goes striped); the transform state keyed from the mount's
//! key; the write path (`write_admit.WritePath`), the read path
//! (`read_path.ReadPath`), the warm ladder and `fsync` wired through the
//! seams the portable cores declared. Linux only (the devices).
//!
//! The plane is ALSO the filesystem's data face (`fuse/handler/kv_fs.zig`
//! is generic over it): the layout-record mutations stay in `kv_fs` (they
//! are KV transactions — portable, tested over the RAM store); the plane
//! supplies the block-level acts behind them — the striped write admission
//! per piece, the read of any layout kind, the own-block DMA of a promoted
//! image (`DmaProof`-minting, so a type flip cannot precede its bytes),
//! the terminal frees, the staging ring's `stage`/`release`, the fsync
//! legs, the `statfs` census — and three seams the cores bind to the KV:
//! the block-map AUTHORITY (`seams.MapSeam`: `merge` = ONE transaction,
//! `layout.publishLayout` with the `+ref`/`−ref` records of
//! `block_refs` in the SAME tx, under the per-ino layout lock), the read
//! path's `Meta`, and the read seam over the write side
//! (`write_side_view.Composite` adapted to `read_path.WriteSide`).
//!
//! Locks (charter §2): the plane's per-ino LAYOUT lock is level **(3.7)**
//! — BETWEEN the write side's (3.5) meta stripe and the 4a object locks
//! (`layout.LayoutLocks`; 0002 row 209): every block-map publish takes it
//! INSIDE the upload's stripe (`accumulate`/`device_overlay`/`writeback`
//! hold (3.5) around `MapSeam.merge`), the staged PROMOTION takes the
//! stripe first and the layout lock second (`layout.PublishLocks.
//! lockPromotion`; `pack.commitLocked` runs under both), and kv_fs takes it
//! BEFORE its 4a set. It serializes every layout-record read→stage→commit
//! of an ino: the merge, the crossing, the window merge, the sweep chunk,
//! the promotion — and kv_fs's TRUNCATE transactions (every layout kind)
//! and its tree-mapped CORPSE mark, which take it through the data face
//! (`Data.lockLayout`, from before the layout read until the commit
//! landed) so the tree-mapped head has ONE authority (0002 row 210).
//! kv_fs's write-routing transactions (inline / staged / promote-to-
//! striped) and the destroy rider run under the level-1 exclusive op guard
//! alone; the background promotion meets them only through the identity
//! re-check under both locks. A PARKING mutex (the commit parks), 4096
//! stripes at the 4a load factor. Never held across a terminal block free
//! (RES-1): every displaced binding is freed by the caller after its
//! transaction landed and its locks dropped.
//!
//! The block-map tree (charter §5.6; `data/kvmap.zig`): a merge that would
//! push the inline map past the record cap runs the CROSSING under the
//! per-ino layout lock — the ratchet (`BLOCK_MAP_TREE` stamped and
//! barriered before any record), the A1 residue diff, chunked record txs,
//! the FLIP as the last tx (the head Put with the typed arm that releases no
//! moved reference, plus the window's own `±ref`). A tree-mapped head's
//! merges ship ONLY their window (`kvmap.stageWindow`), reads resolve
//! through the window store, a shrink is size-flip-first with the cursor-
//! resumed sweep (synchronous below `chunk × 64` removed blocks, a meta-
//! lane job above; an unlinked corpse is destroyed by the terminal chunk),
//! and open sweeps are adopted at mount.
//!
//! What this wave does NOT do (recorded in `docs/evidence/rung-04-data-
//! plane.md`): a RAM layout cache (the map authority reads the KV record —
//! latch-free through the node cache, one decode per probe); the writeback
//! spill of parked blocks into the ring. The per-lane transform contexts
//! landed with rung 9 (`Xform`: a codec per executor lane, pooled scratches).

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;
const linux = std.os.linux;
const assert = std.debug.assert;

const counters = @import("../core/counters.zig");
const clock = @import("../core/clock.zig");
const derive = @import("../core/derive.zig");
const errors = @import("../core/errors.zig");
const knobs = @import("../core/knobs.zig");
const log = @import("../core/log.zig");
const budget = @import("../mem/budget.zig");
const exec = @import("../exec/exec.zig");
const lock_order = @import("../sync/lock_order.zig");
const taskset = @import("../sync/taskset.zig");
const nvme_dev = @import("../io/nvme_dev.zig");
// @anchor:ops_zcrx_plane — the zcrx read lane sits behind `Volumes.read_range` (charter §6.3).
const zcrx = @import("../ops/zcrx.zig");
const uring_fs = @import("../io/uring_fs.zig");
const meta_set = @import("../meta/meta_set.zig");
const key = @import("../meta/key.zig");
const record = @import("../meta/record.zig");
const tree = @import("../meta/tree.zig");
const tx_mod = @import("../meta/tx.zig");
const dlm = @import("../meta/dlm.zig");
const jc = @import("../meta/journal_core.zig");
const journal = @import("../meta/journal.zig");
const journal_tail = @import("../meta/journal_tail.zig");
const inos = @import("../meta/inos.zig");
const ino_witness = @import("../meta/ino_witness.zig");
const sym_moves = @import("../meta/sym/slots/moves.zig");
const route_table = @import("../meta/routing/route_table.zig");
const op_guard = @import("../fuse/handler/op_guard.zig");
const fsv = @import("../fuse/transport/filesystem_vtable.zig");
const transport_slot = @import("../fuse/transport/slot.zig");
const zc = @import("../fuse/transport/zc.zig");
const layout = @import("layout.zig");
const kvmap = @import("kvmap.zig");
const merge_scratch = @import("merge_scratch.zig");
const staging = @import("staging.zig");
const pack = @import("pack.zig");
const router = @import("router.zig");
const cross_slot = @import("sym_planes/cross_slot.zig");
const free_ship = @import("sym_planes/free_ship.zig");
const block_alloc = @import("block_alloc.zig");
const block_refs = @import("block_refs.zig");
const reclaim = @import("reclaim.zig");
const enospc = @import("enospc.zig");
const transform = @import("transform.zig");
const rekey = @import("../ops/defrag/rekey.zig");
const set_config = @import("set_config.zig");
const data_superblock = @import("data_superblock.zig");
const verbs = @import("../wire/verbs.zig");
const record_ship = @import("../meta/sym/xv/record_ship.zig");
const quota_types = @import("../meta/quota/types.zig");
const quota_qsd = @import("../meta/quota/qsd.zig");
const seams = @import("write_seams.zig");
const size_epoch = @import("size_epoch.zig");
const lease_epoch = @import("lease_epoch.zig");
const write_admit = @import("write_admit.zig");
const write_side_view = @import("write_side_view.zig");
const writeback = @import("writeback.zig");
const device_overlay = @import("device_overlay.zig");
const sole_owner_patch = @import("sole_owner_patch.zig");
const accumulate = @import("accumulate.zig");
const extent_overlay = @import("extent_overlay.zig");
const cov = @import("write_coverage.zig");
const fsync_mod = @import("fsync.zig");
const read_path = @import("read_path.zig");
const read_view = @import("read_view.zig");
const read_size_class = @import("read_size_class.zig");
const cache_mod = @import("../mem/cache.zig");
const sym_join = @import("../meta/sym/join.zig");
const guard_proc = @import("../meta/guard/proc.zig");
const purge = @import("purge.zig");
const warm_ladder = @import("warm_ladder.zig");
const admission = @import("admission.zig");
const prefetch = @import("prefetch.zig");
const hot_tier = @import("hot_tier.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("data/plane is Linux only (the devices); gate the import on builtin.os.tag");
}

/// The metadata store the plane binds to: the SET facade (charter §5.4 —
/// one or more members behind one store face; every record routes by key).
pub const KvBackend = meta_set.MetaSet;
pub const Mapping = layout.Mapping;
pub const Error = errors.Error;
pub const BlockKey = read_size_class.BlockKey;

// ---------------------------------------------------------------------------
// Constants with their reasons.
// ---------------------------------------------------------------------------

/// The write cache's floor: the ring must hold at least a few whole-block
/// entries or it is not a ring — 16 × the 4 MiB block; a percentage of RAM
/// below it is no cache and the mount runs cache-less, loud; above it, the
/// budget component's floor (what a Red shed leaves resident) and the
/// least the live bound derives to.
pub const WRITE_CACHE_FLOOR: u64 = 64 * derive.MiB;

/// THIS mount's staging owner (0003 §T.1, §BG): volume 0's appender
/// identity — the manager's `(node, home-volume index)` at appender 0, or
/// a joiner's `(node, mount-point slot)` at its appender id — on the set's
/// identity, with
/// this incarnation's pid and the MEMBER identity the mount presents on
/// the fabric (`member`: `staging.memberIdentity` of its host pair, 0 on a
/// local device). The member scope is `(mount slot, member)`.
fn stagingOwnerMarker(be: *KvBackend, member: u64) staging.Marker {
    const v0 = be.volumes[0];
    var node: u64 = undefined;
    var slot: u32 = undefined;
    var appender: u32 = undefined;
    if (v0.sym) |set| {
        node = set.identity.node_token;
        slot = set.identity.mount_slot;
        appender = manager_appender_id;
    } else if (v0.joined) |j| {
        node = j.identity.node_token;
        slot = j.identity.mount_slot;
        appender = j.appenderId();
    } else {
        node = sym_join.nodeToken(guard_proc.localIdentity());
        slot = 0;
        appender = manager_appender_id;
    }
    return .{ .set_uuid = be.setUuid(), .set_epoch = be.setEpoch(), .node_token = node, .mount_slot = slot, .member = member, .appender_id = appender, .owner_pid = @intCast(linux.getpid()) };
}

/// The manager's appender id (the format-time fixed ring's).
const manager_appender_id: u32 = @import("../meta/journal.zig").FIXED_RING_APPENDER;
/// The size-epoch stripe width (matching op-guard's width).
pub const SHAPE_STRIPES: usize = op_guard.INODE_GUARD_STRIPES;

// ---------------------------------------------------------------------------
// Stats.
// ---------------------------------------------------------------------------

pub const stats = struct {
    /// `data_volumes`: active data volumes bound.
    pub var data_volumes: counters.Gauge = .{};
    /// `data_staging_on`: 1 when the write cache is bound.
    pub var data_staging_on: counters.Gauge = .{};
    /// `write_cache_off_unsupervised`: 1 on a mount no supervisor holds a
    /// ring for — the write cache is off by law (charter §6.1, decision
    /// 0003 §BR.6).
    pub var write_cache_off_unsupervised: counters.Gauge = .{};
    /// `layout_map_merges`: ONE transaction per `MapSeam.merge`.
    pub var layout_map_merges: counters.ShardedCounter = .{};
    pub var layout_map_merge_blocks: counters.ShardedCounter = .{};
    pub var layout_map_merge_failures: counters.ShardedCounter = .{};
    /// The block-map COMMITS among them (`commitBlockMap`, the window publish):
    /// the class a FAILED volume logs once (`Volumes.admitsLine`).
    pub var layout_map_commit_failures: counters.ShardedCounter = .{};
    /// Inserts a STALE write-back unit (formed before a size-setting
    /// commit) presented at or past the ino's current EOF: dropped, never
    /// re-inserted, the layout size never raised (`MergeRequest.size_epoch`).
    pub var layout_map_merge_clipped_blocks: counters.ShardedCounter = .{};
    /// `layout_republishes`: the ONE mover's republish transactions.
    pub var layout_republishes: counters.ShardedCounter = .{};
    /// fallocate's map verbs (charter §6.6): `layout_map_punches` — inline
    /// maps republished without a punched range's entries;
    /// `layout_shifts` — COLLAPSE/INSERT re-indexings landed;
    /// `layout_shift_refusals` — shifts refused `Unsupported` (a
    /// tree-mapped head, a shift past the one-entry budget, a foreign-slot
    /// file): EOPNOTSUPP at the handler.
    pub var layout_map_punches: counters.ShardedCounter = .{};
    pub var layout_shifts: counters.ShardedCounter = .{};
    pub var layout_shift_refusals: counters.ShardedCounter = .{};
    /// `kvmap_resolve_failures`: a tree-mapped binding the read side could
    /// not resolve (a store error, an undecodable record) — answered as a
    /// miss to the caller, never a fabricated hole without this wire.
    pub var kvmap_resolve_failures: counters.Tripwire = .init("kvmap_resolve_failures");
    /// `kvmap_foreign_resolve_failures`: a foreign tree-mapped file's
    /// block-map window its holder's token could not serve (the channel,
    /// the lease, a redirect) — the block read as a hole.
    pub var kvmap_foreign_resolve_failures: counters.ShardedCounter = .{};
    /// `foreign_resolve_faults`: every foreign layout or block-map window
    /// the holder's token could not serve (the head's and the window's
    /// alike) — the ino's resolve-fault epoch bumped;
    /// `foreign_resolve_eio_reads`: reads that resolved under a moved epoch
    /// and answered EIO instead of the hole the seams returned.
    pub var foreign_resolve_faults: counters.ShardedCounter = .{};
    pub var foreign_resolve_eio_reads: counters.ShardedCounter = .{};
    /// `kvmap_sweep_spawn_refusals`: a background sweep the executor could
    /// not spawn (it resumes at the next mount from its durable cursor).
    pub var kvmap_sweep_spawn_refusals: counters.ShardedCounter = .{};
    /// `kvmap_head_put_unlocked`: a tree-mapped head Put staged by a
    /// context not holding the (3.7) layout lock (debug builds; must stay
    /// 0 — the head's ONE authority, 0002 row 210).
    pub var kvmap_head_put_unlocked: counters.Tripwire = .init("kvmap_head_put_unlocked");
    /// `layout_map_merge_displaced_overflow`: an inline-map fold displaced
    /// more bindings than `MergeOutcome` holds (the excess would never be
    /// freed). A fold displaces at most one binding per insert and a merge
    /// carries at most `max_displaced` inserts — must stay 0.
    pub var layout_map_merge_displaced_overflow: counters.Tripwire = .init("layout_map_merge_displaced_overflow");
    /// The promotion dispatch at dismount / pressure / fsync.
    pub var promotions_run: counters.ShardedCounter = .{};
    pub var promotions_stale: counters.ShardedCounter = .{};
    pub var promotions_failed: counters.ShardedCounter = .{};
    /// A promotion the store refused its block (`Promoted.no_space`): apart
    /// from `promotions_failed`, the resource declines — the full-store
    /// episode's count.
    pub var promotions_enospc: counters.ShardedCounter = .{};
    /// A promotion whose picked volume had no block retried on another
    /// volume with supply in sight (`promoteLocked`'s one retry).
    pub var promotions_replaced: counters.ShardedCounter = .{};
    /// `promotions_inline_fallbacks`: a payload that fits inline whose
    /// tenant the store had no block for, promoted into its record instead
    /// (decision 0003 §CD) — no ENOSPC owed, no full-store episode closed.
    pub var promotions_inline_fallbacks: counters.ShardedCounter = .{};
    /// `promotions_restaged`: a promotion handed its key by a census found
    /// the record re-staged by a newer write before it held the locks, and
    /// promoted the CURRENT resident (`promoteUnder`).
    pub var promotions_restaged: counters.ShardedCounter = .{};
    /// The write cache's recall (charter §6.1 "coherence"): a foreign
    /// reader's grant ask promoted this mount's residents of the ino
    /// (`recall_promotions`), or found them unpromotable — the reader then
    /// reads zeros, counted on its side (`recall_promotion_failures`).
    pub var recall_promotions: counters.ShardedCounter = .{};
    pub var recall_promotion_failures: counters.ShardedCounter = .{};
    /// Own-block images landed for a layout promotion (staged/inline → striped).
    pub var own_block_dmas: counters.ShardedCounter = .{};
    pub var own_block_dma_bytes: counters.ShardedCounter = .{};
    /// The promotion arms' data barrier (DUR-1, `promotion_barriers`):
    /// `promotion_barriers` — barrier requests between a promotion's DMA
    /// and its publish; `promotion_barriers_coalesced` — the requests a
    /// flush another promotion led answered (flushes issued = requests −
    /// coalesced); `promotion_barrier_write_through_skips` — a write-through
    /// volume owes none.
    pub var promotion_barriers: counters.ShardedCounter = .{};
    /// The staged fast path's point cache (`stagedPoint`): hits served
    /// without a lookup, misses that went to the read view and the store.
    pub var staged_point_hits: counters.ShardedCounter = .{};
    pub var staged_point_misses: counters.ShardedCounter = .{};
    pub var promotion_barriers_coalesced: counters.ShardedCounter = .{};
    pub var promotion_barrier_write_through_skips: counters.ShardedCounter = .{};
    /// Direct stores of a held slot (`WRITE_FIXED(device ← slot)`) through
    /// the seam, and their bytes (held-store bytes: every one a byte no
    /// daemon pass touched).
    pub var held_stores: counters.ShardedCounter = .{};
    pub var held_store_bytes: counters.ShardedCounter = .{};
    pub var held_store_failures: counters.ShardedCounter = .{};
    /// Hold gate verdicts on the queue thread; `hold_gate_overlay_admits`
    /// is the overlay class's share of the admits (the rest W1's).
    pub var hold_gate_admits: counters.ShardedCounter = .{};
    pub var hold_gate_overlay_admits: counters.ShardedCounter = .{};
    pub var hold_gate_declines: counters.ShardedCounter = .{};
    /// Prefetch / ceremony fibers spawned on the home lanes.
    pub var prefetch_fibers: counters.ShardedCounter = .{};
    pub var prefetch_fiber_refusals: counters.ShardedCounter = .{};
    pub var hold_ceremony_fibers: counters.ShardedCounter = .{};
    /// Terminal frees handed to the reclaimer by the filesystem.
    pub var bindings_freed: counters.ShardedCounter = .{};
    /// A released binding freed with no in-flight registration (decision
    /// 0003 §AH.1: every release site holds its blocks from before its
    /// commit until after their frees; must stay 0).
    pub var release_free_unheld: counters.Tripwire = .init("release_free_unheld");
    /// The mount-time C8 oracle's verdict (0 = clean).
    pub var block_refs_drift_rows: counters.Gauge = .{};
    /// Device reads the plane bounced for an unaligned window.
    pub var device_read_bounces: counters.ShardedCounter = .{};
    /// The device-read ledger's TOTAL at the plane's one read choke point
    /// (decision 0003 §K): every byte a data device DMA'd for any purpose,
    /// bounce padding included. Closure: `data_device_read_bytes ≡ Σ
    /// read_path.read_dma_* + write_side_read_dma_bytes +
    /// compose_read_dma_bytes + pack_read_dma_bytes`.
    pub var data_device_read_bytes: counters.ShardedCounter = .{};
    /// Device bytes the WRITE side read through its seam (overlay serves
    /// and gap seeds, the fold/flush/spill seed images, the epoch's old
    /// image) — grain-rounded.
    pub var write_side_read_dma_bytes: counters.ShardedCounter = .{};
    /// Device bytes the read seam's COMPOSITION read behind a READ: a
    /// partial's gaps from the base, a redirect's shadow window —
    /// ranged, never the whole seed block.
    pub var compose_read_dma_bytes: counters.ShardedCounter = .{};
    /// Device bytes the pack's own read seam moved (tenant copies).
    pub var pack_read_dma_bytes: counters.ShardedCounter = .{};
    /// A device read on a volume tag no mounted volume carries (must stay 0).
    pub var unresolved_volume: counters.Tripwire = .init("data_unresolved_volume");
    /// A foreign-slot file's block-map merge SHIPPED to its holder as one
    /// layout publish (charter §5.5), and the kvmap shapes refused on a
    /// foreign file (a tree-mapped head / a crossing: the records are the
    /// holder's slot tree's — write a PB-class file from its holder).
    pub var layout_map_merges_shipped: counters.ShardedCounter = .{};
    pub var foreign_publish_kvmap_refusals: counters.ShardedCounter = .{};
    /// Shipped publishes served here: the record and its refs staged
    /// through the plane's face.
    pub var layout_publishes_served: counters.ShardedCounter = .{};
};

pub fn writeStatsJson(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("{");
    inline for (.{ "data_volumes", "data_staging_on", "write_cache_off_unsupervised", "block_refs_drift_rows" }) |name| {
        try w.print("\"{s}\":{d},", .{ name, @field(stats, name).load() });
    }
    inline for (.{ "layout_map_merges", "layout_map_merge_blocks", "layout_map_merge_failures", "layout_map_commit_failures", "layout_map_merge_clipped_blocks", "layout_map_merges_shipped", "foreign_publish_kvmap_refusals", "layout_publishes_served", "layout_map_punches", "layout_shifts", "layout_shift_refusals", "kvmap_sweep_spawn_refusals", "kvmap_foreign_resolve_failures", "foreign_resolve_faults", "foreign_resolve_eio_reads", "promotions_run", "promotions_stale", "promotions_failed", "promotions_enospc", "promotions_replaced", "promotions_inline_fallbacks", "promotions_restaged", "recall_promotions", "recall_promotion_failures", "own_block_dmas", "own_block_dma_bytes", "promotion_barriers", "staged_point_hits", "staged_point_misses", "promotion_barriers_coalesced", "promotion_barrier_write_through_skips", "held_stores", "held_store_bytes", "held_store_failures", "hold_gate_admits", "hold_gate_overlay_admits", "hold_gate_declines", "prefetch_fibers", "prefetch_fiber_refusals", "hold_ceremony_fibers", "bindings_freed", "device_read_bounces", "data_device_read_bytes", "write_side_read_dma_bytes", "compose_read_dma_bytes", "pack_read_dma_bytes" }) |name| {
        try w.print("\"{s}\":{d},", .{ name, @field(stats, name).load() });
    }
    try w.print("\"data_unresolved_volume\":{d},\"kvmap_resolve_failures\":{d},\"kvmap_head_put_unlocked\":{d},\"release_free_unheld\":{d},\"layout_map_merge_displaced_overflow\":{d}}}", .{ counters.tripwireCount("data_unresolved_volume"), counters.tripwireCount("kvmap_resolve_failures"), counters.tripwireCount("kvmap_head_put_unlocked"), counters.tripwireCount("release_free_unheld"), counters.tripwireCount("layout_map_merge_displaced_overflow") });
}

// ---------------------------------------------------------------------------
// The plane.
// ---------------------------------------------------------------------------

/// The held-slot store face the session installs once it is armed.
pub const HeldStoreFace = struct {
    ctx: *anyopaque,
    store: *const fn (ctx: *anyopaque, src: transport_slot.HeldSource, fd: linux.fd_t, off: u64, io: Io) transport_slot.ExtractError!void,
    extract: ?*const fn (ctx: *anyopaque, src: transport_slot.HeldSource, io: Io) transport_slot.ExtractError![]const u8 = null,
};

const Staging = struct {
    /// The write cache's memfd (every supervised mount, sized by
    /// `SQUEEZEFS_WRITE_CACHE_PCT`), the member's claim held for its life
    /// (0003 §T.1).
    ram: staging.Ring.Ram,
    /// The marker the bind stamped.
    marker: staging.Marker,
    seg: staging.Segment,
    pool: staging.Pool,
    /// The ONE cache core over the ring (`mem/cache.zig`,
    /// `Cache(Resident, PromoteSink)`): the recency order, the bound, the
    /// LRU eviction that promotes.
    sink: staging.PromoteSink,
    cache: *staging.WriteCache,
    /// The knob's percentage: the core's bound is re-derived from it over
    /// the LIVE budget at every sampler tick (`rederiveWriteCache`), capped
    /// by the memfd's capacity.
    pct: u64,
    /// The bound at the mount (the memfd's capacity: the knob over the
    /// budget the mount resolved); the live bound never exceeds it.
    bound: u64,
    /// `SQUEEZEFS_TEST_SYNCFS_KEEPS_STAGED`: a syncfs leaves the residents
    /// resident (the member-scope row's hold against a host-wide sync).
    syncfs_keeps: bool,
    /// A sweep task is spawned or running (`sweepRing`): one at a time.
    sweep_armed: Atomic(bool) = .init(false),
    /// A drain task (`evictUntil` through the promote sink) is spawned or
    /// running: one at a time.
    drain_armed: Atomic(bool) = .init(false),
    /// The budget's pending shed target (`shedWriteCache`): the drain
    /// evicts to the lower of it and the low water, then resets it. A shed
    /// is ONE pass — the bound stays the knob's, so the cache refills once
    /// the pressure recedes (the first cut lowered the bound to the target
    /// for the mount's life: one Red tick under the gate's shared cage
    /// collapsed every write cache to one record).
    shed_target: Atomic(u64) = .init(std.math.maxInt(u64)),
};

/// The transformed set's state (decision 0003 §K10): the immutable
/// transform, one codec per executor lane (a decode on any lane takes a
/// codec with no lock), and the stored-image scratches the plane's own
/// transforms hold across their DMAs (`transformWrite` → the own-block /
/// pack DMA; `readMappingImage`'s decode destination).
const Xform = struct {
    t: transform.Transform,
    crypto: ?*transform.CryptoState,
    codecs: transform.CodecPool,
    scratches: transform.ScratchPool,
};

pub const Space = struct { total_bytes: u64, free_bytes: u64 };

pub const Options = struct {
    env: *const std.process.Environ.Map,
    facts: derive.Facts,
    budget_bytes: u64,
    /// The write cache's bytes (`cache.resolveBound` of
    /// `SQUEEZEFS_WRITE_CACHE_PCT`: the staging ring's RAM capacity); 0 =
    /// no write cache — a verb's plane, or the operator's
    /// `SQUEEZEFS_WRITE_CACHE_PCT=0`.
    write_cache_bytes: u64 = 0,
    /// The member identity the mount presents on the fabric
    /// (`staging.memberIdentity` of its host pair; 0 on a local device):
    /// with the mount slot, the write cache's member scope (0003 §BG) — a
    /// second identity on this host that preempts a stopped holder binds
    /// its own ring beside the holder's.
    member_identity: u64 = 0,
    /// The volume key (an encrypted set); zeroized by the caller after.
    derived_key: ?transform.DerivedKey,
    /// An open rotation window's NEXT key (`set_config.next_key`): new
    /// writes wrap under it, the primary becomes the unwrap-only arm.
    derived_next: ?transform.DerivedKey = null,
    /// The level-1 guard table the warm ladder try-locks.
    guards: *op_guard.Table,
    /// A MOUNT's plane (null: a verb's — fsck, a tool — which judges the
    /// device alone). `unsupervised`: no supervisor would hold this
    /// mount's ring across a crash, so the write cache is off by law
    /// (charter §6.1, decision 0003 §BR.6). A mount without a write cache
    /// still meets this member's ring if a supervisor holds one from a
    /// crashed predecessor: it refuses to open rather than serve those
    /// residents' files without them.
    mount: ?struct { unsupervised: bool } = null,
    /// The data fence's re-admission at a refused write (decision 0003
    /// §DL), on every device from its open — before the write cache's
    /// recovery, the reclaimer and the sweeps write.
    readmit: ?nvme_dev.ReadmitSource = null,
};

pub const OpenError = error{ OutOfMemory, DeviceRefused, IdentityMismatch, Io, StagingRefused, StagingOwnerLive, StagingForeignOwner, StagingHeldForSuccessor, TransformRefused, ReclaimRefused, InlineMaxAboveFormatBound };

/// The resolve-fault table's rows (`DataPlane.resolve_faults`): 256 × 8 B;
/// a fault is a holder the token could not reach, so a collision is an op
/// in flight on another ino of the row answering one retryable EIO.
const RESOLVE_FAULT_ROWS: usize = 256;

pub const DataPlane = struct {
    /// The (3.7) guard kv_fs holds across a truncate / corpse transaction.
    pub const LayoutGuard = layout.LayoutLocks.Guard;

    /// The own-block act's result: the whole-block mapping and the proof
    /// the layout publish consumes.
    pub const OwnBlock = struct {
        mapping: Mapping,
        proof: layout.DmaProof,
        alloc: *block_alloc.BlockAllocator,
        idx: u64,
    };

    gpa: Allocator,
    io: Io,
    sqz: *exec.SqzIo,
    backend: *KvBackend,
    env: *const std.process.Environ.Map,
    block_size: u64,
    chunk: u64,
    inline_max: u64,
    geo: layout.Geometry,
    name_key: *const key.NameKey,
    passthrough: bool,
    vols: seams.Volumes = .{},
    devs: [router.MAX_VOLUMES]?*nvme_dev.Device = @splat(null),
    /// The data fence's re-admission at a refused write (decision 0003
    /// §DL), given to every device the plane opens (`Options.readmit`).
    readmit: ?nvme_dev.ReadmitSource = null,
    /// The zcrx read lane (charter §6.3): the funnel the read path's volume
    /// seam runs through, the per-volume sessions, the NIC registry.
    zcrx_funnel: zcrx.funnel.Funnel = .{},
    zcrx_decorated: zcrx.funnel.Decorated = undefined,
    zcrx_bound: [router.MAX_VOLUMES]?*zcrx.arm.Bound = @splat(null),
    zcrx_registry: zcrx.steering.Registry,
    rt: router.Router,
    reclaimer: *reclaim.Reclaimer,
    reclaim_free: seams.ReclaimFree,
    /// The reclaimer's durability gate's ONE sealed slot: per metadata
    /// member, the mark its sealed frees wait to see durable (charter §6.2;
    /// written and read under the reclaimer's hold lock only).
    durable_marks: []u64 = &.{},
    /// Levels (3.5) and (3.7) with the promotion's order (module doc).
    locks: layout.PublishLocks = .{},
    /// The promotion arms' data barrier per volume (`fsync.BarrierCoalescer`,
    /// DUR-1: the DMA'd block flushed BEFORE the layout naming it publishes;
    /// concurrent promotions on a volume ride one flush).
    promotion_barriers: [router.MAX_VOLUMES]fsync_mod.BarrierCoalescer = @splat(.{}),
    /// The block-map publish's pooled working set (`merge_scratch`): the
    /// record, the fold and the tx's arena of one merge, never the heap.
    publish_scratch: merge_scratch.Pool,
    stage: ?Staging = null,
    xform: ?Xform = null,
    packer: ?pack.Packer = null,
    /// True once another member is present on this set (joiner from mount,
    /// manager once the first peer joins): switches packed promotions from
    /// solo single-scope packing (`scope = 0`) to KD-SYM-8 per-slot scoping.
    peered: Atomic(bool) = .init(false),
    wp: *write_admit.WritePath,
    rp: *read_path.ReadPath,
    ladder: warm_ladder.WarmLadder,
    held_store: ?HeldStoreFace = null,
    /// Prefetch / ceremony fibers on the home lanes; awaited at close.
    lane_group: Io.Group = .init,
    /// Promotion tasks (the pressure hook) on the meta pool.
    tasks: taskset.TaskSet = .init,
    /// The per-ino read view (`read_view.zig`): what an op needs of an
    /// inode's metadata without a KV lookup, staled by the ino witness.
    view: read_view.Table,
    /// The per-ino size epochs (`size_epoch.SizeEpochs`): bumped by every
    /// size-setting commit (`noteSizeSet`), read at a write's landing
    /// (`write_admit.Outcome.size_epoch`) and a write-back unit's formation,
    /// judged at the raise (`sizeSetSince`, the merge's stale rule).
    size_epochs: size_epoch.SizeEpochs,
    file_id_seq: Atomic(u64),
    refs_store: block_refs.RefStore,
    /// The references of the slot trees other processes hold, one token a
    /// slot (the holder's; empty on a member).
    cross: cross_slot.Tokens,
    scope: u64,
    /// `writeCacheAdmits`'s refusal episode: set by a refusal (the first one
    /// logs the arithmetic), cleared by the next admission — one line per
    /// episode, never a line per refused write under a storm.
    claim_refusal_open: Atomic(bool) = .init(false),
    /// The block-map tree: record ops per crossing / sweep tx (the one
    /// lever), the read side's window store, the sweep jobs in flight (the
    /// submission dedup) and their group, the stop latch `close` sets.
    kvmap_chunk: u32,
    windows: kvmap.WindowCache,
    sweeps_lock: jc.SpinLock = .{},
    sweeps: std.AutoHashMapUnmanaged(u64, void) = .empty,
    sweep_group: Io.Group = .init,
    sweeps_stop: Atomic(bool) = .init(false),
    meta_rr: Atomic(u64) = .init(0),
    /// `SQUEEZEFS_TEST_KVMAP_CROSSING_KILL_AFTER` (0 = inert).
    crossing_kill_after: u32,
    /// `SQUEEZEFS_TEST_OWN_BLOCK_POISON`.
    test_own_block_poison: bool,
    /// `SQUEEZEFS_TEST_FOREIGN_MAP_FAIL`: every foreign block-map window
    /// resolve fails (`kvmapLookup`).
    test_foreign_map_fail: bool,
    /// `SQUEEZEFS_TEST_PROMOTION_HOLD`: the FIFO the mount's first promotion
    /// parks on before its locks (null = no hold); `promotion_held` once it did.
    test_promotion_hold: ?[]const u8,
    promotion_held: Atomic(bool) = .init(false),
    /// `SQUEEZEFS_TEST_RING_RELEASE_HOLD`: the FIFO the mount's first ring
    /// release off a committed publish parks on (`releaseStaged`).
    test_release_hold: ?[]const u8,
    release_held: Atomic(bool) = .init(false),
    /// The full-store episode at the promotion primitive (one line per
    /// episode, `promoteUnder`).
    store_full: enospc.FullStoreEpisode = .{},
    /// The token divert's layout face (bound by the daemon once the wire
    /// plane is up; null = a flat mount: every slot local).
    foreign_layout: ?ForeignLayout = null,
    /// THE RESOLVE-FAULT EPOCHS (the binding resolver's error channel): a
    /// row per ino hash, bumped by every foreign layout or block-map window
    /// the holder's token could not serve (`noteResolveFault`). The seams
    /// return such a binding as null — a HOLE — so the read (`read`) and
    /// the write's admission (`MapSeam.resolveFault`) that resolved while
    /// their row moved answer EIO, never zeros: a member read a holder's
    /// unservable block map as zeros, and a write seeded its block from the
    /// fabricated hole. A colliding ino's fault in flight costs an EIO the
    /// caller retries (faults are a holder unreachable: rare).
    resolve_faults: [RESOLVE_FAULT_ROWS]Atomic(u64) = @splat(.init(0)),
    /// The foreign-slot layout PUBLISH's ship (charter §5.5 "Record-level
    /// mutations of a foreign-slot file — the layout publish"): bound with
    /// the layout face; null = a merge on a foreign record is refused.
    foreign_publish: ?ForeignPublish = null,
    /// Conditional block-delta merge ship (`merge_blocks`, verb `0x0308`):
    /// replaces whole-layout overwrite for foreign `mapMerge` so concurrent
    /// writers on disjoint blocks and > 5.2 GiB `kvmap` files merge cleanly
    /// at the holder, and same-block sub-block races return `conflict`.
    foreign_merge: ?ForeignMerge = null,
    /// A joined mount's: the holder counts what a clone is about to share.
    share: ?ShareSeam = null,
    /// Per-ino in-place write epoch (bumped SeqCst on W1/publish once any
    /// remote peer has requested a token grant; `shared_write_model`).
    write_epochs: [RESOLVE_FAULT_ROWS]Atomic(u64) = @splat(.init(0)),
    /// Flipped true (SeqCst) on the first token grant page read; stays false
    /// on solo mounts so single-node W1 pays zero atomic RMWs.
    remote_peers_seen: Atomic(bool) = .init(false),
    /// Per-ino foreign block-conflict epoch (bumped when `merge_blocks`
    /// answers `conflict`; observed by `KvFs.writeStriped` to fall back to
    /// holder-serialized `ship_write`).
    conflict_epochs: [RESOLVE_FAULT_ROWS]Atomic(u64) = @splat(.init(0)),
    /// Per-(ino, block) highest byte offset already zero-covered by a foreign
    /// `merge_blocks` whose `shipSizeClaim` has not yet landed at this holder
    /// (cleared for `ino` on `noteSizeSet` / truncate). Prevents a holder
    /// extending write's `zeroExtension` from overwriting freshly merged
    /// foreign bytes with zeros in the window before `shipSizeClaim`.
    foreign_reach_lock: jc.SpinLock = .{},
    foreign_reach: [FOREIGN_REACH_SLOTS]ForeignReachRow = @splat(.{}),
    /// The filesystem's parked size claims (decision 0003 §AL.5): an
    /// extending write's size is readable before it is durable, so the
    /// plane's reads and its write side fold it as the attr replies do.
    claims: ?ClaimSource = null,
    /// Bound `Qsd` for striped hole-write quota custody, kind-10 staging, and
    /// credit/settlement on `mapMerge` / `mapPunch` / `mapShift` / sweeps.
    qsd: Atomic(?*quota_qsd.Qsd) = .init(null),
    custody_quota_lock: jc.SpinLock = .{},
    custody_quota: std.AutoHashMapUnmanaged(CustodyQuotaKey, CustodyQuotaEntry) = .empty,
    /// `dismount` ran (once; `close` runs it if nobody did).
    dismounted: bool = false,

    const FOREIGN_REACH_SLOTS: usize = RESOLVE_FAULT_ROWS;
    const ForeignReachRow = struct {
        ino: u64 = 0,
        block: u32 = 0,
        reach: u64 = 0,
    };

    const CustodyQuotaKey = struct { ino: u64, block: u32 };
    const CustodyQuotaEntry = struct {
        res: quota_qsd.QuotaReservation,
        active_writers: u32 = 0,
    };

    /// Bind (or, with null, unbind BEFORE `WirePlane.stop()`) the mount's `Qsd`.
    pub fn bindQsd(self: *DataPlane, q: ?*quota_qsd.Qsd) void {
        if (q == null) self.releaseAllCustodyQuota();
        self.qsd.store(q, .release);
    }

    /// Reserve `block_size` once per currently-unmapped hole block in
    /// `[first_blk, last_blk]` BEFORE taking write-path/layout locks.
    /// Already-bound blocks (W1 / overwrites) and blocks already reserved in
    /// `custody_quota` pay zero quota RPCs.
    pub fn reserveHoleBlocks(
        self: *DataPlane,
        ino: u64,
        triplet: quota_types.QuotaTriplet,
        caller_uid: u32,
        first_blk: u32,
        last_blk: u32,
    ) (Error || error{QuotaExceeded})!void {
        const q = self.qsd.load(.acquire) orelse return;
        if (!q.anyEnforced()) return;
        if (first_blk > last_blk) return;

        var stack_blks: [64]u32 = undefined;
        var stack_n: usize = 0;
        var extra_blks: std.ArrayList(u32) = .empty;
        defer extra_blks.deinit(self.gpa);
        errdefer {
            for (stack_blks[0..stack_n]) |b| self.abortOneHoleWriter(ino, b);
            for (extra_blks.items) |b| self.abortOneHoleWriter(ino, b);
        }

        var b: u64 = first_blk;
        while (b <= last_blk) : (b += 1) {
            const blk: u32 = @intCast(b);
            if (self.boundAt(ino, blk) != .hole) continue;

            self.custody_quota_lock.lock();
            if (self.custody_quota.getPtr(.{ .ino = ino, .block = blk })) |entry| {
                entry.active_writers += 1;
                self.custody_quota_lock.unlock();
            } else {
                self.custody_quota_lock.unlock();
                // Reserve strictly outside any spinlock or data-plane lock (lock-order law).
                var res = q.reserve(triplet, caller_uid, self.block_size, 0) catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.QuotaExceeded,
                };
                self.custody_quota_lock.lock();
                const gop = self.custody_quota.getOrPut(self.gpa, .{ .ino = ino, .block = blk }) catch {
                    self.custody_quota_lock.unlock();
                    res.release();
                    return error.OutOfMemory;
                };
                if (gop.found_existing) {
                    gop.value_ptr.active_writers += 1;
                    self.custody_quota_lock.unlock();
                    res.release();
                } else {
                    gop.value_ptr.* = .{ .res = res, .active_writers = 1 };
                    self.custody_quota_lock.unlock();
                }
            }

            if (stack_n < stack_blks.len) {
                stack_blks[stack_n] = blk;
                stack_n += 1;
            } else {
                try extra_blks.append(self.gpa, blk);
            }
        }
    }

    /// Decrement `active_writers` after `write` / `reserveBlocks` succeeded;
    /// parked blocks keep their `custody_quota` entry until `mapMerge` or discard.
    pub fn commitHoleWriters(self: *DataPlane, ino: u64, first_blk: u32, last_blk: u32) void {
        if (self.qsd.load(.acquire) == null or first_blk > last_blk) return;
        self.custody_quota_lock.lock();
        defer self.custody_quota_lock.unlock();
        if (self.custody_quota.count() == 0) return;
        var b: u64 = first_blk;
        while (b <= last_blk) : (b += 1) {
            if (self.custody_quota.getPtr(.{ .ino = ino, .block = @intCast(b) })) |entry| {
                entry.active_writers -|= 1;
            }
        }
    }

    /// Roll back `active_writers` after a failed `write` / `reserveBlocks`,
    /// releasing any `(ino, blk)` entry that has no other writer and no parked custody.
    pub fn abortHoleWriters(self: *DataPlane, ino: u64, first_blk: u32, last_blk: u32) void {
        if (self.qsd.load(.acquire) == null or first_blk > last_blk) return;
        var b: u64 = first_blk;
        while (b <= last_blk) : (b += 1) {
            self.abortOneHoleWriter(ino, @intCast(b));
        }
    }

    fn abortOneHoleWriter(self: *DataPlane, ino: u64, blk: u32) void {
        const has_cust = self.wp.hasBlockCustody(ino, blk);
        var to_release: ?quota_qsd.QuotaReservation = null;
        self.custody_quota_lock.lock();
        if (self.custody_quota.getPtr(.{ .ino = ino, .block = blk })) |entry| {
            entry.active_writers -|= 1;
            if (entry.active_writers == 0 and !has_cust) {
                if (self.custody_quota.fetchRemove(.{ .ino = ino, .block = blk })) |kv| {
                    to_release = kv.value.res;
                }
            }
        }
        self.custody_quota_lock.unlock();
        if (to_release) |*r| r.release();
    }

    fn popCustodyQuota(self: *DataPlane, ino: u64, blk: u32) ?quota_qsd.QuotaReservation {
        self.custody_quota_lock.lock();
        defer self.custody_quota_lock.unlock();
        if (self.custody_quota.count() == 0) return null;
        if (self.custody_quota.fetchRemove(.{ .ino = ino, .block = blk })) |kv| return kv.value.res;
        return null;
    }

    /// Release un-merged `custody_quota` entries for `ino` (unconditionally on
    /// `discardAtDestroy`, or only dropped entries when `only_unparked` is true).
    pub fn releaseCustodyQuota(self: *DataPlane, ino: u64, only_unparked: bool) void {
        var to_release: std.ArrayList(quota_qsd.QuotaReservation) = .empty;
        defer to_release.deinit(self.gpa);
        var keys_to_rm: std.ArrayList(CustodyQuotaKey) = .empty;
        defer keys_to_rm.deinit(self.gpa);

        self.custody_quota_lock.lock();
        if (self.custody_quota.count() != 0) {
            var it = self.custody_quota.iterator();
            while (it.next()) |e| {
                if (e.key_ptr.ino != ino) continue;
                if (only_unparked and (e.value_ptr.active_writers != 0 or self.wp.hasBlockCustody(ino, e.key_ptr.block))) continue;
                keys_to_rm.append(self.gpa, e.key_ptr.*) catch break;
            }
            for (keys_to_rm.items) |k| {
                if (self.custody_quota.fetchRemove(k)) |kv| {
                    to_release.append(self.gpa, kv.value.res) catch {
                        var r = kv.value.res;
                        r.release();
                    };
                }
            }
        }
        self.custody_quota_lock.unlock();

        for (to_release.items) |*r| r.release();
    }

    fn releaseAllCustodyQuota(self: *DataPlane) void {
        var to_release: std.ArrayList(quota_qsd.QuotaReservation) = .empty;
        defer to_release.deinit(self.gpa);
        self.custody_quota_lock.lock();
        var it = self.custody_quota.valueIterator();
        while (it.next()) |v| {
            to_release.append(self.gpa, v.res) catch {
                var r = v.res;
                r.release();
            };
        }
        self.custody_quota.clearRetainingCapacity();
        self.custody_quota_lock.unlock();
        for (to_release.items) |*r| r.release();
    }

    fn settleMergedBlocks(
        self: *DataPlane,
        ino: u64,
        triplet: ?quota_types.QuotaTriplet,
        inserts: []const seams.MapInsert,
        added_blocks: u64,
        host_res: ?*quota_qsd.QuotaReservation,
    ) void {
        const q = self.qsd.load(.acquire) orelse return;
        const added_bytes = added_blocks * self.block_size;
        if (host_res) |hr| {
            hr.finishActual(added_bytes, 0);
            return;
        }
        var remaining: u64 = added_blocks;
        for (inserts) |ins| {
            if (self.popCustodyQuota(ino, ins.block)) |res_val| {
                var res = res_val;
                if (remaining > 0) {
                    res.finishActual(self.block_size, 0);
                    remaining -= 1;
                } else {
                    res.release();
                }
            }
        }
        if (remaining > 0 and q.anyEnforced()) {
            if (triplet) |trip| {
                q.recordBypassDebit(trip, remaining * self.block_size, 0) catch {};
            }
        }
    }

    fn inodeTriplet(self: *DataPlane, ino: u64) ?quota_types.QuotaTriplet {
        const Getter = struct {
            fn of(_: void, bytes: []const u8) ?quota_types.QuotaTriplet {
                const v = record.InodeValue.decode(bytes) catch return null;
                return .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
            }
        };
        return (self.backend.lookupView(self.gpa, key.TREE_INODES, &key.inodeKey(ino), ?quota_types.QuotaTriplet, {}, Getter.of) catch return null) orelse null;
    }

    /// A foreign-slot layout record through the holder's token.
    pub const ForeignLayout = struct {
        ctx: *anyopaque,
        lookup: *const fn (ctx: *anyopaque, gpa: Allocator, ino: u64) Error!Verdict,
        /// A foreign tree-mapped file's record resolving `block`, off its
        /// holder's token (the map window: `token_cache.Entry.map`) — never
        /// off this mount's view of the holder's tree, which it does not
        /// maintain (a joiner read 32 MiB of zeros off it).
        mapRecord: *const fn (ctx: *anyopaque, gpa: Allocator, ino: u64, block: u32) Error!MapVerdict,
        /// Zero-alloc read of the cached token entry's `write_epoch` for `ino`
        /// (0 if not foreign or not cached).
        writeEpoch: ?*const fn (ctx: *anyopaque, ino: u64) u64 = null,
        /// Zero-alloc check of whether `ino`'s slot is currently foreign
        /// (another appender's lease), by the resolver's slot table alone.
        isForeign: ?*const fn (ctx: *anyopaque, ino: u64) bool = null,

        pub const MapVerdict = union(enum) {
            /// This mount's slot: read the tree.
            local,
            /// No record resolves the block.
            hole,
            /// The record (its value owned by `gpa`).
            record: struct { index: u32, value: []u8 },
        };

        pub const Verdict = union(enum) {
            /// This mount's slot: read the store.
            local,
            /// Gone at its holder.
            gone,
            /// The token page: the inode's size, its record flags and the
            /// carried `layout` xattr's value when one is held (owned by
            /// `gpa`).
            foreign: struct { size: u64, flags: u32 = 0, write_epoch: u64 = 0, layout: ?[]u8 },
        };
    };

    /// Bind (or, with null, unbind BEFORE the seam's owner goes) the
    /// foreign-layout face; the dismount pass (`dismount`) reads layouts
    /// through it when bound.
    pub fn bindForeignLayout(self: *DataPlane, f: ?ForeignLayout) void {
        self.foreign_layout = f;
    }

    /// Bind (or, with null, unbind BEFORE the filesystem goes) the corpse
    /// gather as the reclaimer's upstream supply (`reclaim.Reclaimer.
    /// Upstream`, decision 0003 §CR).
    pub fn bindCorpseSupply(self: *DataPlane, u: ?*const reclaim.Reclaimer.Upstream) void {
        self.reclaimer.bindUpstream(u);
    }

    /// The token recall's data-plane half (`wire_plane.RecallSink`; spec
    /// `sym_tokens_intents_striping.md` §1.7 step 2): the recalled
    /// object's carried `layout` value (the raw layout, as the token
    /// carries it) — every block key it names leaves the read tiers through
    /// the ONE purge; a block-map tree head names its keys elsewhere, so
    /// the keys are the ones the entry's map window resolves (`map`: every
    /// binding this mount resolved under the entry — none when it resolved
    /// none). Null when the value does not decode: the caller runs the
    /// census.
    pub fn recallPurgeLayout(self: *DataPlane, value: []const u8, map: []const record.MapRecordView) ?u32 {
        const l = layout.Layout.decode(value, self.geo) catch return null;
        if (!l.isKvmap()) return self.rp.purgeRecalledLayout(&l);
        var n: u32 = 0;
        for (map) |m| {
            const e = record.MapEntry.decode(m.value) catch return null;
            const r = kvmap.Rec.fromEntry(m.index, e, self.chunk) catch return null;
            var i: u64 = r.index;
            while (i < r.end()) : (i += 1) {
                _ = purge.purgeBlockKey(self.rp.tiers, purge.BlockKey.fromMapping(r.bindingAt(@intCast(i), self.chunk)));
                n += 1;
            }
        }
        return n;
    }

    /// The recall's census fallback: every FOREIGN key the tiers hold
    /// (`ReadPath.purgeForeignCensus`).
    pub fn recallPurgeCensus(self: *DataPlane) u32 {
        return self.rp.purgeForeignCensus();
    }

    /// A foreign-slot file's layout publish shipped to its holder as ONE
    /// record verb: the encoded layout record and the writer's DMA proofs
    /// behind every block it newly names. Returns `false` when a promotion
    /// publish (`promote == true`) conflicted at the holder.
    pub const ForeignPublish = struct {
        ctx: *anyopaque,
        ship: *const fn (ctx: *anyopaque, ino: u64, value: []const u8, proofs: []const verbs.DmaProofWire, promote: bool, expected_write_epoch: u64) errors.Error!bool,
    };

    pub fn bindForeignPublish(self: *DataPlane, f: ?ForeignPublish) void {
        self.foreign_publish = f;
    }

    pub const ForeignMerge = struct {
        ctx: *anyopaque,
        ship: *const fn (ctx: *anyopaque, ino: u64, req: verbs.MergeBlocksReq) errors.Error!record_ship.MergeBlocksOut,
    };

    pub fn bindForeignMerge(self: *DataPlane, f: ?ForeignMerge) void {
        self.foreign_merge = f;
    }

    fn writeEpochCell(self: *DataPlane, ino: u64) *Atomic(u64) {
        return &self.write_epochs[@intCast(dlm.splitmix64(ino) % RESOLVE_FAULT_ROWS)];
    }

    /// Holder-side per-ino in-place write epoch (biased by +1 so 0 means
    /// "unchecked"; arms `remote_peers_seen` SeqCst so subsequent W1 patches
    /// bump it — `shared_write_model.W1Watch`).
    pub fn writeEpochOf(self: *DataPlane, ino: u64) u64 {
        if (!self.remote_peers_seen.load(.monotonic)) self.remote_peers_seen.store(true, .seq_cst);
        return self.writeEpochCell(ino).load(.seq_cst) + 1;
    }

    /// Bump the holder's in-place write epoch (SeqCst Dekker pair with
    /// token grant's `watch` raise). Zero-cost on solo mounts.
    pub fn bumpWriteEpoch(self: *DataPlane, ino: u64) void {
        if (!self.remote_peers_seen.load(.monotonic)) return;
        _ = self.writeEpochCell(ino).fetchAdd(1, .seq_cst);
    }

    fn bumpWriteEpochCb(ctx: *anyopaque, ino: u64) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.bumpWriteEpoch(ino);
    }

    fn conflictEpochCell(self: *DataPlane, ino: u64) *Atomic(u64) {
        return &self.conflict_epochs[@intCast(dlm.splitmix64(ino) % RESOLVE_FAULT_ROWS)];
    }

    pub fn conflictEpoch(self: *DataPlane, ino: u64) u64 {
        return self.conflictEpochCell(ino).load(.acquire);
    }

    fn noteBlockConflict(self: *DataPlane, ino: u64) void {
        _ = self.conflictEpochCell(ino).fetchAdd(1, .release);
    }

    fn foreignReachIdx(ino: u64, block: u32) usize {
        return @intCast(dlm.splitmix64(ino ^ (@as(u64, block) << @bitSizeOf(u32))) % FOREIGN_REACH_SLOTS);
    }

    fn noteForeignMergedReach(self: *DataPlane, ino: u64, block: u32, reach: u64) void {
        self.foreign_reach_lock.lock();
        defer self.foreign_reach_lock.unlock();
        const row = &self.foreign_reach[foreignReachIdx(ino, block)];
        if (row.ino == ino and row.block == block) {
            row.reach = @max(row.reach, reach);
        } else {
            row.* = .{ .ino = ino, .block = block, .reach = reach };
        }
    }

    fn clearForeignMergedReach(self: *DataPlane, ino: u64) void {
        self.foreign_reach_lock.lock();
        defer self.foreign_reach_lock.unlock();
        for (&self.foreign_reach) |*row| {
            if (row.ino == ino) row.* = .{};
        }
    }

    fn mapZeroCovered(ctx: *anyopaque, ino: u64, block: u32) u64 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.foreign_reach_lock.lock();
        defer self.foreign_reach_lock.unlock();
        const row = self.foreign_reach[foreignReachIdx(ino, block)];
        return if (row.ino == ino and row.block == block) row.reach else 0;
    }

    /// Holder-side conditional block-delta merge (`record_ship.MergeFace`).
    pub fn servedMergeFace(self: *DataPlane) record_ship.MergeFace {
        return .{ .ctx = self, .merge = &servedMergeBlocks };
    }

    fn mappingEqual(a: Mapping, b: Mapping, chunk: u64) bool {
        return a.sameRef(b, chunk) and a.incarnation == b.incarnation and a.rel_off == b.rel_off and a.len == b.len and a.whole_block == b.whole_block and a.unwritten == b.unwritten;
    }

    fn servedMergeBlocks(ctx: *anyopaque, global_ino: u64, wire_req: verbs.MergeBlocksReq) record_ship.MergeFace.MergeResultError!record_ship.MergeFace.MergeResult {
        comptime {
            std.debug.assert(verbs.MAPPING_WIRE_LEN == layout.MAPPING_WIRE_LEN);
            std.debug.assert(verbs.MERGE_BLOCKS_MAX >= seams.MergeOutcome.max_displaced);
        }
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const io = self.io;
        const gpa = self.gpa;
        const ino = route_table.effectiveIno(global_ino);
        const n = wire_req.entries.len;
        if (n == 0 or n > seams.MergeOutcome.max_displaced or wire_req.proofs.len > seams.MergeOutcome.max_displaced) return error.Rejected;

        // Decode entries + proofs before taking any locks.
        var inserts: [seams.MergeOutcome.max_displaced]seams.MapInsert = undefined;
        var full_flags: [seams.MergeOutcome.max_displaced]bool = undefined;
        var has_full_custody = false;
        for (wire_req.entries, 0..) |we, i| {
            const new_wire = std.mem.bytesToValue(layout.MappingWire, &we.new_mapping);
            const new_m = Mapping.decode(new_wire, self.chunk) catch return error.Rejected;
            const exp_m: ?Mapping = if (we.flags & verbs.MERGE_BLOCK_EXPECTED != 0)
                (Mapping.decode(std.mem.bytesToValue(layout.MappingWire, &we.expected_mapping), self.chunk) catch return error.Rejected)
            else
                null;
            const is_full = we.flags & verbs.MERGE_BLOCK_FULL != 0;
            full_flags[i] = is_full;
            inserts[i] = .{ .block = we.block, .binding = new_m, .expected = exp_m, .full_block = is_full };
            if (is_full and self.wp.hasBlockCustody(ino, we.block)) has_full_custody = true;
        }
        var proofs: [seams.MergeOutcome.max_displaced]layout.DmaProof = undefined;
        for (wire_req.proofs, 0..) |p, i| {
            proofs[i] = .{ .vol_tag = p.vol_tag, .offset = p.offset, .len = p.len, .completed_ns = p.completed_ns };
        }
        // Level-1 exclusive op_guard BEFORE custody flush, level-3 block locks,
        // and level-3.7 layout lock (lock order 1 < 3 < 3.7 < 4a): serializes
        // `merge_blocks` against local extending writes (`old_size` →
        // `zeroExtension`), shared overwrites, and truncates on this holder.
        const op_g = self.ladder.guards.acquire(io, global_ino, .exclusive);
        var op_held = true;
        defer if (op_held) op_g.release(io);

        // If a full-block overwrite meets local custody at the holder, flush
        // it before locking so the merge cleanly replaces it.
        if (has_full_custody) self.flushCustody(io, ino);

        // Pre-reserve quota for foreign-slot `merge_blocks` strictly BEFORE
        // acquiring level-3/level-3.7 locks (lock-order law).
        var host_res: quota_qsd.QuotaReservation = .noop;
        defer host_res.release();
        if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
            if (self.inodeTriplet(ino)) |trip| {
                var hole_count: u64 = 0;
                for (inserts[0..n]) |ins| {
                    if (self.boundAt(ino, ins.block) == .hole) hole_count += 1;
                }
                if (hole_count != 0) {
                    host_res = q.reserve(trip, 1, hole_count * self.block_size, 0) catch |e| return switch (e) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.QuotaExceeded,
                    };
                }
            }
        };

        // Compute sorted, deduplicated level-3 block lock stripes (charter §1.2:
        // level 3 BEFORE level 3.7, ascending stripe order = zero deadlock).
        var stripes_buf: [seams.MergeOutcome.max_displaced]usize = undefined;
        for (inserts[0..n], 0..) |ins, i| stripes_buf[i] = self.wp.locks.stripeOf(ino, ins.block);
        std.mem.sort(usize, stripes_buf[0..n], {}, std.sort.asc(usize));
        var n_stripes: usize = 0;
        for (stripes_buf[0..n]) |s| {
            if (n_stripes == 0 or stripes_buf[n_stripes - 1] != s) {
                stripes_buf[n_stripes] = s;
                n_stripes += 1;
            }
        }
        const stripes = stripes_buf[0..n_stripes];
        self.wp.locks.acquireStripes(io, stripes);
        var locks_held = true;
        defer if (locks_held) self.wp.locks.releaseStripes(io, stripes);

        const layout_lock = self.lockLayout(io, ino);
        var layout_held = true;
        defer if (layout_held) layout_lock.release(io);

        // 1. Check local custody and write_epoch + expected binding CAS.
        var any_sub_block = false;
        for (inserts[0..n], full_flags[0..n]) |ins, is_full| {
            if (self.wp.hasBlockCustody(ino, ins.block)) return .conflict;
            if (!is_full) any_sub_block = true;
        }
        if (any_sub_block) {
            if (wire_req.head.expected_write_epoch == 0 or self.writeEpochOf(ino) != wire_req.head.expected_write_epoch) return .conflict;
        }
        if (any_sub_block) {
            const rec = (self.layoutRecord(ino) catch return error.Io);
            defer if (rec) |r| gpa.free(r.value);
            var prev_opt: ?layout.Layout = null;
            if (rec) |r| {
                const pl = layout.XattrLayout.decode(r.value, self.geo) catch return error.Io;
                if (pl.kind != .striped) return .conflict;
                prev_opt = pl;
            } else {
                if ((self.inodeSize(ino) catch return error.Io) == null) return error.Gone;
            }
            for (inserts[0..n], full_flags[0..n]) |ins, is_full| {
                if (is_full) continue;
                const cur: ?Mapping = if (prev_opt) |pl| blk: {
                    if (pl.isKvmap()) {
                        const head = pl.kvmapHead().?;
                        if (head.sweep) |sw| if (ins.block >= sw) break :blk null;
                        break :blk kvmap.lookup(self.mapStore(), gpa, ino, ins.block, self.chunk) catch return error.Io;
                    }
                    break :blk pl.lookup(self.chunk, ins.block);
                } else null;
                if (cur == null and ins.expected == null) continue;
                if (cur != null and ins.expected != null and mappingEqual(cur.?, ins.expected.?, self.chunk)) continue;
                return .conflict;
            }
        }

        // 2. Apply delta merge under holder's own `mergeLocked` (handles inline,
        //    kvmap crossing, and kvmapMerge transparently).
        const claim_ep: ?u64 = if (wire_req.head.claim_epoch != 0) wire_req.head.claim_epoch - 1 else null;
        var req: seams.MergeRequest = .{
            .ino = ino,
            .inserts = inserts[0..n],
            .min_size = wire_req.head.min_size,
            .proofs = proofs[0..wire_req.proofs.len],
            .fencing = 1,
            .size_epoch = claim_ep,
        };
        var clipped: u8 = 0;
        var kept: [seams.MergeOutcome.max_displaced]seams.MapInsert = undefined;
        if (claim_ep) |seen| if (self.size_epochs.setSince(ino, seen)) {
            const cur_sz = (self.inodeSize(ino) catch return error.Io) orelse return error.Gone;
            var kn: usize = 0;
            for (req.inserts) |ins| {
                if (@as(u64, ins.block) * self.block_size < cur_sz) {
                    kept[kn] = ins;
                    kn += 1;
                } else clipped += 1;
            }
            req.inserts = kept[0..kn];
            req.min_size = 0;
            if (clipped != 0) stats.layout_map_merge_clipped_blocks.add(clipped);
            if (kn == 0) return .{ .served = .{ .clipped = clipped, .new_size = cur_sz } };
        };
        var out = self.mergeLocked(req, if (host_res.active) &host_res else null) catch |e| return mapServedMergeError(e);
        self.bumpWriteEpoch(ino);
        for (req.inserts) |ins| {
            const b_start = @as(u64, ins.block) * self.block_size;
            if (req.min_size > b_start) {
                self.noteForeignMergedReach(ino, ins.block, @min(req.min_size, b_start + self.block_size));
            }
        }

        // Release locks in reverse order BEFORE freeing displaced bindings (RES-1).
        layout_lock.release(io);
        layout_held = false;
        self.wp.locks.releaseStripes(io, stripes);
        locks_held = false;
        op_g.release(io);
        op_held = false;

        for (out.slice()) |d| self.purgeSeam().purge(d);
        self.freeBindings(io, out.slice());
        out.dropHolds();
        stats.layout_publishes_served.inc();
        return .{ .served = .{ .clipped = clipped, .new_size = req.min_size } };
    }

    /// True iff a foreign non-striped → striped promotion (`promoteToStriped`)
    /// conflicts with the holder's current layout `prev`: rejects if the file
    /// is already `striped`, holds live ring-`staged` data, changed size, OR
    /// is non-empty (`p.size > 0`) and its `write_epoch` moved since the
    /// foreign writer read the token (closing the size-neutral `.packed_` /
    /// `.inline_` overwrite clobber while allowing uncontended inline/packed
    /// promotions per charter §5.5).
    pub fn promoteLayoutConflicts(prev: ?layout.Layout, new: layout.Layout, expected_write_epoch: u64, cur_write_epoch: u64) bool {
        if (prev) |p| {
            if (p.kind == .striped or p.kind == .staged) return true;
            if (p.size != new.size) return true;
            if (p.size > 0 and (expected_write_epoch == 0 or expected_write_epoch != cur_write_epoch)) return true;
            return false;
        }
        return new.size != 0;
    }

    const PublishLockState = struct {
        op: op_guard.Guard,
        layout: layout.LayoutLocks.Guard,
    };

    fn servedPublishLock(ctx: *anyopaque, global_ino: u64, slot: *[64]u8) void {
        comptime std.debug.assert(@sizeOf(PublishLockState) <= 64);
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const op_g = self.ladder.guards.acquire(self.io, global_ino, .exclusive);
        const lay_g = self.lockLayout(self.io, route_table.effectiveIno(global_ino));
        const state: PublishLockState = .{ .op = op_g, .layout = lay_g };
        @memcpy(slot[0..@sizeOf(PublishLockState)], std.mem.asBytes(&state));
    }

    fn servedPublishUnlock(ctx: *anyopaque, global_ino: u64, slot: *[64]u8, committed: bool) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const state = std.mem.bytesToValue(PublishLockState, slot[0..@sizeOf(PublishLockState)]);
        if (committed) {
            const ino = route_table.effectiveIno(global_ino);
            self.view.forget(ino);
            self.bumpWriteEpoch(ino);
        }
        state.layout.release(self.io);
        state.op.release(self.io);
    }

    /// The HOLDER's side of a shipped publish (`record_ship.PublishFace`):
    /// the layout record staged through `publishLayout` with its `±ref`
    /// diff against the record in place — the writer's proofs re-minted
    /// from the wire words, so a block without its DMA witness refuses.
    pub fn servedPublishFace(self: *DataPlane) record_ship.PublishFace {
        return .{ .ctx = self, .stage = &servedPublishStage, .lock_publish = &servedPublishLock, .unlock_publish = &servedPublishUnlock };
    }

    fn servedPublishStage(ctx: *anyopaque, t: *tx_mod.KvTx, key_ino: u64, coll_seq: u8, prev_bytes: ?[]const u8, value: []const u8, proofs: []align(1) const verbs.DmaProofWire, promote: bool, expected_write_epoch: u64) record_ship.PublishFace.PublishError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const prev: ?layout.Layout = if (prev_bytes) |pb| (layout.XattrLayout.decode(pb, self.geo) catch return error.Rejected) else null;
        const new = layout.Layout.decode(value, self.geo) catch return error.Rejected;
        if (promote and promoteLayoutConflicts(prev, new, expected_write_epoch, self.writeEpochOf(key_ino))) return error.Conflict;
        var pbuf: [verbs.PUBLISH_PROOFS_MAX]layout.DmaProof = undefined;
        for (proofs, 0..) |w, i| pbuf[i] = .{ .vol_tag = w.vol_tag, .offset = w.offset, .len = w.len, .completed_ns = w.completed_ns };
        layout.publishLayout(t, .{ .ino = key_ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = new, .proofs = pbuf[0..proofs.len] }, self.refsSeam(), self.geo) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.ProofMissing => error.ProofMissing,
            else => error.Rejected,
        };
        stats.layout_publishes_served.inc();
    }

    // ---- open / close ----

    /// Bind the set `cfg` names: devices, allocators, the ledger seed, the
    /// router, the reclaimer, the staging ring + the NVMe tier (iff cache
    /// paths), the transform, the write and read paths, the warm ladder.
    pub fn open(gpa: Allocator, io: Io, sqz: *exec.SqzIo, be: *KvBackend, cfg: *const set_config.Config, opts: Options) OpenError!*DataPlane {
        const node_size: u64 = be.nodeSize();
        const inline_max = layout.resolveInlineMax(if (cfg.inline_max != 0) cfg.inline_max else knobs.optIntKnob("SQUEEZEFS_INLINE_MAX_BYTES", u64, opts.env), opts.facts, node_size) catch return error.InlineMaxAboveFormatBound;
        const tcfg = cfg.transformCfg();
        const self = try gpa.create(DataPlane);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .sqz = sqz,
            .backend = be,
            .env = opts.env,
            .readmit = opts.readmit,
            .block_size = cfg.block_size,
            .chunk = cfg.chunk_size,
            .inline_max = inline_max,
            .geo = .{ .chunk = cfg.chunk_size, .block_size = cfg.block_size, .inline_ceiling = layout.inlineMaxCeiling(node_size) },
            .name_key = be.nameKey(),
            .passthrough = tcfg.isPassthrough(),
            .peered = Atomic(bool).init(be.volumes[0].joined != null),
            .rt = undefined,
            .reclaimer = undefined,
            .reclaim_free = undefined,
            .wp = undefined,
            .rp = undefined,
            .ladder = undefined,
            .view = undefined,
            .size_epochs = undefined,
            .file_id_seq = .init(@bitCast(clock.realtimeCoarseNs())),
            .refs_store = block_refs.RefStore.from(KvBackend, be),
            .cross = .init(gpa),
            // Rung 4: one meta volume, the native slot — scope 0.
            .scope = pack.packScopeKey(0, 0),
            .kvmap_chunk = kvmap.chunkFromEnv(opts.env),
            .windows = undefined,
            .crossing_kill_after = knobs.intKnob("SQUEEZEFS_TEST_KVMAP_CROSSING_KILL_AFTER", u32, opts.env),
            .test_own_block_poison = knobs.boolKnob("SQUEEZEFS_TEST_OWN_BLOCK_POISON", opts.env),
            .test_foreign_map_fail = knobs.boolKnob("SQUEEZEFS_TEST_FOREIGN_MAP_FAIL", opts.env),
            .test_promotion_hold = holdPath(opts.env, "SQUEEZEFS_TEST_PROMOTION_HOLD"),
            .test_release_hold = holdPath(opts.env, "SQUEEZEFS_TEST_RING_RELEASE_HOLD"),
            .zcrx_registry = zcrx.steering.Registry.init(gpa),
            .publish_scratch = undefined,
        };
        self.vols.lines = be.lineSeam();
        self.publish_scratch = try merge_scratch.Pool.init(gpa, io, merge_scratch.poolCap(opts.facts.cpus), merge_scratch.slabLen(@intCast(node_size)));
        errdefer self.publish_scratch.deinit();
        budget.authority.register(self.publish_scratch.component());
        self.view = try read_view.Table.init(gpa, record.xattrValueCap(@intCast(node_size)), self.geo);
        errdefer self.view.deinit();
        budget.authority.register(self.view.component());
        self.size_epochs = try size_epoch.SizeEpochs.init(gpa, SHAPE_STRIPES);
        errdefer self.size_epochs.deinit();
        self.windows = try kvmap.WindowCache.init(gpa, kvmap.windowBudgetBytes(opts.budget_bytes), cfg.chunk_size);
        errdefer self.windows.deinit();
        budget.authority.register(self.windows.component());
        errdefer self.cross.deinit();
        self.rt = try router.Router.init(gpa, cfg.chunk_size);
        errdefer self.rt.deinit();

        // 1. Devices + allocators + the ledger seed.
        var opened: u32 = 0;
        errdefer self.closeVolumes(opened);
        for (cfg.data) |d| {
            if (d.state == .retired) continue;
            if (opened == router.MAX_VOLUMES) break;
            // The router mirrors the DURABLE lifecycle state (a volume left
            // Draining by a killed drain must read Draining to the adopted
            // evacuation, never Active).
            try self.openVolume(d, opts.env, &opened, switch (d.state) {
                .active => .active,
                .draining => .draining,
                .disabled => .disabled,
                .retired => unreachable,
            });
        }
        stats.data_volumes.set(opened);

        // 2. The reclaimer: every volume a target; the tier purge, the fence
        //    probe and the foreground signal; the worker + the drainer.
        self.reclaimer = reclaim.Reclaimer.init(gpa, reclaim.Config.fromEnv(opts.env, opts.budget_bytes)) catch return error.OutOfMemory;
        errdefer self.reclaimer.deinit();
        for (self.vols.rows[0..self.vols.n()], 0..) |r, i| {
            const v = r.?;
            self.reclaimer.registerTarget(@intCast(i), v.alloc, reclaim.device_binding.target(self.devs[i].?));
        }
        self.reclaimer.setTierPurge(.{ .ctx = self, .purge = &reclaimPurge });
        self.reclaimer.setFenceProbe(.{ .ctx = self, .poll = &fencePoll });
        self.reclaimer.setForegroundSignal(.{ .ctx = null, .read = &foregroundBytes });
        self.durable_marks = gpa.alloc(u64, be.volumeCount()) catch return error.OutOfMemory;
        errdefer gpa.free(self.durable_marks);
        @memset(self.durable_marks, 0);
        self.reclaimer.setDurableGate(.{ .ctx = self, .vtable = &durable_gate_vtable });
        self.reclaimer.setLocalRefs(.{ .ctx = self, .refcount = &localDurableRefcount });
        for (self.vols.rows[0..self.vols.n()]) |r| r.?.alloc.space_pending = self.reclaimer.spacePending();
        self.reclaim_free = .{ .io = io, .r = self.reclaimer, .vols = &self.vols };
        self.reclaimer.start(io) catch return error.ReclaimRefused;
        errdefer self.reclaimer.stopAndJoin(io);

        // 3. The transform (an encrypted/compressed set).
        if (!self.passthrough) try self.openTransform(gpa, io, cfg, tcfg, opts);
        errdefer self.closeTransform();

        // 4. The write cache (or OFF, loud). A `-o ro` reader stages
        //    nothing and holds no member's claim (0003 §T.1).
        if (opened > 0 and be.isReader()) {
            log.info("data plane: a `-o ro` reader holds no write cache — staging is OFF on this mount", .{});
        } else if (opts.write_cache_bytes >= WRITE_CACHE_FLOOR and opened > 0) {
            try self.openWriteCache(gpa, opts);
        } else {
            const unsupervised = if (opts.mount) |m| m.unsupervised and knobs.optIntKnob("SQUEEZEFS_WRITE_CACHE_PCT", u64, opts.env) == null else false;
            if (unsupervised) {
                log.info("data plane: no supervisor holds a write cache's ring: the write cache is off — staging is OFF: a write ≤ inline_max ({d} B) stays inline, anything larger goes STRIPED (no packed layout, no promotion pass at dismount); `--daemon --supervise` mounts with it", .{inline_max});
            } else {
                log.info("data plane: no write cache (SQUEEZEFS_WRITE_CACHE_PCT yields {d} B, under the {d} MiB floor) — staging is OFF: a write ≤ inline_max ({d} B) stays inline, anything larger goes STRIPED (no packed layout, no promotion pass at dismount)", .{ opts.write_cache_bytes, WRITE_CACHE_FLOOR / derive.MiB, inline_max });
            }
            if (opts.mount != null and opened > 0) try self.refuseHeldRing(opts);
        }
        errdefer self.closeStaging();
        stats.data_staging_on.set(@intFromBool(self.stage != null));
        stats.write_cache_off_unsupervised.set(@intFromBool(if (opts.mount) |m| m.unsupervised else false));

        // 5. The read path over the plane's seams.
        var rcfg = read_path.Config.fromEnv(opts.env, cfg.block_size, self.passthrough, opts.facts, opts.budget_bytes);
        if (opened == 0) rcfg.read_lane = false;
        const decode: ?read_path.Decode = if (self.xform != null) .{ .ctx = self, .chunk = cfg.chunk_size, .decode = &decodeImage, .frame_span = &decodeFrameSpan, .decode_range = &decodeRange } else null;
        self.rp = read_path.ReadPath.init(gpa, rcfg, self.meta(), self.readVolumes(), self.writeSide(), decode, &budget.authority, &self.locks.stripes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Io,
        };
        errdefer self.rp.deinit();
        self.rp.registerComponents(&budget.authority);
        self.rp.issuer = .{ .ctx = self, .issue = &issuePrefetch };
        self.rp.lines = self.vols.lines;
        self.rp.seams.verify_grain_serves = knobs.boolKnob("SQUEEZEFS_TEST_READ_CACHE_VERIFY", opts.env);
        if (self.rp.grains.enabled()) log.info("data plane: the read cache holds {d} MiB of device grains over {d} shard(s) (SQUEEZEFS_READ_CACHE_PCT)", .{ rcfg.read_cache_bytes >> 20, self.rp.grains.shardCount() });

        // 6. The write path.
        const wcfg = write_admit.Config.fromEnv(opts.env, cfg.block_size, opts.budget_bytes);
        self.wp = write_admit.WritePath.init(gpa, wcfg, .{
            .io = io,
            .vols = &self.vols,
            .device = self.deviceSeam(),
            .map = self.mapSeam(),
            .free = self.reclaim_free.seam(),
            .purge = self.purgeSeam(),
            .valve = enospc.Valve.fromReclaimer(self.reclaimer),
            .stripes = &self.locks.stripes,
            .mem = &budget.authority,
            .budget_bytes = opts.budget_bytes,
            .transform = self.transformSeam(),
            .scratch_len = if (self.xform != null) transform.scratchLen(cfg.block_size) else 0,
            .scratch_pool_cap = transform.scratchPoolCap(opts.facts.cpus),
            .image = if (self.xform != null) seams.ImageSeam{ .ctx = self, .read = &imageSeamRead } else null,
            .fence = .{ .ctx = self, .poll = &fencePoll },
        }) catch return error.OutOfMemory;
        errdefer self.wp.deinit(io);
        self.wp.on_write_touch = .{ .ctx = self, .bump = &bumpWriteEpochCb };
        // The write cache's claim on the store (`enospc.storeCoversRing`):
        // the ring's resident footprint, read ahead of every fresh custody.
        if (self.stage) |*st| self.wp.ring_claim = .{ .ctx = &st.pool, .bytes = &ringClaimBytes };
        // The write side's R5 components (spec §2.5): the parked-buffer
        // pool's RAM (its cached cells return under the idle-trim law; the
        // drain-target shed is the write path's to bind) and the in-flight
        // DMA bytes (non-sheddable, drain by completion).
        budget.authority.register(self.wp.table.component(null));
        // The W2 page overlays' RAM (charter §6.2 item 4: "charged to the
        // budget as `parked_extent_bytes`"): attribution; the fold at the
        // RAM trigger and the parked cap's Red halving are its response.
        budget.authority.register(budget.Component.init("parked_extents", 0, 0, .{ .gauge = &extent_overlay.stats.parked_extent_bytes }, null));
        budget.authority.register(self.wp.governor.component());

        // 7. The packer (the promotion primitive's packed arm), bound with
        //    the write cache alone. A cache-less mount writes a small file
        //    STRIPED, a whole block per file, and its landing cannot flip
        //    it to packed: a striped writer holds no (3.7) — its kind is
        //    read once, before its bytes reach a parked buffer, and a
        //    within-EOF writer drops the level-1 guard before its data
        //    phase — so a flip published between that read and its record
        //    leaves the write's buffer under a packed layout, whose landing
        //    the merge discards as a dead generation (`mergeLocked`): an
        //    acked write lost. The promotion's flip is safe because staged
        //    writers hold (3.7) and the ring holds the whole image. A
        //    cache-less pack arm owes a writer/flip exclusion on the ino
        //    (register-then-check, model-checked) — decision 0003 §BR.11
        //    (d), owed.
        if (self.stage != null) {
            self.packer = pack.Packer.init(gpa, cfg.chunk_size, pack.Policy.fromEnv(opts.env, cfg.chunk_size), self.packAllocSeam(), self.dmaSeam(), self.packReadSeam(), router.MAX_VOLUMES) catch return error.OutOfMemory;
        }
        errdefer if (self.packer) |*p| p.deinit();

        // 8. The warm ladder (the probe arm); the zc legs arm with the session.
        self.ladder = .{ .rp = self.rp, .guards = opts.guards, .io = io, .ceremony = .{ .ctx = self, .spawn = &spawnCeremony } };
        for (self.vols.rows[0..self.vols.n()]) |r| {
            const v = r.?;
            self.rt.updateCensus(v.vol_tag, v.alloc.usedBlocks() * cfg.block_size) catch {};
        }
        // The C8 oracle at mount (the A/B lever): the derived walk vs the
        // ledger; the C11 record walk (report-only) rides the same lever.
        if (block_refs.verifyAtMount(opts.env)) {
            self.verifyRefsAtMount();
            self.verifyBlockMapsAtMount();
        }
        // The counts stand: from here a slot's custody moves with them. The
        // cluster wire that moves slots starts after this open.
        be.bindCustody(self.slotCustody());
        errdefer be.bindCustody(null);
        // Open sweeps (a shrink or an unlink the previous daemon left mid-
        // sweep) regenerate their jobs from the durable cursor.
        self.adoptSweeps();
        // The write cache's bound settles now that a promotion can run.
        self.settleWriteCache();
        log.info("data plane: {d} data volume(s), block {d} B, chunk {d} B, inline_max {d} B, inline map cap {d} entries, map chunk {d} ops, sweep threshold {d} blocks, transform {s}/{s}, staging {s}, direct-store face pending the session", .{ opened, cfg.block_size, cfg.chunk_size, inline_max, self.inlineMapCap(), self.kvmap_chunk, kvmap.sweepThresholdBlocks(self.kvmap_chunk), @tagName(cfg.compression), cfg.encryption.name(), if (self.stage != null) "ON" else "off" });
        return self;
    }

    /// The ONLINE `volume add-data` arm (charter §8 "online data add"): the
    /// device the lattice just formatted and recorded joins the live plane
    /// — opened, its allocator seeded (empty), the reclaimer's target, the
    /// router row DISABLED (no placement until the caller armed the grant
    /// plane over it and the lattice published `Active`) — visible to every
    /// lock-free reader through `Volumes.add`'s release store. Returns the
    /// ordinal the grant plane arms.
    pub fn attachVolume(self: *DataPlane, d: set_config.DataVolume) OpenError!u16 {
        var opened = self.vols.n();
        if (opened >= router.MAX_VOLUMES) return error.DeviceRefused;
        const ordinal: u16 = @intCast(opened);
        try self.openVolume(d, self.env, &opened, .disabled);
        const v = self.vols.rows[ordinal].?;
        self.reclaimer.registerTarget(ordinal, v.alloc, reclaim.device_binding.target(self.devs[ordinal].?));
        v.alloc.space_pending = self.reclaimer.spacePending();
        stats.data_volumes.set(opened);
        return ordinal;
    }

    /// The router's fill census off every allocator (the fill term of the
    /// placement weights, `backend_fill_spread`, the planners' rows): the
    /// cadence tick's and every planner's call — the census at open alone
    /// went stale with the first write of the mount.
    pub fn refreshCensus(self: *DataPlane) Allocator.Error!void {
        for (self.vols.rows[0..self.vols.n()]) |r| {
            const v = r.?;
            self.rt.updateCensus(v.vol_tag, v.alloc.usedBlocks() * self.block_size) catch {};
        }
        try self.rt.refreshPlacement();
    }

    /// Index 0 of every data volume is the data superblock chunk, allocated
    /// forever at open (`recoverBlock(0)`); every "file blocks on the
    /// volume" census subtracts it.
    pub const RESERVED_BLOCKS: u64 = 1;

    /// The lifecycle's ONE runtime flip (the lattice's `publishPlacement`):
    /// the router's state (placement) and the volume row's custody flag
    /// (the write path takes no new custody on a non-Active volume), then
    /// the placement table re-derived.
    pub fn setVolumeState(self: *DataPlane, vol_tag: u64, to: router.VolumeState) router.RouterError!void {
        try self.rt.setState(vol_tag, to);
        _ = self.vols.setActive(vol_tag, to == .active);
        try self.rt.refreshPlacement();
    }

    fn openVolume(self: *DataPlane, d: set_config.DataVolume, env: *const std.process.Environ.Map, opened: *u32, rt_state: router.VolumeState) OpenError!void {
        var zb: [linux.PATH_MAX]u8 = undefined;
        if (d.uri.len >= zb.len) return error.DeviceRefused;
        @memcpy(zb[0..d.uri.len], d.uri);
        zb[d.uri.len] = 0;
        const z = zb[0..d.uri.len :0];
        const dev = nvme_dev.Device.open(self.gpa, z) catch |e| {
            log.err("data volume {s}: open failed ({s})", .{ d.uri, @errorName(e) });
            return error.DeviceRefused;
        };
        errdefer dev.deinit();
        // Every wait on the device parks through the executor: a handler
        // fiber's DMA holds the fiber, never its lane thread (before the
        // first request — the probe read below is one).
        dev.routeWaits(self.io);
        if (holdPath(env, "SQUEEZEFS_TEST_DATA_WRITE_HOLD")) |fifo| dev.setTestWriteHold(fifo);
        // The identity through THIS device (the discovery pass read it
        // through a scratch one): tag, set, geometry, transform.
        {
            const sector = dev.probeReadBlock(0, data_superblock.sector_len) catch return error.Io;
            defer sector.release();
            const fmt = data_superblock.classifySector0(sector.bytes(), null) catch return error.IdentityMismatch;
            const sb = switch (fmt) {
                .blank => return error.IdentityMismatch,
                .v2 => |sb| sb,
            };
            if (sb.vol_tag != d.vol_tag or !std.mem.eql(u8, &sb.device_uuid, &d.device_uuid) or sb.block_size != self.block_size or sb.chunk_size != self.chunk) {
                log.err("data volume {s}: identity disagrees with the set_config record (device vol-{x:0>16} vs record vol-{x:0>16})", .{ d.uri, sb.vol_tag, d.vol_tag });
                return error.IdentityMismatch;
            }
        }
        // The allocator: index 0 is the superblock chunk (reserved forever);
        // the tail copy's chunk lies PAST the capacity so it is never minted.
        const ordinal: u16 = @intCast(opened.*);
        const capacity_bytes = (d.capacity_blocks + 1) * self.chunk;
        const alloc = block_alloc.BlockAllocator.init(self.gpa, block_alloc.BlockAllocator.configFromEnv(env, d.vol_tag, ordinal, self.chunk, capacity_bytes, false)) catch return error.OutOfMemory;
        errdefer alloc.deinit();
        alloc.recoverBlock(0);
        // The durable ledger seeds the population (refcount = references).
        var idxs: std.ArrayList(u64) = .empty;
        defer idxs.deinit(self.gpa);
        const population = block_refs.volumePopulation(self.refs_store, self.gpa, d.vol_tag, &idxs) catch |e| {
            log.err("data volume {s}: the durable reference ledger is unreadable ({s})", .{ d.uri, @errorName(e) });
            return error.Io;
        };
        if (self.backend.posture == .manager) self.recoverTokens(d.vol_tag, &idxs) catch |e| {
            log.err("data volume {s}: the cross-slot index is unreadable ({t})", .{ d.uri, e });
            return if (e == error.OutOfMemory) error.OutOfMemory else error.Io;
        };
        if (population != null or idxs.items.len != 0) alloc.seedFromDurableRefs(idxs.items);
        budget.authority.register(alloc.budgetComponent());
        self.rt.addVolume(.{ .id = .{ .tag = d.vol_tag }, .state = rt_state, .capacity_bytes = d.capacity_blocks * self.block_size, .used_bytes = alloc.usedBlocks() * self.block_size }) catch return error.OutOfMemory;
        self.vols.add(.{ .vol_tag = d.vol_tag, .ordinal = ordinal, .alloc = alloc, .passthrough = self.passthrough, .write_cache_volatile = dev.writeCache() == .write_back or dev.writeCache() == .unknown, .active = .init(rt_state == .active) });
        self.devs[ordinal] = dev;
        if (self.readmit) |src| dev.setReadmit(src.hookFor(src.ctx, d.vol_tag));
        // The zcrx lane for this device, judged by the probe ladder (loud
        // once, Absent on this host unless a steerable HDS NIC fronts an
        // nvme-tcp target); published to the funnel when present.
        self.zcrx_bound[ordinal] = zcrx.arm.armVolume(self.gpa, self.io, env, &self.zcrx_registry, d.uri, derive.facts(), budget.authority.level());
        if (self.zcrx_bound[ordinal]) |b| self.zcrx_funnel.publish(ordinal, &b.lane);
        opened.* += 1;
        log.info("data volume {s}: vol-{x:0>16} bound as ordinal {d}: {d} usable blocks, {d} referenced ({d} ref records), {d} free", .{ d.uri, d.vol_tag, ordinal, d.capacity_blocks, alloc.usedBlocks() -| 1, population orelse 0, alloc.freeBlocksCount() + alloc.virginBlocks() });
    }

    fn closeVolumes(self: *DataPlane, n: u32) void {
        var i: u32 = 0;
        while (i < n) : (i += 1) {
            // The lane first: its session tears down (queues joined) before
            // the kernel initiator's device closes.
            _ = self.zcrx_funnel.retire(@intCast(i));
            if (self.zcrx_bound[i]) |b| {
                b.deinit();
                self.zcrx_bound[i] = null;
            }
            if (self.devs[i]) |dev| {
                dev.deinit();
                self.devs[i] = null;
            }
            if (self.vols.rows[i]) |v| v.alloc.deinit();
        }
        self.vols = .{};
    }

    fn openTransform(self: *DataPlane, gpa: Allocator, io: Io, cfg: *const set_config.Config, tcfg: transform.VolumeTransform, opts: Options) OpenError!void {
        var crypto: ?*transform.CryptoState = null;
        if (cfg.encryption != .none) {
            const derived = opts.derived_key orelse return error.TransformRefused;
            // Inside a rotation window the NEXT key is the wrap in force and
            // the primary the retiring arm (`rekey.zig`'s law).
            if (opts.derived_next) |next| {
                crypto = transform.CryptoState.init(gpa, io, cfg.encryption, next, derived, cfg.nonce_floor, 1) catch return error.TransformRefused;
            } else {
                crypto = transform.CryptoState.init(gpa, io, cfg.encryption, derived, null, cfg.nonce_floor, 1) catch return error.TransformRefused;
            }
        }
        errdefer if (crypto) |c| c.deinit();
        const t = transform.Transform.init(opts.env, tcfg, crypto) catch return error.TransformRefused;
        self.xform = .{ .t = t, .crypto = crypto, .codecs = undefined, .scratches = undefined };
        const x = &self.xform.?;
        // The codecs point at the transform IN the plane (a stable address
        // for the mount's life); one per executor lane.
        x.codecs = transform.CodecPool.init(gpa, &x.t, transform.codecPoolSize(self.sqz.lanes.len)) catch return error.TransformRefused;
        errdefer x.codecs.deinit(gpa);
        x.scratches = transform.ScratchPool.init(gpa, transform.scratchPoolCap(opts.facts.cpus), @intCast(transform.scratchLen(cfg.block_size))) catch return error.OutOfMemory;
        budget.authority.register(x.scratches.component());
    }

    // ---- the key-rotation faces (`ops/defrag/rekey.zig`; charter §6.5) ----

    pub const RekeyError = error{ NotEncrypted, RotationOpen, RandomFailed, OutOfMemory };

    /// Open the window in RAM: the session key re-wrapped under `next`
    /// (every header written from here carries it), then the two barriers
    /// — every codec acquired and released (every transform under the old
    /// wrap has returned; the retired wrap is zeroized behind it), then
    /// every scratch (every old-wrap image's DMA has landed — a scratch is
    /// held through the DMA that reads it). After this the sweep's census
    /// is complete by construction.
    pub fn beginRekey(self: *DataPlane, io: Io, next: transform.DerivedKey) RekeyError!void {
        const x = &(self.xform orelse return error.NotEncrypted);
        const c = x.crypto orelse return error.NotEncrypted;
        try c.beginRotation(io, next);
        try self.codecBarrier(io);
        c.retireWrap();
        try self.scratchBarrier(io);
        log.info("data plane: key-rotation window open — new writes wrap under key id {x}; the previous key unwraps only", .{&c.keyId()});
    }

    /// Close the window in RAM after the config flipped durably: the
    /// previous key's arm drops and its KEK is zeroized behind the codec
    /// barrier (no reader can hold the retired wrap past it).
    pub fn closeRekey(self: *DataPlane, io: Io) RekeyError!void {
        const x = &(self.xform orelse return error.NotEncrypted);
        const c = x.crypto orelse return error.NotEncrypted;
        c.endRotation();
        try self.codecBarrier(io);
        c.retireWrap();
        log.info("data plane: key-rotation window closed — key id {x} is the only key; the previous key is forgotten", .{&c.keyId()});
    }

    /// Hold every codec at once, then release them: every transform that
    /// held one before has returned.
    fn codecBarrier(self: *DataPlane, io: Io) error{OutOfMemory}!void {
        const x = &self.xform.?;
        const held = try self.gpa.alloc(*transform.Codec, x.codecs.capacity());
        defer self.gpa.free(held);
        for (held) |*h| h.* = x.codecs.acquire(io);
        for (held) |h| x.codecs.release(io, h);
    }

    /// Hold every scratch at once, then release them: every DMA that read
    /// an image out of one has landed.
    fn scratchBarrier(self: *DataPlane, io: Io) error{OutOfMemory}!void {
        const x = &self.xform.?;
        const held = try self.gpa.alloc(transform.ScratchPool.Buf, x.scratches.capacity());
        defer self.gpa.free(held);
        for (held) |*h| h.* = x.scratches.acquire(io);
        for (held) |h| x.scratches.release(io, h);
    }

    /// Whether the plane's crypto state has a rotation window open.
    pub fn rekeyWindowOpen(self: *DataPlane) bool {
        const x = &(self.xform orelse return false);
        const c = x.crypto orelse return false;
        return c.rotating();
    }

    /// The sweep's quiescence before its confirming census: the detached
    /// uploads and promotions done, every open pack sealed (its tenants
    /// classifiable; no old-key tenant lands in a pack opened after the
    /// barriers), no tenant between reserve and commit.
    pub fn rekeyQuiesce(self: *DataPlane, io: Io) bool {
        self.wp.quiesce(io);
        self.tasks.wait(io) catch {};
        if (self.packer) |*p| {
            p.sealAllAs(.rekey);
            return p.tenantsInFlight() == 0;
        }
        return true;
    }

    /// Which key wraps the image at `rel_off` of a block: its first header
    /// grain read and classified. `none` for a non-image (a zeroed window).
    pub fn rekeyClassify(self: *DataPlane, vol_tag: u64, block_idx: u64, rel_off: u32) rekey.Class {
        const x = &(self.xform orelse return .none);
        const c = x.crypto orelse return .none;
        const v = self.vols.byTag(vol_tag) orelse return .none;
        if (rel_off >= self.chunk) return .none;
        const page = x.scratches.acquire(self.io);
        defer x.scratches.release(self.io, page);
        const grain = page[0..transform.HEADER_PAGE_LEN];
        self.deviceRead(vol_tag, v.alloc.offsetOf(block_idx) + rel_off, grain, .write_side) catch return .none;
        const h = transform.decodeHeader(x.t.cfg, grain) catch return .none;
        return switch (c.classify(&h.key_blob)) {
            .current => .current,
            .previous => .previous,
            .foreign => .foreign,
        };
    }

    /// Every allocated block of every volume but the reserved chunk 0: the
    /// confirming census's universe (an image DMA'd before its publish is
    /// allocated and so inside it).
    pub fn rekeyAllocatedBlocks(self: *DataPlane, gpa: Allocator) Allocator.Error![]rekey.BlockKey {
        var out: std.ArrayList(rekey.BlockKey) = .empty;
        errdefer out.deinit(gpa);
        for (self.vols.rows[0..self.vols.n()]) |r| {
            const v = r.?;
            const high = v.alloc.highestBlockIndex();
            var idx: u64 = RESERVED_BLOCKS;
            while (idx <= high) : (idx += 1) {
                if (v.alloc.stateOf(idx) == .allocated) try out.append(gpa, .{ .vol_tag = v.vol_tag, .block_idx = idx });
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// The mover's rewrite hook: every window of `task` under the previous
    /// key re-encoded under the current one through a codec of this lane.
    pub fn rekeyRewrite(self: *DataPlane, task: rekey.Task, image: []u8, len: usize) error{ Io, OutOfMemory }!?usize {
        const x = &(self.xform orelse return error.Io);
        const c = x.crypto orelse return error.Io;
        const w = rekey.Windows.of(task) catch |e| {
            switch (e) {
                error.LenConflict => rekey.stats.rekey_tenant_len_conflict.fire("two referencers of one tenant window name different stored lengths"),
                error.TooManyWindows => rekey.stats.rekey_tenant_len_conflict.fire("more tenant windows than a chunk holds"),
            }
            return error.Io;
        };
        const codec = x.codecs.acquire(self.io);
        defer x.codecs.release(self.io, codec);
        return rekey.rewriteImage(self.gpa, codec, c, w, image, len) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.LenDrift => blk: {
                rekey.stats.rekey_image_len_drift.fire("a re-encoded image's stored length differs from the old one");
                break :blk error.Io;
            },
            error.Corrupt => error.Io,
        };
    }

    fn closeTransform(self: *DataPlane) void {
        if (self.xform) |*x| {
            x.scratches.deinit(self.gpa);
            x.codecs.deinit(self.gpa);
            if (x.crypto) |c| c.deinit();
            self.xform = null;
        }
    }

    /// The write cache (charter §6.1 "Staged", owner ruling 2026-10-21):
    /// the ring in a sealed memfd of `opts.write_cache_bytes` (25 % of
    /// system RAM by default, under the R5 budget), bound through the
    /// member's claim — a predecessor's ring handed over by its supervisor
    /// is adopted and its residents recovered (the kill -9 law); a live
    /// owner's refused. Registered as the budget component `write_cache`
    /// (pinned RAM: shmem pages are swap-only, never reclaimable; its shed
    /// is the pressure promotion).
    fn openWriteCache(self: *DataPlane, gpa: Allocator, opts: Options) OpenError!void {
        const ours = stagingOwnerMarker(self.backend, opts.member_identity);
        const capacity = derive.alignDown(opts.write_cache_bytes, staging.RECORD_ALIGN);
        var refusal: staging.Ring.BindRefusal = .{};
        const held_dir = journal_tail.HeldDir.fromEnvOf(opts.env, .write_cache);
        var ram = staging.Ring.Ram.bind(ours, capacity, held_dir.slice(), &refusal) catch |e| switch (e) {
            error.HeldCopyUnreadable => {
                const hp = staging.Ring.Ram.HeldPath.ofMarker(held_dir.slice(), ours);
                log.err("write cache of mount slot {x:0>8} member {x:0>16}: this member's held copy {s} (a dead mount's ring its supervisor moved out of RAM) is unreadable — refusing (its residents are acked writes): move it aside to mount without them", .{ ours.mount_slot, ours.member, if (hp) |*p| p.slice() else held_dir.slice() });
                return error.StagingRefused;
            },
            error.OwnerLive => {
                log.err("write cache of mount slot {x:0>8} member {x:0>16} (staging identity {x:0>16}): held LIVE by another mount presenting this member scope — refusing (never adopted): unmount the other, or mount at another mount point (a joiner's member scope and a derived fabric identity derive from it)", .{ ours.mount_slot, ours.member, ours.identity() });
                return error.StagingOwnerLive;
            },
            error.ForeignOwner => {
                const o = refusal.owner.?;
                log.err("write cache of mount slot {x:0>8} member {x:0>16}: the ring handed over names ANOTHER member (mount slot {x:0>8}, member {x:0>16}, appender {d}, node {x:0>16}, last pid {d}) — its custody; refusing (never adopted, never wiped)", .{ ours.mount_slot, ours.member, o.mount_slot, o.member, o.appender_id, o.node_token, o.owner_pid });
                return error.StagingForeignOwner;
            },
            else => {
                log.err("write cache of mount slot {x:0>8}: cannot bind ({s})", .{ ours.mount_slot, @errorName(e) });
                return error.StagingRefused;
            },
        };
        errdefer ram.release();
        self.stage = .{ .ram = ram, .marker = ours, .seg = undefined, .pool = undefined, .sink = undefined, .cache = undefined, .pct = knobs.intKnob("SQUEEZEFS_WRITE_CACHE_PCT", u64, opts.env), .bound = undefined, .syncfs_keeps = knobs.boolKnob("SQUEEZEFS_TEST_SYNCFS_KEEPS_STAGED", opts.env) };
        if (self.stage.?.syncfs_keeps) log.warn("write cache: SQUEEZEFS_TEST_SYNCFS_KEEPS_STAGED — a syncfs keeps this member's residents staged (a test seam: sync(2) does not make them durable)", .{});
        const st = &self.stage.?;
        const r = &st.ram;
        if (r.found) |f| log.info("write cache: this member's previous incarnation (appender {d}, node {x:0>16}, pid {d}) is dead — its ring ({d} MiB) {s}{s}; its residents are the successor's (the scan below adopts them)", .{ f.appender_id, f.node_token, f.owner_pid, r.capacity() >> 20, if (r.from_held_copy) "adopted from the held copy its supervisor left when no successor came: " else "handed over by its supervisor", if (r.from_held_copy) r.heldCopy().? else "" });
        st.seg = staging.Segment.init(gpa, r.image(), r.backing()) catch return error.OutOfMemory;
        errdefer st.seg.deinit();
        const rep = st.seg.recover();
        st.pool = staging.Pool.init(gpa, .{ .ctx = self, .promote = &promoteHook, .dismount = &dismountHook, .begin_batch = &beginBatchHook, .width = promotionPassWidth(opts.facts) });
        // The residents' claim on the store (`staging.StoreClaim`): the
        // primitive's dispatch — inline, a packed slot, a whole block — set
        // before the seed so the recovered residents claim too.
        const policy = pack.Policy.fromEnv(opts.env, self.chunk);
        st.pool.claim_rule = .{ .inline_max = self.inline_max, .max_slot = if (policy.enabled) policy.max_slot else 0, .block = self.chunk };
        st.pool.seedFromRecovery(&st.seg) catch return error.OutOfMemory;
        // The cache core: the knob's bound, striped by the cores; the
        // recovered residents enter in scan order (no recency survives a
        // death) under a bound that holds them all — the plane is not
        // complete yet (no packer), so nothing may promote here; the bound
        // settles to the knob's once it is (`settleWriteCache`).
        st.bound = capacity;
        st.sink = .{ .pool = &st.pool, .hooks = st.pool.hooks };
        const shards = cache_mod.shardsFor(opts.facts.cpus, capacity, WRITE_CACHE_MIN_SHARD);
        st.cache = staging.WriteCache.init(gpa, &st.sink, @max(capacity, st.pool.currentBytes()), shards, staging.writeCacheItems(capacity, shards), null) catch return error.OutOfMemory;
        errdefer st.cache.deinit();
        {
            const residents = st.seg.residentsAlloc(gpa) catch return error.OutOfMemory;
            defer gpa.free(residents);
            for (residents) |c| _ = st.cache.insert(.{ .key = c.key, .ino = c.key.ino(), .bytes = @intCast(c.cost) }, .{});
        }
        // The floor: the ring's few whole blocks a Red shed leaves resident
        // (the budget's floor law, §2.4) — under the gate's shared cage
        // every daemon reads Red at every tick, and a floorless write cache
        // was emptied each second.
        budget.authority.register(budget.Component.init("write_cache", @min(WRITE_CACHE_FLOOR, capacity), 1, .{ .func = .{ .ctx = self, .call = &writeCacheGauge } }, .{ .ctx = self, .call = &shedWriteCache }));
        budget.authority.register(staging.cellStateComponent());
        budget.authority.register(staging.tablesComponent());
        log.info("write cache: {d} MiB in a sealed memfd (SQUEEZEFS_WRITE_CACHE_PCT of system RAM under the budget; fsync promotes; LRU over {d} shard(s)), recovered {d} record(s) ({d} B), {d} torn, {d} superseded", .{ r.capacity() >> 20, shards, rep.adopted, rep.bytes, rep.torn, rep.superseded });
    }

    /// A mount without a write cache over this member's claim: a
    /// supervisor holding the ring of a crashed predecessor (residents its
    /// files' layouts name) refuses the open — its files would read zeros
    /// without them, and the supervised successor that recovers them is
    /// one mount away (decision 0003 §BR.6). The probe binds and drops the
    /// claim; it never connects (a connect takes the ring from its holder).
    fn refuseHeldRing(self: *DataPlane, opts: Options) OpenError!void {
        const ours = stagingOwnerMarker(self.backend, opts.member_identity);
        const held = staging.Ring.Ram.claimHeld(ours) catch |e| {
            log.err("write cache of mount slot {x:0>8}: cannot probe the member's claim ({s})", .{ ours.mount_slot, @errorName(e) });
            return error.StagingRefused;
        };
        if (held) {
            log.err("write cache of mount slot {x:0>8} member {x:0>16}: a supervisor holds this member's ring from a crashed mount — its residents are acked writes this mount, without a write cache, cannot serve; refusing: mount the set `--daemon --supervise` with the write cache on to recover them (or kill that supervisor to discard them)", .{ ours.mount_slot, ours.member });
            return error.StagingHeldForSuccessor;
        }
        const held_dir = journal_tail.HeldDir.fromEnvOf(opts.env, .write_cache);
        if (!staging.Ring.Ram.heldCopyExists(ours, held_dir.slice())) return;
        log.err("write cache of mount slot {x:0>8} member {x:0>16}: a crashed mount's ring is held under {s} (its supervisor moved it out of RAM when no successor came) — its residents are acked writes this mount, without a write cache, cannot serve; refusing: mount the set `--daemon --supervise` with the write cache on to recover them (or remove the copy to discard them)", .{ ours.mount_slot, ours.member, held_dir.slice() });
        return error.StagingHeldForSuccessor;
    }

    /// The smallest shard of the write cache: a shard must hold a few
    /// whole-block records or the sharding's approximation of the LRU is
    /// the whole cache — 4 × the 4 MiB block.
    const WRITE_CACHE_MIN_SHARD: u64 = 16 * derive.MiB;

    /// The write cache's bound settles to the knob's once the plane is
    /// complete (the packer exists: the eviction may promote): recovered
    /// residents over it leave in scan order through the drain.
    fn settleWriteCache(self: *DataPlane) void {
        const st = &(self.stage orelse return);
        if (st.cache.currentBytes() > st.bound) self.armDrain();
        st.cache.setBound(st.bound);
    }

    /// The component's gauge: the RESIDENT bytes (the records the memfd
    /// holds — a punched run is the kernel's again), never the sealed
    /// reservation. The sampler's tick is also where the bound follows the
    /// live budget.
    fn writeCacheGauge(ctx: *anyopaque) u64 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.rederiveWriteCache(budget.authority.budgetBytes());
        return staging.stats.current_staged_write_bytes.load();
    }

    /// The live bound for the authority's budget `budget_now`: the knob's
    /// percentage of `budget ÷ 0.7` (the machine's RAM over the live fleet
    /// share, or the cage's 0.8 scaled), never below the floor, capped by
    /// the memfd — the same law as the read cache's (`read_cache.rederive`).
    fn rederiveWriteCache(self: *DataPlane, budget_now: u64) void {
        const st = &(self.stage orelse return);
        if (budget_now == 0 or !st.cache.enabled()) return;
        const ram_proxy = budget_now / cache_mod.SOLO_BUDGET_TENTHS *| 10;
        st.cache.setBound(@min(@max(cache_mod.derivedBound(st.pct, ram_proxy, budget_now), WRITE_CACHE_FLOOR), st.bound));
    }

    /// The R5 shed (Red: the authority's target) and the high-water kick:
    /// ONE drain task runs `evictUntil` — the LRU tail promoted first,
    /// released as it leaves — off every writer's lock (a sink under a
    /// writer's layout lock would take another ino's: the lock law) and off
    /// the sampler's thread (a promotion is a DMA and a publish). The shed
    /// is one pass to the target; the bound is untouched.
    fn shedWriteCache(ctx: *anyopaque, target: u64) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const st = &(self.stage orelse return);
        _ = st.shed_target.fetchMin(target, .acq_rel);
        staging.stats.write_cache_budget_sheds.inc();
        self.armDrain();
    }

    fn armDrain(self: *DataPlane) void {
        const st = &(self.stage orelse return);
        if (st.drain_armed.swap(true, .acq_rel)) return;
        staging.stats.staging_pressure_kicks.inc();
        self.tasks.spawn(self.io, drainTask, .{self}) catch st.drain_armed.store(false, .release);
    }

    /// The drain: evict to the LOW water (three quarters of the bound) so
    /// a burst of stages lands without meeting the bound — or to the
    /// budget's shed target when one is pending, whichever is lower — in
    /// LRU order; a kept victim ends the pass (the next kick retries).
    /// The pass runs `promotion_width` evictors over disjoint stripes of
    /// the cache's shards (`Cache.evictShardsUntil`): each shard drains in
    /// its exact LRU order, and the promotions of different shards share
    /// their volume's flush (`staging.runPass`'s reason).
    fn drainTask(self: *DataPlane) Io.Cancelable!void {
        const st = &(self.stage orelse return);
        defer st.drain_armed.store(false, .release);
        const bound = st.cache.stats.bound_bytes.load();
        const shed = st.shed_target.swap(std.math.maxInt(u64), .acq_rel);
        self.beginPromotionBatch();
        const target = @min(bound - bound / WRITE_CACHE_DRAIN_DIVISOR, shed);
        const w = @min(st.pool.hooks.width, st.cache.shards.len);
        if (w <= 1) {
            _ = st.cache.evictUntil(target);
            return;
        }
        staging.stats.promotion_pass_concurrent.inc();
        var group: Io.Group = .init;
        for (0..w) |first| group.async(self.io, drainStripe, .{ st.cache, target, first, w });
        try group.await(self.io);
    }

    fn drainStripe(cache: *staging.WriteCache, target: u64, first: usize, stride: usize) void {
        _ = cache.evictShardsUntil(target, first, stride);
    }

    /// The bulk promotion passes' width (syncfs, dismount, the drain;
    /// `staging.runPass`): one promotion in flight per CPU — a promotion's
    /// CPU work (the transform, its commit's apply) runs between its two
    /// device waits (the tenant's DMA, the volume's flush), so the CPUs
    /// bound the overlap worth having, and the barrier coalescer answers
    /// each round's tenants on a volume with one flush.
    pub fn promotionPassWidth(facts: derive.Facts) usize {
        return @max(1, @as(usize, facts.cpus));
    }

    /// The high water that kicks the drain and the low water it drains to:
    /// 7/8 and 3/4 of the bound — a quarter of the bound of headroom is a
    /// burst's worth at the promotion's pace, an eighth the trigger's. The
    /// low water is the ring's (`staging.WRITE_CACHE_DRAIN_DIVISOR`): the
    /// ring-full episode closes at the same mark.
    const WRITE_CACHE_KICK_DIVISOR: u64 = 8;
    const WRITE_CACHE_DRAIN_DIVISOR = staging.WRITE_CACHE_DRAIN_DIVISOR;

    /// The write cache's descriptors for the supervisor (`mount` announces
    /// them beside the journal tails): the memfd, and the claim — or, after
    /// a handover, the connection the previous supervisor awaits the ack
    /// on (decision 0003 §CV); null with staging off.
    pub fn writeCacheFds(self: *const DataPlane) ?struct { memfd: linux.fd_t, claim: ?linux.fd_t, handover: ?linux.fd_t } {
        const st = &(self.stage orelse return null);
        return .{ .memfd = st.ram.memfd, .claim = st.ram.claim, .handover = st.ram.handover };
    }

    /// The handover's connection went to the supervisor (`mount` announced
    /// it): this end closes, so it lives only in flight and in the
    /// supervisor — a death of either before the ack closes it, and the
    /// previous supervisor keeps the ring (decision 0003 §CV).
    pub fn writeCacheAnnounced(self: *DataPlane) void {
        const st = &(self.stage orelse return);
        st.ram.closeHandover();
    }

    /// After the dismount pass: the write cache holds no record (every
    /// resident promoted or destroyed, every freed grain punched) — the
    /// supervisor may discard it. False with residents kept.
    /// THE RE-JOIN IN PLACE's data words (charter §5.5 "A live member
    /// evicted …"; decision 0003 §BS): the first thing this plane holds
    /// that its home shard's recovery of the evicted incarnation could not
    /// have landed — acked bytes in RAM or the write cache whose layout
    /// was never published, a packed tenant between reserve and commit —
    /// written into `buf`; null = nothing.
    pub fn unlandedWord(self: *DataPlane, buf: []u8) ?[]const u8 {
        if (!self.writeCacheDrained()) return "staged residents in the write cache (acked bytes never promoted)";
        var held: std.ArrayList(u64) = .empty;
        defer held.deinit(self.gpa);
        const holders = self.wp.custodyInos(self.gpa, &held) catch return "the write-side custody census could not be listed (out of memory)";
        if (holders.len != 0) return std.fmt.bufPrint(buf, "write-side custody on {d} ino(s) (acked bytes whose layout was never published)", .{holders.len}) catch "write-side custody";
        if (self.packer) |*p| if (p.tenantsInFlight() != 0) return "a packed tenant between its reserve and its commit";
        return null;
    }

    /// The evicted incarnation's cached views dropped at a re-join in
    /// place: the read cache's grains (their blocks may have been patched
    /// in place by the holder that recovered the files; no recall reached
    /// this mount meanwhile).
    pub fn dropIncarnationViews(self: *DataPlane) void {
        self.rp.grains.purgeAll();
    }

    pub fn writeCacheDrained(self: *DataPlane) bool {
        const st = &(self.stage orelse return true);
        return st.seg.live() == 0;
    }

    fn closeStaging(self: *DataPlane) void {
        if (self.stage) |*st| {
            st.cache.deinit();
            st.pool.deinit();
            st.seg.deinit();
            st.ram.release();
            self.stage = null;
        }
    }

    /// The dismount pass (charter §8 `umount`, §6.1 "the writing mount's
    /// clean unmount"): the pending promotions and detached uploads drain;
    /// every staged file promotes; the open packs seal DISMOUNT; the
    /// reclaimer drains. It runs while every arm the promotion mints and
    /// frees through is still LIVE — the grant plane (the allocator's mint
    /// source), the wire's foreign-layout and free-ship legs — so `mount`
    /// calls it BEFORE the wire plane stops; `close` runs it once if nobody
    /// did (a bring-up failure's unwind). A promotion that fails leaves its
    /// resident staged (never lost: the ring is durable, the next mount
    /// adopts it) and the pass is loud about it. A resident whose ino has
    /// no live inode, or whose layout does not name it, is destroyed here
    /// (`judgeAtDismount`): the ring release is the step AFTER a promotion's
    /// or a destroy's commit, outside the transaction, so a kill between
    /// the two leaves a record nothing names — kept, it is a `[C4]` orphan
    /// once its inode is gone (THE KILL MATRIX under two rings per queue).
    pub fn dismount(self: *DataPlane) void {
        if (self.dismounted) return;
        self.dismounted = true;
        const io = self.io;
        // Background sweeps stop at their next chunk boundary (the cursor
        // is durable; the next mount adopts what is left).
        self.sweeps_stop.store(true, .release);
        self.sweep_group.await(io) catch {};
        self.tasks.wait(io) catch {};
        self.wp.quiesce(io);
        if (self.stage) |*st| {
            if (staging.promoteAllAtDismount(self.gpa, io, &st.seg, st.pool.hooks)) |t| {
                if (t.kept != 0) {
                    log.err("dismount promotion: {d} staged file(s) ({d} B) promoted, {d} FAILED — the failed residents stay in the staging ring (readable here, zeros elsewhere) until the next mount of this host promotes them; {d} corpse record(s) and {d} unnamed record(s) destroyed", .{ t.promoted, t.promoted_bytes, t.kept, t.corpses, t.unnamed });
                } else {
                    log.info("dismount promotion: {d} staged file(s) ({d} B) promoted, 0 failed; {d} corpse record(s) and {d} unnamed record(s) destroyed", .{ t.promoted, t.promoted_bytes, t.corpses, t.unnamed });
                }
            } else |e| log.err("dismount promotion pass: {s}", .{@errorName(e)});
            // The freed grains punched: a drained ring holds no data (the
            // supervisor discards it).
            st.seg.sweepDirty();
        }
        if (self.packer) |*p| p.sealAll();
        _ = self.reclaimer.drainSync(io);
    }

    /// Close after the dismount pass: the reclaimer stops; the paths, the
    /// devices and the allocators close — every step before the backend's
    /// final checkpoint.
    pub fn close(self: *DataPlane) void {
        const io = self.io;
        self.backend.bindCustody(null);
        self.dismount();
        self.reclaimer.closeAtDismount();
        self.reclaimer.stopAndJoin(io);
        self.lane_group.await(io) catch {};
        self.rp.deinit();
        self.wp.deinit(io);
        if (self.packer) |*p| p.deinit();
        self.closeStaging();
        self.closeTransform();
        for (self.devs[0..self.vols.n()]) |d| if (d) |dev| dev.closeAtDismount();
        self.closeVolumes(self.vols.n());
        self.zcrx_registry.deinit();
        self.reclaimer.deinit();
        self.gpa.free(self.durable_marks);
        self.rt.deinit();
        self.windows.deinit();
        self.sweeps.deinit(self.gpa);
        self.releaseAllCustodyQuota();
        self.custody_quota.deinit(self.gpa);
        self.cross.deinit();
        self.view.deinit();
        self.size_epochs.deinit();
        self.publish_scratch.deinit();
        self.gpa.destroy(self);
    }

    /// The session armed: the direct-store face and the zc legs.
    pub fn armSession(self: *DataPlane, face: ?HeldStoreFace, zero_copy: bool, read_zc_serve: bool) void {
        self.held_store = face;
        self.ladder.direct_leg_armed = zero_copy and self.passthrough;
        self.ladder.fd_source_armed = zero_copy and read_zc_serve and self.rp.pool.fd != null;
        log.info("data plane: session armed — held-slot direct store {s}, direct device leg {s}, fd-source probe serve {s}", .{ if (face != null) "ON" else "off", if (self.ladder.direct_leg_armed) "ON" else "off", if (self.ladder.fd_source_armed) "ON" else "off" });
    }

    // ---- the data face (kv_fs's duck-typed `Data`) ----

    pub fn hasVolumes(self: *const DataPlane) bool {
        return self.vols.n() != 0;
    }

    pub fn stagingOn(self: *const DataPlane) bool {
        return self.stage != null;
    }

    pub fn blockSize(self: *const DataPlane) u64 {
        return self.block_size;
    }

    pub fn inlineMax(self: *const DataPlane) u64 {
        return self.inline_max;
    }

    pub fn geometry(self: *const DataPlane) layout.Geometry {
        return self.geo;
    }

    /// Inline-map entries the record cap holds: `(cap − xattr envelope −
    /// header) / entry` — past it the block-map tree crossing is owed.
    pub fn inlineMapCap(self: *const DataPlane) u32 {
        const cap = record.xattrValueCap(self.backend.nodeSize());
        const fixed = 1 + layout.LAYOUT_XATTR_NAME.len + layout.LAYOUT_HEADER_LEN + 4;
        return @intCast((cap - fixed) / layout.MAP_ENTRY_WIRE_LEN);
    }

    pub fn kvmapChunk(self: *const DataPlane) u32 {
        return self.kvmap_chunk;
    }

    /// Stamp `BLOCK_MAP_TREE` on every metadata volume before publishing
    /// `TREE_BLOCK_MAP` records (idempotent ratchet).
    pub fn stampBlockMapTree(self: *DataPlane) Error!void {
        self.backend.stampBlockMapTree() catch |e| return KvBackend.coreError(e);
    }

    /// Seal an open pack block before taking a CoW clone pin on one of its
    /// tenants (call outside the `(3.7)` layout lock per RES-1 so the seal's
    /// census `refcount + released == committed + inflight + 1` stays exact).
    pub fn sealOpenPackForClone(self: *DataPlane, m: Mapping) void {
        if (!m.whole_block) if (self.packer) |*p| {
            _ = p.sealBlock(m.vol_tag, m.offset);
        };
    }

    /// Clone-side W1 pin (`BlockAllocator.pinBlockRetrying`): raises the RAM
    /// refcount `N → N + 1` with SeqCst incarnation validation so concurrent
    /// W1 patches immediately fall back to CoW. Returns `false` if the block
    /// is untracked on this mount (e.g. a foreign daemon's grant) or unstable.
    pub fn pinForClone(self: *DataPlane, m: Mapping) bool {
        if (!m.whole_block) if (self.packer) |*p| {
            if (p.isOpenBlock(m.vol_tag, m.offset)) return false;
        };
        const v = self.vols.byTag(m.vol_tag) orelse return false;
        return v.alloc.pinBlockRetrying(v.alloc.idxOf(m.offset)) == .pinned;
    }

    /// Roll back a pin acquired by `pinForClone` when a clone tx aborts before
    /// committing.
    pub fn unpinForClone(self: *DataPlane, m: Mapping) void {
        const v = self.vols.byTag(m.vol_tag) orelse return;
        v.alloc.unpin(v.alloc.idxOf(m.offset));
    }

    /// Drop cached layout/kvmap state for `ino` after a direct map mutation
    /// (clone / copy_file_range).
    pub fn invalidateMapCache(self: *DataPlane, ino: u64) void {
        self.view.forget(ino);
        self.windows.invalidate(ino);
    }

    pub fn refsSeam(self: *DataPlane) layout.RefsSeam {
        return .{ .ctx = self, .stage_add = &refsStageAdd, .stage_release = &refsStageRelease };
    }

    pub fn isPassthrough(self: *const DataPlane) bool {
        return self.passthrough;
    }

    fn refsStageAdd(_: *anyopaque, t: *tx_mod.KvTx, op: layout.RefOp) Allocator.Error!void {
        try block_refs.stageOps(t, &.{block_refs.taken(.{ .vol_tag = op.vol_tag, .block_idx = op.block_idx, .owner_ino = op.owner_ino, .block_index = op.block_index })});
    }

    fn refsStageRelease(_: *anyopaque, t: *tx_mod.KvTx, op: layout.RefOp) Allocator.Error!void {
        try block_refs.stageOps(t, &.{block_refs.released(.{ .vol_tag = op.vol_tag, .block_idx = op.block_idx, .owner_ino = op.owner_ino, .block_index = op.block_index })});
    }

    /// The filesystem publishes an inode's shape — the INODE's size and the
    /// layout class — at every layout publish and size change; the
    /// queue-thread gates (the W1 hold gate, the shared-mode probe) read
    /// it. It is the ONE publisher of the size: the plane's own map merges
    /// know the layout's data-reach floor, which can exceed the inode's
    /// size (a block landed whole under a sub-block EOF), and a shape
    /// above the inode admits a Shared write that extends the file under
    /// a shared guard — two such
    /// writes race their size Δs (field overwrite, not max) and the file
    /// ends shorter than its last write.
    pub const ClaimSource = struct {
        ctx: *anyopaque,
        claimOf: *const fn (ctx: *anyopaque, ino: u64) u64,
    };

    pub fn bindClaims(self: *DataPlane, src: ?ClaimSource) void {
        self.claims = src;
    }

    pub fn forgetShape(self: *DataPlane, ino: u64) void {
        lease_epoch.recallWrites(ino);
        self.size_epochs.forget(ino);
        self.clearForeignMergedReach(ino);
        self.view.forget(ino);
    }

    /// A size-setting commit of `ino` is about to land (the truncate, the
    /// O_TRUNC open: under their exclusive guards, before the commit): every
    /// raise formed before this moment is stale (`sizeSetSince`).
    pub fn noteSizeSet(self: *DataPlane, ino: u64) Allocator.Error!void {
        self.clearForeignMergedReach(ino);
        return self.size_epochs.bump(ino);
    }

    /// Whether a size-setting commit of `ino` landed since `seen` — the
    /// epoch a write's landing stamped into its outcome (`write_admit.
    /// Outcome.size_epoch`). The write's postlude raises no size on true:
    /// the truncate clipped the bytes its end would name.
    pub fn sizeSetSince(self: *DataPlane, ino: u64, seen: u64) bool {
        return self.size_epochs.setSince(ino, seen);
    }

    /// The per-ino layout lock, level (3.7) (module doc). kv_fs takes it
    /// through the data face around its truncate / corpse transactions,
    /// BEFORE its 4a set and released after the commit landed; the plane's
    /// own sections take it inside.
    pub fn lockLayout(self: *DataPlane, io: Io, ino: u64) layout.LayoutLocks.Guard {
        // A layout RMW of the inode (every publish, any origin): its direct
        // WRITE leases are recalled before the lock (decision 0003 §AY).
        lease_epoch.recallWrites(ino);
        return self.locks.layouts.acquire(io, ino);
    }

    /// Whether a HELD slot may ride the write path unmaterialized (the
    /// session installed the direct-store face).
    pub fn canStoreHeld(self: *const DataPlane) bool {
        return self.held_store != null;
    }

    /// THE striped write: the handler's level-1 admission passed through
    /// as `class`; `file` is the layout view the caller read.
    pub fn write(self: *DataPlane, io: Io, ino: u64, offset: u64, payload: write_admit.Payload, class: op_guard.Class, file: seams.FileView, park_hook: ?write_admit.ParkHook) write_admit.Error!write_admit.Outcome {
        return self.wp.write(io, .{ .ino = ino, .offset = offset, .payload = payload, .class = class, .file = file, .park_hook = park_hook });
    }

    /// A striped truncate-up's extension law (decision 0003 §AL): the
    /// mapped EOF block's `[old_size, min(new_size, its end))` written as
    /// zeros (`write_admit.WritePath.zeroExtension`), landed by the
    /// caller's custody flush before its size commit.
    pub fn zeroExtension(self: *DataPlane, io: Io, ino: u64, old_size: u64, new_size: u64) write_admit.Error!void {
        return self.wp.zeroExtension(io, ino, .{ .kind = .striped, .size = old_size, .map_resident = true }, new_size);
    }

    // ---- fallocate's block-level acts (charter §6.6; decision 0003 §BH) ----

    pub const Reserved = write_admit.WritePath.Reserved;

    /// The reservation of `[first, last]` (`WritePath.reserveRange`): every
    /// hole bound to a fresh UNWRITTEN block; with `zero_existing` every
    /// written block flipped to its unwritten twin (ZERO_RANGE).
    pub fn reserveBlocks(self: *DataPlane, io: Io, ino: u64, first: u32, last: u32, zero_existing: bool) write_admit.Error!Reserved {
        return self.wp.reserveRange(io, ino, first, last, zero_existing);
    }

    /// PUNCH_HOLE's whole blocks: every binding of `[first, last]` leaves
    /// the map (`MapSeam.punch`, one tx per `max_displaced` of them) and is
    /// freed after its tx landed (RES-1); the blocks freed.
    pub fn punchBlocks(self: *DataPlane, io: Io, ino: u64, first: u32, last: u32) Error!u64 {
        var freed: u64 = 0;
        while (true) {
            var out = self.mapSeam().punch(ino, first, last) catch |e| return mapVerbError(e);
            if (out.n_displaced == 0) return freed;
            for (out.slice()) |d| self.purgeSeam().purge(d);
            self.freeBindings(io, out.slice());
            out.dropHolds();
            freed += out.n_displaced;
        }
    }

    pub const Shift = seams.MapSeam.Shift;
    pub const ShiftError = Error || error{Unsupported};

    /// COLLAPSE_RANGE / INSERT_RANGE at the block grain (`MapSeam.shift`):
    /// the map re-indexed in one tx, a collapse's removed blocks freed
    /// after it; `Unsupported` = EOPNOTSUPP (the map stands).
    pub fn shiftBlocks(self: *DataPlane, io: Io, ino: u64, s: Shift) ShiftError!u64 {
        var out = self.mapSeam().shift(ino, s) catch |e| return switch (e) {
            error.Unsupported => error.Unsupported,
            else => |m| mapVerbError(m),
        };
        for (out.slice()) |d| self.purgeSeam().purge(d);
        self.freeBindings(io, out.slice());
        out.dropHolds();
        self.view.forget(ino);
        self.windows.invalidate(ino);
        return out.n_displaced;
    }

    fn mapVerbError(e: seams.MergeError) Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NotFound => error.FileNotFound,
            error.WriterGuardFenced => error.WriterGuardFenced,
            error.FencingTokenExpired, error.Transient, error.BlockConflict, error.QuotaExceeded => error.InputOutput,
        };
    }

    /// What the map binds at `block` (the handler's edge law: a hole or a
    /// reservation reads zeros already, so a PUNCH/ZERO edge inside one
    /// writes nothing).
    pub const Bound = enum { hole, reserved, written };

    pub fn boundAt(self: *DataPlane, ino: u64, block: u32) Bound {
        const m = self.rawBinding(ino, block) orelse return .hole;
        return if (m.unwritten) .reserved else .written;
    }

    /// Zeros over `[offset, offset + len)` through the write admission
    /// (`WritePath.writeZeros`): a PUNCH/ZERO edge inside a written block.
    pub fn zeroRange(self: *DataPlane, io: Io, ino: u64, offset: u64, len: u64, size: u64) write_admit.Error!void {
        return self.wp.writeZeros(io, ino, offset, len, .{ .kind = .striped, .size = size, .map_resident = true });
    }

    /// The ordered law's floor (decision 0003 §AL.5):
    /// `write_admit.WritePath.custodyFloor`.
    pub fn custodyFloor(self: *DataPlane, io: Io, ino: u64) u64 {
        return self.wp.custodyFloor(io, ino);
    }

    /// The ordered law's data barrier for a batch of size claims
    /// (`fsync.barrierInos`).
    pub fn barrierData(self: *DataPlane, io: Io, claimants: []const u64) Error!void {
        fsync_mod.barrierInos(self.wp.fsyncCtx(), io, claimants) catch |e| return switch (e) {
            error.WriterGuardFenced => error.WriterGuardFenced,
            error.Held => error.Held,
            error.VolumeFailed => error.VolumeFailed,
            error.OutOfMemory => error.OutOfMemory,
            error.NoSpaceLeft, error.InputOutput, error.IntentBarrierFailed, error.MetaBarrierFailed => error.InputOutput,
        };
    }

    /// THE read of any layout kind into `dest` (the reply window;
    /// `registered` = the device may DMA straight into it; `pre_info` =
    /// optional header already resolved by `KvFs.read` under `op_guard`).
    pub fn read(self: *DataPlane, io: Io, ino: u64, offset: u64, dest: []u8, registered: bool, odirect: bool, pre_info: ?read_path.FileInfo) Error!usize {
        const fault0 = self.resolveFaultEpoch(ino);
        const n = self.rp.read(io, ino, offset, dest.len, .{ .buf = dest, .registered = registered }, .{ .odirect = odirect, .pre_info = pre_info }) catch |e| {
            return if (self.resolveFaultEpoch(ino) != fault0) self.faultedRead() else e;
        };
        // A binding resolved while the row moved may be a fabricated hole.
        if (self.resolveFaultEpoch(ino) != fault0) return self.faultedRead();
        return n;
    }

    fn faultedRead(_: *DataPlane) Error {
        stats.foreign_resolve_eio_reads.inc();
        return error.InputOutput;
    }

    fn faultRow(self: *DataPlane, ino: u64) *Atomic(u64) {
        return &self.resolve_faults[@intCast(dlm.splitmix64(ino) % RESOLVE_FAULT_ROWS)];
    }

    /// The ino's resolve-fault epoch (`resolve_faults`).
    pub fn resolveFaultEpoch(self: *DataPlane, ino: u64) u64 {
        return self.faultRow(ino).load(.monotonic);
    }

    /// A foreign binding the holder's token could not serve: the row moves
    /// BEFORE the seam returns its hole (program order in the resolving op;
    /// the bump's relaxed RMW is all a same-op reader needs). Returns `e`.
    fn noteResolveFault(self: *DataPlane, ino: u64, e: Error) Error {
        self.bumpResolveFault(ino);
        return e;
    }

    fn bumpResolveFault(self: *DataPlane, ino: u64) void {
        _ = self.faultRow(ino).fetchAdd(1, .monotonic);
        stats.foreign_resolve_faults.inc();
    }

    /// ONE whole-block image landed on a fresh block (the promotion to
    /// striped / the own-block arm): placement by the router, the mint, the
    /// transform, the DMA — the proof minted by the completion — and the
    /// volume's barrier over it (`promotionBarrier`: DUR-1, the block is on
    /// stable storage before any layout names it). The caller publishes the
    /// layout naming `mapping` in its own transaction and calls
    /// `abandonOwnBlock` if that fails.
    pub fn ownBlock(self: *DataPlane, io: Io, ino: u64, image: []const u8) Error!OwnBlock {
        if (image.len > self.block_size) return error.FileTooBig;
        const tag = (self.rt.pickVolume() catch return error.OutOfMemory) orelse return error.NoSpaceLeft;
        const stored = try self.transformWrite(tag, image);
        defer stored.release(self);
        return self.ownBlockStored(io, ino, tag, stored.bytes);
    }

    /// `ownBlock` from an image already transformed for `tag` (the
    /// promotion transforms ONCE to pick its arm, then lands that image).
    fn ownBlockStored(self: *DataPlane, io: Io, ino: u64, tag: u64, stored: []const u8) Error!OwnBlock {
        const v = self.vols.byTag(tag) orelse return error.InputOutput;
        const minted = enospc.allocateWithValve(v.alloc, io, enospc.Valve.fromReclaimer(self.reclaimer)) catch |e| return switch (e) {
            error.StorageFull => error.NoSpaceLeft,
            error.ReadOnly => error.ReadOnlyFileSystem,
            error.PlaneRefused, error.NotFree => error.InputOutput,
        };
        // A live owner until the caller's publish lands or the mint returns
        // (decision 0003 §AH.1): `ownBlockPublished` / `abandonOwnBlock`.
        v.alloc.holdInflight(minted.idx);
        errdefer v.alloc.dropInflight(minted.idx);
        var guard = block_alloc.MintedBlockGuard.init(v.alloc, minted);
        errdefer guard.abandon();
        if (self.test_own_block_poison) try self.poisonMint(tag, minted.offset);
        var held_gen: u62 = 0;
        self.deviceWrite(tag, minted.offset, stored, &held_gen) catch |e| return mapDma(e);
        try self.promotionBarrier(io, v);
        v.alloc.publishBlock(minted.idx);
        guard.disarm();
        stats.own_block_dmas.inc();
        // The bytes the DMA landed — a transformed image's stored length,
        // grain-padded — so the device-write ledger closes (decision 0003 §AK.6).
        stats.own_block_dma_bytes.add(layout.ceilGrain(stored.len));
        self.wp.touched.stampOrdinal(ino, v.ordinal);
        // The proof names what the DMA landed: a whole-block DMA is the
        // complete payload or image by construction, so `DmaProof.covers`
        // takes it from the slot's start at any grain-padded length (a
        // sub-block image — an inline file promoting at its first write past
        // `inline_max` — and a transformed image shorter than the chunk both
        // publish; the tail of a fresh mint is unnamed and never read).
        return .{ .mapping = Mapping.wholeBlock(tag, minted.offset, minted.stamp), .proof = .{ .vol_tag = tag, .offset = minted.offset, .len = layout.ceilGrain(stored.len), .completed_ns = clock.monotonicNs() }, .alloc = v.alloc, .idx = minted.idx };
    }

    /// DUR-1 for the promotion arms (charter §6.1 "block I/O before the
    /// metadata type flip"; `fsync.BarrierCoalescer`): the volume the
    /// promotion DMA'd onto is flushed BEFORE the layout naming the block
    /// publishes, so a publish the journal's cadence makes durable never
    /// names bytes a power cut took from the device's volatile cache. One
    /// flush per batch of concurrent promotions; a write-through volume
    /// owes none.
    fn promotionBarrier(self: *DataPlane, io: Io, v: *const seams.VolumeInfo) Error!void {
        if (!v.write_cache_volatile) {
            stats.promotion_barrier_write_through_skips.inc();
            return;
        }
        stats.promotion_barriers.inc();
        return self.promotion_barriers[v.ordinal].request(io, self.deviceSeam(), v.vol_tag, &stats.promotion_barriers_coalesced);
    }

    /// `SQUEEZEFS_TEST_OWN_BLOCK_POISON`: the minted block whole as 0xAA —
    /// the previous owner's bytes the image grain lands over.
    fn poisonMint(self: *DataPlane, tag: u64, offset: u64) Error!void {
        const buf = self.gpa.alignedAlloc(u8, .fromByteUnits(layout.GRAIN), @intCast(self.block_size)) catch return error.OutOfMemory;
        defer self.gpa.free(buf);
        @memset(buf, 0xAA);
        var held_gen: u62 = 0;
        self.deviceWrite(tag, offset, buf, &held_gen) catch |e| return mapDma(e);
    }

    /// A FIFO-hold seam's path (`SQUEEZEFS_TEST_PROMOTION_HOLD`,
    /// `SQUEEZEFS_TEST_RING_RELEASE_HOLD`, `SQUEEZEFS_TEST_DATA_WRITE_HOLD`);
    /// `off` (the rows' default) = no hold.
    fn holdPath(env: *const std.process.Environ.Map, comptime key_name: []const u8) ?[]const u8 {
        const raw = knobs.parseStr(env.get(key_name)) orelse return null;
        return if (std.mem.eql(u8, raw, "off")) null else raw;
    }

    /// The FIFO hold: park until a writer opens `path` (the test's release).
    /// `SQUEEZEFS_TEST_PROMOTION_HOLD`: the mount's first promotion, between
    /// its census lease and its locks — the window a newer write of the file
    /// re-stages the resident in. `SQUEEZEFS_TEST_RING_RELEASE_HOLD`: the
    /// mount's first ring release off a committed publish, before the
    /// record leaves — the window a sync point meets a record the layout no
    /// longer names in.
    fn holdOnFifo(io: Io, comptime key_name: []const u8, what: []const u8, ino: u64, path: []const u8) void {
        log.info("{s} of ino {d}: " ++ key_name ++ " — holding until a writer opens {s}", .{ what, ino, path });
        const f = Io.Dir.cwd().openFile(io, path, .{}) catch |e| {
            log.warn("{s} of ino {d}: the " ++ key_name ++ " hold could not open {s} ({t}); not holding", .{ what, ino, path, e });
            return;
        };
        f.close(io);
    }

    /// The publish failed: the never-published mint returns, then its
    /// in-flight registration drops.
    pub fn abandonOwnBlock(self: *DataPlane, ob: OwnBlock) void {
        _ = self;
        ob.alloc.abandonUnpublished(ob.idx);
        ob.alloc.dropInflight(ob.idx);
    }

    /// The publish naming the own block landed: the mint's in-flight
    /// registration drops (the layout references the block now).
    pub fn ownBlockPublished(self: *DataPlane, ob: OwnBlock) void {
        _ = self;
        ob.alloc.dropInflight(ob.idx);
    }

    // @anchor:ops_jobs_republish — the ONE mover's layout primitive (rung 8).

    pub const RepublishError = error{ Superseded, InputOutput, OutOfMemory };

    /// THE MOVER's republish (charter §8 "copy-then-republish via ONE mover
    /// primitive"; `ops/lifecycle/mover.zig` step 8): under the (3.7)
    /// layout lock read the record, require the entry at `block_index` to
    /// name `expected` (same reference AND the same window — the decoration
    /// `rel_off/len` is preserved verbatim), swap it for `new` and publish
    /// in ONE tx whose named-reference diff stages `+dst −src` for this
    /// owner. A mismatch (a foreground write replaced the mapping, a
    /// truncate pruned it, a clone re-staged the tenant) is `Superseded` —
    /// the contractual no-op. The expected-binding compare under the lock
    /// is strictly stronger than a fencing token (an expected-mismatch IS
    /// the supersession witness). The caller frees the displaced source
    /// through `freeBindings` AFTER this returns (RES-1). A block-map-tree
    /// (kvmap) head is republished through the window merge's own
    /// transaction shape, which the sweep owns — refused `Superseded` here
    /// so the mover defers and the census re-plans once the window has
    /// folded (never a lost binding).
    pub fn republishBinding(self: *DataPlane, io: Io, ino: u64, block_index: u32, expected: Mapping, new: Mapping, proof: layout.DmaProof) RepublishError!void {
        const gpa = self.gpa;
        const lock = self.lockLayout(io, ino);
        defer lock.release(io);
        const rec = (self.layoutRecord(ino) catch return error.InputOutput) orelse return error.Superseded;
        defer gpa.free(rec.value);
        const prev = layout.XattrLayout.decode(rec.value, self.geo) catch return error.InputOutput;
        var entries: std.ArrayList(layout.MapEntryWire) = .empty;
        defer entries.deinit(gpa);
        const next: layout.Layout = switch (prev.kind) {
            .packed_ => blk: {
                // The tenant IS the durable copy (a packed layout carries no
                // inline map — `lookup` answers null there and read every
                // pack move as Superseded: 5,110 stale-token no-ops over a
                // 20-tenant drain before this, rung 8).
                if (block_index != 0) return error.Superseded;
                const cur = prev.durableCopy() orelse return error.Superseded;
                if (!cur.sameRef(expected, self.chunk) or cur.rel_off != expected.rel_off or cur.len != expected.len) return error.Superseded;
                break :blk layout.Layout.packedTenant(prev.size, prev.file_id, new);
            },
            .striped => blk: {
                if (prev.isKvmap()) {
                    // The block-map tree: ONE window put of the one index
                    // (`+dst −src` in the same tx, the window store's own
                    // shape — a drain moves a kvmap-mapped file block by
                    // block through it, rung 8). The sweep cursor's
                    // invariant stands: an index at/above a live cursor is
                    // the sweep's, not a mover's.
                    const head = prev.kvmapHead().?;
                    if (head.sweep) |k| if (block_index >= k) return error.Superseded;
                    const cur = (kvmap.lookup(self.mapStore(), gpa, ino, block_index, self.chunk) catch return error.InputOutput) orelse return error.Superseded;
                    if (!cur.sameRef(expected, self.chunk) or cur.rel_off != expected.rel_off or cur.len != expected.len or cur.whole_block != expected.whole_block) return error.Superseded;
                    const t = self.backend.begin(@src()) catch return error.OutOfMemory;
                    var out: seams.MergeOutcome = .{};
                    const insert = [_]seams.MapInsert{.{ .block = block_index, .binding = new }};
                    kvmap.stageWindow(self.mapStore(), gpa, t, ino, &insert, self.chunk, &out) catch |e| {
                        self.backend.abandon(t);
                        return switch (e) {
                            error.OutOfMemory => error.OutOfMemory,
                            else => error.InputOutput,
                        };
                    };
                    self.backend.commit(t) catch |e| return switch (e) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.InputOutput,
                    };
                    self.windows.invalidate(ino);
                    stats.layout_republishes.inc();
                    return;
                }
                var found = false;
                for (prev.entries) |e| {
                    if (e.block() != block_index) {
                        try entries.append(gpa, e);
                        continue;
                    }
                    const cur = Mapping.decode(e.mapping, self.chunk) catch return error.InputOutput;
                    if (!cur.sameRef(expected, self.chunk) or cur.rel_off != expected.rel_off or cur.len != expected.len or cur.whole_block != expected.whole_block) return error.Superseded;
                    try entries.append(gpa, (layout.MapEntry{ .block = block_index, .mapping = new }).encode());
                    found = true;
                }
                if (!found) return error.Superseded;
                break :blk layout.Layout.stripedInline(prev.size, entries.items);
            },
            .inline_, .staged => return error.Superseded,
        };
        const t = self.backend.begin(@src()) catch return error.OutOfMemory;
        layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = rec.coll_seq, .prev = prev, .layout = next, .proofs = &.{proof} }, self.refsSeam(), self.geo) catch |e| {
            self.backend.abandon(t);
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InputOutput,
            };
        };
        self.backend.commit(t) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
        stats.layout_republishes.inc();
    }

    /// Terminal frees AFTER a landed transaction (RES-1): displaced and
    /// destroyed bindings through the reclaimer's ladder. Each is a release
    /// its site holds in flight from before its commit until after this
    /// free (decision 0003 §AH.1) — one reaching here unheld was a window an
    /// online census read as leaked.
    pub fn freeBindings(self: *DataPlane, io: Io, bindings: []const Mapping) void {
        for (bindings) |b| {
            stats.bindings_freed.inc();
            if (self.vols.byTag(b.vol_tag)) |v| if (!v.alloc.inflightContains(v.alloc.idxOf(b.offset))) {
                stats.release_free_unheld.fire("a released binding reached its free with no in-flight registration");
            };
            // A tenant of a pack still OPEN leaves through the packer (the
            // pin arithmetic counts it); everything else runs the ladder.
            if (self.packer) |*p| if (p.releaseOpenTenant(b)) continue;
            _ = self.reclaim_free.seam().free(io, b);
        }
    }

    // ---- the reclaimer's durability gate (charter §6.2; `reclaim`'s hold) ----

    const durable_gate_vtable: reclaim.DurableGate.VTable = .{ .seal = &durableSeal, .sealed = &durableSealed, .force = &durableForce };

    /// Every member's reservation high-water mark now (under the hold lock).
    fn durableSeal(ctx: *anyopaque) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.backend.durabilityMarks(self.durable_marks);
    }

    fn durableSealed(ctx: *anyopaque) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return self.backend.marksDurable(self.durable_marks);
    }

    /// An fsync of the metadata set: every member's barrier pulled now and
    /// waited for (it waits, never refuses — 0003 §BO.1).
    fn durableForce(ctx: *anyopaque) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.backend.fsync() catch return false;
        return true;
    }

    /// A non-holder's SHIPPED free of a tenant of one of this holder's OPEN
    /// packs (its write displaced the tenant: the foreign promotion of a
    /// packed file) leaves through the packer as a local free does
    /// (`freeBindings`), so the pin arithmetic counts it; the ladder alone
    /// lowered the refcount the seal's census reads (`pack_pin_refcount_
    /// drift` at the dismount seal). True iff the block is an open pack's.
    pub fn releaseShippedOpenTenant(self: *DataPlane, vol_tag: u64, offset: u64) bool {
        if (self.packer) |*p| return p.releaseOpenTenant(.{ .vol_tag = vol_tag, .offset = offset });
        return false;
    }

    /// The in-flight registrations of releases on this mount's volumes
    /// (decision 0003 §AH.1): taken before a releasing commit, dropped after
    /// the frees (`dropReleases`) or on the path that abandons the release.
    pub fn releaseHolds(self: *DataPlane) seams.ReleaseHolds {
        return self.reclaim_free.holds();
    }

    pub fn holdReleases(self: *DataPlane, entries: []const layout.MapEntry) void {
        const h = self.releaseHolds();
        for (entries) |e| h.hold_fn(h.ctx, e.mapping);
    }

    pub fn dropReleases(self: *DataPlane, entries: []const layout.MapEntry) void {
        const h = self.releaseHolds();
        for (entries) |e| h.drop_fn(h.ctx, e.mapping);
    }

    pub fn dropFreedReleases(self: *DataPlane, entries: []const layout.MapEntry) void {
        const h = self.releaseHolds();
        const f = h.drop_freed_fn orelse h.drop_fn;
        for (entries) |e| f(h.ctx, e.mapping);
    }

    /// The bindings a release frees after its commit, freed then their
    /// holds dropped (the holds were taken before the commit).
    fn freeReleased(self: *DataPlane, io: Io, bindings: []const Mapping) void {
        self.freeBindings(io, bindings);
        self.releaseHolds().dropFreed(bindings);
    }

    fn localDurableRefcount(ctx: *anyopaque, vol_tag: u64, idx: u64) u32 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return block_refs.refcount(self.refs_store, self.gpa, vol_tag, idx) catch 0;
    }

    /// Switch this mount from solo single-scope packing (`scope = 0`) to
    /// KD-SYM-8 per-slot scoping once a peer joins, sealing any open solo packs.
    pub fn notePeered(self: *DataPlane) void {
        if (!self.peered.swap(true, .acq_rel)) {
            if (self.packer) |*p| _ = p.sealScope(self.scope, .drain);
        }
    }

    /// Pack scope key for routing `slot` (charter §5.5 KD-SYM-8):
    /// `(meta_volume << 32) | forest_slot` on a peered armed symmetric set so
    /// every tenant of a pack block lives in ONE slot tree; scope 0 while solo
    /// (or unarmed) so a single-node mount avoids opening 64×D half-empty packs.
    pub fn packScopeForSlot(self: *const DataPlane, slot: u16) u64 {
        if (!self.backend.volumes[0].slots.armed or !self.peered.load(.acquire)) return self.scope;
        const meta_vol: u32 = self.backend.volumeIndexOfSlot(slot);
        const fs: u32 = route_table.forestSlotOf(slot);
        return pack.packScopeKey(meta_vol, fs);
    }

    /// Pack scope key for effective key inode `ino`.
    pub fn packScopeForIno(self: *const DataPlane, ino: u64) u64 {
        return self.packScopeForSlot(route_table.slotOfEffective(ino));
    }

    /// A truncate begins: every write-side custody of `ino` lands or drops
    /// — so the layout the caller clips is the whole truth.
    pub fn flushCustody(self: *DataPlane, io: Io, ino: u64) void {
        self.wp.settleCustody(io, ino);
    }

    /// THE DELETE (the owner's ruling 2026-11-02, decision 0003 §DC): the
    /// final FORGET of `ino` at nlink 0 (`kv_fs.forget`, on the FUSE drain
    /// worker — never a park). No fd, mmap or lookup reaches its bytes
    /// again, so they are discarded, never landed: marked, its parked
    /// blocks dropped where their guard is free (`WritePath.noteDeleted`),
    /// and every landing point and promotion drops what it meets of it
    /// until its destroy.
    pub fn discardAtDelete(self: *DataPlane, ino: u64) void {
        // Nothing parked and no write cache: nothing to discard or decline.
        if (self.stage == null and !self.wp.table.mayHoldIno(ino)) {
            self.releaseCustodyQuota(ino, true);
            return;
        }
        self.wp.noteDeleted(self.io, ino);
        self.releaseCustodyQuota(ino, true);
    }

    /// The destroy's settle of a deleted file (`kv_fs.destroyCorpses` (1),
    /// before its plan): the striped custody (`WritePath.settleDeleted`)
    /// and the write cache's resident `staged` names — released with its
    /// claim on the store, never promoted — then the mark leaves.
    pub fn discardAtDestroy(self: *DataPlane, io: Io, ino: u64, striped: bool, staged: ?staging.StagingKey) void {
        defer self.wp.unmarkDeleted(ino);
        defer self.releaseCustodyQuota(ino, false);
        if (!striped and staged == null) {
            self.wp.discardParked(io, ino, .blocking);
            return;
        }
        // Marked across the settle: a promotion or a landing that meets the
        // ino meanwhile drops it too (a deferred judgement marked nothing).
        self.wp.markDeleted(ino);
        if (striped) self.wp.settleDeleted(io, ino) else self.wp.discardParked(io, ino, .blocking);
        if (staged) |k| self.discardResident(k);
    }

    /// The destroy found `ino` no corpse to settle (no record, or a link
    /// raised its count): the delete's mark leaves.
    pub fn clearDeleted(self: *DataPlane, ino: u64) void {
        self.wp.unmarkDeleted(ino);
    }

    /// A deleted file's resident leaves the ring with its claim — whatever
    /// generation is resident: nothing writes a deleted file.
    fn discardResident(self: *DataPlane, k: staging.StagingKey) void {
        const st = &(self.stage orelse return);
        const lease = st.seg.get(k) orelse return;
        const generation = lease.generation();
        const len = lease.bytes().len;
        lease.release();
        if (!staging.releaseStaged(&st.pool, &st.seg, st.cache, k, generation)) return;
        staging.stats.discard_at_delete_residents.inc();
        staging.stats.discard_at_delete_resident_bytes.add(len);
    }

    /// RELEASE (the no-open posture: a FLUSH that found custody, or the
    /// idle drain of an owed ino): the write-back class drains (parked
    /// blocks flush, the overlay drains, the epoch closes).
    pub fn releaseIno(self: *DataPlane, io: Io, ino: u64) void {
        self.wp.flushIno(io, ino);
    }

    /// The unmount's landing pass (charter §8 `umount`): every ino holding
    /// write-side custody drains as at its RELEASE (`WritePath.flushAll`),
    /// before the filesystem's dismount sweep journals the size claims
    /// behind it.
    pub fn flushAllCustody(self: *DataPlane, io: Io) void {
        self.wp.flushAll(io);
    }

    /// The no-open FLUSH's try-only probe (decision 0003 §AF): whether
    /// `releaseIno` would land anything for `ino` (`WritePath.holdsCustody`).
    /// The write-back timer's drain of one ino (decision 0003 §AJ).
    pub fn drainAged(self: *DataPlane, io: Io, ino: u64, cutoff_ns: u64) write_admit.WritePath.AgedDrain {
        return self.wp.drainAged(io, ino, cutoff_ns);
    }

    pub fn hasWriteCustody(self: *DataPlane, ino: u64) bool {
        return self.wp.holdsCustody(ino);
    }

    fn inoInForestSlot(target: key.ForestSlot, ino: u64) bool {
        return key.forestSlotOfIno(ino) == target;
    }

    /// Handover Step 1c: true iff any inode in routing slot `slot` still holds
    /// unlanded write custody (a staged resident, a parked accumulate block,
    /// an open overlay record, a rewrite epoch, or an in-flight pack tenant).
    pub fn hasWriteCustodyInSlot(self: *DataPlane, slot: u16) bool {
        const target = route_table.forestSlotOf(slot);
        if (self.stage) |*st| if (st.seg.hasResidentMatching(target, inoInForestSlot)) return true;
        if (self.wp.holdsCustodyMatching(target, inoInForestSlot)) return true;
        if (self.packer) |*p| {
            if (p.tenantsInFlight() != 0) return true;
            if (p.hasOpenPackForScope(self.packScopeForSlot(slot))) return true;
        }
        // Defer handover while any post-commit release on a block still live in
        // `slot` is between `hold` and `freeBindings -> dropFreed`, so
        // the slot's departure never races an in-flight `freeBlock`.
        if (self.reclaimer.hasInflightReleases() and self.slotHasInflightBlock(slot)) return true;
        return false;
    }

    /// Handover Step 0: flush every staged resident and write-side custody
    /// holder belonging to routing slot `slot` (both size-extending and
    /// size-neutral overwrites), seal any open packs for `slot`'s scope, and
    /// barrier their data volumes while the slot's door still admits layout
    /// publish commits.
    pub fn flushCustodyInSlot(self: *DataPlane, io: Io, slot: u16) void {
        const target = route_table.forestSlotOf(slot);
        if (self.stage) |*st| {
            if (st.seg.hasResidentMatching(target, inoInForestSlot)) {
                staging.promoteMatching(self.gpa, &st.seg, st.pool.hooks, target, inoInForestSlot) catch {};
            }
        }
        if (self.packer) |*p| _ = p.sealScope(self.packScopeForSlot(slot), .drain);
        if (!self.wp.holdsCustodyMatching(target, inoInForestSlot)) return;
        var held: std.ArrayList(u64) = .empty;
        defer held.deinit(self.gpa);
        const all = self.wp.custodyInos(self.gpa, &held) catch return;
        var n_slot: usize = 0;
        for (all) |ino| {
            if (key.forestSlotOfIno(ino) != target) continue;
            all[n_slot] = ino;
            n_slot += 1;
        }
        const inos_in_slot = all[0..n_slot];
        if (inos_in_slot.len == 0) return;
        for (inos_in_slot) |ino| self.wp.settleCustody(io, ino);
        self.barrierData(io, inos_in_slot) catch {};
    }

    // ---- a slot's custody move (`sym_planes/cross_slot.zig`) ----

    /// The slot planes' seam, bound at the open: before this mount can
    /// grant, recover or acquire a slot.
    fn slotCustody(self: *DataPlane) cross_slot.Custody {
        return .{ .ctx = self, .tokens = &self.cross, .stage = &custodyStage, .granted = &custodyGranted, .arrived = &custodyArrived, .released = &custodyReleased };
    }

    fn custodyStage(ctx: *anyopaque, slot: u16) error{ OutOfMemory, Io }!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const t = self.backend.volumeOfSlot(slot).slotTree(slot) orelse return;
        return self.stageTokens(t, slot);
    }

    fn custodyGranted(ctx: *anyopaque, slot: u16, g: u32) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.cross.activate(slot, g);
        if (self.packer) |*p| _ = p.sealScope(self.packScopeForSlot(slot), .drain);
        const t = self.backend.volumeOfSlot(slot).slotTree(slot) orelse return;
        self.departTree(t, slot, g);
    }

    fn custodyArrived(ctx: *anyopaque, slot: u16) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.arriveTree(self.backend.volumeOfSlot(slot).slotTree(slot), slot);
    }

    fn custodyReleased(ctx: *anyopaque, slot: u16) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        if (self.packer) |*p| _ = p.sealScope(self.packScopeForSlot(slot), .drain);
        const t = self.backend.volumeOfSlot(slot).slotTree(slot) orelse return;
        const Leave = struct {
            plane: *DataPlane,
            fn block(l: *@This(), vol_tag: u64, idx: u64, n: u32) Allocator.Error!bool {
                if (l.plane.vols.byTag(vol_tag)) |v| v.alloc.releaseSlotRefs(idx, n);
                return true;
            }
        };
        var l: Leave = .{ .plane = self };
        // A count left behind is never a free of a block another mount
        // references: this member ships its last, and probes its trees first.
        self.eachRefBlock(t, &l, Leave.block) catch |e| log.warn("data plane: the references of released slot {d} could not be read whole ({t}) — this mount's counts keep the rest", .{ slot, e });
    }

    /// Before the grant: a token for every block of `t` something beside
    /// the slot references. A pin in flight reads as one too: its token
    /// folds and returns as any other.
    fn stageTokens(self: *DataPlane, t: *tree.KvTree, slot: u16) error{ OutOfMemory, Io }!void {
        const Stage = struct {
            plane: *DataPlane,
            slot: u16,
            fn block(st: *@This(), vol_tag: u64, idx: u64, n: u32) Allocator.Error!bool {
                const v = st.plane.vols.byTag(vol_tag) orelse return true;
                if ((v.alloc.refcount(idx) orelse 0) > n) try st.plane.cross.stage(st.slot, vol_tag, idx);
                return true;
            }
        };
        var st: Stage = .{ .plane = self, .slot = slot };
        return self.eachRefBlock(t, &st, Stage.block);
    }

    /// The grant landed: the slot's references leave the counts. A block
    /// that gained a reference elsewhere since the stage takes its token
    /// here, its record owed (the grant writes it next).
    fn departTree(self: *DataPlane, t: *tree.KvTree, slot: u16, g: u32) void {
        const Fold = struct {
            plane: *DataPlane,
            slot: u16,
            g: u32,
            fn block(f: *@This(), vol_tag: u64, idx: u64, n: u32) Allocator.Error!bool {
                const v = f.plane.vols.byTag(vol_tag) orelse return true;
                if (v.alloc.departRefs(idx, n, f.plane.cross.has(f.slot, vol_tag, idx)) != .needs_token) return true;
                // Refused for memory: the count keeps the slot's references
                // (a leak until the slot returns, never a free).
                _ = f.plane.cross.take(f.slot, f.g, vol_tag, idx, true) catch return true;
                _ = v.alloc.departRefs(idx, n, true);
                return true;
            }
        };
        var f: Fold = .{ .plane = self, .slot = slot, .g = g };
        self.eachRefBlock(t, &f, Fold.block) catch |e| log.warn("data plane: the references of granted slot {d} could not be read whole ({t}) — their counts stand (a leak until the slot returns)", .{ slot, e });
    }

    /// The slot's tree is this mount's again (`t`; null = it owns no
    /// extent): its references count, its tokens go.
    fn arriveTree(self: *DataPlane, t: ?*tree.KvTree, slot: u16) void {
        const Unfold = struct {
            plane: *DataPlane,
            slot: u16,
            fn block(u: *@This(), vol_tag: u64, idx: u64, n: u32) Allocator.Error!bool {
                const token = u.plane.cross.give(u.slot, vol_tag, idx);
                if (u.plane.vols.byTag(vol_tag)) |v| v.alloc.arriveRefs(idx, n, token);
                return true;
            }
            /// The slot came back without the block: its lessee's ship of
            /// it is on its way, or died with it.
            fn gone(u: *@This(), vol_tag: u64, idx: u64) bool {
                const v = u.plane.vols.byTag(vol_tag) orelse return false;
                return v.alloc.dropToken(idx);
            }
            fn unread(u: *@This(), vol_tag: u64, idx: u64) bool {
                if (u.plane.vols.byTag(vol_tag)) |v| v.alloc.pinUncounted(idx);
                return false;
            }
        };
        var u: Unfold = .{ .plane = self, .slot = slot };
        if (t) |tr| self.eachRefBlock(tr, &u, Unfold.block) catch |e| {
            cross_slot.stats.cross_slot_unread_returns.fire("a returned slot's references could not be read");
            log.err("data plane: the references of returned slot {d} could not be read ({t}) — every block its tokens name is pinned until the next mount counts them", .{ slot, e });
            return self.cross.dropSlot(slot, &u, Unfold.unread);
        };
        self.cross.dropSlot(slot, &u, Unfold.gone);
    }

    /// The cadence of the holder: the index's records follow the tokens
    /// the shipped frees took (a crash before it leaks a count, no more).
    pub fn settleCrossSlot(self: *DataPlane) void {
        if (!self.cross.owesAny()) return;
        for (self.backend.volumes) |be| be.slots.verbs.settleCrossSlot(&self.cross) catch |e| log.debug("data plane: volume {d}'s cross-slot records stay owed ({t})", .{ be.index, e });
    }

    /// The same for a member that waits on it.
    pub fn settleCrossSlotNow(self: *DataPlane) error{ Deferred, Io }!void {
        for (self.backend.volumes) |be| be.slots.verbs.settleCrossSlot(&self.cross) catch |e| return switch (e) {
            error.Deferred, error.Busy => error.Deferred,
            else => error.Io,
        };
    }

    /// The clone's blocks are about to be referenced from `dst`'s slot too.
    /// This mount's own counts hold them; on a joined mount the holder must
    /// count both slots BEFORE the clone is visible: either may leave this
    /// mount, or this mount die, and each comes back alone. False = it does
    /// not (the caller copies). `src` and `dst` stay leased: the caller
    /// holds their slots' write gates.
    pub fn shareForClone(self: *DataPlane, src: u64, dst: u64, bindings: []const kvmap.CloneBinding) bool {
        const src_slot = route_table.slotOfEffective(src);
        const dst_slot = route_table.slotOfEffective(dst);
        if (src_slot == dst_slot) return true;
        if (self.backend.volumeOfSlot(src_slot).joined == null) return true;
        const seam = self.share orelse return false;
        const from: cross_slot.Lease = .{ .slot = src_slot, .g = self.backend.volumeOfSlot(src_slot).slots.table.gOf(src_slot) };
        const to: cross_slot.Lease = .{ .slot = dst_slot, .g = self.backend.volumeOfSlot(dst_slot).slots.table.gOf(dst_slot) };
        var blocks: [verbs.SHARE_BLOCKS_MAX]u64 = undefined;
        for (self.vols.rows[0..self.vols.n()]) |r| {
            const v = r.?;
            var n: usize = 0;
            for (bindings) |b| {
                if (b.mapping.vol_tag != v.vol_tag) continue;
                blocks[n] = v.alloc.idxOf(b.mapping.offset);
                n += 1;
                if (n < blocks.len) continue;
                if (!seam.take(seam.ctx, v.vol_tag, from, to, blocks[0..n])) return false;
                n = 0;
            }
            if (n != 0 and !seam.take(seam.ctx, v.vol_tag, from, to, blocks[0..n])) return false;
        }
        return true;
    }

    pub const ShareSeam = struct {
        ctx: *anyopaque,
        take: *const fn (*anyopaque, vol_tag: u64, src: cross_slot.Lease, dst: cross_slot.Lease, blocks: []const u64) bool,
    };

    /// A member's shipped frees: the leases its word covers, and what its
    /// trees still reference.
    pub fn leaseProbe(self: *DataPlane) free_ship.LeaseProbe {
        return .{ .ctx = self, .digest = &leaseDigest, .references = &localDurableRefcount, .untrack = &untrackBlock };
    }

    fn leaseDigest(ctx: *anyopaque) u32 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        var held: std.ArrayList(cross_slot.Lease) = .empty;
        defer held.deinit(self.gpa);
        for (self.backend.volumes) |be| {
            // A word the holder never computes: the frees wait a beat.
            be.slots.leasesOf(self.gpa, be.slots.me, &held) catch return 0;
        }
        return cross_slot.digestOf(held.items);
    }

    fn untrackBlock(ctx: *anyopaque, vol_tag: u64, idx: u64) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        if (self.vols.byTag(vol_tag)) |v| _ = v.alloc.departRefs(idx, std.math.maxInt(u32), false);
    }

    fn slotHasInflightBlock(self: *DataPlane, slot: u16) bool {
        const t = self.backend.volumeOfSlot(slot).slotTree(slot) orelse return false;
        return self.treeHasInflightBlock(t);
    }

    fn treeHasInflightBlock(self: *DataPlane, t: *tree.KvTree) bool {
        const Probe = struct {
            plane: *DataPlane,
            hit: bool = false,
            fn block(p: *@This(), vol_tag: u64, idx: u64, _: u32) Allocator.Error!bool {
                if (p.plane.vols.byTag(vol_tag)) |v| p.hit = v.alloc.inflightContains(idx);
                return !p.hit;
            }
        };
        var p: Probe = .{ .plane = self };
        // Unreadable: not known clean, so the handover defers.
        self.eachRefBlock(t, &p, Probe.block) catch return true;
        return p.hit;
    }

    /// Every block a slot tree's kind-6 records name, with the number of
    /// them, ascending; `each` answers whether to go on.
    fn eachRefBlock(self: *DataPlane, t: *tree.KvTree, ctx: anytype, comptime each: fn (@TypeOf(ctx), vol_tag: u64, idx: u64, n: u32) Allocator.Error!bool) error{ OutOfMemory, Io }!void {
        var start = key.blockRefKey(0, 0, 0, 0);
        const end = key.blockRefKey(std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u64), std.math.maxInt(u32));
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(self.gpa, &kvs);
        var cost: tree.WalkCost = .{};
        var cur: ?struct { vol_tag: u64, idx: u64, n: u32 } = null;
        while (true) {
            for (kvs.items) |*kv| kv.deinit(self.gpa);
            kvs.clearRetainingCapacity();
            t.rangeCounted(self.gpa, &start, &end, block_refs.SCAN_PAGE, &kvs, &cost) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Io,
            };
            for (kvs.items) |kv| {
                const rk = key.BlockRefKey.decode(kv.key) catch return error.Io;
                if (cur) |*c| {
                    if (c.vol_tag == rk.volTag() and c.idx == rk.blockIdx()) {
                        c.n += 1;
                        continue;
                    }
                    if (!try each(ctx, c.vol_tag, c.idx, c.n)) return;
                }
                cur = .{ .vol_tag = rk.volTag(), .idx = rk.blockIdx(), .n = 1 };
            }
            if (kvs.items.len < block_refs.SCAN_PAGE) break;
            // Strictly past the last key: the big-endian key plus one.
            @memcpy(&start, kvs.items[kvs.items.len - 1].key);
            var i: usize = start.len;
            while (i > 0) {
                i -= 1;
                start[i] +%= 1;
                if (start[i] != 0) break;
            }
        }
        if (cur) |c| _ = try each(ctx, c.vol_tag, c.idx, c.n);
    }

    /// The mount's half: tree 0 of every member names what the slots leased
    /// elsewhere reference of `vol_tag` — one count each beside the
    /// references of the trees open here. A slot open here counts its own.
    fn recoverTokens(self: *DataPlane, vol_tag: u64, idxs: *std.ArrayList(u64)) error{ OutOfMemory, Io }!void {
        const range = cross_slot.allRange();
        for (self.backend.volumes) |be| {
            if (be.joined != null or !be.slots.armed) continue;
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            be.range(self.gpa, key.TREE_CONTROL, &range.lo, &range.hi, std.math.maxInt(usize), &kvs) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Io,
            };
            for (kvs.items) |kv| {
                const k = cross_slot.decodeKey(kv.key) catch return error.Io;
                if (k.vol_tag != vol_tag or be.slotTree(k.slot) != null) continue;
                const view = be.slots.table.view(k.slot);
                if (view.state == .unleased or view.leasedBy(journal.FIXED_RING_APPENDER)) continue;
                const bits = cross_slot.decodeValue(kv.value) catch return error.Io;
                for (bits, 0..) |w0, wi| {
                    var w = w0;
                    while (w != 0) : (w &= w - 1) {
                        const idx = k.chunk * cross_slot.CHUNK_BLOCKS + wi * cross_slot.WORD_BITS + @ctz(w);
                        if (try self.cross.take(k.slot, view.g, vol_tag, idx, false)) try idxs.append(self.gpa, idx);
                        cross_slot.stats.cross_slot_tokens_recovered.inc();
                    }
                }
            }
        }
    }

    /// fsync (charter §6.4) through `fsync.zig`'s legs — the staged leg
    /// over this ring (`staged_key` names the ino's resident record); the
    /// meta barrier is the backend's coalesced barrier.
    pub fn fsync(self: *DataPlane, io: Io, ino: u64, staged_key: ?staging.StagingKey) Error!void {
        var ctx = self.wp.fsyncCtx();
        ctx.meta_sync = .{ .ctx = self, .sync = &metaSync };
        ctx.staged_key = staged_key;
        if (self.stage) |*st| {
            ctx.promotion = st.pool.hooks;
            ctx.staged_segment = &st.seg;
        }
        var prof = fsync_mod.Prof.start();
        defer prof.finish();
        fsync_mod.fsync(ctx, io, ino, &prof) catch |e| return switch (e) {
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.InputOutput, error.IntentBarrierFailed, error.MetaBarrierFailed => blk: {
                fsync_mod.stats.fsync_leg_failures.inc();
                if (self.vols.admitsLine(.fsync_leg)) log.err("fsync ino {d}: a leg failed ({s}) — EIO to the application, the touched bits stay set", .{ ino, @errorName(e) });
                break :blk error.InputOutput;
            },
            error.WriterGuardFenced => error.WriterGuardFenced,
            error.Held => error.Held,
            error.VolumeFailed => error.VolumeFailed,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// syncfs (FUSE_SYNCFS) through `fsync.zig`'s mount-wide ladder: every
    /// write-side authority of this mount drained, the data barrier, the
    /// epochs' saves. The meta barrier is the filesystem's (store-wide).
    pub fn syncfs(self: *DataPlane, io: Io, prof: *fsync_mod.SyncfsProf) Error!void {
        var ctx = self.wp.fsyncCtx();
        if (self.stage) |*st| if (!st.syncfs_keeps) {
            ctx.promotion = st.pool.hooks;
            ctx.staged_segment = &st.seg;
        };
        fsync_mod.syncfs(ctx, self.gpa, io, prof) catch |e| return switch (e) {
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.InputOutput, error.IntentBarrierFailed, error.MetaBarrierFailed => blk: {
                fsync_mod.stats.syncfs_leg_failures.inc();
                if (self.vols.admitsLine(.syncfs_leg)) log.err("syncfs: a leg failed ({s}) — EIO to the application, the custody it could not land stays parked", .{@errorName(e)});
                break :blk error.InputOutput;
            },
            error.WriterGuardFenced => error.WriterGuardFenced,
            error.Held => error.Held,
            error.VolumeFailed => error.VolumeFailed,
            error.OutOfMemory => error.OutOfMemory,
        };
    }

    /// The meta leg of one inode's fsync: the members its un-durable
    /// entries lie on (decision 0003 §CH).
    fn metaSync(ctx: ?*anyopaque, _: Io, ino: u64) anyerror!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        try self.backend.fsyncIno(ino);
    }

    /// `df` (charter §5.5 "a holder's `df` used count is its bitmap
    /// population minus its own unconsumed window"): on a grant-armed
    /// allocator `reachableFreeBlocks` is the CLEAR population of the
    /// holder's bitmap plus this writer's own window (a joiner reads the
    /// population the last grant reply carried, 0002 row 241); unarmed it
    /// is the free list, the virgin tail and the blocks inside open trim
    /// windows — all supply, never a deficit (`Volumes.reachableFreeBytes`),
    /// LESS the write cache's residents' claim on it (`staging.StoreClaim`:
    /// custody the next promotion lands on fresh blocks,
    /// `enospc.storeCoversRing`) rounded up to the block
    /// (`enospc.freeBesideRing`) — so the free `df` shows is what a
    /// whole-block mint (a reservation, decision 0003 §CZ) is admitted
    /// against, and a staged write's byte-grain admission at most one block
    /// more. Block 0 (the superblock chunk) is outside the capacity shown.
    pub fn statfs(self: *DataPlane) ?Space {
        if (self.vols.n() == 0) return null;
        var total: u64 = 0;
        for (self.vols.rows[0..self.vols.n()]) |r| total += (r.?.alloc.capacityBlocks() - 1) * self.block_size;
        const claim = if (self.stage) |*st| st.pool.claimedBytes() else 0;
        return .{ .total_bytes = total, .free_bytes = enospc.freeBesideRing(self.vols.reachableFreeBytes(self.block_size), claim, self.block_size) };
    }

    // ---- staging (the ring) ----

    /// A fresh staged identity: the ino and a per-mount monotone word (the
    /// ring key is `file_id ‖ ino`; the generation makes the scan exact).
    pub fn mintFileId(self: *DataPlane, ino: u64) layout.FileId {
        var f: layout.FileId = undefined;
        std.mem.writeInt(u64, f[0..8], ino, .little);
        std.mem.writeInt(u64, f[8..16], self.file_id_seq.fetchAdd(1, .monotonic), .little);
        return f;
    }

    fn ringClaimBytes(ctx: *anyopaque) u64 {
        const pool: *staging.Pool = @ptrCast(@alignCast(ctx));
        return pool.claimedBytes();
    }

    /// The write cache's admission AGAINST THE STORE (charter §6.2's
    /// terminal law; `enospc.storeCoversRing`): a staged write leaving the
    /// file `image_len` B long grows the residents' claim on the store
    /// (`staging.StoreClaim`: inline nothing, a packed slot, a whole block)
    /// by its claim over the key's resident claim, and that growth must fit
    /// the set's free bytes beside the whole claim — the residents are
    /// custody the next promotion lands on fresh blocks. False = the write
    /// answers ENOSPC and stages nothing (counted
    /// `write_cache_claim_enospc_refusals`); custody already held (an
    /// overwrite inside the image, a re-stage at the same claim) grows
    /// nothing and is admitted — the ladder keeps it. WHY: the ring
    /// admitted on its own capacity alone and a filled store's small writes
    /// were acked into it until the dismount pass FAILED them (generic/750:
    /// 1,481 residents; generic/475: a 7 GiB memfd), every fsync of them
    /// EIO.
    pub fn writeCacheAdmits(self: *DataPlane, key_: staging.StagingKey, image_len: u64) bool {
        const st = &(self.stage orelse return true);
        const extra = st.pool.claim_rule.of(image_len) -| (st.pool.claimOf(key_.file_id) orelse 0);
        if (extra == 0 or !self.wp.ringUncovered(extra)) {
            self.claim_refusal_open.store(false, .monotonic);
            return true;
        }
        enospc.stats.write_cache_claim_enospc_refusals.inc();
        if (!self.claim_refusal_open.swap(true, .monotonic)) self.logClaimRefusal(st, image_len, extra);
        return false;
    }

    /// The first refusal of an episode, with its arithmetic: the claim and
    /// the ring footprint, the set's reachable free bytes and each volume's
    /// supply words, the packs open and opened, the promotions the drain
    /// made. WHY: the full-store smoke row refused at 3,670 of ≥ 3,800 files
    /// with 17 MiB of `df` available once the drain's pass settled
    /// (2026-12-06, the train under load) and the counters read afterwards
    /// could not say which side of `free ≥ claim + growth` had moved.
    fn logClaimRefusal(self: *DataPlane, st: *const Staging, image_len: u64, extra: u64) void {
        log.info("write cache claim: a staged write of {d} B (growth {d} B) refused ENOSPC — claim {d} B over {d} B resident, reachable free {d} B; packs open {d} / opened {d}; drain promotions {d}, sheds {d}", .{ image_len, extra, st.pool.claimedBytes(), st.pool.currentBytes(), self.vols.reachableFreeBytes(self.block_size), pack.stats.pack_open_blocks.load(), pack.stats.pack_blocks_opened.load(), staging.stats.write_cache_evict_promotions.load(), staging.stats.write_cache_budget_sheds.load() });
        for (self.vols.rows[0..self.vols.n()]) |r| {
            const a = r.?.alloc;
            const view: block_alloc.HolderView = if (a.lease) |l| (l.vtable.holderView(l.ctx) orelse .{ .bitmap_blocks = 0, .population = 0, .window_remaining = 0, .frontier = 0 }) else .{ .bitmap_blocks = 0, .population = 0, .window_remaining = 0, .frontier = 0 };
            log.info("write cache claim:   volume {x}: reachable {d} of {d} blocks = supply {d} (virgin {d}, free-listed {d}; grant window {d}, holder bitmap {d} population {d} frontier {d}) + trim-windowed {d} + held {d}; used {d}", .{ r.?.vol_tag, a.reachableFreeBlocks(), a.capacityBlocks(), a.freeSupplyBlocks(), a.virginBlocks(), a.freeBlocksCount(), if (a.grant_source) |g| g.vtable.remaining(g.ctx) else 0, view.bitmap_blocks, view.population, view.frontier, a.trim_windowed.load(.acquire), a.durable_held.load(.acquire), a.usedBlocks() });
        }
    }

    /// Stage the WHOLE payload under `key` (admission, placement, ledger);
    /// the generation the layout record's publish is gated on. `slack` =
    /// `.append` when the write that stages it EXTENDS the image (§J.2: the
    /// slot reserves a quarter of the image so the next appends land in
    /// place). The store's side of the admission is `writeCacheAdmits`,
    /// asked by the write arm first; a `NoSpaceLeft` here is the RING's
    /// refusal (no hole, the bound) — the caller's own-block arm.
    pub fn stageImage(self: *DataPlane, key_: staging.StagingKey, image: []const u8, slack: staging.Slack) Error!u64 {
        const st = &(self.stage orelse return error.NotSupported);
        const s = staging.stageWrite(&st.pool, &st.seg, st.cache, key_, image, 1, slack) catch |e| switch (e) {
            error.StorageFull => {
                self.armDrain();
                return error.NoSpaceLeft;
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        // The high water: the drain evicts the LRU tail to the low water.
        const bound = st.cache.stats.bound_bytes.load();
        if (st.cache.currentBytes() >= bound - bound / WRITE_CACHE_KICK_DIVISOR) self.armDrain();
        // The lazy reclaim's trigger: an eighth of the ring freed and not
        // yet punched ⇒ one sweep task (`staging.Segment.sweepDirty`).
        if (staging.stats.staging_dirty_free_bytes.load() >= st.seg.capacity() / RING_SWEEP_DIVISOR and !st.sweep_armed.swap(true, .acq_rel)) {
            self.tasks.spawn(self.io, sweepTask, .{self}) catch st.sweep_armed.store(false, .release);
        }
        return s.generation;
    }

    /// The dirty-free share of the ring that arms a sweep: an eighth — a
    /// few hundred punches a second at the arm's rate, each over a whole
    /// lap of freed records, instead of one per re-stage.
    const RING_SWEEP_DIVISOR: u64 = 8;

    fn sweepTask(self: *DataPlane) Io.Cancelable!void {
        const st = &(self.stage orelse return);
        st.seg.sweepDirty();
        st.sweep_armed.store(false, .release);
    }

    /// §J.2: an extending write lands IN PLACE in the resident record's
    /// slack (`data` at value offset `at ≥ val_len`); the new generation, or
    /// null when the caller must re-stage the whole image (no ring, no
    /// resident copy, no slack for it).
    pub fn appendStaged(self: *DataPlane, key_: staging.StagingKey, at: u64, data: []const u8) Error!?u64 {
        const st = &(self.stage orelse return null);
        const s = (staging.appendStaged(&st.pool, &st.seg, key_, at, data, 1) catch return error.OutOfMemory) orelse return null;
        staging.touch(st.cache, key_);
        return s.generation;
    }

    /// The staged arm's fast-path view of `ino` (the read view: no KV
    /// lookup when it holds the ino current): its identity and the size
    /// readers see (the parked claim folded); null = not a staged file, or
    /// a foreign slot. A staged layout belongs to a regular file by
    /// construction.
    pub const StagedPoint = struct { size: u64, file_id: layout.FileId };

    /// The cached point alone (no lookup on a miss): served directly from
    /// `read_view.Table.heads` (4,096-slot 4-way set-associative header table,
    /// witness-validated). A restricted inode (`IMMUTABLE`/`APPEND`) declines
    /// so every write reads the record.
    pub fn stagedPointCached(self: *DataPlane, ino: u64) ?StagedPoint {
        if (self.stage == null) return null;
        const v = self.view.lookupHead(ino) orelse {
            stats.staged_point_misses.inc();
            return null;
        };
        const p = v.point orelse {
            stats.staged_point_misses.inc();
            return null;
        };
        if (p.kind != .staged or v.flags & record.INODE_FLAGS_RESTRICT != 0) {
            stats.staged_point_misses.inc();
            return null;
        }
        stats.staged_point_hits.inc();
        return .{ .size = self.claimedSize(ino, v.size), .file_id = p.file_id };
    }

    /// The point through the read view and the store (`resolveAt` warms
    /// `read_view.Table.heads` on the way out for the next write).
    pub fn stagedPoint(self: *DataPlane, ino: u64) Error!?StagedPoint {
        if (self.stage == null) return null;
        const r = (try self.resolveAt(ino, null)) orelse return null;
        const p = r.point orelse return null;
        if (p.kind != .staged) return null;
        const size = r.size orelse return null;
        return .{ .size = self.claimedSize(ino, size), .file_id = p.file_id };
    }

    /// The in-place overwrite inside one grain of the resident record
    /// (`staging.overwriteStaged`): the new generation, or null when the
    /// caller must re-stage (no ring, no resident copy, a span outside one
    /// grain).
    pub fn overwriteStaged(self: *DataPlane, io: Io, key_: staging.StagingKey, at: u64, data: []const u8) Error!?u64 {
        const st = &(self.stage orelse return null);
        const s = (try staging.overwriteStaged(&st.pool, &st.seg, io, key_, at, data, 1)) orelse return null;
        staging.touch(st.cache, key_);
        return s.generation;
    }

    /// The write cache's RECALL (charter §6.1 "coherence", 2026-10-21): a
    /// foreign reader asks the token holder for `ino`; before the grant is
    /// served, this mount's resident of the ino — if any — is PROMOTED to
    /// the data volumes (the ONE primitive, under its locks), so the page
    /// the reader gets names a durable copy and no foreign read ever meets
    /// size-consistent zeros for bytes that exist. An ino with no resident
    /// costs one staged-point lookup.
    pub fn recallResidents(self: *DataPlane, ino: u64) void {
        if (self.stage == null) return;
        const sp = (self.stagedPoint(ino) catch return) orelse return;
        self.beginPromotionBatch();
        switch (self.promoteStaged(staging.StagingKey.init(sp.file_id, ino))) {
            .promoted => stats.recall_promotions.inc(),
            // The layout moved away from the record: the reader's page names
            // what the layout names, nothing of the record's.
            .unnamed => {},
            // A corpse's bytes are no reader's.
            .corpse => {},
            .declined, .no_space => if (self.stagedLease(staging.StagingKey.init(sp.file_id, ino))) |l| {
                l.release();
                stats.recall_promotion_failures.inc();
                log.warn("write cache recall: ino {d}'s resident could not be promoted for a foreign reader (see the promotion's own line) — the reader meets zeros", .{ino});
            },
        }
    }

    /// The ring entry leaves (a promotion landed, a re-stage superseded it,
    /// an unlink, a layout that moved away): generation-gated when known
    /// (null = whatever copy is resident — the layout no longer names it).
    /// The filesystem's face, on a handler fiber: the copies leave
    /// (`staging.Segment.remove`).
    pub fn releaseStaged(self: *DataPlane, key_: staging.StagingKey, generation: ?u64) void {
        const st = &(self.stage orelse return);
        if (self.test_release_hold) |path| if (!self.release_held.swap(true, .acq_rel)) holdOnFifo(self.io, "SQUEEZEFS_TEST_RING_RELEASE_HOLD", "ring release", key_.ino(), path);
        if (generation) |g| {
            _ = staging.releaseStaged(&st.pool, &st.seg, st.cache, key_, g);
        } else if (st.seg.remove(key_, null)) {
            _ = st.pool.credit(key_.file_id, null);
            _ = st.cache.invalidateKey(key_);
        }
    }

    /// This client's ring image (the RMW source of a re-stage); the lease
    /// pins the cell until released.
    pub fn stagedLease(self: *DataPlane, key_: staging.StagingKey) ?staging.Segment.Lease {
        const st = &(self.stage orelse return null);
        const l = st.seg.get(key_) orelse return null;
        staging.touch(st.cache, key_);
        return l;
    }

    /// The whole image a mapping names (a packed tenant / an own block):
    /// the re-stage source. `out.len ≥ ceil(len)`.
    pub fn readMappingImage(self: *DataPlane, m: Mapping, out: []u8) Error![]const u8 {
        const w = m.readWindow(self.chunk, null) catch return error.InputOutput;
        if (w.len > out.len) return error.BufferTooSmall;
        const v = self.vols.byTag(w.vol_tag) orelse return error.InputOutput;
        const before = v.alloc.fillIncarnation(v.alloc.idxOf(m.offset)) orelse return error.InputOutput;
        try self.deviceRead(w.vol_tag, w.device_off, out[0..@intCast(w.len)], .write_side);
        if (!v.alloc.fillIncarnationStill(v.alloc.idxOf(m.offset), before)) return error.InputOutput;
        if (self.xform != null) {
            // A tenant image is a transform frame: decode into a pooled
            // scratch, then the plaintext view copied back into `out`.
            const x = &self.xform.?;
            const scratch = x.scratches.acquire(self.io);
            defer x.scratches.release(self.io, scratch);
            const plain = self.decodeStored(out[0..@intCast(w.len)], scratch) catch return error.InputOutput;
            if (plain.len > out.len) return error.BufferTooSmall;
            @memcpy(out[0..plain.len], plain);
            return out[0..plain.len];
        }
        return out[w.lo..w.hi];
    }

    /// The PLAINTEXT of a transformed mapping into `out`, a buffer the
    /// image's plaintext fits (the write side's block-sized seed: the
    /// seeded checkout's cell, the flush's complement). The stored window —
    /// the chunk, `block + 4 KiB`, for a whole-block mapping — lands in ONE
    /// pooled scratch and decodes straight into `out` (decision 0003 §AK:
    /// read into `out` itself, a whole-block window never fit and every
    /// write into a mapped transformed block answered EIO).
    fn readMappingPlain(self: *DataPlane, m: Mapping, out: []u8) Error![]const u8 {
        const x = &self.xform.?;
        const w = m.readWindow(self.chunk, null) catch return error.InputOutput;
        const raw = x.scratches.acquire(self.io);
        defer x.scratches.release(self.io, raw);
        if (w.len > raw.len) return error.BufferTooSmall;
        const v = self.vols.byTag(w.vol_tag) orelse return error.InputOutput;
        const before = v.alloc.fillIncarnation(v.alloc.idxOf(m.offset)) orelse return error.InputOutput;
        try self.deviceRead(w.vol_tag, w.device_off, raw[0..@intCast(w.len)], .write_side);
        if (!v.alloc.fillIncarnationStill(v.alloc.idxOf(m.offset), before)) return error.InputOutput;
        return self.decodeStored(raw[0..@intCast(w.len)], out) catch return error.InputOutput;
    }

    // ---- the promotion primitive (staging → inline / own block / packed) ----

    fn promoteHook(ctx: ?*anyopaque, k: staging.StagingKey) staging.LiveVerdict {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        return self.promoteStaged(k);
    }

    fn dismountHook(ctx: ?*anyopaque, k: staging.StagingKey) staging.DismountVerdict {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        return self.judgeAtDismount(k);
    }

    /// A promotion batch begins: the packed arm re-arms (`PromotionHooks.
    /// begin_batch`; OQ-1's stop is for ONE batch).
    fn beginBatchHook(ctx: ?*anyopaque) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        self.beginPromotionBatch();
    }

    fn beginPromotionBatch(self: *DataPlane) void {
        if (self.packer) |*p| p.beginPromotionBatch();
    }

    /// The ONE primitive (charter §6.1): dispatch on size — fits inline ⇒
    /// inline; `slot > CHUNK/2` ⇒ its own block; else a packed tenant. The
    /// identity is re-checked under the promotion's locks — the (3.5) stripe
    /// THEN the (3.7) layout lock (module doc; `PublishLocks.lockPromotion`)
    /// — (still staged, same file id) and the resident promoted is the one
    /// READ under them (`promoteUnder`: a re-stage since the census is the
    /// newer image, promoted in the older one's stead); `.promoted` iff the
    /// entry left the ring. A displaced durable copy is released after the
    /// locks drop (RES-1). A record the layout does not name STAYS and is
    /// `.unnamed` (the publish that moved away from it committed under
    /// (3.7); its ring release follows that lock — `kv_fs.afterCommit` —
    /// and an unlinked-open file reads its custody until its FORGET): the
    /// live points owe it nothing; the dismount pass judges it.
    pub fn promoteStaged(self: *DataPlane, k: staging.StagingKey) staging.LiveVerdict {
        return switch (self.promoteUnder(k, .live)) {
            .promoted => .promoted,
            .unnamed => .unnamed,
            .no_space => .no_space,
            .corpse => .corpse,
            .kept => .declined,
        };
    }

    /// The dismount pass's verdict on one resident (`staging.DismountVerdict`;
    /// charter §6.1 "a corpse's custody is destroyed, never promoted"): the
    /// ino's inode read under the promotion's locks — absent or `nlink == 0`
    /// ⇒ `.corpse`; then the promotion — a record the layout does not name
    /// (no layout, kind not staged, another file id) ⇒ `.unnamed`; a
    /// resource decline ⇒ `.kept`. A corpse's or an unnamed record leaves
    /// the ring (generation-gated, the pool credited). A spilled block
    /// (`writeback.blockKey`) is write custody no layout names by design:
    /// judged by its ino alone, kept while the ino lives.
    pub fn judgeAtDismount(self: *DataPlane, k: staging.StagingKey) staging.DismountVerdict {
        return switch (self.promoteUnder(k, .dismount)) {
            .promoted => .promoted,
            .corpse => .corpse,
            .unnamed => .unnamed,
            .kept, .no_space => .kept,
        };
    }

    const PromotionPass = enum { live, dismount };

    /// The primitive's verdict before the pass's face: `no_space` is a kept
    /// resident the store had no block for (`LiveVerdict.no_space`).
    const Under = enum { promoted, kept, no_space, corpse, unnamed };

    fn promoteUnder(self: *DataPlane, k: staging.StagingKey, pass: PromotionPass) Under {
        const io = self.io;
        const st = &(self.stage orelse return .kept);
        const ino = k.ino();
        stats.promotions_run.inc();
        var lease = st.seg.get(k) orelse {
            stats.promotions_stale.inc();
            return .kept;
        };
        const census_generation = lease.generation();
        if (self.test_promotion_hold) |path| if (!self.promotion_held.swap(true, .acq_rel)) holdOnFifo(io, "SQUEEZEFS_TEST_PROMOTION_HOLD", "promotion", ino, path);
        const locks = self.locks.lockPromotion(io, ino);
        // The resident to promote is the one under the locks: every writer of
        // the ino stages, appends and overwrites under its (3.7), so the
        // record read here cannot move until they drop. A record a NEWER
        // write re-staged between the census that handed us the key (syncfs's,
        // the LRU drain's, a recall's) and the locks has nothing to promote at
        // the census's generation — and judging it `kept` answered EIO to a
        // benign race (LTP ftest01–08: siblings' sync() against a writer, 1,407
        // lines in one run). syncfs's law (charter §1 item 10, §6.1 "syncfs
        // promotes every resident": every write acked before the call is on
        // stable storage at its return) is met by promoting the CURRENT image:
        // a re-stage is the whole file and an in-place write a fresh
        // generation of the same record, so the newer image carries every byte
        // the census's did. ONE re-lease is the whole loop — (3.7) pins it.
        if (st.seg.residentGeneration(k) != census_generation) {
            lease.release();
            stats.promotions_restaged.inc();
            lease = st.seg.get(k) orelse {
                // Gone under the locks (its writer's failed commit released
                // it, a truncate to zero): nothing resident, nothing owed —
                // the fsync point reads `.absent` off the ring.
                locks.release(io);
                stats.promotions_stale.inc();
                return .kept;
            };
        }
        defer lease.release();
        const generation = lease.generation();
        const image = lease.bytes();
        // A deleted file's resident (decision 0003 §DC) is never promoted:
        // read under the locks, so a promotion the delete's mark missed
        // finished before the destroy's plan takes them.
        const deleted = self.wp.isDeleted(ino);
        const dismount_corpse = !deleted and pass == .dismount and self.inoIsCorpse(ino);
        const out: Promoted = if (deleted or dismount_corpse) .{ .ok = false } else self.promoteLocked(io, ino, k, generation, image);
        // A spilled block (`writeback.blockKey`) is custody no layout names
        // by design: judged by its ino alone, never unnamed.
        const unnamed = out.unnamed and writeback.blockOfKey(k) == null;
        // A live point's FAILED promotion of a corpse's resident (the
        // record read only then: a landing never pays it) owes nothing
        // (`LiveVerdict.corpse`); the dismount pass destroys it.
        const corpse = deleted or dismount_corpse or (!out.ok and !unnamed and self.inoIsCorpse(ino));
        const verdict: Under = if (out.ok) .promoted else if (corpse) .corpse else if (unnamed) .unnamed else if (out.no_space) .no_space else .kept;
        // The dismount pass destroys what nothing names, and every pass a
        // deleted file's resident; a live point leaves an unnamed record to
        // the release already on its way (the committed publish's
        // `afterCommit`) or to the open file's FORGET.
        if (deleted) {
            if (staging.releaseStaged(&st.pool, &st.seg, st.cache, k, generation)) {
                staging.stats.discard_at_delete_residents.inc();
                staging.stats.discard_at_delete_resident_bytes.add(image.len);
            }
        } else if (pass == .dismount and (verdict == .corpse or verdict == .unnamed)) {
            log.debug("dismount promotion ino {d}: {s} record destroyed ({d} B)", .{ ino, @tagName(verdict), image.len });
            _ = staging.releaseStaged(&st.pool, &st.seg, st.cache, k, generation);
        }
        if (verdict == .promoted) self.bumpWriteEpoch(ino);
        locks.release(io);
        if (out.displaced) |d| {
            if (self.packer) |*p| p.releaseTenantRef(d);
            self.releaseHolds().dropFreed(&.{d});
        }
        // The full-store episode (`enospc.FullStoreEpisode`): one line when
        // the store first refuses a promotion its block, one with the tally
        // when a landing closes it — never one per sync point or per leg.
        switch (verdict) {
            .no_space => if (self.store_full.refused(clock.monotonicNs())) {
                log.warn("data store FULL: the promotion of ino {d} ({d} B resident) found no free block on any data volume ({d} B free in sight, {d} B resident in the write cache) — its sync point answers ENOSPC, the bytes stay resident and dirty, the next sync point retries; one line per episode (counted full_store_episodes, fsync_promote_enospc): the next is the close's", .{ ino, image.len, self.vols.reachableFreeBytes(self.block_size), st.pool.currentBytes() });
            },
            .promoted => if (!out.store_refused) if (self.store_full.landed(clock.monotonicNs())) |c| {
                log.info("data store: the full-store episode closed after {d} ms — {d} promotion(s) refused their block; a promotion landed ({d} B free in sight, {d} B resident in the write cache)", .{ (clock.monotonicNs() - c.since_ns) / std.time.ns_per_ms, c.refusals, self.vols.reachableFreeBytes(self.block_size), st.pool.currentBytes() });
            },
            .kept, .corpse, .unnamed => {},
        }
        // The departed record's cover round, after the locks (the meta
        // barrier is a park); the dismount pass runs ONE round for all of
        // its residents (`dismount`).
        return verdict;
    }

    /// Under the promotion's locks: the ino has no live inode record. A
    /// LOCAL ino's record is read here; a foreign slot's ino is its
    /// holder's — `.gone` at the holder is a corpse, a held token is judged
    /// by its carried layout alone (never this mount's projection). A read
    /// that fails is no verdict (the record stays).
    fn inoIsCorpse(self: *DataPlane, ino: u64) bool {
        if (self.foreign_layout) |f| switch (f.lookup(f.ctx, self.gpa, ino) catch return false) {
            .local => {},
            .gone => return true,
            .foreign => |x| {
                if (x.layout) |v| self.gpa.free(v);
                return false;
            },
        };
        const v = (self.inodeRecord(ino) catch return false) orelse return true;
        return v.nlink == 0;
    }

    /// `unnamed`: the layout does not name this record (none, kind not
    /// staged, another file id) — residue to the dismount pass; a
    /// generation race or a resource decline is not. `no_space`: the arm
    /// found no free block on the volume (the own-block mint's
    /// `StorageFull`, the pack refill's) — the store's refusal, ENOSPC at
    /// the sync point, never a resource decline's EIO.
    /// `store_refused`: promoted INLINE after the store refused the tenant's
    /// block — a landing on the record, never one on the store (the
    /// full-store episode stays open).
    const Promoted = struct { ok: bool, displaced: ?Mapping = null, unnamed: bool = false, no_space: bool = false, store_refused: bool = false };

    fn promoteLocked(self: *DataPlane, io: Io, ino: u64, k: staging.StagingKey, generation: u64, image: []const u8) Promoted {
        const st = &self.stage.?;
        // Every decline names itself at debug level: the dismount pass counts
        // them as FAILED, and a count without a cause is not evidence.
        const cur_bytes = (self.layoutRecord(ino) catch |e| {
            log.debug("promotion ino {d}: the layout record failed to read ({t})", .{ ino, e });
            return .{ .ok = false };
        }) orelse {
            stats.promotions_stale.inc();
            log.debug("promotion ino {d}: stale — no layout record (the file is gone; the ring entry is an orphan)", .{ino});
            return .{ .ok = false, .unnamed = true };
        };
        defer self.gpa.free(cur_bytes.value);
        const cur = layout.XattrLayout.decode(cur_bytes.value, self.geo) catch |e| {
            log.debug("promotion ino {d}: the layout record failed to decode ({t})", .{ ino, e });
            return .{ .ok = false };
        };
        if (cur.kind != .staged or !std.mem.eql(u8, &cur.file_id, &k.file_id)) {
            stats.promotions_stale.inc();
            log.debug("promotion ino {d}: stale — layout kind {t}, file id {s}: the layout does not name this record", .{ ino, cur.kind, if (std.mem.eql(u8, &cur.file_id, &k.file_id)) "same" else "DIFFERENT" });
            return .{ .ok = false, .unnamed = true };
        }
        if (st.seg.residentGeneration(k) != generation) {
            stats.promotions_stale.inc();
            log.debug("promotion ino {d}: stale — resident generation {?d} vs leased {d}", .{ ino, st.seg.residentGeneration(k), generation });
            return .{ .ok = false };
        }
        const tag = (self.pickPromotionVolumeForIno(ino) catch return .{ .ok = false }) orelse {
            log.debug("promotion ino {d}: no data volume to promote onto", .{ino});
            return .{ .ok = false };
        };
        var out = self.promoteOnto(io, ino, k, generation, image, cur, cur_bytes.coll_seq, tag);
        // The picked volume had no block (its latch landed on this mint):
        // ONE retry on another volume with supply in sight, the write path's
        // `allocatePlacedMint` law — else the store's refusal stands.
        if (out.no_space) if (self.volumeWithSupplyOtherThan(tag)) |other| {
            stats.promotions_replaced.inc();
            out = self.promoteOnto(io, ino, k, generation, image, cur, cur_bytes.coll_seq, other);
        };
        // A payload that fits inline has a home the data store's fill
        // cannot refuse (decision 0003 §CD): the record. Its claim on the
        // store is nothing (`staging.StoreClaim`), so the write admitted it
        // past a full store, and its sync point owes no ENOSPC.
        if (out.no_space and cur.size <= self.inline_max) {
            stats.promotions_inline_fallbacks.inc();
            out = .{ .ok = self.promoteInline(ino, cur, cur_bytes.coll_seq, image, k, generation), .store_refused = true };
            if (!out.ok) stats.promotions_failed.inc();
            return out;
        }
        if (out.no_space) stats.promotions_enospc.inc();
        return out;
    }

    /// The router's placement (health- and fill-weighted), unless the
    /// picked volume's fresh supply is LATCHED exhausted while another
    /// active volume's is not — the write path's law (`write_admit.Picker`
    /// skips a latched allocator while any other has supply). The placement
    /// table is rebuilt on the health cadence, never per write, so a volume
    /// that just filled keeps its band until then: a promotion placed on it
    /// answered ENOSPC with the other volume half empty (generic/750:
    /// "no free block … 520 MB free in sight").
    /// Under per-slot pack scoping (`scope != 0`), keep one slot's packed
    /// promotions on a single data volume (reusing any already-open pack for
    /// `scope`, else hashing `scope` across active non-latched volumes) so a
    /// slot does not open `D` half-empty pack blocks at once while distinct
    /// slots still balance evenly across all data volumes.
    fn pickPromotionVolumeForIno(self: *DataPlane, ino: u64) Allocator.Error!?u64 {
        const scope = self.packScopeForIno(ino);
        if (scope != 0) {
            if (self.packer) |*p| if (p.openVolumeForScope(scope)) |open_tag| {
                if (self.vols.byTag(open_tag)) |v| if (v.isActive()) return open_tag;
            };
            var active: [router.MAX_VOLUMES]u64 = undefined;
            var n_act: usize = 0;
            for (self.vols.rows[0..self.vols.n()]) |*r| {
                const v = &r.*.?;
                if (v.isActive() and !v.alloc.freshSupplyLatched()) {
                    active[n_act] = v.vol_tag;
                    n_act += 1;
                }
            }
            if (n_act > 0) return active[@intCast(scope % n_act)];
        }
        return self.pickPromotionVolume();
    }

    fn pickPromotionVolume(self: *DataPlane) Allocator.Error!?u64 {
        const tag = (try self.rt.pickVolume()) orelse return null;
        const picked = self.vols.byTag(tag) orelse return tag;
        if (!picked.alloc.freshSupplyLatched()) return tag;
        return self.volumeWithSupplyOtherThan(tag) orelse tag;
    }

    /// An active volume other than `tag` whose fresh supply is not latched.
    fn volumeWithSupplyOtherThan(self: *DataPlane, tag: u64) ?u64 {
        for (self.vols.rows[0..self.vols.n()]) |*r| {
            const v = &r.*.?;
            if (v.vol_tag != tag and v.isActive() and !v.alloc.freshSupplyLatched()) return v.vol_tag;
        }
        return null;
    }

    /// The promotion onto `tag`: ONE transform (the stored image decides the
    /// arm and is the image the own-block / packed arm lands), the dispatch,
    /// the arm.
    fn promoteOnto(self: *DataPlane, io: Io, ino: u64, k: staging.StagingKey, generation: u64, image: []const u8, cur: layout.Layout, coll_seq: u8, tag: u64) Promoted {
        const policy = if (self.packer) |*p| p.policy else pack.Policy{ .enabled = false, .max_slot = self.chunk / 2 };
        const stored = self.transformWrite(tag, image) catch |e| {
            log.debug("promotion ino {d}: the transform refused ({t})", .{ ino, e });
            return .{ .ok = false };
        };
        defer stored.release(self);
        const stored_len: u64 = stored.bytes.len;
        const d = pack.dispatch(policy, cur.size, stored_len, self.inline_max, self.chunk) catch |e| {
            stats.promotions_failed.inc();
            log.debug("promotion ino {d}: no arm for size {d} / stored {d} ({t})", .{ ino, cur.size, stored_len, e });
            return .{ .ok = false };
        };
        const out: Promoted = switch (d) {
            .inline_ => .{ .ok = self.promoteInline(ino, cur, coll_seq, image, k, generation) },
            .own_block => self.promoteOwnBlock(io, ino, cur, coll_seq, tag, stored.bytes, k, generation),
            .packed_ => blk: {
                // The durable copy the pack commit displaces is a live owner
                // until `promoteStaged` releases it (decision 0003 §AH.1).
                const copy = cur.durableCopy();
                if (copy) |m| self.releaseHolds().hold(&.{m});
                const p = self.promotePacked(io, ino, cur, coll_seq, tag, stored.bytes, k, generation);
                if (copy) |m| if (p.displaced == null) self.releaseHolds().drop(&.{m});
                break :blk p;
            },
        };
        if (out.ok) {} else if (out.no_space) {
            log.debug("promotion ino {d}: the {t} arm found no free block on vol {x:0>16} (size {d}, stored {d})", .{ ino, d, tag, cur.size, stored_len });
        } else {
            stats.promotions_failed.inc();
            log.debug("promotion ino {d}: the {t} arm declined (size {d}, stored {d})", .{ ino, d, cur.size, stored_len });
        }
        return out;
    }

    fn promoteInline(self: *DataPlane, ino: u64, prev: layout.Layout, coll_seq: u8, image: []const u8, k: staging.StagingKey, generation: u64) bool {
        const data = image[0..@intCast(@min(image.len, prev.size))];
        const t = self.backend.begin(@src()) catch return false;
        layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = layout.Layout.inlineData(prev.size, data), .proofs = &.{} }, self.refsSeam(), self.geo) catch {
            self.backend.abandon(t);
            return false;
        };
        self.backend.commit(t) catch return false;
        _ = staging.releaseStaged(&self.stage.?.pool, &self.stage.?.seg, self.stage.?.cache, k, generation);
        pack.stats.layout_promoted_inline.inc();
        return true;
    }

    fn promoteOwnBlock(self: *DataPlane, io: Io, ino: u64, prev: layout.Layout, coll_seq: u8, tag: u64, stored: []const u8, k: staging.StagingKey, generation: u64) Promoted {
        const ob = self.ownBlockStored(io, ino, tag, stored) catch |e| {
            log.debug("promotion ino {d}: own block refused ({t})", .{ ino, e });
            return .{ .ok = false, .no_space = e == error.NoSpaceLeft };
        };
        const entries = [_]layout.MapEntryWire{(layout.MapEntry{ .block = 0, .mapping = ob.mapping }).encode()};
        const t = self.backend.begin(@src()) catch {
            self.abandonOwnBlock(ob);
            return .{ .ok = false };
        };
        layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = layout.Layout.stripedInline(prev.size, &entries), .proofs = &.{ob.proof} }, self.refsSeam(), self.geo) catch {
            self.backend.abandon(t);
            self.abandonOwnBlock(ob);
            return .{ .ok = false };
        };
        self.backend.commit(t) catch {
            self.abandonOwnBlock(ob);
            return .{ .ok = false };
        };
        self.ownBlockPublished(ob);
        _ = staging.releaseStaged(&self.stage.?.pool, &self.stage.?.seg, self.stage.?.cache, k, generation);
        pack.stats.layout_promoted_block.inc();
        return .{ .ok = true };
    }

    /// The packed arm under the caller's (3.5) + (3.7): `cur` was just
    /// decoded under the same locks and cannot move while they are held, so
    /// pass it directly to `pack.commitLocked` instead of re-reading and
    /// re-decoding the layout record a second time.
    fn promotePacked(self: *DataPlane, io: Io, ino: u64, cur: layout.Layout, coll_seq: u8, tag: u64, stored: []const u8, k: staging.StagingKey, generation: u64) Promoted {
        const p = &(self.packer orelse return .{ .ok = false });
        const st = &self.stage.?;
        const prepared = (p.prepare(io, .{ .vol_tag = tag, .scope = self.packScopeForIno(ino) }, stored, clock.monotonicCoarseNs()) catch |e| {
            log.debug("promotion ino {d}: pack prepare refused ({t})", .{ ino, e });
            return .{ .ok = false, .no_space = e == error.StorageFull };
        }) orelse {
            // Stopped for the batch by a refill that found no free block
            // (OQ-1): the store's refusal for every tenant behind it.
            log.debug("promotion ino {d}: the pack arm is stopped", .{ino});
            return .{ .ok = false, .no_space = true };
        };
        // DUR-1: the tenant's DMA on stable storage before the packed
        // layout naming it publishes.
        if (self.vols.byTag(tag)) |v| self.promotionBarrier(io, v) catch |e| {
            p.abandonPrepared(prepared);
            log.debug("promotion ino {d}: the pack arm's barrier failed ({t})", .{ ino, e });
            return .{ .ok = false };
        };
        const t = self.backend.begin(@src()) catch {
            p.abandonPrepared(prepared);
            return .{ .ok = false };
        };
        const CurrentCtx = struct {
            cur: layout.Layout,
            fn lookup(ctx: *anyopaque, _: u64) ?layout.Layout {
                const c: *const @This() = @ptrCast(@alignCast(ctx));
                return c.cur;
            }
        };
        var lctx: CurrentCtx = .{ .cur = cur };
        const outcome = p.commitLocked(prepared, .{
            .ino = ino,
            .name_key = self.name_key,
            .coll_seq = coll_seq,
            .file_id = k.file_id,
            .generation = generation,
            .lookup = .{ .ctx = &lctx, .current = &CurrentCtx.lookup },
            .refs = self.refsSeam(),
            .commit = .{ .ctx = self, .commit = &packCommit },
            .pool = &st.pool,
            .seg = &st.seg,
            .cache = st.cache,
            .geo = self.geo,
        }, t);
        return switch (outcome) {
            .committed => |displaced| .{ .ok = true, .displaced = displaced },
            .stale => blk: {
                self.backend.abandon(t);
                log.debug("promotion ino {d}: the pack commit answered stale", .{ino});
                break :blk .{ .ok = false };
            },
            .failed => |why| blk: {
                // A failed COMMIT already consumed the tx (`KvBackend.commit`'s
                // contract); only a failed publish leaves it ours to abandon.
                if (why == .publish) self.backend.abandon(t);
                log.debug("promotion ino {d}: the pack commit answered failed ({t})", .{ ino, why });
                break :blk .{ .ok = false };
            },
        };
    }

    fn packCommit(ctx: *anyopaque, t: *tx_mod.KvTx) pack.CommitError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.backend.commit(t) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.CommitFailed,
        };
    }

    fn packAllocSeam(self: *DataPlane) pack.AllocSeam {
        return .{ .ctx = self, .allocate_placed = &packAllocatePlaced, .pin = &packPin, .release = &packRelease, .publish = &packPublish, .abandon = &packAbandon, .refcount = &packRefcount };
    }

    fn packAllocatePlaced(ctx: *anyopaque, k: pack.PackKey) pack.AllocError!pack.Mint {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(k.vol_tag) orelse return error.VolumeFailed;
        const m = enospc.allocateWithValve(v.alloc, self.io, enospc.Valve.fromReclaimer(self.reclaimer)) catch |e| return switch (e) {
            error.StorageFull => error.StorageFull,
            error.ReadOnly, error.PlaneRefused, error.NotFree => error.VolumeFailed,
        };
        return .{ .offset = m.offset, .incarnation = m.stamp };
    }

    fn packPin(ctx: *anyopaque, vol_tag: u64, offset: u64) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(vol_tag) orelse return false;
        return v.alloc.incrementRefcount(v.alloc.idxOf(offset));
    }

    fn packRelease(ctx: *anyopaque, vol_tag: u64, offset: u64) pack.ReleaseVerdict {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(vol_tag) orelse return .untracked;
        const idx = v.alloc.idxOf(offset);
        return switch (self.reclaimer.freeBlock(self.io, @intCast(v.ordinal), idx, v.alloc.stampOf(idx))) {
            .terminal => .terminal,
            .nonterminal => .nonterminal,
            .refused => .untracked,
        };
    }

    fn packPublish(ctx: *anyopaque, vol_tag: u64, offset: u64) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(vol_tag) orelse return;
        v.alloc.publishBlock(v.alloc.idxOf(offset));
    }

    fn packAbandon(ctx: *anyopaque, vol_tag: u64, offset: u64) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(vol_tag) orelse return;
        v.alloc.abandonUnpublished(v.alloc.idxOf(offset));
    }

    fn packRefcount(ctx: *anyopaque, vol_tag: u64, offset: u64) u32 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(vol_tag) orelse return 0;
        return v.alloc.refcount(v.alloc.idxOf(offset)) orelse 0;
    }

    fn packReadSeam(self: *DataPlane) pack.ReadSeam {
        return .{ .ctx = self, .read_range = &packReadRange };
    }

    fn packReadRange(ctx: *anyopaque, vol_tag: u64, device_off: u64, _: u64, out: []u8) pack.ReadError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.deviceRead(vol_tag, device_off, out, .pack) catch |e| return switch (e) {
            error.WorkerShutdown => error.WorkerShutdown,
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
    }

    // ---- the device seam (write path, overlay, patch, fsync, pack) ----

    fn deviceOf(self: *DataPlane, vol_tag: u64) ?*nvme_dev.Device {
        const v = self.vols.byTag(vol_tag) orelse {
            stats.unresolved_volume.fire("a device op named a volume tag no mounted volume carries");
            return null;
        };
        return self.devs[v.ordinal];
    }

    /// Raw O_DIRECT fd for `vol_tag` (used by worker-inline FUSE W1 direct writes).
    pub fn directFdOf(self: *DataPlane, vol_tag: u64) ?linux.fd_t {
        const dev = self.deviceOf(vol_tag) orelse return null;
        return dev.directFd();
    }

    pub fn deviceSeam(self: *DataPlane) seams.DeviceSeam {
        return .{ .ctx = self, .vtable = &device_vtable };
    }

    const device_vtable: seams.DeviceSeam.VTable = .{ .write = &devWrite, .write_fixed = &devWriteFixed, .read = &devRead, .flush = &devFlush, .await_held = &devAwaitHeld };

    fn mapDma(e: nvme_dev.DeviceError) seams.DmaError {
        return switch (e) {
            error.NoSpaceLeft => error.NoSpaceLeft,
            error.WorkerShutdown, error.WorkerClosed, error.LaneStopped => error.WorkerShutdown,
            error.VolumeFailed => error.VolumeFailed,
            error.WriterGuardFenced, error.ReservationConflict, error.DismountRefused => error.WriterGuardFenced,
            error.Held => error.Held,
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
    }

    comptime {
        const device_names = @typeInfo(nvme_dev.DeviceError).error_set.error_names orelse @compileError("DeviceError has no names");
        const dma_names = @typeInfo(seams.DmaError).error_set.error_names orelse @compileError("DmaError has no names");
        var device_has_held = false;
        var dma_has_held = false;
        for (device_names) |n| device_has_held = device_has_held or std.mem.eql(u8, n, "Held");
        for (dma_names) |n| dma_has_held = dma_has_held or std.mem.eql(u8, n, "Held");
        if (!device_has_held) @compileError("DeviceError must contain Held (decision 0004 §4.16b)");
        if (!dma_has_held) @compileError("DmaError must contain Held (decision 0004 §4.16b)");
    }

    fn deviceWrite(self: *DataPlane, vol_tag: u64, offset: u64, data: []const u8, held_gen: *u62) nvme_dev.DeviceError!void {
        const dev = self.deviceOf(vol_tag) orelse return error.VolumeFailed;
        try dev.writeBlockCapture(offset, data, held_gen);
    }

    fn devWrite(ctx: *anyopaque, vol_tag: u64, offset: u64, data: []const u8, held_gen: *u62) seams.DmaError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.deviceWrite(vol_tag, offset, data, held_gen) catch |e| return mapDma(e);
    }

    /// `WRITE_FIXED(device ← slot)` through the session's face: the held
    /// payload lands from the app's pages with zero daemon passes. If `O_DIRECT`
    /// rejects an unaligned `FOPEN_DIRECT_IO` user buffer (`error.Unaligned`),
    /// extract into the page-aligned bounce buffer and write via `deviceWrite`.
    fn devWriteFixed(ctx: *anyopaque, vol_tag: u64, offset: u64, src: seams.HeldSource, held_gen: *u62) seams.DmaError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const face = self.held_store orelse return error.WorkerShutdown;
        const dev = self.deviceOf(vol_tag) orelse return error.VolumeFailed;
        face.store(face.ctx, src, dev.directFd(), offset, self.io) catch |e| switch (e) {
            error.Unaligned => {
                const extract_fn = face.extract orelse {
                    stats.held_store_failures.inc();
                    return error.InputOutput;
                };
                const bytes = extract_fn(face.ctx, src, self.io) catch |ee| {
                    stats.held_store_failures.inc();
                    return switch (ee) {
                        error.SessionClosed => error.WorkerShutdown,
                        error.SlotNotHeld, error.BridgeFailed, error.Unaligned => error.InputOutput,
                    };
                };
                return self.deviceWrite(vol_tag, offset, bytes[0..src.len], held_gen) catch |we| mapDma(we);
            },
            error.SessionClosed => {
                stats.held_store_failures.inc();
                return error.WorkerShutdown;
            },
            error.SlotNotHeld, error.BridgeFailed => {
                stats.held_store_failures.inc();
                return error.InputOutput;
            },
        };
        stats.held_stores.inc();
        stats.held_store_bytes.add(src.len);
    }

    /// Who asked for a device read — the ledger arm its bytes land in. The
    /// read path counts its own purpose arms (`read_path.stats.read_dma_*`)
    /// at its DMA sites; the other three are counted here.
    const ReadPurpose = enum { read_path, write_side, compose, pack };

    /// Any window: aligned straight into `out`, else bounced through a
    /// pooled read of the enclosing grain window. THE ONE data-plane read
    /// choke point: every DMA'd byte lands in `data_device_read_bytes`.
    fn deviceRead(self: *DataPlane, vol_tag: u64, offset: u64, out: []u8, purpose: ReadPurpose) Error!void {
        const dev = self.deviceOf(vol_tag) orelse return error.VolumeFailed;
        if (out.len == 0) return;
        var moved: u64 = out.len;
        if (derive.isAligned(offset, layout.GRAIN) and derive.isAligned(out.len, layout.GRAIN) and derive.isAligned(@intFromPtr(out.ptr), layout.GRAIN)) {
            dev.readInto(offset, out) catch |e| return mapRead(e);
        } else {
            stats.device_read_bounces.inc();
            const start = derive.alignDown(offset, layout.GRAIN);
            const end = derive.alignUp(offset + out.len, layout.GRAIN);
            const buf = dev.readBlock(start, @intCast(end - start)) catch |e| return mapRead(e);
            defer buf.release();
            @memcpy(out, buf.bytes()[@intCast(offset - start)..][0..out.len]);
            moved = end - start;
        }
        stats.data_device_read_bytes.add(moved);
        switch (purpose) {
            .read_path => {},
            .write_side => stats.write_side_read_dma_bytes.add(moved),
            .compose => stats.compose_read_dma_bytes.add(moved),
            .pack => stats.pack_read_dma_bytes.add(moved),
        }
    }

    fn mapRead(e: nvme_dev.DeviceError) Error {
        return switch (e) {
            error.ShortRead => error.ShortRead,
            error.WorkerShutdown, error.WorkerClosed, error.LaneStopped => error.WorkerShutdown,
            error.VolumeFailed => error.VolumeFailed,
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
    }

    fn devRead(ctx: *anyopaque, vol_tag: u64, offset: u64, out: []u8) seams.ReadError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        self.deviceRead(vol_tag, offset, out, .write_side) catch |e| return switch (e) {
            error.ShortRead => error.ShortRead,
            error.WorkerShutdown => error.WorkerShutdown,
            error.VolumeFailed => error.VolumeFailed,
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
    }

    fn devFlush(ctx: *anyopaque, vol_tag: u64, held_gen: *u62) seams.DmaError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const dev = self.deviceOf(vol_tag) orelse return error.VolumeFailed;
        dev.flushCapture(held_gen) catch |e| return mapDma(e);
    }

    fn devAwaitHeld(ctx: *anyopaque, vol_tag: u64, gen: u62) seams.DeviceSeam.HeldWait {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const src = self.readmit orelse return .cleared;
        return switch (src.awaitHeld(src.ctx, vol_tag, gen)) {
            .cleared => .cleared,
            .terminal => .terminal,
        };
    }

    /// The pack's DMA seam (the same device write; the proof minted by the
    /// seam's completion).
    fn dmaSeam(self: *DataPlane) layout.DmaSeam {
        return .{ .ctx = self, .write_fn = &dmaWrite };
    }

    fn dmaWrite(ctx: *anyopaque, vol_tag: u64, offset: u64, data: []const u8) layout.DmaError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        var gen: u62 = 0;
        self.deviceWrite(vol_tag, offset, data, &gen) catch |e| return mapDma(e);
    }

    // ---- the transform seams ----

    /// A stored image in a pooled scratch, held until `release` — across
    /// the DMA that lands it (the own-block act, the pack prepare). On a
    /// passthrough set the bytes are `plain` itself and nothing is held.
    pub const Stored = struct {
        bytes: []const u8,
        scratch: ?transform.ScratchPool.Buf,

        pub fn release(self: Stored, plane: *DataPlane) void {
            if (self.scratch) |b| plane.xform.?.scratches.release(plane.io, b);
        }
    };

    /// The stored image of `plain`: a codec of this lane's own over a
    /// pooled scratch (no plane-wide lock).
    pub fn transformWrite(self: *DataPlane, vol_tag: u64, plain: []const u8) Error!Stored {
        _ = vol_tag;
        const x = &(self.xform orelse return .{ .bytes = plain, .scratch = null });
        const scratch = x.scratches.acquire(self.io);
        errdefer x.scratches.release(self.io, scratch);
        const codec = x.codecs.acquire(self.io);
        defer x.codecs.release(self.io, codec);
        const bytes = codec.processWrite(plain, scratch) catch return error.InputOutput;
        return .{ .bytes = bytes, .scratch = scratch };
    }

    /// The plaintext of a stored `image` into `out` (≥ `scratchLen`) through
    /// a pooled codec: the plane's whole-image decode (fsck's scrub face,
    /// `readMappingImage`).
    pub fn decodeStored(self: *DataPlane, image: []u8, out: []u8) error{Corrupt}![]const u8 {
        const x = &self.xform.?;
        const codec = x.codecs.acquire(self.io);
        defer x.codecs.release(self.io, codec);
        return codec.processRead(image, out) catch return error.Corrupt;
    }

    fn transformSeam(self: *DataPlane) accumulate.TransformSeam {
        if (self.xform == null) return accumulate.TransformSeam.passthrough;
        return .{ .ctx = self, .process_write = &seamProcessWrite, .scratch_len = &seamScratchLen };
    }

    /// `seams.ImageSeam` on a transformed set: the write side's seeds read
    /// the block's PLAINTEXT image (`readMappingPlain` decodes the frame),
    /// never the raw frame bytes.
    fn imageSeamRead(ctx: ?*anyopaque, b: Mapping, out: []u8) seams.ReadError!void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        const plain = self.readMappingPlain(b, out) catch |e| return switch (e) {
            error.ShortRead => error.ShortRead,
            error.WorkerShutdown => error.WorkerShutdown,
            error.VolumeFailed => error.VolumeFailed,
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
        // A frame that decoded short (a truncate-clipped image) reads zeros past its end.
        if (plain.len < out.len) @memset(out[plain.len..], 0);
    }

    fn seamProcessWrite(ctx: ?*anyopaque, _: u64, plain: []const u8, scratch: []u8) anyerror![]const u8 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        const x = &self.xform.?;
        const codec = x.codecs.acquire(self.io);
        defer x.codecs.release(self.io, codec);
        return codec.processWrite(plain, scratch);
    }

    fn seamScratchLen(ctx: ?*anyopaque, _: u64) usize {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        return @intCast(transform.scratchLen(@intCast(self.block_size)));
    }

    fn decodeImage(ctx: *anyopaque, image: []u8, out: []u8) error{Corrupt}![]const u8 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return self.decodeStored(image, out);
    }

    /// The framed sub-block read's two seams (decision 0003 §K7): the span
    /// is pure over the header page; the frame decode runs on a codec of
    /// this lane's own (§K10: no plane-wide lock).
    fn decodeFrameSpan(ctx: *anyopaque, page: []const u8, rel_s: u64, rel_e: u64) error{Corrupt}!read_path.FrameSpan {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const x = &self.xform.?;
        const h = transform.decodeHeader(x.t.cfg, page) catch return error.Corrupt;
        const t = transform.decodeTable(x.t.cfg, h, page) catch return error.Corrupt;
        return transform.frameSpan(h, t, rel_s, rel_e) catch return error.Corrupt;
    }

    fn decodeRange(ctx: *anyopaque, page: []const u8, window: []u8, window_off: u64, span: read_path.FrameSpan, out: []u8) error{Corrupt}![]const u8 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const x = &self.xform.?;
        const codec = x.codecs.acquire(self.io);
        defer x.codecs.release(self.io, codec);
        return codec.decodeFrames(page, window, window_off, span, out) catch return error.Corrupt;
    }

    // ---- the block-map authority (seams.MapSeam) ----

    pub fn mapSeam(self: *DataPlane) seams.MapSeam {
        return .{ .ctx = self, .vtable = &map_vtable };
    }

    const map_vtable: seams.MapSeam.VTable = .{ .lookup = &mapLookup, .reserved = &mapReserved, .view = &mapView, .merge = &mapMerge, .punch = &mapPunch, .shift = &mapShift, .current_fencing = &mapFencing, .size_epoch = &mapSizeEpoch, .resolve_fault = &mapResolveFault, .foreign_write_epoch = &mapForeignWriteEpoch, .zero_covered = &mapZeroCovered, .is_foreign = &mapIsForeign };

    /// The layout record of `ino`: the xattr chain at the layout name's
    /// hash, the record named `layout` (owned bytes) and its chain slot.
    /// A FOREIGN slot's record comes under its holder's token (charter
    /// §5.5: tokens are the ONLY foreign-read method; the grant carries
    /// the carried xattrs, `layout` among them), never off this mount's
    /// projection.
    const LayoutRecord = struct { value: []u8, coll_seq: u8 };

    pub fn layoutRecord(self: *DataPlane, ino: u64) Error!?LayoutRecord {
        return self.layoutRecordWith(self.gpa, ino);
    }

    /// `layoutRecord` with the copy owned by `a` (the process allocator,
    /// or a merge's slab — `merge_scratch`).
    pub fn layoutRecordWith(self: *DataPlane, a: Allocator, ino: u64) Error!?LayoutRecord {
        if (self.foreign_layout) |f| switch (try f.lookup(f.ctx, a, ino)) {
            .local => {},
            .gone => return null,
            // A token page's chain slot is the holder's; a foreign record
            // is read, never republished from here (the publish ships).
            .foreign => |x| return if (x.layout) |v| .{ .value = v, .coll_seq = 0 } else null,
        };
        const h = key.xattrNameHash56(layout.LAYOUT_XATTR_NAME, self.name_key);
        // The chain's first slot holds the record unless another name of
        // the same 56-bit hash took it first (or took it and was removed):
        // ONE copy off the borrowed view answers the common case (the
        // store's own copy was a second one); the chain range (a list, a
        // copy of every key and value, then this record's copy again) only
        // when slot 0 is not `layout`. The read path resolves a layout per
        // cold read (`docs/evidence/rung-10-dev-perf.md` §3.4).
        const Probe = union(enum) { copied: []u8, other_name, corrupt, oom };
        const Copy = struct {
            a: Allocator,
            fn visit(q: @This(), v: []const u8) Probe {
                const xv = record.XattrValue.decode(v) catch return .corrupt;
                if (!std.mem.eql(u8, xv.name, layout.LAYOUT_XATTR_NAME)) return .other_name;
                return .{ .copied = q.a.dupe(u8, v) catch return .oom };
            }
        };
        switch ((self.backend.lookupView(a, key.TREE_XATTRS, &key.xattrKey(ino, h, 0), Probe, Copy{ .a = a }, Copy.visit) catch |e| return KvBackend.coreError(e)) orelse .other_name) {
            .copied => |v| return .{ .value = v, .coll_seq = 0 },
            .other_name => {},
            .corrupt => return error.InputOutput,
            .oom => return error.OutOfMemory,
        }
        return self.layoutChain(a, ino, h);
    }

    /// The layout record off its xattr chain when slot 0 is not `layout`.
    fn layoutChain(self: *DataPlane, a: Allocator, ino: u64, h: u64) Error!?LayoutRecord {
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(self.gpa, &kvs);
        const start = key.xattrKey(ino, h, 0);
        const end = key.xattrKey(ino, h, std.math.maxInt(u8));
        self.backend.range(self.gpa, key.TREE_XATTRS, &start, &end, std.math.maxInt(u8) + 1, &kvs) catch |e| return KvBackend.coreError(e);
        for (kvs.items) |kv| {
            const xv = record.XattrValue.decode(kv.value) catch return error.InputOutput;
            if (std.mem.eql(u8, xv.name, layout.LAYOUT_XATTR_NAME)) {
                return .{ .value = try a.dupe(u8, kv.value), .coll_seq = kv.key[kv.key.len - 1] };
            }
        }
        return null;
    }

    /// The `layoutPoint` visitor over a borrowed (or owned) layout record;
    /// with a `fill` the record (or its absence) also goes into the read
    /// view under the generations the caller captured before its lookups.
    const PointProbe = union(enum) { point: layout.Point, other_name, corrupt };
    const ViewFill = struct { facts: read_view.InodeFacts, gen: u64, moves: u64 };
    const PointQuery = struct {
        plane: *DataPlane,
        ino: u64,
        block: ?u32,
        fill: ?ViewFill,
        fn visit(q: @This(), v: []const u8) PointProbe {
            const xv = record.XattrValue.decode(v) catch return .corrupt;
            if (!std.mem.eql(u8, xv.name, layout.LAYOUT_XATTR_NAME)) return .other_name;
            const p = layout.resolvePoint(xv.value, q.plane.geo, q.block) catch return .corrupt;
            if (q.fill) |f| {
                if (q.block) |b| {
                    q.plane.view.fill(q.ino, f.facts, xv.value, f.gen, f.moves);
                    if (p.kind == .striped and p.kvmap == null) {
                        q.plane.view.fillBlock(q.ino, b, p.binding, f.gen, f.moves);
                    }
                } else {
                    q.plane.view.fillHead(q.ino, f.facts, xv.value, f.gen, f.moves);
                }
            }
            return .{ .point = p };
        }
    };

    /// What one op needs of `ino`: the inode record's size (null = no
    /// inode; the parked claim folded by `claimedSize`) and the layout as
    /// `layout.resolvePoint` reads it for `block` (null = no record: an
    /// inline file never written). Served off the read view when it holds
    /// the ino current (`read_view.zig`: no KV lookup, no divert ask);
    /// else the divert's verdict, then the two store lookups off the node
    /// cache's borrowed records (`docs/evidence/rung-10-layoutlookup.md`),
    /// the view filled on the way out of a local lookup under the witness
    /// generation and slot-move epoch read BEFORE them.
    /// `flags`: the inode record's (`record.INODE_FLAG_*`; 0 with no record).
    const Resolved = struct { size: ?u64, flags: u32 = 0, point: ?layout.Point };

    fn resolveAt(self: *DataPlane, ino: u64, block: ?u32) Error!?Resolved {
        if (block) |b| {
            // 1. Hot ≤ 256 inline-map files: wide table answers header + block in one seqlock read.
            if (self.view.lookup(ino, b)) |v| return .{ .size = v.size, .flags = v.flags, .point = v.point };
            // 2. Overflow > 256 hot files: compact 4,096-slot header + 16,384-slot block table.
            if (self.view.lookupHead(ino)) |v| {
                if (v.point == null or v.point.?.kind != .striped or v.point.?.kvmap != null) {
                    return .{ .size = v.size, .flags = v.flags, .point = v.point };
                }
                switch (self.view.lookupBlock(ino, b)) {
                    .hole => return .{ .size = v.size, .flags = v.flags, .point = v.point },
                    .mapping => |m| {
                        var pt = v.point.?;
                        pt.binding = m;
                        return .{ .size = v.size, .flags = v.flags, .point = pt };
                    },
                    .miss => {},
                }
            }
        } else {
            // Header-only query: 4,096-slot compact header table (zero 64 KiB body copy).
            if (self.view.lookupHead(ino)) |v| return .{ .size = v.size, .flags = v.flags, .point = v.point };
        }
        if (self.foreign_layout) |f| switch (f.lookup(f.ctx, self.gpa, ino) catch |e| {
            if (e == error.WouldBlock) return error.WouldBlock;
            return self.noteResolveFault(ino, e);
        }) {
            .local => {},
            .gone => return null,
            // A foreign record is the holder's, owned (`layoutRecord`): never cached here.
            .foreign => |x| return .{ .size = x.size, .flags = x.flags, .point = if (x.layout) |v| self.foreignPoint(v, block) catch |e| return self.noteResolveFault(ino, e) else null },
        };
        const gen = ino_witness.genOf(ino);
        const moves = self.view.movesNow();
        const facts = try self.inodeRecordFacts(ino);
        // An inode-less layout is a destroy in flight: resolved, not cached.
        // A `-o ro` reader's projection moves without a leaf apply (the
        // checkpoint it adopts), so it is never cached either.
        const fill: ?ViewFill = if (facts != null and !self.backend.isReader()) .{ .facts = facts.?, .gen = gen, .moves = moves } else null;
        const point = try self.layoutPointLocal(ino, block, fill);
        return .{ .size = if (facts) |f| f.size else null, .flags = if (facts) |f| f.flags else 0, .point = point };
    }

    /// Cached header projection for `KvFs.read` / `KvFs.writeArm` /
    /// `KvFs.writeStriped` off the 4,096-slot compact header table (zero KV
    /// lookup on warm local inos; null on miss, stale, foreign, or `-o ro`
    /// reader).
    pub const CachedReadHead = struct {
        size: u64,
        flags: u32 = 0,
        uid: u32 = 0,
        gid: u32 = 0,
        projid: u32 = 0,
        atime: u64 = 0,
        mtime: u64 = 0,
        ctime: u64 = 0,
        kind: layout.Kind,
        file_id: layout.FileId = layout.zero_file_id,
        durable_copy: ?layout.Mapping = null,
    };

    pub fn cachedReadHead(self: *DataPlane, ino: u64) ?CachedReadHead {
        const v = self.view.lookupHead(ino) orelse return null;
        return .{
            .size = v.size,
            .flags = v.flags,
            .uid = v.uid,
            .gid = v.gid,
            .projid = v.projid,
            .atime = v.atime,
            .mtime = v.mtime,
            .ctime = v.ctime,
            .kind = if (v.point) |p| p.kind else .inline_,
            .file_id = if (v.point) |p| p.file_id else layout.zero_file_id,
            .durable_copy = if (v.point) |p| p.durable_copy else null,
        };
    }

    pub fn cachedLayoutKind(self: *DataPlane, ino: u64) ?layout.Kind {
        const v = self.view.lookupHead(ino) orelse return null;
        return if (v.point) |p| p.kind else .inline_;
    }

    /// `layoutPoint` of a record the token page carried (owned; freed here).
    fn foreignPoint(self: *DataPlane, owned: []u8, block: ?u32) Error!?layout.Point {
        defer self.gpa.free(owned);
        return switch (PointQuery.visit(.{ .plane = self, .ino = 0, .block = block, .fill = null }, owned)) {
            .point => |p| p,
            .other_name, .corrupt => error.InputOutput,
        };
    }

    /// The layout point of this mount's own slot (the foreign verdict
    /// already `local`), off the borrowed record at the chain's slot 0 or
    /// the owned chain copy; `fill` installs what it read into the view.
    fn layoutPointLocal(self: *DataPlane, ino: u64, block: ?u32, fill: ?ViewFill) Error!?layout.Point {
        const q: PointQuery = .{ .plane = self, .ino = ino, .block = block, .fill = fill };
        const h = key.xattrNameHash56(layout.LAYOUT_XATTR_NAME, self.name_key);
        switch ((self.backend.lookupView(self.gpa, key.TREE_XATTRS, &key.xattrKey(ino, h, 0), PointProbe, q, PointQuery.visit) catch |e| return KvBackend.coreError(e)) orelse .other_name) {
            .point => |p| return p,
            .corrupt => return error.InputOutput,
            .other_name => {},
        }
        const owned = ((try self.layoutChain(self.gpa, ino, h)) orelse {
            if (fill) |f| {
                if (block != null) {
                    self.view.fill(ino, f.facts, null, f.gen, f.moves);
                } else {
                    self.view.fillHead(ino, f.facts, null, f.gen, f.moves);
                }
            }
            return null;
        }).value;
        defer self.gpa.free(owned);
        return switch (PointQuery.visit(q, owned)) {
            .point => |p| p,
            .other_name, .corrupt => error.InputOutput,
        };
    }

    /// `layoutPoint`: the layout alone (the write side's map seams).
    fn layoutPoint(self: *DataPlane, ino: u64, block: ?u32) Error!?layout.Point {
        return ((try self.resolveAt(ino, block)) orelse return null).point;
    }

    /// The inode's size as readers and growers see it: the record's under
    /// the parked size claim (decision 0003 §AL.5); null = no inode.
    fn inodeSize(self: *DataPlane, ino: u64) Error!?u64 {
        const r = (try self.resolveAt(ino, null)) orelse return null;
        return self.claimedSize(ino, r.size orelse return null);
    }

    fn claimedSize(self: *DataPlane, ino: u64, size: u64) u64 {
        return @max(size, if (self.claims) |c| c.claimOf(c.ctx, ino) else 0);
    }

    /// The inode record's size and flags off the borrowed record (unfolded,
    /// no copy); null = no record.
    fn inodeRecordFacts(self: *DataPlane, ino: u64) Error!?read_view.InodeFacts {
        const Facts = struct {
            fn of(_: void, bytes: []const u8) ?read_view.InodeFacts {
                const v = record.InodeValue.decode(bytes) catch return null;
                return .{ .size = v.size, .flags = v.flags, .uid = v.uid, .gid = v.gid, .projid = v.projid, .atime = v.atime, .mtime = v.mtime, .ctime = v.ctime };
            }
        };
        const facts = (self.backend.lookupView(self.gpa, key.TREE_INODES, &key.inodeKey(ino), ?read_view.InodeFacts, {}, Facts.of) catch |e| return KvBackend.coreError(e)) orelse return null;
        return facts orelse error.InputOutput;
    }

    /// The inode's record flags (`record.INODE_FLAG_*`) for the direct
    /// arm's WRITE-lease screen (`ipc/host/direct_lease.buildLease`):
    /// through the read view (filled from the record, staled by the
    /// witness on every record change), a foreign slot's off its holder's
    /// token. Null = no record (the lease's own `kind` refusal).
    pub fn inodeRecordFlags(self: *DataPlane, ino: u64) ?u32 {
        const r = (self.resolveAt(ino, null) catch return null) orelse return null;
        if (r.size == null) return null;
        return r.flags;
    }

    /// Is `ino` IMMUTABLE or APPEND-only as its record stands: through the
    /// read view (a hit is current under the witness), else the record.
    /// The promotion's shape publish asks before it publishes a row the
    /// shared-mode admission would read (the admission and the staged-point
    /// fill read the flags off their own resolve); so a restricted inode's
    /// writes always meet the filesystem's record-reading arms, which
    /// refuse (`kv_fs`). Unknown (no record) reads restricted.
    /// The mount's slot-move epoch into the view (decision 0003 §X.1): a
    /// lease transition stales every view filled before it.
    pub fn bindMoves(self: *DataPlane, m: *const sym_moves.Moves) void {
        self.view.bindMoves(&m.epoch);
    }

    /// The binding of `block` as the map stores it, flag and all (null =
    /// a hole, or not striped).
    fn rawBinding(self: *DataPlane, ino: u64, block: u32) ?Mapping {
        const p = (self.layoutPoint(ino, block) catch return null) orelse return null;
        if (p.kind != .striped) return null;
        return if (p.kvmap) |head| self.kvmapLookup(ino, head, block) else p.binding;
    }

    /// The ONE hide (`seams.MapSeam`'s law): an UNWRITTEN binding is a hole
    /// to every reader and every write arm.
    fn written(m: ?Mapping) ?Mapping {
        const b = m orelse return null;
        return if (b.unwritten) null else b;
    }

    fn mapLookup(ctx: *anyopaque, ino: u64, block: u32) ?Mapping {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return written(self.rawBinding(ino, block));
    }

    fn mapReserved(ctx: *anyopaque, ino: u64, block: u32) ?Mapping {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const m = self.rawBinding(ino, block) orelse return null;
        return if (m.unwritten) m else null;
    }

    /// The tree-mapped resolve ladder: an index at or above a live sweep
    /// cursor is a HOLE (shadowed residue); then the window store's span
    /// verdict (a filled span's miss is a definitive hole); then the tree —
    /// ONE range page filled into the store. An unresolvable record is loud
    /// (`kvmap_resolve_failures`), never a fabricated hole.
    fn kvmapLookup(self: *DataPlane, ino: u64, head: layout.Layout.KvmapHead, block: u32) ?Mapping {
        if (head.sweep) |k| if (block >= k) return null;
        // Lock-free `(ino, block)` cache (validated by `ino_witness` covering
        // TREE_INODES/TREE_XATTRS/TREE_BLOCK_MAP and slot-move epoch): avoids
        // `WindowCache`'s per-ino spinlock and shared tick RMW on hot reads.
        switch (self.view.lookupBlock(ino, block)) {
            .hole => return null,
            .mapping => |m| return m,
            .miss => {},
        }
        if (self.foreign_layout) |f| switch ((if (self.test_foreign_map_fail) error.HolderUnreachable else f.mapRecord(f.ctx, self.gpa, ino, block)) catch |e| {
            if (e == error.WouldBlock) return null;
            // `rawBinding` has no error channel: the fault epoch is it (the
            // op that resolved this null answers EIO, never the hole).
            stats.kvmap_foreign_resolve_failures.inc();
            log.warn("ino {d} block {d}: the holder's block map could not be served ({t}) — the op answers EIO", .{ ino, block, e });
            self.bumpResolveFault(ino);
            return null;
        }) {
            .local => {},
            .hole => return null,
            .record => |r| {
                defer self.gpa.free(r.value);
                const rec = kvmap.Rec.fromEntry(r.index, record.MapEntry.decode(r.value) catch {
                    stats.kvmap_resolve_failures.fire("a tree-mapped binding the holder's token carried does not decode");
                    return null;
                }, self.chunk) catch {
                    stats.kvmap_resolve_failures.fire("a tree-mapped binding the holder's token carried does not decode");
                    return null;
                };
                return if (rec.covers(block)) rec.bindingAt(block, self.chunk) else null;
            },
        };
        const gen = ino_witness.genOf(ino);
        const moves = self.view.movesNow();
        if (self.windows.probe(ino, block)) |p| {
            const found: ?Mapping = switch (p) {
                .hole => null,
                .mapping => |m| m,
            };
            if (!self.backend.isReader()) self.view.fillBlock(ino, block, found, gen, moves);
            return found;
        }
        var recs: std.ArrayList(kvmap.Rec) = .empty;
        defer recs.deinit(self.gpa);
        kvmap.rangeCovering(self.mapStore(), self.gpa, ino, block, kvmap.WINDOW_FILL_RECORDS, self.chunk, &recs) catch |e| {
            if (e == error.WouldBlock) return null;
            stats.kvmap_resolve_failures.fire("a tree-mapped binding could not be resolved");
            log.err("ino {d} block {d}: the block-map tree could not be read ({s})", .{ ino, block, @errorName(e) });
            return null;
        };
        var keyed_from: usize = 0;
        var found: ?Mapping = null;
        for (recs.items) |r| {
            if (r.index >= block) keyed_from += 1;
            if (r.covers(block)) found = r.bindingAt(block, self.chunk);
        }
        self.windows.fill(ino, block, recs.items, keyed_from < kvmap.WINDOW_FILL_RECORDS) catch {};
        if (!self.backend.isReader()) self.view.fillBlock(ino, block, found, gen, moves);
        return found;
    }

    fn mapView(ctx: *anyopaque, ino: u64) ?seams.FileView {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const r = (self.resolveAt(ino, null) catch return null) orelse return null;
        const size = self.claimedSize(ino, r.size orelse return null);
        const l = r.point orelse return .{ .kind = .inline_, .size = size, .map_resident = true };
        // A tree-mapped head resolves through `kvmapLookup` as the inline
        // map does through the record: the map is resident either way.
        return .{ .kind = switch (l.kind) {
            .inline_ => .inline_,
            .staged => .staged,
            .packed_ => .packed_,
            .striped => .striped,
        }, .size = size, .map_resident = true };
    }

    fn mapStore(self: *DataPlane) kvmap.Store {
        return kvmap.Store.from(KvBackend, self.backend);
    }

    /// Blocks a size spans (the map's index space is `offset / block_size`).
    fn blocksOf(self: *const DataPlane, size: u64) u64 {
        return (size + self.block_size - 1) / self.block_size;
    }

    fn mapKvErr(e: kvmap.Error) seams.MergeError {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io, error.Corrupt, error.WouldBlock => error.Transient,
        };
    }

    fn mapFencing(_: *anyopaque, _: u64) u64 {
        // Rung 4: one writer, one generation.
        return 1;
    }

    fn mapSizeEpoch(ctx: *anyopaque, ino: u64) u64 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return self.size_epochs.current(ino);
    }

    fn mapResolveFault(ctx: *anyopaque, ino: u64) u64 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return self.resolveFaultEpoch(ino);
    }

    fn mapForeignWriteEpoch(ctx: *anyopaque, ino: u64) u64 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const f = self.foreign_layout orelse return 0;
        const we = f.writeEpoch orelse return 0;
        return we(f.ctx, ino);
    }

    fn isForeignIno(self: *const DataPlane, ino: u64) bool {
        const f = self.foreign_layout orelse return false;
        const is_f = f.isForeign orelse return false;
        return is_f(f.ctx, ino);
    }

    fn mapIsForeign(ctx: *anyopaque, ino: u64) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return self.isForeignIno(ino);
    }

    /// The inline map fold (pure): the current ascending entries and the
    /// inserts — in the CALLER's order (a rewrite epoch's save lists its
    /// shadowed blocks as they were fed) — folded into one ascending map,
    /// an insert replacing a block's old binding (displaced into `out`
    /// when it names another reference).
    fn foldInserts(gpa: Allocator, old_entries: []const layout.MapEntryWire, req_inserts: []const seams.MapInsert, chunk: u64, merged: *std.ArrayList(layout.MapEntryWire), out: *seams.MergeOutcome) error{ OutOfMemory, Corrupt }!void {
        const inserts = try gpa.dupe(seams.MapInsert, req_inserts);
        defer gpa.free(inserts);
        std.mem.sort(seams.MapInsert, inserts, {}, struct {
            fn lessThan(_: void, a: seams.MapInsert, b: seams.MapInsert) bool {
                return a.block < b.block;
            }
        }.lessThan);
        try merged.ensureTotalCapacity(gpa, old_entries.len + inserts.len);
        var i: usize = 0;
        var j: usize = 0;
        while (i < old_entries.len or j < inserts.len) {
            if (j == inserts.len or (i < old_entries.len and old_entries[i].block() < inserts[j].block)) {
                merged.appendAssumeCapacity(old_entries[i]);
                i += 1;
            } else if (i == old_entries.len or inserts[j].block < old_entries[i].block()) {
                merged.appendAssumeCapacity((layout.MapEntry{ .block = inserts[j].block, .mapping = inserts[j].binding }).encode());
                j += 1;
            } else {
                const old = Mapping.decode(old_entries[i].mapping, chunk) catch return error.Corrupt;
                // One displaced per insert, at most `max_displaced` inserts
                // per merge (`MergeRequest.inserts`): the else cannot run.
                if (!old.sameRef(inserts[j].binding, chunk)) {
                    if (out.n_displaced < seams.MergeOutcome.max_displaced) {
                        out.displaced[out.n_displaced] = old;
                        out.n_displaced += 1;
                    } else stats.layout_map_merge_displaced_overflow.fire("an inline-map fold displaced more bindings than MergeOutcome holds; the excess is never freed");
                }
                merged.appendAssumeCapacity((layout.MapEntry{ .block = inserts[j].block, .mapping = inserts[j].binding }).encode());
                i += 1;
                j += 1;
            }
        }
    }

    /// ONE transaction under the layout lock: the current record →
    /// the inserts folded into the inline map (ascending, replacing a
    /// block's old binding) → `publishLayout` with the `+ref`/`−ref` diff
    /// → the conveyor commit. The displaced bindings are the caller's to
    /// free after this returns (RES-1).
    ///
    /// The stale rule first (`MergeRequest.size_epoch`): a unit formed
    /// before a size-setting commit of the ino inserts only the blocks
    /// still below the ino's CURRENT size (the record folded with its
    /// parked claim — a grow since the truncate keeps its blocks) and
    /// raises no size; the inserts at or past EOF come back `clipped` for
    /// the caller to free. The truncate's own settle lands or joins every
    /// RAM custody before its clip, so this reaches only what the settle
    /// cannot see: a spilled unit waiting in the write-back queue.
    fn mapMerge(ctx: *anyopaque, req_in: seams.MergeRequest) seams.MergeError!seams.MergeOutcome {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const io = self.io;
        if (req_in.fencing != 1) return error.FencingTokenExpired;
        const lock = self.lockLayout(io, req_in.ino);
        defer lock.release(io);
        var req = req_in;
        var kept: [seams.MergeOutcome.max_displaced]seams.MapInsert = undefined;
        var clipped: u8 = 0;
        if (req_in.size_epoch) |seen| if (self.size_epochs.setSince(req_in.ino, seen)) {
            const cur = (self.inodeSize(req_in.ino) catch return error.Transient) orelse return error.NotFound;
            var n: usize = 0;
            for (req_in.inserts) |ins| {
                if (@as(u64, ins.block) * self.block_size < cur) {
                    kept[n] = ins;
                    n += 1;
                } else {
                    clipped += 1;
                    if (self.popCustodyQuota(req_in.ino, ins.block)) |res_val| {
                        var res = res_val;
                        res.release();
                    }
                }
            }
            req.inserts = kept[0..n];
            req.min_size = 0;
            if (clipped != 0) stats.layout_map_merge_clipped_blocks.add(clipped);
            if (n == 0) return .{ .clipped = clipped };
        };
        var out = self.mergeLocked(req, null) catch |e| return switch (e) {
            error.SlotBusy, error.Deferred => error.Transient,
            else => |err| err,
        };
        out.clipped = clipped;
        return out;
    }

    const MergeLockedError = seams.MergeError || error{ SlotBusy, Deferred };

    fn classifyMergeCommitError(e: meta_set.Error) MergeLockedError {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.VolumeFailed, error.VolumeClosed => error.WriterGuardFenced,
            error.SlotBusy => error.SlotBusy,
            error.Deferred => error.Deferred,
            else => error.Transient,
        };
    }

    /// Map a `mergeLocked` error onto `record_ship.MergeFace`'s typed wire
    /// outcomes (decision 0003 §CQ): a slot in coherence-hold or handover
    /// (`SlotBusy`) answers `SlotMoved` so the caller refreshes its holder
    /// cache and retries cleanly instead of firing `cluster_wire_service_refusals`,
    /// and `Deferred` answers `Deferred`.
    fn mapServedMergeError(e: MergeLockedError) record_ship.MergeFace.MergeResultError!record_ship.MergeFace.MergeResult {
        return switch (e) {
            error.NotFound => error.Gone,
            error.OutOfMemory => error.OutOfMemory,
            error.BlockConflict => .conflict,
            error.SlotBusy => error.SlotMoved,
            error.Deferred => error.Deferred,
            else => error.Io,
        };
    }

    fn mergeLocked(self: *DataPlane, req: seams.MergeRequest, host_res: ?*quota_qsd.QuotaReservation) MergeLockedError!seams.MergeOutcome {
        const gpa = self.gpa;
        // A FOREIGN-slot file (the record under its holder's token): the
        // merge is computed here and the publish SHIPS to the holder.
        var foreign = false;
        if (self.foreign_layout) |f| switch (f.lookup(f.ctx, gpa, req.ino) catch return error.Transient) {
            .local => {},
            .gone => return error.NotFound,
            .foreign => |x| {
                if (x.layout) |v| gpa.free(v);
                foreign = true;
            },
        };
        if (foreign) if (self.foreign_merge != null) {
            return self.shipMergeBlocks(req);
        };
        // The publish's working set is ONE pooled slab (`merge_scratch`):
        // the record's copy and the fold below (both within the slab by
        // its sizing — never freed, the slab resets when it comes home),
        // then the tx's arena, which takes the slab over at `beginBacked`
        // and returns it at the tx's terminal outcome on the journal lane.
        // Past that handoff this fiber touches the slab's allocator no more.
        const slab = self.publish_scratch.acquire();
        var slab_to_tx = false;
        defer if (!slab_to_tx) slab.release();
        const sa = slab.allocator();
        const rec = (self.layoutRecordWith(sa, req.ino) catch return error.Transient);
        var prev: ?layout.Layout = null;
        var coll_seq: u8 = 0;
        if (rec) |r| {
            prev = layout.XattrLayout.decode(r.value, self.geo) catch return error.Transient;
            coll_seq = r.coll_seq;
            // A binding for a file that is no longer striped belongs to a
            // dead generation (a truncate to zero re-classed it): discard.
            if (prev.?.kind != .striped) return error.NotFound;
            if (prev.?.isKvmap()) {
                if (foreign) return self.refuseForeignKvmap(req.ino, "a tree-mapped head");
                return self.kvmapMerge(req, prev.?, coll_seq, host_res);
            }
        } else {
            // The inode must still exist: a destroyed ino takes no map.
            if ((self.inodeSize(req.ino) catch return error.Transient) == null) return error.NotFound;
        }
        const old_entries: []const layout.MapEntryWire = if (prev) |p| p.entries else &.{};
        var merged: std.ArrayList(layout.MapEntryWire) = .empty;
        var out: seams.MergeOutcome = .{};
        foldInserts(sa, old_entries, req.inserts, self.chunk, &merged, &out) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt => error.Transient,
        };
        if (merged.items.len > self.inlineMapCap()) {
            if (foreign) return self.refuseForeignKvmap(req.ino, "the inline cap's crossing");
            return self.crossing(req, prev.?, coll_seq, merged.items, &out, host_res);
        }
        const size = @max(if (prev) |p| p.size else 0, req.min_size);
        const new = layout.Layout.stripedInline(size, merged.items);
        if (foreign) {
            try self.shipMerge(req, new);
            return out;
        }
        const added_blocks: u64 = merged.items.len -| old_entries.len;
        const trip_opt: ?quota_types.QuotaTriplet = if (self.qsd.load(.acquire)) |q| (if (added_blocks != 0 and q.anyEnforced()) self.inodeTriplet(req.ino) else null) else null;
        const t = self.backend.beginBacked(@src(), sa, slab.backing()) catch return error.OutOfMemory;
        slab_to_tx = true;
        slab.primeArena(&t.arena);
        layout.publishLayout(t, .{ .ino = req.ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = new, .proofs = req.proofs }, self.refsSeam(), self.geo) catch |e| {
            self.backend.abandon(t);
            stats.layout_map_merge_failures.inc();
            log.err("ino {d}: the block-map publish of {d} binding(s) failed ({s}) — the upload keeps its custody and retries", .{ req.ino, req.inserts.len, @errorName(e) });
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Transient,
            };
        };
        if (added_blocks != 0) if (self.qsd.load(.acquire)) |q| if (trip_opt) |trip| {
            q.stageDebit(trip, added_blocks * self.block_size, 0, t) catch {
                self.backend.abandon(t);
                return error.OutOfMemory;
            };
        };
        // The displaced bindings are live owners until the caller's frees
        // (decision 0003 §AH.1).
        const holds = self.releaseHolds();
        holds.hold(out.slice());
        self.backend.commit(t) catch |e| {
            holds.drop(out.slice());
            stats.layout_map_merge_failures.inc();
            stats.layout_map_commit_failures.inc();
            if (e != error.SlotBusy and e != error.Deferred and self.vols.admitsLine(.block_map_commit)) {
                log.err("ino {d}: the block-map commit of {d} binding(s) failed ({s})", .{ req.ino, req.inserts.len, @errorName(e) });
            }
            return classifyMergeCommitError(e);
        };
        self.settleMergedBlocks(req.ino, trip_opt, req.inserts, added_blocks, host_res);
        out.holds = holds;
        stats.layout_map_merges.inc();
        stats.layout_map_merge_blocks.add(req.inserts.len);
        // The shape is NOT published here (fstests generic/013: `write_
        // shared_class_violation` ×60 per round): `size` is the layout's
        // data-reach floor — an upload's `min_size` is its block's reach,
        // past a sub-block EOF — never the inode's size the shared-mode
        // classifier admits on.
        // The filesystem publishes the inode's size at its postlude.
        return out;
    }

    /// The foreign arm of `mapMerge`: the new layout record and the
    /// window's proofs as ONE `record_ship` publish to the holder (which
    /// stages the record and its `±ref` diff in ITS slot tree and recalls
    /// the file's tokens — this writer's included).
    fn shipMerge(self: *DataPlane, req: seams.MergeRequest, new: layout.Layout) seams.MergeError!void {
        const gpa = self.gpa;
        const f = self.foreign_publish orelse {
            stats.layout_map_merge_failures.inc();
            log.err("ino {d}: the block-map publish of {d} binding(s) names a slot another appender leases and no publish ship is bound", .{ req.ino, req.inserts.len });
            return error.Transient;
        };
        if (req.proofs.len > verbs.PUBLISH_PROOFS_MAX) return error.Transient;
        const value = new.encodeAlloc(gpa) catch return error.OutOfMemory;
        defer gpa.free(value);
        var proofs: [verbs.PUBLISH_PROOFS_MAX]verbs.DmaProofWire = undefined;
        for (req.proofs, 0..) |p, i| proofs[i] = .{ .vol_tag = p.vol_tag, .offset = p.offset, .len = p.len, .completed_ns = p.completed_ns };
        _ = f.ship(f.ctx, route_table.globalOfEffective(req.ino), value, proofs[0..req.proofs.len], false, 0) catch |e| {
            // The holder deleted the file (decision 0003 §DH): nothing to
            // land — the upload discards its custody and returns its mint.
            if (e == error.StaleHandle) return error.NotFound;
            stats.layout_map_merge_failures.inc();
            log.warn("ino {d}: the shipped block-map publish of {d} binding(s) did not land ({s}) — the upload keeps its custody and retries", .{ req.ino, req.inserts.len, @errorName(e) });
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Transient,
            };
        };
        for (req.inserts) |ins| self.releaseForeignPublishedBlock(ins.binding.vol_tag, ins.binding.offset);
        stats.layout_map_merges.inc();
        stats.layout_map_merges_shipped.inc();
        stats.layout_map_merge_blocks.add(req.inserts.len);
    }

    fn releaseForeignPublishedBlock(self: *DataPlane, vol_tag: u64, offset: u64) void {
        const v = self.vols.byTag(vol_tag) orelse return;
        _ = v.alloc.departRefs(v.alloc.idxOf(offset), 1, false);
    }

    /// Conditional block-delta merge ship (`merge_blocks`, verb `0x0308`):
    /// ships ONLY `req.inserts` with expected bindings and `write_epoch` so
    /// the holder merges them atomically into inline-map OR `kvmap` (> 5.2 GiB)
    /// layouts without clobbering concurrent writers, and answers `.conflict`
    /// on a same-block sub-block race.
    fn shipMergeBlocks(self: *DataPlane, req: seams.MergeRequest) seams.MergeError!seams.MergeOutcome {
        const fm = self.foreign_merge orelse return error.Transient;
        if (req.inserts.len == 0 or req.inserts.len > verbs.MERGE_BLOCKS_MAX or req.proofs.len > verbs.MERGE_BLOCKS_MAX) return error.Transient;
        var entries: [seams.MergeOutcome.max_displaced]verbs.MergeBlockEntryWire = undefined;
        var expected_we: u64 = 0;
        for (req.inserts, 0..) |ins, i| {
            var flags: u32 = 0;
            if (ins.full_block) flags |= verbs.MERGE_BLOCK_FULL;
            var exp_bytes: [verbs.MAPPING_WIRE_LEN]u8 = @splat(0);
            if (ins.expected) |exp| {
                flags |= verbs.MERGE_BLOCK_EXPECTED;
                exp_bytes = std.mem.toBytes(exp.encode());
            }
            if (ins.expected_write_epoch != 0 and expected_we == 0) expected_we = ins.expected_write_epoch;
            entries[i] = .{
                .block = ins.block,
                .flags = flags,
                .expected_mapping = exp_bytes,
                .new_mapping = std.mem.toBytes(ins.binding.encode()),
            };
        }
        var proofs: [seams.MergeOutcome.max_displaced]verbs.DmaProofWire = undefined;
        for (req.proofs, 0..) |p, i| {
            proofs[i] = .{ .vol_tag = p.vol_tag, .offset = p.offset, .len = p.len, .completed_ns = p.completed_ns };
        }
        const wire_req: verbs.MergeBlocksReq = .{
            .head = .{
                .volume = 0, // filled by `record_ship.shipMergeBlocks`
                .n_entries = @intCast(req.inserts.len),
                .n_proofs = @intCast(req.proofs.len),
                .reserved = 0,
                .ino = route_table.globalOfEffective(req.ino),
                .min_size = req.min_size,
                .claim_epoch = if (req.size_epoch) |ep| ep + 1 else 0,
                .expected_write_epoch = expected_we,
            },
            .entries = entries[0..req.inserts.len],
            .proofs = proofs[0..req.proofs.len],
        };
        const out = fm.ship(fm.ctx, route_table.globalOfEffective(req.ino), wire_req) catch |e| {
            if (e == error.StaleHandle) return error.NotFound;
            if (e == error.QuotaExceeded) return error.QuotaExceeded;
            stats.layout_map_merge_failures.inc();
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Transient,
            };
        };
        switch (out) {
            .conflict => {
                self.noteBlockConflict(req.ino);
                return error.BlockConflict;
            },
            .served => |s| {
                for (req.inserts) |ins| {
                    if (s.clipped == 0 or @as(u64, ins.block) * self.block_size < s.new_size) {
                        self.releaseForeignPublishedBlock(ins.binding.vol_tag, ins.binding.offset);
                    }
                }
                stats.layout_map_merges.inc();
                stats.layout_map_merges_shipped.inc();
                stats.layout_map_merge_blocks.add(req.inserts.len);
                return .{ .clipped = s.clipped, .freed_by_holder = true };
            },
        }
    }

    /// `MapSeam.punch` (charter §6.6, decision 0003 §BH.4): under the
    /// layout lock, ONE tx — the inline map republished without up to
    /// `max_displaced` of its entries in `[first, last]` (their `−ref` in
    /// the diff), or a tree-mapped head's sweep page over the range (the
    /// straddling runs split at both ends, `kvmap.planSweepPage`). The
    /// removed bindings come back held; the caller frees them after the
    /// lock dropped (RES-1). A foreign-slot file's record is the holder's:
    /// the republished inline map ships as a publish.
    fn mapPunch(ctx: *anyopaque, ino: u64, first: u32, last: u32) seams.MergeError!seams.MergeOutcome {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const io = self.io;
        const gpa = self.gpa;
        const lock = self.lockLayout(io, ino);
        defer lock.release(io);
        var foreign = false;
        if (self.foreign_layout) |f| switch (f.lookup(f.ctx, gpa, ino) catch return error.Transient) {
            .local => {},
            .gone => return error.NotFound,
            .foreign => |x| {
                if (x.layout) |v| gpa.free(v);
                foreign = true;
            },
        };
        const rec = (self.layoutRecord(ino) catch return error.Transient) orelse return .{};
        defer gpa.free(rec.value);
        const prev = layout.XattrLayout.decode(rec.value, self.geo) catch return error.Transient;
        if (prev.kind != .striped) return .{};
        var out: seams.MergeOutcome = .{};
        if (prev.isKvmap()) {
            if (foreign) return self.refuseForeignKvmap(ino, "a tree-mapped head's punch");
            // Past a live sweep cursor every index is a hole already.
            const upto: u32 = if (prev.kvmapHead().?.sweep) |k| (if (k == 0) return .{} else @min(last, k - 1)) else last;
            if (first > upto) return .{};
            const t = self.backend.begin(@src()) catch return error.OutOfMemory;
            kvmap.stagePunch(self.mapStore(), gpa, t, ino, first, upto, self.chunk, &out) catch |e| {
                self.backend.abandon(t);
                return mapKvErr(e);
            };
            if (out.n_displaced == 0) {
                self.backend.abandon(t);
                return .{};
            }
            var punch_credit_trip: ?quota_types.QuotaTriplet = null;
            var punch_credit_bytes: u64 = 0;
            if (self.inodeRecord(ino) catch null) |v| {
                const new_alloc = v.alloc_bytes -| (@as(u64, out.n_displaced) * self.block_size);
                if (new_alloc != v.alloc_bytes) {
                    t.stageDelta(key.TREE_INODES, &key.inodeKey(ino), .{ .mask = record.DELTA_ALLOC_BYTES, .fields = .{ .alloc_bytes = new_alloc } }) catch {
                        self.backend.abandon(t);
                        return error.OutOfMemory;
                    };
                    if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                        const trip: quota_types.QuotaTriplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                        const freed = v.alloc_bytes - new_alloc;
                        q.stageCredit(trip, freed, 0, t) catch {
                            self.backend.abandon(t);
                            return error.OutOfMemory;
                        };
                        punch_credit_trip = trip;
                        punch_credit_bytes = freed;
                    };
                }
            }
            const holds = self.releaseHolds();
            holds.hold(out.slice());
            self.backend.commit(t) catch |e| {
                holds.drop(out.slice());
                return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.VolumeFailed, error.VolumeClosed => error.WriterGuardFenced,
                    else => error.Transient,
                };
            };
            if (punch_credit_bytes != 0) if (punch_credit_trip) |trip| if (self.qsd.load(.acquire)) |q| {
                q.credit(trip, punch_credit_bytes, 0, null) catch {};
            };
            out.holds = holds;
            stats.layout_map_punches.inc();
            self.windows.invalidate(ino);
            return out;
        }
        var kept: std.ArrayList(layout.MapEntryWire) = .empty;
        defer kept.deinit(gpa);
        kept.ensureTotalCapacity(gpa, prev.entries.len) catch return error.OutOfMemory;
        for (prev.entries) |e| {
            const b = e.block();
            if (b >= first and b <= last and out.n_displaced < seams.MergeOutcome.max_displaced) {
                out.displaced[out.n_displaced] = Mapping.decode(e.mapping, self.chunk) catch return error.Transient;
                out.n_displaced += 1;
                continue;
            }
            kept.appendAssumeCapacity(e);
        }
        if (out.n_displaced == 0) return .{};
        const new = layout.Layout.stripedInline(prev.size, kept.items);
        if (foreign) {
            try self.shipMerge(.{ .ino = ino, .inserts = &.{}, .min_size = 0, .proofs = &.{}, .fencing = 1 }, new);
            // The holder's commit landed: the displaced are the caller's to free.
            return out;
        }
        const t = self.backend.begin(@src()) catch return error.OutOfMemory;
        layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = rec.coll_seq, .prev = prev, .layout = new, .proofs = &.{} }, self.refsSeam(), self.geo) catch |e| {
            self.backend.abandon(t);
            stats.layout_map_merge_failures.inc();
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Transient,
            };
        };
        const inline_punch_freed: u64 = layout.quotaBytes(prev, self.block_size) -| layout.quotaBytes(new, self.block_size);
        var inline_punch_trip: ?quota_types.QuotaTriplet = null;
        if (inline_punch_freed != 0) if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
            if (self.inodeTriplet(ino)) |trip| {
                q.stageCredit(trip, inline_punch_freed, 0, t) catch {
                    self.backend.abandon(t);
                    return error.OutOfMemory;
                };
                inline_punch_trip = trip;
            }
        };
        const holds = self.releaseHolds();
        holds.hold(out.slice());
        self.backend.commit(t) catch |e| {
            holds.drop(out.slice());
            stats.layout_map_merge_failures.inc();
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.VolumeFailed, error.VolumeClosed => error.WriterGuardFenced,
                else => error.Transient,
            };
        };
        if (inline_punch_freed != 0) if (inline_punch_trip) |trip| if (self.qsd.load(.acquire)) |q| {
            q.credit(trip, inline_punch_freed, 0, null) catch {};
        };
        out.holds = holds;
        stats.layout_map_punches.inc();
        return out;
    }

    /// `MapSeam.shift` (decision 0003 §BH.5): the inline map re-indexed in
    /// ONE tx under the layout lock — the record and every moved reference
    /// (`Publish.shift`: a reference the old map named needs no proof). A
    /// tree-mapped head, a shift whose frames exceed the one entry
    /// (`shiftFits`) and a foreign-slot file refuse `Unsupported` with the
    /// map standing. A collapse's removed bindings come back held.
    fn mapShift(ctx: *anyopaque, ino: u64, s: seams.MapSeam.Shift) seams.MapSeam.ShiftError!seams.MergeOutcome {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const io = self.io;
        const gpa = self.gpa;
        const lock = self.lockLayout(io, ino);
        defer lock.release(io);
        if (self.foreign_layout) |f| switch (f.lookup(f.ctx, gpa, ino) catch return error.Transient) {
            .local => {},
            .gone => return error.NotFound,
            .foreign => |x| {
                if (x.layout) |v| gpa.free(v);
                stats.layout_shift_refusals.inc();
                return error.Unsupported;
            },
        };
        const rec = (self.layoutRecord(ino) catch return error.Transient) orelse return .{};
        defer gpa.free(rec.value);
        const prev = layout.XattrLayout.decode(rec.value, self.geo) catch return error.Transient;
        if (prev.kind != .striped) return .{};
        if (prev.isKvmap()) {
            stats.layout_shift_refusals.inc();
            return error.Unsupported;
        }
        var out: seams.MergeOutcome = .{};
        var moved: std.ArrayList(layout.MapEntry) = .empty;
        defer moved.deinit(gpa);
        moved.ensureTotalCapacity(gpa, prev.entries.len) catch return error.OutOfMemory;
        var n_moved: u64 = 0;
        for (prev.entries) |e| {
            const b = e.block();
            const m = Mapping.decode(e.mapping, self.chunk) catch return error.Transient;
            switch (s.dir) {
                .collapse => {
                    if (b >= s.at and b < s.at + s.blocks) {
                        if (out.n_displaced == seams.MergeOutcome.max_displaced) {
                            stats.layout_shift_refusals.inc();
                            return error.Unsupported;
                        }
                        out.displaced[out.n_displaced] = m;
                        out.n_displaced += 1;
                        continue;
                    }
                    if (b >= s.at + s.blocks) {
                        moved.appendAssumeCapacity(.{ .block = b - s.blocks, .mapping = m });
                        n_moved += 1;
                    } else moved.appendAssumeCapacity(.{ .block = b, .mapping = m });
                },
                .insert => {
                    if (b >= s.at) {
                        moved.appendAssumeCapacity(.{ .block = b + s.blocks, .mapping = m });
                        n_moved += 1;
                    } else moved.appendAssumeCapacity(.{ .block = b, .mapping = m });
                },
            }
        }
        if (!shiftFits(prev.entries.len, n_moved, out.n_displaced)) {
            stats.layout_shift_refusals.inc();
            return error.Unsupported;
        }
        const entries = layout.sortedEntries(gpa, moved.items) catch return error.OutOfMemory;
        defer gpa.free(entries);
        const delta = @as(u64, s.blocks) * self.block_size;
        const size = switch (s.dir) {
            .collapse => prev.size -| delta,
            .insert => prev.size + delta,
        };
        const new_shifted = layout.Layout.stripedInline(size, entries);
        const shift_freed: u64 = layout.quotaBytes(prev, self.block_size) -| layout.quotaBytes(new_shifted, self.block_size);
        var shift_trip: ?quota_types.QuotaTriplet = null;
        const t = self.backend.begin(@src()) catch return error.OutOfMemory;
        layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = rec.coll_seq, .prev = prev, .layout = new_shifted, .proofs = &.{}, .shift = true }, self.refsSeam(), self.geo) catch |e| {
            self.backend.abandon(t);
            stats.layout_map_merge_failures.inc();
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Transient,
            };
        };
        if (shift_freed != 0) if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
            if (self.inodeTriplet(ino)) |trip| {
                q.stageCredit(trip, shift_freed, 0, t) catch {
                    self.backend.abandon(t);
                    return error.OutOfMemory;
                };
                shift_trip = trip;
            }
        };
        const holds = self.releaseHolds();
        holds.hold(out.slice());
        self.backend.commit(t) catch |e| {
            holds.drop(out.slice());
            stats.layout_map_merge_failures.inc();
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.VolumeFailed, error.VolumeClosed => error.WriterGuardFenced,
                else => error.Transient,
            };
        };
        if (shift_freed != 0) if (shift_trip) |trip| if (self.qsd.load(.acquire)) |q| {
            q.credit(trip, shift_freed, 0, null) catch {};
        };
        out.holds = holds;
        stats.layout_shifts.inc();
        self.view.forget(ino);
        return out;
    }

    /// Whether a shift of an `entries`-entry inline map moving `moved` of
    /// them and removing `removed` fits ONE journal entry: the record at
    /// its new length, a `−ref` Delete and a `+ref` Put per moved
    /// reference, a Delete per removed one, under the whole-entry cap with
    /// the conveyor's headroom (`MergeOutcome.max_displaced`'s arithmetic).
    pub fn shiftFits(entries: usize, moved: u64, removed: u64) bool {
        const record_frame = journal.recordFrameLen(key.XATTR_KEY_LEN, 1 + layout.LAYOUT_XATTR_NAME.len + layout.LAYOUT_HEADER_LEN + 4 + (entries - removed) * layout.MAP_ENTRY_WIRE_LEN);
        const ref_put = journal.recordFrameLen(key.BLOCK_REF_KEY_LEN, record.BLOCK_REF_VALUE_LEN);
        const ref_del = journal.recordFrameLen(key.BLOCK_REF_KEY_LEN, 0);
        const total = journal.ENTRY_HDR_LEN + record_frame + moved * (ref_put + ref_del) + removed * ref_del;
        return total <= journal.MAX_ENTRY_LEN - 4 * ref_put;
    }

    /// The filesystem's promotion of a FOREIGN-slot file (the inline /
    /// staged / packed image on its own block, the striped layout naming
    /// it): the same ship as a merge — the holder stages the record and
    /// its `+ref`. Returns `false` if a concurrent promotion/write conflicted
    /// at the holder (`promote == true`); the caller abandons its mint and
    /// routes the write to the holder.
    pub fn foreignWriteEpoch(self: *DataPlane, ino: u64) u64 {
        const f = self.foreign_layout orelse return 0;
        const we = f.writeEpoch orelse return 0;
        return we(f.ctx, ino);
    }

    pub fn publishForeign(self: *DataPlane, _: Io, ino: u64, l: layout.Layout, proofs: []const layout.DmaProof, promote: bool, expected_write_epoch: u64) errors.Error!bool {
        const f = self.foreign_publish orelse return error.HolderUnreachable;
        if (proofs.len > verbs.PUBLISH_PROOFS_MAX) return error.InvalidArgument;
        const value = try l.encodeAlloc(self.gpa);
        defer self.gpa.free(value);
        var wire: [verbs.PUBLISH_PROOFS_MAX]verbs.DmaProofWire = undefined;
        for (proofs, 0..) |p, i| wire[i] = .{ .vol_tag = p.vol_tag, .offset = p.offset, .len = p.len, .completed_ns = p.completed_ns };
        const ok = try f.ship(f.ctx, route_table.globalOfEffective(ino), value, wire[0..proofs.len], promote, expected_write_epoch);
        if (ok) {
            for (proofs) |p| self.releaseForeignPublishedBlock(p.vol_tag, p.offset);
            stats.layout_map_merges_shipped.inc();
        }
        return ok;
    }

    /// A tree-mapped shape on a FOREIGN file: refused, counted and named
    /// — its records are the holder's slot tree's (the upload retries;
    /// the file is written from its holder).
    fn refuseForeignKvmap(self: *DataPlane, ino: u64, what: []const u8) seams.MergeError!seams.MergeOutcome {
        _ = self;
        stats.foreign_publish_kvmap_refusals.inc();
        stats.layout_map_merge_failures.inc();
        log.err("ino {d}: {s} on a file whose slot another appender leases is refused — a block-map tree is written from the file's holder", .{ ino, what });
        return error.Transient;
    }

    // ---- the block-map tree: the crossing, the window merge, the sweep ----

    /// THE CROSSING (charter §5.6; block_map_tree.md §2) under the held
    /// layout lock: (1) the ratchet — `BLOCK_MAP_TREE` stamped and barriered
    /// before any record; (2) the A1 residue diff of the tree against the
    /// desired map (`merged`, the window folded in); (3) the ops in chunks
    /// of `kvmap_chunk` per tx; (4) the FLIP as the LAST tx: the head Put
    /// through the typed arm (the moved entries keep their references —
    /// the named-ref diff would release every block of the file) plus the
    /// window's own `±ref`. Every mid-train crash leaves records staged and
    /// the head not flipped: invisible after remount, reconciled by the
    /// next crossing's diff. The crossing counts, logs ONE INFO line.
    fn crossing(self: *DataPlane, req: seams.MergeRequest, prev: layout.Layout, coll_seq: u8, merged: []const layout.MapEntryWire, out: *seams.MergeOutcome, host_res: ?*quota_qsd.QuotaReservation) MergeLockedError!seams.MergeOutcome {
        const gpa = self.gpa;
        const ino = req.ino;
        self.backend.stampBlockMapTree() catch |e| {
            log.err("ino {d}: the BLOCK_MAP_TREE stamp failed ({s}) — the crossing is refused; the write keeps its custody and retries", .{ ino, @errorName(e) });
            return error.Transient;
        };
        var plan = kvmap.planCrossing(self.mapStore(), gpa, ino, merged, self.chunk) catch |e| return mapKvErr(e);
        defer plan.deinit(gpa);
        if (plan.preexisting != 0) kvmap.stats.map_migrate_resumed.inc();
        const size = @max(prev.size, req.min_size);
        const head = layout.Layout.stripedKvmap(size, null, kvmap.FIRST_MAP_GEN);
        // The kill seam separates the flip from the records so the pre-flip
        // state is reachable on a small map too.
        const flip_alone = self.crossing_kill_after != 0;
        // The window's displaced bindings (released at the flip) are live
        // owners until the caller's frees (decision 0003 §AH.1).
        const holds = self.releaseHolds();
        holds.hold(out.slice());
        errdefer holds.drop(out.slice());
        var pos: usize = 0;
        var chunks: u32 = 0;
        var flipped = false;
        while (!flipped) {
            const n = @min(self.kvmap_chunk, plan.ops.len - pos);
            const last_records = pos + n == plan.ops.len;
            const flip_here = last_records and (!flip_alone or n == 0);
            const t = self.backend.begin(@src()) catch return error.OutOfMemory;
            for (plan.ops[pos .. pos + n]) |op| kvmap.stageOp(t, ino, op) catch |e| {
                self.backend.abandon(t);
                return mapKvErr(e);
            };
            if (flip_here) {
                layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = head, .proofs = req.proofs, .arm = .{ .flip_to_kvmap = .{ .moved = prev.entries.len } } }, self.refsSeam(), self.geo) catch |e| {
                    self.backend.abandon(t);
                    stats.layout_map_merge_failures.inc();
                    log.err("ino {d}: the block-map-tree flip failed to stage ({s})", .{ ino, @errorName(e) });
                    return switch (e) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.Transient,
                    };
                };
                self.stageWindowRefs(t, ino, prev, req.inserts) catch {
                    self.backend.abandon(t);
                    return error.OutOfMemory;
                };
                const new_alloc = @as(u64, merged.len) * self.block_size;
                const old_alloc = @as(u64, prev.entries.len) * self.block_size;
                const cross_added_blocks: u64 = merged.len -| prev.entries.len;
                var cross_trip: ?quota_types.QuotaTriplet = null;
                if (new_alloc != old_alloc) {
                    t.stageDelta(key.TREE_INODES, &key.inodeKey(ino), .{ .mask = record.DELTA_ALLOC_BYTES, .fields = .{ .alloc_bytes = new_alloc } }) catch {
                        self.backend.abandon(t);
                        return error.OutOfMemory;
                    };
                    if (cross_added_blocks != 0) if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                        if (self.inodeTriplet(ino)) |trip| {
                            q.stageDebit(trip, cross_added_blocks * self.block_size, 0, t) catch {
                                self.backend.abandon(t);
                                return error.OutOfMemory;
                            };
                            cross_trip = trip;
                        }
                    };
                }
                self.backend.commit(t) catch |e| {
                    stats.layout_map_merge_failures.inc();
                    if (e != error.SlotBusy and e != error.Deferred) {
                        log.err("ino {d}: a block-map-tree crossing tx failed to commit ({s}) — the records so far are invisible residue the next crossing reconciles", .{ ino, @errorName(e) });
                    }
                    return classifyMergeCommitError(e);
                };
                self.settleMergedBlocks(ino, cross_trip, req.inserts, cross_added_blocks, host_res);
                pos += n;
                kvmap.stats.map_migrate_records.add(n);
                flipped = true;
                continue;
            }
            self.backend.commit(t) catch |e| {
                stats.layout_map_merge_failures.inc();
                if (e != error.SlotBusy and e != error.Deferred) {
                    log.err("ino {d}: a block-map-tree crossing tx failed to commit ({s}) — the records so far are invisible residue the next crossing reconciles", .{ ino, @errorName(e) });
                }
                return classifyMergeCommitError(e);
            };
            pos += n;
            kvmap.stats.map_migrate_records.add(n);
            if (flip_here) {
                flipped = true;
            } else {
                chunks += 1;
                if (flip_alone and (chunks == self.crossing_kill_after or last_records)) {
                    log.err("TEST SEAM SQUEEZEFS_TEST_KVMAP_CROSSING_KILL_AFTER: ino {d}: {d} record chunk(s) committed, head NOT flipped — SIGKILL", .{ ino, chunks });
                    _ = linux.kill(linux.getpid(), .KILL);
                }
            }
        }
        kvmap.stats.kvmap_crossings.inc();
        stats.layout_map_merges.inc();
        stats.layout_map_merge_blocks.add(req.inserts.len);
        self.windows.invalidate(ino);
        log.info("ino {d}: block-map-tree crossing — {d} inline entries → {d} records ({d} ops over {d} tx), {d} preexisting record(s) reconciled; head flipped at size {d}, gen {d}", .{ ino, merged.len, plan.records, plan.ops.len, chunks + 1, plan.preexisting, size, kvmap.FIRST_MAP_GEN });
        out.holds = holds;
        return out.*;
    }

    /// The publishing window's own reference moves at the flip: `+ref` for
    /// an insert the inline map did not name at that block, `−ref` for the
    /// binding it displaced there.
    fn stageWindowRefs(self: *DataPlane, t: *tx_mod.KvTx, ino: u64, prev: layout.Layout, inserts: []const seams.MapInsert) Allocator.Error!void {
        for (inserts) |ins| {
            const old = prev.lookup(self.chunk, ins.block);
            if (old) |o| {
                if (o.sameRef(ins.binding, self.chunk)) continue;
                try block_refs.stageOps(t, &.{block_refs.released(.{ .vol_tag = o.vol_tag, .block_idx = o.blockIdx(self.chunk), .owner_ino = ino, .block_index = ins.block })});
            }
            try block_refs.stageOps(t, &.{block_refs.taken(.{ .vol_tag = ins.binding.vol_tag, .block_idx = ins.binding.blockIdx(self.chunk), .owner_ino = ino, .block_index = ins.block })});
        }
    }

    /// A merge on a tree-mapped head ships ONLY its window (block_map_tree.md
    /// §3.1): every insert's DMA proof checked, the inserts sorted, the
    /// extend barrier when the size floor passes a live sweep cursor, then
    /// ONE tx = `kvmap.stageWindow` (the records + the window's `±ref`) and
    /// the head Put only when size or cursor moved. Tree reads are O(window).
    fn kvmapMerge(self: *DataPlane, req: seams.MergeRequest, prev: layout.Layout, coll_seq: u8, host_res: ?*quota_qsd.QuotaReservation) MergeLockedError!seams.MergeOutcome {
        const gpa = self.gpa;
        const ino = req.ino;
        for (req.inserts) |ins| {
            // An UNWRITTEN binding names no bytes (`layout.publishLayout`'s
            // exemption).
            var covered = ins.binding.unwritten;
            for (req.proofs) |p| {
                if (p.covers(ins.binding, self.chunk)) covered = true;
            }
            if (!covered) {
                stats.layout_map_merge_failures.inc();
                log.err("ino {d} block {d}: a block-map publish without a completed DMA behind its binding — refused", .{ ino, ins.block });
                return error.Transient;
            }
        }
        const inserts = try gpa.dupe(seams.MapInsert, req.inserts);
        defer gpa.free(inserts);
        const n_unique = sortInsertsLastWins(inserts);
        const window = inserts[0..n_unique];
        const head = prev.kvmapHead().?;
        const size = @max(prev.size, req.min_size);
        const floor_blocks = self.blocksOf(size);
        var cursor: ?u32 = head.sweep;
        // The barrier's freed bindings are held from before each sweep
        // page's commit (decision 0003 §AH.1) until the deferred frees.
        var barrier_frees: std.ArrayList(Mapping) = .empty;
        defer barrier_frees.deinit(gpa);
        errdefer self.releaseHolds().drop(barrier_frees.items);
        if (cursor) |k| if (floor_blocks > k) {
            cursor = try self.barrierSweep(ino, k, floor_blocks, &barrier_frees);
        };
        if (cursor) |k| for (window) |ins| if (ins.block >= k) {
            stats.layout_map_merge_failures.inc();
            log.err("ino {d} block {d}: a binding at or above the live sweep cursor {d} — a cursor-invariant break upstream; refused", .{ ino, ins.block, k });
            return error.Transient;
        };
        const t = self.backend.begin(@src()) catch return error.OutOfMemory;
        var out: seams.MergeOutcome = .{};
        kvmap.stageWindow(self.mapStore(), gpa, t, ino, window, self.chunk, &out) catch |e| {
            self.backend.abandon(t);
            stats.layout_map_merge_failures.inc();
            log.err("ino {d}: the window put of {d} binding(s) failed ({s}) — the upload keeps its custody and retries", .{ ino, window.len, @errorName(e) });
            return mapKvErr(e);
        };
        var kv_trip: ?quota_types.QuotaTriplet = null;
        if (out.added_blocks != 0) {
            if (self.inodeRecord(ino) catch null) |v| {
                const added_bytes = @as(u64, out.added_blocks) * self.block_size;
                const new_alloc = v.alloc_bytes + added_bytes;
                t.stageDelta(key.TREE_INODES, &key.inodeKey(ino), .{ .mask = record.DELTA_ALLOC_BYTES, .fields = .{ .alloc_bytes = new_alloc } }) catch {
                    self.backend.abandon(t);
                    return error.OutOfMemory;
                };
                if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                    const trip: quota_types.QuotaTriplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                    q.stageDebit(trip, added_bytes, 0, t) catch {
                        self.backend.abandon(t);
                        return error.OutOfMemory;
                    };
                    kv_trip = trip;
                };
            }
        }
        if (size != prev.size or !std.meta.eql(cursor, head.sweep)) {
            layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = layout.Layout.stripedKvmap(size, cursor, head.gen orelse kvmap.FIRST_MAP_GEN), .proofs = &.{} }, self.refsSeam(), self.geo) catch |e| {
                self.backend.abandon(t);
                stats.layout_map_merge_failures.inc();
                return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Transient,
                };
            };
        }
        // The window's displaced bindings are live owners until the
        // caller's frees (decision 0003 §AH.1).
        const holds = self.releaseHolds();
        holds.hold(out.slice());
        self.backend.commit(t) catch |e| {
            holds.drop(out.slice());
            stats.layout_map_merge_failures.inc();
            stats.layout_map_commit_failures.inc();
            if (e != error.SlotBusy and e != error.Deferred and self.vols.admitsLine(.block_map_commit)) {
                log.err("ino {d}: the block-map commit of {d} binding(s) failed ({s})", .{ ino, window.len, @errorName(e) });
            }
            return classifyMergeCommitError(e);
        };
        self.settleMergedBlocks(ino, kv_trip, window, out.added_blocks, host_res);
        out.holds = holds;
        stats.layout_map_merges.inc();
        stats.layout_map_merge_blocks.add(window.len);
        kvmap.stats.kvmap_window_saves.inc();
        self.windows.invalidate(ino);
        // The barrier's frees: the caller holds its (3.5) stripe across this
        // merge, so they run on the meta pool after it returns (RES-1).
        if (barrier_frees.items.len != 0) {
            const owned = barrier_frees.toOwnedSlice(gpa) catch {
                self.releaseHolds().drop(barrier_frees.items);
                return out;
            };
            self.deferFrees(owned);
        }
        return out;
    }

    /// Sort inserts by block; among duplicates of one block the LATER one
    /// in the caller's order wins (the epoch feeds its shadows oldest
    /// first). Returns the unique length.
    fn sortInsertsLastWins(inserts: []seams.MapInsert) usize {
        // Insertion sort: stable, and the windows are ≤ 64 entries.
        var i: usize = 1;
        while (i < inserts.len) : (i += 1) {
            const v = inserts[i];
            var j = i;
            while (j > 0 and inserts[j - 1].block > v.block) : (j -= 1) inserts[j] = inserts[j - 1];
            inserts[j] = v;
        }
        var n: usize = 0;
        for (inserts, 0..) |ins, k| {
            if (k + 1 < inserts.len and inserts[k + 1].block == ins.block) continue;
            inserts[n] = ins;
            n += 1;
        }
        return n;
    }

    /// THE EXTEND BARRIER (block_map_tree.md §4.3): a size floor past the
    /// live cursor `k` would make the residue in `[k, floor)` servable the
    /// instant it commits, so it is swept first — chunked txs, each with the
    /// cursor advance (a crash re-runs record-true). Returns the cursor the
    /// merge's head carries: `floor` (or null when the whole residue went).
    fn barrierSweep(self: *DataPlane, ino: u64, k: u32, floor: u64, frees: *std.ArrayList(Mapping)) MergeLockedError!?u32 {
        const gpa = self.gpa;
        const end: u32 = @intCast(@min(floor, std.math.maxInt(u32)));
        var start = k;
        while (true) {
            var page = kvmap.planSweepPage(self.mapStore(), gpa, ino, start, end, self.kvmap_chunk, self.chunk) catch |e| return mapKvErr(e);
            defer page.deinit(gpa);
            const next: ?u32 = page.next_cursor;
            if (page.isEmpty() and next == null) break;
            const t = self.backend.begin(@src()) catch return error.OutOfMemory;
            kvmap.stageSweepPage(t, ino, &page, self.chunk) catch |e| {
                self.backend.abandon(t);
                return mapKvErr(e);
            };
            const rec = (self.layoutRecord(ino) catch return error.Transient) orelse {
                self.backend.abandon(t);
                return error.NotFound;
            };
            defer gpa.free(rec.value);
            const prev = layout.XattrLayout.decode(rec.value, self.geo) catch {
                self.backend.abandon(t);
                return error.Transient;
            };
            const cursor_after: u32 = next orelse end;
            layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = rec.coll_seq, .prev = prev, .layout = layout.Layout.stripedKvmap(prev.size, cursor_after, prev.kvmapHead().?.gen orelse kvmap.FIRST_MAP_GEN), .proofs = &.{} }, self.refsSeam(), self.geo) catch {
                self.backend.abandon(t);
                return error.Transient;
            };
            var barrier_trip: ?quota_types.QuotaTriplet = null;
            var barrier_freed_bytes: u64 = 0;
            if (page.freed.items.len != 0) {
                if (self.inodeRecord(ino) catch null) |v| {
                    const new_alloc = v.alloc_bytes -| (@as(u64, page.freed.items.len) * self.block_size);
                    if (new_alloc != v.alloc_bytes) {
                        t.stageDelta(key.TREE_INODES, &key.inodeKey(ino), .{ .mask = record.DELTA_ALLOC_BYTES, .fields = .{ .alloc_bytes = new_alloc } }) catch {
                            self.backend.abandon(t);
                            return error.OutOfMemory;
                        };
                        if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                            const trip: quota_types.QuotaTriplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                            const freed = v.alloc_bytes - new_alloc;
                            q.stageCredit(trip, freed, 0, t) catch {
                                self.backend.abandon(t);
                                return error.OutOfMemory;
                            };
                            barrier_trip = trip;
                            barrier_freed_bytes = freed;
                        };
                    }
                }
            }
            // The page's freed bindings join the caller's list (held) before
            // the commit releases them (decision 0003 §AH.1).
            const before = frees.items.len;
            frees.ensureUnusedCapacity(gpa, page.freed.items.len) catch {
                self.backend.abandon(t);
                return error.OutOfMemory;
            };
            for (page.freed.items) |f| frees.appendAssumeCapacity(f.binding);
            self.releaseHolds().hold(frees.items[before..]);
            self.backend.commit(t) catch |e| {
                self.releaseHolds().drop(frees.items[before..]);
                frees.shrinkRetainingCapacity(before);
                return classifyMergeCommitError(e);
            };
            if (barrier_freed_bytes != 0) if (barrier_trip) |trip| if (self.qsd.load(.acquire)) |q| {
                q.credit(trip, barrier_freed_bytes, 0, null) catch {};
            };
            kvmap.stats.map_sweep_chunks.inc();
            self.windows.invalidate(ino);
            if (next == null) break;
            start = next.?;
        }
        return end;
    }

    /// Held releases (decision 0003 §AH.1) freed on the meta pool, their
    /// holds dropped after.
    fn deferFrees(self: *DataPlane, bindings: []Mapping) void {
        self.tasks.spawn(self.io, deferredFreeTask, .{ self, bindings }) catch {
            // Never leaked: the frees run here (the one RES-1 exception the
            // executor's refusal forces).
            self.freeReleased(self.io, bindings);
            self.gpa.free(bindings);
        };
    }

    fn deferredFreeTask(self: *DataPlane, bindings: []Mapping) Io.Cancelable!void {
        self.freeReleased(self.io, bindings);
        self.gpa.free(bindings);
    }

    // ---- the sweep (block_map_tree.md §4): the data face + the job ----

    /// The SIZE-FLIP-FIRST shrink of a tree-mapped file, staged into the
    /// caller's tx: ONE head Put `{size, sweep = min(existing, K)}`, K =
    /// ceil(size / block) — nothing else (a 1 PiB truncate is one record);
    /// the records at or above the cursor are residue the sweep drains
    /// (`drainKvmapSweep` after the commit). The caller HOLDS the ino's
    /// layout lock (3.7) from before it read `prev` until its commit landed
    /// (`lockLayout`; module doc) — the head's one authority; a Put staged
    /// outside it is counted. Returns the cursor planted.
    pub fn stageKvmapShrink(self: *DataPlane, t: *tx_mod.KvTx, ino: u64, prev: layout.Layout, coll_seq: u8, new_size: u64) Error!u32 {
        if (!lock_order.holds(.layout)) stats.kvmap_head_put_unlocked.fire("a tree-mapped head Put staged outside the layout lock");
        const head = prev.kvmapHead() orelse return error.InvalidArgument;
        const k: u32 = @intCast(@min(self.blocksOf(new_size), std.math.maxInt(u32) - 1));
        const cursor = if (head.sweep) |c| @min(c, k) else k;
        layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = layout.Layout.stripedKvmap(new_size, cursor, head.gen orelse kvmap.FIRST_MAP_GEN), .proofs = &.{} }, self.refsSeam(), self.geo) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
        kvmap.stats.map_sweep_jobs.inc();
        return cursor;
    }

    /// The CORPSE mark of an unlinked tree-mapped file: the head Put `{size
    /// 0, sweep 0}` into the caller's tx; the inode record stays (nlink 0,
    /// unreachable) until the sweep's terminal chunk destroys it with its
    /// xattrs.
    pub fn stageKvmapCorpse(self: *DataPlane, t: *tx_mod.KvTx, ino: u64, prev: layout.Layout, coll_seq: u8) Error!void {
        _ = try self.stageKvmapShrink(t, ino, prev, coll_seq, 0);
    }

    /// After a shrink's or a corpse mark's tx landed: drain the residue —
    /// synchronously (the caller's op) when at most `chunk × 64` blocks
    /// were removed, on a meta lane above it.
    pub fn drainKvmapSweep(self: *DataPlane, ino: u64, removed_blocks: u64) void {
        if (removed_blocks <= kvmap.sweepThresholdBlocks(self.kvmap_chunk)) {
            self.sweepJob(ino, false);
        } else {
            self.spawnSweep(ino);
        }
    }

    fn spawnSweep(self: *DataPlane, ino: u64) void {
        const lanes = self.sqz.metaLanes();
        const lane = if (lanes.len == 0) self.sqz.homeLane(null, null) else lanes[@intCast(self.meta_rr.fetchAdd(1, .monotonic) % lanes.len)];
        self.sqz.spawnGroupOn(lane, &self.sweep_group, sweepFiber, .{ self, ino }) catch |e| {
            stats.kvmap_sweep_spawn_refusals.inc();
            log.err("ino {d}: the block-map sweep could not be spawned ({s}) — it resumes from its durable cursor at the next mount", .{ ino, @errorName(e) });
        };
    }

    fn sweepFiber(self: *DataPlane, ino: u64) void {
        self.sweepJob(ino, true);
    }

    fn registerSweep(self: *DataPlane, ino: u64) bool {
        self.sweeps_lock.lock();
        defer self.sweeps_lock.unlock();
        const gop = self.sweeps.getOrPut(self.gpa, ino) catch return false;
        return !gop.found_existing;
    }

    fn unregisterSweep(self: *DataPlane, ino: u64) void {
        self.sweeps_lock.lock();
        defer self.sweeps_lock.unlock();
        _ = self.sweeps.remove(ino);
    }

    /// The cursor-resumed sweep: one chunk tx per pass until the terminal
    /// chunk clears the cursor (or destroys the corpse). Deduped per ino
    /// (a second submission is safe — every chunk re-reads the cursor —
    /// but pointless). `throttled` = the manners law between chunks:
    /// foreground device-byte movement since the last chunk yields one
    /// tick; idle runs full width. The stop latch ends it at a chunk
    /// boundary; the next mount adopts the cursor.
    fn sweepJob(self: *DataPlane, ino: u64, throttled: bool) void {
        if (!self.registerSweep(ino)) return;
        defer self.unregisterSweep(ino);
        var fg = foregroundBytes(null);
        while (!self.sweeps_stop.load(.acquire)) {
            const outcome = self.sweepChunk(ino) catch |e| {
                log.err("ino {d}: a block-map sweep chunk failed ({s}) — the sweep resumes from its durable cursor at the next kick or mount", .{ ino, @errorName(e) });
                return;
            };
            if (outcome == .done) return;
            if (throttled) {
                const now_fg = foregroundBytes(null);
                if (now_fg != fg) {
                    fg = now_fg;
                    self.io.sleep(.{ .nanoseconds = reclaim.MANNERS_TICK_MS * std.time.ns_per_ms }, .awake) catch {};
                }
            }
        }
    }

    const ChunkOutcome = enum { more, done };

    /// ONE sweep chunk under the layout lock: re-read the head (the plan IS
    /// the durable cursor), `start = max(cursor, ceil(head.size / block))`
    /// — the HEAD's size, the record the cursor lives in and every merge
    /// raises, so a write that grew the file back never has its minted
    /// records deleted and a corpse (head size 0) sweeps whole — one page
    /// by the index budget, ONE tx = the Deletes / shortened Puts + their
    /// `−ref` + the cursor advance (the terminal chunk clears the cursor,
    /// or destroys the corpse: inode + xattrs). The head Put is CONDITIONAL
    /// on the re-read: `prev` is the record as it stands at commit time
    /// because the lock spans read → stage → commit, and every other head
    /// writer (the merge, kv_fs's shrink and corpse mark) commits under the
    /// same lock — so the fold is last-writer-wins over SERIAL writers and a
    /// truncate racing a chunk never loses its size nor the chunk its
    /// cursor (`plane_locks_model.HeadFoldModel`; 0002 row 210). The freed
    /// blocks go to the reclaimer AFTER the lock drops (RES-1).
    fn sweepChunk(self: *DataPlane, ino: u64) Error!ChunkOutcome {
        const io = self.io;
        const gpa = self.gpa;
        var frees: std.ArrayList(Mapping) = .empty;
        defer frees.deinit(gpa);
        var outcome: ChunkOutcome = .done;
        {
            const lock = self.lockLayout(io, ino);
            defer lock.release(io);
            const rec = (try self.layoutRecord(ino)) orelse return .done;
            defer gpa.free(rec.value);
            const prev = layout.XattrLayout.decode(rec.value, self.geo) catch return error.InputOutput;
            const head = prev.kvmapHead() orelse return .done;
            const k = head.sweep orelse return .done;
            const inode = try self.inodeRecord(ino);
            const nlink: u32 = if (inode) |v| v.nlink else 0;
            const start: u32 = @intCast(@min(@max(@as(u64, k), self.blocksOf(prev.size)), std.math.maxInt(u32)));
            var page = kvmap.planSweepPage(self.mapStore(), gpa, ino, start, std.math.maxInt(u32), self.kvmap_chunk, self.chunk) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InputOutput,
            };
            defer page.deinit(gpa);
            const t = self.backend.begin(@src()) catch return error.OutOfMemory;
            kvmap.stageSweepPage(t, ino, &page, self.chunk) catch |e| {
                self.backend.abandon(t);
                return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.InputOutput,
                };
            };
            const gen = head.gen orelse kvmap.FIRST_MAP_GEN;
            const destroying_corpse = page.next_cursor == null and nlink == 0 and inode != null;
            if (page.next_cursor) |next| {
                if (next != k) self.publishHead(t, ino, rec.coll_seq, prev, layout.Layout.stripedKvmap(prev.size, next, gen)) catch |e| {
                    self.backend.abandon(t);
                    return e;
                };
                outcome = .more;
            } else if (destroying_corpse) {
                self.stageDestroyCorpse(t, ino) catch |e| {
                    self.backend.abandon(t);
                    return e;
                };
            } else {
                self.publishHead(t, ino, rec.coll_seq, prev, layout.Layout.stripedKvmap(prev.size, null, gen)) catch |e| {
                    self.backend.abandon(t);
                    return e;
                };
            }
            var sweep_trip: ?quota_types.QuotaTriplet = null;
            var sweep_freed_bytes: u64 = 0;
            var sweep_freed_inodes: u64 = 0;
            if (destroying_corpse) {
                if (inode) |v| {
                    if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                        const trip: quota_types.QuotaTriplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                        q.stageCredit(trip, v.alloc_bytes, 1, t) catch {
                            self.backend.abandon(t);
                            return error.OutOfMemory;
                        };
                        sweep_trip = trip;
                        sweep_freed_bytes = v.alloc_bytes;
                        sweep_freed_inodes = 1;
                    };
                }
            } else if (page.freed.items.len != 0) {
                if (inode) |v| {
                    const new_alloc = v.alloc_bytes -| (@as(u64, page.freed.items.len) * self.block_size);
                    if (new_alloc != v.alloc_bytes) {
                        t.stageDelta(key.TREE_INODES, &key.inodeKey(ino), .{ .mask = record.DELTA_ALLOC_BYTES, .fields = .{ .alloc_bytes = new_alloc } }) catch {
                            self.backend.abandon(t);
                            return error.OutOfMemory;
                        };
                        if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                            const trip: quota_types.QuotaTriplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                            const freed = v.alloc_bytes - new_alloc;
                            q.stageCredit(trip, freed, 0, t) catch {
                                self.backend.abandon(t);
                                return error.OutOfMemory;
                            };
                            sweep_trip = trip;
                            sweep_freed_bytes = freed;
                        };
                    }
                }
            }
            // The page's freed bindings are live owners from before the
            // commit until after their frees (decision 0003 §AH.1).
            frees.ensureTotalCapacity(gpa, page.freed.items.len) catch {
                self.backend.abandon(t);
                return error.OutOfMemory;
            };
            for (page.freed.items) |f| frees.appendAssumeCapacity(f.binding);
            self.releaseHolds().hold(frees.items);
            self.backend.commit(t) catch |e| {
                self.releaseHolds().drop(frees.items);
                return KvBackend.coreError(e);
            };
            if (sweep_freed_bytes != 0 or sweep_freed_inodes != 0) if (sweep_trip) |trip| if (self.qsd.load(.acquire)) |q| {
                q.credit(trip, sweep_freed_bytes, sweep_freed_inodes, null) catch {};
            };
            kvmap.stats.map_sweep_chunks.inc();
            if (outcome == .done and nlink == 0 and inode != null) kvmap.stats.kvmap_corpses_destroyed.inc();
            self.windows.invalidate(ino);
        }
        self.freeReleased(io, frees.items);
        return outcome;
    }

    fn publishHead(self: *DataPlane, t: *tx_mod.KvTx, ino: u64, coll_seq: u8, prev: layout.Layout, new: layout.Layout) Error!void {
        layout.publishLayout(t, .{ .ino = ino, .name_key = self.name_key, .coll_seq = coll_seq, .prev = prev, .layout = new, .proofs = &.{} }, self.refsSeam(), self.geo) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
    }

    /// The corpse's destroy: the inode record and every xattr of the ino
    /// (the head among them) in the caller's tx.
    fn stageDestroyCorpse(self: *DataPlane, t: *tx_mod.KvTx, ino: u64) Error!void {
        const gpa = self.gpa;
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(gpa, &kvs);
        const start = key.xattrKey(ino, 0, 0);
        const end = key.xattrKey(ino, key.HASH56_MAX, std.math.maxInt(u8));
        self.backend.range(gpa, key.TREE_XATTRS, &start, &end, 1024, &kvs) catch |e| return KvBackend.coreError(e);
        const xkeys = try gpa.alloc([]const u8, kvs.items.len);
        defer gpa.free(xkeys);
        for (kvs.items, 0..) |kv, i| xkeys[i] = kv.key;
        try inos.stageDestroy(t, ino, xkeys);
    }

    fn inodeRecord(self: *DataPlane, ino: u64) Error!?record.InodeValue {
        const bytes = (self.backend.lookup(self.gpa, key.TREE_INODES, &key.inodeKey(ino)) catch |e| return KvBackend.coreError(e)) orelse return null;
        defer self.gpa.free(bytes);
        return record.InodeValue.decode(bytes) catch return error.InputOutput;
    }

    /// Mount adoption: every tree-mapped head with a live cursor regenerates
    /// its job (the plan is the durable cursor; a corpse's job ends in its
    /// destroy).
    fn adoptSweeps(self: *DataPlane) void {
        const Adopt = struct {
            plane: *DataPlane,
            n: u64 = 0,
            fn visit(ctx: *@This(), ino: u64, l: layout.Layout) Error!void {
                const head = l.kvmapHead() orelse return;
                if (head.sweep == null) return;
                ctx.n += 1;
                kvmap.stats.map_sweep_resumed.inc();
                ctx.plane.spawnSweep(ino);
            }
        };
        var a: Adopt = .{ .plane = self };
        self.forEachLayout(*Adopt, &a, Adopt.visit) catch |e| {
            log.err("block-map sweep adoption at mount failed ({s}) — open sweeps resume at the next mount", .{@errorName(e)});
            return;
        };
        if (a.n != 0) log.info("block-map sweeps adopted at mount: {d} head(s) with a live cursor resumed", .{a.n});
    }

    /// fsck C11 (report-only, block_map_tree.md §5.3) at mount under the
    /// verify lever: (a) orphan records — an owner with no tree-mapped head
    /// (must stay 0); (b) a tree-mapped head with a size and no records; (c)
    /// a point on a foreign volume inside a run's span. Nothing is repaired.
    fn verifyBlockMapsAtMount(self: *DataPlane) void {
        const gpa = self.gpa;
        const Walk = struct {
            plane: *DataPlane,
            heads: std.AutoHashMapUnmanaged(u64, void) = .empty,
            empty_heads: u64 = 0,
            foreign: u64 = 0,
            fn visit(ctx: *@This(), ino: u64, l: layout.Layout) Error!void {
                if (!l.isKvmap()) return;
                try ctx.heads.put(ctx.plane.gpa, ino, {});
                const rep = kvmap.verifyBlockMap(ctx.plane.mapStore(), ctx.plane.gpa, ino, ctx.plane.chunk) catch return error.InputOutput;
                if (rep.records == 0 and l.size > 0) ctx.empty_heads += 1;
                ctx.foreign += rep.run_foreign_shadows;
            }
        };
        var w: Walk = .{ .plane = self };
        defer w.heads.deinit(gpa);
        self.forEachLayout(*Walk, &w, Walk.visit) catch |e| {
            log.err("C11 at mount: the head walk failed ({s})", .{@errorName(e)});
            return;
        };
        var orphans: u64 = 0;
        var owners: u64 = 0;
        var from: u64 = 0;
        while (kvmap.nextOwner(self.mapStore(), gpa, from) catch null) |owner| {
            owners += 1;
            if (!w.heads.contains(owner)) {
                const rep = kvmap.verifyBlockMap(self.mapStore(), gpa, owner, self.chunk) catch break;
                orphans += rep.records;
                log.err("C11: ino {d} owns {d} block-map record(s) but no tree-mapped head (crossing residue or a lost head) — report-only", .{ owner, rep.records });
            }
            if (owner == std.math.maxInt(u64)) break;
            from = owner + 1;
        }
        kvmap.stats.fsck_map_orphan_records.set(orphans);
        kvmap.stats.fsck_map_empty_heads.set(w.empty_heads);
        kvmap.stats.fsck_map_run_foreign_shadows.set(w.foreign);
        log.info("C11 at mount: {d} tree-mapped head(s), {d} owner(s) with records, {d} orphan record(s), {d} empty head(s), {d} run-foreign shadow(s)", .{ w.heads.count(), owners, orphans, w.empty_heads, w.foreign });
    }

    // ---- the read path's seams ----

    fn meta(self: *DataPlane) read_path.Meta {
        return .{ .ctx = self, .file = &metaFile, .binding = &metaBinding, .inline_data = &metaInlineData, .file_at = &metaFileAt };
    }

    fn metaFile(ctx: *anyopaque, ino: u64) ?read_path.FileInfo {
        return (metaFileAt(ctx, ino, std.math.maxInt(u64)) orelse return null).info;
    }

    /// `metaFile` + `metaBinding(block)` over ONE resolution (`resolveAt`:
    /// the read view, else one divert verdict and two store lookups — the
    /// warm ladder's per-read resolution). A block past `u32` asks the
    /// facts alone.
    fn metaFileAt(ctx: *anyopaque, ino: u64, block: u64) ?read_path.FileAt {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const b = std.math.cast(u32, block);
        const r = (self.resolveAt(ino, b) catch return null) orelse return null;
        const size = self.claimedSize(ino, r.size orelse return null);
        const p = r.point orelse return .{ .info = .{ .size = size, .kind = .inline_ }, .binding = null };
        const info: read_path.FileInfo = .{ .size = size, .kind = p.kind, .file_id = p.file_id, .durable_copy = p.durable_copy };
        if (p.kind != .striped or b == null) return .{ .info = info, .binding = null };
        return .{ .info = info, .binding = written(if (p.kvmap) |head| self.kvmapLookup(ino, head, b.?) else p.binding) };
    }

    fn metaBinding(ctx: *anyopaque, ino: u64, block: u64) ?Mapping {
        if (block > std.math.maxInt(u32)) return null;
        return mapLookup(ctx, ino, @intCast(block));
    }

    /// The inline payload: off the view when it holds the ino, else the
    /// record's owned copy. Null on read error / try-only `WouldBlock` so
    /// `WarmLadder` demotes to the lane instead of serving zeros.
    fn metaInlineData(ctx: *anyopaque, ino: u64, offset: u64, out: []u8) ?usize {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        if (self.view.inlineData(ino, offset, out)) |n| return n;
        const rec = (self.layoutRecord(ino) catch return null) orelse return 0;
        defer self.gpa.free(rec.value);
        const l = layout.XattrLayout.decode(rec.value, self.geo) catch return null;
        if (l.kind != .inline_ or offset >= l.data.len) return 0;
        const n = @min(out.len, l.data.len - offset);
        @memcpy(out[0..n], l.data[@intCast(offset)..][0..n]);
        return n;
    }

    /// The volume binding the read path reads through: the zcrx funnel
    /// (the lane first, per call) over the device seam.
    fn readVolumes(self: *DataPlane) read_path.Volumes {
        self.zcrx_decorated = .{ .inner = .{ .ctx = self, .allocator_of = &volAllocatorOf, .read_range = &volReadRange, .device_fd = &volDeviceFd }, .funnel = &self.zcrx_funnel, .ordinal_of = &volOrdinalOf };
        return self.zcrx_decorated.volumes();
    }

    fn volOrdinalOf(ctx: *anyopaque, vol_tag: u64) ?u16 {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(vol_tag) orelse return null;
        return @intCast(v.ordinal);
    }

    fn volAllocatorOf(ctx: *anyopaque, vol_tag: u64) ?*block_alloc.BlockAllocator {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const v = self.vols.byTag(vol_tag) orelse return null;
        return v.alloc;
    }

    /// The device DMA leg of the read seam (`read_path.Volumes.read_range`);
    /// the zcrx lane's gather, when armed, decides per call ahead of this.
    fn volReadRange(ctx: *anyopaque, vol_tag: u64, device_off: u64, dest: []u8, _: read_path.DestShape) read_path.DeviceError!read_path.Served {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        try self.deviceRead(vol_tag, device_off, dest, .read_path);
        return .dma;
    }

    fn volDeviceFd(ctx: *anyopaque, vol_tag: u64) ?linux.fd_t {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const dev = self.deviceOf(vol_tag) orelse return null;
        return dev.directFd();
    }

    /// ONE purge helper (charter §6.3) as the write side's seam.
    fn purgeSeam(self: *DataPlane) seams.PurgeSeam {
        return .{ .ctx = self, .purge_fn = &purgeBinding, .purge_range_fn = &purgeBindingRange };
    }

    fn purgeBinding(ctx: ?*anyopaque, b: Mapping) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        _ = purge.purgeBlockKey(self.rp.tiers, BlockKey.fromMapping(b));
    }

    fn purgeBindingRange(ctx: ?*anyopaque, b: Mapping, rel_s: u64, len: u64) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        _ = purge.purgeBlockRange(self.rp.tiers, BlockKey.fromMapping(b), rel_s, len);
    }

    fn reclaimPurge(ctx: ?*anyopaque, vol: u16, idx: u64) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        const v = self.vols.byOrdinal(vol) orelse return;
        _ = purge.purgeBlockKey(self.rp.tiers, BlockKey.init(v.vol_tag, v.alloc.offsetOf(idx)));
    }

    fn fencePoll(ctx: ?*anyopaque) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        if (self.backend.isFailed()) return true;
        for (self.devs[0..self.vols.n()]) |d| if (d) |dev| if (dev.fenced()) return true;
        return false;
    }

    /// DEVICE-byte movement (never op counts): the manners law's signal.
    fn foregroundBytes(_: ?*anyopaque) u64 {
        return accumulate.stats.write_through_bytes.load() +% sole_owner_patch.stats.patch_write_bytes.load() +% device_overlay.stats.overlay_store_bytes.load() +% extent_overlay.stats.fold_inplace_write_bytes.load() +% accumulate.stats.drain_inplace_write_bytes.load() +% read_path.stats.ranged_read_bytes.load() +% read_path.stats.read_fill_dma_bytes.load() +% stats.own_block_dma_bytes.load();
    }

    // ---- the read seam over the write side ----

    fn writeSide(self: *DataPlane) read_path.WriteSide {
        return .{ .ctx = self, .staged_block = &wsStagedBlock, .staged_payload = &wsStagedPayload, .has_retained_extents = &wsHasRetainedExtents, .has_custody = &wsHasCustody };
    }

    /// The write side's block window (charter §6.3 precedence): the
    /// accumulation buffer's coverage-aware snapshot, the open overlay
    /// record, the rewrite epoch's shadow — a `partial` fills its gaps from
    /// the base binding the write side named (or zeros for a hole), a
    /// `redirect` reads the shadow key, a `settle` runs the serialized
    /// settle and falls to the map.
    fn wsStagedBlock(ctx: *anyopaque, ino: u64, block: u64, rel_s: u64, rel_e: u64, dest: []u8, try_only: bool) read_path.StagedBlock {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        if (block > std.math.maxInt(u32)) return .none;
        const b: u32 = @intCast(block);
        const view = self.wp.writeSideView();
        if (!view.hasCustody(ino, b)) return .none;
        const want: usize = @intCast(rel_e - rel_s);
        const out = dest[0..want];
        @memset(out, 0);
        // A try-only probe (the uring worker) serves RAM alone: a gap fill,
        // a shadow read or the settle is a device act — `busy`, the lane's.
        // A `settle` runs the serialized settle and ASKS AGAIN: what the
        // settle left (the epoch's shadow of a fed record, a newer record)
        // is the seam's to answer before the map is (the second pass of a
        // settled block answers from the map's new key or redirects).
        var passes: u32 = 0;
        while (true) : (passes += 1) switch (view.serve(self.io, .{ .ino = ino, .block = b, .rel = @intCast(rel_s), .out = out, .try_only = try_only })) {
            .served => return .{ .served = want },
            .partial => |p| {
                const base = p.base orelse return .{ .served = want };
                // Every gap of the window from the base (one read per gap;
                // the page shape coalesces contiguous untouched pages).
                var gaps = p.covered.gaps(@intCast(rel_s), @intCast(rel_e));
                if (try_only) {
                    if (gaps.next() != null) return .busy;
                    return .{ .served = want };
                }
                while (gaps.next()) |g| self.fillGap(base, g.start, out[g.start - @as(u32, @intCast(rel_s)) .. g.end - @as(u32, @intCast(rel_s))]);
                return .{ .served = want };
            },
            .redirect => |shadow| {
                if (try_only) return .busy;
                self.fillGap(shadow, @intCast(rel_s), out);
                return .{ .served = want };
            },
            .settle => {
                if (try_only) return .busy;
                // The serialized settle: under (3), on the write arm's ladder.
                self.wp.overlay.drainBlock(self.io, &self.wp.locks, ino, b, false, self.wp.closeSeams());
                // Bounded: a block that settles into another settle is the
                // map's (the drain's own ladder answered what it could).
                if (passes >= 1) return .none;
                @memset(out, 0);
                continue;
            },
            .busy => return .busy,
            .none => return .none,
        };
    }

    /// `[rel, rel + out.len)` of the block `base` names, from the device
    /// (a failed read leaves zeros: the write side's custody still holds
    /// the newer bytes; a torn base is the next read's retry).
    fn fillGap(self: *DataPlane, base: Mapping, rel: u32, out: []u8) void {
        const w = base.readWindow(self.chunk, .{ .start = rel, .end = rel + out.len }) catch return;
        if (w.hi <= w.lo) return;
        self.deviceRead(w.vol_tag, w.device_off + w.lo, out[0 .. w.hi - w.lo], .compose) catch {};
    }

    /// This client's ring entry for a staged file.
    fn wsStagedPayload(ctx: *anyopaque, ino: u64, file_id: layout.FileId, offset: u64, len: u64, dest: []u8) read_path.StagedVerdict {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        const st = &(self.stage orelse return .{ .absent = .{} });
        const k = staging.StagingKey.init(file_id, ino);
        if (st.seg.get(k)) |lease| {
            defer lease.release();
            const want: usize = @intCast(@min(len, dest.len));
            // Whole against a racing in-place overwrite (the record's
            // seqlock); the bytes past the value are zeros.
            const n = lease.copyRange(self.io, dest[0..want], offset);
            @memset(dest[n..want], 0);
            return .{ .served = want };
        }
        if (st.pool.generationOf(file_id) != null) return .in_flight;
        return .{ .absent = .{ .volume_failed = fencePoll(self) } };
    }

    /// The warm ladder's pre-screen, per read on the uring worker: the
    /// table's presence stripe answers without its lock (the locked
    /// `blocksOf` scan it ran was 9 % of a saturated worker).
    fn wsHasRetainedExtents(ctx: *anyopaque, ino: u64) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        return self.wp.table.hasExtentOf(ino);
    }

    /// Any write-side custody of the block (the view's composed answer:
    /// accumulation/extent entry, overlay record, epoch shadow).
    fn wsHasCustody(ctx: *anyopaque, ino: u64, block: u64) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx));
        if (block > std.math.maxInt(u32)) return false;
        return self.wp.writeSideView().hasCustody(ino, @intCast(block));
    }

    // ---- the lane fibers: prefetch issuer, hold ceremony ----

    fn issuePrefetch(ctx: ?*anyopaque, ino: u64, block: u64, class: admission.FillClass) bool {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        self.sqz.spawnGroupOn(self.sqz.homeLane(null, null), &self.lane_group, prefetchFiber, .{ self, ino, block, class }) catch {
            stats.prefetch_fiber_refusals.inc();
            return false;
        };
        stats.prefetch_fibers.inc();
        return true;
    }

    fn prefetchFiber(self: *DataPlane, ino: u64, block: u64, class: admission.FillClass) void {
        self.rp.warm(self.io, ino, block, class);
    }

    fn spawnCeremony(ctx: ?*anyopaque, k: BlockKey, class: admission.FillClass) void {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        self.sqz.spawnGroupOn(self.sqz.homeLane(null, null), &self.lane_group, ceremonyFiber, .{ self, k, class }) catch return;
        stats.hold_ceremony_fibers.inc();
    }

    fn ceremonyFiber(self: *DataPlane, k: BlockKey, class: admission.FillClass) void {
        self.rp.holdCeremony(k, class);
    }

    // ---- the queue-thread gates (handler.zig's Binding calls these) ----

    const HoldShape = struct {
        size: u64,
        striped_passthrough: bool,
    };

    /// The hold gate: a PURE advisory predicate over the hint and the unified
    /// `read_view` compact header (`lookupShapeHint`: tolerates witness bumps
    /// from block-map merges during sequential streaming writes so overlay
    /// holds never drop on every block boundary) — no KV lookup, no lock;
    /// the direct-store face must be armed for either class.
    pub fn writeHoldEligible(self: *DataPlane, hint: fsv.HoldHint) bool {
        if (self.held_store == null) return declineHold();
        const s = self.view.lookupShapeHint(hint.ino) orelse return declineHold();
        if (s.flags & record.INODE_FLAGS_RESTRICT != 0) return declineHold();
        const snap: HoldShape = .{ .size = self.claimedSize(hint.ino, s.size), .striped_passthrough = s.kind == .striped and self.passthrough };
        const class = holdVerdict(hint, snap, .{
            .block_size = self.block_size,
            .patch_max = self.wp.cfg.patch_max,
            .prev_end = self.wp.last_write_end.peek(hint.ino),
            .overlay_hold = self.wp.cfg.overlay.hold_slot and self.wp.overlay.shapeEligible(hint.len, self.wp.any_passthrough),
        }) orelse return declineHold();
        stats.hold_gate_admits.inc();
        if (class == .overlay) stats.hold_gate_overlay_admits.inc();
        return true;
    }

    fn declineHold() bool {
        stats.hold_gate_declines.inc();
        return false;
    }

    /// What the gate knows besides the hint and the shape snapshot.
    const HoldFacts = struct {
        block_size: u64,
        patch_max: u64,
        /// The ino's previous write end (`last_write_end`), 0 = none.
        prev_end: u64,
        /// The overlay arm is on this set and its hold lever armed.
        overlay_hold: bool,
    };

    /// The gate's verdict (the tie test restates it): a striped file on a
    /// passthrough set, the write within one block, then by class
    /// (`zc.holdClass`: PATCH_MAX = block/8 is W1's ceiling and the
    /// overlay's length floor). The W1 class holds only what the sole-owner
    /// patch can take — non-extending, not stream-adjacent — because a
    /// held W1-ineligible shape pays hold + late extraction (0.45× on
    /// rand-4k at fabric RTT). The overlay class (charter §6.2 item 1) holds
    /// whenever the arm is on: extending and stream-adjacent writes ARE the
    /// streaming write it exists for (a fresh unpublished destination; the
    /// overwrite shape feeds the rewrite epoch), and both payload classes
    /// hold — the port lands an O_DIRECT slot synchronously by
    /// `WRITE_FIXED(device ← slot)` before the ack, never a late
    /// materialize (0002 row 544). What the arm declines under its guard
    /// (RAM custody on the block, an epoch's save in flight, a full
    /// registry, no supply) costs that write one lazy extraction, counted.
    fn holdVerdict(hint: fsv.HoldHint, snap: HoldShape, f: HoldFacts) ?zc.HoldClass {
        if (hint.len == 0 or !snap.striped_passthrough) return null;
        const end = hint.offset + hint.len;
        if (hint.offset / f.block_size != (end - 1) / f.block_size) return null;
        return switch (zc.holdClass(hint.len, f.patch_max)) {
            .w1 => if (end > snap.size or f.prev_end == hint.offset) null else .w1,
            .overlay => if (f.overlay_hold) .overlay else null,
        };
    }

    /// The shared-mode admission probe (charter §6.2): one compact header
    /// lookup in `read_view.Table.heads` (witness-validated, lock-free).
    /// Restricted inodes (`IMMUTABLE`/`APPEND`) and non-striped layouts
    /// decline so the exclusive arm reads the record. `nodeid` is the
    /// kernel's; the table is keyed by the plane's effective ino.
    pub fn sharedProbe(self: *DataPlane, nodeid: u64, offset: u64, end: u64) ?op_guard.SharedProbe {
        _ = offset;
        const ino = shapeProbeKey(nodeid) orelse return null;
        // Foreign-slot writes must serialize on this mount's level-1 exclusive
        // `op_guard` so concurrent local ranks never race on one per-ino
        // `wp.table` / `conflictEpoch` / `flushCustody` sequence.
        if (self.isForeignIno(ino)) return null;
        const s = self.view.lookupShape(ino) orelse return null;
        if (s.flags & record.INODE_FLAGS_RESTRICT != 0) return null;
        if (s.kind != .striped) return null;
        const size = self.claimedSize(ino, s.size);
        return .{ .size_floor = size, .meta_size = size, .block_size = self.block_size, .range_fully_mapped = null, .narrow = end <= size, .striped_passthrough = self.passthrough };
    }

    /// The shape table's key for a kernel nodeid (the lifecycle's probe):
    /// the plane publishes under the EFFECTIVE ino (`route_table.
    /// effectiveIno`, the key every layout record lives under), and the two
    /// spaces alias — the mint's rotor makes nodeid 4 slot 2's local 2 (key
    /// `(3 << 40) | 2`) while key 4 is slot 0's local 4 (nodeid 131074), so a
    /// raw nodeid probe read ANOTHER file's size (fstests generic/464:
    /// `write_shared_class_violation` ×193, every one an append at its own
    /// EOF classified Shared on a longer sibling). A nodeid outside the
    /// mint's space (a virtual control inode) has no shape.
    fn shapeProbeKey(nodeid: u64) ?u64 {
        if (!route_table.isRoutable(nodeid)) return null;
        return route_table.effectiveIno(nodeid);
    }

    pub fn probe(self: *DataPlane) op_guard.Probe {
        return .{ .ctx = self, .probe_fn = &probeFn };
    }

    // @anchor:ops_jobs_mover_faces — the ONE mover's probe + walk (rung 8).

    /// The mover's quiescence probe (`ops_jobs_lifecycle.md` §1.4): a
    /// referencer with LIVE write-side custody (a RAM buffer, an open
    /// device-overlay record, parked extents, a staged entry) is not
    /// quiescent — the task defers and re-plans.
    pub fn moverQuiescent(self: *DataPlane, ino: u64, block_index: u32) bool {
        // A write-leased inode is a client's to write in place: the mover's
        // copy would go stale under it (decision 0003 §AY).
        return !self.wp.writeSideView().hasCustody(ino, block_index) and !lease_epoch.inoWriteLeased(ino);
    }

    /// D3's seam (`defrag --fold`): the inos holding parked W2 extents, and
    /// the kick through the write side's own fold (the block lock (3) is
    /// the only lock the kick takes — the job's worker holds none).
    pub fn foldTargets(self: *DataPlane, gpa: Allocator) Allocator.Error![]u64 {
        return self.wp.foldTargets(gpa);
    }

    pub fn foldKick(self: *DataPlane, io: Io, ino: u64) u32 {
        return self.wp.foldParked(io, ino);
    }

    /// FIEMAP's walk of one tree-mapped file (`fuse/handler/fiemap.zig`):
    /// the record covering `from`, then every record above it, ascending,
    /// paged `kvmap_chunk` records at a time, below the live sweep cursor
    /// (`ceiling`, handed to `visit`: the indices at/above it are the
    /// sweep's shadowed residue, holes to every reader). `visit` returning
    /// false ends the walk.
    pub fn walkKvmap(self: *DataPlane, ino: u64, head: layout.Layout.KvmapHead, from: u32, ctx: anytype, comptime visit: fn (@TypeOf(ctx), kvmap.Rec, u64) bool) Error!void {
        const ceiling: u64 = head.sweep orelse key.BLOCK_INDEX_MAP_BLOB;
        var recs: std.ArrayList(kvmap.Rec) = .empty;
        defer recs.deinit(self.gpa);
        var next: u64 = from;
        var first = true;
        while (next < ceiling) {
            recs.clearRetainingCapacity();
            const got = if (first) kvmap.rangeCovering(self.mapStore(), self.gpa, ino, @intCast(next), self.kvmap_chunk, self.chunk, &recs) else kvmap.rangeFrom(self.mapStore(), self.gpa, ino, @intCast(next), self.kvmap_chunk, self.chunk, &recs);
            got catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InputOutput,
            };
            first = false;
            if (recs.items.len == 0) return;
            for (recs.items) |r| {
                if (r.index >= ceiling) return;
                if (!visit(ctx, r, ceiling)) return;
            }
            const last = recs.items[recs.items.len - 1];
            if (last.end() <= next) return;
            next = last.end();
        }
    }

    /// The ordinal this mount bound `vol_tag` at (FIEMAP's `fe_physical`
    /// volume half); null when no mounted volume carries the tag.
    pub fn volumeOrdinal(self: *DataPlane, vol_tag: u64) ?u16 {
        const v = self.vols.byTag(vol_tag) orelse return null;
        return @intCast(v.ordinal);
    }

    /// Every binding of every live file (the census walk the movers plan
    /// from): the inline map's and the packed tenant's off the record, a
    /// block-map-tree head's off its tree below the live sweep cursor (the
    /// indices at/above it are the sweep's, never a mover's; `rangeFrom`
    /// pages the tree in `kvmap_chunk`-record windows).
    pub fn forEachBinding(self: *DataPlane, comptime Ctx: type, ctx: Ctx, comptime visit: fn (Ctx, u64, u32, Mapping) Error!void) Error!void {
        const Walk = struct {
            plane: *DataPlane,
            inner: Ctx,
            fn layoutVisit(w: *@This(), ino: u64, l: layout.Layout) Error!void {
                const plane = w.plane;
                if (l.isKvmap()) {
                    const head = l.kvmapHead().?;
                    const ceiling: u64 = head.sweep orelse key.BLOCK_INDEX_MAP_BLOB;
                    var recs: std.ArrayList(kvmap.Rec) = .empty;
                    defer recs.deinit(plane.gpa);
                    var from: u64 = 0;
                    while (from < ceiling) {
                        recs.clearRetainingCapacity();
                        kvmap.rangeFrom(plane.mapStore(), plane.gpa, ino, @intCast(from), plane.kvmap_chunk, plane.chunk, &recs) catch |e| return switch (e) {
                            error.OutOfMemory => error.OutOfMemory,
                            else => error.InputOutput,
                        };
                        if (recs.items.len == 0) break;
                        for (recs.items) |r| {
                            var b: u32 = r.index;
                            while (b < r.end() and b < ceiling) : (b += 1) try visit(w.inner, ino, b, r.bindingAt(b, plane.chunk));
                        }
                        const last = recs.items[recs.items.len - 1];
                        if (last.end() <= from) break;
                        from = last.end();
                    }
                    return;
                }
                var it = l.named(plane.chunk);
                while (it.next()) |e| try visit(w.inner, ino, e.block, e.mapping);
            }
        };
        var w: Walk = .{ .plane = self, .inner = ctx };
        try self.forEachLayout(*Walk, &w, Walk.layoutVisit);
    }

    fn probeFn(ctx: ?*anyopaque, ino: u64, offset: u64, end: u64) ?op_guard.SharedProbe {
        const self: *DataPlane = @ptrCast(@alignCast(ctx.?));
        return self.sharedProbe(ino, offset, end);
    }

    // ---- the C8 oracle at mount ----

    /// The derived layout walk (every layout record's bindings) against the
    /// ledger, per volume; the verdict site counts the drift.
    fn verifyRefsAtMount(self: *DataPlane) void {
        const gpa = self.gpa;
        var owners: std.ArrayList(block_refs.OwnerBindings) = .empty;
        defer {
            for (owners.items) |o| gpa.free(o.bindings);
            owners.deinit(gpa);
        }
        self.derivedWalk(&owners) catch |e| {
            log.err("C8 at mount: the layout walk failed ({s})", .{@errorName(e)});
            return;
        };
        var rows: u64 = 0;
        for (self.vols.rows[0..self.vols.n()]) |r| {
            const v = r.?;
            var x: MountExempt = .{ .plane = self, .vol_tag = v.vol_tag };
            var report = block_refs.verifyRefs(gpa, self.refs_store, v.vol_tag, owners.items, x.exemptions()) catch |e| {
                log.err("C8 at mount: vol-{x:0>16}: {s}", .{ v.vol_tag, @errorName(e) });
                continue;
            };
            defer report.deinit(gpa);
            rows += report.rows.len;
            block_refs.confirm(gpa, self.refs_store, v.vol_tag, report);
            log.info("C8 at mount: vol-{x:0>16}: {d} drift row(s) over {d} owner(s)", .{ v.vol_tag, report.rows.len, owners.items.len });
            // C2 on the seeded allocator: an allocated block no reference
            // tracks (leaked) or a tracked block on the free list (lost).
            const c2 = v.alloc.fsckReconcileAccounting();
            log.info("C2 at mount: vol-{x:0>16}: {d} leaked block(s) freed, {d} lost block(s) evicted from the free list", .{ v.vol_tag, c2.frees_completed, c2.free_list_evictions });
        }
        stats.block_refs_drift_rows.set(rows);
    }

    /// C8 at mount's exemptions while it judges ONE volume.
    const MountExempt = struct {
        plane: *DataPlane,
        vol_tag: u64,

        fn exemptions(self: *MountExempt) block_refs.Exemptions {
            return .{ .ctx = self, .isOpenPack = &isOpenPack, .isInflight = &isInflight };
        }

        fn isOpenPack(ctx: ?*anyopaque, block_idx: u64) bool {
            const self: *MountExempt = @ptrCast(@alignCast(ctx.?));
            const p = &(self.plane.packer orelse return false);
            return p.isOpenBlock(self.vol_tag, block_idx * self.plane.chunk);
        }

        fn isInflight(ctx: ?*anyopaque, block_idx: u64) bool {
            const self: *MountExempt = @ptrCast(@alignCast(ctx.?));
            const v = self.plane.vols.byTag(self.vol_tag) orelse return false;
            return block_idx < v.alloc.capacityBlocks() and v.alloc.inflightContains(block_idx);
        }
    };

    /// Every layout record in the xattr tree → its owner's bindings: the
    /// inline map's entries, or — for a tree-mapped head — every record of
    /// the ino's block map expanded (the derived recovery walk owns a tree-
    /// mapped ino's blocks).
    fn derivedWalk(self: *DataPlane, owners: *std.ArrayList(block_refs.OwnerBindings)) Error!void {
        const Derive = struct {
            plane: *DataPlane,
            owners: *std.ArrayList(block_refs.OwnerBindings),
            fn visit(ctx: *@This(), ino: u64, l: layout.Layout) Error!void {
                const gpa = ctx.plane.gpa;
                var binds: std.ArrayList(block_refs.Binding) = .empty;
                errdefer binds.deinit(gpa);
                if (l.isKvmap()) {
                    kvmap.deriveBindings(ctx.plane.mapStore(), gpa, ino, ctx.plane.chunk, &binds) catch |e| return switch (e) {
                        error.OutOfMemory => error.OutOfMemory,
                        else => error.InputOutput,
                    };
                } else {
                    var it = l.named(ctx.plane.chunk);
                    while (it.next()) |e| try binds.append(gpa, .{ .block_index = e.block, .vol_tag = e.mapping.vol_tag, .block_idx = e.mapping.blockIdx(ctx.plane.chunk) });
                }
                try ctx.owners.append(gpa, .{ .ino = ino, .bindings = try binds.toOwnedSlice(gpa) });
            }
        };
        var d: Derive = .{ .plane = self, .owners = owners };
        try self.forEachLayout(*Derive, &d, Derive.visit);
    }

    /// Every layout record of the set, in key-ino order: the store merges
    /// every slot tree of every member for a range spanning slots (the
    /// native keyspace first, then the guest keyspaces slot by slot).
    fn forEachLayout(self: *DataPlane, comptime Ctx: type, ctx: Ctx, comptime visit: fn (Ctx, u64, layout.Layout) Error!void) Error!void {
        const gpa = self.gpa;
        var cursor = key.KeyBuf.fromSlice(&key.xattrKey(0, 0, 0));
        const end = key.xattrKey(std.math.maxInt(u64), key.HASH56_MAX, std.math.maxInt(u8));
        while (true) {
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(gpa, &kvs);
            self.backend.range(gpa, key.TREE_XATTRS, cursor.slice(), &end, block_refs.SCAN_PAGE, &kvs) catch |e| return KvBackend.coreError(e);
            if (kvs.items.len == 0) return;
            // The slot tree interleaves every ino-major kind: only the
            // xattr records are decoded; the cursor resumes at the next
            // xattr key after the page's last key, whatever its kind.
            for (kvs.items) |kv| {
                if (kv.key.len != key.XATTR_KEY_LEN or kv.key[key.INO_MAJOR_KIND_OFF] != key.TREE_XATTRS) continue;
                const xv = record.XattrValue.decode(kv.value) catch continue;
                if (!std.mem.eql(u8, xv.name, layout.LAYOUT_XATTR_NAME)) continue;
                const l = layout.Layout.decode(xv.value, self.geo) catch continue;
                try visit(ctx, std.mem.readInt(u64, kv.key[0..8], .big), l);
            }
            if (kvs.items.len < block_refs.SCAN_PAGE) return;
            const last = kvs.items[kvs.items.len - 1].key;
            const last_ino = std.mem.readInt(u64, last[0..8], .big);
            const last_kind = if (last.len > key.INO_MAJOR_KIND_OFF) last[key.INO_MAJOR_KIND_OFF] else 0;
            if (last_kind < key.TREE_XATTRS) {
                cursor = key.KeyBuf.fromSlice(&key.xattrKey(last_ino, 0, 0));
            } else if (last_kind == key.TREE_XATTRS) {
                cursor = key.sameKindSuccessor(last) orelse return;
            } else {
                if (last_ino == std.math.maxInt(u64)) return;
                cursor = key.KeyBuf.fromSlice(&key.xattrKey(last_ino + 1, 0, 0));
            }
        }
    }

    // ---- stats ----

    /// Every data family under one object (the SIGUSR1 dump / `.stats`).
    pub fn writeFamiliesJson(self: *DataPlane, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll("{\"plane\":");
        try writeStatsJson(w);
        try w.writeAll(",\"write\":");
        try write_admit.writeStatsJson(w);
        try w.writeAll(",\"read\":");
        try read_path.writeStatsJson(w);
        try w.writeAll(",\"warm_ladder\":");
        try warm_ladder.writeStatsJson(w);
        try w.writeAll(",\"read_view\":");
        try read_view.writeStatsJson(w);
        try w.writeAll(",\"layout\":");
        try layout.writeStatsJson(w);
        try w.writeAll(",\"kvmap\":");
        try kvmap.writeStatsJson(w);
        try w.writeAll(",\"staging\":");
        try staging.writeStatsJson(w);
        if (self.stage) |*st| {
            try w.writeAll(",\"write_cache\":{");
            try st.cache.stats.writeJson(w, "write_cache");
            try w.writeAll("}");
        }
        try w.writeAll(",\"staging_backing_phase_ns\":");
        try staging.writePhasesJson(w);
        try w.writeAll(",\"pack\":");
        try pack.writeStatsJson(w);
        try w.writeAll(",\"router\":");
        try router.writeStatsJson(w);
        try w.writeAll(",\"block_alloc\":");
        try block_alloc.writeStatsJson(w);
        try w.writeAll(",\"block_refs\":");
        try block_refs.writeStatsJson(w);
        try w.writeAll(",\"reclaim\":");
        try reclaim.writeStatsJson(w);
        try w.print(",\"publish_scratch\":{{\"layout_publish_scratch_slabs\":{d},\"layout_publish_scratch_slab_bytes\":{d},\"layout_publish_scratch_waits\":{d},\"layout_publish_scratch_overflow_bytes\":{d}}}", .{ self.publish_scratch.capacity(), self.publish_scratch.slabLen(), merge_scratch.stats.layout_publish_scratch_waits.load(), merge_scratch.stats.layout_publish_scratch_overflow_bytes.load() });
        try w.print(",\"transform\":{{\"compress_stored_raw\":{d},\"crypto_key_unwraps\":{d},\"crypto_key_unwrap_hits\":{d},\"crypto_unwrap_cache_full\":{d},\"transform_codec_pool_waits\":{d},\"transform_scratch_pool_waits\":{d},\"transform_codecs\":{d},\"transform_scratches\":{d}}}", .{ transform.stats.compress_stored_raw.load(), transform.stats.crypto_key_unwraps.load(), transform.stats.crypto_key_unwrap_hits.load(), transform.stats.crypto_unwrap_cache_full.load(), transform.stats.transform_codec_pool_waits.load(), transform.stats.transform_scratch_pool_waits.load(), if (self.xform) |*x| x.codecs.capacity() else 0, if (self.xform) |*x| x.scratches.capacity() else 0 });
        try w.writeAll(",\"nvme_dev\":");
        try nvme_dev.writeStatsJson(w);
        try w.writeAll(",\"purge\":");
        try purge.writeStatsJson(w);
        try w.writeAll(",\"hot_tier\":");
        try hot_tier.writeStatsJson(w);
        try w.writeAll(",\"read_cache\":");
        try self.rp.grains.writeStatsJson(w);
        try w.writeAll(",\"prefetch\":");
        try prefetch.writeStatsJson(w);
        try w.writeAll(",\"placement\":");
        try self.rt.writePlacementJson(w);
        try w.writeAll(",\"volumes\":[");
        for (self.vols.rows[0..self.vols.n()], 0..) |r, i| {
            const v = r.?;
            if (i != 0) try w.writeAll(",");
            try w.print("{{\"vol_tag\":\"vol-{x:0>16}\",\"ordinal\":{d},\"used_blocks\":{d},\"free_blocks\":{d},\"virgin_blocks\":{d},\"capacity_blocks\":{d},\"fresh_supply_latched\":{}}}", .{ v.vol_tag, v.ordinal, v.alloc.usedBlocks() -| 1, v.alloc.freeBlocksCount(), v.alloc.virginBlocks(), v.alloc.capacityBlocks() - 1, v.alloc.freshSupplyLatched() });
        }
        try w.writeAll("]}");
    }
};

// ---------------------------------------------------------------------------
// Tests (portable arithmetic; the plane itself is exercised by the smoke).
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the hold gate's verdict by class (charter §6.2 items 1–2 on PATCH_MAX = block/8): the W1 class holds a non-extending, non-adjacent aligned write within one block and declines an extending or stream-adjacent one; the overlay class holds the streaming write — extending, stream-adjacent — iff the arm is on; a straddling write, an empty one and a non-striped file never hold" {
    const bs: u64 = 4 << 20;
    const facts: DataPlane.HoldFacts = .{ .block_size = bs, .patch_max = bs / 8, .prev_end = 0, .overlay_hold = true };
    const striped: DataPlane.HoldShape = .{ .size = 3 * bs, .striped_passthrough = true };
    const hint = struct {
        fn at(offset: u64, len: u32) fsv.HoldHint {
            return .{ .ino = 7, .offset = offset, .len = len };
        }
    };
    // W1: ≤ PATCH_MAX, inside the file, not adjacent to the previous write.
    try testing.expectEqual(@as(?zc.HoldClass, .w1), DataPlane.holdVerdict(hint.at(4096, 4096), striped, facts));
    try testing.expectEqual(@as(?zc.HoldClass, .w1), DataPlane.holdVerdict(hint.at(bs - (bs / 8), @intCast(bs / 8)), striped, facts));
    // W1 declines: extending; stream-adjacent (the previous write ended here).
    try testing.expectEqual(@as(?zc.HoldClass, null), DataPlane.holdVerdict(hint.at(3 * bs, 4096), striped, facts));
    var adjacent = facts;
    adjacent.prev_end = 8192;
    try testing.expectEqual(@as(?zc.HoldClass, null), DataPlane.holdVerdict(hint.at(8192, 4096), striped, adjacent));
    // The overlay class: a 1 MiB piece — extending the file, stream-adjacent — holds.
    const mib: u32 = 1 << 20;
    try testing.expectEqual(@as(?zc.HoldClass, .overlay), DataPlane.holdVerdict(hint.at(0, mib), striped, facts));
    try testing.expectEqual(@as(?zc.HoldClass, .overlay), DataPlane.holdVerdict(hint.at(3 * bs, mib), striped, facts));
    adjacent.prev_end = 3 * bs + mib;
    try testing.expectEqual(@as(?zc.HoldClass, .overlay), DataPlane.holdVerdict(hint.at(3 * bs + mib, mib), striped, adjacent));
    try testing.expectEqual(@as(?zc.HoldClass, .overlay), DataPlane.holdVerdict(hint.at(bs, @intCast(bs)), striped, facts)); // a block-sized write
    // The overlay class declines with its arm off (the control arm, a transformed set, the lever at 0).
    var off = facts;
    off.overlay_hold = false;
    try testing.expectEqual(@as(?zc.HoldClass, null), DataPlane.holdVerdict(hint.at(0, mib), striped, off));
    // Never: a straddling write, an empty one, a file that is not striped on a passthrough set.
    try testing.expectEqual(@as(?zc.HoldClass, null), DataPlane.holdVerdict(hint.at(bs - mib + 4096, mib), striped, facts));
    try testing.expectEqual(@as(?zc.HoldClass, null), DataPlane.holdVerdict(hint.at(0, 0), striped, facts));
    try testing.expectEqual(@as(?zc.HoldClass, null), DataPlane.holdVerdict(hint.at(0, mib), .{ .size = 3 * bs, .striped_passthrough = false }, facts));
    // The patch-OFF control arm (PATCH_MAX 0): every aligned shape is the overlay's.
    var patch_off = facts;
    patch_off.patch_max = 0;
    try testing.expectEqual(@as(?zc.HoldClass, .overlay), DataPlane.holdVerdict(hint.at(4096, 4096), striped, patch_off));
}

// fstests generic/464 (`write_shared_class_violation` ×193 in one run, every
// one an append at the file's own EOF): the shape table is keyed by the
// plane's EFFECTIVE ino, the lifecycle probed it by the kernel NODEID, and
// the two spaces alias — the mint's rotor gives file #2 nodeid 4 (slot 2,
// local 2: key `(3 << 40) | 2`) and file #128 key 4 (slot 0, local 4: nodeid
// 131074), so file #2's writes were classified on file #128's size.
test "the bulk promotion passes' width ties to the CPUs: one promotion in flight per CPU, at least one" {
    try testing.expectEqual(@as(usize, 32), DataPlane.promotionPassWidth(derive.Facts.synthetic(32, 64 * derive.GiB)));
    try testing.expectEqual(@as(usize, 1), DataPlane.promotionPassWidth(derive.Facts.synthetic(1, 1 * derive.GiB)));
}

test "the shared probe keys by the plane's effective ino: a nodeid answers its own file's shape, never the file whose key merely equals that number" {
    var t = try read_view.Table.init(testing.allocator, 65536, .default);
    defer t.deinit();
    var moves: Atomic(u64) = .init(1);
    t.bindMoves(&moves);
    const striped = layout.Layout.stripedInline(4 << 20, &.{});
    const rec = try striped.encodeAlloc(testing.allocator);
    defer testing.allocator.free(rec);
    const nodeid_a: u64 = 4;
    const key_a = route_table.effectiveIno(nodeid_a);
    const nodeid_b = route_table.globalOfEffective(nodeid_a);
    const key_b = route_table.effectiveIno(nodeid_b);
    try testing.expect(key_a != nodeid_a and nodeid_b != nodeid_a);
    t.fillHead(key_a, .{ .size = 1 << 20, .flags = 0 }, rec, ino_witness.genOf(key_a), 1);
    t.fillHead(key_b, .{ .size = 6 << 20, .flags = 0 }, rec, ino_witness.genOf(key_b), 1);
    try testing.expectEqual(@as(u64, 1 << 20), t.lookupShape(DataPlane.shapeProbeKey(nodeid_a).?).?.size);
    try testing.expectEqual(@as(u64, 6 << 20), t.lookupShape(DataPlane.shapeProbeKey(nodeid_b).?).?.size);
    // A nodeid outside the mint's space (a virtual control inode) probes nothing.
    try testing.expect(DataPlane.shapeProbeKey(0) == null);
    try testing.expect(DataPlane.shapeProbeKey(std.math.maxInt(u64) - 7) == null);
}

test "sharedProbe declines foreign-slot files so concurrent foreign writers serialize on exclusive op_guard" {
    const gpa = testing.allocator;
    const pl = try gpa.create(DataPlane);
    defer gpa.destroy(pl);
    pl.view = try read_view.Table.init(gpa, 65536, .default);
    defer pl.view.deinit();
    var moves: Atomic(u64) = .init(1);
    pl.view.bindMoves(&moves);
    pl.block_size = 4 << 20;
    pl.passthrough = true;
    pl.claims = null;
    pl.foreign_layout = null;

    const striped = layout.Layout.stripedInline(4 << 20, &.{});
    const rec = try striped.encodeAlloc(gpa);
    defer gpa.free(rec);
    const nodeid: u64 = 4;
    const eff = DataPlane.shapeProbeKey(nodeid).?;
    pl.view.fillHead(eff, .{ .size = 4 << 20, .flags = 0 }, rec, ino_witness.genOf(eff), 1);

    // Local file: sharedProbe admits.
    try testing.expect(pl.sharedProbe(nodeid, 0, 4096) != null);

    // Foreign-slot file: sharedProbe MUST decline (return null).
    const FakeForeign = struct {
        foreign: bool = true,
        target: u64,
        fn lookup(_: *anyopaque, _: Allocator, _: u64) Error!DataPlane.ForeignLayout.Verdict {
            return .local;
        }
        fn mapRecord(_: *anyopaque, _: Allocator, _: u64, _: u32) Error!DataPlane.ForeignLayout.MapVerdict {
            return .local;
        }
        fn isForeign(ctx: *anyopaque, ino: u64) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.foreign and ino == self.target;
        }
    };
    var ff: FakeForeign = .{ .target = eff };
    pl.bindForeignLayout(.{ .ctx = &ff, .lookup = &FakeForeign.lookup, .mapRecord = &FakeForeign.mapRecord, .isForeign = &FakeForeign.isForeign });
    try testing.expect(pl.sharedProbe(nodeid, 0, 4096) == null);
    ff.foreign = false;
    try testing.expect(pl.sharedProbe(nodeid, 0, 4096) != null);
}

// leak67: the cache-path smoke row confirmed `[C2] … leaked` after `rm` on a
// two-volume set. The refill picked the volume again, so key A's open pack sat
// on B (the image transformed for A, landed on B), and fsck's open-pack face,
// looking the block up by its own volume, missed it.
test "a packed promotion's pack opens on the volume the promotion picked: the refill mints on the key's volume, never on a second router pick" {
    const gpa = testing.allocator;
    const chunk: u64 = 4 * derive.MiB;
    const pl = try gpa.create(DataPlane);
    defer gpa.destroy(pl);
    pl.io = testing.io;
    pl.chunk = chunk;
    pl.scope = pack.packScopeKey(0, 0);
    pl.vols = .{};
    // The valve is consulted only on a full volume; neither fills here.
    pl.reclaimer = undefined;
    pl.rt = try router.Router.init(gpa, chunk);
    defer pl.rt.deinit();
    const tags = [2]u64{ 0xA, 0xB };
    var allocs: [2]*block_alloc.BlockAllocator = undefined;
    for (tags, 0..) |t, i| {
        allocs[i] = try block_alloc.BlockAllocator.init(gpa, .{ .vol_tag = t, .vol = @intCast(i), .block_size = chunk, .capacity_bytes = 16 * chunk });
        pl.vols.add(.{ .vol_tag = t, .ordinal = @intCast(i), .alloc = allocs[i], .passthrough = true, .write_cache_volatile = false });
        try pl.rt.addVolume(.{ .id = .{ .tag = t }, .capacity_bytes = 16 * chunk });
    }
    defer for (allocs) |a| a.deinit();
    pl.packer = try pack.Packer.init(gpa, chunk, .{ .enabled = true, .max_slot = chunk / 2 }, pl.packAllocSeam(), pl.dmaSeam(), pl.packReadSeam(), router.MAX_VOLUMES);
    defer pl.packer.?.deinit();
    const packer = &pl.packer.?;
    // Two equal volumes, a round-robin pick: a second pick inside the refill
    // would name the other volume.
    for (0..2) |i| {
        const tag = (try pl.rt.pickVolume()).?;
        const k: pack.PackKey = .{ .vol_tag = tag, .scope = pl.scope };
        const tenant = (try packer.reserve(testing.io, k, 4096)).?;
        try testing.expectEqual(tag, tenant.pack.vol_tag);
        const open = packer.openPack(k).?;
        try testing.expectEqual(tag, open.vol_tag);
        // Tracked on the picked volume: the pack's pin + the tenant's.
        const a = pl.vols.byTag(tag).?.alloc;
        try testing.expectEqual(@as(?u32, 2), a.refcount(a.idxOf(open.base)));
        // The exemption faces match the block by its own volume and base (C8
        // at mount here; fsck's runner and the mover ask the same `isOpenBlock`).
        var on: DataPlane.MountExempt = .{ .plane = pl, .vol_tag = tag };
        const ex = on.exemptions();
        try testing.expect(ex.isOpenPack(ex.ctx, a.idxOf(open.base)));
        if (i == 0) {
            var off: DataPlane.MountExempt = .{ .plane = pl, .vol_tag = if (tag == tags[0]) tags[1] else tags[0] };
            const ex_off = off.exemptions();
            try testing.expect(!ex_off.isOpenPack(ex_off.ctx, a.idxOf(open.base)));
        }
    }
}

test "the unified header table serves staged points under the witness and slot-move law" {
    var t = try read_view.Table.init(testing.allocator, 65536, .default);
    defer t.deinit();
    var moves: Atomic(u64) = .init(1);
    t.bindMoves(&moves);
    const fid: layout.FileId = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const rec = try layout.Layout.staged(16384, fid, null).encodeAlloc(testing.allocator);
    defer testing.allocator.free(rec);
    const ino: u64 = 0x7777_0007;
    try testing.expect(t.lookupHead(ino) == null);
    t.fillHead(ino, .{ .size = 16384, .flags = 0 }, rec, ino_witness.genOf(ino), 1);
    const hit = t.lookupHead(ino).?;
    try testing.expectEqual(@as(u64, 16384), hit.size);
    try testing.expectEqual(layout.Kind.staged, hit.point.?.kind);
    try testing.expectEqualSlices(u8, &fid, &hit.point.?.file_id);
    ino_witness.touch(ino);
    try testing.expect(t.lookupHead(ino) == null);
    t.fillHead(ino, .{ .size = 16384, .flags = 0 }, rec, ino_witness.genOf(ino), 1);
    try testing.expect(t.lookupHead(ino) != null);
    _ = moves.fetchAdd(1, .release);
    try testing.expect(t.lookupHead(ino) == null);
}

test "foldInserts: the inserts fold ascending whatever order the epoch fed them; a replaced binding is displaced, a same-reference re-publish is not" {
    const gpa = testing.allocator;
    const chunk: u64 = 4 << 20;
    const old = [_]layout.MapEntryWire{
        (layout.MapEntry{ .block = 1, .mapping = Mapping.wholeBlock(0x10, 1 * chunk, 1) }).encode(),
        (layout.MapEntry{ .block = 4, .mapping = Mapping.wholeBlock(0x10, 4 * chunk, 1) }).encode(),
    };
    // Fed 9, 4 (same ref), 0, 1 (a new binding): the map must come out 0 1 4 9.
    const inserts = [_]seams.MapInsert{
        .{ .block = 9, .binding = Mapping.wholeBlock(0x10, 9 * chunk, 1) },
        .{ .block = 4, .binding = Mapping.wholeBlock(0x10, 4 * chunk, 1) },
        .{ .block = 0, .binding = Mapping.wholeBlock(0x10, 20 * chunk, 1) },
        .{ .block = 1, .binding = Mapping.wholeBlock(0x10, 21 * chunk, 1) },
    };
    var merged: std.ArrayList(layout.MapEntryWire) = .empty;
    defer merged.deinit(gpa);
    var out: seams.MergeOutcome = .{};
    try DataPlane.foldInserts(gpa, &old, &inserts, chunk, &merged, &out);
    try testing.expectEqual(@as(usize, 4), merged.items.len);
    for (merged.items, [_]u32{ 0, 1, 4, 9 }) |e, want| try testing.expectEqual(want, e.block());
    try testing.expectEqual(@as(u8, 1), out.n_displaced);
    try testing.expectEqual(@as(u64, 1 * chunk), out.displaced[0].offset);
    // The folded map is a legal striped layout (ascending is what publishLayout checks).
    _ = layout.Layout.stripedInline(10 * chunk, merged.items);
}

test "foldInserts displaces at most one binding per insert, so a merge of at most max_displaced inserts (the ONE save's buffer; every other publisher sends one) fills MergeOutcome exactly and never past it; a fold past the bound is loud (layout_map_merge_displaced_overflow), never a silent drop" {
    const gpa = testing.allocator;
    const chunk: u64 = 4 << 20;
    const max = seams.MergeOutcome.max_displaced;
    var old: [max + 1]layout.MapEntryWire = undefined;
    var inserts: [max + 1]seams.MapInsert = undefined;
    for (&old, &inserts, 0..) |*o, *ins, i| {
        const b: u32 = @intCast(i);
        o.* = (layout.MapEntry{ .block = b, .mapping = Mapping.wholeBlock(0x10, b * chunk, 1) }).encode();
        ins.* = .{ .block = b, .binding = Mapping.wholeBlock(0x10, (max + 1 + b) * chunk, 1) };
    }
    const site = "layout_map_merge_displaced_overflow";
    const fired0 = counters.tripwireCount(site);
    {
        var merged: std.ArrayList(layout.MapEntryWire) = .empty;
        defer merged.deinit(gpa);
        var out: seams.MergeOutcome = .{};
        try DataPlane.foldInserts(gpa, old[0..max], inserts[0..max], chunk, &merged, &out);
        try testing.expectEqual(@as(u8, max), out.n_displaced);
        try testing.expectEqual(fired0, counters.tripwireCount(site));
    }
    stats.layout_map_merge_displaced_overflow.resetLogBudgetForTest();
    log.testing.expectErrorLogs(1);
    var merged: std.ArrayList(layout.MapEntryWire) = .empty;
    defer merged.deinit(gpa);
    var out: seams.MergeOutcome = .{};
    try DataPlane.foldInserts(gpa, &old, &inserts, chunk, &merged, &out);
    try log.testing.expectAllFired();
    try testing.expectEqual(fired0 + 1, counters.tripwireCount(site));
}

test "promoteLayoutConflicts: allows matching empty or write-epoch-checked inline/packed promotions and rejects stale epoch, staged, striped, or resized layouts" {
    const fid: layout.FileId = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    const m = Mapping.wholeBlock(0x10, 4 << 20, 1);
    const entry = [_]layout.MapEntryWire{(layout.MapEntry{ .block = 0, .mapping = m }).encode()};
    const empty_striped = layout.Layout.stripedInline(0, &.{});
    const sized_striped = layout.Layout.stripedInline(100, &entry);
    // Null (fresh 0-byte file) or empty inline: 0-byte promotion OK, non-zero conflicts.
    try testing.expect(!DataPlane.promoteLayoutConflicts(null, empty_striped, 0, 1));
    try testing.expect(DataPlane.promoteLayoutConflicts(null, sized_striped, 1, 1));
    const empty_inl = layout.Layout.inlineData(0, &.{});
    try testing.expect(!DataPlane.promoteLayoutConflicts(empty_inl, empty_striped, 0, 1));
    try testing.expect(DataPlane.promoteLayoutConflicts(empty_inl, sized_striped, 1, 1));
    // Non-empty inline or packed: allowed ONLY when write_epoch matches (non-zero);
    // rejects stale epoch (e.g. concurrent size-neutral overwrite/repack) or missing epoch.
    const inl_bytes: [100]u8 = @splat(0xAB);
    const inl = layout.Layout.inlineData(100, &inl_bytes);
    try testing.expect(!DataPlane.promoteLayoutConflicts(inl, sized_striped, 5, 5));
    try testing.expect(DataPlane.promoteLayoutConflicts(inl, sized_striped, 4, 5));
    try testing.expect(DataPlane.promoteLayoutConflicts(inl, sized_striped, 0, 5));
    try testing.expect(DataPlane.promoteLayoutConflicts(inl, empty_striped, 5, 5));
    const pck = layout.Layout.packedTenant(100, fid, Mapping.tenant(0x10, 4 << 20, 0, 100, 1));
    try testing.expect(!DataPlane.promoteLayoutConflicts(pck, sized_striped, 7, 7));
    try testing.expect(DataPlane.promoteLayoutConflicts(pck, sized_striped, 6, 7));
    try testing.expect(DataPlane.promoteLayoutConflicts(pck, sized_striped, 0, 7));
    try testing.expect(DataPlane.promoteLayoutConflicts(pck, empty_striped, 7, 7));
    // Staged (live write-cache resident at holder) or already striped: ALWAYS conflict.
    const stg = layout.Layout.staged(100, fid, null);
    try testing.expect(DataPlane.promoteLayoutConflicts(stg, sized_striped, 7, 7));
    try testing.expect(DataPlane.promoteLayoutConflicts(stg, empty_striped, 7, 7));
    try testing.expect(DataPlane.promoteLayoutConflicts(empty_striped, empty_striped, 7, 7));
    try testing.expect(DataPlane.promoteLayoutConflicts(sized_striped, sized_striped, 7, 7));
}

test "servedMergeBlocks maps SlotBusy and Deferred commits to SlotMoved/Deferred instead of Io tripwire (decision 0003 §CQ)" {
    try testing.expectEqual(DataPlane.MergeLockedError.SlotBusy, DataPlane.classifyMergeCommitError(error.SlotBusy));
    try testing.expectEqual(DataPlane.MergeLockedError.Deferred, DataPlane.classifyMergeCommitError(error.Deferred));
    try testing.expectEqual(DataPlane.MergeLockedError.WriterGuardFenced, DataPlane.classifyMergeCommitError(error.VolumeFailed));
    try testing.expectEqual(DataPlane.MergeLockedError.OutOfMemory, DataPlane.classifyMergeCommitError(error.OutOfMemory));
    try testing.expectEqual(DataPlane.MergeLockedError.Transient, DataPlane.classifyMergeCommitError(error.Io));

    try testing.expectError(error.SlotMoved, DataPlane.mapServedMergeError(error.SlotBusy));
    try testing.expectError(error.Deferred, DataPlane.mapServedMergeError(error.Deferred));
    try testing.expectError(error.Gone, DataPlane.mapServedMergeError(error.NotFound));
    try testing.expectError(error.OutOfMemory, DataPlane.mapServedMergeError(error.OutOfMemory));
    try testing.expectError(error.Io, DataPlane.mapServedMergeError(error.Transient));
    try testing.expectEqual(record_ship.MergeFace.MergeResult.conflict, try DataPlane.mapServedMergeError(error.BlockConflict));
}

test "a slot's custody move over its reference tree: the walk crosses SCAN_PAGE; the grant untracks the slot's own blocks and folds a cross-slot one into its staged token; the return counts them again, whichever of the slot's references its lessee deleted; an in-flight block defers the handover" {
    const smo = @import("../meta/smo.zig");
    const gpa = testing.allocator;
    const chunk: u64 = 4 * derive.MiB;
    const tag: u64 = 0xCAFE_1234;
    const slot: u16 = 7;

    var vol = try smo.TestVolume.init(gpa, .{});
    defer vol.deinit();
    const t = try vol.createTree(.native);

    const pl = try gpa.create(DataPlane);
    defer gpa.destroy(pl);
    pl.gpa = gpa;
    pl.vols = .{};
    pl.cross = .init(gpa);
    defer pl.cross.deinit();
    const alloc = try block_alloc.BlockAllocator.init(gpa, .{ .vol_tag = tag, .vol = 0, .block_size = chunk, .capacity_bytes = 16 * chunk });
    defer alloc.deinit();
    pl.vols.add(.{ .vol_tag = tag, .ordinal = 0, .alloc = alloc, .passthrough = true, .write_cache_volatile = false });

    // Block 1: 520 tenants of this slot (past one SCAN_PAGE of 512); block 4:
    // 3 here, 2 in another slot; block 5 (page 2): 40 here; block 6: one
    // here, one elsewhere.
    const ref_val = (record.BlockRefValue{ .map_blob = false }).encode();
    for (0..7) |_| {
        const m = try alloc.allocateBlock();
        alloc.publishBlock(m.idx);
    }
    const Row = struct { idx: u64, here: u32, count: u32 };
    const rows = [_]Row{ .{ .idx = 1, .here = 520, .count = 520 }, .{ .idx = 4, .here = 3, .count = 5 }, .{ .idx = 5, .here = 40, .count = 40 }, .{ .idx = 6, .here = 1, .count = 2 } };
    for (rows) |r| {
        for (0..r.here) |i| try t.insert(&key.blockRefKey(tag, r.idx, 1000 + i, 0), &ref_val);
        alloc.fsckSetRefcount(r.idx, r.count);
    }

    try testing.expect(!pl.treeHasInflightBlock(t));
    alloc.holdInflight(5);
    try testing.expect(pl.treeHasInflightBlock(t));
    alloc.dropInflight(5);

    try pl.stageTokens(t, slot);
    try testing.expect(pl.cross.has(slot, tag, 4) and pl.cross.has(slot, tag, 6));
    try testing.expect(!pl.cross.has(slot, tag, 1) and !pl.cross.has(slot, tag, 5));
    // Block 5 gains a reference elsewhere between the stage and the grant.
    try testing.expect(alloc.incrementRefcount(5));
    pl.cross.activate(slot, 3);
    pl.departTree(t, slot, 3);
    try testing.expectEqual(@as(?u32, null), alloc.refcount(1));
    try testing.expect(alloc.bitIsSet(1));
    try testing.expectEqual(@as(?u32, 3), alloc.refcount(4));
    try testing.expectEqual(@as(?u32, 2), alloc.refcount(5));
    try testing.expectEqual(@as(?u32, 2), alloc.refcount(6));
    try testing.expectEqual(@as(u32, 1), pl.cross.count(tag, 5));

    // The lessee deleted one of block 4's three and block 6's only one.
    try t.delete(&key.blockRefKey(tag, 4, 1000, 0));
    try t.delete(&key.blockRefKey(tag, 6, 1000, 0));
    pl.arriveTree(t, slot);
    try testing.expectEqual(@as(?u32, null), alloc.refcount(1));
    try testing.expectEqual(@as(?u32, 4), alloc.refcount(4));
    try testing.expectEqual(@as(?u32, 41), alloc.refcount(5));
    try testing.expectEqual(@as(?u32, 1), alloc.refcount(6));
    try testing.expect(!pl.cross.any());
    try testing.expect(pl.cross.takeLate(tag, 6));
}

test "stats JSON names every plane instrument" {
    var buf: [4096]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeStatsJson(&w);
    const s = w.buffered();
    inline for (.{ "\"data_volumes\":", "\"layout_map_merges\":", "\"kvmap_sweep_spawn_refusals\":", "\"held_stores\":", "\"hold_gate_admits\":", "\"prefetch_fibers\":", "\"bindings_freed\":", "\"data_unresolved_volume\":", "\"kvmap_head_put_unlocked\":", "\"release_free_unheld\":", "\"layout_map_merge_displaced_overflow\":" }) |k| {
        try testing.expect(std.mem.indexOf(u8, s, k) != null);
    }
}
