//! The lock service's kernel side (decision 0005 §4.5, §4.8): three small BPF
//! programs, loaded by this daemon over `bpf(2)` and gone with it.
//!
//!   * `close mark`: at the final `fput` of a FUSE file, before `close(2)` or
//!     exit returns, mark its entry in `marks` if the daemon entered one.
//!   * `ofd hint`: note the thread that blocks in an OFD lock call. FUSE does not
//!     say OFD from POSIX, and only POSIX waits are searched for deadlocks.
//!   * `restart`: run by the daemon; makes a thread's blocked call restart
//!     (`TIF_NOTIFY_SIGNAL`: no signal, no handler, nothing the application sees).
//!
//! The first two attach to functions of the fuse module, which are no stable
//! interface: offsets and ids come from the running kernel's BTF, and
//! the mount proves each program at work before it relies on it
//! (`proveRestart` here, `Service.closeSeen` on the live mount). What cannot be
//! loaded or proven leaves the mount up with every lock call answered ENOLCK (Q6).

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const BPF = linux.BPF;
const Insn = BPF.Insn;
const btf = @import("btf.zig");
const testkit = @import("../core/testkit.zig");
const log = @import("../core/log.zig");
const service = @import("service.zig");

/// Open files with a lock, per mount. Allocated as used (`NO_PREALLOC`), ~80 B
/// each; the bound is on what a runaway process can pin.
const MARKS_MAX = 1 << 20;
/// Threads blocked in OFD calls that are remembered; the oldest goes first, and
/// then only loses its exemption from deadlock detection.
const HINTS_MAX = 4096;
/// Restarts in flight at once: a slot is busy until its thread left the kernel.
const RESTARTS = 64;

// The kernel's own numbers: `linux/bpf.h`, and `FL_*` of `linux/filelock.h`.
const F_NO_PREALLOC = 1 << 0;
const F_SLEEPABLE = 1 << 4;
const PSEUDO_MAP_FD = 1;
const PSEUDO_KFUNC_CALL = 2;
const PSEUDO_FUNC = 4;
const TRACE_FENTRY = 24;
const FL_SLEEP = 1 << 7;
const FL_OFDLCK = 1 << 10;

const Cmd = enum(usize) { map_create = 0, map_lookup = 1, map_update = 2, map_delete = 3, prog_load = 5, prog_run = 10, info_by_fd = 15, raw_tracepoint_open = 17, btf_load = 18, btf_get_fd_by_id = 19, btf_get_next_id = 23 };

const MapCreate = extern struct { map_type: u32, key_size: u32, value_size: u32, max_entries: u32, map_flags: u32 = 0, inner_map_fd: u32 = 0, numa_node: u32 = 0, name: [16]u8, ifindex: u32 = 0, btf_fd: i32 = 0, key_type: u32 = 0, value_type: u32 = 0 };
const MapElem = extern struct { map_fd: i32, pad: u32 = 0, key: u64, value: u64 = 0, flags: u64 = 0 };
const ProgLoad = extern struct {
    prog_type: u32,
    insn_cnt: u32,
    insns: u64,
    license: u64,
    log_level: u32 = 0,
    log_size: u32 = 0,
    log_buf: u64 = 0,
    kern_version: u32 = 0,
    prog_flags: u32 = 0,
    name: [16]u8,
    ifindex: u32 = 0,
    attach_type: u32 = 0,
    btf_fd: i32 = 0,
    func_info_rec_size: u32 = 0,
    func_info: u64 = 0,
    func_info_cnt: u32 = 0,
    line_info_rec_size: u32 = 0,
    line_info: u64 = 0,
    line_info_cnt: u32 = 0,
    attach_btf_id: u32 = 0,
    attach_btf_obj_fd: i32 = 0,
    core_relo_cnt: u32 = 0,
};
const ProgRun = extern struct { prog_fd: i32, retval: u32 = 0, data_sizes: [2]u32 = @splat(0), data_ptrs: [2]u64 = @splat(0), repeat: u32 = 0, duration: u32 = 0, ctx_size_in: u32, ctx_size_out: u32 = 0, ctx_in: u64, ctx_out: u64 = 0, flags: u32 = 0, cpu: u32 = 0, batch_size: u32 = 0, tail: u32 = 0 };
const GetId = extern struct { id: u32, next_id: u32 = 0, open_flags: u32 = 0, token: i32 = 0 };
const InfoByFd = extern struct { fd: i32, len: u32, info: u64 };
const BtfInfo = extern struct { btf: u64 = 0, btf_size: u32 = 0, id: u32 = 0, name: u64, name_len: u32, kernel_btf: u32 = 0 };
const RawTracepoint = extern struct { name: u64 = 0, prog_fd: u32, pad: u32 = 0, cookie: u64 = 0 };
const BtfLoad = extern struct { btf: u64, log_buf: u64 = 0, size: u32, log_size: u32 = 0, log_level: u32 = 0, btf_flags: u32 = 0 };

comptime {
    // `union bpf_attr`'s members (include/uapi/linux/bpf.h).
    std.debug.assert(@offsetOf(MapCreate, "btf_fd") == 48);
    std.debug.assert(@offsetOf(ProgLoad, "attach_type") == 68);
    std.debug.assert(@offsetOf(ProgLoad, "attach_btf_id") == 108);
    std.debug.assert(@offsetOf(ProgRun, "ctx_in") == 48);
}

/// Why the programs are not there: what the mount's log and `status` say.
pub const Refusal = struct {
    what: []const u8 = "",
    errno: linux.E = .SUCCESS,

    fn set(self: *Refusal, what: []const u8, errno: linux.E) error{Unavailable} {
        self.* = .{ .what = what, .errno = errno };
        return error.Unavailable;
    }

    pub fn format(self: Refusal, w: *Io.Writer) Io.Writer.Error!void {
        try w.writeAll(self.what);
        if (self.errno != .SUCCESS) try w.print(" ({t})", .{self.errno});
        if (self.errno == .PERM or self.errno == .ACCES) try w.writeAll(": root's privileges and a kernel that is not locked down are needed");
    }
};

const MarkKey = extern struct { dev: u64, fh: u64 };
const RestartArgs = extern struct { slot: u32, tid: u32 };

pub const Programs = struct {
    marks: linux.fd_t = -1,
    hints: linux.fd_t = -1,
    slots: linux.fd_t = -1,
    restart_prog: linux.fd_t = -1,
    /// Attached while open.
    links: [2]linux.fd_t = @splat(-1),
    next_slot: std.atomic.Value(u32) = .init(0),
    /// The mount's device as the kernel's inodes name it, 0 = not known yet:
    /// no file can be watched before.
    dev: std.atomic.Value(u64) = .init(0),

    /// On a refusal `why` says what is missing, and nothing stays loaded.
    pub fn load(self: *Programs, gpa: Allocator, io: Io, why: *Refusal) error{Unavailable}!void {
        self.* = .{};
        errdefer self.close();
        const cwd = Io.Dir.cwd();
        // ~7 MB on a distribution kernel, read once per mount.
        const vmlinux_blob = cwd.readFileAlloc(io, "/sys/kernel/btf/vmlinux", gpa, .limited(256 << 20)) catch return why.set("the kernel's type information (/sys/kernel/btf/vmlinux) cannot be read", .SUCCESS);
        defer gpa.free(vmlinux_blob);
        const vmlinux = btf.Btf.parse(vmlinux_blob, null) catch return why.set("the kernel's type information cannot be understood", .SUCCESS);
        // Absent when fuse is built into the kernel.
        const fuse_blob: ?[]u8 = cwd.readFileAlloc(io, "/sys/kernel/btf/fuse", gpa, .limited(64 << 20)) catch null;
        defer if (fuse_blob) |b| gpa.free(b);
        const module: ?btf.Btf = if (fuse_blob) |b| btf.Btf.parse(b, &vmlinux) catch return why.set("the fuse module's type information cannot be understood", .SUCCESS) else null;
        const facts = Facts.find(&vmlinux, if (module) |*m| m else &vmlinux) orelse return why.set("this kernel lacks a function or a field the lock programs use", .SUCCESS);
        const fuse_fd: linux.fd_t = if (module != null) try moduleBtf("fuse", why) else 0;
        defer if (fuse_fd != 0) closeFd(fuse_fd);

        var types: BtfLoad = .{ .btf = @intFromPtr(own.blob.ptr), .size = own.blob.len };
        const types_fd = try opened(.btf_load, &types, why, "the kernel refused the lock programs' types");
        defer closeFd(types_fd);
        const map_refused = "the kernel refused a map of the lock programs";
        var marks: MapCreate = .{ .map_type = @backingInt(BPF.MapType.hash), .key_size = @sizeOf(MarkKey), .value_size = 4, .max_entries = MARKS_MAX, .map_flags = F_NO_PREALLOC, .name = objName("sqz_marks") };
        self.marks = try opened(.map_create, &marks, why, map_refused);
        var hints: MapCreate = .{ .map_type = @backingInt(BPF.MapType.lru_hash), .key_size = 4, .value_size = 4, .max_entries = HINTS_MAX, .name = objName("sqz_ofd") };
        self.hints = try opened(.map_create, &hints, why, map_refused);
        var slots: MapCreate = .{ .map_type = @backingInt(BPF.MapType.array), .key_size = 4, .value_size = 8, .max_entries = RESTARTS, .btf_fd = types_fd, .key_type = own.int, .value_type = own.elem, .name = objName("sqz_restart") };
        self.slots = try opened(.map_create, &slots, why, map_refused);

        try self.attach(0, &closeMark(facts, self.marks), "sqz_close_mark", facts.fuse_release, fuse_fd, why);
        try self.attach(1, &ofdHint(facts, self.hints), "sqz_ofd_hint", facts.fuse_file_lock, fuse_fd, why);
        const insns = restartProgram(facts, self.slots);
        const func_info = [_]u32{ 0, own.restart, RESTART_CALLBACK, own.callback };
        var prog: ProgLoad = .{ .prog_type = @backingInt(BPF.ProgType.syscall), .insn_cnt = insns.len, .insns = @intFromPtr(&insns), .license = @intFromPtr("GPL"), .prog_flags = F_SLEEPABLE, .name = objName("sqz_restart"), .btf_fd = types_fd, .func_info_rec_size = 8, .func_info = @intFromPtr(&func_info), .func_info_cnt = 2 };
        self.restart_prog = try verified(&prog, why);
    }

    fn attach(self: *Programs, link: usize, insns: []const Insn, name: []const u8, target: u32, fuse_fd: linux.fd_t, why: *Refusal) error{Unavailable}!void {
        var load_attr: ProgLoad = .{ .prog_type = @backingInt(BPF.ProgType.tracing), .insn_cnt = @intCast(insns.len), .insns = @intFromPtr(insns.ptr), .license = @intFromPtr("GPL"), .name = objName(name), .attach_type = TRACE_FENTRY, .attach_btf_id = target, .attach_btf_obj_fd = fuse_fd };
        const prog = try verified(&load_attr, why);
        // The link keeps the program.
        defer closeFd(prog);
        var attr: RawTracepoint = .{ .prog_fd = @intCast(prog) };
        self.links[link] = try opened(.raw_tracepoint_open, &attr, why, "a lock program could not be attached to the fuse module");
    }

    pub fn close(self: *Programs) void {
        for ([_]*linux.fd_t{ &self.links[0], &self.links[1], &self.restart_prog, &self.slots, &self.hints, &self.marks }) |fd| {
            if (fd.* >= 0) closeFd(fd.*);
            fd.* = -1;
        }
    }

    /// `st_dev` of the mount, as `super_block.s_dev` spells it.
    pub fn setDevice(self: *Programs, st_dev: u64) void {
        self.dev.store(kernelDev(st_dev), .release);
    }

    pub fn kernel(self: *Programs) service.Kernel {
        return .{ .ctx = self, .vtable = &.{ .enter = enter, .closed = closed, .leave = leave, .restart = restart, .ofd = ofd } };
    }

    fn of(ctx: *anyopaque) *Programs {
        return @ptrCast(@alignCast(ctx));
    }

    fn enter(ctx: *anyopaque, fh: u64) bool {
        const self = of(ctx);
        const key: MarkKey = .{ .dev = self.dev.load(.acquire), .fh = fh };
        if (key.dev == 0) return false;
        const open: u32 = 0;
        var attr: MapElem = .{ .map_fd = self.marks, .key = @intFromPtr(&key), .value = @intFromPtr(&open) };
        return linux.errno(bpf(.map_update, &attr)) == .SUCCESS;
    }

    fn closed(ctx: *anyopaque, fh: u64) bool {
        const self = of(ctx);
        const key: MarkKey = .{ .dev = self.dev.load(.acquire), .fh = fh };
        var mark: u32 = 0;
        var attr: MapElem = .{ .map_fd = self.marks, .key = @intFromPtr(&key), .value = @intFromPtr(&mark) };
        return linux.errno(bpf(.map_lookup, &attr)) == .SUCCESS and mark != 0;
    }

    fn leave(ctx: *anyopaque, fh: u64) void {
        const self = of(ctx);
        const key: MarkKey = .{ .dev = self.dev.load(.acquire), .fh = fh };
        var attr: MapElem = .{ .map_fd = self.marks, .key = @intFromPtr(&key) };
        _ = bpf(.map_delete, &attr);
    }

    fn ofd(ctx: *anyopaque, tid: u32) bool {
        var hint: u32 = 0;
        var attr: MapElem = .{ .map_fd = of(ctx).hints, .key = @intFromPtr(&tid), .value = @intFromPtr(&hint) };
        return linux.errno(bpf(.map_lookup, &attr)) == .SUCCESS and hint != 0;
    }

    fn restart(ctx: *anyopaque, tid: u32) bool {
        const self = of(ctx);
        const args: RestartArgs = .{ .slot = self.next_slot.fetchAdd(1, .monotonic) % RESTARTS, .tid = tid };
        var attr: ProgRun = .{ .prog_fd = self.restart_prog, .ctx_size_in = @sizeOf(RestartArgs), .ctx_in = @intFromPtr(&args) };
        return linux.errno(bpf(.prog_run, &attr)) == .SUCCESS and attr.retval == 0;
    }

    /// Restart a thread of our own that is blocked in `epoll_wait`, the call that
    /// shows a notification (EINTR) instead of restarting.
    pub fn proveRestart(self: *Programs, why: *Refusal) error{Unavailable}!void {
        const Sleeper = struct {
            tid: std.atomic.Value(u32) = .init(0),
            result: std.atomic.Value(u32) = .init(pending),
            const pending = std.math.maxInt(u32);

            fn run(s: *@This()) void {
                const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
                var e = linux.errno(rc);
                if (e == .SUCCESS) {
                    const fd: linux.fd_t = @intCast(rc);
                    defer closeFd(fd);
                    var events: [1]linux.epoll_event = undefined;
                    s.tid.store(@intCast(linux.gettid()), .release);
                    e = linux.errno(linux.epoll_wait(fd, &events, 1, PROOF_MS));
                }
                s.result.store(@backingInt(e), .release);
            }
        };
        var s: Sleeper = .{};
        const th = std.Thread.spawn(.{}, Sleeper.run, .{&s}) catch return why.set("no thread to prove the lock-restart program", .SUCCESS);
        defer th.join();
        // A notification that lands before the call blocks is spent: repeat.
        while (s.result.load(.acquire) == Sleeper.pending) {
            const tid = s.tid.load(.acquire);
            if (tid != 0) _ = restart(self, tid);
            const pause: linux.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
            _ = linux.nanosleep(&pause, null);
        }
        if (s.result.load(.acquire) != @backingInt(linux.E.INTR)) return why.set("the lock-restart program does not wake a blocked thread", .SUCCESS);
    }
};

/// How long the proof's thread sleeps unless restarted: long past a wakeup, short
/// for a mount that then refuses locks.
const PROOF_MS = 1000;

/// What the programs take from the running kernel.
const Facts = struct {
    fuse_release: u32,
    fuse_file_lock: u32,
    task_from_vpid: u32,
    task_release: u32,
    schedule_signal: u32,
    inode_sb: i16,
    sb_dev: i16,
    file_private: i16,
    fuse_file_fh: i32,
    lock_flags: i16,

    fn find(vmlinux: *const btf.Btf, fuse: *const btf.Btf) ?Facts {
        const core = vmlinux.member("file_lock", "c") orelse return null;
        const flags = vmlinux.member("file_lock_core", "flc_flags") orelse return null;
        return .{
            .fuse_release = fuse.func("fuse_release") orelse return null,
            .fuse_file_lock = fuse.func("fuse_file_lock") orelse return null,
            .task_from_vpid = vmlinux.func("bpf_task_from_vpid") orelse return null,
            .task_release = vmlinux.func("bpf_task_release") orelse return null,
            .schedule_signal = vmlinux.func("bpf_task_work_schedule_signal") orelse return null,
            .inode_sb = offset(vmlinux.member("inode", "i_sb")) orelse return null,
            .sb_dev = offset(vmlinux.member("super_block", "s_dev")) orelse return null,
            .file_private = offset(vmlinux.member("file", "private_data")) orelse return null,
            .fuse_file_fh = offset(fuse.member("fuse_file", "fh")) orelse return null,
            .lock_flags = offset(core + flags) orelse return null,
        };
    }

    fn offset(at: ?u32) ?i16 {
        return std.math.cast(i16, at orelse return null);
    }
};

// ---- the programs ----

fn mapLoad(dst: Insn.Reg, fd: linux.fd_t) [2]Insn {
    return .{ Insn.ld_map_fd1(dst, fd), Insn.ld_map_fd2(fd) };
}

fn kfunc(id: u32) Insn {
    return .{ .code = BPF.JMP | BPF.CALL, .dst = 0, .src = PSEUDO_KFUNC_CALL, .off = 0, .imm = @bitCast(id) };
}

/// `fuse_release(inode, file)`: `marks[{inode->i_sb->s_dev, file->private_data->fh}] = 1`
/// if it is there.
fn closeMark(f: Facts, marks: linux.fd_t) [23]Insn {
    // Arguments are 8 bytes each at r1. The stack: the key's device at -16, its handle at -8.
    return [_]Insn{
        // r2 = inode, r3 = file.
        Insn.ldx(.double_word, .r2, .r1, 0),
        Insn.ldx(.double_word, .r3, .r1, 8),
        Insn.ldx(.double_word, .r2, .r2, f.inode_sb),
        // `s_dev` is 32 bits: the load clears the key's upper half.
        Insn.ldx(.word, .r2, .r2, f.sb_dev),
        Insn.stx(.double_word, .r10, -16, .r2),
        Insn.mov(.r2, 0),
        Insn.stx(.double_word, .r10, -8, .r2),
        Insn.ldx(.double_word, .r3, .r3, f.file_private),
        Insn.add(.r3, f.fuse_file_fh),
        Insn.mov(.r1, .r10),
        Insn.add(.r1, -8),
        Insn.mov(.r2, 8),
        Insn.call(.probe_read_kernel),
    } ++ mapLoad(.r1, marks) ++ [_]Insn{
        // The key, at -16.
        Insn.mov(.r2, .r10),
        Insn.add(.r2, -16),
        Insn.call(.map_lookup_elem),
        Insn.jeq(.r0, 0, 2),
        Insn.mov(.r1, 1),
        Insn.stx(.word, .r0, 0, .r1),
        Insn.mov(.r0, 0),
        Insn.exit(),
    };
}

/// `fuse_file_lock(file, cmd, fl)`: for a call that may block,
/// `hints[current's tid]` is there iff it is OFD.
fn ofdHint(f: Facts, hints: linux.fd_t) [25]Insn {
    return [_]Insn{
        // r6 = the third argument's flags. The stack: the tid at -4, the value 1 at -8.
        Insn.ldx(.double_word, .r6, .r1, 16),
        Insn.ldx(.word, .r6, .r6, f.lock_flags),
        Insn.mov(.r1, .r6),
        Insn.alu_and(.r1, FL_SLEEP),
        Insn.jeq(.r1, 0, 18), // → out
        Insn.call(.get_current_pid_tgid),
        Insn.stx(.word, .r10, -4, .r0),
        Insn.mov(.r1, 1),
        Insn.stx(.word, .r10, -8, .r1),
        Insn.alu_and(.r6, FL_OFDLCK),
        Insn.mov(.r2, .r10),
        Insn.add(.r2, -4),
        Insn.jeq(.r6, 0, 7), // → POSIX
    } ++ mapLoad(.r1, hints) ++ [_]Insn{
        // The value, at -8.
        Insn.mov(.r3, .r10),
        Insn.add(.r3, -8),
        Insn.mov(.r4, 0),
        Insn.call(.map_update_elem),
        Insn.ja(3), // → out
        // POSIX:
    } ++ mapLoad(.r1, hints) ++ [_]Insn{
        Insn.call(.map_delete_elem),
        // out:
        Insn.mov(.r0, 0),
        Insn.exit(),
    };
}

/// Where the restart program's callback starts: it does nothing, being
/// scheduled is the point.
const RESTART_CALLBACK = 28;

/// `restart(&{slot, tid})`: 0 = the thread's call restarts.
fn restartProgram(f: Facts, slots: linux.fd_t) [RESTART_CALLBACK + 2]Insn {
    return [_]Insn{
        // r7 = the arguments. The stack: the slot at -4.
        Insn.mov(.r7, .r1),
        Insn.ldx(.word, .r1, .r7, @offsetOf(RestartArgs, "slot")),
        Insn.stx(.word, .r10, -4, .r1),
        Insn.mov(.r2, .r10),
        Insn.add(.r2, -4),
    } ++ mapLoad(.r1, slots) ++ [_]Insn{
        // r6 = the slot's value, or out.
        Insn.call(.map_lookup_elem),
        Insn.mov(.r6, .r0),
        Insn.mov(.r0, 1),
        Insn.jeq(.r6, 0, 16), // → out
        Insn.ldx(.word, .r1, .r7, @offsetOf(RestartArgs, "tid")),
        kfunc(f.task_from_vpid),
        Insn.mov(.r7, .r0),
        Insn.mov(.r0, 1),
        Insn.jeq(.r7, 0, 11), // → out
        Insn.mov(.r1, .r7),
        Insn.mov(.r2, .r6),
    } ++ mapLoad(.r3, slots) ++ [_]Insn{
        // `r4 = &callback`, counted from the next instruction.
        .{ .code = BPF.LD | BPF.DW | BPF.IMM, .dst = @backingInt(Insn.Reg.r4), .src = PSEUDO_FUNC, .off = 0, .imm = RESTART_CALLBACK - 21 },
        .{ .code = 0, .dst = 0, .src = 0, .off = 0, .imm = 0 },
        kfunc(f.schedule_signal),
        Insn.mov(.r6, .r0),
        Insn.mov(.r1, .r7),
        kfunc(f.task_release),
        Insn.mov(.r0, .r6),
        // out:
        Insn.exit(),
        // the callback:
        Insn.mov(.r0, 0),
        Insn.exit(),
    };
}

/// The types the kernel wants declared: the restart slots' value (it finds the
/// `bpf_task_work` in it by name) and the restart program's two functions.
const own = struct {
    const names: []const [:0]const u8 = &.{ "int", "u64", "bpf_task_work", "__opaque", "elem", "tw", "ctx", "restart", "map", "key", "value", "callback" };
    const int = 1;
    const elem = 4;
    const restart = 7;
    const callback = 9;
    const STATIC = 0;
    const GLOBAL = 1;

    fn n(comptime name: []const u8) u32 {
        return btf.nameOff(names, name);
    }

    const blob = btf.build(names, &.{
        n("int"), btf.infoOf(.int, 0), 4, 1 << 24 | 32, // 1: signed, 32 bits
        n("u64"), btf.infoOf(.int, 0), 8, 64, // 2
        n("bpf_task_work"), btf.infoOf(.@"struct", 1), 8, n("__opaque"), 2, 0, // 3
        n("elem"), btf.infoOf(.@"struct", 1), 8, n("tw"), 3, 0, // 4
        0, btf.infoOf(.ptr, 0), 0, // 5: void *
        0, btf.infoOf(.func_proto, 1), int, n("ctx"), 5, // 6
        n("restart"), btf.infoOf(.func, GLOBAL), 6, // 7
        0, btf.infoOf(.func_proto, 3), int, n("map"), 5, n("key"), 5, n("value"), 5, // 8
        n("callback"), btf.infoOf(.func, STATIC), 8, // 9
    });
};

// ---- bpf(2) ----

fn bpf(cmd: Cmd, attr: anytype) usize {
    comptime {
        // Padding is never initialized, and the kernel reads it as a later field.
        const Attr = @TypeOf(attr.*);
        var named: usize = 0;
        for (@typeInfo(Attr).@"struct".field_types) |T| named += @sizeOf(T);
        if (named != @sizeOf(Attr)) @compileError(@typeName(Attr) ++ " has padding");
    }
    return linux.syscall3(.bpf, @backingInt(cmd), @intFromPtr(attr), @sizeOf(@TypeOf(attr.*)));
}

fn opened(cmd: Cmd, attr: anytype, why: *Refusal, refused: []const u8) error{Unavailable}!linux.fd_t {
    const rc = bpf(cmd, attr);
    if (linux.errno(rc) != .SUCCESS) return why.set(refused, linux.errno(rc));
    return @intCast(rc);
}

/// Load a program; one the verifier refuses is loaded again for its reasons.
fn verified(attr: *ProgLoad, why: *Refusal) error{Unavailable}!linux.fd_t {
    const rc = bpf(.prog_load, attr);
    const e = linux.errno(rc);
    if (e == .SUCCESS) return @intCast(rc);
    if (e == .INVAL or e == .ACCES) {
        var text: [8 * 1024]u8 = undefined;
        attr.log_level = 1;
        attr.log_size = text.len;
        attr.log_buf = @intFromPtr(&text);
        text[0] = 0;
        const again = bpf(.prog_load, attr);
        if (linux.errno(again) == .SUCCESS) return @intCast(again);
        log.info("locks: the verifier on {s}: {s}", .{ std.mem.sliceTo(&attr.name, 0), std.mem.sliceTo(&text, 0) });
    }
    return why.set("the kernel refused a lock program", e);
}

/// The kernel's own BTF object of a module, which an attachment names.
fn moduleBtf(name: []const u8, why: *Refusal) error{Unavailable}!linux.fd_t {
    const missing = "the fuse module's type information cannot be opened";
    var id: u32 = 0;
    while (true) {
        var next: GetId = .{ .id = id };
        const e = linux.errno(bpf(.btf_get_next_id, &next));
        if (e != .SUCCESS) return why.set(missing, e);
        id = next.next_id;
        var get: GetId = .{ .id = id };
        const rc = bpf(.btf_get_fd_by_id, &get);
        // It can go away between the two calls.
        if (linux.errno(rc) == .NOENT) continue;
        if (linux.errno(rc) != .SUCCESS) return why.set(missing, linux.errno(rc));
        const fd: linux.fd_t = @intCast(rc);
        var text: [64]u8 = @splat(0);
        var facts: BtfInfo = .{ .name = @intFromPtr(&text), .name_len = text.len };
        var attr: InfoByFd = .{ .fd = fd, .len = @sizeOf(BtfInfo), .info = @intFromPtr(&facts) };
        const told = linux.errno(bpf(.info_by_fd, &attr)) == .SUCCESS;
        if (told and facts.kernel_btf != 0 and std.mem.eql(u8, std.mem.sliceTo(&text, 0), name)) return fd;
        closeFd(fd);
    }
}

fn objName(name: []const u8) [16]u8 {
    var out: [16]u8 = @splat(0);
    @memcpy(out[0..name.len], name);
    return out;
}

fn closeFd(fd: linux.fd_t) void {
    _ = linux.close(fd);
}

/// User space's `st_dev` (12 + 20 split bits) → the kernel's `MKDEV` (20 minor bits).
fn kernelDev(st_dev: u64) u64 {
    const major = (st_dev >> 8 & 0xfff) | (st_dev >> 32 & ~@as(u64, 0xfff));
    const minor = (st_dev & 0xff) | (st_dev >> 12 & 0xfff00);
    return major << 20 | minor;
}

// ---------------------------------------------------------------------------

const testing = std.testing;

test "bpf: the kernel's spelling of a device number" {
    try testing.expectEqual(@as(u64, 0x3f), kernelDev(0x3f));
    try testing.expectEqual(@as(u64, 259 << 20 | 5), kernelDev(259 << 8 | 5));
    // Minor 300 of major 0: anonymous devices past 255.
    try testing.expectEqual(@as(u64, 300), kernelDev(1 << 20 | 44));
}

test "bpf: the running kernel takes the programs, a restarted thread wakes, and the maps answer" {
    if (linux.geteuid() != 0) return testkit.skip(@src(), .no_root, "bpf(2) needs root");
    var why: Refusal = .{};
    var p: Programs = .{};
    p.load(testing.allocator, testing.io, &why) catch |e| {
        std.debug.print("\nthe lock programs: {f}\n", .{why});
        return e;
    };
    defer p.close();
    p.proveRestart(&why) catch |e| {
        std.debug.print("\nthe lock programs: {f}\n", .{why});
        return e;
    };
    const k = p.kernel();
    try testing.expect(!k.vtable.enter(k.ctx, 7)); // no device yet
    p.setDevice(0x3f);
    try testing.expect(k.vtable.enter(k.ctx, 7));
    try testing.expect(!k.vtable.closed(k.ctx, 7));
    k.vtable.leave(k.ctx, 7);
    try testing.expect(!k.vtable.closed(k.ctx, 7));
    try testing.expect(!k.vtable.ofd(k.ctx, @intCast(linux.gettid())));
    try testing.expect(!k.vtable.restart(k.ctx, 0));
}
