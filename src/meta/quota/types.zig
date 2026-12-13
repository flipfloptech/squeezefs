//! Portable quota core types, pure derivations, and observability counters
//! (user, group, and project quotas — Lustre/XFS/ext4 semantics).
//!
//! Owner rulings (2026-12-13):
//! - Space charge unit: allocated store bytes pre-compression on the uniform
//!   4 KiB grain (`layout.subBlockQuotaBytes` / `layout.quotaBytes`, logical
//!   `block_size`).
//! - Limit types: hard + soft, NO grace period; explicit per-ID rules only
//!   (no default quota templates). Soft = warning / filtering / reporting /
//!   metric threshold only (never `EDQUOT`); Hard = strict `EDQUOT` ceiling
//!   (`committed_used + Σ grants <= hard_limit`).
//! - True deletion: deleting a rule physically removes `quota_limit` (never
//!   leaves `0/0/0/0` ghost records); setting all four limits to 0 deletes it;
//!   zero-usage `quota_usage` rows are pruned.
//! - Root (`uid == 0`): accounted into usage/deltas, never enforced (`EDQUOT`).
//! - Project-scoped `statfs`/`df`: ON by default.

const std = @import("std");
const counters = @import("../../core/counters.zig");
const derive = @import("../../core/derive.zig");

const assert = std.debug.assert;

/// The three quota accounting/enforcement axes. Explicit wire values.
pub const QuotaType = enum(u8) {
    user = 0,
    group = 1,
    project = 2,

    pub const count: usize = 3;
    pub const all = [_]QuotaType{ .user, .group, .project };

    pub fn fromU8(v: u8) ?QuotaType {
        return switch (v) {
            0 => .user,
            1 => .group,
            2 => .project,
            else => null,
        };
    }

    pub fn maskBit(self: QuotaType) u8 {
        return @as(u8, 1) << @as(u3, @intCast(@backingInt(self)));
    }

    pub fn name(self: QuotaType) []const u8 {
        return switch (self) {
            .user => "user",
            .group => "group",
            .project => "project",
        };
    }

    pub fn shortFlag(self: QuotaType) u8 {
        return switch (self) {
            .user => 'u',
            .group => 'g',
            .project => 'p',
        };
    }
};

/// Enforcement bitmask bits (`QuotaConfig.enforced_mask`).
pub const ENFORCE_USER: u8 = QuotaType.user.maskBit();
pub const ENFORCE_GROUP: u8 = QuotaType.group.maskBit();
pub const ENFORCE_PROJECT: u8 = QuotaType.project.maskBit();
pub const ENFORCE_ALL: u8 = ENFORCE_USER | ENFORCE_GROUP | ENFORCE_PROJECT;

/// Stable key for one quota subject `(type, id)`.
pub const QuotaKey = struct {
    qtype: QuotaType,
    id: u32,

    pub fn user(uid: u32) QuotaKey {
        return .{ .qtype = .user, .id = uid };
    }

    pub fn group(gid: u32) QuotaKey {
        return .{ .qtype = .group, .id = gid };
    }

    pub fn project(projid: u32) QuotaKey {
        return .{ .qtype = .project, .id = projid };
    }

    /// Canonical sort order: type (U < G < P), then numeric id ascending.
    pub fn lessThan(_: void, a: QuotaKey, b: QuotaKey) bool {
        if (a.qtype != b.qtype) return @backingInt(a.qtype) < @backingInt(b.qtype);
        return a.id < b.id;
    }
};

/// The three subjects of one inode.
pub const QuotaTriplet = struct {
    uid: u32,
    gid: u32,
    projid: u32,

    pub fn keyFor(self: QuotaTriplet, qt: QuotaType) QuotaKey {
        return switch (qt) {
            .user => QuotaKey.user(self.uid),
            .group => QuotaKey.group(self.gid),
            .project => QuotaKey.project(self.projid),
        };
    }

    pub fn keys(self: QuotaTriplet) [QuotaType.count]QuotaKey {
        return .{
            QuotaKey.user(self.uid),
            QuotaKey.group(self.gid),
            QuotaKey.project(self.projid),
        };
    }
};

/// Explicit per-ID limits (0 = unlimited for that axis). No grace period.
pub const QuotaLimits = struct {
    bytes_soft: u64 = 0,
    bytes_hard: u64 = 0,
    inodes_soft: u64 = 0,
    inodes_hard: u64 = 0,

    pub const zero: QuotaLimits = .{};

    /// True iff all four limits are 0 (triggers true deletion of `quota_limit`).
    pub fn isZero(self: QuotaLimits) bool {
        return self.bytes_soft == 0 and self.bytes_hard == 0 and self.inodes_soft == 0 and self.inodes_hard == 0;
    }

    pub fn hasHardBytes(self: QuotaLimits) bool {
        return self.bytes_hard != 0;
    }

    pub fn hasHardInodes(self: QuotaLimits) bool {
        return self.inodes_hard != 0;
    }

    pub fn hasHard(self: QuotaLimits) bool {
        return self.hasHardBytes() or self.hasHardInodes();
    }

    pub fn hasSoft(self: QuotaLimits) bool {
        return self.bytes_soft != 0 or self.inodes_soft != 0;
    }

    /// Reject `soft > hard` whenever `hard > 0` (soft-only with `hard == 0`
    /// is legal: warning/reporting rule without an `EDQUOT` ceiling).
    pub fn valid(self: QuotaLimits) bool {
        if (self.bytes_hard != 0 and self.bytes_soft > self.bytes_hard) return false;
        if (self.inodes_hard != 0 and self.inodes_soft > self.inodes_hard) return false;
        return true;
    }

    pub fn overSoftBytes(self: QuotaLimits, used: u64) bool {
        return self.bytes_soft != 0 and used >= self.bytes_soft;
    }

    pub fn overHardBytes(self: QuotaLimits, used: u64) bool {
        return self.bytes_hard != 0 and used >= self.bytes_hard;
    }

    pub fn overSoftInodes(self: QuotaLimits, used: u64) bool {
        return self.inodes_soft != 0 and used >= self.inodes_soft;
    }

    pub fn overHardInodes(self: QuotaLimits, used: u64) bool {
        return self.inodes_hard != 0 and used >= self.inodes_hard;
    }

    /// Exceeds soft threshold on either axis (`soft > 0 and usage >= soft`).
    pub fn overSoft(self: QuotaLimits, u: QuotaUsage) bool {
        return self.overSoftBytes(u.bytes) or self.overSoftInodes(u.inodes);
    }

    /// At or above hard ceiling on either axis (`hard > 0 and usage >= hard`).
    pub fn overHard(self: QuotaLimits, u: QuotaUsage) bool {
        return (self.bytes_hard != 0 and u.bytes >= self.bytes_hard) or
            (self.inodes_hard != 0 and u.inodes >= self.inodes_hard);
    }
};

/// Committed usage for one `(QuotaType, id)`.
pub const QuotaUsage = struct {
    bytes: u64 = 0,
    inodes: u64 = 0,

    pub const zero: QuotaUsage = .{};

    pub fn isZero(self: QuotaUsage) bool {
        return self.bytes == 0 and self.inodes == 0;
    }

    /// Apply signed `(dbytes, dinodes)`, saturating at 0 and firing
    /// `quota_negative_usage` if an accounting bug drove usage negative.
    pub fn applySigned(self: *QuotaUsage, dbytes: i64, dinodes: i64) void {
        if (dbytes >= 0) {
            self.bytes +|= @intCast(dbytes);
        } else {
            const sub: u64 = @intCast(-@as(i128, dbytes));
            if (sub > self.bytes) {
                stats.quota_negative_usage.fire("quota byte usage underflowed below 0");
                self.bytes = 0;
            } else {
                self.bytes -= sub;
            }
        }
        if (dinodes >= 0) {
            self.inodes +|= @intCast(dinodes);
        } else {
            const sub: u64 = @intCast(-@as(i128, dinodes));
            if (sub > self.inodes) {
                stats.quota_negative_usage.fire("quota inode usage underflowed below 0");
                self.inodes = 0;
            } else {
                self.inodes -= sub;
            }
        }
    }
};

/// Signed delta for a single `(QuotaType, id)`.
pub const QuotaDeltaItem = struct {
    key: QuotaKey,
    dbytes: i64 = 0,
    dinodes: i64 = 0,

    pub fn isZero(self: QuotaDeltaItem) bool {
        return self.dbytes == 0 and self.dinodes == 0;
    }
};

/// Maximum quota delta items a single filesystem op can emit:
/// 2 × 3 types (e.g., simultaneous `chown(uid, gid)` + `chproj`: −old, +new
/// across all 3 axes).
pub const MAX_DELTA_ITEMS: usize = QuotaType.count * 2;

/// Zero-allocation inline batch of quota deltas for one `KvTx`.
pub const QuotaDeltaBatch = struct {
    items: [MAX_DELTA_ITEMS]QuotaDeltaItem = undefined,
    len: u8 = 0,

    pub const empty: QuotaDeltaBatch = .{};

    pub fn slice(self: *const QuotaDeltaBatch) []const QuotaDeltaItem {
        return self.items[0..self.len];
    }

    pub fn isEmpty(self: *const QuotaDeltaBatch) bool {
        return self.len == 0;
    }

    /// Add `(dbytes, dinodes)` for `k`, coalescing duplicate keys and dropping
    /// items that cancel back to zero.
    pub fn add(self: *QuotaDeltaBatch, k: QuotaKey, dbytes: i64, dinodes: i64) void {
        if (dbytes == 0 and dinodes == 0) return;
        for (self.items[0..self.len], 0..) |*it, idx| {
            if (it.key.qtype == k.qtype and it.key.id == k.id) {
                it.dbytes += dbytes;
                it.dinodes += dinodes;
                if (it.isZero()) {
                    const last = self.len - 1;
                    if (idx != last) self.items[idx] = self.items[last];
                    self.len = last;
                }
                return;
            }
        }
        assert(self.len < MAX_DELTA_ITEMS);
        self.items[self.len] = .{ .key = k, .dbytes = dbytes, .dinodes = dinodes };
        self.len += 1;
    }

    /// Uniform delta across all 3 subjects of an inode (create/write/truncate/unlink).
    pub fn forTriplet(t: QuotaTriplet, dbytes: i64, dinodes: i64) QuotaDeltaBatch {
        var b: QuotaDeltaBatch = .{};
        if (dbytes == 0 and dinodes == 0) return b;
        for (t.keys()) |k| b.add(k, dbytes, dinodes);
        return b;
    }

    /// Ownership transfer (`chown` / `chproj`) of an inode holding `alloc_bytes`:
    /// unchanged axes cancel to 0 and are omitted.
    pub fn forTransfer(old: QuotaTriplet, new: QuotaTriplet, alloc_bytes: u64) QuotaDeltaBatch {
        var b: QuotaDeltaBatch = .{};
        const ab: i64 = @intCast(alloc_bytes);
        inline for (QuotaType.all) |qt| {
            const ok = old.keyFor(qt);
            const nk = new.keyFor(qt);
            if (ok.id != nk.id) {
                b.add(ok, -ab, -1);
                b.add(nk, ab, 1);
            }
        }
        return b;
    }
};

// ---------------------------------------------------------------------------
// Cluster-wide quota configuration & pure derivations (charter §1.5).
// ---------------------------------------------------------------------------

/// Default per-acquire byte grant: 4 logical blocks (16 MiB at 4 MiB blocks)
/// — amortizes QMT round trips under sequential writes while staying small
/// enough to avoid stalling peers under moderate slack.
pub const DEFAULT_GRANT_BLOCKS: u64 = 4;
/// Clamp bounds on byte grant unit (in blocks): `[1, 64]` logical blocks.
pub const MIN_GRANT_BLOCKS: u64 = 1;
pub const MAX_GRANT_BLOCKS: u64 = 64;

/// Default per-acquire inode grant: 256 inodes — amortizes `mdtest`-style
/// burst creates without starving peers on tight inode quotas.
pub const DEFAULT_GRANT_INODES: u64 = 256;
pub const MIN_GRANT_INODES: u64 = 16;
pub const MAX_GRANT_INODES: u64 = 4096;

/// Periodic `QuotaSync` cadence default & bounds (milliseconds).
pub const DEFAULT_SYNC_INTERVAL_MS: u32 = 1_000;
pub const MIN_SYNC_INTERVAL_MS: u32 = 100;
pub const MAX_SYNC_INTERVAL_MS: u32 = 60_000;

/// Pure derivation of the default byte grant unit from the set's logical
/// `block_size`.
pub fn derivedGrantUnitBytes(block_size: u64) u64 {
    return DEFAULT_GRANT_BLOCKS * block_size;
}

/// Adaptive grant sizing (strict 0-overage): when remaining headroom under a
/// hard limit is smaller than `grant_unit`, shrink the grant down to
/// `max(min_needed, remaining / max(active_peers, 1))`, aligned up to the
/// 4 KiB grain (and capped at `remaining`), so multi-mount saturation hits
/// the exact hard limit byte with zero overage and minimal recalls.
pub fn adaptiveByteGrant(remaining: u64, min_needed: u64, grant_unit: u64, active_peers: u32, grain: u64) u64 {
    if (remaining < min_needed) return 0;
    const peers: u64 = @max(@as(u64, active_peers), 1);
    const fair = remaining / peers;
    const aligned_fair = if (grain > 1) ((fair + grain - 1) / grain) * grain else fair;
    const target = @max(min_needed, @min(grant_unit, aligned_fair));
    return @min(remaining, target);
}

/// Adaptive inode grant sizing (strict 0-overage): mirrors `adaptiveByteGrant`.
pub fn adaptiveInodeGrant(remaining: u64, min_needed: u64, grant_unit: u64, active_peers: u32) u64 {
    if (remaining < min_needed) return 0;
    const peers: u64 = @max(@as(u64, active_peers), 1);
    const fair = remaining / peers;
    const target = @max(min_needed, @min(grant_unit, fair));
    return @min(remaining, target);
}

/// Cluster-wide quota configuration persisted in `quota_config` (tag 17) on
/// Volume 0's `TREE_CONTROL`.
pub const QuotaConfig = struct {
    enforced_mask: u8 = 0,
    statfs_project: bool = true,
    config_gen: u64 = 0,
    grant_unit_bytes: u64 = derivedGrantUnitBytes(4 * derive.MiB),
    grant_unit_inodes: u64 = DEFAULT_GRANT_INODES,
    sync_interval_ms: u32 = DEFAULT_SYNC_INTERVAL_MS,

    pub fn defaultFor(block_size: u64) QuotaConfig {
        return .{
            .enforced_mask = 0,
            .statfs_project = true,
            .config_gen = 0,
            .grant_unit_bytes = derivedGrantUnitBytes(block_size),
            .grant_unit_inodes = DEFAULT_GRANT_INODES,
            .sync_interval_ms = DEFAULT_SYNC_INTERVAL_MS,
        };
    }

    pub fn isEnforced(self: QuotaConfig, qt: QuotaType) bool {
        return (self.enforced_mask & qt.maskBit()) != 0;
    }

    pub fn anyEnforced(self: QuotaConfig) bool {
        return (self.enforced_mask & ENFORCE_ALL) != 0;
    }

    pub fn valid(self: QuotaConfig, block_size: u64) bool {
        if (self.enforced_mask & ~ENFORCE_ALL != 0) return false;
        if (self.grant_unit_bytes < MIN_GRANT_BLOCKS * block_size or self.grant_unit_bytes > MAX_GRANT_BLOCKS * block_size) return false;
        if (self.grant_unit_inodes < MIN_GRANT_INODES or self.grant_unit_inodes > MAX_GRANT_INODES) return false;
        if (self.sync_interval_ms < MIN_SYNC_INTERVAL_MS or self.sync_interval_ms > MAX_SYNC_INTERVAL_MS) return false;
        return true;
    }
};

/// Typed enforcement refusal naming which quota axis refused.
pub const EnforceError = error{
    QuotaExceededUser,
    QuotaExceededGroup,
    QuotaExceededProject,
    OutOfMemory,
};

pub fn exceededFor(qt: QuotaType) EnforceError {
    return switch (qt) {
        .user => error.QuotaExceededUser,
        .group => error.QuotaExceededGroup,
        .project => error.QuotaExceededProject,
    };
}

// ---------------------------------------------------------------------------
// Observability (charter §10; exported via `src/stats/stats.zig` family "quota").
// ---------------------------------------------------------------------------

pub const stats = struct {
    /// Active enforcement bitmask (bit 0 = user, bit 1 = group, bit 2 = project).
    pub var quota_enforced_mask: counters.Gauge = .{};
    pub var quota_acquire_rpcs: counters.ShardedCounter = .{};
    pub var quota_return_rpcs: counters.ShardedCounter = .{};
    pub var quota_sync_rpcs: counters.ShardedCounter = .{};
    pub var quota_recalls_sent: counters.ShardedCounter = .{};
    pub var quota_recalls_acked: counters.ShardedCounter = .{};
    pub var quota_valve_corpse_kicks: counters.ShardedCounter = .{};
    pub var quota_edquot_refusals_user: counters.ShardedCounter = .{};
    pub var quota_edquot_refusals_group: counters.ShardedCounter = .{};
    pub var quota_edquot_refusals_project: counters.ShardedCounter = .{};
    pub var quota_soft_crossings: counters.ShardedCounter = .{};
    pub var quota_root_bypass_ops: counters.ShardedCounter = .{};

    // Must-stay-0 invariant tripwires.
    pub var quota_hard_overage: counters.Tripwire = .init("quota_hard_overage");
    pub var quota_negative_usage: counters.Tripwire = .init("quota_negative_usage");
    pub var quota_grant_leak: counters.Tripwire = .init("quota_grant_leak");
    pub var quota_alloc_bytes_drift: counters.Tripwire = .init("quota_alloc_bytes_drift");

    pub fn noteEdquot(qt: QuotaType) void {
        switch (qt) {
            .user => quota_edquot_refusals_user.inc(),
            .group => quota_edquot_refusals_group.inc(),
            .project => quota_edquot_refusals_project.inc(),
        }
    }

    pub fn writeJson(w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print(
            "{{\"quota_enforced_mask\":{d},\"quota_acquire_rpcs\":{d},\"quota_return_rpcs\":{d},\"quota_sync_rpcs\":{d},\"quota_recalls_sent\":{d},\"quota_recalls_acked\":{d},\"quota_valve_corpse_kicks\":{d},\"quota_edquot_refusals_user\":{d},\"quota_edquot_refusals_group\":{d},\"quota_edquot_refusals_project\":{d},\"quota_soft_crossings\":{d},\"quota_root_bypass_ops\":{d},\"quota_hard_overage\":{d},\"quota_negative_usage\":{d},\"quota_grant_leak\":{d},\"quota_alloc_bytes_drift\":{d}}}",
            .{
                quota_enforced_mask.load(),
                quota_acquire_rpcs.load(),
                quota_return_rpcs.load(),
                quota_sync_rpcs.load(),
                quota_recalls_sent.load(),
                quota_recalls_acked.load(),
                quota_valve_corpse_kicks.load(),
                quota_edquot_refusals_user.load(),
                quota_edquot_refusals_group.load(),
                quota_edquot_refusals_project.load(),
                quota_soft_crossings.load(),
                quota_root_bypass_ops.load(),
                quota_hard_overage.load(),
                quota_negative_usage.load(),
                quota_grant_leak.load(),
                quota_alloc_bytes_drift.load(),
            },
        );
    }
};

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const testing = std.testing;
const log = @import("../../core/log.zig");

test "QuotaLimits validation and zero/soft/hard predicates" {
    const z: QuotaLimits = .{};
    try testing.expect(z.isZero());
    try testing.expect(z.valid());
    try testing.expect(!z.hasHard());
    try testing.expect(!z.hasSoft());

    // Soft-only warning rule (hard == 0) is legal.
    const soft_only: QuotaLimits = .{ .bytes_soft = 4096, .inodes_soft = 10 };
    try testing.expect(!soft_only.isZero());
    try testing.expect(soft_only.valid());
    try testing.expect(!soft_only.hasHard());
    try testing.expect(soft_only.hasSoft());
    try testing.expect(!soft_only.overSoft(.{ .bytes = 4095, .inodes = 9 }));
    try testing.expect(soft_only.overSoft(.{ .bytes = 4096, .inodes = 0 }));
    try testing.expect(!soft_only.overHard(.{ .bytes = 1 << 30, .inodes = 1_000_000 }));

    // Soft > Hard when hard > 0 is invalid.
    try testing.expect(!(QuotaLimits{ .bytes_soft = 8192, .bytes_hard = 4096 }).valid());
    try testing.expect(!(QuotaLimits{ .inodes_soft = 11, .inodes_hard = 10 }).valid());
    const both: QuotaLimits = .{ .bytes_soft = 4096, .bytes_hard = 8192, .inodes_soft = 5, .inodes_hard = 10 };
    try testing.expect(both.valid());
    try testing.expect(both.overSoft(.{ .bytes = 4096, .inodes = 0 }));
    try testing.expect(!both.overHard(.{ .bytes = 8191, .inodes = 9 }));
    try testing.expect(both.overHard(.{ .bytes = 8192, .inodes = 0 }));
}

test "QuotaDeltaBatch coalesces duplicates, drops cancellations, and emits minimal ownership transfers" {
    const old: QuotaTriplet = .{ .uid = 1000, .gid = 100, .projid = 5 };
    const new: QuotaTriplet = .{ .uid = 2000, .gid = 100, .projid = 9 };
    const b = QuotaDeltaBatch.forTransfer(old, new, 8192);
    // gid unchanged (0 items); uid changed (2 items); projid changed (2 items) => 4 items.
    try testing.expectEqual(@as(usize, 4), b.slice().len);
    // Self-transfer produces empty batch.
    try testing.expect(QuotaDeltaBatch.forTransfer(old, old, 8192).isEmpty());
    // Triplet delta followed by opposite cancels completely.
    var c = QuotaDeltaBatch.forTriplet(old, 4096, 1);
    try testing.expectEqual(@as(usize, 3), c.slice().len);
    for (old.keys()) |k| c.add(k, -4096, -1);
    try testing.expect(c.isEmpty());
}

test "QuotaUsage.applySigned saturates and fires quota_negative_usage tripwire on underflow" {
    var u: QuotaUsage = .{ .bytes = 4096, .inodes = 2 };
    u.applySigned(4096, 1);
    try testing.expectEqual(QuotaUsage{ .bytes = 8192, .inodes = 3 }, u);
    u.applySigned(-8192, -3);
    try testing.expect(u.isZero());

    const before = stats.quota_negative_usage.load();
    log.testing.expectErrorLogs(1);
    u.applySigned(-4096, 0);
    try log.testing.expectAllFired();
    try testing.expectEqual(@as(u64, 0), u.bytes);
    try testing.expectEqual(before + 1, stats.quota_negative_usage.load());
}

test "quota derivations tie: grant unit = 4 * block_size, adaptive sizing never exceeds remaining and satisfies min_needed" {
    const bs: u64 = 4 * derive.MiB;
    try testing.expectEqual(4 * bs, derivedGrantUnitBytes(bs));
    try testing.expect((QuotaConfig.defaultFor(bs)).valid(bs));
    // Plenty of room: full grant_unit (16 MiB).
    try testing.expectEqual(4 * bs, adaptiveByteGrant(100 * bs, 4096, 4 * bs, 2, 4096));
    // Tight room shared across 4 peers: fair share = 1 MiB, >= min_needed.
    try testing.expectEqual(1 * derive.MiB, adaptiveByteGrant(4 * derive.MiB, 4096, 4 * bs, 4, 4096));
    // Very tight room where fair share < min_needed: still grants min_needed (capped at remaining).
    try testing.expectEqual(@as(u64, 8192), adaptiveByteGrant(12_288, 8192, 4 * bs, 8, 4096));
    // Insufficient room (< min_needed): 0 (triggers recall/EDQUOT).
    try testing.expectEqual(@as(u64, 0), adaptiveByteGrant(4096, 8192, 4 * bs, 1, 4096));
    // Inode adaptive sizing.
    try testing.expectEqual(@as(u64, 256), adaptiveInodeGrant(10_000, 1, 256, 4));
    try testing.expectEqual(@as(u64, 1), adaptiveInodeGrant(3, 1, 256, 8));
    try testing.expectEqual(@as(u64, 0), adaptiveInodeGrant(0, 1, 256, 1));
}
