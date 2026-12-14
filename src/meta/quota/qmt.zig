//! Portable Quota Master Target (QMT) state machine (runs on Volume 0's
//! manager over `TREE_CONTROL`).
//!
//! Guarantees:
//! - Strict 0 hard overage: for every constrained `(QuotaType, id)`,
//!   `used + Σ grants[appender] <= hard_limit` (unless `used > hard_limit`
//!   from root bypass or lowered limit, in which case `Σ grants == 0`).
//! - Zero delete delay across nodes: on exhaustion, `acquire` runs a
//!   synchronous on-demand `QuotaRecall` sweep across peers holding grants or
//!   un-synced deletes before ever answering `exhausted` (`EDQUOT`).
//! - True deletion: `deleteLimit` (and `setLimit` with all zeros) physically
//!   deletes `quota_limit`, clears QMT RAM grants, and bumps `config_gen`.
//! - Zero-usage pruning: `quota_usage` rows that reach `(0, 0)` are physically
//!   deleted from `TREE_CONTROL` and RAM.
//! - Idempotent `applySync`: checks `safe_seq <= ckpt[appender, vol_idx]` so
//!   lost-reply retries never double-count.
//! - Dead-appender recovery: folds kind-10 replay deltas above `ckpt` and
//!   revokes all RAM grants of the dead appender.

const std = @import("std");
const types = @import("types.zig");
const qsd_mod = @import("qsd.zig");
const delta_codec = @import("delta_codec.zig");
const control = @import("../sym/control_records.zig");
const layout = @import("../../data/layout.zig");
const log = @import("../../core/log.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const ControlWrite = union(enum) {
    put_config: types.QuotaConfig,
    put_limit: struct { key: types.QuotaKey, limits: types.QuotaLimits },
    delete_limit: types.QuotaKey,
    put_usage: struct { key: types.QuotaKey, usage: types.QuotaUsage },
    delete_usage: types.QuotaKey,
    put_ckpt: struct { appender_id: u32, vol_idx: u16, last_seq: u64 },
    delete_ckpt: struct { appender_id: u32, vol_idx: u16 },
};

/// Durable persistence seam for `TREE_CONTROL` (Volume 0 manager commits all
/// writes in ONE atomic control transaction).
pub const ControlSink = struct {
    ctx: *anyopaque,
    commit: *const fn (ctx: *anyopaque, writes: []const ControlWrite) anyerror!void,
};

/// Peer recall seam: QMT sends `QuotaRecall(qkey, recall_epoch)` to one live
/// peer appender and receives its `RecallReply` (or null if unreachable/dead).
pub const PeerRecallSeam = struct {
    ctx: *anyopaque,
    recall: *const fn (
        ctx: *anyopaque,
        appender_id: u32,
        qkey: types.QuotaKey,
        recall_epoch: u64,
    ) ?qsd_mod.RecallReply,
};

pub const AppenderGrant = struct {
    bytes: u64 = 0,
    inodes: u64 = 0,
};

pub const GrantKey = struct {
    qkey: types.QuotaKey,
    appender_id: u32,
};

pub const CkptKey = struct {
    appender_id: u32,
    vol_idx: u16,
};

pub const SyncVerdict = enum {
    applied,
    already_applied,
};

pub const QmtError = error{
    InvalidLimits,
    InvalidConfig,
    ControlCommitFailed,
    OutOfMemory,
};

pub const ReportRow = struct {
    key: types.QuotaKey,
    usage: types.QuotaUsage,
    limits: ?types.QuotaLimits,
};

pub const Qmt = struct {
    gpa: Allocator,
    io: std.Io,
    block_size: u64,

    mu: std.Io.Mutex = .init,
    config: types.QuotaConfig,
    recall_epoch: u64 = 1,

    // Authoritative durable-backed state (loaded from TREE_CONTROL at bring-up).
    limits: std.AutoHashMapUnmanaged(types.QuotaKey, types.QuotaLimits) = .empty,
    usage: std.AutoHashMapUnmanaged(types.QuotaKey, types.QuotaUsage) = .empty,
    ckpts: std.AutoHashMapUnmanaged(CkptKey, u64) = .empty,

    // RAM-only grant ledger & un-checkpointed recall deltas (rebuilt on failover).
    grants: std.AutoHashMapUnmanaged(GrantKey, AppenderGrant) = .empty,
    /// Signed deltas reported via RAM-only `QuotaRecall` / `QuotaReturn` that have
    /// not yet been folded into durable `usage` via `QuotaSync` (`seq <= ckpt`).
    /// Effective usage = `usage + Σ pending_deltas`. Dropped on dead-appender recovery
    /// when journal replay (`seq > ckpt`) folds the durable truth exactly once.
    pending_deltas: std.AutoHashMapUnmanaged(GrantKey, delta_codec.DeltaFold.NetDelta) = .empty,
    /// Known live peers (appender_ids) so recall can also reach a peer holding
    /// un-synced deletes even if its tracked grant is 0.
    live_peers: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Soft-limit warning episodes for soft-only rules (`hard == 0`), where QSD
    /// takes the unlimited fast path and never re-acquires.
    soft_warned: std.AutoHashMapUnmanaged(types.QuotaKey, void) = .empty,

    sink: ?ControlSink = null,
    recall_seam: ?PeerRecallSeam = null,

    pub fn init(gpa: Allocator, io: std.Io, block_size: u64) Qmt {
        return .{
            .gpa = gpa,
            .io = io,
            .block_size = block_size,
            .config = types.QuotaConfig.defaultFor(block_size),
        };
    }

    pub fn deinit(self: *Qmt) void {
        self.limits.deinit(self.gpa);
        self.usage.deinit(self.gpa);
        self.ckpts.deinit(self.gpa);
        self.grants.deinit(self.gpa);
        self.pending_deltas.deinit(self.gpa);
        self.live_peers.deinit(self.gpa);
        self.soft_warned.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn bindControlSink(self: *Qmt, sink: ControlSink) void {
        self.sink = sink;
    }

    pub fn bindPeerRecall(self: *Qmt, seam: PeerRecallSeam) void {
        self.recall_seam = seam;
    }

    pub fn notePeerLive(self: *Qmt, appender_id: u32) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.live_peers.put(self.gpa, appender_id, {});
    }

    pub fn notePeerGone(self: *Qmt, appender_id: u32) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        _ = self.live_peers.remove(appender_id);
        self.revokeAppenderGrantsLocked(appender_id);
    }

    /// Seed durable state loaded from `TREE_CONTROL` at Volume 0 manager bring-up.
    pub fn loadConfig(self: *Qmt, cfg: types.QuotaConfig) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.config = cfg;
        types.stats.quota_enforced_mask.set(cfg.enforced_mask);
    }

    pub fn loadLimit(self: *Qmt, qkey: types.QuotaKey, lim: types.QuotaLimits) Allocator.Error!void {
        if (lim.isZero()) return;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.limits.put(self.gpa, qkey, lim);
    }

    pub fn loadUsage(self: *Qmt, qkey: types.QuotaKey, u: types.QuotaUsage) Allocator.Error!void {
        if (u.isZero()) return;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.usage.put(self.gpa, qkey, u);
    }

    pub fn loadCkpt(self: *Qmt, appender_id: u32, vol_idx: u16, last_seq: u64) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.ckpts.put(self.gpa, .{ .appender_id = appender_id, .vol_idx = vol_idx }, last_seq);
    }

    pub fn getConfig(self: *Qmt) types.QuotaConfig {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.config;
    }

    pub fn getUsage(self: *Qmt, qkey: types.QuotaKey) types.QuotaUsage {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.effectiveUsageLocked(qkey);
    }

    pub const KeySnapshot = struct {
        usage: types.QuotaUsage,
        limits: ?types.QuotaLimits,
        config: types.QuotaConfig,
    };

    pub fn queryKey(self: *Qmt, qkey: types.QuotaKey) KeySnapshot {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return .{
            .usage = self.effectiveUsageLocked(qkey),
            .limits = self.limits.get(qkey),
            .config = self.config,
        };
    }

    /// Snapshot all known live peer appender IDs (caller frees with `gpa`).
    pub fn livePeersSnapshot(self: *Qmt, gpa: Allocator) Allocator.Error![]u32 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var out: std.ArrayList(u32) = .empty;
        errdefer out.deinit(gpa);
        var it = self.live_peers.keyIterator();
        while (it.next()) |pid| try out.append(gpa, pid.*);
        return out.toOwnedSlice(gpa);
    }

    pub fn getLimit(self: *Qmt, qkey: types.QuotaKey) ?types.QuotaLimits {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.limits.get(qkey);
    }

    pub fn getCkpt(self: *Qmt, appender_id: u32, vol_idx: u16) u64 {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.ckpts.get(.{ .appender_id = appender_id, .vol_idx = vol_idx }) orelse 0;
    }

    // ---- Admin mutations ----

    /// Update cluster-wide `QuotaConfig` (enforced mask, `statfs_project`,
    /// grant units, sync interval), bump `config_gen`, and persist.
    pub fn setConfig(self: *Qmt, next_in: types.QuotaConfig) QmtError!types.QuotaConfig {
        if (!next_in.valid(self.block_size)) return error.InvalidConfig;
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var next = next_in;
        next.config_gen = self.config.config_gen + 1;
        const writes = [_]ControlWrite{.{ .put_config = next }};
        try self.commitControl(&writes);
        self.config = next;
        types.stats.quota_enforced_mask.set(next.enforced_mask);
        return next;
    }

    /// Set explicit per-ID limits. If all four limits are 0, delegates to
    /// `deleteLimit` (never leaves `0/0/0/0` ghost records!).
    /// Recalls existing unused grants and invalidates cached rules on all live
    /// peers so new/lowered limits take effect immediately with zero grant leak.
    pub fn setLimit(self: *Qmt, qkey: types.QuotaKey, lim: types.QuotaLimits) QmtError!u64 {
        if (!lim.valid()) return error.InvalidLimits;
        if (lim.isZero()) {
            _ = try self.deleteLimit(qkey);
            return self.getConfig().config_gen;
        }
        var peers_to_recall: std.ArrayList(u32) = .empty;
        defer peers_to_recall.deinit(self.gpa);
        var recall_epoch: u64 = 0;
        var next_gen: u64 = 0;
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            var next_cfg = self.config;
            next_cfg.config_gen += 1;
            const writes = [_]ControlWrite{
                .{ .put_limit = .{ .key = qkey, .limits = lim } },
                .{ .put_config = next_cfg },
            };
            try self.commitControl(&writes);
            try self.limits.put(self.gpa, qkey, lim);
            _ = self.soft_warned.remove(qkey);
            self.config = next_cfg;
            next_gen = next_cfg.config_gen;
            if (self.recall_seam != null) {
                recall_epoch = self.recall_epoch;
                self.recall_epoch += 1;
                try self.collectRecallPeersLocked(qkey, &peers_to_recall);
            }
        }
        if (peers_to_recall.items.len > 0) {
            try self.runRecallSweep(qkey, recall_epoch, peers_to_recall.items);
        }
        return next_gen;
    }

    /// True quota deletion: physically removes `quota_limit:{type, id}` from
    /// `TREE_CONTROL`, removes all RAM grants for `qkey`, and bumps `config_gen`.
    pub fn deleteLimit(self: *Qmt, qkey: types.QuotaKey) QmtError!bool {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        const existed = self.limits.contains(qkey);
        var next_cfg = self.config;
        next_cfg.config_gen += 1;
        const writes = [_]ControlWrite{
            .{ .delete_limit = qkey },
            .{ .put_config = next_cfg },
        };
        try self.commitControl(&writes);
        _ = self.limits.remove(qkey);
        _ = self.soft_warned.remove(qkey);
        self.clearKeyGrantsLocked(qkey);
        self.config = next_cfg;
        return existed;
    }

    // ---- Distributed Grant Acquire / Recall / Return / Sync ----

    /// Process `QuotaAcquire` from `appender_id` for `qkey`.
    /// Runs an on-demand `QuotaRecall` sweep across peers if remaining headroom
    /// is below `(min_bytes, min_inodes)` before ever returning `exhausted`.
    pub fn acquire(
        self: *Qmt,
        appender_id: u32,
        qkey: types.QuotaKey,
        min_bytes: u64,
        min_inodes: u64,
    ) QmtError!qsd_mod.AcquireReply {
        return self.acquireWithDeltas(appender_id, qkey, min_bytes, min_inodes, .{});
    }

    pub fn acquireWithDeltas(
        self: *Qmt,
        appender_id: u32,
        qkey: types.QuotaKey,
        min_bytes: u64,
        min_inodes: u64,
        deltas: qsd_mod.CellDeltas,
    ) QmtError!qsd_mod.AcquireReply {
        // First attempt under lock.
        var peers_to_recall: std.ArrayList(u32) = .empty;
        defer peers_to_recall.deinit(self.gpa);
        var recall_epoch: u64 = 0;

        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            try self.live_peers.put(self.gpa, appender_id, {});
            if (!deltas.isZero()) {
                try self.foldRecallLocked(appender_id, .{
                    .qkey = qkey,
                    .returned_bytes = 0,
                    .returned_inodes = 0,
                    .grant_dbytes = deltas.grant_dbytes,
                    .grant_dinodes = deltas.grant_dinodes,
                    .bypass_dbytes = deltas.bypass_dbytes,
                    .bypass_dinodes = deltas.bypass_dinodes,
                });
            }

            if (try self.tryCarveLocked(appender_id, qkey, min_bytes, min_inodes)) |reply| {
                return reply;
            }
            // Need recall sweep: collect every peer holding grants for `qkey`
            // OR any other live peer (may hold un-synced deletes!).
            recall_epoch = self.recall_epoch;
            self.recall_epoch += 1;
            try self.collectRecallPeersLocked(qkey, &peers_to_recall);
        }

        // Execute recall RPCs OUTSIDE `self.mu` so peers never deadlock against QMT!
        try self.runRecallSweep(qkey, recall_epoch, peers_to_recall.items);

        // Final carve attempt after recall sweep.
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (try self.tryCarveLocked(appender_id, qkey, min_bytes, min_inodes)) |reply| {
            return reply;
        }
        const lim = self.limits.get(qkey);
        const u = self.effectiveUsageLocked(qkey);
        return .{
            .limits = lim,
            .exhausted = true,
            .over_hard = if (lim) |l| l.overHard(u) else false,
            .over_soft = if (lim) |l| l.overSoft(u) else false,
            .used_bytes = u.bytes,
            .used_inodes = u.inodes,
            .config_gen = self.config.config_gen,
            .enforced_mask = self.config.enforced_mask,
            .statfs_project = self.config.statfs_project,
        };
    }

    fn tryCarveLocked(
        self: *Qmt,
        appender_id: u32,
        qkey: types.QuotaKey,
        min_bytes: u64,
        min_inodes: u64,
    ) Allocator.Error!?qsd_mod.AcquireReply {
        const u = self.effectiveUsageLocked(qkey);
        const lim = self.limits.get(qkey) orelse {
            return .{
                .limits = null,
                .used_bytes = u.bytes,
                .used_inodes = u.inodes,
                .config_gen = self.config.config_gen,
                .enforced_mask = self.config.enforced_mask,
                .statfs_project = self.config.statfs_project,
            };
        };
        const over_hard = lim.overHard(u);
        const over_soft = lim.overSoft(u);

        const need_b = min_bytes != 0 and lim.hasHardBytes();
        const need_i = min_inodes != 0 and lim.hasHardInodes();
        if (!need_b and !need_i) {
            return .{
                .limits = lim,
                .over_hard = over_hard,
                .over_soft = over_soft,
                .used_bytes = u.bytes,
                .used_inodes = u.inodes,
                .config_gen = self.config.config_gen,
                .enforced_mask = self.config.enforced_mask,
                .statfs_project = self.config.statfs_project,
            };
        }

        const tot = self.totalGrantedLocked(qkey);
        const rem_b: u64 = if (lim.hasHardBytes()) lim.bytes_hard -| (u.bytes +| tot.bytes) else std.math.maxInt(u64);
        const rem_i: u64 = if (lim.hasHardInodes()) lim.inodes_hard -| (u.inodes +| tot.inodes) else std.math.maxInt(u64);

        if ((need_b and rem_b < min_bytes) or (need_i and rem_i < min_inodes)) {
            return null; // Caller should run recall sweep first.
        }

        const peers: u32 = @intCast(@max(self.live_peers.count(), 1));
        const give_b: u64 = if (need_b)
            types.adaptiveByteGrant(rem_b, min_bytes, self.config.grant_unit_bytes, peers, layout.GRAIN)
        else
            0;
        const give_i: u64 = if (need_i)
            types.adaptiveInodeGrant(rem_i, min_inodes, self.config.grant_unit_inodes, peers)
        else
            0;

        const gk: GrantKey = .{ .qkey = qkey, .appender_id = appender_id };
        const gop = try self.grants.getOrPut(self.gpa, gk);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.bytes += give_b;
        gop.value_ptr.inodes += give_i;

        // Paranoid invariant check (must-stay-0 tripwire).
        if (lim.hasHardBytes() and u.bytes + tot.bytes + give_b > lim.bytes_hard) {
            types.stats.quota_hard_overage.fire("QMT byte grant exceeded hard_limit");
        }
        if (lim.hasHardInodes() and u.inodes + tot.inodes + give_i > lim.inodes_hard) {
            types.stats.quota_hard_overage.fire("QMT inode grant exceeded hard_limit");
        }

        return .{
            .granted_bytes = give_b,
            .granted_inodes = give_i,
            .limits = lim,
            .exhausted = false,
            .over_hard = over_hard,
            .over_soft = over_soft,
            .used_bytes = u.bytes,
            .used_inodes = u.inodes,
            .config_gen = self.config.config_gen,
            .enforced_mask = self.config.enforced_mask,
            .statfs_project = self.config.statfs_project,
        };
    }

    /// Fold one peer's `RecallReply` (or clean unmount `QuotaReturn`) into RAM
    /// pending deltas + grant ledger (zero `TREE_CONTROL` writes; durable usage
    /// advances strictly via `applySync` with `quota_ckpt` for exact-once replay).
    pub fn applyReturn(self: *Qmt, appender_id: u32, replies: []const qsd_mod.RecallReply) QmtError!void {
        types.stats.quota_return_rpcs.inc();
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        for (replies) |rep| {
            try self.foldRecallLocked(appender_id, rep);
        }
    }

    fn foldRecallLocked(
        self: *Qmt,
        appender_id: u32,
        rep: qsd_mod.RecallReply,
    ) Allocator.Error!void {
        const net_b = rep.grant_dbytes + rep.bypass_dbytes;
        const net_i = rep.grant_dinodes + rep.bypass_dinodes;
        if (net_b != 0 or net_i != 0) {
            try self.adjustPendingDeltaLocked(rep.qkey, appender_id, net_b, net_i);
        }
        try self.updateAppenderGrantLocked(
            rep.qkey,
            appender_id,
            rep.grant_dbytes,
            rep.grant_dinodes,
            rep.returned_bytes,
            rep.returned_inodes,
        );
    }

    /// Idempotent `QuotaSync` handler: folds journal-backed deltas into durable
    /// `quota_usage` atomically with `quota_ckpt:{appender_id, vol_idx} = safe_seq`,
    /// reconciles RAM `pending_deltas`, and updates `grants`.
    /// If `safe_seq != 0 and safe_seq <= current_ckpt`, returns `.already_applied`.
    pub fn applySync(
        self: *Qmt,
        appender_id: u32,
        vol_idx: u16,
        safe_seq: u64,
        items: []const qsd_mod.SyncItem,
    ) QmtError!SyncVerdict {
        types.stats.quota_sync_rpcs.inc();
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        const ck: CkptKey = .{ .appender_id = appender_id, .vol_idx = vol_idx };
        const prev_ckpt = self.ckpts.get(ck) orelse 0;
        if (safe_seq != 0 and safe_seq <= prev_ckpt) {
            return .already_applied;
        }

        var writes: std.ArrayList(ControlWrite) = .empty;
        defer writes.deinit(self.gpa);

        for (items) |it| {
            const dur_b = it.durableBytes();
            const dur_i = it.durableInodes();
            if (dur_b != 0 or dur_i != 0) {
                try self.applyUsageDeltaLocked(it.qkey, dur_b, dur_i, &writes);
            }
            const pend_adj_b = (it.grant_dbytes + it.bypass_dbytes) - dur_b;
            const pend_adj_i = (it.grant_dinodes + it.bypass_dinodes) - dur_i;
            if (pend_adj_b != 0 or pend_adj_i != 0) {
                try self.adjustPendingDeltaLocked(it.qkey, appender_id, pend_adj_b, pend_adj_i);
            }
            try self.updateAppenderGrantLocked(
                it.qkey,
                appender_id,
                it.grant_dbytes,
                it.grant_dinodes,
                0,
                0,
            );
        }
        if (safe_seq > prev_ckpt) {
            try writes.append(self.gpa, .{ .put_ckpt = .{ .appender_id = appender_id, .vol_idx = vol_idx, .last_seq = safe_seq } });
        }
        if (writes.items.len > 0) try self.commitControl(writes.items);
        if (safe_seq > prev_ckpt) try self.ckpts.put(self.gpa, ck, safe_seq);
        return .applied;
    }

    /// Fold replayed kind-10 journal deltas from a dead appender (entries with
    /// `seq > ckpt`), advance/clear its ckpt, and revoke all its RAM grants.
    pub fn recoverDeadAppender(
        self: *Qmt,
        appender_id: u32,
        vol_idx: u16,
        fold: *const delta_codec.DeltaFold,
    ) QmtError!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var writes: std.ArrayList(ControlWrite) = .empty;
        defer writes.deinit(self.gpa);

        var it = fold.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.dbytes != 0 or e.value_ptr.dinodes != 0) {
                try self.applyUsageDeltaLocked(e.key_ptr.*, e.value_ptr.dbytes, e.value_ptr.dinodes, &writes);
            }
        }
        const ck: CkptKey = .{ .appender_id = appender_id, .vol_idx = vol_idx };
        if (fold.highest_seq > (self.ckpts.get(ck) orelse 0)) {
            try writes.append(self.gpa, .{ .put_ckpt = .{ .appender_id = appender_id, .vol_idx = vol_idx, .last_seq = fold.highest_seq } });
        }
        if (writes.items.len > 0) try self.commitControl(writes.items);
        if (fold.highest_seq > (self.ckpts.get(ck) orelse 0)) {
            try self.ckpts.put(self.gpa, ck, fold.highest_seq);
        }
        _ = self.live_peers.remove(appender_id);
        self.revokeAppenderGrantsLocked(appender_id);
    }

    /// Adopt a surviving peer's unused grant during manager failover re-sync.
    pub fn adoptPeerGrant(self: *Qmt, appender_id: u32, qkey: types.QuotaKey, bytes_avail: u64, inodes_avail: u64) Allocator.Error!void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        try self.live_peers.put(self.gpa, appender_id, {});
        if (bytes_avail == 0 and inodes_avail == 0) return;

        const gk: GrantKey = .{ .qkey = qkey, .appender_id = appender_id };
        try self.grants.put(self.gpa, gk, .{ .bytes = bytes_avail, .inodes = inodes_avail });
        if (self.limits.get(qkey)) |lim| {
            const u = self.effectiveUsageLocked(qkey);
            const tot = self.totalGrantedLocked(qkey);
            if (lim.hasHardBytes() and u.bytes + tot.bytes > lim.bytes_hard) {
                types.stats.quota_hard_overage.fire("adopted peer byte grant exceeded hard_limit after failover");
            }
            if (lim.hasHardInodes() and u.inodes + tot.inodes > lim.inodes_hard) {
                types.stats.quota_hard_overage.fire("adopted peer inode grant exceeded hard_limit after failover");
            }
        }
    }

    /// Snapshot sorted report rows (optionally filtered by `qtype`). Caller
    /// frees returned slice with `gpa`.
    pub fn reportRows(self: *Qmt, gpa: Allocator, filter_type: ?types.QuotaType) Allocator.Error![]ReportRow {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var seen = std.AutoHashMapUnmanaged(types.QuotaKey, void).empty;
        defer seen.deinit(gpa);
        var out: std.ArrayList(ReportRow) = .empty;
        errdefer out.deinit(gpa);

        var uit = self.usage.iterator();
        while (uit.next()) |e| {
            if (filter_type) |ft| if (e.key_ptr.qtype != ft) continue;
            try seen.put(gpa, e.key_ptr.*, {});
            const eff = self.effectiveUsageLocked(e.key_ptr.*);
            if (!eff.isZero() or self.limits.contains(e.key_ptr.*)) {
                try out.append(gpa, .{
                    .key = e.key_ptr.*,
                    .usage = eff,
                    .limits = self.limits.get(e.key_ptr.*),
                });
            }
        }
        var pit = self.pending_deltas.keyIterator();
        while (pit.next()) |gk| {
            if (filter_type) |ft| if (gk.qkey.qtype != ft) continue;
            if (seen.contains(gk.qkey)) continue;
            try seen.put(gpa, gk.qkey, {});
            const eff = self.effectiveUsageLocked(gk.qkey);
            if (!eff.isZero() or self.limits.contains(gk.qkey)) {
                try out.append(gpa, .{
                    .key = gk.qkey,
                    .usage = eff,
                    .limits = self.limits.get(gk.qkey),
                });
            }
        }
        var lit = self.limits.iterator();
        while (lit.next()) |e| {
            if (filter_type) |ft| if (e.key_ptr.qtype != ft) continue;
            if (seen.contains(e.key_ptr.*)) continue;
            try out.append(gpa, .{
                .key = e.key_ptr.*,
                .usage = types.QuotaUsage.zero,
                .limits = e.value_ptr.*,
            });
        }

        std.mem.sort(ReportRow, out.items, {}, struct {
            fn lt(_: void, a: ReportRow, b: ReportRow) bool {
                return types.QuotaKey.lessThan({}, a.key, b.key);
            }
        }.lt);
        return out.toOwnedSlice(gpa);
    }

    pub fn totalGranted(self: *Qmt, qkey: types.QuotaKey) AppenderGrant {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        return self.totalGrantedLocked(qkey);
    }

    pub const RecountResult = struct {
        rows_written: u64 = 0,
        rows_pruned: u64 = 0,
    };

    /// Replace QMT's committed `quota_usage` map and `TREE_CONTROL` rows from
    /// a ground-truth cluster inode scan (online `quota recount` job). Persists
    /// changed/pruned `TREE_CONTROL` rows before flipping RAM state, clears
    /// `pending_deltas` (whose committed effects are now in the ground-truth
    /// scan), and preserves active `limits`, `grants`, and `ckpt` watermarks.
    pub fn replaceAllUsage(
        self: *Qmt,
        reconciled: *const std.AutoHashMapUnmanaged(types.QuotaKey, types.QuotaUsage),
    ) anyerror!RecountResult {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);

        var writes: std.ArrayList(ControlWrite) = .empty;
        defer writes.deinit(self.gpa);
        var res: RecountResult = .{};

        var rit = reconciled.iterator();
        while (rit.next()) |e| {
            const qk = e.key_ptr.*;
            const u = e.value_ptr.*;
            if (u.isZero()) continue;
            if (self.usage.get(qk)) |cur| {
                if (cur.bytes == u.bytes and cur.inodes == u.inodes) continue;
            }
            try writes.append(self.gpa, .{ .put_usage = .{ .key = qk, .usage = u } });
            res.rows_written += 1;
        }

        var uit = self.usage.iterator();
        while (uit.next()) |e| {
            const qk = e.key_ptr.*;
            const want = reconciled.get(qk) orelse types.QuotaUsage.zero;
            if (!want.isZero()) continue;
            try writes.append(self.gpa, .{ .delete_usage = qk });
            res.rows_pruned += 1;
        }

        // Persist reconciled rows to TREE_CONTROL in bounded batches before updating RAM.
        const BATCH: usize = 128; // bounded TREE_CONTROL commit batch per journal entry
        var off: usize = 0;
        while (off < writes.items.len) {
            const take = @min(writes.items.len - off, BATCH);
            if (self.sink) |s| try s.commit(s.ctx, writes.items[off .. off + take]);
            off += take;
        }

        self.usage.clearRetainingCapacity();
        var rit2 = reconciled.iterator();
        while (rit2.next()) |e| {
            if (!e.value_ptr.isZero()) {
                try self.usage.put(self.gpa, e.key_ptr.*, e.value_ptr.*);
            }
        }
        self.pending_deltas.clearRetainingCapacity();
        self.soft_warned.clearRetainingCapacity();
        var lit = self.limits.keyIterator();
        while (lit.next()) |qk| self.noteSoftOnlyEpisodeLocked(qk.*);
        return res;
    }

    // ---- Internal helpers ----

    fn applyUsageDeltaLocked(
        self: *Qmt,
        qkey: types.QuotaKey,
        dbytes: i64,
        dinodes: i64,
        writes: *std.ArrayList(ControlWrite),
    ) Allocator.Error!void {
        var u = self.usage.get(qkey) orelse types.QuotaUsage.zero;
        u.applySigned(dbytes, dinodes);
        if (u.isZero()) {
            _ = self.usage.remove(qkey);
            try writes.append(self.gpa, .{ .delete_usage = qkey });
        } else {
            try self.usage.put(self.gpa, qkey, u);
            try writes.append(self.gpa, .{ .put_usage = .{ .key = qkey, .usage = u } });
        }
        self.noteSoftOnlyEpisodeLocked(qkey);
    }

    fn noteSoftOnlyEpisodeLocked(self: *Qmt, qkey: types.QuotaKey) void {
        const lim = self.limits.get(qkey) orelse {
            _ = self.soft_warned.remove(qkey);
            return;
        };
        // Hard-limited axes log soft crossings immediately on QSD via acquire;
        // soft-only axes (hard == 0) never re-acquire after loading the rule,
        // so QMT tracks their warning episode on sync/recovery.
        const soft_only_bytes = lim.bytes_soft != 0 and !lim.hasHardBytes();
        const soft_only_inodes = lim.inodes_soft != 0 and !lim.hasHardInodes();
        if (!soft_only_bytes and !soft_only_inodes) {
            _ = self.soft_warned.remove(qkey);
            return;
        }
        const u = self.effectiveUsageLocked(qkey);
        const over_soft = (soft_only_bytes and lim.overSoftBytes(u.bytes)) or
            (soft_only_inodes and lim.overSoftInodes(u.inodes));
        if (over_soft) {
            if (!self.soft_warned.contains(qkey)) {
                self.soft_warned.put(self.gpa, qkey, {}) catch return;
                types.stats.quota_soft_crossings.inc();
                log.warn("quota: {s} id {d} reached soft limit", .{ qkey.qtype.name(), qkey.id });
            }
        } else {
            _ = self.soft_warned.remove(qkey);
        }
    }

    fn collectRecallPeersLocked(self: *const Qmt, qkey: types.QuotaKey, out: *std.ArrayList(u32)) Allocator.Error!void {
        var git = self.grants.iterator();
        while (git.next()) |e| {
            if (e.key_ptr.qkey.qtype == qkey.qtype and e.key_ptr.qkey.id == qkey.id and
                (e.value_ptr.bytes != 0 or e.value_ptr.inodes != 0))
            {
                try appendUnique(out, self.gpa, e.key_ptr.appender_id);
            }
        }
        var pit = self.live_peers.keyIterator();
        while (pit.next()) |pid| {
            try appendUnique(out, self.gpa, pid.*);
        }
    }

    fn runRecallSweep(self: *Qmt, qkey: types.QuotaKey, recall_epoch: u64, peers: []const u32) Allocator.Error!void {
        const seam = self.recall_seam orelse return;
        var replies: std.ArrayList(struct { peer: u32, rep: qsd_mod.RecallReply }) = .empty;
        defer replies.deinit(self.gpa);
        for (peers) |peer| {
            types.stats.quota_recalls_sent.inc();
            if (seam.recall(seam.ctx, peer, qkey, recall_epoch)) |rep| {
                try replies.append(self.gpa, .{ .peer = peer, .rep = rep });
            }
        }
        if (replies.items.len > 0) {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            for (replies.items) |r| {
                try self.foldRecallLocked(r.peer, r.rep);
            }
        }
    }

    fn totalGrantedLocked(self: *const Qmt, qkey: types.QuotaKey) AppenderGrant {
        var tot: AppenderGrant = .{};
        var it = self.grants.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.qkey.qtype == qkey.qtype and e.key_ptr.qkey.id == qkey.id) {
                tot.bytes += e.value_ptr.bytes;
                tot.inodes += e.value_ptr.inodes;
            }
        }
        return tot;
    }

    fn clearKeyGrantsLocked(self: *Qmt, qkey: types.QuotaKey) void {
        var to_remove: std.ArrayList(GrantKey) = .empty;
        defer to_remove.deinit(self.gpa);
        var it = self.grants.keyIterator();
        while (it.next()) |k| {
            if (k.qkey.qtype == qkey.qtype and k.qkey.id == qkey.id) {
                to_remove.append(self.gpa, k.*) catch {};
            }
        }
        for (to_remove.items) |k| _ = self.grants.remove(k);
    }

    fn effectiveUsageLocked(self: *const Qmt, qkey: types.QuotaKey) types.QuotaUsage {
        const base = self.usage.get(qkey) orelse types.QuotaUsage.zero;
        var b: i128 = @intCast(base.bytes);
        var i: i128 = @intCast(base.inodes);
        var it = self.pending_deltas.iterator();
        while (it.next()) |e| {
            if (e.key_ptr.qkey.qtype == qkey.qtype and e.key_ptr.qkey.id == qkey.id) {
                b += e.value_ptr.dbytes;
                i += e.value_ptr.dinodes;
            }
        }
        return .{
            .bytes = if (b > 0) @intCast(b) else 0,
            .inodes = if (i > 0) @intCast(i) else 0,
        };
    }

    fn adjustPendingDeltaLocked(self: *Qmt, qkey: types.QuotaKey, appender_id: u32, dbytes: i64, dinodes: i64) Allocator.Error!void {
        const gk: GrantKey = .{ .qkey = qkey, .appender_id = appender_id };
        const gop = try self.pending_deltas.getOrPut(self.gpa, gk);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.dbytes += dbytes;
        gop.value_ptr.dinodes += dinodes;
        if (gop.value_ptr.dbytes == 0 and gop.value_ptr.dinodes == 0) {
            _ = self.pending_deltas.remove(gk);
        }
    }

    fn revokeAppenderGrantsLocked(self: *Qmt, appender_id: u32) void {
        var to_remove: std.ArrayList(GrantKey) = .empty;
        defer to_remove.deinit(self.gpa);
        var it = self.grants.keyIterator();
        while (it.next()) |k| {
            if (k.appender_id == appender_id) {
                to_remove.append(self.gpa, k.*) catch {};
            }
        }
        for (to_remove.items) |k| _ = self.grants.remove(k);

        to_remove.clearRetainingCapacity();
        var pit = self.pending_deltas.keyIterator();
        while (pit.next()) |k| {
            if (k.appender_id == appender_id) {
                to_remove.append(self.gpa, k.*) catch {};
            }
        }
        for (to_remove.items) |k| _ = self.pending_deltas.remove(k);
    }

    fn commitControl(self: *Qmt, writes: []const ControlWrite) QmtError!void {
        const s = self.sink orelse return;
        s.commit(s.ctx, writes) catch return error.ControlCommitFailed;
    }

    /// Update `self.grants[(qkey, appender_id)]` preserving grant conservation
    /// `next = cur - grant_delta - returned_unused`. Inserts a new grant entry
    /// when a peer with `cur == 0` retains a negative delete delta locally
    /// (proven required by `GrantRecallModel` weakening `qmt_upsert_grant_on_neg`).
    fn updateAppenderGrantLocked(
        self: *Qmt,
        qkey: types.QuotaKey,
        appender_id: u32,
        grant_dbytes: i64,
        grant_dinodes: i64,
        returned_bytes: u64,
        returned_inodes: u64,
    ) Allocator.Error!void {
        const gk: GrantKey = .{ .qkey = qkey, .appender_id = appender_id };
        const lim = self.limits.get(qkey) orelse {
            _ = self.grants.remove(gk);
            return;
        };
        const cur = self.grants.get(gk) orelse AppenderGrant{};
        const next_b = if (lim.hasHardBytes()) adjustGrant(cur.bytes, grant_dbytes, returned_bytes) else 0;
        const next_i = if (lim.hasHardInodes()) adjustGrant(cur.inodes, grant_dinodes, returned_inodes) else 0;
        if (next_b == 0 and next_i == 0) {
            _ = self.grants.remove(gk);
        } else {
            try self.grants.put(self.gpa, gk, .{ .bytes = next_b, .inodes = next_i });
        }
    }

    fn adjustGrant(cur: u64, grant_delta: i64, returned_unused: u64) u64 {
        // Conservation: next = cur - grant_delta - returned_unused (saturating at 0).
        var v: i128 = @as(i128, cur) - @as(i128, grant_delta) - @as(i128, returned_unused);
        if (v < 0) v = 0;
        return @intCast(v);
    }

    fn appendUnique(list: *std.ArrayList(u32), gpa: Allocator, v: u32) Allocator.Error!void {
        for (list.items) |x| if (x == v) return;
        try list.append(gpa, v);
    }

    /// Encode a `ControlWrite` into a `(ControlKey, value_slice)` for `TREE_CONTROL`.
    /// Callers pass a stack scratch buffer (`[CONTROL_VAL_MAX_LEN]u8`).
    pub const EncodedControlWrite = union(enum) {
        put: struct { key: control.ControlKey, val_len: usize },
        delete: control.ControlKey,
    };

    pub const CONTROL_VAL_MAX_LEN: usize = 64; // max encoded control record (QuotaConfigRecord = 40 B)

    pub fn encodeControlWrite(w: ControlWrite, val_buf: *[CONTROL_VAL_MAX_LEN]u8) EncodedControlWrite {
        switch (w) {
            .put_config => |cfg| {
                const enc = (control.QuotaConfigRecord{
                    .enforced_mask = cfg.enforced_mask,
                    .statfs_project = cfg.statfs_project,
                    .config_gen = cfg.config_gen,
                    .grant_unit_bytes = cfg.grant_unit_bytes,
                    .grant_unit_inodes = cfg.grant_unit_inodes,
                    .sync_interval_ms = cfg.sync_interval_ms,
                }).encode();
                @memcpy(val_buf[0..enc.len], &enc);
                return .{ .put = .{ .key = control.quotaConfigKey(), .val_len = enc.len } };
            },
            .put_limit => |pl| {
                const enc = (control.QuotaLimitRecord{
                    .bytes_soft = pl.limits.bytes_soft,
                    .bytes_hard = pl.limits.bytes_hard,
                    .inodes_soft = pl.limits.inodes_soft,
                    .inodes_hard = pl.limits.inodes_hard,
                }).encode();
                @memcpy(val_buf[0..enc.len], &enc);
                return .{ .put = .{ .key = control.quotaLimitKey(@backingInt(pl.key.qtype), pl.key.id), .val_len = enc.len } };
            },
            .delete_limit => |qk| return .{ .delete = control.quotaLimitKey(@backingInt(qk.qtype), qk.id) },
            .put_usage => |pu| {
                const enc = (control.QuotaUsageRecord{
                    .bytes_used = pu.usage.bytes,
                    .inodes_used = pu.usage.inodes,
                }).encode();
                @memcpy(val_buf[0..enc.len], &enc);
                return .{ .put = .{ .key = control.quotaUsageKey(@backingInt(pu.key.qtype), pu.key.id), .val_len = enc.len } };
            },
            .delete_usage => |qk| return .{ .delete = control.quotaUsageKey(@backingInt(qk.qtype), qk.id) },
            .put_ckpt => |pc| {
                const enc = (control.QuotaCkptRecord{
                    .last_seq = pc.last_seq,
                }).encode();
                @memcpy(val_buf[0..enc.len], &enc);
                return .{ .put = .{ .key = control.quotaCkptKey(pc.appender_id, pc.vol_idx), .val_len = enc.len } };
            },
            .delete_ckpt => |dc| return .{ .delete = control.quotaCkptKey(dc.appender_id, dc.vol_idx) },
        }
    }
};

// ---------------------------------------------------------------------------
// Integration tests (multi-QSD + QMT + Recall + True Delete + Idempotent Sync + Crash Recovery).
// ---------------------------------------------------------------------------

const testing = std.testing;

test "QMT + 2 QSDs: strict 0-overage, cross-node delete + on-demand recall with zero delay, true deletion, and zero-usage pruning" {
    const gpa = testing.allocator;
    const io = testing.io;
    const bs: u64 = 4 * 1024 * 1024;

    const Harness = struct {
        qmt: Qmt,
        qsds: [2]qsd_mod.Qsd,
        deleted_limit_keys: usize = 0,
        deleted_usage_keys: usize = 0,
        corpse_pending_0: u64 = 0,

        fn commit(ctx: *anyopaque, writes: []const ControlWrite) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (writes) |w| switch (w) {
                .delete_limit => self.deleted_limit_keys += 1,
                .delete_usage => self.deleted_usage_keys += 1,
                else => {},
            };
        }

        fn recall(ctx: *anyopaque, peer: u32, qk: types.QuotaKey, epoch: u64) ?qsd_mod.RecallReply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (peer >= self.qsds.len) return null;
            return self.qsds[peer].handleRecall(qk, epoch);
        }

        fn acquire0(ctx: *anyopaque, qk: types.QuotaKey, min_b: u64, min_i: u64, deltas: qsd_mod.CellDeltas) anyerror!qsd_mod.AcquireReply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.qmt.acquireWithDeltas(0, qk, min_b, min_i, deltas);
        }

        fn acquire1(ctx: *anyopaque, qk: types.QuotaKey, min_b: u64, min_i: u64, deltas: qsd_mod.CellDeltas) anyerror!qsd_mod.AcquireReply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.qmt.acquireWithDeltas(1, qk, min_b, min_i, deltas);
        }

        fn kick0(ctx: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.corpse_pending_0 == 0) return 0;
            const freed = self.corpse_pending_0;
            self.corpse_pending_0 = 0;
            self.qsds[0].credit(.{ .uid = 1000, .gid = 100, .projid = 42 }, freed, 1, null) catch unreachable;
            return 1;
        }
    };

    var h: Harness = .{
        .qmt = Qmt.init(gpa, io, bs),
        .qsds = .{ qsd_mod.Qsd.init(gpa, io, 0), qsd_mod.Qsd.init(gpa, io, 1) },
    };
    defer {
        h.qsds[0].deinit();
        h.qsds[1].deinit();
        h.qmt.deinit();
    }
    h.qmt.bindControlSink(.{ .ctx = &h, .commit = Harness.commit });
    h.qmt.bindPeerRecall(.{ .ctx = &h, .recall = Harness.recall });
    h.qsds[0].bindAcquire(.{ .ctx = &h, .acquire = Harness.acquire0 });
    h.qsds[1].bindAcquire(.{ .ctx = &h, .acquire = Harness.acquire1 });
    h.qsds[0].bindCorpseKick(.{ .ctx = &h, .kick = Harness.kick0 });

    // Enable project enforcement & set hard limit = 8 MiB on project 42.
    var cfg = types.QuotaConfig.defaultFor(bs);
    cfg.enforced_mask = types.ENFORCE_PROJECT;
    cfg = try h.qmt.setConfig(cfg);
    _ = try h.qmt.setLimit(types.QuotaKey.project(42), .{ .bytes_soft = 4 * 1024 * 1024, .bytes_hard = 8 * 1024 * 1024 });
    cfg = h.qmt.getConfig();
    h.qsds[0].applyConfig(cfg);
    h.qsds[1].applyConfig(cfg);

    const tr: types.QuotaTriplet = .{ .uid = 1000, .gid = 100, .projid = 42 };

    // QSD 0 allocates and commits the full 8 MiB!
    var r0 = try h.qsds[0].reserve(tr, 1000, 8 * 1024 * 1024, 1);
    try r0.commit(8 * 1024 * 1024, 1, null);

    // QSD 1 asks for 4 MiB -> QMT runs recall on QSD 0 (0 free) -> EDQUOT!
    try testing.expectError(error.QuotaExceededProject, h.qsds[1].reserve(tr, 1000, 4 * 1024 * 1024, 1));
    try testing.expectEqual(@as(u64, 8 * 1024 * 1024), h.qmt.getUsage(types.QuotaKey.project(42)).bytes);

    // Now the 8 MiB file on QSD 0 is unlinked into a pending corpse (not yet destroyed).
    // QSD 1 immediately asks for 8 MiB -> QMT recalls QSD 0 -> QSD 0's valve kicks the corpse ->
    // QSD 0 returns 8 MiB -> QSD 1 succeeds IMMEDIATELY with ZERO delay and ZERO overage!
    h.corpse_pending_0 = 8 * 1024 * 1024;
    var r1 = try h.qsds[1].reserve(tr, 1000, 8 * 1024 * 1024, 1);
    try r1.commit(8 * 1024 * 1024, 1, null);
    try testing.expectEqual(@as(u64, 0), h.corpse_pending_0);

    // Sync QSD 1's +8 MiB durably to TREE_CONTROL, then delete & sync -> zero-usage row is pruned!
    {
        const items_add = try h.qsds[1].drainSyncItems(gpa);
        defer gpa.free(items_add);
        try testing.expectEqual(SyncVerdict.applied, try h.qmt.applySync(1, 0, 99, items_add));
        try testing.expectEqual(@as(u64, 8 * 1024 * 1024), h.qmt.getUsage(types.QuotaKey.project(42)).bytes);
    }
    try h.qsds[1].credit(tr, 8 * 1024 * 1024, 1, null);
    const items = try h.qsds[1].drainSyncItems(gpa);
    defer gpa.free(items);
    try testing.expectEqual(SyncVerdict.applied, try h.qmt.applySync(1, 0, 100, items));
    // Re-sending the exact same safe_seq 100 is idempotent (.already_applied)!
    try testing.expectEqual(SyncVerdict.already_applied, try h.qmt.applySync(1, 0, 100, items));
    try testing.expectEqual(types.QuotaUsage.zero, h.qmt.getUsage(types.QuotaKey.project(42)));
    try testing.expect(h.deleted_usage_keys >= 1);

    // True deletion: physically removes quota_limit and clears grants (never leaves 0/0/0/0 ghost).
    try testing.expect(try h.qmt.deleteLimit(types.QuotaKey.project(42)));
    try testing.expectEqual(@as(?types.QuotaLimits, null), h.qmt.getLimit(types.QuotaKey.project(42)));
    try testing.expectEqual(@as(usize, 1), h.deleted_limit_keys);
    // Setting all 4 limits to 0 also physically deletes!
    _ = try h.qmt.setLimit(types.QuotaKey.user(1000), .{ .bytes_hard = 4096 });
    _ = try h.qmt.setLimit(types.QuotaKey.user(1000), types.QuotaLimits.zero);
    try testing.expectEqual(@as(?types.QuotaLimits, null), h.qmt.getLimit(types.QuotaKey.user(1000)));
    try testing.expectEqual(@as(usize, 2), h.deleted_limit_keys);
}

test "QMT dead-appender recovery folds kind-10 replay strictly above ckpt and revokes dead grants" {
    const gpa = testing.allocator;
    var qmt = Qmt.init(gpa, testing.io, 4 * 1024 * 1024);
    defer qmt.deinit();

    const pk = types.QuotaKey.project(9);
    _ = try qmt.setLimit(pk, .{ .bytes_hard = 16 * 1024 * 1024 });
    // Appender 3 acquires 8 MiB, syncs seq 50 (4 MiB used).
    _ = try qmt.acquire(3, pk, 4 * 1024 * 1024, 0);
    const sync_items = [_]qsd_mod.SyncItem{.{ .qkey = pk, .grant_dbytes = 4 * 1024 * 1024 }};
    try testing.expectEqual(SyncVerdict.applied, try qmt.applySync(3, 0, 50, &sync_items));
    try testing.expect(qmt.totalGranted(pk).bytes > 0);

    // Appender 3 crashes after journaling seq 51 (+4 MiB) before syncing.
    var fold: delta_codec.DeltaFold = .{};
    defer fold.deinit(gpa);
    const k50 = delta_codec.encodeKey(3, 1);
    const k51 = delta_codec.encodeKey(3, 2);
    const b = types.QuotaDeltaBatch.forTriplet(.{ .uid = 1000, .gid = 100, .projid = 9 }, 4 * 1024 * 1024, 1);
    const enc = delta_codec.encodeBatch(&b);
    const ckpt = qmt.getCkpt(3, 0);
    try fold.applyFrame(gpa, 50, ckpt, &k50, enc.slice()); // <= 50 -> skipped!
    try fold.applyFrame(gpa, 51, ckpt, &k51, enc.slice()); // > 50 -> applied!

    try qmt.recoverDeadAppender(3, 0, &fold);
    try testing.expectEqual(@as(u64, 8 * 1024 * 1024), qmt.getUsage(pk).bytes);
    try testing.expectEqual(@as(u64, 1), qmt.getUsage(pk).inodes);
    try testing.expectEqual(@as(u64, 51), qmt.getCkpt(3, 0));
    try testing.expectEqual(@as(u64, 0), qmt.totalGranted(pk).bytes); // dead grants revoked!
}

test "QMT replaceAllUsage reconciles usage, prunes vanished keys, clears pending_deltas, and preserves limits" {
    const gpa = testing.allocator;
    const Spy = struct {
        puts: usize = 0,
        deletes: usize = 0,
        fn commit(ctx: *anyopaque, writes: []const ControlWrite) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            for (writes) |w| switch (w) {
                .put_usage => self.puts += 1,
                .delete_usage => self.deletes += 1,
                else => {},
            };
        }
    };
    var spy: Spy = .{};
    var qmt = Qmt.init(gpa, testing.io, 4 * 1024 * 1024);
    defer qmt.deinit();
    qmt.sink = .{ .ctx = &spy, .commit = &Spy.commit };

    const p1 = types.QuotaKey.project(1);
    const p2 = types.QuotaKey.project(2);
    const p3 = types.QuotaKey.project(3);
    _ = try qmt.setLimit(p1, .{ .bytes_hard = 16 * 1024 * 1024 });
    try qmt.loadUsage(p1, .{ .bytes = 9999, .inodes = 77 });
    try qmt.loadUsage(p2, .{ .bytes = 4096, .inodes = 1 });

    var truth = std.AutoHashMapUnmanaged(types.QuotaKey, types.QuotaUsage).empty;
    defer truth.deinit(gpa);
    try truth.put(gpa, p1, .{ .bytes = 8192, .inodes = 2 });
    try truth.put(gpa, p3, .{ .bytes = 4096, .inodes = 1 });

    const res = try qmt.replaceAllUsage(&truth);
    try testing.expectEqual(@as(u64, 2), res.rows_written);
    try testing.expectEqual(@as(u64, 1), res.rows_pruned);
    try testing.expectEqual(types.QuotaUsage{ .bytes = 8192, .inodes = 2 }, qmt.getUsage(p1));
    try testing.expectEqual(types.QuotaUsage.zero, qmt.getUsage(p2));
    try testing.expectEqual(types.QuotaUsage{ .bytes = 4096, .inodes = 1 }, qmt.getUsage(p3));
    try testing.expect(qmt.getLimit(p1) != null);
    try testing.expectEqual(@as(usize, 2), spy.puts);
    try testing.expectEqual(@as(usize, 1), spy.deletes);
}

test "QMT soft-only limit (hard == 0) fires soft crossing once per episode on applySync and resets when cleared" {
    const gpa = testing.allocator;
    var qmt = Qmt.init(gpa, testing.io, 4 * 1024 * 1024);
    defer qmt.deinit();

    const uk = types.QuotaKey.user(2000);
    _ = try qmt.setLimit(uk, .{ .bytes_soft = 8192, .bytes_hard = 0 });

    const before = types.stats.quota_soft_crossings.load();
    // Below soft (4 KiB): no crossing.
    const s1 = [_]qsd_mod.SyncItem{.{ .qkey = uk, .bypass_dbytes = 4096 }};
    try testing.expectEqual(SyncVerdict.applied, try qmt.applySync(1, 0, 1, &s1));
    try testing.expectEqual(before, types.stats.quota_soft_crossings.load());

    // Crosses soft (4 KiB -> 12 KiB): fires once!
    const s2 = [_]qsd_mod.SyncItem{.{ .qkey = uk, .bypass_dbytes = 8192 }};
    try testing.expectEqual(SyncVerdict.applied, try qmt.applySync(1, 0, 2, &s2));
    try testing.expectEqual(before + 1, types.stats.quota_soft_crossings.load());

    // Staying over soft (12 KiB -> 16 KiB): does NOT re-fire!
    const s3 = [_]qsd_mod.SyncItem{.{ .qkey = uk, .bypass_dbytes = 4096 }};
    try testing.expectEqual(SyncVerdict.applied, try qmt.applySync(1, 0, 3, &s3));
    try testing.expectEqual(before + 1, types.stats.quota_soft_crossings.load());

    // Drops below soft (16 KiB -> 4 KiB), then crosses again (4 KiB -> 12 KiB): fires a second episode!
    const s4 = [_]qsd_mod.SyncItem{.{ .qkey = uk, .bypass_dbytes = -12288 }};
    try testing.expectEqual(SyncVerdict.applied, try qmt.applySync(1, 0, 4, &s4));
    try testing.expectEqual(before + 1, types.stats.quota_soft_crossings.load());

    const s5 = [_]qsd_mod.SyncItem{.{ .qkey = uk, .bypass_dbytes = 8192 }};
    try testing.expectEqual(SyncVerdict.applied, try qmt.applySync(1, 0, 5, &s5));
    try testing.expectEqual(before + 2, types.stats.quota_soft_crossings.load());
}
