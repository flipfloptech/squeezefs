//! The HOLDER side of GPFS-strict read tokens (charter §5.5 "Tokens —
//! GPFS-strict, the ONLY foreign-read method"; `docs/porting/
//! sym_tokens_intents_striping.md` §1.1, §1.3 G/R/A/L, §1.4, §1.5, §1.12):
//! the per-object grant table (object = an inode with its carried xattrs,
//! or a directory's dentry set paged by cookie — never the slot), the
//! `GrantPassGate` register-then-check park, the recall-and-wait the
//! conveyor pass runs at A1½ with the lease verdicts and the departure
//! sweep, the grant page builder under the ONE byte budget, and the
//! holder-side `dlm_token_*` family. PORTABLE: the device is behind
//! `RecordSource`, the wire behind `Pusher`, the membership owner behind
//! `LeaseOracle`.
//!
//! The two tables are two mutexed maps (the lane and the gate); each side
//! takes BOTH locks one per step, so the locks' acquire/release chains
//! order the steps and no extra fence is claimed — `grant_gate_model.zig`
//! proves the law and both weakenings. A grant concurrent with a pass is
//! either RECALLED (the pass saw the holder) or PARKED to the settle and
//! served the post-commit records (the grant saw the mark) — never
//! neither.
//!
//! Measured (`.benchmarks/…pr5-tokens.md` §3, the D1 arithmetic): the
//! pass's recall of a 64-reader broadcast = 2.30 ms (`send` 1.38 +
//! `drain` 0.40 + `ack` 0.51 ms, in-process loopback, debug) — the cost a
//! `setattr` of an object 64 members cache pays before its ring admission;
//! `free_grace_hold_ms` under tokens ≈ 2.3 ms against the 2 724 ms
//! epoch-fan-in composite it replaced.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const counters = @import("../../../core/counters.zig");
const errors = @import("../../../core/errors.zig");
const log = @import("../../../core/log.zig");
const clock = @import("../../../core/clock.zig");
const knobs = @import("../../../core/knobs.zig");
const sync = @import("../../../sync/sync.zig");
const verbs = @import("../../../wire/verbs.zig");
const codec = @import("../../../wire/codec.zig");
const frame = @import("../../../wire/frame.zig");
const record = @import("../../record.zig");
const key = @import("../../key.zig");
const tx = @import("../../tx.zig");
const tree = @import("../../tree.zig");

const assert = std.debug.assert;
const ns_per_ms: u64 = std.time.ns_per_ms;
const ns_per_s: u64 = std.time.ns_per_s;

pub const Object = u64;
pub const ClientId = u64;

/// `Holder.prepare`: what runs before a grant of `object` is served.
pub const PrepareSeam = struct {
    ctx: *anyopaque,
    run: *const fn (ctx: *anyopaque, io: Io, object: Object) void,
    /// The check AFTER the registration (register-then-check,
    /// `extension_watch_model.zig`): true when the object holds holder
    /// state the page must not miss that `run` has not landed — a size
    /// claim parked since `run` ran, by a write whose look at the
    /// registration filter preceded this grant's registration. The grant
    /// then runs `run` again, registered. Read under the state's own lock
    /// (the pairing), never off a racy fast path.
    pending: ?*const fn (ctx: *anyopaque, object: Object) bool = null,
    /// The holder's size epoch of the object, read BEFORE the page's
    /// records (`GrantPageHead.size_epoch`): a truncate after the read
    /// makes a claim under it stale, never the reverse.
    size_epoch: ?*const fn (ctx: *anyopaque, object: Object) u64 = null,
    /// The holder's per-ino in-place write epoch (`GrantPageHead.write_epoch`),
    /// read AFTER registration (SeqCst Dekker pair with W1's bump + watch
    /// read, `shared_write_model.W1Watch`) and BEFORE the records: a foreign
    /// sub-block `merge_blocks` presents it so a holder W1 patch conflicts
    /// rather than being clobbered.
    write_epoch: ?*const fn (ctx: *anyopaque, object: Object) u64 = null,
    /// The object was deleted at its holder (decision 0003 §DH): the
    /// holder's final FORGET at nlink 0 discarded its custody and its
    /// destroy is pending, so every grant is `gone`. Read AFTER the
    /// registration — the registration raises the watch cell (SeqCst), the
    /// check reads the delete registry's filter cell (SeqCst); the delete
    /// raises that cell, THEN reads the watch (`mayHoldOrdered`) to recall
    /// what was granted before it: one of the two sees the other
    /// (`delete_watch_model.zig`). A live object's check is one load.
    deleted: ?*const fn (ctx: *anyopaque, object: Object) bool = null,
};

// ---------------------------------------------------------------------------
// Constants — value and WHY.
// ---------------------------------------------------------------------------

/// `T_owner`, the membership lease TTL (charter §5.5 "home shard evicts
/// at `T_owner` (45 s)"): the recall DEADLINE on the token lane by
/// derivation — never a p99 ("a process-wide evidence read made one
/// suite's fast acks the next suite's 1 ms deadline"); past the TTL the
/// fence arithmetic bounds the client anyway (decision 0002 row 258).
pub const T_OWNER_NS: u64 = 45 * ns_per_s;
pub const RECALL_DEADLINE_NS: u64 = T_OWNER_NS;
/// Half the control frame for the xattrs + dentries of ONE grant page,
/// half for attrs/framing/MAC — the encode check's conservative split.
/// "One value (≤ the record cap) always fits an empty page."
pub const GRANT_PAGE_BUDGET: usize = frame.CONTROL_CAP / 2;
/// Floor byte budget for a dentry grant page after repeated mid-build recall
/// retries (`serveGrant` attempt > 0): holds ~16–20 dentries (~5 µs to build
/// with key-range seek) so a hot mutating directory slips cleanly between
/// commits while still covering any single-name `Wants.forName` lookup in 1 RPC.
pub const HOT_DIR_GRANT_FLOOR_BYTES: usize = 1 << 10; // 1 KiB floor (>= NAME_MAX + header, ~20 typical dentries)
/// Maximum right-shift applied to the dentry grant budget on retry
/// (`512 KiB >> 9 = 1 KiB == HOT_DIR_GRANT_FLOOR_BYTES`).
const HOT_DIR_RETRY_SHIFT_MAX: u5 = 9; // log2(GRANT_PAGE_BUDGET / HOT_DIR_GRANT_FLOOR_BYTES)
/// Bounded yield window for `GrantPassGate.passBegin` when a starved
/// `serveGrant` (`attempt >= FAIR_BUILD_ATTEMPT`) is waiting for or running a
/// 1 KiB read-only `buildPage`: long enough for a RAM/NVMe B-tree page read to
/// finish between commits (~10-100 µs) while strictly bounded so `passBegin`
/// can never AB-BA deadlock against `conveyor.resident_waiters`.
const FAIR_BUILD_YIELD_NS: u64 = 500 * std.time.ns_per_us; // 500 µs bounded yield: breaks livelock, deadlock-free by construction
const FAIR_BUILD_ATTEMPT: u32 = 1; // 1 retry confirms active commit contention before requesting a bounded fair build yield
/// Stack-bounded wave size for concurrent recall pushes in `recallAndWait`.
const PARALLEL_PUSH_CHUNK: usize = 16;
/// The reader charges 128 B per cached entry (entry + bucket + index
/// header) and 24 B per dentry (cookie + ino + type + index slot) beside
/// its name; the holder charges a page's dentry as the wire encodes it —
/// the 24 B head and the name padded to `codec.TAIL_ALIGN` — never less
/// than the reader accounts, and never past the scratch half it encodes
/// into (decision 0003 §DI: charged bare, 16,385 six-byte names overflowed
/// it).
pub const TOKEN_ENTRY_BYTES: u64 = 128;
pub const DIR_RECORD_BYTES: u64 = 24;
/// A block-map record the same way: 16 B (index + len + the value's
/// length) beside its value (≤ `verbs.MAP_VALUE_MAX`).
pub const MAP_RECORD_BYTES: u64 = 16;
/// The expiry tick floor: below 1 ms a re-read of an UNKNOWN-remaining
/// lease degenerates into a spin; acks and the earliest live expiry wake
/// the pass earlier.
pub const EXPIRY_TICK_FLOOR_NS: u64 = 1 * ns_per_ms;

/// The pass's park tick: `max(deadline / 4, 1 ms)` — bounds how late an
/// unknown-remaining lease is re-read.
pub fn expiryTickNs(deadline_ns: u64) u64 {
    return @max(deadline_ns / 4, EXPIRY_TICK_FLOOR_NS);
}

/// Holder grant-table object capacity bounds: floor 64 Ki objects (~12 MiB
/// watch + map), ceiling 1 Mi objects (4 MiB watch array; caps holder RAM).
pub const TOKEN_OBJECTS_FLOOR: u32 = 1 << 16;
pub const TOKEN_OBJECTS_CEIL: u32 = 1 << 20;
/// Proactive holder trim high-water fraction (`3 / 4` of `cap_objects`):
/// starts reclaiming idle grants with 25% headroom so read-only scans across
/// > `cap_objects` files never hit `TableFull`.
const TRIM_HIGH_WATER_NUM: usize = 3;
const TRIM_HIGH_WATER_DEN: usize = 4;
/// Objects recalled per `sweepAndTrim` tick: capped at `RECALL_BATCH_MAX / 4`
/// (4096 objects = 32 KiB frame, ~2 ms RTT) and `cap_objects / 4` for small caps.
const TRIM_BATCH_MAX: usize = verbs.RECALL_BATCH_MAX / 4;
const TRIM_BATCH_DIV: usize = 4;

/// Derived holder grant-table object cap from one reader's records budget:
/// `4 × (records_budget_bytes / TOKEN_ENTRY_BYTES)`, clamped to
/// `[TOKEN_OBJECTS_FLOOR, TOKEN_OBJECTS_CEIL]`, so even a single reader's
/// full cache (e.g. 89k entries at 2.78 GiB budget) or 4 concurrent readers'
/// disjoint working sets fit without tripping `TableFull`.
pub fn tokenObjectsCap(records_budget_bytes: u64) u32 {
    const per_reader = records_budget_bytes / TOKEN_ENTRY_BYTES;
    return @intCast(std.math.clamp(per_reader *| 4, @as(u64, TOKEN_OBJECTS_FLOOR), @as(u64, TOKEN_OBJECTS_CEIL)));
}

comptime {
    assert(GRANT_PAGE_BUDGET == 512 * 1024);
    // A page's record charges are the encoder's heads (`buildPage`).
    assert(DIR_RECORD_BYTES == codec.wireSize(verbs.DirRecordHead));
    assert(MAP_RECORD_BYTES == codec.wireSize(verbs.MapRecordHead));
    assert(verbs.RECALL_BATCH_MAX == 16_384);
    assert(expiryTickNs(RECALL_DEADLINE_NS) == 11_250 * ns_per_ms);
    assert(tokenObjectsCap(1 << 20) == TOKEN_OBJECTS_FLOOR);
    assert(tokenObjectsCap(11_403_264) == 356_352);
    assert(tokenObjectsCap(64 << 20) == TOKEN_OBJECTS_CEIL);
}

// ---------------------------------------------------------------------------
// Instruments — the holder-side `dlm_token_*` family.
// ---------------------------------------------------------------------------

pub const stats = struct {
    pub var dlm_token_grants_served: counters.ShardedCounter = .{};
    /// A grant of an object its holder deleted (decision 0003 §DH: the
    /// holder's final FORGET at nlink 0, its destroy pending) answered
    /// `gone`, the registration retracted — the member's ESTALE.
    pub var dlm_token_grants_deleted: counters.ShardedCounter = .{};
    /// Grants recalled; closure `recalls ≡ recall_acks + recall_expired_
    /// with_lease + recall_timeouts_live` per holder at rest.
    pub var dlm_token_recalls: counters.ShardedCounter = .{};
    pub var dlm_token_recall_acks: counters.ShardedCounter = .{};
    /// A recall completed at the reader's lease expiry (or an UNKNOWN
    /// lease past the deadline): the token is retired, the commit proceeds.
    pub var dlm_token_recall_expired_with_lease: counters.ShardedCounter = .{};
    /// A recall unacked by a LIVE member past its lease TTL (must-stay-0):
    /// the token is retired and the commit PROCEEDS — the fence
    /// arithmetic bounds the client.
    pub var dlm_token_recall_timeouts_live: counters.Tripwire = .init("dlm_token_recall_timeouts_live");
    /// Grants a departed/evicted member lost at the owner's word (not
    /// under a recall — those complete as `expired_with_lease`).
    pub var dlm_token_lease_swept_grants: counters.ShardedCounter = .{};
    /// A grant for a slot another appender leases: `NotHolder{holder}`.
    pub var dlm_token_not_holder_redirects: counters.ShardedCounter = .{};
    /// A grant for a slot whose lessee the owner lists DEAD: `HolderDead`,
    /// never a dial.
    pub var dlm_token_holder_dead_redirects: counters.ShardedCounter = .{};
    /// A member whose lease the owner says EXPIRED reached a token verb:
    /// `NotMember`, nothing registered. A state the protocol answers, not
    /// a fault (decision 0003 §AE.3): a frame the member sent while live is
    /// served after its deadline whenever its session queued it — behind
    /// its own grant parked on its own pending recall, which completes only
    /// at the lease's expiry (the shared hot directory row's killed holder).
    pub var dlm_token_nonmember_refusals: counters.ShardedCounter = .{};
    /// A `CustodyGrant` whose words the screen refused (must-stay-0).
    pub var dlm_token_custody_rejected: counters.Tripwire = .init("dlm_token_custody_rejected");
    pub var dlm_token_releases: counters.ShardedCounter = .{};
    /// Passes that recalled anything (ONE batch per pass whatever the
    /// union's size — 16 co-queued commits on one object are one batch).
    pub var dlm_token_recall_batches: counters.ShardedCounter = .{};
    /// Grants parked on an object a pass had in flight.
    pub var dlm_token_grant_parks: counters.ShardedCounter = .{};
    /// Grants whose post-registration check found holder state a write
    /// parked after the pre-registration landing (`PrepareSeam.pending`):
    /// landed again, registered.
    pub var dlm_token_grant_late_landings: counters.ShardedCounter = .{};
    /// Grants that waited out a pending recall of their own `(client,
    /// object)` before registering afresh.
    pub var dlm_token_regrant_under_recall_waits: counters.ShardedCounter = .{};
    /// Grants a pass found past the recall deadline while parked: refused
    /// EAGAIN, never served pre-commit records.
    pub var dlm_token_grant_park_refusals: counters.ShardedCounter = .{};
    /// Live grants across every object (the table's population).
    pub var dlm_token_outstanding: counters.Gauge = .{};
    /// Grants a recall's ack KEPT registered for the kernel pin (decision
    /// 0003 §AG.2 at the holder): the reader's kernel may still serve
    /// what it was told under the token, so the next change recalls it.
    pub var dlm_token_recall_pins: counters.ShardedCounter = .{};
    /// Pinned grants that left the table at their pin's end unclaimed.
    pub var dlm_token_recall_pins_expired: counters.ShardedCounter = .{};
    /// Readers recalled per object per batch: buckets 1–8 exact, ≤16, ≤32,
    /// ≤64, >64 (the conveyor's group-size law; p99 = R in the broadcast
    /// shape).
    pub var dlm_token_recall_fanout: [12]counters.ShardedCounter = @splat(.{});
    /// `dlm_token_recall_rtt_ns` EXACT-SUM per batch: `send` = call → the
    /// last frame pushed, `drain` = → the last ack's arrival, `ack` = →
    /// the pass observing it; cuts clamped monotone into `[t0, t_end]` so
    /// `send + drain + ack ≡ total` to the nanosecond. Measured 64-reader
    /// broadcast: 1 384 804 + 401 135 + 514 468 = 2 300 407 ns.
    pub var dlm_token_recall_rtt_send: counters.ShardedLatencyHistogram = .{};
    pub var dlm_token_recall_rtt_drain: counters.ShardedLatencyHistogram = .{};
    pub var dlm_token_recall_rtt_ack: counters.ShardedLatencyHistogram = .{};
    pub var dlm_token_recall_rtt_total: counters.ShardedLatencyHistogram = .{};
};

pub fn fanoutBucket(n: usize) usize {
    if (n <= 8) return @max(n, 1) - 1;
    if (n <= 16) return 8;
    if (n <= 32) return 9;
    if (n <= 64) return 10;
    return 11;
}

// ---------------------------------------------------------------------------
// Seams.
// ---------------------------------------------------------------------------

/// The membership owner's word on a client (spec §1.12 `LeaseVerdict`):
/// `live` (deadline ahead of the owner's clock), `expired` (past it — or
/// not listed: any holder the owner does not list has LEFT or been
/// EVICTED), `unknown` (no owner installed — the in-process contracts:
/// waited for like live, expiry counted with the lease).
pub const LeaseVerdict = enum { live, expired, unknown };

pub const LeaseOracle = struct {
    ctx: ?*anyopaque,
    /// `since_ns`: the instant the client was last in contact with this
    /// holder (its latest grant ask; `now_ns` for an ask in hand) — a
    /// word OLDER than that contact cannot call the client's absence a
    /// death (a joiner's census view; the owner's roster ignores it).
    verdict: *const fn (ctx: ?*anyopaque, client: ClientId, since_ns: u64, now_ns: u64) LeaseVerdict,
    /// Remaining ns of a live lease at `now`; null = unknown.
    remaining: *const fn (ctx: ?*anyopaque, client: ClientId, now_ns: u64) ?u64,

    /// No owner installed: every client unknown.
    pub const none: LeaseOracle = .{ .ctx = null, .verdict = &unknownVerdict, .remaining = &noRemaining };

    fn unknownVerdict(_: ?*anyopaque, _: ClientId, _: u64, _: u64) LeaseVerdict {
        return .unknown;
    }
    fn noRemaining(_: ?*anyopaque, _: ClientId, _: u64) ?u64 {
        return null;
    }
};

/// What a pushed frame came back as (the reader's reply, or its absence).
pub const PushVerdict = enum {
    /// The push's reply carried the ack.
    acked,
    /// No session to the reader (unbound endpoint, a dead dial): the frame
    /// stays pending until the reader's lease expiry retires it.
    unreachable_,
};

/// The names a recall carries (decision 0003 §AB.2): the dentries the
/// batch changes, each under its parent object; `unnamed` = the batch
/// changed a dentry no note names (the reader drops every dentry).
pub const RecallNames = struct {
    notes: []const tx.NameNote = &.{},
    unnamed: bool = false,
};

/// The wire: ONE push of one frame to one reader (the holder dials the
/// reader's listener). `names` are the frame's: those under its objects.
pub const Pusher = struct {
    ctx: *anyopaque,
    push: *const fn (ctx: *anyopaque, client: ClientId, frame_id: u64, objects: []const Object, names: RecallNames) PushVerdict,
    /// True when `push` is thread-safe across distinct clients (e.g. `LinkPusher`):
    /// `recallAndWait` fans multi-reader pushes out concurrently over `io.async`.
    parallel: bool = false,
};

/// The notes whose parent is one of `objects` (sorted ascending): a
/// reader is told only the names under the objects it held.
fn namesUnder(gpa: Allocator, objects: []const Object, names: RecallNames) Allocator.Error!RecallNames {
    var out: std.ArrayListUnmanaged(tx.NameNote) = .empty;
    errdefer out.deinit(gpa);
    for (names.notes) |n| {
        if (std.sort.binarySearch(Object, objects, n.parent, orderObject) == null) continue;
        try out.append(gpa, n);
    }
    return .{ .notes = try out.toOwnedSlice(gpa), .unnamed = names.unnamed };
}

fn orderObject(a: Object, b: Object) std.math.Order {
    return std.math.order(a, b);
}

pub const SourceError = error{ Io, Corrupt, OutOfMemory };

pub const XattrRec = struct { name: []const u8, value: []const u8 };
pub const DirRec = struct { cookie: u64, child_ino: u64, file_type: u8, name: []const u8 };

/// The holder's records (the backend's trees; a RAM store in the
/// contracts): the FOLDED inode (pending times folded in), the carried
/// xattr set SORTED by name, the dentries in cookie order.
pub const RecordSource = struct {
    ctx: *anyopaque,
    /// null = absent (`Gone`).
    inode: *const fn (ctx: *anyopaque, object: Object) SourceError!?record.InodeValue,
    /// Every carried xattr of `object` in name order, appended to `out`
    /// (bytes owned by `arena`).
    xattrs: *const fn (ctx: *anyopaque, arena: Allocator, object: Object, out: *std.ArrayList(XattrRec)) SourceError!void,
    /// Up to `max` dentries of directory `object` in cookie order STRICTLY
    /// after cookie `after` (0 = start); true when more remain past them.
    dentries: *const fn (ctx: *anyopaque, arena: Allocator, object: Object, after: u64, max: usize, out: *std.ArrayList(DirRec)) SourceError!bool,
    /// Block `from`'s neighbourhood of tree-mapped file `object`'s block
    /// map in index order: the record covering `from` from strictly before
    /// it (the last such coverer — the read law's floor), then up to `max`
    /// records keyed at or above `from` (values owned by `arena`); true
    /// when more remain past them. A file with no tree records answers
    /// none.
    blockMap: *const fn (ctx: *anyopaque, arena: Allocator, object: Object, from: u32, max: usize, out: *std.ArrayList(record.MapRecordView)) SourceError!bool,
};

/// `RecordSource.blockMap` over any store answering
/// `range(gpa, tree_id, start, end, max, out)` with the block-map tree's
/// raw records: the floor (the last record keyed in `[from − (RUN_LEN_MAX
/// − 1), from)` covering `from` — a run never spans more, the format's
/// floor law) then up to `max` records keyed at or above `from`.
pub fn blockMapWindow(gpa: Allocator, arena: Allocator, store: anytype, object: Object, from: u32, max: usize, out: *std.ArrayList(record.MapRecordView)) SourceError!bool {
    if (from > 0) {
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(gpa, &kvs);
        const lo = key.blockMapKey(object, from -| (record.RUN_LEN_MAX - 1)) catch return error.Corrupt;
        const hi = key.blockMapKey(object, from - 1) catch return error.Corrupt;
        store.range(gpa, key.TREE_BLOCK_MAP, &lo, &hi, record.RUN_LEN_MAX, &kvs) catch |e| return sourceErr(e);
        var floor: ?record.MapRecordView = null;
        for (kvs.items) |kv| {
            const m = try mapView(object, kv);
            if (m.covers(from)) floor = m;
        }
        if (floor) |m| try out.append(arena, .{ .index = m.index, .len = m.len, .value = try arena.dupe(u8, m.value) });
    }
    var kvs: std.ArrayList(tree.KeyValue) = .empty;
    defer tree.deinitKeyValues(gpa, &kvs);
    const range = key.indexRangeFrom(object, from);
    store.range(gpa, key.TREE_BLOCK_MAP, &range.lo, &range.hi, max + 1, &kvs) catch |e| return sourceErr(e);
    for (kvs.items, 0..) |kv, i| {
        if (i == max) return true;
        const m = try mapView(object, kv);
        try out.append(arena, .{ .index = m.index, .len = m.len, .value = try arena.dupe(u8, m.value) });
    }
    return false;
}

fn mapView(object: Object, kv: tree.KeyValue) SourceError!record.MapRecordView {
    const k = key.BlockMapKey.decode(kv.key) catch return error.Corrupt;
    if (k.ownerIno() != object) return error.Corrupt;
    const e = record.MapEntry.decode(kv.value) catch return error.Corrupt;
    return .{ .index = k.blockIndex(), .len = e.runLen(), .value = kv.value };
}

fn sourceErr(e: anyerror) SourceError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Corrupt => error.Corrupt,
        else => error.Io,
    };
}

/// `token_carried_xattr(name)`: the user-visible allowlist ∪ `layout` ∪
/// `system.symlink`. Every other internal record (`writer_claim`,
/// `client:`, `job:`, the planes' own) is the CONTROL plane's — projected,
/// never tokened, and its write recalls nothing (`KvTx.token_quiet`).
pub fn isCarriedXattr(name: []const u8) bool {
    if (std.mem.eql(u8, name, "layout") or std.mem.eql(u8, name, "system.symlink")) return true;
    if (std.mem.startsWith(u8, name, "user.")) return !std.mem.startsWith(u8, name, "user.squeezefs.");
    return std.mem.startsWith(u8, name, "security.") or std.mem.startsWith(u8, name, "trusted.");
}

/// The object a slot-tree record names (`record_object_ino`): the ino at
/// the kind's routing offset — inodes, dentries BY PARENT, xattrs, block
/// map; refs by their OWNER ino. v4 has ONE key layout, so one codec
/// answers every kind (decision 0002 row 260). Null for a non-slot-tree
/// kind (tree 0's control records recall nothing).
pub fn recordObjectIno(tree_id: u8, k: []const u8) ?Object {
    if (!key.isSlotTreeKind(tree_id)) return null;
    const off = key.routeOff(tree_id);
    if (k.len < off + 8) return null;
    return std.mem.readInt(u64, k[off..][0..8], .big);
}

/// The UNION of a batch's token objects: every record of every member
/// that is not `token_quiet`, sorted and deduped at `finish` — but an
/// ACCESS STAMP (an inode Δ naming the atime alone: a read's touch, shipped
/// or this mount's own) recalls no reader: it changes no name, no byte and
/// no other attribute, and the kernel re-asks a read's atime at its attr
/// TTL anyway (`fuse_invalidate_atime`). A reader's token keeps the
/// pre-stamp atime until the object's next real change (lazy, as every
/// cluster filesystem's atime); the toucher keeps its own stamp
/// (`token_cache.Entry.raiseAtime`).
pub const ObjectUnion = struct {
    list: std.ArrayList(Object) = .empty,

    pub fn addMember(self: *ObjectUnion, gpa: Allocator, q: *const tx.QueuedTx) Allocator.Error!void {
        if (q.token_quiet) return;
        for (q.recs) |r| {
            if (isAccessStamp(r)) continue;
            if (recordObjectIno(r.tree_id, r.key)) |o| try self.list.append(gpa, o);
        }
    }

    fn isAccessStamp(r: tx.Rec) bool {
        return r.tree_id == key.TREE_INODES and r.kind == .delta and record.inodeDeltaMask(r.value) == record.DELTA_ATIME;
    }

    /// Sort + dedupe in place; the slice is the union.
    pub fn finish(self: *ObjectUnion) []const Object {
        std.mem.sort(Object, self.list.items, {}, std.sort.asc(Object));
        var w: usize = 0;
        for (self.list.items) |o| {
            if (w != 0 and self.list.items[w - 1] == o) continue;
            self.list.items[w] = o;
            w += 1;
        }
        self.list.items.len = w;
        return self.list.items;
    }

    pub fn deinit(self: *ObjectUnion, gpa: Allocator) void {
        self.list.deinit(gpa);
    }
};

// ---------------------------------------------------------------------------
// Test seams (registry rows read ONCE at the arm, never process statics —
// decision 0002 row 259).
// ---------------------------------------------------------------------------

pub const Seams = struct {
    /// The recall deadline instead of `T_owner` (0 = the constant): the
    /// live-timeout contract completes inside a test's budget.
    recall_deadline_ns: u64 = 0,
    /// The pass holds after its recall completed, before it proceeds, until
    /// `release_hold` — the window a first-touch grant must PARK in.
    conveyor_hold_post_recall: bool = false,
    /// A grant holds between its gate check and its read until the hold is
    /// released — the window a pass takes the object in flight DURING the
    /// read (the re-park + re-read arm).
    grant_hold_after_check: bool = false,
    /// `SQUEEZEFS_TEST_TOKEN_RECALL_HOLD`: the FIFO the first pass whose
    /// recall pushed a frame parks on after its acks (the daemon's arm of
    /// the hold above: the requester's op in flight, its recall acked).
    recall_hold_fifo: ?[]const u8 = null,

    pub fn fromEnv(env: *const std.process.Environ.Map) Seams {
        return .{
            .recall_deadline_ns = knobs.intKnob("SQUEEZEFS_TEST_TOKEN_RECALL_DEADLINE_MS", u64, env) * ns_per_ms,
            .conveyor_hold_post_recall = knobs.boolKnob("SQUEEZEFS_TEST_TOKEN_CONVEYOR_HOLD_POST_RECALL", env),
            .grant_hold_after_check = knobs.boolKnob("SQUEEZEFS_TEST_TOKEN_GRANT_HOLD_AFTER_CHECK", env),
            .recall_hold_fifo = knobs.parseStr(env.get("SQUEEZEFS_TEST_TOKEN_RECALL_HOLD")),
        };
    }
};

// ---------------------------------------------------------------------------
// The GrantPassGate — register-then-check (spec §1.5).
// ---------------------------------------------------------------------------

pub const Admission = enum { proceed, park };

pub const GrantPassGate = struct {
    gpa: Allocator,
    lock: sync.Mutex = .init,
    /// A REFCOUNT per object, never a set: two overlapping users (a pass
    /// and a failed window's rollback) keep the object in flight until the
    /// LAST settles.
    inflight: std.AutoHashMapUnmanaged(Object, u32) = .empty,
    /// Starved grant builders waiting for `inflight` to drain or executing a
    /// bounded read-only `buildPage`: `passBegin` yields for at most
    /// `FAIR_BUILD_YIELD_NS` (500 µs) so hot-directory commits cannot livelock
    /// `serveGrant` and a conveyor pass can never AB-BA deadlock against
    /// `resident_waiters`.
    waiting_builders: std.AutoHashMapUnmanaged(Object, u32) = .empty,
    building: std.AutoHashMapUnmanaged(Object, u32) = .empty,
    /// Parked grants wake here at every settle.
    settled: sync.Notify = .init,
    /// Yielding passes wake early here when `exitBuild` finishes.
    build_done: sync.Notify = .init,
    /// Objects removed from `inflight` since its last compaction.
    removed: usize = 0,

    pub fn init(gpa: Allocator) GrantPassGate {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *GrantPassGate) void {
        self.inflight.deinit(self.gpa);
        self.waiting_builders.deinit(self.gpa);
        self.building.deinit(self.gpa);
    }

    fn hasBuilderLocked(self: *const GrantPassGate, objects: []const Object) bool {
        if (self.building.count() == 0 and self.waiting_builders.count() == 0) return false;
        for (objects) |o| {
            if (self.building.contains(o) or self.waiting_builders.contains(o)) return true;
        }
        return false;
    }

    fn incMapLocked(self: *GrantPassGate, map: *std.AutoHashMapUnmanaged(Object, u32), object: Object) Allocator.Error!void {
        const gop = try map.getOrPut(self.gpa, object);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        gop.value_ptr.* += 1;
    }

    fn decMapLocked(map: *std.AutoHashMapUnmanaged(Object, u32), object: Object) void {
        const p = map.getPtr(object) orelse return;
        p.* -= 1;
        if (p.* == 0) _ = map.remove(object);
    }

    fn markInflightLocked(self: *GrantPassGate, objects: []const Object) Allocator.Error!void {
        try self.inflight.ensureUnusedCapacity(self.gpa, @intCast(objects.len));
        for (objects) |o| {
            const gop = self.inflight.getOrPutAssumeCapacity(o);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
    }

    /// Mark every object of a pass's union in flight — under ONE lock,
    /// BEFORE the pass reads the holders through the lane's lock. If a starved
    /// `serveGrant` is building a page on one of `objects`, yields for at most
    /// `FAIR_BUILD_YIELD_NS` (500 µs) and then proceeds unconditionally.
    pub fn passBegin(self: *GrantPassGate, io: Io, objects: []const Object) Allocator.Error!void {
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            if (!self.hasBuilderLocked(objects)) {
                try self.markInflightLocked(objects);
                return;
            }
        }
        const yield_deadline = clock.monotonicNs() + FAIR_BUILD_YIELD_NS;
        while (true) {
            var n = self.build_done.notified();
            const pre = n.enable(io);
            {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                if (!self.hasBuilderLocked(objects) or clock.monotonicNs() >= yield_deadline) {
                    try self.markInflightLocked(objects);
                    n.cancel(io);
                    return;
                }
            }
            if (pre) {
                n.cancel(io);
                continue;
            }
            _ = n.waitUntilUncancelable(io, yield_deadline);
        }
    }

    /// Request a bounded fair-yield window on `object` for a starved
    /// `serveGrant`: waits for existing `inflight[object]` to drain, then
    /// enters `building[object]`. Always paired with `exitBuild` on true.
    pub fn enterBuild(self: *GrantPassGate, io: Io, object: Object, deadline_ns: u64, parked: *bool) Allocator.Error!bool {
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            if (!self.inflight.contains(object)) {
                try self.incMapLocked(&self.building, object);
                return true;
            }
            try self.incMapLocked(&self.waiting_builders, object);
        }
        while (true) {
            var n = self.settled.notified();
            const pre = n.enable(io);
            {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                if (!self.inflight.contains(object)) {
                    decMapLocked(&self.waiting_builders, object);
                    self.incMapLocked(&self.building, object) catch |e| {
                        self.build_done.notifyWaiters(io);
                        return e;
                    };
                    n.cancel(io);
                    return true;
                }
            }
            if (!parked.*) {
                parked.* = true;
                stats.dlm_token_grant_parks.inc();
            }
            if (pre) {
                n.cancel(io);
                continue;
            }
            if (n.waitUntilUncancelable(io, deadline_ns) == .deadline) {
                {
                    self.lock.lockUncancelable(io);
                    defer self.lock.unlock(io);
                    decMapLocked(&self.waiting_builders, object);
                }
                self.build_done.notifyWaiters(io);
                return false;
            }
        }
    }

    /// Leave the fair-yield window and wake yielding passes immediately.
    pub fn exitBuild(self: *GrantPassGate, io: Io, object: Object) void {
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            decMapLocked(&self.building, object);
        }
        self.build_done.notifyWaiters(io);
    }

    /// The grant's check AFTER its registration in the lane.
    pub fn admission(self: *GrantPassGate, io: Io, object: Object) Admission {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return if (self.inflight.contains(object)) .park else .proceed;
    }

    /// The window's terminal outcome (fan-out AND rollback): the count
    /// drops; an object leaves the flight with its LAST user; parked
    /// grants wake.
    pub fn settle(self: *GrantPassGate, io: Io, objects: []const Object) void {
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            for (objects) |o| {
                const p = self.inflight.getPtr(o) orelse continue;
                p.* -= 1;
                if (p.* == 0) {
                    _ = self.inflight.remove(o);
                    self.removed += 1;
                }
            }
            self.compactLocked();
        }
        self.settled.notifyWaiters(io);
    }

    /// A removal leaves a tombstone, and std's map rehashes only when it
    /// grows: every object a pass marks is a NEW key, whose insert probes
    /// past every tombstone to a free slot — after a storm's churn, the
    /// whole table (the 64-rank removal under self-apply spent 26 % of the
    /// daemon's samples in `passBegin`'s probes on the journal lane,
    /// decision 0003 §BW). An emptied map clears; past a quarter of its
    /// capacity in removals it rehashes in place — O(capacity) per
    /// capacity/4 removals, so O(1) amortized and the tombstones stay
    /// under a quarter of the table.
    fn compactLocked(self: *GrantPassGate) void {
        const cap = self.inflight.capacity();
        if (cap == 0 or self.removed * 4 < cap) return;
        if (self.inflight.count() == 0) {
            self.inflight.clearRetainingCapacity();
        } else {
            self.inflight.rehash(std.hash_map.AutoContext(Object){});
        }
        self.removed = 0;
    }

    pub fn inflightCount(self: *GrantPassGate, io: Io) usize {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        return self.inflight.count();
    }
};

// ---------------------------------------------------------------------------
// The holder: the lane (grants, frames, clients) + the gate.
// ---------------------------------------------------------------------------

pub const Error = error{
    /// The grant table is at its cap (a reader retries; R5's shed on the
    /// reader side returns room by voluntary releases).
    TableFull,
    /// The park outlived the recall deadline: refused, never pre-commit
    /// records.
    ParkExpired,
    OutOfMemory,
    Io,
    Corrupt,
};

pub fn coreError(e: Error) errors.Error {
    return switch (e) {
        error.TableFull, error.ParkExpired => error.Deferred,
        error.OutOfMemory => error.OutOfMemory,
        error.Io, error.Corrupt => error.InputOutput,
    };
}

const Grant = struct {
    client: ClientId,
    under_recall: bool = false,
    /// Monotone per-grant recall generation: bumped whenever `recallAndWait`
    /// transitions `under_recall` to true so `serveGrant` detects a recall
    /// that ran and already settled during `buildPage`.
    recall_gen: u64 = 0,
    /// A recalled grant stays registered until this instant (decision
    /// 0003 §AG.2's pin, at the holder): the reader's kernel may serve
    /// what it was told under the token for the kernel's longest TTL, and
    /// only a registered reader hears the next change's names. 0 = live.
    recalled_until_ns: u64 = 0,
};

/// A pinned-recalled grant's expiry, FIFO (pins are one length, so acks
/// enqueue in time order); a grant re-registered or re-recalled since
/// leaves a stale entry the sweep skips (its `until` no longer matches).
const Recalled = struct { object: Object, client: ClientId, until_ns: u64 };

const Holders = struct {
    list: std.ArrayListUnmanaged(Grant) = .empty,
    /// Number of LIVE grants in `list` (`recalled_until_ns == 0`); pinned-recalled
    /// grants (`recalled_until_ns != 0`) stay in `list` for §AG.2 directory name
    /// invalidation but do NOT count toward `live_count` / `live_watch`.
    live_count: u32 = 0,

    fn find(self: *const Holders, client: ClientId) ?usize {
        for (self.list.items, 0..) |g, i| if (g.client == client) return i;
        return null;
    }

    fn underRecall(self: *const Holders) u32 {
        var n: u32 = 0;
        for (self.list.items) |g| n += @intFromBool(g.under_recall);
        return n;
    }
};

const Frame = struct {
    frame_id: u64,
    objects: std.ArrayListUnmanaged(Object) = .empty,
    issued_ns: u64,
    deadline_ns: u64,
};

const Client = struct {
    grants: u32 = 0,
    /// The client's latest grant ask (the lease oracle's `since_ns`).
    contact_ns: u64 = 0,
    /// In-flight recall frames for this client. A multi-MDT holder runs one
    /// conveyor per metadata volume (plus on-demand `recallObject` calls)
    /// concurrently against one `Holder`, so multiple frames may be in flight
    /// to one client at once. Each `(object, client)` grant is owned by at
    /// most one frame (`g.under_recall`), and a frame's `objects` list is
    /// immutable once its issuing `recallAndWait` releases `lock`.
    frames: std.ArrayListUnmanaged(Frame) = .empty,

    fn findFrame(self: *const Client, frame_id: u64) ?usize {
        for (self.frames.items, 0..) |f, i| if (f.frame_id == frame_id) return i;
        return null;
    }
};

pub const GrantAsk = struct {
    client: ClientId,
    object: Object,
    wants_dentries: bool,
    wants_records: bool,
    wants_map: bool = false,
    /// The last cookie carried (0 = start); with `wants_map`, the block
    /// index the map window starts at.
    after: u64,
    /// The last xattr name carried ("" = start).
    xattr_after: []const u8,
};

/// A built page: the head and the two tails inside the caller's scratch.
pub const Page = struct {
    head: verbs.GrantPageHead,
    xattrs_bytes: []const u8,
    dir_bytes: []const u8,

    pub fn wire(self: Page) verbs.GrantPage {
        return .{ .head = self.head, .xattrs_bytes = self.xattrs_bytes, .dir_bytes = self.dir_bytes };
    }
};

pub const GrantReply = union(enum) {
    granted: Page,
    /// The object has no record at its holder (a fresh registration is
    /// retracted).
    gone,
    /// The caller's membership lease is expired at the owner: nothing
    /// registered.
    not_member,
};

pub const BatchRedirect = union(enum) {
    not_holder: u32,
    holder_dead: u32,
};

pub const GrantBatchReply = union(enum) {
    page: verbs.GrantBatchPage,
    not_member,
};

pub const RecallSummary = struct {
    /// Grants recalled in this batch.
    recalled: u32 = 0,
    acked: u32 = 0,
    expired_with_lease: u32 = 0,
    timeouts_live: u32 = 0,
    /// Distinct readers pushed.
    frames: u32 = 0,
};

pub const Holder = struct {
    gpa: Allocator,
    io: Io,
    /// This holder's identity word (the `holder` field of every frame).
    identity: ClientId,
    oracle: LeaseOracle,
    seams: Seams = .{},
    gate: GrantPassGate,
    lock: sync.Mutex = .init,
    objects: std.AutoHashMapUnmanaged(Object, Holders) = .empty,
    clients: std.AutoHashMapUnmanaged(ClientId, Client) = .empty,
    /// The table's caps: objects and clients, sized once from the budget
    /// (`cap_objects`) and the membership census (`cap_clients`).
    cap_objects: u32,
    cap_clients: u32,
    next_frame_id: u64 = 1,
    /// Acks, retirements and sweeps wake the pass AND the grants waiting
    /// out a pending recall.
    ack_wake: sync.Notify = .init,
    /// The latest recall ack timestamp (atomic so concurrent `recallAndWait`
    /// passes on distinct metadata volumes read the RTT cut race-free).
    last_ack_ns: std.atomic.Value(u64) = .init(0),
    /// The test holds (`Seams`): released by `releaseHold`.
    hold: std.atomic.Value(u32) = .init(0),
    hold_wake: sync.Notify = .init,
    /// The FIFO hold fired (it fires ONCE).
    recall_hold_done: std.atomic.Value(bool) = .init(false),
    /// Published while a hold is standing (the test's deterministic window).
    holding: std.atomic.Value(u32) = .init(0),
    /// The write cache's RECALL (charter §6.1 "coherence", 2026-10-21):
    /// run before a foreign reader's grant of an object is served — the
    /// holder promotes its staged residents of that ino to the data volumes
    /// so the page names a durable copy; a foreign reader never reads zeros
    /// for staged bytes that exist (`plane.recallResidents`).
    prepare: ?PrepareSeam = null,
    /// How long a recalled grant stays registered (`setKernelPin`: the
    /// mount's longest peered kernel TTL, decision 0003 §AG.2); 0 = a
    /// recall's ack unregisters at once (a holder whose readers cache
    /// nothing — the portable contracts' default).
    kernel_pin_ns: u64 = 0,
    recalled: std.ArrayListUnmanaged(Recalled) = .empty,
    /// THE REGISTRATION FILTER: per cell, the registered objects hashing
    /// there (an object counts once while it has a grant, live or pinned —
    /// `registerLocked` / `unregisterLocked` keep it under `lock`). Its
    /// readers are the holder's own extending write (`mayHold`): one relaxed
    /// load, exact when 0 — and the holder's delete (`mayHoldOrdered`, the
    /// SeqCst load of the §DH Dekker pair). A cell per object of the cap (a
    /// power of two): the false positives a write meets are at most the table's fill, and
    /// each costs one exact look under `lock` (`held`).
    watch: []std.atomic.Value(u32) = &.{},
    /// LIVE-GRANT REGISTRATION FILTER: per cell, the objects with ≥ 1 LIVE grant
    /// (`recalled_until_ns == 0`, excluding §AG.2 kernel-pinned-only grants).
    /// Checked by regular-file write watch (`landIfWatched`, `recallIfWatched`,
    /// `directWriteEligible`) so once a peer's file grant is recalled (and its
    /// kernel inode invalidated whole), subsequent writes do not spin on ghost
    /// recalls or premature custody flushes. Raised SeqCst in `registerLocked`
    /// (pairing with `mayHoldLiveOrdered` / `prepare.pending` / `write_epoch`).
    live_watch: []std.atomic.Value(u32) = &.{},

    pub fn init(gpa: Allocator, io: Io, identity: ClientId, oracle: LeaseOracle, cap_objects: u32, cap_clients: u32) Allocator.Error!Holder {
        var self: Holder = .{ .gpa = gpa, .io = io, .identity = identity, .oracle = oracle, .gate = GrantPassGate.init(gpa), .cap_objects = cap_objects, .cap_clients = cap_clients };
        errdefer self.deinit();
        try self.objects.ensureTotalCapacity(gpa, cap_objects);
        try self.clients.ensureTotalCapacity(gpa, cap_clients);
        const watch_len = std.math.ceilPowerOfTwoAssert(u32, @max(cap_objects, 2));
        self.watch = try gpa.alloc(std.atomic.Value(u32), watch_len);
        @memset(self.watch, .init(0));
        self.live_watch = try gpa.alloc(std.atomic.Value(u32), watch_len);
        @memset(self.live_watch, .init(0));
        return self;
    }

    fn watchIndex(len: usize, object: Object) usize {
        // Fibonacci hashing: the top bits index a power-of-two table.
        const shift: u6 = @intCast(@as(u32, 64) - std.math.log2_int(usize, len));
        return @intCast((object *% 0x9E3779B97F4A7C15) >> shift);
    }

    fn watchCell(self: *const Holder, object: Object) *std.atomic.Value(u32) {
        return &self.watch[watchIndex(self.watch.len, object)];
    }

    fn liveWatchCell(self: *const Holder, object: Object) *std.atomic.Value(u32) {
        return &self.live_watch[watchIndex(self.live_watch.len, object)];
    }

    /// May a foreign member hold a grant on `object`? One relaxed load;
    /// false is exact. The writer half of register-then-check: read AFTER
    /// its claim's park released the pending stripe's lock, which a grant's
    /// post-registration check takes after its registration counted here
    /// (`extension_watch_model.zig`; the lock's release/acquire is the
    /// pairing, so neither side needs a fence of its own).
    pub fn mayHold(self: *const Holder, object: Object) bool {
        if (self.watch.len == 0) return false;
        return self.watchCell(object).load(.monotonic) != 0;
    }

    /// May a foreign member hold a LIVE (non-pinned) grant on `object`?
    /// One relaxed load; false is exact.
    pub fn mayHoldLive(self: *const Holder, object: Object) bool {
        if (self.live_watch.len == 0) return false;
        return self.liveWatchCell(object).load(.monotonic) != 0;
    }

    /// `mayHold` as the cross-member delete reads it: SeqCst, after the
    /// delete raised its registry's filter cell (the Dekker pair with the
    /// registration's raise, `delete_watch_model.zig`) — false is exact for
    /// every grant registered before that raise.
    pub fn mayHoldOrdered(self: *const Holder, object: Object) bool {
        if (self.watch.len == 0) return false;
        return self.watchCell(object).load(.seq_cst) != 0;
    }

    /// `mayHoldLive` with SeqCst ordering (the Dekker pair with `registerLocked`'s
    /// SeqCst `liveWatchCell` increment, for `shared_write_model.W1Watch`).
    pub fn mayHoldLiveOrdered(self: *const Holder, object: Object) bool {
        if (self.live_watch.len == 0) return false;
        return self.liveWatchCell(object).load(.seq_cst) != 0;
    }

    /// `mayHold` made exact (the filter's positive confirmed under `lock`).
    pub fn held(self: *Holder, object: Object) bool {
        if (!self.mayHold(object)) return false;
        return self.grantsOf(self.io, object) != 0;
    }

    /// `mayHoldLive` made exact (at least one LIVE, non-pinned grant under `lock`).
    pub fn heldLive(self: *Holder, object: Object) bool {
        if (!self.mayHoldLive(object)) return false;
        return self.liveGrantsOf(self.io, object) != 0;
    }

    pub fn deinit(self: *Holder) void {
        if (self.watch.len != 0) self.gpa.free(self.watch);
        if (self.live_watch.len != 0) self.gpa.free(self.live_watch);
        var it = self.objects.valueIterator();
        while (it.next()) |h| h.list.deinit(self.gpa);
        self.objects.deinit(self.gpa);
        var ct = self.clients.valueIterator();
        while (ct.next()) |c| {
            for (c.frames.items) |*f| f.objects.deinit(self.gpa);
            c.frames.deinit(self.gpa);
        }
        self.clients.deinit(self.gpa);
        self.recalled.deinit(self.gpa);
        self.gate.deinit();
    }

    /// The kernel pin (decision 0003 §AG.2): a reader whose kernel was
    /// answered under a token keeps hearing this holder's changes for
    /// `ns` past a recall, so a change to a name the reader's kernel still
    /// holds reaches it by name — the token's coherence lasts as long as
    /// its answers may. The set's mounts share one TTL posture, so the
    /// holder's own longest peered class is every reader's.
    pub fn setKernelPin(self: *Holder, io: Io, ns: u64) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.kernel_pin_ns = ns;
    }

    pub fn recallDeadlineNs(self: *const Holder) u64 {
        return if (self.seams.recall_deadline_ns != 0) self.seams.recall_deadline_ns else RECALL_DEADLINE_NS;
    }

    // ---- the lane (every function below runs under `lock`) ----

    const RegPrior = enum(u8) { none, live, pinned };
    const RegResult = struct {
        recall_gen: u64 = 0,
        prior: RegPrior = .none,
        prior_until_ns: u64 = 0,
    };

    /// Register `(object, client)` asked at `now_ns`; returns the grant's
    /// current `recall_gen` plus whether `(object, client)` ALREADY existed
    /// (`.live` or `.pinned`) so a failed/fallback grant retract never strips
    /// a pre-existing live token or §AG.2 kernel pin from recall tracking.
    fn registerLocked(self: *Holder, object: Object, client: ClientId, now_ns: u64) Error!RegResult {
        const c = self.clients.getPtr(client) orelse blk: {
            if (self.clients.count() >= self.cap_clients) return error.TableFull;
            self.clients.putAssumeCapacity(client, .{});
            break :blk self.clients.getPtr(client).?;
        };
        c.contact_ns = @max(c.contact_ns, now_ns);
        const h = self.objects.getPtr(object) orelse blk: {
            if (self.objects.count() >= self.cap_objects) {
                self.sweepExpiredLocked(now_ns, null);
                if (self.objects.count() >= self.cap_objects) return error.TableFull;
            }
            self.objects.putAssumeCapacity(object, .{});
            // SeqCst: the grant's half of the cross-member delete's Dekker
            // pair — the grant reads the delete registry's filter after it
            // (`PrepareSeam.deleted`), the delete raises that filter, then
            // reads this cell (`mayHoldOrdered`; `delete_watch_model.zig`).
            _ = self.watchCell(object).fetchAdd(1, .seq_cst);
            break :blk self.objects.getPtr(object).?;
        };
        if (h.find(client)) |i| {
            const prev_until = h.list.items[i].recalled_until_ns;
            // A fresh ask on a pinned-recalled grant: live again.
            if (prev_until != 0) {
                h.list.items[i].recalled_until_ns = 0;
                h.live_count += 1;
                // SeqCst pairs with `mayHoldLiveOrdered` (Dekker pair with W1/extension write).
                if (h.live_count == 1) _ = self.liveWatchCell(object).fetchAdd(1, .seq_cst);
                return .{ .recall_gen = h.list.items[i].recall_gen, .prior = .pinned, .prior_until_ns = prev_until };
            }
            return .{ .recall_gen = h.list.items[i].recall_gen, .prior = .live };
        }
        try h.list.append(self.gpa, .{ .client = client });
        h.live_count += 1;
        // SeqCst pairs with `mayHoldLiveOrdered` (Dekker pair with W1/extension write).
        if (h.live_count == 1) _ = self.liveWatchCell(object).fetchAdd(1, .seq_cst);
        c.grants += 1;
        stats.dlm_token_outstanding.add(1);
        return .{ .recall_gen = 0, .prior = .none };
    }

    /// Undo ONLY what this call's `registerLocked` added:
    /// - `.none`: freshly inserted by this call -> unregister.
    /// - `.live`: client ALREADY held a live token -> keep live so future writes recall it.
    /// - `.pinned`: client ALREADY held a §AG.2 kernel pin -> restore pin (or leave live on OOM).
    fn retractWithPriorLocked(self: *Holder, object: Object, client: ClientId, reg: RegResult) void {
        if (!self.grantUnrecalledLocked(object, client, reg.recall_gen)) return;
        switch (reg.prior) {
            .none => _ = self.unregisterLocked(object, client),
            .live => {},
            .pinned => _ = self.pinRecalledLocked(object, client, reg.prior_until_ns),
        }
    }

    /// Drop `(object, client)`; true when it was held.
    fn unregisterLocked(self: *Holder, object: Object, client: ClientId) bool {
        const h = self.objects.getPtr(object) orelse return false;
        const i = h.find(client) orelse return false;
        const was_live = h.list.items[i].recalled_until_ns == 0;
        _ = h.list.swapRemove(i);
        if (was_live) {
            assert(h.live_count > 0);
            h.live_count -= 1;
            if (h.live_count == 0) _ = self.liveWatchCell(object).fetchSub(1, .monotonic);
        }
        if (h.list.items.len == 0) {
            assert(h.live_count == 0);
            h.list.deinit(self.gpa);
            _ = self.objects.remove(object);
            _ = self.watchCell(object).fetchSub(1, .monotonic);
        }
        if (self.clients.getPtr(client)) |c| c.grants -= 1;
        stats.dlm_token_outstanding.sub(1);
        return true;
    }

    fn pendingRecallLocked(self: *Holder, object: Object, client: ClientId) bool {
        const h = self.objects.getPtr(object) orelse return false;
        const i = h.find(client) orelse return false;
        return h.list.items[i].under_recall;
    }

    fn grantUnrecalledLocked(self: *const Holder, object: Object, client: ClientId, reg_gen: u64) bool {
        const h = self.objects.getPtr(object) orelse return false;
        const i = h.find(client) orelse return false;
        const g = h.list.items[i];
        return !g.under_recall and g.recalled_until_ns == 0 and g.recall_gen == reg_gen;
    }

    /// Retire one frame of `client` (`idx` in `c.frames`): every object it
    /// names leaves `under_recall` — unregistered, or (an ACK at a holder
    /// with a kernel pin) kept registered until the pin's end, so the next
    /// change recalls the reader again while its kernel may still serve the
    /// token's answers. An expiry or a sweep (`pin_from_ns` null) unregisters.
    fn retireFrameAtLocked(self: *Holder, client: ClientId, idx: usize, pin_from_ns: ?u64) u32 {
        const c = self.clients.getPtr(client) orelse return 0;
        var f = c.frames.swapRemove(idx);
        var n: u32 = 0;
        for (f.objects.items) |o| {
            if (pin_from_ns != null and self.kernel_pin_ns != 0) {
                if (self.pinRecalledLocked(o, client, pin_from_ns.? +| self.kernel_pin_ns)) {
                    n += 1;
                    continue;
                }
            }
            n += @intFromBool(self.unregisterLocked(o, client));
        }
        f.objects.deinit(self.gpa);
        return n;
    }

    fn retireAllFramesLocked(self: *Holder, client: ClientId, pin_from_ns: ?u64) u32 {
        const c = self.clients.getPtr(client) orelse return 0;
        var n: u32 = 0;
        while (c.frames.items.len != 0) {
            n += self.retireFrameAtLocked(client, c.frames.items.len - 1, pin_from_ns);
        }
        return n;
    }

    /// Keep `(object, client)` registered until `until_ns`; false when it
    /// is not held (or the expiry list has no room: the grant leaves now).
    /// A grant the recall found ALREADY pinned keeps its pin's end: the
    /// reader was told nothing under the token since its first recall (a
    /// new answer takes a fresh grant, which makes the grant live), so its
    /// kernel's answers end by then — re-pinning from every ack kept a
    /// reader that holds nothing on every change of a directory changed
    /// faster than the pin, one recall per create.
    fn pinRecalledLocked(self: *Holder, object: Object, client: ClientId, until_ns: u64) bool {
        const h = self.objects.getPtr(object) orelse return false;
        const i = h.find(client) orelse return false;
        const g = &h.list.items[i];
        if (g.recalled_until_ns == 0) {
            self.recalled.append(self.gpa, .{ .object = object, .client = client, .until_ns = until_ns }) catch return false;
            g.recalled_until_ns = until_ns;
            assert(h.live_count > 0);
            h.live_count -= 1;
            if (h.live_count == 0) _ = self.liveWatchCell(object).fetchSub(1, .monotonic);
        }
        g.under_recall = false;
        stats.dlm_token_recall_pins.inc();
        return true;
    }

    /// An object about to be recalled: its pinned grants past their pin
    /// leave now rather than hear one more recall (exact whatever the
    /// FIFO's order; the sweep below is the bulk reclaimer).
    fn dropExpiredPinsLocked(self: *Holder, object: Object, now_ns: u64) void {
        var i: usize = 0;
        while (true) {
            const h = self.objects.getPtr(object) orelse return;
            if (i >= h.list.items.len) return;
            const g = h.list.items[i];
            if (g.recalled_until_ns != 0 and g.recalled_until_ns <= now_ns) {
                _ = self.unregisterLocked(object, g.client);
                stats.dlm_token_recall_pins_expired.inc();
                continue;
            }
            i += 1;
        }
    }

    /// Pinned-recalled grants past their pin leave the table: the FIFO's
    /// front while expired (one pin length ⇒ time order); a stale entry
    /// (re-registered, re-recalled or dropped since) is skipped.
    fn sweepPinsLocked(self: *Holder, now_ns: u64) void {
        var drop: usize = 0;
        while (drop < self.recalled.items.len and self.recalled.items[drop].until_ns <= now_ns) : (drop += 1) {
            const r = self.recalled.items[drop];
            const h = self.objects.getPtr(r.object) orelse continue;
            const i = h.find(r.client) orelse continue;
            if (h.list.items[i].recalled_until_ns != r.until_ns) continue;
            if (self.unregisterLocked(r.object, r.client)) stats.dlm_token_recall_pins_expired.inc();
        }
        if (drop != 0) self.recalled.replaceRange(self.gpa, 0, drop, &.{}) catch unreachable;
    }

    /// A client the owner says EXPIRED loses every grant NOW; its pending
    /// frames complete as `expired_with_lease`.
    fn sweepClientLocked(self: *Holder, client: ClientId, summary: ?*RecallSummary) void {
        const c = self.clients.getPtr(client) orelse return;
        if (c.frames.items.len != 0) {
            const n = self.retireAllFramesLocked(client, null);
            stats.dlm_token_recall_expired_with_lease.add(n);
            if (summary) |s| s.expired_with_lease += n;
        }
        var swept: u32 = 0;
        var it = self.objects.iterator();
        var gone: std.ArrayListUnmanaged(Object) = .empty;
        defer gone.deinit(self.gpa);
        while (it.next()) |e| {
            if (e.value_ptr.find(client)) |_| gone.append(self.gpa, e.key_ptr.*) catch break;
        }
        for (gone.items) |o| swept += @intFromBool(self.unregisterLocked(o, client));
        stats.dlm_token_lease_swept_grants.add(swept);
        if (self.clients.fetchRemove(client)) |kv| {
            var cl = kv.value;
            cl.frames.deinit(self.gpa);
        }
    }

    fn sweepExpiredLocked(self: *Holder, now_ns: u64, summary: ?*RecallSummary) void {
        self.sweepPinsLocked(now_ns);
        var expired: std.ArrayListUnmanaged(ClientId) = .empty;
        defer expired.deinit(self.gpa);
        var it = self.clients.iterator();
        while (it.next()) |e| {
            if (self.oracle.verdict(self.oracle.ctx, e.key_ptr.*, e.value_ptr.contact_ns, now_ns) == .expired) expired.append(self.gpa, e.key_ptr.*) catch break;
        }
        for (expired.items) |c| self.sweepClientLocked(c, summary);
    }

    /// Frames past the deadline: a client judged `expired | unknown` is
    /// `expired_with_lease`; a LIVE client is the must-stay-0 — the token
    /// is retired and the commit PROCEEDS either way.
    fn expireOverdueLocked(self: *Holder, now_ns: u64, summary: *RecallSummary) void {
        const Overdue = struct { client: ClientId, frame_id: u64 };
        var overdue: std.ArrayListUnmanaged(Overdue) = .empty;
        defer overdue.deinit(self.gpa);
        var it = self.clients.iterator();
        while (it.next()) |e| {
            for (e.value_ptr.frames.items) |f| {
                if (now_ns >= f.deadline_ns) overdue.append(self.gpa, .{ .client = e.key_ptr.*, .frame_id = f.frame_id }) catch break;
            }
        }
        for (overdue.items) |ov| {
            const cl = self.clients.getPtr(ov.client) orelse continue;
            const idx = cl.findFrame(ov.frame_id) orelse continue;
            const verdict = self.oracle.verdict(self.oracle.ctx, ov.client, cl.contact_ns, now_ns);
            const n = self.retireFrameAtLocked(ov.client, idx, null);
            if (verdict == .live) {
                stats.dlm_token_recall_timeouts_live.fire("a recall stood unacked past the lease TTL by a member the owner lists LIVE; the token is retired and the commit proceeds");
                summary.timeouts_live += n;
            } else {
                stats.dlm_token_recall_expired_with_lease.add(n);
                summary.expired_with_lease += n;
            }
        }
    }

    fn outstandingLocked(self: *Holder, objects: []const Object) u32 {
        var n: u32 = 0;
        for (objects) |o| if (self.objects.getPtr(o)) |h| {
            n += h.underRecall();
        };
        return n;
    }

    /// The earliest wake the pass must take: the nearest frame deadline,
    /// the earliest LIVE lease's remaining, the tick.
    fn nextWakeLocked(self: *Holder, now_ns: u64) u64 {
        var wake = now_ns + expiryTickNs(self.recallDeadlineNs());
        var it = self.clients.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.frames.items.len == 0) continue;
            for (e.value_ptr.frames.items) |f| wake = @min(wake, f.deadline_ns);
            if (self.oracle.remaining(self.oracle.ctx, e.key_ptr.*, now_ns)) |rem| wake = @min(wake, now_ns + rem);
        }
        return wake;
    }

    // ---- the protocol ----

    /// The pass's A1½: take the union in flight (mark THEN read), sweep
    /// dead readers' grants, recall every holder ONCE, push ONE frame per
    /// reader, wait on every ack or the reader's lease expiry. The caller
    /// settles the SAME union at the window's terminal outcome.
    pub fn recallAndWait(self: *Holder, io: Io, objects: []const Object, names: RecallNames, pusher: Pusher) Allocator.Error!RecallSummary {
        var summary: RecallSummary = .{};
        const t0 = clock.monotonicNs();
        try self.gate.passBegin(io, objects);
        const deadline = self.recallDeadlineNs();
        const IssuedFrame = struct { client: ClientId, frame_id: u64 };
        var issued: std.ArrayListUnmanaged(IssuedFrame) = .empty;
        defer issued.deinit(self.gpa);
        var already_outstanding: u32 = 0;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            self.sweepExpiredLocked(t0, &summary);
            for (objects) |o| {
                self.dropExpiredPinsLocked(o, t0);
                const h = self.objects.getPtr(o) orelse continue;
                var fanout: usize = 0;
                for (h.list.items) |*g| {
                    if (g.under_recall) {
                        already_outstanding += 1;
                        continue;
                    }
                    const c = self.clients.getPtr(g.client).?;
                    // Each `recallAndWait` allocates its own frame per client
                    // so concurrent passes (multi-MDT conveyors or on-demand
                    // `recallObject`) never append objects onto a frame whose
                    // push already copied its slice.
                    const frame_ptr: *Frame = blk: {
                        for (issued.items) |iss| {
                            if (iss.client == g.client) {
                                const fi = c.findFrame(iss.frame_id).?;
                                break :blk &c.frames.items[fi];
                            }
                        }
                        const fid = self.next_frame_id;
                        self.next_frame_id += 1;
                        try c.frames.append(self.gpa, .{ .frame_id = fid, .issued_ns = t0, .deadline_ns = t0 + deadline });
                        errdefer _ = c.frames.pop();
                        try issued.append(self.gpa, .{ .client = g.client, .frame_id = fid });
                        break :blk &c.frames.items[c.frames.items.len - 1];
                    };
                    try frame_ptr.objects.append(self.gpa, o);
                    g.under_recall = true;
                    g.recall_gen +%= 1;
                    fanout += 1;
                }
                if (fanout != 0) {
                    stats.dlm_token_recall_fanout[fanoutBucket(fanout)].inc();
                    summary.recalled += @intCast(fanout);
                }
            }
        }
        if (summary.recalled == 0 and already_outstanding == 0) {
            self.holdIfArmed(io, self.seams.conveyor_hold_post_recall);
            return summary;
        }
        if (summary.recalled != 0) {
            stats.dlm_token_recalls.add(summary.recalled);
            stats.dlm_token_recall_batches.inc();
        }
        summary.frames = @intCast(issued.items.len);
        // Push one frame per reader; when `pusher.parallel` is true and ≥ 2
        // peers are targeted, fan out concurrently over `io.async` so all
        // readers overlap in 1 RTT rather than serializing N RTTs.
        const PushTask = struct {
            client: ClientId,
            frame_id: u64,
            objs: []const Object,
            own: RecallNames,
            pusher: Pusher,
            verdict: PushVerdict = .unreachable_,

            fn run(task: *@This()) void {
                task.verdict = task.pusher.push(task.pusher.ctx, task.client, task.frame_id, task.objs, task.own);
            }
        };
        var last_send_ns: u64 = t0;
        var wave_start: usize = 0;
        while (wave_start < issued.items.len) {
            const wave_end = @min(wave_start + PARALLEL_PUSH_CHUNK, issued.items.len);
            var tasks: [PARALLEL_PUSH_CHUNK]PushTask = undefined;
            var n_tasks: usize = 0;
            for (issued.items[wave_start..wave_end]) |iss| {
                const objs: []const Object = blk: {
                    self.lock.lockUncancelable(io);
                    defer self.lock.unlock(io);
                    const cl = self.clients.getPtr(iss.client) orelse break :blk &.{};
                    const fi = cl.findFrame(iss.frame_id) orelse break :blk &.{};
                    break :blk self.gpa.dupe(Object, cl.frames.items[fi].objects.items) catch break :blk &.{};
                };
                if (objs.len == 0) continue;
                const own = namesUnder(self.gpa, objs, names) catch RecallNames{ .unnamed = names.unnamed or names.notes.len != 0 };
                tasks[n_tasks] = .{ .client = iss.client, .frame_id = iss.frame_id, .objs = objs, .own = own, .pusher = pusher };
                n_tasks += 1;
            }
            defer for (tasks[0..n_tasks]) |t| {
                self.gpa.free(t.objs);
                self.gpa.free(t.own.notes);
            };
            if (n_tasks == 1 or !pusher.parallel) {
                for (tasks[0..n_tasks]) |*t| {
                    t.run();
                    last_send_ns = clock.monotonicNs();
                    if (t.verdict == .acked) _ = self.serveAck(io, t.client, t.frame_id);
                }
            } else if (n_tasks > 1) {
                var futs: [PARALLEL_PUSH_CHUNK - 1]Io.Future(void) = undefined;
                for (0..n_tasks - 1) |i| futs[i] = io.async(PushTask.run, .{&tasks[i]});
                // Run the last peer inline on the caller fiber to avoid 1 extra spawn.
                tasks[n_tasks - 1].run();
                for (0..n_tasks - 1) |i| futs[i].await(io);
                last_send_ns = clock.monotonicNs();
                for (tasks[0..n_tasks]) |t| {
                    if (t.verdict == .acked) _ = self.serveAck(io, t.client, t.frame_id);
                }
            }
            wave_start = wave_end;
        }
        // Wait for the recalls covering `objects` (both frames this pass
        // issued and any concurrent pass's frame already recalling an object
        // in `objects`).
        while (true) {
            var n = self.ack_wake.notified();
            const pre = n.enable(io);
            var wake_at: u64 = 0;
            var done = false;
            const retired0 = summary.expired_with_lease + summary.timeouts_live;
            {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                const now = clock.monotonicNs();
                self.sweepExpiredLocked(now, &summary);
                self.expireOverdueLocked(now, &summary);
                done = self.outstandingLocked(objects) == 0;
                if (!done) wake_at = self.nextWakeLocked(now);
            }
            // A frame this pass retired at a lease's expiry or past the
            // deadline frees every grant parked on that recall (a serve
            // waits on the same wake an ack posts) — never left to its own
            // park deadline.
            if (summary.expired_with_lease + summary.timeouts_live != retired0) self.ack_wake.notifyWaiters(io);
            if (done) {
                n.cancel(io);
                break;
            }
            if (!pre) _ = n.waitUntilUncancelable(io, wake_at) else n.cancel(io);
        }
        const t_end = clock.monotonicNs();
        // The exact-sum cuts: clamp monotone into [t0, t_end].
        const t_send = std.math.clamp(last_send_ns, t0, t_end);
        const t_drain = std.math.clamp(self.last_ack_ns.load(.monotonic), t_send, t_end);
        stats.dlm_token_recall_rtt_send.record(t_send - t0);
        stats.dlm_token_recall_rtt_drain.record(t_drain - t_send);
        stats.dlm_token_recall_rtt_ack.record(t_end - t_drain);
        stats.dlm_token_recall_rtt_total.record(t_end - t0);
        summary.acked = @intCast(@as(u64, summary.recalled) -| summary.expired_with_lease -| summary.timeouts_live);
        self.holdIfArmed(io, self.seams.conveyor_hold_post_recall);
        if (self.seams.recall_hold_fifo) |path| if (!self.recall_hold_done.swap(true, .seq_cst)) holdOnFifo(io, path, summary);
        return summary;
    }

    /// The FIFO arm of the post-recall hold (`SQUEEZEFS_TEST_TOKEN_RECALL_HOLD`):
    /// park until a writer opens `path` (the row's release).
    fn holdOnFifo(io: Io, path: []const u8, summary: RecallSummary) void {
        log.info("tokens: the pass recalled {d} grant(s) in {d} frame(s), {d} acked: SQUEEZEFS_TEST_TOKEN_RECALL_HOLD — holding until a writer opens {s}", .{ summary.recalled, summary.frames, summary.acked, path });
        const f = Io.Dir.cwd().openFile(io, path, .{}) catch |e| {
            log.warn("tokens: the SQUEEZEFS_TEST_TOKEN_RECALL_HOLD hold could not open {s} ({t}); not holding", .{ path, e });
            return;
        };
        f.close(io);
    }

    /// The window's terminal outcome: the gate's refcount drops.
    pub fn settle(self: *Holder, io: Io, objects: []const Object) void {
        self.gate.settle(io, objects);
    }

    /// The ack of `client`'s frame `frame_id` (its push's reply): the
    /// frame's grants retire; a stale ack matches nothing (debug, never a
    /// refusal). Answers the grants retired.
    pub fn serveAck(self: *Holder, io: Io, client: ClientId, frame_id: u64) u32 {
        var n: u32 = 0;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            const cl = self.clients.getPtr(client);
            const idx = if (cl) |c| c.findFrame(frame_id) else null;
            if (idx == null) {
                log.debug("tokens: stale recall ack frame {d} from client {x} matched nothing", .{ frame_id, client });
                return 0;
            }
            const ack_ns = clock.monotonicNs();
            self.last_ack_ns.store(ack_ns, .monotonic);
            n = self.retireFrameAtLocked(client, idx.?, ack_ns);
            stats.dlm_token_recall_acks.add(n);
        }
        self.ack_wake.notifyWaiters(io);
        return n;
    }

    /// `Release{objects}` from `client`: voluntary; answers the count.
    pub fn serveRelease(self: *Holder, io: Io, client: ClientId, objects: []align(1) const Object) u32 {
        var n: u32 = 0;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            for (objects) |o| n += @intFromBool(self.unregisterLocked(o, client));
        }
        stats.dlm_token_releases.add(n);
        self.ack_wake.notifyWaiters(io);
        return n;
    }

    /// The departure sweep: a member the owner EVICTS or that LEAVES has
    /// its grants retired at that instant — outstanding recalls complete as
    /// `expired_with_lease`, every other grant is `lease_swept`.
    pub fn noteMemberDeparted(self: *Holder, io: Io, client: ClientId) void {
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            self.sweepClientLocked(client, null);
        }
        self.ack_wake.notifyWaiters(io);
    }

    /// THE RE-JOIN IN PLACE (decision 0003 §BS): every grant this holder
    /// issued was over the retired incarnation's slots, which its home
    /// shard recovered — every client's swept (a recall in flight completes
    /// `expired_with_lease`), so no later census or recall meets a grant
    /// over a slot this mount no longer holds. Answers the grants dropped.
    pub fn dropAll(self: *Holder, io: Io) u64 {
        var n: u64 = 0;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            var objs = self.objects.valueIterator();
            while (objs.next()) |h| n += h.list.items.len;
            // Each sweep removes its client.
            while (self.clients.count() != 0) {
                var it = self.clients.keyIterator();
                self.sweepClientLocked(it.next().?.*, null);
            }
        }
        self.ack_wake.notifyWaiters(io);
        return n;
    }

    /// The lease sweep at a NEW word from the owner (a joiner's census
    /// commit — a joiner hears no eviction, only the census that no longer
    /// lists the member): every client the oracle now calls expired
    /// against its last contact loses its grants; one with a recall in
    /// flight is left to the pass, woken NOW (its own sweep retires the
    /// frame into its summary) instead of at its next expiry tick.
    /// Answers the clients judged expired.
    pub fn sweepExpired(self: *Holder, io: Io, now_ns: u64) u32 {
        var n: u32 = 0;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            self.sweepPinsLocked(now_ns);
            var expired: std.ArrayListUnmanaged(ClientId) = .empty;
            defer expired.deinit(self.gpa);
            var it = self.clients.iterator();
            while (it.next()) |e| {
                if (self.oracle.verdict(self.oracle.ctx, e.key_ptr.*, e.value_ptr.contact_ns, now_ns) != .expired) continue;
                n += 1;
                if (e.value_ptr.frames.items.len == 0) expired.append(self.gpa, e.key_ptr.*) catch break;
            }
            for (expired.items) |c| self.sweepClientLocked(c, null);
        }
        if (n != 0) self.ack_wake.notifyWaiters(io);
        return n;
    }

    /// Periodic holder maintenance: sweep expired recall pins and dead clients,
    /// and if live table fill reaches 75% of `cap_objects`, proactively recall
    /// a bounded batch of idle grants so read-only scans across > `cap_objects`
    /// objects never brick the table on `TableFull`. Returns trimmed count.
    pub fn sweepAndTrim(self: *Holder, io: Io, now_ns: u64, pusher: Pusher) u32 {
        _ = self.sweepExpired(io, now_ns);
        var victims: std.ArrayListUnmanaged(Object) = .empty;
        defer victims.deinit(self.gpa);
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            const high_water: usize = (@as(usize, self.cap_objects) * TRIM_HIGH_WATER_NUM) / TRIM_HIGH_WATER_DEN;
            if (self.objects.count() < high_water) return 0;
            const trim_batch: usize = @min(TRIM_BATCH_MAX, @max(@as(usize, self.cap_objects) / TRIM_BATCH_DIV, 1));
            var it = self.objects.iterator();
            while (it.next()) |e| {
                const obj = e.key_ptr.*;
                if (obj == 1 and self.objects.count() > 1) continue;
                var has_live = false;
                for (e.value_ptr.list.items) |g| {
                    if (!g.under_recall and g.recalled_until_ns == 0) {
                        has_live = true;
                        break;
                    }
                }
                if (!has_live) continue;
                victims.append(self.gpa, obj) catch break;
                if (victims.items.len >= trim_batch) break;
            }
        }
        if (victims.items.len == 0) return 0;
        std.mem.sort(Object, victims.items, {}, std.sort.asc(Object));
        _ = self.recallAndWait(io, victims.items, .{}, pusher) catch return 0;
        self.settle(io, victims.items);
        return @intCast(victims.items.len);
    }

    /// `Grant` (spec §1.3 G3): membership first, register-then-check, a
    /// pending recall of this `(client, object)` waited out, an object in
    /// flight parked to the settle (bounded by the recall deadline), the
    /// records read, a pass that took the object DURING the read re-parks
    /// and re-reads, `Gone` retracts the registration. The page lands in
    /// `scratch` (the session's).
    pub fn serveGrant(self: *Holder, io: Io, ask: GrantAsk, source: RecordSource, scratch: []u8) Error!GrantReply {
        const now = clock.monotonicNs();
        if (self.refuseExpired(ask.client)) return .not_member;
        // The write cache's recall BEFORE the registration: the promotion's
        // own publish runs a pass over the object, which this grant then
        // reads post-commit (the gate's law below).
        if (self.prepare) |p| p.run(p.ctx, io, ask.object);
        const park_deadline = now + self.recallDeadlineNs();
        var attempt: u32 = 0;
        var origin_prior: RegPrior = .none;
        var origin_until_ns: u64 = 0;
        while (true) : (attempt += 1) {
            // A pending recall of this (client, object) is waited out: served
            // on the doomed registration, the token would stand at the
            // reader untracked here.
            while (true) {
                var n = self.ack_wake.notified();
                const pre = n.enable(io);
                const pending = blk: {
                    self.lock.lockUncancelable(io);
                    defer self.lock.unlock(io);
                    break :blk self.pendingRecallLocked(ask.object, ask.client);
                };
                if (!pending) {
                    n.cancel(io);
                    break;
                }
                stats.dlm_token_regrant_under_recall_waits.inc();
                if (pre) {
                    n.cancel(io);
                    continue;
                }
                if (n.waitUntilUncancelable(io, park_deadline) == .deadline) return error.ParkExpired;
            }
            // The membership lease again at every registration: the wait
            // for the member's own recall above ends at its lease's expiry
            // when the member stopped acking.
            if (self.refuseExpired(ask.client)) return .not_member;
            // On retries (`attempt > 0`), let any currently in-flight commit on
            // `ask.object` settle BEFORE registering so we do not register into
            // the middle of a pass only to be immediately recalled again.
            // After `FAIR_BUILD_ATTEMPT` retries, claim a bounded fair-yield
            // slot on `GrantPassGate` (new passes yield up to 500 µs — never
            // blocking unboundedly) so `registerLocked` + 1 KiB `buildPage`
            // slip cleanly between commits. Register-then-check still runs
            // unconditionally, including post-build `admission` and `still_live`.
            const fair_build = attempt >= FAIR_BUILD_ATTEMPT and !self.seams.grant_hold_after_check;
            var in_fair_build = false;
            defer if (in_fair_build) self.gate.exitBuild(io, ask.object);
            if (fair_build) {
                var parked = false;
                if (!try self.gate.enterBuild(io, ask.object, park_deadline, &parked)) {
                    stats.dlm_token_grant_park_refusals.inc();
                    return error.ParkExpired;
                }
                in_fair_build = true;
            } else if (attempt > 0 and !try self.awaitSettled(io, ask.object, park_deadline)) {
                stats.dlm_token_grant_park_refusals.inc();
                return error.ParkExpired;
            }
            // Register FIRST (the lane's lock), THEN check the gate.
            const raw_reg = blk: {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                break :blk try self.registerLocked(ask.object, ask.client, now);
            };
            if (attempt == 0 or raw_reg.prior != .live) {
                origin_prior = raw_reg.prior;
                origin_until_ns = raw_reg.prior_until_ns;
            }
            const reg: RegResult = .{ .recall_gen = raw_reg.recall_gen, .prior = origin_prior, .prior_until_ns = origin_until_ns };
            const reg_gen = reg.recall_gen;
            // THEN the holder state a write parked after `prepare` ran: that
            // write's look at the filter may have preceded the registration
            // above, so it landed nothing — this check, after the
            // registration, sees its park (`extension_watch_model.zig`).
            // The landing's own pass recalls this registration; the reader
            // installs nothing under it (the generation law) and re-asks.
            if (self.prepare) |p| if (p.pending) |pending| if (pending(p.ctx, ask.object)) {
                if (in_fair_build) {
                    self.gate.exitBuild(io, ask.object);
                    in_fair_build = false;
                }
                stats.dlm_token_grant_late_landings.inc();
                p.run(p.ctx, io, ask.object);
                // If `p.run`'s own commit already recalled this registration, skip
                // building a doomed page and retry right away.
                const still_valid = blk: {
                    self.lock.lockUncancelable(io);
                    defer self.lock.unlock(io);
                    break :blk self.grantUnrecalledLocked(ask.object, ask.client, reg_gen);
                };
                if (!still_valid) continue;
            };
            // A deleted object is gone to every member (decision 0003 §DH):
            // its record still stands, its bytes do not.
            if (self.prepare) |p| if (p.deleted) |deleted| if (deleted(p.ctx, ask.object)) {
                self.retractWithPrior(io, ask.object, ask.client, reg);
                stats.dlm_token_grants_deleted.inc();
                return .gone;
            };
            if (!in_fair_build and !try self.awaitSettled(io, ask.object, park_deadline)) {
                self.retractWithPrior(io, ask.object, ask.client, reg);
                stats.dlm_token_grant_park_refusals.inc();
                return error.ParkExpired;
            }
            self.holdIfArmed(io, self.seams.grant_hold_after_check);
            const built = self.buildPage(ask, source, scratch, attempt) catch |e| {
                self.retractWithPrior(io, ask.object, ask.client, reg);
                return e;
            };
            const page = built orelse {
                self.retractWithPrior(io, ask.object, ask.client, reg);
                return .gone;
            };
            // A pass that took the object in flight DURING the read (including
            // if a bounded fair yield expired): the records may be pre-commit —
            // re-park and re-read.
            if (self.gate.admission(io, ask.object) == .park) continue;
            // A recall landed (or even completed + pinned/unregistered!) inside
            // the read: the registration is no longer live at `reg_gen`; repeat
            // so we never return a pre-commit page or an untracked token.
            const still_live = blk: {
                self.lock.lockUncancelable(io);
                defer self.lock.unlock(io);
                break :blk self.grantUnrecalledLocked(ask.object, ask.client, reg_gen);
            };
            if (!still_live) continue;
            stats.dlm_token_grants_served.inc();
            return .{ .granted = page };
        }
    }

    /// Non-blocking batched inode+xattr grant (`token_grant_batch`, used by
    /// foreign `readdirplus` prefetch): checks membership once, takes
    /// `Holder.lock` at most twice for up to `TOKEN_GRANT_BATCH_MAX` objects,
    /// and never parks — any object that is dirty, mid-commit, under recall,
    /// or over the remaining frame budget answers `.fallback` so the caller
    /// seamlessly handles it with a normal single `token_grant`.
    pub fn serveGrantBatch(
        self: *Holder,
        io: Io,
        client: ClientId,
        objects: []align(1) const Object,
        source: RecordSource,
        scratch: []u8,
        redirect_ctx: ?*anyopaque,
        redirect_fn: ?*const fn (?*anyopaque, Object) ?BatchRedirect,
    ) Error!GrantBatchReply {
        const now = clock.monotonicNs();
        if (self.refuseExpired(client)) return .not_member;
        const half = scratch.len / 2;
        const cap_bytes: usize = @min(GRANT_PAGE_BUDGET, half) -| codec.wireSize(verbs.GrantBatchHead);
        const item_head_wire = codec.wireSize(verbs.BatchGrantItemHead);
        const max_items = cap_bytes / item_head_wire;
        const n = @min(@min(objects.len, verbs.TOKEN_GRANT_BATCH_MAX), max_items);
        if (n == 0) return .{ .page = .{ .head = .{ .n = 0, .reserved = 0 }, .items_bytes = "" } };

        const Status = enum(u8) { pending, candidate, granted, gone_retract, gone, fallback_retract, fallback, not_holder, holder_dead };
        var status: [verbs.TOKEN_GRANT_BATCH_MAX]Status = @splat(.pending);
        var reg: [verbs.TOKEN_GRANT_BATCH_MAX]RegResult = @splat(.{});
        var redir_holder: [verbs.TOKEN_GRANT_BATCH_MAX]u32 = @splat(0);
        var item_attrs: [verbs.TOKEN_GRANT_BATCH_MAX]verbs.InodeValueWire = undefined;
        var item_size_epoch: [verbs.TOKEN_GRANT_BATCH_MAX]u64 = @splat(0);
        var item_write_epoch: [verbs.TOKEN_GRANT_BATCH_MAX]u64 = @splat(0);
        var item_n_xattrs: [verbs.TOKEN_GRANT_BATCH_MAX]u16 = @splat(0);
        var item_xattrs: [verbs.TOKEN_GRANT_BATCH_MAX][]const u8 = @splat("");

        // Phase 0: redirect & duplicate screen + cheap non-dirty prepare.
        for (0..n) |i| {
            const obj = objects[i];
            var dup = false;
            for (0..i) |j| {
                if (objects[j] == obj) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                status[i] = .fallback;
                continue;
            }
            if (redirect_fn) |rf| if (rf(redirect_ctx, obj)) |red| {
                switch (red) {
                    .not_holder => |h| {
                        status[i] = .not_holder;
                        redir_holder[i] = h;
                    },
                    .holder_dead => |h| {
                        status[i] = .holder_dead;
                        redir_holder[i] = h;
                    },
                }
                continue;
            };
            if (self.prepare) |p| {
                if (p.pending) |pending| if (pending(p.ctx, obj)) {
                    status[i] = .fallback;
                    continue;
                };
                p.run(p.ctx, io, obj);
            }
        }

        // Phase 1: register all eligible objects under ONE `Holder.lock` acquire.
        var table_full = false;
        var registered_count: usize = 0;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            for (0..n) |i| {
                if (status[i] != .pending) continue;
                const obj = objects[i];
                if (table_full or self.pendingRecallLocked(obj, client)) {
                    status[i] = .fallback;
                    continue;
                }
                const r = self.registerLocked(obj, client, now) catch |e| switch (e) {
                    error.TableFull => {
                        table_full = true;
                        status[i] = .fallback;
                        continue;
                    },
                    else => {
                        for (0..i) |k| {
                            if (status[k] == .pending) self.retractWithPriorLocked(objects[k], client, reg[k]);
                        }
                        return e;
                    },
                };
                reg[i] = r;
                registered_count += 1;
            }
        }
        if (table_full and registered_count == 0) return error.TableFull;

        // Phase 2: post-registration Dekker checks & record reads (no `Holder.lock`).
        // All `n` fixed item headers are already accounted for in `n * item_head_wire`,
        // so `xattr_budget` strictly bounds variable xattr payloads and Phase 4 cannot overflow.
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var xattr_budget: usize = cap_bytes - n * item_head_wire;

        var xs: std.ArrayList(XattrRec) = .empty;
        for (0..n) |i| {
            if (status[i] != .pending) continue;
            const obj = objects[i];
            if (self.prepare) |p| {
                if (p.pending) |pending| if (pending(p.ctx, obj)) {
                    status[i] = .fallback_retract;
                    continue;
                };
                if (p.deleted) |deleted| if (deleted(p.ctx, obj)) {
                    stats.dlm_token_grants_deleted.inc();
                    status[i] = .gone_retract;
                    continue;
                };
            }
            if (self.gate.admission(io, obj) == .park) {
                status[i] = .fallback_retract;
                continue;
            }
            const size_epoch: u64 = if (self.prepare) |p| (if (p.size_epoch) |f| f(p.ctx, obj) else 0) else 0;
            const write_epoch: u64 = if (self.prepare) |p| (if (p.write_epoch) |f| f(p.ctx, obj) else 0) else 0;
            const v_opt = source.inode(source.ctx, obj) catch {
                status[i] = .fallback_retract;
                continue;
            };
            const v = v_opt orelse {
                status[i] = .gone_retract;
                continue;
            };
            xs.clearRetainingCapacity();
            source.xattrs(source.ctx, arena, obj, &xs) catch {
                status[i] = .fallback_retract;
                continue;
            };
            var xb: codec.Builder = .init(scratch[half..]);
            var x_budget: usize = @min(xattr_budget, scratch.len - half);
            var n_x: u16 = 0;
            var fit = true;
            for (xs.items) |x| {
                if (!isCarriedXattr(x.name)) continue;
                const cost = encodedXattrLen(x);
                if (cost > x_budget or n_x == std.math.maxInt(u16)) {
                    fit = false;
                    break;
                }
                verbs.GrantPage.encodeXattr(&xb, .{ .name = x.name, .value = x.value }) catch {
                    fit = false;
                    break;
                };
                x_budget -= cost;
                n_x += 1;
            }
            if (!fit or self.gate.admission(io, obj) == .park) {
                status[i] = .fallback_retract;
                continue;
            }
            const xbytes = arena.dupe(u8, xb.written()) catch {
                status[i] = .fallback_retract;
                continue;
            };
            xattr_budget -= xbytes.len;
            item_attrs[i] = std.mem.bytesToValue(verbs.InodeValueWire, &v.encode());
            item_size_epoch[i] = size_epoch;
            item_write_epoch[i] = write_epoch;
            item_n_xattrs[i] = n_x;
            item_xattrs[i] = xbytes;
            status[i] = .candidate;
        }

        // Phase 3: verify registrations survived unrecalled & retract rejected items under ONE lock.
        var granted_count: u64 = 0;
        {
            self.lock.lockUncancelable(io);
            defer self.lock.unlock(io);
            for (0..n) |i| {
                const obj = objects[i];
                switch (status[i]) {
                    .gone_retract => {
                        self.retractWithPriorLocked(obj, client, reg[i]);
                        status[i] = .gone;
                    },
                    .fallback_retract => {
                        self.retractWithPriorLocked(obj, client, reg[i]);
                        status[i] = .fallback;
                    },
                    .candidate => {
                        if (self.grantUnrecalledLocked(obj, client, reg[i].recall_gen)) {
                            status[i] = .granted;
                            granted_count += 1;
                        } else {
                            status[i] = .fallback;
                        }
                    },
                    else => {},
                }
            }
        }
        if (granted_count != 0) stats.dlm_token_grants_served.add(granted_count);

        // Phase 4: encode reply items into `scratch[0..half]`.
        var ob: codec.Builder = .init(scratch[0..half]);
        var emitted: u32 = 0;
        const zero_attrs = std.mem.zeroes(verbs.InodeValueWire);
        for (0..n) |i| {
            const obj = objects[i];
            const item: verbs.BatchGrantItem = switch (status[i]) {
                .granted => .{
                    .head = .{
                        .object = obj,
                        .kind = @backingInt(verbs.BatchGrantKind.granted),
                        .flags = verbs.PAGE_XATTRS_COMPLETE,
                        .n_xattrs = item_n_xattrs[i],
                        .holder = 0,
                        .attrs = item_attrs[i],
                        .reserved = @splat(0),
                        .size_epoch = item_size_epoch[i],
                        .write_epoch = item_write_epoch[i],
                    },
                    .xattrs_bytes = item_xattrs[i],
                },
                .gone => .{
                    .head = .{ .object = obj, .kind = @backingInt(verbs.BatchGrantKind.gone), .flags = 0, .n_xattrs = 0, .holder = 0, .attrs = zero_attrs, .reserved = @splat(0) },
                    .xattrs_bytes = "",
                },
                .not_holder => .{
                    .head = .{ .object = obj, .kind = @backingInt(verbs.BatchGrantKind.not_holder), .flags = 0, .n_xattrs = 0, .holder = redir_holder[i], .attrs = zero_attrs, .reserved = @splat(0) },
                    .xattrs_bytes = "",
                },
                .holder_dead => .{
                    .head = .{ .object = obj, .kind = @backingInt(verbs.BatchGrantKind.holder_dead), .flags = 0, .n_xattrs = 0, .holder = redir_holder[i], .attrs = zero_attrs, .reserved = @splat(0) },
                    .xattrs_bytes = "",
                },
                else => .{
                    .head = .{ .object = obj, .kind = @backingInt(verbs.BatchGrantKind.fallback), .flags = 0, .n_xattrs = 0, .holder = 0, .attrs = zero_attrs, .reserved = @splat(0) },
                    .xattrs_bytes = "",
                },
            };
            verbs.GrantBatchPage.encodeItem(&ob, item) catch break;
            emitted += 1;
        }
        return .{ .page = .{ .head = .{ .n = emitted, .reserved = 0 }, .items_bytes = ob.written() } };
    }

    /// The membership lease FIRST (the frame law): a client the owner lists
    /// EXPIRED is refused `NotMember` and counted, nothing registered.
    fn refuseExpired(self: *Holder, client: ClientId) bool {
        const now = clock.monotonicNs();
        if (self.oracle.verdict(self.oracle.ctx, client, now, now) != .expired) return false;
        stats.dlm_token_nonmember_refusals.inc();
        log.warn("tokens: a grant ask from client {x} refused NotMember — the membership owner lists its lease EXPIRED (a frame it sent while live, served after its deadline)", .{client});
        return true;
    }

    fn retractWithPrior(self: *Holder, io: Io, object: Object, client: ClientId, reg: RegResult) void {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        self.retractWithPriorLocked(object, client, reg);
    }

    /// Park while the object is in flight; false past the deadline.
    fn awaitSettled(self: *Holder, io: Io, object: Object, deadline_ns: u64) Error!bool {
        var parked = false;
        while (true) {
            var n = self.gate.settled.notified();
            const pre = n.enable(io);
            if (self.gate.admission(io, object) == .proceed) {
                n.cancel(io);
                return true;
            }
            if (!parked) {
                parked = true;
                stats.dlm_token_grant_parks.inc();
            }
            if (pre) {
                n.cancel(io);
                continue;
            }
            if (n.waitUntilUncancelable(io, deadline_ns) == .deadline) return false;
        }
    }

    /// ONE page under the budget: the folded inode, the carried xattrs
    /// strictly after `xattr_after` in name order, then — only once the
    /// xattr set is complete — the dentries strictly after cookie `after`.
    /// Null = the object is absent.
    fn buildPage(self: *Holder, ask: GrantAsk, source: RecordSource, scratch: []u8, attempt: u32) Error!?Page {
        // The epochs FIRST (after registration): a size set or W1 in-place
        // patch between them and the records only makes a foreign claim/merge
        // look stale (refused/conflicted, never a regrowth or lost patch).
        const size_epoch: u64 = if (self.prepare) |p| (if (p.size_epoch) |f| f(p.ctx, ask.object) else 0) else 0;
        const write_epoch: u64 = if (self.prepare) |p| (if (p.write_epoch) |f| f(p.ctx, ask.object) else 0) else 0;
        const v = (try source.inode(source.ctx, ask.object)) orelse return null;
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const half = scratch.len / 2;
        var xb: codec.Builder = .init(scratch[0..half]);
        var db: codec.Builder = .init(scratch[half..]);
        var budget: usize = @min(GRANT_PAGE_BUDGET, half);
        var flags: u8 = 0;
        var n_xattrs: u32 = 0;
        var n_dir: u32 = 0;
        var xattrs_complete = !ask.wants_records;
        if (ask.wants_records) {
            var xs: std.ArrayList(XattrRec) = .empty;
            try source.xattrs(source.ctx, arena, ask.object, &xs);
            xattrs_complete = true;
            for (xs.items) |x| {
                if (!isCarriedXattr(x.name)) continue;
                if (ask.xattr_after.len != 0 and std.mem.order(u8, x.name, ask.xattr_after) != .gt) continue;
                const cost = encodedXattrLen(x);
                if (cost > budget) {
                    xattrs_complete = false;
                    break;
                }
                verbs.GrantPage.encodeXattr(&xb, .{ .name = x.name, .value = x.value }) catch return error.Corrupt;
                budget -= cost;
                n_xattrs += 1;
            }
        }
        if (xattrs_complete) flags |= verbs.PAGE_XATTRS_COMPLETE;
        if (ask.wants_dentries and xattrs_complete) {
            flags |= verbs.PAGE_HAS_DIR;
            var ds: std.ArrayList(DirRec) = .empty;
            // On retries (`attempt > 0`), a concurrent commit just recalled this
            // directory mid-scan: halve the dentry budget per retry down to
            // `HOT_DIR_GRANT_FLOOR_BYTES` so the page completes in ~15 µs
            // between commits instead of livelocking on a 512 KiB scan.
            const dir_budget: usize = if (attempt == 0)
                budget
            else blk: {
                // Step down by 8x per retry (64 KiB -> 8 KiB -> 1 KiB) so hot
                // directories reach the floor within 3 retries.
                const sh: u5 = @intCast(@min(attempt *| 3, @as(u32, HOT_DIR_RETRY_SHIFT_MAX))); // 3 bits = 8x budget reduction per retry
                break :blk @min(budget, @max(budget >> sh, HOT_DIR_GRANT_FLOOR_BYTES));
            };
            // Ask for one page's worth at the 24 B floor; the byte budget
            // decides what fits.
            const max = @max(dir_budget / @as(usize, DIR_RECORD_BYTES), 1);
            const more = try source.dentries(source.ctx, arena, ask.object, ask.after, max, &ds);
            var complete = !more;
            var rem = dir_budget;
            for (ds.items) |d| {
                const cost = @as(usize, DIR_RECORD_BYTES) + codec.padTo(d.name.len, codec.TAIL_ALIGN);
                if (cost > rem or d.name.len > record.NAME_MAX) {
                    complete = false;
                    break;
                }
                verbs.GrantPage.encodeDir(&db, .{ .head = .{ .cookie = d.cookie, .child_ino = d.child_ino, .file_type = d.file_type, .name_len = @intCast(d.name.len), .reserved = @splat(0) }, .name = d.name }) catch return error.Corrupt;
                rem -= cost;
                n_dir += 1;
            }
            if (complete) flags |= verbs.PAGE_DIR_COMPLETE;
        } else if (ask.wants_map and xattrs_complete) {
            flags |= verbs.PAGE_HAS_MAP;
            var ms: std.ArrayList(record.MapRecordView) = .empty;
            // Ask for one page's worth at the smallest record's cost.
            const max = @max(budget / @as(usize, MAP_RECORD_BYTES + codec.TAIL_ALIGN), 1);
            const more = try source.blockMap(source.ctx, arena, ask.object, @intCast(ask.after), max, &ms);
            var complete = !more;
            for (ms.items) |m| {
                const cost = @as(usize, MAP_RECORD_BYTES) + codec.padTo(m.value.len, codec.TAIL_ALIGN);
                if (cost > budget or m.value.len > verbs.MAP_VALUE_MAX) {
                    complete = false;
                    break;
                }
                verbs.GrantPage.encodeMap(&db, .{ .head = .{ .index = m.index, .len = m.len, .value_len = @intCast(m.value.len), .reserved = @splat(0) }, .value = m.value }) catch return error.Corrupt;
                budget -= cost;
                n_dir += 1;
            }
            if (complete) flags |= verbs.PAGE_MAP_COMPLETE;
        }
        const attrs: verbs.InodeValueWire = std.mem.bytesToValue(verbs.InodeValueWire, &v.encode());
        return .{
            .head = .{ .kind = @backingInt(verbs.GrantPageKind.granted), .flags = flags, .reserved = 0, .n_xattrs = n_xattrs, .n_dir = n_dir, .holder = 0, .attrs = attrs, .reserved2 = @splat(0), .size_epoch = size_epoch, .write_epoch = write_epoch },
            .xattrs_bytes = xb.written(),
            .dir_bytes = db.written(),
        };
    }

    /// The encoded cost of one xattr on the wire (head + bytes + padding).
    fn encodedXattrLen(x: XattrRec) usize {
        const raw = x.name.len + x.value.len;
        return codec.wireSize(verbs.XattrHead) + raw + (8 - raw % 8) % 8;
    }

    // ---- the test holds ----

    fn holdIfArmed(self: *Holder, io: Io, armed: bool) void {
        if (!armed) return;
        _ = self.holding.fetchAdd(1, .seq_cst);
        defer _ = self.holding.fetchSub(1, .seq_cst);
        while (self.hold.load(.seq_cst) == 0) {
            var n = self.hold_wake.notified();
            const pre = n.enable(io);
            if (self.hold.load(.seq_cst) != 0) {
                n.cancel(io);
                break;
            }
            if (!pre) n.waitUncancelable(io) else n.cancel(io);
        }
    }

    /// Release every armed hold (idempotent).
    pub fn releaseHold(self: *Holder, io: Io) void {
        self.hold.store(1, .seq_cst);
        self.hold_wake.notifyWaiters(io);
    }

    /// Someone is standing in a hold (the test's observable).
    pub fn isHolding(self: *const Holder) bool {
        return self.holding.load(.seq_cst) != 0;
    }

    // ---- observables ----

    pub fn grantsOf(self: *Holder, io: Io, object: Object) u32 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.objects.getPtr(object) orelse return 0;
        return @intCast(h.list.items.len);
    }

    pub fn liveGrantsOf(self: *Holder, io: Io, object: Object) u32 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.objects.getPtr(object) orelse return 0;
        return h.live_count;
    }

    pub fn holdsGrant(self: *Holder, io: Io, object: Object, client: ClientId) bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.objects.getPtr(object) orelse return false;
        return h.find(client) != null;
    }

    /// The pin's end of `client`'s grant on `object` (0 = live, null = not
    /// registered).
    pub fn recalledUntil(self: *Holder, io: Io, object: Object, client: ClientId) ?u64 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const h = self.objects.getPtr(object) orelse return null;
        const i = h.find(client) orelse return null;
        return h.list.items[i].recalled_until_ns;
    }

    pub fn outstandingGrants(self: *Holder, io: Io) u64 {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        var n: u64 = 0;
        var it = self.objects.valueIterator();
        while (it.next()) |h| n += h.list.items.len;
        return n;
    }
};

// ---------------------------------------------------------------------------
// Tests: the pure laws (the protocol contracts ride `tokens.zig` over the
// loopback hub).
// ---------------------------------------------------------------------------

const testing = std.testing;

test "recordObjectIno: every ino-major kind names the leading ino, refs their owner, tree 0 nothing; the union sorts, dedupes and skips token_quiet members" {
    try testing.expectEqual(@as(?Object, 77), recordObjectIno(key.TREE_INODES, &key.inodeKey(77)));
    try testing.expectEqual(@as(?Object, 5), recordObjectIno(key.TREE_DENTRIES, &key.dentryKey(5, 123, 0)));
    try testing.expectEqual(@as(?Object, 9), recordObjectIno(key.TREE_XATTRS, &key.xattrKey(9, 1, 0)));
    try testing.expectEqual(@as(?Object, null), recordObjectIno(key.TREE_CONTROL, "slot_state:1"));
    try testing.expectEqual(@as(?Object, null), recordObjectIno(key.TREE_INODES, "short"));
    const gpa = testing.allocator;
    var a = tx.KvTx.init(gpa, @src());
    try a.stagePut(key.TREE_INODES, &key.inodeKey(9), "v");
    try a.stagePut(key.TREE_DENTRIES, &key.dentryKey(5, 1, 0), "d");
    try a.stagePut(key.TREE_INODES, &key.inodeKey(5), "v");
    var b = tx.KvTx.init(gpa, @src());
    try b.stagePut(key.TREE_XATTRS, &key.xattrKey(1, 1, 0), "x");
    b.token_quiet = true;
    var qa = try tx.buildQueuedTx(&a, 65536, null);
    defer qa.deinit();
    var qb = try tx.buildQueuedTx(&b, 65536, null);
    defer qb.deinit();
    var u: ObjectUnion = .{};
    defer u.deinit(gpa);
    try u.addMember(gpa, &qa);
    try u.addMember(gpa, &qb);
    try testing.expectEqualSlices(Object, &.{ 5, 9 }, u.finish());
}

test "an access stamp recalls no reader: a Δ naming the atime alone leaves its object out of the union; a Δ that moves the atime beside mtime/ctime, a size Δ and a whole inode put still recall" {
    const gpa = testing.allocator;
    var a = tx.KvTx.init(gpa, @src());
    try a.stageDelta(key.TREE_INODES, &key.inodeKey(3), .{ .mask = record.DELTA_ATIME, .fields = .{ .atime = 7 } });
    try a.stageDelta(key.TREE_INODES, &key.inodeKey(4), .{ .mask = record.DELTA_ATIME | record.DELTA_TIMES, .fields = .{ .atime = 7, .mtime = 7, .ctime = 7 } });
    try a.stageDelta(key.TREE_INODES, &key.inodeKey(5), .{ .mask = record.DELTA_SIZE, .fields = .{ .size = 9 } });
    try a.stagePut(key.TREE_INODES, &key.inodeKey(6), "v");
    var qa = try tx.buildQueuedTx(&a, 65536, null);
    defer qa.deinit();
    var u: ObjectUnion = .{};
    defer u.deinit(gpa);
    try u.addMember(gpa, &qa);
    try testing.expectEqualSlices(Object, &.{ 4, 5, 6 }, u.finish());
}

test "the carried-xattr law: the allowlist, layout and the symlink target are tokened; the control plane's names are not" {
    try testing.expect(isCarriedXattr("user.a") and isCarriedXattr("layout") and isCarriedXattr("system.symlink") and isCarriedXattr("security.selinux") and isCarriedXattr("trusted.x"));
    try testing.expect(!isCarriedXattr("writer_claim") and !isCarriedXattr("client:abc") and !isCarriedXattr("job:enroll") and !isCarriedXattr("user.squeezefs.gather") and !isCarriedXattr("system.posix_acl_access"));
}

test "constants with their WHY: the deadline is T_owner, the tick its quarter, the page budget half the control cap, the fanout buckets the group-size law" {
    try testing.expectEqual(@as(u64, 45_000 * ns_per_ms), RECALL_DEADLINE_NS);
    try testing.expectEqual(EXPIRY_TICK_FLOOR_NS, expiryTickNs(1));
    try testing.expectEqual(@as(usize, 0), fanoutBucket(1));
    try testing.expectEqual(@as(usize, 7), fanoutBucket(8));
    try testing.expectEqual(@as(usize, 10), fanoutBucket(64));
    try testing.expectEqual(@as(usize, 11), fanoutBucket(12_500));
}

test "the gate's flight map never fills with tombstones (§BW): 100 000 distinct objects through passBegin/settle with at most 128 in flight — the map's tombstones stay under a quarter of its table, so a new object's insert never probes the whole of it" {
    var g = GrantPassGate.init(testing.allocator);
    defer g.deinit();
    const io = testing.io;
    var rounds: [2][64]Object = undefined;
    var next: Object = 1;
    for (0..100_000 / 64) |r| {
        const cur = &rounds[r % 2];
        for (cur) |*o| {
            o.* = next;
            next += 1;
        }
        try g.passBegin(io, cur);
        // The previous round's window reaches its terminal outcome.
        if (r > 0) g.settle(io, &rounds[(r + 1) % 2]);
    }
    const cap = g.inflight.capacity();
    var tombstones: usize = 0;
    for (g.inflight.metadata.?[0..cap]) |md| tombstones += @intFromBool(md.isTombstone());
    try testing.expectEqual(@as(usize, 64), g.inflightCount(io));
    try testing.expect(tombstones * 4 <= cap);
}

test "the gate is a refcount: two users keep an object in flight until the LAST settles; a settle of an unmarked object is a no-op" {
    const io = testing.io;
    var g = GrantPassGate.init(testing.allocator);
    defer g.deinit();
    const objs = [_]Object{ 1, 2 };
    try g.passBegin(io, &objs);
    try g.passBegin(io, objs[1..]);
    try testing.expectEqual(Admission.park, g.admission(io, 2));
    g.settle(io, &objs);
    try testing.expectEqual(Admission.proceed, g.admission(io, 1));
    try testing.expectEqual(Admission.park, g.admission(io, 2));
    g.settle(io, objs[1..]);
    try testing.expectEqual(Admission.proceed, g.admission(io, 2));
    g.settle(io, &.{99});
    try testing.expectEqual(@as(usize, 0), g.inflightCount(io));
}

test "concurrent recallAndWait on distinct objects (multi-MDT) never drops a recall onto an already-copied frame" {
    const io = testing.io;
    var h = try Holder.init(testing.allocator, io, 1, LeaseOracle.none, 16, 4);
    defer h.deinit();
    h.setKernelPin(io, 1000 * ns_per_ms);

    const DummySource = struct {
        fn inode(_: *anyopaque, _: Object) SourceError!?record.InodeValue {
            return .{ .mode = 0o040755, .nlink = 2 };
        }
        fn xattrs(_: *anyopaque, _: Allocator, _: Object, _: *std.ArrayList(XattrRec)) SourceError!void {}
        fn dentries(_: *anyopaque, _: Allocator, _: Object, _: u64, _: usize, _: *std.ArrayList(DirRec)) SourceError!bool {
            return false;
        }
        fn blockMap(_: *anyopaque, _: Allocator, _: Object, _: u32, _: usize, _: *std.ArrayList(record.MapRecordView)) SourceError!bool {
            return false;
        }
    };
    var dummy: u8 = 0;
    const src: RecordSource = .{ .ctx = &dummy, .inode = &DummySource.inode, .xattrs = &DummySource.xattrs, .dentries = &DummySource.dentries, .blockMap = &DummySource.blockMap };
    const scratch = try testing.allocator.alloc(u8, frame.CONTROL_CAP);
    defer testing.allocator.free(scratch);

    // Client 7 holds live grants on obj 10 (vol 1) and obj 20 (vol 0).
    for ([_]Object{ 10, 20 }) |o| {
        const rep = try h.serveGrant(io, .{ .client = 7, .object = o, .wants_dentries = false, .wants_records = false, .after = 0, .xattr_after = "" }, src, scratch);
        try testing.expect(rep == .granted);
    }

    const PushState = struct {
        io: Io,
        in_push10: std.atomic.Value(bool) = .init(false),
        release10: std.atomic.Value(bool) = .init(false),
        wake_in: sync.Notify = .init,
        wake_rel: sync.Notify = .init,
        mu: sync.Mutex = .init,
        pushed_10: u32 = 0,
        pushed_20: u32 = 0,

        fn push(ctx: *anyopaque, _: ClientId, _: u64, objects: []const Object, _: RecallNames) PushVerdict {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var has_10 = false;
            self.mu.lockUncancelable(self.io);
            for (objects) |o| {
                if (o == 10) {
                    self.pushed_10 += 1;
                    has_10 = true;
                }
                if (o == 20) self.pushed_20 += 1;
            }
            self.mu.unlock(self.io);
            if (has_10) {
                self.in_push10.store(true, .release);
                self.wake_in.notifyWaiters(self.io);
                while (!self.release10.load(.acquire)) {
                    var n = self.wake_rel.notified();
                    const pre = n.enable(self.io);
                    if (self.release10.load(.acquire)) {
                        n.cancel(self.io);
                        break;
                    }
                    if (!pre) n.waitUncancelable(self.io) else n.cancel(self.io);
                }
            }
            return .acked;
        }
    };
    var ps: PushState = .{ .io = io };
    const pusher: Pusher = .{ .ctx = &ps, .push = &PushState.push };

    // Thread A recalls obj 10 (vol 1) and parks mid-push (after copying its frame's objects).
    const tA = try std.Thread.spawn(.{}, struct {
        fn run(holder: *Holder, io_: Io, p: Pusher) void {
            _ = holder.recallAndWait(io_, &.{10}, .{}, p) catch unreachable;
            holder.settle(io_, &.{10});
        }
    }.run, .{ &h, io, pusher });

    while (!ps.in_push10.load(.acquire)) {
        var n = ps.wake_in.notified();
        const pre = n.enable(io);
        if (ps.in_push10.load(.acquire)) {
            n.cancel(io);
            break;
        }
        if (!pre) n.waitUncancelable(io) else n.cancel(io);
    }

    // While Thread A is mid-push on client 7, Thread B recalls obj 20 (vol 0).
    // Thread B MUST issue its own frame to client 7 (never piggyback onto Thread A's already-copied frame).
    const tB = try std.Thread.spawn(.{}, struct {
        fn run(holder: *Holder, io_: Io, p: Pusher) void {
            _ = holder.recallAndWait(io_, &.{20}, .{}, p) catch unreachable;
            holder.settle(io_, &.{20});
        }
    }.run, .{ &h, io, pusher });

    // Wait until obj 20 has entered recall (under_recall or already pushed/acked).
    while (true) {
        const progressed = blk: {
            ps.mu.lockUncancelable(io);
            defer ps.mu.unlock(io);
            if (ps.pushed_20 > 0) break :blk true;
            h.lock.lockUncancelable(io);
            defer h.lock.unlock(io);
            break :blk h.pendingRecallLocked(20, 7);
        };
        if (progressed) break;
        std.Thread.yield() catch {};
    }

    // Let Thread A finish its push (which only delivered obj 10) and join both threads.
    ps.release10.store(true, .release);
    ps.wake_rel.notifyWaiters(io);
    tA.join();
    tB.join();

    // Client 7 MUST have received a push for BOTH obj 10 AND obj 20.
    try testing.expectEqual(@as(u32, 1), ps.pushed_10);
    try testing.expectEqual(@as(u32, 1), ps.pushed_20);
}

test "serveGrant re-reads when a full recall + settle completes during buildPage" {
    const io = testing.io;
    var h = try Holder.init(testing.allocator, io, 1, LeaseOracle.none, 16, 4);
    defer h.deinit();
    h.setKernelPin(io, 1000 * ns_per_ms);

    const RacingSource = struct {
        holder: *Holder,
        io: Io,
        size: std.atomic.Value(u64) = .init(100),
        raced: std.atomic.Value(bool) = .init(false),

        fn push(_: *anyopaque, _: ClientId, _: u64, _: []const Object, _: RecallNames) PushVerdict {
            return .acked;
        }
        fn inode(ctx: *anyopaque, obj: Object) SourceError!?record.InodeValue {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const s = self.size.load(.acquire);
            if (!self.raced.swap(true, .acq_rel)) {
                // Simulate a full commit (recall + ack + mutate + settle) completing
                // AFTER serveGrant read `s = 100` inside `buildPage` and BEFORE
                // serveGrant reaches its post-buildPage re-check!
                const pusher: Pusher = .{ .ctx = self, .push = &push };
                _ = self.holder.recallAndWait(self.io, &.{obj}, .{}, pusher) catch unreachable;
                self.size.store(200, .release);
                self.holder.settle(self.io, &.{obj});
            }
            return .{ .mode = 0o100644, .nlink = 1, .size = s };
        }
        fn xattrs(_: *anyopaque, _: Allocator, _: Object, _: *std.ArrayList(XattrRec)) SourceError!void {}
        fn dentries(_: *anyopaque, _: Allocator, _: Object, _: u64, _: usize, _: *std.ArrayList(DirRec)) SourceError!bool {
            return false;
        }
        fn blockMap(_: *anyopaque, _: Allocator, _: Object, _: u32, _: usize, _: *std.ArrayList(record.MapRecordView)) SourceError!bool {
            return false;
        }
    };
    var rs: RacingSource = .{ .holder = &h, .io = io };
    const src: RecordSource = .{ .ctx = &rs, .inode = &RacingSource.inode, .xattrs = &RacingSource.xattrs, .dentries = &RacingSource.dentries, .blockMap = &RacingSource.blockMap };
    const scratch = try testing.allocator.alloc(u8, frame.CONTROL_CAP);
    defer testing.allocator.free(scratch);

    const rep = try h.serveGrant(io, .{ .client = 9, .object = 42, .wants_dentries = false, .wants_records = false, .after = 0, .xattr_after = "" }, src, scratch);
    try testing.expect(rep == .granted);
    const decoded = try record.InodeValue.decode(&std.mem.toBytes(rep.granted.head.attrs));
    // Must have looped and read the post-commit size 200, AND left the grant live (not pinned-recalled).
    try testing.expectEqual(@as(u64, 200), decoded.size);
    h.lock.lockUncancelable(io);
    defer h.lock.unlock(io);
    const holders = h.objects.getPtr(42).?;
    const idx = holders.find(9).?;
    try testing.expectEqual(@as(u64, 0), holders.list.items[idx].recalled_until_ns);
}

test "live_watch distinguishes live grants from §AG.2 kernel-pinned grants (stops ghost recalls and premature watched landings on regular files)" {
    const io = testing.io;
    var h = try Holder.init(testing.allocator, io, 1, LeaseOracle.none, 16, 4);
    defer h.deinit();
    h.setKernelPin(io, 1000 * ns_per_ms);

    const S = struct {
        fn inode(_: *anyopaque, _: Object) SourceError!?record.InodeValue {
            return .{ .mode = 0o100644, .nlink = 1, .size = 4096 };
        }
        fn xattrs(_: *anyopaque, _: Allocator, _: Object, _: *std.ArrayList(XattrRec)) SourceError!void {}
        fn dentries(_: *anyopaque, _: Allocator, _: Object, _: u64, _: usize, _: *std.ArrayList(DirRec)) SourceError!bool {
            return false;
        }
        fn blockMap(_: *anyopaque, _: Allocator, _: Object, _: u32, _: usize, _: *std.ArrayList(record.MapRecordView)) SourceError!bool {
            return false;
        }
        fn push(_: *anyopaque, _: ClientId, _: u64, _: []const Object, _: RecallNames) PushVerdict {
            return .acked;
        }
    };
    var dummy: u8 = 0;
    const src: RecordSource = .{ .ctx = &dummy, .inode = &S.inode, .xattrs = &S.xattrs, .dentries = &S.dentries, .blockMap = &S.blockMap };
    const scratch = try testing.allocator.alloc(u8, frame.CONTROL_CAP);
    defer testing.allocator.free(scratch);

    try testing.expect(!h.mayHold(77));
    try testing.expect(!h.mayHoldLive(77));
    try testing.expect(!h.heldLive(77));

    // Client 10 grants obj 77: both total watch and live watch are raised.
    _ = try h.serveGrant(io, .{ .client = 10, .object = 77, .wants_dentries = false, .wants_records = false, .after = 0, .xattr_after = "" }, src, scratch);
    try testing.expect(h.mayHoldOrdered(77));
    try testing.expect(h.mayHoldLiveOrdered(77));
    try testing.expect(h.heldLive(77));
    try testing.expectEqual(@as(u32, 1), h.liveGrantsOf(io, 77));

    // Recall + ack pins the grant under kernel_pin_ns: total watch stays true
    // (for delete/dir §AG.2), while live watch drops to false.
    const pusher: Pusher = .{ .ctx = &dummy, .push = &S.push, .parallel = true };
    const sum = try h.recallAndWait(io, &.{77}, .{}, pusher);
    h.settle(io, &.{77});
    try testing.expectEqual(@as(u32, 1), sum.acked);
    try testing.expect(h.mayHoldOrdered(77));
    try testing.expect(h.held(77));
    try testing.expect(!h.mayHoldLiveOrdered(77));
    try testing.expect(!h.heldLive(77));
    try testing.expectEqual(@as(u32, 0), h.liveGrantsOf(io, 77));

    // Fresh grant by client 10 makes it live again.
    _ = try h.serveGrant(io, .{ .client = 10, .object = 77, .wants_dentries = false, .wants_records = false, .after = 0, .xattr_after = "" }, src, scratch);
    try testing.expect(h.mayHoldLiveOrdered(77));
    try testing.expect(h.heldLive(77));
    try testing.expectEqual(@as(u32, 1), h.liveGrantsOf(io, 77));

    // Explicit release clears both.
    _ = h.serveRelease(io, 10, &.{77});
    try testing.expect(!h.mayHoldOrdered(77));
    try testing.expect(!h.mayHoldLiveOrdered(77));
    try testing.expect(!h.heldLive(77));
}

test "recallAndWait parallel push fans out concurrently across multiple readers and collects every ack" {
    const io = testing.io;
    var h = try Holder.init(testing.allocator, io, 1, LeaseOracle.none, 16, 8);
    defer h.deinit();

    const S = struct {
        fn inode(_: *anyopaque, _: Object) SourceError!?record.InodeValue {
            return .{ .mode = 0o100644, .nlink = 1, .size = 0 };
        }
        fn xattrs(_: *anyopaque, _: Allocator, _: Object, _: *std.ArrayList(XattrRec)) SourceError!void {}
        fn dentries(_: *anyopaque, _: Allocator, _: Object, _: u64, _: usize, _: *std.ArrayList(DirRec)) SourceError!bool {
            return false;
        }
        fn blockMap(_: *anyopaque, _: Allocator, _: Object, _: u32, _: usize, _: *std.ArrayList(record.MapRecordView)) SourceError!bool {
            return false;
        }
    };
    const ParallelPusher = struct {
        hits: std.atomic.Value(u32) = .init(0),
        fn push(ctx: *anyopaque, _: ClientId, _: u64, _: []const Object, _: RecallNames) PushVerdict {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            _ = self.hits.fetchAdd(1, .acq_rel);
            return .acked;
        }
    };
    var dummy: u8 = 0;
    const src: RecordSource = .{ .ctx = &dummy, .inode = &S.inode, .xattrs = &S.xattrs, .dentries = &S.dentries, .blockMap = &S.blockMap };
    const scratch = try testing.allocator.alloc(u8, frame.CONTROL_CAP);
    defer testing.allocator.free(scratch);
    for ([_]ClientId{ 10, 20, 30 }) |cid| {
        _ = try h.serveGrant(io, .{ .client = cid, .object = 88, .wants_dentries = false, .wants_records = false, .after = 0, .xattr_after = "" }, src, scratch);
    }
    var pp: ParallelPusher = .{};
    const sum = try h.recallAndWait(io, &.{88}, .{}, .{ .ctx = &pp, .push = &ParallelPusher.push, .parallel = true });
    h.settle(io, &.{88});
    try testing.expectEqual(@as(u32, 3), sum.acked);
    try testing.expectEqual(@as(u32, 3), pp.hits.load(.acquire));
    try testing.expectEqual(@as(u32, 0), h.grantsOf(io, 88));
}

test "serveGrant shrinks dentry page budget on mid-build recall retry (prevents hot-directory livelock)" {
    const io = testing.io;
    var h = try Holder.init(testing.allocator, io, 1, LeaseOracle.none, 16, 4);
    defer h.deinit();

    const HotDirSource = struct {
        holder: *Holder,
        io: Io,
        calls: u32 = 0,
        max_on_first: usize = 0,
        max_on_second: usize = 0,

        fn push(_: *anyopaque, _: ClientId, _: u64, _: []const Object, _: RecallNames) PushVerdict {
            return .acked;
        }
        fn inode(_: *anyopaque, _: Object) SourceError!?record.InodeValue {
            return .{ .mode = 0o040755, .nlink = 2, .size = 0 };
        }
        fn xattrs(_: *anyopaque, _: Allocator, _: Object, _: *std.ArrayList(XattrRec)) SourceError!void {}
        fn dentries(ctx: *anyopaque, arena: Allocator, obj: Object, _: u64, max: usize, out: *std.ArrayList(DirRec)) SourceError!bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (self.calls == 1) {
                self.max_on_first = max;
                _ = self.holder.recallAndWait(self.io, &.{obj}, .{}, .{ .ctx = self, .push = &push }) catch unreachable;
                self.holder.settle(self.io, &.{obj});
            } else {
                self.max_on_second = max;
            }
            try out.append(arena, .{ .cookie = 10, .child_ino = 500, .file_type = 8, .name = "f" });
            return false;
        }
        fn blockMap(_: *anyopaque, _: Allocator, _: Object, _: u32, _: usize, _: *std.ArrayList(record.MapRecordView)) SourceError!bool {
            return false;
        }
    };
    var hs: HotDirSource = .{ .holder = &h, .io = io };
    const src: RecordSource = .{ .ctx = &hs, .inode = &HotDirSource.inode, .xattrs = &HotDirSource.xattrs, .dentries = &HotDirSource.dentries, .blockMap = &HotDirSource.blockMap };
    const scratch = try testing.allocator.alloc(u8, frame.CONTROL_CAP);
    defer testing.allocator.free(scratch);

    const rep = try h.serveGrant(io, .{ .client = 9, .object = 55, .wants_dentries = true, .wants_records = false, .after = 0, .xattr_after = "" }, src, scratch);
    try testing.expect(rep == .granted);
    try testing.expectEqual(@as(u32, 2), hs.calls);
    try testing.expect(hs.max_on_second < hs.max_on_first);
}

test "serveGrant bounded fair yield breaks livelock under a continuous commit storm without blocking passBegin past 500 us" {
    const io = testing.io;
    var h = try Holder.init(testing.allocator, io, 1, LeaseOracle.none, 16, 4);
    defer h.deinit();

    // 1. Bounded-yield proof: even if a builder stalls forever (modeling a
    //    `resident_waiters` wait), `passBegin` proceeds within ~1 ms, never deadlocks.
    var parked = false;
    try testing.expect(try h.gate.enterBuild(io, 65, clock.monotonicNs() + ns_per_s, &parked));
    const py0 = clock.monotonicNs();
    try h.gate.passBegin(io, &.{65});
    const py_ms = (clock.monotonicNs() - py0) / ns_per_ms;
    h.gate.settle(io, &.{65});
    h.gate.exitBuild(io, 65);
    try testing.expect(py_ms < 50);

    // 2. Livelock-freedom proof: under a zero-pause tight storm of commits on
    //    object 66, a 100 us `buildPage` completes promptly instead of livelocking.
    const Storm = struct {
        holder: *Holder,
        io: Io,
        stop: std.atomic.Value(bool) = .init(false),
        passes: std.atomic.Value(u32) = .init(0),

        fn push(_: *anyopaque, _: ClientId, _: u64, _: []const Object, _: RecallNames) PushVerdict {
            return .acked;
        }
        fn run(self: *@This()) void {
            while (!self.stop.load(.acquire)) {
                _ = self.holder.recallAndWait(self.io, &.{66}, .{}, .{ .ctx = self, .push = &push }) catch unreachable;
                self.holder.settle(self.io, &.{66});
                _ = self.passes.fetchAdd(1, .release);
            }
        }
    };
    const FastSource = struct {
        fn inode(_: *anyopaque, _: Object) SourceError!?record.InodeValue {
            return .{ .mode = 0o040755, .nlink = 2, .size = 0 };
        }
        fn xattrs(_: *anyopaque, _: Allocator, _: Object, _: *std.ArrayList(XattrRec)) SourceError!void {}
        fn dentries(_: *anyopaque, arena: Allocator, _: Object, _: u64, _: usize, out: *std.ArrayList(DirRec)) SourceError!bool {
            const ts: std.os.linux.timespec = .{ .sec = 0, .nsec = 100_000 };
            _ = std.os.linux.nanosleep(&ts, null);
            try out.append(arena, .{ .cookie = 10, .child_ino = 500, .file_type = 8, .name = "f" });
            return false;
        }
        fn blockMap(_: *anyopaque, _: Allocator, _: Object, _: u32, _: usize, _: *std.ArrayList(record.MapRecordView)) SourceError!bool {
            return false;
        }
    };
    var storm: Storm = .{ .holder = &h, .io = io };
    const th = try std.Thread.spawn(.{}, Storm.run, .{&storm});
    defer {
        storm.stop.store(true, .release);
        th.join();
    }
    while (storm.passes.load(.acquire) < 5) std.Thread.yield() catch {};

    var dummy: u8 = 0;
    const src: RecordSource = .{ .ctx = &dummy, .inode = &FastSource.inode, .xattrs = &FastSource.xattrs, .dentries = &FastSource.dentries, .blockMap = &FastSource.blockMap };
    const scratch = try testing.allocator.alloc(u8, frame.CONTROL_CAP);
    defer testing.allocator.free(scratch);

    const t0 = clock.monotonicNs();
    const rep = try h.serveGrant(io, .{ .client = 9, .object = 66, .wants_dentries = true, .wants_records = false, .after = 0, .xattr_after = "" }, src, scratch);
    const dt_ms = (clock.monotonicNs() - t0) / ns_per_ms;
    try testing.expect(rep == .granted);
    try testing.expect(dt_ms < 500);
}

test "serveGrantBatch fallback never unregisters a pre-existing live grant or §AG.2 kernel pin" {
    const io = testing.io;
    var h = try Holder.init(testing.allocator, io, 1, LeaseOracle.none, 16, 4);
    defer h.deinit();
    h.setKernelPin(io, 60 * ns_per_s);

    const S = struct {
        recalled: u32 = 0,
        fn inode(_: *anyopaque, _: Object) SourceError!?record.InodeValue {
            return .{ .mode = 0o040755, .nlink = 5, .size = 0 };
        }
        fn xattrs(_: *anyopaque, _: Allocator, _: Object, _: *std.ArrayList(XattrRec)) SourceError!void {}
        fn dentries(_: *anyopaque, _: Allocator, _: Object, _: u64, _: usize, _: *std.ArrayList(DirRec)) SourceError!bool {
            return false;
        }
        fn blockMap(_: *anyopaque, _: Allocator, _: Object, _: u32, _: usize, _: *std.ArrayList(record.MapRecordView)) SourceError!bool {
            return false;
        }
        fn push(ctx: *anyopaque, _: ClientId, _: u64, _: []const Object, _: RecallNames) PushVerdict {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.recalled += 1;
            return .acked;
        }
    };
    var s: S = .{};
    const src: RecordSource = .{ .ctx = &s, .inode = &S.inode, .xattrs = &S.xattrs, .dentries = &S.dentries, .blockMap = &S.blockMap };
    const scratch = try testing.allocator.alloc(u8, frame.CONTROL_CAP);
    defer testing.allocator.free(scratch);

    // 1) Client 9 holds a LIVE grant on object 65 (e.g. a directory with nlink=5).
    const g1 = try h.serveGrant(io, .{ .client = 9, .object = 65, .wants_dentries = true, .wants_records = true, .after = 0, .xattr_after = "" }, src, scratch);
    try testing.expect(g1 == .granted);
    try testing.expect(h.heldLive(65));

    // 2) While a pass is in flight on object 65, a concurrent `serveGrantBatch([65, 66])`
    //    hits `.fallback_retract` for 65 while granting 66 (freshly inserted).
    try h.gate.passBegin(io, &.{65});
    const batch = try h.serveGrantBatch(io, 9, &.{ 65, 66 }, src, scratch, null, null);
    h.gate.settle(io, &.{65});
    try testing.expect(batch == .page);

    // Client 9's pre-existing LIVE grant on 65 MUST still be registered so the next
    // write recalls it (previously `unregisterLocked` silently dropped 65!).
    try testing.expect(h.heldLive(65));
    try testing.expect(h.heldLive(66));
    _ = try h.recallAndWait(io, &.{65}, .{}, .{ .ctx = &s, .push = &S.push });
    h.settle(io, &.{65});
    try testing.expectEqual(@as(u32, 1), s.recalled);

    // 3) Object 65 is now §AG.2 pinned-recalled (`recalled_until_ns != 0`, !heldLive).
    //    A fallback batch must restore its pin rather than unregistering it!
    try testing.expect(!h.heldLive(65));
    try h.gate.passBegin(io, &.{65});
    _ = try h.serveGrantBatch(io, 9, &.{65}, src, scratch, null, null);
    h.gate.settle(io, &.{65});
    try testing.expect(!h.heldLive(65));
    _ = try h.recallAndWait(io, &.{65}, .{}, .{ .ctx = &s, .push = &S.push });
    h.settle(io, &.{65});
    try testing.expectEqual(@as(u32, 2), s.recalled);
}
