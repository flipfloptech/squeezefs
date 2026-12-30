//! The request lifecycle on a handler lane (`docs/porting/
//! fuse_handlers_lanes.md` §1, §3, §8; charter §4 "for every request
//! delivered on a slot exactly one COMMIT … is submitted"; §9).
//!
//! `Dispatcher(Transport).dispatch` IS the ordered procedure the transport
//! hands a decoded request to on the lane homed on the requester's CPU
//! (every opcode — the reference rotated non-READ opcodes across all lanes,
//! ledger L2):
//!
//!   classify the op (its watchdog kind + phase class)
//!   → mint the ONE reply obligation for the slot
//!   → prologue: `fuse_ops`, the watchdog slot claim, `handler_entry`
//!   → the level-1 op guard as the op's class demands (WRITE: the §2.4
//!     admission; SETATTR-size and FALLOCATE: exclusive, the whole truncate
//!     or layout change; rung 3's inline READ takes none — one KV snapshot
//!     read, nothing to guard)
//!   → the filesystem op (typed args in, typed reply or an error out)
//!   → the accounting that must precede the reply (open count, lookup
//!     references: a RELEASE the kernel sends after our OPEN reply must
//!     find the count already there)
//!   → release the guard at the class's drop point
//!   → encode (the one errno table for an error) → release the WRITE lease
//!     → `handler_return` → the ONE commit by slot ref → `reply_commit`
//!   → epilogue: registry release, the trace's `finish`.
//!
//! Every failure arm of the spec's table is explicit code here: a handler
//! error replies its errno; a parse refusal arrived as EINVAL before us;
//! an unknown or unserved opcode is ENOSYS (the kernel latches `fc->
//! no_<op>`); a duplicate INIT is a protocol violation (EINVAL, warned); a
//! reply the window cannot hold is a header-only EIO (`fuse_replies_
//! oversize`, must-stay-0); a handler that returned WITHOUT a reply having
//! been committed is caught by the obligation's `deinit` (header-only EIO,
//! `fuse_replies_synthesized`, must-stay-0 — Zig has no unwinding, so this
//! class is a logic error, never a panic's residue); a second reply on one
//! obligation is dropped and counted (`fuse_reply_twice`, must-stay-0) —
//! never an overwrite. A handler that panics aborts the process loud
//! (ReleaseSafe; decision 0002 rows 9/23): the transport's shutdown
//! synthesizer covers the slots a dead lane owed.
//!
//! The no-open posture (`Options.no_open`, decision 0003 §AF): OPEN answers
//! ENOSYS before the filesystem sees it (the kernel latches `no_open` for
//! the connection: every regular open and close is local from then on, no
//! RELEASE is ever sent), CREATE counts no open, and FLUSH — sent on every
//! close(2) — carries the write-back drain RELEASE carried: the drain
//! worker answers it inline when the filesystem's try-only `probe_flush`
//! finds no custody (`probeMeta`), else the data lane drains before the
//! reply. A FLUSH is never answered ENOSYS there (`fc->no_flush` would
//! silence every later close). The kernel sends a FLUSH for EVERY close of
//! every copy of an fd (a dup, a forked child's at its exit or exec), so a
//! FLUSH with custody on an ino a FLUSH drained less than
//! `drain_coalesce_ns` ago (one reclaim tick) defers its drain to the
//! cadence's next tick: one drain per ino per tick under a close burst.
//! Every WRITE notes its ino OWED a drain (`OpenTable.noteWrite`) and a
//! FLUSH covers the notes made before it began; the reclaim cadence drains
//! what stays owed once idle, and every deferred close at its next tick.
//!
//! The write-back timer (`Options.writeback == .timer`, decision 0003 §AJ):
//! close is no durability point. A FLUSH answers ENOSYS — the kernel latches
//! `fc->no_flush` for the connection and every later close(2) is local (the
//! daemon's own close at ready is the latch, as its open latches no-open);
//! a CREATE's reply carries `FOPEN_NOFLUSH`; RELEASE drains nothing. Every
//! WRITE notes its ino in the age-ordered owed set, and the mount's timer
//! lands each custody within `T_wb` (`open_table.timerPass`); fsync,
//! syncfs and the unmount drain as before.
//!
//! The no-reply opcodes never mint an obligation: FORGET / BATCH_FORGET
//! return lookup references through the open table and call the
//! filesystem's `forget` once per ino whose last reference went (§8; the
//! transport auto-committed their ents at delivery); INTERRUPT is decoded,
//! counted (`fuse_interrupts_received`) and IGNORED — nothing is
//! interruptible (a handler parked mid-commit is never dropped: charter §4;
//! ledger L3), the kernel's own `fuse_request_end` on the signal already
//! returns EINTR to the application, and our later reply lands on a
//! forgotten unique (benign); NOTIFY_REPLY answers a RETRIEVE this daemon
//! never sends.

const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const assert = std.debug.assert;
const abi = @import("../abi.zig");
const codec = @import("../codec.zig");
const transport_slot = @import("../transport/slot.zig");
const seam = @import("transport_seam.zig");
const filesystem = @import("filesystem.zig");
const op_guard = @import("op_guard.zig");
const inode_flags = @import("inode_flags.zig");
const op_trace = @import("op_trace.zig");
const watchdog = @import("watchdog.zig");
const open_table = @import("open_table.zig");
const counters = @import("../../core/counters.zig");
const clock = @import("../../core/clock.zig");
const log = @import("../../core/log.zig");
const errors = @import("../../core/errors.zig");
const lock_service = @import("../../locks/service.zig");

pub const Filesystem = filesystem.Filesystem;
pub const Ctx = filesystem.Ctx;
pub const Error = filesystem.Error;

/// The file-size ceiling every WRITE range is validated against: `u32::MAX`
/// block indices × 4 MiB blocks = 16 PiB (charter §5.6 "EFBIG at
/// u32::MAX"). A rung-3 inline file refuses far below it (`kv_fs`).
pub const MAX_FILE_SIZE: u64 = @as(u64, std.math.maxInt(u32)) * (4 << 20);

// ---------------------------------------------------------------------------
// Instruments (§10).
// ---------------------------------------------------------------------------

/// `fuse_ops`: every reply-owing handler entry.
pub var fuse_ops: counters.ShardedCounter = .{};
/// `fuse_interrupts_received`: INTERRUPTs decoded and ignored.
pub var fuse_interrupts_received: counters.ShardedCounter = .{};
/// `fuse_forgets`: FORGET + BATCH_FORGET entries accounted.
pub var fuse_forgets: counters.ShardedCounter = .{};
/// `fuse_forget_evictions`: entries whose last kernel reference went.
pub var fuse_forget_evictions: counters.ShardedCounter = .{};
/// `fuse_release_clean_fastpath` / `fuse_flush_clean_fastpath`: never-
/// dirtied handles elided (FLUSH answers ENOSYS — the kernel's `no_flush`
/// latch; RELEASE skips the flush arm). The control arm's.
pub var fuse_release_clean_fastpath: counters.ShardedCounter = .{};
pub var fuse_flush_clean_fastpath: counters.ShardedCounter = .{};
/// `fuse_open_enosys`: OPENs a no-open session answered ENOSYS — the
/// latch's whole cost: the OPENs in flight when the first was answered.
pub var fuse_open_enosys: counters.ShardedCounter = .{};
/// `fuse_flush_drains`: no-open FLUSHes the data lane drained (the probe
/// found custody); `fuse_flush_inline_clean`: FLUSHes the drain worker
/// answered with nothing to drain.
pub var fuse_flush_drains: counters.ShardedCounter = .{};
pub var fuse_flush_inline_clean: counters.ShardedCounter = .{};
/// `fuse_flush_drains_deferred`: no-open FLUSHes with custody on an ino a
/// FLUSH drained less than the coalescing window ago — the drain deferred
/// to the reclaim cadence's next tick, the reply at once (a close burst:
/// a process tree's children closing their copies of one fd, an
/// open-append-close loop).
pub var fuse_flush_drains_deferred: counters.ShardedCounter = .{};
/// `fuse_flush_enosys`: FLUSHes the timer posture answered ENOSYS — the
/// `no_flush` latch's whole cost: the FLUSHes in flight when the first was
/// answered (one per mount: the daemon's own close at ready).
pub var fuse_flush_enosys: counters.ShardedCounter = .{};
/// `fuse_no_open_releases`: RELEASEs reaching a no-open session — a file a
/// CREATE opened before the connection latched (its drain runs as the
/// control arm's).
pub var fuse_no_open_releases: counters.ShardedCounter = .{};
/// `fuse_owed_note_overflows`: a no-open WRITE whose owed note could not
/// be recorded (the owed set could not grow) — drained before its reply.
pub var fuse_owed_note_overflows: counters.ShardedCounter = .{};
/// `fuse_unsupported_opcodes`: ENOSYS replies to opcodes this daemon does
/// not serve (the kernel latches and stops asking — a count that keeps
/// growing names a kernel that does not latch).
pub var fuse_unsupported_opcodes: counters.ShardedCounter = .{};
/// `fuse_duplicate_inits`: a second INIT on a live session (EINVAL).
pub var fuse_duplicate_inits: counters.ShardedCounter = .{};
/// A handler returned with its obligation still owed (must stay 0).
pub var fuse_replies_synthesized: counters.Tripwire = .init("fuse_replies_synthesized");
/// A second reply on one obligation (must stay 0).
pub var fuse_reply_twice: counters.Tripwire = .init("fuse_reply_twice");
/// A reply the window could not hold (must stay 0: handlers write into the
/// window, so the bound is structural).
pub var fuse_replies_oversize: counters.Tripwire = .init("fuse_replies_oversize");
/// A MOVE class reached the reply (decision 0003 §X.1: the move gate
/// retries every one across the slot move; one answered EAGAIN here is an
/// op path the gate does not cover). Must stay 0.
pub var fuse_move_class_at_boundary: counters.Tripwire = .init("fuse_move_class_at_boundary");

/// The request header's identity fields the dispatcher needs.
pub const Meta = struct {
    unique: u64,
    nodeid: u64,
    uid: u32,
    gid: u32,
    pid: u32,
};

pub const Options = struct {
    fs: Filesystem,
    io: Io,
    registry: *watchdog.Registry,
    guards: *op_guard.Table,
    opens: *open_table.OpenTable,
    /// The data plane's shared-mode probe (`Probe.none` at rung 3).
    probe: op_guard.Probe = op_guard.Probe.none,
    /// `SQUEEZEFS_WRITE_SHARED` as read at mount.
    shared_enabled: bool = true,
    /// `SQUEEZEFS_FUSE_NO_OPEN` as read at mount (module doc); the open
    /// table takes the same posture at `init`.
    no_open: bool = false,
    /// No-open: a FLUSH with custody on an ino a FLUSH drained less than
    /// this long ago defers its drain to the reclaim cadence (the mount
    /// passes its tick; 0 = every FLUSH drains).
    drain_coalesce_ns: u64 = 0,
    /// `SQUEEZEFS_WRITEBACK_POSTURE` as read at mount (module doc); the
    /// open table and the filesystem's INIT take the same posture.
    writeback: open_table.Posture = .close,
};

pub fn Dispatcher(comptime Transport: type) type {
    seam.assertTransport(Transport);
    return struct {
        const Self = @This();

        transport: *Transport,
        fs: Filesystem,
        io: Io,
        registry: *watchdog.Registry,
        guards: *op_guard.Table,
        opens: *open_table.OpenTable,
        probe: op_guard.Probe,
        shared_enabled: bool,
        no_open: bool,
        drain_coalesce_ns: u64,
        writeback: open_table.Posture,
        /// Mainline zero-copy is granted PER OPEN FILE (`FOPEN_IO_URING_
        /// ZERO_COPY` on the OPEN/CREATE reply; decision 0003 §BE): the
        /// bit every regular-file open reply carries on such a session, 0
        /// elsewhere. Set at `initFilesystem` from the session's caps.
        zc_open_flag: u32 = 0,
        locks: Locks = .kernel,
        /// The bring-up's FUSE_SYNCFS probe (charter §3: whether syncfs(2)
        /// reaches this daemon is observed, never inferred from a version):
        /// `armSyncfsProbe` arms it, the first FUSE_SYNCFS to arrive while
        /// armed marks it seen and is served as the probe's,
        /// `endSyncfsProbe` reads and disarms it.
        syncfs_probe: std.atomic.Value(SyncfsProbe) = .init(.idle),

        pub const SyncfsProbe = enum(u8) { idle, armed, seen };

        /// Who answers `flock` and `fcntl` (decision 0005).
        pub const Locks = union(enum) {
            /// The kernel: it sends no lock call.
            kernel,
            /// This mount cannot serve locks: every call is ENOLCK (Q6).
            refused,
            /// No-open must be off: a lock ends with its file's RELEASE.
            served: *LockService,
        };
        pub const LockService = lock_service.Service(LockReply);

        /// The reply a waiting lock call left behind: FUSE-2's obligation,
        /// handed over from the handler that returned.
        pub const LockReply = struct {
            transport: *Transport,
            slot: Transport.SlotRef,
            unique: u64,

            pub fn answer(self: LockReply, e: linux.E) void {
                if (e == .SUCCESS) {
                    self.transport.submitReply(self.slot, codec.replyOk(self.unique));
                } else self.transport.failEnt(self.slot, self.unique, e);
            }
        };

        /// FUSE-2: exactly one reply per delivered request. The value owes
        /// a reply from construction; `reply`/`fail` consume it; `deinit`
        /// synthesizes a header-only EIO if nothing did.
        pub const Obligation = struct {
            transport: *Transport,
            slot: Transport.SlotRef,
            unique: u64,
            owed: bool = true,

            pub fn reply(self: *Obligation, r: codec.Reply) void {
                if (!self.owed) {
                    fuse_reply_twice.fire("a second reply on one obligation was dropped");
                    return;
                }
                self.owed = false;
                self.transport.submitReply(self.slot, r);
            }

            pub fn fail(self: *Obligation, errno: linux.E) void {
                if (!self.owed) {
                    fuse_reply_twice.fire("a second (error) reply on one obligation was dropped");
                    return;
                }
                self.owed = false;
                self.transport.failEnt(self.slot, self.unique, errno);
            }

            pub fn deinit(self: *Obligation) void {
                if (!self.owed) return;
                fuse_replies_synthesized.fire("handler returned without replying; -EIO synthesized");
                self.owed = false;
                self.transport.failEnt(self.slot, self.unique, .IO);
            }
        };

        pub fn init(transport: *Transport, opts: Options) Self {
            opts.opens.no_open = opts.no_open;
            opts.opens.posture = opts.writeback;
            return .{
                .transport = transport,
                .fs = opts.fs,
                .io = opts.io,
                .registry = opts.registry,
                .guards = opts.guards,
                .opens = opts.opens,
                .probe = opts.probe,
                .shared_enabled = opts.shared_enabled,
                .no_open = opts.no_open,
                .drain_coalesce_ns = opts.drain_coalesce_ns,
                .writeback = opts.writeback,
            };
        }

        /// After `init`, before the session.
        pub fn bindLocks(self: *Self, locks: Locks) void {
            if (locks == .served) assert(!self.no_open);
            self.locks = locks;
        }

        /// INTERRUPT of `unique`, on the thread that received it.
        pub fn interrupt(self: *Self, unique: u64) void {
            fuse_interrupts_received.inc();
            if (self.locks == .served) self.locks.served.interrupt(unique, clock.monotonicNs());
        }

        /// GETLK, SETLK and SETLKW: `.reply`, or `.parked` once the lock service
        /// owns the reply.
        fn lockCall(self: *Self, req: codec.Request, meta: Meta, slot: Transport.SlotRef, out: *codec.OutBuf) Error!union(enum) { reply: codec.Reply, parked, errno: linux.E } {
            const locks: *LockService = @as(?*LockService, switch (self.locks) {
                .kernel => {
                    fuse_unsupported_opcodes.inc();
                    return error.NotImplemented;
                },
                .refused => null,
                .served => |s| if (s.disabled()) null else s,
            }) orelse {
                lock_service.stats.cluster_lock_unavailable.inc();
                return .{ .errno = .NOLCK };
            };
            const in = switch (req) {
                .getlk, .setlk, .setlkw => |a| a,
                else => unreachable,
            };
            const flock = in.lk_flags & abi.FUSE_LK_FLOCK != 0;
            const call: lock_service.Call = .{
                .ino = meta.nodeid,
                .fh = in.fh,
                .lock_owner = in.owner,
                .kind = if (flock) .flock else .range,
                .range = if (flock) .whole else lock_service.Range.init(in.lk.start, in.lk.end) orelse return error.InvalidArgument,
                .pid = in.lk.pid,
                .tid = meta.pid,
            };
            const mode: ?lock_service.Mode = switch (in.lk.type) {
                linux.F.RDLCK => .read,
                linux.F.WRLCK => .write,
                linux.F.UNLCK => null,
                else => return error.InvalidArgument,
            };
            if (req == .getlk) {
                const by = locks.blocker(call, mode orelse return error.InvalidArgument) orelse
                    return .{ .reply = codec.replyLk(out, meta.unique, .{ .start = 0, .end = 0, .type = linux.F.UNLCK, .pid = 0 }) };
                return .{ .reply = codec.replyLk(out, meta.unique, .{ .start = by.range.start, .end = by.range.end, .type = if (by.mode == .read) linux.F.RDLCK else linux.F.WRLCK, .pid = by.pid }) };
            }
            const e = if (mode) |m| (if (req == .setlkw)
                locks.waitLock(call, m, meta.unique, self.transport.queueOf(slot), clock.monotonicNs(), .{ .transport = self.transport, .slot = slot, .unique = meta.unique }) orelse return .parked
            else
                locks.tryLock(call, m)) else locks.unlock(call);
            return if (e == .SUCCESS) .{ .reply = codec.replyOk(meta.unique) } else .{ .errno = e };
        }

        /// Before the prober's syncfs(2) on the mount.
        pub fn armSyncfsProbe(self: *Self) void {
            // Release: pairs with the handler's acquire CAS below.
            self.syncfs_probe.store(.armed, .release);
        }

        /// After the prober's syncfs(2) returned: whether a FUSE_SYNCFS
        /// arrived while armed (the kernel answers syncfs(2) only after
        /// its FUSE_SYNCFS was replied, so a sent one is seen by now).
        pub fn endSyncfsProbe(self: *Self) bool {
            // Acquire: pairs with the handler's release CAS.
            return self.syncfs_probe.swap(.idle, .acquire) == .seen;
        }

        /// A no-open FLUSH that found custody: coalesce it when a FLUSH
        /// drained this ino within the window (true = deferred to the
        /// reclaim cadence's next tick, nothing to drain now). An owed set
        /// that cannot grow drains now.
        fn deferFlushDrain(self: *Self, ino: u64) bool {
            if (self.drain_coalesce_ns == 0) return false;
            const now_ns = clock.monotonicNs();
            if (!self.opens.recentlyDrained(ino, now_ns, self.drain_coalesce_ns)) return false;
            self.opens.deferDrain(ino, now_ns) catch return false;
            fuse_flush_drains_deferred.inc();
            return true;
        }

        /// THE procedure (module doc). `lease` is the WRITE payload lease
        /// (released before the reply) — null for every other opcode.
        pub fn dispatch(self: *Self, req: codec.Request, meta: Meta, slot: Transport.SlotRef, lease: ?Transport.PayloadLease) void {
            const op = opcodeOf(req);
            switch (req) {
                .forget => |f| {
                    fuse_forgets.inc();
                    self.forgetOne(meta, meta.nodeid, f.nlookup);
                    self.releaseLease(lease);
                    return;
                },
                .batch_forget => |b| {
                    for (b.entries) |e| {
                        fuse_forgets.inc();
                        self.forgetOne(meta, e.nodeid, e.nlookup);
                    }
                    self.releaseLease(lease);
                    return;
                },
                .interrupt => |i| {
                    self.interrupt(i.unique);
                    self.releaseLease(lease);
                    return;
                },
                .notify_reply => {
                    self.releaseLease(lease);
                    return;
                },
                else => {},
            }

            var ob: Obligation = .{ .transport = self.transport, .slot = slot, .unique = meta.unique };
            defer ob.deinit();
            fuse_ops.inc();
            var trace = op_trace.OpTrace.begin(meta.unique, op_trace.OpClass.of(op));
            defer trace.finish();
            const wd = self.registry.claim(op, meta.nodeid, meta.unique);
            defer if (wd) |s| self.registry.release(s);
            // A rename's kernel holds BOTH parents' `i_rwsem` (`lock_rename`).
            if (wd) |s| switch (req) {
                .rename, .rename2 => |a| s.ino2 = a.newdir,
                else => {},
            };
            var ctx: Ctx = .{
                .unique = meta.unique,
                .uid = meta.uid,
                .gid = meta.gid,
                .pid = meta.pid,
                .io = self.io,
                .trace = &trace,
                .wd_slot = wd,
                .window = self.transport.replyWindow(slot),
                .kernel = true,
            };
            ctx.stage(.handler_entry);
            var out: codec.OutBuf = undefined;
            const outcome = switch (req) {
                .getlk, .setlk, .setlkw => if (self.lockCall(req, meta, slot, &out)) |r| switch (r) {
                    .reply => |reply| reply,
                    .errno => |e| codec.replyError(meta.unique, e),
                    // Answered elsewhere, perhaps already.
                    .parked => {
                        ob.owed = false;
                        return;
                    },
                } else |e| @as(Error!codec.Reply, e),
                else => self.run(req, meta, &ctx, &out, lease),
            };
            // The payload lease ends BEFORE the commit: the transport's gate
            // would otherwise park the reply until it did.
            self.releaseLease(lease);
            ctx.stage(.handler_return);
            if (outcome) |reply| {
                if (reply.oversize(ctx.window.len)) {
                    fuse_replies_oversize.fire("reply larger than the ent payload window; header-only EIO committed");
                    ob.fail(.IO);
                } else {
                    ob.reply(reply);
                }
            } else |err| {
                // The error IS the reply: header-only `-errno` through the
                // ONE table, by the transport's one non-reply exit. A move
                // class here escaped the move gate (the tripwire); any
                // other retryable answer names its cause at debug level.
                if (errors.isMoveClass(err)) {
                    fuse_move_class_at_boundary.fire("a move class reached the FUSE reply (EAGAIN to the application)");
                    log.warn("handler: {t} on ino {d} (unique {d}) answered EAGAIN for {s} — an op path the move gate does not cover", .{ op, meta.nodeid, meta.unique, @errorName(err) });
                } else if (errors.classOf(err) == .retryable) log.debug("handler: {t} on ino {d} (unique {d}) answered EAGAIN: {s}", .{ op, meta.nodeid, meta.unique, @errorName(err) });
                ob.fail(errors.toErrno(err));
            }
            ctx.stage(.reply_commit);
        }

        /// The FUSE drain worker's try-only answer to a LOOKUP or GETATTR
        /// (decision 0003 §AB.1), on the worker thread: the filesystem's
        /// `probe_lookup` / `probe_getattr`, the lookup reference noted as
        /// the lane would; null = any refusal (the lane re-asks the
        /// blocking op and answers it, errors included). Counted in
        /// `fuse_ops` and the class's latency like a lane answer.
        pub fn probeMeta(self: *Self, req: codec.Request, meta: Meta, out: *codec.OutBuf) ?codec.Reply {
            const op = opcodeOf(req);
            var trace = op_trace.OpTrace.begin(meta.unique, op_trace.OpClass.of(op));
            var ctx: Ctx = .{ .unique = meta.unique, .uid = meta.uid, .gid = meta.gid, .pid = meta.pid, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{}, .kernel = true };
            const reply: codec.Reply = switch (req) {
                .lookup => |a| blk: {
                    const e = self.fs.vtable.probe_lookup(self.fs.impl, &ctx, .{ .parent = meta.nodeid, .name = a.name }) catch return null;
                    self.noteEntry(e) catch return null;
                    break :blk codec.replyEntry(out, meta.unique, e);
                },
                .getattr => |a| codec.replyAttr(out, meta.unique, self.fs.vtable.probe_getattr(self.fs.impl, &ctx, .{ .ino = meta.nodeid, .fh = a.fh }) catch return null),
                // No-open: a close of a file holding no custody — the FLUSH
                // the kernel waits on, answered without a lane (module doc).
                // The timer posture: ENOSYS, the kernel's `no_flush` latch.
                .flush => |a| blk: {
                    if (self.locks == .served) {
                        // Releasing lands, and landing waits: the lane's.
                        if (self.locks.served.mayHold(meta.nodeid, a.lock_owner) or self.writeback != .timer) return null;
                        fuse_flush_inline_clean.inc();
                        break :blk codec.replyOk(meta.unique);
                    }
                    if (self.writeback == .timer) {
                        fuse_flush_enosys.inc();
                        break :blk codec.replyError(meta.unique, .NOSYS);
                    }
                    if (!self.no_open) return null;
                    const begun = self.opens.flushBegin(meta.nodeid);
                    self.fs.vtable.probe_flush(self.fs.impl, &ctx, .{ .ino = meta.nodeid, .fh = a.fh, .lock_owner = a.lock_owner, .drain = true }) catch {
                        // Custody: a burst's close coalesces here (no lane,
                        // no device wait); a lone close drains on the lane.
                        if (!self.deferFlushDrain(meta.nodeid)) return null;
                        break :blk codec.replyOk(meta.unique);
                    };
                    self.opens.flushEnd(meta.nodeid, begun);
                    fuse_flush_inline_clean.inc();
                    break :blk codec.replyOk(meta.unique);
                },
                else => return null,
            };
            fuse_ops.inc();
            trace.finish();
            return reply;
        }

        fn releaseLease(self: *Self, lease: ?Transport.PayloadLease) void {
            if (lease) |l| self.transport.releaseLease(l);
        }

        /// A ctx for the session-driven hooks (INIT negotiated, teardown,
        /// the worker-side FORGET hand-off): no reply window, no registry
        /// slot, the identity of the session itself.
        fn sessionCtx(self: *Self, trace: *op_trace.OpTrace) Ctx {
            return .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = self.io, .trace = trace, .wd_slot = null, .window = &.{} };
        }

        /// After INIT negotiated, before the session is ready. `zc_open`
        /// (decision 0003 §BE): the session is a mainline zero-copy one
        /// whose opens must be SERVED so the reply can grant zero-copy —
        /// the open posture becomes the control arm's (OPEN served,
        /// RELEASE counted, `FOPEN_NOFLUSH` on clean handles), whatever the
        /// mount read from `SQUEEZEFS_FUSE_NO_OPEN`; `zc_create_only` keeps
        /// zero-message opens and grants zero-copy to CREATE-opened files
        /// alone (the only reply a no-open connection still sends).
        pub fn initFilesystem(self: *Self, negotiated: u64, minor: u32, zc_open: bool, zc_create_only: bool) Error!void {
            if (zc_open) {
                self.no_open = false;
                self.opens.no_open = false;
                self.zc_open_flag = abi.FOPEN_IO_URING_ZERO_COPY;
            } else if (zc_create_only) {
                self.zc_open_flag = abi.FOPEN_IO_URING_ZERO_COPY;
            }
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var ctx = self.sessionCtx(&trace);
            try self.fs.vtable.init(self.fs.impl, &ctx, .{ .negotiated = negotiated, .minor = minor, .no_open = self.no_open, .writeback_timer = self.writeback == .timer, .serves_locks = self.locks == .served });
        }

        /// The open posture after INIT (the session's `no_open` may have
        /// been overridden by the zero-copy open arm).
        pub fn servesOpen(self: *const Self) bool {
            return !self.no_open;
        }

        /// The session's teardown hook (DESTROY arrived, or the connection
        /// died): the filesystem's dismount sweep.
        pub fn destroyFilesystem(self: *Self) void {
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var ctx = self.sessionCtx(&trace);
            self.fs.vtable.destroy(self.fs.impl, &ctx, .{});
        }

        /// The worker-side FORGET hand-off (one FORGET or one BATCH_FORGET
        /// entry, before the transport's auto-commit).
        pub fn forget(self: *Self, ino: u64, nlookup: u64) void {
            fuse_forgets.inc();
            self.forgetOne(.{ .unique = 0, .nodeid = ino, .uid = 0, .gid = 0, .pid = 0 }, ino, nlookup);
        }

        /// FORGET / one BATCH_FORGET entry: the table's exact return, then
        /// the filesystem's `forget` once per ino (the eviction fires on the
        /// LAST return of a tracked ino, so a batch's duplicates sum there).
        fn forgetOne(self: *Self, meta: Meta, ino: u64, nlookup: u64) void {
            const v = self.opens.returnLookups(ino, nlookup);
            if (v.evicted) {
                fuse_forget_evictions.inc();
                if (self.locks == .served) self.locks.served.forget(ino);
            }
            var trace = op_trace.OpTrace.begin(meta.unique, .other);
            defer trace.finish();
            var ctx: Ctx = .{ .unique = meta.unique, .uid = meta.uid, .gid = meta.gid, .pid = meta.pid, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{}, .kernel = true };
            self.fs.vtable.forget(self.fs.impl, &ctx, .{ .ino = ino, .nlookup = nlookup, .evicted = v.evicted });
        }

        fn noteEntry(self: *Self, e: filesystem.Entry) Error!void {
            if (e.isNegative()) return;
            try self.opens.noteLookup(e.nodeid);
        }

        /// READDIRPLUS: every positive entry in the packed window is a
        /// kernel lookup reference (FUSE-3k).
        fn noteDirentPlus(self: *Self, window: []const u8) Error!void {
            var off: usize = 0;
            while (off + abi.fuse_direntplus.NAME_OFFSET <= window.len) {
                const rec = abi.decodePrefix(abi.fuse_direntplus, window[off..]).?;
                if (rec.entry_out.nodeid != 0) try self.opens.noteLookup(rec.entry_out.nodeid);
                off += abi.fuse_direntplus.recordLen(rec.dirent.namelen);
            }
        }

        /// The held zero-copy payload's portable face (null: the bytes are
        /// in `data`, or this transport has no held leases). `ctx` points
        /// INTO the caller's lease, which outlives the filesystem's write
        /// (the lease is released after the reply) — never into a copy.
        fn heldPayload(lease: *const ?Transport.PayloadLease) ?filesystem.HeldPayload {
            if (Transport.PayloadLease != transport_slot.PayloadLease) return null;
            if (lease.* == null) return null;
            const l: *const Transport.PayloadLease = &lease.*.?;
            if (!l.held) return null;
            const Thunk = struct {
                fn extract(ctx: ?*anyopaque, io: Io) anyerror![]const u8 {
                    const lp: *const transport_slot.PayloadLease = @ptrCast(@alignCast(ctx.?));
                    return lp.bytes(io);
                }
            };
            return .{ .src = l.heldSource().?, .ctx = @ptrCast(@constCast(l)), .extract = &Thunk.extract };
        }

        fn isForeign(self: *const Self, ino: u64) bool {
            return if (self.fs.is_foreign) |f| f(self.fs.impl, ino) else false;
        }

        fn ScopedGuard(comptime G: type) type {
            return struct {
                io: Io,
                guard: ?G = null,
                handle: filesystem.OpGuardHandle = undefined,
                prev: ?*filesystem.OpGuardHandle = null,
                ctx: ?*Ctx = null,

                fn bind(self: *@This(), c: *Ctx, g: G) void {
                    self.guard = g;
                    self.handle = .{ .ctx = self, .release_fn = &releaseFn, .held = true };
                    self.prev = c.op_guard;
                    self.ctx = c;
                    c.op_guard = &self.handle;
                }

                fn releaseFn(p: *anyopaque) void {
                    const self: *@This() = @ptrCast(@alignCast(p));
                    if (self.guard) |g| {
                        self.guard = null;
                        g.release(self.io);
                    }
                }

                fn deinit(self: *@This()) void {
                    if (self.ctx) |c| c.op_guard = self.prev;
                    if (self.guard) |g| {
                        self.guard = null;
                        g.release(self.io);
                    }
                }
            };
        }

        fn run(self: *Self, req: codec.Request, meta: Meta, c: *Ctx, out: *codec.OutBuf, lease: ?Transport.PayloadLease) Error!codec.Reply {
            const fs = self.fs;
            const u = meta.unique;
            const ino = meta.nodeid;
            switch (req) {
                .lookup => |a| {
                    const e = try fs.vtable.lookup(fs.impl, c, .{ .parent = ino, .name = a.name });
                    try self.noteEntry(e);
                    return codec.replyEntry(out, u, e);
                },
                .getattr => |a| return codec.replyAttr(out, u, try fs.vtable.getattr(fs.impl, c, .{ .ino = ino, .fh = a.fh })),
                .setattr => |in| {
                    const attr = filesystem.SetAttr.fromWire(in, @bitCast(clock.realtimeCoarseNs()));
                    // A size change is the whole-truncate exclusive guard
                    // (taker list: "SETATTR iff size"); times/mode/owner
                    // ride the 4a guards alone. Skip for foreign slots so no
                    // local `op_guard` is held across a peer RPC.
                    var sg: ScopedGuard(op_guard.Guard) = .{ .io = self.io };
                    defer sg.deinit();
                    if (attr.size != null) {
                        if (!self.isForeign(ino)) {
                            sg.bind(c, self.guards.acquire(self.io, ino, .exclusive));
                        } else {
                            c.needs_local_op_guard = true;
                        }
                    }
                    return codec.replyAttr(out, u, try fs.vtable.setattr(fs.impl, c, .{ .ino = ino, .attr = attr }));
                },
                .readlink => {
                    const d = try fs.vtable.readlink(fs.impl, c, .{ .ino = ino });
                    return codec.replyData(u, c.window[0..d.len]);
                },
                .symlink => |a| {
                    const e = try fs.vtable.symlink(fs.impl, c, .{ .parent = ino, .name = a.name, .link = a.link });
                    try self.noteEntry(e);
                    return codec.replyEntry(out, u, e);
                },
                .mknod => |a| {
                    const e = try fs.vtable.mknod(fs.impl, c, .{ .parent = ino, .name = a.name, .mode = a.mode, .rdev = a.rdev, .umask = a.umask });
                    try self.noteEntry(e);
                    return codec.replyEntry(out, u, e);
                },
                .mkdir => |a| {
                    const e = try fs.vtable.mkdir(fs.impl, c, .{ .parent = ino, .name = a.name, .mode = a.mode, .umask = a.umask });
                    try self.noteEntry(e);
                    return codec.replyEntry(out, u, e);
                },
                .unlink => |a| {
                    try fs.vtable.unlink(fs.impl, c, .{ .parent = ino, .name = a.name });
                    return codec.replyOk(u);
                },
                .rmdir => |a| {
                    try fs.vtable.rmdir(fs.impl, c, .{ .parent = ino, .name = a.name });
                    return codec.replyOk(u);
                },
                .rename, .rename2 => |a| {
                    try fs.vtable.rename(fs.impl, c, .{ .parent = ino, .name = a.name, .newparent = a.newdir, .newname = a.newname, .flags = a.flags });
                    return codec.replyOk(u);
                },
                .link => |a| {
                    const e = try fs.vtable.link(fs.impl, c, .{ .ino = a.oldnodeid, .newparent = ino, .newname = a.newname });
                    try self.noteEntry(e);
                    return codec.replyEntry(out, u, e);
                },
                .open => |a| {
                    // No-open: the kernel latches `no_open` on this answer
                    // and opens locally (this file included) from now on.
                    if (self.no_open) {
                        fuse_open_enosys.inc();
                        return error.NotImplemented;
                    }
                    // ATOMIC_O_TRUNC: the kernel sends no SETATTR(size=0),
                    // so an O_TRUNC open IS the size set and takes the
                    // size setter's whole-truncate exclusive guard (taker
                    // list: "SETATTR iff size"); without it the truncate
                    // ran beside Shared-class writes admitted on `end ≤
                    // size` (`write_shared_class_violation`, fstests pass 2).
                    var sg: ScopedGuard(op_guard.Guard) = .{ .io = self.io };
                    defer sg.deinit();
                    if (a.flags & filesystem.O_TRUNC != 0) {
                        if (!self.isForeign(ino)) {
                            sg.bind(c, self.guards.acquire(self.io, ino, .exclusive));
                        } else {
                            c.needs_local_op_guard = true;
                        }
                    }
                    const o = try fs.vtable.open(fs.impl, c, .{ .ino = ino, .flags = a.flags, .open_flags = a.open_flags });
                    _ = try self.opens.addOpen(ino);
                    return codec.replyOpen(out, u, o.fh, o.open_flags | self.zc_open_flag);
                },
                .opendir => |a| {
                    const o = try fs.vtable.opendir(fs.impl, c, .{ .ino = ino, .flags = a.flags, .open_flags = a.open_flags });
                    _ = try self.opens.addOpenDir(ino);
                    return codec.replyOpen(out, u, o.fh, o.open_flags);
                },
                .create => |a| {
                    const cr = try fs.vtable.create(fs.impl, c, .{ .parent = ino, .name = a.name, .mode = a.mode, .flags = a.flags, .umask = a.umask, .open_flags = a.open_flags });
                    try self.noteEntry(cr.entry);
                    // No-open: once the connection latched, no RELEASE comes
                    // for this file — a count would strand.
                    if (!self.no_open) _ = try self.opens.addOpen(cr.entry.nodeid);
                    return codec.replyCreate(out, u, cr.entry, cr.fh, cr.open_flags | self.zc_open_flag);
                },
                .read => |r| {
                    const d = try fs.vtable.read(fs.impl, c, .{ .ino = ino, .fh = r.fh, .offset = r.offset, .size = r.size, .flags = r.flags });
                    // A short reply zero-completes the window to the
                    // request's size (the copy path's page_zeroing; under
                    // zero-copy the bytes are already the kernel's). The
                    // O_DIRECT flag is the FILE's, not the path's: an mmap
                    // fault or readahead of an O_DIRECT fd is a page-cache
                    // fill that owes the same zeros (fstests generic/263),
                    // and a direct read's user buffer is `size` long.
                    var reply = codec.replyRead(u, c.window[0..d.len], r.size);
                    reply.zero_pad = codec.readZeroTail(c.window, reply.body.len, r.size);
                    return reply;
                },
                .write => |w| {
                    // R2-M2: a zero-length write has no side effects at all.
                    if (w.in.size == 0) return codec.replyWrite(out, u, 0);
                    const end = try op_guard.validateRange(w.in.offset, w.in.size, MAX_FILE_SIZE);
                    var sg: ScopedGuard(op_guard.Admission) = .{ .io = self.io };
                    defer sg.deinit();
                    var class: op_guard.Class = .entire_op;
                    var shared_size: ?u64 = null;
                    if (!self.isForeign(ino)) {
                        var adm = op_guard.admitWrite(self.guards, self.io, self.probe, self.shared_enabled, ino, w.in.offset, end);
                        // The classifier's verdict over the data plane's RAM
                        // snapshot (a resident striped write within the size
                        // floor is Shared; everything else is exclusive).
                        const candidate: op_guard.Class = if (adm.shared_snapshot) |snap| op_guard.classify(snap.classifyInput(end)) else .entire_op;
                        class = adm.finalize(candidate);
                        // The exact snapshot travels with the Shared class: under
                        // this SHARED guard no size set, extension or layout
                        // transition runs (each holds it exclusive), so the size
                        // and the kind it names stand for the whole op.
                        shared_size = if (class == .shared and adm.shared_snapshot.?.striped_passthrough) adm.shared_snapshot.?.meta_size else null;
                        sg.bind(c, adm);
                    } else {
                        c.needs_local_op_guard = true;
                    }
                    c.stage(.write_locked);
                    const wr = try fs.vtable.write(fs.impl, c, .{ .ino = ino, .fh = w.in.fh, .offset = w.in.offset, .data = w.data, .held = heldPayload(&lease), .class = class, .shared_size = shared_size, .write_flags = w.in.write_flags, .flags = w.in.flags });
                    if (wr.durable) {
                        self.opens.noteDurableWrite(ino);
                    } else {
                        self.opens.noteWrite(ino, clock.monotonicNs()) catch {
                            // The owed set could not grow: drain now, under the
                            // write's guard ((1) → (3), the truncate's own settle
                            // order) — custody no FLUSH may cover is never unowed.
                            fuse_owed_note_overflows.inc();
                            try fs.vtable.flush(fs.impl, c, .{ .ino = ino, .fh = w.in.fh, .lock_owner = 0, .drain = true });
                        };
                    }
                    return codec.replyWrite(out, u, wr.size);
                },
                .flush => |a| {
                    // A process closed a descriptor: its POSIX locks on the
                    // file end before close(2) returns. Never ENOSYS here:
                    // the kernel would send no FLUSH again.
                    if (self.locks == .served) {
                        self.locks.served.flush(ino, a.lock_owner);
                        if (self.writeback == .timer or !self.opens.isDirty(ino)) return codec.replyOk(u);
                    }
                    // The timer posture: the kernel latches `no_flush` on
                    // this answer and every later close is local.
                    if (self.writeback == .timer) {
                        fuse_flush_enosys.inc();
                        return error.NotImplemented;
                    }
                    if (self.no_open) {
                        // The probe found custody (or this FLUSH took the
                        // lane outright): the drain, then the reply close(2)
                        // waits on — unless a FLUSH drained this ino within
                        // the coalescing window (a close burst).
                        if (self.deferFlushDrain(ino)) return codec.replyOk(u);
                        const begun = self.opens.flushBegin(ino);
                        try fs.vtable.flush(fs.impl, c, .{ .ino = ino, .fh = a.fh, .lock_owner = a.lock_owner, .drain = true });
                        self.opens.flushEnd(ino, begun);
                        self.opens.markDrained(ino, clock.monotonicNs());
                        fuse_flush_drains.inc();
                        return codec.replyOk(u);
                    }
                    if (!self.opens.isDirty(ino)) {
                        fuse_flush_clean_fastpath.inc();
                        return error.NotImplemented;
                    }
                    try fs.vtable.flush(fs.impl, c, .{ .ino = ino, .fh = a.fh, .lock_owner = a.lock_owner });
                    return codec.replyOk(u);
                },
                .release => |a| {
                    if (self.locks == .served) self.locks.served.release(a.fh);
                    if (self.no_open) fuse_no_open_releases.inc() else if (!self.opens.isDirty(ino)) fuse_release_clean_fastpath.inc();
                    // Errors never reach close(2): the count drops whatever the
                    // filesystem answered, so "last close" is exact.
                    const r = fs.vtable.release(fs.impl, c, .{ .ino = ino, .fh = a.fh, .flags = a.flags, .lock_owner = a.lock_owner, .flush = a.release_flags & abi.FUSE_RELEASE_FLUSH != 0 });
                    _ = self.opens.removeOpen(ino);
                    try r;
                    return codec.replyOk(u);
                },
                .releasedir => |a| {
                    const r = fs.vtable.releasedir(fs.impl, c, .{ .ino = ino, .fh = a.fh, .flags = a.flags, .lock_owner = a.lock_owner, .flush = false });
                    _ = self.opens.removeOpen(ino);
                    try r;
                    return codec.replyOk(u);
                },
                .fsync => |a| {
                    try fs.vtable.fsync(fs.impl, c, .{ .ino = ino, .fh = a.fh, .datasync = a.datasync });
                    return codec.replyOk(u);
                },
                .fsyncdir => |a| {
                    try fs.vtable.fsyncdir(fs.impl, c, .{ .ino = ino, .fh = a.fh, .datasync = a.datasync });
                    return codec.replyOk(u);
                },
                .syncfs => {
                    // Acq_rel: pairs with `armSyncfsProbe`'s release store
                    // and `endSyncfsProbe`'s acquire swap.
                    const probe = self.syncfs_probe.cmpxchgStrong(.armed, .seen, .acq_rel, .acquire) == null;
                    try fs.vtable.syncfs(fs.impl, c, .{ .ino = ino, .probe = probe });
                    return codec.replyOk(u);
                },
                .readdir => |r| {
                    const d = try fs.vtable.readdir(fs.impl, c, .{ .ino = ino, .fh = r.fh, .offset = r.offset, .size = r.size, .flags = r.flags });
                    return codec.replyData(u, c.window[0..d.len]);
                },
                .readdirplus => |r| {
                    const d = try fs.vtable.readdirplus(fs.impl, c, .{ .ino = ino, .fh = r.fh, .offset = r.offset, .size = r.size, .flags = r.flags });
                    try self.noteDirentPlus(c.window[0..d.len]);
                    return codec.replyData(u, c.window[0..d.len]);
                },
                .statfs => return codec.replyStatfs(out, u, try fs.vtable.statfs(fs.impl, c, .{ .ino = ino })),
                .setxattr => |a| {
                    try fs.vtable.setxattr(fs.impl, c, .{ .ino = ino, .name = a.name, .value = a.value, .flags = a.flags });
                    return codec.replyOk(u);
                },
                .getxattr => |a| return xattrReply(out, u, try fs.vtable.getxattr(fs.impl, c, .{ .ino = ino, .name = a.name, .size = a.size }), c.window),
                .listxattr => |a| return xattrReply(out, u, try fs.vtable.listxattr(fs.impl, c, .{ .ino = ino, .size = a.size }), c.window),
                .removexattr => |a| {
                    try fs.vtable.removexattr(fs.impl, c, .{ .ino = ino, .name = a.name });
                    return codec.replyOk(u);
                },
                .access => |a| {
                    try fs.vtable.access(fs.impl, c, .{ .ino = ino, .mask = a.mask });
                    return codec.replyOk(u);
                },
                .bmap => |a| {
                    const b = try fs.vtable.bmap(fs.impl, c, .{ .ino = ino, .blocksize = a.blocksize, .block = a.block });
                    return codec.replyBmap(out, u, b.block);
                },
                .ioctl => |a| {
                    // A flag SET (FS_IOC_SETFLAGS/FSSETXATTR) changes the
                    // inode's write law: the whole-inode exclusive guard, so
                    // no kernel write runs beside it and the inode's direct
                    // WRITE leases are recalled before the hold (decision
                    // 0003 §AY); a GET and every other command take none.
                    var sg: ScopedGuard(op_guard.Guard) = .{ .io = self.io };
                    defer sg.deinit();
                    if (inode_flags.isSetCommand(a.in.cmd)) {
                        if (!self.isForeign(ino)) {
                            sg.bind(c, self.guards.acquire(self.io, ino, .exclusive));
                        } else {
                            c.needs_local_op_guard = true;
                        }
                    }
                    const r = try fs.vtable.ioctl(fs.impl, c, .{ .ino = ino, .fh = a.in.fh, .flags = a.in.flags, .cmd = a.in.cmd, .arg = a.in.arg, .in = a.data, .out_size = a.in.out_size });
                    return codec.replyIoctl(out, u, r.out, c.window[filesystem.IOCTL_DATA_OFFSET..][0..r.data_len]);
                },
                .poll => |p| {
                    const r = try fs.vtable.poll(fs.impl, c, .{ .ino = ino, .fh = p.fh, .kh = p.kh, .flags = p.flags, .events = p.events });
                    return codec.replyPoll(out, u, r.revents);
                },
                .fallocate => |a| {
                    // A layout change of the whole file (a reservation, a
                    // punch, a shift — charter §6.6): the whole-truncate
                    // EXCLUSIVE guard, as SETATTR-size takes it (taker
                    // list: "FALLOCATE").
                    var sg: ScopedGuard(op_guard.Guard) = .{ .io = self.io };
                    defer sg.deinit();
                    if (!self.isForeign(ino)) {
                        sg.bind(c, self.guards.acquire(self.io, ino, .exclusive));
                    } else {
                        c.needs_local_op_guard = true;
                    }
                    try fs.vtable.fallocate(fs.impl, c, .{ .ino = ino, .fh = a.fh, .offset = a.offset, .length = a.length, .mode = a.mode });
                    return codec.replyOk(u);
                },
                .lseek => |a| {
                    const r = try fs.vtable.lseek(fs.impl, c, .{ .ino = ino, .fh = a.fh, .offset = a.offset, .whence = a.whence });
                    return codec.replyLseek(out, u, r.offset);
                },
                .copy_file_range => |a| {
                    // Level (1): canonical pair exclusive guard on (src, dest)
                    // (recalls direct WRITE leases on both and collapses to one
                    // guard when both hash to the same stripe or are identical).
                    var sg: ScopedGuard(op_guard.PairGuard) = .{ .io = self.io };
                    defer sg.deinit();
                    if (!self.isForeign(ino) and !self.isForeign(a.nodeid_out)) {
                        sg.bind(c, self.guards.acquirePair(self.io, ino, .exclusive, a.nodeid_out, .exclusive));
                    } else {
                        c.needs_local_op_guard = true;
                    }
                    const r = try fs.vtable.copy_file_range(fs.impl, c, .{ .ino_in = ino, .fh_in = a.fh_in, .off_in = a.off_in, .ino_out = a.nodeid_out, .fh_out = a.fh_out, .off_out = a.off_out, .len = a.len, .flags = a.flags });
                    if (r.size != 0 and !r.durable) {
                        self.opens.noteWrite(a.nodeid_out, clock.monotonicNs()) catch {
                            fuse_owed_note_overflows.inc();
                            try fs.vtable.flush(fs.impl, c, .{ .ino = a.nodeid_out, .fh = a.fh_out, .lock_owner = 0, .drain = true });
                        };
                    }
                    return codec.replyWrite(out, u, r.size);
                },
                .destroy => {
                    fs.vtable.destroy(fs.impl, c, .{});
                    return codec.replyOk(u);
                },
                .init => {
                    fuse_duplicate_inits.inc();
                    log.warn("FUSE_INIT on a live session (unique {d}): the kernel negotiates once per connection — refusing EINVAL", .{u});
                    return error.InvalidArgument;
                },
                .unsupported => {
                    fuse_unsupported_opcodes.inc();
                    return error.NotImplemented;
                },
                // Routed before `run`.
                .forget, .batch_forget, .interrupt, .notify_reply, .getlk, .setlk, .setlkw => unreachable,
            }
        }

        fn xattrReply(out: *codec.OutBuf, unique: u64, x: filesystem.Xattr, window: []const u8) codec.Reply {
            return switch (x) {
                .size => |n| codec.replyXattrSize(out, unique, n),
                .data => |len| codec.replyData(unique, window[0..len]),
            };
        }
    };
}

/// The opcode of a decoded request (the watchdog kind; every opcode
/// registers — ledger L14).
pub fn opcodeOf(req: codec.Request) abi.Opcode {
    return switch (req) {
        .unsupported => |op| op,
        inline else => |_, tag| @field(abi.Opcode, @tagName(tag)),
    };
}

// ---------------------------------------------------------------------------
// Tests: the lifecycle over the loopback transport and a scripted
// filesystem (the POSIX suite over a real filesystem is `kv_fs.zig`'s).
// ---------------------------------------------------------------------------

const testing = std.testing;
const Loopback = seam.Loopback;
const LoopDispatcher = Dispatcher(Loopback);

/// A filesystem whose every op is scripted by a verdict word, so each
/// lifecycle arm is reachable deterministically.
const Scripted = struct {
    verdict: Error!void = {},
    forgets: u32 = 0,
    last_forget: ?filesystem.ForgetArgs = null,
    destroyed: u32 = 0,
    entry_ino: u64 = 50,
    /// A hook run inside `write` (the INTERRUPT test parks here).
    write_hook: ?*const fn (*Scripted) void = null,
    writes: u32 = 0,
    /// A READ serves this many bytes (the window beyond is left as found).
    short_read: ?usize = null,
    syncfs_calls: u32 = 0,
    syncfs_inos: [2]u64 = @splat(0),
    /// The SYNCFS calls that carried the bring-up probe's mark.
    syncfs_probes: u32 = 0,
    open_calls: u32 = 0,
    /// FLUSHes that carried the no-open drain.
    flush_drains: u32 = 0,
    /// The ino holds write custody: `probe_flush` declines, a drain clears.
    custody: bool = false,
    init_no_open: ?bool = null,
    init_writeback_timer: ?bool = null,

    fn entry(self: *Scripted) filesystem.Entry {
        var a = abi.zeroed(abi.fuse_attr);
        a.ino = self.entry_ino;
        a.mode = 0o100644;
        return .{ .nodeid = self.entry_ino, .entry_ttl_ns = 1_000_000_000, .attr_ttl_ns = 500_000_000, .attr = a };
    }

    pub fn lookup(self: *Scripted, c: *Ctx, _: filesystem.LookupArgs) Error!filesystem.Entry {
        c.stage(.meta_backend_start);
        try self.verdict;
        c.stage(.meta_backend_done);
        return self.entry();
    }
    pub fn create(self: *Scripted, _: *Ctx, _: filesystem.CreateArgs) Error!filesystem.Created {
        try self.verdict;
        return .{ .entry = self.entry(), .fh = 9, .open_flags = abi.FOPEN_KEEP_CACHE };
    }
    pub fn open(self: *Scripted, _: *Ctx, _: filesystem.OpenArgs) Error!filesystem.Opened {
        self.open_calls += 1;
        try self.verdict;
        return .{ .fh = 9, .open_flags = 0 };
    }
    pub fn release(self: *Scripted, _: *Ctx, _: filesystem.ReleaseArgs) Error!void {
        try self.verdict;
    }
    pub fn flush(self: *Scripted, _: *Ctx, a: filesystem.FlushArgs) Error!void {
        try self.verdict;
        if (a.drain) {
            self.flush_drains += 1;
            self.custody = false;
        }
    }
    pub fn probe_flush(self: *Scripted, _: *Ctx, _: filesystem.FlushArgs) Error!void {
        if (self.custody) return error.WouldBlock;
    }
    pub fn init(self: *Scripted, _: *Ctx, a: filesystem.InitArgs) Error!void {
        self.init_no_open = a.no_open;
        self.init_writeback_timer = a.writeback_timer;
    }
    pub fn read(self: *Scripted, c: *Ctx, a: filesystem.ReadArgs) Error!filesystem.Data {
        try self.verdict;
        const n = @min(self.short_read orelse a.size, c.window.len);
        @memset(c.window[0..n], 0xAB);
        return .{ .len = n };
    }
    pub fn write(self: *Scripted, _: *Ctx, a: filesystem.WriteArgs) Error!filesystem.Written {
        if (self.write_hook) |h| h(self);
        try self.verdict;
        self.writes += 1;
        return .{ .size = @intCast(a.data.len) };
    }
    pub fn readdirplus(self: *Scripted, c: *Ctx, a: filesystem.ReaddirArgs) Error!filesystem.Data {
        try self.verdict;
        var w = codec.DirentPlusWriter.init(c.window, a.size);
        var dot = self.entry();
        dot.nodeid = 0;
        w.add(dot, 1, ".") catch return error.InputOutput;
        var e1 = self.entry();
        e1.nodeid = 60;
        e1.attr.ino = 60;
        var e2 = self.entry();
        e2.nodeid = 61;
        e2.attr.ino = 61;
        w.add(e1, 3, "one") catch return error.InputOutput;
        w.add(e2, 4, "two") catch return error.InputOutput;
        return .{ .len = w.len };
    }
    pub fn syncfs(self: *Scripted, _: *Ctx, a: filesystem.SyncfsArgs) Error!void {
        try self.verdict;
        self.syncfs_inos[self.syncfs_calls % self.syncfs_inos.len] = a.ino;
        self.syncfs_calls += 1;
        if (a.probe) self.syncfs_probes += 1;
    }
    pub fn forget(self: *Scripted, _: *Ctx, a: filesystem.ForgetArgs) void {
        self.forgets += 1;
        self.last_forget = a;
    }
    pub fn destroy(self: *Scripted, _: *Ctx, _: filesystem.DestroyArgs) void {
        self.destroyed += 1;
    }
};

const Rig = struct {
    lb: Loopback,
    reg: watchdog.Registry,
    guards: op_guard.Table,
    opens: open_table.OpenTable,
    fsi: Scripted = .{},
    d: LoopDispatcher = undefined,

    fn init(self: *Rig) !void {
        return self.initPosture(false);
    }

    fn initPosture(self: *Rig, no_open: bool) !void {
        return self.initWriteback(no_open, .close);
    }

    fn initWriteback(self: *Rig, no_open: bool, writeback: open_table.Posture) !void {
        self.lb = try Loopback.init(testing.allocator, 8, 4096);
        self.reg = try watchdog.Registry.init(testing.allocator, 1);
        self.guards = try op_guard.Table.init(testing.allocator, 64);
        self.opens = try open_table.OpenTable.init(testing.allocator, 64);
        self.fsi = .{};
        self.d = LoopDispatcher.init(&self.lb, .{ .fs = Filesystem.of(Scripted, &self.fsi), .io = testing.io, .registry = &self.reg, .guards = &self.guards, .opens = &self.opens, .no_open = no_open, .writeback = writeback });
    }

    fn deinit(self: *Rig) void {
        self.opens.deinit();
        self.guards.deinit();
        self.reg.deinit();
        self.lb.deinit();
    }

    fn meta(unique: u64, nodeid: u64) Meta {
        return .{ .unique = unique, .nodeid = nodeid, .uid = 1000, .gid = 1000, .pid = 42 };
    }
};

test "every reply-owing arm commits exactly once: success, a handler errno through the one table, ENOSYS for an unserved opcode, EINVAL for a duplicate INIT, OK for DESTROY" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const ops0 = fuse_ops.load();
    const s0 = Loopback.slot(0);
    rig.d.dispatch(.{ .lookup = .{ .name = "a" } }, Rig.meta(2, 1), s0, null);
    try testing.expectEqual(@as(u32, 1), rig.lb.replyCount(s0));
    const e = rig.lb.outAs(s0, abi.fuse_entry_out).?;
    try testing.expectEqual(@as(u64, 50), e.nodeid);
    try testing.expectEqual(@as(u64, 1), rig.opens.get(50).?.lookups);
    // A handler error: its errno, header-only.
    rig.fsi.verdict = error.FileNotFound;
    rig.d.dispatch(.{ .lookup = .{ .name = "b" } }, Rig.meta(4, 1), s0, null);
    try testing.expectEqual(@as(u32, 2), rig.lb.replyCount(s0));
    try testing.expectEqual(linux.E.NOENT, rig.lb.captured(s0).?.errno().?);
    try testing.expectEqual(@as(u64, 1), rig.opens.get(50).?.lookups);
    rig.fsi.verdict = {};
    // Unserved: ENOSYS; the kernel latches.
    const un0 = fuse_unsupported_opcodes.load();
    rig.d.dispatch(.{ .getattr = .{ .flags = 0, .fh = null } }, Rig.meta(6, 50), s0, null);
    try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s0).?.errno().?);
    rig.d.dispatch(.{ .unsupported = abi.Opcode.fromInt(52) }, Rig.meta(8, 1), s0, null);
    try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s0).?.errno().?);
    try testing.expectEqual(un0 + 1, fuse_unsupported_opcodes.load());
    rig.d.dispatch(.{ .init = .{ .in = abi.zeroed(abi.fuse_init_in), .raw_len = 16 } }, Rig.meta(10, 0), s0, null);
    try testing.expectEqual(linux.E.INVAL, rig.lb.captured(s0).?.errno().?);
    rig.d.dispatch(.destroy, Rig.meta(12, 0), s0, null);
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s0).?.errno());
    try testing.expectEqual(@as(u32, 1), rig.fsi.destroyed);
    try testing.expectEqual(@as(u32, 6), rig.lb.replyCount(s0));
    try testing.expectEqual(ops0 + 6, fuse_ops.load());
    try testing.expectEqual(@as(u32, 0), rig.reg.inFlight());
    try testing.expectEqual(@as(u64, 0), counters.tripwireCount("fuse_replies_synthesized"));
    try testing.expectEqual(@as(u64, 0), counters.tripwireCount("fuse_reply_twice"));
}

/// A classical device read of FUSE_SYNCFS (opcode 50): the header on the
/// root's nodeid and `fuse_syncfs_in{padding}` — what `fuse_sync_fs` sends
/// on syncfs(2) once the connection propagates it.
fn syncfsRequest(buf: *[64]u8, unique: u64) !codec.Request {
    const body_len = 8;
    buf[0..40].* = abi.encode(abi.fuse_in_header{ .len = 40 + body_len, .opcode = 50, .unique = unique, .nodeid = abi.FUSE_ROOT_ID, .uid = 0, .gid = 0, .pid = 4242, .total_extlen = 0, .padding = 0 });
    @memset(buf[40..][0..body_len], 0);
    return codec.parse(try codec.Delivery.fromClassical(buf, 40 + body_len));
}

test "FUSE_SYNCFS (opcode 50) decodes and reaches the filesystem's syncfs once with the request's nodeid, replying OK; a handler error is its errno; a filesystem without syncfs answers ENOSYS (the kernel clears fc->sync_fs and stops asking)" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const s = Loopback.slot(2);
    var buf: [64]u8 = undefined;
    const un0 = fuse_unsupported_opcodes.load();
    rig.d.dispatch(try syncfsRequest(&buf, 2), Rig.meta(2, abi.FUSE_ROOT_ID), s, null);
    try testing.expectEqual(@as(u32, 1), rig.lb.replyCount(s));
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s).?.errno());
    try testing.expectEqual(@as(u32, 1), rig.fsi.syncfs_calls);
    try testing.expectEqual(abi.FUSE_ROOT_ID, rig.fsi.syncfs_inos[0]);
    try testing.expectEqual(un0, fuse_unsupported_opcodes.load());
    // A failed drain is the application's syncfs(2) errno.
    rig.fsi.verdict = error.InputOutput;
    rig.d.dispatch(try syncfsRequest(&buf, 4), Rig.meta(4, abi.FUSE_ROOT_ID), s, null);
    try testing.expectEqual(linux.E.IO, rig.lb.captured(s).?.errno().?);
    rig.fsi.verdict = {};
    // No syncfs in the filesystem: ENOSYS.
    const Bare = struct {};
    var bare: Bare = .{};
    var d2 = LoopDispatcher.init(&rig.lb, .{ .fs = Filesystem.of(Bare, &bare), .io = testing.io, .registry = &rig.reg, .guards = &rig.guards, .opens = &rig.opens });
    d2.dispatch(try syncfsRequest(&buf, 6), Rig.meta(6, abi.FUSE_ROOT_ID), s, null);
    try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s).?.errno().?);
    try testing.expectEqual(@as(u32, 3), rig.lb.replyCount(s));
    try testing.expectEqual(@as(u32, 0), rig.reg.inFlight());
}

test "the bring-up's FUSE_SYNCFS probe (charter §3): armed, the FIRST FUSE_SYNCFS to arrive is the probe's — served whole by the filesystem with `probe` set, replied OK, and `endSyncfsProbe` reads it arrived; one that arrives unarmed (an application's syncfs) carries no mark; an armed probe that no FUSE_SYNCFS reached reads absent (a kernel that never sends it); each end disarms" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const s = Loopback.slot(2);
    var buf: [64]u8 = undefined;
    // No FUSE_SYNCFS while armed: absent, and the probe is spent.
    rig.d.armSyncfsProbe();
    try testing.expect(!rig.d.endSyncfsProbe());
    rig.d.dispatch(try syncfsRequest(&buf, 2), Rig.meta(2, abi.FUSE_ROOT_ID), s, null);
    try testing.expectEqual(@as(u32, 1), rig.fsi.syncfs_calls);
    try testing.expectEqual(@as(u32, 0), rig.fsi.syncfs_probes);
    // Armed: the next FUSE_SYNCFS is the probe's, served whole.
    rig.d.armSyncfsProbe();
    rig.d.dispatch(try syncfsRequest(&buf, 4), Rig.meta(4, abi.FUSE_ROOT_ID), s, null);
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s).?.errno());
    try testing.expectEqual(@as(u32, 2), rig.fsi.syncfs_calls);
    try testing.expectEqual(@as(u32, 1), rig.fsi.syncfs_probes);
    // A second one inside the same window (a host-wide sync beside it) is
    // an application's: one probe mark per arming.
    rig.d.dispatch(try syncfsRequest(&buf, 6), Rig.meta(6, abi.FUSE_ROOT_ID), s, null);
    try testing.expectEqual(@as(u32, 3), rig.fsi.syncfs_calls);
    try testing.expectEqual(@as(u32, 1), rig.fsi.syncfs_probes);
    try testing.expect(rig.d.endSyncfsProbe());
    // Disarmed: later ones carry no mark and a fresh end reads absent.
    rig.d.dispatch(try syncfsRequest(&buf, 8), Rig.meta(8, abi.FUSE_ROOT_ID), s, null);
    try testing.expectEqual(@as(u32, 1), rig.fsi.syncfs_probes);
    try testing.expect(!rig.d.endSyncfsProbe());
    try testing.expectEqual(@as(u32, 4), rig.lb.replyCount(s));
}

test "FORGET and BATCH_FORGET never reply; the filesystem's forget runs once per entry with the table's verdict; INTERRUPT is counted and ignored; NOTIFY_REPLY is silent" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const s = Loopback.slot(1);
    rig.d.dispatch(.{ .lookup = .{ .name = "a" } }, Rig.meta(2, 1), s, null);
    rig.d.dispatch(.{ .lookup = .{ .name = "a" } }, Rig.meta(4, 1), s, null);
    try testing.expectEqual(@as(u64, 2), rig.opens.get(50).?.lookups);
    const int0 = fuse_interrupts_received.load();
    const f0 = fuse_forgets.load();
    const ev0 = fuse_forget_evictions.load();
    // A partial forget: not evicted, nothing replied.
    rig.d.dispatch(.{ .forget = .{ .nlookup = 1 } }, Rig.meta(6, 50), s, null);
    try testing.expectEqual(@as(u32, 1), rig.fsi.forgets);
    try testing.expect(!rig.fsi.last_forget.?.evicted);
    try testing.expectEqual(@as(u64, 1), rig.opens.get(50).?.lookups);
    // The batch carries the rest plus an untracked ino.
    const entries = [_]abi.fuse_forget_one{ .{ .nodeid = 50, .nlookup = 1 }, .{ .nodeid = 777, .nlookup = 3 } };
    rig.d.dispatch(.{ .batch_forget = .{ .entries = &entries } }, Rig.meta(8, 0), s, null);
    try testing.expectEqual(@as(u32, 3), rig.fsi.forgets);
    try testing.expect(rig.fsi.last_forget.?.evicted);
    try testing.expectEqual(@as(u64, 777), rig.fsi.last_forget.?.ino);
    try testing.expectEqual(@as(u64, 3), rig.fsi.last_forget.?.nlookup);
    try testing.expectEqual(@as(?open_table.Entry, null), rig.opens.get(50));
    try testing.expectEqual(f0 + 3, fuse_forgets.load());
    try testing.expectEqual(ev0 + 2, fuse_forget_evictions.load());
    rig.d.dispatch(.{ .interrupt = .{ .unique = 2 } }, Rig.meta(9, 0), s, null);
    rig.d.dispatch(.{ .notify_reply = .{ .offset = 0, .data = &.{} } }, Rig.meta(11, 0), s, null);
    try testing.expectEqual(int0 + 1, fuse_interrupts_received.load());
    // Two lookups replied; nothing else did.
    try testing.expectEqual(@as(u32, 2), rig.lb.replyCount(s));
}

test "open count: OPEN/CREATE count before the reply, RELEASE drops even on a handler error, clean handles take the fast paths and FLUSH answers ENOSYS; the WRITE lease is released before the reply" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const s = Loopback.slot(2);
    rig.d.dispatch(.{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, Rig.meta(2, 1), s, null);
    try testing.expectEqual(@as(u32, 1), rig.opens.get(50).?.count);
    try testing.expectEqual(@as(u64, 1), rig.opens.get(50).?.lookups);
    try testing.expectEqual(@as(usize, codec.MAX_OUT_LEN), rig.lb.captured(s).?.out_len);
    rig.d.dispatch(.{ .open = .{ .flags = 0, .open_flags = 0 } }, Rig.meta(4, 50), s, null);
    try testing.expectEqual(@as(u32, 2), rig.opens.get(50).?.count);
    // Clean: FLUSH is ENOSYS (the kernel's no_flush latch).
    const fl0 = fuse_flush_clean_fastpath.load();
    rig.d.dispatch(.{ .flush = .{ .fh = 9, .lock_owner = 0 } }, Rig.meta(6, 50), s, null);
    try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s).?.errno().?);
    try testing.expectEqual(fl0 + 1, fuse_flush_clean_fastpath.load());
    // A WRITE dirties the handle and releases its lease BEFORE the reply.
    const payload: [100]u8 = @splat(1);
    const win: abi.fuse_write_in = .{ .fh = 9, .offset = 0, .size = 100, .write_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    rig.d.dispatch(.{ .write = .{ .in = win, .data = &payload } }, Rig.meta(8, 50), s, .{ .idx = 2 });
    try testing.expectEqual(@as(u64, 1), rig.lb.leasesReleased());
    try testing.expectEqual(@as(u32, 100), rig.lb.outAs(s, abi.fuse_write_out).?.size);
    try testing.expect(rig.opens.isDirty(50));
    // A zero-length write: no handler call, no side effect, `written 0`.
    var zero = win;
    zero.size = 0;
    rig.d.dispatch(.{ .write = .{ .in = zero, .data = &.{} } }, Rig.meta(9, 50), s, null);
    try testing.expectEqual(@as(u32, 1), rig.fsi.writes);
    try testing.expectEqual(@as(u32, 0), rig.lb.outAs(s, abi.fuse_write_out).?.size);
    // A write past the 16 PiB ceiling is EFBIG before any guard.
    var far = win;
    far.offset = std.math.maxInt(u64) - 10;
    rig.d.dispatch(.{ .write = .{ .in = far, .data = &payload } }, Rig.meta(10, 50), s, null);
    try testing.expectEqual(linux.E.FBIG, rig.lb.captured(s).?.errno().?);
    // Dirty: FLUSH reaches the filesystem.
    rig.d.dispatch(.{ .flush = .{ .fh = 9, .lock_owner = 0 } }, Rig.meta(12, 50), s, null);
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s).?.errno());
    // RELEASE drops the count even when the filesystem errors (close(2)
    // never sees it; the count must stay exact).
    const rc0 = fuse_release_clean_fastpath.load();
    rig.fsi.verdict = error.InputOutput;
    rig.d.dispatch(.{ .release = .{ .fh = 9, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, Rig.meta(14, 50), s, null);
    try testing.expectEqual(linux.E.IO, rig.lb.captured(s).?.errno().?);
    try testing.expectEqual(@as(u32, 1), rig.opens.get(50).?.count);
    rig.fsi.verdict = {};
    rig.d.dispatch(.{ .release = .{ .fh = 9, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, Rig.meta(16, 50), s, null);
    try testing.expectEqual(@as(u32, 0), rig.opens.get(50).?.count);
    try testing.expectEqual(rc0, fuse_release_clean_fastpath.load());
    // The lookup reference is still the kernel's; the final FORGET evicts
    // with nothing stranded.
    const stranded0 = counters.tripwireCount("open_count_stranded");
    rig.d.dispatch(.{ .forget = .{ .nlookup = 1 } }, Rig.meta(18, 50), s, null);
    try testing.expectEqual(@as(?open_table.Entry, null), rig.opens.get(50));
    try testing.expectEqual(stranded0, counters.tripwireCount("open_count_stranded"));
    // The write admission ledger closed on the one write that reached the guard.
    try testing.expectEqual(@as(u32, 0), rig.guards.locks[rig.guards.stripeOf(50)].readerCount());
}

test "no-open (decision 0003 §AF): OPEN answers ENOSYS before the filesystem or a guard sees it (the kernel latches and opens locally); CREATE counts no open; a WRITE notes its ino owed; a FLUSH with no custody is answered by the worker's probe, one with custody declines it and the lane drains before the reply — never ENOSYS; the FLUSH covers what was noted before it; the final FORGET strands nothing; the filesystem learns the posture at INIT" {
    var rig: Rig = undefined;
    try rig.initPosture(true);
    defer rig.deinit();
    try testing.expect(rig.opens.no_open);
    try rig.d.initFilesystem(0, 45, false, false);
    try testing.expectEqual(@as(?bool, true), rig.fsi.init_no_open);
    const s = Loopback.slot(2);
    // CREATE: the entry's lookup reference, no open count.
    rig.d.dispatch(.{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, Rig.meta(2, 1), s, null);
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s).?.errno());
    try testing.expectEqual(@as(u32, 0), rig.opens.get(50).?.count);
    try testing.expectEqual(@as(u64, 1), rig.opens.get(50).?.lookups);
    // OPEN (an O_TRUNC one too): ENOSYS, the filesystem never asked, no
    // guard taken.
    const en0 = fuse_open_enosys.load();
    rig.d.dispatch(.{ .open = .{ .flags = filesystem.O_TRUNC, .open_flags = 0 } }, Rig.meta(4, 50), s, null);
    try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s).?.errno().?);
    try testing.expectEqual(@as(u32, 0), rig.fsi.open_calls);
    try testing.expectEqual(en0 + 1, fuse_open_enosys.load());
    try testing.expectEqual(@as(u32, 0), rig.opens.get(50).?.count);
    try testing.expectEqual(@as(u32, 0), rig.guards.locks[rig.guards.stripeOf(50)].readerCount());
    // A clean close: the worker's probe answers the FLUSH, nothing drains.
    var out: codec.OutBuf = undefined;
    const fl = codec.Request{ .flush = .{ .fh = 0, .lock_owner = 7 } };
    const ic0 = fuse_flush_inline_clean.load();
    const r = rig.d.probeMeta(fl, Rig.meta(6, 50), &out).?;
    try testing.expectEqual(@as(i32, 0), r.header.@"error");
    try testing.expectEqual(ic0 + 1, fuse_flush_inline_clean.load());
    try testing.expectEqual(@as(u32, 0), rig.fsi.flush_drains);
    // A WRITE: custody, and the ino owed.
    rig.fsi.custody = true;
    const payload: [100]u8 = @splat(1);
    const win: abi.fuse_write_in = .{ .fh = 0, .offset = 0, .size = 100, .write_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    rig.d.dispatch(.{ .write = .{ .in = win, .data = &payload } }, Rig.meta(8, 50), s, null);
    try testing.expectEqual(@as(u32, 100), rig.lb.outAs(s, abi.fuse_write_out).?.size);
    try testing.expectEqual(@as(u64, 1), rig.opens.owedCount());
    try testing.expect(!rig.opens.isDirty(50));
    // The close of a file holding custody: the probe declines; the lane
    // drains, the reply is OK, the owed note is covered.
    try testing.expectEqual(@as(?codec.Reply, null), rig.d.probeMeta(fl, Rig.meta(10, 50), &out));
    try testing.expectEqual(@as(u64, 1), rig.opens.owedCount());
    const dr0 = fuse_flush_drains.load();
    const fc0 = fuse_flush_clean_fastpath.load();
    rig.d.dispatch(fl, Rig.meta(10, 50), s, null);
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s).?.errno());
    try testing.expectEqual(@as(u32, 1), rig.fsi.flush_drains);
    try testing.expectEqual(dr0 + 1, fuse_flush_drains.load());
    try testing.expectEqual(fc0, fuse_flush_clean_fastpath.load());
    try testing.expectEqual(@as(u64, 0), rig.opens.owedCount());
    // A drain that fails is the close's errno, and the note stays owed.
    try rig.opens.noteWrite(50, 1);
    rig.fsi.verdict = error.InputOutput;
    rig.d.dispatch(fl, Rig.meta(12, 50), s, null);
    try testing.expectEqual(linux.E.IO, rig.lb.captured(s).?.errno().?);
    try testing.expectEqual(@as(u64, 1), rig.opens.owedCount());
    rig.fsi.verdict = {};
    // The final FORGET: nothing counted, nothing stranded.
    const stranded0 = counters.tripwireCount("open_count_stranded");
    rig.d.dispatch(.{ .forget = .{ .nlookup = 1 } }, Rig.meta(14, 50), s, null);
    try testing.expectEqual(@as(?open_table.Entry, null), rig.opens.get(50));
    try testing.expectEqual(stranded0, counters.tripwireCount("open_count_stranded"));
    try testing.expect(rig.fsi.last_forget.?.evicted);
    // The control arm's probe never answers a FLUSH.
    var ctl: Rig = undefined;
    try ctl.init();
    defer ctl.deinit();
    try testing.expectEqual(@as(?codec.Reply, null), ctl.d.probeMeta(fl, Rig.meta(2, 50), &out));
}

test "mainline zero-copy per open file (decision 0003 §BE): `zc_open` at INIT turns a no-open dispatcher into the open-serving arm — OPEN reaches the filesystem, its reply and a CREATE's carry FOPEN_IO_URING_ZERO_COPY over the filesystem's flags, the open table counts opens, the filesystem learns no_open=false; `zc_create_only` keeps ENOSYS opens and marks CREATE alone; a plain INIT marks nothing" {
    const zcf = abi.FOPEN_IO_URING_ZERO_COPY;
    // (a) serve opens with the flag.
    {
        var rig: Rig = undefined;
        try rig.initPosture(true);
        defer rig.deinit();
        try rig.d.initFilesystem(0, 45, true, false);
        try testing.expect(rig.d.servesOpen() and !rig.opens.no_open);
        try testing.expectEqual(@as(?bool, false), rig.fsi.init_no_open);
        const s = Loopback.slot(2);
        rig.d.dispatch(.{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, Rig.meta(2, 1), s, null);
        const c = rig.lb.captured(s).?;
        const co = abi.decodeExact(abi.fuse_open_out, c.outBytes()[128..144]).?;
        try testing.expectEqual(abi.FOPEN_KEEP_CACHE | zcf, co.open_flags);
        try testing.expectEqual(@as(u32, 1), rig.opens.get(50).?.count);
        rig.d.dispatch(.{ .open = .{ .flags = 0, .open_flags = 0 } }, Rig.meta(4, 50), s, null);
        try testing.expectEqual(@as(u32, 1), rig.fsi.open_calls);
        try testing.expectEqual(zcf, rig.lb.outAs(s, abi.fuse_open_out).?.open_flags);
        try testing.expectEqual(@as(u32, 2), rig.opens.get(50).?.count);
    }
    // (b) keep zero-message opens; CREATE alone carries the flag.
    {
        var rig: Rig = undefined;
        try rig.initPosture(true);
        defer rig.deinit();
        try rig.d.initFilesystem(0, 45, false, true);
        try testing.expect(!rig.d.servesOpen() and rig.opens.no_open);
        try testing.expectEqual(@as(?bool, true), rig.fsi.init_no_open);
        const s = Loopback.slot(3);
        rig.d.dispatch(.{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, Rig.meta(2, 1), s, null);
        const co = abi.decodeExact(abi.fuse_open_out, rig.lb.captured(s).?.outBytes()[128..144]).?;
        try testing.expectEqual(abi.FOPEN_KEEP_CACHE | zcf, co.open_flags);
        try testing.expectEqual(@as(u32, 0), rig.opens.get(50).?.count);
        rig.d.dispatch(.{ .open = .{ .flags = 0, .open_flags = 0 } }, Rig.meta(4, 50), s, null);
        try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s).?.errno().?);
        try testing.expectEqual(@as(u32, 0), rig.fsi.open_calls);
    }
    // The other rungs: nothing added.
    {
        var rig: Rig = undefined;
        try rig.init();
        defer rig.deinit();
        try rig.d.initFilesystem(0, 45, false, false);
        const s = Loopback.slot(4);
        rig.d.dispatch(.{ .open = .{ .flags = 0, .open_flags = 0 } }, Rig.meta(4, 50), s, null);
        try testing.expectEqual(@as(u32, 0), rig.lb.outAs(s, abi.fuse_open_out).?.open_flags);
    }
}

test "no-open close bursts (decision 0003 §AF): a FLUSH with custody drains on the lane and stamps the ino; the next close with custody inside the coalescing window is answered by the worker's probe with no drain, the ino owed `deferred` for the reclaim cadence; past the window a close drains again; with no window every close drains" {
    var rig: Rig = undefined;
    try rig.initPosture(true);
    defer rig.deinit();
    rig.d.drain_coalesce_ns = std.time.ns_per_s * 3600;
    try rig.opens.noteLookup(50);
    const s = Loopback.slot(3);
    var out: codec.OutBuf = undefined;
    const fl = codec.Request{ .flush = .{ .fh = 0, .lock_owner = 0 } };
    rig.fsi.custody = true;
    // The first close: the probe declines (custody, never drained), the
    // lane drains.
    try testing.expectEqual(@as(?codec.Reply, null), rig.d.probeMeta(fl, Rig.meta(2, 50), &out));
    rig.d.dispatch(fl, Rig.meta(2, 50), s, null);
    try testing.expectEqual(@as(u32, 1), rig.fsi.flush_drains);
    try testing.expect(rig.opens.get(50).?.drained_ns != 0);
    // The burst: custody again, answered by the probe, nothing drained.
    rig.fsi.custody = true;
    const def0 = fuse_flush_drains_deferred.load();
    try testing.expect(rig.d.probeMeta(fl, Rig.meta(4, 50), &out) != null);
    try testing.expectEqual(@as(u32, 1), rig.fsi.flush_drains);
    try testing.expectEqual(def0 + 1, fuse_flush_drains_deferred.load());
    var harvest: [4]u64 = undefined;
    try testing.expectEqualSlices(u64, &.{50}, rig.opens.takeIdleOwed(clock.monotonicNs(), std.math.maxInt(u64), &harvest));
    // A burst close that reached the lane coalesces there too.
    rig.d.dispatch(fl, Rig.meta(6, 50), s, null);
    try testing.expectEqual(@as(u32, 1), rig.fsi.flush_drains);
    try testing.expectEqual(def0 + 2, fuse_flush_drains_deferred.load());
    // Past the window: the stamp ages out of a 1 ns window (never a stamp
    // set to the clock's past — a venue booted minutes ago reads every
    // stamp younger than an hour).
    rig.d.drain_coalesce_ns = 1;
    rig.d.dispatch(fl, Rig.meta(8, 50), s, null);
    try testing.expectEqual(@as(u32, 2), rig.fsi.flush_drains);
    // No window: every close with custody drains.
    rig.d.drain_coalesce_ns = 0;
    rig.fsi.custody = true;
    try testing.expectEqual(@as(?codec.Reply, null), rig.d.probeMeta(fl, Rig.meta(10, 50), &out));
    rig.d.dispatch(fl, Rig.meta(10, 50), s, null);
    try testing.expectEqual(@as(u32, 3), rig.fsi.flush_drains);
}

test "the write-back timer (decision 0003 §AJ): INIT hands the posture down; a FLUSH answers ENOSYS — on the worker's probe and on the lane alike, custody or not (the kernel latches `no_flush` and every later close is local) — and drains nothing; a WRITE notes its ino in the age-ordered owed set in BOTH open arms; the control open arm's RELEASE still reaches the filesystem (which drains nothing under the timer: `kv_fs`)" {
    for ([_]bool{ true, false }) |no_open| {
        var rig: Rig = undefined;
        try rig.initWriteback(no_open, .timer);
        defer rig.deinit();
        try rig.d.initFilesystem(abi.FUSE_HANDLE_KILLPRIV_V2, 45, false, false);
        try testing.expectEqual(@as(?bool, true), rig.fsi.init_writeback_timer);
        try testing.expectEqual(open_table.Posture.timer, rig.opens.posture);
        try rig.opens.noteLookup(50);
        const s = Loopback.slot(1);
        // A WRITE: custody, owed at its birth.
        rig.fsi.custody = true;
        const payload: [100]u8 = @splat(1);
        const win: abi.fuse_write_in = .{ .fh = 0, .offset = 0, .size = 100, .write_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
        rig.d.dispatch(.{ .write = .{ .in = win, .data = &payload } }, Rig.meta(2, 50), s, null);
        try testing.expectEqual(@as(u32, 100), rig.lb.outAs(s, abi.fuse_write_out).?.size);
        try testing.expectEqual(@as(u64, 1), rig.opens.owedCount());
        // The close's FLUSH: ENOSYS on the worker's probe, custody or not.
        var out: codec.OutBuf = undefined;
        const fl = codec.Request{ .flush = .{ .fh = 0, .lock_owner = 7 } };
        const en0 = fuse_flush_enosys.load();
        const r = rig.d.probeMeta(fl, Rig.meta(4, 50), &out).?;
        try testing.expectEqual(-@as(i32, @backingInt(linux.E.NOSYS)), r.header.@"error");
        // ... and on the lane (a FLUSH the worker handed over).
        rig.d.dispatch(fl, Rig.meta(6, 50), s, null);
        try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s).?.errno().?);
        try testing.expectEqual(en0 + 2, fuse_flush_enosys.load());
        try testing.expectEqual(@as(u32, 0), rig.fsi.flush_drains);
        try testing.expect(rig.fsi.custody);
        // The ino stays owed: the timer lands it, never the close.
        try testing.expectEqual(@as(u64, 1), rig.opens.owedCount());
        var aged: [4]open_table.Aged = undefined;
        try testing.expectEqual(@as(usize, 1), rig.opens.takeAgedOwed(std.math.maxInt(u64), &aged).len);
    }
}

test "READDIRPLUS counts one lookup reference per positive entry (never the nodeid-0 dots); READ truncates the window to the request size" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const s = Loopback.slot(3);
    const rin: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    rig.d.dispatch(.{ .readdirplus = rin }, Rig.meta(2, 1), s, null);
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s).?.errno());
    try testing.expectEqual(@as(u64, 1), rig.opens.get(60).?.lookups);
    try testing.expectEqual(@as(u64, 1), rig.opens.get(61).?.lookups);
    try testing.expectEqual(@as(?open_table.Entry, null), rig.opens.get(0));
    var small = rin;
    small.size = 10;
    rig.d.dispatch(.{ .read = small }, Rig.meta(4, 60), s, null);
    try testing.expectEqual(@as(usize, 10), rig.lb.captured(s).?.body.len);
    try testing.expectEqual(@as(u8, 0xAB), rig.lb.captured(s).?.body[9]);
}

test "a SHORT paged READ zero-completes the requested bytes past the served ones in the reply window, bounded by the request's size (the kernel copy path's page_zeroing, owed by the daemon under zero-copy) — for an O_DIRECT-flagged file too: `fuse_read_in.flags` is the FILE's open flags and a page-cache fill (an mmap fault, readahead) of an O_DIRECT fd carries them (repro-port: LTP fs gf18; fstests generic/263 fsx -Z MAPREAD read 0xaaaa past EOF)" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const s = Loopback.slot(5);
    const win = rig.lb.replyWindow(s);
    // The filesystem serves 1,959 bytes of a 4,096-byte request into a
    // window full of yesterday's bytes.
    @memset(win, 0x5A);
    rig.fsi.short_read = 1959;
    const rin: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    rig.d.dispatch(.{ .read = rin }, Rig.meta(7, 60), s, null);
    try testing.expectEqual(@as(usize, 1959), rig.lb.captured(s).?.body.len);
    try testing.expect(std.mem.allEqual(u8, win[0..1959], 0xAB));
    try testing.expect(std.mem.allEqual(u8, win[1959..4096], 0));
    // O_DIRECT in the flags: the same pad, to `size` and never past it (a
    // direct read's user buffer is exactly `size` long; a page-cache fill's
    // page is the installed window).
    @memset(win, 0x5A);
    var direct = rin;
    direct.flags = @bitCast(linux.O{ .DIRECT = true });
    direct.size = 3072;
    rig.d.dispatch(.{ .read = direct }, Rig.meta(8, 60), s, null);
    try testing.expectEqual(@as(usize, 1959), rig.lb.captured(s).?.body.len);
    try testing.expect(std.mem.allEqual(u8, win[1959..3072], 0));
    try testing.expect(std.mem.allEqual(u8, win[3072..4096], 0x5A));
}

test "the obligation: a second reply is dropped and counted (never an overwrite); an owed obligation's deinit synthesizes header-only EIO and counts" {
    var lb = try Loopback.init(testing.allocator, 1, 64);
    defer lb.deinit();
    const s = Loopback.slot(0);
    const twice0 = counters.tripwireCount("fuse_reply_twice");
    const syn0 = counters.tripwireCount("fuse_replies_synthesized");
    {
        var ob: LoopDispatcher.Obligation = .{ .transport = &lb, .slot = s, .unique = 5 };
        defer ob.deinit();
        ob.reply(codec.replyOk(5));
        fuse_reply_twice.resetLogBudgetForTest();
        log.testing.expectErrorLogs(1);
        ob.fail(.IO);
        try log.testing.expectAllFired();
        try testing.expectEqual(@as(u32, 1), lb.replyCount(s));
        try testing.expectEqual(@as(?linux.E, null), lb.captured(s).?.errno());
    }
    try testing.expectEqual(twice0 + 1, counters.tripwireCount("fuse_reply_twice"));
    {
        var ob: LoopDispatcher.Obligation = .{ .transport = &lb, .slot = s, .unique = 7 };
        fuse_replies_synthesized.resetLogBudgetForTest();
        log.testing.expectErrorLogs(1);
        ob.deinit();
        try log.testing.expectAllFired();
    }
    try testing.expectEqual(syn0 + 1, counters.tripwireCount("fuse_replies_synthesized"));
    try testing.expectEqual(@as(u32, 2), lb.replyCount(s));
    try testing.expectEqual(linux.E.IO, lb.captured(s).?.errno().?);
    try testing.expectEqual(@as(u64, 7), lb.captured(s).?.header.unique);
}

/// The INTERRUPT law, red-first for the reference (which has no test): a
/// WRITE parked mid-commit receives an INTERRUPT for its unique; (a) no
/// reply is ever written for the INTERRUPT, (b) the parked op still
/// commits exactly once, (c) `fuse_interrupts_received` moved by one.
const parked_write = struct {
    var gate: std.atomic.Value(u32) = .init(0);
    var parked: std.atomic.Value(bool) = .init(false);

    fn hook(_: *Scripted) void {
        parked.store(true, .release);
        while (gate.load(.acquire) == 0) std.Thread.yield() catch {};
    }

    fn run(rig: *Rig) void {
        const payload: [16]u8 = @splat(7);
        const win: abi.fuse_write_in = .{ .fh = 9, .offset = 0, .size = 16, .write_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
        rig.d.dispatch(.{ .write = .{ .in = win, .data = &payload } }, Rig.meta(100, 50), Loopback.slot(4), .{ .idx = 4 });
    }
};

test "INTERRUPT of a WRITE parked mid-commit: no reply for the interrupt, the write still commits exactly once, the counter moves by one" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.fsi.write_hook = &parked_write.hook;
    parked_write.gate.store(0, .monotonic);
    parked_write.parked.store(false, .monotonic);
    const t = try std.Thread.spawn(.{}, parked_write.run, .{&rig});
    while (!parked_write.parked.load(.acquire)) std.Thread.yield() catch {};
    // The op is registered with the watchdog and holds the exclusive guard.
    try testing.expectEqual(@as(u32, 1), rig.reg.inFlight());
    try testing.expect(rig.guards.locks[rig.guards.stripeOf(50)].hasWriter());
    const int0 = fuse_interrupts_received.load();
    const int_slot = Loopback.slot(5);
    rig.d.dispatch(.{ .interrupt = .{ .unique = 100 } }, Rig.meta(101, 0), int_slot, null);
    try testing.expectEqual(int0 + 1, fuse_interrupts_received.load());
    try testing.expectEqual(@as(u32, 0), rig.lb.replyCount(int_slot));
    // Nothing was interrupted: the write is still parked, still owing.
    try testing.expectEqual(@as(u32, 0), rig.lb.replyCount(Loopback.slot(4)));
    try testing.expectEqual(@as(u32, 1), rig.reg.inFlight());
    parked_write.gate.store(1, .release);
    t.join();
    try testing.expectEqual(@as(u32, 1), rig.lb.replyCount(Loopback.slot(4)));
    try testing.expectEqual(@as(u32, 16), rig.lb.outAs(Loopback.slot(4), abi.fuse_write_out).?.size);
    try testing.expectEqual(@as(u32, 0), rig.lb.replyCount(int_slot));
    try testing.expectEqual(@as(u32, 0), rig.reg.inFlight());
    try testing.expectEqual(@as(u64, 1), rig.lb.leasesReleased());
}

test "profiling off: a dispatch allocates nothing and takes no phase stamps; on: the phases record" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    // Pre-touch the open table's entry so the lookup's `noteLookup` has
    // its slot (the table grows by doubling, never per op).
    try rig.opens.noteLookup(50);
    _ = rig.opens.returnLookups(50, 1);
    op_trace.setArmedForTest(false);
    defer op_trace.setArmedForTest(false);
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    rig.opens.gpa = failing.allocator();
    defer rig.opens.gpa = testing.allocator;
    const phase0 = op_trace.phaseHistogram(.lookup, .total).snapshot().count;
    const lat0 = op_trace.latencyHistogram(.lookup).snapshot().count;
    rig.d.dispatch(.{ .lookup = .{ .name = "a" } }, Rig.meta(2, 1), Loopback.slot(6), null);
    try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(Loopback.slot(6)).?.errno());
    try testing.expectEqual(@as(usize, 0), failing.allocations);
    try testing.expectEqual(phase0, op_trace.phaseHistogram(.lookup, .total).snapshot().count);
    try testing.expectEqual(lat0 + 1, op_trace.latencyHistogram(.lookup).snapshot().count);
    op_trace.setArmedForTest(true);
    rig.d.dispatch(.{ .lookup = .{ .name = "a" } }, Rig.meta(4, 1), Loopback.slot(6), null);
    try testing.expectEqual(phase0 + 1, op_trace.phaseHistogram(.lookup, .total).snapshot().count);
    try testing.expectEqual(phase0 + 1, op_trace.phaseHistogram(.lookup, .backend).snapshot().count);
}

test "opcodeOf maps every request arm to its opcode" {
    try testing.expectEqual(abi.Opcode.lookup, opcodeOf(.{ .lookup = .{ .name = "" } }));
    try testing.expectEqual(abi.Opcode.rename2, opcodeOf(.{ .rename2 = .{ .newdir = 0, .flags = 0, .name = "", .newname = "" } }));
    try testing.expectEqual(abi.Opcode.destroy, opcodeOf(.destroy));
    try testing.expectEqual(abi.Opcode.fromInt(52), opcodeOf(.{ .unsupported = abi.Opcode.fromInt(52) }));
}

/// A transport with the REAL slot lease type (the Loopback's shape with the
/// held face): `heldPayload` must hand the filesystem a `ctx` that points
/// into the dispatcher's lease, never into a copy that dies with the frame.
const HeldLoopback = struct {
    pub const SlotRef = Loopback.SlotRef;
    pub const PayloadLease = transport_slot.PayloadLease;
    pub fn replyWindow(_: *HeldLoopback, _: SlotRef) []u8 {
        return &.{};
    }
    pub fn submitReply(_: *HeldLoopback, _: SlotRef, _: codec.Reply) void {}
    pub fn failEnt(_: *HeldLoopback, _: SlotRef, _: u64, _: linux.E) void {}
    pub fn releaseLease(_: *HeldLoopback, _: PayloadLease) void {}
    pub fn queueOf(_: *HeldLoopback, _: SlotRef) ?u32 {
        return null;
    }
};

test "heldPayload points INTO the caller's lease and its extract reaches the slot's face (a held write that no arm stores direct materializes through it)" {
    const Face = struct {
        var hits: u32 = 0;
        var last_gent: u32 = 0;
        const bytes = "held payload bytes";
        fn extract(_: ?*anyopaque, gent: u32, _: Io) transport_slot.ExtractError![]const u8 {
            hits += 1;
            last_gent = gent;
            return bytes;
        }
        fn wake(_: ?*anyopaque) bool {
            return false;
        }
    };
    var state: transport_slot.LeaseState = .{};
    var lease: ?transport_slot.PayloadLease = transport_slot.PayloadLease.acquireHeld(&state, .{ .ctx = null, .wake = &Face.wake }, 4096, 2, 5, 7, .{ .ctx = null, .extract = &Face.extract });
    const held = Dispatcher(HeldLoopback).heldPayload(&lease).?;
    try testing.expectEqual(@as(*anyopaque, @ptrCast(&lease.?)), held.ctx.?);
    try testing.expectEqual(@as(u16, 2), held.src.qid);
    try testing.expectEqual(@as(u16, 5), held.src.buf_index);
    try testing.expectEqual(@as(u32, 4096), held.src.len);
    try testing.expectEqualStrings(Face.bytes, try held.extract(held.ctx, testing.io));
    try testing.expectEqual(@as(u32, 1), Face.hits);
    try testing.expectEqual(@as(u32, 7), Face.last_gent);
    lease.?.release();
    // A lease in hand (not held) has no held face.
    var plain: ?transport_slot.PayloadLease = transport_slot.PayloadLease.acquire(&state, "in hand", .{ .ctx = null, .wake = &Face.wake });
    try testing.expect(Dispatcher(HeldLoopback).heldPayload(&plain) == null);
    plain.?.release();
}

test "foreign-slot ops never hold local op_guard across peer RPCs; MoveGate releases op_guard before parking on SlotMoved" {
    const moves_mod = @import("../../meta/sym/slots/moves.zig");
    const move_gate = @import("move_gate.zig");
    const ProbeFs = struct {
        guards: *op_guard.Table,
        foreign_ino: u64,
        moves: *moves_mod.Moves,
        write_attempts: u32 = 0,
        saw_unlocked_on_foreign_write: bool = false,
        saw_unlocked_on_foreign_setattr: bool = false,
        saw_locked_on_local_attempt1: bool = false,
        saw_unlocked_after_move_release: bool = false,

        pub fn isForeignIno(self: *@This(), ino: u64) bool {
            return ino == self.foreign_ino;
        }

        pub fn write(self: *@This(), c: *Ctx, a: filesystem.WriteArgs) filesystem.Error!filesystem.Written {
            self.write_attempts += 1;
            if (a.ino == self.foreign_ino) {
                if (self.guards.tryAcquire(c.io, a.ino, .exclusive)) |g| {
                    g.release(c.io);
                    self.saw_unlocked_on_foreign_write = true;
                }
                return .{ .size = @intCast(a.data.len), .durable = true };
            }
            if (self.write_attempts == 1) {
                // Attempt 1 (local): op_guard MUST be held; return SlotMoved so MoveGate parks.
                self.saw_locked_on_local_attempt1 = self.guards.tryAcquire(c.io, a.ino, .exclusive) == null and c.holdsOpGuard();
                self.moves.bump();
                return error.SlotMoved;
            }
            // Attempt 2 (after MoveGate parked): op_guard MUST have been released before MoveGate parked.
            if (self.guards.tryAcquire(c.io, a.ino, .exclusive)) |g| {
                g.release(c.io);
                self.saw_unlocked_after_move_release = !c.holdsOpGuard();
            }
            return .{ .size = @intCast(a.data.len), .durable = true };
        }

        pub fn setattr(self: *@This(), c: *Ctx, a: filesystem.SetattrArgs) filesystem.Error!filesystem.Attr {
            if (a.ino == self.foreign_ino) {
                if (self.guards.tryAcquire(c.io, a.ino, .exclusive)) |g| {
                    g.release(c.io);
                    self.saw_unlocked_on_foreign_setattr = true;
                }
            }
            return .{ .attr_ttl_ns = 0, .attr = abi.zeroed(abi.fuse_attr) };
        }
    };

    var lb = try Loopback.init(testing.allocator, 8, 4096);
    defer lb.deinit();
    var reg: watchdog.Registry = try .init(testing.allocator, 8);
    defer reg.deinit();
    var guards = try op_guard.Table.init(testing.allocator, 64);
    defer guards.deinit();
    var opens = try open_table.OpenTable.init(testing.allocator, 64);
    defer opens.deinit();
    var moves: moves_mod.Moves = .{ .io = testing.io };
    var pfs: ProbeFs = .{ .guards = &guards, .foreign_ino = 100, .moves = &moves };
    var gate: move_gate.MoveGate = .{ .inner = Filesystem.of(ProbeFs, &pfs), .moves = &moves, .deadline_ns = std.time.ns_per_s };
    var d = LoopDispatcher.init(&lb, .{ .fs = gate.filesystem(), .io = testing.io, .registry = &reg, .guards = &guards, .opens = &opens });

    // 1. Foreign write & setattr(size): op_guard MUST NOT be held inside fs.
    var win = abi.zeroed(abi.fuse_write_in);
    win.size = 4;
    d.dispatch(.{ .write = .{ .in = win, .data = "abcd" } }, Rig.meta(10, 100), Loopback.slot(0), null);
    try testing.expectEqual(@as(?linux.E, null), lb.captured(Loopback.slot(0)).?.errno());
    try testing.expect(pfs.saw_unlocked_on_foreign_write);

    var sin = abi.zeroed(abi.fuse_setattr_in);
    sin.valid = abi.FATTR_SIZE;
    sin.size = 0;
    d.dispatch(.{ .setattr = sin }, Rig.meta(11, 100), Loopback.slot(1), null);
    try testing.expectEqual(@as(?linux.E, null), lb.captured(Loopback.slot(1)).?.errno());
    try testing.expect(pfs.saw_unlocked_on_foreign_setattr);

    // 2. Local write meeting SlotMoved: op_guard held on attempt 1, released before MoveGate parks.
    pfs.write_attempts = 0;
    d.dispatch(.{ .write = .{ .in = win, .data = "abcd" } }, Rig.meta(12, 200), Loopback.slot(2), null);
    try testing.expectEqual(@as(?linux.E, null), lb.captured(Loopback.slot(2)).?.errno());
    try testing.expect(pfs.saw_locked_on_local_attempt1);
    try testing.expect(pfs.saw_unlocked_after_move_release);
}

/// The lock service's kernel side, for a dispatcher without a kernel: file
/// `closed_fh` is closed.
const FakeLockKernel = struct {
    closed_fh: u64 = 0,
    lands: u32 = 0,

    fn of(ctx: *anyopaque) *FakeLockKernel {
        return @ptrCast(@alignCast(ctx));
    }
    fn yes(_: *anyopaque, _: u64) bool {
        return true;
    }
    fn closed(ctx: *anyopaque, fh: u64) bool {
        return of(ctx).closed_fh == fh;
    }
    fn leave(_: *anyopaque, _: u64) void {}
    fn no(_: *anyopaque, _: u32) bool {
        return false;
    }
    fn land(ctx: *anyopaque, _: u64) void {
        of(ctx).lands += 1;
    }

    fn config(self: *FakeLockKernel) lock_service.Config {
        return .{
            .member = .{ .id = 1, .epoch = 1 },
            .kernel = .{ .ctx = self, .vtable = &.{ .enter = yes, .closed = closed, .leave = leave, .restart = no, .ofd = no } },
            .landing = .{ .ctx = self, .call = land },
            .queues = 1,
            .waits_per_queue = 4,
        };
    }
};

fn lockIn(fh: u64, owner: u64, kind: u32, flags: u32) abi.fuse_lk_in {
    return .{ .fh = fh, .owner = owner, .lk = .{ .start = 0, .end = lock_service.Range.whole.end, .type = kind, .pid = @intCast(owner) }, .lk_flags = flags, .padding = 0 };
}

test "served locks (decision 0005 §4): a waiting SETLKW leaves its handler without a reply and gets exactly one, from the FLUSH or RELEASE that ends the holder's lock, or its INTERRUPT; FLUSH is never ENOSYS in either write-back posture; GETLK names the holder" {
    for ([_]open_table.Posture{ .timer, .close }) |posture| {
        var rig: Rig = undefined;
        try rig.initWriteback(false, posture);
        defer rig.deinit();
        var kernel: FakeLockKernel = .{};
        var locks = try LoopDispatcher.LockService.init(testing.allocator, kernel.config());
        defer locks.deinit();
        defer locks.stop();
        rig.d.bindLocks(.{ .served = &locks });
        const s = [_]Loopback.SlotRef{ Loopback.slot(0), Loopback.slot(1), Loopback.slot(2) };
        const flock = abi.FUSE_LK_FLOCK;
        const synthesized = fuse_replies_synthesized.load();

        // A POSIX lock ends with its owner's FLUSH; the waiter is answered.
        rig.d.dispatch(.{ .setlk = lockIn(7, 70, linux.F.WRLCK, 0) }, Rig.meta(2, 50), s[0], null);
        try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s[0]).?.errno());
        rig.d.dispatch(.{ .setlk = lockIn(8, 80, linux.F.RDLCK, 0) }, Rig.meta(4, 50), s[1], null);
        try testing.expectEqual(linux.E.AGAIN, rig.lb.captured(s[1]).?.errno().?);
        rig.d.dispatch(.{ .getlk = lockIn(8, 80, linux.F.RDLCK, 0) }, Rig.meta(6, 50), s[1], null);
        const by = rig.lb.outAs(s[1], abi.fuse_lk_out).?.lk;
        try testing.expectEqual(abi.fuse_file_lock{ .start = 0, .end = lock_service.Range.whole.end, .type = linux.F.WRLCK, .pid = 70 }, by);
        rig.d.dispatch(.{ .setlkw = lockIn(8, 80, linux.F.WRLCK, 0) }, Rig.meta(8, 50), s[1], null);
        try testing.expectEqual(@as(u32, 2), rig.lb.replyCount(s[1]));
        try testing.expectEqual(@as(u32, 0), rig.reg.inFlight());
        var out: codec.OutBuf = undefined;
        // The holder's FLUSH takes the lane; one that holds nothing need not.
        const flush: codec.Request = .{ .flush = .{ .fh = 7, .lock_owner = 70 } };
        try testing.expect(rig.d.probeMeta(flush, Rig.meta(10, 50), &out) == null);
        if (posture == .timer) {
            const clean = rig.d.probeMeta(.{ .flush = .{ .fh = 7, .lock_owner = 71 } }, Rig.meta(12, 50), &out).?;
            try testing.expectEqual(@as(i32, 0), clean.header.@"error");
        }
        rig.d.dispatch(flush, Rig.meta(10, 50), s[2], null);
        try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s[2]).?.errno());
        try testing.expectEqual(@as(u32, 1), kernel.lands);
        try testing.expectEqual(@as(u32, 3), rig.lb.replyCount(s[1]));
        try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s[1]).?.errno());

        // An flock lock ends with the file; INTERRUPT ends a wait.
        rig.d.dispatch(.{ .setlk = lockIn(9, 90, linux.F.WRLCK, flock) }, Rig.meta(14, 50), s[0], null);
        rig.d.dispatch(.{ .setlkw = lockIn(8, 81, linux.F.RDLCK, flock) }, Rig.meta(16, 50), s[1], null);
        rig.d.dispatch(.{ .setlkw = lockIn(7, 71, linux.F.RDLCK, flock) }, Rig.meta(18, 50), s[2], null);
        rig.d.interrupt(16);
        try testing.expectEqual(@as(u32, 4), rig.lb.replyCount(s[1]));
        try testing.expectEqual(linux.E.INTR, rig.lb.captured(s[1]).?.errno().?);
        try testing.expectEqual(@as(u32, 1), rig.lb.replyCount(s[2]));
        kernel.closed_fh = 9;
        rig.d.dispatch(.{ .release = .{ .fh = 9, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, Rig.meta(20, 50), s[0], null);
        try testing.expectEqual(@as(u32, 2), rig.lb.replyCount(s[2]));
        try testing.expectEqual(@as(?linux.E, null), rig.lb.captured(s[2]).?.errno());

        // A range the kernel could not have sent, and an unknown type.
        var bad = lockIn(7, 70, linux.F.WRLCK, 0);
        bad.lk.start = 1;
        bad.lk.end = 0;
        rig.d.dispatch(.{ .setlk = bad }, Rig.meta(22, 50), s[0], null);
        try testing.expectEqual(linux.E.INVAL, rig.lb.captured(s[0]).?.errno().?);
        rig.d.dispatch(.{ .setlk = lockIn(7, 70, 9, 0) }, Rig.meta(24, 50), s[0], null);
        try testing.expectEqual(linux.E.INVAL, rig.lb.captured(s[0]).?.errno().?);
        try testing.expectEqual(synthesized, fuse_replies_synthesized.load());
        kernel.closed_fh = 7;
        rig.d.dispatch(.{ .release = .{ .fh = 7, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, Rig.meta(26, 50), s[0], null);

        // A mount whose proof failed: every call, a query and an unlock too.
        locks.disable();
        const all = [_]codec.Request{ .{ .getlk = lockIn(7, 70, linux.F.WRLCK, 0) }, .{ .setlk = lockIn(7, 70, linux.F.RDLCK, flock) }, .{ .setlk = lockIn(7, 70, linux.F.UNLCK, 0) }, .{ .setlkw = lockIn(7, 70, linux.F.WRLCK, 0) } };
        for (all, 14..) |req, i| {
            rig.d.dispatch(req, Rig.meta(2 * i, 50), s[0], null);
            try testing.expectEqual(linux.E.NOLCK, rig.lb.captured(s[0]).?.errno().?);
        }
    }
}

test "a mount that cannot serve locks answers every lock call ENOLCK and keeps its FLUSH posture; one the kernel locks for answers ENOSYS" {
    var rig: Rig = undefined;
    try rig.initWriteback(true, .timer);
    defer rig.deinit();
    const s = Loopback.slot(0);
    const calls = [_]codec.Request{ .{ .getlk = lockIn(1, 1, linux.F.RDLCK, 0) }, .{ .setlk = lockIn(1, 1, linux.F.UNLCK, 0) }, .{ .setlkw = lockIn(1, 1, linux.F.WRLCK, abi.FUSE_LK_FLOCK) } };
    for (calls) |req| {
        rig.d.dispatch(req, Rig.meta(2, 50), s, null);
        try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s).?.errno().?);
    }
    rig.d.bindLocks(.refused);
    for (calls) |req| {
        rig.d.dispatch(req, Rig.meta(4, 50), s, null);
        try testing.expectEqual(linux.E.NOLCK, rig.lb.captured(s).?.errno().?);
    }
    rig.d.dispatch(.{ .flush = .{ .fh = 0, .lock_owner = 1 } }, Rig.meta(6, 50), s, null);
    try testing.expectEqual(linux.E.NOSYS, rig.lb.captured(s).?.errno().?);
    try testing.expectEqual(@as(u32, 7), rig.lb.replyCount(s));
}
