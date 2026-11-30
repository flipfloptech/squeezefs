//! The REAL NVMe Persistent Reservation legs (charter §5.5 "Fencing",
//! §5.7 B1, §8; `docs/porting/ops_nvmet_keys.md` §4): what rung 5 proved
//! on the fake, proven here on the kernel target — nvmet-loop and
//! nvmet-tcp — through the product's own primitive (`pr.Client` over
//! `pr_linux.Device`, `IORING_OP_URING_CMD` on `/dev/ngXnY`) and the
//! product's own writer (`uring_fs`, O_DIRECT on `/dev/nvmeXnY`): the
//! RESCAP byte, EDS-first with the short form's device status pinned, the
//! register fast path, the SPEC-STRICT conflict that makes the ladder's
//! "unregister only OWN stale keys" arm fire for real (a different key
//! under the same host identity — nvmet's `pr.c` conflicts), the
//! two-identity Write Exclusive fence as a DEVICE REJECTION (`-EBADE` on
//! the write CQE), WERO (rtype 3) with a registrant writing and an
//! unregistered one refused (the `fencing.zig` binding:
//! `acquireManagerHold` + `joinAsRegistrant` on two real associations), the
//! HOLDER's preempt of a registrant's key (a no-op under WERO on nvmet 7.3,
//! the victim unregistered with the hold kept under rtype 5 — decision 0003
//! §DF), `preempt_and_abort` as a plain preempt,
//! release + unregister = zero residue, and the shared-identity probe; the
//! successor's preempt-all (decision 0004 §2.2: P6 unreserved, P4 under
//! WEAR, P8, P3; P7 under Write Exclusive), THE CANARY (a non-holder
//! registrant's All Registrants acquire conflicts — KD22), the drain
//! barrier's answers (P15) and a victim's write storm across 50
//! preempt-alls (P9a, P9c counted). The verb
//! `nvmeof resv-report <dev> [--json] [--pr-matrix --peer <dev> [--force]]`
//! runs them so the fidelity tier needs no nvme-cli (quirk Q14).

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const log = @import("../../core/log.zig");
const clock = @import("../../core/clock.zig");
const futex = @import("../../sync/futex.zig");
const uring_fs = @import("../../io/uring_fs.zig");
const nvme = @import("../../meta/guard/nvme_cmd.zig");
const pr = @import("../../meta/guard/pr.zig");
const pr_linux = @import("../../meta/guard/pr_linux.zig");
const fencing = @import("../../meta/sym/membership/fencing.zig");
const initiator = @import("initiator.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("ops/nvmet/pr_legs is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

/// RESCAP bit 1: Write Exclusive supported (NVMe Base §5.x Identify NS).
pub const RESCAP_WRITE_EXCLUSIVE: u8 = 1 << 1;
/// RESCAP bit 3: Write Exclusive — Registrants Only supported.
pub const RESCAP_WERO: u8 = 1 << 3;

/// The keys the matrix uses: distinct from any writer's `claim.prKey`.
pub const key_a1: u64 = 0xA1A1_A1A1_0000_0001;
pub const key_a2: u64 = 0xA1A1_A1A1_0000_0002;
pub const key_b1: u64 = 0xB1B1_B1B1_0000_0001;

/// A 4 KiB O_DIRECT write at offset 0 through the product's io_uring file
/// layer on the BLOCK node: the fence arrives on the write CQE.
pub const PROBE_WRITE_LEN: usize = 4096;

/// Open the namespace the way the guard does: a block node resolves to
/// its char twin; a `/dev/ngXnY` is mapped to its block node first.
pub fn resolve(gpa: Allocator, path: []const u8) pr_linux.Resolved {
    const base = std.fs.path.basename(path);
    if (std.mem.startsWith(u8, base, "ng")) {
        var bp: [48]u8 = undefined;
        const block = std.fmt.bufPrint(&bp, "/dev/nvme{s}", .{base[2..]}) catch return .{ .none = .not_nvme_namespace };
        return pr_linux.resolve(gpa, block);
    }
    return pr_linux.resolve(gpa, path);
}

/// `nvmeof resv-report <dev> [--json]`.
pub fn resvReport(gpa: Allocator, path: []const u8, json: bool, out: *Io.Writer, err: *Io.Writer) u8 {
    const r = resolve(gpa, path);
    const dev = switch (r) {
        .none => |why| {
            err.print("squeezefs nvmeof resv-report: {s} is not an NVMe namespace with a generic char node ({s}) — a file-backed or loop volume has no Persistent Reservations to report\n", .{ path, @tagName(why) }) catch {};
            err.flush() catch {};
            return 1;
        },
        .device => |d| d,
    };
    defer dev.deinit();
    var client = pr.Client.init(gpa, dev.face(), dev.nsid, 0) catch {
        err.writeAll("squeezefs nvmeof resv-report: out of memory\n") catch {};
        return 1;
    };
    defer client.deinit();
    const rescap = client.probeRescap() catch |e| {
        var buf: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        client.writeError(&w, e) catch {};
        err.print("squeezefs nvmeof resv-report: Identify failed on /dev/{s}: {s}\n", .{ dev.nodeName(), w.buffered() }) catch {};
        err.flush() catch {};
        return 1;
    };
    var rep = client.report() catch |e| {
        var buf: [128]u8 = undefined;
        var w: Io.Writer = .fixed(&buf);
        client.writeError(&w, e) catch {};
        err.print("squeezefs nvmeof resv-report: Reservation Report failed on /dev/{s}: {s}\n", .{ dev.nodeName(), w.buffered() }) catch {};
        err.flush() catch {};
        return 1;
    };
    defer rep.deinit(gpa);
    writeReport(out, path, dev.nodeName(), dev.nsid, rescap, &client, &rep, json) catch {};
    out.flush() catch {};
    return 0;
}

fn writeReport(w: *Io.Writer, path: []const u8, ng: []const u8, nsid: u32, rescap: u8, client: *const pr.Client, rep: *const nvme.Report, json: bool) Io.Writer.Error!void {
    if (json) {
        try w.print("{{\"device\":\"{s}\",\"char\":\"/dev/{s}\",\"nsid\":{d},\"rescap\":{d},\"regctl\":{d},\"report_bytes\":{d},\"rtype\":{d},\"wero\":{},\"ptpls\":{d},\"generation\":{d},\"registrant_cap\":{d},\"holder_key\":", .{ path, ng, nsid, rescap, rep.regctl, client.report_bytes, rep.rtype, rep.rtype == nvme.RTYPE_WERO, rep.ptpls, rep.generation, client.cap.effective(null) });
        if (rep.holder()) |h| try w.print("\"{x:0>16}\"", .{h}) else try w.writeAll("null");
        try w.writeAll(",\"registrants\":[");
        for (rep.registrants, 0..) |r, i| {
            if (i != 0) try w.writeByte(',');
            try w.print("{{\"cntlid\":{d},\"rkey\":\"{x:0>16}\",\"host_id\":\"{x}\",\"holds_reservation\":{}}}", .{ r.cntlid, r.rkey, &r.host_id, r.holds });
        }
        try w.writeAll("]}\n");
        return;
    }
    try w.print("{s} (/dev/{s}, nsid {d}): RESCAP 0x{x:0>2} (PTPL {s}, WE {s}, WERO {s})\n  rtype {d}{s}; regctl {d}; report {d} B; ptpls {d}; generation {d}; registrant cap {d}\n  holder ", .{ path, ng, nsid, rescap, if (rescap & nvme.RESCAP_PTPL != 0) "yes" else "no", if (rescap & RESCAP_WRITE_EXCLUSIVE != 0) "yes" else "no", if (rescap & RESCAP_WERO != 0) "yes" else "no", rep.rtype, if (rep.rtype == nvme.RTYPE_WERO) " (WERO)" else if (rep.rtype == nvme.RTYPE_WRITE_EXCLUSIVE) " (Write Exclusive)" else "", rep.regctl, client.report_bytes, rep.ptpls, rep.generation, client.cap.effective(null) });
    if (rep.holder()) |h| try w.print("{x:0>16}\n", .{h}) else try w.writeAll("none\n");
    for (rep.registrants) |r| try w.print("  registrant cntlid {d} rkey {x:0>16} host_id {x}{s}\n", .{ r.cntlid, r.rkey, &r.host_id, if (r.holds) " (holds)" else "" });
}

// ---------------------------------------------------------------------------
// The matrix.
// ---------------------------------------------------------------------------

pub const Leg = enum {
    rescap,
    eds_first,
    register_idempotent,
    spec_strict_ladder,
    two_identity_we_fence,
    wero_rtype3,
    holder_preempt,
    preempt_and_abort,
    release_zero_residue,
    shared_identity,
    preempt_all,
    preempt_all_single_holder,
    all_registrants_acquire_canary,
    drain_barrier,
    preempt_all_write_storm,
};

pub const LegResult = struct {
    leg: Leg,
    ok: bool,
    detail_buf: [256]u8 = undefined,
    detail_len: usize = 0,

    pub fn detail(self: *const LegResult) []const u8 {
        return self.detail_buf[0..self.detail_len];
    }
};

/// Two associations to ONE namespace under DISTINCT host identities: A
/// (block + char) and B (block + char), plus the pool the probe writes
/// ride and the env the O_DIRECT registration reads.
pub const Pair = struct {
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    pool: *uring_fs.Pool,
    a_block: []const u8,
    b_block: []const u8,
    a: *pr.Client,
    b: *pr.Client,
    /// A second client on A's association (the shared-identity probe).
    a_twin: *pr.Client,
    dev_a: *pr_linux.Device,
    dev_b: *pr_linux.Device,
    buf: uring_fs.AlignedBuf,

    pub fn open(gpa: Allocator, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, a_block: []const u8, b_block: []const u8) !Pair {
        const dev_a = switch (pr_linux.resolve(gpa, a_block)) {
            .device => |d| d,
            .none => return error.NotAnNvmeNamespace,
        };
        errdefer dev_a.deinit();
        const dev_b = switch (pr_linux.resolve(gpa, b_block)) {
            .device => |d| d,
            .none => return error.NotAnNvmeNamespace,
        };
        errdefer dev_b.deinit();
        const a = try gpa.create(pr.Client);
        errdefer gpa.destroy(a);
        a.* = try pr.Client.init(gpa, dev_a.face(), dev_a.nsid, key_a1);
        errdefer a.deinit();
        const b = try gpa.create(pr.Client);
        errdefer gpa.destroy(b);
        b.* = try pr.Client.init(gpa, dev_b.face(), dev_b.nsid, key_b1);
        errdefer b.deinit();
        const twin = try gpa.create(pr.Client);
        errdefer gpa.destroy(twin);
        twin.* = try pr.Client.init(gpa, dev_a.face(), dev_a.nsid, key_a2);
        errdefer twin.deinit();
        // The block nodes under the O_DIRECT posture (the data plane's).
        _ = uring_fs.registerMetaDevice(gpa, env, a_block) catch return error.DirectOpenRefused;
        _ = uring_fs.registerMetaDevice(gpa, env, b_block) catch return error.DirectOpenRefused;
        var buf = try uring_fs.AlignedBuf.zeroed(gpa, PROBE_WRITE_LEN, 4096);
        errdefer buf.deinit();
        @memset(buf.bytes, 0x5a);
        return .{ .gpa = gpa, .env = env, .pool = pool, .a_block = a_block, .b_block = b_block, .a = a, .b = b, .a_twin = twin, .dev_a = dev_a, .dev_b = dev_b, .buf = buf };
    }

    pub fn close(self: *Pair) void {
        self.buf.deinit();
        self.a_twin.deinit();
        self.gpa.destroy(self.a_twin);
        self.a.deinit();
        self.gpa.destroy(self.a);
        self.b.deinit();
        self.gpa.destroy(self.b);
        self.dev_a.deinit();
        self.dev_b.deinit();
    }

    /// Best-effort zero residue: every client releases and unregisters.
    pub fn reset(self: *Pair) void {
        for ([_]*pr.Client{ self.a, self.a_twin, self.b }) |c| {
            c.rtype = nvme.RTYPE_WRITE_EXCLUSIVE;
            c.release() catch {};
            c.rtype = nvme.RTYPE_WERO;
            c.release() catch {};
            c.rtype = nvme.RTYPE_WEAR;
            c.release() catch {};
            c.rtype = nvme.RTYPE_WRITE_EXCLUSIVE;
        }
    }

    /// One 4 KiB O_DIRECT write at offset 0 through the block node.
    pub fn write(self: *Pair, block: []const u8) uring_fs.Error!void {
        return self.pool.writeAt(block, 0, self.buf.bytes);
    }

    pub fn regctl(self: *Pair) !u16 {
        var rep = try self.a.report();
        rep.deinit(self.gpa);
        return self.a.regctl;
    }
};

fn set(r: *LegResult, ok: bool, comptime fmt: []const u8, args: anytype) void {
    r.ok = ok;
    const d = std.fmt.bufPrint(&r.detail_buf, fmt, args) catch &r.detail_buf;
    r.detail_len = d.len;
}

fn errName(e: anyerror) []const u8 {
    return @errorName(e);
}

pub fn legRescap(p: *Pair, r: *LegResult) void {
    const rescap = p.a.probeRescap() catch |e| return set(r, false, "Identify failed: {s}", .{errName(e)});
    _ = p.b.probeRescap() catch {};
    _ = p.a_twin.probeRescap() catch {};
    const we = rescap & RESCAP_WRITE_EXCLUSIVE != 0;
    const ptpl = rescap & nvme.RESCAP_PTPL != 0;
    set(r, rescap != 0 and we and !ptpl, "RESCAP 0x{x:0>2}: WE {s}, WERO {s}, PTPL {s} (nvmet advertises none — the heartbeat re-check is the heal)", .{ rescap, if (we) "yes" else "NO", if (rescap & RESCAP_WERO != 0) "yes" else "no", if (ptpl) "YES" else "no" });
}

pub fn legEdsFirst(p: *Pair, r: *LegResult) void {
    var rep = p.a.report() catch |e| return set(r, false, "extended report failed: {s}", .{errName(e)});
    defer rep.deinit(p.gpa);
    if (!rep.extended) return set(r, false, "the report fell back to the short form", .{});
    // The short form against a fabrics association: a device status, not
    // success (nvmet answers Host Identifier Inconsistent Format, SC 0x18).
    var short: [nvme.REPORT_HEADER_SHORT]u8 = undefined;
    const cmd = nvme.reservationReport(p.a.nsid, &short, false);
    const c = p.a.ns.issue(p.a.ns.ctx, .io, &cmd) catch |e| return set(r, false, "short-form report transport error: {s}", .{errName(e)});
    set(r, c.status != nvme.STATUS_SUCCESS, "extended report {d} B decoded; the short form answered status 0x{x:0>3} ({s})", .{ p.a.report_bytes, c.status, if (c.status == nvme.SC_HOSTID_INCONSISTENT) "Host Identifier Inconsistent Format" else "a device status" });
}

pub fn legRegisterIdempotent(p: *Pair, r: *LegResult) void {
    const first = p.a.registerLadder() catch |e| return set(r, false, "register failed: {s}", .{errName(e)});
    if (first != .registered) return set(r, false, "a fresh namespace's register took the ladder's recovery arm", .{});
    p.a.register() catch |e| return set(r, false, "the same-key re-register failed: {s}", .{errName(e)});
    const n = p.regctl() catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    set(r, n == 1, "register fast path; a second same-key register is idempotent; regctl {d}", .{n});
}

pub fn legSpecStrictLadder(p: *Pair, r: *LegResult) void {
    // A's incarnation 1 (key a1) registered and holding; incarnation 2
    // (key a2, SAME host identity) registers: nvmet conflicts, the ladder
    // reads FID 0x81 + the report and unregisters ONLY a1.
    _ = p.a.registerLadder() catch |e| return set(r, false, "a1 register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a1 acquire failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b1 register failed: {s}", .{errName(e)});
    if (p.a_twin.register()) |_| {
        return set(r, false, "a2's plain register SUCCEEDED: this target is lenient, not spec-strict", .{});
    } else |e| switch (e) {
        error.ReservationConflict => {},
        else => return set(r, false, "a2's plain register answered {s}, not a conflict", .{errName(e)}),
    }
    const out = p.a_twin.registerLadder() catch |e| return set(r, false, "a2's ladder failed: {s}", .{errName(e)});
    const n = p.regctl() catch 0;
    var rep = p.a_twin.report() catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    defer rep.deinit(p.gpa);
    var b_still = false;
    var a1_gone = true;
    for (rep.registrants) |reg| {
        if (reg.rkey == key_b1) b_still = true;
        if (reg.rkey == key_a1) a1_gone = false;
    }
    set(r, out == .recovered_own_stale and out.recovered_own_stale == 1 and b_still and a1_gone and p.a_twin.stats.own_stale_recoveries == 1, "a2's plain register conflicted (0x83); the ladder unregistered exactly a1 (own stale) and left b1 (foreign); regctl {d}; pr_own_stale_recoveries {d}", .{ n, p.a_twin.stats.own_stale_recoveries });
}

pub fn legTwoIdentityWeFence(p: *Pair, r: *LegResult) void {
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a acquire failed: {s}", .{errName(e)});
    p.write(p.a_block) catch |e| return set(r, false, "the holder's own write failed: {s}", .{errName(e)});
    // B is NOT registered: a Write Exclusive hold refuses its write at the device.
    const b_fenced = if (p.write(p.b_block)) false else |e| e == error.ReservationConflict;
    if (!b_fenced) return set(r, false, "B's write under A's Write Exclusive hold did not answer ReservationConflict (-EBADE)", .{});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    // Registered but not the holder: WE still refuses B.
    const b_fenced_reg = if (p.write(p.b_block)) false else |e| e == error.ReservationConflict;
    p.b.preempt(key_a1) catch |e| return set(r, false, "b preempt failed: {s}", .{errName(e)});
    p.write(p.b_block) catch |e| return set(r, false, "B's write after the preempt failed: {s}", .{errName(e)});
    const a_fenced = if (p.write(p.a_block)) false else |e| e == error.ReservationConflict;
    const holder = p.b.holder() catch null;
    set(r, b_fenced and b_fenced_reg and a_fenced and holder == key_b1, "B fenced (-EBADE) unregistered and registered under A's WE; B preempted A; B's writes land; A's next write fenced (-EBADE); holder {x:0>16}", .{holder orelse 0});
}

/// The `fencing.zig` binding on two real associations: the manager holds
/// WERO (`acquireManagerHold`), the joiner registers through
/// `joinAsRegistrant` and WRITES; an unregistered association is refused.
pub fn legWeroRtype3(p: *Pair, r: *LegResult) void {
    fencing.acquireManagerHold(p.a) catch |e| return set(r, false, "acquireManagerHold failed: {s}", .{errName(e)});
    const before_join = if (p.write(p.b_block)) false else |e| e == error.ReservationConflict;
    const joined = fencing.joinAsRegistrant(p.b, fencing.declaredRegistrantCap(p.env)) catch |e| return set(r, false, "joinAsRegistrant failed: {s}", .{errName(e)});
    p.write(p.b_block) catch |e| return set(r, false, "the registrant's write under WERO failed: {s}", .{errName(e)});
    var rep = p.a.report() catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    defer rep.deinit(p.gpa);
    // B leaves: its writes are refused again.
    p.b.unregister(key_b1) catch |e| return set(r, false, "b unregister failed: {s}", .{errName(e)});
    const after_leave = if (p.write(p.b_block)) false else |e| e == error.ReservationConflict;
    set(r, rep.rtype == nvme.RTYPE_WERO and joined.regctl == 2 and joined.cap_in_force == 0 and !joined.shared and before_join and after_leave, "rtype {d} (WERO); the registrant joined (regctl {d}, cap {d}) and wrote; unregistered writes refused before the join and after leaving", .{ rep.rtype, joined.regctl, joined.cap_in_force });
}

/// The HOLDER preempts a registrant's key (decision 0003 §DF, the death
/// preempt's shape): under WERO nvmet answers success and keeps the victim
/// registered (`nvmet_pr_preempt`'s `holder == reg` arm only re-types the
/// holder's own hold); under Write Exclusive – All Registrants the victim's
/// registration goes, the reservation (rtype 5) and the holder stay, and
/// the victim's write is refused at the device.
pub fn legHolderPreempt(p: *Pair, r: *LegResult) void {
    p.a.rtype = nvme.RTYPE_WERO;
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a WERO acquire failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    p.a.preemptAndAbort(key_b1) catch |e| return set(r, false, "the WERO holder's preempt failed: {s}", .{errName(e)});
    var wero = p.a.report() catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const wero_kept = wero.registered(key_b1);
    wero.deinit(p.gpa);
    p.reset();
    p.a.rtype = nvme.RTYPE_WEAR;
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a rtype-5 acquire failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    p.a.preemptAndAbort(key_b1) catch |e| return set(r, false, "the All Registrants holder's preempt failed: {s}", .{errName(e)});
    var rep = p.a.report() catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    defer rep.deinit(p.gpa);
    const b_fenced = if (p.write(p.b_block)) false else |e| e == error.ReservationConflict;
    p.write(p.a_block) catch |e| return set(r, false, "the holder's write after its preempt failed: {s}", .{errName(e)});
    set(r, !rep.registered(key_b1) and rep.registered(key_a1) and rep.rtype == nvme.RTYPE_WEAR and rep.regctl == 1 and b_fenced, "WERO: the holder's preempt kept the victim registered ({}, nvmet's holder == reg arm); rtype 5: the victim's registration gone, the hold kept (rtype {d}, regctl {d}), its write refused (-EBADE)", .{ wero_kept, rep.rtype, rep.regctl });
}

pub fn legPreemptAndAbort(p: *Pair, r: *LegResult) void {
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a acquire failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    p.b.preemptAndAbort(key_a1) catch |e| return set(r, false, "preempt-and-abort failed: {s}", .{errName(e)});
    var rep = p.b.report() catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    defer rep.deinit(p.gpa);
    var a_gone = true;
    for (rep.registrants) |reg| if (reg.rkey == key_a1) {
        a_gone = false;
    };
    set(r, a_gone and rep.holder() == key_b1 and rep.rtype == nvme.RTYPE_WRITE_EXCLUSIVE, "executed as a plain preempt on nvmet: the victim's registration is gone, the hold stands under B (rtype {d}, regctl {d})", .{ rep.rtype, rep.regctl });
}

pub fn legReleaseZeroResidue(p: *Pair, r: *LegResult) void {
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a acquire failed: {s}", .{errName(e)});
    p.a.release() catch |e| return set(r, false, "release failed: {s}", .{errName(e)});
    var rep = p.a.report() catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    defer rep.deinit(p.gpa);
    set(r, rep.regctl == 0 and rep.rtype == 0, "release + unregister: regctl {d}, rtype {d}", .{ rep.regctl, rep.rtype });
}

pub fn legSharedIdentity(p: *Pair, r: *LegResult) void {
    // Two clients on ONE association (A) with distinct keys: a lenient
    // path is not available on nvmet (spec-strict), so the second one
    // registers via the ladder (which unregisters the first) — the shared
    // probe reads the OTHER key under our wire host id BEFORE that.
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    const shared = p.a_twin.identityShared() catch |e| return set(r, false, "identityShared failed: {s}", .{errName(e)});
    const not_shared_b = p.b.identityShared() catch |e| return set(r, false, "B identityShared failed: {s}", .{errName(e)});
    set(r, shared and !not_shared_b, "another rkey under OUR wire host id reads shared on A's association ({}), not on B's ({})", .{ shared, not_shared_b });
}

/// One report's facts a leg compares across a command.
const Seen = struct { gen: u32, rtype: u8, regctl: u16, a: bool, b: bool };

fn seen(c: *pr.Client) !Seen {
    var rep = try c.report();
    defer rep.deinit(c.gpa);
    return .{ .gen = rep.generation, .rtype = rep.rtype, .regctl = rep.regctl, .a = rep.registered(key_a1), .b = rep.registered(key_b1) };
}

pub fn wear(p: *Pair) void {
    p.a.rtype = nvme.RTYPE_WEAR;
    p.b.rtype = nvme.RTYPE_WEAR;
    p.a_twin.rtype = nvme.RTYPE_WEAR;
}

/// The successor's takeover command on the real target (decision 0004
/// §2.2, §4.2): P6 — an unreserved namespace's preempt-all conflicts (PRKEY
/// 0 matches nobody) and changes nothing; P4 — under WEAR the sender
/// becomes the holder pointer and every other host id is unregistered, the
/// reservation kept, the generation one up (P16), the victim's write
/// refused (-EBADE); P8 — the preempted host can neither preempt nor
/// acquire; P3 — re-registered, it writes by registration alone but its
/// acquire conflicts (the holder pointer is the sender's).
pub fn legPreemptAll(p: *Pair, r: *LegResult) void {
    wear(p);
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    const s0 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const p6 = if (p.b.preemptAllAndAbort()) false else |e| e == error.ReservationConflict;
    const s1 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    if (!p6 or s1.gen != s0.gen or s1.regctl != 2 or s1.rtype != 0) return set(r, false, "P6: the unreserved namespace's preempt-all did not conflict with nothing changed (conflict {}, gen {d} → {d}, regctl {d}, rtype {d})", .{ p6, s0.gen, s1.gen, s1.regctl, s1.rtype });
    p.a.acquire() catch |e| return set(r, false, "a rtype-5 acquire failed: {s}", .{errName(e)});
    const s2 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    p.b.preemptAllAndAbort() catch |e| return set(r, false, "P4: B's preempt-all failed: {s}", .{errName(e)});
    const s3 = seen(p.b) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const a_fenced = if (p.write(p.a_block)) false else |e| e == error.ReservationConflict;
    p.write(p.b_block) catch |e| return set(r, false, "the preempting host's write failed: {s}", .{errName(e)});
    if (!(s3.b and !s3.a and s3.regctl == 1 and s3.rtype == nvme.RTYPE_WEAR and s3.gen == s2.gen + 1 and a_fenced)) return set(r, false, "P4: after B's preempt-all: B registered {}, A registered {}, regctl {d}, rtype {d}, gen {d} → {d}, A's write refused {}", .{ s3.b, s3.a, s3.regctl, s3.rtype, s2.gen, s3.gen, a_fenced });
    const p8_pa = if (p.a.preemptAllAndAbort()) false else |e| e == error.ReservationConflict;
    const p8_acq = if (p.a.acquire()) false else |e| e == error.ReservationConflict;
    _ = p.a.registerLadder() catch |e| return set(r, false, "a re-register failed: {s}", .{errName(e)});
    p.write(p.a_block) catch |e| return set(r, false, "P3: A's write re-registered under WEAR failed: {s}", .{errName(e)});
    const p3 = if (p.a.acquire()) false else |e| e == error.ReservationConflict;
    set(r, p8_pa and p8_acq and p3, "P6: unreserved, the preempt-all conflicted, nothing changed; P4: B holds rtype 5 alone (regctl 1, gen {d} → {d}), A's write refused (-EBADE); P8: A's preempt-all and acquire conflict ({}, {}); P3: A re-registered writes, its acquire conflicts ({})", .{ s2.gen, s3.gen, p8_pa, p8_acq, p3 });
}

/// P7 on the real target: under a single-holder type a non-holder's PRKEY 0
/// preempt is Invalid Field. The holder's own PRKEY 0 preempt is the arm
/// that moved between kernels, and the leg names which it found:
/// - nvmet ≤ 7.3: `nvmet_pr_preempt` answers `holder == reg` before it
///   compares the key — the hold is re-typed to the command's rtype 5 and
///   nobody is removed (the quirk; the fake's `holder_preempt_retypes`);
/// - nvmet ≥ 7.4 (`pr.c`: `holder == reg && prkey == holder->rkey`): the
///   specification's arms — PRKEY 0 under a single-holder type is Invalid
///   Field and nothing changes (the hold stays Write Exclusive under A).
/// The product sends neither shape: a takeover is a non-holder's
/// preempt-all under rtype 5 (P4) or a keyed preempt, and convert-pr
/// re-types with its own key, which both kernels take.
pub fn legPreemptAllSingleHolder(p: *Pair, r: *LegResult) void {
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a Write Exclusive acquire failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    const invalid = if (p.b.preemptAllAndAbort()) false else |e| e == error.DeviceStatus and p.b.last_status == nvme.SC_INVALID_FIELD;
    const status = p.b.last_status;
    if (p.a.preemptAllAndAbort()) |_| {
        const s = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
        set(r, invalid and s.rtype == nvme.RTYPE_WEAR and s.a and s.b and s.regctl == 2, "P7: a non-holder's PRKEY 0 preempt under Write Exclusive answered status 0x{x:0>3} (Invalid Field); the holder's own re-typed the hold to rtype {d} and removed nobody (regctl {d}) — nvmet ≤ 7.3's `holder == reg` arm", .{ status, s.rtype, s.regctl });
    } else |e| {
        const own_status = p.a.last_status;
        const spec_arm = e == error.DeviceStatus and own_status == nvme.SC_INVALID_FIELD;
        const s = seen(p.a) catch |e2| return set(r, false, "report failed: {s}", .{errName(e2)});
        if (!spec_arm) return set(r, false, "the holder's own preempt-all failed: {s} (status 0x{x:0>3})", .{ errName(e), own_status });
        set(r, invalid and s.rtype == nvme.RTYPE_WRITE_EXCLUSIVE and s.a and s.b and s.regctl == 2, "P7: a non-holder's PRKEY 0 preempt under Write Exclusive answered status 0x{x:0>3} (Invalid Field); the holder's own answered 0x{x:0>3} (Invalid Field) and changed nothing (rtype {d}, regctl {d}) — nvmet ≥ 7.4's `holder == reg && prkey == holder->rkey`", .{ status, own_status, s.rtype, s.regctl });
    }
}

/// THE CANARY (decision 0004 KD22, DC21; `pr.c:450-452`): nvmet answers a
/// registrant's same-type All-Registrants acquire with RESERVATION CONFLICT
/// unless it is the reservation's holder pointer, and changes nothing. The
/// lapse re-acquire's stand-down and the target-semantics probe's
/// `nvmet_holder` verdict rest on that answer. Red if this target ever
/// answers success: it is then spec-conformant and the WEAR posture must
/// refuse it by name.
pub fn legAllRegistrantsAcquireCanary(p: *Pair, r: *LegResult) void {
    wear(p);
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a rtype-5 acquire failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    const s0 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const conflict = if (p.b.acquire()) false else |e| e == error.ReservationConflict;
    const s1 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const unchanged = s1.gen == s0.gen and s1.regctl == 2 and s1.rtype == nvme.RTYPE_WEAR and s1.a and s1.b;
    if (!conflict) return set(r, false, "CANARY RED: this target answered a non-holder registrant's All-Registrants acquire with SUCCESS — it is spec-conformant, not nvmet's holder pointer (pr.c:450-452); DC21's stand-down signal is gone and the WEAR posture must refuse this target by name (decision 0004 KD22)", .{});
    set(r, unchanged, "a non-holder registrant's rtype-5 acquire answered RESERVATION CONFLICT (nvmet's holder pointer, pr.c:450-452) and changed nothing (gen {d} → {d}, regctl {d}, rtype {d})", .{ s0.gen, s1.gen, s1.regctl, s1.rtype });
}

/// The drain barrier's answers with no drain running (P15, P16): a
/// registrant's Register-Replace with CRKEY = NRKEY = its key answers
/// registered — the holder pointer's (a GFP_ATOMIC copy on nvmet) and
/// another's alike — and moves only the generation; another key under our
/// host, or an unregistered host, conflicts: unregistered.
pub fn legDrainBarrier(p: *Pair, r: *LegResult) void {
    wear(p);
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.a.acquire() catch |e| return set(r, false, "a rtype-5 acquire failed: {s}", .{errName(e)});
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    const s0 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const holder = p.a.drainBarrier();
    const other = p.b.drainBarrier();
    const s1 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const pointer_kept = if (p.b.acquire()) false else |e| e == error.ReservationConflict;
    const twin = p.a_twin.drainBarrier();
    p.b.unregister(key_b1) catch |e| return set(r, false, "b unregister failed: {s}", .{errName(e)});
    const s2 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    const gone = p.b.drainBarrier();
    const s3 = seen(p.a) catch |e| return set(r, false, "report failed: {s}", .{errName(e)});
    set(r, holder == .registered and other == .registered and s1.gen == s0.gen + 2 and s1.regctl == 2 and s1.rtype == nvme.RTYPE_WEAR and pointer_kept and twin == .unregistered and gone == .unregistered and s3.gen == s2.gen, "the holder pointer's barrier {s}, another registrant's {s} (gen {d} → {d}, regctl {d}, rtype {d}, the pointer kept {}); another key under A's host {s}; an unregistered host's {s} (gen unchanged {})", .{ @tagName(holder), @tagName(other), s0.gen, s1.gen, s1.regctl, s1.rtype, pointer_kept, @tagName(twin), @tagName(gone), s3.gen == s2.gen });
}

/// The victim's write outcomes across a storm of preempt-alls (decision 0004
/// §8.2): every write lands, is refused (-EBADE, P9a) or ends EIO — P9c's
/// INTERNAL in the kill-to-unregister instant, retried by the host into the
/// same instant (counted; a P9c write retried after the unregister reads
/// -EBADE). Any other outcome fails the leg.
pub const STORM_PREEMPT_ALLS: u32 = 50;

const Storm = struct {
    p: *Pair,
    stop: std.atomic.Value(bool) = .init(false),
    landed: futex.Word = .init(0),
    refused: std.atomic.Value(u32) = .init(0),
    eio: std.atomic.Value(u32) = .init(0),
    other: std.atomic.Value(u32) = .init(0),
    other_err: ?anyerror = null,

    fn writer(self: *Storm) void {
        var i: u64 = 0;
        while (!self.stop.load(.acquire)) : (i += 1) {
            if (self.p.pool.writeAt(self.p.a_block, (i % STORM_BLOCKS) * PROBE_WRITE_LEN, self.p.buf.bytes)) {
                _ = self.landed.fetchAdd(1, .release);
                futex.wake(&self.landed, 1);
            } else |e| switch (e) {
                error.ReservationConflict => _ = self.refused.fetchAdd(1, .monotonic),
                error.InputOutput => _ = self.eio.fetchAdd(1, .monotonic),
                else => {
                    self.other_err = e;
                    _ = self.other.fetchAdd(1, .monotonic);
                },
            }
        }
    }

    /// Wait until the writer landed a write past `from` (bounded: a writer
    /// that never lands fails the leg).
    fn awaitLanded(self: *Storm, from: u32) bool {
        const deadline = clock.monotonicNs() + STORM_LAND_WAIT_NS;
        while (true) {
            const now = self.landed.load(.acquire);
            if (now > from) return true;
            if (self.other.load(.monotonic) != 0 or clock.monotonicNs() >= deadline) return false;
            _ = futex.waitTimeout(&self.landed, now, STORM_LAND_POLL_NS);
        }
    }
};

/// The storm's writes cycle over this many probe-sized blocks at the
/// namespace's head: distinct LBAs in flight, none beyond the share.
const STORM_BLOCKS: u64 = 64;
/// A re-registered victim's next write lands in well under a second on the
/// venue's loop and tcp targets; 30 s is the leg's verdict, not a pace.
const STORM_LAND_WAIT_NS: u64 = 30 * std.time.ns_per_s;
const STORM_LAND_POLL_NS: u64 = 50 * std.time.ns_per_ms;

pub fn legPreemptAllWriteStorm(p: *Pair, r: *LegResult) void {
    wear(p);
    _ = p.b.registerLadder() catch |e| return set(r, false, "b register failed: {s}", .{errName(e)});
    _ = p.a.registerLadder() catch |e| return set(r, false, "a register failed: {s}", .{errName(e)});
    p.b.acquire() catch |e| return set(r, false, "b rtype-5 acquire failed: {s}", .{errName(e)});
    var storm: Storm = .{ .p = p };
    const t = std.Thread.spawn(.{}, Storm.writer, .{&storm}) catch |e| return set(r, false, "the writer thread did not start: {s}", .{errName(e)});
    var done: u32 = 0;
    var failure: ?anyerror = null;
    var stalled = false;
    // Diagnostics: each command's length is its victim's kill-to-unregister
    // instant (the kill's confirm) plus its drain of the writer's admitted
    // writes — the window P9c's EIOs fall in.
    var pa_ns_sum: u64 = 0;
    var pa_ns_max: u64 = 0;
    while (done < STORM_PREEMPT_ALLS) : (done += 1) {
        if (done != 0) _ = p.a.registerLadder() catch |e| {
            failure = e;
            break;
        };
        if (!storm.awaitLanded(storm.landed.load(.acquire))) {
            stalled = true;
            break;
        }
        const t_pa = clock.monotonicNs();
        p.b.preemptAllAndAbort() catch |e| {
            failure = e;
            break;
        };
        const ns = clock.monotonicNs() - t_pa;
        pa_ns_sum += ns;
        pa_ns_max = @max(pa_ns_max, ns);
    }
    storm.stop.store(true, .release);
    t.join();
    const landed = storm.landed.load(.acquire);
    const refused = storm.refused.load(.monotonic);
    const eio = storm.eio.load(.monotonic);
    const other = storm.other.load(.monotonic);
    if (failure) |e| return set(r, false, "preempt-all {d} of {d}: {s}", .{ done + 1, STORM_PREEMPT_ALLS, errName(e) });
    if (stalled) return set(r, false, "the re-registered victim landed no write before preempt-all {d} (landed {d}, refused {d}, EIO {d}, other {d})", .{ done + 1, landed, refused, eio, other });
    set(r, other == 0 and refused >= 1 and landed >= STORM_PREEMPT_ALLS, "{d} preempt-alls over the victim's write storm: landed {d}, refused -EBADE {d}, P9c EIO {d}, other {d}{s}; the preempt-alls took {d} µs in all, {d} µs at most", .{ done, landed, refused, eio, other, if (storm.other_err) |e| errName(e) else "", pa_ns_sum / std.time.ns_per_us, pa_ns_max / std.time.ns_per_us });
}

pub const MatrixReport = struct {
    results: [15]LegResult,

    pub fn allOk(self: *const MatrixReport) bool {
        for (self.results) |r| if (!r.ok) return false;
        return true;
    }

    pub fn write(self: *const MatrixReport, w: *Io.Writer, json: bool) Io.Writer.Error!void {
        if (json) {
            try w.writeAll("{\"legs\":[");
            for (self.results, 0..) |r, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{{\"leg\":\"{s}\",\"ok\":{},\"detail\":\"{s}\"}}", .{ @tagName(r.leg), r.ok, r.detail() });
            }
            try w.print("],\"all_ok\":{}}}\n", .{self.allOk()});
            return;
        }
        for (self.results) |r| try w.print("  {s:<24} {s}  {s}\n", .{ @tagName(r.leg), if (r.ok) "PASS" else "FAIL", r.detail() });
        try w.print("pr-matrix: {s}\n", .{if (self.allOk()) "all legs passed" else "FAILED"});
    }
};

/// The whole matrix over a pair: every leg starts from zero residue.
pub fn runMatrix(p: *Pair) MatrixReport {
    var out: MatrixReport = .{ .results = undefined };
    const legs = [_]struct { leg: Leg, run: *const fn (*Pair, *LegResult) void }{
        .{ .leg = .rescap, .run = legRescap },
        .{ .leg = .eds_first, .run = legEdsFirst },
        .{ .leg = .register_idempotent, .run = legRegisterIdempotent },
        .{ .leg = .spec_strict_ladder, .run = legSpecStrictLadder },
        .{ .leg = .two_identity_we_fence, .run = legTwoIdentityWeFence },
        .{ .leg = .wero_rtype3, .run = legWeroRtype3 },
        .{ .leg = .holder_preempt, .run = legHolderPreempt },
        .{ .leg = .preempt_and_abort, .run = legPreemptAndAbort },
        .{ .leg = .release_zero_residue, .run = legReleaseZeroResidue },
        .{ .leg = .shared_identity, .run = legSharedIdentity },
        .{ .leg = .preempt_all, .run = legPreemptAll },
        .{ .leg = .preempt_all_single_holder, .run = legPreemptAllSingleHolder },
        .{ .leg = .all_registrants_acquire_canary, .run = legAllRegistrantsAcquireCanary },
        .{ .leg = .drain_barrier, .run = legDrainBarrier },
        .{ .leg = .preempt_all_write_storm, .run = legPreemptAllWriteStorm },
    };
    for (legs, 0..) |l, i| {
        p.reset();
        out.results[i] = .{ .leg = l.leg, .ok = false };
        l.run(p, &out.results[i]);
    }
    p.reset();
    return out;
}

/// `nvmeof resv-report --pr-matrix <devA> --peer <devB> [--force]`: root,
/// DESTRUCTIVE; refuses a namespace with `regctl > 0` unless forced.
pub fn matrixVerb(gpa: Allocator, env: *const std.process.Environ.Map, a_block: []const u8, b_block: []const u8, force: bool, json: bool, out: *Io.Writer, err: *Io.Writer) u8 {
    const pool = uring_fs.Pool.init(gpa, uring_fs.Config.fixed(1, uring_fs.nofileSoftAsFound())) catch {
        err.writeAll("squeezefs nvmeof resv-report --pr-matrix: io pool init failed\n") catch {};
        return 1;
    };
    defer pool.deinit();
    var p = Pair.open(gpa, env, pool, a_block, b_block) catch |e| {
        err.print("squeezefs nvmeof resv-report --pr-matrix: cannot open the pair {s} / {s}: {s} (both must be NVMe namespace block nodes with generic char twins, connected under DISTINCT host identities)\n", .{ a_block, b_block, @errorName(e) }) catch {};
        err.flush() catch {};
        return 1;
    };
    defer p.close();
    if (p.a.probeRescap() catch 0 == 0) {
        err.print("squeezefs nvmeof resv-report --pr-matrix: {s} advertises no reservation support (RESCAP 0)\n", .{a_block}) catch {};
        err.flush() catch {};
        return 1;
    }
    const n = p.regctl() catch 0;
    if (n != 0 and !force) {
        err.print("squeezefs nvmeof resv-report --pr-matrix: {s} carries {d} registrant(s) — the matrix is DESTRUCTIVE (it preempts and unregisters); pass --force on a namespace nobody mounts\n", .{ a_block, n }) catch {};
        err.flush() catch {};
        return 1;
    }
    const rep = runMatrix(&p);
    rep.write(out, json) catch {};
    out.flush() catch {};
    return if (rep.allOk()) 0 else 1;
}

const testing = std.testing;

test "resolve maps a /dev/ng* spelling to its block node; a file is not a namespace" {
    try testing.expectEqual(pr_linux.Resolved{ .none = .not_nvme_namespace }, resolve(testing.allocator, "/proc/self/exe"));
    try testing.expectEqual(pr_linux.Resolved{ .none = .not_nvme_namespace }, resolve(testing.allocator, "/dev/ng999n1"));
}
