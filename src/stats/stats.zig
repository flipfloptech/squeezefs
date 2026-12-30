//! The `.stats` surface (charter §10; `docs/porting/stats_cli.md` §1.4):
//! ONE comptime-composed JSON aggregator over every instrument family in
//! the daemon, rendered as one document the `.stats` inode serves, the
//! SIGUSR1 dump logs family by family, and `bench`/`umount`/the smoke read
//! name-keyed.
//!
//! Three laws (§7 Q1/Q4):
//!   - every family is ALWAYS present and zero-valued when its mechanism is
//!     inert (a consumer never has to know a posture to find a key); the
//!     ONE exception is `SQUEEZEFS_OP_PROFILE`'s armed-only phase family,
//!     whose knob doc promises a byte-identical disarmed surface;
//!   - the writers are GENERATED from the modules' `stats` namespaces
//!     (`counters.writeNamespaceJson`): a counter declared is a counter
//!     exported, and `tests/rails.zig` refuses a counter-bearing module that
//!     is not in `sources`/`covered` below;
//!   - the payload streams through ONE `std.Io.Writer` into ONE allocation
//!     sized from the previous render (`Renderer`) — never a value tree.
//!
//! Gauge NAMES stay their modules' (`transport_*`, `meta_kv_*`, `read_*`,
//! `write_pipeline_*`, …): the smoke's reads are name-keyed, not path-keyed.
//! Linux-only families render `{}` off Linux (the daemon is Linux-only; the
//! portable tests pin the schema, the order and the allocation law).

const std = @import("std");
const builtin = @import("builtin");
const is_linux = builtin.os.tag == .linux;
const Io = std.Io;
const Writer = Io.Writer;
const Allocator = std.mem.Allocator;

const counters = @import("../core/counters.zig");
const knobs = @import("../core/knobs.zig");
const clock = @import("../core/clock.zig");
const log = @import("../core/log.zig");
const testkit = @import("../core/testkit.zig");
const sync = @import("../sync/sync.zig");
// ---- the families' modules ----
const session = if (is_linux) @import("../fuse/transport/session.zig") else struct {};
const slot = @import("../fuse/transport/slot.zig");
const worker = if (is_linux) @import("../fuse/transport/worker.zig") else struct {};
const plane_mod = if (is_linux) @import("../data/plane.zig") else struct {};
const transform = @import("../data/transform.zig");
const write_seams = @import("../data/write_seams.zig");
const write_admit = @import("../data/write_admit.zig");
const read_path = @import("../data/read_path.zig");
const block_alloc = @import("../data/block_alloc.zig");
const reclaim = @import("../data/reclaim.zig");
const write_pipeline = @import("../data/write_pipeline.zig");
const backend = if (is_linux) @import("../meta/backend.zig") else struct {};
const meta_set = if (is_linux) @import("../meta/meta_set.zig") else struct {};
const routing_stats = @import("../meta/routing/stats.zig");
const journal_lane = if (is_linux) @import("../meta/journal_lane.zig") else struct {};
const device_loader = if (is_linux) @import("../meta/device_loader.zig") else struct {};
const checkpoint = @import("../meta/checkpoint.zig");
const node_cache = @import("../meta/node_cache.zig");
const tree = @import("../meta/tree.zig");
const smo = @import("../meta/smo.zig");
const leaf_merge = @import("../meta/leaf_merge.zig");
const alloc_ext = @import("../meta/alloc_ext.zig");
const journal = @import("../meta/journal.zig");
const ledger = @import("../meta/ledger.zig");
const record = @import("../meta/record.zig");
const key = @import("../meta/key.zig");
const tx = @import("../meta/tx.zig");
const economy = @import("../meta/economy.zig");
const inos = @import("../meta/inos.zig");
const dlm = @import("../meta/dlm.zig");
const heap_law = @import("../meta/heap_law.zig");
const node = @import("../meta/node.zig");
const node_snapshot = @import("../meta/node_snapshot.zig");
const node_state_core = @import("../meta/node_state_core.zig");
const fsync_marks = @import("../meta/fsync_marks.zig");
const guard = @import("../meta/guard.zig");
const sym = @import("../meta/sym.zig");
const sym_planes = @import("../data/sym_planes.zig");
const lifecycle = @import("../fuse/handler/lifecycle.zig");
const op_guard = @import("../fuse/handler/op_guard.zig");
const lock_service = @import("../locks/service.zig");
const open_table = @import("../fuse/handler/open_table.zig");
const watchdog = @import("../fuse/handler/watchdog.zig");
const kv_fs = @import("../fuse/handler/kv_fs.zig");
const kv_fs_stripes = @import("../fuse/handler/kv_fs_stripes.zig");
const virtual_inodes = @import("../fuse/handler/virtual_inodes.zig");
const move_gate = @import("../fuse/handler/move_gate.zig");
const op_trace = @import("../fuse/handler/op_trace.zig");
const codec = @import("../fuse/codec.zig");
const exec_stats = @import("../exec/stats.zig");
const placement = @import("../exec/placement.zig");
const cpu_class = @import("../exec/cpu_class.zig");
const sqz_io = if (is_linux) @import("../exec/sqz_io.zig") else struct {};
const tick = @import("../sync/tick.zig");
const arc_swap = @import("../sync/arc_swap.zig");
const lock_order = @import("../sync/lock_order.zig");
const uring_fs = if (is_linux) @import("../io/uring_fs.zig") else struct {};
const nvme_derive = @import("../io/nvme_derive.zig");
const mem_budget = @import("../mem/budget.zig");
const wire_stats = @import("../wire/stats.zig");
const ipc = @import("../ipc/ipc.zig");
const ipc_host_stats = @import("../ipc/host/stats.zig");
// @anchor:ops_fsck_stats — fsck C1–C17 + the scrub + the repair engine.
const fsck_mod = @import("../ops/fsck.zig");
// @anchor:ops_jobs_stats — the job fabric, the lifecycle/mover, defrag.
const jobs_stats = @import("../ops/jobs/stats.zig");
const lifecycle_stats = @import("../ops/lifecycle/stats.zig");
const defrag_metrics = @import("../ops/defrag/metrics.zig");
const nvmet_stats = @import("../ops/nvmet/stats.zig");
const nvmet_initiator = if (is_linux) @import("../ops/nvmet/initiator.zig") else struct {};
const nvmet_mount_fabric = if (is_linux) @import("../ops/nvmet/mount_fabric.zig") else struct {};
const zcrx_stats = @import("../ops/zcrx/stats.zig");
const quota_types = @import("../meta/quota/types.zig");

pub const Error = Writer.Error;

// ---------------------------------------------------------------------------
// The inode's own instruments (§5.2).
// ---------------------------------------------------------------------------

pub const stats = struct {
    /// `stats_builds`: payloads rendered (every `.stats`/`.config`/`.trace`
    /// lookup and every SIGUSR1 dump).
    pub var stats_builds: counters.ShardedCounter = .{};
    /// The largest payload rendered so far (the registry cap's WHY is
    /// stated against the field-measured ≈ 72 KiB; this is the live figure).
    pub var stats_build_bytes_max: counters.Gauge = .{};
    /// Renders whose capacity hint was too small (one extra allocation).
    pub var stats_build_regrows: counters.ShardedCounter = .{};
};

// ---------------------------------------------------------------------------
// Sources: the instance-bound families (a module-level family needs none).
// ---------------------------------------------------------------------------

pub const Build = struct {
    train: []const u8 = "",
    commit: []const u8 = "",
    profile: []const u8 = "",
};

pub const Mount = struct {
    uid: u32 = 0,
    gid: u32 = 0,
    /// The daemon's pid: what `squeezefs umount` signals so the daemon's
    /// own orderly teardown runs the unmount (charter §4 "Teardown").
    pid: u32 = 0,
    mountpoint: []const u8 = "",
    /// The kernel's id of the mount the daemon made (0 until the session
    /// is up, or when the mount table was unreadable): how `squeezefs
    /// umount` tells the daemon's own mount from a bind or a moved
    /// mountpoint of the same superblock, which it detaches without
    /// signalling.
    mount_id: u64 = 0,
    sqmeta_uri: []const u8 = "",
    sqdata_uri: []const u8 = "",
    read_only: bool = false,
    writeback: bool = false,
    direct_device_true: bool = false,
    /// `-o interception`: the client bypass's session host is armed.
    interception: bool = false,
    /// The cluster wire's advertised endpoint (`host:port`); empty on a
    /// mount with no listener (e.g. a `-o ro` reader mount).
    wire_endpoint: []const u8 = "",
};

/// Who answers `flock` and `fcntl` on this mount (decision 0005), as `status`
/// says it. One writer, the mount's bring-up.
pub const LockPosture = struct {
    state: std.atomic.Value(State) = .init(.kernel),
    text: [256]u8 = undefined,
    len: usize = 0,

    pub const State = enum(u8) { kernel, served, refused };

    pub fn serve(self: *LockPosture) void {
        self.state.store(.served, .release);
    }

    /// Every lock call fails; `why` (`{f}`) is what the mount lacks.
    pub fn refuse(self: *LockPosture, why: anytype) void {
        std.debug.assert(self.state.load(.monotonic) != .refused);
        var w: Writer = .fixed(&self.text);
        w.print("{f}", .{why}) catch {}; // cut at the buffer
        self.len = w.end;
        // Release pairs with `missing`'s acquire: the text is whole.
        self.state.store(.refused, .release);
    }

    /// Empty unless refused.
    pub fn missing(self: *const LockPosture) []const u8 {
        return if (self.state.load(.acquire) == .refused) self.text[0..self.len] else "";
    }
};

/// The key census (VAL-7a): the stores' live key sets, written only when
/// `SQUEEZEFS_STATS_KEY_CENSUS` is armed. A typed seam the data plane
/// binds; unbound, the census keys render present-and-empty (so an
/// operator can always key on them).
pub const KeyCensus = struct {
    ctx: *anyopaque,
    write: *const fn (ctx: *anyopaque, w: *Writer) Error!void,
};

pub const Sources = struct {
    build: Build = .{},
    mount: Mount = .{},
    locks: ?*const LockPosture = null,
    /// The process environment: the key-census knob is read LIVE per
    /// render (§1.4 — a `.stats` build is cold, never an op) and the A/B
    /// levers in force are listed.
    env: ?*const std.process.Environ.Map = null,
    session: if (is_linux) ?*session.Session else ?*void = null,
    plane: if (is_linux) ?*plane_mod.DataPlane else ?*void = null,
    sqz: if (is_linux) ?*sqz_io.SqzIo else ?*void = null,
    /// The metadata set (every member's per-volume families ride it).
    backend: if (is_linux) ?*meta_set.MetaSet else ?*void = null,
    /// The cluster wire plane (the listener, the shard or the member).
    wire: if (is_linux) ?*sym.wire_plane.WirePlane else ?*void = null,
    /// A `-o ro` reader's plane (the token client or the quiescent reader).
    reader: if (is_linux) ?*sym.reader_plane.ReaderPlane else ?*void = null,
    /// The daemon-owned fabric associations (`mount_fabric.Plan`): the
    /// `fabric_daemon_bound` rows of the nvmet family.
    fabric: if (is_linux) ?*const nvmet_mount_fabric.Plan else ?*void = null,
    /// The data namespaces' fence (decision 0003 §DJ): the `data_pr` rows
    /// of the nvmet family.
    data_fence: if (is_linux) ?*guard.data_fence.DataFence else ?*void = null,
    key_census: ?KeyCensus = null,
    /// The CPU census as the sampler last published it (`Renderer.sample`;
    /// the render reads it, never walks `/proc` itself — decision 0003
    /// §CC.1). Zeros before the first sample (every family stays present).
    cpu: *const SampledCpu = &zero_cpu,
    /// The allocator and `Io` of the `/proc/self/task` walk: the sampler's,
    /// on the budget's thread; absent ⇒ the sample stays zero.
    gpa: ?Allocator = null,
    io: ?Io = null,

    pub fn keyCensusArmed(self: *const Sources) bool {
        const env = self.env orelse return false;
        return knobs.boolKnob("SQUEEZEFS_STATS_KEY_CENSUS", env);
    }
};

const zero_cpu: SampledCpu = .{};

/// The CPU census, published by ONE writer (the sampler) to any number of
/// concurrent readers (the renders) through a seqlock: the writer bumps
/// `seq` to odd, writes the sample, bumps it to even; a reader accepts a
/// copy only when `seq` read even before and unchanged after. Σ classes ≤
/// total holds for every accepted copy because it held for the write
/// (`sampled_model.zig` proves the pairing and that a reader skipping the
/// second read accepts a torn copy).
pub const SampledCpu = struct {
    seq: std.atomic.Value(u32) = .init(0),
    sample: cpu_class.Sample = .{ .total_ns = 0, .by_class = @splat(0) },
    /// `clock.monotonicNs()` of the last publish (0 = none): the age the
    /// document prints beside the census (§CC.6).
    at_ns: std.atomic.Value(u64) = .init(0),

    /// Milliseconds since the last publish; 0 before the first.
    pub fn ageMs(self: *const SampledCpu) u64 {
        const at = self.at_ns.load(.monotonic);
        return if (at == 0) 0 else (clock.monotonicNs() -| at) / std.time.ns_per_ms;
    }

    pub fn publish(self: *SampledCpu, s: cpu_class.Sample) void {
        self.at_ns.store(clock.monotonicNs(), .monotonic);
        const open = self.seq.load(.monotonic) + 1;
        // seq_cst: the odd word is ordered before every field store, so a
        // reader's even `before` and equal re-read bracket no field write
        // (the model's one-action-per-step words).
        self.seq.store(open, .seq_cst);
        @atomicStore(u64, &self.sample.total_ns, s.total_ns, .monotonic);
        for (&self.sample.by_class, s.by_class) |*dst, v| @atomicStore(u64, dst, v, .monotonic);
        // seq_cst pairs with the reader's re-read: the even word follows
        // every field store.
        self.seq.store(open + 1, .seq_cst);
    }

    pub fn read(self: *const SampledCpu) cpu_class.Sample {
        while (true) {
            // seq_cst pairs with `publish`'s stores: a field loaded after
            // an even `before` and before an equal re-read is the write's.
            const before = self.seq.load(.seq_cst);
            if (before & 1 != 0) {
                std.atomic.spinLoopHint();
                continue;
            }
            var copy: cpu_class.Sample = .{ .total_ns = @atomicLoad(u64, &self.sample.total_ns, .monotonic), .by_class = undefined };
            for (&copy.by_class, 0..) |*dst, i| dst.* = @atomicLoad(u64, &self.sample.by_class[i], .monotonic);
            if (self.seq.load(.seq_cst) == before) return copy;
        }
    }
};

// ---------------------------------------------------------------------------
// The registry: top-level families in the schema's order.
// ---------------------------------------------------------------------------

pub const Family = struct {
    name: []const u8,
    write: *const fn (*Sources, *Writer) Error!void,
};

/// The schema's top-level order (§1.4 PORT schema). `daemon` is LAST: the
/// SIGUSR1 dump logs one line per family and the smoke awaits the daemon
/// line as the completion mark.
pub const families = [_]Family{
    .{ .name = "build", .write = writeBuild },
    .{ .name = "mount", .write = writeMount },
    .{ .name = "stats_key_census", .write = writeKeyCensusFlag },
    .{ .name = "transport", .write = writeTransport },
    .{ .name = "data", .write = writeData },
    .{ .name = "meta", .write = writeMeta },
    .{ .name = "fuse", .write = writeFuse },
    .{ .name = "exec", .write = writeExec },
    .{ .name = "sync", .write = writeSync },
    .{ .name = "io", .write = writeIo },
    .{ .name = "mem_budget", .write = writeMemBudget },
    .{ .name = "ops", .write = writeOps },
    .{ .name = "fsck", .write = writeFsck },
    .{ .name = "jobs", .write = writeJobs },
    .{ .name = "nvmet", .write = writeNvmet },
    .{ .name = "zcrx", .write = writeZcrx },
    .{ .name = "op_trace", .write = writeOpTrace },
    .{ .name = "cpu", .write = writeCpu },
    .{ .name = "wire", .write = writeWire },
    .{ .name = "ipc", .write = writeIpc },
    .{ .name = "ipc_host", .write = writeIpcHost },
    .{ .name = "stats", .write = writeSelf },
    .{ .name = "quota", .write = writeQuota },
    .{ .name = "daemon", .write = writeDaemon },
};

/// A counter-bearing module and the family that exports its declarations
/// (the inverse rail's forward table; every path must exist).
pub const Source = struct { path: []const u8, family: []const u8 };

pub const sources = [_]Source{
    .{ .path = "src/fuse/transport/session.zig", .family = "transport" },
    .{ .path = "src/data/plane.zig", .family = "data" },
    .{ .path = "src/data/transform.zig", .family = "data" },
    .{ .path = "src/data/write_seams.zig", .family = "data" },
    .{ .path = "src/meta/backend.zig", .family = "meta" },
    .{ .path = "src/meta/checkpoint.zig", .family = "meta" },
    .{ .path = "src/meta/journal_lane.zig", .family = "meta" },
    .{ .path = "src/meta/device_loader.zig", .family = "meta" },
    .{ .path = "src/meta/node_cache.zig", .family = "meta" },
    .{ .path = "src/meta/tree.zig", .family = "meta" },
    .{ .path = "src/meta/smo.zig", .family = "meta" },
    .{ .path = "src/meta/leaf_merge.zig", .family = "meta" },
    .{ .path = "src/meta/alloc_ext.zig", .family = "meta" },
    .{ .path = "src/meta/journal.zig", .family = "meta" },
    .{ .path = "src/meta/ledger.zig", .family = "meta" },
    .{ .path = "src/meta/record.zig", .family = "meta" },
    .{ .path = "src/meta/key.zig", .family = "meta" },
    .{ .path = "src/meta/tx.zig", .family = "meta" },
    .{ .path = "src/meta/economy.zig", .family = "meta" },
    .{ .path = "src/meta/inos.zig", .family = "meta" },
    .{ .path = "src/meta/dlm.zig", .family = "meta" },
    .{ .path = "src/meta/heap_law.zig", .family = "meta" },
    .{ .path = "src/meta/node.zig", .family = "meta" },
    .{ .path = "src/meta/node_snapshot.zig", .family = "meta" },
    .{ .path = "src/meta/node_state_core.zig", .family = "meta" },
    .{ .path = "src/meta/fsync_marks.zig", .family = "meta" },
    .{ .path = "src/meta/conveyor.zig", .family = "meta" },
    .{ .path = "src/meta/guard.zig", .family = "meta" },
    .{ .path = "src/meta/routing/stats.zig", .family = "meta" },
    .{ .path = "src/meta/sym.zig", .family = "meta" },
    .{ .path = "src/data/sym_planes.zig", .family = "data" },
    .{ .path = "src/fuse/handler/lifecycle.zig", .family = "fuse" },
    .{ .path = "src/fuse/handler/op_guard.zig", .family = "fuse" },
    .{ .path = "src/locks/service.zig", .family = "fuse" },
    .{ .path = "src/fuse/handler/open_table.zig", .family = "fuse" },
    .{ .path = "src/fuse/handler/watchdog.zig", .family = "fuse" },
    .{ .path = "src/fuse/handler/kv_fs.zig", .family = "fuse" },
    .{ .path = "src/fuse/handler/kv_fs_stripes.zig", .family = "fuse" },
    .{ .path = "src/fuse/handler/virtual_inodes.zig", .family = "fuse" },
    .{ .path = "src/fuse/handler/move_gate.zig", .family = "fuse" },
    .{ .path = "src/meta/checkpoint_cycle.zig", .family = "meta" },
    .{ .path = "src/fuse/handler/op_trace.zig", .family = "ops" },
    .{ .path = "src/ops/fsck.zig", .family = "fsck" },
    .{ .path = "src/fuse/codec.zig", .family = "fuse" },
    .{ .path = "src/exec/stats.zig", .family = "exec" },
    .{ .path = "src/exec/placement.zig", .family = "exec" },
    .{ .path = "src/sync/tick.zig", .family = "sync" },
    .{ .path = "src/sync/arc_swap.zig", .family = "sync" },
    .{ .path = "src/sync/lock_order.zig", .family = "sync" },
    .{ .path = "src/io/uring_fs.zig", .family = "io" },
    .{ .path = "src/meta/guard/pr_linux.zig", .family = "io" },
    .{ .path = "src/io/nvme_derive.zig", .family = "io" },
    .{ .path = "src/mem/budget.zig", .family = "mem_budget" },
    .{ .path = "src/wire/stats.zig", .family = "wire" },
    .{ .path = "src/ipc/ipc.zig", .family = "ipc" },
    .{ .path = "src/ipc/host/stats.zig", .family = "ipc_host" },
    .{ .path = "src/stats/stats.zig", .family = "stats" },
    .{ .path = "src/ops/jobs/stats.zig", .family = "jobs" },
    .{ .path = "src/ops/lifecycle/stats.zig", .family = "jobs" },
    .{ .path = "src/ops/defrag/metrics.zig", .family = "jobs" },
    .{ .path = "src/ops/nvmet/stats.zig", .family = "nvmet" },
    .{ .path = "src/meta/guard/data_fence.zig", .family = "nvmet" },
    .{ .path = "src/meta/guard/marker.zig", .family = "nvmet" },
    .{ .path = "src/meta/guard/member_fence.zig", .family = "nvmet" },
    .{ .path = "src/ops/zcrx/stats.zig", .family = "zcrx" },
    .{ .path = "src/meta/quota/types.zig", .family = "quota" },
};

/// A counter-bearing module whose instruments another module's writer
/// composes (the transport's sub-modules under `Session.writeStatsJson`,
/// the data plane's under `DataPlane.writeFamiliesJson`).
pub const Covered = struct { path: []const u8, by: []const u8 };

pub const covered = [_]Covered{
    .{ .path = "src/fuse/transport/slot.zig", .by = "src/fuse/transport/session.zig" },
    .{ .path = "src/fuse/transport/worker.zig", .by = "src/fuse/transport/session.zig" },
    .{ .path = "src/fuse/transport/commit_queue.zig", .by = "src/fuse/transport/session.zig" },
    .{ .path = "src/fuse/transport/probes.zig", .by = "src/fuse/transport/session.zig" },
    .{ .path = "src/fuse/geometry.zig", .by = "src/fuse/transport/session.zig" },
    .{ .path = "src/data/accumulate.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/admission.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/block_alloc.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/block_refs.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/device_overlay.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/enospc.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/extent_overlay.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/fsync.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/hot_tier.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/kvmap.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/merge_scratch.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/layout.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/pack.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/sole_owner_patch.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/prefetch.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/purge.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/read_fill_pool.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/read_hold.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/read_cache.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/mem/cache.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/read_path.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/read_view.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/reclaim.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/router.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/single_flight_fill.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/staging.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/warm_ladder.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/write_admit.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/write_epoch.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/write_pipeline.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/write_side_view.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/data/writeback.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/io/nvme_dev.zig", .by = "src/data/plane.zig" },
    .{ .path = "src/exec/lane.zig", .by = "src/exec/stats.zig" },
    .{ .path = "src/fuse/transport/filesystem_vtable.zig", .by = "src/fuse/transport/session.zig" },
    .{ .path = "src/meta/routing/migration_tee.zig", .by = "src/meta/routing/stats.zig" },
    .{ .path = "src/meta/routing/discovery.zig", .by = "src/meta/routing/stats.zig" },
    .{ .path = "src/meta/routing/stamp_cell.zig", .by = "src/meta/routing/stats.zig" },
    .{ .path = "src/meta/routing/migrate.zig", .by = "src/meta/routing/stats.zig" },
    .{ .path = "src/meta/meta_set.zig", .by = "src/meta/routing/stats.zig" },
    // MetaSet's per-volume Guard composes Client.writeStatsJson.
    .{ .path = "src/meta/guard/pr.zig", .by = "src/meta/backend.zig" },
    .{ .path = "src/meta/sym/manager.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/data/sym_planes/alloc_lease.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/data/sym_planes/data_bitmap.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/data/sym_planes/block_grant.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/data/sym_planes/free_grace.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/data/sym_planes/free_ship.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/data/sym_planes/shared_index.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/data/sym_planes/clone_protocol.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/data/sym_planes/custody.zig", .by = "src/data/sym_planes.zig" },
    .{ .path = "src/meta/sym/join.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/bind.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/wire_plane.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/reader_plane.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/door.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/acquire.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/handover.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/page_budget.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/resolve.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/tails_spill.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/mint_window.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/slots/plane.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/tokens/token_table.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/tokens/token_cache.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/tokens/read_divert.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/tokens/ro_mount.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/xv/intent.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/xv/applier.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/xv/guards.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/xv/dir_rename.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/xv/ops.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/xv/record_ship.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/xv/stripe.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/membership/shard.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/membership/death_ledger.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/membership/recovery.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/membership/park_reclaim.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/membership/fencing.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/membership/join_ladder.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/membership/volume_bind.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/meta/sym/joined.zig", .by = "src/meta/sym.zig" },
    .{ .path = "src/data/sym_planes/plane_arm.zig", .by = "src/data/sym_planes.zig" },
};

comptime {
    // Every covering module is itself a source; every family named by a
    // source exists.
    @setEvalBranchQuota(20_000);
    for (covered) |c| {
        var found = false;
        for (sources) |s| found = found or std.mem.eql(u8, s.path, c.by);
        if (!found) @compileError("stats.covered: " ++ c.by ++ " is not a source");
    }
    for (sources) |s| {
        var found = false;
        for (families) |f| found = found or std.mem.eql(u8, f.name, s.family);
        if (!found) @compileError("stats.sources: family " ++ s.family ++ " is not registered");
    }
}

pub fn familyByName(name: []const u8) ?*const Family {
    for (&families) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

// ---------------------------------------------------------------------------
// The document.
// ---------------------------------------------------------------------------

/// The whole `.stats` object (no trailing newline; `Renderer` adds the ONE
/// `\n` the payload law requires).
pub fn writeAll(src: *Sources, w: *Writer) Error!void {
    try w.writeByte('{');
    inline for (families, 0..) |f, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("\"{s}\":", .{f.name});
        try f.write(src, w);
    }
    try w.writeByte('}');
}

fn writeJsonString(w: *Writer, s: []const u8) Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        else => if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c),
    };
    try w.writeByte('"');
}

fn writeBuild(src: *Sources, w: *Writer) Error!void {
    try w.writeAll("{\"train\":");
    try writeJsonString(w, src.build.train);
    try w.writeAll(",\"commit\":");
    try writeJsonString(w, src.build.commit);
    try w.writeAll(",\"profile\":");
    try writeJsonString(w, src.build.profile);
    try w.writeByte('}');
}

/// The mount identity and posture, plus the A/B levers set non-default
/// (charter §1.6: a row's posture travels in the row's own snapshot).
fn writeMount(src: *Sources, w: *Writer) Error!void {
    const m = src.mount;
    try w.print("{{\"uid\":{d},\"gid\":{d},\"pid\":{d},\"mountpoint\":", .{ m.uid, m.gid, m.pid });
    try writeJsonString(w, m.mountpoint);
    try w.print(",\"mount_id\":{d},\"sqmeta_uri\":", .{m.mount_id});
    try writeJsonString(w, m.sqmeta_uri);
    try w.writeAll(",\"sqdata_uri\":");
    try writeJsonString(w, m.sqdata_uri);
    try w.writeAll(",\"wire_endpoint\":");
    try writeJsonString(w, m.wire_endpoint);
    const locks: LockPosture = .{};
    const lp = src.locks orelse &locks;
    try w.print(",\"file_locks\":\"{t}\",\"file_locks_missing\":", .{lp.state.load(.acquire)});
    try writeJsonString(w, lp.missing());
    try w.print(",\"read_only\":{},\"writeback\":{},\"direct_device_true\":{},\"interception\":{},\"ab_levers\":{{", .{ m.read_only, m.writeback, m.direct_device_true, m.interception });
    var first = true;
    if (src.env) |env| {
        for (knobs.registry) |k| {
            if (k.class != .ab_lever) continue;
            const v = knobs.present(env.get(k.key)) orelse continue;
            if (std.mem.eql(u8, v, k.default)) continue;
            if (!first) try w.writeByte(',');
            first = false;
            try w.print("\"{s}\":", .{k.key});
            try writeJsonString(w, v);
        }
    }
    try w.writeAll("}}");
}

fn writeKeyCensusFlag(src: *Sources, w: *Writer) Error!void {
    try w.print("{}", .{src.keyCensusArmed()});
}

fn writeTransport(src: *Sources, w: *Writer) Error!void {
    if (is_linux) {
        if (src.session) |s| return s.writeStatsJson(w);
    }
    try w.writeAll("{}");
}

/// The census keys (§1.4): present on every render, populated only when
/// the knob is armed AND the plane bound its iterators.
const census_keys = [_][]const u8{ "read_lru_keys", "write_lru_keys", "nvme_read_cache_block_keys", "nvme_staged_write_file_ids", "pack_open_blocks_census" };

fn writeData(src: *Sources, w: *Writer) Error!void {
    try w.writeAll("{\"families\":");
    if (is_linux) {
        if (src.plane) |p| try p.writeFamiliesJson(w) else try w.writeAll("{}");
    } else try w.writeAll("{}");
    try w.writeAll(",\"transform\":");
    try counters.writeNamespaceJson(transform.stats, w);
    try w.writeAll(",\"write_seams\":");
    try counters.writeNamespaceJson(write_seams.stats, w);
    try w.writeAll(",\"sym_planes\":");
    try sym_planes.writeStatsJson(w);
    try w.writeAll(",\"census\":");
    if (src.keyCensusArmed()) {
        if (src.key_census) |kc| {
            try kc.write(kc.ctx, w);
        } else try writeEmptyCensus(w);
    } else try writeEmptyCensus(w);
    try w.writeByte('}');
}

fn writeEmptyCensus(w: *Writer) Error!void {
    try w.writeByte('{');
    for (census_keys, 0..) |k, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("\"{s}\":[]", .{k});
    }
    try w.writeAll(",\"active_writes\":{}}");
}

fn writeMeta(src: *Sources, w: *Writer) Error!void {
    // Member 0's conveyor/checkpointer under the historical keys (the
    // name-keyed readers find them first); every member under `set`.
    try w.writeAll("{\"conveyor\":");
    if (is_linux) {
        if (src.backend) |set| {
            const be = set.volumes[0];
            // A reader runs no conveyor and no checkpointer.
            if (be.isReader()) {
                try w.writeAll("{},\"conveyor_phases\":{},\"backend\":");
                try counters.writeFieldsJson(&backend.stats, w);
                try w.writeAll(",\"checkpointer\":{}");
            } else {
                try be.conveyorStats().writeJson(w);
                try w.writeAll(",\"conveyor_phases\":");
                try be.conveyorStats().writePhasesJson(w);
                try w.writeAll(",\"backend\":");
                try counters.writeFieldsJson(&backend.stats, w);
                // The checkpointer's per-instance gauges (`meta_kv_checkpoint_
                // {term,late_max,barrier,trigger,projected}_ms`, the units,
                // `reusable_upto`, `dirty_nodes`): the instrument fields alone.
                try w.writeAll(",\"checkpointer\":");
                try counters.writeFieldsJson(&be.cp, w);
            }
            try w.writeAll(",\"set\":");
            try set.writeStatsJson(w);
        } else try w.writeAll("{},\"conveyor_phases\":{},\"backend\":{},\"checkpointer\":{},\"set\":{}");
    } else try w.writeAll("{},\"conveyor_phases\":{},\"backend\":{},\"checkpointer\":{},\"set\":{}");
    try w.writeAll(",\"routing\":");
    try routing_stats.writeStatsJson(w);
    try w.writeAll(",\"meta_barrier\":");
    try checkpoint.stats.meta_barrier.snapshot().writeJson(w);
    try w.writeAll(",\"checkpoint\":");
    try counters.writeNamespaceJson(checkpoint.stats, w);
    try w.writeAll(",\"journal_lane\":");
    if (is_linux) try journal_lane.writeStatsJson(w) else try w.writeAll("{}");
    try w.writeAll(",\"device_loader\":");
    if (is_linux) try counters.writeFieldsJson(&device_loader.stats, w) else try w.writeAll("{}");
    try w.writeAll(",\"guard\":");
    try guard.writeStatsJson(w);
    try w.writeAll(",\"sym\":");
    try sym.writeStatsJson(w);
    try w.writeAll(",\"wire_plane\":");
    if (is_linux) {
        if (src.wire) |wp| try wp.writeStatsJson(w) else if (src.reader) |rp| try rp.writeStatsJson(w) else try w.writeAll("{}");
    } else try w.writeAll("{}");
    inline for (.{
        .{ "node_cache", node_cache.stats },       .{ "tree", tree.stats },            .{ "smo", smo.stats },
        .{ "leaf_merge", leaf_merge.stats },       .{ "alloc_ext", alloc_ext },        .{ "journal", journal },
        .{ "ledger", ledger },                     .{ "record", record.stats },        .{ "key", key.stats },
        .{ "tx", tx.stats },                       .{ "economy", economy.stats },      .{ "inos", inos.stats },
        .{ "dlm", dlm },                           .{ "heap_law", heap_law.stats },    .{ "node", node },
        .{ "node_snapshot", node_snapshot.stats }, .{ "node_state", node_state_core }, .{ "fsync", fsync_marks.stats },
    }) |m| {
        try w.print(",\"{s}\":", .{m[0]});
        try counters.writeNamespaceJson(m[1], w);
    }
    try w.writeByte('}');
}

fn writeFuse(_: *Sources, w: *Writer) Error!void {
    try w.writeByte('{');
    inline for (.{ .{ "lifecycle", lifecycle }, .{ "op_guard", op_guard }, .{ "open_table", open_table }, .{ "watchdog", watchdog }, .{ "kv_fs", kv_fs }, .{ "kv_fs_stripes", kv_fs_stripes.stats }, .{ "virtual_inodes", virtual_inodes.stats }, .{ "move_gate", move_gate.stats }, .{ "locks", lock_service.stats }, .{ "lock_tripwires", lock_service }, .{ "codec", codec } }, 0..) |m, i| {
        if (i != 0) try w.writeByte(',');
        try w.print("\"{s}\":", .{m[0]});
        try counters.writeNamespaceJson(m[1], w);
    }
    try w.writeByte('}');
}

fn writeExec(src: *Sources, w: *Writer) Error!void {
    try w.writeAll("{\"sqz_io\":");
    if (is_linux) {
        if (src.sqz) |s| try s.writeStatsJson(w) else try exec_stats.writeStatsJson(w, &.{});
    } else try exec_stats.writeStatsJson(w, &.{});
    try w.writeAll(",\"placement\":");
    try counters.writeNamespaceJson(placement, w);
    try w.writeByte('}');
}

fn writeSync(_: *Sources, w: *Writer) Error!void {
    try w.writeAll("{\"tick\":");
    try counters.writeNamespaceJson(tick, w);
    try w.writeAll(",\"arc_swap\":");
    try counters.writeNamespaceJson(arc_swap, w);
    try w.writeAll(",\"lock_order\":");
    try counters.writeNamespaceJson(lock_order, w);
    try w.writeByte('}');
}

fn writeIo(_: *Sources, w: *Writer) Error!void {
    try w.writeAll("{\"uring_fs\":");
    if (is_linux) try uring_fs.writeStatsJson(w) else try w.writeAll("{}");
    try w.writeAll(",\"nvme_derive\":");
    try nvme_derive.writeStatsJson(w);
    try w.writeAll(",\"native_pr\":");
    if (is_linux) try counters.writeNamespaceJson(guard.pr_linux.stats, w) else try w.writeAll("{}");
    try w.writeByte('}');
}

fn writeMemBudget(_: *Sources, w: *Writer) Error!void {
    try mem_budget.authority.writeStatsJson(w);
}

/// `fuse_op_latency_ns` always; the phase family only when the profile
/// lever is armed (the ONE armed-only family).
fn writeOps(_: *Sources, w: *Writer) Error!void {
    try w.writeAll("{\"fuse_op_latency_ns\":");
    try op_trace.writeLatencyClassesJson(w);
    if (op_trace.armed()) {
        try w.writeAll(",\"fuse_op_phase_ns\":");
        try op_trace.writePhaseClassesJson(w);
    }
    try w.writeByte('}');
}

/// The `nvmet_*` / `fabric_*` family; the fabric controllers are SAMPLED
/// off `/sys/class/nvme` by the sampler (`Renderer.sample`, the budget
/// thread's tick), never by the render. The sampler owns its tables for the
/// process's life and borrows nothing from the render (the allocation law);
/// the daemon-owned associations (`mount_fabric.Plan`) render in the same
/// object.
fn writeNvmet(src: *Sources, w: *Writer) Error!void {
    // The `fabric_*` gauges' age (§CC.6), stamped into the namespace's
    // gauge so the generated writer carries it.
    if (is_linux) nvmet_stats.fabric_sampled_age_ms.set(nvmet_initiator.sampledAgeMs());
    try w.writeByte('{');
    const any = try counters.writeNamespaceEntries(nvmet_stats, w);
    if (is_linux) {
        if (src.fabric) |plan| {
            if (any) try w.writeByte(',');
            try plan.writeStatsJson(w);
        }
        // The data namespaces' fence (decision 0003 §DJ).
        if (any or src.fabric != null) try w.writeByte(',');
        _ = try counters.writeNamespaceEntries(guard.data_fence.stats, w);
        try w.writeByte(',');
        _ = try counters.writeNamespaceEntries(guard.marker.stats, w);
        if (src.data_fence) |df| {
            try w.writeByte(',');
            try df.writeStatsJson(w);
        }
    }
    // member_fence is portable, so the keys exist on every OS.
    if (any or is_linux) try w.writeByte(',');
    _ = try counters.writeNamespaceEntries(guard.member_fence.stats, w);
    try w.writeByte('}');
}

/// The `zcrx_*` family (`ops/zcrx/stats.zig`): the lane's engagement,
/// the three funnel outcomes, the must-stay-0 tripwires.
fn writeZcrx(_: *Sources, w: *Writer) Error!void {
    try zcrx_stats.writeStatsJson(w);
}

fn writeOpTrace(_: *Sources, w: *Writer) Error!void {
    try op_trace.writeGaugesJson(w);
}

/// The `fsck_*` / `scrub_*` / `fsck_repair_*` family (`ops/fsck.zig`).
fn writeFsck(_: *Sources, w: *Writer) Error!void {
    try fsck_mod.writeStatsJson(w);
}

/// The `job_*` / `evacuate_*` / `volume_*` / `frag_*` / `pack_compaction_*`
/// family: the fabric, the mover + lifecycle, the defrag axes (rung 8).
fn writeJobs(_: *Sources, w: *Writer) Error!void {
    try w.writeAll("{\"fabric\":");
    try jobs_stats.writeStatsJson(w);
    try w.writeAll(",\"lifecycle\":");
    try lifecycle_stats.writeStatsJson(w);
    try w.writeAll(",\"defrag\":");
    try defrag_metrics.writeStatsJson(w);
    try w.writeByte('}');
}

/// The sampler's last CPU census (one consistent copy through the
/// seqlock), its age beside it: the per-thread classes were read BEFORE
/// the process total so `Σ classes ≤ total` (the sample's own law) holds.
fn writeCpu(src: *Sources, w: *Writer) Error!void {
    try w.print("{{\"daemon_cpu_sampled_age_ms\":{d},", .{src.cpu.ageMs()});
    try src.cpu.read().writeFields(w);
    try w.writeByte('}');
}

/// The cluster wire's `cluster_wire_*` family (`wire/stats.zig`).
fn writeWire(_: *Sources, w: *Writer) Error!void {
    try wire_stats.writeStatsJson(w);
}

/// The IL session's `ipc_*` family (`ipc/ipc.zig`).
fn writeIpc(_: *Sources, w: *Writer) Error!void {
    try ipc.writeStatsJson(w);
}

/// The daemon host's `ipc_*` family (`ipc/host/stats.zig`): sessions, THE
/// engagement proof, the fast path, the drain, severance, the dd lanes,
/// coherence, the closures.
fn writeIpcHost(_: *Sources, w: *Writer) Error!void {
    try ipc_host_stats.writeStatsJson(w);
}

fn writeSelf(_: *Sources, w: *Writer) Error!void {
    try counters.writeNamespaceJson(stats, w);
}

fn writeQuota(_: *Sources, w: *Writer) Error!void {
    try quota_types.stats.writeJson(w);
}

/// The headline: the op count, the in-flight count, the volume latch, the
/// tripwire total with its per-site census (§7 Q2 — the reference exported
/// only the total), and the closure identities as computed booleans.
fn writeDaemon(src: *Sources, w: *Writer) Error!void {
    var failed = false;
    if (is_linux) {
        if (src.backend) |be| failed = be.isFailed();
    }
    try w.print("{{\"fuse_ops\":{d},\"fuse_ops_inflight\":{d},\"volume_failed\":{},\"open_count_stranded\":{d},\"invariant_tripwires\":{d},\"invariant_tripwire_sites\":{{", .{
        lifecycle.fuse_ops.load(),
        watchdog.fuse_ops_inflight.load(),
        failed,
        counters.tripwireCount("open_count_stranded"),
        counters.invariantTripwires(),
    });
    var sites: SiteWriter = .{ .w = w };
    counters.forEachTripwireSite(&sites, SiteWriter.visit);
    try w.print("}},\"tripwire_sites_overflow\":{d},\"closure\":", .{counters.tripwireSitesOverflow()});
    try closure().writeJson(w);
    try w.writeByte('}');
}

const SiteWriter = struct {
    w: *Writer,
    first: bool = true,
    failed: bool = false,

    fn visit(self: *SiteWriter, site: []const u8, count: u64) void {
        if (count == 0) return;
        if (!self.first) self.w.writeByte(',') catch {
            self.failed = true;
            return;
        };
        self.first = false;
        self.w.print("\"{s}\":{d}", .{ site, count }) catch {
            self.failed = true;
        };
    }
};

// ---------------------------------------------------------------------------
// Closure identities (charter §10): computed from the same snapshot the
// terms are read in. A render is not a quiescent point, so a false value
// on a live mount is a race, not a bug; the smoke asserts them quiescent.
// ---------------------------------------------------------------------------

pub const Closure = struct {
    /// `Σ admit_write_*_bytes ≡ transport WRITE payload bytes + the
    /// extension law's zeros` (every user byte admitted once).
    admission_bytes: u64,
    transport_write_bytes: u64,
    /// `read_user_bytes ≡ Σ read copy/dma/zc serve bytes`.
    read_user_bytes: u64,
    read_copy_bytes: u64,
    /// `terminal_frees ≡ queued + elided`.
    terminal_frees: u64,
    reclaim_queued_plus_elided: u64,
    /// `unpublished_mint_abandons ≤ supersessions + discards`.
    mint_abandons: u64,
    mint_abandons_bound: u64,
    /// `parked_commits ≡ unparked_commits` (the transport's park pair).
    parked_commits: u64,
    unparked_commits: u64,
    /// The device-read ledger (decision 0003 §K): the plane's one read
    /// choke point's total ≡ Σ its purpose arms (the read path's six, the
    /// write side's, the composition's, the pack's).
    data_device_read_bytes: u64,
    device_read_arms: u64,

    pub fn admissionClosed(self: Closure) bool {
        return self.admission_bytes == self.transport_write_bytes;
    }
    pub fn readCopyClosed(self: Closure) bool {
        return self.read_user_bytes == self.read_copy_bytes;
    }
    pub fn deviceReadClosed(self: Closure) bool {
        return self.data_device_read_bytes == self.device_read_arms;
    }
    pub fn reclaimClosed(self: Closure) bool {
        return self.terminal_frees == self.reclaim_queued_plus_elided;
    }
    pub fn mintAbandonsBounded(self: Closure) bool {
        return self.mint_abandons <= self.mint_abandons_bound;
    }
    pub fn parksClosed(self: Closure) bool {
        return self.parked_commits == self.unparked_commits;
    }

    pub fn writeJson(self: Closure, w: *Writer) Error!void {
        try w.print("{{\"admission_ledger_closed\":{},\"read_copy_ledger_closed\":{},\"reclaim_ledger_closed\":{},\"mint_abandons_bounded\":{},\"transport_parks_closed\":{},\"device_read_ledger_closed\":{}}}", .{ self.admissionClosed(), self.readCopyClosed(), self.reclaimClosed(), self.mintAbandonsBounded(), self.parksClosed(), self.deviceReadClosed() });
    }
};

pub fn closure() Closure {
    const wa = &write_admit.stats;
    const rp = &read_path.stats;
    const zc_direct: u64 = if (is_linux) worker.zc_write_direct_bytes.load() else 0;
    const window_writes: u64 = if (is_linux) worker.write_window_bytes.load() else 0;
    const plane_read_total: u64 = if (is_linux) plane_mod.stats.data_device_read_bytes.load() else 0;
    const plane_read_arms: u64 = if (is_linux) plane_mod.stats.write_side_read_dma_bytes.load() + plane_mod.stats.compose_read_dma_bytes.load() + plane_mod.stats.pack_read_dma_bytes.load() else 0;
    return .{
        .data_device_read_bytes = plane_read_total,
        .device_read_arms = plane_read_arms + rp.read_dma_ranged_bytes.load() + rp.read_dma_block_demand_bytes.load() + rp.read_dma_block_prefetch_bytes.load() + rp.read_dma_block_lane_bytes.load() + rp.read_dma_image_bytes.load() + rp.read_dma_window_bytes.load(),
        .admission_bytes = wa.admit_write_overlay_bytes.load() + wa.admit_write_inplace_bytes.load() + wa.admit_write_accumulate_bytes.load() + wa.admit_write_inline_bytes.load(),
        .transport_write_bytes = slot.zc_write_extract_bytes.load() + zc_direct + window_writes + wa.write_gap_zero_bytes.load(),
        .read_user_bytes = rp.read_user_bytes.load(),
        .read_copy_bytes = rp.read_copy_dest_bytes.load() + rp.read_copy_bounce_bytes.load() + rp.read_dest_dma_bytes.load() + rp.read_zc_serve_bytes.load() + rp.read_zc_pool_serve_bytes.load(),
        .terminal_frees = reclaim.stats.terminal_frees.load(),
        .reclaim_queued_plus_elided = reclaim.stats.block_free_reclaim_queued.load() + reclaim.stats.block_free_reclaim_elided.load(),
        .mint_abandons = block_alloc.stats.unpublished_mint_abandons.load(),
        .mint_abandons_bound = write_pipeline.stats.write_pipeline_discards.load(),
        .parked_commits = slot.parked_commits.load(),
        .unparked_commits = slot.unparked_commits.load(),
    };
}

// ---------------------------------------------------------------------------
// The renderer: ONE allocation per payload, sized from the last render.
// ---------------------------------------------------------------------------

/// A rendered payload: the capacity the render reserved and the bytes it
/// used (`bytes()`), freed whole. The payload ends with ONE `\n` and no
/// padding (`finish_virtual_payload`'s law: `attr.size` is exactly the
/// served bytes).
pub const Payload = struct {
    buf: []u8,
    len: usize,

    pub fn bytes(self: Payload) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn deinit(self: Payload, gpa: Allocator) void {
        gpa.free(self.buf);
    }
};

/// The slack over the previous length: counters grow by digits (a 12.5 %
/// margin covers every term doubling) and a page absorbs a family that
/// appears (a tripwire site, a lane); a first render has no history and
/// takes the field-measured payload class (≈ 72 KiB → 128 KiB).
pub const FIRST_RENDER_CAPACITY: usize = 128 << 10;

pub fn capacityHint(last_len: usize) usize {
    if (last_len == 0) return FIRST_RENDER_CAPACITY;
    return last_len + last_len / 8 + 4096;
}

/// Renders run CONCURRENTLY and on any thread (a `.stats` lookup's fiber
/// hands its render to the blocking pool, `cli/mount.zig`): the document
/// is written from atomics and sampled words alone, the size hint is a
/// racy atomic, and the one piece of state a render used to mutate — the
/// CPU ledger — belongs to `sample`, the budget sampler's thread, where
/// every syscall walk lives (decision 0003 §CC.1; the 2026-10-23 render
/// lock that serialized two lookups over the ledger is gone with the race).
pub const Renderer = struct {
    gpa: Allocator,
    sources: Sources,
    last_len: std.atomic.Value(usize) = .init(0),
    cpu: cpu_class.Ledger,
    cpu_sample: SampledCpu = .{},
    /// Renders in flight (any thread: the blocking pool's for a lookup,
    /// the signal loop's for a log dump) and the teardown latch. `quiesce`
    /// closes the latch and waits the flight out, so no source a render
    /// reads is torn down under one: the `umount` verb polls `.stats` while
    /// the daemon stops, and a render handed to the pool before the session
    /// closed once outlived the wire plane's stop (its count over the freed
    /// peer maps overflowed — the control arm's close-drain row, 2026-12-01).
    inflight: std.atomic.Value(u32) = .init(0),
    closed: std.atomic.Value(bool) = .init(false),
    drained: sync.Notify = .init,

    pub fn init(gpa: Allocator, src: Sources) Renderer {
        var r: Renderer = .{ .gpa = gpa, .sources = src, .cpu = .{} };
        r.sources.gpa = gpa;
        return r;
    }

    pub fn deinit(self: *Renderer) void {
        self.cpu.deinit(self.gpa);
        self.* = undefined;
    }

    /// The sampler's pass (the budget thread's tick; a test's call): the
    /// CPU census over `/proc/self/task` into the ledger and published,
    /// the fabric controllers off `/sys/class/nvme`. ONE caller at a time
    /// (the ledger and the fabric tables are the sampler's own).
    pub fn sample(self: *Renderer) void {
        if (is_linux) nvmet_initiator.sampleFabric();
        const gpa = self.sources.gpa orelse return;
        const io = self.sources.io orelse return;
        const s = cpu_class.sample(&self.cpu, gpa, io, "/proc") catch return;
        self.cpu_sample.publish(s);
    }

    /// The budget's sampler hook over `self` (the renderer must outlive the
    /// sampler thread: `cli/mount.zig` stops the sampler first).
    pub fn sampler(self: *Renderer) mem_budget.Sampler {
        return .{ .ctx = self, .call = &sampleHook };
    }

    fn sampleHook(ctx: *anyopaque) void {
        const self: *Renderer = @ptrCast(@alignCast(ctx));
        self.sample();
    }

    /// Enter a render; false once quiesced (nothing renders). SeqCst on
    /// both words, paired with `quiesce`'s SeqCst store-then-load (Dekker):
    /// a render either sees the latch closed or is counted before `quiesce`
    /// reads the count.
    fn enter(self: *Renderer) bool {
        _ = self.inflight.fetchAdd(1, .seq_cst);
        if (self.closed.load(.seq_cst)) {
            self.leave();
            return false;
        }
        return true;
    }

    fn leave(self: *Renderer) void {
        if (self.inflight.fetchSub(1, .seq_cst) == 1 and self.closed.load(.seq_cst)) {
            if (self.sources.io) |io| self.drained.notifyWaiters(io);
        }
    }

    /// Teardown: close the latch and wait every render in flight out. From
    /// here a lookup's render answers out-of-memory and a log dump renders
    /// nothing; the sources may go. Register-then-check against `leave`'s
    /// notify, so the last render's wake is never missed; the 1 ms tick is
    /// the backstop for sources without an `Io` (`leave` cannot notify).
    pub fn quiesce(self: *Renderer, io: Io) void {
        self.closed.store(true, .seq_cst);
        while (self.inflight.load(.seq_cst) != 0) {
            var n = self.drained.notified();
            _ = n.enable(io);
            if (self.inflight.load(.seq_cst) == 0) {
                n.cancel(io);
                break;
            }
            _ = n.waitUntilUncancelable(io, clock.monotonicNs() + std.time.ns_per_ms);
        }
    }

    /// The `.stats` document. One allocation when the hint holds
    /// (`stats_build_regrows` counts the renders it did not).
    pub fn render(self: *Renderer) Allocator.Error!Payload {
        if (!self.enter()) return error.OutOfMemory;
        defer self.leave();
        // The snapshot pointer must follow the renderer (a moved Renderer).
        self.sources.cpu = &self.cpu_sample;
        var out: Writer.Allocating = try .initCapacity(self.gpa, capacityHint(self.last_len.load(.monotonic)));
        errdefer out.deinit();
        const cap = out.writer.buffer.len;
        writeAll(&self.sources, &out.writer) catch return error.OutOfMemory;
        out.writer.writeByte('\n') catch return error.OutOfMemory;
        if (out.writer.buffer.len != cap) stats.stats_build_regrows.inc();
        return self.finish(&out, true);
    }

    /// `.config`: the live twin of `status`' set summary.
    pub fn renderConfig(self: *Renderer, write_set: *const fn (*anyopaque, *Writer) Error!void, ctx: *anyopaque) Allocator.Error!Payload {
        if (!self.enter()) return error.OutOfMemory;
        defer self.leave();
        var out: Writer.Allocating = try .initCapacity(self.gpa, 4096);
        errdefer out.deinit();
        const w = &out.writer;
        w.writeAll("{\"build\":") catch return error.OutOfMemory;
        writeBuild(&self.sources, w) catch return error.OutOfMemory;
        w.writeAll(",\"mount\":") catch return error.OutOfMemory;
        writeMount(&self.sources, w) catch return error.OutOfMemory;
        w.writeAll(",\"set\":") catch return error.OutOfMemory;
        write_set(ctx, w) catch return error.OutOfMemory;
        w.writeAll(",\"sqmeta_uri\":") catch return error.OutOfMemory;
        writeJsonString(w, self.sources.mount.sqmeta_uri) catch return error.OutOfMemory;
        w.writeAll(",\"sqdata_uri\":") catch return error.OutOfMemory;
        writeJsonString(w, self.sources.mount.sqdata_uri) catch return error.OutOfMemory;
        w.writeAll("}\n") catch return error.OutOfMemory;
        return self.finish(&out, false);
    }

    /// `hint`: this render's length is the next `.stats` render's capacity
    /// hint (a `.config` payload is not).
    fn finish(self: *Renderer, out: *Writer.Allocating, hint: bool) Payload {
        const len = out.writer.end;
        const buf = out.writer.buffer;
        out.writer.buffer = &.{};
        out.writer.end = 0;
        if (hint) self.last_len.store(len, .monotonic);
        stats.stats_builds.inc();
        if (len > stats.stats_build_bytes_max.load()) stats.stats_build_bytes_max.set(len);
        return .{ .buf = buf, .len = len };
    }
};

/// The SIGUSR1 dump: one log line per family (`stats <name>: {…}`), the
/// daemon line last. The same writers as the inode — there is ONE source.
pub fn logFamilies(self: *Renderer) void {
    if (!self.enter()) return;
    defer self.leave();
    self.sources.cpu = &self.cpu_sample;
    logFamiliesOf(&self.sources, self.gpa);
}

fn logFamiliesOf(src: *Sources, gpa: Allocator) void {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    inline for (families) |f| {
        out.clearRetainingCapacity();
        if (f.write(src, &out.writer)) {
            log.info("stats {s}: {s}", .{ f.name, out.written() });
        } else |_| {
            log.err("stats {s}: the family could not render (out of memory)", .{f.name});
        }
    }
}

// ---------------------------------------------------------------------------
// Tests (portable): the schema, the order, the tripwire census, the census
// keys, the armed-only family, the allocation law.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A tiny validating JSON scanner: balanced braces/brackets outside
/// strings, no trailing garbage; returns the depth-1 keys in order.
fn scanJson(gpa: Allocator, text: []const u8, keys: *std.ArrayList([]const u8)) !void {
    var depth: usize = 0;
    var in_str = false;
    var esc = false;
    var key_start: ?usize = null;
    var expect_key = false;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (in_str) {
            if (esc) {
                esc = false;
            } else if (c == '\\') {
                esc = true;
            } else if (c == '"') {
                in_str = false;
                if (depth == 1 and expect_key) {
                    try keys.append(gpa, text[key_start.?..i]);
                    expect_key = false;
                }
            }
            continue;
        }
        switch (c) {
            '"' => {
                in_str = true;
                key_start = i + 1;
            },
            '{', '[' => {
                depth += 1;
                if (depth == 1 and c == '{') expect_key = true;
            },
            '}', ']' => {
                if (depth == 0) return error.Unbalanced;
                depth -= 1;
            },
            ',' => if (depth == 1) {
                expect_key = true;
            },
            ':' => if (depth == 1) {
                expect_key = false;
            },
            '\n' => if (depth != 0) return error.NewlineInside,
            else => {},
        }
    }
    if (depth != 0 or in_str) return error.Unbalanced;
}

/// Every object key that repeats inside its own object, as `/path/key`
/// (owned by `gpa`): what a strict parser refuses (`DuplicateField`). The
/// rail's census of one document — the render test's and the smoke's
/// strict reader's.
pub fn duplicateKeys(gpa: Allocator, text: []const u8, out: *std.ArrayList([]u8)) !void {
    const Frame = struct { object: bool, expect_key: bool = true, keys: std.StringHashMapUnmanaged(void) = .empty, key: []const u8 = "" };
    var stack: std.ArrayList(Frame) = .empty;
    defer {
        for (stack.items) |*f| f.keys.deinit(gpa);
        stack.deinit(gpa);
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var scanner = std.json.Scanner.initCompleteInput(arena.allocator(), text);
    defer scanner.deinit();
    while (true) {
        const tok = try scanner.nextAlloc(arena.allocator(), .alloc_always);
        switch (tok) {
            .object_begin, .array_begin => try stack.append(gpa, .{ .object = tok == .object_begin }),
            .object_end, .array_end => {
                var f = stack.pop().?;
                f.keys.deinit(gpa);
                if (stack.items.len != 0) stack.items[stack.items.len - 1].expect_key = true;
            },
            .allocated_string => |s| {
                const top = &stack.items[stack.items.len - 1];
                if (top.object and top.expect_key) {
                    top.expect_key = false;
                    top.key = s;
                    const gop = try top.keys.getOrPut(gpa, s);
                    if (gop.found_existing) {
                        var path: std.Io.Writer.Allocating = .init(gpa);
                        defer path.deinit();
                        for (stack.items[0 .. stack.items.len - 1]) |p| if (p.object) try path.writer.print("/{s}", .{p.key});
                        try path.writer.print("/{s}", .{s});
                        try out.append(gpa, try path.toOwnedSlice());
                    }
                } else if (top.object) top.expect_key = true;
            },
            .allocated_number => if (stack.items.len != 0 and stack.items[stack.items.len - 1].object) {
                stack.items[stack.items.len - 1].expect_key = true;
            },
            .true, .false, .null => if (stack.items.len != 0 and stack.items[stack.items.len - 1].object) {
                stack.items[stack.items.len - 1].expect_key = true;
            },
            .end_of_document => return,
            else => return error.UnexpectedToken,
        }
    }
}

test "the document parses STRICTLY — no key repeats inside its object across every family (a strict parser refuses DuplicateField; brk.py, the smoke and every tool read ONE document)" {
    var r = Renderer.init(testing.allocator, .{ .build = .{ .train = "0.1.0", .commit = "abc", .profile = "gate" }, .mount = .{ .uid = 7, .pid = 4242, .mountpoint = "/mnt/x", .wire_endpoint = "10.0.0.7:39123" } });
    defer r.deinit();
    const p = try r.render();
    defer p.deinit(testing.allocator);
    var dups: std.ArrayList([]u8) = .empty;
    defer {
        for (dups.items) |d| testing.allocator.free(d);
        dups.deinit(testing.allocator);
    }
    try duplicateKeys(testing.allocator, p.bytes(), &dups);
    for (dups.items) |d| std.debug.print("\n--- .stats repeats {s} ---", .{d});
    try testing.expectEqual(@as(usize, 0), dups.items.len);
    var parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, p.bytes(), .{ .duplicate_field_behavior = .@"error" });
    parsed.deinit();
}

test "duplicateKeys names a repeated key by its path, nested and at the top, and nothing in a clean document" {
    var dups: std.ArrayList([]u8) = .empty;
    defer {
        for (dups.items) |d| testing.allocator.free(d);
        dups.deinit(testing.allocator);
    }
    try duplicateKeys(testing.allocator, "{\"a\":{\"x\":1,\"y\":[1,{\"x\":2}],\"x\":true},\"b\":\"s\",\"b\":null,\"c\":{\"x\":1}}", &dups);
    try testing.expectEqual(@as(usize, 2), dups.items.len);
    try testing.expectEqualStrings("/a/x", dups.items[0]);
    try testing.expectEqualStrings("/b", dups.items[1]);
    for (dups.items) |d| testing.allocator.free(d);
    dups.clearRetainingCapacity();
    try duplicateKeys(testing.allocator, "{\"a\":{\"x\":1},\"b\":{\"x\":1}}", &dups);
    try testing.expectEqual(@as(usize, 0), dups.items.len);
}

test "render: the document parses, names every family in the schema's order with daemon last, ends with ONE newline, and the size is exactly the served bytes" {
    var r = Renderer.init(testing.allocator, .{ .build = .{ .train = "0.1.0", .commit = "abc", .profile = "gate" }, .mount = .{ .uid = 7, .pid = 4242, .mountpoint = "/mnt/x", .mount_id = 77, .wire_endpoint = "10.0.0.7:39123" } });
    defer r.deinit();
    const p = try r.render();
    defer p.deinit(testing.allocator);
    const text = p.bytes();
    try testing.expect(std.mem.endsWith(u8, text, "}\n"));
    try testing.expect(!std.mem.endsWith(u8, text, "}\n\n"));
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(testing.allocator);
    try scanJson(testing.allocator, text[0 .. text.len - 1], &keys);
    try testing.expectEqual(families.len, keys.items.len);
    for (families, keys.items) |f, k| try testing.expectEqualStrings(f.name, k);
    try testing.expectEqualStrings("daemon", keys.items[keys.items.len - 1]);
    try testing.expect(std.mem.indexOf(u8, text, "\"build\":{\"train\":\"0.1.0\",\"commit\":\"abc\",\"profile\":\"gate\"}") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"mountpoint\":\"/mnt/x\"") != null);
    // The daemon's pid and the wire endpoint ride the mount family: what
    // `umount` signals and what a joiner dials.
    try testing.expect(std.mem.indexOf(u8, text, "\"pid\":4242,\"mountpoint\":") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"mountpoint\":\"/mnt/x\",\"mount_id\":77,") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"wire_endpoint\":\"10.0.0.7:39123\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"invariant_tripwires\":") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"lock_ticked_reregisters\":") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"fuse_op_watchdog_overdue\":") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"open_count_stranded\":") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"meta_kv_checkpoints\":") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"stats_builds\":") != null);
    try testing.expectEqual(p.len, text.len);
}

test "PR-2 accounting: native PR tripwires have an explicit generated JSON family" {
    var r = Renderer.init(testing.allocator, .{});
    defer r.deinit();
    const p = try r.render();
    defer p.deinit(testing.allocator);
    if (is_linux) {
        try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"native_pr\":{\"pr_issue_wait_failures\":") != null);
        try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"pr_issue_cqe_mismatches\":") != null);
    }
}

test "every instrument declared in a generated namespace is a key of the document (declared ⇒ exported)" {
    var r = Renderer.init(testing.allocator, .{});
    defer r.deinit();
    const p = try r.render();
    defer p.deinit(testing.allocator);
    const text = p.bytes();
    inline for (.{ node_cache.stats, tree.stats, smo.stats, leaf_merge.stats, alloc_ext, journal, ledger, record.stats, key.stats, tx.stats, economy.stats, inos.stats, dlm, heap_law.stats, node, node_snapshot.stats, node_state_core, checkpoint.stats, lifecycle, op_guard, open_table, watchdog, kv_fs, virtual_inodes.stats, codec, placement, tick, arc_swap, lock_order, if (is_linux) guard.pr_linux.stats else struct {}, transform.stats, write_seams.stats, stats, sym.stats, sym.manager.stats, sym.join.stats, sym.slots.stats, sym.slots.door.stats, sym.slots.acquire.stats, sym.slots.handover.stats, sym.slots.page_budget.stats, sym.slots.resolve.stats, sym.slots.tails_spill.stats, sym.tokens.table.stats, sym.tokens.cache.stats, sym.tokens.divert.stats, sym.tokens.ro.stats, sym.xv.intent.stats, sym.xv.applier.stats, sym.xv.guards.stats, sym.xv.dir_rename.stats, sym.xv.ops.stats, sym.xv.record_ship.stats, sym.xv.stripe.stats, kv_fs_stripes.stats, move_gate.stats, lock_service.stats, lock_service, guard.member_fence.stats }) |Ns| {
        inline for (comptime counters.instrumentNames(Ns)) |name| {
            const T = @TypeOf(@field(Ns, name));
            const k = if (T == counters.Tripwire) @field(Ns, name).site else name;
            var needle_buf: [256]u8 = undefined;
            const needle = try std.fmt.bufPrint(&needle_buf, "\"{s}\":", .{k});
            if (std.mem.indexOf(u8, text, needle) == null) {
                std.debug.print("\n--- instrument {s} not exported ---\n", .{k});
                return error.InstrumentNotExported;
            }
        }
    }
}

test "invariant_tripwire_sites carries a fired site with its count beside the total; unfired sites are absent" {
    const S = struct {
        var tw: counters.Tripwire = .init("stats_test_fired_site");
    };
    log.testing.expectErrorLogs(1);
    S.tw.fire("the stats test fired it");
    try log.testing.expectAllFired();
    var r = Renderer.init(testing.allocator, .{});
    defer r.deinit();
    const p = try r.render();
    defer p.deinit(testing.allocator);
    const text = p.bytes();
    const sites_at = std.mem.indexOf(u8, text, "\"invariant_tripwire_sites\":{").?;
    const sites_end = std.mem.indexOfPos(u8, text, sites_at, "}").?;
    const sites = text[sites_at..sites_end];
    try testing.expect(std.mem.indexOf(u8, sites, "\"stats_test_fired_site\":1") != null);
    try testing.expect(std.mem.indexOf(u8, sites, "never_fired_site") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"tripwire_sites_overflow\":0") != null);
}

test "the key census is opt-in: the keys are present-and-empty off, read live (not memoised) from the environment, and a bound seam writes when armed" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    const Seam = struct {
        fn write(_: *anyopaque, w: *Writer) Error!void {
            try w.writeAll("{\"read_lru_keys\":[\"k1\"],\"active_writes\":{\"7\":[0,1]}}");
        }
    };
    var dummy: u8 = 0;
    var r = Renderer.init(testing.allocator, .{ .env = &env, .key_census = .{ .ctx = &dummy, .write = Seam.write } });
    defer r.deinit();
    {
        const p = try r.render();
        defer p.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"stats_key_census\":false") != null);
        try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"census\":{\"read_lru_keys\":[],\"write_lru_keys\":[],\"nvme_read_cache_block_keys\":[],\"nvme_staged_write_file_ids\":[],\"pack_open_blocks_census\":[],\"active_writes\":{}}") != null);
    }
    try env.put("SQUEEZEFS_STATS_KEY_CENSUS", "1");
    {
        const p = try r.render();
        defer p.deinit(testing.allocator);
        try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"stats_key_census\":true") != null);
        try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"census\":{\"read_lru_keys\":[\"k1\"]") != null);
    }
    try env.put("SQUEEZEFS_STATS_KEY_CENSUS", "0");
    const p = try r.render();
    defer p.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"stats_key_census\":false") != null);
}

test "quiesce: a render in flight holds the latch (quiesce returns only after it left); past the latch a render is refused and a log dump renders nothing" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("SQUEEZEFS_STATS_KEY_CENSUS", "1");
    // The census seam holds the render inside its write until released.
    const Hold = struct {
        entered: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        seq: std.atomic.Value(u32) = .init(0),
        finished_at: u32 = undefined,
        quiesced_at: u32 = undefined,

        fn write(ctx: *anyopaque, w: *Writer) Error!void {
            const h: *@This() = @ptrCast(@alignCast(ctx));
            h.entered.store(true, .release);
            while (!h.release.load(.acquire)) std.Thread.yield() catch {};
            try writeEmptyCensus(w);
            // Stamped INSIDE the render (before its `leave`): quiesce may
            // return the instant the render leaves, ahead of anything the
            // render thread does after `render()` returns.
            h.finished_at = h.seq.fetchAdd(1, .seq_cst);
        }
        fn renderThread(r: *Renderer, out: *Allocator.Error!Payload) void {
            out.* = r.render();
        }
        fn quiesceThread(r: *Renderer, h: *@This()) void {
            r.quiesce(testing.io);
            h.quiesced_at = h.seq.fetchAdd(1, .seq_cst);
        }
    };
    var hold: Hold = .{};
    var r = Renderer.init(testing.allocator, .{ .env = &env, .key_census = .{ .ctx = &hold, .write = Hold.write }, .io = testing.io });
    defer r.deinit();
    var held: Allocator.Error!Payload = error.OutOfMemory;
    const t = try std.Thread.spawn(.{}, Hold.renderThread, .{ &r, &held });
    while (!hold.entered.load(.acquire)) std.Thread.yield() catch {};
    const q = try std.Thread.spawn(.{}, Hold.quiesceThread, .{ &r, &hold });
    // The latch closes first thing; a render arriving now is refused while
    // the held one is still in flight.
    while (!r.closed.load(.seq_cst)) std.Thread.yield() catch {};
    try testing.expectError(error.OutOfMemory, r.render());
    try testing.expectEqual(@as(u32, 1), r.inflight.load(.seq_cst));
    hold.release.store(true, .release);
    t.join();
    q.join();
    const p = try held;
    defer p.deinit(testing.allocator);
    try testing.expect(p.len > 2);
    // quiesce returned only after the held render's body ran and it left.
    try testing.expectEqual(@as(u32, 0), hold.finished_at);
    try testing.expectEqual(@as(u32, 1), hold.quiesced_at);
    try testing.expectEqual(@as(u32, 0), r.inflight.load(.seq_cst));
    try testing.expectError(error.OutOfMemory, r.render());
    // A log dump past the latch enters nothing (no family logged: the
    // renderer's count stays 0 throughout).
    logFamilies(&r);
    try testing.expectEqual(@as(u32, 0), r.inflight.load(.seq_cst));
}

test "op_profile is the ONE armed-only family: absent off, present on; the disarmed `ops` family's bytes are identical across a toggle" {
    op_trace.setArmedForTest(false);
    defer op_trace.setArmedForTest(false);
    var src: Sources = .{};
    var a: Writer.Allocating = .init(testing.allocator);
    defer a.deinit();
    try writeOps(&src, &a.writer);
    try testing.expect(std.mem.indexOf(u8, a.written(), "fuse_op_phase_ns") == null);
    try testing.expect(std.mem.startsWith(u8, a.written(), "{\"fuse_op_latency_ns\":{\"lookup\":{\"buckets\":"));
    op_trace.setArmedForTest(true);
    var b: Writer.Allocating = .init(testing.allocator);
    defer b.deinit();
    try writeOps(&src, &b.writer);
    try testing.expect(std.mem.indexOf(u8, b.written(), "\"fuse_op_phase_ns\":{\"lookup\":{\"handler_to_backend\":{\"buckets\":") != null);
    op_trace.setArmedForTest(false);
    var c: Writer.Allocating = .init(testing.allocator);
    defer c.deinit();
    try writeOps(&src, &c.writer);
    try testing.expectEqualStrings(a.written(), c.written());
}

test "the A/B levers set non-default ride the mount family; a default-valued lever does not" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("SQUEEZEFS_WRITE_SHARED", "0");
    try env.put("SQUEEZEFS_NUMA", "on");
    var src: Sources = .{ .env = &env };
    var a: Writer.Allocating = .init(testing.allocator);
    defer a.deinit();
    try writeMount(&src, &a.writer);
    try testing.expect(std.mem.indexOf(u8, a.written(), "\"ab_levers\":{\"SQUEEZEFS_WRITE_SHARED\":\"0\"}") != null);
}

test "closure identities are computed booleans over one snapshot" {
    const c: Closure = .{ .admission_bytes = 10, .transport_write_bytes = 10, .read_user_bytes = 5, .read_copy_bytes = 4, .terminal_frees = 3, .reclaim_queued_plus_elided = 3, .mint_abandons = 1, .mint_abandons_bound = 0, .parked_commits = 2, .unparked_commits = 2, .data_device_read_bytes = 8192, .device_read_arms = 4096 };
    try testing.expect(c.admissionClosed() and !c.readCopyClosed() and c.reclaimClosed() and !c.mintAbandonsBounded() and c.parksClosed() and !c.deviceReadClosed());
    var a: Writer.Allocating = .init(testing.allocator);
    defer a.deinit();
    try c.writeJson(&a.writer);
    try testing.expectEqualStrings("{\"admission_ledger_closed\":true,\"read_copy_ledger_closed\":false,\"reclaim_ledger_closed\":true,\"mint_abandons_bounded\":false,\"transport_parks_closed\":true,\"device_read_ledger_closed\":false}", a.written());
    // The live fold runs on every host (zeros close every identity on an idle process).
    _ = closure();
}

/// Counts allocator calls by kind (the allocation-law pin).
const CountingAllocator = struct {
    inner: Allocator,
    allocs: usize = 0,
    resizes: usize = 0,
    remaps: usize = 0,
    frees: usize = 0,

    fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }
    const vtable: Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.allocs += 1;
        return self.inner.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, buf: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.resizes += 1;
        return self.inner.rawResize(buf, a, new_len, ra);
    }
    fn remap(ctx: *anyopaque, buf: []u8, a: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.remaps += 1;
        return self.inner.rawRemap(buf, a, new_len, ra);
    }
    fn free(ctx: *anyopaque, buf: []u8, a: std.mem.Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.frees += 1;
        self.inner.rawFree(buf, a, ra);
    }
};

test "allocation law: after the warm-up render a render is exactly ONE allocation (the payload) and no resize; the hint is last + 12.5 % + a page" {
    try testing.expectEqual(FIRST_RENDER_CAPACITY, capacityHint(0));
    try testing.expectEqual(@as(usize, 80_000 + 10_000 + 4096), capacityHint(80_000));
    var ca: CountingAllocator = .{ .inner = testing.allocator };
    var r = Renderer.init(ca.allocator(), .{});
    defer r.deinit();
    const warm = try r.render();
    warm.deinit(ca.allocator());
    const before = ca;
    const p = try r.render();
    defer p.deinit(ca.allocator());
    try testing.expectEqual(before.allocs + 1, ca.allocs);
    try testing.expectEqual(before.resizes, ca.resizes);
    try testing.expectEqual(before.remaps, ca.remaps);
    try testing.expect(p.buf.len >= p.len);
    try testing.expectEqual(r.last_len.load(.monotonic), p.len);
}

test "allocation law under fabric controllers (linux): with three fabric controllers in the sampled sysfs the sampler borrows nothing from the render — the render after the warm-up is still exactly ONE allocation, and the fabric gauges read the controllers the SAMPLER saw (a render samples nothing)" {
    if (!is_linux) return testkit.skip(@src(), .no_linux, "the fabric sampler reads sysfs");
    var fx = nvmet_initiator.Fixture.init(testing.allocator, testing.io, "stats-law") catch return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer fx.deinit();
    try fx.controller(0, "pcie", "live", "nqn.local", "", "", "");
    try fx.controller(1, "tcp", "connecting", "nqn.sub-a", "nqn.host", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "traddr=10.0.0.1,trsvcid=4420");
    try fx.controller(2, "loop", "live", "nqn.sub-b", "nqn.host", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "traddr=,trsvcid=");
    try fx.controller(3, "tcp", "live", "nqn.sub-c", "nqn.host", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "traddr=10.0.0.2,trsvcid=4420");
    nvmet_initiator.test_sysfs_root = fx.root;
    defer nvmet_initiator.test_sysfs_root = null;
    var ca: CountingAllocator = .{ .inner = testing.allocator };
    var r = Renderer.init(ca.allocator(), .{});
    defer r.deinit();
    // A render before any sample reports no controller: the walk is the
    // sampler's, never the render's.
    const unsampled = try r.render();
    try testing.expect(std.mem.indexOf(u8, unsampled.bytes(), "\"fabric_controllers\":3") == null);
    unsampled.deinit(ca.allocator());
    r.sample();
    const warm = try r.render();
    warm.deinit(ca.allocator());
    try testing.expectEqual(@as(u64, 3), nvmet_stats.fabric_controllers.load());
    const before = ca;
    const p = try r.render();
    defer p.deinit(ca.allocator());
    try testing.expectEqual(before.allocs + 1, ca.allocs);
    try testing.expectEqual(before.resizes, ca.resizes);
    try testing.expectEqual(before.remaps, ca.remaps);
    try testing.expectEqual(before.frees, ca.frees);
    try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"fabric_controllers\":3") != null);
    try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"fabric_ctrl_not_live\":1") != null);
}

test "renderConfig: build + mount + the set writer's object + the URIs, one newline" {
    var r = Renderer.init(testing.allocator, .{ .mount = .{ .sqmeta_uri = "sqmeta:///dev/m", .sqdata_uri = "sqdata:///dev/d" } });
    defer r.deinit();
    const Set = struct {
        fn write(_: *anyopaque, w: *Writer) Error!void {
            try w.writeAll("{\"block_size\":4194304}");
        }
    };
    var dummy: u8 = 0;
    const p = try r.renderConfig(Set.write, &dummy);
    defer p.deinit(testing.allocator);
    var keys: std.ArrayList([]const u8) = .empty;
    defer keys.deinit(testing.allocator);
    try scanJson(testing.allocator, p.bytes()[0 .. p.len - 1], &keys);
    try testing.expectEqual(@as(usize, 5), keys.items.len);
    try testing.expectEqualStrings("set", keys.items[2]);
    try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"set\":{\"block_size\":4194304},\"sqmeta_uri\":\"sqmeta:///dev/m\",\"sqdata_uri\":\"sqdata:///dev/d\"}\n") != null);
}

test "render: eight threads rendering ONE renderer concurrently beside a sampler thread (the CPU census walking /proc/self/task, published through the seqlock) — no render walks /proc (the ledger is the sampler's alone), every document parses, every CPU family read is a whole sample (Σ classes ≤ total), the classes never fall" {
    if (!is_linux) return testkit.skip(@src(), .other_step, "the CPU ledger walks /proc/self/task");
    const Shared = struct {
        r: *Renderer,
        render_errors: std.atomic.Value(u32) = .init(0),
        json_errors: std.atomic.Value(u32) = .init(0),
        cpu_errors: std.atomic.Value(u32) = .init(0),
        monotonic_errors: std.atomic.Value(u32) = .init(0),
        stop: std.atomic.Value(bool) = .init(false),
        fn checkCpu(s: *@This(), sample: cpu_class.Sample, previous: *[cpu_class.class_count]u64) void {
            var sum: u64 = 0;
            for (sample.by_class, 0..) |n, c| {
                sum += n;
                if (n < previous[c]) _ = s.monotonic_errors.fetchAdd(1, .monotonic);
                previous[c] = n;
            }
            if (sum > sample.total_ns and s.cpu_errors.fetchAdd(1, .monotonic) == 0)
                std.debug.print("CPU STRESS overflow: total={d} sum={d} classes={any}\n", .{ sample.total_ns, sum, sample.by_class });
        }
        fn render(s: *@This()) void {
            var previous_document: [cpu_class.class_count]u64 = @splat(0);
            var previous_read: [cpu_class.class_count]u64 = @splat(0);
            var i: usize = 0;
            while (i < 40) : (i += 1) {
                const p = s.r.render() catch |err| {
                    std.debug.print("CPU STRESS render error: {s}\n", .{@errorName(err)});
                    _ = s.render_errors.fetchAdd(1, .monotonic);
                    return;
                };
                defer p.deinit(s.r.gpa);
                var parsed = std.json.parseFromSlice(std.json.Value, s.r.gpa, p.bytes(), .{ .duplicate_field_behavior = .@"error" }) catch |err| {
                    std.debug.print("CPU STRESS JSON error: {s}\n", .{@errorName(err)});
                    _ = s.json_errors.fetchAdd(1, .monotonic);
                    return;
                };
                defer parsed.deinit();
                const cpu = parsed.value.object.get("cpu").?.object;
                const classes = cpu.get("daemon_cpu_ns_by_class").?.object;
                var document: cpu_class.Sample = .{ .total_ns = @intCast(cpu.get("daemon_cpu_ns").?.integer), .by_class = undefined };
                for (&document.by_class, 0..) |*n, c| n.* = @intCast(classes.get(cpu_class.className(c)).?.integer);
                s.checkCpu(document, &previous_document);
                s.checkCpu(s.r.cpu_sample.read(), &previous_read);
            }
        }
        fn sampleLoop(s: *@This()) void {
            while (!s.stop.load(.acquire)) s.r.sample();
        }
    };
    var r = Renderer.init(testing.allocator, .{ .gpa = testing.allocator, .io = testing.io });
    defer r.deinit();
    var s: Shared = .{ .r = &r };
    const sampler = try std.Thread.spawn(.{}, Shared.sampleLoop, .{&s});
    var threads: [8]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Shared.render, .{&s});
    for (threads) |t| t.join();
    s.stop.store(true, .release);
    sampler.join();
    try testing.expectEqual(@as(u32, 0), s.render_errors.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), s.json_errors.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), s.cpu_errors.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), s.monotonic_errors.load(.monotonic));
    // The ledger is whole after the storm, and the document carries it.
    r.sample();
    const p = try r.render();
    defer p.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, p.bytes(), "\"daemon_cpu_ns_by_class\":{") != null);
    // The sampler, not the render, moves the census: a render after the
    // sampler stopped reports the same total as the one before it.
    const total_before = r.cpu_sample.read().total_ns;
    const again = try r.render();
    again.deinit(testing.allocator);
    try testing.expectEqual(total_before, r.cpu_sample.read().total_ns);
    try testing.expect(total_before > 0);
}

test "the family table: every name once; familyByName resolves" {
    for (families, 0..) |f, i| {
        for (families[i + 1 ..]) |g| try testing.expect(!std.mem.eql(u8, f.name, g.name));
        try testing.expectEqual(&families[i], familyByName(f.name).?);
    }
    try testing.expect(familyByName("nope") == null);
}
