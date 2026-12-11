//! THE ONE CACHE CORE (owner's design direction 2026-10-21): one LRU model
//! used in one direction for reading and reversed for writing. The read
//! cache is `Cache(DataGrain, DropSink)` (`data/read_cache.zig`): on
//! eviction the bytes are DROPPED — the device still has them. The write
//! cache is `Cache(Resident, PromoteSink)` over the staging ring: on
//! eviction the resident is PROMOTED to the data volumes before its memory
//! is released. Nothing direction-specific lives here: the core owns the
//! recency order, the bound, the epoch validation and the eviction
//! protocol; the instance owns the bytes (a slab slot it owns, a ring
//! segment it does not) through its `Entry` and its `Sink`. PORTABLE; it
//! imports no plane.
//!
//! `Cache(Entry, Sink)`:
//!   - `Entry` is a plain value with `key: Key` (`Key.hash() u64` over the
//!     WHOLE key — the index's hash, distinct per entry —, `Key.eql()`,
//!     and optionally `Key.shardHash() u64`), `ino: u64`, `epoch: u64` (the
//!     inode's lease/witness epoch it was filled under) and `bytes: u32`
//!     (the memory it charges). The shard is `shardHash() & mask` when the
//!     Key declares it (a hash over PART of the key — a block, not the
//!     grain — keeps related entries in one shard so `lookupMany` and a
//!     ranged invalidation take one lock), else `hash() & mask`. The two
//!     must differ when related keys share a shard: one hash for both
//!     made every grain of a block one probe cluster of the shard's map.
//!   - `Sink` has `onEvict(*Sink, *const Entry, Why) Outcome` and the
//!     comptime `runs_under_lock`. A sink that runs under the lock (the
//!     drop sink: a slot's reference released, never blocking) is called
//!     with the shard held and must answer `.released`. A sink that may
//!     park (the promote sink: a DMA, a flush) runs OUTSIDE the lock under
//!     the EVICTION PROTOCOL: the victim is marked `evicting` and stays
//!     INDEXED and SERVABLE while the sink runs (a resident is visible until
//!     its bytes are on the volume), then under the lock it is removed on
//!     `.released` or, on `.kept` (the sink failed), relinked at the head
//!     and the pass BACKS OFF (`Progress.kept`) — bytes are never lost.
//!   - LRU is EXACT within a shard: an intrusive doubly linked list over a
//!     preallocated item table; a hit's touch unlinks and relinks at the
//!     head under the shard's spin lock (O(1), no allocation); the shard
//!     over its share evicts its tail. The approximation is the sharding
//!     alone — `S` shards split the bound evenly and keys hash uniformly,
//!     so a victim is the oldest of a 1/S slice, not of the whole (a
//!     shard's tail may be younger than another's by the hash's skew). No
//!     frequency, no second chance (owner ruling 2026-10-21).
//!   - Epoch validation on lookup: with an `EpochSource` bound, an entry
//!     whose inode's epoch moved since its fill is a STALE REFUSAL — not
//!     served, evicted through the sink (the read view's and the lease
//!     epoch's law: a mutation of the inode's records or custody since the
//!     fill may have made the bytes the wrong ones).
//!   - The bound: `derivedBound(pct, RAM, budget)` = the `*_PCT` knob's
//!     share of SYSTEM RAM, scaled down with the budget authority's
//!     ceiling when that ceiling is below the solo 70 % (a cgroup cage, a
//!     fleet share); the authority's pressure levels re-derive it live —
//!     Yellow freezes growth (`insert(.., .freeze)` evicts first), Red
//!     sheds to the authority's target through the component's `shed`.
//!
//! Memory (the idle-RSS law, `docs/evidence/rung-10-idle-rss.md`): the
//! item table holds the RESERVATION's entries (`Items.max` — what the
//! bound may grow to) in a lazily materialized mapping (`mem/lazy.zig`)
//! taken by a bump cursor, so an unreached reservation is never resident;
//! the INDEX (the key and inode maps: hashed, so touched all over, and
//! written whole at their allocation) holds the entries the shard HAS —
//! seeded at `INDEX_SEED_ITEMS`, doubled by the insert that finds it full,
//! up to what the live bound admits (`Items.indexFor`). Sized by the
//! reservation, the read cache's index over 25 % of a 109 GiB machine was
//! 672 MiB of an idle daemon whose bound was 23 MB; sized by the bound,
//! an empty default-budget mount still wrote 1 GB of the two caches'
//! indexes.
//!
//! The striped lock makes the touch-vs-evict race a locked section, not a
//! lock-free protocol: a touch and an eviction of one item serialize on
//! the shard, so no model is owed (the tier that pins bytes across the
//! lock — the read cache's slab — proves its own pin-vs-free order).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Atomic = std.atomic.Value;
const assert = std.debug.assert;

const counters = @import("../core/counters.zig");
const derive = @import("../core/derive.zig");
const budget = @import("budget.zig");
const lazy = @import("lazy.zig");
const jc = @import("../meta/journal_core.zig");

/// `max(next_pow2(cores), 16)`, halved while `bound / shards < min_shard`
/// (never below 1): a shard must hold enough entries that colliding keys
/// coexist (the hot tier's lesson: one block per shard refetched 6.1 k
/// times on a fitting set).
pub fn shardsFor(cores: u32, bound: u64, min_shard: u64) u32 {
    var n: u32 = @intCast(@max(derive.nextPow2(cores), 16));
    while (n > 1 and bound / n < min_shard) n /= 2;
    return n;
}

/// The solo budget's share of RAM (`budget.resolveBudgetFrom`: 70 %).
pub const SOLO_BUDGET_TENTHS: u64 = 7;

/// `pct % × min(RAM, budget ÷ 0.7)`: the percentage of SYSTEM RAM the knob
/// names, scaled down with the authority's ceiling when it is below the
/// solo 70 % so the cache keeps its proportion of what the budget may
/// spend. 0 % is off.
pub fn derivedBound(pct: u64, total_ram: u64, budget_bytes: u64) u64 {
    assert(pct <= 100);
    const base = @min(total_ram, budget_bytes / SOLO_BUDGET_TENTHS *| 10);
    return @intCast(@as(u128, base) * pct / 100);
}

pub fn resolveBound(pct: u64, facts: derive.Facts, budget_bytes: u64) u64 {
    return derivedBound(pct, facts.total_ram, budget_bytes);
}

/// A shard's index starts at this many entries (an idle 32-shard read
/// cache's two maps: ≈ 1.3 MiB) and doubles on demand: ≤ log2(bound's ÷
/// seed) doublings a shard over the instance's life.
pub const INDEX_SEED_ITEMS: usize = 1024;

/// A shard's entry counts. The item table holds `max` (the reservation's
/// entries; lazily materialized, so an unreached reservation costs
/// nothing); the index grows to what a bound admits — `bound / shards /
/// entry_floor + slack` (the smallest entry and the in-flight headroom
/// the instance's own `max` formula carries), at most `max`. `entry_floor`
/// 0: the index is the table, sized at init.
pub const Items = struct {
    max: usize,
    entry_floor: u64 = 0,
    slack: usize = 0,

    pub fn indexFor(self: Items, bound: u64, shards: u32) usize {
        if (self.entry_floor == 0) return self.max;
        const admitted = bound / @max(shards, 1) / self.entry_floor;
        return @intCast(@min(@as(u64, self.max), admitted +| self.slack));
    }
};

/// Why the sink is handed an entry.
pub const Why = enum(u8) {
    /// The shard is over its share (an insert, `evictUntil`, a shed).
    bound,
    /// The inode's epoch moved since the fill (a lookup's refusal).
    stale,
    /// `invalidate*`: the caller declared the entry's bytes superseded.
    invalidate,
    /// The instance is going away.
    deinit,
};

pub const Outcome = enum(u8) {
    /// The memory may be released: the core drops the entry.
    released,
    /// The sink could not take the bytes (a promotion failed): the entry
    /// stays, relinked at the head, and the pass backs off.
    kept,
};

/// An eviction pass's result.
pub const Progress = struct {
    released: u32 = 0,
    kept: u32 = 0,
};

/// The insert-time validation (the read path's incarnation `still`), run
/// under the shard lock at the visibility point. `null` call = always.
pub const Validate = struct {
    ctx: ?*anyopaque = null,
    call: ?*const fn (ctx: ?*anyopaque) bool = null,

    pub const always: Validate = .{};

    pub fn run(self: Validate) bool {
        const f = self.call orelse return true;
        return f(self.ctx);
    }
};

/// The inode epoch a lookup validates against (`lease_epoch.load`, the
/// witness's `genOf`, a test's table).
pub const EpochSource = struct {
    ctx: ?*anyopaque = null,
    call: *const fn (ctx: ?*anyopaque, ino: u64) u64,
};

pub const InsertOutcome = enum(u8) {
    inserted,
    /// The key is held: the instance invalidates it first if it means to
    /// replace (two steps, so a blocking sink never runs under an insert).
    exists,
    /// The validation refused, or the bound is 0, or no entry slot could
    /// be made (every tail kept by its sink).
    refused,
};

pub const InsertOptions = struct {
    validate: Validate = .always,
    /// Yellow: net-zero growth — the bound is the shard's bytes at entry.
    freeze: bool = false,
};

/// The per-instance instruments (the `.stats` family the instance exports).
pub const Stats = struct {
    hits: counters.ShardedCounter = .{},
    misses: counters.ShardedCounter = .{},
    fills: counters.ShardedCounter = .{},
    evictions: counters.ShardedCounter = .{},
    stale_refusals: counters.ShardedCounter = .{},
    invalidations: counters.ShardedCounter = .{},
    sink_released: counters.ShardedCounter = .{},
    sink_kept: counters.ShardedCounter = .{},
    insert_refusals: counters.ShardedCounter = .{},
    /// Live entries a census walk visited (a census costs the live
    /// entries, never the capacity).
    census_visits: counters.ShardedCounter = .{},
    /// A shard's index doubled (an insert found it full under the bound).
    index_growths: counters.ShardedCounter = .{},
    bytes: counters.Gauge = .{},
    bound_bytes: counters.Gauge = .{},
    shards: counters.Gauge = .{},

    /// The family's keys, each prefixed (`<prefix>_hits`, …), inside the
    /// caller's braces.
    pub fn writeJson(self: *const Stats, w: *std.Io.Writer, prefix: []const u8) std.Io.Writer.Error!void {
        try w.print("\"{s}_hits\":{d},\"{s}_misses\":{d},\"{s}_fills\":{d},\"{s}_evictions\":{d},\"{s}_stale_refusals\":{d},\"{s}_invalidations\":{d},\"{s}_sink_released\":{d},\"{s}_sink_kept\":{d},\"{s}_insert_refusals\":{d},\"{s}_census_visits\":{d},\"{s}_index_growths\":{d},\"{s}_bytes\":{d},\"{s}_bound_bytes\":{d},\"{s}_shards\":{d}", .{
            prefix, self.hits.load(),
            prefix, self.misses.load(),
            prefix, self.fills.load(),
            prefix, self.evictions.load(),
            prefix, self.stale_refusals.load(),
            prefix, self.invalidations.load(),
            prefix, self.sink_released.load(),
            prefix, self.sink_kept.load(),
            prefix, self.insert_refusals.load(),
            prefix, self.census_visits.load(),
            prefix, self.index_growths.load(),
            prefix, self.bytes.load(),
            prefix, self.bound_bytes.load(),
            prefix, self.shards.load(),
        });
    }
};

const NIL: u32 = std.math.maxInt(u32);

/// A census cursor over a sharded instance: the shard in the high half,
/// the walk's generation in the low half (0 = a new walk).
pub const Cursor = packed struct(u64) {
    slot: u32,
    shard: u32,

    pub fn pack(self: Cursor) u64 {
        return @bitCast(self);
    }

    pub fn unpack(v: u64) Cursor {
        return @bitCast(v);
    }
};

pub fn Cache(comptime Entry: type, comptime Sink: type) type {
    comptime {
        if (!@hasDecl(Entry, "Key")) @compileError(@typeName(Entry) ++ " needs a `Key` type with hash() and eql()");
        if (!@hasField(Entry, "key") or !@hasField(Entry, "ino") or !@hasField(Entry, "epoch") or !@hasField(Entry, "bytes")) @compileError(@typeName(Entry) ++ " needs fields key, ino, epoch, bytes");
        if (!@hasDecl(Sink, "onEvict")) @compileError(@typeName(Sink) ++ " needs onEvict(*Sink, *const Entry, Why) Outcome");
        if (!@hasDecl(Sink, "runs_under_lock")) @compileError(@typeName(Sink) ++ " needs `pub const runs_under_lock: bool`");
    }
    return struct {
        const Self = @This();
        pub const Key = Entry.Key;
        const under_lock: bool = Sink.runs_under_lock;

        const KeyContext = struct {
            pub fn hash(_: KeyContext, k: Key) u64 {
                return k.hash();
            }
            pub fn eql(_: KeyContext, a: Key, b: Key) bool {
                return a.eql(b);
            }
        };
        const KeyMap = std.HashMapUnmanaged(Key, u32, KeyContext, std.hash_map.default_max_load_percentage);
        const InoMap = std.AutoHashMapUnmanaged(u64, u32);

        /// `.free` is the ZERO value: an item table is page-allocated and
        /// never initialized, so an item never taken is a zero page the
        /// kernel has not backed (an idle instance costs its live items,
        /// not its reservation — the first cut's memset of a 27 GiB
        /// reservation's table was 511 MB of RSS per idle daemon).
        const State = enum(u8) { free = 0, live, evicting };

        const Item = struct {
            entry: Entry = undefined,
            prev: u32 = NIL,
            next: u32 = NIL,
            ino_prev: u32 = NIL,
            ino_next: u32 = NIL,
            /// The census generation that last visited this item.
            seen: u32 = 0,
            state: State = .free,
        };

        pub const Shard = struct {
            lock: jc.SpinLock = .{},
            map: KeyMap = .empty,
            inos: InoMap = .empty,
            items: []Item,
            /// Entries the index holds room for: an insert that finds it
            /// full doubles it (to the bound's `Items.indexFor`), past
            /// that it finds no room.
            index_items: usize,
            /// Items `[0, fresh)` have been taken at least once; the rest
            /// are untouched zero pages. A freed item chains through
            /// `next` from `free_head`.
            fresh: u32 = 0,
            free_head: u32 = NIL,
            head: u32 = NIL,
            tail: u32 = NIL,
            bytes: Atomic(u64) align(std.atomic.cache_line) = .init(0),
            /// Live + in-flight-validating inserts in this shard. Incremented
            /// `.seq_cst` BEFORE `validate.run()` in `insert` and decremented
            /// `.release` on refusal or removal so `invalidateKeys` skips
            /// empty shards lock-free (Dekker pair with retire/publish).
            active: Atomic(u32) = .init(0),
            max_bytes: u64,

            fn hasRoom(s: *const Shard) bool {
                return (s.free_head != NIL or s.fresh < s.items.len) and s.map.count() < s.index_items;
            }

            /// A free item: the chain first, then the bump cursor.
            fn takeLocked(s: *Shard) ?u32 {
                if (s.free_head != NIL) {
                    const idx = s.free_head;
                    s.free_head = s.items[idx].next;
                    return idx;
                }
                if (s.fresh < s.items.len) {
                    const idx = s.fresh;
                    s.fresh += 1;
                    return idx;
                }
                return null;
            }

            fn linkHead(s: *Shard, idx: u32) void {
                const it = &s.items[idx];
                it.prev = NIL;
                it.next = s.head;
                if (s.head != NIL) s.items[s.head].prev = idx else s.tail = idx;
                s.head = idx;
            }

            fn unlink(s: *Shard, idx: u32) void {
                const it = &s.items[idx];
                if (it.prev != NIL) s.items[it.prev].next = it.next else s.head = it.next;
                if (it.next != NIL) s.items[it.next].prev = it.prev else s.tail = it.prev;
                it.prev = NIL;
                it.next = NIL;
            }

            fn touch(s: *Shard, idx: u32) void {
                if (s.head == idx) return;
                s.unlink(idx);
                s.linkHead(idx);
            }

            fn inoLink(s: *Shard, idx: u32) void {
                const it = &s.items[idx];
                const ino = it.entry.ino;
                const gop = s.inos.getOrPutAssumeCapacity(ino);
                it.ino_prev = NIL;
                it.ino_next = if (gop.found_existing) gop.value_ptr.* else NIL;
                if (it.ino_next != NIL) s.items[it.ino_next].ino_prev = idx;
                gop.value_ptr.* = idx;
            }

            fn inoUnlink(s: *Shard, idx: u32) void {
                const it = &s.items[idx];
                if (it.ino_prev != NIL) s.items[it.ino_prev].ino_next = it.ino_next else {
                    if (it.ino_next != NIL) s.inos.putAssumeCapacity(it.entry.ino, it.ino_next) else assert(s.inos.remove(it.entry.ino));
                }
                if (it.ino_next != NIL) s.items[it.ino_next].ino_prev = it.ino_prev;
                it.ino_prev = NIL;
                it.ino_next = NIL;
            }

            /// The oldest live (not evicting) item from the tail.
            fn victim(s: *Shard) ?u32 {
                var idx = s.tail;
                while (idx != NIL) : (idx = s.items[idx].prev) {
                    if (s.items[idx].state == .live) return idx;
                }
                return null;
            }

            fn removeLocked(s: *Shard, idx: u32) void {
                const it = &s.items[idx];
                assert(s.map.remove(it.entry.key));
                s.inoUnlink(idx);
                s.unlink(idx);
                _ = s.bytes.fetchSub(it.entry.bytes, .monotonic);
                _ = s.active.fetchSub(1, .release);
                it.state = .free;
                it.next = s.free_head;
                s.free_head = idx;
            }
        };

        gpa: Allocator,
        sink: *Sink,
        shards: []Shard,
        mask: u64,
        bound: u64,
        items: Items,
        epochs: ?EpochSource,
        stats: Stats = .{},
        /// Census generations (`censusNext`): one per walk, never 0.
        census_gen: Atomic(u32) = .init(0),

        /// `bound == 0` disables the instance (every lookup misses, every
        /// insert refuses). `items` sizes a shard's item table (the
        /// reservation, lazily) and its index (the bound's): the instance
        /// derives both from its smallest entry.
        pub fn init(gpa: Allocator, sink: *Sink, bound: u64, shard_count: u32, items: Items, epochs: ?EpochSource) Allocator.Error!*Self {
            assert(shard_count > 0 and std.math.isPowerOfTwo(shard_count) and items.max > 0);
            const self = try gpa.create(Self);
            errdefer gpa.destroy(self);
            const shards = try gpa.alloc(Shard, shard_count);
            errdefer gpa.free(shards);
            var built: usize = 0;
            errdefer for (shards[0..built]) |*s| destroyShard(gpa, s);
            const index_items = @max(if (items.entry_floor == 0) items.max else @min(items.indexFor(bound, shard_count), INDEX_SEED_ITEMS), 1);
            for (shards) |*s| {
                // Lazily materialized: zero pages until taken (`State.free`
                // is 0; a free item's other fields are never read).
                const table = try lazy.alloc(Item, items.max);
                errdefer lazy.free(Item, table);
                s.* = .{ .items = table, .index_items = index_items, .max_bytes = bound / shard_count };
                try s.map.ensureTotalCapacity(gpa, @intCast(index_items));
                try s.inos.ensureTotalCapacity(gpa, @intCast(index_items));
                built += 1;
            }
            self.* = .{ .gpa = gpa, .sink = sink, .shards = shards, .mask = shard_count - 1, .bound = bound, .items = items, .epochs = epochs };
            self.stats.shards.set(shard_count);
            self.stats.bound_bytes.set(bound);
            return self;
        }

        fn destroyShard(gpa: Allocator, s: *Shard) void {
            s.map.deinit(gpa);
            s.inos.deinit(gpa);
            lazy.free(Item, s.items);
        }

        /// Every live entry goes to the sink as `.deinit` (its answer is
        /// not consulted: the instance's storage is the instance's).
        pub fn deinit(self: *Self) void {
            for (self.shards) |*s| {
                // Only the items ever taken can be live: the rest are
                // untouched pages.
                for (s.items[0..s.fresh]) |*it| if (it.state != .free) {
                    _ = self.sink.onEvict(&it.entry, .deinit);
                };
                destroyShard(self.gpa, s);
            }
            self.gpa.free(self.shards);
            self.gpa.destroy(self);
        }

        pub fn enabled(self: *const Self) bool {
            return self.bound != 0;
        }

        /// Re-derive the bound live (the authority's budget moved: a fleet
        /// share changed, a cage was resized): the shards' shares follow
        /// (the index grows to a larger one on demand); a smaller one
        /// evicts down to it through the sink. Never turns a disabled
        /// instance on (its tables were sized for nothing).
        pub fn setBound(self: *Self, bound: u64) void {
            if (!self.enabled() or bound == self.bound) return;
            const b = @max(bound, 1);
            self.bound = b;
            for (self.shards) |*s| s.max_bytes = b / self.shards.len;
            self.stats.bound_bytes.set(b);
            if (self.currentBytes() > b) _ = self.evictUntil(b);
        }

        /// Under `s`'s lock: the size a full index doubles to (at most the
        /// live bound's), 0 when it is not full or may not grow.
        fn indexGrowthLocked(self: *const Self, s: *const Shard) usize {
            if (s.map.count() < s.index_items) return 0;
            const cap = self.items.indexFor(self.bound, @intCast(self.shards.len));
            if (s.index_items >= cap) return 0;
            return @min(s.index_items *| 2, cap);
        }

        /// Grow `s`'s index to `next` entries: the new maps allocated
        /// outside the shard lock, the live entries moved under it (O(live)
        /// — at most log2 times a shard) and the maps swapped. A concurrent
        /// grower that got there first wins (the work is dropped). True
        /// when the index holds `next` entries (grown here or by that
        /// grower); false on an allocation failure, which keeps the index.
        fn growShard(self: *Self, s: *Shard, next: usize) bool {
            var map: KeyMap = .empty;
            map.ensureTotalCapacity(self.gpa, @intCast(next)) catch return false;
            defer map.deinit(self.gpa);
            var inos: InoMap = .empty;
            inos.ensureTotalCapacity(self.gpa, @intCast(next)) catch return false;
            defer inos.deinit(self.gpa);
            s.lock.lock();
            defer s.lock.unlock();
            if (s.index_items >= next) return true;
            var it = s.map.iterator();
            while (it.next()) |e| map.putAssumeCapacityNoClobber(e.key_ptr.*, e.value_ptr.*);
            var ino_it = s.inos.iterator();
            while (ino_it.next()) |e| inos.putAssumeCapacityNoClobber(e.key_ptr.*, e.value_ptr.*);
            std.mem.swap(KeyMap, &s.map, &map);
            std.mem.swap(InoMap, &s.inos, &inos);
            s.index_items = next;
            self.stats.index_growths.inc();
            return true;
        }

        /// The entries a shard's index holds room for (tests).
        pub fn indexItems(self: *const Self, shard: usize) usize {
            return self.shards[shard].index_items;
        }

        pub fn shardIndex(self: *const Self, key: Key) usize {
            const h = if (@hasDecl(Key, "shardHash")) key.shardHash() else key.hash();
            return @intCast(h & self.mask);
        }

        fn shardOf(self: *Self, key: Key) *Shard {
            return &self.shards[self.shardIndex(key)];
        }

        fn stale(self: *Self, e: *const Entry) bool {
            const src = self.epochs orelse return false;
            return src.call(src.ctx, e.ino) != e.epoch;
        }

        // ---- lookups ----

        /// Find `key`: the visitor runs UNDER the shard lock with the entry
        /// (the instance pins its bytes there); the entry is touched to the
        /// head. A stale entry (its inode's epoch moved) is refused and
        /// evicted; absent ⇒ false. Dedicated single-key path avoids the
        /// 256 B `idxs` stack array on every 4 KiB grain hit.
        pub fn lookup(self: *Self, key: Key, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *const Entry) void) bool {
            if (!self.enabled()) return false;
            const s = self.shardOf(key);
            if (s.active.load(.acquire) == 0) {
                self.stats.misses.inc();
                return false;
            }
            var stale_idx: ?u32 = null;
            {
                s.lock.lock();
                defer s.lock.unlock();
                if (s.map.get(key)) |idx| {
                    const it = &s.items[idx];
                    if (self.stale(&it.entry)) {
                        self.stats.stale_refusals.inc();
                        if (it.state == .live) {
                            if (under_lock) self.releaseLocked(s, idx, .stale) else {
                                it.state = .evicting;
                                stale_idx = idx;
                            }
                        }
                    } else {
                        s.touch(idx);
                        visit(ctx, &it.entry);
                        self.stats.hits.inc();
                        return true;
                    }
                }
            }
            if (!under_lock) if (stale_idx) |idx| {
                _ = self.finishOutside(s, idx, .stale);
            };
            self.stats.misses.inc();
            return false;
        }

        /// `lookup` for keys of ONE shard under one lock: every key found
        /// and current ⇒ each visited (in order) and touched, `keys.len`;
        /// else nothing visited and the count of keys found. A stale key is
        /// refused and evicted like a single lookup.
        pub fn lookupMany(self: *Self, keys: []const Key, ctx: anytype, comptime visit: fn (@TypeOf(ctx), *const Entry) void) usize {
            if (!self.enabled() or keys.len == 0) return 0;
            const s = self.shardOf(keys[0]);
            if (s.active.load(.acquire) == 0) {
                self.stats.misses.inc();
                return 0;
            }
            var idxs: [64]u32 = undefined;
            var stale_idx: ?u32 = null;
            var found: usize = 0;
            {
                s.lock.lock();
                defer s.lock.unlock();
                for (keys, 0..) |k, i| {
                    assert(&self.shards[self.shardIndex(k)] == s);
                    const idx = s.map.get(k) orelse break;
                    const it = &s.items[idx];
                    if (self.stale(&it.entry)) {
                        self.stats.stale_refusals.inc();
                        if (it.state == .live) stale_idx = idx;
                        break;
                    }
                    if (i < idxs.len) idxs[i] = idx;
                    found += 1;
                }
                if (found == keys.len) {
                    for (keys, 0..) |k, i| {
                        const idx = if (i < idxs.len) idxs[i] else s.map.get(k).?;
                        s.touch(idx);
                        visit(ctx, &s.items[idx].entry);
                    }
                    self.stats.hits.inc();
                    return found;
                }
                if (stale_idx) |idx| {
                    if (under_lock) self.releaseLocked(s, idx, .stale) else s.items[idx].state = .evicting;
                }
            }
            if (!under_lock) if (stale_idx) |idx| {
                _ = self.finishOutside(s, idx, .stale);
            };
            self.stats.misses.inc();
            return found;
        }

        pub fn contains(self: *Self, key: Key) bool {
            if (!self.enabled()) return false;
            const s = self.shardOf(key);
            if (s.active.load(.acquire) == 0) return false;
            s.lock.lock();
            defer s.lock.unlock();
            return s.map.contains(key);
        }

        // ---- the eviction protocol ----

        /// Under the lock, a sink that runs under it: release and remove.
        fn releaseLocked(self: *Self, s: *Shard, idx: u32, why: Why) void {
            comptime assert(under_lock);
            const out = self.sink.onEvict(&s.items[idx].entry, why);
            assert(out == .released);
            self.stats.sink_released.inc();
            s.removeLocked(idx);
            self.stats.evictions.inc();
            if (why == .invalidate or why == .stale) self.stats.invalidations.inc();
        }

        /// Outside the lock, a sink that may park: run it on the marked
        /// item, then finalize under the lock. Returns true on release.
        fn finishOutside(self: *Self, s: *Shard, idx: u32, why: Why) bool {
            comptime assert(!under_lock);
            const out = self.sink.onEvict(&s.items[idx].entry, why);
            s.lock.lock();
            defer s.lock.unlock();
            assert(s.items[idx].state == .evicting);
            switch (out) {
                .released => {
                    self.stats.sink_released.inc();
                    s.removeLocked(idx);
                    self.stats.evictions.inc();
                    if (why == .invalidate or why == .stale) self.stats.invalidations.inc();
                    return true;
                },
                .kept => {
                    self.stats.sink_kept.inc();
                    s.items[idx].state = .live;
                    s.touch(idx);
                    return false;
                },
            }
        }

        /// Evict `s`'s tails until `s.bytes + need ≤ bound` (or a sink keeps
        /// its entry: back off). Called WITHOUT the lock held.
        fn evictShardTo(self: *Self, s: *Shard, bound: u64, need: u64) Progress {
            var p: Progress = .{};
            while (true) {
                s.lock.lock();
                if (s.bytes.load(.monotonic) + need <= bound) {
                    s.lock.unlock();
                    return p;
                }
                const idx = s.victim() orelse {
                    s.lock.unlock();
                    return p;
                };
                if (under_lock) {
                    self.releaseLocked(s, idx, .bound);
                    s.lock.unlock();
                    p.released += 1;
                    continue;
                }
                s.items[idx].state = .evicting;
                s.lock.unlock();
                if (self.finishOutside(s, idx, .bound)) {
                    p.released += 1;
                } else {
                    p.kept += 1;
                    return p;
                }
            }
        }

        // ---- inserts ----

        /// Insert `entry` at the head of its shard, evicting tails to make
        /// room (within the shard's share; with `freeze`, within its bytes
        /// at entry). The validation runs under the lock at the visibility
        /// point. `.exists` when the key is held (invalidate first).
        pub fn insert(self: *Self, entry: Entry, opts: InsertOptions) InsertOutcome {
            if (!self.enabled()) return .refused;
            const s = self.shardOf(entry.key);
            if (self.contains(entry.key)) return .exists;
            const bound = if (opts.freeze) @min(s.bytes.load(.monotonic), s.max_bytes) else s.max_bytes;
            // Room first (the sink may park: never under the lock the
            // validation needs), then the validated insert. A sink that
            // keeps its victim backs the insert off: one refusal, never a
            // storm of failing promotions down the tail.
            var attempts: u32 = 0;
            var allowed: u32 = 2;
            while (attempts < allowed) : (attempts += 1) {
                if (self.evictShardTo(s, @max(bound, entry.bytes), entry.bytes).kept > 0) break;
                s.lock.lock();
                if (s.map.contains(entry.key)) {
                    s.lock.unlock();
                    return .exists;
                }
                if (!s.hasRoom() or s.bytes.load(.monotonic) + entry.bytes > @max(bound, entry.bytes)) {
                    // A full index below the bound's doubles outside the
                    // lock, and a doubling that landed (this insert's or a
                    // concurrent grower's) gives the attempt back: an
                    // insert never refuses for an index that may still
                    // grow (a concurrent insert can fill the doubled index
                    // before this one relocks), and the refunds are bounded
                    // by the doublings to the cap (each one strictly grows
                    // it). A concurrent insert that took the bytes or the
                    // table's room: once more, then refuse.
                    const grow = self.indexGrowthLocked(s);
                    s.lock.unlock();
                    if (grow != 0 and self.growShard(s, grow)) allowed += 1;
                    continue;
                }
                defer s.lock.unlock();
                // Announce active BEFORE validate (SeqCst) so a concurrent
                // `invalidateKeys` reading `s.active.load(.seq_cst)` after its
                // retire/publish cannot skip `s.lock` and miss this deposit.
                _ = s.active.fetchAdd(1, .seq_cst);
                if (!opts.validate.run()) {
                    _ = s.active.fetchSub(1, .release);
                    self.stats.insert_refusals.inc();
                    return .refused;
                }
                const idx = s.takeLocked().?;
                s.items[idx] = .{ .entry = entry, .state = .live };
                s.map.putAssumeCapacity(entry.key, idx);
                s.inoLink(idx);
                s.linkHead(idx);
                _ = s.bytes.fetchAdd(entry.bytes, .monotonic);
                self.stats.fills.inc();
                self.stats.bytes.set(self.currentBytes());
                return .inserted;
            }
            self.stats.insert_refusals.inc();
            return .refused;
        }

        // ---- invalidation ----

        /// Drop `key` (through the sink, `.invalidate`); true when held.
        pub fn invalidateKey(self: *Self, key: Key) bool {
            if (!self.enabled()) return false;
            const s = self.shardOf(key);
            return self.invalidateKeys(s, &.{key}) > 0;
        }

        /// Drop every key of ONE shard that is held (one lock for the
        /// under-lock sink); returns the entries released.
        pub fn invalidateKeys(self: *Self, s: *Shard, keys: []const Key) u32 {
            if (s.active.load(.seq_cst) == 0) return 0;
            var released: u32 = 0;
            if (under_lock) {
                s.lock.lock();
                defer s.lock.unlock();
                for (keys) |k| {
                    const idx = s.map.get(k) orelse continue;
                    if (s.items[idx].state != .live) continue;
                    self.releaseLocked(s, idx, .invalidate);
                    released += 1;
                }
            } else {
                for (keys) |k| {
                    s.lock.lock();
                    const idx = s.map.get(k) orelse {
                        s.lock.unlock();
                        continue;
                    };
                    if (s.items[idx].state != .live) {
                        s.lock.unlock();
                        continue;
                    }
                    s.items[idx].state = .evicting;
                    s.lock.unlock();
                    if (self.finishOutside(s, idx, .invalidate)) released += 1;
                }
            }
            if (released > 0) self.stats.bytes.set(self.currentBytes());
            return released;
        }

        /// The shard of `key` (for `invalidateKeys` over keys the caller
        /// knows share one).
        pub fn shardFor(self: *Self, key: Key) *Shard {
            return self.shardOf(key);
        }

        /// Drop every entry of `ino` that `pick` selects (null = all),
        /// through the sink, in batches of 16 per lock hold (the chain is
        /// walked without mutation, then the batch is released — under the
        /// lock for an under-lock sink, outside it under the protocol); a
        /// kept entry ends the pass over its shard.
        pub fn invalidateIno(self: *Self, ino: u64, ctx: anytype, comptime pick: ?fn (@TypeOf(ctx), *const Entry) bool) Progress {
            var p: Progress = .{};
            if (!self.enabled()) return p;
            for (self.shards) |*s| {
                var batch: [16]u32 = undefined;
                while (true) {
                    var n: usize = 0;
                    s.lock.lock();
                    var idx = s.inos.get(ino) orelse NIL;
                    while (idx != NIL and n < batch.len) : (idx = s.items[idx].ino_next) {
                        const it = &s.items[idx];
                        if (it.state != .live) continue;
                        if (pick) |f| if (!f(ctx, &it.entry)) continue;
                        if (!under_lock) it.state = .evicting;
                        batch[n] = idx;
                        n += 1;
                    }
                    if (under_lock) {
                        for (batch[0..n]) |b| self.releaseLocked(s, b, .invalidate);
                        p.released += @intCast(n);
                        s.lock.unlock();
                        if (n < batch.len) break;
                        continue;
                    }
                    s.lock.unlock();
                    if (n == 0) break;
                    var kept = false;
                    for (batch[0..n]) |b| {
                        if (self.finishOutside(s, b, .invalidate)) p.released += 1 else {
                            p.kept += 1;
                            kept = true;
                        }
                    }
                    if (kept or n < batch.len) break;
                }
            }
            if (p.released > 0) self.stats.bytes.set(self.currentBytes());
            return p;
        }

        /// The census face: the next LIVE entry `pick` selects that this
        /// walk has not visited, as a COPY, one shard lock at a time, nothing
        /// allocated. The cursor is a `Cursor` — the shard above, the walk's
        /// generation below (0 = a new walk) — and the walk is over each
        /// shard's LRU LIST with a per-item visit mark, so a census costs
        /// the LIVE entries, never the item table's capacity (the first cut
        /// walked 7.1 M slots of an EMPTY cache per token recall and the
        /// recall-heavy rows ran 30× slower); a shard without entries costs
        /// one lock. An entry inserted or moved mid-walk is visited at most
        /// once more (a deposit behind the walk is the depositor's to settle).
        pub fn censusNext(self: *Self, cursor: *u64, ctx: anytype, comptime pick: fn (@TypeOf(ctx), *const Entry) bool) ?Entry {
            if (!self.enabled()) return null;
            var c = Cursor.unpack(cursor.*);
            if (c.slot == 0) c.slot = self.census_gen.fetchAdd(1, .monotonic) +% 1;
            if (c.slot == 0) c.slot = self.census_gen.fetchAdd(1, .monotonic) +% 1;
            const gen = c.slot;
            while (c.shard < self.shards.len) : (c.shard += 1) {
                const s = &self.shards[c.shard];
                s.lock.lock();
                defer s.lock.unlock();
                if (s.map.count() == 0) continue;
                var idx = s.head;
                while (idx != NIL) : (idx = s.items[idx].next) {
                    const it = &s.items[idx];
                    if (it.seen == gen) continue;
                    it.seen = gen;
                    self.stats.census_visits.inc();
                    if (pick(ctx, &it.entry)) {
                        cursor.* = (Cursor{ .shard = c.shard, .slot = gen }).pack();
                        return it.entry;
                    }
                }
            }
            cursor.* = (Cursor{ .shard = c.shard, .slot = gen }).pack();
            return null;
        }

        /// Evict the tail of `key`'s shard (one entry, through the sink);
        /// false when the shard is empty or its tail was kept.
        pub fn evictOne(self: *Self, key: Key) bool {
            if (!self.enabled()) return false;
            const s = self.shardOf(key);
            const bytes = s.bytes.load(.monotonic);
            if (bytes == 0) return false;
            return self.evictShardTo(s, bytes - 1, 0).released > 0;
        }

        // ---- the bound under pressure ----

        /// Evict tails across the shards until the entry bytes ≤ `target`
        /// (each shard to its proportional share), through the sink.
        pub fn evictUntil(self: *Self, target: u64) Progress {
            return self.evictShardsUntil(target, 0, 1);
        }

        /// `evictUntil` over the shards `first, first + stride, …` alone:
        /// `stride` callers with distinct `first` cover every shard once,
        /// so a sink that parks (the write cache's promotion: a DMA, a
        /// flush) overlaps its waits across shards while each shard keeps
        /// its exact LRU order and its share (one evictor per shard — two
        /// on one shard would each count the other's in-flight victims).
        pub fn evictShardsUntil(self: *Self, target: u64, first: usize, stride: usize) Progress {
            assert(stride >= 1);
            var p: Progress = .{};
            if (!self.enabled()) return p;
            const per_shard = target / self.shards.len;
            var i = first;
            while (i < self.shards.len) : (i += stride) {
                const q = self.evictShardTo(&self.shards[i], per_shard, 0);
                p.released += q.released;
                p.kept += q.kept;
            }
            self.stats.bytes.set(self.currentBytes());
            return p;
        }

        /// `evictUntil(current − bytes)`.
        pub fn shed(self: *Self, bytes: u64) Progress {
            return self.evictUntil(self.currentBytes() -| bytes);
        }

        pub fn currentBytes(self: *const Self) u64 {
            var n: u64 = 0;
            for (self.shards) |*s| n += s.bytes.load(.monotonic);
            return n;
        }

        /// The budget component: the instance's gauge (its RAM: resident
        /// slab bytes, a ring's segments) and trim; the shed is the core's
        /// `evictUntil`.
        pub fn component(self: *Self, name: []const u8, floor: u64, weight: u64, gauge: budget.Source, trim: ?budget.TrimFn) budget.Component {
            const c = budget.Component.init(name, @min(floor, self.bound), weight, gauge, .{ .ctx = self, .call = &shedFn });
            return if (trim) |t| c.withTrim(t) else c;
        }

        fn shedFn(ctx: *anyopaque, target: u64) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            _ = self.evictUntil(target);
        }
    };
}

// ---------------------------------------------------------------------------
// Tests.
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestKey = struct {
    ino: u64,
    off: u64,

    pub fn hash(self: TestKey) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&self));
    }
    /// The shard covers the ino alone: one ino's entries share a shard.
    pub fn shardHash(self: TestKey) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&self.ino));
    }
    pub fn eql(a: TestKey, b: TestKey) bool {
        return a.ino == b.ino and a.off == b.off;
    }
};

const TestEntry = struct {
    pub const Key = TestKey;
    key: Key,
    ino: u64,
    epoch: u64,
    bytes: u32,
    /// The instance's storage handle (a slot).
    slot: u32,
};

/// The read direction's sink: releases a slot's reference under the lock.
const DropSink = struct {
    pub const runs_under_lock = true;
    released: std.ArrayList(u32) = .empty,
    whys: std.ArrayList(Why) = .empty,

    pub fn onEvict(self: *DropSink, e: *const TestEntry, why: Why) Outcome {
        self.released.append(testing.allocator, e.slot) catch unreachable;
        self.whys.append(testing.allocator, why) catch unreachable;
        return .released;
    }
    fn deinit(self: *DropSink) void {
        self.released.deinit(testing.allocator);
        self.whys.deinit(testing.allocator);
    }
};

/// The write direction's sink: "promotes" outside the lock, may refuse.
const PromoteSink = struct {
    pub const runs_under_lock = false;
    promoted: std.ArrayList(u32) = .empty,
    refuse_slot: ?u32 = null,
    /// Set by the test while the sink runs: the entry must still be
    /// indexed (servable) at that moment.
    cache: ?*Cache(TestEntry, PromoteSink) = null,
    visible_during_sink: ?bool = null,

    pub fn onEvict(self: *PromoteSink, e: *const TestEntry, why: Why) Outcome {
        if (why != .deinit) {
            if (self.cache) |c| self.visible_during_sink = c.contains(e.key);
            if (self.refuse_slot == e.slot) return .kept;
        }
        self.promoted.append(testing.allocator, e.slot) catch unreachable;
        return .released;
    }
    fn deinit(self: *PromoteSink) void {
        self.promoted.deinit(testing.allocator);
    }
};

fn mk(ino: u64, off: u64, epoch: u64, bytes: u32, slot: u32) TestEntry {
    return .{ .key = .{ .ino = ino, .off = off }, .ino = ino, .epoch = epoch, .bytes = bytes, .slot = slot };
}

const Seen = struct {
    slots: std.ArrayList(u32) = .empty,
    fn visit(self: *Seen, e: *const TestEntry) void {
        self.slots.append(testing.allocator, e.slot) catch unreachable;
    }
};

test "tie: the bound is pct % of system RAM (100 GiB ⇒ 25 GiB at 25 %), scaled by the budget's ceiling below the solo 70 % (an 8 GiB cage budget ⇒ 2.86 GiB), 0 % off; shards halve to the min shard" {
    const gib = derive.GiB;
    try testing.expectEqual(@as(u64, 25 * gib), resolveBound(25, derive.Facts.synthetic(32, 100 * gib), 70 * gib));
    try testing.expectEqual(@as(u64, 8 * gib / 7 * 10 / 4), derivedBound(25, 100 * gib, 8 * gib));
    try testing.expectEqual(@as(u64, 0), derivedBound(0, 100 * gib, 70 * gib));
    try testing.expectEqual(@as(u64, 50 * gib), derivedBound(50, 100 * gib, 70 * gib));
    try testing.expectEqual(@as(u32, 16), shardsFor(1, 16 * derive.MiB, derive.MiB));
    try testing.expectEqual(@as(u32, 64), shardsFor(64, derive.GiB, derive.MiB));
    try testing.expectEqual(@as(u32, 4), shardsFor(64, 4 * derive.MiB, derive.MiB));
    try testing.expectEqual(@as(u32, 1), shardsFor(64, 0, derive.MiB));
}

test "the index holds the entries a shard HAS: seeded at min(INDEX_SEED_ITEMS, the bound's), doubled by the insert that finds it full up to `Items.indexFor` (bound / shards / entry_floor + slack, at most max; entry_floor 0: the table at init) — every entry survives each move (the key and the inode maps), a smaller bound never shrinks it" {
    try testing.expectEqual(@as(usize, 8 / 2 / 1 + 3), (Items{ .max = 1024, .entry_floor = 1, .slack = 3 }).indexFor(8, 2));
    try testing.expectEqual(@as(usize, 1024), (Items{ .max = 1024, .entry_floor = 1, .slack = 3 }).indexFor(1 << 20, 2));
    try testing.expectEqual(@as(usize, 77), (Items{ .max = 77 }).indexFor(1, 1));
    // The read cache's shape: 25 % of a 109 GiB machine reserved over 32
    // shards, a 64 MiB budget's 22 MiB bound: the index may grow to the
    // bound's, never the reservation's.
    const grain: u64 = 4096;
    const reservation: u64 = 109 * derive.GiB / 4;
    const read_items: Items = .{ .max = @intCast(reservation / 32 / grain + 17), .entry_floor = grain, .slack = 17 };
    try testing.expectEqual(@as(usize, 22 * derive.MiB / 32 / grain + 17), read_items.indexFor(22 * derive.MiB, 32));
    try testing.expectEqual(read_items.max, read_items.indexFor(reservation, 32));

    var sink: DropSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, DropSink);
    // A big bound starts at the seed.
    const big = try C.init(testing.allocator, &sink, 1 << 30, 1, .{ .max = 4096, .entry_floor = 1, .slack = 0 }, null);
    defer big.deinit();
    try testing.expectEqual(INDEX_SEED_ITEMS, big.indexItems(0));
    // The table sized at init when entry_floor is 0.
    const flat = try C.init(testing.allocator, &sink, 1 << 30, 1, .{ .max = 4096 }, null);
    defer flat.deinit();
    try testing.expectEqual(@as(usize, 4096), flat.indexItems(0));
    // ONE shard of 1-byte entries, reserved for 1024, bound 8.
    const c = try C.init(testing.allocator, &sink, 8, 1, .{ .max = 1024, .entry_floor = 1, .slack = 0 }, null);
    defer c.deinit();
    try testing.expectEqual(@as(usize, 8), c.indexItems(0));
    for (0..8) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1 + i % 2, i, 0, 1, @intCast(i)), .{}));
    c.setBound(40);
    try testing.expectEqual(@as(usize, 8), c.indexItems(0));
    for (8..40) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1 + i % 2, i, 0, 1, @intCast(i)), .{}));
    // 8 → 16 → 32 → 40 (the bound's), on demand.
    try testing.expectEqual(@as(usize, 40), c.indexItems(0));
    try testing.expectEqual(@as(u64, 3), c.stats.index_growths.load());
    try testing.expectEqual(@as(u64, 40), c.currentBytes());
    try testing.expectEqual(@as(usize, 0), sink.released.items.len);
    // Every entry still indexed by key AND by inode after three moves.
    for (0..40) |i| try testing.expect(c.contains(.{ .ino = 1 + i % 2, .off = i }));
    try testing.expectEqual(@as(u32, 20), c.invalidateIno(2, {}, null).released);
    try testing.expectEqual(@as(u64, 20), c.currentBytes());
    // Smaller never shrinks it; a larger bound grows it only on demand.
    c.setBound(4);
    try testing.expectEqual(@as(usize, 40), c.indexItems(0));
    try testing.expectEqual(@as(u64, 4), c.currentBytes());
    c.setBound(1 << 30);
    try testing.expectEqual(@as(usize, 40), c.indexItems(0));
    for (100..137) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(3, i, 0, 1, @intCast(i)), .{}));
    try testing.expectEqual(@as(usize, 80), c.indexItems(0));
}

test "the core (drop sink): exact LRU order under a counting seam — the tail is the least recently touched; a lookup touches; insert over the bound evicts the tail through the sink before the room is reused; `.exists` on a held key; stats" {
    var sink: DropSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, DropSink);
    // ONE shard, bound 4 entries of 1 byte.
    const c = try C.init(testing.allocator, &sink, 4, 1, .{ .max = 8 }, null);
    defer c.deinit();
    for (1..5) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(7, i, 0, 1, @intCast(i)), .{}));
    try testing.expectEqual(@as(u64, 4), c.currentBytes());
    try testing.expectEqual(InsertOutcome.exists, c.insert(mk(7, 2, 0, 1, 99), .{}));
    // Touch 1 (the oldest) so the order MRU→LRU is 1, 4, 3, 2.
    var seen: Seen = .{};
    defer seen.slots.deinit(testing.allocator);
    try testing.expect(c.lookup(.{ .ino = 7, .off = 1 }, &seen, Seen.visit));
    try testing.expectEqualSlices(u32, &.{1}, seen.slots.items);
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(7, 5, 0, 1, 5), .{}));
    try testing.expectEqualSlices(u32, &.{2}, sink.released.items);
    try testing.expectEqual(Why.bound, sink.whys.items[0]);
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(7, 6, 0, 1, 6), .{}));
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, sink.released.items);
    try testing.expect(c.contains(.{ .ino = 7, .off = 1 }));
    try testing.expect(!c.contains(.{ .ino = 7, .off = 3 }));
    // lookupMany: all-or-nothing, touched in order.
    seen.slots.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 2), c.lookupMany(&.{ .{ .ino = 7, .off = 4 }, .{ .ino = 7, .off = 1 } }, &seen, Seen.visit));
    try testing.expectEqualSlices(u32, &.{ 4, 1 }, seen.slots.items);
    seen.slots.clearRetainingCapacity();
    try testing.expectEqual(@as(usize, 1), c.lookupMany(&.{ .{ .ino = 7, .off = 4 }, .{ .ino = 7, .off = 3 } }, &seen, Seen.visit));
    try testing.expectEqual(@as(usize, 0), seen.slots.items.len);
    // Now MRU→LRU is 1, 4, 6, 5: the next victim is 5.
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(7, 8, 0, 1, 8), .{}));
    try testing.expectEqualSlices(u32, &.{ 2, 3, 5 }, sink.released.items);
    try testing.expectEqual(@as(u64, 2), c.stats.hits.load());
    try testing.expectEqual(@as(u64, 1), c.stats.misses.load());
    try testing.expectEqual(@as(u64, 7), c.stats.fills.load());
    try testing.expectEqual(@as(u64, 3), c.stats.evictions.load());
    try testing.expectEqual(@as(u64, 3), c.stats.sink_released.load());
    try testing.expectEqual(@as(u64, 4), c.stats.bytes.load());
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try c.stats.writeJson(&w, "t");
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"t_hits\":2") != null);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"t_bound_bytes\":4") != null);
}

test "the core: epoch validation on lookup — an entry filled under epoch E is served while its inode's epoch reads E and REFUSED (evicted through the sink as stale) once it moved; a freeze insert is net-zero growth; the validation refuses at the visibility point" {
    var sink: DropSink = .{};
    defer sink.deinit();
    const Epochs = struct {
        var table: [16]u64 = @splat(0);
        fn of(_: ?*anyopaque, ino: u64) u64 {
            return table[ino];
        }
    };
    Epochs.table = @splat(0);
    const C = Cache(TestEntry, DropSink);
    const c = try C.init(testing.allocator, &sink, 8, 1, .{ .max = 8 }, .{ .call = &Epochs.of });
    defer c.deinit();
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(3, 0, 0, 1, 30), .{}));
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(3, 1, 0, 1, 31), .{}));
    var seen: Seen = .{};
    defer seen.slots.deinit(testing.allocator);
    try testing.expect(c.lookup(.{ .ino = 3, .off = 0 }, &seen, Seen.visit));
    // A write on ino 3 bumps its epoch: both entries are stale on their next lookup.
    Epochs.table[3] = 1;
    try testing.expect(!c.lookup(.{ .ino = 3, .off = 0 }, &seen, Seen.visit));
    try testing.expectEqual(@as(u64, 1), c.stats.stale_refusals.load());
    try testing.expectEqualSlices(u32, &.{30}, sink.released.items);
    try testing.expectEqual(Why.stale, sink.whys.items[0]);
    try testing.expect(!c.contains(.{ .ino = 3, .off = 0 }));
    try testing.expect(c.contains(.{ .ino = 3, .off = 1 }));
    // A fill under the new epoch serves.
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(3, 0, 1, 1, 32), .{}));
    try testing.expect(c.lookup(.{ .ino = 3, .off = 0 }, &seen, Seen.visit));
    try testing.expectEqualSlices(u32, &.{ 30, 32 }, seen.slots.items);
    // Freeze: at 2 bytes, a frozen 1-byte insert evicts one first.
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(4, 0, 0, 1, 40), .{ .freeze = true }));
    try testing.expectEqual(@as(u64, 2), c.currentBytes());
    try testing.expectEqual(@as(usize, 2), sink.released.items.len);
    // The validation refuses: nothing inserted.
    const No = struct {
        fn no(_: ?*anyopaque) bool {
            return false;
        }
    };
    try testing.expectEqual(InsertOutcome.refused, c.insert(mk(5, 0, 0, 1, 50), .{ .validate = .{ .call = &No.no } }));
    try testing.expect(!c.contains(.{ .ino = 5, .off = 0 }));
    try testing.expectEqual(@as(u64, 1), c.stats.insert_refusals.load());
}

test "the core (promote sink): the sink runs OUTSIDE the lock with the entry still indexed and servable, BEFORE its memory is released; a `.kept` answer keeps the entry (relinked at the head) and the pass backs off; invalidate(ino) and a ranged invalidate go through the sink; evictUntil and shed; the component's shed" {
    var sink: PromoteSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, PromoteSink);
    const c = try C.init(testing.allocator, &sink, 4, 1, .{ .max = 8 }, null);
    defer c.deinit();
    sink.cache = c;
    for (1..5) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(9, i * 4096, 0, 1, @intCast(i)), .{}));
    // The 5th insert evicts slot 1 (the tail): the sink saw it indexed.
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(9, 5 * 4096, 0, 1, 5), .{}));
    try testing.expectEqualSlices(u32, &.{1}, sink.promoted.items);
    try testing.expectEqual(@as(?bool, true), sink.visible_during_sink);
    try testing.expect(!c.contains(.{ .ino = 9, .off = 4096 }));
    // The sink refuses slot 2 (the next tail): the insert backs off — 2
    // stays (now at the head), the insert found no room and refused.
    sink.refuse_slot = 2;
    try testing.expectEqual(InsertOutcome.refused, c.insert(mk(9, 6 * 4096, 0, 1, 6), .{}));
    try testing.expect(c.contains(.{ .ino = 9, .off = 2 * 4096 }));
    try testing.expectEqual(@as(u64, 1), c.stats.sink_kept.load());
    try testing.expectEqual(@as(u64, 4), c.currentBytes());
    // With the refusal lifted the next victim is 3 (2 moved to the head).
    sink.refuse_slot = null;
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(9, 6 * 4096, 0, 1, 6), .{}));
    try testing.expectEqualSlices(u32, &.{ 1, 3 }, sink.promoted.items);
    // A ranged invalidate on ino 9: offsets in [4 × 4096, 6 × 4096) = slots 4, 5.
    const Range = struct {
        fn pick(_: *const u8, e: *const TestEntry) bool {
            return e.key.off >= 4 * 4096 and e.key.off < 6 * 4096;
        }
    };
    const dummy: u8 = 0;
    const p = c.invalidateIno(9, &dummy, Range.pick);
    try testing.expectEqual(@as(u32, 2), p.released);
    try testing.expectEqual(@as(u32, 0), p.kept);
    try testing.expect(!c.contains(.{ .ino = 9, .off = 4 * 4096 }) and !c.contains(.{ .ino = 9, .off = 5 * 4096 }));
    try testing.expect(c.contains(.{ .ino = 9, .off = 2 * 4096 }) and c.contains(.{ .ino = 9, .off = 6 * 4096 }));
    try testing.expectEqual(@as(usize, 4), sink.promoted.items.len);
    // invalidate(ino) for the rest; another ino untouched.
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(10, 0, 0, 1, 100), .{}));
    const all = c.invalidateIno(9, &dummy, null);
    try testing.expectEqual(@as(u32, 2), all.released);
    try testing.expect(c.contains(.{ .ino = 10, .off = 0 }));
    try testing.expectEqual(@as(u64, 1), c.currentBytes());
    try testing.expectEqual(@as(u64, 4), c.stats.invalidations.load());
    // evictUntil / shed through the sink; the component's shed is the same.
    for (1..4) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(11, i, 0, 1, @intCast(200 + i)), .{}));
    try testing.expectEqual(@as(u64, 4), c.currentBytes());
    _ = c.shed(2);
    try testing.expectEqual(@as(u64, 2), c.currentBytes());
    const comp = c.component("test_cache", 64 * derive.MiB, 4, .{ .gauge = &c.stats.bytes }, null);
    try testing.expectEqualStrings("test_cache", comp.name);
    try testing.expectEqual(@as(u64, 4), comp.floor);
    comp.shed.?.call(comp.shed.?.ctx, 0);
    try testing.expectEqual(@as(u64, 0), c.currentBytes());
    try testing.expectEqual(@as(u64, 0), comp.current());
}

test "the core: evictShardsUntil drains the shards first, first + stride, … alone, each to its share — two strided callers together evict exactly what evictUntil does (the write cache's concurrent drain)" {
    var sink: DropSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, DropSink);
    const c = try C.init(testing.allocator, &sink, 64, 4, .{ .max = 64 }, null);
    defer c.deinit();
    for (0..32) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(@intCast(i), 0, 0, 1, @intCast(i)), .{}));
    var before: [4]u64 = undefined;
    for (c.shards, 0..) |*s, i| before[i] = s.bytes.load(.monotonic);
    // Stride 2 from shard 0: shards 0 and 2 drain to their share of 8
    // (2 each), shards 1 and 3 keep every entry.
    _ = c.evictShardsUntil(8, 0, 2);
    for (c.shards, 0..) |*s, i| try testing.expectEqual(if (i % 2 == 0) @min(before[i], 2) else before[i], s.bytes.load(.monotonic));
    _ = c.evictShardsUntil(8, 1, 2);
    for (c.shards, 0..) |*s, i| try testing.expectEqual(@min(before[i], 2), s.bytes.load(.monotonic));
    try testing.expectEqual(c.currentBytes(), c.stats.bytes.load());
}

test "the core: setBound re-derives the shards' shares live — a larger bound admits more, a smaller one evicts down through the sink; a disabled instance stays off" {
    var sink: DropSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, DropSink);
    const c = try C.init(testing.allocator, &sink, 2, 1, .{ .max = 8 }, null);
    defer c.deinit();
    for (1..3) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1, i, 0, 1, @intCast(i)), .{}));
    c.setBound(4);
    try testing.expectEqual(@as(u64, 4), c.stats.bound_bytes.load());
    for (3..5) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1, i, 0, 1, @intCast(i)), .{}));
    try testing.expectEqual(@as(u64, 4), c.currentBytes());
    try testing.expectEqual(@as(usize, 0), sink.released.items.len);
    c.setBound(1);
    try testing.expectEqual(@as(u64, 1), c.currentBytes());
    try testing.expectEqualSlices(u32, &.{ 1, 2, 3 }, sink.released.items);
    try testing.expect(c.contains(.{ .ino = 1, .off = 4 }));
    const off = try C.init(testing.allocator, &sink, 0, 1, .{ .max = 1 }, null);
    defer off.deinit();
    off.setBound(8);
    try testing.expect(!off.enabled());
}

test "the core: a census walks the LIVE entries once (never the capacity) — an empty instance visits nothing, three entries over a capacity of 8 cost three visits, every live entry is named exactly once, a new walk sees them again, a disabled instance names nothing" {
    var sink: DropSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, DropSink);
    const c = try C.init(testing.allocator, &sink, 8, 2, .{ .max = 8 }, null);
    defer c.deinit();
    const All = struct {
        fn pick(_: *const u8, _: *const TestEntry) bool {
            return true;
        }
    };
    const d: u8 = 0;
    var cursor: u64 = 0;
    try testing.expectEqual(@as(?TestEntry, null), c.censusNext(&cursor, &d, All.pick));
    try testing.expectEqual(@as(u64, 0), c.stats.census_visits.load());
    for (1..4) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(@intCast(i), 0, 0, 1, @intCast(i)), .{}));
    cursor = 0;
    var seen: [4]bool = @splat(false);
    var n: usize = 0;
    while (c.censusNext(&cursor, &d, All.pick)) |e| : (n += 1) {
        try testing.expect(!seen[e.slot]);
        seen[e.slot] = true;
    }
    try testing.expectEqual(@as(usize, 3), n);
    try testing.expectEqual(@as(u64, 3), c.stats.census_visits.load());
    // A second walk (a new cursor) names them again; the exhausted cursor
    // names nothing more.
    try testing.expectEqual(@as(?TestEntry, null), c.censusNext(&cursor, &d, All.pick));
    cursor = 0;
    n = 0;
    while (c.censusNext(&cursor, &d, All.pick)) |_| n += 1;
    try testing.expectEqual(@as(usize, 3), n);
    const off = try C.init(testing.allocator, &sink, 0, 1, .{ .max = 1 }, null);
    defer off.deinit();
    cursor = 0;
    try testing.expectEqual(@as(?TestEntry, null), off.censusNext(&cursor, &d, All.pick));
}

test "the core (promote sink): a STALE entry's lookup is a refusal that hands the entry to the outside-lock sink — `.kept` keeps it indexed (the bytes are not on the volume yet; the next lookup asks again), `.released` drops it; the lookup is a miss either way" {
    var sink: PromoteSink = .{};
    defer sink.deinit();
    const Epochs = struct {
        var table: [16]u64 = @splat(0);
        fn of(_: ?*anyopaque, ino: u64) u64 {
            return table[ino];
        }
    };
    Epochs.table = @splat(0);
    const C = Cache(TestEntry, PromoteSink);
    const c = try C.init(testing.allocator, &sink, 8, 1, .{ .max = 8 }, .{ .call = &Epochs.of });
    defer c.deinit();
    sink.cache = c;
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(5, 0, 0, 1, 50), .{}));
    var seen: Seen = .{};
    defer seen.slots.deinit(testing.allocator);
    try testing.expect(c.lookup(.{ .ino = 5, .off = 0 }, &seen, Seen.visit));
    // The inode's epoch moves; the sink cannot take the resident yet.
    Epochs.table[5] = 1;
    sink.refuse_slot = 50;
    try testing.expect(!c.lookup(.{ .ino = 5, .off = 0 }, &seen, Seen.visit));
    try testing.expectEqual(@as(u64, 1), c.stats.stale_refusals.load());
    try testing.expectEqual(@as(u64, 1), c.stats.sink_kept.load());
    try testing.expectEqual(@as(u64, 0), c.stats.evictions.load());
    try testing.expect(c.contains(.{ .ino = 5, .off = 0 }));
    try testing.expectEqual(@as(u64, 1), c.currentBytes());
    try testing.expectEqual(@as(?bool, true), sink.visible_during_sink);
    // Asked again on the next lookup; once the sink takes it, it is gone.
    sink.refuse_slot = null;
    try testing.expect(!c.lookup(.{ .ino = 5, .off = 0 }, &seen, Seen.visit));
    try testing.expectEqual(@as(u64, 2), c.stats.stale_refusals.load());
    try testing.expectEqualSlices(u32, &.{50}, sink.promoted.items);
    try testing.expect(!c.contains(.{ .ino = 5, .off = 0 }));
    try testing.expectEqual(@as(u64, 0), c.currentBytes());
    try testing.expectEqual(@as(u64, 1), c.stats.evictions.load());
    try testing.expectEqualSlices(u32, &.{50}, seen.slots.items);
}

test "the core: the item table materializes lazily — only items ever taken are touched (the bump cursor), freed items are reused through the chain before the cursor moves, and a full shard refuses" {
    var sink: DropSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, DropSink);
    const c = try C.init(testing.allocator, &sink, 64, 1, .{ .max = 4 }, null);
    defer c.deinit();
    const s = &c.shards[0];
    try testing.expectEqual(@as(u32, 0), s.fresh);
    for (1..4) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1, i, 0, 1, @intCast(i)), .{}));
    try testing.expectEqual(@as(u32, 3), s.fresh);
    try testing.expect(c.invalidateKey(.{ .ino = 1, .off = 2 }));
    try testing.expect(c.invalidateKey(.{ .ino = 1, .off = 3 }));
    // Two freed items chain; two inserts reuse them and the cursor stays.
    for (5..7) |i| try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1, i, 0, 1, @intCast(i)), .{}));
    try testing.expectEqual(@as(u32, 3), s.fresh);
    try testing.expectEqual(NIL, s.free_head);
    // The fourth item is the last; a fifth has no room (the bound admits
    // 64 bytes, the table 4 items) — refused, nothing evicted.
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1, 7, 0, 1, 7), .{}));
    try testing.expectEqual(@as(u32, 4), s.fresh);
    try testing.expectEqual(InsertOutcome.refused, c.insert(mk(1, 8, 0, 1, 8), .{}));
    try testing.expectEqual(@as(u64, 4), c.currentBytes());
    try testing.expectEqual(@as(usize, 2), sink.released.items.len);
}

test "the core: invalidateKey and invalidateKeys drop held keys through the sink and count; an absent key is nothing; a disabled instance (bound 0) misses, refuses and invalidates nothing" {
    var sink: DropSink = .{};
    defer sink.deinit();
    const C = Cache(TestEntry, DropSink);
    const c = try C.init(testing.allocator, &sink, 16, 2, .{ .max = 8 }, null);
    defer c.deinit();
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1, 0, 0, 2, 10), .{}));
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(1, 1, 0, 2, 11), .{}));
    try testing.expectEqual(InsertOutcome.inserted, c.insert(mk(2, 0, 0, 2, 20), .{}));
    try testing.expect(c.invalidateKey(.{ .ino = 1, .off = 0 }));
    try testing.expect(!c.invalidateKey(.{ .ino = 1, .off = 0 }));
    try testing.expectEqual(@as(u32, 1), c.invalidateKeys(c.shardFor(.{ .ino = 1, .off = 1 }), &.{ .{ .ino = 1, .off = 1 }, .{ .ino = 1, .off = 7 } }));
    try testing.expectEqualSlices(u32, &.{ 10, 11 }, sink.released.items);
    try testing.expectEqual(Why.invalidate, sink.whys.items[1]);
    try testing.expectEqual(@as(u64, 2), c.currentBytes());
    const off = try C.init(testing.allocator, &sink, 0, 1, .{ .max = 1 }, null);
    defer off.deinit();
    try testing.expect(!off.enabled());
    try testing.expectEqual(InsertOutcome.refused, off.insert(mk(1, 0, 0, 1, 1), .{}));
    try testing.expect(!off.contains(.{ .ino = 1, .off = 0 }));
    try testing.expect(!off.invalidateKey(.{ .ino = 1, .off = 0 }));
}

/// The race tests' sink: releases from any shard, counted.
const CountSink = struct {
    pub const runs_under_lock = true;
    released: Atomic(u64) = .init(0),

    pub fn onEvict(self: *CountSink, _: *const TestEntry, _: Why) Outcome {
        _ = self.released.fetchAdd(1, .monotonic);
        return .released;
    }
};

test "the core: a purge sees every live key across index doublings — two growers double two shards' indexes (16 → 2048) while a purger inserts keys into the same shards and drops them by key, by inode and through the census; every purged key is gone when its purge returns, every insert is indexed when it returns, no grower's key is lost from either map, the sink releases every insert once" {
    const C = Cache(TestEntry, CountSink);
    const per_grower: u64 = 1500;
    const Race = struct {
        c: *C,
        grow_ino: [2]u64,
        purge_ino: [2]u64,
        go: Atomic(bool) = .init(false),
        growers_done: Atomic(u32) = .init(0),
        violations: Atomic(u32) = .init(0),
        purger_inserts: Atomic(u64) = .init(0),
        rounds_in_growth: Atomic(u64) = .init(0),

        fn fail(r: *@This()) void {
            _ = r.violations.fetchAdd(1, .monotonic);
        }

        fn grower(r: *@This(), ino: u64) void {
            while (!r.go.load(.acquire)) std.atomic.spinLoopHint();
            for (0..per_grower) |i| if (r.c.insert(mk(ino, i, 0, 1, @intCast(i)), .{}) != .inserted) r.fail();
            _ = r.growers_done.fetchAdd(1, .release);
        }

        fn census(ino: *const u64, e: *const TestEntry) bool {
            return e.ino == ino.*;
        }

        fn purger(r: *@This()) void {
            r.go.store(true, .release);
            var round: u64 = 0;
            // Rounds until both growers are done (and at least one).
            while (round == 0 or r.growers_done.load(.acquire) < 2) : (round += 1) {
                if (r.growers_done.load(.acquire) < 2) _ = r.rounds_in_growth.fetchAdd(1, .monotonic);
                for (r.purge_ino) |ino| {
                    const base = round * 8;
                    for (0..8) |j| {
                        const e = mk(ino, base + j, 0, 1, 0);
                        if (r.c.insert(e, .{}) != .inserted) r.fail();
                        _ = r.purger_inserts.fetchAdd(1, .monotonic);
                        if (!r.c.contains(e.key)) r.fail();
                    }
                    switch (round % 3) {
                        // By key, one at a time.
                        0 => for (0..8) |j| {
                            const k: TestKey = .{ .ino = ino, .off = base + j };
                            if (!r.c.invalidateKey(k)) r.fail();
                            if (r.c.contains(k)) r.fail();
                        },
                        // By inode.
                        1 => if (r.c.invalidateIno(ino, {}, null).released != 8) r.fail(),
                        // Through the census (the recall's fallback).
                        else => {
                            var cursor: u64 = 0;
                            while (r.c.censusNext(&cursor, &ino, census)) |e| {
                                if (!r.c.invalidateKey(e.key)) r.fail();
                            }
                        },
                    }
                    for (0..8) |j| if (r.c.contains(.{ .ino = ino, .off = base + j })) r.fail();
                }
            }
        }
    };
    for (0..20) |_| {
        var sink: CountSink = .{};
        // Seeded at 16 entries a shard (bound 32 over 2 shards), then a
        // bound whose index is the whole table: every doubling on demand.
        const c = try C.init(testing.allocator, &sink, 32, 2, .{ .max = 4096, .entry_floor = 1, .slack = 0 }, null);
        defer c.deinit();
        try testing.expectEqual(@as(usize, 16), c.indexItems(0));
        c.setBound(1 << 30);
        var r: Race = .{ .c = c, .grow_ino = undefined, .purge_ino = undefined };
        // One grower and one purger inode per shard.
        var found: [2][2]u64 = .{ .{ 0, 0 }, .{ 0, 0 } };
        var have: [2]u8 = .{ 0, 0 };
        var ino: u64 = 1 << 32;
        while (have[0] < 2 or have[1] < 2) : (ino += 1) {
            const s = c.shardIndex(.{ .ino = ino, .off = 0 });
            if (have[s] < 2) {
                found[s][have[s]] = ino;
                have[s] += 1;
            }
        }
        r.grow_ino = .{ found[0][0], found[1][0] };
        r.purge_ino = .{ found[0][1], found[1][1] };
        const g0 = try std.Thread.spawn(.{}, Race.grower, .{ &r, r.grow_ino[0] });
        const g1 = try std.Thread.spawn(.{}, Race.grower, .{ &r, r.grow_ino[1] });
        r.purger();
        g0.join();
        g1.join();
        try testing.expectEqual(@as(u32, 0), r.violations.load(.monotonic));
        // 16 → 2048 in each shard: 7 doublings, all of them under the race.
        try testing.expectEqual(@as(u64, 14), c.stats.index_growths.load());
        try testing.expect(r.rounds_in_growth.load(.monotonic) > 0);
        // Every grower key indexed by key AND by inode.
        for (r.grow_ino) |g| {
            for (0..per_grower) |i| try testing.expect(c.contains(.{ .ino = g, .off = i }));
            try testing.expectEqual(@as(u32, @intCast(per_grower)), c.invalidateIno(g, {}, null).released);
        }
        try testing.expectEqual(@as(u64, 0), c.currentBytes());
        try testing.expectEqual(2 * per_grower + r.purger_inserts.load(.monotonic), sink.released.load(.monotonic));
    }
}
