//! Kind-10 (`TREE_QUOTA_DELTA`) journal delta codec and exact-once replay fold.
//!
//! Every quota-affecting `KvTx` stages ONE journal-only kind-10 record
//! carrying the net `(QuotaType, id, dbytes, dinodes)` deltas of that
//! transaction (1..=6 items). It lands in the exact same journal entry, CRC,
//! and barrier as the inode/layout mutations, and NEVER touches a B-tree leaf.
//!
//! Crash recovery & dead-appender replay scan kind-10 frames with
//! `entry_seq > quota_ckpt[appender_id, vol_idx].last_seq` and fold them into
//! QMT `quota_usage` — mathematically exact-once across crashes and retries.

const std = @import("std");
const key = @import("../key.zig");
const fuzzkit = @import("../../core/fuzzkit.zig");
const types = @import("types.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const DecodeError = error{Corrupt};

/// Journal-only kind-10 key: `kind(10) u8 ‖ appender_id u32 BE ‖ op_seq u64 BE`.
pub const QUOTA_DELTA_KEY_LEN: usize = 1 + 4 + 8;

/// Wire version of `QuotaDeltaRecordWire`.
pub const WIRE_VERSION: u8 = 1;
/// Header bytes: `version u8 ‖ count u8 ‖ flags u16 LE`.
pub const WIRE_HEAD_LEN: usize = 4;
/// Per-item bytes: `qtype u8 ‖ reserved[3] ‖ id u32 LE ‖ dbytes i64 LE ‖ dinodes i64 LE`.
pub const WIRE_ITEM_LEN: usize = 24;
/// Maximum encoded record length (`4 + 6 * 24 = 148 B`).
pub const WIRE_MAX_LEN: usize = WIRE_HEAD_LEN + types.MAX_DELTA_ITEMS * WIRE_ITEM_LEN;

pub const QuotaDeltaHeadWire = extern struct {
    version: u8,
    count: u8,
    flags_le: [2]u8,
};

pub const QuotaDeltaItemWire = extern struct {
    qtype: u8,
    reserved: [3]u8,
    id_le: [4]u8,
    dbytes_le: [8]u8,
    dinodes_le: [8]u8,
};

comptime {
    assert(QUOTA_DELTA_KEY_LEN == 13);
    assert(@sizeOf(QuotaDeltaHeadWire) == WIRE_HEAD_LEN);
    assert(@sizeOf(QuotaDeltaItemWire) == WIRE_ITEM_LEN);
    assert(WIRE_MAX_LEN == 148);
}

pub const DecodedKey = struct {
    appender_id: u32,
    op_seq: u64,
};

pub fn encodeKey(appender_id: u32, op_seq: u64) [QUOTA_DELTA_KEY_LEN]u8 {
    var buf: [QUOTA_DELTA_KEY_LEN]u8 = undefined;
    buf[0] = key.TREE_QUOTA_DELTA;
    std.mem.writeInt(u32, buf[1..5], appender_id, .big);
    std.mem.writeInt(u64, buf[5..13], op_seq, .big);
    return buf;
}

pub fn decodeKey(bytes: []const u8) DecodeError!DecodedKey {
    if (bytes.len != QUOTA_DELTA_KEY_LEN or bytes[0] != key.TREE_QUOTA_DELTA) return error.Corrupt;
    return .{
        .appender_id = std.mem.readInt(u32, bytes[1..5], .big),
        .op_seq = std.mem.readInt(u64, bytes[5..13], .big),
    };
}

pub const EncodedRecord = struct {
    buf: [WIRE_MAX_LEN]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const EncodedRecord) []const u8 {
        return self.buf[0..self.len];
    }
};

/// Encode a non-empty `QuotaDeltaBatch` into a stack buffer (zero allocation).
pub fn encodeBatch(batch: *const types.QuotaDeltaBatch) EncodedRecord {
    const items = batch.slice();
    assert(items.len >= 1 and items.len <= types.MAX_DELTA_ITEMS);
    var out: EncodedRecord = .{};
    const head: QuotaDeltaHeadWire = .{
        .version = WIRE_VERSION,
        .count = @intCast(items.len),
        .flags_le = .{ 0, 0 },
    };
    @memcpy(out.buf[0..WIRE_HEAD_LEN], std.mem.asBytes(&head));
    var pos: usize = WIRE_HEAD_LEN;
    for (items) |it| {
        assert(!it.isZero());
        var w: QuotaDeltaItemWire = .{
            .qtype = @backingInt(it.key.qtype),
            .reserved = .{ 0, 0, 0 },
            .id_le = undefined,
            .dbytes_le = undefined,
            .dinodes_le = undefined,
        };
        std.mem.writeInt(u32, &w.id_le, it.key.id, .little);
        std.mem.writeInt(i64, &w.dbytes_le, it.dbytes, .little);
        std.mem.writeInt(i64, &w.dinodes_le, it.dinodes, .little);
        @memcpy(out.buf[pos .. pos + WIRE_ITEM_LEN], std.mem.asBytes(&w));
        pos += WIRE_ITEM_LEN;
    }
    out.len = pos;
    return out;
}

/// Canonical total decoder for `QuotaDeltaRecordWire`: refuses unknown
/// version, non-zero flags/reserved bytes, count 0 or > `MAX_DELTA_ITEMS`,
/// wrong byte length, unknown `qtype`, zero items, and duplicate keys.
pub fn decodeBatch(bytes: []const u8) DecodeError!types.QuotaDeltaBatch {
    if (bytes.len < WIRE_HEAD_LEN) return error.Corrupt;
    const head = std.mem.bytesToValue(QuotaDeltaHeadWire, bytes[0..WIRE_HEAD_LEN]);
    if (head.version != WIRE_VERSION) return error.Corrupt;
    if (std.mem.readInt(u16, &head.flags_le, .little) != 0) return error.Corrupt;
    if (head.count == 0 or head.count > types.MAX_DELTA_ITEMS) return error.Corrupt;
    const want_len = WIRE_HEAD_LEN + @as(usize, head.count) * WIRE_ITEM_LEN;
    if (bytes.len != want_len) return error.Corrupt;

    var out: types.QuotaDeltaBatch = .{};
    var pos: usize = WIRE_HEAD_LEN;
    for (0..head.count) |_| {
        const w = std.mem.bytesToValue(QuotaDeltaItemWire, bytes[pos .. pos + WIRE_ITEM_LEN]);
        pos += WIRE_ITEM_LEN;
        if (w.reserved[0] != 0 or w.reserved[1] != 0 or w.reserved[2] != 0) return error.Corrupt;
        const qt = types.QuotaType.fromU8(w.qtype) orelse return error.Corrupt;
        const id = std.mem.readInt(u32, &w.id_le, .little);
        const dbytes = std.mem.readInt(i64, &w.dbytes_le, .little);
        const dinodes = std.mem.readInt(i64, &w.dinodes_le, .little);
        if (dbytes == 0 and dinodes == 0) return error.Corrupt;
        for (out.slice()) |prev| {
            if (prev.key.qtype == qt and prev.key.id == id) return error.Corrupt;
        }
        out.items[out.len] = .{ .key = .{ .qtype = qt, .id = id }, .dbytes = dbytes, .dinodes = dinodes };
        out.len += 1;
    }
    return out;
}

/// Signed accumulator used during crash replay and dead-appender recovery to
/// fold kind-10 frames strictly above `ckpt_seq` per `(appender_id, vol_idx)`.
pub const DeltaFold = struct {
    pub const NetDelta = struct {
        dbytes: i64 = 0,
        dinodes: i64 = 0,
    };

    map: std.AutoHashMapUnmanaged(types.QuotaKey, NetDelta) = .empty,
    frames_applied: u64 = 0,
    frames_skipped_ckpt: u64 = 0,
    highest_seq: u64 = 0,

    pub fn deinit(self: *DeltaFold, gpa: Allocator) void {
        self.map.deinit(gpa);
        self.* = undefined;
    }

    /// Fold one replayed kind-10 journal frame if `entry_seq > ckpt_seq`.
    pub fn applyFrame(
        self: *DeltaFold,
        gpa: Allocator,
        entry_seq: u64,
        ckpt_seq: u64,
        key_bytes: []const u8,
        val_bytes: []const u8,
    ) (DecodeError || Allocator.Error)!void {
        _ = try decodeKey(key_bytes);
        if (entry_seq <= ckpt_seq) {
            self.frames_skipped_ckpt += 1;
            return;
        }
        const batch = try decodeBatch(val_bytes);
        for (batch.slice()) |it| {
            const gop = try self.map.getOrPut(gpa, it.key);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            gop.value_ptr.dbytes += it.dbytes;
            gop.value_ptr.dinodes += it.dinodes;
        }
        self.frames_applied += 1;
        if (entry_seq > self.highest_seq) self.highest_seq = entry_seq;
    }

    pub fn get(self: *const DeltaFold, k: types.QuotaKey) NetDelta {
        return self.map.get(k) orelse .{};
    }
};

// ---------------------------------------------------------------------------
// Tests & Fuzzers.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "kind-10 key and batch round-trip across 1..=6 items; malformed shapes refuse Corrupt" {
    const k = encodeKey(42, 0x0102_0304_0506_0708);
    const dk = try decodeKey(&k);
    try testing.expectEqual(@as(u32, 42), dk.appender_id);
    try testing.expectEqual(@as(u64, 0x0102_0304_0506_0708), dk.op_seq);
    try testing.expectError(error.Corrupt, decodeKey(k[0..12]));
    var bad_k = k;
    bad_k[0] = key.TREE_INODES;
    try testing.expectError(error.Corrupt, decodeKey(&bad_k));

    // Full 6-item transfer (all 3 axes changed).
    const b = types.QuotaDeltaBatch.forTransfer(
        .{ .uid = 1000, .gid = 100, .projid = 10 },
        .{ .uid = 2000, .gid = 200, .projid = 20 },
        4 * 1024 * 1024,
    );
    try testing.expectEqual(@as(usize, 6), b.slice().len);
    const enc = encodeBatch(&b);
    try testing.expectEqual(@as(usize, WIRE_MAX_LEN), enc.len);
    const dec = try decodeBatch(enc.slice());
    try testing.expectEqualSlices(types.QuotaDeltaItem, b.slice(), dec.slice());

    // Duplicate key refused.
    var dup = enc;
    @memcpy(dup.buf[WIRE_HEAD_LEN + WIRE_ITEM_LEN .. WIRE_HEAD_LEN + 2 * WIRE_ITEM_LEN], dup.buf[WIRE_HEAD_LEN .. WIRE_HEAD_LEN + WIRE_ITEM_LEN]);
    try testing.expectError(error.Corrupt, decodeBatch(dup.slice()));

    // Non-zero reserved byte refused.
    var bad_res = enc;
    bad_res.buf[WIRE_HEAD_LEN + 1] = 1;
    try testing.expectError(error.Corrupt, decodeBatch(bad_res.slice()));
}

test "DeltaFold replays strictly above ckpt_seq and sums net bytes/inodes accurately" {
    const gpa = testing.allocator;
    var fold: DeltaFold = .{};
    defer fold.deinit(gpa);

    const k1 = encodeKey(1, 1);
    const b1 = types.QuotaDeltaBatch.forTriplet(.{ .uid = 1000, .gid = 100, .projid = 7 }, 8192, 1);
    const e1 = encodeBatch(&b1);

    const k2 = encodeKey(1, 2);
    const b2 = types.QuotaDeltaBatch.forTriplet(.{ .uid = 1000, .gid = 100, .projid = 7 }, -4096, 0);
    const e2 = encodeBatch(&b2);

    // seq 10 <= ckpt 10 -> skipped; seq 11 > ckpt 10 -> applied.
    try fold.applyFrame(gpa, 10, 10, &k1, e1.slice());
    try fold.applyFrame(gpa, 11, 10, &k2, e2.slice());
    try testing.expectEqual(@as(u64, 1), fold.frames_skipped_ckpt);
    try testing.expectEqual(@as(u64, 1), fold.frames_applied);
    try testing.expectEqual(@as(u64, 11), fold.highest_seq);
    try testing.expectEqual(DeltaFold.NetDelta{ .dbytes = -4096, .dinodes = 0 }, fold.get(types.QuotaKey.user(1000)));
    try testing.expectEqual(DeltaFold.NetDelta{ .dbytes = -4096, .dinodes = 0 }, fold.get(types.QuotaKey.project(7)));
}

fn fuzzDeltaDecoders(_: void, smith: *std.testing.Smith) !void {
    var buf: [WIRE_MAX_LEN + 16]u8 = undefined;
    const len = smith.slice(&buf);
    const s = buf[0..len];
    if (decodeKey(s)) |dk| {
        const re = encodeKey(dk.appender_id, dk.op_seq);
        assert(std.mem.eql(u8, &re, s));
    } else |_| {}
    if (decodeBatch(s)) |b| {
        const re = encodeBatch(&b);
        assert(std.mem.eql(u8, re.slice(), s));
    } else |_| {}
}

test "fuzz: decodeKey and decodeBatch are total and canonical (decode ∘ encode = id)" {
    try fuzzkit.fuzz({}, fuzzDeltaDecoders, .{
        .corpus = &.{
            &[_]u8{ key.TREE_QUOTA_DELTA, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 9 },
            &[_]u8{ WIRE_VERSION, 1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 16, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0 },
        },
    });
}
