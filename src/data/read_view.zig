//! The read view — a per-ino cached projection of what one data-plane op
//! needs of an inode's metadata (the inode record's size; the layout
//! record's kind, file id, durable copy, kvmap head and its whole inline
//! block map or inline payload), read with acquire loads and no RMW, so a
//! striped file's 4 KiB random read resolves its size and its block's
//! binding without a KV lookup (`docs/evidence/rung-10-read-view.md`: the
//! three lookups were 2.4 of a read's 6.4 µs). PORTABLE.
//!
//! Exactness rests on two generations the filler captures BEFORE its
//! lookups and every hit compares AFTER its loads: the ino's mutation
//! witness (`meta/ino_witness.zig`, bumped by the node cache after every
//! record of the ino lands or leaves) and the mount's slot-move epoch (a
//! slot this mount read locally may become another appender's). A hit
//! whose either generation moved is a miss; the slow path refills. Within
//! a slot a seqlock orders the fill against its readers: the fill takes
//! the seq odd, stores, takes it even; a reader loads the seq, the words,
//! the seq again — every word an ACQUIRE load, which is what orders the
//! second seq load after them (an acquire load orders what follows it;
//! Boehm's seqlock paper) — and a changed or odd seq is a torn read, a
//! miss. The data words are only ever `Atomic(u64)`: no plain load races
//! a fill's store. `read_view_model.zig` explores the three parties.
//!
//! Replacement is 4-way set-associative FIFO by fill time with a refill
//! floor (`REFILL_MIN_NS`): a set thrashed by five hot files is left to
//! the KV path at most once per floor, never a 64 KiB copy per read. A
//! fill is ONE per generation: a way already holding the ino as of the
//! filler's generations is left alone, so the ops that missed on a slot
//! mid-fill never queue fills of their own behind it.
//! Memory is fixed at init — slots × (two header lines + the record cap)
//! — so a reader's borrowed words never dangle, and the pool is a fixed
//! budget component (`read_view_bytes`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;

const counters = @import("../core/counters.zig");
const clock = @import("../core/clock.zig");
const budget = @import("../mem/budget.zig");
const lazy = @import("../mem/lazy.zig");
const jc = @import("../meta/journal_core.zig");
const dlm = @import("../meta/dlm.zig");
const ino_witness = @import("../meta/ino_witness.zig");
const layout = @import("layout.zig");

pub const stats = struct {
    /// `read_view_hits`: ops resolved off the view (no KV lookup).
    pub var read_view_hits: counters.ShardedCounter = .{};
    /// `read_view_misses`: no slot held the ino (the slow path fills).
    pub var read_view_misses: counters.ShardedCounter = .{};
    /// `read_view_stale`: a slot held the ino under an older witness
    /// generation or slot-move epoch (a mutation since the fill).
    pub var read_view_stale: counters.ShardedCounter = .{};
    /// `read_view_torn`: a slot was mid-fill while read (seq odd/moved).
    pub var read_view_torn: counters.ShardedCounter = .{};
    /// `read_view_fills`: slots (re)filled off the KV path.
    pub var read_view_fills: counters.ShardedCounter = .{};
    /// `read_view_fill_refused`: a fill declined — the set's ways all
    /// filled within the refill floor, a record the head decode refused,
    /// or one wider than the slot.
    pub var read_view_fill_refused: counters.ShardedCounter = .{};
    /// `read_view_fill_redundant`: a fill skipped because the way already
    /// holds the ino as of the filler's generations (a concurrent filler,
    /// or a torn read that was never stale).
    pub var read_view_fill_redundant: counters.ShardedCounter = .{};
    /// `read_view_head_hits`: header-only or overflow-file resolves served off
    /// the compact 4,096-slot header table (no KV lookup).
    pub var read_view_head_hits: counters.ShardedCounter = .{};
    /// `read_view_head_misses`: misses on the compact header table.
    pub var read_view_head_misses: counters.ShardedCounter = .{};
    /// `read_view_head_fills`: fills into the compact header table.
    pub var read_view_head_fills: counters.ShardedCounter = .{};
    /// `read_view_block_hits`: `(ino, block) → ?Mapping` resolves served lock-free
    /// off the 16,384-slot block table (overflow striped files + kvmap files).
    pub var read_view_block_hits: counters.ShardedCounter = .{};
    /// `read_view_block_misses`: misses on the block table.
    pub var read_view_block_misses: counters.ShardedCounter = .{};
    /// `read_view_block_fills`: fills into the block table.
    pub var read_view_block_fills: counters.ShardedCounter = .{};
    /// `read_view_bytes`: the fixed pool (wide slots + compact header & block tables).
    pub var read_view_bytes: counters.Gauge = .{};
};

pub fn writeStatsJson(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{{\"read_view_hits\":{d},\"read_view_misses\":{d},\"read_view_stale\":{d},\"read_view_torn\":{d},\"read_view_fills\":{d},\"read_view_fill_refused\":{d},\"read_view_fill_redundant\":{d},\"read_view_head_hits\":{d},\"read_view_head_misses\":{d},\"read_view_head_fills\":{d},\"read_view_block_hits\":{d},\"read_view_block_misses\":{d},\"read_view_block_fills\":{d},\"read_view_bytes\":{d}}}", .{
        stats.read_view_hits.load(),
        stats.read_view_misses.load(),
        stats.read_view_stale.load(),
        stats.read_view_torn.load(),
        stats.read_view_fills.load(),
        stats.read_view_fill_refused.load(),
        stats.read_view_fill_redundant.load(),
        stats.read_view_head_hits.load(),
        stats.read_view_head_misses.load(),
        stats.read_view_head_fills.load(),
        stats.read_view_block_hits.load(),
        stats.read_view_block_misses.load(),
        stats.read_view_block_fills.load(),
        stats.read_view_bytes.load(),
    });
}

/// 64 sets × 4 ways = 256 slots: a set thrashes only with five hot files
/// hashed into one of 64 sets (P ≈ 10⁻⁴ at 32 hot files), and at the
/// 64 KiB record cap the pool is 16.4 MiB — the price of a borrowed word
/// that never dangles.
pub const SETS: usize = 64;
pub const WAYS: usize = 4;
pub const SLOTS: usize = SETS * WAYS;
/// Compact per-ino header table: 1,024 sets × 4 ways = 4,096 slots × 128 B
/// (~576 KiB with set metadata, lazily materialized). Serves header-only
/// queries (size, flags, kind, file_id, durable_copy, kvmap head) and pairs
/// with `BlockTable` when > 256 hot files overflow the wide 64 KiB-body table.
pub const HEAD_SETS: usize = 1024;
pub const HEAD_SLOTS: usize = HEAD_SETS * WAYS;
/// Compact per-`(ino, block) → ?Mapping` table: 4,096 sets × 4 ways = 16,384
/// slots × 128 B (~2.25 MiB with set metadata, lazily materialized). Covers
/// 64 GiB of active 4 MiB blocks across any number of striped or `kvmap`
/// files with lock-free acquire-only reads (no `WindowCache` spinlock, no
/// 64 KiB copy per file).
pub const BLOCK_SETS: usize = 4096;
pub const BLOCK_SLOTS: usize = BLOCK_SETS * WAYS;
/// A way is replaced for ANOTHER ino only once its fill is this old: a
/// set the hot files overflow costs at most one 64 KiB fill per floor,
/// not one per read (the KV path serves it meanwhile). One millisecond:
/// the device leg's order, a thousandth of a read's worth of fills.
pub const REFILL_MIN_NS: u64 = std.time.ns_per_ms;

/// Header words of a slot (two cache lines).
const W_SEQ: usize = 0;
const W_INO: usize = 1;
const W_GEN: usize = 2;
const W_MOVES: usize = 3;
const W_SIZE: usize = 4;
const W_HEAD: usize = 5;
const W_KVGEN: usize = 6;
const W_N: usize = 7;
const W_FID: usize = 8; // 2 words
const W_DC: usize = 10; // 5 words (MappingWire)
/// The inode record's `flags` word (`record.INODE_FLAG_*`): the write
/// law's IMMUTABLE/APPEND bits, current under the witness generation like
/// the size — the shared-mode admission and the staged-point fill read
/// them here, so a restricted inode never reaches an arm that reads no
/// record (`plane.sharedProbe`, `plane.stagedPoint`).
const W_FLAGS: usize = 15;
const HEADER_WORDS: usize = 16;
pub const HEADER_BYTES: usize = HEADER_WORDS * WORD;

/// `W_HEAD`: bits 0–7 the layout kind + 1 (0 = no layout record: an inline
/// file never written), bit 8 a durable copy, bit 9 a kvmap head, bit 10 a
/// sweep cursor, bit 11 a map generation; bits 32–63 the sweep cursor.
const HEAD_KIND_MASK: u64 = 0xFF;
const HEAD_DURABLE_COPY: u64 = 1 << 8;
const HEAD_KVMAP: u64 = 1 << 9;
const HEAD_SWEEP: u64 = 1 << 10;
const HEAD_MAP_GEN: u64 = 1 << 11;
const HEAD_SWEEP_SHIFT: u6 = 32;

/// The slot's word: every datum is stored and loaded as one `u64` (the
/// acquire loads that order the seq recheck), bytes packed little-endian.
const WORD: usize = @sizeOf(u64);

/// One inline-map entry as the slot stores it: `MapEntryWire`'s 48 bytes
/// as six little-endian words (block in word 0's low half, the reserved
/// bytes in its high half).
const ENTRY_WORDS: usize = layout.MAP_ENTRY_WIRE_LEN / WORD;
const ENTRY_RESERVED_SHIFT: u6 = @bitSizeOf(u8) * @offsetOf(layout.MapEntryWire, "reserved_le");
const MAPPING_WORDS: usize = layout.MAPPING_WIRE_LEN / WORD;

comptime {
    std.debug.assert(ENTRY_WORDS * WORD == layout.MAP_ENTRY_WIRE_LEN);
    std.debug.assert(MAPPING_WORDS * WORD == layout.MAPPING_WIRE_LEN);
    std.debug.assert(W_DC + MAPPING_WORDS <= HEADER_WORDS);
    std.debug.assert(@offsetOf(layout.MapEntryWire, "mapping") == WORD);
    std.debug.assert(ENTRY_RESERVED_SHIFT == 32);
}

/// The body words a slot needs for the widest record of `record_cap`
/// bytes: an inline map's entries or an inline payload, both ≤ the cap.
pub fn bodyWords(record_cap: usize) usize {
    return (record_cap + WORD - 1) / WORD;
}

pub fn slotBytes(record_cap: usize) usize {
    return HEADER_BYTES + bodyWords(record_cap) * WORD;
}

/// Total virtual pool bytes registered with the budget authority (all lazily
/// materialized — 0 bytes resident until touched).
pub fn totalPoolBytes(record_cap: usize) usize {
    return SLOTS * slotBytes(record_cap) + HEAD_SETS * @sizeOf(HeadSet) + BLOCK_SETS * @sizeOf(BlockSet);
}

/// Result of a lock-free `(ino, block)` lookup on the compact block table.
pub const BlockLookup = union(enum) {
    miss,
    hole,
    mapping: layout.Mapping,
};

const BW_SEQ: usize = 0;
const BW_INO: usize = 1;
const BW_GEN: usize = 2;
const BW_MOVES: usize = BW_GEN + 1;
/// Low 32 bits: block index; bits 32..39: tag (0 = empty, 1 = hole, 2 = mapping).
const BW_KEY: usize = BW_MOVES + 1;
const BW_MAP: usize = BW_KEY + 1;
const BLOCK_WORDS: usize = BW_MAP + MAPPING_WORDS;
const BLOCK_TAG_SHIFT: u6 = 32;
const BLOCK_TAG_EMPTY: u8 = 0;
const BLOCK_TAG_HOLE: u8 = 1;
const BLOCK_TAG_MAPPING: u8 = 2;

const HEAD_W_ATIME: usize = HEADER_WORDS;
const HEAD_W_MTIME: usize = HEAD_W_ATIME + 1;
const HEAD_W_CTIME: usize = HEAD_W_MTIME + 1;
const HEAD_W_UGID: usize = HEAD_W_CTIME + 1;
const HEAD_W_PROJID: usize = HEAD_W_UGID + 1;
const HEAD_WORDS: usize = HEAD_W_PROJID + 1;

const HeadSlot = struct {
    w: [HEAD_WORDS]Atomic(u64) align(std.atomic.cache_line),
};

const HeadSet = struct {
    lock: jc.SpinLock = .{},
    filled_ns: [WAYS]u64 = @splat(0),
    ways: [WAYS]HeadSlot,
};

const BlockSlot = struct {
    w: [BLOCK_WORDS]Atomic(u64) align(std.atomic.cache_line),
};

const BlockSet = struct {
    lock: jc.SpinLock = .{},
    filled_ns: [WAYS]u64 = @splat(0),
    ways: [WAYS]BlockSlot,
};

comptime {
    std.debug.assert(@sizeOf(HeadSlot) == std.mem.alignForward(usize, HEAD_WORDS * WORD, std.atomic.cache_line));
    std.debug.assert(@sizeOf(BlockSlot) == 128);
    // Zero-initialized anonymous pages (`lazy.alloc`) must represent empty,
    // unlocked sets without a startup memset pass.
    std.debug.assert(!(jc.SpinLock{}).locked.raw);
}

/// The inode record's facts a fill installs beside the layout.
pub const InodeFacts = struct {
    size: u64,
    /// `record.InodeValue.flags`.
    flags: u32 = 0,
    atime: u64 = 0,
    mtime: u64 = 0,
    ctime: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    projid: u32 = 0,
};

/// What a hit resolved.
pub const Found = struct {
    /// The inode record's size (the caller folds the parked claim).
    size: u64,
    /// The inode record's flags (`record.INODE_FLAG_*`).
    flags: u32,
    atime: u64 = 0,
    mtime: u64 = 0,
    ctime: u64 = 0,
    uid: u32 = 0,
    gid: u32 = 0,
    projid: u32 = 0,
    /// The layout as `layout.resolvePoint` reads it; null = no record.
    point: ?layout.Point,
};

const Slot = struct {
    w: [HEADER_WORDS]Atomic(u64) align(std.atomic.cache_line),
    body: []Atomic(u64),
    /// Writer-side (under the set lock): the fill's instant.
    filled_ns: u64,
};

const Set = struct {
    lock: jc.SpinLock = .{},
    ways: [WAYS]Slot,
};

pub const Table = struct {
    gpa: Allocator,
    sets: []Set,
    /// Every wide slot's body, one allocation (`body_words` per slot).
    bodies: []Atomic(u64),
    /// Compact 4,096-slot per-ino header table (lazily materialized).
    heads: []HeadSet,
    /// Compact 16,384-slot `(ino, block) → ?Mapping` table (lazily materialized).
    blocks: []BlockSet,
    body_words: usize,
    geo: layout.Geometry,
    /// The mount's slot-move epoch (`sym/slots/moves.Moves.epoch`); null
    /// = a flat mount, nothing moves.
    moves: ?*const Atomic(u64) = null,

    pub fn init(gpa: Allocator, record_cap: usize, geo: layout.Geometry) Allocator.Error!Table {
        const words = bodyWords(record_cap);
        const sets = try gpa.alloc(Set, SETS);
        errdefer gpa.free(sets);
        // Lazily materialized (`mem/lazy.zig`): a body is resident once a
        // fill wrote it — the table was 16 MiB of an idle daemon, written
        // at birth by the allocator's `undefined` fill.
        const bodies = try lazy.alloc(Atomic(u64), words * SLOTS);
        errdefer lazy.free(Atomic(u64), bodies);
        const heads = try lazy.alloc(HeadSet, HEAD_SETS);
        errdefer lazy.free(HeadSet, heads);
        const blocks = try lazy.alloc(BlockSet, BLOCK_SETS);
        errdefer lazy.free(BlockSet, blocks);
        for (sets, 0..) |*set, si| {
            set.* = .{ .ways = undefined };
            for (&set.ways, 0..) |*s, wi| {
                s.* = .{ .w = undefined, .body = bodies[(si * WAYS + wi) * words ..][0..words], .filled_ns = 0 };
                for (&s.w) |*word| word.* = .init(0);
            }
        }
        stats.read_view_bytes.set(totalPoolBytes(record_cap));
        return .{ .gpa = gpa, .sets = sets, .bodies = bodies, .heads = heads, .blocks = blocks, .body_words = words, .geo = geo };
    }

    pub fn deinit(self: *Table) void {
        lazy.free(BlockSet, self.blocks);
        lazy.free(HeadSet, self.heads);
        lazy.free(Atomic(u64), self.bodies);
        self.gpa.free(self.sets);
        stats.read_view_bytes.set(0);
        self.* = undefined;
    }

    /// The fixed pool as the budget sees it (charter §6.2 R5): bytes as
    /// floor and gauge, weight 0, no shed — a reader's borrowed words
    /// cannot be returned under it.
    pub fn component(_: *Table) budget.Component {
        return budget.Component.init("read_view", stats.read_view_bytes.load(), 0, .{ .gauge = &stats.read_view_bytes }, null);
    }

    pub fn bindMoves(self: *Table, epoch: ?*const Atomic(u64)) void {
        self.moves = epoch;
    }

    /// The epoch a fill records and a hit compares.
    pub fn movesNow(self: *const Table) u64 {
        const m = self.moves orelse return 0;
        return m.load(.acquire);
    }

    fn setOf(self: *Table, ino: u64) *Set {
        return &self.sets[@intCast(dlm.splitmix64(ino) & (SETS - 1))];
    }

    fn headSetOf(self: *Table, ino: u64) *HeadSet {
        return &self.heads[@intCast(dlm.splitmix64(ino) & (HEAD_SETS - 1))];
    }

    fn blockSetOf(self: *Table, ino: u64, block: u32) *BlockSet {
        const h = dlm.splitmix64(ino ^ dlm.splitmix64(block));
        return &self.blocks[@intCast(h & (BLOCK_SETS - 1))];
    }

    // ---- the compact header & block hit paths ----

    pub const ShapeSnap = struct {
        size: u64,
        flags: u32,
        kind: layout.Kind,
    };

    /// Compact per-ino shape lookup (`size`, `flags`, `kind`) off the 4,096-slot
    /// header table: 7 acquire loads, zero `Mapping` decode, witness-validated.
    pub fn lookupShape(self: *Table, ino: u64) ?ShapeSnap {
        return self.lookupShapeInner(ino, true);
    }

    /// Advisory shape hint for `DataPlane.writeHoldEligible`: same seqlock +
    /// slot-move check as `lookupShape`, but tolerates `ino_witness` bumps
    /// (e.g. a 4 MiB block-map merge or times drain during a sequential write
    /// stream, neither of which changes layout kind or shrinks size). Never
    /// used for load-bearing admission (`sharedProbe` uses `lookupShape`).
    pub fn lookupShapeHint(self: *Table, ino: u64) ?ShapeSnap {
        return self.lookupShapeInner(ino, false);
    }

    fn lookupShapeInner(self: *Table, ino: u64, check_witness: bool) ?ShapeSnap {
        const set = self.headSetOf(ino);
        for (&set.ways) |*s| {
            const s0 = s.w[W_SEQ].load(.acquire);
            if (s.w[W_INO].load(.acquire) != ino) continue;
            if (s0 & 1 != 0) {
                stats.read_view_torn.inc();
                return null;
            }
            const gen = if (check_witness) s.w[W_GEN].load(.acquire) else 0;
            const moves = s.w[W_MOVES].load(.acquire);
            const size = s.w[W_SIZE].load(.acquire);
            const head = s.w[W_HEAD].load(.acquire);
            const flags = s.w[W_FLAGS].load(.acquire);
            if (s.w[W_SEQ].load(.acquire) != s0) {
                stats.read_view_torn.inc();
                return null;
            }
            if ((check_witness and ino_witness.genOf(ino) != gen) or self.movesNow() != moves) {
                stats.read_view_stale.inc();
                return null;
            }
            const kind_tag: u8 = @truncate(head & HEAD_KIND_MASK);
            const kind: layout.Kind = if (kind_tag == 0) .inline_ else (layout.Kind.fromByte(kind_tag - 1) catch return null);
            stats.read_view_head_hits.inc();
            return .{ .size = size, .flags = @truncate(flags), .kind = kind };
        }
        stats.read_view_head_misses.inc();
        return null;
    }

    /// Compact per-ino header lookup (4,096 slots, acquire-only, zero RMW).
    /// Returns `{size, flags, point}` with `point.binding == null`.
    pub fn lookupHead(self: *Table, ino: u64) ?Found {
        const set = self.headSetOf(ino);
        for (&set.ways) |*s| {
            const s0 = s.w[W_SEQ].load(.acquire);
            if (s.w[W_INO].load(.acquire) != ino) continue;
            if (s0 & 1 != 0) {
                stats.read_view_torn.inc();
                return null;
            }
            const gen = s.w[W_GEN].load(.acquire);
            const moves = s.w[W_MOVES].load(.acquire);
            const size = s.w[W_SIZE].load(.acquire);
            const head = s.w[W_HEAD].load(.acquire);
            const kvgen = s.w[W_KVGEN].load(.acquire);
            const flags = s.w[W_FLAGS].load(.acquire);
            const atime = s.w[HEAD_W_ATIME].load(.acquire);
            const mtime = s.w[HEAD_W_MTIME].load(.acquire);
            const ctime = s.w[HEAD_W_CTIME].load(.acquire);
            const ugid = s.w[HEAD_W_UGID].load(.acquire);
            const projid: u32 = @truncate(s.w[HEAD_W_PROJID].load(.acquire));
            var fid: [2]u64 = undefined;
            for (&fid, 0..) |*f, i| f.* = s.w[W_FID + i].load(.acquire);
            var dc: [MAPPING_WORDS]u64 = undefined;
            for (&dc, 0..) |*d, i| d.* = s.w[W_DC + i].load(.acquire);
            if (s.w[W_SEQ].load(.acquire) != s0) {
                stats.read_view_torn.inc();
                return null;
            }
            if (ino_witness.genOf(ino) != gen or self.movesNow() != moves) {
                stats.read_view_stale.inc();
                return null;
            }
            var found = decodeFound(self.geo, size, @truncate(flags), head, kvgen, fid, dc, null) orelse return null;
            found.atime = atime;
            found.mtime = mtime;
            found.ctime = ctime;
            found.uid = @truncate(ugid);
            found.gid = @truncate(ugid >> @bitSizeOf(u32));
            found.projid = projid;
            stats.read_view_head_hits.inc();
            return found;
        }
        stats.read_view_head_misses.inc();
        return null;
    }

    /// Lock-free `(ino, block) → ?Mapping` lookup (16,384 slots, acquire-only,
    /// zero RMW). Covers both > 256 hot striped files and `kvmap` (> 5.2 GiB)
    /// files without touching `WindowCache.lock` or `TREE_BLOCK_MAP`.
    pub fn lookupBlock(self: *Table, ino: u64, block: u32) BlockLookup {
        const set = self.blockSetOf(ino, block);
        for (&set.ways) |*s| {
            const s0 = s.w[BW_SEQ].load(.acquire);
            if (s.w[BW_INO].load(.acquire) != ino) continue;
            const bk = s.w[BW_KEY].load(.acquire);
            const tag: u8 = @truncate(bk >> BLOCK_TAG_SHIFT);
            if (tag == BLOCK_TAG_EMPTY or @as(u32, @truncate(bk)) != block) continue;
            if (s0 & 1 != 0) {
                stats.read_view_torn.inc();
                return .miss;
            }
            const gen = s.w[BW_GEN].load(.acquire);
            const moves = s.w[BW_MOVES].load(.acquire);
            var map_words: [MAPPING_WORDS]u64 = undefined;
            if (tag == BLOCK_TAG_MAPPING) {
                for (&map_words, 0..) |*m, i| m.* = s.w[BW_MAP + i].load(.acquire);
            }
            if (s.w[BW_SEQ].load(.acquire) != s0) {
                stats.read_view_torn.inc();
                return .miss;
            }
            if (ino_witness.genOf(ino) != gen or self.movesNow() != moves) {
                stats.read_view_stale.inc();
                return .miss;
            }
            if (tag == BLOCK_TAG_HOLE) {
                stats.read_view_block_hits.inc();
                return .hole;
            }
            if (tag != BLOCK_TAG_MAPPING) return .miss;
            const m = mappingOfWords(map_words, self.geo.chunk) catch return .miss;
            stats.read_view_block_hits.inc();
            return .{ .mapping = m };
        }
        stats.read_view_block_misses.inc();
        return .miss;
    }

    // ---- the hit path ----

    /// `ino`'s facts and, for a striped inline map, `block`'s binding —
    /// current as of the return, or null (a miss, a stale slot, a torn
    /// read, an entry the window law refuses: the KV path answers).
    pub fn lookup(self: *Table, ino: u64, block: ?u32) ?Found {
        const set = self.setOf(ino);
        for (&set.ways) |*s| {
            const s0 = s.w[W_SEQ].load(.acquire);
            if (s.w[W_INO].load(.acquire) != ino) continue;
            // Mid-fill (seq odd): torn, not a miss — the fill in flight
            // carries this ino current, so the caller's own fill is skipped.
            if (s0 & 1 != 0) {
                stats.read_view_torn.inc();
                return null;
            }
            const gen = s.w[W_GEN].load(.acquire);
            const moves = s.w[W_MOVES].load(.acquire);
            const size = s.w[W_SIZE].load(.acquire);
            const head = s.w[W_HEAD].load(.acquire);
            const kvgen = s.w[W_KVGEN].load(.acquire);
            const n = s.w[W_N].load(.acquire);
            const flags = s.w[W_FLAGS].load(.acquire);
            var fid: [2]u64 = undefined;
            for (&fid, 0..) |*f, i| f.* = s.w[W_FID + i].load(.acquire);
            var dc: [MAPPING_WORDS]u64 = undefined;
            for (&dc, 0..) |*d, i| d.* = s.w[W_DC + i].load(.acquire);
            const kind_tag: u8 = @truncate(head & HEAD_KIND_MASK);
            var entry: ?[ENTRY_WORDS]u64 = null;
            if (block) |b| if (kind_tag == @as(u8, @backingInt(layout.Kind.striped)) + 1 and head & HEAD_KVMAP == 0) {
                entry = self.findEntry(s, @min(n, self.body_words / ENTRY_WORDS), b);
            };
            if (s.w[W_SEQ].load(.acquire) != s0) {
                stats.read_view_torn.inc();
                return null;
            }
            if (ino_witness.genOf(ino) != gen or self.movesNow() != moves) {
                stats.read_view_stale.inc();
                return null;
            }
            const found = decodeFound(self.geo, size, @truncate(flags), head, kvgen, fid, dc, entry) orelse return null;
            stats.read_view_hits.inc();
            return found;
        }
        stats.read_view_misses.inc();
        return null;
    }

    /// The inline payload of `ino` from `offset` into `out`: bytes copied,
    /// or null when the view cannot answer (a miss, stale, torn, not an
    /// inline file). Validated like `lookup`.
    pub fn inlineData(self: *Table, ino: u64, offset: u64, out: []u8) ?usize {
        const set = self.setOf(ino);
        for (&set.ways) |*s| {
            const s0 = s.w[W_SEQ].load(.acquire);
            if (s.w[W_INO].load(.acquire) != ino) continue;
            if (s0 & 1 != 0) {
                stats.read_view_torn.inc();
                return null;
            }
            const gen = s.w[W_GEN].load(.acquire);
            const moves = s.w[W_MOVES].load(.acquire);
            const head = s.w[W_HEAD].load(.acquire);
            const len = @min(s.w[W_N].load(.acquire), self.body_words * WORD);
            const kind_tag: u8 = @truncate(head & HEAD_KIND_MASK);
            if (kind_tag != @as(u8, @backingInt(layout.Kind.inline_)) + 1) return null;
            var n: usize = 0;
            if (offset < len) {
                n = @intCast(@min(out.len, len - offset));
                var i: usize = 0;
                while (i < n) {
                    const at: usize = @intCast(offset + i);
                    const word = s.body[at / WORD].load(.acquire);
                    const bytes = std.mem.toBytes(std.mem.nativeToLittle(u64, word));
                    const from = at % WORD;
                    const take = @min(WORD - from, n - i);
                    @memcpy(out[i..][0..take], bytes[from..][0..take]);
                    i += take;
                }
            }
            if (s.w[W_SEQ].load(.acquire) != s0) {
                stats.read_view_torn.inc();
                return null;
            }
            if (ino_witness.genOf(ino) != gen or self.movesNow() != moves) {
                stats.read_view_stale.inc();
                return null;
            }
            stats.read_view_hits.inc();
            return n;
        }
        stats.read_view_misses.inc();
        return null;
    }

    /// Binary search of the inline map's `n` entries for `block`: the six
    /// words of the entry, or null (a hole). Every load acquire; a fill in
    /// flight may make the words garbage, which the seq recheck discards.
    fn findEntry(_: *Table, s: *const Slot, n: u64, block: u32) ?[ENTRY_WORDS]u64 {
        var lo: usize = 0;
        var hi: usize = @intCast(n);
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            const b: u32 = @truncate(s.body[mid * ENTRY_WORDS].load(.acquire));
            if (b < block) lo = mid + 1 else hi = mid;
        }
        if (lo >= n) return null;
        var e: [ENTRY_WORDS]u64 = undefined;
        for (&e, 0..) |*w, i| w.* = s.body[lo * ENTRY_WORDS + i].load(.acquire);
        if (@as(u32, @truncate(e[0])) != block) return null;
        return e;
    }

    fn decodeFound(geo: layout.Geometry, size: u64, flags: u32, head: u64, kvgen: u64, fid: [2]u64, dc: [MAPPING_WORDS]u64, entry: ?[ENTRY_WORDS]u64) ?Found {
        const kind_tag: u8 = @truncate(head & HEAD_KIND_MASK);
        if (kind_tag == 0) return .{ .size = size, .flags = flags, .point = null };
        const kind = layout.Kind.fromByte(kind_tag - 1) catch return null;
        var file_id: layout.FileId = undefined;
        std.mem.writeInt(u64, file_id[0..8], fid[0], .little);
        std.mem.writeInt(u64, file_id[8..16], fid[1], .little);
        const durable_copy: ?layout.Mapping = if (head & HEAD_DURABLE_COPY != 0) (mappingOfWords(dc, geo.chunk) catch return null) else null;
        const kvmap: ?layout.Layout.KvmapHead = if (head & HEAD_KVMAP != 0) .{
            .sweep = if (head & HEAD_SWEEP != 0) @as(u32, @truncate(head >> HEAD_SWEEP_SHIFT)) else null,
            .gen = if (head & HEAD_MAP_GEN != 0) kvgen else null,
        } else null;
        var binding: ?layout.Mapping = null;
        if (entry) |e| {
            if (e[0] >> ENTRY_RESERVED_SHIFT != 0) return null;
            var m: [MAPPING_WORDS]u64 = undefined;
            @memcpy(&m, e[1..]);
            binding = mappingOfWords(m, geo.chunk) catch return null;
        }
        return .{ .size = size, .flags = flags, .point = .{ .kind = kind, .size = size, .file_id = file_id, .durable_copy = durable_copy, .kvmap = kvmap, .binding = binding } };
    }

    fn mappingOfWords(words: [MAPPING_WORDS]u64, chunk: u64) layout.LayoutError!layout.Mapping {
        var bytes: [layout.MAPPING_WIRE_LEN]u8 = undefined;
        for (words, 0..) |w, i| std.mem.writeInt(u64, bytes[i * 8 ..][0..8], w, .little);
        return layout.Mapping.decode(std.mem.bytesToValue(layout.MappingWire, &bytes), chunk);
    }

    // ---- the fill path (the KV path's exit) ----

    const EncodedHead = struct {
        head: u64 = 0,
        kvgen: u64 = 0,
        n: u64 = 0,
        fid: [2]u64 = .{ 0, 0 },
        dc: [MAPPING_WORDS]u64 = @splat(0),
        body_src: []const u8 = &.{},
    };

    fn encodeHead(geo: layout.Geometry, record: ?[]const u8) ?EncodedHead {
        var enc: EncodedHead = .{};
        if (record) |bytes| {
            const l = layout.decodeHead(bytes, geo) catch {
                stats.read_view_fill_refused.inc();
                return null;
            };
            enc.head = @as(u64, @backingInt(l.kind)) + 1;
            enc.fid[0] = std.mem.readInt(u64, l.file_id[0..8], .little);
            enc.fid[1] = std.mem.readInt(u64, l.file_id[8..16], .little);
            if (l.durableCopy()) |m| {
                enc.head |= HEAD_DURABLE_COPY;
                const wire = std.mem.toBytes(m.encode());
                for (&enc.dc, 0..) |*d, i| d.* = std.mem.readInt(u64, wire[i * 8 ..][0..8], .little);
            }
            if (l.kvmapHead()) |k| {
                enc.head |= HEAD_KVMAP;
                if (k.sweep) |s| enc.head |= HEAD_SWEEP | (@as(u64, s) << HEAD_SWEEP_SHIFT);
                if (k.gen) |g| {
                    enc.head |= HEAD_MAP_GEN;
                    enc.kvgen = g;
                }
            }
            switch (l.kind) {
                .inline_ => {
                    enc.n = l.data.len;
                    enc.body_src = l.data;
                },
                .striped => if (l.kvmapHead() == null) {
                    enc.n = l.entries.len;
                    enc.body_src = std.mem.sliceAsBytes(l.entries);
                },
                .staged, .packed_ => {},
            }
        }
        return enc;
    }

    fn fillHeadEncoded(self: *Table, ino: u64, facts: InodeFacts, enc: EncodedHead, gen: u64, moves: u64) void {
        const set = self.headSetOf(ino);
        set.lock.lock();
        defer set.lock.unlock();
        var vi: usize = 0;
        var found_match = false;
        var empty_i: ?usize = null;
        var oldest_i: usize = 0;
        for (&set.ways, 0..) |*s, wi| {
            const held = s.w[W_INO].load(.monotonic);
            if (held == ino) {
                vi = wi;
                found_match = true;
                break;
            }
            if (held == 0 and empty_i == null) empty_i = wi;
            if (set.filled_ns[wi] < set.filled_ns[oldest_i]) oldest_i = wi;
        }
        if (!found_match) vi = empty_i orelse oldest_i;
        const s = &set.ways[vi];
        if (s.w[W_INO].load(.monotonic) == ino and s.w[W_GEN].load(.monotonic) >= gen and s.w[W_MOVES].load(.monotonic) >= moves) {
            return;
        }
        _ = s.w[W_SEQ].fetchAdd(1, .acq_rel);
        s.w[W_INO].store(ino, .monotonic);
        s.w[W_GEN].store(gen, .monotonic);
        s.w[W_MOVES].store(moves, .monotonic);
        s.w[W_SIZE].store(facts.size, .monotonic);
        s.w[W_FLAGS].store(facts.flags, .monotonic);
        s.w[HEAD_W_ATIME].store(facts.atime, .monotonic);
        s.w[HEAD_W_MTIME].store(facts.mtime, .monotonic);
        s.w[HEAD_W_CTIME].store(facts.ctime, .monotonic);
        s.w[HEAD_W_UGID].store(@as(u64, facts.uid) | (@as(u64, facts.gid) << @bitSizeOf(u32)), .monotonic);
        s.w[HEAD_W_PROJID].store(facts.projid, .monotonic);
        s.w[W_HEAD].store(enc.head, .monotonic);
        s.w[W_KVGEN].store(enc.kvgen, .monotonic);
        s.w[W_N].store(enc.n, .monotonic);
        for (enc.fid, 0..) |f, i| s.w[W_FID + i].store(f, .monotonic);
        for (enc.dc, 0..) |d, i| s.w[W_DC + i].store(d, .monotonic);
        _ = s.w[W_SEQ].fetchAdd(1, .release);
        set.filled_ns[vi] = clock.monotonicCoarseNs();
        stats.read_view_head_fills.inc();
    }

    /// Fill ONLY the 128 B compact header table (zero 64 KiB body copy).
    pub fn fillHead(self: *Table, ino: u64, facts: InodeFacts, record: ?[]const u8, gen: u64, moves: u64) void {
        const enc = encodeHead(self.geo, record) orelse return;
        self.fillHeadEncoded(ino, facts, enc, gen, moves);
    }

    /// Fill one `(ino, block) → ?Mapping` entry in the compact block table.
    pub fn fillBlock(self: *Table, ino: u64, block: u32, binding: ?layout.Mapping, gen: u64, moves: u64) void {
        var map_words: [MAPPING_WORDS]u64 = @splat(0);
        const tag: u8 = if (binding) |m| blk: {
            const wire = std.mem.toBytes(m.encode());
            for (&map_words, 0..) |*d, i| d.* = std.mem.readInt(u64, wire[i * 8 ..][0..8], .little);
            break :blk BLOCK_TAG_MAPPING;
        } else BLOCK_TAG_HOLE;
        const key_word: u64 = (@as(u64, tag) << BLOCK_TAG_SHIFT) | @as(u64, block);
        const set = self.blockSetOf(ino, block);
        set.lock.lock();
        defer set.lock.unlock();
        var vi: usize = 0;
        var found_match = false;
        var empty_i: ?usize = null;
        var oldest_i: usize = 0;
        for (&set.ways, 0..) |*s, wi| {
            const held_ino = s.w[BW_INO].load(.monotonic);
            const held_bk = s.w[BW_KEY].load(.monotonic);
            const held_tag: u8 = @truncate(held_bk >> BLOCK_TAG_SHIFT);
            if (held_ino == ino and held_tag != BLOCK_TAG_EMPTY and @as(u32, @truncate(held_bk)) == block) {
                vi = wi;
                found_match = true;
                break;
            }
            if ((held_ino == 0 or held_tag == BLOCK_TAG_EMPTY) and empty_i == null) empty_i = wi;
            if (set.filled_ns[wi] < set.filled_ns[oldest_i]) oldest_i = wi;
        }
        if (!found_match) vi = empty_i orelse oldest_i;
        const s = &set.ways[vi];
        if (found_match and s.w[BW_GEN].load(.monotonic) >= gen and s.w[BW_MOVES].load(.monotonic) >= moves) {
            return;
        }
        _ = s.w[BW_SEQ].fetchAdd(1, .acq_rel);
        s.w[BW_INO].store(ino, .monotonic);
        s.w[BW_GEN].store(gen, .monotonic);
        s.w[BW_MOVES].store(moves, .monotonic);
        s.w[BW_KEY].store(key_word, .monotonic);
        if (tag == BLOCK_TAG_MAPPING) {
            for (map_words, 0..) |m, i| s.w[BW_MAP + i].store(m, .monotonic);
        }
        _ = s.w[BW_SEQ].fetchAdd(1, .release);
        set.filled_ns[vi] = clock.monotonicCoarseNs();
        stats.read_view_block_fills.inc();
    }

    /// Install `ino`'s facts read under witness generation `gen` and
    /// slot-move epoch `moves` (both captured BEFORE the lookups that
    /// produced `facts` and `record`). `record` is the layout record's
    /// bytes (null = none). Always installs into the 4,096-slot compact
    /// header table, and also into the 256-slot wide table when a victim is
    /// available past `REFILL_MIN_NS`.
    pub fn fill(self: *Table, ino: u64, facts: InodeFacts, record: ?[]const u8, gen: u64, moves: u64) void {
        const enc = encodeHead(self.geo, record) orelse return;
        self.fillHeadEncoded(ino, facts, enc, gen, moves);
        if (enc.body_src.len > self.body_words * WORD) {
            stats.read_view_fill_refused.inc();
            return;
        }
        const set = self.setOf(ino);
        set.lock.lock();
        defer set.lock.unlock();
        const s = self.victim(set, ino) orelse {
            stats.read_view_fill_refused.inc();
            return;
        };
        // One fill per generation: a way already holding `ino` as of this
        // filler's generations (or newer — a concurrent filler got there
        // first) is left alone. Without this, every op that read the slot
        // mid-fill (a miss) queued a fill of its own, and 32 writers on one
        // file kept the set lock busy with 36 KiB copies for good
        // (rw4k-q32j1: 707 k fills for 3 M writes, p99 54 → 2,100 µs).
        if (s.w[W_INO].load(.monotonic) == ino and s.w[W_GEN].load(.monotonic) >= gen and s.w[W_MOVES].load(.monotonic) >= moves) {
            stats.read_view_fill_redundant.inc();
            return;
        }
        // The seq odd (acq_rel: no store below is hoisted above it), the
        // words, the seq even (release: every store is before it).
        _ = s.w[W_SEQ].fetchAdd(1, .acq_rel);
        s.w[W_INO].store(ino, .monotonic);
        s.w[W_GEN].store(gen, .monotonic);
        s.w[W_MOVES].store(moves, .monotonic);
        s.w[W_SIZE].store(facts.size, .monotonic);
        s.w[W_FLAGS].store(facts.flags, .monotonic);
        s.w[W_HEAD].store(enc.head, .monotonic);
        s.w[W_KVGEN].store(enc.kvgen, .monotonic);
        s.w[W_N].store(enc.n, .monotonic);
        for (enc.fid, 0..) |f, i| s.w[W_FID + i].store(f, .monotonic);
        for (enc.dc, 0..) |d, i| s.w[W_DC + i].store(d, .monotonic);
        var i: usize = 0;
        var wi: usize = 0;
        while (i < enc.body_src.len) : (wi += 1) {
            var word: [WORD]u8 = @splat(0);
            const take = @min(WORD, enc.body_src.len - i);
            @memcpy(word[0..take], enc.body_src[i..][0..take]);
            s.body[wi].store(std.mem.readInt(u64, &word, .little), .monotonic);
            i += take;
        }
        _ = s.w[W_SEQ].fetchAdd(1, .release);
        s.filled_ns = clock.monotonicNs();
        stats.read_view_fills.inc();
    }

    /// Under the set lock: the way holding `ino`, else an empty way, else
    /// the oldest fill past the refill floor; null = every way is a hot
    /// file filled within the floor.
    fn victim(_: *Table, set: *Set, ino: u64) ?*Slot {
        var empty: ?*Slot = null;
        var oldest: ?*Slot = null;
        for (&set.ways) |*s| {
            const held = s.w[W_INO].load(.monotonic);
            if (held == ino) return s;
            if (held == 0) {
                if (empty == null) empty = s;
                continue;
            }
            if (oldest == null or s.filled_ns < oldest.?.filled_ns) oldest = s;
        }
        if (empty) |e| return e;
        const o = oldest.?;
        if (clock.monotonicNs() -| o.filled_ns < REFILL_MIN_NS) return null;
        return o;
    }

    /// `ino`'s slots emptied (the inode destroyed or shifted): the wide and
    /// compact header ways are freed at once, and bumping `ino_witness`
    /// invalidates every `(ino, block)` entry in the block table in O(1).
    pub fn forget(self: *Table, ino: u64) void {
        {
            const set = self.setOf(ino);
            set.lock.lock();
            defer set.lock.unlock();
            for (&set.ways) |*s| if (s.w[W_INO].load(.monotonic) == ino) {
                _ = s.w[W_SEQ].fetchAdd(1, .acq_rel);
                s.w[W_INO].store(0, .monotonic);
                _ = s.w[W_SEQ].fetchAdd(1, .release);
                s.filled_ns = 0;
            };
        }
        {
            const hset = self.headSetOf(ino);
            hset.lock.lock();
            defer hset.lock.unlock();
            for (&hset.ways, 0..) |*s, wi| if (s.w[W_INO].load(.monotonic) == ino) {
                _ = s.w[W_SEQ].fetchAdd(1, .acq_rel);
                s.w[W_INO].store(0, .monotonic);
                _ = s.w[W_SEQ].fetchAdd(1, .release);
                hset.filled_ns[wi] = 0;
            };
        }
        ino_witness.touch(ino);
    }
};

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const testing = std.testing;

const test_geo: layout.Geometry = .{ .chunk = layout.DEFAULT_CHUNK, .inline_ceiling = 60 * 1024 };

fn stripedRecord(gpa: Allocator, size: u64, blocks: u32, vol_tag: u64) ![]u8 {
    const entries = try gpa.alloc(layout.MapEntryWire, blocks);
    defer gpa.free(entries);
    for (entries, 0..) |*e, b| e.* = (layout.MapEntry{ .block = @intCast(b), .mapping = layout.Mapping.wholeBlock(vol_tag, (b + 1) * layout.DEFAULT_CHUNK, 7) }).encode();
    return layout.Layout.stripedInline(size, entries).encodeAlloc(gpa);
}

test "derivations: 64 sets × 4 ways wide + 4,096 compact headers + 16,384 block entries" {
    try testing.expectEqual(@as(usize, 256), SLOTS);
    try testing.expectEqual(@as(usize, 4096), HEAD_SLOTS);
    try testing.expectEqual(@as(usize, 16384), BLOCK_SLOTS);
    try testing.expectEqual(@as(usize, 128), HEADER_BYTES);
    try testing.expectEqual(@as(usize, 128 + 65_536), slotBytes(65_536));
    try testing.expectEqual(@as(usize, 256 * (128 + 65_536)), SLOTS * slotBytes(65_536));
    try testing.expectEqual(@as(usize, 256 * (128 + 16_384)), SLOTS * slotBytes(16_384));
    try testing.expect(totalPoolBytes(65_536) > SLOTS * slotBytes(65_536));
    // The widest inline map the cap admits fits the body in words.
    const entries_max = (65_536 - layout.LAYOUT_HEADER_LEN - 4) / layout.MAP_ENTRY_WIRE_LEN;
    try testing.expect(entries_max * ENTRY_WORDS <= bodyWords(65_536));
}

test "a filled ino hits with its size, kind and every block's binding (a hole past the map); another ino misses; the witness moving stales it until a refill under the new generation; the slot-move epoch likewise; forget empties the way" {
    var t = try Table.init(testing.allocator, 65_536, test_geo);
    defer t.deinit();
    try testing.expectEqual(@as(u64, totalPoolBytes(65_536)), stats.read_view_bytes.load());
    const ino: u64 = 4242;
    const rec = try stripedRecord(testing.allocator, 3 * layout.DEFAULT_CHUNK, 768, 11);
    defer testing.allocator.free(rec);
    const hits0 = stats.read_view_hits.load();
    const misses0 = stats.read_view_misses.load();
    const stale0 = stats.read_view_stale.load();
    try testing.expect(t.lookup(ino, 0) == null);
    try testing.expectEqual(misses0 + 1, stats.read_view_misses.load());
    const g = ino_witness.genOf(ino);
    t.fill(ino, .{ .size = 3 * layout.DEFAULT_CHUNK }, rec, g, t.movesNow());
    // Every block resolves off the view; a hole past the map is null.
    var b: u32 = 0;
    while (b < 768) : (b += 7) {
        const f = t.lookup(ino, b) orelse return error.TestExpectedEqual;
        try testing.expectEqual(@as(u64, 3 * layout.DEFAULT_CHUNK), f.size);
        try testing.expectEqual(layout.Kind.striped, f.point.?.kind);
        try testing.expectEqual(@as(u64, (b + 1) * layout.DEFAULT_CHUNK), f.point.?.binding.?.offset);
        try testing.expectEqual(@as(u64, 11), f.point.?.binding.?.vol_tag);
    }
    const hole = t.lookup(ino, 768) orelse return error.TestExpectedEqual;
    try testing.expect(hole.point.?.binding == null);
    const head_only = t.lookup(ino, null) orelse return error.TestExpectedEqual;
    try testing.expect(head_only.point.?.binding == null and head_only.point.?.kvmap == null);
    try testing.expect(t.lookup(ino + 1, 0) == null);
    const hits1 = stats.read_view_hits.load();
    try testing.expect(hits1 > hits0);
    // A record of the ino landed: the view is stale (one load tells).
    ino_witness.touch(ino);
    try testing.expect(t.lookup(ino, 3) == null);
    try testing.expectEqual(stale0 + 1, stats.read_view_stale.load());
    try testing.expectEqual(hits1, stats.read_view_hits.load());
    // The refill under the new generation hits again, in the SAME way.
    const rec2 = try stripedRecord(testing.allocator, 4 * layout.DEFAULT_CHUNK, 768, 12);
    defer testing.allocator.free(rec2);
    // A fill under the generation the way already holds is redundant
    // (the ops that missed mid-fill never queue fills of their own).
    const redundant0 = stats.read_view_fill_redundant.load();
    const fills0 = stats.read_view_fills.load();
    t.fill(ino, .{ .size = 4 * layout.DEFAULT_CHUNK }, rec2, g, t.movesNow());
    try testing.expectEqual(redundant0 + 1, stats.read_view_fill_redundant.load());
    try testing.expectEqual(fills0, stats.read_view_fills.load());
    t.fill(ino, .{ .size = 4 * layout.DEFAULT_CHUNK }, rec2, ino_witness.genOf(ino), t.movesNow());
    try testing.expectEqual(fills0 + 1, stats.read_view_fills.load());
    const f2 = t.lookup(ino, 3) orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(u64, 12), f2.point.?.binding.?.vol_tag);
    try testing.expectEqual(@as(u64, 4 * layout.DEFAULT_CHUNK), f2.size);
    // The slot-move epoch: a lease transition stales every view.
    var epoch: Atomic(u64) = .init(0);
    t.bindMoves(&epoch);
    try testing.expect(t.lookup(ino, 3) != null);
    _ = epoch.fetchAdd(1, .release);
    try testing.expect(t.lookup(ino, 3) == null);
    t.fill(ino, .{ .size = 4 * layout.DEFAULT_CHUNK }, rec2, ino_witness.genOf(ino), t.movesNow());
    try testing.expect(t.lookup(ino, 3) != null);
    // No record: an inline file of zeros (size from the inode record).
    t.fill(ino + 5, .{ .size = 17 }, null, ino_witness.genOf(ino + 5), t.movesNow());
    const none = t.lookup(ino + 5, 0) orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(u64, 17), none.size);
    try testing.expect(none.point == null);
    try testing.expectEqual(@as(u32, 0), none.flags);
    // The inode record's flags ride the row, with or without a layout, and
    // a flag change (a record of the ino landed) stales it like the size.
    t.fill(ino + 6, .{ .size = 9, .flags = 0b110 }, null, ino_witness.genOf(ino + 6), t.movesNow());
    try testing.expectEqual(@as(u32, 0b110), (t.lookup(ino + 6, null) orelse return error.TestExpectedEqual).flags);
    t.fill(ino + 7, .{ .size = 4 * layout.DEFAULT_CHUNK, .flags = 0b10 }, rec2, ino_witness.genOf(ino + 7), t.movesNow());
    try testing.expectEqual(@as(u32, 0b10), (t.lookup(ino + 7, 3) orelse return error.TestExpectedEqual).flags);
    ino_witness.touch(ino + 7);
    try testing.expect(t.lookup(ino + 7, 3) == null);
    t.forget(ino);
    try testing.expect(t.lookup(ino, 3) == null);
    try testing.expect(t.lookup(ino + 5, 0) != null);
}

test "the kinds: a staged record carries its file id and durable copy, a packed one its tenant, a kvmap head its sweep cursor and generation (no binding: tree 7's); an inline record serves its payload validated; a record the head decode refuses is not cached" {
    var t = try Table.init(testing.allocator, 65_536, test_geo);
    defer t.deinit();
    const fid: layout.FileId = "0123456789abcdef".*;
    const copy = layout.Mapping.wholeBlock(3, 5 * layout.DEFAULT_CHUNK, 9);
    const staged = try layout.Layout.staged(1000, fid, copy).encodeAlloc(testing.allocator);
    defer testing.allocator.free(staged);
    t.fill(10, .{ .size = 1000 }, staged, ino_witness.genOf(10), 0);
    const s = (t.lookup(10, 0) orelse return error.TestExpectedEqual).point.?;
    try testing.expectEqual(layout.Kind.staged, s.kind);
    try testing.expectEqualSlices(u8, &fid, &s.file_id);
    try testing.expectEqual(copy.offset, s.durable_copy.?.offset);
    try testing.expect(s.binding == null);
    const tenant = layout.Mapping.tenant(3, 5 * layout.DEFAULT_CHUNK, 9, 8192, 1000);
    const packed_rec = try layout.Layout.packedTenant(1000, fid, tenant).encodeAlloc(testing.allocator);
    defer testing.allocator.free(packed_rec);
    t.fill(11, .{ .size = 1000 }, packed_rec, ino_witness.genOf(11), 0);
    const p = (t.lookup(11, 0) orelse return error.TestExpectedEqual).point.?;
    try testing.expectEqual(layout.Kind.packed_, p.kind);
    try testing.expectEqual(@as(u32, 8192), p.durable_copy.?.rel_off);
    try testing.expectEqual(@as(u32, 1000), p.durable_copy.?.len);
    const kv = try layout.Layout.stripedKvmap(1 << 40, 77, 5).encodeAlloc(testing.allocator);
    defer testing.allocator.free(kv);
    t.fill(12, .{ .size = 1 << 40 }, kv, ino_witness.genOf(12), 0);
    const k = (t.lookup(12, 3) orelse return error.TestExpectedEqual).point.?;
    try testing.expectEqual(layout.Kind.striped, k.kind);
    try testing.expectEqual(@as(?u32, 77), k.kvmap.?.sweep);
    try testing.expectEqual(@as(?u64, 5), k.kvmap.?.gen);
    try testing.expect(k.binding == null);
    const kv2 = try layout.Layout.stripedKvmap(1 << 40, null, null).encodeAlloc(testing.allocator);
    defer testing.allocator.free(kv2);
    t.fill(13, .{ .size = 1 << 40 }, kv2, ino_witness.genOf(13), 0);
    const k2 = (t.lookup(13, null) orelse return error.TestExpectedEqual).point.?;
    try testing.expect(k2.kvmap.?.sweep == null and k2.kvmap.?.gen == null);
    // Inline: the payload at any offset, clamped at the length.
    var payload: [1000]u8 = undefined;
    for (&payload, 0..) |*c, i| c.* = @truncate(i *% 31);
    const inl = try layout.Layout.inlineData(1000, &payload).encodeAlloc(testing.allocator);
    defer testing.allocator.free(inl);
    t.fill(14, .{ .size = 1000 }, inl, ino_witness.genOf(14), 0);
    try testing.expectEqual(layout.Kind.inline_, (t.lookup(14, null) orelse return error.TestExpectedEqual).point.?.kind);
    var out: [4096]u8 = undefined;
    try testing.expectEqual(@as(?usize, 1000), t.inlineData(14, 0, &out));
    try testing.expectEqualSlices(u8, &payload, out[0..1000]);
    try testing.expectEqual(@as(?usize, 7), t.inlineData(14, 993, &out));
    try testing.expectEqualSlices(u8, payload[993..], out[0..7]);
    try testing.expectEqual(@as(?usize, 0), t.inlineData(14, 1000, &out));
    try testing.expectEqual(@as(?usize, 100), t.inlineData(14, 3, out[0..100]));
    try testing.expectEqualSlices(u8, payload[3..103], out[0..100]);
    // Not inline: the view declines the payload ask; a miss declines too.
    try testing.expect(t.inlineData(10, 0, &out) == null);
    try testing.expect(t.inlineData(99, 0, &out) == null);
    // A corrupt record: refused, counted, the ino still misses.
    const refused0 = stats.read_view_fill_refused.load();
    t.fill(15, .{ .size = 5 }, &[_]u8{ 9, 9, 9 }, ino_witness.genOf(15), 0);
    try testing.expectEqual(refused0 + 1, stats.read_view_fill_refused.load());
    try testing.expect(t.lookup(15, 0) == null);
}

test "replacement: the four ways of a set hold four inos; a fifth within the refill floor is refused (counted) and the four stay; past the floor it replaces the oldest fill; a refill of a held ino never waits for the floor" {
    var t = try Table.init(testing.allocator, 16_384, test_geo);
    defer t.deinit();
    // Five inos of ONE set (probe the hash).
    var inos: [5]u64 = undefined;
    var found: usize = 0;
    var cand: u64 = 1;
    const target = dlm.splitmix64(1) & (SETS - 1);
    while (found < 5) : (cand += 1) {
        if (dlm.splitmix64(cand) & (SETS - 1) == target) {
            inos[found] = cand;
            found += 1;
        }
    }
    const rec = try stripedRecord(testing.allocator, 4 * layout.DEFAULT_CHUNK, 4, 1);
    defer testing.allocator.free(rec);
    for (inos[0..4]) |ino| t.fill(ino, .{ .size = 4 * layout.DEFAULT_CHUNK }, rec, ino_witness.genOf(ino), 0);
    for (inos[0..4]) |ino| try testing.expect(t.lookup(ino, 1) != null);
    const refused0 = stats.read_view_fill_refused.load();
    t.fill(inos[4], .{ .size = 4 * layout.DEFAULT_CHUNK }, rec, ino_witness.genOf(inos[4]), 0);
    try testing.expectEqual(refused0 + 1, stats.read_view_fill_refused.load());
    try testing.expect(t.lookup(inos[4], 1) == null);
    for (inos[0..4]) |ino| try testing.expect(t.lookup(ino, 1) != null);
    // A held ino refills at once (its own way) under a newer generation,
    // whatever the floor.
    const fills0 = stats.read_view_fills.load();
    ino_witness.touch(inos[2]);
    t.fill(inos[2], .{ .size = 5 * layout.DEFAULT_CHUNK }, rec, ino_witness.genOf(inos[2]), 0);
    try testing.expectEqual(fills0 + 1, stats.read_view_fills.load());
    try testing.expectEqual(@as(u64, 5 * layout.DEFAULT_CHUNK), (t.lookup(inos[2], 1) orelse return error.TestExpectedEqual).size);
    // Age the oldest way past the floor: the fifth takes it, the others stay.
    const set = t.setOf(inos[0]);
    var oldest: *Slot = &set.ways[0];
    for (&set.ways) |*s| if (s.filled_ns < oldest.filled_ns) {
        oldest = s;
    };
    const evicted = oldest.w[W_INO].load(.monotonic);
    oldest.filled_ns -= REFILL_MIN_NS;
    t.fill(inos[4], .{ .size = 4 * layout.DEFAULT_CHUNK }, rec, ino_witness.genOf(inos[4]), 0);
    try testing.expect(t.lookup(inos[4], 1) != null);
    try testing.expect(t.lookup(evicted, 1) == null);
    var kept: usize = 0;
    for (inos[0..4]) |ino| if (t.lookup(ino, 1) != null) {
        kept += 1;
    };
    try testing.expectEqual(@as(usize, 3), kept);
}

test "the seqlock under a racing filler: readers never see a binding of one record under the size of another — every hit is one fill's words, every torn or stale read a miss" {
    var t = try Table.init(testing.allocator, 65_536, test_geo);
    defer t.deinit();
    const ino: u64 = 777;
    const a = try stripedRecord(testing.allocator, 1, 768, 1);
    defer testing.allocator.free(a);
    const b = try stripedRecord(testing.allocator, 2, 768, 2);
    defer testing.allocator.free(b);
    t.fill(ino, .{ .size = 1 }, a, ino_witness.genOf(ino), 0);
    const Race = struct {
        var stop: Atomic(bool) = .init(false);
        var fills: u64 = 0;
        fn filler(tbl: *Table, ra: []const u8, rb: []const u8) void {
            var i: u64 = 0;
            while (!stop.load(.acquire)) : (i += 1) {
                const odd = i & 1 != 0;
                // A record changed: the witness moves, then the fill (one
                // per generation); a yield leaves the readers their window.
                ino_witness.touch(ino);
                tbl.fill(ino, .{ .size = if (odd) 2 else 1 }, if (odd) rb else ra, ino_witness.genOf(ino), 0);
                fills += 1;
                std.Thread.yield() catch {};
            }
        }
        fn reader(tbl: *Table, served: *u64, mismatched: *u64) void {
            var i: u32 = 0;
            while (!stop.load(.acquire)) : (i +%= 1) {
                const f = tbl.lookup(ino, i % 768) orelse continue;
                served.* += 1;
                if (f.point.?.binding.?.vol_tag != f.size) mismatched.* += 1;
            }
        }
    };
    var served: [4]u64 = @splat(0);
    var mismatched: [4]u64 = @splat(0);
    const w = try std.Thread.spawn(.{}, Race.filler, .{ &t, a, b });
    var readers: [4]std.Thread = undefined;
    for (&readers, 0..) |*r, i| r.* = try std.Thread.spawn(.{}, Race.reader, .{ &t, &served[i], &mismatched[i] });
    const t0 = clock.monotonicNs();
    while (clock.monotonicNs() - t0 < 200 * std.time.ns_per_ms) std.Thread.yield() catch {};
    Race.stop.store(true, .release);
    w.join();
    for (readers) |r| r.join();
    var total: u64 = 0;
    for (served, mismatched) |s, m| {
        total += s;
        try testing.expectEqual(@as(u64, 0), m);
    }
    try testing.expect(total > 0);
    try testing.expect(Race.fills > 0);
}

test "unified cache: 512 active striped files fit in HeadTable + BlockTable past the 256-slot wide cap; kvmap holes, unwritten flags, witness staling, slot moves, and forget all hold" {
    var t = try Table.init(testing.allocator, 65_536, test_geo);
    defer t.deinit();
    const rec = try stripedRecord(testing.allocator, 4 * layout.DEFAULT_CHUNK, 4, 9);
    defer testing.allocator.free(rec);

    // Fill 512 distinct striped inos (> 2× the 256-slot wide table cap).
    var i: u64 = 1;
    while (i <= 512) : (i += 1) {
        const ino: u64 = 10_000 + i;
        const g = ino_witness.genOf(ino);
        const m = t.movesNow();
        t.fillHead(ino, .{ .size = i * layout.DEFAULT_CHUNK, .flags = 0 }, rec, g, m);
        t.fillBlock(ino, 0, layout.Mapping.wholeBlock(9, i * layout.DEFAULT_CHUNK, 7), g, m);
        t.fillBlock(ino, 99, null, g, m);
    }

    // All 512 headers and both mapped + hole blocks resolve without wide-table thrash.
    var head_hits: usize = 0;
    var block_hits: usize = 0;
    i = 1;
    while (i <= 512) : (i += 1) {
        const ino: u64 = 10_000 + i;
        if (t.lookupHead(ino)) |h| {
            try testing.expectEqual(i * layout.DEFAULT_CHUNK, h.size);
            try testing.expectEqual(layout.Kind.striped, h.point.?.kind);
            head_hits += 1;
        }
        switch (t.lookupBlock(ino, 0)) {
            .mapping => |m| {
                try testing.expectEqual(@as(u64, 9), m.vol_tag);
                try testing.expectEqual(i * layout.DEFAULT_CHUNK, m.offset);
                block_hits += 1;
            },
            else => {},
        }
        switch (t.lookupBlock(ino, 99)) {
            .hole => {},
            else => {},
        }
    }
    // 4-way set-associative across 1,024 / 4,096 sets holds virtually all 512.
    try testing.expect(head_hits >= 505);
    try testing.expect(block_hits >= 505);

    // Unwritten flag round-trips faithfully through BlockTable.
    const u_ino: u64 = 99_999;
    var unw = layout.Mapping.wholeBlock(3, 8 * layout.DEFAULT_CHUNK, 42);
    unw.unwritten = true;
    t.fillBlock(u_ino, 5, unw, ino_witness.genOf(u_ino), t.movesNow());
    switch (t.lookupBlock(u_ino, 5)) {
        .mapping => |m| {
            try testing.expect(m.unwritten);
            try testing.expectEqual(@as(u64, 3), m.vol_tag);
            try testing.expectEqual(@as(u64, 8 * layout.DEFAULT_CHUNK), m.offset);
        },
        else => return error.TestExpectedEqual,
    }
    // Witness bump (e.g. TREE_BLOCK_MAP mutation) stales BlockTable at once.
    ino_witness.touch(u_ino);
    try testing.expectEqual(BlockLookup.miss, t.lookupBlock(u_ino, 5));

    // Slot-move epoch stales both HeadTable and BlockTable.
    var epoch = Atomic(u64).init(10);
    t.bindMoves(&epoch);
    const mv_ino: u64 = 88_888;
    t.fillHead(mv_ino, .{ .size = 4096 }, rec, ino_witness.genOf(mv_ino), t.movesNow());
    t.fillBlock(mv_ino, 2, layout.Mapping.wholeBlock(5, 4 * layout.DEFAULT_CHUNK, 1), ino_witness.genOf(mv_ino), t.movesNow());
    try testing.expect(t.lookupHead(mv_ino) != null);
    try testing.expect(t.lookupBlock(mv_ino, 2) == .mapping);
    epoch.store(11, .release);
    try testing.expect(t.lookupHead(mv_ino) == null);
    try testing.expectEqual(BlockLookup.miss, t.lookupBlock(mv_ino, 2));

    // `atime`/`mtime`/`ctime` round-trip faithfully through `HeadTable`.
    const ts_ino: u64 = 88_889;
    t.fillHead(ts_ino, .{ .size = 8192, .flags = 0x10, .atime = 1001, .mtime = 2002, .ctime = 3003 }, rec, ino_witness.genOf(ts_ino), t.movesNow());
    const ts_hit = t.lookupHead(ts_ino).?;
    try testing.expectEqual(@as(u64, 8192), ts_hit.size);
    try testing.expectEqual(@as(u32, 0x10), ts_hit.flags);
    try testing.expectEqual(@as(u64, 1001), ts_hit.atime);
    try testing.expectEqual(@as(u64, 2002), ts_hit.mtime);
    try testing.expectEqual(@as(u64, 3003), ts_hit.ctime);

    // `forget` clears both HeadTable and BlockTable (via witness touch).
    t.fillHead(mv_ino, .{ .size = 4096 }, rec, ino_witness.genOf(mv_ino), t.movesNow());
    t.fillBlock(mv_ino, 2, layout.Mapping.wholeBlock(5, 4 * layout.DEFAULT_CHUNK, 1), ino_witness.genOf(mv_ino), t.movesNow());
    t.forget(mv_ino);
    try testing.expect(t.lookupHead(mv_ino) == null);
    try testing.expectEqual(BlockLookup.miss, t.lookupBlock(mv_ino, 2));
}

test "block table seqlock under a racing filler: readers never see a mixed mapping across generations" {
    var t = try Table.init(testing.allocator, 65_536, test_geo);
    defer t.deinit();
    const ino: u64 = 77_777;
    const block: u32 = 13;
    const m1 = layout.Mapping.wholeBlock(1, 1 * layout.DEFAULT_CHUNK, 1);
    const m2 = layout.Mapping.wholeBlock(2, 2 * layout.DEFAULT_CHUNK, 2);
    t.fillBlock(ino, block, m1, ino_witness.genOf(ino), 0);
    const Race = struct {
        var stop: Atomic(bool) = .init(false);
        var fills: u64 = 0;
        fn filler(tbl: *Table, a: layout.Mapping, b: layout.Mapping) void {
            var i: u64 = 0;
            while (!stop.load(.acquire)) : (i += 1) {
                ino_witness.touch(ino);
                tbl.fillBlock(ino, block, if (i & 1 != 0) b else a, ino_witness.genOf(ino), 0);
                fills += 1;
                std.Thread.yield() catch {};
            }
        }
        fn reader(tbl: *Table, served: *u64, mixed: *u64) void {
            while (!stop.load(.acquire)) {
                switch (tbl.lookupBlock(ino, block)) {
                    .mapping => |m| {
                        served.* += 1;
                        if (m.offset != m.vol_tag * layout.DEFAULT_CHUNK or m.incarnation != m.vol_tag) mixed.* += 1;
                    },
                    .hole => mixed.* += 1,
                    .miss => {},
                }
            }
        }
    };
    var served: [4]u64 = @splat(0);
    var mixed: [4]u64 = @splat(0);
    const w = try std.Thread.spawn(.{}, Race.filler, .{ &t, m1, m2 });
    var readers: [4]std.Thread = undefined;
    for (&readers, 0..) |*r, i| r.* = try std.Thread.spawn(.{}, Race.reader, .{ &t, &served[i], &mixed[i] });
    const t0 = clock.monotonicNs();
    while (clock.monotonicNs() - t0 < 100 * std.time.ns_per_ms) std.Thread.yield() catch {};
    Race.stop.store(true, .release);
    w.join();
    for (readers) |r| r.join();
    var total: u64 = 0;
    for (served, mixed) |s, m| {
        total += s;
        try testing.expectEqual(@as(u64, 0), m);
    }
    try testing.expect(total > 0);
    try testing.expect(Race.fills > 0);
}

test "lookupShape serves (size, flags, kind) from the compact header table and invalidates on witness or slot-move bumps" {
    var t = try Table.init(testing.allocator, 65536, .default);
    defer t.deinit();
    var moves: Atomic(u64) = .init(1);
    t.bindMoves(&moves);
    const ino: u64 = 0x5555_0007;
    try testing.expect(t.lookupShape(ino) == null);
    const striped = layout.Layout.stripedInline(4 << 20, &.{});
    const rec = try striped.encodeAlloc(testing.allocator);
    defer testing.allocator.free(rec);
    const g0 = ino_witness.genOf(ino);
    t.fillHead(ino, .{ .size = 8 << 20, .flags = 0x10 }, rec, g0, 1);
    const s = t.lookupShape(ino).?;
    try testing.expectEqual(@as(u64, 8 << 20), s.size);
    try testing.expectEqual(@as(u32, 0x10), s.flags);
    try testing.expectEqual(layout.Kind.striped, s.kind);
    // Witness bump stales strict `lookupShape`, while advisory `lookupShapeHint`
    // survives witness bumps (so sequential streaming writes keep holding slots
    // across block-map merges) and still invalidates on slot moves or `forget`.
    ino_witness.touch(ino);
    try testing.expect(t.lookupShape(ino) == null);
    try testing.expectEqual(layout.Kind.striped, t.lookupShapeHint(ino).?.kind);
    // Re-fill under the new generation; slot-move bump stales both.
    const g1 = ino_witness.genOf(ino);
    t.fillHead(ino, .{ .size = 4096, .flags = 0 }, null, g1, 1);
    const s2 = t.lookupShape(ino).?;
    try testing.expectEqual(@as(u64, 4096), s2.size);
    try testing.expectEqual(layout.Kind.inline_, s2.kind);
    _ = moves.fetchAdd(1, .release);
    try testing.expect(t.lookupShape(ino) == null);
    try testing.expect(t.lookupShapeHint(ino) == null);
}
