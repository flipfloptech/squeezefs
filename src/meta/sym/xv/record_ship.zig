//! RECORD-LEVEL MUTATIONS OF A FOREIGN-SLOT FILE — the metanode ship
//! (charter §5.5 "Record-level mutations of a foreign-slot file";
//! `docs/porting/sym_tokens_intents_striping.md` §3): `setattr`,
//! `setxattr`, `removexattr` and the layout publish of an inode whose slot
//! ANOTHER appender leases are each ONE shipped verb to the holder — NOT
//! intents ("only the multi-object namespace ops need the intent"). The
//! ONE resolver every record-level site asks: a slot this mount leases ⇒
//! `Local` (apply here); `Foreign{holder}` ⇒ the ship, with ONE redirect
//! on the slot-moved class (re-resolved at the manager; a second stale
//! answer is the caller's retryable class); an unbound holder ⇒ the typed
//! `HolderUnreachable` (EAGAIN) — never an `EREMOTE` naming an arm that
//! does not exist. `record_ships` counts the LOGICAL verb once.
//!
//! The served side applies under the holder's own lease and commit door
//! in its own ring; its conveyor pass RECALLS the object's tokens (the
//! writer's own included, so the writer re-fetches at its next resolve —
//! exact). Then the holder invalidates its OWN view: (1) its attr-cache
//! entry goes WHOLE ("a served truncate or a backwards `touch` can never
//! win a merge"); (2) its layout entry under the dirty law — `DirtyKept`
//! beside a RECORD verb is legal and counted, beside a served PUBLISH it is
//! the tripwire (two writers under one custody); (3) the KERNEL:
//! `FUSE_NOTIFY_INVAL_INODE` FIRST — attrs-only `(−1, 0)` for a record
//! verb, attrs + every page `(0, 0)` for a publish — then, iff the
//! writeback cache was negotiated AND the kernel speaks uapi ≥ 7.45,
//! `FUSE_NOTIFY_PRUNE` ("the prune is what makes a writeback kernel adopt
//! a PEER mount's size / mtime / ctime"). The publish rides the per-holder
//! CUSTODY lease epoch the `CustodyGrant` established. PORTABLE.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const counters = @import("../../../core/counters.zig");
const errors = @import("../../../core/errors.zig");
const clock = @import("../../../core/clock.zig");
const verbs = @import("../../../wire/verbs.zig");
const service = @import("../../../wire/service.zig");
const key = @import("../../key.zig");
const record = @import("../../record.zig");
const tree = @import("../../tree.zig");
const tx = @import("../../tx.zig");
const economy = @import("../../economy.zig");
const CAPS_XATTR = economy.CAPS_XATTR;
const route_table = @import("../../routing/route_table.zig");
const layout = @import("../../../data/layout.zig");
const token_cache = @import("../tokens/token_cache.zig");
const ops = @import("ops.zig");
const stripe = @import("stripe.zig");
const quota_types = @import("../../quota/types.zig");
const quota_qsd = @import("../../quota/qsd.zig");

const S = economy.S;
pub const Link = token_cache.Link;
pub const InodeValue = record.InodeValue;

pub const stats = struct {
    /// Logical record verbs that LANDED at a holder (once per verb at its
    /// terminal reply; a redirect re-dispatches the same verb).
    pub var record_ships: counters.ShardedCounter = .{};
    /// Verbs served at this holder.
    pub var record_served: counters.ShardedCounter = .{};
    /// Served access stamps that advanced a record's atime (a non-holder's
    /// READ under the mount's atime posture; charter §4 "Access time").
    pub var record_atime_touches: counters.ShardedCounter = .{};
    /// Served write size claims (`SETATTR_SIZE_CLAIM`: the size raised to
    /// `max(size, claim)`, no size path run).
    pub var record_size_claims: counters.ShardedCounter = .{};
    /// Served claims refused: made under an older size epoch than a size
    /// set that landed here since (`TruncateFace.stale_claim`).
    pub var record_size_claims_refused: counters.ShardedCounter = .{};
    /// Shipped setattrs that carried KILLPRIV_V2's bit: the holder stripped
    /// the setid bits (and the caps xattr) in the verb's tx.
    pub var record_killpriv_strips: counters.ShardedCounter = .{};
    /// A served verb refused on its merits (must stay 0; a slot-moved
    /// answer is the requester's re-resolve, not a refusal).
    pub var record_refusals: counters.Tripwire = .init("record_refusals");
    /// Verbs served here on an object with no live record — destroyed, or
    /// deleted and waiting for its destroy (decision 0003 §DH): answered
    /// `gone`, nothing applied (a member's descriptor outlived the file).
    pub var record_ships_gone: counters.ShardedCounter = .{};
    /// A `SlotMoved` answer re-resolved ONCE and re-dispatched.
    pub var record_ship_redirects: counters.ShardedCounter = .{};
    /// A foreign slot whose holder has no bound endpoint: EAGAIN.
    pub var record_unreachable: counters.ShardedCounter = .{};
    /// Layout publishes that landed at a foreign holder / served here /
    /// the REQUESTER's terminal failures and rejections (`ships ≡ served`
    /// fleet-wide at rest).
    pub var foreign_publish_ships: counters.ShardedCounter = .{};
    pub var foreign_publish_served: counters.ShardedCounter = .{};
    pub var foreign_publish_refusals: counters.ShardedCounter = .{};
    /// Cross-node sub-block `ship_write` / `merge_blocks` / `ship_fsync` counters.
    pub var foreign_write_ships: counters.ShardedCounter = .{};
    pub var foreign_write_served: counters.ShardedCounter = .{};
    pub var foreign_merge_conflicts: counters.ShardedCounter = .{};
    pub var foreign_fsync_ships: counters.ShardedCounter = .{};
    pub var foreign_fsync_served: counters.ShardedCounter = .{};
    /// The holder's own-cache and kernel invalidations after a served verb.
    pub var served_mutation_invals: counters.ShardedCounter = .{};
    pub var served_mutation_prunes: counters.ShardedCounter = .{};
    pub var served_mutation_dirty_kept: counters.ShardedCounter = .{};
    pub var served_mutation_discard_skipped: counters.ShardedCounter = .{};
    /// A served PUBLISH met a dirty local entry: two writers under one
    /// custody (must stay 0; the dirty entry is kept).
    pub var served_publish_over_dirty_entry: counters.Tripwire = .init("served_publish_over_dirty_entry");
    /// The phases: `resolve + rtt ≡ total`.
    pub var record_ship_phase_resolve: counters.ShardedLatencyHistogram = .{};
    pub var record_ship_phase_rtt: counters.ShardedLatencyHistogram = .{};
    pub var record_ship_phase_total: counters.ShardedLatencyHistogram = .{};
};

/// The setattr fields a record verb carries (the economy's request shape).
pub const Setattr = struct {
    mode: ?u32 = null,
    uid: ?u32 = null,
    gid: ?u32 = null,
    size: ?u64 = null,
    atime: ?u64 = null,
    mtime: ?u64 = null,
    ctime: ?u64 = null,
    /// The attribute flags (`record.INODE_FLAGS_ATTR`) to carry: a shipped
    /// FS_IOC_SETFLAGS/FSSETXATTR of a foreign-slot inode.
    flags: ?u32 = null,
    /// The project id (`FS_IOC_FSSETXATTR` `fsx_projid`) to carry.
    projid: ?u32 = null,
    /// KILLPRIV_V2 (`verbs.SETATTR_KILL_SUIDGID`): the holder strips the
    /// setid bits and drops `security.capability` in the same tx.
    kill_suidgid: bool = false,
    /// A READ's access stamp (`verbs.SETATTR_ATIME_TOUCH`; charter §4
    /// "Access time"): `atime` is journaled iff it advances the record,
    /// as a Δatime alone — no ctime, no other field.
    atime_touch: bool = false,
    /// `size` is a non-holder WRITE's claim (`verbs.SETATTR_SIZE_CLAIM`):
    /// the holder raises the record's size to it, never runs its size path.
    size_claim: bool = false,
    /// With `size_claim`: the holder's size epoch the claimer's write read
    /// its size under (0 = none).
    claim_epoch: u64 = 0,
    /// Caller is root (`uid == 0`: bypasses quota hard limits, still accounted).
    caller_root: bool = false,

    pub fn toWire(self: Setattr) verbs.SetattrWire {
        var w: verbs.SetattrWire = .none;
        if (self.kill_suidgid) w.valid |= verbs.SETATTR_KILL_SUIDGID;
        if (self.atime_touch) w.valid |= verbs.SETATTR_ATIME_TOUCH;
        if (self.size_claim and self.size != null) {
            w.valid |= verbs.SETATTR_SIZE_CLAIM;
            w.claim_epoch = self.claim_epoch;
        }
        if (self.mode) |v| {
            w.valid |= verbs.SETATTR_MODE;
            w.mode = v;
        }
        if (self.uid) |v| {
            w.valid |= verbs.SETATTR_UID;
            w.uid = v;
        }
        if (self.gid) |v| {
            w.valid |= verbs.SETATTR_GID;
            w.gid = v;
        }
        if (self.size) |v| {
            w.valid |= verbs.SETATTR_SIZE;
            w.size = v;
        }
        if (self.atime) |v| {
            w.valid |= verbs.SETATTR_ATIME;
            w.atime = @bitCast(v);
        }
        if (self.mtime) |v| {
            w.valid |= verbs.SETATTR_MTIME;
            w.mtime = @bitCast(v);
        }
        if (self.ctime) |v| {
            w.valid |= verbs.SETATTR_CTIME;
            w.ctime = @bitCast(v);
        }
        if (self.flags) |v| {
            w.valid |= verbs.SETATTR_FLAGS;
            w.flags = v;
        }
        if (self.projid) |v| {
            w.valid |= verbs.SETATTR_PROJID;
            w.projid = v;
        }
        if (self.caller_root) w.valid |= verbs.SETATTR_CALLER_ROOT;
        return w;
    }

    pub fn fromWire(w: verbs.SetattrWire) Setattr {
        return .{
            .mode = if (w.valid & verbs.SETATTR_MODE != 0) w.mode else null,
            .uid = if (w.valid & verbs.SETATTR_UID != 0) w.uid else null,
            .gid = if (w.valid & verbs.SETATTR_GID != 0) w.gid else null,
            .size = if (w.valid & verbs.SETATTR_SIZE != 0) w.size else null,
            .atime = if (w.valid & verbs.SETATTR_ATIME != 0) @bitCast(w.atime) else null,
            .mtime = if (w.valid & verbs.SETATTR_MTIME != 0) @bitCast(w.mtime) else null,
            .ctime = if (w.valid & verbs.SETATTR_CTIME != 0) @bitCast(w.ctime) else null,
            .flags = if (w.valid & verbs.SETATTR_FLAGS != 0) w.flags else null,
            .projid = if (w.valid & verbs.SETATTR_PROJID != 0) w.projid else null,
            .kill_suidgid = w.valid & verbs.SETATTR_KILL_SUIDGID != 0,
            .atime_touch = w.valid & verbs.SETATTR_ATIME_TOUCH != 0,
            .size_claim = w.valid & verbs.SETATTR_SIZE_CLAIM != 0,
            .claim_epoch = w.claim_epoch,
            .caller_root = w.valid & verbs.SETATTR_CALLER_ROOT != 0,
        };
    }
};

/// One record-level verb.
pub const Call = union(verbs.RecordShipKind) {
    setattr: Setattr,
    setxattr: struct { name: []const u8, value: []const u8 },
    removexattr: struct { name: []const u8 },
    /// The encoded layout record (the `layout` xattr's value) with the
    /// writer's completed DMAs behind every block it newly names. `promote`
    /// marks a non-striped → striped promotion (`promoteToStriped`): the holder
    /// rejects with `Conflict` if the layout is already striped, ring-staged,
    /// or resized concurrently.
    publish_layout: struct { value: []const u8, proofs: []align(1) const verbs.DmaProofWire = &.{}, promote: bool = false, expected_write_epoch: u64 = 0 },

    pub fn isPublish(self: Call) bool {
        return self == .publish_layout;
    }
};

/// The holder's layout-publish face (the data plane's): stage the
/// shipped layout record AND its `+ref`/`−ref` diff against the record
/// in place into `t` — ONE tx, the refs living in the owner's slot tree
/// (charter §5.6). `prev` is the stored xattr record value (null = a
/// fresh file); the proofs are the writer's, carried over the wire.
/// `lock_publish`/`unlock_publish` bracket the transaction with the holder's
/// level-1 `op_guard` + level-3.7 `layout_lock` (and flush the holder's read
/// view / write epoch on commit) so a foreign publish never races a local
/// staged promotion or write.
pub const PublishFace = struct {
    ctx: *anyopaque,
    stage: *const fn (ctx: *anyopaque, t: *tx.KvTx, key_ino: u64, coll_seq: u8, prev: ?[]const u8, value: []const u8, proofs: []align(1) const verbs.DmaProofWire, promote: bool, expected_write_epoch: u64) PublishError!void,
    lock_publish: ?*const fn (ctx: *anyopaque, global_ino: u64, slot: *[64]u8) void = null,
    unlock_publish: ?*const fn (ctx: *anyopaque, global_ino: u64, slot: *[64]u8, committed: bool) void = null,

    pub const PublishError = error{ OutOfMemory, Rejected, ProofMissing, QuotaExceeded, Conflict };
};

/// What a served verb answered.
pub const Reply = struct {
    /// The folded record after the mutation (null for a removexattr of
    /// an absent name — the caller's ENODATA).
    inode: ?InodeValue,
};

/// The holder's truncate face (decision 0003 §AL.6): a shipped size change
/// runs the filesystem's own size path at the holder — the custody settle,
/// the map clip, a grow's extension zeros landed before the size — never
/// the size alone (a grow applied to the inode alone exposed the EOF
/// block's tail).
pub const TruncateFace = struct {
    ctx: *anyopaque,
    truncate: *const fn (ctx: *anyopaque, global: u64, size: u64) errors.Error!void,
    /// Optional caller-root-aware variant of `truncate` for quota enforcement
    /// when a non-root foreign caller grows an inline/staged file.
    truncate_as: ?*const fn (ctx: *anyopaque, global: u64, size: u64, caller_root: bool) errors.Error!void = null,
    /// Optional custody settle hook called before foreign `chown`/`chproj`
    /// reads `v.alloc_bytes` so parked striped writes commit under the old owner.
    settle_custody: ?*const fn (ctx: *anyopaque, global: u64) void = null,
    /// A write's claim made under the holder's size epoch `epoch`: true
    /// iff a size-setting commit landed here since — the claim is REFUSED,
    /// and the face has run its size path at the current size, clipping
    /// any block the claimer's late publish bound past it (the truncate
    /// wins: "write, then truncate"). Null = no claim is judged.
    stale_claim: ?*const fn (ctx: *anyopaque, global: u64, epoch: u64) errors.Error!bool = null,
    /// The object was deleted here (its holder's final FORGET at nlink 0,
    /// decision 0003 §DH) and waits for its destroy: every verb is `gone`.
    /// Null = no delete is judged (a record's absence still is).
    deleted: ?*const fn (ctx: *anyopaque, global: u64) bool = null,
};

/// Holder-side face for cross-node `ship_write` and `ship_fsync`.
pub const WriteFace = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, global: u64, offset: u64, data: []const u8, flags: u16) WriteResultError!WriteResult,
    fsync: *const fn (ctx: *anyopaque, global: u64, datasync: bool) WriteResultError!void,

    pub const WriteResult = struct { written: u32, written_offset: u64 = 0, new_size: u64, inode: ?InodeValue = null };
    pub const WriteResultError = error{ OutOfMemory, SlotMoved, Gone, Deferred, PermissionDenied, FileTooBig, NoSpaceLeft, QuotaExceeded, InvalidArgument, Io };
};

/// Holder-side face for conditional block-delta merge (`merge_blocks`).
pub const MergeFace = struct {
    ctx: *anyopaque,
    merge: *const fn (ctx: *anyopaque, global: u64, req: verbs.MergeBlocksReq) MergeResultError!MergeResult,

    pub const MergeResult = union(enum) {
        served: struct { clipped: u8 = 0, new_size: u64 = 0 },
        conflict,
    };
    pub const MergeResultError = error{ OutOfMemory, SlotMoved, Gone, Deferred, Rejected, QuotaExceeded, Io };
};

/// Client-side result of `shipMergeBlocks`.
pub const MergeBlocksOut = union(enum) {
    served: struct { clipped: u8 = 0, new_size: u64 = 0 },
    conflict,
};

pub const ShipWriteError = ShipError || error{ PermissionDenied, FileTooBig, NoSpaceLeft, InvalidArgument };

pub fn writeCoreError(e: ShipWriteError) errors.Error {
    return switch (e) {
        error.PermissionDenied => error.PermissionDenied,
        error.FileTooBig => error.FileTooBig,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.InvalidArgument => error.InvalidArgument,
        else => |s| coreError(s),
    };
}

/// `Gone`: the holder has no live record of the object (decision 0003 §DH).
/// `Conflict`: a promotion `publish_layout` raced a concurrent layout change.
pub const ShipError = error{ OutOfMemory, SlotMoved, HolderUnreachable, Deferred, Io, Rejected, ValueTooLarge, NoAttribute, Gone, QuotaExceeded, Conflict };

pub fn coreError(e: ShipError) errors.Error {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.SlotMoved => error.SlotMoved,
        error.HolderUnreachable => error.HolderUnreachable,
        error.Deferred => error.Deferred,
        error.Io => error.InputOutput,
        error.Rejected => error.Rejected,
        error.ValueTooLarge => error.ValueTooLarge,
        error.NoAttribute => error.NoAttribute,
        // A member's descriptor outlived the file: the stale handle.
        error.Gone => error.StaleHandle,
        error.QuotaExceeded => error.QuotaExceeded,
        error.Conflict => error.WouldBlock,
    };
}

/// Where the verb lands.
pub const Home = union(enum) {
    local,
    foreign: struct { holder: u32, link: Link },
};

/// `record_home`: unarmed, inside a served verb (this mount IS the
/// holder), or a slot an own region leases ⇒ `Local`; `Foreign` through
/// the slot's lessee; an unbound holder ⇒ `HolderUnreachable`.
pub fn resolve(resolver: ops.Resolver, global: u64) ShipError!Home {
    return switch (resolver.homeOf(resolver.ctx, route_table.slotOf(global))) {
        .local => .local,
        .foreign => |f| .{ .foreign = .{ .holder = f.holder, .link = f.link } },
        .unreachable_ => blk: {
            stats.record_unreachable.inc();
            break :blk error.HolderUnreachable;
        },
    };
}

/// Ship `call` for `global` once: `null` = apply locally; else the
/// holder's reply. A slot-moved answer re-resolves ONCE and dispatches
/// again (locally when ours now).
pub fn ship(resolver: ops.Resolver, volume: u16, global: u64, call: Call, lease_epoch: u64) ShipError!?Reply {
    const t0 = clock.monotonicNs();
    var home = try resolve(resolver, global);
    const t1 = clock.monotonicNs();
    stats.record_ship_phase_resolve.record(t1 - t0);
    var redirected = false;
    defer stats.record_ship_phase_total.record(clock.monotonicNs() - t0);
    while (true) {
        switch (home) {
            .local => return null,
            .foreign => |f| {
                const ts = clock.monotonicNs();
                defer stats.record_ship_phase_rtt.record(clock.monotonicNs() - ts);
                const slot = route_table.slotOf(global);
                const req_id_plus1: u32 = if (resolver.ownAppenderOf) |of| blk: {
                    const id = of(resolver.ctx, slot) orelse break :blk 0;
                    break :blk if (id < std.math.maxInt(u32)) id + 1 else 0;
                } else 0;
                const rep = f.link.call(f.link.ctx, .{ .record_ship = request(volume, global, call, lease_epoch, req_id_plus1) }) catch |e| switch (e) {
                    error.SlotMoved, error.StaleHolderView => {
                        if (redirected) return error.SlotMoved;
                        redirected = true;
                        stats.record_ship_redirects.inc();
                        home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                            .local => .local,
                            .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                            .unreachable_ => return error.HolderUnreachable,
                        };
                        continue;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Deferred => return error.Deferred,
                    error.Rejected => {
                        if (call.isPublish()) stats.foreign_publish_refusals.inc();
                        return error.Rejected;
                    },
                    error.ValueTooLarge => return error.ValueTooLarge,
                    error.NoAttribute => return error.NoAttribute,
                    error.QuotaExceeded => return error.QuotaExceeded,
                    error.ConnectionLost, error.HolderUnreachable, error.NotManager => {
                        if (call.isPublish()) stats.foreign_publish_refusals.inc();
                        return error.HolderUnreachable;
                    },
                    else => {
                        if (call.isPublish()) stats.foreign_publish_refusals.inc();
                        return error.Io;
                    },
                };
                const r = rep.record_ship;
                if (r.kind == @backingInt(verbs.RecordShipReplyKind.conflict)) {
                    return error.Conflict;
                }
                if (r.kind == @backingInt(verbs.RecordShipReplyKind.gone)) {
                    if (call.isPublish()) stats.foreign_publish_refusals.inc();
                    return error.Gone;
                }
                if (r.kind == @backingInt(verbs.RecordShipReplyKind.slot_moved)) {
                    if (redirected) return error.SlotMoved;
                    redirected = true;
                    stats.record_ship_redirects.inc();
                    home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                        .local => .local,
                        .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                        .unreachable_ => return error.HolderUnreachable,
                    };
                    continue;
                }
                // The LOGICAL verb landed: counted once at the terminal
                // reply (a redirect re-dispatches the same verb; a
                // rejection lands nothing) — `ships ≡ served` at rest.
                if (r.offer_flags & verbs.STEP_OFFER_FLAG_OFFERED != 0) {
                    if (resolver.on_offer) |on_off| on_off(resolver.ctx, r.offered_slot, r.holder);
                }
                stats.record_ships.inc();
                if (call.isPublish()) stats.foreign_publish_ships.inc();
                return .{ .inode = if (r.has_inode != 0) (InodeValue.decode(&std.mem.toBytes(r.inode)) catch return error.Io) else null };
            },
        }
    }
}

fn request(volume: u16, global: u64, call: Call, lease_epoch: u64, requester_id_plus1: u32) verbs.RecordShipReq {
    var head: verbs.RecordShipHead = .{ .volume = volume, .kind = @backingInt(@as(verbs.RecordShipKind, call)), .flags = 0, .name_len = 0, .n_proofs = 0, .value_len = 0, .requester_id_plus1 = requester_id_plus1, .ino = global, .lease_epoch = lease_epoch, .setattr = .none };
    var name: []const u8 = "";
    var value: []const u8 = "";
    var proofs: []align(1) const verbs.DmaProofWire = &.{};
    switch (call) {
        .setattr => |a| head.setattr = a.toWire(),
        .setxattr => |x| {
            name = x.name;
            value = x.value;
        },
        .removexattr => |x| name = x.name,
        .publish_layout => |p| {
            name = layout.LAYOUT_XATTR_NAME;
            value = p.value;
            proofs = p.proofs;
            if (p.promote) {
                head.flags = verbs.RECORD_SHIP_PUBLISH_PROMOTE;
                head.expected_write_epoch = p.expected_write_epoch;
            }
        },
    }
    head.name_len = @intCast(name.len);
    head.value_len = @intCast(value.len);
    head.n_proofs = @intCast(proofs.len);
    return .{ .head = head, .name = name, .value = value, .proofs = proofs };
}

/// Ship a sub-block data write directly to the file's slot holder (`ship_write`).
/// Returns `null` if a redirect moved the slot to this mount (apply locally).
pub fn shipWrite(resolver: ops.Resolver, volume: u16, global: u64, offset: u64, data: []const u8, flags: u16) ShipWriteError!?WriteFace.WriteResult {
    var home = try resolve(resolver, global);
    var redirected = false;
    while (true) {
        switch (home) {
            .local => return null,
            .foreign => |f| {
                const req: verbs.ShipWriteReq = .{
                    .head = .{ .volume = volume, .flags = flags, .len = @intCast(data.len), .ino = global, .offset = offset },
                    .data = data,
                };
                const rep = f.link.call(f.link.ctx, .{ .ship_write = req }) catch |e| switch (e) {
                    error.SlotMoved, error.StaleHolderView => {
                        if (redirected) return error.SlotMoved;
                        redirected = true;
                        stats.record_ship_redirects.inc();
                        home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                            .local => .local,
                            .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                            .unreachable_ => return error.HolderUnreachable,
                        };
                        continue;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Deferred => return error.Deferred,
                    error.Rejected => return error.Rejected,
                    error.PermissionDenied => return error.PermissionDenied,
                    error.FileTooBig => return error.FileTooBig,
                    error.NoSpaceLeft => return error.NoSpaceLeft,
                    error.QuotaExceeded => return error.QuotaExceeded,
                    error.InvalidArgument => return error.InvalidArgument,
                    error.ConnectionLost, error.HolderUnreachable, error.NotManager => return error.HolderUnreachable,
                    else => return error.Io,
                };
                const r = rep.ship_write;
                if (r.kind == @backingInt(verbs.RecordShipReplyKind.gone)) return error.Gone;
                if (r.kind == @backingInt(verbs.RecordShipReplyKind.slot_moved)) {
                    if (redirected) return error.SlotMoved;
                    redirected = true;
                    stats.record_ship_redirects.inc();
                    home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                        .local => .local,
                        .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                        .unreachable_ => return error.HolderUnreachable,
                    };
                    continue;
                }
                stats.foreign_write_ships.inc();
                return .{
                    .written = r.written,
                    .new_size = r.new_size,
                    .inode = if (r.has_inode != 0) (InodeValue.decode(&std.mem.toBytes(r.inode)) catch return error.Io) else null,
                };
            },
        }
    }
}

/// Ship a conditional block-delta merge to the file's slot holder (`merge_blocks`).
/// Returns `null` if a redirect moved the slot to this mount (apply locally).
pub fn shipMergeBlocks(resolver: ops.Resolver, volume: u16, global: u64, req_in: verbs.MergeBlocksReq) ShipError!?MergeBlocksOut {
    var home = try resolve(resolver, global);
    var redirected = false;
    var req = req_in;
    req.head.volume = volume;
    req.head.ino = global;
    while (true) {
        switch (home) {
            .local => return null,
            .foreign => |f| {
                const rep = f.link.call(f.link.ctx, .{ .merge_blocks = req }) catch |e| switch (e) {
                    error.SlotMoved, error.StaleHolderView => {
                        if (redirected) return error.SlotMoved;
                        redirected = true;
                        stats.record_ship_redirects.inc();
                        home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                            .local => .local,
                            .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                            .unreachable_ => return error.HolderUnreachable,
                        };
                        continue;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Deferred => return error.Deferred,
                    error.Rejected => {
                        stats.foreign_publish_refusals.inc();
                        return error.Rejected;
                    },
                    error.QuotaExceeded => return error.QuotaExceeded,
                    error.ConnectionLost, error.HolderUnreachable, error.NotManager => {
                        stats.foreign_publish_refusals.inc();
                        return error.HolderUnreachable;
                    },
                    else => {
                        stats.foreign_publish_refusals.inc();
                        return error.Io;
                    },
                };
                const r = rep.merge_blocks;
                if (r.kind == @backingInt(verbs.MergeBlocksReplyKind.gone)) {
                    stats.foreign_publish_refusals.inc();
                    return error.Gone;
                }
                if (r.kind == @backingInt(verbs.MergeBlocksReplyKind.conflict)) {
                    return .conflict;
                }
                if (r.kind == @backingInt(verbs.MergeBlocksReplyKind.slot_moved)) {
                    if (redirected) return error.SlotMoved;
                    redirected = true;
                    stats.record_ship_redirects.inc();
                    home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                        .local => .local,
                        .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                        .unreachable_ => return error.HolderUnreachable,
                    };
                    continue;
                }
                stats.record_ships.inc();
                stats.foreign_publish_ships.inc();
                return .{ .served = .{ .clipped = r.clipped, .new_size = r.new_size } };
            },
        }
    }
}

/// Ship an `fsync` / `fdatasync` of a foreign-slot file to its slot holder (`ship_fsync`).
/// Returns `null` if a redirect moved the slot to this mount.
pub fn shipFsync(resolver: ops.Resolver, volume: u16, global: u64, datasync: bool) ShipWriteError!?void {
    var home = try resolve(resolver, global);
    var redirected = false;
    while (true) {
        switch (home) {
            .local => return null,
            .foreign => |f| {
                const req: verbs.ShipFsyncReq = .{ .volume = volume, .datasync = @intFromBool(datasync), .reserved = @splat(0), .ino = global };
                const rep = f.link.call(f.link.ctx, .{ .ship_fsync = req }) catch |e| switch (e) {
                    error.SlotMoved, error.StaleHolderView => {
                        if (redirected) return error.SlotMoved;
                        redirected = true;
                        stats.record_ship_redirects.inc();
                        home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                            .local => .local,
                            .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                            .unreachable_ => return error.HolderUnreachable,
                        };
                        continue;
                    },
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Deferred => return error.Deferred,
                    error.Rejected => return error.Rejected,
                    error.NoSpaceLeft => return error.NoSpaceLeft,
                    error.QuotaExceeded => return error.QuotaExceeded,
                    error.PermissionDenied => return error.PermissionDenied,
                    error.FileTooBig => return error.FileTooBig,
                    error.InvalidArgument => return error.InvalidArgument,
                    error.ConnectionLost, error.HolderUnreachable, error.NotManager => return error.HolderUnreachable,
                    else => return error.Io,
                };
                const r = rep.ship_fsync;
                if (r.kind == @backingInt(verbs.RecordShipReplyKind.gone)) return error.Gone;
                if (r.kind == @backingInt(verbs.RecordShipReplyKind.slot_moved)) {
                    if (redirected) return error.SlotMoved;
                    redirected = true;
                    stats.record_ship_redirects.inc();
                    home = switch (resolver.refresh(resolver.ctx, route_table.slotOf(global))) {
                        .local => .local,
                        .foreign => |g| .{ .foreign = .{ .holder = g.holder, .link = g.link } },
                        .unreachable_ => return error.HolderUnreachable,
                    };
                    continue;
                }
                stats.foreign_fsync_ships.inc();
                return;
            },
        }
    }
}

// ---------------------------------------------------------------------------
// The served side.
// ---------------------------------------------------------------------------

/// The session facts the kernel hook needs (0002 Q16: passed at install,
/// never read through globals).
pub const InitCaps = struct {
    writeback_cache: bool,
    /// uapi ≥ 7.45: `FUSE_NOTIFY_PRUNE` exists.
    prune_capable: bool,
};

/// The session's notify writes (the sideband carries them).
pub const KernelHook = struct {
    ctx: *anyopaque,
    invalInode: *const fn (ctx: *anyopaque, ino: u64, off: i64, len: i64) error{QueueFull}!void,
    prune: *const fn (ctx: *anyopaque, nodeids: []const u64) error{QueueFull}!void,
};

pub const DiscardVerdict = enum { discarded, dirty_kept, held_skipped, none };

/// The holder's own caches: the FUSE layer's attr cache and the data
/// plane's layout entry (under the dirty law).
pub const OwnCaches = struct {
    ctx: *anyopaque,
    dropAttr: *const fn (ctx: *anyopaque, global: u64) void,
    discardLayout: *const fn (ctx: *anyopaque, global: u64) DiscardVerdict,
};

pub const ServedSink = struct {
    caches: ?OwnCaches = null,
    kernel: ?KernelHook = null,
    caps: InitCaps = .{ .writeback_cache = false, .prune_capable = false },

    /// After a served mutation of `global`: the attr entry whole, the
    /// layout entry under the dirty law, then the kernel.
    pub fn noteServed(self: *const ServedSink, global: u64, publish: bool) void {
        if (self.caches) |c| {
            c.dropAttr(c.ctx, global);
            switch (c.discardLayout(c.ctx, global)) {
                .discarded, .none => {},
                .dirty_kept => {
                    stats.served_mutation_dirty_kept.inc();
                    if (publish) stats.served_publish_over_dirty_entry.fire("a served layout publish met a dirty local entry");
                },
                .held_skipped => stats.served_mutation_discard_skipped.inc(),
            }
        }
        const k = self.kernel orelse return;
        // INVAL_INODE first: attrs-only for a record verb, everything for
        // a publish.
        if (publish) k.invalInode(k.ctx, global, 0, 0) catch return else k.invalInode(k.ctx, global, -1, 0) catch return;
        stats.served_mutation_invals.inc();
        if (self.caps.writeback_cache and self.caps.prune_capable) {
            k.prune(k.ctx, &.{global}) catch return;
            stats.served_mutation_prunes.inc();
        }
    }

    /// After a served data mutation (`ship_write` / `merge_blocks`) whose own
    /// path already reconciled holder custody under the holder's block locks:
    /// drop the holder's attr cache and invalidate its kernel pages + attrs.
    pub fn noteServedData(self: *const ServedSink, global: u64) void {
        self.noteServedDataRange(global, 0, 0);
    }

    /// Range-scoped variant of `noteServedData`: invalidates kernel attrs and
    /// ONLY pages overlapping `[off, off + len)` (`len == 0` invalidates to EOF),
    /// preventing whole-file xarray scans / folio contention on concurrent shared
    /// writers at disjoint offsets (e.g. `ior-hard`).
    pub fn noteServedDataRange(self: *const ServedSink, global: u64, off: u64, len: u64) void {
        if (self.caches) |c| c.dropAttr(c.ctx, global);
        const k = self.kernel orelse return;
        const max_i64: u64 = @intCast(std.math.maxInt(i64));
        if (len > 0 and off <= max_i64 and len <= max_i64) {
            k.invalInode(k.ctx, global, @intCast(off), @intCast(len)) catch return;
        } else {
            k.invalInode(k.ctx, global, 0, 0) catch return;
        }
        stats.served_mutation_invals.inc();
        if (self.caps.writeback_cache and self.caps.prune_capable) {
            k.prune(k.ctx, &.{global}) catch return;
            stats.served_mutation_prunes.inc();
        }
    }
};

/// The holder's wire face for `record_ship`, over the plane's store.
pub fn RecordShipService(comptime Store: type) type {
    return struct {
        const Self = @This();
        const Plane = ops.Plane(Store);

        plane: *Plane,
        sink: ServedSink = .{},
        /// The handover judge's feed (every served record verb).
        served_ship: ?ops.ServedShipSink = null,
        /// The data plane's publish face, armed after the plane is open
        /// (the release store here pairs with the acquire load in `apply`:
        /// a publish arriving before the arm meets a typed rejection,
        /// never a torn face); a holder without one (a volume-less set)
        /// rejects every shipped publish.
        publish: std.atomic.Value(?*const PublishFace) = .init(null),
        /// The filesystem's truncate face (armed with the publish face; the
        /// same release/acquire pair). A holder without one rejects every
        /// shipped size change.
        truncate: std.atomic.Value(?*const TruncateFace) = .init(null),
        /// Cross-node `ship_write` / `ship_fsync` face (the filesystem's).
        write_face: std.atomic.Value(?*const WriteFace) = .init(null),
        /// Cross-node conditional delta `merge_blocks` face (the data plane's).
        merge_face: std.atomic.Value(?*const MergeFace) = .init(null),
        /// Holder's local QSD for enforcing/accounting foreign-slot `chown`/`chproj`.
        qsd: std.atomic.Value(?*quota_qsd.Qsd) = .init(null),

        pub fn armQsd(self: *Self, q: ?*quota_qsd.Qsd) void {
            self.qsd.store(q, .release);
        }

        pub fn armPublish(self: *Self, face: ?*const PublishFace) void {
            self.publish.store(face, .release);
        }

        pub fn armTruncate(self: *Self, face: ?*const TruncateFace) void {
            self.truncate.store(face, .release);
        }

        pub fn armWrite(self: *Self, face: ?*const WriteFace) void {
            self.write_face.store(face, .release);
        }

        pub fn armMerge(self: *Self, face: ?*const MergeFace) void {
            self.merge_face.store(face, .release);
        }

        pub fn register(self: *Self, svc: *service.Service) void {
            svc.register(.record_ship, .{ .ctx = self, .serve = &serve });
            svc.register(.ship_write, .{ .ctx = self, .serve = &serveShipWrite });
            svc.register(.merge_blocks, .{ .ctx = self, .serve = &serveMergeBlocks });
            svc.register(.ship_fsync, .{ .ctx = self, .serve = &serveShipFsync });
        }

        fn serveShipWrite(ctx: *anyopaque, req: *const service.Request, _: []u8) service.Answer {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const r = req.payload.ship_write;
            if (r.head.volume != self.plane.volume) return service.Answer.rejected("ship_write names a volume this node does not hold");
            if (!self.plane.isLocal(r.head.ino)) {
                return .{ .ok = .{ .ship_write = .{ .kind = @backingInt(verbs.RecordShipReplyKind.slot_moved), .has_inode = 0, .reserved = 0, .written = 0, .new_size = 0, .inode = std.mem.zeroes(verbs.InodeValueWire), .reserved2 = @splat(0) } } };
            }
            const face = self.write_face.load(.acquire) orelse return service.Answer.rejected("ship_write face not armed");
            const res = face.write(face.ctx, r.head.ino, r.head.offset, r.data, r.head.flags) catch |e| return switch (e) {
                error.SlotMoved => .{ .ok = .{ .ship_write = .{ .kind = @backingInt(verbs.RecordShipReplyKind.slot_moved), .has_inode = 0, .reserved = 0, .written = 0, .new_size = 0, .inode = std.mem.zeroes(verbs.InodeValueWire), .reserved2 = @splat(0) } } },
                error.Gone => blk: {
                    stats.record_ships_gone.inc();
                    break :blk .{ .ok = .{ .ship_write = .{ .kind = @backingInt(verbs.RecordShipReplyKind.gone), .has_inode = 0, .reserved = 0, .written = 0, .new_size = 0, .inode = std.mem.zeroes(verbs.InodeValueWire), .reserved2 = @splat(0) } } };
                },
                error.Deferred => service.Answer.deferred("ship_write deferred at holder"),
                error.OutOfMemory => service.Answer.refused(error.OutOfMemory, "out of memory serving ship_write"),
                error.PermissionDenied => service.Answer.userRefused(error.PermissionDenied, "ship_write refused by inode flags"),
                error.FileTooBig => service.Answer.userRefused(error.FileTooBig, "ship_write past file size limit"),
                error.NoSpaceLeft => service.Answer.userRefused(error.NoSpaceLeft, "ship_write out of space"),
                error.QuotaExceeded => service.Answer.userRefused(error.QuotaExceeded, "ship_write quota exceeded"),
                error.InvalidArgument => service.Answer.userRefused(error.InvalidArgument, "ship_write invalid argument"),
                error.Io => service.Answer.refused(error.InputOutput, "ship_write I/O error at holder"),
            };
            stats.foreign_write_served.inc();
            // Do NOT feed `ship_write` into `Judge.noteShip(..., wire=true)`:
            // `ship_write` writes into the holder's RAM write-back cache
            // without entering `door.enter` (`holderOps`), just like local
            // writes on the same file. Calling `noteShip(..., wire=true)`
            // subtracted 1 from `ops_h = holderOps -| served_total` while
            // neither local nor remote writes incremented `holderOps`,
            // driving `ops_h` to 0 and triggering spurious mid-write
            // handovers on actively shared files (e.g. `ior-hard`).
            self.sink.noteServedDataRange(r.head.ino, res.written_offset, res.written);
            var w: verbs.ShipWriteReply = .{ .kind = @backingInt(verbs.RecordShipReplyKind.served), .has_inode = 0, .reserved = 0, .written = res.written, .new_size = res.new_size, .inode = std.mem.zeroes(verbs.InodeValueWire), .reserved2 = @splat(0) };
            if (res.inode) |v| {
                w.has_inode = 1;
                w.inode = std.mem.bytesToValue(verbs.InodeValueWire, &v.encode());
            }
            return .{ .ok = .{ .ship_write = w } };
        }

        fn serveMergeBlocks(ctx: *anyopaque, req: *const service.Request, _: []u8) service.Answer {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const r = req.payload.merge_blocks;
            if (r.head.volume != self.plane.volume) return service.Answer.rejected("merge_blocks names a volume this node does not hold");
            if (!self.plane.isLocal(r.head.ino)) {
                return .{ .ok = .{ .merge_blocks = .{ .kind = @backingInt(verbs.MergeBlocksReplyKind.slot_moved), .clipped = 0, .reserved = @splat(0), .new_size = 0 } } };
            }
            if (self.truncate.load(.acquire)) |tface| if (tface.deleted) |deleted| if (deleted(tface.ctx, r.head.ino)) {
                stats.record_ships_gone.inc();
                return .{ .ok = .{ .merge_blocks = .{ .kind = @backingInt(verbs.MergeBlocksReplyKind.gone), .clipped = 0, .reserved = @splat(0), .new_size = 0 } } };
            };
            const face = self.merge_face.load(.acquire) orelse return service.Answer.rejected("merge_blocks face not armed");
            const t0 = clock.monotonicNs();
            const res = face.merge(face.ctx, r.head.ino, r) catch |e| return switch (e) {
                error.SlotMoved => .{ .ok = .{ .merge_blocks = .{ .kind = @backingInt(verbs.MergeBlocksReplyKind.slot_moved), .clipped = 0, .reserved = @splat(0), .new_size = 0 } } },
                error.Gone => blk: {
                    stats.record_ships_gone.inc();
                    break :blk .{ .ok = .{ .merge_blocks = .{ .kind = @backingInt(verbs.MergeBlocksReplyKind.gone), .clipped = 0, .reserved = @splat(0), .new_size = 0 } } };
                },
                error.Deferred => service.Answer.deferred("merge_blocks deferred at holder"),
                error.OutOfMemory => service.Answer.refused(error.OutOfMemory, "out of memory serving merge_blocks"),
                error.Rejected => service.Answer.rejected("merge_blocks rejected (proof missing or corrupt)"),
                error.QuotaExceeded => service.Answer.userRefused(error.QuotaExceeded, "merge_blocks quota exceeded"),
                error.Io => service.Answer.refused(error.InputOutput, "merge_blocks I/O error at holder"),
            };
            switch (res) {
                .conflict => {
                    stats.foreign_merge_conflicts.inc();
                    return .{ .ok = .{ .merge_blocks = .{ .kind = @backingInt(verbs.MergeBlocksReplyKind.conflict), .clipped = 0, .reserved = @splat(0), .new_size = 0 } } };
                },
                .served => |s| {
                    // Durability barrier on holder's ring before replying (same law as record_ship).
                    self.plane.apply.barrierSlot(route_table.slotOf(r.head.ino)) catch return service.Answer.refused(error.InputOutput, "merge_blocks barrier failed");
                    stats.record_served.inc();
                    stats.foreign_publish_served.inc();
                    if (self.served_ship) |ss| if (req.peer) |p| {
                        const wall_ns = @max(clock.monotonicNs() -| t0, 1);
                        _ = ss.note(ss.ctx, route_table.slotOf(r.head.ino), p, null, wall_ns);
                    };
                    self.sink.noteServedData(r.head.ino);
                    return .{ .ok = .{ .merge_blocks = .{ .kind = @backingInt(verbs.MergeBlocksReplyKind.served), .clipped = s.clipped, .reserved = @splat(0), .new_size = s.new_size } } };
                },
            }
        }

        fn serveShipFsync(ctx: *anyopaque, req: *const service.Request, _: []u8) service.Answer {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const r = req.payload.ship_fsync;
            if (r.volume != self.plane.volume) return service.Answer.rejected("ship_fsync names a volume this node does not hold");
            if (!self.plane.isLocal(r.ino)) {
                return .{ .ok = .{ .ship_fsync = .{ .kind = @backingInt(verbs.RecordShipReplyKind.slot_moved), .reserved = @splat(0) } } };
            }
            const face = self.write_face.load(.acquire) orelse return service.Answer.rejected("ship_fsync face not armed");
            face.fsync(face.ctx, r.ino, r.datasync != 0) catch |e| return switch (e) {
                error.SlotMoved => .{ .ok = .{ .ship_fsync = .{ .kind = @backingInt(verbs.RecordShipReplyKind.slot_moved), .reserved = @splat(0) } } },
                error.Gone => blk: {
                    stats.record_ships_gone.inc();
                    break :blk .{ .ok = .{ .ship_fsync = .{ .kind = @backingInt(verbs.RecordShipReplyKind.gone), .reserved = @splat(0) } } };
                },
                error.Deferred => service.Answer.deferred("ship_fsync deferred at holder"),
                error.OutOfMemory => service.Answer.refused(error.OutOfMemory, "out of memory serving ship_fsync"),
                error.NoSpaceLeft => service.Answer.userRefused(error.NoSpaceLeft, "ship_fsync out of space"),
                error.QuotaExceeded => service.Answer.userRefused(error.QuotaExceeded, "ship_fsync quota exceeded"),
                else => service.Answer.refused(error.InputOutput, "ship_fsync failed at holder"),
            };
            stats.foreign_fsync_served.inc();
            return .{ .ok = .{ .ship_fsync = .{ .kind = @backingInt(verbs.RecordShipReplyKind.served), .reserved = @splat(0) } } };
        }

        fn serve(ctx: *anyopaque, req: *const service.Request, _: []u8) service.Answer {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const r = req.payload.record_ship;
            if (r.head.volume != self.plane.volume) return service.Answer.rejected("record_ship names a volume this node does not hold");
            const call: Call = switch (@as(verbs.RecordShipKind, @fromBackingInt(r.head.kind))) {
                .setattr => .{ .setattr = Setattr.fromWire(r.head.setattr) },
                .setxattr => .{ .setxattr = .{ .name = r.name, .value = r.value } },
                .removexattr => .{ .removexattr = .{ .name = r.name } },
                .publish_layout => blk: {
                    if (!std.mem.eql(u8, r.name, layout.LAYOUT_XATTR_NAME)) return service.Answer.rejected("a layout publish must name the layout record");
                    break :blk .{ .publish_layout = .{ .value = r.value, .proofs = r.proofs, .promote = r.head.flags & verbs.RECORD_SHIP_PUBLISH_PROMOTE != 0, .expected_write_epoch = r.head.expected_write_epoch } };
                },
            };
            const t0 = clock.monotonicNs();
            const rep = self.apply(r.head.ino, call) catch |e| return switch (e) {
                error.SlotMoved => .{ .ok = .{ .record_ship = .{ .kind = @backingInt(verbs.RecordShipReplyKind.slot_moved), .has_inode = 0, .inode = std.mem.zeroes(verbs.InodeValueWire) } } },
                error.Gone => .{ .ok = .{ .record_ship = .{ .kind = @backingInt(verbs.RecordShipReplyKind.gone), .has_inode = 0, .inode = std.mem.zeroes(verbs.InodeValueWire) } } },
                error.Conflict => .{ .ok = .{ .record_ship = .{ .kind = @backingInt(verbs.RecordShipReplyKind.conflict), .has_inode = 0, .inode = std.mem.zeroes(verbs.InodeValueWire) } } },
                error.Deferred => service.Answer.deferred("the holder's door deferred the verb"),
                error.OutOfMemory => service.Answer.refused(error.OutOfMemory, "out of memory serving the record verb"),
                error.ValueTooLarge => service.Answer.refused(error.ValueTooLarge, "the record value is past the cap"),
                error.NoAttribute => blk: {
                    // An absent name is the caller's ENODATA, not a refusal.
                    break :blk .{ .ok = .{ .record_ship = .{ .kind = @backingInt(verbs.RecordShipReplyKind.served), .has_inode = 0, .inode = std.mem.zeroes(verbs.InodeValueWire) } } };
                },
                // The screen's class: a publish without a face or a proof,
                // a command on a plane without the striping face — typed
                // `STATUS_REJECTED`, never the merits tripwire (the
                // requester counts its terminal publish failures).
                error.Rejected => service.Answer.rejected("the holder rejected the record verb (no publish face, a block without its DMA proof, or an unarmed command)"),
                error.QuotaExceeded => service.Answer.userRefused(error.QuotaExceeded, "quota exceeded"),
                error.Io, error.HolderUnreachable => blk: {
                    stats.record_refusals.fire("a served record verb failed on its merits");
                    break :blk service.Answer.refused(error.InputOutput, "the holder could not apply the record verb");
                },
            };
            const obj_slot = route_table.slotOf(r.head.ino);
            const req_hint: ?ops.AppenderId = if (r.head.requester_id_plus1 != 0) r.head.requester_id_plus1 - 1 else null;
            const wall_ns = @max(clock.monotonicNs() -| t0, 1);
            const offered_holder: ?ops.AppenderId = if (self.served_ship) |ss|
                if (req.peer) |p| ss.note(ss.ctx, obj_slot, p, req_hint, wall_ns) else null
            else
                null;
            var w: verbs.RecordShipReply = .{ .kind = @backingInt(verbs.RecordShipReplyKind.served), .has_inode = 0, .inode = std.mem.zeroes(verbs.InodeValueWire) };
            if (offered_holder) |h| {
                w.offer_flags = verbs.STEP_OFFER_FLAG_OFFERED;
                w.offered_slot = obj_slot;
                w.holder = h;
            }
            if (rep.inode) |v| {
                w.has_inode = 1;
                w.inode = std.mem.bytesToValue(verbs.InodeValueWire, &v.encode());
            }
            return .{ .ok = .{ .record_ship = w } };
        }

        /// Apply `call` to `global` at this holder under its door: ONE
        /// entry; the own-cache and kernel invalidation after it. A verb
        /// naming an inode with NO live record here — none, or one this
        /// holder deleted (decision 0003 §DH) — is `Gone`, nothing applied
        /// (a shipped publish never plants a layout for a missing record —
        /// the ordering law a reader relies on; a member's write into a
        /// deleted file lands nowhere).
        pub fn apply(self: *Self, global: u64, call: Call) ShipError!Reply {
            if (!self.plane.isLocal(global)) return error.SlotMoved;
            if (self.plane.seams.serve_hold) |h| h.park(self.plane.io);
            if (self.truncate.load(.acquire)) |face| if (face.deleted) |deleted| if (deleted(face.ctx, global)) return gone();
            // A size change runs the holder's own size path first (its
            // commit carries the size); the verb's other fields ride the
            // entry below. A WRITE's size claim is no size change: it rides
            // the entry as `max(size, claim)` (below).
            if (call == .setattr and !call.setattr.size_claim) if (call.setattr.size) |sz| {
                const face = self.truncate.load(.acquire) orelse return error.Rejected;
                const trunc_res = if (face.truncate_as) |f|
                    f(face.ctx, global, sz, call.setattr.caller_root)
                else
                    face.truncate(face.ctx, global, sz);
                trunc_res catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.SlotMoved => error.SlotMoved,
                    error.QuotaExceeded => error.QuotaExceeded,
                    error.FileNotFound, error.StaleHandle => gone(),
                    else => error.Io,
                };
            };
            // A claim under an older epoch than the holder's last size set
            // is refused (the face clipped at the current size).
            var claim_refused = false;
            if (call == .setattr and call.setattr.size_claim and call.setattr.claim_epoch != 0) {
                const face = self.truncate.load(.acquire) orelse return error.Rejected;
                if (face.stale_claim) |stale| claim_refused = stale(face.ctx, global, call.setattr.claim_epoch) catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.SlotMoved => error.SlotMoved,
                    error.FileNotFound, error.StaleHandle => gone(),
                    else => error.Io,
                };
            }
            const a = &self.plane.apply;
            const k = route_table.effectiveIno(global);
            // The explicit flip COMMAND shipped to the holder (`setfattr -n
            // user.squeezefs.stripes -v K` from a non-holder): the striping
            // face runs it (its own intents, each under its own doors); the
            // reply is the directory's folded record.
            if (call == .setxattr and std.mem.eql(u8, call.setxattr.name, stripe.COMMAND_XATTR)) {
                const before = (a.readInode(global) catch return error.Io) orelse return error.Io;
                const face = self.plane.striping orelse return error.Rejected;
                face.flip(face.ctx, global, stripe.clampExplicitK(call.setxattr.value, self.plane.stripe_k)) catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Deferred => error.Deferred,
                    error.SlotMoved, error.StaleHolderView => error.SlotMoved,
                    error.HolderUnreachable => error.HolderUnreachable,
                    error.PathAlreadyExists, error.NotDir, error.InvalidArgument, error.NotSupported => error.Rejected,
                    else => error.Io,
                };
                stats.record_served.inc();
                return .{ .inode = (a.readInode(global) catch return error.Io) orelse before };
            }
            // Settle write custody before reading `alloc_bytes` for foreign `chown`/`chproj`
            // so parked striped writes land under the old owner before transfer.
            const is_xfer = call == .setattr and !call.setattr.atime_touch and (call.setattr.uid != null or call.setattr.gid != null or call.setattr.projid != null);
            if (is_xfer) {
                if (self.truncate.load(.acquire)) |face| if (face.settle_custody) |settle| settle(face.ctx, global);
            }
            // Layout publish: take the holder's level-1 op_guard + level-3.7
            // layout_lock BEFORE entering the slot door / tx (lock order 1 < 3.7 < 4a)
            // so a foreign promotion/punch never interleaves with a local staged
            // promotion or write's layout RMW.
            var pub_lock_buf: [64]u8 = undefined;
            var pub_lock_face: ?*const PublishFace = null;
            if (call == .publish_layout) {
                const face = self.publish.load(.acquire) orelse return error.Rejected;
                if (face.lock_publish) |lock_fn| {
                    lock_fn(face.ctx, global, &pub_lock_buf);
                    pub_lock_face = face;
                }
            }
            defer if (pub_lock_face) |face| {
                if (face.unlock_publish) |unlock_fn| unlock_fn(face.ctx, global, &pub_lock_buf, false);
            };
            // Retry loop in case `v.alloc_bytes` grew between pre-door reserve and door acquire.
            var attempts: u32 = 0;
            while (true) : (attempts += 1) {
                // Pre-reserve quota for foreign-slot `chown`/`chproj` STRICTLY BEFORE
                // taking the slot door (lock-order law).
                var xfer_res: quota_qsd.QuotaTransferReservation = .noop;
                errdefer xfer_res.release();
                if (is_xfer) {
                    if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                        const pre_v = (a.readInode(global) catch return error.Io) orelse return gone();
                        const old_trip: quota_types.QuotaTriplet = .{ .uid = pre_v.uid, .gid = pre_v.gid, .projid = pre_v.projid };
                        const new_trip: quota_types.QuotaTriplet = .{
                            .uid = call.setattr.uid orelse pre_v.uid,
                            .gid = call.setattr.gid orelse pre_v.gid,
                            .projid = call.setattr.projid orelse pre_v.projid,
                        };
                        const caller_uid: u32 = if (call.setattr.caller_root) 0 else 1;
                        xfer_res = q.reserveTransfer(old_trip, new_trip, caller_uid, pre_v.alloc_bytes) catch |e| return switch (e) {
                            error.OutOfMemory => error.OutOfMemory,
                            else => error.QuotaExceeded,
                        };
                    };
                }
                // The record is read AS ITS HOLDER's only under the slot's door
                // token, held to the entry's terminal outcome (decision 0003
                // §CQ): a moved slot's forgotten tree reads as no record (an
                // EIO and the merits tripwire), and an answer that commits
                // nothing (an atime no-op, an absent xattr) meets no door.
                var door = a.enterDoor(route_table.slotOf(global)) catch |e| return switch (e) {
                    error.SlotBusy => error.SlotMoved,
                    error.Deferred => error.Deferred,
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Io,
                };
                const t = a.store.begin(@src()) catch {
                    door.release();
                    return error.OutOfMemory;
                };
                t.door = door;
                var owned = true;
                errdefer if (owned) a.store.abandon(t);
                var v = (a.readInode(global) catch return error.Io) orelse return gone();
                const max_xfer_retries: u32 = 8; // bounded retry if alloc_bytes grew before acquiring the slot door
                if (xfer_res.active and !call.setattr.caller_root and (v.alloc_bytes > xfer_res.alloc_bytes or v.uid != xfer_res.old_trip.uid or v.gid != xfer_res.old_trip.gid or v.projid != xfer_res.old_trip.projid) and attempts < max_xfer_retries) {
                    owned = false;
                    a.store.abandon(t);
                    xfer_res.release();
                    continue;
                }
                var pub_credit_trip: quota_types.QuotaTriplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                var pub_credit_bytes: u64 = 0;
                var pub_debit_bytes: u64 = 0;
                const now: u64 = @bitCast(clock.realtimeCoarseNs());
                switch (call) {
                    .setattr => |s| if (s.atime_touch) {
                        // A non-holder's READ (charter §4 "Access time"): the
                        // stamp advances the record's atime or does nothing —
                        // a Δatime alone, no ctime (a read is no status
                        // change), nothing else of the verb read.
                        const x = s.atime orelse return error.Rejected;
                        if (!economy.laterThan(x, v.atime)) {
                            owned = false;
                            a.store.abandon(t);
                            stats.record_served.inc();
                            return .{ .inode = v };
                        }
                        t.stageDelta(key.TREE_INODES, &key.inodeKey(k), .{ .mask = record.DELTA_ATIME, .fields = .{ .atime = x } }) catch return error.OutOfMemory;
                        v.atime = x;
                        stats.record_atime_touches.inc();
                    } else {
                        var mask: u16 = record.DELTA_CTIME;
                        if (s.mode) |m| {
                            v.mode = (v.mode & S.IFMT) | (m & ~@as(u32, S.IFMT));
                            mask |= record.DELTA_MODE;
                        }
                        if (s.uid) |u| {
                            v.uid = u;
                            mask |= record.DELTA_UID;
                        }
                        if (s.gid) |g| {
                            v.gid = g;
                            mask |= record.DELTA_GID;
                        }
                        // THE CLAIM LAW: a non-holder write's bytes and their
                        // binding reached this layout through its publish
                        // before its claim, so the claim raises the size and
                        // touches no byte — the truncate-up path's extension
                        // zeros would land over [size, claim), the claimer's own
                        // bytes (a joiner's `>>` read back zeros on both
                        // mounts); a claim at or below the size moves nothing.
                        if (s.size) |sz| {
                            v.size = if (!s.size_claim) sz else if (claim_refused) v.size else @max(v.size, sz);
                            mask |= record.DELTA_SIZE;
                        }
                        if (s.size_claim) stats.record_size_claims.inc();
                        if (claim_refused) stats.record_size_claims_refused.inc();
                        if (s.atime) |x| {
                            v.atime = x;
                            mask |= record.DELTA_ATIME;
                        }
                        if (s.mtime) |x| {
                            v.mtime = x;
                            mask |= record.DELTA_MTIME;
                        }
                        // The attribute bits alone: STRIPE is the format's.
                        if (s.flags) |f| {
                            v.flags = (v.flags & ~record.INODE_FLAGS_ATTR) | (f & record.INODE_FLAGS_ATTR);
                            mask |= record.DELTA_FLAGS;
                        }
                        if (s.projid) |p| {
                            v.projid = p;
                            mask |= record.DELTA_PROJID;
                        }
                        // KILLPRIV_V2 at the holder: the mode strip and the
                        // caps xattr's Delete ride this tx, as the local
                        // truncate's `killpriv` (the writer's kernel told the
                        // writer; the holder never sees the flag otherwise).
                        if (s.kill_suidgid) {
                            v.mode = economy.killSuidgidMode(v.mode);
                            mask |= record.DELTA_MODE;
                            if (try self.findXattr(k, CAPS_XATTR)) |hit| t.stageDelete(key.TREE_XATTRS, &hit.k) catch return error.OutOfMemory;
                            stats.record_killpriv_strips.inc();
                        }
                        v.ctime = s.ctime orelse now;
                        t.stageDelta(key.TREE_INODES, &key.inodeKey(k), .{ .mask = mask, .fields = v }) catch return error.OutOfMemory;
                        if (xfer_res.active) {
                            xfer_res.alloc_bytes = v.alloc_bytes;
                            xfer_res.stage(t) catch return error.OutOfMemory;
                        }
                    },
                    .setxattr => |x| {
                        try self.stageXattr(t, k, x.name, x.value);
                        v.ctime = now;
                        t.stageDelta(key.TREE_INODES, &key.inodeKey(k), record.InodeDelta.ctime(now)) catch return error.OutOfMemory;
                    },
                    .removexattr => |x| {
                        const hit = (try self.findXattr(k, x.name)) orelse {
                            // Served (the answer is the caller's ENODATA).
                            stats.record_served.inc();
                            return error.NoAttribute;
                        };
                        t.stageDelete(key.TREE_XATTRS, &hit.k) catch return error.OutOfMemory;
                        v.ctime = now;
                        t.stageDelta(key.TREE_INODES, &key.inodeKey(k), record.InodeDelta.ctime(now)) catch return error.OutOfMemory;
                    },
                    .publish_layout => |p| {
                        // The layout record AND its `±ref` diff through the data
                        // plane's face (the refs live in this slot tree); the
                        // layout record is the control plane's: no token
                        // carries it beside the object's own.
                        const face = self.publish.load(.acquire) orelse return error.Rejected;
                        var occ: [256]u8 = undefined;
                        var n: usize = 0;
                        const hit = try self.scanXattr(k, layout.LAYOUT_XATTR_NAME, &occ, &n);
                        const prev: ?[]u8 = if (hit) |h| ((a.store.lookup(a.gpa, key.TREE_XATTRS, &h.k) catch return error.Io) orelse return error.Io) else null;
                        defer if (prev) |pv| a.gpa.free(pv);
                        const coll: u8 = if (hit) |h| h.k[h.k.len - 1] else (key.firstFreeCollSeq(occ[0..n]) orelse return error.ValueTooLarge);
                        const staged_before = t.staged.items.len;
                        face.stage(face.ctx, t, k, coll, prev, p.value, p.proofs, p.promote, p.expected_write_epoch) catch |e| return switch (e) {
                            error.OutOfMemory => error.OutOfMemory,
                            error.QuotaExceeded => error.QuotaExceeded,
                            error.Conflict => error.Conflict,
                            error.Rejected, error.ProofMissing => error.Rejected,
                        };
                        if (self.qsd.load(.acquire)) |q| if (q.anyEnforced()) {
                            var new_alloc: ?u64 = null;
                            for (t.staged.items[staged_before..]) |op| {
                                if (op.tree_id == key.TREE_INODES and op.kind == .delta) {
                                    if (record.InodeDelta.decode(op.value)) |d| {
                                        if (d.mask & record.DELTA_ALLOC_BYTES != 0) new_alloc = d.fields.alloc_bytes;
                                    } else |_| {}
                                }
                            }
                            if (new_alloc) |na| {
                                pub_credit_trip = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                                if (na < v.alloc_bytes) {
                                    pub_credit_bytes = v.alloc_bytes - na;
                                    q.stageCredit(pub_credit_trip, pub_credit_bytes, 0, t) catch return error.OutOfMemory;
                                } else if (na > v.alloc_bytes) {
                                    pub_debit_bytes = na - v.alloc_bytes;
                                    q.stageDebit(pub_credit_trip, pub_debit_bytes, 0, t) catch return error.OutOfMemory;
                                }
                            }
                        };
                    },
                }
                owned = false;
                t.ack_at_apply = true;
                a.store.commit(t) catch |e| return switch (Store.coreError(e)) {
                    error.SlotMoved => error.SlotMoved,
                    error.Deferred => error.Deferred,
                    error.OutOfMemory => error.OutOfMemory,
                    error.ValueTooLarge => error.ValueTooLarge,
                    else => error.Io,
                };
                // Drop layout_lock + op_guard after commit and before barrier,
                // invalidating the holder's read view and bumping write_epoch.
                if (pub_lock_face) |face| {
                    pub_lock_face = null;
                    if (face.unlock_publish) |unlock_fn| unlock_fn(face.ctx, global, &pub_lock_buf, true);
                }
                xfer_res.finish();
                if (pub_credit_bytes != 0) {
                    if (self.qsd.load(.acquire)) |q| q.credit(pub_credit_trip, pub_credit_bytes, 0, null) catch {};
                } else if (pub_debit_bytes != 0) {
                    if (self.qsd.load(.acquire)) |q| q.recordBypassDebit(pub_credit_trip, pub_debit_bytes, 0) catch {};
                }
                // The reply follows the holder's durability lane: the writer
                // acks its application on this answer (a publish's bytes, a
                // size claim) and cannot barrier this holder's ring itself.
                a.barrierSlot(route_table.slotOf(global)) catch return error.Io;
                stats.record_served.inc();
                if (call.isPublish()) stats.foreign_publish_served.inc();
                self.sink.noteServed(global, call.isPublish());
                return .{ .inode = v };
            }
        }

        /// A verb on an object with no live record here: counted, `Gone`.
        fn gone() ShipError {
            stats.record_ships_gone.inc();
            return error.Gone;
        }

        pub const XattrHit = struct { k: [key.XATTR_KEY_LEN]u8 };

        /// The xattr record of `name` under KEY ino `k`, if any.
        pub fn findXattr(self: *Self, k: u64, name: []const u8) ShipError!?XattrHit {
            var occ: [256]u8 = undefined;
            var n: usize = 0;
            return self.scanXattr(k, name, &occ, &n);
        }

        fn scanXattr(self: *Self, k: u64, name: []const u8, occ: *[256]u8, n: *usize) ShipError!?XattrHit {
            const a = &self.plane.apply;
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(a.gpa, &kvs);
            const h = key.xattrNameHash56(name, a.store.nameKey());
            const start = key.xattrKey(k, h, 0);
            const end = key.xattrKey(k, h, std.math.maxInt(u8));
            a.store.range(a.gpa, key.TREE_XATTRS, &start, &end, 256, &kvs) catch return error.Io;
            n.* = 0;
            var hit: ?XattrHit = null;
            for (kvs.items) |kv| {
                occ[n.*] = kv.key[kv.key.len - 1];
                n.* += 1;
                const xv = record.XattrValue.decode(kv.value) catch return error.Io;
                if (hit == null and std.mem.eql(u8, xv.name, name)) {
                    var hk: [key.XATTR_KEY_LEN]u8 = undefined;
                    @memcpy(&hk, kv.key[0..key.XATTR_KEY_LEN]);
                    hit = .{ .k = hk };
                }
            }
            return hit;
        }

        fn stageXattr(self: *Self, t: *tx.KvTx, k: u64, name: []const u8, value: []const u8) ShipError!void {
            var occ: [256]u8 = undefined;
            var n: usize = 0;
            const xk = if (try self.scanXattr(k, name, &occ, &n)) |hit| hit.k else blk: {
                const coll = key.firstFreeCollSeq(occ[0..n]) orelse return error.ValueTooLarge;
                break :blk key.xattrKey(k, key.xattrNameHash56(name, self.plane.apply.store.nameKey()), coll);
            };
            const buf = self.plane.apply.gpa.alloc(u8, 1 + name.len + value.len) catch return error.OutOfMemory;
            defer self.plane.apply.gpa.free(buf);
            const enc = (record.XattrValue{ .name = name, .value = value }).encodeInto(buf) catch return error.Rejected;
            t.stagePut(key.TREE_XATTRS, &xk, enc) catch return error.OutOfMemory;
        }
    };
}

// ---------------------------------------------------------------------------
// Tests: the pure arms; the ship rides `two_holders.zig`.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the setattr words round-trip through the wire; the served sink: attrs-only INVAL for a record verb, whole-inode for a publish, the PRUNE iff writeback ∧ uapi ≥ 7.45; a dirty entry beside a publish is the tripwire" {
    const sa: Setattr = .{ .mode = 0o640, .mtime = 123, .size = 9 };
    const back = Setattr.fromWire(sa.toWire());
    try testing.expectEqual(@as(?u32, 0o640), back.mode);
    try testing.expectEqual(@as(?u64, 123), back.mtime);
    try testing.expectEqual(@as(?u64, 9), back.size);
    try testing.expectEqual(@as(?u32, null), back.uid);
    try testing.expectEqual(@as(?u32, null), back.flags);
    // A shipped flag set carries the attribute bits alone (IMMUTABLE here).
    const fl: Setattr = .{ .flags = record.INODE_FLAG_IMMUTABLE };
    try testing.expectEqual(@as(?u32, record.INODE_FLAG_IMMUTABLE), Setattr.fromWire(fl.toWire()).flags);
    try testing.expect(fl.toWire().valid == verbs.SETATTR_FLAGS);
    const Rec = struct {
        invals: u32 = 0,
        prunes: u32 = 0,
        last_off: i64 = 0,
        last_len: i64 = 0,
        drops: u32 = 0,
        verdict: DiscardVerdict = .discarded,
        fn inval(ctx: *anyopaque, _: u64, off: i64, len: i64) error{QueueFull}!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.invals += 1;
            self.last_off = off;
            self.last_len = len;
        }
        fn prune(ctx: *anyopaque, _: []const u64) error{QueueFull}!void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).prunes += 1;
        }
        fn drop(ctx: *anyopaque, _: u64) void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).drops += 1;
        }
        fn discard(ctx: *anyopaque, _: u64) DiscardVerdict {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).verdict;
        }
    };
    var rec: Rec = .{};
    var sink: ServedSink = .{ .caches = .{ .ctx = &rec, .dropAttr = &Rec.drop, .discardLayout = &Rec.discard }, .kernel = .{ .ctx = &rec, .invalInode = &Rec.inval, .prune = &Rec.prune }, .caps = .{ .writeback_cache = false, .prune_capable = true } };
    sink.noteServed(9, false);
    try testing.expectEqual(@as(u32, 1), rec.drops);
    try testing.expectEqual(@as(i64, -1), rec.last_off);
    try testing.expectEqual(@as(u32, 0), rec.prunes);
    sink.caps.writeback_cache = true;
    sink.noteServed(9, true);
    try testing.expectEqual(@as(i64, 0), rec.last_off);
    try testing.expectEqual(@as(u32, 1), rec.prunes);
    sink.caps.prune_capable = false;
    sink.noteServed(9, true);
    try testing.expectEqual(@as(u32, 1), rec.prunes);
    try testing.expectEqual(@as(u32, 3), rec.invals);
    // The dirty law.
    rec.verdict = .dirty_kept;
    const kept0 = stats.served_mutation_dirty_kept.load();
    sink.noteServed(9, false);
    try testing.expectEqual(kept0 + 1, stats.served_mutation_dirty_kept.load());
    stats.served_publish_over_dirty_entry.resetLogBudgetForTest();
    @import("../../../core/log.zig").testing.expectErrorLogs(1);
    sink.noteServed(9, true);
    try @import("../../../core/log.zig").testing.expectAllFired();
    rec.verdict = .held_skipped;
    const skipped0 = stats.served_mutation_discard_skipped.load();
    sink.noteServed(9, false);
    try testing.expectEqual(skipped0 + 1, stats.served_mutation_discard_skipped.load());
    // Range-scoped served data invalidation (`noteServedDataRange`).
    sink.noteServedDataRange(9, 4096, 8192);
    try testing.expectEqual(@as(i64, 4096), rec.last_off);
    try testing.expectEqual(@as(i64, 8192), rec.last_len);
    sink.noteServedDataRange(9, 4096, 0);
    try testing.expectEqual(@as(i64, 0), rec.last_off);
    try testing.expectEqual(@as(i64, 0), rec.last_len);
    sink.noteServedData(9);
    try testing.expectEqual(@as(i64, 0), rec.last_off);
    try testing.expectEqual(@as(i64, 0), rec.last_len);
}
