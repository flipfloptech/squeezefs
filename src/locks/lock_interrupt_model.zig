//! MODEL (charter §9; decision 0005 §4.6): a FUSE interrupt racing the
//! registration of the wait it interrupts. Ring interrupts arrive on
//! `/dev/fuse` at the sideband thread while a ring worker still registers the
//! wait. Explored by `src/model/explorer.zig`.
//!
//! A Dekker pair with explicit store buffers. The WORKER stores the wait, fences,
//! then looks for an early interrupt; the SIDEBAND stores the interrupt, fences,
//! then looks for the wait. Whoever finds both claims the wait (one CAS) and
//! answers it. The two DRAIN threads empty a store buffer at any moment.
//!
//! Holds: the wait is answered exactly once. Weakenings: `.no_recheck` (the
//! worker does not look after registering), `.no_fence` (neither store need be
//! visible before the look), `.look_first` (the sideband looks for the wait
//! before it records the interrupt).

const std = @import("std");
const explorer = @import("../model/explorer.zig");

pub const Weakening = enum { none, no_recheck, no_fence, look_first };

pub fn LockInterrupt(comptime weakening: Weakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 4;
        const worker_t = 0;
        const sideband_t = 1;

        const Pc = enum(u8) { store, fence, look, claim, done };
        const Store = enum(u8) { none, buffered, visible };

        /// Indexed by thread: the wait (worker's), the interrupt (sideband's).
        stored: [2]Store = @splat(.none),
        pc: [2]Pc = .{ .store, if (weakening == .look_first) .look else .store },
        claimed: bool = false,
        answers: u8 = 0,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                worker_t, sideband_t => self.pc[t] == .done,
                else => self.pc[t - 2] == .done and self.stored[t - 2] != .buffered,
            };
        }

        pub fn step(self: *Self, t: usize) void {
            if (t >= 2) {
                if (self.stored[t - 2] == .buffered) self.stored[t - 2] = .visible;
                return;
            }
            const looks_first = weakening == .look_first and t == sideband_t;
            switch (self.pc[t]) {
                .store => {
                    self.stored[t] = .buffered;
                    self.pc[t] = if (looks_first) .done else if (weakening == .no_fence) .look else .fence;
                },
                .fence => {
                    self.stored[t] = .visible;
                    self.pc[t] = if (weakening == .no_recheck and t == worker_t) .done else .look;
                },
                .look => self.pc[t] = if (self.stored[1 - t] == .visible) .claim else if (looks_first) .store else .done,
                .claim => {
                    if (!self.claimed) {
                        self.claimed = true;
                        self.answers += 1;
                    }
                    self.pc[t] = .done;
                },
                .done => unreachable,
            }
        }

        pub fn invariant(self: *const Self) !void {
            if (self.answers > 1) return error.AnsweredTwice;
        }

        pub fn final(self: *const Self) !void {
            if (self.answers != 1) return error.InterruptLost;
        }
    };
}

test "an interrupt racing the registration of its wait is never lost and answered once; no re-check, no fence and looking before recording each lose it (decision 0005 §4.6)" {
    try explorer.expectHolds(LockInterrupt(.none), .{});
    try explorer.expectFails(LockInterrupt(.no_recheck), .{}, error.FinalViolated);
    try explorer.expectFails(LockInterrupt(.no_fence), .{}, error.FinalViolated);
    try explorer.expectFails(LockInterrupt(.look_first), .{}, error.FinalViolated);
}

test "the lock-interrupt model's state count (the evidence note's row)" {
    var report: explorer.Report = undefined;
    try explorer.explore(LockInterrupt(.none), std.testing.allocator, .{}, &report);
    std.debug.print("\nmodel LockInterrupt: {d} states, depth {d}\n", .{ report.states, report.max_depth_seen });
    try std.testing.expect(report.states > 10);
}
