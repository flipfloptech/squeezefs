//! The guard's host readers (Linux): the local writer identity (boot id,
//! pid, `/proc/self/stat` start ticks, hostname), the dead-pid prover over
//! `/proc/<pid>/stat` and a pidfd (`startTicksOf`: the thread group's
//! death; `pin`, which the umount verb shares), and the
//! `/etc/nvme/{hostnqn,hostid}` defaults — READ ONLY (quirk Q7: a mount
//! never mints or writes host configuration; an absent file reads as
//! empty).
//!
//! ## Layer A's wait law (`flockExclusive`)
//!
//! A mount whose `flock(LOCK_EX | LOCK_NB)` is refused judges the HOLDER
//! each round, on kernel facts alone (never a request to it: a read of
//! its `.stats` would be an fd on its mount — a HOLDER to its stop's
//! census, and EBUSY to its own `umount2`):
//!
//! - not this binary (udev's block-device probes): waited out for
//!   `SHARED_LOCK_WAIT_NS`, then refused (the row below);
//! - this binary and EXITING — an orderly unmount in progress — waited
//!   out for `EXITING_HOLDER_WAIT_NS` (the orderly-exit ceiling), then
//!   refused. Exiting is one of (`Exiting`): the lock's creator pid is
//!   gone or a zombie while the lock stands (its supervisor's replay
//!   holds the guard's open file description — charter §5.2 "a
//!   successor's `flock` waits out the replay"; or its main thread is a
//!   zombie while its other threads finish the teardown); the pid is
//!   alive and its mount (its argv's mountpoint) has no FUSE entry in the
//!   mount table (its own `umount2` landed and the dismount pass runs — or it
//!   is still bringing up, which resolves to the next case within its
//!   own bound); the pid is alive and attached, and a `squeezefs umount
//!   <its mountpoint>` stands in the process table (the orderly stop's
//!   verb, alive from before its census to the daemon's exit — the
//!   analogue of the kernel's `s_umount`, which `umount(2)` takes at its
//!   start and `mount(2)` serializes behind; xfstests generic/604);
//! - this binary and LIVE (alive, attached, no verb in flight): refused
//!   AT ONCE — the single-writer law. A holder that is no mount verb (an
//!   offline verb's door) is live too.
//!
//! The holder is named exactly when this process holds the locking
//! description (its own fdinfo: a live holder of this process refuses at
//! once, the supervisor's replay hold is `replay` from the first round);
//! any other off `/proc/locks`, whose census can tear (`writerFlockHeld`).
//! A round that names no exclusive locker keeps the last judgement —
//! before any, the holder is one this binary cannot name (the first class)
//! — and one that saw no flock at all counts in no class (`lockerOf`).
//!
//! What this does not see: a holder stopped by a raw `kill -TERM` with
//! its mount still attached (its census and drains, sub-second) — a mount
//! racing that window refuses as before; once its mount leaves the table
//! the wait applies.

const std = @import("std");
const fuzzkit = @import("../../core/fuzzkit.zig");
const testkit = @import("../../core/testkit.zig");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const claim = @import("claim.zig");
const clock = @import("../../core/clock.zig");
const counters = @import("../../core/counters.zig");
const log = @import("../../core/log.zig");
const mountinfo = @import("../../core/mountinfo.zig");
const tick_law = @import("../../sync/tick.zig");
const args = @import("../../cli/args.zig");
const umount_verb = @import("../../cli/umount.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("guard/proc is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

/// Read a small file whole with raw syscalls (control path at open and
/// every 10 s; procfs reports size 0 so the read is buffer-driven).
pub fn readSmall(path: [*:0]const u8, buf: []u8) ?[]const u8 {
    return readPaged(path, buf, null);
}

/// `readSmall`, running `between` after the first `read(2)` (a seq_file
/// serves one page per call).
fn readPaged(path: [*:0]const u8, buf: []u8, between: ?*const TestSeams.Hook) ?[]const u8 {
    return switch (readErrno(path, buf, between)) {
        .text => |t| t,
        .errno => null,
    };
}

/// A read's text, or the errno of the `open(2)` or `read(2)` that failed.
const ReadResult = union(enum) { text: []const u8, errno: linux.E };

/// `readPaged` naming the errno that failed it.
fn readErrno(path: [*:0]const u8, buf: []u8, between: ?*const TestSeams.Hook) ReadResult {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return .{ .errno = linux.errno(rc) };
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var total: usize = 0;
    while (total < buf.len) {
        const n = linux.read(fd, buf.ptr + total, buf.len - total);
        if (linux.errno(n) != .SUCCESS) return .{ .errno = linux.errno(n) };
        if (n == 0) break;
        if (total == 0) if (between) |h| h.call(h.ctx);
        total += n;
    }
    return .{ .text = buf[0..total] };
}

/// Test seams (compiled out of the product; one load when unarmed).
pub const TestSeams = struct {
    /// Runs in a census's `/proc/locks` read between its first page and the
    /// next `read(2)` — the instant the seq_file has released the lock table.
    between_locks_pages: std.atomic.Value(?*const Hook) = .init(null),
    /// Refuses the open of `/proc/<pid>/stat` for one pid with an errno —
    /// what fd exhaustion (EMFILE, ENFILE), ENOMEM or hidepid (EACCES)
    /// answer for a process that lives.
    stat_fault: std.atomic.Value(?*const StatFault) = .init(null),

    pub const StatFault = struct { pid: u32, errno: linux.E };

    pub const Hook = struct {
        ctx: *anyopaque,
        call: *const fn (ctx: *anyopaque) void,
    };
};

pub var test_seams: TestSeams = .{};

/// `/proc/sys/kernel/random/boot_id` as its 16 uuid bytes; zero when
/// unreadable or malformed (the gate treats zero as "proves nothing").
pub fn bootId() [16]u8 {
    var buf: [64]u8 = undefined;
    const text = readSmall("/proc/sys/kernel/random/boot_id", &buf) orelse return @splat(0);
    return parseUuid(std.mem.trim(u8, text, " \t\r\n")) orelse @splat(0);
}

/// `8-4-4-4-12` hex, or 32 bare hex digits.
pub fn parseUuid(text: []const u8) ?[16]u8 {
    var out: [16]u8 = undefined;
    var n: usize = 0;
    var hi: ?u8 = null;
    for (text) |ch| {
        if (ch == '-') continue;
        const v: u8 = switch (ch) {
            '0'...'9' => ch - '0',
            'a'...'f' => ch - 'a' + 10,
            'A'...'F' => ch - 'A' + 10,
            else => return null,
        };
        if (hi) |h| {
            if (n == 16) return null;
            out[n] = (h << 4) | v;
            n += 1;
            hi = null;
        } else hi = v;
    }
    if (hi != null or n != 16) return null;
    return out;
}

/// THE death proof (decision 0003 §DF.17, §DF.19): what the kernel says
/// of the process `pid`.
pub const Life = union(enum) {
    /// A thread of its THREAD GROUP runs: its start ticks (field 22 of
    /// `/proc/<pid>/stat`, clock ticks since boot). A running or stopped
    /// main thread is a live group; so is a main thread that exited first
    /// (it reads `Z` while the group's other threads still run, hold its
    /// fd table and can still issue I/O), judged on a pidfd (`pin`),
    /// readable only once no thread is left (`pidfd_poll`).
    alive: u64,
    /// Every thread of it has exited — a zombie whose group is empty, a
    /// task its parent is reaping (`X`), a released pid: none holds an fd
    /// (`do_exit` closes a thread's files before its `exit_notify`) — or
    /// no such process (ENOENT, ESRCH).
    dead,
    /// The kernel refused a read other than "no such process": the stat's
    /// open or read (EMFILE, ENFILE under fd exhaustion; ENOMEM; EACCES
    /// under hidepid), or the pidfd a `Z`/`X` stat is judged on. It proves
    /// nothing, so it is never read as dead (`unproven`: logged).
    unproven: linux.E,
};

pub fn lifeOf(pid: u32) Life {
    var buf: [1024]u8 = undefined;
    const text = switch (readStat(pid, &buf)) {
        .text => |t| t,
        .gone => return .dead,
        .unreadable => |e| return unproven(pid, e),
    };
    const ticks = parseStartTicks(text) orelse return unproven(pid, .INVAL);
    if (!statExited(text)) return .{ .alive = ticks };
    switch (pin(@intCast(pid), ticks)) {
        .pinned => |p| {
            defer p.close();
            return if (p.exited()) .dead else .{ .alive = ticks };
        },
        .gone => return .dead,
        .refused => |e| return unproven(pid, e),
    }
}

/// Is the incarnation (`pid`, `start_ticks`) alive (`lifeOf`)? Another
/// process under a reissued pid is not it; an unproven read is.
pub fn incarnationAlive(pid: u32, start_ticks: u64) bool {
    return switch (lifeOf(pid)) {
        .alive => |t| t == start_ticks,
        .dead => false,
        .unproven => true,
    };
}

/// The claim prover's view of `lifeOf` (`claim.PidProbe.startTicksOf`):
/// the start ticks while the group lives, null once it is dead, and
/// `claim.TICKS_UNPROVEN` for an unproven read, which no judgement reads
/// as dead.
pub fn startTicksOf(pid: u32) ?u64 {
    return switch (lifeOf(pid)) {
        .alive => |t| t,
        .dead => null,
        .unproven => claim.TICKS_UNPROVEN,
    };
}

/// One line a second at most: a host out of fds would log every probe.
var unproven_last_log_s: std.atomic.Value(u64) = .init(0);

fn unproven(pid: u32, e: linux.E) Life {
    const now = clock.realtimeCoarseS();
    if (unproven_last_log_s.swap(now, .monotonic) != now) log.warn("pid {d}: the kernel refused to read its life ({t}) — no proof that it is dead, so it reads ALIVE (one line a second at most)", .{ pid, e });
    return .{ .unproven = e };
}

/// `/proc/<pid>/stat`'s start ticks in ANY state (`parseStartTicks`): with
/// the pid, a process's identity for this boot.
pub const StatTicks = union(enum) {
    ticks: u64,
    /// No such process (ENOENT, ESRCH).
    gone,
    /// Any other refusal (`Life.unproven`'s), or a stat with no field 22.
    unreadable: linux.E,
};

pub fn startTicksAnyState(pid: u32) StatTicks {
    var buf: [1024]u8 = undefined;
    return switch (readStat(pid, &buf)) {
        .text => |t| if (parseStartTicks(t)) |ticks| .{ .ticks = ticks } else .{ .unreadable = .INVAL },
        .gone => .gone,
        .unreadable => |e| .{ .unreadable = e },
    };
}

/// `/proc/<pid>/stat` whole (raw syscalls): ENOENT (the pid's directory is
/// gone) and ESRCH (its task exited between the open and the read) are no
/// such process; every other errno is unreadable, never gone.
fn readStat(pid: u32, buf: []u8) union(enum) { text: []const u8, gone, unreadable: linux.E } {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/stat", .{pid}, 0) catch unreachable; // "/proc/" + a u32 + "/stat" fits 64
    const fault: ?linux.E = if (builtin.is_test) faulted(pid) else null;
    const got: ReadResult = if (fault) |e| .{ .errno = e } else readErrno(path.ptr, buf, null);
    return switch (got) {
        .text => |t| .{ .text = t },
        .errno => |e| switch (e) {
            .NOENT, .SRCH => .gone,
            else => .{ .unreadable = e },
        },
    };
}

/// The seam's errno for `pid`'s stat open (`TestSeams.stat_fault`).
fn faulted(pid: u32) ?linux.E {
    const f = test_seams.stat_fault.load(.acquire) orelse return null;
    return if (f.pid == pid) f.errno else null;
}

/// Field 22 of a `/proc/<pid>/stat` line (start time), in any state. The
/// comm field is parenthesised and may hold spaces and parens, so the
/// parse resumes after the LAST ')'.
pub fn parseStartTicks(stat: []const u8) ?u64 {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    if (close + 2 > stat.len) return null;
    // After ") " comes field 3 (state); field 22 is 19 fields later.
    var it = std.mem.tokenizeScalar(u8, stat[close + 2 ..], ' ');
    var idx: usize = 3;
    while (it.next()) |tok| : (idx += 1) {
        if (idx == 22) return std.fmt.parseInt(u64, tok, 10) catch null;
    }
    return null;
}

/// Has the task of a `/proc/<pid>/stat` line exited: state `Z` (a zombie,
/// its parent has not reaped it) or `X` (its parent's wait is reaping it)?
/// Of a process that is its MAIN thread alone: the other threads of its
/// group may still run (`startTicksOf` judges the group).
pub fn statExited(stat: []const u8) bool {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return false;
    const rest = std.mem.trimStart(u8, stat[close + 1 ..], " ");
    return rest.len != 0 and (rest[0] == 'Z' or rest[0] == 'X');
}

/// A process pinned by a pidfd (`pin`): a signal through it reaches exactly
/// that process, and its readiness is its whole thread group's exit.
pub const Pinned = struct {
    fd: linux.fd_t,

    /// Has the whole thread group exited? A pidfd reads POLLIN once the
    /// main thread has exited AND no thread of its group is left
    /// (`pidfd_poll`'s `delay_group_leader`); from then on a zombie, a task
    /// its parent is reaping and a released process all read exited, for
    /// good. A poll that fails reads as not yet.
    pub fn exited(self: Pinned) bool {
        var pfd = [1]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
        const rc = linux.poll(&pfd, 1, 0);
        return linux.errno(rc) == .SUCCESS and rc == 1 and pfd[0].revents & linux.POLL.IN != 0;
    }

    pub fn close(self: Pinned) void {
        _ = linux.close(self.fd);
    }
};

pub const PinOutcome = union(enum) {
    pinned: Pinned,
    /// Gone already (ESRCH), or the pid now names another process (its
    /// start ticks differ from the ones read before).
    gone,
    /// `pidfd_open` refused with this errno — EINVAL and ENOSYS cannot
    /// happen on the kernel floor (≥ 7.3; pidfd_open is 5.3's), ENOENT is
    /// a thread's id (no process's), EMFILE/ENFILE/ENOMEM/ENODEV a
    /// resource — or the start ticks' re-read did (`StatTicks.unreadable`:
    /// the open can take the last free fd). Never read as dead.
    refused: linux.E,
};

/// Pin the process `pid` whose start ticks were read as `start_ticks`: a
/// pidfd on the pid, the start ticks re-read after the open (any state)
/// equal to them — the process then lived from that read through the open
/// (a pid is never reissued while its process stands), so the pidfd is its.
pub fn pin(pid: linux.pid_t, start_ticks: u64) PinOutcome {
    const rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .SRCH => return .gone,
        else => |e| return .{ .refused = e },
    }
    const p: Pinned = .{ .fd = @intCast(rc) };
    switch (startTicksAnyState(@intCast(pid))) {
        .ticks => |t| if (t == start_ticks) return .{ .pinned = p },
        .gone => {},
        .unreadable => |e| {
            p.close();
            return .{ .refused = e };
        },
    }
    p.close();
    return .gone;
}

fn startTicksFn(_: ?*anyopaque, pid: u32) ?u64 {
    return startTicksOf(pid);
}

/// The ONE prover (`claim.PidProbe`) over procfs.
pub const probe: claim.PidProbe = .{ .ctx = null, .startTicksOf = startTicksFn };

/// The live process of this host whose incarnation is `writer_id` at
/// `slot` — `claim.Identity.writerId` over `local`'s boot id and hostname
/// and each process's pid and start ticks (a process whose every thread
/// has exited answers none, `lifeOf`). One `/proc` walk; null = none alive
/// (or `/proc` unreadable: no proof). The walk names only a pid it can
/// read: one whose stat is refused (hidepid's EACCES on another user's
/// process) is skipped, and a wrong "none" costs no safety — the joined
/// census then finds the page crashed, and the manager's join replays only
/// the whole identity's page (decision 0003 §DA.3), never a live one.
pub fn liveWriterPid(io: Io, local: claim.Identity, slot: u16, writer_id: u64) ?linux.pid_t {
    var proc_dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return null;
    defer proc_dir.close(io);
    var it = proc_dir.iterate();
    while (it.next(io) catch null) |ent| {
        const pid = std.fmt.parseInt(u32, ent.name, 10) catch continue; // a pid directory, decimal
        if (matchIncarnation(local, pid, slot, writer_id) == .yes) return @intCast(pid);
    }
    return null;
}

/// The §DA proof where a wrong "none" WOULD cost safety (decision 0004
/// §4.6: a successor ships a same-host page's death at its arm): `dead`
/// only when `/proc` was walked whole and every pid's stat was read — a
/// refused stat (hidepid's EACCES, EMFILE, a refused pidfd) could be the
/// writer, so the walk answers `unknown`, as does an unreadable `/proc`.
pub const WriterProof = union(enum) { alive: linux.pid_t, dead, unknown };

pub fn proveWriter(io: Io, local: claim.Identity, slot: u16, writer_id: u64) WriterProof {
    var proc_dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return .unknown;
    defer proc_dir.close(io);
    var it = proc_dir.iterate();
    var any_unproven = false;
    while (true) {
        const ent = (it.next(io) catch return .unknown) orelse return if (any_unproven) .unknown else .dead;
        const pid = std.fmt.parseInt(u32, ent.name, 10) catch continue; // a pid directory, decimal
        switch (matchIncarnation(local, pid, slot, writer_id)) {
            .yes => return .{ .alive = @intCast(pid) },
            .no => {},
            .unproven => any_unproven = true,
        }
    }
}

/// The proof for ONE pid a registry names (`host_fence.zig`): the live
/// process `pid` of this host (a thread of its group still runs,
/// `lifeOf`) IS the incarnation `writer_id` at `slot` — its start ticks
/// and this host's boot id and hostname recompute the writer id. A pid
/// whose stat the kernel refuses to read cannot be ruled out: true, so the
/// rule kills it or refuses, never prunes it as dead.
pub fn isWriterIncarnation(local: claim.Identity, pid: u32, slot: u16, writer_id: u64) bool {
    return matchIncarnation(local, pid, slot, writer_id) != .no;
}

/// The writer id is matched first, so a walk judges the life of that pid
/// alone (its pidfd, for a `Z`/`X` stat).
fn matchIncarnation(local: claim.Identity, pid: u32, slot: u16, writer_id: u64) enum { yes, no, unproven } {
    const ticks = switch (startTicksAnyState(pid)) {
        .ticks => |t| t,
        .gone => return .no,
        .unreadable => return .unproven,
    };
    const candidate: claim.Identity = .{ .boot_id = local.boot_id, .pid = pid, .start_ticks = ticks, .hostname_hash = local.hostname_hash };
    if (candidate.writerId(slot) != writer_id) return .no;
    return switch (lifeOf(pid)) {
        .alive => |t| if (t == ticks) .yes else .no,
        .dead => .no,
        .unproven => .unproven,
    };
}

/// This process's identity: boot id, pid, its own start ticks (0 when
/// `/proc/self/stat` is unreadable — then no later incarnation could ever
/// match it, which errs towards "alive"), the hostname's hash.
pub fn localIdentity() claim.Identity {
    var hb: [std.posix.HOST_NAME_MAX]u8 = undefined;
    const host = std.posix.gethostname(&hb) catch "";
    return .{
        .boot_id = bootId(),
        .pid = @intCast(linux.getpid()),
        .start_ticks = switch (startTicksAnyState(@intCast(linux.getpid()))) {
            .ticks => |t| t,
            .gone, .unreadable => 0,
        },
        .hostname_hash = claim.hostnameHash(host),
    };
}

/// The inode of a process's UTS namespace: two processes with the same value
/// read the same hostname, so this is what tells "another hostname for one set
/// on one host" (another namespace) from "the host's name changed while a
/// sibling runs" (this one) — decision 0004 §4.4.2's discriminator. `pid` 0 is
/// this process. Null = unreadable (the caller reports it under the namespace
/// reason, noting that).
pub fn utsNamespaceIno(pid: u32) ?u64 {
    var pb: [64]u8 = undefined;
    const path: [:0]const u8 = if (pid == 0) "/proc/self/ns/uts" else std.fmt.bufPrintSentinel(&pb, "/proc/{d}/ns/uts", .{pid}, 0) catch return null;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return st.ino;
}

/// `/proc/locks` is a table of every lock on the host; a flock line reads
/// `N: FLOCK  ADVISORY  WRITE pid MAJ:MIN:INO start end`. The table of a
/// busy host is a few hundred lines; 1 MiB holds thousands.
const PROC_LOCKS_CAP: usize = 1 << 20;

/// Is a writer's exclusive `flock` (the D0 guard's layer A) held on `path`
/// on this host? `lockerOf` names the locker (this process's own
/// descriptions exactly, the rest off `/proc/locks`); "no writer" is the
/// kernel's word alone (`exclusiveStands`: a `LOCK_SH | LOCK_NB` granted
/// and dropped at once — a racing writer's `flockExclusive` waits it out
/// as a holder it cannot name, never refuses on it), because a census that
/// names none proves nothing: the table is a positional seq_file read a
/// page per `read(2)`, so locks dropped before a page boundary between two
/// reads hide the records at it (gate 137: a holder that never let go read
/// "no writer"). A locker of this binary reads as held at once (this
/// process's own never through the census); any other (udev's re-read
/// after a write-close, below), named or not, is waited out like
/// `flockExclusive` does, and one that outlasts the bound reads as held. A
/// `path` this process cannot probe reads the census alone. `waits` counts
/// each retry a locker caused.
pub fn writerFlockHeld(io: Io, path: []const u8, waits: ?*counters.ShardedCounter) bool {
    const deadline = clock.monotonicNs() + SHARED_LOCK_WAIT_NS;
    while (true) {
        if (exclusiveLocker(path)) |h| {
            if (h.squeezefs) return true;
        } else if (!(exclusiveStands(path) orelse false)) return false;
        if (clock.monotonicNs() >= deadline) return true;
        if (waits) |w| w.inc();
        io.sleep(.fromMilliseconds(SHARED_LOCK_RETRY_MS), .awake) catch return true;
    }
}

/// The exclusive `flock` locker of `path`'s inode right now (one scan, no
/// wait); null = none, or `path` / `/proc/locks` unreadable.
pub fn exclusiveLocker(path: []const u8) ?Holder {
    var zbuf: [linux.PATH_MAX]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, z, 0, .{ .INO = true, .MNT_ID = true }, &st)) != .SUCCESS) return null;
    return (lockerOf(&st) catch return null).holder;
}

/// Does an exclusive `flock` stand on `path` right now — the kernel's word:
/// `LOCK_SH | LOCK_NB` on a fresh open file description is refused under
/// one and granted otherwise (then dropped at once, with the description).
/// Null = `path` cannot be probed here (unopenable, or another errno).
fn exclusiveStands(path: []const u8) ?bool {
    var zbuf: [linux.PATH_MAX]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
    const rc = linux.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    return switch (linux.errno(linux.flock(fd, std.posix.LOCK.SH | std.posix.LOCK.NB))) {
        .SUCCESS => false,
        .AGAIN => true,
        else => null,
    };
}

/// systemd-udevd locks a whole-disk block device while it handles it
/// (systemd.io/BLOCK_DEVICE_LOCKING): `LOCK_SH` for an event's rules (a fresh
/// namespace's `add`, a blkid probe), and `LOCK_EX` around the `BLKRRPART`
/// its inotify watch issues after EVERY write-close of the node — a `format`,
/// a config verb, a mount's teardown (a worker's `flock(LOCK_EX|LOCK_NB)`,
/// then the ioctl: ~10 ms idle; strace on kamrui, systemd 259). A squeezefs
/// holder holds for its whole life, so a refused `LOCK_EX | LOCK_NB` is
/// retried unless the exclusive holder is this binary. The bound: one
/// event's rules are a blkid probe (milliseconds); 5 s covers a queue of
/// them behind a storm of new namespaces — past it the refusal stands.
pub const SHARED_LOCK_WAIT_NS: u64 = 5 * std.time.ns_per_s;
/// The retry step: a probe's own scale (one blkid read), so the wait ends
/// within a step of the release.
pub const SHARED_LOCK_RETRY_MS: i64 = 5;

/// The orderly-exit ceiling a mount waits out behind an EXITING holder of
/// this binary (module doc): the umount verb's own bound on the signalled
/// daemon's exit (`cli/umount.DAEMON_EXIT_WAIT_NS`: the session close's
/// residency backstop plus one tick for the final checkpoint, the
/// dismount pass and the lane's trailing barrier) plus two ticks — one
/// for the verb's pre-signal census and `.stats` read (the wait may begin
/// before the signal), one for the supervisor's replay after the exit
/// (the un-landed windows of at most one flush interval; sub-second) —
/// past it the holder is wedged and the refusal stands.
pub const EXITING_HOLDER_WAIT_NS: u64 = umount_verb.DAEMON_EXIT_WAIT_NS + 2 * tick_law.tick_ns;
/// The exiting wait's retry step: the umount verb's own exit-poll quantum
/// (the smallest a teardown is observed at without spinning); each round
/// re-judges the holder, so a stop the census refused is seen within one.
pub const EXITING_RETRY_MS: i64 = 20;

/// The retry counters `flockExclusive` feeds: one per class of holder
/// waited out (each a mechanism's engagement gauge).
pub const Waits = struct {
    /// A holder that is not this binary (udev).
    shared: ?*counters.ShardedCounter = null,
    /// An exiting holder of this binary.
    exiting: ?*counters.ShardedCounter = null,
};

/// `flock(fd, LOCK_EX | LOCK_NB)` that waits out udev's holders and the
/// EXITING holders of this binary (module doc): `.SUCCESS`, `.AGAIN` when
/// a LIVE holder of this binary has it (at once) or a waited-out holder
/// outlasts its bound, or the call's other errno. `waits` counts each
/// retry a holder caused; `locker` is the exclusive locker last seen, with
/// its last judgement (for the refusal's text, `writeLocker`).
pub fn flockExclusive(io: Io, fd: linux.fd_t, waits: Waits, locker: *?Holder) linux.E {
    const start = clock.monotonicNs();
    var st: linux.Statx = undefined;
    // The exiting holder named once per wait (the release line pairs it).
    var waiting_on: ?linux.pid_t = null;
    // The last locker named (`lockerOf`), with its judgement. A round that
    // names none — a shared holder (udev's rules, a reader's probe), a
    // census that tore (`writerFlockHeld`), a holder gone since the flock —
    // learns nothing and keeps it; none named yet = a holder this binary
    // cannot name.
    var named: ?Holder = null;
    while (true) {
        const e = linux.errno(linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB));
        if (e == .SUCCESS) {
            if (waiting_on) |pid| log.info("writer lock: pid {d} released it after {d} ms — proceeding", .{ pid, (clock.monotonicNs() - start) / std.time.ns_per_ms });
            return e;
        }
        if (e != .AGAIN) return e;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .INO = true, .MNT_ID = true }, &st)) != .SUCCESS) return .AGAIN;
        // Unreadable `/proc/locks`: the refusal stands.
        const seen = lockerOf(&st) catch return .AGAIN;
        if (seen.holder) |found| {
            if (found.pid != 0) {
                var judged = found;
                judged.exiting = stickyExiting(named, judgeExiting(io, found.pid, found.squeezefs), found.pid);
                named = judged;
                locker.* = named;
            }
        }
        const h = named orelse Holder{ .pid = 0, .squeezefs = false };
        // A round that saw no flock on the file caused no wait of a class:
        // it counts in none (`waits` gauges each class's engagement).
        const counted = seen.holder != null or seen.shared;
        const now = clock.monotonicNs();
        if (h.exiting) |why| {
            if (now >= start + EXITING_HOLDER_WAIT_NS) return .AGAIN;
            if (waiting_on != h.pid) {
                waiting_on = h.pid;
                log.info("writer lock: {f} holds it and is exiting ({s}) — waiting for its release (the orderly-exit ceiling, {d} s)", .{ h, why.text(), EXITING_HOLDER_WAIT_NS / std.time.ns_per_s });
            }
            if (counted) if (waits.exiting) |w| w.inc();
            io.sleep(.fromMilliseconds(EXITING_RETRY_MS), .awake) catch return .AGAIN;
            continue;
        }
        if (h.squeezefs) return .AGAIN;
        if (now >= start + SHARED_LOCK_WAIT_NS) return .AGAIN;
        if (counted) if (waits.shared) |w| w.inc();
        io.sleep(.fromMilliseconds(SHARED_LOCK_RETRY_MS), .awake) catch return .AGAIN;
    }
}

/// This round's judgement of the holder `pid`, given the last named holder:
/// a pid once judged EXITING stays exiting. An orderly exit never reverts
/// to live, and a round in the holder's last milliseconds can fail to
/// classify it (its mount still listed while the verb's cmdline or the
/// `/proc` walk tore) — such a round must wait on, under the ceiling,
/// never refuse at once. xfstests generic/604's race, 2026-12-04: the
/// racing mount refused EBUSY 6 ms before the holder's supervisor
/// released the lock. A newer judgement that names a reason wins.
pub fn stickyExiting(prev: ?Holder, now: ?Exiting, pid: linux.pid_t) ?Exiting {
    if (now) |e| return e;
    const p = prev orelse return null;
    return if (p.pid == pid) p.exiting else null;
}

/// Why a holder of this binary reads as EXITING (module doc).
pub const Exiting = enum {
    /// The lock's creator is gone, every thread of it, while the lock
    /// stands: an inheritor of its open file description holds it — the
    /// supervisor's replay (charter §5.2).
    replay,
    /// The creator's main thread has exited while other threads of its
    /// group still run and hold the description (an `exit_group`
    /// teardown in progress): its last thread releases it.
    teardown,
    /// Alive, a `squeezefs mount` whose mountpoint has no FUSE entry in
    /// the mount table: its own `umount2` landed and its dismount pass
    /// runs (or it is still bringing up).
    detached,
    /// Alive and attached, with a `squeezefs umount <mountpoint>` in the
    /// process table: the orderly stop's verb.
    umount_in_flight,

    pub fn text(self: Exiting) []const u8 {
        return switch (self) {
            .replay => "its process is gone and its supervisor holds the lock through the journal tail's replay",
            .teardown => "its main thread has exited and its other threads are finishing the teardown",
            .detached => "its mount has left the mount table and its dismount pass runs",
            .umount_in_flight => "a `squeezefs umount` of its mountpoint is in flight",
        };
    }
};

/// The one judgement of a locker (module doc): null = not exiting (a LIVE
/// holder of this binary, or a foreign one). A creator whose main thread
/// has exited while its lock stands is exiting whatever its exe read as (a
/// dead main thread's `/proc/<pid>/exe` is unreadable, so `squeezefs` is
/// false for it): its teardown while other threads of its group still
/// run, else the replay; a live foreign locker is never judged.
pub fn judgeExiting(io: Io, pid: linux.pid_t, squeezefs: bool) ?Exiting {
    if (mainThreadExited(@intCast(pid))) return if (startTicksOf(@intCast(pid)) != null) .teardown else .replay;
    if (!squeezefs) return null;
    var mp_buf: [linux.PATH_MAX]u8 = undefined;
    const mountpoint = mountpointOfPid(pid, &mp_buf) orelse return null;
    if (!fuseAttached(io, mountpoint)) return .detached;
    return if (umountInFlight(io, mountpoint)) .umount_in_flight else null;
}

/// Has the main thread of `pid` exited (no such process, or its stat reads
/// `Z`/`X`)? The other threads of its group may still run. An unreadable
/// stat proves nothing: not exited.
fn mainThreadExited(pid: u32) bool {
    var buf: [1024]u8 = undefined;
    return switch (readStat(pid, &buf)) {
        .text => |t| statExited(t),
        .gone => true,
        .unreadable => false,
    };
}

/// Is a FUSE mount attached at exactly `mountpoint` (the mount table, as
/// the umount verb reads it — never a stat of the path)?
fn fuseAttached(io: Io, mountpoint: []const u8) bool {
    var buf: [mountinfo.READ_BYTES]u8 = undefined;
    const e = mountinfo.entryAt(mountinfo.read(io, &buf), mountpoint) orelse return false;
    return e.isFuse();
}

/// The mount verb's argv (NUL-separated, as `/proc/<pid>/cmdline` prints
/// it) parsed by the CLI's own grammar; a relative mountpoint, a mount
/// verb's `--help`, another verb: null.
pub fn mountpointOfCmdline(cmdline: []const u8) ?[]const u8 {
    const verb = verbOfCmdline(cmdline) orelse return null;
    return switch (verb) {
        .mount => |m| if (std.fs.path.isAbsolute(m.mountpoint)) m.mountpoint else null,
        else => null,
    };
}

/// Is `cmdline` the orderly stop's verb for `mountpoint` (`squeezefs
/// umount [--lazy] <mountpoint>`)?
pub fn cmdlineUmounts(cmdline: []const u8, mountpoint: []const u8) bool {
    const verb = verbOfCmdline(cmdline) orelse return false;
    return switch (verb) {
        .umount => |u| std.mem.eql(u8, u.mountpoint, mountpoint),
        else => false,
    };
}

fn verbOfCmdline(cmdline: []const u8) ?args.Verb {
    var argv: [32][]const u8 = undefined;
    var n: usize = 0;
    var words = std.mem.splitScalar(u8, cmdline, 0);
    while (words.next()) |w| {
        if (w.len == 0) continue;
        if (n == argv.len) return null;
        argv[n] = w;
        n += 1;
    }
    var diag: args.Refusal = undefined;
    return args.parse(argv[0..n], &diag) catch null;
}

/// Two PATH_MAX paths, the options and the flags fit; a longer argv is
/// another program's.
const CMDLINE_CAP: usize = 16 << 10;

/// The mountpoint `pid`'s argv names (a `squeezefs mount` line), copied
/// into `out`; null when it runs another verb or is unreadable.
fn mountpointOfPid(pid: linux.pid_t, out: *[linux.PATH_MAX]u8) ?[]const u8 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/cmdline", .{pid}, 0) catch return null;
    var buf: [CMDLINE_CAP]u8 = undefined;
    const text = readSmall(path.ptr, &buf) orelse return null;
    const mp = mountpointOfCmdline(text) orelse return null;
    if (mp.len > out.len) return null;
    @memcpy(out[0..mp.len], mp);
    return out[0..mp.len];
}

/// Does a `squeezefs umount <mountpoint>` process stand in the process
/// table (this process aside)? One `/proc` walk, every cmdline parsed by
/// the grammar (`cli/umount.daemonByProcess`'s shape).
pub fn umountInFlight(io: Io, mountpoint: []const u8) bool {
    var cmdline_buf: [CMDLINE_CAP]u8 = undefined;
    var proc_dir = Io.Dir.cwd().openDir(io, "/proc", .{ .iterate = true }) catch return false;
    defer proc_dir.close(io);
    var it = proc_dir.iterate();
    while (it.next(io) catch null) |ent| {
        const pid = std.fmt.parseInt(linux.pid_t, ent.name, 10) catch continue; // a pid directory, decimal
        if (pid == linux.getpid()) continue;
        var pb: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/proc/{d}/cmdline", .{pid}) catch continue;
        // A proc file reports size 0: read into a buffer, never sized by stat.
        const cmdline = Io.Dir.cwd().readFile(io, path, &cmdline_buf) catch continue;
        if (cmdlineUmounts(cmdline, mountpoint)) return true;
    }
    return false;
}

/// The locker of an exclusive `flock`, off `/proc/locks`.
pub const Holder = struct {
    pid: linux.pid_t,
    /// This process, or a process running this very executable. A locker
    /// whose exe is unreadable (another user's, a pid outside our
    /// namespace) is not — the bound refuses it.
    squeezefs: bool,
    /// A squeezefs locker's last judgement (`judgeExiting`): null = live.
    exiting: ?Exiting = null,

    /// `pid 1234 (systemd-udevd)`: the comm read now (a refusal's text).
    pub fn format(self: Holder, w: *Io.Writer) Io.Writer.Error!void {
        var pb: [32]u8 = undefined;
        var cb: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/comm", .{self.pid}, 0) catch return w.print("pid {d}", .{self.pid});
        const comm = if (readSmall(path.ptr, &cb)) |t| std.mem.trimEnd(u8, t, "\n") else "exited";
        try w.print("pid {d} ({s})", .{ self.pid, comm });
    }
};

/// The subject of a refusal `flockExclusive` answered `.AGAIN`, naming the
/// locker it last saw and, for an exiting one, the ceiling it outlasted.
pub fn writeLocker(w: *Io.Writer, locker: ?Holder) Io.Writer.Error!void {
    const h = locker orelse return w.writeAll("another process holds the writer lock");
    if (h.exiting) |why| return w.print("{f} held the writer lock past the {d} s orderly-exit ceiling while exiting ({s})", .{ h, EXITING_HOLDER_WAIT_NS / std.time.ns_per_s, why.text() });
    if (h.squeezefs) return w.print("another squeezefs process, {f}, holds the writer lock", .{h});
    try w.print("{f}, not a squeezefs process, held the writer lock past the {d} s wait", .{ h, SHARED_LOCK_WAIT_NS / std.time.ns_per_s });
}

/// What one judgement round sees of the flocks on a file.
const Seen = struct {
    /// The exclusive locker (`holderOf`), null = none named.
    holder: ?Holder = null,
    /// The census showed a shared flock on the file (udev's rules, a
    /// reader's probe) — the conflict a refused `LOCK_EX` met, when no
    /// exclusive one stood.
    shared: bool = false,
};

/// The ONE naming behind every writer-lock judgement, for `st`'s file
/// (`.INO | .MNT_ID` statx). A lock held through a description THIS process
/// holds is named off its own fdinfo (`ownLocker`, exact); any other off the
/// census, `/proc/locks`, which can tear (`writerFlockHeld`) — so a census
/// that names none proves nothing. The device is the file's MOUNT's, off
/// mountinfo: `/proc/locks`, fdinfo's `lock:` lines and mountinfo all print
/// the superblock's `s_dev`, while statx reports btrfs's per-subvolume
/// anonymous device (a guard blind to every lock on btrfs).
fn lockerOf(st: *const linux.Statx) error{Unreadable}!Seen {
    var buf: [PROC_LOCKS_CAP]u8 = undefined;
    if (!st.mask.MNT_ID) return error.Unreadable;
    const mount = mountinfo.entryOf(readSmall(mountinfo.path, &buf) orelse return error.Unreadable, st.mnt_id) orelse return error.Unreadable;
    // Copied out: `buf` is reused for `/proc/locks` below.
    const dev_major, const dev_minor = .{ mount.dev_major, mount.dev_minor };
    if (ownLocker(dev_major, dev_minor, st.ino)) |pid| return .{ .holder = holderOf(pid) };
    // Acquire pairs with the arming test's release store.
    const seam = if (builtin.is_test) test_seams.between_locks_pages.load(.acquire) else null;
    const text = readPaged("/proc/locks", &buf, seam) orelse return error.Unreadable;
    const lines = flockLinesIn(text, dev_major, dev_minor, st.ino);
    return .{ .holder = if (lines.writer) |pid| holderOf(pid) else null, .shared = lines.shared };
}

fn holderOf(pid: linux.pid_t) Holder {
    return .{ .pid = pid, .squeezefs = pid == linux.getpid() or runsOurExe(pid) };
}

fn runsOurExe(pid: linux.pid_t) bool {
    var pb: [32]u8 = undefined;
    const exe = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/exe", .{pid}, 0) catch return false;
    var theirs: linux.Statx = undefined;
    var ours: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, exe, 0, .{ .INO = true }, &theirs)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(linux.AT.FDCWD, "/proc/self/exe", 0, .{ .INO = true }, &ours)) != .SUCCESS) return false;
    if (theirs.ino == ours.ino and theirs.dev_major == ours.dev_major and theirs.dev_minor == ours.dev_minor) return true;
    // A live daemon whose binary was replaced on disk (e.g. `zig build install`
    // or a package upgrade) keeps the old deleted inode under `/proc/<pid>/exe`,
    // and two installed copies of `squeezefs` carry distinct inodes. Compare the
    // resolved exe paths (stripping Linux's `" (deleted)"` suffix) so another
    // live `squeezefs` holder is recognized immediately instead of sitting out
    // udev's 5 s wait as "not a squeezefs process".
    var tbuf: [linux.PATH_MAX]u8 = undefined;
    const tn = linux.readlink(exe.ptr, &tbuf, tbuf.len);
    if (linux.errno(tn) != .SUCCESS) return false;
    var obuf: [linux.PATH_MAX]u8 = undefined;
    const on = linux.readlink("/proc/self/exe", &obuf, obuf.len);
    if (linux.errno(on) != .SUCCESS) return false;
    return exeMatches(tbuf[0..tn], obuf[0..on]);
}

/// Does `/proc/<pid>/exe`'s readlink target `theirs` identify another
/// `squeezefs` process (same binary path after stripping Linux's `" (deleted)"`
/// suffix on a replaced executable, or any binary named `squeezefs`)?
pub fn exeMatches(theirs: []const u8, ours: []const u8) bool {
    const t = stripDeletedExe(theirs);
    const o = stripDeletedExe(ours);
    if (t.len == 0) return false;
    if (std.mem.eql(u8, t, o)) return true;
    const base = if (std.mem.lastIndexOfScalar(u8, t, '/')) |i| t[i + 1 ..] else t;
    return std.mem.eql(u8, base, "squeezefs");
}

fn stripDeletedExe(path: []const u8) []const u8 {
    const suffix = " (deleted)";
    return if (std.mem.endsWith(u8, path, suffix)) path[0 .. path.len - suffix.len] else path;
}

/// The locker pid of an exclusive flock on `(dev, ino)` held through an open
/// file description THIS process holds, off its own `/proc/self/fdinfo/<fd>`
/// `lock:` lines; null = none. Exact, where the census is not: each fd's
/// lines print its description's locks under the inode's lock-list lock,
/// and `/proc/self/fd` lists by fd number, never by position, so a
/// description held through the walk is never skipped. The pid is the
/// lock's creator's — a dead one for the supervisor's replay hold.
fn ownLocker(dev_major: u32, dev_minor: u32, ino: u64) ?linux.pid_t {
    const rc = linux.open("/proc/self/fd", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const dir: linux.fd_t = @intCast(rc);
    defer _ = linux.close(dir);
    var buf: [4096]u8 = undefined; // one getdents64 batch; the loop reads on
    while (true) {
        const n = linux.getdents64(dir, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return null;
        var off: usize = 0;
        while (off < n) {
            const d: *align(1) linux.dirent64 = @ptrCast(&buf[off]);
            off += d.reclen;
            const name = std.mem.sliceTo(@as([*:0]u8, @ptrCast(&d.name)), 0);
            const fd = std.fmt.parseInt(linux.fd_t, name, 10) catch continue; // `.` and `..`
            if (fd == dir) continue;
            if (lockedThrough(fd, dev_major, dev_minor, ino)) |pid| return pid;
        }
    }
}

/// `fd`'s description holds an exclusive flock on `(dev, ino)`: its pid. Only
/// a descriptor naming a path is asked (an anon inode, a socket or a pipe
/// holds no file lock, and an io_uring's fdinfo dumps its rings); the line
/// names its own file, so an fd closed and reused meanwhile reads as what
/// it is now.
fn lockedThrough(fd: linux.fd_t, dev_major: u32, dev_minor: u32, ino: u64) ?linux.pid_t {
    var pb: [48]u8 = undefined;
    const link = std.fmt.bufPrintSentinel(&pb, "/proc/self/fd/{d}", .{fd}, 0) catch return null;
    var first: [1]u8 = undefined;
    const n = linux.readlink(link.ptr, &first, first.len);
    if (linux.errno(n) != .SUCCESS or n == 0 or first[0] != '/') return null;
    const info = std.fmt.bufPrintSentinel(&pb, "/proc/self/fdinfo/{d}", .{fd}, 0) catch return null;
    var buf: [4096]u8 = undefined; // a description's flock prints first, before its POSIX locks (`show_fd_locks`)
    const text = readSmall(info.ptr, &buf) orelse return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "lock:")) continue;
        const l = FlockLine.parse(line["lock:".len..]) orelse continue;
        if (l.exclusive and l.on(dev_major, dev_minor, ino)) return l.pid;
    }
    return null;
}

/// One granted FLOCK line in `/proc/locks`' format (an fdinfo `lock:`
/// line's tail too): `N: FLOCK  ADVISORY  WRITE|READ <pid> MAJ:MIN:INO s e`,
/// hex major and minor, decimal inode and pid (0 when it does not parse).
/// Null = another line: a POSIX lock, a lease, a waiter's `->`.
const FlockLine = struct {
    pid: linux.pid_t,
    exclusive: bool,
    dev_major: u32,
    dev_minor: u32,
    ino: u64,

    fn parse(line: []const u8) ?FlockLine {
        var it = std.mem.tokenizeAny(u8, line, " \t");
        _ = it.next() orelse return null;
        if (!std.mem.eql(u8, it.next() orelse return null, "FLOCK")) return null;
        _ = it.next() orelse return null;
        const mode = it.next() orelse return null;
        const exclusive = std.mem.eql(u8, mode, "WRITE");
        if (!exclusive and !std.mem.eql(u8, mode, "READ")) return null;
        const pid = it.next() orelse return null;
        var parts = std.mem.splitScalar(u8, it.next() orelse return null, ':');
        return .{
            .pid = std.fmt.parseInt(linux.pid_t, pid, 10) catch 0, // procfs prints the pid in decimal
            .exclusive = exclusive,
            .dev_major = std.fmt.parseInt(u32, parts.next() orelse return null, 16) catch return null, // `%02x` (fs/locks.c)
            .dev_minor = std.fmt.parseInt(u32, parts.next() orelse return null, 16) catch return null, // `%02x`
            .ino = std.fmt.parseInt(u64, parts.next() orelse return null, 10) catch return null, // `%lu`
        };
    }

    fn on(self: FlockLine, dev_major: u32, dev_minor: u32, ino: u64) bool {
        return self.dev_major == dev_major and self.dev_minor == dev_minor and self.ino == ino;
    }
};

/// The census's FLOCK lines on one file.
const FlockLines = struct {
    /// The exclusive one's locker pid.
    writer: ?linux.pid_t = null,
    /// A shared one stood.
    shared: bool = false,
};

/// The `/proc/locks` scan for the file `(dev, ino)` names.
fn flockLinesIn(text: []const u8, dev_major: u32, dev_minor: u32, ino: u64) FlockLines {
    var out: FlockLines = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const l = FlockLine.parse(line) orelse continue;
        if (!l.on(dev_major, dev_minor, ino)) continue;
        if (l.exclusive) out.writer = l.pid else out.shared = true;
    }
    return out;
}

/// `/etc/nvme/hostnqn` + `/etc/nvme/hostid`, trimmed; absent reads empty.
/// Never written (quirk Q7).
pub const EtcNvme = struct {
    nqn_buf: [256]u8 = undefined,
    id_buf: [64]u8 = undefined,
    nqn_len: usize = 0,
    id_len: usize = 0,

    pub fn read() EtcNvme {
        var self: EtcNvme = .{};
        if (readSmall("/etc/nvme/hostnqn", &self.nqn_buf)) |t| {
            const trimmed = std.mem.trim(u8, t, " \t\r\n");
            self.nqn_len = trimmed.len;
            std.mem.copyForwards(u8, self.nqn_buf[0..trimmed.len], trimmed);
        }
        if (readSmall("/etc/nvme/hostid", &self.id_buf)) |t| {
            const trimmed = std.mem.trim(u8, t, " \t\r\n");
            self.id_len = trimmed.len;
            std.mem.copyForwards(u8, self.id_buf[0..trimmed.len], trimmed);
        }
        return self;
    }

    pub fn hostnqn(self: *const EtcNvme) []const u8 {
        return self.nqn_buf[0..self.nqn_len];
    }

    pub fn hostid(self: *const EtcNvme) []const u8 {
        return self.id_buf[0..self.id_len];
    }
};

const testing = std.testing;

test "a holder once judged exiting stays exiting for the wait: a later round that cannot classify the same pid keeps the judgement, a newer reason wins, another pid or a first round judges afresh (generic/604's refusal in the holder's last milliseconds)" {
    const exiting: Holder = .{ .pid = 7, .squeezefs = true, .exiting = .umount_in_flight };
    const live: Holder = .{ .pid = 7, .squeezefs = true, .exiting = null };
    // A first round judges afresh.
    try testing.expectEqual(@as(?Exiting, null), stickyExiting(null, null, 7));
    try testing.expectEqual(@as(?Exiting, .detached), stickyExiting(null, .detached, 7));
    // The same pid, judged exiting before, now unclassifiable: still exiting
    // (red before 2026-12-04: the round refused at once).
    try testing.expectEqual(@as(?Exiting, .umount_in_flight), stickyExiting(exiting, null, 7));
    // A newer reason wins; a pid judged live before is judged afresh.
    try testing.expectEqual(@as(?Exiting, .teardown), stickyExiting(exiting, .teardown, 7));
    try testing.expectEqual(@as(?Exiting, null), stickyExiting(live, null, 7));
    // Another pid owes nothing to the last holder's judgement.
    try testing.expectEqual(@as(?Exiting, null), stickyExiting(exiting, null, 8));
}

test "the boot id parses as a uuid (dashed or bare); garbage and wrong lengths read as zero" {
    const u = parseUuid("65e6547a-03d6-4ccf-8629-db66b899865d").?;
    try testing.expectEqual(@as(u8, 0x65), u[0]);
    try testing.expectEqual(@as(u8, 0x5d), u[15]);
    try testing.expectEqual(u, parseUuid("65e6547a03d64ccf8629db66b899865d").?);
    try testing.expect(parseUuid("65e6547a-03d6") == null);
    try testing.expect(parseUuid("zz") == null);
    try testing.expect(parseUuid("65e6547a-03d6-4ccf-8629-db66b899865d00") == null);
    const live = bootId();
    try testing.expect(!std.mem.allEqual(u8, &live, 0));
}

test "start ticks: field 22 after the last ')' (a comm with spaces and parentheses does not desync); our own pid reads a value; a reaped child reads null" {
    try testing.expectEqual(@as(?u64, 6559818), parseStartTicks("1234 (a b) (c) S 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 6559818 20 21"));
    try testing.expect(parseStartTicks("garbage") == null);
    try testing.expect(parseStartTicks("1 (x) S 1 2") == null);
    const me = localIdentity();
    try testing.expect(me.start_ticks > 0);
    try testing.expectEqual(@as(?u64, me.start_ticks), startTicksOf(me.pid));
    try testing.expect(!probe.provablyDead(me.pid, me.start_ticks));
    // Another incarnation of our pid (different start ticks) is dead by the law.
    try testing.expect(probe.provablyDead(me.pid, me.start_ticks + 1));
    // A child that exited and was reaped: /proc/<pid> gone.
    var child = try std.process.spawn(testing.io, .{ .argv = &.{"true"}, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    const pid: u32 = @intCast(child.id.?);
    _ = try child.wait(testing.io);
    try testing.expect(startTicksOf(pid) == null);
    try testing.expect(probe.provablyDead(pid, 1));
}

/// The thread-group pins' stand-in (the guard's death proof and the
/// umount verb's exit verdict), forked and never exec'd: only raw syscalls
/// run in the child. It takes `lock_path`'s flock (a writer claim's
/// stand-in), blocks SIGTERM, starts a second thread (a raw clone sharing
/// its fd table) parked on a pipe, names itself ready, and on the TERM
/// exits its MAIN thread alone (SYS_exit): the leader a zombie in
/// `/proc/<pid>/stat` while the second thread holds the fd table — the
/// flock with it — until `release`.
pub const ThreadedStandIn = struct {
    pid: linux.pid_t,
    park_fd: linux.fd_t,
    reaped: bool = false,

    pub fn start(lock_path: [*:0]const u8) !ThreadedStandIn {
        var ready: [2]linux.fd_t = undefined;
        var hold: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return error.Unexpected;
        if (linux.errno(linux.pipe2(&hold, .{ .CLOEXEC = true })) != .SUCCESS) return error.Unexpected;
        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) return error.Unexpected;
        if (rc == 0) {
            _ = linux.close(ready[0]);
            _ = linux.close(hold[1]);
            child(lock_path, ready[1], hold[0]);
        }
        _ = linux.close(ready[1]);
        _ = linux.close(hold[0]);
        const self: ThreadedStandIn = .{ .pid = @intCast(rc), .park_fd = hold[1] };
        var byte: u8 = 0;
        const n = linux.read(ready[0], @ptrCast(&byte), 1);
        _ = linux.close(ready[0]);
        if (n != 1) {
            var s = self;
            s.deinit();
            return error.Unexpected;
        }
        return self;
    }

    /// The TERM: the main thread exits alone; returns once `/proc` reads
    /// the leader a zombie (the second thread still runs).
    pub fn exitMainThread(self: *const ThreadedStandIn) void {
        _ = linux.kill(self.pid, .TERM);
        while (stateLetter(self.pid) != 'Z') std.Thread.yield() catch {};
    }

    /// Lets the second thread go: the last thread's exit is the group's.
    pub fn release(self: *const ThreadedStandIn) bool {
        const one: u8 = 'g';
        return linux.write(self.park_fd, @ptrCast(&one), 1) == 1;
    }

    /// Waits until the whole group has exited (the leader reapable),
    /// without reaping it.
    pub fn awaitGroupExit(self: *const ThreadedStandIn) void {
        var info: linux.siginfo_t = undefined;
        while (linux.errno(linux.waitid(.PID, self.pid, &info, linux.W.EXITED | linux.W.NOWAIT, null)) == .INTR) {}
    }

    pub fn reap(self: *ThreadedStandIn) void {
        var status: i32 = 0;
        _ = linux.waitpid(self.pid, &status, 0);
        self.reaped = true;
    }

    /// Our child, never reaped before this: the pid is its own.
    pub fn deinit(self: *ThreadedStandIn) void {
        _ = linux.close(self.park_fd);
        if (self.reaped) return;
        _ = linux.kill(self.pid, .KILL);
        self.reap();
    }

    var stack: [64 << 10]u8 align(16) = undefined;

    fn child(lock_path: [*:0]const u8, ready_fd: linux.fd_t, park_fd: linux.fd_t) noreturn {
        const lrc = linux.open(lock_path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(lrc) != .SUCCESS) linux.exit_group(1);
        if (linux.errno(linux.flock(@intCast(lrc), std.posix.LOCK.EX)) != .SUCCESS) linux.exit_group(2);
        var term = linux.sigemptyset();
        linux.sigaddset(&term, .TERM);
        _ = linux.sigprocmask(linux.SIG.BLOCK, &term, null);
        const sfd = linux.signalfd(-1, &term, linux.SFD.CLOEXEC);
        if (linux.errno(sfd) != .SUCCESS) linux.exit_group(3);
        const flags = linux.CLONE.VM | linux.CLONE.FS | linux.CLONE.FILES | linux.CLONE.SIGHAND | linux.CLONE.THREAD | linux.CLONE.SYSVSEM;
        if (linux.errno(linux.clone(&parkThread, @intFromPtr(&stack) + stack.len, flags, @intCast(park_fd), null, 0, null)) != .SUCCESS) linux.exit_group(4);
        const one: u8 = 'r';
        _ = linux.write(ready_fd, @ptrCast(&one), 1);
        var info: linux.signalfd_siginfo = undefined;
        _ = linux.read(@intCast(sfd), @ptrCast(&info), @sizeOf(linux.signalfd_siginfo));
        linux.exit(0);
    }

    /// The second thread: parked until a byte or EOF on its pipe; its
    /// return is the clone trampoline's SYS_exit.
    fn parkThread(arg: usize) callconv(.c) u8 {
        var b: u8 = 0;
        _ = linux.read(@intCast(arg), @ptrCast(&b), 1);
        return 0;
    }
};

/// How a rule's threads read for the frozen-joiner kill and an aged
/// withdrawal marker (decision 0004 §4.4.2). `frozen` is every thread
/// `T`/`t`, or the cgroup's `frozen 1`. `uninterruptible` is some thread
/// in `D` outside that. A partial read is not a freeze.
pub const RuleState = enum { frozen, uninterruptible, other, unreadable };

/// `states` are the state letters of `/proc/<pid>/task/*/stat`. `partial`
/// means the scan did not see every thread (the buffer filled, or a stat
/// could not be read). A cgroup freeze does not need the threads.
pub fn classifyRuleState(states: []const u8, cgroup_frozen: bool, partial: bool) RuleState {
    if (cgroup_frozen) return .frozen;
    if (states.len == 0) return .unreadable;
    var stopped: usize = 0;
    var uninterruptible = false;
    for (states) |s| switch (s) {
        'T', 't' => stopped += 1,
        'D' => uninterruptible = true,
        else => {},
    };
    if (stopped == states.len and !partial) return .frozen;
    if (uninterruptible) return .uninterruptible;
    return .other;
}

/// One `cgroup.events` body. `frozen 1` is the line the kernel writes; a
/// missing line is not frozen.
pub fn cgroupEventsFrozen(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.eql(u8, std.mem.trim(u8, line, " \t\r"), "frozen 1")) return true;
    }
    return false;
}

fn cgroupFrozen(pid: u32) bool {
    var pb: [64]u8 = undefined;
    const cg = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/cgroup", .{pid}, 0) catch return false;
    var body: [1024]u8 = undefined;
    const text = readSmall(cg.ptr, &body) orelse return false;
    var rel: []const u8 = "";
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "0::")) {
            rel = line["0::".len..];
            break;
        }
    }
    if (rel.len == 0 or rel[0] != '/' or std.mem.indexOf(u8, rel, "..") != null) return false;
    var eb: [linux.PATH_MAX]u8 = undefined;
    const events = if (std.mem.eql(u8, rel, "/"))
        std.fmt.bufPrintSentinel(&eb, "/sys/fs/cgroup/cgroup.events", .{}, 0) catch return false
    else
        std.fmt.bufPrintSentinel(&eb, "/sys/fs/cgroup{s}/cgroup.events", .{rel}, 0) catch return false;
    var ebuf: [256]u8 = undefined;
    const ev = readSmall(events.ptr, &ebuf) orelse return false;
    return cgroupEventsFrozen(ev);
}

const TaskScan = struct { n: usize, partial: bool };

fn readTaskStates(pid: u32, out: []u8) TaskScan {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/task", .{pid}, 0) catch return .{ .n = 0, .partial = true };
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return .{ .n = 0, .partial = true };
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 = undefined;
    var n: usize = 0;
    var partial = false;
    while (true) {
        const got = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(got) != .SUCCESS or got == 0) break;
        var off: usize = 0;
        while (off < got) {
            const reclen = std.mem.readInt(u16, buf[off + 16 ..][0..2], .little);
            if (reclen == 0) break;
            const name_at = off + 19;
            var name_end = name_at;
            const rec_end = off + reclen;
            while (name_end < rec_end and buf[name_end] != 0) name_end += 1;
            const name = buf[name_at..name_end];
            if (name.len != 0 and name[0] != '.') {
                if (n == out.len) {
                    partial = true;
                } else if (taskState(pid, name)) |s| {
                    out[n] = s;
                    n += 1;
                } else partial = true;
            }
            off += reclen;
        }
    }
    return .{ .n = n, .partial = partial };
}

fn taskState(pid: u32, tid: []const u8) ?u8 {
    var pb: [80]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/task/{s}/stat", .{ pid, tid }, 0) catch return null;
    var buf: [512]u8 = undefined;
    const text = readSmall(path.ptr, &buf) orelse return null;
    return stateLetterOf(text);
}

fn stateLetterOf(text: []const u8) ?u8 {
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    const rest = std.mem.trimStart(u8, text[close + 1 ..], " ");
    return if (rest.len == 0) null else rest[0];
}

/// The freeze proof for `pid` (decision 0004 §4.4.2). Every task under
/// `/proc/<pid>/task`, or the cgroup's `frozen 1`. The leader's stat alone
/// is not a proof.
pub fn ruleState(pid: u32) RuleState {
    var states: [64]u8 = undefined;
    const scan = readTaskStates(pid, &states);
    return classifyRuleState(states[0..scan.n], cgroupFrozen(pid), scan.partial);
}

/// The state letter of `/proc/<pid>/stat` (after the comm's closing
/// paren); null when unreadable.
pub fn stateLetter(pid: linux.pid_t) ?u8 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "/proc/{d}/stat", .{pid}, 0) catch return null;
    var buf: [512]u8 = undefined;
    const text = readSmall(path.ptr, &buf) orelse return null;
    return stateLetterOf(text);
}

test "frozen proof: every thread stopped, or a frozen cgroup; a running thread or a partial read is not, and a stopped group reads frozen on every task" {
    try testing.expectEqual(RuleState.frozen, classifyRuleState("Tt", false, false));
    // A ptrace-stopped leader with a running lock-holder is not frozen.
    try testing.expectEqual(RuleState.other, classifyRuleState("TR", false, false));
    try testing.expectEqual(RuleState.uninterruptible, classifyRuleState("TD", false, false));
    try testing.expectEqual(RuleState.uninterruptible, classifyRuleState("D", false, false));
    try testing.expectEqual(RuleState.other, classifyRuleState("RS", false, false));
    try testing.expectEqual(RuleState.frozen, classifyRuleState("D", true, false));
    try testing.expectEqual(RuleState.frozen, classifyRuleState("", true, true));
    try testing.expectEqual(RuleState.unreadable, classifyRuleState("", false, false));
    try testing.expectEqual(RuleState.other, classifyRuleState("T", false, true));
    try testing.expect(!cgroupEventsFrozen("populated 1\nfrozen 0\n"));
    try testing.expect(cgroupEventsFrozen("frozen 1\n"));
    try testing.expect(ruleState(@intCast(linux.getpid())) != .frozen);

    var lb: [96:0]u8 = undefined;
    const lock_path = try std.fmt.bufPrintSentinel(&lb, "/build/tmp/guard-proc-frozen-{d}", .{linux.getpid()}, 0);
    _ = linux.mkdir("/build/tmp", 0o755);
    defer _ = linux.unlink(lock_path.ptr);
    var stand = ThreadedStandIn.start(lock_path.ptr) catch return @import("../../core/testkit.zig").skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer stand.deinit();
    const pid: u32 = @intCast(stand.pid);
    try testing.expect(ruleState(pid) != .frozen);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(stand.pid, .STOP)));
    while (ruleState(pid) != .frozen) std.Thread.yield() catch {};
    var states: [8]u8 = undefined;
    const scan = readTaskStates(pid, &states);
    try testing.expect(!scan.partial);
    try testing.expect(scan.n >= 2);
    for (states[0..scan.n]) |s| try testing.expect(s == 'T' or s == 't');
}

/// Does another open file description hold an exclusive flock on `path`
/// (ours, opened here, is refused)?
pub fn flockHeldElsewhere(path: [*:0]const u8) bool {
    const rc = linux.open(path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(rc));
    return linux.errno(linux.flock(@intCast(rc), std.posix.LOCK.EX | std.posix.LOCK.NB)) == .AGAIN;
}

test "the death proof is the THREAD GROUP's: a process whose main thread exited first — a zombie in /proc/<pid>/stat — while another thread still runs and holds its files (it can still issue I/O) is ALIVE to the claim prover, the §DA incarnation proof and liveWriterPid until its last thread is gone; then the zombie is dead, and so is its reaped pid; a stopped process is alive" {
    const me = localIdentity();
    var lb: [96:0]u8 = undefined;
    const lock_path = try std.fmt.bufPrintSentinel(&lb, "/build/tmp/guard-proc-threads-{d}", .{linux.getpid()}, 0);
    _ = linux.mkdir("/build/tmp", 0o755);
    defer _ = linux.unlink(lock_path.ptr);
    var w = try ThreadedStandIn.start(lock_path.ptr);
    defer w.deinit();
    const pid: u32 = @intCast(w.pid);
    const ticks = startTicksOf(pid).?;
    const theirs: claim.Identity = .{ .boot_id = me.boot_id, .pid = pid, .start_ticks = ticks, .hostname_hash = me.hostname_hash };
    const wid = theirs.writerId(0x0819);
    // Stopped: alive.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(w.pid, .STOP)));
    var status: i32 = 0;
    try testing.expectEqual(@as(usize, @intCast(w.pid)), linux.waitpid(w.pid, &status, linux.W.UNTRACED));
    try testing.expect(!probe.provablyDead(pid, ticks));
    try testing.expect(isWriterIncarnation(me, pid, 0x0819, wid));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(w.pid, .CONT)));
    // The main thread gone, the second thread holding the claim's flock.
    w.exitMainThread();
    try testing.expect(flockHeldElsewhere(lock_path.ptr));
    try testing.expect(!probe.provablyDead(pid, ticks));
    try testing.expect(isWriterIncarnation(me, pid, 0x0819, wid));
    try testing.expectEqual(@as(?linux.pid_t, w.pid), liveWriterPid(testing.io, me, 0x0819, wid));
    // The writer lock's wait law: an exiting holder, its teardown.
    try testing.expectEqual(@as(?Exiting, .teardown), judgeExiting(testing.io, w.pid, false));
    // The last thread gone: the zombie leader alone is dead, the flock free.
    try testing.expect(w.release());
    w.awaitGroupExit();
    try testing.expect(!flockHeldElsewhere(lock_path.ptr));
    try testing.expect(probe.provablyDead(pid, ticks));
    try testing.expect(!isWriterIncarnation(me, pid, 0x0819, wid));
    try testing.expectEqual(@as(?Exiting, .replay), judgeExiting(testing.io, w.pid, false));
    w.reap();
    try testing.expect(probe.provablyDead(pid, ticks));
}

test "liveWriterPid: an incarnation's writer id names its live process on this host (this process; a running child under its own pid and start ticks), and none once that child is killed and reaped; another slot's id, or a stranger's, names none (decision 0003 §DA)" {
    const me = localIdentity();
    try testing.expectEqual(@as(?linux.pid_t, @intCast(me.pid)), liveWriterPid(testing.io, me, 7, me.writerId(7)));
    try testing.expectEqual(@as(?linux.pid_t, null), liveWriterPid(testing.io, me, 7, me.writerId(8) +% 1));
    var child = try std.process.spawn(testing.io, .{ .argv = &.{"cat"}, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    var reaped = false;
    defer if (!reaped) {
        _ = linux.kill(child.id.?, .KILL);
        _ = child.wait(testing.io) catch {};
    };
    const pid: u32 = @intCast(child.id.?);
    const theirs: claim.Identity = .{ .boot_id = me.boot_id, .pid = pid, .start_ticks = startTicksOf(pid).?, .hostname_hash = me.hostname_hash };
    try testing.expectEqual(@as(?linux.pid_t, @intCast(pid)), liveWriterPid(testing.io, me, 0x0819, theirs.writerId(0x0819)));
    try testing.expectEqual(@as(?linux.pid_t, null), liveWriterPid(testing.io, me, 0x0819, theirs.writerId(0x081A)));
    _ = linux.kill(child.id.?, .KILL);
    _ = try child.wait(testing.io);
    reaped = true;
    try testing.expectEqual(@as(?linux.pid_t, null), liveWriterPid(testing.io, me, 0x0819, theirs.writerId(0x0819)));
}

test "proveWriter (decision 0004 §4.6: a successor ships a same-host page's death at its arm): alive names the live incarnation; dead only once every pid's stat was read; a refused stat anywhere leaves a walk that found no writer unknown, never dead" {
    const me = localIdentity();
    try testing.expectEqual(WriterProof{ .alive = @intCast(me.pid) }, proveWriter(testing.io, me, 7, me.writerId(7)));
    const stranger = me.writerId(8) +% 1;
    try testing.expectEqual(WriterProof.dead, proveWriter(testing.io, me, 7, stranger));
    var fault: TestSeams.StatFault = .{ .pid = me.pid, .errno = .ACCES };
    test_seams.stat_fault.store(&fault, .release);
    defer test_seams.stat_fault.store(null, .release);
    try testing.expectEqual(WriterProof.unknown, proveWriter(testing.io, me, 7, stranger));
}

test "an UNREADABLE stat proves nothing: a /proc/<pid>/stat whose open the kernel refuses other than ENOENT (EMFILE under fd exhaustion, ENFILE, ENOMEM, EACCES under hidepid) reads ALIVE to every judgement — the claim prover, the §DA proof, the pin's re-check after pidfd_open (which can take the last free fd) — never dead; ENOENT is gone" {
    const me = localIdentity();
    var fault: TestSeams.StatFault = .{ .pid = me.pid, .errno = .MFILE };
    test_seams.stat_fault.store(&fault, .release);
    defer test_seams.stat_fault.store(null, .release);
    try testing.expect(!probe.provablyDead(me.pid, me.start_ticks));
    try testing.expect(isWriterIncarnation(me, me.pid, 7, me.writerId(7)));
    try testing.expectEqual(PinOutcome{ .refused = .MFILE }, pin(@intCast(me.pid), me.start_ticks));
    fault.errno = .ACCES;
    try testing.expect(!probe.provablyDead(me.pid, me.start_ticks));
    fault.errno = .NOENT;
    try testing.expect(probe.provablyDead(me.pid, me.start_ticks));
    try testing.expect(pin(@intCast(me.pid), me.start_ticks) == .gone);
}

test "a ZOMBIE holder whose every thread is gone is dead: a daemon that exited under a supervisor that reaps on its 5 s probe still has /proc/<pid>/stat (state Z, its start ticks) — it holds no fd, writes nothing, and its pid cannot be reused, so the claim it left is reclaimable at once (xfstests' _flakey_drop_and_remount remounts within 50 ms); its stat keeps its identity, and Z or X says only that its main thread exited" {
    try testing.expectEqual(@as(?u64, 6559818), parseStartTicks("1234 (sqz) Z 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 6559818 20 21"));
    try testing.expect(statExited("1234 (sqz) Z 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 6559818 20 21"));
    try testing.expect(statExited("1234 (sqz) X 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 6559818 20 21"));
    try testing.expect(!statExited("1234 (a) Z) S 1 2 3"));
    try testing.expect(!statExited("garbage"));
    // A real zombie: a child that exited and is not yet reaped.
    var child = try std.process.spawn(testing.io, .{ .argv = &.{"true"}, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    const pid: u32 = @intCast(child.id.?);
    defer _ = child.wait(testing.io) catch {};
    var pb: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&pb, "/proc/{d}/stat", .{pid}, 0);
    var buf: [1024]u8 = undefined;
    // Wait for the exit (the stat's state letter turns Z); no reap yet.
    var polls: u32 = 0;
    while (polls < 2000) : (polls += 1) {
        const text = readSmall(path.ptr, &buf) orelse break;
        const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse break;
        if (close + 2 < text.len and text[close + 2] == 'Z') break;
        try testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(startTicksAnyState(pid) == .ticks);
    try testing.expect(startTicksOf(pid) == null);
    try testing.expect(probe.provablyDead(pid, 1));
}

test "/proc/locks: an exclusive FLOCK line on the file's (major, minor, inode) is the writer's guard; a shared flock is the conflict a refused LOCK_EX met, never a writer; a waiter, a POSIX lock or another inode is neither; an fdinfo `lock:` line's tail parses alike; our own exclusive flock on a scratch file is seen without taking a second lock" {
    const table =
        \\1: FLOCK  ADVISORY  WRITE 4242 fd:01:131074 0 EOF
        \\1: -> FLOCK  ADVISORY  WRITE 4246 fd:01:131074 0 EOF
        \\2: FLOCK  ADVISORY  READ  4243 fd:01:131075 0 EOF
        \\3: POSIX  ADVISORY  WRITE 4244 fd:01:131076 0 EOF
        \\4: FLOCK  ADVISORY  WRITE 4245 00:1f:9 0 EOF
        \\
    ;
    try testing.expectEqual(FlockLines{ .writer = 4242 }, flockLinesIn(table, 0xfd, 1, 131074));
    try testing.expectEqual(FlockLines{ .shared = true }, flockLinesIn(table, 0xfd, 1, 131075));
    try testing.expectEqual(FlockLines{}, flockLinesIn(table, 0xfd, 1, 131076));
    try testing.expectEqual(FlockLines{ .writer = 4245 }, flockLinesIn(table, 0, 0x1f, 9));
    try testing.expectEqual(FlockLines{}, flockLinesIn(table, 0xfd, 2, 131074));
    try testing.expectEqual(FlockLines{}, flockLinesIn("garbage\n\n: : :\n", 1, 1, 1));
    const tail = FlockLine.parse("\t1: FLOCK  ADVISORY  WRITE 4247 00:2b:77 0 EOF").?;
    try testing.expect(tail.exclusive and tail.pid == 4247 and tail.on(0, 0x2b, 77));
    // A real file: no lock, then our exclusive flock, then released. Pid-
    // tagged: two test processes on the venue never share the probe.
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/build/tmp/proc-flock-probe-{d}", .{linux.getpid()}, 0);
    _ = linux.mkdir("/build/tmp", 0o755);
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .CREAT = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    const fd: linux.fd_t = @intCast(rc);
    defer {
        _ = linux.close(fd);
        _ = linux.unlink(path.ptr);
    }
    try testing.expect(!writerFlockHeld(testing.io, path, null));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(fd, std.posix.LOCK.EX | std.posix.LOCK.NB)));
    try testing.expect(writerFlockHeld(testing.io, path, null));
    try testing.expectEqual(linux.getpid(), exclusiveLocker(path).?.pid);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(fd, std.posix.LOCK.UN)));
    try testing.expect(!writerFlockHeld(testing.io, path, null));
}

test "flockExclusive waits out an EXCLUSIVE holder that is not this binary — systemd-udevd's flock(LOCK_EX) + BLKRRPART after every write-close of a whole disk — and opens once it lets go; an exclusive holder of this binary (here: this process) still refuses at once" {
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "/build/tmp/proc-flock-transient-{d}", .{linux.getpid()}, 0);
    _ = linux.mkdir("/build/tmp", 0o755);
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .CREAT = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    const fd: linux.fd_t = @intCast(rc);
    defer {
        _ = linux.close(fd);
        _ = linux.unlink(path.ptr);
    }
    var waits: counters.ShardedCounter = .{};
    // This process holds it from another open file: refused, no wait.
    {
        const rc2 = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc2));
        const own: linux.fd_t = @intCast(rc2);
        defer _ = linux.close(own);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(own, std.posix.LOCK.EX | std.posix.LOCK.NB)));
        var locker: ?Holder = null;
        var exiting_waits: counters.ShardedCounter = .{};
        try testing.expectEqual(linux.E.AGAIN, flockExclusive(testing.io, fd, .{ .shared = &waits, .exiting = &exiting_waits }, &locker));
        try testing.expectEqual(@as(u64, 0), waits.load());
        try testing.expectEqual(@as(u64, 0), exiting_waits.load());
        // This process runs no mount verb: a live holder, judged so.
        try testing.expect(locker != null and locker.?.squeezefs and locker.?.pid == linux.getpid() and locker.?.exiting == null);
    }
    // The stand-in for the udev worker: flock(1) holding LOCK_EX until its
    // `cat` reads EOF on our pipe.
    var holder = try std.process.spawn(testing.io, .{ .argv = &.{ "flock", "-x", path, "cat" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer if (holder.stdin) |s| {
        s.close(testing.io);
        holder.stdin = null;
        _ = holder.wait(testing.io) catch {};
    };
    _ = try awaitLocker(path, @intCast(holder.id.?));
    const Opener = struct {
        fn run(f: linux.fd_t, w: *counters.ShardedCounter, out: *linux.E, done: *std.atomic.Value(bool)) void {
            var locker: ?Holder = null;
            out.* = flockExclusive(testing.io, f, .{ .shared = w }, &locker);
            done.store(true, .release);
        }
    };
    var result: linux.E = .SUCCESS;
    var done: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, Opener.run, .{ fd, &waits, &result, &done });
    // The opener met the holder and is waiting (or, refusing it, is done):
    // only then let go.
    while (waits.load() == 0 and !done.load(.acquire)) try std.Thread.yield();
    holder.stdin.?.close(testing.io);
    holder.stdin = null;
    _ = try holder.wait(testing.io);
    t.join();
    try testing.expectEqual(linux.E.SUCCESS, result);
    try testing.expect(waits.load() > 0);
}

/// A scratch file pid-tagged under `/build/tmp`; null = not writable here.
fn scratch(buf: []u8, tag: []const u8) !?[:0]const u8 {
    const path = try std.fmt.bufPrintSentinel(buf, "/build/tmp/proc-flock-{s}-{d}", .{ tag, linux.getpid() }, 0);
    _ = linux.mkdir("/build/tmp", 0o755);
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .CREAT = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) return null;
    _ = linux.close(@intCast(rc));
    return path;
}

/// `pid` took its lock on `path`: a census names it (one that tore names
/// none — the next is asked). The locker named.
fn awaitLocker(path: []const u8, pid: linux.pid_t) !Holder {
    const hang_guard = clock.monotonicNs() + 60 * std.time.ns_per_s;
    while (true) {
        if (exclusiveLocker(path)) |h| return h;
        if (clock.monotonicNs() >= hang_guard) {
            std.debug.print("\npid {d} never took the lock on {s}\n", .{ pid, path });
            return error.HolderNeverLocked;
        }
        try std.Thread.yield();
    }
}

/// A census `/proc/locks` tears, on demand. The table is a positional
/// seq_file: each `read(2)` serves one page under the lock table's lock and
/// the next resumes at the record INDEX it reached, so records dropped
/// before that index between two reads shift every later record down and
/// as many at the boundary are never printed. The global list is per-CPU,
/// walked in CPU order, each CPU's newest first: byte-range locks taken on
/// `cpu` AFTER the holder's lock was taken there (pin the holder's creator
/// to `cpu` too) fill the first page and stand before it; the seam drops
/// them all between the census's first page and its next read, and the
/// holder's record lands among those skipped.
const TornCensus = struct {
    /// The venue's one rig: another copy's fillers taken after this
    /// holder's lock would stand before it, and each drop tears every
    /// census on the host.
    const VENUE_LOCK = "/build/tmp/proc-flock-torn-census.lock";
    venue_fd: linux.fd_t,
    /// The fillers' file, holding them (closing it drops them all).
    fd: linux.fd_t = -1,
    fired: std.atomic.Value(bool) = .init(false),
    /// `exiting + shared` of the census's flockExclusive when the tear fired.
    counted_at_fire: u64 = 0,
    counters: ?Waits = null,
    hook: TestSeams.Hook = undefined,

    /// Taken before the holder's lock exists; held until `end` (another
    /// copy's rig is milliseconds).
    fn begin(counters_: ?Waits) !TornCensus {
        const rc = linux.open(VENUE_LOCK, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .CREAT = true }, 0o644);
        if (linux.errno(rc) != .SUCCESS) return error.RigUnopenable;
        const fd: linux.fd_t = @intCast(rc);
        while (true) switch (linux.errno(linux.flock(fd, std.posix.LOCK.EX))) {
            .SUCCESS => return .{ .venue_fd = fd, .counters = counters_ },
            .INTR => {},
            else => {
                _ = linux.close(fd);
                return error.RigUnlocked;
            },
        };
    }

    fn end(self: *TornCensus) void {
        disarm();
        self.drop();
        _ = linux.close(self.venue_fd);
    }

    /// The lowest CPU this thread may run on, and its current mask.
    fn firstCpu(mask: *linux.cpu_set_t) !usize {
        if (linux.errno(linux.sched_getaffinity(0, @sizeOf(linux.cpu_set_t), mask)) != .SUCCESS) return error.NoAffinity;
        for (mask, 0..) |word, i| if (word != 0) return i * @bitSizeOf(usize) + @ctz(word);
        return error.NoAffinity;
    }

    fn pinCpu(cpu: usize) !void {
        var one: linux.cpu_set_t = @splat(0);
        one[cpu / @bitSizeOf(usize)] = @as(usize, 1) << @intCast(cpu % @bitSizeOf(usize));
        try linux.sched_setaffinity(0, &one);
    }

    /// The fillers, on `cpu` (then this thread's `mask` again): one record
    /// per disjoint byte, `N: POSIX  ADVISORY  READ  <pid> <dev>:<ino> s e`
    /// (≥ 40 B), page/16 of them — 2.5 pages, past the first whatever the
    /// page size.
    fn take(self: *TornCensus, filler: [:0]const u8, cpu: usize, mask: *const linux.cpu_set_t) !void {
        self.drop();
        try pinCpu(cpu);
        defer linux.sched_setaffinity(0, mask) catch {};
        const rc = linux.open(filler.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.FillerUnopenable;
        self.fd = @intCast(rc);
        var range = std.mem.zeroes(linux.Flock);
        range.type = linux.F.RDLCK;
        range.whence = linux.SEEK.SET;
        range.len = 1;
        for (0..std.heap.pageSize() / 16) |i| {
            range.start = @intCast(2 * i);
            if (linux.errno(linux.fcntl(self.fd, linux.F.SETLK, @intFromPtr(&range))) != .SUCCESS) return error.FillerRefused;
        }
        self.fired.store(false, .release);
    }

    fn drop(self: *TornCensus) void {
        if (self.fd < 0) return;
        _ = linux.close(self.fd);
        self.fd = -1;
    }

    fn tear(ctx: *anyopaque) void {
        const self: *TornCensus = @ptrCast(@alignCast(ctx));
        if (self.fired.load(.acquire)) return;
        if (self.counters) |c| self.counted_at_fire = c.exiting.?.load() + c.shared.?.load();
        self.drop();
        // Release pairs with the test's acquire of `fired`.
        self.fired.store(true, .release);
    }

    /// The next census (and only it, while the fillers stand) tears.
    fn arm(self: *TornCensus) void {
        self.hook = .{ .ctx = self, .call = tear };
        // Release pairs with the census's acquire load (`lockerOf`).
        test_seams.between_locks_pages.store(&self.hook, .release);
    }

    fn disarm() void {
        test_seams.between_locks_pages.store(null, .release);
    }
};

test "writerFlockHeld (the readers' 'is a writer here?') waits out an exclusive holder that is not this binary — udevd's re-read after the writer's last close — and reads 'no writer' once it lets go; this process's own holder reads 'writer' with no wait" {
    var path_buf: [64]u8 = undefined;
    const path = (try scratch(&path_buf, "reader")) orelse return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer _ = linux.unlink(path.ptr);
    var waits: counters.ShardedCounter = .{};
    {
        const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
        const own: linux.fd_t = @intCast(rc);
        defer _ = linux.close(own);
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(own, std.posix.LOCK.EX | std.posix.LOCK.NB)));
        try testing.expect(writerFlockHeld(testing.io, path, &waits));
        try testing.expectEqual(@as(u64, 0), waits.load());
    }
    var holder = try std.process.spawn(testing.io, .{ .argv = &.{ "flock", "-x", path, "cat" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer if (holder.stdin) |s| {
        s.close(testing.io);
        holder.stdin = null;
        _ = holder.wait(testing.io) catch {};
    };
    _ = try awaitLocker(path, @intCast(holder.id.?));
    const Reader = struct {
        fn run(p: []const u8, w: *counters.ShardedCounter, out: *bool, done: *std.atomic.Value(bool)) void {
            out.* = writerFlockHeld(testing.io, p, w);
            done.store(true, .release);
        }
    };
    var held = true;
    var done: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, Reader.run, .{ path, &waits, &held, &done });
    // The reader met the holder and is waiting (or, judging it, is done):
    // only then let go.
    while (waits.load() == 0 and !done.load(.acquire)) try std.Thread.yield();
    holder.stdin.?.close(testing.io);
    holder.stdin = null;
    _ = try holder.wait(testing.io);
    t.join();
    try testing.expect(!held);
    try testing.expect(waits.load() > 0);
}

test "an exclusive holder that is not this binary and outlasts the bound: flockExclusive refuses and the refusal names it by pid and comm ('pid N (flock)', not 'another squeezefs process'); writerFlockHeld reads it as a writer" {
    var path_buf: [64]u8 = undefined;
    const path = (try scratch(&path_buf, "long")) orelse return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer _ = linux.unlink(path.ptr);
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var holder = try std.process.spawn(testing.io, .{ .argv = &.{ "flock", "-x", path, "cat" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer {
        holder.stdin.?.close(testing.io);
        holder.stdin = null;
        _ = holder.wait(testing.io) catch {};
    }
    _ = try awaitLocker(path, @intCast(holder.id.?));
    // Both judgements wait out the same bound: run them side by side.
    const Reader = struct {
        fn run(p: []const u8, out: *bool) void {
            out.* = writerFlockHeld(testing.io, p, null);
        }
    };
    var held = false;
    const t = try std.Thread.spawn(.{}, Reader.run, .{ path, &held });
    var locker: ?Holder = null;
    const e = flockExclusive(testing.io, fd, .{}, &locker);
    t.join();
    try testing.expectEqual(linux.E.AGAIN, e);
    try testing.expect(held);
    try testing.expect(locker != null);
    try testing.expectEqual(@as(linux.pid_t, @intCast(holder.id.?)), locker.?.pid);
    try testing.expect(!locker.?.squeezefs);
    var buf: [192]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeLocker(&w, locker);
    var want_buf: [32]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "pid {d} (flock)", .{locker.?.pid});
    if (std.mem.indexOf(u8, w.buffered(), want) == null or std.mem.indexOf(u8, w.buffered(), "another squeezefs") != null) {
        std.debug.print("\nthe refusal: {s}\n", .{w.buffered()});
        return error.LockerUnnamed;
    }
}

test "a census /proc/locks TORE (a positional seq_file read a page per read(2): locks dropped before the page boundary between two reads hide the records at it) names no locker while flock(1) holds; writerFlockHeld still reads a writer — 'no writer' is the kernel's word (a LOCK_SH | LOCK_NB granted), read only once the holder lets go (gate 137)" {
    var path_buf: [64]u8 = undefined;
    const path = (try scratch(&path_buf, "torn")) orelse return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer _ = linux.unlink(path.ptr);
    var filler_buf: [64]u8 = undefined;
    const filler = (try scratch(&filler_buf, "torn-fill")).?;
    defer _ = linux.unlink(filler.ptr);
    var mask: linux.cpu_set_t = undefined;
    const cpu = try TornCensus.firstCpu(&mask);
    var rig = try TornCensus.begin(null);
    defer rig.end();
    // flock(1) inherits the pin: its lock is on `cpu`'s list.
    try TornCensus.pinCpu(cpu);
    const spawned = std.process.spawn(testing.io, .{ .argv = &.{ "flock", "-x", path, "cat" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    try linux.sched_setaffinity(0, &mask);
    var holder = try spawned;
    defer if (holder.stdin) |s| {
        s.close(testing.io);
        holder.stdin = null;
        _ = holder.wait(testing.io) catch {};
    };
    _ = try awaitLocker(path, @intCast(holder.id.?));
    // The instrument: the census tears, the kernel's word stands.
    try rig.take(filler, cpu, &mask);
    rig.arm();
    try testing.expectEqual(@as(?Holder, null), exclusiveLocker(path));
    try testing.expect(rig.fired.load(.acquire));
    try testing.expectEqual(@as(?bool, true), exclusiveStands(path));
    // The reader's first census tears the same way.
    try rig.take(filler, cpu, &mask);
    const Reader = struct {
        fn run(p: []const u8, w: *counters.ShardedCounter, out: *bool, done: *std.atomic.Value(bool)) void {
            out.* = writerFlockHeld(testing.io, p, w);
            done.store(true, .release);
        }
    };
    var waits: counters.ShardedCounter = .{};
    var held = true;
    var done: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, Reader.run, .{ path, &waits, &held, &done });
    // The reader ends within its bound, held or not.
    var joined = false;
    defer if (!joined) t.join();
    // The reader is waiting (or, judging, is done): only then let go.
    while (waits.load() == 0 and !done.load(.acquire)) std.Thread.yield() catch {};
    const judged_while_held = done.load(.acquire);
    holder.stdin.?.close(testing.io);
    holder.stdin = null;
    _ = holder.wait(testing.io) catch {};
    t.join();
    joined = true;
    try testing.expect(rig.fired.load(.acquire));
    // While flock(1) held, the only verdict is "writer" (the bound outlasted,
    // on a host that starved this thread past it); once it let go, "no writer".
    try testing.expect(if (judged_while_held) held else !held);
    try testing.expect(waits.load() > 0);
}

test "a LIVE lock held through a description THIS process holds is named off its own fdinfo, never the census: with /proc/locks torn under it (the seam armed, a page of locks standing before it), flockExclusive refuses at once (no wait, the holder this process) and writerFlockHeld reads 'writer' with no wait — the census is never read" {
    var path_buf: [64]u8 = undefined;
    const path = (try scratch(&path_buf, "own")) orelse return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer _ = linux.unlink(path.ptr);
    var filler_buf: [64]u8 = undefined;
    const filler = (try scratch(&filler_buf, "own-fill")).?;
    defer _ = linux.unlink(filler.ptr);
    var mask: linux.cpu_set_t = undefined;
    const cpu = try TornCensus.firstCpu(&mask);
    var rig = try TornCensus.begin(null);
    defer rig.end();
    const rc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    const rc_own = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc_own));
    const own: linux.fd_t = @intCast(rc_own);
    defer _ = linux.close(own);
    try TornCensus.pinCpu(cpu);
    const locked = linux.errno(linux.flock(own, std.posix.LOCK.EX | std.posix.LOCK.NB));
    try linux.sched_setaffinity(0, &mask);
    try testing.expectEqual(linux.E.SUCCESS, locked);
    try rig.take(filler, cpu, &mask);
    rig.arm();
    var shared: counters.ShardedCounter = .{};
    var exiting: counters.ShardedCounter = .{};
    var locker: ?Holder = null;
    try testing.expectEqual(linux.E.AGAIN, flockExclusive(testing.io, fd, .{ .shared = &shared, .exiting = &exiting }, &locker));
    try testing.expectEqual(@as(u64, 0), shared.load() + exiting.load());
    try testing.expect(locker != null and locker.?.pid == linux.getpid() and locker.?.squeezefs and locker.?.exiting == null);
    try rig.take(filler, cpu, &mask);
    var waits: counters.ShardedCounter = .{};
    try testing.expect(writerFlockHeld(testing.io, path, &waits));
    try testing.expectEqual(@as(u64, 0), waits.load());
    try testing.expect(!rig.fired.load(.acquire));
}

test "a DEAD creator's lock on a description THIS process holds (the replay hold, the supervisor's part) is named off this process's fdinfo from the first round: with /proc/locks torn under it, flockExclusive judges it `replay` at once — no shared wait — and opens once the description closes" {
    var path_buf: [64]u8 = undefined;
    const path = (try scratch(&path_buf, "own-replay")) orelse return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer _ = linux.unlink(path.ptr);
    var filler_buf: [72]u8 = undefined;
    const filler = (try scratch(&filler_buf, "own-replay-fill")).?;
    defer _ = linux.unlink(filler.ptr);
    var mask: linux.cpu_set_t = undefined;
    const cpu = try TornCensus.firstCpu(&mask);
    var rig = try TornCensus.begin(null);
    defer rig.end();
    const rc_s = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc_s));
    const supervisor_fd: linux.fd_t = @intCast(rc_s);
    var released = false;
    defer if (!released) {
        _ = linux.close(supervisor_fd);
    };
    // The creator inherits the pin: its lock is on `cpu`'s list.
    try TornCensus.pinCpu(cpu);
    const rc_c = linux.fork();
    if (rc_c == 0) {
        _ = linux.flock(supervisor_fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
        linux.exit(0);
    }
    try linux.sched_setaffinity(0, &mask);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc_c));
    const creator: linux.pid_t = @intCast(rc_c);
    var status: i32 = 0;
    _ = linux.waitpid(creator, &status, 0);
    const rc2 = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc2));
    const fd: linux.fd_t = @intCast(rc2);
    defer _ = linux.close(fd);
    try rig.take(filler, cpu, &mask);
    rig.arm();
    var shared: counters.ShardedCounter = .{};
    var exiting: counters.ShardedCounter = .{};
    const Opener = struct {
        fn run(f: linux.fd_t, w: Waits, out: *linux.E, holder: *?Holder, done: *std.atomic.Value(bool)) void {
            out.* = flockExclusive(testing.io, f, w, holder);
            done.store(true, .release);
        }
    };
    var result: linux.E = .SUCCESS;
    var locker: ?Holder = null;
    var done: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, Opener.run, .{ fd, Waits{ .shared = &shared, .exiting = &exiting }, &result, &locker, &done });
    // The opener ends once the description closes.
    var joined = false;
    defer if (!joined) {
        if (!released) _ = linux.close(supervisor_fd);
        released = true;
        t.join();
    };
    // A round counted: only then release.
    while (exiting.load() + shared.load() == 0 and !done.load(.acquire)) std.Thread.yield() catch {};
    _ = linux.close(supervisor_fd);
    released = true;
    t.join();
    joined = true;
    try testing.expectEqual(linux.E.SUCCESS, result);
    try testing.expectEqual(@as(u64, 0), shared.load());
    try testing.expect(exiting.load() > 0);
    try testing.expect(locker != null and locker.?.pid == creator and locker.?.exiting == .replay);
    try testing.expect(!rig.fired.load(.acquire));
}

test "the orderly-exit ceiling is the umount verb's exit bound plus two ticks (the pre-signal census, the replay) and dwarfs udev's wait; the exiting step is the verb's exit-poll quantum; a live foreign locker is never judged exiting" {
    try testing.expectEqual(umount_verb.DAEMON_EXIT_WAIT_NS + 2 * tick_law.tick_ns, EXITING_HOLDER_WAIT_NS);
    try testing.expect(EXITING_HOLDER_WAIT_NS > SHARED_LOCK_WAIT_NS);
    try testing.expectEqual(@as(i64, 20), EXITING_RETRY_MS);
    try testing.expectEqual(@as(?Exiting, null), judgeExiting(testing.io, linux.getpid(), false));
    // This process (alive, no mount verb) is a live holder of this binary.
    try testing.expectEqual(@as(?Exiting, null), judgeExiting(testing.io, linux.getpid(), true));
}

test "a cmdline is a mount verb's iff the CLI grammar reads it so, and its mountpoint must be absolute; the umount verb's cmdline names its mountpoint through the same grammar (flags in any order); other verbs, garbage and an empty line name nothing" {
    const daemon_line = "squeezefs\x00mount\x00--daemon\x00--supervise\x00--log-file\x00/var/log/sqz.log\x00-o\x00default_permissions,allow_other\x00sqmeta:///dev/mapper/meta\x00/mnt/scratch\x00";
    try testing.expectEqualStrings("/mnt/scratch", mountpointOfCmdline(daemon_line).?);
    try testing.expectEqualStrings("/mnt/a", mountpointOfCmdline("squeezefs\x00mount\x00sqmeta:///x\x00/mnt/a\x00").?);
    try testing.expect(mountpointOfCmdline("squeezefs\x00mount\x00sqmeta:///x\x00mnt\x00") == null);
    try testing.expect(mountpointOfCmdline("squeezefs\x00umount\x00/mnt/a\x00") == null);
    try testing.expect(mountpointOfCmdline("squeezefs\x00fsck\x00--offline\x00sqmeta:///x\x00") == null);
    try testing.expect(mountpointOfCmdline("bash\x00-c\x00mount\x00") == null);
    try testing.expect(mountpointOfCmdline("") == null);
    try testing.expect(mountpointOfCmdline("squeezefs\x00") == null);
    try testing.expect(cmdlineUmounts("squeezefs\x00umount\x00/mnt/a\x00", "/mnt/a"));
    try testing.expect(cmdlineUmounts("squeezefs\x00umount\x00--lazy\x00/mnt/a\x00", "/mnt/a"));
    try testing.expect(cmdlineUmounts("squeezefs\x00umount\x00/mnt/a\x00-l\x00", "/mnt/a"));
    try testing.expect(!cmdlineUmounts("squeezefs\x00umount\x00/mnt/a\x00", "/mnt/ab"));
    try testing.expect(!cmdlineUmounts("squeezefs\x00umount\x00/mnt/a\x00", "/mnt"));
    try testing.expect(!cmdlineUmounts("squeezefs\x00mount\x00sqmeta:///x\x00/mnt/a\x00", "/mnt/a"));
    try testing.expect(!cmdlineUmounts("umount\x00/mnt/a\x00", "/mnt/a"));
    try testing.expect(!cmdlineUmounts("", "/mnt/a"));
}

test "umountInFlight: a process running `squeezefs umount <dir>` (a shell stand-in under that argv) is seen for exactly that directory and for no other; gone once it exits" {
    _ = linux.mkdir("/build/tmp", 0o755);
    var db: [64:0]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&db, "/build/tmp/proc-umount-verb-{d}", .{linux.getpid()}, 0);
    if (linux.errno(linux.mkdir(dir.ptr, 0o755)) != .SUCCESS) return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer Io.Dir.cwd().deleteTree(testing.io, dir) catch {};
    // The stand-in: `/bin/sh` exec'd under the verb's argv (`squeezefs
    // umount <dir>`), running the command file `umount` in `dir` (a
    // shell's command file is its first word), which says ready on stdout
    // and parks on stdin until EOF.
    var sp: [96]u8 = undefined;
    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try std.fmt.bufPrint(&sp, "{s}/umount", .{dir}), .data = "echo ok\nread x\n" });
    var park: [2]linux.fd_t = undefined;
    var ready: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&park, .{ .CLOEXEC = true })));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })));
    const rc = linux.fork();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    if (rc == 0) {
        _ = linux.chdir(dir.ptr);
        _ = linux.dup2(park[0], 0);
        _ = linux.dup2(ready[1], 1);
        const argv = [_:null]?[*:0]const u8{ "squeezefs", "umount", dir.ptr };
        const envp = [_:null]?[*:0]const u8{};
        _ = linux.execve("/bin/sh", &argv, &envp);
        linux.exit(127);
    }
    const verb: linux.pid_t = @intCast(rc);
    _ = linux.close(park[0]);
    _ = linux.close(ready[1]);
    var reaped = false;
    defer if (!reaped) {
        _ = linux.close(park[1]);
        var status: i32 = 0;
        _ = linux.waitpid(verb, &status, 0);
    };
    var byte: [3]u8 = undefined;
    _ = linux.read(ready[0], &byte, 3);
    _ = linux.close(ready[0]);
    try testing.expect(umountInFlight(testing.io, dir));
    try testing.expect(!umountInFlight(testing.io, "/build/tmp/proc-umount-verb-other"));
    try testing.expect(!umountInFlight(testing.io, "/build/tmp"));
    // EOF on its stdin ends the verb.
    _ = linux.close(park[1]);
    var status: i32 = 0;
    _ = linux.waitpid(verb, &status, 0);
    reaped = true;
    try testing.expect(!umountInFlight(testing.io, dir));
}

test "the replay hold: a writer lock whose CREATOR has exited while its open file description lives on (the supervisor's hold through the journal tail's replay) is judged `replay` and waited out — flockExclusive counts the exiting waits, names the holder, and succeeds once the description closes; the shared-holder counter stays 0" {
    var path_buf: [64]u8 = undefined;
    const path = (try scratch(&path_buf, "replay")) orelse return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer _ = linux.unlink(path.ptr);
    // The description the lock will live on: opened here, so it outlives
    // the child that takes the lock (the daemon) — this process is the
    // supervisor's part.
    const rc_s = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc_s));
    const supervisor_fd: linux.fd_t = @intCast(rc_s);
    var released = false;
    defer if (!released) {
        _ = linux.close(supervisor_fd);
    };
    const rc = linux.fork();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    if (rc == 0) {
        _ = linux.flock(supervisor_fd, std.posix.LOCK.EX | std.posix.LOCK.NB);
        linux.exit(0);
    }
    const creator: linux.pid_t = @intCast(rc);
    var status: i32 = 0;
    _ = linux.waitpid(creator, &status, 0);
    // The lock stands with a dead creator: `/proc/locks` names its pid,
    // whose exe is unreadable now (not "squeezefs") — the replay all the same.
    const seen = try awaitLocker(path, creator);
    try testing.expectEqual(creator, seen.pid);
    try testing.expectEqual(@as(?Exiting, .replay), judgeExiting(testing.io, creator, seen.squeezefs));
    const rc2 = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc2));
    const fd: linux.fd_t = @intCast(rc2);
    defer _ = linux.close(fd);
    var shared: counters.ShardedCounter = .{};
    var exiting: counters.ShardedCounter = .{};
    const Opener = struct {
        fn run(f: linux.fd_t, w: Waits, out: *linux.E, holder: *?Holder, done: *std.atomic.Value(bool)) void {
            out.* = flockExclusive(testing.io, f, w, holder);
            done.store(true, .release);
        }
    };
    var result: linux.E = .SUCCESS;
    var locker: ?Holder = null;
    var done: std.atomic.Value(bool) = .init(false);
    const t = try std.Thread.spawn(.{}, Opener.run, .{ fd, Waits{ .shared = &shared, .exiting = &exiting }, &result, &locker, &done });
    // The opener met the dead creator's lock and waits: only then release.
    while (exiting.load() == 0 and !done.load(.acquire)) try std.Thread.yield();
    _ = linux.close(supervisor_fd);
    released = true;
    t.join();
    try testing.expectEqual(linux.E.SUCCESS, result);
    try testing.expect(exiting.load() > 0);
    try testing.expectEqual(@as(u64, 0), shared.load());
    try testing.expect(locker != null and locker.?.pid == creator and locker.?.exiting == .replay);
    // The refusal text an outlasted ceiling would carry names the class.
    var buf: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeLocker(&w, locker);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "orderly-exit ceiling while exiting (its process is gone") != null);
}

test "a census /proc/locks TORE behind an EXITING holder whose description ANOTHER process holds (the supervisor's) names no locker: a round that saw no flock counts in no class and keeps the last judgement — torn at the first round and mid-wait, the exiting wait goes on (never a shared wait, never udev's 5 s bound: a mount racing an orderly exit refused BUSY early) and opens once the description closes" {
    var path_buf: [64]u8 = undefined;
    const path = (try scratch(&path_buf, "torn-replay")) orelse return testkit.skip(@src(), .no_device, "/build/tmp is not writable on this host (the venue's cache volume)");
    defer _ = linux.unlink(path.ptr);
    var filler_buf: [72]u8 = undefined;
    const filler = (try scratch(&filler_buf, "torn-replay-fill")).?;
    defer _ = linux.unlink(filler.ptr);
    var mask: linux.cpu_set_t = undefined;
    const cpu = try TornCensus.firstCpu(&mask);
    var shared: counters.ShardedCounter = .{};
    var exiting: counters.ShardedCounter = .{};
    var rig = try TornCensus.begin(.{ .shared = &shared, .exiting = &exiting });
    defer rig.end();
    // The supervisor's part, in a child: it opens the description, its own
    // child (the daemon) takes the lock and exits, and it holds the
    // description until `hold` reaches EOF — no description of this
    // process holds the lock, so only the census can name it. `ready`
    // carries the creator's pid once it is reaped. Raw syscalls only.
    var hold: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&hold, .{ .CLOEXEC = true })));
    var ready: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })));
    // Both children inherit the pin: the lock is on `cpu`'s list.
    try TornCensus.pinCpu(cpu);
    const rc_s = linux.fork();
    if (rc_s == 0) {
        _ = linux.close(hold[1]);
        _ = linux.close(ready[0]);
        const rc_d = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
        if (linux.errno(rc_d) != .SUCCESS) linux.exit(1);
        const d: linux.fd_t = @intCast(rc_d);
        const rc_c = linux.fork();
        if (rc_c == 0) {
            _ = linux.flock(d, std.posix.LOCK.EX | std.posix.LOCK.NB);
            linux.exit(0);
        }
        const daemon: linux.pid_t = @intCast(rc_c);
        var daemon_status: i32 = 0;
        _ = linux.waitpid(daemon, &daemon_status, 0);
        _ = linux.write(ready[1], std.mem.asBytes(&daemon), @sizeOf(linux.pid_t));
        var eof: [1]u8 = undefined;
        _ = linux.read(hold[0], &eof, 1);
        linux.exit(0);
    }
    try linux.sched_setaffinity(0, &mask);
    _ = linux.close(hold[0]);
    _ = linux.close(ready[1]);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc_s));
    const supervisor: linux.pid_t = @intCast(rc_s);
    var released = false;
    defer if (!released) {
        _ = linux.close(hold[1]);
        var status: i32 = 0;
        _ = linux.waitpid(supervisor, &status, 0);
    };
    var creator: linux.pid_t = 0;
    const got = linux.read(ready[0], std.mem.asBytes(&creator), @sizeOf(linux.pid_t));
    _ = linux.close(ready[0]);
    if (linux.errno(got) != .SUCCESS or got != @sizeOf(linux.pid_t)) return error.SupervisorStandInFailed;
    try testing.expectEqual(creator, (try awaitLocker(path, creator)).pid);
    const rc2 = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc2));
    const fd: linux.fd_t = @intCast(rc2);
    defer _ = linux.close(fd);
    const Opener = struct {
        fn run(f: linux.fd_t, w: Waits, out: *linux.E, holder: *?Holder, done: *std.atomic.Value(bool)) void {
            out.* = flockExclusive(testing.io, f, w, holder);
            done.store(true, .release);
        }
    };
    var result: linux.E = .SUCCESS;
    var locker: ?Holder = null;
    var done: std.atomic.Value(bool) = .init(false);
    // The opener's first census tears.
    try rig.take(filler, cpu, &mask);
    rig.arm();
    const t = try std.Thread.spawn(.{}, Opener.run, .{ fd, Waits{ .shared = &shared, .exiting = &exiting }, &result, &locker, &done });
    // The opener ends once the description closes.
    var joined = false;
    defer if (!joined) {
        if (!released) {
            _ = linux.close(hold[1]);
            var status: i32 = 0;
            _ = linux.waitpid(supervisor, &status, 0);
        }
        released = true;
        t.join();
    };
    // A later round named the replay and counted it: tear one mid-wait,
    // and release once a round after it has counted.
    while (!done.load(.acquire) and !(rig.fired.load(.acquire) and exiting.load() > 0)) std.Thread.yield() catch {};
    const first_tore = rig.fired.load(.acquire);
    try rig.take(filler, cpu, &mask);
    rig.arm();
    while (!done.load(.acquire) and !(rig.fired.load(.acquire) and exiting.load() + shared.load() > rig.counted_at_fire)) std.Thread.yield() catch {};
    TornCensus.disarm();
    _ = linux.close(hold[1]);
    var reaped: i32 = 0;
    _ = linux.waitpid(supervisor, &reaped, 0);
    released = true;
    t.join();
    joined = true;
    try testing.expect(first_tore and rig.fired.load(.acquire));
    try testing.expectEqual(linux.E.SUCCESS, result);
    try testing.expectEqual(@as(u64, 0), shared.load());
    try testing.expect(locker != null and locker.?.pid == creator and locker.?.exiting == .replay);
}

/// `argv` ran and exited 0 (its output dropped).
fn runOk(argv: []const []const u8) bool {
    var child = std.process.spawn(testing.io, .{ .argv = argv, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore }) catch return false;
    const term = child.wait(testing.io) catch return false;
    return term == .exited and term.exited == 0;
}

test "a file on btrfs, whose statx device is the subvolume's anonymous one while /proc/locks prints the superblock's: exclusiveLocker still finds flock(1)'s exclusive lock (a writer guard blind on Omarchy's default filesystem)" {
    if (linux.getuid() != 0) return testkit.skip(@src(), .no_root, "a loop mount needs root");
    var dir_buf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dir_buf, "/build/tmp/proc-btrfs-{d}", .{linux.getpid()}, 0);
    var img_buf: [72]u8 = undefined;
    const img = try std.fmt.bufPrintSentinel(&img_buf, "{s}.img", .{dir}, 0);
    var file_buf: [72]u8 = undefined;
    const file = try std.fmt.bufPrintSentinel(&file_buf, "{s}/f", .{dir}, 0);
    defer _ = linux.unlink(img.ptr);
    if (!runOk(&.{ "truncate", "-s", "256M", img }) or !runOk(&.{ "mkfs.btrfs", "-q", "-f", img }))
        return testkit.skip(@src(), .no_device, "no mkfs.btrfs here (btrfs-progs)");
    _ = linux.mkdir(dir.ptr, 0o700);
    defer _ = linux.rmdir(dir.ptr);
    if (!runOk(&.{ "mount", "-o", "loop", img, dir })) return testkit.skip(@src(), .no_device, "no loop-mounted btrfs here (the loop driver, the btrfs module)");
    defer _ = runOk(&.{ "umount", dir });
    const rc = linux.open(file.ptr, .{ .ACCMODE = .RDWR, .CLOEXEC = true, .CREAT = true }, 0o600);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    _ = linux.close(@intCast(rc));
    var holder = try std.process.spawn(testing.io, .{ .argv = &.{ "flock", "-x", file, "cat" }, .stdin = .pipe, .stdout = .ignore, .stderr = .ignore });
    defer {
        holder.stdin.?.close(testing.io);
        holder.stdin = null;
        _ = holder.wait(testing.io) catch {};
    }
    _ = try awaitLocker(file, @intCast(holder.id.?));
}

test "/etc/nvme reads as empty when absent, never written" {
    const e = EtcNvme.read();
    _ = e.hostnqn();
    _ = e.hostid();
    var st: linux.Statx = undefined;
    const before = linux.errno(linux.statx(linux.AT.FDCWD, "/etc/nvme/hostid", 0, .{ .TYPE = true }, &st));
    _ = EtcNvme.read();
    try testing.expectEqual(before, linux.errno(linux.statx(linux.AT.FDCWD, "/etc/nvme/hostid", 0, .{ .TYPE = true }, &st)));
}

fn procTextFuzz(_: void, smith: *std.testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const len = smith.slice(&buf);
    const text = buf[0..len];
    _ = parseUuid(text);
    _ = parseStartTicks(text);
}

test "exeMatches recognizes a rebuilt/deleted squeezefs binary and other squeezefs installs without misclassifying udev or flock" {
    const built = "/home/user/squeezefs-zig/zig-out/bin/squeezefs";
    try testing.expect(exeMatches(built ++ " (deleted)", built));
    try testing.expect(exeMatches("/usr/local/bin/squeezefs", built));
    try testing.expect(exeMatches("/usr/local/bin/squeezefs (deleted)", "/tmp/test-bin"));
    try testing.expect(exeMatches("/tmp/test-bin (deleted)", "/tmp/test-bin"));
    try testing.expect(!exeMatches("/usr/bin/flock", built));
    try testing.expect(!exeMatches("/usr/bin/flock (deleted)", built));
    try testing.expect(!exeMatches("/usr/lib/systemd/systemd-udevd", built));
    try testing.expect(!exeMatches("/usr/bin/squeezefs-helper", built));
    try testing.expect(!exeMatches("", built));
}

test "fuzz: the boot-id uuid and the /proc/<pid>/stat start-ticks parsers are total on arbitrary text" {
    try fuzzkit.fuzz({}, procTextFuzz, .{ .corpus = &.{ fuzzkit.slice("c1c1c1c1-c1c1-4c1c-8c1c-c1c1c1c1c1c1"), fuzzkit.slice("1 (a) b) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 42 0\n"), fuzzkit.slice(")") } });
}
