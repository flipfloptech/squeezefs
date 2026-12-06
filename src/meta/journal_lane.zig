//! The journal lane: ONE OS thread per writable metadata volume that owns
//! the volume's journal io_uring and parks IN it (charter §5.2 "Both stages
//! run on ONE OS thread per writable volume (`sqz-jrnl<N>`)", §5.1 "Device
//! posture"; `docs/porting/kv_journal_ledger.md` §3.4–3.5;
//! `docs/porting/kv_tree_cache_commit_survey.md` §2.3, §2.6, §3.5, §7 row 11;
//! `docs/decisions/0001-executor-is-an-io-implementation.md` §2; decision
//! 0002 row 6). Linux only.
//!
//! WHY one thread that owns the ring: on the shared `sqz-meta` pool the
//! completion's cross-thread wake hop measured 746/664 µs of a 1,209/1,130 µs
//! journal-write round trip — 62 % / 59 % (C-2,
//! `.benchmarks/2026-09-03-c2-uring-fs-completion-hop.md`); the lane takes it
//! to 53–107 µs. Here a task wake (the eventfd READ the lane keeps armed)
//! and a device CQE are ONE `io_uring_enter` wait, and the thread that reaps
//! the CQE is the thread that runs the durability protocol and acks — no
//! scheduler wake, no run-queue wait behind the serve plane.
//!
//! The thread IS an `exec.Lane` of class `.journal`: its ring is the lane's
//! `ParkedRing` (the eventfd wake through the SeqCst coalescer, the armed
//! READ, the submit-first EXT_ARG park, the dead-ring park), its park is the
//! lane's pass, its timers the lane's heap. Stage B lives on it twice over:
//!
//!   - the lane's `Resident` (the CQE sink): every run's WRITE SQE and the
//!     one FSYNC are tagged in the resident space and routed here at the
//!     lane's reap — a run advances or finishes, a window lands, the barrier
//!     records its outcome — then the stage-B fiber is woken;
//!   - the stage-B FIBER: scans the inbound queue, issues the runs, and runs
//!     the protocol per group: complete every landed window's reservation in
//!     journal order → ONE completed-prefix wait → verdicts (a failed window:
//!     the seq-conditional rollback hook, the failure latch, a checkpoint
//!     past the permanent hole) → hole checkpoints for acked windows with
//!     in-window apply failures → ONE barrier (`FSYNC|DATASYNC` on the same
//!     ring; strict cadence = per group, else `needs_flush` at the flush
//!     interval) → acks in journal order, through the window's `DoneHook`
//!     on this thread (the conveyor's fan-out) or a ticket. Acks only after
//!     the entry landed; strict: after the barrier. Its park is a fiber park
//!     (the lane keeps reaping), bounded by the backstop while a completion
//!     is owed and by the flush due when a coalesced barrier is pending.
//!
//! The conveyor's apply pass is a second fiber on the SAME lane (the backend
//! spawns it): a window it hands off is admitted right here, on this thread,
//! and its SQEs ride the lane's next enter — stage A and stage B never cross
//! a thread. A window from another thread (the tests' submitters) reaches
//! the fiber through the bounded inbound queue and one coalesced wake.
//!
//! An `fsync` takes no cell: it is a waiter on the lane's barrier sequence
//! (`BarrierWaiter`, a node on its caller's frame, pushed on an unbounded
//! inbox) — every fsync admitted between two barrier starts shares the one
//! barrier that covers their landings, so an fsync storm waits and never
//! meets a full lane (decision 0003 §BO.1).
//!
//! Two writer classes share the ONE reservation core: user windows (the
//! conveyor's; stage B's groups, acks and barriers) and STRUCTURAL entries
//! (the SMO task's and the rollback's compensation — `submitStructural`):
//! issued through the same aligned-run path, answered when they LAND (their
//! caller completes the reservation and kicks, as the registry's prefix law
//! requires), never grouped, never barriered here. A lane-thread caller of
//! either class (the pass fiber, the stage-B fiber inside a hook) is served
//! on its own thread: its request is admitted directly and its wait is a
//! fiber park — a queue only the parked fiber scans would be a wait on
//! itself. Every OTHER waiter (a handler fiber's `fsync`, the checkpoint
//! thread's structural entry) parks through the lane's wait route
//! (`routeWaits`, the backend installs it at open): a fiber alone in the
//! executor's futex table, a raw thread on the counted kernel wait —
//! decision 0001's 2026-10-18 amendment, extended here; a bare lane keeps
//! the raw futex on both sides.
//!
//! Zig has no unwinding panics: where the reference panic-guards its lane
//! task (`LaneSentinel`), a panic on this thread aborts the process — fail
//! loud. Every recoverable outcome is an error union answered through the
//! request's cell, and every "cannot happen" is a counted tripwire.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const align_probe = @import("../io/align_probe.zig");
const clock = @import("../core/clock.zig");
const counters = @import("../core/counters.zig");
const derive = @import("../core/derive.zig");
const errors = @import("../core/errors.zig");
const log = @import("../core/log.zig");
const uring_fs = @import("../io/uring_fs.zig");
const completion = @import("../sync/completion.zig");
const futex = @import("../sync/futex.zig");
const mpmc = @import("../sync/mpmc.zig");
const exec_lane = @import("../exec/lane.zig");
const fiber_mod = @import("../exec/fiber.zig");
const group_mod = @import("../exec/group.zig");
const sqz_io = @import("../exec/sqz_io.zig");
const jc = @import("journal_core.zig");
const journal = @import("journal.zig");
const journal_guard = @import("guard.zig");
const checkpoint = @import("checkpoint.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("journal_lane is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

pub const Reservation = jc.Reservation;
pub const SeqSpan = jc.SeqSpan;
pub const WriteOp = journal.WriteOp;
pub const Lane = exec_lane.Lane;
pub const Fiber = fiber_mod.Fiber;

// ---------------------------------------------------------------------------
// Constants — value and WHY.
// ---------------------------------------------------------------------------

/// SQ depth of a volume's journal ring: a window's entries (≤ the commit
/// batch cap, each one or two segment SQEs plus its owned page headers on an
/// unpadded ring; one aligned run per contiguous span on a padded one) plus
/// the wake READ and the one barrier; the SQ-full arm (`submit()` then push
/// again) covers a wider chained batch, so the depth bounds a pass, not a
/// window.
pub const ring_entries: u16 = 512;

/// Fibers on a journal lane: the stage-B fiber, the conveyor's pass fiber,
/// and slack for a same-lane caller of `fsync` or a later lane-resident
/// helper. Each carries the journal-class stack (`fiber.stackSizeFor`).
pub const lane_fibers: u32 = 8;

/// The park's backstop while the lane OWES a completion (a run, a prefix, a
/// barrier): a CQE or a kick always arrives first on a healthy lane, so a
/// tick here is a rescue (`journal_lane_park_tick_rescues` ≈ 0) — 100 ms is
/// three orders above the quiet journal round trip (116 µs) and a tenth of
/// the 1 s checkpoint cadence it would otherwise hold back.
pub const park_backstop_ns: u64 = 100 * std.time.ns_per_ms;

/// Resident tags on the lane's ring: the one barrier at the top of the
/// resident space, run slots from its bottom; a slot index past the space
/// is refused at issue (`SubmissionQueueOverflow`), which the SQ depth makes
/// unreachable short of a storm the ring itself could not carry.
const ud_barrier: u64 = exec_lane.resident_ud_max;
const ud_slot_base: u64 = exec_lane.resident_ud_min;
const max_slots: u64 = ud_barrier - ud_slot_base;

/// Inbound cells (= requests the lane can hold): one per ring page at spawn,
/// floored for tiny test rings, capped where a 32 MiB ring's 8192 pages
/// exceed any useful in-flight depth. The RING does not bound the windows
/// in them: a sub-page grain packs several windows into a page (the
/// buffered posture, a 512 B device) and a joined ring grows past the
/// pages its lane was spawned for — the conveyor's window gate does
/// (`windowCells`).
pub fn inboundCap(pages: u64) usize {
    return @intCast(derive.clamp(derive.nextPow2(pages), 64, 8192));
}

/// The windows' share of the cells, on a free list of its own: the
/// conveyor admits at most `windowCells − 1` windows in flight (one more
/// cell sits between a window's terminal hook and its give-back), so a
/// window's submit never meets an empty pool; structural entries take the
/// other half and wait on their own — never a window's cell (a window
/// refused at its handoff is the `meta_conveyor_pass_panics` tripwire). A
/// barrier takes no cell at all (`BarrierWaiter`). Half: the 128-cell
/// floor ring's user slice admits ≤ 61 windows, under the share's 63, and
/// the structural entries keep 64 cells.
pub fn windowCells(pages: u64) usize {
    return inboundCap(pages) / 2;
}

// ---------------------------------------------------------------------------
// The flush cadence knob.
// ---------------------------------------------------------------------------

pub const Cadence = struct {
    /// `interval_ms == 0`: ONE barrier per group before any ack.
    strict: bool,
    interval_ns: u64,
};

pub fn cadenceFrom(interval_ms: u64) Cadence {
    return .{ .strict = interval_ms == 0, .interval_ns = interval_ms * std.time.ns_per_ms };
}

/// The cadence over the checkpointer's ONE flush-interval derivation (the
/// explicit row wins; 0 = strict): the lane and the tick period read the
/// same number from the same place.
pub fn resolveFlushCadence(env: *const std.process.Environ.Map) Cadence {
    return cadenceFrom(checkpoint.flushIntervalMsFromEnv(env));
}

// ---------------------------------------------------------------------------
// Errors: the ONE set (`core/errors.zig`). The lane's own members —
// `VolumeFailed` (the FAILED latch), `LaneStopped`, `LaneQueueFull` (the
// inbound backpressure, `journal_lane_queue_full`), `HoleCheckpointFailed`
// — are rows of that table.
// ---------------------------------------------------------------------------

pub const Error = errors.Error;
pub const ErrorClass = errors.Class;
pub const classOf = errors.classOf;

/// A submission's refusals, answered on the submitting thread before
/// anything is queued (everything after is the ticket's outcome).
pub const SubmitError = error{ UnalignedDirectWrite, VolumeFailed, LaneStopped, LaneQueueFull };

pub const SpawnError = error{ OutOfMemory, RingSetupFailed, ThreadSpawnFailed, DeviceOpenFailed } || uring_fs.RegisterError;

/// A CQE's `res`: negative is `-errno`.
fn cqeError(res: i32) Error {
    return errors.fromCqeRes(res);
}

// ---------------------------------------------------------------------------
// Observability (charter §10). Process-global counters for the stats face;
// per-lane mirrors for the engagement assertions.
// ---------------------------------------------------------------------------

pub const Stats = struct {
    /// One per writable volume's lane (`journal_lanes_spawned`).
    lanes_spawned: counters.ShardedCounter = .{},
    /// Lanes between spawn and exit (`journal_lanes_live`).
    lanes_live: counters.Gauge = .{},
    /// User windows issued on a lane's own ring (`journal_ring_lane_writes`
    /// — the engagement instrument: ≡ conveyor passes on a lane mount).
    lane_writes: counters.ShardedCounter = .{},
    /// Structural entries (SMO, compensation) issued on the lane
    /// (`journal_lane_structural_writes`).
    structural_writes: counters.ShardedCounter = .{},
    /// Bytes the lane's ring landed on the metadata device
    /// (`journal_lane_write_bytes`, per WRITE CQE): one of the two
    /// device-write arms of the metadata-WRITE ledger (the other is
    /// `meta_io_write_bytes`, the io pool's); their sum is the daemon's
    /// view of the META namespace's diskstats (decision 0003 §L).
    write_bytes: counters.ShardedCounter = .{},
    write_failures: counters.ShardedCounter = .{},
    rollbacks: counters.ShardedCounter = .{},
    barriers_strict: counters.ShardedCounter = .{},
    barriers_coalesced: counters.ShardedCounter = .{},
    barrier_failures: counters.ShardedCounter = .{},
    /// The wake economy of the stage-B fiber: eventfd writes paid by its
    /// wakers vs elided (the delivery word found it scheduled or running,
    /// the coalescer found a write pending, or the waker was on the lane
    /// itself). `writes ÷ (writes + elided)` ≈ 1 under saturation = the
    /// coalescing stopped (the `transport_wake_{writes,elided}` law).
    wake_writes: counters.ShardedCounter = .{},
    wake_elided: counters.ShardedCounter = .{},
    /// Fiber parks COMPLETED (a CQE, a wake or a tick ended them); an idle
    /// lane sits inside one untimed park and adds nothing here.
    parks: counters.ShardedCounter = .{},
    /// Backstop-ended parks whose re-check found PROGRESS with no wake
    /// delivered (a lost kick absorbed by the tick) — must stay 0.
    park_tick_rescues: counters.ShardedCounter = .{},
    /// Backstop-ended parks whose re-check found nothing moved: the owed
    /// completion is still at the device (slow, not lost). Reporting.
    park_backstop_ticks: counters.ShardedCounter = .{},
    prefix_waits: counters.ShardedCounter = .{},
    /// Ticket waits from OFF the lane thread, by what parked: a fiber on
    /// another lane in the executor's futex table (its lane thread ran on —
    /// `journal_lane_wait_fiber_parks`) vs a raw thread on the kernel
    /// futex (`journal_lane_wait_raw_parks`: the checkpoint thread, tests,
    /// a lane without a route). On a serving mount a handler's fsync is a
    /// fiber park; a same-lane fiber's wait is neither (its own park).
    wait_fiber_parks: counters.ShardedCounter = .{},
    wait_raw_parks: counters.ShardedCounter = .{},
    /// `journal_lane_fsync_waiters_hwm`: the most fsyncs one lane held
    /// admitted at once (`BarrierWaiter`s awaiting their barrier) — past
    /// the request cells (64 on a floor ring) is the storm that answered
    /// EAGAIN before §BO.1.
    fsync_waiters_hwm: counters.Gauge = .{},
    /// Covering fsyncs (decision 0003 §CH) answered by the barrier already
    /// in flight at their admission — its floor covered them — and those
    /// whose cover was durable when the lane admitted them (no barrier).
    fsync_joins: counters.ShardedCounter = .{},
    fsync_durable_at_admit: counters.ShardedCounter = .{},
    queue_full: counters.ShardedCounter = .{},
    volumes_failed: counters.ShardedCounter = .{},
    /// Rings that died under a lane (`io_uring_enter` / the CQE read
    /// failed): each latches its volume FAILED.
    rings_dead: counters.ShardedCounter = .{},
    cqe_orphan: counters.Tripwire = .init("journal_lane_cqe_orphan"),
    queue_push_with_cell: counters.Tripwire = .init("journal_lane_queue_push_with_cell"),
    /// A user window acked below the previous ack's journal position: the
    /// in-order fan-out is a construction law, so this must stay 0.
    ack_out_of_order: counters.Tripwire = .init("journal_lane_ack_out_of_order"),
};

pub var stats: Stats = .{};

/// `{"journal_lanes_spawned":n,…}`
pub fn writeStatsJson(w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{{\"journal_lanes_spawned\":{d},\"journal_lanes_live\":{d},\"journal_ring_lane_writes\":{d},\"journal_lane_structural_writes\":{d},\"journal_lane_write_bytes\":{d},\"journal_lane_write_failures\":{d},\"journal_lane_rollbacks\":{d},\"journal_lane_barriers_strict\":{d},\"journal_lane_barriers_coalesced\":{d},\"journal_lane_barrier_failures\":{d},\"journal_lane_wake_writes\":{d},\"journal_lane_wake_elided\":{d},\"journal_lane_parks\":{d},\"journal_lane_park_tick_rescues\":{d},\"journal_lane_park_backstop_ticks\":{d},\"journal_lane_prefix_waits\":{d},\"journal_lane_wait_fiber_parks\":{d},\"journal_lane_wait_raw_parks\":{d},\"journal_lane_fsync_waiters_hwm\":{d},\"journal_lane_fsync_joins\":{d},\"journal_lane_fsync_durable_at_admit\":{d},\"journal_lane_queue_full\":{d},\"journal_lane_volumes_failed\":{d},\"journal_lane_rings_dead\":{d},\"journal_lane_cqe_orphan\":{d},\"journal_lane_ack_out_of_order\":{d}}}", .{
        stats.lanes_spawned.load(),
        stats.lanes_live.load(),
        stats.lane_writes.load(),
        stats.structural_writes.load(),
        stats.write_bytes.load(),
        stats.write_failures.load(),
        stats.rollbacks.load(),
        stats.barriers_strict.load(),
        stats.barriers_coalesced.load(),
        stats.barrier_failures.load(),
        stats.wake_writes.load(),
        stats.wake_elided.load(),
        stats.parks.load(),
        stats.park_tick_rescues.load(),
        stats.park_backstop_ticks.load(),
        stats.prefix_waits.load(),
        stats.wait_fiber_parks.load(),
        stats.wait_raw_parks.load(),
        stats.fsync_waiters_hwm.load(),
        stats.fsync_joins.load(),
        stats.fsync_durable_at_admit.load(),
        stats.queue_full.load(),
        stats.volumes_failed.load(),
        stats.rings_dead.load(),
        stats.cqe_orphan.load(),
        stats.ack_out_of_order.load(),
    });
}

/// Per-lane mirrors (the lane thread writes; any thread reads).
pub const LaneSnapshot = struct {
    lane_writes: u64,
    structural_writes: u64,
    /// Write runs pushed to the ring (a short write's re-push included):
    /// one CQE each, so one fiber wake at most each.
    runs: u64,
    parks: u64,
    tick_rescues: u64,
    backstop_ticks: u64,
    wake_writes: u64,
    wake_elided: u64,
    barriers_strict: u64,
    barriers_coalesced: u64,
    barrier_failures: u64,
    prefix_waits: u64,
    acks: u64,
    /// `io_uring_enter` calls the lane's ring paid (`exec.Lane.enters`).
    enters: u64,
    /// Covering fsyncs (`requestBarrierCovering`) a barrier already in
    /// flight answered, and those already durable at their admission.
    fsync_joins: u64,
    fsync_durable_at_admit: u64,
};

const LaneStats = struct {
    lane_writes: std.atomic.Value(u64) = .init(0),
    structural_writes: std.atomic.Value(u64) = .init(0),
    runs: std.atomic.Value(u64) = .init(0),
    parks: std.atomic.Value(u64) = .init(0),
    tick_rescues: std.atomic.Value(u64) = .init(0),
    backstop_ticks: std.atomic.Value(u64) = .init(0),
    wake_writes: std.atomic.Value(u64) = .init(0),
    wake_elided: std.atomic.Value(u64) = .init(0),
    barriers_strict: std.atomic.Value(u64) = .init(0),
    barriers_coalesced: std.atomic.Value(u64) = .init(0),
    barrier_failures: std.atomic.Value(u64) = .init(0),
    prefix_waits: std.atomic.Value(u64) = .init(0),
    acks: std.atomic.Value(u64) = .init(0),
    fsync_joins: std.atomic.Value(u64) = .init(0),
    fsync_durable_at_admit: std.atomic.Value(u64) = .init(0),

    fn bump(v: *std.atomic.Value(u64)) void {
        _ = v.fetchAdd(1, .monotonic);
    }

    fn snapshot(self: *const LaneStats, enters: u64) LaneSnapshot {
        return .{
            .lane_writes = self.lane_writes.load(.monotonic),
            .structural_writes = self.structural_writes.load(.monotonic),
            .runs = self.runs.load(.monotonic),
            .parks = self.parks.load(.monotonic),
            .tick_rescues = self.tick_rescues.load(.monotonic),
            .backstop_ticks = self.backstop_ticks.load(.monotonic),
            .wake_writes = self.wake_writes.load(.monotonic),
            .wake_elided = self.wake_elided.load(.monotonic),
            .barriers_strict = self.barriers_strict.load(.monotonic),
            .barriers_coalesced = self.barriers_coalesced.load(.monotonic),
            .barrier_failures = self.barrier_failures.load(.monotonic),
            .prefix_waits = self.prefix_waits.load(.monotonic),
            .acks = self.acks.load(.monotonic),
            .enters = enters,
            .fsync_joins = self.fsync_joins.load(.monotonic),
            .fsync_durable_at_admit = self.fsync_durable_at_admit.load(.monotonic),
        };
    }
};

// ---------------------------------------------------------------------------
// Test seams (one load each when unarmed; `SQUEEZEFS_TEST_*`-class hooks
// that hold the exact window a pin needs — never a sleep).
// ---------------------------------------------------------------------------

pub const TestSeams = struct {
    /// While > 0 each admitted window is failed synthetically (no SQE is
    /// issued, its bytes never land, outcome `fail_errno`'s class —
    /// `InputOutput` when unset) — the torn-run shape of the reference's
    /// `arm_torn_write(keep = 0)`; with `.BADE` it is the fence on an
    /// ENTRY-WRITE CQE (the O_DIRECT conflict site).
    fail_windows: std.atomic.Value(u32) = .init(0),
    /// The errno the two injections above and below carry (`@backingInt`
    /// of a `linux.E`; 0 = EIO).
    fail_errno: std.atomic.Value(u32) = .init(0),
    /// While > 0 each barrier the lane starts is failed synthetically with
    /// `fail_errno`'s class before any FSYNC SQE is issued (the fence on a
    /// BARRIER CQE, `uring_fs::arm_barrier_error(EBADE)`'s shape).
    fail_barriers: std.atomic.Value(u32) = .init(0),
    /// 1 ⇒ the stage-B fiber publishes `held = 1` and holds the lane thread
    /// at the top of its next poll (BEFORE its scan), so a test can publish
    /// N messages between two polls deterministically.
    hold_before_scan: std.atomic.Value(u32) = .init(0),
    held: std.atomic.Value(u32) = .init(0),
    /// 1 ⇒ the stage-B fiber's next poll kills the ring after its scan, as
    /// a failed `io_uring_enter` would (every in-flight op fails, the
    /// volume latches FAILED); self-disarming.
    kill_ring: std.atomic.Value(u32) = .init(0),
    /// 1 ⇒ an admitted window's runs are NOT issued until the seam clears
    /// (the fiber issues them at a later poll): the device-is-slow shape —
    /// a completion owed past the backstop with nothing lost.
    delay_issue: std.atomic.Value(u32) = .init(0),
    /// 1 ⇒ a barrier's CQE is recorded but the fiber does not fold it
    /// (`barrierDone`) until the seam clears and the lane is kicked: the
    /// barrier stays IN FLIGHT while the fiber admits requests (the join's
    /// window, decision 0003 §CH).
    hold_barrier_fold: std.atomic.Value(u32) = .init(0),
    /// N > 0 ⇒ no lane starts a COALESCED barrier (the cadence's or one an
    /// fsync pulled) while fewer than N fsyncs wait on it; the first lane
    /// holding N at once spends the seam (stores 0) and barriers. A lane
    /// that is stopping or whose ring is dead is never held, and neither is
    /// the strict cadence's group barrier (its acks ride it).
    /// `SQUEEZEFS_TEST_BARRIER_HOLD_FSYNCS` arms it at the mount's first
    /// create (decision 0003 §CO.31).
    barrier_hold_fsyncs: std.atomic.Value(u32) = .init(0),
};

pub var test_seams: TestSeams = .{};

/// The injected failure's class (`fail_errno` through the ONE table).
fn injectedError() Error {
    const raw = test_seams.fail_errno.load(.acquire);
    if (raw == 0) return error.InputOutput;
    return errors.fromErrno(@fromBackingInt(@intCast(@as(u16, @intCast(raw)))));
}

// ---------------------------------------------------------------------------
// Hooks the conveyor installs: all run ON the lane thread (the stage-B
// fiber), synchronously; a wait inside one is a fiber park.
// ---------------------------------------------------------------------------

pub const Hooks = struct {
    ctx: ?*anyopaque = null,
    /// A failed window's seq-conditional rollback (stage B's ONLY leaf-lock
    /// take): `span` is the window's STAMPED record-seq range (the overlay's
    /// domain), `window` its position-domain reservation (the hole).
    rollback: ?*const fn (ctx: ?*anyopaque, span: SeqSpan, window: Reservation) void = null,
    /// Checkpoint past a permanent hole ending at `padded_end` (zero ring
    /// bytes); false = the cycle could not drain (the volume escalates).
    checkpoint_past: ?*const fn (ctx: ?*anyopaque, padded_end: u64) bool = null,
    /// DUR-3: a barrier is about to be issued on this ring — its start
    /// ticket (the checkpointer's `barrierStarted`), taken BEFORE the FSYNC
    /// SQE so a ledger record pushed after the ticket is never drained by it.
    barrier_started: ?*const fn (ctx: ?*anyopaque) u64 = null,
    /// DUR-3: the barrier with `ticket` completed on the device — every
    /// record it covers becomes `reusable_upto` (the checkpointer's
    /// `barrierLanded`): the lane's barriers and the checkpointer's move the
    /// ring, the allocator's coverage clock and the elision tail on one clock.
    barrier_landed: ?*const fn (ctx: ?*anyopaque, ticket: u64) void = null,
    /// §BB.4 under §BC: the end of the furthest USER window reserved so far
    /// (the conveyor's), which a barrier request must see landed — a window
    /// whose members are still applying it is reserved and acked before the
    /// lane sees it. Null = the lane's own pending windows.
    cover_upto: ?*const fn (ctx: ?*anyopaque) u64 = null,
    /// Decision 0004 §4.5. Consulted at a write or barrier refusal, before
    /// the fence rung and the failure count. Null keeps today's path.
    /// A `.held` write waits on `word` and is re-issued once it clears.
    /// A `.retry` write or barrier is re-issued once (the hook spends a credit).
    readmit: ?journal_guard.member_fence.Hook = null,
    /// The member-fence resolution word a held write waits on. Null: a
    /// `.held` answer returns `error.Held` without waiting (today's tests).
    word: ?*journal_guard.member_fence.Resolution = null,
    /// DC22 in-flight command tracker for a joined volume (`member_fence.WithdrawDrain`).
    withdraw_drain: ?*journal_guard.member_fence.WithdrawDrain = null,
};

// ---------------------------------------------------------------------------
// Requests, outcomes, the per-request cell.
// ---------------------------------------------------------------------------

/// One window: the batch's ONE registered reservation and the aligned runs
/// `journal.buildBatchWrite` produced for it. `ops` and their bytes must
/// stay alive until the ticket's outcome is observed (the kernel DMAs from
/// them); the lane completes `window` in the registry — the caller never
/// does.
pub const WriteRequest = struct {
    window: Reservation,
    /// The window's first record stamp (`reserveRegistered`'s `seq_base`).
    seq_base: u64,
    ops: []const WriteOp,
    /// Accounting: surviving entries and the image's device terms
    /// (`journal.WriteImage.acct`; the ledger's ONE site is the verdict).
    entries: u64,
    acct: journal.WriteAccounting,
    /// The window had in-window apply failures (rolled-back members): the
    /// survivors' ack waits for a checkpoint past the window.
    apply_holes: bool = false,
};

pub const Outcome = struct {
    result: Error!void,
    /// Lane-wide ack sequence: strictly increasing in journal order
    /// (0 for a structural entry: answered at landing, not acked).
    ack_seq: u64,
    landed_ns: u64,
    acked_ns: u64,
};

/// A window's terminal-outcome hook (`submitWriteBatchDetached`): runs ON
/// the lane thread at the ack instant, in journal order, instead of a
/// ticket — the conveyor's fan-out (guards drop, then the committers'
/// oneshots), so the thread that reaped the CQE is the thread that acks
/// (no scheduler hop between landing and answer). A wait inside is a fiber
/// park, never a wait on this lane's own tickets.
pub const DoneHook = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, outcome: Outcome) void,
};

const Kind = enum(u8) {
    /// A user window: grouped, verdicted, barriered, acked in journal order.
    window,
    /// A structural entry: answered when its runs landed.
    structural,
};

/// One request = one cell: the caller fills it, publishes it, parks on
/// `done`; the lane owns it from the admit to the publish of the outcome.
/// The queue push (release) / pop (acquire) orders a foreign caller's fill
/// before the lane's reads; the `done` release orders the lane's outcome
/// before the caller's acquire.
const Cell = struct {
    kind: Kind = .window,
    window: Reservation = .{ .start = 0, .len = 0, .pad = 0 },
    seq_base: u64 = 0,
    ops: []const WriteOp = &.{},
    entries: u64 = 0,
    acct: journal.WriteAccounting = .{},
    apply_holes: bool = false,
    /// Detached window: the hook answers and the lane frees the cell.
    done_hook: ?DoneHook = null,
    /// A ticket waiter that is a fiber on THIS lane (set by `Ticket.wait`
    /// before it parks, read by the lane's deliver — one thread).
    waiter: ?*Fiber = null,
    // ---- lane-owned ----
    runs_in_flight: u32 = 0,
    first_err: ?Error = null,
    landed: bool = false,
    landed_ns: u64 = 0,
    verdict: Error!void = {},
    /// The ONE completion cell (`sync/completion.zig`): pending until the
    /// lane publishes the outcome.
    done: completion.Completion(Outcome) = .{},

    fn resetAs(self: *Cell, kind: Kind) void {
        self.kind = kind;
        self.window = .{ .start = 0, .len = 0, .pad = 0 };
        self.seq_base = 0;
        self.ops = &.{};
        self.entries = 0;
        self.acct = .{};
        self.apply_holes = false;
        self.done_hook = null;
        self.waiter = null;
        self.runs_in_flight = 0;
        self.first_err = null;
        self.landed = false;
        self.landed_ns = 0;
        self.verdict = {};
    }
};

/// The awaitable handle of a submitted request. `wait` / `poll` CONSUME it
/// (the cell returns to the lane's pool) — observe once.
pub const Ticket = struct {
    lane: *JournalLane,
    cell: u32,

    /// Park until the outcome: a fiber on the lane's own thread parks as a
    /// fiber (the lane keeps reaping — its own CQE is what answers it); any
    /// other caller parks through the lane's wait route
    /// (`JournalLane.wait_io`): a fiber on ANOTHER lane alone, in the
    /// executor's futex table (its lane thread runs the fibers homed there
    /// for the whole wait), a raw thread on the counted kernel wait; a
    /// lane without a route parks the caller thread on the cell's raw
    /// futex.
    pub fn wait(self: Ticket) Outcome {
        const c = &self.lane.cells[self.cell];
        const o = awaitOutcome(self.lane, &c.done, &c.waiter);
        self.lane.freeCell(self.cell);
        return o;
    }

    /// Non-blocking: null while the lane still owns the cell.
    pub fn poll(self: Ticket) ?Outcome {
        const o = self.lane.cells[self.cell].done.poll() orelse return null;
        self.lane.freeCell(self.cell);
        return o;
    }
};

/// An fsync's place in the lane's barrier sequence (decision 0003 §BO.1):
/// a node on the CALLER's frame, never a cell. `requestBarrier` pushes it
/// on the lane's fsync inbox (one CAS); the lane's next scan stamps it
/// with the next barrier's ticket and the cover of every window admitted
/// so far and links it on the waiter list; the first barrier that started
/// after it with that cover landed answers it. Every fsync admitted
/// between two barrier starts shares that one barrier: an fsync needs a
/// barrier that covers its landing, not a barrier of its own — so it takes
/// nothing bounded and never meets a full lane. It waits; it never
/// refuses (a refusal reached fsync(2) as EAGAIN, an errno POSIX fsync
/// never answers and no application retries). The node must stay put
/// from `requestBarrier` until `wait` returns or `poll` answers.
pub const BarrierWaiter = struct {
    lane: ?*JournalLane = null,
    /// The inbox's link, then (lane thread only) the waiter list's.
    next: ?*BarrierWaiter = null,
    /// Lane thread only: the ticket of the barrier that satisfies it — a
    /// barrier STARTED after the admission (one in flight may predate a
    /// landing the fsync must cover).
    need_barrier: u64 = 0,
    /// Lane thread only (§BB.4): the position every window admitted before
    /// it ends by — the barrier that answers it must have started with
    /// every pending window below this landed.
    cover_upto: u64 = 0,
    /// The caller's own cover (`requestBarrierCovering`, decision 0003
    /// §CH): the position it needs durable — its inode's last entry —
    /// instead of every window admitted so far. Such a request is answered
    /// at once when the lane's durable floor is there, and JOINS the
    /// barrier in flight when that barrier's floor is.
    want: ?u64 = null,
    /// A waiter that is a fiber on THIS lane (set by `wait` before it
    /// parks, read by the lane's answer — one thread).
    waiter: ?*Fiber = null,
    done: completion.Completion(Outcome) = .{},

    /// Park until the outcome, by the ticket's routes (`awaitOutcome`).
    pub fn wait(self: *BarrierWaiter) Outcome {
        return awaitOutcome(self.lane.?, &self.done, &self.waiter);
    }

    /// Non-blocking: null while the lane has not answered.
    pub fn poll(self: *const BarrierWaiter) ?Outcome {
        return self.done.poll();
    }
};

/// Park until `done` is published: a fiber on the lane's own thread parks
/// as a fiber (the lane keeps reaping — its own CQE is what answers it);
/// any other caller parks through the lane's wait route
/// (`JournalLane.wait_io`): a fiber on ANOTHER lane alone, in the
/// executor's futex table (its lane thread runs the fibers homed there for
/// the whole wait), a raw thread on the counted kernel wait; a lane
/// without a route parks the caller thread on the raw futex.
fn awaitOutcome(lane: *JournalLane, done: *completion.Completion(Outcome), waiter: *?*Fiber) Outcome {
    if (lane.onLaneThread()) {
        const f = exec_lane.currentFiber().?;
        waiter.* = f;
        while (done.poll() == null) f.park();
        waiter.* = null;
        return done.poll().?;
    }
    if (lane.wait_io) |io| {
        // The only route ever installed is `SqzIo`'s, whose futex face
        // parks exactly the fibers `currentFiber` names.
        if (exec_lane.currentFiber() != null) stats.wait_fiber_parks.inc() else stats.wait_raw_parks.inc();
        return done.waitIo(io);
    }
    stats.wait_raw_parks.inc();
    return done.wait();
}

// ---------------------------------------------------------------------------
// The lane.
// ---------------------------------------------------------------------------

pub const Options = struct {
    /// The volume's metadata device (registered through `registerMetaDevice`
    /// here: the O_DIRECT posture from the first byte).
    path: []const u8,
    /// `sqz-jrnl<index>`.
    index: u16,
    core: *jc.JournalCore,
    registry: *jc.InflightRegistry,
    ring_stats: *journal.RingStats,
    hooks: Hooks = .{},
    /// The log seam is thread-local: error logs the LANE thread is expected
    /// to emit in a test (the FAILED latch, a hole checkpoint that could not
    /// drain, the lane's own dead-ring line). Applied on the lane thread;
    /// `testErrorLogsFired` reads back.
    test_error_logs: if (builtin.is_test) usize else void = if (builtin.is_test) 0 else {},
};

pub const JournalLane = struct {
    gpa: Allocator,
    path: []u8,
    index: u16,
    core: *jc.JournalCore,
    registry: *jc.InflightRegistry,
    ring_stats: *journal.RingStats,
    hooks: Hooks,
    cadence: Cadence,
    mode: uring_fs.MetaIoMode,
    /// The volume's FAILED latch: `JOURNAL_FAILURE_LATCH` consecutive
    /// journal-write (or barrier) failures; readable by every caller.
    latch: journal.FailureLatch = .{},
    /// The device fd (O_RDWR|O_CLOEXEC|O_DIRECT per posture), fixed file 0
    /// on the ring when `fixed_file` (registered on the lane thread).
    fd: linux.fd_t,
    fixed_file: bool = false,
    /// The thread, the ring, the park, the timers.
    lane: *Lane,
    /// Cells `[0, window_cells)` serve windows (`free_windows`), the rest
    /// structural entries (`free_cells`) — `windowCells`; an fsync takes
    /// none (`fsync_inbox`).
    cells: []Cell,
    window_cells: u32,
    free_windows: mpmc.BoundedMpmc(u32),
    free_cells: mpmc.BoundedMpmc(u32),
    inbound: mpmc.BoundedMpmc(u32),
    /// Foreign fsyncs not yet admitted (`BarrierWaiter`): a Treiber stack
    /// the callers push (release CAS) and the stage-B fiber's scan takes
    /// whole (acquire swap) — push-only producers and a take-all consumer,
    /// so no ABA. Unbounded by construction: the nodes are the callers'.
    fsync_inbox: std.atomic.Value(?*BarrierWaiter) = .init(null),
    /// The publish/scan ledger for the diagnostic census (`dumpAll`).
    diag: struct {
        publishes: std.atomic.Value(u64) = .init(0),
        scheduled: std.atomic.Value(u64) = .init(0),
        elided_running: std.atomic.Value(u64) = .init(0),
        elided_scheduled: std.atomic.Value(u64) = .init(0),
        elided_notified: std.atomic.Value(u64) = .init(0),
        elided_other: std.atomic.Value(u64) = .init(0),
        route_written: std.atomic.Value(u64) = .init(0),
        route_other: std.atomic.Value(u64) = .init(0),
        scans: std.atomic.Value(u64) = .init(0),
        scanned_at_publish: std.atomic.Value(u64) = .init(0),
    } = .{},
    /// Refuses new submitters (SeqCst — Dekker with `inflight_submitters`).
    closing: std.atomic.Value(bool) = .init(false),
    /// Producers inside `publish`. The closer waits for 0 before sealing.
    inflight_submitters: std.atomic.Value(u32) = .init(0),
    /// Set only after every in-flight submitter left: the fiber's
    /// disconnect signal, after which the queue can only drain.
    sealed: std.atomic.Value(bool) = .init(false),
    /// The landed floor of the last SUCCESSFUL barrier (`barrierDone`):
    /// every journal position below it is on stable media. Monotone; read
    /// off the lane by the freed-block hold (`durableFloor`).
    durable_floor: std.atomic.Value(u64) = .init(0),
    /// The stage-B fiber and the group that joins it at shutdown.
    fiber: ?*Fiber = null,
    /// Stage B's state as its fiber last parked (`writeCensus`): the
    /// phase, the windows pending, the group's prefix target, the runs on
    /// the device — mirrored once per poll for the watchdog's census.
    census_phase: std.atomic.Value(Phase) = .init(.idle),
    census_pending: std.atomic.Value(u32) = .init(0),
    census_prefix_target: std.atomic.Value(u64) = .init(0),
    census_runs: std.atomic.Value(u32) = .init(0),
    group: Io.Group = .init,
    /// The wait route (`routeWaits`): the executor's futex face every
    /// off-lane ticket waiter parks through and the lane's deliver wakes
    /// through, so a fiber on ANOTHER lane (a handler's fsync, a space
    /// retry's structural write) parks ALONE — its lane thread runs the
    /// other fibers homed there — and a raw thread takes the counted
    /// kernel wait. Null = the raw futex on both sides (a bare lane:
    /// tests, offline tools). Set once, before the first request; both
    /// sides of every cell read the same value (a cell whose waiter and
    /// completer disagreed would lose its wake). A same-lane fiber never
    /// takes it: its wait is its own park, answered by this thread.
    wait_io: ?Io = null,
    /// The lane thread's kernel tid, published at start (0 until then).
    tid: std.atomic.Value(i32) = .init(0),
    stats: LaneStats = .{},
    /// Stage B's state: lane thread only.
    w: Worker,
    test_error_logs: if (builtin.is_test) usize else void,
    test_error_logs_fired: if (builtin.is_test) std.atomic.Value(usize) else void = if (builtin.is_test) .init(0) else {},

    /// Spawn the lane for `opts.path`. The device open, the ring and the
    /// fixed-file registration happen HERE so a box that cannot give the
    /// lane a ring refuses now, not on the first commit.
    pub fn spawn(gpa: Allocator, env: *const std.process.Environ.Map, opts: Options) SpawnError!*JournalLane {
        const mode = try uring_fs.registerMetaDevice(gpa, env, opts.path);
        const self = try gpa.create(JournalLane);
        errdefer gpa.destroy(self);
        const path = try gpa.dupe(u8, opts.path);
        errdefer gpa.free(path);

        var zbuf: [linux.PATH_MAX]u8 = undefined;
        const z = align_probe.pathZ(&zbuf, opts.path) catch return error.NameTooLong;
        // WHY O_RDWR: the recovery pad's read-modify-write and a future read
        // leg share this fd; a write-only fd makes a ring READ EBADF.
        const fd_rc = linux.open(z, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .DIRECT = mode.isDirect() }, 0);
        if (linux.errno(fd_rc) != .SUCCESS) {
            log.err("journal lane {d}: opening {s} failed ({t}) — the lane cannot start", .{ opts.index, opts.path, linux.errno(fd_rc) });
            return error.DeviceOpenFailed;
        }
        const fd: linux.fd_t = @intCast(fd_rc);
        errdefer _ = linux.close(fd);

        const cap = inboundCap(opts.core.geometry().pages);
        const n_windows: u32 = @intCast(windowCells(opts.core.geometry().pages));
        const cells = try gpa.alloc(Cell, cap);
        errdefer gpa.free(cells);
        for (cells) |*c| c.* = .{};
        var free_windows = try mpmc.BoundedMpmc(u32).init(gpa, n_windows);
        errdefer free_windows.deinit(gpa);
        var free_cells = try mpmc.BoundedMpmc(u32).init(gpa, cap - n_windows);
        errdefer free_cells.deinit(gpa);
        var inbound = try mpmc.BoundedMpmc(u32).init(gpa, cap);
        errdefer inbound.deinit(gpa);
        var i: u32 = 0;
        while (i < cap) : (i += 1) std.debug.assert(if (i < n_windows) free_windows.tryPush(i) else free_cells.tryPush(i));
        var w = try Worker.init(gpa, cap);
        errdefer w.deinit(gpa);

        const page = std.heap.pageSize();
        const lane = Lane.init(gpa, .{
            .index = opts.index,
            .class = .journal,
            .fiber_capacity = lane_fibers,
            .stack_size = fiber_mod.stackSizeFor(.journal, page),
            .page = page,
            .ring_entries = ring_entries,
            .resident = .{ .ctx = self, .started = residentStarted, .cqe = residentCqe, .ringDead = residentRingDead, .stopping = residentStopping },
        }) catch return error.OutOfMemory;
        errdefer lane.deinit();

        self.* = .{
            .gpa = gpa,
            .path = path,
            .index = opts.index,
            .core = opts.core,
            .registry = opts.registry,
            .ring_stats = opts.ring_stats,
            .hooks = opts.hooks,
            .cadence = resolveFlushCadence(env),
            .mode = mode,
            .fd = fd,
            .lane = lane,
            .cells = cells,
            .window_cells = n_windows,
            .free_windows = free_windows,
            .free_cells = free_cells,
            .inbound = inbound,
            .w = w,
            .test_error_logs = opts.test_error_logs,
        };
        lane.start() catch |e| {
            log.err("journal lane {d}: the lane could not start ({s}) — the journal lane cannot start (charter §1.2: no classical fallback)", .{ opts.index, @errorName(e) });
            return switch (e) {
                error.RingSetupFailed => error.RingSetupFailed,
                error.ThreadSpawnFailed => error.ThreadSpawnFailed,
            };
        };
        errdefer lane.stopAndJoin();
        // Stage B's fiber: a group member (the lane recycles it at exit; the
        // closer joins the group), a committer (never cancelled).
        group_mod.addMember(&self.group);
        self.fiber = lane.spawn(.group, .{ .group = fiberEntry }, std.mem.asBytes(&self), &self.group, .blocked) catch {
            group_mod.removeMember(&self.group);
            log.err("journal lane {d}: the stage-B fiber could not be spawned", .{opts.index});
            return error.ThreadSpawnFailed;
        };
        stats.lanes_spawned.inc();
        registerLive(self);
        return self;
    }

    // ---- the live journal lanes, for a diagnostic dump ----

    /// Every started journal lane of the process, so the daemon's SIGQUIT
    /// dump can print each lane's own census beside its exec lane's
    /// (`dumpAll`). A fixed table claimed by CAS; `shutdown` unregisters.
    const live_cap = 64;
    var live_lanes: [live_cap]std.atomic.Value(?*JournalLane) = @splat(.init(null));

    fn registerLive(self: *JournalLane) void {
        for (&live_lanes) |*slot| if (slot.load(.acquire) == self) return;
        for (&live_lanes) |*slot| {
            if (slot.cmpxchgStrong(null, self, .acq_rel, .acquire) == null) return;
        }
    }

    fn unregisterLive(self: *JournalLane) void {
        for (&live_lanes) |*slot| {
            if (slot.load(.acquire) == self) {
                slot.store(null, .release);
                return;
            }
        }
    }

    /// Each live journal lane's census, signal-time (racy, a diagnostic):
    /// the inbound queue's depth, the cells still PENDING (claimed, not
    /// completed — a submitter is waiting on each), the worker's runs in
    /// flight / pending / group / barrier (its `owesCompletion`), the
    /// stage-B fiber's delivery word, sealed/closing. The bring-up hangs
    /// of 2026-12-06 (F3, "the early claim probes"): the mount's fiber
    /// waited on a slot-state write with the lane's exec inbox empty and
    /// its fiber idle — whether the cell was never admitted or completed
    /// without its waiter waking is what this line answers.
    pub fn dumpAll() void {
        for (&live_lanes) |*slot| {
            const l = slot.load(.acquire) orelse continue;
            // A free cell rests in `pending` (reset): the claimed ones still
            // pending are the pending minus the free pools.
            var pending_all: usize = 0;
            var lane_waiters: u32 = 0;
            for (l.cells) |*c| if (c.done.poll() == null) {
                pending_all += 1;
                if (c.waiter != null) lane_waiters += 1;
            };
            const free = l.free_windows.len() + l.free_cells.len();
            const claimed = l.cells.len - free;
            const claimed_pending = pending_all -| free;
            std.debug.print("--- journal lane {d}: inbound {d}; cells claimed {d} of {d}, pending {d} (lane-thread waiters {d}); worker runs_in_flight {d} pending {d} group {d} barrier {}; fiber state {s}; sealed {} closing {} ---\n", .{ l.index, l.inbound.len(), claimed, l.cells.len, claimed_pending, lane_waiters, l.w.runs_in_flight, l.w.pending.items.len, l.w.group.items.len, l.w.barrier_in_flight != null, if (l.fiber) |f| @tagName(f.state.load()) else "none", l.sealed.load(.acquire), l.closing.load(.acquire) });
            const d = &l.diag;
            std.debug.print("    publishes {d} (scheduled {d}; elided: running {d} scheduled {d} notified {d} other {d}); routes: written {d} other {d}; fiber scans {d}, last scan at publish {d}\n", .{ d.publishes.load(.monotonic), d.scheduled.load(.monotonic), d.elided_running.load(.monotonic), d.elided_scheduled.load(.monotonic), d.elided_notified.load(.monotonic), d.elided_other.load(.monotonic), d.route_written.load(.monotonic), d.route_other.load(.monotonic), d.scans.load(.monotonic), d.scanned_at_publish.load(.monotonic) });
        }
    }

    /// Stop + join (idempotent): refuse new submitters → wait for in-flight
    /// submitters → seal → wake the fiber → join it (it finishes every
    /// request it holds — acks, the trailing barrier — before it exits) →
    /// stop the lane thread. SYNCHRONOUS: exit cleanup has run on return.
    /// Never aborted from outside: the stop latches and the lane drains.
    pub fn shutdown(self: *JournalLane) void {
        unregisterLive(self);
        // KD20: `terminal` before the fiber is joined, so a waiter in
        // `awaitPast` wakes and takes its failure path instead of hanging.
        // Clear the pointer: `closeJudged` destroys the JoinedSet (and
        // this word) before `lane.deinit` calls `shutdown` again.
        if (self.hooks.word) |w| {
            self.hooks.word = null;
            w.terminate();
        }
        // SeqCst pairs with `publish`'s SeqCst census RMW + closing load:
        // exactly one of {closer, submitter} sees the other.
        self.closing.store(true, .seq_cst);
        while (self.inflight_submitters.load(.seq_cst) != 0) std.Thread.yield() catch {};
        // Release: every push that preceded the seal is visible to the
        // fiber's sealed-then-scan (acquire) poll.
        self.sealed.store(true, .release);
        self.wakeFiber();
        group_mod.awaitGroup(&self.group, exec_lane.currentFiber(), &.{}) catch {};
        self.lane.stopAndJoin();
    }

    pub fn deinit(self: *JournalLane) void {
        self.shutdown();
        self.lane.deinit();
        _ = linux.close(self.fd);
        self.w.deinit(self.gpa);
        self.inbound.deinit(self.gpa);
        self.free_cells.deinit(self.gpa);
        self.free_windows.deinit(self.gpa);
        self.gpa.free(self.cells);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    pub fn isFailed(self: *const JournalLane) bool {
        return self.latch.isFailed();
    }

    pub fn snapshot(self: *const JournalLane) LaneSnapshot {
        return self.stats.snapshot(self.lane.enters());
    }

    /// The lane thread's kernel tid (0 until the thread published it).
    pub fn threadId(self: *const JournalLane) i32 {
        return self.tid.load(.acquire);
    }

    pub fn testErrorLogsFired(self: *const JournalLane) usize {
        return self.test_error_logs_fired.load(.acquire);
    }

    /// The `exec.Lane` beneath: the venue for a fiber that must share this
    /// thread (the conveyor's pass).
    pub fn execLane(self: *JournalLane) *Lane {
        return self.lane;
    }

    /// Whether the caller runs on this lane's thread (a fiber there).
    pub fn onLaneThread(self: *const JournalLane) bool {
        return exec_lane.current_lane == self.lane;
    }

    /// Route every off-lane ticket wait through `io`'s futex face (the
    /// `wait_io` field doc; decision 0001 amendment 2026-10-18, extended to
    /// the journal lane). Legal only before the first request: a request
    /// in flight would have its waiter on one route and its completer on
    /// the other. The `Io` must outlive the lane: deliver wakes through it
    /// until the fiber's exit.
    pub fn routeWaits(self: *JournalLane, io: Io) void {
        std.debug.assert(self.inflight_submitters.load(.seq_cst) == 0);
        std.debug.assert(self.free_windows.len() + self.free_cells.len() == self.cells.len);
        self.wait_io = io;
    }

    /// Submit one window on the lane's ring. Refusals answer on THIS thread
    /// before anything is queued: a misaligned run (the posture law; the
    /// tripwire fires here), a FAILED volume, a stopped lane, a full queue.
    /// Everything after that is the ticket's outcome.
    pub fn submitWriteBatch(self: *JournalLane, req: WriteRequest) SubmitError!Ticket {
        return self.submitWindow(req, null);
    }

    /// `submitWriteBatch` whose outcome is DELIVERED through `done` on the
    /// lane thread (journal order, at the ack instant) rather than observed
    /// through a ticket; the cell returns to the pool right after the hook.
    /// A refusal answers here, synchronously, and the hook never runs.
    pub fn submitWriteBatchDetached(self: *JournalLane, req: WriteRequest, done: DoneHook) SubmitError!void {
        _ = try self.submitWindow(req, done);
    }

    fn submitWindow(self: *JournalLane, req: WriteRequest, done: ?DoneHook) SubmitError!Ticket {
        try self.refuseMisaligned(req.ops);
        if (self.latch.isFailed()) return error.VolumeFailed;
        const idx = self.free_windows.tryPop() orelse {
            stats.queue_full.inc();
            return error.LaneQueueFull;
        };
        const c = &self.cells[idx];
        c.resetAs(.window);
        c.window = req.window;
        c.seq_base = req.seq_base;
        c.ops = req.ops;
        c.entries = req.entries;
        c.acct = req.acct;
        c.apply_holes = req.apply_holes;
        c.done_hook = done;
        return self.publish(idx);
    }

    /// A structural entry's aligned runs (an SMO entry, the rollback's
    /// compensation): issued like a window, answered when they LANDED. The
    /// caller still completes its reservation and kicks — the registry's
    /// prefix law is its own. Never grouped, never barriered here (an SMO
    /// barriers its images before any pointer record exists; the entry's
    /// own durability rides the next barrier on the device).
    pub fn submitStructural(self: *JournalLane, ops: []const WriteOp) SubmitError!Ticket {
        try self.refuseMisaligned(ops);
        if (self.latch.isFailed()) return error.VolumeFailed;
        const idx = self.acquireCell() orelse {
            stats.queue_full.inc();
            return error.LaneQueueFull;
        };
        const c = &self.cells[idx];
        c.resetAs(.structural);
        c.ops = ops;
        return self.publish(idx);
    }

    /// `fsync`: enlist `waiter` (`BarrierWaiter`, the caller's) for the
    /// trailing coalesced barrier — answered once a barrier that STARTED
    /// after the lane admitted it completed with every window admitted
    /// before it landed (§BB.4); the outcome is `waiter.wait()`'s. Refusals
    /// answer here: a FAILED volume, a stopped lane — never a full one.
    pub fn requestBarrier(self: *JournalLane, waiter: *BarrierWaiter) SubmitError!void {
        return self.enlist(waiter, null);
    }

    /// `requestBarrier` for a caller that knows the position it needs
    /// durable (decision 0003 §CH: an fsync of one inode needs its
    /// inode's last entry, not every window the lane holds): answered once
    /// a barrier whose floor — the landed prefix when it STARTED — reaches
    /// `cover` completed: the barrier in flight at the admission when its
    /// floor does (the join: an FSYNC covers every write completed before
    /// it was issued), else the next; at the admission itself when the
    /// last completed barrier's floor does.
    pub fn requestBarrierCovering(self: *JournalLane, waiter: *BarrierWaiter, cover: u64) SubmitError!void {
        return self.enlist(waiter, cover);
    }

    fn enlist(self: *JournalLane, waiter: *BarrierWaiter, want: ?u64) SubmitError!void {
        if (self.latch.isFailed()) return error.VolumeFailed;
        waiter.* = .{ .lane = self, .want = want };
        // SeqCst RMW: pairs with `shutdown`'s SeqCst `closing` store +
        // `inflight_submitters` load (`publish`'s Dekker): a push the
        // closer did not see precedes its seal.
        _ = self.inflight_submitters.fetchAdd(1, .seq_cst);
        defer _ = self.inflight_submitters.fetchSub(1, .release);
        if (self.closing.load(.seq_cst)) return error.LaneStopped;
        if (self.onLaneThread()) {
            // The inbox is scanned only by the parked fiber: a lane-thread
            // caller is admitted at once (`publish`'s reason).
            self.admitBarriers(waiter);
        } else {
            // Release: the node's fill is visible to the scan's acquire swap.
            var head = self.fsync_inbox.load(.monotonic);
            while (true) {
                waiter.next = head;
                head = self.fsync_inbox.cmpxchgWeak(head, waiter, .release, .monotonic) orelse break;
            }
        }
        self.wakeFiber();
    }

    /// Every journal position below this is durable: windows that landed
    /// before a barrier that then completed (charter §6.2: a freed block
    /// returns to allocation only once the record that freed it is).
    pub fn durableFloor(self: *const JournalLane) u64 {
        return self.durable_floor.load(.acquire);
    }

    /// The census's stage-B half (any thread): the phase its fiber last
    /// parked in, the windows pending, the group's prefix target, the runs
    /// still on the device.
    pub fn writeCensus(self: *const JournalLane, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("stage-B {t} pending={d} prefix_target={d} runs={d}", .{
            self.census_phase.load(.monotonic),
            self.census_pending.load(.monotonic),
            self.census_prefix_target.load(.monotonic),
            self.census_runs.load(.monotonic),
        });
    }

    /// Wake the stage-B fiber without a message: the contract of every
    /// out-of-lane completer of this ring (a reservation completed elsewhere
    /// may be the one a lane group's prefix wait sits behind). A no-op once
    /// the lane is closing (its fiber drains and exits on its own).
    pub fn kick(self: *JournalLane) void {
        if (self.closing.load(.acquire)) return;
        self.wakeFiber();
    }

    /// The write law on the caller's thread: a misaligned offset or length
    /// on a direct path is REFUSED before any byte is queued — a caller bug
    /// (the aligned form belongs beside the shape). Pointers are bounced on
    /// the lane (`prepareDirectWrite` at SQE build).
    fn refuseMisaligned(self: *JournalLane, ops: []const WriteOp) SubmitError!void {
        const d = switch (self.mode) {
            .buffered => return,
            .direct => |d| d,
        };
        for (ops) |op| {
            if (op.bytes.len == 0 or align_probe.writeShapeAligned(op.offset, op.bytes.len, d.grain)) continue;
            var buf: [512]u8 = undefined;
            const detail = std.fmt.bufPrint(&buf, "direct journal write at offset {d} of {d} bytes to {s} is not aligned to the device grain ({d} B) — a caller bug: the aligned form belongs beside the shape", .{ op.offset, op.bytes.len, self.path, d.grain }) catch "direct journal write misaligned";
            uring_fs.stats.unaligned_refusals.fire(detail);
            return error.UnalignedDirectWrite;
        }
    }

    /// A structural entry's cell: never one of the windows' (`windowCells`).
    fn acquireCell(self: *JournalLane) ?u32 {
        return self.free_cells.tryPop();
    }

    /// The window's pool or the requests', by the cell's index.
    fn freeCell(self: *JournalLane, idx: u32) void {
        self.cells[idx].done.reset();
        const pool = if (idx < self.window_cells) &self.free_windows else &self.free_cells;
        // Every cell lives in its ring and every caller takes: a refusal is a
        // taker mid-pop on the wrap cell, waited out (decision 0003 §AI.4).
        if (!pool.pushSpinUnlessFull(idx)) stats.queue_push_with_cell.fire("a cell met a full free list (a double give-back)");
    }

    /// The windows' share (`windowCells` at spawn): the conveyor's gate
    /// admits at most one fewer windows in flight.
    pub fn windowCellCount(self: *const JournalLane) usize {
        return self.window_cells;
    }

    /// Publish a filled cell. A caller on the lane thread (the pass fiber,
    /// the stage-B fiber inside a hook) has it admitted at once — the queue
    /// is scanned only by the parked fiber, so a lane-thread caller waiting
    /// on a queued cell would wait on itself; a foreign caller pushes it and
    /// the fiber scans it at its next poll. Either way ONE wake: the
    /// delivery word and the coalescer absorb the rest.
    fn publish(self: *JournalLane, idx: u32) SubmitError!Ticket {
        // SeqCst RMW: pairs with `shutdown`'s SeqCst `closing` store +
        // `inflight_submitters` load so exactly one of us sees the other.
        _ = self.inflight_submitters.fetchAdd(1, .seq_cst);
        defer _ = self.inflight_submitters.fetchSub(1, .release);
        if (self.closing.load(.seq_cst)) {
            self.freeCell(idx);
            return error.LaneStopped;
        }
        if (self.onLaneThread()) {
            self.admit(idx);
        } else if (!self.inbound.tryPush(idx)) {
            // The cell pool and the queue share one bound: a held cell always
            // has a queue slot.
            stats.queue_push_with_cell.fire("inbound queue refused a push while a cell was held");
            self.freeCell(idx);
            return error.LaneQueueFull;
        }
        self.wakeFiber();
        return .{ .lane = self, .cell = idx };
    }

    /// The wake, modelled (`exec/task_state_model.zig` for the delivery
    /// word, `exec/wake_core_model.zig` for the coalescer):
    ///
    ///     producer:  publish (queue push, release)  →  word.wake()
    ///                → IDLE→SCHEDULED: enqueue — same lane: the ready FIFO;
    ///                  foreign: inbox push → coalescer arm → eventfd write
    ///                  iff arm returned true
    ///                → RUNNING→NOTIFIED / already SCHEDULED: nothing
    ///     lane:      wake CQE consumed → disarm → scan the inbox → the
    ///                fiber polls → scans the queue
    ///
    /// A wake that lands while the fiber runs is requeued by the runner
    /// (law 1); the coalescer's SeqCst pair orders a producer that elided
    /// behind a write still pending. N publishes between two polls cost at
    /// most ONE eventfd write: `journal_lane_wake_{writes,elided}`.
    fn wakeFiber(self: *JournalLane) void {
        const f = self.fiber orelse return;
        // The publish-side ledger a census reads (the lost wake of 2026-12-06:
        // a cell in `inbound`, the fiber idle, no step named): the sequence
        // of this publish, the fiber's word as seen, and the wake's route.
        _ = self.diag.publishes.fetchAdd(1, .monotonic);
        const seen = f.state.load();
        if (!f.state.wake()) {
            stats.wake_elided.inc();
            LaneStats.bump(&self.stats.wake_elided);
            _ = switch (seen) {
                .running => self.diag.elided_running.fetchAdd(1, .monotonic),
                .scheduled => self.diag.elided_scheduled.fetchAdd(1, .monotonic),
                .notified => self.diag.elided_notified.fetchAdd(1, .monotonic),
                else => self.diag.elided_other.fetchAdd(1, .monotonic),
            };
            return;
        }
        _ = self.diag.scheduled.fetchAdd(1, .monotonic);
        switch (self.lane.enqueueReporting(f)) {
            .written => {
                stats.wake_writes.inc();
                LaneStats.bump(&self.stats.wake_writes);
                _ = self.diag.route_written.fetchAdd(1, .monotonic);
            },
            .elided, .same_lane => {
                _ = self.diag.route_other.fetchAdd(1, .monotonic);
                stats.wake_elided.inc();
                LaneStats.bump(&self.stats.wake_elided);
            },
        }
    }

    // ---- the resident: the lane thread's edges and the CQE sink ----

    fn residentStarted(ctx: *anyopaque) void {
        const self: *JournalLane = @ptrCast(@alignCast(ctx));
        if (builtin.is_test) log.testing.expectErrorLogs(self.test_error_logs);
        // Fixed FILE: every SQE names index 0 with IOSQE_FIXED_FILE (one fd
        // lookup/refcount per op saved). A refusal degrades to the raw fd.
        self.fixed_file = self.lane.ring.registerFile(self.fd);
        if (!self.fixed_file) log.debug("journal lane {d}: register_files refused; using the raw fd", .{self.index});
        // Release pairs with `threadId`'s acquire: the lane is up when the tid reads nonzero.
        self.tid.store(linux.gettid(), .release);
        stats.lanes_live.add(1);
    }

    fn residentStopping(ctx: *anyopaque) void {
        const self: *JournalLane = @ptrCast(@alignCast(ctx));
        // Post-seal stragglers (none on the shutdown protocol; answered
        // rather than leaked if the ordering is ever broken).
        while (self.inbound.tryPop()) |idx| self.answerUnrun(idx, error.LaneStopped);
        stats.lanes_live.sub(1);
        if (builtin.is_test) self.test_error_logs_fired.store(log.testing.capturedErrorLogs(), .release);
    }

    fn residentRingDead(ctx: *anyopaque) void {
        const self: *JournalLane = @ptrCast(@alignCast(ctx));
        self.failAll(error.RingFailed);
        self.wakeFiber();
    }

    /// The sink: one reaped CQE under a resident tag. Runs on the lane
    /// thread between fiber polls; it records (a run's progress, a window's
    /// landing, the barrier's outcome), re-pushes a short write, and wakes
    /// the fiber — the protocol itself (groups, hooks, acks) is the fiber's.
    fn residentCqe(ctx: *anyopaque, cqe: linux.io_uring_cqe) void {
        const self: *JournalLane = @ptrCast(@alignCast(ctx));
        const w = &self.w;
        const now = clock.monotonicNs();
        if (cqe.user_data == ud_barrier) {
            if (w.barrier_in_flight != null and !w.barrier_landed) {
                w.barrier_landed = true;
                w.barrier_outcome = if (cqe.res < 0) cqeError(cqe.res) else {};
                if (self.hooks.withdraw_drain) |d| d.noteCompleted();
            } else stats.cqe_orphan.fire("a barrier CQE with no barrier in flight");
            self.wakeFiber();
            return;
        }
        const slot_ud = cqe.user_data - ud_slot_base;
        if (slot_ud >= w.slots.items.len or w.slots.items[@intCast(slot_ud)] == null) {
            stats.cqe_orphan.fire("CQE named a slot with no in-flight run");
            return;
        }
        const i: u32 = @intCast(slot_ud);
        if (self.advanceRun(i, cqe.res, now)) {
            if (!self.pushRun(i)) self.finishRun(i, error.SubmissionQueueOverflow, now);
        }
        self.wakeFiber();
    }

    /// Answer a cell the lane will never run: the outcome fires with the
    /// error; nothing was issued.
    fn answerUnrun(self: *JournalLane, idx: u32, err: Error) void {
        const now = clock.monotonicNs();
        self.deliver(&self.cells[idx], .{ .result = err, .ack_seq = 0, .landed_ns = now, .acked_ns = now });
    }

    /// Publish a cell's outcome: through its hook (then the cell is free),
    /// or through the completion cell — the wake takes the route the
    /// waiter took (both read `wait_io`, set before the first request); a
    /// same-lane fiber waiter is woken here (one thread: its registration
    /// preceded its park).
    fn deliver(self: *JournalLane, c: *Cell, outcome: Outcome) void {
        if (c.done_hook) |h| {
            h.call(h.ctx, outcome);
            self.freeCell(@intCast((@intFromPtr(c) - @intFromPtr(self.cells.ptr)) / @sizeOf(Cell)));
            return;
        }
        // A ticket has no abandon face (`wait`/`poll` consume it), so the
        // waiter always owns the cell after this publish.
        _ = if (self.wait_io) |io| c.done.completeIo(io, outcome) else c.done.complete(outcome);
        if (c.waiter) |f| if (f.state.wake()) self.lane.enqueue(f);
    }

    // ---- admission (lane thread) ----

    fn admit(self: *JournalLane, idx: u32) void {
        const c = &self.cells[idx];
        switch (c.kind) {
            .window => {
                stats.lane_writes.inc();
                LaneStats.bump(&self.stats.lane_writes);
                self.issueWindow(idx);
                self.insertPending(idx);
            },
            .structural => {
                stats.structural_writes.inc();
                LaneStats.bump(&self.stats.structural_writes);
                self.issueWindow(idx);
            },
        }
    }

    /// Issue the request's runs as WRITE SQEs. Nothing is issued for a
    /// synthetically failed window (the torn-run seam) or on a dead ring;
    /// a run that cannot get an SQE after a flush fails alone and the window
    /// lands when its siblings do.
    fn issueWindow(self: *JournalLane, idx: u32) void {
        const w = &self.w;
        const c = &self.cells[idx];
        if (test_seams.delay_issue.load(.acquire) != 0) {
            // Capacity equals the cell count, which bounds the delayed set.
            w.delayed_issue.appendAssumeCapacity(idx);
            return;
        }
        if (c.kind == .window and test_seams.fail_windows.load(.acquire) != 0) {
            _ = test_seams.fail_windows.fetchSub(1, .acq_rel);
            c.first_err = injectedError();
            self.markLanded(c, clock.monotonicNs());
            return;
        }
        if (w.ring_dead) {
            c.first_err = error.RingFailed;
            self.markLanded(c, clock.monotonicNs());
            return;
        }
        for (c.ops) |op| {
            if (op.bytes.len == 0) continue;
            // The shape was refused on the caller; here only a misaligned
            // POINTER can bounce (counted in `meta_io_bounce_bytes`).
            const prepared = uring_fs.prepareDirectWrite(self.gpa, self.mode, self.path, op.offset, op.bytes) catch |e| {
                noteRunError(c, @errorCast(e));
                continue;
            };
            const slot = w.claimSlot(self.gpa, .{ .cell = idx, .data = prepared.data, .offset = op.offset, .written = 0, .bounce = prepared.bounce }) catch |e| {
                var p = prepared;
                p.deinit();
                noteRunError(c, e);
                continue;
            };
            if (!self.pushRun(slot)) {
                var released = w.releaseSlot(self.gpa, slot);
                if (released.bounce) |*b| b.deinit();
                noteRunError(c, error.SubmissionQueueOverflow);
                continue;
            }
            c.runs_in_flight += 1;
            w.runs_in_flight += 1;
            if (self.hooks.withdraw_drain) |d| d.noteSubmitted();
        }
        if (c.runs_in_flight == 0) self.markLanded(c, clock.monotonicNs());
    }

    /// Windows are handed off in reservation order by the single conveyor
    /// pass; a multi-submitter storm may not, so the list is kept sorted
    /// (an in-order arrival is an O(1) append).
    fn insertPending(self: *JournalLane, idx: u32) void {
        const w = &self.w;
        const start = self.cells[idx].window.start;
        var at = w.pending.items.len;
        while (at > 0 and self.cells[w.pending.items[at - 1]].window.start > start) at -= 1;
        // Capacity equals the cell count, which bounds the pending set.
        w.pending.insertAssumeCapacity(at, idx);
    }

    /// A request's runs all finished: a user window waits for its group; a
    /// structural entry is answered now.
    fn markLanded(self: *JournalLane, c: *Cell, now: u64) void {
        c.landed = true;
        c.landed_ns = now;
        if (c.kind == .structural) {
            const result: Error!void = if (c.first_err) |e| e else {};
            self.deliver(c, .{ .result = result, .ack_seq = 0, .landed_ns = now, .acked_ns = now });
        }
    }

    // ---- SQEs (lane thread) ----

    fn sqeFd(self: *const JournalLane) linux.fd_t {
        return if (self.fixed_file) 0 else self.fd;
    }

    /// Fill the WRITE SQE for slot `i` at its progress. `user_data` = the
    /// slot's resident tag.
    fn pushRun(self: *JournalLane, i: u32) bool {
        const sqe = self.lane.ring.getSqe() orelse return false;
        const r = &self.w.slots.items[i].?;
        sqe.prep_write(self.sqeFd(), r.data[r.written..], r.offset + r.written);
        if (self.fixed_file) sqe.flags |= linux.IOSQE_FIXED_FILE;
        sqe.user_data = ud_slot_base + i;
        LaneStats.bump(&self.stats.runs);
        return true;
    }

    /// Apply one run's CQE. True ⇒ a short write continues and must be
    /// re-pushed; false ⇒ the run is finished (its request may have landed).
    fn advanceRun(self: *JournalLane, i: u32, res: i32, now: u64) bool {
        const r = &self.w.slots.items[i].?;
        if (res > 0) {
            stats.write_bytes.add(@intCast(res));
            r.written += @intCast(res);
            if (r.written < r.data.len) return true;
            self.finishRun(i, {}, now);
            return false;
        }
        self.finishRun(i, if (res < 0) cqeError(res) else error.ShortWrite, now);
        return false;
    }

    fn finishRun(self: *JournalLane, i: u32, result: Error!void, now: u64) void {
        const w = &self.w;
        var released = w.releaseSlot(self.gpa, i);
        if (released.bounce) |*b| b.deinit();
        const c = &self.cells[released.cell];
        result catch |e| noteRunError(c, e);
        c.runs_in_flight -= 1;
        w.runs_in_flight -= 1;
        if (self.hooks.withdraw_drain) |d| d.noteCompleted();
        if (c.runs_in_flight == 0) self.markLanded(c, now);
    }

    /// The ring broke: every in-flight run and the barrier fail with `err`;
    /// later requests fail at admission; and the VOLUME latches FAILED at
    /// once — a ring that cannot `io_uring_enter` is a device fence, which
    /// charter §1.8 names terminal (three later window verdicts would leave
    /// a quiet volume "dead lane, not FAILED"). Idempotent: the seam and
    /// the lane's own verdict may both arrive. A run prepared but not yet
    /// submitted never reaches the kernel (a dead ring's flush submits
    /// nothing); a run the kernel already took may still land, so its
    /// RingFailed is an indeterminate EIO and replay may apply the entry.
    /// Its late CQE never reaches `residentCqe`: the lane drops it (0003
    /// §AR.2; a WRITE only reads its buffer, so releasing it now is safe).
    fn failAll(self: *JournalLane, err: Error) void {
        const w = &self.w;
        if (w.ring_dead) return;
        w.ring_dead = true;
        self.lane.ring.markDead();
        stats.rings_dead.inc();
        if (self.latch.failStop()) {
            stats.volumes_failed.inc();
            log.err("journal lane {d}: the ring is dead ({s}) — latching the volume FAILED; mutations answer EIO until remount (charter §1.8: a device fence is terminal)", .{ self.index, @errorName(err) });
        }
        const now = clock.monotonicNs();
        for (w.slots.items, 0..) |slot, i| {
            if (slot == null) continue;
            var released = w.releaseSlot(self.gpa, @intCast(i));
            if (released.bounce) |*b| b.deinit();
            const c = &self.cells[released.cell];
            noteRunError(c, err);
            c.runs_in_flight -= 1;
            w.runs_in_flight -= 1;
            if (self.hooks.withdraw_drain) |d| d.noteCompleted();
            if (c.runs_in_flight == 0) self.markLanded(c, now);
        }
        if (w.barrier_in_flight != null and !w.barrier_landed) {
            w.barrier_landed = true;
            w.barrier_outcome = err;
            if (self.hooks.withdraw_drain) |d| d.noteCompleted();
        }
    }

    // ---- the stage-B fiber ----

    fn fiberEntry(context: *const anyopaque) void {
        const p: *const *JournalLane = @ptrCast(@alignCast(context));
        p.*.fiberMain();
    }

    /// One poll per iteration: the hold seam → scan (sealed read BEFORE
    /// the pump) → the landed barrier → stage B → the coalesced barrier
    /// when due → the exit edge → ONE fiber park (timed by the backstop
    /// while a completion is owed and by the flush due) → the park verdict.
    ///
    /// The verdict of a park the BACKSTOP ended (`Fiber.timerFired`: the
    /// timer's pop was the wake — a CQE or a kick reaped in the same lane
    /// pass before the pop already scheduled the fiber and leaves it false)
    /// is judged by the NEXT poll's re-check, the channel-class contract of
    /// `sync/tick.zig`: progress found with no wake delivered is a RESCUE
    /// (`journal_lane_park_tick_rescues`, must stay 0 — an out-of-lane
    /// completer that forgot to `kick`); no progress is a `backstop_tick`
    /// (the owed completion is still at the device — a 4 KiB journal write
    /// or an FSYNC past 100 ms on a saturated substrate is slow, not lost).
    /// The pre-fix count-at-the-tick read 6–186 "rescues" per saturated
    /// write leg on the venue's one shared virtio disk (rung 9 F6).
    fn fiberMain(self: *JournalLane) void {
        const f = exec_lane.currentFiber().?;
        const w = &self.w;
        var judge_tick = false;
        while (true) {
            holdIfArmed();
            const before = w.progressKey();
            // Acquire pairs with `shutdown`'s release: every push ordered
            // before the seal is visible to this scan.
            const sealed = self.sealed.load(.acquire);
            // The fsyncs taken BEFORE the inbound scan and admitted after
            // it: a window its submitter pushed before its fsync is
            // admitted first, so the fsync's cover names it (§BB.4).
            const fsyncs = self.fsync_inbox.swap(null, .acquire);
            // The census compares: a publish after this scan's sequence with
            // the fiber idle is a wake that never came back.
            self.diag.scanned_at_publish.store(self.diag.publishes.load(.monotonic), .monotonic);
            _ = self.diag.scans.fetchAdd(1, .monotonic);
            while (self.inbound.tryPop()) |idx| self.admit(idx);
            self.admitBarriers(fsyncs);
            if (sealed) w.disconnected = true;
            if (test_seams.kill_ring.swap(0, .acq_rel) != 0) self.failAll(error.RingFailed);
            var now = clock.monotonicNs();
            if (w.barrier_landed and test_seams.hold_barrier_fold.load(.acquire) == 0) self.barrierDone(w.barrier_outcome, now);
            self.advanceDurability();
            if (judge_tick) {
                judge_tick = false;
                if (!std.meta.eql(before, w.progressKey())) {
                    stats.park_tick_rescues.inc();
                    LaneStats.bump(&self.stats.tick_rescues);
                } else {
                    stats.park_backstop_ticks.inc();
                    LaneStats.bump(&self.stats.backstop_ticks);
                }
            }
            // After the verdict: the seam's deferred issue is the test's
            // device coming back, not progress a wake owed.
            if (test_seams.delay_issue.load(.acquire) == 0) while (w.delayed_issue.pop()) |idx| self.issueWindow(idx);
            now = clock.monotonicNs();
            // The trailing barrier before exit: ONE, after the last ack, so
            // every acked entry leaves durable.
            if (w.disconnected and w.needs_flush and !w.owesCompletion()) w.flush_due_ns = now;
            self.maybeStartCoalescedBarrier(now);
            if (w.disconnected and !w.owesWork()) return;
            now = clock.monotonicNs();
            self.census_phase.store(w.phase, .monotonic);
            self.census_pending.store(@intCast(w.pending.items.len), .monotonic);
            self.census_prefix_target.store(w.prefix_target, .monotonic);
            self.census_runs.store(@intCast(w.runs_in_flight), .monotonic);
            const tick = w.tickFor(now);
            if (tick) |t| self.lane.timers.arm(f, now + t);
            f.park();
            const fired = tick != null and f.timerFired();
            if (tick != null and !fired) _ = self.lane.timers.cancel(f);
            stats.parks.inc();
            LaneStats.bump(&self.stats.parks);
            // The flush-due deadline is a cadence, never a backstop.
            judge_tick = fired and !(w.needs_flush and clock.monotonicNs() >= w.flush_due_ns);
        }
    }

    // ---- stage B: the durability protocol over the registry ----

    /// Drive the one group in progress as far as it can go without a park.
    fn advanceDurability(self: *JournalLane) void {
        const w = &self.w;
        while (true) {
            switch (w.phase) {
                .idle => if (!self.formGroup()) return,
                .prefix => {
                    self.foldLatePredecessors();
                    if (w.prefix_token) |t| {
                        if (!self.registry.completion_notify.firedSince(t)) return;
                        w.prefix_token = null;
                    }
                    switch (self.registry.pollCompletedUpto(w.prefix_target)) {
                        .ready => self.runVerdicts(),
                        .pending => |token| {
                            w.prefix_token = token;
                            stats.prefix_waits.inc();
                            LaneStats.bump(&self.stats.prefix_waits);
                            return;
                        },
                    }
                },
                .held_retry => {
                    if (!self.cells[w.held_retry_idx].landed) return;
                    var start: usize = 0;
                    for (w.group.items, 0..) |idx, i| {
                        if (idx == w.held_retry_idx) {
                            start = i;
                            break;
                        }
                    }
                    self.runVerdictsFrom(start);
                },
                .want_barrier => {
                    if (w.barrier_in_flight != null) return;
                    // The phase BEFORE the issue: a barrier that fails at
                    // issue (dead ring, no SQE) lands synchronously and
                    // moves the phase on to `.ack` itself.
                    w.phase = .barrier;
                    self.startBarrier(.strict_group);
                },
                .barrier => return,
                .ack => self.fanOut(),
            }
        }
    }

    /// The group = the head window once landed plus every successor that
    /// already landed; each is completed in the registry IN JOURNAL ORDER
    /// (failed ones too: the hole completes for watermark purposes), so
    /// `completed_upto` walks forward through the lane alone.
    fn formGroup(self: *JournalLane) bool {
        const w = &self.w;
        while (w.pending.items.len != 0) {
            const idx = w.pending.items[0];
            const c = &self.cells[idx];
            if (!c.landed) break;
            _ = w.pending.orderedRemove(0);
            self.registry.complete(self.core, c.window);
            w.group.appendAssumeCapacity(idx);
        }
        if (w.group.items.len == 0) return false;
        w.prefix_target = self.cells[w.group.items[w.group.items.len - 1]].window.paddedEnd();
        w.prefix_token = null;
        w.phase = .prefix;
        return true;
    }

    /// A window reserved before the group's but handed off after it holds
    /// the group's prefix: once landed it is completed and joins the group
    /// at its journal position (acks stay in journal order); un-landed, the
    /// prefix wait simply continues until its CQE.
    fn foldLatePredecessors(self: *JournalLane) void {
        const w = &self.w;
        while (w.pending.items.len != 0) {
            const idx = w.pending.items[0];
            const c = &self.cells[idx];
            if (c.window.start >= w.prefix_target or !c.landed) break;
            _ = w.pending.orderedRemove(0);
            self.registry.complete(self.core, c.window);
            var at: usize = 0;
            while (at < w.group.items.len and self.cells[w.group.items[at]].window.start < c.window.start) at += 1;
            w.group.insertAssumeCapacity(at, idx);
        }
    }

    /// Per window in journal order: Ok ⇒ the write-failure run resets, the
    /// ring accounting, an apply-hole note; Err ⇒ the rollback hook, the
    /// failure latch, a checkpoint past the permanent hole. Then the hole
    /// checkpoint for acked windows (BEFORE any survivor is acked), then the
    /// barrier decision. The hooks may park this fiber.
    fn runVerdicts(self: *JournalLane) void {
        self.runVerdictsFrom(0);
    }

    fn runVerdictsFrom(self: *JournalLane, start: usize) void {
        const w = &self.w;
        var any_ok = false;
        var hole_end: ?u64 = null;
        for (w.group.items[0..start]) |idx| {
            const c = &self.cells[idx];
            if (c.verdict) |_| {
                any_ok = true;
                if (c.apply_holes) hole_end = @max(hole_end orelse 0, c.window.paddedEnd());
            } else |_| {}
        }
        var k: usize = start;
        while (k < w.group.items.len) : (k += 1) {
            const c = &self.cells[w.group.items[k]];
            if (c.first_err) |e| {
                const answer = journal_guard.member_fence.afterError(self.hooks.readmit, self.hooks.ctx, e, .write);
                if (answer.verdict == .held) {
                    if (self.hooks.word) |word| switch (word.awaitPast(answer.gen)) {
                        .cleared => {
                            self.reissueHeldWindow(w.group.items[k]);
                            if (!c.landed) {
                                w.held_retry_idx = w.group.items[k];
                                w.phase = .held_retry;
                                return;
                            }
                            if (c.first_err) |_| {} else {
                                self.latch.noteSuccess(.journal_write);
                                self.ring_stats.noteWritten(c.acct, c.entries);
                                if (c.apply_holes) hole_end = @max(hole_end orelse 0, c.window.paddedEnd());
                                any_ok = true;
                                c.verdict = {};
                                continue;
                            }
                            // The re-issue failed without waiting: fall
                            // through to today's failure path below unless
                            // it is held again (the next loop will see it).
                            if (self.heldRefusal(c.first_err.?, .write)) {
                                journal_guard.member_fence.noteHeldReturn(.lane);
                                c.verdict = error.Held;
                                continue;
                            }
                            // Use the re-issue's error as the window's.
                        },
                        .terminal => {
                            journal_guard.member_fence.noteHeldReturn(.lane);
                            c.verdict = error.Held;
                            continue;
                        },
                    } else {
                        journal_guard.member_fence.noteHeldReturn(.lane);
                        c.verdict = error.Held;
                        continue;
                    }
                }
                if (answer.verdict == .retry) {
                    self.reissueHeldWindow(w.group.items[k]);
                    if (!c.landed) {
                        w.held_retry_idx = w.group.items[k];
                        w.phase = .held_retry;
                        return;
                    }
                    if (c.first_err) |_| {} else {
                        self.latch.noteSuccess(.journal_write);
                        self.ring_stats.noteWritten(c.acct, c.entries);
                        if (c.apply_holes) hole_end = @max(hole_end orelse 0, c.window.paddedEnd());
                        any_ok = true;
                        c.verdict = {};
                        continue;
                    }
                }
                const fail = c.first_err.?;
                stats.write_failures.inc();
                if (self.latch.admitsLine(.window_write)) log.warn("journal lane {d}: window [{d}, {d}) write failed: {s} — rolling back {d} entries", .{ self.index, c.window.start, c.window.end(), @errorName(fail), c.entries });
                // The fence rung FIRST — before the rollback hook, whose
                // ACKED-window arm fail-stops the volume (a fence classified
                // after it found the latch set and was never counted: the
                // gate's sigstop-preempt row under load). A reservation
                // conflict on an entry-write CQE latches FAILED at once; the
                // generic 3-count below is then a no-op on a latched volume.
                if (self.latch.classifyFence(fail, "an entry-write CQE") == .latched) stats.volumes_failed.inc();
                if (self.hooks.rollback) |f| {
                    f(self.hooks.ctx, SeqSpan.stamped(c.seq_base, c.window.len), c.window);
                    stats.rollbacks.inc();
                }
                self.noteJournalFailure();
                // The reserved range is a PERMANENT hole (same-page successors
                // of a dead chain are undiscoverable): checkpoint past it.
                if (!self.checkpointPast(c.window.paddedEnd())) {
                    journal.meta_kv_journal_hole_checkpoint_failures.inc();
                    if (self.latch.admitsLine(.hole_checkpoint)) log.err("journal lane {d}: post-failure checkpoint could not drain the journal hole at {d} (volume escalating)", .{ self.index, c.window.paddedEnd() });
                    self.noteJournalFailure();
                }
                c.verdict = fail;
            } else {
                self.latch.noteSuccess(.journal_write);
                self.ring_stats.noteWritten(c.acct, c.entries);
                if (c.apply_holes) hole_end = @max(hole_end orelse 0, c.window.paddedEnd());
                any_ok = true;
                c.verdict = {};
            }
        }
        w.group_hole_err = null;
        if (hole_end) |end| {
            if (!self.checkpointPast(end)) {
                journal.meta_kv_journal_hole_checkpoint_failures.inc();
                if (self.latch.admitsLine(.hole_checkpoint)) log.err("journal lane {d}: post-isolation checkpoint could not cover the batch hole at {d} (volume escalating; failing the survivors loud rather than acking unreachable entries)", .{ self.index, end });
                self.noteJournalFailure();
                w.group_hole_err = error.HoleCheckpointFailed;
            }
        }
        w.group_barrier_out = {};
        if (w.group_hole_err == null and any_ok and self.cadence.strict) {
            w.phase = .want_barrier;
            return;
        }
        if (w.group_hole_err == null and any_ok) self.setNeedsFlush(clock.monotonicNs());
        w.phase = .ack;
    }

    fn checkpointPast(self: *JournalLane, padded_end: u64) bool {
        const f = self.hooks.checkpoint_past orelse return true;
        return f(self.hooks.ctx, padded_end);
    }

    fn noteJournalFailure(self: *JournalLane) void {
        if (self.latch.noteFailure(.journal_write)) stats.volumes_failed.inc();
    }

    /// A readmit hook answering `.held` (decision 0004 §4.5). The refusal is
    /// not a fence and not a failure count: no rollback, no hole checkpoint.
    /// `.retry` and `.latch` stay on today's path until re-issue lands.
    fn heldRefusal(self: *JournalLane, e: Error, op: journal_guard.member_fence.Op) bool {
        return journal_guard.member_fence.isHeld(self.hooks.readmit, self.hooks.ctx, e, op);
    }

    fn reissueHeldWindow(self: *JournalLane, idx: u32) void {
        const c = &self.cells[idx];
        c.first_err = null;
        c.landed = false;
        c.landed_ns = 0;
        c.runs_in_flight = 0;
        self.issueWindow(idx);
    }

    /// Acks in journal order: a member's own write error, else the hole
    /// checkpoint's, else the group barrier's.
    fn fanOut(self: *JournalLane) void {
        const w = &self.w;
        const now = clock.monotonicNs();
        for (w.group.items) |idx| {
            const c = &self.cells[idx];
            const result: Error!void = if (c.verdict) |_| (if (w.group_hole_err) |h| h else w.group_barrier_out) else |e| e;
            if (c.window.start < w.last_acked_start) stats.ack_out_of_order.fire("a window acked below the previous ack's journal position");
            w.last_acked_start = c.window.start;
            self.publishAck(c, result, now);
        }
        w.group.clearRetainingCapacity();
        w.phase = .idle;
    }

    fn publishAck(self: *JournalLane, c: *Cell, result: Error!void, now: u64) void {
        const w = &self.w;
        w.ack_seq += 1;
        LaneStats.bump(&self.stats.acks);
        self.deliver(c, .{ .result = result, .ack_seq = w.ack_seq, .landed_ns = c.landed_ns, .acked_ns = now });
    }

    // ---- barriers ----

    /// Coalesced cadence: the first ack after a barrier schedules the next
    /// at `last + interval` (never sooner than now); an fsync request pulls
    /// it to now.
    fn setNeedsFlush(self: *JournalLane, now: u64) void {
        const w = &self.w;
        if (w.needs_flush) return;
        w.needs_flush = true;
        w.flush_due_ns = @max(now, w.last_barrier_ns + self.cadence.interval_ns);
    }

    /// What a barrier request admitted now must see landed (§BB.4): every
    /// user window reserved so far (`Hooks.cover_upto`; §BC: reserved and
    /// acked before the lane sees it), else the lane's own pending windows.
    fn coverNow(self: *JournalLane) u64 {
        var end: u64 = 0;
        const w = &self.w;
        for (w.pending.items) |idx| end = @max(end, self.cells[idx].window.paddedEnd());
        for (w.group.items) |idx| end = @max(end, self.cells[idx].window.paddedEnd());
        if (self.hooks.cover_upto) |f| end = @max(end, f(self.hooks.ctx));
        return end;
    }

    /// The registry's completed prefix: every reservation below it landed
    /// (or completed as a hole).
    fn landedFloor(self: *JournalLane) u64 {
        return self.registry.completedUpto();
    }

    /// The oldest fsync request's cover (∞ with no waiter).
    fn firstCover(self: *JournalLane) u64 {
        var cover: u64 = std.math.maxInt(u64);
        var it = self.w.fsync_waiters;
        while (it) |n| : (it = n.next) cover = @min(cover, n.cover_upto);
        return cover;
    }

    /// Admit the fsyncs of `list` (lane thread): each is stamped with the
    /// next barrier's ticket and the cover of every window admitted so far
    /// and linked on the waiter list; the coalesced barrier is pulled to
    /// now. One stamp serves the whole list: the fsyncs admitted between
    /// two barrier starts share one barrier.
    fn admitBarriers(self: *JournalLane, list: ?*BarrierWaiter) void {
        var it = list orelse return;
        const w = &self.w;
        const need = w.barriers_started + 1;
        const cover = self.coverNow();
        var pulled = false;
        while (true) {
            const next = it.next;
            if (it.want) |want| {
                // §CH: its own cover. Lane thread: the floor's one writer.
                if (want <= self.durable_floor.load(.monotonic)) {
                    stats.fsync_durable_at_admit.inc();
                    LaneStats.bump(&self.stats.fsync_durable_at_admit);
                    self.answerBarrier(it, if (self.latch.isFailed()) error.VolumeFailed else {}, clock.monotonicNs());
                    it = next orelse break;
                    continue;
                }
                it.cover_upto = want;
                // The barrier in flight started with every reservation
                // below its floor landed: it covers the request iff its
                // floor reaches the want (`barrierDone` answers it there).
                if (w.barrier_in_flight != null and w.barrier_floor >= want) {
                    it.need_barrier = w.barriers_started;
                    stats.fsync_joins.inc();
                    LaneStats.bump(&self.stats.fsync_joins);
                } else {
                    it.need_barrier = need;
                    pulled = true;
                }
            } else {
                it.need_barrier = need;
                it.cover_upto = cover;
                pulled = true;
            }
            it.next = w.fsync_waiters;
            w.fsync_waiters = it;
            w.fsync_count += 1;
            it = next orelse break;
        }
        stats.fsync_waiters_hwm.raise(w.fsync_count);
        if (!pulled) return;
        w.needs_flush = true;
        w.flush_due_ns = 0;
    }

    /// Publish an fsync's outcome. The node lives on its waiter's frame, so
    /// every read of it precedes the publish (a foreign waiter may return
    /// the instant it sees the value); the wake after it names only the
    /// futex word's address — a spurious wake of a reused frame at worst,
    /// which every futex waiter re-checks.
    fn answerBarrier(self: *JournalLane, n: *BarrierWaiter, result: Error!void, now: u64) void {
        const w = &self.w;
        w.ack_seq += 1;
        LaneStats.bump(&self.stats.acks);
        const fiber = n.waiter;
        const outcome: Outcome = .{ .result = result, .ack_seq = w.ack_seq, .landed_ns = now, .acked_ns = now };
        _ = if (self.wait_io) |io| n.done.completeIo(io, outcome) else n.done.complete(outcome);
        if (fiber) |f| if (f.state.wake()) self.lane.enqueue(f);
    }

    fn maybeStartCoalescedBarrier(self: *JournalLane, now: u64) void {
        const w = &self.w;
        if (!w.needs_flush or w.barrier_in_flight != null or now < w.flush_due_ns) return;
        // The fsync-hold seam arms no tick: each fsync's enlist wakes the
        // fiber to re-check, and so does the stop.
        w.flush_held_by_seam = self.barrierHeldForFsyncs();
        if (w.flush_held_by_seam) return;
        // §BB.4: a barrier an fsync pulled starts only once the windows
        // admitted before the request landed — the FSYNC must follow their
        // CQEs (the ring orders nothing between SQEs); the landing's CQE
        // wakes this fiber, so the hold is no tick's.
        if (w.fsync_waiters != null and self.firstCover() > self.landedFloor()) {
            w.flush_held_for_cover = true;
            return;
        }
        w.flush_held_for_cover = false;
        self.startBarrier(.coalesced);
    }

    /// `TestSeams.barrier_hold_fsyncs`: true while it holds this lane's
    /// coalesced barrier.
    fn barrierHeldForFsyncs(self: *JournalLane) bool {
        const n = test_seams.barrier_hold_fsyncs.load(.acquire);
        if (n == 0) return false;
        const w = &self.w;
        if (w.disconnected or w.ring_dead) return false;
        if (w.fsync_count < n) return true;
        if (test_seams.barrier_hold_fsyncs.cmpxchgStrong(n, 0, .acq_rel, .monotonic) == null) log.warn("journal lane {d}: test seam: SQUEEZEFS_TEST_BARRIER_HOLD_FSYNCS spent — {d} fsyncs wait on one barrier", .{ self.index, w.fsync_count });
        return false;
    }

    /// ONE `FSYNC|DATASYNC` SQE on the lane's ring. Never `fsync(2)`:
    /// O_DIRECT bypasses the page cache, not the device's volatile write
    /// cache, and a blocking syscall here would stall every CQE behind it.
    fn startBarrier(self: *JournalLane, kind: BarrierKind) void {
        const w = &self.w;
        w.barriers_started += 1;
        w.needs_flush = false;
        w.flush_held_for_cover = false;
        w.flush_held_by_seam = false;
        w.barrier_in_flight = kind;
        w.barrier_landed = false;
        w.barrier_floor = self.landedFloor();
        // The DUR-3 ticket BEFORE the device op (a wasted ticket on an issue
        // failure only makes later pushes wait for a later barrier).
        w.barrier_ticket = if (self.hooks.barrier_started) |f| f(self.hooks.ctx) else 0;
        switch (kind) {
            .strict_group => {
                stats.barriers_strict.inc();
                LaneStats.bump(&self.stats.barriers_strict);
            },
            .coalesced => {
                stats.barriers_coalesced.inc();
                LaneStats.bump(&self.stats.barriers_coalesced);
            },
        }
        if (w.ring_dead) return self.barrierDone(error.RingFailed, clock.monotonicNs());
        if (test_seams.fail_barriers.load(.acquire) != 0) {
            _ = test_seams.fail_barriers.fetchSub(1, .acq_rel);
            return self.barrierDone(injectedError(), clock.monotonicNs());
        }
        if (self.lane.ring.prepFdatasync(self.sqeFd(), self.fixed_file, ud_barrier) == null) {
            self.barrierDone(error.SubmissionQueueOverflow, clock.monotonicNs());
        } else if (self.hooks.withdraw_drain) |d| {
            d.noteSubmitted();
        }
    }

    /// The barrier's outcome: the latch's barrier class, DUR-3 coverage (so
    /// an fsync caller returns with `reusable_upto` advanced), the strict
    /// group's ack gate, and every fsync request whose ticket it satisfies.
    fn barrierDone(self: *JournalLane, result_in: Error!void, now: u64) void {
        const result: Error!void = if (result_in) |_| result_in else |e| blk: {
            const answer = journal_guard.member_fence.afterError(self.hooks.readmit, self.hooks.ctx, e, .write);
            if (answer.verdict == .retry) {
                const kind = self.w.barrier_in_flight.?;
                self.w.barrier_in_flight = null;
                self.w.barrier_landed = false;
                self.startBarrier(kind);
                if (self.w.barrier_in_flight != null) return;
                return;
            }
            if (answer.verdict != .held) break :blk result_in;
            const word = self.hooks.word orelse {
                journal_guard.member_fence.noteHeldReturn(.lane);
                break :blk error.Held;
            };
            switch (word.awaitPast(answer.gen)) {
                .cleared => {
                    const kind = self.w.barrier_in_flight.?;
                    self.w.barrier_in_flight = null;
                    self.w.barrier_landed = false;
                    self.startBarrier(kind);
                    if (self.w.barrier_in_flight != null) return;
                    return;
                },
                .terminal => {
                    journal_guard.member_fence.noteHeldReturn(.lane);
                    break :blk error.Held;
                },
            }
        };
        const w = &self.w;
        const kind = w.barrier_in_flight.?;
        w.barrier_in_flight = null;
        w.barrier_landed = false;
        w.barriers_done += 1;
        w.last_barrier_ns = now;
        if (result) |_| {
            self.latch.noteSuccess(.barrier);
            // Release: pairs with `durableFloor`'s acquire — a reader that
            // sees the floor sees the barrier's completion before it.
            _ = self.durable_floor.fetchMax(w.barrier_floor, .release);
            if (self.hooks.barrier_landed) |f| f(self.hooks.ctx, w.barrier_ticket);
        } else |e| {
            if (e != error.Held) {
                log.warn("journal lane {d}: barrier failed: {s}", .{ self.index, @errorName(e) });
                stats.barrier_failures.inc();
                LaneStats.bump(&self.stats.barrier_failures);
                // The fence rung first (charter §5.7: a reservation-conflict
                // errno at ANY barrier latches FAILED), then the 3-count.
                if (self.latch.classifyFence(e, "a durability barrier") == .latched) stats.volumes_failed.inc();
                if (self.latch.noteFailure(.barrier)) stats.volumes_failed.inc();
            }
        }
        if (kind == .strict_group) {
            w.group_barrier_out = result;
            w.phase = .ack;
        }
        var link: *?*BarrierWaiter = &w.fsync_waiters;
        while (link.*) |n| {
            // Started after the request AND after every window the request
            // covers landed (§BB.4); else the next barrier is its.
            if (n.need_barrier > w.barriers_done or n.cover_upto > w.barrier_floor) {
                link = &n.next;
                continue;
            }
            link.* = n.next;
            w.fsync_count -= 1;
            // A volume FAILED under the request (a write that failed after
            // its ack, §BB.5): the fsync hears it, as ext4's does after a
            // journal abort.
            self.answerBarrier(n, if (self.latch.isFailed()) error.VolumeFailed else result, now);
        }
        if (w.fsync_waiters != null) {
            w.needs_flush = true;
            w.flush_due_ns = 0;
        }
    }
};

/// One in-flight run (one WRITE SQE): owns the bounce it may carry.
const Run = struct {
    cell: u32,
    data: []const u8,
    offset: u64,
    written: usize,
    bounce: ?uring_fs.AlignedBuf,
};

const Phase = enum(u8) { idle, prefix, held_retry, want_barrier, barrier, ack };
const BarrierKind = enum { strict_group, coalesced };

/// Stage B's state: slot table, the pending windows in journal order, the
/// one group in progress, the barrier slot. Lane thread only (the sink
/// between polls, the fiber within them).
const Worker = struct {
    slots: std.ArrayList(?Run),
    free_slots: std.ArrayList(u32),
    runs_in_flight: usize = 0,
    /// Admitted windows not yet in a group, ascending by `window.start`.
    pending: std.ArrayList(u32),
    /// The stage-B group: completed in the registry, not yet acked; ascending.
    group: std.ArrayList(u32),
    phase: Phase = .idle,
    /// The group cell `held_retry` is waiting to land again.
    held_retry_idx: u32 = 0,
    prefix_target: u64 = 0,
    prefix_token: ?jc.Notify.Token = null,
    group_hole_err: ?Error = null,
    group_barrier_out: Error!void = {},
    barrier_in_flight: ?BarrierKind = null,
    /// The sink recorded the in-flight barrier's CQE; the fiber folds it.
    barrier_landed: bool = false,
    barrier_outcome: Error!void = {},
    /// The in-flight barrier's DUR-3 ticket (`Hooks.barrier_started`).
    barrier_ticket: u64 = 0,
    /// The in-flight (then the last) barrier's cover: the lowest position
    /// of a window not landed when it started (§BB.4).
    barrier_floor: u64 = 0,
    /// A coalesced barrier an fsync pulled is held for its cover: the
    /// flush-due tick is not armed (the landing's CQE wakes the fiber).
    flush_held_for_cover: bool = false,
    /// A coalesced barrier the fsync-hold seam holds: the flush-due tick is
    /// not armed either (`TestSeams.barrier_hold_fsyncs`).
    flush_held_by_seam: bool = false,
    /// Barrier tickets: a request is satisfied by a barrier STARTED after it.
    barriers_started: u64 = 0,
    barriers_done: u64 = 0,
    needs_flush: bool = false,
    flush_due_ns: u64 = 0,
    /// The coalesced cadence's origin: the last barrier's completion, or the
    /// lane's start (so the first period is measured from spawn, never from
    /// the monotonic clock's zero).
    last_barrier_ns: u64,
    /// Admitted fsyncs awaiting their barrier (`BarrierWaiter`, linked
    /// through `next`; the callers' nodes) and their count.
    fsync_waiters: ?*BarrierWaiter = null,
    fsync_count: usize = 0,
    /// Cells admitted under the `delay_issue` seam, issued when it clears.
    delayed_issue: std.ArrayList(u32),
    disconnected: bool = false,
    ring_dead: bool = false,
    ack_seq: u64 = 0,
    /// The last acked user window's start: the in-order tripwire's witness.
    last_acked_start: u64 = 0,

    fn init(gpa: Allocator, cells: usize) Allocator.Error!Worker {
        // One ring's worth of runs plus a resubmit burst never reallocates
        // the slot table; a wider window grows it (amortised).
        var slots = try std.ArrayList(?Run).initCapacity(gpa, 2 * ring_entries);
        errdefer slots.deinit(gpa);
        var free_slots = try std.ArrayList(u32).initCapacity(gpa, 2 * ring_entries);
        errdefer free_slots.deinit(gpa);
        var pending = try std.ArrayList(u32).initCapacity(gpa, cells);
        errdefer pending.deinit(gpa);
        var group = try std.ArrayList(u32).initCapacity(gpa, cells);
        errdefer group.deinit(gpa);
        const delayed_issue = try std.ArrayList(u32).initCapacity(gpa, cells);
        return .{ .slots = slots, .free_slots = free_slots, .pending = pending, .group = group, .delayed_issue = delayed_issue, .last_barrier_ns = clock.monotonicNs() };
    }

    fn deinit(w: *Worker, gpa: Allocator) void {
        w.slots.deinit(gpa);
        w.free_slots.deinit(gpa);
        w.pending.deinit(gpa);
        w.group.deinit(gpa);
        w.delayed_issue.deinit(gpa);
    }

    fn owesWork(w: *const Worker) bool {
        return w.owesCompletion() or w.needs_flush or w.fsync_waiters != null;
    }

    /// Everything a poll's scan + stage B can move: unequal keys across a
    /// backstop-ended park mean the tick found work a wake should have
    /// announced (`fiberMain`'s rescue verdict).
    const ProgressKey = struct {
        phase: Phase,
        runs_in_flight: usize,
        pending: usize,
        group: usize,
        barrier_in_flight: bool,
        barrier_landed: bool,
        fsync_waiters: usize,
        ack_seq: u64,
        barriers_done: u64,
        disconnected: bool,
    };

    fn progressKey(w: *const Worker) ProgressKey {
        return .{
            .phase = w.phase,
            .runs_in_flight = w.runs_in_flight,
            .pending = w.pending.items.len,
            .group = w.group.items.len,
            .barrier_in_flight = w.barrier_in_flight != null,
            .barrier_landed = w.barrier_landed,
            .fsync_waiters = w.fsync_count,
            .ack_seq = w.ack_seq,
            .barriers_done = w.barriers_done,
            .disconnected = w.disconnected,
        };
    }

    /// A run, a window behind a group, a group, or a barrier is outstanding:
    /// the park carries the backstop.
    fn owesCompletion(w: *const Worker) bool {
        return w.runs_in_flight != 0 or w.pending.items.len != 0 or w.group.items.len != 0 or w.barrier_in_flight != null;
    }

    /// The fiber park's tick: the backstop while a completion is owed, the
    /// flush due when a coalesced barrier is pending, else none (the lane's
    /// own park is bounded by its 2 s liveness tick alone).
    fn tickFor(w: *const Worker, now: u64) ?u64 {
        var tick: ?u64 = if (w.owesCompletion()) park_backstop_ns else null;
        if (w.needs_flush and w.barrier_in_flight == null and !w.flush_held_for_cover and !w.flush_held_by_seam) {
            const until = w.flush_due_ns -| now;
            tick = if (tick) |t| @min(t, until) else until;
        }
        return tick;
    }

    fn claimSlot(w: *Worker, gpa: Allocator, r: Run) Error!u32 {
        if (w.free_slots.pop()) |i| {
            w.slots.items[i] = r;
            return i;
        }
        if (w.slots.items.len >= max_slots) return error.SubmissionQueueOverflow;
        w.slots.append(gpa, r) catch return error.OutOfMemory;
        return @intCast(w.slots.items.len - 1);
    }

    fn releaseSlot(w: *Worker, gpa: Allocator, i: u32) Run {
        const r = w.slots.items[i].?;
        w.slots.items[i] = null;
        w.free_slots.append(gpa, i) catch {
            // Losing a free-list entry costs a slot of table growth later,
            // never correctness.
        };
        return r;
    }
};

fn noteRunError(c: *Cell, err: Error) void {
    if (c.first_err == null) c.first_err = err;
}

/// The hold seam: at the top of the fiber's poll so a test can place N
/// publishes between two polls.
fn holdIfArmed() void {
    if (test_seams.hold_before_scan.load(.acquire) == 0) return;
    test_seams.held.store(1, .release);
    futex.wakeAll(&test_seams.held);
    while (test_seams.hold_before_scan.load(.acquire) != 0) futex.wait(&test_seams.hold_before_scan, 1);
}

// ---------------------------------------------------------------------------
// Tests (Linux; the metadata device is a regular file on the venue's ext4
// at /build/tmp, O_DIRECT through `registerMetaDevice`).
// ---------------------------------------------------------------------------

const testing = std.testing;

const Harness = struct {
    gpa: Allocator,
    path_buf: [256]u8 = undefined,
    path_len: usize = 0,
    layout: journal.RingLayout,
    geo: journal.CoreGeometry,
    core: jc.JournalCore,
    reg: jc.InflightRegistry,
    ring_stats: journal.RingStats = .{},
    env: std.process.Environ.Map,
    lane: ?*JournalLane = null,
    images: std.ArrayList(journal.WriteImage) = .empty,

    const pages: u64 = 256;
    const base: u64 = journal.JOURNAL_START;

    fn path(self: *const Harness) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    /// A zero-filled `base + pages × 4 KiB` file, registered as a metadata
    /// device (the grain comes from the registration), plus a fresh core
    /// and registry over it. Heap-allocated: the lane keeps pointers in.
    fn init(gpa: Allocator, name: []const u8) !*Harness {
        const self = try gpa.create(Harness);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .layout = undefined, .geo = undefined, .core = undefined, .reg = undefined, .env = std.process.Environ.Map.init(gpa) };
        errdefer self.env.deinit();
        var zbuf: [linux.PATH_MAX]u8 = undefined;
        _ = linux.mkdirat(linux.AT.FDCWD, try align_probe.pathZ(&zbuf, "/build/tmp"), 0o755);
        self.path_len = (try std.fmt.bufPrint(&self.path_buf, "/build/tmp/sqz-jrnl-{d}-{s}.img", .{ linux.getpid(), name })).len;
        const z = try align_probe.pathZ(&zbuf, self.path());
        const rc = linux.open(z, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .CREAT = true, .TRUNC = true }, 0o644);
        if (linux.errno(rc) != .SUCCESS) return error.CannotCreateDevice;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var zeros: [65536]u8 = @splat(0);
        var left: usize = @intCast(base + pages * journal.PAGE_LEN);
        while (left > 0) {
            const n = @min(left, zeros.len);
            const wrote = linux.write(fd, &zeros, n);
            if (linux.errno(wrote) != .SUCCESS) return error.CannotFillDevice;
            left -= wrote;
        }
        const mode = try uring_fs.registerMetaDevice(gpa, &self.env, self.path());
        self.layout = .{ .base = base, .pages = pages };
        self.geo = journal.productionGeometry(pages, mode.grain());
        self.core = jc.JournalCore.init(self.geo, 0, 0);
        self.reg = try jc.InflightRegistry.init(gpa, 0, 64);
        return self;
    }

    fn spawnLane(self: *Harness, hooks: Hooks, flush_ms: ?[]const u8, test_error_logs: usize) !void {
        if (flush_ms) |v| try self.env.put("SQUEEZEFS_META_FLUSH_INTERVAL_MS", v);
        self.lane = try JournalLane.spawn(self.gpa, &self.env, .{ .path = self.path(), .index = 7, .core = &self.core, .registry = &self.reg, .ring_stats = &self.ring_stats, .hooks = hooks, .test_error_logs = test_error_logs });
    }

    fn deinit(self: *Harness) void {
        if (self.lane) |l| l.deinit();
        for (self.images.items) |*img| img.deinit();
        self.images.deinit(self.gpa);
        self.reg.deinit();
        var zbuf: [linux.PATH_MAX]u8 = undefined;
        if (align_probe.pathZ(&zbuf, self.path())) |z| {
            _ = linux.unlink(z);
        } else |_| {}
        self.env.deinit();
        self.gpa.destroy(self);
    }

    /// Admit + reserve one entry of `entry_len` whole bytes.
    fn reserve(self: *Harness, entry_len: u64) !jc.InflightRegistry.Registered {
        const adm = self.core.tryAdmit(entry_len, .user) orelse return error.RingFull;
        return self.reg.reserveRegistered(&self.core, adm);
    }

    /// Build the window's aligned runs for ONE Put on inode key `ino` whose
    /// value pads the entry to `entry_len`; the image lives until `deinit`
    /// (the DMA source must outlive the ack).
    fn build(self: *Harness, r: jc.InflightRegistry.Registered, ino: u64, entry_len: u64, marker: u8) ![]const WriteOp {
        var key: [9]u8 = undefined;
        std.mem.writeInt(u64, key[0..8], ino, .big);
        key[8] = journal.TREE_INODES;
        const value_len: usize = @intCast(entry_len - journal.ENTRY_HDR_LEN - 1 - journal.RECORD_HEADER_LEN - key.len);
        const value = try self.gpa.alloc(u8, value_len);
        defer self.gpa.free(value);
        @memset(value, marker);
        const recs = [_]journal.RecordFrame{.{ .tag = journal.tagFor(journal.TREE_INODES, 0), .key = &key, .kind = .put, .seq = r.seq_base, .value = value }};
        const img = try journal.buildEntryWrite(self.gpa, self.layout, self.geo, 0, r.res, &recs);
        try self.images.append(self.gpa, img);
        return img.ops;
    }

    /// The harness's one-entry window accounting over its aligned runs
    /// (`build` is a solo `buildEntryWrite`: no holes; the headers are the
    /// runs' remainder).
    fn acctOf(res: Reservation, ops: []const WriteOp) journal.WriteAccounting {
        var run: u64 = 0;
        for (ops) |op| run += op.bytes.len;
        return .{ .entry_bytes = res.len, .pad_bytes = res.pad, .header_bytes = run -| (res.len + res.pad), .hole_bytes = 0, .run_bytes = run };
    }

    fn submit(self: *Harness, r: jc.InflightRegistry.Registered, ops: []const WriteOp) Error!Ticket {
        return self.lane.?.submitWriteBatch(.{ .window = r.res, .seq_base = r.seq_base, .ops = ops, .entries = 1, .acct = acctOf(r.res, ops) });
    }

    fn append(self: *Harness, ino: u64, entry_len: u64, marker: u8) !struct { res: Reservation, ticket: Ticket } {
        const r = try self.reserve(entry_len);
        const ops = try self.build(r, ino, entry_len, marker);
        return .{ .res = r.res, .ticket = try self.submit(r, ops) };
    }

    /// The ring's image, read O_DIRECT (the device's truth, never the page
    /// cache).
    fn readImage(self: *Harness) !uring_fs.AlignedBuf {
        var buf = try uring_fs.AlignedBuf.zeroed(self.gpa, @intCast(pages * journal.PAGE_LEN), 4096);
        errdefer buf.deinit();
        var zbuf: [linux.PATH_MAX]u8 = undefined;
        const z = try align_probe.pathZ(&zbuf, self.path());
        const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .DIRECT = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.CannotOpenDevice;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var filled: usize = 0;
        while (filled < buf.bytes.len) {
            const n = linux.pread(fd, buf.bytes[filled..].ptr, buf.bytes.len - filled, @intCast(base + filled));
            if (linux.errno(n) != .SUCCESS) return error.CannotReadDevice;
            if (n == 0) break;
            filled += n;
        }
        return buf;
    }

    fn replay(self: *Harness, tail: u64) !journal.JournalRecovery {
        var img = try self.readImage();
        defer img.deinit();
        return journal.replayScanImage(self.gpa, img.bytes, self.geo, tail, 0);
    }
};

/// The recovered inode numbers in replay order (every test entry is one Put).
fn recoveredInos(rec: *const journal.JournalRecovery, out: []u64) []u64 {
    var n: usize = 0;
    for (rec.entries) |e| {
        var it = e.records();
        while (it.next()) |r| : (n += 1) out[n] = std.mem.readInt(u64, r.key[0..8], .big);
    }
    return out[0..n];
}

/// `/proc/self/task/<tid>/comm`, trimmed.
fn commOf(tid: i32, buf: *[32]u8) ![]const u8 {
    var pbuf: [64]u8 = undefined;
    const p = try std.fmt.bufPrintSentinel(&pbuf, "/proc/self/task/{d}/comm", .{tid}, 0);
    const rc = linux.open(p, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return error.NoSuchTask;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf, buf.len);
    if (linux.errno(n) != .SUCCESS) return error.CannotReadComm;
    return std.mem.trimEnd(u8, buf[0..n], "\n");
}

/// A whole-page entry: `res.len + pad == 4072` at every grain, so every
/// window owns its page header and replay's resync can find its successors.
const page_entry: u64 = journal.PAGE_DATA_LEN;

fn spinUntil(cond: anytype) void {
    while (!cond.ready()) std.Thread.yield() catch std.atomic.spinLoopHint();
}

/// `spinUntil` bounded by a monotonic deadline: false when it passed with
/// the condition still unmet (the caller fails loud with its counters).
fn spinUntilBy(cond: anytype, deadline_ns: u64) bool {
    while (!cond.ready()) {
        if (clock.monotonicNs() >= deadline_ns) return false;
        std.Thread.yield() catch std.atomic.spinLoopHint();
    }
    return true;
}

test "the flush cadence: the checkpointer's derived default (50 ms) coalesced; 0 is strict; junk keeps the default loudly" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const d = resolveFlushCadence(&env);
    try testing.expect(!d.strict);
    try testing.expectEqual(checkpoint.DEFAULT_FLUSH_INTERVAL_MS * std.time.ns_per_ms, d.interval_ns);
    try testing.expectEqual(@as(u64, 50 * std.time.ns_per_ms), d.interval_ns);
    try env.put("SQUEEZEFS_META_FLUSH_INTERVAL_MS", "0");
    try testing.expect(resolveFlushCadence(&env).strict);
    try env.put("SQUEEZEFS_META_FLUSH_INTERVAL_MS", "junk");
    log.testing.expectErrorLogs(1);
    try testing.expectEqual(@as(u64, 50 * std.time.ns_per_ms), resolveFlushCadence(&env).interval_ns);
    try log.testing.expectAllFired();
    try testing.expectEqual(@as(usize, 64), inboundCap(4));
    try testing.expectEqual(@as(usize, 256), inboundCap(256));
    try testing.expectEqual(@as(usize, 8192), inboundCap(8192));
    try testing.expectEqual(@as(usize, 8192), inboundCap(100_000));
    // The windows' share: half the cells, the floor ring's 126 pages → 64.
    for ([_]u64{ 4, 126, 256, 8192, 100_000 }) |pages| try testing.expectEqual(inboundCap(pages) / 2, windowCells(pages));
    try testing.expectEqual(@as(usize, 64), windowCells(126));
    try testing.expectEqual(ErrorClass.refusal, classOf(error.VolumeFailed));
    try testing.expectEqual(ErrorClass.retryable, classOf(error.LaneQueueFull));
    try testing.expectEqual(ErrorClass.terminal, classOf(error.HoleCheckpointFailed));
    try testing.expectEqual(ErrorClass.terminal, classOf(error.InputOutput));
    try testing.expectEqual(ErrorClass.refusal, classOf(error.UnalignedDirectWrite));
    // The resident tag space: the barrier at its top, 4093 run slots below.
    try testing.expect(ud_barrier < 4096 and ud_slot_base >= 2 and max_slots > ring_entries);
}

test "the lane thread is sqz-jrnl<N> in /proc, an exec.Lane of the journal class, counted live, and joins owing nothing" {
    const h = try Harness.init(testing.allocator, "name");
    defer h.deinit();
    const live_before = stats.lanes_live.load();
    const spawned_before = stats.lanes_spawned.load();
    try h.spawnLane(.{}, null, 0);
    const lane = h.lane.?;
    try testing.expect(lane.threadId() != 0);
    var cbuf: [32]u8 = undefined;
    try testing.expectEqualStrings("sqz-jrnl7", try commOf(lane.threadId(), &cbuf));
    try testing.expectEqualStrings("sqz-jrnl7", lane.execLane().name);
    try testing.expectEqual(exec_lane.LaneClass.journal, lane.execLane().class);
    try testing.expectEqual(live_before + 1, stats.lanes_live.load());
    try testing.expectEqual(spawned_before + 1, stats.lanes_spawned.load());
    try testing.expect(lane.mode.isDirect());
    try testing.expect(!lane.onLaneThread());
    // An idle lane owes nothing, so its fiber's ONE park is untimed: three
    // backstop periods later it is still inside it (no park completed, no
    // tick).
    const idle: linux.timespec = .{ .sec = 0, .nsec = @intCast(3 * park_backstop_ns) };
    _ = linux.nanosleep(&idle, null);
    try testing.expectEqual(@as(u64, 0), lane.snapshot().parks);
    try testing.expectEqual(@as(u64, 0), lane.snapshot().tick_rescues);
    lane.shutdown();
    try testing.expectEqual(live_before, stats.lanes_live.load());
    // Every op after the stop answers the stopped class.
    var stopped: BarrierWaiter = .{};
    try testing.expectError(error.LaneStopped, lane.requestBarrier(&stopped));
    try testing.expectEqual(@as(u64, 0), lane.snapshot().tick_rescues);
}

test "N entries through the lane replay back present and in order; acks never precede landing; no tick rescues" {
    const h = try Harness.init(testing.allocator, "replay");
    defer h.deinit();
    // The coalesced barrier parked at the knob's ceiling: nothing but the
    // test's own requests barriers.
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    const writes_before = stats.lane_writes.load();
    const n: u64 = 16;
    var i: u64 = 0;
    var last_ack: u64 = 0;
    while (i < n) : (i += 1) {
        const a = try h.append(100 + i, 300 + i * 7, @truncate(i));
        const o = a.ticket.wait();
        try o.result;
        // The ack came after the entry landed: the registry's prefix covers it.
        try testing.expect(h.reg.completedUpto() >= a.res.paddedEnd());
        try testing.expect(o.acked_ns >= o.landed_ns);
        try testing.expect(o.ack_seq > last_ack);
        last_ack = o.ack_seq;
    }
    try testing.expectEqual(writes_before + n, stats.lane_writes.load());
    try testing.expectEqual(n, lane.snapshot().lane_writes);
    try testing.expectEqual(@as(usize, 0), h.reg.openCount());
    try testing.expectEqual(h.core.headPos(), h.reg.completedUpto());
    try testing.expectEqual(n, h.ring_stats.written_entries.load());

    var rec = try h.replay(0);
    defer rec.deinit();
    var inos: [32]u64 = undefined;
    const got = recoveredInos(&rec, &inos);
    try testing.expectEqual(@as(usize, n), got.len);
    for (got, 0..) |ino, k| try testing.expectEqual(100 + @as(u64, k), ino);
    for (rec.entries[1..], 1..) |e, k| try testing.expect(e.seq > rec.entries[k - 1].seq);
    try testing.expectEqual(h.core.headPos(), rec.head_pos);
    try testing.expectEqual(@as(u64, 0), rec.dropped_torn);
    const snap = lane.snapshot();
    try testing.expectEqual(@as(u64, 0), snap.tick_rescues);
    try testing.expectEqual(@as(u64, 0), snap.barriers_strict);
    try testing.expectEqual(@as(u64, 0), stats.ack_out_of_order.load());
    std.debug.print("\nmeasurement: coalesced, {d} sequential windows: fiber parks {d} ({d} per window), io_uring_enter {d} ({d} per window), wake writes {d}, elided {d}\n", .{ n, snap.parks, snap.parks / n, snap.enters, snap.enters / n, snap.wake_writes, snap.wake_elided });
}

test "strict cadence: ONE barrier per group before any ack; the k-th ack sees k barriers done" {
    const h = try Harness.init(testing.allocator, "strict");
    defer h.deinit();
    try h.spawnLane(.{}, "0", 0);
    const lane = h.lane.?;
    const strict_before = stats.barriers_strict.load();
    var k: u64 = 1;
    while (k <= 5) : (k += 1) {
        const a = try h.append(k, 500, 0x5A);
        try a.ticket.wait().result;
        // Sequential windows form one group each: a barrier per window,
        // complete BEFORE the ack.
        try testing.expectEqual(k, lane.snapshot().barriers_strict);
        try testing.expectEqual(@as(u64, 0), lane.snapshot().barriers_coalesced);
    }
    try testing.expectEqual(strict_before + 5, stats.barriers_strict.load());
    // An fsync on the strict cadence is the trailing barrier: one more.
    var t: BarrierWaiter = .{};
    try lane.requestBarrier(&t);
    try t.wait().result;
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    try testing.expectEqual(@as(u64, 0), lane.snapshot().barrier_failures);
    const snap = lane.snapshot();
    std.debug.print("\nmeasurement: strict, 5 sequential windows: fiber parks {d} ({d} per window incl. the barrier), wake writes {d}, elided {d}\n", .{ snap.parks, snap.parks / 5, snap.wake_writes, snap.wake_elided });
}

test "coalesced cadence: acks precede the barrier; an fsync request is answered by the trailing barrier; a short interval barriers on its own" {
    const h = try Harness.init(testing.allocator, "coalesced");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    var k: u64 = 0;
    while (k < 4) : (k += 1) {
        const a = try h.append(10 + k, 400, 0x33);
        try a.ticket.wait().result;
        try testing.expectEqual(@as(u64, 0), lane.snapshot().barriers_strict);
        try testing.expectEqual(@as(u64, 0), lane.snapshot().barriers_coalesced);
    }
    var t: BarrierWaiter = .{};
    try lane.requestBarrier(&t);
    try t.wait().result;
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    // Nothing acked since: a second request still pays its own trailing barrier.
    var t2: BarrierWaiter = .{};
    try lane.requestBarrier(&t2);
    try t2.wait().result;
    try testing.expectEqual(@as(u64, 2), lane.snapshot().barriers_coalesced);
    lane.shutdown();
    // The lane's exit owed no barrier (needs_flush was consumed by the request).
    try testing.expectEqual(@as(u64, 2), lane.snapshot().barriers_coalesced);

    // A 1 ms interval: the fiber's own flush timer barriers after an ack
    // with no request.
    const h2 = try Harness.init(testing.allocator, "coalesced-tick");
    defer h2.deinit();
    try h2.spawnLane(.{}, "1", 0);
    const a = try h2.append(1, 400, 0x44);
    try a.ticket.wait().result;
    spinUntil(struct {
        l: *JournalLane,
        fn ready(s: @This()) bool {
            return s.l.snapshot().barriers_coalesced >= 1;
        }
    }{ .l = h2.lane.? });
    try testing.expectEqual(@as(u64, 0), h2.lane.?.snapshot().tick_rescues);
}

test "§BB.4: a barrier an fsync pulls while a window admitted before it is still un-landed does NOT start until that window lands — the request is answered by a barrier that followed the landing; the hold costs no flush tick" {
    const h = try Harness.init(testing.allocator, "fsync-cover");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    // The device is slow: the window is admitted (pending) but its runs are
    // never issued until the seam clears — the ack-after-apply shape, where
    // the committer has already left.
    test_seams.delay_issue.store(1, .release);
    defer test_seams.delay_issue.store(0, .release);
    const parks0 = lane.snapshot().parks;
    const win = try h.append(3, 400, 0xC0);
    // An fsync behind it: its barrier must wait.
    var t: BarrierWaiter = .{};
    try lane.requestBarrier(&t);
    spinUntil(struct {
        l: *JournalLane,
        p0: u64,
        fn ready(s: @This()) bool {
            return s.l.snapshot().parks >= s.p0 + 4;
        }
    }{ .l = lane, .p0 = parks0 });
    try testing.expectEqual(@as(?Outcome, null), t.poll());
    try testing.expectEqual(@as(u64, 0), lane.snapshot().barriers_coalesced);
    try testing.expectEqual(@as(?Outcome, null), win.ticket.poll());
    // The device answers: the window lands, THEN the barrier starts and
    // the fsync is answered with the window on stable storage.
    test_seams.delay_issue.store(0, .release);
    try win.ticket.wait().result;
    const o = t.wait();
    try o.result;
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    try testing.expect(o.acked_ns != 0);
    // Replay: the entry is there.
    var rec = try h.replay(0);
    defer rec.deinit();
    try testing.expectEqual(@as(usize, 1), rec.entries.len);
}

test "§CH: a covering fsync JOINS the barrier in flight when that barrier's floor covers its want — answered by it, no barrier of its own — waits for the next when its want landed after that barrier started, and is answered at its admission once the durable floor covers it" {
    const h = try Harness.init(testing.allocator, "fsync-join");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    const a = try h.append(1, 400, 0xA1);
    try a.ticket.wait().result;
    // B1, pulled by a plain fsync, held in flight once its CQE is in.
    test_seams.hold_barrier_fold.store(1, .release);
    defer test_seams.hold_barrier_fold.store(0, .release);
    var t0: BarrierWaiter = .{};
    try lane.requestBarrier(&t0);
    spinUntil(struct {
        l: *JournalLane,
        fn ready(s: @This()) bool {
            return s.l.snapshot().barriers_coalesced == 1;
        }
    }{ .l = lane });
    // A's entry landed before B1 started: its fsync rides B1.
    var join: BarrierWaiter = .{};
    try lane.requestBarrierCovering(&join, a.res.paddedEnd());
    // Admitted at the fiber's next scan (the request's own wake).
    _ = spinUntilBy(struct {
        l: *JournalLane,
        fn ready(s: @This()) bool {
            return s.l.snapshot().fsync_joins == 1;
        }
    }{ .l = lane }, clock.monotonicNs() + 5 * std.time.ns_per_s);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().fsync_joins);
    // W2 reserved after B1 started and not landed (the device holds it):
    // its fsync cannot ride B1.
    test_seams.delay_issue.store(1, .release);
    defer test_seams.delay_issue.store(0, .release);
    const w2 = try h.append(2, 400, 0xA2);
    var next: BarrierWaiter = .{};
    try lane.requestBarrierCovering(&next, w2.res.paddedEnd());
    // B1 completes: t0 and the joined request are answered by it; the
    // other waits for a barrier after W2's landing.
    test_seams.hold_barrier_fold.store(0, .release);
    lane.kick();
    try t0.wait().result;
    try join.wait().result;
    try testing.expectEqual(@as(?Outcome, null), next.poll());
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    test_seams.delay_issue.store(0, .release);
    lane.kick();
    try w2.ticket.wait().result;
    try next.wait().result;
    try testing.expectEqual(@as(u64, 2), lane.snapshot().barriers_coalesced);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().fsync_joins);
    // A's want is below the durable floor now: answered at the admission,
    // no barrier.
    var durable: BarrierWaiter = .{};
    try lane.requestBarrierCovering(&durable, a.res.paddedEnd());
    try durable.wait().result;
    try testing.expectEqual(@as(u64, 2), lane.snapshot().barriers_coalesced);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().fsync_durable_at_admit);
    try testing.expect(lane.durableFloor() >= w2.res.paddedEnd());
}

// The window gate's report (0003 §BN): a barrier past the request half of
// the cells answered `LaneQueueFull`, which the backend mapped to EAGAIN
// for the application's fsync(2) — an errno POSIX fsync never answers and
// no application retries. A database's or a parallel build's fsyncs on
// one floor-ring lane reach 65.
test "THE FSYNC STORM: every request cell's worth of fsyncs and 64 more, each from its own thread, held behind an un-landed window (§BB.4) — none is refused (an fsync waits for a barrier that covers its landing, it never answers EAGAIN), the windows still find a cell each up to their share, and the landing answers every fsync Ok" {
    const h = try Harness.init(testing.allocator, "fsync-storm");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    test_seams.delay_issue.store(1, .release);
    defer test_seams.delay_issue.store(0, .release);
    // A window un-landed: every fsync requested behind it waits (§BB.4).
    const first = try h.append(1, 400, 0xA0);
    const n_fsyncs = lane.cells.len - lane.windowCellCount() + 64;
    const Fsync = struct {
        lane: *JournalLane,
        issued: *std.atomic.Value(usize),
        result: Error!void = {},

        fn run(self: *@This()) void {
            var t: BarrierWaiter = .{};
            self.lane.requestBarrier(&t) catch |e| {
                self.result = e;
                _ = self.issued.fetchAdd(1, .acq_rel);
                return;
            };
            _ = self.issued.fetchAdd(1, .acq_rel);
            self.result = t.wait().result;
        }
    };
    var issued: std.atomic.Value(usize) = .init(0);
    stats.fsync_waiters_hwm.set(0);
    const fsyncs = try testing.allocator.alloc(Fsync, n_fsyncs);
    defer testing.allocator.free(fsyncs);
    const threads = try testing.allocator.alloc(std.Thread, n_fsyncs);
    defer testing.allocator.free(threads);
    var windows: std.ArrayList(Ticket) = .empty;
    defer windows.deinit(testing.allocator);
    // Every exit answers what it holds: the device first, then the
    // windows' tickets, then the fsync threads.
    var spawned: usize = 0;
    var answered = false;
    defer if (!answered) {
        test_seams.delay_issue.store(0, .release);
        _ = first.ticket.wait();
        for (windows.items) |t| _ = t.wait();
        for (threads[0..spawned]) |t| t.join();
    };
    for (fsyncs, threads) |*f, *t| {
        f.* = .{ .lane = lane, .issued = &issued };
        t.* = try std.Thread.spawn(.{ .stack_size = 4 << 20 }, Fsync.run, .{f});
        spawned += 1;
    }
    spinUntil(struct {
        n: usize,
        issued: *std.atomic.Value(usize),
        fn ready(s: @This()) bool {
            return s.issued.load(.acquire) == s.n;
        }
    }{ .n = n_fsyncs, .issued = &issued });
    // The lane holds every one at once: none can be answered before the
    // window lands.
    spinUntil(struct {
        n: usize,
        fn ready(s: @This()) bool {
            return stats.fsync_waiters_hwm.load() >= s.n;
        }
    }{ .n = n_fsyncs });
    // Windows beside them: the share minus the one already held, every one
    // admitted.
    for (1..lane.windowCellCount()) |i| try windows.append(testing.allocator, (try h.append(1 + i, 400, 0xB0)).ticket);
    test_seams.delay_issue.store(0, .release);
    answered = true;
    try first.ticket.wait().result;
    for (windows.items) |t| try t.wait().result;
    for (threads) |t| t.join();
    var refused: usize = 0;
    for (fsyncs, 0..) |f, i| f.result catch |e| {
        if (refused == 0) std.debug.print("\nfsync storm: fsync {d} answered {t}\n", .{ i, e });
        refused += 1;
    };
    try testing.expectEqual(@as(usize, 0), refused);
    std.debug.print("\nfsync storm: {d} fsyncs behind {d} windows answered by {d} coalesced barriers\n", .{ n_fsyncs, lane.windowCellCount(), lane.snapshot().barriers_coalesced });
    try testing.expect(lane.snapshot().barriers_coalesced >= 1);
}

test "the fsync-hold seam (SQUEEZEFS_TEST_BARRIER_HOLD_FSYNCS, decision 0003 §CO.31): armed at 3, a landed window's cadence barrier and two fsyncs start no barrier; the third fsync spends the seam and ONE barrier answers all three; re-armed, a stopping lane is never held — its fsync is answered by the trailing barrier" {
    const h = try Harness.init(testing.allocator, "fsync-hold");
    defer h.deinit();
    // A 1 ms cadence: the window's barrier is due at its ack.
    try h.spawnLane(.{}, "1", 0);
    const lane = h.lane.?;
    test_seams.barrier_hold_fsyncs.store(3, .release);
    defer test_seams.barrier_hold_fsyncs.store(0, .release);
    stats.fsync_waiters_hwm.set(0);
    const a = try h.append(1, 400, 0xA1);
    try a.ticket.wait().result;
    var f: [3]BarrierWaiter = @splat(.{});
    try lane.requestBarrier(&f[0]);
    try lane.requestBarrier(&f[1]);
    spinUntil(struct {
        fn ready(_: @This()) bool {
            return stats.fsync_waiters_hwm.load() >= 2;
        }
    }{});
    // The poll that admitted them made its barrier decision before the
    // fiber reaches the top of its next one.
    test_seams.held.store(0, .release);
    test_seams.hold_before_scan.store(1, .release);
    defer {
        test_seams.hold_before_scan.store(0, .release);
        futex.wakeAll(&test_seams.hold_before_scan);
    }
    lane.kick();
    while (test_seams.held.load(.acquire) == 0) futex.wait(&test_seams.held, 0);
    try testing.expectEqual(@as(u64, 0), lane.snapshot().barriers_coalesced);
    try testing.expectEqual(@as(?Outcome, null), f[0].poll());
    try testing.expectEqual(@as(?Outcome, null), f[1].poll());
    test_seams.hold_before_scan.store(0, .release);
    futex.wakeAll(&test_seams.hold_before_scan);
    test_seams.held.store(0, .release);
    try lane.requestBarrier(&f[2]);
    for (&f) |*w| try w.wait().result;
    try testing.expectEqual(@as(u32, 0), test_seams.barrier_hold_fsyncs.load(.acquire));
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    try testing.expect(lane.durableFloor() >= a.res.paddedEnd());
    test_seams.barrier_hold_fsyncs.store(3, .release);
    var last: BarrierWaiter = .{};
    try lane.requestBarrier(&last);
    lane.shutdown();
    try last.wait().result;
    try testing.expectEqual(@as(u64, 2), lane.snapshot().barriers_coalesced);
}

/// The DUR-3 faces as a ticket counter: `started` hands out 1, 2, …;
/// `landed` records the tickets handed back.
const Dur3Log = struct {
    started: std.atomic.Value(u64) = .init(0),
    landed: std.atomic.Value(u64) = .init(0),
    last_landed: std.atomic.Value(u64) = .init(0),
    /// A ticket landed that was never started, or out of order.
    bad: std.atomic.Value(u64) = .init(0),

    fn barrierStarted(ctx: ?*anyopaque) u64 {
        const self: *Dur3Log = @ptrCast(@alignCast(ctx.?));
        return self.started.fetchAdd(1, .acq_rel) + 1;
    }

    fn barrierLanded(ctx: ?*anyopaque, ticket: u64) void {
        const self: *Dur3Log = @ptrCast(@alignCast(ctx.?));
        if (ticket == 0 or ticket > self.started.load(.acquire) or ticket <= self.last_landed.load(.acquire)) _ = self.bad.fetchAdd(1, .acq_rel);
        self.last_landed.store(ticket, .release);
        _ = self.landed.fetchAdd(1, .acq_rel);
    }

    fn hooks(self: *Dur3Log) Hooks {
        return .{ .ctx = self, .barrier_started = barrierStarted, .barrier_landed = barrierLanded };
    }
};

test "DUR-3 hooks: every lane barrier (strict group, coalesced, fsync) takes a start ticket before the device op and lands the SAME ticket, in order, before its requester is answered" {
    const h = try Harness.init(testing.allocator, "dur3");
    defer h.deinit();
    var d3: Dur3Log = .{};
    try h.spawnLane(d3.hooks(), "0", 0);
    const lane = h.lane.?;
    var k: u64 = 1;
    while (k <= 3) : (k += 1) {
        const a = try h.append(k, 500, 0x5A);
        try a.ticket.wait().result;
        // The strict group's barrier landed its ticket before the ack.
        try testing.expectEqual(k, d3.started.load(.acquire));
        try testing.expectEqual(k, d3.landed.load(.acquire));
        try testing.expectEqual(k, d3.last_landed.load(.acquire));
    }
    var t: BarrierWaiter = .{};
    try lane.requestBarrier(&t);
    try t.wait().result;
    try testing.expectEqual(@as(u64, 4), d3.started.load(.acquire));
    try testing.expectEqual(@as(u64, 4), d3.landed.load(.acquire));
    try testing.expectEqual(@as(u64, 0), d3.bad.load(.acquire));
    lane.shutdown();
    try testing.expectEqual(@as(u64, 4), d3.landed.load(.acquire));
}

const RollbackLog = struct {
    calls: std.ArrayList(struct { span: SeqSpan, window: Reservation }) = .empty,
    checkpoints: std.ArrayList(u64) = .empty,
    checkpoint_ok: bool = true,
    /// The conveyor's rollback of an ACKED window: it fail-stops the volume.
    acked: ?*journal.FailureLatch = null,
    gpa: Allocator,

    fn rollback(ctx: ?*anyopaque, span: SeqSpan, window: Reservation) void {
        const self: *RollbackLog = @ptrCast(@alignCast(ctx.?));
        self.calls.append(self.gpa, .{ .span = span, .window = window }) catch unreachable;
        if (self.acked) |l| _ = l.failStop();
    }

    fn checkpointPast(ctx: ?*anyopaque, padded_end: u64) bool {
        const self: *RollbackLog = @ptrCast(@alignCast(ctx.?));
        self.checkpoints.append(self.gpa, padded_end) catch unreachable;
        return self.checkpoint_ok;
    }

    fn hooks(self: *RollbackLog) Hooks {
        return .{ .ctx = self, .rollback = rollback, .checkpoint_past = checkpointPast };
    }

    fn deinit(self: *RollbackLog) void {
        self.calls.deinit(self.gpa);
        self.checkpoints.deinit(self.gpa);
    }
};

test "a torn window: the rollback hook runs with the stamped span, the hole is checkpointed, the latch counts one, a success resets it; replay drops exactly the hole" {
    const h = try Harness.init(testing.allocator, "torn");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    try h.spawnLane(rl.hooks(), "600000", 0);
    const lane = h.lane.?;

    const a = try h.append(1, page_entry, 0xA1);
    try a.ticket.wait().result;
    test_seams.fail_windows.store(1, .release);
    const b = try h.append(2, page_entry, 0xB2);
    const ob = b.ticket.wait();
    try testing.expectError(error.InputOutput, ob.result);
    try testing.expectEqual(@as(u32, 0), test_seams.fail_windows.load(.acquire));
    try testing.expectEqual(@as(usize, 1), rl.calls.items.len);
    try testing.expectEqual(SeqSpan.stamped(b.res.start, b.res.len), rl.calls.items[0].span);
    try testing.expectEqual(b.res, rl.calls.items[0].window);
    try testing.expectEqualSlices(u64, &.{b.res.paddedEnd()}, rl.checkpoints.items);
    try testing.expectEqual(@as(u32, 1), lane.latch.journal_failures.load(.acquire));
    try testing.expect(!lane.isFailed());
    // The hole still COMPLETED: the prefix moved past it.
    try testing.expect(h.reg.completedUpto() >= b.res.paddedEnd());
    const c = try h.append(3, page_entry, 0xC3);
    try c.ticket.wait().result;
    try testing.expectEqual(@as(u32, 0), lane.latch.journal_failures.load(.acquire));

    var rec = try h.replay(0);
    defer rec.deinit();
    var inos: [8]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{ 1, 3 }, recoveredInos(&rec, &inos));
    try testing.expectEqual(@as(u64, 1), rec.dropped_torn);
    try testing.expectEqual(c.res.paddedEnd(), rec.head_pos);
}

fn holdConflict(_: ?*anyopaque, _: journal_guard.member_fence.Op, class: journal_guard.member_fence.Class) journal_guard.member_fence.Answer {
    return .{ .verdict = if (class == .conflict) .held else .latch };
}

test "member fence: a held reservation conflict does not latch, is not counted, and does not roll back" {
    const h = try Harness.init(testing.allocator, "held-conflict");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var hooks = rl.hooks();
    hooks.readmit = holdConflict;
    try h.spawnLane(hooks, "600000", 0);
    const lane = h.lane.?;
    const fenced0 = journal_guard.stats.fenced.load();
    const failed0 = stats.volumes_failed.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_windows.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try testing.expectError(error.Held, a.ticket.wait().result);
    try testing.expectEqual(fenced0, journal_guard.stats.fenced.load());
    try testing.expectEqual(failed0, stats.volumes_failed.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
    try testing.expectEqual(@as(u32, 0), lane.latch.journal_failures.load(.acquire));
    try testing.expectEqual(@as(usize, 0), rl.calls.items.len);
    try testing.expectEqual(@as(usize, 0), rl.checkpoints.items.len);
    const b = try h.append(2, page_entry, 0xB2);
    try b.ticket.wait().result;
    lane.shutdown();
}

test "member fence: an EIO on an ACKED window is held and re-issued; the volume stays healthy (PR-6 soak cycle-3)" {
    const h = try Harness.init(testing.allocator, "held-acked-eio");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var word: journal_guard.member_fence.Resolution = .{};
    var readmit = journal_guard.member_fence.Readmit.joiner();
    readmit.word = &word;
    readmit.on_held_ctx = &word;
    readmit.on_held = struct {
        fn clearIt(ctx: ?*anyopaque) void {
            const w: *journal_guard.member_fence.Resolution = @ptrCast(@alignCast(ctx.?));
            _ = w.clear();
        }
    }.clearIt;
    var hooks = rl.hooks();
    hooks.readmit = journal_guard.member_fence.Readmit.hook;
    hooks.ctx = &readmit;
    hooks.word = &word;
    try h.spawnLane(hooks, "600000", 0);
    const lane = h.lane.?;
    rl.acked = &lane.latch;
    const failed0 = stats.volumes_failed.load();
    test_seams.fail_windows.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try a.ticket.wait().result;
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
    try testing.expectEqual(failed0, stats.volumes_failed.load());
    try testing.expectEqual(@as(usize, 0), rl.calls.items.len);
    lane.shutdown();
}

test "member fence: a held window write is re-issued once the word clears" {
    const h = try Harness.init(testing.allocator, "held-resume");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var word: journal_guard.member_fence.Resolution = .{};
    var readmit = journal_guard.member_fence.Readmit.joiner();
    readmit.word = &word;
    readmit.on_held_ctx = &word;
    readmit.on_held = struct {
        fn clearIt(ctx: ?*anyopaque) void {
            const w: *journal_guard.member_fence.Resolution = @ptrCast(@alignCast(ctx.?));
            _ = w.clear();
        }
    }.clearIt;
    var hooks = rl.hooks();
    hooks.readmit = journal_guard.member_fence.Readmit.hook;
    hooks.ctx = &readmit;
    hooks.word = &word;
    try h.spawnLane(hooks, "600000", 0);
    const lane = h.lane.?;
    const fenced0 = journal_guard.stats.fenced.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_windows.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try a.ticket.wait().result;
    try testing.expectEqual(fenced0, journal_guard.stats.fenced.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
    try testing.expectEqual(@as(u32, 0), lane.latch.journal_failures.load(.acquire));
    try testing.expectEqual(@as(usize, 0), rl.calls.items.len);
    lane.shutdown();
}

test "member fence: a retry answer is re-issued once" {
    const h = try Harness.init(testing.allocator, "retry-resume");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var readmit = journal_guard.member_fence.Readmit.joiner();
    readmit.obs.host_registered = true;
    readmit.obs.rtype = 3;
    var hooks = rl.hooks();
    hooks.readmit = journal_guard.member_fence.Readmit.hook;
    hooks.ctx = &readmit;
    try h.spawnLane(hooks, "600000", 0);
    const lane = h.lane.?;
    const fenced0 = journal_guard.stats.fenced.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_windows.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try a.ticket.wait().result;
    try testing.expectEqual(fenced0, journal_guard.stats.fenced.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
    try testing.expectEqual(@as(u32, 0), lane.latch.journal_failures.load(.acquire));
    try testing.expectEqual(@as(usize, 0), rl.calls.items.len);
    try testing.expectEqual(@as(u32, 0), readmit.obs.retry_credits);
    lane.shutdown();
}

test "member fence: a retry without remaining credits latches" {
    const h = try Harness.init(testing.allocator, "retry-exhausted");
    defer h.deinit();
    var readmit = journal_guard.member_fence.Readmit.joiner();
    readmit.obs.host_registered = true;
    readmit.obs.rtype = 3;
    const hooks: Hooks = .{ .ctx = &readmit, .readmit = journal_guard.member_fence.Readmit.hook };
    try h.spawnLane(hooks, "600000", 1);
    const lane = h.lane.?;
    const fenced0 = journal_guard.stats.fenced.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_windows.store(2, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try testing.expectError(error.ReservationConflict, a.ticket.wait().result);
    try testing.expectEqual(fenced0 + 1, journal_guard.stats.fenced.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.fenced, lane.latch.verdict());
    lane.shutdown();
}

test "member fence: a retry barrier is re-issued once" {
    const h = try Harness.init(testing.allocator, "retry-barrier");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var readmit = journal_guard.member_fence.Readmit.joiner();
    readmit.obs.host_registered = true;
    readmit.obs.rtype = 3;
    var hooks = rl.hooks();
    hooks.readmit = journal_guard.member_fence.Readmit.hook;
    hooks.ctx = &readmit;
    try h.spawnLane(hooks, "0", 0);
    const lane = h.lane.?;
    const fenced0 = journal_guard.stats.fenced.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_barriers.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try a.ticket.wait().result;
    try testing.expectEqual(fenced0, journal_guard.stats.fenced.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
    try testing.expectEqual(@as(u32, 0), lane.latch.barrier_failures.load(.acquire));
    lane.shutdown();
}

test "member fence: a held barrier is re-issued once the word clears" {
    const h = try Harness.init(testing.allocator, "held-barrier-resume");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var word: journal_guard.member_fence.Resolution = .{};
    var readmit = journal_guard.member_fence.Readmit.joiner();
    readmit.word = &word;
    readmit.on_held_ctx = &word;
    readmit.on_held = struct {
        fn clearIt(ctx: ?*anyopaque) void {
            const w: *journal_guard.member_fence.Resolution = @ptrCast(@alignCast(ctx.?));
            _ = w.clear();
        }
    }.clearIt;
    var hooks = rl.hooks();
    hooks.readmit = journal_guard.member_fence.Readmit.hook;
    hooks.ctx = &readmit;
    hooks.word = &word;
    try h.spawnLane(hooks, "0", 0);
    const lane = h.lane.?;
    const fenced0 = journal_guard.stats.fenced.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_barriers.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try a.ticket.wait().result;
    try testing.expectEqual(fenced0, journal_guard.stats.fenced.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
    try testing.expectEqual(@as(u32, 0), lane.latch.barrier_failures.load(.acquire));
    lane.shutdown();
}

test "member fence: shutdown terminates a pending word so a held waiter does not hang" {
    const h = try Harness.init(testing.allocator, "held-kd20");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var word: journal_guard.member_fence.Resolution = .{};
    var readmit = journal_guard.member_fence.Readmit.joiner();
    readmit.word = &word;
    var hooks = rl.hooks();
    hooks.readmit = journal_guard.member_fence.Readmit.hook;
    hooks.ctx = &readmit;
    hooks.word = &word;
    try h.spawnLane(hooks, "600000", 0);
    const lane = h.lane.?;
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_windows.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    const Closer = struct {
        fn go(l: *JournalLane) void {
            l.shutdown();
        }
    };
    const th = try std.Thread.spawn(.{}, Closer.go, .{lane});
    try testing.expectError(error.Held, a.ticket.wait().result);
    th.join();
    try testing.expectEqual(journal_guard.member_fence.Resolution.State.terminal, word.snapshot().state);
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
}

test "member fence: a second shutdown after the resolution word is gone does not fault" {
    const h = try Harness.init(testing.allocator, "held-kd20-word-gone");
    defer h.deinit();
    const word = try testing.allocator.create(journal_guard.member_fence.Resolution);
    word.* = .{};
    var hooks: Hooks = .{};
    hooks.word = word;
    try h.spawnLane(hooks, "0", 0);
    const lane = h.lane.?;
    lane.shutdown();
    try testing.expectEqual(journal_guard.member_fence.Resolution.State.terminal, word.snapshot().state);
    try testing.expectEqual(@as(?*journal_guard.member_fence.Resolution, null), lane.hooks.word);
    testing.allocator.destroy(word);
    lane.shutdown();
}

test "member fence: a held barrier conflict does not latch" {
    const h = try Harness.init(testing.allocator, "held-barrier");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    var hooks = rl.hooks();
    hooks.readmit = holdConflict;
    try h.spawnLane(hooks, "0", 0);
    const lane = h.lane.?;
    const fenced0 = journal_guard.stats.fenced.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_barriers.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try testing.expectError(error.Held, a.ticket.wait().result);
    try testing.expectEqual(fenced0, journal_guard.stats.fenced.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.healthy, lane.latch.verdict());
    try testing.expectEqual(@as(u32, 0), lane.latch.barrier_failures.load(.acquire));
    lane.shutdown();
}

test "a reservation conflict on an ACKED window's write latches the FENCE class (the gate's sigstop-preempt row): the conveyor's acked rollback fail-stops after the fence — writer_guard_fenced counts once, the verdict reads fenced" {
    const h = try Harness.init(testing.allocator, "fence-acked");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    // The fence's one log line, on the lane thread.
    try h.spawnLane(rl.hooks(), "600000", 1);
    const lane = h.lane.?;
    rl.acked = &lane.latch;
    const fenced0 = journal_guard.stats.fenced.load();
    test_seams.fail_errno.store(@backingInt(linux.E.BADE), .release);
    defer test_seams.fail_errno.store(0, .release);
    test_seams.fail_windows.store(1, .release);
    const a = try h.append(1, page_entry, 0xA1);
    try testing.expectError(error.ReservationConflict, a.ticket.wait().result);
    try testing.expectEqual(fenced0 + 1, journal_guard.stats.fenced.load());
    try testing.expectEqual(journal.FailureLatch.Verdict.fenced, lane.latch.verdict());
    lane.shutdown();
    try testing.expectEqual(@as(usize, 1), lane.testErrorLogsFired());
}

test "three consecutive journal-write failures latch the volume FAILED; every later op answers VolumeFailed" {
    const h = try Harness.init(testing.allocator, "failed");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator };
    defer rl.deinit();
    // The latch logs once, on the lane thread.
    try h.spawnLane(rl.hooks(), "600000", 1);
    const lane = h.lane.?;
    const failed_before = stats.volumes_failed.load();
    test_seams.fail_windows.store(journal.JOURNAL_FAILURE_LATCH, .release);
    var k: u64 = 0;
    while (k < journal.JOURNAL_FAILURE_LATCH) : (k += 1) {
        const a = try h.append(k + 1, 300, 0xEE);
        try testing.expectError(error.InputOutput, a.ticket.wait().result);
        try testing.expectEqual(k + 1 == journal.JOURNAL_FAILURE_LATCH, lane.isFailed());
    }
    try testing.expectEqual(@as(usize, journal.JOURNAL_FAILURE_LATCH), rl.calls.items.len);
    try testing.expectEqual(failed_before + 1, stats.volumes_failed.load());
    try testing.expectError(error.VolumeFailed, lane.latch.admitMutation());
    const r = try h.reserve(300);
    const ops = try h.build(r, 99, 300, 0x99);
    try testing.expectError(error.VolumeFailed, h.submit(r, ops));
    var refused: BarrierWaiter = .{};
    try testing.expectError(error.VolumeFailed, lane.requestBarrier(&refused));
    try testing.expectError(error.VolumeFailed, lane.submitStructural(ops));
    // The refused window's reservation is still the caller's to complete.
    h.reg.complete(&h.core, r.res);
    lane.shutdown();
    try testing.expectEqual(@as(usize, 1), lane.testErrorLogsFired());
}

test "a FAILED volume's in-flight windows: N windows admitted before the latch and failing after it are each rolled back, hole-covered and counted, and the lane logs ONE hole line for all N (the one-line law, `FailureLatch.admitsLine`; generic/753's dm-error logged ~50 per mount)" {
    const h = try Harness.init(testing.allocator, "failed-lines");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator, .checkpoint_ok = false };
    defer rl.deinit();
    // The lane thread's one error line: the first uncovered hole once FAILED.
    try h.spawnLane(rl.hooks(), "600000", 1);
    const lane = h.lane.?;
    const n_windows = 16;
    const failures0 = stats.write_failures.load();
    const holes0 = journal.meta_kv_journal_hole_checkpoint_failures.load();
    // Admitted while healthy, their writes owed (the device is slow)...
    test_seams.delay_issue.store(1, .release);
    defer test_seams.delay_issue.store(0, .release);
    defer test_seams.fail_windows.store(0, .release);
    var tickets: [n_windows]Ticket = undefined;
    for (&tickets, 0..) |*t, i| t.* = (try h.append(i + 1, 300, 0xEE)).ticket;
    // ...the volume latches FAILED (an acked window's failure), then every
    // one of them fails at the device.
    try testing.expect(lane.latch.failStop());
    test_seams.fail_windows.store(n_windows, .release);
    test_seams.delay_issue.store(0, .release);
    for (tickets) |t| try testing.expectError(error.InputOutput, t.wait().result);
    try testing.expectEqual(@as(usize, n_windows), rl.calls.items.len);
    try testing.expectEqual(@as(usize, n_windows), rl.checkpoints.items.len);
    try testing.expectEqual(failures0 + n_windows, stats.write_failures.load());
    try testing.expectEqual(holes0 + n_windows, journal.meta_kv_journal_hole_checkpoint_failures.load());
    lane.shutdown();
    try testing.expectEqual(@as(usize, 1), lane.testErrorLogsFired());
}

test "a hole checkpoint that cannot drain fails the survivors loud (no barrier, no ack of unreachable entries); one that drains acks after it" {
    const h = try Harness.init(testing.allocator, "hole");
    defer h.deinit();
    var rl: RollbackLog = .{ .gpa = testing.allocator, .checkpoint_ok = false };
    defer rl.deinit();
    try h.spawnLane(rl.hooks(), "0", 1);
    const lane = h.lane.?;
    const r = try h.reserve(500);
    const ops = try h.build(r, 5, 500, 0x55);
    const t = try lane.submitWriteBatch(.{ .window = r.res, .seq_base = r.seq_base, .ops = ops, .entries = 1, .acct = Harness.acctOf(r.res, ops), .apply_holes = true });
    try testing.expectError(error.HoleCheckpointFailed, t.wait().result);
    try testing.expectEqualSlices(u64, &.{r.res.paddedEnd()}, rl.checkpoints.items);
    try testing.expectEqual(@as(u64, 0), lane.snapshot().barriers_strict);
    try testing.expectEqual(@as(u32, 1), lane.latch.journal_failures.load(.acquire));
    try testing.expectEqual(@as(usize, 0), rl.calls.items.len);

    rl.checkpoint_ok = true;
    const r2 = try h.reserve(500);
    const ops2 = try h.build(r2, 6, 500, 0x66);
    const t2 = try lane.submitWriteBatch(.{ .window = r2.res, .seq_base = r2.seq_base, .ops = ops2, .entries = 1, .acct = Harness.acctOf(r2.res, ops2), .apply_holes = true });
    try t2.wait().result;
    try testing.expectEqualSlices(u64, &.{ r.res.paddedEnd(), r2.res.paddedEnd() }, rl.checkpoints.items);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_strict);
    lane.shutdown();
    try testing.expectEqual(@as(usize, 1), lane.testErrorLogsFired());
}

test "a misaligned run is REFUSED on the caller's thread before anything is queued (the posture tripwire counts it)" {
    const h = try Harness.init(testing.allocator, "misaligned");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    const r = try h.reserve(300);
    var page = try uring_fs.AlignedBuf.zeroed(testing.allocator, 8192, 4096);
    defer page.deinit();
    const bad = [_]WriteOp{.{ .offset = Harness.base + 1, .bytes = page.bytes[0..4096] }};
    const refusals_before = uring_fs.stats.unaligned_refusals.load();
    const writes_before = stats.lane_writes.load();
    // The tripwire logs at most once per second per site: allowed, not required.
    log.testing.expectErrorLogs(1);
    try testing.expectError(error.UnalignedDirectWrite, h.submit(r, &bad));
    log.testing.expectErrorLogs(0);
    try testing.expectEqual(refusals_before + 1, uring_fs.stats.unaligned_refusals.load());
    try testing.expectEqual(writes_before, stats.lane_writes.load());
    h.reg.complete(&h.core, r.res);
    // An aligned run on the same grain lands.
    const ok = [_]WriteOp{.{ .offset = Harness.base + 4096, .bytes = page.bytes[0..4096] }};
    const r2 = try h.reserve(300);
    const t = try h.submit(r2, &ok);
    try t.wait().result;
    _ = lane;
}

test "wake coalescing: N publishes between two polls of the stage-B fiber cost no eventfd write beyond the one that woke it" {
    const h = try Harness.init(testing.allocator, "coalesce");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    // Warm up; the ack lands BEFORE the fiber parks, so wait for the park
    // itself (the delivery word reads IDLE) — a publish that meets the
    // fiber still RUNNING elides its wake (train 2026-10-18: `expected 2,
    // found 1` on a loaded host).
    const warm = try h.append(1, 300, 0x01);
    try warm.ticket.wait().result;
    spinUntil(struct {
        f: *const Fiber,
        fn ready(s: @This()) bool {
            return s.f.state.load() == .idle;
        }
    }{ .f = lane.fiber.? });

    test_seams.held.store(0, .release);
    test_seams.hold_before_scan.store(1, .release);
    // Released on EVERY exit: a failed expectation with the fiber held at
    // the seam left `h.deinit()` waiting for ever (the shard's hang limit).
    defer {
        test_seams.hold_before_scan.store(0, .release);
        futex.wakeAll(&test_seams.hold_before_scan);
    }
    var tickets: [9]Ticket = undefined;
    // Publish #1 wakes the parked fiber: the one eventfd write.
    const w_idle = lane.snapshot().wake_writes;
    tickets[0] = (try h.append(2, 300, 0x02)).ticket;
    try testing.expectEqual(w_idle + 1, lane.snapshot().wake_writes);
    while (test_seams.held.load(.acquire) == 0) futex.wait(&test_seams.held, 0);
    // The fiber is held at the top of its poll: every publish from here
    // lands on a RUNNING fiber (the delivery word parks it as NOTIFIED) and
    // writes nothing; the poll that follows the release scans them all.
    const w0 = lane.snapshot().wake_writes;
    const e0 = lane.snapshot().wake_elided;
    var k: usize = 1;
    while (k < tickets.len) : (k += 1) tickets[k] = (try h.append(@intCast(2 + k), 300, @intCast(k))).ticket;
    const held_publishes: u64 = tickets.len - 1;
    try testing.expectEqual(w0, lane.snapshot().wake_writes);
    try testing.expectEqual(e0 + held_publishes, lane.snapshot().wake_elided);
    test_seams.hold_before_scan.store(0, .release);
    futex.wakeAll(&test_seams.hold_before_scan);
    for (tickets) |t| try t.wait().result;
    test_seams.held.store(0, .release);
    std.debug.print("\nmeasurement: {d} publishes between two fiber polls: eventfd writes {d}, elided {d}\n", .{ held_publishes, lane.snapshot().wake_writes - w0, lane.snapshot().wake_elided - e0 });
}

test "a parked predecessor holds its successors' answers: the prefix wait sits behind a reservation the lane never saw until it completes and kicks" {
    const h = try Harness.init(testing.allocator, "prefix");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    // A is reserved first and handed to nobody (a foreign completer's).
    const a = try h.reserve(400);
    const b = try h.append(2, 400, 0xB0);
    spinUntil(struct {
        l: *JournalLane,
        fn ready(s: @This()) bool {
            return s.l.snapshot().prefix_waits >= 1;
        }
    }{ .l = lane });
    // B landed and completed, yet its ack waits: completed_upto is held at A.
    try testing.expectEqual(a.res.start, h.reg.completedUpto());
    try testing.expectEqual(@as(?Outcome, null), b.ticket.poll());
    h.reg.complete(&h.core, a.res);
    lane.kick();
    try b.ticket.wait().result;
    try testing.expect(h.reg.completedUpto() >= b.res.paddedEnd());
}

// Rung 9 F6: 6–186 "rescues" per saturated write leg were 4 KiB journal
// writes and FSYNCs outlasting the 100 ms backstop on a shared saturated
// disk, counted at the tick. A tick that finds NOTHING moved is the device
// being slow (`journal_lane_park_backstop_ticks`), never a rescue.
test "a slow device: a window whose runs are owed past the backstop costs backstop ticks and ZERO tick rescues; it acks when the device answers" {
    const h = try Harness.init(testing.allocator, "slow-device");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    test_seams.delay_issue.store(1, .release);
    defer test_seams.delay_issue.store(0, .release);
    const parks0 = lane.snapshot().parks;
    const b = try h.append(2, 400, 0xB0);
    // Three parks the backstop ended with the window still owed (every
    // park after the admission's is a tick's: no CQE is coming, nothing
    // publishes); a park counts when it ends, its verdict at the next
    // poll, so three ended parks mean two judged ticks.
    spinUntil(struct {
        l: *JournalLane,
        p0: u64,
        fn ready(s: @This()) bool {
            return s.l.snapshot().parks >= s.p0 + 4;
        }
    }{ .l = lane, .p0 = parks0 });
    try testing.expectEqual(@as(?Outcome, null), b.ticket.poll());
    try testing.expectEqual(@as(u64, 0), lane.snapshot().tick_rescues);
    try testing.expect(lane.snapshot().backstop_ticks >= 2);
    // The device answers: the next tick issues the runs, the CQE acks.
    test_seams.delay_issue.store(0, .release);
    try b.ticket.wait().result;
    try testing.expectEqual(@as(u64, 0), lane.snapshot().tick_rescues);
}

// The rescue stays REACHABLE: a foreign completer that forgets to `kick`
// leaves the prefix wait with its condition satisfied and no wake — the tick
// finds the progress and counts exactly one rescue.
//
// The verdict is the acking poll's: its re-check finds the completed prefix,
// runs the verdicts and ACKS the successor inside `advanceDurability`, and
// judges the tick only after that returns — so the ack reaches its waiter
// BEFORE the rescue is counted. Reading the counter on the ack's heels is a
// race the waker/wakee preemption of a loaded box loses (`expected 1, found
// 0`: 4 of 200 under an 8-way `yes` load, once in a gate at load ~9); the
// pin waits for the VERDICT, the lane's own counter, never the ack.
test "a lost kick: a reservation completed elsewhere without a kick is found by the backstop's re-check — exactly one tick rescue, the successor acks" {
    const h = try Harness.init(testing.allocator, "lost-kick");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    const a = try h.reserve(400);
    const b = try h.append(2, 400, 0xB0);
    spinUntil(struct {
        l: *JournalLane,
        fn ready(s: @This()) bool {
            return s.l.snapshot().prefix_waits >= 1;
        }
    }{ .l = lane });
    try testing.expectEqual(@as(?Outcome, null), b.ticket.poll());
    const rescues0 = lane.snapshot().tick_rescues;
    h.reg.complete(&h.core, a.res);
    // No kick: only the backstop can find the completed prefix.
    try b.ticket.wait().result;
    try testing.expect(h.reg.completedUpto() >= b.res.paddedEnd());
    // The acking poll's verdict: one rescue, owed within the lane's next
    // few instructions — two liveness ticks later the verdict path is gone
    // and the row is red with the lane's counters.
    const judged = spinUntilBy(struct {
        l: *JournalLane,
        want: u64,
        fn ready(s: @This()) bool {
            return s.l.snapshot().tick_rescues >= s.want;
        }
    }{ .l = lane, .want = rescues0 + 1 }, clock.monotonicNs() + 2 * exec_lane.tick_ns);
    const snap = lane.snapshot();
    if (!judged) std.debug.print("\nlost kick: the acking poll never counted its rescue: tick rescues {d} (expected {d}), backstop ticks {d}, parks {d}, prefix waits {d}\n", .{ snap.tick_rescues, rescues0 + 1, snap.backstop_ticks, snap.parks, snap.prefix_waits });
    try testing.expect(judged);
    try testing.expectEqual(rescues0 + 1, snap.tick_rescues);
}

test "a predecessor handed off late joins the group at its journal position: acks leave in journal order" {
    const h = try Harness.init(testing.allocator, "late");
    defer h.deinit();
    try h.spawnLane(.{}, "0", 0);
    const lane = h.lane.?;
    const ra = try h.reserve(400);
    const ops_a = try h.build(ra, 1, 400, 0xA0);
    const b = try h.append(2, 400, 0xB0);
    spinUntil(struct {
        l: *JournalLane,
        fn ready(s: @This()) bool {
            return s.l.snapshot().prefix_waits >= 1;
        }
    }{ .l = lane });
    try testing.expectEqual(@as(?Outcome, null), b.ticket.poll());
    const ta = try h.submit(ra, ops_a);
    const oa = ta.wait();
    const ob = b.ticket.wait();
    try oa.result;
    try ob.result;
    try testing.expect(oa.ack_seq < ob.ack_seq);
    // One group, one strict barrier for both.
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_strict);
    try testing.expectEqual(@as(u64, 0), stats.ack_out_of_order.load());
}

test "a structural entry is answered when it LANDS (no group, no ack, no barrier) and the ONE registry still orders both classes: a user window behind it waits for its completion" {
    const h = try Harness.init(testing.allocator, "structural");
    defer h.deinit();
    try h.spawnLane(.{}, "0", 0);
    const lane = h.lane.?;
    // S is reserved first (an SMO entry's reservation), then a user window
    // U behind it; U lands and completes but its prefix wait sits behind S.
    const rs = try h.reserve(400);
    const ops_s = try h.build(rs, 7, 400, 0x5E);
    const u = try h.append(8, 400, 0xA8);
    spinUntil(struct {
        l: *JournalLane,
        fn ready(s: @This()) bool {
            return s.l.snapshot().prefix_waits >= 1;
        }
    }{ .l = lane });
    try testing.expectEqual(@as(?Outcome, null), u.ticket.poll());
    const acks0 = lane.snapshot().acks;
    const barriers0 = lane.snapshot().barriers_strict;
    const ts = try lane.submitStructural(ops_s);
    const os = ts.wait();
    try os.result;
    // Landed, not acked: no ack sequence, no barrier, the reservation still
    // the caller's.
    try testing.expectEqual(@as(u64, 0), os.ack_seq);
    try testing.expectEqual(acks0, lane.snapshot().acks);
    try testing.expectEqual(barriers0, lane.snapshot().barriers_strict);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().structural_writes);
    try testing.expectEqual(rs.res.start, h.reg.completedUpto());
    try testing.expectEqual(@as(?Outcome, null), u.ticket.poll());
    // The caller's half of the contract: complete, then kick.
    h.reg.complete(&h.core, rs.res);
    lane.kick();
    try u.ticket.wait().result;
    try testing.expect(h.reg.completedUpto() >= u.res.paddedEnd());
    try testing.expectEqual(@as(u64, 1), lane.snapshot().lane_writes);
    // Both entries replay, in journal order.
    var rec = try h.replay(0);
    defer rec.deinit();
    var inos: [4]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{ 7, 8 }, recoveredInos(&rec, &inos));
}

test "a 4-thread submit storm: every window acked Ok, the registry settles, replay holds every entry seq-sorted" {
    const h = try Harness.init(testing.allocator, "storm");
    defer h.deinit();
    try h.spawnLane(.{}, "0", 0);
    const lane = h.lane.?;
    const threads_n = 4;
    const per_thread = 32;
    const Task = struct {
        fn run(hh: *Harness, t: u64, failed: *std.atomic.Value(u32)) void {
            runInner(hh, t) catch {
                _ = failed.fetchAdd(1, .monotonic);
            };
        }
        fn runInner(hh: *Harness, t: u64) !void {
            var i: u64 = 0;
            while (i < per_thread) : (i += 1) {
                const ino = 1000 * (t + 1) + i;
                // Each thread owns its images (the shared list is not thread-safe).
                var key: [9]u8 = undefined;
                std.mem.writeInt(u64, key[0..8], ino, .big);
                key[8] = journal.TREE_INODES;
                const entry_len: u64 = 300 + (t * 13 + i) % 200;
                const value_len: usize = @intCast(entry_len - journal.ENTRY_HDR_LEN - 1 - journal.RECORD_HEADER_LEN - key.len);
                const value = try testing.allocator.alloc(u8, value_len);
                defer testing.allocator.free(value);
                @memset(value, @truncate(ino));
                const r = try hh.reserve(entry_len);
                const recs = [_]journal.RecordFrame{.{ .tag = journal.tagFor(journal.TREE_INODES, 0), .key = &key, .kind = .put, .seq = r.seq_base, .value = value }};
                var img = try journal.buildEntryWrite(testing.allocator, hh.layout, hh.geo, 0, r.res, &recs);
                defer img.deinit();
                const ticket = while (true) {
                    if (hh.submit(r, img.ops)) |tk| break tk else |e| {
                        if (e != error.LaneQueueFull) return e;
                        std.Thread.yield() catch {};
                    }
                };
                const o = ticket.wait();
                try o.result;
                try testing.expect(hh.reg.completedUpto() >= r.res.paddedEnd());
            }
        }
    };
    var failed: std.atomic.Value(u32) = .init(0);
    var threads: [threads_n]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, Task.run, .{ h, @as(u64, i), &failed });
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u32, 0), failed.load(.monotonic));
    const total: u64 = threads_n * per_thread;
    try testing.expectEqual(total, lane.snapshot().lane_writes);
    try testing.expectEqual(total, lane.snapshot().acks);
    try testing.expectEqual(@as(usize, 0), h.reg.openCount());
    try testing.expectEqual(h.core.headPos(), h.reg.completedUpto());
    try testing.expectEqual(@as(u64, 0), h.core.admitted());
    try testing.expectEqual(@as(u64, 0), stats.ack_out_of_order.load());

    var rec = try h.replay(0);
    defer rec.deinit();
    var inos: [total]u64 = undefined;
    const got = recoveredInos(&rec, &inos);
    try testing.expectEqual(@as(usize, total), got.len);
    for (rec.entries[1..], 1..) |e, k| try testing.expect(e.seq > rec.entries[k - 1].seq);
    std.mem.sort(u64, got, {}, std.sort.asc(u64));
    var t: u64 = 0;
    while (t < threads_n) : (t += 1) {
        var i: u64 = 0;
        while (i < per_thread) : (i += 1) try testing.expectEqual(1000 * (t + 1) + i, got[@intCast(t * per_thread + i)]);
    }
    try testing.expectEqual(@as(u64, 0), rec.dropped_torn);
    const snap = lane.snapshot();
    // Strict: at most one barrier per window, and groups amortize them.
    try testing.expect(snap.barriers_strict >= 1 and snap.barriers_strict <= total);
    std.debug.print("\nmeasurement: strict storm, {d} threads × {d} windows: fiber parks {d}, io_uring_enter {d}, barriers {d} (groups), wake writes {d}, elided {d}, tick rescues {d}\n", .{ threads_n, per_thread, snap.parks, snap.enters, snap.barriers_strict, snap.wake_writes, snap.wake_elided, snap.tick_rescues });
}

test "shutdown drains: windows submitted and never awaited are still landed, acked and left durable; the join owes nothing" {
    const h = try Harness.init(testing.allocator, "drain");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    var tickets: [12]Ticket = undefined;
    var ends: [12]u64 = undefined;
    for (&tickets, 0..) |*t, i| {
        const a = try h.append(@intCast(50 + i), 300, @intCast(i));
        t.* = a.ticket;
        ends[i] = a.res.paddedEnd();
    }
    lane.shutdown();
    for (tickets) |t| try t.wait().result;
    // The trailing coalesced barrier ran at exit (acked entries left durable).
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    try testing.expectEqual(@as(usize, 0), h.reg.openCount());
    try testing.expectEqual(h.core.headPos(), h.reg.completedUpto());
    var rec = try h.replay(0);
    defer rec.deinit();
    try testing.expectEqual(@as(usize, 12), rec.entries.len);
    try testing.expectEqual(ends[11], rec.head_pos);
    const r = try h.reserve(300);
    const ops = try h.build(r, 1, 300, 0);
    try testing.expectError(error.LaneStopped, h.submit(r, ops));
    h.reg.complete(&h.core, r.res);
}

test "a dead ring latches the volume FAILED at once (a device fence is terminal), counted on journal_lane_rings_dead; the in-flight window fails RingFailed; later requests refuse VolumeFailed" {
    const h = try Harness.init(testing.allocator, "deadring");
    defer h.deinit();
    // TWO error logs on the lane thread: the latch line and the exec lane's
    // own dead-ring line.
    try h.spawnLane(.{}, "600000", 2);
    const lane = h.lane.?;
    const dead0 = stats.rings_dead.load();
    const failed0 = stats.volumes_failed.load();
    const a = try h.append(1, 500, 0x11);
    try a.ticket.wait().result;
    try testing.expect(!lane.isFailed());
    // The poll that admits b prepares its WRITE SQE, then the ring dies before
    // any enter, as a failed `io_uring_enter` leaves it. A foreign message
    // posted during that poll (the shutdown kick's shape) sends the lane loop
    // through its pre-park flush: a dead ring must submit nothing there.
    test_seams.held.store(0, .release);
    test_seams.hold_before_scan.store(1, .release);
    const b = try h.append(2, 500, 0x22);
    while (test_seams.held.load(.acquire) == 0) futex.wait(&test_seams.held, 0);
    test_seams.kill_ring.store(1, .release);
    lane.execLane().postCancelOp(lane.fiber.?);
    test_seams.hold_before_scan.store(0, .release);
    futex.wakeAll(&test_seams.hold_before_scan);
    try testing.expectError(error.RingFailed, b.ticket.wait().result);
    test_seams.held.store(0, .release);
    try testing.expect(lane.isFailed());
    try testing.expectEqual(dead0 + 1, stats.rings_dead.load());
    try testing.expectEqual(failed0 + 1, stats.volumes_failed.load());
    var refused: BarrierWaiter = .{};
    try testing.expectError(error.VolumeFailed, lane.requestBarrier(&refused));
    lane.shutdown();
    try testing.expectEqual(@as(usize, 2), lane.testErrorLogsFired());
    try testing.expect(!lane.execLane().alive.load(.acquire));
    // The healthy entry stands on the device; the dead one never landed.
    var rec = try h.replay(0);
    defer rec.deinit();
    var inos: [4]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{1}, recoveredInos(&rec, &inos));
}

test "a same-lane fiber's ticket wait is a fiber park: a fiber on the journal lane submits a structural entry and a barrier and is answered by the lane's own CQEs" {
    const h = try Harness.init(testing.allocator, "samelane");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    const r = try h.reserve(400);
    const ops = try h.build(r, 3, 400, 0x3C);
    const Job = struct {
        lane: *JournalLane,
        ops: []const WriteOp,
        structural_ok: bool = false,
        barrier_ok: bool = false,
        on_lane: bool = false,
        done: futex.Word = .init(0),

        fn run(context: *const anyopaque) void {
            const p: *const *@This() = @ptrCast(@alignCast(context));
            const j = p.*;
            j.on_lane = j.lane.onLaneThread();
            if (j.lane.submitStructural(j.ops)) |t| {
                j.structural_ok = if (t.wait().result) |_| true else |_| false;
            } else |_| {}
            var t: BarrierWaiter = .{};
            if (j.lane.requestBarrier(&t)) {
                j.barrier_ok = if (t.wait().result) |_| true else |_| false;
            } else |_| {}
            j.done.store(1, .release);
            futex.wakeAll(&j.done);
        }
    };
    var job: Job = .{ .lane = lane, .ops = ops };
    var g: Io.Group = .init;
    group_mod.addMember(&g);
    const jp: *Job = &job;
    _ = try lane.execLane().spawn(.group, .{ .group = Job.run }, std.mem.asBytes(&jp), &g, .blocked);
    while (job.done.load(.acquire) == 0) futex.wait(&job.done, 0);
    group_mod.awaitGroup(&g, null, &.{}) catch {};
    try testing.expect(job.on_lane);
    try testing.expect(job.structural_ok);
    try testing.expect(job.barrier_ok);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().structural_writes);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    h.reg.complete(&h.core, r.res);
    var rec = try h.replay(0);
    defer rec.deinit();
    var inos: [4]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{3}, recoveredInos(&rec, &inos));
}

test "a fiber on ANOTHER lane waiting on a journal ticket parks only itself: a bystander fiber homed on the same lane runs while stage B is held before the ack; the wait counts as a fiber park, a raw thread's as a raw park (decision 0001 amendment 2026-10-18, the journal lane)" {
    // The route outlives the lane (deliver wakes through it until the
    // stage-B fiber's exit), so the executor is built first and torn down
    // last.
    const sqz = try sqz_io.SqzIo.testInstance();
    defer sqz.deinit();
    const io = sqz.io();
    const h = try Harness.init(testing.allocator, "foreign-fiber");
    defer h.deinit();
    try h.spawnLane(.{}, "600000", 0);
    const lane = h.lane.?;
    lane.routeWaits(io);
    const fiber_parks0 = stats.wait_fiber_parks.load();
    const raw_parks0 = stats.wait_raw_parks.load();
    // The test thread is a raw waiter through the route: one raw park.
    const warm = try h.append(1, 300, 0x01);
    try warm.ticket.wait().result;
    try testing.expectEqual(raw_parks0 + 1, stats.wait_raw_parks.load());
    try testing.expectEqual(fiber_parks0, stats.wait_fiber_parks.load());
    spinUntil(struct {
        f: *const Fiber,
        fn ready(s: @This()) bool {
            return s.f.state.load() == .idle;
        }
    }{ .f = lane.fiber.? });

    // Stage B held at the top of its next poll: the barrier request below
    // is published, wakes the fiber, and sits in the fsync inbox — no
    // barrier can start, so the fsync's ack is held without a sleep.
    test_seams.held.store(0, .release);
    test_seams.hold_before_scan.store(1, .release);
    defer {
        test_seams.hold_before_scan.store(0, .release);
        futex.wakeAll(&test_seams.hold_before_scan);
        test_seams.held.store(0, .release);
    }
    const S = struct {
        /// A handler's fsync from a fiber on a meta lane.
        fn fsync(l: *JournalLane) Error!void {
            var t: BarrierWaiter = .{};
            try l.requestBarrier(&t);
            return t.wait().result;
        }
        /// The bystander on the same lane: runs iff the lane thread is free.
        fn bystander(ran: *futex.Word) void {
            ran.store(1, .release);
            futex.wakeAll(ran);
        }
    };
    const mlane = sqz.metaLanes()[0];
    var waiter = try sqz.spawnOn(mlane, S.fsync, .{lane});
    while (test_seams.held.load(.acquire) == 0) futex.wait(&test_seams.held, 0);
    // The ack is held: the waiter is parked, counted before its park.
    while (stats.wait_fiber_parks.load() == fiber_parks0 and stats.wait_raw_parks.load() == raw_parks0 + 1) std.atomic.spinLoopHint();
    var ran: futex.Word = .init(0);
    var by = try sqz.spawnOn(mlane, S.bystander, .{&ran});
    // THE LAW: the bystander runs during the fsync wait. A waiter that held
    // the lane thread would keep it off the CPU until the ack; the bound is
    // a diagnostic, never a synchronization (the held ack cannot arrive, so
    // a timeout here means the lane thread is held — a free lane runs the
    // bystander in microseconds, loaded venue or not).
    while (ran.load(.acquire) == 0) {
        if (futex.waitTimeout(&ran, 0, 30 * std.time.ns_per_s) == .timed_out and ran.load(.acquire) == 0) {
            std.debug.print("the fiber waiting on the journal ticket holds its lane thread: the bystander never ran\n", .{});
            test_seams.hold_before_scan.store(0, .release);
            futex.wakeAll(&test_seams.hold_before_scan);
            try waiter.await(io);
            by.await(io);
            return error.TestExpectedEqual;
        }
    }
    by.await(io);
    try testing.expectEqual(fiber_parks0 + 1, stats.wait_fiber_parks.load());
    try testing.expectEqual(raw_parks0 + 1, stats.wait_raw_parks.load());
    // Release stage B: the barrier runs, the fsync is acked through the route.
    test_seams.hold_before_scan.store(0, .release);
    futex.wakeAll(&test_seams.hold_before_scan);
    try waiter.await(io);
    try testing.expectEqual(@as(u64, 1), lane.snapshot().barriers_coalesced);
    try testing.expectEqual(fiber_parks0 + 1, stats.wait_fiber_parks.load());
}

test "the stats JSON names every lane counter" {
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeStatsJson(&w);
    const s = w.buffered();
    for ([_][]const u8{ "\"journal_lanes_spawned\":", "\"journal_lanes_live\":", "\"journal_ring_lane_writes\":", "\"journal_lane_structural_writes\":", "\"journal_lane_write_failures\":", "\"journal_lane_rollbacks\":", "\"journal_lane_barriers_strict\":", "\"journal_lane_barriers_coalesced\":", "\"journal_lane_barrier_failures\":", "\"journal_lane_wake_writes\":", "\"journal_lane_wake_elided\":", "\"journal_lane_parks\":", "\"journal_lane_park_tick_rescues\":", "\"journal_lane_park_backstop_ticks\":", "\"journal_lane_prefix_waits\":", "\"journal_lane_wait_fiber_parks\":", "\"journal_lane_wait_raw_parks\":", "\"journal_lane_fsync_waiters_hwm\":", "\"journal_lane_queue_full\":", "\"journal_lane_volumes_failed\":", "\"journal_lane_rings_dead\":", "\"journal_lane_cqe_orphan\":", "\"journal_lane_ack_out_of_order\":" }) |needle| {
        try testing.expect(std.mem.indexOf(u8, s, needle) != null);
    }
}
