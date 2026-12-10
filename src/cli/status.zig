//! `squeezefs status sqmeta://<path>[,<path>…]|<mountpoint>` (charter §8): the
//! superblock, the newest ledger record, the set config, the client
//! registrations and a one-line summary for every metadata volume named by
//! the URI (plus a set-level summary when the URI names more than one), read
//! O_DIRECT through the io pool without the writer guard (a read-only
//! snapshot beside a live daemon is legal: both superblock copies and
//! every ledger slot are whole-sector, checksummed units; the control
//! tree is read at the newest CHECKPOINT — a verb's record committed since
//! and not yet checkpointed is in the journal, which a status never
//! replays), and the data volumes' REFERENCE CENSUS out of every slot
//! tree of the member's forest (records and distinct blocks per volume —
//! the pack census the smoke reads, the C8 oracle's durable half). A mountpoint target resolves
//! through the live mount's `.config` (`stats_cli.md` §7 Q8: the META path,
//! never a cache directory) and adds the `.stats` headline. Also the
//! preflight classifier `format` shares. Linux only.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const cli = @import("cli.zig");
const args = @import("args.zig");
const uri = @import("uri.zig");
const foreign_signature = @import("../meta/foreign_signature.zig");
const superblock = @import("../meta/superblock.zig");
const ledger = @import("../meta/ledger.zig");
const node = @import("../meta/node.zig");
const node_cache = @import("../meta/node_cache.zig");
const node_seq = @import("../meta/node_seq.zig");
const tree = @import("../meta/tree.zig");
const key = @import("../meta/key.zig");
const slot_state = @import("../meta/routing/slot_state.zig");
const appender_page = @import("../meta/sym/appender_page.zig");
const appender_dir = @import("../meta/sym/appender_dir.zig");
const journal = @import("../meta/journal.zig");
const device_loader = @import("../meta/device_loader.zig");
const data_superblock = @import("../data/data_superblock.zig");
const set_config = @import("../data/set_config.zig");
const dir_place = @import("../meta/routing/dir_place.zig");
const uring_fs = @import("../io/uring_fs.zig");
const derive = @import("../core/derive.zig");
const target_mod = @import("target.zig");
const guard = @import("../meta/guard.zig");
const json_scan = @import("../core/json_scan.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("cli/status is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

/// What sector 0 (or, when it errors, the DUR-5 tail copy) says.
pub const Prior = union(enum) {
    blank,
    formatted,
    legacy: u32,
    /// The superblock refusal's text (in the caller's buffer).
    refused: []const u8,
    /// Our magic reads zero but the first window carries another
    /// filesystem's (or block layer's) signature (`meta/foreign_signature.zig`):
    /// Blank to the mount, never to a bare `format`.
    foreign: foreign_signature.Hit,
};

pub const Snapshot = struct {
    prior: Prior,
    /// The v4 superblock when `prior == .formatted`.
    sb: ?superblock.Superblock,
    slot: superblock.SuperblockSlot,
    volume_len: u64,
};

pub const ClassifyError = error{ CannotStat, NotADeviceOrFile, Unexpected, DeviceRefused, Io, OutOfMemory };

/// Read both superblock copies through the pool and classify (`format`'s
/// preflight, `status`'s first line).
pub fn classify(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, reason_buf: []u8) ClassifyError!Snapshot {
    const volume_len = try device_loader.volumeLength(path);
    const mode = uring_fs.registerMetaDevice(gpa, env, path) catch return error.DeviceRefused;
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = path, .mode = mode, .ledger_base = 0, .bitmap_base = 0 };
    const sector0 = try dev.readRange(gpa, 0, superblock.sector_len);
    defer gpa.free(sector0);
    const backup: ?[]u8 = if (superblock.backupOffsetFor(volume_len)) |off| try dev.readRange(gpa, off, superblock.sector_len) else null;
    defer if (backup) |b| gpa.free(b);
    var diag: superblock.Refusal = undefined;
    const classified = superblock.classifyVolumeImages(sector0, backup, volume_len, &diag) catch {
        // A refusal on our magic's bytes may be another filesystem's own
        // magic at offset 0 (xfs, bfs, cramfs, …): name it rather than
        // print the bytes.
        if (try probeForeign(gpa, &dev, volume_len)) |hit| return .{ .prior = .{ .foreign = hit }, .sb = null, .slot = .primary, .volume_len = volume_len };
        var w: Io.Writer = .fixed(reason_buf);
        diag.write(&w) catch {};
        return .{ .prior = .{ .refused = w.buffered() }, .sb = null, .slot = .primary, .volume_len = volume_len };
    };
    return switch (classified.format) {
        .blank => blk: {
            // Blank to OUR magic: the foreign probe decides whether a bare
            // format may proceed (ext2/btrfs/jfs/… superblocks live past
            // byte 8 and read as zero there).
            if (try probeForeign(gpa, &dev, volume_len)) |hit| break :blk .{ .prior = .{ .foreign = hit }, .sb = null, .slot = classified.slot, .volume_len = volume_len };
            break :blk .{ .prior = .blank, .sb = null, .slot = classified.slot, .volume_len = volume_len };
        },
        .legacy => |v| .{ .prior = .{ .legacy = v }, .sb = null, .slot = classified.slot, .volume_len = volume_len },
        .v5 => |sb| .{ .prior = .formatted, .sb = sb, .slot = classified.slot, .volume_len = volume_len },
    };
}

/// The first window of the device (`foreign_signature.window_len`, rounded
/// to the O_DIRECT grain, no longer than the device) through the loader.
fn probeForeign(gpa: std.mem.Allocator, dev: *device_loader.DeviceLoader, volume_len: u64) error{ Io, OutOfMemory }!?foreign_signature.Hit {
    const want: u64 = @min(foreign_signature.window_len, volume_len);
    const len: usize = @intCast(want - want % superblock.sector_len);
    if (len == 0) return null;
    const window = try dev.readRange(gpa, 0, len);
    defer gpa.free(window);
    return foreign_signature.probe(window);
}

/// The data-device face of the same probe (`cli/format.zig`): the device
/// is opened by the data classifier; the window is read here.
pub fn probeForeignOnPath(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8) ClassifyError!?foreign_signature.Hit {
    const volume_len = try device_loader.volumeLength(path);
    const mode = uring_fs.registerMetaDevice(gpa, env, path) catch return error.DeviceRefused;
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = path, .mode = mode, .ledger_base = 0, .bitmap_base = 0 };
    return probeForeign(gpa, &dev, volume_len);
}

/// Is a writer's layer-A guard held on `path` right now
/// (`guard.proc.writerFlockHeld`)?
pub fn writerGuardHeld(io: Io, path: []const u8) bool {
    return guard.proc.writerFlockHeld(io, path, null);
}

/// The newest valid ledger record of a v4 volume (caller frees).
pub fn newestLedger(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock) ClassifyError!?ledger.LedgerRecord {
    const mode = uring_fs.registerMetaDevice(gpa, env, path) catch return error.DeviceRefused;
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = path, .mode = mode, .ledger_base = sb.root_ledger.start, .bitmap_base = sb.alloc_bitmap.start };
    const img = try dev.readRange(gpa, sb.root_ledger.start, @intCast(sb.root_ledger.len));
    defer gpa.free(img);
    return ledger.newestValid(gpa, img);
}

fn writeUuid(w: *Io.Writer, u: [16]u8) Io.Writer.Error!void {
    try w.print("{x}-{x}-{x}-{x}-{x}", .{ u[0..4], u[4..6], u[6..8], u[8..10], u[10..16] });
}

/// A read-only status needs a handful of nodes: the control tree's root
/// and the leaf holding the one record. The budget is the floor the cache
/// shards derive from (a budget below one node is one shard).
const status_cache_budget_bytes: u64 = 16 << 20;

/// One data volume's durable reference population at the newest checkpoint.
/// `slots_moving`: slots another appender holds whose home no longer
/// verified at the read (a live holder moved its tree past its page) —
/// their references are not counted, and the report says so.
pub const VolCensus = struct { vol_tag: u64, references: u64, blocks: u64, slots_moving: u32 = 0 };

/// In-process test hooks (null in the product).
pub var test_seams: struct {
    /// Between the census's page reads and its tree opens.
    after_pages: ?node_cache.Hook = null,
} = .{};

/// Appender 0's newest valid page on a symmetric volume (null on a flat one).
fn readAppender0Page(gpa: std.mem.Allocator, dev: *device_loader.DeviceLoader, sb: superblock.Superblock) ClassifyError!?appender_page.Page {
    if (!sb.symmetricPlaneStamped()) return null;
    const offs = appender_page.appender0PageOffsets(sb.journal.start);
    var bufs: [4][appender_page.PAGE_LEN]u8 = undefined;
    var imgs: [4]?[]const u8 = .{ null, null, null, null };
    for (offs, 0..) |off, i| {
        const img = dev.readRange(gpa, off, appender_page.PAGE_LEN) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.Io,
        };
        defer gpa.free(img);
        @memcpy(&bufs[i], img[0..appender_page.PAGE_LEN]);
        imgs[i] = &bufs[i];
    }
    return appender_page.newestValid(imgs) catch return error.Unexpected;
}

/// Every page that homes a slot for an offline census: appender 0's, then
/// each directory pair's newest image that is `Live` or `Recovering` — a
/// holder's home of the slots it leases whether it lives, died, or is
/// mid-recovery (the page the recovery installs a dead holder's roots
/// from). Nothing on a flat volume.
fn readHolderPages(gpa: std.mem.Allocator, dev: *device_loader.DeviceLoader, sb: superblock.Superblock, out: *std.ArrayList(appender_page.Page)) ClassifyError!void {
    if (try readAppender0Page(gpa, dev, sb)) |p0| try out.append(gpa, p0);
    if (!sb.symmetricPlaneStamped()) return;
    const Reader = struct {
        gpa: std.mem.Allocator,
        dev: *device_loader.DeviceLoader,
        fn read(ctx: *anyopaque, offset: u64, buf: *[appender_page.PAGE_LEN]u8) error{Io}!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const img = self.dev.readRange(self.gpa, offset, appender_page.PAGE_LEN) catch return error.Io;
            defer self.gpa.free(img);
            @memcpy(buf, img[0..appender_page.PAGE_LEN]);
        }
    };
    var rd: Reader = .{ .gpa = gpa, .dev = dev };
    const reader: appender_dir.PageReader = .{ .ctx = &rd, .read = &Reader.read };
    var links: std.ArrayList(appender_dir.Link) = .empty;
    defer links.deinit(gpa);
    appender_dir.walkChain(gpa, reader, .{ .start = sb.appender_dir.start, .len = sb.appender_dir.len }, sb.node_size, .{ .start = sb.heap.start, .len = sb.heap.len }, sb.totalExtents(), &links) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        error.Corrupt => error.Unexpected,
    };
    for (links.items) |l| {
        var pair: u32 = 0;
        while (pair < l.header.pairs) : (pair += 1) {
            const id = appender_dir.appenderIdOf(l.header.chain_index, pair, l.header.pairs);
            const p = (appender_dir.readPageOf(reader, links.items, id) catch |e| return switch (e) {
                error.Io => error.Io,
                error.Corrupt => error.Unexpected,
            }) orelse continue;
            if (p.state == .live or p.state == .recovering) try out.append(gpa, p);
        }
    }
}

/// The reference records of every data volume `cfg` names, read offline
/// from EVERY slot tree of this member's forest (the native tree the
/// ledger names on slot 0's host, every guest tree tree 0's `slot_state`
/// records name): records and DISTINCT block indices (a block's refs
/// sort together within one tree; across trees the distinct count is a
/// sorted merge of each tree's blocks).
pub fn readRefCensus(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock, rec: *const ledger.LedgerRecord, cfg: *const set_config.Config, out: *std.ArrayList(VolCensus)) ClassifyError!void {
    const mode = uring_fs.registerMetaDevice(gpa, env, path) catch return error.DeviceRefused;
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = path, .mode = mode, .ledger_base = sb.root_ledger.start, .bitmap_base = sb.alloc_bitmap.start };
    const layout = node.NodeLayout.new(sb.node_size, null) catch return error.Unexpected;
    const cache = try node_cache.NodeCache.init(gpa, io, .{ .layout = layout, .heap_base = sb.heap.start, .budget_bytes = status_cache_budget_bytes }, dev.loader());
    defer cache.deinit();
    cache.setDurableTail(rec.journal_tail_seq);
    var seq = node_seq.NodeSeqHandle.shared(rec.node_seq_watermark);
    var moving: u32 = 0;
    var trees: std.ArrayList(*tree.KvTree) = .empty;
    defer {
        for (trees.items) |t| t.destroy();
        trees.deinit(gpa);
    }
    if (rec.root(.native_slot) != null) {
        try trees.append(gpa, tree.KvTree.openFromLedger(gpa, cache, rec, .native_slot, &seq) catch |e| return mapTreeOpen(e));
    }
    {
        const control = tree.KvTree.openFromLedger(gpa, cache, rec, .control, &seq) catch |e| return mapTreeOpen(e);
        defer control.destroy();
        var kvs: std.ArrayList(tree.KeyValue) = .empty;
        defer tree.deinitKeyValues(gpa, &kvs);
        const scan = slot_state.scanRange();
        control.range(gpa, scan.start.slice(), scan.end.slice(), std.math.maxInt(usize), &kvs) catch |e| return mapTreeOpen(e);
        // Every holder's page is the live home of the slots it leases
        // (the two-homes law, decision 0003 §CF.5): a slot another
        // appender holds is read at the root its page names when the page
        // names it at the record's generation or above — the root the
        // recovery installs for a dead holder —, else at tree 0's word
        // (the holder has not moved it since the grant). Never at a
        // grant-time word a page supersedes.
        var pages: std.ArrayList(appender_page.Page) = .empty;
        defer pages.deinit(gpa);
        try readHolderPages(gpa, &dev, sb, &pages);
        if (test_seams.after_pages) |h| h.call(h.ctx);
        var roots: std.ArrayList(slot_state.GuestRoot) = .empty;
        defer roots.deinit(gpa);
        slot_state.foldGuestRoots(gpa, kvs.items, pages.items, .projected, node_seq.nodeSeqBase(sb.uuid), &roots) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt, error.Conflict => error.Unexpected,
        };
        for (roots.items) |r| {
            if (r.root.addr == 0) continue;
            const root: tree.RootPtr = .{ .addr = r.root.addr, .seq = r.root.seq };
            const foreign = if (r.lessee) |a| a != journal.FIXED_RING_APPENDER else false;
            if (!foreign) {
                try trees.append(gpa, tree.KvTree.open(gpa, cache, .{ .slot = key.guestForestSlot(r.slot) }, root, &seq) catch |e| return mapTreeOpen(e));
                continue;
            }
            // A LIVE holder moves its tree past its page between the page's
            // read and this open (its SMOs recycle the image): the slot is
            // its holder's to count — reported, never a refusal.
            var why: ?tree.KvTree.Stale = null;
            const t = tree.KvTree.openAsReader(gpa, cache, .{ .slot = key.guestForestSlot(r.slot) }, root, &seq, &why) catch |e| switch (e) {
                error.RootStale => {
                    moving += 1;
                    continue;
                },
                else => return mapTreeOpen(e),
            };
            try trees.append(gpa, t);
        }
    }
    for (cfg.data) |d| {
        var census: VolCensus = .{ .vol_tag = d.vol_tag, .references = 0, .blocks = 0, .slots_moving = moving };
        const range = key.volumeRange(d.vol_tag);
        var blocks: std.ArrayList(u64) = .empty;
        defer blocks.deinit(gpa);
        for (trees.items) |t| {
            var cursor = range.lo;
            while (true) {
                var kvs: std.ArrayList(tree.KeyValue) = .empty;
                defer tree.deinitKeyValues(gpa, &kvs);
                t.range(gpa, cursor.slice(), range.hi.slice(), 512, &kvs) catch |e| return mapTreeOpen(e);
                var n: usize = 0;
                for (kvs.items) |kv| {
                    if (!key.lessThan(kv.key, range.hi.slice())) break;
                    const k = key.BlockRefKey.decode(kv.key) catch return error.Unexpected;
                    census.references += 1;
                    try blocks.append(gpa, k.blockIdx());
                    n += 1;
                }
                if (n < 512 or kvs.items.len == 0) break;
                cursor = key.sameKindSuccessor(kvs.items[kvs.items.len - 1].key) orelse break;
            }
        }
        std.mem.sort(u64, blocks.items, {}, std.sort.asc(u64));
        var last_block: ?u64 = null;
        for (blocks.items) |b| {
            if (last_block == null or last_block.? != b) census.blocks += 1;
            last_block = b;
        }
        try out.append(gpa, census);
    }
}

fn mapTreeOpen(e: anyerror) ClassifyError {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        else => error.Unexpected,
    };
}

/// What the control tree holds under `set_config` at the newest checkpoint.
pub const SetConfigRead = union(enum) {
    /// No record (a volume formatted before the record existed, or not
    /// member 0 of its set).
    absent,
    config: set_config.Config,
    /// The record is present but refused by the codec (the text).
    refused: []const u8,
};

/// ONE control record of tree 0 at the newest checkpoint, read offline
/// over the node cache (caller frees): what `status` reads `set_config`
/// through, and what a joiner reads the `job:enroll` secret and the
/// manager's `endpoint:` record through BEFORE it holds any wire.
pub fn readControlRecord(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock, rec: *const ledger.LedgerRecord, k: []const u8) ClassifyError!?[]u8 {
    const mode = uring_fs.registerMetaDevice(gpa, env, path) catch return error.DeviceRefused;
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = path, .mode = mode, .ledger_base = sb.root_ledger.start, .bitmap_base = sb.alloc_bitmap.start };
    const layout = node.NodeLayout.new(sb.node_size, null) catch return error.Unexpected;
    const cache = try node_cache.NodeCache.init(gpa, io, .{ .layout = layout, .heap_base = sb.heap.start, .budget_bytes = status_cache_budget_bytes }, dev.loader());
    defer cache.deinit();
    cache.setDurableTail(rec.journal_tail_seq);
    var seq = node_seq.NodeSeqHandle.shared(rec.node_seq_watermark);
    const t = tree.KvTree.openFromLedger(gpa, cache, rec, .control, &seq) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        else => error.Unexpected,
    };
    defer t.destroy();
    return t.lookup(gpa, k) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Io => error.Io,
        else => error.Unexpected,
    };
}

/// Every control record of tree 0 inside `[start, end]` at the newest
/// checkpoint, read offline (caller frees each key and value): the
/// `member:` rows `clients` lists, the `dead_member:` records.
pub fn readControlRange(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock, rec: *const ledger.LedgerRecord, start: []const u8, end: []const u8, out: *std.ArrayList(tree.KeyValue)) ClassifyError!void {
    const mode = uring_fs.registerMetaDevice(gpa, env, path) catch return error.DeviceRefused;
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = path, .mode = mode, .ledger_base = sb.root_ledger.start, .bitmap_base = sb.alloc_bitmap.start };
    const layout = node.NodeLayout.new(sb.node_size, null) catch return error.Unexpected;
    const cache = try node_cache.NodeCache.init(gpa, io, .{ .layout = layout, .heap_base = sb.heap.start, .budget_bytes = status_cache_budget_bytes }, dev.loader());
    defer cache.deinit();
    cache.setDurableTail(rec.journal_tail_seq);
    var seq = node_seq.NodeSeqHandle.shared(rec.node_seq_watermark);
    const t = tree.KvTree.openFromLedger(gpa, cache, rec, .control, &seq) catch |e| return mapTreeOpen(e);
    defer t.destroy();
    t.range(gpa, start, end, std.math.maxInt(usize), out) catch |e| return mapTreeOpen(e);
}

/// Open the control tree offline over the node cache and look the record
/// up. `reason_buf` carries a refusal's text.
pub fn readSetConfig(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock, rec: *const ledger.LedgerRecord, reason_buf: []u8) ClassifyError!SetConfigRead {
    const value = (try readControlRecord(gpa, io, env, pool, path, sb, rec, set_config.CONTROL_KEY)) orelse return .absent;
    defer gpa.free(value);
    var diag: set_config.Refusal = undefined;
    const cfg = set_config.decode(gpa, value, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var w: Io.Writer = .fixed(reason_buf);
            diag.write(&w) catch {};
            return .{ .refused = w.buffered() };
        },
    };
    return .{ .config = cfg };
}

/// The report (public so the smoke can read it from a buffer).
pub fn writeReport(w: *Io.Writer, meta_uri: []const u8, snap: Snapshot, rec: ?ledger.LedgerRecord, cfg: ?SetConfigRead, census: []const VolCensus, mounted: bool) Io.Writer.Error!void {
    switch (snap.prior) {
        .blank => return w.print("{s}: not formatted (zeroed superblock) — run `squeezefs format` first\n", .{meta_uri}),
        .legacy => |v| return w.print("{s}: a pre-v5 squeezefs format (version {d}), which this binary does not mount — reformat required\n", .{ meta_uri, v }),
        .refused => |reason| return w.print("{s}: superblock refused: {s}\n", .{ meta_uri, reason }),
        .foreign => |hit| return w.print("{s}: not formatted as SqueezeFS, but carries {f} — `squeezefs format` refuses it without --force\n", .{ meta_uri, hit }),
        .formatted => {},
    }
    const sb = snap.sb.?;
    try w.print("{s}: SqueezeFS metadata volume, format v4 (one-member forest){s}{s}\n", .{
        meta_uri,
        if (sb.symmetricPlaneStamped()) " [symmetric]" else "",
        if (snap.slot == .backup) " — read from the DUR-5 tail copy: sector 0 is unreadable" else "",
    });
    try w.print("  volume     {d} B; node {d} B; journal {d} B at {d}; ledger {d} B at {d}; bitmap {d} B at {d}; heap {d} extents ({d} B) at {d}; features 0x{x} ro 0x{x}\n", .{ sb.volume_len, sb.node_size, sb.journal.len, sb.journal.start, sb.root_ledger.len, sb.root_ledger.start, sb.alloc_bitmap.len, sb.alloc_bitmap.start, sb.totalExtents(), sb.heap.len, sb.heap.start, sb.features_incompat, sb.features_ro });
    try w.writeAll("  identity   uuid ");
    try writeUuid(w, sb.uuid);
    try w.writeAll(", set ");
    try writeUuid(w, sb.set_uuid);
    try w.print(", hash_seed 0x{x}\n", .{sb.hash_seed});
    if (rec) |r| {
        try w.print("  ledger     seq {d} (slot {d}), journal tail {d}, next_ino {d}, bitmap generation {d}, node_seq watermark {d}, roots:", .{ r.seq, r.slotIndex(), r.journal_tail_seq, r.next_ino, r.alloc_bitmap_generation, r.node_seq_watermark });
        for (r.tree_roots) |t| try w.print(" {t}@{d}/{d}", .{ t.id, t.node_addr, t.node_seq });
        try w.print("; member {d} of {d}, set epoch {d}\n", .{ r.membership_stamp.member_position, r.membership_stamp.member_count, r.membership_stamp.set_epoch });
        if (cfg) |c| switch (c) {
            .absent => if (r.membership_stamp.member_position != 0)
                try w.print("  set config on member 0 (this is member {d} of {d})\n", .{ r.membership_stamp.member_position, r.membership_stamp.member_count })
            else
                try w.writeAll("  set config NONE in the control tree — this volume is not member 0 of its set, or predates the set_config record (reformat)\n"),
            .refused => |reason| try w.print("  set config REFUSED: {s}\n", .{reason}),
            .config => |*conf| try conf.writeSummary(w),
        };
        for (census) |vc| {
            try w.print("  refs       vol-{x:0>16}: {d} reference(s) over {d} block(s)", .{ vc.vol_tag, vc.references, vc.blocks });
            if (vc.slots_moving != 0) try w.print(" — {d} slot(s) a live holder moved past its page under the read are not counted", .{vc.slots_moving});
            try w.writeByte('\n');
        }
        try w.print("summary: v4, {d} MiB, checkpoint seq {d}, {d} inode(s) minted, {s}\n", .{ sb.volume_len >> 20, r.seq, r.next_ino -| 2, if (mounted) "MOUNTED by a live daemon (writer guard held)" else "not mounted" });
    } else {
        try w.writeAll("  ledger     NO valid record in any of the 32 slots — corruption (a v4 superblock always has one)\n");
        try w.print("summary: v4, {d} MiB, ledger missing, {s}\n", .{ sb.volume_len >> 20, if (mounted) "MOUNTED by a live daemon" else "not mounted" });
    }
}

/// The `.stats` headline of a live mount: `fuse_ops`, `invariant_
/// tripwires`, `volume_failed`, the live inode population — read by key
/// name off the control inode (one LOOKUP + READ; the daemon renders).
pub fn writeMountHeadline(w: *Io.Writer, gpa: std.mem.Allocator, io: Io, mountpoint: []const u8) Io.Writer.Error!void {
    const text = readMountStats(gpa, io, mountpoint) orelse {
        try w.print("  live       {s}/.stats unreadable\n", .{mountpoint});
        return;
    };
    defer gpa.free(text);
    try writeMountHeadlineFromStats(w, mountpoint, text);
}

fn readMountStats(gpa: std.mem.Allocator, io: Io, mountpoint: []const u8) ?[]u8 {
    const path = std.fmt.allocPrint(gpa, "{s}/.stats", .{mountpoint}) catch return null;
    defer gpa.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch null;
}

fn writeMountHeadlineFromStats(w: *Io.Writer, mountpoint: []const u8, text: []const u8) Io.Writer.Error!void {
    try w.print("  live       {s}: daemon pid {d}, fuse_ops {d}, in flight {d}, invariant_tripwires {d}, volume_failed {}, live inodes {d}, stats payload {d} B\n", .{
        mountpoint,
        json_scan.number(text, "pid") orelse 0,
        json_scan.number(text, "fuse_ops") orelse 0,
        json_scan.number(text, "fuse_ops_inflight") orelse 0,
        json_scan.number(text, "invariant_tripwires") orelse 0,
        json_scan.boolean(text, "volume_failed") orelse false,
        json_scan.number(text, "live_inodes") orelse 0,
        text.len,
    });
    // The holder's `df` rule (charter §5.5): used = the bitmap population
    // minus this writer's own unconsumed grant window; absent on a
    // `--single-writer` mount (both gauges read 0) and so not printed.
    const population = json_scan.number(text, "data_alloc_bitmap_population") orelse 0;
    if (population != 0) {
        const window = json_scan.number(text, "block_grant_window_remaining") orelse 0;
        try w.print("  alloc      bitmap population {d} block(s), own grant window {d} ⇒ df used {d} block(s)\n", .{ population, window, population -| window });
    }
}

/// On-disk health probe of one data volume (OST).
pub const OstProbe = union(enum) {
    retired,
    ok: struct {
        sb: data_superblock.DataSuperblock,
        slot: data_superblock.Slot,
        device_len: u64,
        generation: u64,
        identity_mismatch: bool,
        mismatch_detail: []const u8,
    },
    blank: u64,
    foreign: foreign_signature.Hit,
    refused: []const u8,
    unreachable_err: ClassifyError,
};

/// Live per-OST allocator snapshot parsed from `<mountpoint>/.stats`.
pub const LiveOstStats = struct {
    ordinal: u64,
    used_blocks: u64,
    free_blocks: u64,
    virgin_blocks: u64,
    capacity_blocks: u64,
    fresh_supply_latched: bool,
};

/// One OST row combining `set_config`, on-disk superblock probe, aggregated
/// reference census across all MDTs, and optional live mount allocator stats.
pub const OstReportRow = struct {
    vol: set_config.DataVolume,
    probe: OstProbe,
    references: u64 = 0,
    blocks: u64 = 0,
    slots_moving: u32 = 0,
    live: ?LiveOstStats = null,

    pub fn isHealthy(self: OstReportRow) bool {
        return switch (self.probe) {
            .ok => |o| !o.identity_mismatch,
            else => false,
        };
    }
};

/// Parse one OST's live allocator row from a mount's `.stats` JSON payload.
pub fn parseLiveOstStats(stats_text: []const u8, vol_tag: u64) ?LiveOstStats {
    var nb: [40]u8 = undefined;
    const needle = std.fmt.bufPrint(&nb, "\"vol_tag\":\"vol-{x:0>16}\"", .{vol_tag}) catch return null;
    const start = std.mem.indexOf(u8, stats_text, needle) orelse return null;
    const rest = stats_text[start..];
    const end = std.mem.indexOfScalar(u8, rest, '}') orelse return null;
    const obj = rest[0 .. end + 1];
    return .{
        .ordinal = json_scan.number(obj, "ordinal") orelse return null,
        .used_blocks = json_scan.number(obj, "used_blocks") orelse return null,
        .free_blocks = json_scan.number(obj, "free_blocks") orelse return null,
        .virgin_blocks = json_scan.number(obj, "virgin_blocks") orelse return null,
        .capacity_blocks = json_scan.number(obj, "capacity_blocks") orelse return null,
        .fresh_supply_latched = json_scan.boolean(obj, "fresh_supply_latched") orelse false,
    };
}

/// Read both superblock copies of one data volume (OST) through `pool` and
/// verify its on-disk identity against `cfg` and `vol`.
pub fn probeDataVolume(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, cfg: *const set_config.Config, vol: set_config.DataVolume, set_uuid: ?[16]u8, reason_buf: []u8) OstProbe {
    if (vol.state == .retired) return .retired;
    const volume_len = device_loader.volumeLength(vol.uri) catch |e| return .{ .unreachable_err = e };
    const mode = uring_fs.registerDataDevice(gpa, env, vol.uri) catch return .{ .unreachable_err = error.DeviceRefused };
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = vol.uri, .mode = mode, .ledger_base = 0, .bitmap_base = 0 };
    const sector0 = dev.readRange(gpa, 0, data_superblock.sector_len) catch |e| return .{ .unreachable_err = e };
    defer gpa.free(sector0);
    const backup: ?[]u8 = if (data_superblock.backupOffsetFor(volume_len)) |off|
        (dev.readRange(gpa, off, data_superblock.sector_len) catch |e| return .{ .unreachable_err = e })
    else
        null;
    defer if (backup) |b| gpa.free(b);
    var diag: data_superblock.Refusal = undefined;
    const classified = data_superblock.classifyImages(sector0, backup, volume_len, &diag) catch {
        if (probeForeign(gpa, &dev, volume_len) catch null) |hit| return .{ .foreign = hit };
        var w: Io.Writer = .fixed(reason_buf);
        diag.write(&w) catch {};
        return .{ .refused = w.buffered() };
    };
    return switch (classified.format) {
        .blank => blk: {
            if (probeForeign(gpa, &dev, volume_len) catch null) |hit| break :blk .{ .foreign = hit };
            break :blk .{ .blank = volume_len };
        },
        .v2 => |sb| blk: {
            const gen = data_superblock.sectorGeneration(if (classified.slot == .primary) sector0 else backup.?);
            var w: Io.Writer = .fixed(reason_buf);
            var mismatch = false;
            const sep = struct {
                fn write(wr: *Io.Writer, any: *bool) void {
                    if (any.*) wr.writeAll(", ") catch {};
                    any.* = true;
                }
            }.write;
            if (sb.vol_tag != vol.vol_tag) {
                sep(&w, &mismatch);
                w.print("vol_tag on disk vol-{x:0>16} != config vol-{x:0>16}", .{ sb.vol_tag, vol.vol_tag }) catch {};
            }
            if (!std.mem.eql(u8, &sb.device_uuid, &vol.device_uuid)) {
                sep(&w, &mismatch);
                w.writeAll("device_uuid disagrees with set_config") catch {};
            }
            const expect_set = set_uuid orelse cfg.set_uuid;
            if (!std.mem.eql(u8, &sb.set_uuid, &expect_set)) {
                sep(&w, &mismatch);
                w.writeAll("set_uuid disagrees with set") catch {};
            }
            if (sb.block_size != cfg.block_size or sb.chunk_size != cfg.chunk_size or sb.compression != cfg.compression or sb.encryption != cfg.encryption) {
                sep(&w, &mismatch);
                w.writeAll("geometry/transform disagrees with set_config") catch {};
            }
            if (sb.volume_len != vol.volume_len) {
                sep(&w, &mismatch);
                w.print("volume_len {d} B != config {d} B", .{ sb.volume_len, vol.volume_len }) catch {};
            }
            break :blk .{ .ok = .{
                .sb = sb,
                .slot = classified.slot,
                .device_len = volume_len,
                .generation = gen,
                .identity_mismatch = mismatch,
                .mismatch_detail = w.buffered(),
            } };
        },
    };
}

/// Format the OST (data volume) status section.
pub fn writeOstSection(w: *Io.Writer, block_size: u64, rows: []const OstReportRow) Io.Writer.Error!void {
    if (rows.len == 0) return;
    var active_or_draining: usize = 0;
    var healthy_active: usize = 0;
    var disabled: usize = 0;
    var retired: usize = 0;
    var total_blocks: u64 = 0;
    var used_blocks: u64 = 0;
    var total_refs: u64 = 0;
    for (rows) |r| {
        switch (r.vol.state) {
            .active, .draining => {
                active_or_draining += 1;
                if (r.isHealthy()) healthy_active += 1;
                total_blocks +|= r.vol.capacity_blocks;
                used_blocks +|= r.blocks;
                total_refs +|= r.references;
            },
            .disabled => {
                disabled += 1;
                total_blocks +|= r.vol.capacity_blocks;
                used_blocks +|= r.blocks;
                total_refs +|= r.references;
            },
            .retired => retired += 1,
        }
    }
    const used_mib = (used_blocks *| block_size) >> 20;
    const cap_mib = (total_blocks *| block_size) >> 20;
    const pct10: u64 = if (total_blocks == 0) 0 else (used_blocks *| 1000 +| (total_blocks / 2)) / total_blocks;
    try w.print("data volumes (OST): {d}/{d} healthy, {d} MiB / {d} MiB used ({d}.{d}%), {d}/{d} block(s) ({d} ref(s))", .{
        healthy_active,
        active_or_draining,
        used_mib,
        cap_mib,
        pct10 / 10,
        pct10 % 10,
        used_blocks,
        total_blocks,
        total_refs,
    });
    if (disabled != 0) try w.print(", {d} disabled", .{disabled});
    if (retired != 0) try w.print(", {d} retired", .{retired});
    try w.writeByte('\n');

    for (rows, 0..) |r, i| {
        try w.print("  ost {d}  vol-{x:0>16} [{s}] {s}\n", .{ i, r.vol.vol_tag, r.vol.state.name(), r.vol.uri });
        switch (r.probe) {
            .retired => try w.writeAll("         device     retired (not probed)\n"),
            .ok => |o| {
                const copy_note = if (o.slot == .backup) "DEGRADED (DUR-5 tail copy: sector 0 unreadable)" else "ok (primary)";
                try w.print("         device     {s}, v2 gen {d}, {d} MiB ({d} B), block {d} B, chunk {d} B, compression {s}, encryption {s}\n", .{
                    copy_note,
                    o.generation,
                    o.device_len >> 20,
                    o.device_len,
                    o.sb.block_size,
                    o.sb.chunk_size,
                    @tagName(o.sb.compression),
                    o.sb.encryption.name(),
                });
                try w.writeAll("         identity   device ");
                try writeUuid(w, o.sb.device_uuid);
                if (o.identity_mismatch) {
                    try w.print(" — MISMATCH: {s}\n", .{o.mismatch_detail});
                } else {
                    try w.writeAll(", matches set_config\n");
                }
            },
            .blank => |len| try w.print("         device     BLANK (zeroed superblock, {d} MiB) — expected vol-{x:0>16}\n", .{ len >> 20, r.vol.vol_tag }),
            .foreign => |hit| try w.print("         device     FOREIGN ({f}) — expected vol-{x:0>16}\n", .{ hit, r.vol.vol_tag }),
            .refused => |why| try w.print("         device     REFUSED ({s})\n", .{why}),
            .unreachable_err => |e| try w.print("         device     UNREACHABLE ({s})\n", .{@errorName(e)}),
        }
        if (r.vol.state != .retired) {
            const vol_used_mib = (r.blocks *| block_size) >> 20;
            const vol_cap_mib = (r.vol.capacity_blocks *| block_size) >> 20;
            const vol_pct10: u64 = if (r.vol.capacity_blocks == 0) 0 else (r.blocks *| 1000 +| (r.vol.capacity_blocks / 2)) / r.vol.capacity_blocks;
            try w.print("         usage      {d} MiB / {d} MiB ({d}.{d}%), {d}/{d} block(s) referenced ({d} ref(s))", .{
                vol_used_mib,
                vol_cap_mib,
                vol_pct10 / 10,
                vol_pct10 % 10,
                r.blocks,
                r.vol.capacity_blocks,
                r.references,
            });
            if (r.slots_moving != 0) try w.print(" ({d} moving slot(s) omitted)", .{r.slots_moving});
            try w.writeByte('\n');
            if (r.live) |lv| {
                try w.print("         live       used {d}, free {d}, virgin {d}, capacity {d} block(s) (ordinal {d})", .{
                    lv.used_blocks,
                    lv.free_blocks,
                    lv.virgin_blocks,
                    lv.capacity_blocks,
                    lv.ordinal,
                });
                if (lv.fresh_supply_latched) try w.writeAll(" — FRESH SUPPLY LATCHED (ENOSPC)");
                try w.writeByte('\n');
            }
        }
    }
}

/// Aggregated status across a multi-MDT metadata set.
pub const SetSummary = struct {
    members: usize = 0,
    formatted: usize = 0,
    mounted: usize = 0,
    total_bytes: u64 = 0,
    inodes_minted: u64 = 0,
    set_uuid_mismatch: bool = false,
    expected_members: ?u16 = null,
};

pub fn writeSetSummary(w: *Io.Writer, sum: SetSummary) Io.Writer.Error!void {
    try w.print("set summary: {d}/{d} formatted metadata volume(s), {d} MiB total, {d} inode(s) minted, {d}/{d} mounted\n", .{
        sum.formatted,
        sum.members,
        sum.total_bytes >> 20,
        sum.inodes_minted,
        sum.mounted,
        sum.members,
    });
    if (sum.set_uuid_mismatch) {
        try w.writeAll("  warning    set UUID mismatch across metadata volumes\n");
    }
    if (sum.expected_members) |want| if (want != sum.members) {
        try w.print("  warning    URI lists {d} metadata volume(s), but the ledger records a {d}-member set\n", .{ sum.members, want });
    };
}

const MemberProbe = struct {
    path: []const u8,
    reason_buf: [512]u8 = undefined,
    cfg_reason: [512]u8 = undefined,
    snap: Snapshot = undefined,
    rec: ?ledger.LedgerRecord = null,
    cfg: ?SetConfigRead = null,
    mounted: bool = false,

    fn deinit(self: *MemberProbe, gpa: std.mem.Allocator) void {
        if (self.rec) |*r| r.deinit(gpa);
        if (self.cfg) |*c| switch (c.*) {
            .config => |*conf| conf.deinit(gpa),
            else => {},
        };
    }
};

pub fn run(p: cli.Process, s: args.Status) u8 {
    var resolved = target_mod.resolve(p.gpa, p.io, s.target) catch |e| {
        target_mod.writeRefusal(p.stderr, "status", s.target, e) catch {};
        return cli.exit_failed;
    };
    defer resolved.deinit(p.gpa);
    const meta_uri = resolved.meta_uri;
    var members: [uri.MAX_MEMBERS][]const u8 = undefined;
    var udiag: uri.Refusal = undefined;
    const meta = uri.parse(.meta, meta_uri, &members, &udiag) catch {
        p.stderr.print("squeezefs status: {f}\n", .{udiag}) catch {};
        return cli.exit_usage;
    };
    const pool = uring_fs.Pool.init(p.gpa, uring_fs.Config.resolve(p.env, derive.facts())) catch |e| {
        p.stderr.print("squeezefs status: io pool init failed ({s})\n", .{@errorName(e)}) catch {};
        return cli.exit_failed;
    };
    defer pool.deinit();

    const probes = p.gpa.alloc(MemberProbe, meta.paths.len) catch {
        p.stderr.writeAll("squeezefs status: out of memory\n") catch {};
        return cli.exit_failed;
    };
    var probed: usize = 0;
    defer {
        for (probes[0..probed]) |*m| m.deinit(p.gpa);
        p.gpa.free(probes);
    }

    var sum: SetSummary = .{ .members = meta.paths.len };
    var first_set_uuid: ?[16]u8 = null;
    var shared_cfg: ?*const set_config.Config = null;

    for (meta.paths, 0..) |path, i| {
        const m = &probes[i];
        m.* = .{ .path = path };
        probed = i + 1;
        m.snap = classify(p.gpa, p.env, pool, path, &m.reason_buf) catch |e| {
            p.stderr.print("squeezefs status: cannot read {s}: {s}\n", .{ path, @errorName(e) }) catch {};
            return cli.exit_failed;
        };
        m.mounted = writerGuardHeld(p.io, path);
        if (m.mounted) sum.mounted += 1;
        if (m.snap.sb) |sb| {
            sum.formatted += 1;
            sum.total_bytes +|= sb.volume_len;
            if (first_set_uuid) |first| {
                if (!std.mem.eql(u8, &first, &sb.set_uuid)) sum.set_uuid_mismatch = true;
            } else {
                first_set_uuid = sb.set_uuid;
            }
            m.rec = newestLedger(p.gpa, p.env, pool, path, sb) catch |e| {
                p.stderr.print("squeezefs status: cannot read the ledger of {s}: {s}\n", .{ path, @errorName(e) }) catch {};
                return cli.exit_failed;
            };
            if (m.rec) |*r| {
                sum.inodes_minted +|= r.next_ino -| 2;
                if (sum.expected_members == null) sum.expected_members = r.membership_stamp.member_count;
                if (meta.paths.len == 1 or r.membership_stamp.member_position == 0) {
                    m.cfg = readSetConfig(p.gpa, p.io, p.env, pool, path, sb, r, &m.cfg_reason) catch |e| {
                        p.stderr.print("squeezefs status: cannot read the control tree of {s}: {s}\n", .{ path, @errorName(e) }) catch {};
                        return cli.exit_failed;
                    };
                    if (m.cfg.? == .config and shared_cfg == null) shared_cfg = &m.cfg.?.config;
                } else {
                    m.cfg = .absent;
                }
            }
        }
    }

    const live_stats: ?[]u8 = if (resolved.via_mount and sum.formatted > 0) readMountStats(p.gpa, p.io, s.target) else null;
    defer if (live_stats) |ls| p.gpa.free(ls);

    // Aggregate per-OST durable reference censuses across every MDT member.
    const ost_rows: []OstReportRow = if (shared_cfg) |sc| blk: {
        const rows = p.gpa.alloc(OstReportRow, sc.data.len) catch {
            p.stderr.writeAll("squeezefs status: out of memory\n") catch {};
            return cli.exit_failed;
        };
        for (sc.data, rows) |dv, *row| {
            row.* = .{
                .vol = dv,
                .probe = .retired,
                .live = if (live_stats) |ls| parseLiveOstStats(ls, dv.vol_tag) else null,
            };
        }
        break :blk rows;
    } else &.{};
    defer if (ost_rows.len > 0) p.gpa.free(ost_rows);

    const ost_reason_bufs: [][512]u8 = if (ost_rows.len > 0) p.gpa.alloc([512]u8, ost_rows.len) catch {
        p.stderr.writeAll("squeezefs status: out of memory\n") catch {};
        return cli.exit_failed;
    } else &.{};
    defer if (ost_reason_bufs.len > 0) p.gpa.free(ost_reason_bufs);

    for (probes, 0..) |*m, i| {
        if (i != 0) p.stdout.writeByte('\n') catch return cli.exit_failed;
        var owned_label: ?[]u8 = null;
        defer if (owned_label) |l| p.gpa.free(l);
        const label = if (meta.paths.len == 1) meta_uri else blk: {
            owned_label = std.fmt.allocPrint(p.gpa, "sqmeta://{s}", .{m.path}) catch return cli.exit_failed;
            break :blk owned_label.?;
        };
        var census: std.ArrayList(VolCensus) = .empty;
        defer census.deinit(p.gpa);
        if (m.snap.sb) |sb| if (m.rec) |*r| if (shared_cfg) |sc| if (sc.data.len > 0) {
            readRefCensus(p.gpa, p.io, p.env, pool, m.path, sb, r, sc, &census) catch |e| {
                p.stderr.print("squeezefs status: cannot read the reference census of {s}: {s}\n", .{ m.path, @errorName(e) }) catch {};
                return cli.exit_failed;
            };
            for (census.items) |vc| {
                for (ost_rows) |*row| if (row.vol.vol_tag == vc.vol_tag) {
                    row.references +|= vc.references;
                    row.blocks +|= vc.blocks;
                    row.slots_moving +|= vc.slots_moving;
                    break;
                };
            }
        };
        writeReport(p.stdout, label, m.snap, m.rec, m.cfg, census.items, m.mounted) catch return cli.exit_failed;
        if (m.snap.prior == .formatted) {
            // The registrations (the claim holder under the ONE staleness law).
            if (guard.gate.clients(p.gpa, p.io, p.env, pool, m.path, null)) |rows| {
                defer p.gpa.free(rows);
                if (rows.len == 0) {
                    p.stdout.writeAll("  clients    none registered\n") catch {};
                } else for (rows) |r| {
                    p.stdout.writeAll("  clients    ") catch {};
                    r.writeText(p.stdout, m.path) catch {};
                }
            } else |e| p.stdout.print("  clients    unreadable ({s})\n", .{@errorName(e)}) catch {};
        }
    }

    var all_active_osts_healthy = true;
    if (shared_cfg) |sc| if (ost_rows.len > 0) {
        for (ost_rows, 0..) |*row, i| {
            row.probe = probeDataVolume(p.gpa, p.env, pool, sc, row.vol, first_set_uuid, &ost_reason_bufs[i]);
            if ((row.vol.state == .active or row.vol.state == .draining) and !row.isHealthy()) {
                all_active_osts_healthy = false;
            }
        }
        p.stdout.writeByte('\n') catch return cli.exit_failed;
        writeOstSection(p.stdout, sc.block_size, ost_rows) catch return cli.exit_failed;
    };

    if (meta.paths.len > 1) {
        p.stdout.writeByte('\n') catch return cli.exit_failed;
        writeSetSummary(p.stdout, sum) catch return cli.exit_failed;
    }
    if (resolved.via_mount and sum.formatted > 0) {
        if (live_stats) |ls| {
            writeMountHeadlineFromStats(p.stdout, s.target, ls) catch {};
        } else {
            p.stdout.print("  live       {s}/.stats unreadable\n", .{s.target}) catch {};
        }
    }
    p.stdout.flush() catch {};
    return if (sum.formatted == sum.members and !sum.set_uuid_mismatch and all_active_osts_healthy) cli.exit_ok else cli.exit_failed;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "the report: a blank volume is one line; a v4 volume prints the superblock, the ledger, the set config (present, absent or refused) and a summary naming the mount state" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeReport(&out.writer, "sqmeta:///x", .{ .prior = .blank, .sb = null, .slot = .primary, .volume_len = 1 << 20 }, null, null, &.{}, false);
    try testing.expect(std.mem.indexOf(u8, out.written(), "not formatted") != null);
    out.clearRetainingCapacity();
    const sb = superblock.testFixture();
    var roots = [_]ledger.TreeRoot{ .{ .id = .control, .node_addr = sb.heap.start, .node_seq = 7 }, .{ .id = .native_slot, .node_addr = sb.heap.start + sb.node_size, .node_seq = 8 } };
    const rec = ledger.bootstrapRecord(&roots, 42, 9, ledger.MembershipStamp.oneMember(sb.set_uuid));
    const vols = [_]set_config.DataVolume{.{ .vol_tag = 0xfeed, .state = .active, .device_uuid = @splat(1), .added_ts = 0, .capacity_blocks = 10, .volume_len = 1 << 30, .uri = "/dev/d0" }};
    var conf = try set_config.birth(testing.allocator, sb.set_uuid, .{ .compression = .lz4, .block_size = 1 << 20 }, null, &vols, dir_place.DEFAULT_DEPTH);
    defer conf.deinit(testing.allocator);
    try writeReport(&out.writer, "sqmeta:///x", .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, rec, .{ .config = conf }, &.{.{ .vol_tag = 0xfeed, .references = 3, .blocks = 2 }}, true);
    try testing.expect(std.mem.indexOf(u8, out.written(), "vol-000000000000feed active /dev/d0") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "compression lz4") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "refs       vol-000000000000feed: 3 reference(s) over 2 block(s)\n") != null);
    out.clearRetainingCapacity();
    // A slot a live holder moved past its page under the read is named.
    try writeReport(&out.writer, "sqmeta:///x", .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, rec, .{ .config = conf }, &.{.{ .vol_tag = 0xfeed, .references = 3, .blocks = 2, .slots_moving = 1 }}, true);
    try testing.expect(std.mem.indexOf(u8, out.written(), "3 reference(s) over 2 block(s) — 1 slot(s) a live holder moved past its page under the read are not counted\n") != null);
    out.clearRetainingCapacity();
    try writeReport(&out.writer, "sqmeta:///x", .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, rec, .absent, &.{}, false);
    try testing.expect(std.mem.indexOf(u8, out.written(), "set config NONE") != null);
    out.clearRetainingCapacity();
    try writeReport(&out.writer, "sqmeta:///x", .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, rec, .{ .refused = "bad magic" }, &.{}, false);
    try testing.expect(std.mem.indexOf(u8, out.written(), "set config REFUSED: bad magic") != null);
    out.clearRetainingCapacity();
    try writeReport(&out.writer, "sqmeta:///x", .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, rec, .{ .config = conf }, &.{.{ .vol_tag = 0xfeed, .references = 3, .blocks = 2 }}, true);
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "format v4 (one-member forest)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "next_ino 42") != null);
    try testing.expect(std.mem.indexOf(u8, text, "control@") != null);
    try testing.expect(std.mem.indexOf(u8, text, "40 inode(s) minted") != null);
    try testing.expect(std.mem.indexOf(u8, text, "MOUNTED by a live daemon") != null);
    try testing.expect(std.mem.startsWith(u8, text[std.mem.lastIndexOf(u8, text, "summary:").?..], "summary: v4,"));
}

test "the writer-guard probe reads false on a path nobody locks and on a missing path" {
    try testing.expect(!writerGuardHeld(testing.io, "/build/tmp/does-not-exist-status"));
    try testing.expect(!writerGuardHeld(testing.io, "/proc/self/status"));
}

test "multi-MDT status formatting: non-member-0 absent set_config names member 0; set summary aggregates counts and flags mismatches" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const sb = superblock.testFixture();
    var roots = [_]ledger.TreeRoot{ .{ .id = .control, .node_addr = sb.heap.start, .node_seq = 7 }, .{ .id = .native_slot, .node_addr = sb.heap.start + sb.node_size, .node_seq = 8 } };
    var rec = ledger.bootstrapRecord(&roots, 42, 9, ledger.MembershipStamp.oneMember(sb.set_uuid));
    rec.membership_stamp.member_position = 1;
    rec.membership_stamp.member_count = 2;
    try writeReport(&out.writer, "sqmeta:///m1", .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, rec, .absent, &.{}, true);
    try testing.expect(std.mem.indexOf(u8, out.written(), "set config on member 0 (this is member 1 of 2)") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "reformat") == null);

    out.clearRetainingCapacity();
    try writeSetSummary(&out.writer, .{
        .members = 2,
        .formatted = 2,
        .mounted = 2,
        .total_bytes = 512 << 20,
        .inodes_minted = 80,
        .set_uuid_mismatch = false,
        .expected_members = 2,
    });
    try testing.expectEqualStrings("set summary: 2/2 formatted metadata volume(s), 512 MiB total, 80 inode(s) minted, 2/2 mounted\n", out.written());

    out.clearRetainingCapacity();
    try writeSetSummary(&out.writer, .{
        .members = 2,
        .formatted = 2,
        .mounted = 1,
        .total_bytes = 512 << 20,
        .inodes_minted = 80,
        .set_uuid_mismatch = true,
        .expected_members = 3,
    });
    try testing.expect(std.mem.indexOf(u8, out.written(), "set UUID mismatch across metadata volumes") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "URI lists 2 metadata volume(s), but the ledger records a 3-member set") != null);
}

test "OST status formatting and live .stats parsing: healthy, degraded, mismatch, unreachable, retired" {
    const sample_stats =
        \\{"pid":123,"volumes":[{"vol_tag":"vol-000000000000feed","ordinal":0,"used_blocks":12,"free_blocks":3,"virgin_blocks":85,"capacity_blocks":100,"fresh_supply_latched":false},{"vol_tag":"vol-000000000000beef","ordinal":1,"used_blocks":100,"free_blocks":0,"virgin_blocks":0,"capacity_blocks":100,"fresh_supply_latched":true}]}
    ;
    const lv0 = parseLiveOstStats(sample_stats, 0xfeed).?;
    try testing.expectEqual(@as(u64, 0), lv0.ordinal);
    try testing.expectEqual(@as(u64, 12), lv0.used_blocks);
    try testing.expect(!lv0.fresh_supply_latched);
    const lv1 = parseLiveOstStats(sample_stats, 0xbeef).?;
    try testing.expectEqual(@as(u64, 1), lv1.ordinal);
    try testing.expect(lv1.fresh_supply_latched);
    try testing.expectEqual(@as(?LiveOstStats, null), parseLiveOstStats(sample_stats, 0xdead));

    const dsb: data_superblock.DataSuperblock = .{
        .block_size = 4 << 20,
        .chunk_size = 4 << 20,
        .compression = .none,
        .encryption = .none,
        .volume_len = 408 << 20,
        .vol_tag = 0xfeed,
        .set_uuid = @splat(0xaa),
        .device_uuid = @splat(0x11),
        .features_incompat = 0,
    };
    const rows = [_]OstReportRow{
        .{
            .vol = .{ .vol_tag = 0xfeed, .state = .active, .device_uuid = @splat(0x11), .added_ts = 0, .capacity_blocks = 100, .volume_len = 408 << 20, .uri = "/dev/data0" },
            .probe = .{ .ok = .{ .sb = dsb, .slot = .primary, .device_len = 408 << 20, .generation = 1, .identity_mismatch = false, .mismatch_detail = "" } },
            .references = 25,
            .blocks = 20,
            .live = lv0,
        },
        .{
            .vol = .{ .vol_tag = 0xbeef, .state = .active, .device_uuid = @splat(0x22), .added_ts = 0, .capacity_blocks = 100, .volume_len = 408 << 20, .uri = "/dev/data1" },
            .probe = .{ .unreachable_err = error.CannotStat },
            .references = 0,
            .blocks = 0,
            .live = lv1,
        },
        .{
            .vol = .{ .vol_tag = 0xdead, .state = .retired, .device_uuid = @splat(0x33), .added_ts = 0, .capacity_blocks = 100, .volume_len = 408 << 20, .uri = "/dev/data2" },
            .probe = .retired,
        },
    };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeOstSection(&out.writer, 4 << 20, &rows);
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "data volumes (OST): 1/2 healthy, 80 MiB / 800 MiB used (10.0%), 20/200 block(s) (25 ref(s)), 1 retired") != null);
    try testing.expect(std.mem.indexOf(u8, text, "ost 0  vol-000000000000feed [active] /dev/data0") != null);
    try testing.expect(std.mem.indexOf(u8, text, "device     ok (primary), v2 gen 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "matches set_config") != null);
    try testing.expect(std.mem.indexOf(u8, text, "usage      80 MiB / 400 MiB (20.0%), 20/100 block(s) referenced (25 ref(s))") != null);
    try testing.expect(std.mem.indexOf(u8, text, "live       used 12, free 3, virgin 85, capacity 100 block(s) (ordinal 0)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "UNREACHABLE (CannotStat)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "FRESH SUPPLY LATCHED (ENOSPC)") != null);
    try testing.expect(std.mem.indexOf(u8, text, "retired (not probed)") != null);
}
