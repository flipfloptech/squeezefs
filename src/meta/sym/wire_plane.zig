//! The daemon's cluster-wire plane (Linux; charter §5.5 "The manager
//! lease … Verbs (one wire family over the cluster wire)", "Membership is
//! sharded by home volume", "Slot → holder resolution … endpoints
//! published into each writer's claim-set entry"; §5.7 "the D0 winner IS
//! the manager and a later RW mount JOINS it"; `docs/porting/
//! sym_wire_membership_recovery.md` §5.2 "one listener per daemon serving
//! `ManagerSetService` (dispatch by the frame's `volume` ordinal to that
//! volume's service; a node manages the volumes it won)"): what `mount`
//! arms once the set is open and this process holds the manager lease of
//! every volume it opened — the N-daemon posture's MANAGER half.
//!
//! ONE listener on `SQUEEZEFS_MW_BIND` (rung 3 of the join ladder: an
//! explicit `off` REFUSES a writable mount — "a writer that cannot be
//! SEEN cannot be EVICTED"), authenticated by the set's `job:enroll`
//! secret (tree 0 of volume 0; `wire/auth.zig`), serving on ONE
//! `service.Service`:
//!   - the manager family (`ManagerSet`: the region verbs + the slot verbs
//!     of every volume this daemon manages, dispatched by the request's
//!     volume);
//!   - the membership shard (`OwnerService`: join / renew / leave /
//!     census) — the volumes this daemon manages fold into ONE owner at
//!     its home volume, since every member homed on any of them renews at
//!     this very listener (the frame's `volume` is the manager family's
//!     key, membership has none);
//!   - the death ledger's writer verbs (`RecordDeath` / `RecordRecovered`,
//!     volume 0's manager);
//!   - the token holder's face (`token_grant` / `recall_ack` / `release` /
//!     `custody_grant`) over this daemon's trees, its A1½ recall armed on
//!     every volume's conveyor pass;
//!   - the cross-owner step service (`XvStep` / `LookupExact`) and the
//!     set-wide `dir_rename` lease (volume 0's manager).
//!
//! The endpoint is published TWICE: into each managed volume's RAM
//! endpoint table (`PublishEndpoint`'s home, what `ResolveEndpoint`
//! answers) and as the DURABLE `endpoint:{appender 0}` control record of
//! each volume — the word a joiner reads off the device, through the
//! offline tree-0 reader, before it holds any wire (the manager's own
//! entry in the claim set; charter §5.5).
//!
//! The owner shard arms at the manager's term with the predecessor's
//! writer roster (the `member:` rows of tree 0) as the grace window's
//! `expected`; its death sink is the ledger's writer. The cadence tick
//! (the reclaim fiber's) runs the shard's eviction and grace reap and the
//! ledger's projection, whose volume hooks are the §5.9 recovery driver
//! bound over every managed volume (`membership/volume_bind.zig`): a dead
//! member's region on this daemon's volumes is recovered by the poll that
//! sees its record, and the recovered slots' open intents roll forward.
//!
//! Teardown in order: the token hook disarmed on every conveyor (a pass in
//! flight finishes its recall first), the listener stopped (every
//! connection severed, the accept thread joined), the services dropped.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const counters = @import("../../core/counters.zig");
const knobs = @import("../../core/knobs.zig");
const clock = @import("../../core/clock.zig");
const log = @import("../../core/log.zig");
const thread_name = @import("../../core/thread_name.zig");
const sync_tick = @import("../../sync/tick.zig");
const futex = @import("../../sync/futex.zig");
const errors = @import("../../core/errors.zig");
const checksum = @import("../../core/checksum.zig");
const key = @import("../key.zig");
const checkpoint = @import("../checkpoint.zig");
const node_cache = @import("../node_cache.zig");
const tree = @import("../tree.zig");
const record = @import("../record.zig");
const backend = @import("../backend.zig");
const meta_set = @import("../meta_set.zig");
const claim = @import("../guard/claim.zig");
const guard_gate = @import("../guard/gate.zig");
const manager = @import("manager.zig");
const page = @import("appender_page.zig");
const cr = @import("control_records.zig");
const membership = @import("membership.zig");
const shard = membership.shard;
const death_ledger = membership.death_ledger;
const join_ladder = membership.join_ladder;
const volume_bind = membership.volume_bind;
const tokens = @import("tokens.zig");
const lease_epoch = @import("../../data/lease_epoch.zig");
const xv = @import("xv.zig");
const dir_rename = xv.dir_rename;
const alloc_lease = @import("../../data/sym_planes/alloc_lease.zig");
const plane_arm = @import("../../data/sym_planes/plane_arm.zig");
const wire_bind = @import("../../data/sym_planes/wire_bind.zig");
const block_grant = @import("../../data/sym_planes/block_grant.zig");
const cross_slot = @import("../../data/sym_planes/cross_slot.zig");
const data_bitmap = @import("../../data/sym_planes/data_bitmap.zig");
const sym_records = @import("../../data/sym_planes/records.zig");
const kvda_home = @import("kvda_home.zig");
const slots_lt = @import("slots/lease_table.zig");
const slots_handover = @import("slots/handover.zig");
const DataPlane = @import("../../data/plane.zig").DataPlane;
const router = @import("../../data/router.zig");
const set_config = @import("../../data/set_config.zig");
const lifecycle_stats = @import("../../ops/lifecycle/stats.zig").stats;
const lattice = @import("../../ops/lifecycle/lattice.zig");
const joined = @import("joined.zig");
const route_table = @import("../routing/route_table.zig");
const wire_auth = @import("../../wire/auth.zig");
const listener = @import("../../wire/listener.zig");
const endpoint = @import("../../wire/endpoint.zig");
const service = @import("../../wire/service.zig");
const verbs = @import("../../wire/verbs.zig");
const frame = @import("../../wire/frame.zig");
const screen_mod = @import("../../wire/screen.zig");
const proc = @import("../guard/proc.zig");
const quota_service = @import("quota_service.zig");
const quota_types = @import("../quota/types.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("sym/wire_plane is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

const MetaSet = meta_set.MetaSet;
const KvBackend = backend.KvBackend;

pub const stats = struct {
    /// 1 while the listener is up.
    pub var wire_listener_up: counters.Gauge = .{};
    /// Live connections on the listener (sampled at each render).
    pub var wire_listener_connections: counters.Gauge = .{};
    /// Endpoint records written durably (one per managed volume per arm).
    pub var wire_endpoint_publications: counters.ShardedCounter = .{};
    /// Cadence ticks of the plane (eviction + grace reap + ledger poll).
    pub var wire_plane_ticks: counters.ShardedCounter = .{};
    /// Live members this process re-joined in place after its home shard
    /// evicted them (decision 0003 §BS).
    pub var wire_rejoins_in_place: counters.ShardedCounter = .{};
};

/// Why the plane refused to arm (each reported by name at the mount).
pub const StartError = error{
    /// Rung 3: `SQUEEZEFS_MW_BIND=off` on a writable mount.
    MembershipOff,
    /// `SQUEEZEFS_MW_BIND` neither `auto`, `off` nor `addr:port`.
    MalformedBind,
    /// Tree 0 of volume 0 carries no (or an undecodable) `job:enroll`
    /// record: formatted before the record existed — reformat.
    EnrollMissing,
    /// The listener could not bind or start.
    ListenerRefused,
    /// The membership clocks derive unsafe (`T_self ≤ 0`).
    UnsafeClocks,
    /// The endpoint record could not be committed.
    Io,
    OutOfMemory,
};

pub fn startReason(e: StartError) []const u8 {
    return switch (e) {
        error.MembershipOff => "rung 3: SQUEEZEFS_MW_BIND=off on a writable mount — a writer that cannot be SEEN cannot be EVICTED (`-o ro` is the read posture)",
        error.MalformedBind => "SQUEEZEFS_MW_BIND is neither `auto`, `off` nor an `addr:port` / `[v6]:port` literal",
        error.EnrollMissing => "volume 0's control tree carries no decodable job:enroll record — formatted before the cluster wire existed; reformat",
        error.ListenerRefused => "the cluster wire listener could not bind (see the log)",
        error.UnsafeClocks => "the membership lease clocks derive unsafe (T_self ≤ 0) at the T_owner in force",
        error.Io => "the endpoint record could not be committed to tree 0",
        error.OutOfMemory => "out of memory",
    };
}

/// The manager's appender id — the holder every joiner's divert keys the
/// manager's token plane by (`LocalResolver.homeOf`: identity = holder).
const MANAGER_HOLDER: u32 = @import("../journal.zig").FIXED_RING_APPENDER;

/// Test seam: the successor's §DA proof of a same-host page's writer at its
/// arm (`priorRoster`; null = `proc.proveWriter`) — a test answers per call.
pub var test_prove_writer: if (builtin.is_test) ?*const fn (writer_id: u64) proc.WriterProof else void = if (builtin.is_test) null else {};

/// The longest `host:port` text (`[v6]:port` at full width).
pub const ENDPOINT_TEXT_MAX: usize = 64;

/// The token holder's table floor (`tokens.table.tokenObjectsCap` scales it
/// up with the reader records budget so multi-reader scans never trip `TableFull`).
pub const TOKEN_OBJECTS_CAP: u32 = tokens.table.TOKEN_OBJECTS_FLOOR;

/// The manager half's state: the verb faces, the owner shard, the death
/// ledger, the `dir_rename` lease — what a JOINED daemon has none of.
const ManagerHalf = struct {
    faces: []join_ladder.ManagerHandlers,
    managers: join_ladder.ManagerSet,
    owner: shard.Owner,
    owner_svc: shard.OwnerService,
    rows: RowStore,
    ledger_store: LedgerStore,
    ledger: death_ledger.Ledger,
    ledger_handlers: death_ledger.LedgerHandlers,
    projection: death_ledger.Projection,
    /// The recovery driver over each managed volume (`volume_bind`): the
    /// projection's hooks, so a dead member's region on this daemon's
    /// volumes is recovered by its poll.
    bindings: []*volume_bind.VolumeBinding,
    hooks: []death_ledger.VolumeHook,
    adoption: volume_bind.AdoptionBinding,
    rename_store: RenameStore,
    rename_lease: dir_rename.Lease,
    rename_svc: dir_rename.LeaseService,
    death_fanout: DeathFanout,
};

/// The owner's ONE death sink fanned out: the token holder sweeps the
/// dead member's grants FIRST (`noteMemberDeparted` — its outstanding
/// recalls complete `expired_with_lease`, nothing waits a TTL on a corpse;
/// a same-node successor under the same identity starts clean), then the
/// ledger records the death.
const DeathFanout = struct {
    plane: *WirePlane,
    ledger: shard.DeathSink,

    fn sink(self: *DeathFanout) shard.DeathSink {
        return .{ .ctx = self, .noteDeath = &noteDeath };
    }

    fn noteDeath(ctx: ?*anyopaque, dead: shard.DeadMember) void {
        const self: *DeathFanout = @ptrCast(@alignCast(ctx.?));
        self.plane.holder.noteMemberDeparted(self.plane.io, clientIdOf(dead.id));
        self.plane.peers.forgetMember(clientIdOf(dead.id));
        // Every volume this process manages stops resolving the corpse's
        // listener at the eviction, not at its recovery.
        if (dead.identity) |w| for (self.plane.set.volumes) |be| if (be.sym) |aset| aset.manager.retireEndpointOf(.{ .node_token = w.node_token, .mount_slot = w.mount_slot });
        self.ledger.noteDeath(self.ledger.ctx, dead);
    }
};

/// The offers a grant carried, held for the follower: accepting one is
/// `AcquireSlot` over the wire and the slot's install — never the beat's.
const OfferQueue = struct {
    lock: Io.Mutex = .init,
    items: [CAP]Offer = undefined,
    len: usize = 0,

    /// Two grants' worth of the carriage's cap.
    const CAP = 2 * shard.CARRIAGE_MAX;
    const Offer = struct { slot: u16, holder: u32 };

    /// False when full (the offer is dropped, as a failed accept is).
    /// Deduplicates by `slot` so bursts of piggybacked offer hints never
    /// overflow the queue.
    fn push(self: *OfferQueue, io: Io, o: Offer) bool {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        for (self.items[0..self.len]) |*existing| {
            if (existing.slot == o.slot) {
                existing.holder = o.holder;
                return true;
            }
        }
        if (self.len == CAP) return false;
        self.items[self.len] = o;
        self.len += 1;
        return true;
    }

    /// Every queued offer moved into `out`, in grant order.
    fn take(self: *OfferQueue, io: Io, out: *[CAP]Offer) []const Offer {
        self.lock.lockUncancelable(io);
        defer self.lock.unlock(io);
        const n = self.len;
        @memcpy(out[0..n], self.items[0..n]);
        self.len = 0;
        return out[0..n];
    }
};

/// The joined half's state (charter §5.7 "a later RW mount JOINS it"):
/// this mount as a MEMBER of its home shard — the join with its own
/// endpoint, the park gate's clocks from the grant, the endpoint published
/// to the manager's RAM table, the self-lease the divert reads, and two
/// threads. The BEAT renews at the cadence (parked, it reclaims) and waits
/// on nothing else: `T_self` is the member's own clock, and its home shard
/// evicts at `T_owner` only a member that stopped renewing. The FOLLOWER
/// owns every other wire duty — the census pull, a reclaim's re-point and
/// re-publication, the set-config learn, a carried offer's accept — each
/// bounded only by the dialer's reply bound (10 s, against the smoke's 3 s
/// `T_owner`): on the beat, one slow call to a freshly remounted manager
/// cost the LIVE member its lease (its committers parked at `T_self`, the
/// manager evicted it at `T_owner`, the reclaim met `UnknownLease`: the
/// kill matrix's double park, 2026-10-24).
const JoinedHalf = struct {
    plane: *WirePlane,
    js: *joined.JoinedSet,
    member: shard.Member,
    poison: Poison,
    beat: std.Thread = undefined,
    /// Null between a re-join's stop of the follower and its re-spawn (a
    /// refused re-join leaves none).
    follower: ?std.Thread = null,
    stop: std.atomic.Value(bool) = .init(false),
    /// The follower ends while the beat re-joins in place (it reads the
    /// incarnation's words); the beat re-spawns it after.
    follow_stop: std.atomic.Value(bool) = .init(false),
    /// Re-joins in place this member made (`.stats` `member_rejoins_in_place`).
    rejoins_in_place: std.atomic.Value(u64) = .init(0),
    /// A re-join published successors whose predecessors' node caches are
    /// still to release (the beat's alone).
    retired_caches_owed: bool = false,
    /// Reclaims the beat landed (monotone): the follower re-points and
    /// re-publishes once per count it has not handled. The beat's Release
    /// increment pairs with the follower's Acquire load, which then reads
    /// `rejoin_epoch`.
    rejoins: std.atomic.Value(u64) = .init(0),
    rejoin_epoch: std.atomic.Value(u64) = .init(0),
    /// Grants the beat learnt (renewals and reclaims; monotone) and the
    /// set-config generation the last one carried: the follower compares
    /// once per grant (the cadence of a pull's retry). Release on the
    /// count pairs with the follower's Acquire, which then reads the word.
    grants: std.atomic.Value(u64) = .init(0),
    granted_generation: std.atomic.Value(u64) = .init(0),
    /// Queued offers to accept on the follower (from renewal carriage or fast
    /// `StepOutcome`/`RecordShipReply` hints) and joiner-initiated handover
    /// offers to complete (`OfferSlot` + flush + `ReleaseSlot`), each routed
    /// through `volumeOfSlot(slot)` so multi-MDT sets work across every volume.
    offers: OfferQueue = .{},
    handovers: OfferQueue = .{},
    /// Futex wake word for `follow`: incremented whenever work or stop arrives
    /// so offer accepts and joiner handover releases run within microseconds
    /// instead of waiting for the 80 ms periodic tick.
    follow_wake: futex.Word = .init(0),
    /// The last tick's verdict class for `.stats` (0 idle, 1 renewed, 2
    /// parked, 3 fenced, 4 rejoined, 5 re-joined in place).
    last_verdict: std.atomic.Value(u8) = .init(0),
    renewals: std.atomic.Value(u64) = .init(0),
    /// The writer plane whose windows every renewal declares (published
    /// by `bindDataPlanes` with release; the beat reads it with acquire).
    windows: std.atomic.Value(?*plane_arm.WriterPlane) = .init(null),
    /// The declaration's frame bytes for the member's next renewal (the
    /// member borrows them for the call on this thread).
    decl_buf: []u8,
    /// The owner's census as this member sees it: pulled by the follower
    /// once per renew interval, read by the token lease oracle and the
    /// parked guard scopes' sweep for every member but the manager (whose
    /// word is this member's own lease).
    census: membership.census_view.CensusView,
    /// The members the last census commit retired (the follower's buffer).
    departed: std.ArrayList(membership.census_view.Departure) = .empty,
    /// `SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD`: the FIFO path the beat parks
    /// on ONCE — at the first tick that finds the path present — until a
    /// writer opens it (the renewal pinned past `T_owner` while the mount
    /// serves). Null = no hold.
    beat_hold: ?[]const u8 = null,
    beat_held: bool = false,
    /// `SQUEEZEFS_TEST_MEMBERSHIP_FOLLOW_HOLD`: the FIFO path the follower
    /// parks on ONCE. Null = no hold. `follow_held` is the unit rig's word
    /// that the hold began (Release here, its Acquire there).
    follow_hold: ?[]const u8 = null,
    follow_held: std.atomic.Value(bool) = .init(false),
    /// `SQUEEZEFS_TEST_MEMBERSHIP_JOIN_HOLD`: the FIFO path the start's
    /// membership join parks on, after the volumes joined (the pages Live),
    /// when the path is present. Null = no hold.
    join_hold: ?[]const u8 = null,

    /// A tenth of the shipped `T_self` floor (the smoke's `T_owner` of
    /// 3 s derives a 797 ms `T_self`; a tick every 80 ms meets a 265 ms
    /// renew cadence with three chances) — the member's own beat, never
    /// the daemon's slower cadences.
    const TICK_MS: u64 = 80;

    /// The beat: the renewal (parked, the reclaim) and the park's expiry —
    /// no other wire call, so nothing but the renewal's own round trip
    /// stands between two renewals.
    fn run(self: *JoinedHalf) void {
        var name_buf: thread_name.CommBuf = undefined;
        _ = thread_name.nameCurrentThread(&name_buf, "sqz-member");
        while (!self.stop.load(.acquire)) {
            self.holdBeatIfArmed();
            // The windows this writer holds ride the renewal (charter §5.5):
            // refreshed every beat from the writer plane once it is armed.
            if (self.windows.load(.acquire)) |wp| {
                const d = wp.declareWindows(self.decl_buf);
                self.member.windows_bytes = d.bytes;
                self.member.n_windows = d.n_windows;
            }
            // A parked reclaim calls `join` on this link. A reply timeout
            // leaves the session up, so without this the join keeps
            // dialling the frozen manager after the successor has
            // checkpointed `endpoint:{0}`.
            if (self.js.park_gate.isParked()) self.js.link.repointIfMoved();
            const t = clock.monotonicNs();
            const v = self.member.tick(t / std.time.ns_per_ms, t);
            self.plane.releaseRetiredIfDrained(self);
            if (v == .evicted) {
                // The home shard evicted this live member: re-join in
                // place, or the fail-stop (`WirePlane.rejoinInPlace`).
                if (!self.plane.rejoinInPlace(self)) return;
                self.last_verdict.store(5, .release);
                sleepTick();
                continue;
            }
            self.last_verdict.store(switch (v) {
                .idle => 0,
                .renewed => 1,
                .parked => 2,
                .fenced => 3,
                .rejoined => 4,
                .evicted => unreachable,
            }, .release);
            if (v == .renewed) _ = self.renewals.fetchAdd(1, .monotonic);
            if (v == .fenced) {
                // Terminal: the poison latched the volumes FAILED.
                return;
            }
            if (v == .renewed or v == .rejoined) {
                for (self.plane.set.volumes) |be| if (be.joined) |js| js.grant_term.store(self.member.term, .release);
                self.granted_generation.store(self.member.config_generation, .monotonic);
                _ = self.grants.fetchAdd(1, .release);
            }
            if (v == .rejoined) {
                self.rejoin_epoch.store(self.member.epoch, .monotonic);
                _ = self.rejoins.fetchAdd(1, .release);
            }
            _ = self.js.park_gate.expireIfDue(clock.monotonicNs(), self.poison.sink());
            sleepTick();
        }
    }

    /// A plain OS thread of the daemon's own: the kernel's sleep, never an
    /// `Io` handle (the lanes' timers are the lanes').
    fn sleepTick() void {
        const ts: linux.timespec = .{ .sec = 0, .nsec = @intCast(TICK_MS * std.time.ns_per_ms) };
        _ = linux.nanosleep(&ts, null);
    }

    fn wakeFollow(self: *JoinedHalf) void {
        // Release pairs with waitFollow's Acquire load before waitTimeout.
        _ = self.follow_wake.fetchAdd(1, .release);
        futex.wakeOne(&self.follow_wake);
    }

    fn waitFollow(self: *JoinedHalf, seen: u32, max_wait_ns: u64) void {
        _ = futex.waitTimeout(&self.follow_wake, seen, @min(TICK_MS * std.time.ns_per_ms, max_wait_ns));
    }

    fn pushOffer(self: *JoinedHalf, slot: u16, holder: u32) void {
        if (!self.offers.push(self.plane.io, .{ .slot = slot, .holder = holder })) {
            log.warn("cluster wire: the offer of slot {d} is dropped — {d} offers wait on the member's follower", .{ slot, OfferQueue.CAP });
            return;
        }
        self.wakeFollow();
    }

    fn pushHandoverFn(ctx: *anyopaque, slot: u16, to: u32) void {
        const self: *JoinedHalf = @ptrCast(@alignCast(ctx));
        if (!self.handovers.push(self.plane.io, .{ .slot = slot, .holder = to })) {
            log.warn("cluster wire: the joiner handover of slot {d} is dropped — {d} handovers wait on the member's follower", .{ slot, OfferQueue.CAP });
            return;
        }
        self.wakeFollow();
    }

    /// Bounded non-blocking retry queue for incoming slot offers whose holder
    /// (another joiner) has not finished its async release yet. Kept local to
    /// the follower thread so retries never sleep across outgoing handovers.
    const PendingOfferQueue = struct {
        const CAP = OfferQueue.CAP;
        const BACKOFFS_MS = [_]u64{ 5, 10, 15, 25, 45, 100 };

        const Entry = struct {
            slot: u16,
            holder: u32,
            attempt: u8,
            next_try_ns: u64,
        };

        items: [CAP]Entry = undefined,
        len: usize = 0,

        fn schedule(self: *PendingOfferQueue, slot: u16, holder: u32, attempt: u8, now_ns: u64) void {
            if (attempt >= BACKOFFS_MS.len) return;
            const next_ns = now_ns + BACKOFFS_MS[attempt] * std.time.ns_per_ms;
            for (self.items[0..self.len]) |*e| {
                if (e.slot == slot) {
                    e.holder = holder;
                    e.attempt = attempt;
                    e.next_try_ns = @min(e.next_try_ns, next_ns);
                    return;
                }
            }
            if (self.len < CAP) {
                self.items[self.len] = .{ .slot = slot, .holder = holder, .attempt = attempt, .next_try_ns = next_ns };
                self.len += 1;
            }
        }

        fn remove(self: *PendingOfferQueue, slot: u16) void {
            var i: usize = 0;
            while (i < self.len) {
                if (self.items[i].slot == slot) {
                    self.len -= 1;
                    self.items[i] = self.items[self.len];
                    return;
                }
                i += 1;
            }
        }

        fn takeDue(self: *PendingOfferQueue, now_ns: u64, out: *[CAP]Entry) []Entry {
            var n: usize = 0;
            var i: usize = 0;
            while (i < self.len) {
                if (self.items[i].next_try_ns <= now_ns) {
                    out[n] = self.items[i];
                    n += 1;
                    self.len -= 1;
                    self.items[i] = self.items[self.len];
                } else {
                    i += 1;
                }
            }
            return out[0..n];
        }

        fn earliestNs(self: *const PendingOfferQueue) ?u64 {
            if (self.len == 0) return null;
            var best: u64 = self.items[0].next_try_ns;
            for (self.items[1..self.len]) |e| best = @min(best, e.next_try_ns);
            return best;
        }
    };

    /// The follower: the member's wire duties besides the renewal, in the
    /// beat's order — a reclaim's follow-up, outgoing joiner handover releases
    /// FIRST (so mutual joiner-to-joiner handovers never stall each other),
    /// then non-blocking incoming offer accepts + due retries, the census, and
    /// the set-config learn. Ends with the beat, or at the poison.
    fn follow(self: *JoinedHalf) void {
        var name_buf: thread_name.CommBuf = undefined;
        _ = thread_name.nameCurrentThread(&name_buf, "sqz-member-fol");
        var rejoins_handled: u64 = 0;
        var grants_handled: u64 = 0;
        var offers: [OfferQueue.CAP]OfferQueue.Offer = undefined;
        var handovers: [OfferQueue.CAP]OfferQueue.Offer = undefined;
        var pending_offers: PendingOfferQueue = .{};
        var due_offers: [PendingOfferQueue.CAP]PendingOfferQueue.Entry = undefined;
        while (!self.stop.load(.acquire) and !self.follow_stop.load(.acquire)) {
            if (self.member.words.fenced.load(.acquire) or self.js.park_gate.isExpired()) return;
            self.holdFollowIfArmed();
            // Acquire snapshot BEFORE draining queues so any concurrent push
            // or stop flips `follow_wake` and prevents waitFollow from sleeping.
            const wake_seen = self.follow_wake.load(.acquire);
            const rejoins = self.rejoins.load(.acquire);
            if (rejoins != rejoins_handled) {
                rejoins_handled = rejoins;
                self.followReclaim(self.rejoin_epoch.load(.monotonic));
            }
            // Drain outgoing releases BEFORE incoming offer accepts so two
            // joiners handing slots to each other release immediately.
            for (self.handovers.take(self.plane.io, &handovers)) |h| {
                self.plane.set.volumeOfSlot(h.slot).slots.completeJoinerOffer(h.slot, h.holder);
            }
            for (self.offers.take(self.plane.io, &offers)) |o| {
                switch (self.plane.set.volumeOfSlot(o.slot).slots.tryAcceptOfferOnce(o.slot, o.holder)) {
                    .accepted, .give_up => pending_offers.remove(o.slot),
                    .retry_later => pending_offers.schedule(o.slot, o.holder, 0, clock.monotonicNs()),
                }
            }
            for (pending_offers.takeDue(clock.monotonicNs(), &due_offers)) |d| {
                switch (self.plane.set.volumeOfSlot(d.slot).slots.tryAcceptOfferOnce(d.slot, d.holder)) {
                    .accepted, .give_up => {},
                    .retry_later => pending_offers.schedule(d.slot, d.holder, d.attempt + 1, clock.monotonicNs()),
                }
            }
            self.pullCensusIfDue();
            // The grant's set-config generation ahead of this daemon's
            // word: the manager added or removed a data volume online.
            const grants = self.grants.load(.acquire);
            if (grants != grants_handled) {
                grants_handled = grants;
                const g = self.granted_generation.load(.monotonic);
                if (g > lifecycle_stats.volume_config_generation.load()) self.plane.learnSetConfig(g);
            }
            self.maintainManagerLinks();
            if (!self.stop.load(.acquire) and !self.follow_stop.load(.acquire)) {
                const now_wait = clock.monotonicNs();
                const wait_ns: u64 = if (pending_offers.earliestNs()) |due_ns|
                    if (due_ns <= now_wait) 0 else due_ns - now_wait
                else
                    TICK_MS * std.time.ns_per_ms;
                if (wait_ns != 0) self.waitFollow(wake_seen, wait_ns);
            }
        }
    }

    /// Keep every joined volume's live manager link warm below
    /// `SESSION_IDLE_TIMEOUT_MS` (non-home volumes carry no periodic
    /// membership renewals) and probe any `link_lost` park to release it if
    /// the same manager is still alive while our host stayed registered.
    fn maintainManagerLinks(self: *JoinedHalf) void {
        const now = clock.monotonicNs();
        const idle_ns = joined.SharedLink.IDLE_KEEPALIVE_MS * std.time.ns_per_ms;
        for (self.plane.set.volumes) |be| {
            const js = be.joined orelse continue;
            js.probeSameManagerIfLinkLost();
            _ = js.link.keepaliveIfIdle(now, idle_ns);
        }
    }

    /// A reclaim admitted by a SUCCESSOR manager: its grant table is fresh,
    /// so every token this mount holds from holder 0 is unproven — the
    /// plane re-points (every token dropped, the channel fail-closed until
    /// a round completes); its RAM endpoint table is fresh, so this
    /// listener is published again under the same appender id (what the
    /// successor's divert and step sessions dial).
    fn followReclaim(self: *JoinedHalf, epoch: u64) void {
        _ = self.plane.divert.repoint(self.plane.io, MANAGER_HOLDER, MANAGER_HOLDER);
        _ = self.plane.publishToManager();
        log.info("cluster wire: the home shard's successor at {f} admitted the reclaim (epoch {d}) — the manager's token plane re-pointed, this listener re-published", .{ self.js.managerEndpoint(), epoch });
        // A T_self park is also "reclaiming against the successor". The
        // beat only releases `reason == .succession` (after PR
        // re-registration). Without this, a T_self park from a stopped
        // manager outlives T_park_max and poisons the joiner during the
        // next succession (PR-6 soak cycle 3).
        if (self.js.park_gate.reason == .t_self) _ = self.js.park_gate.release(0, 0);
    }

    /// The member's carriage: an offer queued for the follower, a release
    /// notice applied here (a local cache eviction).
    fn carriageSink(self: *JoinedHalf) shard.CarriageSink {
        return .{ .ctx = self, .offered = &carriageOffered, .released = &carriageReleased };
    }

    fn carriageOffered(ctx: ?*anyopaque, slot: u16, holder: u32) void {
        const self: *JoinedHalf = @ptrCast(@alignCast(ctx.?));
        self.pushOffer(slot, holder);
    }

    fn carriageReleased(ctx: ?*anyopaque, slot: u16) void {
        const self: *JoinedHalf = @ptrCast(@alignCast(ctx.?));
        self.plane.set.volumeOfSlot(slot).slots.onCarriageReleased(slot);
    }

    /// `SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD`: the beat parks, once, at the
    /// first tick that finds the FIFO present, until a writer opens it —
    /// no renewal, no reclaim beat, while every other thread serves.
    fn holdBeatIfArmed(self: *JoinedHalf) void {
        const path = self.beat_hold orelse return;
        if (self.beat_held) return;
        Io.Dir.cwd().access(self.plane.io, path, .{}) catch return;
        self.beat_held = true;
        log.warn("cluster wire: SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD — the member's beat holds (no renewal) until a writer opens {s}", .{path});
        self.js.member_beat_held.store(true, .release);
        const f = Io.Dir.cwd().openFile(self.plane.io, path, .{}) catch |e| {
            log.warn("cluster wire: the beat hold could not open {s} ({t}); not holding", .{ path, e });
            self.js.member_beat_held.store(false, .release);
            return;
        };
        f.close(self.plane.io);
        self.js.member_beat_hold_done.store(true, .release);
        self.js.member_beat_held.store(false, .release);
        log.warn("cluster wire: SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD released — the beat resumes", .{});
    }

    /// `SQUEEZEFS_TEST_MEMBERSHIP_JOIN_HOLD`: the start's membership join
    /// parks, when the FIFO is present, until a writer opens it — the
    /// mount's pages are Live at the manager and it is no census member
    /// yet.
    fn holdJoinIfArmed(self: *JoinedHalf) void {
        const path = self.join_hold orelse return;
        Io.Dir.cwd().access(self.plane.io, path, .{}) catch return;
        log.warn("cluster wire: SQUEEZEFS_TEST_MEMBERSHIP_JOIN_HOLD — the membership join holds (the pages Live, no census member yet) until a writer opens {s}", .{path});
        const f = Io.Dir.cwd().openFile(self.plane.io, path, .{}) catch |e| {
            log.warn("cluster wire: the membership join hold could not open {s} ({t}); not holding", .{ path, e });
            return;
        };
        f.close(self.plane.io);
        log.warn("cluster wire: SQUEEZEFS_TEST_MEMBERSHIP_JOIN_HOLD released — the membership join proceeds", .{});
    }

    /// `SQUEEZEFS_TEST_MEMBERSHIP_FOLLOW_HOLD`: the follower parks, once,
    /// at the first round that finds the FIFO present, until a writer
    /// opens it — every follow-up duty waits, the beat renews on.
    fn holdFollowIfArmed(self: *JoinedHalf) void {
        const path = self.follow_hold orelse return;
        if (self.follow_held.load(.monotonic)) return;
        Io.Dir.cwd().access(self.plane.io, path, .{}) catch return;
        self.follow_held.store(true, .release);
        log.warn("cluster wire: SQUEEZEFS_TEST_MEMBERSHIP_FOLLOW_HOLD — the member's follow-up holds until a writer opens {s}", .{path});
        const f = Io.Dir.cwd().openFile(self.plane.io, path, .{}) catch |e| {
            log.warn("cluster wire: the follow-up hold could not open {s} ({t}); not holding", .{ path, e });
            return;
        };
        f.close(self.plane.io);
        log.warn("cluster wire: SQUEEZEFS_TEST_MEMBERSHIP_FOLLOW_HOLD released — the follow-up resumes", .{});
    }

    /// One census walk per renew interval (the renewal's own cadence; the
    /// pages ride the manager link on the follower, never a sweep's): the
    /// view the sweeps read for every other member's lease.
    fn pullCensusIfDue(self: *JoinedHalf) void {
        const renew_ms = self.member.words.renew_ms.load(.acquire);
        if (renew_ms == 0) return;
        const renew_ns = renew_ms * std.time.ns_per_ms;
        const now = clock.monotonicNs();
        if (!self.census.due(now, renew_ns)) return;
        var cursor: u64 = 0;
        var grace_open = false;
        while (true) {
            const rep = self.js.link.call(.{ .census = .{ .cursor = cursor, .limit = verbs.CENSUS_PAGE_MAX, .reserved = 0 } }) catch {
                self.census.abandon();
                return;
            };
            const pg = rep.census;
            grace_open = pg.head.grace_open != 0;
            var rows = pg.rows();
            // `state` passed the row screen at the decode (≤ 2).
            while (rows.next()) |row| self.census.stage(clientIdOf(row.head.id), @fromBackingInt(@intCast(row.head.state)), row.head.endpoint) catch {
                self.census.abandon();
                return;
            };
            if (pg.head.has_next == 0) break;
            cursor = pg.head.next;
        }
        self.departed.clearRetainingCapacity();
        // Out of memory naming the departures loses only the reader half
        // below; the holder's sweep judges by the verdict regardless.
        self.census.commit(grace_open, now, &self.departed) catch {};
        // The joiner's death fan-out: the census is the only word it gets
        // of an eviction, so the token holder sweeps against it at once —
        // a recall waiting on the dead reader completes now, not at the
        // pass's next expiry tick (11.25 s, past every caller's reply
        // bound while the pass holds a served step) — and every reader
        // plane bound to a departed member's listener drops its tokens.
        _ = self.plane.holder.sweepExpired(self.plane.io, clock.monotonicNs());
        for (self.departed.items) |d| self.plane.holderDeparted(d.endpoint);
    }

    fn selfLive(ctx: ?*anyopaque, _: u64) bool {
        const self: *JoinedHalf = @ptrCast(@alignCast(ctx.?));
        // Acquire pairs with the re-join's Release store of `js`.
        const js = @atomicLoad(*joined.JoinedSet, &self.js, .acquire);
        return !self.member.words.fenced.load(.acquire) and !js.park_gate.isExpired();
    }

    fn selfLease(self: *JoinedHalf) tokens.cache.SelfLease {
        return .{ .ctx = self, .live = &selfLive };
    }
};

/// The terminal poison of a joiner (`T_park_max` passed, `UnknownLease`
/// before `T_self` or at a reclaim): every volume latches FAILED — EIO
/// until remount, never a silent weaker posture — and the mount's move
/// epoch closes, so every op parked on a move-class refusal answers now
/// (`MetaSet.poison`).
const Poison = struct {
    set: *MetaSet,

    fn poison(ctx: ?*anyopaque, reason: []const u8) void {
        const self: *Poison = @ptrCast(@alignCast(ctx.?));
        self.set.poison();
        log.err("cluster wire: this joined mount is POISONED ({s}) — every volume latched FAILED (EIO until remount), every op parked on a slot move answered", .{reason});
    }

    fn sink(self: *Poison) membership.park_reclaim.PoisonSink {
        return .{ .ctx = self, .poison = &poison };
    }
};

/// The mount's half of a re-join in place (charter §5.5 "A live member
/// evicted …"; decision 0003 §BS), bound by `mount` once its planes stand.
pub const RejoinHost = struct {
    ctx: *anyopaque,
    /// The first thing the data plane or the filesystem holds un-landed —
    /// staged residents, write-side custody, a packed tenant in flight,
    /// parked refinements — written into the buffer; null = nothing.
    unlanded: *const fn (ctx: *anyopaque, buf: []u8) ?[]const u8,
    /// The successor incarnation is published: the mount's views of the
    /// evicted one dropped (the kernel's whole view, the read cache) and
    /// its per-volume registrations made for the successor's members.
    rebound: *const fn (ctx: *anyopaque) void,
    /// Mark every FUSE and interception op in flight now; `opsDrained`
    /// answers once each of them has answered (the retired incarnation's
    /// last readers).
    opsMark: *const fn (ctx: *anyopaque) void,
    opsDrained: *const fn (ctx: *anyopaque) bool,
    /// The successor's DATA namespaces' admission (decision 0003 §DJ): the
    /// death preempt removed this host's data registrations — re-registered
    /// through the rule under the successors' metadata registrations
    /// (`successors`, every member's: volume 0's and each other joined
    /// volume's, §DN) before anything can reach it. Null = re-admitted (or no
    /// data fence); else why not.
    readmitData: *const fn (ctx: *anyopaque, successors: []const *KvBackend, buf: []u8) ?[]const u8,
    /// A re-admission that answered null settled (decision 0003 §DN.9):
    /// `joined` once the member joined under the successors and they are
    /// published; not joined BEFORE they close — the data side re-points at
    /// the predecessor, never left on closed devices and freed backends.
    settleData: *const fn (ctx: *anyopaque, joined: bool) void,
};

/// A volume a joiner attaches online is admitted on its data namespace
/// before it takes placement (decision 0003 §DJ); false = refused.
pub const DataAdmit = struct {
    ctx: *anyopaque,
    admit: *const fn (ctx: *anyopaque, vol_tag: u64, path: []const u8) bool,
};

pub const WirePlane = struct {
    gpa: Allocator,
    io: Io,
    set: *MetaSet,
    posture: backend.Posture,
    svc: service.Service = .init,
    listener: *listener.Listener,
    advertised: endpoint.EndpointWire,
    endpoint_buf: [ENDPOINT_TEXT_MAX]u8 = undefined,
    endpoint_len: usize = 0,
    /// This mount's wire identity (volume 0's appender 0 on the manager;
    /// the joined region's on a joiner).
    identity: verbs.WireIdentity,
    mgr: ?*ManagerHalf,
    joined: ?*JoinedHalf,
    source: SetRecordSource,
    holder: tokens.table.Holder,
    oracle: LeaseOracle,
    peers: PeerLinks,
    pusher: tokens.divert.LinkPusher,
    binding: tokens.ConveyorBinding,
    hook: @import("../conveyor.zig").TokenHook,
    holder_svc: tokens.divert.HolderService,
    reader_svc: tokens.divert.ReaderService,
    resolver_ctx: LocalResolver,
    steps: xv.ops.StepService(MetaSet),
    /// The travelling guards' holder face (`XvGuards`/`XvRelease`) and the
    /// record-level ship's (`setattr/setxattr/removexattr/publish_layout`
    /// served under this holder's door, its kernel view invalidated).
    guards_svc: xv.guards.GuardsService,
    record_svc: xv.record_ship.RecordShipService(MetaSet),
    /// The striping's `SupplyStripeInos` served side (a creator mints
    /// stripe records in its slot on the directory's volume).
    supply_svc: xv.stripe.SupplyService(MetaSet),
    /// The data plane's publish face for shipped layout publishes
    /// (`bindServedPublish`; its address is what `record_svc` arms).
    served_publish: xv.record_ship.PublishFace = undefined,
    served_truncate: xv.record_ship.TruncateFace = undefined,
    served_write: xv.record_ship.WriteFace = undefined,
    served_merge: xv.record_ship.MergeFace = undefined,
    t_owner_ms: u64,
    /// This mount's read divert (charter §5.5 "Every writer is also a
    /// token client of the holders it writes to"): a slot another
    /// appender leases is read under a token or answers the typed EAGAIN
    /// — never off this mount's cache. Bound into the filesystem by
    /// `mount`; its kernel-invalidation half joins once the session is up.
    divert: tokens.Divert,
    /// Distributed quota plane (QSD on every writable mount; QMT also on Volume 0 manager).
    quota: *quota_service.QuotaPlane,
    /// `SQUEEZEFS_TEST_MEMBERSHIP_LEAVE_LOST`: the clean stop sends no
    /// membership leave (a leave lost on the wire: the home shard keeps
    /// the row for its successor's roster).
    leave_lost: bool = false,
    /// `SQUEEZEFS_TEST_ONLINE_ARM_HOLD`: the online arm parks on
    /// `unarmed_answered` (bounded by T_owner) before it arms.
    online_arm_hold: bool = false,
    /// `SQUEEZEFS_TEST_REJOIN_MEMBER_REFUSED`: a re-join in place's
    /// membership join under the successor is refused.
    rejoin_member_refused: bool = false,
    /// A data-plane verb named a volume the holder has not armed (the
    /// hold's token; `tick.wake` from the wire thread).
    unarmed_answered: std.atomic.Value(u32) = .init(0),
    sink: RecallSink,
    /// The data planes' arms (`bindDataPlanes`, after the listener): the
    /// holder's grant plane is published with a release store and read by
    /// the pre-registered grant verb handlers with an acquire load (the
    /// pair: `bindDataPlanes` store / `serveBlockGrant` load), so a verb
    /// arriving between the listener and the arm meets `not_holder`
    /// (`grantPlane`), never a torn handler; a joiner's writer plane is the
    /// cadence's and the stop's alone.
    holder_plane: std.atomic.Value(?*plane_arm.HolderPlane) = .init(null),
    writer_plane: ?*plane_arm.WriterPlane = null,
    /// The holder's page sink home (`kvda_home.zig`): volume 0's heap and
    /// ring for the KVDA pages and their deltas; the set's heap geometries
    /// the lease verbs' ref screen reads. Null on a joiner.
    kvda: ?*kvda_home.KvdaHome = null,
    heaps: []data_bitmap.HeapGeometry = &.{},
    /// The data volumes the renewal's declarations are screened by.
    decl_bounds: []screen_mod.DataVolumeBounds = &.{},
    /// The mount's half of a re-join in place (`bindRejoinHost`; Release
    /// there, Acquire on the beat that re-joins).
    rejoin_host: std.atomic.Value(?*const RejoinHost) = .init(null),
    /// The online attach's data admission (a joiner's; `bindDataFence`).
    data_admit: ?DataAdmit = null,

    /// Arm the plane (module doc); null when volume 0 carries no armed
    /// symmetric writer plane (e.g. a `-o ro` reader mount). The posture
    /// is volume 0's: its appender set makes this daemon the manager, its
    /// joined set a member.
    pub fn start(gpa: Allocator, io: Io, set: *MetaSet, env: *const std.process.Environ.Map, raw_cpus: u32, mem_budget_bytes: u64, xv_plane: *xv.set_bind.SetPlane, read_only: bool) StartError!?*WirePlane {
        const be0 = set.volumes[0];
        if (be0.sym == null and be0.joined == null) return null;
        const bind = listener.bindFromEnv(env) catch return error.MalformedBind;
        if (join_ladder.declarationRungs(.{ .symmetric_knob_on = true, .volume_stamped = true, .bits = &.{}, .mw_bind = bind })) |r| {
            join_ladder.noteRefusal(r);
            if (!read_only) return error.MembershipOff;
            return null;
        }
        const secret = if (be0.joined) |js| js.secret else readEnrollSecret(gpa, be0) catch |e| return e;
        const t_owner_ms = shard.tOwnerMsFromEnv(env);
        const identity: verbs.WireIdentity = if (be0.sym) |s| .{ .node_token = s.identity.node_token, .writer_id = s.identity.writer_id, .mount_slot = s.identity.mount_slot, .reserved = 0 } else be0.joined.?.wire_identity;

        const self = try gpa.create(WirePlane);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .set = set,
            .posture = if (be0.sym != null) .manager else .joined,
            .listener = undefined,
            .advertised = .none,
            .identity = identity,
            .mgr = null,
            .joined = null,
            .source = .{ .set = set },
            .holder = undefined,
            .oracle = .{ .plane = self },
            .peers = .{ .plane = self },
            .pusher = undefined,
            .binding = undefined,
            .hook = undefined,
            .holder_svc = undefined,
            .reader_svc = undefined,
            .resolver_ctx = .{ .plane = self },
            .steps = .{ .plane = xv_plane },
            .guards_svc = .{ .parked = &xv_plane.parked, .volume = 0 },
            .record_svc = .{ .plane = xv_plane },
            .supply_svc = .{ .plane = xv_plane },
            .t_owner_ms = t_owner_ms,
            .divert = undefined,
            .quota = undefined,
            .sink = .{},
        };
        errdefer self.peers.deinit();
        if (be0.sym != null) try self.startManagerHalf(t_owner_ms, identity) else try self.startJoinedHalfPre();
        errdefer self.stopHalf();
        // The holder-decided handover over the wire (charter §5.5): wired on
        // BOTH manager and joiner holders so every served step / record verb
        // feeds the slot's volume judge; offers travel immediately in the wire
        // reply and ride the renewal grant as the belt.
        self.steps.served_ship = .{ .ctx = self, .note = &servedShipFn };
        self.record_svc.served_ship = .{ .ctx = self, .note = &servedShipFn };
        const quota_block_size: u64 = readQuotaBlockSize(gpa, be0);
        const quota_appender_id: u32 = if (be0.joined) |js| js.appenderId() else 0;
        self.quota = try quota_service.QuotaPlane.create(
            gpa,
            io,
            quota_appender_id,
            quota_block_size,
            set.volumes.len,
            be0.sym != null,
            .{
                .ctx = self,
                .commitControl = if (be0.sym != null) &quotaCommitControlFn else null,
                .callManager = if (be0.joined != null) &quotaCallManagerFn else null,
                .callPeer = if (be0.sym != null) &quotaCallPeerFn else null,
            },
        );
        errdefer self.quota.destroy();
        if (be0.sym != null) {
            self.loadQuotaFromControl() catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.Io,
            };
            if (self.mgr) |m| {
                for (m.bindings) |b| b.quota_recovery = .{ .ctx = self, .recover = &quotaRecoverDeadFn };
            }
        }
        for (set.volumes, 0..) |be, vi| be.cv.armQuotaTracker(&self.quota.trackers[vi]);
        errdefer for (set.volumes) |be| be.cv.disarmQuotaTracker();
        // The parked guard scopes' sweep reads the owner's word on each
        // scope's client (the manager's roster; a joiner's census view);
        // the belt for a client it has no word on is the manager's
        // `T_owner` (a joiner learns the grant's).
        xv_plane.parked.bindLiveness(self.oracle.guardLiveness(), t_owner_ms * std.time.ns_per_ms);
        errdefer xv_plane.parked.bindLiveness(null, xv.guards.SCOPE_GRACE_NS);
        // The divert's self-lease: the manager IS its own membership owner
        // (never lapses); a joiner's is its member lease.
        const lease: tokens.cache.SelfLease = if (self.joined) |j| j.selfLease() else .always;
        self.divert = tokens.Divert.init(gpa, io, self.resolver_ctx.resolver(), clientIdOf(shard.writerMemberId(identity)), 0, self.sink.sink(), lease, tokens.cache.recordsBudgetBytes(mem_budget_bytes));
        self.divert.evict_after_serve = knobs.boolKnob("SQUEEZEFS_TEST_TOKEN_EVICT_AFTER_SERVE", env);
        self.leave_lost = knobs.boolKnob("SQUEEZEFS_TEST_MEMBERSHIP_LEAVE_LOST", env);
        self.online_arm_hold = knobs.boolKnob("SQUEEZEFS_TEST_ONLINE_ARM_HOLD", env);
        self.rejoin_member_refused = knobs.boolKnob("SQUEEZEFS_TEST_REJOIN_MEMBER_REFUSED", env);
        if (self.mgr) |m| m.owner.row_drop.store(knobs.boolKnob("SQUEEZEFS_TEST_MEMBER_ROW_DROP", env), .monotonic);
        if (self.joined) |j| {
            j.beat_hold = knobs.parseStr(env.get("SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD"));
            j.follow_hold = knobs.parseStr(env.get("SQUEEZEFS_TEST_MEMBERSHIP_FOLLOW_HOLD"));
            j.join_hold = knobs.parseStr(env.get("SQUEEZEFS_TEST_MEMBERSHIP_JOIN_HOLD"));
        }
        // The token holder over this daemon's trees; the pusher over the
        // peers' dialled links.
        const token_cap = tokens.table.tokenObjectsCap(tokens.cache.recordsBudgetBytes(mem_budget_bytes));
        self.holder = tokens.table.Holder.init(gpa, io, identity.writer_id, self.oracle.oracle(), token_cap, listener.deriveMaxConnections(raw_cpus, listener.raiseNofile())) catch return error.OutOfMemory;
        errdefer self.holder.deinit();
        // The owner's death sink, before the listener serves: the arm's
        // same-host proven-dead pages ship through it here, once (decision
        // 0004 §4.6) — recovered without waiting out the grace.
        if (self.mgr) |m| m.owner.bindDeathSink(m.death_fanout.sink());
        // The recall-hold FIFO is the daemon's seam (the contracts' seams
        // in `Seams` stay the in-process rigs').
        self.holder.seams.recall_hold_fifo = knobs.parseStr(env.get("SQUEEZEFS_TEST_TOKEN_RECALL_HOLD"));
        // The pushed frame names the holder by the word the readers key
        // their planes on: the holder's appender id on volume 0.
        self.pusher = .{ .volume = 0, .identity = if (be0.joined) |js| js.appenderId() else 0, .peers = self.peers.peers() };
        self.binding = .{ .io = io, .holder = &self.holder, .pusher = self.pusher.pusher() };
        self.hook = self.binding.hook();
        self.holder_svc = .{ .io = io, .holder = &self.holder, .source = self.source.source(), .resolver = self.resolver_ctx.resolver(), .custody = null };
        self.reader_svc = .{ .io = io, .divert = &self.divert };
        // The ONE service, every family registered, then the listener.
        if (self.mgr) |m| {
            m.managers.register(&self.svc);
            m.owner_svc.register(&self.svc);
            m.ledger_handlers.register(&self.svc);
            m.rename_svc.register(&self.svc);
            self.svc.register(.resolve_set_config, .{ .ctx = self, .serve = &serveResolveSetConfig });
        }
        self.holder_svc.register(&self.svc);
        self.reader_svc.register(&self.svc);
        self.steps.register(&self.svc);
        self.guards_svc.register(&self.svc);
        self.record_svc.register(&self.svc);
        self.supply_svc.register(&self.svc);
        // The data planes' grant verbs: registered now, armed by
        // `bindDataPlanes` once the data plane is open.
        self.svc.register(.block_grant, .{ .ctx = self, .serve = &serveBlockGrant });
        self.svc.register(.return_blocks, .{ .ctx = self, .serve = &serveReturnBlocks });
        self.svc.register(.share_blocks, .{ .ctx = self, .serve = &serveShareBlocks });
        self.svc.register(.free_blocks, .{ .ctx = self, .serve = &serveFreeBlocks });
        self.quota.register(&self.svc);
        self.listener = listener.Listener.start(gpa, io, bind, &self.svc, secret, .{ .env = env, .raw_cpus = raw_cpus, .nofile = listener.raiseNofile() }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BindOff => unreachable,
            else => {
                log.err("cluster wire: the listener could not start ({s})", .{@errorName(e)});
                return error.ListenerRefused;
            },
        };
        errdefer self.listener.stop();
        self.advertised = self.listener.advertised;
        var w: Io.Writer = .fixed(&self.endpoint_buf);
        self.advertised.format(&w) catch {};
        self.endpoint_len = w.buffered().len;
        stats.wire_listener_up.set(1);
        // The endpoint published: the manager into its RAM table + the
        // durable record per managed volume; a joiner to the manager's
        // table over the wire, then its membership join with it.
        if (self.mgr != null) try self.publishEndpoints() else try self.startJoinedHalfPost();
        self.quota.pullConfigAndAdopt();
        // The recall hook on every volume's pass (kept for a successor
        // incarnation).
        set.armTokens(&self.hook);
        if (self.mgr) |m| {
            log.info("cluster wire: manager of {d} volume(s) listening at {s}; membership owner term {d} (T_owner {d} ms, grace {s})", .{ m.faces.len, self.endpointText(), m.owner.term, t_owner_ms, if (m.owner.graceOpenForReassert(nowMs())) "open" else "closed" });
        } else {
            log.info("cluster wire: JOINED mount listening at {s} (appender {d} of {d} volume(s)); member of the home shard at {f}, renew every {d} ms, T_self {d} ms", .{ self.endpointText(), be0.joined.?.appenderId(), set.volumes.len, be0.joined.?.managerEndpoint(), self.joined.?.member.clocks.?.renew_ms, self.joined.?.member.clocks.?.t_self_ms });
        }
        return self;
    }

    fn startManagerHalf(self: *WirePlane, t_owner_ms: u64, identity: verbs.WireIdentity) StartError!void {
        const gpa = self.gpa;
        const set = self.set;
        const sym0 = set.volumes[0].sym.?;
        const m = try gpa.create(ManagerHalf);
        errdefer gpa.destroy(m);
        const faces = try gpa.alloc(join_ladder.ManagerHandlers, set.volumes.len);
        errdefer gpa.free(faces);
        var n_faces: usize = 0;
        for (set.volumes, 0..) |be, v| {
            const s = be.sym orelse continue;
            faces[n_faces] = .{ .mgr = &s.manager, .table = &s.handlers, .set_width = @intCast(set.volumes.len), .volume = @intCast(v) };
            n_faces += 1;
        }
        // The owner derives with RTT 0 (no member to measure yet) and the
        // checkpoint landing ceiling as the revalidation cadence.
        const clocks = shard.LeaseClocks.derive(t_owner_ms, 0, shard.CHECKPOINT_LANDING_CEILING_MS) catch return error.UnsafeClocks;
        m.* = .{
            .faces = faces[0..n_faces],
            .managers = .{ .faces = faces[0..n_faces] },
            .owner = undefined,
            .owner_svc = undefined,
            .rows = .{ .plane = self },
            .ledger_store = .{ .plane = self },
            .ledger = undefined,
            .ledger_handlers = undefined,
            .projection = undefined,
            .bindings = &.{},
            .hooks = &.{},
            .adoption = .{ .plane = self.steps.plane },
            .rename_store = .{ .plane = self },
            .rename_lease = undefined,
            .rename_svc = undefined,
            .death_fanout = undefined,
        };
        self.mgr = m;
        // The owner shard at the manager's term, the merged set (the
        // predecessor's rows ∪ the Live pages) as the grace window's
        // expectation; the same-host proven-dead pages shipped once the
        // death sink is bound.
        var expected: std.ArrayList(shard.Expected) = .empty;
        defer expected.deinit(gpa);
        var pre_dead: std.ArrayList(shard.Expected) = .empty;
        defer pre_dead.deinit(gpa);
        self.priorRoster(&expected, &pre_dead) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Io,
        };
        const term = sym0.manager.term;
        m.owner = shard.Owner.arm(gpa, self.io, clocks, 0, term, term -| 1, expected.items, pre_dead.items, nowMs()) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // `term ≤ prior` cannot happen: prior is `term − 1` by construction.
            error.StaleTerm => unreachable,
        };
        errdefer m.owner.deinit();
        m.owner.bindRows(m.rows.store());
        m.ledger = death_ledger.Ledger.init(gpa, m.ledger_store.store(), @intCast(set.volumes.len), identity, t_owner_ms);
        errdefer m.ledger.deinit();
        // Bound in `start` once the token holder exists: the fan-out's
        // first act is the holder's sweep.
        m.death_fanout = .{ .plane = self, .ledger = m.ledger.deathSink() };
        m.owner_svc = .{ .owner = &m.owner, .now = &nowMsFn, .generation = .{ .ctx = null, .read = &configGenerationFn } };
        m.ledger_handlers = .{ .ledger = &m.ledger, .census = &m.owner, .now = &nowMsFn, .is_vol0_manager = &isVol0ManagerFn, .now_ctx = self };
        // The recovery driver bound over every managed volume: the poll's
        // hooks (`releaseRecovered` → `recoverDead` → `regionPending`) and
        // the set-level roll-forward of the recovered slots' open intents.
        const bindings = try gpa.alloc(*volume_bind.VolumeBinding, n_faces);
        errdefer gpa.free(bindings);
        const hooks = try gpa.alloc(death_ledger.VolumeHook, n_faces);
        errdefer gpa.free(hooks);
        var n_bound: usize = 0;
        errdefer for (bindings[0..n_bound]) |b| b.destroy();
        for (set.volumes) |be| {
            if (be.sym == null) continue;
            bindings[n_bound] = try volume_bind.VolumeBinding.create(gpa, be, &m.ledger, &m.owner, clocks.skew_max_ms, clocks.renew_ms);
            hooks[n_bound] = bindings[n_bound].hook();
            n_bound += 1;
        }
        m.bindings = bindings;
        m.hooks = hooks;
        m.projection = .{ .ledger = &m.ledger, .volumes = hooks[0..n_bound], .vol_tags = &.{}, .adoption = m.adoption.seam() };
        for (m.faces) |*face| face.join_retire = .{ .ctx = self, .retire = &retireJoinerFn };
        m.rename_lease = .{ .io = self.io, .store = m.rename_store.store(), .term = term, .own_id = sym0.region0().appenderId() };
        m.rename_svc = .{ .lease = &m.rename_lease };
        for (set.volumes) |be| {
            if (be.sym == null) continue;
            be.slots.verbs.offer_push = .{ .ctx = self, .push = &offerPushFn };
        }
        // Every managed volume's lapse grace ends once each live member's
        // host key in this census is registered again (decision 0003 §DL).
        for (set.volumes) |be| if (be.guard) |g| g.bindCensus(.{ .ctx = &m.owner, .keys = &censusKeysFn, .succession = &successionCensusFn });
    }

    /// The census's writer keys (the metadata guards' lapse grace).
    fn censusKeysFn(ctx: *anyopaque, gpa: Allocator) error{ Incomplete, OutOfMemory }![]u64 {
        const owner: *shard.Owner = @ptrCast(@alignCast(ctx));
        return owner.writerKeys(gpa, nowMs());
    }

    fn successionCensusFn(ctx: *anyopaque, gpa: Allocator) error{OutOfMemory}!guard_gate.Guard.SuccessionView {
        const owner: *shard.Owner = @ptrCast(@alignCast(ctx));
        const v = try owner.successionCensus(gpa, nowMs());
        return switch (v) {
            .none => .none,
            .pending => .pending,
            .complete => |c| .{ .complete = .{ .keys = c.keys, .early = c.early } },
        };
    }

    /// A served ship by `peer` on `slot`: resolved through `volumeOfSlot(slot)`
    /// (every volume in a multi-MDT set, never hardcoded to volume 0). On the
    /// manager, the peer's appender id is looked up authoritatively from its
    /// Live directory page; on a joiner, `requester_hint` carries the peer's
    /// appender id on `slot`'s volume. Answers this holder's appender id when
    /// an offer stands for the requester so the wire reply carries the fast
    /// offer hint immediately.
    fn servedShipFn(ctx: *anyopaque, slot: u16, peer: verbs.WireIdentity, requester_hint: ?u32, wall_ns: u64) ?u32 {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const be = self.set.volumeOfSlot(slot);
        const requester: u32 = if (be.sym) |s|
            (s.manager.appenderOfIdentity(.{ .node_token = peer.node_token, .mount_slot = peer.mount_slot }) orelse return null)
        else if (be.joined != null)
            (requester_hint orelse return null)
        else
            return null;
        return be.slots.noteWireShip(slot, requester, wall_ns);
    }

    /// Fast offer hint piggybacked on a `StepOutcome` / `RecordShipReply`:
    /// queue onto the joiner's follower and wake it immediately. (On the
    /// manager, `ReleaseSlot` clears the cache and adopts the unleased tree,
    /// so the manager's next op auto-acquires the reserved slot locally.)
    fn onOfferHint(self: *WirePlane, slot: u16, holder: u32) void {
        if (self.joined) |j| j.pushOffer(slot, holder);
    }

    /// `offerSlot`'s push: the offer to appender `to` of the volume whose
    /// plane made it, carried on `to`'s member's next renewal grant.
    fn offerPushFn(ctx: *anyopaque, to: slots_lt.AppenderId, slot: u16, holder: slots_lt.AppenderId) void {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const m = self.mgr orelse return;
        const be = self.set.volumeOfSlot(slot);
        const s = be.sym orelse return;
        // A writer's member id IS its peer id (node, mount slot).
        const identity = s.manager.identityOfAppender(to) orelse return;
        const wire_id: verbs.WireIdentity = .{ .node_token = identity.node_token, .writer_id = 0, .mount_slot = identity.mount_slot, .reserved = 0 };
        m.owner.pushOffer(shard.writerMemberId(wire_id), slot, holder) catch return;
        slots_handover.stats.slot_offers_pushed.inc();
    }

    /// The joined half before the listener: the member's words (its
    /// endpoint is the listener's, learnt after it is up).
    fn startJoinedHalfPre(self: *WirePlane) StartError!void {
        const gpa = self.gpa;
        const js = self.set.volumes[0].joined.?;
        const j = try gpa.create(JoinedHalf);
        errdefer gpa.destroy(j);
        const local = @import("../guard/proc.zig").localIdentity();
        // The declaration frame: the renewal's class cap (one `WindowDecl`
        // per data volume, its runs the window's and the in-flight
        // registrations').
        const decl_buf = try gpa.alloc(u8, frame.CONTROL_CAP);
        errdefer gpa.free(decl_buf);
        j.* = .{
            .plane = self,
            .js = js,
            .member = undefined,
            .poison = .{ .set = self.set },
            .decl_buf = decl_buf,
            .census = membership.census_view.CensusView.init(gpa, self.io),
        };
        for (self.set.volumes) |be| {
            if (be.joined == null) continue;
            be.slots.joiner_offer = .{ .ctx = j, .push = &JoinedHalf.pushHandoverFn };
        }
        j.member = .{
            .gpa = gpa,
            .id = shard.writerMemberId(js.wire_identity),
            .role = .writer,
            .link = js.link.link(),
            .pid = @intCast(linux.getpid()),
            .boot = local.boot_id,
            .endpoint = .none,
            // The host's registration key (0 without a device fence): the
            // death preempt's victim word.
            .pr_key = js.prKey(),
            .mount = js.mountpoint,
            .gate = &js.park_gate,
            .poison = j.poison.sink(),
            .carriage = j.carriageSink(),
            // A live member its home shard evicts re-joins in place when it
            // holds nothing un-landed (decision 0003 §BS).
            .rejoin_armed = true,
        };
        self.joined = j;
    }

    /// The joined half after the listener: the endpoint to the manager's
    /// RAM table (every volume's), the membership join with the endpoint
    /// (the holder's pusher reaches this listener through it), the park
    /// gate's clocks from the grant, the heartbeat thread.
    fn startJoinedHalfPost(self: *WirePlane) StartError!void {
        const j = self.joined.?;
        if (!self.publishToManager()) return error.Io;
        j.member.endpoint = self.advertised;
        j.holdJoinIfArmed();
        const now = nowMs();
        switch (j.member.join(now, null)) {
            .granted => {},
            .grace_refused => {
                log.err("cluster wire: the home shard refused the membership join — its grace window stands (MembershipPending; retry the mount)", .{});
                return error.Io;
            },
            .collision => {
                log.err("cluster wire: the home shard answered Busy to the membership join — a member with this identity stands (another mount at this mount point?)", .{});
                return error.Io;
            },
            .unknown_lease, .failed => {
                log.err("cluster wire: the membership join failed", .{});
                return error.Io;
            },
        }
        const clocks = j.member.clocks.?;
        for (self.set.volumes) |be| if (be.joined) |js| js.grant_term.store(j.member.term, .release);
        // `T_park_max = failover_bound + grace` at the grant's `T_owner`.
        j.js.park_gate.t_park_max_ms = membership.park_reclaim.tParkMaxMs(@import("extent_grant.zig").failoverBoundMs(0, 0), clocks.grace_ms);
        // The committers judge `T_self` at the pre-admission gate from here
        // on (the first grant's deadline learnt): the beat below may stall
        // in a wire call, the member's custody may not outlive its clock.
        j.js.park_gate.bindSelfFence(j.member.selfFenceSeam());
        j.census.setRenewInterval(clocks.renew_ms * std.time.ns_per_ms);
        // The parked guard scopes' grace belt is the grant's `T_owner`.
        self.steps.plane.parked.bindLiveness(self.oracle.guardLiveness(), clocks.t_owner_ms * std.time.ns_per_ms);
        j.beat = std.Thread.spawn(.{}, JoinedHalf.run, .{j}) catch return error.OutOfMemory;
        j.follower = std.Thread.spawn(.{}, JoinedHalf.follow, .{j}) catch {
            j.stop.store(true, .release);
            j.beat.join();
            return error.OutOfMemory;
        };
    }

    /// Bind the mount's half of a re-join in place (`RejoinHost`; the host
    /// outlives the plane). Without one an eviction is the fail-stop.
    pub fn bindRejoinHost(self: *WirePlane, host: ?*const RejoinHost) void {
        // Release pairs with the beat's Acquire loads in `rejoinInPlace`.
        self.rejoin_host.store(host, .release);
    }

    /// The DATA namespaces' fence (decision 0003 §DJ), bound by the mount
    /// once its admission ran and before the membership cadence's first
    /// tick: every managed volume's recovery fences a dead host on the data
    /// namespaces before its region is released; a joiner's online attach is
    /// admitted there first.
    pub fn bindDataFence(self: *WirePlane, fence: membership.recovery.DataFence, admit: DataAdmit) void {
        if (self.mgr) |m| for (m.bindings) |b| {
            b.driver.mount.data_fence = fence;
        };
        self.data_admit = admit;
    }

    /// THE RE-JOIN IN PLACE (charter §5.5 "A live member evicted …";
    /// decision 0003 §BS), on the beat that met the home shard's
    /// `UnknownLease`. The follower ends first (it reads the incarnation's
    /// words). Then: (1) the writer's block-grant windows forgotten (the
    /// holder revoked them: nothing more is minted from them) and every
    /// member's incarnation RETIRED (`JoinedSet.retireIncarnation`: no
    /// admission, the drain, no write past it); (2) THE ELIGIBILITY — the
    /// evicted incarnation holds nothing un-landed (`judgeUnlanded`); (3)
    /// the successor incarnations joined through the mount's own door
    /// (`MetaSet.openSuccessors`); (4) every token of the evicted
    /// incarnation dropped and the successors published
    /// (`MetaSet.publishSuccessors`); (5) the member joined afresh under
    /// the successor (a new membership epoch, the listener re-published to
    /// the manager under the successor's appender id); (6) the mount's
    /// views dropped and the move epoch bumped — every op parked on a
    /// move-class refusal (the retired incarnation's `Deferred`) re-issues
    /// on the successor. A refusal at any step is the fail-stop as before
    /// the re-join existed: the park's expiry, the poison. True = re-joined
    /// (the beat goes on).
    fn rejoinInPlace(self: *WirePlane, j: *JoinedHalf) bool {
        const t0 = clock.monotonicNs();
        const old_appender = j.js.appenderId();
        log.warn("cluster wire: the home shard answered UnknownLease — it evicted this LIVE member (appender {d}, epoch {d}); retiring the incarnation and judging what it holds un-landed (decision 0003 §BS)", .{ old_appender, j.member.epoch });
        j.follow_stop.store(true, .release);
        j.wakeFollow();
        if (j.follower) |t| t.join();
        j.follower = null;
        var why_buf: [256]u8 = undefined;
        if (self.judgeUnlanded(&why_buf)) |why| return self.refuseRejoin(j, why);
        const fresh = self.set.openSuccessors() catch |e| {
            const why = std.fmt.bufPrint(&why_buf, "the successor's join failed ({t})", .{e}) catch "the successor's join failed";
            return self.refuseRejoin(j, why);
        };
        // The data namespaces again, before anything reaches the successor
        // (decision 0003 §DJ): the death preempt removed this host there.
        // The host that re-admitted settles it (§DN.9): it stays valid until
        // the wire stops (the mount unbinds it first, its fence goes last).
        const readmitted = self.rejoin_host.load(.acquire);
        if (readmitted) |h| if (h.readmitData(h.ctx, fresh, &why_buf)) |why| {
            for (fresh) |be| be.close();
            self.gpa.free(fresh);
            return self.refuseRejoin(j, why);
        };
        // The member joins under the successor BEFORE anything can reach
        // it: a refusal closes the unpublished successors — each the clean
        // leave of a fresh join (its rotor released, its page Free,
        // `LeaveAppender`) — and poisons the mount over the retired
        // predecessor, so a refused re-join leaves no region the manager
        // would have to recover.
        const pred_js = j.js;
        const js = fresh[0].joined.?;
        pointMember(j, js);
        const joined_member = if (self.rejoin_member_refused) seam: {
            log.warn("cluster wire: SQUEEZEFS_TEST_REJOIN_MEMBER_REFUSED — the successor's membership join is refused", .{});
            break :seam false;
        } else self.publishEndpointOn(fresh) and self.joinMember(j, t0);
        if (!joined_member) {
            pointMember(j, pred_js);
            // The data fence back on the predecessor BEFORE the successors
            // close (§DN.9): it re-pointed at their devices and backends.
            if (readmitted) |h| h.settleData(h.ctx, false);
            for (fresh) |be| be.close();
            self.gpa.free(fresh);
            return self.refuseRejoin(j, "the successor's membership join was refused (the successor left cleanly, never published)");
        }
        // The evicted incarnation's tokens are void at every holder (the
        // death fan-out swept them), and every grant this holder issued
        // was over its slots: neither is served from here on.
        const planes = self.divert.dropAll(self.io);
        const grants = self.holder.dropAll(self.io);
        self.set.publishSuccessors(fresh) catch {
            if (readmitted) |h| h.settleData(h.ctx, false);
            for (fresh) |be| be.close();
            self.gpa.free(fresh);
            return self.refuseRejoin(j, "out of memory publishing the successor incarnation");
        };
        // Published: the successors stay open until the unmount — the data
        // fence lets the predecessor's clients go.
        if (readmitted) |h| h.settleData(h.ctx, true);
        self.pusher.identity = js.appenderId();
        self.steps.plane.rebindOwner(js.appenderId());
        for (self.set.volumes, 0..) |be, vi| {
            if (vi < self.quota.trackers.len) be.cv.armQuotaTracker(&self.quota.trackers[vi]);
            if (be.joined != null) be.slots.joiner_offer = .{ .ctx = j, .push = &JoinedHalf.pushHandoverFn };
        }
        self.quota.onRejoin(js.appenderId());
        const host = self.rejoin_host.load(.acquire);
        if (host) |h| h.rebound(h.ctx);
        // The posture word is the successor gate's (running).
        membership.park_reclaim.stats.appender_parked.set(@backingInt(membership.park_reclaim.Word.running));
        _ = j.rejoins_in_place.fetchAdd(1, .monotonic);
        stats.wire_rejoins_in_place.inc();
        if (self.set.bound_moves) |m| m.bump();
        // The retired incarnations' node caches go once every op in flight
        // now has answered (the beat polls `releaseRetiredIfDrained`).
        if (host) |h| h.opsMark(h.ctx);
        j.retired_caches_owed = true;
        j.follow_stop.store(false, .release);
        j.follower = std.Thread.spawn(.{}, JoinedHalf.follow, .{j}) catch return self.refuseRejoin(j, "the follower thread could not be re-spawned");
        log.info("cluster wire: RE-JOINED IN PLACE as appender {d} (was {d}), member epoch {d} at {f} in {d} ms — nothing was un-landed; {d} token plane(s) and {d} holder grant(s) dropped, the mount's views dropped, every parked op re-issued on the successor incarnation", .{ js.appenderId(), old_appender, j.member.epoch, js.managerEndpoint(), (clock.monotonicNs() - t0) / std.time.ns_per_ms, planes, grants });
        return true;
    }

    /// The member's words over incarnation `js`. Release on `js`
    /// pairs with `selfLive`'s Acquire load.
    fn pointMember(j: *JoinedHalf, js: *joined.JoinedSet) void {
        @atomicStore(*joined.JoinedSet, &j.js, js, .release);
        j.member.link = js.link.link();
        j.member.gate = &js.park_gate;
        j.member.mount = js.mountpoint;
        j.member.epoch = 0;
    }

    /// The retired incarnations' node caches released once every FUSE and
    /// interception op in flight at the publication has answered (decision
    /// 0003 BS.12): a reader of a retired incarnation is an op that loaded
    /// it before the pointer store; the nodes such a reader still holds
    /// die at its last release (the node refcount), so the discard never
    /// frees under it.
    fn releaseRetiredIfDrained(self: *WirePlane, j: *JoinedHalf) void {
        if (!j.retired_caches_owed) return;
        if (self.rejoin_host.load(.acquire)) |h| if (!h.opsDrained(h.ctx)) return;
        j.retired_caches_owed = false;
        const bytes = self.set.releaseRetiredCaches();
        log.info("cluster wire: the retired incarnation's node cache released ({d} B) — every op in flight at the re-join has answered", .{bytes});
    }

    /// The manager session of the LIVE incarnation (volume 0's joined set
    /// as `volumes` names it at every call; Acquire pairs with
    /// `MetaSet.publishSuccessors`' Release store): the writer plane's
    /// grant verbs and the job node's fleet worker call through it, so a
    /// re-join in place re-binds them with the rest (decision 0003 §BS).
    pub fn liveManagerCall(ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const be0 = @atomicLoad(*KvBackend, &self.set.volumes[0], .acquire);
        const js = be0.joined orelse return error.NotManager;
        return js.link.call(req);
    }

    /// THE ELIGIBILITY (decision 0003 §BS), judged after the retirement:
    /// the first thing the evicted incarnation holds that its home shard's
    /// recovery could not have landed, or null.
    ///   - a window admitted before the eviction still in flight past one
    ///     landing ceiling, or a reservation open (acked, never landed);
    ///   - a ring head past the head the successor's recovery read (its
    ///     page `Recovered{ledger_tail_seq}`): entries landed after the
    ///     scan, which no one replays — or no recovery within `T_park_max`;
    ///   - a cross-owner intent open (the op that opened it would re-issue
    ///     against a successor while the recovery rolls it forward);
    ///   - a data block minted and not yet published, or released and not
    ///     yet freed (the writer's in-flight registry);
    ///   - the mount's words (`RejoinHost.unlanded`): staged residents,
    ///     write-side custody, a packed tenant in flight, parked
    ///     refinements.
    fn judgeUnlanded(self: *WirePlane, buf: []u8) ?[]const u8 {
        if (self.writer_plane) |w| _ = w.forgetWindows();
        var heads: [route_table.MAX_VOLUMES]u64 = undefined;
        for (self.set.volumes, 0..) |be, i| {
            const r = be.joined.?.retireIncarnation();
            if (!r.drained) return std.fmt.bufPrint(buf, "volume {d}: a window admitted before the eviction did not land within one landing ceiling", .{i}) catch "a window did not land";
            if (r.open != 0) return std.fmt.bufPrint(buf, "volume {d}: {d} reservation(s) open on the ring (acked, never landed)", .{ i, r.open }) catch "a reservation open";
            heads[i] = r.head;
        }
        const deadline = clock.monotonicNs() + self.joined.?.js.park_gate.t_park_max_ms * std.time.ns_per_ms;
        for (self.set.volumes, 0..) |be, i| {
            switch (be.joined.?.awaitRecovered(deadline)) {
                .recovered => |rec| if (rec.head != heads[i]) return std.fmt.bufPrint(buf, "volume {d}: the ring's head {d} is past the head {d} the successor's recovery read — entries landed after its scan, which no one replays", .{ i, heads[i], rec.head }) catch "the ring landed past the recovery",
                .pending => |st| return std.fmt.bufPrint(buf, "volume {d}: the region was not recovered within T_park_max (its page {t})", .{ i, st }) catch "the region was not recovered",
                .foreign => return std.fmt.bufPrint(buf, "volume {d}: the appender's page names another identity", .{i}) catch "the page is not ours",
                .unreadable => return std.fmt.bufPrint(buf, "volume {d}: the appender's page could not be read", .{i}) catch "the page is unreadable",
            }
        }
        const open = xv.intent.stats.xv_cross_owner_intents_open.load();
        if (open != 0) return std.fmt.bufPrint(buf, "{d} cross-owner intent(s) open", .{open}) catch "a cross-owner intent open";
        if (self.writer_plane) |w| if (w.holdsInflight()) return "a data block minted and not yet published (or released and not yet freed)";
        const h = self.rejoin_host.load(.acquire) orelse return "no re-join host is bound (the mount's data words cannot be judged)";
        return h.unlanded(h.ctx, buf);
    }

    /// The fail-stop as before the re-join existed: the park's expiry off
    /// the retired (or parked) word — the poison.
    fn refuseRejoin(_: *WirePlane, j: *JoinedHalf, why: []const u8) bool {
        log.err("cluster wire: this joined mount cannot re-join in place — {s}; the fail-stop", .{why});
        // retireIncarnation already failStop'd silently. noteFence logs
        // only on the first latch, so emit the fence-class witness F4/F9
        // await when the volume is already FAILED.
        if (!j.js.be.lane.latch.noteFence("the re-join in place")) {
            log.err("journal: reservation-conflict errno at the re-join in place — this holder's writes are fenced at the device (usurped or paused-then-preempted); latching the volume FAILED at once; mutations answer EIO until remount (single-writer guard)", .{});
        }
        _ = j.member.words.fence();
        shard.stats.membership_self_fenced.set(1);
        const reason = "the home shard evicted this member and it could not re-join in place";
        if (!j.js.park_gate.expireNow(j.poison.sink(), reason)) Poison.poison(&j.poison, reason);
        return false;
    }

    /// The successor's membership join (the mount's own: the listener's
    /// endpoint, no prior epoch), retried while the owner refuses it for
    /// now, bounded by the park's `T_park_max`; then the gate's clocks and
    /// the committers' `T_self` from its grant.
    fn joinMember(self: *WirePlane, j: *JoinedHalf, t0: u64) bool {
        const deadline = t0 + j.js.park_gate.t_park_max_ms * std.time.ns_per_ms;
        j.member.endpoint = self.advertised;
        while (true) {
            switch (j.member.join(nowMs(), null)) {
                .granted => break,
                // Every refusal but a collision is the owner's for now (its
                // grace window, its reap, a lost reply): retried to the bound.
                .grace_refused, .failed, .unknown_lease => if (clock.monotonicNs() < deadline) {
                    JoinedHalf.sleepTick();
                    continue;
                },
                .collision => {},
            }
            return false;
        }
        const clocks = j.member.clocks.?;
        j.js.grant_term.store(j.member.term, .release);
        j.js.park_gate.t_park_max_ms = membership.park_reclaim.tParkMaxMs(@import("extent_grant.zig").failoverBoundMs(0, 0), clocks.grace_ms);
        j.js.park_gate.bindSelfFence(j.member.selfFenceSeam());
        j.census.setRenewInterval(clocks.renew_ms * std.time.ns_per_ms);
        j.granted_generation.store(j.member.config_generation, .monotonic);
        _ = j.grants.fetchAdd(1, .release);
        return true;
    }

    /// A joiner's listener into the manager's RAM endpoint table (every
    /// joined volume's); false when any publication failed (logged).
    fn publishToManager(self: *WirePlane) bool {
        return self.publishEndpointOn(self.set.volumes);
    }

    /// `publishToManager` over the incarnations `bes` (a re-join's
    /// successors before their publication).
    fn publishEndpointOn(self: *WirePlane, bes: []const *KvBackend) bool {
        var ok = true;
        for (bes) |be| {
            const js = be.joined orelse continue;
            _ = js.publishEndpoint(self.advertised) catch |e| {
                log.err("cluster wire: PublishEndpoint to the manager failed ({s})", .{@errorName(e)});
                ok = false;
                continue;
            };
            stats.wire_endpoint_publications.inc();
        }
        return ok;
    }

    fn stopHalf(self: *WirePlane) void {
        if (self.mgr) |m| {
            // No guard's lapse beat reads the owner past here.
            for (self.set.volumes) |be| if (be.guard) |g| g.bindCensus(null);
            for (m.bindings) |b| b.destroy();
            self.gpa.free(m.bindings);
            self.gpa.free(m.hooks);
            m.ledger.deinit();
            m.owner.deinit();
            self.gpa.free(m.faces.ptr[0..self.set.volumes.len]);
            self.gpa.destroy(m);
            self.mgr = null;
        }
        if (self.joined) |j| {
            j.census.deinit();
            j.departed.deinit(self.gpa);
            self.gpa.free(j.decl_buf);
            self.gpa.destroy(j);
            self.joined = null;
        }
    }

    pub fn stop(self: *WirePlane) void {
        self.set.armTokens(null);
        // Flush committed kind-10 quota deltas and return unused local grants
        // while the manager link and peer connections are still live.
        self.quota.flushAndReturnAll();
        for (self.set.volumes) |be| be.cv.disarmQuotaTracker();
        // A joiner's pending shipped frees reach the holder while its link
        // and membership stand; then its clean leave of the shard FIRST
        // (the manager's owner deletes the member row; a leave over a park
        // is refused — the crash shape, the ledger's to judge). The beat and
        // the follower are joined BEFORE the writer plane goes: every tick
        // declares that plane's windows (`declareWindows` on a destroyed
        // plane was the joiner's SIGSEGV at umount), the follower's
        // set-config learn reads it; the membership stands until the
        // leave — a few wire calls without a renewal sit far inside T_self.
        if (self.joined) |j| {
            for (self.set.volumes) |be| be.slots.joiner_offer = null;
            j.stop.store(true, .release);
            j.wakeFollow();
            j.beat.join();
            if (j.follower) |t| t.join();
            j.follower = null;
            j.windows.store(null, .release);
        }
        if (self.writer_plane) |w| {
            w.destroy();
            self.writer_plane = null;
        }
        if (self.joined) |j| {
            if (self.leave_lost) {
                log.warn("cluster wire: SQUEEZEFS_TEST_MEMBERSHIP_LEAVE_LOST — the membership leave is not sent (the home shard keeps this member's row)", .{});
            } else j.member.leave() catch log.err("cluster wire: the membership leave was refused over a standing park or past the poison — the home shard records this mount's death", .{});
        }
        // The beat that would clear a held window is already joined.
        // `Listener.stop` joins a serve blocked in that window
        // (`Conveyor.commit` → `awaitPast`), and `shutdown` — the
        // terminate that wakes it — sits behind the join.
        if (self.joined) |j| {
            if (j.js.resolution.snapshot().state == .pending) j.js.resolution.terminate();
        }
        self.listener.stop();
        self.quota.unregister(&self.svc);
        self.quota.destroy();
        stats.wire_listener_up.set(0);
        stats.wire_listener_connections.set(0);
        self.divert.deinit();
        self.holder.deinit();
        self.peers.deinit();
        // The holder's grant plane after the listener (no verb in flight)
        // and before the manager half (its control store releases the
        // leases).
        if (self.holder_plane.swap(null, .acq_rel)) |hp| {
            // The page sink leaves the cycle before the plane it writes
            // through goes; the leases released after (their records
            // name the pages until then).
            self.set.volumes[0].installKvdaSink(null);
            self.releaseAllocLeases(hp);
            hp.destroy();
        }
        if (self.kvda) |k| self.gpa.destroy(k);
        self.gpa.free(self.heaps);
        self.gpa.free(self.decl_bounds);
        // The sweep's word goes before the oracle it reads.
        self.steps.plane.parked.bindLiveness(null, xv.guards.SCOPE_GRACE_NS);
        self.stopHalf();
        self.gpa.destroy(self);
    }

    // ---- the set config across the fleet ----

    /// The owner's grant carries this daemon's `set_config` generation
    /// (`lifecycle_stats.volume_config_generation`: set at the mount's read
    /// and published at every lifecycle op's step 7).
    fn configGenerationFn(_: ?*anyopaque) u64 {
        return lifecycle_stats.volume_config_generation.load();
    }

    /// `ResolveSetConfig` (the manager's face): volume 0's `set_config`
    /// record as this manager reads it off tree 0 — a joiner's pull at the
    /// generation bump its renewal grant carried. The bytes travel in the
    /// reply scratch (the record's own total codec decodes them there). A
    /// record AHEAD of the published word (a lifecycle op between its
    /// commit and its runtime act) is not served: `Deferred`, the joiner
    /// pulls again at its next renewal (decision 0003 §AI.3).
    fn serveResolveSetConfig(ctx: *anyopaque, req: *const service.Request, scratch: []u8) service.Answer {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const r = req.payload.resolve_set_config;
        if (r.volume != 0 or self.mgr == null) return .{ .status = .{ .status = .not_manager } };
        const bytes = (self.set.volumes[0].lookup(self.gpa, key.TREE_CONTROL, set_config.CONTROL_KEY) catch return service.Answer.refused(error.InputOutput, "set_config")) orelse
            return .{ .ok = .{ .resolve_set_config = .{ .head = .{ .generation = 0, .len = 0, .reserved = 0 }, .bytes = &.{} } } };
        defer self.gpa.free(bytes);
        const generation = set_config.peekGeneration(bytes) orelse return service.Answer.refused(error.InputOutput, "set_config head");
        if (lattice.recordAhead(generation, lifecycle_stats.volume_config_generation.load())) return service.Answer.deferred("set_config: a lifecycle op is between its record and its runtime act");
        if (bytes.len > scratch.len or bytes.len > verbs.SET_CONFIG_MAX) return service.Answer.refused(error.ValueTooLarge, "set_config record exceeds the reply scratch");
        @memcpy(scratch[0..bytes.len], bytes);
        return .{ .ok = .{ .resolve_set_config = .{ .head = .{ .generation = generation, .len = @intCast(bytes.len), .reserved = 0 }, .bytes = scratch[0..bytes.len] } } };
    }

    /// A member the owner's census retired, by the listener it advertised
    /// (a joiner's death fan-out): the tokens this mount holds from the
    /// dead member's HOLDER role are void — its slots go to the manager's
    /// recovery and a new writer's commits recall nobody's tokens from
    /// that table — so every reader plane bound to the listener is
    /// re-pointed with every token dropped (the next serve re-resolves the
    /// slot and fetches from its new home), and its sessions retire.
    fn holderDeparted(self: *WirePlane, ep: endpoint.EndpointWire) void {
        var holders: std.ArrayList(u32) = .empty;
        defer holders.deinit(self.gpa);
        self.peers.retireListener(ep, &holders) catch {};
        for (holders.items) |h| {
            if (self.divert.repoint(self.io, h, h)) joined.stats.joined_dead_holder_planes_dropped.inc();
        }
    }

    /// A joiner learns an online `volume add-data` / `remove-data`
    /// (charter §8): the record pulled from the manager at the bump, then
    /// per data volume — one this plane lacks is ATTACHED (opened, the
    /// router row disabled), its writer row armed over the manager link
    /// (the window pulls its first grant at the first mint), then its
    /// recorded state published; one it has takes the record's state
    /// (`draining` / `retired` / `active` — the router's lattice decides
    /// the legality). A volume with a fabric endpoint record is left to
    /// the next mount (the daemon's own connect is the mount's act), said
    /// loud. The word moves to the record's generation only when every
    /// volume applied; a failure leaves it behind, so the next renewal
    /// retries (counted).
    pub fn learnSetConfig(self: *WirePlane, generation: u64) void {
        const gpa = self.gpa;
        const js = self.set.volumes[0].joined orelse return;
        const wp = self.writer_plane orelse return;
        const dp = wp.plane;
        const rep = js.link.call(.{ .resolve_set_config = .{ .volume = 0, .reserved = @splat(0) } }) catch |e| {
            if (e == error.Deferred) return lifecycle_stats.volume_config_pull_deferrals.inc();
            lifecycle_stats.volume_config_pull_failures.inc();
            log.warn("set config: the manager's record at generation {d} could not be pulled ({s}) — the next renewal retries", .{ generation, @errorName(e) });
            return;
        };
        lifecycle_stats.volume_config_pulls.inc();
        const r = rep.resolve_set_config;
        if (r.head.len == 0) return;
        var diag: set_config.Refusal = undefined;
        var cfg = set_config.decode(gpa, r.bytes, &diag) catch {
            lifecycle_stats.volume_config_pull_failures.inc();
            log.err("set config: the manager's record at generation {d} did not decode — this joiner keeps generation {d}", .{ r.head.generation, lifecycle_stats.volume_config_generation.load() });
            return;
        };
        defer cfg.deinit(gpa);
        var complete = true;
        for (cfg.data) |d| {
            const want: router.VolumeState = switch (d.state) {
                .active => .active,
                .draining => .draining,
                .retired => .retired,
                .disabled => .disabled,
            };
            if (dp.rt.volume(d.vol_tag)) |v| {
                if (v.state == want) continue;
                dp.setVolumeState(d.vol_tag, want) catch |e| {
                    log.warn("set config: vol {x} {t} → {t} refused on this joiner ({s})", .{ d.vol_tag, v.state, want, @errorName(e) });
                    complete = false;
                    continue;
                };
                lifecycle_stats.volume_online_flips.inc();
                // Off placement: the window goes back to the holder (the
                // drain's retire waits on every bit it carved).
                if (want == .draining or want == .retired) _ = wp.returnWindowOf(d.vol_tag);
                continue;
            }
            if (d.state == .retired or d.uri.len == 0) continue;
            if (d.fabric != null) {
                log.warn("set config: vol {x} was added with a fabric endpoint record — this joiner connects it at its next mount (the daemon's own connect is the mount's act)", .{d.vol_tag});
                complete = false;
                continue;
            }
            if (self.data_admit) |a| if (!a.admit(a.ctx, d.vol_tag, d.uri)) {
                lifecycle_stats.volume_config_pull_failures.inc();
                log.err("set config: vol {x} ({s}): its data namespace's admission was refused (decision 0003 §DJ) — it joins at the next mount", .{ d.vol_tag, d.uri });
                complete = false;
                continue;
            };
            const ordinal = dp.attachVolume(d) catch |e| {
                lifecycle_stats.volume_config_pull_failures.inc();
                log.err("set config: vol {x} ({s}) could not be attached to this joiner's plane ({s}) — it joins at the next mount", .{ d.vol_tag, d.uri, @errorName(e) });
                complete = false;
                continue;
            };
            wp.armVolume(ordinal);
            dp.setVolumeState(d.vol_tag, want) catch |e| {
                log.warn("set config: vol {x} attached but its state {t} was refused ({s})", .{ d.vol_tag, want, @errorName(e) });
                complete = false;
                continue;
            };
            lifecycle_stats.volume_online_attached.inc();
            log.info("set config: vol {x} ({s}) joined this mount ONLINE as ordinal {d} ({t}) at generation {d} — the manager's `volume add-data` learnt at the renewal", .{ d.vol_tag, d.uri, ordinal, want, cfg.config_generation });
        }
        if (complete) lifecycle_stats.volume_config_generation.set(cfg.config_generation);
    }

    // ---- the data planes' arms ----

    pub const BindDataError = error{ OutOfMemory, Io };

    /// Arm the data planes over the wire (charter §5.5 "Data-plane planes
    /// under the symmetric model"; `sym_data_planes.md` §3–§4): the
    /// manager acquires the allocation lease of every data volume on tree
    /// 0 (first-come at term 1; its own replay `already`; a dead
    /// predecessor's succession once recovered) and stands the holder's
    /// grant plane up; a joiner stands its writer plane up over the
    /// manager link. A lease refused `busy` or `deferred` arms NO holder
    /// plane: the grant verbs answer `not_holder` and the joiners' writes
    /// wait (EAGAIN) — never two mints over one volume.
    pub fn bindDataPlanes(self: *WirePlane, dp: *DataPlane) BindDataError!void {
        const gpa = self.gpa;
        if (self.mgr) |m| {
            // The home: volume 0's heap, ring and tree 0, with every
            // member's heap geometry for the refs screen.
            const heaps = try gpa.alloc(data_bitmap.HeapGeometry, self.set.volumes.len);
            errdefer gpa.free(heaps);
            for (self.set.volumes, heaps) |be, *h| h.* = .{ .vol = be.index, .heap_start = be.sb.heap.start, .heap_len = be.sb.heap.len, .node_size = be.sb.node_size };
            self.heaps = heaps;
            const kv = try gpa.create(kvda_home.KvdaHome);
            errdefer gpa.destroy(kv);
            kv.* = .{ .gpa = gpa, .be = self.set.volumes[0], .aset = self.set0(), .control = m.ledger_store.store().control, .screen = self.leaseScreen(dp), .identity = self.writerIdentity() };
            self.kvda = kv;
            const n = dp.vols.n();
            const terms = try gpa.alloc(u64, n);
            defer gpa.free(terms);
            const holds = try gpa.alloc(plane_arm.HoldInput, n);
            defer gpa.free(holds);
            var refs = try gpa.alloc(alloc_lease.Refs, n);
            defer gpa.free(refs);
            for (dp.vols.rows[0..n], 0..) |row, i| {
                const g = (try self.acquireAllocLease(dp, row.?.vol_tag, row.?.alloc.capacityBlocks())) orelse return;
                terms[i] = g.term;
                refs[i] = g.refs;
                holds[i] = .{ .refs = refs[i].slice(), .already = g.already };
            }
            const hp = plane_arm.HolderPlane.create(gpa, self.io, dp, .{ .ctx = self, .isMember = &isMemberFn, .liveWriters = &liveWritersFn, .foreignSlots = &foreignSlotsFn, .leasesOf = &leasesOfFn }, kv.home(), terms, holds, m.owner.memberCount() + 1) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.Io, error.Corrupt => error.Io,
            };
            // Paired with the acquire loads in the grant verb handlers.
            self.holder_plane.store(hp, .release);
            // The renewal's declarations reach the holder (screened against
            // the plane's volumes first); the KVDA pages ride volume 0's
            // cycle before its barrier #1.
            const bounds = try gpa.alloc(screen_mod.DataVolumeBounds, n);
            errdefer gpa.free(bounds);
            for (dp.vols.rows[0..n], bounds) |row, *b| b.* = .{ .vol_tag = row.?.vol_tag, .blocks = row.?.alloc.capacityBlocks() };
            self.decl_bounds = bounds;
            m.owner.bindRenewals(bounds, .{ .ctx = hp, .declare = &declareWindowsFn });
            self.set.volumes[0].installKvdaSink(.{ .ctx = hp, .writePages = &plane_arm.HolderPlane.writeKvdaPages });
            return;
        }
        // Through the LIVE incarnation's session: a re-join in place
        // re-binds the grant verbs with the rest.
        self.writer_plane = try plane_arm.WriterPlane.create(gpa, self.io, dp, .{ .ctx = self, .call = &liveManagerCall }, self.identity);
        // The member's renewals declare the writer's held windows from now
        // on (the beat thread reads the pointer with acquire).
        if (self.joined) |j| j.windows.store(self.writer_plane, .release);
    }

    /// The ONLINE `volume add-data` arm (charter §8): the volume the plane
    /// just attached at `ordinal` gets its allocation lease on tree 0 and
    /// its row in the holder's grant plane — the manager's act (a joiner
    /// learns a new volume at its next mount; stated in the evidence).
    pub fn armDataVolume(self: *WirePlane, dp: *DataPlane, ordinal: u16) BindDataError!void {
        const m = self.mgr orelse return error.Io;
        const hp = self.holder_plane.load(.acquire) orelse return error.Io;
        const row = dp.vols.rows[ordinal].?;
        if (self.online_arm_hold) self.holdOnlineArm(row.vol_tag);
        const g = (try self.acquireAllocLease(dp, row.vol_tag, row.alloc.capacityBlocks())) orelse return error.Io;
        hp.armVolume(ordinal, g.term, .{ .refs = g.refs.slice(), .already = g.already }, m.owner.memberCount() + 1) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io, error.Corrupt => error.Io,
        };
        log.info("data planes: vol {x} armed online as ordinal {d} under the allocation lease at term {d}", .{ row.vol_tag, ordinal, g.term });
    }

    /// The `SQUEEZEFS_TEST_ONLINE_ARM_HOLD` window: the arm waits until the
    /// holder answered a data-plane verb naming a volume it has not armed,
    /// or T_owner passed — a member renews within T_owner or is evicted, so
    /// a joiner the record reached early has asked by then.
    fn holdOnlineArm(self: *WirePlane, vol_tag: u64) void {
        // A token an earlier add's window left behind is not this one's.
        self.unarmed_answered.store(0, .release);
        const deadline = clock.monotonicNs() + self.t_owner_ms * std.time.ns_per_ms;
        const why: []const u8 = while (true) {
            switch (sync_tick.parkUntilUncancelable(self.io, &self.unarmed_answered, deadline, null)) {
                .woken => break "a data-plane verb named a volume this holder had not armed",
                .deadline => break "T_owner passed with no data-plane verb for an unarmed volume",
                .ticked => continue,
            }
        };
        log.warn("data planes: SQUEEZEFS_TEST_ONLINE_ARM_HOLD — the online arm of vol {x} held until {s}", .{ vol_tag, why });
    }

    /// A data-plane verb named a volume this holder has not armed. The
    /// protocol's transient (decision 0003 §AI.3): volume 0's record names
    /// it AHEAD of the published word — an online add between its record
    /// and its arm, which a joiner mounting inside that window read off
    /// tree 0's projection — answers `not_holder` (counted; the writer asks
    /// again at its next mint). A volume no record ahead of the word names
    /// is a request durable state cannot explain: refused, the tripwire.
    fn unarmedVolume(self: *WirePlane, vol_tag: u64) service.Answer {
        if (self.online_arm_hold) sync_tick.wake(self.io, &self.unarmed_answered);
        if (self.arming(vol_tag)) {
            plane_arm.stats.block_grant_unarmed_answers.inc();
            return .{ .status = .{ .status = .not_holder, .reason = "the volume's grant plane arms with its online add" } };
        }
        return service.Answer.refused(error.Busy, "this mount does not hold the lease of that volume");
    }

    /// Volume 0's record names `vol_tag` (not retired) at a generation
    /// ahead of the published word (a refusal path: one tree-0 read).
    fn arming(self: *WirePlane, vol_tag: u64) bool {
        const bytes = (self.set.volumes[0].lookup(self.gpa, key.TREE_CONTROL, set_config.CONTROL_KEY) catch return false) orelse return false;
        defer self.gpa.free(bytes);
        const generation = set_config.peekGeneration(bytes) orelse return false;
        if (!lattice.recordAhead(generation, lifecycle_stats.volume_config_generation.load())) return false;
        var diag: set_config.Refusal = undefined;
        var cfg = set_config.decode(self.gpa, bytes, &diag) catch return false;
        defer cfg.deinit(self.gpa);
        const d = cfg.find(vol_tag) orelse return false;
        return d.state != .retired;
    }

    /// The grant plane of this manager, or the answer to a data-plane verb
    /// that met none: before `bindDataPlanes` (the listener precedes the
    /// arm) or with a lease refused `busy` / `deferred` (no plane — never
    /// two mints over one volume), `not_holder` (counted; the writer asks
    /// again at its next mint); on a joiner, which holds no allocation
    /// lease, a misrouted verb: refused.
    fn grantPlane(self: *WirePlane) union(enum) { plane: *plane_arm.HolderPlane, answer: service.Answer } {
        if (self.holder_plane.load(.acquire)) |hp| return .{ .plane = hp };
        if (self.mgr == null) return .{ .answer = service.Answer.refused(error.Busy, "a data-plane verb reached a joiner (not the allocation holder)") };
        plane_arm.stats.block_grant_unarmed_answers.inc();
        return .{ .answer = .{ .status = .{ .status = .not_holder, .reason = "no grant plane armed on this mount yet" } } };
    }

    fn leaseScreen(self: *WirePlane, dp: *DataPlane) alloc_lease.Screen {
        return .{ .ctx = dp, .dataVolumeBlocks = &dataVolumeBlocksFn, .set_width = @intCast(self.set.volumes.len), .heaps = self.heaps };
    }

    /// `shard.WindowSink`'s target: the holder adopts the member's declared
    /// windows under the writer key of its identity (the wire runs copied
    /// into the ledger's shape; a renewal is never a hot path).
    fn declareWindowsFn(ctx: *anyopaque, identity: verbs.WireIdentity, vol_tag: u64, ranges: []align(1) const verbs.GrantRunWire) void {
        const hp: *plane_arm.HolderPlane = @ptrCast(@alignCast(ctx));
        const runs = hp.gpa.alloc(block_grant.BlockGrant, ranges.len) catch return;
        defer hp.gpa.free(runs);
        for (ranges, runs) |r, *o| o.* = .{ .start = r.start, .len = r.len };
        hp.declareWindows(plane_arm.writerKeyOf(.{ .node_token = identity.node_token, .mount_slot = identity.mount_slot, .writer_id = identity.writer_id }), vol_tag, runs);
    }

    /// The allocation lease of ONE data volume on tree 0 (charter §5.5
    /// "first-come at term 1; a dead holder succeeded only after
    /// `dead_member:` AND `recovered:`"): the same-node succession takes a
    /// lease the PREDECESSOR MANAGER of this mount point holds — the
    /// identity page 0 carried when this open read it, proven dead by the
    /// ladder this open won — over at `term + 1`: its death recorded EARLY,
    /// its pages' window the fixed ring this open already replayed, the
    /// granted ranges re-learnt from the live writers' declarations. Null
    /// = `busy` / `deferred`: NO grant plane armed (logged); the grant verbs
    /// answer `not_holder` and the joiners' writes wait (EAGAIN) — never two
    /// mints over one volume.
    fn acquireAllocLease(self: *WirePlane, dp: *DataPlane, vol_tag: u64, blocks: u64) BindDataError!?alloc_lease.Granted {
        const gpa = self.gpa;
        const m = self.mgr orelse return error.Io;
        const control = m.ledger_store.store().control;
        const screen = self.leaseScreen(dp);
        const sym0 = self.set.volumes[0].sym.?;
        const me = self.writerIdentity();
        const me_page: join_ladder.Identity = .{ .node_token = me.node_token, .mount_slot = me.mount_slot, .writer_id = me.writer_id };
        var proof: join_ladder.SameNodeProof = .{ .page0_at_open = sym0.page0_at_open orelse me_page, .me = me_page };
        var rctx: RecoverCtx = .{ .plane = self, .vol_tag = vol_tag };
        const recover: alloc_lease.Recover = .{ .ctx = &rctx, .recover = &predecessorBitmapRecovered };
        switch (alloc_lease.acquireAndHold(control, gpa, screen, true, .{ .vol_tag = vol_tag, .identity = me, .home_vol = 0, .appender_id = 0, .blocks = blocks }, proof.d0Proof(), recover, @intCast(clock.realtimeCoarseNs()))) {
            .granted => |g| {
                if (g.refs.n != 0) log.info("data planes: the allocation lease of vol {x} at term {d} names {d} bitmap page ref(s) ({s}) — the pages are loaded at the arm; what they carry beyond the refs census is deferred to the live writers' declarations", .{ vol_tag, g.term, g.refs.n, if (g.already) "this holder's own" else "the predecessor's, folded" });
                return g;
            },
            .busy => {
                log.warn("data planes: the allocation lease of vol {x} is held by a LIVE holder that is not this manager — no grant plane armed; grants answer Busy until it releases", .{vol_tag});
                return null;
            },
            .deferred => {
                log.warn("data planes: the allocation lease of vol {x} names a dead holder not yet recovered — no grant plane armed; grants answer Busy until the recovery lands", .{vol_tag});
                return null;
            },
            .rejected => |why| {
                log.err("data planes: the allocation lease acquire of vol {x} was REJECTED ({t})", .{ vol_tag, why });
                return error.Io;
            },
            .attempts_exhausted => {
                log.err("data planes: the allocation lease of vol {x} could not be taken over from this mount's predecessor in {d} attempts", .{ vol_tag, alloc_lease.SAME_NODE_TAKEOVER_ATTEMPTS });
                return error.Io;
            },
            .not_manager, .io_error => return error.Io,
        }
    }

    const RecoverCtx = struct { plane: *WirePlane, vol_tag: u64 };

    /// `alloc_lease.Recover` for the predecessor manager's bitmap: its
    /// ring IS the fixed ring this open replayed at the mount, so the
    /// KEPT WINDOW's deltas of its term are folded onto its pages through
    /// the record's refs (`kvda_home.KvdaHome.foldPredecessor`) before the
    /// lease moves — the successor's arm then loads pages that carry every
    /// carve the predecessor journaled.
    fn predecessorBitmapRecovered(ctx: ?*anyopaque, dead: sym_records.WriterIdentity, _: u16, term: u64) bool {
        const rc: *RecoverCtx = @ptrCast(@alignCast(ctx.?));
        const self = rc.plane;
        const kv = self.kvda orelse return true;
        const m = self.mgr orelse return false;
        const control = m.ledger_store.store().control;
        const lease = (alloc_lease.readLeaseRefs(control, self.gpa, rc.vol_tag) catch return false) orelse return true;
        if (!lease.holder.sameMount(dead) or lease.term != term) return true;
        return kv.foldPredecessor(rc.vol_tag, lease.refs.slice(), lease.blocks, term);
    }

    fn writerIdentity(self: *const WirePlane) sym_records.WriterIdentity {
        return .{ .node_token = self.identity.node_token, .mount_slot = self.identity.mount_slot, .writer_id = self.identity.writer_id };
    }

    /// The clean stop's lease releases, then the bitmap pages the released
    /// records named: nobody's once the release is durable (a lease
    /// released with its pages still allocated lost them for good — one
    /// heap extent per data volume per clean mount).
    fn releaseAllocLeases(self: *WirePlane, hp: *plane_arm.HolderPlane) void {
        const m = self.mgr orelse return;
        const control = m.ledger_store.store().control;
        var pages: std.ArrayList(sym_records.BitmapRef) = .empty;
        defer pages.deinit(self.gpa);
        for (0..hp.armed()) |i| {
            const h = hp.held(i);
            switch (alloc_lease.release(control, self.gpa, h.vol_tag, self.writerIdentity(), h.term)) {
                .released => pages.appendSlice(self.gpa, h.refs) catch log.warn("data planes: out of memory listing the released bitmap pages of vol {x} — they stay allocated until fsck", .{h.vol_tag}),
                .already => {},
                .deferred, .io_error => log.warn("data planes: the allocation lease of vol {x} (term {d}) could not be released at the stop — the successor acquires it through the death ledger", .{ h.vol_tag, h.term }),
            }
        }
        if (pages.items.len != 0) if (self.kvda) |k| k.releaseOwnPages(pages.items);
    }

    fn dataVolumeBlocksFn(ctx: ?*anyopaque, vol_tag: u64) ?u64 {
        const dp: *DataPlane = @ptrCast(@alignCast(ctx.?));
        const v = dp.vols.byTag(vol_tag) orelse return null;
        return v.alloc.capacityBlocks();
    }

    /// The live WRITERS of the home shard (the declaration protocol's
    /// convergence term; readers hold no window).
    fn liveWritersFn(ctx: *anyopaque) u64 {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const m = self.mgr orelse return 0;
        return m.owner.writerCount();
    }

    /// Slot trees another appender holds in volume 0's lease table (a
    /// lease, an offer, a release in flight, a dead lessee's).
    fn foreignSlotsFn(ctx: *anyopaque) u64 {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const table = self.set.volumes[0].slots.table;
        return table.leasedCount() -| table.heldCount(slots_lt.MANAGER);
    }

    /// The slot leases of the member a session authenticated, volume by
    /// volume (its appender id is each volume's own).
    fn leasesOfFn(ctx: *anyopaque, peer: verbs.WireIdentity, out: *std.ArrayList(cross_slot.Lease)) bool {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        for (self.set.volumes) |be| {
            const s = be.sym orelse return false;
            const id = s.manager.appenderOfIdentity(.{ .node_token = peer.node_token, .mount_slot = peer.mount_slot }) orelse continue;
            be.slots.leasesOf(self.gpa, id, out) catch return false;
        }
        return true;
    }

    /// A grant is served to a live member of the home shard (or the
    /// manager itself).
    fn isMemberFn(ctx: *anyopaque, id: sym_records.WriterIdentity) bool {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const wire_id: verbs.WireIdentity = .{ .node_token = id.node_token, .writer_id = id.writer_id, .mount_slot = id.mount_slot, .reserved = 0 };
        if (std.meta.eql(wire_id, self.identity)) return true;
        const m = self.mgr orelse return false;
        return m.owner.member(shard.writerMemberId(wire_id)) != null;
    }

    fn serveBlockGrant(ctx: *anyopaque, req: *const service.Request, scratch: []u8) service.Answer {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const hp = switch (self.grantPlane()) {
            .plane => |hp| hp,
            .answer => |a| return a,
        };
        const tag = req.payload.block_grant.vol_tag;
        const h = hp.handlersOf(tag) orelse return self.unarmedVolume(tag);
        return wire_bind.HolderHandlers.serveGrant(h, req, scratch);
    }

    fn serveReturnBlocks(ctx: *anyopaque, req: *const service.Request, scratch: []u8) service.Answer {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const hp = switch (self.grantPlane()) {
            .plane => |hp| hp,
            .answer => |a| return a,
        };
        const tag = req.payload.return_blocks.vol_tag;
        const h = hp.handlersOf(tag) orelse return self.unarmedVolume(tag);
        return wire_bind.HolderHandlers.serveReturn(h, req, scratch);
    }

    fn serveShareBlocks(ctx: *anyopaque, req: *const service.Request, scratch: []u8) service.Answer {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const hp = switch (self.grantPlane()) {
            .plane => |hp| hp,
            .answer => |a| return a,
        };
        const tag = req.payload.share_blocks.head.vol_tag;
        const h = hp.handlersOf(tag) orelse return self.unarmedVolume(tag);
        return wire_bind.HolderHandlers.serveShare(h, req, scratch);
    }

    fn serveFreeBlocks(ctx: *anyopaque, req: *const service.Request, scratch: []u8) service.Answer {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const hp = switch (self.grantPlane()) {
            .plane => |hp| hp,
            .answer => |a| return a,
        };
        const tag = req.payload.free_blocks.head.vol_tag;
        const h = hp.handlersOf(tag) orelse return self.unarmedVolume(tag);
        return wire_bind.HolderHandlers.serveFrees(h, req, scratch);
    }

    /// The move gate's bound (decision 0003 §X.1): `T_park_max` at this
    /// mount's membership clocks — the fail-stop lattice's longest
    /// legitimate wait on an unresolved holder (a joiner's park gate holds
    /// it; the manager derives it from its shard's grace).
    pub fn moveDeadlineMs(self: *const WirePlane) u64 {
        if (self.joined) |j| return j.js.park_gate.t_park_max_ms;
        return membership.park_reclaim.tParkMaxMs(@import("extent_grant.zig").failoverBoundMs(0, 0), self.mgr.?.owner.clocks.grace_ms);
    }

    pub fn endpointText(self: *const WirePlane) []const u8 {
        return self.endpoint_buf[0..self.endpoint_len];
    }

    /// This mount's kernel view of `object` dropped as a recall drops it
    /// (its lease epoch moved, its pages and attributes invalidated, pruned
    /// — queued on the sideband): a file gone at its holder (decision 0003
    /// §DH), whose recall never comes once no grant names it.
    pub fn dropKernelView(self: *WirePlane, object: u64) void {
        const s = self.sink.sink();
        s.noteRecalled(s.ctx, object);
    }

    /// Recall every remote peer holding a token on `object` (used after a
    /// holder W1 in-place patch on a watched inode so remote readers purge
    /// stale cached blocks + kernel pages immediately; `shared_write_model`).
    /// Confirms at least one LIVE grant exists before pushing so a hash
    /// collision in `live_watch` never recalls §AG.2 pinned-only entries.
    pub fn recallObject(self: *WirePlane, object: u64) void {
        if (!self.holder.heldLive(object)) return;
        const objs = [_]u64{object};
        _ = self.holder.recallAndWait(self.io, &objs, .{}, self.pusher.pusher()) catch return;
        self.holder.settle(self.io, &objs);
    }

    /// The data plane's foreign-layout face: a foreign slot's `layout`
    /// xattr off the holder's token page (the divert's serve; a `local`
    /// verdict reads the store).
    pub fn foreignLayout(self: *WirePlane) @import("../../data/plane.zig").DataPlane.ForeignLayout {
        return .{ .ctx = self, .lookup = &foreignLayoutFn, .mapRecord = &foreignMapRecordFn, .writeEpoch = &foreignWriteEpochFn, .isForeign = &foreignIsForeignFn };
    }

    fn foreignIsForeignFn(ctx: *anyopaque, ino: u64) bool {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        return self.divert.isForeign(ino);
    }

    fn foreignWriteEpochFn(ctx: *anyopaque, ino: u64) u64 {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const served = (self.divert.serve(self.io, ino, .{ .records = true }) catch return 0) orelse return 0;
        defer served.release(self.io);
        const e = served.entry orelse return 0;
        return e.write_epoch;
    }

    fn foreignMapRecordFn(ctx: *anyopaque, gpa: Allocator, ino: u64, block: u32) errors.Error!@import("../../data/plane.zig").DataPlane.ForeignLayout.MapVerdict {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        return foreignMapRecordOf(&self.divert, self.io, gpa, ino, block);
    }

    /// The data plane's publish SHIP (charter §5.5 "the layout publish"
    /// of a foreign-slot file): ONE `record_ship` verb to the holder with
    /// the window's DMA proofs.
    pub fn foreignPublish(self: *WirePlane) @import("../../data/plane.zig").DataPlane.ForeignPublish {
        return .{ .ctx = self, .ship = &foreignPublishFn };
    }

    fn foreignPublishFn(ctx: *anyopaque, ino: u64, value: []const u8, proofs: []const verbs.DmaProofWire, promote: bool, expected_write_epoch: u64) errors.Error!bool {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const p = self.steps.plane;
        const rep = xv.record_ship.ship(p.resolver, p.volume, ino, .{ .publish_layout = .{ .value = value, .proofs = proofs, .promote = promote, .expected_write_epoch = expected_write_epoch } }, 0) catch |e| {
            if (e == error.Conflict) return false;
            return xv.record_ship.coreError(e);
        };
        // `null` = the slot is ours after a redirect: the merge re-runs
        // locally on the caller's retry.
        if (rep == null) return error.SlotMoved;
        return true;
    }

    /// Arm the holder side of shipped publishes with the data plane's
    /// face (after the plane is open; the record service loads it with
    /// an acquire).
    pub fn bindServedPublish(self: *WirePlane, face: @import("xv/record_ship.zig").PublishFace) void {
        self.served_publish = face;
        self.record_svc.armPublish(&self.served_publish);
    }

    /// Arm the holder side of shipped size changes with the filesystem's
    /// own size path (decision 0003 §AL.6).
    pub fn bindServedTruncate(self: *WirePlane, face: xv.record_ship.TruncateFace) void {
        self.served_truncate = face;
        self.record_svc.armTruncate(&self.served_truncate);
    }

    pub fn bindServedWrite(self: *WirePlane, face: xv.record_ship.WriteFace) void {
        self.served_write = face;
        self.record_svc.armWrite(&self.served_write);
    }

    pub fn bindServedMerge(self: *WirePlane, face: xv.record_ship.MergeFace) void {
        self.served_merge = face;
        self.record_svc.armMerge(&self.served_merge);
    }

    /// The data plane's conditional block-delta merge ship (`merge_blocks`).
    pub fn foreignMerge(self: *WirePlane) @import("../../data/plane.zig").DataPlane.ForeignMerge {
        return .{ .ctx = self, .ship = &foreignMergeFn };
    }

    fn foreignMergeFn(ctx: *anyopaque, ino: u64, req: verbs.MergeBlocksReq) errors.Error!xv.record_ship.MergeBlocksOut {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const p = self.steps.plane;
        const rep = xv.record_ship.shipMergeBlocks(p.resolver, p.volume, ino, req) catch |e| return xv.record_ship.coreError(e);
        return rep orelse error.SlotMoved;
    }

    /// Ship a sub-block write to the holder (`ship_write`). Returns `null` if
    /// the slot moved locally on redirect.
    pub fn shipForeignWrite(self: *WirePlane, global: u64, offset: u64, data: []const u8, flags: u16) errors.Error!?xv.record_ship.WriteFace.WriteResult {
        const p = self.steps.plane;
        return xv.record_ship.shipWrite(p.resolver, p.volume, global, offset, data, flags) catch |e| return xv.record_ship.writeCoreError(e);
    }

    /// Ship an `fsync`/`fdatasync` to the holder (`ship_fsync`). Returns `null`
    /// if the slot moved locally on redirect.
    pub fn shipForeignFsync(self: *WirePlane, global: u64, datasync: bool) errors.Error!?void {
        const p = self.steps.plane;
        return xv.record_ship.shipFsync(p.resolver, p.volume, global, datasync) catch |e| return xv.record_ship.writeCoreError(e);
    }

    fn foreignLayoutFn(ctx: *anyopaque, gpa: Allocator, ino: u64) errors.Error!@import("../../data/plane.zig").DataPlane.ForeignLayout.Verdict {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        return foreignLayoutOf(&self.divert, self.io, gpa, ino);
    }

    /// The §5.9 recovery driver over the `vol`-th managed volume (null on
    /// a joiner, which recovers nothing: the ledger is the manager's).
    pub fn recoveryBinding(self: *WirePlane, vol: usize) ?*volume_bind.VolumeBinding {
        const m = self.mgr orelse return null;
        return if (vol < m.bindings.len) m.bindings[vol] else null;
    }

    /// The death ledger this manager writes and polls (null on a joiner).
    pub fn deathLedger(self: *WirePlane) ?*death_ledger.Ledger {
        const m = self.mgr orelse return null;
        return &m.ledger;
    }

    /// The cadence (the reclaim fiber's tick): on the manager the shard's
    /// eviction at `T_owner` (each death to the ledger's writer), the
    /// grace reap, the ledger's projection; a joiner's beat is its own
    /// thread — the tick samples the listener alone.
    pub fn tick(self: *WirePlane) void {
        stats.wire_plane_ticks.inc();
        stats.wire_listener_connections.set(self.listener.liveConnections());
        if (self.writer_plane) |w| w.tick();
        if (self.holder_plane.load(.acquire)) |hp| hp.tick();
        self.quota.tick();
        // Token maintenance on every mount (manager and joiners alike):
        // return kernel-pinned reader drops whose TTL elapsed, sweep expired
        // recall pins / dead clients, and trim idle grants past 75% fill.
        _ = self.divert.drainExpiredReleases(self.io);
        _ = self.holder.sweepAndTrim(self.io, clock.monotonicNs(), self.pusher.pusher());
        const m = self.mgr orelse return;
        const now = nowMs();
        const evicted = m.owner.expireDue(now);
        const reaped = m.owner.reapGraceDeadline(now);
        // After the reap, so a deadline that just shipped its deaths can
        // settle on this same tick (decision 0004 §4.6).
        for (self.set.volumes) |be| if (be.guard) |g| g.trySettleSuccession();
        // W_end (decision 0004 §4.6, §4.10; the model's `.evict` then
        // `.reconcile`): once every managed volume that opened a window has
        // settled — or, past the grace deadline, once the reap above has
        // shipped the unreasserted — evict every listed writer whose key is
        // not registered on every managed namespace, then reconcile and
        // clear. A volume with no window does not hold the others.
        const ended = self.endSuccession(m, now);
        const rep = m.projection.run(now, @intCast(clock.realtimeCoarseNs()));
        if (evicted != 0 or reaped != 0 or ended != 0 or rep.deaths != 0 or rep.released != 0 or rep.retired != 0) {
            log.info("cluster wire: tick — {d} evicted at T_owner, {d} reaped at the grace deadline, {d} evicted at the succession's end; ledger: {d} death record(s) standing, {d} acted, {d} region(s) released, {d} retired, {d} parked record(s) drained", .{ evicted, reaped, ended, rep.deaths, rep.acted, rep.released, rep.retired, rep.drained });
        }
        if (rep.role_released) log.err("cluster wire: volume 0 unreachable for longer than T_owner — the manager role is released (the mount serves until its fence)", .{});
    }

    /// W_end, once (decision 0004 §4.6). Every managed volume that opened a
    /// window must have settled, and past the grace deadline the reap has
    /// already run on this tick. Then: evict every listed writer whose key
    /// is not registered on every managed namespace, reconcile each volume's
    /// data, and clear its window. A volume with no device fence has no
    /// report to refuse a key, so it holds nothing. Answers how many writers
    /// were evicted.
    fn endSuccession(self: *WirePlane, m: *ManagerHalf, now: u64) u32 {
        if (m.owner.graceRemainingMs(now) != 0) {
            for (self.set.volumes) |be| if (be.guard) |g| {
                if (g.succession != null and !g.successionSettled()) return 0;
            };
        }
        var open = false;
        for (self.set.volumes) |be| if (be.guard) |g| {
            if (g.successionSettled()) open = true;
        };
        if (!open) return 0;
        const n = m.owner.evictUnregistered(now, keyMissing, self);
        for (self.set.volumes) |be| if (be.guard) |g| g.endSuccession();
        if (n != 0) @import("../guard.zig").stats.succession_evictions.add(n);
        return n;
    }

    /// Is `key` absent from some managed volume's namespace? A volume with
    /// no PR client carries no registration to lack. A report that cannot be
    /// read is not read as "absent": evicting on it would kill a writer
    /// whose key may still be registered.
    fn keyMissing(ctx: *anyopaque, host_key: u64) bool {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        for (self.set.volumes) |be| {
            const g = be.guard orelse continue;
            const c = g.prClient() orelse continue;
            c.lockOps();
            defer c.unlockOps();
            var rep = c.report() catch return false;
            defer rep.deinit(c.gpa);
            if (!rep.registered(host_key)) return true;
        }
        return false;
    }

    /// A `.stats` family: the listener and the shard (the manager's) or
    /// the member (a joiner's).
    pub fn writeStatsJson(self: *WirePlane, w: *Io.Writer) Io.Writer.Error!void {
        if (self.mgr) |m| {
            try w.print("{{\"wire_posture\":\"manager\",\"wire_endpoint\":\"{s}\",\"wire_listener_connections\":{d},\"wire_managed_volumes\":{d},\"membership_members\":{d},\"membership_term\":{d},\"membership_grace_remaining_ms\":{d},\"wire_peer_links\":{d}", .{ self.endpointText(), self.listener.liveConnections(), m.faces.len, m.owner.memberCount(), m.owner.term, m.owner.graceRemainingMs(nowMs()), self.peers.count() });
        } else {
            const j = self.joined.?;
            try w.print("{{\"wire_posture\":\"joined\",\"wire_endpoint\":\"{s}\",\"wire_listener_connections\":{d},\"wire_managed_volumes\":0,\"membership_members\":0,\"membership_term\":0,\"membership_grace_remaining_ms\":0,\"wire_peer_links\":{d},\"member_epoch\":{d},\"member_renewals\":{d},\"member_last_verdict\":{d},\"appender_parked\":{d},\"member_rejoins_in_place\":{d},\"member_appender\":{d}", .{ self.endpointText(), self.listener.liveConnections(), self.peers.count(), j.member.epoch, j.renewals.load(.monotonic), j.last_verdict.load(.acquire), @intFromBool(j.js.park_gate.isParked()), j.rejoins_in_place.load(.monotonic), j.js.appenderId() });
        }
        // The data planes' arm: the holder's per-volume words or the
        // writer's windows (`df` per the rule reads these).
        try w.writeAll(",\"block_grant_holder\":");
        if (self.holder_plane.load(.acquire)) |hp| try hp.writeStatsJson(w) else try w.writeAll("[]");
        try w.writeAll(",\"block_grant_writer\":");
        if (self.writer_plane) |wp| try wp.writeStatsJson(w) else try w.writeAll("[]");
        try w.writeByte('}');
    }

    // ---- the endpoint's two homes ----

    fn publishEndpoints(self: *WirePlane) StartError!void {
        const rec: cr.Endpoint = .{ .family = self.advertised.family, .port = self.advertised.port, .addr = self.advertised.addr, .pr_key = 0 };
        const value = cr.EndpointRecordWire.init(rec).encode();
        var ep: manager.Endpoint = .{};
        const bytes = std.mem.asBytes(&self.advertised);
        @memcpy(ep.bytes[0..bytes.len], bytes);
        ep.len = @intCast(bytes.len);
        for (self.set.volumes) |be| {
            const s = be.sym orelse continue;
            const r0 = s.region0();
            _ = s.manager.publishEndpoint(.{ .identity = r0.identity, .appender_id = r0.appenderId(), .endpoint = ep, .pr_key = 0 }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.Io,
            };
            const k = cr.endpointKey(r0.appenderId());
            // Idempotent against the durable word: a remount at the same
            // endpoint writes nothing.
            if (be.lookup(self.gpa, key.TREE_CONTROL, k.slice()) catch null) |old| {
                defer self.gpa.free(old);
                if (std.mem.eql(u8, old, &value)) continue;
            }
            controlEntry(s, &.{.{ .put = .{ .key = k.slice(), .value = &value } }}, .parking) catch return error.Io;
            stats.wire_endpoint_publications.inc();
            // A joiner, a reader and the job CLI read `endpoint:{0}` off the
            // PROJECTION (they never replay ring 0), and appender 0's page —
            // rewritten at this incarnation's bind — says only that SOME
            // incarnation is live: until a checkpoint covers this put the
            // newest record names the previous incarnation's dead listener.
            // So a moved listener lands in a checkpoint before the plane
            // arms: from `ready` on, the projection names the live one.
            _ = s.volume().vt.cycleCheckpoint(s.volume().ctx) catch return error.Io;
        }
    }

    /// The successor's merged expectation (decision 0004 §4.6, KD17): every
    /// `member:` row of volume 0's tree 0 (a `-o ro` reader is in no claim
    /// set, so never expected) ∪ every Live directory page the open's census
    /// found on every managed volume, each keyed by its page's host key (a
    /// row with no page: 0, no region). A row lost with its manager is
    /// expected — and reaped with its key — by its page alone. Each identity
    /// is judged ONCE over all its pages: a same-host identity whose every
    /// writer the §DA writer-id proof shows dead goes to `pre_dead` instead
    /// (never expected beside it); one this process writes (an in-process
    /// region) and one whose death record stands (its recovery is the
    /// ledger's) add nothing.
    fn priorRoster(self: *WirePlane, expected: *std.ArrayList(shard.Expected), pre_dead: *std.ArrayList(shard.Expected)) backend.Error!void {
        const gpa = self.gpa;
        const r = cr.rangeOf(.member);
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(gpa, &kvs);
        const be0 = self.set.volumes[0];
        try be0.range(gpa, key.TREE_CONTROL, r.start.slice(), r.end.slice(), std.math.maxInt(usize), &kvs);
        const local = proc.localIdentity();
        for (kvs.items) |kv| {
            const id = cr.identityOfKey(kv.key) orelse continue;
            if (!shard.MemberRow.expectsReassertion(kv.value, local, proc.probe)) {
                shard.stats.membership_grace_dead_rows.inc();
                continue;
            }
            try mergeExpected(gpa, expected, memberIdOfStable(id), 0);
        }
        // The same-host proof needs this host's words: a boot id and its own
        // start ticks (`/proc` readable), else no page is judged here.
        const node: ?u64 = if (local.bootIdReadable() and local.start_ticks != 0) @import("join.zig").nodeToken(local) else null;
        var idents: std.ArrayList(PageIdentity) = .empty;
        defer {
            for (idents.items) |*pi| pi.writers.deinit(gpa);
            idents.deinit(gpa);
        }
        for (self.set.volumes) |be| {
            const s = be.sym orelse continue;
            for (s.live_pages.items) |lp| try PageIdentity.add(gpa, &idents, lp);
        }
        for (idents.items) |*pi| {
            const id = memberIdOfStable(pi.stable);
            switch (self.judgeIdentity(local, node, pi)) {
                .own => continue,
                .dead => {
                    dropExpected(expected, id);
                    if (try deathStands(be0, gpa, pi.stable)) continue;
                    try pre_dead.append(gpa, .{ .id = id, .key = pi.key });
                    log.warn("cluster wire: appender {d} (node 0x{x}, mount slot 0x{x}) is Live under a writer of THIS host proven dead (the §DA writer-id proof) — its death is recorded before the listener serves, for its recovery", .{ pi.appender_id, pi.stable.node_token, pi.stable.mount_slot });
                },
                .expected => {
                    if (try deathStands(be0, gpa, pi.stable)) continue;
                    try mergeExpected(gpa, expected, id, pi.key);
                },
            }
        }
    }

    /// One identity's Live pages across the managed volumes: the first
    /// non-zero host key, every distinct writer id (one, but for a
    /// successor incarnation's page beside its predecessor's).
    const PageIdentity = struct {
        stable: cr.StableIdentity,
        key: u64,
        appender_id: u32,
        writers: std.ArrayList(u64) = .empty,

        fn add(gpa: Allocator, set: *std.ArrayList(PageIdentity), lp: @import("bind.zig").LivePage) Allocator.Error!void {
            const stable: cr.StableIdentity = .{ .node_token = lp.identity.node_token, .mount_slot = lp.identity.mount_slot };
            const pi = for (set.items) |*e| {
                if (e.stable.node_token == stable.node_token and e.stable.mount_slot == stable.mount_slot) break e;
            } else blk: {
                try set.append(gpa, .{ .stable = stable, .key = 0, .appender_id = lp.appender_id });
                break :blk &set.items[set.items.len - 1];
            };
            if (pi.key == 0) pi.key = lp.host_key;
            for (pi.writers.items) |w| if (w == lp.identity.writer_id) return;
            try pi.writers.append(gpa, lp.identity.writer_id);
        }
    };

    const IdentityVerdict = enum { own, dead, expected };

    /// The identity's one verdict: each distinct writer proven once — any
    /// this process's ⇒ `own`; any alive elsewhere or unproven ⇒ `expected`;
    /// `dead` only when every one is proven dead. Another host's identity
    /// is never proven here: `expected`.
    fn judgeIdentity(self: *WirePlane, local: claim.Identity, node: ?u64, pi: *const PageIdentity) IdentityVerdict {
        if (node != pi.stable.node_token) return .expected;
        var verdict: IdentityVerdict = .dead;
        for (pi.writers.items) |w| switch (self.proveWriter(local, @truncate(pi.stable.mount_slot), w)) {
            .alive => |pid| if (pid == local.pid) return .own else {
                verdict = .expected;
            },
            .unknown => verdict = .expected,
            .dead => {},
        };
        return verdict;
    }

    /// The §DA proof of a same-host page's writer (the seam's answer in a
    /// test that sets it).
    fn proveWriter(self: *WirePlane, local: claim.Identity, slot: u16, writer_id: u64) proc.WriterProof {
        if (builtin.is_test) if (test_prove_writer) |f| return f(writer_id);
        return proc.proveWriter(self.io, local, slot, writer_id);
    }

    fn memberIdOfStable(id: cr.StableIdentity) shard.MemberId {
        return shard.writerMemberId(.{ .node_token = id.node_token, .writer_id = 0, .mount_slot = id.mount_slot, .reserved = 0 });
    }

    fn indexOfExpected(set: []const shard.Expected, id: shard.MemberId) ?usize {
        for (set, 0..) |e, i| if (std.mem.eql(u8, &e.id, &id)) return i;
        return null;
    }

    /// One entry per identity: a page's key fills a row's 0 (a joiner of
    /// several volumes carries one host key on every page).
    fn mergeExpected(gpa: Allocator, set: *std.ArrayList(shard.Expected), id: shard.MemberId, k: u64) Allocator.Error!void {
        if (indexOfExpected(set.items, id)) |i| {
            if (set.items[i].key == 0) set.items[i].key = k;
            return;
        }
        try set.append(gpa, .{ .id = id, .key = k });
    }

    fn dropExpected(set: *std.ArrayList(shard.Expected), id: shard.MemberId) void {
        if (indexOfExpected(set.items, id)) |i| _ = set.orderedRemove(i);
    }

    /// A death record stands for the identity on volume 0's tree 0.
    fn deathStands(be0: *KvBackend, gpa: Allocator, id: cr.StableIdentity) backend.Error!bool {
        const v = (try be0.lookup(gpa, key.TREE_CONTROL, cr.deadMemberKey(id).slice())) orelse return false;
        gpa.free(v);
        return true;
    }

    // ---- tree-0 writes: ONE control entry through the manager's volume seam ----

    /// `parking` cycles the checkpoint on a full user window and retries,
    /// bounded by the structural door's cycle cap; `try_` answers the
    /// full window as `WindowFull`.
    fn controlEntry(s: *@import("bind.zig").AppenderSet, recs: []const manager.ControlRecord, adm: alloc_lease.Admission) alloc_lease.StoreError!void {
        var cycles: u32 = 0;
        while (true) {
            s.volume().vt.controlEntry(s.volume().ctx, recs) catch |e| switch (e) {
                error.JournalReserveExhausted => {
                    if (adm == .try_ or cycles == checkpoint.COVER_CYCLES_MAX) return error.WindowFull;
                    cycles += 1;
                    _ = s.volume().vt.cycleCheckpoint(s.volume().ctx) catch return error.Io;
                    continue;
                },
                error.OutOfMemory => return error.OutOfMemory,
                error.ValueTooLarge, error.Io, error.Corrupt => return error.Io,
            };
            return;
        }
    }

    fn set0(self: *WirePlane) *@import("bind.zig").AppenderSet {
        return self.set.volumes[0].sym.?;
    }

    // ---- QuotaPlane host seams & TREE_CONTROL boot loader ----

    fn readQuotaBlockSize(gpa: Allocator, be0: *KvBackend) u64 {
        const default_bs: u64 = @import("../../data/layout.zig").DEFAULT_CHUNK;
        const raw = (be0.lookup(gpa, key.TREE_CONTROL, set_config.CONTROL_KEY) catch return default_bs) orelse return default_bs;
        defer gpa.free(raw);
        var cfg = set_config.decode(gpa, raw, null) catch return default_bs;
        defer cfg.deinit(gpa);
        return if (cfg.block_size != 0) cfg.block_size else default_bs;
    }

    fn loadQuotaFromControl(self: *WirePlane) !void {
        const be0 = self.set.volumes[0];
        const m = &(self.quota.qmt orelse return);

        // 1. quota_config
        if (try be0.lookup(self.gpa, key.TREE_CONTROL, cr.quotaConfigKey().slice())) |raw| {
            defer self.gpa.free(raw);
            if (cr.QuotaConfigRecord.decode(raw)) |rec| {
                self.quota.applyLoadedConfig(.{
                    .enforced_mask = rec.enforced_mask,
                    .statfs_project = rec.statfs_project,
                    .config_gen = rec.config_gen,
                    .grant_unit_bytes = rec.grant_unit_bytes,
                    .grant_unit_inodes = rec.grant_unit_inodes,
                    .sync_interval_ms = rec.sync_interval_ms,
                });
            } else |_| {}
        }

        // 2. quota_limit
        {
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            const r = cr.rangeOf(.quota_limit);
            try be0.range(self.gpa, key.TREE_CONTROL, r.start.slice(), r.end.slice(), std.math.maxInt(usize), &kvs);
            for (kvs.items) |kv| {
                const dk = cr.quotaKeyOf(kv.key) orelse continue;
                const qt = quota_types.QuotaType.fromU8(dk.qtype) orelse continue;
                const rec = cr.QuotaLimitRecord.decode(kv.value) catch continue;
                try m.loadLimit(.{ .qtype = qt, .id = dk.id }, .{
                    .bytes_soft = rec.bytes_soft,
                    .bytes_hard = rec.bytes_hard,
                    .inodes_soft = rec.inodes_soft,
                    .inodes_hard = rec.inodes_hard,
                });
            }
        }

        // 3. quota_usage
        {
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            const r = cr.rangeOf(.quota_usage);
            try be0.range(self.gpa, key.TREE_CONTROL, r.start.slice(), r.end.slice(), std.math.maxInt(usize), &kvs);
            for (kvs.items) |kv| {
                const dk = cr.quotaKeyOf(kv.key) orelse continue;
                const qt = quota_types.QuotaType.fromU8(dk.qtype) orelse continue;
                const rec = cr.QuotaUsageRecord.decode(kv.value) catch continue;
                try m.loadUsage(.{ .qtype = qt, .id = dk.id }, .{
                    .bytes = rec.bytes_used,
                    .inodes = rec.inodes_used,
                });
            }
        }

        // 4. quota_ckpt
        {
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            const r = cr.rangeOf(.quota_ckpt);
            try be0.range(self.gpa, key.TREE_CONTROL, r.start.slice(), r.end.slice(), std.math.maxInt(usize), &kvs);
            for (kvs.items) |kv| {
                const ck = cr.quotaCkptOf(kv.key) orelse continue;
                const rec = cr.QuotaCkptRecord.decode(kv.value) catch continue;
                try m.loadCkpt(ck.appender_id, ck.vol_idx, rec.last_seq);
            }
        }

        // 5. Fold any kind-10 journal deltas retained across mount bring-up replay strictly above ckpt.
        for (self.set.volumes) |be| {
            const kept = be.keptQuotaDeltas();
            if (kept.len == 0) continue;
            const df = try self.gpa.alloc(quota_service.DeadQuotaFrame, kept.len);
            defer self.gpa.free(df);
            for (kept, df) |*k, *out| {
                out.* = .{ .seq = k.seq, .key = &k.key, .value = k.valueSlice() };
            }
            try self.quota.foldReplayedFrames(0, be.index, df);
        }
    }

    fn quotaCommitControlFn(ctx: *anyopaque, ops: []const quota_service.ControlOp) anyerror!void {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const recs = try self.gpa.alloc(manager.ControlRecord, ops.len);
        defer self.gpa.free(recs);
        for (ops, recs) |op, *dst| {
            dst.* = switch (op) {
                .put => |p| .{ .put = .{ .key = p.key, .value = p.value } },
                .delete => |dk| .{ .delete = dk },
            };
        }
        try WirePlane.controlEntry(self.set0(), recs, .parking);
    }

    fn quotaCallManagerFn(ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const j = self.joined orelse return error.NotManager;
        return j.js.link.call(req);
    }

    fn quotaCallPeerFn(ctx: *anyopaque, appender_id: u32, req: verbs.Request) errors.Error!verbs.Reply {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const link = self.peers.linkForHolder(appender_id) orelse return error.HolderUnreachable;
        return link.call(link.ctx, req);
    }

    fn quotaRecoverDeadFn(ctx: *anyopaque, appender_id: u32, vol_idx: u16, dead_frames: []const quota_service.DeadQuotaFrame) void {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        self.quota.recoverDeadAppender(appender_id, vol_idx, dead_frames);
    }

    // ---- clocks ----

    fn nowMs() u64 {
        return clock.monotonicNs() / std.time.ns_per_ms;
    }

    fn nowMsFn(_: ?*anyopaque) u64 {
        return nowMs();
    }

    fn isVol0ManagerFn(ctx: ?*anyopaque) bool {
        const self: *WirePlane = @ptrCast(@alignCast(ctx.?));
        return self.set.volumes[0].sym != null;
    }

    /// `join_ladder.JoinRetire` at the ledger volume: the joining pair's
    /// standing death record retired before its page goes Live, once the
    /// predecessor's recovery is settled on every volume (else `Deferred`).
    fn retireJoinerFn(ctx: *anyopaque, identity: page.Identity) manager.VerbError!void {
        const self: *WirePlane = @ptrCast(@alignCast(ctx));
        const m = self.mgr orelse return;
        if (!isVol0ManagerFn(self)) return;
        const id: death_ledger.WriterIdentity = .{ .node_token = identity.node_token, .mount_slot = identity.mount_slot, .writer_id = identity.writer_id };
        if (try m.ledger.retireJoiner(id, m.projection.volumes)) log.warn("cluster wire: JoinAppender by node 0x{x} / mount slot {d} RETIRED the identity's standing death record — the join is its newer incarnation (the predecessor's regions are the recovery's)", .{ identity.node_token, identity.mount_slot });
    }
};

// ---------------------------------------------------------------------------
// The seams over the set.
// ---------------------------------------------------------------------------

/// The member rows' durable home: tree 0 of volume 0, one put/delete per
/// change.
const RowStore = struct {
    plane: *WirePlane,

    fn store(self: *RowStore) shard.RowStore {
        return .{ .ctx = self, .put = &put, .delete = &delete };
    }

    fn put(ctx: ?*anyopaque, k: []const u8, v: []const u8) error{Io}!void {
        const self: *RowStore = @ptrCast(@alignCast(ctx.?));
        WirePlane.controlEntry(self.plane.set0(), &.{.{ .put = .{ .key = k, .value = v } }}, .parking) catch return error.Io;
    }

    fn delete(ctx: ?*anyopaque, k: []const u8) error{Io}!void {
        const self: *RowStore = @ptrCast(@alignCast(ctx.?));
        WirePlane.controlEntry(self.plane.set0(), &.{.{ .delete = k }}, .parking) catch return error.Io;
    }
};

/// Volume 0's tree 0 as the death ledger's store.
const LedgerStore = struct {
    plane: *WirePlane,

    const control_vtable: alloc_lease.ControlStore.VTable = .{ .get = &get, .put = &put, .delete = &delete };

    fn store(self: *LedgerStore) death_ledger.Store {
        return .{ .control = .{ .ctx = self, .vtable = &control_vtable }, .range_ctx = self, .range = &range, .probe = &probe };
    }

    fn get(ctx: *anyopaque, gpa: Allocator, k: []const u8) alloc_lease.StoreError!?[]u8 {
        const self: *LedgerStore = @ptrCast(@alignCast(ctx));
        return self.plane.set.volumes[0].lookup(gpa, key.TREE_CONTROL, k) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Io,
        };
    }

    fn put(ctx: *anyopaque, k: []const u8, v: []const u8, adm: alloc_lease.Admission) alloc_lease.StoreError!void {
        const self: *LedgerStore = @ptrCast(@alignCast(ctx));
        return WirePlane.controlEntry(self.plane.set0(), &.{.{ .put = .{ .key = k, .value = v } }}, adm);
    }

    fn delete(ctx: *anyopaque, k: []const u8, adm: alloc_lease.Admission) alloc_lease.StoreError!void {
        const self: *LedgerStore = @ptrCast(@alignCast(ctx));
        return WirePlane.controlEntry(self.plane.set0(), &.{.{ .delete = k }}, adm);
    }

    fn range(ctx: *anyopaque, gpa: Allocator, start: []const u8, end: []const u8, out: *std.ArrayList(death_ledger.KeyValue)) error{ Io, OutOfMemory }!void {
        const self: *LedgerStore = @ptrCast(@alignCast(ctx));
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer kvs.deinit(gpa);
        self.plane.set.volumes[0].range(gpa, key.TREE_CONTROL, start, end, std.math.maxInt(usize), &kvs) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Io,
        };
        errdefer for (kvs.items) |*kv| kv.deinit(gpa);
        for (kvs.items) |kv| try out.append(gpa, .{ .key = kv.key, .value = kv.value });
        kvs.items.len = 0;
    }

    fn probe(ctx: *anyopaque) bool {
        const self: *LedgerStore = @ptrCast(@alignCast(ctx));
        return !self.plane.set.volumes[0].isFailed();
    }
};

/// The `dir_rename` lease's store over volume 0's tree 0 (a full window
/// is the verb's `Deferred`).
const RenameStore = struct {
    plane: *WirePlane,

    fn store(self: *RenameStore) dir_rename.ControlStore {
        return .{ .ctx = self, .lookup = &lookup, .put = &put, .delete = &delete };
    }

    fn lookup(ctx: *anyopaque, k: []const u8) error{Io}!?cr.DirRename {
        const self: *RenameStore = @ptrCast(@alignCast(ctx));
        const bytes = (self.plane.set.volumes[0].lookup(self.plane.gpa, key.TREE_CONTROL, k) catch return error.Io) orelse return null;
        defer self.plane.gpa.free(bytes);
        return cr.DirRenameWire.decode(bytes) catch error.Io;
    }

    fn put(ctx: *anyopaque, k: []const u8, v: []const u8) error{ Io, Deferred }!void {
        const self: *RenameStore = @ptrCast(@alignCast(ctx));
        WirePlane.controlEntry(self.plane.set0(), &.{.{ .put = .{ .key = k, .value = v } }}, .try_) catch |e| return switch (e) {
            error.WindowFull => error.Deferred,
            else => error.Io,
        };
    }

    fn delete(ctx: *anyopaque, k: []const u8) error{ Io, Deferred }!void {
        const self: *RenameStore = @ptrCast(@alignCast(ctx));
        WirePlane.controlEntry(self.plane.set0(), &.{.{ .delete = k }}, .try_) catch |e| return switch (e) {
            error.WindowFull => error.Deferred,
            else => error.Io,
        };
    }
};

/// The reader side's ack half (`token_cache.RecallSink`; spec §1.7 step
/// 2): the kernel view of a recalled object invalidated through the
/// session's notify seam once the session is up (a recall before it owes
/// no kernel view), and the data plane's read tiers purged of every block
/// key the recalled object's carried `layout` names — before the ack, so
/// the holder's free (and any member's re-mint) of those blocks follows
/// it (`DataPlane.recallPurgeLayout`) — a tree-mapped head's keys are the
/// ones the entry's map window resolves (every binding this mount resolved
/// under the entry). An object with no entry held answers `no_entry` (its
/// entry's exit already purged what it named — `token_cache`'s purge
/// law); a layout that does not decode answers `unmapped`: the census over
/// every foreign key, once per recall. This mount keeps no write-side state the recall could
/// discard (a foreign file's publish ships to its holder), so nothing is
/// ever `dirty_kept` here.
pub const RecallSink = struct {
    /// Optional filesystem hooks invoked on incoming recalls (bound before
    /// the FUSE session starts and cleared before `WirePlane.stop` via
    /// release/acquire on `fs_hooks`).
    pub const FsHooks = struct {
        ctx: *anyopaque,
        on_recall: *const fn (ctx: *anyopaque, object: u64) void,
        on_name: *const fn (ctx: *anyopaque, parent: u64, name: []const u8) void,
    };

    notify: ?tokens.divert.NotifySeam = null,
    /// The data plane whose tiers a recall purges: bound once it is open
    /// (release here, acquire at the recall); a recall before it purges
    /// nothing — no read has deposited yet.
    plane: std.atomic.Value(?*DataPlane) = .init(null),
    fs_hooks: std.atomic.Value(?*const FsHooks) = .init(null),

    pub fn bindSession(self: *RecallSink, seam: tokens.divert.NotifySeam) void {
        self.notify = seam;
    }

    pub fn bindPlane(self: *RecallSink, dp: *DataPlane) void {
        self.plane.store(dp, .release);
    }

    pub fn bindFsHooks(self: *RecallSink, hooks: ?*const FsHooks) void {
        self.fs_hooks.store(hooks, .release);
    }

    pub fn sink(self: *RecallSink) tokens.cache.RecallSink {
        return .{ .ctx = self, .discardLayout = &discardLayout, .purgeCensus = &purgeCensus, .noteRecalled = &noteRecalled, .noteName = &noteName, .noteUnnamed = &noteUnnamed };
    }

    fn discardLayout(ctx: *anyopaque, _: u64, entry: ?*const tokens.cache.Entry) tokens.cache.DiscardVerdict {
        const self: *RecallSink = @ptrCast(@alignCast(ctx));
        const dp = self.plane.load(.acquire) orelse return .{ .discarded = 0 };
        const e = entry orelse return .no_entry;
        // No layout carried: a directory, a symlink, a never-written file —
        // it names no block.
        const value = e.xattr(@import("../../data/layout.zig").LAYOUT_XATTR_NAME) orelse return .{ .discarded = 0 };
        return if (dp.recallPurgeLayout(value, e.map orelse &.{})) |n| .{ .discarded = n } else .unmapped;
    }

    fn purgeCensus(ctx: *anyopaque) void {
        const self: *RecallSink = @ptrCast(@alignCast(ctx));
        const dp = self.plane.load(.acquire) orelse return;
        _ = dp.recallPurgeCensus();
    }

    /// A recalled object's inode: its lease epoch moves (a foreign write
    /// bumps it the way a local admission does — the read cache's grains
    /// filled under the old epoch are stale refusals from here, and a
    /// direct client's layout lease on it drops), then the kernel's view
    /// is invalidated through the session's seam when one is bound.
    fn noteRecalled(ctx: *anyopaque, object: u64) void {
        const self: *RecallSink = @ptrCast(@alignCast(ctx));
        lease_epoch.bump(object);
        if (self.fs_hooks.load(.acquire)) |h| h.on_recall(h.ctx, object);
        const seam = self.notify orelse return;
        var inval: tokens.divert.KernelInvalidator = .{ .notify = seam };
        inval.noteRecalled(object);
    }

    fn noteName(ctx: *anyopaque, parent: u64, name: []const u8) void {
        const self: *RecallSink = @ptrCast(@alignCast(ctx));
        if (self.fs_hooks.load(.acquire)) |h| h.on_name(h.ctx, parent, name);
        const seam = self.notify orelse return;
        var inval: tokens.divert.KernelInvalidator = .{ .notify = seam };
        inval.noteName(parent, name);
    }

    fn noteUnnamed(ctx: *anyopaque) void {
        const self: *RecallSink = @ptrCast(@alignCast(ctx));
        const seam = self.notify orelse return;
        var inval: tokens.divert.KernelInvalidator = .{ .notify = seam };
        inval.noteUnnamed();
    }
};

/// The token holder's records: the set's trees (the FOLDED inode, the
/// carried xattrs in name order, the dentries in cookie order).
pub const SetRecordSource = struct {
    set: *MetaSet,

    pub fn source(self: *SetRecordSource) tokens.table.RecordSource {
        return .{ .ctx = self, .inode = &inode, .xattrs = &xattrs, .dentries = &dentries, .blockMap = &blockMap };
    }

    fn blockMap(ctx: *anyopaque, arena: Allocator, object: u64, from: u32, max: usize, out: *std.ArrayList(record.MapRecordView)) tokens.table.SourceError!bool {
        const self: *SetRecordSource = @ptrCast(@alignCast(ctx));
        return tokens.table.blockMapWindow(self.set.gpa, arena, self.set, object, from, max, out);
    }

    fn mapErr(e: meta_set.Error) tokens.table.SourceError {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.Io,
            else => |other| errors.narrow(tokens.table.SourceError, other, "wire_plane.mapErr"),
        };
    }

    fn inode(ctx: *anyopaque, object: u64) tokens.table.SourceError!?record.InodeValue {
        const self: *SetRecordSource = @ptrCast(@alignCast(ctx));
        const bytes = (self.set.lookup(self.set.gpa, key.TREE_INODES, &key.inodeKey(object)) catch |e| return mapErr(e)) orelse return null;
        defer self.set.gpa.free(bytes);
        return record.InodeValue.decode(bytes) catch return error.Corrupt;
    }

    fn xattrs(ctx: *anyopaque, arena: Allocator, object: u64, out: *std.ArrayList(tokens.table.XattrRec)) tokens.table.SourceError!void {
        const self: *SetRecordSource = @ptrCast(@alignCast(ctx));
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(self.set.gpa, &kvs);
        const start = key.xattrKey(object, 0, 0);
        const end = key.xattrKey(object, key.HASH56_MAX, std.math.maxInt(u8));
        self.set.range(self.set.gpa, key.TREE_XATTRS, &start, &end, std.math.maxInt(usize), &kvs) catch |e| return mapErr(e);
        for (kvs.items) |kv| {
            const x = record.XattrValue.decode(kv.value) catch return error.Corrupt;
            if (!tokens.table.isCarriedXattr(x.name)) continue;
            try out.append(arena, .{ .name = try arena.dupe(u8, x.name), .value = try arena.dupe(u8, x.value) });
        }
        std.mem.sort(tokens.table.XattrRec, out.items, {}, struct {
            fn lt(_: void, a: tokens.table.XattrRec, b: tokens.table.XattrRec) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
    }

    fn dentries(ctx: *anyopaque, arena: Allocator, object: u64, after: u64, max: usize, out: *std.ArrayList(tokens.table.DirRec)) tokens.table.SourceError!bool {
        const self: *SetRecordSource = @ptrCast(@alignCast(ctx));
        // Seek directly to the first dentry key strictly after `after` and read
        // at most `max + 1` records (O(log N + max)) instead of scanning the
        // whole directory tree.
        const max_suffix = key.dentryKeySuffix(key.HASH54_MAX, std.math.maxInt(u8));
        const next_cookie = after +| 1;
        const start = if (next_cookie <= key.READDIR_COOKIE_BIAS)
            key.dentryKey(object, 0, 0)
        else blk: {
            const next_payload = next_cookie - key.READDIR_COOKIE_BIAS;
            if (next_payload > max_suffix) return false;
            break :blk key.dentryKey(object, next_payload >> @bitSizeOf(u8), @truncate(next_payload));
        };
        const end = key.dentryKey(object, key.HASH54_MAX, std.math.maxInt(u8));
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(self.set.gpa, &kvs);
        self.set.range(self.set.gpa, key.TREE_DENTRIES, &start, &end, max +| 1, &kvs) catch |e| return mapErr(e);
        var n: usize = 0;
        for (kvs.items) |kv| {
            const dk = key.DentryKey.decode(kv.key) catch return error.Corrupt;
            const cookie = key.encodeReaddirCookie(dk.hash54(), dk.collSeq());
            if (cookie <= after) continue;
            if (n == max) return true;
            const dv = record.DentryValue.decode(kv.value) catch return error.Corrupt;
            try out.append(arena, .{ .cookie = cookie, .child_ino = dv.child_ino, .file_type = dv.file_type, .name = try arena.dupe(u8, dv.name) });
            n += 1;
        }
        return false;
    }
};

/// The holder's lease oracle: on the manager a client id is a member's
/// token id (`clientIdOf`), its verdict the shard's three-valued
/// liveness; on a joiner the manager's client is `live` while this
/// mount's own lease is (the manager IS the owner — its death parks this
/// mount), every other client `unknown` (their liveness is the owner's
/// word, judged at the recall deadline).
const LeaseOracle = struct {
    plane: *WirePlane,

    fn oracle(self: *LeaseOracle) tokens.table.LeaseOracle {
        return .{ .ctx = self, .verdict = &verdict, .remaining = &remaining };
    }

    /// The roster's member under `client`, copied under the owner's lock.
    fn find(self: *LeaseOracle, client: tokens.table.ClientId) ?shard.MemberState {
        const m = self.plane.mgr orelse return null;
        return m.owner.memberWhere(tokens.table.ClientId, client, clientIdOf);
    }

    /// The owner's word on a member's lease — ONE law for the token
    /// holder's recalls and the parked guard scopes' sweep: the roster on
    /// the manager; on a joiner the manager's own lease is this member's
    /// (the manager cannot be evicted by anyone this member hears from),
    /// every other member's is the owner's census as the beat last saw it
    /// (`since_ns`: the instant the client was last known to be in
    /// contact — a census older than it cannot call its silence a death).
    fn word(self: *LeaseOracle, client: tokens.table.ClientId, since_ns: u64, now_ns: u64) tokens.table.LeaseVerdict {
        if (self.plane.joined) |j| {
            if (client == clientIdOf(shard.writerMemberId(j.js.manager_identity))) return if (JoinedHalf.selfLive(j, now_ns)) .live else .expired;
            return j.census.verdict(client, since_ns, now_ns);
        }
        const ms = self.find(client) orelse return .unknown;
        return if (WirePlane.nowMs() < ms.deadline_ms) .live else .expired;
    }

    /// The token lane's verdict: `since_ns` is the client's last grant
    /// ask (`now` for an ask in hand — a census that does not list an
    /// asking client is older than its join: unknown, never a refusal); a
    /// census newer than a reader's last ask that does not list it is its
    /// eviction, so a recall to a corpse completes at the census instead
    /// of the 45 s deadline.
    fn verdict(ctx: ?*anyopaque, client: tokens.table.ClientId, since_ns: u64, now_ns: u64) tokens.table.LeaseVerdict {
        const self: *LeaseOracle = @ptrCast(@alignCast(ctx.?));
        return self.word(client, since_ns, now_ns);
    }

    /// The parked guard scopes' face (`xv.guards.Liveness`): a scope's
    /// client was in contact when it parked; the roster not listing it on
    /// the manager, or a census newer than the scope not listing it on a
    /// joiner, is its eviction — the scope goes with the lease (§5.9).
    fn guardLiveness(self: *LeaseOracle) xv.guards.Liveness {
        return .{ .ctx = self, .verdict = &guardVerdict };
    }

    fn guardVerdict(ctx: *anyopaque, client: u64, since_ns: u64, now_ns: u64) xv.guards.Verdict {
        const self: *LeaseOracle = @ptrCast(@alignCast(ctx));
        if (self.plane.mgr) |m| if (self.find(client) == null) {
            return if (m.owner.graceOpenForReassert(WirePlane.nowMs())) .unknown else .dead;
        };
        return switch (self.word(client, since_ns, now_ns)) {
            .live => .live,
            .expired => .dead,
            .unknown => .unknown,
        };
    }

    fn remaining(ctx: ?*anyopaque, client: tokens.table.ClientId, _: u64) ?u64 {
        const self: *LeaseOracle = @ptrCast(@alignCast(ctx.?));
        const ms = self.find(client) orelse return null;
        const now = WirePlane.nowMs();
        return if (ms.deadline_ms > now) (ms.deadline_ms - now) * std.time.ns_per_ms else 0;
    }
};

/// A member's token client id: hash64 of its 16 B member id (a reader's id
/// is random, a writer's is its stable identity; both hash injectively
/// enough for a table keyed per holder).
pub fn clientIdOf(id: shard.MemberId) tokens.table.ClientId {
    return checksum.hash64(&id);
}

/// The dialled links to this daemon's peers, ONE session per peer, bound
/// lazily off durable/derived state: by HOLDER appender id (the divert's
/// and the cross-owner plane's step sessions — the endpoint from the
/// manager's RAM table here, `ResolveEndpoint` over the wire on a joiner;
/// holder 0 is the manager's listener) and by token CLIENT id (the
/// holder's recall push — the member's declared endpoint on the manager;
/// the manager's listener on a joiner). A peer with no endpoint is
/// `unreachable_`. Every link re-resolves its peer's endpoint off the same
/// state before each (re)dial (`joined.EndpointResolver`), and the death
/// fan-out retires a dead member's session at once: a same-node successor
/// — the same appender id and client id at a new ephemeral port — is
/// reached at its first contact, never at the dead incarnation's port.
const PeerLinks = struct {
    plane: *WirePlane,
    lock: Io.Mutex = .init,
    by_holder: std.AutoHashMapUnmanaged(u32, *Peer) = .empty,
    by_client: std.AutoHashMapUnmanaged(tokens.table.ClientId, *Peer) = .empty,

    /// One peer's link with the key its endpoint is re-resolved by.
    const Peer = struct {
        links: *PeerLinks,
        key: union(enum) { holder: u32, client: tokens.table.ClientId },
        link: joined.SharedLink,

        fn resolveFn(ctx: *anyopaque) ?endpoint.EndpointWire {
            const self: *Peer = @ptrCast(@alignCast(ctx));
            return switch (self.key) {
                .holder => |h| self.links.holderEndpoint(h),
                .client => |c| self.links.clientEndpoint(c),
            };
        }

        fn destroy(self: *Peer) void {
            self.link.deinit();
            self.links.plane.gpa.destroy(self);
        }
    };

    fn deinit(self: *PeerLinks) void {
        var it = self.by_holder.valueIterator();
        while (it.next()) |p| p.*.destroy();
        self.by_holder.deinit(self.plane.gpa);
        var ic = self.by_client.valueIterator();
        while (ic.next()) |p| p.*.destroy();
        self.by_client.deinit(self.plane.gpa);
    }

    fn count(self: *PeerLinks) usize {
        self.lock.lockUncancelable(self.plane.io);
        defer self.lock.unlock(self.plane.io);
        return self.by_holder.count() + self.by_client.count();
    }

    fn secret(self: *PeerLinks) wire_auth.Secret {
        const be0 = self.plane.set.volumes[0];
        if (be0.joined) |js| return js.secret;
        return readEnrollSecret(self.plane.gpa, be0) catch @splat(0);
    }

    fn create(self: *PeerLinks, k: @FieldType(Peer, "key"), ep: endpoint.EndpointWire) ?*Peer {
        const p = self.plane.gpa.create(Peer) catch return null;
        p.* = .{ .links = self, .key = k, .link = joined.SharedLink.init(self.plane.gpa, self.plane.io, ep, self.secret(), self.plane.identity) };
        // Holder 0 on a joiner is the manager. Its resolver is the
        // membership endpoint (a RAM word). Rechecking it while the
        // session stands retires a socket whose peer was SIGSTOPped:
        // the token plane otherwise keeps pinging that port after the
        // membership link has moved (decision 0004 §8.2 F1). A manager's
        // own holder-0 link stays resolve-on-dial (that resolve is the
        // RAM table under the verbs lock). Any other holder stays
        // resolve-on-dial too: a live recheck of those is a wire call.
        const recheck_holder0 = switch (k) {
            .holder => |h| h == MANAGER_HOLDER and self.plane.set.volumes[0].joined != null,
            .client => false,
        };
        p.link.resolver = .{ .ctx = p, .resolve = &Peer.resolveFn, .recheck_while_live = recheck_holder0 };
        return p;
    }

    /// The death fan-out: the evicted member's session (its token client
    /// link, and every holder link at the same listener — one listener
    /// per daemon serves both roles) retired now; the next contact
    /// re-resolves and dials the successor's port.
    fn forgetMember(self: *PeerLinks, client: tokens.table.ClientId) void {
        self.lock.lockUncancelable(self.plane.io);
        defer self.lock.unlock(self.plane.io);
        const p = self.by_client.get(client) orelse return;
        const ep = p.link.endpointNow();
        p.link.invalidate();
        joined.stats.peer_links_invalidated.inc();
        var it = self.by_holder.valueIterator();
        while (it.next()) |h| {
            if (h.*.link.endpointNow().eql(ep)) {
                h.*.link.invalidate();
                joined.stats.peer_links_invalidated.inc();
            }
        }
    }

    /// A departed member's listener: every holder link at it (and its
    /// token client link) retired now; the holders it served are
    /// appended to `out` (the reader planes to drop).
    fn retireListener(self: *PeerLinks, ep: endpoint.EndpointWire, out: *std.ArrayList(u32)) Allocator.Error!void {
        self.lock.lockUncancelable(self.plane.io);
        defer self.lock.unlock(self.plane.io);
        var it = self.by_holder.iterator();
        while (it.next()) |e| {
            if (!e.value_ptr.*.link.endpointNow().eql(ep)) continue;
            e.value_ptr.*.link.invalidate();
            joined.stats.peer_links_invalidated.inc();
            try out.append(self.plane.gpa, e.key_ptr.*);
        }
        var ic = self.by_client.valueIterator();
        while (ic.next()) |p| if (p.*.link.endpointNow().eql(ep)) {
            p.*.link.invalidate();
            joined.stats.peer_links_invalidated.inc();
        };
    }

    /// The endpoint of `holder`'s listener.
    fn holderEndpoint(self: *PeerLinks, holder: u32) ?endpoint.EndpointWire {
        const be0 = self.plane.set.volumes[0];
        if (be0.joined) |js| {
            if (holder == js.appenderId()) return null;
            if (holder == 0) return js.managerEndpoint();
            return js.resolveEndpoint(holder) catch null;
        }
        const s = be0.sym orelse return null;
        const rep = s.manager.resolveEndpoint(.{ .appender_id = holder }) catch return null;
        const ep = rep.endpoint orelse return null;
        if (ep.len != @sizeOf(endpoint.EndpointWire)) return null;
        return std.mem.bytesToValue(endpoint.EndpointWire, ep.bytes[0..@sizeOf(endpoint.EndpointWire)]);
    }

    /// The listener of the member whose token client id is `client`: the
    /// owner's roster on the manager; on a joiner the manager's listener
    /// for the manager's own id, the owner's CENSUS over the wire for any
    /// other member (a reader of this holder's slots declared its
    /// listener at its join; the push of its recall needs it).
    fn clientEndpoint(self: *PeerLinks, client: tokens.table.ClientId) ?endpoint.EndpointWire {
        const be0 = self.plane.set.volumes[0];
        if (be0.joined) |js| {
            if (client == clientIdOf(shard.writerMemberId(js.manager_identity))) return js.managerEndpoint();
            return self.clientEndpointByCensus(js, client);
        }
        const m = self.plane.mgr orelse return null;
        const ms = m.owner.memberWhere(tokens.table.ClientId, client, clientIdOf) orelse return null;
        return if (ms.endpoint.isNone()) null else ms.endpoint;
    }

    fn clientEndpointByCensus(self: *PeerLinks, js: *joined.JoinedSet, client: tokens.table.ClientId) ?endpoint.EndpointWire {
        _ = self;
        var cursor: u64 = 0;
        while (true) {
            const rep = js.link.call(.{ .census = .{ .cursor = cursor, .limit = verbs.CENSUS_PAGE_MAX, .reserved = 0 } }) catch return null;
            const pg = rep.census;
            var rows = pg.rows();
            while (rows.next()) |row| {
                if (clientIdOf(row.head.id) != client) continue;
                if (row.head.endpoint.isNone()) return null;
                return row.head.endpoint;
            }
            if (pg.head.has_next == 0) return null;
            cursor = pg.head.next;
        }
    }

    pub fn linkForHolder(self: *PeerLinks, holder: u32) ?tokens.cache.Link {
        self.lock.lockUncancelable(self.plane.io);
        defer self.lock.unlock(self.plane.io);
        if (self.by_holder.get(holder)) |p| return p.link.tokenLink();
        const ep = self.holderEndpoint(holder) orelse return null;
        const p = self.create(.{ .holder = holder }, ep) orelse return null;
        self.by_holder.put(self.plane.gpa, holder, p) catch {
            p.destroy();
            return null;
        };
        return p.link.tokenLink();
    }

    fn linkForClient(ctx: *anyopaque, client: tokens.table.ClientId) ?tokens.cache.Link {
        const self: *PeerLinks = @ptrCast(@alignCast(ctx));
        self.lock.lockUncancelable(self.plane.io);
        defer self.lock.unlock(self.plane.io);
        if (self.by_client.get(client)) |p| return p.link.tokenLink();
        const ep = self.clientEndpoint(client) orelse return null;
        const p = self.create(.{ .client = client }, ep) orelse return null;
        self.by_client.put(self.plane.gpa, client, p) catch {
            p.destroy();
            return null;
        };
        return p.link.tokenLink();
    }

    fn peers(self: *PeerLinks) tokens.divert.Peers {
        return .{ .ctx = self, .linkFor = &linkForClient };
    }

    /// The cross-owner plane's step sessions (`xv.set_bind.Dialer`).
    pub fn xvDialer(self: *PeerLinks) xv.set_bind.Dialer {
        return .{ .ctx = self, .linkFor = &xvLinkFor, .onOffer = &xvOnOffer, .livePeers = &xvLivePeers };
    }

    fn xvLinkFor(ctx: *anyopaque, holder: u32) ?xv.ops.Link {
        const self: *PeerLinks = @ptrCast(@alignCast(ctx));
        return self.linkForHolder(holder);
    }

    fn xvOnOffer(ctx: *anyopaque, slot: u16, holder: u32) void {
        const self: *PeerLinks = @ptrCast(@alignCast(ctx));
        self.plane.onOfferHint(slot, holder);
    }

    fn xvLivePeers(ctx: *anyopaque, out: []u32) []u32 {
        const self: *PeerLinks = @ptrCast(@alignCast(ctx));
        const be0 = self.plane.set.volumes[0];
        if (be0.sym) |s| return s.manager.liveAppenders(out);
        var n: usize = 0;
        const me: ?u32 = if (be0.joined) |js| js.appenderId() else null;
        if (me != null and me.? != 0 and n < out.len) {
            out[n] = 0;
            n += 1;
        }
        self.lock.lockUncancelable(self.plane.io);
        defer self.lock.unlock(self.plane.io);
        var it = self.by_holder.keyIterator();
        while (it.next()) |k| {
            if (n == out.len) break;
            if (me != null and k.* == me.?) continue;
            if (std.mem.indexOfScalar(u32, out[0..n], k.*) != null) continue;
            out[n] = k.*;
            n += 1;
        }
        return out[0..n];
    }
};

/// A foreign file's layout record off its holder's token through `divert`
/// (the data plane's `ForeignLayout` face on every posture): `.local` for
/// a slot this mount reads itself, `.gone` for an object its holder no
/// longer has, else the size and the layout xattr record.
pub fn foreignLayoutOf(divert: *tokens.Divert, io: Io, gpa: Allocator, ino: u64) errors.Error!@import("../../data/plane.zig").DataPlane.ForeignLayout.Verdict {
    // A try-only read (`WarmLadder.probeRead` / `resolveDirectLeg` on the FUSE
    // drain worker thread, off a fiber) never asks a holder or parks on
    // `token_cache`: demote to a handler lane fiber.
    if (node_cache.try_only and divert.isForeign(ino)) return error.WouldBlock;
    const served = (divert.serve(io, ino, .{ .records = true }) catch |e| return tokens.divert.coreError(e)) orelse return .local;
    defer served.release(io);
    const e = served.entry orelse return .gone;
    var layout_rec: ?[]u8 = null;
    for (e.xattrs) |x| if (std.mem.eql(u8, x.name, @import("../../data/layout.zig").LAYOUT_XATTR_NAME)) {
        // The record's wire shape is the xattr VALUE record (name +
        // value) the store holds: re-encoded for the layout decoder.
        const v = record.XattrValue{ .name = x.name, .value = x.value };
        layout_rec = v.encodeAlloc(gpa) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.InputOutput,
        };
        break;
    };
    return .{ .foreign = .{ .size = e.attrs.size, .flags = e.attrs.flags, .write_epoch = e.write_epoch, .layout = layout_rec } };
}

/// The record resolving `block` of foreign tree-mapped file `ino`, off the
/// map window its holder's token carries (fetched from `block` on a miss).
pub fn foreignMapRecordOf(divert: *tokens.Divert, io: Io, gpa: Allocator, ino: u64, block: u32) errors.Error!@import("../../data/plane.zig").DataPlane.ForeignLayout.MapVerdict {
    if (node_cache.try_only and divert.isForeign(ino)) return error.WouldBlock;
    const served = (divert.serve(io, ino, .{ .records = true, .map = true, .after = block }) catch |e| return tokens.divert.coreError(e)) orelse return .local;
    defer served.release(io);
    const e = served.entry orelse return .hole;
    const r = e.mapRecordFor(block) orelse return .hole;
    return .{ .record = .{ .index = r.index, .value = gpa.dupe(u8, r.value) catch return error.OutOfMemory } };
}

/// The token service's resolver over the set: a slot this process leases
/// (every slot of a volume it manages whose lease is its own) is local;
/// another appender's lease names the holder. On a JOINER an unleased
/// slot is the MANAGER's (it maintains every unleased tree; a lessee
/// since answers `NotHolder{current}`, followed once through `refresh`'s
/// `ResolveSlot`), never a local read of the projection.
const LocalResolver = struct {
    plane: *WirePlane,

    fn resolver(self: *LocalResolver) tokens.divert.Resolver {
        return .{ .ctx = self, .homeOf = &homeOf, .isForeign = &isForeignSlotFn, .refresh = &refresh, .dial = &dial };
    }

    fn isForeignSlotFn(ctx: *anyopaque, slot: u16) bool {
        const self: *LocalResolver = @ptrCast(@alignCast(ctx));
        const be = self.plane.set.volumeOfSlot(slot);
        if (!be.slots.armed) return false;
        if (be.slots.cache.isForeignSlot(slot)) return true;
        return be.joined != null and !be.slots.table.view(slot).leasedBy(be.slots.me);
    }

    fn homeOf(ctx: *anyopaque, slot: u16) tokens.divert.Home {
        const self: *LocalResolver = @ptrCast(@alignCast(ctx));
        const be = self.plane.set.volumeOfSlot(slot);
        if (!be.slots.armed) return .local;
        return switch (be.slots.cache.stepHome(slot)) {
            .local => blk: {
                if (be.joined != null and !be.slots.table.view(slot).leasedBy(be.slots.me)) break :blk .{ .foreign = .{ .holder = 0, .identity = 0 } };
                break :blk .local;
            },
            // The holder's token identity is its appender id on this
            // volume (what a joiner's divert dials by; the reader side
            // keys its planes on the same word).
            .foreign => |f| .{ .foreign = .{ .holder = f.holder, .identity = f.holder } },
            .unreachable_ => |u| .{ .unreachable_ = .{ .holder = u.holder } },
        };
    }

    /// After a `NotHolder{current}`: a joiner asks the manager, the
    /// manager re-reads its own table.
    fn refresh(ctx: *anyopaque, slot: u16, _: u32) tokens.divert.Home {
        const self: *LocalResolver = @ptrCast(@alignCast(ctx));
        const be = self.plane.set.volumeOfSlot(slot);
        if (be.joined) |js| {
            _ = be.slots.cache.resolveViaManager(.{ .ctx = &js.link, .call = &joined.SharedLink.callFn }, be.index, slot) catch {};
        }
        return homeOf(ctx, slot);
    }

    fn dial(ctx: *anyopaque, _: tokens.table.ClientId, holder: u32) ?tokens.cache.Link {
        const self: *LocalResolver = @ptrCast(@alignCast(ctx));
        return self.plane.peers.linkForHolder(holder);
    }
};

fn readEnrollSecret(gpa: Allocator, be0: *KvBackend) StartError!wire_auth.Secret {
    const bytes = (be0.lookup(gpa, key.TREE_CONTROL, wire_auth.ENROLL_KEY) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Io,
    }) orelse return error.EnrollMissing;
    defer gpa.free(bytes);
    return wire_auth.decodeEnroll(bytes) catch error.EnrollMissing;
}

// ---------------------------------------------------------------------------
// Tests (Linux; a file-backed symmetric volume under /build/tmp): the plane
// over a real backend, dialled over real TCP.
// ---------------------------------------------------------------------------

const testing = std.testing;
const dlm = @import("../dlm.zig");
const dialer = @import("../../wire/dialer.zig");
const join = @import("join.zig");
const node_seq = @import("../node_seq.zig");
const slots_acquire = @import("slots/acquire.zig");

const DevicePages = struct {
    be: *KvBackend,

    fn reader(self: *DevicePages) join_ladder.PageReader {
        return .{ .ctx = self, .read = &read };
    }

    fn read(ctx: *anyopaque, offset: u64, out: *[page.PAGE_LEN]u8) error{Io}!void {
        const self: *DevicePages = @ptrCast(@alignCast(ctx));
        const img = self.be.dev.readRange(self.be.gpa, offset, page.PAGE_LEN) catch return error.Io;
        defer self.be.gpa.free(img);
        @memcpy(out, img[0..page.PAGE_LEN]);
    }
};

const TestPoison = struct {
    fn poison(_: ?*anyopaque, _: []const u8) void {}
    fn sink() membership.park_reclaim.PoisonSink {
        return .{ .ctx = null, .poison = &poison };
    }
};

fn joinerIdentity() verbs.WireIdentity {
    return .{ .node_token = 0xB0B0, .writer_id = 77, .mount_slot = 0x5002, .reserved = 0 };
}

test "linux: the daemon's wire plane over a real symmetric set — the listener up, the endpoint in the RAM table AND as the durable endpoint:{0} record; a second process's joiner dials it over TCP, JoinAppender + AcquireSlots + a first touch + PublishRoots land, its membership join makes it a member with a durable member row, the clean leave frees its region; a remount re-publishes the endpoint and finds no member" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "wire-plane", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    const pubs0 = stats.wire_endpoint_publications.load();
    var ep_text_buf: [ENDPOINT_TEXT_MAX]u8 = undefined;
    var ep_text_len: usize = 0;
    {
        const set = try s.open();
        defer set.close();
        var locks = try dlm.Manager.init(gpa, 64);
        defer locks.deinit();
        const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
        defer bound.destroy(gpa);
        const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
        var plane_live = true;
        defer if (plane_live) plane.stop();
        try testing.expect(plane.advertised.port != 0);
        try testing.expectEqual(@as(u64, 1), stats.wire_listener_up.load());
        try testing.expectEqual(pubs0 + 1, stats.wire_endpoint_publications.load());
        @memcpy(ep_text_buf[0..plane.endpointText().len], plane.endpointText());
        ep_text_len = plane.endpointText().len;
        // The two homes of the endpoint agree.
        const be0 = set.volumes[0];
        const rep = try be0.sym.?.manager.resolveEndpoint(.{ .appender_id = 0 });
        try testing.expectEqual(@sizeOf(endpoint.EndpointWire), rep.endpoint.?.len);
        try testing.expect(std.mem.bytesToValue(endpoint.EndpointWire, rep.endpoint.?.bytes[0..@sizeOf(endpoint.EndpointWire)]).eql(plane.advertised));
        const durable = (try be0.lookup(gpa, key.TREE_CONTROL, cr.endpointKey(0).slice())).?;
        defer gpa.free(durable);
        const dec = try cr.EndpointRecordWire.decode(durable);
        try testing.expectEqual(plane.advertised.port, dec.port);
        try testing.expectEqual(plane.advertised.family, dec.family);

        // The joiner: another process's shape — a dialled TCP client.
        var client = dialer.Client.init(gpa, s.io(), plane.advertised, meta_set.TestSet.secret, joinerIdentity());
        defer client.deinit();
        var tl: join_ladder.TcpLink = .{ .client = &client };
        var pages: DevicePages = .{ .be = be0 };
        var wire: join_ladder.ManagerWire = .{ .gpa = gpa, .link = tl.link(), .volume = 0, .identity = joinerIdentity(), .pages = pages.reader() };
        var joiner = join_ladder.Joiner.init(gpa, &wire);
        defer joiner.deinit();
        const ident: page.Identity = .{ .node_token = joinerIdentity().node_token, .mount_slot = joinerIdentity().mount_slot, .writer_id = joinerIdentity().writer_id };
        try joiner.joinRegion(.{ .identity = ident, .volume_base = node_seq.nodeSeqBase(be0.sb.uuid), .grain = be0.dev.mode.grain(), .ring0_head = be0.core.headPos() });
        try testing.expectEqual(@as(u32, 1), joiner.appenderId());
        try testing.expectEqual(@as(usize, 2), try joiner.acquireRotor(2));
        const t = try joiner.firstTouch(60_000);
        try testing.expect(t == .granted);
        try testing.expect(be0.slots.table.view(60_000).leasedBy(1));
        // The native slot is the manager's: a touch of it is SlotBusy.
        const busy = try joiner.firstTouch(0);
        try testing.expect(busy == .busy);
        try testing.expectEqual(@as(u32, 0), busy.busy.holder);
        // Membership: the joiner is a member of this daemon's shard with a
        // durable row; the cadence evicts nothing while it beats.
        var gate = membership.park_reclaim.ParkGate.arm(s.io(), 0, membership.park_reclaim.tParkMaxMs(46_500, plane.mgr.?.owner.clocks.grace_ms));
        var member: shard.Member = .{ .gpa = gpa, .id = shard.writerMemberId(joinerIdentity()), .role = .writer, .link = tl.link(), .pid = 4242, .boot = @splat(1), .endpoint = .none, .pr_key = 0, .mount = "/mnt-b", .gate = &gate, .poison = TestPoison.sink(), .carriage = joiner.carriageSink() };
        const now = clock.monotonicNs() / std.time.ns_per_ms;
        try testing.expectEqual(shard.Member.JoinOutcome.granted, member.join(now, null));
        try testing.expectEqual(@as(usize, 1), plane.mgr.?.owner.memberCount());
        try testing.expectEqual(shard.Liveness.live, plane.mgr.?.owner.liveness(member.id, now));
        const row = (try be0.lookup(gpa, key.TREE_CONTROL, cr.memberKey(.{ .node_token = joinerIdentity().node_token, .mount_slot = joinerIdentity().mount_slot }).slice())).?;
        defer gpa.free(row);
        try testing.expectEqual(@as(u32, 4242), (try shard.MemberRow.decode(row)).pid);
        plane.tick();
        try testing.expectEqual(@as(usize, 1), plane.mgr.?.owner.memberCount());
        // The renewal beat over the wire: idle before the cadence, renewed
        // at it (the shard's deadline moves; nothing is evicted).
        try testing.expectEqual(shard.TickVerdict.idle, member.tick(now + 1, 0));
        const renewals0 = shard.stats.membership_renewals.load();
        try testing.expectEqual(shard.TickVerdict.renewed, member.tick(now + plane.mgr.?.owner.clocks.renew_ms + 1, 0));
        try testing.expectEqual(renewals0 + 1, shard.stats.membership_renewals.load());
        try testing.expectEqual(shard.Liveness.live, plane.mgr.?.owner.liveness(member.id, now + plane.mgr.?.owner.clocks.renew_ms + 1));
        // The token holder's lease oracle sees the member as live.
        try testing.expectEqual(tokens.table.LeaseVerdict.live, plane.oracle.oracle().verdict(plane.oracle.oracle().ctx, clientIdOf(member.id), 0, 0));
        // The clean leave: the region Free, the member gone, its row deleted.
        try member.leave();
        for (joiner.leased.items) |l| {
            // A lessee's release words floor strictly above tree 0's record
            // (the departing ring's frontier; a never-written slot's is the
            // grant's word + 1).
            const rec_bytes = (try be0.lookup(gpa, key.TREE_CONTROL, cr.slotStateKey(l.slot).slice())).?;
            defer gpa.free(rec_bytes);
            const rec = try cr.SlotStateWire.decode(rec_bytes);
            try testing.expect(!try wire.releaseSlot(joiner.appenderId(), l.slot, l.g, .{ .root = rec.root, .cursor = rec.cursor + 1, .extents = rec.slot_tree_extents, .seq_floor = rec.seq_floor + 1 }, &.{}));
            try testing.expectEqual(@import("slots/lease_table.zig").State.unleased, be0.slots.table.view(l.slot).state);
        }
        joiner.leased.items.len = 0;
        const left = try joiner.leave();
        try testing.expect(!left.already);
        try testing.expectEqual(@as(usize, 0), plane.mgr.?.owner.memberCount());
        try testing.expect((try be0.lookup(gpa, key.TREE_CONTROL, cr.memberKey(.{ .node_token = joinerIdentity().node_token, .mount_slot = joinerIdentity().mount_slot }).slice())) == null);
        const p1 = (try be0.sym.?.manager.readPageOf(1)).?;
        try testing.expectEqual(page.State.free, p1.state);
        plane.stop();
        plane_live = false;
        try testing.expectEqual(@as(u64, 0), stats.wire_listener_up.load());
    }
    // The remount: a fresh ephemeral port re-publishes the record; the
    // shard arms with an EMPTY roster (the clean leave deleted the row).
    {
        const set = try s.open();
        defer set.close();
        var locks = try dlm.Manager.init(gpa, 64);
        defer locks.deinit();
        const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
        defer bound.destroy(gpa);
        const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
        defer plane.stop();
        try testing.expectEqual(pubs0 + 2, stats.wire_endpoint_publications.load());
        try testing.expectEqual(@as(u64, 0), plane.mgr.?.owner.graceRemainingMs(WirePlane.nowMs()));
        try testing.expect(!std.mem.eql(u8, ep_text_buf[0..ep_text_len], plane.endpointText()));
    }
}

/// Incarnation 1 of the merged-set rows: the manager's plane up, one TCP
/// joiner under `who` puts its page Live (JoinAppender) and, when
/// `member`, joins the home shard; then the manager stops and closes with
/// the joiner never leaving — frozen, as far as the successor can tell.
fn liveJoinerThroughRemount(s: *meta_set.TestSet, who: verbs.WireIdentity, member: bool) !void {
    const gpa = testing.allocator;
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    const be0 = set.volumes[0];
    var client = dialer.Client.init(gpa, s.io(), plane.advertised, meta_set.TestSet.secret, who);
    defer client.deinit();
    var tl: join_ladder.TcpLink = .{ .client = &client };
    var pages: DevicePages = .{ .be = be0 };
    var wire: join_ladder.ManagerWire = .{ .gpa = gpa, .link = tl.link(), .volume = 0, .identity = who, .pages = pages.reader() };
    var joiner = join_ladder.Joiner.init(gpa, &wire);
    defer joiner.deinit();
    const ident: page.Identity = .{ .node_token = who.node_token, .mount_slot = who.mount_slot, .writer_id = who.writer_id };
    try joiner.joinRegion(.{ .identity = ident, .volume_base = node_seq.nodeSeqBase(be0.sb.uuid), .grain = be0.dev.mode.grain(), .ring0_head = be0.core.headPos() });
    try testing.expectEqual(page.State.live, (try be0.sym.?.manager.readPageOf(joiner.appenderId())).?.state);
    if (!member) return;
    var gate = membership.park_reclaim.ParkGate.arm(s.io(), 0, membership.park_reclaim.tParkMaxMs(46_500, plane.mgr.?.owner.clocks.grace_ms));
    var m: shard.Member = .{ .gpa = gpa, .id = shard.writerMemberId(who), .role = .writer, .link = tl.link(), .pid = 4242, .boot = @splat(1), .endpoint = .none, .pr_key = 0, .mount = "/mnt-lost-row", .gate = &gate, .poison = TestPoison.sink(), .carriage = joiner.carriageSink() };
    try testing.expectEqual(shard.Member.JoinOutcome.granted, m.join(clock.monotonicNs() / std.time.ns_per_ms, null));
    // The seam dropped its row: the successor's roster will not name it.
    try testing.expect((try be0.lookup(gpa, key.TREE_CONTROL, cr.memberKey(.{ .node_token = who.node_token, .mount_slot = who.mount_slot }).slice())) == null);
}

/// Incarnation 1 of a two-volume set: one TCP joiner under `who` puts its
/// page Live on BOTH volumes (no membership join), then the manager stops
/// and closes with the joiner never leaving.
fn liveJoinerOnBothVolumes(s: *meta_set.TestSet, who: verbs.WireIdentity) !void {
    const gpa = testing.allocator;
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    try testing.expectEqual(@as(usize, 2), set.volumes.len);
    var client = dialer.Client.init(gpa, s.io(), plane.advertised, meta_set.TestSet.secret, who);
    defer client.deinit();
    var tl: join_ladder.TcpLink = .{ .client = &client };
    const ident: page.Identity = .{ .node_token = who.node_token, .mount_slot = who.mount_slot, .writer_id = who.writer_id };
    for (set.volumes, 0..) |be, v| {
        var pages: DevicePages = .{ .be = be };
        var wire: join_ladder.ManagerWire = .{ .gpa = gpa, .link = tl.link(), .volume = @intCast(v), .identity = who, .pages = pages.reader() };
        var joiner = join_ladder.Joiner.init(gpa, &wire);
        defer joiner.deinit();
        try joiner.joinRegion(.{ .identity = ident, .home_volume = 0, .volume_base = node_seq.nodeSeqBase(be.sb.uuid), .grain = be.dev.mode.grain(), .ring0_head = be.core.headPos() });
        try testing.expectEqual(page.State.live, (try be.sym.?.manager.readPageOf(joiner.appenderId())).?.state);
    }
}

/// The seam's answers for `ONE PROOF PER IDENTITY`: dead first, then unknown
/// (a stat refused between two walks); the calls counted.
const SplitProof = struct {
    var calls: std.atomic.Value(u32) = .init(0);
    fn prove(_: u64) proc.WriterProof {
        return if (calls.fetchAdd(1, .monotonic) == 0) .dead else .unknown;
    }
};

test "linux: ONE PROOF PER IDENTITY (decision 0004 §4.6; the PR-3 review's minor 3) — a same-host joiner's Live pages on TWO volumes, its writer proven dead at the first walk and unknown at a second (a stat refused in between: the seam): the successor judges the identity once — its death ships at the sink's bind and it is never expected, so no grace opens (red: proven per page — dead at volume 0's, then re-added as expected at volume 1's: the death shipped AND the fresh half held to the deadline)" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "one-proof", 2);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    const local = proc.localIdentity();
    try testing.expect(local.start_ticks != 0);
    const who: verbs.WireIdentity = .{ .node_token = join.nodeToken(local), .writer_id = 0x5EAD_0000_0000_0002, .mount_slot = 0x5006, .reserved = 0 };
    try liveJoinerOnBothVolumes(s, who);
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    SplitProof.calls.store(0, .monotonic);
    test_prove_writer = &SplitProof.prove;
    defer test_prove_writer = null;
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    try testing.expect(try deathRecordOf(set.volumes[0], who) != null);
    try testing.expectEqual(@as(u64, 0), plane.mgr.?.owner.graceRemainingMs(WirePlane.nowMs()));
    try testing.expectEqual(@as(u32, 1), SplitProof.calls.load(.monotonic));
}

/// The death record of `who` on volume 0's tree 0, decoded (null = none).
fn deathRecordOf(be0: *KvBackend, who: verbs.WireIdentity) !?cr.DeadMember {
    const v = (try be0.lookup(testing.allocator, key.TREE_CONTROL, cr.deadMemberKey(.{ .node_token = who.node_token, .mount_slot = who.mount_slot }).slice())) orelse return null;
    defer testing.allocator.free(v);
    return try cr.DeadMemberWire.decode(v);
}

test "linux: THE LOST ROW (decision 0004 §2.4 G-b, KD17) — a joiner whose member row the manager never wrote (SQUEEZEFS_TEST_MEMBER_ROW_DROP: the manager died within the flush interval after the join) and which never re-asserts after the manager's remount is still EXPECTED: its Live appender page opens the successor's grace by itself, and the grace deadline reaps it — its death record stands and its region is recovered (the page leaves Live) (red: no row, no grace — the page stays Live and nothing ever recovers it)" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "lost-row", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    try s.env.put("SQUEEZEFS_TEST_MEMBER_ROW_DROP", "1");
    // The shortest T_owner whose T_self stays positive over the checkpoint
    // landing ceiling's D_purge (2 × 1,100 ms): the grace is T_owner.
    try s.env.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", "3000");
    const who: verbs.WireIdentity = .{ .node_token = 0xB0B0, .writer_id = 78, .mount_slot = 0x5004, .reserved = 0 };
    try liveJoinerThroughRemount(s, who, true);
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    const be0 = set.volumes[0];
    try testing.expect(plane.mgr.?.owner.graceRemainingMs(WirePlane.nowMs()) > 0);
    try testing.expect(try deathRecordOf(be0, who) == null);
    // The deadline's reap, then the poll's recovery (bounded polls of the
    // observables: the reap needs the grace's real deadline to pass).
    const deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
    while (try deathRecordOf(be0, who) == null) {
        try testing.expect(clock.monotonicNs() < deadline);
        plane.tick();
        try s.io().sleep(.fromMilliseconds(20), .awake);
    }
    while ((try be0.sym.?.manager.readPageOf(1)).?.state == .live) {
        try testing.expect(clock.monotonicNs() < deadline);
        plane.tick();
        try s.io().sleep(.fromMilliseconds(20), .awake);
    }
}

test "linux: A SAME-HOST PAGE WHOSE WRITER IS PROVEN DEAD (decision 0004 §4.6, KD17) — a Live appender page under THIS host's node token whose writer id names no live process (the §DA writer-id proof) and no row: the successor never expects it (no grace) and ships its death once the death sink is bound, before its listener serves — the record stands when the plane is up, written exactly once (red: the page is neither expected nor recorded dead — nothing recovers it)" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "pre-dead", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    const local = @import("../guard/proc.zig").localIdentity();
    try testing.expect(local.start_ticks != 0);
    const who: verbs.WireIdentity = .{ .node_token = join.nodeToken(local), .writer_id = 0x5EAD_0000_0000_5EAD, .mount_slot = 0x5003, .reserved = 0 };
    try liveJoinerThroughRemount(s, who, false);
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const recorded0 = alloc_lease.stats.dead_members_recorded.load();
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    const be0 = set.volumes[0];
    try testing.expectEqual(@as(u64, 0), plane.mgr.?.owner.graceRemainingMs(WirePlane.nowMs()));
    const rec = (try deathRecordOf(be0, who)) orelse return error.PreDeadNotRecorded;
    try testing.expectEqual(@as(u64, 0), rec.epoch);
    try testing.expectEqual(recorded0 + 1, alloc_lease.stats.dead_members_recorded.load());
    plane.tick();
    try testing.expectEqual(recorded0 + 1, alloc_lease.stats.dead_members_recorded.load());
}

test "linux: THE JOIN AFTER A MANAGER REMOUNT — incarnation 1 arms its listener and unmounts; incarnation 2 arms at a fresh ephemeral port with the checkpoint cadence held past the row (no cycle lands on its own): the newest checkpoint ALREADY names incarnation 2's listener when its plane is up, so a joiner reading `endpoint:{0}` off the projection (no `--join`) dials it and joins as appender 1 (red: the projection named incarnation 1's dead port — the dial refused, the open failed `Io`)" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "join-remount", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    try s.env.put("SQUEEZEFS_CHECKPOINT_MAX_AGE_MS", "600000");
    var first: endpoint.EndpointWire = undefined;
    {
        const set = try s.open();
        defer set.close();
        var locks = try dlm.Manager.init(gpa, 64);
        defer locks.deinit();
        const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
        defer bound.destroy(gpa);
        const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
        first = plane.advertised;
        plane.stop();
    }
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    try testing.expect(!plane.advertised.eql(first));
    const b = try meta_set.MetaSet.open(gpa, s.io(), s.pathList(), .{ .env = &s.env, .cache_budget_bytes = 64 << 20, .cpus = 4, .join = .{ .mountpoint = "/build/tmp/mnt-join-remount-b" } });
    defer b.close();
    const bj = b.volumes[0];
    try testing.expectEqual(backend.Posture.joined, bj.posture);
    try testing.expectEqual(@as(u32, 1), bj.joined.?.appenderId());
    try testing.expect(bj.joined.?.managerEndpoint().eql(plane.advertised));
}

/// The racing joiner's open on its own thread (the bring-up row below).
const RacingJoin = struct {
    s: *meta_set.TestSet,
    result: meta_set.OpenError!*meta_set.MetaSet = error.OutOfMemory,
    done: std.atomic.Value(bool) = .init(false),

    fn run(self: *RacingJoin) void {
        self.result = meta_set.MetaSet.open(testing.allocator, self.s.io(), self.s.pathList(), .{ .env = &self.s.env, .cache_budget_bytes = 64 << 20, .cpus = 4, .join = .{ .mountpoint = "/build/tmp/mnt-join-race-b" } });
        // Release: pairs with the wait loop's acquire load (an open that
        // returned early ends the wait; `result` is read after the join).
        self.done.store(true, .release);
    }
};

test "linux: A JOIN RACING THE MANAGER'S BRING-UP after a remount — incarnation 2 is open (appender 0's page Live under its term) but its plane is not yet armed, so the projection names incarnation 1's dead listener: the joiner's dial is refused, it re-reads the projection and redials (`joined_endpoint_polls` grows) until incarnation 2's plane arms and its publish lands, then joins as appender 1 dialling incarnation 2 (red: the first refused dial failed the open `Io`)" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "join-race", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    try s.env.put("SQUEEZEFS_CHECKPOINT_MAX_AGE_MS", "600000");
    var first: endpoint.EndpointWire = undefined;
    {
        const set = try s.open();
        defer set.close();
        var locks = try dlm.Manager.init(gpa, 64);
        defer locks.deinit();
        const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
        defer bound.destroy(gpa);
        const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
        first = plane.advertised;
        plane.stop();
    }
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const polls0 = joined.stats.joined_endpoint_polls.load();
    var race: RacingJoin = .{ .s = s };
    const th = try std.Thread.spawn(.{}, RacingJoin.run, .{&race});
    var joined_thread = false;
    defer if (!joined_thread) th.join();
    // The joiner has met the dead listener once (or its open returned).
    const deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
    while (joined.stats.joined_endpoint_polls.load() == polls0 and !race.done.load(.acquire)) {
        try testing.expect(clock.monotonicNs() < deadline);
        std.Thread.yield() catch {};
    }
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    try testing.expect(!plane.advertised.eql(first));
    th.join();
    joined_thread = true;
    const b = try race.result;
    defer b.close();
    const bj = b.volumes[0];
    try testing.expectEqual(backend.Posture.joined, bj.posture);
    try testing.expectEqual(@as(u32, 1), bj.joined.?.appenderId());
    try testing.expect(bj.joined.?.managerEndpoint().eql(plane.advertised));
    try testing.expect(joined.stats.joined_endpoint_polls.load() > polls0);
}

test "linux: A JOINER'S CLEAN UNMOUNT AND REJOIN while the manager stays up — B joins over TCP (its rotor slot leased as appender 1) and writes into it, the manager checkpoints (tree 0's projection names B's lease), B unmounts clean (the lease released, the page Free: the live tree 0 Unleased, the projection on the device still Leased{1}), B mounts again under the same identity before the manager's next record: the hint hands it appender 1 again, the projection's row naming appender 1 is a previous incarnation's and loads unleased — the rejoin holds exactly its new grant, its first cycle publishes nothing the manager refuses, it mounts and writes" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "rejoin", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    // The manager's cadence held past the row: its one record below is the
    // row's own, so the projection B reads at its rejoin is the stale one
    // by construction (the venue's race: B remounting inside the manager's
    // 1 s cadence).
    try s.env.put("SQUEEZEFS_CHECKPOINT_MAX_AGE_MS", "600000");
    // One rotor slot: one grant, one release — no tree-0 split carries the
    // released row's leaf onto the device between the manager's records.
    try s.env.put("SQUEEZEFS_SYM_MINT_SLOTS", "1");
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    const be0 = set.volumes[0];
    const join_opts: backend.JoinOptions = .{ .mountpoint = "/build/tmp/mnt-rejoin-b", .endpoint = plane.advertised };
    const open_opts: meta_set.OpenOptions = .{ .env = &s.env, .cache_budget_bytes = 64 << 20, .cpus = 4, .join = join_opts };
    var first: std.ArrayList(u16) = .empty;
    defer first.deinit(gpa);
    var me: u32 = 0;
    {
        const b = try meta_set.MetaSet.open(gpa, s.io(), s.pathList(), open_opts);
        defer b.close();
        const bj = b.volumes[0];
        try testing.expectEqual(backend.Posture.joined, bj.posture);
        me = bj.joined.?.appenderId();
        try bj.slots.table.heldBy(me, &first);
        try testing.expectEqual(@as(usize, 1), first.items.len);
        // B writes into its slot (the tree its release names).
        const local = try bj.allocateInoInSlot(first.items[0]);
        const t = try bj.begin(@src());
        try t.stagePut(key.TREE_INODES, &key.inodeKey(key.guestLocalIno(first.items[0], local)), "first");
        try bj.commit(t);
        try bj.checkpointNow();
        // The manager's record: tree 0's projection names B's lease.
        try be0.checkpointNow();
    }
    // The precondition: the live tree 0 Unleased, the projection on the
    // device (what a rejoin reads) still Leased{appender 1}.
    try testing.expectEqual(slots_lt.State.unleased, be0.slots.table.view(first.items[0]).state);
    {
        const rd = try KvBackend.openReader(gpa, s.io(), s.paths[0], .{ .env = &s.env, .cache_budget_bytes = 16 << 20 });
        defer rd.close();
        const row = (try rd.lookup(gpa, key.TREE_CONTROL, cr.slotStateKey(first.items[0]).slice())).?;
        defer gpa.free(row);
        const st = try cr.SlotStateWire.decode(row);
        try testing.expect(st.variant == .leased and st.appender_id == me);
    }
    const stale0 = slots_acquire.stats.slot_projection_stale_self_rows.load();
    {
        const b = try meta_set.MetaSet.open(gpa, s.io(), s.pathList(), open_opts);
        defer b.close();
        const bj = b.volumes[0];
        try testing.expectEqual(me, bj.joined.?.appenderId());
        try testing.expectEqual(stale0 + 1, slots_acquire.stats.slot_projection_stale_self_rows.load());
        // Exactly this incarnation's grant is held — the previous one's row
        // reads unleased to the door (a first touch asks the manager).
        var held: std.ArrayList(u16) = .empty;
        defer held.deinit(gpa);
        try bj.slots.table.heldBy(me, &held);
        try testing.expectEqual(@as(usize, 1), held.items.len);
        try testing.expect(be0.slots.table.view(held.items[0]).leasedBy(me));
        if (held.items[0] != first.items[0]) try testing.expectEqual(slots_lt.State.unleased, bj.slots.table.view(first.items[0]).state);
        // It writes: a record in its new slot commits and the next cycle's
        // publication passes the manager's screen.
        const local = try bj.allocateInoInSlot(held.items[0]);
        const t = try bj.begin(@src());
        try t.stagePut(key.TREE_INODES, &key.inodeKey(key.guestLocalIno(held.items[0], local)), "rejoined");
        try bj.commit(t);
        try bj.checkpointNow();
    }
}

test "linux: A JOINED APPENDER'S RING GROWS UNDER A JOURNAL-FULL STORM (charter §5.5 'growth = replace-when-drained (GrowRing, one doubling step)'; spec §3.3's joiner side; found by the tarx row: B's ring stayed at its 512 KiB floor for the mount's life — 2,268 journal-full stalls against the manager's one, the manager's ring budget unspent): B joins at the floor; a storm of commits into its slot fills the ring while no cycle can reclaim it (the SMO lock held) and parks at ring admission; the cadence after the stall closes the growth gate, drains the ring to its fixpoint, asks GrowRing and swaps the journal onto the grown table — the page names it in both directory slots, the manager carved it (appender_ring_grows), the storm goes on under it and every record reads back through B; B's clean leave returns every segment and a rejoin starts at the hint, not the floor" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "ring-grow", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    try s.env.put("SQUEEZEFS_SYM_MINT_SLOTS", "1");
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    const be0 = set.volumes[0];
    const join_opts: backend.JoinOptions = .{ .mountpoint = "/build/tmp/mnt-ring-grow-b", .endpoint = plane.advertised };
    const open_opts: meta_set.OpenOptions = .{ .env = &s.env, .cache_budget_bytes = 64 << 20, .cpus = 4, .join = join_opts };
    const grows0 = manager.stats.appender_ring_grows.load();
    const wire_grows0 = join_ladder.stats.joined_wire_ring_grows.load();
    const conflicts0 = manager.stats.extent_grant_conflicts.load();
    // The storm, on its own thread: one record per commit into B's slot
    // until told to stop (or the bound says the law never fired); the keys
    // it wrote are read back by the test after the join.
    const Storm = struct {
        const value: [1536]u8 = @splat(0x5A);
        bj: *KvBackend,
        b: *meta_set.MetaSet,
        slot: u16,
        gpa: std.mem.Allocator,
        keys: std.ArrayList([key.INODE_KEY_LEN]u8) = .empty,
        /// Commits acked so far (the test's observable; `keys` is the
        /// storm's own until the join).
        committed: std.atomic.Value(usize) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        /// Set when the storm ended (by the stop word, the bound or a
        /// failure); `failed` is read after the join.
        done: std.atomic.Value(bool) = .init(false),
        failed: ?anyerror = null,

        const BOUND: usize = 20_000;

        fn run(self: *@This()) void {
            self.runInner() catch |e| {
                self.failed = e;
            };
            self.done.store(true, .release);
        }

        fn runInner(self: *@This()) !void {
            var i: usize = 0;
            while (i < BOUND and !self.stop.load(.acquire)) : (i += 1) {
                const local = try self.bj.allocateInoInSlot(self.slot);
                const k = key.inodeKey(key.guestLocalIno(self.slot, local));
                const t = try self.bj.begin(@src());
                try t.stagePut(key.TREE_INODES, &k, &value);
                try self.bj.commit(t);
                try self.keys.append(self.gpa, k);
                _ = self.committed.fetchAdd(1, .release);
            }
        }
    };
    var me: u32 = 0;
    var grown_bytes: u64 = 0;
    var floor_bytes: u64 = 0;
    {
        const b = try meta_set.MetaSet.open(gpa, s.io(), s.pathList(), open_opts);
        defer b.close();
        const bj = b.volumes[0];
        me = bj.joined.?.appenderId();
        var held: std.ArrayList(u16) = .empty;
        defer held.deinit(gpa);
        try bj.slots.table.heldBy(me, &held);
        try testing.expectEqual(@as(usize, 1), held.items.len);
        floor_bytes = bj.ring_layout.ringBytes();
        const floor_pages = bj.geo.pages;
        try testing.expectEqual(@as(usize, 1), bj.joined.?.core().table.len);
        var storm: Storm = .{ .bj = bj, .b = b, .slot = held.items[0], .gpa = gpa };
        defer storm.keys.deinit(gpa);
        // The SMO lock held: no cycle (the ring-pressure cycle at half a
        // ring included) can reclaim the floor ring, so the storm fills it
        // and its pass parks at ring admission — the stall, observed; then
        // the lock goes and the next tick's growth has its trigger.
        bj.smo_lock.lockUncancelable(bj.io);
        const th = try std.Thread.spawn(.{}, Storm.run, .{&storm});
        while (bj.cv.stats.full_stalls.load() == 0 and !storm.done.load(.acquire)) std.Thread.yield() catch {};
        bj.smo_lock.unlock(bj.io);
        while (bj.joined.?.core().table.len < 2 and !storm.done.load(.acquire)) std.Thread.yield() catch {};
        const grown_at = storm.committed.load(.acquire);
        // The storm goes on under the grown ring (positions continue across
        // the swap, the gate reopened) before it is stopped.
        while (storm.committed.load(.acquire) < grown_at + 512 and !storm.done.load(.acquire)) std.Thread.yield() catch {};
        storm.stop.store(true, .release);
        th.join();
        if (storm.failed) |e| return e;
        const stalls = bj.cv.stats.full_stalls.load();
        std.debug.print("\nring grow: {d} commits ({d} before the growth), {d} journal-full stalls, ring {d} → {d} B in {d} segment(s)\n", .{ storm.keys.items.len, grown_at, stalls, floor_bytes, bj.ring_layout.ringBytes(), bj.joined.?.core().table.len });
        // The law: the ring grew by at least one doubling step; the
        // journal, the structural writer and the conveyor write under it.
        try testing.expect(stalls >= 1);
        try testing.expect(bj.joined.?.core().table.len >= 2);
        try testing.expect(bj.ring_layout.ringBytes() >= 2 * floor_bytes);
        try testing.expect(bj.geo.pages > floor_pages);
        try testing.expectEqual(bj.ring_layout.pages, bj.geo.pages);
        try testing.expectEqual(bj.core.geometry().pages, bj.geo.pages);
        try testing.expectEqual(bj.smo_journal.geo.pages, bj.geo.pages);
        try testing.expect(bj.cv.deps.geo.pages == bj.geo.pages);
        try testing.expect(manager.stats.appender_ring_grows.load() > grows0);
        try testing.expect(join_ladder.stats.joined_wire_ring_grows.load() > wire_grows0);
        try testing.expectEqual(conflicts0, manager.stats.extent_grant_conflicts.load());
        grown_bytes = bj.ring_layout.ringBytes();
        // The page on the device names the grown table (both directory
        // slots: the manager reads it newest-valid-wins).
        {
            const p = (try be0.sym.?.manager.readPageOf(me)).?;
            try testing.expectEqual(bj.joined.?.core().table.len, p.segments.len);
            try testing.expect(p.segments.eql(&bj.joined.?.core().table));
        }
        try bj.checkpointNow();
        for (storm.keys.items) |k| {
            const v = (try b.lookup(gpa, key.TREE_INODES, &k)) orelse return error.TestRecordLost;
            defer gpa.free(v);
            try testing.expectEqualSlices(u8, &Storm.value, v);
        }
    }
    // The clean leave returned the ring whole (the page Free, no segment
    // named); the rejoin under the same identity asks the hint the growths
    // wrote and lands above the floor — what the heap's runs and the
    // budget's remainder give of it at that moment (spec §3.1: "a hinted
    // ask above the remainder lands the remainder and grows later"), never
    // the floor again.
    {
        const p = (try be0.sym.?.manager.readPageOf(me)).?;
        try testing.expectEqual(page.State.free, p.state);
        try testing.expectEqual(@as(u8, 0), p.segments.len);
    }
    {
        const b = try meta_set.MetaSet.open(gpa, s.io(), s.pathList(), open_opts);
        defer b.close();
        const bj = b.volumes[0];
        try testing.expectEqual(me, bj.joined.?.appenderId());
        std.debug.print("ring grow: the rejoin's ring {d} B (hint {d} B, floor {d} B)\n", .{ bj.ring_layout.ringBytes(), grown_bytes, floor_bytes });
        try testing.expect(bj.ring_layout.ringBytes() > floor_bytes);
    }
}

test "linux: MW_BIND=off refuses a writable mount at rung 3 and arms nothing on a reader; a malformed bind refuses by name" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "wire-off", 1);
    defer s.destroy();
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    try s.env.put("SQUEEZEFS_MW_BIND", "off");
    const refusals0 = join_ladder.stats.join_ladder_refusals[join_ladder.Rung.membership.index()].load();
    try testing.expectError(error.MembershipOff, WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false));
    try testing.expectEqual(refusals0 + 1, join_ladder.stats.join_ladder_refusals[join_ladder.Rung.membership.index()].load());
    try testing.expect((try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, true)) == null);
    try s.env.put("SQUEEZEFS_MW_BIND", "not-an-endpoint");
    try testing.expectError(error.MalformedBind, WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false));
}

/// A listener nobody serves: the dead incarnation's port (the dial is
/// refused at once — ECONNREFUSED is `HolderUnreachable`, never a wait).
fn deadEndpoint() endpoint.EndpointWire {
    var e: endpoint.EndpointWire = .none;
    e.family = endpoint.FAMILY_IP4;
    e.port = 1;
    e.addr[0..4].* = .{ 127, 0, 0, 1 };
    return e;
}

test "linux: THE SAME-NODE SUCCESSOR IS REACHED — a member joins at a dead incarnation's port and the plane's links to it (by token client id and by holder appender id) dial that port; its eviction retires the sessions and the manager's endpoint row through the death fan-out; the successor joins under the SAME member id and appender id at a new port and the next call on either link re-resolves off the roster / the RAM endpoint table and lands — never a frame into the dead port, never the lease TTL" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "wire-succ", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    const be0 = set.volumes[0];
    const m = plane.mgr.?;
    // The region under the successor-shared identity (an in-process
    // joiner: the page is what `PublishEndpoint` binds the endpoint to).
    const r1 = try be0.sym.?.joinInProcess(0x5002);
    const ident = r1.identity;
    const wire_ident: verbs.WireIdentity = .{ .node_token = ident.node_token, .writer_id = ident.writer_id, .mount_slot = ident.mount_slot, .reserved = 0 };
    const id = shard.writerMemberId(wire_ident);
    const client = clientIdOf(id);
    const now = clock.monotonicNs() / std.time.ns_per_ms;
    // The first incarnation: a member at the dead port, appender 1's
    // endpoint published as the same port.
    try testing.expect(m.owner.join(.{ .id = id, .role = .writer, .endpoint = deadEndpoint(), .pid = 4242, .boot = @splat(1), .prior_epoch = null, .pr_key = 0, .mount = "/mnt-b", .row = null }, now) == .granted);
    var dead_ep: manager.Endpoint = .{};
    const dead_bytes = std.mem.asBytes(&deadEndpoint());
    @memcpy(dead_ep.bytes[0..dead_bytes.len], dead_bytes);
    dead_ep.len = @intCast(dead_bytes.len);
    _ = try be0.sym.?.manager.publishEndpoint(.{ .identity = ident, .appender_id = r1.appenderId(), .endpoint = dead_ep, .pr_key = 0 });
    const by_client = PeerLinks.linkForClient(&plane.peers, client).?;
    const by_holder = plane.peers.linkForHolder(r1.appenderId()).?;
    try testing.expectError(error.HolderUnreachable, by_client.call(by_client.ctx, .{ .ping = .{} }));
    try testing.expectError(error.HolderUnreachable, by_holder.call(by_holder.ctx, .{ .ping = .{} }));
    try testing.expectEqual(@as(usize, 2), plane.peers.count());
    // The eviction at T_owner: the fan-out retires both sessions — and
    // the manager's row of the corpse's listener (rung 10 recovery item 5:
    // it stood until the region was recovered, naming the dead port).
    const invalidated0 = joined.stats.peer_links_invalidated.load();
    const retired0 = manager.stats.manager_endpoints_retired.load();
    try testing.expect((try be0.sym.?.manager.resolveEndpoint(.{ .appender_id = r1.appenderId() })).endpoint != null);
    try testing.expectEqual(@as(u32, 1), m.owner.expireDue(now + m.owner.clocks.t_owner_ms + 1));
    try testing.expectEqual(invalidated0 + 2, joined.stats.peer_links_invalidated.load());
    try testing.expect((try be0.sym.?.manager.resolveEndpoint(.{ .appender_id = r1.appenderId() })).endpoint == null);
    try testing.expectEqual(retired0 + 1, manager.stats.manager_endpoints_retired.load());
    // The successor: the same member id and appender id, the plane's own
    // listener as its port (a listener that answers).
    try testing.expect(m.owner.join(.{ .id = id, .role = .writer, .endpoint = plane.advertised, .pid = 4243, .boot = @splat(1), .prior_epoch = null, .pr_key = 0, .mount = "/mnt-b", .row = null }, now + m.owner.clocks.t_owner_ms + 2) == .granted);
    var live_ep: manager.Endpoint = .{};
    const live_bytes = std.mem.asBytes(&plane.advertised);
    @memcpy(live_ep.bytes[0..live_bytes.len], live_bytes);
    live_ep.len = @intCast(live_bytes.len);
    _ = try be0.sym.?.manager.publishEndpoint(.{ .identity = ident, .appender_id = r1.appenderId(), .endpoint = live_ep, .pr_key = 0 });
    // The SAME links (one session per peer) re-resolve and land.
    const repointed0 = joined.stats.peer_links_repointed.load();
    _ = try by_client.call(by_client.ctx, .{ .ping = .{} });
    _ = try by_holder.call(by_holder.ctx, .{ .ping = .{} });
    try testing.expectEqual(repointed0 + 2, joined.stats.peer_links_repointed.load());
    try testing.expectEqual(@as(usize, 2), plane.peers.count());
    try testing.expect(plane.peers.by_client.get(client).?.link.endpointNow().eql(plane.advertised));
    try testing.expect(plane.peers.by_holder.get(r1.appenderId()).?.link.endpointNow().eql(plane.advertised));
}

/// Opens a hold's FIFO read-write — never blocks, and wakes the held
/// thread's blocked open.
fn releaseFifo(fifo: [:0]const u8) void {
    const rc = linux.open(fifo.ptr, .{ .ACCMODE = .RDWR, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) == .SUCCESS) _ = linux.close(@intCast(rc));
}

fn sleepTestMs(ms: u64) void {
    const ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&ts, null);
}

test "linux: THE MEMBER'S BEAT WAITS ON NOTHING ELSE (the kill matrix's double park, 2026-10-24) — a joiner's follow-up held past 2 × T_owner (SQUEEZEFS_TEST_MEMBERSHIP_FOLLOW_HOLD: a census pull to its manager slow past T_owner) while the manager's sweep runs: the member's renewals go on at their cadence, it never parks, the manager evicts nobody and lists it live; released, the follow-up resumes and the member leaves clean (red: the follow-up rode the beat — no renewal through the hold, the manager evicted the live member at T_owner)" {
    const gpa = testing.allocator;
    const s = try meta_set.TestSet.create(gpa, "follow-hold", 1);
    defer s.destroy();
    try s.env.put("SQUEEZEFS_MW_BIND", "127.0.0.1:0");
    // The smoke's T_owner: T_self stays positive over the checkpoint
    // ceiling's purge term (797 ms; a renewal every 265 ms).
    const t_owner_ms: u64 = 3000;
    try s.env.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", "3000");
    var fb: [96]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "/build/tmp/sqz-follow-hold-{d}.fifo", .{linux.getpid()}, 0);
    _ = linux.unlink(fifo.ptr);
    defer _ = linux.unlink(fifo.ptr);
    try s.env.put("SQUEEZEFS_TEST_MEMBERSHIP_FOLLOW_HOLD", fifo);
    const set = try s.open();
    defer set.close();
    var locks = try dlm.Manager.init(gpa, 64);
    defer locks.deinit();
    const bound = try xv.set_bind.Bound.create(gpa, s.io(), set, &locks, &s.env);
    defer bound.destroy(gpa);
    const plane = (try WirePlane.start(gpa, s.io(), set, &s.env, 4, 1 << 30, &bound.plane, false)).?;
    defer plane.stop();
    // B: a joined set and its own plane — the member's beat on its thread.
    const b = try meta_set.MetaSet.open(gpa, s.io(), s.pathList(), .{ .env = &s.env, .cache_budget_bytes = 64 << 20, .cpus = 4, .join = .{ .mountpoint = "/build/tmp/mnt-follow-hold-b", .endpoint = plane.advertised } });
    defer b.close();
    var locks_b = try dlm.Manager.init(gpa, 64);
    defer locks_b.deinit();
    const bound_b = try xv.set_bind.Bound.create(gpa, s.io(), b, &locks_b, &s.env);
    defer bound_b.destroy(gpa);
    const pb = (try WirePlane.start(gpa, s.io(), b, &s.env, 4, 1 << 30, &bound_b.plane, false)).?;
    defer pb.stop();
    const j = pb.joined.?;
    const renew_ms = j.member.words.renew_ms.load(.acquire);
    try testing.expect(renew_ms != 0);
    var released = false;
    defer if (!released) releaseFifo(fifo);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    // The hold begins at the follow-up's next round.
    const t_arm = clock.monotonicNs();
    while (!j.follow_held.load(.acquire)) {
        if (clock.monotonicNs() - t_arm > 30 * std.time.ns_per_s) return error.Timeout;
        plane.tick();
        sleepTestMs(10);
    }
    // Through 2 × T_owner of the hold, under the manager's sweep: the
    // renewals advance (consecutive ones are a renew interval apart, so
    // this many span 2 × T_owner), nothing parks, nothing is evicted.
    const evictions0 = shard.stats.membership_evictions.load();
    const renewals0 = j.renewals.load(.monotonic);
    const want = (2 * t_owner_ms + renew_ms - 1) / renew_ms + 1;
    const t0 = clock.monotonicNs();
    while (j.renewals.load(.monotonic) < renewals0 + want) {
        plane.tick();
        if (shard.stats.membership_evictions.load() != evictions0) return error.LiveMemberEvictedBehindItsFollowUp;
        if (j.js.park_gate.word() != .running) return error.LiveMemberParkedBehindItsFollowUp;
        if (clock.monotonicNs() - t0 > 60 * std.time.ns_per_s) return error.Timeout;
        sleepTestMs(20);
    }
    try testing.expect((clock.monotonicNs() - t0) / std.time.ns_per_ms >= 2 * t_owner_ms);
    try testing.expectEqual(shard.Liveness.live, plane.mgr.?.owner.liveness(j.member.id, clock.monotonicNs() / std.time.ns_per_ms));
    releaseFifo(fifo);
    released = true;
}

test "the reader's recall sink bumps the recalled object's lease epoch BEFORE any kernel invalidation and whether or not a session is bound — a foreign write reaches the read cache's epoch law and a direct client's lease the way a local admission does" {
    var rs: RecallSink = .{};
    const object: u64 = 0x7a7a_0042;
    const e0 = lease_epoch.load(object);
    rs.sink().noteRecalled(@ptrCast(&rs), object);
    try testing.expectEqual(e0 + 1, lease_epoch.load(object));
    rs.sink().noteRecalled(@ptrCast(&rs), object);
    try testing.expectEqual(e0 + 2, lease_epoch.load(object));
}

test "client ids: one per member id, stable, distinct across two members; the parked scopes' client key of a session's proven peer IS the token client id of that member (one membership verdict for both sweeps)" {
    const a: shard.MemberId = @splat(1);
    var b: shard.MemberId = @splat(1);
    b[15] = 2;
    try testing.expectEqual(clientIdOf(a), clientIdOf(a));
    try testing.expect(clientIdOf(a) != clientIdOf(b));
    const identity: verbs.WireIdentity = .{ .node_token = 0xa1afa2cc30f28bb6, .writer_id = 0x192f88cd, .mount_slot = 0xf44a79f8, .reserved = 0 };
    // The handshake proves the 12 B peer id; the writer id never travels.
    const proven = verbs.WireIdentity.fromPeerId(&identity.peerId()).?;
    try testing.expectEqual(clientIdOf(shard.writerMemberId(identity)), xv.guards.clientOf(proven));
}

test "the start refusals name their rung and cause" {
    try testing.expect(std.mem.indexOf(u8, startReason(error.MembershipOff), "rung 3") != null);
    try testing.expect(std.mem.indexOf(u8, startReason(error.EnrollMissing), "job:enroll") != null);
    try testing.expect(std.mem.indexOf(u8, startReason(error.MalformedBind), "SQUEEZEFS_MW_BIND") != null);
}

test "foreignLayoutOf and foreignMapRecordOf refuse WouldBlock without dialing under node_cache.try_only" {
    const FakeRes = struct {
        dials: u32 = 0,
        fn homeOf(_: *anyopaque, _: u16) tokens.divert.Home {
            return .{ .foreign = .{ .holder = 2, .identity = 2 } };
        }
        fn refresh(_: *anyopaque, _: u16, _: u32) tokens.divert.Home {
            return .{ .foreign = .{ .holder = 2, .identity = 2 } };
        }
        fn dial(ctx: *anyopaque, _: u64, _: u32) ?tokens.cache.Link {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.dials += 1;
            return null;
        }
    };
    const LiveLease = struct {
        fn live(_: ?*anyopaque, _: u64) bool {
            return true;
        }
    };
    var res: FakeRes = .{};
    var rs: RecallSink = .{};
    var lease_ctx: u8 = 0;
    var divert = tokens.Divert.init(
        testing.allocator,
        testing.io,
        .{ .ctx = &res, .homeOf = &FakeRes.homeOf, .refresh = &FakeRes.refresh, .dial = &FakeRes.dial },
        1,
        0,
        rs.sink(),
        .{ .ctx = &lease_ctx, .live = &LiveLease.live },
        1 << 20,
    );
    defer divert.deinit();

    const was = node_cache.try_only;
    node_cache.try_only = true;
    defer node_cache.try_only = was;

    try testing.expectError(error.WouldBlock, foreignLayoutOf(&divert, testing.io, testing.allocator, 42));
    try testing.expectError(error.WouldBlock, foreignMapRecordOf(&divert, testing.io, testing.allocator, 42, 0));
    try testing.expectEqual(@as(u32, 0), res.dials);
}

test "JoinedHalf.PendingOfferQueue schedules non-blocking retries with deduplication, due extraction, and bounded attempts" {
    const ms = std.time.ns_per_ms;
    var q: JoinedHalf.PendingOfferQueue = .{};
    var out: [JoinedHalf.PendingOfferQueue.CAP]JoinedHalf.PendingOfferQueue.Entry = undefined;

    try testing.expectEqual(@as(?u64, null), q.earliestNs());
    q.schedule(7, 2, 0, 100 * ms); // due at 105 ms
    q.schedule(9, 3, 1, 100 * ms); // due at 110 ms
    // Duplicate slot 7 updates holder without growing length or delaying deadline.
    q.schedule(7, 4, 0, 102 * ms);
    try testing.expectEqual(@as(usize, 2), q.len);
    try testing.expectEqual(@as(?u64, 105 * ms), q.earliestNs());

    try testing.expectEqual(@as(usize, 0), q.takeDue(104 * ms, &out).len);
    const due1 = q.takeDue(105 * ms, &out);
    try testing.expectEqual(@as(usize, 1), due1.len);
    try testing.expectEqual(@as(u16, 7), due1[0].slot);
    try testing.expectEqual(@as(u32, 4), due1[0].holder);
    try testing.expectEqual(@as(usize, 1), q.len);
    try testing.expectEqual(@as(?u64, 110 * ms), q.earliestNs());

    // Attempting past BACKOFFS_MS.len drops cleanly without enqueuing.
    q.schedule(7, 4, JoinedHalf.PendingOfferQueue.BACKOFFS_MS.len, 200 * ms);
    try testing.expectEqual(@as(usize, 1), q.len);
    q.remove(9);
    try testing.expectEqual(@as(usize, 0), q.len);
    try testing.expectEqual(@as(?u64, null), q.earliestNs());
}
