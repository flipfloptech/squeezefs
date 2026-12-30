//! What a mount does about `flock`, `fcntl` and OFD locks (decision 0005): the
//! lock programs, the lock service and its clock, brought up around the session.
//!
//! Until PR-5 switches it on everywhere a mount leaves its locks to the kernel,
//! unless `SQUEEZEFS_TEST_CLUSTER_LOCKS` is set. A mount that asks and lacks
//! what it takes comes up all the same and answers every lock call ENOLCK, says
//! so once, and `squeezefs status` names what is missing (Q6).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;

comptime {
    if (builtin.os.tag != .linux) @compileError("cli/file_locks is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

const clock = @import("../core/clock.zig");
const log = @import("../core/log.zig");
const knobs = @import("../core/knobs.zig");
const sync = @import("../sync/sync.zig");
const exec = @import("../exec/exec.zig");
const fuse_geometry = @import("../fuse/geometry.zig");
const handler = @import("../fuse/handler.zig");
const transport = @import("../fuse/transport.zig");
const bpf = @import("../locks/bpf.zig");
const lock_service = @import("../locks/service.zig");
const stats = @import("../stats/stats.zig");

const SqzIo = exec.SqzIo;
const Dispatcher = handler.ring.RingDispatcher;

/// The restart clock's period: against waits of 4/9 of the request timeout
/// (6 s at the kernel's 15 s floor) and one second of grace per step.
const TICK_NS: u64 = 1 * std.time.ns_per_s;

/// Pinned: the service, its clock and the programs point into it.
pub const FileLocks = struct {
    sqz: *SqzIo,
    io: Io,
    posture: *stats.LockPosture,
    programs: bpf.Programs = .{},
    /// Live while `mode` is `.served`.
    service: Dispatcher.LockService = undefined,
    mode: transport.session.Locks = .kernel,
    wake: sync.Notify = .init,
    stopping: std.atomic.Value(bool) = .init(false),
    ticker: ?Io.Future(void) = null,

    /// Before the session. `timeout_s`: the request timeout the kernel will apply.
    pub fn arm(self: *FileLocks, gpa: std.mem.Allocator, env: *const std.process.Environ.Map, landing: lock_service.Landing, timeout_s: u16) void {
        const want = knobs.enumKnob("SQUEEZEFS_TEST_CLUSTER_LOCKS", env);
        if (std.mem.eql(u8, want, "off")) return;
        if (std.mem.eql(u8, want, "unloadable")) return self.refuse(.{ .what = "SQUEEZEFS_TEST_CLUSTER_LOCKS=unloadable (test seam)" });
        var why: bpf.Refusal = .{};
        self.programs.load(gpa, self.io, &why) catch return self.refuse(why);
        // Its own thread sleeps: not on this lane's.
        const proven = self.sqz.runBlocking(bpf.Programs.proveRestart, .{ &self.programs, &why }) catch blk: {
            why = .{ .what = "no thread to prove the lock-restart program" };
            break :blk error.Unavailable;
        };
        proven catch {
            self.programs.close();
            return self.refuse(why);
        };
        self.service = Dispatcher.LockService.init(gpa, .{
            // This mount is its own authority until PR-3.
            .member = .{ .id = 1, .epoch = 1 },
            .kernel = self.programs.kernel(),
            .landing = landing,
            .queues = fuse_geometry.MAX_QUEUES,
            .waits_per_queue = fuse_geometry.LOCK_WAIT_ENTRIES,
            .recycle_ns = lock_service.recycleNs(timeout_s),
        }) catch {
            self.programs.close();
            return self.refuse(.{ .what = "out of memory" });
        };
        self.mode = .served;
        self.posture.serve();
    }

    fn refuse(self: *FileLocks, why: bpf.Refusal) void {
        self.posture.refuse(why);
        self.say();
        if (self.mode == .kernel) self.mode = .refused;
    }

    fn say(self: *const FileLocks) void {
        log.warn("mount: flock and fcntl locks are not available on this mount, every lock call fails with ENOLCK: {s}", .{self.posture.missing()});
    }

    pub fn answers(self: *FileLocks) Dispatcher.Locks {
        return switch (self.mode) {
            .kernel => .kernel,
            .refused => .refused,
            .served => .{ .served = &self.service },
        };
    }

    /// The session is up: watch the mount's files and start the clock, then
    /// see one close marked on this very mount before anyone relies on it.
    pub fn start(self: *FileLocks, mountpoint: [:0]const u8, st_dev: ?u64) void {
        if (self.mode != .served) return;
        self.programs.setDevice(st_dev orelse return self.giveUp("the mount's device could not be read"));
        self.ticker = self.sqz.spawnMeta(run, .{self}) catch return self.giveUp("no task to restart waiting lock calls");
        var buf: [linux.PATH_MAX:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ mountpoint, handler.virtual_inodes.STATS_NAME }, 0) catch return self.giveUp("the mountpoint's path is too long to prove the close program");
        const ino = (self.sqz.runBlocking(lockAndClose, .{path.ptr}) catch null) orelse return self.giveUp("a trial lock on the mount failed");
        if (!self.service.closeSeen(ino)) return self.giveUp("the close program does not see this mount's files close");
        log.info("mount: flock and fcntl locks are served by this mount (test seam)", .{});
    }

    /// Lock and close a file of the mount: its inode, null = something failed.
    fn lockAndClose(path: [*:0]const u8) ?u64 {
        const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        const fd: linux.fd_t = @intCast(rc);
        defer _ = linux.close(fd);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &st)) != .SUCCESS) return null;
        // Shared: giving it up lands nothing.
        if (linux.errno(linux.flock(fd, std.posix.LOCK.SH | std.posix.LOCK.NB)) != .SUCCESS) return null;
        return st.ino;
    }

    fn giveUp(self: *FileLocks, what: []const u8) void {
        self.service.disable();
        self.refuse(.{ .what = what });
    }

    fn run(self: *FileLocks) void {
        while (true) {
            var n = self.wake.notified();
            _ = n.enable(self.io);
            if (self.stopping.load(.acquire)) {
                n.cancel(self.io);
                return;
            }
            const now = clock.monotonicNs();
            _ = n.waitUntilUncancelable(self.io, now + TICK_NS);
            if (self.stopping.load(.acquire)) return;
            self.service.tick(clock.monotonicNs());
        }
    }

    /// Before the session closes: every waiting call is answered, so that the
    /// close waits for none. Idempotent.
    pub fn stop(self: *FileLocks) void {
        if (self.mode != .served) return;
        self.stopping.store(true, .release);
        self.wake.notifyOne(self.io);
        if (self.ticker) |*t| t.await(self.io);
        self.ticker = null;
        self.service.stop();
    }

    /// After the session.
    pub fn deinit(self: *FileLocks) void {
        if (self.mode != .served) return;
        self.service.deinit();
        self.programs.close();
        self.mode = .kernel;
    }
};
