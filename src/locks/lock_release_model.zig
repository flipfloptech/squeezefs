//! MODEL (charter §9; decision 0005 §6, §7): the next holder of a lock sees
//! what the last holder wrote, whether that one unlocked or died. Explored by
//! `src/model/explorer.zig`.
//!
//! X holds the lock, writes 1 (acknowledged, parked in its mount), makes it
//! durable in its own journal (the application's fsync), LANDS it (visible to
//! other mounts), then releases. The DEATH thread kills X at any moment, fences it
//! off the devices, recovers it (its durable write becomes visible), then
//! drops its locks. The ZOMBIE is a device write X issued before it died,
//! arriving late; the fence refuses it. Y takes the lock once it is free, reads,
//! writes 2 and reads back.
//!
//! Holds: Y reads 1 if X released or synced, and then reads its own 2.
//! Weakenings: `.release_before_land`, `.drop_before_recovery`,
//! `.drop_before_fence` (the zombie lands on top of Y's write).

const std = @import("std");
const explorer = @import("../model/explorer.zig");

pub const Weakening = enum { none, release_before_land, drop_before_recovery, drop_before_fence };

pub fn LockRelease(comptime weakening: Weakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 4;
        const x_t = 0;
        const death_t = 1;
        const zombie_t = 2;
        const y_t = 3;

        const Xact = enum(u8) { write, sync, land, release };
        const x_program: [4]Xact = if (weakening == .release_before_land)
            .{ .write, .sync, .release, .land }
        else
            .{ .write, .sync, .land, .release };

        const Dact = enum(u8) { kill, fence, recover, drop };
        const d_program: [4]Dact = switch (weakening) {
            .drop_before_recovery => .{ .kill, .fence, .drop, .recover },
            .drop_before_fence => .{ .kill, .drop, .fence, .recover },
            else => .{ .kill, .fence, .recover, .drop },
        };

        const Ypc = enum(u8) { acquire, read, write, read_back, done };

        visible: u8 = 0,
        written: bool = false,
        durable: bool = false,
        landed: bool = false,
        x_holds: bool = true,
        x_released: bool = false,
        dead: bool = false,
        fenced: bool = false,
        zombie_done: bool = false,
        xpc: u8 = 0,
        dpc: u8 = 0,
        ypc: Ypc = .acquire,
        /// What Y may rely on: X released, or synced before it died.
        owed: bool = false,
        stale_read: bool = false,
        overwritten: bool = false,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                x_t => self.dead or self.xpc == x_program.len,
                death_t => self.dpc == d_program.len,
                zombie_t => self.zombie_done,
                y_t => self.ypc == .done,
                else => unreachable,
            };
        }

        pub fn step(self: *Self, t: usize) void {
            switch (t) {
                x_t => {
                    switch (x_program[self.xpc]) {
                        .write => self.written = true,
                        .sync => self.durable = true,
                        .land => {
                            self.visible = 1;
                            self.landed = true;
                        },
                        .release => {
                            self.x_holds = false;
                            self.x_released = true;
                        },
                    }
                    self.xpc += 1;
                },
                death_t => {
                    switch (d_program[self.dpc]) {
                        .kill => self.dead = true,
                        .fence => self.fenced = true,
                        .recover => if (self.durable and self.visible == 0) {
                            self.visible = 1;
                        },
                        .drop => self.x_holds = false,
                    }
                    self.dpc += 1;
                },
                zombie_t => if (self.dead) {
                    if (self.written and !self.landed and !self.fenced) self.visible = 1;
                    self.zombie_done = true;
                },
                y_t => switch (self.ypc) {
                    .acquire => if (!self.x_holds) {
                        self.owed = self.x_released or self.durable;
                        self.ypc = .read;
                    },
                    .read => {
                        if (self.owed and self.visible != 1) self.stale_read = true;
                        self.ypc = .write;
                    },
                    .write => {
                        self.visible = 2;
                        self.ypc = .read_back;
                    },
                    .read_back => {
                        if (self.visible != 2) self.overwritten = true;
                        self.ypc = .done;
                    },
                    .done => unreachable,
                },
                else => unreachable,
            }
        }

        pub fn invariant(self: *const Self) !void {
            if (self.stale_read) return error.NextHolderReadOldData;
            if (self.overwritten) return error.DeadHolderWroteUnderTheLock;
        }

        pub fn final(_: *const Self) !void {}

        pub fn stuck(_: *const Self) !void {
            return error.NextHolderStranded;
        }
    };
}

/// The invariant a weakening breaks, by name: two of them would otherwise be
/// indistinguishable from each other.
fn expectBreaks(comptime weakening: Weakening, expected: anyerror) !void {
    const M = LockRelease(weakening);
    var report: explorer.Report = undefined;
    try std.testing.expectError(error.InvariantViolated, explorer.explore(M, std.testing.allocator, .{}, &report));
    defer std.testing.allocator.free(report.schedule);
    try std.testing.expectEqual(expected, explorer.replayError(M, report.schedule));
}

test "the next holder reads the last holder's writes, unlocked or dead; releasing before landing, dropping a dead member's locks before its recovery or before its fence each fail (decision 0005 §6)" {
    try explorer.expectHolds(LockRelease(.none), .{});
    try expectBreaks(.release_before_land, error.NextHolderReadOldData);
    try expectBreaks(.drop_before_recovery, error.NextHolderReadOldData);
    try explorer.expectFails(LockRelease(.drop_before_fence), .{}, error.InvariantViolated);
}

test "the lock-release model's state count (the evidence note's row)" {
    var report: explorer.Report = undefined;
    try explorer.explore(LockRelease(.none), std.testing.allocator, .{}, &report);
    std.debug.print("\nmodel LockRelease: {d} states, depth {d}\n", .{ report.states, report.max_depth_seen });
    try std.testing.expect(report.states > 10);
}
