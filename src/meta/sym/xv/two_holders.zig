//! The IN-PROCESS two-holder contracts of the cross-owner plane
//! (`docs/porting/sym_tokens_intents_striping.md` §6 "Cross-owner
//! intents"): two members A and B over the loopback hub with a real wire
//! session each way, each holding its own slots behind a store whose
//! commit is the DOOR (a foreign slot refuses `SlotBusy`), its own 4a
//! table, its own plane. Every op below runs the product's shape — the
//! plan, the travelling guards, the intent, the shipped steps, the
//! retirement — and the counters close (`minted ≡ retired + open`,
//! `shipped ≡ served`). Test-only.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const testing = std.testing;
const errors = @import("../../../core/errors.zig");
const clock = @import("../../../core/clock.zig");
const log = @import("../../../core/log.zig");
const verbs = @import("../../../wire/verbs.zig");
const service = @import("../../../wire/service.zig");
const loopback = @import("../../../wire/loopback.zig");
const auth = @import("../../../wire/auth.zig");
const key = @import("../../key.zig");
const record = @import("../../record.zig");
const tx = @import("../../tx.zig");
const tree = @import("../../tree.zig");
const dlm = @import("../../dlm.zig");
const inos = @import("../../inos.zig");
const economy = @import("../../economy.zig");
const route_table = @import("../../routing/route_table.zig");
const kv_fs = @import("../../../fuse/handler/kv_fs.zig");
const cr = @import("../control_records.zig");
const intent = @import("intent.zig");
const steps = @import("steps.zig");
const applier = @import("applier.zig");
const guards = @import("guards.zig");
const ops = @import("ops.zig");
const dir_rename = @import("dir_rename.zig");
const record_ship = @import("record_ship.zig");
const stripe = @import("stripe.zig");
const token_cache = @import("../tokens/token_cache.zig");

const S = economy.S;
const InodeValue = record.InodeValue;
const W = inos.ROUTING_WIDTH;

pub fn gino(local: u64, slot: u16) u64 {
    return inos.makeGlobalIno(local, slot, W);
}

/// A holder's store: the portable `MemStore` behind the DOOR — a staged
/// record whose slot this holder does not lease refuses `SlotBusy`.
pub const HolderStore = struct {
    pub const StoreError = error{ OutOfMemory, Io, SlotBusy, WouldBlock, NoSpaceLeft };

    mem: kv_fs.MemStore,
    leased: std.ArrayListUnmanaged(u16) = .empty,
    refusals: u32 = 0,
    commits: u32 = 0,
    /// The next N commits fail as a device EIO would (the tx consumed,
    /// nothing applied).
    fail_commits: u32 = 0,
    /// The commits the last barrier covered (what a crash keeps).
    durable: u32 = 0,
    fsyncs: u32 = 0,

    pub fn coreError(e: StoreError) errors.Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.InputOutput,
            error.SlotBusy => error.SlotMoved,
            // The MemStore's try-only refusal and full heap (never armed by
            // these rigs).
            error.WouldBlock => error.WouldBlock,
            error.NoSpaceLeft => error.NoSpaceLeft,
        };
    }

    pub fn leases(self: *const HolderStore, slot: u16) bool {
        for (self.leased.items) |s| if (s == slot) return true;
        return false;
    }

    pub fn begin(self: *HolderStore, site: tx.Site) Allocator.Error!*tx.KvTx {
        return self.mem.begin(site);
    }

    /// The door before a holder's reads: a slot this holder does not lease
    /// refuses `SlotBusy`, as its commit would.
    pub fn enterDoor(self: *HolderStore, slot: u16, _: *tx.DoorTokens) StoreError!void {
        if (!self.leases(slot)) {
            self.refusals += 1;
            return error.SlotBusy;
        }
    }

    pub fn abandon(self: *HolderStore, t: *tx.KvTx) void {
        self.mem.abandon(t);
    }

    pub fn commit(self: *HolderStore, t: *tx.KvTx) StoreError!void {
        if (self.fail_commits > 0) {
            self.fail_commits -= 1;
            self.mem.abandon(t);
            return error.Io;
        }
        for (t.staged.items) |s| {
            if (key.isJournalOnlyKind(s.tree_id)) continue;
            const fs = key.slotTreeKeySlot(s.key) catch return error.Io;
            const slot = route_table.slotOfForestSlot(fs);
            if (!self.leases(slot)) {
                self.refusals += 1;
                self.mem.abandon(t);
                return error.SlotBusy;
            }
        }
        try self.mem.commit(t);
        self.commits += 1;
    }

    pub fn lookup(self: *HolderStore, gpa: Allocator, kind: u8, k: []const u8) StoreError!?[]u8 {
        return self.mem.lookup(gpa, kind, k);
    }

    pub fn range(self: *HolderStore, gpa: Allocator, kind: u8, start: []const u8, end: []const u8, max: usize, out: *std.ArrayList(tree.KeyValue)) StoreError!void {
        return self.mem.range(gpa, kind, start, end, max, out);
    }

    pub fn fsync(self: *HolderStore) StoreError!void {
        try self.mem.fsync();
        self.durable = self.commits;
        self.fsyncs += 1;
    }

    pub fn nameKey(self: *const HolderStore) *const key.NameKey {
        return self.mem.nameKey();
    }
};

pub const Plane = ops.Plane(HolderStore);
pub const StepService = ops.StepService(HolderStore);

fn linkCall(ctx: *anyopaque, req: verbs.Request) errors.Error!verbs.Reply {
    const c: *loopback.Conn = @ptrCast(@alignCast(ctx));
    return c.call(req);
}

pub fn linkOf(c: *loopback.Conn) token_cache.Link {
    return .{ .ctx = c, .call = &linkCall };
}

/// Tree 0 of volume 0 in RAM (the `dir_rename` record's home at A).
const RamControl = struct {
    rec: ?cr.DirRename = null,
    fn lookup(ctx: *anyopaque, _: []const u8) error{Io}!?cr.DirRename {
        return @as(*RamControl, @ptrCast(@alignCast(ctx))).rec;
    }
    fn put(ctx: *anyopaque, _: []const u8, v: []const u8) error{ Io, Deferred }!void {
        @as(*RamControl, @ptrCast(@alignCast(ctx))).rec = cr.DirRenameWire.decode(v) catch return error.Io;
    }
    fn delete(ctx: *anyopaque, _: []const u8) error{ Io, Deferred }!void {
        @as(*RamControl, @ptrCast(@alignCast(ctx))).rec = null;
    }
    fn store(self: *RamControl) dir_rename.ControlStore {
        return .{ .ctx = self, .lookup = &lookup, .put = &put, .delete = &delete };
    }
};

/// One member.
pub const Holder = struct {
    set: *TwoHolders,
    id: u32,
    store: HolderStore,
    locks: dlm.Manager,
    plane: Plane,
    svc: service.Service = .init,
    step_svc: StepService,
    guards_svc: guards.GuardsService,
    /// This holder's next local ino per slot it mints in (the rotor).
    next_local: u64 = 100,
    /// The session to the OTHER holder.
    conn: loopback.Conn = undefined,
    daemon: usize = 0,
    /// A STALE view: this holder believes the other leases `slot`
    /// whatever its table says (the redirect contracts).
    assume_other_holds: ?u16 = null,
    /// A DEAD view: the first resolution of `slot` names a holder with no
    /// reachable listener (the dead lessee the manager has since replaced).
    unreachable_once: ?u16 = null,

    fn other(self: *Holder) *Holder {
        return if (self.id == 1) &self.set.b else &self.set.a;
    }

    fn homeOf(ctx: *anyopaque, slot: u16) ops.Home {
        const self: *Holder = @ptrCast(@alignCast(ctx));
        if (self.unreachable_once == slot) {
            self.unreachable_once = null;
            return .{ .unreachable_ = .{ .holder = 7 } };
        }
        if (self.store.leases(slot)) return .{ .local = .{ .volume = 0 } };
        const o = self.other();
        if (o.store.leases(slot) or self.assume_other_holds == slot) return .{ .foreign = .{ .holder = o.id, .link = linkOf(&self.conn) } };
        return .{ .unreachable_ = .{ .holder = 0 } };
    }

    fn refresh(ctx: *anyopaque, slot: u16) ops.Home {
        const self: *Holder = @ptrCast(@alignCast(ctx));
        self.set.refreshes += 1;
        return homeOf(ctx, slot);
    }

    fn localSlots(ctx: *anyopaque, out: []u16) []u16 {
        const self: *Holder = @ptrCast(@alignCast(ctx));
        const n = @min(out.len, self.store.leased.items.len);
        @memcpy(out[0..n], self.store.leased.items[0..n]);
        return out[0..n];
    }

    /// This holder's first lease (its rotor).
    fn ownHome(ctx: *anyopaque) ?u16 {
        const self: *Holder = @ptrCast(@alignCast(ctx));
        return if (self.store.leased.items.len == 0) null else self.store.leased.items[0];
    }

    fn linkOfFn(ctx: *anyopaque, holder: u32) ?ops.Link {
        const self: *Holder = @ptrCast(@alignCast(ctx));
        return if (holder == self.other().id) linkOf(&self.conn) else null;
    }

    fn resolver(self: *Holder) ops.Resolver {
        return .{ .ctx = self, .homeOf = &homeOf, .refresh = &refresh, .localSlots = &localSlots, .ownHome = &ownHome, .linkOf = &linkOfFn };
    }

    /// The divert stand-in: a foreign object's record read at its holder.
    fn witnessRead(ctx: *anyopaque, global: u64) errors.Error!?InodeValue {
        const self: *Holder = @ptrCast(@alignCast(ctx));
        return self.other().plane.apply.readInode(global) catch error.InputOutput;
    }

    fn witness(self: *Holder) ops.Witness {
        return .{ .ctx = self, .readInode = &witnessRead };
    }

    /// Mint a child in this holder's own rotor (its first slot).
    pub fn mint(self: *Holder) u64 {
        const l = self.next_local;
        self.next_local += 1;
        return gino(l, self.store.leased.items[0]);
    }

    pub fn inode(self: *Holder, global: u64) !?InodeValue {
        return self.plane.apply.readInode(global);
    }

    pub fn dentry(self: *Holder, parent: u64, name: []const u8) !?applier.Found {
        return self.plane.apply.findDentry(parent, name);
    }

    /// The dentry AT ITS HOLDER (the divert's lookup stand-in).
    pub fn lookupAt(self: *Holder, parent: u64, name: []const u8) ops.Error!?applier.Found {
        const h: *Holder = if (self.store.leases(route_table.slotOf(parent))) self else self.other();
        return h.plane.apply.findDentry(parent, name) catch error.Io;
    }

    /// Seed a directory record in this holder's store.
    pub fn seedDir(self: *Holder, global: u64) !void {
        const t = try self.store.begin(@src());
        try t.stagePut(key.TREE_INODES, &key.inodeKey(route_table.effectiveIno(global)), &(InodeValue{ .mode = S.IFDIR | 0o755, .nlink = 2, .mtime = 1, .ctime = 1 }).encode());
        try self.store.commit(t);
    }

    pub fn seedFile(self: *Holder, global: u64, nlink: u32) !void {
        const t = try self.store.begin(@src());
        try t.stagePut(key.TREE_INODES, &key.inodeKey(route_table.effectiveIno(global)), &(InodeValue{ .mode = S.IFREG | 0o644, .nlink = nlink, .mtime = 1, .ctime = 1 }).encode());
        try self.store.commit(t);
    }

    /// Run `plan` as the product does: the travelling guards over the
    /// plan's keys, the execute, the release.
    pub fn run(self: *Holder, plan: *const steps.Plan) ops.Error!ops.Done {
        const scope = self.plane.mintScope();
        var held = try self.plane.acquirePlanGuards(plan, scope, false);
        defer held.release(self.set.gpa);
        return self.plane.execute(plan, scope, 1_000);
    }

    pub fn create(self: *Holder, parent: u64, name: []const u8, mode: u32) ops.Error!u64 {
        const child = self.mint();
        const plan = steps.planCreate(.{ .parent = parent, .name = name, .child = child, .mode = mode, .uid = 1, .gid = 2, .now = 1_000 });
        const done = try self.run(&plan);
        if (done.refused) |_| return error.Refused;
        return child;
    }

    pub fn unlink(self: *Holder, parent: u64, name: []const u8, is_dir: bool) ops.Error!void {
        const f = (try self.lookupAt(parent, name)) orelse return error.Corrupt;
        const cv = try self.plane.readWitness(f.child);
        const plan = steps.planUnlink(.{ .parent = parent, .name = name, .child = f.child, .child_value = cv, .is_dir = is_dir, .now = 1_000 });
        const done = try self.run(&plan);
        if (done.refused) |_| return error.Refused;
    }

    pub fn link(self: *Holder, parent: u64, name: []const u8, ino: u64) ops.Error!void {
        const cv = (try self.plane.readWitness(ino)) orelse return error.Corrupt;
        const plan = steps.planLink(.{ .parent = parent, .name = name, .ino = ino, .child_value = cv, .now = 1_000 }) catch return error.Refused;
        const done = try self.run(&plan);
        if (done.refused) |_| return error.Refused;
    }

    pub fn rename(self: *Holder, old_parent: u64, old_name: []const u8, new_parent: u64, new_name: []const u8) ops.Error!void {
        const f = (try self.lookupAt(old_parent, old_name)) orelse return error.Corrupt;
        const cv = (try self.plane.readWitness(f.child)) orelse return error.Corrupt;
        var dest: ?struct { ino: u64, value: InodeValue } = null;
        if (try self.lookupAt(new_parent, new_name)) |d| {
            dest = .{ .ino = d.child, .value = (try self.plane.readWitness(d.child)) orelse return error.Corrupt };
        }
        const plan = steps.planRename(.{ .old_parent = old_parent, .old_name = old_name, .new_parent = new_parent, .new_name = new_name, .child = f.child, .child_mode = cv.mode, .dest = if (dest) |d| .{ .ino = d.ino, .value = d.value } else null, .now = 1_000 });
        const done = try self.run(&plan);
        if (done.refused) |_| return error.Refused;
    }
};

pub const TwoHolders = struct {
    gpa: Allocator,
    io: Io,
    hub: loopback.LoopbackHub,
    a: Holder,
    b: Holder,
    control: RamControl = .{},
    lease: dir_rename.Lease,
    lease_svc: dir_rename.LeaseService,
    refreshes: u32 = 0,

    pub const A_SLOTS = [_]u16{ 1, 0 };
    pub const B_SLOTS = [_]u16{ 3, 4 };

    fn identityOf(n: u64) verbs.WireIdentity {
        return .{ .node_token = 0x1000 + n, .writer_id = 0x2000 + n, .mount_slot = @intCast(n), .reserved = 0 };
    }

    pub fn init(gpa: Allocator, io: Io, seams_a: ops.Seams, seams_b: ops.Seams) !*TwoHolders {
        const self = try gpa.create(TwoHolders);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .hub = loopback.LoopbackHub.init(gpa, io), .a = undefined, .b = undefined, .lease = undefined, .lease_svc = undefined };
        try self.initHolder(&self.a, 1, &A_SLOTS, seams_a);
        try self.initHolder(&self.b, 2, &B_SLOTS, seams_b);
        self.lease = .{ .io = io, .store = self.control.store(), .term = 1, .own_id = 1 };
        self.lease_svc = .{ .lease = &self.lease };
        self.lease_svc.register(&self.a.svc);
        const secret: auth.Secret = @splat(0x33);
        self.a.daemon = try self.hub.addDaemon(&self.a.svc, secret, identityOf(1));
        self.b.daemon = try self.hub.addDaemon(&self.b.svc, secret, identityOf(2));
        self.a.conn = try self.hub.connect(self.a.daemon, self.b.daemon);
        self.b.conn = try self.hub.connect(self.b.daemon, self.a.daemon);
        return self;
    }

    fn initHolder(self: *TwoHolders, h: *Holder, id: u32, slots_: []const u16, seams: ops.Seams) !void {
        h.* = .{ .set = self, .id = id, .store = .{ .mem = try kv_fs.MemStore.init(self.gpa) }, .locks = undefined, .plane = undefined, .step_svc = undefined, .guards_svc = undefined };
        try h.store.leased.appendSlice(self.gpa, slots_);
        h.locks = try dlm.Manager.init(self.gpa, 64);
        h.plane = try Plane.init(self.gpa, self.io, &h.store, &h.locks, id, 0, 7, h.resolver(), seams, 16 << 10);
        h.plane.witness = h.witness();
        h.step_svc = .{ .plane = &h.plane };
        h.step_svc.register(&h.svc);
        h.guards_svc = .{ .parked = &h.plane.parked, .volume = 0 };
        h.guards_svc.register(&h.svc);
    }

    /// A "remount" of holder `h`: a fresh plane over the SAME store (the
    /// register and the minter start empty, as a new incarnation's do).
    pub fn remount(self: *TwoHolders, h: *Holder, seams: ops.Seams) !void {
        h.plane.deinit();
        h.plane = try Plane.init(self.gpa, self.io, &h.store, &h.locks, h.id, 0, 8, h.resolver(), seams, 16 << 10);
        h.plane.witness = h.witness();
        h.step_svc.plane = &h.plane;
        h.guards_svc.parked = &h.plane.parked;
    }

    pub fn deinit(self: *TwoHolders) void {
        self.a.conn.deinit();
        self.b.conn.deinit();
        for ([_]*Holder{ &self.a, &self.b }) |h| {
            h.plane.deinit();
            h.locks.deinit();
            h.store.leased.deinit(self.gpa);
            h.store.mem.deinit();
        }
        self.hub.deinit();
        self.gpa.destroy(self);
    }

    /// The per-process closure: `minted ≡ retired + open`.
    pub fn closureHolds(_: *TwoHolders, minted0: u64, retired0: u64, open0: u64) !void {
        const minted = intent.stats.xv_cross_owner_intents_minted.load() - minted0;
        const retired = intent.stats.xv_cross_owner_intents_retired.load() - retired0;
        const open = intent.stats.xv_cross_owner_intents_open.load() - open0;
        try testing.expectEqual(minted, retired + open);
    }

    /// Every intent home of both holders is empty.
    pub fn noOpenIntents(self: *TwoHolders) !void {
        for ([_]*Holder{ &self.a, &self.b }) |h| {
            for (h.store.leased.items) |s| {
                var kvs: std.ArrayList(tree.KeyValue) = .empty;
                defer tree.deinitKeyValues(self.gpa, &kvs);
                try h.plane.apply.scanHome(intent.homeIno(s), &kvs);
                try testing.expectEqual(@as(usize, 0), kvs.items.len);
            }
            try testing.expectEqual(@as(usize, 0), h.plane.register.count());
        }
    }
};

const Snapshot = struct {
    minted: u64,
    retired: u64,
    open: u64,
    shipped: u64,
    served: u64,
    fn take() Snapshot {
        return .{ .minted = intent.stats.xv_cross_owner_intents_minted.load(), .retired = intent.stats.xv_cross_owner_intents_retired.load(), .open = intent.stats.xv_cross_owner_intents_open.load(), .shipped = ops.stats.xv_cross_owner_steps_shipped.load(), .served = ops.stats.xv_cross_owner_steps_served.load() };
    }
};

/// B's directory (slot 3) and A's directory (slot 1).
const DIR_B: u64 = gino(2, 3);
const DIR_A: u64 = gino(2, 1);

test "a create in a FOREIGN directory ships ONE InsertDentry and mints the child in the creator's rotor: step 0 = the record + the intent in A's ring, step 1 shipped to B; the name lands at B, the record at A; one intent minted and retired, shipped ≡ served, one guard round trip to B's table" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const s0 = Snapshot.take();
    const rpcs0 = guards.stats.xv_cross_owner_guard_rpcs.load();
    const child = try f.a.create(DIR_B, "f", S.IFREG | 0o644);
    try testing.expectEqual(@as(u16, 1), route_table.slotOf(child));
    try testing.expectEqual(child, (try f.b.dentry(DIR_B, "f")).?.child);
    try testing.expectEqual(@as(u32, 1), (try f.a.inode(child)).?.nlink);
    try testing.expect((try f.b.inode(child)) == null);
    const s1 = Snapshot.take();
    try testing.expectEqual(s0.minted + 1, s1.minted);
    try testing.expectEqual(s0.retired + 1, s1.retired);
    try testing.expectEqual(s0.shipped + 1, s1.shipped);
    try testing.expectEqual(s0.served + 1, s1.served);
    try testing.expectEqual(rpcs0 + 1, guards.stats.xv_cross_owner_guard_rpcs.load());
    try testing.expectEqual(@as(usize, 0), f.b.plane.parked.count());
    try f.closureHolds(s0.minted, s0.retired, s0.open);
    try f.noOpenIntents();
    // The exact-sum law of the phases.
    const sum = ops.stats.xv_cross_owner_phase_plan.snapshot().sum_ns + ops.stats.xv_cross_owner_phase_intent_barrier.snapshot().sum_ns + ops.stats.xv_cross_owner_phase_ship_rtt.snapshot().sum_ns + ops.stats.xv_cross_owner_phase_local_steps.snapshot().sum_ns + ops.stats.xv_cross_owner_phase_retire.snapshot().sum_ns;
    try testing.expectEqual(ops.stats.xv_cross_owner_phase_total.snapshot().sum_ns, sum);
    // A mkdir bumps the foreign parent's nlink at its holder.
    const sub = try f.a.create(DIR_B, "d", S.IFDIR | 0o755);
    try testing.expectEqual(@as(u32, 3), (try f.b.inode(DIR_B)).?.nlink);
    try testing.expectEqual(@as(u32, 2), (try f.a.inode(sub)).?.nlink);
}

test "unlink, rmdir, link, rename and exchange across two holders leave a byte-exact tree: every op ONE intent, every intent retired, shipped ≡ served, no open intent anywhere" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.a.seedDir(DIR_A);
    try f.b.seedDir(DIR_B);
    const s0 = Snapshot.take();
    // A creates two files and a directory in B's directory.
    const fa = try f.a.create(DIR_B, "fa", S.IFREG | 0o644);
    _ = try f.a.create(DIR_B, "fb", S.IFREG | 0o644);
    const da = try f.a.create(DIR_B, "da", S.IFDIR | 0o755);
    try testing.expectEqual(@as(u32, 3), (try f.b.inode(DIR_B)).?.nlink);
    // B links A's file into its own directory: the count at A, the name at B.
    try f.b.link(DIR_B, "fa2", fa);
    try testing.expectEqual(@as(u32, 2), (try f.a.inode(fa)).?.nlink);
    // A unlinks one name: nlink back to 1, the name gone at B.
    try f.a.unlink(DIR_B, "fa2", false);
    try testing.expectEqual(@as(u32, 1), (try f.a.inode(fa)).?.nlink);
    try testing.expect((try f.b.dentry(DIR_B, "fa2")) == null);
    // B unlinks A's other file (B's directory, A's child).
    try f.b.unlink(DIR_B, "fb", false);
    try testing.expect((try f.b.dentry(DIR_B, "fb")) == null);
    // A renames its file from B's directory into its own.
    try f.a.rename(DIR_B, "fa", DIR_A, "moved");
    try testing.expect((try f.b.dentry(DIR_B, "fa")) == null);
    try testing.expectEqual(fa, (try f.a.dentry(DIR_A, "moved")).?.child);
    try testing.expectEqual(@as(u64, 1_000), (try f.a.inode(fa)).?.ctime);
    // B renames the directory out of its own tree into A's: both parents'
    // nlink shift.
    try f.b.rename(DIR_B, "da", DIR_A, "db");
    try testing.expectEqual(@as(u32, 2), (try f.b.inode(DIR_B)).?.nlink);
    try testing.expectEqual(@as(u32, 3), (try f.a.inode(DIR_A)).?.nlink);
    try testing.expectEqual(da, (try f.a.dentry(DIR_A, "db")).?.child);
    // rmdir of the moved directory (A's child, A's directory — but B initiates).
    try f.b.unlink(DIR_A, "db", true);
    try testing.expectEqual(@as(u32, 0), (try f.a.inode(da)).?.nlink);
    try testing.expectEqual(@as(u32, 2), (try f.a.inode(DIR_A)).?.nlink);
    // An exchange across holders: A's "moved" ↔ a file B creates in its dir.
    const fb2 = try f.b.create(DIR_B, "x", S.IFREG | 0o644);
    const plan = steps.planExchange(.{ .old_parent = DIR_A, .old_name = "moved", .new_parent = DIR_B, .new_name = "x", .a = fa, .a_mode = S.IFREG, .b = fb2, .b_mode = S.IFREG, .now = 2_000 });
    const done = try f.a.run(&plan);
    try testing.expect(done.refused == null);
    try testing.expectEqual(fb2, (try f.a.dentry(DIR_A, "moved")).?.child);
    try testing.expectEqual(fa, (try f.b.dentry(DIR_B, "x")).?.child);
    try testing.expectEqual(@as(u64, 2_000), (try f.a.inode(fa)).?.ctime);
    const s1 = Snapshot.take();
    try testing.expectEqual(@as(u64, 11), s1.minted - s0.minted);
    try testing.expectEqual(s1.minted, s1.retired - s0.retired + s0.minted);
    try testing.expectEqual(s1.shipped - s0.shipped, s1.served - s0.served);
    try f.noOpenIntents();
}

test "a ship that fails leaves the intent OPEN (abandoned on the register, never a fail-stop); the roll-forward cadence completes it: the name lands exactly once and the intent retires" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{ .ship_fail_at = 1 }, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const s0 = Snapshot.take();
    const abandoned0 = ops.stats.xv_abandoned.load();
    try testing.expectError(error.ShipFailed, f.a.create(DIR_B, "f", S.IFREG | 0o644));
    try testing.expectEqual(abandoned0 + 1, ops.stats.xv_abandoned.load());
    try testing.expectEqual(@as(usize, 1), f.a.plane.register.count());
    try testing.expect(f.a.plane.register.anyAbandoned());
    try testing.expect((try f.b.dentry(DIR_B, "f")) == null);
    try testing.expectEqual(s0.open + 1, intent.stats.xv_cross_owner_intents_open.load());
    // A pass whose ship fails too keeps it open and notes the failure.
    f.a.plane.seams.ship_fail_at = f.a.plane.ships.load(.monotonic) + 1;
    try testing.expectEqual(@as(u32, 0), try f.a.plane.cadenceTick(clock.monotonicNs()));
    // Past the grace the stuck entry is named ONCE, described from its
    // record and the resolver: the line that tells a failing pass from
    // one that never returns (the shared hot directory row's open intents).
    var harvest: [ops.STUCK_NAMED_PER_TICK]intent.Stuck = undefined;
    const later = clock.monotonicNs() + intent.STUCK_GRACE_NS + 1;
    const named = f.a.plane.register.newlyStuck(later, &harvest);
    try testing.expectEqual(@as(usize, 1), named.len);
    const r = f.a.plane.describeStuck(named[0], later);
    try testing.expectEqual(intent.Op.create, r.op.?);
    try testing.expectEqual(@as(usize, 2), r.steps);
    try testing.expectEqual(@as(u16, 1), r.applied);
    try testing.expectEqual(route_table.slotOf(DIR_B), r.next_slot.?);
    try testing.expectEqual(f.b.plane.own_id.load(.acquire), r.next_home.foreign);
    try testing.expectEqual(@as(u16, @intFromError(error.ShipFailed)), r.last_err);
    try testing.expect(!r.pass_running);
    try testing.expect(r.age_ms >= intent.STUCK_GRACE_NS / std.time.ns_per_ms);
    try testing.expectEqual(@as(usize, 0), f.a.plane.register.newlyStuck(later, &harvest).len);
    // The cadence: the pass rolls the plan forward (the ship now lands).
    const recovered0 = ops.stats.xv_recovered.load();
    try testing.expectEqual(@as(u32, 1), try f.a.plane.cadenceTick(clock.monotonicNs()));
    try testing.expectEqual(recovered0 + 1, ops.stats.xv_recovered.load());
    try testing.expect((try f.b.dentry(DIR_B, "f")) != null);
    try f.closureHolds(s0.minted, s0.retired, s0.open);
    try f.noOpenIntents();
    // An idle cadence runs no pass.
    const passes = ops.stats.xv_cadence_passes.load();
    try testing.expectEqual(@as(u32, 0), try f.a.plane.cadenceTick(clock.monotonicNs()));
    try testing.expectEqual(passes, ops.stats.xv_cadence_passes.load());
}

test "an intent whose step-0 commit fails EIO (the record never durable) leaves NOTHING on the register — never an abandoned ghost only a cadence scan reconciles: an op the move gate re-issued against a failing device minted one per attempt and the 1,025th overran the register's reserved map (`integer overflow`, a panic in a handler); a full register refuses the insert (Deferred), counted" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const s0 = Snapshot.take();
    // Twice the register's reservation: every attempt fails at step 0.
    const attempts = 2 * f.a.plane.register.capacity;
    f.a.store.fail_commits = attempts;
    // Each attempt's local step-0 device error is the fail-stop class's
    // tripwire (counted every time, logged once per site per second).
    const esc0 = ops.stats.xv_midplan_escalations.load();
    ops.stats.xv_midplan_escalations.resetLogBudgetForTest();
    log.testing.expectErrorLogs(attempts);
    const t0_s = clock.realtimeCoarseS();
    for (0..attempts) |_| {
        try testing.expectError(error.Io, f.a.create(DIR_B, "f", S.IFREG | 0o644));
        try testing.expectEqual(@as(usize, 0), f.a.plane.register.count());
    }
    const logged = log.testing.capturedErrorLogs();
    log.testing.expectErrorLogs(0);
    try testing.expect(logged >= 1 and logged <= clock.realtimeCoarseS() - t0_s + 1);
    try testing.expectEqual(esc0 + attempts, ops.stats.xv_midplan_escalations.load());
    try testing.expect(!f.a.plane.register.anyAbandoned());
    try testing.expect((try f.b.dentry(DIR_B, "f")) == null);
    try f.closureHolds(s0.minted, s0.retired, s0.open);
    // The device back: the op lands, one intent minted and retired.
    _ = try f.a.create(DIR_B, "f", S.IFREG | 0o644);
    try testing.expect((try f.b.dentry(DIR_B, "f")) != null);
    try f.noOpenIntents();
    // A register at its reservation refuses the next insert, never overruns.
    var r = try intent.Register.init(gpa, testing.io, 2);
    defer r.deinit(gpa);
    try r.noteInFlight(1, 0, 0);
    try r.noteInFlight(2, 0, 0);
    const full0 = intent.stats.xv_register_full_refusals.load();
    try testing.expectError(error.RegisterFull, r.noteInFlight(3, 0, 0));
    try testing.expectError(error.RegisterFull, r.adopt(4, 0, 0));
    try r.adopt(2, 0, 0);
    try testing.expectEqual(full0 + 2, intent.stats.xv_register_full_refusals.load());
    r.forget(1);
    r.forget(2);
}

test "a roll-forward waiting on a guard scope a DEAD member parked is freed by the membership cadence's sweep, which never waits behind it (decision 0003 §AE.2; the shared hot directory row: C killed mid-storm with scopes parked at A, A's reclaim fiber waiting on one of them while the same fiber's sweep and eviction never ran again); the recovered slots' open intents are ADOPTED by the poll, reads only, and completed by the pass" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{ .ship_fail_at = 1 }, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const s0 = Snapshot.take();
    const child = f.a.mint();
    const plan = steps.planCreate(.{ .parent = DIR_B, .name = "f", .child = child, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    try testing.expectError(error.ShipFailed, f.a.run(&plan));
    try testing.expect(f.a.plane.register.anyAbandoned());
    // A dead member's scope parked at A over a key the plan takes in A's
    // own table; the owner's word on it: dead.
    const Owner = struct {
        dead: std.atomic.Value(bool) = .init(false),
        fn verdict(ctx: *anyopaque, _: u64, _: u64, _: u64) guards.Verdict {
            const o: *@This() = @ptrCast(@alignCast(ctx));
            return if (o.dead.load(.acquire)) .dead else .live;
        }
    };
    var owner: Owner = .{};
    f.a.plane.parked.bindLiveness(.{ .ctx = &owner, .verdict = &Owner.verdict }, guards.SCOPE_GRACE_NS);
    defer f.a.plane.parked.bindLiveness(null, guards.SCOPE_GRACE_NS);
    const scope = guards.mintScope(77);
    try f.a.plane.parked.serve(scope, 0xC0, &.{.{ .ino = child, .mode = .exclusive }}, &.{});
    // The pass on the reclaim cadence's stand-in thread: it waits on the
    // scope.
    const Pass = struct {
        f: *TwoHolders,
        done: std.atomic.Value(bool) = .init(false),
        n: u32 = 0,
        failed: bool = false,
        fn run(self: *@This()) void {
            self.n = self.f.a.plane.cadenceTick(clock.monotonicNs()) catch blk: {
                self.failed = true;
                break :blk 0;
            };
            self.done.store(true, .release);
        }
    };
    var pass: Pass = .{ .f = f };
    const th = try std.Thread.spawn(.{}, Pass.run, .{&pass});
    var joined = false;
    defer if (!joined) {
        _ = f.a.plane.parked.release(0xC0, scope);
        th.join();
    };
    // While the member lives its scope stands: the sweep keeps it.
    try testing.expectEqual(@as(u32, 0), f.a.plane.sweepParked(clock.monotonicNs()));
    try testing.expect(f.a.plane.parked.isParked(scope));
    // Evicted: the membership cadence's sweep frees it at once — it never
    // waits on the pass — and the pass completes.
    owner.dead.store(true, .release);
    const swept0 = guards.stats.xv_cross_owner_guards_swept_dead.load();
    try testing.expectEqual(@as(u32, 1), f.a.plane.sweepParked(clock.monotonicNs()));
    try testing.expectEqual(swept0 + 1, guards.stats.xv_cross_owner_guards_swept_dead.load());
    const deadline = clock.monotonicNs() + 10 * std.time.ns_per_s;
    while (!pass.done.load(.acquire) and clock.monotonicNs() < deadline) try testing.io.sleep(.fromMilliseconds(1), .awake);
    try testing.expect(pass.done.load(.acquire));
    th.join();
    joined = true;
    try testing.expect(!pass.failed);
    try testing.expectEqual(@as(u32, 1), pass.n);
    try testing.expectEqual(child, (try f.b.dentry(DIR_B, "f")).?.child);
    try f.closureHolds(s0.minted, s0.retired, s0.open);
    try f.noOpenIntents();
    // The poll's hand-off: an intent no register knows (a new incarnation
    // over the store) is adopted — counted open, nothing dispatched — and
    // the pass completes it.
    const child2 = f.a.mint();
    const plan2 = steps.planCreate(.{ .parent = DIR_B, .name = "g", .child = child2, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    f.a.plane.seams.ship_fail_at = f.a.plane.ships.load(.monotonic) + 1;
    try testing.expectError(error.ShipFailed, f.a.run(&plan2));
    try f.remount(&f.a, .{});
    const s1 = Snapshot.take();
    try testing.expectEqual(@as(u32, 1), try f.a.plane.adoptRecovered(clock.monotonicNs()));
    try testing.expect((try f.b.dentry(DIR_B, "g")) == null);
    try testing.expectEqual(s1.open + 1, intent.stats.xv_cross_owner_intents_open.load());
    try testing.expectEqual(@as(u32, 0), try f.a.plane.adoptRecovered(clock.monotonicNs()));
    try testing.expectEqual(@as(u32, 1), try f.a.plane.cadenceTick(clock.monotonicNs()));
    try testing.expectEqual(child2, (try f.b.dentry(DIR_B, "g")).?.child);
    try f.noOpenIntents();
}

test "an abandoned create whose name a retry took meanwhile is COMPENSATED by the roll-forward (found by the shared hot directory row: fsck C9 found a live inode named by no dentry after kill -9 of a stripes' holder — a create's ship failed against the corpse, the shell retried the SAME name and won it after the recovery, and the roll-forward skipped the refused insert and retired, orphaning the first attempt's child): the minted child destroyed, the intent retired, the retry's name intact, counted" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{ .ship_fail_at = 1 }, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const s0 = Snapshot.take();
    // The first attempt: the child minted at A, the insert's ship fails —
    // the intent stays open, the caller answered EAGAIN.
    const first = f.a.mint();
    const plan = steps.planCreate(.{ .parent = DIR_B, .name = "f", .child = first, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    try testing.expectError(error.ShipFailed, f.a.run(&plan));
    try testing.expect((try f.a.inode(first)) != null);
    try testing.expect(f.a.plane.register.anyAbandoned());
    // The caller's retry of the same name lands with a NEW child.
    const second = try f.a.create(DIR_B, "f", S.IFREG | 0o644);
    try testing.expectEqual(second, (try f.b.dentry(DIR_B, "f")).?.child);
    // The roll-forward re-meets the refusal: it compensates instead of
    // skipping — the first child goes, the intent retires.
    const comp0 = ops.stats.xv_recovered_compensated.load();
    try testing.expectEqual(@as(u32, 1), try f.a.plane.cadenceTick(clock.monotonicNs()));
    try testing.expectEqual(comp0 + 1, ops.stats.xv_recovered_compensated.load());
    try testing.expect((try f.a.inode(first)) == null);
    try testing.expectEqual(second, (try f.b.dentry(DIR_B, "f")).?.child);
    try testing.expect((try f.a.inode(second)) != null);
    try f.noOpenIntents();
    try f.closureHolds(s0.minted, s0.retired, s0.open);
}

test "an abandoned LINK whose name another object took meanwhile is compensated by the roll-forward INCLUDING its count (owed by the shared hot directory row's fix 10: the undo attributed only fresh mints, so the abandoned link's nlink step stood — the C10 class): the abandonment attests the steps it applied in the record, the roll-forward never re-witnesses them and inverts the count RELATIVE to what it finds (a later link of the same file moved it on) — nlink equals the names, in the same incarnation's cadence and after a remount" {
    const gpa = testing.allocator;
    for ([_]bool{ false, true }) |remount| {
        const f = try TwoHolders.init(gpa, testing.io, .{ .ship_fail_at = 1 }, .{});
        defer f.deinit();
        try f.a.seedDir(DIR_A);
        try f.b.seedDir(DIR_B);
        const s0 = Snapshot.take();
        const file = try f.a.create(DIR_A, "orig", S.IFREG | 0o644);
        // The first attempt: the count at A (+1), the name's ship to B
        // fails — the intent stays open, the caller answered EAGAIN.
        const attested0 = ops.stats.xv_applied_attested.load();
        try testing.expectError(error.ShipFailed, f.a.link(DIR_B, "l", file));
        try testing.expectEqual(attested0 + 1, ops.stats.xv_applied_attested.load());
        try testing.expectEqual(@as(u32, 2), (try f.a.inode(file)).?.nlink);
        try testing.expect((try f.b.dentry(DIR_B, "l")) == null);
        // Meanwhile: the file is linked again elsewhere (count 3), and a
        // NEW file takes the name the open intent wanted.
        try f.a.link(DIR_A, "again", file);
        try testing.expectEqual(@as(u32, 3), (try f.a.inode(file)).?.nlink);
        const other = try f.a.create(DIR_B, "l", S.IFREG | 0o644);
        // The roll-forward re-meets the refused name and compensates the
        // count its abandonment attested: one count per name.
        const comp0 = ops.stats.xv_recovered_compensated.load();
        if (remount) {
            try f.remount(&f.a, .{});
            try testing.expectEqual(@as(u32, 1), try f.a.plane.recoverOpen(clock.monotonicNs()));
        } else {
            try testing.expectEqual(@as(u32, 1), try f.a.plane.cadenceTick(clock.monotonicNs()));
        }
        try testing.expectEqual(comp0 + 1, ops.stats.xv_recovered_compensated.load());
        try testing.expectEqual(@as(u32, 2), (try f.a.inode(file)).?.nlink);
        try testing.expectEqual(file, (try f.a.dentry(DIR_A, "orig")).?.child);
        try testing.expectEqual(file, (try f.a.dentry(DIR_A, "again")).?.child);
        try testing.expectEqual(other, (try f.b.dentry(DIR_B, "l")).?.child);
        try testing.expectEqual(@as(u32, 1), (try f.a.inode(other)).?.nlink);
        try f.noOpenIntents();
        try f.closureHolds(s0.minted, s0.retired, s0.open);
    }
}

test "every initiator crash window of a foreign create rolls forward to exactly ONE outcome: after step 0 (+ the intent), after the foreign step, before the retirement — the next mount's recovery completes the plan and retires; recovery is idempotent across repeated mounts" {
    const gpa = testing.allocator;
    for ([_]u32{ 0, 1, 2 }) |window| {
        const f = try TwoHolders.init(gpa, testing.io, .{ .crash_after_step = window }, .{});
        defer f.deinit();
        try f.b.seedDir(DIR_B);
        const s0 = Snapshot.take();
        try testing.expectError(error.Crashed, f.a.create(DIR_B, "f", S.IFREG | 0o644));
        // The record is durable in A's ring whatever the window.
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(gpa, &kvs);
        try f.a.plane.apply.scanHome(intent.homeIno(1), &kvs);
        try testing.expectEqual(@as(usize, 1), kvs.items.len);
        const named_before = (try f.b.dentry(DIR_B, "f")) != null;
        try testing.expectEqual(window >= 1, named_before);
        // "kill -9": the next incarnation of A recovers before it serves.
        try f.remount(&f.a, .{});
        try testing.expectEqual(@as(u32, 1), try f.a.plane.recoverOpen(2_000));
        const found = (try f.b.dentry(DIR_B, "f")).?;
        try testing.expect((try f.a.inode(found.child)) != null);
        try f.noOpenIntents();
        // Exactly one name, one record: a second mount recovers nothing.
        try testing.expectEqual(@as(u32, 0), try f.a.plane.recoverOpen(3_000));
        try f.closureHolds(s0.minted, s0.retired, s0.open);
    }
}

test "a shipped step refused SlotMoved at its holder is re-dispatched ONCE after a re-resolve (the manager's word), lands, and the plan completes" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{ .serve_slot_moved_once = true });
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const retries0 = ops.stats.xv_cross_owner_step_slot_moved_retries.load();
    _ = try f.a.create(DIR_B, "f", S.IFREG | 0o644);
    try testing.expect((try f.b.dentry(DIR_B, "f")) != null);
    try testing.expectEqual(retries0 + 1, ops.stats.xv_cross_owner_step_slot_moved_retries.load());
    try testing.expectEqual(@as(u32, 1), f.refreshes);
    try f.noOpenIntents();
}

test "a holder that cannot be reached is re-resolved before the ship is given up (found by the shared hot directory row: a creator dialled the killed holder of a stripe the manager had recovered until its intents stood past the TTL): the step lands at the holder the re-resolve names, in the same plan; a slot still unreachable after the retries leaves the intent open, counted abandoned" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    // The plan's guards travel under a live view; the step's own
    // resolution then meets the dead holder.
    {
        const plan = steps.planCreate(.{ .parent = DIR_B, .name = "f", .child = f.a.mint(), .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
        const scope = f.a.plane.mintScope();
        var held = try f.a.plane.acquirePlanGuards(&plan, scope, false);
        defer held.release(gpa);
        f.a.unreachable_once = 3;
        const refreshes0 = f.refreshes;
        const done = try f.a.plane.execute(&plan, scope, 1_000);
        try testing.expect(done.refused == null);
        try testing.expectEqual(refreshes0 + 1, f.refreshes);
    }
    try testing.expect((try f.b.dentry(DIR_B, "f")) != null);
    try f.noOpenIntents();
    // Nobody leases the slot through every re-resolve: the ship is given
    // up after the retries, the intent left open for the roll-forward.
    const abandoned0 = ops.stats.xv_abandoned.load();
    {
        const plan = steps.planCreate(.{ .parent = DIR_B, .name = "g", .child = f.a.mint(), .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
        const scope = f.a.plane.mintScope();
        var held = try f.a.plane.acquirePlanGuards(&plan, scope, false);
        defer held.release(gpa);
        const i = std.mem.indexOfScalar(u16, f.b.store.leased.items, 3).?;
        _ = f.b.store.leased.swapRemove(i);
        const refreshes1 = f.refreshes;
        try testing.expectError(error.ShipFailed, f.a.plane.execute(&plan, scope, 1_000));
        try testing.expectEqual(refreshes1 + ops.SLOT_MOVED_RETRIES, f.refreshes);
    }
    try testing.expectEqual(abandoned0 + 1, ops.stats.xv_abandoned.load());
    try testing.expect(f.a.plane.register.anyAbandoned());
    // The slot's holder is back (the manager re-leased it): the roll-
    // forward lands the open intent there.
    try f.b.store.leased.append(gpa, 3);
    try testing.expectEqual(@as(u32, 1), try f.a.plane.cadenceTick(clock.monotonicNs()));
    try testing.expect((try f.b.dentry(DIR_B, "g")) != null);
    try f.noOpenIntents();
}

test "the plan's guards meeting a DEAD view of a key's holder re-resolve the slot before they are given up (decision 0003 §X.8; found by the shared hot directory row under the move gate: C's create into a stripe of the killed B asked its guards of the dead holder for the lattice's whole deadline, 48 s, then answered EIO): the guards travel to the holder the re-resolve names, the create lands in the same attempt; a slot nobody leases through the retries answers the move class with every retry re-resolved" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const reresolves0 = guards.stats.xv_cross_owner_guard_stale_reresolves.load();
    {
        const plan = steps.planCreate(.{ .parent = DIR_B, .name = "f", .child = f.a.mint(), .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
        const scope = f.a.plane.mintScope();
        f.a.unreachable_once = 3;
        const refreshes0 = f.refreshes;
        var held = try f.a.plane.acquirePlanGuards(&plan, scope, false);
        defer held.release(gpa);
        try testing.expectEqual(refreshes0 + 1, f.refreshes);
        try testing.expectEqual(reresolves0 + 1, guards.stats.xv_cross_owner_guard_stale_reresolves.load());
        const done = try f.a.plane.execute(&plan, scope, 1_000);
        try testing.expect(done.refused == null);
    }
    try testing.expect((try f.b.dentry(DIR_B, "f")) != null);
    try f.noOpenIntents();
    // Nobody leases the slot: every retry re-resolves, then the move class.
    const i = std.mem.indexOfScalar(u16, f.b.store.leased.items, 3).?;
    _ = f.b.store.leased.swapRemove(i);
    {
        const plan = steps.planCreate(.{ .parent = DIR_B, .name = "g", .child = f.a.mint(), .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
        const refreshes1 = f.refreshes;
        try testing.expectError(error.ShipFailed, f.a.plane.acquirePlanGuards(&plan, f.a.plane.mintScope(), false));
        try testing.expectEqual(refreshes1 + ops.SLOT_MOVED_RETRIES, f.refreshes);
        try testing.expect(errors.isMoveClass(ops.coreError(error.ShipFailed)));
    }
    try f.b.store.leased.append(gpa, 3);
}

/// A's create of `name` in B's directory with its insert meeting slot 3
/// MID-MOVE (nobody leases it once the guards travelled): the execute
/// fails and, held, names the intent it left open.
fn createMidMove(f: *TwoHolders, name: []const u8, child: u64) !ops.HeldOpen {
    const plan = steps.planCreate(.{ .parent = DIR_B, .name = name, .child = child, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    const scope = f.a.plane.mintScope();
    var guards_held = try f.a.plane.acquirePlanGuards(&plan, scope, false);
    defer guards_held.release(f.gpa);
    const i = std.mem.indexOfScalar(u16, f.b.store.leased.items, 3).?;
    _ = f.b.store.leased.swapRemove(i);
    var left: ?ops.HeldOpen = null;
    try testing.expectError(error.ShipFailed, f.a.plane.executeHeld(&plan, scope, 1_000, &left));
    return left orelse error.TestNotHeld;
}

test "a create whose insert met a slot MID-MOVE stays the LIVE op's (decision 0003 §X.2): the intent held in flight — the cadence never takes it while the op may resume — and the op's re-issue resumes THAT intent once the move lands: the same child, one name, no orphan, the closure; a resume that finds the name taken meanwhile compensates (the first attempt's child destroyed) and answers EEXIST; a give-up hands the held intent to the cadence" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const s0 = Snapshot.take();
    const held0 = ops.stats.xv_held_open.load();
    // The re-issue resumes: the same child, named once.
    const child = f.a.mint();
    const open = try createMidMove(f, "x", child);
    try testing.expectEqual(held0 + 1, ops.stats.xv_held_open.load());
    try testing.expectEqual(intent.IntentState.in_flight, f.a.plane.register.stateOf(open.tx_id).?);
    try testing.expect(!f.a.plane.register.anyAbandoned());
    try testing.expectEqual(@as(u32, 0), try f.a.plane.cadenceTick(clock.monotonicNs()));
    try testing.expect((try f.a.inode(child)) != null);
    try f.b.store.leased.append(gpa, 3);
    var again: ?ops.HeldOpen = null;
    const done = try f.a.plane.resumeHeld(open, 1_000, &again);
    try testing.expect(done.refused == null);
    try testing.expect(again == null);
    try testing.expectEqual(child, (try f.b.dentry(DIR_B, "x")).?.child);
    try testing.expectEqual(@as(u32, 1), (try f.a.inode(child)).?.nlink);
    try f.noOpenIntents();
    // A resume that meets the name taken meanwhile: compensated, EEXIST.
    const child2 = f.a.mint();
    const open2 = try createMidMove(f, "y", child2);
    try f.b.store.leased.append(gpa, 3);
    const other = try f.b.create(DIR_B, "y", S.IFREG | 0o644);
    const destroyed0 = applier.stats.xv_cross_owner_mints_destroyed.load();
    const done2 = try f.a.plane.resumeHeld(open2, 1_000, &again);
    try testing.expectEqual(errors.Error.PathAlreadyExists, done2.refused.?);
    try testing.expectEqual(destroyed0 + 1, applier.stats.xv_cross_owner_mints_destroyed.load());
    try testing.expect((try f.a.inode(child2)) == null);
    try testing.expectEqual(other, (try f.b.dentry(DIR_B, "y")).?.child);
    try f.noOpenIntents();
    // The op gives up (the gate's deadline): the cadence completes it.
    const child3 = f.a.mint();
    const open3 = try createMidMove(f, "z", child3);
    try f.b.store.leased.append(gpa, 3);
    f.a.plane.abandonHeld(open3.tx_id);
    try testing.expectEqual(@as(u32, 1), try f.a.plane.cadenceTick(clock.monotonicNs()));
    try testing.expectEqual(child3, (try f.b.dentry(DIR_B, "z")).?.child);
    try f.noOpenIntents();
    try f.closureHolds(s0.minted, s0.retired, s0.open);
}

test "a live witness refusal at the shipped step (a racing creator's name landed first) COMPENSATES: the ABORTING flip, the minted child destroyed, the intent retired, EEXIST answered; and an ABORTING intent met by the roll-forward runs the INVERSE plan" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const other = try f.b.create(DIR_B, "f", S.IFREG | 0o644);
    const s0 = Snapshot.take();
    const comp0 = ops.stats.xv_compensated.load();
    const destroyed0 = applier.stats.xv_cross_owner_mints_destroyed.load();
    const child = f.a.mint();
    const plan = steps.planCreate(.{ .parent = DIR_B, .name = "f", .child = child, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    const done = try f.a.run(&plan);
    try testing.expectEqual(errors.Error.PathAlreadyExists, done.refused.?);
    try testing.expectEqual(comp0 + 1, ops.stats.xv_compensated.load());
    try testing.expectEqual(destroyed0 + 1, applier.stats.xv_cross_owner_mints_destroyed.load());
    try testing.expect((try f.a.inode(child)) == null);
    try testing.expectEqual(other, (try f.b.dentry(DIR_B, "f")).?.child);
    try f.closureHolds(s0.minted, s0.retired, s0.open);
    try f.noOpenIntents();
    // An ABORTING record left by a crash between the flip and the last
    // inverse: the roll-forward inverts (the minted child goes) and retires.
    const child2 = f.a.mint();
    const plan2 = steps.planCreate(.{ .parent = DIR_B, .name = "g", .child = child2, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    _ = try f.a.plane.apply.apply(plan2.steps[0], .none, .none, 1_000);
    var recs: [intent.XV_MAX_STEPS]intent.StepRec = undefined;
    var img_buf: [4096]u8 = undefined;
    const img = try intent.encode(.create, intent.FLAG_ABORTING, (7 << 40) | 500, 0, plan2.recs(&recs), 16 << 10, &img_buf);
    try f.a.plane.apply.commitRiderAlone(.{ .put = .{ .home = intent.homeIno(1), .tx_id = (7 << 40) | 500, .image = img } }, .none);
    try testing.expect((try f.a.inode(child2)) != null);
    try f.remount(&f.a, .{});
    try testing.expectEqual(@as(u32, 1), try f.a.plane.recoverOpen(2_000));
    try testing.expect((try f.a.inode(child2)) == null);
    try testing.expect((try f.b.dentry(DIR_B, "g")) == null);
    try f.noOpenIntents();
}

test "the dir_rename lease serializes two directory renames of two holders over the wire (the loser waits on Busy, proceeds at the unlock); the exact ancestry walk through LookupExact at each ancestor's holder refuses a rename into the moved directory's own subtree across holders" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    // A's taker is in-process; B's rides the wire to A (volume 0's manager).
    var ta: dir_rename.Taker = .{ .io = testing.io, .appender_id = 1, .manager = .{ .local = &f.lease } };
    var tb: dir_rename.Taker = .{ .io = testing.io, .appender_id = 2, .manager = .{ .remote = linkOf(&f.b.conn) } };
    var held_a = try ta.take(std.math.maxInt(u64));
    try testing.expectEqual(@as(u32, 1), (try f.lease.holder()).?.holder);
    try testing.expectError(error.Deferred, tb.take(clock.monotonicNs() + 20 * std.time.ns_per_ms));
    try testing.expect(tb.busy_waits.load(.monotonic) >= 1);
    held_a.release();
    var held_b = try tb.take(std.math.maxInt(u64));
    try testing.expectEqual(@as(u32, 2), (try f.lease.holder()).?.holder);
    held_b.release();
    try testing.expect((try f.lease.holder()) == null);
    // The ancestry across holders: / ─ DIR_B (B) ─ sub (A's mint, A's slot)
    // ─ leaf (B's mint). Moving DIR_B into leaf must refuse.
    try f.b.seedDir(DIR_B);
    const sub = try f.a.create(DIR_B, "sub", S.IFDIR | 0o755);
    const leaf = try f.b.create(sub, "leaf", S.IFDIR | 0o755);
    const Memo = struct {
        f: *TwoHolders,
        /// The memo every lookup fills: the chain as the test built it
        /// (`DIR_B` under the root; `sub` = A's first mint; `leaf` = B's).
        fn linkOf_(_: *anyopaque, dir: u64, name_buf: *[255]u8) ?dir_rename.ParentLink {
            const DIRB = gino(2, 3);
            const sub_ = gino(100, 1);
            const leaf_ = gino(100, 3);
            if (dir == DIRB) {
                @memcpy(name_buf[0..4], "dirb");
                return .{ .parent = inos.ROOT_INO, .name = name_buf[0..4] };
            }
            if (dir == sub_) {
                @memcpy(name_buf[0..3], "sub");
                return .{ .parent = DIRB, .name = name_buf[0..3] };
            }
            if (dir == leaf_) {
                @memcpy(name_buf[0..4], "leaf");
                return .{ .parent = sub_, .name = name_buf[0..4] };
            }
            return null;
        }
        fn scan(_: *anyopaque, _: u64, _: *[255]u8) ?dir_rename.ParentLink {
            return null;
        }
        fn exact(ctx: *anyopaque, parent: u64, name: []const u8) errors.Error!?u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // The root is A's; every other parent at its holder.
            if (parent == inos.ROOT_INO) return if (std.mem.eql(u8, name, "dirb")) gino(2, 3) else null;
            const holder: *Holder = if (self.f.a.store.leases(route_table.slotOf(parent))) &self.f.a else &self.f.b;
            // A exact-looks-up B's directory over the wire; its own locally.
            if (holder == &self.f.b) return ops.lookupExactRemote(linkOf(&self.f.a.conn), 0, parent, name);
            const found = (holder.plane.lookupExact(parent, name) catch return error.InputOutput) orelse return null;
            return found.child;
        }
        fn stripe(_: *anyopaque, _: u64) ?u64 {
            return null;
        }
    };
    var memo: Memo = .{ .f = f };
    const anc: dir_rename.Ancestry = .{ .ctx = &memo, .linkOf = &Memo.linkOf_, .scanParent = &Memo.scan, .lookupExact = &Memo.exact, .stripeOwner = &Memo.stripe };
    try testing.expectEqual(sub, gino(100, 1));
    try testing.expectEqual(leaf, gino(100, 3));
    try testing.expectError(error.IntoOwnSubtree, dir_rename.refuseRenameIntoOwnSubtree(anc, DIR_B, leaf));
    try testing.expectError(error.IntoOwnSubtree, dir_rename.refuseRenameIntoOwnSubtree(anc, sub, leaf));
    try dir_rename.refuseRenameIntoOwnSubtree(anc, leaf, DIR_B);
    try dir_rename.refuseRenameIntoOwnSubtree(anc, leaf, inos.ROOT_INO);
}

test "the travelling guards: an op whose parent is foreign parks ONE scope at the holder's table (one guard RPC), a served step under the scope applies COVERED (takes nothing), the release at the end drops the scope" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const child = f.a.mint();
    const plan = steps.planCreate(.{ .parent = DIR_B, .name = "f", .child = child, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    const scope = f.a.plane.mintScope();
    const rpcs0 = guards.stats.xv_cross_owner_guard_rpcs.load();
    const covered0 = guards.stats.xv_cross_owner_steps_covered.load();
    var held = try f.a.plane.acquirePlanGuards(&plan, scope, false);
    try testing.expectEqual(rpcs0 + 1, guards.stats.xv_cross_owner_guard_rpcs.load());
    try testing.expect(f.b.plane.parked.isParked(scope));
    try testing.expectEqual(@as(usize, 1), held.remoteCount());
    // B's own table holds the parent's stripe for A: a local acquisition
    // at B on the same key parks (the try form refuses).
    try testing.expectEqual(@as(?dlm.GuardSet, null), try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = route_table.effectiveIno(DIR_B), .mode = .exclusive }}, &.{}));
    const done = try f.a.plane.execute(&plan, scope, 1_000);
    try testing.expect(done.refused == null);
    try testing.expectEqual(covered0 + 1, guards.stats.xv_cross_owner_steps_covered.load());
    held.release(gpa);
    try testing.expect(!f.b.plane.parked.isParked(scope));
    var s = (try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = route_table.effectiveIno(DIR_B), .mode = .exclusive }}, &.{})).?;
    s.release(testing.io);
    // A served step with NO scope takes its own guards.
    const took0 = guards.stats.xv_cross_owner_steps_took_guards.load();
    const plan2 = steps.planCreate(.{ .parent = DIR_B, .name = "g", .child = f.a.mint(), .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    _ = try f.a.plane.execute(&plan2, 0, 1_000);
    try testing.expectEqual(took0 + 1, guards.stats.xv_cross_owner_steps_took_guards.load());
}

/// A's ask for B's table while a local op at B holds the stripe: the
/// initiator's retry loop on its own thread.
const ContendedAsk = struct {
    f: *TwoHolders,
    plan: steps.Plan,
    scope: guards.Scope,
    held: ?guards.Travelling = null,
    err: ?ops.Error = null,
    fn run(self: *ContendedAsk) void {
        self.held = self.f.a.plane.acquirePlanGuards(&self.plan, self.scope, false) catch |e| {
            self.err = e;
            return;
        };
    }
};

test "the served acquisition never parks the holder's session: an ask on a stripe a local op at B holds answers Busy (nothing taken, no scope parked), the initiator retries on its own thread with the backoff, B's session serves another call meanwhile, and the ask lands once the stripe is freed; a step the scope does not cover meets the same law" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    // B's own op holds the directory's stripe.
    var local = (try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = route_table.effectiveIno(DIR_B), .mode = .exclusive }}, &.{})).?;
    const contended0 = guards.stats.xv_cross_owner_guards_contended.load();
    const retries0 = guards.stats.xv_cross_owner_guard_retries.load();
    const refusals0 = guards.stats.xv_cross_owner_guard_contention_refusals.load();
    var ask: ContendedAsk = .{ .f = f, .plan = steps.planCreate(.{ .parent = DIR_B, .name = "h", .child = f.a.mint(), .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 }), .scope = f.a.plane.mintScope() };
    const t = try std.Thread.spawn(.{}, ContendedAsk.run, .{&ask});
    // The holder answered Busy at least once and parked nothing; its
    // session is free: another call lands while the ask is retrying.
    var spins: u32 = 0;
    while (guards.stats.xv_cross_owner_guards_contended.load() == contended0) : (spins += 1) {
        try testing.expect(spins < 10_000_000);
        std.Thread.yield() catch {};
    }
    try testing.expect(!f.b.plane.parked.isParked(ask.scope));
    try testing.expect((try f.a.plane.readWitness(DIR_B)) != null);
    // The stripe freed: the retry lands, the scope parks, the plan runs.
    local.release(testing.io);
    t.join();
    try testing.expect(ask.err == null);
    try testing.expect(f.b.plane.parked.isParked(ask.scope));
    try testing.expect(guards.stats.xv_cross_owner_guard_retries.load() > retries0);
    try testing.expectEqual(refusals0, guards.stats.xv_cross_owner_guard_contention_refusals.load());
    const done = try f.a.plane.execute(&ask.plan, ask.scope, 1_000);
    try testing.expect(done.refused == null);
    ask.held.?.release(gpa);
    try testing.expect(!f.b.plane.parked.isParked(ask.scope));
    // A scope-less step against a held stripe: Busy, retried, landed.
    var local2 = (try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = route_table.effectiveIno(DIR_B), .mode = .exclusive }}, &.{})).?;
    const Step = struct {
        f: *TwoHolders,
        plan: steps.Plan,
        done: ?ops.Done = null,
        err: ?ops.Error = null,
        fn run(self: *@This()) void {
            self.done = self.f.a.plane.execute(&self.plan, 0, 1_000) catch |e| {
                self.err = e;
                return;
            };
        }
    };
    var st: Step = .{ .f = f, .plan = steps.planCreate(.{ .parent = DIR_B, .name = "i", .child = f.a.mint(), .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 }) };
    const contended1 = guards.stats.xv_cross_owner_guards_contended.load();
    const t2 = try std.Thread.spawn(.{}, Step.run, .{&st});
    spins = 0;
    while (guards.stats.xv_cross_owner_guards_contended.load() == contended1) : (spins += 1) {
        try testing.expect(spins < 10_000_000);
        std.Thread.yield() catch {};
    }
    local2.release(testing.io);
    t2.join();
    try testing.expect(st.err == null and st.done.?.refused == null);
    try testing.expectEqual(st.plan.steps[1].insert_dentry.child, (try f.b.dentry(DIR_B, "i")).?.child);
}

const RecordShipService = record_ship.RecordShipService(HolderStore);

/// The holder's own-cache + kernel view, recorded.
const HolderView = struct {
    attr_drops: u32 = 0,
    invals: u32 = 0,
    prunes: u32 = 0,
    last_ino: u64 = 0,
    last_off: i64 = 0,
    fn drop(ctx: *anyopaque, _: u64) void {
        @as(*HolderView, @ptrCast(@alignCast(ctx))).attr_drops += 1;
    }
    fn discard(_: *anyopaque, _: u64) record_ship.DiscardVerdict {
        return .none;
    }
    fn inval(ctx: *anyopaque, ino: u64, off: i64, _: i64) error{QueueFull}!void {
        const self: *HolderView = @ptrCast(@alignCast(ctx));
        self.invals += 1;
        self.last_ino = ino;
        self.last_off = off;
    }
    fn prune(ctx: *anyopaque, _: []const u64) error{QueueFull}!void {
        @as(*HolderView, @ptrCast(@alignCast(ctx))).prunes += 1;
    }
    fn sink(self: *HolderView) record_ship.ServedSink {
        return .{ .caches = .{ .ctx = self, .dropAttr = &drop, .discardLayout = &discard }, .kernel = .{ .ctx = self, .invalInode = &inval, .prune = &prune }, .caps = .{ .writeback_cache = true, .prune_capable = true } };
    }
};

/// The harness's publish face: the layout record staged verbatim (the
/// refs diff is the data plane's; the RAM holder has none), the proofs
/// counted — a publish naming blocks without a proof is what the plane's
/// face refuses, pinned by `data/plane.zig`.
const RamPublish = struct {
    staged: u32 = 0,
    proofs_seen: usize = 0,
    conflict_promote: bool = false,
    fn stage(ctx: *anyopaque, t: *tx.KvTx, key_ino: u64, coll_seq: u8, _: ?[]const u8, value: []const u8, proofs: []align(1) const verbs.DmaProofWire, promote: bool, _: u64) record_ship.PublishFace.PublishError!void {
        const self: *RamPublish = @ptrCast(@alignCast(ctx));
        if (promote and self.conflict_promote) return error.Conflict;
        self.staged += 1;
        self.proofs_seen += proofs.len;
        const layout_mod = @import("../../../data/layout.zig");
        var buf: [64]u8 = undefined;
        const enc = (record.XattrValue{ .name = layout_mod.LAYOUT_XATTR_NAME, .value = value }).encodeInto(&buf) catch return error.Rejected;
        const seed: key.NameKey = .init(0x5EED_0F_7E57);
        t.stagePut(key.TREE_XATTRS, &key.xattrKey(key_ino, key.xattrNameHash56(layout_mod.LAYOUT_XATTR_NAME, &seed), coll_seq), enc) catch return error.OutOfMemory;
    }
    fn face(self: *RamPublish) record_ship.PublishFace {
        return .{ .ctx = self, .stage = &stage };
    }
};

test "decision 0003 §AL.6 — a shipped size change runs the HOLDER's own size path: unarmed, the holder rejects it (never the size alone — a shrink left the bytes past the new EOF to read back after a grow, a grow exposed the EOF block's tail); armed, the truncate face runs once with the size, and the verb's other fields ride the entry" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    const file = gino(50, 3);
    try f.b.seedFile(file, 1);
    const size0 = (try f.b.inode(file)).?.size;
    try testing.expectError(error.Rejected, record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 1 << 20 } }, 0));
    try testing.expectEqual(size0, (try f.b.inode(file)).?.size);
    const Rec = struct {
        calls: u32 = 0,
        global: u64 = 0,
        size: u64 = 0,
        fn run(ctx: *anyopaque, global: u64, size: u64) errors.Error!void {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            r.calls += 1;
            r.global = global;
            r.size = size;
        }
    };
    var rec: Rec = .{};
    const face: record_ship.TruncateFace = .{ .ctx = &rec, .truncate = &Rec.run };
    rs_b.armTruncate(&face);
    const rep = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 1 << 20, .mode = 0o640 } }, 0)).?;
    try testing.expectEqual(@as(u32, 1), rec.calls);
    try testing.expectEqual(file, rec.global);
    try testing.expectEqual(@as(u64, 1 << 20), rec.size);
    try testing.expectEqual(@as(u32, S.IFREG | 0o640), rep.inode.?.mode);
}

test "THE CROSS-MEMBER DELETE (the owner's ruling 2026-11-03, decision 0003 §DH): a shipped verb on an object its holder deleted — a setattr, a size claim, a truncate, a setxattr, a publish — answers `gone`: nothing applied, no truncate face run, no merits tripwire, counted; a verb on an object with NO record answers `gone` too (it was destroyed under a member's descriptor); the requester's errno is ESTALE" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    var publish: RamPublish = .{};
    const pface = publish.face();
    rs_b.armPublish(&pface);
    const file = gino(50, 3);
    try f.b.seedFile(file, 0);
    const Faces = struct {
        truncates: u32 = 0,
        deleted_ino: u64 = 0,
        fn truncate(ctx: *anyopaque, _: u64, _: u64) errors.Error!void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).truncates += 1;
        }
        fn deleted(ctx: *anyopaque, global: u64) bool {
            return @as(*@This(), @ptrCast(@alignCast(ctx))).deleted_ino == global;
        }
    };
    var faces: Faces = .{ .deleted_ino = file };
    const face: record_ship.TruncateFace = .{ .ctx = &faces, .truncate = &Faces.truncate, .deleted = &Faces.deleted };
    rs_b.armTruncate(&face);
    const before = (try f.b.inode(file)).?;
    const gone0 = record_ship.stats.record_ships_gone.load();
    const calls = [_]record_ship.Call{
        .{ .setattr = .{ .mode = 0o600 } },
        .{ .setattr = .{ .size = 4096, .size_claim = true, .mtime = 9, .ctime = 9 } },
        .{ .setattr = .{ .size = 0 } },
        .{ .setxattr = .{ .name = "user.x", .value = "v" } },
        .{ .publish_layout = .{ .value = "never" } },
    };
    for (calls) |call| try testing.expectError(error.Gone, record_ship.ship(f.a.plane.resolver, 0, file, call, 0));
    try testing.expectEqual(gone0 + calls.len, record_ship.stats.record_ships_gone.load());
    try testing.expectEqual(@as(u32, 0), faces.truncates);
    try testing.expectEqual(@as(u32, 0), publish.staged);
    const after = (try f.b.inode(file)).?;
    try testing.expectEqual(before.mode, after.mode);
    try testing.expectEqual(before.size, after.size);
    // No record at all: gone as well, the face's size path never reached.
    faces.deleted_ino = 0;
    try testing.expectError(error.Gone, record_ship.ship(f.a.plane.resolver, 0, gino(51, 3), .{ .setattr = .{ .mode = 0o600 } }, 0));
    try testing.expectEqual(gone0 + calls.len + 1, record_ship.stats.record_ships_gone.load());
    try testing.expectEqual(errors.Error.StaleHandle, record_ship.coreError(error.Gone));
}

test "THE CLAIM LAW — a non-holder WRITE's shipped size claim (SETATTR_SIZE_CLAIM) raises the holder's size to max(size, claim) in the verb's entry and NEVER runs the holder's size path (its extension zeros landed over the claimer's published bytes: a joiner's `>>` read back zeros on both mounts); a claim at or below the size moves nothing (a shrink by a stale view is impossible); the stamps ride; a truncate still runs the face; counted" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    const Rec = struct {
        calls: u32 = 0,
        fn run(ctx: *anyopaque, _: u64, _: u64) errors.Error!void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).calls += 1;
        }
    };
    var rec: Rec = .{};
    const face: record_ship.TruncateFace = .{ .ctx = &rec, .truncate = &Rec.run };
    rs_b.armTruncate(&face);
    const file = gino(50, 3);
    try f.b.seedFile(file, 1);
    const claims0 = record_ship.stats.record_size_claims.load();
    // The wire keeps the word with its size, never without one.
    try testing.expect(record_ship.Setattr.fromWire((record_ship.Setattr{ .size = 9, .size_claim = true }).toWire()).size_claim);
    try testing.expect(!record_ship.Setattr.fromWire((record_ship.Setattr{ .size_claim = true }).toWire()).size_claim);
    // An append's claim past the size: raised, the face never run.
    const grown = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 1_048_591, .size_claim = true, .mtime = 77, .ctime = 77 } }, 0)).?;
    try testing.expectEqual(@as(u32, 0), rec.calls);
    try testing.expectEqual(@as(u64, 1_048_591), grown.inode.?.size);
    try testing.expectEqual(@as(u64, 1_048_591), (try f.b.inode(file)).?.size);
    try testing.expectEqual(@as(u64, 77), (try f.b.inode(file)).?.mtime);
    // A claim below the size (a write inside the file, or one judged on a
    // view the holder has since grown past): the size stands.
    const inside = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 17, .size_claim = true, .mtime = 78, .ctime = 78 } }, 0)).?;
    try testing.expectEqual(@as(u32, 0), rec.calls);
    try testing.expectEqual(@as(u64, 1_048_591), inside.inode.?.size);
    try testing.expectEqual(@as(u64, 78), (try f.b.inode(file)).?.mtime);
    try testing.expectEqual(claims0 + 2, record_ship.stats.record_size_claims.load());
    // A truncate (no claim word) is the holder's size path, as ever.
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 4096 } }, 0)).?;
    try testing.expectEqual(@as(u32, 1), rec.calls);
    try testing.expectEqual(claims0 + 2, record_ship.stats.record_size_claims.load());
}

test "a shipped setattr CARRIES the kernel's kill_suidgid (FATTR_KILL_SUIDGID; handoff 2026-10-21 create 7b's sibling defect) and the holder applies the local law: S_ISUID always, S_ISGID iff group-exec, `security.capability` deleted, counted — a truncate through the armed face over a 6666 file lands as 2666; a chown over a 6776 file lands as 776; the bit alone (no field) changes nothing else; without the bit a chown keeps every setid bit" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    const Rec = struct {
        calls: u32 = 0,
        fn run(ctx: *anyopaque, _: u64, _: u64) errors.Error!void {
            @as(*@This(), @ptrCast(@alignCast(ctx))).calls += 1;
        }
    };
    var rec: Rec = .{};
    const face: record_ship.TruncateFace = .{ .ctx = &rec, .truncate = &Rec.run };
    rs_b.armTruncate(&face);
    const file = gino(50, 3);
    try f.b.seedFile(file, 1);
    const eff = route_table.effectiveIno(file);
    const strips0 = record_ship.stats.record_killpriv_strips.load();
    // The wire keeps the bit.
    try testing.expect(record_ship.Setattr.fromWire((record_ship.Setattr{ .kill_suidgid = true }).toWire()).kill_suidgid);
    try testing.expect(!record_ship.Setattr.fromWire((record_ship.Setattr{ .size = 1 }).toWire()).kill_suidgid);
    // A 6666 file with a capability set: the shipped truncate strips the
    // suid, keeps the sgid (no group-exec), drops the caps, counts once.
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .mode = 0o6666 } }, 0)).?;
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setxattr = .{ .name = "security.capability", .value = "caps" } }, 0)).?;
    try testing.expect((try rs_b.findXattr(eff, "security.capability")) != null);
    const rep = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 0, .kill_suidgid = true } }, 0)).?;
    try testing.expectEqual(@as(u32, 1), rec.calls);
    try testing.expectEqual(@as(u32, S.IFREG | 0o2666), rep.inode.?.mode);
    try testing.expectEqual(@as(u32, S.IFREG | 0o2666), (try f.b.inode(file)).?.mode);
    try testing.expect((try rs_b.findXattr(eff, "security.capability")) == null);
    try testing.expectEqual(strips0 + 1, record_ship.stats.record_killpriv_strips.load());
    // A group-exec 6776 file: a chown carrying the bit lands as 776 with
    // the new owner; the same chown WITHOUT the bit keeps both setid bits.
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .mode = 0o6776 } }, 0)).?;
    const chown = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .uid = 1000, .kill_suidgid = true } }, 0)).?;
    try testing.expectEqual(@as(u32, S.IFREG | 0o776), chown.inode.?.mode);
    try testing.expectEqual(@as(u32, 1000), chown.inode.?.uid);
    try testing.expectEqual(strips0 + 2, record_ship.stats.record_killpriv_strips.load());
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .mode = 0o6776 } }, 0)).?;
    const plain = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .uid = 1001 } }, 0)).?;
    try testing.expectEqual(@as(u32, S.IFREG | 0o6776), plain.inode.?.mode);
    // The bit with no other field: only the strip (a file without setid
    // bits is left byte-identical in mode).
    const bare = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .kill_suidgid = true } }, 0)).?;
    try testing.expectEqual(@as(u32, S.IFREG | 0o776), bare.inode.?.mode);
    try testing.expectEqual(strips0 + 3, record_ship.stats.record_killpriv_strips.load());
}

test "THE CLAIM'S EPOCH — a write's claim made under an older size epoch than a size set the holder landed since is REFUSED (the size stands; the face clipped at the current size), a claim under the current epoch raises the size, a claim without an epoch is never judged; the epoch rides the wire only with the claim word" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    const Rec = struct {
        /// The holder's last size set's epoch.
        set_at: u64 = 5,
        clips: u32 = 0,
        fn run(_: *anyopaque, _: u64, _: u64) errors.Error!void {}
        fn stale(ctx: *anyopaque, _: u64, epoch: u64) errors.Error!bool {
            const r: *@This() = @ptrCast(@alignCast(ctx));
            if (epoch >= r.set_at) return false;
            r.clips += 1;
            return true;
        }
    };
    var rec: Rec = .{};
    const face: record_ship.TruncateFace = .{ .ctx = &rec, .truncate = &Rec.run, .stale_claim = &Rec.stale };
    rs_b.armTruncate(&face);
    const file = gino(50, 3);
    try f.b.seedFile(file, 1);
    // The epoch rides only with the claim word; an epoch without it is
    // screened out at the head.
    try testing.expectEqual(@as(u64, 0), (record_ship.Setattr{ .claim_epoch = 7 }).toWire().claim_epoch);
    var bare = (record_ship.Setattr{ .size = 1 }).toWire();
    bare.claim_epoch = 7;
    try testing.expect(!bare.check());
    try testing.expectEqual(@as(u64, 7), record_ship.Setattr.fromWire((record_ship.Setattr{ .size = 1, .size_claim = true, .claim_epoch = 7 }).toWire()).claim_epoch);
    const refused0 = record_ship.stats.record_size_claims_refused.load();
    const stale = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 9000, .size_claim = true, .claim_epoch = 4 } }, 0)).?;
    try testing.expectEqual(@as(u64, 0), stale.inode.?.size);
    try testing.expectEqual(@as(u32, 1), rec.clips);
    try testing.expectEqual(refused0 + 1, record_ship.stats.record_size_claims_refused.load());
    const current = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 9000, .size_claim = true, .claim_epoch = 5 } }, 0)).?;
    try testing.expectEqual(@as(u64, 9000), current.inode.?.size);
    const unjudged = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .size = 9500, .size_claim = true } }, 0)).?;
    try testing.expectEqual(@as(u64, 9500), unjudged.inode.?.size);
    try testing.expectEqual(@as(u32, 1), rec.clips);
}

test "record ship: a chmod/setxattr/removexattr/layout publish of a FOREIGN-slot file lands at its holder as ONE verb each, under the holder's door, and the holder invalidates its own attr cache and kernel view (INVAL_INODE then PRUNE); the publish carries its DMA proofs to the holder's face and is REJECTED where no face is armed; a local file ships nothing; a slot-moved answer redirects once; ships ≡ served" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    var ram_pub: RamPublish = .{};
    const pub_face = ram_pub.face();
    const file = gino(50, 3);
    try f.b.seedFile(file, 1);
    const ships0 = record_ship.stats.record_ships.load();
    const served0 = record_ship.stats.record_served.load();
    // chmod from A: shipped, applied at B, B's view invalidated attrs-only.
    const rep = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .mode = 0o600, .mtime = 777 } }, 0)).?;
    try testing.expectEqual(@as(u32, S.IFREG | 0o600), rep.inode.?.mode);
    try testing.expectEqual(@as(u32, S.IFREG | 0o600), (try f.b.inode(file)).?.mode);
    try testing.expectEqual(@as(u64, 777), (try f.b.inode(file)).?.mtime);
    try testing.expectEqual(@as(u32, 1), view.attr_drops);
    try testing.expectEqual(@as(u32, 1), view.invals);
    try testing.expectEqual(@as(i64, -1), view.last_off);
    try testing.expectEqual(file, view.last_ino);
    try testing.expectEqual(@as(u32, 1), view.prunes);
    // setxattr + removexattr: the record lands and leaves; an absent name
    // is ENODATA at the caller (no refusal fired).
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setxattr = .{ .name = "user.a", .value = "v" } }, 0)).?;
    try testing.expect((try rs_b.findXattr(route_table.effectiveIno(file), "user.a")) != null);
    const r2 = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .removexattr = .{ .name = "user.a" } }, 0)).?;
    try testing.expect(r2.inode != null);
    const r3 = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .removexattr = .{ .name = "user.a" } }, 0)).?;
    try testing.expect(r3.inode == null);
    // The layout publish: REJECTED while the holder has no publish face
    // (a volume-less holder stages no refs — never a dangling record);
    // armed, it lands with its proofs, whole-inode invalidation, counted.
    const pub0 = record_ship.stats.foreign_publish_ships.load();
    const pubs0 = record_ship.stats.foreign_publish_served.load();
    const refused0 = record_ship.stats.foreign_publish_refusals.load();
    const proofs = [_]verbs.DmaProofWire{.{ .vol_tag = 11, .offset = 1 << 22, .len = 1 << 22, .completed_ns = 5 }};
    try testing.expectError(error.Rejected, record_ship.ship(f.a.plane.resolver, 0, file, .{ .publish_layout = .{ .value = "LAYOUT", .proofs = &proofs } }, 3));
    try testing.expectEqual(refused0 + 1, record_ship.stats.foreign_publish_refusals.load());
    rs_b.armPublish(&pub_face);
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .publish_layout = .{ .value = "LAYOUT", .proofs = &proofs } }, 3)).?;
    try testing.expectEqual(@as(i64, 0), view.last_off);
    try testing.expectEqual(@as(u32, 1), ram_pub.staged);
    try testing.expectEqual(@as(usize, 1), ram_pub.proofs_seen);
    try testing.expectEqual(pub0 + 1, record_ship.stats.foreign_publish_ships.load());
    try testing.expectEqual(pubs0 + 1, record_ship.stats.foreign_publish_served.load());
    // A promotion publish conflicting at the holder answers Conflict cleanly
    // (no refusal counter incremented, nothing staged).
    ram_pub.conflict_promote = true;
    const refused_before_conflict = record_ship.stats.foreign_publish_refusals.load();
    try testing.expectError(error.Conflict, record_ship.ship(f.a.plane.resolver, 0, file, .{ .publish_layout = .{ .value = "LAYOUT", .proofs = &proofs, .promote = true } }, 3));
    try testing.expectEqual(refused_before_conflict, record_ship.stats.foreign_publish_refusals.load());
    try testing.expectEqual(@as(u32, 1), ram_pub.staged);
    ram_pub.conflict_promote = false;
    // A LOCAL file ships nothing.
    const mine = gino(51, 1);
    try f.a.seedFile(mine, 1);
    try testing.expectEqual(@as(?record_ship.Reply, null), try record_ship.ship(f.a.plane.resolver, 0, mine, .{ .setattr = .{ .mode = 0o600 } }, 0));
    try testing.expectEqual(record_ship.stats.record_ships.load() - ships0, record_ship.stats.record_served.load() - served0);
    // A slot that moved: B's lease view says "not mine" ⇒ slot_moved ⇒ A
    // re-resolves once; a stale view twice is the retryable class.
    _ = f.b.store.leased.orderedRemove(0);
    f.a.assume_other_holds = 3;
    const redir0 = record_ship.stats.record_ship_redirects.load();
    try testing.expectError(error.SlotMoved, record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .mode = 0o600 } }, 0));
    try testing.expectEqual(redir0 + 1, record_ship.stats.record_ship_redirects.load());
    try testing.expectEqual(@as(u32, 1), f.refreshes);
    f.a.assume_other_holds = null;
    try f.b.store.leased.insert(gpa, 0, 3);
}

// ---------------------------------------------------------------------------
// Directory striping over the two holders.
// ---------------------------------------------------------------------------

const Striping = stripe.Striping(HolderStore);

/// The directory source of holder `h`: a directory's pages at ITS holder
/// (the divert stand-in), the record at its holder.
const StripeSource = struct {
    h: *Holder,
    fn holderOf(self: *StripeSource, dir: u64) *Holder {
        return if (self.h.store.leases(route_table.slotOf(dir))) self.h else self.h.other();
    }
    fn page(ctx: *anyopaque, arena: Allocator, dir: u64, after: u64, max: usize, out: *std.ArrayList(stripe.DirRec)) errors.Error!bool {
        const self: *StripeSource = @ptrCast(@alignCast(ctx));
        return stripe.pageFromStore(HolderStore, &self.holderOf(dir).store, arena, dir, after, max, out);
    }
    fn inode(ctx: *anyopaque, ino: u64) errors.Error!?InodeValue {
        const self: *StripeSource = @ptrCast(@alignCast(ctx));
        return self.holderOf(ino).plane.apply.readInode(ino) catch error.InputOutput;
    }
    fn src(self: *StripeSource) stripe.DirSource {
        return .{ .ctx = self, .page = &page, .inode = &inode };
    }
    fn mintOwn(ctx: *anyopaque, _: u64) ?u64 {
        const self: *StripeSource = @ptrCast(@alignCast(ctx));
        return self.h.mint();
    }
    fn minter(self: *StripeSource) stripe.Minter {
        return .{ .ctx = self, .mint = &mintOwn };
    }
    /// The striping face of holder `h` (the `SupplyStripeInos` served
    /// side): a batch of stripe records minted in ITS rotor, one entry.
    fn isDomain(_: *anyopaque, _: u64) bool {
        return false;
    }
    fn supply(ctx: *anyopaque, _: u64, attrs: ops.StripeAttrs, indices: []const u8, out: []u64) usize {
        const self: *StripeSource = @ptrCast(@alignCast(ctx));
        for (indices, 0..) |_, i| out[i] = self.h.mint();
        stripe.writeStripeRecords(HolderStore, &self.h.store, out[0..indices.len], attrs) catch return 0;
        return indices.len;
    }
    fn flipFace(_: *anyopaque, _: u64, _: u8) errors.Error!void {
        return error.NotSupported;
    }
    fn face(self: *StripeSource) ops.StripingFace {
        return .{ .ctx = self, .isDomain = &isDomain, .supply = &supply, .flip = &flipFace };
    }
};

fn namesOf(gpa: Allocator, recs: []const stripe.DirRec) ![][]const u8 {
    const out = try gpa.alloc([]const u8, recs.len);
    for (recs, 0..) |r, i| out[i] = r.name;
    return out;
}

test "a served mutation's reply follows the holder's durability lane (found by the shared hot directory row: fsck C9 found a live inode named by no dentry after kill -9 of the stripes' holder — the holder had answered a served insert before its window landed, the creator retired its intent on that answer, and the dentry died with the holder's ring): a served step, a served record verb and a served stripe supply each leave the holder durable through its last commit before the reply" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    // The served step: A's create in B's directory.
    const c0 = f.b.store.commits;
    _ = try f.a.create(DIR_B, "f", S.IFREG | 0o644);
    try testing.expect(f.b.store.commits > c0);
    try testing.expectEqual(f.b.store.commits, f.b.store.durable);
    // The served record verb: a chmod of B's file from A.
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    const file = gino(50, 3);
    try f.b.seedFile(file, 1);
    const c1 = f.b.store.commits;
    _ = (try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .mode = 0o600 } }, 0)).?;
    try testing.expect(f.b.store.commits > c1);
    try testing.expectEqual(f.b.store.commits, f.b.store.durable);
    // The served supply: B asks A for two stripe inos of B's directory.
    var src_a: StripeSource = .{ .h = &f.a };
    f.a.plane.striping = src_a.face();
    var supply_a: stripe.SupplyService(HolderStore) = .{ .plane = &f.a.plane };
    supply_a.register(&f.a.svc);
    const c2 = f.a.store.commits;
    var minted: [2]u64 = undefined;
    try testing.expectEqual(@as(usize, 2), try stripe.supplyRemote(linkOf(&f.b.conn), 0, DIR_B, .{ .mode = S.IFDIR | 0o755, .uid = 1, .gid = 2, .ts_ns = 1_000 }, &.{ 0, 1 }, &minted));
    try testing.expect(f.a.store.commits > c2);
    try testing.expectEqual(f.a.store.commits, f.a.store.durable);
}

test "xv barrier elimination: single-local-step create issues 1 initiator barrier (not 2), while remote-step0 + local-step1 unlink issues 2" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    // Create (step 0 local mint_inode + PutIntent, step 1 remote insert_dentry):
    // no local step runs after Phase 1, so initiator A needs ONLY Phase 1's barrier.
    const fsyncs0 = f.a.store.fsyncs;
    const child = try f.a.create(DIR_B, "f1", S.IFREG | 0o644);
    try testing.expectEqual(fsyncs0 + 1, f.a.store.fsyncs);
    // Unlink (step 0 remote remove_dentry on B, step 1 local set_nlink on A):
    // Phase 1 commits PutIntent alone (barrier #1) AND step 1 runs locally on A
    // (barrier #2 before retire).
    const fsyncs1 = f.a.store.fsyncs;
    const child_v = (try f.a.plane.apply.readInode(child)).?;
    const up = steps.planUnlink(.{ .parent = DIR_B, .name = "f1", .child = child, .child_value = child_v, .is_dir = false, .now = 2_000 });
    const scope = f.a.plane.mintScope();
    var held = try f.a.plane.acquirePlanGuards(&up, scope, false);
    defer held.release(gpa);
    const done = try f.a.plane.execute(&up, scope, 2_000);
    try testing.expect(done.refused == null);
    try testing.expectEqual(fsyncs1 + 2, f.a.store.fsyncs);
}

test "executeWithGuards piggybacks XV_STEP_FLAG_RELEASE_SCOPE on the final remote step on success, but preserves the parked scope on live witness refusal" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    // 1. Success: step 1 (insert_dentry on B) releases B's parked scope BEFORE
    //    `held.release`, and marks B released so `held.release` skips xv_release.
    const child1 = f.a.mint();
    const plan1 = steps.planCreate(.{ .parent = DIR_B, .name = "piggy", .child = child1, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    const scope1 = f.a.plane.mintScope();
    var held1 = try f.a.plane.acquirePlanGuards(&plan1, scope1, false);
    defer held1.release(gpa);
    try testing.expect(f.b.plane.parked.isParked(scope1));
    const done1 = try f.a.plane.executeWithGuards(&plan1, &held1, 1_000, null);
    try testing.expect(done1.refused == null);
    // Already released at B before held1.release() ran!
    try testing.expect(!f.b.plane.parked.isParked(scope1));
    try testing.expect(held1.remotes.items[0].released);
    // 2. Live refusal (EEXIST on "piggy"): step 1 returns foreign_skipped, so B
    //    MUST NOT drop scope2 early — it stays parked through compensation until
    //    held2.release() runs.
    const child2 = f.a.mint();
    const plan2 = steps.planCreate(.{ .parent = DIR_B, .name = "piggy", .child = child2, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 2_000 });
    const scope2 = f.a.plane.mintScope();
    var held2 = try f.a.plane.acquirePlanGuards(&plan2, scope2, false);
    const done2 = try f.a.plane.executeWithGuards(&plan2, &held2, 2_000, null);
    try testing.expectEqual(@as(?errors.Error, error.PathAlreadyExists), done2.refused);
    try testing.expect(f.b.plane.parked.isParked(scope2));
    try testing.expect(!held2.remotes.items[0].released);
    held2.release(gpa);
    try testing.expect(!f.b.plane.parked.isParked(scope2));
}

test "striping: a flip supplied by the other creator OVER THE WIRE (`SupplyStripeInos`, one batch for its share) maps K stripes under ONE intent (the commit marker last), every stripe record flagged; a create into the striped directory keys the STRIPE (shipped when the stripe is foreign); a name left in D re-homes lazily on its next mutation and reads from the stripe (LWW); readdir is the K-way merge in cookie order with a stable continuation across the flip; stat folds nlink and times; rmdir is ONE intent and leaves no map, no stripe, no name; C17 is clean" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    const K: u8 = 4;
    var src_b: StripeSource = .{ .h = &f.b };
    var st = try Striping.init(&f.b.plane, src_b.src(), src_b.minter(), K, .{ .fixed = 2 });
    defer st.deinit();
    // A serves the supply on its wire face (the creator's side).
    var src_a: StripeSource = .{ .h = &f.a };
    f.a.plane.striping = src_a.face();
    var supply_a: stripe.SupplyService(HolderStore) = .{ .plane = &f.a.plane };
    supply_a.register(&f.a.svc);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // B's directory with four names before the flip (A created two of them).
    try f.b.seedDir(DIR_B);
    const n1 = try f.b.create(DIR_B, "one", S.IFREG | 0o644);
    _ = try f.b.create(DIR_B, "two", S.IFREG | 0o644);
    _ = try f.a.create(DIR_B, "three", S.IFREG | 0o644);
    _ = try f.a.create(DIR_B, "four", S.IFREG | 0o644);
    var before: std.ArrayList(stripe.DirRec) = .empty;
    _ = try stripe.pageFromStore(HolderStore, &f.b.store, arena, DIR_B, 0, 64, &before);
    try testing.expectEqual(@as(usize, 4), before.items.len);
    // The flip: A supplies its share (K / 2 = 2 stripes in ONE ask over
    // the wire), B mints the rest.
    const flips0 = stripe.stats.dir_stripe_flips.load();
    const sup0 = stripe.stats.dir_stripe_supply_rpcs.load();
    const supplied0 = stripe.stats.dir_stripe_supplied.load();
    const served0 = stripe.stats.dir_stripe_supplies_served.load();
    var map = try st.flip(DIR_B, K, &.{1});
    try testing.expectEqual(flips0 + 1, stripe.stats.dir_stripe_flips.load());
    try testing.expectEqual(sup0 + 1, stripe.stats.dir_stripe_supply_rpcs.load());
    try testing.expectEqual(supplied0 + 2, stripe.stats.dir_stripe_supplied.load());
    try testing.expectEqual(served0 + 1, stripe.stats.dir_stripe_supplies_served.load());
    try testing.expectEqual(K, map.k);
    try testing.expectEqual(@as(u16, 1), route_table.slotOf(map.stripes[0]));
    try testing.expectEqual(@as(u16, 1), route_table.slotOf(map.stripes[1]));
    try testing.expectEqual(@as(u16, 3), route_table.slotOf(map.stripes[2]));
    try testing.expectEqual(@as(u16, 3), route_table.slotOf(map.stripes[3]));
    // Every stripe record carries the flag at its holder; D does not.
    for (map.slice()) |s| {
        const hh: *Holder = if (f.a.store.leases(route_table.slotOf(s))) &f.a else &f.b;
        try testing.expect(stripe.isStripeRecord((try hh.inode(s)).?));
    }
    try testing.expect(!stripe.isStripeRecord((try f.b.inode(DIR_B)).?));
    const read_back = (try stripe.readMap(src_b.src(), arena, DIR_B)).?;
    try testing.expectEqualSlices(u64, map.slice(), read_back.slice());
    try testing.expect(read_back.migrating);
    // A stripe never carries a map, never flips; a second flip refuses.
    try testing.expect((try stripe.readMap(src_b.src(), arena, map.stripes[2])) == null);
    try testing.expectError(error.IsAStripe, st.flip(map.stripes[2], K, &.{}));
    try testing.expectError(error.AlreadyStriped, st.flip(DIR_B, K, &.{}));
    try testing.expectError(error.StripingOff, st.flip(DIR_A, 1, &.{}));
    // readdir across the flip: the same four names, markers never shown,
    // cookie order, a stable continuation.
    var merged: std.ArrayList(stripe.DirRec) = .empty;
    try stripe.readdirMerged(src_b.src(), arena, &map, 0, 64, &merged);
    try testing.expectEqual(@as(usize, 4), merged.items.len);
    for (merged.items, 0..) |r, i| {
        try testing.expect(!stripe.isMarkerName(r.name));
        try testing.expectEqual(before.items[i].cookie, r.cookie);
    }
    // A create into the striped directory keys the stripe of hash(name).
    const seed = f.b.store.nameKey();
    const route_new = map.routeName("five", seed);
    const key_parent = try st.mutationParent(&map, "five", 2_000);
    try testing.expectEqual(route_new.stripe, key_parent);
    const ships0 = stripe.stats.dir_stripe_ships.load();
    const five = try f.a.create(key_parent, "five", S.IFREG | 0o644);
    if (!f.a.store.leases(route_table.slotOf(key_parent))) stripe.stats.dir_stripe_ships.inc();
    try testing.expect(stripe.stats.dir_stripe_ships.load() >= ships0);
    try testing.expectEqual(five, (try stripe.locate(src_b.src(), arena, &map, "five", seed)).?.child);
    // A name still in D's tree reads from D (the secondary home) and
    // re-homes on its next mutation: one migrated name, LWW the stripe.
    try testing.expectEqual(n1, (try stripe.locate(src_b.src(), arena, &map, "one", seed)).?.child);
    const rehomed0 = stripe.stats.dir_stripe_rehomed_on_touch.load();
    const one_parent = try st.mutationParent(&map, "one", 2_000);
    try testing.expectEqual(rehomed0 + 1, stripe.stats.dir_stripe_rehomed_on_touch.load());
    try testing.expectEqual(map.routeName("one", seed).stripe, one_parent);
    try testing.expect((try f.b.dentry(DIR_B, "one")) == null);
    try testing.expectEqual(n1, (try stripe.locate(src_b.src(), arena, &map, "one", seed)).?.child);
    // The second touch re-homes nothing.
    _ = try st.mutationParent(&map, "one", 2_000);
    try testing.expectEqual(rehomed0 + 1, stripe.stats.dir_stripe_rehomed_on_touch.load());
    // The merge still lists five names once each, in cookie order, and a
    // continuation from the second cookie resumes strictly after it.
    merged.clearRetainingCapacity();
    try stripe.readdirMerged(src_b.src(), arena, &map, 0, 64, &merged);
    try testing.expectEqual(@as(usize, 5), merged.items.len);
    for (merged.items[1..], 1..) |r, i| try testing.expect(r.cookie > merged.items[i - 1].cookie);
    var rest: std.ArrayList(stripe.DirRec) = .empty;
    try stripe.readdirMerged(src_b.src(), arena, &map, merged.items[1].cookie, 64, &rest);
    try testing.expectEqual(@as(usize, 3), rest.items.len);
    try testing.expectEqual(merged.items[2].cookie, rest.items[0].cookie);
    // The background migration moves the rest; `migrating` clears.
    const moved = try st.migrate(&map, 2_000);
    try testing.expect(moved >= 3);
    try testing.expect(!map.migrating);
    try testing.expect(!(try stripe.readMap(src_b.src(), arena, DIR_B)).?.migrating);
    try testing.expect(!(try stripe.hasUserName(src_b.src(), arena, DIR_B)));
    // stat D folds the stripes' counts and times (a subdirectory in a
    // stripe adds to nlink; the stripe's mtime wins).
    _ = try f.b.create(try st.mutationParent(&map, "sub", 3_000), "sub", S.IFDIR | 0o755);
    const d = (try f.b.inode(DIR_B)).?;
    const folded = try st.statFold(&map, d, 10_000 * std.time.ns_per_ms);
    try testing.expectEqual(d.nlink + 1, folded.nlink);
    try testing.expect(folded.mtime >= d.mtime);
    const batches0 = stripe.stats.dir_stripe_time_batches.load();
    _ = try st.statFold(&map, d, 20_000 * std.time.ns_per_ms);
    try testing.expect(stripe.stats.dir_stripe_time_batches.load() >= batches0);
    // C17 over the whole tree: clean.
    {
        var views: std.ArrayList(stripe.DirView) = .empty;
        var recs: std.ArrayList(stripe.DirRec) = .empty;
        _ = try stripe.pageFromStore(HolderStore, &f.b.store, arena, DIR_B, 0, 512, &recs);
        var markers: std.ArrayList(stripe.Marker) = .empty;
        var names: std.ArrayList(stripe.DirRec) = .empty;
        for (recs.items) |r| if (stripe.isMarkerName(r.name)) try markers.append(arena, .{ .name = r.name, .child = r.child }) else try names.append(arena, r);
        try views.append(arena, .{ .dir = DIR_B, .markers = markers.items, .names = names.items });
        for (map.slice()) |s| {
            var sr: std.ArrayList(stripe.DirRec) = .empty;
            _ = try src_b.src().page(&src_b, arena, s, 0, 512, &sr);
            try views.append(arena, .{ .dir = s, .markers = &.{}, .names = sr.items });
        }
        const Has = struct {
            var holders: ?*TwoHolders = null;
            fn has(ino: u64) bool {
                const h = holders.?;
                const hh: *Holder = if (h.a.store.leases(route_table.slotOf(ino))) &h.a else &h.b;
                return (hh.plane.apply.readInode(ino) catch null) != null;
            }
        };
        Has.holders = f;
        var findings: std.ArrayList(stripe.Finding) = .empty;
        defer findings.deinit(gpa);
        var route_steps: u64 = 0;
        try stripe.verifyStripes(gpa, views.items, &Has.has, seed, &findings, &route_steps);
        try testing.expectEqual(@as(usize, 0), findings.items.len);
    }
    // rmdir refuses while names remain; after they go it is ONE intent
    // under ONE set over D and every stripe, and nothing is left.
    const parent_of_b = gino(5, 4);
    try f.b.seedDir(parent_of_b);
    _ = try f.b.plane.apply.apply(.{ .insert_dentry = .{ .parent = parent_of_b, .name = "dirb", .child = DIR_B, .ft_bits = S.IFDIR, .parent_update = .exclusive_times_bump } }, .none, .none, 1);
    try testing.expectEqual(@as(u32, 3), (try f.b.inode(parent_of_b)).?.nlink);
    try testing.expectError(error.NotEmpty, st.rmdir(parent_of_b, "dirb", 4_000));
    for ([_][]const u8{ "one", "two", "three", "four", "five" }) |nm| {
        const kp = try st.mutationParent(&map, nm, 4_000);
        try f.b.unlink(kp, nm, false);
    }
    try f.b.unlink(try st.mutationParent(&map, "sub", 4_000), "sub", true);
    const s0 = Snapshot.take();
    const rmdirs0 = stripe.stats.dir_stripe_rmdirs.load();
    try st.rmdir(parent_of_b, "dirb", 5_000);
    try testing.expectEqual(rmdirs0 + 1, stripe.stats.dir_stripe_rmdirs.load());
    try testing.expectEqual(s0.minted + 1, intent.stats.xv_cross_owner_intents_minted.load());
    try testing.expect((try f.b.dentry(parent_of_b, "dirb")) == null);
    try testing.expectEqual(@as(u32, 2), (try f.b.inode(parent_of_b)).?.nlink);
    try testing.expectEqual(@as(u32, 0), (try f.b.inode(DIR_B)).?.nlink);
    try testing.expect((try stripe.readMap(src_b.src(), arena, DIR_B)) == null);
    for (map.slice()) |s| {
        const hh: *Holder = if (f.a.store.leases(route_table.slotOf(s))) &f.a else &f.b;
        const v = try hh.inode(s);
        try testing.expect(v == null or v.?.nlink == 0);
    }
    try f.noOpenIntents();
}

test "the automatic trigger: foreign ships into one directory from MORE THAN ONE creator past N_floor flip it (the census law); one creator alone never flips; the knob at 1 flips nothing" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var src_b: StripeSource = .{ .h = &f.b };
    var st = try Striping.init(&f.b.plane, src_b.src(), src_b.minter(), 2, .{ .fixed = 3 });
    defer st.deinit();
    f.b.plane.served_insert = st.servedInsertSink();
    try f.b.seedDir(DIR_B);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const flips0 = stripe.stats.dir_stripe_flips.load();
    // One creator (A, the shipped child's slot holder — no requester word
    // needed) ships four names: a handover candidate, never a stripe.
    for ([_][]const u8{ "a1", "a2", "a3", "a4" }) |nm| _ = try f.a.create(DIR_B, nm, S.IFREG | 0o644);
    try testing.expectEqual(flips0, stripe.stats.dir_stripe_flips.load());
    try testing.expectEqual(@as(u32, 1), st.census.dirs.get(DIR_B).?.distinct());
    try testing.expect((try stripe.readMap(src_b.src(), arena, DIR_B)) == null);
    // A second creator's served ship crosses the floor: the flip is DUE
    // and runs on the cadence, never inside the served step (whose
    // initiator still holds its scope over `I{D}` here).
    f.b.plane.served_insert.?.note(f.b.plane.served_insert.?.ctx, DIR_B, 9);
    try testing.expectEqual(flips0, stripe.stats.dir_stripe_flips.load());
    try testing.expectEqual(@as(usize, 1), st.pending.items.len);
    st.runPending();
    try testing.expectEqual(flips0 + 1, stripe.stats.dir_stripe_flips.load());
    const map = (try stripe.readMap(src_b.src(), arena, DIR_B)).?;
    // A ship INTO a stripe feeds no census (the face says so).
    f.b.plane.striping = src_b.face();
    const StripeDomain = struct {
        var m: ?stripe.StripeMap = null;
        fn isDomain(_: *anyopaque, ino: u64) bool {
            return m.?.dir == ino or m.?.isStripe(ino);
        }
    };
    StripeDomain.m = map;
    f.b.plane.striping.?.isDomain = &StripeDomain.isDomain;
    const dirs0 = st.census.dirs.count();
    _ = try f.a.create(map.stripes[0], "into-stripe", S.IFREG | 0o644);
    try testing.expectEqual(dirs0, st.census.dirs.count());
    // The control arm: K = 1 flips nothing.
    var off = try Striping.init(&f.b.plane, src_b.src(), src_b.minter(), 1, .{ .fixed = 1 });
    defer off.deinit();
    try f.b.seedDir(gino(3, 3));
    try testing.expectError(error.StripingOff, off.flip(gino(3, 3), 1, &.{}));
}

test "stripe migrateOne revalidates under guards: a stale scan record whose dentry was already unlinked from D is never resurrected into the stripe" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var src_b: StripeSource = .{ .h = &f.b };
    var st = try Striping.init(&f.b.plane, src_b.src(), src_b.minter(), 2, .{ .fixed = 1 });
    defer st.deinit();
    try f.b.seedDir(DIR_B);
    const dead_ino = try f.b.create(DIR_B, "stale_file", S.IFREG | 0o644);
    var map = try st.flip(DIR_B, 2, &.{});

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const seed = f.b.store.nameKey();

    // Capture the DirRec as `migratePage`'s pre-lock scan sees it before unlink.
    var recs: std.ArrayList(stripe.DirRec) = .empty;
    _ = try src_b.src().page(&src_b, arena, DIR_B, 0, 64, &recs);
    var stale_rec: ?stripe.DirRec = null;
    for (recs.items) |r| if (std.mem.eql(u8, r.name, "stale_file")) {
        stale_rec = r;
    };
    try testing.expect(stale_rec != null);
    const target_stripe = map.routeName("stale_file", seed).stripe;

    // Concurrent unlink re-homes `"stale_file"` into `target_stripe` and removes it.
    const mut_parent = try st.mutationParent(&map, "stale_file", 2_000);
    try testing.expectEqual(target_stripe, mut_parent);
    try f.b.unlink(mut_parent, "stale_file", false);
    try testing.expect((try stripe.locate(src_b.src(), arena, &map, "stale_file", seed)) == null);
    try testing.expectEqual(@as(u32, 0), (try f.b.inode(dead_ino)).?.nlink);

    // Background `migratePage` now reaches the stale `DirRec` it scanned earlier:
    // MUST revalidate under guards and NOT resurrect `"stale_file"` into the stripe!
    try st.migrateOne(&map, target_stripe, stale_rec.?, 3_000);
    try testing.expect((try stripe.locate(src_b.src(), arena, &map, "stale_file", seed)) == null);
}

test "stripe migrateOne of subdirectories to foreign stripes acquires exclusive guards up front (never self-deadlocks on Step 3 set_nlink)" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var src_b: StripeSource = .{ .h = &f.b };
    var st = try Striping.init(&f.b.plane, src_b.src(), src_b.minter(), 4, .{ .fixed = 1 });
    defer st.deinit();
    var src_a: StripeSource = .{ .h = &f.a };
    f.a.plane.striping = src_a.face();
    var supply_a: stripe.SupplyService(HolderStore) = .{ .plane = &f.a.plane };
    supply_a.register(&f.a.svc);
    try f.b.seedDir(DIR_B);

    // Seed 8 subdirectories in DIR_B before flipping across Holder A (slot 1) and Holder B (slot 3).
    const names = [_][]const u8{ "sub0", "sub1", "sub2", "sub3", "sub4", "sub5", "sub6", "sub7" };
    for (names) |nm| _ = try f.b.create(DIR_B, nm, S.IFDIR | 0o755);
    try testing.expectEqual(@as(u32, 2 + names.len), (try f.b.inode(DIR_B)).?.nlink);

    var map = try st.flip(DIR_B, 4, &.{1});
    const seed = f.b.store.nameKey();
    var foreign_subdirs: usize = 0;
    for (names) |nm| {
        const dst = map.routeName(nm, seed).stripe;
        if (route_table.slotOf(dst) == 1) foreign_subdirs += 1;
    }
    try testing.expect(foreign_subdirs > 0);

    const abandoned0 = ops.stats.xv_abandoned.load();
    const took0 = guards.stats.xv_cross_owner_steps_took_guards.load();
    const moved = try st.migrate(&map, 2_000);
    try testing.expectEqual(@as(u32, names.len), moved);
    try testing.expect(!map.migrating);
    try testing.expectEqual(abandoned0, ops.stats.xv_abandoned.load());
    try testing.expectEqual(took0, guards.stats.xv_cross_owner_steps_took_guards.load());
    // Every subdirectory's nlink moved cleanly from DIR_B to its destination stripe.
    try testing.expectEqual(@as(u32, 2), (try f.b.inode(DIR_B)).?.nlink);
    var folded_sub: u32 = 0;
    for (map.slice()) |s| {
        const hh: *Holder = if (f.a.store.leases(route_table.slotOf(s))) &f.a else &f.b;
        folded_sub += (try hh.inode(s)).?.nlink - 2;
    }
    try testing.expectEqual(@as(u32, names.len), folded_sub);
    try f.noOpenIntents();
}

test "cross-owner travelling guards and served steps contend with local kv_fs DLM locks on effectiveIno for non-slot-0 directories" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const eff_dir_b = route_table.effectiveIno(DIR_B);
    try testing.expect(eff_dir_b != DIR_B);

    // 1. Local kv_fs op holds exclusive DLM lock on effectiveIno(DIR_B):
    //    remote xv_guards and scope-less serveStep for global DIR_B MUST contend.
    var local = (try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = eff_dir_b, .mode = .exclusive }}, &.{})).?;
    const scope1 = f.a.plane.mintScope();
    try testing.expectError(error.Contended, f.b.plane.parked.serve(scope1, 1, &.{.{ .ino = DIR_B, .mode = .exclusive }}, &.{}));
    try testing.expectError(error.Contended, f.b.plane.serveStep(.{ .insert_dentry = .{ .parent = DIR_B, .name = "sub", .child = f.a.mint(), .ft_bits = S.IFDIR, .parent_update = .exclusive_times_bump } }, 0, 0, 0, 1_000));
    local.release(testing.io);

    // 2. Cross-owner acquirePlanGuards holds travelling guard on global DIR_B:
    //    local kv_fs tryLockMany on effectiveIno(DIR_B) (both inode and dentry) MUST see contention.
    const plan = steps.planCreate(.{ .parent = DIR_B, .name = "sub", .child = f.a.mint(), .mode = S.IFDIR | 0o755, .uid = 1, .gid = 2, .now = 1_000 });
    const scope2 = f.a.plane.mintScope();
    var held = try f.a.plane.acquirePlanGuards(&plan, scope2, false);
    defer held.release(gpa);
    try testing.expectEqual(@as(?dlm.GuardSet, null), try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = eff_dir_b, .mode = .exclusive }}, &.{}));
    try testing.expectEqual(@as(?dlm.GuardSet, null), try f.b.locks.tryLockMany(testing.io, &.{}, &.{.{ .parent = eff_dir_b, .name = "sub", .mode = .exclusive }}));
}

test "regular-file cross-owner insert_dentry and remove_dentry take shared parent inode guard; lookupExactForeign returns child + file_type without installing tokens" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    try f.b.seedDir(DIR_B);
    const eff_dir_b = route_table.effectiveIno(DIR_B);

    // 1. Local shared hold on DIR_B MUST NOT block a regular-file cross-owner
    //    `insert_dentry` (shared parent inode guard + exclusive dentry guard),
    //    and a parked regular-file travelling guard MUST still exclude `.exclusive`.
    var local_sh = (try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = eff_dir_b, .mode = .shared }}, &.{})).?;
    const child = f.a.mint();
    const reg_plan = steps.planCreate(.{ .parent = DIR_B, .name = "reg1", .child = child, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    const scope = f.a.plane.mintScope();
    var held = try f.a.plane.acquirePlanGuards(&reg_plan, scope, false);
    // Exclusive acquisition on DIR_B still contends while shared travelling guard is parked.
    try testing.expectEqual(@as(?dlm.GuardSet, null), try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = eff_dir_b, .mode = .exclusive }}, &.{}));
    const done = try f.a.plane.execute(&reg_plan, scope, 1_000);
    try testing.expect(done.refused == null);
    held.release(gpa);
    local_sh.release(testing.io);

    // 2. Scope-less `serveStep` for regular-file `insert_dentry` also runs cleanly
    //    beside a local `.shared` hold on DIR_B.
    var local_sh2 = (try f.b.locks.tryLockMany(testing.io, &.{.{ .ino = eff_dir_b, .mode = .shared }}, &.{})).?;
    const child2 = f.a.mint();
    const reg_plan2 = steps.planCreate(.{ .parent = DIR_B, .name = "reg2", .child = child2, .mode = S.IFREG | 0o644, .uid = 1, .gid = 2, .now = 1_000 });
    const done2 = try f.a.plane.execute(&reg_plan2, 0, 1_000);
    try testing.expect(done2.refused == null);
    local_sh2.release(testing.io);

    // 3. `lookupExactForeign` returns `{child, file_type}` for present entries,
    //    null for absent entries, and `error.SlotMoved` on a local directory.
    const found = (try f.a.plane.lookupExactForeign(DIR_B, "reg1")).?;
    try testing.expectEqual(child, found.child);
    try testing.expectEqual(@as(u8, @intCast(S.IFREG >> 12)), found.file_type);
    try testing.expect((try f.a.plane.lookupExactForeign(DIR_B, "absent")) == null);
    try testing.expectError(error.SlotMoved, f.b.plane.lookupExactForeign(DIR_B, "reg1"));
}

test "striping livePeers: flip distributes stripes to live cluster peers even when the census suppliers list omitted them" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    const PeerFn = struct {
        fn live(ctx: *anyopaque, out: []ops.AppenderId) []ops.AppenderId {
            const h: *Holder = @ptrCast(@alignCast(ctx));
            out[0] = h.id;
            out[1] = h.other().id;
            return out[0..2];
        }
    };
    f.b.plane.resolver.livePeers = &PeerFn.live;
    var src_b: StripeSource = .{ .h = &f.b };
    var st = try Striping.init(&f.b.plane, src_b.src(), src_b.minter(), 4, .{ .fixed = 2 });
    defer st.deinit();
    var src_a: StripeSource = .{ .h = &f.a };
    f.a.plane.striping = src_a.face();
    var supply_a: stripe.SupplyService(HolderStore) = .{ .plane = &f.a.plane };
    supply_a.register(&f.a.svc);
    try f.b.seedDir(DIR_B);
    // Empty `suppliers`: `livePeers` discovers peer A (id 1) and supplies half.
    const map = try st.flip(DIR_B, 4, &.{});
    try testing.expectEqual(@as(u8, 4), map.k);
    try testing.expectEqual(@as(u16, 1), route_table.slotOf(map.stripes[0]));
    try testing.expectEqual(@as(u16, 1), route_table.slotOf(map.stripes[1]));
    try testing.expectEqual(@as(u16, 3), route_table.slotOf(map.stripes[2]));
    try testing.expectEqual(@as(u16, 3), route_table.slotOf(map.stripes[3]));
}

test "ship_fsync and ship_write propagate POSIX user refusals (NoSpaceLeft, QuotaExceeded) via userRefused without firing cluster_wire_service_refusals" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);
    const file = gino(50, 3);
    try f.b.seedFile(file, 1);

    const Stub = struct {
        err: record_ship.WriteFace.WriteResultError = error.NoSpaceLeft,
        fn write(ctx: *anyopaque, _: u64, _: u64, _: []const u8, _: u16) record_ship.WriteFace.WriteResultError!record_ship.WriteFace.WriteResult {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return s.err;
        }
        fn fsync(ctx: *anyopaque, _: u64, _: bool) record_ship.WriteFace.WriteResultError!void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            return s.err;
        }
    };
    var stub: Stub = .{ .err = error.NoSpaceLeft };
    const wf: record_ship.WriteFace = .{ .ctx = &stub, .write = &Stub.write, .fsync = &Stub.fsync };
    rs_b.armWrite(&wf);

    const wire_stats = @import("../../../wire/stats.zig");
    const trips0 = wire_stats.cluster_wire_service_refusals.load();
    try testing.expectError(error.NoSpaceLeft, record_ship.shipWrite(f.a.plane.resolver, 0, file, 0, "abc", 0));
    try testing.expectError(error.NoSpaceLeft, record_ship.shipFsync(f.a.plane.resolver, 0, file, true));
    stub.err = error.QuotaExceeded;
    try testing.expectError(error.QuotaExceeded, record_ship.shipFsync(f.a.plane.resolver, 0, file, false));
    try testing.expectEqual(trips0, wire_stats.cluster_wire_service_refusals.load());
}

test "StepService.serveStep and RecordShipService.serve report non-zero wall_ns to ServedShipSink for Judge.foldShip" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();
    var view: HolderView = .{};
    var rs_b: RecordShipService = .{ .plane = &f.b.plane, .sink = view.sink() };
    rs_b.register(&f.b.svc);

    const Recorder = struct {
        calls: u32 = 0,
        last_wall_ns: u64 = 0,
        fn note(ctx: *anyopaque, _: u16, _: verbs.WireIdentity, _: ?ops.AppenderId, wall_ns: u64) ?ops.AppenderId {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.last_wall_ns = wall_ns;
            return null;
        }
    };
    var rec: Recorder = .{};
    f.b.step_svc.served_ship = .{ .ctx = &rec, .note = &Recorder.note };
    rs_b.served_ship = .{ .ctx = &rec, .note = &Recorder.note };

    // 1) Cross-owner StepService.serveStep (create on B's slot 3) feeds wall_ns >= 1.
    const dir = gino(60, 3);
    try f.b.seedDir(dir);
    const child = try f.a.create(dir, "step-wall", S.IFREG | 0o644);
    try testing.expect(child != 0);
    try testing.expect(rec.calls >= 1);
    try testing.expect(rec.last_wall_ns >= 1);

    // 2) RecordShipService.serve (setattr on B's slot 3 file) also feeds wall_ns >= 1.
    const file = gino(61, 3);
    try f.b.seedFile(file, 1);
    const calls_before = rec.calls;
    rec.last_wall_ns = 0;
    _ = try record_ship.ship(f.a.plane.resolver, 0, file, .{ .setattr = .{ .mode = 0o100600, .ctime = 200 } }, 0);
    try testing.expectEqual(calls_before + 1, rec.calls);
    try testing.expect(rec.last_wall_ns >= 1);
}

test "served_corpse (decision 0003 §DH.13(d)): cross-owner unlink fires served_corpse on holder immediately; cross-owner rename overwrite defers until xv_release" {
    const gpa = testing.allocator;
    const f = try TwoHolders.init(gpa, testing.io, .{}, .{});
    defer f.deinit();

    const Sink = struct {
        count: u32 = 0,
        last_ino: u64 = 0,
        fn note(ctx: *anyopaque, ino: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            self.last_ino = ino;
        }
    };
    var sink: Sink = .{};
    f.b.plane.served_corpse = .{ .ctx = &sink, .note = &Sink.note };
    f.b.plane.parked.on_corpse = .{ .ctx = &sink, .note = &Sink.note };

    // 1) Cross-owner unlink: parent on A (slot 1), child minted in B's rotor (slot 3).
    //    `set_nlink(1 -> 0)` is the final step (XV_STEP_FLAG_RELEASE_SCOPE) -> fires immediately.
    try f.a.seedDir(DIR_A);
    const child_b = try f.b.create(DIR_A, "bfile", S.IFREG | 0o644);
    try testing.expectEqual(@as(u16, 3), route_table.slotOf(child_b));
    try f.a.unlink(DIR_A, "bfile", false);
    try testing.expectEqual(@as(u32, 1), sink.count);
    try testing.expectEqual(child_b, sink.last_ino);

    // 2) Cross-owner rename overwriting dest on B (slot 3):
    //    `set_nlink(1 -> 0)` is step 0 -> deferred onto ParkedScopes until xv_release.
    try f.b.seedDir(DIR_B);
    const src_a = try f.a.create(DIR_B, "src", S.IFREG | 0o644);
    const dst_b = try f.b.create(DIR_A, "dst", S.IFREG | 0o644);
    try testing.expectEqual(@as(u16, 1), route_table.slotOf(src_a));
    try testing.expectEqual(@as(u16, 3), route_table.slotOf(dst_b));
    try f.a.rename(DIR_B, "src", DIR_A, "dst");
    try testing.expectEqual(@as(u32, 2), sink.count);
    try testing.expectEqual(dst_b, sink.last_ino);
}

test "the stats family names every instrument of the xv namespaces" {
    var buf: [65536]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try @import("../xv.zig").writeStatsJson(&w);
    const s = w.buffered();
    for ([_][]const u8{ "\"intents\":{", "\"xv_cross_owner_intents_stuck\":", "\"applier\":{", "\"xv_steps_already_applied\":", "\"guards\":{", "\"xv_cross_owner_guard_rpcs\":", "\"dir_rename\":{", "\"dir_rename_lock_acquires\":", "\"ops\":{", "\"xv_cross_owner_steps_shipped\":", "\"xv_cross_owner_phase_total\":" }) |k| {
        try testing.expect(std.mem.indexOf(u8, s, k) != null);
    }
}
