//! `squeezefs df [--json] <sqmeta uri|mountpoint>` (charter §8; `docs/
//! porting/stats_cli.md` §4.6, §7 Q10): the set's space, OFFLINE and O(1) in
//! files — never an inode-tree walk. Read-only beside a live daemon (every
//! unit read is whole-sector and checksummed; the trees at the newest
//! CHECKPOINT, which the report names).
//!
//!   capacity = Σ (capacity_blocks − 1) × block over the non-retired data
//!              volumes (block 0 is the reserved signature region; the set's
//!              capacity IS its devices' — no quota, charter §8 thin
//!              provisioning is a by-design exception);
//!   used     = the DURABLE reference census: distinct referenced blocks per
//!              volume × block (`status.readRefCensus`, one kind-pure range
//!              per volume);
//!   avail    = capacity − used;
//!   inodes   = `INO_SPACE` total; `used` the minted watermark (+ the root)
//!              as the checkpoint recorded it — the live population needs
//!              the mount's destroy tally (`statfs` reports it live).
//!
//! The META volume table: size, the KV heap, its durable bitmap population
//! (`heap_used + heap_free == heap`, pinned) and `next_ino`. Linux only.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const cli = @import("cli.zig");
const args = @import("args.zig");
const uri = @import("uri.zig");
const target = @import("target.zig");
const status = @import("status.zig");
const superblock = @import("../meta/superblock.zig");
const ledger = @import("../meta/ledger.zig");
const inos = @import("../meta/inos.zig");
const set_config = @import("../data/set_config.zig");
const uring_fs = @import("../io/uring_fs.zig");
const derive = @import("../core/derive.zig");
const kv_fs = @import("../fuse/handler/kv_fs.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("cli/df is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

pub const MetaRow = struct {
    path: []const u8,
    size_bytes: u64,
    kv_heap_bytes: u64,
    kv_heap_used_bytes: u64,
    next_ino: u64,
    checkpoint_seq: u64,

    pub fn heapFree(self: MetaRow) u64 {
        return self.kv_heap_bytes - self.kv_heap_used_bytes;
    }
};

pub const DataRow = struct {
    vol_tag: u64,
    uri: []const u8,
    size_bytes: u64,
    capacity_bytes: u64,
    allocated_bytes: u64,

    pub fn freeBytes(self: DataRow) u64 {
        return self.capacity_bytes -| self.allocated_bytes;
    }
};

/// IEC binary unit step (1 KiB = 1024 B) and fixed-point decimal display scales
/// (tenths for `x.y` formatting, thousandths for rounded 0.1% percentages, and
/// 3-digit comma groups).
const iec_step: u128 = 1024;
const tenth_scale: u128 = 10;
const iec_carry_tenths: u128 = iec_step * tenth_scale;
const pct_tenths_scale: u128 = 1000;
const comma_group_digits: usize = 3;

fn fmtBytes(buf: *[16]u8, bytes: u64) []const u8 {
    if (bytes < iec_step) return std.fmt.bufPrint(buf, "{d} B", .{bytes}) catch "?";
    const units = [_][]const u8{ "KiB", "MiB", "GiB", "TiB", "PiB" };
    var idx: usize = 0;
    var unit: u128 = iec_step;
    while (idx + 1 < units.len and @as(u128, bytes) >= unit * iec_step) : (idx += 1) {
        unit *= iec_step;
    }
    var tenths: u128 = (@as(u128, bytes) * tenth_scale + unit / 2) / unit;
    if (tenths >= iec_carry_tenths and idx + 1 < units.len) {
        idx += 1;
        unit *= iec_step;
        tenths = (@as(u128, bytes) * tenth_scale + unit / 2) / unit;
    }
    return std.fmt.bufPrint(buf, "{d}.{d} {s}", .{ @as(u64, @intCast(tenths / tenth_scale)), @as(u64, @intCast(tenths % tenth_scale)), units[idx] }) catch "?";
}

fn fmtPct(buf: *[8]u8, n: u64, d: u64) []const u8 {
    const tenths: u64 = if (d == 0) 0 else @intCast((@as(u128, n) * pct_tenths_scale + d / 2) / d);
    return std.fmt.bufPrint(buf, "{d}.{d}%", .{ tenths / @as(u64, tenth_scale), tenths % @as(u64, tenth_scale) }) catch "?";
}

fn fmtCommas(buf: *[32]u8, n: u64) []const u8 {
    var raw: [24]u8 = undefined;
    const digits = std.fmt.bufPrint(&raw, "{d}", .{n}) catch return "?";
    var out_i: usize = 0;
    for (digits, 0..) |ch, i| {
        const rem = digits.len - i;
        if (i != 0 and rem % comma_group_digits == 0) {
            buf[out_i] = ',';
            out_i += 1;
        }
        buf[out_i] = ch;
        out_i += 1;
    }
    return buf[0..out_i];
}

pub const Report = struct {
    block_size: u64,
    capacity_bytes: u64,
    used_bytes: u64,
    inodes_total: u64,
    inodes_used: u64,
    meta: []const MetaRow,
    data: []const DataRow,

    pub fn freeBytes(self: Report) u64 {
        return self.capacity_bytes -| self.used_bytes;
    }

    /// `{block_size, capacity_bytes, used_bytes, free_bytes, inodes{total,
    /// used, free}, data_volumes[{path, size_bytes, allocated_bytes}],
    /// meta_volumes[{path, size_bytes, kv_heap_bytes, kv_heap_free_bytes,
    /// kv_heap_used_bytes, next_ino}]}` — the reference's key set, pinned.
    pub fn writeJson(self: Report, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{{\"block_size\":{d},\"capacity_bytes\":{d},\"used_bytes\":{d},\"free_bytes\":{d},\"inodes\":{{\"total\":{d},\"used\":{d},\"free\":{d}}},\"data_volumes\":[", .{ self.block_size, self.capacity_bytes, self.used_bytes, self.freeBytes(), self.inodes_total, self.inodes_used, self.inodes_total -| self.inodes_used });
        for (self.data, 0..) |d, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{{\"vol_tag\":\"vol-{x:0>16}\",\"path\":\"{s}\",\"size_bytes\":{d},\"capacity_bytes\":{d},\"allocated_bytes\":{d}}}", .{ d.vol_tag, d.uri, d.size_bytes, d.capacity_bytes, d.allocated_bytes });
        }
        try w.writeAll("],\"meta_volumes\":[");
        for (self.meta, 0..) |m, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{{\"path\":\"{s}\",\"size_bytes\":{d},\"kv_heap_bytes\":{d},\"kv_heap_free_bytes\":{d},\"kv_heap_used_bytes\":{d},\"next_ino\":{d},\"checkpoint_seq\":{d}}}", .{ m.path, m.size_bytes, m.kv_heap_bytes, m.heapFree(), m.kv_heap_used_bytes, m.next_ino, m.checkpoint_seq });
        }
        try w.writeAll("]}\n");
    }

    pub fn writeText(self: Report, w: *Io.Writer) Io.Writer.Error!void {
        var b1: [16]u8 = undefined;
        var b2: [16]u8 = undefined;
        var b3: [16]u8 = undefined;
        var b4: [16]u8 = undefined;
        var p1: [8]u8 = undefined;

        // 1. Metadata volumes (MDT) first, matching `squeezefs status`.
        var meta_heap_total: u64 = 0;
        var meta_heap_used: u64 = 0;
        for (self.meta) |m| {
            meta_heap_total +|= m.kv_heap_bytes;
            meta_heap_used +|= m.kv_heap_used_bytes;
        }
        const meta_heap_avail = meta_heap_total -| meta_heap_used;
        try w.print("metadata volumes (MDT): {d} volume(s), {s} / {s} ({s}) heap used, {s} avail\n", .{
            self.meta.len,
            fmtBytes(&b1, meta_heap_used),
            fmtBytes(&b2, meta_heap_total),
            fmtPct(&p1, meta_heap_used, meta_heap_total),
            fmtBytes(&b3, meta_heap_avail),
        });
        if (self.meta.len > 0) {
            try w.print("  {s:<7}  {s:>9}  {s:>9}  {s:>9}  {s:>9}  {s:>6}  {s:<11}  {s}\n", .{ "MDT", "SIZE", "HEAP", "USED", "AVAIL", "USE%", "CHECKPOINT", "PATH" });
            for (self.meta, 0..) |m, i| {
                var id_buf: [16]u8 = undefined;
                var seq_buf: [24]u8 = undefined;
                const mdt_id = std.fmt.bufPrint(&id_buf, "mdt {d}", .{i}) catch "mdt ?";
                const seq_s = std.fmt.bufPrint(&seq_buf, "seq {d}", .{m.checkpoint_seq}) catch "seq ?";
                try w.print("  {s:<7}  {s:>9}  {s:>9}  {s:>9}  {s:>9}  {s:>6}  {s:<11}  {s}\n", .{
                    mdt_id,
                    fmtBytes(&b1, m.size_bytes),
                    fmtBytes(&b2, m.kv_heap_bytes),
                    fmtBytes(&b3, m.kv_heap_used_bytes),
                    fmtBytes(&b4, m.heapFree()),
                    fmtPct(&p1, m.kv_heap_used_bytes, m.kv_heap_bytes),
                    seq_s,
                    m.path,
                });
            }
        }

        // 2. Data volumes (OST) second.
        try w.writeByte('\n');
        if (self.data.len == 0) {
            try w.writeAll("data volumes (OST): none\n");
        } else {
            try w.print("data volumes (OST): {d} volume(s), {s} / {s} ({s}) used, {s} avail (block {s})\n", .{
                self.data.len,
                fmtBytes(&b1, self.used_bytes),
                fmtBytes(&b2, self.capacity_bytes),
                fmtPct(&p1, self.used_bytes, self.capacity_bytes),
                fmtBytes(&b3, self.freeBytes()),
                fmtBytes(&b4, self.block_size),
            });
            try w.print("  {s:<7}  {s:<20}  {s:>9}  {s:>9}  {s:>9}  {s:>9}  {s:>6}  {s}\n", .{ "OST", "VOLUME", "SIZE", "CAPACITY", "USED", "AVAIL", "USE%", "PATH" });
            for (self.data, 0..) |d, i| {
                var id_buf: [16]u8 = undefined;
                var tag_buf: [24]u8 = undefined;
                const ost_id = std.fmt.bufPrint(&id_buf, "ost {d}", .{i}) catch "ost ?";
                const vol_s = std.fmt.bufPrint(&tag_buf, "vol-{x:0>16}", .{d.vol_tag}) catch "vol-?";
                try w.print("  {s:<7}  {s:<20}  {s:>9}  {s:>9}  {s:>9}  {s:>9}  {s:>6}  {s}\n", .{
                    ost_id,
                    vol_s,
                    fmtBytes(&b1, d.size_bytes),
                    fmtBytes(&b2, d.capacity_bytes),
                    fmtBytes(&b3, d.allocated_bytes),
                    fmtBytes(&b4, d.freeBytes()),
                    fmtPct(&p1, d.allocated_bytes, d.capacity_bytes),
                    d.uri,
                });
            }
        }

        // 3. Inodes footer.
        try w.writeByte('\n');
        var c1: [32]u8 = undefined;
        var c2: [32]u8 = undefined;
        var c3: [32]u8 = undefined;
        try w.print("inodes: {s} minted, {s} free (of {s})\n", .{
            fmtCommas(&c1, self.inodes_used),
            fmtCommas(&c2, self.inodes_total -| self.inodes_used),
            fmtCommas(&c3, self.inodes_total),
        });
    }
};

const MetaProbe = struct {
    path: []const u8,
    sb: superblock.Superblock,
    rec: ledger.LedgerRecord,
};

pub fn run(p: cli.Process, d: args.Df) u8 {
    var resolved = target.resolve(p.gpa, p.io, d.target) catch |e| {
        target.writeRefusal(p.stderr, "df", d.target, e) catch {};
        return cli.exit_failed;
    };
    defer resolved.deinit(p.gpa);
    var members: [uri.MAX_MEMBERS][]const u8 = undefined;
    var udiag: uri.Refusal = undefined;
    const meta = uri.parse(.meta, resolved.meta_uri, &members, &udiag) catch {
        p.stderr.print("squeezefs df: {f}\n", .{udiag}) catch {};
        return cli.exit_usage;
    };
    const pool = uring_fs.Pool.init(p.gpa, uring_fs.Config.resolve(p.env, derive.facts())) catch |e| {
        p.stderr.print("squeezefs df: io pool init failed ({s})\n", .{@errorName(e)}) catch {};
        return cli.exit_failed;
    };
    defer pool.deinit();
    var meta_rows: std.ArrayList(MetaRow) = .empty;
    defer meta_rows.deinit(p.gpa);
    var data_rows: std.ArrayList(DataRow) = .empty;
    defer data_rows.deinit(p.gpa);
    var probed: std.ArrayList(MetaProbe) = .empty;
    defer {
        for (probed.items) |*mp| mp.rec.deinit(p.gpa);
        probed.deinit(p.gpa);
    }
    var cfg: ?set_config.Config = null;
    defer if (cfg) |*c| c.deinit(p.gpa);
    var inodes_used: u64 = inos.ROOT_INO;
    var block_size: u64 = 0;

    // 1. Probe every metadata volume and read member 0's set_config.
    for (meta.paths) |path| {
        var reason_buf: [512]u8 = undefined;
        const snap = status.classify(p.gpa, p.env, pool, path, &reason_buf) catch |e| {
            p.stderr.print("squeezefs df: cannot read {s}: {s}\n", .{ path, @errorName(e) }) catch {};
            return cli.exit_failed;
        };
        const sb = snap.sb orelse {
            p.stderr.print("squeezefs df: {s} is not a formatted v{d} metadata volume — volume not formatted\n", .{ path, superblock.version_v5 }) catch {};
            return cli.exit_failed;
        };
        var rec = (status.newestLedger(p.gpa, p.env, pool, path, sb) catch |e| {
            p.stderr.print("squeezefs df: cannot read the ledger of {s}: {s}\n", .{ path, @errorName(e) }) catch {};
            return cli.exit_failed;
        }) orelse {
            p.stderr.print("squeezefs df: {s} has no valid ledger record — corruption\n", .{path}) catch {};
            return cli.exit_failed;
        };
        var rec_owned = true;
        defer if (rec_owned) rec.deinit(p.gpa);
        const heap_used = status.heapUsedBytes(p.gpa, p.env, pool, path, sb) catch |e| {
            p.stderr.print("squeezefs df: cannot read the heap bitmap of {s}: {s}\n", .{ path, @errorName(e) }) catch {};
            return cli.exit_failed;
        };
        meta_rows.append(p.gpa, .{ .path = path, .size_bytes = sb.volume_len, .kv_heap_bytes = sb.heap.len, .kv_heap_used_bytes = heap_used, .next_ino = rec.next_ino, .checkpoint_seq = rec.seq }) catch return cli.exit_failed;
        inodes_used +|= rec.next_ino -| inos.LOCAL_INO_BASE;
        if (cfg == null and (meta.paths.len == 1 or rec.membership_stamp.member_position == 0)) {
            var cfg_reason: [512]u8 = undefined;
            const read = status.readSetConfig(p.gpa, p.io, p.env, pool, path, sb, &rec, &cfg_reason) catch |e| {
                p.stderr.print("squeezefs df: cannot read the control tree of {s}: {s}\n", .{ path, @errorName(e) }) catch {};
                return cli.exit_failed;
            };
            switch (read) {
                .absent => {
                    p.stderr.print("squeezefs df: {s} carries no set_config record — volume not formatted as member 0 of a set\n", .{path}) catch {};
                    return cli.exit_failed;
                },
                .refused => |why| {
                    p.stderr.print("squeezefs df: {s}: set config refused: {s}\n", .{ path, why }) catch {};
                    return cli.exit_failed;
                },
                .config => |c| cfg = c,
            }
            block_size = cfg.?.block_size;
        }
        probed.append(p.gpa, .{ .path = path, .sb = sb, .rec = rec }) catch return cli.exit_failed;
        rec_owned = false;
    }
    const conf = &(cfg orelse {
        p.stderr.writeAll("squeezefs df: no member 0 in the metadata URI — cannot read set_config\n") catch {};
        return cli.exit_failed;
    });

    // 2. Initialize data rows and sum durable reference censuses across ALL MDTs.
    for (conf.data) |dv| {
        if (dv.state == .retired) continue;
        data_rows.append(p.gpa, .{ .vol_tag = dv.vol_tag, .uri = dv.uri, .size_bytes = dv.volume_len, .capacity_bytes = (dv.capacity_blocks -| 1) * block_size, .allocated_bytes = 0 }) catch return cli.exit_failed;
    }
    if (conf.data.len != 0) {
        var seen_blocks: status.SeenBlocks = .empty;
        defer seen_blocks.deinit(p.gpa);
        for (probed.items) |*mp| {
            var census: std.ArrayList(status.VolCensus) = .empty;
            defer census.deinit(p.gpa);
            status.readRefCensusWithSeen(p.gpa, p.io, p.env, pool, mp.path, mp.sb, &mp.rec, conf, &seen_blocks, &census) catch |e| {
                p.stderr.print("squeezefs df: cannot read the reference census of {s}: {s}\n", .{ mp.path, @errorName(e) }) catch {};
                return cli.exit_failed;
            };
            for (census.items) |vc| {
                for (data_rows.items) |*dr| if (dr.vol_tag == vc.vol_tag) {
                    dr.allocated_bytes +|= vc.blocks * block_size;
                    break;
                };
            }
        }
    }
    var capacity: u64 = 0;
    var used: u64 = 0;
    for (data_rows.items) |r| {
        capacity += r.capacity_bytes;
        used += r.allocated_bytes;
    }
    const report: Report = .{ .block_size = block_size, .capacity_bytes = capacity, .used_bytes = used, .inodes_total = kv_fs.INO_SPACE, .inodes_used = inodes_used, .meta = meta_rows.items, .data = data_rows.items };
    (if (d.json) report.writeJson(p.stdout) else report.writeText(p.stdout)) catch return cli.exit_failed;
    p.stdout.flush() catch {};
    return cli.exit_ok;
}

const testing = std.testing;

test "the df report: the JSON key set is pinned, heap_used + heap_free == heap, free = capacity − used, inodes free = space − used; the text names capacity/used/free" {
    const meta_rows = [_]MetaRow{.{ .path = "/dev/m", .size_bytes = 1 << 30, .kv_heap_bytes = 900 << 20, .kv_heap_used_bytes = 100 << 20, .next_ino = 42, .checkpoint_seq = 9 }};
    const data_rows = [_]DataRow{.{ .vol_tag = 0xfeed, .uri = "/dev/d0", .size_bytes = 2 << 30, .capacity_bytes = 508 << 20, .allocated_bytes = 12 << 20 }};
    const r: Report = .{ .block_size = 4 << 20, .capacity_bytes = 508 << 20, .used_bytes = 12 << 20, .inodes_total = kv_fs.INO_SPACE, .inodes_used = 41, .meta = &meta_rows, .data = &data_rows };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try r.writeJson(&out.writer);
    const text = out.written();
    for ([_][]const u8{ "\"block_size\":4194304", "\"capacity_bytes\":532676608", "\"used_bytes\":12582912", "\"free_bytes\":520093696", "\"inodes\":{\"total\":72057594037927936,\"used\":41,\"free\":72057594037927895}", "\"data_volumes\":[{\"vol_tag\":\"vol-000000000000feed\",\"path\":\"/dev/d0\",\"size_bytes\":2147483648,\"capacity_bytes\":532676608,\"allocated_bytes\":12582912}]", "\"meta_volumes\":[{\"path\":\"/dev/m\",\"size_bytes\":1073741824,\"kv_heap_bytes\":943718400,\"kv_heap_free_bytes\":838860800,\"kv_heap_used_bytes\":104857600,\"next_ino\":42,\"checkpoint_seq\":9}]" }) |needle| {
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("\n--- missing {s} in {s} ---\n", .{ needle, text });
            return error.TestExpectedNeedle;
        }
    }
    try testing.expectEqual(meta_rows[0].kv_heap_bytes, meta_rows[0].heapFree() + meta_rows[0].kv_heap_used_bytes);
    out.clearRetainingCapacity();
    try r.writeText(&out.writer);
    const txt = out.written();
    const meta_pos = std.mem.indexOf(u8, txt, "metadata volumes (MDT): 1 volume(s), 100.0 MiB / 900.0 MiB (11.1%) heap used, 800.0 MiB avail\n") orelse return error.TestExpectedNeedle;
    const data_pos = std.mem.indexOf(u8, txt, "data volumes (OST): 1 volume(s), 12.0 MiB / 508.0 MiB (2.4%) used, 496.0 MiB avail (block 4.0 MiB)\n") orelse return error.TestExpectedNeedle;
    const ino_pos = std.mem.indexOf(u8, txt, "inodes: 41 minted, 72,057,594,037,927,895 free (of 72,057,594,037,927,936)\n") orelse return error.TestExpectedNeedle;
    // Metadata precedes data, matching `squeezefs status`.
    try testing.expect(meta_pos < data_pos and data_pos < ino_pos);
    try testing.expect(std.mem.indexOf(u8, txt, "mdt 0") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "ost 0") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "vol-000000000000feed") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "/dev/m") != null);
    try testing.expect(std.mem.indexOf(u8, txt, "/dev/d0") != null);
}
