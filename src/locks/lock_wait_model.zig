//! MODEL (charter §9; decision 0005 §4.5, §4.7, §5.3): one blocked lock call
//! against its grant, a signal, one restart of the call (the recycle), and a
//! delayed duplicate of its first request. Explored by `src/model/explorer.zig`.
//!
//! H holds byte 1. The client's owner already holds byte 0 and asks for bytes
//! 0–1, so its grant MERGES. Threads: H (unlocks, granting the waiter); the
//! CLIENT (sends, waits, returns from a restart under the same wait and a new
//! seq, then unlocks byte 1); the SIGNAL (cancels a waiting call, or ends one
//! caught mid-restart, which then never returns); the RECYCLER (one restart);
//! the TIMER (drops a restarting wait whose call did not return); the
//! DUPLICATE (the first request, delivered again at any later moment).
//!
//! Holds: at the end the owner has byte 0, nobody has byte 1, no wait is left
//! and the call returned. Weakenings: `.undo_merged_grant` (a cancel that lost
//! to the grant takes the request back: byte 0 goes with it), `.no_seq` (the
//! duplicate runs: byte 1 is locked for a call long gone), `.grant_in_gap` (a
//! restarting wait is granted; its call never returns to own the lock).

const std = @import("std");
const explorer = @import("../model/explorer.zig");

pub const Weakening = enum { none, undo_merged_grant, no_seq, grant_in_gap };

pub fn LockWait(comptime weakening: Weakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 6;
        const holder_t = 0;
        const client_t = 1;
        const signal_t = 2;
        const recycler_t = 3;
        const timer_t = 4;
        const duplicate_t = 5;

        const Wait = enum(u8) { none, queued, restarting };
        const Cpc = enum(u8) { send, blocked, restarting, holds, done };

        // The authority.
        byte0: bool = true,
        byte1: bool = false,
        h_byte1: bool = true,
        wait: Wait = .none,
        last_seq: u8 = 0,
        grant_sent: bool = false,
        // The client.
        cpc: Cpc = .send,
        seq: u8 = 0,
        signalled: bool = false,
        recycled: bool = false,
        duplicated: bool = false,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                holder_t => !self.h_byte1,
                client_t => self.cpc == .done,
                signal_t => self.signalled,
                recycler_t => self.recycled,
                timer_t => self.wait != .restarting,
                duplicate_t => self.duplicated,
                else => unreachable,
            };
        }

        /// The authority runs the lock request; true = granted.
        fn runLock(self: *Self, seq: u8) bool {
            self.last_seq = @max(self.last_seq, seq);
            if (self.h_byte1) {
                self.wait = .queued;
                return false;
            }
            self.wait = .none;
            self.byte0 = true;
            self.byte1 = true;
            return true;
        }

        fn send(self: *Self) void {
            self.seq += 1;
            self.cpc = if (self.runLock(self.seq)) .holds else .blocked;
        }

        pub fn step(self: *Self, t: usize) void {
            switch (t) {
                holder_t => {
                    self.h_byte1 = false;
                    if (self.wait == .queued or (weakening == .grant_in_gap and self.wait == .restarting)) {
                        _ = self.runLock(self.last_seq);
                        self.grant_sent = true;
                    }
                },
                client_t => switch (self.cpc) {
                    .send, .restarting => self.send(),
                    .blocked => if (self.grant_sent) {
                        self.cpc = .holds;
                    },
                    .holds => {
                        self.seq += 1;
                        self.last_seq = self.seq;
                        self.byte1 = false;
                        self.cpc = .done;
                    },
                    .done => unreachable,
                },
                signal_t => {
                    self.signalled = true;
                    switch (self.cpc) {
                        .blocked => if (self.wait != .none) {
                            self.wait = .none;
                            self.cpc = .done;
                        } else if (weakening == .undo_merged_grant) {
                            self.byte0 = false;
                            self.byte1 = false;
                            self.cpc = .done;
                        } else {
                            self.cpc = .holds;
                        },
                        .restarting => self.cpc = .done,
                        .send, .holds, .done => {},
                    }
                },
                recycler_t => {
                    self.recycled = true;
                    if (self.cpc == .blocked and self.wait == .queued) {
                        self.wait = .restarting;
                        self.cpc = .restarting;
                    }
                },
                timer_t => self.wait = .none,
                duplicate_t => if (self.seq >= 1) {
                    self.duplicated = true;
                    if (weakening == .no_seq or 1 > self.last_seq) _ = self.runLock(1);
                },
                else => unreachable,
            }
        }

        pub fn invariant(self: *const Self) !void {
            if (self.byte1 and self.h_byte1) return error.TwoHolders;
            if (self.cpc == .holds and !self.byte1) return error.LockLost;
        }

        pub fn final(self: *const Self) !void {
            if (!self.byte0) return error.OlderLockLost;
            if (self.byte1) return error.LockWithoutACall;
            if (self.wait != .none) return error.WaitWithoutACall;
        }

        pub fn stuck(_: *const Self) !void {
            return error.CallStranded;
        }
    };
}

test "a blocked lock call against grant, signal, restart and duplicate: no lock lost, none left behind, never stranded; undoing a merged grant, dropping the seq and granting mid-restart each fail (decision 0005 §10)" {
    try explorer.expectHolds(LockWait(.none), .{});
    try explorer.expectFails(LockWait(.undo_merged_grant), .{}, error.FinalViolated);
    try explorer.expectFails(LockWait(.no_seq), .{}, error.FinalViolated);
    try explorer.expectFails(LockWait(.grant_in_gap), .{}, error.FinalViolated);
}

test "the lock-wait model's state count (the evidence note's row)" {
    var report: explorer.Report = undefined;
    try explorer.explore(LockWait(.none), std.testing.allocator, .{}, &report);
    std.debug.print("\nmodel LockWait: {d} states, depth {d}\n", .{ report.states, report.max_depth_seen });
    try std.testing.expect(report.states > 10);
}
