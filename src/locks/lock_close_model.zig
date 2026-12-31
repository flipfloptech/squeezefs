//! MODEL (charter §9; decision 0005 §4.8): a lock whose file is closed never
//! refuses a caller that asks after the close, although RELEASE is sent
//! asynchronously. Explored by `src/model/explorer.zig`.
//!
//! The APP locks through an `fh`, writes, and closes: the kernel's final `fput`
//! marks the `fh` if the daemon has entered it, and close(2) returns. RELEASE
//! reaches the daemon at any time after that. The CALLER tries the lock once
//! the close returned: refused by the table, it asks whether the holder's
//! file is still open, and if not it does RELEASE's work itself and asks again.
//!
//! The daemon's table and its `fh` records share one lock, so releasing a lock
//! and forgetting its `fh` are one step. The landing runs outside that lock, and
//! so do the read of a mark and its removal after the record's: no mark means an
//! open file only while the record is there.
//!
//! Holds: the caller is granted, it reads what the app wrote, and the lock is
//! released once. Weakenings: `.no_verify` (the caller believes the table),
//! `.mark_alone` (it takes a missing mark for an open file), `.enter_late` (the
//! `fh` is entered after the lock was answered), `.release_before_land`.

const std = @import("std");
const explorer = @import("../model/explorer.zig");

pub const Weakening = enum { none, no_verify, mark_alone, enter_late, release_before_land };

pub fn LockClose(comptime weakening: Weakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 4;
        const app_t = 0;
        const release_t = 1;
        const caller_t = 2;
        /// The daemon's late entry of the `fh` (`.enter_late` alone).
        const enter_t = 3;

        const App = enum(u8) { enter, lock, write, close, done };
        const Rel = enum(u8) { first, second, unmark, done };
        const Call = enum(u8) { ask, read_mark, judge, first, second, unmark, done };

        app: App = if (weakening == .enter_late) .lock else .enter,
        rel: Rel = .first,
        call: Call = .ask,
        late_entered: bool = weakening != .enter_late,

        held: bool = false,
        /// The daemon's record of the `fh`, and the kernel's mark on it.
        recorded: bool = false,
        marked: bool = false,
        landed: bool = false,
        releases: u8 = 0,
        refused: bool = false,
        stale: bool = false,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                app_t => self.app == .done,
                release_t => self.rel == .done,
                caller_t => self.call == .done,
                enter_t => self.late_entered,
                else => unreachable,
            };
        }

        fn enter(self: *Self) void {
            self.recorded = true;
        }

        /// Under the daemon's lock: whoever still finds the record releases,
        /// and removes the mark next (true).
        fn release(self: *Self) bool {
            if (!self.recorded) return false;
            self.recorded = false;
            if (self.held) {
                self.held = false;
                self.releases += 1;
            }
            return true;
        }

        pub fn step(self: *Self, t: usize) void {
            switch (t) {
                app_t => switch (self.app) {
                    .enter => {
                        self.enter();
                        self.app = .lock;
                    },
                    .lock => {
                        self.held = true;
                        self.app = .write;
                    },
                    .write => self.app = .close,
                    .close => {
                        if (self.recorded) self.marked = true;
                        self.app = .done;
                    },
                    .done => unreachable,
                },
                enter_t => if (self.held) {
                    self.enter();
                    self.late_entered = true;
                },
                release_t => if (self.app == .done) switch (self.rel) {
                    .first => {
                        if (weakening == .release_before_land) _ = self.release() else self.landed = true;
                        self.rel = .second;
                    },
                    .second => if (weakening == .release_before_land) {
                        self.landed = true;
                        self.rel = .done;
                    } else {
                        self.rel = if (self.release()) .unmark else .done;
                    },
                    .unmark => {
                        self.marked = false;
                        self.rel = .done;
                    },
                    .done => unreachable,
                },
                caller_t => if (self.app == .done) switch (self.call) {
                    .ask => if (!self.held) {
                        self.stale = !self.landed;
                        self.call = .done;
                    } else if (weakening == .no_verify) {
                        self.refused = true;
                        self.call = .done;
                    } else {
                        self.call = .read_mark;
                    },
                    .read_mark => if (self.marked) {
                        self.call = .first;
                    } else if (weakening == .mark_alone) {
                        self.refused = true;
                        self.call = .done;
                    } else {
                        self.call = .judge;
                    },
                    // Under the daemon's lock.
                    .judge => if (self.recorded) {
                        self.refused = true;
                        self.call = .done;
                    } else {
                        self.call = .ask;
                    },
                    .first => {
                        if (weakening == .release_before_land) _ = self.release() else self.landed = true;
                        self.call = .second;
                    },
                    .second => if (weakening == .release_before_land) {
                        self.landed = true;
                        self.call = .ask;
                    } else {
                        self.call = if (self.release()) .unmark else .ask;
                    },
                    .unmark => {
                        self.marked = false;
                        self.call = .ask;
                    },
                    .done => unreachable,
                },
                else => unreachable,
            }
        }

        pub fn invariant(self: *const Self) !void {
            if (self.refused) return error.RefusedForAClosedFile;
            if (self.stale) return error.CallerReadOldData;
            if (self.releases > 1) return error.ReleasedTwice;
        }

        pub fn final(self: *const Self) !void {
            if (self.held or self.releases != 1) return error.LockStranded;
        }
    };
}

/// The invariant a weakening breaks, by name.
fn expectBreaks(comptime weakening: Weakening, expected: anyerror) !void {
    const M = LockClose(weakening);
    var report: explorer.Report = undefined;
    try std.testing.expectError(error.InvariantViolated, explorer.explore(M, std.testing.allocator, .{}, &report));
    defer std.testing.allocator.free(report.schedule);
    try std.testing.expectEqual(expected, explorer.replayError(M, report.schedule));
}

test "a caller after a close is never refused for the closed file and reads its writes; believing the table, taking a missing mark for an open file, entering the fh late or releasing before landing each fail (decision 0005 §4.8)" {
    try explorer.expectHolds(LockClose(.none), .{});
    try expectBreaks(.no_verify, error.RefusedForAClosedFile);
    try expectBreaks(.mark_alone, error.RefusedForAClosedFile);
    try expectBreaks(.enter_late, error.RefusedForAClosedFile);
    try expectBreaks(.release_before_land, error.CallerReadOldData);
}

test "the lock-close model's state count (the evidence note's row)" {
    var report: explorer.Report = undefined;
    try explorer.explore(LockClose(.none), std.testing.allocator, .{}, &report);
    std.debug.print("\nmodel LockClose: {d} states, depth {d}\n", .{ report.states, report.max_depth_seen });
    try std.testing.expect(report.states > 10);
}
