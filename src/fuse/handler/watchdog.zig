//! The deadline watchdog (`docs/porting/fuse_handlers_lanes.md` §6; charter
//! §4 "a deadline watchdog that logs overdue ops loudly (per-op timeout
//! wrappers are BANNED — dropping a handler mid-commit is the ring-wedge
//! vector)"; decision 0003 Q5).
//!
//! What it watches: the op REGISTRY — every handler claims a slot at entry
//! (`Registry.claim`) and releases it at its reply; the slot carries the
//! opcode, the ino, the unique, a COARSE start stamp and the STATION (the
//! last `op_trace.Stage` the handler stamped), so an overdue report names
//! the await the op is parked at.
//!
//! What it does: every `TICK_NS` (5 s, D1.b "one per-daemon task ticks
//! every 5 s") it refreshes the coarse clock, derives each op class's
//! threshold and logs every op past it LOUDLY — op, ino, unique, age,
//! station — counting `fuse_op_watchdog_overdue` per OBSERVATION (one per
//! scan per stuck op, so a still-stuck op keeps the signal alive) and, when
//! anything is overdue, ONE wedge-census line built from process-global
//! atomics alone (readable no matter what is wedged: the zcws-9 W4 capture
//! had 16 k overdue lines and a `.stats` read that hung).
//!
//! What it NEVER does: cancel. The D1.b audit of every await a handler can
//! park on and its disposition — (1) fsync/fsyncdir barrier waits → bounded
//! INSIDE the coalescer (the one drop-safe layer); (2) ring-admission
//! parking → this watchdog + the journal's own escalation (a park past
//! `conveyor.PARK_ESCALATION_NS` trips the journal-failure latch; three
//! crossings latch FAILED → EIO; another committer's success resets); (3)
//! `completed_upto` waits → watchdog only; (4) demand-paged node reads →
//! watchdog only; (5) stripe/DLM locks → watchdog only ("deadlock-freedom
//! is the lock-order contract's job"); (6) data-path device I/O → watchdog
//! only (the old `max(TIMEOUT, 30 s)` read/write timeouts synthesized
//! ETIMEDOUT while leaving the device wedged; decision 0002 row 34). A
//! `timeout()` wrapper's expiry DROPS the handler at whatever await it is
//! parked on; reachable through every mutation handler is the commit, whose
//! accounting is unforgiving — an admission dropped between ring admission
//! and its reservation leaks ring budget forever, a registered reservation
//! whose future dies before completion stalls `completed_upto` for every
//! later committer. "The 30 s per-op timeout was therefore a live
//! volume-wedge vector on any commit that crossed the threshold."
//!
//! The threshold is DERIVED per op class (decision 0002 ledger: the
//! reference's `SQUEEZEFS_TIMEOUT` was a free-floating 30 s with a knob on
//! top): `max(TAIL_FACTOR × p99 of the class's always-on latency histogram,
//! THRESHOLD_FLOOR_NS)`. WHY 4 × p99: an op four times slower than 99 % of
//! its own class in the same window is waiting on something, not working —
//! a slow substrate raises every class's tail together and the threshold
//! follows it instead of flooding the log, while a wedge (whose victims
//! never complete and so never move the histogram) is named within two
//! ticks of crossing. WHY the 5 s floor: the start stamp is the coarse
//! clock, refreshed once per tick, so a claim's time is known only to
//! within one tick — below one tick the error would exceed the threshold
//! itself. WHY the age is a LOWER bound (`REFRESH_HISTORY`): judged as
//! `now − stamp`, every op in flight at a tick that had been claimed since
//! the previous one read as exactly one tick (+ the tick's jitter) old and
//! the floor is one tick, so a 300 ms-old write was reported 5.3 s overdue
//! (the 2026-10-07 phantom stall); the op is judged by the least time it
//! can have been in flight — `now − (the refresh after its claim)`.

const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const abi = @import("../abi.zig");
const codec = @import("../codec.zig");
const geometry = @import("../geometry.zig");
const op_trace = @import("op_trace.zig");
const counters = @import("../../core/counters.zig");
const clock = @import("../../core/clock.zig");
const derive = @import("../../core/derive.zig");
const log = @import("../../core/log.zig");
const tick_mod = @import("../../sync/tick.zig");
const timer_heap = @import("../../exec/timer_heap.zig");
const pass_stamps = @import("../transport/pass_stamps.zig");

/// The tick: D1.b's cadence, and the coarse clock's refresh period (age
/// error ≤ one tick).
pub const TICK_NS: u64 = 5 * std.time.ns_per_s;
/// The threshold floor = one tick (module doc).
pub const THRESHOLD_FLOOR_NS: u64 = TICK_NS;
/// Coarse refresh stamps kept so an op's age can be judged by its LOWER
/// bound (`Registry.ageLowerBound`): an op claimed under stamp S_j was
/// claimed before the next refresh S_{j+1}, so it has been in flight at
/// least `now − S_{j+1}`. Judging `now − S_j` instead reported EVERY op in
/// flight at a tick that had started since the previous one as "one tick
/// (+ jitter) overdue" — the 2026-10-07 phantom 5.3 s stall of 5–8 healthy
/// ops. 16 stamps = 80 s of history; an older op's bound is `now − oldest`
/// (conservative: never overstated).
pub const REFRESH_HISTORY: usize = 16;
/// The tail factor over the class's p99 (module doc).
pub const TAIL_FACTOR: u64 = 4;
/// Slots per shard: 2 × the transport's desired queue depth — headroom for
/// sideband and in-process registrations beside a full ring queue
/// (fuse_client.rs:1418–1422).
pub const SLOTS_PER_SHARD: u32 = 2 * geometry.Q_DEPTH_DESIRED;
/// The shipped slab: the never-regress floor (the field rig needed 1024 —
/// 32 CPUs × depth 32 — and the 256-slot single-cursor slab spent 6.65 % of
/// fused-worker cycles on failing CASes at 525 k IOPS).
pub const SHIPPED_SLOTS: u32 = 256;

/// `shards = max(possible_cpus, ceil(SHIPPED / SLOTS_PER_SHARD))`: one
/// shard per queue (the queue population IS the delivering population),
/// never below the shipped slab.
pub fn derivedShards(possible_cpus: u32) u32 {
    return @max(@max(possible_cpus, 1), @as(u32, @intCast(derive.ceilDiv(SHIPPED_SLOTS, SLOTS_PER_SHARD))));
}

/// `max(TAIL_FACTOR × p99, floor)`.
pub fn thresholdNs(p99_upper_ns: u64) u64 {
    return @max(p99_upper_ns *| TAIL_FACTOR, THRESHOLD_FLOOR_NS);
}

/// The upper bound of histogram bucket `i` in ns: bucket 0 is `≤ 1 µs`,
/// bucket i covers `(2^(i−1), 2^i] µs`; the open top bucket (`> 16 s`)
/// reads as the next power (2^25 µs ≈ 33.5 s) so a tail there still
/// derives a finite threshold.
pub fn bucketUpperNs(i: usize) u64 {
    assert(i < counters.hist_buckets);
    return (@as(u64, 1) << @intCast(i)) * std.time.ns_per_us;
}

/// The smallest bucket upper bound at or above the p-th percentile of a
/// snapshot; 0 for an empty snapshot (the floor then rules).
pub fn percentileUpperNs(s: counters.LatencyHistogram.Snapshot, percent: u64) u64 {
    if (s.count == 0) return 0;
    const need = derive.ceilDiv(s.count * percent, 100);
    var cum: u64 = 0;
    for (s.buckets, 0..) |n, i| {
        cum += n;
        if (cum >= need) return bucketUpperNs(i);
    }
    return bucketUpperNs(counters.hist_buckets - 1);
}

pub const Thresholds = [op_trace.OpClass.count]u64;

/// Every class's threshold from its always-on latency histogram.
pub fn deriveThresholds() Thresholds {
    var t: Thresholds = undefined;
    for (&t, 0..) |*v, i| v.* = thresholdNs(percentileUpperNs(op_trace.latencyHistogram(@fromBackingInt(@intCast(i))).snapshot(), 99));
    return t;
}

/// `fuse_op_watchdog_overdue`: overdue OBSERVATIONS (0 healthy).
pub var fuse_op_watchdog_overdue: counters.ShardedCounter = .{};
/// `fuse_ops_inflight`: claimed registry slots at the last tick (the wedge
/// census's own gauge).
pub var fuse_ops_inflight: counters.Gauge = .{};
/// `fuse_op_registry_exhausted`: claims that found every slot taken — the
/// op ran unregistered (watchdog-blind). Growth means the geometry no
/// longer shadows the delivered concurrency.
pub var fuse_op_registry_exhausted: counters.ShardedCounter = .{};
/// `fuse_op_registry_slots`: the registry's capacity (geometry gauge).
pub var fuse_op_registry_slots: counters.Gauge = .{};

/// One in-flight op. 64-byte aligned: ~2.7 packed slots per line made a
/// FAILING `lock cmpxchg` take the line exclusive from a neighbour's claim.
pub const OpSlot = struct {
    /// 0 free, 1 claimed. The claim is an acq_rel CAS (paired with the
    /// release store in `release`) so a reader of a claimed slot's fields
    /// sees the claimer's writes.
    state: std.atomic.Value(u32) align(64) = .init(0),
    /// The last stage stamped (`op_trace.Stage`'s id; 0 = none yet).
    station: std.atomic.Value(u8) = .init(0),
    opcode: u32 = 0,
    ino: u64 = 0,
    unique: u64 = 0,
    /// The coarse clock at the claim.
    start_ns: u64 = 0,
    /// A second directory the kernel locks for the op (a rename's new
    /// parent; 0 = none): `hasOpOn` judges both.
    ino2: u64 = 0,

    pub fn setStation(self: *OpSlot, s: op_trace.Stage) void {
        self.station.store(@backingInt(s), .monotonic);
    }
};

comptime {
    assert(@sizeOf(OpSlot) == 64);
    assert(@alignOf(OpSlot) == 64);
}

/// The claimer's home shard: assigned round-robin on a thread's first
/// claim (futures do not migrate; a thread keeps its shard).
threadlocal var home_shard: u32 = std.math.maxInt(u32);
var next_home: std.atomic.Value(u32) = .init(0);

/// The transport's worker census, logged after the wedge census line when
/// any op is overdue (`Session.logWorkerCensus`: every drain worker that
/// holds fibers, owes a reply or stands inside a pass, with its lane's
/// queues and wake state).
pub const CensusHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque) void,
};

/// The sideband's question of the registry: does this daemon owe a reply
/// on a request whose kernel-side directory is `ino`?
pub const InFlightProbe = struct {
    ctx: *anyopaque,
    hasOpOn: *const fn (ctx: *anyopaque, ino: u64) bool,
};

pub const Registry = struct {
    gpa: std.mem.Allocator,
    shards: u32,
    slots: []OpSlot,
    /// Installed by the daemon once its FUSE session stands and cleared
    /// before the session goes; read and run under `census_lock`, so a
    /// clear returns only after a running census call ended (the session
    /// it reads is never torn down under it).
    census_hook: ?CensusHook = null,
    census_lock: std.atomic.Value(bool) = .init(false),
    /// Refreshed once per tick; every claim stamps it (zero clock syscalls
    /// on the per-op path — the whole point of retiring `timeout()`'s
    /// timer-wheel + vdso tax, 2.75 % of daemon cycles).
    coarse_now_ns: std.atomic.Value(u64),
    /// The refresh stamps, a ring (`REFRESH_HISTORY`); the watchdog's own.
    refresh_hist: [REFRESH_HISTORY]u64 = @splat(0),
    refreshes: usize = 0,

    pub fn init(gpa: std.mem.Allocator, shards: u32) std.mem.Allocator.Error!Registry {
        assert(shards > 0);
        const slots = try gpa.alloc(OpSlot, @as(usize, shards) * SLOTS_PER_SHARD);
        @memset(slots, .{});
        fuse_op_registry_slots.set(slots.len);
        var self: Registry = .{ .gpa = gpa, .shards = shards, .slots = slots, .coarse_now_ns = .init(0) };
        self.refreshCoarse(clock.monotonicNs());
        return self;
    }

    pub fn deinit(self: *Registry) void {
        self.gpa.free(self.slots);
        self.* = undefined;
    }

    pub fn capacity(self: *const Registry) usize {
        return self.slots.len;
    }

    fn lockCensus(self: *Registry) void {
        // acquire pairs with `unlockCensus`'s release.
        while (self.census_lock.swap(true, .acquire)) std.atomic.spinLoopHint();
    }

    fn unlockCensus(self: *Registry) void {
        self.census_lock.store(false, .release);
    }

    /// Install (or clear with null) the worker census; a clear returns
    /// after any census call in progress.
    pub fn setCensusHook(self: *Registry, hook: ?CensusHook) void {
        self.lockCensus();
        defer self.unlockCensus();
        self.census_hook = hook;
    }

    fn runCensusHook(self: *Registry) void {
        self.lockCensus();
        defer self.unlockCensus();
        if (self.census_hook) |h| h.call(h.ctx);
    }

    fn myShard(self: *const Registry) u32 {
        if (home_shard == std.math.maxInt(u32)) home_shard = next_home.fetchAdd(1, .monotonic);
        return home_shard % self.shards;
    }

    /// Claim a slot: the home shard first, then every other shard; a
    /// relaxed load screens a taken slot before the CAS so a scan never
    /// bounces lines it cannot take. Exhaustion ⇒ null (the op runs
    /// unregistered, counted).
    pub fn claim(self: *Registry, opcode: abi.Opcode, ino: u64, unique: u64) ?*OpSlot {
        const home = self.myShard();
        var attempt: u32 = 0;
        while (attempt < self.shards) : (attempt += 1) {
            const shard = (home + attempt) % self.shards;
            const base = @as(usize, shard) * SLOTS_PER_SHARD;
            for (self.slots[base .. base + SLOTS_PER_SHARD]) |*s| {
                if (s.state.load(.monotonic) != 0) continue;
                if (s.state.cmpxchgWeak(0, 1, .acq_rel, .monotonic) != null) continue;
                s.opcode = @backingInt(opcode);
                s.ino = ino;
                s.ino2 = 0;
                s.unique = unique;
                s.start_ns = self.coarse_now_ns.load(.monotonic);
                s.station.store(0, .monotonic);
                return s;
            }
        }
        fuse_op_registry_exhausted.inc();
        return null;
    }

    /// Any thread may release (release pairs with the claim's acquire).
    pub fn release(self: *Registry, s: *OpSlot) void {
        _ = self;
        assert(s.state.load(.monotonic) == 1);
        s.state.store(0, .release);
    }

    pub fn refreshCoarse(self: *Registry, now_ns: u64) void {
        self.refresh_hist[self.refreshes % REFRESH_HISTORY] = now_ns;
        self.refreshes += 1;
        self.coarse_now_ns.store(now_ns, .monotonic);
    }

    /// The LEAST time an op claimed under the coarse stamp `start_ns` has
    /// been in flight at `now_ns`: `now − (the first refresh after start)`
    /// (`REFRESH_HISTORY`); 0 for an op claimed under the current stamp.
    pub fn ageLowerBound(self: *const Registry, now_ns: u64, start_ns: u64) u64 {
        const n = @min(self.refreshes, REFRESH_HISTORY);
        // The smallest kept stamp after the claim's — for a claim older than
        // the history, the oldest kept (at or after the true one: never an
        // overstated age).
        var next: ?u64 = null;
        for (self.refresh_hist[0..n]) |s| {
            if (s > start_ns and (next == null or s < next.?)) next = s;
        }
        return now_ns -| (next orelse return 0);
    }

    pub fn inFlight(self: *const Registry) u32 {
        var n: u32 = 0;
        for (self.slots) |*s| {
            if (s.state.load(.acquire) != 0) n += 1;
        }
        return n;
    }

    /// Is a request in flight whose kernel-side directory is `ino` (its
    /// nodeid, or a rename's new parent)? The sideband's law (decision
    /// 0003 §AB.2): a `FUSE_NOTIFY_INVAL_ENTRY` for such a parent would
    /// park in the kernel on its `i_rwsem`, which the request holds.
    pub fn hasOpOn(self: *const Registry, ino: u64) bool {
        for (self.slots) |*s| {
            // acquire pairs with the claim's acq_rel CAS.
            if (s.state.load(.acquire) == 0) continue;
            if (s.ino == ino or s.ino2 == ino) return true;
        }
        return false;
    }

    pub fn inFlightProbe(self: *Registry) InFlightProbe {
        return .{ .ctx = self, .hasOpOn = &hasOpOnFn };
    }

    fn hasOpOnFn(ctx: *anyopaque, ino: u64) bool {
        const self: *Registry = @ptrCast(@alignCast(ctx));
        return self.hasOpOn(ino);
    }

    pub const TickReport = struct { in_flight: u32, overdue: u32 };

    /// One scan at `now_ns` against `thresholds` (per class). Logs every
    /// overdue op and, when any is, the wedge census. Never touches a reply.
    pub fn tick(self: *Registry, now_ns: u64, thresholds: *const Thresholds) TickReport {
        var report: TickReport = .{ .in_flight = 0, .overdue = 0 };
        for (self.slots) |*s| {
            // acquire pairs with the claim's acq_rel CAS: the fields below
            // are the claimer's.
            if (s.state.load(.acquire) == 0) continue;
            report.in_flight += 1;
            const op = abi.Opcode.fromInt(s.opcode);
            // The age is judged by its LOWER bound (`REFRESH_HISTORY`): an
            // op claimed since the previous tick is never overdue yet.
            const age = self.ageLowerBound(now_ns, s.start_ns);
            const thr = thresholds[@backingInt(op_trace.OpClass.of(op))];
            if (age < thr) continue;
            report.overdue += 1;
            fuse_op_watchdog_overdue.inc();
            log.err("FUSE op watchdog: {s} (ino {d}, unique {d}) in flight for at least {d} ms (> {d} ms), parked past station [{s}] — op is NOT cancelled (D1.b: no ETIMEDOUT synthesis; a dropped committer is the ring-wedge vector)", .{ op.name(), s.ino, s.unique, age / std.time.ns_per_ms, thr / std.time.ns_per_ms, op_trace.Stage.nameOf(s.station.load(.monotonic)) });
        }
        fuse_ops_inflight.set(report.in_flight);
        if (report.overdue > 0) {
            logWedgeCensus(report);
            self.runCensusHook();
        }
        return report;
    }
};

/// The one-line wedge census: process-global atomics only, so it is
/// readable from the watchdog no matter what is wedged.
fn logWedgeCensus(report: Registry.TickReport) void {
    // The stalest FUSE worker pass still INSIDE its pass: the holder of
    // every fiber on its lane (`transport/pass_stamps.zig`); 0 ms on group
    // 0 when every worker is parked.
    const stalest = pass_stamps.stalest(clock.monotonicCoarseNs()) orelse pass_stamps.Stalest{ .group = 0, .age_ns = 0 };
    log.err("wedge census: fuse_ops_inflight={d} overdue_now={d} fuse_op_watchdog_overdue={d} fuse_requests_malformed={d} lock_ticked_reregisters={d} channel_ticked_reregisters={d} invariant_tripwires={d} registry_exhausted={d} stalest_worker_pass_ms={d} stalest_worker_group={d}", .{
        report.in_flight,
        report.overdue,
        fuse_op_watchdog_overdue.load(),
        codec.requests_malformed.load(),
        tick_mod.lock_ticked_reregisters.load(),
        tick_mod.channel_ticked_reregisters.load(),
        counters.invariantTripwires(),
        fuse_op_registry_exhausted.load(),
        stalest.age_ns / std.time.ns_per_ms,
        stalest.group,
    });
}

/// The watchdog task: ONE `TICK_NS` interval on the caller's `Io` (the
/// daemon runs it off a lane — a raw thread's `sleep` rides `sqz-timer` —
/// because it must survive a broken scheduler: it IS the wedge instrument).
pub const Watchdog = struct {
    registry: *Registry,
    stop: std.atomic.Value(bool) = .init(false),
    ticks: std.atomic.Value(u64) = .init(0),
    /// Fired after every tick's scan (the daemon's supervisor heartbeat:
    /// a tick that lands is the proof the meta lane schedules).
    on_tick: ?TickHook = null,

    pub const TickHook = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque) void,
    };

    pub fn init(registry: *Registry) Watchdog {
        return .{ .registry = registry };
    }

    /// One tick at `now_ns`: refresh the coarse clock, derive the
    /// thresholds, scan, fire the hook.
    pub fn tickOnce(self: *Watchdog, now_ns: u64) Registry.TickReport {
        self.registry.refreshCoarse(now_ns);
        const thresholds = deriveThresholds();
        const r = self.registry.tick(now_ns, &thresholds);
        _ = self.ticks.fetchAdd(1, .monotonic);
        if (self.on_tick) |h| h.call(h.ctx);
        return r;
    }

    /// The loop: `Interval` keeps the cadence drift-free; `requestStop`
    /// ends it at the next tick.
    pub fn run(self: *Watchdog, io: Io) void {
        var interval = timer_heap.Interval.init(clock.monotonicNs(), TICK_NS);
        while (!self.stop.load(.acquire)) {
            const now = clock.monotonicNs();
            if (now < interval.deadline()) {
                io.sleep(.fromNanoseconds(@intCast(interval.deadline() - now)), .awake) catch return;
            }
            const landed = clock.monotonicNs();
            _ = self.tickOnce(landed);
            interval.advance(landed);
        }
    }

    pub fn requestStop(self: *Watchdog) void {
        self.stop.store(true, .release);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "geometry ties: shards = max(cpus, 4), 64 slots per shard, total ≥ the shipped 256 and ≥ 2× the delivered ring capacity" {
    try testing.expectEqual(@as(u32, 4), derivedShards(1));
    try testing.expectEqual(@as(u32, 4), derivedShards(4));
    try testing.expectEqual(@as(u32, 32), derivedShards(32));
    try testing.expectEqual(@as(u32, 64), SLOTS_PER_SHARD);
    try testing.expect(derivedShards(1) * SLOTS_PER_SHARD >= SHIPPED_SLOTS);
    // 32 CPUs × depth 32 = 1024 delivered; the registry holds 2048.
    try testing.expectEqual(@as(u32, 2048), derivedShards(32) * SLOTS_PER_SHARD);
    try testing.expect(derivedShards(32) * SLOTS_PER_SHARD >= 2 * 32 * geometry.Q_DEPTH_DESIRED);
}

test "threshold derivation: max(4 × p99, 5 s); an empty class derives the floor; the open top bucket still derives a finite number" {
    try testing.expectEqual(THRESHOLD_FLOOR_NS, thresholdNs(0));
    try testing.expectEqual(THRESHOLD_FLOOR_NS, thresholdNs(std.time.ns_per_s));
    try testing.expectEqual(8 * std.time.ns_per_s, thresholdNs(2 * std.time.ns_per_s));
    var s: counters.LatencyHistogram.Snapshot = .{};
    try testing.expectEqual(@as(u64, 0), percentileUpperNs(s, 99));
    // 99 of 100 samples at ≤ 1 µs: the 99th percentile IS the first bucket.
    s.buckets[0] = 99;
    s.buckets[counters.bucketIndex(3000)] = 1;
    s.count = 100;
    try testing.expectEqual(std.time.ns_per_us, percentileUpperNs(s, 99));
    // 98 + 2: p99 lands on the 3 ms sample's bucket (its upper bound, 4096 µs).
    s.buckets[0] = 98;
    s.buckets[counters.bucketIndex(3000)] = 2;
    const ms3_upper = bucketUpperNs(counters.bucketIndex(3000));
    try testing.expectEqual(ms3_upper, percentileUpperNs(s, 99));
    try testing.expect(ms3_upper > 3 * std.time.ns_per_ms and ms3_upper < 5 * std.time.ns_per_ms);
    try testing.expectEqual(THRESHOLD_FLOOR_NS, thresholdNs(percentileUpperNs(s, 99)));
    // A class whose p99 is in the open top bucket derives 4 × its finite bound, not infinity.
    var top: counters.LatencyHistogram.Snapshot = .{};
    top.buckets[counters.hist_buckets - 1] = 10;
    top.count = 10;
    const top_upper = bucketUpperNs(counters.hist_buckets - 1);
    try testing.expect(top_upper > 16 * std.time.ns_per_s);
    try testing.expectEqual(top_upper, percentileUpperNs(top, 99));
    try testing.expectEqual(4 * top_upper, thresholdNs(percentileUpperNs(top, 99)));
    try testing.expectEqual(std.time.ns_per_us, bucketUpperNs(0));
    try testing.expectEqual(2 * std.time.ns_per_us, bucketUpperNs(1));
}

test "registry: claim/release recycle; a slot owns its cache line; exhaustion degrades to unregistered and counts; release from a foreign thread recycles" {
    var reg = try Registry.init(testing.allocator, 1);
    defer reg.deinit();
    try testing.expectEqual(@as(usize, 64), reg.capacity());
    var held: [64]*OpSlot = undefined;
    for (&held, 0..) |*h, i| h.* = reg.claim(.lookup, @intCast(i), @intCast(2 * i)).?;
    try testing.expectEqual(@as(u32, 64), reg.inFlight());
    const exhausted_before = fuse_op_registry_exhausted.load();
    try testing.expectEqual(@as(?*OpSlot, null), reg.claim(.read, 99, 999));
    try testing.expectEqual(exhausted_before + 1, fuse_op_registry_exhausted.load());
    // A foreign thread releases one; the next claim recycles it.
    const Releaser = struct {
        fn run(r: *Registry, s: *OpSlot) void {
            r.release(s);
        }
    };
    const t = try std.Thread.spawn(.{}, Releaser.run, .{ &reg, held[17] });
    t.join();
    try testing.expectEqual(@as(u32, 63), reg.inFlight());
    const again = reg.claim(.write, 7, 77).?;
    try testing.expectEqual(held[17], again);
    try testing.expectEqual(@as(u64, 7), again.ino);
    for (held) |h| reg.release(h);
    try testing.expectEqual(@as(u32, 0), reg.inFlight());
    // Two adjacent slots are 64 bytes apart: no shared line.
    try testing.expectEqual(@as(usize, 64), @intFromPtr(&reg.slots[1]) - @intFromPtr(&reg.slots[0]));
}

test "registry: hasOpOn names a claimed slot's directory and a rename's second parent, nothing after the release, and a recycled slot forgets its predecessor's second parent" {
    var reg = try Registry.init(testing.allocator, 1);
    defer reg.deinit();
    const probe = reg.inFlightProbe();
    try testing.expect(!probe.hasOpOn(probe.ctx, 1));
    const create = reg.claim(.create, 1, 10).?;
    const rename = reg.claim(.rename2, 5, 11).?;
    rename.ino2 = 9;
    try testing.expect(reg.hasOpOn(1));
    try testing.expect(reg.hasOpOn(5));
    try testing.expect(reg.hasOpOn(9));
    try testing.expect(!reg.hasOpOn(2));
    reg.release(create);
    try testing.expect(!probe.hasOpOn(probe.ctx, 1));
    reg.release(rename);
    try testing.expect(!reg.hasOpOn(9));
    const again = reg.claim(.lookup, 5, 12).?;
    defer reg.release(again);
    try testing.expectEqual(@as(u64, 0), again.ino2);
    try testing.expect(!reg.hasOpOn(9));
}

test "watchdog tick: an op past its class threshold is reported with op/ino/age/station and counted per observation; it vanishes at release; the scan covers every shard" {
    var reg = try Registry.init(testing.allocator, 3);
    defer reg.deinit();
    var wd = Watchdog.init(&reg);
    reg.refreshes = 0; // the init's real-clock seed is not this fake clock's (see the lower-bound test)
    const t0: u64 = 1_000 * std.time.ns_per_s;
    reg.refreshCoarse(t0);
    // One op per shard (the home shard rotates per thread, so force the
    // spread by filling: claims land in the caller's home shard first; the
    // scan must still see slots in every shard).
    const a = reg.claim(.write, 11, 101).?;
    a.setStation(.meta_backend_start);
    const far = &reg.slots[2 * SLOTS_PER_SHARD + 5];
    try testing.expect(far.state.cmpxchgStrong(0, 1, .acq_rel, .monotonic) == null);
    far.opcode = @backingInt(abi.Opcode.lookup);
    far.ino = 12;
    far.unique = 103;
    far.start_ns = t0;
    // Fresh: nothing overdue.
    var r = wd.tickOnce(t0 + 1 * std.time.ns_per_s);
    try testing.expectEqual(@as(u32, 2), r.in_flight);
    try testing.expectEqual(@as(u32, 0), r.overdue);
    try testing.expectEqual(@as(u64, 2), fuse_ops_inflight.load());
    // Past the floor (no samples in either class ⇒ 5 s): both overdue, two
    // lines plus the census.
    const before = fuse_op_watchdog_overdue.load();
    log.testing.expectErrorLogs(3);
    r = wd.tickOnce(t0 + 6 * std.time.ns_per_s);
    try log.testing.expectAllFired();
    try testing.expectEqual(@as(u32, 2), r.overdue);
    try testing.expectEqual(before + 2, fuse_op_watchdog_overdue.load());
    // A second scan observes them again (one observation per scan per stuck
    // op) and runs the installed worker census once, after the wedge line.
    const Census = struct {
        calls: u32 = 0,
        fn call(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
        }
    };
    var census: Census = .{};
    reg.setCensusHook(.{ .ctx = &census, .call = &Census.call });
    log.testing.expectErrorLogs(3);
    _ = wd.tickOnce(t0 + 11 * std.time.ns_per_s);
    try log.testing.expectAllFired();
    try testing.expectEqual(before + 4, fuse_op_watchdog_overdue.load());
    try testing.expectEqual(@as(u32, 1), census.calls);
    // Released: gone from the next scan; nothing overdue runs no census, and
    // a cleared hook runs none either.
    reg.release(a);
    reg.release(far);
    r = wd.tickOnce(t0 + 16 * std.time.ns_per_s);
    try testing.expectEqual(@as(u32, 0), r.in_flight);
    try testing.expectEqual(@as(u32, 0), r.overdue);
    try testing.expectEqual(@as(u32, 1), census.calls);
    reg.setCensusHook(null);
    try testing.expectEqual(@as(u64, 4), wd.ticks.load(.monotonic));
}

test "the watchdog never cancels: a slot that stays claimed across many ticks is reported every time once its age's lower bound crosses, and its state word is never touched" {
    var reg = try Registry.init(testing.allocator, 1);
    defer reg.deinit();
    var wd = Watchdog.init(&reg);
    reg.refreshes = 0; // the init's real-clock seed is not this fake clock's (see the lower-bound test)
    const t0: u64 = 50 * std.time.ns_per_s;
    reg.refreshCoarse(t0);
    const s = reg.claim(.fsync, 5, 55).?;
    // The first tick after the claim knows only that the op is younger
    // than one tick: nothing reported.
    const first = t0 + 6 * std.time.ns_per_s;
    const r0 = wd.tickOnce(first);
    try testing.expectEqual(@as(u32, 0), r0.overdue);
    // The class's threshold derives from the process-wide latency
    // histogram, which earlier tests in this process fed (the floor alone
    // when none did): the later ticks sit past it, whatever ran before.
    const thr = deriveThresholds()[@backingInt(op_trace.OpClass.of(.fsync))];
    var i: u64 = 1;
    while (i < 6) : (i += 1) {
        log.testing.expectErrorLogs(2);
        _ = wd.tickOnce(first + thr + (i - 1) * TICK_NS);
        try log.testing.expectAllFired();
        try testing.expectEqual(@as(u32, 1), s.state.load(.acquire));
    }
    reg.release(s);
}

test "the age lower bound: an op claimed since the previous tick is never overdue at this tick however the tick jittered (the phantom 5.3 s stall); it is reported at the next one with ≥ one tick; a claim older than the history is bounded by the oldest stamp, never overstated" {
    var reg = try Registry.init(testing.allocator, 1);
    defer reg.deinit();
    var wd = Watchdog.init(&reg);
    // `init` seeds the history with the REAL clock; a fake-clock test owns
    // its history (a host 100–105 s after boot put the real stamp between
    // t0 and t1 and the bound read 326 ms: the gate train's first run
    // after a reboot).
    reg.refreshes = 0;
    const t0: u64 = 100 * std.time.ns_per_s;
    reg.refreshCoarse(t0);
    // Eight storm writes claimed 300 ms before the next tick, which lands
    // 326 ms late: judged `now − stamp` they would all read 5326 ms old.
    var held: [8]*OpSlot = undefined;
    for (&held, 0..) |*h, i| h.* = reg.claim(.write, @intCast(i), @intCast(i)).?;
    const t1 = t0 + TICK_NS + 326 * std.time.ns_per_ms;
    const r1 = wd.tickOnce(t1);
    try testing.expectEqual(@as(u32, 8), r1.in_flight);
    try testing.expectEqual(@as(u32, 0), r1.overdue);
    try testing.expectEqual(@as(u64, 0), reg.ageLowerBound(t1, t0));
    // Still in flight one tick later: at least 5 s old now — reported.
    const t2 = t1 + TICK_NS;
    try testing.expectEqual(TICK_NS, reg.ageLowerBound(t2, t0));
    log.testing.expectErrorLogs(9);
    const r2 = wd.tickOnce(t2);
    try log.testing.expectAllFired();
    try testing.expectEqual(@as(u32, 8), r2.overdue);
    for (held) |h| reg.release(h);
    // A claim under the current stamp has a lower bound of 0.
    try testing.expectEqual(@as(u64, 0), reg.ageLowerBound(t2 + 1, t2));
    // Older than the whole history: bounded by the oldest kept stamp.
    var t = t2;
    var k: usize = 0;
    while (k < REFRESH_HISTORY + 2) : (k += 1) {
        t += TICK_NS;
        reg.refreshCoarse(t);
    }
    const oldest = t - (REFRESH_HISTORY - 1) * TICK_NS;
    try testing.expectEqual(t - oldest, reg.ageLowerBound(t, t0));
    try testing.expect(reg.ageLowerBound(t, t0) < t - t0);
}

test "the watchdog loop runs on an Io and stops at the next tick" {
    var reg = try Registry.init(testing.allocator, 1);
    defer reg.deinit();
    var wd = Watchdog.init(&reg);
    wd.requestStop();
    // Stopped before the first sleep: returns without a tick.
    wd.run(testing.io);
    try testing.expectEqual(@as(u64, 0), wd.ticks.load(.monotonic));
}
