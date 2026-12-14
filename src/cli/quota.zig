//! `squeezefs quota {status, enable, disable, config, set, delete, get, list,
//! report, recount}` (charter §8; Phase 4).
//!
//! Target resolution:
//! - Mountpoint (`/mnt/...`): ONLINE over the daemon's admin lane
//!   (`admin_lane.zig` -> `admin_quota = 0x0708`); joiners transparently proxy
//!   to Volume 0's manager so any mounted node serves every verb.
//! - `sqmeta://...`: OFFLINE directly against Volume 0's `TREE_CONTROL`.
//!   Read-only verbs (`status`, `get`, `list`, `report`) open read-only (never
//!   blocked by a live mount); mutating verbs (`enable`, `disable`, `config`,
//!   `set`, `delete`, `recount`) open through `offline.withSet` (D0 writer
//!   guard — refuses while live-mounted).
//!
//! Portable formatting, filtering, and `/etc/{passwd,group,projid}` line
//! parsers compile and test on every host; the Linux execution arms are gated.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const cli = @import("cli.zig");
const args = @import("args.zig");
const derive = @import("../core/derive.zig");
const errors = @import("../core/errors.zig");
const quota_types = @import("../meta/quota/types.zig");
const quota_frames = @import("../meta/quota/frames.zig");

const is_linux = builtin.os.tag == .linux;

/// Unified presentation row shared by online `admin_quota` replies and offline
/// `TREE_CONTROL` scans.
pub const Row = struct {
    qtype: quota_types.QuotaType,
    id: u32,
    has_limit: bool,
    bytes_used: u64,
    inodes_used: u64,
    limits: quota_types.QuotaLimits,

    pub fn fromWire(w: quota_frames.AdminQuotaRowWire) Row {
        return .{
            .qtype = quota_types.QuotaType.fromU8(w.qtype) orelse .user,
            .id = w.id,
            .has_limit = w.has_limit != 0,
            .bytes_used = w.bytes_used,
            .inodes_used = w.inodes_used,
            .limits = .{
                .bytes_soft = w.bytes_soft,
                .bytes_hard = w.bytes_hard,
                .inodes_soft = w.inodes_soft,
                .inodes_hard = w.inodes_hard,
            },
        };
    }

    pub fn overSoftBytes(self: Row) bool {
        return self.has_limit and self.limits.overSoftBytes(self.bytes_used);
    }

    pub fn overHardBytes(self: Row) bool {
        return self.has_limit and self.limits.overHardBytes(self.bytes_used);
    }

    pub fn overSoftInodes(self: Row) bool {
        return self.has_limit and self.limits.overSoftInodes(self.inodes_used);
    }

    pub fn overHardInodes(self: Row) bool {
        return self.has_limit and self.limits.overHardInodes(self.inodes_used);
    }

    pub fn overSoft(self: Row) bool {
        return self.overSoftBytes() or self.overSoftInodes();
    }

    pub fn overHard(self: Row) bool {
        return self.overHardBytes() or self.overHardInodes();
    }

    pub fn lessThan(_: void, a: Row, b: Row) bool {
        const ka: quota_types.QuotaKey = .{ .qtype = a.qtype, .id = a.id };
        const kb: quota_types.QuotaKey = .{ .qtype = b.qtype, .id = b.id };
        return quota_types.QuotaKey.lessThan({}, ka, kb);
    }
};

pub const ReportFilter = struct {
    filter_type: ?quota_types.QuotaType = null,
    over_soft: bool = false,
    over_hard: bool = false,
    over_only: bool = false,
    limits_only: bool = false,

    pub fn matches(self: ReportFilter, r: Row) bool {
        if (self.filter_type) |ft| if (r.qtype != ft) return false;
        if (self.limits_only and !r.has_limit) return false;
        if (self.over_soft and self.over_hard) {
            if (!r.overSoft() and !r.overHard()) return false;
        } else if (self.over_soft) {
            if (!r.overSoft()) return false;
        } else if (self.over_hard) {
            if (!r.overHard()) return false;
        } else if (self.over_only) {
            if (!r.overSoft() and !r.overHard()) return false;
        }
        return true;
    }
};

/// Render a byte count as a compact binary human string (`0 B`, `4.0 KiB`,
/// `12.0 MiB`, etc.) into `buf`.
pub fn formatHumanBytes(buf: []u8, bytes: u64) []const u8 {
    if (bytes == 0) return "0 B";
    const units = [_]struct { div: u64, name: []const u8 }{
        .{ .div = derive.TiB, .name = "TiB" },
        .{ .div = derive.GiB, .name = "GiB" },
        .{ .div = derive.MiB, .name = "MiB" },
        .{ .div = derive.KiB, .name = "KiB" },
    };
    for (units) |u| {
        if (bytes >= u.div) {
            const whole = bytes / u.div;
            const rem = bytes % u.div;
            if (rem == 0) return std.fmt.bufPrint(buf, "{d} {s}", .{ whole, u.name }) catch "?";
            // Tenth-of-unit display (decimal digit 0..9).
            const tenths = (rem * 10) / u.div;
            return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ whole, tenths, u.name }) catch "?";
        }
    }
    return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "?";
}

/// Format a limit column (`-` when 0 / unlimited).
pub fn formatLimitBytes(buf: []u8, v: u64, has_limit: bool) []const u8 {
    if (!has_limit or v == 0) return "-";
    return formatHumanBytes(buf, v);
}

pub fn formatLimitCount(buf: []u8, v: u64, has_limit: bool) []const u8 {
    if (!has_limit or v == 0) return "-";
    return std.fmt.bufPrint(buf, "{d}", .{v}) catch "?";
}

pub fn writeStatus(w: *Io.Writer, cfg: quota_types.QuotaConfig, json: bool) Io.Writer.Error!void {
    const en_u = cfg.isEnforced(.user);
    const en_g = cfg.isEnforced(.group);
    const en_p = cfg.isEnforced(.project);
    if (json) {
        try w.print(
            "{{\"enforced_mask\":{d},\"user\":{},\"group\":{},\"project\":{},\"statfs_project\":{},\"config_gen\":{d},\"grant_unit_bytes\":{d},\"grant_unit_inodes\":{d},\"sync_interval_ms\":{d}}}\n",
            .{ cfg.enforced_mask, en_u, en_g, en_p, cfg.statfs_project, cfg.config_gen, cfg.grant_unit_bytes, cfg.grant_unit_inodes, cfg.sync_interval_ms },
        );
        return;
    }
    var gbuf: [32]u8 = undefined;
    try w.print(
        "enforcement:      user={s}  group={s}  project={s}\n" ++
            "statfs_project:   {s}\n" ++
            "config_gen:       {d}\n" ++
            "grant_unit_bytes: {s} ({d})\n" ++
            "grant_unit_inodes:{d}\n" ++
            "sync_interval_ms: {d}\n",
        .{
            if (en_u) "on" else "off",
            if (en_g) "on" else "off",
            if (en_p) "on" else "off",
            if (cfg.statfs_project) "on" else "off",
            cfg.config_gen,
            formatHumanBytes(&gbuf, cfg.grant_unit_bytes),
            cfg.grant_unit_bytes,
            cfg.grant_unit_inodes,
            cfg.sync_interval_ms,
        },
    );
}

pub fn writeRowJson(w: *Io.Writer, r: Row) Io.Writer.Error!void {
    try w.print(
        "{{\"type\":\"{s}\",\"id\":{d},\"has_limit\":{},\"bytes_used\":{d},\"bytes_soft\":{d},\"bytes_hard\":{d},\"inodes_used\":{d},\"inodes_soft\":{d},\"inodes_hard\":{d},\"over_soft_bytes\":{},\"over_hard_bytes\":{},\"over_soft_inodes\":{},\"over_hard_inodes\":{}}}",
        .{
            r.qtype.name(),
            r.id,
            r.has_limit,
            r.bytes_used,
            r.limits.bytes_soft,
            r.limits.bytes_hard,
            r.inodes_used,
            r.limits.inodes_soft,
            r.limits.inodes_hard,
            r.overSoftBytes(),
            r.overHardBytes(),
            r.overSoftInodes(),
            r.overHardInodes(),
        },
    );
}

fn writeStatusFlagWord(r: Row) []const u8 {
    if (r.overHard()) return "OVER_HARD";
    if (r.overSoft()) return "OVER_SOFT";
    if (r.has_limit) return "ok";
    return "usage-only";
}

pub fn writeTableHeader(w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("TYPE      ID          BYTES_USED   BYTES_SOFT   BYTES_HARD   INODES_USED  INODES_SOFT  INODES_HARD  STATUS\n");
}

pub fn writeRowText(w: *Io.Writer, r: Row) Io.Writer.Error!void {
    var b_used: [32]u8 = undefined;
    var b_soft: [32]u8 = undefined;
    var b_hard: [32]u8 = undefined;
    var i_soft: [32]u8 = undefined;
    var i_hard: [32]u8 = undefined;
    try w.print(
        "{s:<8}  {d:<10}  {s:<11}  {s:<11}  {s:<11}  {d:<11}  {s:<11}  {s:<11}  {s}\n",
        .{
            r.qtype.name(),
            r.id,
            formatHumanBytes(&b_used, r.bytes_used),
            formatLimitBytes(&b_soft, r.limits.bytes_soft, r.has_limit),
            formatLimitBytes(&b_hard, r.limits.bytes_hard, r.has_limit),
            r.inodes_used,
            formatLimitCount(&i_soft, r.limits.inodes_soft, r.has_limit),
            formatLimitCount(&i_hard, r.limits.inodes_hard, r.has_limit),
            writeStatusFlagWord(r),
        },
    );
}

/// Parse one colon-delimited `/etc/passwd` or `/etc/group` text for `name`,
/// returning field 2 (numeric uid/gid). Pure/portable.
pub fn lookupColonId(contents: []const u8, name: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        const fname = fields.next() orelse continue;
        if (!std.mem.eql(u8, fname, name)) continue;
        _ = fields.next() orelse continue; // passwd/placeholder
        const id_str = fields.next() orelse continue;
        return std.fmt.parseInt(u32, id_str, 10) catch continue; // decimal radix
    }
    return null;
}

/// Parse `/etc/projid` (`name:projid`) for `name`. Pure/portable.
pub fn lookupProjidName(contents: []const u8, name: []const u8) ?u32 {
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, ':');
        const fname = fields.next() orelse continue;
        if (!std.mem.eql(u8, fname, name)) continue;
        const id_str = fields.next() orelse continue;
        return std.fmt.parseInt(u32, std.mem.trim(u8, id_str, " \t"), 10) catch continue; // decimal radix
    }
    return null;
}

/// Resolve a subject identifier (`uid|username`, `gid|groupname`, or
/// `projid|projname`). Numeric `u32` parses directly without touching `/etc`.
pub fn resolveId(gpa: Allocator, io: Io, qtype: quota_types.QuotaType, word: []const u8) ?u32 {
    if (std.fmt.parseInt(u32, word, 10)) |n| return n else |_| {}
    const path: []const u8 = switch (qtype) {
        .user => "/etc/passwd",
        .group => "/etc/group",
        .project => "/etc/projid",
    };
    // /etc/{passwd,group,projid} cap: 4 MiB is ample for any system file.
    const cap: usize = 4 * derive.MiB;
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(cap)) catch return null;
    defer gpa.free(text);
    return switch (qtype) {
        .user, .group => lookupColonId(text, word),
        .project => lookupProjidName(text, word),
    };
}

pub fn run(p: cli.Process, q: args.Quota) u8 {
    if (!is_linux) {
        p.stderr.writeAll("squeezefs quota: Linux only (charter §1.2)\n") catch {};
        return cli.exit_failed;
    }
    return linux_arm.run(p, q);
}

/// Re-export the offline recount helper for tests & fsck reuse on Linux.
pub const RecountSummary = struct {
    inodes_scanned: u64 = 0,
    rows_written: u64 = 0,
    rows_pruned: u64 = 0,
};

pub const linux_arm = if (is_linux) struct {
    const admin_lane = @import("admin_lane.zig");
    const offline = @import("offline.zig");
    const uri = @import("uri.zig");
    const exec = @import("../exec/exec.zig");
    const mem_budget = @import("../mem/budget.zig");
    const uring_fs = @import("../io/uring_fs.zig");
    const meta_set = @import("../meta/meta_set.zig");
    const node_cache = @import("../meta/node_cache.zig");
    const key = @import("../meta/key.zig");
    const record = @import("../meta/record.zig");
    const tree = @import("../meta/tree.zig");
    const cr = @import("../meta/sym/control_records.zig");
    const set_config = @import("../data/set_config.zig");
    const layout = @import("../data/layout.zig");
    const jobs = @import("../ops/jobs.zig");

    /// Page size for offline `TREE_CONTROL` and `TREE_INODES` range scans
    /// (matches `ops/fsck.SCAN_PAGE`).
    const SCAN_PAGE: usize = 512; // matches ops/fsck.SCAN_PAGE (one 32 KiB scan page)
    const CTRL_MAX: usize = 65536; // bounded TREE_CONTROL quota scan ceiling
    const WAIT_POLL_NS: u64 = 50 * std.time.ns_per_ms; // online job status poll cadence

    fn fail(p: cli.Process, verb: []const u8, comptime fmt: []const u8, a: anytype) u8 {
        p.stderr.print("squeezefs {s}: ", .{verb}) catch {};
        p.stderr.print(fmt, a) catch {};
        p.stderr.writeAll("\n") catch {};
        p.stderr.flush() catch {};
        return cli.exit_failed;
    }

    fn verdictMsg(v: quota_frames.AdminQuotaVerdict) []const u8 {
        return switch (v) {
            .ok => "ok",
            .not_coordinator => "not the Volume 0 manager (proxy unreachable)",
            .soft_exceeds_hard => "soft limit cannot exceed hard limit when hard > 0",
            .not_found => "no explicit quota limit rule exists for that subject",
            .invalid_arg => "invalid quota argument or config value out of range",
            .io => "metadata control-tree I/O or recount submission failed",
            .table_full => "job table is full (try again after an active job finishes)",
        };
    }

    fn resolveSubjectOrFail(p: cli.Process, verb: []const u8, subj: args.QuotaSubject) ?quota_types.QuotaKey {
        const id = resolveId(p.gpa, p.io, subj.qtype, subj.id_word) orelse {
            _ = fail(p, verb, "cannot resolve {s} '{s}' to a numeric id", .{ subj.qtype.name(), subj.id_word });
            return null;
        };
        return .{ .qtype = subj.qtype, .id = id };
    }

    fn configFromHead(h: quota_frames.AdminQuotaHead) quota_types.QuotaConfig {
        return .{
            .enforced_mask = h.enforced_mask,
            .statfs_project = h.statfs_project != 0,
            .config_gen = h.config_gen,
            .grant_unit_bytes = h.grant_unit_bytes,
            .grant_unit_inodes = h.grant_unit_inodes,
            .sync_interval_ms = h.sync_interval_ms,
        };
    }

    fn blankReq(op: quota_frames.AdminQuotaOp) quota_frames.AdminQuotaReq {
        return .{
            .op = @backingInt(op),
            .qtype = 0,
            .enforced_mask = quota_frames.MASK_UNCHANGED,
            .statfs_project = quota_frames.STATFS_UNCHANGED,
            .id = 0,
            .bytes_soft = 0,
            .bytes_hard = 0,
            .inodes_soft = 0,
            .inodes_hard = 0,
            .grant_unit_bytes = 0,
            .grant_unit_inodes = 0,
            .sync_interval_ms = 0,
            .cursor = 0,
        };
    }

    pub fn run(p: cli.Process, q: args.Quota) u8 {
        return switch (q) {
            .status => |a| if (args.targetIsMountpoint(a.target)) onlineStatus(p, a.target, a.json) else offlineReadOnly(p, a.target, .{ .status = a.json }),
            .enable => |a| if (args.targetIsMountpoint(a.target)) onlineToggle(p, a.target, a.mask, true, a.no_recount, a.wait) else offlineToggle(p, a.target, a.mask, true, a.no_recount),
            .disable => |a| if (args.targetIsMountpoint(a.target)) onlineToggle(p, a.target, a.mask, false, true, false) else offlineToggle(p, a.target, a.mask, false, true),
            .config => |a| if (args.targetIsMountpoint(a.target)) onlineConfig(p, a) else offlineConfig(p, a),
            .set => |a| if (args.targetIsMountpoint(a.target)) onlineSet(p, a) else offlineSet(p, a),
            .delete => |a| if (args.targetIsMountpoint(a.target)) onlineDelete(p, a.target, a.subject) else offlineDelete(p, a.target, a.subject),
            .get => |a| if (args.targetIsMountpoint(a.target)) onlineGet(p, a.target, a.subject, a.json) else offlineReadOnly(p, a.target, .{ .get = .{ .subject = a.subject, .json = a.json } }),
            .list => |a| if (args.targetIsMountpoint(a.target))
                onlineReport(p, a.target, .{ .filter_type = a.filter_type, .limits_only = true }, a.json, "quota list")
            else
                offlineReadOnly(p, a.target, .{ .report = .{ .filter = .{ .filter_type = a.filter_type, .limits_only = true }, .json = a.json } }),
            .report => |a| if (args.targetIsMountpoint(a.target))
                onlineReport(p, a.target, .{
                    .filter_type = a.filter_type,
                    .over_soft = a.over_soft,
                    .over_hard = a.over_hard,
                    .over_only = a.over_only,
                    .limits_only = a.limits_only,
                }, a.json, "quota report")
            else
                offlineReadOnly(p, a.target, .{ .report = .{
                    .filter = .{
                        .filter_type = a.filter_type,
                        .over_soft = a.over_soft,
                        .over_hard = a.over_hard,
                        .over_only = a.over_only,
                        .limits_only = a.limits_only,
                    },
                    .json = a.json,
                } }),
            .recount => |a| if (args.targetIsMountpoint(a.target)) onlineRecount(p, a.target, a.wait, a.json) else offlineRecount(p, a.target, a.json),
        };
    }

    // -----------------------------------------------------------------------
    // Online (admin_lane) implementations
    // -----------------------------------------------------------------------

    const RecountFinal = struct {
        job_id: u64,
        state: jobs.records.JobState,
        tasks_done: u64,
        error_class: jobs.records.ErrorClass,
    };

    fn waitForJob(lane: *admin_lane.Lane, job_id: u64) ?RecountFinal {
        while (true) {
            var req = blankReq(.recount_status);
            req.bytes_soft = job_id;
            const rep = lane.admin().quota(req) catch return null;
            if (rep.head.getVerdict() != .ok) return null;
            const st = std.enums.fromInt(jobs.records.JobState, rep.head.next_cursor) orelse return null;
            const ec = std.enums.fromInt(jobs.records.ErrorClass, rep.head.sync_interval_ms) orelse jobs.records.ErrorClass.none;
            if (st.isTerminal()) {
                return .{
                    .job_id = job_id,
                    .state = st,
                    .tasks_done = rep.head.grant_unit_inodes,
                    .error_class = ec,
                };
            }
            lane.io.sleep(.fromNanoseconds(@intCast(WAIT_POLL_NS)), .awake) catch {};
        }
    }

    fn onlineStatus(p: cli.Process, mp: []const u8, json: bool) u8 {
        const Body = struct {
            p: cli.Process,
            json: bool,
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const rep = lane.admin().quota(blankReq(.status)) catch |e| {
                    return fail(self.p, "quota status", "RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (rep.head.getVerdict() != .ok) {
                    return fail(self.p, "quota status", "refused: {s}", .{verdictMsg(rep.head.getVerdict())});
                }
                writeStatus(self.p.stdout, configFromHead(rep.head), self.json) catch return cli.exit_failed;
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .json = json };
        return admin_lane.withLane(p, "quota status", mp, .{ .ctx = &body, .run = Body.run });
    }

    fn onlineToggle(p: cli.Process, mp: []const u8, bits: u8, enable: bool, no_recount: bool, wait: bool) u8 {
        const verb = if (enable) "quota enable" else "quota disable";
        const Body = struct {
            p: cli.Process,
            verb: []const u8,
            bits: u8,
            enable: bool,
            no_recount: bool,
            wait: bool,
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const cur = lane.admin().quota(blankReq(.status)) catch |e| {
                    return fail(self.p, self.verb, "status RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (cur.head.getVerdict() != .ok) {
                    return fail(self.p, self.verb, "refused: {s}", .{verdictMsg(cur.head.getVerdict())});
                }
                const prev_mask = cur.head.enforced_mask;
                const next_mask: u8 = if (self.enable) (prev_mask | self.bits) else (prev_mask & ~self.bits);
                var req = blankReq(.set_config);
                req.enforced_mask = next_mask;
                const rep = lane.admin().quota(req) catch |e| {
                    return fail(self.p, self.verb, "set_config RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (rep.head.getVerdict() != .ok) {
                    return fail(self.p, self.verb, "refused: {s}", .{verdictMsg(rep.head.getVerdict())});
                }
                const cfg = configFromHead(rep.head);
                self.p.stdout.print(
                    "quota enforcement updated: user={s} group={s} project={s} (gen {d})\n",
                    .{
                        if (cfg.isEnforced(.user)) "on" else "off",
                        if (cfg.isEnforced(.group)) "on" else "off",
                        if (cfg.isEnforced(.project)) "on" else "off",
                        cfg.config_gen,
                    },
                ) catch return cli.exit_failed;
                // Transitioning from disabled (0) to active: trigger an online
                // recount job so pre-existing inodes (including root) are counted.
                if (self.enable and prev_mask == 0 and next_mask != 0 and !self.no_recount) {
                    const rc = lane.admin().quota(blankReq(.recount)) catch |e| {
                        self.p.stderr.print("squeezefs {s}: warning: auto-recount RPC failed ({s}); run `squeezefs quota recount` manually\n", .{ self.verb, @errorName(e) }) catch {};
                        self.p.stdout.flush() catch {};
                        return cli.exit_ok;
                    };
                    if (rc.head.getVerdict() == .ok and rc.head.job_id != 0) {
                        self.p.stdout.print("recount job submitted: job-{x:0>16}\n", .{rc.head.job_id}) catch {};
                        if (self.wait) {
                            if (waitForJob(lane, rc.head.job_id)) |fin| {
                                self.p.stdout.print("recount job-{x:0>16}: {s}\n", .{ fin.job_id, @tagName(fin.state) }) catch {};
                                self.p.stdout.flush() catch {};
                                return if (fin.state == .completed) cli.exit_ok else cli.exit_failed;
                            }
                            return fail(self.p, self.verb, "lost contact while waiting for recount job-{x:0>16}", .{rc.head.job_id});
                        }
                    }
                }
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .verb = verb, .bits = bits, .enable = enable, .no_recount = no_recount, .wait = wait };
        return admin_lane.withLane(p, verb, mp, .{ .ctx = &body, .run = Body.run });
    }

    fn onlineConfig(p: cli.Process, a: @FieldType(args.Quota, "config")) u8 {
        const Body = struct {
            p: cli.Process,
            a: @FieldType(args.Quota, "config"),
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var req = blankReq(.set_config);
                if (self.a.statfs_project) |sp| req.statfs_project = @intFromBool(sp);
                if (self.a.grant_unit_bytes) |gub| req.grant_unit_bytes = gub;
                if (self.a.grant_unit_inodes) |gui| req.grant_unit_inodes = gui;
                if (self.a.sync_interval_ms) |si| req.sync_interval_ms = si;
                const rep = lane.admin().quota(req) catch |e| {
                    return fail(self.p, "quota config", "RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (rep.head.getVerdict() != .ok) {
                    return fail(self.p, "quota config", "refused: {s}", .{verdictMsg(rep.head.getVerdict())});
                }
                writeStatus(self.p.stdout, configFromHead(rep.head), false) catch return cli.exit_failed;
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .a = a };
        return admin_lane.withLane(p, "quota config", a.target, .{ .ctx = &body, .run = Body.run });
    }

    fn onlineSet(p: cli.Process, a: @FieldType(args.Quota, "set")) u8 {
        const qkey = resolveSubjectOrFail(p, "quota set", a.subject) orelse return cli.exit_failed;
        const Body = struct {
            p: cli.Process,
            a: @FieldType(args.Quota, "set"),
            qkey: quota_types.QuotaKey,
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                // Preserve any omitted axis from an existing rule.
                var lim: quota_types.QuotaLimits = .zero;
                var greq = blankReq(.get);
                greq.qtype = @backingInt(self.qkey.qtype);
                greq.id = self.qkey.id;
                if (lane.admin().quota(greq)) |grep| {
                    if (grep.head.getVerdict() == .ok and grep.rows.len > 0 and grep.rows[0].has_limit != 0) {
                        lim = Row.fromWire(grep.rows[0]).limits;
                    }
                } else |_| {}
                if (self.a.bytes_soft) |v| lim.bytes_soft = v;
                if (self.a.bytes_hard) |v| lim.bytes_hard = v;
                if (self.a.inodes_soft) |v| lim.inodes_soft = v;
                if (self.a.inodes_hard) |v| lim.inodes_hard = v;
                if (!lim.valid()) {
                    return fail(self.p, "quota set", "refused: {s}", .{verdictMsg(.soft_exceeds_hard)});
                }
                var req = blankReq(.set_limit);
                req.qtype = @backingInt(self.qkey.qtype);
                req.id = self.qkey.id;
                req.bytes_soft = lim.bytes_soft;
                req.bytes_hard = lim.bytes_hard;
                req.inodes_soft = lim.inodes_soft;
                req.inodes_hard = lim.inodes_hard;
                const rep = lane.admin().quota(req) catch |e| {
                    return fail(self.p, "quota set", "RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (rep.head.getVerdict() != .ok) {
                    return fail(self.p, "quota set", "refused: {s}", .{verdictMsg(rep.head.getVerdict())});
                }
                if (lim.isZero()) {
                    self.p.stdout.print("quota deleted (all limits zero): {s} {d}\n", .{ self.qkey.qtype.name(), self.qkey.id }) catch return cli.exit_failed;
                } else {
                    var bs: [32]u8 = undefined;
                    var bh: [32]u8 = undefined;
                    var is: [32]u8 = undefined;
                    var ih: [32]u8 = undefined;
                    self.p.stdout.print(
                        "quota set: {s} {d}  bytes_soft={s} bytes_hard={s} inodes_soft={s} inodes_hard={s}\n",
                        .{
                            self.qkey.qtype.name(),
                            self.qkey.id,
                            formatLimitBytes(&bs, lim.bytes_soft, true),
                            formatLimitBytes(&bh, lim.bytes_hard, true),
                            formatLimitCount(&is, lim.inodes_soft, true),
                            formatLimitCount(&ih, lim.inodes_hard, true),
                        },
                    ) catch return cli.exit_failed;
                }
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .a = a, .qkey = qkey };
        return admin_lane.withLane(p, "quota set", a.target, .{ .ctx = &body, .run = Body.run });
    }

    fn onlineDelete(p: cli.Process, mp: []const u8, subj: args.QuotaSubject) u8 {
        const qkey = resolveSubjectOrFail(p, "quota delete", subj) orelse return cli.exit_failed;
        const Body = struct {
            p: cli.Process,
            qkey: quota_types.QuotaKey,
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var req = blankReq(.delete_limit);
                req.qtype = @backingInt(self.qkey.qtype);
                req.id = self.qkey.id;
                const rep = lane.admin().quota(req) catch |e| {
                    return fail(self.p, "quota delete", "RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (rep.head.getVerdict() != .ok) {
                    return fail(self.p, "quota delete", "{s} {d}: {s}", .{ self.qkey.qtype.name(), self.qkey.id, verdictMsg(rep.head.getVerdict()) });
                }
                self.p.stdout.print("quota deleted: {s} {d}\n", .{ self.qkey.qtype.name(), self.qkey.id }) catch return cli.exit_failed;
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .qkey = qkey };
        return admin_lane.withLane(p, "quota delete", mp, .{ .ctx = &body, .run = Body.run });
    }

    fn onlineGet(p: cli.Process, mp: []const u8, subj: args.QuotaSubject, json: bool) u8 {
        const qkey = resolveSubjectOrFail(p, "quota get", subj) orelse return cli.exit_failed;
        const Body = struct {
            p: cli.Process,
            qkey: quota_types.QuotaKey,
            json: bool,
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var req = blankReq(.get);
                req.qtype = @backingInt(self.qkey.qtype);
                req.id = self.qkey.id;
                const rep = lane.admin().quota(req) catch |e| {
                    return fail(self.p, "quota get", "RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (rep.head.getVerdict() != .ok or rep.rows.len == 0) {
                    return fail(self.p, "quota get", "refused: {s}", .{verdictMsg(rep.head.getVerdict())});
                }
                const row = Row.fromWire(rep.rows[0]);
                if (self.json) {
                    writeRowJson(self.p.stdout, row) catch return cli.exit_failed;
                    self.p.stdout.writeByte('\n') catch return cli.exit_failed;
                } else {
                    writeTableHeader(self.p.stdout) catch return cli.exit_failed;
                    writeRowText(self.p.stdout, row) catch return cli.exit_failed;
                }
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .qkey = qkey, .json = json };
        return admin_lane.withLane(p, "quota get", mp, .{ .ctx = &body, .run = Body.run });
    }

    fn emitReport(p: cli.Process, rows: []const Row, filter: ReportFilter, json: bool) u8 {
        if (json) {
            p.stdout.writeByte('[') catch return cli.exit_failed;
            var first = true;
            for (rows) |r| {
                if (!filter.matches(r)) continue;
                if (!first) p.stdout.writeByte(',') catch return cli.exit_failed;
                first = false;
                writeRowJson(p.stdout, r) catch return cli.exit_failed;
            }
            p.stdout.writeAll("]\n") catch return cli.exit_failed;
        } else {
            var count: usize = 0;
            for (rows) |r| {
                if (!filter.matches(r)) continue;
                if (count == 0) writeTableHeader(p.stdout) catch return cli.exit_failed;
                writeRowText(p.stdout, r) catch return cli.exit_failed;
                count += 1;
            }
            if (count == 0) p.stdout.writeAll("no matching quota rows\n") catch return cli.exit_failed;
        }
        p.stdout.flush() catch return cli.exit_failed;
        return cli.exit_ok;
    }

    fn onlineReport(p: cli.Process, mp: []const u8, filter: ReportFilter, json: bool, verb: []const u8) u8 {
        const Body = struct {
            p: cli.Process,
            filter: ReportFilter,
            json: bool,
            verb: []const u8,
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var rows: std.ArrayList(Row) = .empty;
                defer rows.deinit(self.p.gpa);
                var cursor: u32 = 0;
                while (true) {
                    var req = blankReq(.report);
                    req.qtype = if (self.filter.filter_type) |ft| @backingInt(ft) else quota_frames.QTYPE_ALL;
                    req.cursor = cursor;
                    const rep = lane.admin().quota(req) catch |e| {
                        return fail(self.p, self.verb, "RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                    };
                    if (rep.head.getVerdict() != .ok) {
                        return fail(self.p, self.verb, "refused: {s}", .{verdictMsg(rep.head.getVerdict())});
                    }
                    for (rep.rows) |w| rows.append(self.p.gpa, Row.fromWire(w)) catch return cli.exit_failed;
                    if (rep.head.more == 0 or rep.head.row_count == 0) break;
                    cursor = rep.head.next_cursor;
                }
                return emitReport(self.p, rows.items, self.filter, self.json);
            }
        };
        var body: Body = .{ .p = p, .filter = filter, .json = json, .verb = verb };
        return admin_lane.withLane(p, verb, mp, .{ .ctx = &body, .run = Body.run });
    }

    fn onlineRecount(p: cli.Process, mp: []const u8, wait: bool, json: bool) u8 {
        const Body = struct {
            p: cli.Process,
            wait: bool,
            json: bool,
            fn run(ctx: *anyopaque, lane: *admin_lane.Lane) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const rep = lane.admin().quota(blankReq(.recount)) catch |e| {
                    return fail(self.p, "quota recount", "RPC failed ({s}, {t})", .{ @errorName(e), errors.toErrno(e) });
                };
                if (rep.head.getVerdict() != .ok or rep.head.job_id == 0) {
                    return fail(self.p, "quota recount", "refused: {s}", .{verdictMsg(rep.head.getVerdict())});
                }
                const jid = rep.head.job_id;
                if (self.wait) {
                    const fin = waitForJob(lane, jid) orelse {
                        return fail(self.p, "quota recount", "lost contact while waiting for job-{x:0>16}", .{jid});
                    };
                    if (self.json) {
                        self.p.stdout.print("{{\"job_id\":\"job-{x:0>16}\",\"state\":\"{s}\",\"tasks_done\":{d},\"error_class\":\"{s}\"}}\n", .{ fin.job_id, @tagName(fin.state), fin.tasks_done, @tagName(fin.error_class) }) catch return cli.exit_failed;
                    } else {
                        self.p.stdout.print("job-{x:0>16}: {s} ({d} inode(s) scanned)\n", .{ fin.job_id, @tagName(fin.state), fin.tasks_done }) catch return cli.exit_failed;
                    }
                    self.p.stdout.flush() catch return cli.exit_failed;
                    return if (fin.state == .completed) cli.exit_ok else cli.exit_failed;
                }
                if (self.json) {
                    self.p.stdout.print("{{\"job_id\":\"job-{x:0>16}\",\"state\":\"queued\"}}\n", .{jid}) catch return cli.exit_failed;
                } else {
                    self.p.stdout.print("job-{x:0>16}\n", .{jid}) catch return cli.exit_failed;
                }
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .wait = wait, .json = json };
        return admin_lane.withLane(p, "quota recount", mp, .{ .ctx = &body, .run = Body.run });
    }

    // -----------------------------------------------------------------------
    // Offline TREE_CONTROL helpers (read-only & D0-guarded read-write)
    // -----------------------------------------------------------------------

    fn readBlockSize(gpa: Allocator, set: *meta_set.MetaSet) u64 {
        const val = (set.lookup(gpa, key.TREE_CONTROL, set_config.CONTROL_KEY) catch return layout.DEFAULT_CHUNK) orelse return layout.DEFAULT_CHUNK;
        defer gpa.free(val);
        var diag: set_config.Refusal = undefined;
        var cfg = set_config.decode(gpa, val, &diag) catch return layout.DEFAULT_CHUNK;
        defer cfg.deinit(gpa);
        return cfg.block_size;
    }

    fn loadConfig(gpa: Allocator, set: *meta_set.MetaSet, block_size: u64) quota_types.QuotaConfig {
        const k = cr.quotaConfigKey();
        const raw = (set.lookup(gpa, key.TREE_CONTROL, k.slice()) catch return quota_types.QuotaConfig.defaultFor(block_size)) orelse return quota_types.QuotaConfig.defaultFor(block_size);
        defer gpa.free(raw);
        const rec = cr.QuotaConfigRecord.decode(raw) catch return quota_types.QuotaConfig.defaultFor(block_size);
        return .{
            .enforced_mask = rec.enforced_mask,
            .statfs_project = rec.statfs_project,
            .config_gen = rec.config_gen,
            .grant_unit_bytes = rec.grant_unit_bytes,
            .grant_unit_inodes = rec.grant_unit_inodes,
            .sync_interval_ms = rec.sync_interval_ms,
        };
    }

    fn loadLimit(gpa: Allocator, set: *meta_set.MetaSet, qkey: quota_types.QuotaKey) ?quota_types.QuotaLimits {
        const k = cr.quotaLimitKey(@backingInt(qkey.qtype), qkey.id);
        const raw = (set.lookup(gpa, key.TREE_CONTROL, k.slice()) catch return null) orelse return null;
        defer gpa.free(raw);
        const rec = cr.QuotaLimitRecord.decode(raw) catch return null;
        return .{
            .bytes_soft = rec.bytes_soft,
            .bytes_hard = rec.bytes_hard,
            .inodes_soft = rec.inodes_soft,
            .inodes_hard = rec.inodes_hard,
        };
    }

    fn loadUsage(gpa: Allocator, set: *meta_set.MetaSet, qkey: quota_types.QuotaKey) quota_types.QuotaUsage {
        const k = cr.quotaUsageKey(@backingInt(qkey.qtype), qkey.id);
        const raw = (set.lookup(gpa, key.TREE_CONTROL, k.slice()) catch return .zero) orelse return .zero;
        defer gpa.free(raw);
        const rec = cr.QuotaUsageRecord.decode(raw) catch return .zero;
        return .{ .bytes = rec.bytes_used, .inodes = rec.inodes_used };
    }

    fn scanRows(gpa: Allocator, set: *meta_set.MetaSet) ![]Row {
        var map = std.AutoHashMapUnmanaged(quota_types.QuotaKey, Row).empty;
        defer map.deinit(gpa);

        // Scan quota_limit rows (tag 18).
        {
            const r = cr.rangeOf(.quota_limit);
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(gpa, &kvs);
            try set.range(gpa, key.TREE_CONTROL, r.start.slice(), r.end.slice(), CTRL_MAX, &kvs);
            for (kvs.items) |kv| {
                const sub = cr.quotaKeyOf(kv.key) orelse continue;
                const qt = quota_types.QuotaType.fromU8(sub.qtype) orelse continue;
                const dec = cr.QuotaLimitRecord.decode(kv.value) catch continue;
                const lim: quota_types.QuotaLimits = .{
                    .bytes_soft = dec.bytes_soft,
                    .bytes_hard = dec.bytes_hard,
                    .inodes_soft = dec.inodes_soft,
                    .inodes_hard = dec.inodes_hard,
                };
                const qk: quota_types.QuotaKey = .{ .qtype = qt, .id = sub.id };
                const gop = try map.getOrPut(gpa, qk);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .qtype = qt, .id = sub.id, .has_limit = true, .bytes_used = 0, .inodes_used = 0, .limits = lim };
                } else {
                    gop.value_ptr.has_limit = true;
                    gop.value_ptr.limits = lim;
                }
            }
        }
        // Scan quota_usage rows (tag 19).
        {
            const r = cr.rangeOf(.quota_usage);
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(gpa, &kvs);
            try set.range(gpa, key.TREE_CONTROL, r.start.slice(), r.end.slice(), CTRL_MAX, &kvs);
            for (kvs.items) |kv| {
                const sub = cr.quotaKeyOf(kv.key) orelse continue;
                const qt = quota_types.QuotaType.fromU8(sub.qtype) orelse continue;
                const dec = cr.QuotaUsageRecord.decode(kv.value) catch continue;
                const qk: quota_types.QuotaKey = .{ .qtype = qt, .id = sub.id };
                const gop = try map.getOrPut(gpa, qk);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .qtype = qt, .id = sub.id, .has_limit = false, .bytes_used = dec.bytes_used, .inodes_used = dec.inodes_used, .limits = .zero };
                } else {
                    gop.value_ptr.bytes_used = dec.bytes_used;
                    gop.value_ptr.inodes_used = dec.inodes_used;
                }
            }
        }

        const out = try gpa.alloc(Row, map.count());
        var i: usize = 0;
        var it = map.valueIterator();
        while (it.next()) |v| {
            out[i] = v.*;
            i += 1;
        }
        std.mem.sort(Row, out, {}, Row.lessThan);
        return out;
    }

    const ReadOnlyOp = union(enum) {
        status: bool,
        get: struct { subject: args.QuotaSubject, json: bool },
        report: struct { filter: ReportFilter, json: bool },
    };

    fn offlineReadOnly(p: cli.Process, target: []const u8, op: ReadOnlyOp) u8 {
        var members: [uri.MAX_MEMBERS][]const u8 = undefined;
        var udiag: uri.Refusal = undefined;
        const meta = uri.parse(.meta, target, &members, &udiag) catch {
            p.stderr.print("squeezefs quota: {f}\n", .{udiag}) catch {};
            return cli.exit_usage;
        };
        const pool = uring_fs.Pool.init(p.gpa, uring_fs.Config.resolve(p.env, derive.facts())) catch |e| {
            return fail(p, "quota", "io pool init failed ({s})", .{@errorName(e)});
        };
        defer pool.deinit();
        const facts = derive.facts();
        const budget_bytes = mem_budget.authority.resolveBudgetNow(.{ .io = p.io, .env = p.env, .facts = facts });
        const sqz = exec.SqzIo.init(p.gpa, .{ .env = p.env, .facts = facts, .budget_bytes = budget_bytes, .budget = &mem_budget.authority, .meta_lanes = 1 }) catch |e| {
            return fail(p, "quota", "executor init failed ({s})", .{@errorName(e)});
        };
        defer sqz.deinit();
        const Ctx = struct {
            p: cli.Process,
            paths: []const []const u8,
            op: ReadOnlyOp,
            pool: *uring_fs.Pool,
            cache: u64,
            cpus: u32,
            fn main(c: *@This(), io: Io) u8 {
                const set = meta_set.MetaSet.open(c.p.gpa, io, c.paths, .{ .env = c.p.env, .pool = c.pool, .cache_budget_bytes = c.cache, .cpus = c.cpus, .read_only = true }) catch |e| {
                    return fail(c.p, "quota", "cannot open set read-only ({s})", .{@errorName(e)});
                };
                defer set.close();
                const bs = readBlockSize(c.p.gpa, set);
                switch (c.op) {
                    .status => |json| {
                        const cfg = loadConfig(c.p.gpa, set, bs);
                        writeStatus(c.p.stdout, cfg, json) catch return cli.exit_failed;
                        c.p.stdout.flush() catch return cli.exit_failed;
                        return cli.exit_ok;
                    },
                    .get => |g| {
                        const qk = resolveSubjectOrFail(c.p, "quota get", g.subject) orelse return cli.exit_failed;
                        const lim = loadLimit(c.p.gpa, set, qk);
                        const u = loadUsage(c.p.gpa, set, qk);
                        const row: Row = .{
                            .qtype = qk.qtype,
                            .id = qk.id,
                            .has_limit = lim != null,
                            .bytes_used = u.bytes,
                            .inodes_used = u.inodes,
                            .limits = lim orelse .zero,
                        };
                        if (g.json) {
                            writeRowJson(c.p.stdout, row) catch return cli.exit_failed;
                            c.p.stdout.writeByte('\n') catch return cli.exit_failed;
                        } else {
                            writeTableHeader(c.p.stdout) catch return cli.exit_failed;
                            writeRowText(c.p.stdout, row) catch return cli.exit_failed;
                        }
                        c.p.stdout.flush() catch return cli.exit_failed;
                        return cli.exit_ok;
                    },
                    .report => |r| {
                        const rows = scanRows(c.p.gpa, set) catch |e| {
                            return fail(c.p, "quota report", "cannot scan control tree ({s})", .{@errorName(e)});
                        };
                        defer c.p.gpa.free(rows);
                        return emitReport(c.p, rows, r.filter, r.json);
                    },
                }
            }
        };
        var c: Ctx = .{
            .p = p,
            .paths = meta.paths,
            .op = op,
            .pool = pool,
            .cache = node_cache.nodeCacheBudgetFromEnv(p.env, budget_bytes),
            .cpus = facts.possible_cpus,
        };
        return sqz.run(Ctx.main, .{ &c, sqz.io() }) catch cli.exit_failed;
    }

    fn commitConfig(be: *meta_set.MetaSet, cfg: quota_types.QuotaConfig) !void {
        const k = cr.quotaConfigKey();
        const rec: cr.QuotaConfigRecord = .{
            .enforced_mask = cfg.enforced_mask,
            .statfs_project = cfg.statfs_project,
            .config_gen = cfg.config_gen,
            .grant_unit_bytes = cfg.grant_unit_bytes,
            .grant_unit_inodes = cfg.grant_unit_inodes,
            .sync_interval_ms = cfg.sync_interval_ms,
        };
        const v = rec.encode();
        const t = try be.begin(@src());
        {
            errdefer be.abandon(t);
            try t.stagePut(key.TREE_CONTROL, k.slice(), &v);
        }
        try be.commit(t);
    }

    /// Full offline recount across all metadata volumes in `be`: scans every
    /// inode record (skipping `INODE_FLAG_STRIPE`), reconciles `quota_usage`
    /// rows in Volume 0's `TREE_CONTROL`, and prunes stale/zero rows.
    pub fn recountOffline(gpa: Allocator, be: *meta_set.MetaSet) !RecountSummary {
        var totals = std.AutoHashMapUnmanaged(quota_types.QuotaKey, quota_types.QuotaUsage).empty;
        defer totals.deinit(gpa);
        var summary: RecountSummary = .{};

        // Scan TREE_INODES across the merged set.
        var cursor: key.KeyBuf = key.KeyBuf.fromSlice(&key.inodeKey(0));
        const end_key = key.inodeKey(std.math.maxInt(u64));
        while (true) {
            var page: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(gpa, &page);
            try be.range(gpa, key.TREE_INODES, cursor.slice(), &end_key, SCAN_PAGE, &page);
            if (page.items.len == 0) break;
            for (page.items) |kv| {
                if (kv.key.len != key.INODE_KEY_LEN or kv.key[key.INO_MAJOR_KIND_OFF] != key.TREE_INODES) continue;
                const v = record.InodeValue.decode(kv.value) catch continue;
                if ((v.flags & record.INODE_FLAG_STRIPE) != 0) continue;
                summary.inodes_scanned += 1;
                const trip: quota_types.QuotaTriplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                for (trip.keys()) |qk| {
                    const gop = try totals.getOrPut(gpa, qk);
                    if (!gop.found_existing) gop.value_ptr.* = .zero;
                    gop.value_ptr.bytes +|= v.alloc_bytes;
                    gop.value_ptr.inodes +|= 1;
                }
            }
            if (page.items.len < SCAN_PAGE) break;
            cursor = key.sameKindSuccessor(page.items[page.items.len - 1].key) orelse break;
        }

        // Read existing quota_usage rows to find stale ones to prune.
        var existing = std.AutoHashMapUnmanaged(quota_types.QuotaKey, quota_types.QuotaUsage).empty;
        defer existing.deinit(gpa);
        {
            const r = cr.rangeOf(.quota_usage);
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(gpa, &kvs);
            try be.range(gpa, key.TREE_CONTROL, r.start.slice(), r.end.slice(), CTRL_MAX, &kvs);
            for (kvs.items) |kv| {
                const sub = cr.quotaKeyOf(kv.key) orelse continue;
                const qt = quota_types.QuotaType.fromU8(sub.qtype) orelse continue;
                const dec = cr.QuotaUsageRecord.decode(kv.value) catch cr.QuotaUsageRecord{ .bytes_used = 0, .inodes_used = 0 };
                try existing.put(gpa, .{ .qtype = qt, .id = sub.id }, .{ .bytes = dec.bytes_used, .inodes = dec.inodes_used });
            }
        }

        // Collect reconciled puts and stale/zero deletes, then commit in bounded
        // batches (each tx closes its errdefer staging block before commit).
        const Op = union(enum) {
            put: struct { qk: quota_types.QuotaKey, u: quota_types.QuotaUsage },
            del: quota_types.QuotaKey,
        };
        var ops: std.ArrayList(Op) = .empty;
        defer ops.deinit(gpa);

        var tit = totals.iterator();
        while (tit.next()) |e| {
            const qk = e.key_ptr.*;
            const u = e.value_ptr.*;
            if (u.isZero()) continue;
            if (existing.get(qk)) |old| {
                if (old.bytes == u.bytes and old.inodes == u.inodes) continue;
            }
            try ops.append(gpa, .{ .put = .{ .qk = qk, .u = u } });
            summary.rows_written += 1;
        }

        var eit = existing.iterator();
        while (eit.next()) |e| {
            const qk = e.key_ptr.*;
            const desired = totals.get(qk) orelse quota_types.QuotaUsage.zero;
            if (!desired.isZero()) continue;
            try ops.append(gpa, .{ .del = qk });
            summary.rows_pruned += 1;
        }

        const BATCH: usize = 128; // bounded TREE_CONTROL commit batch per journal entry
        var off: usize = 0;
        while (off < ops.items.len) {
            const take = @min(ops.items.len - off, BATCH);
            const t = try be.begin(@src());
            {
                errdefer be.abandon(t);
                for (ops.items[off .. off + take]) |op| switch (op) {
                    .put => |pu| {
                        const ck = cr.quotaUsageKey(@backingInt(pu.qk.qtype), pu.qk.id);
                        const cv = (cr.QuotaUsageRecord{ .bytes_used = pu.u.bytes, .inodes_used = pu.u.inodes }).encode();
                        try t.stagePut(key.TREE_CONTROL, ck.slice(), &cv);
                    },
                    .del => |qk| {
                        const ck = cr.quotaUsageKey(@backingInt(qk.qtype), qk.id);
                        try t.stageDelete(key.TREE_CONTROL, ck.slice());
                    },
                };
            }
            try be.commit(t);
            off += take;
        }
        return summary;
    }

    fn offlineToggle(p: cli.Process, target: []const u8, bits: u8, enable: bool, no_recount: bool) u8 {
        const verb = if (enable) "quota enable" else "quota disable";
        const Body = struct {
            p: cli.Process,
            verb: []const u8,
            bits: u8,
            enable: bool,
            no_recount: bool,
            fn run(ctx: *anyopaque, set: *offline.Set) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var cfg = loadConfig(set.gpa, set.be, set.cfg.block_size);
                const prev = cfg.enforced_mask;
                cfg.enforced_mask = if (self.enable) (prev | self.bits) else (prev & ~self.bits);
                cfg.config_gen += 1;
                commitConfig(set.be, cfg) catch |e| return fail(self.p, self.verb, "commit failed ({s})", .{@errorName(e)});
                self.p.stdout.print(
                    "quota enforcement updated (offline): user={s} group={s} project={s} (gen {d})\n",
                    .{
                        if (cfg.isEnforced(.user)) "on" else "off",
                        if (cfg.isEnforced(.group)) "on" else "off",
                        if (cfg.isEnforced(.project)) "on" else "off",
                        cfg.config_gen,
                    },
                ) catch return cli.exit_failed;
                if (self.enable and prev == 0 and cfg.enforced_mask != 0 and !self.no_recount) {
                    const sum = recountOffline(set.gpa, set.be) catch |e| return fail(self.p, self.verb, "offline recount failed ({s})", .{@errorName(e)});
                    self.p.stdout.print("recount complete: {d} inode(s) scanned, {d} row(s) written, {d} row(s) pruned\n", .{ sum.inodes_scanned, sum.rows_written, sum.rows_pruned }) catch return cli.exit_failed;
                }
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .verb = verb, .bits = bits, .enable = enable, .no_recount = no_recount };
        return offline.withSet(p, target, .{ .with_plane = false, .verb = verb }, .{ .ctx = &body, .run = Body.run });
    }

    fn offlineConfig(p: cli.Process, a: @FieldType(args.Quota, "config")) u8 {
        const Body = struct {
            p: cli.Process,
            a: @FieldType(args.Quota, "config"),
            fn run(ctx: *anyopaque, set: *offline.Set) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var cfg = loadConfig(set.gpa, set.be, set.cfg.block_size);
                if (self.a.statfs_project) |sp| cfg.statfs_project = sp;
                if (self.a.grant_unit_bytes) |gub| cfg.grant_unit_bytes = gub;
                if (self.a.grant_unit_inodes) |gui| cfg.grant_unit_inodes = gui;
                if (self.a.sync_interval_ms) |si| cfg.sync_interval_ms = si;
                if (!cfg.valid(set.cfg.block_size)) {
                    return fail(self.p, "quota config", "refused: {s}", .{verdictMsg(.invalid_arg)});
                }
                cfg.config_gen += 1;
                commitConfig(set.be, cfg) catch |e| return fail(self.p, "quota config", "commit failed ({s})", .{@errorName(e)});
                writeStatus(self.p.stdout, cfg, false) catch return cli.exit_failed;
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .a = a };
        return offline.withSet(p, a.target, .{ .with_plane = false, .verb = "quota config" }, .{ .ctx = &body, .run = Body.run });
    }

    fn offlineSet(p: cli.Process, a: @FieldType(args.Quota, "set")) u8 {
        const qkey = resolveSubjectOrFail(p, "quota set", a.subject) orelse return cli.exit_failed;
        const Body = struct {
            p: cli.Process,
            a: @FieldType(args.Quota, "set"),
            qkey: quota_types.QuotaKey,
            fn run(ctx: *anyopaque, set: *offline.Set) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                var lim = loadLimit(set.gpa, set.be, self.qkey) orelse quota_types.QuotaLimits.zero;
                if (self.a.bytes_soft) |v| lim.bytes_soft = v;
                if (self.a.bytes_hard) |v| lim.bytes_hard = v;
                if (self.a.inodes_soft) |v| lim.inodes_soft = v;
                if (self.a.inodes_hard) |v| lim.inodes_hard = v;
                if (!lim.valid()) return fail(self.p, "quota set", "refused: {s}", .{verdictMsg(.soft_exceeds_hard)});
                const k = cr.quotaLimitKey(@backingInt(self.qkey.qtype), self.qkey.id);
                const t = set.be.begin(@src()) catch |e| return fail(self.p, "quota set", "tx begin failed ({s})", .{@errorName(e)});
                {
                    errdefer set.be.abandon(t);
                    if (lim.isZero()) {
                        t.stageDelete(key.TREE_CONTROL, k.slice()) catch |e| return fail(self.p, "quota set", "stage failed ({s})", .{@errorName(e)});
                    } else {
                        const v = (cr.QuotaLimitRecord{
                            .bytes_soft = lim.bytes_soft,
                            .bytes_hard = lim.bytes_hard,
                            .inodes_soft = lim.inodes_soft,
                            .inodes_hard = lim.inodes_hard,
                        }).encode();
                        t.stagePut(key.TREE_CONTROL, k.slice(), &v) catch |e| return fail(self.p, "quota set", "stage failed ({s})", .{@errorName(e)});
                    }
                }
                set.be.commit(t) catch |e| return fail(self.p, "quota set", "commit failed ({s})", .{@errorName(e)});
                if (lim.isZero()) {
                    self.p.stdout.print("quota deleted (all limits zero, offline): {s} {d}\n", .{ self.qkey.qtype.name(), self.qkey.id }) catch return cli.exit_failed;
                } else {
                    self.p.stdout.print("quota set (offline): {s} {d}\n", .{ self.qkey.qtype.name(), self.qkey.id }) catch return cli.exit_failed;
                }
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .a = a, .qkey = qkey };
        return offline.withSet(p, a.target, .{ .with_plane = false, .verb = "quota set" }, .{ .ctx = &body, .run = Body.run });
    }

    fn offlineDelete(p: cli.Process, target: []const u8, subj: args.QuotaSubject) u8 {
        const qkey = resolveSubjectOrFail(p, "quota delete", subj) orelse return cli.exit_failed;
        const Body = struct {
            p: cli.Process,
            qkey: quota_types.QuotaKey,
            fn run(ctx: *anyopaque, set: *offline.Set) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (loadLimit(set.gpa, set.be, self.qkey) == null) {
                    return fail(self.p, "quota delete", "{s} {d}: {s}", .{ self.qkey.qtype.name(), self.qkey.id, verdictMsg(.not_found) });
                }
                const k = cr.quotaLimitKey(@backingInt(self.qkey.qtype), self.qkey.id);
                const t = set.be.begin(@src()) catch |e| return fail(self.p, "quota delete", "tx begin failed ({s})", .{@errorName(e)});
                {
                    errdefer set.be.abandon(t);
                    t.stageDelete(key.TREE_CONTROL, k.slice()) catch |e| return fail(self.p, "quota delete", "stage failed ({s})", .{@errorName(e)});
                }
                set.be.commit(t) catch |e| return fail(self.p, "quota delete", "commit failed ({s})", .{@errorName(e)});
                self.p.stdout.print("quota deleted (offline): {s} {d}\n", .{ self.qkey.qtype.name(), self.qkey.id }) catch return cli.exit_failed;
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .qkey = qkey };
        return offline.withSet(p, target, .{ .with_plane = false, .verb = "quota delete" }, .{ .ctx = &body, .run = Body.run });
    }

    fn offlineRecount(p: cli.Process, target: []const u8, json: bool) u8 {
        const Body = struct {
            p: cli.Process,
            json: bool,
            fn run(ctx: *anyopaque, set: *offline.Set) u8 {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const sum = recountOffline(set.gpa, set.be) catch |e| return fail(self.p, "quota recount", "recount failed ({s})", .{@errorName(e)});
                if (self.json) {
                    self.p.stdout.print("{{\"mode\":\"offline\",\"inodes_scanned\":{d},\"rows_written\":{d},\"rows_pruned\":{d}}}\n", .{ sum.inodes_scanned, sum.rows_written, sum.rows_pruned }) catch return cli.exit_failed;
                } else {
                    self.p.stdout.print("recount complete (offline): {d} inode(s) scanned, {d} row(s) written, {d} row(s) pruned\n", .{ sum.inodes_scanned, sum.rows_written, sum.rows_pruned }) catch return cli.exit_failed;
                }
                self.p.stdout.flush() catch return cli.exit_failed;
                return cli.exit_ok;
            }
        };
        var body: Body = .{ .p = p, .json = json };
        return offline.withSet(p, target, .{ .with_plane = false, .verb = "quota recount" }, .{ .ctx = &body, .run = Body.run });
    }
} else struct {};

// ---------------------------------------------------------------------------
// Portable unit tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "quota CLI portable helpers: human bytes, report filtering, passwd/projid lookup, JSON output" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0 B", formatHumanBytes(&buf, 0));
    try testing.expectEqualStrings("512 B", formatHumanBytes(&buf, 512));
    try testing.expectEqualStrings("4 KiB", formatHumanBytes(&buf, 4096));
    try testing.expectEqualStrings("12 MiB", formatHumanBytes(&buf, 12 * derive.MiB));
    try testing.expectEqualStrings("1.5 GiB", formatHumanBytes(&buf, derive.GiB + derive.GiB / 2));
    try testing.expectEqualStrings("-", formatLimitBytes(&buf, 0, true));
    try testing.expectEqualStrings("-", formatLimitBytes(&buf, 4096, false));
    try testing.expectEqualStrings("4 KiB", formatLimitBytes(&buf, 4096, true));

    const passwd =
        \\# comment
        \\root:x:0:0:root:/root:/bin/sh
        \\alice:x:1000:100:Alice:/home/alice:/bin/bash
    ;
    try testing.expectEqual(@as(?u32, 0), lookupColonId(passwd, "root"));
    try testing.expectEqual(@as(?u32, 1000), lookupColonId(passwd, "alice"));
    try testing.expectEqual(@as(?u32, null), lookupColonId(passwd, "bob"));

    const projid =
        \\# project names
        \\team-a:42
        \\ml-scratch:1001
    ;
    try testing.expectEqual(@as(?u32, 42), lookupProjidName(projid, "team-a"));
    try testing.expectEqual(@as(?u32, 1001), lookupProjidName(projid, "ml-scratch"));
    try testing.expectEqual(@as(?u32, null), lookupProjidName(projid, "unknown"));

    const row_ok: Row = .{ .qtype = .user, .id = 1000, .has_limit = true, .bytes_used = 4096, .inodes_used = 1, .limits = .{ .bytes_soft = 8192, .bytes_hard = 16384 } };
    const row_soft: Row = .{ .qtype = .project, .id = 42, .has_limit = true, .bytes_used = 10000, .inodes_used = 2, .limits = .{ .bytes_soft = 8192, .bytes_hard = 16384 } };
    const row_hard: Row = .{ .qtype = .project, .id = 43, .has_limit = true, .bytes_used = 20000, .inodes_used = 5, .limits = .{ .bytes_soft = 8192, .bytes_hard = 16384 } };
    const row_usage: Row = .{ .qtype = .group, .id = 100, .has_limit = false, .bytes_used = 4096, .inodes_used = 1, .limits = .zero };

    try testing.expect(!(ReportFilter{ .over_soft = true }).matches(row_ok));
    try testing.expect((ReportFilter{ .over_soft = true }).matches(row_soft));
    try testing.expect((ReportFilter{ .over_hard = true }).matches(row_hard));
    try testing.expect(!(ReportFilter{ .over_hard = true }).matches(row_soft));
    try testing.expect((ReportFilter{ .over_only = true }).matches(row_soft));
    try testing.expect((ReportFilter{ .over_only = true }).matches(row_hard));
    try testing.expect(!(ReportFilter{ .limits_only = true }).matches(row_usage));
    try testing.expect((ReportFilter{ .filter_type = .project }).matches(row_soft));
    try testing.expect(!(ReportFilter{ .filter_type = .user }).matches(row_soft));

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeRowJson(&out.writer, row_hard);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"over_hard_bytes\":true") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"type\":\"project\"") != null);
}
