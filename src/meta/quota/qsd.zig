//! Local Quota Slave Daemon (QSD) — portable lock-free fast path, RAII
//! `QuotaReservation`, Local Quota Valve, soft-limit warning episodes, and
//! exact-once `QuotaSyncTracker`.
//!
//! Architecture & invariants:
//! - Disabled fast path: when `enforced_mask == 0`, `reserve` performs a single
//!   monotonic atomic load and returns `QuotaReservation.noop` (0 allocations,
//!   0 locks, 0 kind-10 records, 0 RPCs).
//! - Lock-free hot path: each cached `(QuotaType, id)` slot holds atomic
//!   `bytes_avail` and `inodes_avail`. Constrained non-root allocations consume
//!   via CAS without taking any mutex or RPC.
//! - Local Quota Valve: on local grant miss, before calling QMT over the wire,
//!   QSD invokes its `corpse_kick` seam to synchronously destroy pending
//!   unlinked corpses on this mount so deleted space returns immediately.
//! - Canonical reservation order: always `user -> group -> project` with atomic
//!   rollback on partial failure (model-checked in `grant_model.zig`).
//! - Conservation law per key:
//!     `bytes_avail + in_flight + grant_delta == qmt_granted[this_qsd]`
//!   Root-bypass ops and deletes while `over_hard` ride `bypass_delta` so
//!   non-root writers never spend credits while usage exceeds `hard_limit`.
//! - Exact-once sync watermark (`QuotaSyncTracker`): tracks `(vol_idx, seq)` of
//!   committed kind-10 journal frames and folds deltas strictly in contiguous
//!   `seq` order so crash replay (`seq > ckpt`) neither misses nor double-counts.

const std = @import("std");
const types = @import("types.zig");
const delta_codec = @import("delta_codec.zig");
const key = @import("../key.zig");
const tx = @import("../tx.zig");
const log = @import("../../core/log.zig");

const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;

/// Answer from QMT to a `QuotaAcquire` RPC.
pub const AcquireReply = struct {
    /// Bytes granted to this QSD (0 if exhausted or no hard byte limit).
    granted_bytes: u64 = 0,
    /// Inodes granted to this QSD (0 if exhausted or no hard inode limit).
    granted_inodes: u64 = 0,
    /// Authoritative current rule on QMT (`null` = no limit rule exists).
    limits: ?types.QuotaLimits = null,
    /// True iff QMT ran its recall sweep and hard limit is genuinely exhausted
    /// for the requested `(min_bytes, min_inodes)`.
    exhausted: bool = false,
    /// True iff `qmt_used > hard_limit` (from root bypass or lowered limit):
    /// deletes must not credit local `bytes_avail`/`inodes_avail` while true.
    over_hard: bool = false,
    /// True iff QMT observes usage >= soft threshold (drives warning episode).
    over_soft: bool = false,
    /// Authoritative cluster `config_gen`.
    config_gen: u64 = 0,
};

/// Callback seam for acquiring grants from QMT (strictly called BEFORE any
/// `(3.5)/(3.7)/(4a)/(4b)` locks are held!).
pub const AcquireSeam = struct {
    ctx: *anyopaque,
    acquire: *const fn (
        ctx: *anyopaque,
        qkey: types.QuotaKey,
        min_bytes: u64,
        min_inodes: u64,
    ) anyerror!AcquireReply,
};

/// Callback seam for the Local Quota Valve: synchronously drains/destroys
/// pending unlinked corpses on this mount and returns how many corpses were
/// destroyed (each destroy calls `Qsd.credit` into local grants).
pub const CorpseKickSeam = struct {
    ctx: *anyopaque,
    kick: *const fn (ctx: *anyopaque) u64,
};

/// Payload returned by `Qsd.handleRecall` to QMT.
pub const RecallReply = struct {
    qkey: types.QuotaKey,
    returned_bytes: u64 = 0,
    returned_inodes: u64 = 0,
    /// Net grant-backed deltas folded from local commits/credits since last
    /// drain (QMT adjusts `qmt_granted -= grant_dbytes + returned_bytes`).
    grant_dbytes: i64 = 0,
    grant_dinodes: i64 = 0,
    /// Net root-bypass / over-hard deltas (QMT adjusts `qmt_used` only).
    bypass_dbytes: i64 = 0,
    bypass_dinodes: i64 = 0,
    /// Highest contiguous journal seq covered when a volume watermark is synced.
    recall_epoch: u64 = 0,
};

/// One delta item snapshot prepared for `QuotaSync` to QMT.
pub const SyncItem = struct {
    qkey: types.QuotaKey,
    grant_dbytes: i64 = 0,
    grant_dinodes: i64 = 0,
    bypass_dbytes: i64 = 0,
    bypass_dinodes: i64 = 0,
};

/// One per-(QuotaType, id) local grant & accounting cell.
/// Heap-allocated and pointer-stable for the lifetime of `Qsd` so lock-free
/// atomic ops never race with hash-map rehashes.
pub const GrantCell = struct {
    qkey: types.QuotaKey,

    // Lock-free fast-path grant pool (remaining unused grant held by this QSD).
    bytes_avail: Atomic(u64) = .init(0),
    inodes_avail: Atomic(u64) = .init(0),

    // Unsynced deltas accumulated on this QSD for QMT conservation.
    grant_dbytes: Atomic(i64) = .init(0),
    grant_dinodes: Atomic(i64) = .init(0),
    bypass_dbytes: Atomic(i64) = .init(0),
    bypass_dinodes: Atomic(i64) = .init(0),

    // Cached rule metadata (updated under table lock on acquire/config push).
    rule_present: Atomic(bool) = .init(false),
    rule_loaded: Atomic(bool) = .init(false),
    over_hard: Atomic(bool) = .init(false),
    soft_warned: Atomic(bool) = .init(false),
    hard_bytes: Atomic(u64) = .init(0),
    hard_inodes: Atomic(u64) = .init(0),
    soft_bytes: Atomic(u64) = .init(0),
    soft_inodes: Atomic(u64) = .init(0),
    config_gen: Atomic(u64) = .init(0),

    fn applyRule(self: *GrantCell, limits: ?types.QuotaLimits, over_hard: bool, over_soft: bool, gen: u64) void {
        if (limits) |lim| {
            self.hard_bytes.store(lim.bytes_hard, .release);
            self.hard_inodes.store(lim.inodes_hard, .release);
            self.soft_bytes.store(lim.bytes_soft, .release);
            self.soft_inodes.store(lim.inodes_soft, .release);
            self.rule_present.store(!lim.isZero(), .release);
        } else {
            self.hard_bytes.store(0, .release);
            self.hard_inodes.store(0, .release);
            self.soft_bytes.store(0, .release);
            self.soft_inodes.store(0, .release);
            self.rule_present.store(false, .release);
        }
        self.over_hard.store(over_hard, .release);
        self.config_gen.store(gen, .release);
        self.rule_loaded.store(true, .release);

        // Soft-limit warning episode: log once per crossing, reset when cleared.
        if (over_soft) {
            if (!self.soft_warned.swap(true, .acq_rel)) {
                types.stats.quota_soft_crossings.inc();
                log.warn("quota: {s} id {d} reached soft limit", .{ self.qkey.qtype.name(), self.qkey.id });
            }
        } else {
            self.soft_warned.store(false, .release);
        }
    }

    fn clearRule(self: *GrantCell, gen: u64) void {
        self.hard_bytes.store(0, .release);
        self.hard_inodes.store(0, .release);
        self.soft_bytes.store(0, .release);
        self.soft_inodes.store(0, .release);
        self.over_hard.store(false, .release);
        self.soft_warned.store(false, .release);
        self.rule_present.store(false, .release);
        self.rule_loaded.store(true, .release);
        self.config_gen.store(gen, .release);
        // Zero unused grants immediately (QMT already cleared its grant table).
        self.bytes_avail.store(0, .release);
        self.inodes_avail.store(0, .release);
    }

    /// Lock-free atomic CAS consume of `want` from `slot`.
    fn tryConsume(slot: *Atomic(u64), want: u64) bool {
        if (want == 0) return true;
        var cur = slot.load(.acquire);
        while (cur >= want) {
            if (slot.cmpxchgWeak(cur, cur - want, .acq_rel, .acquire)) |actual| {
                cur = actual;
            } else {
                return true;
            }
        }
        return false;
    }

    fn returnUnused(slot: *Atomic(u64), amount: u64) void {
        if (amount == 0) return;
        _ = slot.fetchAdd(amount, .acq_rel);
    }
};

/// Held reservation for one in-flight filesystem mutation across up to 3 axes.
/// MUST be resolved via `commit(...)` or `release()` (use `errdefer res.release()`).
pub const QuotaReservation = struct {
    qsd: ?*Qsd = null,
    triplet: types.QuotaTriplet = .{ .uid = 0, .gid = 0, .projid = 0 },
    cells: [types.QuotaType.count]?*GrantCell = .{ null, null, null },
    reserved_bytes: [types.QuotaType.count]u64 = .{ 0, 0, 0 },
    reserved_inodes: [types.QuotaType.count]u64 = .{ 0, 0, 0 },
    bypass: bool = false,
    active: bool = false,

    pub const noop: QuotaReservation = .{};

    /// Release all unconsumed reservations back to local grants (idempotent).
    pub fn release(self: *QuotaReservation) void {
        if (!self.active) return;
        for (0..types.QuotaType.count) |i| {
            if (self.cells[i]) |cell| {
                GrantCell.returnUnused(&cell.bytes_avail, self.reserved_bytes[i]);
                GrantCell.returnUnused(&cell.inodes_avail, self.reserved_inodes[i]);
            }
            self.reserved_bytes[i] = 0;
            self.reserved_inodes[i] = 0;
        }
        self.active = false;
    }

    /// Settle the reservation against the actual committed `(actual_bytes, actual_inodes)`:
    /// refunds any excess `(reserved - actual)` back to local grants immediately,
    /// updates local unsynced delta counters, and stages a kind-10 `TREE_QUOTA_DELTA`
    /// record into `t` (when non-null and delta non-zero).
    pub fn commit(
        self: *QuotaReservation,
        actual_bytes: u64,
        actual_inodes: u64,
        t: ?*tx.KvTx,
    ) Allocator.Error!void {
        if (!self.active) return;
        const qsd = self.qsd orelse {
            self.active = false;
            return;
        };

        var batch: types.QuotaDeltaBatch = .{};
        for (types.QuotaType.all, 0..) |qt, i| {
            const cell = self.cells[i] orelse continue;
            const rb = self.reserved_bytes[i];
            const ri = self.reserved_inodes[i];
            self.reserved_bytes[i] = 0;
            self.reserved_inodes[i] = 0;

            if (actual_bytes != 0 or actual_inodes != 0) {
                batch.add(self.triplet.keyFor(qt), @intCast(actual_bytes), @intCast(actual_inodes));
            }

            if (rb > actual_bytes) {
                GrantCell.returnUnused(&cell.bytes_avail, rb - actual_bytes);
            }
            if (ri > actual_inodes) {
                GrantCell.returnUnused(&cell.inodes_avail, ri - actual_inodes);
            }

            // Bytes/inodes backed by a reservation go to grant_delta; unreserved
            // (root bypass or unconstrained axis) go to bypass_delta.
            const g_bytes: u64 = @min(rb, actual_bytes);
            const b_bytes: u64 = actual_bytes - g_bytes;
            const g_inodes: u64 = @min(ri, actual_inodes);
            const b_inodes: u64 = actual_inodes - g_inodes;

            if (g_bytes != 0) _ = cell.grant_dbytes.fetchAdd(@intCast(g_bytes), .acq_rel);
            if (b_bytes != 0) _ = cell.bypass_dbytes.fetchAdd(@intCast(b_bytes), .acq_rel);
            if (g_inodes != 0) _ = cell.grant_dinodes.fetchAdd(@intCast(g_inodes), .acq_rel);
            if (b_inodes != 0) _ = cell.bypass_dinodes.fetchAdd(@intCast(b_inodes), .acq_rel);
        }
        self.active = false;

        if (t) |kv_tx| {
            if (!batch.isEmpty()) try qsd.stageDeltaRecord(kv_tx, &batch);
        }
    }
};

/// Contiguous `safe_seq` watermark tracker for one metadata volume's journal
/// commits carrying kind-10 (`TREE_QUOTA_DELTA`) frames.
///
/// Mirrors `FailoverWatermarkModel`: windows may complete out of order across
/// parallel journal lanes, so deltas are buffered by `seq` and drained strictly
/// in contiguous order into `ready` while advancing `safe_seq`.
pub const QuotaSyncTracker = struct {
    pub const SlotState = enum { pending, committed, aborted };

    pub const WindowSlot = struct {
        seq: u64,
        state: SlotState = .pending,
        batch: types.QuotaDeltaBatch = .{},
    };

    gpa: Allocator,
    mutex: std.Io.Mutex = .init,
    slots: std.ArrayList(WindowSlot) = .empty,
    ready: std.AutoHashMapUnmanaged(types.QuotaKey, delta_codec.DeltaFold.NetDelta) = .empty,
    safe_seq: u64 = 0,

    pub fn init(gpa: Allocator) QuotaSyncTracker {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *QuotaSyncTracker) void {
        self.slots.deinit(self.gpa);
        self.ready.deinit(self.gpa);
        self.* = undefined;
    }

    /// Register a journal window at strictly ascending `seq` (called when
    /// `Conveyor` stamps `seq_base` for a window carrying kind-10 frames).
    pub fn registerWindow(self: *QuotaSyncTracker, io: std.Io, seq: u64) Allocator.Error!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.slots.items.len > 0) {
            assert(seq > self.slots.items[self.slots.items.len - 1].seq);
        } else {
            assert(seq > self.safe_seq);
        }
        try self.slots.append(self.gpa, .{ .seq = seq });
    }

    /// Mark window `seq` completed (`committed` with its net delta batch, or
    /// `aborted` if the journal write rolled back) and drain any contiguous
    /// finished prefix into `ready`, advancing `safe_seq`.
    pub fn completeWindow(
        self: *QuotaSyncTracker,
        io: std.Io,
        seq: u64,
        committed: bool,
        batch: *const types.QuotaDeltaBatch,
    ) Allocator.Error!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.slots.items) |*s| {
            if (s.seq == seq) {
                s.state = if (committed) .committed else .aborted;
                if (committed) s.batch = batch.*;
                break;
            }
        }
        // Drain contiguous completed prefix from the head of `slots`.
        var drained: usize = 0;
        while (drained < self.slots.items.len and self.slots.items[drained].state != .pending) : (drained += 1) {
            const s = self.slots.items[drained];
            if (s.state == .committed) {
                for (s.batch.slice()) |it| {
                    const gop = try self.ready.getOrPut(self.gpa, it.key);
                    if (!gop.found_existing) gop.value_ptr.* = .{};
                    gop.value_ptr.dbytes += it.dbytes;
                    gop.value_ptr.dinodes += it.dinodes;
                }
            }
            self.safe_seq = s.seq;
        }
        if (drained > 0) {
            const rem = self.slots.items.len - drained;
            if (rem > 0) std.mem.copyForwards(WindowSlot, self.slots.items[0..rem], self.slots.items[drained..]);
            self.slots.items.len = rem;
        }
    }

    pub const Snapshot = struct {
        safe_seq: u64,
        items: []types.QuotaDeltaItem,
    };

    /// Atomically snapshot all ready deltas up to `safe_seq` for `QuotaSync`
    /// and clear `ready`. Caller frees `snap.items` with `self.gpa`.
    pub fn takeSnapshot(self: *QuotaSyncTracker, io: std.Io) Allocator.Error!Snapshot {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var out: std.ArrayList(types.QuotaDeltaItem) = .empty;
        errdefer out.deinit(self.gpa);
        var it = self.ready.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.dbytes != 0 or e.value_ptr.dinodes != 0) {
                try out.append(self.gpa, .{
                    .key = e.key_ptr.*,
                    .dbytes = e.value_ptr.dbytes,
                    .dinodes = e.value_ptr.dinodes,
                });
            }
        }
        self.ready.clearRetainingCapacity();
        return .{ .safe_seq = self.safe_seq, .items = try out.toOwnedSlice(self.gpa) };
    }

    pub fn safeSeq(self: *QuotaSyncTracker, io: std.Io) u64 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.safe_seq;
    }
};

/// Local Quota Slave Daemon (one per mounted client/daemon).
pub const Qsd = struct {
    gpa: Allocator,
    io: std.Io,
    appender_id: u32,

    // Hot-path atomic config cache.
    enforced_mask: Atomic(u8) = .init(0),
    statfs_project: Atomic(bool) = .init(true),
    config_gen: Atomic(u64) = .init(0),
    op_seq: Atomic(u64) = .init(1),

    // Pointer-stable grant cell map (mutex protects insertion/iteration only;
    // existing cells are read and mutated lock-free via atomics).
    mu: std.Io.Mutex = .init,
    cells: std.AutoHashMapUnmanaged(types.QuotaKey, *GrantCell) = .empty,

    // Pluggable seams (QMT wire client + Local Quota Valve corpse kicker).
    acquire_seam: ?AcquireSeam = null,
    corpse_kick: ?CorpseKickSeam = null,

    pub fn init(gpa: Allocator, io: std.Io, appender_id: u32) Qsd {
        return .{
            .gpa = gpa,
            .io = io,
            .appender_id = appender_id,
        };
    }

    pub fn deinit(self: *Qsd) void {
        var it = self.cells.valueIterator();
        while (it.next()) |p| self.gpa.destroy(p.*);
        self.cells.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn bindAcquire(self: *Qsd, seam: AcquireSeam) void {
        self.acquire_seam = seam;
    }

    pub fn bindCorpseKick(self: *Qsd, seam: CorpseKickSeam) void {
        self.corpse_kick = seam;
    }

    /// Fast-path enforcement check: 1 relaxed/acquire atomic load.
    pub fn enforcedMask(self: *const Qsd) u8 {
        return self.enforced_mask.load(.acquire);
    }

    pub fn anyEnforced(self: *const Qsd) bool {
        return (self.enforcedMask() & types.ENFORCE_ALL) != 0;
    }

    pub fn statfsProjectEnabled(self: *const Qsd) bool {
        return self.statfs_project.load(.acquire);
    }

    /// Apply a cluster `QuotaConfig` update (at mount or config push).
    /// When `config_gen` advances, stale cached rules are invalidated so
    /// subsequent ops refresh from QMT on demand.
    pub fn applyConfig(self: *Qsd, cfg: types.QuotaConfig) void {
        const prev_gen = self.config_gen.load(.acquire);
        self.enforced_mask.store(cfg.enforced_mask, .release);
        self.statfs_project.store(cfg.statfs_project, .release);
        types.stats.quota_enforced_mask.set(cfg.enforced_mask);
        if (cfg.config_gen > prev_gen) {
            self.config_gen.store(cfg.config_gen, .release);
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            var it = self.cells.valueIterator();
            while (it.next()) |cp| {
                // Force rule re-check against QMT if a limit may have changed.
                if (cp.*.config_gen.load(.acquire) < cfg.config_gen) {
                    cp.*.rule_loaded.store(false, .release);
                }
            }
        }
    }

    /// Immediately delete a cached rule (called when QMT broadcasts a rule
    /// deletion so no `0/0/0/0` ghost lingers on any peer).
    pub fn deleteCachedRule(self: *Qsd, qkey: types.QuotaKey, gen: u64) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.cells.get(qkey)) |cell| cell.clearRule(gen);
    }

    pub fn getOrCreateCell(self: *Qsd, qkey: types.QuotaKey) Allocator.Error!*GrantCell {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.cells.get(qkey)) |existing| return existing;
        const cell = try self.gpa.create(GrantCell);
        cell.* = .{ .qkey = qkey };
        errdefer self.gpa.destroy(cell);
        try self.cells.put(self.gpa, qkey, cell);
        return cell;
    }

    /// Reserve `(want_bytes, want_inodes)` across all applicable axes in
    /// canonical `user -> group -> project` order.
    ///
    /// MUST be called strictly BEFORE acquiring `(3.5)/(3.7)/(4a)/(4b)` locks
    /// because an acquire miss may issue a wire RPC to QMT!
    pub fn reserve(
        self: *Qsd,
        triplet: types.QuotaTriplet,
        caller_uid: u32,
        want_bytes: u64,
        want_inodes: u64,
    ) types.EnforceError!QuotaReservation {
        const mask = self.enforcedMask();
        if ((mask & types.ENFORCE_ALL) == 0) return QuotaReservation.noop;
        if (want_bytes == 0 and want_inodes == 0) return QuotaReservation.noop;

        var res: QuotaReservation = .{
            .qsd = self,
            .triplet = triplet,
            .bypass = caller_uid == 0,
            .active = true,
        };
        errdefer res.release();

        // Populate cells in canonical U -> G -> P order.
        for (types.QuotaType.all, 0..) |qt, i| {
            const qkey = triplet.keyFor(qt);
            const cell = try self.getOrCreateCell(qkey);
            res.cells[i] = cell;

            const axis_enforced = (mask & qt.maskBit()) != 0;
            if (!axis_enforced) continue;

            // Root (`uid == 0`): bypasses enforcement, still accounted!
            if (caller_uid == 0) {
                if (cell.rule_present.load(.acquire) and (cell.hard_bytes.load(.acquire) != 0 or cell.hard_inodes.load(.acquire) != 0)) {
                    types.stats.quota_root_bypass_ops.inc();
                }
                continue;
            }

            try self.reserveOneAxis(cell, want_bytes, want_inodes, &res.reserved_bytes[i], &res.reserved_inodes[i]);
        }

        return res;
    }

    fn reserveOneAxis(
        self: *Qsd,
        cell: *GrantCell,
        want_bytes: u64,
        want_inodes: u64,
        out_bytes: *u64,
        out_inodes: *u64,
    ) types.EnforceError!void {
        // Fast path: rule already loaded and has no hard limit on the requested axes.
        if (cell.rule_loaded.load(.acquire)) {
            const need_b = want_bytes != 0 and cell.hard_bytes.load(.acquire) != 0;
            const need_i = want_inodes != 0 and cell.hard_inodes.load(.acquire) != 0;
            if (!need_b and !need_i) return;

            const got_b = !need_b or GrantCell.tryConsume(&cell.bytes_avail, want_bytes);
            if (got_b) {
                const got_i = !need_i or GrantCell.tryConsume(&cell.inodes_avail, want_inodes);
                if (got_i) {
                    if (need_b) out_bytes.* = want_bytes;
                    if (need_i) out_inodes.* = want_inodes;
                    return;
                }
                if (need_b) GrantCell.returnUnused(&cell.bytes_avail, want_bytes);
            }

            // Local miss: fire Local Quota Valve (kick pending corpses) before QMT RPC!
            if (self.corpse_kick) |valve| {
                const kicked = valve.kick(valve.ctx);
                if (kicked > 0) {
                    types.stats.quota_valve_corpse_kicks.add(kicked);
                    const retry_b = !need_b or GrantCell.tryConsume(&cell.bytes_avail, want_bytes);
                    if (retry_b) {
                        const retry_i = !need_i or GrantCell.tryConsume(&cell.inodes_avail, want_inodes);
                        if (retry_i) {
                            if (need_b) out_bytes.* = want_bytes;
                            if (need_i) out_inodes.* = want_inodes;
                            return;
                        }
                        if (need_b) GrantCell.returnUnused(&cell.bytes_avail, want_bytes);
                    }
                }
            }
        }

        // Slow path: acquire grant (or refresh rule) from QMT.
        const seam = self.acquire_seam orelse {
            // Standalone local mode (no QMT bound): check cached rule directly.
            if (cell.hard_bytes.load(.acquire) != 0 and want_bytes != 0) {
                types.stats.noteEdquot(cell.qkey.qtype);
                return types.exceededFor(cell.qkey.qtype);
            }
            if (cell.hard_inodes.load(.acquire) != 0 and want_inodes != 0) {
                types.stats.noteEdquot(cell.qkey.qtype);
                return types.exceededFor(cell.qkey.qtype);
            }
            return;
        };

        // Bounded acquire retry loop (handles concurrent local writers consuming
        // a freshly-installed grant before our CAS runs).
        const max_attempts: usize = 4; // bounded QMT acquire retries under local contention
        for (0..max_attempts) |_| {
            types.stats.quota_acquire_rpcs.inc();
            const reply = seam.acquire(seam.ctx, cell.qkey, want_bytes, want_inodes) catch {
                // Transport/QMT refusal surfaces cleanly on strict quota enforcement.
                types.stats.noteEdquot(cell.qkey.qtype);
                return types.exceededFor(cell.qkey.qtype);
            };
            cell.applyRule(reply.limits, reply.over_hard, reply.over_soft, reply.config_gen);
            if (reply.granted_bytes != 0) _ = cell.bytes_avail.fetchAdd(reply.granted_bytes, .acq_rel);
            if (reply.granted_inodes != 0) _ = cell.inodes_avail.fetchAdd(reply.granted_inodes, .acq_rel);

            const need_b = want_bytes != 0 and cell.hard_bytes.load(.acquire) != 0;
            const need_i = want_inodes != 0 and cell.hard_inodes.load(.acquire) != 0;
            if (!need_b and !need_i) return;

            const got_b = !need_b or GrantCell.tryConsume(&cell.bytes_avail, want_bytes);
            if (got_b) {
                const got_i = !need_i or GrantCell.tryConsume(&cell.inodes_avail, want_inodes);
                if (got_i) {
                    if (need_b) out_bytes.* = want_bytes;
                    if (need_i) out_inodes.* = want_inodes;
                    return;
                }
                if (need_b) GrantCell.returnUnused(&cell.bytes_avail, want_bytes);
            }
            if (reply.exhausted) {
                types.stats.noteEdquot(cell.qkey.qtype);
                return types.exceededFor(cell.qkey.qtype);
            }
        }
        types.stats.noteEdquot(cell.qkey.qtype);
        return types.exceededFor(cell.qkey.qtype);
    }

    /// Credit freed space/inodes (truncate-down, punch hole, corpse destroy)
    /// immediately into local grants (zero delete delay!) unless `over_hard`
    /// is set on that axis, and stage a negative kind-10 delta into `t`.
    pub fn credit(
        self: *Qsd,
        triplet: types.QuotaTriplet,
        freed_bytes: u64,
        freed_inodes: u64,
        t: ?*tx.KvTx,
    ) Allocator.Error!void {
        if (!self.anyEnforced()) return;
        if (freed_bytes == 0 and freed_inodes == 0) return;

        var batch: types.QuotaDeltaBatch = .{};
        for (types.QuotaType.all) |qt| {
            const qkey = triplet.keyFor(qt);
            const cell = try self.getOrCreateCell(qkey);
            batch.add(qkey, -@as(i64, @intCast(freed_bytes)), -@as(i64, @intCast(freed_inodes)));

            const allow_reuse = !cell.over_hard.load(.acquire);
            if (freed_bytes != 0) {
                if (allow_reuse and cell.hard_bytes.load(.acquire) != 0) {
                    // ORDERING LAW (proven by GrantRecallModel weakening):
                    // Decrement `grant_dbytes` BEFORE adding to `bytes_avail`
                    // (paired with `handleRecall` swapping `bytes_avail` BEFORE
                    // `grant_dbytes`), so a concurrent recall can never drain
                    // the newly-credited `bytes_avail` without also seeing the
                    // matching negative `grant_dbytes`.
                    _ = cell.grant_dbytes.fetchSub(@intCast(freed_bytes), .acq_rel);
                    _ = cell.bytes_avail.fetchAdd(freed_bytes, .acq_rel);
                } else {
                    _ = cell.bypass_dbytes.fetchSub(@intCast(freed_bytes), .acq_rel);
                }
            }
            if (freed_inodes != 0) {
                if (allow_reuse and cell.hard_inodes.load(.acquire) != 0) {
                    _ = cell.grant_dinodes.fetchSub(@intCast(freed_inodes), .acq_rel);
                    _ = cell.inodes_avail.fetchAdd(freed_inodes, .acq_rel);
                } else {
                    _ = cell.bypass_dinodes.fetchSub(@intCast(freed_inodes), .acq_rel);
                }
            }
        }

        if (t) |kv_tx| {
            if (!batch.isEmpty()) try self.stageDeltaRecord(kv_tx, &batch);
        }
    }

    /// Handle an on-demand `QuotaRecall` from QMT for `qkey`:
    /// 1. Fire Local Quota Valve to destroy any pending unlinked corpses first.
    /// 2. Atomically drain unused `bytes_avail`/`inodes_avail` (never touching
    ///    in-flight `QuotaReservation`s) and swap local unsynced deltas so QMT
    ///    preserves exact grant conservation.
    pub fn handleRecall(self: *Qsd, qkey: types.QuotaKey, recall_epoch: u64) RecallReply {
        if (self.corpse_kick) |valve| {
            const kicked = valve.kick(valve.ctx);
            if (kicked > 0) types.stats.quota_valve_corpse_kicks.add(kicked);
        }
        self.mu.lockUncancelable(self.io);
        const maybe_cell = self.cells.get(qkey);
        self.mu.unlock(self.io);

        const cell = maybe_cell orelse return .{ .qkey = qkey, .recall_epoch = recall_epoch };
        const ret_b = cell.bytes_avail.swap(0, .acq_rel);
        const ret_i = cell.inodes_avail.swap(0, .acq_rel);
        const gd_b = cell.grant_dbytes.swap(0, .acq_rel);
        const gd_i = cell.grant_dinodes.swap(0, .acq_rel);
        const bd_b = cell.bypass_dbytes.swap(0, .acq_rel);
        const bd_i = cell.bypass_dinodes.swap(0, .acq_rel);
        types.stats.quota_recalls_acked.inc();
        return .{
            .qkey = qkey,
            .returned_bytes = ret_b,
            .returned_inodes = ret_i,
            .grant_dbytes = gd_b,
            .grant_dinodes = gd_i,
            .bypass_dbytes = bd_b,
            .bypass_dinodes = bd_i,
            .recall_epoch = recall_epoch,
        };
    }

    /// Drain all non-zero unsynced deltas across every tracked key for a
    /// periodic `QuotaSync` RPC (caller frees the returned slice with `gpa`).
    pub fn drainSyncItems(self: *Qsd, gpa: Allocator) Allocator.Error![]SyncItem {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var out: std.ArrayList(SyncItem) = .empty;
        errdefer out.deinit(gpa);
        var it = self.cells.valueIterator();
        while (it.next()) |cp| {
            const c = cp.*;
            const gd_b = c.grant_dbytes.swap(0, .acq_rel);
            const gd_i = c.grant_dinodes.swap(0, .acq_rel);
            const bd_b = c.bypass_dbytes.swap(0, .acq_rel);
            const bd_i = c.bypass_dinodes.swap(0, .acq_rel);
            if (gd_b != 0 or gd_i != 0 or bd_b != 0 or bd_i != 0) {
                try out.append(gpa, .{
                    .qkey = c.qkey,
                    .grant_dbytes = gd_b,
                    .grant_dinodes = gd_i,
                    .bypass_dbytes = bd_b,
                    .bypass_dinodes = bd_i,
                });
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Return ALL unused grants on clean unmount (`QuotaReturn` RPC payload).
    pub fn drainAllGrants(self: *Qsd, gpa: Allocator) Allocator.Error![]RecallReply {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        var out: std.ArrayList(RecallReply) = .empty;
        errdefer out.deinit(gpa);
        var it = self.cells.valueIterator();
        while (it.next()) |cp| {
            const c = cp.*;
            const ret_b = c.bytes_avail.swap(0, .acq_rel);
            const ret_i = c.inodes_avail.swap(0, .acq_rel);
            const gd_b = c.grant_dbytes.swap(0, .acq_rel);
            const gd_i = c.grant_dinodes.swap(0, .acq_rel);
            const bd_b = c.bypass_dbytes.swap(0, .acq_rel);
            const bd_i = c.bypass_dinodes.swap(0, .acq_rel);
            if (ret_b != 0 or ret_i != 0 or gd_b != 0 or gd_i != 0 or bd_b != 0 or bd_i != 0) {
                try out.append(gpa, .{
                    .qkey = c.qkey,
                    .returned_bytes = ret_b,
                    .returned_inodes = ret_i,
                    .grant_dbytes = gd_b,
                    .grant_dinodes = gd_i,
                    .bypass_dbytes = bd_b,
                    .bypass_dinodes = bd_i,
                });
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// Stage one journal-only kind-10 (`TREE_QUOTA_DELTA`) record into `kv_tx`.
    pub fn stageDeltaRecord(self: *Qsd, kv_tx: *tx.KvTx, batch: *const types.QuotaDeltaBatch) Allocator.Error!void {
        if (batch.isEmpty()) return;
        const seq = self.op_seq.fetchAdd(1, .monotonic);
        const k = delta_codec.encodeKey(self.appender_id, seq);
        const enc = delta_codec.encodeBatch(batch);
        try kv_tx.stagePut(key.TREE_QUOTA_DELTA, &k, enc.slice());
    }
};

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "Qsd disabled fast path returns noop with zero allocations and zero staged records" {
    var qsd = Qsd.init(testing.allocator, testing.io, 1);
    defer qsd.deinit();

    var res = try qsd.reserve(.{ .uid = 1000, .gid = 100, .projid = 7 }, 1000, 4096, 1);
    try testing.expect(!res.active);
    var kv_tx = tx.KvTx.init(testing.allocator, @src());
    defer kv_tx.deinit();
    try res.commit(4096, 1, &kv_tx);
    try testing.expectEqual(@as(usize, 0), kv_tx.staged.items.len);
    try testing.expectEqual(@as(usize, 0), qsd.cells.count());
}

test "Qsd local CAS fast path, excess refund, rollback on partial P failure, root bypass, and Local Quota Valve corpse kick" {
    const FakeQmt = struct {
        proj_hard_bytes: u64 = 4096,
        proj_granted: u64 = 0,
        acquires: u64 = 0,

        fn acquire(ctx: *anyopaque, qk: types.QuotaKey, min_b: u64, min_i: u64) anyerror!AcquireReply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.acquires += 1;
            _ = min_i;
            if (qk.qtype == .project and qk.id == 7) {
                const rem = self.proj_hard_bytes -| self.proj_granted;
                if (rem < min_b) {
                    return .{
                        .limits = .{ .bytes_hard = self.proj_hard_bytes },
                        .exhausted = true,
                        .config_gen = 1,
                    };
                }
                self.proj_granted += rem;
                return .{
                    .granted_bytes = rem,
                    .limits = .{ .bytes_hard = self.proj_hard_bytes },
                    .config_gen = 1,
                };
            }
            // User has plenty of room (64 KiB).
            if (qk.qtype == .user and qk.id == 1000) {
                return .{
                    .granted_bytes = 65_536,
                    .limits = .{ .bytes_hard = 65_536 },
                    .config_gen = 1,
                };
            }
            return .{ .limits = null, .config_gen = 1 };
        }
    };

    const Valve = struct {
        qsd: *Qsd,
        corpse_bytes: u64 = 0,
        kicks: u64 = 0,

        fn kick(ctx: *anyopaque) u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.corpse_bytes == 0) return 0;
            const freed = self.corpse_bytes;
            self.corpse_bytes = 0;
            self.kicks += 1;
            self.qsd.credit(.{ .uid = 1000, .gid = 100, .projid = 7 }, freed, 0, null) catch unreachable;
            return 1;
        }
    };

    var qsd = Qsd.init(testing.allocator, testing.io, 1);
    defer qsd.deinit();
    var fake: FakeQmt = .{};
    var valve: Valve = .{ .qsd = &qsd };
    qsd.bindAcquire(.{ .ctx = &fake, .acquire = FakeQmt.acquire });
    qsd.bindCorpseKick(.{ .ctx = &valve, .kick = Valve.kick });
    var cfg = types.QuotaConfig.defaultFor(4 * 1024 * 1024);
    cfg.enforced_mask = types.ENFORCE_ALL;
    cfg.config_gen = 1;
    qsd.applyConfig(cfg);

    const tr: types.QuotaTriplet = .{ .uid = 1000, .gid = 100, .projid = 7 };

    // 1. Reserve 8192: User succeeds (takes 8192 from 65536), Project only has 4096 -> fails QuotaExceededProject
    //    and rolls back User's 8192 cleanly (zero leak!).
    try testing.expectError(error.QuotaExceededProject, qsd.reserve(tr, 1000, 8192, 0));
    const u_cell = try qsd.getOrCreateCell(types.QuotaKey.user(1000));
    try testing.expectEqual(@as(u64, 65_536), u_cell.bytes_avail.load(.acquire));

    // 2. Reserve 4096 -> succeeds; commit 4096 stages ONE kind-10 delta into KvTx!
    var res = try qsd.reserve(tr, 1000, 4096, 1);
    var kv_tx = tx.KvTx.init(testing.allocator, @src());
    defer kv_tx.deinit();
    try res.commit(4096, 1, &kv_tx);
    try testing.expectEqual(@as(usize, 1), kv_tx.staged.items.len);
    try testing.expectEqual(key.TREE_QUOTA_DELTA, kv_tx.staged.items[0].tree_id);
    const decoded = try delta_codec.decodeBatch(kv_tx.staged.items[0].value);
    try testing.expectEqual(@as(usize, 3), decoded.slice().len);

    // 3. Project now has 0 avail; arm a 4096 B pending corpse -> Local Quota Valve kicks it
    //    and reserve succeeds WITHOUT calling QMT!
    const acq_before = fake.acquires;
    valve.corpse_bytes = 4096;
    var res2 = try qsd.reserve(tr, 1000, 4096, 0);
    try testing.expectEqual(@as(u64, 1), valve.kicks);
    try testing.expectEqual(acq_before, fake.acquires);
    res2.release(); // Aborted op returns 4096 immediately to local grant!

    // 4. Root (`uid == 0`) bypasses project hard limit (even when exhausted) and still accounts into bypass_delta.
    var r_res = try qsd.reserve(tr, 0, 16_384, 1);
    try r_res.commit(16_384, 1, null);
    const p_cell = try qsd.getOrCreateCell(types.QuotaKey.project(7));
    try testing.expectEqual(@as(i64, 16_384), p_cell.bypass_dbytes.load(.acquire));
}

test "QuotaSyncTracker drains strictly in contiguous seq order across out-of-order lane completions" {
    var tr = QuotaSyncTracker.init(testing.allocator);
    defer tr.deinit();

    try tr.registerWindow(testing.io, 10);
    try tr.registerWindow(testing.io, 11);
    try tr.registerWindow(testing.io, 12);

    const b10 = types.QuotaDeltaBatch.forTriplet(.{ .uid = 1, .gid = 1, .projid = 1 }, 4096, 1);
    const b11 = types.QuotaDeltaBatch.forTriplet(.{ .uid = 1, .gid = 1, .projid = 1 }, 8192, 1);
    const b12 = types.QuotaDeltaBatch.forTriplet(.{ .uid = 1, .gid = 1, .projid = 1 }, -4096, 0);

    // Complete 12 and 11 out of order before 10: safe_seq MUST stay 0!
    try tr.completeWindow(testing.io, 12, true, &b12);
    try tr.completeWindow(testing.io, 11, true, &b11);
    try testing.expectEqual(@as(u64, 0), tr.safeSeq(testing.io));
    const snap0 = try tr.takeSnapshot(testing.io);
    defer testing.allocator.free(snap0.items);
    try testing.expectEqual(@as(u64, 0), snap0.safe_seq);
    try testing.expectEqual(@as(usize, 0), snap0.items.len);

    // Now complete 10 -> all three (10, 11, 12) drain in order and safe_seq jumps to 12!
    try tr.completeWindow(testing.io, 10, true, &b10);
    try testing.expectEqual(@as(u64, 12), tr.safeSeq(testing.io));
    const snap1 = try tr.takeSnapshot(testing.io);
    defer testing.allocator.free(snap1.items);
    try testing.expectEqual(@as(u64, 12), snap1.safe_seq);
    try testing.expectEqual(@as(usize, 3), snap1.items.len);
    for (snap1.items) |it| {
        try testing.expectEqual(@as(i64, 8192), it.dbytes); // 4096 + 8192 - 4096
        try testing.expectEqual(@as(i64, 2), it.dinodes);
    }
}
