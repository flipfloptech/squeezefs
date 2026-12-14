//! Wire payloads for `Block.quota` (`0x08xx`) and `admin_quota` (`0x0708`).
//!
//! Canonical padding-free `extern struct` heads + counted tails under
//! `wire/codec.zig`'s ONE law. Every decoder is total and fuzzed. Portable.

const std = @import("std");
const fuzzkit = @import("../../core/fuzzkit.zig");
const codec = @import("../../wire/codec.zig");
const types = @import("types.zig");

const Builder = codec.Builder;
const Cursor = codec.Cursor;
const Error = codec.Error;

/// Quota wire block schema version (`0x08xx`).
pub const QUOTA_SCHEMA: u32 = 1;

/// Max items per `QuotaReturn`, `QuotaSync`, or `QuotaConfig` adopt frame
/// (`4096 * 56 B = 229,376 B < CONTROL_CAP = 1 MiB`).
pub const QUOTA_BATCH_MAX: usize = 4096;

/// Max rows per `AdminQuotaReply` page (`1024 * 56 B = 57,344 B`, fits inside
/// `admin_lane.REPLY_BUF_LEN` = 128 KiB and `CONTROL_CAP` = 1 MiB).
pub const ADMIN_QUOTA_PAGE_MAX: usize = 1024;

// ---- Bitflags ----

pub const ACQUIRE_FLAG_OVER_HARD: u8 = 1 << 0;
pub const ACQUIRE_FLAG_OVER_SOFT: u8 = 1 << 1;
pub const ACQUIRE_FLAG_EXHAUSTED: u8 = 1 << 2;
pub const ACQUIRE_FLAG_HAS_LIMIT: u8 = 1 << 3; // wire bit 3: explicit limit present on QMT
pub const ACQUIRE_FLAGS_KNOWN: u8 = ACQUIRE_FLAG_OVER_HARD | ACQUIRE_FLAG_OVER_SOFT | ACQUIRE_FLAG_EXHAUSTED | ACQUIRE_FLAG_HAS_LIMIT;

pub const RECALL_FLAG_DELETE_RULE: u8 = 1 << 0;
pub const RECALL_FLAG_CONFIG_ONLY: u8 = 1 << 1;
pub const RECALL_FLAGS_KNOWN: u8 = RECALL_FLAG_DELETE_RULE | RECALL_FLAG_CONFIG_ONLY;

pub const SYNC_VERDICT_APPLIED: u8 = 0;
pub const SYNC_VERDICT_ALREADY_APPLIED: u8 = 1;

pub const ROW_FLAG_OVER_SOFT_BYTES: u8 = 1 << 0;
pub const ROW_FLAG_OVER_HARD_BYTES: u8 = 1 << 1;
pub const ROW_FLAG_OVER_SOFT_INODES: u8 = 1 << 2;
pub const ROW_FLAG_OVER_HARD_INODES: u8 = 1 << 3; // wire bit 3: inode usage >= hard limit
pub const ROW_FLAGS_KNOWN: u8 = ROW_FLAG_OVER_SOFT_BYTES | ROW_FLAG_OVER_HARD_BYTES | ROW_FLAG_OVER_SOFT_INODES | ROW_FLAG_OVER_HARD_INODES;

/// Sentinel for `qtype` in `AdminQuotaReq` meaning "all quota types".
pub const QTYPE_ALL: u8 = 0xFF;
/// Sentinel for `statfs_project` in `AdminQuotaReq` meaning "leave unchanged".
pub const STATFS_UNCHANGED: u8 = 0xFF;
/// Sentinel for `enforced_mask` in `AdminQuotaReq` meaning "leave unchanged".
pub const MASK_UNCHANGED: u8 = 0xFF;

// ---- 0x0800: quota_acquire ----

pub const QuotaAcquireReq = extern struct {
    appender_id: u32,
    qtype: u8,
    reserved: [3]u8,
    id: u32,
    reserved2: u32,
    want_bytes: u64,
    want_inodes: u64,
    grant_dbytes: i64 = 0,
    grant_dinodes: i64 = 0,
    bypass_dbytes: i64 = 0,
    bypass_dinodes: i64 = 0,

    pub fn check(self: QuotaAcquireReq) bool {
        return types.QuotaType.fromU8(self.qtype) != null and
            std.mem.allEqual(u8, &self.reserved, 0) and
            self.reserved2 == 0;
    }
};

pub const QuotaAcquireReply = extern struct {
    granted_bytes: u64,
    granted_inodes: u64,
    bytes_soft: u64,
    bytes_hard: u64,
    inodes_soft: u64,
    inodes_hard: u64,
    used_bytes: u64,
    used_inodes: u64,
    config_gen: u64,
    flags: u8,
    enforced_mask: u8,
    statfs_project: u8,
    reserved: [5]u8,

    pub fn check(self: QuotaAcquireReply) bool {
        if (self.flags & ~ACQUIRE_FLAGS_KNOWN != 0) return false;
        if (self.enforced_mask & ~types.ENFORCE_ALL != 0) return false;
        if (self.statfs_project > 1) return false;
        if (!std.mem.allEqual(u8, &self.reserved, 0)) return false;
        const lim: types.QuotaLimits = .{
            .bytes_soft = self.bytes_soft,
            .bytes_hard = self.bytes_hard,
            .inodes_soft = self.inodes_soft,
            .inodes_hard = self.inodes_hard,
        };
        return lim.valid();
    }
};

// ---- 0x0801: quota_return ----

pub const QuotaReturnHead = extern struct {
    appender_id: u32,
    count: u32,

    pub fn check(self: QuotaReturnHead) bool {
        return self.count <= QUOTA_BATCH_MAX;
    }
};

pub const QuotaReturnItemWire = extern struct {
    qtype: u8,
    reserved: [3]u8,
    id: u32,
    returned_bytes: u64,
    returned_inodes: u64,
    grant_dbytes: i64,
    grant_dinodes: i64,
    bypass_dbytes: i64,
    bypass_dinodes: i64,

    pub fn check(self: QuotaReturnItemWire) bool {
        return types.QuotaType.fromU8(self.qtype) != null and
            std.mem.allEqual(u8, &self.reserved, 0);
    }
};

pub const QuotaReturnReq = struct {
    head: QuotaReturnHead,
    items: []align(1) const QuotaReturnItemWire,

    pub fn encode(self: QuotaReturnReq, b: *Builder) codec.BuildError!void {
        std.debug.assert(self.head.count == self.items.len);
        try b.put(QuotaReturnHead, self.head);
        try b.putView(QuotaReturnItemWire, self.items);
    }

    pub fn decode(c: *Cursor) Error!QuotaReturnReq {
        const head = try c.take(QuotaReturnHead);
        const n = try codec.countAtMost(head.count, QUOTA_BATCH_MAX);
        const items = try c.takeArray(QuotaReturnItemWire, n);
        for (items) |it| if (!it.check()) return error.Malformed;
        return .{ .head = head, .items = items };
    }
};

// ---- 0x0802: quota_sync ----

pub const QuotaSyncHead = extern struct {
    appender_id: u32,
    vol_idx: u16,
    reserved: u16,
    safe_seq: u64,
    count: u32,
    reserved2: u32,

    pub fn check(self: QuotaSyncHead) bool {
        return self.reserved == 0 and self.reserved2 == 0 and self.count <= QUOTA_BATCH_MAX;
    }
};

pub const QuotaSyncItemWire = extern struct {
    qtype: u8,
    reserved: [3]u8,
    id: u32,
    journal_dbytes: i64,
    journal_dinodes: i64,
    grant_dbytes: i64,
    grant_dinodes: i64,
    bypass_dbytes: i64,
    bypass_dinodes: i64,

    pub fn check(self: QuotaSyncItemWire) bool {
        return types.QuotaType.fromU8(self.qtype) != null and
            std.mem.allEqual(u8, &self.reserved, 0);
    }
};

pub const QuotaSyncReq = struct {
    head: QuotaSyncHead,
    items: []align(1) const QuotaSyncItemWire,

    pub fn encode(self: QuotaSyncReq, b: *Builder) codec.BuildError!void {
        std.debug.assert(self.head.count == self.items.len);
        try b.put(QuotaSyncHead, self.head);
        try b.putView(QuotaSyncItemWire, self.items);
    }

    pub fn decode(c: *Cursor) Error!QuotaSyncReq {
        const head = try c.take(QuotaSyncHead);
        const n = try codec.countAtMost(head.count, QUOTA_BATCH_MAX);
        const items = try c.takeArray(QuotaSyncItemWire, n);
        for (items) |it| if (!it.check()) return error.Malformed;
        return .{ .head = head, .items = items };
    }
};

pub const QuotaSyncReply = extern struct {
    verdict: u8,
    enforced_mask: u8,
    statfs_project: u8,
    reserved: [5]u8,
    config_gen: u64,

    pub fn check(self: QuotaSyncReply) bool {
        return self.verdict <= SYNC_VERDICT_ALREADY_APPLIED and
            (self.enforced_mask & ~types.ENFORCE_ALL == 0) and
            self.statfs_project <= 1 and
            std.mem.allEqual(u8, &self.reserved, 0);
    }
};

// ---- 0x0803: quota_recall ----

pub const QuotaRecallReq = extern struct {
    qtype: u8,
    flags: u8,
    enforced_mask: u8,
    statfs_project: u8,
    id: u32,
    recall_epoch: u64,
    config_gen: u64,

    pub fn check(self: QuotaRecallReq) bool {
        const is_config_only = (self.flags & RECALL_FLAG_CONFIG_ONLY) != 0;
        const qt_ok = is_config_only or types.QuotaType.fromU8(self.qtype) != null;
        return qt_ok and
            (self.flags & ~RECALL_FLAGS_KNOWN == 0) and
            (self.enforced_mask & ~types.ENFORCE_ALL == 0) and
            self.statfs_project <= 1;
    }
};

pub const QuotaRecallReply = extern struct {
    returned_bytes: u64,
    returned_inodes: u64,
    grant_dbytes: i64,
    grant_dinodes: i64,
    bypass_dbytes: i64,
    bypass_dinodes: i64,
    recall_epoch: u64,
};

// ---- 0x0804: quota_config_get (bring-up & failover grant adoption) ----

pub const QuotaConfigHead = extern struct {
    appender_id: u32,
    adopt_count: u32,

    pub fn check(self: QuotaConfigHead) bool {
        return self.adopt_count <= QUOTA_BATCH_MAX;
    }
};

pub const QuotaAdoptItemWire = extern struct {
    qtype: u8,
    reserved: [3]u8,
    id: u32,
    bytes_avail: u64,
    inodes_avail: u64,

    pub fn check(self: QuotaAdoptItemWire) bool {
        return types.QuotaType.fromU8(self.qtype) != null and
            std.mem.allEqual(u8, &self.reserved, 0);
    }
};

pub const QuotaConfigReq = struct {
    head: QuotaConfigHead,
    adopt: []align(1) const QuotaAdoptItemWire,

    pub fn encode(self: QuotaConfigReq, b: *Builder) codec.BuildError!void {
        std.debug.assert(self.head.adopt_count == self.adopt.len);
        try b.put(QuotaConfigHead, self.head);
        try b.putView(QuotaAdoptItemWire, self.adopt);
    }

    pub fn decode(c: *Cursor) Error!QuotaConfigReq {
        const head = try c.take(QuotaConfigHead);
        const n = try codec.countAtMost(head.adopt_count, QUOTA_BATCH_MAX);
        const adopt = try c.takeArray(QuotaAdoptItemWire, n);
        for (adopt) |it| if (!it.check()) return error.Malformed;
        return .{ .head = head, .adopt = adopt };
    }
};

pub const QuotaConfigReply = extern struct {
    enforced_mask: u8,
    statfs_project: u8,
    reserved: [6]u8,
    config_gen: u64,
    grant_unit_bytes: u64,
    grant_unit_inodes: u64,
    sync_interval_ms: u32,
    reserved2: u32,

    pub fn check(self: QuotaConfigReply) bool {
        return (self.enforced_mask & ~types.ENFORCE_ALL == 0) and
            self.statfs_project <= 1 and
            std.mem.allEqual(u8, &self.reserved, 0) and
            self.reserved2 == 0;
    }
};

// ---- 0x0805: quota_usage_get (project-scoped statfs & single-key query) ----

pub const QuotaUsageGetReq = extern struct {
    qtype: u8,
    reserved: [3]u8,
    id: u32,

    pub fn check(self: QuotaUsageGetReq) bool {
        return types.QuotaType.fromU8(self.qtype) != null and
            std.mem.allEqual(u8, &self.reserved, 0);
    }
};

pub const QuotaUsageGetReply = extern struct {
    bytes_used: u64,
    inodes_used: u64,
    bytes_soft: u64,
    bytes_hard: u64,
    inodes_soft: u64,
    inodes_hard: u64,
    config_gen: u64,
    has_limit: u8,
    enforced_mask: u8,
    statfs_project: u8,
    reserved: [5]u8,

    pub fn check(self: QuotaUsageGetReply) bool {
        return self.has_limit <= 1 and
            (self.enforced_mask & ~types.ENFORCE_ALL == 0) and
            self.statfs_project <= 1 and
            std.mem.allEqual(u8, &self.reserved, 0);
    }
};

// ---- 0x0708: admin_quota (online CLI management on admin lane) ----

pub const AdminQuotaOp = enum(u8) {
    status = 0,
    set_config = 1,
    set_limit = 2,
    delete_limit = 3,
    get = 4,
    report = 5,
    recount = 6,
    recount_status = 7,
};

pub const AdminQuotaVerdict = enum(u8) {
    ok = 0,
    not_coordinator = 1,
    soft_exceeds_hard = 2,
    not_found = 3,
    invalid_arg = 4,
    io = 5,
    table_full = 6,
};

pub const AdminQuotaReq = extern struct {
    op: u8,
    qtype: u8,
    enforced_mask: u8,
    statfs_project: u8,
    id: u32,
    bytes_soft: u64,
    bytes_hard: u64,
    inodes_soft: u64,
    inodes_hard: u64,
    grant_unit_bytes: u64,
    grant_unit_inodes: u64,
    sync_interval_ms: u32,
    cursor: u32,

    pub fn check(self: AdminQuotaReq) bool {
        const op = std.enums.fromInt(AdminQuotaOp, self.op) orelse return false;
        if (self.enforced_mask != MASK_UNCHANGED and (self.enforced_mask & ~types.ENFORCE_ALL != 0)) return false;
        if (self.statfs_project != STATFS_UNCHANGED and self.statfs_project > 1) return false;
        return switch (op) {
            .status, .set_config, .recount, .recount_status => true,
            .set_limit, .delete_limit, .get => types.QuotaType.fromU8(self.qtype) != null,
            .report => self.qtype == QTYPE_ALL or types.QuotaType.fromU8(self.qtype) != null,
        };
    }

    pub fn operation(self: AdminQuotaReq) AdminQuotaOp {
        return @fromBackingInt(@intCast(self.op));
    }
};

pub const AdminQuotaHead = extern struct {
    verdict: u8,
    enforced_mask: u8,
    statfs_project: u8,
    more: u8,
    row_count: u32,
    config_gen: u64,
    grant_unit_bytes: u64,
    grant_unit_inodes: u64,
    sync_interval_ms: u32,
    next_cursor: u32,
    job_id: u64,

    pub fn check(self: AdminQuotaHead) bool {
        return std.enums.fromInt(AdminQuotaVerdict, self.verdict) != null and
            (self.enforced_mask & ~types.ENFORCE_ALL == 0) and
            self.statfs_project <= 1 and
            self.more <= 1 and
            self.row_count <= ADMIN_QUOTA_PAGE_MAX;
    }

    pub fn getVerdict(self: AdminQuotaHead) AdminQuotaVerdict {
        return @fromBackingInt(@intCast(self.verdict));
    }
};

pub const AdminQuotaRowWire = extern struct {
    qtype: u8,
    has_limit: u8,
    flags: u8,
    reserved: u8,
    id: u32,
    bytes_used: u64,
    inodes_used: u64,
    bytes_soft: u64,
    bytes_hard: u64,
    inodes_soft: u64,
    inodes_hard: u64,

    pub fn check(self: AdminQuotaRowWire) bool {
        return types.QuotaType.fromU8(self.qtype) != null and
            self.has_limit <= 1 and
            (self.flags & ~ROW_FLAGS_KNOWN == 0) and
            self.reserved == 0;
    }
};

pub const AdminQuotaReply = struct {
    head: AdminQuotaHead,
    rows: []align(1) const AdminQuotaRowWire,

    pub fn encode(self: AdminQuotaReply, b: *Builder) codec.BuildError!void {
        std.debug.assert(self.head.row_count == self.rows.len);
        try b.put(AdminQuotaHead, self.head);
        try b.putView(AdminQuotaRowWire, self.rows);
    }

    pub fn decode(c: *Cursor) Error!AdminQuotaReply {
        const head = try c.take(AdminQuotaHead);
        const n = try codec.countAtMost(head.row_count, ADMIN_QUOTA_PAGE_MAX);
        const rows = try c.takeArray(AdminQuotaRowWire, n);
        for (rows) |r| if (!r.check()) return error.Malformed;
        return .{ .head = head, .rows = rows };
    }
};

comptime {
    std.debug.assert(codec.wireSize(QuotaAcquireReq) == 64);
    std.debug.assert(codec.wireSize(QuotaAcquireReply) == 80);
    std.debug.assert(codec.wireSize(QuotaReturnHead) == 8);
    std.debug.assert(codec.wireSize(QuotaReturnItemWire) == 56);
    std.debug.assert(codec.wireSize(QuotaSyncHead) == 24);
    std.debug.assert(codec.wireSize(QuotaSyncItemWire) == 56);
    std.debug.assert(codec.wireSize(QuotaSyncReply) == 16);
    std.debug.assert(codec.wireSize(QuotaRecallReq) == 24);
    std.debug.assert(codec.wireSize(QuotaRecallReply) == 56);
    std.debug.assert(codec.wireSize(QuotaConfigHead) == 8);
    std.debug.assert(codec.wireSize(QuotaAdoptItemWire) == 24);
    std.debug.assert(codec.wireSize(QuotaConfigReply) == 40);
    std.debug.assert(codec.wireSize(QuotaUsageGetReq) == 8);
    std.debug.assert(codec.wireSize(QuotaUsageGetReply) == 64);
    std.debug.assert(codec.wireSize(AdminQuotaReq) == 64);
    std.debug.assert(codec.wireSize(AdminQuotaHead) == 48);
    std.debug.assert(codec.wireSize(AdminQuotaRowWire) == 56);
    std.debug.assert(48 + ADMIN_QUOTA_PAGE_MAX * 56 < (128 << 10));
}

// ---------------------------------------------------------------------------
// Tests & Fuzzers.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn roundTrip(comptime P: type, v: P, buf: []u8) !P {
    var b: Builder = .init(buf);
    try codec.encodePayload(P, v, &b);
    return codec.decodePayload(P, b.written());
}

test "quota wire frames round-trip and reject malformed inputs" {
    var buf: [4096]u8 = undefined;

    const acq = try roundTrip(QuotaAcquireReq, .{
        .appender_id = 3,
        .qtype = @backingInt(types.QuotaType.project),
        .reserved = @splat(0),
        .id = 42,
        .reserved2 = 0,
        .want_bytes = 65536,
        .want_inodes = 1,
    }, &buf);
    try testing.expectEqual(@as(u32, 42), acq.id);
    try testing.expectError(error.Malformed, roundTrip(QuotaAcquireReq, .{
        .appender_id = 3,
        .qtype = 9,
        .reserved = @splat(0),
        .id = 42,
        .reserved2 = 0,
        .want_bytes = 0,
        .want_inodes = 0,
    }, &buf));

    const acq_rep = try roundTrip(QuotaAcquireReply, .{
        .granted_bytes = 65536,
        .granted_inodes = 16,
        .bytes_soft = 1 << 20,
        .bytes_hard = 2 << 20,
        .inodes_soft = 100,
        .inodes_hard = 200,
        .used_bytes = 4096,
        .used_inodes = 1,
        .config_gen = 7,
        .flags = ACQUIRE_FLAG_HAS_LIMIT,
        .enforced_mask = types.ENFORCE_ALL,
        .statfs_project = 1,
        .reserved = @splat(0),
    }, &buf);
    try testing.expectEqual(@as(u64, 65536), acq_rep.granted_bytes);
    // soft > hard rejected by check()
    try testing.expectError(error.Malformed, roundTrip(QuotaAcquireReply, .{
        .granted_bytes = 0,
        .granted_inodes = 0,
        .bytes_soft = 500,
        .bytes_hard = 100,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .used_bytes = 0,
        .used_inodes = 0,
        .config_gen = 1,
        .flags = 0,
        .enforced_mask = 0,
        .statfs_project = 1,
        .reserved = @splat(0),
    }, &buf));

    const sync_items = [_]QuotaSyncItemWire{.{
        .qtype = 0,
        .reserved = @splat(0),
        .id = 1000,
        .journal_dbytes = 4096,
        .journal_dinodes = 1,
        .grant_dbytes = 4096,
        .grant_dinodes = 1,
        .bypass_dbytes = 0,
        .bypass_dinodes = 0,
    }};
    const sr = try roundTrip(QuotaSyncReq, .{
        .head = .{ .appender_id = 1, .vol_idx = 0, .reserved = 0, .safe_seq = 99, .count = 1, .reserved2 = 0 },
        .items = &sync_items,
    }, &buf);
    try testing.expectEqual(@as(u64, 99), sr.head.safe_seq);
    try testing.expectEqual(@as(i64, 4096), sr.items[0].grant_dbytes);

    const rows = [_]AdminQuotaRowWire{.{
        .qtype = 2,
        .has_limit = 1,
        .flags = ROW_FLAG_OVER_SOFT_BYTES,
        .reserved = 0,
        .id = 42,
        .bytes_used = 1500,
        .inodes_used = 3,
        .bytes_soft = 1000,
        .bytes_hard = 2000,
        .inodes_soft = 0,
        .inodes_hard = 0,
    }};
    const ar = try roundTrip(AdminQuotaReply, .{
        .head = .{
            .verdict = @backingInt(AdminQuotaVerdict.ok),
            .enforced_mask = types.ENFORCE_ALL,
            .statfs_project = 1,
            .more = 0,
            .row_count = 1,
            .config_gen = 5,
            .grant_unit_bytes = 8 << 20,
            .grant_unit_inodes = 64,
            .sync_interval_ms = 2000,
            .next_cursor = 1,
            .job_id = 0,
        },
        .rows = &rows,
    }, &buf);
    try testing.expectEqual(@as(u32, 42), ar.rows[0].id);
}

fn quotaFramesTotal(bytes: []const u8) void {
    _ = codec.decodePayload(QuotaAcquireReq, bytes) catch {};
    _ = codec.decodePayload(QuotaAcquireReply, bytes) catch {};
    _ = codec.decodePayload(QuotaReturnReq, bytes) catch {};
    _ = codec.decodePayload(QuotaSyncReq, bytes) catch {};
    _ = codec.decodePayload(QuotaSyncReply, bytes) catch {};
    _ = codec.decodePayload(QuotaRecallReq, bytes) catch {};
    _ = codec.decodePayload(QuotaRecallReply, bytes) catch {};
    _ = codec.decodePayload(QuotaConfigReq, bytes) catch {};
    _ = codec.decodePayload(QuotaConfigReply, bytes) catch {};
    _ = codec.decodePayload(QuotaUsageGetReq, bytes) catch {};
    _ = codec.decodePayload(QuotaUsageGetReply, bytes) catch {};
    _ = codec.decodePayload(AdminQuotaReq, bytes) catch {};
    _ = codec.decodePayload(AdminQuotaReply, bytes) catch {};
}

fn quotaFramesFuzz(_: void, smith: *std.testing.Smith) !void {
    var buf: [4096]u8 = undefined;
    const len = smith.slice(&buf);
    quotaFramesTotal(buf[0..len]);
}

test "fuzz: every quota wire payload decoder is total on arbitrary bytes" {
    try fuzzkit.fuzz({}, quotaFramesFuzz, .{});
}
