//! The cross-slot index's two orders (`cross_slot.zig`) as exhaustive
//! models, each with the weakenings that break it.
//!
//! 1. `ShipAcrossGrant` — a member's shipped free against a grant of
//! another slot to it. One block, referenced from slot R (leased to the
//! member, a token at the holder) and slot S (the holder's own, being
//! granted to the member). Shared words: the holder's `count`, `token_*`
//! and lease word; the member's trees and its own lease word.
//!
//!   SHIPPER = R's reference deleted → digest (the lease word read)
//!             → probe (any reference in my trees ⇒ withdraw)
//!             → ship: the digest is the holder's word ⇒ the tokens of
//!               those leases go, the count with them, 0 ⇒ freed;
//!               else stale ⇒ from the digest again
//!   GRANTER = grant (the lease word names S, S's token stands for its
//!             reference) → the member installs S's tree → the member's
//!             lease word names S
//!
//! The law: the block is never freed (S references it in every state), and
//! at the end the count is the tokens and the holder's own references.
//! Weakenings: (a) `no_digest` — the holder takes the tokens of the leases
//! IT knows; (b) `probe_before_digest`; (c) `word_before_tree` — the
//! member's word names S before its tree can be probed. Each frees the
//! block under S.
//!
//! 2. `GrantDurability` — a crash against the grant's journal. The holder
//! appends the token's record and the grant; the ring lands in order. The
//! law: a recovered lease of S has its token. Weakening `grant_first`: the
//! entry that grants precedes the record.
//!
//! 3. `ShareThenPublish` — a member's clone of S's block into slot D, both
//! leased to it. The member asks, the holder takes D's and S's tokens and
//! writes their records, answers, the member publishes. Against it: the
//! holder restarts (its counts rebuilt from the records); the member dies
//! and S alone is recovered; the holder deletes the source. The law: the
//! block is never freed under a published clone. Weakenings: (a)
//! `publish_first`; (b) `answer_before_record`.

const explorer = @import("../../model/explorer.zig");

pub const ShipWeakening = enum { none, no_digest, probe_before_digest, word_before_tree };

pub fn ShipAcrossGrant(comptime weak: ShipWeakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 2;
        const SHIPPER: usize = 0;

        // The holder.
        count: u8 = 2,
        s_here: bool = true,
        token_r: bool = true,
        token_s: bool = false,
        granted: bool = false,
        freed: bool = false,
        // The member.
        r_refs: bool = true,
        s_installed: bool = false,
        s_in_word: bool = false,
        // The shipper's own.
        digest_s: bool = false,
        withdrawn: bool = false,
        ship_pc: u8 = 0,
        grant_pc: u8 = 0,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return if (t == SHIPPER) self.ship_pc >= 4 else self.grant_pc >= 3;
        }

        fn readWord(self: *Self) void {
            self.digest_s = self.s_in_word;
        }

        fn probe(self: *Self) void {
            if (self.r_refs or self.s_installed) {
                self.withdrawn = true;
                self.ship_pc = 3; // the step's own increment ends it
            }
        }

        fn serve(self: *Self) void {
            if (weak != .no_digest and self.digest_s != self.granted) {
                self.ship_pc = 0; // stale: the digest again
                return;
            }
            const covers_s = if (weak == .no_digest) self.granted else self.digest_s;
            if (self.token_r) {
                self.token_r = false;
                self.count -= 1;
            }
            if (covers_s and self.token_s) {
                self.token_s = false;
                self.count -= 1;
            }
            if (self.count == 0) self.freed = true;
        }

        pub fn step(self: *Self, t: usize) void {
            if (t == SHIPPER) {
                switch (self.ship_pc) {
                    0 => self.r_refs = false,
                    1 => if (weak == .probe_before_digest) self.probe() else self.readWord(),
                    2 => if (weak == .probe_before_digest) self.readWord() else self.probe(),
                    3 => self.serve(),
                    else => unreachable,
                }
                self.ship_pc += 1;
                return;
            }
            switch (self.grant_pc) {
                0 => {
                    // Under the verbs lock: the fold and the token are one.
                    self.granted = true;
                    self.s_here = false;
                    self.token_s = true;
                },
                1 => if (weak == .word_before_tree) {
                    self.s_in_word = true;
                } else {
                    self.s_installed = true;
                },
                2 => {
                    self.s_installed = true;
                    self.s_in_word = true;
                },
                else => unreachable,
            }
            self.grant_pc += 1;
        }

        pub fn invariant(self: *const Self) !void {
            if (self.freed) return error.FreedUnderAReference;
        }

        pub fn final(self: *const Self) !void {
            try self.invariant();
            const stands = @as(u8, @intFromBool(self.token_r)) + @intFromBool(self.token_s) + @intFromBool(self.s_here);
            if (self.count != stands) return error.CountOffItsReferences;
            // A withdrawn free leaves R's token to S's own last ship.
            if (!self.withdrawn and self.token_r) return error.TokenOfNoReference;
        }
    };
}

test "a member's shipped free against a grant of another slot to it never frees the block that slot references; without the digest, with the probe before it, or with the lease word ahead of the tree it does" {
    try explorer.expectHolds(ShipAcrossGrant(.none), .{});
    try explorer.expectFails(ShipAcrossGrant(.no_digest), .{}, error.InvariantViolated);
    try explorer.expectFails(ShipAcrossGrant(.probe_before_digest), .{}, error.InvariantViolated);
    try explorer.expectFails(ShipAcrossGrant(.word_before_tree), .{}, error.InvariantViolated);
}

pub const DurabilityWeakening = enum { none, grant_first };

pub fn GrantDurability(comptime weak: DurabilityWeakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 2;
        const GRANTER: usize = 0;
        const Entry = enum { token, grant };
        const order: [2]Entry = if (weak == .grant_first) .{ .grant, .token } else .{ .token, .grant };

        appended: u8 = 0,
        crashed: bool = false,
        lease: bool = false,
        token: bool = false,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return if (t == GRANTER) self.crashed or self.appended == order.len else self.crashed;
        }

        pub fn step(self: *Self, t: usize) void {
            if (t == GRANTER) {
                self.appended += 1;
                return;
            }
            // The crash keeps what landed, a prefix; the mount replays it.
            self.crashed = true;
            for (order[0..self.appended]) |e| switch (e) {
                .token => self.token = true,
                .grant => self.lease = true,
            };
        }

        pub fn invariant(self: *const Self) !void {
            if (self.lease and !self.token) return error.LeaseWithoutItsToken;
        }

        pub fn final(self: *const Self) !void {
            try self.invariant();
        }
    };
}

test "a crash inside a grant leaves no lease whose references nobody counts; the grant's entry ahead of the token's record does" {
    try explorer.expectHolds(GrantDurability(.none), .{});
    try explorer.expectFails(GrantDurability(.grant_first), .{}, error.InvariantViolated);
}

pub const ShareWeakening = enum { none, publish_first, answer_before_record };

pub fn ShareThenPublish(comptime weak: ShareWeakening) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 2;
        const MEMBER: usize = 0;
        const Act = enum { take, record, publish };
        const order: [3]Act = switch (weak) {
            .none => .{ .take, .record, .publish },
            .publish_first => .{ .publish, .take, .record },
            .answer_before_record => .{ .take, .publish, .record },
        };

        token: bool = false,
        recorded: bool = false,
        clone: bool = false,
        dead: bool = false,
        freed: bool = false,
        member_pc: u8 = 0,
        holder_pc: u8 = 0,

        pub fn init() Self {
            return .{};
        }

        pub fn done(self: *const Self, t: usize) bool {
            return if (t == MEMBER) self.dead or self.member_pc == order.len else self.holder_pc == 3;
        }

        pub fn step(self: *Self, t: usize) void {
            if (t == MEMBER) {
                switch (order[self.member_pc]) {
                    .take => self.token = true,
                    .record => if (weak == .none and !self.token) {
                        // The restart took the call with it: asked again.
                        self.member_pc = 0;
                        return;
                    } else {
                        self.recorded = self.token;
                    },
                    .publish => self.clone = true,
                }
                self.member_pc += 1;
                return;
            }
            switch (self.holder_pc) {
                0 => self.token = self.recorded, // the restart
                1 => self.dead = true, // S recovered: the source counts here
                2 => self.freed = !self.token, // the source deleted
                else => unreachable,
            }
            self.holder_pc += 1;
        }

        pub fn invariant(self: *const Self) !void {
            if (self.freed and self.clone) return error.FreedUnderTheClone;
        }

        pub fn final(self: *const Self) !void {
            try self.invariant();
        }
    };
}

test "a member's clone published after the holder's durable count is never freed under it, whoever restarts or dies between; published first, or answered ahead of the record, it is" {
    try explorer.expectHolds(ShareThenPublish(.none), .{});
    try explorer.expectFails(ShareThenPublish(.publish_first), .{}, error.InvariantViolated);
    try explorer.expectFails(ShareThenPublish(.answer_before_record), .{}, error.InvariantViolated);
}
