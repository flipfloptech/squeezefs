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

// ---------------------------------------------------------------------------
// The report: ONE grammar for every block — a metadata volume, a data volume,
// the set. A header `<label>: <what it is>, <qualifiers>`; key lines, two
// spaces then the key padded to the column, fields separated by `; `; and a
// closing `summary: <kind>, …` line. One blank line between blocks, the set
// block last. Anomalies are UPPERCASE (MOUNTED, DEGRADED, MISMATCH,
// UNREADABLE, …). A device that holds no volume of ours is ONE line naming
// why, whichever kind it was meant to be.
// ---------------------------------------------------------------------------

/// A key line's lead: two spaces, the key padded to the column.
fn field(w: *Io.Writer, name: []const u8) Io.Writer.Error!void {
    try w.print("  {s:<11}", .{name});
}

/// `n / d` as a percentage with one decimal, rounded half up (`0.0%` when
/// `d` is 0).
fn writePct(w: *Io.Writer, n: u64, d: u64) Io.Writer.Error!void {
    const tenths: u64 = if (d == 0) 0 else (n *| 1000 +| d / 2) / d;
    try w.print("{d}.{d}%", .{ tenths / 10, tenths % 10 });
}

/// Every volume's size, both kinds: `N MiB (N B)`.
fn writeSize(w: *Io.Writer, bytes: u64) Io.Writer.Error!void {
    try w.print("{d} MiB ({d} B)", .{ bytes >> 20, bytes });
}

/// The header qualifier of a volume read from its tail copy, both kinds.
const dur5_note = ", DEGRADED: read from the DUR-5 tail copy (sector 0 is unreadable)";

/// The census note on a `refs` or `usage` line.
fn writeMovingNote(w: *Io.Writer, slots_moving: u32) Io.Writer.Error!void {
    if (slots_moving != 0) try w.print(" — {d} slot(s) a live holder moved past its page under the read are not counted", .{slots_moving});
}

/// A metadata volume's registrations as `guard.gate.clients` answered.
pub const ClientsRead = union(enum) {
    rows: []const guard.claim.Registration,
    unreadable: anyerror,
};

/// One metadata volume's block (public so the tests read it from a buffer).
pub fn writeMetaBlock(w: *Io.Writer, label: []const u8, snap: Snapshot, rec: ?ledger.LedgerRecord, census: []const VolCensus, clients: ?ClientsRead, mounted: bool) Io.Writer.Error!void {
    switch (snap.prior) {
        .blank => return w.print("{s}: not formatted (zeroed superblock) — run `squeezefs format` first\n", .{label}),
        .legacy => |v| return w.print("{s}: a pre-v{d} squeezefs format (version {d}), which this binary does not mount — reformat required\n", .{ label, superblock.version_v5, v }),
        .refused => |reason| return w.print("{s}: superblock refused: {s}\n", .{ label, reason }),
        .foreign => |hit| return w.print("{s}: not formatted as SqueezeFS, but carries {f} — `squeezefs format` refuses it without --force\n", .{ label, hit }),
        .formatted => {},
    }
    const sb = snap.sb.?;
    try w.print("{s}: SqueezeFS metadata volume, format v{d}", .{ label, superblock.version_v5 });
    if (rec) |r| try w.print(", member {d} of {d}", .{ r.membership_stamp.member_position, r.membership_stamp.member_count });
    try w.writeAll(if (sb.symmetricPlaneStamped()) ", symmetric" else ", single-writer");
    if (snap.slot == .backup) try w.writeAll(dur5_note);
    try w.writeByte('\n');

    try field(w, "volume");
    try writeSize(w, sb.volume_len);
    try w.print("; node {d} B; journal {d} B at {d}; ledger {d} B at {d}; bitmap {d} B at {d}; heap {d} extents ({d} B) at {d}; features 0x{x} ro 0x{x}\n", .{ sb.node_size, sb.journal.len, sb.journal.start, sb.root_ledger.len, sb.root_ledger.start, sb.alloc_bitmap.len, sb.alloc_bitmap.start, sb.totalExtents(), sb.heap.len, sb.heap.start, sb.features_incompat, sb.features_ro });

    try field(w, "identity");
    try w.writeAll("uuid ");
    try writeUuid(w, sb.uuid);
    try w.writeAll("; set ");
    try writeUuid(w, sb.set_uuid);
    try w.print("; hash_seed 0x{x}\n", .{sb.hash_seed});

    try field(w, "ledger");
    if (rec) |r| {
        try w.print("seq {d} (slot {d}); journal tail {d}; next_ino {d}; bitmap generation {d}; node_seq watermark {d}; set epoch {d}; roots", .{ r.seq, r.slotIndex(), r.journal_tail_seq, r.next_ino, r.alloc_bitmap_generation, r.node_seq_watermark, r.membership_stamp.set_epoch });
        for (r.tree_roots) |t| try w.print(" {t}@{d}/{d}", .{ t.id, t.node_addr, t.node_seq });
        try w.writeByte('\n');
    } else try w.print("NONE valid in any of the 32 slots — corruption (a v{d} superblock always has one)\n", .{superblock.version_v5});

    for (census) |vc| {
        try field(w, "refs");
        try w.print("vol-{x:0>16}: {d} reference(s) over {d} block(s)", .{ vc.vol_tag, vc.references, vc.blocks });
        try writeMovingNote(w, vc.slots_moving);
        try w.writeByte('\n');
    }

    if (clients) |c| switch (c) {
        .rows => |rows| {
            if (rows.len == 0) {
                try field(w, "clients");
                try w.writeAll("none registered\n");
            }
            for (rows) |r| {
                try field(w, "clients");
                try w.print("{t} {x:0>16}; pid {d}; {s}; age {d}s\n", .{ r.kind, r.id, r.pid, r.state.name(), r.age_s });
            }
        },
        .unreadable => |e| {
            try field(w, "clients");
            try w.print("UNREADABLE ({s})\n", .{@errorName(e)});
        },
    };

    const mount_word = if (mounted) "MOUNTED by a live daemon (writer guard held)" else "not mounted";
    if (rec) |r| {
        try w.print("summary: metadata v{d}, {d} MiB, checkpoint seq {d}, {d} inode(s) minted, {s}\n", .{ superblock.version_v5, sb.volume_len >> 20, r.seq, r.next_ino -| 2, mount_word });
    } else {
        try w.print("summary: metadata v{d}, {d} MiB, LEDGER MISSING, {s}\n", .{ superblock.version_v5, sb.volume_len >> 20, mount_word });
    }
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
pub const DataVolumeRow = struct {
    vol: set_config.DataVolume,
    probe: DataProbe,
    references: u64 = 0,
    blocks: u64 = 0,
    slots_moving: u32 = 0,
    live: ?LiveDataStats = null,

    /// The device is the volume `set_config` names (a tail-copy read
    /// included: DEGRADED is reported, but the volume serves).
    pub fn isHealthy(self: DataVolumeRow) bool {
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

/// A data volume's label: its uri as `sqdata://` (the scheme `format` takes).
fn writeDataLabel(w: *Io.Writer, v: set_config.DataVolume) Io.Writer.Error!void {
    if (v.uri.len == 0) try w.writeAll("(retired; no uri)") else try w.print("sqdata://{s}", .{v.uri});
}

/// One data volume's block (public so the tests read it from a buffer).
pub fn writeDataBlock(w: *Io.Writer, block_size: u64, row: DataVolumeRow) Io.Writer.Error!void {
    const v = row.vol;
    try writeDataLabel(w, v);
    const o = switch (row.probe) {
        .retired => return w.print(": SqueezeFS data volume vol-{x:0>16}, retired — the record is kept; the device is not read\n", .{v.vol_tag}),
        .blank => return w.print(": not formatted (zeroed superblock) — set_config names vol-{x:0>16} ({s}) here\n", .{ v.vol_tag, v.state.name() }),
        .foreign => |hit| return w.print(": not formatted as SqueezeFS, but carries {f} — set_config names vol-{x:0>16} ({s}) here\n", .{ hit, v.vol_tag, v.state.name() }),
        .refused => |why| return w.print(": superblock refused: {s} — set_config names vol-{x:0>16} ({s}) here\n", .{ why, v.vol_tag, v.state.name() }),
        .unreadable => |e| return w.print(": UNREADABLE ({s}) — set_config names vol-{x:0>16} ({s}) here\n", .{ @errorName(e), v.vol_tag, v.state.name() }),
        .ok => |ok| ok,
    };
    try w.print(": SqueezeFS data volume vol-{x:0>16}, format v{d}, {s}", .{ v.vol_tag, data_superblock.version_v2, v.state.name() });
    if (o.slot == .backup) try w.writeAll(dur5_note);
    try w.writeByte('\n');

    try field(w, "volume");
    try writeSize(w, o.sb.volume_len);
    try w.print("; block {d} B; chunk {d} B; compression {t}; encryption {s}; generation {d}\n", .{ o.sb.block_size, o.sb.chunk_size, o.sb.compression, o.sb.encryption.name(), o.generation });

    try field(w, "identity");
    try w.writeAll("device ");
    try writeUuid(w, o.sb.device_uuid);
    try w.writeAll("; set ");
    try writeUuid(w, o.sb.set_uuid);
    if (o.identity_mismatch) try w.print("; MISMATCH with set_config: {s}\n", .{o.mismatch_detail}) else try w.writeAll("; matches set_config\n");

    if (v.fabric) |f| {
        try field(w, "fabric");
        try f.writeText(w);
        try w.writeByte('\n');
    }

    try field(w, "usage");
    try w.print("{d} reference(s) over {d} of {d} block(s); {d} MiB of {d} MiB (", .{ row.references, row.blocks, v.capacity_blocks, (row.blocks *| block_size) >> 20, (v.capacity_blocks *| block_size) >> 20 });
    try writePct(w, row.blocks, v.capacity_blocks);
    try w.writeByte(')');
    try writeMovingNote(w, row.slots_moving);
    try w.writeByte('\n');

    if (row.live) |lv| {
        try field(w, "live");
        try w.print("used {d}; free {d}; virgin {d}; capacity {d} block(s); ordinal {d}", .{ lv.used_blocks, lv.free_blocks, lv.virgin_blocks, lv.capacity_blocks, lv.ordinal });
        if (lv.fresh_supply_latched) try w.writeAll("; FRESH SUPPLY LATCHED (ENOSPC)");
        try w.writeByte('\n');
    }

    try w.print("summary: data v{d}, {d} MiB, {d} of {d} block(s) used (", .{ data_superblock.version_v2, o.sb.volume_len >> 20, row.blocks, v.capacity_blocks });
    try writePct(w, row.blocks, v.capacity_blocks);
    try w.writeAll(if (o.identity_mismatch) "), UNHEALTHY (identity mismatch)\n" else if (o.slot == .backup) "), DEGRADED (sector 0 unreadable)\n" else "), healthy\n");
}

/// What the set block knows of `set_config` (read on member 0 only).
pub const ConfigView = union(enum) {
    config: *const set_config.Config,
    /// Member 0's control tree holds no record.
    absent,
    refused: []const u8,
    /// Member 0 is not among the volumes the URI names.
    elsewhere,
};

/// The metadata volumes, summed.
pub const SetSummary = struct {
    members: usize = 0,
    formatted: usize = 0,
    mounted: usize = 0,
    total_bytes: u64 = 0,
    inodes_minted: u64 = 0,
    set_uuid: ?[16]u8 = null,
    set_uuid_mismatch: bool = false,
    expected_members: ?u16 = null,
    set_epoch: ?u64 = null,
};

/// The data volumes, summed: health over the active and draining ones;
/// capacity and use over every volume that still holds blocks.
const DataTotals = struct {
    counted: usize = 0,
    healthy: usize = 0,
    disabled: usize = 0,
    retired: usize = 0,
    used_blocks: u64 = 0,
    capacity_blocks: u64 = 0,

    fn of(rows: []const DataVolumeRow) DataTotals {
        var t: DataTotals = .{};
        for (rows) |r| switch (r.vol.state) {
            .active, .draining, .disabled => {
                if (r.vol.state == .disabled) t.disabled += 1 else {
                    t.counted += 1;
                    if (r.isHealthy()) t.healthy += 1;
                }
                t.used_blocks +|= r.blocks;
                t.capacity_blocks +|= r.vol.capacity_blocks;
            },
            .retired => t.retired += 1,
        };
        return t;
    }
};

/// A mountpoint target's live daemon: its `.stats` document (null when
/// unreadable).
pub const MountView = struct {
    mountpoint: []const u8,
    stats: ?[]const u8,
};

fn readMountStats(gpa: std.mem.Allocator, io: Io, mountpoint: []const u8) ?[]u8 {
    const path = std.fmt.allocPrint(gpa, "{s}/.stats", .{mountpoint}) catch return null;
    defer gpa.free(path);
    return Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(16 << 20)) catch null;
}

/// The live daemon's lines: the `.stats` headline, read by key name, and
/// the holder's `df` rule (charter §5.5: used = the bitmap population minus
/// this writer's own unconsumed grant window; absent on a `--single-writer`
/// mount, where both gauges read 0).
fn writeLiveLines(w: *Io.Writer, m: MountView) Io.Writer.Error!void {
    try field(w, "live");
    const text = m.stats orelse return w.print("{s}: .stats UNREADABLE\n", .{m.mountpoint});
    try w.print("{s}: daemon pid {d}; fuse_ops {d}; in flight {d}; invariant_tripwires {d}; volume_failed {}; live inodes {d}; stats payload {d} B\n", .{
        m.mountpoint,
        json_scan.number(text, "pid") orelse 0,
        json_scan.number(text, "fuse_ops") orelse 0,
        json_scan.number(text, "fuse_ops_inflight") orelse 0,
        json_scan.number(text, "invariant_tripwires") orelse 0,
        json_scan.boolean(text, "volume_failed") orelse false,
        json_scan.number(text, "live_inodes") orelse 0,
        text.len,
    });
    const population = json_scan.number(text, "data_alloc_bitmap_population") orelse 0;
    if (population != 0) {
        const window = json_scan.number(text, "block_grant_window_remaining") orelse 0;
        try field(w, "alloc");
        try w.print("bitmap population {d} block(s); own grant window {d} ⇒ df used {d} block(s)\n", .{ population, window, population -| window });
    }
}

/// The set's block, last (public so the tests read it from a buffer).
pub fn writeSetBlock(w: *Io.Writer, label: []const u8, sum: SetSummary, cfg: ConfigView, rows: []const DataVolumeRow, mount: ?MountView) Io.Writer.Error!void {
    try w.print("{s}: SqueezeFS volume set, {d} metadata volume(s)", .{ label, sum.members });
    if (cfg == .config) try w.print(", {d} data volume(s)", .{cfg.config.data.len});
    try w.writeByte('\n');

    if (sum.set_uuid) |u| {
        try field(w, "identity");
        try w.writeAll("set ");
        try writeUuid(w, u);
        if (sum.expected_members) |n| try w.print("; {d}-member set", .{n});
        if (sum.set_epoch) |e| try w.print("; set epoch {d}", .{e});
        try w.writeByte('\n');
    }

    try field(w, "config");
    switch (cfg) {
        .config => |c| {
            try c.writeSettings(w);
            if (c.lifecycleDiverged()) try w.writeAll("; VOLUME_LIFECYCLE: the set has diverged from its birth state");
            try w.writeByte('\n');
        },
        .absent => try w.writeAll("NONE — member 0's control tree holds no set_config record (a volume that predates it: reformat)\n"),
        .refused => |why| try w.print("REFUSED: {s}\n", .{why}),
        .elsewhere => try w.writeAll("on member 0, which this URI does not name\n"),
    }

    if (sum.set_uuid_mismatch) {
        try field(w, "warning");
        try w.writeAll("set uuid MISMATCH across the metadata volumes\n");
    }
    if (sum.expected_members) |want| if (want != sum.members) {
        try field(w, "warning");
        try w.print("the URI names {d} metadata volume(s); the ledger records a {d}-member set\n", .{ sum.members, want });
    };

    if (mount) |m| try writeLiveLines(w, m);

    try w.print("summary: set, metadata {d}/{d} formatted, {d} MiB, {d} inode(s) minted, {d}/{d} mounted", .{ sum.formatted, sum.members, sum.total_bytes >> 20, sum.inodes_minted, sum.mounted, sum.members });
    switch (cfg) {
        .config => |c| if (c.data.len == 0) try w.writeAll("; data none") else {
            const t = DataTotals.of(rows);
            try w.print("; data {d}/{d} healthy, {d} of {d} block(s) used (", .{ t.healthy, t.counted, t.used_blocks, t.capacity_blocks });
            try writePct(w, t.used_blocks, t.capacity_blocks);
            try w.print("), {d} MiB of {d} MiB", .{ (t.used_blocks *| c.block_size) >> 20, (t.capacity_blocks *| c.block_size) >> 20 });
            if (t.disabled != 0) try w.print(", {d} disabled", .{t.disabled});
            if (t.retired != 0) try w.print(", {d} retired", .{t.retired});
        },
        else => try w.writeAll("; data unknown (set_config unread)"),
    }
    try w.writeByte('\n');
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

    // 1. Every metadata volume: superblock, ledger, and member 0's set_config.
    var sum: SetSummary = .{ .members = meta.paths.len };
    var cfg: ConfigView = .elsewhere;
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
        const sb = m.snap.sb orelse continue;
        sum.formatted += 1;
        sum.total_bytes +|= sb.volume_len;
        if (sum.set_uuid) |first| {
            if (!std.mem.eql(u8, &first, &sb.set_uuid)) sum.set_uuid_mismatch = true;
        } else sum.set_uuid = sb.set_uuid;
        m.rec = newestLedger(p.gpa, p.env, pool, path, sb) catch |e| {
            p.stderr.print("squeezefs status: cannot read the ledger of {s}: {s}\n", .{ path, @errorName(e) }) catch {};
            return cli.exit_failed;
        };
        const r = if (m.rec) |*rr| rr else continue;
        sum.inodes_minted +|= r.next_ino -| 2;
        if (sum.expected_members == null) sum.expected_members = r.membership_stamp.member_count;
        if (sum.set_epoch == null) sum.set_epoch = r.membership_stamp.set_epoch;
        if (r.membership_stamp.member_position != 0) continue;
        m.cfg = readSetConfig(p.gpa, p.io, p.env, pool, path, sb, r, &m.cfg_reason) catch |e| {
            p.stderr.print("squeezefs status: cannot read the control tree of {s}: {s}\n", .{ path, @errorName(e) }) catch {};
            return cli.exit_failed;
        };
        const read = &m.cfg.?;
        cfg = switch (read.*) {
            .config => |*c| .{ .config = c },
            .absent => .absent,
            .refused => |why| .{ .refused = why },
        };
    }

    const live_stats: ?[]u8 = if (resolved.via_mount and sum.formatted > 0) readMountStats(p.gpa, p.io, s.target) else null;
    defer if (live_stats) |ls| p.gpa.free(ls);

    const records: []const set_config.DataVolume = if (cfg == .config) cfg.config.data else &.{};
    const rows = p.gpa.alloc(DataVolumeRow, records.len) catch {
        p.stderr.writeAll("squeezefs status: out of memory\n") catch {};
        return cli.exit_failed;
    };
    defer p.gpa.free(rows);
    for (records, rows) |dv, *row| row.* = .{ .vol = dv, .probe = .retired, .live = if (live_stats) |ls| parseLiveDataStats(ls, dv.vol_tag) else null };
    const reason_bufs = p.gpa.alloc([512]u8, records.len) catch {
        p.stderr.writeAll("squeezefs status: out of memory\n") catch {};
        return cli.exit_failed;
    };
    defer p.gpa.free(reason_bufs);

    // 2. A block per metadata volume, its census summed into the data rows.
    for (probes, 0..) |*m, i| {
        if (i != 0) p.stdout.writeByte('\n') catch return cli.exit_failed;
        const label = std.fmt.allocPrint(p.gpa, "sqmeta://{s}", .{m.path}) catch return cli.exit_failed;
        defer p.gpa.free(label);
        var census: std.ArrayList(VolCensus) = .empty;
        defer census.deinit(p.gpa);
        if (m.snap.sb) |sb| if (m.rec) |*r| if (cfg == .config and records.len > 0) {
            readRefCensus(p.gpa, p.io, p.env, pool, m.path, sb, r, cfg.config, &census) catch |e| {
                p.stderr.print("squeezefs status: cannot read the reference census of {s}: {s}\n", .{ m.path, @errorName(e) }) catch {};
                return cli.exit_failed;
            };
            for (census.items) |vc| for (rows) |*row| if (row.vol.vol_tag == vc.vol_tag) {
                row.references +|= vc.references;
                row.blocks +|= vc.blocks;
                row.slots_moving +|= vc.slots_moving;
                break;
            };
        };
        // The registrations (the claim holder under the ONE staleness law).
        var client_rows: ?[]guard.claim.Registration = null;
        defer if (client_rows) |cr| p.gpa.free(cr);
        var clients: ?ClientsRead = null;
        if (m.snap.prior == .formatted) {
            if (guard.gate.clients(p.gpa, p.io, p.env, pool, m.path, null)) |cr| {
                client_rows = cr;
                clients = .{ .rows = cr };
            } else |e| clients = .{ .unreadable = e };
        }
        writeMetaBlock(p.stdout, label, m.snap, m.rec, census.items, clients, m.mounted) catch return cli.exit_failed;
    }

    // 3. A block per data volume: its device read and judged.
    var data_healthy = true;
    for (rows, reason_bufs) |*row, *rb| {
        row.probe = probeDataVolume(p.gpa, p.env, pool, cfg.config, row.vol, sum.set_uuid, rb);
        if ((row.vol.state == .active or row.vol.state == .draining) and !row.isHealthy()) data_healthy = false;
        p.stdout.writeByte('\n') catch return cli.exit_failed;
        writeDataBlock(p.stdout, cfg.config.block_size, row.*) catch return cli.exit_failed;
    }

    // 4. The set, last.
    if (sum.formatted > 0) {
        p.stdout.writeByte('\n') catch return cli.exit_failed;
        const mount: ?MountView = if (resolved.via_mount) .{ .mountpoint = s.target, .stats = live_stats } else null;
        writeSetBlock(p.stdout, meta_uri, sum, cfg, rows, mount) catch return cli.exit_failed;
    }
    p.stdout.flush() catch {};
    return if (sum.formatted == sum.members and !sum.set_uuid_mismatch and data_healthy) cli.exit_ok else cli.exit_failed;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// Every line of a report is a header (`<label>: …`), a key line (two
/// spaces, the key padded to the column, a value), a `summary:` line, or
/// the blank line between blocks.
fn expectGrammar(text: []const u8) !void {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "summary: ")) continue;
        if (line[0] != ' ') {
            try testing.expect(std.mem.indexOf(u8, line, ": ") != null);
            continue;
        }
        const ok = line.len > 13 and std.mem.startsWith(u8, line, "  ") and line[2] != ' ' and line[13] != ' ' and line[12] == ' ';
        if (!ok) {
            std.debug.print("\n--- off-grammar line: '{s}' ---\n", .{line});
            return error.TestOffGrammar;
        }
    }
}

const fixture_registration: guard.claim.Registration = .{ .kind = .writer, .id = 0x3de3064f0b38c743, .pid = 4242, .boot_id = @splat(0), .hostname_hash = 0, .heartbeat_ts_s = 0, .age_s = 6, .state = .live };

test "the metadata block: a device that is not ours is one line; a formatted volume prints volume, identity, ledger, refs and clients in the key column, then its summary" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeMetaBlock(&out.writer, "sqmeta:///x", .{ .prior = .blank, .sb = null, .slot = .primary, .volume_len = 1 << 20 }, null, &.{}, null, false);
    try testing.expectEqualStrings("sqmeta:///x: not formatted (zeroed superblock) — run `squeezefs format` first\n", out.written());
    out.clearRetainingCapacity();

    const sb = superblock.testFixture();
    var roots = [_]ledger.TreeRoot{ .{ .id = .control, .node_addr = sb.heap.start, .node_seq = 7 }, .{ .id = .native_slot, .node_addr = sb.heap.start + sb.node_size, .node_seq = 8 } };
    const rec = ledger.bootstrapRecord(&roots, 42, 9, ledger.MembershipStamp.oneMember(sb.set_uuid));
    const rows = [_]guard.claim.Registration{fixture_registration};
    try writeMetaBlock(&out.writer, "sqmeta:///x", .{ .prior = .formatted, .sb = sb, .slot = .primary, .volume_len = sb.volume_len }, rec, &.{.{ .vol_tag = 0xfeed, .references = 3, .blocks = 2, .slots_moving = 1 }}, .{ .rows = &rows }, true);
    const text = out.written();
    try expectGrammar(text);
    try testing.expect(std.mem.startsWith(u8, text, "sqmeta:///x: SqueezeFS metadata volume, format v5, member 0 of 1, "));
    try testing.expect(std.mem.indexOf(u8, text, "\n  volume     ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  identity   uuid ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "; next_ino 42; ") != null);
    try testing.expect(std.mem.indexOf(u8, text, " control@") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  refs       vol-000000000000feed: 3 reference(s) over 2 block(s) — 1 slot(s) a live holder moved past its page under the read are not counted\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  clients    writer 3de3064f0b38c743; pid 4242; live; age 6s\n") != null);
    // The clients sit inside the block: the summary closes it.
    const want_summary = try std.fmt.allocPrint(testing.allocator, "\nsummary: metadata v5, {d} MiB, checkpoint seq {d}, 40 inode(s) minted, MOUNTED by a live daemon (writer guard held)\n", .{ sb.volume_len >> 20, rec.seq });
    defer testing.allocator.free(want_summary);
    try testing.expect(std.mem.endsWith(u8, text, want_summary));
    out.clearRetainingCapacity();

    // A missing ledger and unreadable registrations stay in the grammar.
    try writeMetaBlock(&out.writer, "sqmeta:///x", .{ .prior = .formatted, .sb = sb, .slot = .backup, .volume_len = sb.volume_len }, null, &.{}, .{ .unreadable = error.DeviceRefused }, false);
    try expectGrammar(out.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), dur5_note) != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\n  ledger     NONE valid in any of the 32 slots") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\n  clients    UNREADABLE (DeviceRefused)\n") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "summary: metadata v5, ") != null and std.mem.endsWith(u8, out.written(), ", LEDGER MISSING, not mounted\n"));
}

test "the writer-guard probe reads false on a path nobody locks and on a missing path" {
    try testing.expect(!writerGuardHeld(testing.io, "/build/tmp/does-not-exist-status"));
    try testing.expect(!writerGuardHeld(testing.io, "/proc/self/status"));
}

test "the data volume block: a healthy device in the key column with its live row; a mismatch, a tail-copy read and every device that is not ours named the metadata block's way; the live .stats row parsed by tag" {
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

    const dsb: data_superblock.DataSuperblock = .{ .block_size = 4 << 20, .chunk_size = 4 << 20, .compression = .none, .encryption = .none, .volume_len = 408 << 20, .vol_tag = 0xfeed, .set_uuid = @splat(0xaa), .device_uuid = @splat(0x11), .features_incompat = 0 };
    const vol: set_config.DataVolume = .{ .vol_tag = 0xfeed, .state = .active, .device_uuid = @splat(0x11), .added_ts = 0, .capacity_blocks = 100, .volume_len = 408 << 20, .uri = "/dev/data0" };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();

    var row: DataVolumeRow = .{ .vol = vol, .probe = .{ .ok = .{ .sb = dsb, .slot = .primary, .generation = 1, .identity_mismatch = false, .mismatch_detail = "" } }, .references = 25, .blocks = 20, .live = lv1 };
    try writeDataBlock(&out.writer, 4 << 20, row);
    try expectGrammar(out.written());
    try testing.expectEqualStrings(
        \\sqdata:///dev/data0: SqueezeFS data volume vol-000000000000feed, format v2, active
        \\  volume     408 MiB (427819008 B); block 4194304 B; chunk 4194304 B; compression none; encryption none; generation 1
        \\  identity   device 11111111-1111-1111-1111-111111111111; set aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa; matches set_config
        \\  usage      25 reference(s) over 20 of 100 block(s); 80 MiB of 400 MiB (20.0%)
        \\  live       used 100; free 0; virgin 0; capacity 100 block(s); ordinal 1; FRESH SUPPLY LATCHED (ENOSPC)
        \\summary: data v2, 408 MiB, 20 of 100 block(s) used (20.0%), healthy
        \\
    , out.written());
    out.clearRetainingCapacity();

    row.probe.ok.identity_mismatch = true;
    row.probe.ok.mismatch_detail = "device uuid";
    row.probe.ok.slot = .backup;
    row.live = null;
    try writeDataBlock(&out.writer, 4 << 20, row);
    try expectGrammar(out.written());
    try testing.expect(std.mem.indexOf(u8, out.written(), dur5_note) != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "; MISMATCH with set_config: device uuid\n") != null);
    try testing.expect(std.mem.endsWith(u8, out.written(), "), UNHEALTHY (identity mismatch)\n"));
    out.clearRetainingCapacity();

    // A device that is not ours is ONE line, phrased as the metadata block's.
    const cases = [_]struct { probe: DataProbe, want: []const u8 }{
        .{ .probe = .blank, .want = "sqdata:///dev/data0: not formatted (zeroed superblock) — set_config names vol-000000000000feed (active) here\n" },
        .{ .probe = .{ .refused = "bad magic" }, .want = "sqdata:///dev/data0: superblock refused: bad magic — set_config names vol-000000000000feed (active) here\n" },
        .{ .probe = .{ .unreadable = error.CannotStat }, .want = "sqdata:///dev/data0: UNREADABLE (CannotStat) — set_config names vol-000000000000feed (active) here\n" },
    };
    for (cases) |c| {
        row.probe = c.probe;
        try writeDataBlock(&out.writer, 4 << 20, row);
        try testing.expectEqualStrings(c.want, out.written());
        out.clearRetainingCapacity();
    }
    var retired = row;
    retired.vol.state = .retired;
    retired.probe = .retired;
    try writeDataBlock(&out.writer, 4 << 20, retired);
    try testing.expectEqualStrings("sqdata:///dev/data0: SqueezeFS data volume vol-000000000000feed, retired — the record is kept; the device is not read\n", out.written());
}

test "the set block: identity, config (present, absent, refused, on an unnamed member 0), the warnings and the live daemon in the key column; its summary sums the metadata and the data volumes" {
    const sb = superblock.testFixture();
    const vols = [_]set_config.DataVolume{
        .{ .vol_tag = 0xfeed, .state = .active, .device_uuid = @splat(1), .added_ts = 0, .capacity_blocks = 100, .volume_len = 1 << 30, .uri = "/dev/d0" },
        .{ .vol_tag = 0xbeef, .state = .active, .device_uuid = @splat(2), .added_ts = 0, .capacity_blocks = 100, .volume_len = 1 << 30, .uri = "/dev/d1" },
    };
    var conf = try set_config.birth(testing.allocator, sb.set_uuid, .{ .compression = .lz4, .block_size = 1 << 20 }, null, &vols, dir_place.DEFAULT_DEPTH);
    // A retired volume's row (its record is never born retired: one later
    // removal's, synthesized here for the summary's count).
    const retired_vol: set_config.DataVolume = .{ .vol_tag = 0xdead, .state = .retired, .device_uuid = @splat(3), .added_ts = 0, .capacity_blocks = 100, .volume_len = 1 << 30, .uri = "" };
    defer conf.deinit(testing.allocator);
    const dsb: data_superblock.DataSuperblock = .{ .block_size = 1 << 20, .chunk_size = 1 << 20, .compression = .none, .encryption = .none, .volume_len = 1 << 30, .vol_tag = 0xfeed, .set_uuid = sb.set_uuid, .device_uuid = @splat(1), .features_incompat = 0 };
    const rows = [_]DataVolumeRow{
        .{ .vol = vols[0], .probe = .{ .ok = .{ .sb = dsb, .slot = .primary, .generation = 1, .identity_mismatch = false, .mismatch_detail = "" } }, .blocks = 20 },
        .{ .vol = vols[1], .probe = .{ .unreadable = error.CannotStat } },
        .{ .vol = retired_vol, .probe = .retired },
    };
    const sum: SetSummary = .{ .members = 2, .formatted = 2, .mounted = 1, .total_bytes = 512 << 20, .inodes_minted = 80, .set_uuid = sb.set_uuid, .set_uuid_mismatch = true, .expected_members = 3, .set_epoch = 1 };
    const stats =
        \\{"pid":77,"fuse_ops":5,"fuse_ops_inflight":0,"invariant_tripwires":0,"volume_failed":false,"live_inodes":3,"data_alloc_bitmap_population":21,"block_grant_window_remaining":1}
    ;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSetBlock(&out.writer, "sqmeta:///m0,/m1", sum, .{ .config = &conf }, &rows, .{ .mountpoint = "/mnt/sqz", .stats = stats });
    const text = out.written();
    try expectGrammar(text);
    try testing.expect(std.mem.startsWith(u8, text, "sqmeta:///m0,/m1: SqueezeFS volume set, 2 metadata volume(s), 2 data volume(s)\n  identity   set "));
    try testing.expect(std.mem.indexOf(u8, text, "; 3-member set; set epoch 1\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  config     generation ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  warning    set uuid MISMATCH across the metadata volumes\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  warning    the URI names 2 metadata volume(s); the ledger records a 3-member set\n") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  live       /mnt/sqz: daemon pid 77; fuse_ops 5; ") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\n  alloc      bitmap population 21 block(s); own grant window 1 ⇒ df used 20 block(s)\n") != null);
    try testing.expect(std.mem.endsWith(u8, text, "summary: set, metadata 2/2 formatted, 512 MiB, 80 inode(s) minted, 1/2 mounted; data 1/2 healthy, 20 of 200 block(s) used (10.0%), 20 MiB of 200 MiB, 1 retired\n"));
    out.clearRetainingCapacity();

    const views = [_]struct { cfg: ConfigView, want: []const u8 }{
        .{ .cfg = .absent, .want = "\n  config     NONE — member 0's control tree holds no set_config record" },
        .{ .cfg = .{ .refused = "bad magic" }, .want = "\n  config     REFUSED: bad magic\n" },
        .{ .cfg = .elsewhere, .want = "\n  config     on member 0, which this URI does not name\n" },
    };
    for (views) |v| {
        try writeSetBlock(&out.writer, "sqmeta:///m1", .{ .members = 1, .formatted = 1, .set_uuid = sb.set_uuid }, v.cfg, &.{}, null);
        try expectGrammar(out.written());
        try testing.expect(std.mem.indexOf(u8, out.written(), v.want) != null);
        try testing.expect(std.mem.endsWith(u8, out.written(), "; data unknown (set_config unread)\n"));
        out.clearRetainingCapacity();
    }
    // A mountpoint whose `.stats` cannot be read still says so in the column.
    try writeSetBlock(&out.writer, "sqmeta:///m0", .{ .members = 1, .formatted = 1 }, .absent, &.{}, .{ .mountpoint = "/mnt/sqz", .stats = null });
    try testing.expect(std.mem.indexOf(u8, out.written(), "\n  live       /mnt/sqz: .stats UNREADABLE\n") != null);
}
