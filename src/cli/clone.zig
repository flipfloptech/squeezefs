//! `squeezefs clone <sqmeta uri|mountpoint> /src /dest` (charter §8
//! "instant CoW"; `docs/porting/stats_cli.md` §4.1): works BOTH online on a
//! live mountpoint (via `copy_file_range(2)` → `FUSE_COPY_FILE_RANGE`,
//! metadata-only CoW for packed/striped/kvmap files and fast inline copy,
//! accepting both set-relative `/src` and mountpoint-prefixed
//! `<mountpoint>/src` paths) AND offline on an unmounted `sqmeta://` set
//! under the D0 writer guard (via `KvFs.cloneFile`, supporting empty, inline,
//! packed, striped, and tree-mapped `kvmap` files across single- and multi-MDT
//! sets). Linux only.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const cli = @import("cli.zig");
const args = @import("args.zig");
const target = @import("target.zig");
const offline = @import("offline.zig");
const handler = @import("../fuse/handler.zig");
const json_scan = @import("../core/json_scan.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("cli/clone is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

/// `.stats` read ceiling for reporting online CoW block / byte counts.
const stats_read_bound: usize = 512 << 10;

/// Copy quantum per `copy_file_range(2)` call (1 GiB: exact multiple of every
/// SqueezeFS block size and below Linux's `MAX_RW_COUNT` clamp `0x7ffff000`).
const ONLINE_COPY_CHUNK: usize = 1 << 30;

fn refuse(p: cli.Process, comptime fmt: []const u8, a: anytype) u8 {
    p.stderr.writeAll("squeezefs clone: refused: ") catch {};
    p.stderr.print(fmt, a) catch {};
    p.stderr.writeAll("\n") catch {};
    p.stderr.flush() catch {};
    return cli.exit_failed;
}

/// Strip a leading `<mountpoint>` prefix when the operator passes host paths
/// (e.g. `squeezefs clone /mnt/sqz /mnt/sqz/a.iso /mnt/sqz/a.iso.clone`),
/// leaving set-relative paths (`/a.iso`) unchanged.
pub fn normalizeMountPath(mountpoint: []const u8, path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, mountpoint, "/");
    const mp = if (trimmed.len == 0) "/" else trimmed;
    if (std.mem.eql(u8, path, mp)) return "/";
    if (mp.len > 1 and std.mem.startsWith(u8, path, mp) and path.len > mp.len and path[mp.len] == '/') {
        return path[mp.len..];
    }
    return path;
}

const OnlineStats = struct {
    ops: u64,
    cow_blocks: u64,
    copy_bytes: u64,
};

const StatsProbe = union(enum) {
    /// `.stats` was readable and carries `fuse_copy_file_range_*`.
    supported: OnlineStats,
    /// `.stats` was readable but lacks `fuse_copy_file_range_ops` (older daemon).
    unsupported_daemon,
    /// `.stats` could not be read (e.g. non-root caller; `.stats` is mode 0400).
    unreadable,
};

fn probeOnlineStats(gpa: std.mem.Allocator, io: Io, mp: []const u8) StatsProbe {
    const path = std.fmt.allocPrint(gpa, "{s}/.stats", .{mp}) catch return .unreadable;
    defer gpa.free(path);
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(stats_read_bound)) catch return .unreadable;
    defer gpa.free(text);
    const ops = json_scan.number(text, "fuse_copy_file_range_ops") orelse return .unsupported_daemon;
    return .{ .supported = .{
        .ops = ops,
        .cow_blocks = json_scan.number(text, "fuse_copy_file_range_cow_blocks") orelse 0,
        .copy_bytes = json_scan.number(text, "fuse_copy_file_range_copy_bytes") orelse 0,
    } };
}

fn runOnline(p: cli.Process, mountpoint: []const u8, raw_src: []const u8, raw_dest: []const u8) u8 {
    const trimmed_mp = std.mem.trimEnd(u8, mountpoint, "/");
    const mp = if (trimmed_mp.len == 0) "/" else trimmed_mp;
    const rel_src = normalizeMountPath(mp, raw_src);
    const rel_dest = normalizeMountPath(mp, raw_dest);
    if (std.mem.eql(u8, rel_src, "/")) return refuse(p, "source '{s}' resolves to the filesystem root — name a file", .{raw_src});
    if (std.mem.eql(u8, rel_dest, "/")) return refuse(p, "destination '{s}' resolves to the filesystem root — name a file", .{raw_dest});

    const stats_before = probeOnlineStats(p.gpa, p.io, mp);
    if (stats_before == .unsupported_daemon) {
        return refuse(p, "live mount '{s}' runs an older daemon without online FUSE_COPY_FILE_RANGE CoW support — remount with the current binary, or unmount and pass the sqmeta:// URI", .{mountpoint});
    }

    const mp_z = std.fmt.allocPrintSentinel(p.gpa, "{s}", .{mp}, 0) catch return refuse(p, "out of memory", .{});
    defer p.gpa.free(mp_z);
    var mp_st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, mp_z.ptr, 0, .{ .TYPE = true }, &mp_st)) != .SUCCESS) {
        return refuse(p, "mountpoint '{s}' cannot be stat'd", .{mountpoint});
    }

    const src_host = std.fmt.allocPrintSentinel(p.gpa, "{s}{s}", .{ if (mp.len == 1 and mp[0] == '/') "" else mp, rel_src }, 0) catch return refuse(p, "out of memory", .{});
    defer p.gpa.free(src_host);
    const dest_host = std.fmt.allocPrintSentinel(p.gpa, "{s}{s}", .{ if (mp.len == 1 and mp[0] == '/') "" else mp, rel_dest }, 0) catch return refuse(p, "out of memory", .{});
    defer p.gpa.free(dest_host);

    const src_rc = linux.open(src_host.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true }, 0);
    switch (linux.errno(src_rc)) {
        .SUCCESS => {},
        .NOENT => return refuse(p, "source '{s}' does not exist", .{rel_src}),
        .LOOP => return refuse(p, "source '{s}' is not a regular file", .{rel_src}),
        else => |e| return refuse(p, "source '{s}' cannot be opened ({t})", .{ rel_src, e }),
    }
    const src_fd: linux.fd_t = @intCast(src_rc);
    defer _ = linux.close(src_fd);

    var src_st: linux.Statx = undefined;
    if (linux.errno(linux.statx(src_fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .SIZE = true, .INO = true }, &src_st)) != .SUCCESS) {
        return refuse(p, "source '{s}' cannot be stat'd", .{rel_src});
    }
    if ((src_st.mode & linux.S.IFMT) != linux.S.IFREG) {
        return refuse(p, "source '{s}' is not a regular file", .{rel_src});
    }
    if (src_st.dev_major != mp_st.dev_major or src_st.dev_minor != mp_st.dev_minor) {
        return refuse(p, "source '{s}' does not live on mount '{s}'", .{ rel_src, mountpoint });
    }

    const mode: linux.mode_t = src_st.mode & 0o7777; // POSIX permission + special bits (rwxrwxrwx + suid/sgid/sticky)
    const dst_rc = linux.open(dest_host.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, mode);
    switch (linux.errno(dst_rc)) {
        .SUCCESS => {},
        .EXIST => return refuse(p, "destination '{s}' already exists", .{rel_dest}),
        .NOENT => return refuse(p, "destination '{s}': its parent directory does not exist", .{rel_dest}),
        .PERM, .ACCES => return refuse(p, "destination '{s}': permission denied", .{rel_dest}),
        else => |e| return refuse(p, "destination '{s}' cannot be created ({t})", .{ rel_dest, e }),
    }
    const dst_fd: linux.fd_t = @intCast(dst_rc);
    var committed = false;
    defer {
        _ = linux.close(dst_fd);
        if (!committed) _ = linux.unlink(dest_host.ptr);
    }

    var dst_st: linux.Statx = undefined;
    if (linux.errno(linux.statx(dst_fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &dst_st)) != .SUCCESS) {
        return refuse(p, "destination '{s}' cannot be stat'd", .{rel_dest});
    }
    if (dst_st.dev_major != src_st.dev_major or dst_st.dev_minor != src_st.dev_minor) {
        return refuse(p, "destination '{s}' does not live on mount '{s}'", .{ rel_dest, mountpoint });
    }

    var off_in: i64 = 0;
    var off_out: i64 = 0;
    var copied: u64 = 0;
    while (copied < src_st.size) {
        const chunk: usize = @intCast(@min(src_st.size - copied, @as(u64, ONLINE_COPY_CHUNK)));
        const rc = linux.copy_file_range(src_fd, &off_in, dst_fd, &off_out, chunk, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                copied += rc;
            },
            .INTR => continue,
            else => |e| return refuse(p, "'{s}' → '{s}': copy_file_range failed ({t})", .{ rel_src, rel_dest, e }),
        }
    }
    if (copied < src_st.size) {
        return refuse(p, "'{s}' → '{s}': short copy ({d} of {d} bytes)", .{ rel_src, rel_dest, copied, src_st.size });
    }
    committed = true;

    const stats_after = if (stats_before == .supported) probeOnlineStats(p.gpa, p.io, mp) else .unreadable;
    if (stats_before == .supported and stats_after == .supported) {
        const cow_blocks = stats_after.supported.cow_blocks -| stats_before.supported.cow_blocks;
        const copy_bytes = stats_after.supported.copy_bytes -| stats_before.supported.copy_bytes;
        if (copy_bytes == 0) {
            p.stdout.print("cloned {s} → {s}: {d} block(s) shared, 0 bytes copied (dest ino {d}; online metadata-only CoW, nothing DMA'd)\n", .{ rel_src, rel_dest, cow_blocks, dst_st.ino }) catch {};
        } else {
            p.stdout.print("cloned {s} → {s}: {d} block(s) shared, {d} bytes copied (dest ino {d}; online)\n", .{ rel_src, rel_dest, cow_blocks, copy_bytes, dst_st.ino }) catch {};
        }
    } else {
        p.stdout.print("cloned {s} → {s}: {d} bytes (dest ino {d}; online)\n", .{ rel_src, rel_dest, copied, dst_st.ino }) catch {};
    }
    p.stdout.flush() catch {};
    return cli.exit_ok;
}

const Body = struct {
    p: cli.Process,
    src: []const u8,
    dest: []const u8,

    fn run(ctx: *anyopaque, set: *offline.Set) u8 {
        const self: *Body = @ptrCast(@alignCast(ctx));
        const fs = set.fs.?;
        var trace = handler.op_trace.OpTrace.begin(0, .other);
        defer trace.finish();
        var c = set.ctx(&trace);
        const src = (offline.walk(fs, &c, self.src) catch |e| return refuse(self.p, "source '{s}' cannot be resolved ({t})", .{ self.src, e })) orelse return refuse(self.p, "source '{s}' cannot be resolved — a component is missing", .{self.src});
        const src_ino = src.ino orelse return refuse(self.p, "source '{s}' does not exist", .{self.src});
        if (src_ino == 1) return refuse(self.p, "source '{s}' resolves to the filesystem root — name a file", .{self.src});
        const dest = (offline.walk(fs, &c, self.dest) catch |e| return refuse(self.p, "destination '{s}' cannot be resolved ({t})", .{ self.dest, e })) orelse return refuse(self.p, "destination '{s}': its parent directory does not exist", .{self.dest});
        if (dest.ino != null) return refuse(self.p, "destination '{s}' already exists", .{self.dest});
        const out = fs.cloneFile(&c, src_ino, dest.parent, dest.leaf) catch |e| return switch (e) {
            error.NotAFile => refuse(self.p, "source '{s}' is not a regular file", .{self.src}),
            error.StagedSource => refuse(self.p, "source '{s}' is a STAGED file — its acked payload lives in the mount's isolated staging; cloning it would mint a zero-filled clone. Mount and `fsync`/unmount to promote it first", .{self.src}),
            else => refuse(self.p, "'{s}' → '{s}': {t}", .{ self.src, self.dest, e }),
        };
        self.p.stdout.print("cloned {s} → {s}: {d} block(s) shared, {d} bytes copied (dest ino {d}; metadata-only CoW, nothing DMA'd)\n", .{ self.src, self.dest, out.blocks_shared, out.inline_bytes, out.dest_ino }) catch {};
        self.p.stdout.flush() catch {};
        return cli.exit_ok;
    }
};

pub fn run(p: cli.Process, c: args.Clone) u8 {
    var resolved = target.resolve(p.gpa, p.io, c.target) catch |e| {
        target.writeRefusal(p.stderr, "clone", c.target, e) catch {};
        return cli.exit_failed;
    };
    defer resolved.deinit(p.gpa);
    if (resolved.via_mount) return runOnline(p, c.target, c.src, c.dest);
    var body: Body = .{ .p = p, .src = c.src, .dest = c.dest };
    return offline.withSet(p, resolved.meta_uri, .{ .with_plane = true, .verb = "clone" }, .{ .ctx = &body, .run = Body.run });
}

const testing = std.testing;

test "normalizeMountPath accepts both set-relative and mountpoint-prefixed paths without mis-stripping sibling prefixes" {
    try testing.expectEqualStrings("/a.iso", normalizeMountPath("/mnt/sqz", "/mnt/sqz/a.iso"));
    try testing.expectEqualStrings("/sub/a.iso", normalizeMountPath("/mnt/sqz/", "/mnt/sqz/sub/a.iso"));
    try testing.expectEqualStrings("/a.iso", normalizeMountPath("/mnt/sqz", "/a.iso"));
    try testing.expectEqualStrings("/", normalizeMountPath("/mnt/sqz", "/mnt/sqz"));
    try testing.expectEqualStrings("/mnt/sqz2/a.iso", normalizeMountPath("/mnt/sqz", "/mnt/sqz2/a.iso"));
    try testing.expectEqualStrings("/a.iso", normalizeMountPath("/", "/a.iso"));
}
