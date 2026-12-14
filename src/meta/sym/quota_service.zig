//! Distributed Quota Wire Service & Mount Plane (`Block.quota = 0x08xx` + `admin_quota = 0x0708`).
//!
//! Runs on EVERY writable mount (manager and joiner):
//! - Owns the mount's local `Qsd` (grant table, Local Quota Valve, lock-free fast path)
//!   and per-metadata-volume `QuotaSyncTracker`s armed onto each volume's `Conveyor`.
//! - On Volume 0's manager (`is_vol0_manager == true`): also owns the authoritative
//!   `Qmt`, seeded from Volume 0 `TREE_CONTROL` + replayed kind-10 journal deltas,
//!   bound to `TREE_CONTROL` atomic commits and peer TCP `quota_recall`.
//! - Registers `quota_recall` (`0x0803`) and `admin_quota` (`0x0708`) on every writable
//!   mount (`admin_quota` proxies transparently to Volume 0's manager on joiners),
//!   plus `quota_acquire` / `quota_return` / `quota_sync` / `quota_config_get` /
//!   `quota_usage_get` on Volume 0's manager.
//!
//! Portable over `wire/service.zig` + `Host` seams so the full multi-node wire
//! protocol is unit-tested over `wire/loopback.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const clock = @import("../../core/clock.zig");
const errors = @import("../../core/errors.zig");
const log = @import("../../core/log.zig");
const service = @import("../../wire/service.zig");
const verbs = @import("../../wire/verbs.zig");
const cr = @import("control_records.zig");
const quota = @import("../quota/quota.zig");
const types = quota.types;
const delta_codec = quota.delta_codec;
const frames = quota.frames;
const qsd_mod = quota.qsd;
const qmt_mod = quota.qmt;

pub const ProjectStatfs = struct {
    bytes_used: u64,
    bytes_hard: u64,
    inodes_used: u64,
    inodes_hard: u64,
};

pub const DeadQuotaFrame = struct {
    seq: u64,
    key: []const u8,
    value: []const u8,
};

/// One `TREE_CONTROL` put/delete mutation emitted by QMT.
pub const ControlOp = union(enum) {
    put: struct { key: []const u8, value: []const u8 },
    delete: []const u8,
};

/// Status snapshot of an online `quota_recount` job on Volume 0's manager.
pub const RecountJobStatus = struct {
    state: u8,
    tasks_done: u64,
    error_class: u8,
};

/// Optional seam for submitting and querying an online `quota recount` job (Phase 4).
pub const RecountSeam = struct {
    ctx: *anyopaque,
    submit: *const fn (ctx: *anyopaque) errors.Error!u64,
    status: ?*const fn (ctx: *anyopaque, job_id: u64) ?RecountJobStatus = null,
};

/// Host seams bridging `QuotaPlane` to the mount's `WirePlane` / `MetaSet` (or loopback tests).
pub const Host = struct {
    ctx: *anyopaque,
    /// Commit a batch of `TREE_CONTROL` ops atomically on Volume 0 (manager only).
    commitControl: ?*const fn (ctx: *anyopaque, ops: []const ControlOp) anyerror!void = null,
    /// Send a typed wire call to Volume 0's manager (joiner only).
    callManager: ?*const fn (ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply = null,
    /// Send a typed wire call to a peer mount by `appender_id` (manager only, for `quota_recall`).
    callPeer: ?*const fn (ctx: *anyopaque, appender_id: u32, req: verbs.Request) errors.Error!verbs.Reply = null,
};

pub const QuotaPlane = struct {
    gpa: Allocator,
    io: Io,
    appender_id: u32,
    block_size: u64,
    is_vol0_manager: bool,
    host: Host,

    qsd: qsd_mod.Qsd,
    trackers: []qsd_mod.QuotaSyncTracker,
    qmt: ?qmt_mod.Qmt = null,
    recount_seam: ?RecountSeam = null,

    /// Monotonic timestamp (ns) of the last periodic `QuotaSync`.
    last_sync_ns: std.atomic.Value(u64) = .init(0),
    /// Current `sync_interval_ms` cached for `tick()`.
    sync_interval_ms: std.atomic.Value(u32) = .init(types.DEFAULT_SYNC_INTERVAL_MS),

    const mgr_verbs = .{
        .quota_acquire,
        .quota_return,
        .quota_sync,
        .quota_config_get,
        .quota_usage_get,
    };
    const common_verbs = .{
        .quota_recall,
        .admin_quota,
    };

    pub fn create(
        gpa: Allocator,
        io: Io,
        appender_id: u32,
        block_size: u64,
        vol_count: usize,
        is_vol0_manager: bool,
        host: Host,
    ) Allocator.Error!*QuotaPlane {
        const self = try gpa.create(QuotaPlane);
        errdefer gpa.destroy(self);

        const trackers = try gpa.alloc(qsd_mod.QuotaSyncTracker, @max(vol_count, 1));
        errdefer gpa.free(trackers);
        for (trackers) |*tr| tr.* = qsd_mod.QuotaSyncTracker.init(gpa);

        self.* = .{
            .gpa = gpa,
            .io = io,
            .appender_id = appender_id,
            .block_size = block_size,
            .is_vol0_manager = is_vol0_manager,
            .host = host,
            .qsd = qsd_mod.Qsd.init(gpa, io, appender_id),
            .trackers = trackers,
            .qmt = if (is_vol0_manager) qmt_mod.Qmt.init(gpa, io, block_size) else null,
        };
        self.qsd.bindAcquire(.{ .ctx = self, .acquire = &acquireSeamFn });
        if (self.qmt) |*m| {
            m.bindControlSink(.{ .ctx = self, .commit = &controlCommitFn });
            m.bindPeerRecall(.{ .ctx = self, .recall = &peerRecallFn });
            m.notePeerLive(appender_id) catch {};
        }
        return self;
    }

    pub fn destroy(self: *QuotaPlane) void {
        if (self.qmt) |*m| m.deinit();
        for (self.trackers) |*tr| tr.deinit();
        self.gpa.free(self.trackers);
        self.qsd.deinit();
        self.gpa.destroy(self);
    }

    pub fn bindCorpseKick(self: *QuotaPlane, seam: qsd_mod.CorpseKickSeam) void {
        self.qsd.bindCorpseKick(seam);
    }

    pub fn bindRecount(self: *QuotaPlane, seam: ?RecountSeam) void {
        self.recount_seam = seam;
    }

    /// Apply ground-truth reconciled usage totals from an online `quota_recount`
    /// job to the Volume 0 manager's QMT + `TREE_CONTROL`.
    pub fn applyRecountTotals(
        self: *QuotaPlane,
        reconciled: *const std.AutoHashMapUnmanaged(types.QuotaKey, types.QuotaUsage),
    ) anyerror!qmt_mod.Qmt.RecountResult {
        const m = &(self.qmt orelse return error.NotManager);
        self.syncNow();
        return m.replaceAllUsage(reconciled);
    }

    /// Apply initial `QuotaConfig` loaded on Volume 0 manager to both `qmt` and local `qsd`.
    pub fn applyLoadedConfig(self: *QuotaPlane, cfg: types.QuotaConfig) void {
        if (self.qmt) |*m| m.loadConfig(cfg);
        self.qsd.applyConfigFields(cfg.enforced_mask, cfg.statfs_project, cfg.config_gen);
        self.sync_interval_ms.store(@max(cfg.sync_interval_ms, types.MIN_SYNC_INTERVAL_MS), .release);
    }

    /// Fold kind-10 journal frames retained from a volume's mount replay strictly
    /// above `quota_ckpt[appender_id, vol_idx]` (called once on Volume 0 manager bring-up).
    pub fn foldReplayedFrames(self: *QuotaPlane, appender_id: u32, vol_idx: u16, replayed: []const DeadQuotaFrame) !void {
        const m = &(self.qmt orelse return);
        if (replayed.len == 0) return;
        const ckpt = m.getCkpt(appender_id, vol_idx);
        var fold: delta_codec.DeltaFold = .{};
        defer fold.deinit(self.gpa);
        for (replayed) |f| {
            fold.applyFrame(self.gpa, f.seq, ckpt, f.key, f.value) catch |e| switch (e) {
                error.Corrupt => {
                    log.warn("quota: skipping corrupt kind-10 replay frame seq={d} on vol {d}", .{ f.seq, vol_idx });
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
        }
        if (fold.frames_applied == 0) return;
        try m.recoverDeadAppender(appender_id, vol_idx, &fold);
        // If this is the manager's own mount replay, keep self marked live.
        if (appender_id == self.appender_id) {
            try m.notePeerLive(self.appender_id);
        }
        log.info("quota: folded {d} replayed kind-10 delta frame(s) for appender {d} vol {d} (ckpt -> {d})", .{ fold.frames_applied, appender_id, vol_idx, fold.highest_seq });
    }

    /// Recover a dead peer appender's kind-10 journal frames on `vol_idx` and revoke its grants.
    pub fn recoverDeadAppender(self: *QuotaPlane, appender_id: u32, vol_idx: u16, replayed: []const DeadQuotaFrame) void {
        const m = &(self.qmt orelse return);
        const ckpt = m.getCkpt(appender_id, vol_idx);
        var fold: delta_codec.DeltaFold = .{};
        defer fold.deinit(self.gpa);
        for (replayed) |f| {
            fold.applyFrame(self.gpa, f.seq, ckpt, f.key, f.value) catch continue;
        }
        m.recoverDeadAppender(appender_id, vol_idx, &fold) catch |e| {
            log.warn("quota: dead-appender {d} vol {d} recovery fold failed ({s})", .{ appender_id, vol_idx, @errorName(e) });
            return;
        };
        if (fold.frames_applied > 0) {
            log.info("quota: recovered {d} kind-10 delta(s) from dead appender {d} vol {d} (ckpt -> {d})", .{ fold.frames_applied, appender_id, vol_idx, fold.highest_seq });
        }
    }

    /// Register wire verbs on the mount's ONE `service.Service`.
    pub fn register(self: *QuotaPlane, svc: *service.Service) void {
        const h: service.Handler = .{ .ctx = self, .serve = &serve };
        inline for (common_verbs) |v| svc.register(v, h);
        if (self.is_vol0_manager) {
            inline for (mgr_verbs) |v| svc.register(v, h);
        }
    }

    pub fn unregister(self: *QuotaPlane, svc: *service.Service) void {
        inline for (common_verbs) |v| svc.unregister(v);
        if (self.is_vol0_manager) {
            inline for (mgr_verbs) |v| svc.unregister(v);
        }
    }

    /// Joiner bring-up / manager failover re-sync: pull `QuotaConfig` from Volume 0
    /// manager and adopt any live local unused grants at the (new) manager.
    pub fn pullConfigAndAdopt(self: *QuotaPlane) void {
        if (self.is_vol0_manager) {
            if (self.qmt) |*m| {
                const cfg = m.getConfig();
                self.qsd.applyConfigFields(cfg.enforced_mask, cfg.statfs_project, cfg.config_gen);
                self.sync_interval_ms.store(@max(cfg.sync_interval_ms, types.MIN_SYNC_INTERVAL_MS), .release);
            }
            return;
        }
        const callMgr = self.host.callManager orelse return;
        const snaps = self.qsd.snapshotGrants(self.gpa) catch return;
        defer self.gpa.free(snaps);

        var offset: usize = 0;
        while (true) {
            const rem = snaps.len - offset;
            const take = @min(rem, frames.QUOTA_BATCH_MAX);
            var wire_buf: [frames.QUOTA_BATCH_MAX]frames.QuotaAdoptItemWire = undefined;
            for (snaps[offset .. offset + take], wire_buf[0..take]) |s, *w| {
                w.* = .{
                    .qtype = @backingInt(s.qkey.qtype),
                    .reserved = @splat(0),
                    .id = s.qkey.id,
                    .bytes_avail = s.bytes_avail,
                    .inodes_avail = s.inodes_avail,
                };
            }
            const rep = callMgr(self.host.ctx, .{ .quota_config_get = .{
                .head = .{ .appender_id = self.appender_id, .adopt_count = @intCast(take) },
                .adopt = wire_buf[0..take],
            } }) catch |e| {
                log.warn("quota: quota_config_get failed ({s})", .{@errorName(e)});
                return;
            };
            const c = rep.quota_config_get;
            self.qsd.applyConfigFields(c.enforced_mask, c.statfs_project != 0, c.config_gen);
            self.sync_interval_ms.store(@max(c.sync_interval_ms, types.MIN_SYNC_INTERVAL_MS), .release);
            offset += take;
            if (offset >= snaps.len) break;
        }
    }

    /// Update appender id after a joiner re-joins in place and re-sync config/grants.
    pub fn onRejoin(self: *QuotaPlane, new_appender_id: u32) void {
        self.appender_id = new_appender_id;
        self.qsd.appender_id = new_appender_id;
        for (self.trackers) |*tr| tr.reset();
        self.pullConfigAndAdopt();
        self.syncNow();
    }

    /// Periodic tick called from `WirePlane.tick()` (runs `QuotaSync` when interval elapsed).
    pub fn tick(self: *QuotaPlane) void {
        if (!self.qsd.anyEnforced()) return;
        const now = clock.monotonicNs();
        const interval_ns: u64 = @as(u64, self.sync_interval_ms.load(.acquire)) * std.time.ns_per_ms;
        const last = self.last_sync_ns.load(.acquire);
        if (last != 0 and now -| last < interval_ns) return;
        self.last_sync_ns.store(now, .release);
        self.syncNow();
    }

    /// Clean unmount flush: sync all committed kind-10 deltas to QMT (advancing
    /// `quota_ckpt`) and return all unused local grants via `QuotaReturn`.
    pub fn flushAndReturnAll(self: *QuotaPlane) void {
        self.syncNow();
        const replies = self.qsd.drainAllGrants(self.gpa) catch return;
        defer self.gpa.free(replies);
        if (replies.len == 0) return;

        if (self.is_vol0_manager) {
            if (self.qmt) |*m| m.applyReturn(self.appender_id, replies) catch {};
            return;
        }
        const callMgr = self.host.callManager orelse return;
        var offset: usize = 0;
        while (offset < replies.len) {
            const take = @min(replies.len - offset, frames.QUOTA_BATCH_MAX);
            var wire_buf: [frames.QUOTA_BATCH_MAX]frames.QuotaReturnItemWire = undefined;
            for (replies[offset .. offset + take], wire_buf[0..take]) |r, *w| {
                w.* = .{
                    .qtype = @backingInt(r.qkey.qtype),
                    .reserved = @splat(0),
                    .id = r.qkey.id,
                    .returned_bytes = r.returned_bytes,
                    .returned_inodes = r.returned_inodes,
                    .grant_dbytes = r.grant_dbytes,
                    .grant_dinodes = r.grant_dinodes,
                    .bypass_dbytes = r.bypass_dbytes,
                    .bypass_dinodes = r.bypass_dinodes,
                };
            }
            _ = callMgr(self.host.ctx, .{ .quota_return = .{
                .head = .{ .appender_id = self.appender_id, .count = @intCast(take) },
                .items = wire_buf[0..take],
            } }) catch {};
            offset += take;
        }
    }

    /// Synchronously flush all ready contiguous journal deltas + local grant deltas to QMT.
    pub fn syncNow(self: *QuotaPlane) void {
        const grant_items = self.qsd.drainSyncItems(self.gpa) catch return;
        defer self.gpa.free(grant_items);
        var grant_attached = false;

        for (self.trackers, 0..) |*tr, vi| {
            const snap = tr.takeSnapshot(self.io) catch continue;
            defer self.gpa.free(snap.items);
            const has_journal = snap.items.len != 0 or snap.safe_seq != 0;
            const attach_here = !grant_attached and (has_journal or vi + 1 == self.trackers.len);
            if (!has_journal and !(attach_here and grant_items.len != 0)) continue;

            var merged = std.AutoHashMapUnmanaged(types.QuotaKey, qsd_mod.SyncItem).empty;
            defer merged.deinit(self.gpa);

            for (snap.items) |ji| {
                const gop = merged.getOrPut(self.gpa, ji.key) catch continue;
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .qkey = ji.key, .has_journal_split = true };
                }
                gop.value_ptr.journal_dbytes += ji.dbytes;
                gop.value_ptr.journal_dinodes += ji.dinodes;
            }
            if (attach_here) {
                grant_attached = true;
                for (grant_items) |gi| {
                    const gop = merged.getOrPut(self.gpa, gi.qkey) catch continue;
                    if (!gop.found_existing) {
                        gop.value_ptr.* = .{ .qkey = gi.qkey, .has_journal_split = true };
                    }
                    gop.value_ptr.grant_dbytes += gi.grant_dbytes;
                    gop.value_ptr.grant_dinodes += gi.grant_dinodes;
                    gop.value_ptr.bypass_dbytes += gi.bypass_dbytes;
                    gop.value_ptr.bypass_dinodes += gi.bypass_dinodes;
                }
            }

            var items_list: std.ArrayList(qsd_mod.SyncItem) = .empty;
            defer items_list.deinit(self.gpa);
            var it = merged.valueIterator();
            while (it.next()) |v| items_list.append(self.gpa, v.*) catch {};

            if (items_list.items.len == 0 and snap.safe_seq == 0) continue;
            self.sendSync(@intCast(vi), snap.safe_seq, items_list.items);
        }
    }

    fn sendSync(self: *QuotaPlane, vol_idx: u16, safe_seq: u64, items: []const qsd_mod.SyncItem) void {
        if (self.is_vol0_manager) {
            const m = &(self.qmt orelse return);
            _ = m.applySync(self.appender_id, vol_idx, safe_seq, items) catch |e| {
                log.warn("quota: local applySync vol {d} failed ({s})", .{ vol_idx, @errorName(e) });
                return;
            };
            const cfg = m.getConfig();
            self.qsd.applyConfigFields(cfg.enforced_mask, cfg.statfs_project, cfg.config_gen);
            return;
        }
        const callMgr = self.host.callManager orelse return;
        // Chunk if needed; only the final chunk advances `safe_seq` so partial failure never skips deltas.
        var offset: usize = 0;
        while (true) {
            const rem = items.len - offset;
            const take = @min(rem, frames.QUOTA_BATCH_MAX);
            const is_last = (offset + take >= items.len);
            var wire_buf: [frames.QUOTA_BATCH_MAX]frames.QuotaSyncItemWire = undefined;
            for (items[offset .. offset + take], wire_buf[0..take]) |s, *w| {
                w.* = .{
                    .qtype = @backingInt(s.qkey.qtype),
                    .reserved = @splat(0),
                    .id = s.qkey.id,
                    .journal_dbytes = s.durableBytes(),
                    .journal_dinodes = s.durableInodes(),
                    .grant_dbytes = s.grant_dbytes,
                    .grant_dinodes = s.grant_dinodes,
                    .bypass_dbytes = s.bypass_dbytes,
                    .bypass_dinodes = s.bypass_dinodes,
                };
            }
            const rep = callMgr(self.host.ctx, .{ .quota_sync = .{
                .head = .{
                    .appender_id = self.appender_id,
                    .vol_idx = vol_idx,
                    .reserved = 0,
                    .safe_seq = if (is_last) safe_seq else 0,
                    .count = @intCast(take),
                    .reserved2 = 0,
                },
                .items = wire_buf[0..take],
            } }) catch |e| {
                log.warn("quota: remote quota_sync vol {d} failed ({s})", .{ vol_idx, @errorName(e) });
                return;
            };
            const sr = rep.quota_sync;
            self.qsd.applyConfigFields(sr.enforced_mask, sr.statfs_project != 0, sr.config_gen);
            offset += take;
            if (is_last) break;
        }
    }

    /// Query project-scoped `statfs`/`df` bounds for `projid` (returns `null`
    /// with 0 RPCs when quotas or project enforcement or `statfs_project` is off,
    /// or when `projid == 0`, or when the project has no hard limits).
    pub fn queryProjectStatfs(self: *QuotaPlane, projid: u32) ?ProjectStatfs {
        if (projid == 0) return null;
        if (!self.qsd.statfsProjectEnabled()) return null;
        if ((self.qsd.enforcedMask() & types.ENFORCE_PROJECT) == 0) return null;

        const qkey: types.QuotaKey = .{ .qtype = .project, .id = projid };
        var bytes_used: u64 = 0;
        var inodes_used: u64 = 0;
        var bytes_hard: u64 = 0;
        var inodes_hard: u64 = 0;

        if (self.is_vol0_manager) {
            const m = &(self.qmt orelse return null);
            const snap = m.queryKey(qkey);
            const lim = snap.limits orelse return null;
            if (!lim.hasHardBytes() and !lim.hasHardInodes()) return null;
            bytes_used = snap.usage.bytes;
            inodes_used = snap.usage.inodes;
            bytes_hard = lim.bytes_hard;
            inodes_hard = lim.inodes_hard;
        } else {
            const callMgr = self.host.callManager orelse return null;
            const rep = callMgr(self.host.ctx, .{ .quota_usage_get = .{
                .qtype = @backingInt(types.QuotaType.project),
                .reserved = @splat(0),
                .id = projid,
            } }) catch return null;
            const r = rep.quota_usage_get;
            self.qsd.applyConfigFields(r.enforced_mask, r.statfs_project != 0, r.config_gen);
            if (r.has_limit == 0 or (r.bytes_hard == 0 and r.inodes_hard == 0)) return null;
            bytes_used = r.bytes_used;
            inodes_used = r.inodes_used;
            bytes_hard = r.bytes_hard;
            inodes_hard = r.inodes_hard;
        }

        // Fold this node's unsynced local delta so `df` reflects local writes/rms immediately.
        const loc = self.qsd.peekUnsyncedDelta(qkey);
        const eff_b: i128 = @as(i128, bytes_used) + loc.dbytes;
        const eff_i: i128 = @as(i128, inodes_used) + loc.dinodes;
        return .{
            .bytes_used = if (eff_b > 0) @intCast(eff_b) else 0,
            .bytes_hard = bytes_hard,
            .inodes_used = if (eff_i > 0) @intCast(eff_i) else 0,
            .inodes_hard = inodes_hard,
        };
    }

    // ---- Wire service handlers ----

    fn serve(ctx: *anyopaque, req: *const service.Request, scratch: []u8) service.Answer {
        const self: *QuotaPlane = @ptrCast(@alignCast(ctx));
        if (req.peer == null) return service.Answer.rejected("quota verbs require an admitted peer");
        return switch (req.payload) {
            .quota_acquire => |p| self.serveAcquire(p),
            .quota_return => |p| self.serveReturn(p),
            .quota_sync => |p| self.serveSync(p),
            .quota_recall => |p| self.serveRecall(p),
            .quota_config_get => |p| self.serveConfigGet(p),
            .quota_usage_get => |p| self.serveUsageGet(p),
            .admin_quota => |p| self.serveAdmin(p, scratch),
            else => unreachable,
        };
    }

    fn serveAcquire(self: *QuotaPlane, req: frames.QuotaAcquireReq) service.Answer {
        const m = &(self.qmt orelse return service.Answer.refused(error.NotManager, "not volume 0 manager"));
        const qt = types.QuotaType.fromU8(req.qtype) orelse return service.Answer.rejected("bad quota type");
        const rep = m.acquireWithDeltas(req.appender_id, .{ .qtype = qt, .id = req.id }, req.want_bytes, req.want_inodes, .{
            .grant_dbytes = req.grant_dbytes,
            .grant_dinodes = req.grant_dinodes,
            .bypass_dbytes = req.bypass_dbytes,
            .bypass_dinodes = req.bypass_dinodes,
        }) catch |e| {
            return service.Answer.refused(error.InputOutput, @errorName(e));
        };
        const cfg = m.getConfig();
        var flags: u8 = 0;
        if (rep.over_hard) flags |= frames.ACQUIRE_FLAG_OVER_HARD;
        if (rep.over_soft) flags |= frames.ACQUIRE_FLAG_OVER_SOFT;
        if (rep.exhausted) flags |= frames.ACQUIRE_FLAG_EXHAUSTED;
        if (rep.limits != null) flags |= frames.ACQUIRE_FLAG_HAS_LIMIT;
        const lim = rep.limits orelse types.QuotaLimits.zero;
        return .{ .ok = .{ .quota_acquire = .{
            .granted_bytes = rep.granted_bytes,
            .granted_inodes = rep.granted_inodes,
            .bytes_soft = lim.bytes_soft,
            .bytes_hard = lim.bytes_hard,
            .inodes_soft = lim.inodes_soft,
            .inodes_hard = lim.inodes_hard,
            .used_bytes = rep.used_bytes,
            .used_inodes = rep.used_inodes,
            .config_gen = rep.config_gen,
            .flags = flags,
            .enforced_mask = cfg.enforced_mask,
            .statfs_project = @intFromBool(cfg.statfs_project),
            .reserved = @splat(0),
        } } };
    }

    fn serveReturn(self: *QuotaPlane, req: frames.QuotaReturnReq) service.Answer {
        const m = &(self.qmt orelse return service.Answer.refused(error.NotManager, "not volume 0 manager"));
        var items = std.ArrayList(qsd_mod.RecallReply).empty;
        defer items.deinit(self.gpa);
        for (req.items) |it| {
            const qt = types.QuotaType.fromU8(it.qtype) orelse return service.Answer.rejected("bad quota type");
            items.append(self.gpa, .{
                .qkey = .{ .qtype = qt, .id = it.id },
                .returned_bytes = it.returned_bytes,
                .returned_inodes = it.returned_inodes,
                .grant_dbytes = it.grant_dbytes,
                .grant_dinodes = it.grant_dinodes,
                .bypass_dbytes = it.bypass_dbytes,
                .bypass_dinodes = it.bypass_dinodes,
            }) catch return service.Answer.refused(error.OutOfMemory, "oom");
        }
        m.applyReturn(req.head.appender_id, items.items) catch |e| {
            return service.Answer.refused(error.InputOutput, @errorName(e));
        };
        return .{ .ok = .{ .quota_return = .fresh } };
    }

    fn serveSync(self: *QuotaPlane, req: frames.QuotaSyncReq) service.Answer {
        const m = &(self.qmt orelse return service.Answer.refused(error.NotManager, "not volume 0 manager"));
        var items = std.ArrayList(qsd_mod.SyncItem).empty;
        defer items.deinit(self.gpa);
        for (req.items) |it| {
            const qt = types.QuotaType.fromU8(it.qtype) orelse return service.Answer.rejected("bad quota type");
            items.append(self.gpa, .{
                .qkey = .{ .qtype = qt, .id = it.id },
                .journal_dbytes = it.journal_dbytes,
                .journal_dinodes = it.journal_dinodes,
                .has_journal_split = true,
                .grant_dbytes = it.grant_dbytes,
                .grant_dinodes = it.grant_dinodes,
                .bypass_dbytes = it.bypass_dbytes,
                .bypass_dinodes = it.bypass_dinodes,
            }) catch return service.Answer.refused(error.OutOfMemory, "oom");
        }
        const v = m.applySync(req.head.appender_id, req.head.vol_idx, req.head.safe_seq, items.items) catch |e| {
            return service.Answer.refused(error.InputOutput, @errorName(e));
        };
        const cfg = m.getConfig();
        return .{ .ok = .{ .quota_sync = .{
            .verdict = switch (v) {
                .applied => frames.SYNC_VERDICT_APPLIED,
                .already_applied => frames.SYNC_VERDICT_ALREADY_APPLIED,
            },
            .enforced_mask = cfg.enforced_mask,
            .statfs_project = @intFromBool(cfg.statfs_project),
            .reserved = @splat(0),
            .config_gen = cfg.config_gen,
        } } };
    }

    fn serveRecall(self: *QuotaPlane, req: frames.QuotaRecallReq) service.Answer {
        self.qsd.applyConfigFields(req.enforced_mask, req.statfs_project != 0, req.config_gen);
        if ((req.flags & frames.RECALL_FLAG_CONFIG_ONLY) != 0) {
            return .{ .ok = .{ .quota_recall = .{
                .returned_bytes = 0,
                .returned_inodes = 0,
                .grant_dbytes = 0,
                .grant_dinodes = 0,
                .bypass_dbytes = 0,
                .bypass_dinodes = 0,
                .recall_epoch = req.recall_epoch,
            } } };
        }
        const qt = types.QuotaType.fromU8(req.qtype) orelse return service.Answer.rejected("bad quota type");
        const qkey: types.QuotaKey = .{ .qtype = qt, .id = req.id };
        if ((req.flags & frames.RECALL_FLAG_DELETE_RULE) != 0) {
            self.qsd.deleteCachedRule(qkey, req.config_gen);
            return .{ .ok = .{ .quota_recall = .{
                .returned_bytes = 0,
                .returned_inodes = 0,
                .grant_dbytes = 0,
                .grant_dinodes = 0,
                .bypass_dbytes = 0,
                .bypass_dinodes = 0,
                .recall_epoch = req.recall_epoch,
            } } };
        }
        self.qsd.invalidateCachedRule(qkey, req.config_gen);
        const rep = self.qsd.handleRecall(qkey, req.recall_epoch);
        self.qsd.invalidateCachedRule(qkey, req.config_gen);
        return .{ .ok = .{ .quota_recall = .{
            .returned_bytes = rep.returned_bytes,
            .returned_inodes = rep.returned_inodes,
            .grant_dbytes = rep.grant_dbytes,
            .grant_dinodes = rep.grant_dinodes,
            .bypass_dbytes = rep.bypass_dbytes,
            .bypass_dinodes = rep.bypass_dinodes,
            .recall_epoch = rep.recall_epoch,
        } } };
    }

    fn serveConfigGet(self: *QuotaPlane, req: frames.QuotaConfigReq) service.Answer {
        const m = &(self.qmt orelse return service.Answer.refused(error.NotManager, "not volume 0 manager"));
        m.notePeerLive(req.head.appender_id) catch return service.Answer.refused(error.OutOfMemory, "oom");
        for (req.adopt) |it| {
            const qt = types.QuotaType.fromU8(it.qtype) orelse return service.Answer.rejected("bad quota type");
            m.adoptPeerGrant(req.head.appender_id, .{ .qtype = qt, .id = it.id }, it.bytes_avail, it.inodes_avail) catch {
                return service.Answer.refused(error.OutOfMemory, "oom");
            };
        }
        const cfg = m.getConfig();
        return .{ .ok = .{ .quota_config_get = .{
            .enforced_mask = cfg.enforced_mask,
            .statfs_project = @intFromBool(cfg.statfs_project),
            .reserved = @splat(0),
            .config_gen = cfg.config_gen,
            .grant_unit_bytes = cfg.grant_unit_bytes,
            .grant_unit_inodes = cfg.grant_unit_inodes,
            .sync_interval_ms = cfg.sync_interval_ms,
            .reserved2 = 0,
        } } };
    }

    fn serveUsageGet(self: *QuotaPlane, req: frames.QuotaUsageGetReq) service.Answer {
        const m = &(self.qmt orelse return service.Answer.refused(error.NotManager, "not volume 0 manager"));
        const qt = types.QuotaType.fromU8(req.qtype) orelse return service.Answer.rejected("bad quota type");
        const snap = m.queryKey(.{ .qtype = qt, .id = req.id });
        const lim = snap.limits orelse types.QuotaLimits.zero;
        return .{ .ok = .{ .quota_usage_get = .{
            .bytes_used = snap.usage.bytes,
            .inodes_used = snap.usage.inodes,
            .bytes_soft = lim.bytes_soft,
            .bytes_hard = lim.bytes_hard,
            .inodes_soft = lim.inodes_soft,
            .inodes_hard = lim.inodes_hard,
            .config_gen = snap.config.config_gen,
            .has_limit = @intFromBool(snap.limits != null),
            .enforced_mask = snap.config.enforced_mask,
            .statfs_project = @intFromBool(snap.config.statfs_project),
            .reserved = @splat(0),
        } } };
    }

    fn serveAdmin(self: *QuotaPlane, req: frames.AdminQuotaReq, scratch: []u8) service.Answer {
        // On a joiner, proxy transparently to Volume 0's manager so `squeezefs quota`
        // works identically against any mountpoint in the cluster.
        if (!self.is_vol0_manager) {
            const callMgr = self.host.callManager orelse {
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.not_coordinator, types.QuotaConfig.defaultFor(self.block_size), 0, 0, 0, 0),
                    .rows = &.{},
                } } };
            };
            const rep = callMgr(self.host.ctx, .{ .admin_quota = req }) catch {
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.io, types.QuotaConfig.defaultFor(self.block_size), 0, 0, 0, 0),
                    .rows = &.{},
                } } };
            };
            const ar = rep.admin_quota;
            const n = ar.rows.len;
            const need_bytes = n * @sizeOf(frames.AdminQuotaRowWire);
            if (need_bytes > scratch.len) {
                return service.Answer.refused(error.ValueTooLarge, "admin quota reply exceeds scratch");
            }
            const dst = std.mem.bytesAsSlice(frames.AdminQuotaRowWire, scratch[0..need_bytes]);
            @memcpy(dst, ar.rows);
            return .{ .ok = .{ .admin_quota = .{ .head = ar.head, .rows = dst } } };
        }

        const m = &(self.qmt orelse unreachable);
        switch (req.operation()) {
            .status => {
                const cfg = m.getConfig();
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.ok, cfg, 0, 0, 0, 0),
                    .rows = &.{},
                } } };
            },
            .set_config => {
                var cfg = m.getConfig();
                if (req.enforced_mask != frames.MASK_UNCHANGED) cfg.enforced_mask = req.enforced_mask;
                if (req.statfs_project != frames.STATFS_UNCHANGED) cfg.statfs_project = req.statfs_project != 0;
                if (req.grant_unit_bytes != 0) cfg.grant_unit_bytes = req.grant_unit_bytes;
                if (req.grant_unit_inodes != 0) cfg.grant_unit_inodes = req.grant_unit_inodes;
                if (req.sync_interval_ms != 0) cfg.sync_interval_ms = req.sync_interval_ms;
                const updated = m.setConfig(cfg) catch {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.io, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                self.qsd.applyConfigFields(updated.enforced_mask, updated.statfs_project, updated.config_gen);
                self.sync_interval_ms.store(@max(updated.sync_interval_ms, types.MIN_SYNC_INTERVAL_MS), .release);
                self.broadcastConfigUpdate(updated, null, false);
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.ok, updated, 0, 0, 0, 0),
                    .rows = &.{},
                } } };
            },
            .set_limit => {
                const qt = types.QuotaType.fromU8(req.qtype) orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.invalid_arg, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                const qkey: types.QuotaKey = .{ .qtype = qt, .id = req.id };
                const lim: types.QuotaLimits = .{
                    .bytes_soft = req.bytes_soft,
                    .bytes_hard = req.bytes_hard,
                    .inodes_soft = req.inodes_soft,
                    .inodes_hard = req.inodes_hard,
                };
                _ = m.setLimit(qkey, lim) catch |e| {
                    const verdict: frames.AdminQuotaVerdict = switch (e) {
                        error.InvalidLimits => .soft_exceeds_hard,
                        else => .io,
                    };
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(verdict, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                const updated = m.getConfig();
                if (lim.isZero()) {
                    // All-zero limits physically deleted the rule: clear cached rule immediately.
                    self.qsd.applyConfigFields(updated.enforced_mask, updated.statfs_project, updated.config_gen);
                    self.qsd.deleteCachedRule(qkey, updated.config_gen);
                    self.broadcastConfigUpdate(updated, qkey, true);
                } else {
                    // Non-zero limit: `m.setLimit` already recalled unused grants and bumped
                    // `config_gen` on every live peer (including local QSD); ensure local QSD
                    // is invalidated even if not yet in `live_peers`.
                    self.qsd.applyConfigFields(updated.enforced_mask, updated.statfs_project, updated.config_gen);
                    self.qsd.invalidateCachedRule(qkey, updated.config_gen);
                }
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.ok, updated, 0, 0, 0, 0),
                    .rows = &.{},
                } } };
            },
            .delete_limit => {
                const qt = types.QuotaType.fromU8(req.qtype) orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.invalid_arg, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                const qkey: types.QuotaKey = .{ .qtype = qt, .id = req.id };
                const existed = m.deleteLimit(qkey) catch {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.io, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                const updated = m.getConfig();
                self.qsd.applyConfigFields(updated.enforced_mask, updated.statfs_project, updated.config_gen);
                self.qsd.deleteCachedRule(qkey, updated.config_gen);
                self.broadcastConfigUpdate(updated, qkey, true);
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(if (existed) .ok else .not_found, updated, 0, 0, 0, 0),
                    .rows = &.{},
                } } };
            },
            .get => {
                const qt = types.QuotaType.fromU8(req.qtype) orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.invalid_arg, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                // Flush manager's own deltas first so `get` is strictly up to date.
                self.syncNow();
                const snap = m.queryKey(.{ .qtype = qt, .id = req.id });
                if (scratch.len < @sizeOf(frames.AdminQuotaRowWire)) {
                    return service.Answer.refused(error.ValueTooLarge, "scratch too small");
                }
                const dst = std.mem.bytesAsSlice(frames.AdminQuotaRowWire, scratch[0..@sizeOf(frames.AdminQuotaRowWire)]);
                dst[0] = encodeAdminRow(.{ .key = .{ .qtype = qt, .id = req.id }, .usage = snap.usage, .limits = snap.limits });
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.ok, snap.config, 1, 0, 1, 0),
                    .rows = dst,
                } } };
            },
            .report => {
                self.syncNow();
                const filter: ?types.QuotaType = if (req.qtype == frames.QTYPE_ALL) null else (types.QuotaType.fromU8(req.qtype) orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.invalid_arg, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                });
                const all = m.reportRows(self.gpa, filter) catch return service.Answer.refused(error.OutOfMemory, "oom");
                defer self.gpa.free(all);
                const start: usize = @min(@as(usize, req.cursor), all.len);
                const max_fit = @min(frames.ADMIN_QUOTA_PAGE_MAX, scratch.len / @sizeOf(frames.AdminQuotaRowWire));
                const take = @min(all.len - start, max_fit);
                const dst = std.mem.bytesAsSlice(frames.AdminQuotaRowWire, scratch[0 .. take * @sizeOf(frames.AdminQuotaRowWire)]);
                for (all[start .. start + take], dst) |row, *out| out.* = encodeAdminRow(row);
                const next_cursor: u32 = @intCast(start + take);
                const more: u8 = @intFromBool(start + take < all.len);
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.ok, m.getConfig(), @intCast(take), more, next_cursor, 0),
                    .rows = dst,
                } } };
            },
            .recount => {
                const seam = self.recount_seam orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.io, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                const job_id = seam.submit(seam.ctx) catch {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.table_full, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                return .{ .ok = .{ .admin_quota = .{
                    .head = adminHead(.ok, m.getConfig(), 0, 0, 0, job_id),
                    .rows = &.{},
                } } };
            },
            .recount_status => {
                const seam = self.recount_seam orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.io, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                const statusFn = seam.status orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.io, m.getConfig(), 0, 0, 0, 0),
                        .rows = &.{},
                    } } };
                };
                const job_id = req.bytes_soft;
                const st = statusFn(seam.ctx, job_id) orelse {
                    return .{ .ok = .{ .admin_quota = .{
                        .head = adminHead(.not_found, m.getConfig(), 0, 0, 0, job_id),
                        .rows = &.{},
                    } } };
                };
                var head = adminHead(.ok, m.getConfig(), 0, 0, st.state, job_id);
                head.grant_unit_inodes = st.tasks_done;
                head.sync_interval_ms = st.error_class;
                return .{ .ok = .{ .admin_quota = .{
                    .head = head,
                    .rows = &.{},
                } } };
            },
        }
    }

    fn broadcastConfigUpdate(self: *QuotaPlane, cfg: types.QuotaConfig, delete_key: ?types.QuotaKey, delete_rule: bool) void {
        const m = &(self.qmt orelse return);
        const callPeer = self.host.callPeer orelse return;
        const peers = m.livePeersSnapshot(self.gpa) catch return;
        defer self.gpa.free(peers);

        const flags: u8 = if (delete_rule) frames.RECALL_FLAG_DELETE_RULE else frames.RECALL_FLAG_CONFIG_ONLY;
        const qt: u8 = if (delete_key) |k| @backingInt(k.qtype) else 0;
        const id: u32 = if (delete_key) |k| k.id else 0;

        for (peers) |pid| {
            if (pid == self.appender_id) continue;
            _ = callPeer(self.host.ctx, pid, .{ .quota_recall = .{
                .qtype = qt,
                .flags = flags,
                .enforced_mask = cfg.enforced_mask,
                .statfs_project = @intFromBool(cfg.statfs_project),
                .id = id,
                .recall_epoch = 0,
                .config_gen = cfg.config_gen,
            } }) catch {};
        }
    }

    // ---- Internal QSD/QMT seam callbacks ----

    fn acquireSeamFn(
        ctx: *anyopaque,
        qkey: types.QuotaKey,
        min_bytes: u64,
        min_inodes: u64,
        deltas: qsd_mod.CellDeltas,
    ) anyerror!qsd_mod.AcquireReply {
        const self: *QuotaPlane = @ptrCast(@alignCast(ctx));
        if (self.is_vol0_manager) {
            const m = &(self.qmt orelse return error.NotManager);
            return m.acquireWithDeltas(self.appender_id, qkey, min_bytes, min_inodes, deltas);
        }
        const callMgr = self.host.callManager orelse return error.NotManager;
        const rep = try callMgr(self.host.ctx, .{ .quota_acquire = .{
            .appender_id = self.appender_id,
            .qtype = @backingInt(qkey.qtype),
            .reserved = @splat(0),
            .id = qkey.id,
            .reserved2 = 0,
            .want_bytes = min_bytes,
            .want_inodes = min_inodes,
            .grant_dbytes = deltas.grant_dbytes,
            .grant_dinodes = deltas.grant_dinodes,
            .bypass_dbytes = deltas.bypass_dbytes,
            .bypass_dinodes = deltas.bypass_dinodes,
        } });
        const r = rep.quota_acquire;
        const has_limit = (r.flags & frames.ACQUIRE_FLAG_HAS_LIMIT) != 0;
        return .{
            .granted_bytes = r.granted_bytes,
            .granted_inodes = r.granted_inodes,
            .limits = if (has_limit) .{
                .bytes_soft = r.bytes_soft,
                .bytes_hard = r.bytes_hard,
                .inodes_soft = r.inodes_soft,
                .inodes_hard = r.inodes_hard,
            } else null,
            .exhausted = (r.flags & frames.ACQUIRE_FLAG_EXHAUSTED) != 0,
            .over_hard = (r.flags & frames.ACQUIRE_FLAG_OVER_HARD) != 0,
            .over_soft = (r.flags & frames.ACQUIRE_FLAG_OVER_SOFT) != 0,
            .used_bytes = r.used_bytes,
            .used_inodes = r.used_inodes,
            .config_gen = r.config_gen,
            .enforced_mask = r.enforced_mask,
            .statfs_project = r.statfs_project != 0,
        };
    }

    fn peerRecallFn(ctx: *anyopaque, appender_id: u32, qkey: types.QuotaKey, recall_epoch: u64) ?qsd_mod.RecallReply {
        const self: *QuotaPlane = @ptrCast(@alignCast(ctx));
        const cfg = if (self.qmt) |*m| m.getConfig() else types.QuotaConfig.defaultFor(self.block_size);
        if (appender_id == self.appender_id) {
            self.qsd.applyConfigFields(cfg.enforced_mask, cfg.statfs_project, cfg.config_gen);
            self.qsd.invalidateCachedRule(qkey, cfg.config_gen);
            const rep = self.qsd.handleRecall(qkey, recall_epoch);
            self.qsd.invalidateCachedRule(qkey, cfg.config_gen);
            return rep;
        }
        const callPeer = self.host.callPeer orelse return null;
        const rep = callPeer(self.host.ctx, appender_id, .{ .quota_recall = .{
            .qtype = @backingInt(qkey.qtype),
            .flags = 0,
            .enforced_mask = cfg.enforced_mask,
            .statfs_project = @intFromBool(cfg.statfs_project),
            .id = qkey.id,
            .recall_epoch = recall_epoch,
            .config_gen = cfg.config_gen,
        } }) catch |e| {
            log.warn("quota: recall to peer appender {d} failed ({s})", .{ appender_id, @errorName(e) });
            return null;
        };
        const r = rep.quota_recall;
        return .{
            .qkey = qkey,
            .returned_bytes = r.returned_bytes,
            .returned_inodes = r.returned_inodes,
            .grant_dbytes = r.grant_dbytes,
            .grant_dinodes = r.grant_dinodes,
            .bypass_dbytes = r.bypass_dbytes,
            .bypass_dinodes = r.bypass_dinodes,
            .recall_epoch = r.recall_epoch,
        };
    }

    fn controlCommitFn(ctx: *anyopaque, writes: []const qmt_mod.ControlWrite) anyerror!void {
        const self: *QuotaPlane = @ptrCast(@alignCast(ctx));
        const commitFn = self.host.commitControl orelse return;
        const n = writes.len;
        if (n == 0) return;

        // Allocate key/val scratch buffers so every `ControlOp` slice stays valid across the batch commit.
        const keys = try self.gpa.alloc(cr.ControlKey, n);
        defer self.gpa.free(keys);
        const vals = try self.gpa.alloc([qmt_mod.Qmt.CONTROL_VAL_MAX_LEN]u8, n);
        defer self.gpa.free(vals);
        const ops = try self.gpa.alloc(ControlOp, n);
        defer self.gpa.free(ops);

        for (writes, 0..) |w, i| {
            switch (qmt_mod.Qmt.encodeControlWrite(w, &vals[i])) {
                .put => |p| {
                    keys[i] = p.key;
                    ops[i] = .{ .put = .{ .key = keys[i].slice(), .value = vals[i][0..p.val_len] } };
                },
                .delete => |dk| {
                    keys[i] = dk;
                    ops[i] = .{ .delete = keys[i].slice() };
                },
            }
        }
        try commitFn(self.host.ctx, ops);
    }

    fn adminHead(
        verdict: frames.AdminQuotaVerdict,
        cfg: types.QuotaConfig,
        row_count: u32,
        more: u8,
        next_cursor: u32,
        job_id: u64,
    ) frames.AdminQuotaHead {
        return .{
            .verdict = @backingInt(verdict),
            .enforced_mask = cfg.enforced_mask,
            .statfs_project = @intFromBool(cfg.statfs_project),
            .more = more,
            .row_count = row_count,
            .config_gen = cfg.config_gen,
            .grant_unit_bytes = cfg.grant_unit_bytes,
            .grant_unit_inodes = cfg.grant_unit_inodes,
            .sync_interval_ms = cfg.sync_interval_ms,
            .next_cursor = next_cursor,
            .job_id = job_id,
        };
    }

    fn encodeAdminRow(row: qmt_mod.ReportRow) frames.AdminQuotaRowWire {
        var flags: u8 = 0;
        const lim = row.limits orelse types.QuotaLimits.zero;
        if (row.limits != null) {
            if (lim.overSoftBytes(row.usage.bytes)) flags |= frames.ROW_FLAG_OVER_SOFT_BYTES;
            if (lim.overHardBytes(row.usage.bytes)) flags |= frames.ROW_FLAG_OVER_HARD_BYTES;
            if (lim.overSoftInodes(row.usage.inodes)) flags |= frames.ROW_FLAG_OVER_SOFT_INODES;
            if (lim.overHardInodes(row.usage.inodes)) flags |= frames.ROW_FLAG_OVER_HARD_INODES;
        }
        return .{
            .qtype = @backingInt(row.key.qtype),
            .has_limit = @intFromBool(row.limits != null),
            .flags = flags,
            .reserved = 0,
            .id = row.key.id,
            .bytes_used = row.usage.bytes,
            .inodes_used = row.usage.inodes,
            .bytes_soft = lim.bytes_soft,
            .bytes_hard = lim.bytes_hard,
            .inodes_soft = lim.inodes_soft,
            .inodes_hard = lim.inodes_hard,
        };
    }
};

// ---------------------------------------------------------------------------
// Portable end-to-end multi-node wire test over `wire/loopback.zig`.
// ---------------------------------------------------------------------------

const testing = std.testing;
const loopback = @import("../../wire/loopback.zig");
const wire_auth = @import("../../wire/auth.zig");

test "QuotaPlane over loopback wire: manager + joiner acquire, cross-node delete + recall, admin_quota proxy, project statfs, true deletion" {
    const gpa = testing.allocator;
    const io = testing.io;
    var hub = loopback.LoopbackHub.init(gpa, io);
    defer hub.deinit();

    const secret: wire_auth.Secret = @splat(0x42);
    var svc_mgr: service.Service = .init;
    var svc_join: service.Service = .init;

    const id_mgr: verbs.WireIdentity = .{ .node_token = 1, .writer_id = 10, .mount_slot = 0, .reserved = 0 };
    const id_join: verbs.WireIdentity = .{ .node_token = 2, .writer_id = 20, .mount_slot = 1, .reserved = 0 };
    const id_cli: verbs.WireIdentity = .{ .node_token = 99, .writer_id = 99, .mount_slot = 0xFFFF_0001, .reserved = 0 };
    var svc_cli: service.Service = .init;

    const d_mgr = try hub.addDaemon(&svc_mgr, secret, id_mgr);
    const d_join = try hub.addDaemon(&svc_join, secret, id_join);
    const d_cli = try hub.addDaemon(&svc_cli, secret, id_cli);

    var conn_join_to_mgr = try hub.connect(d_join, d_mgr);
    defer conn_join_to_mgr.deinit();
    var conn_mgr_to_join = try hub.connect(d_mgr, d_join);
    defer conn_mgr_to_join.deinit();
    var conn_cli_to_join = try hub.connect(d_cli, d_join);
    defer conn_cli_to_join.deinit();

    const CallCtx = struct {
        mgr_to_join: *loopback.Conn,
        join_to_mgr: *loopback.Conn,

        fn callPeer(ctx: *anyopaque, appender_id: u32, req: verbs.Request) errors.Error!verbs.Reply {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            if (appender_id == 1) return c.mgr_to_join.call(req);
            return error.HolderUnreachable;
        }
        fn callMgr(ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            return c.join_to_mgr.call(req);
        }
    };
    var cctx: CallCtx = .{ .mgr_to_join = &conn_mgr_to_join, .join_to_mgr = &conn_join_to_mgr };

    const block_size: u64 = 4 << 20;
    const mgr = try QuotaPlane.create(gpa, io, 0, block_size, 1, true, .{ .ctx = &cctx, .callPeer = &CallCtx.callPeer });
    defer mgr.destroy();
    const joiner = try QuotaPlane.create(gpa, io, 1, block_size, 1, false, .{ .ctx = &cctx, .callManager = &CallCtx.callMgr });
    defer joiner.destroy();

    mgr.register(&svc_mgr);
    joiner.register(&svc_join);

    // Joiner pulls initial config on bring-up.
    joiner.pullConfigAndAdopt();

    // Admin CLI dials the JOINER (proving transparent admin_quota proxy to Volume 0 manager!):
    // 1. Enable project quotas.
    const en_rep = try conn_cli_to_join.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.set_config),
        .qtype = 0,
        .enforced_mask = types.ENFORCE_PROJECT,
        .statfs_project = 1,
        .id = 0,
        .bytes_soft = 0,
        .bytes_hard = 0,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, en_rep.admin_quota.head.getVerdict());
    try testing.expectEqual(types.ENFORCE_PROJECT, joiner.qsd.enforcedMask());

    // 2. Set project 42 hard limit = 8 KiB, soft = 4 KiB.
    const set_rep = try conn_cli_to_join.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.set_limit),
        .qtype = @backingInt(types.QuotaType.project),
        .enforced_mask = frames.MASK_UNCHANGED,
        .statfs_project = frames.STATFS_UNCHANGED,
        .id = 42,
        .bytes_soft = 4096,
        .bytes_hard = 8192,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, set_rep.admin_quota.head.getVerdict());

    // 3. Joiner reserves & commits full 8 KiB on project 42.
    const trip: types.QuotaTriplet = .{ .uid = 1000, .gid = 100, .projid = 42 };
    var r1 = try joiner.qsd.reserve(trip, 1000, 8192, 1);
    try r1.commit(8192, 1, null);

    // Manager tries to reserve 4 KiB -> EDQUOT (strict 0-overage across wire!).
    try testing.expectError(error.QuotaExceededProject, mgr.qsd.reserve(trip, 1000, 4096, 1));

    // Project-scoped statfs on joiner immediately shows 8192 / 8192 used!
    const st1 = joiner.queryProjectStatfs(42).?;
    try testing.expectEqual(@as(u64, 8192), st1.bytes_used);
    try testing.expectEqual(@as(u64, 8192), st1.bytes_hard);

    // 4. Joiner deletes 8 KiB locally -> Manager immediately acquires 8 KiB via on-demand TCP quota_recall!
    try joiner.qsd.credit(trip, 8192, 1, null);
    var r2 = try mgr.qsd.reserve(trip, 1000, 8192, 1);
    try r2.commit(8192, 1, null);

    // 5. True deletion of project 42 limit via joiner admin proxy -> manager & joiner immediately allow unlimited writes!
    const del_rep = try conn_cli_to_join.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.delete_limit),
        .qtype = @backingInt(types.QuotaType.project),
        .enforced_mask = frames.MASK_UNCHANGED,
        .statfs_project = frames.STATFS_UNCHANGED,
        .id = 42,
        .bytes_soft = 0,
        .bytes_hard = 0,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, del_rep.admin_quota.head.getVerdict());
    try testing.expectEqual(@as(?ProjectStatfs, null), joiner.queryProjectStatfs(42));
    var r3 = try joiner.qsd.reserve(trip, 1000, 1 << 20, 1);
    try r3.commit(1 << 20, 1, null);

    // Clean unmount return.
    joiner.flushAndReturnAll();
    mgr.flushAndReturnAll();
}

test "QuotaPlane set_limit enforces immediately on existing cached cells, recalls unused grants on limit lowering, and re-enforces after delete_limit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var hub = loopback.LoopbackHub.init(gpa, io);
    defer hub.deinit();

    const secret: wire_auth.Secret = @splat(0x53);
    var svc_mgr: service.Service = .init;
    var svc_join: service.Service = .init;
    var svc_cli: service.Service = .init;

    const id_mgr: verbs.WireIdentity = .{ .node_token = 1, .writer_id = 10, .mount_slot = 0, .reserved = 0 };
    const id_join: verbs.WireIdentity = .{ .node_token = 2, .writer_id = 20, .mount_slot = 1, .reserved = 0 };
    const id_cli: verbs.WireIdentity = .{ .node_token = 99, .writer_id = 99, .mount_slot = 0xFFFF_0002, .reserved = 0 };

    const d_mgr = try hub.addDaemon(&svc_mgr, secret, id_mgr);
    const d_join = try hub.addDaemon(&svc_join, secret, id_join);
    const d_cli = try hub.addDaemon(&svc_cli, secret, id_cli);

    var conn_join_to_mgr = try hub.connect(d_join, d_mgr);
    defer conn_join_to_mgr.deinit();
    var conn_mgr_to_join = try hub.connect(d_mgr, d_join);
    defer conn_mgr_to_join.deinit();
    var conn_cli_to_mgr = try hub.connect(d_cli, d_mgr);
    defer conn_cli_to_mgr.deinit();

    const CallCtx = struct {
        mgr_to_join: *loopback.Conn,
        join_to_mgr: *loopback.Conn,

        fn callPeer(ctx: *anyopaque, appender_id: u32, req: verbs.Request) errors.Error!verbs.Reply {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            if (appender_id == 1) return c.mgr_to_join.call(req);
            return error.HolderUnreachable;
        }
        fn callMgr(ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            return c.join_to_mgr.call(req);
        }
    };
    var cctx: CallCtx = .{ .mgr_to_join = &conn_mgr_to_join, .join_to_mgr = &conn_join_to_mgr };

    const block_size: u64 = 4 << 20;
    const mgr = try QuotaPlane.create(gpa, io, 0, block_size, 1, true, .{ .ctx = &cctx, .callPeer = &CallCtx.callPeer });
    defer mgr.destroy();
    const joiner = try QuotaPlane.create(gpa, io, 1, block_size, 1, false, .{ .ctx = &cctx, .callManager = &CallCtx.callMgr });
    defer joiner.destroy();

    mgr.register(&svc_mgr);
    joiner.register(&svc_join);
    joiner.pullConfigAndAdopt();

    // 1. Enable ALL quota axes BEFORE setting any limits (exact playground workflow).
    const en_rep = try conn_cli_to_mgr.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.set_config),
        .qtype = 0,
        .enforced_mask = types.ENFORCE_ALL,
        .statfs_project = 1,
        .id = 0,
        .bytes_soft = 0,
        .bytes_hard = 0,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, en_rep.admin_quota.head.getVerdict());

    // 2. Both manager and joiner write as uid 1000 BEFORE any limit is set, populating
    //    their QSD GrantCells with `rule_loaded = true, hard_bytes = 0`.
    const trip: types.QuotaTriplet = .{ .uid = 1000, .gid = 1000, .projid = 0 };
    var pre_m = try mgr.qsd.reserve(trip, 1000, 4096, 1);
    try pre_m.commit(4096, 1, null);
    var pre_j = try joiner.qsd.reserve(trip, 1000, 4096, 1);
    try pre_j.commit(4096, 1, null);
    mgr.syncNow();
    joiner.syncNow();
    try testing.expectEqual(@as(u64, 8192), mgr.qmt.?.getUsage(types.QuotaKey.user(1000)).bytes);

    // 3. Admin sets user 1000 soft=12 KiB, hard=16 KiB on the live mount!
    //    Previously, `set_limit` called `deleteCachedRule` -> `clearRule` which stamped
    //    `rule_loaded = true, hard = 0, config_gen = latest`, disabling enforcement forever!
    const set1 = try conn_cli_to_mgr.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.set_limit),
        .qtype = @backingInt(types.QuotaType.user),
        .enforced_mask = frames.MASK_UNCHANGED,
        .statfs_project = frames.STATFS_UNCHANGED,
        .id = 1000,
        .bytes_soft = 12288,
        .bytes_hard = 16384,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, set1.admin_quota.head.getVerdict());

    // Both manager and joiner must immediately enforce the 16 KiB hard limit!
    var m1 = try mgr.qsd.reserve(trip, 1000, 4096, 0);
    try m1.commit(4096, 0, null);
    var j1 = try joiner.qsd.reserve(trip, 1000, 4096, 0);
    try j1.commit(4096, 0, null);
    // Now at exact 16 KiB: next 4 KiB MUST fail with QuotaExceededUser on BOTH manager and joiner!
    try testing.expectError(error.QuotaExceededUser, mgr.qsd.reserve(trip, 1000, 4096, 0));
    try testing.expectError(error.QuotaExceededUser, joiner.qsd.reserve(trip, 1000, 4096, 0));

    // 4. Raise limit to 64 MiB so joiner acquires a large unused grant (16 MiB), then LOWER
    //    limit to 20 KiB -> QMT must recall the unused grant (0 leak) and enforce 20 KiB!
    const raise_rep = try conn_cli_to_mgr.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.set_limit),
        .qtype = @backingInt(types.QuotaType.user),
        .enforced_mask = frames.MASK_UNCHANGED,
        .statfs_project = frames.STATFS_UNCHANGED,
        .id = 1000,
        .bytes_soft = 0,
        .bytes_hard = 64 << 20,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, raise_rep.admin_quota.head.getVerdict());

    var j2 = try joiner.qsd.reserve(trip, 1000, 4096, 0);
    try j2.commit(4096, 0, null);
    // Joiner now holds ~16 MiB - 4 KiB unused grant; usage is 20 KiB.
    try testing.expect(mgr.qmt.?.totalGranted(types.QuotaKey.user(1000)).bytes > 0);

    // Lower hard limit to 16 KiB (below current 20 KiB usage -> OVER_HARD!).
    const lower_rep = try conn_cli_to_mgr.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.set_limit),
        .qtype = @backingInt(types.QuotaType.user),
        .enforced_mask = frames.MASK_UNCHANGED,
        .statfs_project = frames.STATFS_UNCHANGED,
        .id = 1000,
        .bytes_soft = 0,
        .bytes_hard = 16384,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, lower_rep.admin_quota.head.getVerdict());
    // Unused grant MUST have been recalled (0 phantom grants remaining in QMT)!
    try testing.expectEqual(@as(u64, 0), mgr.qmt.?.totalGranted(types.QuotaKey.user(1000)).bytes);
    // Both manager and joiner MUST refuse even 4 KiB immediately (cannot spend stale grant)!
    try testing.expectError(error.QuotaExceededUser, joiner.qsd.reserve(trip, 1000, 4096, 0));
    try testing.expectError(error.QuotaExceededUser, mgr.qsd.reserve(trip, 1000, 4096, 0));

    // 5. Delete limit -> unlimited works -> re-set hard limit -> immediately enforced again!
    const del_rep = try conn_cli_to_mgr.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.delete_limit),
        .qtype = @backingInt(types.QuotaType.user),
        .enforced_mask = frames.MASK_UNCHANGED,
        .statfs_project = frames.STATFS_UNCHANGED,
        .id = 1000,
        .bytes_soft = 0,
        .bytes_hard = 0,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, del_rep.admin_quota.head.getVerdict());
    var j3 = try joiner.qsd.reserve(trip, 1000, 4096, 0);
    try j3.commit(4096, 0, null); // now 24 KiB

    const reset_rep = try conn_cli_to_mgr.call(.{ .admin_quota = .{
        .op = @backingInt(frames.AdminQuotaOp.set_limit),
        .qtype = @backingInt(types.QuotaType.user),
        .enforced_mask = frames.MASK_UNCHANGED,
        .statfs_project = frames.STATFS_UNCHANGED,
        .id = 1000,
        .bytes_soft = 0,
        .bytes_hard = 24576,
        .inodes_soft = 0,
        .inodes_hard = 0,
        .grant_unit_bytes = 0,
        .grant_unit_inodes = 0,
        .sync_interval_ms = 0,
        .cursor = 0,
    } });
    try testing.expectEqual(frames.AdminQuotaVerdict.ok, reset_rep.admin_quota.head.getVerdict());
    try testing.expectError(error.QuotaExceededUser, mgr.qsd.reserve(trip, 1000, 4096, 0));
    try testing.expectError(error.QuotaExceededUser, joiner.qsd.reserve(trip, 1000, 4096, 0));

    joiner.flushAndReturnAll();
    mgr.flushAndReturnAll();
}
