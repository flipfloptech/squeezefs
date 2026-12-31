//! A mount's lock service (decision 0005 §4): what `flock`, `fcntl` and OFD
//! locks of this mount's processes hold and wait for, and through which open
//! file. Until the lock plane's verbs land (PR-3) the mount is its own authority: the
//! table below judges every inode.
//!
//! The rules it keeps:
//!   * **Landing first** (§6): an owner's writes are visible before any write
//!     lock of its is given up: unlock, downgrade, conversion, close.
//!   * **A close is never late** (§4.8): the `fh` is entered in the kernel's
//!     mark map BEFORE its first lock is asked for. A conflict is reported only
//!     if the holder still has an open file; otherwise the close's work is done
//!     here, ahead of its RELEASE (`lock_close_model.zig`).
//!   * **A wait holds nothing but its reply** (§4.5): it is restarted every
//!     `Config.recycle_ns`, keeping its place in the queue under the same wait id.
//!     One that cannot be restarted is refused before the kernel's timeout.
//!   * **An interrupt is never lost** (§4.6): it and the registration of its wait
//!     meet under `mu`; one that comes first is remembered.
//!
//! `mu` guards every field and is a leaf: no landing, reply, kernel call or
//! wait runs under it.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const clock = @import("../core/clock.zig");
const counters = @import("../core/counters.zig");
const jc = @import("../meta/journal_core.zig");
const table_mod = @import("table.zig");

const Table = table_mod.Table;
pub const Owner = table_mod.Owner;
pub const Range = table_mod.Range;
pub const Mode = table_mod.Mode;
pub const Kind = table_mod.Kind;

/// How often a wait is restarted where the kernel ends no request by its age.
/// It then only bounds how long a lost INTERRUPT goes unseen (§4.6).
pub const RECYCLE_NS: u64 = 60 * std.time.ns_per_s;

/// The period under a request timeout of `timeout_s`, past which the kernel ends
/// the whole connection (decision 0005 K2): 4/9 of it, so that a second period
/// of failed attempts still ends before it. 135 s gives 60 s.
pub fn recycleNs(timeout_s: u16) u64 {
    if (timeout_s == 0) return RECYCLE_NS;
    return @min(RECYCLE_NS, @as(u64, timeout_s) * std.time.ns_per_s * 4 / 9);
}
/// How long the kernel gets to turn the notification into an INTERRUPT before
/// the wait is answered anyway. Measured: ≤ 1.4 ms (decision 0005 §4.5).
pub const NOTIFIED_NS: u64 = 1 * std.time.ns_per_s;
/// How long a restarted call's place is kept after its EINTR. It only re-enters
/// the kernel, but a stopped or heavily loaded process may take long.
pub const RETURN_NS: u64 = 5 * std.time.ns_per_s;
/// Between two attempts to restart one wait.
pub const RETRY_NS: u64 = 1 * std.time.ns_per_s;

/// Interrupts remembered for a wait that has not registered yet. The sideband
/// hands over every interrupt, of any operation; the window is one dispatch.
/// One that is pushed out is made good by the wait's next restart.
const EARLY_MAX = 64;
/// Open files of one owner on one inode a conflict checks. An owner with more
/// is taken to be alive; its FLUSH or its RELEASEs free the lock.
const VERIFY_MAX = 16;

pub const stats = struct {
    /// Open files that have taken a lock.
    pub var cluster_lock_files: counters.Gauge = .{};
    /// Owners that hold or wait, counted per inode.
    pub var cluster_lock_owners: counters.Gauge = .{};
    pub var cluster_lock_waiting: counters.Gauge = .{};
    pub var cluster_lock_grants: counters.ShardedCounter = .{};
    pub var cluster_lock_conflicts: counters.ShardedCounter = .{};
    /// Locks released by a conflict that found the holder's file closed.
    pub var cluster_lock_closed_first: counters.ShardedCounter = .{};
    pub var cluster_lock_landings: counters.ShardedCounter = .{};
    pub var cluster_lock_interrupts: counters.ShardedCounter = .{};
    pub var cluster_lock_recycles: counters.ShardedCounter = .{};
    pub var cluster_lock_recycle_failures: counters.ShardedCounter = .{};
    /// Restarted calls that found their place kept, and places given up.
    pub var cluster_lock_returns: counters.ShardedCounter = .{};
    pub var cluster_lock_places_lost: counters.ShardedCounter = .{};
    /// Waits refused ENOLCK: the queue's wait entries are taken.
    pub var cluster_lock_wait_refusals: counters.ShardedCounter = .{};
    /// Waits refused ENOLCK: their thread cannot be restarted.
    pub var cluster_lock_unrestartable: counters.ShardedCounter = .{};
    /// Lock calls refused ENOLCK: this mount cannot serve locks.
    pub var cluster_lock_unavailable: counters.ShardedCounter = .{};
    /// Queue to grant.
    pub var cluster_lock_wait_ns: counters.ShardedLatencyHistogram = .{};
};

/// A lock outlived the last FORGET of its inode (must stay 0).
pub var cluster_lock_stranded: counters.Tripwire = .init("cluster_lock_stranded");
/// A file's RELEASE found its close unmarked: the kernel program missed it, and
/// a lock could outlive its file's close (must stay 0).
pub var cluster_lock_unmarked_closes: counters.Tripwire = .init("cluster_lock_unmarked_closes");
/// The table granted a wait this mount does not know (must stay 0).
pub var cluster_lock_unknown_grants: counters.Tripwire = .init("cluster_lock_unknown_grants");

/// The kernel side: the BPF programs (`bpf.zig`), or a test's stand-in.
pub const Kernel = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Watch `fh` for its close. False = no room.
        enter: *const fn (ctx: *anyopaque, fh: u64) bool,
        /// Was the last descriptor of a watched `fh` closed?
        closed: *const fn (ctx: *anyopaque, fh: u64) bool,
        leave: *const fn (ctx: *anyopaque, fh: u64) void,
        /// Make thread `tid`'s blocked call restart. False = it will not.
        restart: *const fn (ctx: *anyopaque, tid: u32) bool,
        /// Is thread `tid` blocked in an OFD lock call?
        ofd: *const fn (ctx: *anyopaque, tid: u32) bool,
    };
};

/// Makes an inode's acknowledged writes visible to every mount.
pub const Landing = struct {
    ctx: *anyopaque,
    call: *const fn (ctx: *anyopaque, ino: u64) void,
};

pub const Config = struct {
    member: table_mod.MemberId,
    kernel: Kernel,
    landing: Landing,
    /// Transport queues, and the waits each may hold.
    queues: u32,
    waits_per_queue: u32,
    /// `recycleNs` of the session's request timeout.
    recycle_ns: u64 = RECYCLE_NS,
};

/// One lock call as FUSE delivers it.
pub const Call = struct {
    ino: u64,
    fh: u64,
    lock_owner: u64,
    kind: Kind,
    range: Range,
    /// The process, for `F_GETLK`; the calling thread, for the restart (0: it
    /// has no name in this daemon's pid namespace).
    pid: u32,
    tid: u32,

    fn owner(self: Call, member: table_mod.MemberId) Owner {
        return .{ .member = member, .lock_owner = self.lock_owner, .kind = self.kind };
    }
};

/// `Reply` answers one parked FUSE request, from any thread, exactly once:
/// `fn answer(Reply, linux.E) void`, `.SUCCESS` being a grant.
pub fn Service(comptime Reply: type) type {
    return struct {
        const Self = @This();

        const Key = struct { ino: u64, lock_owner: u64, kind: Kind };
        const File = struct { ino: u64, owners: std.ArrayList(Key) = .empty };
        /// The open files an owner locked through.
        const Holding = struct { fhs: std.ArrayList(u64) = .empty };

        const State = enum {
            parked,
            /// The kernel is being asked to restart the call.
            restarting,
            /// It will: the INTERRUPT is due by `deadline`.
            notified,
            /// Answered EINTR for a restart: back by `deadline`, or its place goes.
            away,
        };

        const Wait = struct {
            id: u64,
            unique: u64,
            queue: u32,
            call: Call,
            mode: Mode,
            reply: Reply,
            /// The first call, and this request of it.
            since_ns: u64,
            request_ns: u64,
            state: State = .parked,
            /// parked: the next restart.
            deadline: u64,
            interrupted: bool = false,
            verdict: linux.E = .SUCCESS,
            next: ?*Wait = null,
        };

        /// Waits decided under `mu`, answered after it.
        const Answers = struct {
            first: ?*Wait = null,

            fn push(self: *Answers, w: *Wait, verdict: linux.E) void {
                w.verdict = verdict;
                w.next = self.first;
                self.first = w;
            }
        };

        gpa: Allocator,
        cfg: Config,
        mu: jc.SpinLock = .{},
        table: Table,
        seq: u64 = 0,
        next_wait: u64 = 0,
        files: std.AutoHashMapUnmanaged(u64, File) = .empty,
        holdings: std.AutoHashMapUnmanaged(Key, Holding) = .empty,
        /// Every wait by id, and the unanswered ones by request.
        waits: std.AutoArrayHashMapUnmanaged(u64, *Wait) = .empty,
        by_unique: std.AutoHashMapUnmanaged(u64, *Wait) = .empty,
        away: usize = 0,
        parked: []u32,
        early: [EARLY_MAX]u64 = @splat(0),
        early_next: usize = 0,
        stopping: bool = false,
        /// `files.count()`, for the close of a file while nothing is locked.
        /// Release on add, acquire on read: an `fh`'s own close follows its lock call's answer.
        files_live: std.atomic.Value(u32) = .init(0),
        /// The kernel side did not prove itself on this mount: the dispatcher
        /// asks (`disabled`) and answers ENOLCK to all.
        failed: std.atomic.Value(bool) = .init(false),

        pub fn init(gpa: Allocator, cfg: Config) Allocator.Error!Self {
            const parked = try gpa.alloc(u32, cfg.queues);
            @memset(parked, 0);
            return .{ .gpa = gpa, .cfg = cfg, .table = .init(gpa), .parked = parked };
        }

        /// After `stop`.
        pub fn deinit(self: *Self) void {
            for (self.waits.values()) |w| self.gpa.destroy(w);
            self.waits.deinit(self.gpa);
            self.by_unique.deinit(self.gpa);
            var f = self.files.valueIterator();
            while (f.next()) |v| v.owners.deinit(self.gpa);
            self.files.deinit(self.gpa);
            var h = self.holdings.valueIterator();
            while (h.next()) |v| v.fhs.deinit(self.gpa);
            self.holdings.deinit(self.gpa);
            self.gpa.free(self.parked);
            self.table.deinit();
            self.* = undefined;
        }

        /// The session ends: every wait is answered, and none parks again.
        /// `tick` has made its last run.
        pub fn stop(self: *Self) void {
            var out: Answers = .{};
            {
                self.mu.lock();
                defer self.mu.unlock();
                self.stopping = true;
                var i = self.waits.count();
                while (i > 0) {
                    i -= 1;
                    const w = self.waits.values()[i];
                    if (w.state == .away) continue;
                    _ = self.cancelLocked(w);
                    self.forgetWait(w);
                    // Not EINTR: with no signal pending that would reach the
                    // application as the kernel's own restart code (K2).
                    out.push(w, .NOTCONN);
                }
                self.settleAll(&out);
            }
            self.send(&out);
        }

        /// The kernel side does not work on this mount (Q6). Before the mount
        /// is ready: no application holds a lock.
        pub fn disable(self: *Self) void {
            self.failed.store(true, .release);
        }

        pub fn disabled(self: *const Self) bool {
            return self.failed.load(.acquire);
        }

        /// Did the kernel side mark the close of a file of `ino`, locked and
        /// closed just now? For the mount's proof, while nobody else locks it.
        pub fn closeSeen(self: *Self, ino: u64) bool {
            const fh = blk: {
                self.mu.lock();
                defer self.mu.unlock();
                var it = self.files.iterator();
                while (it.next()) |e| if (e.value_ptr.ino == ino) break :blk e.key_ptr.*;
                // Its RELEASE came first, and judged the mark.
                return cluster_lock_unmarked_closes.load() == 0;
            };
            const k = self.cfg.kernel;
            if (k.vtable.closed(k.ctx, fh)) return true;
            self.mu.lock();
            defer self.mu.unlock();
            return !self.files.contains(fh) and cluster_lock_unmarked_closes.load() == 0;
        }

        /// No open file has taken a lock.
        pub fn idle(self: *const Self) bool {
            return self.files_live.load(.acquire) == 0;
        }

        // ---- calls ----

        /// `F_SETLK`, `flock(LOCK_NB)`: `.SUCCESS`, `.AGAIN` or `.NOLCK`.
        pub fn tryLock(self: *Self, call: Call, mode: Mode) linux.E {
            if (!self.enter(call)) return .NOLCK;
            self.landIfGivingUp(call, mode);
            while (true) {
                var out: Answers = .{};
                var holder: ?Holder = null;
                const outcome = blk: {
                    self.mu.lock();
                    defer self.mu.unlock();
                    self.hold(call) catch break :blk error.OutOfMemory;
                    const o = self.set(call, .{ .try_lock = mode });
                    if ((o catch .granted) == .conflict) holder = self.holderOf(call, mode);
                    self.settle(call.ino, call.owner(self.cfg.member));
                    self.settleAll(&out);
                    break :blk o;
                };
                self.send(&out);
                switch (outcome catch return .NOLCK) {
                    .granted => {
                        stats.cluster_lock_grants.inc();
                        return .SUCCESS;
                    },
                    .conflict => if (!self.closeIfClosed(holder)) {
                        stats.cluster_lock_conflicts.inc();
                        return .AGAIN;
                    },
                    .queued, .deadlock, .stale => unreachable, // no wait; `seq` is minted under `mu`
                }
            }
        }

        /// `F_UNLCK`, `LOCK_UN`.
        pub fn unlock(self: *Self, call: Call) linux.E {
            self.landIfGivingUp(call, null);
            var out: Answers = .{};
            defer self.send(&out);
            self.mu.lock();
            defer self.mu.unlock();
            _ = self.set(call, .unlock) catch return .NOLCK;
            self.settle(call.ino, call.owner(self.cfg.member));
            self.settleAll(&out);
            return .SUCCESS;
        }

        pub const Blocker = struct { mode: Mode, range: Range, pid: u32 };

        /// `F_GETLK`: the lock that would refuse this one.
        pub fn blocker(self: *Self, call: Call, mode: Mode) ?Blocker {
            while (true) {
                const holder = blk: {
                    self.mu.lock();
                    defer self.mu.unlock();
                    break :blk self.holderOf(call, mode) orelse return null;
                };
                if (!self.closeIfClosed(holder)) return .{ .mode = holder.held.mode, .range = holder.held.range, .pid = holder.held.pid };
            }
        }

        /// `F_SETLKW`, `flock`: null = `reply` is answered here or later, by this
        /// service; else the answer, and `reply` was not kept.
        pub fn waitLock(self: *Self, call: Call, mode: Mode, unique: u64, queue: ?u32, now_ns: u64, reply: Reply) ?linux.E {
            if (!self.enter(call)) return .NOLCK;
            self.landIfGivingUp(call, mode);
            const detect = call.kind == .range and !self.cfg.kernel.vtable.ofd(self.cfg.kernel.ctx, call.tid);
            const fresh = self.gpa.create(Wait) catch return .NOLCK;
            var spare: ?*Wait = fresh;
            defer if (spare) |w| self.gpa.destroy(w);
            var out: Answers = .{};
            defer self.send(&out);
            self.mu.lock();
            defer self.mu.unlock();
            defer {
                self.settle(call.ino, call.owner(self.cfg.member));
                self.settleAll(&out);
            }
            if (self.stopping) return .NOTCONN;
            if (std.mem.indexOfScalar(u64, &self.early, unique)) |i| {
                self.early[i] = 0;
                stats.cluster_lock_interrupts.inc();
                return .INTR;
            }
            // Only a request that holds a queue's entry has one to wait in, and
            // a thread outside this pid namespace cannot be restarted.
            const full = queue == null or self.parked[queue.?] >= self.cfg.waits_per_queue or call.tid == 0;
            const back = self.returning(call, mode);
            if (full) {
                // Only a wait takes an entry: a free lock is still granted.
                if (back) |w| self.dropAway(w);
                const o = self.trySet(call, .{ .try_lock = mode }) catch return .NOLCK;
                if (o == .granted) {
                    stats.cluster_lock_grants.inc();
                    return .SUCCESS;
                }
                (if (call.tid == 0) &stats.cluster_lock_unrestartable else &stats.cluster_lock_wait_refusals).inc();
                return .NOLCK;
            }
            self.waits.ensureUnusedCapacity(self.gpa, 1) catch return .NOLCK;
            self.by_unique.ensureUnusedCapacity(self.gpa, 1) catch return .NOLCK;
            const id = if (back) |w| w.id else blk: {
                self.next_wait += 1;
                break :blk self.next_wait;
            };
            const o = self.trySet(call, .{ .wait_lock = .{ .mode = mode, .wait = id, .detect = detect } }) catch {
                if (back) |w| self.dropAway(w);
                return .NOLCK;
            };
            const since = if (back) |w| w.since_ns else now_ns;
            if (back) |w| {
                stats.cluster_lock_returns.inc();
                self.forgetWait(w);
                self.gpa.destroy(w);
            }
            switch (o) {
                .granted => {
                    stats.cluster_lock_grants.inc();
                    if (back != null) stats.cluster_lock_wait_ns.record(now_ns -| since);
                    return .SUCCESS;
                },
                .deadlock => return .DEADLK,
                .queued => {},
                .conflict, .stale => unreachable, // it waits; `seq` is minted under `mu`
            }
            fresh.* = .{ .id = id, .unique = unique, .queue = queue.?, .call = call, .mode = mode, .reply = reply, .since_ns = since, .request_ns = now_ns, .deadline = now_ns + self.cfg.recycle_ns };
            spare = null;
            self.waits.putAssumeCapacity(id, fresh);
            self.by_unique.putAssumeCapacity(unique, fresh);
            self.parked[queue.?] += 1;
            stats.cluster_lock_waiting.add(1);
            return null;
        }

        /// INTERRUPT of request `unique`, which may be no wait of ours, or not yet.
        pub fn interrupt(self: *Self, unique: u64, now_ns: u64) void {
            var out: Answers = .{};
            defer self.send(&out);
            self.mu.lock();
            defer self.mu.unlock();
            const w = self.by_unique.get(unique) orelse {
                self.early[self.early_next] = unique;
                self.early_next = (self.early_next + 1) % EARLY_MAX;
                return;
            };
            switch (w.state) {
                .parked => {
                    stats.cluster_lock_interrupts.inc();
                    // A grant that won is already in `out`, never here (§4.7).
                    _ = self.cancelLocked(w);
                    self.forgetWait(w);
                    out.push(w, .INTR);
                    self.settle(w.call.ino, w.call.owner(self.cfg.member));
                    self.settleAll(&out);
                },
                .restarting => w.interrupted = true,
                .notified => self.sendAway(w, now_ns, &out),
                .away => unreachable, // not in `by_unique`
            }
        }

        // ---- closes ----

        /// Could the close of a file need `flush` or `release`? For the ring
        /// worker, which answers a FLUSH that finds nothing.
        pub fn mayHold(self: *Self, ino: u64, lock_owner: u64) bool {
            if (self.idle()) return false;
            self.mu.lock();
            defer self.mu.unlock();
            return self.holdings.contains(.{ .ino = ino, .lock_owner = lock_owner, .kind = .range });
        }

        /// FLUSH: a process closed a descriptor of the file, and so gives up
        /// its POSIX locks on it. (An OFD owner is a file, never this one.)
        pub fn flush(self: *Self, ino: u64, lock_owner: u64) void {
            if (!self.mayHold(ino, lock_owner)) return;
            _ = self.unlock(.{ .ino = ino, .fh = 0, .lock_owner = lock_owner, .kind = .range, .range = .whole, .pid = 0, .tid = 0 });
        }

        /// RELEASE: the last descriptor of `fh` is gone, and with it every
        /// lock taken through it alone.
        pub fn release(self: *Self, fh: u64) void {
            if (self.idle()) return;
            const known = blk: {
                self.mu.lock();
                defer self.mu.unlock();
                break :blk self.files.contains(fh);
            };
            if (!known) return;
            const k = self.cfg.kernel;
            const marked = k.vtable.closed(k.ctx, fh);
            // Else a conflict did the close's work, and took the mark with it.
            if (self.closeFile(fh) and !marked) cluster_lock_unmarked_closes.fire("a file with a lock was closed and the close mark missed it");
        }

        /// The last FORGET of `ino`: no file of it is open, so no lock may be left.
        pub fn forget(self: *Self, ino: u64) void {
            if (self.idle()) return;
            var out: Answers = .{};
            defer self.send(&out);
            var left: usize = 0;
            {
                self.mu.lock();
                defer self.mu.unlock();
                while (self.table.inodes.contains(ino)) {
                    var it = self.holdings.keyIterator();
                    const key = while (it.next()) |k| {
                        if (k.ino == ino) break k.*;
                    } else break;
                    left += 1;
                    self.dropOwner(key);
                }
                if (left != 0) self.settleAll(&out);
            }
            if (left != 0) cluster_lock_stranded.fire("a lock outlived the last FORGET of its inode; dropped");
        }

        // ---- the clock ----

        /// Once a second or so: restart waits that grow old, answer the ones whose
        /// INTERRUPT did not come, give up the places nobody came back to.
        pub fn tick(self: *Self, now_ns: u64) void {
            while (self.dueForRestart(now_ns)) |w| {
                // Only this thread ends `.restarting`, so `w` stays valid. The
                // caller thread is inside the call: nothing answers it meanwhile.
                const restarts = self.cfg.kernel.vtable.restart(self.cfg.kernel.ctx, w.call.tid);
                var out: Answers = .{};
                defer self.send(&out);
                self.mu.lock();
                defer self.mu.unlock();
                if (restarts) {
                    stats.cluster_lock_recycles.inc();
                    w.state = .notified;
                    w.deadline = now_ns + NOTIFIED_NS;
                    if (w.interrupted) self.sendAway(w, now_ns, &out);
                } else {
                    stats.cluster_lock_recycle_failures.inc();
                    w.state = .parked;
                    w.deadline = now_ns + RETRY_NS;
                    // A second period of failures: the kernel's timeout is next,
                    // and it would end the mount.
                    const hopeless = now_ns -| w.request_ns >= 2 * self.cfg.recycle_ns;
                    if (w.interrupted or hopeless) {
                        _ = self.cancelLocked(w);
                        self.forgetWait(w);
                        if (!w.interrupted) stats.cluster_lock_unrestartable.inc();
                        out.push(w, if (w.interrupted) .INTR else .NOLCK);
                    } else {
                        // Its place is live again, and may already be its turn.
                        const o = self.set(w.call, .{ .wait_lock = .{ .mode = w.mode, .wait = w.id } }) catch .queued;
                        if (o == .granted) {
                            self.forgetWait(w);
                            self.countGrant(w, now_ns);
                            out.push(w, .SUCCESS);
                        }
                    }
                    self.settle(w.call.ino, w.call.owner(self.cfg.member));
                }
                self.settleAll(&out);
            }

            var out: Answers = .{};
            defer self.send(&out);
            self.mu.lock();
            defer self.mu.unlock();
            var i = self.waits.count();
            while (i > 0) {
                i -= 1;
                const w = self.waits.values()[i];
                if (w.deadline > now_ns) continue;
                switch (w.state) {
                    .parked, .restarting => {},
                    // The notification is set, so EINTR restarts the call.
                    .notified => self.sendAway(w, now_ns, &out),
                    .away => {
                        stats.cluster_lock_places_lost.inc();
                        self.dropAway(w);
                    },
                }
            }
            self.settleAll(&out);
        }

        // ---- internals: outside `mu` ----

        fn send(self: *Self, out: *Answers) void {
            while (out.first) |w| {
                out.first = w.next;
                w.reply.answer(w.verdict);
                self.gpa.destroy(w);
            }
        }

        /// Watch `call.fh` before anything is asked for through it.
        fn enter(self: *Self, call: Call) bool {
            {
                self.mu.lock();
                defer self.mu.unlock();
                if (self.files.contains(call.fh)) return true;
            }
            // Twice by two threads is harmless: the file is open in both calls.
            const k = self.cfg.kernel;
            if (!k.vtable.enter(k.ctx, call.fh)) return false;
            self.mu.lock();
            defer self.mu.unlock();
            const gop = self.files.getOrPut(self.gpa, call.fh) catch {
                k.vtable.leave(k.ctx, call.fh);
                return false;
            };
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .ino = call.ino };
                _ = self.files_live.fetchAdd(1, .release);
                stats.cluster_lock_files.add(1);
            }
            return true;
        }

        /// The landing law. `mode` null = unlock.
        fn landIfGivingUp(self: *Self, call: Call, mode: ?Mode) void {
            if (mode == .write) return;
            const gives_up = blk: {
                self.mu.lock();
                defer self.mu.unlock();
                break :blk self.table.holdsWrite(call.ino, call.owner(self.cfg.member), call.range);
            };
            if (gives_up) self.land(call.ino);
        }

        fn land(self: *Self, ino: u64) void {
            stats.cluster_lock_landings.inc();
            self.cfg.landing.call(self.cfg.landing.ctx, ino);
        }

        const Holder = struct { held: table_mod.Held, fhs: [VERIFY_MAX]u64, n: usize };

        /// Are all files the holder locked through closed? Then do what their
        /// RELEASEs will: true = the table has changed, ask it again.
        fn closeIfClosed(self: *Self, holder: ?Holder) bool {
            const h = holder orelse return true;
            if (h.n == 0) return false;
            const k = self.cfg.kernel;
            for (h.fhs[0..h.n]) |fh| if (!k.vtable.closed(k.ctx, fh)) {
                // Open, or its RELEASE was here since: the record goes before the mark.
                self.mu.lock();
                defer self.mu.unlock();
                return !self.files.contains(fh);
            };
            for (h.fhs[0..h.n]) |fh| if (self.closeFile(fh)) stats.cluster_lock_closed_first.inc();
            return true;
        }

        /// Land, then release and forget in one step: whoever still finds the
        /// record does it. True = this call did.
        fn closeFile(self: *Self, fh: u64) bool {
            const ino = blk: {
                self.mu.lock();
                defer self.mu.unlock();
                const f = self.files.getPtr(fh) orelse return false;
                for (f.owners.items) |key| {
                    if (self.table.holdsWrite(key.ino, self.ownerOf(key), .whole)) break :blk f.ino;
                }
                break :blk null;
            };
            if (ino) |i| self.land(i);
            var out: Answers = .{};
            defer self.send(&out);
            {
                self.mu.lock();
                defer self.mu.unlock();
                const f = self.files.getPtr(fh) orelse return false;
                while (f.owners.pop()) |key| {
                    const h = self.holdings.getPtr(key).?;
                    _ = h.fhs.swapRemove(std.mem.indexOfScalar(u64, h.fhs.items, fh).?);
                    if (h.fhs.items.len == 0) self.dropOwner(key);
                }
                f.owners.deinit(self.gpa);
                _ = self.files.remove(fh);
                _ = self.files_live.fetchSub(1, .release);
                stats.cluster_lock_files.sub(1);
                self.settleAll(&out);
            }
            const k = self.cfg.kernel;
            k.vtable.leave(k.ctx, fh);
            return true;
        }

        /// The oldest-due parked wait, now `.restarting`: the table grants it
        /// nothing until the restarted call returns, but keeps its place.
        fn dueForRestart(self: *Self, now_ns: u64) ?*Wait {
            self.mu.lock();
            defer self.mu.unlock();
            for (self.waits.values()) |w| {
                if (w.state != .parked or w.deadline > now_ns) continue;
                if (!self.table.recycle(w.call.ino, self.cfg.member, w.id, std.math.maxInt(u64))) continue;
                w.state = .restarting;
                return w;
            }
            return null;
        }

        // ---- internals: under `mu` ----

        fn ownerOf(self: *const Self, key: Key) Owner {
            return .{ .member = self.cfg.member, .lock_owner = key.lock_owner, .kind = key.kind };
        }

        fn set(self: *Self, call: Call, op: table_mod.Op) table_mod.Error!table_mod.Outcome {
            self.seq += 1;
            return self.table.set(.{ .ino = call.ino, .owner = call.owner(self.cfg.member), .range = call.range, .op = op, .pid = call.pid, .seq = self.seq });
        }

        fn trySet(self: *Self, call: Call, op: table_mod.Op) table_mod.Error!table_mod.Outcome {
            try self.hold(call);
            return self.set(call, op);
        }

        /// Record that the call's owner locks through `call.fh`.
        fn hold(self: *Self, call: Call) Allocator.Error!void {
            const key: Key = .{ .ino = call.ino, .lock_owner = call.lock_owner, .kind = call.kind };
            const f = self.files.getPtr(call.fh).?;
            for (f.owners.items) |k| if (std.meta.eql(k, key)) return;
            try f.owners.ensureUnusedCapacity(self.gpa, 1);
            const gop = try self.holdings.getOrPut(self.gpa, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{};
                stats.cluster_lock_owners.add(1);
            }
            gop.value_ptr.fhs.append(self.gpa, call.fh) catch |e| {
                if (gop.value_ptr.fhs.items.len == 0) self.unhold(key);
                return e;
            };
            f.owners.appendAssumeCapacity(key);
        }

        fn unhold(self: *Self, key: Key) void {
            var e = self.holdings.fetchRemove(key) orelse return;
            for (e.value.fhs.items) |fh| {
                const owners = &self.files.getPtr(fh).?.owners;
                for (owners.items, 0..) |k, i| if (std.meta.eql(k, key)) {
                    _ = owners.swapRemove(i);
                    break;
                };
            }
            e.value.fhs.deinit(self.gpa);
            stats.cluster_lock_owners.sub(1);
        }

        /// Forget an owner that neither holds nor waits any more.
        fn settle(self: *Self, ino: u64, owner: Owner) void {
            if (self.table.names(ino, owner)) return;
            self.unhold(.{ .ino = ino, .lock_owner = owner.lock_owner, .kind = owner.kind });
        }

        /// Release everything an owner holds. Unlocking whole entries needs no memory.
        fn dropOwner(self: *Self, key: Key) void {
            _ = self.set(.{ .ino = key.ino, .fh = 0, .lock_owner = key.lock_owner, .kind = key.kind, .range = .whole, .pid = 0, .tid = 0 }, .unlock) catch {};
            self.unhold(key);
        }

        fn holderOf(self: *Self, call: Call, mode: Mode) ?Holder {
            const range: Range = if (call.kind == .flock) .whole else call.range;
            const held = self.table.blocker(call.ino, call.owner(self.cfg.member), range, mode) orelse return null;
            var h: Holder = .{ .held = held, .fhs = undefined, .n = 0 };
            const holding = self.holdings.getPtr(.{ .ino = call.ino, .lock_owner = held.owner.lock_owner, .kind = held.owner.kind }) orelse return h;
            if (holding.fhs.items.len > VERIFY_MAX) return h;
            h.n = holding.fhs.items.len;
            @memcpy(h.fhs[0..h.n], holding.fhs.items);
            return h;
        }

        /// Take the table's grants to the waits they answer.
        fn settleAll(self: *Self, out: *Answers) void {
            for (self.table.grants()) |g| {
                const w = self.waits.get(g.wait) orelse {
                    cluster_lock_unknown_grants.fire("a grant for a wait this mount does not know");
                    continue;
                };
                self.forgetWait(w);
                self.countGrant(w, clock.monotonicNs());
                out.push(w, .SUCCESS);
            }
            self.table.clearGrants();
        }

        fn countGrant(_: *Self, w: *const Wait, now_ns: u64) void {
            stats.cluster_lock_grants.inc();
            stats.cluster_lock_wait_ns.record(now_ns -| w.since_ns);
        }

        fn cancelLocked(self: *Self, w: *const Wait) table_mod.Cancel {
            return self.table.cancel(w.call.ino, w.call.owner(self.cfg.member), w.call.range, w.mode, w.id);
        }

        /// `w` leaves every index; the caller answers or destroys it.
        fn forgetWait(self: *Self, w: *Wait) void {
            _ = self.waits.swapRemove(w.id);
            if (w.state == .away) {
                self.away -= 1;
            } else self.leaveQueue(w);
        }

        fn leaveQueue(self: *Self, w: *const Wait) void {
            _ = self.by_unique.remove(w.unique);
            self.parked[w.queue] -= 1;
            stats.cluster_lock_waiting.sub(1);
        }

        /// Answer EINTR for the restart. A copy keeps the place: `reply` leaves with `out`.
        fn sendAway(self: *Self, w: *Wait, now_ns: u64, out: *Answers) void {
            const place = self.gpa.create(Wait) catch {
                // No memory to keep the place: the call queues anew.
                _ = self.cancelLocked(w);
                self.forgetWait(w);
                out.push(w, .INTR);
                return;
            };
            self.leaveQueue(w);
            place.* = w.*;
            place.state = .away;
            place.deadline = now_ns + RETURN_NS;
            self.away += 1;
            self.waits.getPtr(w.id).?.* = place;
            out.push(w, .INTR);
        }

        /// The place kept for this very call, if it is a restarted one.
        fn returning(self: *Self, call: Call, mode: Mode) ?*Wait {
            if (self.away == 0) return null;
            for (self.waits.values()) |w| {
                if (w.state == .away and w.mode == mode and std.meta.eql(w.call, call)) return w;
            }
            return null;
        }

        fn dropAway(self: *Self, w: *Wait) void {
            _ = self.cancelLocked(w);
            self.settle(w.call.ino, w.call.owner(self.cfg.member));
            self.forgetWait(w);
            self.gpa.destroy(w);
        }
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The kernel and the landing, as a script sees and steers them.
const Fake = struct {
    mu: jc.SpinLock = .{},
    /// Watched files: closed or not.
    files: [8]?bool = @splat(null),
    lands: std.atomic.Value(u32) = .init(0),
    restarts: std.atomic.Value(u32) = .init(0),
    restarts_work: bool = true,
    has_room: bool = true,
    ofd_tid: u32 = 0,
    /// Closed, and released through `script`, just before the next look at a mark.
    release_first: ?struct { script: *Script, fh: u64 } = null,

    fn of(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn enter(ctx: *anyopaque, fh: u64) bool {
        const f = of(ctx);
        f.mu.lock();
        defer f.mu.unlock();
        if (f.has_room) f.files[fh] = false;
        return f.has_room;
    }
    fn closed(ctx: *anyopaque, fh: u64) bool {
        const f = of(ctx);
        if (f.release_first) |r| {
            f.release_first = null;
            r.script.release(r.fh);
        }
        f.mu.lock();
        defer f.mu.unlock();
        return f.files[fh] orelse false;
    }
    fn leave(ctx: *anyopaque, fh: u64) void {
        const f = of(ctx);
        f.mu.lock();
        defer f.mu.unlock();
        f.files[fh] = null;
    }
    fn restart(ctx: *anyopaque, _: u32) bool {
        const f = of(ctx);
        _ = f.restarts.fetchAdd(1, .monotonic);
        return f.restarts_work;
    }
    fn ofd(ctx: *anyopaque, tid: u32) bool {
        return of(ctx).ofd_tid == tid;
    }
    fn land(ctx: *anyopaque, _: u64) void {
        _ = of(ctx).lands.fetchAdd(1, .monotonic);
    }
    const vtable: Kernel.VTable = .{ .enter = enter, .closed = closed, .leave = leave, .restart = restart, .ofd = ofd };

    fn config(self: *Fake) Config {
        return .{ .member = .{ .id = 1, .epoch = 1 }, .kernel = .{ .ctx = self, .vtable = &vtable }, .landing = .{ .ctx = self, .call = land }, .queues = 1, .waits_per_queue = 3 };
    }
};

const TestReply = struct {
    slot: *std.atomic.Value(u32),
    const none = std.math.maxInt(u32);

    fn answer(self: TestReply, e: linux.E) void {
        std.debug.assert(self.slot.swap(@backingInt(e), .release) == none);
    }
};

const TestService = Service(TestReply);

/// Process `n` through its own open file `n` (thread `n` too).
fn callOf(n: u32, kind: Kind) Call {
    return .{ .ino = 1, .fh = n, .lock_owner = 100 + n, .kind = kind, .range = .whole, .pid = n, .tid = n };
}

const Script = struct {
    fake: Fake = .{},
    s: TestService = undefined,
    answers: [8]std.atomic.Value(u32) = @splat(.init(TestReply.none)),
    unique: u64 = 0,

    fn start(self: *Script, gpa: Allocator) !void {
        self.s = try .init(gpa, self.fake.config());
    }
    fn end(self: *Script) void {
        self.s.stop();
        self.s.deinit();
    }
    /// The last close of `fh`, then its RELEASE.
    fn release(self: *Script, fh: u64) void {
        if (self.fake.files[fh] != null) self.fake.files[fh] = true;
        self.s.release(fh);
    }
    fn wait(self: *Script, c: Call, mode: Mode, now_ns: u64) ?linux.E {
        self.unique += 1;
        self.answers[c.tid].store(TestReply.none, .monotonic);
        return self.s.waitLock(c, mode, self.unique, 0, now_ns, .{ .slot = &self.answers[c.tid] });
    }
    fn answer(self: *Script, n: u32) ?linux.E {
        const v = self.answers[n].load(.acquire);
        return if (v == TestReply.none) null else @fromBackingInt(@intCast(@as(u16, @intCast(v))));
    }
};

test "lock service: a write lock is given up only after landing, and an unlock grants the wait behind it" {
    var t: Script = .{};
    try t.start(testing.allocator);
    defer t.end();
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .range), .write));
    try testing.expectEqual(linux.E.AGAIN, t.s.tryLock(callOf(2, .range), .read));
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(2, .range), .read, 0));
    const by = t.s.blocker(callOf(3, .range), .read).?;
    try testing.expectEqual(TestService.Blocker{ .mode = .write, .range = .whole, .pid = 1 }, by);
    try testing.expectEqual(@as(u32, 0), t.fake.lands.load(.monotonic));
    try testing.expectEqual(linux.E.SUCCESS, t.s.unlock(callOf(1, .range)));
    try testing.expectEqual(@as(u32, 1), t.fake.lands.load(.monotonic));
    try testing.expectEqual(linux.E.SUCCESS, t.answer(2).?);
    // A read lock has nothing to land; a downgrade does.
    try testing.expectEqual(linux.E.SUCCESS, t.s.unlock(callOf(2, .range)));
    try testing.expectEqual(@as(u32, 1), t.fake.lands.load(.monotonic));
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .read));
    try testing.expectEqual(@as(u32, 2), t.fake.lands.load(.monotonic));
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(2, .flock), .read));
}

test "lock service: a closed file never refuses a lock before its RELEASE arrives, and the RELEASE then finds nothing" {
    for ([_]Kind{ .range, .flock }) |kind| {
        var t: Script = .{};
        try t.start(testing.allocator);
        defer t.end();
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, kind), .write));
        // The same owner through a second open file: one close is not enough.
        var second = callOf(1, kind);
        second.fh = 4;
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(second, .write));
        t.fake.files[1] = true;
        try testing.expectEqual(linux.E.AGAIN, t.s.tryLock(callOf(2, kind), .write));
        t.fake.files[4] = true;
        try testing.expectEqual(@as(?TestService.Blocker, null), t.s.blocker(callOf(2, kind), .write));
        const lands = t.fake.lands.load(.monotonic);
        try testing.expect(lands > 0);
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(2, kind), .write));
        t.release(1);
        t.release(4);
        try testing.expectEqual(lands, t.fake.lands.load(.monotonic));
        try testing.expectEqual(linux.E.AGAIN, t.s.tryLock(callOf(3, kind), .write));
        t.release(2);
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(3, kind), .write));
    }
}

test "lock service: FLUSH ends the POSIX locks of its process alone; a late RELEASE spares what it took again elsewhere" {
    var t: Script = .{};
    try t.start(testing.allocator);
    defer t.end();
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .range), .write));
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    try testing.expect(t.s.mayHold(1, 101) and !t.s.mayHold(1, 102) and !t.s.mayHold(2, 101));
    t.s.flush(1, 102);
    try testing.expectEqual(linux.E.AGAIN, t.s.tryLock(callOf(2, .range), .write));
    t.s.flush(1, 101);
    try testing.expectEqual(linux.E.AGAIN, t.s.tryLock(callOf(2, .flock), .write));
    var again = callOf(1, .range);
    again.fh = 3;
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(again, .write));
    t.release(1);
    try testing.expectEqual(linux.E.AGAIN, t.s.tryLock(callOf(2, .range), .write));
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(2, .flock), .write));
}

test "lock service: an interrupt ends its wait whether it comes before or after the registration" {
    var t: Script = .{};
    try t.start(testing.allocator);
    defer t.end();
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    t.s.interrupt(1, 0);
    try testing.expectEqual(linux.E.INTR, t.wait(callOf(2, .flock), .write, 0).?);
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(2, .flock), .write, 0));
    t.s.interrupt(2, 0);
    try testing.expectEqual(linux.E.INTR, t.answer(2).?);
    // The wait is gone: the unlock leaves the lock free.
    try testing.expectEqual(linux.E.SUCCESS, t.s.unlock(callOf(1, .flock)));
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(3, .flock), .write));
}

test "lock service: a restarted wait keeps its place; one that does not return, or cannot be restarted, does not block the queue" {
    var t: Script = .{};
    try t.start(testing.allocator);
    defer t.end();
    const s = std.time.ns_per_s;
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(2, .flock), .write, 0));
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(3, .flock), .write, 30 * s));
    t.s.tick(59 * s);
    try testing.expectEqual(@as(u32, 0), t.fake.restarts.load(.monotonic));
    t.s.tick(60 * s);
    try testing.expectEqual(@as(u32, 1), t.fake.restarts.load(.monotonic));
    // Notified: no grant may overtake the restart.
    try testing.expectEqual(linux.E.SUCCESS, t.s.unlock(callOf(1, .flock)));
    try testing.expect(t.answer(2) == null and t.answer(3) == null);
    t.s.interrupt(1, 60 * s);
    try testing.expectEqual(linux.E.INTR, t.answer(2).?);
    try testing.expectEqual(@as(?linux.E, null), t.answer(3));
    try testing.expectEqual(linux.E.SUCCESS, t.wait(callOf(2, .flock), .write, 60 * s).?);

    // The INTERRUPT is lost: answered anyway, and then nobody returns.
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(4, .flock), .write, 60 * s));
    t.s.tick(90 * s);
    t.s.tick(91 * s);
    try testing.expectEqual(linux.E.INTR, t.answer(3).?);
    try testing.expectEqual(linux.E.SUCCESS, t.s.unlock(callOf(2, .flock)));
    try testing.expectEqual(@as(?linux.E, null), t.answer(4));
    t.s.tick(96 * s);
    try testing.expectEqual(linux.E.SUCCESS, t.answer(4).?);

    // The restart fails: the wait stays, and is tried again.
    t.fake.restarts_work = false;
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(5, .flock), .write, 100 * s));
    t.s.tick(160 * s);
    t.s.tick(161 * s);
    try testing.expectEqual(@as(u32, 4), t.fake.restarts.load(.monotonic));
    try testing.expectEqual(@as(?linux.E, null), t.answer(5));
    try testing.expectEqual(linux.E.SUCCESS, t.s.unlock(callOf(4, .flock)));
    try testing.expectEqual(linux.E.SUCCESS, t.answer(5).?);
}

test "lock service: a RELEASE between a conflict and its look at the mark does not leave the lock held" {
    for ([_]Kind{ .range, .flock }) |kind| {
        var t: Script = .{};
        try t.start(testing.allocator);
        defer t.end();
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, kind), .write));
        t.fake.release_first = .{ .script = &t, .fh = 1 };
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(2, kind), .write));
        t.fake.release_first = .{ .script = &t, .fh = 2 };
        try testing.expectEqual(@as(?TestService.Blocker, null), t.s.blocker(callOf(3, kind), .write));
    }
}

test "lock service: ENOLCK past a queue's wait entries and for a file that cannot be watched; a free lock is still granted" {
    var t: Script = .{};
    try t.start(testing.allocator);
    defer t.end();
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    for (2..5) |n| try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(@intCast(n), .flock), .write, 0));
    try testing.expectEqual(linux.E.NOLCK, t.wait(callOf(5, .flock), .write, 0).?);
    try testing.expectEqual(linux.E.SUCCESS, t.wait(callOf(5, .range), .write, 0).?);
    t.s.interrupt(1, 0);
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(5, .flock), .write, 0));
    t.fake.has_room = false;
    try testing.expectEqual(linux.E.NOLCK, t.s.tryLock(callOf(6, .flock), .read));
    // The end of the session answers everyone.
    t.s.stop();
    for ([_]u32{ 3, 4, 5 }) |n| try testing.expectEqual(linux.E.NOTCONN, t.answer(n).?);
}

test "lock service: a wait that cannot be restarted is refused before the request timeout, not left to it" {
    // Two periods end before the kernel's timeout, whatever it is.
    for ([_]u16{ 15, 60, 135, 600 }) |timeout| {
        try testing.expect(2 * recycleNs(timeout) + 5 * std.time.ns_per_s / 3 < @as(u64, timeout) * std.time.ns_per_s);
    }
    try testing.expectEqual(RECYCLE_NS, recycleNs(135));
    var t: Script = .{};
    t.fake.restarts_work = false;
    try t.start(testing.allocator);
    defer t.end();
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    try testing.expectEqual(@as(?linux.E, null), t.wait(callOf(2, .flock), .write, 0));
    var s: u64 = 60;
    while (s < 120) : (s += 1) {
        t.s.tick(s * std.time.ns_per_s);
        try testing.expectEqual(@as(?linux.E, null), t.answer(2));
    }
    t.s.tick(120 * std.time.ns_per_s);
    try testing.expectEqual(linux.E.NOLCK, t.answer(2).?);
    // A thread with no name here cannot be restarted at all; it may still lock.
    var foreign = callOf(3, .flock);
    foreign.tid = 0;
    try testing.expectEqual(linux.E.NOLCK, t.wait(foreign, .write, 0).?);
    try testing.expectEqual(linux.E.SUCCESS, t.s.unlock(callOf(1, .flock)));
    try testing.expectEqual(linux.E.SUCCESS, t.wait(foreign, .write, 0).?);
}

test "lock service: a RELEASE whose close was not marked is counted; closeSeen judges a close by its mark, before or after the RELEASE" {
    const testlog = @import("../core/log.zig").testing;
    testlog.expectErrorLogs(1);
    var t: Script = .{};
    try t.start(testing.allocator);
    defer t.end();
    const before = cluster_lock_unmarked_closes.load();
    const ino = callOf(1, .flock).ino;
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    try testing.expect(!t.s.closeSeen(ino));
    t.release(1);
    try testing.expectEqual(before, cluster_lock_unmarked_closes.load());
    if (before == 0) try testing.expect(t.s.closeSeen(ino));
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    t.s.release(1);
    try testing.expectEqual(before + 1, cluster_lock_unmarked_closes.load());
    try testing.expect(t.s.idle());
    try testing.expect(!t.s.closeSeen(ino));
    try testlog.expectAllFired();
}

test "lock service: a cycle of POSIX waits is EDEADLK; an OFD wait in it is not" {
    for ([_]u32{ 0, 2 }) |ofd_tid| {
        var t: Script = .{};
        t.fake.ofd_tid = ofd_tid;
        try t.start(testing.allocator);
        defer t.end();
        var other = callOf(2, .range);
        other.ino = 2;
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .range), .write));
        try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(other, .write));
        var c = callOf(1, .range);
        c.ino = 2;
        c.fh = 3;
        try testing.expectEqual(@as(?linux.E, null), t.wait(c, .write, 0));
        var d = callOf(2, .range);
        d.fh = 4;
        try testing.expectEqual(if (ofd_tid == 0) linux.E.DEADLK else null, t.wait(d, .write, 0));
    }
}

test "lock service: a lock left at the last FORGET is dropped and counted" {
    @import("../core/log.zig").testing.expectErrorLogs(1);
    var t: Script = .{};
    try t.start(testing.allocator);
    defer t.end();
    const before = cluster_lock_stranded.load();
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(1, .flock), .write));
    t.s.forget(2);
    try testing.expectEqual(before, cluster_lock_stranded.load());
    t.s.forget(1);
    try testing.expectEqual(before + 1, cluster_lock_stranded.load());
    try testing.expectEqual(linux.E.SUCCESS, t.s.tryLock(callOf(2, .flock), .write));
    try @import("../core/log.zig").testing.expectAllFired();
}

test "lock service: a failed allocation is an ENOLCK, or a restarted wait's lost place; it leaves nothing behind" {
    var at: usize = 0;
    while (true) : (at += 1) {
        var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = at });
        var t: Script = .{};
        t.start(failing.allocator()) catch continue;
        defer t.end();
        const got = t.s.tryLock(callOf(1, .flock), .write);
        try testing.expect(got == .SUCCESS or got == .NOLCK);
        if (t.wait(callOf(2, .flock), .write, 0)) |e| try testing.expect(e == .NOLCK or got == .NOLCK);
        t.s.tick(RECYCLE_NS);
        t.s.interrupt(1, RECYCLE_NS);
        t.release(1);
        t.release(2);
        t.s.tick(2 * RECYCLE_NS);
        try testing.expectEqual(@as(usize, 0), t.s.table.inodes.count());
        try testing.expectEqual(@as(u32, 0), t.s.holdings.count() + t.s.files.count());
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(at > 5);
}

test "lock service: threads that count under a lock lose no update while their waits are restarted and interrupted under them" {
    const THREADS = 4;
    const ROUNDS = 200;
    const Shared = struct {
        t: Script = .{},
        unique: std.atomic.Value(u64) = .init(0),
        count: u64 = 0,
        live: std.atomic.Value(u32) = .init(THREADS),

        fn run(self: *@This(), n: u32) void {
            defer _ = self.live.fetchSub(1, .release);
            const c = callOf(n, .flock);
            for (0..ROUNDS) |_| {
                while (true) {
                    self.t.answers[n].store(TestReply.none, .monotonic);
                    const u = self.unique.fetchAdd(1, .monotonic) + 1;
                    const e = self.t.s.waitLock(c, .write, u, 0, 0, .{ .slot = &self.t.answers[n] }) orelse blk: {
                        while (self.t.answer(n) == null) std.Thread.yield() catch {};
                        break :blk self.t.answer(n).?;
                    };
                    if (e == .SUCCESS) break;
                    std.debug.assert(e == .INTR);
                }
                // Not atomic: only the lock keeps the count whole.
                const seen = @as(*volatile u64, &self.count).*;
                std.Thread.yield() catch {};
                @as(*volatile u64, &self.count).* = seen + 1;
                std.debug.assert(self.t.s.unlock(c) == .SUCCESS);
            }
        }
    };
    var sh: Shared = .{};
    var cfg = sh.t.fake.config();
    cfg.waits_per_queue = THREADS;
    sh.t.s = try .init(testing.allocator, cfg);
    defer sh.t.end();
    var threads: [THREADS]std.Thread = undefined;
    for (&threads, 1..) |*th, n| th.* = try std.Thread.spawn(.{}, Shared.run, .{ &sh, @as(u32, @intCast(n)) });
    var now: u64 = 0;
    while (sh.live.load(.acquire) != 0) {
        // A wait is overdue after a few ticks: most are granted, many restarted.
        now += RECYCLE_NS / 8;
        sh.t.s.tick(now);
        sh.t.s.interrupt(sh.unique.load(.monotonic), now);
        std.Thread.yield() catch {};
    }
    for (threads) |th| th.join();
    try testing.expectEqual(@as(u64, THREADS * ROUNDS), sh.count);
    try testing.expect(sh.t.fake.restarts.load(.monotonic) > 0);
}
