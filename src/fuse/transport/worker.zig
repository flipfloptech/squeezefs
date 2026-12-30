//! The queue worker (charter §4 "Bring-up", "Rings per queue", "Delivery",
//! "Worker pass", "Buffer pools and zero-copy", "Teardown";
//! `docs/porting/fuse_uring_transport.md` §1, §2, §5, §8, §11;
//! `fuse_mainline_pools.md` §2–§5): one OS thread `sqz-fuse-ur<qid>` per
//! ring of a queue owning ONE SQE128 io_uring (`ParkedRing128`), the
//! queue's slot table for its share of the depth, the 288 B ent headers and
//! the ring's commit-cell queue. Linux only.
//!
//! The pass, verbatim in the model-checked order (§8.1): drain → DISARM →
//! pump the commit cells through the per-ent gate → pump the handlers'
//! bridge requests (lazy extractions, direct stores) → mid-pass reap of
//! finished bridges → poll ONE fused handler frame → unpark scan → the
//! bridge deadline scan → re-arm the standing READ → the 100 ms backstop iff
//! the ring owes any reply, a bridge is pending or a fused frame is queued →
//! ONE `io_uring_enter` carrying every SQE this pass pushed and the wait
//! (unbounded only when idle and owing nothing; non-blocking when work is in
//! hand) → reap → per CQE: the wake, the error ladder, a DELIVERY, a bridge
//! or cancel completion → re-REGISTER and the backoff retries. Commits
//! BATCH: a push only appends to the SQ, the loop-bottom enter flushes (31 →
//! 9 `io_uring_enter` per create on the reference).
//!
//! THE BUFFER POOL (Linux ≥ 7.3, uapi 7.46): the queue's region of the
//! session's `Pool` is registered at fixed index `Pool.POOL_INDEX` on every
//! ring of the queue; the queue's first ring hands it over by `ADD_QUEUE`
//! + a REGISTERED `ADD_BUFPOOL`; every REGISTER (the 288 B header iovec and
//! a `{NULL, 0}` payload iovec) and COMMIT carries `IORING_URING_CMD_FIXED`
//! and the pool's index; a request's payload sits at the header's `offset`
//! into the region. With CAP_SYS_ADMIN the queue is created ZERO-COPY: a
//! sparse slot per entry at `1 + ent` the kernel fills with the app's pages
//! for a READ or WRITE of a file opened with `FOPEN_IO_URING_ZERO_COPY`
//! (`FUSE_URING_ENT_ZERO_COPY` states it per delivery; `imu->ubuf = 0`:
//! `addr` is the byte offset into the slot). Paged READ bodies move in by
//! `READ_FIXED(fd → slot)` — the direct device leg, the fd-source leg from
//! a MAP_SHARED fill pool, or the bounce leg from the session's memfd slab
//! (daemon CPU/GiB −24 % measured on the fd-source leg). Paged WRITE
//! payloads are HELD in the slot when the filesystem's gate admits the
//! shape — the W1 class (≤ PATCH_MAX; holding W1-ineligible shapes measured
//! 0.45×) or the overlay class (above it: the streaming write lands by
//! `WRITE_FIXED(device ← slot)`, charter §6.2 item 1) — and extracted at
//! delivery otherwise; a WRITE the kernel COPIED into the pool is held in
//! its pool buffer the same way (`WRITE_FIXED(device ← pool)`). Bridges are
//! deadline-bounded (30 s, AsyncCancel once, must-stay-0 cancels), and the
//! commit FOLLOWS the bridge CQE: the slot stays Delivered until then.
//!
//! THE ARM BARRIER COUNTS SUBMISSIONS, NOT COMPLETIONS: a REGISTER's CQE is
//! not an ack — the kernel parks the ent and completes it only when it
//! DELIVERS a request on it, and it routes requests to the ring only once
//! `is_ring_ready()` observes EVERY queue armed.
//!
//! Why a dedicated thread and not an `exec.Lane`: `Lane` owns std's 64 B
//! `ParkedRing`; the FUSE uring command needs the 80 B command area of an
//! SQE128 ring (`io/uring128.zig`). The fused handler poll therefore runs
//! the filesystem's SYNC try-only probe path (arm (a)'s ladder) once per
//! pass per frame from a bounded run-queue; a frame the ladder cannot
//! answer within `FUSED_POLL_MAX` polls is handed to the handler lane.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const assert = std.debug.assert;

const uring128 = @import("../../io/uring128.zig");
const ring_park = @import("../../io/ring_park.zig");
const tick_law = @import("../../sync/tick.zig");
const abi = @import("../abi.zig");
const codec = @import("../codec.zig");
const geometry = @import("../geometry.zig");
const pass_stamps = @import("pass_stamps.zig");
const slot = @import("slot.zig");
const zc = @import("zc.zig");
const commit_queue = @import("commit_queue.zig");
const fsv = @import("filesystem_vtable.zig");
const counters = @import("../../core/counters.zig");
const clock = @import("../../core/clock.zig");
const log = @import("../../core/log.zig");
const derive = @import("../../core/derive.zig");
const rtt = @import("../../core/rtt.zig");
const thread_name = @import("../../core/thread_name.zig");
const futex = @import("../../sync/futex.zig");
const completion = @import("../../sync/completion.zig");
const mpmc = @import("../../sync/mpmc.zig");
const exec = @import("../../exec/exec.zig");
const placement = @import("../../exec/placement.zig");
const mem_budget = @import("../../mem/budget.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("fuse/transport/worker is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

pub const SqzIo = exec.SqzIo;

// ---------------------------------------------------------------------------
// Constants with their reasons.
// ---------------------------------------------------------------------------

/// The park backstop while the group owes a reply, a bridge is pending or a
/// fused frame is queued: the ipc dd-reaper's shipped cadence. Field
/// captures proved cross-thread wake chains lose exactly one wake under
/// load (two delivered LOOKUPs whose handlers REPLIED sat unpumped for 23
/// min while every worker slept in cq-wait, generic/795); idle workers keep
/// the zero-cost unbounded park.
pub const PARK_BACKSTOP_NS: u64 = 100 * std.time.ns_per_ms;
/// The whole-group wait for live leases at the drain (was 1 ms…100 ms PER
/// ENT in series = 3.2 s at depth 32).
pub const DRAIN_LEASE_BUDGET_NS: u64 = 100 * std.time.ns_per_ms;
/// Reply residency after the drain (finding 32): the unmount's own
/// FLUSH/RELEASE against this session arrives AFTER the drain, and an ent
/// left in userspace is `waiting ≥ 1` — the 59-minute cloud wedge. Bounded
/// parks on the worker's own ring, never a sleep-poll (Q14).
pub const RESIDENCY_NS: u64 = 30 * std.time.ns_per_s;
pub const RESIDENCY_PARK_NS: u64 = 10 * std.time.ns_per_ms;

/// The pool's and the bounce slab's alignment: page-aligned spans so the
/// fixed-buffer registration sees whole pages (one vma).
pub const ARENA_ALIGN: usize = 4096;
/// `sizeof(fuse_uring_req_header)`: ent `i`'s header at `i × 288`.
pub const HEADER_STRIDE: usize = @sizeOf(abi.fuse_uring_req_header);

comptime {
    assert(HEADER_STRIDE == 288);
}

/// CQE `res` errnos that mean the connection is gone.
pub fn isDisconnect(e: linux.E) bool {
    return switch (e) {
        .NOTCONN, .CONNABORTED, .NODEV, .PIPE, .BADF, .SHUTDOWN => true,
        else => false,
    };
}

/// The kernel rejected the protocol itself (not this request).
fn isProtocolRejection(e: linux.E) bool {
    return switch (e) {
        .OPNOTSUPP, .INVAL, .NOSYS => true,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Counters (stats-inode keys).
// ---------------------------------------------------------------------------

/// `transport_ring_requests` / `transport_ring_replies`: deliveries
/// dispatched / COMMIT_AND_FETCH pushed (auto-commits and inline serves
/// included).
pub var ring_requests: counters.ShardedCounter = .{};
pub var ring_replies: counters.ShardedCounter = .{};
/// `transport_ring_reads`: READs delivered — the partition law's left side.
pub var ring_reads: counters.ShardedCounter = .{};
/// `transport_registers`: REGISTER SQEs pushed (arm + re-REGISTER + retries).
pub var registers: counters.ShardedCounter = .{};
/// `transport_cqe_errors`: negative-result CQEs.
pub var cqe_errors: counters.ShardedCounter = .{};
/// `transport_forget_autocommits`: FORGET/BATCH_FORGET deliveries committed
/// by the worker; `transport_forget_entries` the nlookup records inside them.
pub var forget_autocommits: counters.ShardedCounter = .{};
pub var forget_entries: counters.ShardedCounter = .{};
/// `transport_meta_inline_serves` / `_demotes`: LOOKUPs and GETATTRs the
/// filesystem's try-only `probe_meta` answered on this thread / declined to
/// the lane (decision 0003 §AB.1). Partition: `serves + demotes ≡ LOOKUP +
/// GETATTR deliveries`.
pub var meta_inline_serves: counters.ShardedCounter = .{};
pub var meta_inline_demotes: counters.ShardedCounter = .{};
/// `transport_flush_inline_serves` / `_demotes` (a no-open session,
/// decision 0003 §AF): FLUSHes — the drain at every close — the
/// filesystem's try-only probe answered on this thread (nothing to drain) /
/// handed to the CPU's lane to drain. Partition: `serves + demotes ≡ FLUSH
/// deliveries` on a no-open session.
pub var flush_inline_serves: counters.ShardedCounter = .{};
pub var flush_inline_demotes: counters.ShardedCounter = .{};
/// `transport_fast_dispatch_serves` / `_demotes`: the READ inline warm-ladder
/// serve vs lane dispatch.
pub var fast_dispatch_serves: counters.ShardedCounter = .{};
pub var fast_dispatch_demotes: counters.ShardedCounter = .{};
/// `transport_dispatch_fallbacks`: the chosen handler lane was at its fiber
/// capacity and the handler ran on the worker's own lane or the rotation
/// (`Group.spawnHandler`).
pub var dispatch_fallbacks: counters.ShardedCounter = .{};
/// `transport_dispatch_refused`: every candidate lane refused the spawn;
/// the request was answered EAGAIN-class (0002 row 10). 0 while a lane has
/// room — a RELEASE answered so is lost (the kernel never re-sends it).
pub var dispatch_refused: counters.ShardedCounter = .{};
/// `transport_handler_dispatches_{own,foreign}` (decision 0003 §AB.3): a
/// handler spawned on the worker's OWN lane (it runs on this thread; its
/// reply is a same-thread commit cell) vs on a handler lane's thread (the
/// data class, and every request on the control arm: one cross-thread
/// handoff each way).
pub var handler_dispatches_own: counters.ShardedCounter = .{};
pub var handler_dispatches_foreign: counters.ShardedCounter = .{};
/// `transport_write_spills`: a held WRITE the worker's own lane had no
/// room for (`Shared.write_own_depth` handlers live) — handed to the CPU's
/// lane, the two-thread arm (counted among the foreign dispatches too).
pub var write_spills: counters.ShardedCounter = .{};
/// `transport_stream_spreads`: a spilled held write of the overlay class
/// dispatched round-robin over the node's lanes (`Shared.stream_lanes`
/// `node`/`node_only`) instead of the queue's CPU lane.
pub var stream_spreads: counters.ShardedCounter = .{};
/// `transport_lane_pumps`: passes that ran the worker's lane.
pub var lane_pumps: counters.ShardedCounter = .{};
/// `transport_park_backstop_ticks`: bounded parks that ticked out
/// (non-zero under traffic = the backstop WORKING).
pub var park_backstop_ticks: counters.ShardedCounter = .{};
/// `transport_park_tick_commit_lost_wakes` (must-stay-0): a backstop tick
/// whose park was OWED a wake — an arm winner's eventfd write had completed
/// and no reaped READ had consumed it, the READ standing (`wakeOwed`, read
/// before the park) — on a `DEFER_TASKRUN` ring, where the standing READ's
/// completion runs inside the worker's own wait: the kernel's wait timed
/// out on a wake it held. The reply that wake announced is the tick's.
pub var park_tick_commit_lost_wakes: counters.Tripwire = .init("transport_park_tick_commit_lost_wakes");
/// `transport_park_tick_late_commits`: messages the pass after a tick
/// pumped with no wake CQE reaped, when the park was owed none — published
/// after the park began (between the post-tick reap and the pump, or a
/// producer descheduled between its push and its write): their wakes are
/// in flight, late, never lost, not a fault.
pub var park_tick_late_commits: counters.ShardedCounter = .{};
/// `transport_park_tick_cqe_lost_wakes` (must-stay-0): a backstop tick
/// whose re-check — the CQ read at the verdict, before any further enter —
/// finds completions no wake announced while the CQ was empty at the park,
/// on a ring whose CQ moves only inside the worker's own enters
/// (`DEFER_TASKRUN`: every completion is posted by the issuer's task work).
/// `io_cqring_wait` answers -ETIME only after it ran the deferred
/// completions past its timer and found the CQ empty (0 otherwise), so a
/// completion there is one the kernel's wait never woke for (`tickLostCqes`).
pub var park_tick_cqe_lost_wakes: counters.Tripwire = .init("transport_park_tick_cqe_lost_wakes");
/// `transport_park_tick_late_cqes`: completions the reap after a backstop
/// tick surfaced beyond the re-check's — queued after the wait's exit check
/// (the worker descheduled between its timed-out enter and its reap, or a
/// completion a hair past the deadline): late, never lost, not a fault.
pub var park_tick_late_cqes: counters.ShardedCounter = .{};
/// `transport_enters`: `io_uring_enter` calls by the workers (the
/// enters-per-op instrument).
pub var enters: counters.ShardedCounter = .{};
/// `transport_passes`: worker passes run.
pub var passes: counters.ShardedCounter = .{};
/// The owed spin's ledger (`owedSpinBudget`; rung-10-workers-per-queue
/// "the write row"). A pass about to park while this ring owes a device
/// completion either spins (`transport_owed_spins`) — and the completion
/// surfaced inside the budget (`_hits`) or the budget lapsed into the park
/// (`_falls`) — or declines (`_skips`: no measurement yet, or the landing
/// predicted past the competitive bound). `transport_owed_spin_ns` is the
/// CPU the spins burned (exact sum). The rule's inputs — `_dev_ns` the
/// push → reap round trip of a completion a spin caught (the device),
/// `_wake_ns` what a slept park added to it (the wake) — are read off the
/// rings at stats time (`Group.spinReading`), never stored per sample.
pub var owed_spins: counters.ShardedCounter = .{};
pub var owed_spin_hits: counters.ShardedCounter = .{};
pub var owed_spin_falls: counters.ShardedCounter = .{};
pub var owed_spin_skips: counters.ShardedCounter = .{};
pub var owed_spin_ns: counters.ShardedCounter = .{};
/// `transport_zc_bridge_splits` / `_pieces`: bridges pushed as more than one
/// SQE (`zc.bridgePieces` under the fd's NOWAIT ceiling) and the SQEs they
/// took; `transport_nowait_ceiling_probes` the fds probed once,
/// `transport_nowait_ceiling_table_full` the fds a full table answered 0.
pub var zc_bridge_splits: counters.ShardedCounter = .{};
pub var zc_bridge_pieces: counters.ShardedCounter = .{};
pub var nowait_ceiling_probes: counters.ShardedCounter = .{};
pub var nowait_ceiling_table_full: counters.ShardedCounter = .{};
/// `transport_held_write_phase_ns`: a HELD write's life on its worker, in
/// three exact-sum phases — `to_store` delivery → its direct store's SQE
/// pushed (the dispatch, the admission, the handler's hop to this ring),
/// `store` the push → the device CQE (the DMA and its queueing), `to_commit`
/// the CQE → the commit pushed (the handler's postlude and its hop back).
/// `delivery → commit` = the three summed; fio's clat less that sum is the
/// kernel's share (pre-delivery queueing, the post-commit completion).
pub var held_write_to_store_ns: counters.ShardedLatencyHistogram = .{};
pub var held_write_store_ns: counters.ShardedLatencyHistogram = .{};
pub var held_write_to_commit_ns: counters.ShardedLatencyHistogram = .{};
/// `transport_residency_replies`: fresh deliveries answered ENOTCONN
/// after the drain.
pub var residency_replies: counters.ShardedCounter = .{};
/// `transport_cq_overflows` (must-stay-0): kernel-dropped CQEs.
pub var cq_overflows: counters.Tripwire = .init("transport_cq_overflows");
/// `transport_cqe_tag_unknown` (must-stay-0): a CQE tag no push of ours
/// produced (decision 0002 ledger Q6: a tripwire, not a REGISTER).
pub var cqe_tag_unknown: counters.Tripwire = .init("transport_cqe_tag_unknown");
/// `transport_delivery_on_leased_ent` (must-stay-0): a delivery landed on
/// an ent whose previous payload lease is still live.
pub var delivery_on_leased: counters.Tripwire = .init("transport_delivery_on_leased_ent");
/// `transport_sq_full` (must-stay-0): the SQ stayed full after a flush.
pub var sq_full: counters.Tripwire = .init("transport_sq_full");
/// `transport_commit_batch_flushes` / `_commits`: COMMIT SQEs per enter;
/// `commits / flushes ≈ 1` under a storm is the regression.
pub var commit_batch_flushes: counters.ShardedCounter = .{};
pub var commit_batch_commits: counters.ShardedCounter = .{};
/// `transport_commit_batch` buckets: exact 1–8, ≤ 16, ≤ 32, > 32 — a
/// "≈ 1" verdict never rides rounding.
pub const commit_batch_labels = [_][]const u8{ "1", "2", "3", "4", "5", "6", "7", "8", "le16", "le32", "gt32" };
pub var commit_batch: [commit_batch_labels.len]std.atomic.Value(u64) = @splat(.init(0));

// ---- the pool and zero-copy families (`transport_pool_*`, `transport_zc_*`) ----

/// `transport_pool_deliveries`: deliveries that named a pool
/// buffer (the header's `offset` with a payload or a reply window).
pub var pool_deliveries: counters.ShardedCounter = .{};
/// `transport_pool_zc_deliveries`: deliveries flagged `FUSE_URING_ENT_ZERO_COPY`
/// — the app's pages in the entry's slot (a zc file's READ or WRITE).
pub var pool_zc_deliveries: counters.ShardedCounter = .{};
/// `transport_pool_offset_breach` (must-stay-0): a delivery's pool offset
/// past the queue's region — a protocol breach; the session shuts down.
pub var pool_offset_breach: counters.Tripwire = .init("transport_pool_offset_breach");
/// `transport_pool_offset_off_boundary` (must-stay-0): a pool offset that is
/// not a `payload_sz` multiple — the kernel split the pool by a
/// `max_payload_sz` the geometry mirror did not predict (counted; the
/// bytes are still the kernel's).
pub var pool_offset_off_boundary: counters.Tripwire = .init("transport_pool_offset_off_boundary");
/// `transport_pool_setup_late_cqes` (must-stay-0): an ADD_QUEUE/ADD_BUFPOOL
/// completion reaching the pass (the kernel answers them inline in
/// `initRing`'s enter).
pub var pool_setup_late_cqes: counters.Tripwire = .init("transport_pool_setup_late_cqes");
/// `transport_pool_queues_added`: queues created by ADD_QUEUE + ADD_BUFPOOL
/// (= `transport_queues` on an armed session).
pub var pool_queues_added: counters.ShardedCounter = .{};
/// `transport_pool_zc_unarmed` (must-stay-0): a delivery flagged zero-copy
/// on a session whose queues were created copying — the request is
/// answered EIO (its pages sit in a slot this session never registered).
pub var pool_zc_unarmed: counters.Tripwire = .init("transport_pool_zc_unarmed");
/// `transport_zc_replies`: paged replies whose body rode the slot
/// (prefilled, direct leg or bridged) — the kernel's folio copy skipped.
pub var zc_replies: counters.ShardedCounter = .{};
/// `transport_zc_serve_bytes`: READ bytes that moved by DMA from a
/// filesystem fd (direct device leg + fd-source leg) — a closure term of the
/// read copy ledger (`zc_serve + bounce ≡ user bytes`).
pub var zc_serve_bytes: counters.ShardedCounter = .{};
/// `transport_zc_bounce_bytes_bridged`: READ bytes bridged from the bounce
/// slab (one daemon pass staged them).
pub var zc_bounce_bytes: counters.ShardedCounter = .{};
/// `transport_zc_bounce_copies`: reply bodies the worker memcpy'd INTO the
/// bounce (the body was not served in place).
pub var zc_bounce_copies: counters.ShardedCounter = .{};
/// `transport_zc_bounce_bytes`: bounce-window bytes the kernel holds pages
/// for (every window's page-rounded high-water since its last trim, summed
/// over the session) — the `transport_zc_bounce` component's gauge. The
/// slab is a LAZILY populated memfd (`Slab`): its reserve is virtual.
pub var zc_bounce_resident_bytes: counters.Gauge = .{};
/// `transport_zc_bounce_trimmed_bytes`: window bytes punched back to the
/// kernel by the idle trim (Yellow/Red ticks).
pub var zc_bounce_trimmed_bytes: counters.ShardedCounter = .{};
/// `transport_zc_fd_body_replies` / `_fallbacks`: replies bridged straight
/// from the filesystem's fd; fd bridges that failed and re-staged through
/// the bounce (≈ 0).
pub var zc_fd_body_replies: counters.ShardedCounter = .{};
pub var zc_fd_body_fallbacks: counters.ShardedCounter = .{};
/// `transport_zc_direct_legs` / `_fallbacks`: direct device legs landed;
/// legs that failed or came short and fell through to the ordinary ladder.
pub var zc_direct_legs: counters.ShardedCounter = .{};
pub var zc_direct_leg_fallbacks: counters.ShardedCounter = .{};
/// `transport_zc_direct_leg_recheck_withdrawn`: a landed leg whose post-DMA
/// recheck failed — the prefilled reply withdrawn, the ladder re-served.
pub var zc_direct_leg_recheck_withdrawn: counters.ShardedCounter = .{};
/// `transport_zc_direct_leg_dma_bytes`: every byte the direct device leg's
/// `READ_FIXED(device fd → slot)` landed, validated or withdrawn — the
/// transport's arm of the device-read ledger (decision 0003 §K; the
/// filesystem's DMAs never see this read). `transport_zc_direct_leg_serve_
/// bytes`: the validated subset the app's pages kept — the user side.
pub var zc_direct_leg_dma_bytes: counters.ShardedCounter = .{};
pub var zc_direct_leg_serve_bytes: counters.ShardedCounter = .{};
/// `transport_write_window_bytes`: WRITE payload bytes delivered from the
/// ring's own window — the pool buffer — the copying session's term of the
/// admission ledger (a zc session's payloads are the extraction and
/// direct-store terms instead).
pub var write_window_bytes: counters.ShardedCounter = .{};
/// `transport_zc_write_directs` / `_bytes` / `_failures`: held WRITE
/// payloads landed by `WRITE_FIXED(slot → device)` — the sole-owner patch
/// and overlay classes with zero daemon passes — and the bridges that came
/// back short. `transport_zc_write_direct_refusals`: a direct store this
/// ring could not push (the SQ full after its flush — the one bound a held
/// store meets: one pend per ent, `sqEntries(width, depth)` SQEs; the
/// handler falls to the extraction vehicle, counted here, never silently).
pub var zc_write_directs: counters.ShardedCounter = .{};
pub var zc_write_direct_bytes: counters.ShardedCounter = .{};
pub var zc_write_direct_failures: counters.ShardedCounter = .{};
pub var zc_write_direct_refusals: counters.ShardedCounter = .{};
/// `transport_zc_fd_source_copies`: a probe's fd-source answer served by
/// the copy arm (a non-zc session, a fused frame).
pub var zc_fd_source_copies: counters.ShardedCounter = .{};
/// `transport_zc_fallbacks` (≈ 0): a bounce bridge failed and the reply
/// degraded to header-only EIO.
pub var zc_fallbacks: counters.ShardedCounter = .{};
/// `transport_zc_bridges`: bridge SQEs pushed; `transport_zc_bridge_pends`:
/// live pends (0 at quiesce).
pub var zc_bridges: counters.ShardedCounter = .{};
pub const zc_bridge_pends = struct {
    var opened: counters.ShardedCounter = .{};
    var closed: counters.ShardedCounter = .{};
    pub fn add(n: u64) void {
        opened.add(n);
    }
    pub fn sub(n: u64) void {
        closed.add(n);
    }
    pub fn load() u64 {
        return opened.load() -| closed.load();
    }
};
/// `transport_zc_bridge_cancels` (must-stay-0): a bridge the ring never
/// completed inside the deadline.
pub var bridge_cancels: counters.Tripwire = .init("transport_zc_bridge_cancels");
/// `transport_zc_bridge_lost` (must-stay-0): a posted completion the
/// transport never reaped (the cancel's -ENOENT with a live pend).
pub var bridge_lost: counters.Tripwire = .init("transport_zc_bridge_lost");
/// `transport_zc_bridge_orphans` (must-stay-0): a live pend with no
/// deadline stamp, re-stamped.
pub var bridge_orphans: counters.Tripwire = .init("transport_zc_bridge_orphans");
/// `transport_zc_bridge_restamps`: cancel CQEs that found the op still
/// running kernel-side (re-stamped, loud).
pub var bridge_restamps: counters.ShardedCounter = .{};
/// `transport_zc_scan_max_age_ms`: the oldest live bridge's age at the last scan.
pub var scan_max_age_ms: counters.Gauge = .{};
fn noteCommitBatch(n: u32) void {
    if (n == 0) return;
    commit_batch_flushes.inc();
    commit_batch_commits.add(n);
    const idx: usize = if (n <= 8) n - 1 else if (n <= 16) 8 else if (n <= 32) 9 else 10;
    _ = commit_batch[idx].fetchAdd(1, .monotonic);
}

// ---------------------------------------------------------------------------
// user_data tags
// ---------------------------------------------------------------------------

/// `setup`: a queue's ADD_QUEUE / ADD_BUFPOOL, reaped synchronously in
/// `initRing` (the kernel answers inline); one reaching the pass is counted
/// and dropped.
pub const OpKind = enum(u8) { register = 1, commit = 2, bridge = 3, cancel = 4, setup = 5 };

pub fn tagOf(kind: OpKind, gent: u32) u64 {
    return (uring128.Tag{ .kind = @backingInt(kind), .a = @intCast(gent), .b = 0, .c = 0 }).pack();
}

pub const DecodedTag = struct { kind: OpKind, gent: u32 };

pub fn decodeTag(ud: u64) ?DecodedTag {
    const t = uring128.Tag.unpack(ud);
    const kind = std.enums.fromInt(OpKind, t.kind) orelse return null;
    if (t.b != 0 or t.c != 0) return null;
    return .{ .kind = kind, .gent = t.a };
}

// ---------------------------------------------------------------------------
// The FUSE uring command (byte-exact; porting spec §1.5–1.6,
// fuse_mainline_pools.md §1)
// ---------------------------------------------------------------------------

fn cmdBytes(req: abi.fuse_uring_cmd_req) [uring128.cmd_len]u8 {
    var cmd: [uring128.cmd_len]u8 = @splat(0);
    cmd[0..@sizeOf(abi.fuse_uring_cmd_req)].* = abi.encode(req);
    return cmd;
}

/// A REGISTER's iovec pair: `iov[0]` the 288 B header,
/// `iov[1]` `{NULL, 0}` — the kernel refuses any payload iovec on a pool
/// queue (`payload->iov_base || payload->iov_len` ⇒ EINVAL). The same bytes
/// as `std.posix.iovec` with a nullable base.
pub const RegIov = extern struct { base: ?[*]u8, len: usize };

comptime {
    assert(@sizeOf(RegIov) == @sizeOf(std.posix.iovec) and @sizeOf([2]RegIov) == 32);
}

/// Every command on a REGISTERED pool queue imports through the pool:
/// `IORING_URING_CMD_FIXED` in `uring_cmd_flags` + `buf_index = POOL_INDEX`
/// (the index ADD_BUFPOOL recorded; a mismatch is the kernel's EINVAL).
fn markPoolFixed(sqe: *uring128.Sqe128) void {
    sqe.rw_flags = abi.IORING_URING_CMD_FIXED;
    sqe.buf_index = Pool.POOL_INDEX;
}

/// ADD_QUEUE (opcode 3): create `qid`, zero-copy iff `zero_copy` (CAP_SYS_ADMIN).
pub fn prepAddQueue(sqe: *uring128.Sqe128, qid: u16, zero_copy: bool) void {
    const cmd = cmdBytes(abi.fuse_uring_cmd_req.addQueue(qid, zero_copy));
    uring128.prepUringCmd(sqe, .{ .fixed = 0 }, abi.FUSE_IO_URING_CMD_ADD_QUEUE, &cmd);
    sqe.user_data = tagOf(.setup, 0);
}

/// ADD_BUFPOOL (opcode 4): hand `qid` its pool region, REGISTERED (the
/// FIXED flag + the pool's index on this ring).
pub fn prepAddBufpool(sqe: *uring128.Sqe128, qid: u16, region: []const u8) void {
    const cmd = cmdBytes(abi.fuse_uring_cmd_req.addBufpool(qid, @intFromPtr(region.ptr), @intCast(region.len)));
    uring128.prepUringCmd(sqe, .{ .fixed = 0 }, abi.FUSE_IO_URING_CMD_ADD_BUFPOOL, &cmd);
    markPoolFixed(sqe);
    sqe.user_data = tagOf(.setup, 1);
}

/// A REGISTER: the header iovec pair, the FIXED pool index,
/// `ent_zero_copy_buf_index` = the entry's zc slot (0 on a queue created
/// without zero-copy — the kernel refuses a non-zero index there).
pub fn prepRegister(sqe: *uring128.Sqe128, qid: u16, iovs: *const [2]RegIov, zc_slot: u16, gent: u32) void {
    const cmd = cmdBytes(abi.fuse_uring_cmd_req.register(qid, zc_slot));
    uring128.prepUringCmd(sqe, .{ .fixed = 0 }, abi.FUSE_IO_URING_CMD_REGISTER, &cmd);
    sqe.addr = @intFromPtr(iovs);
    sqe.len = abi.REGISTER_IOVEC_COUNT;
    markPoolFixed(sqe);
    sqe.user_data = tagOf(.register, gent);
}

/// COMMIT_AND_FETCH: the FIXED pool index on every commit (the kernel
/// imports the reply payload through it).
pub fn prepCommit(sqe: *uring128.Sqe128, qid: u16, commit_id: u64, gent: u32) void {
    const cmd = cmdBytes(abi.fuse_uring_cmd_req.commit(qid, commit_id));
    uring128.prepUringCmd(sqe, .{ .fixed = 0 }, abi.FUSE_IO_URING_CMD_COMMIT_AND_FETCH, &cmd);
    markPoolFixed(sqe);
    sqe.user_data = tagOf(.commit, gent);
}

/// The pool → fd store (`WRITE_FIXED(pool @ addr → fd @ off)`): a pooled
/// hold's direct device write. `addr` is the USER address inside the
/// registered pool (a user buffer, unlike the zc slot's byte offset).
pub fn prepPoolStore(sqe: *uring128.Sqe128, fd: linux.fd_t, off: u64, len: u32, addr: u64, gent: u32) void {
    uring128.prepWriteFixed(sqe, .{ .raw = fd }, Pool.POOL_INDEX, off, len, addr);
    sqe.user_data = tagOf(.bridge, gent);
}

/// The zero-copy slot of ring-local entry `ent_idx` in this ring's
/// fixed-buffer table: `1 + ent_idx` (the pool sits at 0).
pub fn zcSlotOf(ent_idx: u16) u16 {
    return Pool.POOL_INDEX + 1 + ent_idx;
}

/// The sparse fixed-buffer table a ring registers: the pool slot plus one
/// zc slot per entry on a zero-copy queue.
pub fn tableSlots(zero_copy: bool, depth: u32) u32 {
    return 1 + (if (zero_copy) depth else 0);
}

/// The fd→slot bridge (`READ_FIXED(fd @ off → slot ent_idx @ slot_off)`;
/// `slot_off` is the byte offset into the kernel-registered zc slot — 0 for
/// a whole bridge, a piece's start otherwise).
pub fn prepBridgeFetch(sqe: *uring128.Sqe128, fd: linux.fd_t, off: u64, len: u32, ent_idx: u16, gent: u32, slot_off: u64) void {
    uring128.prepReadFixed(sqe, .{ .raw = fd }, ent_idx, off, len, slot_off);
    sqe.user_data = tagOf(.bridge, gent);
}

/// The slot→fd bridge (`WRITE_FIXED(slot ent_idx @ slot_off → fd @ off)`):
/// extraction into the bounce, or rung 4's direct store into a device.
pub fn prepBridgeStore(sqe: *uring128.Sqe128, fd: linux.fd_t, off: u64, len: u32, ent_idx: u16, gent: u32, slot_off: u64) void {
    uring128.prepWriteFixed(sqe, .{ .raw = fd }, ent_idx, off, len, slot_off);
    sqe.user_data = tagOf(.bridge, gent);
}

/// The NOWAIT ceilings of the fds this worker bridges to (`zc.nowaitCeiling`),
/// probed ONCE per fd from the queue's sysfs facts — a block device's
/// `max_sectors_kb` and `max_segments`; a regular file, a pipe or an
/// unreadable queue has none (0). Worker-owned, no lock; the table is the
/// data devices plus the bounce memfds a worker meets (a session's fds).
pub const NowaitCeilings = struct {
    /// Enough for the data volumes (`router.MAX_VOLUMES`-class) and the
    /// member queues' bounce fds; a full table answers 0 (counted).
    const capacity = 16;
    fds: [capacity]linux.fd_t = @splat(-1),
    ceilings: [capacity]u32 = @splat(0),
    len: u8 = 0,
    /// A test's pin: a non-null value answers every fd (the pieces path
    /// over a memfd stand-in).
    force: ?u32 = null,

    pub fn of(self: *NowaitCeilings, fd: linux.fd_t, page: u64) u32 {
        if (self.force) |c| return c;
        for (self.fds[0..self.len], self.ceilings[0..self.len]) |f, c| if (f == fd) return c;
        const c = probe(fd, page);
        if (self.len == capacity) {
            nowait_ceiling_table_full.inc();
            return 0;
        }
        self.fds[self.len] = fd;
        self.ceilings[self.len] = c;
        self.len += 1;
        nowait_ceiling_probes.inc();
        return c;
    }

    fn probe(fd: linux.fd_t, page: u64) u32 {
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st)) != .SUCCESS) return 0;
        if (!linux.S.ISBLK(st.mode)) return 0;
        var text: [32]u8 = undefined;
        var pbuf: [96]u8 = undefined;
        // A partition has no queue of its own: `../queue` is its disk's.
        inline for (.{ "/sys/dev/block/{d}:{d}/queue/", "/sys/dev/block/{d}:{d}/../queue/" }) |dir| {
            const sectors_path = std.mem.printSentinel(&pbuf, dir ++ "max_sectors_kb", .{ st.rdev_major, st.rdev_minor }, 0) catch return 0;
            if (readSysfs(sectors_path, &text)) |sectors| {
                const segments_path = std.mem.printSentinel(&pbuf, dir ++ "max_segments", .{ st.rdev_major, st.rdev_minor }, 0) catch return 0;
                return zc.nowaitCeiling(sectors, readSysfs(segments_path, &text), page);
            }
        }
        return 0;
    }

    /// One-time configuration read at the first bridge to an fd (never on
    /// the I/O path proper: the answer is cached for the worker's life).
    fn readSysfs(path: [:0]const u8, buf: []u8) ?u64 {
        const fd_raw = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(fd_raw) != .SUCCESS) return null;
        const fd: linux.fd_t = @intCast(fd_raw);
        defer _ = linux.close(fd);
        const n = linux.read(fd, buf.ptr, buf.len);
        if (linux.errno(n) != .SUCCESS) return null;
        return zc.parseSysfsUnsigned(buf[0..n]);
    }
};

// ---------------------------------------------------------------------------
// Shared session-level state every group reads.
// ---------------------------------------------------------------------------

pub const BarrierOutcome = enum(u8) { armed, failed };

/// The session's bounce SLAB (zero-copy): ONE VA span of every queue's ent
/// windows (`(qid × depth + ent) × stride`), each queue's `depth` windows a
/// MAP_SHARED memfd of its own mapped in place — two faces of one memory: a
/// VA for CPU serves and leases, the queue's fd (window at `ent × stride`)
/// for the ring's `READ_FIXED`/`WRITE_FIXED`. One memfd PER QUEUE: an
/// extraction is a shmem write under the file's i_rwsem, and one file for
/// every queue had every ring's io-wq waiting on it (68 % of io-wq time on
/// 1M seq write ×4, rung-10-perf-baseline); a ring's writes to one file are
/// already one hashed io-wq chain. LAZILY populated: a window costs pages
/// only once a body is staged through it (rung 9 measured the populated
/// slab at 288 MiB resident on an idle mount), and an idle window's pages
/// return under the idle-trim law (`punch`: a hole in the memfd, the
/// window reads zeros until the next stage). A non-sheddable budget
/// component over the resident bytes (`zc_bounce_resident_bytes`).
pub const Slab = struct {
    gpa: std.mem.Allocator,
    fds: []linux.fd_t,
    base: []align(4096) u8,
    stride: usize,
    depth: u32,

    pub fn init(gpa: std.mem.Allocator, nqueues: u32, depth: u32, payload_sz: u32) error{SlabFailed}!Slab {
        const stride: usize = @intCast(derive.alignUp(payload_sz, ARENA_ALIGN));
        const qspan: usize = stride * depth;
        const span: usize = qspan * nqueues;
        const fds = gpa.alloc(linux.fd_t, nqueues) catch {
            log.err("transport: no memory for the zc bounce slab's {d} queue fds", .{nqueues});
            return error.SlabFailed;
        };
        errdefer gpa.free(fds);
        const res = linux.mmap(null, span, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true, .NORESERVE = true }, -1, 0);
        if (linux.errno(res) != .SUCCESS) {
            log.err("transport: reserving the {d}-byte zc bounce slab failed ({t})", .{ span, linux.errno(res) });
            return error.SlabFailed;
        }
        const ptr: [*]align(4096) u8 = @ptrFromInt(res); // mmap answers page-aligned, and pages are ≥ 4 KiB
        errdefer _ = linux.munmap(ptr, span);
        var made: usize = 0;
        errdefer for (fds[0..made]) |fd| {
            _ = linux.close(fd);
        };
        for (fds, 0..) |*fd, q| {
            const rc = linux.memfd_create("sqz-fuse-zc-bounce", linux.MFD.CLOEXEC);
            if (linux.errno(rc) != .SUCCESS) {
                log.err("transport: memfd_create for the zc bounce slab failed ({t})", .{linux.errno(rc)});
                return error.SlabFailed;
            }
            fd.* = @intCast(rc);
            made += 1;
            if (linux.errno(linux.ftruncate(fd.*, @intCast(qspan))) != .SUCCESS) {
                log.err("transport: ftruncate({d}) of the zc bounce slab failed", .{qspan});
                return error.SlabFailed;
            }
            const map = linux.mmap(ptr + q * qspan, qspan, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .FIXED = true }, fd.*, 0);
            if (linux.errno(map) != .SUCCESS) {
                log.err("transport: mmap of the {d}-byte zc bounce window set failed ({t})", .{ qspan, linux.errno(map) });
                return error.SlabFailed;
            }
        }
        return .{ .gpa = gpa, .fds = fds, .base = ptr[0..span], .stride = stride, .depth = depth };
    }

    pub fn deinit(self: *Slab) void {
        _ = linux.munmap(self.base.ptr, self.base.len);
        for (self.fds) |fd| _ = linux.close(fd);
        self.gpa.free(self.fds);
        self.* = undefined;
    }

    pub fn offsetOf(self: *const Slab, qid: u16, ent_idx: u16) u64 {
        return (@as(u64, qid) * self.depth + ent_idx) * self.stride;
    }

    /// The fd face of a queue's windows.
    pub fn fdOf(self: *const Slab, qid: u16) linux.fd_t {
        return self.fds[qid];
    }

    /// An ent's window offset in its queue's fd face.
    pub fn fdOffsetOf(self: *const Slab, ent_idx: u16) u64 {
        return @as(u64, ent_idx) * self.stride;
    }

    pub fn window(self: *Slab, qid: u16, ent_idx: u16, len: usize) []u8 {
        return self.base[@intCast(self.offsetOf(qid, ent_idx))..][0..len];
    }

    pub fn bytes(self: *const Slab) u64 {
        return self.base.len;
    }

    /// Return one window's pages (`FALLOC_FL_PUNCH_HOLE | KEEP_SIZE`: the
    /// offsets stay, the shmem pages go). True when the kernel took it.
    pub fn punch(self: *Slab, qid: u16, ent_idx: u16) bool {
        const mode = linux.FALLOC.FL_PUNCH_HOLE | linux.FALLOC.FL_KEEP_SIZE;
        return linux.errno(linux.fallocate(self.fdOf(qid), mode, @intCast(self.fdOffsetOf(ent_idx)), @intCast(self.stride))) == .SUCCESS;
    }
};

/// The 288 B ent headers, back to back, page-granular: what the two
/// REGISTER iovecs point at (`iov[0]`); the kernel writes the request's
/// `fuse_in_header ‖ op_in ‖ ent_in_out` there at delivery and reads the
/// reply's there at commit.
pub const Headers = struct {
    span: []align(std.heap.page_size_min) u8,
    depth: u32,

    pub fn init(depth: u32, page: usize) error{HeadersMapFailed}!Headers {
        const len: usize = @intCast(derive.alignUp(@as(u64, depth) * HEADER_STRIDE, page));
        const rc = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(rc) != .SUCCESS) {
            log.err("transport: mmap of the {d}-byte headers region failed ({t})", .{ len, linux.errno(rc) });
            return error.HeadersMapFailed;
        }
        const ptr: [*]align(std.heap.page_size_min) u8 = @ptrFromInt(rc);
        return .{ .span = ptr[0..len], .depth = depth };
    }

    pub fn deinit(self: *Headers) void {
        _ = linux.munmap(self.span.ptr, self.span.len);
        self.* = undefined;
    }

    pub fn at(self: *Headers, ent: u32) *abi.fuse_uring_req_header {
        assert(ent < self.depth);
        return @ptrCast(@alignCast(self.span.ptr + @as(usize, ent) * HEADER_STRIDE));
    }
};

/// The payload pool (charter §4 amended 2026-10-21;
/// `docs/porting/fuse_mainline_pools.md` §3): ONE anonymous mapping for
/// every queue, `depth × payload_sz` per queue at `qid × queue_span`,
/// page-aligned, THP-hinted. A queue's span is handed to the kernel ONCE
/// (`ADD_BUFPOOL` by the queue's first ring; the kernel splits it into
/// `len / max_payload_sz` buffers — `payload_sz` is that mirror, so a
/// buffer is `payload_sz` at `k × payload_sz`) and registered as fixed
/// buffer `POOL_INDEX` on EVERY ring of the queue, so a request's `offset`
/// (the header word the kernel writes per delivery) names the same bytes
/// whichever ring delivers it and every REGISTER/COMMIT carries the one
/// index the kernel recorded. `depth` buffers per queue = one per entry
/// across the queue's rings, so the kernel never parks a fetch for want of
/// a buffer. Session-owned: it outlives every group (a handler may read a
/// request's payload after its worker exited).
/// Pinned once by the registration (the kernel GUPs it), never per request:
/// the memory the arena gauge accounts.
pub const Pool = struct {
    span: []align(ARENA_ALIGN) u8,
    nqueues: u32,
    depth: u32,
    buf_size: u32,

    /// The pool's fixed-buffer index on every ring of its queue; the zc
    /// slots follow at `1 + ent`.
    pub const POOL_INDEX: u16 = 0;

    pub fn init(nqueues: u32, depth: u32, payload_sz: u32) error{PoolMapFailed}!Pool {
        const qspan: usize = @as(usize, payload_sz) * depth;
        const span: usize = qspan * nqueues;
        // Born zeroed, page-aligned (payload_sz is a page multiple by the
        // plan: `payloadFor` rounds through `pages_for × page`).
        const rc = linux.mmap(null, span, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(rc) != .SUCCESS) {
            log.err("transport: mmap of the {d}-byte mainline payload pool failed ({t})", .{ span, linux.errno(rc) });
            return error.PoolMapFailed;
        }
        const base: [*]align(ARENA_ALIGN) u8 = @ptrFromInt(rc);
        _ = linux.madvise(base, span, linux.MADV.HUGEPAGE);
        return .{ .span = base[0..span], .nqueues = nqueues, .depth = depth, .buf_size = payload_sz };
    }

    pub fn deinit(self: *Pool) void {
        _ = linux.munmap(self.span.ptr, self.span.len);
        self.* = undefined;
    }

    pub fn queueSpan(self: *const Pool) usize {
        return @as(usize, self.buf_size) * self.depth;
    }

    /// The queue's region: what ADD_BUFPOOL names and every ring registers.
    pub fn queueRegion(self: *Pool, qid: u16) []align(ARENA_ALIGN) u8 {
        const qspan = self.queueSpan();
        return @alignCast(self.span[@as(usize, qid) * qspan ..][0..qspan]);
    }

    /// The delivered request's `payload_len`-byte window at `offset` within
    /// the queue's region, null when it would run past the region (the
    /// breach the worker shuts down on).
    pub fn window(self: *Pool, qid: u16, offset: u32, payload_len: usize) ?[]u8 {
        const region = self.queueRegion(qid);
        if (@as(usize, offset) + payload_len > region.len) return null;
        return region[offset..][0..payload_len];
    }

    /// Whether `offset` sits on a buffer boundary (the kernel's split by
    /// `max_payload_sz`, which `payload_sz` mirrors).
    pub fn onBoundary(self: *const Pool, offset: u32) bool {
        return offset % self.buf_size == 0;
    }

    pub fn bytes(self: *const Pool) u64 {
        return self.span.len;
    }
};

/// `SQUEEZEFS_TEST_READ_ZERO_FILL`'s arms (the registry row's spellings).
pub const ReadZeroFill = enum { off, prefilled, bounce };

pub const Shared = struct {
    fuse_fd: linux.fd_t,
    plan: geometry.Plan,
    fs: fsv.Filesystem,
    exec: *SqzIo,
    handler_group: *Io.Group,
    /// The session's reply face (handles point at it).
    tx: *const fsv.Tx,
    nqueues: u32,
    /// qid == CPU id (the kernel's possible-CPU count): home the handler on it.
    qid_is_cpu: bool,
    /// `SQUEEZEFS_FUSE_SQPOLL`: the kernel submission poller (A/B lever).
    sqpoll: bool,
    /// The topology for lane homing (null node when unknown).
    node_of: *const fn (ctx: ?*const anyopaque, cpu: u32) ?u32,
    node_ctx: ?*const anyopaque,
    /// The slots take the app's pages: the pool's queues are created
    /// zero-copy (`probes.zcVerdict`).
    zc_armed: bool = false,
    /// The session's pool (`Pool`), and per queue whether its first ring
    /// already issued ADD_QUEUE + ADD_BUFPOOL (the session starts
    /// the groups in order, so a queue's later rings read it set; a clear
    /// flag there is a bring-up bug, failed loud rather than met as the
    /// kernel's EINVAL).
    pool: ?*Pool = null,
    pool_added: []std.atomic.Value(bool) = &.{},
    page: usize = 4096,
    /// The volume's block size: the W1 shape's `block/8` cap.
    block_size: u64 = 4 * derive.MiB,
    /// The executor's `Io`: the handlers' bridge cells park through it.
    io: Io,
    slab: ?*Slab = null,
    /// The bridge deadline (the constant, or the test seam's).
    bridge_deadline_ns: u64 = zc.BRIDGE_DEADLINE_NS,
    /// The session's liveness: flipped once by `shutdown`; every worker
    /// drains when it reads false.
    active: std.atomic.Value(bool) = .init(true),
    /// The teardown detached the mountpoint lazily with a holder still on
    /// it (the session's race-case exit): no umount straggler can arrive and
    /// no holder will end the connection, so the residency has nothing to
    /// wait for (the connection ends at the process's exit).
    detached: std.atomic.Value(bool) = .init(false),
    /// The arm barrier: member rings (one per queue per ring) whose
    /// REGISTERs were all PUSHED; complete at `nqueues × rings_per_queue`.
    queues_registered: std.atomic.Value(u32) = .init(0),
    /// Rings (groups, workers) registered on each queue (`geometry.RINGS_PER_QUEUE_DERIVED` or the lever).
    rings_per_queue: u32 = 1,
    /// Completed by the worker that pushes the last queue's REGISTERs, or by
    /// a failing worker.
    barrier: completion.Completion(BarrierOutcome) = .{},
    /// `SQUEEZEFS_TEST_FUSE_REGISTER_REFUSE`: the next N REGISTER pushes are
    /// answered as refused without reaching the kernel.
    register_refuse_remaining: std.atomic.Value(u32) = .init(0),
    /// `SQUEEZEFS_TEST_READ_ZERO_FILL`: the boundary ruler — every READ is
    /// answered at its delivery with no filesystem (`serveZeroFill`).
    test_read_zero_fill: ReadZeroFill = .off,
    /// `SQUEEZEFS_TEST_ZC_BRIDGE_STALL`: the next N reply bridges read a
    /// pipe with no writer (`stall_pipe[0]`) and never complete.
    bridge_stall_remaining: std.atomic.Value(u32) = .init(0),
    stall_pipe: [2]linux.fd_t = .{ -1, -1 },
    /// `SQUEEZEFS_TEST_ZC_BRIDGE_CEILING`: every bridge fd's NOWAIT ceiling
    /// (0 = probe the fd's queue).
    test_bridge_ceiling: u32 = 0,
    /// Test seam (in-process; the late-completion pin): the next N backstop
    /// ticks hold their worker in an unbounded park before the reap.
    tick_await_cqe_remaining: std.atomic.Value(u32) = .init(0),
    /// Test seam (in-process; the late-publication pin): the pass after the
    /// next N backstop ticks holds before its pump until a reply is
    /// published — after the post-tick reap, before the pump.
    tick_await_publish_remaining: std.atomic.Value(u32) = .init(0),
    /// Error logs each worker thread expects in a test (`log.testing`).
    test_error_logs: usize = 0,
    /// `SQUEEZEFS_FUSE_HANDLERS_ON_WORKER` (decision 0003 §AB.3): each
    /// worker DRIVES a lane of its own and every handler it dispatches runs
    /// on it — on this thread.
    handlers_on_worker: bool = false,
    /// `SQUEEZEFS_FUSE_OWED_SPIN`: a pass with nothing in hand and a device
    /// completion owed spins for it by `owedSpinBudget` (0 = the control
    /// arm: park per CQE).
    owed_spin: bool = true,
    /// `SQUEEZEFS_FUSE_WRITE_OWN_DEPTH`: a held WRITE takes the worker's own
    /// lane while fewer handlers than this are live there, else the CPU's
    /// lane (0 = unbounded — the default since rung-10-write-iops wave 2,
    /// with three rings per queue: the own handler fills a half-loaded
    /// worker's gaps where the spilled arm left it spinning and parking per
    /// CQE; the knee of 8 was the one- and two-ring measurement,
    /// rung-10-write-lane). The session reads the row.
    write_own_depth: u32 = 0,
    /// `SQUEEZEFS_FUSE_STREAM_LANES`: where a held write of the overlay
    /// class (`> block/8`, the streaming write) runs when it leaves this
    /// thread — `cpu`: the queue's CPU lane like every data-class request
    /// (the shipped arm); `node`: round-robin over the node's handler
    /// lanes; `node_only`: the same, and never the worker's own lane; `own`:
    /// always the worker's own lane, past the own-depth share — the shipped
    /// arm (rung-10-seq-parity wave 2: 1.018× on 1M seq write ×4 at −3 %
    /// daemon cores; the handler is ≈ 16 µs with the read view, a spill two
    /// wakes each way). `node` and `node_only` shortened no round — the
    /// device phase stood at ≈ 490 µs with the worker freed of handler work,
    /// and the hops cost 0.3–1.4 cores. The session reads the row; a bare
    /// `Shared`'s `cpu` is the tests'.
    stream_lanes: StreamLanes = .cpu,
    /// A FLUSH is probed here first, and what the probe leaves is the data
    /// class: a no-open session's carries the close's drain (decision 0003
    /// §AF), a lock-serving one's lands before it releases (0005 §6).
    flush_probed: bool = false,
    /// The executor's budget the driven lane's fiber reserve derives from.
    budget_bytes: u64 = 0,

    pub const StreamLanes = enum(u8) { cpu, node, node_only, own };

    pub fn nodeOf(self: *const Shared, qid: u16) ?u16 {
        const n = self.node_of(self.node_ctx, qid) orelse return null;
        return @intCast(n);
    }

    /// Idempotent: the first caller flips it.
    pub fn shutdown(self: *Shared) bool {
        return self.active.swap(false, .acq_rel);
    }

    pub fn isActive(self: *const Shared) bool {
        return self.active.load(.acquire);
    }

    /// The slots take the app's pages.
    pub fn zeroCopy(self: *const Shared) bool {
        return self.zc_armed;
    }
};

pub const Member = struct {
    qid: u16,
    slots: slot.SlotTable,
    /// Per ent: a commit cell is parked behind a live lease.
    parked: []bool,
    /// REGISTER pushes still owed before this queue counts for the barrier.
    initial_pending: u32,
    counted: bool = false,
};

/// One in-flight bridge per ent (an ent serves one request between two
/// commits); the pass resolves it at its CQE.
const Pend = struct {
    kind: Kind,
    /// The bridge's DMA length.
    len: u32,
    /// Pieces still owing a CQE (`zc.bridgePieces`): the pend resolves on
    /// the last one, with `moved` bytes or the first failure.
    pieces_left: u8 = 1,
    moved: u32 = 0,
    failed: i32 = 0,
    /// The reply's payload length when it differs from `len` (a short
    /// paged READ bridges its zero-completed pages: `len` ≥ `reply_len`);
    /// 0 = `len`.
    reply_len: u32 = 0,
    /// The filesystem's completion hook (the direct leg's post-DMA recheck,
    /// an fd-source serve's pin release), run at the CQE.
    hook: ?fsv.CompletionHook = null,
    /// Postlude of a worker-inline W1 direct WRITE (`.direct_write`).
    write_finish: ?fsv.DirectWriteFinish = null,

    fn replyLen(self: Pend) u32 {
        return if (self.reply_len != 0) self.reply_len else self.len;
    }

    const Kind = enum(u8) {
        /// `READ_FIXED(slab @ bounce_off → slot)`; the commit cell is parked.
        reply_bounce,
        /// `READ_FIXED(fs fd @ off → slot)`; the cell is parked; short ⇒ restage.
        reply_fd,
        /// `READ_FIXED(device fd → slot)` at delivery; short ⇒ the lane serves.
        direct_leg,
        /// `WRITE_FIXED(slot → slab)` at delivery; the WRITE dispatches at the CQE.
        write_extract,
        /// `WRITE_FIXED(slot → slab)` on a handler's `extract`; the cell answers.
        lazy_extract,
        /// `WRITE_FIXED(slot → device fd @ off)` on a handler's `storeHeld`:
        /// the sole-owner patch class lands straight from the app's pages;
        /// the store cell answers.
        direct_store,
        /// `WRITE_FIXED(slot|pool → device fd @ off)` inline on the worker
        /// thread at delivery (zero fiber spawn); commits `fuse_write_out` at CQE.
        direct_write,
    };
};

/// Where a bridge-parked reply's message lives: a handler's commit cell, or
/// the worker's own `local_msgs` entry (a probe-served READ never took a
/// cell).
const ParkedReply = enum(u8) { none, cell, local };

/// A handler's lazy-extraction request cell (per gent): the handler fiber
/// parks on `event`, the worker completes `res` at the bridge CQE.
const ExtractCell = struct {
    event: Io.Event = .unset,
    res: i32 = 0,
    /// Memoized for the current request: a second `extract` pays no bridge.
    done_len: u32 = 0,
};

/// A handler's direct-store request cell (per gent): the destination the
/// handler named, the fiber's park, the worker's verdict at the CQE.
const StoreCell = struct {
    event: Io.Event = .unset,
    res: i32 = 0,
    fd: linux.fd_t = -1,
    off: u64 = 0,
    len: u32 = 0,
    /// When the store's CQE landed (0 = none pending): the commit that
    /// follows closes the `to_commit` phase and clears it.
    done_ns: u64 = 0,
};

pub const Group = struct {
    gpa: std.mem.Allocator,
    shared: *Shared,
    index: u16,
    /// The queue this ring serves (one member: the pool's index serves one
    /// queue per ring).
    members: []Member,
    /// This ring's entries per member queue (its share of `Plan.entries`).
    depth: u32,
    /// The queue-level slot index of this ring's ent 0 (`geometry.RingShare`):
    /// the session addresses a slot by `(qid, ring_base + ent)`; the kernel's
    /// `buf_index`, the slot table and `gent` stay ring-local.
    ring_base: u16,
    payload_len: usize,
    stride: usize,
    headers: Headers,
    /// Per gent, the REGISTER's iovec pair: header + `{NULL, 0}`.
    iovs: [][2]RegIov,
    cells: commit_queue.Queue,
    /// The group's ring: built ON the worker thread (`SINGLE_ISSUER`).
    ring: uring128.ParkedRing128 = undefined,
    ring_rung: usize = 0,
    /// Per gent: the in-flight bridge, its deadline stamp, the reply parked
    /// behind it (a handler's cell or the worker's own message), the held
    /// WRITE's length, the fused frame, the extraction cell.
    pends: []?Pend,
    deadlines: zc.Deadlines,
    bridge_parked: []ParkedReply,
    local_msgs: []commit_queue.Msg,
    /// The fixed-size body a `probe_meta` reply is encoded into (copied
    /// into the slot by `commitReady` before the next delivery).
    meta_out: codec.OutBuf = undefined,
    held_len: []u32,
    /// Per gent: the held WRITE sits in the POOL buffer (copied by the
    /// kernel), so its direct store reads the pool at `POOL_INDEX`
    /// by user address, not the zc slot by offset.
    held_pool: []bool,
    /// Per gent: the bounce window's page-rounded high-water since its
    /// last punch (0 = no pages), and the budget tick the ent last went
    /// idle (committed) — the idle-trim law's inputs.
    bounce_populated: []u32,
    bounce_idle_tick: []u64,
    /// The sampler's trim request: `min_idle_ticks + 1` (0 = none); the
    /// pass consumes it (`trimIdleWindows`).
    bounce_trim_request: std.atomic.Value(u64) = .init(0),
    extract_cells: []ExtractCell,
    store_cells: []StoreCell,
    /// Per gent: the hook a probe's fd-source serve attached for the bridge
    /// `commitReadyZc` pushes.
    hooks: []?fsv.CompletionHook,
    /// Handler → worker inboxes: lazy extractions and direct stores (gents).
    extract_inbox: mpmc.BoundedMpmc(u32),
    store_inbox: mpmc.BoundedMpmc(u32),
    last_scan_ns: u64 = 0,
    /// The NOWAIT ceilings of the fds this worker bridged to (worker thread only).
    ceilings: NowaitCeilings = .{},
    affinity: ?placement.CpuSet,
    thread: ?std.Thread = null,
    /// `Started`: 0 starting, 1 armed, else the typed failure.
    started: futex.Word = .init(0),
    /// 1 once the drain flushed its synthesized commits (the session's
    /// `umount2` waits for it so no blocked caller still holds the mount).
    drained: futex.Word = .init(0),
    /// This worker's share of `transport_handler_dispatches_{own,foreign}`
    /// (its thread writes them): the per-session view, which no other
    /// session in the process moves.
    dispatches_own: std.atomic.Value(u64) = .init(0),
    dispatches_foreign: std.atomic.Value(u64) = .init(0),
    name_buf: thread_name.CommBuf = undefined,
    // ---- pass state (worker thread only) ----
    wake_cqe_seen: bool = false,
    tick_rescue_pending: bool = false,
    /// The tick classed its park's owed wake lost (the next pass's pump
    /// counts nothing late).
    tick_commit_lost: bool = false,
    /// The tick's re-check classed this many CQEs lost (the reap after the
    /// tick counts only the rest late).
    tick_lost_cqes: u32 = 0,
    commits_pushed: u32 = 0,
    cq_overflow_seen: u32 = 0,
    /// The DRIVEN handler lane (decision 0003 §AB.3; null on the control
    /// arm): owned here, attached on this thread, pumped by the pass; its
    /// wake eventfd is read by a standing READ on THIS ring.
    lane: ?*exec.Lane = null,
    lane_wake_buf: u64 = 0,
    /// The standing READ of the lane's wake eventfd stands (worker thread
    /// writes; the watchdog's worker census reads).
    lane_wake_armed: std.atomic.Value(bool) = .init(false),
    /// The worker's FUSE side ended (drained, resident, quiesced): the
    /// session's `close` waits for this word; the thread itself keeps
    /// running its lane until every handler on it has finished.
    transport_done: futex.Word = .init(0),
    /// The worker thread's id (the tests' thread-boundary probe).
    tid: std.atomic.Value(std.Thread.Id) = .init(0),
    /// `wakeSelf` elided a wake on this thread since the last park check.
    self_kick: bool = false,
    /// The owed spin's two predictors (push → reap of this ring's device
    /// bridges): sampled at a bridge CQE a spin caught (`dev_awake`: the
    /// device alone) or one reaped after the pass PARKED for it
    /// (`dev_slept`: the device plus the park's wake). Their difference is
    /// the wake the spin saves; `reap_origin` names which the next reap
    /// feeds.
    dev_awake: rtt.RttEstimator = .{},
    dev_slept: rtt.RttEstimator = .{},
    reap_origin: ReapOrigin = .busy,
    disconnected: bool = false,
    protocol_rejected: bool = false,

    pub const InitError = std.mem.Allocator.Error || error{HeadersMapFailed};
    /// `PoolRefused`: the kernel refused ADD_QUEUE or ADD_BUFPOOL after the
    /// bufpool probe read present (the post-probe refusal).
    pub const StartError = error{ ThreadSpawnFailed, RingSetupFailed, PoolRefused };
    const RingError = error{ RingSetupFailed, PoolRefused };
    /// The `started` word: the worker thread stores it once, `start` reads it.
    const Started = enum(u32) {
        starting = 0,
        armed = 1,
        ring_failed = 2,
        pool_refused = 3,

        fn ofRingError(e: RingError) Started {
            return switch (e) {
                error.PoolRefused => .pool_refused,
                error.RingSetupFailed => .ring_failed,
            };
        }

        fn toStartError(self: Started) StartError {
            return switch (self) {
                .pool_refused => error.PoolRefused,
                else => error.RingSetupFailed,
            };
        }
    };

    /// Allocate the group's tables and buffers (startup; nothing per op).
    pub fn init(gpa: std.mem.Allocator, shared: *Shared, index: u16, qids: []const u16, share: geometry.RingShare, affinity: ?placement.CpuSet) InitError!*Group {
        const depth = share.depth;
        const gents: usize = @as(usize, qids.len) * depth;
        const payload_len: usize = shared.plan.payload_sz;
        const stride: usize = @intCast(derive.alignUp(payload_len, ARENA_ALIGN));
        // One queue per ring: the pool's fixed index serves one queue.
        assert(qids.len == 1);
        assert(share.base + depth <= shared.plan.entries());
        assert(shared.pool != null);

        const self = try gpa.create(Group);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .shared = shared,
            .index = index,
            .members = &.{},
            .depth = depth,
            .ring_base = share.base,
            .payload_len = payload_len,
            .stride = stride,
            .headers = undefined,
            .iovs = &.{},
            .cells = undefined,
            .pends = &.{},
            .deadlines = undefined,
            .bridge_parked = &.{},
            .local_msgs = &.{},
            .held_len = &.{},
            .held_pool = &.{},
            .bounce_populated = &.{},
            .bounce_idle_tick = &.{},
            .extract_cells = &.{},
            .store_cells = &.{},
            .hooks = &.{},
            .extract_inbox = undefined,
            .store_inbox = undefined,
            .affinity = affinity,
        };
        const members = try gpa.alloc(Member, qids.len);
        errdefer gpa.free(members);
        var built: usize = 0;
        errdefer for (members[0..built]) |*m| {
            m.slots.deinit(gpa);
            gpa.free(m.parked);
        };
        for (qids, 0..) |qid, i| {
            const parked = try gpa.alloc(bool, depth);
            errdefer gpa.free(parked);
            @memset(parked, false);
            members[i] = .{ .qid = qid, .slots = try slot.SlotTable.init(gpa, qid, depth), .parked = parked, .initial_pending = depth };
            built += 1;
        }
        self.members = members;
        self.headers = try Headers.init(@intCast(gents), shared.page);
        errdefer self.headers.deinit();
        self.iovs = try gpa.alloc([2]RegIov, gents);
        errdefer gpa.free(self.iovs);
        for (0..gents) |g| {
            const h = self.headers.at(@intCast(g));
            h.* = abi.zeroed(abi.fuse_uring_req_header);
            // The kernel reads the ent's payload length at REGISTER.
            h.ring_ent_in_out.payload_sz = @intCast(payload_len);
            // The pool queue takes no payload iovec: `{NULL, 0}`.
            self.iovs[g] = .{
                .{ .base = @ptrCast(h), .len = @sizeOf(abi.fuse_uring_req_header) },
                .{ .base = null, .len = 0 },
            };
        }
        self.cells = try commit_queue.Queue.init(gpa, gents, self.waker());
        errdefer self.cells.deinit(gpa);
        self.pends = try gpa.alloc(?Pend, gents);
        errdefer gpa.free(self.pends);
        @memset(self.pends, null);
        self.deadlines = try zc.Deadlines.init(gpa, gents);
        errdefer self.deadlines.deinit(gpa);
        self.bridge_parked = try gpa.alloc(ParkedReply, gents);
        errdefer gpa.free(self.bridge_parked);
        @memset(self.bridge_parked, .none);
        self.local_msgs = try gpa.alloc(commit_queue.Msg, gents);
        errdefer gpa.free(self.local_msgs);
        self.held_len = try gpa.alloc(u32, gents);
        errdefer gpa.free(self.held_len);
        @memset(self.held_len, 0);
        self.held_pool = try gpa.alloc(bool, gents);
        errdefer gpa.free(self.held_pool);
        @memset(self.held_pool, false);
        self.bounce_populated = try gpa.alloc(u32, gents);
        errdefer gpa.free(self.bounce_populated);
        @memset(self.bounce_populated, 0);
        self.bounce_idle_tick = try gpa.alloc(u64, gents);
        errdefer gpa.free(self.bounce_idle_tick);
        @memset(self.bounce_idle_tick, 0);
        self.extract_cells = try gpa.alloc(ExtractCell, gents);
        errdefer gpa.free(self.extract_cells);
        @memset(self.extract_cells, .{});
        self.extract_inbox = try mpmc.BoundedMpmc(u32).init(gpa, gents);
        errdefer self.extract_inbox.deinit(gpa);
        self.store_cells = try gpa.alloc(StoreCell, gents);
        errdefer gpa.free(self.store_cells);
        @memset(self.store_cells, .{});
        self.hooks = try gpa.alloc(?fsv.CompletionHook, gents);
        errdefer gpa.free(self.hooks);
        @memset(self.hooks, null);
        self.store_inbox = try mpmc.BoundedMpmc(u32).init(gpa, gents);
        errdefer self.store_inbox.deinit(gpa);
        if (shared.handlers_on_worker) {
            // One fiber per owed slot (RES-18: the kernel's backpressure)
            // plus the lane's slack for a handler's own helpers.
            const stack_size = exec.fiber.stackSizeFor(.fuse_ur, shared.page);
            const l = try exec.Lane.init(gpa, .{
                .index = index,
                .class = .fuse_ur,
                .home_cpu = if (shared.qid_is_cpu) qids[0] else null,
                .fiber_capacity = exec.sqz_io.capacityFromBudget(@intCast(gents + exec.sqz_io.spawn_slack), shared.budget_bytes, stack_size),
                .stack_size = stack_size,
                .page = shared.page,
                .driven = true,
            });
            errdefer l.deinit();
            if (!shared.exec.adoptDriven(l)) return error.OutOfMemory;
            self.lane = l;
        }
        return self;
    }

    /// After `join` (or a never-started group) and after every handler that
    /// could hold a lease has finished.
    pub fn deinit(self: *Group) void {
        // A driven lane's worker outlives `join`: it runs its lane until
        // every handler finished (the session awaited them before this).
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        if (self.lane) |l| {
            self.shared.exec.releaseDriven(l);
            l.deinit();
            self.lane = null;
        }
        if (self.started.load(.acquire) == @backingInt(Started.armed)) self.ring.deinit();
        self.store_inbox.deinit(self.gpa);
        self.gpa.free(self.hooks);
        self.gpa.free(self.store_cells);
        self.extract_inbox.deinit(self.gpa);
        self.gpa.free(self.extract_cells);
        for (self.bounce_populated) |b| zc_bounce_resident_bytes.sub(b);
        self.gpa.free(self.bounce_idle_tick);
        self.gpa.free(self.bounce_populated);
        self.gpa.free(self.held_pool);
        self.gpa.free(self.held_len);
        self.gpa.free(self.local_msgs);
        self.gpa.free(self.bridge_parked);
        self.deadlines.deinit(self.gpa);
        self.gpa.free(self.pends);
        self.cells.deinit(self.gpa);
        self.gpa.free(self.iovs);
        self.headers.deinit();
        for (self.members) |*m| {
            m.slots.deinit(self.gpa);
            self.gpa.free(m.parked);
        }
        self.gpa.free(self.members);
        self.gpa.destroy(self);
    }

    /// The ent's payload window the handler serves into / the worker
    /// applies a reply into: the pool buffer (`poolWindow`), or — on a zc
    /// slot holding the app's READ destination pages — the bounce window
    /// (the body is staged here and bridged into the slot).
    pub fn window(self: *Group, gent: u32) []u8 {
        if (self.shared.zeroCopy()) {
            const m = self.memberOf(gent);
            const e = self.entIdxOf(gent);
            if (m.slots.ent(e).dir == .dest) return self.bounce(gent);
        }
        return self.poolWindow(gent);
    }

    /// The window the kernel COPIES through for this ent's current request
    /// (the in-payload at delivery, the out-struct and a copied body at
    /// commit): the pool buffer the header's `offset` names — re-read per
    /// delivery: the kernel rewrites the word each time, 0 when none was
    /// selected, in which case nothing is ever written through it
    /// (validated at delivery by `poolOffsetOk`; a window read before any
    /// delivery is offset 0 — the queue's first buffer, which nothing
    /// writes through before a delivery names it).
    fn poolWindow(self: *Group, gent: u32) []u8 {
        const p = self.shared.pool orelse return &.{};
        const off = self.headerOf(gent).ring_ent_in_out.offset;
        return p.window(self.memberOf(gent).qid, off, self.payload_len) orelse &.{};
    }

    /// The delivery's pool offset law: within the queue's region (else the
    /// breach the session fails on), on a buffer boundary (else the mirror
    /// tripwire — the kernel split the pool by a `max_payload_sz` the plan
    /// did not predict; the bytes are still the kernel's, so it is counted,
    /// not fatal).
    fn poolOffsetOk(self: *Group, gent: u32) bool {
        const p = self.shared.pool orelse return true;
        const off = self.headerOf(gent).ring_ent_in_out.offset;
        if (p.window(self.memberOf(gent).qid, off, self.payload_len) == null) return false;
        if (!p.onBoundary(off)) pool_offset_off_boundary.fire("pool offset not a payload_sz multiple");
        return true;
    }

    /// The gent's bounce window in the session slab (zc only).
    fn bounce(self: *Group, gent: u32) []u8 {
        const s = self.shared.slab orelse return &.{};
        return s.window(self.memberOf(gent).qid, self.slotIdx(self.entIdxOf(gent)), self.payload_len);
    }

    /// The gent's bounce window in its queue's fd face (zc only).
    fn bounceFd(self: *Group, gent: u32) linux.fd_t {
        return self.shared.slab.?.fdOf(self.memberOf(gent).qid);
    }

    fn bounceOffset(self: *Group, gent: u32) u64 {
        return self.shared.slab.?.fdOffsetOf(self.slotIdx(self.entIdxOf(gent)));
    }

    /// The window's resident high-water rises to `len` (page-rounded,
    /// capped at the stride); the gauge takes the delta. Worker thread.
    fn noteBouncePopulated(self: *Group, gent: u32, len: u32) void {
        const stride: u32 = @intCast(self.shared.slab.?.stride);
        const rounded: u32 = @intCast(@min(derive.alignUp(len, self.shared.page), stride));
        const cur = self.bounce_populated[gent];
        if (rounded <= cur) return;
        self.bounce_populated[gent] = rounded;
        zc_bounce_resident_bytes.add(rounded - cur);
    }

    /// The sampler's face of the idle-trim law (`mem_budget.TrimFn`): ask
    /// the pass to punch idle windows and wake the worker (an idle group
    /// is parked in its enter). Any thread.
    pub fn requestBounceTrim(self: *Group, min_idle_ticks: u64) void {
        if (self.shared.slab == null) return;
        self.bounce_trim_request.store(min_idle_ticks + 1, .release);
        if (self.started.load(.acquire) == @backingInt(Started.armed)) _ = self.ring.wake();
    }

    /// The pass half: punch every populated window whose ent owes nothing
    /// (registered or replied — no handler holds its window, no
    /// bridge moves through it) and went idle ≥ `min` ticks ago. Worker
    /// thread only: the ent states are its own.
    fn trimIdleWindows(self: *Group) void {
        const req = self.bounce_trim_request.swap(0, .acquire);
        if (req == 0) return;
        const min_idle_ticks = req - 1;
        const sl = self.shared.slab orelse return;
        const now = mem_budget.authority.ticks();
        for (self.members, 0..) |*m, ms| {
            var e: u16 = 0;
            while (e < self.depth) : (e += 1) {
                const gent = self.gentOf(@intCast(ms), e);
                const populated = self.bounce_populated[gent];
                if (populated == 0 or self.pends[gent] != null) continue;
                const ent = m.slots.ent(e);
                if (ent.owing() != null or ent.lease.leased()) continue;
                if (now -| self.bounce_idle_tick[gent] < min_idle_ticks) continue;
                if (!sl.punch(m.qid, self.slotIdx(e))) continue;
                self.bounce_populated[gent] = 0;
                zc_bounce_resident_bytes.sub(populated);
                zc_bounce_trimmed_bytes.add(populated);
            }
        }
    }

    pub fn gentOf(self: *const Group, member_slot: u32, ent_idx: u16) u32 {
        return member_slot * self.depth + ent_idx;
    }

    /// Whether a queue-level slot index (`ring_base + ent`) is this ring's.
    pub fn ownsSlot(self: *const Group, slot_idx: u16) bool {
        return slot_idx >= self.ring_base and slot_idx < self.ring_base + self.depth;
    }

    /// The gent of a queue-level slot index this ring owns (`ownsSlot`).
    pub fn gentOfSlot(self: *const Group, member_slot: u32, slot_idx: u16) u32 {
        assert(self.ownsSlot(slot_idx));
        return self.gentOf(member_slot, slot_idx - self.ring_base);
    }

    /// The queue-level slot index of a ring-local ent (the address a
    /// request carries and the bounce slab's window).
    fn slotIdx(self: *const Group, ent_idx: u16) u16 {
        return self.ring_base + ent_idx;
    }

    fn memberOf(self: *Group, gent: u32) *Member {
        return &self.members[gent / self.depth];
    }

    pub fn entIdxOf(self: *const Group, gent: u32) u16 {
        return @intCast(gent % self.depth);
    }

    fn headerOf(self: *Group, gent: u32) *abi.fuse_uring_req_header {
        return self.headers.at(gent);
    }

    /// The foreign face of this group's wake (lease drops, commit cells).
    pub fn waker(self: *Group) slot.Waker {
        return .{ .ctx = self, .wake = wakeFromForeign };
    }

    fn wakeFromForeign(ctx: ?*anyopaque) bool {
        const self: *Group = @ptrCast(@alignCast(ctx.?));
        return self.wakeSelf();
    }

    /// The worker's wake for a publication: elided on the worker's own
    /// thread (a handler on its driven lane), whose pass then loops instead
    /// of parking (`selfPending`); the coalesced eventfd write otherwise.
    fn wakeSelf(self: *Group) bool {
        if (current_group == self) {
            self.self_kick = true;
            return false;
        }
        return self.ring.wake();
    }

    /// A wake this thread elided for itself (a reply cell, a bridge
    /// request, a release, a payload lease dropped): the pass loops instead
    /// of parking. Consumed here.
    fn selfPending(self: *Group) bool {
        const k = self.self_kick;
        self.self_kick = false;
        return k;
    }

    /// The unconditional wake (shutdown): the worker must wake to read
    /// `active == false` whatever the coalescer says.
    pub fn forceWake(self: *Group) void {
        if (self.started.load(.acquire) == @backingInt(Started.armed)) self.ring.forceWake();
    }

    // ---- lifecycle ----

    /// Spawn the thread; returns once its ring stands and every REGISTER
    /// is pushed (or the ring was refused).
    pub fn start(self: *Group) StartError!void {
        assert(self.thread == null);
        self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch return error.ThreadSpawnFailed;
        while (self.started.load(.acquire) == @backingInt(Started.starting)) futex.wait(&self.started, @backingInt(Started.starting));
        const word: Started = @fromBackingInt(@intCast(self.started.load(.acquire)));
        if (word != .armed) {
            self.thread.?.join();
            self.thread = null;
            return word.toStartError();
        }
    }

    /// Join the worker (the session flipped `active` and force-woke it).
    /// A driven lane's worker is joined at `deinit`: here the FUSE side's
    /// end is the wait (the thread runs on until its handlers finish).
    pub fn join(self: *Group) void {
        const t = self.thread orelse return;
        if (self.lane != null) {
            while (self.transport_done.load(.acquire) == 0) futex.wait(&self.transport_done, 0);
            return;
        }
        t.join();
        self.thread = null;
    }

    pub fn owedCount(self: *const Group) u32 {
        var n: u32 = 0;
        for (self.members) |*m| n += m.slots.owedCount();
        return n;
    }

    /// The watchdog's view of this worker from ANOTHER thread (the wedge
    /// census, `Session.logWorkerCensus`): atomics only.
    pub const CensusView = struct {
        qid: u16,
        ring_base: u16,
        /// Age of the pass stamp and whether the worker is inside that pass.
        pass_age_ns: u64,
        in_pass: bool,
        owed: u32,
        /// The driven lane: fibers between spawn and recycle, the ready
        /// queue's depth as of its last run, the inbox's occupancy hint, its
        /// wake coalescer's arm bit, and whether this ring's READ of its
        /// eventfd stands.
        lane_live: u32,
        lane_ready: u64,
        lane_inbox: usize,
        lane_coalescer_armed: bool,
        lane_wake_armed: bool,
    };

    pub fn censusView(self: *const Group, now_ns: u64) CensusView {
        var owed: u32 = 0;
        for (self.members) |*m| owed += m.slots.owedCountForeign();
        const st = pass_stamps.read(self.index);
        return .{
            .qid = self.members[0].qid,
            .ring_base = self.ring_base,
            .pass_age_ns = if (st.at_ns == 0) 0 else now_ns -| st.at_ns,
            .in_pass = st.in_pass,
            .owed = owed,
            .lane_live = if (self.lane) |l| l.liveFibers() else 0,
            .lane_ready = if (self.lane) |l| l.queue_depth.load() else 0,
            .lane_inbox = if (self.lane) |l| l.inbox.len() else 0,
            .lane_coalescer_armed = if (self.lane) |l| l.ring.coalescer.armed.load(.seq_cst) else false,
            .lane_wake_armed = self.lane_wake_armed.load(.monotonic),
        };
    }

    /// Whether the census should name this worker: it holds fibers, owes
    /// a reply, has work queued, or stands inside a pass.
    pub fn censusSuspect(v: CensusView) bool {
        return v.lane_live > 0 or v.owed > 0 or v.lane_ready > 0 or v.lane_inbox > 0 or v.in_pass;
    }

    fn threadMain(self: *Group) void {
        var base: [24]u8 = undefined;
        _ = thread_name.nameCurrentThread(&self.name_buf, std.fmt.bufPrint(&base, "sqz-fuse-ur{d}", .{self.members[0].qid}) catch unreachable);
        if (builtin.is_test) log.testing.expectErrorLogs(self.shared.test_error_logs);
        self.tid.store(std.Thread.getCurrentId(), .release);
        self.applyAffinity();
        self.initRing() catch |e| {
            _ = self.shared.barrier.complete(.failed);
            self.started.store(@backingInt(Started.ofRingError(e)), .release);
            futex.wakeAll(&self.started);
            return;
        };
        if (self.lane) |l| {
            l.attachDriven() catch {
                log.err("transport: group {d}: its driven handler lane's ring could not be built — the mount fails", .{self.index});
                _ = self.shared.barrier.complete(.failed);
                self.started.store(@backingInt(Started.ring_failed), .release);
                futex.wakeAll(&self.started);
                return;
            };
        }
        current_group = self;
        defer current_group = null;
        if (self.shared.test_bridge_ceiling != 0) self.ceilings.force = self.shared.test_bridge_ceiling;
        self.registerAll();
        self.started.store(@backingInt(Started.armed), .release);
        futex.wakeAll(&self.started);
        defer pass_stamps.clear(self.index);
        self.runLoop();
        self.drain();
        // The FUSE side is done; a driven lane's handlers still run here.
        self.transport_done.store(1, .release);
        futex.wakeAll(&self.transport_done);
        if (self.lane) |l| {
            self.drainLane();
            l.detachDriven();
        }
        self.ring.quiesce();
    }

    // ---- the driven handler lane (decision 0003 §AB.3) ----

    /// The tag of this ring's READ of the lane's wake eventfd: a reserved
    /// value no request tag reaches (`uring128.Tag`'s reserved kind).
    const lane_wake_ud: u64 = ring_park.reserved_ud - 1;

    /// Push the standing READ of the lane's wake eventfd unless it stands.
    fn armLaneWake(self: *Group) bool {
        const l = self.lane orelse return true;
        if (self.lane_wake_armed.load(.monotonic)) return true;
        if (self.ring.isDead()) return false;
        const sqe = self.ring.getSqe() orelse return false;
        uring128.prepRead(sqe, .{ .raw = l.wakeFd() }, std.mem.asBytes(&self.lane_wake_buf), 0);
        sqe.user_data = lane_wake_ud;
        self.lane_wake_armed.store(true, .monotonic);
        return true;
    }

    /// Fold the lane-wake READ's CQE: true ⇒ it was (the next pump disarms).
    fn consumeLaneWake(self: *Group, cqe: uring128.Cqe32) bool {
        if (cqe.user_data != lane_wake_ud) return false;
        self.lane_wake_armed.store(false, .monotonic);
        if (self.lane) |l| l.drivenWakeConsumed();
        return true;
    }

    /// One pump of the lane (its wake disarmed → its inbox → timers → the
    /// fibers ready at entry → their SQEs).
    fn pumpLane(self: *Group) void {
        const l = self.lane orelse return;
        lane_pumps.inc();
        l.pumpDriven();
    }

    /// Whether a held WRITE may run on the worker's own lane now: fewer
    /// handlers than this ring's share of `Shared.write_own_depth` live
    /// there (an acquire load; the lane recycles a fiber at its finish), or
    /// no bound.
    fn ownLaneHasRoom(self: *Group) bool {
        const l = self.lane orelse return false;
        const depth = ownDepthShare(self.shared.write_own_depth, self.shared.rings_per_queue);
        return depth == 0 or l.liveFibers() < depth;
    }

    /// Where a held write's handler runs (pure; `Shared.stream_lanes`):
    /// `own` = the worker's own lane (the own-depth share has room, and the
    /// class is not barred from it; under `own` the overlay class takes it
    /// whatever the share — its handler is ≈ 16 µs of CPU against a ≈ 500 µs
    /// device phase, and every hop off the worker is two wakes each way);
    /// `spread` = a spilled write of the overlay class (`> block/8`, the hold
    /// class's own line) under `node` or `node_only` takes a node-round-robin
    /// lane instead of the queue's CPU lane. A W1-class write never spreads
    /// and keeps the share; `cpu` never spreads.
    pub const Placement = struct { own: bool, spread: bool };

    pub fn heldWritePlacement(held: bool, len: u32, block: u64, lanes: Shared.StreamLanes, own_room: bool) Placement {
        if (!held) return .{ .own = false, .spread = false };
        const streaming = lanes != .cpu and zc.holdClass(len, zc.streamingFloor(block)) == .overlay;
        if (streaming and lanes == .own) return .{ .own = true, .spread = false };
        const own = own_room and !(streaming and lanes == .node_only);
        return .{ .own = own, .spread = streaming and !own };
    }

    /// The knee (`SQUEEZEFS_FUSE_WRITE_OWN_DEPTH`) was measured per QUEUE —
    /// 8 of a queue's 32 in flight on the worker's own lane — so a queue
    /// served by `rings` workers splits it (ceil: a knee of 1 still admits
    /// one own write per ring; 0 stays unbounded). Measured on the
    /// workstation with two rings: the whole knee per ring read 4k randwrite
    /// QD32×4 0.93× of one ring; the share 1.05× (rung-10-workers-per-queue).
    pub fn ownDepthShare(write_own_depth: u32, rings: u32) u32 {
        if (write_own_depth == 0) return 0;
        return @intCast(derive.ceilDiv(write_own_depth, rings));
    }

    /// Where the pass's reap came from (the owed spin's sampling key):
    /// `busy` — work in hand, a non-blocking flush (no wait to measure);
    /// `spin_hit` — a spin caught the completion (the device alone);
    /// `parked` — the pass parked for it (the device plus the wake).
    pub const ReapOrigin = enum(u8) { busy, spin_hit, parked };

    /// A predictor's reading: the smoothed round trip and its RTO bound.
    pub const Prediction = struct { srtt: u64, rto: u64 };

    fn predictionOf(e: *const rtt.RttEstimator) ?Prediction {
        const m = e.mean() orelse return null;
        return .{ .srtt = m, .rto = e.bound(std.math.maxInt(u64)) };
    }

    /// THE OWED SPIN'S BUDGET (pure; tie-tested): how long a pass with no
    /// work in hand may spin for the oldest owed device completion (pushed
    /// at `oldest_born`) before it parks; 0 = park now. The park's price is
    /// its wake — the completion lands, the kernel's task work wakes a
    /// sleeping thread, it is scheduled back: the half-loaded two-ring
    /// worker paid it per CQE (passes per write 1.2 → 2.6 against one
    /// saturated ring; rung-10-workers-per-queue) — so the rule is the
    /// classic spin-then-park competitive rule on the MEASURED price: `W`
    /// = what a slept park's round trip adds over a spin-caught one, the
    /// bound `2·W` (the CPU a spin burns is at most twice the wake it
    /// saves), the spin only while the landing (`born + srtt`) is predicted
    /// inside the bound — a landing predicted later would make every spin
    /// a fall-through (an SSD's 80 µs against a 5 µs wake spins never; a
    /// RAM device's 8 µs spins every time) — and until one wake past the
    /// landing (a completion that late still beats the park; the RTO is no
    /// end here: a stable device drives `rttvar` to 0 and `srtt + 4·rttvar`
    /// onto the landing itself, where every jitter fell through — measured
    /// 82 % skips on QD1 reads). No slept measurement (`slept` null) ⇒ no
    /// spin: the first parks measure it. No caught measurement yet
    /// (`awake` null) ⇒ the PROBE: spin to the slept predictor's RTO once,
    /// so a hit can seed the other side.
    pub fn owedSpinBudget(now: u64, oldest_born: u64, awake: ?Prediction, slept: ?Prediction) u64 {
        const s = slept orelse return 0;
        const a = awake orelse return (oldest_born +| s.rto) -| now;
        const wake = s.srtt -| a.srtt;
        if (wake == 0) return 0;
        const landing = oldest_born +| a.srtt;
        if (landing > now +| 2 * wake) return 0;
        return @min(now +| 2 * wake, landing +| wake) -| now;
    }

    /// The spin's reach: how long past its push a completion is still the
    /// spin's to wait for (the probe's RTO; else the landing plus the wake).
    fn spinHorizon(awake: ?Prediction, slept: ?Prediction) u64 {
        if (awake) |a| return a.srtt +| ((slept orelse return 0).srtt -| a.srtt);
        return if (slept) |s| s.rto else 0;
    }

    /// Whether a bridge is the spin's: at most a page. The predictors are
    /// one device round trip per ring, so they must sample ONE size — the
    /// page-sized store and leg the spin exists for (4k randwrite, 4k
    /// randread) — and a bigger DMA is never spun for: a 1 MiB store takes
    /// milliseconds, and sampled into the same estimators it made W read
    /// milliseconds, after which the sequential-write rows spun 55–80 s of
    /// CPU per 20 s row (measured 2026-10-19: sw1m-q16j4 72–116 µs spun
    /// per request, +2.7 cores).
    fn spinSized(self: *const Group, len: u32) bool {
        return len <= self.shared.page;
    }

    /// The oldest live page-sized bridge still inside the spin's reach
    /// (`born > now − horizon`): the completion the spin waits for; null
    /// when every owed one is bigger or already late (the park's, not the
    /// spin's).
    fn oldestOwedBorn(self: *const Group, now: u64, horizon: u64) ?u64 {
        var oldest: ?u64 = null;
        for (self.deadlines.born_ns, self.pends) |b, p| {
            if (b == 0 or b +| horizon <= now) continue;
            if (!self.spinSized((p orelse continue).len)) continue;
            if (oldest == null or b < oldest.?) oldest = b;
        }
        return oldest;
    }

    /// The owed spin (the pass's step 12½): with no work in hand and a
    /// page-sized device completion owed on this ring (`spinSized`), spin
    /// on the ring — the CQ tail,
    /// or the `IORING_SQ_TASKRUN` flag a `DEFER_TASKRUN` ring raises when
    /// a completion waits for its owner's enter — for `owedSpinBudget`,
    /// instead of parking per CQE. This pass's SQEs go first (the store a
    /// spin waits for is one of them: a pure submit). True ⇒ a completion
    /// is in the CQ or owed to the reap's GETEVENTS enter (the flag) and the
    /// pass reaps now; false ⇒ the pass parks as before (its SQEs already
    /// submitted, so the park is the one-enter timed wait).
    fn spinForOwed(self: *Group) bool {
        if (!self.shared.owed_spin or self.deadlines.outstanding == 0 or self.ring.isDead()) return false;
        const awake = predictionOf(&self.dev_awake);
        const slept = predictionOf(&self.dev_slept);
        // The births, the budget and the deadline all on the phase clock:
        // µs resolution on this thread, no fine read (the spin's loop read
        // the fine clock per iteration — 91 % of the budget test's reads).
        const now = clock.phaseNs();
        const oldest = self.oldestOwedBorn(now, spinHorizon(awake, slept)) orelse {
            owed_spin_skips.inc();
            return false;
        };
        const budget = owedSpinBudget(now, oldest, awake, slept);
        if (budget == 0) {
            owed_spin_skips.inc();
            return false;
        }
        if (self.ring.ring.sqReady() > 0) {
            self.submitOnly();
            if (self.ring.isDead()) return false;
        }
        owed_spins.inc();
        const deadline = now +| budget;
        var t = now;
        // A hit on the TASKRUN flag alone leaves the completion to the reap:
        // `copyCqes` runs the one no-wait GETEVENTS enter that posts it.
        const hit = while (true) {
            if (self.ring.cqReady() > 0 or self.ring.ring.sqFlags() & linux.IORING_SQ_TASKRUN != 0) break true;
            t = clock.phaseNs();
            if (t >= deadline) break false;
            std.atomic.spinLoopHint();
        };
        owed_spin_ns.add(clock.phaseNs() -| now);
        if (hit) owed_spin_hits.inc() else owed_spin_falls.inc();
        return hit;
    }

    /// The pure submit of this pass's SQEs (no wait, no GETEVENTS: a
    /// `min_complete` of 1 with a zero timeout arms and fires an hrtimer
    /// around a `schedule()` — measured +5 µs on a QD1 read's spin). The
    /// spin that follows watches for the completions; a `DEFER_TASKRUN`
    /// ring posts them in the reap's GETEVENTS enter.
    fn submitOnly(self: *Group) void {
        noteCommitBatch(self.commits_pushed);
        self.commits_pushed = 0;
        self.noteBridgesSubmitted();
        enters.inc();
        _ = self.ring.ring.submit() catch |e| switch (e) {
            error.Interrupted => {},
            else => {
                log.err("transport: group {d}: io_uring_enter failed ({s}) — the ring is dead", .{ self.index, @errorName(e) });
                self.ring.markDead();
            },
        };
    }

    /// A page-sized bridge CQE's push → reap round trip feeds the predictor
    /// its reap's origin names (`ReapOrigin`); a busy pass's reap measures
    /// no wait, a bigger bridge is not the spin's (`spinSized`).
    fn sampleBridgeRoundTrip(self: *Group, born_ns: u64, len: u32) void {
        if (born_ns == 0 or !self.spinSized(len)) return;
        // A phase birth, read on the same thread: the device's round trip in µs.
        const age = clock.phaseNs() -| born_ns;
        switch (self.reap_origin) {
            .busy => {},
            .spin_hit => self.dev_awake.sample(age),
            .parked => self.dev_slept.sample(age),
        }
    }

    /// The rule's inputs as this ring reads them now (the stats inode's
    /// `transport_owed_spin_{dev,wake}_ns`, taken from the ring with the
    /// most caught samples — never a store per sample on a shared line).
    pub const SpinReading = struct { dev_ns: u64 = 0, wake_ns: u64 = 0, caught: u64 = 0 };

    pub fn spinReading(self: *const Group) SpinReading {
        const a = self.dev_awake.mean() orelse 0;
        const s = self.dev_slept.mean() orelse 0;
        return .{ .dev_ns = a, .wake_ns = s -| a, .caught = self.dev_awake.samples.load(.monotonic) };
    }

    /// The lane's bound on this pass's wait (its timers, its owed ring ops).
    fn laneBound(self: *Group) ?u64 {
        const l = self.lane orelse return null;
        return l.drivenBoundNs();
    }

    /// After the FUSE side ended: run the lane until every handler on it
    /// finished. Their late replies meet slots that owe nothing (dropped,
    /// counted); a bridge request answers at once (`isActive` is false);
    /// the session's phase 2 awaits the handlers and then joins here.
    fn drainLane(self: *Group) void {
        const l = self.lane.?;
        var last_log = clock.monotonicNs();
        while (true) {
            pass_stamps.stamp(self.index, clock.monotonicCoarseNs());
            self.pumpLane();
            while (self.cells.pop()) |gent| self.handleCommitCell(gent);
            self.pumpExtracts();
            self.pumpStores();
            if (l.liveFibers() == 0) return;
            if (l.drivenRunnable() or self.selfPending()) continue;
            const now = clock.monotonicNs();
            if (now - last_log >= tick_law.tick_ns) {
                last_log = now;
                log.info("transport: group {d}: {d} handler fiber(s) still running after the session closed", .{ self.index, l.liveFibers() });
            }
            if (self.ring.isDead()) {
                // No ring to wait on: the lane's own eventfd by poll(2).
                var pfd = [_]linux.pollfd{.{ .fd = l.wakeFd(), .events = linux.POLL.IN, .revents = 0 }};
                _ = linux.poll(&pfd, 1, @intCast(PARK_BACKSTOP_NS / std.time.ns_per_ms));
                var count: u64 = 0;
                _ = linux.read(l.wakeFd(), std.mem.asBytes(&count), @sizeOf(u64));
                l.drivenWakeConsumed();
                continue;
            }
            _ = self.ring.armWake();
            _ = self.armLaneWake();
            var bound: u64 = PARK_BACKSTOP_NS;
            if (self.laneBound()) |b| bound = @min(bound, b);
            _ = self.park(bound);
            self.reapLaneOnly();
            _ = self.ring.service();
        }
    }

    /// The reap after the FUSE side ended: the two wakes and nothing else
    /// (a late delivery is impossible past the residency; a stray CQE is
    /// dropped).
    fn reapLaneOnly(self: *Group) void {
        var cqes: [64]uring128.Cqe32 = undefined;
        while (true) {
            const n = self.ring.ring.copyCqes(&cqes, 0) catch {
                self.ring.markDead();
                return;
            };
            for (cqes[0..n]) |cqe| {
                if (self.ring.consumeWake(cqe)) continue;
                _ = self.consumeLaneWake(cqe);
            }
            if (n < cqes.len) return;
        }
    }

    fn applyAffinity(self: *Group) void {
        const set = self.affinity orelse return;
        var cpu_set: linux.cpu_set_t = @splat(0);
        var it = set.iterator(.{});
        while (it.next()) |cpu| {
            cpu_set[cpu / @bitSizeOf(usize)] |= @as(usize, 1) << @intCast(cpu % @bitSizeOf(usize));
        }
        // Best-effort: a refused mask leaves the worker where the scheduler put it.
        linux.sched_setaffinity(0, &cpu_set) catch {};
    }

    /// The SQPOLL ladder never composes with DEFER_TASKRUN (the poller owns
    /// the task work); the lever is "measured not recommended" and exists as
    /// the control arm only.
    const sqpoll_ladder = [_]u32{
        linux.IORING_SETUP_SQPOLL | linux.IORING_SETUP_SINGLE_ISSUER,
        linux.IORING_SETUP_SQPOLL,
    };

    fn initRing(self: *Group) RingError!void {
        const entries: u16 = @intCast(geometry.sqEntries(self.depth, if (self.shared.zeroCopy()) zc.BRIDGE_PIECES_MAX else 0));
        const ladder: []const u32 = if (self.shared.sqpoll) &sqpoll_ladder else &uring128.taskrun_ladder_flags;
        self.ring = uring128.ParkedRing128.initProbing(self.gpa, entries, ladder, &self.ring_rung) catch return error.RingSetupFailed;
        errdefer self.ring.deinit();
        // Fixed files `[fuse_fd, wake_eventfd]`: the uring command needs
        // `Fixed(0)`; a refusal fails the worker — and the mount.
        self.ring.ring.registerFiles(&.{ self.shared.fuse_fd, self.ring.event_fd }) catch |e| {
            log.err("transport: group {d}: register_files([fuse_fd, eventfd]) refused ({s}) — the ring cannot carry the FUSE command", .{ self.index, @errorName(e) });
            return error.RingSetupFailed;
        };
        try self.setupPool();
        if (!self.ring.armWake()) return error.RingSetupFailed;
        const posture = if (self.shared.sqpoll) "sqpoll" else uring128.taskrun_ladder[self.ring_rung].name;
        log.info("transport: group {d} (qid {d}, depth {d} at slots {d}.., zero-copy {}) ring armed on rung {d} ({s}), sq {d}, payload {d} B, pool {d} B", .{ self.index, self.members[0].qid, self.depth, self.ring_base, self.shared.zeroCopy(), self.ring_rung, posture, entries, self.payload_len, self.shared.pool.?.queueSpan() });
    }

    /// The per-ring pool setup (fuse_mainline_pools.md §2): the
    /// fixed-buffer table (the queue's pool region at `POOL_INDEX`, one
    /// sparse zc slot per entry on a zero-copy queue), then — on the queue's
    /// FIRST ring only — `ADD_QUEUE` (zero-copy iff armed) and the
    /// REGISTERED `ADD_BUFPOOL`, both answered inline in one enter and
    /// checked before any REGISTER; a later ring of the queue finds the
    /// pool added (the session starts the rings in order). Every refusal
    /// is post-probe and fails the mount loud, typed `PoolRefused` (a kernel
    /// that offered bit 43 and refuses these is a protocol breach).
    fn setupPool(self: *Group) RingError!void {
        const pool = self.shared.pool.?;
        const qid = self.members[0].qid;
        const region = pool.queueRegion(qid);
        const slots = tableSlots(self.shared.zeroCopy(), self.depth);
        self.ring.ring.registerBuffersSparse(slots) catch |e| {
            log.err("transport: group {d}: the fixed-buffer table ({d} slots) refused ({s}) — the mount fails", .{ self.index, slots, @errorName(e) });
            return error.RingSetupFailed;
        };
        errdefer self.ring.ring.unregisterBuffers() catch {};
        self.ring.ring.registerBuffersUpdate(Pool.POOL_INDEX, &.{.{ .base = region.ptr, .len = region.len }}) catch |e| {
            log.err("transport: group {d}: registering queue {d}'s {d}-byte pool at index {d} refused ({s}) — RLIMIT_MEMLOCK without CAP_IPC_LOCK is the usual cause; the mount fails", .{ self.index, qid, region.len, Pool.POOL_INDEX, @errorName(e) });
            return error.RingSetupFailed;
        };
        const added = &self.shared.pool_added[qid];
        if (self.ring_base != 0) {
            if (!added.load(.acquire)) {
                log.err("transport: group {d}: queue {d}'s pool was not added by its first ring before this ring registered — the mount fails", .{ self.index, qid });
                return error.RingSetupFailed;
            }
            return;
        }
        const zc_on = self.shared.zeroCopy();
        const q_sqe = self.ring.getSqe() orelse return error.RingSetupFailed;
        prepAddQueue(q_sqe, qid, zc_on);
        const p_sqe = self.ring.getSqe() orelse return error.RingSetupFailed;
        prepAddBufpool(p_sqe, qid, region);
        _ = self.ring.ring.submitAndWait(2) catch |e| {
            log.err("transport: group {d}: submitting ADD_QUEUE/ADD_BUFPOOL for queue {d} failed ({s}) — the mount fails", .{ self.index, qid, @errorName(e) });
            return error.PoolRefused;
        };
        var cqes: [2]uring128.Cqe32 = undefined;
        const n = self.ring.ring.copyCqes(&cqes, 2) catch 0;
        var queue_res: ?i32 = null;
        var pool_res: ?i32 = null;
        for (cqes[0..n]) |c| {
            const t = decodeTag(c.user_data) orelse continue;
            if (t.kind != .setup) continue;
            if (t.gent == 0) queue_res = c.res else pool_res = c.res;
        }
        const qr = queue_res orelse -@as(i32, @intCast(@backingInt(linux.E.TIME)));
        const pr = pool_res orelse -@as(i32, @intCast(@backingInt(linux.E.TIME)));
        if (qr != 0 or pr != 0) {
            log.err("transport: group {d}: queue {d}: ADD_QUEUE(zero_copy={}) → {d}, ADD_BUFPOOL({d} B at index {d}) → {d} — refused after the bufpool probe read present; the mount fails (the probe is the only degrade point, charter §3)", .{ self.index, qid, zc_on, qr, pool.queueSpan(), Pool.POOL_INDEX, pr });
            return error.PoolRefused;
        }
        added.store(true, .release);
        pool_queues_added.inc();
    }

    // ---- SQE pushes (append only; the loop-bottom enter flushes) ----

    fn takeSqe(self: *Group) ?*uring128.Sqe128 {
        return self.ring.getSqe() orelse {
            sq_full.fire("transport ring SQ full after a flush");
            return null;
        };
    }

    /// Push one REGISTER (or answer the test seam's refusal) and account
    /// the arm barrier: a queue counts once every ent's first REGISTER push
    /// happened — SUBMISSIONS, never completions (module doc).
    fn pushRegister(self: *Group, member_slot: u32, ent_idx: u16) void {
        const m = &self.members[member_slot];
        const gent = self.gentOf(member_slot, ent_idx);
        const now = clock.monotonicNs();
        const refused = blk: {
            var left = self.shared.register_refuse_remaining.load(.monotonic);
            while (left > 0) {
                if (self.shared.register_refuse_remaining.cmpxchgWeak(left, left - 1, .acq_rel, .monotonic)) |actual| {
                    left = actual;
                    continue;
                }
                break :blk true;
            }
            break :blk false;
        };
        if (refused) {
            self.onRegisterRefused(member_slot, ent_idx, .BUSY, now);
            return;
        }
        const sqe = self.takeSqe() orelse {
            self.onRegisterRefused(member_slot, ent_idx, .AGAIN, now);
            return;
        };
        prepRegister(sqe, m.qid, &self.iovs[gent], if (self.shared.zeroCopy()) zcSlotOf(ent_idx) else 0, gent);
        m.slots.onRegisterSubmitted(ent_idx);
        registers.inc();
        self.noteInitialPush(m);
    }

    fn noteInitialPush(self: *Group, m: *Member) void {
        if (m.counted) return;
        if (m.initial_pending > 0) m.initial_pending -= 1;
        if (m.initial_pending != 0) return;
        m.counted = true;
        const n = self.shared.queues_registered.fetchAdd(1, .acq_rel) + 1;
        if (n == self.shared.nqueues * self.shared.rings_per_queue) _ = self.shared.barrier.complete(.armed);
    }

    fn onRegisterRefused(self: *Group, member_slot: u32, ent_idx: u16, errno: linux.E, now: u64) void {
        const m = &self.members[member_slot];
        switch (m.slots.noteRegisterFailure(ent_idx, now)) {
            .retry => |r| log.debug("transport: queue {d} ent {d}: REGISTER refused ({t}); retry in {d} ms", .{ m.qid, ent_idx, errno, r.after_ns / std.time.ns_per_ms }),
            .retire => {
                log.err("transport: queue {d} ent {d}: 8 consecutive REGISTER refusals ({t}) — ent retired", .{ m.qid, ent_idx, errno });
                if (m.slots.allRetired()) {
                    log.err("transport: queue {d}: every ent retired — the kernel routes by CPU, so this queue would strand its CPU; the session fails", .{m.qid});
                    _ = self.shared.shutdown();
                    _ = self.shared.barrier.complete(.failed);
                }
            },
        }
    }

    /// The initial REGISTER of every ent of every member, then ONE enter so
    /// the kernel holds them before the barrier reports this group.
    fn registerAll(self: *Group) void {
        for (self.members, 0..) |_, ms| {
            var e: u16 = 0;
            while (e < self.depth) : (e += 1) self.pushRegister(@intCast(ms), e);
        }
        self.flushNonBlocking();
    }

    fn pushCommit(self: *Group, gent: u32, commit_id: u64) void {
        const m = self.memberOf(gent);
        const e = self.entIdxOf(gent);
        const sqe = self.takeSqe() orelse {
            m.slots.abandon(e);
            return;
        };
        prepCommit(sqe, m.qid, commit_id, gent);
        m.slots.onCommitSubmitted(e);
        self.bounce_idle_tick[gent] = mem_budget.authority.ticks();
        ring_replies.inc();
        self.commits_pushed += 1;
        const cell = &self.store_cells[gent];
        if (cell.done_ns != 0) {
            held_write_to_commit_ns.record(clock.phaseNs() -| cell.done_ns);
            cell.done_ns = 0;
        }
    }

    /// `fail_ent`: the header-only `-errno` for an owing slot; nothing
    /// otherwise (THE LAW's non-reply exit). A parked cell or bridge is
    /// dropped with the synthesis.
    fn failEnt(self: *Group, gent: u32, errno: linux.E) void {
        const m = self.memberOf(gent);
        const e = self.entIdxOf(gent);
        switch (m.slots.failEnt(e)) {
            .synthesize => |o| {
                if (m.parked[e] or self.bridge_parked[gent] == .cell) {
                    m.parked[e] = false;
                    self.cells.recycle(gent);
                }
                self.bridge_parked[gent] = .none;
                slot.applyErrorHeader(self.headerOf(gent), o.unique, errno);
                self.pushCommit(gent, o.commit_id);
            },
            .nothing => {},
        }
    }

    /// The message a bridge-parked reply came from.
    fn parkedMsg(self: *Group, gent: u32) ?*const commit_queue.Msg {
        return switch (self.bridge_parked[gent]) {
            .none => null,
            .cell => self.cells.msg(gent),
            .local => &self.local_msgs[gent],
        };
    }

    /// The bridged reply landed (or fell back to a plain commit): release
    /// what parked it.
    fn resumeParked(self: *Group, gent: u32) void {
        if (self.bridge_parked[gent] == .cell) self.cells.recycle(gent);
        self.bridge_parked[gent] = .none;
    }

    // ---- bridges (porting spec fuse_kmbuf_zc.md §7) ----

    fn stallSource(self: *Group) ?linux.fd_t {
        var left = self.shared.bridge_stall_remaining.load(.monotonic);
        while (left > 0) {
            if (self.shared.bridge_stall_remaining.cmpxchgWeak(left, left - 1, .acq_rel, .monotonic)) |actual| {
                left = actual;
                continue;
            }
            return self.shared.stall_pipe[0];
        }
        return null;
    }

    /// Push one bridge on this ring and stamp its deadline. At most ONE pend
    /// per ent: a second is refused (the caller falls back). `fetch` moves
    /// fd → slot, else slot → fd.
    /// Push a bridge: ONE tag, `zc.bridgePieces` SQEs — each at or under the
    /// fd's NOWAIT ceiling so no piece's bio is split (a split REQ_NOWAIT bio
    /// is -EAGAIN and an io-wq re-issue). The pend resolves at the last
    /// piece's CQE. Refused (false) when the SQ cannot take every piece.
    fn pushBridge(self: *Group, gent: u32, pend: Pend, fd: linux.fd_t, off: u64, fetch: bool) bool {
        if (self.pends[gent] != null) return false;
        if (pend.len == 0) return false;
        var src_fd = fd;
        var src_off = off;
        if (fetch) if (self.stallSource()) |pipe_rd| {
            src_fd = pipe_rd;
            src_off = 0;
        };
        const ceiling = self.ceilings.of(src_fd, self.shared.page);
        const pieces = zc.bridgePieces(pend.len, ceiling);
        if (self.ring.ring.sqSpaceLeft() < pieces) {
            sq_full.fire("transport ring SQ cannot take a bridge's pieces after a flush");
            return false;
        }
        // The slot's index in THIS ring's table (the pool shifts it by one);
        // a pooled hold's store reads the POOL buffer by its user address.
        const e = zcSlotOf(self.entIdxOf(gent));
        const pool_src: ?[*]u8 = if (!fetch and (pend.kind == .direct_store or pend.kind == .direct_write) and self.held_pool[gent]) self.poolWindow(gent).ptr else null;
        var done: u32 = 0;
        var i: u32 = 0;
        while (i < pieces) : (i += 1) {
            const plen: u32 = if (pieces == 1) pend.len else @min(ceiling, pend.len - done);
            const sqe = self.takeSqe() orelse return false;
            if (pool_src) |p| {
                prepPoolStore(sqe, src_fd, src_off + done, plen, @intFromPtr(p) + done, gent);
            } else if (fetch) prepBridgeFetch(sqe, src_fd, src_off + done, plen, e, gent, done) else prepBridgeStore(sqe, src_fd, src_off + done, plen, e, gent, done);
            done += plen;
        }
        // Every bounce bridge names the window bytes in play (a staged body
        // read out of it, an extraction written into it).
        if (self.shared.slab != null and fd == self.bounceFd(gent)) self.noteBouncePopulated(gent, pend.len);
        var p = pend;
        p.pieces_left = @intCast(pieces);
        self.pends[gent] = p;
        if (pieces > 1) {
            zc_bridge_splits.inc();
            zc_bridge_pieces.add(pieces);
        }
        if (self.deadlines.stamp(gent, clock.phaseNs(), clock.monotonicCoarseNs())) zc_bridge_pends.add(1);
        zc_bridges.inc();
        return true;
    }

    fn clearPend(self: *Group, gent: u32) ?Pend {
        const p = self.pends[gent] orelse return null;
        self.pends[gent] = null;
        if (self.deadlines.live(gent)) {
            self.deadlines.clear(gent);
            zc_bridge_pends.sub(1);
        }
        return p;
    }

    /// Stage `body` in the bounce (unless it already IS the bounce) and
    /// bridge it into the slot; the commit parks until the CQE. Returns
    /// false when no bridge could be pushed.
    /// `zero_pad` (a short paged READ): the bounce holds zeros past the
    /// body up to it; the bridge moves the padded length into the
    /// installed pages (the kernel copy path's page_zeroing) while the
    /// commit's payload length stays the body's.
    fn bridgeBounce(self: *Group, gent: u32, body: []const u8, zero_pad: u32) bool {
        const win = self.bounce(gent);
        if (body.len > win.len) return false;
        if (body.ptr != win.ptr) {
            @memcpy(win[0..body.len], body);
            zc_bounce_copies.inc();
        }
        const dma: u32 = @intCast(@min(win.len, @max(body.len, zero_pad)));
        if (dma > body.len) @memset(win[body.len..dma], 0);
        return self.pushBridge(gent, .{ .kind = .reply_bounce, .len = dma, .reply_len = @intCast(body.len) }, self.bounceFd(gent), self.bounceOffset(gent), true);
    }

    /// The bridge deadline scan (every `BRIDGE_SCAN_PERIOD` while a pend is
    /// live): each overdue ent gets ONE AsyncCancel and the tripwire; a live
    /// pend with no stamp is an orphan, re-stamped loud.
    /// Bridge deadlines are seconds (`zc.BRIDGE_DEADLINE_NS`): stamped and
    /// scanned on the coarse clock.
    fn deadlineScan(self: *Group) void {
        if (self.deadlines.outstanding == 0) {
            var any = false;
            for (self.pends) |p| if (p != null) {
                any = true;
            };
            if (!any) return;
        }
        const now_coarse = clock.monotonicCoarseNs();
        if (now_coarse -| self.last_scan_ns < zc.BRIDGE_SCAN_PERIOD_NS) return;
        self.last_scan_ns = now_coarse;
        // The births are phase stamps (this thread's): their ages read on it.
        const now = clock.phaseNs();
        for (self.pends, 0..) |p, g| if (p != null and !self.deadlines.live(g)) {
            bridge_orphans.fire("a live bridge pend had no deadline stamp");
            if (self.deadlines.stamp(g, now, now_coarse)) zc_bridge_pends.add(1);
        };
        scan_max_age_ms.set(self.deadlines.maxAgeNs(now) / std.time.ns_per_ms);
        while (self.deadlines.nextOverdue(now, self.shared.bridge_deadline_ns)) |g| {
            bridge_cancels.fire("a zc bridge exceeded its deadline; AsyncCancel issued");
            const gent: u32 = @intCast(g);
            log.err("transport: queue {d} ent {d}: {t} bridge of {d} bytes outstanding {d} ms — cancelling", .{ self.memberOf(gent).qid, self.entIdxOf(gent), self.pends[g].?.kind, self.pends[g].?.len, (now -| self.deadlines.born_ns[g]) / std.time.ns_per_ms });
            const sqe = self.takeSqe() orelse continue;
            // A split bridge: every piece carries the tag, so every piece is cancelled.
            if (self.pends[g].?.pieces_left > 1) uring128.prepAsyncCancel(sqe, .{ .user_data_all = tagOf(.bridge, gent) }) else uring128.prepAsyncCancel(sqe, .{ .user_data = tagOf(.bridge, gent) });
            sqe.user_data = tagOf(.cancel, gent);
        }
    }

    /// A bridge CQE: a piece before the last folds its verdict into the pend
    /// (the bytes moved, or the first failure); the last resolves the pend by
    /// its kind with the whole bridge's result.
    fn handleBridgeCqe(self: *Group, gent: u32, piece_res: i32) void {
        const born = self.deadlines.born_ns[gent];
        const live: *Pend = if (self.pends[gent]) |*p| p else return;
        if (live.pieces_left > 1) {
            if (piece_res < 0) {
                if (live.failed == 0) live.failed = piece_res;
            } else live.moved +|= @intCast(piece_res);
            live.pieces_left -= 1;
            return;
        }
        const res: i32 = if (live.failed != 0) live.failed else if (piece_res < 0) piece_res else @intCast(@min(live.moved +| @as(u32, @intCast(piece_res)), std.math.maxInt(i32)));
        const pend = self.clearPend(gent) orelse return;
        self.sampleBridgeRoundTrip(born, pend.len);
        const m = self.memberOf(gent);
        const e = self.entIdxOf(gent);
        const ok = res >= 0 and @as(u32, @intCast(res)) == pend.len;
        switch (pend.kind) {
            .reply_bounce, .reply_fd => {
                const msg = self.parkedMsg(gent) orelse {
                    if (pend.hook) |h| _ = h.run(ok, &.{});
                    return;
                };
                if (ok) {
                    self.commitPrefilled(gent, msg.header.unique, pend.replyLen());
                    if (pend.kind == .reply_fd) {
                        zc_fd_body_replies.inc();
                        zc_serve_bytes.add(pend.len);
                    } else zc_bounce_bytes.add(pend.len);
                    self.resumeParked(gent);
                    if (pend.hook) |h| _ = h.run(true, &.{});
                    return;
                }
                if (pend.kind == .reply_fd) {
                    // Restage the keepalive body through the bounce (the
                    // view is pinned until the hook runs, AFTER the copy).
                    zc_fd_body_fallbacks.inc();
                    const restaged = self.bridgeBounce(gent, msg.body, msg.zero_pad);
                    if (pend.hook) |h| _ = h.run(false, &.{});
                    if (restaged) return;
                }
                zc_fallbacks.inc();
                log.warn("transport: queue {d} ent {d}: {t} bridge of {d} bytes answered {d} — header-only EIO", .{ m.qid, e, pend.kind, pend.len, res });
                self.failEnt(gent, .IO);
            },
            .direct_leg => {
                // The device moved `res` bytes whatever the slot's fate.
                if (res > 0) zc_direct_leg_dma_bytes.add(@intCast(res));
                if (m.slots.ent(e).owing() == null) {
                    if (pend.hook) |h| _ = h.run(ok, &.{});
                    return;
                }
                // THE LAW: the post-DMA recheck (incarnation + binding) runs
                // AFTER the bytes landed; a failed recheck WITHDRAWS the
                // prefilled reply — the ordinary ladder re-serves the whole
                // body (its bounce overwrites whatever landed), never
                // unvalidated device bytes in the app's pages. The leg landed
                // in the APP'S pages (the dest slot), which this process
                // never sees — the hook gets no window to deposit (the read
                // cache fills from the lane; `SQUEEZEFS_READ_CACHE_FILL`).
                const validated = if (pend.hook) |h| h.run(ok, &.{}) else true;
                if (ok and validated) {
                    zc_direct_legs.inc();
                    zc_serve_bytes.add(pend.len);
                    zc_direct_leg_serve_bytes.add(pend.len);
                    const unique = std.mem.readInt(u64, self.headerOf(gent).in_out[8..16], .little);
                    self.commitPrefilled(gent, unique, pend.len);
                    return;
                }
                if (ok) zc_direct_leg_recheck_withdrawn.inc() else zc_direct_leg_fallbacks.inc();
                self.redeliver(gent);
            },
            .write_extract => {
                if (ok) {
                    slot.zc_write_extractions.inc();
                    slot.zc_write_extract_bytes.add(pend.len);
                    self.deliverExtracted(gent, pend.len);
                    return;
                }
                log.warn("transport: queue {d} ent {d}: WRITE extraction of {d} bytes answered {d} — EIO", .{ m.qid, e, pend.len, res });
                self.failEnt(gent, .IO);
            },
            .lazy_extract => {
                const cell = &self.extract_cells[gent];
                if (ok) {
                    slot.zc_write_extractions.inc();
                    slot.zc_write_extract_bytes.add(pend.len);
                    slot.zc_write_lazy_extractions.inc();
                    slot.zc_write_lazy_extract_bytes.add(pend.len);
                    cell.done_len = pend.len;
                }
                cell.res = res;
                cell.event.set(self.shared.io);
            },
            .direct_store => {
                const cell = &self.store_cells[gent];
                if (ok) {
                    zc_write_directs.inc();
                    zc_write_direct_bytes.add(pend.len);
                } else {
                    zc_write_direct_failures.inc();
                }
                const now = clock.phaseNs();
                held_write_store_ns.record(now -| born);
                cell.done_ns = now;
                cell.res = res;
                cell.event.set(self.shared.io);
            },
            .direct_write => {
                // Unaligned user buffer under `FOPEN_DIRECT_IO` rejected by
                // `O_DIRECT` `WRITE_FIXED` (`-EINVAL`): abort the in-place
                // lock cleanly and fall back through the aligned bounce path.
                if (!ok and res == -@as(i32, @intCast(@backingInt(linux.E.INVAL)))) {
                    if (pend.write_finish) |wf| _ = wf.run(.aborted);
                    const was_pooled = self.held_pool[gent];
                    m.slots.ent(e).held = false;
                    self.held_pool[gent] = false;
                    if (m.slots.ent(e).owing() == null) return;
                    if (was_pooled or !self.shared.zeroCopy()) {
                        self.redeliver(gent);
                    } else if (!self.pushBridge(gent, .{ .kind = .write_extract, .len = pend.len }, self.bounceFd(gent), self.bounceOffset(gent), false)) {
                        self.failEnt(gent, .IO);
                    }
                    return;
                }
                const outcome: fsv.DirectWriteOutcome = if (ok) .ok else .io_error;
                const err = if (pend.write_finish) |wf| wf.run(outcome) else .IO;
                const owing = m.slots.ent(e).owing() orelse return;
                if (ok and err == .SUCCESS) {
                    zc_write_directs.inc();
                    zc_write_direct_bytes.add(pend.len);
                    const hdr = self.headerOf(gent);
                    const unique = std.mem.readInt(u64, hdr.in_out[8..16], .little);
                    const win = self.poolWindow(gent);
                    const write_out = abi.encode(abi.fuse_write_out{ .size = pend.len, .padding = 0 });
                    hdr.in_out[0..codec.OUT_HEADER_LEN].* = abi.encode(codec.okHeader(unique, write_out.len));
                    @memcpy(win[0..write_out.len], &write_out);
                    hdr.ring_ent_in_out.payload_sz = write_out.len;
                    self.pushCommit(gent, owing.commit_id);
                } else {
                    if (!ok) zc_write_direct_failures.inc();
                    self.failEnt(gent, if (err != .SUCCESS) err else .IO);
                }
            },
        }
    }

    /// The cancel's OWN CQE: the four-arm ladder.
    fn handleCancelCqe(self: *Group, gent: u32, res: i32) void {
        // A split bridge's CANCEL_ALL answers the pieces it cancelled: a
        // positive count is the plain cancel's 0 (their CQEs follow).
        const split = if (self.pends[gent]) |p| p.pieces_left > 1 else false;
        const verdict = if (split and res > 0) 0 else res;
        switch (zc.cancelAction(verdict, self.pends[gent] != null)) {
            .nothing, .await_original => {},
            .synthesize_lost => {
                bridge_lost.fire("a bridge completion was posted but never reaped; synthesized");
                // Every owed piece is lost: the synthesis stands for all of them.
                if (self.pends[gent]) |*p| p.pieces_left = 1;
                self.handleBridgeCqe(gent, -@as(i32, @intCast(@backingInt(linux.E.TIMEDOUT))));
            },
            .restamp => {
                bridge_restamps.inc();
                log.err("transport: queue {d} ent {d}: cancel answered {d} — the bridge still runs kernel-side; re-stamped (a synthesis would let a late DMA alias a recycled slot)", .{ self.memberOf(gent).qid, self.entIdxOf(gent), res });
                _ = self.deadlines.stamp(gent, clock.phaseNs(), clock.monotonicCoarseNs());
            },
        }
    }

    // ---- the handlers' bridge requests (lazy extraction, direct store) ----

    /// The held slot's face (`slot.HeldFace.extract`): any thread. Posts
    /// the gent, wakes the worker, parks on the cell's event.
    fn extractFromForeign(ctx: ?*anyopaque, gent: u32, io: Io) slot.ExtractError![]const u8 {
        const self: *Group = @ptrCast(@alignCast(ctx.?));
        const cell = &self.extract_cells[gent];
        if (cell.done_len != 0) return self.bounce(gent)[0..cell.done_len];
        // A pooled hold's bytes are in hand (the lease answers them before
        // reaching here); the belt for a caller that asks the face anyway.
        if (self.held_pool[gent]) return self.poolWindow(gent)[0..self.held_len[gent]];
        if (!self.shared.isActive()) return error.SessionClosed;
        cell.event.reset();
        cell.res = 0;
        if (!self.extract_inbox.tryPush(gent)) return error.BridgeFailed;
        if (self.wakeSelf()) slot.wake_writes.inc() else slot.wakes_elided.inc();
        cell.event.wait(io) catch return error.SessionClosed;
        if (cell.done_len != 0) return self.bounce(gent)[0..cell.done_len];
        return error.BridgeFailed;
    }

    fn heldFace(self: *Group) slot.HeldFace {
        return .{ .ctx = self, .extract = extractFromForeign };
    }

    pub fn extractHeldFromForeign(self: *Group, gent: u32, io: Io) slot.ExtractError![]const u8 {
        return extractFromForeign(self, gent, io);
    }

    /// The direct store of a HELD WRITE payload (`WRITE_FIXED(slot → fd @
    /// off)`, the sole-owner patch class): any thread. Posts the gent,
    /// wakes the worker, parks on the store cell's event; the verdict is
    /// the bridge CQE's (a short or failed DMA is the caller's EIO — the
    /// bytes still sit in the slot for its fallback `extract`).
    pub fn storeFromForeign(self: *Group, gent: u32, fd: linux.fd_t, off: u64, len: u32, io: Io) slot.ExtractError!void {
        if (!self.shared.isActive()) return error.SessionClosed;
        const cell = &self.store_cells[gent];
        cell.event.reset();
        cell.res = 0;
        cell.fd = fd;
        cell.off = off;
        cell.len = len;
        if (!self.store_inbox.tryPush(gent)) return error.BridgeFailed;
        if (self.wakeSelf()) slot.wake_writes.inc() else slot.wakes_elided.inc();
        cell.event.wait(io) catch return error.SessionClosed;
        if (cell.res >= 0 and @as(u32, @intCast(cell.res)) == len) return;
        if (cell.res == -@as(i32, @intCast(@backingInt(linux.E.INVAL)))) return error.Unaligned;
        return error.BridgeFailed;
    }

    /// Pump the direct stores: `WRITE_FIXED(slot → device)` for a held slot
    /// still owing (the pages stay registered until the commit); refusals
    /// answer the cell now.
    fn pumpStores(self: *Group) void {
        while (self.store_inbox.tryPop()) |gent| {
            const m = self.memberOf(gent);
            const e = self.entIdxOf(gent);
            const ent = m.slots.ent(e);
            const cell = &self.store_cells[gent];
            if (!ent.held or ent.owing() == null or cell.len == 0 or cell.len > self.held_len[gent]) {
                cell.res = -@as(i32, @intCast(@backingInt(linux.E.NOENT)));
                cell.event.set(self.shared.io);
                continue;
            }
            if (!self.pushBridge(gent, .{ .kind = .direct_store, .len = cell.len }, cell.fd, cell.off, false)) {
                zc_write_direct_refusals.inc();
                cell.res = -@as(i32, @intCast(@backingInt(linux.E.BUSY)));
                cell.event.set(self.shared.io);
                continue;
            }
            held_write_to_store_ns.record(self.deadlines.born_coarse_ns[gent] -| ent.owed_since_ns.load(.monotonic));
        }
    }

    /// Pump the lazy extractions: `WRITE_FIXED(slot → slab)` for a held
    /// slot (delivered or parked — the pages stay registered until the
    /// commit); refusals answer the cell now.
    fn pumpExtracts(self: *Group) void {
        while (self.extract_inbox.tryPop()) |gent| {
            const m = self.memberOf(gent);
            const e = self.entIdxOf(gent);
            const ent = m.slots.ent(e);
            const cell = &self.extract_cells[gent];
            if (!ent.held or ent.owing() == null) {
                cell.res = -@as(i32, @intCast(@backingInt(linux.E.NOENT)));
                cell.event.set(self.shared.io);
                continue;
            }
            if (!self.pushBridge(gent, .{ .kind = .lazy_extract, .len = self.held_len[gent] }, self.bounceFd(gent), self.bounceOffset(gent), false)) {
                cell.res = -@as(i32, @intCast(@backingInt(linux.E.BUSY)));
                cell.event.set(self.shared.io);
            }
        }
    }

    // ---- the commit path ----

    /// Header only with `payload_sz = n`: the body already sits in the slot.
    fn commitPrefilled(self: *Group, gent: u32, unique: u64, n: u32) void {
        const hdr = self.headerOf(gent);
        hdr.in_out[0..codec.OUT_HEADER_LEN].* = abi.encode(codec.okHeader(unique, n));
        hdr.ring_ent_in_out.payload_sz = n;
        zc_replies.inc();
        const cid = self.memberOf(gent).slots.ent(self.entIdxOf(gent)).owing().?.commit_id;
        self.pushCommit(gent, cid);
    }

    /// `parked` names where `msg` lives should a bridge park it.
    fn commitReady(self: *Group, gent: u32, msg: *const commit_queue.Msg, parked: ParkedReply) void {
        if (self.shared.zeroCopy()) return self.commitReadyZc(gent, msg, parked);
        const hdr = self.headerOf(gent);
        const payload = self.window(gent);
        switch (msg.kind) {
            .reply => _ = slot.applyReply(hdr, payload, msg.asReply()),
            .fd_body => {
                // No zc slot to bridge into: the body view is the reply.
                commit_queue.fd_body_fallbacks.inc();
                _ = slot.applyReply(hdr, payload, msg.asReply());
            },
            .prefilled => {
                if (msg.prefilled > payload.len) {
                    slot.replies_oversize.fire("prefilled length larger than the ent payload");
                    slot.applyErrorHeader(hdr, msg.header.unique, .IO);
                } else {
                    hdr.in_out[0..codec.OUT_HEADER_LEN].* = abi.encode(msg.header);
                    hdr.ring_ent_in_out.payload_sz = msg.prefilled;
                }
            },
            .fail => slot.applyErrorHeader(hdr, msg.header.unique, msg.errno),
        }
        self.pushCommit(gent, msg.slot.commit_id);
    }

    /// The zero-copy commit routing (porting spec fuse_kmbuf_zc.md §4.3–4.4):
    /// a paged READ body moves through the slot (bridged: the commit parks
    /// until the CQE); a WRITE slot takes no body (the direction law);
    /// everything else lands in the pool buffer.
    fn commitReadyZc(self: *Group, gent: u32, msg: *const commit_queue.Msg, parked: ParkedReply) void {
        const hdr = self.headerOf(gent);
        const m = self.memberOf(gent);
        const e = self.entIdxOf(gent);
        const ent = m.slots.ent(e);
        const dir = ent.dir;
        switch (msg.kind) {
            .fail => {
                slot.applyErrorHeader(hdr, msg.header.unique, msg.errno);
                self.pushCommit(gent, msg.slot.commit_id);
            },
            .prefilled => {
                if (dir != .dest or msg.prefilled > self.payload_len) {
                    slot.zc_direction_refusals.inc();
                    log.err("transport: queue {d} ent {d}: a prefilled reply of {d} bytes on a {t} slot — header-only EIO", .{ m.qid, e, msg.prefilled, dir });
                    slot.applyErrorHeader(hdr, msg.header.unique, .IO);
                    self.pushCommit(gent, msg.slot.commit_id);
                    return;
                }
                hdr.in_out[0..codec.OUT_HEADER_LEN].* = abi.encode(msg.header);
                hdr.ring_ent_in_out.payload_sz = msg.prefilled;
                zc_replies.inc();
                self.pushCommit(gent, msg.slot.commit_id);
            },
            .reply, .fd_body => {
                const r = msg.asReply();
                if (dir == .dest) {
                    // A paged reply: header-extra bytes have nowhere to go.
                    if (r.out.len > 0) {
                        slot.zc_direction_refusals.inc();
                        slot.applyErrorHeader(hdr, msg.header.unique, .IO);
                        self.pushCommit(gent, msg.slot.commit_id);
                        return;
                    }
                    if (r.body.len == 0) {
                        // EOF / an empty page: header-only, NEVER a zero-length READ_FIXED.
                        hdr.in_out[0..codec.OUT_HEADER_LEN].* = abi.encode(msg.header);
                        hdr.ring_ent_in_out.payload_sz = 0;
                        self.pushCommit(gent, msg.slot.commit_id);
                        return;
                    }
                    if (r.body.len > self.payload_len) {
                        slot.replies_oversize.fire("paged reply body larger than the ent payload");
                        slot.applyErrorHeader(hdr, msg.header.unique, .IO);
                        self.pushCommit(gent, msg.slot.commit_id);
                        return;
                    }
                    const hook = self.hooks[gent];
                    self.hooks[gent] = null;
                    const pushed = if (msg.kind == .fd_body)
                        self.pushBridge(gent, .{ .kind = .reply_fd, .len = @intCast(r.body.len), .hook = hook }, msg.fd, msg.fd_off, true)
                    else
                        self.bridgeBounce(gent, r.body, r.zero_pad);
                    if (!pushed) {
                        if (hook) |h| _ = h.run(false, &.{});
                    }
                    if (pushed) {
                        // The commit FOLLOWS the bridge CQE: the slot stays
                        // owed (and refuses a second reply) until then.
                        m.slots.onCommitBridged(e);
                        self.bridge_parked[gent] = parked;
                        return;
                    }
                    zc_fallbacks.inc();
                    slot.applyErrorHeader(hdr, msg.header.unique, .IO);
                    self.pushCommit(gent, msg.slot.commit_id);
                    return;
                }
                if (dir == .source and r.body.len > 0) {
                    // The direction law: a READ_FIXED into a write slot is -EFAULT.
                    slot.zc_direction_refusals.inc();
                    log.err("transport: queue {d} ent {d}: a {d}-byte reply body for a WRITE slot — header-only EIO", .{ m.qid, e, r.body.len });
                    slot.applyErrorHeader(hdr, msg.header.unique, .IO);
                    self.pushCommit(gent, msg.slot.commit_id);
                    return;
                }
                if (msg.kind == .fd_body) commit_queue.fd_body_fallbacks.inc();
                const win = self.poolWindow(gent);
                _ = slot.applyReply(hdr, win, r);
                self.pushCommit(gent, msg.slot.commit_id);
            },
        }
    }

    /// One pumped cell: admit → the per-ent gate → commit now or park.
    fn handleCommitCell(self: *Group, gent: u32) void {
        const m = self.memberOf(gent);
        const e = self.entIdxOf(gent);
        const msg = self.cells.msg(gent);
        if (msg.slot.qid != m.qid or msg.slot.ent_idx != self.slotIdx(e)) {
            slot.replies_refused_stale.inc();
            self.cells.recycle(gent);
            return;
        }
        if (self.pends[gent] != null and (self.pends[gent].?.kind == .direct_leg or self.pends[gent].?.kind == .direct_write)) {
            // The lane answered while a direct leg was still in flight (it
            // cannot: the leg is resolved before any dispatch) — refuse.
            slot.replies_refused_stale.inc();
            self.cells.recycle(gent);
            return;
        }
        switch (m.slots.admitCommit(e, msg.slot.commit_id)) {
            .refuse_stale => {
                log.warn("transport: queue {d} ent {d}: reply for commit {d} refused — the slot does not owe it (double, late or foreign reply)", .{ m.qid, e, msg.slot.commit_id });
                self.cells.recycle(gent);
            },
            .accept => switch (m.slots.ent(e).lease.tryCommit()) {
                .ready => {
                    self.commitReady(gent, msg, .cell);
                    if (self.bridge_parked[gent] == .none) self.cells.recycle(gent);
                },
                .parked => {
                    m.slots.onCommitParked(e);
                    m.parked[e] = true;
                },
            },
        }
    }

    fn unparkScan(self: *Group) void {
        for (self.members, 0..) |*m, ms| {
            for (m.parked, 0..) |p, e| {
                if (!p) continue;
                const ent_idx: u16 = @intCast(e);
                if (!m.slots.ent(ent_idx).lease.tryUnpark()) continue;
                const gent = self.gentOf(@intCast(ms), ent_idx);
                slot.unparked_commits.inc();
                m.parked[e] = false;
                m.slots.onUnparked(ent_idx);
                self.commitReady(gent, self.cells.msg(gent), .cell);
                if (self.bridge_parked[gent] == .none) self.cells.recycle(gent);
            }
        }
    }

    // ---- the pass ----

    fn runLoop(self: *Group) void {
        while (self.shared.isActive() and !self.disconnected and !self.protocol_rejected) {
            passes.inc();
            pass_stamps.stamp(self.index, clock.monotonicCoarseNs());
            // 1. Rescue capture.
            const after_tick = self.tick_rescue_pending;
            self.tick_rescue_pending = false;
            if (after_tick) self.tickPublishSeam();
            const tick_wake_seen = self.wake_cqe_seen;
            self.wake_cqe_seen = false;
            // 2–3. The READ CQE already drained the counter; disarm, then scan.
            _ = self.ring.service();
            // 4. Pump every published cell through the gate; then the
            //    handlers' bridge requests.
            var pass_msgs: u32 = 0;
            while (self.cells.pop()) |gent| {
                pass_msgs += 1;
                self.handleCommitCell(gent);
            }
            self.pumpExtracts();
            self.pumpStores();
            // 4a. The driven handler lane (decision 0003 §AB.3): its wake
            //     DISARMED → its inbox → its timers → the fibers ready at
            //     entry run HERE.
            self.pumpLane();
            // 4a'. What those fibers published (reply cells, bridge
            //      requests) goes through the gate in THIS pass:
            //      its SQEs ride this pass's enter. These pops are not
            //      `pass_msgs` (they owe no loop): a cell a foreign thread
            //      published meanwhile carries its own coalesced wake.
            if (self.lane != null) {
                self.self_kick = false;
                while (self.cells.pop()) |gent| self.handleCommitCell(gent);
                self.pumpExtracts();
                self.pumpStores();
            }
            // 4b. The idle-trim request, if the sampler left one.
            self.trimIdleWindows();
            // 5. Unpark scan.
            self.unparkScan();
            // 7. Exit if the session died under us.
            if (!self.shared.isActive()) break;
            // 8. The bridge deadline scan. The pass's fine stamp only when
            //    an ent's retry owes a deadline (12).
            var now: ?u64 = null;
            self.deadlineScan();
            // 9. Re-arm the standing READs: this ring's wake and the
            //    driven lane's.
            var armed = true;
            if (!self.ring.armWake()) {
                sq_full.fire("no SQE for the wake READ");
                armed = false;
            }
            if (!self.armLaneWake()) {
                sq_full.fire("no SQE for the lane-wake READ");
                armed = false;
            }
            // 10. The backstop iff the group owes any reply (slot states) or a
            //     bridge is pending.
            const owed = self.owedCount();
            const backstop: ?u64 = if (owed > 0 or self.deadlines.outstanding > 0 or !armed) PARK_BACKSTOP_NS else null;
            // 11. The tick ledger, commit half: the lost wake fired at the
            //     verdict; what else the pump found arrived late.
            if (after_tick and pass_msgs > 0 and !tick_wake_seen and !self.tick_commit_lost) park_tick_late_commits.add(pass_msgs);
            self.tick_commit_lost = false;
            // 12. Work in hand ⇒ a non-blocking flush and loop.
            var retry_left: ?u64 = null;
            for (self.members) |*m| if (m.slots.nextRetryDeadline()) |d| {
                if (now == null) now = clock.monotonicNs();
                const left = d -| now.?;
                retry_left = if (retry_left) |r| @min(r, left) else left;
            };
            // A fiber runnable on the lane, or a publication a handler on
            // this thread made without a wake, is work in hand too.
            const lane_runnable = if (self.lane) |l| l.drivenRunnable() else false;
            if (pass_msgs > 0 or lane_runnable or self.selfPending()) {
                self.flushNonBlocking();
                self.reap_origin = .busy;
            } else if (self.spinForOwed()) {
                // 12½. A completion this ring owed landed inside the spin:
                //      its CQE is in the CQ, this pass reaps it.
                self.reap_origin = .spin_hit;
            } else {
                // 13. THE enter: every SQE pushed this pass and the wait.
                self.reap_origin = .parked;
                var bound: ?u64 = backstop;
                if (retry_left) |r| bound = if (bound) |b| @min(b, r) else r;
                if (self.laneBound()) |l| bound = if (bound) |b| @min(b, l) else l;
                const cq_at_park = self.ring.cqReady();
                const owed_at_park = self.ring.wakeOwed();
                const verdict = self.park(bound);
                if (verdict == .tick and backstop != null and (retry_left == null or backstop.? <= retry_left.?)) {
                    park_backstop_ticks.inc();
                    self.tick_rescue_pending = true;
                    const cq_exact = self.ring.ring.flags & linux.IORING_SETUP_DEFER_TASKRUN != 0;
                    // The re-check first: nothing may enter between the
                    // verdict and this read.
                    self.tick_lost_cqes = tickLostCqes(cq_exact, cq_at_park, self.ring.cqReady());
                    if (self.tick_lost_cqes > 0) park_tick_cqe_lost_wakes.fire("a backstop tick's wait gave up (-ETIME) with completions in the CQ it had found empty at the park");
                    self.tick_commit_lost = cq_exact and owed_at_park;
                    if (self.tick_commit_lost) park_tick_commit_lost_wakes.fire("a backstop tick's wait gave up (-ETIME) holding a completed wake write no READ had consumed");
                    self.tickAwaitSeam();
                }
            }
            if (self.ring.isDead()) {
                self.disconnected = true;
                break;
            }
            // 14–15. Reap and act on every CQE.
            self.reap();
            // 16. Backoff retries due.
            self.pushRetriesDue();
        }
    }

    /// The late-completion seam (`Shared.tick_await_cqe_remaining`): while
    /// it has ticks left, a tick parks unbounded until a completion lands —
    /// the worker descheduled between its timed-out enter and its reap.
    fn tickAwaitSeam(self: *Group) void {
        // The acq_rel spend pairs with the test's release arm and its
        // acquire read of 0 (its cue that this worker holds).
        var left = self.shared.tick_await_cqe_remaining.load(.monotonic);
        while (left > 0) {
            left = self.shared.tick_await_cqe_remaining.cmpxchgWeak(left, left - 1, .acq_rel, .monotonic) orelse {
                _ = self.park(null);
                return;
            };
        }
    }

    /// The late-publication seam (`Shared.tick_await_publish_remaining`):
    /// while it has ticks left, the pass after a tick holds before its pump
    /// until a producer arms the coalescer — its push came first, so the
    /// reply is published — the window between the post-tick reap and the
    /// pump. Test-only: the product never arms it.
    fn tickPublishSeam(self: *Group) void {
        // The acq_rel spend pairs with the test's release arm and its
        // acquire read of 0 (its cue that this worker holds).
        var left = self.shared.tick_await_publish_remaining.load(.monotonic);
        while (left > 0) {
            left = self.shared.tick_await_publish_remaining.cmpxchgWeak(left, left - 1, .acq_rel, .monotonic) orelse {
                while (!self.ring.coalescer.armed.load(.seq_cst)) std.Thread.yield() catch {};
                return;
            };
        }
    }

    /// The tick's re-check: the completions a tick's own wait left in the CQ
    /// (read at the verdict) that were not there at the park. Exact only on
    /// a ring whose CQ moves inside the worker's own enters alone
    /// (`cq_exact`: `DEFER_TASKRUN`), where -ETIME promises an empty CQ —
    /// every one is a lost wake. On another posture a completion may post
    /// between the wait's exit check and this read (task work run on the
    /// syscall's way out, another context's direct post): late, so none is
    /// classed lost there.
    fn tickLostCqes(cq_exact: bool, cq_at_park: u32, cq_at_verdict: u32) u32 {
        return if (cq_exact and cq_at_park == 0) cq_at_verdict else 0;
    }

    /// The eager non-blocking GETEVENTS flush (a `DEFER_TASKRUN` ring runs
    /// its deferred completions only inside an enter).
    fn flushNonBlocking(self: *Group) void {
        noteCommitBatch(self.commits_pushed);
        self.commits_pushed = 0;
        self.noteBridgesSubmitted();
        enters.inc();
        _ = self.ring.ring.submitAndWaitTimed(1, 0) catch |e| switch (e) {
            error.Interrupted => {},
            else => {
                log.err("transport: group {d}: io_uring_enter failed ({s}) — the ring is dead", .{ self.index, @errorName(e) });
                self.ring.markDead();
            },
        };
    }

    fn noteBridgesSubmitted(self: *Group) void {
        if (self.deadlines.outstanding == 0) return;
        for (self.pends, 0..) |p, g| if (p != null) self.deadlines.noteSubmitted(g);
    }

    /// ONE enter: submit first, then the (bounded) wait. A timed park with
    /// NOTHING to submit (the common owed park: the handler is out on a
    /// lane, this pass pushed no SQE) is ONE enter whose ETIME is
    /// trustworthy because it submits nothing (Q8); otherwise the ring's
    /// two-enter timed park. Measured on the venue storm (4 threads, 10 s):
    /// 4.34 → 2.82 enters per ring request.
    fn park(self: *Group, bound: ?u64) ring_park.Verdict {
        noteCommitBatch(self.commits_pushed);
        self.commits_pushed = 0;
        self.noteBridgesSubmitted();
        // The census's phase: parked in the ring is no holder; the loop top
        // re-stamps the pass, the drain phases pass through here too.
        pass_stamps.parked(self.index);
        defer pass_stamps.stamp(self.index, clock.monotonicCoarseNs());
        if (bound) |b| {
            if (!self.ring.isDead() and self.ring.ring.sqReady() == 0 and self.ring.ring.features & linux.IORING_FEAT_EXT_ARG != 0) {
                enters.inc();
                const entered = self.ring.ring.submitAndWaitTimed(1, b) catch |e| switch (e) {
                    error.Interrupted => return .event,
                    else => {
                        log.err("transport: group {d}: io_uring_enter failed ({s}) — the ring is dead", .{ self.index, @errorName(e) });
                        self.ring.markDead();
                        return .event;
                    },
                };
                return if (entered.timed_out) .tick else .event;
            }
            enters.add(2);
        } else enters.inc();
        return self.ring.park(bound);
    }

    fn reap(self: *Group) void {
        var cqes: [64]uring128.Cqe32 = undefined;
        var total: u32 = 0;
        while (true) {
            const n = self.ring.ring.copyCqes(&cqes, 0) catch |e| {
                log.err("transport: group {d}: reaping CQEs failed ({s}) — the ring is dead", .{ self.index, @errorName(e) });
                self.ring.markDead();
                self.disconnected = true;
                return;
            };
            for (cqes[0..n]) |cqe| self.handleCqe(cqe);
            total += n;
            if (n < cqes.len) break;
        }
        // The overflow watch: a wrapping delta of the kernel's counter.
        const overflow = self.ring.ring.cq.overflow.*;
        if (overflow != self.cq_overflow_seen) {
            cq_overflows.fire("kernel dropped CQEs on a transport ring");
            self.cq_overflow_seen = overflow;
        }
        if (self.tick_rescue_pending) {
            const late = total -| self.tick_lost_cqes;
            if (late > 0) park_tick_late_cqes.add(late);
            self.tick_lost_cqes = 0;
        }
    }

    fn handleCqe(self: *Group, cqe: uring128.Cqe32) void {
        if (self.ring.consumeWake(cqe)) {
            self.wake_cqe_seen = true;
            return;
        }
        if (self.consumeLaneWake(cqe)) return;
        if (uring128.Tag.isReserved(cqe.user_data)) return;
        const tag = decodeTag(cqe.user_data) orelse {
            cqe_tag_unknown.fire("CQE tag no transport push produced");
            return;
        };
        if (tag.kind == .setup) {
            pool_setup_late_cqes.fire("ADD_QUEUE/ADD_BUFPOOL completion reached the pass");
            return;
        }
        if (tag.gent >= self.headers.depth) {
            cqe_tag_unknown.fire("CQE gent out of range");
            return;
        }
        switch (tag.kind) {
            .bridge => return self.handleBridgeCqe(tag.gent, cqe.res),
            .cancel => return self.handleCancelCqe(tag.gent, cqe.res),
            .register, .commit => {},
            .setup => unreachable,
        }
        if (cqe.res < 0) return self.handleCqeError(tag, cqe.err());
        self.deliver(tag.gent, tag.kind == .register);
    }

    /// The CQE error ladder (porting spec §8.2), in order.
    fn handleCqeError(self: *Group, tag: DecodedTag, e: linux.E) void {
        cqe_errors.inc();
        const m = self.memberOf(tag.gent);
        const ent_idx = self.entIdxOf(tag.gent);
        const now = clock.monotonicNs();
        if (isDisconnect(e)) {
            self.disconnected = true;
            return;
        }
        if (isProtocolRejection(e)) {
            log.err("transport: queue {d} ent {d}: the kernel rejected the FUSE uring protocol ({t} on {s}) — the session fails (charter §1.2: no classical fallback)", .{ m.qid, ent_idx, e, @tagName(tag.kind) });
            self.protocol_rejected = true;
            _ = self.shared.shutdown();
            _ = self.shared.barrier.complete(.failed);
            return;
        }
        switch (tag.kind) {
            .commit => {
                if (e == .AGAIN or e == .INTR) {
                    // Re-push the SAME commit: the ent still holds the applied reply.
                    if (m.slots.onCommitRetry(ent_idx, now)) |cid| {
                        self.pushCommit(tag.gent, cid);
                        return;
                    }
                }
                // The kernel discarded the reply: re-REGISTER the ent.
                log.warn("transport: queue {d} ent {d}: COMMIT_AND_FETCH failed ({t}); re-REGISTER", .{ m.qid, ent_idx, e });
                self.failEnt(tag.gent, .IO);
                self.pushRegister(tag.gent / self.depth, ent_idx);
            },
            .register => {
                self.failEnt(tag.gent, .IO);
                self.onRegisterRefused(tag.gent / self.depth, ent_idx, e, now);
            },
            else => unreachable,
        }
    }

    fn pushRetriesDue(self: *Group) void {
        var now: ?u64 = null;
        for (self.members, 0..) |*m, ms| {
            if (m.slots.nextRetryDeadline() == null) continue;
            if (now == null) now = clock.monotonicNs();
            while (m.slots.nextRetryDue(now.?)) |e| self.pushRegister(@intCast(ms), e);
        }
    }

    // ---- delivery (porting spec §5; fuse_mainline_pools.md §3) ----

    fn deliver(self: *Group, gent: u32, from_register: bool) void {
        const m = self.memberOf(gent);
        const ent_idx = self.entIdxOf(gent);
        const hdr = self.headerOf(gent);
        // The owed stamp is the watchdog's, aged in ms: the coarse clock.
        const now = clock.monotonicCoarseNs();
        if (from_register) m.slots.noteRegisterSuccess(ent_idx);
        const unique = std.mem.readInt(u64, hdr.in_out[8..16], .little);
        var commit_id = hdr.ring_ent_in_out.commit_id;
        if (commit_id == 0) commit_id = unique;
        if (unique == 0) {
            if (commit_id != 0) {
                // The forced EIO commit is the machine's normal exit here.
                m.slots.onDeliverDegenerate(ent_idx, commit_id, now);
                slot.applyErrorHeader(hdr, 0, .IO);
                self.pushCommit(gent, commit_id);
            } else {
                self.pushRegister(gent / self.depth, ent_idx);
            }
            return;
        }
        m.slots.onDeliver(ent_idx, unique, commit_id, now);
        ring_requests.inc();
        self.extract_cells[gent].done_len = 0;
        self.held_pool[gent] = false;
        const ent = m.slots.ent(ent_idx);
        if (ent.lease.leased()) {
            // A previous lease still reads this buffer: never hand it out again.
            delivery_on_leased.fire("delivery on an ent whose payload lease is live");
            return self.failEnt(gent, .IO);
        }
        const announced: usize = hdr.ring_ent_in_out.payload_sz;
        // The pool offset law, then the direction: the kernel states a
        // zero-copied delivery in the header (`FUSE_URING_ENT_ZERO_COPY`)
        // and zero-copies READ (the slot a DEST) and WRITE (a SOURCE) only.
        if (!self.poolOffsetOk(gent)) {
            pool_offset_breach.fire("pool offset past the queue's region");
            log.err("transport: queue {d} ent {d}: pool offset {d} + payload {d} past the queue's {d}-byte region — protocol breach, the session fails", .{ m.qid, ent_idx, hdr.ring_ent_in_out.offset, self.payload_len, self.shared.pool.?.queueSpan() });
            _ = self.shared.shutdown();
            return;
        }
        pool_deliveries.inc();
        const op = (abi.decodePrefix(abi.fuse_in_header, &hdr.in_out) orelse return self.failEnt(gent, .INVAL)).op();
        ent.dir = zc.dirOf(op, hdr.ring_ent_in_out.flags);
        if (ent.dir != .none) {
            if (!self.shared.zeroCopy()) {
                // The kernel zero-copied on a queue this session created
                // copying: no slab, no slot to bridge — refuse the one request.
                pool_zc_unarmed.fire("ENT_ZERO_COPY on a session without zero-copy");
                return self.failEnt(gent, .IO);
            }
            pool_zc_deliveries.inc();
        }
        if (ent.dir == .source and announced > 0) return self.deliverPagedWrite(gent, announced);
        // A WRITE the kernel copied into the pool: hold it THERE when the
        // shape and the filesystem's gate admit it — the pool is a
        // registered buffer, so the device write reads it directly.
        if (op == .write and announced > 0 and self.tryHoldPooled(gent, announced)) return;
        // The in-payload is always in the pool buffer (a DEST slot's request
        // carries none: its header rode `op_in`).
        const win = self.poolWindow(gent);
        const capped = @min(announced, win.len);
        self.deliverParsed(gent, win[0..capped], capped, null);
    }

    /// A paged WRITE on a zero-copy slot: the bytes sit in the slot, the
    /// pool buffer holds nothing. HELD iff the shape (`zc.holdShape`)
    /// and the filesystem's pure gate say so (the lease carries the slot);
    /// else extracted at delivery (`WRITE_FIXED(slot → slab)`) and
    /// dispatched at the CQE over the bounce bytes. A held slot costs the
    /// transport nothing an extracted one does not: both stay Delivered
    /// until the commit; the held one's bridge is its device DMA instead of
    /// its bounce copy, one pend per ent like every bridge.
    fn deliverPagedWrite(self: *Group, gent: u32, announced: usize) void {
        const m = self.memberOf(gent);
        const ent_idx = self.entIdxOf(gent);
        const hdr = self.headerOf(gent);
        const ent = m.slots.ent(ent_idx);
        if (announced > self.payload_len) return self.failEnt(gent, .IO);
        const win = abi.decodePrefix(abi.fuse_write_in, &hdr.op_in) orelse return self.failEnt(gent, .INVAL);
        const hint: fsv.HoldHint = .{ .ino = std.mem.readInt(u64, hdr.in_out[16..24], .little), .offset = win.offset, .len = win.size };
        const hold = @as(usize, win.size) == announced and
            zc.holdShape(win.offset, win.size, self.shared.block_size) and
            self.shared.fs.writeHoldEligible(hint);
        if (hold) {
            if (self.tryDirectWrite(gent, hint.ino, win, false)) return;
            ent.held = true;
            self.held_len[gent] = win.size;
            const lease = slot.PayloadLease.acquireHeld(&ent.lease, self.waker(), win.size, m.qid, self.slotIdx(ent_idx), gent, self.heldFace());
            self.deliverParsed(gent, &.{}, announced, lease);
            return;
        }
        if (!self.pushBridge(gent, .{ .kind = .write_extract, .len = @intCast(announced) }, self.bounceFd(gent), self.bounceOffset(gent), false)) {
            return self.failEnt(gent, .IO);
        }
    }

    /// A WRITE delivered through the pool (no zc flag: the kernel
    /// copied the bytes into the queue's pool buffer, a registered buffer
    /// of this ring): HELD in the pool iff the shape (`zc.holdShape`) and
    /// the filesystem's gate say so — the handler then stores it by
    /// `WRITE_FIXED(device ← pool @ window)` with no daemon copy (charter
    /// §6.2 item 1's lever (b) on a copied payload), or reads the bytes in
    /// hand (never a bridge: `PayloadLease.bytes` answers `data`). False
    /// when not held: the plain lease path follows.
    fn tryHoldPooled(self: *Group, gent: u32, announced: usize) bool {
        if (self.shared.pool == null) return false;
        const m = self.memberOf(gent);
        const ent_idx = self.entIdxOf(gent);
        const hdr = self.headerOf(gent);
        const ent = m.slots.ent(ent_idx);
        const win = abi.decodePrefix(abi.fuse_write_in, &hdr.op_in) orelse return false;
        // The announced payload is the data alone (the write_in rode op_in).
        if (@as(usize, win.size) != announced) return false;
        const pool_win = self.poolWindow(gent);
        if (win.size > pool_win.len) return false;
        const hint: fsv.HoldHint = .{ .ino = std.mem.readInt(u64, hdr.in_out[16..24], .little), .offset = win.offset, .len = win.size };
        if (!zc.holdShape(win.offset, win.size, self.shared.block_size) or !self.shared.fs.writeHoldEligible(hint)) return false;
        if (self.tryDirectWrite(gent, hint.ino, win, true)) return true;
        ent.held = true;
        self.held_len[gent] = win.size;
        self.held_pool[gent] = true;
        const lease = slot.PayloadLease.acquireHeldPooled(&ent.lease, self.waker(), pool_win[0..win.size], m.qid, self.slotIdx(ent_idx), gent, self.heldFace());
        self.deliverParsed(gent, pool_win[0..announced], announced, lease);
        return true;
    }

    /// Worker-inline W1 direct WRITE: try-only `directWrite` on the filesystem,
    /// then ONE `WRITE_FIXED` bridge straight from the zc slot (`!pooled`) or
    /// registered pool buffer (`pooled`) onto this ring — zero fiber spawn,
    /// zero stack switch, zero commit-queue round trip.
    fn tryDirectWrite(self: *Group, gent: u32, ino: u64, win: abi.fuse_write_in, pooled: bool) bool {
        if (self.ring.ring.sqSpaceLeft() < zc.BRIDGE_PIECES_MAX) return false;
        const dw = self.shared.fs.directWrite(.{
            .ino = ino,
            .offset = win.offset,
            .len = win.size,
            .write_flags = win.write_flags,
            .flags = win.flags,
        }) orelse return false;
        const m = self.memberOf(gent);
        const ent_idx = self.entIdxOf(gent);
        const ent = m.slots.ent(ent_idx);
        ent.held = true;
        self.held_len[gent] = win.size;
        self.held_pool[gent] = pooled;
        if (!self.pushBridge(gent, .{ .kind = .direct_write, .len = dw.len, .write_finish = dw.finish }, dw.fd, dw.off, false)) {
            _ = dw.finish.run(.aborted);
            ent.held = false;
            self.held_pool[gent] = false;
            return false;
        }
        slot.zc_write_holds.inc();
        slot.zc_write_hold_bytes.add(win.size);
        if (!self.shared.zeroCopy()) write_window_bytes.add(win.size);
        return true;
    }

    /// The at-delivery extraction landed: the WRITE dispatches now over a
    /// lease on the bounce bytes.
    fn deliverExtracted(self: *Group, gent: u32, len: u32) void {
        const m = self.memberOf(gent);
        const ent_idx = self.entIdxOf(gent);
        if (m.slots.ent(ent_idx).owing() == null) return;
        const win = self.bounce(gent);
        self.deliverParsed(gent, win[0..len], len, null);
    }

    /// Re-run the delivery of an owing slot through the ordinary ladder
    /// (after a direct leg fell through): the header is intact.
    fn redeliver(self: *Group, gent: u32) void {
        const hdr = self.headerOf(gent);
        const win = self.poolWindow(gent);
        const capped = @min(@as(usize, hdr.ring_ent_in_out.payload_sz), win.len);
        const delivery = codec.Delivery.fromRing(&hdr.in_out, &hdr.op_in, win[0..capped], capped) catch return self.failEnt(gent, .INVAL);
        const parsed = codec.parse(delivery) catch |e| return self.failEnt(gent, codec.parseErrno(e));
        const req: fsv.Request = .{ .header = delivery.header, .op = parsed };
        const m = self.memberOf(gent);
        const ent_idx = self.entIdxOf(gent);
        const sref: slot.SlotRef = .{ .qid = m.qid, .ent_idx = self.slotIdx(ent_idx), .commit_id = m.slots.ent(ent_idx).owing().?.commit_id };
        self.dispatch(gent, req, sref, null);
    }

    /// Parse and route a delivered request. `payload` is the copyable body
    /// (the pool / bounce bytes); `payload_len` the authoritative
    /// body length (a held slot: `> payload.len`); `held` the held lease.
    fn deliverParsed(self: *Group, gent: u32, payload: []const u8, payload_len: usize, held: ?slot.PayloadLease) void {
        const m = self.memberOf(gent);
        const ent_idx = self.entIdxOf(gent);
        const hdr = self.headerOf(gent);
        const ent = m.slots.ent(ent_idx);
        const unique = std.mem.readInt(u64, hdr.in_out[8..16], .little);
        const commit_id = ent.owing().?.commit_id;
        const delivery = codec.Delivery.fromRing(&hdr.in_out, &hdr.op_in, payload, payload_len) catch {
            if (held) |l| l.release();
            return self.failEnt(gent, .INVAL);
        };
        const parsed = codec.parse(delivery) catch |e| {
            if (held) |l| l.release();
            return self.failEnt(gent, codec.parseErrno(e));
        };
        const req: fsv.Request = .{ .header = delivery.header, .op = parsed };
        const sref: slot.SlotRef = .{ .qid = m.qid, .ent_idx = self.slotIdx(ent_idx), .commit_id = commit_id };
        switch (parsed) {
            .forget => |f| {
                forget_entries.inc();
                self.shared.fs.forget(req.nodeid(), f.nlookup);
                self.autoCommit(gent, unique, commit_id);
            },
            .batch_forget => |b| {
                forget_entries.add(b.entries.len);
                for (b.entries) |e| self.shared.fs.forget(e.nodeid, e.nlookup);
                self.autoCommit(gent, unique, commit_id);
            },
            // No-reply opcodes that reached the ring: the ent must still be re-armed.
            .interrupt, .notify_reply => self.autoCommit(gent, unique, commit_id),
            .read => |in| self.dispatchRead(gent, req, in, sref),
            .lookup, .getattr => self.dispatchMeta(gent, req, sref),
            .flush => if (self.shared.flush_probed) self.dispatchFlush(gent, req, sref) else self.dispatch(gent, req, sref, null),
            .write => |w| {
                if (!self.shared.zeroCopy()) write_window_bytes.add(w.data.len);
                const lease = held orelse slot.PayloadLease.acquire(&ent.lease, w.data, self.waker());
                self.dispatch(gent, req, sref, lease);
            },
            else => self.dispatch(gent, req, sref, null),
        }
    }

    /// FORGET/BATCH_FORGET (and the other no-reply opcodes): an empty
    /// reply commits the ent right here — over the ring an ent stays in
    /// userspace until COMMIT even for a "no reply" opcode.
    fn autoCommit(self: *Group, gent: u32, unique: u64, commit_id: u64) void {
        const hdr = self.headerOf(gent);
        hdr.in_out[0..codec.OUT_HEADER_LEN].* = abi.encode(codec.okHeader(unique, 0));
        hdr.ring_ent_in_out.payload_sz = 0;
        forget_autocommits.inc();
        self.pushCommit(gent, commit_id);
    }

    /// A LOOKUP or GETATTR: the filesystem's try-only `probe_meta` answers
    /// on this thread (no handler-lane handoff, no reply wake), else the
    /// lane homed on the queue's CPU — the READ law's arms (a) and (c) for
    /// the metadata reads (decision 0003 §AB.1).
    fn dispatchMeta(self: *Group, gent: u32, req: fsv.Request, sref: slot.SlotRef) void {
        if (self.shared.fs.probeMeta(req, &self.meta_out)) |reply| {
            meta_inline_serves.inc();
            const m = self.memberOf(gent);
            const e = self.entIdxOf(gent);
            self.local_msgs[gent] = commit_queue.Msg.reply(.{ .qid = m.qid, .ent_idx = self.slotIdx(e), .commit_id = m.slots.ent(e).owing().?.commit_id }, reply);
            self.commitReady(gent, &self.local_msgs[gent], .local);
            return;
        }
        meta_inline_demotes.inc();
        self.dispatch(gent, req, sref, null);
    }

    /// A no-open FLUSH (decision 0003 §AF): close(2) waits on it, so a file
    /// holding no write custody is answered on this thread (the
    /// filesystem's try-only probe through `probe_meta`); one holding
    /// custody drains on the CPU's lane — the data class: the drain's
    /// device waits park the thread that runs it.
    fn dispatchFlush(self: *Group, gent: u32, req: fsv.Request, sref: slot.SlotRef) void {
        if (self.shared.fs.probeMeta(req, &self.meta_out)) |reply| {
            flush_inline_serves.inc();
            const m = self.memberOf(gent);
            const e = self.entIdxOf(gent);
            self.local_msgs[gent] = commit_queue.Msg.reply(.{ .qid = m.qid, .ent_idx = self.slotIdx(e), .commit_id = m.slots.ent(e).owing().?.commit_id }, reply);
            self.commitReady(gent, &self.local_msgs[gent], .local);
            return;
        }
        flush_inline_demotes.inc();
        self.dispatch(gent, req, sref, null);
    }

    /// A served READ reply: into the window (the pool buffer), or bridged
    /// through the slot (zc).
    fn commitRead(self: *Group, gent: u32, req: fsv.Request, in: abi.fuse_read_in, reply: codec.Reply) void {
        var r = codec.replyRead(req.unique(), reply.body, in.size);
        r.zero_pad = self.zeroReadTail(gent, in, r.body.len);
        const m = self.memberOf(gent);
        const e = self.entIdxOf(gent);
        const cid = m.slots.ent(e).owing().?.commit_id;
        if (self.shared.zeroCopy()) {
            // The worker's own message: a bridge parks it in `local_msgs`.
            self.local_msgs[gent] = commit_queue.Msg.reply(.{ .qid = m.qid, .ent_idx = self.slotIdx(e), .commit_id = cid }, r);
            self.commitReadyZc(gent, &self.local_msgs[gent], .local);
            return;
        }
        _ = slot.applyReply(self.headerOf(gent), self.window(gent), r);
        self.pushCommit(gent, cid);
    }

    /// A probe's fd-source serve: on a zero-copy dest slot the fd→slot
    /// bridge with the pin-release hook at its CQE (zero daemon passes);
    /// anywhere else the body is copied into the window and the hook runs
    /// at once (the copy arm, counted by the filesystem's ledger).
    fn commitReadFdSource(self: *Group, gent: u32, req: fsv.Request, in: abi.fuse_read_in, fs: fsv.FdSource) void {
        const m = self.memberOf(gent);
        const e = self.entIdxOf(gent);
        const sref: slot.SlotRef = .{ .qid = m.qid, .ent_idx = self.slotIdx(e), .commit_id = m.slots.ent(e).owing().?.commit_id };
        // A short serve (EOF inside the requested pages) takes the copy arm:
        // the fill-pool view has no zeros to bridge past its bytes.
        const served: usize = @min(fs.body.len, in.size);
        const padded = served < @min(in.size, self.payload_len);
        if (self.shared.zeroCopy() and m.slots.ent(e).dir == .dest and fs.body.len > 0 and !padded) {
            self.hooks[gent] = fs.done;
            self.local_msgs[gent] = commit_queue.Msg.fdBody(sref, codec.replyData(fs.unique, fs.body), fs.fd, fs.off);
            self.commitReadyZc(gent, &self.local_msgs[gent], .local);
            return;
        }
        const win = self.window(gent);
        const n = @min(fs.body.len, win.len);
        @memcpy(win[0..n], fs.body[0..n]);
        zc_fd_source_copies.inc();
        if (fs.done) |h| _ = h.run(true, &.{});
        self.commitRead(gent, req, in, codec.replyData(fs.unique, win[0..n]));
    }

    /// The kernel's `page_zeroing` for a short paged READ on this slot's
    /// window (`codec.readZeroTail`): under zero-copy the window IS the
    /// installed pages and no kernel copy clears them; elsewhere the copy
    /// path clears them again (idempotent). The O_DIRECT flag is the
    /// FILE's open flag, never the I/O path's: a page-cache fill of an
    /// O_DIRECT fd (an mmap fault, readahead) owes the same zeros, and a
    /// direct read's user buffer is exactly `in.size` long — the bound.
    fn zeroReadTail(self: *Group, gent: u32, in: abi.fuse_read_in, len: usize) u32 {
        return codec.readZeroTail(self.window(gent), len, in.size);
    }

    /// THE READ DISPATCH LAW at the delivery CQE: (a) the filesystem's
    /// try-only warm ladder serves inline; (b) a zc session fuses a READ at
    /// or under the ceiling onto the worker's run-queue (lever default OFF;
    /// no capacity or not zc ⇒ counted a demotion); (c) hand directly to
    /// the handler lane homed on the queue's CPU. Partition: `serves +
    /// fusions + demotes ≡ READs`. Under zc a declined probe first asks for
    /// the direct device leg.
    fn dispatchRead(self: *Group, gent: u32, req: fsv.Request, in: abi.fuse_read_in, sref: slot.SlotRef) void {
        ring_reads.inc();
        if (self.shared.test_read_zero_fill != .off and in.flags & @as(u32, @bitCast(linux.O{ .DIRECT = true })) != 0) return self.serveZeroFill(gent, req, in);
        const win = self.window(gent);
        if (self.shared.fs.probeRead(req, win)) |pr| {
            fast_dispatch_serves.inc();
            // A read the handler never sees: the atime posture notes it.
            self.shared.fs.noteRead(req);
            switch (pr) {
                .reply => |reply| self.commitRead(gent, req, in, reply),
                .fd_source => |fs| self.commitReadFdSource(gent, req, in, fs),
            }
            return;
        }
        if (self.shared.zeroCopy() and self.memberOf(gent).slots.ent(self.entIdxOf(gent)).dir == .dest) {
            if (self.shared.fs.directLeg(req)) |leg| {
                // A leg without its recheck hook is never bridged (THE LAW).
                if (leg.hook != null and leg.len > 0 and leg.len <= self.payload_len and self.pushBridge(gent, .{ .kind = .direct_leg, .len = leg.len, .hook = leg.hook }, leg.fd, leg.off, true)) {
                    fast_dispatch_demotes.inc();
                    self.shared.fs.noteRead(req);
                    return;
                }
                zc_direct_leg_fallbacks.inc();
            }
        }
        fast_dispatch_demotes.inc();
        self.dispatch(gent, req, sref, null);
    }

    /// The boundary ruler (`SQUEEZEFS_TEST_READ_ZERO_FILL`): an O_DIRECT
    /// READ answered here (a buffered READ keeps the law: the harness reads
    /// `.stats` through this path too, and the ruler's row is O_DIRECT),
    /// counted a fast-dispatch serve so the partition law closes.
    /// `prefilled` on a zc dest slot is a header-only commit of the
    /// requested length (no bytes move — the round trip alone); `bounce`,
    /// and `prefilled` wherever there is no dest slot, zero-fills the window
    /// and takes the served-READ reply path (one memory-source bridge under
    /// zc, the pool copy elsewhere).
    fn serveZeroFill(self: *Group, gent: u32, req: fsv.Request, in: abi.fuse_read_in) void {
        fast_dispatch_serves.inc();
        const n: u32 = @intCast(@min(@as(usize, in.size), self.payload_len));
        const dest_slot = self.shared.zeroCopy() and self.memberOf(gent).slots.ent(self.entIdxOf(gent)).dir == .dest;
        if (self.shared.test_read_zero_fill == .prefilled and dest_slot) return self.commitPrefilled(gent, req.unique(), n);
        const win = self.window(gent);
        const len = @min(n, win.len);
        @memset(win[0..len], 0);
        self.commitRead(gent, req, in, codec.replyData(req.unique(), win[0..len]));
    }

    /// Arm (c) and every other opcode: the lane homed on the queue's CPU.
    fn dispatch(self: *Group, gent: u32, req: fsv.Request, sref: slot.SlotRef, lease: ?slot.PayloadLease) void {
        const m = self.memberOf(gent);
        const handle: fsv.Handle = .{ .tx = self.shared.tx, .slot = .{ .ring = sref }, .unique = req.unique(), .window = self.window(gent) };
        // The worker's own lane: the handler runs on this thread (§AB.3).
        const held_write = if (lease) |l| l.held else false;
        const place = heldWritePlacement(held_write, self.held_len[gent], self.shared.block_size, self.shared.stream_lanes, self.ownLaneHasRoom());
        if (held_write and !place.own) write_spills.inc();
        if (place.spread) stream_spreads.inc();
        const cpu: ?u16 = if (self.shared.qid_is_cpu and !place.spread) m.qid else null;
        const own = if (onWorkerLane(req.op, self.shared.flush_probed, place.own)) self.lane else null;
        const first = own orelse self.shared.exec.homeLane(cpu, self.shared.nodeOf(m.qid));
        const lane = self.spawnHandler(first, .{ self.shared.fs, req, handle, lease }) orelse {
            dispatch_refused.inc();
            // Nothing is parked yet: the drop wakes nobody.
            if (lease) |l| l.release();
            self.failEnt(gent, .AGAIN);
            return;
        };
        if (lane == self.lane) {
            handler_dispatches_own.inc();
            _ = self.dispatches_own.fetchAdd(1, .monotonic);
        } else {
            handler_dispatches_foreign.inc();
            _ = self.dispatches_foreign.fetchAdd(1, .monotonic);
        }
    }

    /// A request's handler fiber on `first`; a lane at its fiber capacity
    /// hands it to the worker's own lane — whose population is one fiber per
    /// slot of this group plus the slack, and every handler there holds one
    /// of those slots (RES-18), so a slot's handler always finds room — then
    /// to the rotation. The answer is never EAGAIN while a lane has room:
    /// the kernel discards a RELEASE's answer and never re-sends it, so a
    /// refused RELEASE was a lost one (rung-10-open-count-stranded). Null =
    /// every candidate refused.
    fn spawnHandler(self: *Group, first: *exec.Lane, args: std.meta.ArgsTuple(@TypeOf(handlerMain))) ?*exec.Lane {
        const sqz = self.shared.exec;
        const g = self.shared.handler_group;
        if (sqz.spawnGroupOn(first, g, handlerMain, args)) |_| return first else |_| {}
        dispatch_fallbacks.inc();
        if (self.lane) |l| if (l != first) {
            if (sqz.spawnGroupOn(l, g, handlerMain, args)) |_| return l else |_| {}
        };
        for (0..sqz.fuseLanes().len) |_| {
            const l = sqz.homeLane(null, null);
            if (l == first) continue;
            if (sqz.spawnGroupOn(l, g, handlerMain, args)) |_| return l else |_| {}
        }
        return null;
    }

    // ---- teardown (porting spec §11.2) ----

    fn drain(self: *Group) void {
        // 1. Bridge pends die with the worker: their slots are still owed
        //    and the row-8 pass below synthesizes them.
        for (self.pends, 0..) |p, g| if (p != null) {
            const pend = self.clearPend(@intCast(g)).?;
            if (pend.kind == .lazy_extract) {
                self.extract_cells[g].res = -@as(i32, @intCast(@backingInt(linux.E.NOTCONN)));
                self.extract_cells[g].event.set(self.shared.io);
            }
            if (pend.kind == .direct_store) {
                self.store_cells[g].res = -@as(i32, @intCast(@backingInt(linux.E.NOTCONN)));
                self.store_cells[g].event.set(self.shared.io);
            }
            if (pend.hook) |h| _ = h.run(false, &.{});
            if (pend.write_finish) |wf| _ = wf.run(.io_error);
        };
        while (self.extract_inbox.tryPop()) |g| {
            self.extract_cells[g].res = -@as(i32, @intCast(@backingInt(linux.E.NOTCONN)));
            self.extract_cells[g].event.set(self.shared.io);
        }
        while (self.store_inbox.tryPop()) |g| {
            self.store_cells[g].res = -@as(i32, @intCast(@backingInt(linux.E.NOTCONN)));
            self.store_cells[g].event.set(self.shared.io);
        }
        // 2. Final messages: every published cell still queued joins the
        //    parked ones; a leased ent gets the whole-group bounded wait.
        while (self.cells.pop()) |gent| self.handleCommitCell(gent);
        self.awaitLeases();
        // 3–4. Parked and still leased ⇒ header-only EIO (never the payload,
        //    never counted as an unpark); a bridge-parked cell ⇒ its body
        //    never reached the pages: header-only EIO; every other owing
        //    slot ⇒ fail_ent.
        for (self.members, 0..) |*m, ms| {
            for (m.parked, 0..) |p, e| {
                const ent_idx: u16 = @intCast(e);
                const gent = self.gentOf(@intCast(ms), ent_idx);
                if (p) {
                    if (m.slots.ent(ent_idx).lease.tryUnpark()) {
                        slot.unparked_commits.inc();
                        m.parked[e] = false;
                        const msg = self.cells.msg(gent);
                        // A paged body would need a bridge nobody will reap: header-only.
                        if (self.shared.zeroCopy() and m.slots.ent(ent_idx).dir == .dest and msg.asReply().body.len > 0) {
                            self.failEnt(gent, .IO);
                        } else {
                            m.slots.onUnparked(ent_idx);
                            self.commitReady(gent, msg, .cell);
                            if (self.bridge_parked[gent] == .none) self.cells.recycle(gent);
                        }
                        continue;
                    }
                    self.failEnt(gent, .IO);
                    continue;
                }
                if (m.slots.ent(ent_idx).owing() != null) self.failEnt(gent, .IO);
            }
        }
        // 5. One flush for the whole drain.
        self.flushNonBlocking();
        // 6. The session may unmount now.
        self.drained.store(1, .release);
        futex.wakeAll(&self.drained);
        // 7. Residency.
        self.residency();
        // Anything still owed when residency lapsed is the honest tripwire.
        for (self.members) |*m| {
            for (m.slots.ents, 0..) |*ent, e| if (ent.owing() != null) m.slots.abandon(@intCast(e));
        }
    }

    /// ONE bounded, event-driven wait for every parked ent's lease: the
    /// drops arrive through the eventfd; budget 100 ms for the group.
    fn awaitLeases(self: *Group) void {
        const deadline = clock.monotonicNs() + DRAIN_LEASE_BUDGET_NS;
        while (true) {
            var leased_parked = false;
            for (self.members) |*m| {
                for (m.parked, 0..) |p, e| if (p and m.slots.ent(@intCast(e)).lease.leased()) {
                    leased_parked = true;
                };
            }
            if (!leased_parked) return;
            const now = clock.monotonicNs();
            if (now >= deadline) return;
            if (self.ring.isDead()) return;
            // A lease holder on this thread's lane drops it only when run.
            self.pumpLane();
            if (self.lane) |l| if (l.drivenRunnable()) continue;
            _ = self.ring.armWake();
            _ = self.armLaneWake();
            _ = self.park(deadline - now);
            self.reapQuiet();
            _ = self.ring.service();
        }
    }

    /// Reap during the drain: wakes consumed, deliveries answered ENOTCONN
    /// header-only, errors noted for the disconnect verdict, bridge/cancel
    /// CQEs dropped (their pends are gone).
    fn reapQuiet(self: *Group) void {
        var cqes: [64]uring128.Cqe32 = undefined;
        while (true) {
            const n = self.ring.ring.copyCqes(&cqes, 0) catch {
                self.ring.markDead();
                self.disconnected = true;
                return;
            };
            for (cqes[0..n]) |cqe| {
                if (self.ring.consumeWake(cqe)) {
                    self.wake_cqe_seen = true;
                    continue;
                }
                if (self.consumeLaneWake(cqe)) continue;
                if (uring128.Tag.isReserved(cqe.user_data)) continue;
                const tag = decodeTag(cqe.user_data) orelse continue;
                if (tag.gent >= self.headers.depth) continue;
                if (cqe.res < 0) {
                    cqe_errors.inc();
                    if (isDisconnect(cqe.err())) self.disconnected = true;
                    continue;
                }
                if (tag.kind != .register and tag.kind != .commit) continue;
                // A fresh delivery on a still-registered ent: ENOTCONN,
                // header-only (a leased payload is never written).
                const m = self.memberOf(tag.gent);
                const ent_idx = self.entIdxOf(tag.gent);
                const hdr = self.headerOf(tag.gent);
                const unique = std.mem.readInt(u64, hdr.in_out[8..16], .little);
                var cid = hdr.ring_ent_in_out.commit_id;
                if (cid == 0) cid = unique;
                if (cid == 0) continue;
                m.slots.onDeliver(ent_idx, unique, cid, clock.monotonicNs());
                residency_replies.inc();
                self.failEnt(tag.gent, .NOTCONN);
            }
            if (n < cqes.len) return;
        }
    }

    /// Stay resident up to 30 s answering fresh deliveries ENOTCONN, in
    /// bounded parks on this ring; exit on a disconnect, or at once when
    /// the session detached the mount lazily or found the connection held
    /// by another mount of the superblock after its own unmount (acquire
    /// pairs with `unmountDetached`'s / `endIfHeldElsewhere`'s release).
    /// The backstop lapses only when the kernel's end cannot be foreseen
    /// — a holder inside a propagated copy the detach left lazily.
    fn residency(self: *Group) void {
        const deadline = clock.monotonicNs() + RESIDENCY_NS;
        while (!self.disconnected and !self.ring.isDead() and !self.shared.detached.load(.acquire)) {
            const now = clock.monotonicNs();
            if (now >= deadline) {
                log.warn("transport: group {d}: residency backstop lapsed with {d} slot(s) owing", .{ self.index, self.owedCount() });
                return;
            }
            _ = self.ring.armWake();
            _ = self.armLaneWake();
            _ = self.park(@min(RESIDENCY_PARK_NS, deadline - now));
            self.reapQuiet();
            _ = self.ring.service();
            // The handlers keep running through the residency.
            self.pumpLane();
            while (self.cells.pop()) |gent| self.handleCommitCell(gent);
        }
    }
};

/// The group whose worker runs on this thread (null off a worker): a
/// publication from a handler on its driven lane writes no eventfd.
threadlocal var current_group: ?*Group = null;

/// Whether a request's handler may run on the worker's own lane (decision
/// 0003 §AB.3): the namespace and attribute class, and a HELD WRITE the
/// lane has room for (`own_write`: a zero-copy slot the hold gate admitted —
/// the W1 shape on a striped passthrough file, or the overlay class — with
/// room on the lane under `SQUEEZEFS_FUSE_WRITE_OWN_DEPTH`). A held write's
/// device leg is `WRITE_FIXED(slot → device)` on THIS worker's ring
/// (`storeFromForeign`): its wait parks the handler's FIBER on the store
/// cell and the CQE is this thread's own reap; every other data-device
/// wait parks the fiber too (lever (a), `nvme_dev.Device.routeWaits`), so
/// the queue's ring never stalls on a device. The rest of the data class —
/// READ, an extracted, gate-declined or spilled WRITE, the syncs, RELEASE
/// (a close drains the file's write-back), a truncating SETATTR / OPEN /
/// CREATE, FALLOCATE, COPY_FILE_RANGE, LSEEK, IOCTL, POLL, the locks, BMAP,
/// the forgets (an eviction reclaims), and a FLUSH its session
/// probes (`Shared.flush_probed`) — stays on the CPU's handler lane:
/// measured there, not here (rung-10-write-lane measured the held class;
/// the wider class is its own A/B).
pub fn onWorkerLane(op: codec.Request, flush_probed: bool, own_write: bool) bool {
    const o_trunc: u32 = @bitCast(linux.O{ .TRUNC = true });
    return switch (op) {
        .lookup, .getattr, .readlink, .symlink, .mknod, .mkdir, .unlink, .rmdir, .rename, .rename2, .link => true,
        .statfs, .access, .setxattr, .getxattr, .listxattr, .removexattr => true,
        .flush => !flush_probed,
        .opendir, .readdir, .readdirplus, .releasedir => true,
        .setattr => |s| s.valid & abi.FATTR_SIZE == 0,
        .open => |o| o.flags & o_trunc == 0,
        .create => |c| c.flags & o_trunc == 0,
        .write => own_write,
        else => false,
    };
}

/// The handler fiber: the filesystem answers the handle exactly once.
fn handlerMain(fs: fsv.Filesystem, req: fsv.Request, handle: fsv.Handle, lease: ?slot.PayloadLease) void {
    fs.dispatch(req, handle, lease);
}

// ---------------------------------------------------------------------------
// Tests: the SQE bytes and the tag space (the live transport is
// `session.zig`'s).
// ---------------------------------------------------------------------------

const testing = std.testing;

test "bridge SQE bytes: READ_FIXED(fd → slot) and WRITE_FIXED(slot → fd) carry the slot index, the file offset and the slot's byte offset in `addr`, under the bridge tag" {
    var sqe: uring128.Sqe128 = undefined;
    prepBridgeFetch(&sqe, 9, 8192, 4096, 5, 11, 0);
    try testing.expectEqual(linux.IORING_OP.READ_FIXED, sqe.opcode);
    try testing.expectEqual(@as(i32, 9), sqe.fd);
    try testing.expectEqual(@as(u64, 8192), sqe.off);
    try testing.expectEqual(@as(u32, 4096), sqe.len);
    try testing.expectEqual(@as(u16, 5), sqe.buf_index);
    try testing.expectEqual(@as(u64, 0), sqe.addr);
    try testing.expectEqual(tagOf(.bridge, 11), sqe.user_data);

    prepBridgeStore(&sqe, 9, 16384, 4096, 6, 12, 0);
    try testing.expectEqual(linux.IORING_OP.WRITE_FIXED, sqe.opcode);
    try testing.expectEqual(@as(u64, 16384), sqe.off);
    try testing.expectEqual(@as(u16, 6), sqe.buf_index);
    try testing.expectEqual(tagOf(.bridge, 12), sqe.user_data);
    // A piece: the slot's byte offset rides `addr`, the file offset advances with it, the tag is the bridge's.
    prepBridgeStore(&sqe, 9, 16384 + (1020 << 10), 4096, 6, 12, 1020 << 10);
    try testing.expectEqual(@as(u64, 1020 << 10), sqe.addr);
    try testing.expectEqual(@as(u64, 16384 + (1020 << 10)), sqe.off);
    try testing.expectEqual(tagOf(.bridge, 12), sqe.user_data);
}

test "the uring command SQE bytes (uapi 7.46): every command is URING_CMD on fixed file 0; ADD_QUEUE is cmd_op 3 with the zero-copy bit in flags at +48 and no FIXED flag; ADD_BUFPOOL is cmd_op 4 with uaddr at +72, len at +80, reserved 0 at +84, IORING_URING_CMD_FIXED at +28 and buf_index 0; a REGISTER carries the header iovec pair (payload {NULL, 0}), FIXED + buf_index 0 and ent_zero_copy_buf_index at +72 = 1 + ent on a zc queue; a COMMIT carries FIXED + buf_index 0 with commit_id at +56; the slot and table laws" {
    var sqe: uring128.Sqe128 = undefined;
    const raw: *[128]u8 = @ptrCast(&sqe);
    prepAddQueue(&sqe, 9, true);
    try testing.expectEqual(@as(u8, @backingInt(linux.IORING_OP.URING_CMD)), raw[0]);
    try testing.expect(raw[1] & linux.IOSQE_FIXED_FILE != 0);
    try testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, raw[4..8], .little));
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, raw[8..12], .little));
    try testing.expectEqual(abi.FUSE_URING_ADD_QUEUE_ZERO_COPY, std.mem.readInt(u64, raw[48..56], .little));
    try testing.expectEqual(@as(u16, 9), std.mem.readInt(u16, raw[64..66], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, raw[28..32], .little));
    for (raw[66..128]) |b| try testing.expectEqual(@as(u8, 0), b);
    try testing.expectEqual(tagOf(.setup, 0), sqe.user_data);
    prepAddQueue(&sqe, 9, false);
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, raw[48..56], .little));
    var region: [8192]u8 align(4096) = undefined;
    prepAddBufpool(&sqe, 9, &region);
    try testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, raw[8..12], .little));
    try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, raw[48..56], .little));
    try testing.expectEqual(@intFromPtr(&region), std.mem.readInt(u64, raw[72..80], .little));
    try testing.expectEqual(@as(u32, 8192), std.mem.readInt(u32, raw[80..84], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, raw[84..88], .little));
    try testing.expectEqual(abi.IORING_URING_CMD_FIXED, std.mem.readInt(u32, raw[28..32], .little));
    try testing.expectEqual(Pool.POOL_INDEX, std.mem.readInt(u16, raw[40..42], .little));
    try testing.expectEqual(tagOf(.setup, 1), sqe.user_data);
    var hdr: abi.fuse_uring_req_header = abi.zeroed(abi.fuse_uring_req_header);
    const iovs: [2]RegIov = .{ .{ .base = @ptrCast(&hdr), .len = 288 }, .{ .base = null, .len = 0 } };
    prepRegister(&sqe, 9, &iovs, zcSlotOf(5), 3);
    try testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, raw[8..12], .little));
    try testing.expectEqual(@intFromPtr(&iovs), std.mem.readInt(u64, raw[16..24], .little));
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, raw[24..28], .little));
    try testing.expectEqual(abi.IORING_URING_CMD_FIXED, std.mem.readInt(u32, raw[28..32], .little));
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, raw[40..42], .little));
    try testing.expectEqual(@as(u16, 9), std.mem.readInt(u16, raw[64..66], .little));
    // The command's padding (+66..+72): zero.
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, raw[66..70], .little));
    try testing.expectEqual(@as(u16, 6), std.mem.readInt(u16, raw[72..74], .little));
    for (raw[74..128]) |b| try testing.expectEqual(@as(u8, 0), b);
    try testing.expectEqual(tagOf(.register, 3), sqe.user_data);
    // The iovec pair's second entry is {NULL, 0} on the wire.
    const iov_bytes: *const [32]u8 = @ptrCast(&iovs);
    for (iov_bytes[16..32]) |b| try testing.expectEqual(@as(u8, 0), b);
    prepCommit(&sqe, 9, 0x77, 3);
    try testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, raw[8..12], .little));
    try testing.expectEqual(@as(u64, 0x77), std.mem.readInt(u64, raw[56..64], .little));
    try testing.expectEqual(abi.IORING_URING_CMD_FIXED, std.mem.readInt(u32, raw[28..32], .little));
    try testing.expectEqual(@as(u16, 0), std.mem.readInt(u16, raw[40..42], .little));
    for (raw[66..128]) |b| try testing.expectEqual(@as(u8, 0), b);
    try testing.expectEqual(tagOf(.commit, 3), sqe.user_data);
    // The slot law: the pool at 0 shifts every zc slot by one.
    try testing.expectEqual(@as(u16, 1), zcSlotOf(0));
    try testing.expectEqual(@as(u16, 32), zcSlotOf(31));
    try testing.expectEqual(@as(u32, 33), tableSlots(true, 32));
    try testing.expectEqual(@as(u32, 1), tableSlots(false, 32));
}

test "headers: page-granular span, ent i at base + i × 288" {
    var h = try Headers.init(5, 4096);
    defer h.deinit();
    try testing.expectEqual(@as(usize, 4096), h.span.len);
    try testing.expectEqual(@intFromPtr(h.span.ptr) + 4 * 288, @intFromPtr(h.at(4)));
    h.at(3).ring_ent_in_out.payload_sz = 77;
    try testing.expectEqual(@as(u32, 77), std.mem.readInt(u32, h.span[3 * 288 + 256 + 16 ..][0..4], .little));
}

test "the pool: one span, a queue's region at qid × depth × payload_sz, a window at the header's offset within it, null past the region; offsets on the payload_sz grid are the boundaries" {
    var p = try Pool.init(3, 4, 8192);
    defer p.deinit();
    try testing.expectEqual(@as(u64, 3 * 4 * 8192), p.bytes());
    try testing.expectEqual(@as(usize, 4 * 8192), p.queueSpan());
    try testing.expectEqual(@intFromPtr(p.span.ptr) + 2 * 4 * 8192, @intFromPtr(p.queueRegion(2).ptr));
    const w = p.window(2, 8192, 8192).?;
    try testing.expectEqual(@intFromPtr(p.queueRegion(2).ptr) + 8192, @intFromPtr(w.ptr));
    w[0] = 0x5A;
    try testing.expectEqual(@as(u8, 0x5A), p.span[2 * 4 * 8192 + 8192]);
    try testing.expect(p.window(2, 3 * 8192, 8192) != null);
    try testing.expect(p.window(2, 4 * 8192, 8192) == null);
    try testing.expect(p.window(2, 3 * 8192 + 1, 8192) == null);
    try testing.expect(p.onBoundary(0) and p.onBoundary(3 * 8192) and !p.onBoundary(4096));
}

test "tags: every op kind round-trips for ents 0, 1, 31, 255 and 16383; the wake/reserved values and a foreign kind decode to null (the unknown-tag tripwire's input)" {
    for ([_]OpKind{ .register, .commit, .bridge, .cancel, .setup }) |k| {
        for ([_]u32{ 0, 1, 31, 255, 16383 }) |g| {
            const d = decodeTag(tagOf(k, g)).?;
            try testing.expectEqual(k, d.kind);
            try testing.expectEqual(g, d.gent);
        }
    }
    try testing.expect(decodeTag(0) == null);
    try testing.expect(decodeTag((uring128.Tag{ .kind = 9, .a = 1, .b = 0, .c = 0 }).pack()) == null);
    try testing.expect(uring128.Tag.isReserved(ring_park.wake_ud));
    try testing.expect(isDisconnect(.NOTCONN) and isDisconnect(.NODEV) and !isDisconnect(.AGAIN));
}

test "the own-lane knee is a queue's: one ring takes it whole, two rings split it ceil-wise (8 → 4, 7 → 4, 1 → 1), 0 stays unbounded" {
    try testing.expectEqual(@as(u32, 8), Group.ownDepthShare(8, 1));
    try testing.expectEqual(@as(u32, 4), Group.ownDepthShare(8, 2));
    try testing.expectEqual(@as(u32, 4), Group.ownDepthShare(7, 2));
    try testing.expectEqual(@as(u32, 1), Group.ownDepthShare(1, 2));
    try testing.expectEqual(@as(u32, 0), Group.ownDepthShare(0, 2));
    try testing.expectEqual(@as(u32, 0), Group.ownDepthShare(0, 1));
}

test "a held write's placement (SQUEEZEFS_FUSE_STREAM_LANES): the overlay class (> block/8) spreads over the node's lanes when it spills under `node`, always under `node_only` (never the own lane), never under `cpu`; the W1 class (≤ block/8) and an unheld write never spread; the own-depth share decides `own` unless the class is barred" {
    const block: u64 = 4 << 20;
    const mib: u32 = 1 << 20;
    const w1: u32 = 512 << 10;
    const P = Group.Placement;
    // The control arm: today's placement.
    try testing.expectEqual(P{ .own = true, .spread = false }, Group.heldWritePlacement(true, mib, block, .cpu, true));
    try testing.expectEqual(P{ .own = false, .spread = false }, Group.heldWritePlacement(true, mib, block, .cpu, false));
    // `node`: the own share first, the node's lanes for the spill.
    try testing.expectEqual(P{ .own = true, .spread = false }, Group.heldWritePlacement(true, mib, block, .node, true));
    try testing.expectEqual(P{ .own = false, .spread = true }, Group.heldWritePlacement(true, mib, block, .node, false));
    try testing.expectEqual(P{ .own = false, .spread = true }, Group.heldWritePlacement(true, w1 + 4096, block, .node, false));
    // `node_only`: the streaming class never takes the worker's lane.
    try testing.expectEqual(P{ .own = false, .spread = true }, Group.heldWritePlacement(true, mib, block, .node_only, true));
    try testing.expectEqual(P{ .own = false, .spread = true }, Group.heldWritePlacement(true, mib, block, .node_only, false));
    // `own`: the streaming class takes the worker's lane whatever the share; the share still rules W1.
    try testing.expectEqual(P{ .own = true, .spread = false }, Group.heldWritePlacement(true, mib, block, .own, false));
    try testing.expectEqual(P{ .own = true, .spread = false }, Group.heldWritePlacement(true, mib, block, .own, true));
    try testing.expectEqual(P{ .own = false, .spread = false }, Group.heldWritePlacement(true, w1, block, .own, false));
    // W1 (at the line and under it) keeps the CPU lane under every arm.
    for ([_]Shared.StreamLanes{ .cpu, .node, .node_only, .own }) |arm| {
        try testing.expectEqual(P{ .own = true, .spread = false }, Group.heldWritePlacement(true, w1, block, arm, true));
        try testing.expectEqual(P{ .own = false, .spread = false }, Group.heldWritePlacement(true, 4096, block, arm, false));
    }
    // An unheld write (extracted at delivery): the data class, never own, never spread.
    try testing.expectEqual(P{ .own = false, .spread = false }, Group.heldWritePlacement(false, mib, block, .node_only, true));
}

test "the owed spin's budget: no slept measurement ⇒ park; no caught one ⇒ the probe spins to the slept RTO; else 2·W where W = slept − caught, only while the landing is predicted inside it, and until one wake past the landing (never the caught RTO: a stable device collapses it onto the landing); the horizon names which owed completion is still the spin's" {
    const B = Group.owedSpinBudget;
    const P = Group.Prediction;
    // Nothing measured: the first parks measure.
    try testing.expectEqual(@as(u64, 0), B(1_000, 900, null, null));
    try testing.expectEqual(@as(u64, 0), Group.spinHorizon(null, null));
    // The probe: a slept predictor alone spins to its RTO (born 900 + rto 24 000 − now 1 000).
    try testing.expectEqual(@as(u64, 23_900), B(1_000, 900, null, P{ .srtt = 12_000, .rto = 24_000 }));
    try testing.expectEqual(@as(u64, 0), B(30_000, 900, null, P{ .srtt = 12_000, .rto = 24_000 }));
    try testing.expectEqual(@as(u64, 24_000), Group.spinHorizon(null, P{ .srtt = 12_000, .rto = 24_000 }));
    // RAM device: caught 8 µs, slept 12 µs ⇒ W 4 µs, bound 8 µs; born 2 µs ago, landing in 6 ⇒ spin
    // to the bound (8 µs; landing + W would be 10). The caught RTO plays no part: here it is a
    // converged 8 µs that would have ended the spin ON the landing.
    const ram_a = P{ .srtt = 8_000, .rto = 8_000 };
    const ram_s = P{ .srtt = 12_000, .rto = 24_000 };
    try testing.expectEqual(@as(u64, 8_000), B(12_000, 10_000, ram_a, ram_s));
    // Born 7 µs ago: landing in 1 µs ⇒ spin to landing + W (5 µs), inside the bound.
    try testing.expectEqual(@as(u64, 5_000), B(17_000, 10_000, ram_a, ram_s));
    // Born 13 µs ago: one wake past the landing — late is the park's.
    try testing.expectEqual(@as(u64, 0), B(23_000, 10_000, ram_a, ram_s));
    try testing.expectEqual(@as(u64, 12_000), Group.spinHorizon(ram_a, ram_s));
    // An SSD: caught 80 µs against a 5 µs wake ⇒ the landing is 70 µs past the 10 µs bound: no spin.
    try testing.expectEqual(@as(u64, 0), B(10_000, 10_000, P{ .srtt = 80_000, .rto = 100_000 }, P{ .srtt = 85_000, .rto = 110_000 }));
    // …until it is within the bound (born 72 µs ago: landing in 8 ⇒ spin to the bound, 10).
    try testing.expectEqual(@as(u64, 10_000), B(82_000, 10_000, P{ .srtt = 80_000, .rto = 100_000 }, P{ .srtt = 85_000, .rto = 110_000 }));
    // No measured wake (slept ≤ caught): a spin saves nothing.
    try testing.expectEqual(@as(u64, 0), B(12_000, 10_000, ram_a, P{ .srtt = 8_000, .rto = 9_000 }));
}

test "the tick's re-check: on a DEFER_TASKRUN ring a completion in the CQ at a -ETIME verdict that was empty at the park is a lost wake; a CQ that already held work at the park, or a posture whose CQ moves outside the worker's enters, classes nothing lost (late, counted beside)" {
    try testing.expectEqual(@as(u32, 0), Group.tickLostCqes(true, 0, 0));
    try testing.expectEqual(@as(u32, 2), Group.tickLostCqes(true, 0, 2));
    try testing.expectEqual(@as(u32, 0), Group.tickLostCqes(true, 1, 3));
    try testing.expectEqual(@as(u32, 0), Group.tickLostCqes(false, 0, 2));
}

test "the commit-batch histogram buckets: 1–8 exact, ≤ 16, ≤ 32, > 32" {
    const before = commit_batch_flushes.load();
    const snap = blk: {
        var s: [commit_batch_labels.len]u64 = undefined;
        for (&s, 0..) |*v, i| v.* = commit_batch[i].load(.monotonic);
        break :blk s;
    };
    noteCommitBatch(0);
    noteCommitBatch(1);
    noteCommitBatch(8);
    noteCommitBatch(9);
    noteCommitBatch(16);
    noteCommitBatch(17);
    noteCommitBatch(32);
    noteCommitBatch(33);
    try testing.expectEqual(before + 7, commit_batch_flushes.load());
    try testing.expectEqual(snap[0] + 1, commit_batch[0].load(.monotonic));
    try testing.expectEqual(snap[7] + 1, commit_batch[7].load(.monotonic));
    try testing.expectEqual(snap[8] + 2, commit_batch[8].load(.monotonic));
    try testing.expectEqual(snap[9] + 2, commit_batch[9].load(.monotonic));
    try testing.expectEqual(snap[10] + 1, commit_batch[10].load(.monotonic));
}

test "the zc bounce slab: one memfd per queue mapped in place — windows at (qid × depth + ent) × stride in one VA span, a queue's fd face at ent × stride, no two queues share a file (an extraction is a shmem write under the file's inode lock)" {
    var s = try Slab.init(testing.allocator, 3, 4, 8192 + 100);
    defer s.deinit();
    try testing.expectEqual(@as(usize, 12288), s.stride);
    try testing.expectEqual(@as(usize, 12288 * 12), s.base.len);
    try testing.expectEqual(@as(u64, 12288 * 9), s.offsetOf(2, 1));
    // The queue's fd face sees a VA write (a staged reply body)…
    s.window(2, 1, 16)[0] = 0xAB;
    var byte: [1]u8 = .{0};
    try testing.expectEqual(@as(usize, 1), linux.pread(s.fdOf(2), &byte, 1, @intCast(s.fdOffsetOf(1))));
    try testing.expectEqual(@as(u8, 0xAB), byte[0]);
    // …and the VA sees a write through the fd face (an extraction).
    const v: [1]u8 = .{0xCD};
    try testing.expectEqual(@as(usize, 1), linux.pwrite(s.fdOf(0), &v, 1, @intCast(s.fdOffsetOf(3))));
    try testing.expectEqual(@as(u8, 0xCD), s.window(0, 3, 1)[0]);
    var inos: [3]u64 = undefined;
    for (&inos, 0..) |*ino, q| {
        var st: linux.Statx = undefined;
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(s.fdOf(@intCast(q)), "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)));
        ino.* = st.ino;
    }
    try testing.expect(inos[0] != inos[1] and inos[1] != inos[2] and inos[0] != inos[2]);
}
