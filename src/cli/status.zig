//! `squeezefs status sqmeta://<path>[,<path>…]|<mountpoint>` (charter §8):
//! one block per metadata volume the URI names (its superblock, newest
//! ledger record, reference census and client registrations), one block per
//! data volume member 0's `set_config` records (its device's superblock
//! copies judged against the record, its references summed over every
//! metadata volume, and on a mountpoint its live allocator row), and the
//! set's block last (the set config, the warnings, the live daemon, the
//! summary of both kinds). Every block speaks the ONE grammar of "The
//! report" below. Read O_DIRECT through the io pool without the writer
//! guard (a read-only snapshot beside a live daemon is legal: both
//! superblock copies and every ledger slot are whole-sector, checksummed
//! units; the control tree is read at the newest CHECKPOINT — a verb's
//! record committed since and not yet checkpointed is in the journal, which
//! a status never replays); the census reads every slot tree of each
//! member's forest (records and distinct blocks per volume — the pack
//! census the smoke reads, the C8 oracle's durable half). A mountpoint
//! target resolves through the live mount's `.config` (`stats_cli.md` §7
//! Q8: the META path, never a cache directory). Also the preflight
//! classifier `format` shares. Linux only.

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
const alloc_ext = @import("../meta/alloc_ext.zig");
const data_superblock = @import("../data/data_superblock.zig");
const set_config = @import("../data/set_config.zig");
const dir_place = @import("../meta/routing/dir_place.zig");
const uring_fs = @import("../io/uring_fs.zig");
const derive = @import("../core/derive.zig");
const target_mod = @import("target.zig");
const guard = @import("../meta/guard.zig");
const json_scan = @import("../core/json_scan.zig");
const fuzzkit = @import("../core/fuzzkit.zig");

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

/// The durable heap-bitmap population of a v5 volume, in bytes: the newest
/// valid slot of every page (A/B by generation), bits over the extent count
/// (`status`'s metadata usage, `df`'s heap column).
pub fn heapUsedBytes(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock) ClassifyError!u64 {
    const mode = uring_fs.registerMetaDevice(gpa, env, path) catch return error.DeviceRefused;
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = path, .mode = mode, .ledger_base = sb.root_ledger.start, .bitmap_base = sb.alloc_bitmap.start };
    const total = sb.totalExtents();
    const pages = alloc_ext.bitmapPagesFor(total);
    const region = try dev.readRange(gpa, sb.alloc_bitmap.start, @intCast(alloc_ext.bitmapRegionLen(total)));
    defer gpa.free(region);
    var set_bits: u64 = 0;
    var page: u64 = 0;
    while (page < pages) : (page += 1) {
        var best: ?alloc_ext.DecodedPage = null;
        for ([_]u8{ 0, 1 }) |slot| {
            const off: usize = @intCast(alloc_ext.pageSlotOffset(page, slot));
            const decoded = alloc_ext.decodeBitmapPage(region[off..], @intCast(page)) catch continue;
            if (best == null or decoded.generation > best.?.generation) best = decoded;
        }
        const b = best orelse continue;
        // Only the bits inside the extent count (the last page's tail is padding).
        const first_bit = page * alloc_ext.page_bits;
        const bits_here: usize = @intCast(@min(alloc_ext.page_bits, total -| first_bit));
        var i: usize = 0;
        while (i < bits_here) : (i += 1) {
            if (b.bits[i / @bitSizeOf(u8)] & (@as(u8, 1) << @intCast(i % @bitSizeOf(u8))) != 0) set_bits += 1;
        }
    }
    return set_bits * sb.node_size;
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
/// Distinct `(vol_tag, block_idx)` set shared across every MDT in a multi-MDT
/// census so a CoW-shared block referenced from two metadata volumes is counted
/// once instead of once per MDT.
pub const VolBlock = struct { vol_tag: u64, block_idx: u64 };
pub const SeenBlocks = std.AutoHashMapUnmanaged(VolBlock, void);

pub fn readRefCensus(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock, rec: *const ledger.LedgerRecord, cfg: *const set_config.Config, out: *std.ArrayList(VolCensus)) ClassifyError!void {
    return readRefCensusWithSeen(gpa, io, env, pool, path, sb, rec, cfg, null, out);
}

pub fn readRefCensusWithSeen(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, path: []const u8, sb: superblock.Superblock, rec: *const ledger.LedgerRecord, cfg: *const set_config.Config, seen: ?*SeenBlocks, out: *std.ArrayList(VolCensus)) ClassifyError!void {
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
            if (last_block == null or last_block.? != b) {
                if (seen) |sb_set| {
                    const gop = try sb_set.getOrPut(gpa, .{ .vol_tag = d.vol_tag, .block_idx = b });
                    if (!gop.found_existing) census.blocks += 1;
                } else {
                    census.blocks += 1;
                }
            }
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

// ---------------------------------------------------------------------------
// The report: three sections of one shape — the metadata volumes, the data
// volumes, the set. A section opens at the left margin with its totals
// (`metadata volumes (MDT): …`, `data volumes (OST): …`, `volume set: …`).
// A volume is an entry, `  mdt N  <uuid> [<state>] <path>` and
// `  ost N  vol-… [<state>] <path>`, its facts on detail lines in the
// entry column (nine spaces, the key padded to 11); the set's own facts sit
// in the section column (two spaces, the key padded to 11). Fields are
// separated by `, `; anomalies are UPPERCASE (DEGRADED, MISMATCH, BLANK,
// UNREADABLE, …). The closing `summary:` line judges the whole set.
// ---------------------------------------------------------------------------

/// A section fact's lead: two spaces, the key padded to the column.
fn sectionField(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    try w.print("  {s:<11}", .{name});
}

/// An entry fact's lead: under the entry's id, the key padded to the column.
fn entryField(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    try w.print("         {s:<11}", .{name});
}

/// An entry's lead, `  mdt 0  ` / `  ost 12 `: nine columns wide.
fn entryHead(w: *Io.Writer, kind: []const u8, index: usize) Io.Writer.Error!void {
    try w.print("  {s} {d:<3}", .{ kind, index });
}

/// `n / d` as a percentage with one decimal, rounded half up (`0.0%` when
/// `d` is 0).
fn writePct(w: *Io.Writer, n: u64, d: u64) Io.Writer.Error!void {
    const tenths: u64 = if (d == 0) 0 else (n *| 1000 +| d / 2) / d;
    try w.print("{d}.{d}%", .{ tenths / 10, tenths % 10 });
}

/// `U MiB / C MiB (P%)`: every usage figure, both kinds and both sections.
fn writeUsage(w: *Io.Writer, used_bytes: u64, capacity_bytes: u64) Io.Writer.Error!void {
    try w.print("{d} MiB / {d} MiB (", .{ used_bytes >> 20, capacity_bytes >> 20 });
    try writePct(w, used_bytes, capacity_bytes);
    try w.writeByte(')');
}

/// The `device` line's verdict on which superblock copy answered, both kinds.
fn copyVerdict(from_backup: bool) []const u8 {
    return if (from_backup) "DEGRADED (DUR-5 tail copy: sector 0 unreadable)" else "ok (primary)";
}

/// The census note on a `refs` or `usage` line.
fn writeMovingNote(w: *Io.Writer, slots_moving: u32) Io.Writer.Error!void {
    if (slots_moving != 0) try w.print(" — {d} slot(s) a live holder moved past its page under the read are not counted", .{slots_moving});
}

/// A metadata volume's registrations as `guard.gate.clients` answered.
pub const ClientsRead = union(enum) {
    rows: []const guard.claim.Registration,
    unreadable: anyerror,
};

/// One metadata volume as the report reads it.
pub const MetaEntry = struct {
    path: []const u8,
    snap: Snapshot,
    rec: ?ledger.LedgerRecord = null,
    /// The durable heap-bitmap population (`heapUsedBytes`); null unread.
    heap_used: ?u64 = null,
    census: []const VolCensus = &.{},
    clients: ?ClientsRead = null,
    mounted: bool = false,

    /// A formatted volume with a valid ledger record.
    pub fn isHealthy(self: MetaEntry) bool {
        return self.snap.prior == .formatted and self.rec != null;
    }
};

/// One metadata volume's entry (public so the tests read it from a buffer).
pub fn writeMetaEntry(w: *Io.Writer, index: usize, e: MetaEntry) Io.Writer.Error!void {
    try entryHead(w, "mdt", index);
    const sb = switch (e.snap.prior) {
        .formatted => e.snap.sb.?,
        .blank => {
            try w.print("(no superblock) [not formatted] {s}\n", .{e.path});
            try entryField(w, "device");
            return w.writeAll("BLANK (zeroed superblock) — run `squeezefs format` first\n");
        },
        .legacy => |v| {
            try w.print("(no superblock) [legacy] {s}\n", .{e.path});
            try entryField(w, "device");
            return w.print("LEGACY (a pre-v{d} format, version {d}, which this binary does not mount) — reformat required\n", .{ superblock.version_v5, v });
        },
        .refused => |reason| {
            try w.print("(no superblock) [refused] {s}\n", .{e.path});
            try entryField(w, "device");
            return w.print("REFUSED ({s})\n", .{reason});
        },
        .foreign => |hit| {
            try w.print("(no superblock) [foreign] {s}\n", .{e.path});
            try entryField(w, "device");
            return w.print("FOREIGN ({f}) — `squeezefs format` refuses it without --force\n", .{hit});
        },
    };
    try writeUuid(w, sb.uuid);
    try w.print(" [{s}] {s}\n", .{ if (e.mounted) "mounted" else "not mounted", e.path });

    try entryField(w, "device");
    try w.print("{s}, v{d}, {d} MiB ({d} B), node {d} B, {s}, features 0x{x} ro 0x{x}\n", .{ copyVerdict(e.snap.slot == .backup), superblock.version_v5, sb.volume_len >> 20, sb.volume_len, sb.node_size, if (sb.symmetricPlaneStamped()) "symmetric" else "unsupported (no SYMMETRIC_PLANE)", sb.features_incompat, sb.features_ro });

    try entryField(w, "identity");
    try w.writeAll("set ");
    try writeUuid(w, sb.set_uuid);
    if (e.rec) |r| try w.print(", member {d} of {d}, set epoch {d}", .{ r.membership_stamp.member_position, r.membership_stamp.member_count, r.membership_stamp.set_epoch });
    try w.print(", hash_seed 0x{x}\n", .{sb.hash_seed});

    try entryField(w, "layout");
    try w.print("journal {d} B at {d}, ledger {d} B at {d}, bitmap {d} B at {d}, heap {d} extent(s) ({d} B) at {d}\n", .{ sb.journal.len, sb.journal.start, sb.root_ledger.len, sb.root_ledger.start, sb.alloc_bitmap.len, sb.alloc_bitmap.start, sb.totalExtents(), sb.heap.len, sb.heap.start });

    if (e.heap_used) |used| {
        try entryField(w, "usage");
        try writeUsage(w, used, sb.heap.len);
        try w.print(", {d}/{d} extent(s) in use", .{ used / sb.node_size, sb.totalExtents() });
        if (e.rec) |r| try w.print(", next_ino {d} ({d} inode(s) minted)", .{ r.next_ino, r.next_ino -| 2 });
        try w.writeByte('\n');
    }

    try entryField(w, "ledger");
    const r = e.rec orelse return w.print("NONE valid in any of the 32 slots — corruption (a v{d} superblock always has one)\n", .{superblock.version_v5});
    try w.print("seq {d} (slot {d}), journal tail {d}, bitmap generation {d}, node_seq watermark {d}\n", .{ r.seq, r.slotIndex(), r.journal_tail_seq, r.alloc_bitmap_generation, r.node_seq_watermark });

    try entryField(w, "roots");
    for (r.tree_roots, 0..) |t, i| try w.print("{s}{t}@{d}/{d}", .{ if (i == 0) "" else ", ", t.id, t.node_addr, t.node_seq });
    try w.writeByte('\n');

    for (e.census) |vc| {
        try entryField(w, "refs");
        try w.print("vol-{x:0>16}: {d} reference(s) over {d} block(s)", .{ vc.vol_tag, vc.references, vc.blocks });
        try writeMovingNote(w, vc.slots_moving);
        try w.writeByte('\n');
    }

    if (e.clients) |c| switch (c) {
        .rows => |rows| {
            if (rows.len == 0) {
                try entryField(w, "clients");
                try w.writeAll("none registered\n");
            }
            for (rows) |cr| {
                try entryField(w, "clients");
                try w.print("{t} {x:0>16}, pid {d}, {s}, age {d}s\n", .{ cr.kind, cr.id, cr.pid, cr.state.name(), cr.age_s });
            }
        },
        .unreadable => |err| {
            try entryField(w, "clients");
            try w.print("UNREADABLE ({s})\n", .{@errorName(err)});
        },
    };
}

/// The metadata volumes, summed.
pub const MetaTotals = struct {
    members: usize = 0,
    healthy: usize = 0,
    mounted: usize = 0,
    heap_used: u64 = 0,
    heap_bytes: u64 = 0,
    inodes_minted: u64 = 0,
    set_uuid: ?[16]u8 = null,
    set_uuid_mismatch: bool = false,
    expected_members: ?u16 = null,
    set_epoch: ?u64 = null,

    pub fn of(entries: []const MetaEntry) MetaTotals {
        var t: MetaTotals = .{ .members = entries.len };
        for (entries) |e| {
            if (e.mounted) t.mounted += 1;
            const sb = e.snap.sb orelse continue;
            if (t.set_uuid) |first| {
                if (!std.mem.eql(u8, &first, &sb.set_uuid)) t.set_uuid_mismatch = true;
            } else t.set_uuid = sb.set_uuid;
            if (e.heap_used) |used| {
                t.heap_used +|= used;
                t.heap_bytes +|= sb.heap.len;
            }
            const r = e.rec orelse continue;
            t.healthy += 1;
            t.inodes_minted +|= r.next_ino -| 2;
            if (t.expected_members == null) t.expected_members = r.membership_stamp.member_count;
            if (t.set_epoch == null) t.set_epoch = r.membership_stamp.set_epoch;
        }
        return t;
    }
};

/// The metadata section (public so the tests read it from a buffer).
pub fn writeMetaSection(w: *Io.Writer, entries: []const MetaEntry) Io.Writer.Error!void {
    const t = MetaTotals.of(entries);
    try w.print("metadata volumes (MDT): {d}/{d} healthy, ", .{ t.healthy, t.members });
    try writeUsage(w, t.heap_used, t.heap_bytes);
    try w.print(" heap used, {d}/{d} mounted, {d} inode(s) minted\n", .{ t.mounted, t.members, t.inodes_minted });
    if (t.set_uuid_mismatch) {
        try sectionField(w, "warning");
        try w.writeAll("set uuid MISMATCH across the metadata volumes\n");
    }
    if (t.expected_members) |want| if (want != t.members) {
        try sectionField(w, "warning");
        try w.print("the URI names {d} metadata volume(s), the ledger records a {d}-member set\n", .{ t.members, want });
    };
    for (entries, 0..) |e, i| try writeMetaEntry(w, i, e);
}

/// What reading one data volume's superblock copies found.
pub const DataProbe = union(enum) {
    retired,
    ok: struct {
        sb: data_superblock.DataSuperblock,
        slot: data_superblock.Slot,
        generation: u64,
        identity_mismatch: bool,
        mismatch_detail: []const u8,
    },
    blank,
    foreign: foreign_signature.Hit,
    refused: []const u8,
    unreadable: ClassifyError,
};

/// One data volume's live allocator row, off `<mountpoint>/.stats`.
pub const LiveDataStats = struct {
    ordinal: u64,
    used_blocks: u64,
    free_blocks: u64,
    virgin_blocks: u64,
    capacity_blocks: u64,
    fresh_supply_latched: bool,
};

/// One data volume: its `set_config` record, what its device says, its
/// references summed over every metadata volume's census, and (on a
/// mountpoint target) the live allocator's row.
pub const DataEntry = struct {
    vol: set_config.DataVolume,
    probe: DataProbe,
    references: u64 = 0,
    blocks: u64 = 0,
    slots_moving: u32 = 0,
    live: ?LiveDataStats = null,

    /// The device is the volume `set_config` names (a tail-copy read
    /// included: DEGRADED is reported, but the volume serves).
    pub fn isHealthy(self: DataEntry) bool {
        return switch (self.probe) {
            .ok => |o| !o.identity_mismatch,
            else => false,
        };
    }
};

/// One data volume's row out of a mount's `.stats` document.
pub fn parseLiveDataStats(stats_text: []const u8, vol_tag: u64) ?LiveDataStats {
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

/// Read both superblock copies of one data volume through `pool` and
/// judge its identity against `cfg`'s record of it.
pub fn probeDataVolume(gpa: std.mem.Allocator, env: *const std.process.Environ.Map, pool: *uring_fs.Pool, cfg: *const set_config.Config, vol: set_config.DataVolume, set_uuid: ?[16]u8, reason_buf: []u8) DataProbe {
    if (vol.state == .retired) return .retired;
    const volume_len = device_loader.volumeLength(vol.uri) catch |e| return .{ .unreadable = e };
    const mode = uring_fs.registerDataDevice(gpa, env, vol.uri) catch return .{ .unreadable = error.DeviceRefused };
    var dev: device_loader.DeviceLoader = .{ .gpa = gpa, .pool = pool, .path = vol.uri, .mode = mode, .ledger_base = 0, .bitmap_base = 0 };
    const sector0 = dev.readRange(gpa, 0, data_superblock.sector_len) catch |e| return .{ .unreadable = e };
    defer gpa.free(sector0);
    const backup: ?[]u8 = if (data_superblock.backupOffsetFor(volume_len)) |off|
        (dev.readRange(gpa, off, data_superblock.sector_len) catch |e| return .{ .unreadable = e })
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
        .blank => if (probeForeign(gpa, &dev, volume_len) catch null) |hit| .{ .foreign = hit } else .blank,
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
                w.print("the device is vol-{x:0>16}", .{sb.vol_tag}) catch {};
            }
            if (!std.mem.eql(u8, &sb.device_uuid, &vol.device_uuid)) {
                sep(&w, &mismatch);
                w.writeAll("device uuid") catch {};
            }
            if (!std.mem.eql(u8, &sb.set_uuid, &(set_uuid orelse cfg.set_uuid))) {
                sep(&w, &mismatch);
                w.writeAll("set uuid") catch {};
            }
            if (sb.block_size != cfg.block_size or sb.chunk_size != cfg.chunk_size or sb.compression != cfg.compression or sb.encryption != cfg.encryption) {
                sep(&w, &mismatch);
                w.writeAll("geometry or transform") catch {};
            }
            if (sb.volume_len != vol.volume_len) {
                sep(&w, &mismatch);
                w.print("volume length {d} B (the record says {d} B)", .{ sb.volume_len, vol.volume_len }) catch {};
            }
            break :blk .{ .ok = .{ .sb = sb, .slot = classified.slot, .generation = gen, .identity_mismatch = mismatch, .mismatch_detail = w.buffered() } };
        },
    };
}

/// One data volume's entry (public so the tests read it from a buffer).
pub fn writeDataEntry(w: *Io.Writer, index: usize, block_size: u64, e: DataEntry) Io.Writer.Error!void {
    const v = e.vol;
    try entryHead(w, "ost", index);
    try w.print("vol-{x:0>16} [{s}] {s}\n", .{ v.vol_tag, v.state.name(), if (v.uri.len == 0) "(no uri)" else v.uri });

    try entryField(w, "device");
    switch (e.probe) {
        .retired => return w.writeAll("retired (the record is kept; the device is not read)\n"),
        .blank => try w.print("BLANK (zeroed superblock) — set_config expects vol-{x:0>16} here\n", .{v.vol_tag}),
        .foreign => |hit| try w.print("FOREIGN ({f}) — set_config expects vol-{x:0>16} here\n", .{ hit, v.vol_tag }),
        .refused => |why| try w.print("REFUSED ({s})\n", .{why}),
        .unreadable => |err| try w.print("UNREADABLE ({s})\n", .{@errorName(err)}),
        .ok => |o| {
            try w.print("{s}, v{d} gen {d}, {d} MiB ({d} B), block {d} B, chunk {d} B, compression {t}, encryption {s}\n", .{ copyVerdict(o.slot == .backup), data_superblock.version_v2, o.generation, o.sb.volume_len / derive.MiB, o.sb.volume_len, o.sb.block_size, o.sb.chunk_size, o.sb.compression, o.sb.encryption.name() });
            try entryField(w, "identity");
            try w.writeAll("device ");
            try writeUuid(w, o.sb.device_uuid);
            try w.writeAll(", set ");
            try writeUuid(w, o.sb.set_uuid);
            if (o.identity_mismatch) try w.print(", MISMATCH with set_config ({s})\n", .{o.mismatch_detail}) else try w.writeAll(", matches set_config\n");
        },
    }

    if (v.fabric) |f| {
        try entryField(w, "fabric");
        try f.writeText(w);
        try w.writeByte('\n');
    }

    try entryField(w, "usage");
    try writeUsage(w, e.blocks *| block_size, v.capacity_blocks *| block_size);
    try w.print(", {d}/{d} block(s) referenced ({d} ref(s))", .{ e.blocks, v.capacity_blocks, e.references });
    try writeMovingNote(w, e.slots_moving);
    try w.writeByte('\n');

    if (e.live) |lv| {
        try entryField(w, "live");
        try w.print("used {d}, free {d}, virgin {d}, capacity {d} block(s) (ordinal {d})", .{ lv.used_blocks, lv.free_blocks, lv.virgin_blocks, lv.capacity_blocks, lv.ordinal });
        if (lv.fresh_supply_latched) try w.writeAll(" — FRESH SUPPLY LATCHED (ENOSPC)");
        try w.writeByte('\n');
    }
}

/// The data volumes, summed: health over the active and draining ones;
/// capacity and use over every volume that still holds blocks.
pub const DataTotals = struct {
    counted: usize = 0,
    healthy: usize = 0,
    disabled: usize = 0,
    retired: usize = 0,
    used_blocks: u64 = 0,
    capacity_blocks: u64 = 0,
    references: u64 = 0,

    pub fn of(entries: []const DataEntry) DataTotals {
        var t: DataTotals = .{};
        for (entries) |e| switch (e.vol.state) {
            .active, .draining, .disabled => {
                if (e.vol.state == .disabled) t.disabled += 1 else {
                    t.counted += 1;
                    if (e.isHealthy()) t.healthy += 1;
                }
                t.used_blocks +|= e.blocks;
                t.capacity_blocks +|= e.vol.capacity_blocks;
                t.references +|= e.references;
            },
            .retired => t.retired += 1,
        };
        return t;
    }
};

/// The data section (public so the tests read it from a buffer). `cfg` null:
/// the set config was not read, so the data volumes are not known.
pub fn writeDataSection(w: *Io.Writer, cfg: ?*const set_config.Config, entries: []const DataEntry) Io.Writer.Error!void {
    const c = cfg orelse return w.writeAll("data volumes (OST): unknown (the set config was not read)\n");
    if (entries.len == 0) return w.writeAll("data volumes (OST): none\n");
    const t = DataTotals.of(entries);
    try w.print("data volumes (OST): {d}/{d} healthy, ", .{ t.healthy, t.counted });
    try writeUsage(w, t.used_blocks *| c.block_size, t.capacity_blocks *| c.block_size);
    try w.print(" used, {d}/{d} block(s) ({d} ref(s))", .{ t.used_blocks, t.capacity_blocks, t.references });
    if (t.disabled != 0) try w.print(", {d} disabled", .{t.disabled});
    if (t.retired != 0) try w.print(", {d} retired", .{t.retired});
    try w.writeByte('\n');
    for (entries, 0..) |e, i| try writeDataEntry(w, i, c.block_size, e);
}

/// What the set section knows of `set_config` (read on member 0 only).
pub const ConfigView = union(enum) {
    config: *const set_config.Config,
    /// Member 0's control tree holds no record.
    absent,
    refused: []const u8,
    /// Member 0 is not among the volumes the URI names.
    elsewhere,

    fn configured(self: ConfigView) ?*const set_config.Config {
        return if (self == .config) self.config else null;
    }
};

/// A mountpoint target's live daemon: its `.stats` document (null when
/// unreadable).
pub const MountView = struct {
    mountpoint: []const u8,
    stats: ?[]const u8,
};

/// Upper bound on a mount's `.stats` JSON document (well above the ~few KiB emitted).
const max_stats_bytes: usize = 16 << 20;

fn readMountStats(gpa: std.mem.Allocator, io: Io, mountpoint: []const u8) ?[]u8 {
    const path = std.fmt.allocPrint(gpa, "{s}/.stats", .{mountpoint}) catch return null;
    defer gpa.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_stats_bytes)) catch null;
}

/// The set section (public so the tests read it from a buffer): the set's
/// identity, its config, and on a mountpoint the live daemon — the
/// `.stats` headline, read by key name, and the holder's `df` rule
/// (charter §5.5: used = the bitmap population minus this writer's own
/// unconsumed grant window; absent on a `-o ro` reader mount, where both
/// gauges read 0).
pub fn writeSetSection(w: *Io.Writer, meta: MetaTotals, cfg: ConfigView, mount: ?MountView) Io.Writer.Error!void {
    try w.writeAll("volume set: ");
    if (meta.set_uuid) |u| try writeUuid(w, u) else try w.writeAll("(unknown)");
    if (meta.expected_members) |n| try w.print(", {d}-member", .{n});
    if (meta.set_epoch) |e| try w.print(", set epoch {d}", .{e});
    try w.writeByte('\n');

    try sectionField(w, "config");
    switch (cfg) {
        .config => |c| {
            try c.writeSettings(w, ", ");
            if (c.lifecycleDiverged()) try w.writeAll(", VOLUME_LIFECYCLE: the set has diverged from its birth state");
            try w.writeByte('\n');
        },
        .absent => try w.writeAll("NONE (member 0's control tree holds no set_config record — a volume that predates it: reformat)\n"),
        .refused => |why| try w.print("REFUSED ({s})\n", .{why}),
        .elsewhere => try w.writeAll("on member 0, which this URI does not name\n"),
    }

    const m = mount orelse return;
    try sectionField(w, "live");
    const text = m.stats orelse return w.print("{s}: .stats UNREADABLE\n", .{m.mountpoint});
    try w.print("{s}: daemon pid {d}, fuse_ops {d}, in flight {d}, invariant_tripwires {d}, volume_failed {}, live inodes {d}, stats payload {d} B\n", .{
        m.mountpoint,
        json_scan.number(text, "pid") orelse 0,
        json_scan.number(text, "fuse_ops") orelse 0,
        json_scan.number(text, "fuse_ops_inflight") orelse 0,
        json_scan.number(text, "invariant_tripwires") orelse 0,
        json_scan.boolean(text, "volume_failed") orelse false,
        json_scan.number(text, "live_inodes") orelse 0,
        text.len,
    });
    const missing = json_scan.string(text, "file_locks_missing") orelse "";
    if (missing.len != 0) {
        try sectionField(w, "locks");
        try w.print("flock/fcntl fail with ENOLCK: {s}\n", .{missing});
    } else if ((json_scan.number(text, "fuse_ttl_law_peered") orelse 0) != 0) {
        try sectionField(w, "locks");
        try w.writeAll("flock/fcntl exclude within this mount only, never across nodes\n");
    }
    const population = json_scan.number(text, "data_alloc_bitmap_population") orelse 0;
    if (population != 0) {
        const window = json_scan.number(text, "block_grant_window_remaining") orelse 0;
        try sectionField(w, "alloc");
        try w.print("bitmap population {d} block(s), own grant window {d} ⇒ df used {d} block(s)\n", .{ population, window, population -| window });
    }
}

/// The closing line: the whole set's verdict in both kinds.
pub fn writeSummary(w: *Io.Writer, meta: MetaTotals, cfg: ?*const set_config.Config, data: []const DataEntry) Io.Writer.Error!void {
    try w.print("summary: {d}/{d} metadata volume(s) healthy, {d}/{d} mounted", .{ meta.healthy, meta.members, meta.mounted, meta.members });
    const c = cfg orelse return w.writeAll("; data volumes unknown\n");
    if (data.len == 0) return w.writeAll("; no data volumes\n");
    const t = DataTotals.of(data);
    try w.print("; {d}/{d} data volume(s) healthy, ", .{ t.healthy, t.counted });
    try writePct(w, t.used_blocks, t.capacity_blocks);
    try w.print(" used ({d} MiB / {d} MiB)\n", .{ (t.used_blocks *| c.block_size) >> 20, (t.capacity_blocks *| c.block_size) >> 20 });
}

pub fn run(p: cli.Process, s: args.Status) u8 {
    var resolved = target_mod.resolve(p.gpa, p.io, s.target) catch |e| {
        target_mod.writeRefusal(p.stderr, "status", s.target, e) catch {};
        return cli.exit_failed;
    };
    defer resolved.deinit(p.gpa);
    var members: [uri.MAX_MEMBERS][]const u8 = undefined;
    var udiag: uri.Refusal = undefined;
    const meta = uri.parse(.meta, resolved.meta_uri, &members, &udiag) catch {
        p.stderr.print("squeezefs status: {f}\n", .{udiag}) catch {};
        return cli.exit_usage;
    };
    const pool = uring_fs.Pool.init(p.gpa, uring_fs.Config.resolve(p.env, derive.facts())) catch |e| {
        p.stderr.print("squeezefs status: io pool init failed ({s})\n", .{@errorName(e)}) catch {};
        return cli.exit_failed;
    };
    defer pool.deinit();
    const gpa = p.gpa;

    // Everything the entries borrow lives until the report is written.
    const Owned = struct {
        reason_buf: [512]u8 = undefined,
        cfg_reason: [512]u8 = undefined,
        cfg: ?SetConfigRead = null,
        census: std.ArrayList(VolCensus) = .empty,
        client_rows: ?[]guard.claim.Registration = null,
    };
    const metas = gpa.alloc(MetaEntry, meta.paths.len) catch return outOfMemory(p);
    defer gpa.free(metas);
    const owned = gpa.alloc(Owned, meta.paths.len) catch return outOfMemory(p);
    defer gpa.free(owned);
    var probed: usize = 0;
    defer for (metas[0..probed], owned[0..probed]) |*e, *o| {
        if (e.rec) |*r| r.deinit(gpa);
        if (o.cfg) |*c| switch (c.*) {
            .config => |*conf| conf.deinit(gpa),
            else => {},
        };
        o.census.deinit(gpa);
        if (o.client_rows) |cr| gpa.free(cr);
    };

    // 1. Every metadata volume: superblock, ledger, heap, member 0's
    //    set_config, the registrations.
    var cfg: ConfigView = .elsewhere;
    for (meta.paths, metas, owned, 0..) |path, *e, *o, i| {
        o.* = .{};
        e.* = .{ .path = path, .snap = undefined };
        e.snap = classify(gpa, p.env, pool, path, &o.reason_buf) catch |err| {
            p.stderr.print("squeezefs status: cannot read {s}: {s}\n", .{ path, @errorName(err) }) catch {};
            return cli.exit_failed;
        };
        probed = i + 1;
        e.mounted = writerGuardHeld(p.io, path);
        const sb = e.snap.sb orelse continue;
        e.heap_used = heapUsedBytes(gpa, p.env, pool, path, sb) catch null;
        if (guard.gate.clients(gpa, p.io, p.env, pool, path, null)) |cr| {
            o.client_rows = cr;
            e.clients = .{ .rows = cr };
        } else |err| e.clients = .{ .unreadable = err };
        e.rec = newestLedger(gpa, p.env, pool, path, sb) catch |err| {
            p.stderr.print("squeezefs status: cannot read the ledger of {s}: {s}\n", .{ path, @errorName(err) }) catch {};
            return cli.exit_failed;
        };
        const r = if (e.rec) |*rr| rr else continue;
        if (r.membership_stamp.member_position != 0) continue;
        o.cfg = readSetConfig(gpa, p.io, p.env, pool, path, sb, r, &o.cfg_reason) catch |err| {
            p.stderr.print("squeezefs status: cannot read the control tree of {s}: {s}\n", .{ path, @errorName(err) }) catch {};
            return cli.exit_failed;
        };
        const read = &o.cfg.?;
        cfg = switch (read.*) {
            .config => |*c| .{ .config = c },
            .absent => .absent,
            .refused => |why| .{ .refused = why },
        };
    }
    const configured = cfg.configured();

    // 2. Every data volume `set_config` records: each metadata volume's
    //    census summed into it, its device read and judged, its live row.
    const live_stats: ?[]u8 = if (resolved.via_mount) readMountStats(gpa, p.io, s.target) else null;
    defer if (live_stats) |ls| gpa.free(ls);
    const records: []const set_config.DataVolume = if (configured) |c| c.data else &.{};
    const datas = gpa.alloc(DataEntry, records.len) catch return outOfMemory(p);
    defer gpa.free(datas);
    const reason_bufs = gpa.alloc([512]u8, records.len) catch return outOfMemory(p);
    defer gpa.free(reason_bufs);
    for (records, datas) |dv, *d| d.* = .{ .vol = dv, .probe = .retired, .live = if (live_stats) |ls| parseLiveDataStats(ls, dv.vol_tag) else null };
    var seen_blocks: SeenBlocks = .empty;
    defer seen_blocks.deinit(gpa);
    if (configured) |c| for (metas, owned) |*e, *o| {
        if (records.len == 0) break;
        const sb = e.snap.sb orelse continue;
        const r = if (e.rec) |*rr| rr else continue;
        readRefCensusWithSeen(gpa, p.io, p.env, pool, e.path, sb, r, c, &seen_blocks, &o.census) catch |err| {
            p.stderr.print("squeezefs status: cannot read the reference census of {s}: {s}\n", .{ e.path, @errorName(err) }) catch {};
            return cli.exit_failed;
        };
        e.census = o.census.items;
        for (o.census.items) |vc| for (datas) |*d| if (d.vol.vol_tag == vc.vol_tag) {
            d.references +|= vc.references;
            d.blocks +|= vc.blocks;
            d.slots_moving +|= vc.slots_moving;
            break;
        };
    };
    const totals = MetaTotals.of(metas);
    for (datas, reason_bufs) |*d, *rb| d.probe = probeDataVolume(gpa, p.env, pool, configured.?, d.vol, totals.set_uuid, rb);

    // 3. The report: the metadata section, the data section, the set, the verdict.
    const w = p.stdout;
    writeMetaSection(w, metas) catch return cli.exit_failed;
    if (totals.healthy > 0) {
        w.writeByte('\n') catch return cli.exit_failed;
        writeDataSection(w, configured, datas) catch return cli.exit_failed;
        w.writeByte('\n') catch return cli.exit_failed;
        writeSetSection(w, totals, cfg, if (resolved.via_mount) .{ .mountpoint = s.target, .stats = live_stats } else null) catch return cli.exit_failed;
    }
    writeSummary(w, totals, configured, datas) catch return cli.exit_failed;
    w.flush() catch {};
    const data = DataTotals.of(datas);
    return if (totals.healthy == totals.members and !totals.set_uuid_mismatch and data.healthy == data.counted) cli.exit_ok else cli.exit_failed;
}

fn outOfMemory(p: cli.Process) u8 {
    p.stderr.writeAll("squeezefs status: out of memory\n") catch {};
    return cli.exit_failed;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Every line of a report is a section header (left margin), a section fact
/// (two spaces, the key padded to 11), an entry (`  mdt N  ` / `  ost N  `),
/// an entry fact (nine spaces, the key padded to 11), the `summary:` line,
/// or the blank line between sections.
fn expectShape(text: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0 or line[0] != ' ') continue;
        const ok = if (std.mem.startsWith(u8, line, "  mdt ") or std.mem.startsWith(u8, line, "  ost "))
            line.len > 9 and line[8] == ' ' and line[9] != ' '
        else if (std.mem.startsWith(u8, line, "         "))
            line.len > 20 and line[9] != ' ' and line[19] == ' ' and line[20] != ' '
        else
            line.len > 13 and line[2] != ' ' and line[12] == ' ' and line[13] != ' ';
        if (!ok) {
            std.debug.print("\n--- off-shape line: '{s}' ---\n", .{line});
            return error.TestOffShape;
        }
    }
}

const fixture_registration: guard.claim.Registration = .{ .kind = .writer, .id = 0x3de3064f0b38c743, .pid = 4242, .boot_id = @splat(0), .hostname_hash = 0, .heartbeat_ts_s = 0, .age_s = 6, .state = .live };

test "the metadata section: totals over its entries; a formatted entry's device, identity, layout, usage, ledger, roots, refs and clients under its id; every other device one entry naming why" {
    const sb = superblock.testFixture();
    var roots = [_]ledger.TreeRoot{ .{ .id = .control, .node_addr = sb.heap.start, .node_seq = 7 }, .{ .id = .native_slot, .node_addr = sb.heap.start + sb.node_size, .node_seq = 8 } };
    const rec = ledger.bootstrapRecord(&roots, 42, 9, ledger.MembershipStamp.oneMember(sb.set_uuid));
    const rows = [_]guard.claim.Registration{fixture_registration};
    const entries = [_]MetaEntry{
        .{ .path = "/dev/m0", .snap = .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, .rec = rec, .heap_used = 3 * sb.node_size, .census = &.{.{ .vol_tag = 0xfeed, .references = 3, .blocks = 2, .slots_moving = 1 }}, .clients = .{ .rows = &rows }, .mounted = true },
        .{ .path = "/dev/m1", .snap = .{ .prior = .blank, .sb = null, .slot = .primary, .volume_len = 1 << 20 } },
    };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeMetaSection(&out.writer, &entries);
    const text = out.written();
    try expectShape(text);
    const want_head = try std.fmt.allocPrint(testing.allocator, "metadata volumes (MDT): 1/2 healthy, {d} MiB / {d} MiB (", .{ (3 * sb.node_size) >> 20, sb.heap.len >> 20 });
    defer testing.allocator.free(want_head);
    try testing.expect(std.mem.startsWith(u8, text, want_head));
    try testing.expect(std.mem.indexOf(u8, text, " heap used, 1/2 mounted, 40 inode(s) minted\n  warning    the URI names 2 metadata volume(s), the ledger records a 1-member set\n  mdt 0  ") != null);
    try testing.expect(std.mem.indexOf(u8, text, " [mounted] /dev/m0\n         device     ok (primary), v5, ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n         identity   set ") != null);
    try testing.expect(std.mem.indexOf(u8, text, ", member 0 of 1, set epoch ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n         layout     journal ") != null);
    try testing.expect(std.mem.indexOf(u8, text, ", 3/") != null);
    try testing.expect(std.mem.indexOf(u8, text, " extent(s) in use, next_ino 42 (40 inode(s) minted)\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n         roots      control@") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n         refs       vol-000000000000feed: 3 reference(s) over 2 block(s) — 1 slot(s) a live holder moved past its page under the read are not counted\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n         clients    writer 3de3064f0b38c743, pid 4242, live, age 6s\n") != null);
    try testing.expect(std.mem.endsWith(u8, text, "  mdt 1  (no superblock) [not formatted] /dev/m1\n         device     BLANK (zeroed superblock) — run `squeezefs format` first\n"));
    out.clearRetainingCapacity();

    // A tail-copy read, a missing ledger and unreadable registrations keep the shape.
    try writeMetaEntry(&out.writer, 0, .{ .path = "/dev/m0", .snap = .{ .prior = .formatted, .sb = sb, .slot = .backup, .volume_len = sb.volume_len }, .clients = .{ .unreadable = error.DeviceRefused } });
    try expectShape(out.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), "device     DEGRADED (DUR-5 tail copy: sector 0 unreadable), v5, ") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\n         ledger     NONE valid in any of the 32 slots") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "         roots") == null);
}

test "the writer-guard probe reads false on a path nobody locks and on a missing path" {
    try testing.expect(!writerGuardHeld(testing.io, "/build/tmp/does-not-exist-status"));
    try testing.expect(!writerGuardHeld(testing.io, "/proc/self/status"));
}

test "the data section: totals over its entries; a healthy device's device, identity, usage and live row under its id; a mismatch, a tail-copy read and every device that is not ours named on the device line; the live .stats row parsed by tag" {
    const sample_stats =
        \\{"pid":123,"volumes":[{"vol_tag":"vol-000000000000feed","ordinal":0,"used_blocks":12,"free_blocks":3,"virgin_blocks":85,"capacity_blocks":100,"fresh_supply_latched":false},{"vol_tag":"vol-000000000000beef","ordinal":1,"used_blocks":100,"free_blocks":0,"virgin_blocks":0,"capacity_blocks":100,"fresh_supply_latched":true}]}
    ;
    const lv0 = parseLiveDataStats(sample_stats, 0xfeed).?;
    try testing.expectEqual(@as(u64, 0), lv0.ordinal);
    try testing.expectEqual(@as(u64, 12), lv0.used_blocks);
    try testing.expect(!lv0.fresh_supply_latched);
    const lv1 = parseLiveDataStats(sample_stats, 0xbeef).?;
    try testing.expectEqual(@as(u64, 1), lv1.ordinal);
    try testing.expect(lv1.fresh_supply_latched);
    try testing.expectEqual(@as(?LiveDataStats, null), parseLiveDataStats(sample_stats, 0xdead));

    const set_uuid: [16]u8 = @splat(0xaa);
    const vols = [_]set_config.DataVolume{
        .{ .vol_tag = 0xfeed, .state = .active, .device_uuid = @splat(0x11), .added_ts = 0, .capacity_blocks = 100, .volume_len = 408 << 20, .uri = "/dev/data0" },
        .{ .vol_tag = 0xbeef, .state = .active, .device_uuid = @splat(0x22), .added_ts = 0, .capacity_blocks = 100, .volume_len = 408 << 20, .uri = "/dev/data1" },
    };
    var conf = try set_config.birth(testing.allocator, set_uuid, .{ .compression = .none, .block_size = 4 << 20 }, null, &vols, dir_place.DEFAULT_DEPTH);
    defer conf.deinit(testing.allocator);
    const dsb: data_superblock.DataSuperblock = .{ .block_size = 4 << 20, .chunk_size = 4 << 20, .compression = .none, .encryption = .none, .volume_len = 408 << 20, .vol_tag = 0xfeed, .set_uuid = set_uuid, .device_uuid = @splat(0x11), .features_incompat = 0 };
    const retired: set_config.DataVolume = .{ .vol_tag = 0xdead, .state = .retired, .device_uuid = @splat(0x33), .added_ts = 0, .capacity_blocks = 100, .volume_len = 408 << 20, .uri = "" };
    const entries = [_]DataEntry{
        .{ .vol = vols[0], .probe = .{ .ok = .{ .sb = dsb, .slot = .primary, .generation = 1, .identity_mismatch = false, .mismatch_detail = "" } }, .references = 25, .blocks = 20, .live = lv0 },
        .{ .vol = vols[1], .probe = .{ .unreadable = error.CannotStat }, .live = lv1 },
        .{ .vol = retired, .probe = .retired },
    };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeDataSection(&out.writer, &conf, &entries);
    try expectShape(out.written());
    try testing.expectEqualStrings(
        \\data volumes (OST): 1/2 healthy, 80 MiB / 800 MiB (10.0%) used, 20/200 block(s) (25 ref(s)), 1 retired
        \\  ost 0  vol-000000000000feed [active] /dev/data0
        \\         device     ok (primary), v2 gen 1, 408 MiB (427819008 B), block 4194304 B, chunk 4194304 B, compression none, encryption none
        \\         identity   device 11111111-1111-1111-1111-111111111111, set aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa, matches set_config
        \\         usage      80 MiB / 400 MiB (20.0%), 20/100 block(s) referenced (25 ref(s))
        \\         live       used 12, free 3, virgin 85, capacity 100 block(s) (ordinal 0)
        \\  ost 1  vol-000000000000beef [active] /dev/data1
        \\         device     UNREADABLE (CannotStat)
        \\         usage      0 MiB / 400 MiB (0.0%), 0/100 block(s) referenced (0 ref(s))
        \\         live       used 100, free 0, virgin 0, capacity 100 block(s) (ordinal 1) — FRESH SUPPLY LATCHED (ENOSPC)
        \\  ost 2  vol-000000000000dead [retired] (no uri)
        \\         device     retired (the record is kept; the device is not read)
        \\
    , out.written());
    out.clearRetainingCapacity();

    var bad = entries[0];
    bad.probe.ok.identity_mismatch = true;
    bad.probe.ok.mismatch_detail = "device uuid";
    bad.probe.ok.slot = .backup;
    try writeDataEntry(&out.writer, 0, 4 << 20, bad);
    try expectShape(out.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), "device     DEGRADED (DUR-5 tail copy: sector 0 unreadable), v2 gen 1, ") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), ", MISMATCH with set_config (device uuid)\n") != null);
    out.clearRetainingCapacity();

    for ([_]struct { probe: DataProbe, want: []const u8 }{
        .{ .probe = .blank, .want = "device     BLANK (zeroed superblock) — set_config expects vol-000000000000feed here\n" },
        .{ .probe = .{ .refused = "bad magic" }, .want = "device     REFUSED (bad magic)\n" },
    }) |c| {
        bad.probe = c.probe;
        try writeDataEntry(&out.writer, 0, 4 << 20, bad);
        try testing.expect(std.mem.indexOf(u8, out.written(), c.want) != null);
        out.clearRetainingCapacity();
    }

    try writeDataSection(&out.writer, &conf, &.{});
    try testing.expectEqualStrings("data volumes (OST): none\n", out.written());
    out.clearRetainingCapacity();
    try writeDataSection(&out.writer, null, &.{});
    try testing.expectEqualStrings("data volumes (OST): unknown (the set config was not read)\n", out.written());
}

test "the set section and the summary: identity, the config (present, absent, refused, on an unnamed member 0) and the live daemon in the section column; the summary judges both kinds" {
    const set_uuid: [16]u8 = @splat(0xaa);
    const vols = [_]set_config.DataVolume{.{ .vol_tag = 0xfeed, .state = .active, .device_uuid = @splat(1), .added_ts = 0, .capacity_blocks = 100, .volume_len = 1 << 30, .uri = "/dev/d0" }};
    var conf = try set_config.birth(testing.allocator, set_uuid, .{ .compression = .none, .block_size = 1 << 20 }, null, &vols, dir_place.DEFAULT_DEPTH);
    defer conf.deinit(testing.allocator);
    const meta: MetaTotals = .{ .members = 2, .healthy = 2, .mounted = 1, .set_uuid = set_uuid, .expected_members = 2, .set_epoch = 1 };
    const stats =
        \\{"pid":77,"fuse_ops":5,"fuse_ops_inflight":0,"invariant_tripwires":0,"volume_failed":false,"live_inodes":3,"data_alloc_bitmap_population":21,"block_grant_window_remaining":1}
    ;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSetSection(&out.writer, meta, .{ .config = &conf }, .{ .mountpoint = "/mnt/sqz", .stats = stats });
    const text = out.written();
    try expectShape(text);
    try testing.expect(std.mem.startsWith(u8, text, "volume set: aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa, 2-member, set epoch 1\n  config     generation "));
    try testing.expect(std.mem.indexOf(u8, text, ", block 1048576 B, ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  live       /mnt/sqz: daemon pid 77, fuse_ops 5, ") != null);
    try testing.expect(std.mem.endsWith(u8, text, "\n  alloc      bitmap population 21 block(s), own grant window 1 ⇒ df used 20 block(s)\n"));
    // An isolated mount prints no lock line; a peered one names the
    // exclusion flock/fcntl do not give across nodes.
    try testing.expect(std.mem.indexOf(u8, text, "\n  locks ") == null);
    out.clearRetainingCapacity();
    try writeSetSection(&out.writer, meta, .absent, .{ .mountpoint = "/mnt/sqz", .stats = "{\"pid\":77,\"fuse_ttl_law_peered\":1}" });
    try expectShape(out.written());
    try testing.expect(std.mem.endsWith(u8, out.written(), "\n  locks      flock/fcntl exclude within this mount only, never across nodes\n"));
    out.clearRetainingCapacity();
    // One that cannot serve locks says that instead, peered or not.
    try writeSetSection(&out.writer, meta, .absent, .{ .mountpoint = "/mnt/sqz", .stats = "{\"pid\":77,\"fuse_ttl_law_peered\":1,\"file_locks_missing\":\"no BTF\"}" });
    try testing.expect(std.mem.endsWith(u8, out.written(), "\n  locks      flock/fcntl fail with ENOLCK: no BTF\n"));
    out.clearRetainingCapacity();

    for ([_]struct { cfg: ConfigView, want: []const u8 }{
        .{ .cfg = .absent, .want = "\n  config     NONE (member 0's control tree holds no set_config record" },
        .{ .cfg = .{ .refused = "bad magic" }, .want = "\n  config     REFUSED (bad magic)\n" },
        .{ .cfg = .elsewhere, .want = "\n  config     on member 0, which this URI does not name\n" },
    }) |v| {
        try writeSetSection(&out.writer, meta, v.cfg, .{ .mountpoint = "/mnt/sqz", .stats = null });
        try expectShape(out.written());
        try testing.expect(std.mem.indexOf(u8, out.written(), v.want) != null);
        try testing.expect(std.mem.endsWith(u8, out.written(), "\n  live       /mnt/sqz: .stats UNREADABLE\n"));
        out.clearRetainingCapacity();
    }

    const dsb: data_superblock.DataSuperblock = .{ .block_size = 1 << 20, .chunk_size = 1 << 20, .compression = .none, .encryption = .none, .volume_len = 1 << 30, .vol_tag = 0xfeed, .set_uuid = set_uuid, .device_uuid = @splat(1), .features_incompat = 0 };
    const datas = [_]DataEntry{.{ .vol = vols[0], .probe = .{ .ok = .{ .sb = dsb, .slot = .primary, .generation = 1, .identity_mismatch = false, .mismatch_detail = "" } }, .blocks = 25 }};
    try writeSummary(&out.writer, meta, &conf, &datas);
    try testing.expectEqualStrings("summary: 2/2 metadata volume(s) healthy, 1/2 mounted; 1/1 data volume(s) healthy, 25.0% used (25 MiB / 100 MiB)\n", out.written());
    out.clearRetainingCapacity();
    try writeSummary(&out.writer, meta, &conf, &.{});
    try testing.expectEqualStrings("summary: 2/2 metadata volume(s) healthy, 1/2 mounted; no data volumes\n", out.written());
    out.clearRetainingCapacity();
    try writeSummary(&out.writer, meta, null, &.{});
    try testing.expectEqualStrings("summary: 2/2 metadata volume(s) healthy, 1/2 mounted; data volumes unknown\n", out.written());
}

fn parseLiveDataStatsFuzz(_: void, smith: *std.testing.Smith) !void {
    const vol_tag = smith.value(u64);
    var buf: [1024]u8 = undefined;
    const len = smith.slice(&buf);
    _ = parseLiveDataStats(buf[0..len], vol_tag);
    _ = parseLiveDataStats(buf[0..len], 0xfeed);
}

test "fuzz: parseLiveDataStats is total on arbitrary .stats JSON" {
    try fuzzkit.fuzz({}, parseLiveDataStatsFuzz, .{ .corpus = &.{
        fuzzkit.slice("{\"data_volumes\":[{\"vol_tag\":\"vol-000000000000feed\",\"ordinal\":0,\"used_blocks\":12,\"free_blocks\":88,\"virgin_blocks\":80,\"capacity_blocks\":100,\"fresh_supply_latched\":false}]}"),
        fuzzkit.slice("{\"vol_tag\":\"vol-000000000000feed\""),
    } });
}
