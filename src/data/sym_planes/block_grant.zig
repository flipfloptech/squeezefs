//! Ranged block grants (charter §5.5 "`G = clamp(2 × ewma_blocks/s ×
//! T_renewal, 64, cap/(2 × writers))` (floor 64 = one write-pipeline BDP
//! window; carve = lowest clear run at/above the frontier, bits SET at the
//! carve; writer tops up at 50 % as a PULL; liveness = the death ledger,
//! never a TTL; a dead writer's grants revoked + quarantined under a dead
//! epoch; every live writer declares its held windows on each renewal so a
//! successor adopts/releases a crashed incarnation's bits)";
//! `docs/porting/sym_data_planes.md` §3). PORTABLE.
//!
//! The holder's `Ledger` is a fixed table of OPEN grants keyed by appender
//! id (never a `String`-keyed map with a `Vec` per carve, 0002 row 236);
//! `grant_frontier` = the end of the highest open grant — "the zombie
//! floor a successor carves above": a fenced-but-live predecessor may be
//! DMA-ing into offsets it minted and never published, and derived state
//! cannot see them, so the recovery floor is the grant's END. The bits are
//! SET at the carve, under the bitmap's ordering lock, BEFORE any reply.
//! An open grant is one the writer still HOLDS unconsumed: a consumed
//! grant's blocks belong to their mints (in flight under the allocator's
//! registrations, or published), so the slot RETIRES when the writer's
//! ask names what it holds (`syncWriter`, the in-process sink's every
//! top-up) — the reference's `Vec` kept every consumed grant forever, and
//! this table turned that growth into `table_full`: on the bracket
//! harness's 6 GiB aging store the holder's own window hit 1,024 consumed
//! slots in one 60 s leg (fragmented carves ≈ 9 blocks each once the
//! frontier wrapped), every top-up answered `deferred`, every mint read an
//! empty window as `StorageFull` at 25 % fill (rung 9 F17; 0002 row 455).
//!
//! The writer's `GrantWindow` mints lowest-first, gives a minted-never-
//! published block back (merged onto its neighbours), and PULLS a top-up
//! at 50 % (`remaining × 2 < reference`) — single-flight, off the mint
//! path: "a burst of mints costs one wire round trip, and the exhausted
//! mint's inline ask stays the belt". The WRITER measures its own block
//! rate and names `want` (decision 0003 §E: the reference never fed the
//! EWMA term, so every grant was the floor); the holder CAPS the ask by
//! `cap / (2 × writers)`. An unreachable or deferred holder is the
//! retryable class and never latches `StorageFull`: `WriterArm.mintBlock`
//! answers the CLASS of an empty window (`block_alloc.MintAnswer`), and a
//! minter that lost the single-flight latch at an EMPTY window waits for
//! the in-flight answer when the sink answers inline (the holder's own
//! carve: microseconds of CPU, no park) instead of reading the gap as
//! exhaustion — over the wire the lost racer is the retryable class (a
//! lane never spins on a parked fiber's round trip).

const std = @import("std");
const testkit = @import("../../core/testkit.zig");
const Atomic = std.atomic.Value;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

const counters = @import("../../core/counters.zig");
const log = @import("../../core/log.zig");
const derive = @import("../../core/derive.zig");
const block_alloc = @import("../block_alloc.zig");
const data_bitmap = @import("data_bitmap.zig");

pub const BlockAllocator = block_alloc.BlockAllocator;
pub const DataBitmap = data_bitmap.DataBitmap;

// ---------------------------------------------------------------------------
// §3.1 `G` — the derivation and its terms.
// ---------------------------------------------------------------------------

/// ONE write-pipeline BDP window of 4 MiB blocks: 256 MiB in flight is
/// what a single streaming writer keeps between two beats
/// (`write_pipeline_depth_target`'s shipped floor posture), so a writer
/// never asks the holder more than once per window at the norm.
pub const BLOCK_GRANT_FLOOR: u64 = 64;
/// The shipped membership beat and owner TTL (`fuse_client.rs:L191-195`;
/// 0002 row 188): `T_renewal = min(T_self / 3, 10 s)` — three attempts
/// before the member's own deadline.
pub const T_OWNER_MS: u64 = 45_000;
pub const BEAT_MAX_MS: u64 = 10_000;

/// `renew_interval = max(1 ms, min(T_self / 3, 10 s))`.
pub fn renewIntervalMs(t_self_ms: u64) u64 {
    return @max(1, @min(t_self_ms / 3, BEAT_MAX_MS));
}

/// `want = ewma_mblk × 2 × t_ms / 1,000,000` (milli-blocks per second ×
/// ms); `cap_term = max(floor, cap / (2 × max(writers, 1)))`; `clamp(want,
/// floor, cap_term)`. The `2 ×` is one EWMA window of under-estimate; the
/// cap keeps half the volume for reuse; a cap below the floor is the floor
/// ("a tiny volume grants the floor and lets the carve truncate at what is
/// free").
pub fn deriveGrant(ewma_milli_blocks_per_s: u64, t_renewal_ms: u64, capacity_blocks: u64, writers: u64) u64 {
    const want = (@as(u128, ewma_milli_blocks_per_s) * 2 * t_renewal_ms) / 1_000_000;
    const cap_term = @max(BLOCK_GRANT_FLOOR, capacity_blocks / (2 * @max(writers, 1)));
    return derive.clamp(@intCast(@min(want, std.math.maxInt(u64))), BLOCK_GRANT_FLOOR, cap_term);
}

/// The holder's CAP of a wire `want` (its screen): the derivation at an
/// unbounded rate — `cap / (2 × writers)`, never below the floor.
pub fn capGrant(want: u64, capacity_blocks: u64, writers: u64) u64 {
    return @min(@max(want, BLOCK_GRANT_FLOOR), deriveGrant(std.math.maxInt(u64) / 4, 1, capacity_blocks, writers));
}

/// The writer's own block rate: an EWMA (α = ¼ per one-second window) in
/// milli-blocks per second, fed by every mint.
pub const RateMeter = struct {
    ewma_mblk_per_s: Atomic(u64) = .init(0),
    window_start_ns: Atomic(u64) = .init(0),
    window_blocks: Atomic(u64) = .init(0),

    pub const WINDOW_NS: u64 = std.time.ns_per_s;

    pub fn note(self: *RateMeter, blocks: u64, now_ns: u64) void {
        const start = self.window_start_ns.load(.acquire);
        if (start == 0) {
            self.window_start_ns.store(now_ns, .release);
            _ = self.window_blocks.fetchAdd(blocks, .monotonic);
            return;
        }
        if (now_ns -| start >= WINDOW_NS) {
            const n = self.window_blocks.swap(0, .acq_rel) + blocks;
            const elapsed_ns = @max(now_ns - start, 1);
            const rate: u64 = @intCast((@as(u128, n) * 1000 * std.time.ns_per_s) / elapsed_ns);
            const prev = self.ewma_mblk_per_s.load(.monotonic);
            self.ewma_mblk_per_s.store(prev - prev / 4 + rate / 4, .release);
            self.window_start_ns.store(now_ns, .release);
            return;
        }
        _ = self.window_blocks.fetchAdd(blocks, .monotonic);
    }

    pub fn ewmaMilliBlocksPerS(self: *const RateMeter) u64 {
        return self.ewma_mblk_per_s.load(.acquire);
    }
};

// ---------------------------------------------------------------------------
// Stats (§7.2).
// ---------------------------------------------------------------------------

pub const stats = struct {
    pub var block_grants: counters.ShardedCounter = .{};
    pub var block_grant_blocks: counters.ShardedCounter = .{};
    pub var block_grant_blocks_returned: counters.ShardedCounter = .{};
    pub var block_grants_revoked: counters.ShardedCounter = .{};
    pub var block_grant_replays: counters.ShardedCounter = .{};
    pub var block_grant_full: counters.ShardedCounter = .{};
    pub var block_grant_deferred: counters.ShardedCounter = .{};
    /// Ledger slots retired because the writer's ask no longer named them
    /// (the grant was consumed: its blocks are the mints' now).
    pub var block_grant_consumed_retired: counters.ShardedCounter = .{};
    /// Deaths × holdings with grants quarantined.
    pub var dead_members_quarantined: counters.ShardedCounter = .{};
    // Writer side.
    pub var block_grant_topups: counters.ShardedCounter = .{};
    pub var block_grant_window_recycles: counters.ShardedCounter = .{};
    /// Mints refused on an empty window.
    pub var block_grant_exhausted: counters.ShardedCounter = .{};
    /// Mints at an empty window that waited for another minter's inline
    /// top-up instead of reading the gap as exhaustion.
    pub var block_grant_topup_waits: counters.ShardedCounter = .{};
    pub var block_grant_topup_unreachable: counters.ShardedCounter = .{};
    pub var block_grant_topup_deferred: counters.ShardedCounter = .{};
    pub var block_grant_topup_refused: counters.ShardedCounter = .{};
    // Declared windows and the deferred-leak protocol (closure `deferred
    // ≡ released + adopted + referenced + settled + pending`).
    pub var data_alloc_bitmap_leaks_deferred: counters.ShardedCounter = .{};
    pub var data_alloc_bitmap_leaks_released: counters.ShardedCounter = .{};
    pub var data_alloc_bitmap_leaks_referenced: counters.ShardedCounter = .{};
    pub var data_alloc_bitmap_leaks_adopted: counters.ShardedCounter = .{};
    /// Candidates this term moved before the exact census (a late shipped
    /// free cleared one, a carve may hold it again — 0003 §AQ.3): never
    /// released.
    pub var data_alloc_bitmap_leaks_settled: counters.ShardedCounter = .{};
    pub var data_alloc_bitmap_decls_screened: counters.ShardedCounter = .{};
    /// Must-stay-0: a poisoned window declaration.
    pub var data_alloc_bitmap_decls_rejected: counters.Tripwire = .init("data_alloc_bitmap_decls_rejected");
    /// Blocks of a LIVE writer's declared window that read CLEAR at the
    /// successor — a carve the predecessor's page never carried and its
    /// ring did not fold (the KVDA page sink's fallback): SET again under
    /// the successor's term and adopted. 0 when the pages landed.
    pub var block_grant_relearned_from_windows: counters.ShardedCounter = .{};
    /// Declared blocks that read CLEAR because THIS term cleared them (a
    /// shipped free answered, a return, a release) while the word was in
    /// flight — a stale word, never re-learnt (0003 §AQ.3).
    pub var block_grant_stale_declared_blocks: counters.ShardedCounter = .{};
    /// Declarations the holder folded (`syncWriter` + adopt per renewal).
    pub var block_grant_windows_declared: counters.ShardedCounter = .{};
    /// Levels.
    pub var block_grant_window_remaining: counters.Gauge = .{};
    pub var data_alloc_bitmap_leaks_pending: counters.Gauge = .{};
};

// ---------------------------------------------------------------------------
// §3.2 The holder's ledger.
// ---------------------------------------------------------------------------

pub const BlockGrant = struct {
    start: u64,
    len: u32,

    pub fn end(self: BlockGrant) u64 {
        return self.start + self.len;
    }

    pub fn contains(self: BlockGrant, idx: u64) bool {
        return idx >= self.start and idx < self.end();
    }
};

/// The most grants one reply carries / one window holds: a writer's
/// window holds at most two floor-sized grants plus their splits across
/// a few beats; 32 is a generous ceiling on that, not a knob.
pub const GRANTS_MAX: usize = 32;

pub const Grants = struct {
    buf: [GRANTS_MAX]BlockGrant = undefined,
    n: u8 = 0,

    pub fn slice(self: *const Grants) []const BlockGrant {
        return self.buf[0..self.n];
    }

    pub fn push(self: *Grants, g: BlockGrant) bool {
        if (self.n >= GRANTS_MAX) return false;
        self.buf[self.n] = g;
        self.n += 1;
        return true;
    }
};

const Slot = struct {
    used: bool = false,
    writer: u32 = 0,
    grant: BlockGrant = .{ .start = 0, .len = 0 },
};

pub const CarveResult = union(enum) {
    granted: BlockGrant,
    /// A replayed frame carves nothing: the writer's open grants.
    already: Grants,
    /// No clear bit remains.
    full,
    /// The table is full (a bounded belt, never growth under the lock).
    table_full,
};

/// The table's own lock: the verbs land from the wire service's threads
/// and the holder's own top-up from a handler lane at once (the reference
/// mutex-serialized its grants, "the grant cadence, never the write hot
/// path"); every section is one pass over the slots and takes no other
/// lock but the bitmap's, after it.
const LedgerLock = @import("../../meta/journal_core.zig").SpinLock;

pub const Ledger = struct {
    gpa: Allocator,
    slots: []Slot,
    lock: LedgerLock = .{},

    pub fn init(gpa: Allocator, capacity: usize) Allocator.Error!Ledger {
        const slots = try gpa.alloc(Slot, capacity);
        @memset(slots, .{});
        return .{ .gpa = gpa, .slots = slots };
    }

    pub fn deinit(self: *Ledger) void {
        self.gpa.free(self.slots);
        self.* = undefined;
    }

    /// The highest granted block + 1 over every open grant.
    pub fn grantFrontier(self: *Ledger) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        return self.grantFrontierLocked();
    }

    fn grantFrontierLocked(self: *const Ledger) u64 {
        var f: u64 = 0;
        for (self.slots) |s| if (s.used) {
            f = @max(f, s.grant.end());
        };
        return f;
    }

    pub fn openCount(self: *Ledger) usize {
        self.lock.lock();
        defer self.lock.unlock();
        var n: usize = 0;
        for (self.slots) |s| if (s.used) {
            n += 1;
        };
        return n;
    }

    /// Distinct writers with open grants.
    pub fn writerCount(self: *Ledger) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        var seen: [GRANTS_MAX * 4]u32 = undefined;
        var n: usize = 0;
        for (self.slots) |s| {
            if (!s.used) continue;
            var dup = false;
            for (seen[0..n]) |w| dup = dup or w == s.writer;
            if (!dup and n < seen.len) {
                seen[n] = s.writer;
                n += 1;
            }
        }
        return n;
    }

    pub fn writerHasGrants(self: *Ledger, writer: u32) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.writerHasGrantsLocked(writer);
    }

    fn writerHasGrantsLocked(self: *const Ledger, writer: u32) bool {
        for (self.slots) |s| if (s.used and s.writer == writer) return true;
        return false;
    }

    pub fn writerGrants(self: *Ledger, writer: u32) Grants {
        self.lock.lock();
        defer self.lock.unlock();
        return self.writerGrantsLocked(writer);
    }

    fn writerGrantsLocked(self: *const Ledger, writer: u32) Grants {
        var g: Grants = .{};
        for (self.slots) |s| if (s.used and s.writer == writer) {
            _ = g.push(s.grant);
        };
        return g;
    }

    /// Every open range, for the census oracle's `granted` bitset.
    pub fn openRangesInto(self: *Ledger, granted_words: []u64) void {
        self.lock.lock();
        defer self.lock.unlock();
        @memset(granted_words, 0);
        for (self.slots) |s| if (s.used) {
            var idx = s.grant.start;
            while (idx < s.grant.end()) : (idx += 1) granted_words[@intCast(idx / 64)] |= @as(u64, 1) << @intCast(idx % 64);
        };
    }

    pub fn isGranted(self: *Ledger, idx: u64) bool {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.slots) |s| if (s.used and s.grant.contains(idx)) return true;
        return false;
    }

    fn pushSlotLocked(self: *Ledger, writer: u32, g: BlockGrant) bool {
        for (self.slots) |*s| if (!s.used) {
            s.* = .{ .used = true, .writer = writer, .grant = g };
            return true;
        };
        return false;
    }

    /// The writer's word on what it still HOLDS: its slots become exactly
    /// `unconsumed` (the window's ranges, ascending); every slot the word
    /// no longer names was consumed — its blocks are the mints' — and
    /// RETIRES (`block_grant_consumed_retired`). No bit moves: a consumed
    /// block's bit stays SET under its mint. Returns the slots retired.
    pub fn syncWriter(self: *Ledger, writer: u32, unconsumed: []const BlockGrant) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        var had: u64 = 0;
        for (self.slots) |*s| if (s.used and s.writer == writer) {
            s.used = false;
            had += 1;
        };
        var holds: u64 = 0;
        for (unconsumed) |g| {
            if (g.len == 0) continue;
            // A range a give-back rebuilt after its slot retired may find
            // the table full of other writers' grants: it stays un-ledgered
            // (its bits are SET under the window either way).
            if (self.pushSlotLocked(writer, g)) holds += 1;
        }
        const retired = had -| holds;
        stats.block_grant_consumed_retired.add(retired);
        return retired;
    }

    /// Idempotency first (`held_unconsumed ≥ want ∧ open grants` ⇒
    /// `Already`), then the lowest clear run at/above the frontier (the
    /// bitmap falls back to 0), the bits SET under the bitmap's lock, the
    /// grant pushed under the writer's name.
    pub fn carve(self: *Ledger, bitmap: *DataBitmap, writer: u32, want: u64, held_unconsumed: u64) CarveResult {
        assert(want >= 1);
        self.lock.lock();
        defer self.lock.unlock();
        if (held_unconsumed >= want and self.writerHasGrantsLocked(writer)) {
            stats.block_grant_replays.inc();
            return .{ .already = self.writerGrantsLocked(writer) };
        }
        var free_slot = false;
        for (self.slots) |s| free_slot = free_slot or !s.used;
        if (!free_slot) return .table_full;
        const run = bitmap.carveRun(self.grantFrontierLocked(), want) orelse {
            stats.block_grant_full.inc();
            return .full;
        };
        const g: BlockGrant = .{ .start = run.start, .len = run.len };
        const pushed = self.pushSlotLocked(writer, g);
        assert(pushed);
        stats.block_grants.inc();
        stats.block_grant_blocks.add(run.len);
        return .{ .granted = g };
    }

    /// Give a carved run back (a failed drain): the table entry removed,
    /// the bits CLEARED with their delta.
    pub fn ungrant(self: *Ledger, bitmap: *DataBitmap, writer: u32, g: BlockGrant) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.slots) |*s| if (s.used and s.writer == writer and s.grant.start == g.start and s.grant.len == g.len) {
            s.used = false;
            break;
        };
        _ = bitmap.clearRun(g.start, g.len);
    }

    /// `ReturnBlocks`: the ONE covering grant of that writer, split around
    /// the range, the bits CLEARED under the lock; null for a range the
    /// ledger does not grant that writer ("a wire integer is never an
    /// allocation authority").
    pub fn returnBlocks(self: *Ledger, bitmap: *DataBitmap, writer: u32, start: u64, len: u32) ?u32 {
        if (len == 0) return null;
        const end = std.math.add(u64, start, len) catch return null;
        self.lock.lock();
        defer self.lock.unlock();
        const slot = for (self.slots) |*s| {
            if (s.used and s.writer == writer and start >= s.grant.start and end <= s.grant.end()) break s;
        } else return null;
        const g = slot.grant;
        slot.used = false;
        if (start > g.start) {
            const ok = self.pushSlotLocked(writer, .{ .start = g.start, .len = @intCast(start - g.start) });
            assert(ok);
        }
        if (end < g.end()) {
            const ok = self.pushSlotLocked(writer, .{ .start = end, .len = @intCast(g.end() - end) });
            assert(ok);
        }
        const cleared = bitmap.clearRun(start, len);
        stats.block_grant_blocks_returned.add(cleared);
        return cleared;
    }

    /// A dead writer's grants leave the table; the BITS STAY SET (the
    /// quarantine owns them now). The ranges are written to `out`.
    pub fn revokeDead(self: *Ledger, writer: u32, out: *Grants) usize {
        self.lock.lock();
        defer self.lock.unlock();
        var n: usize = 0;
        for (self.slots) |*s| if (s.used and s.writer == writer) {
            if (out.push(s.grant)) n += 1;
            s.used = false;
            stats.block_grants_revoked.inc();
        };
        return n;
    }

    /// A declared range adopted under the writer's name (no bit moves: "a
    /// wire word sets no bit").
    pub fn adopt(self: *Ledger, writer: u32, g: BlockGrant) bool {
        self.lock.lock();
        defer self.lock.unlock();
        return self.pushSlotLocked(writer, g);
    }

    /// A clean leave returns every grant of the writer.
    pub fn releaseWriter(self: *Ledger, bitmap: *DataBitmap, writer: u32) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        var cleared: u64 = 0;
        for (self.slots) |*s| if (s.used and s.writer == writer) {
            s.used = false;
            cleared += bitmap.clearRun(s.grant.start, s.grant.len);
        };
        stats.block_grant_blocks_returned.add(cleared);
        return cleared;
    }
};

// ---------------------------------------------------------------------------
// §3.3 The writer's window.
// ---------------------------------------------------------------------------

/// Sorted by `start`, non-overlapping; `install` refuses an equal or
/// overlapping grant (idempotent); `mint` consumes the LOWEST grant's
/// first block; `giveBack` merges onto an adjacent range. The lock is a
/// spin lock: every section is O(GRANTS_MAX) and the mint path carries no
/// `Io`.
pub const GrantWindow = struct {
    lock: SpinLock = .{},
    grants: [GRANTS_MAX]BlockGrant = undefined,
    n: u8 = 0,
    /// Blocks remaining (published lock-free for the supply arithmetic).
    remaining_blocks: Atomic(u64) = .init(0),
    installed: Atomic(u64) = .init(0),
    consumed: Atomic(u64) = .init(0),
    /// The top-up reference: `max(len installed)`.
    reference: Atomic(u64) = .init(0),
    exhausted: Atomic(u64) = .init(0),
    /// The single-flight top-up latch (1 = an ask in flight): a futex
    /// word, since a lost racer may PARK on it (`WriterArm.mintBlock`).
    topup_inflight: Atomic(u32) = .init(0),

    const SpinLock = @import("../../meta/journal_core.zig").SpinLock;

    fn recount(self: *GrantWindow) void {
        var r: u64 = 0;
        for (self.grants[0..self.n]) |g| r += g.len;
        self.remaining_blocks.store(r, .release);
        stats.block_grant_window_remaining.set(r);
    }

    /// False ⇔ equal/overlapping (already installed) or the window is full.
    pub fn install(self: *GrantWindow, g: BlockGrant) bool {
        if (g.len == 0) return false;
        self.lock.lock();
        defer self.lock.unlock();
        if (self.n >= GRANTS_MAX) return false;
        var pos: usize = 0;
        for (self.grants[0..self.n]) |cur| {
            if (g.start < cur.end() and cur.start < g.end()) return false;
            if (cur.start < g.start) pos += 1;
        }
        var i: usize = self.n;
        while (i > pos) : (i -= 1) self.grants[i] = self.grants[i - 1];
        self.grants[pos] = g;
        self.n += 1;
        _ = self.installed.fetchAdd(g.len, .monotonic);
        _ = self.reference.fetchMax(g.len, .monotonic);
        self.recount();
        return true;
    }

    /// The lowest grant's first block, or null on an empty window (a
    /// refused mint moves nothing).
    pub fn mint(self: *GrantWindow) ?u64 {
        self.lock.lock();
        defer self.lock.unlock();
        if (self.n == 0) return null;
        const idx = self.grants[0].start;
        self.grants[0].start += 1;
        self.grants[0].len -= 1;
        if (self.grants[0].len == 0) {
            var i: usize = 0;
            while (i + 1 < self.n) : (i += 1) self.grants[i] = self.grants[i + 1];
            self.n -= 1;
        }
        _ = self.consumed.fetchAdd(1, .monotonic);
        self.recount();
        return idx;
    }

    /// A minted-never-published block back into the window, merged onto an
    /// adjacent range; `false` ⇔ already unconsumed ("the double-handout
    /// lineage") or no room.
    pub fn giveBack(self: *GrantWindow, idx: u64) bool {
        self.lock.lock();
        defer self.lock.unlock();
        var pos: usize = 0;
        for (self.grants[0..self.n], 0..) |*g, i| {
            if (g.contains(idx)) return false;
            if (g.end() == idx) {
                // Merge onto the left neighbour; absorb a right neighbour too.
                g.len += 1;
                if (i + 1 < self.n and self.grants[i + 1].start == g.end()) {
                    g.len += self.grants[i + 1].len;
                    var j: usize = i + 1;
                    while (j + 1 < self.n) : (j += 1) self.grants[j] = self.grants[j + 1];
                    self.n -= 1;
                }
                return self.gaveBack();
            }
            if (g.start == idx + 1) {
                g.start -= 1;
                g.len += 1;
                return self.gaveBack();
            }
            if (g.start < idx) pos = i + 1;
        }
        if (self.n >= GRANTS_MAX) return false;
        var i: usize = self.n;
        while (i > pos) : (i -= 1) self.grants[i] = self.grants[i - 1];
        self.grants[pos] = .{ .start = idx, .len = 1 };
        self.n += 1;
        return self.gaveBack();
    }

    fn gaveBack(self: *GrantWindow) bool {
        _ = self.consumed.fetchSub(1, .monotonic);
        stats.block_grant_window_recycles.inc();
        self.recount();
        return true;
    }

    pub fn remaining(self: *const GrantWindow) u64 {
        return self.remaining_blocks.load(.acquire);
    }

    /// `remaining × 2 < reference ∨ reference == 0` — the 50 % law.
    pub fn wantsTopup(self: *const GrantWindow) bool {
        const r = self.reference.load(.acquire);
        return r == 0 or self.remaining() * 2 < r;
    }

    pub fn noteExhausted(self: *GrantWindow) void {
        _ = self.exhausted.fetchAdd(1, .monotonic);
        stats.block_grant_exhausted.inc();
    }

    /// The leave: every range out, into `out`.
    pub fn drain(self: *GrantWindow, out: *Grants) void {
        self.lock.lock();
        defer self.lock.unlock();
        for (self.grants[0..self.n]) |g| _ = out.push(g);
        self.n = 0;
        self.recount();
    }

    /// The unconsumed ranges, ascending (the renewal's declaration).
    pub fn ranges(self: *GrantWindow) Grants {
        self.lock.lock();
        defer self.lock.unlock();
        var g: Grants = .{};
        for (self.grants[0..self.n]) |r| _ = g.push(r);
        return g;
    }

    /// The lease arm's `window_remaining` seam.
    pub fn remainingFn(ctx: ?*anyopaque) u64 {
        const w: *GrantWindow = @ptrCast(@alignCast(ctx.?));
        return w.remaining();
    }
};

/// The declared windows: the unconsumed ranges PLUS the in-flight
/// (minted, unpublished) blocks the allocator registers, coalesced
/// ascending — "a write between its mint and its layout commit holds a
/// block that is neither in the window nor referenced, and a failover
/// inside that window must not read it as nobody's".
pub fn heldBlockRanges(window: *GrantWindow, alloc: *BlockAllocator, gpa: Allocator, out: *std.ArrayList(BlockGrant)) Allocator.Error!void {
    const w = window.ranges();
    var idx: u64 = 0;
    var wi: usize = 0;
    const cap = alloc.capacityBlocks();
    while (idx < cap) : (idx += 1) {
        var held = alloc.inflightContains(idx);
        while (wi < w.n and w.buf[wi].end() <= idx) wi += 1;
        if (wi < w.n and w.buf[wi].contains(idx)) held = true;
        if (!held) continue;
        if (out.items.len > 0 and out.items[out.items.len - 1].end() == idx) {
            out.items[out.items.len - 1].len += 1;
        } else try out.append(gpa, .{ .start = idx, .len = 1 });
    }
}

// ---------------------------------------------------------------------------
// §3.4 The verbs: the holder's handlers and the writer's sink.
// ---------------------------------------------------------------------------

/// The holder's word carried on every reply (0002 row 241: a joiner's `df`).
pub const HolderWord = struct { blocks: u64, population: u64, frontier: u64 };

pub const GrantReply = union(enum) {
    granted: struct { grants: Grants, already: bool, word: HolderWord },
    full: HolderWord,
    /// The holder's ring-0 user window full for the beat, its lease in
    /// motion: retry.
    deferred,
    /// This mount does not hold the lease (or is homed elsewhere).
    busy,
};

/// The holder's grant plane for one data volume.
pub const HolderGrants = struct {
    ledger: Ledger,
    bitmap: *DataBitmap,
    /// The writer id of this process's OWN window (`plane_arm.HOLDER_WRITER`
    /// in production; null in a holder that is no writer).
    own_writer: ?u32 = null,
    /// Blocks carved for `own_writer` and not yet handed to its window:
    /// set in the bitmap (the population counts them) while the carve's
    /// record drains, before `LocalSink.ask` returns them. `HolderView.
    /// own_carve_pending`: the supply counts them meanwhile.
    own_carve_pending: Atomic(u64) = .init(0),

    /// The ledger's writers + 1 (the holder itself).
    pub fn writers(self: *HolderGrants) u64 {
        return self.ledger.writerCount() + 1;
    }

    pub fn ownCarvePending(self: *const HolderGrants) u64 {
        return self.own_carve_pending.load(.acquire);
    }

    /// The grant is in the writer's hands (`LocalSink.ask` returning it;
    /// the install follows on the same thread).
    pub fn ownCarveHanded(self: *HolderGrants, blocks: u64) void {
        _ = self.own_carve_pending.fetchSub(blocks, .acq_rel);
    }

    pub fn word(self: *HolderGrants) HolderWord {
        return .{ .blocks = self.bitmap.blocks(), .population = self.bitmap.populationNow(), .frontier = self.bitmap.highestSetPlusOne() };
    }

    /// `BlockGrant{writer, want, held_unconsumed}`: `want == 0` ⇒ the
    /// derivation at the floor; else the holder CAPS the writer's named
    /// want; drain → carve → drain → the reply. The first drain makes room
    /// for the carve's SET (a free storm's CLEARs queued since the last
    /// drain); a ring still full after it — the window full, or another
    /// drainer mid-flight — defers the grant WITHOUT moving a bit (the
    /// writer's retry class). A refused second drain gives the bits back
    /// and answers `deferred`.
    pub fn blockGrant(self: *HolderGrants, writer: u32, want: u64, held_unconsumed: u64) GrantReply {
        const w = if (want == 0) deriveGrant(0, BEAT_MAX_MS, self.bitmap.blocks(), self.writers()) else capGrant(want, self.bitmap.blocks(), self.writers());
        _ = self.bitmap.drain();
        if (self.bitmap.ringFull()) {
            stats.block_grant_deferred.inc();
            return .deferred;
        }
        switch (self.ledger.carve(self.bitmap, writer, w, held_unconsumed)) {
            .already => |g| return .{ .granted = .{ .grants = g, .already = true, .word = self.word() } },
            .full => return .{ .full = self.word() },
            .table_full => {
                stats.block_grant_deferred.inc();
                return .deferred;
            },
            .granted => |g| {
                // The own window's carve is supply from this instant: the
                // bits are set, the window learns of them after the drain.
                const own = self.own_writer != null and self.own_writer.? == writer;
                if (own) _ = self.own_carve_pending.fetchAdd(g.len, .acq_rel);
                switch (self.bitmap.drain()) {
                    .drained, .nothing, .busy => {},
                    .no_journal => {},
                    .deferred => {
                        // The SET is not durable: no reply may name the run.
                        self.ledger.ungrant(self.bitmap, writer, g);
                        if (own) _ = self.own_carve_pending.fetchSub(g.len, .acq_rel);
                        _ = self.bitmap.drain();
                        stats.block_grant_deferred.inc();
                        return .deferred;
                    },
                }
                var gs: Grants = .{};
                _ = gs.push(g);
                return .{ .granted = .{ .grants = gs, .already = false, .word = self.word() } };
            },
        }
    }

    pub const ReturnReply = union(enum) { returned: u32, not_granted, deferred };

    /// `ReturnBlocks{writer, start, len}` → the CLEAR deltas drained in order.
    pub fn returnBlocks(self: *HolderGrants, writer: u32, start: u64, len: u32) ReturnReply {
        const cleared = self.ledger.returnBlocks(self.bitmap, writer, start, len) orelse return .not_granted;
        if (self.bitmap.drain() == .deferred) {
            // The bits are clear in RAM and the page covers them; the
            // CLEAR stays queued for the next kick (leak-safe).
            return .{ .returned = cleared };
        }
        return .{ .returned = cleared };
    }

    /// §3.6: at the death record — the dead writer's grants leave the table
    /// (bits SET) and every block of them is quarantined under `dead_epoch`
    /// on the allocator. Returns the blocks quarantined.
    pub fn revokeDeadWriter(self: *HolderGrants, writer: u32, dead_epoch: u64) u64 {
        var revoked: Grants = .{};
        _ = self.ledger.revokeDead(writer, &revoked);
        var n: u64 = 0;
        for (revoked.slice()) |g| {
            var idx = g.start;
            while (idx < g.end()) : (idx += 1) {
                if (self.bitmap.alloc.quarantineBlock(idx, dead_epoch)) n += 1;
            }
        }
        if (revoked.n > 0) stats.dead_members_quarantined.inc();
        return n;
    }
};

/// The writer's face of the holder: in-process (the holder in this
/// process) or the wire's client — both answer a `GrantAnswer`.
pub const GrantAnswer = union(enum) {
    granted: struct { grants: Grants, already: bool, word: HolderWord },
    full: HolderWord,
    deferred,
    holder_unreachable,
    refused,
};

pub const GrantSink = struct {
    ctx: *anyopaque,
    ask: *const fn (*anyopaque, want: u64, held_unconsumed: u64) GrantAnswer,
    /// The ask answers on the caller's thread without parking (the
    /// in-process holder's carve): a minter that lost the single-flight
    /// latch at an EMPTY window may wait for it. A wire sink parks on its
    /// round trip — a lane must never spin on it (`false`).
    inline_answer: bool,
};

pub const TopupOutcome = enum { not_asked, landed, full, holder_unreachable, deferred, refused };

/// `Unreachable` / `Deferred` are the retryable classes (NEVER a latched
/// `StorageFull`: "a manager failover on a joined writer with a drained
/// window"); `Refused` is loud; `Full` / `Landed` leave the verdict to the
/// window.
pub fn classifyTopupAnswer(a: GrantAnswer) TopupOutcome {
    return switch (a) {
        .granted => .landed,
        .full => .full,
        .deferred => .deferred,
        .holder_unreachable => .holder_unreachable,
        .refused => .refused,
    };
}

/// The writer's arm: window + meter + sink + the lease arm's holder word.
pub const WriterArm = struct {
    window: GrantWindow = .{},
    meter: RateMeter = .{},
    sink: ?GrantSink = null,
    /// The volume's block count (the cap term) and the writers the last
    /// word named (the holder caps anyway; the writer's own clamp keeps
    /// the ask honest).
    capacity_blocks: u64,
    t_renewal_ms: u64 = BEAT_MAX_MS,
    last_word: ?HolderWord = null,
    /// The latch's wait route (`routeWaits`; decision 0001 amendment
    /// 2026-10-18): the executor's futex face a minter that lost the
    /// single-flight latch parks through and the winner wakes through, so
    /// a FIBER racer parks alone — its lane thread runs the fibers homed
    /// there, the winner among them when they share a lane — and a raw
    /// thread takes the counted kernel wait. The inline carve HAS a park
    /// point (its delta journal is a structural entry through the journal
    /// lane, whose ticket wait parks the fiber), so a racer that spun on
    /// the latch with the winner parked on its own lane spun for ever
    /// (`rung-10-fsync-route.md`). Null = the bare arm (tests): the racer
    /// spins, the carve's park point being another thread's.
    wait_io: ?std.Io = null,

    /// Route the latch waits through `io` (the `wait_io` field doc). Set
    /// once at arm, before the first mint; both sides read it.
    pub fn routeWaits(self: *WriterArm, io: std.Io) void {
        assert(self.window.topup_inflight.load(.acquire) == 0);
        self.wait_io = io;
    }

    /// The writer measures and names `want` (decision 0003 §E).
    pub fn namedWant(self: *const WriterArm) u64 {
        return deriveGrant(self.meter.ewmaMilliBlocksPerS(), self.t_renewal_ms, self.capacity_blocks, 1);
    }

    /// The latch released: the word, then the racers parked on it (the
    /// futex table's fibers, the kernel wake iff a raw waiter is counted).
    fn releaseLatch(self: *WriterArm) void {
        self.window.topup_inflight.store(0, .release);
        if (self.wait_io) |io| io.futexWake(u32, &self.window.topup_inflight.raw, std.math.maxInt(i32));
    }

    /// A lost racer's wait for the latch: a routed park on the word (a
    /// fiber alone, a raw thread counted), else one spin step; the caller
    /// re-reads the window either way.
    fn waitLatch(self: *WriterArm) void {
        if (self.wait_io) |io| io.futexWaitUncancelable(u32, &self.window.topup_inflight.raw, 1) else std.atomic.spinLoopHint();
    }

    /// The PULL: single-flight; asks `(want, held = remaining)` when the
    /// window wants a top-up; installs every answered grant.
    pub fn topup(self: *WriterArm) TopupOutcome {
        if (!self.window.wantsTopup()) return .not_asked;
        const sink = self.sink orelse return .holder_unreachable;
        if (self.window.topup_inflight.cmpxchgStrong(0, 1, .acq_rel, .acquire) != null) return .not_asked;
        defer self.releaseLatch();
        stats.block_grant_topups.inc();
        const answer = sink.ask(sink.ctx, self.namedWant(), self.window.remaining());
        switch (answer) {
            .granted => |g| {
                for (g.grants.slice()) |grant| _ = self.window.install(grant);
                self.last_word = g.word;
            },
            .full => |w| self.last_word = w,
            .deferred => stats.block_grant_topup_deferred.inc(),
            .holder_unreachable => stats.block_grant_topup_unreachable.inc(),
            .refused => {
                stats.block_grant_topup_refused.inc();
                log.err("block grant top-up REFUSED by the holder — a screened word this writer sent is malformed (InvalidOperation class); the window is left as it is", .{});
            },
        }
        return classifyTopupAnswer(answer);
    }

    /// The allocator's fresh mint over this arm: the PULL at the 50 % mark
    /// (single-flight), then the window's lowest block. An EMPTY window
    /// answers its CLASS: the holder's `full` word is terminal; a deferred
    /// or unreachable holder is `retry` (never a latch); a lost single-
    /// flight latch — another minter's ask in flight — is waited on when
    /// the sink answers inline (`block_grant_topup_waits`: a routed park
    /// on the latch word, since the inline carve parks its fiber on the
    /// journal lane's ticket and the winner may be homed on THIS lane —
    /// `wait_io`), else `retry`. A landed answer racers consumed before
    /// this mint asks again: the window is below 50 % by construction.
    pub fn mintBlock(self: *WriterArm) MintOutcome {
        var waited = false;
        var asked_any = false;
        while (true) {
            const asked = if (self.window.wantsTopup()) self.topup() else TopupOutcome.not_asked;
            asked_any = asked_any or asked != .not_asked;
            if (self.window.mint()) |idx| return .{ .answer = .{ .minted = idx }, .asked = asked_any };
            switch (asked) {
                .full => return .{ .answer = .full, .asked = true },
                .deferred, .holder_unreachable, .refused => return .{ .answer = .retry, .asked = true },
                .landed => {},
                .not_asked => {
                    const sink = self.sink orelse return .{ .answer = .retry, .asked = asked_any };
                    if (!sink.inline_answer) return .{ .answer = .retry, .asked = asked_any };
                    if (self.window.topup_inflight.load(.acquire) != 0) {
                        if (!waited) {
                            waited = true;
                            stats.block_grant_topup_waits.inc();
                        }
                        self.waitLatch();
                    }
                },
            }
        }
    }

    /// `mintBlock`'s word: the answer and whether this mint ASKED the
    /// holder (the inline top-up the plane counts and rings supply on).
    pub const MintOutcome = struct { answer: block_alloc.MintAnswer, asked: bool };

    // ---- the allocator's `GrantSource` seam ----

    fn srcMint(ctx: *anyopaque) block_alloc.MintAnswer {
        const a: *WriterArm = @ptrCast(@alignCast(ctx));
        return a.mintBlock().answer;
    }
    fn srcGiveBack(ctx: *anyopaque, idx: u64) bool {
        const a: *WriterArm = @ptrCast(@alignCast(ctx));
        return a.window.giveBack(idx);
    }
    fn srcRemaining(ctx: *anyopaque) u64 {
        const a: *WriterArm = @ptrCast(@alignCast(ctx));
        return a.window.remaining();
    }
    fn srcWantsTopup(ctx: *anyopaque) bool {
        const a: *WriterArm = @ptrCast(@alignCast(ctx));
        return a.window.wantsTopup();
    }
    fn srcNoteExhausted(ctx: *anyopaque) void {
        const a: *WriterArm = @ptrCast(@alignCast(ctx));
        a.window.noteExhausted();
    }
    const src_vtable: block_alloc.GrantSource.VTable = .{ .mint = &srcMint, .giveBack = &srcGiveBack, .remaining = &srcRemaining, .wantsTopup = &srcWantsTopup, .noteExhausted = &srcNoteExhausted };

    pub fn grantSource(self: *WriterArm) block_alloc.GrantSource {
        return .{ .ctx = self, .vtable = &src_vtable };
    }
};

/// The in-process holder as a writer's sink (the same process holds the
/// lease, or the test's loopback). With `window` bound, every ask first
/// tells the ledger what the window still HOLDS (`Ledger.syncWriter`): the
/// consumed grants retire and the table never fills with them.
pub const LocalSink = struct {
    holder: *HolderGrants,
    writer: u32,
    window: ?*GrantWindow = null,
    /// Test seams: the next N asks answer the named class; an ask holds
    /// (the single-flight latch with it) until the gate opens — a spin,
    /// or with `gate_io` a routed park (the asker a fiber whose lane must
    /// stay free: the production carve's park point).
    unreachable_next: u32 = 0,
    ask_gate: ?*const Atomic(u32) = null,
    gate_io: ?std.Io = null,

    fn ask(ctx: *anyopaque, want: u64, held: u64) GrantAnswer {
        const s: *LocalSink = @ptrCast(@alignCast(ctx));
        if (s.unreachable_next > 0) {
            s.unreachable_next -= 1;
            return .holder_unreachable;
        }
        if (s.ask_gate) |g| while (g.load(.acquire) == 0) {
            if (s.gate_io) |io| io.futexWaitUncancelable(u32, &g.raw, 0) else std.atomic.spinLoopHint();
        };
        if (s.window) |w| {
            const holds = w.ranges();
            _ = s.holder.ledger.syncWriter(s.writer, holds.slice());
        }
        return switch (s.holder.blockGrant(s.writer, want, held)) {
            .granted => |g| blk: {
                // Into the writer's hands: `topup` installs it next.
                if (!g.already and s.holder.own_writer != null and s.holder.own_writer.? == s.writer) {
                    var n: u64 = 0;
                    for (g.grants.slice()) |x| n += x.len;
                    s.holder.ownCarveHanded(n);
                }
                break :blk .{ .granted = .{ .grants = g.grants, .already = g.already, .word = g.word } };
            },
            .full => |w| .{ .full = w },
            .deferred => .deferred,
            .busy => .holder_unreachable,
        };
    }

    pub fn sink(self: *LocalSink) GrantSink {
        return .{ .ctx = self, .ask = &ask, .inline_answer = true };
    }
};

// ---------------------------------------------------------------------------
// §3.7 Declared windows and the deferred-leak release.
// ---------------------------------------------------------------------------

/// `screen_window_decl`: every range non-empty, inside `[0, blocks)`
/// judged without wrap, ascending, disjoint; one bad range refuses the
/// whole word (the must-stay-0 tripwire).
pub fn screenWindowDecl(ranges: []const BlockGrant, blocks: u64) bool {
    stats.data_alloc_bitmap_decls_screened.inc();
    var prev_end: u64 = 0;
    for (ranges, 0..) |r, i| {
        if (r.len == 0) return rejectDecl();
        const end = std.math.add(u64, r.start, r.len) catch return rejectDecl();
        if (end > blocks) return rejectDecl();
        if (i > 0 and r.start < prev_end) return rejectDecl();
        prev_end = end;
    }
    return true;
}

fn rejectDecl() bool {
    stats.data_alloc_bitmap_decls_rejected.fire("a poisoned window declaration");
    return false;
}

/// A SET bit nothing references and no grant names is either a dead
/// incarnation's remainder or a LIVE writer's window the predecessor's RAM
/// ledger granted and died with — indistinguishable from the bitmap alone.
/// Every candidate enters `pending`; once every live peer has declared (or
/// is dead), what is still pending is released (bit CLEAR + delta, in
/// order). Closure: `deferred ≡ released + adopted + referenced + settled
/// + pending`.
pub const DeferredLeaks = struct {
    gpa: Allocator,
    pending: []u64,
    blocks: u64,
    deferred: u64 = 0,
    released: u64 = 0,
    adopted: u64 = 0,
    /// Candidates the exact census referenced after all: never leaks.
    referenced: u64 = 0,
    /// Candidates this term moved before the census (0003 §AQ.3).
    settled: u64 = 0,

    pub fn init(gpa: Allocator, blocks: u64) Allocator.Error!DeferredLeaks {
        const words = try gpa.alloc(u64, @intCast((blocks + 63) / 64));
        @memset(words, 0);
        return .{ .gpa = gpa, .pending = words, .blocks = blocks };
    }

    pub fn deinit(self: *DeferredLeaks) void {
        self.gpa.free(self.pending);
    }

    pub fn pendingCount(self: *const DeferredLeaks) u64 {
        var n: u64 = 0;
        for (self.pending) |w| n += @popCount(w);
        return n;
    }

    fn isPending(self: *const DeferredLeaks, idx: u64) bool {
        return self.pending[@intCast(idx / 64)] & (@as(u64, 1) << @intCast(idx % 64)) != 0;
    }

    fn clearPending(self: *DeferredLeaks, idx: u64) void {
        self.pending[@intCast(idx / 64)] &= ~(@as(u64, 1) << @intCast(idx % 64));
    }

    /// The census LEAK half at the (re-)hold: every candidate is deferred.
    pub fn deferLeaks(self: *DeferredLeaks, candidates: []const u64) void {
        for (candidates) |idx| {
            assert(idx < self.blocks);
            if (self.isPending(idx)) continue;
            self.pending[@intCast(idx / 64)] |= @as(u64, 1) << @intCast(idx % 64);
            self.deferred += 1;
            stats.data_alloc_bitmap_leaks_deferred.inc();
        }
        stats.data_alloc_bitmap_leaks_pending.set(self.pendingCount());
    }

    pub const Adopted = struct { adopted: u64, relearned: u64 };

    /// A live writer's screened declaration (charter §5.5 "every live
    /// writer declares its held windows on each renewal so a successor
    /// adopts/releases a crashed incarnation's bits"): over each range,
    /// a PENDING ∩ SET block is ADOPTED (the leak candidate was a live
    /// window), a CLEAR block the derivation left clear is RE-LEARNT — SET
    /// + journaled under this holder's term
    /// (`block_grant_relearned_from_windows`: a carve the pages never
    /// carried); a CLEAR block THIS term cleared is a stale word's (a free
    /// or a return answered while the word was in flight: 0003 §AQ.3) and
    /// moves nothing — and every block of the range not already
    /// granted enters the ledger under the writer's name as runs (its
    /// death revokes them, its leave returns them). A block already set
    /// and not pending (minted, referenced) is the writer's own and moves
    /// nothing.
    pub fn adoptDeclared(self: *DeferredLeaks, ledger: *Ledger, bitmap: *DataBitmap, writer: u32, ranges: []const BlockGrant) Adopted {
        var out: Adopted = .{ .adopted = 0, .relearned = 0 };
        for (ranges) |r| {
            var run_start: ?u64 = null;
            var idx = r.start;
            while (idx <= r.end()) : (idx += 1) {
                var take = false;
                if (idx < r.end() and !ledger.isGranted(idx)) {
                    if (!bitmap.isSet(idx) and bitmap.movedSinceArm(idx)) {
                        stats.block_grant_stale_declared_blocks.inc();
                    } else if (!bitmap.isSet(idx)) {
                        if (bitmap.setRun(idx, 1) == 1) out.relearned += 1;
                        self.clearPending(idx);
                        take = true;
                    } else if (self.isPending(idx)) {
                        self.clearPending(idx);
                        out.adopted += 1;
                        take = true;
                    }
                }
                if (take) {
                    if (run_start == null) run_start = idx;
                } else if (run_start) |st| {
                    _ = ledger.adopt(writer, .{ .start = st, .len = @intCast(idx - st) });
                    run_start = null;
                }
            }
        }
        self.adopted += out.adopted;
        stats.data_alloc_bitmap_leaks_adopted.add(out.adopted);
        stats.block_grant_relearned_from_windows.add(out.relearned);
        stats.data_alloc_bitmap_leaks_pending.set(self.pendingCount());
        return out;
    }

    pub const Converged = struct { released: u64, referenced: u64, settled: u64 };

    /// The remainder's verdict under an EXACT census — the holder's own
    /// refs scan when it is the ONLY writer (every peer departed, or dead
    /// and recovered into the holder's trees): a pending block nothing
    /// references is RELEASED (bit CLEAR + delta, ascending); one the
    /// census does reference was never a leak and leaves `pending`
    /// (`data_alloc_bitmap_leaks_referenced`); one THIS term moved since
    /// its arm (a late shipped free cleared it, a carve may hold it again)
    /// is no longer the predecessor's remainder and is never released
    /// (`data_alloc_bitmap_leaks_settled`, 0003 §AQ.3). While another writer is
    /// live the holder's census is a projection of that writer's trees
    /// (its unflushed publishes are invisible here), so no release runs
    /// — a leak costs space, a release of a live block costs data; the
    /// remainder is reported and fsck C6 counts it.
    pub fn convergeDeferred(self: *DeferredLeaks, bitmap: *DataBitmap, referenced: []const u64) Converged {
        assert(referenced.len == self.pending.len);
        var out: Converged = .{ .released = 0, .referenced = 0, .settled = 0 };
        for (self.pending, referenced, 0..) |*w, refd, wi| {
            var bits = w.*;
            while (bits != 0) : (bits &= bits - 1) {
                const idx = @as(u64, wi) * 64 + @ctz(bits); // 64 bits per word
                const bit = @as(u64, 1) << @intCast(idx % 64); // the bit inside its word
                if (refd & bit != 0) {
                    out.referenced += 1;
                } else if (bitmap.movedSinceArm(idx)) {
                    out.settled += 1;
                } else if (bitmap.isSet(idx)) {
                    out.released += bitmap.clearRun(idx, 1);
                }
            }
            w.* = 0;
        }
        self.released += out.released;
        self.referenced += out.referenced;
        self.settled += out.settled;
        stats.data_alloc_bitmap_leaks_released.add(out.released);
        stats.data_alloc_bitmap_leaks_referenced.add(out.referenced);
        stats.data_alloc_bitmap_leaks_settled.add(out.settled);
        stats.data_alloc_bitmap_leaks_pending.set(0);
        return out;
    }

    /// `deferred ≡ released + adopted + referenced + settled + pending`.
    pub fn closureHolds(self: *const DeferredLeaks) bool {
        return self.deferred == self.released + self.adopted + self.referenced + self.settled + self.pendingCount();
    }
};

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn testAlloc(blocks: u64) !*BlockAllocator {
    return BlockAllocator.init(testing.allocator, .{ .vol_tag = 0x61, .vol = 0, .block_size = 4096, .capacity_bytes = blocks * 4096 });
}

fn testBitmap(alloc: *BlockAllocator) !*DataBitmap {
    return DataBitmap.init(testing.allocator, alloc, .{ .vol_tag = 0x61, .term = 1, .blocks = alloc.capacityBlocks(), .ring_capacity = data_bitmap.ringCapacity(BLOCK_GRANT_FLOOR, 4, 64) });
}

test "the_block_grant_derivation_is_clamped_between_its_floor_and_cap (BG:L634-648): 100 blocks/s × 10 s × 2 = 2,000; 1,024/(2×4) = 128; a 100-block volume grants the floor; the beat derives min(T_self/3, 10 s)" {
    try testing.expectEqual(@as(u64, 64), BLOCK_GRANT_FLOOR);
    try testing.expectEqual(@as(u64, 128), deriveGrant(100_000, 10_000, 1024, 4));
    try testing.expectEqual(@as(u64, 2000), deriveGrant(100_000, 10_000, 1 << 20, 4));
    try testing.expectEqual(@as(u64, 64), deriveGrant(0, 10_000, 1 << 20, 4));
    try testing.expectEqual(@as(u64, 64), deriveGrant(100_000, 10_000, 100, 1));
    try testing.expectEqual(@as(u64, 64), deriveGrant(1_000, 10_000, 1 << 20, 1)); // 20 < floor
    // The cap screen: a wire want above the cap is the cap; below the floor is the floor.
    try testing.expectEqual(@as(u64, 128), capGrant(10_000, 1024, 4));
    try testing.expectEqual(@as(u64, 64), capGrant(3, 1 << 20, 1));
    try testing.expectEqual(@as(u64, 500), capGrant(500, 1 << 20, 1));
    try testing.expectEqual(@as(u64, 10_000), renewIntervalMs(T_OWNER_MS));
    try testing.expectEqual(@as(u64, 3_000), renewIntervalMs(9_000));
    try testing.expectEqual(@as(u64, 1), renewIntervalMs(2));
    // The meter: a window of 1 s at 8 k blocks ⇒ 8 M milli-blocks/s × ¼ into the EWMA.
    var m: RateMeter = .{};
    m.note(4000, 1_000_000_000);
    m.note(4000, 1_500_000_000);
    try testing.expectEqual(@as(u64, 0), m.ewmaMilliBlocksPerS());
    m.note(0, 2_000_000_000);
    try testing.expectEqual(@as(u64, 2_000_000), m.ewmaMilliBlocksPerS());
    try testing.expectEqual(@as(u64, 40_000), deriveGrant(2_000_000, 10_000, 1 << 30, 1)); // 2000 blocks/s × 2 × 10 s
}

test "two_writers_grants_are_disjoint_and_the_zombie_floor_is_the_grants_end; the carve SETs the bits before the reply; a replayed frame carves nothing; Full when no clear bit remains" {
    const a = try testAlloc(256);
    defer a.deinit();
    var i: u64 = 0;
    while (i < 10) : (i += 1) _ = try a.allocateBlock();
    const bm = try testBitmap(a);
    defer bm.deinit();
    var j: data_bitmap.RamJournal = .{ .gpa = testing.allocator };
    defer j.deinit();
    bm.journal = j.sink();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm, .own_writer = 1 };
    defer h.ledger.deinit();
    try testing.expectEqual(@as(u64, 0), h.ledger.grantFrontier());
    const g1 = h.blockGrant(1, 0, 0).granted;
    try testing.expect(!g1.already);
    try testing.expectEqual(@as(u64, 10), g1.grants.buf[0].start);
    try testing.expectEqual(@as(u32, 64), g1.grants.buf[0].len);
    try testing.expectEqual(@as(u64, 74), h.ledger.grantFrontier());
    try testing.expectEqual(@as(u64, 74), g1.word.population);
    try testing.expectEqual(@as(usize, 1), j.entries.items.len); // the SET journaled before the reply
    // The own writer's carve is in the population and PENDING until handed
    // (the supply counts it meanwhile); a LocalSink hands it as it returns.
    try testing.expectEqual(@as(u64, 64), h.ownCarvePending());
    h.ownCarveHanded(64);
    try testing.expectEqual(@as(u64, 0), h.ownCarvePending());
    var own_sink: LocalSink = .{ .holder = &h, .writer = 1 };
    var own_win: GrantWindow = .{};
    for (g1.grants.slice()) |x| _ = own_win.install(x);
    own_sink.window = &own_win;
    switch (own_sink.sink().ask(&own_sink, 64, 64)) {
        .granted => |g| try testing.expect(g.already), // the replay names what it holds
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(@as(u64, 0), h.ownCarvePending());
    const g2 = h.blockGrant(2, 0, 0).granted;
    try testing.expectEqual(@as(u64, 0), h.ownCarvePending()); // another writer's carve is not the holder's supply
    try testing.expectEqual(@as(u64, 74), g2.grants.buf[0].start);
    try testing.expectEqual(@as(u64, 138), h.ledger.grantFrontier());
    try testing.expectEqual(@as(u64, 3), h.writers());
    for (g1.grants.slice()) |x| for (g2.grants.slice()) |y| try testing.expect(x.end() <= y.start or y.end() <= x.start);
    // A replayed frame: held_unconsumed ≥ want and open grants ⇒ already.
    const replay = h.blockGrant(1, 64, 64).granted;
    try testing.expect(replay.already);
    try testing.expectEqual(@as(u8, 1), replay.grants.n);
    try testing.expectEqual(@as(usize, 2), j.entries.items.len);
    // Exhaust: 256 − 138 = 118 blocks left; the floor carve truncates.
    _ = h.blockGrant(3, 0, 0).granted; // 138..202
    const last = h.blockGrant(4, 0, 0).granted; // 202..256 (54 blocks)
    try testing.expectEqual(@as(u32, 54), last.grants.buf[0].len);
    try testing.expectEqual(GrantReply{ .full = h.word() }, h.blockGrant(5, 0, 0));
    try testing.expectEqual(@as(u64, 256), h.word().population);
    // A terminal free below the floor is found by the fallback carve.
    a.finish_free_sink = bm.finishFreeSink();
    _ = try a.freeBlock(3);
    const hole = h.blockGrant(5, 0, 0).granted;
    try testing.expectEqual(@as(u64, 3), hole.grants.buf[0].start);
    try testing.expectEqual(@as(u32, 1), hole.grants.buf[0].len);
}

test "ReturnBlocks: the ONE covering grant is split around the range, the bits CLEAR under the lock and journal; a range the ledger does not grant that writer is refused; a leave returns everything" {
    const a = try testAlloc(64);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    var j: data_bitmap.RamJournal = .{ .gpa = testing.allocator };
    defer j.deinit();
    bm.journal = j.sink();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm };
    defer h.ledger.deinit();
    _ = h.blockGrant(1, 0, 0).granted; // 0..64: the whole volume
    try testing.expectEqual(GrantReply{ .full = h.word() }, h.blockGrant(2, 0, 0));
    try testing.expectEqual(HolderGrants.ReturnReply.not_granted, h.returnBlocks(2, 0, 8));
    try testing.expectEqual(HolderGrants.ReturnReply.not_granted, h.returnBlocks(1, 60, 8)); // past the grant
    try testing.expectEqual(HolderGrants.ReturnReply.not_granted, h.returnBlocks(1, 0, 0));
    try testing.expectEqual(HolderGrants.ReturnReply{ .returned = 8 }, h.returnBlocks(1, 8, 8));
    try testing.expect(!bm.isSet(8) and !bm.isSet(15) and bm.isSet(7) and bm.isSet(16));
    const gs = h.ledger.writerGrants(1);
    try testing.expectEqual(@as(u8, 2), gs.n);
    try testing.expectEqual(@as(u64, 56), bm.populationNow());
    try testing.expect(!j.entries.items[j.entries.items.len - 1].delta.set);
    // Returned bits are carvable again: the only clear run is the hole.
    const again = h.blockGrant(2, 4, 0).granted;
    try testing.expectEqual(@as(u64, 8), again.grants.buf[0].start);
    try testing.expectEqual(@as(u32, 8), again.grants.buf[0].len);
    // The leave clears every remaining grant of writer 1 (8 + 48 blocks);
    // writer 2's 8 stay set.
    try testing.expectEqual(@as(u64, 56), h.ledger.releaseWriter(bm, 1));
    try testing.expectEqual(@as(usize, 1), h.ledger.openCount());
    try testing.expectEqual(@as(u64, 8), bm.populationNow());
}

test "a_death_record_revokes_the_dead_writers_grants_into_the_quarantine: the ranges leave the table, the bits STAY SET, every block is quarantined under the dead epoch; a drain proof releases them through finish_free" {
    const a = try testAlloc(256);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm };
    defer h.ledger.deinit();
    const g = h.blockGrant(7, 0, 0).granted.grants.buf[0];
    const q0 = stats.dead_members_quarantined.load();
    try testing.expectEqual(@as(u64, 64), h.revokeDeadWriter(7, 99));
    try testing.expectEqual(q0 + 1, stats.dead_members_quarantined.load());
    try testing.expect(!h.ledger.writerHasGrants(7));
    try testing.expectEqual(@as(u64, 0), h.ledger.grantFrontier()); // the frontier is the table's, the bits stay
    try testing.expect(bm.isSet(g.start) and bm.isSet(g.end() - 1));
    try testing.expect(a.isQuarantined(g.start));
    // A new carve lands ABOVE the quarantined bits (they are set).
    const next = h.blockGrant(8, 0, 0).granted.grants.buf[0];
    try testing.expectEqual(@as(u64, 64), next.start);
    // The release: every owed publish goes back through finishFree → the sink clears the bit.
    a.finish_free_sink = bm.finishFreeSink();
    var out: [64]u64 = undefined;
    const n = a.releaseQuarantine(99, &.{}, &out);
    try testing.expectEqual(@as(usize, 64), n);
    for (out[0..n]) |idx| a.finishFree(idx);
    try testing.expect(!bm.isSet(g.start));
    try testing.expectEqual(@as(u64, 64), bm.populationNow());
    try testing.expectEqual(@as(u64, 0), h.revokeDeadWriter(7, 100)); // nothing left to revoke
}

test "grants_are_disjoint_and_the_window_mints_lowest_first; a_given_back_block_is_the_next_mint_and_merges_onto_its_neighbours; install refuses overlap; wants_topup is the 50 % law" {
    var w: GrantWindow = .{};
    try testing.expect(w.wantsTopup()); // reference 0
    try testing.expect(w.install(.{ .start = 100, .len = 4 }));
    try testing.expect(w.install(.{ .start = 10, .len = 4 }));
    try testing.expect(!w.install(.{ .start = 10, .len = 4 }));
    try testing.expect(!w.install(.{ .start = 102, .len = 10 }));
    try testing.expect(!w.install(.{ .start = 5, .len = 0 }));
    try testing.expectEqual(@as(u64, 8), w.remaining());
    try testing.expect(!w.wantsTopup());
    try testing.expectEqual(@as(?u64, 10), w.mint());
    try testing.expectEqual(@as(?u64, 11), w.mint());
    try testing.expect(w.giveBack(11));
    try testing.expect(!w.giveBack(11)); // already unconsumed
    try testing.expectEqual(@as(?u64, 11), w.mint());
    try testing.expectEqual(@as(?u64, 12), w.mint());
    try testing.expectEqual(@as(?u64, 13), w.mint());
    try testing.expect(!w.wantsTopup()); // 4 remaining × 2 = 8 ≥ reference 4
    try testing.expectEqual(@as(?u64, 100), w.mint());
    try testing.expect(!w.wantsTopup()); // 3 × 2 = 6 ≥ 4
    // Give back 13 then 12: a fresh run 12..14 ahead of 101..104.
    try testing.expect(w.giveBack(13));
    try testing.expect(w.giveBack(12));
    const r = w.ranges();
    try testing.expectEqual(@as(u8, 2), r.n);
    try testing.expectEqual(@as(u64, 12), r.buf[0].start);
    try testing.expectEqual(@as(u32, 2), r.buf[0].len);
    try testing.expectEqual(@as(u64, 101), r.buf[1].start);
    // Giving back 100 merges onto the right neighbour's start.
    try testing.expect(w.giveBack(100));
    try testing.expectEqual(@as(u64, 100), w.ranges().buf[1].start);
    try testing.expectEqual(@as(u32, 4), w.ranges().buf[1].len);
    // Giving back 14 merges onto the left run (12..15).
    try testing.expect(w.giveBack(14));
    try testing.expectEqual(@as(u32, 3), w.ranges().buf[0].len);
    // Giving back 11 then 10 rebuilds 10..15 as ONE run.
    try testing.expect(w.giveBack(11));
    try testing.expect(w.giveBack(10));
    try testing.expectEqual(@as(u8, 2), w.ranges().n);
    try testing.expectEqual(@as(u64, 10), w.ranges().buf[0].start);
    try testing.expectEqual(@as(u32, 5), w.ranges().buf[0].len);
    try testing.expectEqual(@as(?u64, 10), w.mint()); // the given-back block is the next mint
    var drained: Grants = .{};
    w.drain(&drained);
    try testing.expectEqual(@as(u8, 2), drained.n);
    try testing.expectEqual(@as(u64, 0), w.remaining());
    try testing.expectEqual(@as(?u64, null), w.mint());
    w.noteExhausted();
    try testing.expectEqual(@as(u64, 1), w.exhausted.load(.monotonic));
}

test "wants_topup: exactly remaining × 2 < reference" {
    var w: GrantWindow = .{};
    try testing.expect(w.install(.{ .start = 0, .len = 10 }));
    var i: usize = 0;
    while (i < 5) : (i += 1) _ = w.mint();
    try testing.expectEqual(@as(u64, 5), w.remaining());
    try testing.expect(!w.wantsTopup()); // 10 < 10 false
    _ = w.mint();
    try testing.expect(w.wantsTopup()); // 8 < 10
}

test "an_armed_two_writer_set_allocates_disjoint_ranges_from_grants; the PULL top-up is single-flight, names the measured want, installs the answer and carries the holder's word; an unreachable holder is the retryable class never exhaustion" {
    const a = try testAlloc(4096);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm };
    defer h.ledger.deinit();
    // Two writers (appender ids 1 and 2), each with its own allocator view
    // of the same volume; the holder is writer 1's process.
    const b = try testAlloc(4096);
    defer b.deinit();
    var sink_a: LocalSink = .{ .holder = &h, .writer = 1 };
    var sink_b: LocalSink = .{ .holder = &h, .writer = 2 };
    var arm_a: WriterArm = .{ .capacity_blocks = 4096, .sink = sink_a.sink() };
    var arm_b: WriterArm = .{ .capacity_blocks = 4096, .sink = sink_b.sink() };
    a.grant_source = arm_a.grantSource();
    b.grant_source = arm_b.grantSource();
    try testing.expectEqual(TopupOutcome.landed, arm_a.topup());
    try testing.expectEqual(TopupOutcome.landed, arm_b.topup());
    try testing.expectEqual(TopupOutcome.not_asked, arm_a.topup()); // above 50 %
    try testing.expectEqual(@as(u64, 64), arm_a.window.remaining());
    try testing.expectEqual(@as(u64, 64), arm_a.last_word.?.population); // A's reply saw its own 64
    try testing.expectEqual(@as(u64, 128), arm_b.last_word.?.population); // B's saw both
    var minted_a: [96]u64 = undefined;
    var minted_b: [96]u64 = undefined;
    for (&minted_a) |*m| {
        m.* = (try a.allocateBlock()).idx;
        if (arm_a.window.wantsTopup()) _ = arm_a.topup();
    }
    for (&minted_b) |*m| {
        m.* = (try b.allocateBlock()).idx;
        if (arm_b.window.wantsTopup()) _ = arm_b.topup();
    }
    for (minted_a) |x| for (minted_b) |y| try testing.expect(x != y);
    try testing.expectEqual(@as(u64, 4), h.ledger.writerCount() + 1 + 1); // two writers + the holder
    // An unreachable holder at an EMPTY window: the mint's own pull meets it
    // and answers the retryable class — PlaneRefused, never a latched
    // StorageFull (the window stays empty; nothing was exhausted).
    var drained: Grants = .{};
    arm_a.window.drain(&drained);
    sink_a.unreachable_next = 1;
    const exhausted0 = stats.block_grant_exhausted.load();
    try testing.expectError(error.PlaneRefused, a.allocateBlock());
    try testing.expectEqual(exhausted0 + 1, stats.block_grant_exhausted.load());
    try testing.expect(!a.freshSupplyExhausted());
    _ = try a.allocateBlock(); // the next mint's pull lands: minted from the fresh grant
    try testing.expect(!a.freshSupplyExhausted());
    // The single-flight latch: a top-up in flight answers not_asked.
    arm_b.window.topup_inflight.store(1, .release);
    var d2: Grants = .{};
    arm_b.window.drain(&d2);
    try testing.expectEqual(TopupOutcome.not_asked, arm_b.topup());
    arm_b.window.topup_inflight.store(0, .release);
    // The deferred class rides a refused drain at the holder.
    var j: data_bitmap.RamJournal = .{ .gpa = testing.allocator };
    defer j.deinit();
    bm.journal = j.sink();
    j.refuse_next = 1;
    const pop_before = bm.populationNow();
    try testing.expectEqual(TopupOutcome.deferred, arm_b.topup());
    try testing.expectEqual(pop_before, bm.populationNow()); // the bits were given back
    try testing.expectEqual(TopupOutcome.landed, arm_b.topup());
    try testing.expectEqual(classifyTopupAnswer(.refused), TopupOutcome.refused);
}

test "a_poisoned_window_declaration_is_refused_before_any_walk; a crashed incarnation's remainder is released at the re-hold and a live writer's declared window is adopted: deferred ≡ released + adopted + pending" {
    const a = try testAlloc(512);
    defer a.deinit();
    var i: u64 = 0;
    while (i < 8) : (i += 1) _ = try a.allocateBlock();
    const bm = try testBitmap(a);
    defer bm.deinit();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm };
    defer h.ledger.deinit();
    // The predecessor's RAM ledger granted 8..72 to writer 2 and 72..136 to
    // a writer that died with it; the successor's ledger is empty, so the
    // bitmap shows 128 SET bits nothing references and no grant names.
    try testing.expect(bm.setRun(8, 128) == 128);
    bm.sealDerivation(); // the successor's arm: the bits above are its derivation
    var referenced = [_]u64{ 0xFF, 0, 0, 0, 0, 0, 0, 0 };
    var granted = [_]u64{ 0, 0, 0, 0, 0, 0, 0, 0 };
    h.ledger.openRangesInto(&granted);
    var leaks: std.ArrayList(u64) = .empty;
    defer leaks.deinit(testing.allocator);
    const d = try bm.verifyBitmap(&referenced, &granted, &leaks);
    try testing.expectEqual(@as(u64, 128), d.leak);
    var dl = try DeferredLeaks.init(testing.allocator, 512);
    defer dl.deinit();
    dl.deferLeaks(leaks.items);
    try testing.expectEqual(@as(u64, 128), dl.pendingCount());
    try testing.expect(dl.closureHolds());
    // Writer 2's declaration (its window 8..72, minus 4 minted-unpublished
    // in flight at 8..12 that it also declares): screened, then adopted.
    const decl = [_]BlockGrant{ .{ .start = 8, .len = 4 }, .{ .start = 12, .len = 60 } };
    try testing.expect(screenWindowDecl(&decl, 512));
    const rej0 = counters.tripwireCount("data_alloc_bitmap_decls_rejected");
    stats.data_alloc_bitmap_decls_rejected.resetLogBudgetForTest();
    log.testing.expectErrorLogs(1);
    try testing.expect(!screenWindowDecl(&.{ .{ .start = 12, .len = 60 }, .{ .start = 8, .len = 4 } }, 512)); // not ascending
    try log.testing.expectAllFired();
    try testing.expectEqual(rej0 + 1, counters.tripwireCount("data_alloc_bitmap_decls_rejected"));
    const bad = [_][]const BlockGrant{
        &.{.{ .start = 500, .len = 20 }}, // past the end
        &.{.{ .start = std.math.maxInt(u64), .len = 2 }}, // wrap
        &.{ .{ .start = 8, .len = 10 }, .{ .start = 12, .len = 4 } }, // overlap
        &.{.{ .start = 8, .len = 0 }}, // empty
    };
    for (bad) |b| {
        stats.data_alloc_bitmap_decls_rejected.resetLogBudgetForTest();
        log.testing.expectErrorLogs(1);
        try testing.expect(!screenWindowDecl(b, 512));
        try log.testing.expectAllFired();
    }
    try testing.expectEqual(rej0 + 5, counters.tripwireCount("data_alloc_bitmap_decls_rejected"));
    try testing.expectEqual(@as(u64, 64), dl.adoptDeclared(&h.ledger, bm, 2, &decl).adopted);
    try testing.expect(h.ledger.isGranted(8) and h.ledger.isGranted(71) and !h.ledger.isGranted(72));
    try testing.expectEqual(@as(u64, 72), h.ledger.grantFrontier());
    try testing.expectEqual(@as(u64, 64), dl.pendingCount());
    try testing.expect(dl.closureHolds());
    // The holder alone (the dead writer recovered, writer 2 departed):
    // the exact census references none of the remainder (the dead
    // writer's 72..136) — released.
    const converged = dl.convergeDeferred(bm, &referenced);
    try testing.expectEqual(@as(u64, 64), converged.released);
    try testing.expectEqual(@as(u64, 0), converged.referenced);
    try testing.expect(!bm.isSet(72) and !bm.isSet(135) and bm.isSet(71));
    try testing.expectEqual(@as(u64, 0), dl.pendingCount());
    try testing.expect(dl.closureHolds());
    try testing.expectEqual(@as(u64, 128), dl.deferred);
    try testing.expectEqual(@as(u64, 64 + 64), dl.released + dl.adopted);
    // The successor's first carve lands above the adopted frontier (72),
    // never inside the dead grant's window below it … and the dead writer's
    // death revokes nothing (its grants were never adopted).
    const first = h.blockGrant(9, 0, 0).granted.grants.buf[0];
    try testing.expectEqual(@as(u64, 72), first.start);
    try testing.expectEqual(@as(u64, 0), h.revokeDeadWriter(3, 1));
    // The adopted writer's leave returns the adopted blocks.
    try testing.expectEqual(@as(u64, 64), h.ledger.releaseWriter(bm, 2));
}

test "a deferred candidate a late shipped free settled and this term re-carved is never released by the exact census: the predecessor's pages carried block 40 (granted, never declared); B's free of it arrives at the successor (the ladder clears it through the sink), the successor carves it into a fresh grant; the sole writer's census then finds it SET and unreferenced — a live grant, not the predecessor's remainder" {
    const a = try testAlloc(512);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    a.finish_free_sink = bm.finishFreeSink();
    // The derivation: the predecessor's page carried 40 (no delta, no move
    // — `loadRegionImage`'s take), beyond the refs census.
    try testing.expect(a.holderTakeBit(40));
    var dl = try DeferredLeaks.init(testing.allocator, 512);
    defer dl.deinit();
    dl.deferLeaks(&.{40});
    // The late free under this term (the executor's row 7: seeded, the
    // ladder, the sink's CLEAR), then this term's carve takes it again.
    a.fsckSetRefcount(40, 1);
    try testing.expectEqual(block_alloc.BeginFree.terminal, try a.freeBlock(40));
    try testing.expect(!bm.isSet(40));
    try testing.expectEqual(@as(u64, 40), bm.carveRun(40, 1).?.start);
    // The exact census (no live peer) references nothing.
    const referenced: [8]u64 = @splat(0);
    const settled0 = stats.data_alloc_bitmap_leaks_settled.load();
    const converged = dl.convergeDeferred(bm, &referenced);
    try testing.expectEqual(@as(u64, 0), converged.released);
    try testing.expectEqual(@as(u64, 1), converged.settled);
    try testing.expectEqual(settled0 + 1, stats.data_alloc_bitmap_leaks_settled.load());
    try testing.expect(bm.isSet(40)); // the fresh grant keeps its bit
    try testing.expectEqual(@as(u64, 0), dl.pendingCount());
    try testing.expect(dl.closureHolds());
}

test "a declaration never re-learns a block THIS term cleared (0003 §AQ.3): the successor re-learns a declared run its derivation left clear; the writer returns part of it and ships a free of another block while its next word — naming both — is in flight; that stale word re-learns neither (block_grant_stale_declared_blocks), while a declared block the derivation left clear and nothing moved is still re-learnt" {
    const a = try testAlloc(512);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    a.finish_free_sink = bm.finishFreeSink();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm };
    defer h.ledger.deinit();
    var dl = try DeferredLeaks.init(testing.allocator, 512);
    defer dl.deinit();
    bm.sealDerivation();
    // The first word: 64..80 (a window the pages never carried) re-learnt.
    try testing.expectEqual(@as(u64, 16), dl.adoptDeclared(&h.ledger, bm, 2, &.{.{ .start = 64, .len = 16 }}).relearned);
    _ = h.ledger.syncWriter(2, &.{.{ .start = 64, .len = 16 }});
    // The word in flight names 64..80 and 100; meanwhile the writer returns
    // 72..80 and this term's ladder frees 64 (minted, published, shipped).
    try testing.expectEqual(@as(?u32, 8), h.ledger.returnBlocks(bm, 2, 72, 8));
    _ = h.ledger.syncWriter(2, &.{.{ .start = 65, .len = 7 }});
    a.fsckSetRefcount(64, 1);
    try testing.expectEqual(block_alloc.BeginFree.terminal, try a.freeBlock(64));
    try testing.expect(!bm.isSet(64) and !bm.isSet(72));
    const stale0 = stats.block_grant_stale_declared_blocks.load();
    const out = dl.adoptDeclared(&h.ledger, bm, 2, &.{ .{ .start = 64, .len = 16 }, .{ .start = 100, .len = 1 } });
    try testing.expectEqual(@as(u64, 1), out.relearned); // 100 alone
    try testing.expectEqual(stale0 + 1 + 8, stats.block_grant_stale_declared_blocks.load());
    try testing.expect(!bm.isSet(64) and !bm.isSet(72) and !bm.isSet(79) and bm.isSet(100));
}

test "THE KVDA PAGE SINK'S TWO OUTCOMES (rung 10 item 2): a holder carves two grants, its pages land at the cadence, a third carve lands only in its ring; it dies. The successor that folds page + ring starts with every granted bit SET and the live writer's declaration RE-LEARNS NOTHING (adopted = the window, relearned 0); a successor whose predecessor's page never landed (the fallback) re-learns exactly the declared blocks the page did not carry — SET under its own term, journaled, adopted — and the counter reads them" {
    const gpa = testing.allocator;
    // The predecessor: 512 blocks, three carves to writer 7 (the first two
    // on the page, the third in the ring only).
    const a = try testAlloc(512);
    defer a.deinit();
    const pred = try testBitmap(a);
    defer pred.deinit();
    var ring: data_bitmap.RamJournal = .{ .gpa = gpa };
    defer ring.deinit();
    pred.journal = ring.sink();
    var h: HolderGrants = .{ .ledger = try Ledger.init(gpa, 16), .bitmap = pred };
    defer h.ledger.deinit();
    const g1 = h.blockGrant(7, 64, 0).granted.grants.buf[0];
    const g2 = h.blockGrant(7, 64, 0).granted.grants.buf[0];
    const region = try gpa.alloc(u8, @intCast(data_bitmap.regionLen(512)));
    defer gpa.free(region);
    @memset(region, 0);
    var set1 = try pred.takeDirtyPlan(5);
    defer set1.deinit();
    set1.applyToRegion(pred, region);
    const g3 = h.blockGrant(7, 64, 0).granted.grants.buf[0];
    try testing.expectEqual(@as(usize, 0), pred.queuedDeltas()); // every carve drained before its reply
    const recs = try ring.replayRecords(gpa);
    defer data_bitmap.RamJournal.freeReplay(gpa, recs);
    // The writer minted 10 of g1 and declares the rest of all three.
    const decl = [_]BlockGrant{ .{ .start = g1.start + 10, .len = g1.len - 10 }, .{ .start = g2.start, .len = g2.len }, .{ .start = g3.start, .len = g3.len } };
    try testing.expect(screenWindowDecl(&decl, 512));
    const relearned0 = stats.block_grant_relearned_from_windows.load();

    // Successor 1: page + ring fold.
    {
        const sa = try testAlloc(512);
        defer sa.deinit();
        const s = try DataBitmap.init(gpa, sa, .{ .vol_tag = 0x61, .term = 2, .blocks = 512, .ring_capacity = data_bitmap.ringCapacity(BLOCK_GRANT_FLOOR, 4, 64) });
        defer s.deinit();
        var sj: data_bitmap.RamJournal = .{ .gpa = gpa };
        defer sj.deinit();
        s.journal = sj.sink();
        _ = try s.loadRegionImage(region);
        try testing.expectEqual(@as(u64, 128), s.populationNow());
        _ = try s.replay(recs, 1);
        try testing.expectEqual(@as(u64, 192), s.populationNow());
        var sh: HolderGrants = .{ .ledger = try Ledger.init(gpa, 16), .bitmap = s };
        defer sh.ledger.deinit();
        var dl = try DeferredLeaks.init(gpa, 512);
        defer dl.deinit();
        var leaks: std.ArrayList(u64) = .empty;
        defer leaks.deinit(gpa);
        var referenced: [8]u64 = @splat(0);
        var granted: [8]u64 = @splat(0);
        const drift = try s.verifyBitmap(&referenced, &granted, &leaks);
        try testing.expectEqual(@as(u64, 192), drift.leak);
        dl.deferLeaks(leaks.items);
        const out = dl.adoptDeclared(&sh.ledger, s, 7, &decl);
        try testing.expectEqual(@as(u64, 182), out.adopted);
        try testing.expectEqual(@as(u64, 0), out.relearned);
        try testing.expectEqual(@as(u64, 10), dl.pendingCount()); // the 10 minted-unreferenced blocks
        try testing.expectEqual(@as(usize, 0), sj.entries.items.len); // nothing re-journaled
        try testing.expect(sh.ledger.isGranted(g3.start) and sh.ledger.isGranted(g3.end() - 1));
    }
    // Successor 2: the page alone (the ring never folded — a carve the
    // page did not carry): g3's 64 blocks read CLEAR and are re-learnt.
    {
        const sa = try testAlloc(512);
        defer sa.deinit();
        const s = try DataBitmap.init(gpa, sa, .{ .vol_tag = 0x61, .term = 2, .blocks = 512, .ring_capacity = data_bitmap.ringCapacity(BLOCK_GRANT_FLOOR, 4, 64) });
        defer s.deinit();
        var sj: data_bitmap.RamJournal = .{ .gpa = gpa };
        defer sj.deinit();
        s.journal = sj.sink();
        _ = try s.loadRegionImage(region);
        try testing.expectEqual(@as(u64, 128), s.populationNow());
        var sh: HolderGrants = .{ .ledger = try Ledger.init(gpa, 16), .bitmap = s };
        defer sh.ledger.deinit();
        var dl = try DeferredLeaks.init(gpa, 512);
        defer dl.deinit();
        var leaks: std.ArrayList(u64) = .empty;
        defer leaks.deinit(gpa);
        var referenced: [8]u64 = @splat(0);
        var granted: [8]u64 = @splat(0);
        _ = try s.verifyBitmap(&referenced, &granted, &leaks);
        dl.deferLeaks(leaks.items);
        const out = dl.adoptDeclared(&sh.ledger, s, 7, &decl);
        try testing.expectEqual(@as(u64, 118), out.adopted);
        try testing.expectEqual(@as(u64, 64), out.relearned);
        try testing.expectEqual(@as(u64, 192), s.populationNow());
        try testing.expect(s.isSet(g3.start) and s.isSet(g3.end() - 1));
        // Every re-learnt bit was journaled under the successor's term
        // (the holder drains at the declaration).
        try testing.expectEqual(DataBitmap.DrainOutcome.drained, s.drain());
        var journaled: u64 = 0;
        for (sj.entries.items) |e| {
            try testing.expect(e.delta.set and e.delta.term == 2);
            journaled += e.delta.len;
        }
        try testing.expectEqual(@as(u64, 64), journaled);
        try testing.expect(sh.ledger.isGranted(g3.start));
        try testing.expectEqual(relearned0 + 64, stats.block_grant_relearned_from_windows.load());
    }
}

test "held_block_ranges: the declaration is the unconsumed window plus the in-flight registrations, coalesced ascending" {
    const a = try testAlloc(128);
    defer a.deinit();
    var w: GrantWindow = .{};
    try testing.expect(w.install(.{ .start = 10, .len = 4 }));
    try testing.expect(w.install(.{ .start = 20, .len = 2 }));
    _ = w.mint(); // 10 minted
    var g1 = block_alloc.InflightAllocGuard.register(a, 10); // in flight
    defer g1.deinit();
    var g2 = block_alloc.InflightAllocGuard.register(a, 50);
    defer g2.deinit();
    var out: std.ArrayList(BlockGrant) = .empty;
    defer out.deinit(testing.allocator);
    try heldBlockRanges(&w, a, testing.allocator, &out);
    try testing.expectEqual(@as(usize, 3), out.items.len);
    try testing.expectEqual(BlockGrant{ .start = 10, .len = 4 }, out.items[0]); // 10 in flight + 11..14 window
    try testing.expectEqual(BlockGrant{ .start = 20, .len = 2 }, out.items[1]);
    try testing.expectEqual(BlockGrant{ .start = 50, .len = 1 }, out.items[2]);
    try testing.expect(screenWindowDecl(out.items, 128));
}

test "the grant drains BEFORE it carves (rung 10): a ring filled by a free storm under a refusing window defers the grant without moving a bit and without the SET tripwire; once the window admits, the next ask drains the storm's CLEARs and carves" {
    const gpa = testing.allocator;
    const a = try testAlloc(1024);
    defer a.deinit();
    // Capacity 2: the storm's CLEARs (two separated runs) fill it.
    const bm = try DataBitmap.init(gpa, a, .{ .vol_tag = 0x62, .term = 1, .blocks = 1024, .ring_capacity = 2 });
    defer bm.deinit();
    var j: data_bitmap.RamJournal = .{ .gpa = gpa };
    defer j.deinit();
    bm.journal = j.sink();
    var h: HolderGrants = .{ .ledger = try Ledger.init(gpa, 16), .bitmap = bm };
    defer h.ledger.deinit();
    // Two runs minted and freed again while the window refuses: the ring
    // holds exactly their two CLEARs.
    try testing.expectEqual(@as(u32, 64), bm.setRun(0, 64));
    try testing.expectEqual(@as(u32, 64), bm.setRun(128, 64));
    try testing.expectEqual(DataBitmap.DrainOutcome.drained, bm.drain());
    // The window refuses the next entry (the ask's pre-drain).
    j.refuse_next = 1;
    try testing.expectEqual(@as(u32, 64), bm.clearRun(0, 64));
    try testing.expectEqual(@as(u32, 64), bm.clearRun(128, 64));
    try testing.expectEqual(@as(usize, 2), bm.queuedDeltas());
    try testing.expect(bm.ringFull());
    const trip0 = counters.tripwireCount("data_alloc_bitmap_set_dropped");
    const deferred0 = stats.block_grant_deferred.load();
    const grants0 = stats.block_grants.load();
    const pop0 = bm.populationNow();
    // The ask: the first drain is refused, the ring stays full, the grant
    // defers — no carve, no tripwire, the table empty.
    try testing.expect(h.blockGrant(7, 0, 0) == .deferred);
    try testing.expectEqual(deferred0 + 1, stats.block_grant_deferred.load());
    try testing.expectEqual(grants0, stats.block_grants.load());
    try testing.expectEqual(pop0, bm.populationNow());
    try testing.expectEqual(trip0, counters.tripwireCount("data_alloc_bitmap_set_dropped"));
    try testing.expectEqual(@as(u64, 0), h.ledger.openCount());
    // The window admits: the next ask drains the two CLEARs, carves, and
    // journals its SET before the reply.
    const r = h.blockGrant(7, 0, 0);
    try testing.expect(r == .granted);
    try testing.expectEqual(@as(u64, 64), r.granted.grants.slice()[0].len);
    // The two mints' SETs, then the storm's two CLEARs, then the carve.
    try testing.expectEqual(@as(usize, 5), j.entries.items.len);
    try testing.expect(!j.entries.items[2].delta.set and !j.entries.items[3].delta.set and j.entries.items[4].delta.set);
    try testing.expectEqual(@as(usize, 0), bm.queuedDeltas());
    try testing.expectEqual(trip0, counters.tripwireCount("data_alloc_bitmap_set_dropped"));
}

test "the aging store (rung 9 F17): a holder's own window over a fragmented volume under sustained overwrite — every consumed grant retires at the next ask, the table never fills, no mint reads an empty window as StorageFull while a clear bit remains (the shipped ledger kept 1,024 consumed slots: `block_grant_deferred` 7,669 and 96 ENOSPC per leg at 25 % fill)" {
    const gpa = testing.allocator;
    const blocks: u64 = 256;
    const a = try testAlloc(blocks);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    // A 64-slot table (the product's 1,024 reaches the same wall in one
    // leg): the law is that consumed grants never occupy it.
    var h: HolderGrants = .{ .ledger = try Ledger.init(gpa, 64), .bitmap = bm };
    defer h.ledger.deinit();
    var arm: WriterArm = .{ .capacity_blocks = blocks };
    var sink: LocalSink = .{ .holder = &h, .writer = 0, .window = &arm.window };
    arm.sink = sink.sink();
    a.grant_source = arm.grantSource();
    a.finish_free_sink = bm.finishFreeSink();
    const deferred0 = stats.block_grant_deferred.load();
    const exhausted0 = stats.block_grant_exhausted.load();
    // Eight files of sixteen blocks: the live set is half the volume.
    var live: [128]u64 = undefined;
    for (&live) |*b| b.* = (try a.allocateBlock()).idx;
    // Sustained overwrite in a scattered order (the stripes of eight files
    // interleaved): every lap mints 128 fresh blocks and frees the 128
    // displaced ones, so the clear bits fragment and the carves shrink.
    var lap: usize = 0;
    var mints: u64 = 0;
    while (lap < 40) : (lap += 1) {
        var k: usize = 0;
        while (k < live.len) : (k += 1) {
            const i = (k * 37) % live.len; // 37 ⊥ 128: a permutation
            const m = a.allocateBlock() catch |e| {
                std.debug.print("lap {d} mint {d}: {t} with {d} clear bits, {d} open grants, window {d}\n", .{ lap, mints, e, blocks - bm.populationNow(), h.ledger.openCount(), arm.window.remaining() });
                return e;
            };
            mints += 1;
            try testing.expectEqual(block_alloc.BeginFree.terminal, try a.freeBlock(live[i]));
            live[i] = m.idx;
        }
    }
    try testing.expectEqual(@as(u64, 40 * 128), mints);
    // The table holds OPEN grants only: at most the window's ranges plus
    // the carve in hand, never the leg's history.
    try testing.expect(h.ledger.openCount() <= GRANTS_MAX + 1);
    try testing.expectEqual(deferred0, stats.block_grant_deferred.load());
    try testing.expectEqual(exhausted0, stats.block_grant_exhausted.load());
    try testing.expect(!a.freshSupplyExhausted());
    try testing.expect(stats.block_grant_consumed_retired.load() > 0);
    // The population is the live set plus what the window still holds.
    try testing.expectEqual(live.len + arm.window.remaining(), bm.populationNow());
}

test "an empty window with another minter's INLINE top-up in flight: the lost racer waits for the carve and mints from it (never StorageFull, never PlaneRefused); over a wire sink the lost racer is the retryable class" {
    const io = testing.io;
    const a = try testAlloc(256);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm };
    defer h.ledger.deinit();
    var gate: Atomic(u32) = .init(0);
    var arm: WriterArm = .{ .capacity_blocks = 256 };
    var sink: LocalSink = .{ .holder = &h, .writer = 0, .window = &arm.window, .ask_gate = &gate };
    arm.sink = sink.sink();
    a.grant_source = arm.grantSource();
    const Holder = struct {
        fn run(w: *WriterArm) void {
            _ = w.topup(); // holds the latch until the gate opens
        }
    };
    var fut = io.concurrent(Holder.run, .{&arm}) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return testkit.skip(@src(), .no_concurrency, "the executor refused a unit of concurrency"),
    };
    while (arm.window.topup_inflight.load(.acquire) == 0) std.atomic.spinLoopHint();
    const Opener = struct {
        fn run(g: *Atomic(u32)) void {
            g.store(1, .release);
        }
    };
    var opener = io.concurrent(Opener.run, .{&gate}) catch |err| switch (err) {
        error.ConcurrencyUnavailable => return testkit.skip(@src(), .no_concurrency, "the executor refused a unit of concurrency"),
    };
    const waits0 = stats.block_grant_topup_waits.load();
    const m = try a.allocateBlock(); // the window is empty and the latch held: wait, then mint
    fut.await(io);
    opener.await(io);
    try testing.expectEqual(@as(u64, 0), m.idx);
    try testing.expectEqual(waits0 + 1, stats.block_grant_topup_waits.load());
    try testing.expectEqual(@as(u64, 63), arm.window.remaining());
    // A wire sink (the ask parks): the lost racer answers retry, never a wait.
    var wired = sink.sink();
    wired.inline_answer = false;
    arm.sink = wired;
    var drained: Grants = .{};
    arm.window.drain(&drained);
    arm.window.topup_inflight.store(1, .release);
    try testing.expectEqual(block_alloc.MintAnswer.retry, arm.mintBlock().answer);
    arm.window.topup_inflight.store(0, .release);
    try testing.expectEqual(waits0 + 1, stats.block_grant_topup_waits.load());
}

test "a minter that lost the latch to a winner PARKED mid-carve on the SAME lane parks too and mints from the carve: the lane runs its other fibers meanwhile (decision 0001 amendment; rung-10-fsync-route's wedge — the spinning racer held the lane the winner needed)" {
    if (@import("builtin").os.tag == .linux) try sameLaneRacerParks() else return testkit.skip(@src(), .no_linux, "SqzIo's lanes are Linux only");
}

/// The body above, analyzed on Linux only (`SqzIo` is Linux only).
fn sameLaneRacerParks() !void {
    const exec = @import("../../exec/exec.zig");
    const clock = @import("../../core/clock.zig");
    const sqz = try exec.SqzIo.testInstance();
    defer sqz.deinit();
    const io = sqz.io();
    const a = try testAlloc(256);
    defer a.deinit();
    const bm = try testBitmap(a);
    defer bm.deinit();
    var h: HolderGrants = .{ .ledger = try Ledger.init(testing.allocator, 16), .bitmap = bm };
    defer h.ledger.deinit();
    // The gate parks the asker's FIBER (the production carve's park point:
    // its delta journal's ticket on the journal lane).
    var gate: Atomic(u32) = .init(0);
    var arm: WriterArm = .{ .capacity_blocks = 256 };
    var sink: LocalSink = .{ .holder = &h, .writer = 0, .window = &arm.window, .ask_gate = &gate, .gate_io = io };
    arm.sink = sink.sink();
    a.grant_source = arm.grantSource();
    arm.routeWaits(io);
    const lane = sqz.metaLanes()[0];
    const S = struct {
        fn winner(w: *WriterArm) TopupOutcome {
            return w.topup();
        }
        fn racer(al: *BlockAllocator) block_alloc.AllocError!block_alloc.Minted {
            return al.allocateBlock();
        }
        fn bystander(ran: *Atomic(u32)) void {
            ran.store(1, .release);
        }
    };
    const waits0 = stats.block_grant_topup_waits.load();
    // The winner takes the latch and parks at the gate, on lane 0.
    var winner = try sqz.spawnOn(lane, S.winner, .{&arm});
    while (arm.window.topup_inflight.load(.acquire) == 0) std.Thread.yield() catch {};
    // The racer on the SAME lane: an empty window, the latch held — it waits.
    var racer = try sqz.spawnOn(lane, S.racer, .{a});
    while (stats.block_grant_topup_waits.load() == waits0) std.Thread.yield() catch {};
    // THE LAW: with both parked the lane is free — a bystander homed there
    // runs. A racer that spun would hold the lane for ever (the winner can
    // never run to release the latch); the bound is a diagnostic.
    var ran: Atomic(u32) = .init(0);
    var by = try sqz.spawnOn(lane, S.bystander, .{&ran});
    const deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
    while (ran.load(.acquire) == 0) {
        if (clock.monotonicNs() >= deadline) {
            std.debug.print("the racer spinning on the latch holds its lane thread: the bystander never ran\n", .{});
            // Let the spinner out (the gate, then the latch it spins on)
            // so the lane can be joined; the verdict stands.
            gate.store(1, .release);
            io.futexWake(u32, &gate.raw, 1);
            arm.window.topup_inflight.store(0, .release);
            _ = winner.await(io);
            _ = racer.await(io) catch {};
            by.await(io);
            return error.TestExpectedEqual;
        }
        std.Thread.yield() catch {};
    }
    by.await(io);
    // The gate opens: the winner carves and releases the latch; the racer
    // wakes and mints from the carve.
    gate.store(1, .release);
    io.futexWake(u32, &gate.raw, 1);
    try testing.expectEqual(TopupOutcome.landed, winner.await(io));
    const m = try racer.await(io);
    try testing.expectEqual(@as(u64, 0), m.idx);
    try testing.expectEqual(waits0 + 1, stats.block_grant_topup_waits.load());
    try testing.expectEqual(@as(u64, 63), arm.window.remaining());
}
