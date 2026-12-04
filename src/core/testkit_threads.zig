//! A live daemon's threads for a failing row's record (Linux, test rigs):
//! every thread's name, state, wait channel and kernel stack off
//! `/proc/<pid>/task`, the daemon's log tail, then every thread's USER
//! stack — a SIGQUIT per thread, one at a time, answered by the daemon's
//! handler into its log (kernel stacks of a wedge are generic futex waits;
//! the user frames name the step). The smoke's matrix-wedge capture
//! (`rung-10-matrixwedge.md`), shared with the nvmet fidelity rows since
//! 2026-12-04 (F14: a cadence pass stuck in its release attempt).

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;

/// A daemon whose teardown outlived the umount verb's wait: every thread's
/// name, state, wait channel and kernel stack, the log's tail (the last
/// teardown step it logged), then every thread's USER stack — a SIGQUIT per
/// thread, one at a time, answered by the daemon's handler into its log
/// (kernel stacks of a wedge are generic futex waits; the user frames name
/// the step) — `deinit` kills it and deletes the log next.
pub fn printWedge(io: Io, name: []const u8, pid: linux.pid_t, log_path: []const u8, gpa: std.mem.Allocator) void {
    std.debug.print("\n--- daemon {s} (pid {d}) still alive: its threads ---\n", .{ name, pid });
    var pb: [64]u8 = undefined;
    var dir = Io.Dir.cwd().openDir(io, std.fmt.bufPrint(&pb, "/proc/{d}/task", .{pid}) catch return, .{ .iterate = true }) catch return;
    defer dir.close(io);
    var tids: std.ArrayList(linux.pid_t) = .empty;
    defer tids.deinit(gpa);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        var comm: [64]u8 = undefined;
        var wchan: [128]u8 = undefined;
        var status: [2048]u8 = undefined;
        var stack: [4096]u8 = undefined;
        const c = dir.readFile(io, std.fmt.bufPrint(&pb, "{s}/comm", .{entry.name}) catch continue, &comm) catch "";
        const w = dir.readFile(io, std.fmt.bufPrint(&pb, "{s}/wchan", .{entry.name}) catch continue, &wchan) catch "";
        const st = dir.readFile(io, std.fmt.bufPrint(&pb, "{s}/status", .{entry.name}) catch continue, &status) catch "";
        const k = dir.readFile(io, std.fmt.bufPrint(&pb, "{s}/stack", .{entry.name}) catch continue, &stack) catch "";
        const state_at = std.mem.indexOf(u8, st, "State:\t") orelse st.len;
        const state = std.mem.sliceTo(st[@min(state_at + 7, st.len)..], '\n');
        std.debug.print("tid {s} {s} [{s}] wchan {s}\n{s}", .{ entry.name, std.mem.trimEnd(u8, c, "\n"), state, w, k });
        // An io_uring kernel worker (`iou-wrk-<tid>`) has no user context
        // to unwind: a signal to it runs no handler.
        if (std.mem.startsWith(u8, c, "iou-wrk-")) continue;
        if (std.fmt.parseUnsigned(linux.pid_t, entry.name, 10) catch null) |tid| tids.append(gpa, tid) catch {};
    }
    const before = Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(16 << 20)) catch null;
    defer if (before) |t| gpa.free(t);
    const text = before orelse "";
    const tail_bytes: usize = 6 << 10;
    std.debug.print("--- daemon {s}'s log's last {d} B ---\n{s}\n--- end of daemon {s}'s log ---\n", .{ name, @min(text.len, tail_bytes), text[text.len - @min(text.len, tail_bytes) ..], name });
    // One thread at a time: the handler's unwinder is not signal-safe
    // against a thread it interrupts mid-print, so each gets its own window
    // — the next signal goes once the log has grown past the dump's header
    // line and stayed still (the first dump loads the debug info after its
    // header and takes longest), 2 s at most.
    const header_bytes: u64 = 64;
    for (tids.items) |tid| {
        const start = logSize(io, log_path);
        if (linux.errno(linux.tgkill(pid, tid, .QUIT)) != .SUCCESS) continue;
        var last = start;
        var waited_ms: u32 = 0;
        while (waited_ms < 2000) : (waited_ms += 50) {
            sleepMs(50);
            const now = logSize(io, log_path);
            if (now == last and now > start + header_bytes) break;
            last = now;
        }
    }
    const after = Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(16 << 20)) catch return;
    defer gpa.free(after);
    if (after.len > text.len) std.debug.print("--- daemon {s}'s user stacks ({d} thread(s) signalled) ---\n{s}\n--- end of daemon {s}'s user stacks ---\n", .{ name, tids.items.len, after[text.len..], name });
}

fn logSize(io: Io, log_path: []const u8) u64 {
    const st = Io.Dir.cwd().statFile(io, log_path, .{}) catch return 0;
    return st.size;
}

fn sleepMs(ms: u64) void {
    const ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&ts, null);
}
