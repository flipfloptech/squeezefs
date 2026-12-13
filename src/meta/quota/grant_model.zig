//! Standalone, dependency-free exhaustive concurrency models for the lock-free
//! quota grant / recall / rollback / failover-watermark cores (charter §9).
//!
//! Explored exhaustively with `src/model/explorer.zig` (`expectHolds`). Every
//! model ships with its weakenings proven to fail (`expectFails`):
//! 1. `GrantRecallModel`: strict 0 hard overage (`true_used + Σ grants <= HARD`),
//!    instant cross-node credit reuse via on-demand `QuotaRecall` + corpse valve,
//!    and quiescence/cycle-freeness (`stuck`).
//!    - Weakening `recall_enabled = false` fails `FinalViolated` (spurious EDQUOT).
//!    - Weakening `kick_corpses_on_recall = false` fails `FinalViolated` (delete delay).
//! 2. `LocalCasModel`: two writers on one QSD racing lock-free CAS consume on
//!    `grant_avail` with store-buffered visibility.
//!    - Weakening `atomic_cas = false` fails `InvariantViolated` (hard overage).
//! 3. `TripletReserveModel`: two writers reserving `(User, Group, Project)` in
//!    canonical `U → G → P` order with partial failure and atomic rollback.
//!    - Weakening `rollback_on_fail = false` fails `FinalViolated` (grant leak).
//! 4. `FailoverWatermarkModel`: out-of-order parallel journal lane completions,
//!    contiguous `safe_seq` watermark, idempotent `QuotaSync` retry after lost
//!    reply, and crash replay strictly above `ckpt_seq`.
//!    - Weakening `contiguous_watermark = false` fails `FinalViolated` (missed delta).
//!    - Weakening `idempotent_sync = false` fails `FinalViolated` (double-counted delta).

const std = @import("std");
const explorer = @import("../../model/explorer.zig");

// ---------------------------------------------------------------------------
// Model 1: Strict 0-overage & instant recall + corpse valve across 2 QSDs.
// ---------------------------------------------------------------------------

pub const GrantRecallCfg = struct {
    recall_enabled: bool = true,
    kick_corpses_on_recall: bool = true,
    /// Ordering law in `Qsd.credit`: decrement `grant_dbytes` BEFORE adding to
    /// `bytes_avail` (paired with `handleRecall` swapping `bytes_avail` BEFORE
    /// `grant_dbytes`). Weakening to `false` causes phantom grant return & underflow.
    credit_delta_first: bool = true,
    /// QMT conservation law in `updateAppenderGrantLocked`: upsert a grant row
    /// when a peer at `cur == 0` sends a negative `grant_delta` (local delete reuse).
    /// Weakening to `false` causes QMT to double-grant past `HARD`.
    qmt_upsert_grant_on_neg: bool = true,
};

pub fn GrantRecallModel(comptime cfg: GrantRecallCfg) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 3; // 0 = QSD 0 local delete/unlink, 1 = QSD 1 writer + QMT, 2 = QSD 0 recall responder
        const HARD: u8 = 2;

        // Ground truth on disk + pending corpses: 2 files initially committed on QSD 0.
        // File A is destroyed locally by Thread 0 (2-step atomic credit);
        // File B is unlinked by Thread 0 into `corpse_pending` (reclaimed by recall valve).
        true_committed: u8 = 2,
        corpse_pending: u8 = 0,
        credit_in_transit: u8 = 0,

        // QMT authoritative ledger: all 2 units committed, 0 idle grants held.
        qmt_used: u8 = 2,
        qmt_granted: [2]u8 = .{ 0, 0 },
        grant_underflow: bool = false,

        // Local QSD state.
        grant_avail: [2]u8 = .{ 0, 0 },
        unsynced_delta: [2]i8 = .{ 0, 0 },

        // Recall wire handshake (QMT -> QSD 0 -> QMT), responder runs 3 atomic steps.
        recall_req: bool = false,
        recall_ack: bool = false,
        recall_ret_unused: u8 = 0,
        recall_ret_delta: i8 = 0,
        last_recall_pc0: u8 = 255,
        post_delete_recalls: u8 = 0,

        // Outcomes & program counters.
        b_succeeded: bool = false,
        b_edquot: bool = false,
        pc: [3]u8 = .{ 0, 0, 0 },

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                0 => self.pc[0] == 3,
                1 => self.pc[1] == 3,
                2 => self.pc[1] == 3 and !self.recall_req and self.pc[2] == 0,
                else => unreachable,
            };
        }

        pub fn step(self: *Self, t: usize) void {
            switch (t) {
                // Thread 0: QSD 0 unlinks File B (corpse) and locally destroys File A (2 atomic steps).
                0 => switch (self.pc[0]) {
                    0 => {
                        // Unlink File B -> pending corpse waiting for Local Quota Valve.
                        self.corpse_pending += 1;
                        self.pc[0] = 1;
                    },
                    1 => {
                        // Destroy File A (step 1 of 2): commit delete on disk + first atomic update.
                        self.true_committed -= 1;
                        if (cfg.credit_delta_first) {
                            self.unsynced_delta[0] -= 1;
                            self.credit_in_transit = 1;
                        } else {
                            self.grant_avail[0] += 1;
                        }
                        self.pc[0] = 2;
                    },
                    2 => {
                        // Destroy File A (step 2 of 2): second atomic update.
                        if (cfg.credit_delta_first) {
                            self.grant_avail[0] += 1;
                            self.credit_in_transit = 0;
                        } else {
                            self.unsynced_delta[0] -= 1;
                        }
                        self.pc[0] = 3;
                    },
                    else => {},
                },
                // Thread 1: Writer B on QSD 1 wants 2 units; runs concurrently with Thread 0!
                1 => switch (self.pc[1]) {
                    0 => {
                        const need = 2 - self.grant_avail[1];
                        const avail = HARD -| (self.qmt_used + self.qmt_granted[0] + self.qmt_granted[1]);
                        if (avail >= need) {
                            self.qmt_granted[1] += need;
                            self.grant_avail[1] += need;
                            self.pc[1] = 2;
                        } else if (cfg.recall_enabled) {
                            // Allow at most one recall per pre-completion pc[0] (so we explore
                            // recalls at every atomic boundary of Thread 0 without cycling),
                            // and at most 2 recalls after Thread 0 finishes deleting.
                            if (self.pc[0] < 3 and self.last_recall_pc0 == self.pc[0]) return;
                            if (self.pc[0] == 3 and self.post_delete_recalls >= 2) {
                                self.b_edquot = true;
                                self.pc[1] = 3;
                                return;
                            }
                            self.last_recall_pc0 = self.pc[0];
                            if (self.pc[0] == 3) self.post_delete_recalls += 1;
                            self.recall_req = true;
                            self.pc[1] = 1;
                        } else {
                            if (self.pc[0] < 3) return;
                            self.b_edquot = true;
                            self.pc[1] = 3;
                        }
                    },
                    1 => {
                        // Await QSD 0's recall ack, fold at QMT, then acquire or retry recall.
                        if (!self.recall_ack) return;
                        self.recall_ack = false;

                        const next_used: i16 = @as(i16, self.qmt_used) + self.recall_ret_delta;
                        self.qmt_used = @intCast(@max(@as(i16, 0), next_used));

                        const cur_g: i16 = self.qmt_granted[0];
                        const next_g: i16 = cur_g - self.recall_ret_delta - self.recall_ret_unused;
                        if (next_g < 0) {
                            self.grant_underflow = true;
                            self.qmt_granted[0] = 0;
                        } else if (cfg.qmt_upsert_grant_on_neg or cur_g > 0) {
                            self.qmt_granted[0] = @intCast(next_g);
                        }
                        self.recall_ret_unused = 0;
                        self.recall_ret_delta = 0;

                        const need = 2 - self.grant_avail[1];
                        const avail = HARD -| (self.qmt_used + self.qmt_granted[0] + self.qmt_granted[1]);
                        if (avail >= need) {
                            self.qmt_granted[1] += need;
                            self.grant_avail[1] += need;
                            self.pc[1] = 2;
                        } else if (avail > 0) {
                            // Partial carve: take the available units immediately so a bug
                            // that skipped upserting qmt_granted[0] over-allocates right away.
                            self.qmt_granted[1] += avail;
                            self.grant_avail[1] += avail;
                            self.pc[1] = 0;
                        } else {
                            self.pc[1] = 0;
                        }
                    },
                    2 => {
                        // Consume 2 units on QSD 1 and commit.
                        self.grant_avail[1] -= 2;
                        self.true_committed += 2;
                        self.unsynced_delta[1] += 2;
                        self.b_succeeded = true;
                        self.pc[1] = 3;
                    },
                    else => {},
                },
                // Thread 2: QSD 0 Recall Responder (3 separate atomic steps!).
                2 => switch (self.pc[2]) {
                    0 => {
                        if (!self.recall_req) return;
                        // Step 1: Fire Local Quota Valve to destroy pending corpses.
                        if (cfg.kick_corpses_on_recall and self.corpse_pending > 0) {
                            const freed = self.corpse_pending;
                            self.corpse_pending = 0;
                            self.true_committed -= freed;
                            self.unsynced_delta[0] -= @intCast(freed);
                            self.grant_avail[0] += freed;
                        }
                        self.pc[2] = 1;
                    },
                    1 => {
                        // Step 2: Atomically swap `bytes_avail` to 0 FIRST.
                        self.recall_ret_unused = self.grant_avail[0];
                        self.grant_avail[0] = 0;
                        self.pc[2] = 2;
                    },
                    2 => {
                        // Step 3: Atomically swap `grant_dbytes` to 0 SECOND, then ack.
                        self.recall_ret_delta = self.unsynced_delta[0];
                        self.unsynced_delta[0] = 0;
                        self.recall_req = false;
                        self.recall_ack = true;
                        self.pc[2] = 0;
                    },
                    else => unreachable,
                },
                else => unreachable,
            }
        }

        pub fn invariant(self: *const Self) !void {
            if (self.grant_underflow) return error.GrantUnderflow;
            // Strict 0-overage law: durable live bytes + all idle grants + in-transit credit NEVER exceed HARD.
            const live_plus_grants: u16 = @as(u16, self.true_committed) + self.grant_avail[0] + self.grant_avail[1] + self.credit_in_transit;
            if (live_plus_grants > HARD) return error.HardOverage;
            // QMT ledger never over-commits past HARD.
            if (@as(u16, self.qmt_used) + self.qmt_granted[0] + self.qmt_granted[1] > HARD) return error.QmtHardOverage;
        }

        pub fn final(self: *const Self) !void {
            if (!self.b_succeeded or self.b_edquot) return error.SpuriousEdquotAfterDelete;
            if (self.true_committed > HARD) return error.HardOverage;
        }

        pub fn stuck(_: *const Self) !void {
            return error.RecallDeadlock;
        }
    };
}

// ---------------------------------------------------------------------------
// Model 2: Local lock-free CAS consume vs non-atomic read-then-sub race.
// ---------------------------------------------------------------------------

pub const LocalCasCfg = struct {
    atomic_cas: bool = true,
};

pub fn LocalCasModel(comptime cfg: LocalCasCfg) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 2;
        const HARD: u8 = 1;

        grant_avail: u8 = HARD,
        committed: u8 = 0,
        observed: [2]u8 = .{ 0, 0 },
        pc: [2]u8 = .{ 0, 0 },

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return self.pc[t] == 2;
        }

        pub fn step(self: *Self, t: usize) void {
            if (cfg.atomic_cas) {
                switch (self.pc[t]) {
                    0 => {
                        self.observed[t] = self.grant_avail;
                        self.pc[t] = 1;
                    },
                    1 => {
                        // Atomic CAS: succeeds iff grant_avail still equals observed and >= 1.
                        if (self.observed[t] >= 1 and self.grant_avail == self.observed[t]) {
                            self.grant_avail -= 1;
                            self.committed += 1;
                            self.pc[t] = 2;
                        } else if (self.grant_avail >= 1) {
                            self.observed[t] = self.grant_avail;
                        } else {
                            self.pc[t] = 2; // EDQUOT
                        }
                    },
                    else => {},
                }
            } else {
                // Weakening: non-atomic check-then-sub race!
                switch (self.pc[t]) {
                    0 => {
                        self.observed[t] = self.grant_avail;
                        self.pc[t] = 1;
                    },
                    1 => {
                        if (self.observed[t] >= 1) {
                            self.grant_avail -|= 1;
                            self.committed += 1;
                        }
                        self.pc[t] = 2;
                    },
                    else => {},
                }
            }
        }

        pub fn invariant(self: *const Self) !void {
            if (self.committed > HARD) return error.HardOverage;
            if (self.committed + self.grant_avail > HARD) return error.GrantAccountingDrift;
        }

        pub fn final(self: *const Self) !void {
            if (self.committed != HARD or self.grant_avail != 0) return error.ConservationBroken;
        }
    };
}

// ---------------------------------------------------------------------------
// Model 3: 3-Type Atomic Reservation & Rollback (U -> G -> P).
// ---------------------------------------------------------------------------

pub const TripletCfg = struct {
    rollback_on_fail: bool = true,
};

pub fn TripletReserveModel(comptime cfg: TripletCfg) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 2;
        // User has room 2, Group has room 2, Project has room 1 -> exactly 1 writer wins, 1 must roll back U & G!
        const CAP = [3]u8{ 2, 2, 1 };

        avail: [3]u8 = CAP,
        committed: [3]u8 = .{ 0, 0, 0 },
        held: [2][3]u8 = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } },
        pc: [2]u8 = .{ 0, 0 },

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return self.pc[t] == 5;
        }

        pub fn step(self: *Self, t: usize) void {
            switch (self.pc[t]) {
                // Reserve U, then G, then P in strict canonical order.
                0, 1, 2 => {
                    const axis = self.pc[t];
                    if (self.avail[axis] >= 1) {
                        self.avail[axis] -= 1;
                        self.held[t][axis] = 1;
                        self.pc[t] += 1;
                    } else {
                        // Partial failure -> go to rollback step 4.
                        self.pc[t] = 4;
                    }
                },
                3 => {
                    // All 3 reserved -> commit!
                    for (0..3) |axis| {
                        self.held[t][axis] = 0;
                        self.committed[axis] += 1;
                    }
                    self.pc[t] = 5;
                },
                4 => {
                    // Rollback any already-reserved axes.
                    if (cfg.rollback_on_fail) {
                        for (0..3) |axis| {
                            if (self.held[t][axis] != 0) {
                                self.avail[axis] += self.held[t][axis];
                                self.held[t][axis] = 0;
                            }
                        }
                    }
                    self.pc[t] = 5;
                },
                else => {},
            }
        }

        pub fn invariant(self: *const Self) !void {
            for (0..3) |axis| {
                const used: u8 = self.committed[axis] + self.held[0][axis] + self.held[1][axis];
                if (used > CAP[axis]) return error.HardOverage;
                if (used + self.avail[axis] != CAP[axis]) return error.ConservationBroken;
            }
        }

        pub fn final(self: *const Self) !void {
            // Exactly 1 writer committed; zero grants leaked on U, G, or P!
            for (0..3) |axis| {
                if (self.held[0][axis] != 0 or self.held[1][axis] != 0) return error.GrantLeak;
                if (self.committed[axis] != 1) return error.WrongCommitCount;
                if (self.committed[axis] + self.avail[axis] != CAP[axis]) return error.GrantLeak;
            }
        }

        pub fn stuck(_: *const Self) !void {
            return error.TripletDeadlock;
        }
    };
}

// ---------------------------------------------------------------------------
// Model 4: Out-of-order lane completion, contiguous safe_seq watermark,
// idempotent QuotaSync retry, and crash replay strictly above ckpt_seq.
// ---------------------------------------------------------------------------

pub const WatermarkCfg = struct {
    contiguous_watermark: bool = true,
    idempotent_sync: bool = true,
};

pub fn FailoverWatermarkModel(comptime cfg: WatermarkCfg) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 3; // 0 = Lane 0 (seq 1), 1 = Lane 1 (seq 2), 2 = Sync / Retry / Crash+Replay

        // Durable journal slots for seq 1 and seq 2 (each carries delta = +1).
        journal_durable: [2]bool = .{ false, false },
        // In-memory lane completion flags on appender.
        lane_done: [2]bool = .{ false, false },
        folded_into_ready: [2]bool = .{ false, false },

        // Appender QuotaSyncTracker state.
        ready_delta: u8 = 0,
        safe_seq: u8 = 0,

        // Sync in-flight payload (for modeling lost-reply retry).
        sync_sent_delta: u8 = 0,
        sync_sent_seq: u8 = 0,

        // QMT durable state (`quota_usage` + `quota_ckpt`).
        qmt_used: u8 = 0,
        qmt_ckpt: u8 = 0,

        crashed: bool = false,
        pc: [3]u8 = .{ 0, 0, 0 },

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                0 => self.pc[0] == 2 or self.crashed,
                1 => self.pc[1] == 2 or self.crashed,
                2 => self.pc[2] == 4,
                else => unreachable,
            };
        }

        pub fn step(self: *Self, t: usize) void {
            switch (t) {
                0, 1 => {
                    if (self.crashed) return;
                    const idx = t;
                    switch (self.pc[t]) {
                        0 => {
                            // Journal entry lands durably on disk.
                            self.journal_durable[idx] = true;
                            self.pc[t] = 1;
                        },
                        1 => {
                            // Conveyor completes window in RAM and updates watermark.
                            self.lane_done[idx] = true;
                            if (cfg.contiguous_watermark) {
                                // Drain contiguous prefix strictly in seq order (seq 1 then seq 2).
                                while (self.safe_seq < 2 and self.lane_done[self.safe_seq]) {
                                    self.folded_into_ready[self.safe_seq] = true;
                                    self.ready_delta += 1;
                                    self.safe_seq += 1;
                                }
                            } else {
                                // Weakening: fold out-of-order and advance safe_seq to max!
                                self.folded_into_ready[idx] = true;
                                self.ready_delta += 1;
                                const seq_num: u8 = @intCast(idx + 1);
                                if (seq_num > self.safe_seq) self.safe_seq = seq_num;
                            }
                            self.pc[t] = 2;
                        },
                        else => {},
                    }
                },
                // Thread 2: Sync -> lost reply -> retry -> crash -> replay strictly above qmt_ckpt.
                2 => switch (self.pc[2]) {
                    0 => {
                        // Snapshot (ready_delta, safe_seq) if any progress happened.
                        if (self.safe_seq == 0) {
                            // Also allow crashing before any sync happened once at least one entry is durable.
                            if (self.journal_durable[0] or self.journal_durable[1]) {
                                self.crashed = true;
                                self.pc[2] = 3;
                            }
                            return;
                        }
                        self.sync_sent_delta = self.ready_delta;
                        self.sync_sent_seq = self.safe_seq;
                        self.ready_delta = 0;
                        self.pc[2] = 1;
                    },
                    1 => {
                        // QMT receives first QuotaSync and commits durably; reply drops!
                        if (!cfg.idempotent_sync or self.sync_sent_seq > self.qmt_ckpt) {
                            self.qmt_used += self.sync_sent_delta;
                            self.qmt_ckpt = self.sync_sent_seq;
                        }
                        self.pc[2] = 2;
                    },
                    2 => {
                        // Appender retries the EXACT SAME QuotaSync after lost reply, then crashes!
                        if (!cfg.idempotent_sync or self.sync_sent_seq > self.qmt_ckpt) {
                            self.qmt_used += self.sync_sent_delta;
                            self.qmt_ckpt = self.sync_sent_seq;
                        }
                        self.crashed = true;
                        self.pc[2] = 3;
                    },
                    3 => {
                        // Crash recovery on QMT: replay durable kind-10 entries with seq > qmt_ckpt.
                        for (0..2) |idx| {
                            const seq_num: u8 = @intCast(idx + 1);
                            if (self.journal_durable[idx] and seq_num > self.qmt_ckpt) {
                                self.qmt_used += 1;
                                self.qmt_ckpt = seq_num;
                            }
                        }
                        self.pc[2] = 4;
                    },
                    else => {},
                },
                else => unreachable,
            }
        }

        pub fn invariant(_: *const Self) !void {}

        pub fn final(self: *const Self) !void {
            const true_durable: u8 = @as(u8, @intFromBool(self.journal_durable[0])) + @as(u8, @intFromBool(self.journal_durable[1]));
            if (self.qmt_used < true_durable) return error.MissedDelta;
            if (self.qmt_used > true_durable) return error.DoubleCountedDelta;
        }
    };
}

// ---------------------------------------------------------------------------
// Exhaustive exploration proofs & proven-failing weakenings.
// ---------------------------------------------------------------------------

fn checkAndReport(comptime name: []const u8, comptime Model: type) !void {
    var report: explorer.Report = undefined;
    defer if (report.schedule.len != 0) std.testing.allocator.free(report.schedule);
    try explorer.explore(Model, std.testing.allocator, .{}, &report);
    std.debug.print("  {s}: {d} states, deepest schedule {d}\n", .{ name, report.states, report.max_depth_seen });
}

test "model: GrantRecallModel holds (0 hard overage, instant delete reuse via recall + corpse valve, deadlock-free); weakenings fail" {
    try checkAndReport("quota_grant_recall", GrantRecallModel(.{}));
    // Weakening 1A: disabling on-demand recall causes spurious EDQUOT after delete.
    try explorer.expectFails(GrantRecallModel(.{ .recall_enabled = false }), .{}, error.FinalViolated);
    // Weakening 1B: omitting corpse valve kick on recall leaves deleted space stranded.
    try explorer.expectFails(GrantRecallModel(.{ .kick_corpses_on_recall = false }), .{}, error.FinalViolated);
    // Weakening 1C: incrementing bytes_avail before decrementing grant_dbytes in Qsd.credit
    // lets a concurrent recall return phantom grant and underflow QMT's grant ledger.
    try explorer.expectFails(GrantRecallModel(.{ .credit_delta_first = false }), .{}, error.InvariantViolated);
    // Weakening 1D: skipping QMT grant upsert when a peer at cur==0 sends negative grant_delta
    // lets QMT double-grant freed space past HARD while the peer still holds it locally.
    try explorer.expectFails(GrantRecallModel(.{ .qmt_upsert_grant_on_neg = false }), .{}, error.InvariantViolated);
}

test "model: LocalCasModel holds (lock-free CAS prevents local hard overage); non-atomic weakening fails" {
    try checkAndReport("quota_local_cas", LocalCasModel(.{ .atomic_cas = true }));
    try explorer.expectFails(LocalCasModel(.{ .atomic_cas = false }), .{}, error.InvariantViolated);
}

test "model: TripletReserveModel holds (canonical U->G->P order, atomic rollback, zero leaks, deadlock-free); omitting rollback fails" {
    try checkAndReport("quota_triplet_reserve", TripletReserveModel(.{ .rollback_on_fail = true }));
    try explorer.expectFails(TripletReserveModel(.{ .rollback_on_fail = false }), .{}, error.FinalViolated);
}

test "model: FailoverWatermarkModel holds (exact-once accounting across out-of-order lanes, lost-reply retry, and crash replay); weakenings fail" {
    try checkAndReport("quota_failover_watermark", FailoverWatermarkModel(.{}));
    // Weakening 4A: non-contiguous watermark skips an earlier in-flight delta after crash.
    try explorer.expectFails(FailoverWatermarkModel(.{ .contiguous_watermark = false }), .{}, error.FinalViolated);
    // Weakening 4B: non-idempotent QuotaSync double-counts after lost-reply retry.
    try explorer.expectFails(FailoverWatermarkModel(.{ .idempotent_sync = false }), .{}, error.FinalViolated);
}
