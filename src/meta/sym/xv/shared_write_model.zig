//! EXHAUSTIVE MODELS FOR CROSS-NODE SHARED-FILE SUB-BLOCK COHERENCE
//! (`MergeBlocks` conditional delta merge + `ShipWrite` fallback on conflict +
//! watched W1 token recall).
//!
//! Model 1 (`SameBlockCoherence`): three concurrent writers to DIFFERENT byte
//! slices (bits 0, 1, 2) of the SAME 4 MiB block:
//!   - Thread 0 (Holder A): local W1 in-place patch of bit 0 under holder's
//!     block lock, bumping `write_epoch`.
//!   - Thread 1 (Foreign B): reads `(binding, write_epoch, block_bytes)` via
//!     token, computes speculative CoW block with bit 1 set, sends conditional
//!     `MergeBlocks(expected_binding, expected_write_epoch, new_binding)` to
//!     Holder A; on `Conflict`, falls back to `ShipWrite(bit 1)` serialized
//!     under Holder A's block lock.
//!   - Thread 2 (Foreign C): same as B for bit 2.
//! Invariant: at completion, the block mapped by the layout holds ALL THREE
//! bits (`0b111`) — zero lost sub-block updates.
//! Weakenings proven to fail:
//!   - `blind_overwrite` (skipping `expected_binding` CAS — the pre-fix whole-
//!     layout publish): B and C clobber each other.
//!   - `no_write_epoch` (checking `expected_binding` alone without
//!     `write_epoch`): B/C clobber Holder A's W1 in-place patch.
//!
//! Model 2 (`W1Watch`): Dekker pair between Holder A's W1 in-place patch
//! (`write_epoch` bump → SeqCst fence → read `watch`) and Token Grant G
//! (`watch` raise → SeqCst fence → read `write_epoch`), with explicit store
//! buffering. Proves G never issues a pre-W1 `write_epoch` while W1 skips
//! recalling G; weakening (`relaxed_no_fence`) proven to fail.

const std = @import("std");
const explorer = @import("../../../model/explorer.zig");

const MergeMode = enum {
    /// Full protocol: check `expected_binding` AND `expected_write_epoch`.
    cas_and_epoch,
    /// Weakening 1: skip `expected_binding` CAS (blind overwrite).
    blind_overwrite,
    /// Weakening 2: check `expected_binding`, skip `write_epoch` check.
    no_write_epoch,
};

fn SameBlockCoherence(comptime mode: MergeMode) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 3;
        const A = 0; // Holder W1 in-place patch (bit 0)
        const B = 1; // Foreign writer (bit 1)
        const C = 2; // Foreign writer (bit 2)

        // Device storage: up to 3 blocks (0 = initial, 1 = B's CoW, 2 = C's CoW).
        // Each block holds a 3-bit mask of which slices' bytes are present.
        blocks: [3]u8 = .{ 0, 0, 0 },
        // Authoritative layout at Holder A: current block index (0..2).
        layout_blk: u8 = 0,
        // Holder A's per-ino in-place write epoch.
        write_epoch: u8 = 0,

        // Foreign B's speculative state.
        b_snap_blk: u8 = 0,
        b_snap_epoch: u8 = 0,
        b_snap_bits: u8 = 0,
        b_conflict: bool = false,

        // Foreign C's speculative state.
        c_snap_blk: u8 = 0,
        c_snap_epoch: u8 = 0,
        c_snap_bits: u8 = 0,
        c_conflict: bool = false,

        pc: [3]u8 = @splat(0),

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                A => self.pc[A] >= 1,
                B => self.pc[B] >= 3,
                C => self.pc[C] >= 3,
                else => unreachable,
            };
        }

        pub fn step(self: *Self, t: usize) void {
            switch (t) {
                A => {
                    // Holder A acquires block lock, patches bit 0 in place on the
                    // current authoritative block, and bumps write_epoch.
                    self.blocks[self.layout_blk] |= 1 << 0;
                    self.write_epoch += 1;
                    self.pc[A] = 1;
                },
                B => self.stepForeign(B, 1, 1, &self.b_snap_blk, &self.b_snap_epoch, &self.b_snap_bits, &self.b_conflict),
                C => self.stepForeign(C, 2, 2, &self.c_snap_blk, &self.c_snap_epoch, &self.c_snap_bits, &self.c_conflict),
                else => unreachable,
            }
        }

        fn stepForeign(
            self: *Self,
            tid: usize,
            cow_blk: u8,
            bit: u3,
            snap_blk: *u8,
            snap_epoch: *u8,
            snap_bits: *u8,
            conflict: *bool,
        ) void {
            switch (self.pc[tid]) {
                // Step 0: read token (binding + write_epoch) and seed from device.
                0 => {
                    snap_blk.* = self.layout_blk;
                    snap_epoch.* = self.write_epoch;
                    snap_bits.* = self.blocks[snap_blk.*];
                    self.blocks[cow_blk] = snap_bits.* | (@as(u8, 1) << bit);
                    self.pc[tid] = 1;
                },
                // Step 1: ship MergeBlocks to Holder A (executes atomically under
                // Holder A's level-3 block lock + level-3.7 layout lock).
                1 => {
                    const binding_ok = switch (mode) {
                        .blind_overwrite => true,
                        .cas_and_epoch, .no_write_epoch => self.layout_blk == snap_blk.*,
                    };
                    const epoch_ok = switch (mode) {
                        .cas_and_epoch => self.write_epoch == snap_epoch.*,
                        .blind_overwrite, .no_write_epoch => true,
                    };
                    if (binding_ok and epoch_ok) {
                        self.layout_blk = cow_blk;
                        self.write_epoch += 1;
                        conflict.* = false;
                        self.pc[tid] = 3; // done
                    } else {
                        conflict.* = true;
                        self.pc[tid] = 2; // retry via ShipWrite
                    }
                },
                // Step 2: ShipWrite fallback — Holder A applies bit under its block lock.
                2 => {
                    self.blocks[self.layout_blk] |= @as(u8, 1) << bit;
                    self.write_epoch += 1;
                    self.pc[tid] = 3;
                },
                else => unreachable,
            }
        }

        pub fn invariant(_: *const Self) !void {}

        pub fn final(self: *const Self) !void {
            if (self.blocks[self.layout_blk] != 0b111) return error.LostSubBlockWrite;
        }
    };
}

const FenceMode = enum { seq_cst, relaxed_no_fence };

fn W1Watch(comptime mode: FenceMode) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 2;
        const W = 0; // Holder W1 patch
        const G = 1; // Token Grant

        epoch: u8 = 0,
        watch: bool = false,
        // Store buffers (pending stores not yet visible to the other thread).
        w_epoch_pending: bool = false,
        g_watch_pending: bool = false,
        // Observed values.
        w_saw_watch: bool = false,
        g_saw_epoch: u8 = 0,
        pc: [2]u8 = @splat(0),

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return self.pc[t] >= 3;
        }

        pub fn step(self: *Self, t: usize) void {
            if (t == W) switch (self.pc[W]) {
                0 => {
                    self.w_epoch_pending = true;
                    if (mode == .seq_cst) {
                        self.epoch = 1;
                        self.w_epoch_pending = false;
                    }
                    self.pc[W] = 1;
                },
                1 => {
                    self.w_saw_watch = self.watch;
                    self.pc[W] = 2;
                },
                2 => {
                    if (self.w_epoch_pending) {
                        self.epoch = 1;
                        self.w_epoch_pending = false;
                    }
                    self.pc[W] = 3;
                },
                else => unreachable,
            } else switch (self.pc[G]) {
                0 => {
                    self.g_watch_pending = true;
                    if (mode == .seq_cst) {
                        self.watch = true;
                        self.g_watch_pending = false;
                    }
                    self.pc[G] = 1;
                },
                1 => {
                    self.g_saw_epoch = self.epoch;
                    self.pc[G] = 2;
                },
                2 => {
                    if (self.g_watch_pending) {
                        self.watch = true;
                        self.g_watch_pending = false;
                    }
                    self.pc[G] = 3;
                },
                else => unreachable,
            }
        }

        pub fn invariant(_: *const Self) !void {}

        pub fn final(self: *const Self) !void {
            // Either G saw the post-W1 epoch (1) OR W1 saw G's watch and recalled it.
            if (self.g_saw_epoch != 1 and !self.w_saw_watch) return error.StaleGrantWithoutRecall;
        }
    };
}

test "shared_write_model: SameBlockCoherence holds across all interleavings of Holder W1 + two foreign writers; blind overwrite and missing write_epoch weakenings both fail" {
    try explorer.expectHolds(SameBlockCoherence(.cas_and_epoch), .{ .max_states = 100_000 });
    try explorer.expectFails(SameBlockCoherence(.blind_overwrite), .{ .max_states = 100_000 }, error.FinalViolated);
    try explorer.expectFails(SameBlockCoherence(.no_write_epoch), .{ .max_states = 100_000 }, error.FinalViolated);
}

test "shared_write_model: W1Watch Dekker pair holds with SeqCst and fails without fence under store buffering" {
    try explorer.expectHolds(W1Watch(.seq_cst), .{ .max_states = 10_000 });
    try explorer.expectFails(W1Watch(.relaxed_no_fence), .{ .max_states = 10_000 }, error.FinalViolated);
}
