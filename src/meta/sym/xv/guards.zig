//! TRAVELLING 4a GUARDS (charter §2 lock order, §5.5 "Cross-owner
//! namespace ops"; `docs/porting/sym_tokens_intents_striping.md` §2.4):
//! two laws — (1) ONE table, one canonical `lockMany`: every key whose
//! lock lives in THIS process's table rides the one stripe-canonical
//! acquisition; a key in another holder's table is one `XvGuards` to that
//! holder, served by the same `lockMany` in ITS table and PARKED under the
//! op's scope until `XvRelease`; (2) tables in ASCENDING appender-id
//! order — "a waiter for table T holds only tables < T and the wait-for
//! graph over tables is acyclic". A served STEP under a scope that COVERS
//! its stripes applies with the parked guards (`Covered`); else it takes
//! the step's keys (`Take`) — coverage by `(class, stripe)` SET, never by
//! key (`dlm.Manager.covers`), so a scope that parked unrelated keys never
//! lets a step apply unguarded.
//!
//! The served acquisition NEVER PARKS (decision 0003 §Q): a served ask
//! parked on a stripe another parked scope of the SAME initiator holds
//! waits on that scope's release — when the listener served one frame at
//! a time per connection the release queued behind the parked serve
//! itself (found by the shared hot directory row: the holder's migration
//! and its own creates into one stripe wedged the session until the grace
//! belt); the session's lanes (§AM) bound that to one lane, and a parked
//! ask would still hold its initiator's op for nothing. The holder takes the
//! set in the TRY form and answers `Busy` on contention; the initiator
//! retries the ask on its own thread with a doubling backoff under the
//! wire's reply bound — the patience a parked ask had, spent where it
//! blocks nobody.
//!
//! The holder's lease-expiry sweep is the backstop: a scope is kept while
//! its client is a LIVE member, released the sweep after the owner
//! evicts it (`xv_cross_owner_guards_swept_dead` — a dead member's locks
//! at every holder go with its lease, charter §5.9: before it every op on
//! those stripes waited, and the session serving them with it); a client
//! the owner does not know keeps the grace window `T_owner` as the belt
//! (the tripwire). The verdict is the membership owner's: its roster on
//! the manager, its census on a joiner (`membership/census_view.zig`).
//! PORTABLE.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const counters = @import("../../../core/counters.zig");
const errors = @import("../../../core/errors.zig");
const clock = @import("../../../core/clock.zig");
const checksum = @import("../../../core/checksum.zig");
const sync = @import("../../../sync/sync.zig");
const verbs = @import("../../../wire/verbs.zig");
const service = @import("../../../wire/service.zig");
const codec = @import("../../../wire/codec.zig");
const dlm = @import("../../dlm.zig");
const route_table = @import("../../routing/route_table.zig");
const lock_order = @import("../../../sync/lock_order.zig");
const token_cache = @import("../tokens/token_cache.zig");
const token_table = @import("../tokens/token_table.zig");

const assert = std.debug.assert;

pub const Link = token_cache.Link;
pub const Scope = u64;
pub const AppenderId = u32;

/// Local `dlm.Manager` locks are keyed by effective (key-space) ino —
/// matching `kv_fs` and `fsck` — while `xv` plans and wire frames carry
/// global inos. Translating every global ino before touching `dlm.Manager`
/// guarantees local ops and cross-owner ops on non-slot-0 directories contend
/// on the exact same stripe.
pub fn dlmKey(ino: u64) u64 {
    return if (route_table.isRoutable(ino)) route_table.effectiveIno(ino) else ino;
}

pub const stats = struct {
    /// `XvGuards` asks sent (one per foreign holder table per op).
    pub var xv_cross_owner_guard_rpcs: counters.ShardedCounter = .{};
    /// A holder answered `StaleHolderView`: every key's slot re-resolved.
    pub var xv_cross_owner_guard_stale_reresolves: counters.ShardedCounter = .{};
    /// Scopes parked at this holder (served `XvGuards`).
    pub var xv_cross_owner_guards_parked: counters.ShardedCounter = .{};
    /// A parked scope released by the sweep because the membership owner
    /// lists its client DEAD (evicted, or absent outside the grace window):
    /// the §5.9 path — a dead member's locks go with its lease.
    pub var xv_cross_owner_guards_swept_dead: counters.ShardedCounter = .{};
    /// A parked scope released by the grace belt alone — a client the
    /// owner does not know, aged past `T_owner`, never released by its
    /// client: must stay 0.
    pub var xv_cross_owner_guard_expiries: counters.Tripwire = .init("xv_cross_owner_guard_expiries");
    /// Served steps that applied under the scope's parked guards.
    pub var xv_cross_owner_steps_covered: counters.ShardedCounter = .{};
    /// Served steps that took their own guards (the scope did not cover).
    pub var xv_cross_owner_steps_took_guards: counters.ShardedCounter = .{};
    /// The round trip of a guard ask.
    pub var xv_cross_owner_guard_rtt_ns: counters.ShardedLatencyHistogram = .{};
    /// Served asks answered `Busy` (a stripe held in this table): the
    /// initiator retries, the session serves on.
    pub var xv_cross_owner_guards_contended: counters.ShardedCounter = .{};
    /// Asks the initiator retried after a `Busy`.
    pub var xv_cross_owner_guard_retries: counters.ShardedCounter = .{};
    /// Asks given up after the contention bound (`GuardRefused`).
    pub var xv_cross_owner_guard_contention_refusals: counters.ShardedCounter = .{};
};

/// Bounded wait at the holder when serving `XvGuards` (`ParkedScopes.serve`):
/// 5 ms is 10-50x a local metadata commit (so active shared readers finish and
/// yield via `RwLock`'s write-preference instead of starving a remote exclusive
/// ask indefinitely), while staying 2,000x under the wire reply bound so a wire
/// thread never wedges.
pub const SERVE_GUARD_WAIT_NS: u64 = 5 * std.time.ns_per_ms;

/// The initiator's backoff after a `Busy` ask: starts at 200 µs (a stripe
/// is held for a plan's local steps — tens to hundreds of microseconds),
/// doubling to 16 ms (a holder's commit under device pressure), under the
/// wire's reply bound — the patience a parked ask had before the holder
/// stopped parking.
pub const GUARD_RETRY_BACKOFF_MIN_US: u64 = 200;
pub const GUARD_RETRY_BACKOFF_MAX_US: u64 = 16_000;
pub const GUARD_CONTENTION_BOUND_MS: u64 = @import("../../../wire/session.zig").DIAL_TIMEOUT_MS;

/// Lower 40 bits hold the per-mount sequence; upper 24 bits hold the
/// nonzero `(own_id mod (2^24 - 1)) + 1` tag so distinct appenders starting at
/// `seq = 0` never mint colliding scopes (and 0 stays reserved for "no scope").
pub const SCOPE_SEQ_BITS: u6 = 40;
const SCOPE_TAG_BITS: u6 = 24;
const SCOPE_SEQ_MASK: u64 = (@as(u64, 1) << SCOPE_SEQ_BITS) - 1;
const SCOPE_TAG_MOD: u64 = (@as(u64, 1) << SCOPE_TAG_BITS) - 1;

comptime {
    assert(@as(usize, SCOPE_SEQ_BITS) + @as(usize, SCOPE_TAG_BITS) == @bitSizeOf(Scope));
}

pub fn mintScopeFor(own_id: AppenderId, seq: u64) Scope {
    const high: u64 = (@as(u64, own_id) % SCOPE_TAG_MOD) + 1;
    return (high << SCOPE_SEQ_BITS) | (seq & SCOPE_SEQ_MASK);
}

/// `mint_guard_scope = seq & 2^40−1 | 2^40`: nonzero by construction (0 on
/// the wire = "no scope travelled").
pub fn mintScope(seq: u64) Scope {
    return mintScopeFor(0, seq);
}

/// `stuck_grace = T_owner`: a client the owner does not know keeps the
/// grace window as the belt.
pub const SCOPE_GRACE_NS: u64 = token_table.T_OWNER_NS;

/// A holder re-resolves on a stale view at most this many times: one
/// legal move + one re-move; a third stale answer is the retryable class.
pub const STALE_HOLDER_RETRIES: u32 = 2;

pub const Error = error{ OutOfMemory, PlanTooLarge, GuardRefused, HolderUnreachable, StaleHolderView };

/// The served acquisition's refusal: a stripe of the ask is held in this
/// table (`Busy` on the wire; the initiator retries).
pub const ServeError = error{ OutOfMemory, PlanTooLarge, Contended };

// ---------------------------------------------------------------------------
// The holder's parked scopes.
// ---------------------------------------------------------------------------

const Parked = struct {
    client: u64,
    set: dlm.WideGuardSet,
    since_ns: u64,
    /// Global ino marked `nlink == 0` under this parked scope (e.g. a
    /// cross-owner rename destination) whose corpse check runs once the
    /// scope releases (after commit or compensation).
    corpse_ino: u64 = 0,
};

/// Callback invoked after a parked scope carrying a `nlink == 0` inode drops
/// its guards (decision 0003 §DH.13(d)).
pub const CorpseSink = struct {
    ctx: *anyopaque,
    note: *const fn (ctx: *anyopaque, global_ino: u64) void,
};

pub const ServeGuards = enum { covered, take };

/// The membership owner's word on a scope's client: `live` keeps the
/// scope, `dead` (evicted, or absent outside the owner's grace window)
/// releases it now, `unknown` (no owner view) leaves the grace belt.
pub const Verdict = enum { live, dead, unknown };

/// Who the holder asks whether a client is a live member (the membership
/// owner's verdict: its roster on the manager, its census on a joiner;
/// null = in-process contracts: every client is unknown). `since_ns` is
/// the instant the scope parked — the client was in contact then, so
/// only a word NEWER than it may call the client's absence a death.
pub const Liveness = struct {
    ctx: *anyopaque,
    verdict: *const fn (ctx: *anyopaque, client: u64, since_ns: u64, now_ns: u64) Verdict,
};

/// A scope's client key: the peer's token client id (`hash64` of its 16 B
/// member id — the identity's 12 B peer id, zero-padded), the SAME key the
/// token holder's lease oracle is asked about, so one membership verdict
/// serves both sweeps (`wire_plane.clientIdOf(shard.writerMemberId(..))`
/// ties to it). A session without a proven peer is client 0.
pub fn clientOf(peer: ?verbs.WireIdentity) u64 {
    const p = peer orelse return 0;
    var id: [16]u8 = @splat(0);
    @memcpy(id[0..12], &p.peerId());
    return checksum.hash64(&id);
}

pub const ScopeKey = struct {
    client: u64,
    scope: Scope,
};

pub const ParkedScopes = struct {
    gpa: Allocator,
    io: Io,
    locks: *dlm.Manager,
    lock: sync.Mutex = .init,
    map: std.AutoHashMapUnmanaged(ScopeKey, Parked) = .empty,
    liveness: ?Liveness = null,
    /// Optional corpse sink invoked after a scope carrying `corpse_ino` releases.
    on_corpse: ?CorpseSink = null,
    /// The grace window an UNKNOWN client's scope keeps: the plane's
    /// `T_owner` once bound (the owner's eviction clock — a client it
    /// never listed cannot be evicted, so its scope lives one lease).
    grace_ns: u64 = SCOPE_GRACE_NS,
    /// Bounded wait per `serve` call before returning `error.Contended`.
    serve_wait_ns: u64 = SERVE_GUARD_WAIT_NS,

    pub fn init(gpa: Allocator, io: Io, locks: *dlm.Manager) ParkedScopes {
        return .{ .gpa = gpa, .io = io, .locks = locks };
    }

    pub fn deinit(self: *ParkedScopes) void {
        var it = self.map.valueIterator();
        while (it.next()) |p| p.set.release(self.io);
        self.map.deinit(self.gpa);
    }

    /// The owner's word bound (the wire plane's start) or withdrawn (its
    /// stop, before the oracle goes) under the sweep's lock.
    pub fn bindLiveness(self: *ParkedScopes, liveness: ?Liveness, grace_ns: u64) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.liveness = liveness;
        self.grace_ns = grace_ns;
    }

    /// Serve `XvGuards`: the TRY `lockMany` in THIS table of the requests
    /// the scope does not already cover (a second call under one scope
    /// must never wait behind itself), parked under `scope`; a held stripe
    /// is `Contended` — nothing taken, the session serves on.
    pub fn serve(self: *ParkedScopes, scope: Scope, client: u64, inodes: []const dlm.InodeReq, dentries: []const dlm.DentryReq) ServeError!void {
        assert(scope != 0);
        // Which requests are already covered? Judged under the map lock,
        // taken OUTSIDE it (the acquisition parks).
        var need_i: [dlm.wide_requests]dlm.InodeReq = undefined;
        var ni: usize = 0;
        var need_d: [dlm.wide_requests]dlm.DentryReq = undefined;
        var nd: usize = 0;
        const key: ScopeKey = .{ .client = client, .scope = scope };
        {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            const existing = self.map.getPtr(key);
            for (inodes) |r| {
                const kr: dlm.InodeReq = .{ .ino = dlmKey(r.ino), .mode = r.mode };
                if (existing) |p| if (self.locks.covers(dlm.wide_requests, &p.set, &.{kr}, &.{})) continue;
                if (ni == need_i.len) return error.PlanTooLarge;
                need_i[ni] = kr;
                ni += 1;
            }
            for (dentries) |r| {
                const kr: dlm.DentryReq = .{ .parent = dlmKey(r.parent), .name = r.name, .mode = r.mode };
                if (existing) |p| if (self.locks.covers(dlm.wide_requests, &p.set, &.{}, &.{kr})) continue;
                if (nd == need_d.len) return error.PlanTooLarge;
                need_d[nd] = kr;
                nd += 1;
            }
        }
        if (ni == 0 and nd == 0) return;
        const maybe_set = (if (self.serve_wait_ns == 0)
            self.locks.tryLockManyWide(self.io, need_i[0..ni], need_d[0..nd])
        else
            self.locks.tryLockManyWideUntil(self.io, need_i[0..ni], need_d[0..nd], clock.monotonicNs() + self.serve_wait_ns)) catch return error.PlanTooLarge;
        var set = maybe_set orelse {
            stats.xv_cross_owner_guards_contended.inc();
            return error.Contended;
        };
        // The set is the parked scope's from here: `XvRelease` or the
        // sweep releases it on whichever serving lane or thread runs them,
        // so this frame's lock-order ledger lets go of it now (the
        // conveyor's hand-off; a release on a thread that never recorded
        // the acquisition is a no-op).
        lock_order.handedOff(.object);
        errdefer set.release(self.io);
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const gop = self.map.getOrPut(self.gpa, key) catch return error.OutOfMemory;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .client = client, .set = set, .since_ns = clock.monotonicNs() };
            stats.xv_cross_owner_guards_parked.inc();
            return;
        }
        // Merge: the parked set grows by the stripes just taken (bounded
        // by the wide capacity — the plan bound shared with the intent).
        const p = gop.value_ptr;
        for (set.slice()) |g| {
            if (p.set.len == p.set.guards.len) return error.PlanTooLarge;
            p.set.guards[p.set.len] = g;
            p.set.len += 1;
        }
    }

    /// Attach a `nlink == 0` candidate corpse to a parked scope so its destroy
    /// check runs once the scope releases (never mid-rename before a possible
    /// compensation). Returns false if no matching scope is parked.
    pub fn noteCorpse(self: *ParkedScopes, client: u64, scope: Scope, global_ino: u64) bool {
        if (scope == 0 or global_ino == 0) return false;
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const p = self.map.getPtr(.{ .client = client, .scope = scope }) orelse return false;
        p.corpse_ino = global_ino;
        return true;
    }

    /// `XvRelease`: the client's scope's guards drop; false when nothing was parked.
    pub fn release(self: *ParkedScopes, client: u64, scope: Scope) bool {
        self.lock.lockUncancelable(self.io);
        const entry = self.map.fetchRemove(.{ .client = client, .scope = scope });
        self.lock.unlock(self.io);
        var e = entry orelse return false;
        e.value.set.release(self.io);
        if (e.value.corpse_ino != 0) if (self.on_corpse) |sc| sc.note(sc.ctx, e.value.corpse_ino);
        return true;
    }

    /// The served step's verdict: the client's scope covers every request ⇒
    /// apply with the parked guards; else take the step's own.
    pub fn verdict(self: *ParkedScopes, client: u64, scope: Scope, inodes: []const dlm.InodeReq, dentries: []const dlm.DentryReq) ServeGuards {
        if (scope == 0) return .take;
        if (inodes.len > dlm.wide_requests or dentries.len > dlm.wide_requests) return .take;
        var ki: [dlm.wide_requests]dlm.InodeReq = undefined;
        for (inodes, 0..) |r, idx| ki[idx] = .{ .ino = dlmKey(r.ino), .mode = r.mode };
        var kd: [dlm.wide_requests]dlm.DentryReq = undefined;
        for (dentries, 0..) |r, idx| kd[idx] = .{ .parent = dlmKey(r.parent), .name = r.name, .mode = r.mode };
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const p = self.map.getPtr(.{ .client = client, .scope = scope }) orelse return .take;
        return if (self.locks.covers(dlm.wide_requests, &p.set, ki[0..inodes.len], kd[0..dentries.len])) .covered else .take;
    }

    /// The expiry sweep: a scope whose client the owner lists DEAD is
    /// released now (the §5.9 path); one whose client is unknown and aged
    /// past the grace window is released loud (the backstop); a live
    /// client's scope is kept however long its plan runs.
    pub fn sweepExpired(self: *ParkedScopes, now_ns: u64) u32 {
        const Doomed = struct { key: ScopeKey, dead: bool };
        var doomed: [64]Doomed = undefined;
        var n: usize = 0;
        {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            var it = self.map.iterator();
            while (it.next()) |e| {
                if (n == doomed.len) break;
                const v: Verdict = if (self.liveness) |l| l.verdict(l.ctx, e.value_ptr.client, e.value_ptr.since_ns, now_ns) else .unknown;
                switch (v) {
                    .live => {},
                    .dead => {
                        doomed[n] = .{ .key = e.key_ptr.*, .dead = true };
                        n += 1;
                    },
                    .unknown => if (now_ns -| e.value_ptr.since_ns > self.grace_ns) {
                        doomed[n] = .{ .key = e.key_ptr.*, .dead = false };
                        n += 1;
                    },
                }
            }
        }
        for (doomed[0..n]) |d| if (self.release(d.key.client, d.key.scope)) {
            if (d.dead) stats.xv_cross_owner_guards_swept_dead.inc() else stats.xv_cross_owner_guard_expiries.fire("a parked guard scope outlived its client");
        };
        return @intCast(n);
    }

    pub fn count(self: *ParkedScopes) usize {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.map.count();
    }

    pub fn isParkedFor(self: *ParkedScopes, client: u64, scope: Scope) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.map.contains(.{ .client = client, .scope = scope });
    }

    pub fn isParked(self: *ParkedScopes, scope: Scope) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        var it = self.map.keyIterator();
        while (it.next()) |k| if (k.scope == scope) return true;
        return false;
    }
};

/// The holder's wire face for the two guard verbs.
pub const GuardsService = struct {
    parked: *ParkedScopes,
    volume: u16,

    pub fn register(self: *GuardsService, svc: *service.Service) void {
        svc.register(.xv_guards, .{ .ctx = self, .serve = &serveGuards });
        svc.register(.xv_release, .{ .ctx = self, .serve = &serveRelease });
    }

    fn serveGuards(ctx: *anyopaque, req: *const service.Request, _: []u8) service.Answer {
        const self: *GuardsService = @ptrCast(@alignCast(ctx));
        const r = req.payload.xv_guards;
        if (r.head.volume != self.volume) return service.Answer.rejected("xv_guards names a volume this node does not hold");
        var inodes: [dlm.wide_requests]dlm.InodeReq = undefined;
        for (r.inodes, 0..) |w, i| inodes[i] = .{ .ino = w.ino, .mode = if (w.exclusive != 0) .exclusive else .shared };
        var dents: [dlm.wide_requests]dlm.DentryReq = undefined;
        var nd: usize = 0;
        var it = r.dentries();
        while (it.next()) |d| : (nd += 1) dents[nd] = .{ .parent = d.head.parent, .name = d.name, .mode = if (d.head.exclusive != 0) .exclusive else .shared };
        self.parked.serve(r.head.scope, clientOf(req.peer), inodes[0..r.inodes.len], dents[0..nd]) catch |e| return switch (e) {
            error.PlanTooLarge => service.Answer.rejected("xv_guards plan past the wide bound"),
            error.OutOfMemory => service.Answer.refused(error.OutOfMemory, "out of memory parking the scope"),
            error.Contended => .{ .status = .{ .status = .busy, .err = error.Busy, .reason = "a stripe of the ask is held in this table" } },
        };
        return .{ .ok = .{ .xv_guards = .fresh } };
    }

    fn serveRelease(ctx: *anyopaque, req: *const service.Request, _: []u8) service.Answer {
        const self: *GuardsService = @ptrCast(@alignCast(ctx));
        const r = req.payload.xv_release;
        const was = self.parked.release(clientOf(req.peer), r.scope);
        return .{ .ok = .{ .xv_release = if (was) .fresh else .replay } };
    }
};

// ---------------------------------------------------------------------------
// The initiator's acquisition.
// ---------------------------------------------------------------------------

/// Whose table a key's lock lives in.
pub const Table = union(enum) {
    local,
    remote: struct { holder: AppenderId, link: Link },
    /// The holder has no bound endpoint: the ask is refused retryable.
    unreachable_: AppenderId,
};

/// The resolver of a GLOBAL ino's table (the slot's holder).
pub const Tables = struct {
    ctx: *anyopaque,
    tableOf: *const fn (ctx: *anyopaque, global_ino: u64) Table,
};

const Remote = struct { holder: AppenderId, link: Link, released: bool = false };

/// A held travelling set: the local canonical set (the WIDE shape — the
/// one-intent striped `rmdir` holds `I{D}` + every `I{D_i}` + every
/// marker here when the stripes are ours) plus one parked scope per
/// remote table; released in reverse (the remote releases are
/// fire-and-forget — the holder's sweep is the belt).
pub const Travelling = struct {
    io: Io,
    scope: Scope,
    volume: u16,
    local: dlm.WideGuardSet = .{},
    remotes: std.ArrayListUnmanaged(Remote) = .empty,

    pub fn markRemoteReleased(self: *Travelling, holder: AppenderId) void {
        for (self.remotes.items) |*r| {
            if (r.holder == holder) r.released = true;
        }
    }

    pub fn release(self: *Travelling, gpa: Allocator) void {
        self.local.release(self.io);
        for (self.remotes.items) |r| {
            if (r.released) continue;
            _ = r.link.call(r.link.ctx, .{ .xv_release = .{ .volume = self.volume, .reserved = 0, .reserved2 = 0, .scope = self.scope, .ino = 0 } }) catch {};
        }
        self.remotes.deinit(gpa);
    }

    pub fn remoteCount(self: *const Travelling) usize {
        return self.remotes.items.len;
    }
};

pub const AcquireArgs = struct {
    own_id: AppenderId,
    volume: u16,
    scope: Scope,
    inodes: []const dlm.InodeReq,
    dentries: []const dlm.DentryReq,
    /// Unlink's discovery phase acquires NO foreign table (the op pays ONE
    /// round trip per holder, at its full acquisition).
    discovery: bool = false,
};

/// Acquire the op's set across tables in ascending appender-id order: the
/// local table at `own_id`'s rank, each remote set ONE `XvGuards`.
/// On remote `Busy` (`error.Contended`), releases ALL already-acquired local
/// and remote guards BEFORE sleeping backoff so no node ever holds local DLM
/// locks across a contention backoff loop (preventing 10 s AB-BA stalls and
/// `lock_ticked_reregisters` storms).
pub fn acquire(gpa: Allocator, io: Io, locks: *dlm.Manager, tables: Tables, a: AcquireArgs) Error!Travelling {
    assert(a.scope != 0);
    // The distinct tables, ascending by appender id.
    var ids: [dlm.wide_requests * 2]AppenderId = undefined;
    var links: [dlm.wide_requests * 2]?Link = undefined;
    var n: usize = 0;
    var has_local = false;
    for (a.inodes) |r| try noteTable(tables, r.ino, a.own_id, &ids, &links, &n, &has_local);
    for (a.dentries) |r| try noteTable(tables, r.parent, a.own_id, &ids, &links, &n, &has_local);
    sortTables(ids[0..n], links[0..n]);

    const t0 = clock.monotonicNs();
    const deadline = t0 + GUARD_CONTENTION_BOUND_MS * std.time.ns_per_ms;
    var backoff_us: u64 = GUARD_RETRY_BACKOFF_MIN_US;
    var counted_rpc = false;

    while (true) {
        if (try acquireOnce(gpa, io, locks, tables, a, ids[0..n], links[0..n], has_local, &counted_rpc)) |t| {
            return t;
        }
        const now = clock.monotonicNs();
        if (now >= deadline) {
            stats.xv_cross_owner_guard_contention_refusals.inc();
            return error.GuardRefused;
        }
        stats.xv_cross_owner_guard_retries.inc();
        // Per-scope jitter (+0..25%) breaks lock-step contention between peers.
        const jitter = (backoff_us >> 2) * ((a.scope ^ (now >> 10)) & 3) / 3;
        const wait_us = @min(backoff_us + jitter, (deadline - now) / std.time.ns_per_us + 1);
        io.sleep(.fromMicroseconds(@intCast(wait_us)), .awake) catch {};
        backoff_us = @min(backoff_us * 2, GUARD_RETRY_BACKOFF_MAX_US);
    }
}

/// One pass across `ids[0..n]`. Returns `null` (with ALL acquired local and
/// remote guards already released!) if any remote table answered `Busy`.
fn acquireOnce(
    gpa: Allocator,
    io: Io,
    locks: *dlm.Manager,
    tables: Tables,
    a: AcquireArgs,
    ids: []const AppenderId,
    links: []const ?Link,
    has_local: bool,
    counted_rpc: *bool,
) Error!?Travelling {
    var t: Travelling = .{ .io = io, .scope = a.scope, .volume = a.volume };
    errdefer t.release(gpa);
    var local_taken = false;
    for (ids, links) |id, link_opt| {
        if (a.discovery and id != a.own_id) continue;
        if (has_local and !local_taken and a.own_id < id) {
            t.local = try lockLocal(locks, io, tables, a);
            local_taken = true;
        }
        if (id == a.own_id) continue;
        const link = link_opt orelse return error.HolderUnreachable;
        const ok = try askRemoteOnce(gpa, &t, tables, a, id, link, counted_rpc);
        if (!ok) {
            t.release(gpa);
            return null;
        }
    }
    if (has_local and !local_taken) t.local = try lockLocal(locks, io, tables, a);
    return t;
}

fn noteTable(tables: Tables, ino: u64, own: AppenderId, ids: []AppenderId, links: []?Link, n: *usize, has_local: *bool) Error!void {
    switch (tables.tableOf(tables.ctx, ino)) {
        .local => {
            has_local.* = true;
            try pushId(ids, links, n, own, null);
        },
        .remote => |r| try pushId(ids, links, n, r.holder, r.link),
        .unreachable_ => return error.HolderUnreachable,
    }
}

fn pushId(ids: []AppenderId, links: []?Link, n: *usize, id: AppenderId, link: ?Link) Error!void {
    for (ids[0..n.*]) |x| if (x == id) return;
    if (n.* == ids.len) return error.PlanTooLarge;
    ids[n.*] = id;
    links[n.*] = link;
    n.* += 1;
}

fn sortTables(ids: []AppenderId, links: []?Link) void {
    // Insertion sort: ≤ a handful of tables per op.
    var i: usize = 1;
    while (i < ids.len) : (i += 1) {
        var j = i;
        while (j > 0 and ids[j - 1] > ids[j]) : (j -= 1) {
            std.mem.swap(AppenderId, &ids[j - 1], &ids[j]);
            std.mem.swap(?Link, &links[j - 1], &links[j]);
        }
    }
}

fn lockLocal(locks: *dlm.Manager, io: Io, tables: Tables, a: AcquireArgs) Error!dlm.WideGuardSet {
    var inodes: [dlm.wide_requests]dlm.InodeReq = undefined;
    var ni: usize = 0;
    var dents: [dlm.wide_requests]dlm.DentryReq = undefined;
    var nd: usize = 0;
    for (a.inodes) |r| if (tables.tableOf(tables.ctx, r.ino) == .local) {
        if (ni == inodes.len) return error.PlanTooLarge;
        inodes[ni] = .{ .ino = dlmKey(r.ino), .mode = r.mode };
        ni += 1;
    };
    for (a.dentries) |r| if (tables.tableOf(tables.ctx, r.parent) == .local) {
        if (nd == dents.len) return error.PlanTooLarge;
        dents[nd] = .{ .parent = dlmKey(r.parent), .name = r.name, .mode = r.mode };
        nd += 1;
    };
    return locks.lockManyWide(io, inodes[0..ni], dents[0..nd]) catch return error.PlanTooLarge;
}

/// Send ONE `xv_guards` RPC to `holder`. Returns `false` on `error.Busy` so
/// the caller drops all held local/remote guards before backing off.
fn askRemoteOnce(gpa: Allocator, t: *Travelling, tables: Tables, a: AcquireArgs, holder: AppenderId, link: Link, counted_rpc: *bool) Error!bool {
    var inodes: [dlm.wide_requests]verbs.GuardInodeWire = undefined;
    var ni: usize = 0;
    var dbuf: [dlm.wide_requests * (16 + 256)]u8 = undefined;
    var db: codec.Builder = .init(&dbuf);
    var nd: u16 = 0;
    for (a.inodes) |r| switch (tables.tableOf(tables.ctx, r.ino)) {
        .remote => |x| if (x.holder == holder) {
            inodes[ni] = .{ .ino = r.ino, .exclusive = @intFromBool(r.mode == .exclusive), .reserved = @splat(0) };
            ni += 1;
        },
        else => {},
    };
    for (a.dentries) |r| switch (tables.tableOf(tables.ctx, r.parent)) {
        .remote => |x| if (x.holder == holder) {
            verbs.XvGuardsReq.encodeDentry(&db, .{ .head = .{ .parent = r.parent, .exclusive = @intFromBool(r.mode == .exclusive), .name_len = @intCast(r.name.len), .reserved = @splat(0) }, .name = r.name }) catch return error.PlanTooLarge;
            nd += 1;
        },
        else => {},
    };
    const t0 = clock.monotonicNs();
    if (!counted_rpc.*) {
        stats.xv_cross_owner_guard_rpcs.inc();
        counted_rpc.* = true;
    }
    const rep = link.call(link.ctx, .{ .xv_guards = .{ .head = .{ .volume = a.volume, .n_inodes = @intCast(ni), .n_dentries = nd, .reserved = 0, .scope = a.scope }, .inodes = inodes[0..ni], .dentries_bytes = db.written() } }) catch |e| {
        if (e == error.Busy) return false;
        // A refused or timed-out ask gets a fire-and-forget release behind it.
        _ = link.call(link.ctx, .{ .xv_release = .{ .volume = a.volume, .reserved = 0, .reserved2 = 0, .scope = a.scope, .ino = 0 } }) catch {};
        return switch (e) {
            error.StaleHolderView, error.SlotMoved => error.StaleHolderView,
            error.OutOfMemory => error.OutOfMemory,
            else => error.GuardRefused,
        };
    };
    stats.xv_cross_owner_guard_rtt_ns.record(clock.monotonicNs() -| t0);
    _ = rep.xv_guards;
    t.remotes.append(gpa, .{ .holder = holder, .link = link }) catch return error.OutOfMemory;
    return true;
}

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the parked scopes: a served XvGuards parks the holder's canonical set under the scope; a second ask under the scope skips covered stripes; the verdict is `covered` by (class, stripe) with the mode floor and `take` otherwise; release drops it; the sweep releases a DEAD client's scope at once (swept_dead, quiet), keeps a live client's however old, and lets an unknown client's go only past the grace window (the tripwire)" {
    const gpa = testing.allocator;
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    var parked = ParkedScopes.init(gpa, testing.io, &locks);
    defer parked.deinit();
    const scope = mintScope(5);
    try testing.expect(scope != 0 and scope & (1 << 40) != 0);
    try parked.serve(scope, 7, &.{.{ .ino = 10, .mode = .exclusive }}, &.{.{ .parent = 10, .name = "a", .mode = .exclusive }});
    try testing.expect(parked.isParked(scope));
    try testing.expectEqual(ServeGuards.covered, parked.verdict(7, scope, &.{.{ .ino = 10, .mode = .shared }}, &.{}));
    try testing.expectEqual(ServeGuards.take, parked.verdict(7, scope, &.{.{ .ino = 11, .mode = .shared }}, &.{}));
    try testing.expectEqual(ServeGuards.take, parked.verdict(7, 0, &.{}, &.{}));
    // A second ask under the scope: the covered stripe is not re-taken
    // (it would wait behind itself), the new one is.
    try parked.serve(scope, 7, &.{ .{ .ino = 10, .mode = .exclusive }, .{ .ino = 11, .mode = .shared } }, &.{});
    try testing.expectEqual(ServeGuards.covered, parked.verdict(7, scope, &.{ .{ .ino = 10, .mode = .exclusive }, .{ .ino = 11, .mode = .shared } }, &.{}));
    try testing.expectEqual(ServeGuards.take, parked.verdict(7, scope, &.{.{ .ino = 11, .mode = .exclusive }}, &.{}));
    try testing.expect(parked.release(7, scope));
    try testing.expect(!parked.release(7, scope));
    try testing.expectEqual(@as(usize, 0), parked.count());
    // The stripes are free again.
    var s = (try locks.tryLockMany(testing.io, &.{.{ .ino = dlmKey(10), .mode = .exclusive }}, &.{})).?;
    s.release(testing.io);
    // The sweep by the owner's word: client 7 live, 9 dead, 11 unknown.
    const Owner = struct {
        fn verdict(_: *anyopaque, client: u64, _: u64, _: u64) Verdict {
            return switch (client) {
                7 => .live,
                9 => .dead,
                else => .unknown,
            };
        }
    };
    var marker: u8 = 0;
    parked.liveness = .{ .ctx = &marker, .verdict = &Owner.verdict };
    try parked.serve(mintScope(6), 7, &.{.{ .ino = 20, .mode = .exclusive }}, &.{});
    try parked.serve(mintScope(7), 9, &.{.{ .ino = 21, .mode = .exclusive }}, &.{});
    try parked.serve(mintScope(8), 11, &.{.{ .ino = 22, .mode = .exclusive }}, &.{});
    const exp0 = stats.xv_cross_owner_guard_expiries.load();
    const dead0 = stats.xv_cross_owner_guards_swept_dead.load();
    const now = clock.monotonicNs();
    // The dead client's scope goes at once and quietly; the live and the
    // unknown stay (both fresh).
    try testing.expectEqual(@as(u32, 1), parked.sweepExpired(now));
    try testing.expectEqual(dead0 + 1, stats.xv_cross_owner_guards_swept_dead.load());
    try testing.expectEqual(exp0, stats.xv_cross_owner_guard_expiries.load());
    try testing.expect(parked.isParked(mintScope(6)) and !parked.isParked(mintScope(7)) and parked.isParked(mintScope(8)));
    // Past the grace window the unknown client's scope is released loud;
    // the live client's is kept however old.
    stats.xv_cross_owner_guard_expiries.resetLogBudgetForTest();
    @import("../../../core/log.zig").testing.expectErrorLogs(1);
    try testing.expectEqual(@as(u32, 1), parked.sweepExpired(now + parked.grace_ns + 1));
    try @import("../../../core/log.zig").testing.expectAllFired();
    try testing.expectEqual(exp0 + 1, stats.xv_cross_owner_guard_expiries.load());
    try testing.expect(parked.isParked(mintScope(6)) and !parked.isParked(mintScope(8)));
    // Without an owner's view every client is unknown: the grace belt alone.
    parked.liveness = null;
    try testing.expectEqual(@as(u32, 0), parked.sweepExpired(now));
    try testing.expect(parked.isParked(mintScope(6)));
}

test "a served XvGuards hands its set to the parked scope (0003 §AM; the move matrix under serving lanes fired `lock_order_ledger_overflows`): the serving thread's lock-order ledger holds no 4a entry once the scope parked, and an `XvRelease` served on ANOTHER thread drops the stripes" {
    const gpa = testing.allocator;
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    var parked = ParkedScopes.init(gpa, testing.io, &locks);
    defer parked.deinit();
    const scope = mintScope(6);
    try parked.serve(scope, 7, &.{.{ .ino = 20, .mode = .exclusive }}, &.{.{ .parent = 20, .name = "b", .mode = .exclusive }});
    try testing.expect(parked.isParked(scope));
    try testing.expect(!lock_order.enabled or !lock_order.holds(.object));
    const Release = struct {
        fn run(p: *ParkedScopes, sc: Scope, was: *bool) void {
            was.* = p.release(7, sc);
        }
    };
    var was = false;
    const t = try std.Thread.spawn(.{}, Release.run, .{ &parked, scope, &was });
    t.join();
    try testing.expect(was);
    var again = (try locks.tryLockMany(testing.io, &.{.{ .ino = dlmKey(20), .mode = .exclusive }}, &.{})).?;
    again.release(testing.io);
}

test "clientOf: the token client id of the peer's member id — stable, distinct across two members, 0 for an unproven session" {
    const a: verbs.WireIdentity = .{ .node_token = 0x1111, .writer_id = 5, .mount_slot = 1, .reserved = 0 };
    const b: verbs.WireIdentity = .{ .node_token = 0x1111, .writer_id = 5, .mount_slot = 2, .reserved = 0 };
    // The incarnation (writer id) is not the member: one key per (node, mount slot).
    const a2: verbs.WireIdentity = .{ .node_token = 0x1111, .writer_id = 9, .mount_slot = 1, .reserved = 0 };
    try testing.expect(clientOf(a) != 0);
    try testing.expectEqual(clientOf(a), clientOf(a2));
    try testing.expect(clientOf(a) != clientOf(b));
    try testing.expectEqual(@as(u64, 0), clientOf(null));
}

test "distinct clients sending the same scope id never share or bypass each other's parked exclusive guards (multi-node fresh-mount scope_seq=0 collision)" {
    const gpa = testing.allocator;
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    var parked = ParkedScopes.init(gpa, testing.io, &locks);
    defer parked.deinit();
    const same_scope = mintScope(0);
    // Client 7 parks an exclusive guard on ino 10 under scope 0.
    try parked.serve(same_scope, 7, &.{.{ .ino = 10, .mode = .exclusive }}, &.{});
    // Client 8 sending the exact same raw scope value MUST contend on ino 10,
    // never reuse client 7's parked scope, never claim `.covered`, and never
    // release client 7's scope.
    try testing.expectError(error.Contended, parked.serve(same_scope, 8, &.{.{ .ino = 10, .mode = .exclusive }}, &.{}));
    try testing.expectEqual(ServeGuards.take, parked.verdict(8, same_scope, &.{.{ .ino = 10, .mode = .exclusive }}, &.{}));
    try testing.expectEqual(ServeGuards.covered, parked.verdict(7, same_scope, &.{.{ .ino = 10, .mode = .exclusive }}, &.{}));
    try testing.expect(!parked.release(8, same_scope));
    try testing.expect(parked.isParkedFor(7, same_scope));
    try testing.expect(parked.release(7, same_scope));
    try testing.expect(!parked.isParkedFor(7, same_scope));
    // Distinct appenders mint disjoint scopes from seq = 0.
    try testing.expect(mintScopeFor(0, 0) != mintScopeFor(1, 0));
    try testing.expect(mintScopeFor(1, 0) != mintScopeFor(2, 0));
    try testing.expect(mintScopeFor(1, 0) != 0 and mintScopeFor(2, 0) != 0);
}

test "guards.acquire drops local DLM guards on remote Busy before backing off (never deadlocks AB-BA) and ParkedScopes.serve acquires exclusive under continuous shared readers" {
    const gpa = testing.allocator;
    const io = testing.io;

    // 1) `acquire` drops local locks on remote `Busy`: a mock remote answers Busy
    //    until a concurrent local thread acquires and releases the local inode lock.
    //    Before the fix `acquire` held `t.local` across the whole 10 s backoff -> deadlock/timeout!
    var locks_a = try dlm.Manager.init(gpa, 64);
    defer locks_a.deinit();
    const MockRemote = struct {
        locks_a: *dlm.Manager,
        io: Io,
        unblocked: std.atomic.Value(bool) = .init(false),
        calls: std.atomic.Value(u32) = .init(0),
        peer_started: std.atomic.Value(bool) = .init(false),

        fn call(ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (req) {
                .xv_guards => {
                    _ = self.calls.fetchAdd(1, .acq_rel);
                    if (!self.unblocked.load(.acquire)) return error.Busy;
                    return .{ .xv_guards = .fresh };
                },
                .xv_release => return .{ .xv_release = .fresh },
                else => return error.Unexpected,
            }
        }
        fn tableOf(ctx: *anyopaque, ino: u64) Table {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return if (ino == 10) .local else .{ .remote = .{ .holder = 1, .link = .{ .ctx = self, .call = &call } } };
        }
        fn peerThread(self: *@This()) void {
            while (self.calls.load(.acquire) == 0) std.Thread.yield() catch {};
            self.peer_started.store(true, .release);
            // Must acquire local ino 10 exclusive DURING `acquire`'s Busy backoff!
            var g = self.locks_a.lockInode(self.io, dlmKey(10), .exclusive) catch unreachable;
            g.release(self.io);
            self.unblocked.store(true, .release);
        }
    };
    var mock: MockRemote = .{ .locks_a = &locks_a, .io = io };
    const pt = try std.Thread.spawn(.{}, MockRemote.peerThread, .{&mock});
    var trav = try acquire(gpa, io, &locks_a, .{ .ctx = &mock, .tableOf = &MockRemote.tableOf }, .{
        .own_id = 0,
        .volume = 0,
        .scope = mintScopeFor(0, 1),
        .inodes = &.{ .{ .ino = 10, .mode = .exclusive }, .{ .ino = 20, .mode = .exclusive } },
        .dentries = &.{},
    });
    pt.join();
    trav.release(gpa);
    try testing.expect(mock.unblocked.load(.acquire));
    try testing.expect(mock.calls.load(.acquire) >= 2);

    // 2) `ParkedScopes.serve` acquires exclusive under a 2-thread continuous shared-reader storm
    //    via `RwLock.tryAcquireGuardUntil` write-preference instead of starving.
    var locks_b = try dlm.Manager.init(gpa, 64);
    defer locks_b.deinit();
    var parked = ParkedScopes.init(gpa, io, &locks_b);
    defer parked.deinit();
    const Storm = struct {
        locks: *dlm.Manager,
        io: Io,
        stop: std.atomic.Value(bool) = .init(false),
        entered: std.atomic.Value(u32) = .init(0),
        fn run(self: *@This()) void {
            var first = true;
            while (!self.stop.load(.acquire)) {
                var g = self.locks.lockInode(self.io, dlmKey(99), .shared) catch unreachable;
                if (first) {
                    _ = self.entered.fetchAdd(1, .acq_rel);
                    first = false;
                }
                self.io.sleep(.fromMicroseconds(50), .awake) catch {};
                g.release(self.io);
            }
        }
    };
    var storm: Storm = .{ .locks = &locks_b, .io = io };
    var ths: [2]std.Thread = undefined;
    for (&ths) |*th| th.* = try std.Thread.spawn(.{}, Storm.run, .{&storm});
    defer {
        storm.stop.store(true, .release);
        for (ths) |th| th.join();
    }
    while (storm.entered.load(.acquire) < 2) std.Thread.yield() catch {};
    const sc = mintScopeFor(0, 2);
    try parked.serve(sc, 7, &.{.{ .ino = 99, .mode = .exclusive }}, &.{});
    try testing.expect(parked.release(7, sc));
}
