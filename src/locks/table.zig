//! The authority's lock table (decision 0005 §5.2): every POSIX, OFD and
//! `flock` lock on the inodes of the slots this node leases, and the waits
//! queued behind them. RAM only; the clients are the source of truth.
//!
//! Semantics are the local kernel's (`fs/locks.c`), so an application sees no
//! difference between one mount and many:
//!   * POSIX and OFD ranges split, merge, upgrade and downgrade as
//!     `posix_lock_inode` does; an owner never conflicts with itself.
//!   * `flock` locks are a separate space: they never conflict with ranges. A
//!     conversion drops the old lock BEFORE it looks for a conflict, even when
//!     it then fails (`flock_lock_inode`).
//!   * A new request is judged against HELD locks only, never against waiters:
//!     a try-lock must not answer "would block" for a lock nobody holds.
//!     Waiters are granted in arrival order.
//!
//! A plain structure: the caller's lock guards every call, and nothing here
//! waits, does I/O or reads a clock. Grants made on behalf of a waiter are
//! collected in `grants()` for the caller to deliver after it drops the lock.

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// The kernel's `OFFSET_MAX`: the inclusive end of a lock "to end of file".
pub const OFFSET_MAX: u64 = std.math.maxInt(i64);

/// Inclusive at both ends, as `struct fuse_file_lock` carries it.
pub const Range = struct {
    start: u64,
    end: u64,

    pub const whole: Range = .{ .start = 0, .end = OFFSET_MAX };

    /// Null for a range the kernel could not have sent.
    pub fn init(start: u64, end: u64) ?Range {
        if (start > end or end > OFFSET_MAX) return null;
        return .{ .start = start, .end = end };
    }

    pub fn overlaps(a: Range, b: Range) bool {
        return a.start <= b.end and b.start <= a.end;
    }

    pub fn contains(a: Range, b: Range) bool {
        return a.start <= b.start and b.end <= a.end;
    }

    /// `a` ends right before `b` starts, or the reverse (no overflow: an
    /// end is at most `OFFSET_MAX`).
    fn touches(a: Range, b: Range) bool {
        return a.end + 1 == b.start or b.end + 1 == a.start;
    }
};

/// The two lock spaces. FUSE does not say whether a range lock is POSIX or
/// OFD, and nothing here needs it: their owners differ (`lock_owner` hashes the
/// process's file table or the open file), and only `Wait.detect` treats them apart.
pub const Kind = enum(u8) { range, flock };
pub const Mode = enum(u8) { read, write };

/// One incarnation of one mount. A re-joined member is another one.
pub const MemberId = struct { id: u64, epoch: u64 };

pub const Owner = struct {
    member: MemberId,
    /// The kernel's `lock_owner`, unique within one connection.
    lock_owner: u64,
    kind: Kind,

    pub fn eql(a: Owner, b: Owner) bool {
        return std.meta.eql(a, b);
    }
};

pub const Held = struct {
    owner: Owner,
    range: Range,
    mode: Mode,
    pid: u32,

    fn blocks(self: Held, owner: Owner, range: Range, mode: Mode) bool {
        return clashes(self.owner, self.range, self.mode, owner, range, mode);
    }
};

fn clashes(ao: Owner, ar: Range, am: Mode, bo: Owner, br: Range, bm: Mode) bool {
    if ((ao.kind == .flock) != (bo.kind == .flock)) return false;
    if (am == .read and bm == .read) return false;
    return ar.overlaps(br) and !ao.eql(bo);
}

pub const Op = union(enum) {
    unlock,
    /// Answer `conflict` if it cannot be granted now.
    try_lock: Mode,
    /// Queue if it cannot be granted now, under the client's id for the
    /// blocked call: unique in its member incarnation, and the same id when
    /// the client re-sends the call, which so keeps its place.
    wait_lock: Wait,
};

pub const Wait = struct {
    mode: Mode,
    wait: u64,
    /// Look for a cycle of waits. Off for `flock` and OFD: their owner is no
    /// one process, so another thread may still release what it holds
    /// (`posix_locks_deadlock`).
    detect: bool = true,
};

pub const Request = struct {
    ino: u64,
    owner: Owner,
    /// Ignored for `flock`, which locks the whole file.
    range: Range = .whole,
    op: Op,
    pid: u32 = 0,
    /// Minted from one counter per member incarnation. A client has one
    /// request at a time in flight per (inode, owner).
    seq: u64,
};

pub const Outcome = enum {
    granted,
    conflict,
    queued,
    /// `F_SETLKW` would close a cycle of waits (EDEADLK).
    deadlock,
    /// Not newer than what this table has seen of the stream: a duplicate, or
    /// a request whose stream was forgotten. Nothing was done. A client that
    /// still waits for this answer sends the request again under a new seq,
    /// which is safe: every operation here is idempotent for its owner.
    stale,
};

pub const Error = error{
    OutOfMemory,
    /// A `wait` id reused for a different call: a client defect.
    WaitMismatch,
};

pub const Cancel = enum { cancelled, already_granted };

/// A queued wait that got its lock: owed to the member as `lock_granted`.
pub const Grant = struct { owner: Owner, ino: u64, wait: u64 };

/// The kernel's order of limit (`MAX_DEADLK_ITERATIONS`, 10): a longer cycle
/// is not found.
pub const DEADLOCK_DEPTH = 10;

/// Idle streams remembered per member, so a delayed duplicate is recognised.
/// Forgetting the oldest one raises the member's floor instead, which can only
/// refuse more (`stale`), never less. The bound is what a member costs here:
/// 256 × 32 B = 8 KiB. It must exceed the requests one member has in flight
/// at once for a reordered fresh one not to fall under the floor.
const RETIRED_MAX = 256;

/// The most entries one lock can add to an owner's ranges: it splits one
/// entry in two and adds its own.
const GROWTH = 2;

const Waiter = struct {
    owner: Owner,
    range: Range,
    mode: Mode,
    pid: u32,
    wait: u64,
    detect: bool,
    /// Set while the client restarts the blocked call (decision 0005 §4.5):
    /// nothing is granted to it, but it keeps its place until this time.
    recycle_until: ?u64 = null,
};

const Inode = struct {
    held: std.ArrayList(Held) = .empty,
    waiters: std.ArrayList(Waiter) = .empty,

    /// The blocking lock with the lowest start (what `F_GETLK` reports).
    fn conflict(self: *const Inode, owner: Owner, range: Range, mode: Mode) ?Held {
        var first: ?Held = null;
        for (self.held.items) |h| {
            if (!h.blocks(owner, range, mode)) continue;
            if (first == null or h.range.start < first.?.range.start) first = h;
        }
        return first;
    }

    /// Would unlocking `range` cut the middle out of one entry?
    fn splits(self: *const Inode, owner: Owner, range: Range) bool {
        for (self.held.items) |h| {
            if (h.owner.eql(owner) and h.range.start < range.start and range.end < h.range.end) return true;
        }
        return false;
    }

    /// Remove `owner`'s claim on `range`. Grows by at most one entry.
    fn carve(self: *Inode, owner: Owner, range: Range) void {
        var i: usize = 0;
        while (i < self.held.items.len) {
            const h = self.held.items[i];
            if (!h.owner.eql(owner) or !h.range.overlaps(range)) {
                i += 1;
                continue;
            }
            var left = h;
            var right = h;
            const has_left = h.range.start < range.start;
            const has_right = range.end < h.range.end;
            if (has_left) left.range.end = range.start - 1;
            if (has_right) right.range.start = range.end + 1;
            if (has_left) {
                self.held.items[i] = left;
                if (has_right) self.held.appendAssumeCapacity(right);
                i += 1;
            } else if (has_right) {
                self.held.items[i] = right;
                i += 1;
            } else _ = self.held.swapRemove(i);
        }
    }

    /// Give `lock` to its owner: over whatever it held there, joined with its
    /// adjacent ranges of the same mode. Grows by at most `GROWTH`.
    fn put(self: *Inode, lock: Held) void {
        self.carve(lock.owner, lock.range);
        var new = lock;
        var i: usize = 0;
        while (i < self.held.items.len) {
            const h = self.held.items[i];
            if (h.owner.eql(new.owner) and h.mode == new.mode and h.range.touches(new.range)) {
                new.range = .{ .start = @min(h.range.start, new.range.start), .end = @max(h.range.end, new.range.end) };
                _ = self.held.swapRemove(i);
            } else i += 1;
        }
        self.held.appendAssumeCapacity(new);
    }

    fn holds(self: *const Inode, owner: Owner, range: Range, mode: Mode) bool {
        for (self.held.items) |h| {
            if (h.owner.eql(owner) and h.range.contains(range) and (h.mode == .write or h.mode == mode)) return true;
        }
        return false;
    }

    fn names(self: *const Inode, owner: Owner) bool {
        for (self.held.items) |h| if (h.owner.eql(owner)) return true;
        for (self.waiters.items) |w| if (w.owner.eql(owner)) return true;
        return false;
    }

    fn waiterIndex(self: *const Inode, member: MemberId, wait: u64) ?usize {
        for (self.waiters.items, 0..) |w, i| {
            if (w.wait == wait and std.meta.eql(w.owner.member, member)) return i;
        }
        return null;
    }

    /// Does a waiter ahead of `i` that is restarting its call want what `i`
    /// wants? Its place is kept, so `i` stays behind it.
    fn reservedAhead(self: *const Inode, i: usize) bool {
        const w = self.waiters.items[i];
        for (self.waiters.items[0..i]) |a| {
            if (a.recycle_until != null and clashes(a.owner, a.range, a.mode, w.owner, w.range, w.mode)) return true;
        }
        return false;
    }
};

const StreamKey = struct { ino: u64, lock_owner: u64, kind: Kind };

const Member = struct {
    /// The last seq of every (inode, owner) that holds, waits, or did lately.
    streams: std.AutoHashMapUnmanaged(StreamKey, u64) = .empty,
    /// The highest seq among forgotten streams.
    floor: u64 = 0,
    retired: [RETIRED_MAX]struct { key: StreamKey, seq: u64 } = undefined,
    retired_next: usize = 0,
    retired_len: usize = 0,

    fn lastSeq(self: *const Member, key: StreamKey) u64 {
        return self.streams.get(key) orelse self.floor;
    }

    /// The stream went idle: remember it for a while, forget the oldest.
    fn retire(self: *Member, key: StreamKey) void {
        const seq = self.streams.get(key) orelse return;
        const slot = &self.retired[self.retired_next];
        if (self.retired_len == RETIRED_MAX) {
            // A stream used again since has a newer seq (and a newer entry).
            if (self.streams.get(slot.key)) |last| if (last == slot.seq) {
                _ = self.streams.remove(slot.key);
                self.floor = @max(self.floor, last);
            };
        } else self.retired_len += 1;
        slot.* = .{ .key = key, .seq = seq };
        self.retired_next = (self.retired_next + 1) % RETIRED_MAX;
    }
};

pub const Table = struct {
    gpa: Allocator,
    inodes: std.AutoArrayHashMapUnmanaged(u64, Inode) = .empty,
    /// The inodes with a queue: what the expiry and the deadlock walk visit.
    waiting: std.AutoArrayHashMapUnmanaged(u64, void) = .empty,
    waiter_count: usize = 0,
    members: std.AutoHashMapUnmanaged(MemberId, *Member) = .empty,
    /// Capacity for every queued waiter is reserved when it queues, here and
    /// in its inode's `held`: releasing a lock never needs memory to grant.
    granted: std.ArrayList(Grant) = .empty,

    pub fn init(gpa: Allocator) Table {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Table) void {
        for (self.inodes.values()) |*n| {
            n.held.deinit(self.gpa);
            n.waiters.deinit(self.gpa);
        }
        self.inodes.deinit(self.gpa);
        self.waiting.deinit(self.gpa);
        var it = self.members.valueIterator();
        while (it.next()) |m| {
            m.*.streams.deinit(self.gpa);
            self.gpa.destroy(m.*);
        }
        self.members.deinit(self.gpa);
        self.granted.deinit(self.gpa);
        self.* = undefined;
    }

    /// Waits granted since `clearGrants`, in grant order.
    pub fn grants(self: *const Table) []const Grant {
        return self.granted.items;
    }

    pub fn clearGrants(self: *Table) void {
        self.granted.clearRetainingCapacity();
    }

    /// Lock or unlock. An error leaves the table as it was. An unlock that
    /// covers whole entries of an owner that holds some cannot fail.
    pub fn set(self: *Table, request: Request) Error!Outcome {
        var req = request;
        if (req.owner.kind == .flock) req.range = .whole;
        const m = try self.member(req.owner.member);
        const key: StreamKey = .{ .ino = req.ino, .lock_owner = req.owner.lock_owner, .kind = req.owner.kind };
        if (req.seq <= m.lastSeq(key)) return .stale;
        if (!m.streams.contains(key)) try m.streams.ensureUnusedCapacity(self.gpa, 1);
        const outcome = switch (req.op) {
            .unlock => try self.unlock(req),
            .try_lock => |mode| try self.lock(req, mode, null),
            .wait_lock => |w| try self.lock(req, w.mode, w),
        };
        m.streams.putAssumeCapacity(key, req.seq);
        self.settle(req.ino, req.owner);
        self.reap(req.ino);
        return outcome;
    }

    fn unlock(self: *Table, req: Request) Error!Outcome {
        const n = self.inodes.getPtr(req.ino) orelse return .granted;
        if (n.splits(req.owner, req.range)) try n.held.ensureUnusedCapacity(self.gpa, 1 + GROWTH * n.waiters.items.len);
        n.carve(req.owner, req.range);
        _ = self.sweep(req.ino, n, null);
        return .granted;
    }

    fn lock(self: *Table, req: Request, mode: Mode, wait: ?Wait) Error!Outcome {
        const gop = try self.inodes.getOrPut(self.gpa, req.ino);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        errdefer self.reap(req.ino);
        const n = gop.value_ptr;
        const owner = req.owner;

        if (wait) |call| if (n.waiterIndex(owner.member, call.wait)) |i| {
            // The restarted (or re-sent) call: it takes its own place again.
            const w = &n.waiters.items[i];
            if (!w.owner.eql(owner) or !std.meta.eql(w.range, req.range) or w.mode != mode) return error.WaitMismatch;
            w.recycle_until = null;
            const mine: Grant = .{ .owner = owner, .ino = req.ino, .wait = call.wait };
            return if (self.sweep(req.ino, n, mine)) .granted else .queued;
        };

        try n.held.ensureUnusedCapacity(self.gpa, GROWTH * (n.waiters.items.len + 1));
        if (wait != null) {
            try n.waiters.ensureUnusedCapacity(self.gpa, 1);
            try self.waiting.ensureUnusedCapacity(self.gpa, 1);
            try self.granted.ensureUnusedCapacity(self.gpa, self.waiter_count + 1);
        }

        if (owner.kind == .flock) {
            for (n.held.items) |h| if (h.owner.eql(owner) and h.mode == mode) return .granted;
            n.carve(owner, .whole);
        }
        const outcome: Outcome = if (n.conflict(owner, req.range, mode)) |by| blk: {
            const call = wait orelse break :blk .conflict;
            const detect = call.detect and owner.kind == .range;
            if (detect and self.deadlocks(owner, by.owner)) break :blk .deadlock;
            n.waiters.appendAssumeCapacity(.{ .owner = owner, .range = req.range, .mode = mode, .pid = req.pid, .wait = call.wait, .detect = detect });
            self.waiting.putAssumeCapacity(req.ino, {});
            self.waiter_count += 1;
            break :blk .queued;
        } else blk: {
            n.put(.{ .owner = owner, .range = req.range, .mode = mode, .pid = req.pid });
            break :blk .granted;
        };
        // A downgrade, or the lock a `flock` conversion dropped, may free others.
        _ = self.sweep(req.ino, n, null);
        return outcome;
    }

    /// `F_GETLK`: the lock that would refuse this one.
    pub fn blocker(self: *const Table, ino: u64, owner: Owner, range: Range, mode: Mode) ?Held {
        const n = self.inodes.getPtr(ino) orelse return null;
        return n.conflict(owner, range, mode);
    }

    /// Does `owner` hold or wait for anything on `ino`?
    pub fn names(self: *const Table, ino: u64, owner: Owner) bool {
        const n = self.inodes.getPtr(ino) orelse return false;
        return n.names(owner);
    }

    /// Does `owner` hold a write lock that touches `range`?
    pub fn holdsWrite(self: *const Table, ino: u64, owner: Owner, range: Range) bool {
        const n = self.inodes.getPtr(ino) orelse return false;
        for (n.held.items) |h| if (h.mode == .write and h.owner.eql(owner) and h.range.overlaps(range)) return true;
        return false;
    }

    /// End the wait of an interrupted call. A grant that won the race stands
    /// (decision 0005 §4.7): it may have merged with older ranges of its owner,
    /// so taking it back could drop them.
    pub fn cancel(self: *Table, ino: u64, owner: Owner, range: Range, mode: Mode, wait: u64) Cancel {
        const n = self.inodes.getPtr(ino) orelse return .cancelled;
        const i = n.waiterIndex(owner.member, wait) orelse {
            const r: Range = if (owner.kind == .flock) .whole else range;
            return if (n.holds(owner, r, mode)) .already_granted else .cancelled;
        };
        self.removeWaiter(ino, n, i);
        _ = self.sweep(ino, n, null);
        self.settle(ino, owner);
        self.reap(ino);
        return .cancelled;
    }

    /// The client is restarting the blocked call: grant it nothing until it
    /// returns, but keep its place until `until_ns`. False = not queued.
    pub fn recycle(self: *Table, ino: u64, member_id: MemberId, wait: u64, until_ns: u64) bool {
        const n = self.inodes.getPtr(ino) orelse return false;
        const i = n.waiterIndex(member_id, wait) orelse return false;
        n.waiters.items[i].recycle_until = until_ns;
        return true;
    }

    /// Drop every restarting wait whose call did not return in time.
    pub fn expire(self: *Table, now_ns: u64) void {
        // Backwards: an inode whose queue empties leaves by swap-removal.
        var at = self.waiting.count();
        while (at > 0) {
            at -= 1;
            const ino = self.waiting.keys()[at];
            const n = self.inodes.getPtr(ino).?;
            var dropped = false;
            var i: usize = 0;
            while (i < n.waiters.items.len) {
                const w = n.waiters.items[i];
                if (w.recycle_until == null or w.recycle_until.? > now_ns) {
                    i += 1;
                    continue;
                }
                self.removeWaiter(ino, n, i);
                self.settle(ino, w.owner);
                dropped = true;
            }
            if (!dropped) continue;
            _ = self.sweep(ino, n, null);
            self.reap(ino);
        }
    }

    /// Forget a member incarnation: its locks, its waits, its undelivered
    /// grants. The caller has fenced and recovered it first (decision 0005
    /// §7), and refuses its later requests by epoch.
    pub fn dropMember(self: *Table, id: MemberId) void {
        const entry = self.members.fetchRemove(id) orelse return;
        entry.value.streams.deinit(self.gpa);
        self.gpa.destroy(entry.value);
        var g: usize = 0;
        while (g < self.granted.items.len) {
            if (std.meta.eql(self.granted.items[g].owner.member, id)) _ = self.granted.orderedRemove(g) else g += 1;
        }
        var at = self.inodes.count();
        while (at > 0) {
            at -= 1;
            const ino = self.inodes.keys()[at];
            const n = &self.inodes.values()[at];
            var i: usize = 0;
            while (i < n.held.items.len) {
                if (std.meta.eql(n.held.items[i].owner.member, id)) _ = n.held.swapRemove(i) else i += 1;
            }
            i = 0;
            while (i < n.waiters.items.len) {
                if (std.meta.eql(n.waiters.items[i].owner.member, id)) self.removeWaiter(ino, n, i) else i += 1;
            }
            _ = self.sweep(ino, n, null);
            self.reap(ino);
        }
    }

    // ---- internals ----

    fn member(self: *Table, id: MemberId) error{OutOfMemory}!*Member {
        if (self.members.get(id)) |m| return m;
        const m = try self.gpa.create(Member);
        errdefer self.gpa.destroy(m);
        m.* = .{};
        try self.members.put(self.gpa, id, m);
        return m;
    }

    /// Grant every waiter nothing blocks any more, in arrival order. Repeats
    /// while it grants: a granted request can narrow what its owner held, and
    /// so free a waiter ahead of it. True = `own` was among them (it is
    /// answered directly, not through `grants()`).
    fn sweep(self: *Table, ino: u64, n: *Inode, own: ?Grant) bool {
        var own_granted = false;
        var progress = true;
        while (progress) {
            progress = false;
            var i: usize = 0;
            while (i < n.waiters.items.len) {
                const w = n.waiters.items[i];
                if (w.recycle_until != null or n.conflict(w.owner, w.range, w.mode) != null or n.reservedAhead(i)) {
                    i += 1;
                    continue;
                }
                self.removeWaiter(ino, n, i);
                n.put(.{ .owner = w.owner, .range = w.range, .mode = w.mode, .pid = w.pid });
                progress = true;
                const g: Grant = .{ .owner = w.owner, .ino = ino, .wait = w.wait };
                if (own != null and std.meta.eql(own.?, g)) own_granted = true else self.granted.appendAssumeCapacity(g);
            }
        }
        return own_granted;
    }

    fn removeWaiter(self: *Table, ino: u64, n: *Inode, i: usize) void {
        _ = n.waiters.orderedRemove(i);
        self.waiter_count -= 1;
        if (n.waiters.items.len == 0) assert(self.waiting.swapRemove(ino));
    }

    /// Retire `owner`'s stream on `ino` if it neither holds nor waits there.
    fn settle(self: *Table, ino: u64, owner: Owner) void {
        if (self.inodes.getPtr(ino)) |n| if (n.names(owner)) return;
        const m = self.members.get(owner.member) orelse return;
        m.retire(.{ .ino = ino, .lock_owner = owner.lock_owner, .kind = owner.kind });
    }

    fn reap(self: *Table, ino: u64) void {
        const n = self.inodes.getPtr(ino) orelse return;
        if (n.held.items.len != 0 or n.waiters.items.len != 0) return;
        n.held.deinit(self.gpa);
        n.waiters.deinit(self.gpa);
        _ = self.inodes.swapRemove(ino);
    }

    /// `posix_locks_deadlock`: follow who waits for whom from `holder`; a
    /// chain back to `owner` is a cycle. Only waits that ask for detection count.
    fn deadlocks(self: *const Table, owner: Owner, holder: Owner) bool {
        var at = holder;
        for (0..DEADLOCK_DEPTH) |_| {
            at = self.waitsFor(at) orelse return false;
            if (at.eql(owner)) return true;
        }
        return false;
    }

    fn waitsFor(self: *const Table, owner: Owner) ?Owner {
        for (self.waiting.keys()) |ino| {
            const n = self.inodes.getPtr(ino).?;
            for (n.waiters.items) |w| {
                if (!w.detect or !w.owner.eql(owner)) continue;
                if (n.conflict(w.owner, w.range, w.mode)) |by| return by.owner;
            }
        }
        return null;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A table with one seq counter, so a test names only what it is about.
const Rig = struct {
    t: Table,
    seq: u64 = 0,

    fn init() Rig {
        return .{ .t = .init(testing.allocator) };
    }

    fn who(kind: Kind, n: u64) Owner {
        return .{ .member = .{ .id = n, .epoch = 1 }, .lock_owner = 100 + n, .kind = kind };
    }

    fn do(self: *Rig, ino: u64, owner: Owner, start: u64, end: u64, op: Op) Error!Outcome {
        self.seq += 1;
        return self.t.set(.{ .ino = ino, .owner = owner, .range = Range.init(start, end).?, .op = op, .pid = @intCast(owner.lock_owner), .seq = self.seq });
    }

    fn expectGrants(self: *Rig, waits: []const u64) !void {
        try testing.expectEqual(waits.len, self.t.grants().len);
        for (waits, self.t.grants()) |w, g| try testing.expectEqual(w, g.wait);
        self.t.clearGrants();
    }

    /// `owner`'s ranges on `ino`, in order.
    fn expectHeld(self: *Rig, ino: u64, owner: Owner, want: []const struct { u64, u64, Mode }) !void {
        var got: std.ArrayList(Held) = .empty;
        defer got.deinit(testing.allocator);
        if (self.t.inodes.getPtr(ino)) |n| for (n.held.items) |h| {
            if (h.owner.eql(owner)) try got.append(testing.allocator, h);
        };
        std.mem.sort(Held, got.items, {}, struct {
            fn less(_: void, a: Held, b: Held) bool {
                return a.range.start < b.range.start;
            }
        }.less);
        try testing.expectEqual(want.len, got.items.len);
        for (want, got.items) |w, g| {
            try testing.expectEqual(w[0], g.range.start);
            try testing.expectEqual(w[1], g.range.end);
            try testing.expectEqual(w[2], g.mode);
        }
    }
};

fn waitFor(mode: Mode, id: u64) Op {
    return .{ .wait_lock = .{ .mode = mode, .wait = id } };
}

test "lock table: ranges split, merge, upgrade and downgrade as posix_lock_inode does" {
    var r: Rig = .init();
    defer r.t.deinit();
    const a = Rig.who(.range, 1);
    // Adjacent ranges of one mode join; a gap or another mode keeps them apart.
    _ = try r.do(1, a, 0, 9, .{ .try_lock = .read });
    _ = try r.do(1, a, 20, 29, .{ .try_lock = .read });
    try r.expectHeld(1, a, &.{ .{ 0, 9, .read }, .{ 20, 29, .read } });
    _ = try r.do(1, a, 10, 19, .{ .try_lock = .read });
    try r.expectHeld(1, a, &.{.{ 0, 29, .read }});
    // An upgrade in the middle splits; the downgrade joins again.
    _ = try r.do(1, a, 10, 19, .{ .try_lock = .write });
    try r.expectHeld(1, a, &.{ .{ 0, 9, .read }, .{ 10, 19, .write }, .{ 20, 29, .read } });
    _ = try r.do(1, a, 10, 19, .{ .try_lock = .read });
    try r.expectHeld(1, a, &.{.{ 0, 29, .read }});
    // Unlock: the middle, across an edge, then to end of file.
    _ = try r.do(1, a, 5, 6, .unlock);
    try r.expectHeld(1, a, &.{ .{ 0, 4, .read }, .{ 7, 29, .read } });
    _ = try r.do(1, a, 3, 8, .unlock);
    try r.expectHeld(1, a, &.{ .{ 0, 2, .read }, .{ 9, 29, .read } });
    _ = try r.do(1, a, 0, OFFSET_MAX, .unlock);
    try testing.expectEqual(@as(usize, 0), r.t.inodes.count());
    // The last byte the kernel can name.
    _ = try r.do(1, a, OFFSET_MAX, OFFSET_MAX, .{ .try_lock = .write });
    _ = try r.do(1, a, 0, OFFSET_MAX - 1, .{ .try_lock = .write });
    try r.expectHeld(1, a, &.{.{ 0, OFFSET_MAX, .write }});
    try testing.expectEqual(@as(?Range, null), Range.init(2, 1));
    try testing.expectEqual(@as(?Range, null), Range.init(0, OFFSET_MAX + 1));
}

test "lock table: two owners exclude each other within one process too (POSIX against OFD), flock is a space of its own, and GETLK names the first blocker" {
    var r: Rig = .init();
    defer r.t.deinit();
    const p = Rig.who(.range, 1);
    const ofd: Owner = .{ .member = p.member, .lock_owner = p.lock_owner + 1000, .kind = .range };
    try testing.expectEqual(Outcome.granted, try r.do(1, p, 50, 59, .{ .try_lock = .write }));
    try testing.expectEqual(Outcome.granted, try r.do(1, p, 10, 19, .{ .try_lock = .read }));
    try testing.expectEqual(Outcome.conflict, try r.do(1, ofd, 55, 55, .{ .try_lock = .read }));
    try testing.expectEqual(Outcome.granted, try r.do(1, ofd, 10, 19, .{ .try_lock = .read }));
    try testing.expectEqual(Outcome.granted, try r.do(1, Rig.who(.flock, 2), 0, 0, .{ .try_lock = .write }));
    try testing.expectEqual(Outcome.conflict, try r.do(1, Rig.who(.flock, 3), 0, 0, .{ .try_lock = .read }));
    const by = r.t.blocker(1, Rig.who(.range, 4), .whole, .write).?;
    try testing.expectEqual(@as(u64, 10), by.range.start);
    try testing.expectEqual(@as(?Held, null), r.t.blocker(1, p, .{ .start = 50, .end = 59 }, .write));
    try testing.expectEqual(@as(?Held, null), r.t.blocker(2, p, .whole, .write));
}

test "lock table: a flock conversion drops the old lock first, even when it then fails, and that frees a waiter" {
    var r: Rig = .init();
    defer r.t.deinit();
    const a = Rig.who(.flock, 1);
    const b = Rig.who(.flock, 2);
    const c = Rig.who(.flock, 3);
    _ = try r.do(1, a, 0, 0, .{ .try_lock = .read });
    _ = try r.do(1, b, 0, 0, .{ .try_lock = .read });
    try testing.expectEqual(Outcome.conflict, try r.do(1, a, 0, 0, .{ .try_lock = .write }));
    try r.expectHeld(1, a, &.{});
    // b alone holds. c waits for it, and b's upgrade passes the waiter.
    try testing.expectEqual(Outcome.queued, try r.do(1, c, 0, 0, waitFor(.write, 7)));
    try testing.expectEqual(Outcome.granted, try r.do(1, b, 0, 0, .{ .try_lock = .write }));
    try r.expectGrants(&.{});
    _ = try r.do(1, b, 0, 0, .unlock);
    try r.expectGrants(&.{7});
    // Two readers and a waiting writer: a's failed conversion gives up its
    // read lock, so b's unlock alone is what the writer still waits for.
    _ = try r.do(1, c, 0, 0, .unlock);
    _ = try r.do(1, a, 0, 0, .{ .try_lock = .read });
    _ = try r.do(1, b, 0, 0, .{ .try_lock = .read });
    try testing.expectEqual(Outcome.queued, try r.do(1, c, 0, 0, waitFor(.write, 8)));
    _ = try r.do(1, b, 0, 0, .unlock);
    try r.expectGrants(&.{});
    _ = try r.do(1, b, 0, 0, .{ .try_lock = .read });
    try testing.expectEqual(Outcome.conflict, try r.do(1, a, 0, 0, .{ .try_lock = .write }));
    try testing.expectEqual(Outcome.conflict, try r.do(1, a, 0, 0, .{ .try_lock = .write }));
    _ = try r.do(1, b, 0, 0, .unlock);
    try r.expectGrants(&.{8});
}

test "lock table: waiters are granted in arrival order, readers together, and a new request is judged against held locks only" {
    var r: Rig = .init();
    defer r.t.deinit();
    const a = Rig.who(.range, 1);
    _ = try r.do(1, a, 0, 9, .{ .try_lock = .write });
    try testing.expectEqual(Outcome.queued, try r.do(1, Rig.who(.range, 2), 0, 9, waitFor(.read, 2)));
    try testing.expectEqual(Outcome.queued, try r.do(1, Rig.who(.range, 3), 5, 5, waitFor(.read, 3)));
    try testing.expectEqual(Outcome.queued, try r.do(1, Rig.who(.range, 4), 0, 9, waitFor(.write, 4)));
    // The downgrade frees the readers, not the writer.
    _ = try r.do(1, a, 0, 9, .{ .try_lock = .read });
    try r.expectGrants(&.{ 2, 3 });
    // A reader passes the waiting writer, as on local Linux.
    try testing.expectEqual(Outcome.granted, try r.do(1, Rig.who(.range, 5), 0, 9, .{ .try_lock = .read }));
    _ = try r.do(1, a, 0, 9, .unlock);
    _ = try r.do(1, Rig.who(.range, 2), 0, 9, .unlock);
    _ = try r.do(1, Rig.who(.range, 3), 0, 9, .unlock);
    try r.expectGrants(&.{});
    _ = try r.do(1, Rig.who(.range, 5), 0, 9, .unlock);
    try r.expectGrants(&.{4});
}

test "lock table: a grant that narrows its owner's lock frees a waiter ahead of it in the queue" {
    var r: Rig = .init();
    defer r.t.deinit();
    const a = Rig.who(.range, 1);
    const b = Rig.who(.range, 2);
    const c = Rig.who(.range, 3);
    _ = try r.do(1, a, 0, 10, .{ .try_lock = .write });
    _ = try r.do(1, b, 15, 20, .{ .try_lock = .write });
    try testing.expectEqual(Outcome.queued, try r.do(1, c, 0, 5, waitFor(.read, 3)));
    try testing.expectEqual(Outcome.queued, try r.do(1, a, 0, 20, waitFor(.read, 1)));
    _ = try r.do(1, b, 0, OFFSET_MAX, .unlock);
    try r.expectGrants(&.{ 1, 3 });
}

test "lock table: a cancel that loses to the grant reports it and keeps the merged range; one that wins leaves nothing behind" {
    var r: Rig = .init();
    defer r.t.deinit();
    const a = Rig.who(.range, 1);
    const b = Rig.who(.range, 2);
    _ = try r.do(1, a, 5, 9, .{ .try_lock = .write });
    _ = try r.do(1, b, 0, 4, .{ .try_lock = .write });
    const want: Range = .{ .start = 5, .end = 9 };
    _ = try r.do(1, b, 5, 9, waitFor(.write, 1));
    try testing.expectEqual(Cancel.cancelled, r.t.cancel(1, b, want, .write, 1));
    _ = try r.do(1, b, 5, 9, waitFor(.write, 2));
    _ = try r.do(1, a, 5, 9, .unlock);
    try r.expectGrants(&.{2});
    try testing.expectEqual(Cancel.already_granted, r.t.cancel(1, b, want, .write, 2));
    try r.expectHeld(1, b, &.{.{ 0, 9, .write }});
    try testing.expectEqual(@as(usize, 0), r.t.waiter_count);
}

test "lock table: a restarting wait is granted nothing, keeps its place, and is dropped if the call never returns" {
    var r: Rig = .init();
    defer r.t.deinit();
    const a = Rig.who(.range, 1);
    const b = Rig.who(.range, 2);
    const c = Rig.who(.range, 3);
    _ = try r.do(1, a, 0, 9, .{ .try_lock = .write });
    _ = try r.do(1, b, 0, 9, waitFor(.write, 2));
    _ = try r.do(1, c, 0, 9, waitFor(.write, 3));
    try testing.expect(r.t.recycle(1, b.member, 2, 1000));
    try testing.expect(!r.t.recycle(1, b.member, 9, 1000));
    _ = try r.do(1, a, 0, 9, .unlock);
    try r.expectGrants(&.{});
    // Back in time: the lock is its own, answered directly.
    try testing.expectEqual(Outcome.granted, try r.do(1, b, 0, 9, waitFor(.write, 2)));
    try r.expectGrants(&.{});
    // c restarts and never returns; its place goes when its time is up.
    try testing.expect(r.t.recycle(1, c.member, 3, 2000));
    _ = try r.do(1, a, 0, 9, waitFor(.write, 1));
    _ = try r.do(1, b, 0, 9, .unlock);
    r.t.expire(1999);
    try r.expectGrants(&.{});
    r.t.expire(2000);
    try r.expectGrants(&.{1});
    try testing.expectError(error.WaitMismatch, blk: {
        _ = try r.do(1, b, 0, 9, waitFor(.write, 5));
        break :blk r.do(1, b, 0, 8, waitFor(.write, 5));
    });
}

test "lock table: an old or repeated seq does nothing, also after its stream was forgotten" {
    var r: Rig = .init();
    defer r.t.deinit();
    const a = Rig.who(.range, 1);
    const late: Request = .{ .ino = 1, .owner = a, .op = .{ .try_lock = .write }, .seq = 1 };
    try testing.expectEqual(Outcome.granted, try r.t.set(late));
    try testing.expectEqual(Outcome.stale, try r.t.set(late));
    r.seq = 1;
    _ = try r.do(1, a, 0, OFFSET_MAX, .unlock);
    try testing.expectEqual(Outcome.stale, try r.t.set(late));
    // Enough other files to push the stream out: the floor refuses for it.
    for (0..2 * RETIRED_MAX) |i| {
        _ = try r.do(1000 + i, a, 0, 0, .{ .try_lock = .write });
        _ = try r.do(1000 + i, a, 0, 0, .unlock);
    }
    const m = r.t.members.get(a.member).?;
    try testing.expect(!m.streams.contains(.{ .ino = 1, .lock_owner = a.lock_owner, .kind = .range }));
    try testing.expectEqual(@as(u32, RETIRED_MAX), m.streams.count());
    try testing.expectEqual(Outcome.stale, try r.t.set(late));
    try testing.expectEqual(@as(usize, 0), r.t.inodes.count());
}

test "lock table: a cycle of F_SETLKW waits is EDEADLK up to the kernel's depth; OFD waits are exempt" {
    for ([_]bool{ true, false }) |detect| {
        for ([_]u64{ 2, DEADLOCK_DEPTH + 1, DEADLOCK_DEPTH + 2 }) |len| {
            var r: Rig = .init();
            defer r.t.deinit();
            // Owner i holds file i and waits for file i + 1; the last closes the ring.
            for (0..len) |i| _ = try r.do(i, Rig.who(.range, i), 0, 0, .{ .try_lock = .write });
            for (0..len - 1) |i| try testing.expectEqual(Outcome.queued, try r.do(i + 1, Rig.who(.range, i), 0, 0, .{ .wait_lock = .{ .mode = .write, .wait = i, .detect = detect } }));
            const found = detect and len <= DEADLOCK_DEPTH + 1;
            const last = try r.do(0, Rig.who(.range, len - 1), 0, 0, .{ .wait_lock = .{ .mode = .write, .wait = len - 1, .detect = detect } });
            try testing.expectEqual(if (found) Outcome.deadlock else Outcome.queued, last);
        }
    }
}

test "lock table: a dead member's locks, waits and undelivered grants go; its other incarnation and the others stay" {
    var r: Rig = .init();
    defer r.t.deinit();
    const old = Rig.who(.range, 1);
    var new = old;
    new.member.epoch = 2;
    const b = Rig.who(.range, 2);
    for (0..5) |ino| _ = try r.do(ino, old, 0, 9, .{ .try_lock = .write });
    _ = try r.do(4, new, 20, 29, .{ .try_lock = .write });
    try testing.expectEqual(Outcome.queued, try r.do(3, b, 0, 9, waitFor(.write, 3)));
    const c = Rig.who(.range, 3);
    _ = try r.do(9, c, 0, 9, .{ .try_lock = .write });
    try testing.expectEqual(Outcome.queued, try r.do(9, old, 0, 9, waitFor(.write, 9)));
    _ = try r.do(9, c, 0, 9, .unlock);
    try testing.expectEqual(@as(usize, 1), r.t.grants().len);
    r.t.dropMember(old.member);
    try r.expectGrants(&.{3});
    try testing.expectEqual(@as(usize, 2), r.t.inodes.count());
    try r.expectHeld(4, new, &.{.{ 20, 29, .write }});
}

test "lock table: a failed allocation changes nothing, and a release never needs one" {
    const Scenario = struct {
        fn run(gpa: Allocator) !void {
            var t: Table = .init(gpa);
            defer t.deinit();
            const a = Rig.who(.range, 1);
            const b = Rig.who(.range, 2);
            _ = try t.set(.{ .ino = 1, .owner = a, .op = .{ .try_lock = .write }, .seq = 1 });
            _ = try t.set(.{ .ino = 1, .owner = b, .range = .{ .start = 3, .end = 4 }, .op = waitFor(.write, 1), .seq = 1 });
            _ = try t.set(.{ .ino = 1, .owner = a, .range = .{ .start = 3, .end = 4 }, .op = .unlock, .seq = 2 });
            _ = try t.set(.{ .ino = 1, .owner = a, .op = .unlock, .seq = 3 });
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Scenario.run, .{});

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var t: Table = .init(failing.allocator());
    defer t.deinit();
    const a = Rig.who(.range, 1);
    _ = try t.set(.{ .ino = 1, .owner = a, .op = .{ .try_lock = .write }, .seq = 1 });
    // Forty disjoint waits: the one release grants them all.
    for (0..40) |i| {
        const w: Range = .{ .start = 10 * i, .end = 10 * i + 1 };
        try testing.expectEqual(Outcome.queued, try t.set(.{ .ino = 1, .owner = Rig.who(.range, 2 + i % 3), .range = w, .op = waitFor(.write, i), .seq = 1 + i }));
    }
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, t.set(.{ .ino = 2, .owner = a, .op = .{ .try_lock = .write }, .seq = 2 }));
    try testing.expectEqual(@as(usize, 1), t.inodes.count());
    try testing.expectEqual(Outcome.granted, try t.set(.{ .ino = 1, .owner = a, .op = .unlock, .seq = 2 }));
    try testing.expectEqual(@as(usize, 40), t.grants().len);
    t.dropMember(Rig.who(.range, 2).member);
}

test "lock table: random operations agree with a byte map, no two owners clash, ranges stay canonical, and no waiter is stranded" {
    const OWNERS = 4;
    const BYTES = 12;
    var prng = std.Random.DefaultPrng.init(0x5eed_10c4);
    const rand = prng.random();
    for (0..60) |_| {
        var r: Rig = .init();
        defer r.t.deinit();
        var map: [OWNERS][BYTES]?Mode = @splat(@splat(null));
        var pending: std.AutoHashMapUnmanaged(u64, struct { o: usize, range: Range, mode: Mode }) = .empty;
        defer pending.deinit(testing.allocator);
        for (0..200) |step| {
            const o = rand.uintLessThan(usize, OWNERS);
            const owner = Rig.who(.range, o);
            const x = rand.uintLessThan(u64, BYTES);
            const y = rand.uintLessThan(u64, BYTES);
            const range: Range = .{ .start = @min(x, y), .end = @max(x, y) };
            const mode: Mode = if (rand.boolean()) .read else .write;
            const op: Op = switch (rand.uintLessThan(u8, 5)) {
                0, 1 => .unlock,
                2, 3 => .{ .try_lock = mode },
                else => waitFor(mode, step),
            };
            var free = true;
            for (&map, 0..) |*row, other| if (other != o) for (row[range.start .. range.end + 1]) |held| if (held) |h| {
                if (h == .write or mode == .write) free = false;
            };
            const got = try r.do(1, owner, range.start, range.end, op);
            switch (op) {
                .unlock => {
                    try testing.expectEqual(Outcome.granted, got);
                    @memset(map[o][range.start .. range.end + 1], null);
                },
                .try_lock => try testing.expectEqual(if (free) Outcome.granted else Outcome.conflict, got),
                .wait_lock => if (free) {
                    try testing.expectEqual(Outcome.granted, got);
                } else if (got == .queued) {
                    try pending.put(testing.allocator, step, .{ .o = o, .range = range, .mode = mode });
                } else try testing.expectEqual(Outcome.deadlock, got),
            }
            if (op != .unlock and got == .granted) @memset(map[o][range.start .. range.end + 1], mode);
            for (r.t.grants()) |g| {
                const p = pending.fetchRemove(g.wait).?.value;
                @memset(map[p.o][p.range.start .. p.range.end + 1], p.mode);
            }
            r.t.clearGrants();

            // The table says what the byte map says, in the fewest entries.
            var entries: usize = 0;
            for (&map, 0..) |*row, i| {
                var prev: ?Mode = null;
                for (row, 0..) |held, b| {
                    const at: Range = .{ .start = b, .end = b };
                    if (held != null and held != prev) entries += 1;
                    prev = held;
                    for (&map, 0..) |*other, j| if (i != j and held != null and other[b] != null) {
                        try testing.expect(held.? == .read and other[b].? == .read);
                    };
                    const n = r.t.inodes.getPtr(1);
                    var in_table: ?Mode = null;
                    if (n) |node| for (node.held.items) |h| {
                        if (h.owner.lock_owner == 100 + i and h.range.contains(at)) in_table = h.mode;
                    };
                    try testing.expectEqual(held, in_table);
                }
            }
            if (r.t.inodes.getPtr(1)) |n| {
                try testing.expectEqual(entries, n.held.items.len);
                try testing.expectEqual(pending.count(), n.waiters.items.len);
                for (n.waiters.items) |w| try testing.expect(n.conflict(w.owner, w.range, w.mode) != null);
            } else try testing.expectEqual(@as(usize, 0), entries + pending.count());
        }
    }
}
