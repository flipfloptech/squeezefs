//! The FUSE handler layer (`docs/porting/fuse_handlers_lanes.md`; charter
//! §2 lock order level (1), §4, §6.2, §9, §10): the `Filesystem` interface,
//! the request lifecycle on the handler lanes, the per-inode op guard with
//! shared-mode admission, the open/lookup accounting, the deadline watchdog,
//! the per-op trace, and the first real filesystem — the POSIX set over the
//! KV metadata backend with inline data.
//!
//! Portable: every module here compiles on every host; the ONE Linux-only
//! binding is `BackendFs` (the KV backend owns device I/O), gated below.
//!
//! The transport binding: `lifecycle.Dispatcher(T)` takes the transport as
//! a comptime parameter checked by `transport_seam.assertTransport`. The
//! ring transport (`src/fuse/transport/*`) addresses a reply by its
//! `filesystem_vtable.Handle` — the slot by value plus the session's `Tx`
//! face — so `ring.Transport` IS that handle's methods and `ring.Binding`
//! is the `filesystem_vtable.Filesystem` the session calls. The in-memory
//! `transport_seam.Loopback` is the venue every lifecycle test runs on.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const codec = @import("codec.zig");
const fsv = @import("transport/filesystem_vtable.zig");
const slot = @import("transport/slot.zig");

pub const filesystem = @import("handler/filesystem.zig");
pub const lifecycle = @import("handler/lifecycle.zig");
pub const op_guard = @import("handler/op_guard.zig");
pub const op_trace = @import("handler/op_trace.zig");
pub const open_table = @import("handler/open_table.zig");
pub const watchdog = @import("handler/watchdog.zig");
pub const transport_seam = @import("handler/transport_seam.zig");
pub const kv_fs = @import("handler/kv_fs.zig");
pub const kv_fs_stripes = @import("handler/kv_fs_stripes.zig");
pub const virtual_inodes = @import("handler/virtual_inodes.zig");
pub const inode_flags = @import("handler/inode_flags.zig");
pub const fiemap = @import("handler/fiemap.zig");
pub const reader_gate = @import("handler/reader_gate.zig");
pub const move_gate = @import("handler/move_gate.zig");

pub const Filesystem = filesystem.Filesystem;
pub const Ctx = filesystem.Ctx;
pub const Dispatcher = lifecycle.Dispatcher;
pub const LoopbackDispatcher = lifecycle.Dispatcher(transport_seam.Loopback);

/// The product filesystem: the Linux KV backend + the data plane.
pub const BackendFs = if (builtin.os.tag == .linux) kv_fs.KvFs(@import("../meta/meta_set.zig").MetaSet, @import("../data/plane.zig").DataPlane) else struct {};
/// The data plane's queue-thread arms (the probe, the direct leg, the W1
/// hold gate, worker-inline W1 direct writes), bound into `ring.Binding` by
/// the mount; null = rung 3's declines (the loopback tests, a plane-less binding).
pub const DataArms = if (builtin.os.tag == .linux) struct {
    plane: *@import("../data/plane.zig").DataPlane,
    fs: ?*BackendFs = null,
} else struct {};
/// The device-path end-to-end suite (Linux).
pub const backend_e2e = if (builtin.os.tag == .linux) @import("handler/backend_e2e.zig") else struct {};

/// The ring transport binding.
pub const ring = struct {
    /// The transport as the dispatcher sees it: the reply address IS the
    /// session's `Handle` (slot by value + the `Tx` face), so the type is
    /// stateless — one instance serves every session.
    pub const Transport = struct {
        pub const SlotRef = fsv.Handle;
        pub const PayloadLease = slot.PayloadLease;

        pub fn replyWindow(_: *Transport, h: SlotRef) []u8 {
            return h.window;
        }

        pub fn submitReply(_: *Transport, h: SlotRef, r: codec.Reply) void {
            h.reply(r);
        }

        pub fn failEnt(_: *Transport, h: SlotRef, _: u64, errno: linux.E) void {
            h.fail(errno);
        }

        pub fn releaseLease(_: *Transport, l: PayloadLease) void {
            l.release();
        }

        pub fn queueOf(_: *Transport, h: SlotRef) ?u32 {
            return switch (h.slot) {
                .ring => |r| r.qid,
                .classical => null,
            };
        }
    };

    pub const RingDispatcher = lifecycle.Dispatcher(Transport);

    /// The `filesystem_vtable.Filesystem` the session calls, over a
    /// dispatcher. Pinned in place after `bind` (the dispatcher points at
    /// the embedded transport).
    pub const Binding = struct {
        transport: Transport = .{},
        d: RingDispatcher = undefined,
        arms: ?DataArms = null,

        pub fn bind(self: *Binding, opts: lifecycle.Options) void {
            self.d = RingDispatcher.init(&self.transport, opts);
        }

        /// The data plane's arms (after `bind`, before the session arms).
        pub fn bindData(self: *Binding, arms: DataArms) void {
            self.arms = arms;
        }

        pub fn filesystem(self: *Binding) fsv.Filesystem {
            return .{ .ctx = self, .vtable = &vtable, .export_support = self.d.fs.export_support };
        }

        const vtable: fsv.Filesystem.VTable = .{
            .init = fsInit,
            .destroy = fsDestroy,
            .dispatch = fsDispatch,
            .probe_read = fsProbeRead,
            .forget = fsForget,
            .write_hold_eligible = fsWriteHoldEligible,
            .direct_leg = fsDirectLeg,
            .probe_meta = fsProbeMeta,
            .note_read = fsNoteRead,
            .direct_write = fsDirectWrite,
            .interrupt = fsInterrupt,
        };

        fn fsInterrupt(ctx: *anyopaque, unique: u64) void {
            of(ctx).d.interrupt(unique);
        }

        /// The metadata reads' arm (a) (decision 0003 §AB.1): the
        /// lifecycle layer's try-only LOOKUP / GETATTR on the queue thread.
        fn fsProbeMeta(ctx: *anyopaque, req: fsv.Request, out: *codec.OutBuf) ?codec.Reply {
            return of(ctx).d.probeMeta(req.op, .{ .unique = req.header.unique, .nodeid = req.header.nodeid, .uid = req.header.uid, .gid = req.header.gid, .pid = req.header.pid }, out);
        }

        fn of(ctx: *anyopaque) *Binding {
            return @ptrCast(@alignCast(ctx));
        }

        fn fsInit(ctx: *anyopaque, caps: fsv.InitCaps) void {
            // A filesystem that refuses INIT refuses the mount: the session
            // fails loud before it is ready (charter §1.8).
            of(ctx).d.initFilesystem(caps.negotiated, caps.minor, caps.zc_open, caps.zc_create_only) catch |e| {
                std.debug.panic("filesystem init refused after INIT negotiated: {t}", .{e});
            };
        }

        fn fsDestroy(ctx: *anyopaque) void {
            of(ctx).d.destroyFilesystem();
        }

        fn fsDispatch(ctx: *anyopaque, req: fsv.Request, h: fsv.Handle, lease: ?slot.PayloadLease) void {
            of(ctx).d.dispatch(req.op, .{ .unique = req.header.unique, .nodeid = req.header.nodeid, .uid = req.header.uid, .gid = req.header.gid, .pid = req.header.pid }, h, lease);
        }

        /// The kernel nodeid of a request → the KEY ino the plane's tables
        /// (`noteShape`, the layout and inode records, the write side) are
        /// keyed by: the same routing law `KvFs.localOf` applies on the
        /// lanes (charter §5.4), applied here on the queue thread so a
        /// nodeid never reaches the plane. A nodeid and a different file's
        /// key ino CAN coincide (global 3 = slot 1's first mint; key 3 =
        /// slot 0's second), so an untranslated probe serves the wrong
        /// file's bytes. Null for a nodeid outside the mint's space (the
        /// virtual control inodes, nodeid 0): the arm declines and the lane
        /// answers it.
        fn keyIno(nodeid: u64) ?u64 {
            const route_table = @import("../meta/routing/route_table.zig");
            if (!route_table.isRoutable(nodeid)) return null;
            return route_table.effectiveIno(nodeid);
        }

        /// The READ dispatch law's arm (a): the data plane's try-only warm
        /// ladder (per-inode try-lock → the write side → hot tier → hold →
        /// NVMe read cache), on the queue thread; without a plane every
        /// READ takes arm (c) — the lane homed on the queue's CPU.
        fn fsProbeRead(ctx: *anyopaque, req: fsv.Request, window: []u8) ?fsv.ProbeReply {
            if (builtin.os.tag != .linux) return null;
            const arms = of(ctx).arms orelse return null;
            return arms.plane.ladder.probeRead(keyIno(req.nodeid()) orelse return null, req, window);
        }

        fn fsForget(ctx: *anyopaque, ino: u64, nlookup: u64) void {
            of(ctx).d.forget(ino, nlookup);
        }

        /// The W1 hold gate: the plane's pure predicate over the hint and
        /// its published per-inode shape (`sole_owner_patch`'s request-shape half
        /// plus striped ∧ passthrough ∧ non-extending); no plane ⇒ nothing
        /// is held and every zc payload is extracted at delivery.
        fn fsWriteHoldEligible(ctx: *anyopaque, hint: fsv.HoldHint) bool {
            if (builtin.os.tag != .linux) return false;
            const arms = of(ctx).arms orelse return false;
            var routed = hint;
            routed.ino = keyIno(hint.ino) orelse return false;
            return arms.plane.writeHoldEligible(routed);
        }

        /// A READ the warm ladder served or the direct leg carried (no
        /// handler ran): the mount's atime posture still judges it, on this
        /// thread, without a record read (`KvFs.note_read`), with the
        /// reading description's flags the READ carries (`O_NOATIME`).
        fn fsNoteRead(ctx: *anyopaque, req: fsv.Request) void {
            const b = of(ctx);
            const flags: u32 = switch (req.op) {
                .read => |r| r.flags,
                else => 0,
            };
            var quiet: op_trace.OpTrace = .{ .unique = 0, .class = .other, .profiling = false, .t_entry = 0 };
            var c: Ctx = .{ .unique = req.header.unique, .uid = req.header.uid, .gid = req.header.gid, .pid = req.header.pid, .io = b.d.io, .trace = &quiet, .wd_slot = null, .window = &.{}, .kernel = true };
            // The kernel invalidates its own atime after a READ: nothing to announce.
            _ = b.d.fs.vtable.note_read(b.d.fs.impl, &c, .{ .ino = req.nodeid(), .flags = flags });
        }

        /// The direct device leg with its post-DMA recheck hook.
        fn fsDirectLeg(ctx: *anyopaque, req: fsv.Request) ?fsv.DirectLeg {
            if (builtin.os.tag != .linux) return null;
            const arms = of(ctx).arms orelse return null;
            return arms.plane.ladder.directLegFor(keyIno(req.nodeid()) orelse return null, req);
        }

        /// Worker-inline W1 direct WRITE (try-only, zero fiber spawn):
        /// takes `(1)` op_guard `.shared` + `(3)` block lock + `beginPatch`
        /// directly on the worker thread so the transport bridges `WRITE_FIXED`
        /// straight from the held slot or pool buffer onto its own ring.
        fn fsDirectWrite(ctx: *anyopaque, req: fsv.DirectWriteReq) ?fsv.DirectWrite {
            if (builtin.os.tag != .linux) return null;
            const b = of(ctx);
            const arms = b.arms orelse return null;
            const fs = arms.fs orelse return null;
            const plane = arms.plane;
            if (req.len == 0 or !b.d.shared_enabled or !plane.hasVolumes() or !plane.canStoreHeld()) return null;
            const end = std.math.add(u64, req.offset, req.len) catch return null;
            if (end > lifecycle.MAX_FILE_SIZE) return null;
            const local = keyIno(req.ino) orelse return null;
            const write_tok = fs.tryBeginDirectWrite(req.ino, local, req.flags, req.write_flags) orelse return null;
            var direct_armed = true;
            defer if (direct_armed) fs.endDirectWrite(write_tok);
            const lease_epoch = @import("../data/lease_epoch.zig");
            if (lease_epoch.inoWriteLeased(local)) return null;
            const guard = b.d.guards.tryAcquire(b.d.io, req.ino, .shared) orelse return null;
            const snap = b.d.probe.probe(req.ino, req.offset, end) orelse {
                guard.release(b.d.io);
                return null;
            };
            if (!snap.striped_passthrough or op_guard.classify(snap.classifyInput(end)) != .shared) {
                guard.release(b.d.io);
                return null;
            }
            const verdict = plane.wp.beginDirectWrite(b.d.io, local, req.offset, req.len) catch {
                guard.release(b.d.io);
                return null;
            };
            const d = switch (verdict) {
                .begun => |bg| bg,
                .declined => {
                    guard.release(b.d.io);
                    return null;
                },
            };
            const fd = plane.directFdOf(d.begun.vol_tag) orelse {
                plane.wp.abortDirectWrite(b.d.io, d);
                guard.release(b.d.io);
                return null;
            };
            const lock_order = @import("../sync/lock_order.zig");
            // Both `(3)` (handed off inside `beginDirectWrite`) and `(1)` now
            // belong to the in-flight bridge SQE until `fsDirectWriteFinish`;
            // `SlotWriteGate` transfers with them (`fsDirectWriteFinish` calls
            // `endDirectWrite`).
            lock_order.handedOff(.op_guard);
            direct_armed = false;
            const HALF_WORD_BITS = @bitSizeOf(u32);
            return .{
                .fd = fd,
                .off = d.begun.dest,
                .len = req.len,
                .finish = .{
                    .ctx = ctx,
                    .token = .{
                        req.ino,
                        local,
                        d.begun.vol_tag,
                        d.begun.mapping.offset,
                        d.begun.mapping.incarnation,
                        d.begun.idx,
                        (@as(u64, d.begun.block) << HALF_WORD_BITS) | d.begun.rel,
                        (@as(u64, d.begun.ordinal) << HALF_WORD_BITS) | req.len,
                        @intFromPtr(d.guard.lock),
                        (@as(u64, write_tok.packedU16()) << HALF_WORD_BITS) | @as(u32, @intCast(guard.stripe)),
                    },
                    .call = fsDirectWriteFinish,
                },
            };
        }

        fn fsDirectWriteFinish(ctx: ?*anyopaque, token: *const [10]u64, outcome: fsv.DirectWriteOutcome) linux.E {
            if (builtin.os.tag != .linux) return .IO;
            const b = of(ctx.?);
            const arms = b.arms.?;
            const fs = arms.fs.?;
            const plane = arms.plane;
            const io = b.d.io;
            const sync_mutex = @import("../sync/mutex.zig");
            const write_admit = @import("../data/write_admit.zig");
            const seams = @import("../data/write_seams.zig");
            const plane_mod = @import("../data/plane.zig");
            const errors = @import("../core/errors.zig");

            const nodeid = token[0];
            const local = token[1];
            const vol_tag = token[2];
            const map_off = token[3];
            const map_inc = token[4];
            const idx = token[5];
            const HALF_WORD_BITS = @bitSizeOf(u32);
            const write_tok = kv_fs.SlotWriteToken.fromPackedU16(@intCast(token[9] >> HALF_WORD_BITS));
            defer fs.endDirectWrite(write_tok);
            const block: u32 = @intCast(token[6] >> HALF_WORD_BITS);
            const rel: u32 = @truncate(token[6]);
            const ordinal: u32 = @intCast(token[7] >> HALF_WORD_BITS);
            const len: u32 = @truncate(token[7]);
            const block_lock: *sync_mutex.Mutex = @ptrFromInt(token[8]);
            const guard: op_guard.Guard = .{ .table = b.d.guards, .stripe = @as(u32, @truncate(token[9])), .mode = .shared, .since_ns = 0, .scope = null };
            defer guard.release(io);

            const d: write_admit.WritePath.DirectBegun = .{
                .guard = .{ .lock = block_lock },
                .begun = .{
                    .mapping = seams.Binding.wholeBlock(vol_tag, map_off, map_inc),
                    .vol_tag = vol_tag,
                    .idx = idx,
                    .dest = map_off + rel,
                    .ordinal = ordinal,
                    .ino = local,
                    .block = block,
                    .rel = rel,
                },
                .len = len,
            };
            if (outcome == .aborted) {
                plane.wp.abortDirectWrite(io, d);
                return .SUCCESS;
            }
            const dma: seams.DmaError!void = if (outcome == .ok) {} else error.InputOutput;
            if (plane.wp.finishDirectWrite(io, d, dma)) {
                plane_mod.stats.held_stores.inc();
                plane_mod.stats.held_store_bytes.add(len);
                fs.finishDirectWritePostlude(local);
                b.d.opens.noteDurableWrite(nodeid);
                return .SUCCESS;
            } else |e| {
                plane_mod.stats.held_store_failures.inc();
                return errors.toErrno(e);
            }
        }
    };
};

comptime {
    transport_seam.assertTransport(ring.Transport);
}

test {
    _ = filesystem;
    _ = lifecycle;
    _ = op_guard;
    _ = op_trace;
    _ = open_table;
    _ = watchdog;
    _ = transport_seam;
    _ = kv_fs;
    _ = kv_fs_stripes;
    _ = virtual_inodes;
    _ = inode_flags;
    _ = fiemap;
    _ = reader_gate;
    _ = move_gate;
    if (builtin.os.tag == .linux) _ = backend_e2e;
}

const testing = std.testing;

/// A recording `Tx` face: what the session would commit.
const RecordingTx = struct {
    replies: u32 = 0,
    fails: u32 = 0,
    last_errno: linux.E = .SUCCESS,
    last_len: u32 = 0,
    last_out: codec.OutBuf = undefined,

    fn submit(ctx: *anyopaque, _: fsv.Handle, r: codec.Reply) void {
        const self: *RecordingTx = @ptrCast(@alignCast(ctx));
        self.replies += 1;
        self.last_len = r.header.len;
        @memcpy(self.last_out[0..r.out.len], r.out);
    }
    fn submitFdBody(ctx: *anyopaque, _: fsv.Handle, _: codec.Reply, _: linux.fd_t, _: u64) void {
        const self: *RecordingTx = @ptrCast(@alignCast(ctx));
        self.replies += 1;
    }
    fn submitPrefilled(ctx: *anyopaque, _: fsv.Handle, _: u32) void {
        const self: *RecordingTx = @ptrCast(@alignCast(ctx));
        self.replies += 1;
    }
    fn fail(ctx: *anyopaque, _: fsv.Handle, errno: linux.E) void {
        const self: *RecordingTx = @ptrCast(@alignCast(ctx));
        self.fails += 1;
        self.last_errno = errno;
    }
    fn tx(self: *RecordingTx) fsv.Tx {
        return .{ .ctx = self, .submit = submit, .submit_fd_body = submitFdBody, .submit_prefilled = submitPrefilled, .fail = fail };
    }
};

test "ring binding: the queue-thread arms route the kernel nodeid with the lanes' law — the probe/hold/leg ino IS `KvFs.localOf`; the smoke's collision pair (nodeid 3 = slot 1's first mint, key 3 = slot 0's second) resolves to two different files" {
    const nodeid_slot1_first: u64 = 3;
    const nodeid_slot0_second: u64 = 65_538;
    try testing.expectEqual(try kv_fs.MemFs.localOf(nodeid_slot1_first), ring.Binding.keyIno(nodeid_slot1_first).?);
    try testing.expectEqual(try kv_fs.MemFs.localOf(nodeid_slot0_second), ring.Binding.keyIno(nodeid_slot0_second).?);
    // Untranslated, nodeid 3 names the key of slot 0's second file.
    try testing.expectEqual(@as(u64, 3), ring.Binding.keyIno(nodeid_slot0_second).?);
    try testing.expect(ring.Binding.keyIno(nodeid_slot1_first).? != nodeid_slot1_first);
    try testing.expectEqual(@as(u64, 1), ring.Binding.keyIno(1).?);
    // Outside the mint's space — a virtual control ino (`bench` reads
    // `.stats` under the probe), nodeid 0 — the arm declines and the lane
    // answers ENOENT; neither reaches the law.
    const virtual = virtual_inodes.GEN_INO_FIRST;
    try testing.expect(virtual_inodes.isVirtualIno(virtual));
    try testing.expectEqual(@as(?u64, null), ring.Binding.keyIno(virtual));
    try testing.expectEqual(@as(?u64, null), ring.Binding.keyIno(0));
    try testing.expectError(error.FileNotFound, kv_fs.MemFs.localOf(virtual));
}

test "ring binding: the session's vtable reaches the lifecycle — init negotiates, a dispatch answers through the handle exactly once, the probe declines, forget hands off, destroy sweeps" {
    var store = try kv_fs.MemStore.init(testing.allocator);
    defer store.deinit();
    var nodata: kv_fs.NoData = .{};
    var fs = try kv_fs.MemFs.mount(testing.allocator, testing.io, &store, &nodata, .{ .dlm_stripes = 64 });
    defer fs.unmount();
    var reg = try watchdog.Registry.init(testing.allocator, 1);
    defer reg.deinit();
    var guards = try op_guard.Table.init(testing.allocator, 64);
    defer guards.deinit();
    var opens = try open_table.OpenTable.init(testing.allocator, 64);
    defer opens.deinit();
    var binding: ring.Binding = .{};
    binding.bind(.{ .fs = Filesystem.of(kv_fs.MemFs, &fs), .io = testing.io, .registry = &reg, .guards = &guards, .opens = &opens });
    const f = binding.filesystem();
    var rec: RecordingTx = .{};
    const t = rec.tx();
    var window: [4096]u8 = undefined;
    f.init(.{ .negotiated = @import("abi.zig").FUSE_HANDLE_KILLPRIV_V2, .minor = 45, .plan = undefined, .io = testing.io });
    try testing.expect(fs.killpriv_v2);
    try testing.expectEqual(@as(u32, 45), fs.minor);
    const header: @import("abi.zig").fuse_in_header = .{ .len = 40, .opcode = 35, .unique = 2, .nodeid = 1, .uid = 5, .gid = 6, .pid = 7, .total_extlen = 0, .padding = 0 };
    const h: fsv.Handle = .{ .tx = &t, .slot = .{ .ring = .{ .qid = 0, .ent_idx = 0, .commit_id = 2 } }, .unique = 2, .window = &window };
    f.dispatch(.{ .header = header, .op = .{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } } }, h, null);
    try testing.expectEqual(@as(u32, 1), rec.replies);
    try testing.expectEqual(@as(u32, 16 + 144), rec.last_len);
    try testing.expectEqual(@as(u64, 1), opens.openCount());
    const ino = (@import("abi.zig").decodePrefix(@import("abi.zig").fuse_entry_out, &rec.last_out) orelse return error.TestBadReply).nodeid;
    try testing.expectEqual(@as(u64, 1), opens.get(ino).?.lookups);
    // The probe declines at rung 3; a READ takes the lane.
    const rd: @import("abi.zig").fuse_read_in = .{ .fh = 1, .offset = 0, .size = 16, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    try testing.expect(f.probeRead(.{ .header = header, .op = .{ .read = rd } }, &window) == null);
    // A miss through the handle: one fail, the table's errno.
    var h2 = h;
    h2.unique = 4;
    f.dispatch(.{ .header = .{ .len = 40, .opcode = 3, .unique = 4, .nodeid = ino, .uid = 0, .gid = 0, .pid = 0, .total_extlen = 0, .padding = 0 }, .op = .{ .getattr = .{ .flags = 0, .fh = null } } }, h2, null);
    f.dispatch(.{ .header = .{ .len = 40, .opcode = 3, .unique = 6, .nodeid = 777, .uid = 0, .gid = 0, .pid = 0, .total_extlen = 0, .padding = 0 }, .op = .{ .getattr = .{ .flags = 0, .fh = null } } }, h2, null);
    try testing.expectEqual(@as(u32, 2), rec.replies);
    try testing.expectEqual(@as(u32, 1), rec.fails);
    // A nodeid with no record is a stale handle (decision 0003 §DH): ESTALE.
    try testing.expectEqual(linux.E.STALE, rec.last_errno);
    // RELEASE through the handle, then the worker-side forget hand-off:
    // the open table closes the ino with nothing stranded.
    const stranded0 = @import("../core/counters.zig").tripwireCount("open_count_stranded");
    f.dispatch(.{ .header = .{ .len = 40, .opcode = 18, .unique = 8, .nodeid = ino, .uid = 0, .gid = 0, .pid = 0, .total_extlen = 0, .padding = 0 }, .op = .{ .release = .{ .fh = 1, .flags = 0, .release_flags = 0, .lock_owner = 0 } } }, h2, null);
    try testing.expectEqual(@as(u32, 3), rec.replies);
    f.forget(ino, 1);
    try testing.expectEqual(@as(?open_table.Entry, null), opens.get(ino));
    try testing.expectEqual(stranded0, @import("../core/counters.zig").tripwireCount("open_count_stranded"));
    try testing.expectEqual(@as(u64, 0), opens.openCount());
    f.destroy();
}

test "ring binding: a READ no handler sees (the warm ladder's serve, the direct leg) reaches `note_read` with the READ's own flags — the reading description's O_NOATIME parks nothing; the same READ without it parks the strictatime stamp" {
    const abi = @import("abi.zig");
    var store = try kv_fs.MemStore.init(testing.allocator);
    defer store.deinit();
    var nodata: kv_fs.NoData = .{};
    var fs = try kv_fs.MemFs.mount(testing.allocator, testing.io, &store, &nodata, .{ .dlm_stripes = 64 });
    defer fs.unmount();
    var reg = try watchdog.Registry.init(testing.allocator, 1);
    defer reg.deinit();
    var guards = try op_guard.Table.init(testing.allocator, 64);
    defer guards.deinit();
    var opens = try open_table.OpenTable.init(testing.allocator, 64);
    defer opens.deinit();
    var binding: ring.Binding = .{};
    binding.bind(.{ .fs = Filesystem.of(kv_fs.MemFs, &fs), .io = testing.io, .registry = &reg, .guards = &guards, .opens = &opens });
    const f = binding.filesystem();
    var rec: RecordingTx = .{};
    const t = rec.tx();
    var window: [4096]u8 = undefined;
    f.init(.{ .negotiated = 0, .minor = 45, .plan = undefined, .io = testing.io });
    const header: abi.fuse_in_header = .{ .len = 40, .opcode = 35, .unique = 2, .nodeid = 1, .uid = 0, .gid = 0, .pid = 7, .total_extlen = 0, .padding = 0 };
    const h: fsv.Handle = .{ .tx = &t, .slot = .{ .ring = .{ .qid = 0, .ent_idx = 0, .commit_id = 2 } }, .unique = 2, .window = &window };
    f.dispatch(.{ .header = header, .op = .{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } } }, h, null);
    const ino = (abi.decodePrefix(abi.fuse_entry_out, &rec.last_out) orelse return error.TestBadReply).nodeid;
    _ = fs.atime_law.set(.{ .posture = .strictatime });
    var rd_header = header;
    rd_header.opcode = 15;
    rd_header.nodeid = ino;
    const pending0 = fs.pending.len();
    const touches0 = kv_fs.fuse_atime_touches.load();
    var rd: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 16, .read_flags = 0, .lock_owner = 0, .flags = @import("atime.zig").O_NOATIME, .padding = 0 };
    f.noteRead(.{ .header = rd_header, .op = .{ .read = rd } });
    try testing.expectEqual(pending0, fs.pending.len());
    try testing.expectEqual(touches0, kv_fs.fuse_atime_touches.load());
    rd.flags = 0;
    f.noteRead(.{ .header = rd_header, .op = .{ .read = rd } });
    try testing.expectEqual(pending0 + 1, fs.pending.len());
    try testing.expectEqual(touches0 + 1, kv_fs.fuse_atime_touches.load());
    f.destroy();
}
