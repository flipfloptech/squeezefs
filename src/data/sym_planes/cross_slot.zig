//! The cross-slot index (charter §5.5 "the shared-block index"; decision
//! 0002's row for its shape). PORTABLE.
//!
//! A block's references live in ONE slot tree (KD-SYM-8) except where a
//! clone, or a pack filled while its mount was alone, made two trees name
//! it. While every such tree is open at the holder its RAM count is the
//! whole truth. A slot that leaves the holder takes its records along: what
//! stands for them here is a TOKEN `(slot, block)` — "a slot tree held
//! elsewhere still references this block" — ONE per slot whatever the
//! number of its references, counted into the block's RAM refcount.
//!
//! The token is DURABLE, in tree 0 of the slot's OWN metadata volume,
//! journaled before the grant that takes the slot away: one ring orders the
//! two, so no crash leaves a lease without its tokens. Tree 0's record is
//! read only for a slot another appender leases (a slot open here counts
//! its references), so nothing has to be erased when a slot returns — the
//! next grant of the slot rewrites its records whole.
//!
//! A token leaves by: the lessee's shipped free (its trees hold no
//! reference to the block any more), or the slot's return, where the tree's
//! own records take its place.
//!
//! A shipped free speaks for the slots its sender KNEW it leased. One the
//! holder granted meanwhile (a ship in flight across the grant, a ship of a
//! dead session served late, a grant whose reply was lost) carries a token
//! the sender's word does not cover, so the ship carries the DIGEST of the
//! leases it was judged under — read BEFORE the sender probes its trees —
//! and a digest that is not the holder's own word of that member's leases
//! takes no token: the sender asks again.
//!
//! Records are bitmaps of `CHUNK_BLOCKS` blocks: a solo mount packs small
//! files over 64 rotor slots, so nearly every pack block of a volume gains
//! a token at a slot's departure.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const counters = @import("../../core/counters.zig");
const fuzzkit = @import("../../core/fuzzkit.zig");
const jc = @import("../../meta/journal_core.zig");
const key = @import("../../meta/key.zig");

/// Blocks per record: 128 B of bits is one journal record of ≈ 180 B for a
/// lone clone's token and 1.4 bits a token for a volume of solo packs.
pub const CHUNK_BLOCKS: u64 = 1024;
pub const WORD_BITS: u64 = @bitSizeOf(u64);
pub const WORDS: usize = CHUNK_BLOCKS / WORD_BITS;
pub const Bits = [WORDS]u64;

pub const KEY_LEN: usize = 1 + @sizeOf(u16) + 2 * @sizeOf(u64);
pub const VALUE_LEN: usize = (1 + WORDS) * @sizeOf(u64);
const VERSION: u8 = 1;

pub const stats = struct {
    /// Tokens standing at this holder.
    pub var cross_slot_tokens: counters.Gauge = .{};
    /// Tokens a departing slot or a member's clone took.
    pub var cross_slot_tokens_taken: counters.ShardedCounter = .{};
    /// Tokens a member's shipped free gave back.
    pub var cross_slot_tokens_consumed: counters.ShardedCounter = .{};
    /// Tokens the slot's return turned back into its tree's references.
    pub var cross_slot_tokens_returned: counters.ShardedCounter = .{};
    /// Tokens tree 0 named at the mount, for slots leased elsewhere.
    pub var cross_slot_tokens_recovered: counters.ShardedCounter = .{};
    /// Shipped frees answered `stale`: the sender's leases moved.
    pub var cross_slot_stale_ships: counters.ShardedCounter = .{};
    /// Returned slots whose references could not be read: every block their
    /// tokens name is pinned (a leak, never a free).
    pub var cross_slot_unread_returns: counters.Tripwire = .init("cross_slot_unread_returns");
    /// Records journaled into tree 0 (puts and deletes).
    pub var cross_slot_records_written: counters.ShardedCounter = .{};
};

// ---------------------------------------------------------------------------
// The record.
// ---------------------------------------------------------------------------

pub const RecordKey = struct { slot: u16, vol_tag: u64, chunk: u64 };
pub const Record = struct { key: RecordKey, bits: Bits };

pub const DecodeError = error{Corrupt};

/// `09 ‖ slot ‖ vol_tag ‖ chunk`, big-endian: a slot's records are one range.
pub fn encodeKey(k: RecordKey) [KEY_LEN]u8 {
    var out: [KEY_LEN]u8 = undefined;
    out[0] = key.TREE_SHARED_INDEX;
    std.mem.writeInt(u16, out[1..3], k.slot, .big);
    std.mem.writeInt(u64, out[3..11], k.vol_tag, .big);
    std.mem.writeInt(u64, out[11..19], k.chunk, .big);
    return out;
}

pub fn decodeKey(raw: []const u8) DecodeError!RecordKey {
    if (raw.len != KEY_LEN or raw[0] != key.TREE_SHARED_INDEX) return error.Corrupt;
    return .{ .slot = std.mem.readInt(u16, raw[1..3], .big), .vol_tag = std.mem.readInt(u64, raw[3..11], .big), .chunk = std.mem.readInt(u64, raw[11..19], .big) };
}

/// `version ‖ 0 × 7 ‖ bits` (little-endian words). An empty bitmap has no
/// record: canonical, so it is `Corrupt` when read.
pub fn encodeValue(bits: *const Bits) [VALUE_LEN]u8 {
    var out: [VALUE_LEN]u8 = @splat(0);
    out[0] = VERSION;
    for (bits, 0..) |w, i| std.mem.writeInt(u64, out[8 + i * 8 ..][0..8], w, .little);
    return out;
}

pub fn decodeValue(raw: []const u8) DecodeError!Bits {
    if (raw.len != VALUE_LEN or raw[0] != VERSION or !std.mem.allEqual(u8, raw[1..8], 0)) return error.Corrupt;
    var bits: Bits = undefined;
    for (&bits, 0..) |*w, i| w.* = std.mem.readInt(u64, raw[8 + i * 8 ..][0..8], .little);
    if (std.mem.allEqual(u64, &bits, 0)) return error.Corrupt;
    return bits;
}

pub const Range = struct { lo: [KEY_LEN]u8, hi: [KEY_LEN]u8 };

/// The inclusive range of one slot's records.
pub fn slotRange(slot: u16) Range {
    const top = std.math.maxInt(u64);
    return .{ .lo = encodeKey(.{ .slot = slot, .vol_tag = 0, .chunk = 0 }), .hi = encodeKey(.{ .slot = slot, .vol_tag = top, .chunk = top }) };
}

/// The inclusive range of every record.
pub fn allRange() Range {
    return .{ .lo = slotRange(0).lo, .hi = slotRange(std.math.maxInt(u16)).hi };
}

// ---------------------------------------------------------------------------
// The leases a ship speaks for.
// ---------------------------------------------------------------------------

/// One lease of a member: routing slots are set-wide, so the volume is the
/// slot's own.
pub const Lease = struct { slot: u16, g: u32 };

/// The word both ends compute over one member's leases, order-free.
pub fn digestOf(leases: []const Lease) u32 {
    var sum: u64 = 0;
    for (leases) |l| {
        const x: u64 = (@as(u64, l.slot) << @bitSizeOf(u32) | l.g) + 1;
        sum +%= std.hash.int(x);
    }
    return @truncate(sum ^ (sum >> @bitSizeOf(u32)));
}

// ---------------------------------------------------------------------------
// The holder's tokens.
// ---------------------------------------------------------------------------

const ChunkKey = struct { vol_tag: u64, chunk: u64 };
/// One slot's tokens in one chunk. `g` = the grant that took the slot; 0 =
/// staged ahead of the grant (no count, no consumer sees it).
const Row = struct { slot: u16, g: u32, bits: Bits };
const Chunk = std.ArrayList(Row);
const BlockKey = struct { vol_tag: u64, idx: u64 };

/// Ships expected late (`dropSlot`) at once: past it the oldest question is
/// answered as any untokened ship is.
const LATE_MAX: usize = 4096;

inline fn wordOf(idx: u64) usize {
    return @intCast((idx % CHUNK_BLOCKS) / WORD_BITS);
}

inline fn maskOf(idx: u64) u64 {
    return @as(u64, 1) << @intCast(idx % WORD_BITS);
}

pub const Tokens = struct {
    gpa: Allocator,
    lock: jc.SpinLock = .{},
    chunks: std.AutoHashMapUnmanaged(ChunkKey, Chunk) = .empty,
    /// Records whose RAM bits moved past tree 0's, owed a rewrite. Room is
    /// kept for every row there is: a consume never fails.
    dirty: std.AutoArrayHashMapUnmanaged(RecordKey, void) = .empty,
    rows: std.atomic.Value(usize) = .init(0),
    /// Blocks whose last reference left a slot that came back before its
    /// lessee's ship did: that ship finds no token and is no stranger.
    late: std.AutoHashMapUnmanaged(BlockKey, void) = .empty,

    pub fn init(gpa: Allocator) Tokens {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Tokens) void {
        var it = self.chunks.valueIterator();
        while (it.next()) |c| c.deinit(self.gpa);
        self.chunks.deinit(self.gpa);
        self.dirty.deinit(self.gpa);
        self.late.deinit(self.gpa);
    }

    /// Whether any row stands: the shipped-free path of a holder with no
    /// cross-slot block pays this load.
    pub fn any(self: *const Tokens) bool {
        return self.rows.load(.acquire) != 0;
    }

    fn rowOf(c: *Chunk, slot: u16) ?*Row {
        for (c.items) |*r| if (r.slot == slot) return r;
        return null;
    }

    fn rowAt(self: *Tokens, slot: u16, vol_tag: u64, idx: u64) ?*Row {
        const c = self.chunks.getPtr(.{ .vol_tag = vol_tag, .chunk = idx / CHUNK_BLOCKS }) orelse return null;
        return rowOf(c, slot);
    }

    fn put(self: *Tokens, slot: u16, g: u32, vol_tag: u64, idx: u64, owe_record: bool) Allocator.Error!bool {
        self.lock.lock();
        defer self.lock.unlock();
        const chunk = idx / CHUNK_BLOCKS;
        const gop = try self.chunks.getOrPut(self.gpa, .{ .vol_tag = vol_tag, .chunk = chunk });
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        const row = rowOf(gop.value_ptr, slot) orelse blk: {
            const n = self.rows.load(.monotonic);
            try self.dirty.ensureTotalCapacity(self.gpa, n + self.dirty.count() + 1);
            const r = try gop.value_ptr.addOne(self.gpa);
            r.* = .{ .slot = slot, .g = g, .bits = @splat(0) };
            self.rows.store(n + 1, .release);
            break :blk r;
        };
        if (row.bits[wordOf(idx)] & maskOf(idx) != 0) return false;
        row.bits[wordOf(idx)] |= maskOf(idx);
        stats.cross_slot_tokens.add(1);
        stats.cross_slot_tokens_taken.inc();
        if (owe_record) self.dirty.putAssumeCapacity(.{ .slot = slot, .vol_tag = vol_tag, .chunk = chunk }, {});
        return true;
    }

    /// Ahead of the grant of `slot`: the token recorded, seen by nobody
    /// until `activate`.
    pub fn stage(self: *Tokens, slot: u16, vol_tag: u64, idx: u64) Allocator.Error!void {
        _ = try self.put(slot, 0, vol_tag, idx, false);
    }

    /// The grant landed at `g`: the slot's staged tokens stand.
    pub fn activate(self: *Tokens, slot: u16, g: u32) void {
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.chunks.valueIterator();
        while (it.next()) |c| if (rowOf(c, slot)) |r| {
            r.g = g;
        };
    }

    /// A token taken for a slot already granted at `g` (its record owed
    /// when `owe_record`; false = tree 0 named it); false = it stood.
    pub fn take(self: *Tokens, slot: u16, g: u32, vol_tag: u64, idx: u64, owe_record: bool) Allocator.Error!bool {
        return self.put(slot, g, vol_tag, idx, owe_record);
    }

    /// The tokens standing on a block: that many of its RAM references are
    /// slot trees held elsewhere.
    pub fn count(self: *Tokens, vol_tag: u64, idx: u64) u32 {
        if (!self.any()) return 0;
        self.lock.lock();
        defer self.lock.unlock();
        const c = self.chunks.getPtr(.{ .vol_tag = vol_tag, .chunk = idx / CHUNK_BLOCKS }) orelse return 0;
        var n: u32 = 0;
        for (c.items) |r| n += @intFromBool(r.g != 0 and r.bits[wordOf(idx)] & maskOf(idx) != 0);
        return n;
    }

    pub fn has(self: *Tokens, slot: u16, vol_tag: u64, idx: u64) bool {
        self.lock.lock();
        defer self.lock.unlock();
        const r = self.rowAt(slot, vol_tag, idx) orelse return false;
        return r.bits[wordOf(idx)] & maskOf(idx) != 0;
    }

    /// The slot is back: its own records count from here on, so its token
    /// on the block goes (tree 0 untouched: read only for a slot leased
    /// elsewhere).
    pub fn give(self: *Tokens, slot: u16, vol_tag: u64, idx: u64) bool {
        if (!self.any()) return false;
        self.lock.lock();
        defer self.lock.unlock();
        const r = self.rowAt(slot, vol_tag, idx) orelse return false;
        if (r.bits[wordOf(idx)] & maskOf(idx) == 0) return false;
        r.bits[wordOf(idx)] &= ~maskOf(idx);
        stats.cross_slot_tokens.sub(1);
        stats.cross_slot_tokens_returned.inc();
        return true;
    }

    /// A member's trees hold no reference to the block any more: the tokens
    /// of the leases it spoke for go — a slot granted to it since (another
    /// `g`) keeps its own. Their records are owed a rewrite.
    pub fn consume(self: *Tokens, vol_tag: u64, idx: u64, leases: []const Lease) u32 {
        self.lock.lock();
        defer self.lock.unlock();
        const chunk = idx / CHUNK_BLOCKS;
        const c = self.chunks.getPtr(.{ .vol_tag = vol_tag, .chunk = chunk }) orelse return 0;
        var n: u32 = 0;
        for (c.items) |*r| {
            if (r.g == 0 or r.bits[wordOf(idx)] & maskOf(idx) == 0) continue;
            for (leases) |l| {
                if (l.slot != r.slot or l.g != r.g) continue;
                r.bits[wordOf(idx)] &= ~maskOf(idx);
                self.dirty.putAssumeCapacity(.{ .slot = r.slot, .vol_tag = vol_tag, .chunk = chunk }, {});
                n += 1;
                break;
            }
        }
        stats.cross_slot_tokens.sub(n);
        stats.cross_slot_tokens_consumed.add(n);
        return n;
    }

    /// The grant the tokens were staged for did not land.
    pub fn dropStaged(self: *Tokens, slot: u16) void {
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.chunks.valueIterator();
        while (it.next()) |c| for (c.items, 0..) |r, i| {
            if (r.slot != slot or r.g != 0) continue;
            for (r.bits) |w| stats.cross_slot_tokens.sub(@popCount(w));
            _ = c.swapRemove(i);
            _ = self.rows.fetchSub(1, .release);
            break;
        };
    }

    /// Every token of `slot` goes. `each` answers per block (a leaf: no
    /// lock under it) whether a ship of it is still to come.
    pub fn dropSlot(self: *Tokens, slot: u16, ctx: anytype, comptime each: fn (@TypeOf(ctx), vol_tag: u64, idx: u64) bool) void {
        if (!self.any()) return;
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.chunks.iterator();
        while (it.next()) |e| {
            const i = for (e.value_ptr.items, 0..) |r, i| {
                if (r.slot == slot) break i;
            } else continue;
            for (e.value_ptr.items[i].bits, 0..) |w0, wi| {
                var w = w0;
                while (w != 0) : (w &= w - 1) {
                    const idx = e.key_ptr.chunk * CHUNK_BLOCKS + wi * WORD_BITS + @ctz(w);
                    if (each(ctx, e.key_ptr.vol_tag, idx) and self.late.count() < LATE_MAX) self.late.put(self.gpa, .{ .vol_tag = e.key_ptr.vol_tag, .idx = idx }, {}) catch {};
                    stats.cross_slot_tokens.sub(1);
                }
            }
            _ = self.dirty.swapRemove(.{ .slot = slot, .vol_tag = e.key_ptr.vol_tag, .chunk = e.key_ptr.chunk });
            _ = e.value_ptr.swapRemove(i);
            _ = self.rows.fetchSub(1, .release);
        }
    }

    /// The ship `dropSlot` expected (once).
    pub fn takeLate(self: *Tokens, vol_tag: u64, idx: u64) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.late.remove(.{ .vol_tag = vol_tag, .idx = idx });
    }

    /// The slot's records as they must stand in tree 0.
    pub fn recordsOf(self: *Tokens, gpa: Allocator, slot: u16, out: *std.ArrayList(Record)) Allocator.Error!void {
        self.lock.lock();
        defer self.lock.unlock();
        var it = self.chunks.iterator();
        while (it.next()) |e| if (rowOf(e.value_ptr, slot)) |r| {
            if (std.mem.allEqual(u64, &r.bits, 0)) continue;
            try out.append(gpa, .{ .key = .{ .slot = slot, .vol_tag = e.key_ptr.vol_tag, .chunk = e.key_ptr.chunk }, .bits = r.bits });
        };
    }

    /// The bits of one record now; null = none stands (the record goes).
    pub fn bitsOf(self: *Tokens, k: RecordKey) ?Bits {
        self.lock.lock();
        defer self.lock.unlock();
        const c = self.chunks.getPtr(.{ .vol_tag = k.vol_tag, .chunk = k.chunk }) orelse return null;
        const r = rowOf(c, k.slot) orelse return null;
        return if (std.mem.allEqual(u64, &r.bits, 0)) null else r.bits;
    }

    pub fn owesAny(self: *Tokens) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.dirty.count() != 0;
    }

    /// The records owed a rewrite whose slot `homes` answers for (each
    /// volume writes its own slots'), `out.len` at most, in no order; they
    /// stay owed until `settle`.
    pub fn owedWhere(self: *Tokens, out: []RecordKey, ctx: anytype, comptime homes: fn (@TypeOf(ctx), slot: u16) bool) []RecordKey {
        self.lock.lock();
        defer self.lock.unlock();
        var n: usize = 0;
        for (self.dirty.keys()) |k| {
            if (n == out.len) break;
            if (!homes(ctx, k.slot)) continue;
            out[n] = k;
            n += 1;
        }
        return out[0..n];
    }

    /// A record is about to be rewritten from `bitsOf`: off the list first,
    /// so a consume racing the write owes it again. A write that fails puts
    /// it back.
    pub fn settle(self: *Tokens, k: RecordKey) void {
        self.lock.lock();
        defer self.lock.unlock();
        _ = self.dirty.swapRemove(k);
    }

    pub fn owe(self: *Tokens, k: RecordKey) void {
        self.lock.lock();
        defer self.lock.unlock();
        // A row gone since owes nothing: no room was kept for it.
        const c = self.chunks.getPtr(.{ .vol_tag = k.vol_tag, .chunk = k.chunk }) orelse return;
        if (rowOf(c, k.slot) == null) return;
        self.dirty.putAssumeCapacity(k, {});
    }
};

// ---------------------------------------------------------------------------
// The slot plane's seam.
// ---------------------------------------------------------------------------

/// What a slot's custody move owes the block counts (`data/plane.zig`
/// answers it). Every call but `released` is the manager's.
pub const Custody = struct {
    ctx: *anyopaque,
    tokens: *Tokens,
    /// Before the grant of `slot` to another process, its tree still here:
    /// a token staged for every block another reference shares.
    stage: *const fn (ctx: *anyopaque, slot: u16) error{ OutOfMemory, Io }!void,
    /// The grant landed at `g`, the tree not yet forgotten: the slot's
    /// references leave the counts, its tokens stand for them.
    granted: *const fn (ctx: *anyopaque, slot: u16, g: u32) void,
    /// The slot's tree is here again and nobody commits into it yet: its
    /// references count, its tokens go.
    arrived: *const fn (ctx: *anyopaque, slot: u16) void,
    /// A member's release landed, the tree not yet forgotten: the slot's
    /// references leave this mount's counts.
    released: *const fn (ctx: *anyopaque, slot: u16) void,
};

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the cross-slot record: the key orders by slot then block, the codec is total and canonical" {
    const k: RecordKey = .{ .slot = 24, .vol_tag = 0xAB, .chunk = 7 };
    const raw = encodeKey(k);
    try testing.expectEqual(k, try decodeKey(&raw));
    try testing.expectError(error.Corrupt, decodeKey(raw[0..18]));
    const r = slotRange(24);
    try testing.expect(std.mem.order(u8, &r.lo, &raw) == .lt and std.mem.order(u8, &raw, &r.hi) == .lt);
    try testing.expect(std.mem.order(u8, &r.hi, &slotRange(25).lo) == .lt);
    var bits: Bits = @splat(0);
    bits[3] = 1 << 9;
    var v = encodeValue(&bits);
    try testing.expectEqual(bits, try decodeValue(&v));
    v[4] = 1;
    try testing.expectError(error.Corrupt, decodeValue(&v));
    try testing.expectError(error.Corrupt, decodeValue(&encodeValue(&@as(Bits, @splat(0)))));
}

test "tokens: one per (slot, block); a member's free takes the tokens of the leases it spoke for alone and owes their records; staged ones are nobody's; a return drops the rest and expects their ship once" {
    var t = Tokens.init(testing.allocator);
    defer t.deinit();
    try testing.expect(!t.any());
    try testing.expect(try t.take(3, 1, 1, 1000, false));
    try testing.expect(!try t.take(3, 1, 1, 1000, false));
    try testing.expect(try t.take(4, 7, 1, 1000, false));
    try testing.expect(try t.take(3, 1, 1, 5000, false));
    try testing.expectEqual(@as(u32, 2), t.count(1, 1000));
    try testing.expectEqual(@as(u32, 0), t.count(2, 1000));
    // Staged: neither counted nor consumed until its grant stands.
    try t.stage(5, 1, 1000);
    try testing.expectEqual(@as(u32, 2), t.count(1, 1000));
    try testing.expectEqual(@as(u32, 0), t.consume(1, 1000, &.{.{ .slot = 5, .g = 0 }}));
    t.activate(5, 2);
    try testing.expectEqual(@as(u32, 3), t.count(1, 1000));
    // Another generation of the slot is a grant the sender did not know.
    try testing.expectEqual(@as(u32, 0), t.consume(1, 1000, &.{.{ .slot = 4, .g = 6 }}));
    try testing.expectEqual(@as(u32, 0), t.consume(1, 5000, &.{.{ .slot = 4, .g = 7 }}));
    var buf: [4]RecordKey = undefined;
    const Homes = struct {
        fn all(_: void, _: u16) bool {
            return true;
        }
        fn four(_: void, slot: u16) bool {
            return slot == 4;
        }
    };
    try testing.expectEqual(@as(usize, 0), t.owedWhere(&buf, {}, Homes.all).len);
    try testing.expectEqual(@as(u32, 2), t.consume(1, 1000, &.{ .{ .slot = 4, .g = 7 }, .{ .slot = 5, .g = 2 } }));
    try testing.expectEqual(@as(u32, 0), t.consume(1, 1000, &.{.{ .slot = 4, .g = 7 }}));
    try testing.expectEqual(@as(usize, 2), t.owedWhere(&buf, {}, Homes.all).len);
    const k: RecordKey = .{ .slot = 4, .vol_tag = 1, .chunk = 0 };
    t.settle(k);
    try testing.expect(t.bitsOf(k) == null);
    try testing.expectEqual(@as(usize, 1), t.owedWhere(&buf, {}, Homes.all).len);
    t.owe(k);
    try testing.expectEqual(@as(usize, 2), t.owedWhere(&buf, {}, Homes.all).len);
    try testing.expectEqual(@as(usize, 1), t.owedWhere(&buf, {}, Homes.four).len);
    // A grant that did not land takes its staged tokens along, no other's.
    try t.stage(6, 1, 1000);
    t.dropStaged(6);
    t.dropStaged(3);
    try testing.expect(!t.has(6, 1, 1000) and t.has(3, 1, 1000));
    // The return.
    try testing.expect(t.give(3, 1, 1000));
    try testing.expect(!t.give(3, 1, 1000));
    var left: std.ArrayList(u64) = .empty;
    defer left.deinit(testing.allocator);
    const Each = struct {
        fn f(out: *std.ArrayList(u64), _: u64, idx: u64) bool {
            out.append(testing.allocator, idx) catch unreachable;
            return true;
        }
    };
    t.dropSlot(3, &left, Each.f);
    try testing.expectEqualSlices(u64, &.{5000}, left.items);
    try testing.expectEqual(@as(u32, 0), t.count(1, 5000));
    try testing.expect(t.takeLate(1, 5000));
    try testing.expect(!t.takeLate(1, 5000));
}

test "the lease digest is order-free and moves with every grant, release and generation" {
    const a = [_]Lease{ .{ .slot = 3, .g = 1 }, .{ .slot = 9, .g = 4 } };
    const b = [_]Lease{ .{ .slot = 9, .g = 4 }, .{ .slot = 3, .g = 1 } };
    try testing.expectEqual(digestOf(&a), digestOf(&b));
    try testing.expect(digestOf(&a) != digestOf(a[0..1]));
    try testing.expect(digestOf(&a) != digestOf(&.{ .{ .slot = 3, .g = 2 }, .{ .slot = 9, .g = 4 } }));
    try testing.expect(digestOf(&.{}) != digestOf(a[0..1]));
}

fn recordFuzz(_: void, smith: *std.testing.Smith) !void {
    var buf: [2 * VALUE_LEN]u8 = undefined;
    const raw = buf[0..smith.slice(&buf)];
    if (decodeKey(raw)) |k| try testing.expectEqualSlices(u8, raw, &encodeKey(k)) else |_| {}
    if (decodeValue(raw)) |bits| try testing.expectEqualSlices(u8, raw, &encodeValue(&bits)) else |_| {}
}

test "fuzz: the token record's decoders are total and encode∘decode is the identity" {
    try fuzzkit.fuzz({}, recordFuzz, .{});
}
