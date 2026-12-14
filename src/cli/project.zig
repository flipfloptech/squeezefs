//! `squeezefs project {set, clear, check, get}` — Lustre `lfs project` analog
//! over stock Linux `FS_IOC_FSGETXATTR` / `FS_IOC_FSSETXATTR` (`inode_flags.zig`).
//!
//! - `set [-r] -p <projid|name> <path>`: sets `fsx_projid = <projid>` on
//!   regular files and directories, and sets `FS_XFLAG_PROJINHERIT` on
//!   directories (recursively with `-r`; never follows symlinks).
//! - `clear [-r] <path>`: clears `fsx_projid = 0` and clears
//!   `FS_XFLAG_PROJINHERIT` on directories.
//! - `check [-r] -p <projid|name> [--json] <path>`: verifies every regular
//!   file and directory matches `<projid>` and every directory carries
//!   `FS_XFLAG_PROJINHERIT`; exits 1 on mismatch, 0 when clean.
//! - `get [--json] <path>`: reports `<path>`'s `projid` and `projinherit`.
//! Linux only.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli.zig");
const args = @import("args.zig");
const quota_cli = @import("quota.zig");
const derive = @import("../core/derive.zig");
const inode_flags = @import("../fuse/handler/inode_flags.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("cli/project is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

/// Read buffer for `getdents64` during recursive directory walks (16 KiB:
/// fits ~400 directory entries per syscall without heap churn).
const GETDENTS_BUF_BYTES: usize = 16 * derive.KiB;

fn fail(p: cli.Process, verb: []const u8, comptime fmt: []const u8, a: anytype) u8 {
    p.stderr.print("squeezefs {s}: ", .{verb}) catch {};
    p.stderr.print(fmt, a) catch {};
    p.stderr.writeAll("\n") catch {};
    p.stderr.flush() catch {};
    return cli.exit_failed;
}

fn writeJsonEscaped(w: *Io.Writer, s: []const u8) Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        else => if (c < 0x20) try w.print("\\u{x:0>4}", .{c}) else try w.writeByte(c), // RFC 8259 §7 control char ceiling
    };
    try w.writeByte('"');
}

const Attrs = struct {
    is_dir: bool,
    is_reg: bool,
    projid: u32,
    inherit: bool,
    raw: inode_flags.Fsxattr,
};

fn openNoFollow(path: []const u8) !linux.fd_t {
    var zbuf: [linux.PATH_MAX:0]u8 = undefined;
    const zp = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return error.NameTooLong;
    const rc = linux.open(zp, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    const e = linux.errno(rc);
    if (e != .SUCCESS) return errnoToErr(e);
    return @intCast(rc);
}

fn errnoToErr(e: linux.E) error{ AccessDenied, NotFound, NotSupported, QuotaExceeded, CrossDevice, NotDir, IsDir, SymlinkLoop, NameTooLong, Io } {
    return switch (e) {
        .ACCES, .PERM => error.AccessDenied,
        .NOENT => error.NotFound,
        .OPNOTSUPP, .NOTTY, .INVAL => error.NotSupported,
        .DQUOT => error.QuotaExceeded,
        .XDEV => error.CrossDevice,
        .NOTDIR => error.NotDir,
        .ISDIR => error.IsDir,
        .LOOP => error.SymlinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        else => error.Io,
    };
}

fn readAttrsFd(fd: linux.fd_t) !Attrs {
    var st: linux.Statx = undefined;
    const empty_z: [*:0]const u8 = "";
    const src = linux.statx(fd, empty_z, linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st);
    const se = linux.errno(src);
    if (se != .SUCCESS) return errnoToErr(se);
    const is_dir = linux.S.ISDIR(st.mode);
    const is_reg = linux.S.ISREG(st.mode);
    if (!is_dir and !is_reg) {
        return .{ .is_dir = false, .is_reg = false, .projid = 0, .inherit = false, .raw = inode_flags.Fsxattr.zero };
    }
    var xattr = inode_flags.Fsxattr.zero;
    const irc = linux.ioctl(fd, inode_flags.FS_IOC_FSGETXATTR, @intFromPtr(&xattr));
    const ie = linux.errno(irc);
    if (ie != .SUCCESS) return errnoToErr(ie);
    return .{
        .is_dir = is_dir,
        .is_reg = is_reg,
        .projid = xattr.fsx_projid,
        .inherit = (xattr.fsx_xflags & inode_flags.FS_XFLAG_PROJINHERIT) != 0,
        .raw = xattr,
    };
}

fn writeAttrsFd(fd: linux.fd_t, xattr: *const inode_flags.Fsxattr) !void {
    const irc = linux.ioctl(fd, inode_flags.FS_IOC_FSSETXATTR, @intFromPtr(xattr));
    const ie = linux.errno(irc);
    if (ie != .SUCCESS) return errnoToErr(ie);
}

fn collectChildren(gpa: Allocator, dir_fd: linux.fd_t, dir_path: []const u8, queue: *std.ArrayList([]u8)) !void {
    var buf: [GETDENTS_BUF_BYTES]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const rc = linux.getdents64(dir_fd, &buf, buf.len);
        const e = linux.errno(rc);
        if (e != .SUCCESS) return errnoToErr(e);
        if (rc == 0) break;
        var off: usize = 0;
        while (off < rc) {
            const ent: *const linux.dirent64 = @ptrCast(@alignCast(&buf[off]));
            const reclen: usize = ent.reclen;
            if (reclen == 0) break;
            off += reclen;
            const name_ptr: [*:0]const u8 = @ptrCast(&ent.name);
            const name = std.mem.span(name_ptr);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            // Skip symlinks explicitly before opening (never follow symlinks).
            if (ent.type == linux.DT.LNK) continue;
            const sep: []const u8 = if (dir_path.len > 0 and dir_path[dir_path.len - 1] == '/') "" else "/";
            const child = try std.fmt.allocPrint(gpa, "{s}{s}{s}", .{ dir_path, sep, name });
            try queue.append(gpa, child);
        }
    }
}

pub fn run(p: cli.Process, cmd: args.Project) u8 {
    return switch (cmd) {
        .get => |a| runGet(p, a.path, a.json),
        .set => |a| runSetOrClear(p, a.path, a.proj_word, a.recursive, false),
        .clear => |a| runSetOrClear(p, a.path, null, a.recursive, true),
        .check => |a| runCheck(p, a.path, a.proj_word, a.recursive, a.json),
    };
}

fn runGet(p: cli.Process, path: []const u8, json: bool) u8 {
    const fd = openNoFollow(path) catch |e| return fail(p, "project get", "cannot open {s} ({s})", .{ path, @errorName(e) });
    defer _ = linux.close(fd);
    const a = readAttrsFd(fd) catch |e| return fail(p, "project get", "FSGETXATTR failed on {s} ({s})", .{ path, @errorName(e) });
    if (!a.is_dir and !a.is_reg) {
        return fail(p, "project get", "{s}: project attributes apply only to regular files and directories", .{path});
    }
    if (json) {
        p.stdout.writeAll("{\"path\":") catch return cli.exit_failed;
        writeJsonEscaped(p.stdout, path) catch return cli.exit_failed;
        p.stdout.print(",\"projid\":{d},\"projinherit\":{},\"is_dir\":{}}}\n", .{ a.projid, a.inherit, a.is_dir }) catch return cli.exit_failed;
    } else {
        p.stdout.print("{d:>10} {s} {s}\n", .{ a.projid, if (a.inherit) "P" else "-", path }) catch return cli.exit_failed;
    }
    p.stdout.flush() catch return cli.exit_failed;
    return cli.exit_ok;
}

fn runSetOrClear(p: cli.Process, root_path: []const u8, proj_word: ?[]const u8, recursive: bool, is_clear: bool) u8 {
    const verb = if (is_clear) "project clear" else "project set";
    const projid: u32 = if (is_clear) 0 else (quota_cli.resolveId(p.gpa, p.io, .project, proj_word.?) orelse {
        return fail(p, verb, "cannot resolve project '{s}' to a numeric id", .{proj_word.?});
    });

    var queue: std.ArrayList([]u8) = .empty;
    defer {
        for (queue.items) |s| p.gpa.free(s);
        queue.deinit(p.gpa);
    }
    queue.append(p.gpa, p.gpa.dupe(u8, root_path) catch return cli.exit_failed) catch return cli.exit_failed;

    var updated: u64 = 0;
    var idx: usize = 0;
    while (idx < queue.items.len) : (idx += 1) {
        const cur = queue.items[idx];
        const fd = openNoFollow(cur) catch |e| {
            // Symlinks encountered during recursive walk (O_NOFOLLOW -> ELOOP) are skipped cleanly.
            if (e == error.SymlinkLoop and idx > 0) continue;
            return fail(p, verb, "cannot open {s} ({s})", .{ cur, @errorName(e) });
        };
        defer _ = linux.close(fd);
        const a = readAttrsFd(fd) catch |e| return fail(p, verb, "FSGETXATTR failed on {s} ({s})", .{ cur, @errorName(e) });
        if (!a.is_dir and !a.is_reg) {
            if (idx == 0) return fail(p, verb, "{s}: project attributes apply only to regular files and directories", .{cur});
            continue;
        }
        var next = a.raw;
        next.fsx_projid = projid;
        if (a.is_dir) {
            if (is_clear) {
                next.fsx_xflags &= ~inode_flags.FS_XFLAG_PROJINHERIT;
            } else {
                next.fsx_xflags |= inode_flags.FS_XFLAG_PROJINHERIT;
            }
        }
        if (next.fsx_projid != a.raw.fsx_projid or next.fsx_xflags != a.raw.fsx_xflags) {
            writeAttrsFd(fd, &next) catch |e| {
                if (e == error.QuotaExceeded) return fail(p, verb, "{s}: project {d} quota exceeded (EDQUOT)", .{ cur, projid });
                return fail(p, verb, "FSSETXATTR failed on {s} ({s})", .{ cur, @errorName(e) });
            };
            updated += 1;
        }
        if (recursive and a.is_dir) {
            collectChildren(p.gpa, fd, cur, &queue) catch |e| return fail(p, verb, "cannot read directory {s} ({s})", .{ cur, @errorName(e) });
        }
    }

    if (is_clear) {
        p.stdout.print("project cleared on {d} object(s) under {s}\n", .{ updated, root_path }) catch return cli.exit_failed;
    } else {
        p.stdout.print("project {d} set on {d} object(s) under {s}\n", .{ projid, updated, root_path }) catch return cli.exit_failed;
    }
    p.stdout.flush() catch return cli.exit_failed;
    return cli.exit_ok;
}

fn runCheck(p: cli.Process, root_path: []const u8, proj_word: []const u8, recursive: bool, json: bool) u8 {
    const expected = quota_cli.resolveId(p.gpa, p.io, .project, proj_word) orelse {
        return fail(p, "project check", "cannot resolve project '{s}' to a numeric id", .{proj_word});
    };

    const Mismatch = struct {
        path: []u8,
        actual_projid: u32,
        actual_inherit: bool,
        is_dir: bool,
    };

    var queue: std.ArrayList([]u8) = .empty;
    defer {
        for (queue.items) |s| p.gpa.free(s);
        queue.deinit(p.gpa);
    }
    var mismatches: std.ArrayList(Mismatch) = .empty;
    defer {
        for (mismatches.items) |m| p.gpa.free(m.path);
        mismatches.deinit(p.gpa);
    }
    queue.append(p.gpa, p.gpa.dupe(u8, root_path) catch return cli.exit_failed) catch return cli.exit_failed;

    var checked: u64 = 0;
    var idx: usize = 0;
    while (idx < queue.items.len) : (idx += 1) {
        const cur = queue.items[idx];
        const fd = openNoFollow(cur) catch |e| {
            if (e == error.SymlinkLoop and idx > 0) continue;
            return fail(p, "project check", "cannot open {s} ({s})", .{ cur, @errorName(e) });
        };
        defer _ = linux.close(fd);
        const a = readAttrsFd(fd) catch |e| return fail(p, "project check", "FSGETXATTR failed on {s} ({s})", .{ cur, @errorName(e) });
        if (!a.is_dir and !a.is_reg) {
            if (idx == 0) return fail(p, "project check", "{s}: project attributes apply only to regular files and directories", .{cur});
            continue;
        }
        checked += 1;
        const need_inherit = a.is_dir and expected != 0;
        const ok = (a.projid == expected) and (!need_inherit or a.inherit);
        if (!ok) {
            mismatches.append(p.gpa, .{
                .path = p.gpa.dupe(u8, cur) catch return cli.exit_failed,
                .actual_projid = a.projid,
                .actual_inherit = a.inherit,
                .is_dir = a.is_dir,
            }) catch return cli.exit_failed;
        }
        if (recursive and a.is_dir) {
            collectChildren(p.gpa, fd, cur, &queue) catch |e| return fail(p, "project check", "cannot read directory {s} ({s})", .{ cur, @errorName(e) });
        }
    }

    if (json) {
        p.stdout.print("{{\"expected_projid\":{d},\"checked\":{d},\"mismatches\":[", .{ expected, checked }) catch return cli.exit_failed;
        for (mismatches.items, 0..) |m, i| {
            if (i != 0) p.stdout.writeByte(',') catch return cli.exit_failed;
            p.stdout.writeAll("{\"path\":") catch return cli.exit_failed;
            writeJsonEscaped(p.stdout, m.path) catch return cli.exit_failed;
            p.stdout.print(",\"projid\":{d},\"projinherit\":{},\"is_dir\":{}}}", .{ m.actual_projid, m.actual_inherit, m.is_dir }) catch return cli.exit_failed;
        }
        p.stdout.writeAll("]}\n") catch return cli.exit_failed;
    } else if (mismatches.items.len == 0) {
        p.stdout.print("project check clean: {d} object(s) match project {d}\n", .{ checked, expected }) catch return cli.exit_failed;
    } else {
        for (mismatches.items) |m| {
            p.stdout.print("MISMATCH {s}: projid={d} inherit={} (expected projid={d}{s})\n", .{
                m.path,
                m.actual_projid,
                m.actual_inherit,
                expected,
                if (m.is_dir and expected != 0) " inherit=true" else "",
            }) catch return cli.exit_failed;
        }
    }
    p.stdout.flush() catch return cli.exit_failed;
    return if (mismatches.items.len == 0) cli.exit_ok else cli.exit_failed;
}

const testing = std.testing;

test "project JSON path escaper escapes quotes, backslashes, and control characters" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJsonEscaped(&out.writer, "/mnt/a\"b\\c\nd");
    try testing.expectEqualStrings("\"/mnt/a\\\"b\\\\c\\nd\"", out.written());
}
