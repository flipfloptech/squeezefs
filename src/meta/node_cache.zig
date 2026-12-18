//! The RAM-authoritative node cache (charter §5.3 "Node cache" and
//! "Writeback", §5.1 "Node", §2 lock order 4b; survey
//! `docs/porting/kv_tree_cache_commit_survey.md` §2.8–§2.9, §3.3, §3.8, §4,
//! §5.4, §7.1; the reference's `node_cache.rs` `NodeDirty`/`CachedNode`/
//! `NodeCache`).
//!
//! - `CachedNode` = an arc-swapped immutable `NodeSnapshot` (readers
//!   latch-free: one `ArcSwap.load`, binary search, slice views) + the dirty
//!   delta under the per-node write lock — lock order 4b, RAM mutation
//!   only, NEVER held across device I/O or a ring-space wait. The lifecycle
//!   word (`node_state_core`) decides every race the lock does not.
//! - `applyLocked` is THE RAM-mutation choke point: the partitioning gate
//!   (reader ⇒ refuse; interior ∧ ¬authority ⇒ refuse; the slot-lease
//!   verdict), `markDirty`, the dirty-floor stamp, the D7.a head
//!   materialization, the inversion guard, the chunk-copy insert into the
//!   persistent overlay run and its one-reference publish.
//! - `freezeLocked` freezes the open delta under the lock into a 4 KiB-padded
//!   bset image whose records join the snapshot's base index incrementally;
//!   `appendFrozen` writes it OUTSIDE the lock through the `NodeLoader`.
//!   Every error after `beginFreeze` restores the word (the W-A law); a
//!   latched word with no frozen delta is healed loud (RES-22).
//! - `NodeCache`: demand paging, single-flight per address with the
//!   pre-read epoch snapshot, positional torn classification through
//!   `node.verifyNodeExtentScreened`, clock eviction with the strong-count
//!   gate and the pinned classes (dirty / serializing by the lifecycle
//!   CAS, interior and roots unconditionally), the per-volume budget
//!   `max(mem_budget/16, 512 MiB)` registered as a sheddable `mem_budget`
//!   component.
//!
//! ## The map
//!
//! A sharded COPY-ON-WRITE map: each shard is an immutable
//! `AutoHashMap(addr → *CachedNode)` behind an `ArcSwap`; a read is one
//! arc-swap load + one hash probe + one retain — latch-free, never behind a
//! writer. Inserts and removals take the shard's `std.Io.Mutex` (the
//! sanctioned metadata-transaction class), clone the shard, mutate the
//! clone and publish it; readers of the previous shard keep every node it
//! named alive by refcount. Why not a mutex-guarded map: the traversal takes
//! one hit per tree level per op and the charter's law is latch-free hot
//! paths. Why not one COW map: the clone is O(shard) per publish and a
//! publish happens per miss; the shard count is derived from the budget so
//! a shard rewrite stays a ~64-pointer copy against a ~100 µs device read.
//!
//! Byte images travel through a `NodeLoader` the device binding implements;
//! `RamLoader` is the in-RAM volume the contracts run over.

const std = @import("std");
const clock = @import("../core/clock.zig");
const counters = @import("../core/counters.zig");
const log = @import("../core/log.zig");
const derive = @import("../core/derive.zig");
const knobs = @import("../core/knobs.zig");
const mem_budget = @import("../mem/budget.zig");
const key = @import("key.zig");
const rec = @import("record.zig");
const bset = @import("bset.zig");
const node = @import("node.zig");
const node_state_core = @import("node_state_core.zig");
const epoch_core = @import("epoch_core.zig");
const journal_core = @import("journal_core.zig");
const alloc_ext = @import("alloc_ext.zig");
const snapshot = @import("node_snapshot.zig");
const ino_witness = @import("ino_witness.zig");
const arc_swap = @import("../sync/arc_swap.zig");
const sync = @import("../sync/sync.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const MiB = derive.MiB;

pub const Arc = arc_swap.Arc;
pub const ArcSwap = arc_swap.ArcSwap;
pub const Bytes = snapshot.Bytes;
pub const SharedBuf = snapshot.SharedBuf;
pub const OwnedRec = snapshot.OwnedRec;
pub const Head = snapshot.Head;
pub const NodeSnapshot = snapshot.NodeSnapshot;
pub const RecordIndex = snapshot.RecordIndex;
pub const Run = snapshot.Run;
pub const NodeState = node_state_core.NodeState;
pub const NodeLayout = node.NodeLayout;
pub const SeqSpan = journal_core.SeqSpan;
pub const ForestSlot = key.ForestSlot;
pub const RecordRef = rec.RecordRef;
pub const RecordKind = rec.RecordKind;

/// Test seams. Default-inert.
pub const test_seams = struct {
    /// When set, a FUSE getxattr evicts every clean unpinned node first so
    /// the xattr read must go to the device (F7a's drain barrier).
    pub var evict_clean_before_getxattr: std.atomic.Value(bool) = .init(false);
};

// ---------------------------------------------------------------------------
// Constants and derivations, each with its WHY.
// ---------------------------------------------------------------------------

/// The shipped node-cache budget: since the derivation sweep the FLOOR of
/// the derived default `max(mem_budget/16, 512 MiB)` — never regress below
/// what every box ran (charter §1.5 "Floors are legitimate only as ...
/// never regress below what shipped"). ~2,048 nodes at 256 KiB ≈ 4–8 M hot
/// records.
pub const DEFAULT_CACHE_BUDGET_BYTES: u64 = 512 * MiB;
/// The budget's share of the R5 memory budget: 1/16, one of the fixed
/// shares the sweep partitioned the budget into (the transport and IPC
/// caps take 1/8 each).
pub const CACHE_BUDGET_SHARE_DIVISOR: u64 = 16;
/// Writeback threshold: freeze/append once a node's open delta exceeds a
/// bset worth — one 4 KiB append page (§4.6 pt 1).
pub const DEFAULT_WRITEBACK_DELTA_BYTES: usize = bset.NODE_PAGE;
/// The `mem_budget` component floor the reference registers for
/// `kv_node_cache` (its production registry row: 64 MiB, weight 1): the
/// working set below which a shed would only reload-thrash.
pub const KV_NODE_CACHE_FLOOR_BYTES: u64 = 64 * MiB;
/// Weight 1: the cache sheds in proportion with the other RAM-authoritative
/// tables, never ahead of the data tiers (weights 2–4).
pub const KV_NODE_CACHE_SHED_WEIGHT: u64 = 1;
/// Concurrent cold loads a cache serves at once: one leader per missing
/// address, bounded by the threads that can issue a miss; `4 ×` the
/// sharded-counter stripe cap covers 4 outstanding loads per stripe thread.
/// A full table is a counted refusal (`error.FlightTableFull`) — the
/// caller's retry class, never an allocation.
pub const MAX_INFLIGHT_LOADS: usize = 4 * counters.max_stripes;
/// Nodes per map shard the shard count targets: a shard rewrite (one clone
/// + ≤ 64 retains ≈ 1 KiB) stays negligible against the ~100 µs device
/// read every publish follows.
pub const SHARD_TARGET_NODES: u64 = 64;
/// Shard-count floor: parallel loaders on a small cache rarely serialize on
/// one shard mutex.
pub const SHARD_COUNT_FLOOR: u64 = 16;
/// Shard-count cap: 4,096 slots ≈ 16 KiB of slots at the largest budgets.
pub const SHARD_COUNT_CAP: u64 = 4096;

/// `clamp(next_pow2(ceil(budget_nodes / 64)), 16, 4096)`.
pub fn shardCount(budget_nodes: u64) usize {
    return @intCast(derive.clamp(derive.nextPow2(derive.ceilDiv(@max(budget_nodes, 1), SHARD_TARGET_NODES)), SHARD_COUNT_FLOOR, SHARD_COUNT_CAP));
}

/// `SQUEEZEFS_META_NODE_CACHE_MB` (MiB, verbatim) > `_PCT` (percent of the
/// R5 budget) > `max(budget/16, 512 MiB)`. Pure; never refuses (the knob
/// gate already did).
pub fn resolveNodeCacheBudget(budget_bytes: u64, mb: ?u64, pct: ?u64) u64 {
    if (mb) |m| return m *| MiB;
    if (pct) |p| return @intCast(@as(u128, budget_bytes) * p / 100);
    return @max(budget_bytes / CACHE_BUDGET_SHARE_DIVISOR, DEFAULT_CACHE_BUDGET_BYTES);
}

/// The registry face of `resolveNodeCacheBudget`.
pub fn nodeCacheBudgetFromEnv(env: *const std.process.Environ.Map, budget_bytes: u64) u64 {
    return resolveNodeCacheBudget(
        budget_bytes,
        knobs.optIntKnob("SQUEEZEFS_META_NODE_CACHE_MB", u64, env),
        knobs.optIntKnob("SQUEEZEFS_META_NODE_CACHE_PCT", u64, env),
    );
}

// ---------------------------------------------------------------------------
// Observability (survey §5.4 names).
// ---------------------------------------------------------------------------

pub const stats = struct {
    pub var meta_kv_node_cache_hits: counters.ShardedCounter = .{};
    pub var meta_kv_node_cache_misses: counters.ShardedCounter = .{};
    pub var meta_kv_node_cache_evictions: counters.ShardedCounter = .{};
    /// Extent reads issued (misses plus reader re-reads).
    pub var meta_kv_node_cache_loads: counters.ShardedCounter = .{};
    /// Overlay records shadowed at freeze (designed high under same-key storms).
    pub var meta_kv_node_freeze_shadow_dropped: counters.ShardedCounter = .{};
    /// A flush appended a parked frozen delta and KEPT the open records' floor.
    pub var meta_kv_flush_floor_kept: counters.ShardedCounter = .{};
    /// `meta_kv_apply_base_above` / `_between`: a Δ's apply met the base
    /// out of the overlay's order — a base record at or above the Δ's seq
    /// stayed out of its fold-below, or one between the Δ and the overlay
    /// record below it refused that record's head as the fold's start
    /// (decision 0003 §AW.4: an earlier window's record applied after a
    /// later window's was frozen).
    pub var meta_kv_apply_base_above: counters.ShardedCounter = .{};
    pub var meta_kv_apply_base_between: counters.ShardedCounter = .{};
    /// `meta_kv_freeze_locked_ns`: a leaf's freeze under its write lock —
    /// the flatten, the shadow fold, the frame encode and the base index's
    /// incremental extension (decision 0003 §BE: the committers' wait).
    pub var meta_kv_freeze_locked_ns: counters.ShardedLatencyHistogram = .{};
    /// Reader-side: stale-stamped hits refused / mappings dropped / re-reads.
    pub var meta_kv_revalidate_stale_serves: counters.ShardedCounter = .{};
    pub var meta_kv_revalidate_nodes_dropped: counters.ShardedCounter = .{};
    pub var meta_kv_reader_load_retries: counters.ShardedCounter = .{};
    /// Block-map (kind-7) leaves demand-paged off the device — the cold map
    /// amplification is `leaf_reads × node_size`; each enters on probation.
    pub var meta_kv_block_map_leaf_reads: counters.ShardedCounter = .{};
};

/// An armed reader mount tried to mutate a node.
pub var partition_refusals: counters.Tripwire = .init("meta_kv_node_partition_refusals");
/// A node of a slot this mount does not lease (the symmetric plane's
/// lease gate).
pub var leaf_lease_refusals: counters.Tripwire = .init("meta_kv_leaf_lease_refusals");
/// FREEZING latched with no frozen delta — a third unknown window (RES-22).
pub var freeze_latched_recovered: counters.Tripwire = .init("kv_freeze_latched_recovered");
/// The frame encoder refused a frozen overlay (not `(key, seq)` ascending,
/// or empty): a writer defect surfaced typed at the freeze.
pub var freeze_order_refusals: counters.Tripwire = .init("kv_freeze_order_refusals");
/// A revalidation drop pass met un-durable RAM records: revalidation was
/// armed on a mount that writes.
pub var revalidate_dirty_skips: counters.Tripwire = .init("meta_kv_revalidate_dirty_skips");

/// Test seam: how many `freezeLocked` serializations to FAIL right after
/// `beginFreeze` succeeds — the W-A window. Each engaged freeze decrements
/// it. One monotonic load per freeze when unarmed.
pub var test_freeze_encode_fail: std.atomic.Value(u64) = .init(0);

// ---------------------------------------------------------------------------
// The loader: byte images in and out.
// ---------------------------------------------------------------------------

pub const LoaderError = error{ Io, Held };

/// The device binding: one extent read, one tail-page append, one whole
/// fresh-image write. All are synchronous from the caller's view (the
/// binding parks the task in its own ring).
pub const NodeLoader = struct {
    ctx: *anyopaque,
    /// Fill `buf` (`node_size` bytes, `NODE_PAGE`-aligned) from `addr`.
    readExtent: *const fn (ctx: *anyopaque, addr: u64, buf: []u8) LoaderError!void,
    /// Write `bytes` (a 4 KiB-padded frame) at `addr + off`.
    appendBset: *const fn (ctx: *anyopaque, addr: u64, off: usize, bytes: []const u8) LoaderError!void,
    /// Land a fresh node image (`node.WrittenNode.image`: header page ‖
    /// base frame) whole at `addr` — an SMO successor, a tree's first root.
    /// Always a FRESH extent (CoW law §5.1), never an in-place rewrite of
    /// a mapped one; the SMO task is its only caller.
    writeImage: *const fn (ctx: *anyopaque, addr: u64, bytes: []const u8) LoaderError!void,
};

/// An in-RAM volume: the contracts' device.
pub const RamLoader = struct {
    bytes: []u8,
    reads: std.atomic.Value(u64) = .init(0),
    appends: std.atomic.Value(u64) = .init(0),
    /// Fresh node images landed through `writeImage`.
    images: std.atomic.Value(u64) = .init(0),
    /// Test seam: every append fails `error.Io`.
    fail_appends: std.atomic.Value(bool) = .init(false),
    /// Test seam: every image and append is acknowledged and discarded
    /// (dm-flakey `drop_writes`, the cut xfstests stages under a live
    /// mount); reads serve what the volume held.
    drop_writes: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: Allocator, len: usize) Allocator.Error!RamLoader {
        const b = try gpa.alloc(u8, len);
        @memset(b, 0);
        return .{ .bytes = b };
    }

    pub fn deinit(self: *RamLoader, gpa: Allocator) void {
        gpa.free(self.bytes);
        self.* = undefined;
    }

    pub fn loader(self: *RamLoader) NodeLoader {
        return .{ .ctx = self, .readExtent = readExtent, .appendBset = appendBset, .writeImage = writeImage };
    }

    fn writeImage(ctx: *anyopaque, addr: u64, bytes: []const u8) LoaderError!void {
        const self: *RamLoader = @ptrCast(@alignCast(ctx));
        _ = self.images.fetchAdd(1, .monotonic);
        if (self.drop_writes.load(.monotonic)) return;
        self.write(addr, bytes);
    }

    fn readExtent(ctx: *anyopaque, addr: u64, buf: []u8) LoaderError!void {
        const self: *RamLoader = @ptrCast(@alignCast(ctx));
        _ = self.reads.fetchAdd(1, .monotonic);
        @memcpy(buf, self.bytes[@intCast(addr)..][0..buf.len]);
    }

    fn appendBset(ctx: *anyopaque, addr: u64, off: usize, bytes: []const u8) LoaderError!void {
        const self: *RamLoader = @ptrCast(@alignCast(ctx));
        if (self.fail_appends.load(.monotonic)) return error.Io;
        _ = self.appends.fetchAdd(1, .monotonic);
        if (self.drop_writes.load(.monotonic)) return;
        self.write(addr + off, bytes);
    }

    /// Land an image (a `node.writeNode` output, a hand-made frame).
    pub fn write(self: *RamLoader, offset: u64, data: []const u8) void {
        @memcpy(self.bytes[@intCast(offset)..][0..data.len], data);
    }
};

// ---------------------------------------------------------------------------
// The slot-lease gate (the symmetric plane's third gate state) — a hook
// the lease plane installs; unarmed on every flat volume.
// ---------------------------------------------------------------------------

pub const LeaseVerdict = enum { unarmed, allowed, not_leased, releasing };

pub const LeaseGate = struct {
    ctx: ?*anyopaque,
    /// `(slot, structural)`: the commit verdict, or the structural one for
    /// the SMO task's own moves.
    verdict: *const fn (ctx: ?*anyopaque, slot: ForestSlot, structural: bool) LeaseVerdict,

    pub const unarmed: LeaseGate = .{ .ctx = null, .verdict = alwaysUnarmed };

    fn alwaysUnarmed(_: ?*anyopaque, _: ForestSlot, _: bool) LeaseVerdict {
        return .unarmed;
    }
};

// ---------------------------------------------------------------------------
// The frame seam (charter §5.5 "Fencing"): BOTH halves of the detection-
// grade frame screen from ONE source the slot plane installs at its prime
// — the screen a slot-tree load applies (rules 1–4 over the slot's lease
// generation, lessee, recorded tail and the Recovering suspension) and the
// stamp `(appender_id, g)` every frame a slot-tree node writes carries.
// Absent (a flat volume, the contracts): every load is rule 3 alone and
// every frame the structural `(0, 0)`.
// ---------------------------------------------------------------------------

pub const FrameSeam = struct {
    ctx: *anyopaque,
    /// The screen for a leaf of `slot` at `addr` (null = no lease plane
    /// for the slot: rule 3 alone).
    screenFor: *const fn (ctx: *anyopaque, slot: ForestSlot, addr: u64) ?node.FrameScreen,
    /// The stamp the next frame on a node of `slot` carries.
    stampFor: *const fn (ctx: *anyopaque, slot: ForestSlot) node.FrameStamp,
};

/// A callback with context (the checkpoint kick the budget shed drives).
pub const Hook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque) void,
};

/// The seq every record below which is applied (the mount's ring's
/// `InflightRegistry.appliedBelowSeq`): a freeze cut records it for the
/// compaction that folds the cut (`record.compactFold`'s retention rule).
pub const ApplyFloor = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque) u64,
};

/// Placement + policy for one volume's node cache.
pub const Config = struct {
    layout: NodeLayout,
    /// Byte offset of heap extent 0.
    heap_base: u64,
    /// Cache budget in bytes; each cached node charges one extent plus its
    /// overlay, heads, memo and base-index bytes.
    budget_bytes: u64,
    /// Open-delta size that triggers a writeback enqueue.
    writeback_delta_bytes: usize = DEFAULT_WRITEBACK_DELTA_BYTES,
};

/// The unstamped forest slot (a flat volume's every node).
pub const no_forest_slot: u32 = std.math.maxInt(u32);
/// `dirty_floor` of a node holding no un-durable record.
pub const no_floor: u64 = std.math.maxInt(u64);

// ---------------------------------------------------------------------------
// Errors.
// ---------------------------------------------------------------------------

/// The choke point's typed refusals.
pub const ApplyError = error{
    /// This mount armed reader revalidation and may not write the volume
    /// it is reading.
    ReaderMayNotMutate,
    /// A node of a slot this mount does not lease (or mid-handover).
    LeafLeaseRefused,
    /// The node was superseded first: nothing accepted, re-resolve.
    Superseded,
    OutOfMemory,
};

/// `freezeLocked`'s classes: the three protocol refusals (typed apart from
/// corruption — the 2026-08-19 field hunt chased phantom device corruption
/// on a refusal text), the seam, and the encoder's.
pub const FreezeError = error{
    FreezeRefusedNotDirty,
    FreezeRefusedAlreadyFreezing,
    FreezeRefusedSuperseded,
    InjectedFreezeFailure,
    ValueTooLarge,
    Corrupt,
    OutOfMemory,
};

pub const LoadError = node.Error || LoaderError || error{ FlightTableFull, Canceled, WouldBlock };

/// The calling thread reads TRY-ONLY (decision 0003 §AB.1): a node the cache
/// does not hold is `error.WouldBlock`, never a demand page — set by the
/// FUSE drain worker around a `probe_meta` resolution, which must not touch
/// a device (the READ dispatch law's arm (a) for the metadata reads).
pub threadlocal var try_only: bool = false;
/// `getChild`: the pointer's `child_node_seq` does not match the loaded
/// image — a concurrent SMO; reload the parent and retry (bounded).
pub const ChildError = LoadError || error{ ReloadParent, RetiredExtent };
pub const AppendError = node.Error || LoaderError;

/// `CachedNode.flushFreezeLocked`'s answer.
pub const FlushFreeze = struct { floor: u64, frozen: bool };

/// Traversal restarts are bounded by `node.RETRY_BUDGET`; exhaustion is a
/// routing bug, surfaced typed.
pub const RetryBudget = struct {
    left: u32 = node.RETRY_BUDGET,

    pub fn spend(self: *RetryBudget) error{RetryBudgetExhausted}!void {
        if (self.left == 0) return error.RetryBudgetExhausted;
        self.left -= 1;
    }
};

// ---------------------------------------------------------------------------
// The dirty half.
// ---------------------------------------------------------------------------

/// A frozen-but-unwritten delta: the records (the append / compact input)
/// whose bset image is already merged into the snapshot base.
pub const FrozenDelta = struct {
    records: []rec.Record,
    /// Max record seq — the bset `journal_seq_horizon`.
    horizon: u64,
    /// Encoded padded frame length (the fit check before the append).
    frame_len: usize,

    pub fn deinit(self: *FrozenDelta, gpa: Allocator) void {
        rec.deinitRecords(gpa, self.records);
        gpa.free(self.records);
        self.* = undefined;
    }

    /// Encoded bytes of the records.
    pub fn bytes(self: *const FrozenDelta) usize {
        var n: usize = 0;
        for (self.records) |*r| n += r.ref().encodedLen();
        return n;
    }

    pub fn refs(self: *const FrozenDelta, gpa: Allocator) Allocator.Error![]RecordRef {
        const out = try gpa.alloc(RecordRef, self.records.len);
        for (self.records, out) |*r, *o| o.* = r.ref();
        return out;
    }
};

/// The mutable half of a node, guarded by the per-node write lock (RAM
/// mutation only — the append runs outside, on the serialized
/// writeback/SMO task).
pub const NodeDirty = struct {
    /// Open-delta records, `(key asc, seq asc)` — the AUTHORITATIVE merged
    /// view (freeze, SMO take-over and rollback operate on it), an
    /// immutable run every published snapshot shares by reference: an
    /// apply derives the next (`snapshot.RunEdit`) and swaps it here.
    overlay: *Arc(Run),
    /// Encoded size of `overlay` (writeback threshold input).
    overlay_bytes: usize = 0,
    /// Bytes of materialized heads riding `overlay` records.
    head_bytes: usize = 0,
    frozen: ?FrozenDelta = null,
    /// Node-relative offset of the unwritten tail (advances per append).
    tail_offset: usize,
    /// What this open delta currently charges the budget gauge
    /// (`overlay_bytes + head_bytes` as of the last `resyncCharge`).
    charged: u64 = 0,
    charge: *counters.Gauge,
    /// §4.7 heap admission: extents PROMISED to the SMO this node's pending
    /// bytes will need at the flush (0 = they append in place). Granted
    /// under the node write lock by the commit pass; consumed by the SMO
    /// that replaces the node (`takeOverlay`) or released when an in-place
    /// append leaves the remainder fitting; released on deinit so a dying
    /// object never strands ledger budget.
    promised: u64 = 0,
    /// The fold estimate `promised` was computed for, and the bytes admitted
    /// since — the cheap re-check below the layout's growth window.
    promise_basis: usize = 0,
    promise_added: usize = 0,
    /// The volume's ledger (`NodeCache.heap_promised`); every move mirrors
    /// into the process-wide `alloc_ext.meta_kv_heap_promised` so the
    /// conveyor's `heap_law.HeapLedger` adds and the SMO task's releases
    /// here read as one population.
    heap_promised: *counters.Gauge,

    pub fn overlayBytes(self: *const NodeDirty) usize {
        return self.overlay_bytes;
    }

    pub fn overlayLen(self: *const NodeDirty) usize {
        return self.overlay.value.len;
    }

    /// The not-yet-durable floor of the records still in the OPEN delta —
    /// `min(entry_floor, seq)` over them — null when empty. The flush step
    /// keeps this on the node when it appends a pre-existing frozen delta
    /// the open records are not part of.
    pub fn overlayFloor(self: *const NodeDirty) ?u64 {
        var floor: ?u64 = null;
        for (self.overlay.value.slots) |s| {
            for (s.chunk.value.recs.items) |r| {
                const f = @min(r.entry_floor, r.seq);
                floor = if (floor) |x| @min(x, f) else f;
            }
        }
        return floor;
    }

    pub fn hasFrozen(self: *const NodeDirty) bool {
        return self.frozen != null;
    }

    /// The frozen-but-unwritten records (the SMO's `extra` fold input);
    /// empty when no freeze is outstanding.
    pub fn frozenRecords(self: *const NodeDirty) []const rec.Record {
        return if (self.frozen) |*f| f.records else &.{};
    }

    pub fn tailOffset(self: *const NodeDirty) usize {
        return self.tail_offset;
    }

    /// Where the log would end after appending everything pending plus
    /// `extra_bytes` more encoded record bytes: the in-flight frozen frame
    /// and one append frame over the open delta + extra. `> node_size` ⇒
    /// the flush needs an SMO (conservative — two frame headers where one
    /// flush might merge them).
    pub fn projectedLogEnd(self: *const NodeDirty, layout: NodeLayout, extra_bytes: usize) usize {
        const frozen: usize = if (self.frozen) |*f| f.frame_len else 0;
        return self.tail_offset + frozen + layout.appendFrameLen(self.overlay_bytes + extra_bytes);
    }

    /// Encoded bytes of the frozen delta awaiting its append (0 = none).
    pub fn frozenBytes(self: *const NodeDirty) usize {
        return if (self.frozen) |*f| f.bytes() else 0;
    }

    pub fn promisedExtents(self: *const NodeDirty) u64 {
        return self.promised;
    }

    pub fn promiseBasis(self: *const NodeDirty) usize {
        return self.promise_basis;
    }

    pub fn promiseAdded(self: *const NodeDirty) usize {
        return self.promise_added;
    }

    /// A member admitted under the existing promise (inside the growth
    /// window): count its bytes toward the next re-walk.
    pub fn notePromiseGrowth(self: *NodeDirty, bytes: usize) void {
        self.promise_added += bytes;
    }

    /// Re-base the promise on a fresh exact walk without changing it.
    pub fn setPromiseBasis(self: *NodeDirty, basis: usize) void {
        self.promise_basis = basis;
        self.promise_added = 0;
    }

    /// Promise `extents` more to this node's next SMO, computed for a fold
    /// of `basis` bytes — the caller checked the budget against the ledger
    /// under this node's write lock.
    pub fn promise(self: *NodeDirty, extents: u64, basis: usize) void {
        self.promised += extents;
        self.promise_basis = basis;
        self.promise_added = 0;
        self.heap_promised.add(extents);
        alloc_ext.meta_kv_heap_promised.add(extents);
    }

    /// Return `extents` of a promise made for a member that was then
    /// REFUSED: the member's records never land, so the SMO they projected
    /// is not owed (a promise left on a node with nothing pending stands as
    /// a permanent claimable deficit). A promise back at 0 clears its basis.
    pub fn retractPromise(self: *NodeDirty, extents: u64) void {
        const take = @min(extents, self.promised);
        self.promised -= take;
        self.heap_promised.sub(take);
        alloc_ext.meta_kv_heap_promised.sub(take);
        if (self.promised == 0) {
            self.promise_basis = 0;
            self.promise_added = 0;
        }
    }

    /// Undo `notePromiseGrowth` for a refused member's bytes.
    pub fn retractPromiseGrowth(self: *NodeDirty, bytes: usize) void {
        self.promise_added -|= bytes;
    }

    /// Return this node's promise to the ledger (the SMO consumed it, or the
    /// pending bytes fit in place after an append).
    pub fn releasePromise(self: *NodeDirty) void {
        if (self.promised > 0) {
            self.heap_promised.sub(self.promised);
            alloc_ext.meta_kv_heap_promised.sub(self.promised);
            self.promised = 0;
        }
        self.promise_basis = 0;
        self.promise_added = 0;
    }

    /// Take the open delta (the "delta that accumulated during the build")
    /// — SMO-only, under the write lock; the records move into the
    /// successors' open deltas (heads ride along — the successor base folds
    /// identically for every moved key). The charge moves with them;
    /// published snapshots keep serving the pre-swap view. Caller owns the
    /// returned slice (`gpa.free` after moving its elements).
    pub fn takeOverlay(self: *NodeDirty, gpa: Allocator) Allocator.Error![]OwnedRec {
        const fresh = try Arc(Run).create(gpa, Run.empty);
        errdefer fresh.release();
        const out = try self.overlay.value.flatten(gpa);
        self.overlay_bytes = 0;
        self.head_bytes = 0;
        self.swapOverlay(fresh);
        self.resyncCharge();
        // The SMO taking the delta is the one the promise was for: its
        // claims already drew the budget the promise held.
        self.releasePromise();
        return out;
    }

    /// Install the next run (takes the reference); the published snapshots
    /// keep theirs.
    fn swapOverlay(self: *NodeDirty, next: *Arc(Run)) void {
        self.overlay.release();
        self.overlay = next;
    }

    /// Bring the budget gauge in line with this open delta's bytes
    /// (`overlay + heads`). Called at the end of every locked mutation;
    /// deinit subtracts the residue exactly.
    fn resyncCharge(self: *NodeDirty) void {
        const new: u64 = self.overlay_bytes + self.head_bytes;
        if (new > self.charged) self.charge.add(new - self.charged) else if (new < self.charged) self.charge.sub(self.charged - new);
        self.charged = new;
    }

    pub fn deinit(self: *NodeDirty, gpa: Allocator) void {
        self.overlay.release();
        if (self.frozen) |*f| f.deinit(gpa);
        // The accounting is deinit-owned: whatever this open delta still
        // charges leaves the gauge with it.
        if (self.charged > 0) self.charge.sub(self.charged);
        self.releasePromise();
        self.* = undefined;
    }
};

// ---------------------------------------------------------------------------
// The cached node.
// ---------------------------------------------------------------------------

pub const CachedNode = struct {
    cache: *NodeCache,
    /// References held: the map's shard snapshots plus every caller that
    /// resolved it. The eviction sweep reclaims only what dropping the map
    /// reference would free.
    refs: std.atomic.Value(u32),
    /// The revalidation epoch this object was LOADED under, stamped from
    /// the pre-device-read snapshot by `publishStamped`; `unarmed_epoch`
    /// on every write mount, which is what makes the hit-path compare free.
    epoch_stamp: std.atomic.Value(u64),
    addr: u64,
    node_seq: u64,
    tree_id: u8,
    level: u8,
    min_key: []u8,
    max_key: []u8,
    state: NodeState,
    snapshot: ArcSwap(NodeSnapshot),
    /// The 4b leaf write lock (interior locks belong to the serialized
    /// SMO task).
    lock: sync.RwLock,
    dirty: NodeDirty,
    /// Clock second-chance bit (set on access).
    ref_bit: std.atomic.Value(bool),
    /// Interior nodes and tree roots never evict.
    pinned: std.atomic.Value(bool),
    /// §4.6 pt 2 `oldest_dirty_seq`: the smallest entry-start floor applied
    /// to this node that is not yet in a durable-covered bset (`no_floor`
    /// = none). The checkpoint task swaps it out per flush pass and restores
    /// it if the pass fails; the tail rule takes the min over these.
    dirty_floor: std.atomic.Value(u64),
    /// The slot tree this node belongs to on a forest volume (RAM-only).
    forest_slot: std.atomic.Value(u32),
    /// The maintenance queue's coalescing word (`tree.KvTree.enqueueMaintenance`):
    /// set by the threshold crossing that queued this address, so every
    /// later crossing while it stands is the SAME request; cleared by the
    /// drain at the pop, BEFORE it takes the node's lock, so a crossing the
    /// drain's freeze does not see queues the node again
    /// (`tree.MaintenanceCoalesceModel`).
    maintenance_queued: std.atomic.Value(bool),
    /// `clock.monotonicNs()` of the crossing that queued the node (0 =
    /// none): the freeze that takes it records `meta_kv_threshold_to_freeze`.
    maintenance_queued_ns: std.atomic.Value(u64),
    /// The cache's apply floor at the latest freeze CUT (a new frozen delta
    /// or a forced freeze), written under the node write lock: every record
    /// a compaction of the cut folds was applied by then, and a straggler
    /// still to land on it is at or past this seq.
    cut_floor: std.atomic.Value(u64),

    /// Build from a verified extent (`loaded` borrows `buf`; both are
    /// consumed). Born clean with one reference, the caller's.
    pub fn fromLoaded(cache: *NodeCache, loaded: node.LoadedNode, buf: *SharedBuf, pinned: bool) Allocator.Error!*CachedNode {
        const gpa = cache.gpa;
        var ld = loaded;
        defer ld.deinit(gpa);
        errdefer buf.release();
        const sources = try gpa.alloc(Bytes, ld.bset_ranges.len);
        var made: usize = 0;
        var sources_ours = true;
        errdefer if (sources_ours) {
            for (sources[0..made]) |s| s.deinit();
            gpa.free(sources);
        };
        for (ld.bset_ranges, 0..) |r, i| {
            sources[i] = .{ .buf = buf.retain(), .off = @intCast(r.start), .len = @intCast(r.end - r.start) };
            made += 1;
        }
        // The index owns the sources from here (on every outcome).
        sources_ours = false;
        const index = RecordIndex.build(gpa, sources, &cache.cached_bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // The ranges were verified by the load walk; our own count is bounded.
            error.Corrupt, error.ChecksumMismatch, error.TooManySources => unreachable,
        };
        const base = Arc(RecordIndex).create(gpa, index) catch |e| {
            var idx = index;
            idx.deinit(gpa);
            return e;
        };
        errdefer base.release();
        const overlay = try Arc(Run).create(gpa, Run.empty);
        errdefer overlay.release();
        const snap = try Arc(NodeSnapshot).create(gpa, NodeSnapshot.init(base, overlay, &cache.cached_bytes));
        errdefer snap.release();
        const min_key = try gpa.dupe(u8, ld.header.min_key);
        errdefer gpa.free(min_key);
        const max_key = try gpa.dupe(u8, ld.header.max_key);
        errdefer gpa.free(max_key);
        // The dirty half shares the empty run with the first snapshot.
        const dirty_overlay = overlay.retain();
        errdefer dirty_overlay.release();
        const self = try gpa.create(CachedNode);
        self.* = .{
            .cache = cache,
            .refs = .init(1),
            .epoch_stamp = .init(epoch_core.unarmed_epoch),
            .addr = ld.header.node_addr,
            .node_seq = ld.header.node_seq,
            .tree_id = ld.header.tree_id,
            .level = ld.header.level,
            .min_key = min_key,
            .max_key = max_key,
            .state = .clean,
            .snapshot = .init(snap),
            .lock = .init,
            .dirty = .{
                .overlay = dirty_overlay,
                .tail_offset = ld.tail_offset,
                .charge = &cache.cached_bytes,
                .heap_promised = &cache.heap_promised,
            },
            .ref_bit = .init(true),
            .pinned = .init(pinned),
            .dirty_floor = .init(no_floor),
            .forest_slot = .init(no_forest_slot),
            .maintenance_queued = .init(false),
            .maintenance_queued_ns = .init(0),
            .cut_floor = .init(rec.FOLD_ALL),
        };
        if (pinned) cache.pinned_nodes.add(1);
        // The extent buffer's own reference: the sources hold theirs.
        buf.release();
        return self;
    }

    pub fn retain(self: *CachedNode) *CachedNode {
        _ = self.refs.fetchAdd(1, .monotonic);
        return self;
    }

    /// acq_rel: the last release sees every holder's accesses before the
    /// object is torn down.
    pub fn release(self: *CachedNode) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = self.cache.gpa;
        if (self.pinned.load(.monotonic)) self.cache.pinned_nodes.sub(1);
        self.snapshot.deinit();
        self.dirty.deinit(gpa);
        gpa.free(self.min_key);
        gpa.free(self.max_key);
        gpa.destroy(self);
    }

    pub fn refCount(self: *const CachedNode) u32 {
        return self.refs.load(.monotonic);
    }

    /// Latch-free read entry: the current immutable snapshot (a reference
    /// the caller releases).
    pub fn snapshotLoad(self: *CachedNode) *Arc(NodeSnapshot) {
        return self.snapshot.load();
    }

    // ---- the 4b lock faces (RAM-only critical sections) ----

    /// The write lock; committers are never cancelled.
    pub fn lockWrite(self: *CachedNode, io: Io) *NodeDirty {
        self.lock.lockUncancelable(io);
        return &self.dirty;
    }

    pub fn unlockWrite(self: *CachedNode, io: Io) void {
        self.lock.unlock(io);
    }

    pub fn lockRead(self: *CachedNode, io: Io) *const NodeDirty {
        self.lock.lockSharedUncancelable(io);
        return &self.dirty;
    }

    pub fn unlockRead(self: *CachedNode, io: Io) void {
        self.lock.unlockShared(io);
    }

    pub fn tryLockRead(self: *CachedNode, io: Io) ?*const NodeDirty {
        if (!self.lock.tryLockShared(io)) return null;
        return &self.dirty;
    }

    // ---- identity / bits ----

    /// Pin (tree roots after the tree open; interior nodes at load).
    pub fn pin(self: *CachedNode) void {
        // acq_rel swap paired with `isPinned`'s acquire load.
        if (!self.pinned.swap(true, .acq_rel)) self.cache.pinned_nodes.add(1);
    }

    pub fn isPinned(self: *const CachedNode) bool {
        return self.pinned.load(.acquire);
    }

    /// The pusher's half of the maintenance queue's coalescing protocol:
    /// true when THIS crossing queues the node (the caller pushes its
    /// address and stamps the crossing), false when an entry already
    /// stands for it. acq_rel pairs with `maintenanceDequeued`'s release.
    pub fn claimMaintenanceQueue(self: *CachedNode) bool {
        if (self.maintenance_queued.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return false;
        self.maintenance_queued_ns.store(clock.monotonicNs(), .monotonic);
        return true;
    }

    /// A push the queue refused: the word goes back so the next crossing
    /// tries again.
    pub fn abandonMaintenanceClaim(self: *CachedNode) void {
        self.maintenance_queued_ns.store(0, .monotonic);
        self.maintenance_queued.store(false, .release);
    }

    /// The drain's half: the popped node's word is cleared BEFORE the drain
    /// takes the node's lock. A committer applies under that lock, unlocks,
    /// then claims: one that claims after this clear pushes again, and one
    /// that found the word set applied before the drain's lock section,
    /// which therefore freezes its records — no crossing is lost. Clearing
    /// after the freeze is the weakening `tree.MaintenanceCoalesceModel`
    /// fails (a crossing inside the drain's lock window is coalesced into an
    /// entry that was already popped).
    pub fn maintenanceDequeued(self: *CachedNode) void {
        self.maintenance_queued.store(false, .release);
    }

    /// The crossing stamp, taken by the freeze (0 = the node was not queued).
    pub fn takeMaintenanceQueuedNs(self: *CachedNode) u64 {
        return self.maintenance_queued_ns.swap(0, .monotonic);
    }

    fn touch(self: *CachedNode) void {
        self.ref_bit.store(true, .monotonic);
    }

    /// Probation: enter the clock with NO second chance — the node earns
    /// its ref bit on a second touch, so a giant streaming map's
    /// demand-paged leaves evict first.
    fn beginProbation(self: *CachedNode) void {
        self.ref_bit.store(false, .monotonic);
    }

    pub fn epochStamp(self: *const CachedNode) u64 {
        return self.epoch_stamp.load(.monotonic);
    }

    pub fn stampForestSlot(self: *CachedNode, slot: ForestSlot) void {
        self.forest_slot.store(slot, .monotonic);
    }

    pub fn forestSlot(self: *const CachedNode) ?ForestSlot {
        const s = self.forest_slot.load(.monotonic);
        return if (s == no_forest_slot) null else s;
    }

    pub fn dirtyFloor(self: *const CachedNode) u64 {
        return self.dirty_floor.load(.acquire);
    }

    /// Checkpoint flush pass: take the floor (leaving `no_floor`) — records
    /// applied after this re-lower it and belong to the next cycle. Call
    /// under the node write lock, in the same window as the freeze.
    pub fn takeDirtyFloor(self: *CachedNode) u64 {
        // acq_rel swap paired with `applyLocked`'s acq_rel fetchMin.
        return self.dirty_floor.swap(no_floor, .acq_rel);
    }

    /// Restore a floor after a failed flush: the records are still not
    /// durable-covered, so the tail must keep respecting them.
    pub fn restoreDirtyFloor(self: *CachedNode, floor: u64) void {
        _ = self.dirty_floor.fetchMin(floor, .acq_rel);
    }

    // ---- the choke point ----

    /// Apply records to the open delta UNDER THE HELD WRITE LOCK and swap a
    /// new snapshot. Records must carry seqs assigned inside this lock
    /// window. `floor` is the §4.6 pt 2 dirty-floor contribution, rounded
    /// DOWN to the records' journal-entry start (a mid-entry tail drops the
    /// entry's ≥-tail acked records at replay). The records' elements are
    /// consumed on every outcome; the slice stays the caller's.
    pub fn applyLocked(self: *CachedNode, dirty: *NodeDirty, records: []OwnedRec, floor: u64) ApplyError!void {
        return self.applyLockedClass(OwnedRec, dirty, records, floor, false);
    }

    /// `applyLocked` over BORROWED records (the conveyor's staged bytes,
    /// alive across the call): the run copies each record's bytes once —
    /// the owned form's refcounted copy per record, built and freed under
    /// the leaf lock, is skipped. Nothing rides in: no head, no floor.
    pub fn applyLockedRefs(self: *CachedNode, dirty: *NodeDirty, records: []const RecordRef, floor: u64) ApplyError!void {
        return self.applyLockedClass(RecordRef, dirty, records, floor, false);
    }

    /// `applyLocked` for the serialized SMO task's OWN moves (leftover
    /// overlay into a successor, a parent's pointer flips): reads the
    /// STRUCTURAL lease verdict — a slot mid-handover is admitted (the
    /// departing holder's flush IS the release's work), as is an unleased
    /// slot on the manager.
    pub fn applyLockedStructural(self: *CachedNode, dirty: *NodeDirty, records: []OwnedRec, floor: u64) ApplyError!void {
        return self.applyLockedClass(OwnedRec, dirty, records, floor, true);
    }

    /// The apply's input: owned records (consumed on every outcome) or
    /// borrowed ones (the caller's).
    fn ApplyIn(comptime In: type) type {
        return if (In == OwnedRec) []OwnedRec else []const RecordRef;
    }

    fn consume(comptime In: type, records: ApplyIn(In)) void {
        if (In == OwnedRec) for (records) |*r| r.deinit();
    }

    fn refOf(comptime In: type, r: *const In) RecordRef {
        return if (In == OwnedRec) r.recordRef() else r.*;
    }

    fn applyLockedClass(self: *CachedNode, comptime In: type, dirty: *NodeDirty, records: ApplyIn(In), floor: u64, structural: bool) ApplyError!void {
        comptime assert(In == OwnedRec or In == RecordRef);
        const owned = In == OwnedRec;
        const gpa = self.cache.gpa;
        // The reader gate — the ONE place every RAM mutation passes: an
        // armed READER mutates nothing (its cache is a projection of
        // somebody else's tree). One monotonic load.
        if (self.cache.env.gate.isReader()) {
            consume(In, records);
            partition_refusals.fire("a mount that armed reader revalidation tried to mutate a node");
            return error.ReaderMayNotMutate;
        }
        // The lease gate: a slot tree has exactly one writer-cacher — its
        // lessee — so on an ARMED mount a node of a slot this mount does not
        // lease, or one mid-handover, is refused here under the node's write
        // lock (structural moves ask with `structural`). The control tree
        // carries no stamp: it is the manager's.
        if (self.forestSlot()) |slot| {
            switch (self.cache.lease.verdict(self.cache.lease.ctx, slot, structural)) {
                .unarmed, .allowed => {},
                .not_leased, .releasing => {
                    consume(In, records);
                    leaf_lease_refusals.fire("a leaf of a slot this mount does not lease (or mid-handover) was mutated");
                    return error.LeafLeaseRefused;
                },
            }
        }
        self.state.markDirty() catch {
            consume(In, records);
            return error.Superseded;
        };
        // The inos whose views this apply stales (`ino_witness`), named
        // before the records are consumed and bumped on every exit after
        // the snapshot's publish (a failed apply's bump is spurious, never
        // missing); a structural move changes no record's content.
        const viewed: []const In = if (structural or self.level != 0 or self.forestSlot() == null) &.{} else records;
        const witnessed = WitnessSet.of(In, viewed);
        defer witnessed.touch();
        // Every apply lowers the not-yet-durable floor; the tail rule reads
        // it back. acq_rel fetchMin paired with `takeDirtyFloor`'s swap.
        if (records.len != 0) _ = self.dirty_floor.fetchMin(floor, .acq_rel);
        // The working copy of the run: the chunks the records land in are
        // copied, the rest stay shared with the published snapshots. A
        // failure below drops the copy whole — the published run stands,
        // the records are consumed either way — so no record is ever
        // half-applied.
        var edit = snapshot.RunEdit.begin(gpa, &dirty.overlay.value) catch |e| {
            consume(In, records);
            return e;
        };
        errdefer edit.abandon(gpa);
        var taken: usize = 0;
        errdefer consume(In, records[taken..]);
        var head_bytes = dirty.head_bytes;
        var overlay_bytes = dirty.overlay_bytes;
        for (records) |*in| {
            taken += 1;
            // The run copies the record's bytes; an owned record's
            // references end here.
            defer if (owned) in.deinit();
            const r = refOf(In, in);
            // An SMO's leftover rides in with its head and its floor.
            const riding: ?snapshot.Head = if (owned) in.folded else null;
            // Stamp (or tighten) the record's own floor contribution so an
            // SMO leftover transfer can rebuild successor floors exactly.
            const entry_floor = @min(if (owned) in.entry_floor else std.math.maxInt(u64), floor);
            const k = r.key;
            const run = edit.view();
            const pos = run.partitionPoint(KeySeq{ .k = k, .seq = r.seq }, keySeqLessEq);
            // The key's records above `r` follow `pos` (walked, not searched).
            const gend = run.groupEnd(pos, k);
            const key_newest = pos == gend;
            const prev_is_same_key = pos > 0 and std.mem.eql(u8, run.at(pos - 1).key(), k);
            // D7.a head materialization: fold-forward against the folded
            // outcome of everything older than `r` for this key — older by
            // SEQ, across the overlay AND the base (decision 0003 §AW.4:
            // two in-flight windows apply in either order, and a freeze
            // between the two applies leaves the later window's record in
            // the base above the earlier's seq). Put and Delete shadow
            // everything below, so their heads are self-defining; the
            // fold-below is fetched only for Delta: the previous overlay
            // record's head (the fold up to ITS seq) stands in for the
            // walk unless a base record lies between the two seqs. A
            // corrupt base/delta surfaces at read time exactly as before —
            // the apply never changes semantics over it (no head). A head
            // riding in (an SMO's leftover) is taken as it is.
            var fold_buf: ?[]const u8 = null;
            defer if (fold_buf) |b| gpa.free(b);
            const head: snapshot.HeadIn = if (riding != null) .of(riding) else switch (r.kind) {
                .put => .own_value,
                .delete => .tombstone,
                .delta => blk: {
                    const prev_head: ?snapshot.HeadView = if (prev_is_same_key) run.at(pos - 1).head() else null;
                    var prev: rec.FoldedHead = if (prev_head != null and !self.baseBetweenLocked(k, run.at(pos - 1).seq(), r.seq))
                        foldedOf(prev_head.?)
                    else
                        self.foldBelowLocked(&run, run.partitionPoint(KeyOnly{ .k = k }, keyLess), pos, k, r.seq) catch break :blk .none;
                    defer prev.deinit(gpa);
                    const next = rec.foldForward(gpa, &prev, r.kind, r.value) catch break :blk .none;
                    switch (next) {
                        .live => |l| {
                            if (!l.materialized) break :blk .own_value;
                            fold_buf = l.value;
                            break :blk .{ .folded = l.value };
                        },
                        .tombstone => break :blk .tombstone,
                        .absent => break :blk .absent,
                    }
                },
            };
            overlay_bytes += r.encodedLen();
            // The sorted insert: any seq order — mount replay's original
            // seqs, two in-flight windows applied in either order (§AW) —
            // lands at its `(key, seq)` place; the run stays exact.
            head_bytes += try edit.insert(gpa, pos, r, entry_floor, head);
            // Single-head-per-key: the superseded newest below loses its
            // head (never read again — lookups take the group's newest).
            // In the copy: the published snapshot's record keeps serving.
            if (prev_is_same_key) head_bytes -= try edit.clearHead(gpa, pos - 1);
            // Per-key inversion guard: records above `r` folded without it
            // — their heads are stale. Invalidate; reads fall back to the
            // from-scratch fold (byte-identical by the algebra theorem).
            if (!key_newest) {
                for (pos + 1..gend + 1) |i| head_bytes -= try edit.clearHead(gpa, i);
            }
        }
        const next = try edit.finish(gpa);
        const boxed = Arc(Run).create(gpa, next) catch |e| {
            var n = next;
            n.deinit(gpa);
            return e;
        };
        dirty.swapOverlay(boxed);
        dirty.head_bytes = head_bytes;
        dirty.overlay_bytes = overlay_bytes;
        dirty.resyncCharge();
        try self.publishSnapshot(dirty, null);
    }

    /// The viewed inos of one apply (`ino_witness.touch` per record,
    /// deferred past the snapshot's publish): a batch wider than the
    /// buffer names them all (`touchAll`) rather than a heap allocation
    /// under the leaf lock. 256 entries (2 KiB of frame): a times-drain
    /// window over a thousand parked small files lands a hundred-odd inode
    /// records on one leaf, and at 32 every such apply staled every view
    /// and every staged point of the mount — 63 % of the staged fast
    /// path's lookups missed on the 16-job rewrite row.
    const WitnessSet = struct {
        inos: [256]u64 = undefined,
        n: usize = 0,
        overflow: bool = false,

        fn of(comptime In: type, records: []const In) WitnessSet {
            var s: WitnessSet = .{};
            for (records) |*in| {
                const r = refOf(In, in);
                const ino = ino_witness.inoOfViewedKey(r.key) orelse continue;
                // An access stamp alone (the atime posture's Δ, charter §4
                // "Access time") moves nothing a view carries: size, kind,
                // layout, flags stand — a hot file read under strictatime
                // would otherwise stale its view every drain tick.
                if (r.kind == .delta and r.key[key.INO_MAJOR_KIND_OFF] == key.TREE_INODES and rec.inodeDeltaMask(r.value) == rec.DELTA_ATIME) continue;
                if (s.n == s.inos.len) {
                    s.overflow = true;
                    break;
                }
                s.inos[s.n] = ino;
                s.n += 1;
            }
            return s;
        }

        fn touch(self: *const WitnessSet) void {
            if (self.overflow) return ino_witness.touchAll();
            for (self.inos[0..self.n]) |ino| ino_witness.touch(ino);
        }
    };

    const KeySeq = struct { k: []const u8, seq: u64 };

    /// `(r.key, r.seq) <= (ctx.k, ctx.seq)`.
    fn keySeqLessEq(ctx: KeySeq, r: snapshot.RecView) bool {
        return switch (key.order(r.key(), ctx.k)) {
            .lt => true,
            .gt => false,
            .eq => r.seq() <= ctx.seq,
        };
    }

    const KeyOnly = struct { k: []const u8 };

    fn keyLess(ctx: KeyOnly, r: snapshot.RecView) bool {
        return key.order(r.key(), ctx.k) == .lt;
    }

    /// A served head as the algebra's `prev` (borrowed; the run is held).
    fn foldedOf(h: snapshot.HeadView) rec.FoldedHead {
        return switch (h) {
            .live => |v| .{ .live = .{ .value = v, .decoded = null, .materialized = false } },
            .tombstone => .tombstone,
            .absent => .absent,
        };
    }

    /// Does the current base hold a record of `k` with a seq strictly
    /// between `lo_seq` and `hi_seq`? Base groups are seq-descending: skip
    /// what is at or above `hi_seq`, judge the first below it.
    fn baseBetweenLocked(self: *CachedNode, k: []const u8, lo_seq: u64, hi_seq: u64) bool {
        const cur = self.snapshot.load();
        defer cur.release();
        const idx = &cur.value.base.value;
        const bg = idx.groupBounds(k);
        var b = bg.lo;
        while (b < bg.hi and idx.entries[b].seq >= hi_seq) b += 1;
        const between = b < bg.hi and idx.entries[b].seq > lo_seq;
        if (between) stats.meta_kv_apply_base_between.inc();
        return between;
    }

    /// Writer-side fold of "everything older than the record being applied"
    /// for one key — older by seq: the lock-held overlay group `[lo, hi)`
    /// below it and the base records below `below_seq`, merged newest
    /// first (the base may hold NEWER records than an overlay record,
    /// §AW.4; they are not below `r` and stay out). With nothing of the key
    /// in the overlay below and the whole base group below, the published
    /// snapshot's memo may already carry the base fold — probed without
    /// touching the read counters. Cold by construction.
    fn foldBelowLocked(self: *CachedNode, run: *const Run, lo: usize, hi: usize, k: []const u8, below_seq: u64) rec.FoldError!rec.FoldedHead {
        const gpa = self.cache.gpa;
        const cur = self.snapshot.load();
        defer cur.release();
        const idx = &cur.value.base.value;
        const bg = idx.groupBounds(k);
        var b0 = bg.lo;
        while (b0 < bg.hi and idx.entries[b0].seq >= below_seq) b0 += 1;
        if (b0 != bg.lo) stats.meta_kv_apply_base_above.inc();
        if (hi == lo and b0 == bg.lo) {
            if (cur.value.memo.probe(k)) |cell| {
                // The memo's buffer dies with its snapshot: a copy outlives it.
                return .{ .live = .{ .value = try gpa.dupe(u8, cell.value.slice()), .decoded = null, .materialized = true } };
            }
        }
        const n = (hi - lo) + (bg.hi - b0);
        const refs = try gpa.alloc(RecordRef, n);
        defer gpa.free(refs);
        var i: usize = 0;
        var o = hi;
        var b = b0;
        while (i < n) : (i += 1) {
            // Two seq-descending sources; an exact tie takes the overlay
            // first (the order the concatenation had).
            const take_overlay = if (o == lo) false else if (b == bg.hi) true else run.at(o - 1).seq() >= idx.entries[b].seq;
            if (take_overlay) {
                o -= 1;
                refs[i] = run.at(o).ref();
            } else {
                refs[i] = idx.recordRef(b);
                b += 1;
            }
        }
        const folded = try rec.foldNewestFirst(gpa, refs);
        switch (folded) {
            .absent => return .absent,
            .tombstone => return .tombstone,
            .put => |p| {
                // Either arm owns a fresh buffer (folded or copied): the
                // outcome outlives the snapshot the borrowed bytes belong to.
                const owned: []const u8 = if (p.owned) p.value else try gpa.dupe(u8, p.value);
                return .{ .live = .{ .value = owned, .decoded = null, .materialized = true } };
            },
        }
    }

    /// Publish a snapshot of the dirty half's run over `base` (null = the
    /// current base), with a fresh memo: one reference, no copy.
    fn publishSnapshot(self: *CachedNode, dirty: *NodeDirty, base_override: ?*Arc(RecordIndex)) Allocator.Error!void {
        const gpa = self.cache.gpa;
        const base = base_override orelse blk: {
            const cur = self.snapshot.load();
            defer cur.release();
            break :blk cur.value.base.retain();
        };
        errdefer base.release();
        const overlay = dirty.overlay.retain();
        errdefer overlay.release();
        const fresh = try Arc(NodeSnapshot).create(gpa, NodeSnapshot.init(base, overlay, &self.cache.cached_bytes));
        self.snapshot.store(fresh);
    }

    /// §4.4 pt 4 seq-conditional rollback, removal half: under the held
    /// write lock, remove every open-overlay record of `k` whose seq is
    /// inside the failing tx's STAMPED span and swap a fresh snapshot.
    /// Records that already left the overlay (a freeze raced the failed
    /// write) are the caller's compensation problem — detected via
    /// `newestSeqOf`. Returns how many records were removed.
    pub fn removeOverlayRecordsLocked(self: *CachedNode, dirty: *NodeDirty, k: []const u8, span: SeqSpan) Allocator.Error!usize {
        const gpa = self.cache.gpa;
        // Rollback is cold: rebuild the run from a flat copy of the
        // survivors and publish the corrected view.
        const all = try dirty.overlay.value.flatten(gpa);
        // The array alone; its elements are consumed below on every path.
        defer gpa.free(all);
        var kept: usize = 0;
        var removed: usize = 0;
        for (all) |*r| {
            if (std.mem.eql(u8, r.key.slice(), k) and span.contains(r.seq)) {
                r.deinit();
                removed += 1;
            } else {
                all[kept] = r.*;
                kept += 1;
            }
        }
        const survivors = all[0..kept];
        if (removed == 0) {
            for (survivors) |*r| r.deinit();
            return 0;
        }
        // D7.a stale-head guard: a surviving record NEWER than the removed
        // range folded the removed records into its head — the
        // concurrent-Δtime rollback race shape. Invalidate those heads;
        // older survivors' heads folded nothing that was removed and stay.
        var overlay_bytes: usize = 0;
        var head_bytes: usize = 0;
        for (survivors) |*r| {
            if (std.mem.eql(u8, r.key.slice(), k) and r.seq > span.lo) r.clearHead();
            overlay_bytes += r.recordRef().encodedLen();
            head_bytes += r.headBytes();
        }
        // `fromSorted` consumes the survivors on every outcome.
        const rebuilt = try Run.fromSorted(gpa, survivors);
        const boxed = Arc(Run).create(gpa, rebuilt) catch |e| {
            var r = rebuilt;
            r.deinit(gpa);
            return e;
        };
        dirty.swapOverlay(boxed);
        dirty.overlay_bytes = overlay_bytes;
        dirty.head_bytes = head_bytes;
        dirty.resyncCharge();
        try self.publishSnapshot(dirty, null);
        // The rolled-out record was visible: its ino's views are stale.
        if (self.level == 0 and self.forestSlot() != null) ino_witness.touchKey(k);
        return removed;
    }

    /// The §4.6 pt 1 freeze-swap, UNDER THE HELD WRITE LOCK: move the open
    /// delta out as an immutable frozen bset image (4 KiB-padded), merge
    /// it into the snapshot's base index incrementally (readers see
    /// identical content, now serialized), and leave the append to run
    /// OUTSIDE the lock. Returns the parked frozen delta if one already
    /// awaits I/O, null for an empty overlay.
    ///
    /// Freeze-time shadow-fold: per key, only the newest base-establishing
    /// record (`Put`/`Delete`) and the `Delta`s newer than it reach the
    /// image; records completely shadowed by the fold never reach the
    /// device (`meta_kv_node_freeze_shadow_dropped`). Crash safety is
    /// unchanged: within one freeze the shadowing record and its victims
    /// share one bset that either survives whole or is dropped whole.
    pub fn freezeLocked(self: *CachedNode, dirty: *NodeDirty, layout: NodeLayout) FreezeError!?*const FrozenDelta {
        const gpa = self.cache.gpa;
        if (dirty.frozen) |*f| return f;
        const t0 = clock.monotonicNs();
        defer stats.meta_kv_freeze_locked_ns.record(clock.monotonicNs() -| t0);
        // RES-22 self-heal: FREEZING latched with NO frozen delta on a live
        // node is a freeze that never completed. The two known windows
        // (the W-A error escape below, the forced-freeze drop) are closed
        // structurally, so observing the shape means a THIRD unknown
        // window: report loud, restore, proceed — one line instead of a
        // permanent per-node checkpoint wedge. Safe HERE, under the held
        // node write lock on the serialized writeback/SMO task.
        if (self.state.isFreezing() and !self.state.isSuperseded()) {
            freeze_latched_recovered.fire("FREEZING latched with no frozen delta — lifecycle word restored, freeze retried");
            if (dirty.overlay.value.len == 0) {
                _ = self.state.endFreeze();
            } else {
                self.state.abortFreeze();
            }
        }
        if (dirty.overlay.value.len == 0) {
            // A rollback emptied the overlay under this lock and left the
            // word DIRTY with nothing to write: the EMPTY freeze (begin →
            // end) closes it, so the node is collectable and evictable
            // again — without it the flush pass re-collected the node every
            // cycle and a hole checkpoint behind a failed window never
            // converged.
            if (self.state.isDirty() and !self.state.isFreezing() and !self.state.isSuperseded()) {
                self.state.beginFreeze() catch {};
                _ = self.state.endFreeze();
            }
            return null;
        }
        self.state.beginFreeze() catch |e| return switch (e) {
            error.NotDirty => error.FreezeRefusedNotDirty,
            error.AlreadyFreezing => error.FreezeRefusedAlreadyFreezing,
            error.Superseded => error.FreezeRefusedSuperseded,
        };
        self.cut_floor.store(self.cache.applyFloor(), .monotonic);
        // W-A restore: between the successful `beginFreeze` and the
        // `dirty.frozen = ...` publication, EVERY error path leaves the
        // overlay untouched — so the only state to restore is the word.
        // Without it an escaping error (the field's oversize record
        // failing the frame encoder) latched FREEZING forever.
        errdefer self.state.abortFreeze();
        if (testFreezeFailArmed()) return error.InjectedFreezeFailure;

        // Shadow-fold: one linear pass over per-key groups of the sorted
        // overlay, through a flat view of the run's records.
        const run = &dirty.overlay.value;
        const items = try gpa.alloc(snapshot.RecView, run.len);
        defer gpa.free(items);
        {
            var n: usize = 0;
            for (run.slots) |s| {
                const c = &s.chunk.value;
                for (0..c.len()) |i| {
                    items[n] = c.view(i);
                    n += 1;
                }
            }
            assert(n == run.len);
        }
        var records: std.ArrayListUnmanaged(rec.Record) = .empty;
        errdefer {
            rec.deinitRecords(gpa, records.items);
            records.deinit(gpa);
        }
        try records.ensureTotalCapacity(gpa, items.len);
        var dropped: u64 = 0;
        var horizon: u64 = 0;
        var i: usize = 0;
        while (i < items.len) {
            var j = i + 1;
            while (j < items.len and std.mem.eql(u8, items[j].key(), items[i].key())) j += 1;
            // Newest base-establishing record in the group (groups are
            // seq-ascending); none ⇒ delta-only group, keep everything.
            var keep_from = i;
            var k = j;
            while (k > i) {
                k -= 1;
                if (items[k].kind() == .put or items[k].kind() == .delete) {
                    keep_from = k;
                    break;
                }
            }
            dropped += keep_from - i;
            for (items[keep_from..j]) |r| records.appendAssumeCapacity(try r.ref().toRecord(gpa));
            for (items[i..j]) |r| horizon = @max(horizon, r.seq());
            i = j;
        }
        if (dropped > 0) stats.meta_kv_node_freeze_shadow_dropped.add(dropped);
        const frozen_records = try records.toOwnedSlice(gpa);
        errdefer {
            rec.deinitRecords(gpa, frozen_records);
            gpa.free(frozen_records);
        }
        const refs = try gpa.alloc(RecordRef, frozen_records.len);
        defer gpa.free(refs);
        for (frozen_records, refs) |*r, *o| o.* = r.ref();
        const frame = node.encodeBsetFrame(gpa, layout.stamp, layout.node_size, self.node_seq, refs, horizon) catch |e| switch (e) {
            error.ValueTooLarge => return error.ValueTooLarge,
            error.BsetTooLarge => return error.Corrupt,
            error.OutOfMemory => return error.OutOfMemory,
            // The overlay is sorted `(key, seq)` by every insert and
            // non-empty by the check above: either refusal is a writer
            // defect — the node stays dirty and freezable, the cycle fails
            // typed (never a panic on the checkpoint or recovery path).
            error.EmptyBset, error.RecordsNotAscending => {
                freeze_order_refusals.fire("the frame encoder refused a frozen overlay (empty or not (key, seq) ascending)");
                return error.Corrupt;
            },
        };
        const frame_len = frame.len;
        const frame_hdr = node.FRAME_LEN;
        const bset_len: usize = std.mem.readInt(u32, frame[20..24], .little);
        const whole = Bytes.fromOwned(gpa, frame) catch |e| {
            gpa.free(frame);
            return e;
        };
        const image = whole.sub(frame_hdr, bset_len);
        whole.deinit();
        // The frame's bset becomes one more index source, merged
        // INCREMENTALLY (O(existing + new)).
        const cur = self.snapshot.load();
        defer cur.release();
        const extended = cur.value.base.value.extendWith(gpa, image) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // Our own encoder's image; the source count is bounded by the log.
            error.Corrupt, error.ChecksumMismatch, error.TooManySources => unreachable,
        };
        const new_base = Arc(RecordIndex).create(gpa, extended) catch |e| {
            var x = extended;
            x.deinit(gpa);
            return e;
        };
        errdefer new_base.release();
        const emptied = try Arc(Run).create(gpa, Run.empty);
        errdefer emptied.release();
        const fresh = try Arc(NodeSnapshot).create(gpa, NodeSnapshot.init(new_base, emptied, &self.cache.cached_bytes));
        // The last fallible step succeeded — the freeze WILL publish
        // (everything below is infallible RAM bookkeeping). The frozen
        // records leave the open delta: the dirty half shares the empty
        // run with the new snapshot; the old run dies with the snapshots
        // over it.
        dirty.swapOverlay(emptied.retain());
        dirty.overlay_bytes = 0;
        // The heads freeze away with their records; the first post-freeze
        // read repopulates through the memo instead.
        dirty.head_bytes = 0;
        dirty.resyncCharge();
        dirty.frozen = .{ .records = frozen_records, .horizon = horizon, .frame_len = frame_len };
        self.snapshot.store(fresh);
        return &dirty.frozen.?;
    }

    /// The checkpoint flush step's lock window: freeze (or get the PARKED
    /// delta back), take the dirty floor, and KEEP the floor of the records
    /// still in the open delta. The eight-writer storm's "deleted stays
    /// deleted" loss: a parked delta (an SMO's freeze that failed before
    /// its swap) was appended alone while the whole floor was taken, so the
    /// newer open records were never walked by a later flush and left with
    /// the tree at the leave — RAM said Tombstone, the image said Live.
    /// Returns the taken floor (the caller restores it if the write fails)
    /// and whether a frozen delta awaits its append.
    pub fn flushFreezeLocked(self: *CachedNode, dirty: *NodeDirty, layout: NodeLayout) FreezeError!FlushFreeze {
        const frozen = try self.freezeLocked(dirty, layout);
        const floor = self.takeDirtyFloor();
        if (frozen != null) {
            if (dirty.overlayFloor()) |remaining| {
                stats.meta_kv_flush_floor_kept.inc();
                self.restoreDirtyFloor(remaining);
            }
        }
        return .{ .floor = floor, .frozen = frozen != null };
    }

    fn testFreezeFailArmed() bool {
        var v = test_freeze_encode_fail.load(.monotonic);
        while (v > 0) {
            v = test_freeze_encode_fail.cmpxchgWeak(v, v - 1, .monotonic, .monotonic) orelse return true;
        }
        return false;
    }
};

// ---------------------------------------------------------------------------
// The cache.
// ---------------------------------------------------------------------------

/// One immutable map shard: owns a reference to every node it maps.
const Shard = struct {
    nodes: std.AutoHashMapUnmanaged(u64, *CachedNode) = .empty,

    pub fn deinit(self: *Shard, gpa: Allocator) void {
        var it = self.nodes.valueIterator();
        while (it.next()) |n| n.*.release();
        self.nodes.deinit(gpa);
    }
};

const ShardSlot = struct {
    current: ArcSwap(Shard) align(std.atomic.cache_line),
    /// Writers only (insert / remove); the sanctioned std.Io.Mutex class.
    mutex: Io.Mutex = .init,
};

/// The clock ring: pushes at publish, pops at eviction — both on the miss
/// path, never on a hit — so the sanctioned mutex is the honest choice.
const Clock = struct {
    mutex: Io.Mutex = .init,
    items: std.ArrayListUnmanaged(u64) = .empty,
    head: usize = 0,

    fn push(self: *Clock, io: Io, gpa: Allocator, addr: u64) Allocator.Error!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.items.append(gpa, addr);
    }

    /// Live entries (duplicates included).
    fn len(self: *Clock, io: Io) usize {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.items.items.len - self.head;
    }

    fn pop(self: *Clock, io: Io) ?u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.head >= self.items.items.len) return null;
        const v = self.items.items[self.head];
        self.head += 1;
        // Compact once the consumed prefix dominates.
        if (self.head > 1024 and self.head * 2 > self.items.items.len) {
            const live = self.items.items.len - self.head;
            std.mem.copyForwards(u64, self.items.items[0..live], self.items.items[self.head..]);
            self.items.shrinkRetainingCapacity(live);
            self.head = 0;
        }
        return v;
    }

    fn deinit(self: *Clock, gpa: Allocator) void {
        self.items.deinit(gpa);
    }
};

/// Extents an SMO retired whose disk image lags the RAM state that
/// superseded it (miss-path checks only). The mark names the lagging
/// node's seq: the allocator hands a freed extent to ANY appender (a
/// joiner's grant), whose fresh image this cache never publishes, and no
/// two nodes ever carry one seq (node_seq.zig) — so an image at a marked
/// address refuses only while it IS the retired node.
const Retired = struct {
    mutex: Io.Mutex = .init,
    set: std.AutoHashMapUnmanaged(u64, u64) = .empty,

    /// The retired node's seq, if `addr` carries a mark.
    fn seqOf(self: *Retired, io: Io, addr: u64) ?u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.set.get(addr);
    }

    fn insert(self: *Retired, io: Io, gpa: Allocator, addr: u64, node_seq: u64) Allocator.Error!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        try self.set.put(gpa, addr, node_seq);
    }

    fn remove(self: *Retired, io: Io, addr: u64) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        _ = self.set.remove(addr);
    }

    fn deinit(self: *Retired, gpa: Allocator) void {
        self.set.deinit(gpa);
    }
};

/// What one revalidation poll did.
pub const RevalidateOutcome = struct {
    advanced: bool = false,
    from_epoch: u64 = 0,
    epoch: u64 = 0,
    tail: u64 = 0,
    dropped: u64 = 0,
    /// Exactly `dropped × node_size` — the charge-conservation law.
    bytes_credited: u64 = 0,
    /// Mappings kept because they already carried the new epoch.
    retained: u64 = 0,
    /// Must stay 0: dirty nodes the pass refused to drop.
    skipped_dirty: u64 = 0,
};

pub const NodeCache = struct {
    gpa: Allocator,
    /// Captured at construction for the interior mutexes and the
    /// single-flight park (the sanctioned class, decision 0001 item 4).
    io: Io,
    cfg: Config,
    loader: NodeLoader,
    shards: []ShardSlot,
    shard_mask: usize,
    mapped: std.atomic.Value(usize) = .init(0),
    inflight: sync.SingleFlight(u64, void, MAX_INFLIGHT_LOADS) = .init,
    clock: Clock = .{},
    retired: Retired = .{},
    /// `meta_kv_node_cache_bytes`: Σ mapped extents + overlay bytes incl.
    /// heads + snapshot memo bytes + the base indexes' arrays (the latter
    /// three owned by the dirty halves, memos and `RecordIndex`es through
    /// this gauge, deinit-exact — an index charges for as long as any
    /// snapshot over it lives).
    cached_bytes: counters.Gauge = .{},
    /// `meta_kv_heap_promised`: Σ extents promised to pending SMOs.
    heap_promised: counters.Gauge = .{},
    /// `meta_kv_node_cache_pinned`: nodes exempt from eviction.
    pinned_nodes: counters.Gauge = .{},
    /// The shared environment: the durable tail + revalidation epoch pair
    /// and the mutation gates.
    env: epoch_core.NodeEnv,
    lease: LeaseGate = .unarmed,
    /// The conveyor's apply floor (null: nothing in flight — a standalone
    /// tree, a reader, the transient control cache).
    apply_floor: ?ApplyFloor = null,
    /// The frame screen's and stamp's ONE source (installed at the slot
    /// plane's prime, BEFORE the first frame writer of the open).
    frames: ?FrameSeam = null,
    /// The min `dirty_floor` of every node whose mapping LEFT this cache
    /// since the checkpoint task last drained it: a floor that dies with
    /// its mapping would otherwise let the ledger tail sail past un-covered
    /// acked records (the FIND-VS-A loss).
    dying_floors: std.atomic.Value(u64) = .init(no_floor),
    /// The budget shed's lever: an early checkpoint (installed by the
    /// checkpoint task).
    checkpoint_kick: ?Hook = null,
    shed_requests: std.atomic.Value(u64) = .init(0),
    last_shed_target: std.atomic.Value(u64) = .init(0),

    pub fn init(gpa: Allocator, io: Io, cfg: Config, loader: NodeLoader) Allocator.Error!*NodeCache {
        const n = shardCount(cfg.budget_bytes / @max(cfg.layout.node_size, 1));
        const shards = try gpa.alloc(ShardSlot, n);
        var made: usize = 0;
        errdefer {
            for (shards[0..made]) |*s| s.current.deinit();
            gpa.free(shards);
        }
        for (shards) |*s| {
            const empty = try Arc(Shard).create(gpa, .{});
            s.* = .{ .current = .init(empty) };
            made += 1;
        }
        const self = try gpa.create(NodeCache);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .cfg = cfg,
            .loader = loader,
            .shards = shards,
            .shard_mask = n - 1,
            .env = .init(0),
        };
        return self;
    }

    /// Tear down: every mapping's reference leaves; a node some caller
    /// still holds dies with that caller's last release — but it points
    /// at this cache, so callers release before `deinit`.
    pub fn deinit(self: *NodeCache) void {
        for (self.shards) |*s| s.current.deinit();
        self.gpa.free(self.shards);
        self.clock.deinit(self.gpa);
        self.retired.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    pub fn config(self: *const NodeCache) *const Config {
        return &self.cfg;
    }

    pub fn extentAddr(self: *const NodeCache, extent: u64) u64 {
        return self.cfg.heap_base + extent * @as(u64, self.cfg.layout.node_size);
    }

    pub fn addrExtent(self: *const NodeCache, addr: u64) u64 {
        return (addr - self.cfg.heap_base) / @as(u64, self.cfg.layout.node_size);
    }

    pub fn cachedBytes(self: *const NodeCache) u64 {
        return self.cached_bytes.load();
    }

    pub fn heapPromised(self: *const NodeCache) u64 {
        return self.heap_promised.load();
    }

    pub fn mappedCount(self: *const NodeCache) usize {
        return self.mapped.load(.monotonic);
    }

    pub fn durableTail(self: *const NodeCache) u64 {
        return self.env.epoch.tail();
    }

    /// Advance the durable tail (monotone).
    pub fn setDurableTail(self: *NodeCache, tail: u64) void {
        self.env.epoch.advanceTail(tail);
    }

    pub fn installLeaseGate(self: *NodeCache, gate: LeaseGate) void {
        self.lease = gate;
    }

    /// Installed once the mount's ring registry stands; carried across a
    /// joiner's cache swap.
    pub fn installApplyFloor(self: *NodeCache, floor: ApplyFloor) void {
        self.apply_floor = floor;
    }

    /// Every record seq below the answer is applied (`FOLD_ALL` with no
    /// conveyor).
    pub fn applyFloor(self: *const NodeCache) u64 {
        const f = self.apply_floor orelse return rec.FOLD_ALL;
        return f.call(f.ctx);
    }

    /// The frame seam: once, at the slot plane's prime — every frame
    /// writer and every slot-tree load of the open read it from here on.
    pub fn installFrameSeam(self: *NodeCache, seam: FrameSeam) void {
        self.frames = seam;
    }

    /// The layout a frame on a node of `slot` is written with: the
    /// volume's, stamped by the seam for a slot-tree node; the structural
    /// `(0, 0)` for the control tree and on a volume with no plane.
    pub fn layoutFor(self: *const NodeCache, slot: ?ForestSlot) NodeLayout {
        const s = slot orelse return self.cfg.layout;
        const f = self.frames orelse return self.cfg.layout;
        return self.cfg.layout.stamped(f.stampFor(f.ctx, s));
    }

    /// The screen a load of `slot`'s node at `addr` applies (null = rule 3
    /// alone).
    pub fn screenFor(self: *const NodeCache, slot: ?ForestSlot, addr: u64) ?node.FrameScreen {
        const s = slot orelse return null;
        const f = self.frames orelse return null;
        return f.screenFor(f.ctx, s, addr);
    }

    pub fn installCheckpointKick(self: *NodeCache, hook: Hook) void {
        self.checkpoint_kick = hook;
    }

    // ---- dying floors ----

    fn noteNodeDyingFloor(self: *NodeCache, n: *CachedNode) void {
        self.noteDyingFloor(n.dirtyFloor());
    }

    /// Fold a departing floor (or a root-swap position) into the
    /// accumulator; `no_floor` is a no-op.
    pub fn noteDyingFloor(self: *NodeCache, floor: u64) void {
        // acq_rel fetchMin paired with `takeDyingFloors`'s swap.
        if (floor != no_floor) _ = self.dying_floors.fetchMin(floor, .acq_rel);
    }

    /// Drain the accumulator — the checkpoint's tail computation, once per
    /// cycle; a failed covering write folds the value back.
    pub fn takeDyingFloors(self: *NodeCache) u64 {
        return self.dying_floors.swap(no_floor, .acq_rel);
    }

    pub fn restoreDyingFloors(self: *NodeCache, floor: u64) void {
        self.noteDyingFloor(floor);
    }

    // ---- the map ----

    fn shardOf(self: *NodeCache, addr: u64) *ShardSlot {
        return &self.shards[std.hash.int(addr) & self.shard_mask];
    }

    /// Latch-free mapped read: one arc-swap load, one probe, one retain.
    fn tryGetMapped(self: *NodeCache, addr: u64) ?*CachedNode {
        const cur = self.shardOf(addr).current.load();
        defer cur.release();
        const n = cur.value.nodes.get(addr) orelse return null;
        return n.retain();
    }

    /// Clone-mutate-publish under the shard mutex. The new shard retains
    /// every node it maps; the old shard's references leave with its last
    /// reader.
    fn cloneShard(self: *NodeCache, slot: *ShardSlot) Allocator.Error!Shard {
        const cur = slot.current.load();
        defer cur.release();
        var copy = try cur.value.nodes.clone(self.gpa);
        var it = copy.valueIterator();
        while (it.next()) |n| _ = n.*.retain();
        return .{ .nodes = copy };
    }

    fn publishShard(self: *NodeCache, slot: *ShardSlot, shard: Shard) Allocator.Error!void {
        var s = shard;
        const arc = Arc(Shard).create(self.gpa, s) catch |e| {
            s.deinit(self.gpa);
            return e;
        };
        slot.current.store(arc);
    }

    /// Map `addr → n` (retaining `n` for the map); returns the displaced
    /// node's map reference, if any.
    fn mapInsert(self: *NodeCache, addr: u64, n: *CachedNode) Allocator.Error!?*CachedNode {
        const slot = self.shardOf(addr);
        slot.mutex.lockUncancelable(self.io);
        defer slot.mutex.unlock(self.io);
        var shard = try self.cloneShard(slot);
        errdefer shard.deinit(self.gpa);
        const old = shard.nodes.get(addr);
        try shard.nodes.put(self.gpa, addr, n.retain());
        try self.publishShard(slot, shard);
        return old;
    }

    /// Unmap `addr` iff it maps `n`; the map's reference is released.
    fn mapRemoveIf(self: *NodeCache, addr: u64, n: *CachedNode) Allocator.Error!bool {
        const slot = self.shardOf(addr);
        slot.mutex.lockUncancelable(self.io);
        defer slot.mutex.unlock(self.io);
        var shard = try self.cloneShard(slot);
        errdefer shard.deinit(self.gpa);
        const mapped = shard.nodes.get(addr) orelse {
            shard.deinit(self.gpa);
            return false;
        };
        if (mapped != n) {
            shard.deinit(self.gpa);
            return false;
        }
        _ = shard.nodes.remove(addr);
        try self.publishShard(slot, shard);
        // The clone's reference on the removed node.
        n.release();
        return true;
    }

    /// Whether `addr` is currently mapped (tests).
    pub fn contains(self: *NodeCache, addr: u64) bool {
        const n = self.tryGetMapped(addr) orelse return false;
        n.release();
        return true;
    }

    /// Visit every mapped node (the checkpoint's dirty-set walk). Not a
    /// consistent snapshot across shards; callers re-check per node under
    /// its lock. The node is valid for the callback's duration.
    pub fn forEachNode(self: *NodeCache, ctx: anytype, comptime f: fn (@TypeOf(ctx), *CachedNode) void) void {
        for (self.shards) |*s| {
            const cur = s.current.load();
            defer cur.release();
            var it = cur.value.nodes.valueIterator();
            while (it.next()) |n| f(ctx, n.*);
        }
    }

    // ---- hits ----

    /// Latch-free map read: a hit is counted and touched. The returned
    /// reference stays valid across eviction. Carries the lazy staleness
    /// gate: a node stamped under a superseded epoch is a MISS, so an
    /// operation that begins after a revalidation never adopts a stale node
    /// even while the drop pass still walks. On a write mount both words
    /// read `unarmed_epoch` and the compare always agrees.
    pub fn tryGet(self: *NodeCache, addr: u64) ?*CachedNode {
        const n = self.tryGetMapped(addr) orelse return null;
        if (n.epochStamp() != self.env.epoch.probe()) {
            stats.meta_kv_revalidate_stale_serves.inc();
            n.release();
            return null;
        }
        n.touch();
        stats.meta_kv_node_cache_hits.inc();
        return n;
    }

    // ---- demand paging ----

    const LoadCtx = struct {
        cache: *NodeCache,
        addr: u64,
        slot: ?ForestSlot,
        result: ?*CachedNode = null,
        led: bool = false,

        fn compute(ctx: *LoadCtx, _: Io) anyerror!void {
            ctx.led = true;
            ctx.result = try ctx.cache.loadLeader(ctx.addr, ctx.slot);
        }
    };

    /// Single-flight demand page: exactly one loader per address reads the
    /// extent; losers wait on the leader and re-check the map. `null` = a
    /// RETIRED extent: its disk image lags the RAM state that superseded
    /// it, so serving it would time-travel acked records — only a traversal
    /// holding a pre-SMO parent snapshot can reach one, and it restarts.
    pub fn load(self: *NodeCache, addr: u64) LoadError!?*CachedNode {
        return self.loadForSlot(addr, null);
    }

    /// `load` for a node the caller knows to belong to slot tree `slot`:
    /// the loaded node is stamped BEFORE it is published.
    pub fn loadForSlot(self: *NodeCache, addr: u64, slot: ?ForestSlot) LoadError!?*CachedNode {
        while (true) {
            if (self.tryGetMapped(addr)) |n| {
                if (n.epochStamp() != self.env.epoch.probe()) {
                    stats.meta_kv_revalidate_stale_serves.inc();
                    // Release the mapping so the demand page re-reads it;
                    // whoever holds a reference keeps its snapshot.
                    if (try self.mapRemoveIf(addr, n)) {
                        self.cached_bytes.sub(self.cfg.layout.node_size);
                        _ = self.mapped.fetchSub(1, .monotonic);
                        stats.meta_kv_revalidate_nodes_dropped.inc();
                    }
                    n.release();
                    continue;
                }
                if (slot != null and n.forestSlot() != null and n.forestSlot().? != slot.? and self.evictIfClean(addr, n)) {
                    n.release();
                    continue;
                }
                n.touch();
                stats.meta_kv_node_cache_hits.inc();
                return n;
            }
            var ctx: LoadCtx = .{ .cache = self, .addr = addr, .slot = slot };
            self.inflight.run(self.io, addr, &ctx, LoadCtx.compute) catch |e| {
                return @as(LoadError, @errorCast(e));
            };
            if (ctx.led) return ctx.result;
            // Cohort: the leader published (or found the extent retired);
            // re-check the map.
        }
    }

    /// Whether a load verdict can be a live-writer artifact rather than
    /// corruption: a loud tear classification or a checksum mismatch (a
    /// half-landed image). Everything else is structural, never retried.
    fn mayBeWriteRace(e: node.Error) bool {
        return e == error.CheckpointCoveredBsetAfterTear or e == error.ChecksumMismatch;
    }

    fn loadLeader(self: *NodeCache, addr: u64, slot: ?ForestSlot) LoadError!?*CachedNode {
        const gpa = self.gpa;
        const layout = self.cfg.layout;
        // The coherent pair, read ONCE and BEFORE the device read (the
        // two-word law): the epoch a node loaded now may claim, and the
        // tail its torn-tail classification uses. Reading it first keeps
        // the stamp conservative.
        const snap = self.env.epoch.loadSnapshot();
        const reader_mode = snap.epoch != epoch_core.unarmed_epoch;
        var attempt: u32 = 0;
        var buf: *SharedBuf = undefined;
        var loaded: node.LoadedNode = undefined;
        while (true) {
            buf = try SharedBuf.createExtent(gpa, layout.node_size);
            errdefer buf.release();
            stats.meta_kv_node_cache_loads.inc();
            try self.loader.readExtent(self.loader.ctx, addr, buf.data);
            loaded = node.verifyNodeExtentScreened(gpa, buf.data, layout, addr, snap.tail, self.screenFor(slot, addr), null) catch |e| {
                // A reader's whole-extent read can race the writer's
                // single `write_at` append and see a torn frame followed
                // by a complete one; bounded re-reads close the window.
                if (reader_mode and attempt < node.READER_LOAD_RETRIES and mayBeWriteRace(e)) {
                    attempt += 1;
                    stats.meta_kv_reader_load_retries.inc();
                    buf.release();
                    continue;
                }
                // A retired extent that reads torn or foreign is its next
                // owner's mid-write: the stale pointer's image is gone
                // either way, never corruption.
                if (self.retired.seqOf(self.io, addr) != null) {
                    buf.release();
                    return null;
                }
                return e;
            };
            break;
        }
        // The check is AFTER the read: a retire during our load means the
        // bytes we hold are the lagging image (retire marks the set BEFORE
        // dropping the mapping, so a loader that missed the map sees it);
        // an image under another seq is a later owner's fresh node, which
        // the publish below unmarks.
        if (self.retired.seqOf(self.io, addr)) |retired_seq| if (retired_seq == loaded.header.node_seq) {
            loaded.deinit(gpa);
            buf.release();
            return null;
        };
        const block_map_leaf = loaded.header.level == 0 and try leafCarriesBlockMap(gpa, &loaded);
        if (block_map_leaf) stats.meta_kv_block_map_leaf_reads.inc();
        const n = try CachedNode.fromLoaded(self, loaded, buf, false);
        errdefer n.release();
        if (slot) |s| n.stampForestSlot(s);
        if (n.level > 0) {
            n.pin();
        } else if (block_map_leaf) {
            n.beginProbation();
        }
        try self.publishStamped(n, snap.epoch);
        stats.meta_kv_node_cache_misses.inc();
        return n;
    }

    /// Does a demand-loaded LEAF carry block-map (kind-7) records — the
    /// probation verdict (charter §5.6 "Tree-7 leaves enter the node cache
    /// on probation")? On a forest every slot-tree node carries header tree
    /// id 0, so the header's KEY BOUNDS classify in O(1): a leaf whose min
    /// or max key is a block-map key carries one; a leaf bounded by two keys
    /// of ONE ino with no kind-7 end carries none (an ino's kinds sort 01 <
    /// 02 < 03 < 07, so its map records would be its max); a leaf spanning
    /// inos is scanned for the first kind-7 key off the loaded image.
    fn leafCarriesBlockMap(gpa: Allocator, loaded: *const node.LoadedNode) Allocator.Error!bool {
        if (loaded.header.tree_id == key.TREE_BLOCK_MAP) return true;
        const min = loaded.header.min_key;
        const max = loaded.header.max_key;
        if (isBlockMapKey(min) or isBlockMapKey(max)) return true;
        if (inoMajorIno(min)) |a| if (inoMajorIno(max)) |b| if (a == b) return false;
        var i: usize = 0;
        while (i < loaded.bsetCount()) : (i += 1) {
            var view = try loaded.bsetAt(gpa, i);
            defer view.deinit(gpa);
            var j: usize = 0;
            while (j < view.len()) : (j += 1) {
                if (isBlockMapKey(view.record(j).key)) return true;
            }
        }
        return false;
    }

    fn isBlockMapKey(k: []const u8) bool {
        return k.len == key.BLOCK_MAP_KEY_LEN and k[0] <= 0x01 and k[key.INO_MAJOR_KIND_OFF] == key.TREE_BLOCK_MAP;
    }

    /// The ino of an ino-major key (a refs key starts with 0x06, a
    /// separator with 0xFF; an ino below 2^57 starts with 0x00 or 0x01).
    fn inoMajorIno(k: []const u8) ?u64 {
        if (k.len <= key.INO_MAJOR_KIND_OFF or k[0] > 0x01) return null;
        return std.mem.readInt(u64, k[0..8], .big);
    }

    /// `tryGet` or `load`, erroring on a retired address — for callers that
    /// resolve through current state by construction.
    pub fn get(self: *NodeCache, addr: u64) ChildError!*CachedNode {
        if (self.tryGet(addr)) |n| return n;
        return (try self.load(addr)) orelse error.RetiredExtent;
    }

    /// Resolve an interior pointer `(child_addr, child_node_seq)`: a seq
    /// mismatch at read is a concurrent SMO ⇒ `error.ReloadParent` (the
    /// traversal reloads the parent snapshot and retries under a
    /// `RetryBudget`).
    pub fn getChild(self: *NodeCache, child_addr: u64, child_node_seq: u64) ChildError!*CachedNode {
        const n = try self.get(child_addr);
        if (n.node_seq != child_node_seq) {
            n.release();
            return error.ReloadParent;
        }
        return n;
    }

    /// Verify a full extent image the caller holds (an SMO successor's
    /// freshly written image, a test's hand-built node) under `slot`'s
    /// screen and build the node for it — stamped with the slot, NOT
    /// published; `publish` maps it. Consumes `buf`.
    pub fn buildNode(self: *NodeCache, addr: u64, buf: *SharedBuf, pinned: bool, slot: ?ForestSlot) LoadError!*CachedNode {
        errdefer buf.release();
        const loaded = try node.verifyNodeExtentScreened(self.gpa, buf.data, self.cfg.layout, addr, self.env.epoch.tail(), self.screenFor(slot, addr), null);
        const n = try CachedNode.fromLoaded(self, loaded, buf, pinned);
        if (slot) |s| n.stampForestSlot(s);
        return n;
    }

    // ---- publish / retire / evict ----

    /// Publish a caller-built node (an SMO successor, a fresh root): it is
    /// this mount's own current state, so it belongs to the epoch in force.
    pub fn publish(self: *NodeCache, n: *CachedNode) Allocator.Error!void {
        return self.publishStamped(n, self.env.epoch.probe());
    }

    /// `publish` with the LOAD epoch stamped explicitly — the demand-page
    /// path: the epoch snapshotted BEFORE the device read, never the
    /// possibly newer one in force now. Replacing a mapping supersedes the
    /// old object and folds its floor into the dying floors (loud if it was
    /// not clean); a vacant insert charges one extent; the extent leaves
    /// `retired`; an evictable node enters the clock; then the sweep runs.
    pub fn publishStamped(self: *NodeCache, n: *CachedNode, epoch: u64) Allocator.Error!void {
        n.epoch_stamp.store(epoch, .monotonic);
        const evictable = !n.isPinned();
        if (try self.mapInsert(n.addr, n)) |old| {
            const outcome = old.state.supersede();
            self.noteNodeDyingFloor(old);
            if (outcome) |o| {
                if (o.was_dirty or o.was_freezing) {
                    // Displaced RAM records cannot be carried here (this is
                    // not the SMO path): loud, and the floor fold above keeps
                    // them replay-covered.
                    log.err("node cache publish over a NON-CLEAN mapping at 0x{x} (was_dirty={} was_freezing={} floor={d}): displaced open-delta records stay replay-covered via the dying-floor clamp", .{ n.addr, o.was_dirty, o.was_freezing, old.dirtyFloor() });
                }
            } else |_| {}
            old.release();
        } else {
            self.cached_bytes.add(self.cfg.layout.node_size);
            _ = self.mapped.fetchAdd(1, .monotonic);
        }
        self.retired.remove(self.io, n.addr);
        if (evictable) try self.clock.push(self.io, self.gpa, n.addr);
        try self.evictToBudget();
    }

    /// Sever an SMO-superseded node: mark its extent retired BEFORE
    /// dropping the mapping (so a racing loader's post-read re-check sees
    /// it), then release the charge. The caller owns the `supersede`
    /// transition and the pending-free of the extent.
    pub fn retire(self: *NodeCache, n: *CachedNode) Allocator.Error!void {
        // The retiring node's floor leaves the live-floor walk with this
        // mapping; its records are durable in the successor images, but
        // their REACHABILITY is not tied down until a ledger record written
        // after this point.
        self.noteNodeDyingFloor(n);
        try self.retired.insert(self.io, self.gpa, n.addr, n.node_seq);
        if (try self.mapRemoveIf(n.addr, n)) {
            self.cached_bytes.sub(self.cfg.layout.node_size);
            _ = self.mapped.fetchSub(1, .monotonic);
        }
    }

    /// A fresh image written to `addr` outside the cache (the migration's
    /// bulk copy) owns the extent: it leaves `retired`, as a publish does.
    pub fn unretire(self: *NodeCache, addr: u64) void {
        self.retired.remove(self.io, addr);
    }

    /// Clock sweep: second-chance FIFO; clean unpinned nodes evict by
    /// dropping the map reference (in-flight readers keep their snapshots
    /// alive); dirty/serializing nodes are pinned by the clean-only CAS;
    /// pinned entries are skipped outright. Bounded to two laps so an
    /// all-pinned cache cannot spin.
    ///
    /// Externally-held nodes are skipped: evicting a node some task still
    /// holds frees NO memory while severing the mapping, which forces the
    /// commit path's resolve → lock → revalidate window into reload-thrash
    /// (the tiny-budget finding). Only what dropping the map reference
    /// would actually free is reclaimed: `refs == 2` (the map's + the
    /// sweep's own probe).
    pub fn evictToBudget(self: *NodeCache) Allocator.Error!void {
        try self.sweepDownTo(self.cfg.budget_bytes, 2 * (self.mapped.load(.monotonic) + 1));
    }

    /// Test seam (`test_seams.evict_clean_before_getxattr`): every clean
    /// unpinned node goes, whatever the budget, so the next leaf read must
    /// reach the device. Two laps over the CLOCK's entries, not the mapped
    /// count: a writing mount's clock carries duplicate entries (every
    /// publish over a standing mapping pushes the address again), and a
    /// sweep bounded by `mapped` spent itself on one hot leaf's duplicates
    /// (F7a: 43k hits, 2 evictions).
    pub fn evictAllClean(self: *NodeCache) Allocator.Error!void {
        try self.sweepDownTo(0, 2 * (self.clock.len(self.io) + 1));
    }

    fn sweepDownTo(self: *NodeCache, target_bytes: u64, attempts_in: usize) Allocator.Error!void {
        var attempts = attempts_in;
        while (self.cached_bytes.load() > target_bytes and attempts > 0) {
            attempts -= 1;
            const addr = self.clock.pop(self.io) orelse break;
            const n = self.tryGetMapped(addr) orelse continue; // stale clock entry
            defer n.release();
            if (n.isPinned()) continue; // pinned entries never re-enter the clock
            // acq_rel swap paired with `touch`'s store: the bit consumed here.
            if (n.ref_bit.swap(false, .acq_rel)) {
                try self.clock.push(self.io, self.gpa, addr); // second chance
                continue;
            }
            if (n.refCount() > 2) {
                try self.clock.push(self.io, self.gpa, addr); // held outside the cache
                continue;
            }
            if (n.state.tryEvict()) {
                // A state-clean node can still carry a floor: threshold
                // maintenance appended its bytes, but only a checkpoint's
                // barrier makes them durable-covered. The floor must survive
                // the eviction.
                self.noteNodeDyingFloor(n);
                if (try self.mapRemoveIf(addr, n)) {
                    self.cached_bytes.sub(self.cfg.layout.node_size);
                    _ = self.mapped.fetchSub(1, .monotonic);
                    stats.meta_kv_node_cache_evictions.inc();
                }
            } else {
                try self.clock.push(self.io, self.gpa, addr); // dirty / serializing: pinned until writeback
            }
        }
    }

    // ---- writeback ----

    /// Append the frozen delta of `n` to its extent tail — the §4.6 pt 1
    /// write OUTSIDE the node lock, on the serialized writeback/SMO task.
    /// `true` = appended (bookkeeping updated, freeze ended); `false` = the
    /// frame does not fit (`NodeFull` downgraded to a signal) — the caller
    /// compacts/splits instead. The frame is planned under a read lock
    /// (RAM only); the device write runs with no lock held.
    pub fn appendFrozen(self: *NodeCache, n: *CachedNode) AppendError!bool {
        const gpa = self.gpa;
        // The frame's stamp is the slot's `(lessee, g)` at THIS write (a
        // per-write copy of the layout: the lease may have moved since
        // the freeze).
        const layout = self.layoutFor(n.forestSlot());
        const io = self.io;
        var plan: node.AppendFrame = undefined;
        var tail: usize = 0;
        {
            const d = n.lockRead(io);
            defer n.unlockRead(io);
            const frozen: FrozenDelta = d.frozen orelse return true;
            tail = d.tail_offset;
            if (tail + frozen.frame_len > layout.node_size) return false;
            const refs = try frozen.refs(gpa);
            defer gpa.free(refs);
            plan = node.appendBset(gpa, layout, .{ .node_addr = n.addr, .node_seq = n.node_seq, .tail_offset = tail }, refs, frozen.horizon, null) catch |e| switch (e) {
                error.NodeFull => return false,
                else => return e,
            };
        }
        defer plan.deinit(gpa);
        try self.loader.appendBset(self.loader.ctx, n.addr, tail, plan.frame);
        {
            const d = n.lockWrite(io);
            defer n.unlockWrite(io);
            d.tail_offset = plan.new_tail;
            if (d.frozen) |*f| f.deinit(gpa);
            d.frozen = null;
            // The promise covers the SMO the node's PENDING bytes need:
            // fitting in place means no SMO is owed and the budget returns.
            if (d.projectedLogEnd(layout, 0) <= layout.node_size) d.releasePromise();
        }
        _ = n.state.endFreeze();
        return true;
    }

    // ---- reader-side revalidation (the epoch stamp machinery) ----

    /// Declare this cache a coherent READER as of ledger record
    /// `ledger_seq` with durable tail `tail`: once per mount.
    pub fn armRevalidation(self: *NodeCache, ledger_seq: u64, tail: u64) error{AlreadyArmed}!void {
        if (!self.env.epoch.arm(ledger_seq)) return error.AlreadyArmed;
        self.env.epoch.advanceTail(tail);
        self.env.gate.setReader();
    }

    pub fn revalidationEpoch(self: *const NodeCache) u64 {
        return self.env.epoch.probe();
    }

    pub fn isRevalidating(self: *const NodeCache) bool {
        return self.env.epoch.isArmed();
    }

    /// Adopt a newer checkpoint and drop every stale-stamped mapping
    /// (pinned roots included: pinning is against eviction, not
    /// staleness). Inert on an un-armed cache and on a non-newer record.
    pub fn revalidate(self: *NodeCache, ledger_seq: u64, tail: u64) RevalidateOutcome {
        var out: RevalidateOutcome = .{ .from_epoch = self.env.epoch.probe(), .epoch = self.env.epoch.probe(), .tail = self.env.epoch.tail() };
        const moved = self.env.epoch.publish(tail, ledger_seq) orelse return out;
        out.advanced = true;
        out.from_epoch = moved.previous;
        out.epoch = moved.new;
        out.tail = self.env.epoch.tail();
        var victims: std.ArrayListUnmanaged(*CachedNode) = .empty;
        defer victims.deinit(self.gpa);
        self.forEachNode(&victims, struct {
            fn collect(list: *std.ArrayListUnmanaged(*CachedNode), n: *CachedNode) void {
                list.append(n.cache.gpa, n.retain()) catch n.release();
            }
        }.collect);
        for (victims.items) |n| {
            defer n.release();
            if (n.epochStamp() == moved.new) {
                out.retained += 1;
                continue;
            }
            if (n.dirtyFloor() != no_floor) {
                out.skipped_dirty += 1;
                revalidate_dirty_skips.fire("a revalidation drop pass met un-durable RAM records");
                continue;
            }
            self.noteNodeDyingFloor(n);
            const removed = self.mapRemoveIf(n.addr, n) catch false;
            if (removed) {
                self.cached_bytes.sub(self.cfg.layout.node_size);
                _ = self.mapped.fetchSub(1, .monotonic);
                out.dropped += 1;
                out.bytes_credited += self.cfg.layout.node_size;
                stats.meta_kv_revalidate_nodes_dropped.inc();
            }
        }
        return out;
    }

    /// Does a mapped node of slot tree `slot` hold records its extent lacks
    /// (a dirty floor)? A slot release's cover precondition (decision 0003
    /// §DI); superseded nodes are their successors' to answer for.
    pub fn holdsDirty(self: *NodeCache, slot: ForestSlot) bool {
        const Find = struct {
            slot: ForestSlot,
            dirty: bool = false,
            fn visit(c: *@This(), n: *CachedNode) void {
                if (c.dirty or n.forestSlot() != c.slot or n.state.isSuperseded()) return;
                c.dirty = n.dirtyFloor() != no_floor;
            }
        };
        var find: Find = .{ .slot = slot };
        self.forEachNode(&find, Find.visit);
        return find.dirty;
    }

    // ---- the recovery's cache barrier (charter §5.5 "Death and recovery") ----

    /// Drop a clean, unfreezing cached mapping for `addr` (e.g. a recycled
    /// extent whose cached image came from another slot or a stale seq before
    /// another node rewrote it on disk). Dirty or freezing nodes stay intact.
    pub fn evictIfClean(self: *NodeCache, addr: u64, n: *CachedNode) bool {
        if (n.dirtyFloor() != no_floor or n.state.isDirty() or n.state.isFreezing()) return false;
        const removed = self.mapRemoveIf(addr, n) catch return false;
        if (removed) {
            self.cached_bytes.sub(self.cfg.layout.node_size);
            _ = self.mapped.fetchSub(1, .monotonic);
            stats.meta_kv_node_cache_evictions.inc();
        }
        return removed;
    }

    /// Drop every mapping of `slot`'s nodes, DIRTY ONES INCLUDED — the
    /// recovery's cache barrier before a root install (a stale image would
    /// fold the dead window onto a base missing the lessee's flushed
    /// bsets; a wire lessee appends into node IMAGES under an unchanged
    /// root pointer) and its rollback's discard (the records a failed
    /// replay folded are the dead ring's, kept by its `Recovering` page
    /// and folded again by the re-run). No dying floor is noted: the
    /// dropped records never rode ring 0. Answers the mappings dropped.
    pub fn discardSlotNodes(self: *NodeCache, slot: ForestSlot) u64 {
        var victims: std.ArrayListUnmanaged(*CachedNode) = .empty;
        defer victims.deinit(self.gpa);
        const Collect = struct {
            list: *std.ArrayListUnmanaged(*CachedNode),
            slot: ForestSlot,
            fn visit(c: @This(), n: *CachedNode) void {
                if (n.forestSlot() != c.slot) return;
                c.list.append(n.cache.gpa, n.retain()) catch n.release();
            }
        };
        self.forEachNode(Collect{ .list = &victims, .slot = slot }, Collect.visit);
        var dropped: u64 = 0;
        for (victims.items) |n| {
            defer n.release();
            // Superseded: a holder's later apply fails revalidation and
            // re-resolves through the installed root.
            _ = n.state.supersede() catch {};
            if (self.mapRemoveIf(n.addr, n) catch false) {
                self.cached_bytes.sub(self.cfg.layout.node_size);
                _ = self.mapped.fetchSub(1, .monotonic);
                dropped += 1;
            }
        }
        return dropped;
    }

    /// Every mapped node discarded (the control tree's included): a
    /// READER adopting a newer checkpoint whole — its nodes are a
    /// projection nothing here dirtied, and the writers appended to leaves
    /// in place under unchanged addresses, so a cached image would serve
    /// the older checkpoint's words. Answers the mappings dropped.
    pub fn discardAllNodes(self: *NodeCache) u64 {
        var victims: std.ArrayListUnmanaged(*CachedNode) = .empty;
        defer victims.deinit(self.gpa);
        const Collect = struct {
            list: *std.ArrayListUnmanaged(*CachedNode),
            fn visit(c: @This(), n: *CachedNode) void {
                c.list.append(n.cache.gpa, n.retain()) catch n.release();
            }
        };
        self.forEachNode(Collect{ .list = &victims }, Collect.visit);
        var dropped: u64 = 0;
        for (victims.items) |n| {
            defer n.release();
            _ = n.state.supersede() catch {};
            if (self.mapRemoveIf(n.addr, n) catch false) {
                self.cached_bytes.sub(self.cfg.layout.node_size);
                _ = self.mapped.fetchSub(1, .monotonic);
                dropped += 1;
            }
        }
        return dropped;
    }

    /// Does any mapped node of `slot` carry un-durable RAM records? The
    /// recovery cycles until none does.
    pub fn slotHasDirty(self: *NodeCache, slot: ForestSlot) bool {
        const Probe = struct {
            slot: ForestSlot,
            dirty: *bool,
            fn visit(p: @This(), n: *CachedNode) void {
                if (n.forestSlot() == p.slot and n.dirtyFloor() != no_floor) p.dirty.* = true;
            }
        };
        var dirty = false;
        self.forEachNode(Probe{ .slot = slot, .dirty = &dirty }, Probe.visit);
        return dirty;
    }

    // ---- the memory budget component ----

    /// Register as a sheddable `mem_budget` component: gauge = this cache's
    /// charge, floor 64 MiB, weight 1, shed = a checkpoint kick (an early
    /// run of the exact drain the cadence performs anyway — never-lossy by
    /// construction: dirty state is flushed, never dropped). A cache that
    /// lives for the process (the tests'); a backend's cache registers
    /// through `KvBackend.budgetComponent`, which survives the swap.
    pub fn registerBudgetComponent(self: *NodeCache, authority: *mem_budget.MemBudget) void {
        authority.register(mem_budget.Component.init(
            "kv_node_cache",
            KV_NODE_CACHE_FLOOR_BYTES,
            KV_NODE_CACHE_SHED_WEIGHT,
            .{ .gauge = &self.cached_bytes },
            .{ .ctx = self, .call = shedHook },
        ));
    }

    /// The shed: count it, remember the target, kick the checkpoint.
    pub fn shed(self: *NodeCache, target: u64) void {
        _ = self.shed_requests.fetchAdd(1, .monotonic);
        self.last_shed_target.store(target, .monotonic);
        if (self.checkpoint_kick) |h| h.call(h.ctx);
    }

    fn shedHook(ctx: *anyopaque, target: u64) void {
        const self: *NodeCache = @ptrCast(@alignCast(ctx));
        self.shed(target);
    }

    pub fn shedRequests(self: *const NodeCache) u64 {
        return self.shed_requests.load(.monotonic);
    }
};

// ---------------------------------------------------------------------------
// Tests — the ported contracts over the in-RAM loader.
// ---------------------------------------------------------------------------

const testing = std.testing;
const InodeValue = rec.InodeValue;
const InodeDelta = rec.InodeDelta;
const Record = rec.Record;

const NODE_SIZE: usize = node.MIN_NODE_SIZE;

fn iv(seed: u64) InodeValue {
    return .{
        .mode = 0o100644 ^ @as(u32, @truncate(seed & 0xFFF)),
        .uid = 1000 +% @as(u32, @truncate(seed)),
        .gid = 2000,
        .nlink = 1,
        .size = seed *% 4096,
        .atime = seed +% 1,
        .mtime = seed +% 2,
        .ctime = seed +% 3,
    };
}

/// A RAM volume + cache; node images are written straight into the volume.
const Vol = struct {
    ram: RamLoader,
    cache: *NodeCache,
    layout: NodeLayout,
    next_seq: u64 = 1,

    fn init(extents: u64, budget_nodes: u64) !Vol {
        const gpa = testing.allocator;
        var ram = try RamLoader.init(gpa, @intCast(extents * NODE_SIZE));
        errdefer ram.deinit(gpa);
        const layout = try NodeLayout.new(NODE_SIZE, null);
        var v: Vol = .{ .ram = ram, .cache = undefined, .layout = layout };
        v.cache = try NodeCache.init(gpa, testing.io, .{
            .layout = layout,
            .heap_base = 0,
            .budget_bytes = budget_nodes * NODE_SIZE,
            // Threshold writeback is a caller's enqueue; these contracts
            // drive freezes explicitly.
            .writeback_delta_bytes = std.math.maxInt(usize),
        }, undefined);
        return v;
    }

    /// The loader binds to the moved-in `ram` field.
    fn arm(self: *Vol) void {
        self.cache.loader = self.ram.loader();
    }

    fn deinit(self: *Vol) void {
        self.cache.deinit();
        self.ram.deinit(testing.allocator);
    }

    fn addrOf(ext: u64) u64 {
        return ext * NODE_SIZE;
    }

    /// Write a node image at extent `ext`: level, bounds, base records.
    fn writeNode(self: *Vol, ext: u64, node_seq: u64, level: u8, min_key: []const u8, max_key: []const u8, records: []const Record) !void {
        const gpa = testing.allocator;
        const refs = try gpa.alloc(RecordRef, records.len);
        defer gpa.free(refs);
        var horizon: u64 = 0;
        for (records, refs) |*r, *o| {
            o.* = r.ref();
            horizon = @max(horizon, r.seq);
        }
        var w = try node.writeNode(gpa, self.layout, .{ .node_addr = addrOf(ext), .node_seq = node_seq, .tree_id = key.KIND_INTERIOR, .level = level, .min_key = min_key, .max_key = max_key }, refs, horizon, null);
        defer w.deinit(gpa);
        self.ram.write(w.node_addr, w.image);
    }

    /// A header-only leaf spanning the whole key space.
    fn writeEmptyLeaf(self: *Vol, ext: u64, node_seq: u64, level: u8) !void {
        try self.writeNode(ext, node_seq, level, "", &key.KEY_SPACE_MAX, &.{});
    }

    /// Apply ONE record through the commit-path shape and return its seq.
    fn apply(self: *Vol, n: *CachedNode, k: []const u8, kind: RecordKind, value: []const u8) !u64 {
        const seq = self.next_seq;
        self.next_seq += 1;
        try applyAt(n, k, kind, value, seq);
        return seq;
    }

    /// `apply` at a chosen seq: an earlier window's record landing after a
    /// later window's (decision 0003 §AW.4's either-order applies).
    /// Both input forms, alternating by seq: the borrowed records the
    /// conveyor applies (`applyLockedRefs`) and the owned ones replay and
    /// the SMO apply — the oracles judge them alike.
    fn applyAt(n: *CachedNode, k: []const u8, kind: RecordKind, value: []const u8, seq: u64) !void {
        const gpa = testing.allocator;
        const r: RecordRef = .{ .key = k, .seq = seq, .kind = kind, .value = value };
        if (seq & 2 != 0) {
            const d = n.lockWrite(testing.io);
            defer n.unlockWrite(testing.io);
            return n.applyLockedRefs(d, &.{r}, seq);
        }
        var recs = [_]OwnedRec{try OwnedRec.fromRecordRef(gpa, r)};
        const d = n.lockWrite(testing.io);
        defer n.unlockWrite(testing.io);
        try n.applyLocked(d, &recs, seq);
    }

    /// Freeze the open delta and append it so its records become
    /// bset-resident; no-op when the overlay is empty.
    fn freezeAndAppend(self: *Vol, n: *CachedNode) !void {
        const had_frozen = blk: {
            const d = n.lockWrite(testing.io);
            defer n.unlockWrite(testing.io);
            break :blk (try n.freezeLocked(d, self.layout)) != null;
        };
        if (had_frozen) try testing.expect(try self.cache.appendFrozen(n));
    }
};

fn expectLive(n: *CachedNode, k: []const u8, want: []const u8) !void {
    const s = n.snapshotLoad();
    defer s.release();
    var l = try s.value.lookup(testing.allocator, k);
    defer l.deinit();
    try testing.expectEqualSlices(u8, want, l.liveValue() orelse return error.TestExpectedLive);
}

fn expectGone(n: *CachedNode, k: []const u8) !void {
    const s = n.snapshotLoad();
    defer s.release();
    var l = try s.value.lookup(testing.allocator, k);
    defer l.deinit();
    try testing.expectEqual(@as(?[]const u8, null), l.liveValue());
}

/// Expect exactly one loud line from `tw`'s next fire: its per-site
/// rate limiter (one line per second) is reset so the contract is
/// deterministic across tests that fire the same site.
fn expectTripwireLog(tw: *counters.Tripwire) void {
    tw.resetLogBudgetForTest();
    log.testing.expectErrorLogs(1);
}

fn decodes() u64 {
    return rec.stats.meta_kv_fold_record_decodes.load();
}

// ---- derivation ties and knobs ----

test "node-cache budget tie: max(budget/16, 512 MiB); MB verbatim > PCT > derived; the registry rows" {
    const GiB = derive.GiB;
    try testing.expectEqual(512 * MiB, DEFAULT_CACHE_BUDGET_BYTES);
    // Below 8 GiB the 512 MiB floor holds (never regress below shipped).
    try testing.expectEqual(512 * MiB, resolveNodeCacheBudget(4 * GiB, null, null));
    try testing.expectEqual(512 * MiB, resolveNodeCacheBudget(8 * GiB, null, null));
    try testing.expectEqual(1 * GiB, resolveNodeCacheBudget(16 * GiB, null, null));
    try testing.expectEqual(derive.tenths(251_000_000_000, 7) / 16, resolveNodeCacheBudget(derive.tenths(251_000_000_000, 7), null, null));
    // Explicit MiB wins verbatim, even below the floor; PCT is of the budget.
    try testing.expectEqual(64 * MiB, resolveNodeCacheBudget(16 * GiB, 64, null));
    try testing.expectEqual(64 * MiB, resolveNodeCacheBudget(16 * GiB, 64, 50));
    try testing.expectEqual(8 * GiB, resolveNodeCacheBudget(16 * GiB, null, 50));
    try testing.expectEqual(16 * GiB, resolveNodeCacheBudget(16 * GiB, null, 100));
    // Multiply-first, as the reference's float form rounds: 4096 × 3 % = 122.88 → 122.
    try testing.expectEqual(@as(u64, 4096 * 3 / 100), resolveNodeCacheBudget(4096, null, 3));
    // Through the registry.
    const mb = knobs.lookup("SQUEEZEFS_META_NODE_CACHE_MB").?;
    try testing.expectEqual(@as(i128, 1), mb.kind.int.lo);
    try testing.expectEqual(knobs.MIB_MAX, mb.kind.int.hi);
    const pct = knobs.lookup("SQUEEZEFS_META_NODE_CACHE_PCT").?;
    try testing.expectEqual(@as(i128, 1), pct.kind.int.lo);
    try testing.expectEqual(@as(i128, 100), pct.kind.int.hi);
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try testing.expectEqual(1 * GiB, nodeCacheBudgetFromEnv(&env, 16 * GiB));
    try env.put("SQUEEZEFS_META_NODE_CACHE_PCT", "25");
    try testing.expectEqual(4 * GiB, nodeCacheBudgetFromEnv(&env, 16 * GiB));
    try env.put("SQUEEZEFS_META_NODE_CACHE_MB", "300");
    try testing.expectEqual(300 * MiB, nodeCacheBudgetFromEnv(&env, 16 * GiB));
}

test "shard count tie: clamp(next_pow2(ceil(nodes / 64)), 16, 4096); 32 at the shipped 512 MiB / 256 KiB posture, the cap at the largest budgets" {
    try testing.expectEqual(@as(usize, 16), shardCount(0));
    try testing.expectEqual(@as(usize, 16), shardCount(1024));
    try testing.expectEqual(@as(usize, 32), shardCount(DEFAULT_CACHE_BUDGET_BYTES / node.DEFAULT_NODE_SIZE));
    try testing.expectEqual(@as(usize, 64), shardCount(2048 + 1));
    try testing.expectEqual(@as(usize, 1024), shardCount(65_536));
    try testing.expectEqual(@as(usize, 4096), shardCount(1 << 24));
    try testing.expectEqual(@as(usize, 4 * counters.max_stripes), MAX_INFLIGHT_LOADS);
    try testing.expectEqual(bset.NODE_PAGE, DEFAULT_WRITEBACK_DELTA_BYTES);
}

// ---- the partitioning gate (kv_node_cache_coherence_tests) ----

fn applyOne(n: *CachedNode, k: []const u8, seq: u64, kind: RecordKind, value: []const u8) ApplyError!void {
    var recs = [_]OwnedRec{OwnedRec.fromRecordRef(testing.allocator, .{ .key = k, .seq = seq, .kind = kind, .value = value }) catch return error.OutOfMemory};
    const d = n.lockWrite(testing.io);
    defer n.unlockWrite(testing.io);
    return n.applyLocked(d, &recs, seq);
}

test "the reader gate: a write mount mutates interior nodes and leaves alike; an armed reader may not mutate any node" {
    var vol = try Vol.init(4, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 1); // interior
    try vol.writeEmptyLeaf(1, 2, 0); // leaf
    const interior = (try vol.cache.load(Vol.addrOf(0))).?;
    defer interior.release();
    const leaf = (try vol.cache.load(Vol.addrOf(1))).?;
    defer leaf.release();
    try testing.expect(interior.isPinned() and !leaf.isPinned());
    try applyOne(interior, "k", 1, .put, "v");
    try applyOne(leaf, "k", 2, .put, "v");
    const before = partition_refusals.load();
    // An armed reader mutates nothing.
    try vol.cache.armRevalidation(1, 0);
    try testing.expectError(error.AlreadyArmed, vol.cache.armRevalidation(2, 0));
    expectTripwireLog(&partition_refusals);
    try testing.expectError(error.ReaderMayNotMutate, applyOne(leaf, "k", 4, .put, "v"));
    try log.testing.expectAllFired();
    expectTripwireLog(&partition_refusals);
    try testing.expectError(error.ReaderMayNotMutate, applyOne(interior, "k", 5, .put, "v"));
    try log.testing.expectAllFired();
    try testing.expectEqual(before + 2, partition_refusals.load());
}

const TestLease = struct {
    verdict: LeaseVerdict,
    fn f(ctx: ?*anyopaque, _: ForestSlot, _: bool) LeaseVerdict {
        const self: *TestLease = @ptrCast(@alignCast(ctx.?));
        return self.verdict;
    }
};

test "a leaf of a slot this mount does not lease is refused typed and counted on the lease tripwire; an allowed slot applies" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    var lease: TestLease = .{ .verdict = .not_leased };
    vol.cache.installLeaseGate(.{ .ctx = &lease, .verdict = TestLease.f });
    leaf.stampForestSlot(key.guestForestSlot(3));
    const before = leaf_lease_refusals.load();
    expectTripwireLog(&leaf_lease_refusals);
    try testing.expectError(error.LeafLeaseRefused, applyOne(leaf, "k", 1, .put, "v"));
    try log.testing.expectAllFired();
    try testing.expectEqual(before + 1, leaf_lease_refusals.load());
    try testing.expect(!leaf.state.isDirty());
    lease.verdict = .allowed;
    try applyOne(leaf, "k", 2, .put, "v");
    try expectLive(leaf, "k", "v");
}

test "an unarmed cache never revalidates and never drops; an advanced epoch drops every stale node including pinned ones and credits exactly; a stale stamp is never served by the hit path" {
    var vol = try Vol.init(4, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 1);
    try vol.writeEmptyLeaf(1, 2, 0);
    try vol.writeEmptyLeaf(2, 3, 0);
    for (0..3) |e| (try vol.cache.load(Vol.addrOf(e))).?.release();
    try testing.expectEqual(@as(u64, 0), vol.cache.revalidationEpoch());
    try testing.expect(!vol.cache.isRevalidating());
    const before = vol.cache.cachedBytes();
    const inert = vol.cache.revalidate(9_999, 4_242);
    try testing.expect(!inert.advanced);
    try testing.expectEqual(@as(u64, 0), inert.dropped);
    try testing.expectEqual(before, vol.cache.cachedBytes());
    for (0..3) |e| try testing.expect(vol.cache.contains(Vol.addrOf(e)));
    // Arm at 1: the mapped nodes carry the unarmed stamp, so they are stale
    // to the hit path now and dropped by the next advance.
    try vol.cache.armRevalidation(1, 10);
    try testing.expectEqual(@as(u64, 10), vol.cache.durableTail());
    const stale0 = stats.meta_kv_revalidate_stale_serves.load();
    try testing.expectEqual(@as(?*CachedNode, null), vol.cache.tryGet(Vol.addrOf(1)));
    try testing.expectEqual(stale0 + 1, stats.meta_kv_revalidate_stale_serves.load());
    // The same record again is inert; a newer one advances and drops all three.
    try testing.expect(!vol.cache.revalidate(1, 10).advanced);
    const out = vol.cache.revalidate(2, 20);
    try testing.expect(out.advanced);
    try testing.expectEqual(@as(u64, 1), out.from_epoch);
    try testing.expectEqual(@as(u64, 2), out.epoch);
    try testing.expectEqual(@as(u64, 3), out.dropped);
    try testing.expectEqual(@as(u64, 3 * NODE_SIZE), out.bytes_credited);
    try testing.expectEqual(@as(u64, 0), out.skipped_dirty);
    try testing.expectEqual(@as(u64, 0), vol.cache.cachedBytes());
    for (0..3) |e| try testing.expect(!vol.cache.contains(Vol.addrOf(e)));
    // A reload under the new epoch is current (stamped 2) and served.
    const n = (try vol.cache.load(Vol.addrOf(1))).?;
    defer n.release();
    try testing.expectEqual(@as(u64, 2), n.epochStamp());
    const hit = vol.cache.tryGet(Vol.addrOf(1)).?;
    hit.release();
}

// ---- D7 slimming (kv_fold_slimming_tests) ----

test "overlay head serves the hot parent probe with zero decodes, and follows every later apply" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    const k = key.inodeKey(42);
    const base = iv(7);
    _ = try vol.apply(leaf, &k, .put, &base.encode());
    var expected = base;
    var t: u64 = 1;
    while (t <= 5) : (t += 1) {
        const d = InodeDelta.times(1000 + t, 2000 + t);
        d.apply(&expected);
        _ = try vol.apply(leaf, &k, .delta, d.encode().slice());
    }
    const s = leaf.snapshotLoad();
    defer s.release();
    const d0 = decodes();
    const h0 = snapshot.stats.meta_kv_fold_head_serves.load();
    var got = try s.value.lookup(testing.allocator, &k);
    defer got.deinit();
    try testing.expectEqualSlices(u8, &expected.encode(), got.liveValue().?);
    try testing.expectEqual(h0 + 1, snapshot.stats.meta_kv_fold_head_serves.load());
    try testing.expectEqual(d0, decodes());
    // The head follows the next apply (one fold at write, N free reads).
    const dc = InodeDelta.ctime(9999);
    dc.apply(&expected);
    _ = try vol.apply(leaf, &k, .delta, dc.encode().slice());
    const s2 = leaf.snapshotLoad();
    defer s2.release();
    const d1 = decodes();
    var got2 = try s2.value.lookup(testing.allocator, &k);
    defer got2.deinit();
    try testing.expectEqualSlices(u8, &expected.encode(), got2.liveValue().?);
    try testing.expectEqual(d1, decodes());
}

test "overlay head serves a tombstone and a plain Put decode-free; a re-Put after a Delete is live again" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    const k = key.inodeKey(5);
    _ = try vol.apply(leaf, &k, .put, &iv(1).encode());
    _ = try vol.apply(leaf, &k, .delta, InodeDelta.times(3, 4).encode().slice());
    _ = try vol.apply(leaf, &k, .delete, "");
    const d0 = decodes();
    try expectGone(leaf, &k);
    try testing.expectEqual(d0, decodes());
    _ = try vol.apply(leaf, &k, .put, &iv(9).encode());
    try expectLive(leaf, &k, &iv(9).encode());
    try testing.expectEqual(d0, decodes());
    // An orphan delta (no base) folds to absent on its head too.
    const k2 = key.inodeKey(6);
    _ = try vol.apply(leaf, &k2, .delta, InodeDelta.ctime(1).encode().slice());
    try expectGone(leaf, &k2);
}

test "memo serves the second fold of a bset-resident key; the memo dies with the snapshot at the next swap" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    const k = key.inodeKey(77);
    const base = iv(11);
    _ = try vol.apply(leaf, &k, .put, &base.encode());
    var expected = base;
    var t: u64 = 1;
    while (t <= 4) : (t += 1) {
        const d = InodeDelta.times(t, 100 + t);
        d.apply(&expected);
        _ = try vol.apply(leaf, &k, .delta, d.encode().slice());
    }
    try vol.freezeAndAppend(leaf);
    const s = leaf.snapshotLoad();
    defer s.release();
    try testing.expectEqual(@as(usize, 0), s.value.overlayLen());
    const m0_hit = snapshot.stats.meta_kv_fold_memo_hits.load();
    const m0_miss = snapshot.stats.meta_kv_fold_memo_misses.load();
    var first = try s.value.lookup(testing.allocator, &k);
    defer first.deinit();
    try testing.expectEqualSlices(u8, &expected.encode(), first.liveValue().?);
    try testing.expectEqual(m0_miss + 1, snapshot.stats.meta_kv_fold_memo_misses.load());
    const d0 = decodes();
    var second = try s.value.lookup(testing.allocator, &k);
    defer second.deinit();
    try testing.expectEqualSlices(u8, &expected.encode(), second.liveValue().?);
    try testing.expectEqual(m0_hit + 1, snapshot.stats.meta_kv_fold_memo_hits.load());
    try testing.expectEqual(d0, decodes());
    // An apply to ANY key publishes a fresh snapshot whose memo starts empty.
    _ = try vol.apply(leaf, &key.inodeKey(78), .put, &iv(1).encode());
    const fresh = leaf.snapshotLoad();
    defer fresh.release();
    const m1_miss = snapshot.stats.meta_kv_fold_memo_misses.load();
    var refold = try fresh.value.lookup(testing.allocator, &k);
    defer refold.deinit();
    try testing.expectEqualSlices(u8, &expected.encode(), refold.liveValue().?);
    try testing.expectEqual(m1_miss + 1, snapshot.stats.meta_kv_fold_memo_misses.load());
}

test "memo probes are race-free across threads: concurrent lookups of one snapshot agree and the memo charge stays inside the fixed bound" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    // 16 bset-resident delta chains: more keys than memo cells.
    var expected: [16][rec.INODE_VALUE_LEN]u8 = undefined;
    for (0..16) |ino| {
        const k = key.inodeKey(ino);
        const base = iv(ino + 1);
        _ = try vol.apply(leaf, &k, .put, &base.encode());
        var want = base;
        var t: u64 = 1;
        while (t <= 3) : (t += 1) {
            const d = InodeDelta.times(ino * 10 + t, ino * 20 + t);
            d.apply(&want);
            _ = try vol.apply(leaf, &k, .delta, d.encode().slice());
        }
        expected[ino] = want.encode();
    }
    try vol.freezeAndAppend(leaf);
    const s = leaf.snapshotLoad();
    defer s.release();
    const g0 = snapshot.stats.meta_kv_fold_memo_bytes.load();
    const h0 = snapshot.stats.meta_kv_fold_memo_hits.load();
    const Worker = struct {
        fn run(snap: *Arc(NodeSnapshot), want: *const [16][rec.INODE_VALUE_LEN]u8, w: usize) !void {
            for (0..500) |i| {
                const ino = (i + w) % 16;
                var got = try snap.value.lookup(testing.allocator, &key.inodeKey(ino));
                defer got.deinit();
                try testing.expectEqualSlices(u8, &want[ino], got.liveValue().?);
            }
        }
    };
    var ts: [8]std.Thread = undefined;
    for (&ts, 0..) |*t, w| t.* = try std.Thread.spawn(.{}, Worker.run, .{ s, &expected, w });
    for (ts) |t| t.join();
    const populated = snapshot.stats.meta_kv_fold_memo_bytes.load() - g0;
    try testing.expect(populated > 0);
    try testing.expect(populated <= snapshot.FOLD_MEMO_CAPACITY * 512);
    try testing.expectEqual(snapshot.FOLD_MEMO_CAPACITY, s.value.memo.populated());
    try testing.expect(snapshot.stats.meta_kv_fold_memo_hits.load() > h0);
}

test "a mid-range rollback removal folds exactly: the stale head above the removed record is invalidated" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    const k = key.inodeKey(5);
    const base = iv(1);
    _ = try vol.apply(leaf, &k, .put, &base.encode());
    const d_failing = InodeDelta.times(111, 222);
    const s_failing = try vol.apply(leaf, &k, .delta, d_failing.encode().slice());
    const d_newer = InodeDelta.ctime(999);
    _ = try vol.apply(leaf, &k, .delta, d_newer.encode().slice());
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expectEqual(@as(usize, 1), try leaf.removeOverlayRecordsLocked(d, &k, SeqSpan.stamped(s_failing, 1)));
    }
    var expected = base;
    d_newer.apply(&expected);
    try expectLive(leaf, &k, &expected.encode());
    try expectLive(leaf, &k, &expected.encode());
    const d_after = InodeDelta.times(333, 444);
    _ = try vol.apply(leaf, &k, .delta, d_after.encode().slice());
    d_after.apply(&expected);
    try expectLive(leaf, &k, &expected.encode());
}

test "a rollback that empties the overlay leaves a DIRTY word with nothing to write: the next freeze closes it (Clean, evictable) instead of re-collecting the node forever" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    const k = key.inodeKey(5);
    const s = try vol.apply(leaf, &k, .put, &iv(1).encode());
    try testing.expect(leaf.state.isDirty());
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expectEqual(@as(usize, 1), try leaf.removeOverlayRecordsLocked(d, &k, SeqSpan.stamped(s, 1)));
        try testing.expect(leaf.state.isDirty());
        // The flush pass's freeze: nothing to write — and the word is closed.
        const ff = try leaf.flushFreezeLocked(d, vol.layout);
        try testing.expect(!ff.frozen);
        try testing.expect(!leaf.state.isDirty());
        try testing.expect(!leaf.state.isFreezing());
    }
    try testing.expectEqual(no_floor, leaf.dirtyFloor());
    try testing.expect(leaf.state.tryEvict());
}

const Mirror = struct { r: Record, frozen: bool = false, removed: bool = false };

/// The by-seq oracle: the surviving mirror records of `k`, newest seq
/// first (stable on ties), folded from scratch — the charter's per-key
/// last-writer-wins by record seq, whatever order the records were applied
/// in.
fn oracleFold(gpa: Allocator, mirror: []const Mirror, k: []const u8) !rec.Folded {
    var survivors: std.ArrayListUnmanaged(RecordRef) = .empty;
    defer survivors.deinit(gpa);
    for (mirror) |m| {
        if (!m.removed and std.mem.eql(u8, m.r.key, k)) try survivors.append(gpa, m.r.ref());
    }
    std.sort.block(RecordRef, survivors.items, {}, struct {
        fn newer(_: void, a: RecordRef, b: RecordRef) bool {
            return a.seq > b.seq;
        }
    }.newer);
    return rec.foldNewestFirst(gpa, survivors.items);
}

fn expectOracle(gpa: Allocator, leaf: *CachedNode, mirror: []const Mirror, k: []const u8) !void {
    var want = try oracleFold(gpa, mirror, k);
    defer want.deinit(gpa);
    const s = leaf.snapshotLoad();
    defer s.release();
    var got1 = try s.value.lookup(gpa, k);
    defer got1.deinit();
    var got2 = try s.value.lookup(gpa, k);
    defer got2.deinit();
    if (want.liveValue()) |wv| {
        try testing.expectEqualSlices(u8, wv, got1.liveValue() orelse return error.TestExpectedLive);
        try testing.expectEqualSlices(u8, wv, got2.liveValue() orelse return error.TestExpectedLive);
    } else {
        try testing.expectEqual(@as(?[]const u8, null), got1.liveValue());
        try testing.expectEqual(@as(?[]const u8, null), got2.liveValue());
    }
}

test "property: over random histories (puts, deltas, deletes, freezes, rollback removals, and records applied BELOW the newest seq — an earlier window landing after a later one, across a freeze) head and memo serves equal the by-seq fold" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xd7_f01d);
    const rnd = prng.random();
    var case: usize = 0;
    while (case < 64) : (case += 1) {
        var vol = try Vol.init(2, 8);
        defer vol.deinit();
        vol.arm();
        try vol.writeEmptyLeaf(0, 1, 0);
        const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
        defer leaf.release();
        var mirror: std.ArrayListUnmanaged(Mirror) = .empty;
        defer {
            for (mirror.items) |*m| m.r.deinit(gpa);
            mirror.deinit(gpa);
        }
        // Every minted seq is even; a straggler takes an odd seq below the
        // mint — a window reserved earlier whose apply came later (§AW.4).
        vol.next_seq = 2;
        var stragglers: std.ArrayListUnmanaged(u64) = .empty;
        defer stragglers.deinit(gpa);
        const ops = 1 + rnd.uintLessThan(usize, 48);
        for (0..ops) |_| {
            const kidx = rnd.uintLessThan(u64, 4);
            const k = key.inodeKey(kidx);
            switch (rnd.uintLessThan(u8, 8)) {
                0 => {
                    const v = iv(rnd.int(u64)).encode();
                    const seq = try vol.apply(leaf, &k, .put, &v);
                    vol.next_seq += 1;
                    try mirror.append(gpa, .{ .r = try Record.put(gpa, &k, seq, &v) });
                },
                1 => {
                    const t = rnd.int(u64);
                    const d = InodeDelta.times(t, t +% 1);
                    const seq = try vol.apply(leaf, &k, .delta, d.encode().slice());
                    vol.next_seq += 1;
                    try mirror.append(gpa, .{ .r = try Record.delta(gpa, &k, seq, d) });
                },
                2 => {
                    const d = InodeDelta.ctime(rnd.int(u64));
                    const seq = try vol.apply(leaf, &k, .delta, d.encode().slice());
                    vol.next_seq += 1;
                    try mirror.append(gpa, .{ .r = try Record.delta(gpa, &k, seq, d) });
                },
                3 => {
                    const seq = try vol.apply(leaf, &k, .delete, "");
                    vol.next_seq += 1;
                    try mirror.append(gpa, .{ .r = try Record.delete(gpa, &k, seq) });
                },
                4 => {
                    try vol.freezeAndAppend(leaf);
                    for (mirror.items) |*m| if (!m.removed) {
                        m.frozen = true;
                    };
                },
                5, 6 => {
                    // The straggler: an unused odd seq below the mint, a
                    // Δtime merge (the one record class two in-flight
                    // windows share, §AW.4) or a Put.
                    if (vol.next_seq < 4) continue;
                    const seq = 1 + 2 * rnd.uintLessThan(u64, (vol.next_seq - 2) / 2);
                    if (std.mem.indexOfScalar(u64, stragglers.items, seq) != null) continue;
                    try stragglers.append(gpa, seq);
                    if (rnd.boolean()) {
                        const t = rnd.int(u64);
                        const d = InodeDelta.times(t, t +% 1);
                        try Vol.applyAt(leaf, &k, .delta, d.encode().slice(), seq);
                        try mirror.append(gpa, .{ .r = try Record.delta(gpa, &k, seq, d) });
                    } else {
                        const v = iv(rnd.int(u64)).encode();
                        try Vol.applyAt(leaf, &k, .put, &v, seq);
                        try mirror.append(gpa, .{ .r = try Record.put(gpa, &k, seq, &v) });
                    }
                },
                else => {
                    // The depth-newest LIVE overlay record of this key.
                    var cands: [64]usize = undefined;
                    var nc: usize = 0;
                    for (mirror.items, 0..) |m, i| {
                        if (!m.frozen and !m.removed and std.mem.eql(u8, m.r.key, &k) and nc < cands.len) {
                            cands[nc] = i;
                            nc += 1;
                        }
                    }
                    if (nc == 0) continue;
                    const depth = rnd.uintLessThan(usize, 3);
                    const pick = cands[nc - 1 - (depth % nc)];
                    const seq = mirror.items[pick].r.seq;
                    const d = leaf.lockWrite(testing.io);
                    const removed = try leaf.removeOverlayRecordsLocked(d, &k, SeqSpan.stamped(seq, 1));
                    leaf.unlockWrite(testing.io);
                    try testing.expectEqual(@as(usize, 1), removed);
                    mirror.items[pick].removed = true;
                },
            }
            // After every step: each key's lookup (a head serve, a memo
            // hit or a cold fold) is the by-seq fold.
            for (0..4) |ki| try expectOracle(gpa, leaf, mirror.items, &key.inodeKey(ki));
        }
    }
}

test "an overlay record BELOW a frozen base record of its key — §AW.4's either-order applies with the checkpointer's freeze between them: the lookup, the Δ apply's fold-below and the head shortcut order the two sources by seq (a head serves only above everything the base holds); the straggler neither trips the fold's newest-first contract nor serves a stale head" {
    const gpa = testing.allocator;
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    var mirror: std.ArrayListUnmanaged(Mirror) = .empty;
    defer {
        for (mirror.items) |*m| m.r.deinit(gpa);
        mirror.deinit(gpa);
    }
    const S = struct {
        fn step(m: *std.ArrayListUnmanaged(Mirror), l: *CachedNode, k: []const u8, kind: RecordKind, seq: u64, d: ?InodeDelta, v: ?InodeValue) !void {
            const g = testing.allocator;
            switch (kind) {
                .put => {
                    const enc = v.?.encode();
                    try Vol.applyAt(l, k, .put, &enc, seq);
                    try m.append(g, .{ .r = try Record.put(g, k, seq, &enc) });
                },
                .delta => {
                    try Vol.applyAt(l, k, .delta, d.?.encode().slice(), seq);
                    try m.append(g, .{ .r = try Record.delta(g, k, seq, d.?) });
                },
                .delete => unreachable,
            }
        }
    };
    // The head shortcut: the straggler lands with a head, then a newer Δ
    // rides on it while a base record (seq 210) lies between the two —
    // the head must not be the Δ's `prev` (the fold would skip Δ210's
    // mtime), and the straggler's own head must not serve while the base
    // is newer.
    const k2 = key.inodeKey(8);
    try S.step(&mirror, leaf, &k2, .put, 11, null, iv(2));
    try vol.freezeAndAppend(leaf);
    try S.step(&mirror, leaf, &k2, .delta, 210, InodeDelta.times(210, 211), null);
    try vol.freezeAndAppend(leaf);
    const above0 = snapshot.stats.meta_kv_fold_base_above.load();
    const apply_above0 = stats.meta_kv_apply_base_above.load();
    const between0 = stats.meta_kv_apply_base_between.load();
    try S.step(&mirror, leaf, &k2, .delta, 110, InodeDelta.ctime(110), null);
    try testing.expectEqual(apply_above0 + 1, stats.meta_kv_apply_base_above.load());
    try expectOracle(gpa, leaf, mirror.items, &k2);
    try testing.expectEqual(above0 + 2, snapshot.stats.meta_kv_fold_base_above.load());
    try S.step(&mirror, leaf, &k2, .delta, 310, InodeDelta.ctime(310), null);
    try testing.expectEqual(between0 + 1, stats.meta_kv_apply_base_between.load());
    try expectOracle(gpa, leaf, mirror.items, &k2);
    // 310 is above everything in the base: its head serves again.
    try testing.expectEqual(above0 + 2, snapshot.stats.meta_kv_fold_base_above.load());
    // The fold's input contract: base [200, 10], overlay [300] with a
    // head; the straggler 100 lands below 300 and clears its head; the
    // next read gathers overlay-then-base — [300, 100, 200, 10] is not
    // newest-first — and the next Δ's fold-below walks the same shape.
    const k = key.inodeKey(7);
    try S.step(&mirror, leaf, &k, .put, 10, null, iv(1));
    try vol.freezeAndAppend(leaf);
    try S.step(&mirror, leaf, &k, .delta, 200, InodeDelta.times(200, 201), null);
    try vol.freezeAndAppend(leaf);
    try S.step(&mirror, leaf, &k, .delta, 300, InodeDelta.ctime(300), null);
    try expectOracle(gpa, leaf, mirror.items, &k);
    try S.step(&mirror, leaf, &k, .delta, 100, InodeDelta.times(100, 101), null);
    try expectOracle(gpa, leaf, mirror.items, &k);
    try S.step(&mirror, leaf, &k, .delta, 400, InodeDelta.ctime(400), null);
    try expectOracle(gpa, leaf, mirror.items, &k);
    // A freeze of the inverted overlay, then more of both: the index
    // orders by seq whatever frame a record reached the device in.
    try vol.freezeAndAppend(leaf);
    try S.step(&mirror, leaf, &k, .delta, 150, InodeDelta.ctime(150), null);
    try S.step(&mirror, leaf, &k, .delta, 500, InodeDelta.times(500, 501), null);
    try expectOracle(gpa, leaf, mirror.items, &k);
    try expectOracle(gpa, leaf, mirror.items, &k2);
    // The reload from the device agrees: the straggler's frame is newer
    // than the frame holding the record that outranks it.
    try vol.freezeAndAppend(leaf);
    _ = vol.cache.discardAllNodes();
    const reloaded = (try vol.cache.load(Vol.addrOf(0))).?;
    defer reloaded.release();
    try expectOracle(gpa, reloaded, mirror.items, &k);
    try expectOracle(gpa, reloaded, mirror.items, &k2);
}

// ---- §5.7 accounting and eviction ----

/// The base index's charge of `n`'s CURRENT snapshot.
fn indexCharge(n: *CachedNode) u64 {
    const s = n.snapshotLoad();
    defer s.release();
    return s.value.base.value.charged;
}

test "a node's charge is extent + base index + overlay (incl. heads) + memo; freezing moves the overlay charge into the extended index's arrays; a dead snapshot's memo bytes leave the gauge exactly" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    const extent_only = vol.cache.cachedBytes();
    // A header-only leaf indexes nothing: the extent is the whole charge.
    try testing.expectEqual(@as(u64, 0), indexCharge(leaf));
    try testing.expectEqual(@as(u64, NODE_SIZE), extent_only);
    const k = key.inodeKey(9);
    _ = try vol.apply(leaf, &k, .put, &iv(2).encode());
    var t: u64 = 1;
    while (t <= 8) : (t += 1) _ = try vol.apply(leaf, &k, .delta, InodeDelta.times(t, t).encode().slice());
    const with_overlay = vol.cache.cachedBytes();
    try testing.expect(with_overlay > extent_only);
    try vol.freezeAndAppend(leaf);
    const after_freeze = vol.cache.cachedBytes();
    try testing.expect(after_freeze < with_overlay);
    // The nine frozen records (the Put and the deltas newer than it) are
    // now the extended index's entries over one source; the superseded
    // index died with its snapshot.
    try testing.expectEqual(RecordIndex.indexBytes(9, 1), indexCharge(leaf));
    try testing.expectEqual(NODE_SIZE + indexCharge(leaf), after_freeze);
    const g0 = snapshot.stats.meta_kv_fold_memo_bytes.load();
    const s = leaf.snapshotLoad();
    var l = try s.value.lookup(testing.allocator, &k);
    l.deinit();
    const with_memo = vol.cache.cachedBytes();
    const gauge_delta = snapshot.stats.meta_kv_fold_memo_bytes.load() - g0;
    try testing.expect(gauge_delta > 0);
    try testing.expectEqual(after_freeze + gauge_delta, with_memo);
    s.release();
    _ = try vol.apply(leaf, &key.inodeKey(10), .put, &iv(1).encode());
    try testing.expectEqual(g0, snapshot.stats.meta_kv_fold_memo_bytes.load());
}

test "tiny-budget churn keeps the memo gauge bounded through eviction; the budget converges; every memo byte leaves at teardown" {
    const gpa = testing.allocator;
    const EXTENTS: u64 = 48;
    const BUDGET_NODES: u64 = 4;
    var vol = try Vol.init(EXTENTS, BUDGET_NODES);
    vol.arm();
    for (0..EXTENTS) |ext| {
        const ino = 1000 + ext;
        var records = [_]Record{
            try Record.put(gpa, &key.inodeKey(ino), ext * 10 + 1, &iv(ino).encode()),
            try Record.delta(gpa, &key.inodeKey(ino), ext * 10 + 2, InodeDelta.times(1, 1)),
            try Record.delta(gpa, &key.inodeKey(ino), ext * 10 + 3, InodeDelta.times(2, 2)),
            try Record.delta(gpa, &key.inodeKey(ino), ext * 10 + 4, InodeDelta.times(3, 3)),
        };
        defer rec.deinitRecords(gpa, &records);
        try vol.writeNode(ext, ext + 1, 0, &key.inodeKey(ino), &key.inodeKey(ino), &records);
    }
    const g0 = snapshot.stats.meta_kv_fold_memo_bytes.load();
    var peak: u64 = 0;
    for (0..3) |_| {
        for (0..EXTENTS) |ext| {
            const n = (try vol.cache.load(Vol.addrOf(ext))).?;
            defer n.release();
            var want = iv(1000 + ext);
            var t: u64 = 1;
            while (t <= 3) : (t += 1) InodeDelta.times(t, t).apply(&want);
            try expectLive(n, &key.inodeKey(1000 + ext), &want.encode());
            try expectLive(n, &key.inodeKey(1000 + ext), &want.encode());
            peak = @max(peak, snapshot.stats.meta_kv_fold_memo_bytes.load() - g0);
        }
    }
    try testing.expect(peak > 0);
    try testing.expect(peak <= snapshot.FOLD_MEMO_CAPACITY * 512 * (BUDGET_NODES + 4));
    try testing.expect(vol.cache.cachedBytes() <= (BUDGET_NODES + 2) * NODE_SIZE);
    try testing.expect(stats.meta_kv_node_cache_evictions.load() > 0);
    // Quiescence: tearing the cache down releases every mapped snapshot —
    // the gauge returns to its baseline (deinit-owned, leak-free).
    vol.deinit();
    try testing.expectEqual(g0, snapshot.stats.meta_kv_fold_memo_bytes.load());
}

test "eviction skips externally held nodes (evicting them frees nothing) and reclaims them once released" {
    var vol = try Vol.init(8, 1);
    defer vol.deinit();
    vol.arm();
    for (0..6) |ext| {
        const ino = 100 + ext;
        var records = [_]Record{try Record.put(testing.allocator, &key.inodeKey(ino), 1, &iv(ino).encode())};
        defer rec.deinitRecords(testing.allocator, &records);
        try vol.writeNode(ext, ext + 1, 0, &key.inodeKey(ino), &key.inodeKey(ino), &records);
    }
    const held = (try vol.cache.load(Vol.addrOf(0))).?;
    for (1..6) |ext| (try vol.cache.load(Vol.addrOf(ext))).?.release();
    try testing.expect(vol.cache.contains(held.addr));
    try testing.expect(!held.state.isSuperseded());
    try expectLive(held, &key.inodeKey(100), &iv(100).encode());
    held.release();
    var lap: usize = 0;
    while (lap < 4) : (lap += 1) {
        for (1..6) |ext| (try vol.cache.load(Vol.addrOf(ext))).?.release();
        if (!vol.cache.contains(0)) break;
    }
    try testing.expect(!vol.cache.contains(0));
}

test "evictAllClean (the F7a seam) evicts every clean leaf whatever the budget and whatever its ref bit; the pinned interior and a dirty leaf stay" {
    var vol = try Vol.init(8, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 1); // the pinned interior
    for (1..6) |ext| {
        const ino = ext;
        var records = [_]Record{try Record.put(testing.allocator, &key.inodeKey(ino), 1, &iv(ino).encode())};
        defer rec.deinitRecords(testing.allocator, &records);
        try vol.writeNode(ext, ext + 1, 0, &key.inodeKey(ino), &key.inodeKey(ino), &records);
    }
    for (0..6) |ext| (try vol.cache.load(Vol.addrOf(ext))).?.release();
    // Every leaf was just touched (its ref bit set) and fits the budget.
    try testing.expectEqual(@as(usize, 6), vol.cache.mappedCount());
    const dirty = (try vol.cache.load(Vol.addrOf(5))).?;
    _ = try vol.apply(dirty, &key.inodeKey(5), .put, &iv(999_999).encode());
    try testing.expect(dirty.state.isDirty());
    dirty.release();
    const ev0 = stats.meta_kv_node_cache_evictions.load();
    try vol.cache.evictAllClean();
    try testing.expectEqual(ev0 + 4, stats.meta_kv_node_cache_evictions.load());
    for (1..5) |ext| try testing.expect(!vol.cache.contains(Vol.addrOf(ext)));
    try testing.expect(vol.cache.contains(Vol.addrOf(0)));
    try testing.expect(vol.cache.contains(Vol.addrOf(5)));
    // A second sweep right after a touch evicts again: the seam runs on
    // every getxattr.
    (try vol.cache.load(Vol.addrOf(1))).?.release();
    try vol.cache.evictAllClean();
    try testing.expect(!vol.cache.contains(Vol.addrOf(1)));
    // The clock of a mount that has been writing carries duplicate entries
    // (every publish over a standing mapping pushes the address again), so
    // a sweep bounded by the mapped count spends itself on one hot leaf's
    // duplicates and never reaches the others (F7a: 43k hits, 2 evictions).
    for (1..5) |ext| (try vol.cache.load(Vol.addrOf(ext))).?.release();
    for (0..64) |_| try vol.cache.clock.push(vol.cache.io, vol.cache.gpa, Vol.addrOf(1));
    try vol.cache.evictAllClean();
    for (1..5) |ext| try testing.expect(!vol.cache.contains(Vol.addrOf(ext)));
}

test "eviction respects the budget, pins dirty and interior nodes, and a held snapshot keeps serving" {
    var vol = try Vol.init(32, 4);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 1); // the pinned interior
    for (1..32) |ext| {
        const ino = ext;
        var records = [_]Record{try Record.put(testing.allocator, &key.inodeKey(ino), 1, &iv(ino).encode())};
        defer rec.deinitRecords(testing.allocator, &records);
        try vol.writeNode(ext, ext + 1, 0, &key.inodeKey(ino), &key.inodeKey(ino), &records);
    }
    (try vol.cache.load(Vol.addrOf(0))).?.release();
    const held_leaf = (try vol.cache.load(Vol.addrOf(17))).?;
    const held_snap = held_leaf.snapshotLoad();
    held_leaf.release();
    const ev0 = stats.meta_kv_node_cache_evictions.load();
    for (1..32) |ext| (try vol.cache.load(Vol.addrOf(ext))).?.release();
    try testing.expect(stats.meta_kv_node_cache_evictions.load() > ev0);
    try testing.expect(vol.cache.cachedBytes() <= 6 * NODE_SIZE);
    // The held snapshot serves by refcount, evicted or not.
    var l = try held_snap.value.lookup(testing.allocator, &key.inodeKey(17));
    defer l.deinit();
    try testing.expectEqualSlices(u8, &iv(17).encode(), l.liveValue().?);
    held_snap.release();
    // The interior stays mapped; the mapped census and the extent arithmetic agree.
    try testing.expect(vol.cache.contains(Vol.addrOf(0)));
    try testing.expectEqual(@as(u64, 1), vol.cache.pinned_nodes.load());
    try testing.expect(vol.cache.mappedCount() >= 1 and vol.cache.mappedCount() <= 6);
    try testing.expectEqual(Vol.addrOf(17), vol.cache.extentAddr(17));
    try testing.expectEqual(@as(u64, 17), vol.cache.addrExtent(Vol.addrOf(17)));
    try testing.expectEqual(NODE_SIZE, vol.cache.config().layout.node_size);
    // Dirty pinning: a dirty leaf survives the sweep.
    const dirty = (try vol.cache.load(Vol.addrOf(5))).?;
    _ = try vol.apply(dirty, &key.inodeKey(5), .put, &iv(999_999).encode());
    try testing.expect(dirty.state.isDirty());
    dirty.release();
    for (1..32) |ext| (try vol.cache.load(Vol.addrOf(ext))).?.release();
    try testing.expect(vol.cache.contains(Vol.addrOf(5)));
    const again = vol.cache.tryGet(Vol.addrOf(5)).?;
    defer again.release();
    try expectLive(again, &key.inodeKey(5), &iv(999_999).encode());
}

test "a dirty-floor node that leaves the map folds its floor into the dying floors; take drains, restore folds back" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    _ = try vol.apply(leaf, "k", .put, "v");
    try testing.expectEqual(@as(u64, 1), leaf.dirtyFloor());
    try testing.expectEqual(no_floor, vol.cache.takeDyingFloors());
    try vol.cache.retire(leaf);
    try testing.expect(!vol.cache.contains(Vol.addrOf(0)));
    try testing.expectEqual(@as(?*CachedNode, null), try vol.cache.load(Vol.addrOf(0)));
    try testing.expectEqual(@as(u64, 1), vol.cache.takeDyingFloors());
    try testing.expectEqual(no_floor, vol.cache.takeDyingFloors());
    vol.cache.restoreDyingFloors(1);
    try testing.expectEqual(@as(u64, 1), vol.cache.takeDyingFloors());
    // Take / restore of the node's own floor.
    try testing.expectEqual(@as(u64, 1), leaf.takeDirtyFloor());
    try testing.expectEqual(no_floor, leaf.dirtyFloor());
    leaf.restoreDirtyFloor(1);
    try testing.expectEqual(@as(u64, 1), leaf.dirtyFloor());
    leaf.release();
}

test "a retired extent reused by ANOTHER appender loads its fresh image: the mark names the lagging node's seq, so only that image stays refused" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    try vol.cache.retire(leaf);
    leaf.release();
    // The lagging image (node_seq 1) stays refused: a stale pointer never
    // serves it.
    try testing.expectEqual(@as(?*CachedNode, null), try vol.cache.load(Vol.addrOf(0)));
    // The allocator freed the extent and a grant handed it to a joined
    // appender, whose write of a fresh node (its own seq space; no two
    // nodes ever carry one seq) this cache never saw: that image is live.
    var records = [_]Record{try Record.put(testing.allocator, &key.inodeKey(7), 2, &iv(7).encode())};
    defer rec.deinitRecords(testing.allocator, &records);
    try vol.writeNode(0, 1 << 40, 0, &key.inodeKey(7), &key.inodeKey(7), &records);
    const fresh = (try vol.cache.load(Vol.addrOf(0))).?;
    defer fresh.release();
    try testing.expectEqual(@as(u64, 1 << 40), fresh.node_seq);
    try expectLive(fresh, &key.inodeKey(7), &iv(7).encode());
}

// ---- demand paging ----

test "single-flight collapses racing cold loads: 32 racers, exactly one device read, the rest are hits" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    var records = [_]Record{try Record.put(testing.allocator, &key.inodeKey(123), 1, &iv(123).encode())};
    defer rec.deinitRecords(testing.allocator, &records);
    try vol.writeNode(0, 1, 0, &key.inodeKey(123), &key.inodeKey(123), &records);
    const hits0 = stats.meta_kv_node_cache_hits.load();
    const misses0 = stats.meta_kv_node_cache_misses.load();
    const Racer = struct {
        fn run(cache: *NodeCache) !void {
            const n = (try cache.load(Vol.addrOf(0))).?;
            defer n.release();
            try expectLive(n, &key.inodeKey(123), &iv(123).encode());
        }
    };
    var ts: [32]std.Thread = undefined;
    for (&ts) |*t| t.* = try std.Thread.spawn(.{}, Racer.run, .{vol.cache});
    for (ts) |t| t.join();
    try testing.expectEqual(@as(u64, 1), vol.ram.reads.load(.monotonic));
    try testing.expectEqual(misses0 + 1, stats.meta_kv_node_cache_misses.load());
    try testing.expectEqual(hits0 + 31, stats.meta_kv_node_cache_hits.load());
}

test "probation on a FOREST leaf (header tree id 0): a leaf bounded by kind-7 keys enters the clock with its ref bit CLEAR and counts a leaf read; a leaf bounded by two keys of one ino with no kind-7 end keeps its second chance; a leaf spanning inos is scanned and a kind-7 record inside puts it on probation" {
    var vol = try Vol.init(4, 8);
    defer vol.deinit();
    vol.arm();
    const gpa = testing.allocator;
    const point = [_]u8{ 1, 1 } ++ @as([16]u8, @splat(0));
    // Extent 0: a pure map leaf of ino 5 (keys 5‖07‖0 .. 5‖07‖9).
    var map_recs = [_]Record{
        try Record.put(gpa, &(try key.blockMapKey(5, 0)), 1, &point),
        try Record.put(gpa, &(try key.blockMapKey(5, 9)), 2, &point),
    };
    defer rec.deinitRecords(gpa, &map_recs);
    try vol.writeNode(0, 1, 0, &(try key.blockMapKey(5, 0)), &(try key.blockMapKey(5, 9)), &map_recs);
    // Extent 1: ino 7's inode and xattr keys only.
    var ino_recs = [_]Record{try Record.put(gpa, &key.inodeKey(7), 3, &iv(7).encode())};
    defer rec.deinitRecords(gpa, &ino_recs);
    try vol.writeNode(1, 2, 0, &key.inodeKey(7), &key.xattrKey(7, 1, 0), &ino_recs);
    // Extent 2: spans ino 11's inode .. ino 13's inode with 11's map record inside.
    var mixed = [_]Record{
        try Record.put(gpa, &key.inodeKey(11), 4, &iv(11).encode()),
        try Record.put(gpa, &(try key.blockMapKey(11, 3)), 5, &point),
        try Record.put(gpa, &key.inodeKey(13), 6, &iv(13).encode()),
    };
    defer rec.deinitRecords(gpa, &mixed);
    try vol.writeNode(2, 3, 0, &key.inodeKey(11), &key.inodeKey(13), &mixed);
    // Extent 3: spans ino 21's inode .. ino 23's inode with no map record.
    var plain = [_]Record{
        try Record.put(gpa, &key.inodeKey(21), 7, &iv(21).encode()),
        try Record.put(gpa, &key.inodeKey(23), 8, &iv(23).encode()),
    };
    defer rec.deinitRecords(gpa, &plain);
    try vol.writeNode(3, 4, 0, &key.inodeKey(21), &key.inodeKey(23), &plain);
    const reads0 = stats.meta_kv_block_map_leaf_reads.load();
    const n0 = (try vol.cache.load(Vol.addrOf(0))).?;
    defer n0.release();
    try testing.expect(!n0.ref_bit.load(.monotonic));
    try testing.expectEqual(reads0 + 1, stats.meta_kv_block_map_leaf_reads.load());
    const n1 = (try vol.cache.load(Vol.addrOf(1))).?;
    defer n1.release();
    try testing.expect(n1.ref_bit.load(.monotonic));
    const n2 = (try vol.cache.load(Vol.addrOf(2))).?;
    defer n2.release();
    try testing.expect(!n2.ref_bit.load(.monotonic));
    const n3 = (try vol.cache.load(Vol.addrOf(3))).?;
    defer n3.release();
    try testing.expect(n3.ref_bit.load(.monotonic));
    try testing.expectEqual(reads0 + 2, stats.meta_kv_block_map_leaf_reads.load());
}

test "property: nextLive/prevLive over a leaf whose records sit in the base (frozen), in several overlay chunks and in both — puts, tombstones over base puts, re-puts after tombstones, orphan deltas — walk exactly the live set a flat mirror folds, in both directions" {
    const gpa = testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xd1_7ec7);
    const rnd = prng.random();
    var case: usize = 0;
    while (case < 24) : (case += 1) {
        var vol = try Vol.init(2, 8);
        defer vol.deinit();
        vol.arm();
        try vol.writeEmptyLeaf(0, 1, 0);
        const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
        defer leaf.release();
        // The mirror: every record ever applied, in seq order.
        var mirror: std.ArrayListUnmanaged(Record) = .empty;
        defer {
            rec.deinitRecords(gpa, mirror.items);
            mirror.deinit(gpa);
        }
        const KEYS = 160;
        // Three phases: puts (then a freeze: the base), then a mix (the
        // overlay, several chunks), with a freeze in the middle of some cases.
        for (0..KEYS) |i| {
            if (rnd.boolean()) {
                const k = key.inodeKey(i);
                const v = iv(i).encode();
                const seq = try vol.apply(leaf, &k, .put, &v);
                try mirror.append(gpa, try Record.put(gpa, &k, seq, &v));
            }
        }
        try vol.freezeAndAppend(leaf);
        const ops = 64 + rnd.uintLessThan(usize, 160);
        for (0..ops) |n| {
            const k = key.inodeKey(rnd.uintLessThan(u64, KEYS));
            switch (rnd.uintLessThan(u8, 4)) {
                0, 1 => {
                    const v = iv(rnd.int(u64)).encode();
                    const seq = try vol.apply(leaf, &k, .put, &v);
                    try mirror.append(gpa, try Record.put(gpa, &k, seq, &v));
                },
                2 => {
                    const seq = try vol.apply(leaf, &k, .delete, "");
                    try mirror.append(gpa, try Record.delete(gpa, &k, seq));
                },
                else => {
                    const d = InodeDelta.ctime(rnd.int(u64));
                    const seq = try vol.apply(leaf, &k, .delta, d.encode().slice());
                    try mirror.append(gpa, try Record.delta(gpa, &k, seq, d));
                },
            }
            if (n == ops / 2 and rnd.boolean()) try vol.freezeAndAppend(leaf);
        }
        // The expected live set: fold every key's records newest-first.
        var expect_keys: std.ArrayListUnmanaged([key.INODE_KEY_LEN]u8) = .empty;
        defer expect_keys.deinit(gpa);
        for (0..KEYS) |i| {
            const k = key.inodeKey(i);
            var newest_first: std.ArrayListUnmanaged(RecordRef) = .empty;
            defer newest_first.deinit(gpa);
            var j = mirror.items.len;
            while (j > 0) {
                j -= 1;
                if (std.mem.eql(u8, mirror.items[j].key, &k)) try newest_first.append(gpa, mirror.items[j].ref());
            }
            var f = try rec.foldNewestFirst(gpa, newest_first.items);
            defer f.deinit(gpa);
            if (f.liveValue() != null) try expect_keys.append(gpa, k);
        }
        const s = leaf.snapshotLoad();
        defer s.release();
        // Forward.
        var from: [key.INODE_KEY_LEN]u8 = key.inodeKey(0);
        var got: usize = 0;
        while (try s.value.nextLive(gpa, &from, null)) |entry| {
            var e = entry;
            defer e.deinit();
            try testing.expect(got < expect_keys.items.len);
            try testing.expectEqualSlices(u8, &expect_keys.items[got], e.key);
            got += 1;
            // Strictly after this key.
            @memcpy(&from, e.key);
            from[from.len - 1] +%= 1;
            if (from[from.len - 1] == 0) break;
        }
        try testing.expectEqual(expect_keys.items.len, got);
        // Backward.
        var before: [key.INODE_KEY_LEN]u8 = key.inodeKey(KEYS);
        var left = expect_keys.items.len;
        while (try s.value.prevLive(gpa, &before)) |entry| {
            var e = entry;
            defer e.deinit();
            try testing.expect(left > 0);
            left -= 1;
            try testing.expectEqualSlices(u8, &expect_keys.items[left], e.key);
            @memcpy(&before, e.key);
        }
        try testing.expectEqual(@as(usize, 0), left);
    }
}

test "reads proceed while a writer holds the node lock: the snapshot path takes no lock" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    _ = try vol.apply(leaf, &key.inodeKey(150), .put, &iv(150).encode());
    const d = leaf.lockWrite(testing.io); // a writer mid-apply
    try testing.expectEqual(@as(?*const NodeDirty, null), leaf.tryLockRead(testing.io));
    try expectLive(leaf, &key.inodeKey(150), &iv(150).encode());
    const hit = vol.cache.tryGet(Vol.addrOf(0)).?;
    hit.release();
    try testing.expectEqual(@as(usize, 1), d.overlayLen());
    leaf.unlockWrite(testing.io);
}

test "getChild: a pointer whose child seq mismatches the image is ReloadParent; the retry budget is node.RETRY_BUDGET and exhausts typed" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 7, 0);
    const n = try vol.cache.getChild(Vol.addrOf(0), 7);
    n.release();
    try testing.expectError(error.ReloadParent, vol.cache.getChild(Vol.addrOf(0), 8));
    var budget: RetryBudget = .{};
    var spent: u32 = 0;
    while (true) : (spent += 1) budget.spend() catch break;
    try testing.expectEqual(node.RETRY_BUDGET, spent);
    try testing.expectError(error.RetryBudgetExhausted, budget.spend());
}

test "the torn-tail classifier through the cache: a torn tail bset is dropped and counted (priors intact); a valid bset after a tear with horizon ≤ durable tail fails loud" {
    const gpa = testing.allocator;
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    _ = try vol.apply(leaf, &key.inodeKey(1), .put, &iv(1).encode());
    try vol.freezeAndAppend(leaf);
    _ = try vol.apply(leaf, &key.inodeKey(2), .put, &iv(2).encode());
    try vol.freezeAndAppend(leaf);
    const tail = blk: {
        const d = leaf.lockRead(testing.io);
        defer leaf.unlockRead(testing.io);
        break :blk d.tail_offset;
    };
    try testing.expectEqual(bset.NODE_PAGE * 3, tail);
    try vol.cache.retire(leaf);
    leaf.release();
    // Tear the second frame's bset bytes (the frame header verifies, the
    // records do not): the load truncates there and counts one drop.
    const second = Vol.addrOf(0) + 2 * bset.NODE_PAGE;
    vol.ram.bytes[second + node.FRAME_LEN + bset.BSET_HEADER_LEN + 3] ^= 0x55;
    const dropped0 = node.meta_kv_node_dropped_tail_bsets.load();
    var fresh = try NodeCache.init(gpa, testing.io, vol.cache.cfg, vol.ram.loader());
    defer fresh.deinit();
    const reloaded = (try fresh.load(Vol.addrOf(0))).?;
    try testing.expectEqual(dropped0 + 1, node.meta_kv_node_dropped_tail_bsets.load());
    try expectLive(reloaded, &key.inodeKey(1), &iv(1).encode());
    try expectGone(reloaded, &key.inodeKey(2));
    reloaded.release();
    // A verifying bset AFTER a torn unit whose horizon (2) ≤ the durable
    // tail is checkpoint-covered data after a tear: loud. Tear the FIRST
    // frame instead and leave the second intact.
    vol.ram.bytes[second + node.FRAME_LEN + bset.BSET_HEADER_LEN + 3] ^= 0x55;
    const first = Vol.addrOf(0) + bset.NODE_PAGE;
    vol.ram.bytes[first + node.FRAME_LEN + bset.BSET_HEADER_LEN + 3] ^= 0x55;
    var loud = try NodeCache.init(gpa, testing.io, vol.cache.cfg, vol.ram.loader());
    defer loud.deinit();
    loud.setDurableTail(5);
    try testing.expectError(error.CheckpointCoveredBsetAfterTear, loud.load(Vol.addrOf(0)));
    // With the tail below the horizon it is the un-checkpointed replay window: dropped and counted.
    var quiet = try NodeCache.init(gpa, testing.io, vol.cache.cfg, vol.ram.loader());
    defer quiet.deinit();
    const q = (try quiet.load(Vol.addrOf(0))).?;
    defer q.release();
    try testing.expectEqual(dropped0 + 3, node.meta_kv_node_dropped_tail_bsets.load());
    try expectGone(q, &key.inodeKey(1));
}

// ---- writeback ----

test "writeback appends frozen deltas until the node is full, then signals NodeFull; a fresh cache over the device serves everything appended" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    // A 64 KiB node takes exactly 15 one-page appends (kv_node.md §8).
    var appended: usize = 0;
    var ino: u64 = 1;
    while (true) : (ino += 1) {
        _ = try vol.apply(leaf, &key.inodeKey(ino), .put, &iv(ino).encode());
        const d = leaf.lockWrite(testing.io);
        const frozen = try leaf.freezeLocked(d, vol.layout);
        try testing.expect(frozen != null);
        leaf.unlockWrite(testing.io);
        if (!try vol.cache.appendFrozen(leaf)) break;
        appended += 1;
        try testing.expect(!leaf.state.isFreezing());
    }
    try testing.expectEqual(@as(usize, 15), appended);
    try testing.expectEqual(@as(u64, 15), vol.ram.appends.load(.monotonic));
    // The 16th stays parked: FREEZING with a frozen delta; a later freeze returns it.
    try testing.expect(leaf.state.isFreezing());
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expect(d.hasFrozen());
        try testing.expectEqual(@as(usize, 1), d.frozenRecords().len);
        try testing.expectEqual(d.frozenRecords()[0].ref().encodedLen(), d.frozenBytes());
        try testing.expectEqual(@as(usize, 0), d.overlayBytes());
        try testing.expectEqual(NODE_SIZE, d.tailOffset());
        try testing.expect(d.projectedLogEnd(vol.layout, 0) > NODE_SIZE);
        const again = try leaf.freezeLocked(d, vol.layout);
        try testing.expect(again.? == &d.frozen.?);
    }
    // Everything frozen (appended or parked) still serves from RAM.
    for (1..ino + 1) |i| try expectLive(leaf, &key.inodeKey(i), &iv(i).encode());
    // The device holds the 15 appended records; a fresh cache serves them.
    var fresh = try NodeCache.init(testing.allocator, testing.io, vol.cache.cfg, vol.ram.loader());
    defer fresh.deinit();
    const reloaded = (try fresh.load(Vol.addrOf(0))).?;
    defer reloaded.release();
    for (1..16) |i| try expectLive(reloaded, &key.inodeKey(i), &iv(i).encode());
    try expectGone(reloaded, &key.inodeKey(16));
}

test "an encode failure inside freeze leaves the node freezable (the W-A restore) without the RES-22 tripwire" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    for (0..24) |i| _ = try vol.apply(leaf, &key.inodeKey(i), .put, &iv(i).encode());
    const t0 = freeze_latched_recovered.load();
    test_freeze_encode_fail.store(1, .monotonic);
    defer test_freeze_encode_fail.store(0, .monotonic);
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expectError(error.InjectedFreezeFailure, leaf.freezeLocked(d, vol.layout));
        try testing.expectEqual(@as(u64, 0), test_freeze_encode_fail.load(.monotonic));
        // The word was restored: dirty, not freezing; the overlay untouched.
        try testing.expect(leaf.state.isDirty() and !leaf.state.isFreezing());
        try testing.expectEqual(@as(usize, 24), d.overlayLen());
    }
    // The same records serialize one tick later — no AlreadyFreezing, ever.
    try vol.freezeAndAppend(leaf);
    try testing.expectEqual(t0, freeze_latched_recovered.load());
    for (0..24) |i| try expectLive(leaf, &key.inodeKey(i), &iv(i).encode());
    try testing.expect(!leaf.state.isDirty());
}

test "an over-cap record fails the freeze typed (ValueTooLarge) and leaves the node freezable" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    const big = try testing.allocator.alloc(u8, vol.layout.recordValueCapOf() + 1);
    defer testing.allocator.free(big);
    @memset(big, 0xAB);
    const seq = try vol.apply(leaf, &key.inodeKey(1), .put, big);
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expectError(error.ValueTooLarge, leaf.freezeLocked(d, vol.layout));
        try testing.expect(leaf.state.isDirty() and !leaf.state.isFreezing());
        // The commit path's rollback strikes the record; the node freezes clean.
        try testing.expectEqual(@as(usize, 1), try leaf.removeOverlayRecordsLocked(d, &key.inodeKey(1), SeqSpan.stamped(seq, 1)));
        try testing.expectEqual(@as(?*const FrozenDelta, null), try leaf.freezeLocked(d, vol.layout));
    }
}

test "a hand-latched freeze recovers loud with exactly one tripwire; a clean follow-up pass is silent" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    for (0..24) |i| _ = try vol.apply(leaf, &key.inodeKey(i), .put, &iv(i).encode());
    // The wedge shape: FREEZING set with no frozen delta, overlay non-empty.
    try leaf.state.beginForcedFreeze();
    const t0 = freeze_latched_recovered.load();
    expectTripwireLog(&freeze_latched_recovered);
    try vol.freezeAndAppend(leaf);
    try log.testing.expectAllFired();
    try testing.expectEqual(t0 + 1, freeze_latched_recovered.load());
    for (0..24) |i| try expectLive(leaf, &key.inodeKey(i), &iv(i).encode());
    _ = try vol.apply(leaf, &key.inodeKey(99), .put, &iv(99).encode());
    try vol.freezeAndAppend(leaf);
    try testing.expectEqual(t0 + 1, freeze_latched_recovered.load());
    // The forced-freeze shape with an EMPTY overlay heals through endFreeze.
    try leaf.state.beginForcedFreeze();
    expectTripwireLog(&freeze_latched_recovered);
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expectEqual(@as(?*const FrozenDelta, null), try leaf.freezeLocked(d, vol.layout));
    }
    try log.testing.expectAllFired();
    try testing.expectEqual(node_state_core.LifecycleState.clean, leaf.state.state());
}

test "a freeze refusal is a protocol error, typed apart from corruption" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    for (0..8) |i| _ = try vol.apply(leaf, &key.inodeKey(i), .put, &iv(i).encode());
    _ = try leaf.state.supersede();
    const d = leaf.lockWrite(testing.io);
    defer leaf.unlockWrite(testing.io);
    try testing.expectError(error.FreezeRefusedSuperseded, leaf.freezeLocked(d, vol.layout));
    // Every class is its own name; none is the corruption class.
    inline for (.{ error.FreezeRefusedNotDirty, error.FreezeRefusedAlreadyFreezing, error.FreezeRefusedSuperseded }) |e| {
        try testing.expect(e != error.Corrupt);
    }
}

test "a flush that appends a PARKED frozen delta keeps the floor of the records applied since" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    for (0..24) |i| _ = try vol.apply(leaf, &key.inodeKey(i), .put, &iv(i).encode());
    try vol.freezeAndAppend(leaf);
    _ = leaf.takeDirtyFloor(); // the covering checkpoint took the base's floor
    try testing.expectEqual(no_floor, leaf.dirtyFloor());
    // The parked delta: records 100..108 frozen by hand (a failed SMO's
    // freeze — the floor untouched, exactly as the SMO leaves it).
    for (100..108) |i| _ = try vol.apply(leaf, &key.inodeKey(i), .put, &iv(i).encode());
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expect((try leaf.freezeLocked(d, vol.layout)) != null);
    }
    const floor_before = leaf.dirtyFloor();
    try testing.expect(floor_before != no_floor);
    // Newer records land in the OPEN delta while the frozen one is parked.
    for (0..12) |i| _ = try vol.apply(leaf, &key.inodeKey(i), .delete, "");
    const kept0 = stats.meta_kv_flush_floor_kept.load();
    // The checkpoint's flush step: the lock window (freeze — here the parked
    // delta comes back — take the floor, keep the open records' floor), then
    // the append outside the lock.
    const FlushStep = struct {
        fn run(v: *Vol, n: *CachedNode) !bool {
            const ff = blk: {
                const d = n.lockWrite(testing.io);
                defer n.unlockWrite(testing.io);
                break :blk try n.flushFreezeLocked(d, v.layout);
            };
            if (!ff.frozen) return false;
            return try v.cache.appendFrozen(n);
        }
    };
    try testing.expect(try FlushStep.run(&vol, leaf));
    // The node stays DIRTY for the records it did not take.
    try testing.expect(leaf.dirtyFloor() != no_floor);
    try testing.expectEqual(kept0 + 1, stats.meta_kv_flush_floor_kept.load());
    try testing.expect(try FlushStep.run(&vol, leaf));
    try testing.expectEqual(no_floor, leaf.dirtyFloor());
    try testing.expectEqual(node_state_core.LifecycleState.clean, leaf.state.state());
    // Every record — the parked delta's and the newer deletes — is in the
    // DEVICE image: a fresh cache over the same bytes reads them back.
    var fresh = try NodeCache.init(testing.allocator, testing.io, vol.cache.cfg, vol.ram.loader());
    defer fresh.deinit();
    const reopened = (try fresh.load(Vol.addrOf(0))).?;
    defer reopened.release();
    for (0..12) |i| try expectGone(reopened, &key.inodeKey(i));
    for (12..24) |i| try expectLive(reopened, &key.inodeKey(i), &iv(i).encode());
    for (100..108) |i| try expectLive(reopened, &key.inodeKey(i), &iv(i).encode());
}

test "a failed append leaves the frozen delta parked and the node serializing; the next append lands it" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    _ = try vol.apply(leaf, &key.inodeKey(1), .put, &iv(1).encode());
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expect((try leaf.freezeLocked(d, vol.layout)) != null);
    }
    vol.ram.fail_appends.store(true, .monotonic);
    try testing.expectError(error.Io, vol.cache.appendFrozen(leaf));
    try testing.expect(leaf.state.isFreezing());
    try expectLive(leaf, &key.inodeKey(1), &iv(1).encode());
    vol.ram.fail_appends.store(false, .monotonic);
    try testing.expect(try vol.cache.appendFrozen(leaf));
    try testing.expectEqual(node_state_core.LifecycleState.clean, leaf.state.state());
}

test "takeOverlay moves the records out with their heads, releases the charge and the promise" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const leaf = (try vol.cache.load(Vol.addrOf(0))).?;
    defer leaf.release();
    _ = try vol.apply(leaf, &key.inodeKey(1), .put, &iv(1).encode());
    _ = try vol.apply(leaf, &key.inodeKey(1), .delta, InodeDelta.ctime(5).encode().slice());
    const d = leaf.lockWrite(testing.io);
    defer leaf.unlockWrite(testing.io);
    d.promise(3, 1000);
    try testing.expectEqual(@as(u64, 3), vol.cache.heapPromised());
    try testing.expectEqual(@as(usize, 1000), d.promiseBasis());
    d.notePromiseGrowth(10);
    d.retractPromiseGrowth(4);
    try testing.expectEqual(@as(usize, 6), d.promiseAdded());
    d.retractPromise(1);
    try testing.expectEqual(@as(u64, 2), d.promisedExtents());
    try testing.expect(vol.cache.cachedBytes() > NODE_SIZE);
    const taken = try d.takeOverlay(testing.allocator);
    defer {
        for (taken) |*r| r.deinit();
        testing.allocator.free(taken);
    }
    try testing.expectEqual(@as(usize, 2), taken.len);
    try testing.expect(taken[1].folded != null);
    try testing.expectEqual(@as(usize, 0), d.overlayLen());
    try testing.expectEqual(@as(u64, NODE_SIZE), vol.cache.cachedBytes());
    try testing.expectEqual(@as(u64, 0), vol.cache.heapPromised());
    try testing.expectEqual(@as(u64, 0), d.promisedExtents());
    // The published snapshot keeps serving the pre-swap view.
    var v = iv(1);
    v.ctime = 5;
    const enc = v.encode();
    try expectLive(leaf, &key.inodeKey(1), &enc);
}

test "publish over a NON-CLEAN mapping is loud and folds its floor into the dying floors; the displaced object refuses further applies" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    try vol.writeEmptyLeaf(0, 1, 0);
    const first = (try vol.cache.load(Vol.addrOf(0))).?;
    defer first.release();
    _ = try vol.apply(first, "k", .put, "v");
    // A second object for the same extent (an SMO successor's shape, built
    // from the device image and published over the stale mapping).
    const img = try SharedBuf.createExtent(testing.allocator, NODE_SIZE);
    @memcpy(img.data, vol.ram.bytes[0..NODE_SIZE]);
    const second = try vol.cache.buildNode(Vol.addrOf(0), img, false, null);
    defer second.release();
    log.testing.expectErrorLogs(1);
    try vol.cache.publish(second);
    try log.testing.expectAllFired();
    try testing.expect(first.state.isSuperseded());
    try testing.expectEqual(@as(u64, 1), vol.cache.takeDyingFloors());
    // One extent charged for the mapping; the displaced overlay still charges until it dies.
    try testing.expectEqual(@as(u64, NODE_SIZE), vol.cache.cachedBytes() - first.dirty.charged);
    const mapped = vol.cache.tryGet(Vol.addrOf(0)).?;
    defer mapped.release();
    try testing.expect(mapped == second);
    try testing.expectError(error.Superseded, applyOne(first, "k", 9, .put, "v"));
    // Publishing over a CLEAN mapping is quiet.
    const img2 = try SharedBuf.createExtent(testing.allocator, NODE_SIZE);
    @memcpy(img2.data, vol.ram.bytes[0..NODE_SIZE]);
    const third = try vol.cache.buildNode(Vol.addrOf(0), img2, false, null);
    defer third.release();
    try vol.cache.publish(third);
    try testing.expect(second.state.isSuperseded());
    try testing.expectEqual(no_floor, vol.cache.takeDyingFloors());
}

test "the cache registers as a sheddable mem_budget component: gauge, 64 MiB floor, weight 1; a Red tick kicks the checkpoint" {
    var vol = try Vol.init(2, 8);
    defer vol.deinit();
    vol.arm();
    var authority: mem_budget.MemBudget = .{};
    vol.cache.registerBudgetComponent(&authority);
    const comp = authority.components()[0];
    try testing.expectEqualStrings("kv_node_cache", comp.name);
    try testing.expectEqual(64 * MiB, comp.floor);
    try testing.expectEqual(@as(u64, 1), comp.weight);
    const Kick = struct {
        var kicks: u64 = 0;
        fn call(_: *anyopaque) void {
            kicks += 1;
        }
    };
    vol.cache.installCheckpointKick(.{ .ctx = vol.cache, .call = Kick.call });
    // Fake pressure: the gauge reads 100 MiB against a 100 MiB budget ⇒ Red
    // ⇒ a shed call with a target above the floor.
    vol.cache.cached_bytes.set(100 * MiB);
    authority.tickInner(100 * MiB, 0, 0);
    try testing.expectEqual(mem_budget.Level.red, authority.level());
    try testing.expectEqual(@as(u64, 1), vol.cache.shedRequests());
    try testing.expectEqual(@as(u64, 1), Kick.kicks);
    try testing.expectEqual(@as(u64, 85 * MiB), vol.cache.last_shed_target.load(.monotonic));
    vol.cache.cached_bytes.set(0);
}

/// An allocator that keeps the LIVE byte count of everything allocated
/// through it (the R5 "what the gauge counts" measurement).
const LiveBytes = struct {
    inner: Allocator,
    live: usize = 0,
    /// Bytes requested by every alloc and every growth, cumulative.
    allocated: usize = 0,
    /// The largest block ever requested.
    largest: usize = 0,

    fn allocator(self: *LiveBytes) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };

    fn noteGrowth(self: *LiveBytes, old_len: usize, new_len: usize) void {
        if (new_len > old_len) self.allocated += new_len - old_len;
        self.largest = @max(self.largest, new_len);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *LiveBytes = @ptrCast(@alignCast(ctx));
        const p = self.inner.rawAlloc(len, alignment, ret_addr);
        if (p != null) {
            self.live += len;
            self.noteGrowth(0, len);
        }
        return p;
    }
    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *LiveBytes = @ptrCast(@alignCast(ctx));
        const ok = self.inner.rawResize(memory, alignment, new_len, ret_addr);
        if (ok) {
            self.live = self.live - memory.len + new_len;
            self.noteGrowth(memory.len, new_len);
        }
        return ok;
    }
    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *LiveBytes = @ptrCast(@alignCast(ctx));
        const p = self.inner.rawRemap(memory, alignment, new_len, ret_addr);
        if (p != null) {
            self.live = self.live - memory.len + new_len;
            self.noteGrowth(memory.len, new_len);
        }
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *LiveBytes = @ptrCast(@alignCast(ctx));
        self.inner.rawFree(memory, alignment, ret_addr);
        self.live -= memory.len;
    }
};

test "R5 measure: the charge of N cached nodes with M records each — every node's base index charges exactly indexBytes(entries, sources); the allocator's live bytes above the charge are the fixed per-node objects, never the index; eviction credits the index with the extent" {
    var live: LiveBytes = .{ .inner = testing.allocator };
    const cgpa = live.allocator();
    const gpa = testing.allocator;
    const N: u64 = 16;
    const M: usize = 400;
    var ram = try RamLoader.init(gpa, @intCast(N * NODE_SIZE));
    defer ram.deinit(gpa);
    const layout = try NodeLayout.new(NODE_SIZE, null);
    const cache = try NodeCache.init(cgpa, testing.io, .{ .layout = layout, .heap_base = 0, .budget_bytes = 2 * N * NODE_SIZE, .writeback_delta_bytes = std.math.maxInt(usize) }, ram.loader());
    defer cache.deinit();
    for (0..N) |ext| {
        const records = try gpa.alloc(Record, M);
        defer gpa.free(records);
        for (records, 0..) |*r, i| r.* = try Record.put(gpa, &key.inodeKey(ext * M + i + 1), ext * M + i + 1, &iv(ext * M + i).encode());
        defer rec.deinitRecords(gpa, records);
        const refs = try gpa.alloc(RecordRef, M);
        defer gpa.free(refs);
        for (records, refs) |*r, *o| o.* = r.ref();
        var w = try node.writeNode(gpa, layout, .{ .node_addr = Vol.addrOf(ext), .node_seq = ext + 1, .tree_id = key.KIND_INTERIOR, .level = 0, .min_key = &key.inodeKey(ext * M + 1), .max_key = &key.inodeKey(ext * M + M) }, refs, ext * M + M, null);
        defer w.deinit(gpa);
        ram.write(w.node_addr, w.image);
    }
    const live_empty = live.live;
    try testing.expectEqual(@as(u64, 0), cache.cachedBytes());
    var index_bytes: u64 = 0;
    for (0..N) |ext| {
        const n = (try cache.load(Vol.addrOf(ext))).?;
        defer n.release();
        const s = n.snapshotLoad();
        defer s.release();
        const idx = &s.value.base.value;
        try testing.expectEqual(M, idx.entries.len);
        // The per-node tie: what the index charged is the formula over its own arrays.
        try testing.expectEqual(snapshot.RecordIndex.indexBytes(idx.entries.len, idx.sources.len), idx.charged);
        index_bytes += idx.charged;
    }
    const charged = cache.cachedBytes();
    const uncharged = live.live - live_empty - charged;
    // RED before the charge: the residual was ≥ the index bytes (+ the
    // fixed objects); charged, the residual is the fixed objects alone —
    // the node struct, the snapshot and its memo cells, the Arc headers,
    // the key bounds, the map and clock slots: under a page per node.
    try testing.expectEqual(N * NODE_SIZE + index_bytes, charged);
    try testing.expect(uncharged < index_bytes);
    try testing.expect(uncharged < N * bset.NODE_PAGE);
    // The index bytes leave with the mapping: evict everything.
    cache.cfg.budget_bytes = 0;
    try cache.evictToBudget();
    try testing.expectEqual(@as(usize, 0), cache.mappedCount());
    try testing.expectEqual(@as(u64, 0), cache.cachedBytes());
    // What stays allocated is the cache's own tables (the clock ring and
    // the shard maps keep their grown capacity): under a page, no node.
    try testing.expect(live.live - live_empty < bset.NODE_PAGE);
}

/// One window of `n` single-record applies on `leaf` (distinct keys at
/// pseudo-random sorted positions — a create storm's dirents) and what the
/// cache's allocator saw across the applies alone.
const ApplyWindow = struct { bytes: usize, largest: usize };

/// The record shape of an apply window: an inode Put (≈ 100 B) or the
/// inline layout record a new file's first write publishes (an xattr key,
/// a 4 KiB payload and its header).
const ApplyShape = enum { inode, inline_layout };

/// The inline layout's value: `inline_max` (4 KiB derived) + the record's
/// own header bytes.
const INLINE_LAYOUT_VALUE_LEN: usize = 4096 + 48;

fn applyWindow(live: *LiveBytes, leaf: *CachedNode, rnd: std.Random, seq: *u64, n: usize) !ApplyWindow {
    return applyWindowShaped(live, leaf, rnd, seq, n, .inode);
}

fn applyWindowShaped(live: *LiveBytes, leaf: *CachedNode, rnd: std.Random, seq: *u64, n: usize, shape: ApplyShape) !ApplyWindow {
    const gpa = testing.allocator;
    var bytes: usize = 0;
    var largest: usize = 0;
    var big: [INLINE_LAYOUT_VALUE_LEN]u8 = undefined;
    for (0..n) |_| {
        const ino = rnd.int(u48);
        const ik = key.inodeKey(ino);
        const xk = key.xattrKey(ino, 0x1a7, 0);
        const small = iv(seq.*).encode();
        const k: []const u8 = switch (shape) {
            .inode => &ik,
            .inline_layout => &xk,
        };
        const v: []const u8 = switch (shape) {
            .inode => &small,
            .inline_layout => blk: {
                @memset(&big, @truncate(seq.*));
                break :blk &big;
            },
        };
        var recs = [_]OwnedRec{try OwnedRec.fromRecordRef(gpa, .{ .key = k, .seq = seq.*, .kind = .put, .value = v })};
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        const before = live.allocated;
        live.largest = 0;
        try leaf.applyLocked(d, &recs, seq.*);
        bytes += live.allocated - before;
        largest = @max(largest, live.largest);
        seq.* += 1;
    }
    return .{ .bytes = bytes, .largest = largest };
}

test "the RAM apply is O(records applied): on a hot leaf whose overlay has grown past 4,000 records an apply allocates what it allocates at 256 — one chunk's copy, the spine and the snapshot, Run.applyBytesBound — and never a block smp_allocator would map as pages" {
    var live: LiveBytes = .{ .inner = testing.allocator };
    const cgpa = live.allocator();
    const gpa = testing.allocator;
    var ram = try RamLoader.init(gpa, NODE_SIZE);
    defer ram.deinit(gpa);
    const layout = try NodeLayout.new(NODE_SIZE, null);
    const cache = try NodeCache.init(cgpa, testing.io, .{ .layout = layout, .heap_base = 0, .budget_bytes = 8 * NODE_SIZE, .writeback_delta_bytes = std.math.maxInt(usize) }, ram.loader());
    defer cache.deinit();
    {
        var w = try node.writeNode(gpa, layout, .{ .node_addr = 0, .node_seq = 1, .tree_id = key.KIND_INTERIOR, .level = 0, .min_key = "", .max_key = &key.KEY_SPACE_MAX }, &.{}, 0, null);
        defer w.deinit(gpa);
        ram.write(w.node_addr, w.image);
    }
    const leaf = (try cache.load(0)).?;
    defer leaf.release();
    var prng = std.Random.DefaultPrng.init(0xc4ea7e);
    const rnd = prng.random();
    var seq: u64 = 1;
    // Warm up to 256 records, measure 256 applies there; grow past 4,096,
    // measure 256 applies there.
    _ = try applyWindow(&live, leaf, rnd, &seq, 256);
    const small = try applyWindow(&live, leaf, rnd, &seq, 256);
    _ = try applyWindow(&live, leaf, rnd, &seq, 4096 - 512);
    const large = try applyWindow(&live, leaf, rnd, &seq, 256);
    const n_small: usize = 512;
    const n_large: usize = 4096 + 256;
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expectEqual(n_large, d.overlayLen());
    }
    // The tie: every apply's bytes are inside the formula at its overlay
    // length — a chunk copy (or a split's half, or an owned chunk's
    // growth) with its arena, their boxes, the spine, the run's box and
    // the published snapshot. The records are inode Puts: key + value.
    const rec_bytes: usize = key.INODE_KEY_LEN + rec.INODE_VALUE_LEN;
    const publish_fixed: usize = @sizeOf(Arc(NodeSnapshot));
    try testing.expect(small.bytes <= 256 * (snapshot.Run.applyBytesBound(n_small, rec_bytes) + publish_fixed));
    try testing.expect(large.bytes <= 256 * (snapshot.Run.applyBytesBound(n_large, rec_bytes) + publish_fixed));
    // No block of a warm apply reaches smp_allocator's page-mapping line
    // (a block past its largest size class, 32 KiB, is an mmap and, at its
    // free, a munmap with a TLB shootdown across every thread).
    const smp_largest_size_class: usize = 32 * 1024;
    try testing.expect(large.largest < smp_largest_size_class);
    try testing.expect(large.largest <= snapshot.Run.applyBytesBound(n_large, rec_bytes));
    // The view is the overlay: the newest applied key is live with its value.
    const k = key.inodeKey(rnd.int(u48));
    const v = iv(seq).encode();
    var recs = [_]OwnedRec{try OwnedRec.fromRecordRef(gpa, .{ .key = &k, .seq = seq, .kind = .put, .value = &v })};
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try leaf.applyLocked(d, &recs, seq);
    }
    try expectLive(leaf, &k, &v);
}

test "the RAM apply stays inside smp_allocator's slab classes on the inline layout's shape (a new file's first 4 KiB write): a leaf taking 4 KiB records never allocates a block smp_allocator would map as pages — the chunk splits by bytes before its copy reaches the 32 KiB line (on the record-count bound alone a chunk of 32 such records was a 134 KiB arena: an mmap per apply under the leaf lock, a munmap with a TLB shootdown at the publish, every lane serialized on the process's mmap_lock — mdtest -w 4096 created at 25 k files/s against 241 k)" {
    var live: LiveBytes = .{ .inner = testing.allocator };
    const cgpa = live.allocator();
    const gpa = testing.allocator;
    var ram = try RamLoader.init(gpa, NODE_SIZE);
    defer ram.deinit(gpa);
    const layout = try NodeLayout.new(NODE_SIZE, null);
    const cache = try NodeCache.init(cgpa, testing.io, .{ .layout = layout, .heap_base = 0, .budget_bytes = 64 * NODE_SIZE, .writeback_delta_bytes = std.math.maxInt(usize) }, ram.loader());
    defer cache.deinit();
    {
        var w = try node.writeNode(gpa, layout, .{ .node_addr = 0, .node_seq = 1, .tree_id = key.KIND_INTERIOR, .level = 0, .min_key = "", .max_key = &key.KEY_SPACE_MAX }, &.{}, 0, null);
        defer w.deinit(gpa);
        ram.write(w.node_addr, w.image);
    }
    const leaf = (try cache.load(0)).?;
    defer leaf.release();
    var prng = std.Random.DefaultPrng.init(0x4c1b_0b1e);
    const rnd = prng.random();
    var seq: u64 = 1;
    // Warm past one chunk's worth of 4 KiB records, then measure a window
    // of applies: a chunk filled to the count bound would be copied whole
    // on each of them.
    _ = try applyWindowShaped(&live, leaf, rnd, &seq, 64, .inline_layout);
    const w = try applyWindowShaped(&live, leaf, rnd, &seq, 256, .inline_layout);
    const smp_largest_size_class: usize = 32 * 1024;
    try testing.expect(w.largest < smp_largest_size_class);
    // The overlay's chunks are bounded by bytes: no chunk's live arena is
    // past the bound by more than the one record that crossed it.
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try testing.expectEqual(@as(usize, 320), d.overlayLen());
        for (d.overlay.value.slots) |s| {
            const c = &s.chunk.value;
            try testing.expect(c.len() > 0);
            try testing.expect(c.liveBytes() <= snapshot.CHUNK_BYTES_MAX + key.XATTR_KEY_LEN + INLINE_LAYOUT_VALUE_LEN);
        }
    }
    // The view is the overlay: a 4 KiB record applied last is live whole.
    const ino = rnd.int(u48);
    const k = key.xattrKey(ino, 0x1a7, 0);
    var v: [INLINE_LAYOUT_VALUE_LEN]u8 = undefined;
    @memset(&v, 0xa5);
    var recs = [_]OwnedRec{try OwnedRec.fromRecordRef(gpa, .{ .key = &k, .seq = seq, .kind = .put, .value = &v })};
    {
        const d = leaf.lockWrite(testing.io);
        defer leaf.unlockWrite(testing.io);
        try leaf.applyLocked(d, &recs, seq);
    }
    try expectLive(leaf, &k, &v);
}
