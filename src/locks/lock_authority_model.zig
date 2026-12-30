//! MODEL (charter §9; decision 0005 §7): one exclusive lock across the loss of
//! its authority. Explored by `src/model/explorer.zig`.
//!
//! A leases the slot at g 1, B takes it over at g 2. Clients: L, a process on
//! A's own node; R, a remote mount that asks A; S, a remote mount that asks B.
//! Threads: the CLOCK (A parks at `T_self`, then is evicted, fenced and
//! recovered at `T_owner`; the lease margin is what makes them two steps in
//! this order); SERVE L and SERVE R (A takes the lock in its table, makes the
//! slot's `locks_present` bit durable, then grants, which a parked authority
//! never does); DELIVER (A's grant reaches R, possibly late); REBUILD (B, after
//! the eviction, reads the bit; if set it asks R and S for their locks and
//! opens when both answered); ANSWER R and ANSWER S (each notes g 2, and from
//! then on ignores A); SERVE S (B grants S once open and free).
//!
//! L's lock ends with A's eviction (its handles answer EIO), so S may follow it.
//!
//! Holds: no grant is accepted while another client holds the lock, and S is
//! refused only for R. Weakenings: `.grant_while_parked`, `.open_early` (B opens
//! before every answer), `.no_g_check` (R accepts A's late grant after
//! answering B), `.bit_after_grant` (B finds no bit and rebuilds nothing).

const std = @import("std");
const explorer = @import("../model/explorer.zig");

pub const Weakening = enum { none, grant_while_parked, open_early, no_g_check, bit_after_grant };

pub fn LockAuthority(comptime weakening: Weakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 8;
        const clock_t = 0;
        const serve_l_t = 1;
        const serve_r_t = 2;
        const deliver_t = 3;
        const rebuild_t = 4;
        const answer_r_t = 5;
        const answer_s_t = 6;
        const serve_s_t = 7;

        const Serve = enum(u8) { take, bit, grant, done };
        const Clock = enum(u8) { serving, parked, evicted };
        const Message = enum(u8) { none, sent, consumed };
        const Rebuild = enum(u8) { read_bit, wait_answers, open };

        clock: Clock = .serving,
        /// A's table: free, or taken by L or R.
        a_taken: bool = false,
        bit: bool = false,
        /// L's and R's requests at A.
        serve: [2]Serve = @splat(.take),
        grant_to_r: Message = .none,
        rebuild: Rebuild = .read_bit,
        asked: bool = false,
        answered: [2]bool = @splat(false),
        /// B's table: R's lock as R reported it.
        b_has_r: bool = false,
        l_holds: bool = false,
        r_holds: bool = false,
        s_holds: bool = false,
        r_seen_g2: bool = false,
        double_grant: bool = false,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                clock_t => self.clock == .evicted,
                serve_l_t, serve_r_t => self.serve[t - serve_l_t] == .done,
                deliver_t => self.grant_to_r == .consumed or (self.grant_to_r == .none and self.serve[1] == .done),
                rebuild_t => self.rebuild == .open,
                // B asks nobody when it finds no bit.
                answer_r_t, answer_s_t => self.answered[t - answer_r_t] or (self.rebuild == .open and !self.asked),
                serve_s_t => self.s_holds or (self.rebuild == .open and self.b_has_r),
                else => unreachable,
            };
        }

        fn othersHold(self: *const Self, comptime me: enum { l, r, s }) bool {
            const l = self.l_holds and self.clock != .evicted;
            return switch (me) {
                .l => self.r_holds or self.s_holds,
                .r => l or self.s_holds,
                .s => l or self.r_holds,
            };
        }

        fn stepServe(self: *Self, i: usize) void {
            const pc = &self.serve[i];
            const late_bit = weakening == .bit_after_grant;
            switch (pc.*) {
                .take => if (self.a_taken or self.clock != .serving) {
                    pc.* = .done;
                } else {
                    self.a_taken = true;
                    pc.* = if (late_bit) .grant else .bit;
                },
                .bit => {
                    // The page of an evicted appender is fenced.
                    if (self.clock != .evicted) self.bit = true;
                    pc.* = if (late_bit) .done else .grant;
                },
                .grant => {
                    pc.* = if (late_bit) .bit else .done;
                    if (self.clock != .serving and weakening != .grant_while_parked) return;
                    if (i == 0) {
                        if (self.othersHold(.l)) self.double_grant = true;
                        self.l_holds = true;
                    } else self.grant_to_r = .sent;
                },
                .done => unreachable,
            }
        }

        pub fn step(self: *Self, t: usize) void {
            switch (t) {
                clock_t => self.clock = if (self.clock == .serving) .parked else .evicted,
                serve_l_t, serve_r_t => self.stepServe(t - serve_l_t),
                deliver_t => if (self.grant_to_r == .sent) {
                    self.grant_to_r = .consumed;
                    if (self.r_seen_g2 and weakening != .no_g_check) return;
                    if (self.othersHold(.r)) self.double_grant = true;
                    self.r_holds = true;
                },
                rebuild_t => switch (self.rebuild) {
                    .read_bit => if (self.clock == .evicted) {
                        self.asked = self.bit;
                        self.rebuild = if (self.bit) .wait_answers else .open;
                    },
                    .wait_answers => if (weakening == .open_early or (self.answered[0] and self.answered[1])) {
                        self.rebuild = .open;
                    },
                    .open => unreachable,
                },
                answer_r_t => if (self.asked) {
                    self.answered[0] = true;
                    self.r_seen_g2 = true;
                    self.b_has_r = self.r_holds;
                },
                answer_s_t => if (self.asked) {
                    self.answered[1] = true;
                },
                serve_s_t => if (self.rebuild == .open and !self.b_has_r) {
                    if (self.othersHold(.s)) self.double_grant = true;
                    self.s_holds = true;
                },
                else => unreachable,
            }
        }

        pub fn invariant(self: *const Self) !void {
            if (self.double_grant) return error.TwoHolders;
        }

        pub fn final(self: *const Self) !void {
            if (!self.s_holds and !self.r_holds) return error.RefusedForNobody;
        }

        pub fn stuck(_: *const Self) !void {
            return error.RequestStranded;
        }
    };
}

test "one lock across its authority's park, eviction and rebuild: never two holders, never refused for nobody; granting while parked, opening before every answer, skipping the g check and setting the bit after the grant each fail (decision 0005 §7)" {
    try explorer.expectHolds(LockAuthority(.none), .{});
    try explorer.expectFails(LockAuthority(.grant_while_parked), .{}, error.InvariantViolated);
    try explorer.expectFails(LockAuthority(.open_early), .{}, error.InvariantViolated);
    try explorer.expectFails(LockAuthority(.no_g_check), .{}, error.InvariantViolated);
    try explorer.expectFails(LockAuthority(.bit_after_grant), .{}, error.InvariantViolated);
}

test "the lock-authority model's state count (the evidence note's row)" {
    var report: explorer.Report = undefined;
    try explorer.explore(LockAuthority(.none), std.testing.allocator, .{}, &report);
    std.debug.print("\nmodel LockAuthority: {d} states, depth {d}\n", .{ report.states, report.max_depth_seen });
    try std.testing.expect(report.states > 10);
}
