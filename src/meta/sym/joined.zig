//! The JOINED appender's symmetric plane (Linux; charter §5.7 "a later RW
//! mount JOINS it (`JoinAppender` over the wire presenting its own `(node,
//! mount_slot)` identity)"; §5.5 "Appenders", "Extent grants", "The
//! record-seq space is monotone across rings", PARK-AND-RECLAIM;
//! `docs/porting/sym_wire_membership_recovery.md` §5.2 the joined door;
//! `sym_appenders_manager.md` §2.5 what a checkpoint writes into the
//! page, §3.1 the joiner's side): what a second `squeezefs mount` of a
//! symmetric set holds beside its `KvBackend` — the counterpart of
//! `bind.AppenderSet` for a mount that did NOT win the D0 ladder.
//!
//! The joined door, in order (the spec's step table): no flock (the claim
//! IS the join: the manager's `JoinAppender` + the member row); the
//! manager's endpoint and the set's `job:enroll` secret read off tree 0's
//! checkpointed projection BEFORE any wire is held; ONE dialled session to
//! the manager (`SharedLink`: a thread-safe link any thread calls, a
//! `redial` any failed verb sets); `JoinAppender` → the region (ring
//! segments, the seq continuation, the node-seq incarnation) from the
//! REPLY's words — the RAM grant from the reply's grant word, never the
//! page read; `AcquireSlots(M)` → the rotor; the extent-grant POOL as a
//! grant MIRROR allocator (every extent of the volume claimed except the
//! granted runs: SMOs and mints draw from it, retired images recycle into
//! it on the joiner's OWN tail, the refill at 50 % and the surplus return
//! at the quiet cadence ride the cycle); the checkpoint writes the PAGE
//! as its ledger record (`checkpoint_cycle.Deps.ledger = null`) under the
//! directory-first law — roots, cursors, `ckpt_seq`, `ledger_tail_seq`,
//! the pool's largest runs; never the fixed ledger, the bitmap, tree 0 or
//! page 0. A clean `umount` releases every lease over the wire (words +
//! leaf tails), writes the page naming no slot, drains the ring at a
//! fixpoint cycle and leaves (`LeaveAppender` → the page Free).
//!
//! `writers_known` for `M` is the directory census at the join (Live pages
//! + this one): the joiner sees no manager RAM word.

const std = @import("std");
const fuzzkit = @import("../../core/fuzzkit.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const counters = @import("../../core/counters.zig");
const clock = @import("../../core/clock.zig");
const log = @import("../../core/log.zig");
const knobs = @import("../../core/knobs.zig");
const errors = @import("../../core/errors.zig");
const checksum = @import("../../core/checksum.zig");
const sync = @import("../../sync/sync.zig");
const alloc_ext = @import("../alloc_ext.zig");
const backend = @import("../backend.zig");
const key = @import("../key.zig");
const ledger = @import("../ledger.zig");
const node_seq = @import("../node_seq.zig");
const smo = @import("../smo.zig");
const checkpoint_cycle = @import("../checkpoint_cycle.zig");
const member_fence = @import("../guard/member_fence.zig");
const claim = @import("../guard/claim.zig");
const proc = @import("../guard/proc.zig");
const host_fence = @import("../guard/host_fence.zig");
const nvme = @import("../guard/nvme_cmd.zig");
const pr = @import("../guard/pr.zig");
const sym = @import("../sym.zig");
const page = @import("appender_page.zig");
const dir = @import("appender_dir.zig");
const region = @import("region.zig");
const grant = @import("extent_grant.zig");
const ring_growth = @import("ring_growth.zig");
const checkpoint = @import("../checkpoint.zig");
const conveyor = @import("../conveyor.zig");
const join = @import("join.zig");
const manager = @import("manager.zig");
const cr = @import("control_records.zig");
const slots = @import("slots.zig");
const join_ladder = @import("membership/join_ladder.zig");
const ro_mount = @import("tokens/ro_mount.zig");
const shard = @import("membership/shard.zig");
const park = @import("membership/park_reclaim.zig");
const wire_auth = @import("../../wire/auth.zig");
const dialer = @import("../../wire/dialer.zig");
const endpoint = @import("../../wire/endpoint.zig");
const wire_session = @import("../../wire/session.zig");
const verbs = @import("../../wire/verbs.zig");
const exec_lane = @import("../../exec/lane.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("sym/joined is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

const KvBackend = backend.KvBackend;
const device_loader = @import("../device_loader.zig");
const superblock = @import("../superblock.zig");

pub const stats = struct {
    /// Volumes this process holds as a JOINED appender.
    pub var joined_volumes: counters.Gauge = .{};
    /// The pool's words (closure `granted ≡ held + unclaimed + returned`
    /// read off the mirror; the identity is asserted at every refill).
    pub var extent_grant_refills: counters.ShardedCounter = .{};
    pub var extent_grant_returns: counters.ShardedCounter = .{};
    pub var extent_grant_closure_violations: counters.Tripwire = .init("extent_grant_closure_violations");
    /// The measured SMO rate the pool target derives from (milli-images/s).
    pub var extent_grant_smo_ewma_milli_per_s: counters.Gauge = .{};
    /// Asks the manager answered `Rejected` as past its heap-share cap —
    /// re-asked as the cap itself.
    pub var extent_grant_asks_capped: counters.ShardedCounter = .{};
    /// Pool cadences the mirror's low-water hook kicked (the proactive
    /// refill ahead of the checkpoint clock).
    pub var extent_grant_refill_kicks: counters.ShardedCounter = .{};
    /// The manager's endpoint was not yet published when the joiner read
    /// tree 0, or the published one answered no dial (a previous
    /// incarnation's): one bounded re-read of the projection per poll.
    pub var joined_endpoint_polls: counters.ShardedCounter = .{};
    /// Leases released over the wire at the clean leave.
    pub var joined_leave_releases: counters.ShardedCounter = .{};
    /// A peer link re-pointed at a listener that moved (a same-node
    /// successor's new port under the old identity included).
    pub var peer_links_repointed: counters.ShardedCounter = .{};
    /// Peer links retired at a member's eviction (the death fan-out).
    pub var peer_links_invalidated: counters.ShardedCounter = .{};
    /// Reader planes a joiner dropped (every token void) because the
    /// owner's census retired the member whose listener they were bound
    /// to: a dead holder's grants are recalled by no one once its slots
    /// are recovered.
    pub var joined_dead_holder_planes_dropped: counters.ShardedCounter = .{};
    /// Ring growths this joiner applied (`growRingIfDue`: the manager's
    /// segment named by the page and the journal swapped onto it).
    pub var joined_ring_grows: counters.ShardedCounter = .{};
    /// The manager declined a growth (no room under the ring budget, a
    /// short run, the table full): asked again only at a fresh stall or a
    /// changed ring.
    pub var joined_ring_grow_declined: counters.ShardedCounter = .{};
    /// A growth whose drain did not reach the fixpoint inside one landing
    /// ceiling, or whose verb failed: the gate reopened, retried next cycle.
    pub var joined_ring_grow_deferrals: counters.ShardedCounter = .{};
    /// The measured commit rate the ring derives from (bytes/s, EWMA).
    pub var joined_commit_ewma_bytes_per_s: counters.Gauge = .{};
};

/// `mount_slot` of a joiner (charter §5.7 "a remount at another mount
/// point is a same-node successor": the slot derives from the mount
/// point): bit 31 set so it never collides with a manager's slot — the
/// manager's is its lane index (< 65,536) — then the mount point's hash.
pub const JOINER_MOUNT_SLOT_BIT: u32 = 1 << 31;

pub fn joinerMountSlot(mountpoint: []const u8) u32 {
    return JOINER_MOUNT_SLOT_BIT | (@as(u32, @truncate(checksum.hash64(mountpoint))) & (JOINER_MOUNT_SLOT_BIT - 1));
}

/// How long a joiner polls the projection for the manager's endpoint
/// record: three checkpoint cadences (the record is a ring-0 control
/// entry the manager's next cycle lands; the joiner has no ring replay).
pub const ENDPOINT_POLL_MAX_MS: u64 = 3 * checkpoint.CHECKPOINT_MAX_AGE_MS;
pub const ENDPOINT_POLL_STEP_MS: u64 = 100;

/// The grant mirror's compaction reserve: one split's two images — the
/// joiner's SMO floor under the smallest pool (8 + M); the manager's
/// refill is the pool's liveness, so the heap law's 2 % reserve (sized to
/// a whole heap) would starve a 12-extent pool.
pub const MIRROR_RESERVE_EXTENTS: u64 = 2;

/// A wire reply's widest payload: the control frame's cap — a token grant
/// page is budgeted at HALF of it (`token_table.GRANT_PAGE_BUDGET`: the
/// dentries of one page of a wide directory), and a reply wider than the
/// caller's buffer is `ValueTooLarge` at the mux, which the reader plane
/// took for a dead channel (a 4,000-entry directory read from a peer
/// answered EIO, then EAGAIN for ever at the 64 KiB cap). Per thread,
/// touched only by threads that call (the TLS pages stay virtual).
pub const REPLY_CAP: usize = @import("../../wire/frame.zig").CONTROL_CAP;

comptime {
    std.debug.assert(REPLY_CAP >= 2 * sym.tokens.table.GRANT_PAGE_BUDGET);
}

pub const OpenError = error{
    /// No manager endpoint published on tree 0 within the poll bound (and
    /// none given): the D0 winner has not armed its wire yet, or died.
    ManagerUnreachable,
    /// The manager named the volume count as the lever.
    Capacity,
    /// A `Joined` word failed the screen, or the wire schema refused.
    Rejected,
    /// A page Live under this mount point's (node, mount slot) belongs to
    /// a process alive on this host: the mount point is served.
    PredecessorLive,
    /// The host's registration on the PR-capable namespace was refused (a
    /// stale sibling could be neither proven dead nor killed, or the rule's
    /// inputs were unreadable — logged by name).
    HostAdmissionRefused,
    Io,
    Corrupt,
    OutOfMemory,
};

/// One `/proc` walk per second of a Deferred join (every tenth retry,
/// the first included): a second mount whose census ran before the
/// served mount's page went Live is refused within a second of its first
/// deferral, not at its park bound.
const LIVE_RECHECK_DEFERRALS: u64 = 10;

// ---------------------------------------------------------------------------
// The shared link: one dialled session, any thread.
// ---------------------------------------------------------------------------

/// The peer's CURRENT listener off authoritative state (the manager's RAM
/// endpoint table, the owner's roster, `ResolveEndpoint` on a joiner),
/// consulted before every (re)dial — charter §5.5 "Readers' planes FOLLOW
/// a holder that moved its listener (re-resolve off durable state,
/// re-point in place)": a same-node successor under the same identity
/// publishes a new ephemeral port under the old appender id and client
/// id, and a link that kept dialling the dead incarnation's port answered
/// `unreachable_` for every recall and step until the lease TTL. Null =
/// no listener is known: unreachable, never a dial of a stale one.
pub const EndpointResolver = struct {
    ctx: *anyopaque,
    resolve: *const fn (ctx: *anyopaque) ?endpoint.EndpointWire,
    /// Resolve even while a session stands, and retire that session when
    /// the endpoint moved. The membership link leaves this false: its
    /// resolver reads the device, and the census beat (or a parked
    /// reclaim) calls `repointIfMoved`. A holder-0 peer link sets it.
    /// Its resolver is the membership endpoint, a RAM word. A frozen
    /// manager's TCP session otherwise stays the token plane's target:
    /// SIGSTOP does not reset the socket, and a reply timeout does not
    /// poison it (decision 0004 §8.2 F1).
    recheck_while_live: bool = false,
};

/// A thread-safe `Link` over ONE dialled session to a peer: the reply
/// lands in the calling thread's own buffer (valid until that thread's
/// next call — the `TcpLink` contract per thread), the mux multiplexes the
/// calls, a poisoned mux is replaced under the lock and retired (never
/// freed under a caller still reading its cell). A link with a resolver
/// re-resolves the endpoint before every dial. One whose resolver sets
/// `recheck_while_live` also does so while the session stands, and retires
/// it when the endpoint moved. A reply timeout does not poison the
/// session, so a frozen peer's socket would otherwise stay the target.
pub const SharedLink = struct {
    gpa: Allocator,
    io: Io,
    ep: endpoint.EndpointWire,
    secret: wire_auth.Secret,
    identity: verbs.WireIdentity,
    resolver: ?EndpointResolver = null,
    lock: Io.Mutex = .init,
    mux: ?*dialer.Mux = null,
    retired: std.ArrayList(*dialer.Mux) = .empty,
    /// The membership link parks the joiner when the manager session dies
    /// (a clean unmount or a crash). A reply timeout does not poison the
    /// mux, so a frozen manager (F1) does not take this path.
    on_session_lost: ?LostHook = null,

    pub const LostHook = struct {
        ctx: ?*anyopaque,
        call: *const fn (ctx: ?*anyopaque) void,
    };

    /// The reply a call decodes into (borrowed until this fiber's — or, off
    /// a lane, this thread's — next call): per fiber on a cooperative lane
    /// (`Fiber.wireReplyBuf`, so sibling fibers on the same OS thread never
    /// alias one reply buffer across a yielding `Mux.call`), and per thread
    /// off a lane (`mem/lazy.zig` — mapped lazily at first use, never a 1 MiB
    /// static TLS block).
    const ReplyBuf = @import("../../mem/lazy.zig").PerThread(REPLY_CAP);

    fn replyBuf() error{OutOfMemory}![]u8 {
        if (exec_lane.currentFiber()) |f| return f.wireReplyBuf(REPLY_CAP);
        return try ReplyBuf.get();
    }

    pub fn init(gpa: Allocator, io: Io, ep: endpoint.EndpointWire, secret: wire_auth.Secret, identity: verbs.WireIdentity) SharedLink {
        return .{ .gpa = gpa, .io = io, .ep = ep, .secret = secret, .identity = identity };
    }

    pub fn deinit(self: *SharedLink) void {
        if (self.mux) |m| m.close();
        self.mux = null;
        for (self.retired.items) |m| m.close();
        self.retired.deinit(self.gpa);
    }

    /// The peer's listener is gone (the owner evicted the member): the
    /// session is retired NOW, the next call re-resolves and dials afresh
    /// — never a frame into a dead incarnation's socket.
    pub fn invalidate(self: *SharedLink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const m = self.mux orelse return;
        self.retireMuxLocked(m);
        self.mux = null;
    }

    /// When a successor manager's page appears on the device, check the
    /// resolver: if the checkpointed `endpoint:{0}` moved off `self.ep`,
    /// retire the current session (which may be a TCP socket to a frozen
    /// predecessor) so the next call dials the successor at once.
    pub fn repointIfMoved(self: *SharedLink) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const r = self.resolver orelse return;
        const ep = r.resolve(r.ctx) orelse return;
        self.retireIfMovedLocked(ep);
    }

    /// The lock is held. A different endpoint retires the live session
    /// (the next `ensure` dials it) and is remembered even when no
    /// session stands yet.
    fn retireIfMovedLocked(self: *SharedLink, ep: endpoint.EndpointWire) void {
        if (ep.eql(self.ep)) return;
        stats.peer_links_repointed.inc();
        self.ep = ep;
        const m = self.mux orelse return;
        self.retireMuxLocked(m);
        self.mux = null;
    }

    /// Disarm `on_lost` before parking the mux on the retired list: a later
    /// EOF on the predecessor's socket must not park a joiner that has
    /// already re-pointed at the successor (F6: `kill9` of the frozen
    /// manager after re-register).
    fn retireMuxLocked(self: *SharedLink, m: *dialer.Mux) void {
        m.disarmLost();
        self.retired.append(self.gpa, m) catch m.close();
    }

    /// The endpoint the next dial takes (the current one; for tests).
    pub fn endpointNow(self: *SharedLink) endpoint.EndpointWire {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.ep;
    }

    /// Half of `SESSION_IDLE_TIMEOUT_MS` (60 s): ping an already-live quiet
    /// manager link before the server's idle reaper can close it and trigger
    /// a false-alarm link-loss park (non-home joined volumes send no periodic
    /// membership renewals).
    pub const IDLE_KEEPALIVE_MS: u64 = wire_session.SESSION_IDLE_TIMEOUT_MS / 2;

    /// True while a live, unpoisoned mux stands on this link.
    pub fn hasLiveMux(self: *SharedLink) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const m = self.mux orelse return false;
        return !m.isPoisoned();
    }

    /// Ping an already-live mux that has been quiet for at least `idle_ns`.
    /// Never dials a new session if no live mux stands; releases `self.lock`
    /// before the RPC (retired muxes stay allocated until `deinit`).
    pub fn keepaliveIfIdle(self: *SharedLink, now_ns: u64, idle_ns: u64) bool {
        const m: *dialer.Mux = blk: {
            self.lock.lockUncancelable(self.io);
            defer self.lock.unlock(self.io);
            const cur = self.mux orelse return false;
            if (cur.isPoisoned()) return false;
            if (now_ns -| cur.lastActivityNs() < idle_ns) return false;
            break :blk cur;
        };
        const reply_buf = replyBuf() catch return false;
        _ = m.callTyped(.{ .ping = .{} }, reply_buf) catch return false;
        return true;
    }

    /// Dial now (re-resolving first) without a verb: the session stands
    /// for the next call.
    pub fn dial(self: *SharedLink) errors.Error!void {
        _ = try self.ensure();
    }

    fn ensure(self: *SharedLink) errors.Error!*dialer.Mux {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.resolver) |r| {
            if (r.recheck_while_live) {
                if (r.resolve(r.ctx)) |ep| self.retireIfMovedLocked(ep);
            }
        }
        if (self.mux) |m| {
            if (!m.isPoisoned()) return m;
            self.retireMuxLocked(m);
            self.mux = null;
            @import("../../wire/stats.zig").cluster_wire_reconnects.inc();
        }
        if (self.resolver) |r| {
            const ep = r.resolve(r.ctx) orelse return error.HolderUnreachable;
            if (!ep.eql(self.ep)) {
                stats.peer_links_repointed.inc();
                self.ep = ep;
            }
        }
        const peer_id = self.identity.peerId();
        const m = try dialer.connect(self.gpa, self.io, self.ep, &self.secret, &peer_id);
        if (self.on_session_lost) |h| {
            m.on_lost = h.call;
            m.on_lost_ctx = h.ctx;
        }
        self.mux = m;
        return m;
    }

    pub fn call(self: *SharedLink, req: verbs.Request) errors.Error!verbs.Reply {
        const m = try self.ensure();
        const reply_buf = replyBuf() catch return error.OutOfMemory;
        return m.callTyped(req, reply_buf);
    }

    pub fn callFn(ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply {
        const self: *SharedLink = @ptrCast(@alignCast(ctx));
        return self.call(req);
    }

    pub fn link(self: *SharedLink) shard.Link {
        return .{ .ctx = self, .call = &callFn };
    }

    pub fn tokenLink(self: *SharedLink) sym.tokens.cache.Link {
        return .{ .ctx = self, .call = &callFn };
    }
};

// ---------------------------------------------------------------------------
// The joined set.
// ---------------------------------------------------------------------------

/// What the backend reads off the join to stand its ring and allocator up.
pub const Standing = struct {
    appender_id: u32,
    ring_layout: @import("../journal.zig").RingLayout,
    geo: @import("../journal_core.zig").CoreGeometry,
    head_pos: u64,
    tail_pos: u64,
    seq_offset: u64,
    ckpt_seq: u64,
    seq: node_seq.NodeSeqHandle,
    /// The pool as granted, extent indices.
    granted: []const @import("../alloc_ext.zig").ExtentAllocator.GrantedRun,
};

pub const JoinedSet = struct {
    gpa: Allocator,
    be: *KvBackend,
    /// Every metadata volume in this set, including `be`. Installed by
    /// MetaSet after every volume is open. Empty: C2 reads only `be`.
    peers: []*KvBackend = &.{},
    identity: page.Identity,
    wire_identity: verbs.WireIdentity,
    /// The manager's identity as appender 0's page carried it at the join
    /// (its member id, its token client id).
    manager_identity: verbs.WireIdentity,
    /// The mount point (the member row's `mount`).
    mountpoint: []u8,
    secret: wire_auth.Secret,
    link: SharedLink,
    /// The manager link's re-resolution off the device (the S5 epoch
    /// poll + the `endpoint:{0}` record at the newest checkpoint).
    manager_resolver: ManagerResolver,
    wire: join_ladder.ManagerWire,
    joiner: join_ladder.Joiner,
    /// Live pages on the directory at the join (other appenders) + 1.
    writers_known: u64,
    /// The mint-slot count the arm granted (`M`).
    m: u64 = 0,
    /// A re-join in place: the evicted predecessor's appender id (its
    /// projection rows load unleased, as this appender's own).
    predecessor: ?u32 = null,
    /// Extent indices granted since the join (every run absorbed) and
    /// returned to the manager — the closure's two census words; `held`
    /// and `unclaimed` are read off the mirror.
    granted: u64 = 0,
    returned: u64 = 0,
    granted_bits: std.DynamicBitSetUnmanaged,
    /// Guards `granted_bits`, `granted` and `returned` across bit
    /// operations only — never across a wire call — so the SMO context's
    /// retirement guard (`grantHolds`) reads under it without waiting on
    /// the manager. Order: `pool_lock` → `bits_lock`; the SMO lock →
    /// `bits_lock`.
    bits_lock: Io.Mutex = .init,
    pool_lock: Io.Mutex = .init,
    /// The measured SMO rate (milli-images/s; charter §5.5 "a WIRE joiner
    /// measures its own SMO rate and names its size"), folded per cadence
    /// off the mirror's claims (0 until the first cadence: the floor).
    smo_ewma_milli_per_s: u64 = 0,
    /// The fold's marks: the mirror's claim count and the clock at the
    /// last cadence; surplus withdrawals are claims that are not images.
    rate_mark_claims: u64 = 0,
    rate_mark_ns: u64 = 0,
    rate_withdrawn: u64 = 0,
    /// The pool a CAPPED grant left (`grant.joinedCappedTarget`): the
    /// target's ceiling until an ask fits under the manager's cap again.
    /// Under `pool_lock`.
    capped_pool: ?u64 = null,
    /// The proactive refill's flight: the mirror's low-water hook kicks
    /// ONE pool cadence when a claim crosses the refill mark (the pool's
    /// state, not the checkpoint clock, decides).
    refill: sync.TaskSet = .init,
    refill_busy: std.atomic.Value(bool) = .init(false),
    /// The mirror carries the hook (`armPoolRefill`): uninstalled at deinit.
    pool_armed: bool = false,
    /// The last page write's words (for `.stats`).
    tail_written: u64 = 0,
    entries: u64 = 0,
    left: std.atomic.Value(bool) = .init(false),
    /// Set across every volume of a `MetaSet` before two-phase dismount (or
    /// when an incarnation is retired by `publishSuccessors`): stops `afterTick`
    /// from starting new `censusBeat`s over sibling `peers` while another volume
    /// is leaving or being shut down.
    dismounting: std.atomic.Value(bool) = .init(false),
    /// The park-and-reclaim gate (charter §5.5 "A manager's death is its
    /// home shard's outage"): the conveyor's pre-admission gate; the
    /// member's `T_self` action parks it, the reclaim releases it,
    /// `T_park_max` expires it. Armed here with the env-derived clocks; the
    /// membership grant's `T_owner` refines `t_park_max_ms`.
    park_gate: park.ParkGate,
    /// Another volume's succession park is waiting for this volume's host
    /// key to be observed registered again. Cleared by this volume's own
    /// beat. Peers do not `clear` while any of these is set (W26).
    succession_key_outstanding: std.atomic.Value(bool) = .init(false),
    /// Set when this volume parks for a succession. Cleared after
    /// `successionReregister`, or — when parked ONLY by `onManagerLinkLost` —
    /// once the same manager answers a ping with page 0 and our host
    /// registration unchanged.
    reregister: ReregisterWord = .{},
    last_link_probe_ns: std.atomic.Value(u64) = .init(0),
    /// This volume re-registered after the last unregistration it observed
    /// (the beat's report, a refused write, a read's drain barrier), so it
    /// owes nothing to a peer's later park (decision 0004 §4.10: "every
    /// joined volume where the host was unregistered"). Marking it pending
    /// anyway could never clear — `wantsRegister` is false for a registered
    /// host — and a held write on the peer outlived `T_park_max` (F6 under
    /// a full gate: S preempts v0, J re-registers on v0, S preempts v1).
    post_preempt_registered: std.atomic.Value(bool) = .init(false),
    readmit: member_fence.Readmit = .{},
    resolution: member_fence.Resolution = .{},
    withdraw_drain: member_fence.WithdrawDrain = .{},
    withdraw_timeout_ns: u64 = member_fence.T_WITHDRAW_NS,
    /// Appender 0's writer and term at the last registration. A different
    /// Live writer at a higher term is a successor; C1 also checks that
    /// the latest membership grant came from that owner term.
    mgr_writer: u64 = 0,
    mgr_term: u64 = 0,
    grant_term: std.atomic.Value(u64) = .init(0),
    /// Set while `SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD` blocks the member
    /// beat: the census beat and the succession park stay down so
    /// committers keep serving until they park at `T_self`. Also set as
    /// soon as the hold FIFO appears, so a census tick cannot park before
    /// the membership thread enters the hold.
    member_beat_held: std.atomic.Value(bool) = .init(false),
    member_beat_hold_done: std.atomic.Value(bool) = .init(false),
    member_beat_hold_path: ?[]const u8 = null,
    /// `SQUEEZEFS_TEST_SUCCESSION_REASSERT_HOLD`. While the file exists, a
    /// beat that wants to re-register does not. The membership beat still runs.
    succession_reassert_hold_path: ?[]const u8 = null,
    succession_reassert_logged: std.atomic.Value(bool) = .init(false),
    /// Checkpoint thread only. Set while the hold skips re-registration, so
    /// growth is judged even though the outer cycle returned Held.
    succession_reassert_growth: bool = false,
    /// The ring-growth gate (`ring_growth.zig`): the conveyor's passes
    /// enter it; `growRingIfDue` closes it to drain and swap the ring.
    gate: ring_growth.Gate,
    /// The growth decision's words (spec §3.3; touched by the checkpoint
    /// task alone): the stall count as of the last decision, the ring size
    /// the manager last declined at, the commit-rate EWMA and its fold
    /// marks (the head and the clock at the last fold).
    stalls_at_last_grow: u64 = 0,
    grow_declined_at: u64 = ring_growth.NEVER_DECLINED,
    commit_ewma_bytes_per_s: u64 = 0,
    head_at_last_fold: ?u64 = null,
    fold_mark_ns: u64 = 0,
    /// The checkpoint seq the growth was last judged at: one judgment per
    /// CYCLE (the reference's cadence — a stall's park-kicked cycle lands
    /// first, then the growth), never per 50 ms tick.
    grow_judged_at_seq: u64 = 0,
    /// The host's registration on a PR-capable metadata namespace (null =
    /// no device fence: a file, a loop device, RESCAP 0, the seam).
    fence: ?*host_fence.Joiner = null,

    /// Post-succession re-registration word, packed as `(gen << 2) | state`:
    /// - `none`: no re-registration owed; a standing host key may clear a park.
    /// - `link_lost`: parked ONLY by `onManagerLinkLost` (no device refusal,
    ///   unregistration or successor page observed). Cleared either by a real
    ///   `successionReregister`, OR by a same-manager liveness probe via an
    ///   exact CAS on `(gen, link_lost)` so any concurrent device event
    ///   (`confirmed`) or new link loss (`gen + 1`) rejects the clear.
    /// - `confirmed`: a device event (refusal, unregistration or successor
    ///   page) confirmed a succession; cleared ONLY by `successionReregister`.
    pub const ReregisterWord = struct {
        pub const State = enum(u2) { none = 0, link_lost = 1, confirmed = 2 };

        word: std.atomic.Value(u64) = .init(0),

        pub fn init(s: State) ReregisterWord {
            return .{ .word = .init(@backingInt(s)) };
        }

        fn pack(gen: u62, s: State) u64 {
            return (@as(u64, gen) << 2) | @backingInt(s);
        }

        pub fn stateOf(raw: u64) State {
            return @fromBackingInt(@intCast(@as(u2, @truncate(raw))));
        }

        pub fn state(self: *const ReregisterWord) State {
            // Acquire pairs with acq_rel CASes in mark*/clear*.
            return stateOf(self.word.load(.acquire));
        }

        pub fn snapshot(self: *const ReregisterWord) u64 {
            return self.word.load(.acquire);
        }

        pub fn isPending(self: *const ReregisterWord) bool {
            return self.state() != .none;
        }

        /// Device-confirmed succession: dominates `none` and `link_lost`.
        pub fn markConfirmed(self: *ReregisterWord) void {
            var cur = self.word.load(.acquire);
            while (true) {
                const gen: u62 = @intCast(cur >> 2);
                const next = pack(gen, .confirmed);
                if (cur == next) return;
                if (self.word.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |seen| cur = seen else return;
            }
        }

        /// Manager TCP link died: enters (or bumps generation of) `link_lost`,
        /// never downgrading `confirmed`. Returns true iff state is `link_lost`.
        pub fn markLinkLost(self: *ReregisterWord) bool {
            var cur = self.word.load(.acquire);
            while (true) {
                if (stateOf(cur) == .confirmed) return false;
                const gen: u62 = @intCast(cur >> 2);
                const next = pack(gen +% 1, .link_lost);
                if (self.word.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |seen| cur = seen else return true;
            }
        }

        /// Real re-registration landed: clears `link_lost` and `confirmed`.
        pub fn clearReregistered(self: *ReregisterWord) void {
            var cur = self.word.load(.acquire);
            while (true) {
                const gen: u62 = @intCast(cur >> 2);
                const next = pack(gen, .none);
                if (cur == next) return;
                if (self.word.cmpxchgWeak(cur, next, .acq_rel, .acquire)) |seen| cur = seen else return;
            }
        }

        /// Same-manager liveness confirmed: clears ONLY the exact `link_lost`
        /// generation snapshotted before the probe. Fails if a device event
        /// upgraded to `confirmed` or a new link loss bumped `gen`.
        pub fn clearIfUnchangedLinkLost(self: *ReregisterWord, snap: u64) bool {
            if (stateOf(snap) != .link_lost) return false;
            const gen: u62 = @intCast(snap >> 2);
            return self.word.cmpxchgStrong(snap, pack(gen, .none), .acq_rel, .acquire) == null;
        }
    };

    /// Minimum spacing between failed same-manager liveness probes while
    /// parked on a link loss: first probe runs at once; retries back off so a
    /// dead manager is not spammed every 80 ms follower tick.
    const LINK_PROBE_MIN_INTERVAL_NS: u64 = 500 * std.time.ns_per_ms;

    /// The joined door (module doc): the census, the endpoint and the
    /// secret off the projection, the dial, `JoinAppender`. The region's
    /// words are read through `standing()`; the slots through
    /// `acquireRotor`. Nothing of the backend's ring exists yet.
    pub fn open(be: *KvBackend, mountpoint: []const u8, explicit_ep: ?endpoint.EndpointWire, predecessor: ?u32, set_secret: ?wire_auth.Secret) OpenError!*JoinedSet {
        const gpa = be.gpa;
        const self = try gpa.create(JoinedSet);
        errdefer gpa.destroy(self);
        const local = proc.localIdentity();
        const mount_slot = joinerMountSlot(mountpoint);
        const identity = join.identityFor(local, mount_slot);
        const wire_identity: verbs.WireIdentity = .{ .node_token = identity.node_token, .writer_id = identity.writer_id, .mount_slot = identity.mount_slot, .reserved = 0 };
        // 1. The census: `writers_known`, the manager's identity off
        // appender 0's page. A page Live under this mount slot whose
        // process is alive on this host refuses the mount at once; a
        // crashed predecessor's is the manager's to judge at the
        // JoinAppender — under its verb lock, where no other join can slip
        // between the look and the act: Deferred until that page's
        // recovery (decision 0003 §DA).
        var writers_known: u64 = 1;
        switch (try census(be, local, identity, &writers_known)) {
            .none => {},
            .crashed => |p| log.info("meta volume {s}: appender {d} (term {d}) is Live under this mount point's identity and its process is gone — a crashed predecessor: the manager defers this join until its recovery", .{ be.path, p.appender_id, p.term }),
            .alive => |a| return refuseLive(be, a),
        }
        // The host's registration (per-host fencing, decision 0003 §DF):
        // adopted when the host is registered under the set's key, else
        // registered after the stale-sibling rule — before the JoinAppender,
        // so this incarnation never writes unregistered.
        const fence = host_fence.Joiner.admit(.{ .gpa = gpa, .env = be.env, .path = be.path, .local = local, .node_token = identity.node_token, .vol_index = be.index, .taking_manager = false }, be.sb.set_uuid, identity.mount_slot, identity.writer_id, .{ .ctx = be, .read = &devicePagesFn }) catch |e| return switch (e) {
            error.HostAdmissionRefused => error.HostAdmissionRefused,
            error.OutOfMemory => error.OutOfMemory,
        };
        errdefer if (fence) |f| f.deinit();
        holdJoinAppenderIfArmed(be);
        const page0 = (try readAppender0(gpa, be)) orelse {
            log.err("meta volume {s}: appender 0's page is blank — no manager has ever mounted this volume; the D0 ladder is the first writer's", .{be.path});
            return error.ManagerUnreachable;
        };
        if (page0.state != .live) {
            log.err("meta volume {s}: appender 0's page is {s} — no live manager to join; the D0 ladder is this mount's", .{ be.path, @tagName(page0.state) });
            return error.ManagerUnreachable;
        }
        // 2. The secret (the set's, off volume 0's tree 0: a member past
        // volume 0 carries none of its own) and the manager's endpoint off
        // this volume's projection.
        const secret = set_secret orelse (try readControl(gpa, be, wire_auth.ENROLL_KEY, wire_auth.Secret, wire_auth.decodeEnroll)) orelse {
            log.err("meta volume {s}: tree 0 carries no decodable job:enroll record — formatted before the cluster wire existed; reformat", .{be.path});
            return error.Corrupt;
        };
        const ep = explicit_ep orelse try awaitManagerEndpoint(gpa, be);
        const owned_mp = try gpa.dupe(u8, mountpoint);
        errdefer gpa.free(owned_mp);
        self.* = .{
            .gpa = gpa,
            .be = be,
            .identity = identity,
            .wire_identity = wire_identity,
            .manager_identity = .{ .node_token = page0.identity.node_token, .writer_id = page0.identity.writer_id, .mount_slot = page0.identity.mount_slot, .reserved = 0 },
            .mountpoint = owned_mp,
            .secret = secret,
            .link = SharedLink.init(gpa, be.io, ep, secret, wire_identity),
            .manager_resolver = undefined,
            .wire = undefined,
            .joiner = undefined,
            .writers_known = writers_known,
            .predecessor = predecessor,
            .granted_bits = .{},
            .park_gate = park.ParkGate.arm(be.io, be.stamp.member_position, park.tParkMaxMs(grant.failoverBoundMs(0, 0), park.graceMs(shard.tOwnerMsFromEnv(be.env)))),
            .readmit = member_fence.Readmit.joiner(),
            .mgr_writer = page0.identity.writer_id,
            .mgr_term = page0.term,
            .gate = ring_growth.Gate.init(be.io),
            .fence = fence,
        };
        errdefer self.link.deinit();
        self.link.on_session_lost = .{ .ctx = self, .call = &onManagerLinkLost };
        // `--join` names a listener the record may not yet carry: the
        // poll starts at the mounted record, so a later record (a
        // successor manager's first checkpoint) is what re-points.
        self.manager_resolver = ManagerResolver.init(be, &self.link);
        self.link.resolver = self.manager_resolver.face();
        self.granted_bits = std.DynamicBitSetUnmanaged.initEmpty(gpa, be.sb.totalExtents()) catch return error.OutOfMemory;
        errdefer self.granted_bits.deinit(gpa);
        self.wire = .{ .gpa = gpa, .link = self.link.link(), .volume = be.index, .identity = wire_identity, .pages = .{ .ctx = self, .read = &readPageFn } };
        self.joiner = join_ladder.Joiner.init(gpa, &self.wire);
        self.readmit.on_held = parkForSuccession;
        self.readmit.on_held_ctx = self;
        self.readmit.word = &self.resolution;
        self.resolution.recheck_ctx = self;
        self.resolution.recheck_fn = &recheckResolution;
        if (knobs.parseStr(be.env.get("SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD"))) |p| {
            if (!std.mem.eql(u8, p, "off")) self.member_beat_hold_path = p;
        }
        if (knobs.parseStr(be.env.get("SQUEEZEFS_TEST_SUCCESSION_REASSERT_HOLD"))) |p| {
            if (!std.mem.eql(u8, p, "off")) self.succession_reassert_hold_path = p;
        }
        errdefer self.joiner.deinit();
        try self.awaitManagerListener(page0);
        // 3. Rung 5: the region over the wire. A Deferred join — the
        // manager's ring 0 full for a beat, or this pair's predecessor still
        // owed or in its recovery (its death record standing, decision 0003
        // §CY) — is retried up to the park bound.
        const join_deadline = clock.monotonicNs() + self.park_gate.t_park_max_ms * std.time.ns_per_ms;
        var join_deferrals: u64 = 0;
        while (true) {
            self.joiner.joinRegion(.{
                .identity = identity,
                .ring_want_bytes = try ringAsk(be),
                .home_volume = be.stamp.member_position,
                .volume_base = node_seq.nodeSeqBase(be.sb.uuid),
                .grain = be.dev.mode.grain(),
                .ring0_head = be.mounted.journal_tail_seq,
                .host_key = if (self.fence) |f| f.client.key else 0,
            }) catch |e| {
                if (e == error.Deferred and clock.monotonicNs() < join_deadline) {
                    if (join_deferrals % LIVE_RECHECK_DEFERRALS == 0) {
                        var seen: u64 = 1;
                        switch (try census(be, local, identity, &seen)) {
                            .alive => |a| return refuseLive(be, a),
                            .none, .crashed => {},
                        }
                    }
                    if (join_deferrals == 0) log.info("meta volume {s}: JoinAppender deferred by the manager — its ring 0 full, or this mount's predecessor (node 0x{x}, mount slot 0x{x}) not yet recovered; retrying for up to {d} ms", .{ be.path, identity.node_token, identity.mount_slot, self.park_gate.t_park_max_ms });
                    join_deferrals += 1;
                    be.io.sleep(.fromMilliseconds(ENDPOINT_POLL_STEP_MS), .awake) catch {};
                    continue;
                }
                return switch (e) {
                    error.Deferred => blk: {
                        log.err("meta volume {s}: JoinAppender still deferred after {d} ms ({d} retries) — the manager has not recovered this mount's predecessor", .{ be.path, self.park_gate.t_park_max_ms, join_deferrals });
                        break :blk error.Io;
                    },
                    error.Capacity => blk: {
                        log.err("meta volume {s}: JoinAppender refused for capacity — the lever is the metadata volume COUNT", .{be.path});
                        break :blk error.Capacity;
                    },
                    error.Rejected => error.Rejected,
                    error.Io => error.Io,
                    error.Corrupt => error.Corrupt,
                    error.OutOfMemory => error.OutOfMemory,
                };
            };
            break;
        }
        const jr = &self.joiner.region.?;
        // The registry names the joined page or the join fails (a member
        // the stale-sibling rule cannot judge by its page is refused; its
        // region the manager's to recover, the crash shape).
        if (self.fence) |f| f.joined(jr.appenderId(), jr.core.page.term) catch |e| {
            log.err("meta volume {s}: appender {d}'s page could not be recorded in the host's registry of the set ({s}) — refusing the join", .{ be.path, jr.appenderId(), @errorName(e) });
            return error.Io;
        };
        for (jr.grant.unclaimed.items) |e| {
            self.granted_bits.set(@intCast(e));
            self.granted += 1;
        }
        stats.joined_volumes.add(1);
        sym.stats.appenders_live.add(1);
        log.info("meta volume {s}: JOINED as appender {d} (term {d}, node 0x{x}, mount slot 0x{x}) at {f}: ring {d} B in {d} segment(s), head {d}, grant {d} extent(s), incarnation base {x}; {d} writer(s) known", .{ be.path, jr.appenderId(), jr.core.page.term, identity.node_token, identity.mount_slot, ep, jr.core.ringBytes(), jr.core.table.len, jr.core.core.headPos(), self.granted, jr.seq.load(), writers_known });
        return self;
    }

    /// `SQUEEZEFS_TEST_JOIN_APPENDER_HOLD`: the open parks between its
    /// census and its JoinAppender, when the FIFO is present, until a
    /// writer opens it.
    fn holdJoinAppenderIfArmed(be: *KvBackend) void {
        const path = knobs.parseStr(be.env.get("SQUEEZEFS_TEST_JOIN_APPENDER_HOLD")) orelse return;
        Io.Dir.cwd().access(be.io, path, .{}) catch return;
        log.warn("meta volume {s}: SQUEEZEFS_TEST_JOIN_APPENDER_HOLD — the JoinAppender holds (the census read) until a writer opens {s}", .{ be.path, path });
        const f = Io.Dir.cwd().openFile(be.io, path, .{}) catch |e| {
            log.warn("meta volume {s}: the JoinAppender hold could not open {s} ({t}); not holding", .{ be.path, path, e });
            return;
        };
        f.close(be.io);
        log.warn("meta volume {s}: SQUEEZEFS_TEST_JOIN_APPENDER_HOLD released — the JoinAppender proceeds", .{be.path});
    }

    /// What a joiner may rely on from the manager across its incarnations:
    /// appender 0's page names WHO manages (rewritten at every incarnation's
    /// bind — term + 1, its writer id — before its listener exists), never
    /// WHERE it listens. `endpoint:{0}` is read off the projection, which
    /// names the listener whose publish the newest checkpoint covers; the
    /// manager lands a moved listener's publish before its plane arms
    /// (`wire_plane.publishEndpoints`), but a join racing the manager's
    /// bring-up (its page Live under the new term, its publish not yet
    /// checkpointed) reads the previous incarnation's dead port. So the
    /// projected endpoint is a HINT until a dial proves it: a dial nobody
    /// answers re-resolves (the resolver re-reads `endpoint:{0}` at every
    /// newer checkpoint) and redials, bounded by the endpoint poll; past
    /// it the manager is unreachable, never a device error.
    fn awaitManagerListener(self: *JoinedSet, page0: page.Page) OpenError!void {
        const deadline = clock.monotonicNs() + ENDPOINT_POLL_MAX_MS * std.time.ns_per_ms;
        while (true) {
            self.link.dial() catch |e| switch (e) {
                error.HolderUnreachable, error.ListenerRefused => {
                    if (clock.monotonicNs() >= deadline) {
                        log.err("meta volume {s}: the manager's listener {f} (endpoint:{{0}} at the newest checkpoint) answered no dial within {d} ms — appender 0's page is Live under term {d}, but no checkpoint names a listener that answers", .{ self.be.path, self.link.endpointNow(), ENDPOINT_POLL_MAX_MS, page0.term });
                        return error.ManagerUnreachable;
                    }
                    stats.joined_endpoint_polls.inc();
                    self.be.io.sleep(.fromMilliseconds(ENDPOINT_POLL_STEP_MS), .awake) catch {};
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Io,
            };
            return;
        }
    }

    /// A metadata `cleared` kicks the data-fence beat (decision 0004 §4.5.5).
    pub fn onResolutionCleared(self: *JoinedSet, f: *const fn (ctx: ?*anyopaque) void, ctx: ?*anyopaque) void {
        self.readmit.on_cleared = f;
        self.readmit.on_cleared_ctx = ctx;
    }

    /// KD20: a dismount waits for a pending succession so held writes can
    /// land, then stores `terminal` at the park deadline. With nothing in
    /// flight it stores `terminal` at once — a 48 s wait would overrun
    /// `umount`'s 32 s daemon-exit budget.
    pub fn awaitDismount(self: *JoinedSet) void {
        if (self.resolution.snapshot().state != .pending) return;
        if (!self.park_gate.isParked()) return;
        if (!dismountHasWork(&self.park_gate, &self.resolution)) {
            self.resolution.terminate();
            log.warn("meta volume {s}: dismount stored terminal — no held write in flight (KD20)", .{self.be.path});
            return;
        }
        const budget_ns = self.park_gate.t_park_max_ms * std.time.ns_per_ms;
        log.warn("meta volume {s}: dismount waiting up to {d} ms for a pending succession (KD20)", .{ self.be.path, self.park_gate.t_park_max_ms });
        const outcome = self.resolution.awaitResolved(budget_ns);
        if (outcome == .timed_out or self.resolution.snapshot().state == .pending) {
            self.resolution.terminate();
            log.warn("meta volume {s}: dismount stored terminal after the succession wait (KD20)", .{self.be.path});
        }
    }

    /// A held journal waiter, a park commit, or a held ack still needs the
    /// word to stay pending so it can land.
    fn dismountHasWork(gate: *const park.ParkGate, word: *const member_fence.Resolution) bool {
        return gate.inflight.load(.seq_cst) != 0 or gate.acks_held.load(.acquire) != 0 or word.waiterCount() != 0;
    }

    pub fn deinit(self: *JoinedSet) void {
        if (self.fence) |f| f.deinit();
        self.refill.cancel(self.be.io);
        if (self.pool_armed) self.be.alloc.uninstallLowWater();
        self.joiner.deinit();
        self.link.deinit();
        self.granted_bits.deinit(self.gpa);
        self.gpa.free(self.mountpoint);
        stats.joined_volumes.sub(1);
        sym.stats.appenders_live.sub(1);
        self.gpa.destroy(self);
    }

    pub fn appenderId(self: *const JoinedSet) u32 {
        return self.joiner.region.?.appenderId();
    }

    /// The host's registration key this member rides (0 = no device fence:
    /// the death preempt's word, `fencing.preemptDeadRegistrant`).
    pub fn prKey(self: *const JoinedSet) u64 {
        const f = self.fence orelse return 0;
        return f.client.key;
    }

    pub fn core(self: *JoinedSet) *region.RegionCore {
        return &self.joiner.region.?.core;
    }

    /// The region's words the backend stands its ring and allocator on.
    pub fn standing(self: *JoinedSet) Allocator.Error!Standing {
        const jr = &self.joiner.region.?;
        var runs: std.ArrayList(grant.GrantRun) = .empty;
        defer runs.deinit(self.gpa);
        try jr.grant.unclaimedRuns(self.gpa, &runs);
        const granted = try self.gpa.alloc(@import("../alloc_ext.zig").ExtentAllocator.GrantedRun, runs.items.len);
        for (runs.items, granted) |r, *g| g.* = .{ .start = r.start, .len = r.len };
        return .{
            .appender_id = jr.appenderId(),
            .ring_layout = jr.core.ring_layout,
            .geo = jr.core.geo,
            .head_pos = jr.core.core.headPos(),
            .tail_pos = jr.core.page.ledger_tail_seq,
            .seq_offset = jr.core.page.seq_offset,
            .ckpt_seq = jr.core.page.ckpt_seq,
            .seq = jr.seq,
            .granted = granted,
        };
    }

    /// Rung 6: `M` rotor slots over the wire (the grants are the plane's
    /// to install; owned by the caller).
    pub fn acquireRotor(self: *JoinedSet) errors.Error![]const join_ladder.ManagerWire.SlotGrant {
        self.m = slots.acquire.resolveMintSlots(knobs.optIntKnob("SQUEEZEFS_SYM_MINT_SLOTS", u64, self.be.env), self.writers_known);
        _ = try self.joiner.acquireRotor(@intCast(@min(self.m, std.math.maxInt(u16))));
        return self.joiner.leased.items;
    }

    /// The manager's listener as this mount reaches it NOW (the link's
    /// current endpoint; a re-resolution moves it).
    pub fn managerEndpoint(self: *JoinedSet) endpoint.EndpointWire {
        return self.link.endpointNow();
    }

    // ---- the census ----

    /// What the census saw under this mount point's (node, mount slot).
    const PairVerdict = union(enum) {
        none,
        /// Live, its process gone (or not provable): the manager defers.
        crashed: page.Page,
        /// Live, its incarnation a live process of this host.
        alive: Alive,
    };
    const Alive = struct { p: page.Page, pid: std.os.linux.pid_t };

    fn refuseLive(be: *KvBackend, a: Alive) OpenError {
        log.err("meta volume {s}: appender {d} (term {d}) is LIVE on the directory under this mount point's identity and its process, pid {d}, is alive on this host — another mount serves this mount point", .{ be.path, a.p.appender_id, a.p.term, a.pid });
        return error.PredecessorLive;
    }

    /// The directory walk: `writers_known`, and the pair's verdict — a
    /// Live page under the pair is ALIVE when a process of this host is its
    /// incarnation (`proc.liveWriterPid`: the writer id is the hash of the
    /// boot id, the hostname, the slot, the pid and its start ticks).
    fn census(be: *KvBackend, local: claim.Identity, identity: page.Identity, writers_known: *u64) OpenError!PairVerdict {
        var verdict: PairVerdict = .none;
        var links: std.ArrayList(dir.Link) = .empty;
        defer links.deinit(be.gpa);
        var reader_ctx: DevicePages = .{ .be = be };
        const reader: dir.PageReader = .{ .ctx = &reader_ctx, .read = &DevicePages.read };
        dir.walkChain(be.gpa, reader, .{ .start = be.sb.appender_dir.start, .len = be.sb.appender_dir.len }, be.sb.node_size, .{ .start = be.sb.heap.start, .len = be.sb.heap.len }, be.sb.totalExtents(), &links) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.Io,
            error.Corrupt => blk: {
                log.err("meta volume {s}: the appender directory chain does not verify — refusing the join", .{be.path});
                break :blk error.Corrupt;
            },
        };
        for (links.items) |l| {
            var pair: u32 = 0;
            while (pair < l.header.pairs) : (pair += 1) {
                const imgs = dir.readPair(reader, l, pair) catch return error.Io;
                if (imgs.foreign) return error.Corrupt;
                const p = imgs.newest() orelse continue;
                if (p.state != .live) continue;
                writers_known.* += 1;
                if (verdict == .alive or !p.identity.sameMount(identity)) continue;
                verdict = if (proc.liveWriterPid(be.io, local, @truncate(identity.mount_slot), p.identity.writer_id)) |pid| .{ .alive = .{ .p = p, .pid = pid } } else .{ .crashed = p };
            }
        }
        // Appender 0 (the manager) is Live by definition of a joined open;
        // the directory holds appenders ≥ 1, so it is counted here.
        writers_known.* += 1;
        return verdict;
    }

    const DevicePages = struct {
        be: *KvBackend,

        fn read(ctx: *anyopaque, offset: u64, out: *[page.PAGE_LEN]u8) error{Io}!void {
            const self: *DevicePages = @ptrCast(@alignCast(ctx));
            const img = self.be.dev.readRange(self.be.gpa, offset, page.PAGE_LEN) catch return error.Io;
            defer self.be.gpa.free(img);
            @memcpy(out, img[0..page.PAGE_LEN]);
        }
    };

    fn readPageFn(ctx: *anyopaque, offset: u64, out: *[page.PAGE_LEN]u8) error{Io}!void {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx));
        var pages: DevicePages = .{ .be = self.be };
        return DevicePages.read(&pages, offset, out);
    }

    /// `SQUEEZEFS_SYM_RING_KB`: explicit wins inside the volume's ceiling
    /// and refuses above it; absent = 0 = the manager derives.
    fn ringAsk(be: *KvBackend) OpenError!u64 {
        const kib = knobs.optIntKnob("SQUEEZEFS_SYM_RING_KB", u64, be.env) orelse return 0;
        return region.ringBytesExplicit(kib, be.sb.volume_len) catch {
            log.err("meta volume {s}: SQUEEZEFS_SYM_RING_KB={d} is above this volume's ring ceiling of {d} bytes — refusing the join", .{ be.path, kib, region.ringCeiling(be.sb.volume_len) });
            return error.Rejected;
        };
    }

    // ---- the pool: the grant mirror's census, the refill, the return ----

    /// The pool's unclaimed runs as extent indices (granted ∧ free in the
    /// mirror), coalesced ascending.
    pub fn unclaimedRuns(self: *JoinedSet, out: *std.ArrayList(grant.GrantRun)) Allocator.Error!void {
        self.bits_lock.lockUncancelable(self.be.io);
        defer self.bits_lock.unlock(self.be.io);
        var it = self.granted_bits.iterator(.{});
        while (it.next()) |idx| {
            if (self.be.alloc.isAllocated(idx)) continue;
            if (out.items.len > 0 and out.items[out.items.len - 1].end() == idx) {
                out.items[out.items.len - 1].len += 1;
            } else try out.append(self.gpa, .{ .start = idx, .len = 1 });
        }
    }

    fn unclaimedCount(self: *JoinedSet) u64 {
        self.bits_lock.lockUncancelable(self.be.io);
        defer self.bits_lock.unlock(self.be.io);
        return self.unclaimedCountLocked();
    }

    fn unclaimedCountLocked(self: *JoinedSet) u64 {
        var n: u64 = 0;
        var it = self.granted_bits.iterator(.{});
        while (it.next()) |idx| {
            if (!self.be.alloc.isAllocated(idx)) n += 1;
        }
        return n;
    }

    /// `held + unclaimed + returned ≡ granted` over the mirror: held = the
    /// granted extents the mirror shows claimed (images, pending frees).
    fn checkClosure(self: *JoinedSet) void {
        if (!self.closureHolds()) stats.extent_grant_closure_violations.fire("the joiner's grant pool lost or gained an extent outside a grant or a return");
    }

    pub fn closureHolds(self: *JoinedSet) bool {
        self.bits_lock.lockUncancelable(self.be.io);
        defer self.bits_lock.unlock(self.be.io);
        const unclaimed = self.unclaimedCountLocked();
        const held = self.granted_bits.count() - unclaimed;
        return held + unclaimed + self.returned == self.granted;
    }

    /// A slot lease's custody move as this mount's grant sees it (0003
    /// §AD.1; the manager's entry moved the record): IN — the installed
    /// tree's live images join the grant as HELD (the mirror shows them
    /// claimed: they are images), so an SMO of ours that retires one
    /// recycles an extent the record grants; OUT — the released tree's
    /// images leave it (the closure reads them as returned; the mirror
    /// keeps them claimed — the tree's next maintainer owns them).
    pub fn transferImages(self: *JoinedSet, images: []const u64, way: manager.Manager.ImagesMove) void {
        {
            self.bits_lock.lockUncancelable(self.be.io);
            defer self.bits_lock.unlock(self.be.io);
            var n: u64 = 0;
            for (images) |e| {
                const idx: usize = @intCast(e);
                switch (way) {
                    .gain => if (!self.granted_bits.isSet(idx)) {
                        self.granted_bits.set(idx);
                        n += 1;
                    },
                    .lose => if (self.granted_bits.isSet(idx)) {
                        self.granted_bits.unset(idx);
                        n += 1;
                    },
                }
            }
            switch (way) {
                .gain => self.granted += n,
                .lose => self.returned += n,
            }
        }
        self.checkClosure();
    }

    /// The SMO context's retirement guard (`smo.GrantHolds`): an image this
    /// mount's SMO retires recycles into the pool only if the grant holds
    /// it — after the custody moves every image of a tree this mount
    /// leases does.
    pub fn grantHolds(self: *JoinedSet) smo.GrantHolds {
        return .{ .ctx = self, .holds = &holdsFn };
    }

    fn holdsFn(ctx: *anyopaque, extent: u64) bool {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx));
        self.bits_lock.lockUncancelable(self.be.io);
        defer self.bits_lock.unlock(self.be.io);
        return extent < self.granted_bits.bit_length and self.granted_bits.isSet(@intCast(extent));
    }

    /// The pool's target (charter §5.5 "Extent grants"): the explicit
    /// knob, else `clamp(max(2 × ewma_smo_rate × failover_bound_s +
    /// promised, 8 + M), promised, GRANT_EXTENTS_MAX)` — the joiner
    /// measures its own rate and names its size; the heap-share cap is
    /// the manager's (an ask past it is `Rejected`; the joiner then asks
    /// the cap). A storm's joiner holds a failover's worth of images, so a
    /// manager outage shorter than the bound never answers the app
    /// `GrantExhausted` (0002 row 353).
    fn poolTarget(self: *JoinedSet) u64 {
        const bound = grant.failoverBoundMs(self.be.gate_ns / std.time.ns_per_ms, self.be.replayStats().replay_ns / std.time.ns_per_ms);
        const derived = grant.joinedGrantDerived(self.smo_ewma_milli_per_s, bound);
        return grant.resolveGrantExtents(knobs.optIntKnob("SQUEEZEFS_SYM_GRANT_EXTENTS", u64, self.be.env), grant.joinedPoolTarget(derived, self.be.cache.heapPromised(), grant.joinedPoolFloor(self.m), grant.GRANT_EXTENTS_MAX));
    }

    /// The SMO-rate fold at the cadence: the mirror's claims since the
    /// last mark, less the surplus withdrawals (claims that are returns,
    /// not images), over the elapsed time.
    fn foldSmoRate(self: *JoinedSet) void {
        self.pool_lock.lockUncancelable(self.be.io);
        defer self.pool_lock.unlock(self.be.io);
        const now = clock.monotonicNs();
        const claims = self.be.alloc.claimsTotal() -| self.rate_withdrawn;
        if (self.rate_mark_ns != 0) {
            self.smo_ewma_milli_per_s = grant.smoRateFold(self.smo_ewma_milli_per_s, claims -| self.rate_mark_claims, now -| self.rate_mark_ns);
            stats.extent_grant_smo_ewma_milli_per_s.set(self.smo_ewma_milli_per_s);
        }
        self.rate_mark_claims = claims;
        self.rate_mark_ns = now;
    }

    /// The mirror's low-water hook (`alloc_ext.LowWaterHook`), armed by the
    /// backend once the mirror stands: a claim that crosses the refill
    /// mark kicks the pool cadence at once on its own flight — the
    /// PROACTIVE refill the spec names (§5.2), driven by the pool's state
    /// rather than the checkpoint clock (a storm right after the join
    /// drains the floor's SMO headroom inside one cadence; a manager
    /// death in that window would otherwise answer the app `GrantExhausted`).
    pub fn armPoolRefill(self: *JoinedSet) void {
        self.be.alloc.installLowWater(.{ .ctx = self, .run = &lowWaterRun }, grant.joinedRefillMark(self.poolTarget(), self.be.cache.heapPromised()));
        self.pool_armed = true;
    }

    fn lowWaterRun(ctx: *anyopaque) void {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx));
        if (self.left.load(.acquire) or self.refill_busy.swap(true, .acq_rel)) return;
        self.refill.spawn(self.be.io, refillRun, .{self}) catch self.refill_busy.store(false, .release);
    }

    fn refillRun(self: *JoinedSet) Io.Cancelable!void {
        defer self.refill_busy.store(false, .release);
        stats.extent_grant_refill_kicks.inc();
        self.poolCadence();
    }

    /// At the cadence (the checkpoint's page write) and on the low-water
    /// kick: refill when the unclaimed headroom halves — the top-up to
    /// the target (the wire carries no page word, so the joiner names the
    /// difference; past the manager's cap the pool it got is the target's
    /// ceiling); return the surplus above twice the target (a pool that
    /// outgrew its target after a storm of frees); the mirror's mark
    /// follows the target.
    pub fn poolCadence(self: *JoinedSet) void {
        self.pool_lock.lockUncancelable(self.be.io);
        defer self.pool_lock.unlock(self.be.io);
        const want_target = self.poolTarget();
        const target = grant.joinedCappedTarget(want_target, self.capped_pool);
        const unclaimed = self.unclaimedCount();
        self.be.alloc.setLowWater(grant.joinedRefillMark(target, self.be.cache.heapPromised()));
        if (grant.joinedRefillDue(unclaimed -| self.be.cache.heapPromised(), target)) {
            var runs: std.ArrayList(grant.GrantRun) = .empty;
            defer runs.deinit(self.gpa);
            // The law's want, not the ceiling: an ask that fits the cap again lifts it.
            var want: u32 = @intCast(@min(want_target -| unclaimed, grant.GRANT_EXTENTS_MAX));
            if (want == 0) return;
            self.wire.extentGrant(self.appenderId(), want, &runs) catch |e| switch (e) {
                error.Rejected => {
                    // Past the manager's heap-share cap: the cap itself (0).
                    stats.extent_grant_asks_capped.inc();
                    want = 0;
                    self.wire.extentGrant(self.appenderId(), 0, &runs) catch |e2| {
                        log.debug("meta volume {s}: ExtentGrant(cap) did not land this cadence ({s}); the pool holds {d} unclaimed of a target of {d}", .{ self.be.path, @errorName(e2), unclaimed, target });
                        return;
                    };
                },
                else => {
                    log.debug("meta volume {s}: ExtentGrant({d}) did not land this cadence ({s}); the pool holds {d} unclaimed of a target of {d}", .{ self.be.path, want, @errorName(e), unclaimed, target });
                    return;
                },
            };
            for (runs.items) |r| {
                {
                    self.bits_lock.lockUncancelable(self.be.io);
                    defer self.bits_lock.unlock(self.be.io);
                    var e = r.start;
                    while (e < r.end()) : (e += 1) {
                        if (self.granted_bits.isSet(@intCast(e))) continue;
                        self.granted_bits.set(@intCast(e));
                        self.granted += 1;
                    }
                }
                self.be.alloc.absorbGranted(.{ .start = r.start, .len = r.len });
            }
            self.capped_pool = if (want == 0) self.unclaimedCount() else null;
            stats.extent_grant_refills.inc();
            self.checkClosure();
            return;
        }
        if (unclaimed > 2 * target) {
            var surplus: std.ArrayList(u64) = .empty;
            defer surplus.deinit(self.gpa);
            while (self.unclaimedCount() > target) {
                const e = self.be.alloc.withdrawGranted() orelse break;
                surplus.append(self.gpa, e) catch break;
            }
            // Withdrawals are claims on the mirror, not images.
            self.rate_withdrawn += surplus.items.len;
            if (surplus.items.len == 0) return;
            var wire_runs: std.ArrayList(verbs.GrantRunWire) = .empty;
            defer wire_runs.deinit(self.gpa);
            std.mem.sort(u64, surplus.items, {}, std.sort.asc(u64));
            for (surplus.items) |e| {
                if (wire_runs.items.len > 0 and wire_runs.items[wire_runs.items.len - 1].start + wire_runs.items[wire_runs.items.len - 1].len == e) {
                    wire_runs.items[wire_runs.items.len - 1].len += 1;
                } else wire_runs.append(self.gpa, .{ .start = e, .len = 1, .reserved = 0 }) catch break;
            }
            _ = self.wire.returnExtents(self.appenderId(), wire_runs.items) catch {
                // The return did not land: the extents go back to the pool.
                for (surplus.items) |e| self.be.alloc.absorbGranted(.{ .start = e, .len = 1 });
                return;
            };
            {
                self.bits_lock.lockUncancelable(self.be.io);
                defer self.bits_lock.unlock(self.be.io);
                for (surplus.items) |e| self.granted_bits.unset(@intCast(e));
                self.returned += surplus.items.len;
            }
            stats.extent_grant_returns.inc();
            sym.stats.extent_grant_recycled.add(surplus.items.len);
            self.checkClosure();
        }
    }

    // ---- the page ----

    /// The page plan executed: the shadow registry carries the backend's
    /// seq offset, every slot the directory-first law names, one barrier
    /// unless the cycle's own covers it.
    pub fn writePages(self: *JoinedSet, from_cycle: bool) error{ Io, Held, Corrupt, OutOfMemory }!void {
        const r = self.core();
        r.reg.recoverSeqOffset(self.be.reg.seqOffset());
        var plan = r.planPageWrite() catch return error.Corrupt;
        for (plan.slice()) |w| {
            self.be.pool.writeAt(self.be.path, w.offset, &w.image) catch |e| return self.mapWrite(e);
            sym.stats.appender_page_writes.inc();
        }
        if (!from_cycle) self.be.dev.barrier() catch |e| return self.mapWrite(e);
        r.pageWritten(&plan);
    }

    /// A metadata read's EIO during a preempt-and-abort (decision 0004 §4.5.3).
    /// Unregistered is the S2 signal: park before this member's next write.
    pub fn drainAfterReadEio(self: *JoinedSet) pr.Barrier {
        const f = self.fence orelse return .unknown;
        const ans = f.client.drainBarrier();
        if (ans == .unregistered) {
            self.post_preempt_registered.store(false, .release);
            parkForSuccession(self);
        }
        return ans;
    }

    /// The manager mux died (clean unmount, crash, or idle reap / TCP reset).
    /// Park at once so acks are held before a successor's preempt-all can
    /// fence an in-flight journal write. Marks `link_lost` (not `confirmed`)
    /// so `probeSameManagerIfLinkLost` can release the park if the same
    /// manager is still alive and our host stayed registered. A reply timeout
    /// does not take this path.
    fn onManagerLinkLost(ctx: ?*anyopaque) void {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx.?));
        if (self.left.load(.acquire)) return;
        log.warn("meta volume {s}: the manager link was lost — parked to hold acks until a successor admits the reclaim", .{self.be.path});
        parkForSuccessionMode(self, .link_lost);
    }

    fn parkForSuccession(ctx: ?*anyopaque) void {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx.?));
        parkForSuccessionMode(self, .confirmed);
    }

    fn parkForSuccessionMode(self: *JoinedSet, mode: enum { link_lost, confirmed }) void {
        if (self.membershipHoldActive()) return;
        // No device fence (a file, a loop device, RESCAP 0): there is no
        // metadata registration for the succession hold to wait on. Upgrading
        // a T_self park to succession would keep the gate parked until
        // T_park_max and poison the joiner (the kill-matrix rows).
        if (self.fence == null) return;
        const now = clock.monotonicNs();
        // Mark `reregister` and reopen `resolution` BEFORE parking `park_gate`
        // so neither `censusBeat` nor any observer seeing `park_gate.isParked()`
        // can observe a stale `.none` word and release the park prematurely.
        switch (mode) {
            .confirmed => self.reregister.markConfirmed(),
            .link_lost => {
                _ = self.reregister.markLinkLost();
                // Allow the next follower tick to probe immediately.
                self.last_link_probe_ns.store(0, .monotonic);
            },
        }
        _ = self.resolution.reopen();
        _ = self.park_gate.parkFor(.succession, now);
        // The other volumes must publish a post-park registration before
        // this one releases a held write (W26). Marking ourselves would
        // deadlock: each side waits for a flag only the other clears.
        // A volume with no commit of its own never takes the T_self park,
        // so its beat never reaches `successionReregister` (that bails
        // unless this gate is parked) and the preempt-all's key stays gone.
        for (self.peers) |be| {
            if (be == self.be) continue;
            const js = be.joined orelse continue;
            // The peer is parked either way (the cross-volume hold: its beat
            // releases it once no key is outstanding). Only a peer that has
            // not re-registered since it was last unregistered owes a key;
            // the flags land before the park so its beat cannot release in
            // between.
            const owes_key = !js.post_preempt_registered.load(.acquire);
            if (owes_key) {
                js.succession_key_outstanding.store(true, .release);
                switch (mode) {
                    .confirmed => js.reregister.markConfirmed(),
                    .link_lost => {
                        _ = js.reregister.markLinkLost();
                        js.last_link_probe_ns.store(0, .monotonic);
                    },
                }
            }
            _ = js.park_gate.parkFor(.succession, now);
            if (owes_key) _ = js.resolution.reopen();
        }
    }

    /// True when a still-standing host key may release this succession park.
    /// False while this park still owes a post-succession re-registration:
    /// the previous manager's key can remain visible until the successor's
    /// preempt-all, and treating it as a clear lets an acked landing hit
    /// the fence and fail-stop.
    fn registrationClearsPark(self: *const JoinedSet) bool {
        return !self.reregister.isPending();
    }

    /// A device write refusal while this succession park still owes a
    /// re-registration, or while the gate is already parked, is Held.
    pub fn writeRefusalIsHeld(self: *const JoinedSet) bool {
        if (self.readmit.obs.manages or !self.readmit.obs.own_page_live) return false;
        return self.park_gate.isParked() or self.reregister.isPending();
    }

    const LinkTruth = struct {
        ctx: *anyopaque,
        read: *const fn (ctx: *anyopaque) TruthSample,
    };

    const TruthSample = struct {
        page0_writer: u64 = 0,
        page0_term: u64 = 0,
        page0_live: bool = false,
        report: member_fence.ReportView = .{},
    };

    fn liveDeviceTruth(ctx: *anyopaque) TruthSample {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx));
        var sample: TruthSample = .{ .report = self.reservationReport() };
        const pages = devicePages(self.be.gpa, self.be) catch return sample;
        defer self.be.gpa.free(pages);
        var views: [64]member_fence.PageView = undefined;
        if (page0Owner(fillPageViews(pages, &views))) |p0| {
            sample.page0_writer = p0.writer_id;
            sample.page0_term = p0.term;
            sample.page0_live = true;
        }
        return sample;
    }

    /// Judge whether `sample` confirms the SAME manager and a standing host
    /// registration, or proves a succession / unregistration (`confirmed`).
    const SameManagerCheck = enum { still_same, confirmed_succession, inconclusive };

    fn judgeSameManager(self: *const JoinedSet, s: TruthSample) SameManagerCheck {
        if (s.report.readable and !s.report.host_registered) return .confirmed_succession;
        if (s.page0_live and self.mgr_writer != 0) {
            if (s.page0_writer != self.mgr_writer or (self.mgr_term != 0 and s.page0_term != self.mgr_term)) {
                return .confirmed_succession;
            }
        }
        if (!s.report.readable or !s.report.host_registered) return .inconclusive;
        if (!s.page0_live or self.mgr_writer == 0) return .inconclusive;
        return .still_same;
    }

    /// Off-checkpoint probe (called from `JoinedHalf.follow`): if this volume
    /// is parked ONLY because `onManagerLinkLost` fired (e.g. a quiet session
    /// reaped by `SESSION_IDLE_TIMEOUT_MS` or a transient TCP reset), verify
    /// that the same manager still answers `ping` while appender 0's page and
    /// our host registration remain unchanged, then clear `link_lost` via an
    /// ABA-proof CAS. A cleanly unmounted or crashed manager fails `ping`
    /// (`ECONNREFUSED`), and any device unregistration or successor page
    /// upgrades the word to `confirmed` so only `successionReregister` clears.
    pub fn probeSameManagerIfLinkLost(self: *JoinedSet) void {
        if (self.reregister.state() != .link_lost) return;
        const now = clock.monotonicNs();
        const prev = self.last_link_probe_ns.load(.monotonic);
        if (prev != 0 and now -| prev < LINK_PROBE_MIN_INTERVAL_NS) return;
        self.last_link_probe_ns.store(now, .monotonic);
        _ = self.probeSameManagerWith(.{ .ctx = self, .read = &liveDeviceTruth });
    }

    fn probeSameManagerWith(self: *JoinedSet, truth: LinkTruth) bool {
        const snap = self.reregister.snapshot();
        if (ReregisterWord.stateOf(snap) != .link_lost) return false;
        if (self.left.load(.acquire) or self.membershipHoldActive()) return false;
        switch (self.judgeSameManager(truth.read(truth.ctx))) {
            .still_same => {},
            .confirmed_succession => {
                self.reregister.markConfirmed();
                return false;
            },
            .inconclusive => return false,
        }
        _ = self.link.call(.{ .ping = .{} }) catch return false;
        switch (self.judgeSameManager(truth.read(truth.ctx))) {
            .still_same => {},
            .confirmed_succession => {
                self.reregister.markConfirmed();
                return false;
            },
            .inconclusive => return false,
        }
        if (!self.link.hasLiveMux()) return false;
        if (!self.reregister.clearIfUnchangedLinkLost(snap)) return false;
        self.succession_key_outstanding.store(false, .release);
        log.info("meta volume {s}: manager link re-established to the same manager (writer {d}, term {d}) while host stayed registered — releasing link-loss park", .{ self.be.path, self.mgr_writer, self.mgr_term });
        if (!self.peerKeyOutstanding() and self.park_gate.reason == .succession) {
            _ = self.park_gate.release(0, 0);
            _ = self.resolution.clear();
        }
        return true;
    }

    /// Capture the generation, reopen the word, and park. The lane waits
    /// for a later `clear` after re-registration (decision 0004 §4.16).
    pub fn holdWriteRefusal(self: *JoinedSet) member_fence.Answer {
        const gen = if (self.readmit.word) |w| w.snapshot().gen else 0;
        if (self.readmit.word) |w| _ = w.reopen();
        if (self.readmit.on_held) |f| f(self.readmit.on_held_ctx);
        return .{ .verdict = .held, .gen = gen };
    }

    fn peerKeyOutstanding(self: *JoinedSet) bool {
        for (self.peers) |be| {
            if (be == self.be) continue;
            const js = be.joined orelse return true;
            if (js.succession_key_outstanding.load(.acquire)) return true;
        }
        return false;
    }

    /// The hold FIFO is present and the one-shot hold has not finished, or
    /// the membership thread is already blocked in it.
    fn membershipHoldActive(self: *JoinedSet) bool {
        if (self.member_beat_held.load(.acquire)) return true;
        if (self.member_beat_hold_done.load(.acquire)) return false;
        const path = self.member_beat_hold_path orelse return false;
        Io.Dir.cwd().access(self.be.io, path, .{}) catch return false;
        self.member_beat_held.store(true, .release);
        return true;
    }

    /// The file is present: skip succession re-registration this beat.
    fn successionReassertHeld(self: *JoinedSet) bool {
        const path = self.succession_reassert_hold_path orelse return false;
        Io.Dir.cwd().access(self.be.io, path, .{}) catch return false;
        if (self.succession_reassert_logged.cmpxchgStrong(false, true, .acq_rel, .acquire) == null) {
            log.warn("SQUEEZEFS_TEST_SUCCESSION_REASSERT_HOLD — re-registration holds until {s} is removed", .{path});
        }
        return true;
    }

    /// Drop the growth retry once the hold file is gone and growth is idle
    /// or has landed. A present file keeps the retry up.
    fn dropGrowthHold(self: *JoinedSet) void {
        if (!self.succession_reassert_growth) return;
        if (self.successionReassertHeld()) return;
        self.succession_reassert_growth = false;
    }

    fn mapWrite(self: *JoinedSet, e: anyerror) error{ Io, Held } {
        if (member_fence.isHeld(self.be.dev.readmit, self.be.dev.readmit_ctx, e, .write)) return error.Held;
        return member_fence.mapDeviceWrite(e);
    }

    /// `RecordSource.appenderPages` on a joiner — the record's ONE durable
    /// home (spec §2.5): the ring's head and tail, the cycle's seq, the
    /// pool's largest runs, the slot plane's ranked entries; then the pool
    /// cadence and the slot cadence's flight.
    pub fn onCheckpoint(self: *JoinedSet, rec: *const ledger.LedgerRecord) checkpoint_cycle.IoError!void {
        const r = self.core();
        r.page.head_hint = self.be.core.headPos();
        r.page.ledger_tail_seq = rec.journal_tail_seq;
        r.page.ckpt_seq = rec.seq;
        var runs: std.ArrayList(grant.GrantRun) = .empty;
        defer runs.deinit(self.gpa);
        self.unclaimedRuns(&runs) catch return error.Io;
        r.page.grants = grant.pageRunsOf(runs.items);
        self.be.slots.planPage(self.appenderId(), r) catch return error.Io;
        self.writePages(true) catch |e| return switch (e) {
            error.Held => error.Held,
            else => error.Io,
        };
        self.tail_written = rec.journal_tail_seq;
        self.be.slots.pageLanded(r);
        // The rates fold on the checkpoint clock alone (a kicked cadence
        // would sample a fraction of a cycle).
        self.foldSmoRate();
        self.foldCommitRate();
        self.poolCadence();
        self.be.slots.kickCadence();
    }

    // ---- the ring's growth (spec §3.3, the joiner's side) ----

    /// The commit-rate fold per cycle (`ring_growth.foldCommitRate`): the
    /// ring derivation's measured input (charter §5.5 "`clamp(2 ×
    /// ewma_commit_bytes/s × CHECKPOINT_MAX_AGE, …)`").
    fn foldCommitRate(self: *JoinedSet) void {
        const now = clock.monotonicNs();
        const head = self.be.core.headPos();
        self.commit_ewma_bytes_per_s = ring_growth.foldCommitRate(self.commit_ewma_bytes_per_s, head, self.head_at_last_fold, now -| self.fold_mark_ns);
        self.head_at_last_fold = head;
        self.fold_mark_ns = now;
        stats.joined_commit_ewma_bytes_per_s.set(self.commit_ewma_bytes_per_s);
    }

    /// The conveyor's growth-gate seam.
    pub fn growthGateSeam(self: *JoinedSet) conveyor.GrowthGate {
        return .{ .ctx = &self.gate, .enter = &gateEnter, .leave = &gateLeave, .windowLeft = &gateWindowLeft };
    }

    fn gateEnter(ctx: *anyopaque) void {
        const g: *ring_growth.Gate = @ptrCast(@alignCast(ctx));
        g.enter();
    }

    fn gateLeave(ctx: *anyopaque) void {
        const g: *ring_growth.Gate = @ptrCast(@alignCast(ctx));
        g.leave();
    }

    fn gateWindowLeft(ctx: *anyopaque) void {
        const g: *ring_growth.Gate = @ptrCast(@alignCast(ctx));
        g.noteWindowLeft();
    }

    /// The checkpoint task's `after_tick` seam: the member-fence beat runs
    /// while a succession is pending and on each cycle that landed; ring
    /// growth is judged once per cycle that landed. The succession hold's
    /// page write returns Held, so the seq does not move; the flag keeps
    /// the slot cadence running and retries growth until the hold is idle
    /// or has landed.
    pub fn afterTick(ctx: *anyopaque) void {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx));
        const seq = self.be.cp.checkpointSeq();
        if (self.left.load(.acquire) or self.dismounting.load(.acquire)) return;
        const cycle_landed = seq != self.grow_judged_at_seq;
        const succession_pending = self.park_gate.isParked() or self.resolution.snapshot().state == .pending;
        if (cycle_landed or succession_pending) {
            if (!self.membershipHoldActive()) self.censusBeat();
        }
        if (tickKicksCadence(cycle_landed, succession_pending, self.succession_reassert_growth)) self.be.slots.kickCadence();
        if (!cycle_landed and !self.succession_reassert_growth) return;
        if (cycle_landed) self.grow_judged_at_seq = seq;
        self.growRingIfDue();
    }

    /// Whether a tick kicks the slot cadence. On a joiner the kick rides
    /// `onCheckpoint`, and a HELD page write (the member fenced or
    /// unregistered) ends `onCheckpoint` before it — so while the member is
    /// parked for succession and no cycle landed, the tick kicks it. The
    /// cadence is the resource law (the forced shrink to `M`, the LRU
    /// release past the page budget) and owes the registration path
    /// nothing: a held member's transfer defers (`HandoverDeferred`). Until
    /// 2026-12-04 the tick kicked only under `succession_reassert_growth`,
    /// which the member-fence beat sets only when `wantsRegister` — a
    /// readable report AND no writes outstanding — so with ring growth
    /// deferred the cadence got no pass for the whole hold and the idle
    /// surplus slot was never offered (F12, ~1 in 15 gates).
    pub fn tickKicksCadence(cycle_landed: bool, succession_pending: bool, growth_hold: bool) bool {
        return growth_hold or (!cycle_landed and succession_pending);
    }

    /// The member-fence beat: every appender page as the device holds it,
    /// and one reservation report from this joiner's metadata client. A
    /// failed report stays unreadable and does not invent a registration.
    /// A latch is the fence rung; a hold is the succession park, from
    /// `Readmit.beat`. An unregistered current member then re-registers
    /// through the rule once already-submitted writes have completions.
    fn censusBeat(self: *JoinedSet) void {
        self.resolution.noteTick();
        if (self.left.load(.acquire) or self.membershipHoldActive()) return;
        const pages = devicePages(self.be.gpa, self.be) catch return;
        defer self.be.gpa.free(pages);
        var views: [64]member_fence.PageView = undefined;
        const mapped = fillPageViews(pages, &views);
        const r = self.core();
        const who = member_fence.SelfView{
            .appender_id = self.appenderId(),
            .writer_id = r.page.identity.writer_id,
            .node_token = r.page.identity.node_token,
            .term = r.page.term,
            .mgr_writer = self.mgr_writer,
            .mgr_term = self.mgr_term,
            .grant_term = self.grant_term.load(.acquire),
            .meta_rtype = nvme.RTYPE_WEAR,
        };
        const currency = self.liveOnEveryJoined(who);
        const evicted = currency == .dead and self.evictedOnEveryJoined(who);
        if (currency == .dead and !evicted) {
            self.readmit.obs.own_page_live = false;
            self.resolution.terminate();
            if (self.left.load(.acquire)) return;
            _ = self.be.lane.latch.noteFence("the member-fence beat");
            return;
        }
        if (currency == .unreadable) return;
        if (evicted) self.readmit.obs.own_page_live = false;
        // A Recovered/Recovering own page is §BS eligibility, not a fence.
        // Fall through so the beat still repoints at the successor and a
        // two-volume joiner can re-register (F6). The latch below is skipped.
        const report = self.reservationReport();
        if (report.readable and !report.host_registered) {
            self.post_preempt_registered.store(false, .release);
            if (self.park_gate.isParked()) self.reregister.markConfirmed();
        }
        if (report.readable and report.host_registered and self.registrationClearsPark()) self.succession_key_outstanding.store(false, .release);
        self.readmit.hold_clear = self.peerKeyOutstanding();
        const verdict = self.readmit.beat(who, mapped, report);
        if (self.readmit.obs.successor_page) {
            self.reregister.markConfirmed();
            self.link.repointIfMoved();
            if (self.park_gate.isParked()) {
                if (page0Owner(mapped)) |p0| {
                    const t_owner_ms = shard.tOwnerMsFromEnv(self.be.env);
                    const elapsed_ms = self.park_gate.parkedAgeNs(clock.monotonicNs()) / std.time.ns_per_ms;
                    if (self.park_gate.extendTo(p0.term, elapsed_ms +| t_owner_ms +| park.graceMs(t_owner_ms))) {
                        member_fence.stats.meta_pr_park_extensions.inc();
                    }
                }
            }
        }
        if (self.readmit.obs.host_registered and !self.readmit.hold_clear and self.registrationClearsPark()) {
            if (page0Owner(mapped)) |p0| {
                self.mgr_writer = p0.writer_id;
                self.mgr_term = p0.term;
            }
            if (self.park_gate.reason == .succession) _ = self.park_gate.release(0, 0);
        }
        if (verdict == .latch and !evicted) {
            if (self.left.load(.acquire)) return;
            _ = self.be.lane.latch.noteFence("the member-fence beat");
        }
        if (member_fence.wantsRegister(self.readmit.obs, report.readable, self.be.pool.writesOutstanding() == 0, self.readmit.word)) {
            if (self.successionReassertHeld()) {
                self.succession_reassert_growth = true;
            } else {
                const release_kick = self.succession_reassert_growth;
                self.successionReregister(who);
                if (release_kick) self.be.slots.kickCadence();
            }
        }
        self.readmit.hold_clear = false;
    }

    /// Pre-sleep re-check callback for `self.resolution` (decision 0004
    /// §4.5.3, §4.5.7): three-valued R-1 across every joined volume, then
    /// the metadata reservation report.
    fn recheckResolution(ctx: ?*anyopaque) member_fence.RecheckVerdict {
        const self: *JoinedSet = @ptrCast(@alignCast(ctx.?));
        if (self.left.load(.acquire)) return .dead;
        const r = self.core();
        const who = member_fence.SelfView{
            .appender_id = self.appenderId(),
            .writer_id = r.page.identity.writer_id,
            .node_token = r.page.identity.node_token,
            .term = r.page.term,
            .mgr_writer = self.mgr_writer,
            .mgr_term = self.mgr_term,
            .grant_term = self.grant_term.load(.acquire),
            .meta_rtype = nvme.RTYPE_WEAR,
        };
        return switch (self.liveOnEveryJoined(who)) {
            .dead => .dead,
            .unreadable => .unreadable,
            .live => blk: {
                const report = self.reservationReport();
                if (!report.readable) break :blk .unreadable;
                if (!self.registrationClearsPark()) break :blk .unregistered;
                if (report.rtype == 0 or (report.rtype == who.meta_rtype and report.host_registered)) {
                    if (report.host_registered) self.succession_key_outstanding.store(false, .release);
                    if (self.peerKeyOutstanding()) break :blk .unregistered;
                    if (self.park_gate.reason == .succession) _ = self.park_gate.release(0, 0);
                    if (self.readmit.on_cleared) |f| f(self.readmit.on_cleared_ctx);
                    break :blk .registered;
                }
                break :blk .unregistered;
            },
        };
    }

    /// Register through the stale-sibling rule (C3) after the park has
    /// stopped new submissions and already-submitted writes have
    /// completions (DO.33). A failed post-check withdraws a fresh
    /// registration (C2): this incarnation's page must be Live under its
    /// writer id, node token and term on every joined volume (§DN.2).
    fn successionReregister(self: *JoinedSet, who: member_fence.SelfView) void {
        // The park's on_held has marked the other volumes. A clear inside
        // finishReregister's beat would release this volume's waiters
        // before those keys are back. On a multi-volume set the last
        // volume to register has no peer still outstanding, so the beat
        // would wake the write before the log below; hold the clear until
        // that log has landed. A single volume keeps the beat's clear.
        self.readmit.hold_clear = self.peerKeyOutstanding() or self.peers.len > 1;
        const f = self.fence orelse return;
        if (!self.park_gate.isParked()) return;
        if (self.be.pool.writesOutstanding() != 0) return;
        f.reg.lock() catch return;
        defer f.reg.unlock();
        const ctx: host_fence.RuleContext = .{
            .gpa = self.be.gpa,
            .env = self.be.env,
            .path = self.be.path,
            .local = proc.localIdentity(),
            .node_token = who.node_token,
            .vol_index = self.be.index,
            .taking_manager = false,
        };
        const outcome = runSuccessionRegister(
            ctx,
            &f.reg,
            f.client,
            .{ .ctx = self.be, .read = &devicePagesFn },
            who,
            self.readmit.seen,
            self.readmit.word,
            &self.withdraw_drain,
            self.withdraw_timeout_ns,
            host_fence.joinRegister(self.be.env),
        );
        switch (outcome) {
            .refused => return,
            .withdrawn => {
                self.readmit.obs.host_registered = false;
                self.resolution.terminate();
                if (self.left.load(.acquire)) return;
                _ = self.be.lane.latch.noteFence("the member-fence beat");
            },
            .fresh, .adopted => {
                const currency = self.liveOnEveryJoined(who);
                if (currency == .unreadable) return;
                const pages = if (currency == .live) (devicePages(self.be.gpa, self.be) catch return) else &[_]page.Page{};
                defer if (currency == .live) self.be.gpa.free(pages);
                var views: [64]member_fence.PageView = undefined;
                const mapped = fillPageViews(pages, &views);
                const report = if (currency == .live) self.reservationReport() else member_fence.ReportView{};
                const verdict = self.readmit.finishReregister(
                    who,
                    mapped,
                    currency,
                    report,
                    f.client,
                    &self.withdraw_drain,
                    self.withdraw_timeout_ns,
                    outcome == .fresh,
                );
                if (verdict == .latch) {
                    if (currency == .dead and outcome == .fresh) {
                        log.warn("meta volume {s}: succession re-registration withdrawn — this incarnation's page is not Live on every joined volume (C2)", .{self.be.path});
                    }
                    if (self.left.load(.acquire)) return;
                    _ = self.be.lane.latch.noteFence("the member-fence beat");
                    return;
                }
                if (self.readmit.obs.host_registered) {
                    if (page0Owner(mapped)) |p0| {
                        self.mgr_writer = p0.writer_id;
                        self.mgr_term = p0.term;
                    }
                    // The log lands before the flag drops, so a peer that
                    // clears on seeing the flag already has this line.
                    log.warn("meta volume {s}: re-registered this host under key {x:0>16} after a succession", .{ self.be.path, f.client.key });
                    self.post_preempt_registered.store(true, .release);
                    self.succession_key_outstanding.store(false, .release);
                    self.reregister.clearReregistered();
                    if (!self.peerKeyOutstanding() and self.park_gate.isParked()) {
                        _ = self.park_gate.release(0, 0);
                        _ = self.resolution.clear();
                    }
                }
            },
        }
    }

    const PeerPagesReader = struct {
        ctx: *anyopaque,
        read: *const fn (ctx: *anyopaque, gpa: Allocator, be: *KvBackend) error{ Io, Corrupt, OutOfMemory }![]page.Page,
    };

    fn devicePagesRead(_: *anyopaque, gpa: Allocator, be: *KvBackend) error{ Io, Corrupt, OutOfMemory }![]page.Page {
        return devicePages(gpa, be);
    }

    /// C2: this incarnation is Live under its writer id, node token and
    /// term on every joined volume. An unreadable volume is not a death.
    fn liveOnEveryJoined(self: *JoinedSet, who: member_fence.SelfView) member_fence.Currency {
        var dummy: u8 = 0;
        return self.liveOnEveryJoinedWith(who, .{ .ctx = &dummy, .read = &devicePagesRead });
    }

    /// Identity of `be`'s own joined incarnation for per-volume C2 checks.
    /// Each metadata volume allocates its appender slot and advances its term
    /// independently, so comparing a peer volume's pages against `self`'s term
    /// falsely declares a live multi-MDT member dead whenever volumes' join
    /// histories diverge. Reads only immutable fields set before join returns.
    fn peerSelfView(self: *const JoinedSet, be: *const KvBackend, fallback: member_fence.SelfView) member_fence.SelfView {
        if (be == self.be) return fallback;
        const peer = be.joined orelse return fallback;
        const jr = &(peer.joiner.region orelse return fallback);
        return .{
            .appender_id = jr.appenderId(),
            .writer_id = jr.core.page.identity.writer_id,
            .node_token = jr.core.page.identity.node_token,
            .term = jr.core.page.term,
            .mgr_writer = 0,
            .meta_rtype = nvme.RTYPE_WEAR,
        };
    }

    fn liveOnEveryJoinedWith(self: *JoinedSet, who: member_fence.SelfView, reader: PeerPagesReader) member_fence.Currency {
        const backends: []const *KvBackend = if (self.peers.len > 0) self.peers else (&[_]*KvBackend{self.be})[0..];
        var unreadable = false;
        for (backends) |be| {
            const raw = reader.read(reader.ctx, self.be.gpa, be) catch {
                unreadable = true;
                continue;
            };
            defer self.be.gpa.free(raw);
            var views: [64]member_fence.PageView = undefined;
            const peer_who = self.peerSelfView(be, who);
            if (!member_fence.pageFacts(peer_who, fillPageViews(raw, &views), .{}).own_page_live) return .dead;
        }
        return if (unreadable) .unreadable else .live;
    }

    /// Every joined volume's own page is still Live, or is Recovering /
    /// Recovered under this incarnation (the manager evicted us). A
    /// usurped or missing page is not this case.
    fn evictedOnEveryJoined(self: *JoinedSet, who: member_fence.SelfView) bool {
        var dummy: u8 = 0;
        return self.evictedOnEveryJoinedWith(who, .{ .ctx = &dummy, .read = &devicePagesRead });
    }

    fn evictedOnEveryJoinedWith(self: *JoinedSet, who: member_fence.SelfView, reader: PeerPagesReader) bool {
        const backends: []const *KvBackend = if (self.peers.len > 0) self.peers else (&[_]*KvBackend{self.be})[0..];
        var any_evicted = false;
        for (backends) |be| {
            const raw = reader.read(reader.ctx, self.be.gpa, be) catch return false;
            defer self.be.gpa.free(raw);
            var views: [64]member_fence.PageView = undefined;
            const mapped = fillPageViews(raw, &views);
            const peer_who = self.peerSelfView(be, who);
            if (member_fence.pageFacts(peer_who, mapped, .{}).own_page_live) continue;
            if (!member_fence.ownPageAwaitingRejoin(peer_who, mapped)) return false;
            any_evicted = true;
        }
        return any_evicted;
    }

    const RegisterOutcome = enum { refused, adopted, fresh, withdrawn };

    fn runSuccessionRegister(
        ctx: host_fence.RuleContext,
        reg: *const host_fence.Registry,
        client: *pr.Client,
        pages: host_fence.PageSource,
        who: member_fence.SelfView,
        seen: member_fence.Seen,
        word: ?*member_fence.Resolution,
        drain: *member_fence.WithdrawDrain,
        timeout_ns: u64,
        register: host_fence.Register,
    ) RegisterOutcome {
        const fresh = host_fence.registerUnderRule(ctx, reg, client, pages, register) catch |e| {
            log.warn("meta volume {s}: succession re-registration refused ({s}) — the next beat tries again", .{ ctx.path, @errorName(e) });
            return .refused;
        };
        const raw = pages.read(pages.ctx, ctx.gpa) catch {
            // An unreadable page is not a death (C2 is three-valued).
            return if (fresh) .fresh else .adopted;
        };
        defer ctx.gpa.free(raw);
        var views: [64]member_fence.PageView = undefined;
        const facts = member_fence.pageFacts(who, fillPageViews(raw, &views), seen);
        if (!facts.own_page_live) {
            if (word) |w| w.terminate();
        }
        if (member_fence.shouldWithdraw(facts.own_page_live, word, fresh)) {
            if (member_fence.withdrawRegistration(client, drain, timeout_ns, fresh) == .drained) {
                log.warn("meta volume {s}: succession re-registration withdrawn — this incarnation's page is not Live", .{ctx.path});
            } else {
                log.warn("meta volume {s}: succession re-registration drain timed out — leaving registration standing for target fence (DC22)", .{ctx.path});
            }
            return .withdrawn;
        }
        if (!facts.own_page_live) return .withdrawn;
        return if (fresh) .fresh else .adopted;
    }

    fn fillPageViews(pages: []const page.Page, views: []member_fence.PageView) []member_fence.PageView {
        const n = @min(pages.len, views.len);
        for (pages[0..n], 0..) |p, i| {
            views[i] = .{
                .appender_id = p.appender_id,
                .state = switch (p.state) {
                    .free => .free,
                    .live => .live,
                    .recovering => .recovering,
                    .recovered => .recovered,
                },
                .writer_id = p.identity.writer_id,
                .node_token = p.identity.node_token,
                .term = p.term,
            };
        }
        return views[0..n];
    }

    /// A device refusal classifies from a fresh report, not the last beat
    /// (decision 0004 §4.5.3). The beat can still say this host is registered
    /// after a preempt-all removed it.
    pub fn noteDeviceRefusal(self: *JoinedSet) void {
        const report = self.reservationReport();
        if (report.readable and !report.host_registered) self.post_preempt_registered.store(false, .release);
        self.readmit.observeReport(report);
    }

    /// One metadata reservation report from this joiner's own client
    /// (`fence`). A joined mount has no guard. No fence (a file, a loop
    /// device, RESCAP 0, the seam), or a failed report, stays unreadable.
    /// Report does not take `pr_sem`.
    fn reservationReport(self: *JoinedSet) member_fence.ReportView {
        const f = self.fence orelse return .{};
        const facts = host_fence.reportFacts(f.client) catch return .{};
        return .{ .readable = true, .rtype = facts.rtype, .host_registered = facts.registered };
    }

    const Page0Owner = struct { writer_id: u64, term: u64 };

    fn page0Owner(pages: []const member_fence.PageView) ?Page0Owner {
        for (pages) |p| if (p.appender_id == 0 and p.state == .live) return .{ .writer_id = p.writer_id, .term = p.term };
        return null;
    }

    /// The pass count FIRST, then the window count: a pass tracks its
    /// window before it leaves the gate (`park_core_model.RetireModel`).
    fn windowEmpty(self: *JoinedSet) bool {
        return self.gate.passesInside() == 0 and self.be.cv.windowsInflight() == 0;
    }

    // ---- the retirement (a live member evicted re-joins in place) ----

    /// What the retirement leaves for the eligibility judgement (decision
    /// 0003 §BS): the old ring's landed head and whether everything this
    /// incarnation admitted landed inside the bound.
    pub const Retirement = struct {
        /// Every pass left and every window landed within one landing
        /// ceiling.
        drained: bool,
        /// The ring's head after the drain: past it nothing is written.
        head: u64,
        /// Reservations still open (a range never landed).
        open: usize,
    };

    /// THE RETIREMENT of this incarnation (charter §5.5 "A live member
    /// evicted …"): the home shard evicted it and recovered (or is
    /// recovering) its region, so nothing more may be admitted or written
    /// through it. In order: the latch refuses every new mutation
    /// (`Retired`: the conveyor's `Deferred`, nothing written, re-issued on
    /// the successor), the park gate RETIRED (a parked pass wakes and
    /// refuses its batch), the growth gate closed and drained — a pass
    /// that read RUNNING is inside it until its window is tracked
    /// (`park_core_model.RetireModel`) — bounded by one landing ceiling;
    /// then, under the SMO lock (a cycle in flight finishes first), the
    /// latch FAILED: no cycle, page or landing writes again. The growth
    /// gate re-opens onto the latch (later passes refuse at once).
    pub fn retireIncarnation(self: *JoinedSet) Retirement {
        const be = self.be;
        be.lane.latch.retire();
        _ = self.park_gate.retire();
        _ = self.gate.close();
        const ceiling_ns = checkpoint.checkpointLandingCeilingMs(be.cp.cfg.max_age_ms, be.cp.cfg.flush_interval_ms) * std.time.ns_per_ms;
        const drained = self.gate.awaitDrained(clock.monotonicNs() + ceiling_ns, self, windowEmpty);
        be.smo_lock.lockUncancelable(be.io);
        _ = be.lane.latch.failStop();
        be.smo_lock.unlock(be.io);
        if (self.fence) |f| f.declareRetired(self.appenderId(), self.core().page.term);
        self.gate.open();
        return .{ .drained = drained, .head = be.core.headPos(), .open = be.reg.openCount() };
    }

    /// This appender's page as the device holds it NOW: the newest valid
    /// image over its directory pair and — once a directory image names a
    /// first segment — the two ring-side slots (what the successor's
    /// recovery writes through). Null when the directory does not reach
    /// the id.
    pub fn readOwnPage(self: *JoinedSet) OpenError!?page.Page {
        const be = self.be;
        var links: std.ArrayList(dir.Link) = .empty;
        defer links.deinit(be.gpa);
        var reader_ctx: DevicePages = .{ .be = be };
        const reader: dir.PageReader = .{ .ctx = &reader_ctx, .read = &DevicePages.read };
        dir.walkChain(be.gpa, reader, .{ .start = be.sb.appender_dir.start, .len = be.sb.appender_dir.len }, be.sb.node_size, .{ .start = be.sb.heap.start, .len = be.sb.heap.len }, be.sb.totalExtents(), &links) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.Io,
            error.Corrupt => error.Corrupt,
        };
        const loc = dir.locate(self.appenderId(), dir.pairCount(be.sb.node_size));
        if (loc.chain_index >= links.items.len) return null;
        return pageAtPair(reader, links.items[loc.chain_index].extent, loc.pair);
    }

    /// The newest valid image of one directory pair's appender over its
    /// FOUR slots: the pair and — once a directory image names a first
    /// segment — the two ring-side slots a recovery writes through.
    fn pageAtPair(reader: dir.PageReader, extent: dir.Extent, pair: u32) OpenError!?page.Page {
        const dir_slots = dir.pairOffsets(extent, pair);
        var bufs: [page.PAGE_SLOTS][page.PAGE_LEN]u8 = undefined;
        var imgs: [page.PAGE_SLOTS]?[]const u8 = .{ null, null, null, null };
        for (dir_slots, 0..) |off, i| {
            reader.read(reader.ctx, off, &bufs[i]) catch return error.Io;
            imgs[i] = &bufs[i];
        }
        const dir_best = page.newestValid(.{ imgs[0], imgs[1], null, null }) catch return error.Corrupt;
        if (dir_best) |p| if (p.segments.len > 0) {
            for (page.ringSideOffsets(p.segments.items[0]), 2..) |off, i| {
                reader.read(reader.ctx, off, &bufs[i]) catch return error.Io;
                imgs[i] = &bufs[i];
            }
        };
        return page.newestValid(imgs) catch error.Corrupt;
    }

    /// Every appender page of a volume as the device holds it NOW (appender
    /// 0 + the directory, each over its four slots), off the loader and the
    /// superblock alone — a mount reads it before its first write: the
    /// stale-sibling rule's input (`guard/host_fence.zig`). Empty on a
    /// volume without the symmetric plane.
    pub fn devicePagesOn(gpa: Allocator, dev: *device_loader.DeviceLoader, sb: superblock.Superblock) error{ Io, Corrupt, OutOfMemory }![]page.Page {
        var out: std.ArrayList(page.Page) = .empty;
        errdefer out.deinit(gpa);
        if (!sb.symmetricPlaneStamped()) return out.toOwnedSlice(gpa);
        var reader_ctx: LoaderPages = .{ .dev = dev, .gpa = gpa };
        const reader: dir.PageReader = .{ .ctx = &reader_ctx, .read = &LoaderPages.read };
        {
            const offs = page.appender0PageOffsets(sb.journal.start);
            var bufs: [4][page.PAGE_LEN]u8 = undefined;
            var imgs: [4]?[]const u8 = .{ null, null, null, null };
            for (offs, 0..) |off, i| {
                try LoaderPages.read(&reader_ctx, off, &bufs[i]);
                imgs[i] = &bufs[i];
            }
            if (page.newestValid(imgs) catch return error.Corrupt) |p0| try out.append(gpa, p0);
        }
        var links: std.ArrayList(dir.Link) = .empty;
        defer links.deinit(gpa);
        try dir.walkChain(gpa, reader, .{ .start = sb.appender_dir.start, .len = sb.appender_dir.len }, sb.node_size, .{ .start = sb.heap.start, .len = sb.heap.len }, sb.totalExtents(), &links);
        for (links.items) |l| {
            var pair: u32 = 0;
            while (pair < l.header.pairs) : (pair += 1) {
                const maybe = pageAtPair(reader, l.extent, pair) catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.Corrupt => error.Corrupt,
                    else => error.Io,
                };
                if (maybe) |p| try out.append(gpa, p);
            }
        }
        return out.toOwnedSlice(gpa);
    }

    /// `devicePagesOn` over a mounted volume.
    pub fn devicePages(gpa: Allocator, be: *KvBackend) error{ Io, Corrupt, OutOfMemory }![]page.Page {
        return devicePagesOn(gpa, &be.dev, be.sb);
    }

    fn devicePagesFn(ctx: *anyopaque, gpa: Allocator) error{ Io, Corrupt, OutOfMemory }![]page.Page {
        return devicePages(gpa, @ptrCast(@alignCast(ctx)));
    }

    const LoaderPages = struct {
        dev: *device_loader.DeviceLoader,
        gpa: Allocator,

        fn read(ctx: *anyopaque, offset: u64, out: *[page.PAGE_LEN]u8) error{Io}!void {
            const self: *LoaderPages = @ptrCast(@alignCast(ctx));
            const img = self.dev.readRange(self.gpa, offset, page.PAGE_LEN) catch return error.Io;
            defer self.gpa.free(img);
            @memcpy(out, img[0..page.PAGE_LEN]);
        }
    };

    /// The successor's recovery of this (retired) region as the device
    /// shows it: the page `Recovered` under this identity, and the head
    /// its ring scan reached.
    pub const RecoveredPage = union(enum) {
        /// `Recovered{ledger_tail_seq = head}` (recovery step 8).
        recovered: struct { head: u64, term: u64 },
        /// Not (yet) recovered: the state the page shows.
        pending: page.State,
        /// The page names another identity: the region is not ours.
        foreign,
        unreadable,
    };

    /// Pure classification of our own appender page for `awaitRecovered`.
    /// A `.free` page that still carries our exact incarnation identity and
    /// term is `recovery.releaseRecovered`'s transition after step 8 (a clean
    /// leave clears `identity` to `.none`), preserving `ledger_tail_seq ==
    /// ring.head` and `recovered_by_term`.
    pub fn classifyRecoveredPage(maybe: ?page.Page, self_identity: page.Identity, self_term: u64) RecoveredPage {
        const p = maybe orelse return .unreadable;
        if (!p.identity.sameMount(self_identity)) return .foreign;
        if (p.state == .recovered) return .{ .recovered = .{ .head = p.ledger_tail_seq, .term = p.recovered_by_term } };
        if (p.state == .free and p.identity.eql(self_identity) and p.term == self_term) {
            return .{ .recovered = .{ .head = p.ledger_tail_seq, .term = p.recovered_by_term } };
        }
        return .{ .pending = p.state };
    }

    /// Poll the page until the successor's recovery wrote it `Recovered` (or
    /// `releaseRecovered` already moved it `Recovered → Free` under our exact
    /// incarnation identity and term) or `deadline_ns` passed (every
    /// `ENDPOINT_POLL_STEP_MS`): the manager's death-ledger poll recovers the
    /// region within its cadence after the eviction, and nothing of this
    /// incarnation is written meanwhile (it is retired).
    pub fn awaitRecovered(self: *JoinedSet, deadline_ns: u64) RecoveredPage {
        const self_term = self.core().page.term;
        while (true) {
            const verdict: RecoveredPage = if (self.readOwnPage()) |maybe|
                classifyRecoveredPage(maybe, self.identity, self_term)
            else |_|
                .unreadable;
            switch (verdict) {
                .pending, .unreadable => if (clock.monotonicNs() < deadline_ns) {
                    self.be.io.sleep(.fromMilliseconds(ENDPOINT_POLL_STEP_MS), .awake) catch {};
                    continue;
                },
                else => {},
            }
            return verdict;
        }
    }

    /// `joined_grow_ring_if_due` (spec §3.3), on the checkpoint task after
    /// a cadence tick, under the SMO lock: the decision (`ring_growth.
    /// judge`: derived above current, or a fresh ring-admission stall, and
    /// no standing decline at this size) → DRAIN-THEN-GROW: the gate closes
    /// (every pass parks before its first read of the ring), the window
    /// empties — cycles run meanwhile so a pass parked at ring admission
    /// can advance and leave — bounded by one landing ceiling; cover cycles
    /// to the FIXPOINT (`head == reusable_upto`, nothing open), bounded
    /// `FIXPOINT_COVER_CYCLES_MAX`; `GrowRing(step)` over the wire; the page
    /// names the grown table in BOTH directory slots + barrier BEFORE any
    /// position is written under the new map (the directory-first law);
    /// the swap (`KvBackend.swapRing`). A page write that fails leaves the
    /// carve under the manager's pending witness (re-answered verbatim at
    /// the next ask, returned at the leave); a refused swap re-writes the
    /// page WITHOUT the segment (never in place). Nothing here is the
    /// cycle's error: the tick landed before growth was decided.
    pub fn growRingIfDue(self: *JoinedSet) void {
        const be = self.be;
        // A succession park normally skips growth. The hold keeps the host
        // unregistered on purpose, so the drain can meet Held and retry.
        const succession_hold = self.succession_reassert_growth and self.park_gate.isParked() and self.park_gate.reason == .succession;
        if (self.left.load(.acquire) or be.cv.isClosing() or be.lane.latch.isFailed() or (self.park_gate.word() != .running and !succession_hold)) return;
        const r = self.core();
        const current = r.ringBytes();
        const stalls = be.cv.stats.full_stalls.load();
        const derived = region.ringBytesDerived(self.commit_ewma_bytes_per_s, be.cp.cfg.max_age_ms, be.sb.volume_len);
        const step = switch (ring_growth.judge(.{
            .current = current,
            .derived = derived,
            .ceiling = region.ringCeiling(be.sb.volume_len),
            .stalls = stalls,
            .stalls_at_last_grow = self.stalls_at_last_grow,
            .declined_at = self.grow_declined_at,
            .segments = r.table.len,
            .node_size = be.sb.node_size,
        })) {
            .idle => {
                self.dropGrowthHold();
                return;
            },
            .at_ceiling => {
                self.stalls_at_last_grow = stalls;
                self.dropGrowthHold();
                return;
            },
            .table_full => {
                self.stalls_at_last_grow = stalls;
                self.grow_declined_at = current;
                stats.joined_ring_grow_declined.inc();
                self.dropGrowthHold();
                log.debug("meta volume {s}: joined appender {d}'s ring wants more than {d} B (derived {d}) but its table is at {d} segments — declined (joined_ring_grow_declined)", .{ be.path, self.appenderId(), current, derived, r.table.len });
                return;
            },
            .ask => |s| s,
        };
        // Unregistered: one real cycle so the drain meets Held, and no
        // GrowRing on the wire until the beat that re-registers.
        if (succession_hold) {
            be.cp.checkpointCycle(true) catch |e| {
                if (e == error.Held) member_fence.noteHeldReturn(.grow_ring);
                stats.joined_ring_grow_deferrals.inc();
                log.warn("meta volume {s}: joined appender {d}'s growth drain cycle failed ({s}) — growth retried next cycle", .{ be.path, self.appenderId(), @errorName(e) });
                return;
            };
            stats.joined_ring_grow_deferrals.inc();
            log.warn("meta volume {s}: joined appender {d}'s GrowRing waits until this host re-registers — retried next cycle", .{ be.path, self.appenderId() });
            return;
        }
        // The gate: passes park from here; the window empties.
        _ = self.gate.close();
        var opened = false;
        defer if (!opened) self.gate.open();
        const ceiling_ns = checkpoint.checkpointLandingCeilingMs(be.cp.cfg.max_age_ms, be.cp.cfg.flush_interval_ms) * std.time.ns_per_ms;
        const round_ns = checkpoint.checkpointTickPeriodMs(be.cp.cfg.flush_interval_ms) * std.time.ns_per_ms;
        const deadline = clock.monotonicNs() + ceiling_ns;
        while (!self.windowEmpty()) {
            // A pass inside may be parked at ring admission (the storm filled
            // the ring behind the tick that just ran): a cycle advances the
            // tail it waits for, one per round.
            be.cp.checkpointCycle(true) catch |e| {
                if (e == error.Held) member_fence.noteHeldReturn(.grow_ring);
                stats.joined_ring_grow_deferrals.inc();
                log.warn("meta volume {s}: joined appender {d}'s growth drain cycle failed ({s}) — growth retried next cycle", .{ be.path, self.appenderId(), @errorName(e) });
                return;
            };
            const now = clock.monotonicNs();
            if (self.gate.awaitDrained(@min(deadline, now + round_ns), self, windowEmpty)) break;
            if (clock.monotonicNs() >= deadline or be.cv.isClosing()) {
                stats.joined_ring_grow_deferrals.inc();
                log.debug("meta volume {s}: joined appender {d}'s window did not empty inside the {d} ms landing ceiling ({d} pass(es) inside, {d} window(s) in flight) — growth retried next cycle", .{ be.path, self.appenderId(), ceiling_ns / std.time.ns_per_ms, self.gate.passesInside(), be.cv.windowsInflight() });
                return;
            }
        }
        // The cover to the fixpoint: a cycle's own flush journals its SMOs
        // past the head its tail was computed from, so the cycle after it
        // covers them; with the gate closed the term converges.
        var covers: u64 = 0;
        while (!be.ringDrained() and covers < checkpoint.FIXPOINT_COVER_CYCLES_MAX) : (covers += 1) {
            be.cp.checkpointCycle(true) catch |e| {
                if (e == error.Held) member_fence.noteHeldReturn(.grow_ring);
                stats.joined_ring_grow_deferrals.inc();
                log.warn("meta volume {s}: joined appender {d}'s growth cover cycle failed ({s}) — growth retried next cycle", .{ be.path, self.appenderId(), @errorName(e) });
                return;
            };
        }
        if (!be.ringDrained()) {
            stats.joined_ring_grow_deferrals.inc();
            log.debug("meta volume {s}: joined appender {d}'s ring is not drained after {d} cover cycles (head {d}, reusable_upto {d}, {d} reservation(s) open) — growth retried next cycle", .{ be.path, self.appenderId(), covers, be.core.headPos(), be.core.reusableUpto(), be.reg.openCount() });
            return;
        }
        const head = be.core.headPos();
        const own = self.appenderId();
        const answer = self.wire.growRing(own, step) catch |e| {
            stats.joined_ring_grow_deferrals.inc();
            switch (e) {
                // The manager's `Deferred` (its ring 0 full for a beat) and
                // a manager out of reach (its death is the membership's
                // business: `T_self` parks this appender) are the cadence's;
                // anything else is the wire's failure, loud.
                error.Deferred, error.MembershipPending, error.HolderUnreachable, error.ConnectionLost, error.ListenerRefused => log.debug("meta volume {s}: joined appender {d}'s GrowRing did not land this cycle ({s}) — retried next cycle", .{ be.path, own, @errorName(e) }),
                else => log.warn("meta volume {s}: joined appender {d}'s GrowRing failed ({s}) — retried next cycle", .{ be.path, own, @errorName(e) }),
            }
            return;
        };
        const seg = answer orelse {
            self.stalls_at_last_grow = stalls;
            self.grow_declined_at = current;
            stats.joined_ring_grow_declined.inc();
            self.dropGrowthHold();
            log.info("meta volume {s}: the manager declined joined appender {d}'s GrowRing ({d} B wanted at {d} B) — the ring stays until a fresh stall or a changed ring (joined_ring_grow_declined)", .{ be.path, own, step, current });
            return;
        };
        // The page names the grown table: a TABLE CHANGE, both directory
        // slots + barrier before any position is written under the new map.
        const old_table = r.table;
        var grown = r.table;
        grown.push(seg) catch {
            // Screened by `judge` (the table had room); the carve stays
            // under the manager's pending witness.
            stats.joined_ring_grow_deferrals.inc();
            return;
        };
        r.setTable(grown);
        r.page.head_hint = head;
        r.page.ledger_tail_seq = head;
        self.writePages(false) catch |e| {
            if (e == error.Held) member_fence.noteHeldReturn(.grow_ring);
            r.setTable(old_table);
            log.err("meta volume {s}: joined appender {d}'s page could not name its grown ring ({s}) — the segment at 0x{x} ({d} B) the manager carved is named by no page; the manager answers it again at the next GrowRing and returns it at this identity's leave or death", .{ be.path, own, @errorName(e), seg.start, seg.len });
            return;
        };
        be.swapRing(&grown, own) catch |e| {
            // The never-in-place law: the page must not name a table the
            // ring does not write under — the segment comes off again.
            r.setTable(old_table);
            const undone: []const u8 = if (self.writePages(false)) |_| "ok" else |_| "failed";
            log.err("meta volume {s}: joined appender {d}'s ring swap refused ({s}) after its page named the grown table — the page rewritten without it ({s}); the segment at 0x{x} ({d} B) stays under the identity's pending witness for the manager's next verb to answer or return", .{ be.path, own, @errorName(e), undone, seg.start, seg.len });
            return;
        };
        r.ring_layout = be.ring_layout;
        r.geo = be.geo;
        self.tail_written = head;
        self.stalls_at_last_grow = stalls;
        self.grow_declined_at = ring_growth.NEVER_DECLINED;
        self.dropGrowthHold();
        stats.joined_ring_grows.inc();
        self.gate.open();
        opened = true;
        log.info("meta volume {s}: joined appender {d}'s ring grew by one segment of {d} B at 0x{x} ({d} → {d} B, {d} segment(s); derived {d} B/s × 2 × {d} ms, stalls {d}; joined_ring_grows, joined_wire_ring_grows)", .{ be.path, own, seg.len, seg.start, current, r.ringBytes(), r.table.len, self.commit_ewma_bytes_per_s, be.cp.cfg.max_age_ms, stalls });
    }

    // ---- the slot verbs over the wire ----

    pub const Touch = join_ladder.Joiner.Touch;

    /// A first touch of `slot` (the door's seam): granted ⇒ the plane
    /// installs the words; busy ⇒ the holder's word for the resolver.
    pub fn acquireSlot(self: *JoinedSet, slot: u16) errors.Error!join_ladder.ManagerWire.AcquireReply {
        return self.wire.acquireSlot(self.appenderId(), slot);
    }

    pub fn acquireSlots(self: *JoinedSet, want: u16) errors.Error!join_ladder.ManagerWire.AcquireReply {
        return self.wire.acquireSlots(self.appenderId(), want);
    }

    pub fn offerSlot(self: *JoinedSet, slot: u16, to: u32) errors.Error!bool {
        return self.wire.offerSlot(self.appenderId(), slot, to);
    }

    pub fn releaseSlot(self: *JoinedSet, slot: u16, g: u32, words: slots.lease_table.SlotWords, tails: []const cr.TailEntry) errors.Error!bool {
        var wire_tails: std.ArrayList(verbs.LeafTailWire) = .empty;
        defer wire_tails.deinit(self.gpa);
        for (tails) |t| try wire_tails.append(self.gpa, .{ .leaf_addr = t.leaf_addr, .tail = t.tail, .reserved = 0 });
        return self.wire.releaseSlot(self.appenderId(), slot, g, words, wire_tails.items);
    }

    /// The page-budget overflow's publication (charter §5.5): the live
    /// words into tree 0 through the manager.
    pub fn publishRoots(self: *JoinedSet, roots: []const verbs.SlotRootWire) errors.Error!manager.RootsPublished {
        return self.wire.publishRoots(self.appenderId(), roots);
    }

    pub fn resolveEndpoint(self: *JoinedSet, appender_id: u32) errors.Error!?endpoint.EndpointWire {
        return self.wire.resolveEndpoint(appender_id);
    }

    pub fn publishEndpoint(self: *JoinedSet, ep: endpoint.EndpointWire) errors.Error!bool {
        return self.wire.publishEndpoint(self.appenderId(), ep, 0);
    }

    // ---- the leave ----

    /// The clean leave (the manager's screen: no slot named, nothing
    /// leased, the ring drained): every lease released by the plane first,
    /// the page naming no slot + barrier, the fixpoint cycles, then
    /// `LeaveAppender` with the pool's unclaimed runs — the page goes Free
    /// under the manager's pen.
    pub fn leave(self: *JoinedSet) void {
        if (self.left.swap(true, .acq_rel)) return;
        const be = self.be;
        if (self.fence) |f| f.depart();
        // A FENCED member's dismount is the CRASH shape (charter §5.5: a
        // park's expiry is the terminal poison; `leaveAllowed`'s law): its
        // home shard evicted it, or will, and the manager recovers its
        // region from the ring and the page as they stand — a release or a
        // page write from here would land ON a recovered region (a
        // poisoned member's stop shipped 61 `ReleaseSlot`s for slots the
        // manager had recovered, and re-wrote the page the manager had set
        // Recovered). The same for a park that stands: nothing durable.
        if (!self.park_gate.leaveAllowed()) {
            log.warn("meta volume {s}: appender {d} stops {s} — the leave writes nothing (the crash shape: its region is the manager's to recover; the page stays as the manager left it)", .{ be.path, self.appenderId(), switch (self.park_gate.word()) {
                .expired => "FENCED (poisoned)",
                .retired => "RETIRED (re-joined in place)",
                else => "PARKED",
            } });
            return;
        }
        // No refill lands under the leave (the pool's word is read below).
        self.refill.cancel(be.io);
        be.slots.releaseAllForLeave(self.appenderId());
        // Every release's cycles landed the roots; the page without the
        // slots, barriered, before the manager screens it.
        self.core().page.setSlots(&.{}) catch {};
        self.writePages(false) catch |e| {
            if (e == error.Held) member_fence.noteHeldReturn(.leave);
            log.err("meta volume {s}: the leave's page write failed ({s}) — the page stays Live for the next open's recovery", .{ be.path, @errorName(e) });
            return;
        };
        be.checkpointNow() catch {};
        if (self.core().page.ledger_tail_seq != be.core.headPos()) be.checkpointNow() catch {};
        // The pool's word for the leave: the mirror's unclaimed runs. The
        // leave frame carries `GRANT_WIRE_MAX` runs; a pool a storm
        // fragmented wider (found by the ring-growth row: 20 runs after
        // 572 commits) returns them through `ReturnExtents` first — the
        // same screened return law, no run cap — and leaves with none.
        var runs: std.ArrayList(grant.GrantRun) = .empty;
        defer runs.deinit(self.gpa);
        self.unclaimedRuns(&runs) catch {};
        var returned_ahead: usize = 0;
        if (runs.items.len > join_ladder.GRANT_WIRE_MAX) {
            var wire_runs: std.ArrayList(verbs.GrantRunWire) = .empty;
            defer wire_runs.deinit(self.gpa);
            for (runs.items) |r| wire_runs.append(self.gpa, .{ .start = r.start, .len = r.len, .reserved = 0 }) catch break;
            if (wire_runs.items.len == runs.items.len) {
                if (self.wire.returnExtents(self.appenderId(), wire_runs.items)) |_| {
                    returned_ahead = runs.items.len;
                    {
                        self.bits_lock.lockUncancelable(be.io);
                        defer self.bits_lock.unlock(be.io);
                        for (runs.items) |r| {
                            var e = r.start;
                            while (e < r.end()) : (e += 1) self.granted_bits.unset(@intCast(e));
                            self.returned += r.len;
                        }
                    }
                    stats.extent_grant_returns.inc();
                    runs.clearRetainingCapacity();
                } else |e| {
                    log.warn("meta volume {s}: appender {d}'s {d} unclaimed run(s) did not return ahead of its leave ({s}) — the leave carries them", .{ be.path, self.appenderId(), runs.items.len, @errorName(e) });
                }
            }
        }
        var jr = &self.joiner.region.?;
        jr.grant.deinit();
        jr.grant = grant.RegionGrant.init(self.gpa);
        _ = jr.grant.absorb(runs.items) catch {};
        const left = self.joiner.leave() catch |e| {
            log.err("meta volume {s}: appender {d} could not leave cleanly ({s}) — its page stays Live for the next open's recovery", .{ be.path, self.appenderId(), @errorName(e) });
            return;
        };
        // The leave's last write landed: the `l` line goes.
        if (self.fence) |f| f.departed();
        log.info("meta volume {s}: appender {d} left ({s}); {d} extent run(s) returned with the page, {d} ahead of it", .{ be.path, self.appenderId(), if (left.already) "already" else "page Free", runs.items.len, returned_ahead });
    }

    /// The per-volume words of the `.stats` family on a joiner.
    pub fn writeStatsJson(self: *JoinedSet, w: *Io.Writer) Io.Writer.Error!void {
        const r = self.core();
        const unclaimed = self.unclaimedCount();
        try w.print("{{\"manager_lease\":\"joined\",\"appenders_live\":1,\"appenders_known\":{d},\"appenders_capacity\":0,\"appender_ring_budget_remaining_bytes\":0,\"appender_live_pages_at_mount\":0,\"appender_unrecovered\":0,\"manager_endpoint\":\"{f}\",\"manager_repoints\":{d},\"regions\":[{{\"appender_id\":{d},\"term\":{d},\"ring_bytes\":{d},\"ring_segments\":{d},\"seq_offset\":{d},\"grant_unclaimed\":{d},\"grant_held\":{d},\"grant_granted\":{d},\"grant_returned\":{d},\"entries\":{d}}}],\"slots\":", .{ self.writers_known, self.managerEndpoint(), self.manager_resolver.repoints.load(.monotonic), self.appenderId(), r.page.term, r.ringBytes(), r.table.len, self.be.reg.seqOffset(), unclaimed, self.granted_bits.count() - unclaimed, self.granted, self.returned, self.entries });
        try self.be.slots.writeStatsJson(w);
        if (self.fence) |f| {
            try w.writeAll(",\"pr\":");
            try f.client.writeStatsJson(w);
        }
        try w.writeByte('}');
    }
};

// ---------------------------------------------------------------------------
// The manager link's resolver: the S5 epoch poll as the control plane.
// ---------------------------------------------------------------------------

/// Before every (re)dial of the manager link (charter §5.5 "Readers'
/// planes FOLLOW a holder that moved its listener (re-resolve off durable
/// state, re-point in place)"; "The S5 epoch-poll of the fixed ledger
/// survives as the CONTROL plane only"): ONE predicted-slot read of the
/// fixed ledger; a record newer than the last adopted names a checkpoint
/// this mount has not seen — a successor manager's first (its
/// `endpoint:{0}` lands in it) — so `endpoint:{0}` is re-read at that
/// root through a transient cache. A dead manager's port stays the answer
/// until a successor checkpoints: the dial refuses at once and the
/// member's beat decides (`T_self` → PARK, the reclaim beat → the
/// successor). The poll starts at the mounted checkpoint, so a `--join`
/// listener is honoured until the record first moves past it.
pub const ManagerResolver = struct {
    be: *KvBackend,
    link: *SharedLink,
    poll: ro_mount.EpochPoll,
    repoints: std.atomic.Value(u64) = .init(0),

    /// Over `be`'s device, polling from its mounted checkpoint; installed
    /// on `link` by the caller (`link.resolver = resolver.face()`).
    pub fn init(be: *KvBackend, link: *SharedLink) ManagerResolver {
        return .{ .be = be, .link = link, .poll = ro_mount.EpochPoll.init(be.gpa, .{ .ctx = be, .readSlot = &readSlot, .readAll = &readAll }, be.mounted.seq) };
    }

    pub fn face(self: *ManagerResolver) EndpointResolver {
        return .{ .ctx = self, .resolve = &resolve };
    }

    fn resolve(ctx: *anyopaque) ?endpoint.EndpointWire {
        const self: *ManagerResolver = @ptrCast(@alignCast(ctx));
        const be = self.be;
        const current = self.link.ep;
        const out = self.poll.poll() catch return current;
        var rec = out.newest orelse return current;
        defer rec.deinit(be.gpa);
        const bytes = (be.lookupControlAtRecord(be.gpa, &rec, cr.endpointKey(0).slice()) catch return current) orelse return current;
        defer be.gpa.free(bytes);
        const ep = decodeEndpoint(bytes) catch return current;
        if (!ep.eql(current)) {
            _ = self.repoints.fetchAdd(1, .monotonic);
            log.info("meta volume {s}: the manager's listener moved to {f} (checkpoint seq {d}) — the manager link re-points", .{ be.path, ep, rec.seq });
        }
        return ep;
    }

    pub fn readSlot(ctx: *anyopaque, slot: u64, out: *[ro_mount.SLOT_LEN]u8) ro_mount.IoError!void {
        const be: *KvBackend = @ptrCast(@alignCast(ctx));
        const img = be.dev.readRange(be.gpa, be.sb.root_ledger.start + slot * ro_mount.SLOT_LEN, ro_mount.SLOT_LEN) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.Io,
        };
        defer be.gpa.free(img);
        @memcpy(out, img[0..ro_mount.SLOT_LEN]);
    }

    pub fn readAll(ctx: *anyopaque, out: []u8) ro_mount.IoError!void {
        const be: *KvBackend = @ptrCast(@alignCast(ctx));
        const img = be.dev.readRange(be.gpa, be.sb.root_ledger.start, out.len) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.Io,
        };
        defer be.gpa.free(img);
        @memcpy(out, img[0..out.len]);
    }
};

// ---------------------------------------------------------------------------
// Tree 0's projection: the secret and the endpoint before any wire.
// ---------------------------------------------------------------------------

pub fn readControl(gpa: Allocator, be: *KvBackend, k: []const u8, comptime T: type, comptime decode: anytype) OpenError!?T {
    const bytes = (be.lookup(gpa, key.TREE_CONTROL, k) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    }) orelse return null;
    defer gpa.free(bytes);
    return decode(bytes) catch return error.Corrupt;
}

/// Appender 0's newest valid page (the manager's identity, its state).
fn readAppender0(gpa: Allocator, be: *KvBackend) OpenError!?page.Page {
    const offs = page.appender0PageOffsets(be.sb.journal.start);
    var bufs: [4][page.PAGE_LEN]u8 = undefined;
    var imgs: [4]?[]const u8 = .{ null, null, null, null };
    for (offs, 0..) |off, i| {
        const img = be.dev.readRange(gpa, off, page.PAGE_LEN) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.Io,
        };
        defer gpa.free(img);
        @memcpy(&bufs[i], img[0..page.PAGE_LEN]);
        imgs[i] = &bufs[i];
    }
    return page.newestValid(imgs) catch return error.Corrupt;
}

pub fn decodeEndpoint(bytes: []const u8) !endpoint.EndpointWire {
    const e = try cr.EndpointRecordWire.decode(bytes);
    return .{ .family = e.family, .reserved = 0, .port = e.port, .addr = e.addr };
}

/// The manager's `endpoint:{0}` record off tree 0; absent ⇒ the manager
/// published it in its ring-0 window and the next cycle lands it: the
/// joiner re-reads the newest ledger record and re-opens the control tree
/// at its root, bounded (the joiner never replays ring 0).
pub fn awaitManagerEndpoint(gpa: Allocator, be: *KvBackend) OpenError!endpoint.EndpointWire {
    const deadline = clock.monotonicNs() + ENDPOINT_POLL_MAX_MS * std.time.ns_per_ms;
    while (true) {
        if (try readControl(gpa, be, cr.endpointKey(0).slice(), endpoint.EndpointWire, decodeEndpoint)) |ep| return ep;
        if (clock.monotonicNs() >= deadline) {
            log.err("meta volume {s}: no manager endpoint published on tree 0 within {d} ms — the D0 winner has not armed its wire (or `--join <endpoint>` names it)", .{ be.path, ENDPOINT_POLL_MAX_MS });
            return error.ManagerUnreachable;
        }
        stats.joined_endpoint_polls.inc();
        log.debug("meta volume {s}: no endpoint:0 record at checkpoint seq {d} (tail {d}) — polling the projection", .{ be.path, be.mounted.seq, be.mounted.journal_tail_seq });
        be.io.sleep(.fromMilliseconds(ENDPOINT_POLL_STEP_MS), .awake) catch {};
        // A joiner re-opens the control projection (nothing of its own
        // exists yet); a reader adopts the newest checkpoint whole.
        if (be.posture == .reader) {
            _ = be.adoptNewestCheckpoint() catch |e| return mapReopen(e);
        } else {
            be.reopenControlProjection() catch |e| return mapReopen(e);
        }
    }
}

fn mapReopen(e: backend.OpenError) OpenError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        else => |other| errors.narrow(OpenError, other, "joined.mapReopen"),
    };
}

// ---------------------------------------------------------------------------
// Tests: the pure parts.
// ---------------------------------------------------------------------------

const testing = std.testing;

test "member fence: JoinedSet.writePages names Held" {
    try testing.expect(member_fence.fnErrorSetHas(JoinedSet.writePages, "Held"));
}

test "the tick kicks the slot cadence under a succession park when no cycle landed, with or without the growth hold (F12: the checkpoint's kick is missing while the page write is held; the growth hold needs a quiet pool)" {
    // A landed cycle kicked it from `onCheckpoint`: the tick owes nothing.
    try testing.expect(!JoinedSet.tickKicksCadence(true, false, false));
    // Running, no cycle this tick: the next checkpoint's kick serves.
    try testing.expect(!JoinedSet.tickKicksCadence(false, false, false));
    // Parked for succession, no cycle landed: the tick kicks — a held page
    // write ended every `onCheckpoint` before its kick, and the growth hold
    // may never set (it needs `wantsRegister`: a readable report and no
    // writes outstanding, which deferred ring growth denies). Red before
    // 2026-12-04: the idle surplus slot was never offered (~1 in 15 gates).
    try testing.expect(JoinedSet.tickKicksCadence(false, true, false));
    // The growth hold kicks as before.
    try testing.expect(JoinedSet.tickKicksCadence(false, false, true));
    try testing.expect(JoinedSet.tickKicksCadence(false, true, true));
}

test "member fence: a held membership beat does not park for succession" {
    var js: JoinedSet = undefined;
    js.peers = &.{};
    js.member_beat_held = .init(true);
    js.member_beat_hold_done = .init(false);
    js.member_beat_hold_path = null;
    js.reregister = .{};
    js.last_link_probe_ns = .init(0);
    js.resolution = .{};
    js.readmit = member_fence.Readmit.joiner();
    // Non-null so this row is the hold, not the no-fence case. The callback
    // only tests the pointer for null.
    var fence_sentinel: host_fence.Joiner = undefined;
    js.fence = &fence_sentinel;
    js.park_gate = park.ParkGate.arm(testing.io, 0, 48_000);
    JoinedSet.parkForSuccession(@ptrCast(&js));
    try testing.expect(!js.park_gate.isParked());
    js.member_beat_held.store(false, .release);
    JoinedSet.parkForSuccession(@ptrCast(&js));
    try testing.expect(js.park_gate.isParked());
    try testing.expectEqual(park.Reason.succession, js.park_gate.reason);
    try testing.expectEqual(JoinedSet.ReregisterWord.State.confirmed, js.reregister.state());
    try testing.expectEqual(member_fence.Resolution.State.pending, js.resolution.snapshot().state);
    try testing.expect(!js.registrationClearsPark());
    try testing.expect(js.writeRefusalIsHeld());
}

test "member fence: a peer that re-registered since its unregistration is parked by a later succession park but owes it no key (decision 0004 §4.10; F6 under a full gate)" {
    var fence_sentinel: host_fence.Joiner = undefined;
    var be_a: KvBackend = undefined;
    var be_b: KvBackend = undefined;
    var js_a: JoinedSet = undefined;
    var js_b: JoinedSet = undefined;
    var peers = [_]*KvBackend{ &be_a, &be_b };
    inline for (.{ .{ &js_a, &be_a }, .{ &js_b, &be_b } }) |pair| {
        const js: *JoinedSet = pair[0];
        const be: *KvBackend = pair[1];
        be.joined = js;
        js.be = be;
        js.peers = &peers;
        js.member_beat_held = .init(false);
        js.member_beat_hold_done = .init(false);
        js.member_beat_hold_path = null;
        js.reregister = .{};
        js.last_link_probe_ns = .init(0);
        js.succession_key_outstanding = .init(false);
        js.resolution = .{};
        js.readmit = member_fence.Readmit.joiner();
        js.fence = &fence_sentinel;
        js.park_gate = park.ParkGate.arm(testing.io, 0, 48_000);
    }
    // v0 re-registered under the successor; v1 now observes its own
    // preempt and parks.
    js_a.post_preempt_registered = .init(true);
    js_b.post_preempt_registered = .init(false);
    JoinedSet.parkForSuccession(@ptrCast(&js_b));
    try testing.expect(js_b.park_gate.isParked());
    try testing.expectEqual(JoinedSet.ReregisterWord.State.confirmed, js_b.reregister.state());
    // The cross-volume hold stands: v0 is parked, and its beat releases it
    // once v1's key is back. It owes no key of its own.
    try testing.expect(js_a.park_gate.isParked());
    try testing.expectEqual(JoinedSet.ReregisterWord.State.none, js_a.reregister.state());
    try testing.expect(!js_a.succession_key_outstanding.load(.acquire));
    try testing.expect(js_a.registrationClearsPark());
    try testing.expect(!js_b.peerKeyOutstanding());
    // A peer that has not re-registered since it was unregistered owes one.
    _ = js_a.park_gate.release(0, 0);
    _ = js_b.park_gate.release(0, 0);
    js_b.reregister.clearReregistered();
    js_a.post_preempt_registered.store(false, .release);
    JoinedSet.parkForSuccession(@ptrCast(&js_b));
    try testing.expect(js_a.park_gate.isParked());
    try testing.expectEqual(JoinedSet.ReregisterWord.State.confirmed, js_a.reregister.state());
    try testing.expect(js_a.succession_key_outstanding.load(.acquire));
    try testing.expect(js_b.peerKeyOutstanding());
}

test "member fence: no device fence does not take a succession park" {
    var js: JoinedSet = undefined;
    js.member_beat_held = .init(false);
    js.member_beat_hold_done = .init(false);
    js.member_beat_hold_path = null;
    js.fence = null;
    js.park_gate = park.ParkGate.arm(testing.io, 0, 48_000);
    _ = js.park_gate.parkFor(.t_self, 1);
    JoinedSet.parkForSuccession(@ptrCast(&js));
    try testing.expect(js.park_gate.isParked());
    try testing.expectEqual(park.Reason.t_self, js.park_gate.reason);
    _ = js.park_gate.release(0, 0);
    JoinedSet.parkForSuccession(@ptrCast(&js));
    try testing.expect(!js.park_gate.isParked());
}

test "KD20: a dismount does not wait when no held write is in flight" {
    var gate = park.ParkGate.arm(testing.io, 0, 48_000);
    _ = gate.parkFor(.succession, 1);
    var word: member_fence.Resolution = .{};
    try testing.expect(!JoinedSet.dismountHasWork(&gate, &word));
    _ = gate.inflight.fetchAdd(1, .seq_cst);
    try testing.expect(JoinedSet.dismountHasWork(&gate, &word));
    _ = gate.inflight.fetchSub(1, .seq_cst);
    _ = gate.acks_held.fetchAdd(1, .seq_cst);
    try testing.expect(JoinedSet.dismountHasWork(&gate, &word));
    _ = gate.acks_held.fetchSub(1, .seq_cst);
    try testing.expect(!JoinedSet.dismountHasWork(&gate, &word));
}

test "member fence: the census report is the joiner's client" {
    var js: JoinedSet = undefined;
    js.fence = null;
    try testing.expect(!js.reservationReport().readable);

    const fake = @import("../guard/fake_nvme.zig");
    const fencing = @import("membership/fencing.zig");
    var ns = fake.Namespace.init(testing.allocator);
    defer ns.deinit();
    var h: fake.Host = .{ .ns = &ns, .host_id = "this-host-id-001".* };
    var c = try pr.Client.init(testing.allocator, h.face(), 1, 0x4242);
    defer c.deinit();
    try fencing.acquireManagerHold(&c);
    var joiner: host_fence.Joiner = undefined;
    joiner.client = &c;
    js.fence = &joiner;
    const view = js.reservationReport();
    try testing.expect(view.readable);
    try testing.expect(view.host_registered);
    try testing.expectEqual(nvme.RTYPE_WERO, view.rtype);
}

test "member fence: a succession re-registers a current joiner and withdraws if its page left Live" {
    const fake = @import("../guard/fake_nvme.zig");
    const fencing = @import("membership/fencing.zig");
    const linux = std.os.linux;
    const gpa = testing.allocator;
    var tb: [128]u8 = undefined;
    const base = try std.fmt.bufPrint(&tb, "/build/tmp/member-fence-rereg-{d}", .{linux.getpid()});
    defer Io.Dir.cwd().deleteTree(testing.io, base) catch {};
    var probe = host_fence.Registry.at(base, .set, 0x51);
    probe.lock() catch return @import("../../core/testkit.zig").skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    probe.unlock();

    var ns = fake.Namespace.init(gpa);
    defer ns.deinit();
    var mh: fake.Host = .{ .ns = &ns, .host_id = "manager-host-id1".* };
    var jh: fake.Host = .{ .ns = &ns, .host_id = "joiner-host-id-2".* };
    var m = try pr.Client.init(gpa, mh.face(), 1, 0x1111);
    defer m.deinit();
    try fencing.acquireManagerHold(&m);
    var j = try pr.Client.init(gpa, jh.face(), 1, 0x2222);
    defer j.deinit();
    _ = try fencing.joinAsRegistrant(&j, null);
    try m.preempt(j.key);
    try testing.expect(!try host_fence.hostRegistered(&j));

    const who = member_fence.SelfView{ .appender_id = 2, .writer_id = 0xC0, .node_token = 0xC, .term = 1, .mgr_writer = 0xA0 };
    var live_pages = [_]page.Page{ succLivePage(0, 0xA, 0xA0), succLivePage(2, 0xC, 0xC0) };
    var src: SuccPages = .{ .live = &live_pages, .dead = &live_pages, .flip_after = 100 };
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var reg = host_fence.Registry.at(base, .set, 0x51);
    try reg.lock();
    defer reg.unlock();
    const ctx: host_fence.RuleContext = .{ .gpa = gpa, .env = &env, .path = "fake-meta", .local = proc.localIdentity(), .node_token = who.node_token, .vol_index = 0, .taking_manager = false };
    var word: member_fence.Resolution = .{};
    var drain: member_fence.WithdrawDrain = .{};
    try testing.expectEqual(
        JoinedSet.RegisterOutcome.fresh,
        JoinedSet.runSuccessionRegister(ctx, &reg, &j, src.source(), who, .{}, &word, &drain, member_fence.T_WITHDRAW_NS, host_fence.joinRegister(&env)),
    );
    try testing.expect(try host_fence.hostRegistered(&j));

    try m.preempt(j.key);
    try testing.expect(!try host_fence.hostRegistered(&j));
    var dead_pages = live_pages;
    dead_pages[1].state = .recovering;
    src = .{ .live = &live_pages, .dead = &dead_pages, .flip_after = 2 };
    var word2: member_fence.Resolution = .{};
    try testing.expectEqual(
        JoinedSet.RegisterOutcome.withdrawn,
        JoinedSet.runSuccessionRegister(ctx, &reg, &j, src.source(), who, .{}, &word2, &drain, member_fence.T_WITHDRAW_NS, host_fence.joinRegister(&env)),
    );
    try testing.expect(!try host_fence.hostRegistered(&j));
    try testing.expectEqual(member_fence.Resolution.State.terminal, word2.snapshot().state);

    // DC22: when an in-flight command does not drain before the bound, do not unregister.
    src = .{ .live = &live_pages, .dead = &dead_pages, .flip_after = 2 };
    var word3: member_fence.Resolution = .{};
    drain.noteSubmitted();
    try testing.expectEqual(
        JoinedSet.RegisterOutcome.withdrawn,
        JoinedSet.runSuccessionRegister(ctx, &reg, &j, src.source(), who, .{}, &word3, &drain, 1, host_fence.joinRegister(&env)),
    );
    try testing.expect(try host_fence.hostRegistered(&j));
    try testing.expectEqual(member_fence.Resolution.State.terminal, word3.snapshot().state);
    try testing.expectEqual(@as(u64, 1), drain.timeouts.load(.acquire));
    drain.noteCompleted();
}

fn succLivePage(aid: u32, node: u64, wid: u64) page.Page {
    var p = page.Page.free(aid, 1, .{});
    p.state = .live;
    p.term = 1;
    p.identity = .{ .node_token = node, .mount_slot = 7, .writer_id = wid };
    return p;
}

const SuccPages = struct {
    live: []const page.Page,
    dead: []const page.Page,
    flip_after: u32,
    reads: u32 = 0,

    fn source(self: *SuccPages) host_fence.PageSource {
        return .{ .ctx = self, .read = &read };
    }

    fn read(ctx: *anyopaque, gpa: Allocator) error{ Io, Corrupt, OutOfMemory }![]page.Page {
        const self: *SuccPages = @ptrCast(@alignCast(ctx));
        self.reads += 1;
        const src = if (self.reads <= self.flip_after) self.live else self.dead;
        return gpa.dupe(page.Page, src);
    }
};

test "a joiner's mount slot derives from the mount point with bit 31 set: never a manager's lane index, distinct across mount points, stable" {
    const a = joinerMountSlot("/mnt-b");
    const b = joinerMountSlot("/mnt-c");
    try testing.expect(a & JOINER_MOUNT_SLOT_BIT != 0 and b & JOINER_MOUNT_SLOT_BIT != 0);
    try testing.expect(a != b);
    try testing.expectEqual(a, joinerMountSlot("/mnt-b"));
    try testing.expect(a >= 65_536 and b >= 65_536);
}

test "the endpoint poll bound is three checkpoint cadences" {
    try testing.expectEqual(@as(u64, 3_000), ENDPOINT_POLL_MAX_MS);
    try testing.expect(ENDPOINT_POLL_STEP_MS < @import("../checkpoint.zig").CHECKPOINT_MAX_AGE_MS);
}

fn endpointRecordFuzz(_: void, smith: *std.testing.Smith) !void {
    var buf: [128]u8 = undefined;
    const len = smith.slice(&buf);
    if (decodeEndpoint(buf[0..len])) |e| try std.testing.expectEqual(@as(u8, 0), e.reserved) else |_| {}
}

test "fuzz: the manager endpoint record decoder is total on arbitrary bytes" {
    try fuzzkit.fuzz({}, endpointRecordFuzz, .{});
}

test "member fence: an idle-reaped manager link (same manager alive, host still registered) releases the link-loss park; a stopped manager stays parked" {
    const listener_mod = @import("../../wire/listener.zig");
    const service_mod = @import("../../wire/service.zig");
    const gpa = testing.allocator;
    const secret: wire_auth.Secret = @splat(0x5A);
    var svc: service_mod.Service = .init;
    const l = try listener_mod.Listener.start(gpa, testing.io, .{ .explicit = try endpoint.parseEndpoint("127.0.0.1:0") }, &svc, secret, .{ .raw_cpus = 2, .nofile = 1 << 16 });
    var listening = true;
    defer if (listening) l.stop();

    const FixedTruth = struct {
        sample: JoinedSet.TruthSample,
        fn read(ctx: *anyopaque) JoinedSet.TruthSample {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.sample;
        }
        fn face(self: *@This()) JoinedSet.LinkTruth {
            return .{ .ctx = self, .read = &read };
        }
    };

    var path_buf = "test-idle-link".*;
    var be: KvBackend = undefined;
    be.path = &path_buf;
    var fence_sentinel: host_fence.Joiner = undefined;
    var js: JoinedSet = undefined;
    js.be = &be;
    js.peers = &.{};
    js.left = .init(false);
    js.member_beat_held = .init(false);
    js.member_beat_hold_done = .init(false);
    js.member_beat_hold_path = null;
    js.reregister = .{};
    js.last_link_probe_ns = .init(0);
    js.succession_key_outstanding = .init(false);
    js.post_preempt_registered = .init(false);
    js.resolution = .{};
    js.readmit = member_fence.Readmit.joiner();
    js.fence = &fence_sentinel;
    js.mgr_writer = 0xA0;
    js.mgr_term = 1;
    js.park_gate = park.ParkGate.arm(testing.io, 0, 48_000);
    js.link = SharedLink.init(gpa, testing.io, l.advertised, secret, .{ .node_token = 0xC, .writer_id = 0xC0, .mount_slot = 1, .reserved = 0 });
    defer js.link.deinit();
    js.link.on_session_lost = .{ .ctx = &js, .call = &JoinedSet.onManagerLinkLost };

    try js.link.dial();
    try testing.expect(js.link.hasLiveMux());

    // Keepalive on a quiet live mux refreshes activity without parking.
    const act0 = js.link.mux.?.lastActivityNs();
    try testing.expect(!js.link.keepaliveIfIdle(act0, SharedLink.IDLE_KEEPALIVE_MS * std.time.ns_per_ms));
    try testing.expect(js.link.keepaliveIfIdle(act0 + SharedLink.IDLE_KEEPALIVE_MS * std.time.ns_per_ms, SharedLink.IDLE_KEEPALIVE_MS * std.time.ns_per_ms));
    try testing.expect(js.link.mux.?.lastActivityNs() >= act0);
    try testing.expect(!js.park_gate.isParked());

    // 1. Simulate SESSION_IDLE_TIMEOUT_MS reaping a quiet connection while
    //    the manager is still alive and our host is still registered.
    try testing.expectEqual(@as(u32, 1), l.severAllConnections());
    const deadline1 = clock.monotonicNs() + 5 * std.time.ns_per_s;
    while (!js.park_gate.isParked() and clock.monotonicNs() < deadline1) std.Thread.yield() catch {};
    try testing.expect(js.park_gate.isParked());
    try testing.expectEqual(JoinedSet.ReregisterWord.State.link_lost, js.reregister.state());
    try testing.expect(!js.registrationClearsPark());
    // Keepalive never dials a poisoned mux on its own.
    try testing.expect(!js.link.keepaliveIfIdle(clock.monotonicNs() + 1_000_000_000_000, 1));

    var same_truth: FixedTruth = .{ .sample = .{
        .page0_writer = 0xA0,
        .page0_term = 1,
        .page0_live = true,
        .report = .{ .readable = true, .rtype = nvme.RTYPE_WEAR, .host_registered = true },
    } };
    try testing.expect(js.probeSameManagerWith(same_truth.face()));
    try testing.expect(js.registrationClearsPark());
    try testing.expect(!js.park_gate.isParked());
    try testing.expectEqual(member_fence.Resolution.State.cleared, js.resolution.snapshot().state);
    try testing.expect(js.link.hasLiveMux());

    // 2. If a successor page appears before the probe, link_lost upgrades to
    //    confirmed and stays parked even while the listener is up.
    try testing.expectEqual(@as(u32, 1), l.severAllConnections());
    const deadline2 = clock.monotonicNs() + 5 * std.time.ns_per_s;
    while (!js.park_gate.isParked() and clock.monotonicNs() < deadline2) std.Thread.yield() catch {};
    try testing.expectEqual(JoinedSet.ReregisterWord.State.link_lost, js.reregister.state());
    var succ_truth: FixedTruth = .{ .sample = .{
        .page0_writer = 0xB0,
        .page0_term = 2,
        .page0_live = true,
        .report = .{ .readable = true, .rtype = nvme.RTYPE_WEAR, .host_registered = true },
    } };
    try testing.expect(!js.probeSameManagerWith(succ_truth.face()));
    try testing.expectEqual(JoinedSet.ReregisterWord.State.confirmed, js.reregister.state());
    try testing.expect(js.park_gate.isParked());
    try testing.expect(!js.registrationClearsPark());

    // Clear manually to test case 3 (clean manager unmount: Listener.stop).
    js.reregister.clearReregistered();
    _ = js.park_gate.release(0, 0);
    _ = js.resolution.clear();
    try js.link.dial();

    // 3. Clean manager unmount closes the listening socket before client
    //    connections: onManagerLinkLost parks, ping gets ECONNREFUSED, and
    //    the park stays held until a successor preempts and we re-register.
    listening = false;
    l.stop();
    const deadline3 = clock.monotonicNs() + 5 * std.time.ns_per_s;
    while (!js.park_gate.isParked() and clock.monotonicNs() < deadline3) std.Thread.yield() catch {};
    try testing.expect(js.park_gate.isParked());
    try testing.expectEqual(JoinedSet.ReregisterWord.State.link_lost, js.reregister.state());
    try testing.expect(!js.probeSameManagerWith(same_truth.face()));
    try testing.expect(js.park_gate.isParked());
    try testing.expect(!js.registrationClearsPark());
}

test "member fence: a two-volume link loss parks both volumes as link_lost, never downgrades a confirmed peer, and both release once the same manager answers" {
    const listener_mod = @import("../../wire/listener.zig");
    const service_mod = @import("../../wire/service.zig");
    const gpa = testing.allocator;
    const secret: wire_auth.Secret = @splat(0x5B);
    var svc: service_mod.Service = .init;
    const l = try listener_mod.Listener.start(gpa, testing.io, .{ .explicit = try endpoint.parseEndpoint("127.0.0.1:0") }, &svc, secret, .{ .raw_cpus = 2, .nofile = 1 << 16 });
    defer l.stop();

    const FixedTruth = struct {
        sample: JoinedSet.TruthSample,
        fn read(ctx: *anyopaque) JoinedSet.TruthSample {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.sample;
        }
        fn face(self: *@This()) JoinedSet.LinkTruth {
            return .{ .ctx = self, .read = &read };
        }
    };

    var p0_buf = "test-v0".*;
    var p1_buf = "test-v1".*;
    var be0: KvBackend = undefined;
    var be1: KvBackend = undefined;
    be0.path = &p0_buf;
    be1.path = &p1_buf;
    var fence_sentinel: host_fence.Joiner = undefined;
    var js0: JoinedSet = undefined;
    var js1: JoinedSet = undefined;
    var peers = [_]*KvBackend{ &be0, &be1 };
    inline for (.{ .{ &js0, &be0 }, .{ &js1, &be1 } }) |pair| {
        const js: *JoinedSet = pair[0];
        const be: *KvBackend = pair[1];
        be.joined = js;
        js.be = be;
        js.peers = &peers;
        js.left = .init(false);
        js.member_beat_held = .init(false);
        js.member_beat_hold_done = .init(false);
        js.member_beat_hold_path = null;
        js.reregister = .{};
        js.last_link_probe_ns = .init(0);
        js.succession_key_outstanding = .init(false);
        js.post_preempt_registered = .init(false);
        js.resolution = .{};
        js.readmit = member_fence.Readmit.joiner();
        js.fence = &fence_sentinel;
        js.mgr_writer = 0xA0;
        js.mgr_term = 1;
        js.park_gate = park.ParkGate.arm(testing.io, 0, 48_000);
        js.link = SharedLink.init(gpa, testing.io, l.advertised, secret, .{ .node_token = 0xC, .writer_id = 0xC0, .mount_slot = 2, .reserved = 0 });
    }
    defer js0.link.deinit();
    defer js1.link.deinit();
    js0.link.on_session_lost = .{ .ctx = &js0, .call = &JoinedSet.onManagerLinkLost };
    js1.link.on_session_lost = .{ .ctx = &js1, .call = &JoinedSet.onManagerLinkLost };

    // Quiet v1 loses its idle link: both v1 and peer v0 park as link_lost.
    JoinedSet.onManagerLinkLost(@ptrCast(&js1));
    try testing.expect(js0.park_gate.isParked() and js1.park_gate.isParked());
    try testing.expectEqual(JoinedSet.ReregisterWord.State.link_lost, js0.reregister.state());
    try testing.expectEqual(JoinedSet.ReregisterWord.State.link_lost, js1.reregister.state());
    try testing.expect(js0.succession_key_outstanding.load(.acquire));

    var same_truth: FixedTruth = .{ .sample = .{
        .page0_writer = 0xA0,
        .page0_term = 1,
        .page0_live = true,
        .report = .{ .readable = true, .rtype = nvme.RTYPE_WEAR, .host_registered = true },
    } };
    // Follower walks v0 then v1: both clear and unpark in one pass.
    try testing.expect(js0.probeSameManagerWith(same_truth.face()));
    try testing.expect(js1.probeSameManagerWith(same_truth.face()));
    try testing.expect(!js0.park_gate.isParked() and !js1.park_gate.isParked());
    try testing.expect(js0.registrationClearsPark() and js1.registrationClearsPark());
    try testing.expect(!js0.succession_key_outstanding.load(.acquire));

    // A confirmed succession on v0 is never downgraded by a link loss on v1.
    JoinedSet.parkForSuccession(@ptrCast(&js0));
    try testing.expectEqual(JoinedSet.ReregisterWord.State.confirmed, js0.reregister.state());
    JoinedSet.onManagerLinkLost(@ptrCast(&js1));
    try testing.expectEqual(JoinedSet.ReregisterWord.State.confirmed, js0.reregister.state());
    try testing.expect(!js0.probeSameManagerWith(same_truth.face()));
    try testing.expect(js0.park_gate.isParked());
}

fn ReregisterModel(comptime check_gen: bool, comptime check_confirmed: bool, comptime fire_device: bool) type {
    return struct {
        const Self = @This();
        pub const thread_count: usize = 2;
        /// 0 = none, 1 = link_lost, 2 = confirmed.
        state: u8 = 1,
        gen: u8 = 1,
        snap_gen: u8 = 0,
        second_loss: bool = false,
        device_confirmed: bool = false,
        pc: [2]u8 = @splat(0),

        pub fn init() Self {
            return .{};
        }
        pub fn done(self: *const Self, t: usize) bool {
            return switch (t) {
                0 => self.pc[0] == 2,
                else => self.pc[1] == 1,
            };
        }
        pub fn step(self: *Self, t: usize) void {
            if (t == 0) {
                switch (self.pc[0]) {
                    // Snapshot before the ping.
                    0 => self.snap_gen = self.gen,
                    // Clear after the ping succeeded.
                    1 => {
                        const ok_state = if (check_confirmed) self.state == 1 else self.state != 0;
                        const ok_gen = if (check_gen) self.gen == self.snap_gen else true;
                        if (ok_state and ok_gen) self.state = 0;
                    },
                    else => unreachable,
                }
            } else if (fire_device) {
                // Device event (unregistered / successor page): dominates.
                self.state = 2;
                self.device_confirmed = true;
            } else {
                // A second onManagerLinkLost (e.g. manager unmounted right
                // after the ping): bumps gen and re-arms link_lost.
                if (self.state != 2) {
                    self.state = 1;
                    self.gen += 1;
                    self.second_loss = true;
                }
            }
            self.pc[t] += 1;
        }
        pub fn invariant(self: *const Self) !void {
            if (self.device_confirmed and self.state != 2) return error.ConfirmedCleared;
        }
        pub fn final(self: *const Self) !void {
            // If the second link loss happened AFTER the probe snapshotted
            // (so snap_gen < gen), a stale probe must never leave state == 0.
            if (self.second_loss and self.snap_gen < self.gen and self.state == 0) return error.SecondLinkLossCleared;
        }
    };
}

test "model: ReregisterWord's generation-checked CAS never clears a confirmed succession or a newer link loss; dropping either check fails" {
    const explorer = @import("../../model/explorer.zig");
    try explorer.expectHolds(ReregisterModel(true, true, false), .{});
    try explorer.expectHolds(ReregisterModel(true, true, true), .{});
    // Weakening 1: drop the generation check — a stale probe clears a second link loss.
    try explorer.expectFails(ReregisterModel(false, true, false), .{}, error.FinalViolated);
    // Weakening 2: drop the confirmed check — a stale probe clears a device-confirmed park.
    try explorer.expectFails(ReregisterModel(true, false, true), .{}, error.InvariantViolated);
}

test "classifyRecoveredPage accepts releaseRecovered's Free page carrying our exact incarnation identity and term, never spinning to T_park_max; rejects clean leaves, foreign owners, and other incarnations" {
    const id: page.Identity = .{ .node_token = 0xaaaa, .mount_slot = 7, .writer_id = 0x1111 };
    const term: u64 = 3;
    const head: u64 = 98_304;
    const rec_term: u64 = 4;

    var live = page.Page.free(1, 1, .{});
    live.state = .live;
    live.identity = id;
    live.term = term;
    try testing.expectEqual(JoinedSet.RecoveredPage{ .pending = .live }, JoinedSet.classifyRecoveredPage(live, id, term));

    var rec = live;
    rec.state = .recovered;
    rec.ledger_tail_seq = head;
    rec.head_hint = head;
    rec.recovered_by_term = rec_term;
    try testing.expectEqual(JoinedSet.RecoveredPage{ .recovered = .{ .head = head, .term = rec_term } }, JoinedSet.classifyRecoveredPage(rec, id, term));

    // After recovery.releaseRecovered: Free with our exact identity, term, head and recovered_by_term.
    var released = page.Page.free(1, 2, .{});
    released.identity = id;
    released.term = term;
    released.head_hint = head;
    released.ledger_tail_seq = head;
    released.recovered_by_term = rec_term;
    try testing.expectEqual(JoinedSet.RecoveredPage{ .recovered = .{ .head = head, .term = rec_term } }, JoinedSet.classifyRecoveredPage(released, id, term));

    // Clean leave clears identity to `.none` → foreign, never treated as recovered.
    const clean_leave = page.Page.free(1, 3, .{});
    try testing.expectEqual(JoinedSet.RecoveredPage.foreign, JoinedSet.classifyRecoveredPage(clean_leave, id, term));

    // A later incarnation on the same mount (different writer_id or term) is not our recovery.
    var newer = released;
    newer.identity.writer_id = 0x2222;
    try testing.expectEqual(JoinedSet.RecoveredPage{ .pending = .free }, JoinedSet.classifyRecoveredPage(newer, id, term));
    var other_term = released;
    other_term.term = term + 1;
    try testing.expectEqual(JoinedSet.RecoveredPage{ .pending = .free }, JoinedSet.classifyRecoveredPage(other_term, id, term));

    // Another mount owns the page → foreign; missing page → unreadable.
    var foreign = released;
    foreign.identity.node_token = 0xbbbb;
    try testing.expectEqual(JoinedSet.RecoveredPage.foreign, JoinedSet.classifyRecoveredPage(foreign, id, term));
    try testing.expectEqual(JoinedSet.RecoveredPage.unreadable, JoinedSet.classifyRecoveredPage(null, id, term));
}

test "member fence: liveOnEveryJoined and evictedOnEveryJoined use each peer volume's own appender term and id" {
    const FakePages = struct {
        be0: *KvBackend,
        p0: page.Page,
        p1: page.Page,
        fn read(ctx: *anyopaque, gpa: Allocator, be: *KvBackend) error{ Io, Corrupt, OutOfMemory }![]page.Page {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const out = try gpa.alloc(page.Page, 1);
            out[0] = if (be == self.be0) self.p0 else self.p1;
            return out;
        }
    };

    const id: page.Identity = .{ .node_token = 0x11ff, .mount_slot = 0xb693, .writer_id = 0x5555 };
    var p0 = page.Page.free(1, 4, .{});
    p0.state = .live;
    p0.identity = id;
    p0.term = 4;
    var p1 = page.Page.free(1, 2, .{});
    p1.state = .live;
    p1.identity = id;
    p1.term = 2;

    var be0: KvBackend = undefined;
    var be1: KvBackend = undefined;
    be0.gpa = testing.allocator;
    be1.gpa = testing.allocator;
    var js0: JoinedSet = undefined;
    var js1: JoinedSet = undefined;
    var peers = [_]*KvBackend{ &be0, &be1 };
    inline for (.{ .{ &js0, &be0, p0 }, .{ &js1, &be1, p1 } }) |row| {
        const js: *JoinedSet = row[0];
        const be: *KvBackend = row[1];
        const pg: page.Page = row[2];
        be.joined = js;
        js.be = be;
        js.peers = &peers;
        js.readmit = member_fence.Readmit.joiner();
        js.joiner.region = .{
            .core = undefined,
            .grant = undefined,
            .seq = undefined,
            .identity = .{ .node_token = id.node_token, .mount_slot = id.mount_slot, .writer_id = id.writer_id },
            .already = false,
        };
        js.joiner.region.?.core.appender_id = pg.appender_id;
        js.joiner.region.?.core.page = pg;
    }

    var fake: FakePages = .{ .be0 = &be0, .p0 = p0, .p1 = p1 };
    const reader: JoinedSet.PeerPagesReader = .{ .ctx = &fake, .read = &FakePages.read };
    const who0: member_fence.SelfView = .{ .appender_id = 1, .writer_id = id.writer_id, .node_token = id.node_token, .term = 4, .mgr_writer = 0xA0 };
    const who1: member_fence.SelfView = .{ .appender_id = 1, .writer_id = id.writer_id, .node_token = id.node_token, .term = 2, .mgr_writer = 0xA0 };

    // Both volumes are Live under their own distinct terms (4 vs 2): must be `.live` from either side.
    try testing.expectEqual(member_fence.Currency.live, js0.liveOnEveryJoinedWith(who0, reader));
    try testing.expectEqual(member_fence.Currency.live, js1.liveOnEveryJoinedWith(who1, reader));

    // Peer volume 1 evicted to Recovering at its own term 2: `.dead` AND `evictedOnEveryJoined` is true.
    fake.p1.state = .recovering;
    try testing.expectEqual(member_fence.Currency.dead, js0.liveOnEveryJoinedWith(who0, reader));
    try testing.expect(js0.evictedOnEveryJoinedWith(who0, reader));

    // Peer volume 1 usurped by a newer term 3: `.dead` AND `evictedOnEveryJoined` is false (must fence).
    fake.p1.state = .live;
    fake.p1.term = 3;
    try testing.expectEqual(member_fence.Currency.dead, js0.liveOnEveryJoinedWith(who0, reader));
    try testing.expect(!js0.evictedOnEveryJoinedWith(who0, reader));
}

test "SharedLink.call gives each cooperative fiber on the same lane its own reply buffer" {
    const listener_mod = @import("../../wire/listener.zig");
    const service_mod = @import("../../wire/service.zig");
    const codec_mod = @import("../../wire/codec.zig");
    const sqz_io = @import("../../exec/sqz_io.zig");
    const futex = @import("../../sync/futex.zig");

    const gpa = testing.allocator;
    const sqz = try sqz_io.SqzIo.testInstance();
    defer sqz.deinit();
    const io = sqz.io();

    const TwoPageSvc = struct {
        entered1: futex.Word = .init(0),
        release1: futex.Word = .init(0),
        entered2: futex.Word = .init(0),
        release2: futex.Word = .init(0),

        fn serve(ctx: *anyopaque, req: *const service_mod.Request, scratch: []u8) service_mod.Answer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const tg = switch (req.payload) {
                .token_grant => |g| g,
                else => return .{ .status = .{ .status = .not_manager } },
            };
            if (tg.head.object == 1) {
                self.entered1.store(1, .release);
                futex.wakeAll(&self.entered1);
                while (self.release1.load(.acquire) == 0) futex.wait(&self.release1, 0);
                var db = codec_mod.Builder.init(scratch);
                var i: u32 = 0;
                while (i < 16) : (i += 1) {
                    var name_buf: [16]u8 = undefined;
                    const name = std.fmt.bufPrint(&name_buf, "alpha_{d:0>2}", .{i}) catch unreachable;
                    verbs.GrantPage.encodeDir(&db, .{
                        .head = .{ .cookie = i + 1, .child_ino = 100 + i, .file_type = 8, .name_len = @intCast(name.len), .reserved = @splat(0) },
                        .name = name,
                    }) catch unreachable;
                }
                return .{ .ok = .{ .token_grant = .{
                    .head = .{
                        .kind = @backingInt(verbs.GrantPageKind.granted),
                        .flags = verbs.PAGE_XATTRS_COMPLETE | verbs.PAGE_HAS_DIR | verbs.PAGE_DIR_COMPLETE,
                        .reserved = 0,
                        .n_xattrs = 0,
                        .n_dir = 16,
                        .holder = 1,
                        .attrs = std.mem.zeroes(@import("../record.zig").InodeValueWire),
                        .size_epoch = 0,
                        .write_epoch = 0,
                        .reserved2 = @splat(0),
                    },
                    .xattrs_bytes = "",
                    .dir_bytes = db.written(),
                } } };
            } else {
                self.entered2.store(1, .release);
                futex.wakeAll(&self.entered2);
                while (self.release2.load(.acquire) == 0) futex.wait(&self.release2, 0);
                var xb = codec_mod.Builder.init(scratch);
                var i: u32 = 0;
                while (i < 24) : (i += 1) {
                    var kbuf: [16]u8 = undefined;
                    const k = std.fmt.bufPrint(&kbuf, "user.k{d:0>2}", .{i}) catch unreachable;
                    verbs.GrantPage.encodeXattr(&xb, .{ .name = k, .value = "overwrite-payload-bytes" }) catch unreachable;
                }
                return .{ .ok = .{ .token_grant = .{
                    .head = .{
                        .kind = @backingInt(verbs.GrantPageKind.granted),
                        .flags = verbs.PAGE_XATTRS_COMPLETE,
                        .reserved = 0,
                        .n_xattrs = 24,
                        .n_dir = 0,
                        .holder = 1,
                        .attrs = std.mem.zeroes(@import("../record.zig").InodeValueWire),
                        .size_epoch = 0,
                        .write_epoch = 0,
                        .reserved2 = @splat(0),
                    },
                    .xattrs_bytes = xb.written(),
                    .dir_bytes = "",
                } } };
            }
        }
    };

    var svc_state: TwoPageSvc = .{};
    var svc: service_mod.Service = .init;
    svc.register(.token_grant, .{ .ctx = &svc_state, .serve = TwoPageSvc.serve });
    const secret: wire_auth.Secret = @splat(0x73);
    const l = try listener_mod.Listener.start(gpa, testing.io, .{ .explicit = try endpoint.parseEndpoint("127.0.0.1:0") }, &svc, secret, .{ .raw_cpus = 2, .nofile = 1 << 16 });
    defer l.stop();

    var link = SharedLink.init(gpa, io, l.advertised, secret, .{ .node_token = 0xE, .writer_id = 0xE0, .mount_slot = 1, .reserved = 0 });
    defer link.deinit();
    try link.dial();

    const Gate = struct {
        fiber1_got: futex.Word = .init(0),
        allow_parse1: futex.Word = .init(0),
    };
    var gate: Gate = .{};

    const Workers = struct {
        fn fiber1(sh: *SharedLink, g: *Gate, io_h: Io) !void {
            const rep = try sh.call(.{ .token_grant = .{
                .head = .{ .volume = 0, .wants = verbs.WANT_RECORDS | verbs.WANT_DENTRIES, .mode = 0, .xattr_after_len = 0, .client_id = 1, .object = 1, .after = 0 },
                .bytes = "",
            } });
            const page_v = rep.token_grant;
            var snapshot: [4096]u8 = undefined;
            if (page_v.dir_bytes.len > snapshot.len) return error.Unexpected;
            @memcpy(snapshot[0..page_v.dir_bytes.len], page_v.dir_bytes);
            g.fiber1_got.store(1, .release);
            futex.wakeAll(&g.fiber1_got);
            while (g.allow_parse1.load(.acquire) == 0) {
                io_h.futexWaitUncancelable(u32, &g.allow_parse1.raw, 0);
            }
            // If Fiber 2 aliased the same ReplyBuf, `page_v.dir_bytes` was
            // overwritten in place (live panic: `attempt to unwrap error: Malformed`).
            if (!std.mem.eql(u8, snapshot[0..page_v.dir_bytes.len], page_v.dir_bytes)) return error.ReplyBufferAliased;
            var ds = page_v.dir();
            var count: u32 = 0;
            while (ds.next()) |d| {
                var exp_buf: [16]u8 = undefined;
                const exp = std.fmt.bufPrint(&exp_buf, "alpha_{d:0>2}", .{count}) catch unreachable;
                if (!std.mem.eql(u8, exp, d.name)) return error.ReplyBufferAliased;
                count += 1;
            }
            if (count != 16) return error.ReplyBufferAliased;
        }
        fn fiber2(sh: *SharedLink) !void {
            const rep = try sh.call(.{ .token_grant = .{
                .head = .{ .volume = 0, .wants = verbs.WANT_RECORDS, .mode = 0, .xattr_after_len = 0, .client_id = 1, .object = 2, .after = 0 },
                .bytes = "",
            } });
            var xs = rep.token_grant.xattrs();
            var count: u32 = 0;
            while (xs.next()) |_| count += 1;
            if (count != 24) return error.Unexpected;
        }
    };

    const lane = sqz.metaLanes()[0];
    var f1 = try sqz.spawnOn(lane, Workers.fiber1, .{ &link, &gate, io });
    defer {
        svc_state.release1.store(1, .release);
        futex.wakeAll(&svc_state.release1);
        svc_state.release2.store(1, .release);
        futex.wakeAll(&svc_state.release2);
        gate.allow_parse1.store(1, .release);
        futex.ioWake(io, &gate.allow_parse1, std.math.maxInt(u32));
        _ = f1.await(io) catch {};
    }
    while (svc_state.entered1.load(.acquire) == 0) futex.wait(&svc_state.entered1, 0);

    var f2 = try sqz.spawnOn(lane, Workers.fiber2, .{&link});
    while (svc_state.entered2.load(.acquire) == 0) futex.wait(&svc_state.entered2, 0);

    // Deliver Reply 1 first; wait until Fiber 1 holds its decoded `GrantPage`.
    svc_state.release1.store(1, .release);
    futex.wakeAll(&svc_state.release1);
    while (gate.fiber1_got.load(.acquire) == 0) futex.wait(&gate.fiber1_got, 0);

    // Now deliver Reply 2 while Fiber 1 still holds slices into its reply buffer.
    svc_state.release2.store(1, .release);
    futex.wakeAll(&svc_state.release2);
    try f2.await(io);

    // Let Fiber 1 parse its `GrantPage`: its buffer must be untouched.
    gate.allow_parse1.store(1, .release);
    futex.ioWake(io, &gate.allow_parse1, std.math.maxInt(u32));
    try f1.await(io);
}
