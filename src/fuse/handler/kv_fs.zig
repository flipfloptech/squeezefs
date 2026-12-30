//! The filesystem: the POSIX must-implement set over the KV metadata
//! backend and the data plane (charter §5.1 keys and records, §5.2 journal
//! economy, §6.1 layouts and promotion, §6.2 the write admission, §6.3 the
//! read path, §6.4 fsync; `docs/porting/fuse_handlers_lanes.md` §5;
//! `fuse_abi_session.md` §6, §13 KILLPRIV_V2; `data_layouts.md` §2).
//!
//! Generic over a `Store` (comptime duck-typed, `assertStore`) AND a `Data`
//! face (`assertData`): the Linux `meta/backend.KvBackend` + `data/plane.
//! DataPlane` is the product binding (`handler.BackendFs`); the in-RAM
//! `MemStore` + `NoData` below runs the same POSIX suite on every host as
//! a set with NO data volumes (the honest posture of such a set: a file
//! lives inline and a write past `inline_max` is `EFBIG` — the largest
//! file the set can hold, counted `fuse_write_no_data_volume_refused`).
//!
//! THE LAYOUT RECORD is the v4 `layout.Layout` under the xattr `layout`
//! (decision 0002 rows 2, 95–97): inline (the payload IS the record),
//! staged (the ring entry `file_id ‖ ino`), packed (a tenant window),
//! striped (the inline block map). This module owns every layout-record
//! TRANSACTION — the write's routing (`inline` ≤ `inline_max`; `staged` ≤
//! one block when the set declares cache paths; else `striped`, promoting
//! the resident payload DURABLY to its own block BEFORE the type flip), the
//! truncate per kind (passthrough shrink of a packed tenant = the mapping
//! clip; a striped shrink clips the map — the kept tail is the extension
//! law's, written as zeros by the next grow), the destroy rider (`−ref` records ride the
//! corpse's destroy entry, every freed block through the reclaimer AFTER
//! the commit) — and the data plane supplies the block-level acts behind
//! them (the striped admission per piece, the reads, the own-block DMA,
//! the staging ring, the frees, the fsync legs, `df`). Every publish goes
//! through `layout.publishLayout` so the `+ref`/`−ref` diff rides the SAME
//! transaction (charter §5.6) and a block can never be named before its
//! `DmaProof` exists.
//!
//! Lock discipline (charter §2): this module is BELOW level (1) — the
//! lifecycle took the op guard, classified (`WriteArgs.class`) — and takes
//! the 4a object locks `I{ino}` / `D{parent,name}` through `dlm.Manager.
//! lockMany` as ONE canonical set per op; an op that discovers its targets
//! mid-flight (unlink's child, rename's victim) reads first WITHOUT guards,
//! locks the full set, then REVALIDATES under the guards before staging.
//! The held set travels into the transaction (`KvTx.holdGuards`) and the
//! conveyor drops it at the terminal outcome BEFORE the ack (D-3). A
//! striped write takes NO 4a guard across its data I/O: the pieces run
//! under the write path's level (3) and the inode's size claim is a
//! postlude transaction (SIZE NEVER LEADS DATA) judged against the plane's
//! per-ino SIZE EPOCH — a size-setting commit that landed between the
//! bytes' landing and the postlude leaves the write's end stale, and the
//! postlude claims nothing (`sizeClaimOf`; `data/size_epoch.zig`). A
//! TRUNCATE (SETATTR size, `O_TRUNC`) bumps that epoch under its guards
//! before its clip; it and the tree-mapped corpse mark take the data plane's
//! per-ino layout lock — level (3.7), `Data.lockLayout` — BEFORE the 4a
//! set and hold it until the commit landed: the layout record they read is
//! the one their commit lands on, against the plane's merges, sweeps and
//! promotions (the head's ONE authority; 0002 row 210). It drops before
//! `afterCommit`, whose synchronous sweep takes it again.
//!
//! Records: inode `ino ‖ 01` (`record.InodeValue`), dentry `parent ‖ 02 ‖
//! hash54 ‖ coll` (the GLOBAL child ino), xattr `ino ‖ 03 ‖ hash56 ‖ coll`
//! — user xattrs, `system.symlink` (the target) and `layout` share the
//! kind; the two reserved names are screened from every xattr op.
//!
//! Times are i64-ns stamps from the coarse realtime clock; the SETATTR echo
//! is ABSORBED through `economy.PendingTimes` (never blanket suppression);
//! nlink/ctime/mtime move only through `economy.stage*`. Readdir cookies are
//! `key.encodeReaddirCookie` (`3 + (hash54 << 8 | coll)`); `.` is offset 1,
//! `..` offset 2 — the parent of a directory is a RAM memo filled by every
//! lookup/mkdir/rename (the KV holds no parent pointer; the kernel never
//! asks about a directory it has not looked up, except the root, whose
//! `..` is itself).
//!
//! KILLPRIV_V2 (fuse_abi_session.md §13): on a WRITE flagged `FUSE_WRITE_
//! KILL_SUIDGID`, a SETATTR flagged `FATTR_KILL_SUIDGID` (truncate, chown)
//! and an O_TRUNC OPEN flagged `FUSE_OPEN_KILL_SUIDGID`: `S_ISUID` is always
//! cleared, `S_ISGID` only when `S_IXGRP` is set (sgid without group-exec is
//! the mandatory-locking marker — preserved), and `security.capability` is
//! dropped if present — folded into the op's ONE commit (`fuse_killpriv_
//! clears`). Without V2 the kernel sends a `GETXATTR("security.capability")`
//! per `write(2)` — half of every write-syscall-bound stream's requests.
//!
//! Unlinked corpses (`nlink == 0`) survive until the kernel's final FORGET
//! (an unlinked-open file is still readable), then join a RECLAIM batch
//! whose destroy is ONE journal entry per `RECLAIM_BATCH` inos packed under
//! the whole-entry cap with their `−ref` records (`inos.stageDestroy`,
//! `inos.packDestroyEntries`; the batched-destroy economy, `unlink ≤ 1.05
//! entries/op`). A forgotten corpse is unreachable by name and unknown to
//! the kernel, so its destroy needs no 4a guard and its apply may take one
//! leaf at a time (`KvTx.leafwise`, decision 0003 §BW). A corpse whose FORGET or
//! gather died with the daemon (`kill -9`) is found by the next mount's
//! sweep (`sweepCorpsesAtMount`: one pass over the inode tree for
//! `nlink == 0`, the same destroy rider) before any request is served.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const assert = std.debug.assert;

const abi = @import("../abi.zig");
const atime = @import("../atime.zig");
const codec = @import("../codec.zig");
const mount_options = @import("../mount_options.zig");
const filesystem = @import("filesystem.zig");
const op_guard = @import("op_guard.zig");
const op_trace = @import("op_trace.zig");
const errors = @import("../../core/errors.zig");
const counters = @import("../../core/counters.zig");
const u64_map = @import("../../core/u64_map.zig");
const checksum = @import("../../core/checksum.zig");
const clock = @import("../../core/clock.zig");
const log = @import("../../core/log.zig");
const key = @import("../../meta/key.zig");
const meta_journal = @import("../../meta/journal.zig");
const record = @import("../../meta/record.zig");
const tx = @import("../../meta/tx.zig");
const tree = @import("../../meta/tree.zig");
const node_cache = @import("../../meta/node_cache.zig");
const dlm = @import("../../meta/dlm.zig");
const lock_order = @import("../../sync/lock_order.zig");
const sync = @import("../../sync/sync.zig");
const economy = @import("../../meta/economy.zig");
const quota_types = @import("../../meta/quota/types.zig");
const quota_delta = @import("../../meta/quota/delta_codec.zig");
const quota_qsd = @import("../../meta/quota/qsd.zig");
const virtual_inodes = @import("virtual_inodes.zig");
const inode_flags = @import("inode_flags.zig");
const fiemap = @import("fiemap.zig");
const lease_epoch = @import("../../data/lease_epoch.zig");
const inos = @import("../../meta/inos.zig");
const jc = @import("../../meta/journal_core.zig");
const route_table = @import("../../meta/routing/route_table.zig");
const dir_place = @import("../../meta/routing/dir_place.zig");
const sym_handover = @import("../../meta/sym/slots/handover.zig");
const sym_acquire = @import("../../meta/sym/slots/acquire.zig");
const read_divert = @import("../../meta/sym/tokens/read_divert.zig");
const sym_xv = @import("../../meta/sym/xv.zig");
const kv_fs_stripes = @import("kv_fs_stripes.zig");
const layout = @import("../../data/layout.zig");
const read_path = @import("../../data/read_path.zig");
const staging = @import("../../data/staging.zig");
const kvmap = @import("../../data/kvmap.zig");
const block_refs = @import("../../data/block_refs.zig");
const pack = @import("../../data/pack.zig");
const write_admit = @import("../../data/write_admit.zig");
const seams = @import("../../data/write_seams.zig");
const size_epoch = @import("../../data/size_epoch.zig");
const fsync_mod = @import("../../data/fsync.zig");
const reclaim_mod = @import("../../data/reclaim.zig");
const ipc_wire = @import("../../ipc/wire.zig");
const ring_inodes = @import("../../ipc/ring_inodes.zig");
const wire_verbs = @import("../../wire/verbs.zig");

const Ctx = filesystem.Ctx;
const Error = filesystem.Error;
const InodeValue = record.InodeValue;
const S = economy.S;
const Layout = layout.Layout;
const Mapping = layout.Mapping;

/// The xattr that carries a file's layout record (charter §5.1).
pub const LAYOUT_XATTR: []const u8 = layout.LAYOUT_XATTR_NAME;
/// The Linux capability xattr KILLPRIV_V2 drops.
pub const CAPS_XATTR = economy.CAPS_XATTR;
/// `NAME_MAX`: `f_namelen` and every name op's ENAMETOOLONG bound.
pub const NAME_MAX: usize = record.NAME_MAX;
/// Corpses per destroy entry: the reclaim gather's measured fill (≈ 62 at
/// 100 k-op storms), so `1 + 1/64 + drain ≤ 1.05` entries per unlink.
pub const RECLAIM_BATCH: usize = 64;
/// The mount sweep's scan page over the inode tree: a page of ≈ 100 B
/// inode records fits one node read; the sweep is one pass.
pub const SWEEP_PAGE: usize = 1024;
/// `statfs.f_frsize`/`f_bsize`: the page — the unit the kernel's `df`
/// arithmetic expects and the inline bound's unit.
pub const STATFS_BSIZE: u32 = 4096;
/// `f_ffree`: inos are a monotone 64-bit watermark, never reused; the
/// report is the remaining watermark space (an over-report, never under).
pub const INO_SPACE: u64 = 1 << 56;

/// 64 per-thread cache-line-aligned lanes (8 KiB per mount): eliminates
/// cross-core atomic RMW bouncing across concurrent writers even when all
/// writers target a single routing slot.
const ACTIVE_WRITE_LANES: usize = 64;
/// 32 u32 slot buckets per 128 B lane: matches `std.atomic.cache_line` with
/// zero padding while preserving slot selectivity for `isSlotDataClean`.
const ACTIVE_WRITE_BUCKETS: usize = 32;

const ActiveWriteLane = struct {
    buckets: [ACTIVE_WRITE_BUCKETS]std.atomic.Value(u32) align(std.atomic.cache_line) = @splat(.init(0)),
};

const UNASSIGNED_WRITE_LANE: u8 = std.math.maxInt(u8);
var next_active_write_lane: std.atomic.Value(u32) = .init(0);
threadlocal var tls_active_write_lane: u8 = UNASSIGNED_WRITE_LANE;

fn currentWriteLane() u8 {
    var idx = tls_active_write_lane;
    if (idx == UNASSIGNED_WRITE_LANE) {
        idx = @intCast(next_active_write_lane.fetchAdd(1, .monotonic) % ACTIVE_WRITE_LANES);
        tls_active_write_lane = idx;
    }
    return idx;
}

/// Identifies the `(lane, bucket)` counter raised by `SlotWriteGate` /
/// `tryBeginDirectWrite` so `release` / `endDirectWrite` decrements the exact
/// same cell even after fiber migration across OS threads.
pub const SlotWriteToken = struct {
    lane: u8 = 0,
    bucket: u8 = 0,

    pub fn packedU16(self: SlotWriteToken) u16 {
        return (@as(u16, self.lane) << @bitSizeOf(u8)) | self.bucket;
    }

    pub fn fromPackedU16(v: u16) SlotWriteToken {
        return .{ .lane = @intCast(v >> @bitSizeOf(u8)), .bucket = @truncate(v) };
    }
};
/// A truncate's map clip and a corpse's binding gather bound the on-stack
/// work: the inline map's deepest cap at the 256 KiB node (`(64 KiB −
/// framing) / 48`) is 1,364 entries.
pub const MAX_BINDINGS_PER_INO: usize = 1400;

/// `renameat2(2)` flags (uapi `linux/fs.h`; `std.os.linux` carries none).
pub const RENAME_NOREPLACE: u32 = 1 << 0;
pub const RENAME_EXCHANGE: u32 = 1 << 1;
pub const RENAME_WHITEOUT: u32 = 1 << 2;
/// `setxattr(2)` flags (uapi `linux/xattr.h`).
pub const XATTR_CREATE: u32 = 0x1;
pub const XATTR_REPLACE: u32 = 0x2;
pub const O_TRUNC = filesystem.O_TRUNC;
pub const O_DIRECT = filesystem.O_DIRECT;

// ---------------------------------------------------------------------------
// KILLPRIV_V2.
// ---------------------------------------------------------------------------

/// `kill_suidgid_mode`: suid always; sgid iff group-exec (`economy`'s).
pub const killSuidgidMode = economy.killSuidgidMode;

// ---------------------------------------------------------------------------
// Instruments.
// ---------------------------------------------------------------------------

/// The `..` memo's and the depth memo's census (`memoCensus`).
pub const MemoCensus = struct { parents: u64_map.Census, depths: u64_map.Census };

/// The `..` memo's level, published at each `.stats` lookup
/// (`publishMemoGauges`): its entries, its table's slots and the Σ
/// distance of its entries from their home slots — a hit reads
/// `1 + displacement / entries` slots on the mean, a miss a function of
/// `entries / slots` alone (the table holds no tombstones, decision 0003
/// §CU). The depth memo's three beside it.
pub var fuse_parent_memo_entries: counters.Gauge = .{};
pub var fuse_parent_memo_slots: counters.Gauge = .{};
pub var fuse_parent_memo_displacement: counters.Gauge = .{};
pub var fuse_dir_depth_memo_entries: counters.Gauge = .{};
pub var fuse_dir_depth_memo_slots: counters.Gauge = .{};
pub var fuse_dir_depth_memo_displacement: counters.Gauge = .{};

/// `fuse_parent_memo_drops`: a directory's `..` memo refused for memory —
/// its `..` answers ENOENT, readdir's `..` names the directory itself and
/// the ancestry walk cannot confirm through it, until its next lookup
/// records it.
pub var fuse_parent_memo_drops: counters.ShardedCounter = .{};
/// A mkdir on a set that can spread (`dirsMaySpread`) needs its logical
/// parent's depth and its ordinal under it BEFORE the mint:
/// `fuse_dir_depth_memo_hits` served them off the directory memo (a parent
/// this daemon made or already read), `fuse_dir_depth_reads` read the
/// parent's record for them (once per parent per mount; `/` included). A
/// set that cannot spread reads nothing here (the depth rides the guarded
/// parent read every create does).
pub var fuse_dir_depth_memo_hits: counters.ShardedCounter = .{};
pub var fuse_dir_depth_reads: counters.ShardedCounter = .{};
/// `fuse_write_no_data_volume_refused`: a WRITE/truncate past `inline_max`
/// on a set with NO data volumes answered EFBIG — the set's honest
/// capacity, not a stopgap (a set with volumes never refuses here).
pub var fuse_write_no_data_volume_refused: counters.ShardedCounter = .{};
/// `fuse_write_u32_index_refused`: a WRITE or a SETATTR size whose end lies
/// past `block × u32::MAX` — block indices are u32 across the striped
/// layout (map keys, refs, the pipeline), `u32::MAX` itself is the reserved
/// MAP_BLOB sentinel, so the file ceiling is 16 PiB at 4 MiB blocks and
/// the refusal is EFBIG at admission with zero map-plane side effects (the
/// codec's refusal of the reserved index stays structurally unreachable).
pub var fuse_write_u32_index_refused: counters.ShardedCounter = .{};
/// `fuse_kvmap_sweeps_kicked`: shrinks and unlinks of tree-mapped files
/// that planted a sweep cursor (size-flip-first) and kicked the drain.
pub var fuse_kvmap_sweeps_kicked: counters.ShardedCounter = .{};
/// The write routing per layout arm.
pub var fuse_write_inline: counters.ShardedCounter = .{};
pub var fuse_write_staged: counters.ShardedCounter = .{};
pub var fuse_write_striped: counters.ShardedCounter = .{};
/// Writes to a FOREIGN-slot file taken through the striped arm (every
/// record a shipped verb to the holder, charter §5.5).
pub var fuse_write_foreign_striped: counters.ShardedCounter = .{};
/// `fuse_write_shared_snapshot`: striped writes whose prelude and postlude
/// ran off the admission's exact Shared snapshot (`writeStripedShared`):
/// no layout lock, no KV read of the kind or the inode.
pub var fuse_write_shared_snapshot: counters.ShardedCounter = .{};
/// `fuse_write_times_parked`: size-neutral striped writes whose Δ(mtime,
/// ctime) was PARKED (decision 0003 §L.6) — fold-visible on every read,
/// journaled by the batched drain — instead of committed as a 76 B entry
/// that cost one grain-aligned window and one device round trip per op.
pub var fuse_write_times_parked: counters.ShardedCounter = .{};
/// `fuse_parent_times_parked`: creates, symlinks and unlinks of a
/// non-directory child whose parent's Δ(mtime, ctime) was PARKED
/// (decision 0003 §AV) instead of riding the entry as a merge record —
/// the one record of the create that landed on a SHARED leaf (every
/// child of a directory folds its parent's key: thousands of Δs per
/// leaf between two writebacks, each apply an O(overlay) re-merge).
pub var fuse_parent_times_parked: counters.ShardedCounter = .{};
/// `fuse_write_staged_parked`: size-neutral STAGED overwrites (inside the
/// image, under the file's resident identity) that re-staged the image and
/// parked their stamp — no transaction: the layout record they would have
/// published is the one stored (same size, same identity), and the bytes
/// are the ring's, durable at the ino's fsync. The arm's steady state
/// (every rewrite of a small file) costs the ring put alone.
pub var fuse_write_staged_parked: counters.ShardedCounter = .{};
/// `fuse_write_staged_fast`: the parked staged overwrites that took the
/// fast path — identity and size off the read view, the grain in place —
/// with no layout or inode record read (two KV lookups and a decode per
/// write otherwise).
pub var fuse_write_staged_fast: counters.ShardedCounter = .{};
/// `fuse_write_times_drain_failed_ticks`: drain cadence ticks met on a
/// FAILED store (the fail-stop latch): every commit refuses until remount,
/// so the tick drains nothing and the parked refinements stay fold-visible
/// for the rest of the mount — the first tick says so once, the rest count
/// here (`cli/mount.TimesDrainCadence`).
pub var fuse_write_times_drain_failed_ticks: counters.ShardedCounter = .{};
/// `fuse_times_drain_lock_busy`: the slot handover's step-0 drain met a
/// batch whose guard plan was contended and left it parked for the next
/// drain (`drainPendingTimesOfSlot` takes its guards try-only: the cadence's
/// one pass never waits — F14, 2026-12-06).
pub var fuse_times_drain_lock_busy: counters.ShardedCounter = .{};
/// `fuse_atime_touches`: read-class ops (READ, READDIR/READDIRPLUS,
/// READLINK, the interception host's reads) whose access stamp the mount's
/// atime posture said to move (charter §4 "Access time": the relatime rule
/// as `fs/inode.c` `relatime_need_update`, strictatime always, noatime and
/// nodiratime never): PARKED as the ino's pending refinement — fold-
/// visible to the GETATTR the kernel's `fuse_invalidate_atime` makes the
/// next `stat` ask, journaled by the times drain as a Δatime (never a
/// ctime, never an entry per read). The rest of the reads cost one byte
/// load and three compares over the record already in hand.
pub var fuse_atime_touches: counters.ShardedCounter = .{};
/// The mount's TTL law (decision 0003 §AB.2, §CE): 1 = PEERED (the
/// charter's classes: a reader, a joiner, a manager a member joined), 0 =
/// ISOLATED (`T_owner`). One-way; its flip is logged with its cause.
pub var fuse_ttl_law_peered: counters.Gauge = .{};
/// `fuse_atime_touches_shipped`: access stamps of FOREIGN-slot inodes the
/// times drain shipped to their holder (`SETATTR_ATIME_TOUCH`, one per
/// ino per tick at most; charter §5.5's record-level ship).
pub var fuse_atime_touches_shipped: counters.ShardedCounter = .{};
/// `fuse_atime_touches_dropped`: shipped access stamps the holder could
/// not take (unreachable, moved, refused): dropped — an access stamp is
/// lazy by law and never a failed read; the next read under the rule
/// stamps again.
pub var fuse_atime_touches_dropped: counters.ShardedCounter = .{};
/// `fuse_write_size_claims_dropped`: striped writes whose size claim a
/// size-setting commit (a truncate, an O_TRUNC open) that landed between
/// the bytes' landing and the postlude made stale — the postlude parked the
/// claimed size as it stands, never the write's pre-truncate end
/// (`DataPlane.sizeSetSince`; fstests generic/075, 112's class).
pub var fuse_write_size_claims_dropped: counters.ShardedCounter = .{};
/// `fuse_grant_landings`: foreign grants of an ino this holder kept write
/// custody or a parked size claim of — landed and journaled before the
/// page was built (`landForGrant`); `fuse_grant_landing_drain_failures`:
/// the claim's journal refused there (the page carried the stored size).
pub var fuse_grant_landings: counters.ShardedCounter = .{};
/// `fuse_write_watched_landings`: extending writes whose parked claim a
/// foreign member's grant stood on — landed and journaled before the ack
/// (`landIfWatched`).
pub var fuse_write_watched_landings: counters.ShardedCounter = .{};
pub var fuse_grant_landing_drain_failures: counters.ShardedCounter = .{};
/// Durable promotions a write forced BEFORE its type flip (inline/staged/
/// packed → striped: the resident payload landed on its own block).
pub var fuse_write_promotions_to_striped: counters.ShardedCounter = .{};
/// `fuse_write_staged_ring_full_own_block`: staged-arm writes the ring
/// refused (no hole for the image, the pool at its cap) that took the
/// own-block arm instead of answering ENOSPC — the ring is a cache, never
/// the set's capacity (rung 9: the fsstress 20-writer burst).
pub var fuse_write_staged_ring_full_own_block: counters.ShardedCounter = .{};
/// `fuse_write_staged_ring_full_inline`: small writes (an inline file's,
/// ending within `inline_max`) the ring refused that took the INLINE arm —
/// the record holds them, as on a mount without a write cache.
pub var fuse_write_staged_ring_full_inline: counters.ShardedCounter = .{};
/// `fuse_write_staged_store_full_refusals`: staged-arm writes answered
/// ENOSPC before staging because the STORE's free bytes no longer cover
/// the write cache's residents plus the image (`DataPlane.writeCacheAdmits`
/// — the cache is never the set's capacity in the other direction either).
pub var fuse_write_staged_store_full_refusals: counters.ShardedCounter = .{};
/// Truncates by arm: the packed passthrough clip (zero device writes),
/// the striped map clip (zero device writes: the kept tail is the
/// extension law's, decision 0003 §AL.1), the re-stage.
pub var fuse_truncate_packed_clips: counters.ShardedCounter = .{};
pub var fuse_truncate_striped_clips: counters.ShardedCounter = .{};
pub var fuse_truncate_restages: counters.ShardedCounter = .{};
/// Re-stages (a truncate's clip, a punch's zeros) whose commit did not land:
/// the record the committed layout names got its pre-op image back.
pub var fuse_restage_restores: counters.ShardedCounter = .{};
/// fallocate by arm (charter §6.6): blocks reserved (holes bound
/// UNWRITTEN) and zeroed (written blocks flipped) by allocate / ZERO_RANGE;
/// whole blocks freed by PUNCH_HOLE and a COLLAPSE; edge bytes zeroed
/// through the write admission; size extensions; non-striped files
/// promoted for a reservation or a shift; shifts landed and refused
/// (EOPNOTSUPP: a tree-mapped head, a shift past one journal entry, a
/// volume-less set).
pub var fuse_fallocate_blocks_reserved: counters.ShardedCounter = .{};
pub var fuse_fallocate_blocks_zeroed: counters.ShardedCounter = .{};
pub var fuse_fallocate_blocks_punched: counters.ShardedCounter = .{};
pub var fuse_fallocate_edge_zero_bytes: counters.ShardedCounter = .{};
pub var fuse_fallocate_extends: counters.ShardedCounter = .{};
pub var fuse_fallocate_promotions: counters.ShardedCounter = .{};
pub var fuse_fallocate_shifts: counters.ShardedCounter = .{};
pub var fuse_fallocate_shift_refusals: counters.ShardedCounter = .{};
/// `fuse_fallocate_setid_strips`: fallocates that stripped S_ISUID/S_ISGID
/// by the kernel's rule (`economy.fallocateStripMode`; generic/683).
pub var fuse_fallocate_setid_strips: counters.ShardedCounter = .{};
/// `fuse_write_sync_fsyncs`: WRITEs whose open flags carried O_DSYNC/O_SYNC
/// and ran the fsync ladder before their ack (the sync law, `write`).
pub var fuse_write_sync_fsyncs: counters.ShardedCounter = .{};
/// `fuse_fsyncs` / `fuse_fsync_ns`: FSYNC requests (fsync and fdatasync,
/// and the sync law's own) and each one's wall, exact-sum — the data legs,
/// the stamps' journaling and the metadata members' barriers.
pub var fuse_fsyncs: counters.ShardedCounter = .{};
pub var fuse_fsync_ns: counters.ShardedLatencyHistogram = .{};
/// `fuse_killpriv_clears`: KILLPRIV_V2 strips folded into a commit.
pub var fuse_killpriv_clears: counters.ShardedCounter = .{};
/// `fuse_killpriv_negotiated`: 0/1 from the INIT reply.
pub var fuse_killpriv_negotiated: counters.Gauge = .{};
/// `fuse_syncfs_armed`: 1 when INIT negotiated `FUSE_HAS_SYNCFS` (the
/// kernel forwards syncfs(2)/sync(2); only beside the request timeout,
/// decision 0003 §Z); 0 = `sync -f` never reaches the daemon and
/// fsync/fdatasync/fsyncdir are the only durability points of its write
/// custody.
pub var fuse_syncfs_armed: counters.Gauge = .{};
/// `fuse_syncfs`: FUSE_SYNCFS served (the application's; the bring-up
/// probe's count apart); `fuse_syncfs_phase_ns`: every one's legs,
/// exact-sum (`fsync.SyncfsPhase`).
pub var fuse_syncfs: counters.ShardedCounter = .{};
pub var fuse_syncfs_phase_ns: fsync_mod.SyncfsPhaseNs = .{};
/// `fuse_syncfs_reaches`: 1 when the bring-up's probe — a syncfs(2) on the
/// mount, judged by whether a FUSE_SYNCFS arrived (charter §3) — reached
/// this daemon; 0 = syncfs(2)/sync never reach it (stock 7.3: upstream
/// sends FUSE_SYNCFS to a `/dev/fuse` server from 7.4), so they make no
/// write custody durable — fsync/fdatasync/fsyncdir do. A row whose law is
/// syncfs's durability skips by it, naming why.
pub var fuse_syncfs_reaches: counters.Gauge = .{};
/// `fuse_syncfs_probes`: the probe's FUSE_SYNCFS, served whole.
pub var fuse_syncfs_probes: counters.ShardedCounter = .{};

/// The bring-up probe's verdict (`arrived`: its syncfs(2) delivered a
/// FUSE_SYNCFS), published beside the INIT negotiation it must agree with.
pub fn publishSyncfsProbe(arrived: bool) void {
    fuse_syncfs_reaches.set(@intFromBool(arrived));
    const negotiated = fuse_syncfs_armed.load() == 1;
    if (arrived == negotiated) return;
    if (arrived) {
        log.warn("kv_fs: a FUSE_SYNCFS reached this daemon though INIT never echoed FUSE_HAS_SYNCFS — the kernel forwards syncfs on its own; syncfs/sync are durability points", .{});
    } else {
        log.err("kv_fs: INIT echoed FUSE_HAS_SYNCFS but the probe's syncfs(2) delivered no FUSE_SYNCFS — syncfs/sync make no staged data durable on this mount; fsync does", .{});
    }
}
/// `fuse_reclaim_destroys`: corpses destroyed; `fuse_reclaim_drains`:
/// destroy entries committed (the batched-destroy economy's two words);
/// `fuse_reclaim_blocks_freed`: bindings the destroy riders released.
pub var fuse_reclaim_destroys: counters.ShardedCounter = .{};
/// Corpses the MOUNT sweep destroyed (left at `nlink == 0` by a crashed
/// daemon whose forgets never drained).
pub var fuse_corpse_sweep_destroyed: counters.ShardedCounter = .{};
pub var fuse_reclaim_drains: counters.ShardedCounter = .{};
pub var fuse_reclaim_blocks_freed: counters.ShardedCounter = .{};
/// `fuse_reclaim_queue_overflow`: a forget found the gather full and drove
/// its corpse inline.
pub var fuse_reclaim_queue_overflow: counters.ShardedCounter = .{};
/// `fuse_reclaim_space_deferrals`: corpse destroys a full metadata heap
/// refused (`NoSpaceLeft`), each kept gathered for the cadence's next tick
/// (the mount's sweep defers the same way) — the space class, never lost.
pub var fuse_reclaim_space_deferrals: counters.ShardedCounter = .{};
/// `fuse_reclaim_kicked_drains`: gathers destroyed before their tick
/// because an allocation met a full store with them gathered (the data
/// plane's ENOSPC valve kicked them, `corpseUpstream`); `fuse_reclaim_
/// gathered`: corpses gathered or inside a destroy pass now.
pub var fuse_reclaim_kicked_drains: counters.ShardedCounter = .{};
pub var fuse_reclaim_gathered: counters.Gauge = .{};
/// `fuse_forget_judgements_deferred`: a forget whose try-only inode read
/// would have parked the drain worker (`WouldBlock`: the leaf not
/// resident, an SMO window) or refused; the ino joined the gather for the
/// cadence's nlink judgement instead.
pub var fuse_forget_judgements_deferred: counters.ShardedCounter = .{};
/// THE CROSS-MEMBER DELETE (decision 0003 §DH), the holder's side:
/// `fuse_delete_registry` the inos this holder deleted whose record still
/// stands (0 at quiescence; summed at the `.stats` read, never kept per op); `fuse_delete_registry_refusals` a delete the
/// registry could not take (out of memory: its grants serve the corpse
/// until its destroy, kicked at once); `fuse_delete_kicks` a delete a
/// member may hold a grant on, whose destroy — the pass that recalls that
/// grant — was kicked ahead of the tick.
pub var fuse_delete_registry: counters.Gauge = .{};
pub var fuse_delete_registry_refusals: counters.ShardedCounter = .{};
/// `fuse_delete_registry_looks`: grants and shipped verbs whose object's
/// filter cell was raised and asked the registry under a shard's lock (a
/// deleted object, or another sharing its cell) — the registry's every
/// lock on that path; a live object's check under a clear cell takes none.
pub var fuse_delete_registry_looks: counters.ShardedCounter = .{};
pub var fuse_delete_kicks: counters.ShardedCounter = .{};
/// The member's side: a nodeid op answered ESTALE, by what found the file
/// gone — its inode record (absent here, or `gone` at its holder:
/// `record_gone`), a shipped record verb or publish its holder answered
/// `gone` (`ship_gone`), the data plane's layout resolve mid-op
/// (`data_gone`). Each drops this mount's kernel view of the inode.
pub var fuse_estale_record_gone: counters.ShardedCounter = .{};
pub var fuse_estale_ship_gone: counters.ShardedCounter = .{};
pub var fuse_estale_data_gone: counters.ShardedCounter = .{};
/// A dentry that names an ino whose record is gone (a corpse reachable by
/// name): fsck C9/C10 territory, never a handler outcome (must stay 0).
pub var dentry_without_inode: counters.Tripwire = .init("fuse_dentry_without_inode");
/// A stored layout record this binary cannot decode (must stay 0: the
/// codec is total over the encoder's forms).
pub var layout_record_corrupt: counters.Tripwire = .init("fuse_layout_record_corrupt");
/// `fuse_inode_flag_refusals`: mutations refused EPERM by an inode's
/// IMMUTABLE/APPEND flag (`inode_flags.zig`'s law): the write, setattr,
/// xattr, name and open arms together.
pub var fuse_inode_flag_refusals: counters.ShardedCounter = .{};
/// `fuse_inode_flag_sets`: FS_IOC_SETFLAGS/FSSETXATTR requests that changed
/// the record (a no-op set counts nothing).
pub var fuse_inode_flag_sets: counters.ShardedCounter = .{};
/// `fuse_fiemap_requests`: FIEMAP batches served (a count alone included;
/// the interposer's verb is the only caller — Linux answers FS_IOC_FIEMAP
/// on a FUSE file in the VFS and never asks); `fuse_fiemap_syncs`: those
/// that carried `FIEMAP_FLAG_SYNC` and ran the fsync data leg first
/// (charter §4 "FIEMAP").
pub var fuse_fiemap_requests: counters.ShardedCounter = .{};
pub var fuse_fiemap_syncs: counters.ShardedCounter = .{};
/// `fuse_copy_file_range_ops`: FUSE_COPY_FILE_RANGE requests served.
/// `fuse_copy_file_range_cow_blocks`: whole/tail blocks shared zero-DMA.
/// `fuse_copy_file_range_copy_bytes`: bytes copied via data read+write
/// (inline files, unaligned/sub-block ranges, foreign slots, or pin fallback).
pub var fuse_copy_file_range_ops: counters.ShardedCounter = .{};
pub var fuse_copy_file_range_cow_blocks: counters.ShardedCounter = .{};
pub var fuse_copy_file_range_copy_bytes: counters.ShardedCounter = .{};
/// `fuse_reserved_xattr_refusals`: the allowlist's engagement — a set/get/
/// remove of a name outside `user.*` (minus `user.squeezefs.`), `security.*`,
/// `trusted.*` (a counter, not a tripwire: a probing tenant is not a
/// cannot-happen).
pub var fuse_reserved_xattr_refusals: counters.ShardedCounter = .{};
/// `fuse_virtual_lookups`: `.stats`/`.config`/`.trace` lookups answered
/// (a generation rendered, or the next render's shared — `stats_generation_shares`).
pub var fuse_virtual_lookups: counters.ShardedCounter = .{};
/// `fuse_readdir_entries`: dirents answered (READDIR + READDIRPLUS, the
/// dot entries included) — the metadata read ledger's denominator for a
/// directory walk (`node_read_bytes ÷ entries`, decision 0003 §K).
pub var fuse_readdir_entries: counters.ShardedCounter = .{};

/// The `user.squeezefs.il0` rendezvous blob an ARMED session host
/// synthesizes (charter §7; `ipc/rendezvous.zig`): GETXATTR of the name
/// answers the 312 B blob (`size == 0` ⇒ the length, a short buffer ⇒
/// ERANGE); unbound (`-o interception` absent) the name stays the reserved
/// family's ENODATA — the cheap negative probe. Never on-disk bytes; the
/// screen already refuses SET (EPERM) and LIST filters the family.
pub const Il0Face = struct {
    ctx: *anyopaque,
    synthesize: *const fn (ctx: *anyopaque, out: *[ipc_wire.BLOB_LEN]u8) void,
};

/// The `.stats`/`.config`/`.trace` renderer the daemon binds (`stats/
/// stats.zig`): `build` renders one class's payload into bytes the
/// generation owns. Unbound (the loopback tests, a plane-less mount), the
/// three names are ordinary negative lookups.
pub const VirtualFace = struct {
    ctx: *anyopaque,
    build: *const fn (ctx: *anyopaque, class: virtual_inodes.Class, gpa: Allocator) Allocator.Error!virtual_inodes.Owned,
};

// ---------------------------------------------------------------------------
// The store contract and the data face.
// ---------------------------------------------------------------------------

pub fn assertStore(comptime T: type) void {
    comptime {
        for ([_][]const u8{ "StoreError", "coreError", "begin", "abandon", "commit", "lookup", "range", "fsync", "allocateIno", "allocatedInos", "nameKey", "nodeSize", "space", "isFailed" }) |name| {
            if (!@hasDecl(T, name)) @compileError(@typeName(T) ++ " is not a kv_fs Store: lacks `" ++ name ++ "`");
        }
    }
}

/// What the filesystem needs of its data plane (`data/plane.DataPlane` is
/// the product; `NoData` is the volume-less set).
pub fn assertData(comptime T: type) void {
    comptime {
        for ([_][]const u8{ "hasVolumes", "stagingOn", "blockSize", "inlineMax", "geometry", "inlineMapCap", "kvmapChunk", "stampBlockMapTree", "sealOpenPackForClone", "pinForClone", "unpinForClone", "invalidateMapCache", "refsSeam", "forgetShape", "noteSizeSet", "sizeSetSince", "isPassthrough", "canStoreHeld", "write", "zeroExtension", "custodyFloor", "barrierData", "read", "ownBlock", "abandonOwnBlock", "ownBlockPublished", "holdReleases", "dropReleases", "freeBindings", "flushCustody", "flushAllCustody", "releaseIno", "hasWriteCustody", "fsync", "statfs", "mintFileId", "writeCacheAdmits", "stageImage", "appendStaged", "overwriteStaged", "stagedPoint", "stagedPointCached", "cachedReadHead", "cachedLayoutKind", "conflictEpoch", "bumpWriteEpoch", "foreignWriteEpoch", "releaseStaged", "stagedLease", "readMappingImage", "lockLayout", "stageKvmapShrink", "stageKvmapCorpse", "drainKvmapSweep", "publishForeign", "reserveBlocks", "punchBlocks", "shiftBlocks", "boundAt", "zeroRange" }) |name| {
            if (!@hasDecl(T, name)) @compileError(@typeName(T) ++ " is not a kv_fs Data face: lacks `" ++ name ++ "`");
        }
    }
}

pub const Options = struct {
    ttls: mount_options.Ttls = .{},
    /// The mount's TTL law (decision 0003 §AB.2); null = `ttls` always.
    ttl_law: ?*const mount_options.TtlLaw = null,
    /// An interception mount's ring table (decision 0003 §CE): a kernel
    /// size set lowers its announced high-water; a regular file's unchecked
    /// reply takes `ttls`' attr class. Null = no interception host.
    ring: ?*const ring_inodes.Table = null,
    /// The page: `fuse_attr.blksize`.
    page_size: u32 = 4096,
    /// The 4a stripe width (`dlm.resolveWidth` at the daemon).
    dlm_stripes: usize = dlm.dlm_stripes_shipped,
    /// The mount identity: the owner of the virtual control inodes.
    uid: u32 = 0,
    gid: u32 = 0,
    /// The coalesced cadence (`SQUEEZEFS_META_FLUSH_INTERVAL_MS` > 0): a
    /// size-neutral striped write PARKS its times (decision 0003 §L.6) and
    /// the daemon's drain cadence journals them. Strict mode (`= 0`, a
    /// barrier before every ack) commits them per write as before — that
    /// mount declared latency over bytes and its ack means durable.
    times_park: bool = true,
    /// `SQUEEZEFS_TEST_WRITE_POSTLUDE_HOLD`: a striped write parks inside
    /// its postlude's `I{ino}` section until `write_hold_release` fires.
    write_postlude_hold: bool = false,
    /// `SQUEEZEFS_TEST_SYNCFS_KEEPS_CUSTODY`: FUSE_SYNCFS lands no write
    /// custody (its times drain and meta barrier still run).
    syncfs_keeps_custody: bool = false,
    /// `SQUEEZEFS_TEST_FOREIGN_CLAIM_HOLD`: the mount's first foreign-slot
    /// write parks between its publish and its claim until a writer opens
    /// this FIFO (null = no hold).
    foreign_claim_hold: ?[]const u8 = null,
    /// `SQUEEZEFS_TEST_CORPSE_DESTROY_HOLD`: no gathered corpse is
    /// destroyed until a file exists at this path (null = no hold).
    corpse_destroy_hold: ?[]const u8 = null,
    /// `SQUEEZEFS_TEST_PROMOTE_KILL_AFTER_COMMIT`: the daemon SIGKILLs
    /// itself between a staged file's promotion commit and its ring release.
    promote_kill_after_commit: bool = false,
    /// `SQUEEZEFS_TEST_LANDING_HOLD_AT_WRITE`: the mount's N-th FUSE write
    /// fires the hold before its commit (null = no hold).
    landing_hold: ?LandingHold = null,
    /// `SQUEEZEFS_TEST_BARRIER_HOLD_FSYNCS`: the mount's first FUSE create
    /// fires the hold before its commit (null = no hold).
    barrier_hold: ?BarrierHold = null,
    /// Level-1 per-inode FUSE op guards (`lifecycle.zig` shares this table so
    /// holder-served `ship_write` / `servedTruncateAs` / `servedStaleClaim`
    /// serialize against local FUSE writes and truncates under the same law).
    op_guards: ?*op_guard.Table = null,
    op_probe: op_guard.Probe = op_guard.Probe.none,
    op_shared_enabled: bool = false,
    /// Open table for noting non-durable custody landed via `servedWrite`
    /// under the write-back timer posture.
    opens: ?*open_table.OpenTable = null,
};

/// The landing-hold seam's trigger: `fire` runs once, on the `at_write`-th
/// write (1-based), before that write's commit.
pub const LandingHold = struct { at_write: u64, fire: *const fn (at_write: u64) void };

/// The fsync-hold seam's trigger: `fire` runs once, on the mount's first
/// create, before its commit.
pub const BarrierHold = struct { fsyncs: u32, fire: *const fn (fsyncs: u32) void };

/// A held 4a set travelling with a transaction; it drops at the terminal
/// outcome (the commit door's per-slot tokens ride the queue entry beside
/// it — charter §5.5, taken at the conveyor's step 0).
const HeldGuards = struct {
    gpa: Allocator,
    io: Io,
    set: dlm.GuardSet,

    fn releaseFn(ctx: *anyopaque) void {
        const self: *HeldGuards = @ptrCast(@alignCast(ctx));
        self.set.release(self.io);
        self.gpa.destroy(self);
    }

    fn guardSet(self: *HeldGuards) tx.GuardSet {
        return tx.GuardSet.init(self, &releaseFn);
    }
};

/// A dentry as found: the record's position plus the child's two inos.
pub const FoundT = struct {
    pos: economy.DentryPos,
    local: u64,
    global: u64,

    pub fn isDir(self: FoundT) bool {
        return @as(u32, self.pos.file_type) << 12 == S.IFDIR;
    }
};

/// The keys of one `(parent, hash54)` dentry chain. A chain is one key long
/// but for a 54-bit hash collision, so the keys sit inline and spill to the
/// heap past `CHAIN_INLINE`: ReleaseSafe fills every `undefined` array on
/// its declaration, and the 256-slot array this replaced cost 4 KiB of fill
/// per lookup and per create (`docs/evidence/rung-10-dev-perf.md` §3.6).
const ChainBuf = struct {
    /// Four keys: three collisions in one directory's chain before a spill.
    const CHAIN_INLINE = 4;

    gpa: Allocator,
    inline_keys: [CHAIN_INLINE][]const u8 = undefined,
    spill: std.ArrayList([]const u8) = .empty,
    len: usize = 0,

    fn push(self: *ChainBuf, k: []const u8) Allocator.Error!void {
        if (self.len < CHAIN_INLINE) {
            self.inline_keys[self.len] = k;
        } else {
            if (self.spill.items.len == 0) try self.spill.appendSlice(self.gpa, &self.inline_keys);
            try self.spill.append(self.gpa, k);
        }
        self.len += 1;
    }

    fn reset(self: *ChainBuf) void {
        self.spill.clearRetainingCapacity();
        self.len = 0;
    }

    fn slice(self: *const ChainBuf) []const []const u8 {
        if (self.len > CHAIN_INLINE) return self.spill.items;
        return self.inline_keys[0..self.len];
    }

    fn deinit(self: *ChainBuf) void {
        self.spill.deinit(self.gpa);
    }
};

/// The set's entry generation (`KvFs.entry_generation`): the set uuid
/// hashed under the format key and folded to the kernel's u32, never 0.
pub fn entryGenerationOf(set_uuid: [16]u8) u32 {
    const h = checksum.hash64(&set_uuid);
    const folded: u32 = @truncate(h ^ (h >> 32));
    return if (folded == 0) 1 else folded;
}

/// The layout record as stored: the decoded layout borrows `value`.
pub const LayoutRec = struct {
    value: []u8,
    coll_seq: u8,
    layout: Layout,
};

/// What a layout mutation leaves for AFTER its commit (RES-1): bindings
/// to free through the reclaimer and a ring entry to release.
pub const AfterCommit = struct {
    bindings: [MAX_BINDINGS_PER_INO]layout.MapEntry = undefined,
    n: usize = 0,
    staged: ?struct { key: staging.StagingKey, generation: ?u64 } = null,
    /// A tree-mapped shrink or corpse mark landed: the sweep drains
    /// `removed` blocks (synchronously under the threshold, else on the
    /// meta pool).
    kvmap_sweep: ?struct { ino: u64, removed: u64 } = null,
    /// `bindings` are held in flight (decision 0003 §AH.1): set by
    /// `holdAfter` before the commit, cleared by `dropAfter` after the frees.
    held: bool = false,
    /// True once `afterCommit` ran `freeBindings` (so `dropAfter` drops the
    /// committed hold rather than treating the release as abandoned).
    freed: bool = false,
    /// A re-stage under the record the committed layout names (a truncate's
    /// clip, a punch's zeros) ran BEFORE the commit: a commit that does not
    /// land puts the pre-op state back (`restoreStaged`) — never the ring's
    /// new image under the old layout (reads past the cut, or across the
    /// punch, served zeros: generic/475's FAILED volume).
    restore: ?RestoreStaged = null,

    fn push(self: *AfterCommit, block: u32, m: Mapping) void {
        assert(!self.held);
        if (self.n < self.bindings.len) {
            self.bindings[self.n] = .{ .block = block, .mapping = m };
            self.n += 1;
        }
    }

    fn slice(self: *const AfterCommit) []const layout.MapEntry {
        return self.bindings[0..self.n];
    }
};

/// `T` alone on its cache line(s): the wrapper's size rounds up to its
/// alignment, so a field written per op invalidates no neighbour whatever
/// order the struct's auto layout picks.
fn OwnLine(comptime T: type) type {
    return struct { v: T align(std.atomic.cache_line) };
}

/// THE DELETE REGISTRY (decision 0003 §DH): the inos this holder DELETED —
/// its final FORGET at nlink 0 judged them corpses (§DC.1) — whose record
/// still stands: from that FORGET until the record is gone. Every other
/// member reaches the file only through this holder (token grants, shipped
/// record verbs), and the §DC discard took its custody at the FORGET, so
/// from here a grant answers `gone` and a shipped verb applies nothing —
/// the member's ESTALE, never the discarded resident's zeros. `gathered`:
/// the corpse waits in the gather or a destroy pass, whose commit removes
/// it; `trailing`: its record outlived its pass (a tree-mapped corpse's
/// sweep destroys the inode at its terminal chunk; a failed destroy leaves
/// it for the next mount's sweep) — the reclaim tick drops it once the
/// record is gone.
///
/// The common path takes no lock and writes no shared line: a counting
/// FILTER in front of the set — a cell per ino hash counts the registered
/// inos hashing there — answers a zero cell as an exact "not deleted" in
/// one load, so a live object's grant (every create's on a peered set) and
/// shipped verb read one word. A raised cell (the ino, or another deleted
/// one sharing its cell) asks the set under its shard's lock (counted).
/// A delete — and a destroy's removal — touches ONE shard: its spin lock
/// and its cells share one cache line, so the lock's acquisition and the
/// cell's raise are one line's transfer, the set's header the line after
/// (the FORGET runs on the drain worker, which never parks); no level is
/// kept per op — `fuse_delete_registry` is summed at the `.stats` read.
/// The handshake with a grant registered before the delete is a Dekker
/// pair: the delete puts the ino in its shard and raises its cell (SeqCst)
/// THEN reads the holder's registration filter; the grant registers (the
/// first registrant's raise of the holder's watch cell, SeqCst) THEN reads
/// the cell — one sees the other (`tokens/delete_watch_model.zig`).
pub const DeleteRegistry = struct {
    /// The shards: 256 × 128 B per mount. The filter's cells live in the
    /// shards' lock lines, 15 each (a lock byte and 15 u32 cells fill 64 B):
    /// 3,840 cells, so a live object's cell is raised with probability ≤
    /// entries / 3,840 — each such false positive costs one shard lock.
    pub const SHARDS: usize = 256;
    pub const SHARD_CELLS: usize = 15;

    const Head = struct {
        lock: jc.SpinLock = .{},
        cells: [SHARD_CELLS]std.atomic.Value(u32) = @splat(.init(0)),
    };
    const Shard = struct {
        head: Head align(std.atomic.cache_line) = .{},
        set: u64_map.U64Map(void) align(@sizeOf(Head)) = .empty,
    };
    comptime {
        // The lock and the cells on one 64 B line; the set's header on the
        // next (x86's coherence granule; `cache_line` is the 128 B pair).
        std.debug.assert(@sizeOf(Head) <= std.atomic.cache_line / 2); // one 64 B line: half x86's 128 B adjacent-line pair
        std.debug.assert(@offsetOf(Shard, "set") == @sizeOf(Head));
    }

    shards: []Shard = &.{},
    /// The registered inos whose record outlived their destroy pass (rare:
    /// a tree-mapped corpse's sweep, a failed pass), for the tick's prune;
    /// `trailing` their count (the prune and a removal read nothing at 0).
    trailing_lock: jc.SpinLock = .{},
    trailing_set: u64_map.U64Map(void) = .empty,
    trailing: std.atomic.Value(usize) = .init(0),

    pub fn init(gpa: Allocator) Allocator.Error!DeleteRegistry {
        const shards = try gpa.alloc(Shard, SHARDS);
        @memset(shards, .{});
        return .{ .shards = shards };
    }

    pub fn deinit(self: *DeleteRegistry, gpa: Allocator) void {
        for (self.shards) |*sh| sh.set.deinit(gpa);
        gpa.free(self.shards);
        self.trailing_set.deinit(gpa);
        self.* = undefined;
    }

    /// Fibonacci hashing: the top bits pick the shard, the next its cell.
    fn hash(ino: u64) u64 {
        return ino *% 0x9E3779B97F4A7C15;
    }

    fn shard(self: *const DeleteRegistry, ino: u64) *Shard {
        const shift: u6 = @intCast(@as(u32, @bitSizeOf(u64)) - std.math.log2_int(usize, SHARDS));
        return &self.shards[@intCast(hash(ino) >> shift)];
    }

    fn cell(self: *const DeleteRegistry, ino: u64) *std.atomic.Value(u32) {
        const below: u6 = @intCast(@as(u32, @bitSizeOf(u64)) - std.math.log2_int(usize, SHARDS) - @bitSizeOf(u32));
        return &self.shard(ino).head.cells[@intCast((hash(ino) >> below) % SHARD_CELLS)];
    }

    /// `ino` was deleted here: in its shard, THEN its cell raised (SeqCst —
    /// the delete's store of the Dekker pair; its caller reads the holder's
    /// registration filter next), under the shard's lock on the same line.
    /// False: the set could not grow (counted).
    pub fn insert(self: *DeleteRegistry, gpa: Allocator, ino: u64) bool {
        const sh = self.shard(ino);
        sh.head.lock.lock();
        defer sh.head.lock.unlock();
        const gop = sh.set.getOrPut(gpa, ino) catch {
            fuse_delete_registry_refusals.inc();
            return false;
        };
        if (gop.found_existing) return true;
        _ = self.cell(ino).fetchAdd(1, .seq_cst);
        return true;
    }

    /// Is `ino` registered? A zero cell answers no in one SeqCst load (the
    /// grant's load of the Dekker pair, after its registration: a plain
    /// load on x86, `ldar` on arm64); a raised one asks its shard under
    /// the shard's lock (counted).
    pub fn has(self: *DeleteRegistry, ino: u64) bool {
        if (self.cell(ino).load(.seq_cst) == 0) return false;
        fuse_delete_registry_looks.inc();
        const sh = self.shard(ino);
        sh.head.lock.lock();
        defer sh.head.lock.unlock();
        return sh.set.contains(ino);
    }

    /// The record is gone, or the ino was found live: out of its shard,
    /// its cell lowered with it (a raised cell never hides an entry).
    pub fn remove(self: *DeleteRegistry, ino: u64) void {
        {
            const sh = self.shard(ino);
            sh.head.lock.lock();
            defer sh.head.lock.unlock();
            if (sh.set.remove(ino)) _ = self.cell(ino).fetchSub(1, .release);
        }
        // A trailing mark that raced this removal leaves with it too.
        if (self.trailing.load(.monotonic) == 0) return;
        self.trailing_lock.lock();
        defer self.trailing_lock.unlock();
        if (self.trailing_set.remove(ino)) _ = self.trailing.fetchSub(1, .monotonic);
    }

    /// The destroy pass is over and the record still stands. The trailing
    /// index could not grow (out of memory): the next mount's sweep finds
    /// the corpse.
    pub fn markTrailing(self: *DeleteRegistry, gpa: Allocator, ino: u64) void {
        {
            const sh = self.shard(ino);
            sh.head.lock.lock();
            defer sh.head.lock.unlock();
            if (!sh.set.contains(ino)) return;
        }
        self.trailing_lock.lock();
        defer self.trailing_lock.unlock();
        const gop = self.trailing_set.getOrPut(gpa, ino) catch return;
        if (!gop.found_existing) _ = self.trailing.fetchAdd(1, .monotonic);
    }

    /// The registered inos (the `.stats` read's `fuse_delete_registry`;
    /// every shard's lock once — never on an op).
    pub fn count(self: *DeleteRegistry) u64 {
        var n: u64 = 0;
        for (self.shards) |*sh| {
            sh.head.lock.lock();
            defer sh.head.lock.unlock();
            n += sh.set.count();
        }
        return n;
    }

    /// Up to `out.len` trailing inos (the tick's prune).
    pub fn trailingInos(self: *DeleteRegistry, out: []u64) []u64 {
        if (self.trailing.load(.monotonic) == 0) return out[0..0];
        self.trailing_lock.lock();
        defer self.trailing_lock.unlock();
        var n: usize = 0;
        var it = self.trailing_set.iterator();
        while (it.next()) |e| {
            if (n == out.len) break;
            out[n] = e.key;
            n += 1;
        }
        return out[0..n];
    }
};

/// The pre-op ring state of `key`: the image (owned, `alloc[0..len]`) the
/// record held, re-staged on a failed commit; `alloc == null` = no record
/// (a packed file's transformed re-stage), released on a failed commit.
pub const RestoreStaged = struct {
    key: staging.StagingKey,
    alloc: ?[]u8,
    len: usize,
};

/// PUNCH_HOLE's and ZERO_RANGE's in-bounds range `[off, upto)` on
/// blocks of `bs`, every byte in exactly one piece: the HEAD edge
/// (the partial block holding an unaligned `off`), the WHOLE
/// blocks `[first_whole, end_whole)`, the TAIL edge (the partial
/// block holding an unaligned `upto`, unless it is the head's).
/// A range inside one block is ONE edge: the head when `off` is
/// unaligned, else the tail `[off, upto)` — generic/695's
/// `fpunch 8M 2M` on 4 MiB blocks (the tail once asked for a block
/// past `off`'s: no piece matched and the call answered 0 with the
/// bytes standing).
const RangeTiling = struct {
    head: ?Span,
    first_whole: u64,
    end_whole: u64,
    tail: ?Span,

    pub const Span = struct { from: u64, to: u64 };

    pub fn of(off: u64, upto: u64, bs: u64) RangeTiling {
        assert(off < upto);
        const first_whole = (off + bs - 1) / bs;
        return .{
            .head = if (off % bs != 0) .{ .from = off, .to = @min(upto, (off / bs + 1) * bs) } else null,
            .first_whole = first_whole,
            .end_whole = @max(first_whole, upto / bs),
            // `upto`'s block is the head's iff it lies below the
            // first whole block.
            .tail = if (upto % bs != 0 and upto / bs >= first_whole) .{ .from = upto / bs * bs, .to = upto } else null,
        };
    }
};

pub fn KvFs(comptime Store: type, comptime Data: type) type {
    assertStore(Store);
    assertData(Data);
    return struct {
        const Self = @This();
        pub const StoreType = Store;
        pub const Found = FoundT;
        /// The striping module over this filesystem (`kv_fs_stripes.zig`).
        pub const Stripes = kv_fs_stripes.Stripes(Self);
        /// `FUSE_EXPORT_SUPPORT` (charter §4): the INIT reply advertises it
        /// because this filesystem answers what the kernel's export
        /// operations ask — `LOOKUP(nodeid, ".")` for any inode kind (the
        /// handle decode, `fuse_get_dentry`) and `LOOKUP(dir, "..")` from
        /// the directory's DURABLE parent (`fuse_get_parent`, the reconnect
        /// walk to the root) — with the generation law `entry_generation`
        /// states. `filesystem.Filesystem.of` reads the declaration.
        pub const export_support = true;

        gpa: Allocator,
        io: Io,
        store: *Store,
        data: *Data,
        ttls: mount_options.Ttls,
        ttl_law: ?*const mount_options.TtlLaw,
        ring: ?*const ring_inodes.Table,
        inline_max: u64,
        block_size: u64,
        geo: layout.Geometry,
        blksize: u32,
        pending: economy.PendingTimes,
        /// The mount's live atime law (charter §4 "Access time"): the
        /// kernel mount's flags as the daemon's mountinfo watcher reads
        /// them (`cli/mount.AtimeWatch`), the kernel's relatime until it
        /// does; `SQUEEZEFS_ATIME` overrides the posture word.
        atime_law: atime.Live = .init(atime.Law.kernel_default),
        /// `Options.times_park`.
        times_park: bool,
        /// `Options.write_postlude_hold` (`holdPostlude`).
        write_hold: bool = false,
        /// `Options.syncfs_keeps_custody` (`syncfs`).
        syncfs_keeps_custody: bool = false,
        /// Test seam: a striped write parks AFTER its bytes landed and
        /// BEFORE its postlude's `I{ino}` guard until `write_hold_release`
        /// fires (the window a size-setting commit crosses whole).
        write_hold_pre_guard: bool = false,
        /// `Options.foreign_claim_hold`; `foreign_claim_held` once it held.
        foreign_claim_hold: ?[]const u8 = null,
        foreign_claim_held: std.atomic.Value(bool) = .init(false),
        /// `Options.corpse_destroy_hold`; `corpse_destroy_released` once the
        /// release file was found, `corpse_destroy_said` once the hold logged.
        corpse_destroy_hold: ?[]const u8 = null,
        corpse_destroy_released: std.atomic.Value(bool) = .init(false),
        corpse_destroy_said: std.atomic.Value(bool) = .init(false),
        /// `Options.landing_hold`; `writes_seen` counts the FUSE writes
        /// toward it.
        landing_hold: ?LandingHold = null,
        writes_seen: std.atomic.Value(u64) = .init(0),
        /// `Options.barrier_hold`; `barrier_hold_fired` once it fired.
        barrier_hold: ?BarrierHold = null,
        barrier_hold_fired: std.atomic.Value(bool) = .init(false),
        /// Level-1 per-inode FUSE op guards (shared with `lifecycle.zig`).
        op_guards: ?*op_guard.Table = null,
        op_probe: op_guard.Probe = op_guard.Probe.none,
        op_shared_enabled: bool = false,
        opens: ?*open_table.OpenTable = null,
        /// `Options.promote_kill_after_commit` (`promoteToStriped`).
        promote_kill_after_commit: bool,
        /// Test seam: the times drain parks between its claims snapshot and
        /// its guards until `write_hold_release` fires (the window a
        /// size-setting commit can cross).
        drain_hold: bool = false,
        write_hold_release: sync.Notify = .init,
        write_held: std.atomic.Value(u32) = .init(0),
        /// The data plane is live: false from the dismount's drain on (the
        /// slot plane's leave hands slots over after the plane is gone, so
        /// its times drain must never reach the plane — §AL.5's claims
        /// were landed and journaled by the dismount).
        data_live: bool = true,
        /// The drain cadence's wake (the daemon's `TimesDrainCadence` parks
        /// on it with the flush interval as its deadline): a park that
        /// crosses `PENDING_TIMES_DRAIN_CAP` notifies it ahead of the tick.
        times_drain_wake: sync.Notify = .init,
        /// A write-back timer pass landed a claimant's custody: the times
        /// drain runs right after the pass (§AL.5 rides §AJ's landing).
        /// Set and taken by the timer fiber alone (`drainAged`,
        /// `afterTimerPass`).
        claims_landed: bool = false,
        locks: dlm.Manager,
        /// The `..` memo and the depth memo beside it (`Memo`).
        memo: Memo = .{},
        /// The entry generation (charter §4 `FUSE_EXPORT_SUPPORT`): the
        /// kernel packs `(nodeid, i_generation)` into every file handle and
        /// a decode after the inode left its cache compares the generation
        /// `LOOKUP(nodeid, ".")` answers with the handle's (`fuse_get_dentry`:
        /// unequal ⇒ ESTALE; `fuse_iget`: a cached inode re-looked-up under
        /// another generation goes bad). So ONE value per ino for the set's
        /// life — and inos are never reused (charter §5.3, §5.5: cursors are
        /// floors), so one value per SET: the set uuid folded to the
        /// kernel's u32 `i_generation` (a handle minted on a PREVIOUS format
        /// of the same device answers ESTALE, never another file at the
        /// same ino), never 0 (`exportfs` tooling reads 0 as "none"); the
        /// root's is 0 (`fuse_lookup_name` forces it and warns once on any
        /// other). A store without an identity (the tests' MemStore): 1.
        entry_generation: u32,
        /// The reclaim gather.
        reclaim_lock: jc.SpinLock = .{},
        reclaim: std.ArrayList(u64) = .empty,
        /// The reclaim cadence's wake (it parks on it with its tick as the
        /// deadline): a gather that fills a batch notifies it — the destroy
        /// is never the forgetting thread's (`gatherCorpse`).
        reclaim_wake: sync.Notify = .init,
        /// A corpse destroy the heap refused stays gathered (a full metadata
        /// heap; `drainGather`): set at the first such deferral (the one
        /// warning), cleared by the tick whose drain defers nothing (the
        /// one info line). While set the full-batch wake leaves the
        /// deferred corpses to the tick: each retry may run the admission's
        /// return-room cycles.
        space_deferred: std.atomic.Value(bool) = .init(false),
        /// Corpses gathered or inside a destroy pass (`corpseUpstream`):
        /// raised at the gather, lowered once a pass's frees reached the
        /// data plane (a deferred corpse rejoins the gather first). Written
        /// at every delete's FORGET and every pass: on a cache line of its
        /// own.
        corpses_pending: OwnLine(std.atomic.Value(usize)) = .{ .v = .init(0) },
        /// The data plane's ENOSPC valve asked for the gather's destroy
        /// before the tick (`kickCorpses`).
        corpse_kick: std.atomic.Value(bool) = .init(false),
        /// Directory striping queued a census flip or migration (`kickStripeFlip`)
        /// and wants `ReclaimCadence` woken immediately instead of waiting up to
        /// `RECLAIM_CADENCE_NS` (5 s).
        stripe_kick: std.atomic.Value(bool) = .init(false),
        /// The inos this holder deleted whose record stands (decision 0003
        /// §DH; `DeleteRegistry`). Written only on a mount with a wire.
        deleted: DeleteRegistry,
        /// Every open and create takes the next (a RMW per op): on a cache
        /// line of its own, so no read-mostly field takes its invalidations
        /// (a layout shift once put it beside `io` and `xv`, which every op
        /// reads — the creates' regression of decision 0003 §DH.14).
        next_fh: OwnLine(std.atomic.Value(u64)) = .{ .v = .init(1) },
        /// From the INIT reply.
        minor: u32 = abi.FUSE_KERNEL_MINOR_VERSION,
        killpriv_v2: bool = false,
        /// The no-open posture (decision 0003 §AF), from INIT: a CREATE's
        /// reply leaves the kernel its FLUSH at every close, and FLUSH
        /// carries the write-back drain.
        no_open: bool = false,
        /// The write-back timer (decision 0003 §AJ), from INIT: every
        /// regular reply carries `FOPEN_NOFLUSH` and RELEASE drains nothing
        /// — the mount's timer lands custody (`drainAged`).
        writeback_timer: bool = false,
        /// From INIT: every close must send its FLUSH (decision 0005 K1).
        serves_locks: bool = false,
        /// The mount identity (the virtual inodes' owner).
        uid: u32,
        gid: u32,
        /// The virtual control inodes (`virtual_inodes.zig`) and the
        /// renderer behind them.
        virtuals: virtual_inodes.Registry,
        virtual: ?VirtualFace = null,
        /// The armed session host's `il0` synthesizer; null = not armed.
        il0: ?Il0Face = null,
        /// The read divert (charter §5.5): every foreign-slot read of the
        /// five read verbs goes through the token client; null = a flat
        /// mount (two probes, read locally). Bound by the daemon after
        /// `mount`, BELOW the level-1 op guard and before any (3) guard.
        divert: ?*read_divert.Divert = null,
        /// The token holder's registration filter (`ForeignWatch`); null =
        /// no wire (a flat mount: no member can hold a grant).
        foreign_watch: ?ForeignWatch = null,
        /// Cross-node `ship_write` / `ship_fsync` client face (`ForeignWrite`).
        foreign_write: ?ForeignWrite = null,
        /// Per-ino contention cache for foreign sub-block writes: once a
        /// foreign conditional `merge_blocks` conflicts or an external recall
        /// arrives on `ino`, sub-block writes route directly to `ship_write`
        /// for `CONTENDED_TTL_NS` (2 s).
        contended_foreign: [CONTENDED_SLOTS]ContendedEntry = @splat(.{}),
        /// Counts in-flight self-initiated foreign direct publishes / claims
        /// per stripe so recalls triggered by our own `merge_blocks` /
        /// `shipSizeClaim` do not falsely mark an uncontended file contended.
        foreign_direct_inflight: [CONTENDED_SLOTS]std.atomic.Value(u32) = @splat(.init(0)),
        /// Serializes concurrent remote `O_APPEND` `ship_write` calls at the
        /// holder strictly above level (1) so EOF reads never race.
        append_ship_lock: sync.Mutex = .init,
        /// The cross-owner plane (charter §5.5): an op whose objects span
        /// two members or two holders is ONE intent through it; null = a
        /// one-member mount (every op is the single entry). Bound by the
        /// daemon after `mount`.
        xv: ?*XvPlane = null,
        /// The set-wide `dir_rename` lease's taker (every directory-source
        /// rename across holders takes it); null = a flat mount.
        dir_rename: ?*sym_xv.dir_rename.Taker = null,
        /// Directory striping (charter §5.5): the prelude every dentry op
        /// runs; null = no cross-owner plane (a flat mount stripes nothing).
        stripes: ?*Stripes = null,
        /// Committed corpse destroys on this volume: the subtrahend of the
        /// LIVE inode population `statfs.ffree` reports (POSIX-1: never the
        /// monotone watermark, which made `IUsed` rise forever). Written
        /// at every destroy commit (the cadence, beside every op's reads):
        /// on a cache line of its own.
        destroys: OwnLine(inos.DestroyTally) = .{ .v = .{} },
        /// Mounted quota daemon (`Qsd`), bound by `mount.zig` (or portable
        /// unit tests) and unbound BEFORE `WirePlane.stop()`.
        qsd: ?*quota_qsd.Qsd = null,
        /// Project-scoped `statfs`/`df` query face (`QuotaPlane.queryProjectStatfs`).
        statfs_quota: ?ProjectStatfsSeam = null,
        /// Per-thread-lane × slot-bucket active local write counts (Dekker
        /// write-side gate pairing with `LeaseTable.beginRelease` `.seq_cst`
        /// store of `.releasing` and handover Step 1c's `isSlotDataClean`
        /// `.seq_cst` load). Each thread owns a cache-line-aligned lane so
        /// concurrent writers never bounce cache lines even on the same slot.
        active_write_lanes: [ACTIVE_WRITE_LANES]ActiveWriteLane = @splat(.{}),

        pub const ProjectQuotaView = struct {
            bytes_hard: u64 = 0,
            bytes_used: u64 = 0,
            inodes_hard: u64 = 0,
            inodes_used: u64 = 0,
        };

        pub const ProjectStatfsSeam = struct {
            ctx: *anyopaque,
            query: *const fn (ctx: *anyopaque, projid: u32) ?ProjectQuotaView,
        };

        /// Bind the store and the data face (the daemon's mount; `init` is
        /// the FUSE op).
        pub fn mount(gpa: Allocator, io: Io, store: *Store, data: *Data, opts: Options) Allocator.Error!Self {
            var self: Self = .{
                .gpa = gpa,
                .io = io,
                .store = store,
                .data = data,
                .ttls = opts.ttls,
                .ttl_law = opts.ttl_law,
                .ring = opts.ring,
                .inline_max = data.inlineMax(),
                .block_size = data.blockSize(),
                .geo = data.geometry(),
                .blksize = opts.page_size,
                .pending = try economy.PendingTimes.init(gpa),
                .times_park = opts.times_park,
                .write_hold = opts.write_postlude_hold,
                .syncfs_keeps_custody = opts.syncfs_keeps_custody,
                .foreign_claim_hold = opts.foreign_claim_hold,
                .corpse_destroy_hold = opts.corpse_destroy_hold,
                .promote_kill_after_commit = opts.promote_kill_after_commit,
                .landing_hold = opts.landing_hold,
                .barrier_hold = opts.barrier_hold,
                .op_guards = opts.op_guards,
                .op_probe = opts.op_probe,
                .op_shared_enabled = opts.op_shared_enabled,
                .opens = opts.opens,
                .locks = undefined,
                .deleted = undefined,
                .uid = opts.uid,
                .gid = opts.gid,
                .virtuals = virtual_inodes.Registry.init(gpa),
                .entry_generation = if (@hasDecl(Store, "setUuid")) entryGenerationOf(store.setUuid()) else 1,
            };
            errdefer self.pending.deinit();
            self.locks = try dlm.Manager.init(gpa, opts.dlm_stripes);
            errdefer self.locks.deinit();
            self.deleted = try DeleteRegistry.init(gpa);
            errdefer self.deleted.deinit(gpa);
            try self.reclaim.ensureTotalCapacity(gpa, 4 * RECLAIM_BATCH);
            return self;
        }

        pub fn unmount(self: *Self) void {
            self.virtuals.deinit();
            self.reclaim.deinit(self.gpa);
            self.deleted.deinit(self.gpa);
            self.memo.parents.deinit(self.gpa);
            self.memo.depths.deinit(self.gpa);
            self.locks.deinit();
            self.pending.deinit();
            self.* = undefined;
        }

        /// Bind the `.stats`/`.config`/`.trace` renderer (after `mount`,
        /// before the session arms).
        pub fn bindVirtual(self: *Self, face: VirtualFace) void {
            self.virtual = face;
        }

        /// Bind the token read divert (after `mount`, before the session
        /// arms).
        pub fn bindDivert(self: *Self, d: *read_divert.Divert) void {
            self.divert = d;
        }

        /// The wire's faces this filesystem reads: does a foreign member hold
        /// a grant on this holder's `local` — `held` exact, `may_hold` the
        /// registration filter read SeqCst (`tokens.table.Holder.
        /// mayHoldOrdered`: one load, false is exact for every grant
        /// registered before the delete raised its registry cell — the
        /// Dekker pair of `DeleteRegistry`) — and `drop_kernel_view`, this mount's
        /// kernel view of `local` invalidated as a recall invalidates it
        /// (its pages and attributes, queued on the sideband).
        const CONTENDED_SLOTS: usize = 1024;
        const CONTENDED_TTL_NS: u64 = 2 * std.time.ns_per_s;
        /// Window after a foreign directory recall or cross-owner mutation during
        /// which point lookups route via token-free `LookupExact` (with 0 kernel
        /// entry TTL) instead of installing a directory token that the next
        /// commit immediately recalls.
        const HOT_DIR_TTL_NS: u64 = 500 * std.time.ns_per_ms; // 500 ms: bridges active mutation storms while reverting to cached tokens once read-only phases start
        const ContendedEntry = struct {
            ino: std.atomic.Value(u64) = .init(0),
            until_ns: std.atomic.Value(u64) = .init(0),
            hot_dir_until_ns: std.atomic.Value(u64) = .init(0),
        };

        pub const ForeignWatch = struct {
            ctx: *anyopaque,
            held: *const fn (ctx: *anyopaque, local: u64) bool,
            may_hold: *const fn (ctx: *anyopaque, local: u64) bool,
            /// Live-only variant of `may_hold` (excluding §AG.2 kernel-pinned-only
            /// grants) used by regular-file write watch (`recallIfWatched`,
            /// `directWriteEligible`); null falls back to `may_hold`.
            may_hold_live: ?*const fn (ctx: *anyopaque, local: u64) bool = null,
            drop_kernel_view: *const fn (ctx: *anyopaque, local: u64) void,
            /// Recall remote tokens on a size-neutral local write (e.g. W1
            /// in-place patch) so remote readers purge stale cached blocks
            /// immediately (`shared_write_model.W1Watch`).
            recall: ?*const fn (ctx: *anyopaque, local: u64) void = null,

            fn mayHoldLive(self: ForeignWatch, local: u64) bool {
                return if (self.may_hold_live) |f| f(self.ctx, local) else self.may_hold(self.ctx, local);
            }
        };

        pub const ForeignWrite = struct {
            ctx: *anyopaque,
            write: *const fn (ctx: *anyopaque, global: u64, offset: u64, data: []const u8, flags: u16) errors.Error!?sym_xv.record_ship.WriteFace.WriteResult,
            fsync: *const fn (ctx: *anyopaque, global: u64, datasync: bool) errors.Error!?void,
        };

        /// Bind the token holder's filter (after `mount`, before the session
        /// arms; null unbinds it before the wire stops).
        pub fn bindForeignWatch(self: *Self, w: ?ForeignWatch) void {
            self.foreign_watch = w;
        }

        pub fn bindForeignWrite(self: *Self, w: ?ForeignWrite) void {
            self.foreign_write = w;
        }

        /// Bind (or, with null, unbind BEFORE `WirePlane.stop()`) the mount's `Qsd`,
        /// wiring the Local Quota Valve (`kickCorpsesForQuota`) automatically.
        pub fn bindQsd(self: *Self, q: ?*quota_qsd.Qsd) void {
            if (self.qsd) |prev| prev.corpse_kick = null;
            self.qsd = q;
            if (q) |curr| curr.bindCorpseKick(.{ .ctx = self, .kick = &kickCorpsesForQuota });
        }

        /// Bind (or clear) the project-scoped `statfs`/`df` query seam.
        pub fn bindProjectStatfs(self: *Self, s: ?ProjectStatfsSeam) void {
            self.statfs_quota = s;
        }

        /// Local Quota Valve (`Qsd.CorpseKickSeam`): synchronously drains pending
        /// forgotten corpses so their bytes and inodes credit immediately before
        /// issuing a QMT RPC or returning `EDQUOT`. Safe because every quota
        /// reservation runs strictly BEFORE `(3.5)/(3.7)/(4a)` locks.
        fn kickCorpsesForQuota(ctx: *anyopaque) u64 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const before = self.destroys.v.load();
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{} };
            self.drainGather(&c, 1, false) catch {};
            return self.destroys.v.load() -| before;
        }

        fn quotaEnforced(self: *const Self) bool {
            const q = self.qsd orelse return false;
            return q.anyEnforced();
        }

        fn reserveQuota(self: *Self, triplet: quota_types.QuotaTriplet, caller_uid: u32, want_bytes: u64, want_inodes: u64) Error!quota_qsd.QuotaReservation {
            const q = self.qsd orelse return .noop;
            if (!q.anyEnforced()) return .noop;
            return q.reserve(triplet, caller_uid, want_bytes, want_inodes) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.QuotaExceeded,
            };
        }

        fn reserveTransferQuota(self: *Self, old_trip: quota_types.QuotaTriplet, new_trip: quota_types.QuotaTriplet, caller_uid: u32, alloc_bytes: u64) Error!quota_qsd.QuotaTransferReservation {
            const q = self.qsd orelse return .noop;
            if (!q.anyEnforced()) return .noop;
            return q.reserveTransfer(old_trip, new_trip, caller_uid, alloc_bytes) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.QuotaExceeded,
            };
        }

        fn reserveDataHoles(self: *Self, ino: u64, triplet: quota_types.QuotaTriplet, caller_uid: u32, first_blk: u32, last_blk: u32) Error!void {
            if (!@hasDecl(Data, "reserveHoleBlocks")) return;
            return self.data.reserveHoleBlocks(ino, triplet, caller_uid, first_blk, last_blk);
        }

        fn commitDataHoles(self: *Self, ino: u64, first_blk: u32, last_blk: u32) void {
            if (!@hasDecl(Data, "commitHoleWriters")) return;
            self.data.commitHoleWriters(ino, first_blk, last_blk);
        }

        fn abortDataHoles(self: *Self, ino: u64, first_blk: u32, last_blk: u32) void {
            if (!@hasDecl(Data, "abortHoleWriters")) return;
            self.data.abortHoleWriters(ino, first_blk, last_blk);
        }

        fn contendedSlotIdx(local: u64) usize {
            return @intCast(dlm.splitmix64(local) & (CONTENDED_SLOTS - 1));
        }

        fn contendedSlot(self: *Self, local: u64) *ContendedEntry {
            return &self.contended_foreign[contendedSlotIdx(local)];
        }

        fn markContendedForeign(self: *Self, local: u64) void {
            const e = self.contendedSlot(local);
            e.until_ns.store(clock.monotonicNs() + CONTENDED_TTL_NS, .monotonic);
            e.ino.store(local, .release);
        }

        fn isContendedForeign(self: *Self, local: u64) bool {
            const e = self.contendedSlot(local);
            if (e.ino.load(.acquire) != local) return false;
            return clock.monotonicNs() < e.until_ns.load(.monotonic);
        }

        fn markHotForeignDir(self: *Self, local: u64) void {
            const e = self.contendedSlot(local);
            e.hot_dir_until_ns.store(clock.monotonicNs() + HOT_DIR_TTL_NS, .monotonic);
            e.ino.store(local, .release);
        }

        pub fn isHotForeignDir(self: *Self, local: u64) bool {
            const e = self.contendedSlot(local);
            if (e.ino.load(.acquire) != local) return false;
            return clock.monotonicNs() < e.hot_dir_until_ns.load(.monotonic);
        }

        /// Called on incoming token recalls: marks foreign directories hot so
        /// subsequent point lookups avoid grant/recall ping-pong, and if this
        /// mount is NOT currently executing its own direct foreign publish /
        /// size claim on `global` (`foreign_direct_inflight == 0`), marks it
        /// contended so sub-block writes route straight to `ship_write`.
        pub fn noteForeignRecalled(self: *Self, global: u64) void {
            if (!self.foreignSlot(global)) return;
            const local = localOf(global) catch return;
            self.markHotForeignDir(local);
            if (self.foreign_direct_inflight[contendedSlotIdx(local)].load(.acquire) != 0) return;
            self.markContendedForeign(local);
        }

        /// Arm the `il0` rendezvous blob (an interception mount's session
        /// host, after the session is up) — or, with null, unarm it (the
        /// host's teardown: GETXATTR answers ENODATA again).
        pub fn bindIl0(self: *Self, face: ?Il0Face) void {
            self.il0 = face;
        }

        pub const XvPlane = sym_xv.ops.Plane(Store);

        /// Bind the cross-owner plane (after `mount`, before the session
        /// arms); the roll-forward of open intents runs here, before any
        /// request is served.
        pub fn bindXv(self: *Self, p: *XvPlane) Error!u32 {
            self.xv = p;
            p.witness = .{ .ctx = self, .readInode = &xvWitnessRead };
            p.served_corpse = .{ .ctx = self, .note = &xvServedCorpse };
            p.parked.on_corpse = .{ .ctx = self, .note = &xvServedCorpse };
            return p.recoverOpen(now()) catch |e| return xvErr(e);
        }

        /// Disarm the cross-owner callbacks before the bound plane is torn down.
        pub fn unbindXv(self: *Self) void {
            const p = self.xv orelse return;
            p.served_corpse = null;
            p.parked.on_corpse = null;
            p.witness = null;
            self.xv = null;
        }

        fn xvServedCorpse(ctx: *anyopaque, global_ino: u64) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.noteServedCorpse(global_ino);
        }

        /// Arm directory striping over the bound plane (after `bindXv`,
        /// before the wire serves): the plane's striping face and the
        /// served-insert census sink are this module's.
        pub fn bindStripes(self: *Self, k: u8, floor: sym_xv.stripe.Floor) Allocator.Error!*Stripes {
            const p = self.xv.?;
            const st = try Stripes.create(self.gpa, self.io, self, p, k, floor);
            self.stripes = st;
            p.striping = st.face();
            p.served_insert = st.servedInsertSink();
            return st;
        }

        /// Disarm (before `unmount`; the plane's faces are cleared first).
        pub fn unbindStripes(self: *Self) void {
            const st = self.stripes orelse return;
            if (self.xv) |p| {
                p.striping = null;
                p.served_insert = null;
            }
            self.stripes = null;
            st.destroy();
        }

        /// The cross-owner cadence the daemon's reclaim fiber drives: the
        /// roll-forward of abandoned intents, the gauges, the striped
        /// directories' lazy migration — passes that may wait on a guard.
        pub fn xvCadenceTick(self: *Self) void {
            const p = self.xv orelse return;
            _ = p.cadenceTick(clock.monotonicNs()) catch |e| log.warn("cross-owner cadence: a roll-forward pass failed ({t}); the next tick retries", .{e});
            if (self.stripes) |st| st.tick();
        }

        /// The membership cadence's cross-owner half (decision 0003 §AE.2):
        /// the parked guard scopes' expiry sweep and the register's gauges —
        /// never a wait on a guard (it frees the guards the reclaim fiber's
        /// passes may wait on).
        pub fn xvSweepTick(self: *Self) void {
            const p = self.xv orelse return;
            _ = p.sweepParked(clock.monotonicNs());
        }

        /// The wall-clock stamp every record mutation carries.
        pub fn nowNs() u64 {
            return now();
        }

        fn xvWitnessRead(ctx: *anyopaque, global: u64) errors.Error!?InodeValue {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.readInodeOpt(localOf(global) catch return null);
        }

        fn xvErr(e: sym_xv.ops.Error) Error {
            return sym_xv.ops.coreError(e);
        }

        /// Do these GLOBAL inos live on two members or two holders?
        fn spansHomes(self: *Self, globals: []const u64) bool {
            const p = self.xv orelse return false;
            return p.spans(globals);
        }

        /// Must a namespace op run as ONE intent: its objects span homes, or
        /// every one is ANOTHER holder's (decision 0003 §X.7 — a local commit
        /// of records this mount does not hold is its door's refusal at
        /// best, and the reads it revalidates under its guards are this
        /// mount's view, never the holder's: a rename found its source
        /// absent and answered ENOENT).
        fn needsIntent(self: *Self, globals: []const u64) bool {
            return self.spansHomes(globals) or self.foreignSlot(globals[0]);
        }

        /// Does another appender lease `global`'s slot (the record ship's
        /// resolver: a flat mount never says yes)?
        fn foreignSlot(self: *Self, global: u64) bool {
            const p = self.xv orelse return false;
            if (@hasDecl(Store, "fastSlotWriteState")) {
                if (self.store.fastSlotWriteState(route_table.slotOf(global)) == .local) return false;
            }
            return !p.isLocal(global);
        }

        /// True while `global`'s slot is actively closing for handover or
        /// cutover (`.releasing` or `.migrating`). Reads `LeaseTable.view`
        /// (`.seq_cst`), forming the load half of `SlotWriteGate`'s Dekker pair.
        fn isSlotReleasing(self: *Self, global: u64) bool {
            if (@hasDecl(Store, "isSlotReleasing")) {
                return self.store.isSlotReleasing(route_table.slotOf(global));
            }
            return false;
        }

        const SlotWriteState = enum { local, releasing, foreign };

        /// Single-probe write-admission state for `global`: checks `MetaSet`'s
        /// lock-free `fastSlotWriteState` (`.seq_cst` word load + `.acquire`
        /// `learnt_n` load) on the hot path, falling back to full resolution
        /// only for foreign/unsettled states or test stores.
        fn slotWriteState(self: *Self, global: u64) SlotWriteState {
            if (@hasDecl(Store, "fastSlotWriteState")) {
                switch (self.store.fastSlotWriteState(route_table.slotOf(global))) {
                    .local => return .local,
                    .releasing => return .releasing,
                    .slow => {},
                }
            }
            if (self.isSlotReleasing(global)) return .releasing;
            if (self.foreignSlot(global)) return .foreign;
            return .local;
        }

        fn slotReleasingOrForeign(self: *Self, global: u64) bool {
            return self.slotWriteState(global) != .local;
        }

        fn activeWriteBucket(slot: u16) u8 {
            return @intCast(slot % ACTIVE_WRITE_BUCKETS);
        }

        fn hasActiveSlotWrites(self: *const Self, slot: u16, comptime order: std.builtin.AtomicOrder) bool {
            const b = activeWriteBucket(slot);
            for (&self.active_write_lanes) |*lane| {
                if (lane.buckets[b].load(order) != 0) return true;
            }
            return false;
        }

        /// Dekker write-side gate for slot handover safety: raises
        /// `active_write_lanes[lane].buckets[bucket]` (`.seq_cst`) BEFORE
        /// reading `slotWriteState` (`.seq_cst` load of `LeaseTable.view`),
        /// pairing with `handover.transfer` Step 1 (`beginRelease` `.seq_cst`
        /// store `.releasing`) and Step 1c (`isSlotDataClean` `.seq_cst` load).
        /// Guarantees no local write enters `DataPlane` write-back custody once
        /// the slot begins releasing, and no handover proceeds while a local
        /// write or its custody is still in RAM.
        const SlotWriteGate = struct {
            fs: *Self,
            token: SlotWriteToken = .{},
            active: bool = false,

            fn enter(fs: *Self, global: u64) Error!SlotWriteGate {
                const tok: SlotWriteToken = .{
                    .lane = currentWriteLane(),
                    .bucket = activeWriteBucket(route_table.slotOf(global)),
                };
                // SeqCst RMW pairs with `LeaseTable.beginRelease`'s SeqCst
                // store of `.releasing` and Step 1c's SeqCst load in
                // `isSlotDataClean`.
                _ = fs.active_write_lanes[tok.lane].buckets[tok.bucket].fetchAdd(1, .seq_cst);
                if (fs.slotWriteState(global) != .local) {
                    _ = fs.active_write_lanes[tok.lane].buckets[tok.bucket].fetchSub(1, .release);
                    return error.SlotMoved;
                }
                return .{ .fs = fs, .token = tok, .active = true };
            }

            const ClassifyResult = union(enum) {
                local: SlotWriteGate,
                releasing,
                foreign,
            };

            /// Combined Dekker entry + foreign/releasing classification for
            /// `writeArm`: one L1-local atomic increment + one `slotWriteState`
            /// load replaces repeated `foreignSlot`/`isSlotReleasing` probes.
            fn enterOrClassify(fs: *Self, global: u64) ClassifyResult {
                const tok: SlotWriteToken = .{
                    .lane = currentWriteLane(),
                    .bucket = activeWriteBucket(route_table.slotOf(global)),
                };
                // SeqCst RMW pairs with `LeaseTable.beginRelease`'s SeqCst
                // store of `.releasing` and Step 1c's SeqCst load in
                // `isSlotDataClean`.
                _ = fs.active_write_lanes[tok.lane].buckets[tok.bucket].fetchAdd(1, .seq_cst);
                return switch (fs.slotWriteState(global)) {
                    .local => .{ .local = .{ .fs = fs, .token = tok, .active = true } },
                    .releasing => blk: {
                        _ = fs.active_write_lanes[tok.lane].buckets[tok.bucket].fetchSub(1, .release);
                        break :blk .releasing;
                    },
                    .foreign => blk: {
                        _ = fs.active_write_lanes[tok.lane].buckets[tok.bucket].fetchSub(1, .release);
                        break :blk .foreign;
                    },
                };
            }

            fn release(self: *SlotWriteGate) void {
                if (!self.active) return;
                self.active = false;
                // Release pairs with Step 1c's SeqCst load in `isSlotDataClean`:
                // every write to `DataPlane` custody and `PendingTimes`
                // happens-before handover observes `active_write_lanes == 0`.
                _ = self.fs.active_write_lanes[self.token.lane].buckets[self.token.bucket].fetchSub(1, .release);
            }
        };

        /// Public face for `filesystem.Filesystem.is_foreign`: lets
        /// `lifecycle.zig` skip local level-1 `op_guard` acquisition on
        /// foreign-slot ops so no `op_guard` is held across a peer RPC.
        pub fn isForeignIno(self: *Self, global: u64) bool {
            return self.slotWriteState(global) == .foreign;
        }

        fn ScopedLocalGuard(comptime G: type) type {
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

        /// ONE shipped record verb to the file's holder.
        fn shipRecord(self: *Self, global: u64, call: sym_xv.record_ship.Call) Error!sym_xv.record_ship.Reply {
            const p = self.xv.?;
            return (sym_xv.record_ship.ship(p.resolver, p.volume, global, call, 0) catch |e| {
                if (e == error.Gone) return self.staleBy(try localOf(global), &fuse_estale_ship_gone);
                return sym_xv.record_ship.coreError(e);
            }) orelse error.SlotMoved;
        }

        /// Run `plan` as ONE intent under its travelling guards; a live
        /// refusal answers the refused step's errno. An intent left open at
        /// a slot move stays this op's under a move gate (`c.move`): the
        /// gate's re-issue resumes it (decision 0003 §X.2); without a gate
        /// it is the cadence's.
        fn runPlan(self: *Self, c: *Ctx, plan: *const sym_xv.steps.Plan) Error!sym_xv.ops.Done {
            const p = self.xv.?;
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            // Fast path for a 2-step fresh-mint create (`[create_inode (local),
            // insert_dentry (foreign)]`): the child inode is freshly minted and
            // unreachable by any other op until step 1 lands, so holding ONLY the
            // local `I{child}` guard and letting `serveStep` acquire `I{parent}`
            // (shared for regular files) + `D{parent, name}` inline eliminates
            // the synchronous `XvGuards` round trip with zero deadlock/livelock risk.
            if (plan.op == .create and plan.len == 2 and plan.steps[0] == .create_inode and plan.steps[1] == .insert_dentry) {
                const child_global = plan.steps[0].create_inode.ino;
                const parent_global = plan.steps[1].insert_dentry.parent;
                if (!self.foreignSlot(child_global) and self.foreignSlot(parent_global)) {
                    var local_g = self.locks.lockManyUncancelable(self.io, &.{.{ .ino = try localOf(child_global), .mode = .exclusive }}, &.{}) catch unreachable;
                    defer local_g.release(self.io);
                    var left: ?sym_xv.ops.HeldOpen = null;
                    const done = p.executeFreshCreate(plan, now(), if (c.move != null) &left else null) catch |e| {
                        if (left) |l| self.holdOpen(c, l);
                        return xvErr(e);
                    };
                    if (done.refused) |e| return e;
                    return done;
                }
            }
            const scope = p.mintScope();
            var held = p.acquirePlanGuards(plan, scope, false) catch |e| return xvErr(e);
            defer held.release(self.gpa);
            var left: ?sym_xv.ops.HeldOpen = null;
            const done = p.executeWithGuards(plan, &held, now(), if (c.move != null) &left else null) catch |e| {
                if (left) |l| self.holdOpen(c, l);
                return xvErr(e);
            };
            if (done.refused) |e| return e;
            return done;
        }

        /// The open intent named in the op's attempt state, with the
        /// give-up that hands it to the cadence.
        fn holdOpen(self: *Self, c: *Ctx, l: sym_xv.ops.HeldOpen) void {
            c.move.?.open = .{ .home = l.home, .tx_id = l.tx_id, .abandon = &abandonHeldFn, .ctx = self };
        }

        fn abandonHeldFn(ctx: *anyopaque, tx_id: u64) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.xv) |p| p.abandonHeld(tx_id);
        }

        /// The re-issue of an op whose earlier attempt left its intent open
        /// (decision 0003 §X.2): THAT intent resumed under the op — its
        /// outcomes, or the live refusal's errno. Null = nothing to resume
        /// (the op runs from the top), or the record another roller retired
        /// meanwhile (the op runs from the top against that outcome).
        fn resumeOpen(self: *Self, c: *Ctx) Error!?sym_xv.ops.Done {
            const m = c.move orelse return null;
            const oi = m.open orelse return null;
            m.open = null;
            const p = self.xv.?;
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            var left: ?sym_xv.ops.HeldOpen = null;
            const done = p.resumeHeld(.{ .home = oi.home, .tx_id = oi.tx_id }, now(), &left) catch |e| switch (e) {
                error.Gone => return null,
                else => |ee| {
                    if (left) |l| self.holdOpen(c, l);
                    return xvErr(ee);
                },
            };
            if (done.refused) |e| return e;
            return done;
        }

        /// The op's first attempt names what it is about (the resume's
        /// reply and memo updates read it back).
        fn noteSubjects(c: *Ctx, subject: u64, subject2: ?u64) void {
            const m = c.move orelse return;
            m.subject = subject;
            m.subject2 = subject2;
        }

        /// A create whose child is the op's OWN (its intent resumed, or its
        /// first attempt's name found landed): the first attempt's child
        /// answered — the same ino, never EEXIST against itself — with the
        /// memo and the shape `xvCreate` leaves.
        fn ownCreate(self: *Self, global: u64, logical_parent: u64) Error!filesystem.Entry {
            const local = try localOf(global);
            const v = (try self.readInodeOpt(local)) orelse return error.InputOutput;
            if (economy.isDirMode(v.mode)) self.rememberParent(global, logical_parent);
            return self.entryOf(global, v);
        }

        /// The child this op minted on an earlier attempt, when `found` is
        /// it (its name landed before the move refused the reply).
        fn isOwnChild(c: *const Ctx, found: u64) bool {
            const m = c.move orelse return false;
            const own = m.subject orelse return false;
            return own == found;
        }

        /// A locally dispatched op whose commit door answered `SlotBusy`
        /// (the slot read ours at the plan, another appender held it at the
        /// door) is re-dispatched ONCE through the cross-owner arm.
        fn redispatches(self: *Self, e: Error) bool {
            if (e != error.SlotMoved or self.xv == null) return false;
            sym_xv.ops.stats.xv_cross_owner_op_slot_moved_redispatches.inc();
            return true;
        }

        /// Whether `found` (a directory) holds any entry, at its holder.
        fn dirHasEntriesAt(self: *Self, found: Found) Error!bool {
            if (try self.tokenServe(found.local, .{ .dentries = true })) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return false;
                return (e.dir orelse return false).len != 0;
            }
            return self.dirHasEntries(found.local);
        }

        /// `tokenServe(object, wants)`: null = read locally; else the pinned
        /// token entry (released by the caller) or `gone`.
        fn tokenServe(self: *Self, object: u64, wants: read_divert.cache.Wants) Error!?read_divert.cache.Serve {
            const d = self.divert orelse return null;
            // A try-only read (§AB.1) never asks a holder: a foreign object
            // is the lane's (a cached token's serve included — its refresh
            // may dial).
            if (node_cache.try_only and d.isForeign(object)) return error.WouldBlock;
            return d.serve(self.io, object, wants) catch |e| return read_divert.coreError(e);
        }

        fn prefetchReaddirForeign(self: *Self, visible: []const u64, lookahead: []const u64) void {
            const d = self.divert orelse return;
            if (visible.len == 0 or node_cache.try_only) return;
            d.prefetchReaddirWindow(self.io, visible, lookahead);
        }

        // ---- the virtual control inodes (virtual_inodes.zig) ----

        /// The frozen attributes of a generation: a regular 0400 file owned
        /// by the mount identity, `size` the served bytes, `blocks` in
        /// 512 B units, times = now.
        fn virtualAttr(self: *Self, ino: u64, size: u64) abi.fuse_attr {
            const stamp: i64 = @bitCast(now());
            const v: InodeValue = .{ .mode = S.IFREG | virtual_inodes.VIRTUAL_INODE_MODE, .uid = self.uid, .gid = self.gid, .nlink = 1, .size = size, .atime = @bitCast(stamp), .mtime = @bitCast(stamp), .ctime = @bitCast(stamp) };
            var a = codec.attrFromInode(ino, v, self.blksize);
            a.blocks = virtual_inodes.blocksOf(size);
            return a;
        }

        /// `lookup(1, ".stats"|".config"|".trace")`: ONE render in flight
        /// per class, in arrival order (`virtual_inodes` module doc) — the
        /// leader renders and mints, a lookup arriving meanwhile waits for
        /// the next render and shares it; reply with BOTH TTLs 0 (every
        /// walk revalidates — a fresh generation per consumer, a prompt
        /// FORGET).
        fn lookupVirtual(self: *Self, c: *Ctx, class: virtual_inodes.Class) Error!filesystem.Entry {
            const face = self.virtual orelse return error.FileNotFound;
            if (class == .stats) self.publishMemoGauges();
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            fuse_virtual_lookups.inc();
            const got = try self.virtuals.lookup(self.io, class, face.build, face.ctx, self.gpa);
            return .{ .nodeid = got.ino, .entry_ttl_ns = 0, .attr_ttl_ns = 0, .attr = self.virtualAttr(got.ino, got.len) };
        }

        fn virtualGetattr(self: *Self, ino: u64) Error!filesystem.Attr {
            const size = self.virtuals.size(ino) orelse return error.StaleHandle;
            return .{ .attr_ttl_ns = 0, .attr = self.virtualAttr(ino, size) };
        }

        /// A name a user may create, remove, rename or link at `parent`: the
        /// root's three virtual names are refused EPERM (they are served by
        /// lookup alone and a real dentry would be shadowed forever).
        fn checkMutableName(parent_global: u64, name: []const u8) Error!void {
            try checkName(name);
            if (parent_global == inos.ROOT_INO and virtual_inodes.classOfName(name) != null) return error.PermissionDenied;
        }

        // ---- clone & copy_file_range (charter §8 `clone`; FUSE_COPY_FILE_RANGE) ----

        pub const CloneOutcome = struct {
            /// The dest's GLOBAL ino (a NEW inode).
            dest_ino: u64,
            /// Bindings now referenced by both owners with the SHARED bit.
            blocks_shared: u64,
            /// Inline bytes copied (an inline source has no blocks).
            inline_bytes: u64,
        };

        pub const CloneError = Error || error{ StagedSource, NotAFile };

        const PairLayoutGuard = struct {
            first: Data.LayoutGuard,
            second: ?Data.LayoutGuard,

            fn release(self: PairLayoutGuard, io: Io) void {
                if (self.second) |g| g.release(io);
                self.first.release(io);
            }
        };

        /// Take `(3.7)` layout locks on `a` and `b` in canonical ascending
        /// stripe order, collapsing to ONE lock when both share a stripe.
        fn lockLayoutPair(self: *Self, a: u64, b: u64) PairLayoutGuard {
            const sa = layout.LayoutLocks.stripeOf(a);
            const sb = layout.LayoutLocks.stripeOf(b);
            if (sa == sb) return .{ .first = self.data.lockLayout(self.io, a), .second = null };
            const first_ino = if (sa < sb) a else b;
            const second_ino = if (sa < sb) b else a;
            return .{ .first = self.data.lockLayout(self.io, first_ino), .second = self.data.lockLayout(self.io, second_ino) };
        }

        /// Canonical 4a exclusive guards on `(a, b)` + one transaction
        /// (deduped when `a == b`; only for same-slot commits).
        fn beginExclusivePair(self: *Self, a: u64, b: u64, site: tx.Site) Error!*tx.KvTx {
            if (a == b) return self.beginExclusive(a, site);
            var plan: economy.GuardPlan = .{};
            plan.inode_reqs[0] = .{ .ino = a, .mode = .exclusive };
            plan.inode_reqs[1] = .{ .ino = b, .mode = .exclusive };
            plan.inode_len = 2;
            const held = try self.lockPlan(&plan);
            return self.beginWith(held, site);
        }

        /// Stage and commit `takenShared` on `src`'s own slot/MDT in bounded
        /// chunks (strictly single-member transactions, never spanning MDTs).
        fn commitSrcSharedRefs(self: *Self, c: *Ctx, src: u64, bindings: []const kvmap.CloneBinding) Error!void {
            const chunk = self.geo.chunk;
            const step: usize = @min(self.data.kvmapChunk(), kvmap.CROSSING_CHUNK);
            var pos: usize = 0;
            while (pos < bindings.len) {
                const n = @min(step, bindings.len - pos);
                const t = try self.beginExclusive(src, @src());
                var t_owned = true;
                errdefer if (t_owned) self.store.abandon(t);
                for (bindings[pos .. pos + n]) |b| {
                    try block_refs.stageOps(t, &.{block_refs.takenShared(.{
                        .vol_tag = b.mapping.vol_tag,
                        .block_idx = b.mapping.blockIdx(chunk),
                        .owner_ino = src,
                        .block_index = b.src_block,
                    })});
                }
                t_owned = false;
                try self.commit(c, t);
                pos += n;
            }
        }

        /// Stage `dest`'s layout xattr (`LAYOUT_XATTR`) into `t`.
        fn stageLayoutRaw(self: *Self, t: *tx.KvTx, dest: u64, l: Layout) Error!void {
            const enc = try l.encodeAlloc(self.gpa);
            defer self.gpa.free(enc);
            const k = try self.xattrKeyFor(dest, LAYOUT_XATTR);
            if (k.existing) |e| self.gpa.free(e);
            try self.stageXattrPut(t, &k.k, LAYOUT_XATTR, enc);
        }

        /// Update `dest`'s inode size, times, and optional `alloc_bytes` via
        /// delta (never clobbering unrelated fields).
        fn stageDestSizeAndTimes(t: *tx.KvTx, dest: u64, final_size: u64, new_alloc_bytes: ?u64) Error!void {
            const stamp = now();
            var mask: u16 = record.DELTA_SIZE | record.DELTA_TIMES;
            var fields: InodeValue = .{ .size = final_size, .mtime = stamp, .ctime = stamp };
            if (new_alloc_bytes) |ab| {
                fields.alloc_bytes = ab;
                mask |= record.DELTA_ALLOC_BYTES;
            }
            try t.stageDelta(key.TREE_INODES, &key.inodeKey(dest), .{ .mask = mask, .fields = fields });
        }

        const CowShareOutcome = struct {
            blocks_shared: u64 = 0,
            /// Relative block offset inside `[0, block_count)` where a pin
            /// failed and byte-copy fallback should resume; null = complete.
            fallback_from_block: ?u32 = null,
        };

        /// Zero-DMA CoW block sharing over `[src_first, src_first + block_count)`
        /// of a striped (inline-map or `kvmap`) source into
        /// `[dst_first, dst_first + block_count)` of a local destination.
        /// Respects `(3.7) -> (4a)` lock order, RES-1 post-lock frees, single-
        /// slot/MDT transactions, and bounded `kvmap` chunk sizes so multi-GiB
        /// clones never exceed the journal entry cap.
        fn cowShareStripedRange(
            self: *Self,
            c: *Ctx,
            src_global: u64,
            src: u64,
            dest_global: u64,
            dest: u64,
            src_first: u32,
            dst_first: u32,
            block_count: u32,
            final_dest_size: u64,
            dest_had_size: u64,
        ) Error!CowShareOutcome {
            const gpa = self.gpa;
            const chunk = self.geo.chunk;
            const bs = self.block_size;
            const dst_end: u64 = @as(u64, dst_first) + block_count;
            const src_end_req: u64 = @as(u64, src_first) + block_count;

            // Pre-(3.7) preparation on an existing kvmap destination: drain any
            // active sweep cursor and punch the target range so straddling runs
            // split cleanly and overwritten blocks free with RES-1 before new
            // shared records land.
            {
                const drec0 = try self.readLayout(dest);
                defer self.freeLayout(drec0);
                if (drec0) |dr| if (dr.layout.kvmapHead()) |h| {
                    if (h.sweep != null) self.data.drainKvmapSweep(dest, 0);
                    if (block_count > 0 and self.data.hasVolumes()) {
                        _ = try self.data.punchBlocks(self.io, dest, dst_first, @intCast(dst_end - 1));
                    }
                };
            }

            // Pre-reserve quota for CoW destination bytes STRICTLY BEFORE `(3.7)` locks.
            const dest_v0 = try self.readHeld(dest);
            const dest_trip: quota_types.QuotaTriplet = .{ .uid = dest_v0.uid, .gid = dest_v0.gid, .projid = dest_v0.projid };
            var cow_qres: quota_qsd.QuotaReservation = .noop;
            var cow_settled_bytes: u64 = 0;
            defer {
                if (cow_qres.active) {
                    if (cow_settled_bytes != 0) cow_qres.finishActual(cow_settled_bytes, 0) else cow_qres.release();
                }
            }
            if (self.quotaEnforced() and block_count > 0) {
                const sv0 = try self.readHeld(src);
                const max_src_blocks: u64 = @min(sv0.alloc_bytes / bs, @as(u64, block_count));
                if (max_src_blocks > 0) {
                    cow_qres = try self.reserveQuota(dest_trip, c.uid, max_src_blocks * bs, 0);
                }
            }

            var after: AfterCommit = .{};
            defer self.dropAfter(&after);
            var out: CowShareOutcome = .{};
            var dest_final_kind: layout.Kind = .striped;
            var committed_size: u64 = dest_had_size;

            {
                const pair = self.lockLayoutPair(src, dest);
                defer pair.release(self.io);

                const src_rec = try self.readLayout(src);
                defer self.freeLayout(src_rec);
                const dest_rec = try self.readLayout(dest);
                defer self.freeLayout(dest_rec);

                const src_is_kvmap = src_rec != null and src_rec.?.layout.isKvmap();
                const dest_is_kvmap = dest_rec != null and dest_rec.?.layout.isKvmap();
                const dest_is_inline_striped = dest_rec != null and dest_rec.?.layout.kind == .striped and !dest_is_kvmap;
                const same_slot = route_table.slotOf(src_global) == route_table.slotOf(dest_global) and !self.spansHomes(&.{ src_global, dest_global });

                // Count surviving destination inline entries outside [dst_first, dst_end).
                // POSIX copy_file_range only overwrites [off_out, off_out + len);
                // preallocated extents outside that range always survive.
                var surviving_dest: usize = 0;
                if (dest_is_inline_striped) {
                    for (dest_rec.?.layout.entries) |e| {
                        const b = e.block();
                        if (b < dst_first or b >= dst_end) surviving_dest += 1;
                    }
                }

                // Collect inline-map source bindings when source is not kvmap.
                var src_inline_binds: std.ArrayList(kvmap.CloneBinding) = .empty;
                defer src_inline_binds.deinit(gpa);
                if (!src_is_kvmap) if (src_rec) |sr| if (sr.layout.kind == .striped) {
                    for (sr.layout.entries) |ew| {
                        const b = ew.block();
                        if (b < src_first or b >= src_end_req) continue;
                        const m = Mapping.decode(ew.mapping, chunk) catch return error.InputOutput;
                        if (m.damaged) return error.InputOutput;
                        if (m.unwritten) continue;
                        try src_inline_binds.append(gpa, .{
                            .src_block = b,
                            .dst_block = dst_first + (b - src_first),
                            .mapping = m,
                        });
                    }
                };

                const inline_cap = self.data.inlineMapCap();
                const use_inline_map = !src_is_kvmap and !dest_is_kvmap and (surviving_dest + src_inline_binds.items.len <= inline_cap);

                if (use_inline_map) {
                    // Build sorted merged entry list for destination.
                    var merged: std.ArrayList(layout.MapEntryWire) = .empty;
                    defer merged.deinit(gpa);
                    try merged.ensureTotalCapacity(gpa, surviving_dest + src_inline_binds.items.len);

                    // Lookup existing dest bindings inside [dst_first, dst_end) to
                    // detect same-ref idempotent overwrites vs displaced blocks.
                    var displaced_refs: std.ArrayList(block_refs.RefOp) = .empty;
                    defer displaced_refs.deinit(gpa);
                    var newly_pinned: std.ArrayList(Mapping) = .empty;
                    defer newly_pinned.deinit(gpa);
                    var pinned_owned = true;
                    errdefer if (pinned_owned) for (newly_pinned.items) |m| self.data.unpinForClone(m);

                    // Non-striped dest being wholly replaced: release its old copy/staged ring.
                    if (dest_rec != null and !dest_is_inline_striped) {
                        noteDisplaced(dest, dest_rec, &after);
                        for (after.slice()) |e| {
                            try displaced_refs.append(gpa, block_refs.released(.{
                                .vol_tag = e.mapping.vol_tag,
                                .block_idx = e.mapping.blockIdx(chunk),
                                .owner_ino = dest,
                                .block_index = e.block,
                            }));
                        }
                    }

                    // Existing striped dest entries: keep outside range, check inside range.
                    if (dest_is_inline_striped) {
                        for (dest_rec.?.layout.entries) |ew| {
                            const b = ew.block();
                            if (b < dst_first or b >= dst_end) {
                                merged.appendAssumeCapacity(ew);
                                continue;
                            }
                            const old_m = Mapping.decode(ew.mapping, chunk) catch return error.InputOutput;
                            // Check if source binds the exact same physical block here.
                            var same_ref = false;
                            for (src_inline_binds.items) |sb| {
                                if (sb.dst_block == b) {
                                    same_ref = old_m.sameRef(sb.mapping, chunk);
                                    break;
                                }
                            }
                            if (!same_ref) {
                                after.push(b, old_m);
                                try displaced_refs.append(gpa, block_refs.released(.{
                                    .vol_tag = old_m.vol_tag,
                                    .block_idx = old_m.blockIdx(chunk),
                                    .owner_ino = dest,
                                    .block_index = b,
                                }));
                            }
                        }
                    }

                    // Pin every newly shared source binding (skipping same-ref).
                    var pin_ok = true;
                    for (src_inline_binds.items) |sb| {
                        var already_same = false;
                        if (dest_is_inline_striped) {
                            if (dest_rec.?.layout.lookup(chunk, sb.dst_block)) |old_m| {
                                already_same = old_m.sameRef(sb.mapping, chunk);
                            }
                        }
                        if (!already_same) {
                            if (!self.data.pinForClone(sb.mapping)) {
                                pin_ok = false;
                                break;
                            }
                            try newly_pinned.append(gpa, sb.mapping);
                        }
                        merged.appendAssumeCapacity((layout.MapEntry{ .block = sb.dst_block, .mapping = sb.mapping }).encode());
                    }
                    if (!pin_ok) {
                        for (newly_pinned.items) |m| self.data.unpinForClone(m);
                        pinned_owned = false;
                        return .{ .blocks_shared = 0, .fallback_from_block = 0 };
                    }
                    std.mem.sort(layout.MapEntryWire, merged.items, {}, struct {
                        fn lt(_: void, x: layout.MapEntryWire, y: layout.MapEntryWire) bool {
                            return x.block() < y.block();
                        }
                    }.lt);

                    const total_ref_ops = src_inline_binds.items.len * 2 + displaced_refs.items.len;
                    const one_tx = same_slot and total_ref_ops <= kvmap.CROSSING_CHUNK;
                    if (!one_tx and src_inline_binds.items.len != 0) {
                        try self.commitSrcSharedRefs(c, src, src_inline_binds.items);
                    }
                    const t = if (one_tx) try self.beginExclusivePair(src, dest, @src()) else try self.beginExclusive(dest, @src());
                    var t_owned = true;
                    errdefer if (t_owned) self.store.abandon(t);
                    const new_layout = Layout.stripedInline(final_dest_size, merged.items);
                    try self.stageLayoutRaw(t, dest, new_layout);
                    if (displaced_refs.items.len != 0) try block_refs.stageOps(t, displaced_refs.items);
                    for (src_inline_binds.items) |sb| {
                        const dref: block_refs.Reference = .{
                            .vol_tag = sb.mapping.vol_tag,
                            .block_idx = sb.mapping.blockIdx(chunk),
                            .owner_ino = dest,
                            .block_index = sb.dst_block,
                        };
                        if (one_tx) {
                            const sref: block_refs.Reference = .{
                                .vol_tag = sb.mapping.vol_tag,
                                .block_idx = sb.mapping.blockIdx(chunk),
                                .owner_ino = src,
                                .block_index = sb.src_block,
                            };
                            try block_refs.stageOps(t, &.{ block_refs.takenShared(sref), block_refs.takenShared(dref) });
                        } else {
                            try block_refs.stageOps(t, &.{block_refs.takenShared(dref)});
                        }
                    }
                    const new_alloc_inline = @as(u64, merged.items.len) * bs;
                    const old_alloc_inline = (try self.readInode(dest)).alloc_bytes;
                    try stageDestSizeAndTimes(t, dest, final_dest_size, new_alloc_inline);
                    var inline_credit: u64 = 0;
                    if (new_alloc_inline > old_alloc_inline) {
                        if (cow_qres.active) {
                            try cow_qres.stage(new_alloc_inline - old_alloc_inline, 0, t);
                        } else if (self.qsd) |q| {
                            try q.stageDebit(dest_trip, new_alloc_inline - old_alloc_inline, 0, t);
                        }
                    } else if (new_alloc_inline < old_alloc_inline) {
                        inline_credit = old_alloc_inline - new_alloc_inline;
                        if (self.qsd) |q| try q.stageCredit(dest_trip, inline_credit, 0, t);
                    }
                    if (after.n != 0) self.holdAfter(&after);
                    t_owned = false;
                    try self.commit(c, t);
                    if (new_alloc_inline > old_alloc_inline) {
                        if (cow_qres.active) {
                            cow_qres.finish();
                        } else if (self.qsd) |q| {
                            q.recordBypassDebit(dest_trip, new_alloc_inline - old_alloc_inline, 0) catch {};
                        }
                    } else {
                        cow_qres.release();
                        if (inline_credit != 0) if (self.qsd) |q| q.credit(dest_trip, inline_credit, 0, null) catch {};
                    }
                    pinned_owned = false;
                    out.blocks_shared = src_inline_binds.items.len;
                    committed_size = final_dest_size;
                    dest_final_kind = .striped;
                } else {
                    // ---- CHUNKED KVMAP PATH ----
                    try self.data.stampBlockMapTree();
                    var dest_has_kvmap = dest_is_kvmap;
                    var dest_gen: u64 = if (dest_is_kvmap) (dest_rec.?.layout.kvmapHead().?.gen orelse kvmap.FIRST_MAP_GEN) else kvmap.FIRST_MAP_GEN;
                    var head_size_written: u64 = if (dest_is_kvmap) dest_rec.?.layout.size else 0;
                    var pending_nonstriped_displaced = false;
                    var dest_alloc_bytes: u64 = (try self.readInode(dest)).alloc_bytes;

                    // If dest was striped inline-map and is now crossing to kvmap,
                    // migrate its surviving inline entries into TREE_BLOCK_MAP first.
                    if (dest_is_inline_striped) {
                        var keep_recs: std.ArrayList(kvmap.Rec) = .empty;
                        defer keep_recs.deinit(gpa);
                        var drop_refs: std.ArrayList(block_refs.RefOp) = .empty;
                        defer drop_refs.deinit(gpa);
                        for (dest_rec.?.layout.entries) |ew| {
                            const b = ew.block();
                            const m = Mapping.decode(ew.mapping, chunk) catch return error.InputOutput;
                            if (b < dst_first or b >= dst_end) {
                                try keep_recs.append(gpa, kvmap.Rec.point(b, m));
                            } else {
                                after.push(b, m);
                                try drop_refs.append(gpa, block_refs.released(.{
                                    .vol_tag = m.vol_tag,
                                    .block_idx = m.blockIdx(chunk),
                                    .owner_ino = dest,
                                    .block_index = b,
                                }));
                            }
                        }
                        if (keep_recs.items.len != 0 or drop_refs.items.len != 0) {
                            keep_recs.items.len = kvmap.canonicalize(keep_recs.items, chunk);
                            const t = try self.beginExclusive(dest, @src());
                            var t_owned = true;
                            errdefer if (t_owned) self.store.abandon(t);
                            for (keep_recs.items) |r| kvmap.stagePut(t, dest, r) catch return error.InputOutput;
                            if (drop_refs.items.len != 0) try block_refs.stageOps(t, drop_refs.items);
                            if (keep_recs.items.len != 0) {
                                try self.stageLayoutRaw(t, dest, Layout.stripedKvmap(dest_had_size, null, kvmap.FIRST_MAP_GEN));
                                dest_has_kvmap = true;
                                head_size_written = dest_had_size;
                            } else {
                                try self.stageLayoutRaw(t, dest, Layout.stripedInline(dest_had_size, &.{}));
                            }
                            const migrated_alloc = @as(u64, surviving_dest) * bs;
                            var mig_credit: u64 = 0;
                            if (migrated_alloc != dest_alloc_bytes) {
                                try t.stageDelta(key.TREE_INODES, &key.inodeKey(dest), .{ .mask = record.DELTA_ALLOC_BYTES, .fields = .{ .alloc_bytes = migrated_alloc } });
                                if (migrated_alloc < dest_alloc_bytes) {
                                    mig_credit = dest_alloc_bytes - migrated_alloc;
                                    if (self.qsd) |q| try q.stageCredit(dest_trip, mig_credit, 0, t);
                                }
                            }
                            if (after.n != 0) self.holdAfter(&after);
                            t_owned = false;
                            try self.commit(c, t);
                            if (mig_credit != 0) if (self.qsd) |q| q.credit(dest_trip, mig_credit, 0, null) catch {};
                            dest_alloc_bytes = migrated_alloc;
                        }
                    } else if (!dest_is_kvmap and dest_rec != null) {
                        noteDisplaced(dest, dest_rec, &after);
                        pending_nonstriped_displaced = after.n != 0 or after.staged != null;
                    }

                    // Determine effective source ceiling (respecting any active sweep cursor).
                    var src_limit: u64 = src_end_req;
                    if (src_rec) |sr| if (sr.layout.kvmapHead()) |h| {
                        if (h.sweep) |k| src_limit = @min(src_limit, k);
                    };

                    const budget: u32 = @min(self.data.kvmapChunk(), kvmap.CROSSING_CHUNK);
                    const map_store = kvmap.Store.from(Store, self.store);
                    var cursor_src: ?u32 = if (src_first < src_limit) src_first else null;
                    var inline_idx: usize = 0;

                    while (cursor_src) |from| {
                        var ch: kvmap.CloneChunk = if (src_is_kvmap)
                            kvmap.planCloneChunk(map_store, gpa, src, from, src_limit, src_first, dst_first, budget, chunk) catch |e| return switch (e) {
                                error.OutOfMemory => error.OutOfMemory,
                                error.WouldBlock => error.WouldBlock,
                                error.MappingDamaged, error.Corrupt, error.Io => error.InputOutput,
                            }
                        else blk: {
                            var c_out: kvmap.CloneChunk = .{};
                            errdefer c_out.deinit(gpa);
                            const take = @min(@as(usize, budget), src_inline_binds.items.len - inline_idx);
                            if (take > 0) {
                                try c_out.bindings.appendSlice(gpa, src_inline_binds.items[inline_idx .. inline_idx + take]);
                                try c_out.dest_recs.ensureTotalCapacity(gpa, take);
                                for (c_out.bindings.items) |b| c_out.dest_recs.appendAssumeCapacity(kvmap.Rec.point(b.dst_block, b.mapping));
                                c_out.dest_recs.items.len = kvmap.canonicalize(c_out.dest_recs.items, chunk);
                                inline_idx += take;
                                c_out.next_src = if (inline_idx < src_inline_binds.items.len) src_inline_binds.items[inline_idx].src_block else null;
                            }
                            break :blk c_out;
                        };
                        defer ch.deinit(gpa);
                        if (ch.bindings.items.len == 0) break;

                        // Pin every block in this chunk before committing.
                        var pinned: usize = 0;
                        var pin_ok = true;
                        for (ch.bindings.items) |b| {
                            if (!self.data.pinForClone(b.mapping)) {
                                pin_ok = false;
                                break;
                            }
                            pinned += 1;
                        }
                        if (!pin_ok) {
                            for (ch.bindings.items[0..pinned]) |b| self.data.unpinForClone(b.mapping);
                            out.fallback_from_block = ch.bindings.items[0].src_block - src_first;
                            break;
                        }
                        var chunk_pinned_owned = true;
                        errdefer if (chunk_pinned_owned) {
                            for (ch.bindings.items) |b| self.data.unpinForClone(b.mapping);
                        };

                        // Step 1: mark source refs SHARED on source's member/slot.
                        try self.commitSrcSharedRefs(c, src, ch.bindings.items);

                        // Step 2: publish dest kvmap records + dest SHARED refs (+ head / size).
                        const is_last = ch.next_src == null;
                        const t_dst = try self.beginExclusive(dest, @src());
                        var t_owned = true;
                        errdefer if (t_owned) self.store.abandon(t_dst);
                        for (ch.dest_recs.items) |r| {
                            kvmap.stagePut(t_dst, dest, r) catch return error.InputOutput;
                        }
                        for (ch.bindings.items) |b| {
                            try block_refs.stageOps(t_dst, &.{block_refs.takenShared(.{
                                .vol_tag = b.mapping.vol_tag,
                                .block_idx = b.mapping.blockIdx(chunk),
                                .owner_ino = dest,
                                .block_index = b.dst_block,
                            })});
                        }
                        const chunk_base_alloc: u64 = if (!dest_has_kvmap and (pending_nonstriped_displaced or (!dest_is_kvmap and dest_rec != null))) 0 else dest_alloc_bytes;
                        const next_alloc = chunk_base_alloc + @as(u64, ch.bindings.items.len) * bs;
                        if (pending_nonstriped_displaced) {
                            for (after.slice()) |e| {
                                try block_refs.stageOps(t_dst, &.{block_refs.released(.{
                                    .vol_tag = e.mapping.vol_tag,
                                    .block_idx = e.mapping.blockIdx(chunk),
                                    .owner_ino = dest,
                                    .block_index = e.block,
                                })});
                            }
                            if (after.n != 0) self.holdAfter(&after);
                            pending_nonstriped_displaced = false;
                        }
                        if (!dest_has_kvmap) {
                            const last_dst_b = ch.bindings.items[ch.bindings.items.len - 1].dst_block;
                            const reach = @min(final_dest_size, (@as(u64, last_dst_b) + 1) * bs);
                            const init_size = if (is_last) final_dest_size else @max(dest_had_size, reach);
                            try self.stageLayoutRaw(t_dst, dest, Layout.stripedKvmap(init_size, null, kvmap.FIRST_MAP_GEN));
                            dest_has_kvmap = true;
                            dest_gen = kvmap.FIRST_MAP_GEN;
                            head_size_written = init_size;
                        } else if (is_last and head_size_written != final_dest_size) {
                            try self.stageLayoutRaw(t_dst, dest, Layout.stripedKvmap(final_dest_size, null, dest_gen));
                            head_size_written = final_dest_size;
                        }
                        if (is_last) {
                            try stageDestSizeAndTimes(t_dst, dest, final_dest_size, next_alloc);
                            committed_size = final_dest_size;
                        } else {
                            try t_dst.stageDelta(key.TREE_INODES, &key.inodeKey(dest), .{ .mask = record.DELTA_ALLOC_BYTES, .fields = .{ .alloc_bytes = next_alloc } });
                        }
                        var chunk_debit: u64 = 0;
                        var chunk_credit: u64 = 0;
                        if (next_alloc > dest_alloc_bytes) {
                            chunk_debit = next_alloc - dest_alloc_bytes;
                            if (self.qsd) |q| try q.stageDebit(dest_trip, chunk_debit, 0, t_dst);
                        } else if (next_alloc < dest_alloc_bytes) {
                            chunk_credit = dest_alloc_bytes - next_alloc;
                            if (self.qsd) |q| try q.stageCredit(dest_trip, chunk_credit, 0, t_dst);
                        }
                        t_owned = false;
                        try self.commit(c, t_dst);
                        if (chunk_debit != 0) {
                            if (cow_qres.active) {
                                cow_settled_bytes += chunk_debit;
                            } else if (self.qsd) |q| {
                                q.recordBypassDebit(dest_trip, chunk_debit, 0) catch {};
                            }
                        } else if (chunk_credit != 0) {
                            if (self.qsd) |q| q.credit(dest_trip, chunk_credit, 0, null) catch {};
                        }
                        chunk_pinned_owned = false;
                        dest_alloc_bytes = next_alloc;
                        out.blocks_shared += ch.bindings.items.len;
                        cursor_src = ch.next_src;
                    }

                    // Finalize destination head + inode size when the loop ended on
                    // trailing holes, an all-holes source, or mid-file pin fallback.
                    if (out.fallback_from_block) |fb| {
                        if (out.blocks_shared > 0) {
                            const partial_size = @max(dest_had_size, @as(u64, dst_first + fb) * bs);
                            const t_fin = try self.beginExclusive(dest, @src());
                            var t_owned = true;
                            errdefer if (t_owned) self.store.abandon(t_fin);
                            if (dest_has_kvmap and head_size_written != partial_size) {
                                try self.stageLayoutRaw(t_fin, dest, Layout.stripedKvmap(partial_size, null, dest_gen));
                            }
                            try stageDestSizeAndTimes(t_fin, dest, partial_size, dest_alloc_bytes);
                            t_owned = false;
                            try self.commit(c, t_fin);
                            committed_size = partial_size;
                        }
                    } else if (committed_size != final_dest_size or pending_nonstriped_displaced or (dest_has_kvmap and head_size_written != final_dest_size)) {
                        // Avoid leaving a sweep-less empty kvmap head with size > 0 (C11).
                        var empty_kvmap_head = false;
                        if (dest_has_kvmap and out.blocks_shared == 0) {
                            const rep = kvmap.verifyBlockMap(map_store, gpa, dest, chunk) catch null;
                            if (rep != null and rep.?.records == 0) empty_kvmap_head = true;
                        }
                        const t_fin = try self.beginExclusive(dest, @src());
                        var t_owned = true;
                        errdefer if (t_owned) self.store.abandon(t_fin);
                        if (pending_nonstriped_displaced) {
                            for (after.slice()) |e| {
                                try block_refs.stageOps(t_fin, &.{block_refs.released(.{
                                    .vol_tag = e.mapping.vol_tag,
                                    .block_idx = e.mapping.blockIdx(chunk),
                                    .owner_ino = dest,
                                    .block_index = e.block,
                                })});
                            }
                            if (after.n != 0) self.holdAfter(&after);
                            pending_nonstriped_displaced = false;
                            if (!dest_has_kvmap) {
                                try self.stageLayoutRaw(t_fin, dest, Layout.stripedInline(final_dest_size, &.{}));
                                dest_alloc_bytes = 0;
                            }
                        } else if (empty_kvmap_head) {
                            try self.stageLayoutRaw(t_fin, dest, Layout.stripedInline(final_dest_size, &.{}));
                            dest_has_kvmap = false;
                            dest_alloc_bytes = 0;
                        } else if (dest_has_kvmap and head_size_written != final_dest_size) {
                            try self.stageLayoutRaw(t_fin, dest, Layout.stripedKvmap(final_dest_size, null, dest_gen));
                        } else if (!dest_has_kvmap and final_dest_size > self.inline_max and dest_rec == null) {
                            try self.stageLayoutRaw(t_fin, dest, Layout.stripedInline(final_dest_size, &.{}));
                            dest_alloc_bytes = 0;
                        }
                        try stageDestSizeAndTimes(t_fin, dest, final_dest_size, dest_alloc_bytes);
                        t_owned = false;
                        try self.commit(c, t_fin);
                        committed_size = final_dest_size;
                    }
                    dest_final_kind = if (dest_has_kvmap or final_dest_size > self.inline_max or out.blocks_shared > 0) .striped else .inline_;
                }
            }

            // RES-1: frees, cache invalidations, and shape publication after (3.7) drops.
            self.afterCommit(&after);
            self.data.invalidateMapCache(dest);
            try self.noteSizeSet(dest, committed_size);
            _ = self.pending.retire(dest);
            self.recallIfWatched(dest);
            return out;
        }

        /// INSTANT CoW at the refs level (works both offline and online, across
        /// single- or multi-MDT sets, for ALL layout shapes: empty, inline,
        /// packed, striped inline-map, and tree-mapped `kvmap`). Nothing is
        /// DMA'd: packed tenants share their window (sealing an open pack first
        /// when online), striped and `kvmap` files share their block bindings
        /// with RAM pins and durable SHARED `+ref`s on both owners (chunked at
        /// `CROSSING_CHUNK` so arbitrarily large files fit within one journal
        /// entry per tx), and inline files copy their bytes. A STAGED source
        /// promotes first when the staging ring is live; offline (no staging
        /// ring) it refuses `error.StagedSource`.
        pub fn cloneFile(self: *Self, c: *Ctx, src_global: u64, dest_parent: u64, dest_name: []const u8) CloneError!CloneOutcome {
            const src = try localOf(src_global);
            var sv = try self.readInode(src);
            if (sv.mode & S.IFMT != S.IFREG) return error.NotAFile;

            // Settle live write custody and promote staged residents when the
            // mount holds a live staging ring.
            if (self.data.hasVolumes()) {
                if (self.data.hasWriteCustody(src)) self.data.flushCustody(self.io, src);
                const pre = try self.readLayout(src);
                defer self.freeLayout(pre);
                if (pre) |r| if (r.layout.kind == .staged) {
                    if (!self.data.stagingOn()) return error.StagedSource;
                    try self.data.fsync(self.io, src, stagingKeyOf(src, r.layout));
                };
            }

            sv = try self.readInode(src);
            const src_size = self.claimedSize(src, sv);
            const rec = try self.readLayout(src);
            defer self.freeLayout(rec);
            const kind = kindOf(rec);
            if (kind == .staged) return error.StagedSource;

            // Seal an open pack before creating dest / taking (3.7) locks.
            if (kind == .packed_) {
                const m = rec.?.layout.durableCopy() orelse return error.InputOutput;
                if (m.damaged) return error.InputOutput;
                self.data.sealOpenPackForClone(m);
            }

            const entry = try self.createChild(c, dest_parent, dest_name, .{ .mode = (sv.mode & 0o7777) | S.IFREG });
            const dest = try localOf(entry.nodeid);

            switch (kind) {
                .staged => unreachable, // checked above
                .inline_ => {
                    const clone_bytes = if (rec) |r| layout.quotaBytes(r.layout, self.block_size) else 0;
                    const dv_clone = try self.readHeld(dest);
                    var qres = try self.reserveQuota(.{ .uid = dv_clone.uid, .gid = dv_clone.gid, .projid = dv_clone.projid }, c.uid, clone_bytes, 0);
                    errdefer qres.release();
                    const pair = self.lockLayoutPair(src, dest);
                    defer pair.release(self.io);
                    const t = try self.beginExclusive(dest, @src());
                    var t_owned = true;
                    errdefer if (t_owned) self.store.abandon(t);
                    var inline_bytes: u64 = 0;
                    if (rec) |r| {
                        try self.stageLayoutRaw(t, dest, r.layout);
                        inline_bytes = r.layout.data.len;
                    }
                    try stageDestSizeAndTimes(t, dest, src_size, clone_bytes);
                    try qres.stage(clone_bytes, 0, t);
                    t_owned = false;
                    try self.commit(c, t);
                    qres.finish();
                    self.data.invalidateMapCache(dest);
                    _ = self.pending.retire(dest);
                    return .{ .dest_ino = entry.nodeid, .blocks_shared = 0, .inline_bytes = inline_bytes };
                },
                .packed_ => {
                    const r = rec.?;
                    const m = r.layout.durableCopy() orelse return error.InputOutput;
                    const clone_bytes = layout.quotaBytes(r.layout, self.block_size);
                    const dv_clone = try self.readHeld(dest);
                    var qres = try self.reserveQuota(.{ .uid = dv_clone.uid, .gid = dv_clone.gid, .projid = dv_clone.projid }, c.uid, clone_bytes, 0);
                    errdefer qres.release();
                    const pair = self.lockLayoutPair(src, dest);
                    defer pair.release(self.io);
                    if (!self.data.pinForClone(m)) return error.InputOutput;
                    var pin_owned = true;
                    errdefer if (pin_owned) self.data.unpinForClone(m);

                    const same_slot = route_table.slotOf(src_global) == route_table.slotOf(entry.nodeid) and !self.spansHomes(&.{ src_global, entry.nodeid });
                    const binding = [_]kvmap.CloneBinding{.{ .src_block = 0, .dst_block = 0, .mapping = m }};
                    if (!same_slot) try self.commitSrcSharedRefs(c, src, &binding);

                    const t = if (same_slot) try self.beginExclusivePair(src, dest, @src()) else try self.beginExclusive(dest, @src());
                    var t_owned = true;
                    errdefer if (t_owned) self.store.abandon(t);
                    try self.stageLayoutRaw(t, dest, r.layout);
                    const dref: block_refs.Reference = .{ .vol_tag = m.vol_tag, .block_idx = m.blockIdx(self.geo.chunk), .owner_ino = dest, .block_index = 0 };
                    if (same_slot) {
                        const sref: block_refs.Reference = .{ .vol_tag = m.vol_tag, .block_idx = m.blockIdx(self.geo.chunk), .owner_ino = src, .block_index = 0 };
                        try block_refs.stageOps(t, &.{ block_refs.takenShared(sref), block_refs.takenShared(dref) });
                    } else {
                        try block_refs.stageOps(t, &.{block_refs.takenShared(dref)});
                    }
                    try stageDestSizeAndTimes(t, dest, src_size, clone_bytes);
                    try qres.stage(clone_bytes, 0, t);
                    t_owned = false;
                    try self.commit(c, t);
                    qres.finish();
                    pin_owned = false;
                    self.data.invalidateMapCache(dest);
                    _ = self.pending.retire(dest);
                    return .{ .dest_ino = entry.nodeid, .blocks_shared = 1, .inline_bytes = 0 };
                },
                .striped => {
                    const total_blocks: u32 = if (src_size == 0) 0 else @intCast((src_size + self.block_size - 1) / self.block_size);
                    const res = try self.cowShareStripedRange(c, src_global, src, entry.nodeid, dest, 0, 0, total_blocks, src_size, 0);
                    if (res.fallback_from_block != null) return error.InputOutput;
                    return .{ .dest_ino = entry.nodeid, .blocks_shared = res.blocks_shared, .inline_bytes = 0 };
                },
            }
        }

        /// `FUSE_COPY_FILE_RANGE`: zero-DMA metadata-only CoW for block-aligned
        /// ranges (and whole-file packed clones, plus partial EOF tail blocks
        /// when not preserving bytes past `off_out + len`), with transparent
        /// byte-copy fallback for inline files, unaligned/sub-block ranges,
        /// foreign-slot files across daemons, and untracked blocks.
        ///
        /// Block-alignment preservation across Linux FUSE's `0x7ffff000` clamp:
        /// when `off_in` and `off_out` are block-aligned and `want > bs` does
        /// not reach `src` EOF, `want` is rounded down to a whole multiple of
        /// `block_size` so subsequent kernel/caller loop iterations stay aligned
        /// and achieve 100% zero-DMA CoW on multi-GiB files.
        pub fn copy_file_range(self: *Self, c: *Ctx, a: filesystem.CopyFileRangeArgs) Error!filesystem.Written {
            if (a.flags != 0) return error.InvalidArgument;
            if (virtual_inodes.isVirtualIno(a.ino_in) or virtual_inodes.isVirtualIno(a.ino_out)) return error.InvalidArgument;
            const src = try localOf(a.ino_in);
            const dest = try localOf(a.ino_out);

            var sv = try self.readHeld(src);
            var dv = try self.readHeld(dest);
            if (sv.mode & S.IFMT == S.IFDIR or dv.mode & S.IFMT == S.IFDIR) return error.IsDir;
            if (sv.mode & S.IFMT != S.IFREG or dv.mode & S.IFMT != S.IFREG) return error.InvalidArgument;

            // Destination inode flags (IMMUTABLE / APPEND).
            const dest_size0 = self.claimedSize(dest, dv);
            if (dv.flags & record.INODE_FLAG_IMMUTABLE != 0) {
                fuse_inode_flag_refusals.inc();
                return error.PermissionDenied;
            }
            if (dv.flags & record.INODE_FLAG_APPEND != 0 and a.off_out != dest_size0) {
                fuse_inode_flag_refusals.inc();
                return error.PermissionDenied;
            }
            if (a.len == 0) return .{ .size = 0 };

            const src_size0 = self.claimedSize(src, sv);
            if (a.off_in >= src_size0) return .{ .size = 0 };

            const bs = self.block_size;
            var want: u64 = @min(a.len, src_size0 - a.off_in);
            const max_reply: u64 = (std.math.maxInt(u32) / bs) * bs;
            if (want > max_reply) want = max_reply;
            // Preserve block alignment across Linux FUSE's 0x7ffff000 chunk cap.
            if (a.off_in % bs == 0 and a.off_out % bs == 0 and want > bs and (a.off_in + want) < src_size0 and (want % bs != 0)) {
                want -= want % bs;
            }
            const out_end = std.math.add(u64, a.off_out, want) catch return error.FileTooBig;
            if (out_end > self.maxFileSize()) {
                fuse_write_u32_index_refused.inc();
                return error.FileTooBig;
            }
            if (!self.data.hasVolumes() and out_end > self.inline_max) {
                fuse_write_no_data_volume_refused.inc();
                return error.FileTooBig;
            }
            // POSIX copy_file_range(2): overlapping ranges on one inode refuse EINVAL.
            if (src == dest and a.off_in < out_end and a.off_out < a.off_in + want) return error.InvalidArgument;

            fuse_copy_file_range_ops.inc();
            if (self.fileAccessed(src, &sv, 0)) c.atime_parked = true;

            var cfr_sg: ScopedLocalGuard(op_guard.PairGuard) = .{ .io = self.io };
            defer cfr_sg.deinit();
            var both_local = self.data.hasVolumes() and !self.foreignSlot(a.ino_in) and !self.foreignSlot(a.ino_out);
            if (both_local and c.needsLocalOpGuard()) {
                if (self.op_guards) |guards| {
                    cfr_sg.bind(c, guards.acquirePair(self.io, a.ino_in, .exclusive, a.ino_out, .exclusive));
                    both_local = !self.foreignSlot(a.ino_in) and !self.foreignSlot(a.ino_out);
                }
            }
            if (!both_local) {
                c.releaseOpGuard();
                const copied = try self.copyRangeBytes(c, a.ino_in, src, a.off_in, a.ino_out, a.off_out, want);
                try self.stripPrivsAfterFallocate(c, a.ino_out, dest);
                return .{ .size = @intCast(copied), .durable = self.foreignSlot(a.ino_out) };
            }

            // Settle source write custody & promote staged source so CoW sees
            // durable block bindings (and settled size).
            if (self.data.hasWriteCustody(src)) self.data.flushCustody(self.io, src);
            {
                const pre_src = try self.readLayout(src);
                defer self.freeLayout(pre_src);
                if (pre_src) |r| if (r.layout.kind == .staged and self.data.stagingOn()) {
                    try self.data.fsync(self.io, src, stagingKeyOf(src, r.layout));
                };
            }
            if (src != dest and self.data.hasWriteCustody(dest)) self.data.flushCustody(self.io, dest);

            sv = try self.readHeld(src);
            dv = try self.readHeld(dest);
            const src_size = self.claimedSize(src, sv);
            const dest_size = self.claimedSize(dest, dv);
            if (a.off_in >= src_size) return .{ .size = 0 };
            if (want > src_size - a.off_in) want = src_size - a.off_in;
            const final_out_end = a.off_out + want;
            const final_dest_size = @max(dest_size, final_out_end);
            const replace_whole_dest = a.off_out == 0 and final_out_end >= dest_size;

            const src_rec = try self.readLayout(src);
            defer self.freeLayout(src_rec);
            const src_kind = kindOf(src_rec);

            // Fast zero-DMA path A: whole-file packed clone into an empty dest.
            if (src_kind == .packed_ and src != dest and a.off_in == 0 and a.off_out == 0 and want == src_size and dest_size == 0) {
                const drec0 = try self.readLayout(dest);
                defer self.freeLayout(drec0);
                if (drec0 == null or (drec0.?.layout.kind == .inline_ and drec0.?.layout.data.len == 0)) {
                    const m = src_rec.?.layout.durableCopy() orelse return error.InputOutput;
                    if (m.damaged) return error.InputOutput;
                    self.data.sealOpenPackForClone(m);
                    const clone_bytes = layout.quotaBytes(src_rec.?.layout, self.block_size);
                    var qres = try self.reserveQuota(.{ .uid = dv.uid, .gid = dv.gid, .projid = dv.projid }, c.uid, clone_bytes, 0);
                    defer qres.release();
                    var pinned_ok = false;
                    {
                        const pair = self.lockLayoutPair(src, dest);
                        defer pair.release(self.io);
                        if (self.data.pinForClone(m)) {
                            pinned_ok = true;
                            var pin_owned = true;
                            errdefer if (pin_owned) self.data.unpinForClone(m);
                            const same_slot = route_table.slotOf(a.ino_in) == route_table.slotOf(a.ino_out) and !self.spansHomes(&.{ a.ino_in, a.ino_out });
                            const binding = [_]kvmap.CloneBinding{.{ .src_block = 0, .dst_block = 0, .mapping = m }};
                            if (!same_slot) try self.commitSrcSharedRefs(c, src, &binding);
                            const t = if (same_slot) try self.beginExclusivePair(src, dest, @src()) else try self.beginExclusive(dest, @src());
                            var t_owned = true;
                            errdefer if (t_owned) self.store.abandon(t);
                            try self.stageLayoutRaw(t, dest, src_rec.?.layout);
                            const dref: block_refs.Reference = .{ .vol_tag = m.vol_tag, .block_idx = m.blockIdx(self.geo.chunk), .owner_ino = dest, .block_index = 0 };
                            if (same_slot) {
                                const sref: block_refs.Reference = .{ .vol_tag = m.vol_tag, .block_idx = m.blockIdx(self.geo.chunk), .owner_ino = src, .block_index = 0 };
                                try block_refs.stageOps(t, &.{ block_refs.takenShared(sref), block_refs.takenShared(dref) });
                            } else {
                                try block_refs.stageOps(t, &.{block_refs.takenShared(dref)});
                            }
                            try stageDestSizeAndTimes(t, dest, final_dest_size, clone_bytes);
                            try qres.stage(clone_bytes, 0, t);
                            t_owned = false;
                            try self.commit(c, t);
                            qres.finish();
                            pin_owned = false;
                        }
                    }
                    if (pinned_ok) {
                        self.data.invalidateMapCache(dest);
                        try self.noteSizeSet(dest, final_dest_size);
                        _ = self.pending.retire(dest);
                        self.recallIfWatched(dest);
                        fuse_copy_file_range_cow_blocks.inc();
                        try self.stripPrivsAfterFallocate(c, a.ino_out, dest);
                        return .{ .size = @intCast(want) };
                    }
                }
            }

            // Fast zero-DMA path B: block-aligned striped / kvmap / large sparse CoW range.
            const src_is_sparse_empty = src_rec == null and src_size > self.inline_max;
            if ((src_kind == .striped or src_is_sparse_empty) and a.off_in % bs == 0 and a.off_out % bs == 0) {
                const share_tail = (a.off_in + want == src_size) and (final_out_end >= dest_size);
                const cow_blocks: u32 = if (share_tail) @intCast((want + bs - 1) / bs) else @intCast(want / bs);
                const cow_bytes: u64 = if (share_tail) want else @as(u64, cow_blocks) * bs;
                const tail_bytes: u64 = want - cow_bytes;

                if (cow_blocks > 0) {
                    // Prepare dest if not wholly replaced: promote non-striped dest
                    // to striped and enforce the extension law for holes before off_out.
                    const drec = try self.readLayout(dest);
                    defer self.freeLayout(drec);
                    var dest_kind = kindOf(drec);
                    if (!replace_whole_dest and dest_kind != .striped) {
                        var promo_qres = try self.reserveQuota(.{ .uid = dv.uid, .gid = dv.gid, .projid = dv.projid }, c.uid, (if (dest_size > 0) self.block_size else 0) -| dv.alloc_bytes, 0);
                        defer promo_qres.release();
                        var lock: ?Data.LayoutGuard = self.data.lockLayout(self.io, dest);
                        defer self.dropLayoutLock(&lock);
                        const d_we: u64 = if (self.foreignSlot(globalOf(dest))) self.data.foreignWriteEpoch(dest) else 0;
                        const drec_locked = try self.readLayout(dest);
                        defer self.freeLayout(drec_locked);
                        if (kindOf(drec_locked) != .striped) {
                            _ = try self.promoteToStriped(c, dest, drec_locked, dest_size, &promo_qres, d_we);
                        }
                        dest_kind = .striped;
                    }
                    if (a.off_out > dest_size and dest_kind == .striped) {
                        self.data.zeroExtension(self.io, dest, dest_size, a.off_out) catch |e| return writeError(e);
                        self.data.flushCustody(self.io, dest);
                    }

                    const src_first: u32 = @intCast(a.off_in / bs);
                    const dst_first: u32 = @intCast(a.off_out / bs);
                    const cow_dest_size = @max(dest_size, a.off_out + cow_bytes);
                    const res = try self.cowShareStripedRange(c, a.ino_in, src, a.ino_out, dest, src_first, dst_first, cow_blocks, cow_dest_size, dest_size);
                    fuse_copy_file_range_cow_blocks.add(res.blocks_shared);

                    if (res.fallback_from_block) |fb| {
                        // Resume with byte-copy from the block whose pin declined.
                        const done_bytes: u64 = @as(u64, fb) * bs;
                        const rest = try self.copyRangeBytes(c, a.ino_in, src, a.off_in + done_bytes, a.ino_out, a.off_out + done_bytes, want - done_bytes);
                        try self.stripPrivsAfterFallocate(c, a.ino_out, dest);
                        return .{ .size = @intCast(done_bytes + rest) };
                    }
                    if (tail_bytes > 0) {
                        const copied_tail = try self.copyRangeBytes(c, a.ino_in, src, a.off_in + cow_bytes, a.ino_out, a.off_out + cow_bytes, tail_bytes);
                        try self.stripPrivsAfterFallocate(c, a.ino_out, dest);
                        return .{ .size = @intCast(cow_bytes + copied_tail) };
                    }
                    try self.stripPrivsAfterFallocate(c, a.ino_out, dest);
                    return .{ .size = @intCast(want) };
                }
            }

            // Fallback: inline, unaligned, sub-block, or non-CoW copy.
            const copied = try self.copyRangeBytes(c, a.ino_in, src, a.off_in, a.ino_out, a.off_out, want);
            try self.stripPrivsAfterFallocate(c, a.ino_out, dest);
            return .{ .size = @intCast(copied) };
        }

        /// Copy `len` bytes from `src` at `off_in` to `dest` at `off_out` via
        /// the filesystem's read and write paths (used for inline files,
        /// unaligned/sub-block ranges, foreign slots, and pin fallbacks).
        fn copyRangeBytes(self: *Self, c: *Ctx, _: u64, src: u64, off_in: u64, dest_global: u64, off_out: u64, len: u64) Error!u64 {
            if (len == 0) return 0;
            const buf_len: usize = @intCast(@min(len, @as(u64, 1 << 20)));
            const buf = try self.gpa.alloc(u8, buf_len);
            defer self.gpa.free(buf);
            var done: u64 = 0;
            while (done < len) {
                const want: usize = @intCast(@min(len - done, buf_len));
                const got = try self.readRangeInto(src, off_in + done, buf[0..want]);
                if (got == 0) break;
                const wr = try self.writeArm(c, .{
                    .ino = dest_global,
                    .fh = 0,
                    .offset = off_out + done,
                    .data = buf[0..got],
                    .class = .entire_op,
                    .write_flags = 0,
                    .flags = 0,
                });
                if (wr.size == 0) break;
                done += wr.size;
            }
            fuse_copy_file_range_copy_bytes.add(done);
            return done;
        }

        /// Read up to `out.len` bytes from `src` at `offset` directly into `out`
        /// without touching `c.window`.
        fn readRangeInto(self: *Self, src: u64, offset: u64, out: []u8) Error!usize {
            const v = try self.readHeld(src);
            const size = self.claimedSize(src, v);
            if (offset >= size) return 0;
            const n: usize = @intCast(@min(@as(u64, out.len), size - offset));
            if (n == 0) return 0;
            const kind_view = if (self.data.hasVolumes()) (self.data.cachedLayoutKind(src) orelse try self.layoutKindView(src)) else null;
            const rec = if (kind_view != null and kind_view.? != .inline_) null else try self.readLayout(src);
            defer self.freeLayout(rec);
            const kind: layout.Kind = kind_view orelse kindOf(rec);
            switch (kind) {
                .inline_ => {
                    @memset(out[0..n], 0);
                    if (rec) |r| if (offset < r.layout.data.len) {
                        const avail = r.layout.data[@intCast(offset)..];
                        const take = @min(n, avail.len);
                        @memcpy(out[0..take], avail[0..take]);
                    };
                    return n;
                },
                .staged, .packed_, .striped => {
                    return self.data.read(self.io, src, offset, out[0..n], false, false, null) catch |e| return self.heldErr(src, e, &fuse_estale_data_gone);
                },
            }
        }

        // ---- helpers ----

        fn now() u64 {
            return @bitCast(clock.realtimeCoarseNs());
        }

        fn storeErr(e: Store.StoreError) Error {
            return Store.coreError(e);
        }

        /// A key ino → its global (`route_table.globalOfEffective`).
        pub fn globalOf(local: u64) u64 {
            return route_table.globalOfEffective(local);
        }

        /// A kernel nodeid → the KEY ino its records live under (charter
        /// §5.4; `route_table.effectiveIno`: slot 0 the native keyspace,
        /// every other slot its guest keyspace — a pure law, so the key
        /// stays valid across a slot flip; the store resolves the member).
        /// A nodeid outside the mint's space (garbage, another set's ino)
        /// is ENOENT — never an alias of a real record.
        pub fn localOf(global: u64) Error!u64 {
            if (!route_table.isRoutable(global)) return error.FileNotFound;
            return route_table.effectiveIno(global);
        }

        fn checkName(name: []const u8) Error!void {
            if (name.len == 0) return error.InvalidArgument;
            if (name.len > NAME_MAX) return error.NameTooLong;
        }

        /// The reserved-xattr screen is an ALLOWLIST (`stats_cli.md` §1.7):
        /// `user.*` minus the `user.squeezefs.` family, `security.*` and
        /// `trusted.*` pass; everything else — the layout record, the
        /// symlink target, `job:*`, "and anything added
        /// later" — is never listed, read, set or removed through FUSE. WHY
        /// an allowlist: a denylist left `system.symlink` (the VFS performs
        /// NO permission check for `system.*`), the layout (a decodable
        /// foreign value redirects reads to another file's blocks) and the
        /// claim writable from an unprivileged shell.
        pub fn xattrNameAllowed(name: []const u8) bool {
            // `user.squeezefs.gather` is the ONE user-settable name of the
            // reserved family (charter §5.5 "`setfattr -n
            // user.squeezefs.gather -v 1 <dir>`"), admitted BY NAME.
            if (std.mem.eql(u8, name, sym_acquire.GATHER_XATTR)) return true;
            if (std.mem.startsWith(u8, name, "user.")) return !std.mem.startsWith(u8, name, "user.squeezefs.");
            return std.mem.startsWith(u8, name, "security.") or std.mem.startsWith(u8, name, "trusted.");
        }

        /// The directory's `user.squeezefs.gather` opt-in: its children
        /// mint into the directory's slot (read-mostly directories).
        fn gatherOptIn(self: *Self, parent: u64) Error!bool {
            const v = (try self.xattrValue(parent, sym_acquire.GATHER_XATTR)) orelse return false;
            defer self.gpa.free(v);
            return sym_acquire.gatherOptIn(v);
        }

        fn isReservedXattr(name: []const u8) bool {
            return !xattrNameAllowed(name);
        }

        /// POSIX ACL names are not supported (EOPNOTSUPP, like a filesystem
        /// mounted without `acl`); a reserved name is a counted refusal.
        fn screenXattr(name: []const u8, comptime refusal: Error) Error!void {
            if (std.mem.startsWith(u8, name, "system.posix_acl_")) return error.NotSupported;
            if (isReservedXattr(name)) {
                fuse_reserved_xattr_refusals.inc();
                return refusal;
            }
        }

        /// The inode as stored, FOLDED through the pending refinements;
        /// null when absent.
        pub fn readInodeOpt(self: *Self, ino: u64) Error!?InodeValue {
            if (try self.tokenServe(ino, .{})) |served| {
                // A foreign object: the holder's folded record (its pending
                // times are the holder's business) under THIS mount's
                // parked access stamp, if a read here left one the drain
                // has not shipped yet (the only refinement a foreign ino
                // ever parks).
                defer served.release(self.io);
                const e = served.entry orelse return null;
                var v = e.attrs;
                v.atime = e.atime();
                self.pending.fold(ino, &v);
                return v;
            }
            // Decoded off the borrowed value: no copy per inode read.
            const Decode = struct {
                fn of(_: void, bytes: []const u8) ?InodeValue {
                    return InodeValue.decode(bytes) catch null;
                }
            };
            const got = (self.store.lookupView(self.gpa, key.TREE_INODES, &key.inodeKey(ino), ?InodeValue, {}, Decode.of) catch |e| return storeErr(e)) orelse return null;
            var v = got orelse return error.InputOutput;
            self.pending.fold(ino, &v);
            return v;
        }

        fn readInode(self: *Self, ino: u64) Error!InodeValue {
            return (try self.readInodeOpt(ino)) orelse error.FileNotFound;
        }

        fn readDir(self: *Self, ino: u64) Error!InodeValue {
            const v = try self.readInode(ino);
            if (!economy.isDirMode(v.mode)) return error.NotDir;
            return v;
        }

        /// THE ACCESS TIME (charter §4 "Access time"; `fuse/atime.zig`): a
        /// read-class op judges the mount's live law over the record it
        /// already holds — one byte load and three compares when nothing
        /// is due, the relatime common case — and a due stamp PARKS `now`
        /// as the ino's pending refinement: fold-visible to the GETATTR the
        /// kernel's `fuse_invalidate_atime` makes the next `stat` ask,
        /// journaled by the times drain as a Δatime (the §5.2 ack posture:
        /// RAM at once, durable at the next cadence; never a barrier, never
        /// an entry per read, never a ctime). A foreign-slot inode's stamp
        /// parks the same way and the drain ships it to the holder. Strict
        /// mode (no cadence) journals it at fsync, fsyncdir and the
        /// dismount. The record in hand leaves carrying the stamp. Never
        /// an error: an allocation refusal loses a lazy stamp, counted.
        /// True = a stamp parked.
        fn touchAtime(self: *Self, local: u64, v: *InodeValue) bool {
            const law = self.atime_law.current();
            if (law.read_only or law.posture == .noatime or (law.nodiratime and economy.isDirMode(v.mode))) return false;
            const stamp = now();
            if (!atime.needsUpdate(law, economy.isDirMode(v.mode), .{ .atime = v.atime, .mtime = v.mtime, .ctime = v.ctime }, stamp)) return false;
            switch (self.pending.parkAtime(local, stamp) catch {
                fuse_atime_touches_dropped.inc();
                return false;
            }) {
                .parked => {},
                .parked_wake_drain => self.times_drain_wake.notifyOne(self.io),
            }
            v.atime = stamp;
            fuse_atime_touches.inc();
            return true;
        }

        /// `file_accessed`: a read through a description (READ, READDIR,
        /// READDIRPLUS) judges its open flags first — `O_NOATIME` never
        /// moves atime, whatever the mount's law (`atime.fileAccessed`).
        fn fileAccessed(self: *Self, local: u64, v: *InodeValue, open_flags: u32) bool {
            if (!atime.fileAccessed(open_flags)) return false;
            return self.touchAtime(local, v);
        }

        /// A READ served off the interception host's ring fast path
        /// (`ipc/host/service.zig` `serveRead`: the arena copy, no handler,
        /// no record) under the mount's atime posture — on the service
        /// thread, so NO record read and no wait: under strictatime the
        /// stamp parks judged; under relatime it parks as a CANDIDATE the
        /// fold and the drain judge against the record by the relatime
        /// rule (`economy.AtimeRule`); a standing stamp takes no second one
        /// (a hot file: one park per drain tick), a busy stripe parks
        /// nothing (never a spin on those threads). The ring binds regular
        /// files alone, so nodiratime never applies here. A description
        /// opened `O_NOATIME` parks nothing. True = a stamp or a candidate
        /// parked (the host announces it to the kernel, decision 0003 §CE).
        pub fn note_read(self: *Self, _: *Ctx, a: filesystem.NoteReadArgs) bool {
            if (!atime.fileAccessed(a.flags)) return false;
            const law = self.atime_law.current();
            if (law.read_only or law.posture == .noatime) return false;
            const local = localOf(a.ino) catch return false;
            if (self.pending.hasAtimeHint(local)) return false;
            const rule: economy.AtimeRule = if (law.posture == .strictatime) .judged else .relatime;
            const parked = self.pending.parkAtimeIfAbsent(local, now(), rule) catch {
                fuse_atime_touches_dropped.inc();
                return false;
            } orelse return false;
            if (parked == .parked_wake_drain) self.times_drain_wake.notifyOne(self.io);
            fuse_atime_touches.inc();
            return true;
        }

        // ---- inode flags: the law's checks (`inode_flags.zig`) ----

        const AttrHead = struct { flags: u32 = 0, projid: u32 = 0 };

        /// The record of `global` read for a flag or project check alone: the
        /// holder's folded record for a foreign object (its token: RAM while
        /// cached), else this slot's record off the store with no copy and no
        /// fold (flags/projid ride no parked refinement). Null = no record.
        fn attrHeadOf(self: *Self, global: u64) Error!?AttrHead {
            const local = try localOf(global);
            if (try self.tokenServe(local, .{})) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return null;
                return .{ .flags = e.attrs.flags, .projid = e.attrs.projid };
            }
            const Head = struct {
                fn of(_: void, bytes: []const u8) ?AttrHead {
                    const v = InodeValue.decode(bytes) catch return null;
                    return .{ .flags = v.flags, .projid = v.projid };
                }
            };
            const f = (self.store.lookupView(self.gpa, key.TREE_INODES, &key.inodeKey(local), ?AttrHead, {}, Head.of) catch |e| return storeErr(e)) orelse return null;
            return f orelse error.InputOutput;
        }

        /// `attrHeadOf` as a record carrying the flags and projid alone (the
        /// law's predicates read `InodeValue`); an absent record carries zeros.
        fn flagsRecordOf(self: *Self, global: u64) Error!InodeValue {
            const h = (try self.attrHeadOf(global)) orelse AttrHead{};
            return .{ .flags = h.flags, .projid = h.projid };
        }

        /// Logical parent's flags+projid: `key_pv` when non-striped (zero extra
        /// lookup), else the logical directory's own record.
        fn logicalParentOf(self: *Self, key_parent: u64, logical_parent: u64, key_pv: InodeValue) Error!InodeValue {
            if (key_parent == logical_parent) return key_pv;
            return self.flagsRecordOf(logical_parent);
        }

        const ProjectInit = struct { projid: u32 = 0, projinherit: bool = false };

        /// Linux ext4/XFS project inheritance on create: when the logical
        /// parent carries `INODE_FLAG_PROJINHERIT`, every child inherits its
        /// `projid` and directory children also inherit `INODE_FLAG_PROJINHERIT`.
        fn inheritedProject(parent: InodeValue, is_dir: bool) ProjectInit {
            if (!parent.isProjInherit()) return .{};
            return .{ .projid = parent.projid, .projinherit = is_dir };
        }

        /// Cross-project `rename`/`link` into a `PROJINHERIT` directory refuses
        /// `EXDEV` (even for root — project-tree invariant).
        fn refuseProjectCross(dest_dir: InodeValue, child: InodeValue) Error!void {
            if (dest_dir.isProjInherit() and child.projid != dest_dir.projid) return error.CrossDeviceLink;
        }

        fn flagRefusal() Error {
            fuse_inode_flag_refusals.inc();
            return error.PermissionDenied;
        }

        /// EPERM when `v` is immutable or append-only: the victim of an
        /// unlink/rmdir/rename (`may_delete`), the source of a link
        /// (`vfs_link`), the subject of a setxattr/removexattr
        /// (`may_write_xattr`).
        fn refuseRestricted(v: InodeValue) Error!void {
            if (v.isRestricted()) return flagRefusal();
        }

        /// EPERM when a child may not be made in directory `dir` (`may_create`).
        fn refuseCreateIn(dir: InodeValue) Error!void {
            if (inode_flags.createInRefused(dir)) return flagRefusal();
        }

        /// EPERM when a child may not be removed from directory `dir`
        /// (`may_delete`'s directory half).
        fn refuseRemoveFrom(dir: InodeValue) Error!void {
            if (inode_flags.removeFromRefused(dir)) return flagRefusal();
        }

        /// The directory law for the LOGICAL parent when it is not the key
        /// parent (a striped directory's stripe carries no flags of its
        /// own: the directory the caller named rules).
        fn refuseLogicalParent(self: *Self, key_parent: u64, logical_parent: u64, comptime removing: bool) Error!void {
            if (key_parent == logical_parent) return;
            const dv = try self.flagsRecordOf(logical_parent);
            if (removing) try refuseRemoveFrom(dv) else try refuseCreateIn(dv);
        }

        /// A RENAME's law (`may_delete` on the source name and a replaced
        /// destination, `may_create` on a fresh destination name,
        /// `vfs_rename`'s victims): the source directory gives an entry up;
        /// the moved inode and a replaced destination are victims; the
        /// destination directory takes an entry (fresh) or gives one up
        /// (replaced); an exchange is two removals and two insertions.
        fn refuseRename(self: *Self, a: filesystem.RenameArgs, logical: LogicalParents, old_pv: InodeValue, new_pv: InodeValue, src: InodeValue, dest: ?InodeValue, exchange: bool) Error!void {
            try refuseRemoveFrom(old_pv);
            const old_log = try self.logicalParentOf(a.parent, logical.old, old_pv);
            if (a.parent != logical.old) try refuseRemoveFrom(old_log);
            try refuseRestricted(src);
            const new_log = if (logical.old == logical.new) old_log else try self.logicalParentOf(a.newparent, logical.new, new_pv);
            if (dest) |d| {
                try refuseRestricted(d);
                try refuseRemoveFrom(new_pv);
                if (a.newparent != logical.new) try refuseRemoveFrom(new_log);
            } else {
                try refuseCreateIn(new_pv);
                if (a.newparent != logical.new) try refuseCreateIn(new_log);
            }
            // The exchanged destination lands under the source's directory.
            if (exchange) try refuseCreateIn(old_pv);
            // Cross-project EXDEV into a PROJINHERIT directory (both directions on exchange).
            try refuseProjectCross(new_log, src);
            if (exchange) if (dest) |d| try refuseProjectCross(old_log, d);
        }

        /// A SETATTR's law over the record (`inode_flags.setattrRefused`).
        fn refuseSetattr(v: InodeValue, attr: filesystem.SetAttr) Error!void {
            if (!v.isRestricted()) return;
            if (inode_flags.setattrRefused(v, attr.mode != null or attr.uid != null or attr.gid != null, attr.size != null, attr.times_set)) return flagRefusal();
        }

        /// A WRITE's law over the record an arm read before its bytes
        /// land: an immutable file refuses; an append-only one admits an
        /// `O_APPEND` write at its claimed EOF alone. The two arms that
        /// read no record — the Shared class and the staged fast path —
        /// are never reached by a restricted inode: the data plane's
        /// admission probe and staged-point cache read the flags off its
        /// view (`plane.sharedProbe`, `plane.stagedPoint`).
        fn refuseWriteOn(self: *Self, v: InodeValue, local: u64, a: filesystem.WriteArgs) Error!void {
            if (!v.isRestricted()) return;
            if (inode_flags.writeRefused(v, a.flags, a.offset, self.claimedSize(local, v))) return flagRefusal();
        }

        /// A FALLOCATE's law (the handler's first line): immutable refuses,
        /// append-only admits space preallocation alone (`vfs_fallocate`).
        pub fn refuseFallocate(self: *Self, global: u64, mode: u32) Error!void {
            const v = try self.flagsRecordOf(global);
            if (v.isRestricted() and inode_flags.fallocateRefused(v, mode)) return flagRefusal();
        }

        fn attrOf(self: *Self, global: u64, v: InodeValue) abi.fuse_attr {
            var shown = v;
            if (localOf(global)) |local| shown.size = self.claimedSize(local, v) else |_| {}
            return codec.attrFromInode(global, shown, self.blksize);
        }

        /// The size the file's readers and growers see: the durable size
        /// folded with an extending write's parked claim (decision 0003
        /// §AL.5) — every attr reply, the read's EOF, a write's base.
        fn claimedSize(self: *Self, local: u64, v: InodeValue) u64 {
            return @max(v.size, self.pending.claimOf(local));
        }

        fn entryOf(self: *Self, global: u64, v: InodeValue) filesystem.Entry {
            return self.entryInstalled(global, v, .checked);
        }

        fn entryInstalled(self: *Self, global: u64, v: InodeValue, install: AttrInstall) filesystem.Entry {
            return .{ .nodeid = global, .generation = self.generationOf(global), .entry_ttl_ns = self.ttlsNow().entryTtlFor(economy.isDirMode(v.mode)), .attr_ttl_ns = self.attrTtlFor(v, install), .attr = self.attrOf(global, v) };
        }

        /// The generation every entry reply of `global` carries
        /// (`entry_generation`'s law): the set's, the root's 0.
        fn generationOf(self: *const Self, global: u64) u64 {
            return if (global == inos.ROOT_INO) 0 else self.entry_generation;
        }

        fn attrReply(self: *Self, global: u64, v: InodeValue, install: AttrInstall) filesystem.Attr {
            return .{ .attr_ttl_ns = self.attrTtlFor(v, install), .attr = self.attrOf(global, v) };
        }

        /// How the kernel installs a reply's attributes. `checked`: a
        /// LOOKUP, GETATTR or READDIRPLUS reply is dropped when an
        /// invalidation of the inode landed after the request began
        /// (`attr_version`), so the ring's invalidations cover it.
        /// `unchecked`: a SETATTR or LINK reply is installed whatever
        /// landed meanwhile (`fuse_do_setattr`, `create_new_entry`).
        const AttrInstall = enum { checked, unchecked };

        /// The attr TTL a record is served with: the mount's, except
        /// (1) a file carrying S_ISUID/S_ISGID — KILLPRIV_V2 is the daemon's
        /// (module doc), the WRITE reply carries no attrs and the kernel
        /// invalidates none on it, so a cached mode would outlive the clear
        /// (fstests generic/355: stat after a priv-killing write showed
        /// -rwSr-Sr--). 0 = every stat of such a file asks; they are rare.
        /// (2) On an interception mount (decision 0003 §CE) an `unchecked`
        /// reply of a regular file takes the charter's class (`ttls`): the
        /// ring's invalidations drive the kernel's view of a file its
        /// bindings change, and an unchecked reply formed before a bind
        /// may be installed after the binding's first invalidation landed.
        fn attrTtlFor(self: *const Self, v: InodeValue, install: AttrInstall) u64 {
            if (v.mode & S.IFMT != S.IFREG) return self.ttlsNow().attr_ns;
            if (v.mode & (S.ISUID | S.ISGID) != 0) return 0;
            const ns = self.ttlsNow().attr_ns;
            if (install == .unchecked and self.ring != null) return @min(ns, self.ttls.attr_ns);
            return ns;
        }

        /// A size-setting commit of `local` is about to land, under its
        /// exclusive guards: the data plane's size epoch (`DataPlane.
        /// noteSizeSet`) and the ring's announced high-water — a ring write
        /// that regrows the file past `size` is announced as the grow it is
        /// (decision 0003 §CE).
        fn noteSizeSet(self: *Self, local: u64, size: u64) Error!void {
            try self.data.noteSizeSet(local);
            if (self.ring) |r| r.sizeSet(globalOf(local), size);
        }

        /// The classes a reply takes now (the law's posture, else `ttls`).
        fn ttlsNow(self: *const Self) *const mount_options.Ttls {
            return if (self.ttl_law) |l| l.current() else &self.ttls;
        }

        /// The live chain of `(parent, hash54(name))`: keys into `buf`, the
        /// matching dentry (by FULL name) if any.
        fn scanChain(self: *Self, parent: u64, name: []const u8, buf: *ChainBuf, kvs: *std.ArrayList(tree.KeyValue)) Error!?Found {
            const r = tx.dentryChainRange(parent, key.dentryNameHash54(name, self.store.nameKey()));
            self.store.range(self.gpa, key.TREE_DENTRIES, &r.start, &r.end, 256, kvs) catch |e| return storeErr(e);
            var found: ?Found = null;
            buf.reset();
            for (kvs.items) |kv| {
                try buf.push(kv.key);
                const dv = record.DentryValue.decode(kv.value) catch return error.InputOutput;
                if (std.mem.eql(u8, dv.name, name)) {
                    var pos: economy.DentryPos = .{ .key = undefined, .child_ino = dv.child_ino, .file_type = dv.file_type };
                    @memcpy(&pos.key, kv.key[0..key.DENTRY_KEY_LEN]);
                    found = .{ .pos = pos, .local = try localOf(dv.child_ino), .global = dv.child_ino };
                }
            }
            return found;
        }

        pub fn findDentry(self: *Self, parent: u64, name: []const u8) Error!?Found {
            return self.findDentryMode(parent, name, null);
        }

        pub fn findDentryMode(self: *Self, parent: u64, name: []const u8, exact_used: ?*bool) Error!?Found {
            const hash54 = key.dentryNameHash54(name, self.store.nameKey());
            const parent_global = globalOf(parent);
            // Hot mutated foreign directory: issue one token-free `LookupExact`
            // directly at the holder instead of installing a directory token
            // that the next commit immediately recalls.
            if (self.xv) |p| if (!node_cache.try_only and self.isHotForeignDir(parent) and self.foreignSlot(parent_global)) {
                if (p.lookupExactForeign(parent_global, name)) |maybe| {
                    if (exact_used) |u| u.* = true;
                    const ef = maybe orelse return null;
                    const dpos: economy.DentryPos = .{
                        .key = key.dentryKey(parent, hash54, 0),
                        .child_ino = ef.child,
                        .file_type = ef.file_type,
                    };
                    return .{ .pos = dpos, .local = try localOf(ef.child), .global = ef.child };
                } else |e| switch (e) {
                    // Slot moved local here: fall through to local scan.
                    error.SlotMoved => {},
                    else => return xvErr(e),
                }
            };
            // A foreign directory: the token's resident WINDOW around the
            // name's cookies (its hash orders them); a window cut inside the
            // name's run is re-served from its end until the absence is
            // definitive — bounded by the set.
            var wants = read_divert.cache.Wants.forName(hash54);
            while (try self.tokenServe(parent, wants)) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return null;
                if (e.lookupNameByHash(hash54, name)) |rec| return try foundFromToken(parent, rec);
                if (e.coversName(hash54)) return null;
                wants.after = e.lastCookie();
            }
            var buf: ChainBuf = .{ .gpa = self.gpa };
            defer buf.deinit();
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            return self.scanChain(parent, name, &buf, &kvs);
        }

        /// A token's dentry record as a `Found`: the cookie IS the key's
        /// `(hash54, coll_seq)` suffix.
        fn foundFromToken(parent: u64, rec: read_divert.cache.DirRecord) Error!Found {
            const pos = key.decodeReaddirCookie(rec.cookie) catch return error.InputOutput;
            const entry = switch (pos) {
                .after_entry => |e| e,
                else => return error.InputOutput,
            };
            const dpos: economy.DentryPos = .{ .key = key.dentryKey(parent, entry.hash54, entry.coll_seq), .child_ino = rec.child_ino, .file_type = rec.file_type };
            return .{ .pos = dpos, .local = try localOf(rec.child_ino), .global = rec.child_ino };
        }

        /// Whether a directory holds any entry.
        fn dirHasEntries(self: *Self, dir: u64) Error!bool {
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            const start = key.dentryKey(dir, 0, 0);
            const end = key.dentryKey(dir, key.HASH54_MAX, std.math.maxInt(u8));
            self.store.range(self.gpa, key.TREE_DENTRIES, &start, &end, 1, &kvs) catch |e| return storeErr(e);
            return kvs.items.len != 0;
        }

        /// The xattr chain of `(ino, hash56(name))`: the matching record
        /// (by full name) and the chain's occupied `coll_seq`s.
        const XattrHit = struct { k: [key.XATTR_KEY_LEN]u8, value: []u8 };

        fn findXattr(self: *Self, ino: u64, name: []const u8, occupied: *[256]u8, occupied_len: *usize) Error!?XattrHit {
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            const h = key.xattrNameHash56(name, self.store.nameKey());
            const start = key.xattrKey(ino, h, 0);
            const end = key.xattrKey(ino, h, std.math.maxInt(u8));
            self.store.range(self.gpa, key.TREE_XATTRS, &start, &end, 256, &kvs) catch |e| return storeErr(e);
            occupied_len.* = 0;
            var hit: ?XattrHit = null;
            for (kvs.items) |kv| {
                occupied[occupied_len.*] = kv.key[kv.key.len - 1];
                occupied_len.* += 1;
                const xv = record.XattrValue.decode(kv.value) catch return error.InputOutput;
                if (hit == null and std.mem.eql(u8, xv.name, name)) {
                    var k: [key.XATTR_KEY_LEN]u8 = undefined;
                    @memcpy(&k, kv.key[0..key.XATTR_KEY_LEN]);
                    hit = .{ .k = k, .value = try self.gpa.dupe(u8, xv.value) };
                }
            }
            return hit;
        }

        /// The xattr value by name (owned), null when absent.
        fn xattrValue(self: *Self, ino: u64, name: []const u8) Error!?[]u8 {
            if (try self.tokenServe(ino, .{})) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return null;
                const v = e.xattr(name) orelse return null;
                return try self.gpa.dupe(u8, v);
            }
            var occ: [256]u8 = undefined;
            var n: usize = 0;
            const hit = (try self.findXattr(ino, name, &occ, &n)) orelse return null;
            return hit.value;
        }

        /// The key a NEW xattr `name` occupies, or the existing record's.
        fn xattrKeyFor(self: *Self, ino: u64, name: []const u8) Error!struct { k: [key.XATTR_KEY_LEN]u8, existing: ?[]u8 } {
            var occ: [256]u8 = undefined;
            var n: usize = 0;
            if (try self.findXattr(ino, name, &occ, &n)) |hit| return .{ .k = hit.k, .existing = hit.value };
            const coll = key.firstFreeCollSeq(occ[0..n]) orelse return error.NoSpaceLeft;
            return .{ .k = key.xattrKey(ino, key.xattrNameHash56(name, self.store.nameKey()), coll), .existing = null };
        }

        fn stageXattrPut(self: *Self, t: *tx.KvTx, k: *const [key.XATTR_KEY_LEN]u8, name: []const u8, value: []const u8) Error!void {
            const buf = try self.gpa.alloc(u8, 1 + name.len + value.len);
            defer self.gpa.free(buf);
            const enc = (record.XattrValue{ .name = name, .value = value }).encodeInto(buf) catch return error.NameTooLong;
            try t.stagePut(key.TREE_XATTRS, k, enc);
        }

        /// The op's canonical 4a set (charter §2 lock order: one multi-key
        /// acquisition per op, taken holding no other 4a guard; the commit
        /// door comes after it, at the commit).
        fn lockPlan(self: *Self, plan: *const economy.GuardPlan) Error!*HeldGuards {
            const held = try self.gpa.create(HeldGuards);
            errdefer self.gpa.destroy(held);
            held.* = .{ .gpa = self.gpa, .io = self.io, .set = undefined };
            held.set = self.locks.lockManyUncancelable(self.io, plan.inodes(), plan.dentries()) catch return error.InvalidArgument;
            return held;
        }

        /// `lockPlan`'s NON-PARKING form: null — nothing held — at the first
        /// contended guard. A caller that must not wait (the slot handover's
        /// step-0 drain, on the cadence's one pass) takes it: a committer
        /// parked on the ring's admission holds its plan's guards for as
        /// long as it parks, and under a registration hold that is for as
        /// long as the hold stands (F14, 2026-12-06: the cadence pass
        /// parked in `acquireGuardUncancelable` behind the tick's drain).
        fn tryLockPlan(self: *Self, plan: *const economy.GuardPlan) Error!?*HeldGuards {
            const set = (self.locks.tryLockMany(self.io, plan.inodes(), plan.dentries()) catch return error.InvalidArgument) orelse return null;
            const held = try self.gpa.create(HeldGuards);
            held.* = .{ .gpa = self.gpa, .io = self.io, .set = set };
            return held;
        }

        /// A transaction carrying `held`: from here the guards drop with the
        /// tx (abandon or terminal outcome), never twice.
        fn beginWith(self: *Self, held: *HeldGuards, site: tx.Site) Error!*tx.KvTx {
            const t = self.store.begin(site) catch |e| {
                HeldGuards.releaseFn(held);
                return e;
            };
            t.holdGuards(held.guardSet());
            return t;
        }

        /// The exclusive `I{ino}` guard + a transaction (the one-inode ops).
        fn beginExclusive(self: *Self, local: u64, site: tx.Site) Error!*tx.KvTx {
            var plan: economy.GuardPlan = .{};
            plan.inode_reqs[0] = .{ .ino = local, .mode = .exclusive };
            plan.inode_len = 1;
            const held = try self.lockPlan(&plan);
            return self.beginWith(held, site);
        }

        fn commit(self: *Self, c: *Ctx, t: *tx.KvTx) Error!void {
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            // The 4a set leaves this frame with the tx (the conveyor drops it
            // at the terminal outcome, on its thread).
            lock_order.handedOff(.object);
            // A request the kernel sent: its caches follow the reply
            // (decision 0003 §AB.2). The lifecycle's flag, never the move
            // gate's presence — a flat mount arms no gate, and its kernel
            // asked all the same.
            t.kernel_origin = t.kernel_origin or c.kernel;
            t.kernel_told = t.kernel_told or c.kernel_told;
            self.store.commit(t) catch |e| return storeErr(e);
        }

        fn parentMemoSeam(ctx: *anyopaque, dir: u64) ?u64 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.parentOf(dir);
        }

        fn rememberParent(self: *Self, dir: u64, parent: u64) void {
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            self.memo.parents.put(self.gpa, dir, parent) catch fuse_parent_memo_drops.inc();
        }

        fn parentOf(self: *Self, dir: u64) ?u64 {
            if (dir == inos.ROOT_INO) return inos.ROOT_INO;
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            return self.memo.parents.get(dir);
        }

        fn forgetParent(self: *Self, dir: u64) void {
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            _ = self.memo.parents.remove(dir);
            _ = self.memo.depths.remove(dir);
        }

        const DepthMemo = struct { depth: u8, placed: u32 };

        /// The `..` memo (module doc) and, beside it, a directory's depth
        /// byte (decision 0003 §BZ) with the count of directories this
        /// mount placed under it (the pick's ordinal, seeded from its
        /// `nlink − 2` at the first read after a mount): written at a
        /// mkdir and at a depth read, dropped with the parent memo; never
        /// written by a rename (the byte is the birth's). Both are
        /// `U64Map`s: a removal leaves no tombstone, so a mount's churn of
        /// fresh directories never lengthens a probe (decision 0003 §CU).
        /// A mkdir takes the lock four times (`parentOf`, `takeOrdinal`,
        /// `rememberParent`, `rememberDepth`), every waiter spinning on its
        /// word: the lock and each map's header sit on cache lines of their
        /// own (no `KvFs` field shares one) — a header beside the lock word
        /// missed at every access in the critical section, the waiters
        /// having pulled the line away (decision 0003 §DH.16).
        const Memo = struct {
            lock: jc.SpinLock align(std.atomic.cache_line) = .{},
            parents: u64_map.U64Map(u64) align(std.atomic.cache_line) = .empty,
            depths: u64_map.U64Map(DepthMemo) align(std.atomic.cache_line) = .empty,
        };

        /// The two memos' full scans (O(capacity): the tests' and the
        /// evidence rigs', never an op's).
        fn memoCensus(self: *Self) MemoCensus {
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            return .{ .parents = self.memo.parents.census(), .depths = self.memo.depths.census() };
        }

        /// The memos' gauges and the delete registry's level, published by
        /// the `.stats` lookup (the render reads them exact; never an op's
        /// work).
        fn publishMemoGauges(self: *Self) void {
            self.memo.lock.lock();
            const p = [3]u64{ self.memo.parents.count(), self.memo.parents.capacity(), self.memo.parents.displacement };
            const d = [3]u64{ self.memo.depths.count(), self.memo.depths.capacity(), self.memo.depths.displacement };
            self.memo.lock.unlock();
            fuse_delete_registry.set(self.deleted.count());
            fuse_parent_memo_entries.set(p[0]);
            fuse_parent_memo_slots.set(p[1]);
            fuse_parent_memo_displacement.set(p[2]);
            fuse_dir_depth_memo_entries.set(d[0]);
            fuse_dir_depth_memo_slots.set(d[1]);
            fuse_dir_depth_memo_displacement.set(d[2]);
        }

        /// A fresh directory: its byte, no child placed yet.
        fn rememberDepth(self: *Self, dir: u64, depth: u8) void {
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            self.memo.depths.put(self.gpa, dir, .{ .depth = depth, .placed = 0 }) catch fuse_parent_memo_drops.inc();
        }

        fn memoDepth(self: *Self, dir: u64) ?u8 {
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            return if (self.memo.depths.get(dir)) |m| m.depth else null;
        }

        /// The parent's byte and the ordinal of the directory about to be
        /// placed under it (the count stepped); null = not in the memo.
        fn takeOrdinal(self: *Self, dir: u64) ?DepthMemo {
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            const m = self.memo.depths.getPtr(dir) orelse return null;
            const out = m.*;
            m.placed +|= 1;
            return out;
        }

        /// The memo seeded from the record (`placed = nlink − 2`, the
        /// directories already under it), then `takeOrdinal`; a drop for
        /// memory answers this placement off the record alone.
        fn seedOrdinal(self: *Self, dir: u64, pv: InodeValue) DepthMemo {
            const seed: DepthMemo = .{ .depth = pv.dirDepth(), .placed = pv.nlink -| 2 };
            self.memo.lock.lock();
            defer self.memo.lock.unlock();
            const got = self.memo.depths.getOrPut(self.gpa, dir) catch {
                fuse_parent_memo_drops.inc();
                return seed;
            };
            if (!got.found_existing) got.value_ptr.* = seed;
            const out = got.value_ptr.*;
            got.value_ptr.placed +|= 1;
            return out;
        }

        fn regularOpenFlags(self: *const Self) u32 {
            // Under strictatime an open drops the kernel's cached pages
            // (no FOPEN_KEEP_CACHE): a read the kernel served from its page
            // cache reaches no daemon, and its own in-core stamp dies at
            // the next GETATTR — so every open-read cycle reads through the
            // daemon and is stamped, as ext4's strictatime stamps it
            // (charter §4 "Access time"; xfstests generic/003's third
            // access). relatime keeps the cache: its rule makes the first
            // read after a change a daemon read whenever the write left no
            // whole page behind.
            var f: u32 = if (self.atime_law.current().posture == .strictatime) 0 else abi.FOPEN_KEEP_CACHE;
            // FOPEN_NOFLUSH: fuse ≥ 7.35 — the control open arm's, and the
            // write-back timer's in either arm (close is no durability
            // point); a no-open CREATE's file under the close posture gets
            // no RELEASE once the connection latched, so its close's FLUSH
            // is the drain; a lock-serving mount releases a process's
            // locks there. FOPEN_PARALLEL_DIRECT_WRITES: ≥ 7.38.
            if (self.minor >= 35 and !self.serves_locks and (!self.no_open or self.writeback_timer)) f |= abi.FOPEN_NOFLUSH;
            if (self.minor >= 38) f |= abi.FOPEN_PARALLEL_DIRECT_WRITES;
            return f;
        }

        fn openFlagsFor(self: *Self, ino: u64, flags: u32) u32 {
            var f = self.regularOpenFlags();
            const write_intent = flags & @as(u32, @bitCast(linux.O{ .ACCMODE = .WRONLY })) != 0 or
                flags & @as(u32, @bitCast(linux.O{ .ACCMODE = .RDWR })) != 0;
            // Contended or multi-opener write-intent open on a foreign regular
            // file (e.g. multi-rank shared-file IOR-hard): pre-mark contended
            // and return `FOPEN_DIRECT_IO` (with `FOPEN_PARALLEL_DIRECT_WRITES`
            // and `FUSE_DIRECT_IO_ALLOW_MMAP`) so unaligned writes ship in ONE
            // `FUSE_WRITE` and bypass exclusive `inode->i_rwsem`. Solo
            // uncontended foreign opens keep buffered page-cache semantics.
            if (write_intent and self.foreignSlot(ino)) {
                const already_open = if (self.opens) |opens| opens.isOpen(ino) else false;
                const local_opt: ?u64 = localOf(ino) catch null;
                const contended = if (local_opt) |local| self.isContendedForeign(local) else false;
                if (already_open) {
                    if (local_opt) |local| self.markContendedForeign(local);
                }
                if (already_open or contended) {
                    f = (f & ~abi.FOPEN_KEEP_CACHE) | abi.FOPEN_DIRECT_IO;
                }
            }
            return f;
        }

        fn mintFh(self: *Self) u64 {
            return self.next_fh.v.fetchAdd(1, .monotonic);
        }

        // ---- the layout record ----

        /// The layout record of `ino` (owned; the layout borrows it), null
        /// when never written.
        pub fn readLayout(self: *Self, ino: u64) Error!?LayoutRec {
            if (try self.tokenServe(ino, .{})) |served| {
                // A foreign object: the holder's carried `layout` xattr (the
                // read divert's law — never this mount's projection, whose
                // stale or absent record would read as an inline file of
                // zeros). The record's collision seq is the holder's key;
                // a reader never re-keys a foreign layout. Gone at its
                // holder: the file's stale handle — never "never written",
                // whose inline zeros a deleted file's read would serve.
                defer served.release(self.io);
                const e = served.entry orelse return self.staleBy(ino, &fuse_estale_record_gone);
                const v = e.xattr(LAYOUT_XATTR) orelse return null;
                const value = try self.gpa.dupe(u8, v);
                errdefer self.gpa.free(value);
                const l = Layout.decode(value, self.geo) catch {
                    layout_record_corrupt.fire("a carried layout record failed the total codec");
                    return error.InputOutput;
                };
                return .{ .value = value, .coll_seq = 0, .layout = l };
            }
            var occ: [256]u8 = undefined;
            var n: usize = 0;
            const hit = (try self.findXattr(ino, LAYOUT_XATTR, &occ, &n)) orelse return null;
            errdefer self.gpa.free(hit.value);
            const l = Layout.decode(hit.value, self.geo) catch {
                layout_record_corrupt.fire("a stored layout record failed the total codec");
                return error.InputOutput;
            };
            return .{ .value = hit.value, .coll_seq = hit.k[hit.k.len - 1], .layout = l };
        }

        /// The stored layout's kind read off the borrowed record; null
        /// when only `readLayout` can tell (a token-served object, a chain
        /// whose slot 0 holds another name, no record, a corrupt one).
        fn layoutKindView(self: *Self, ino: u64) Error!?layout.Kind {
            if (try self.tokenServe(ino, .{})) |served| {
                served.release(self.io);
                return null;
            }
            const k = key.xattrKey(ino, key.xattrNameHash56(LAYOUT_XATTR, self.store.nameKey()), 0);
            return (self.store.lookupView(self.gpa, key.TREE_XATTRS, &k, ?layout.Kind, self.geo, viewKind) catch |e| return storeErr(e)) orelse null;
        }

        fn viewKind(geo: layout.Geometry, v: []const u8) ?layout.Kind {
            const xv = record.XattrValue.decode(v) catch return null;
            if (!std.mem.eql(u8, xv.name, LAYOUT_XATTR)) return null;
            return (layout.resolvePoint(xv.value, geo, null) catch return null).kind;
        }

        const WriteLayoutProbe = union(enum) {
            none,
            striped,
            rec: LayoutRec,
        };

        /// Single-descent layout probe for the write path: returns `.striped`
        /// with zero allocations when striped, `.none` with zero allocations
        /// when absent, or `.rec` (decoded once) when inline/staged/packed —
        /// replacing the prior double `TREE_XATTRS` walk (`layoutKindView` +
        /// `readLayout`'s `range` scan) on every non-striped write.
        fn lookupLayoutForWrite(self: *Self, ino: u64, cached_kind: ?layout.Kind) Error!WriteLayoutProbe {
            const skip_striped = self.data.hasVolumes();
            if (skip_striped and cached_kind == .striped) return .striped;
            if (try self.tokenServe(ino, .{})) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return self.staleBy(ino, &fuse_estale_record_gone);
                const v = e.xattr(LAYOUT_XATTR) orelse return .none;
                if (skip_striped) {
                    const pt = layout.resolvePoint(v, self.geo, null) catch {
                        layout_record_corrupt.fire("a carried layout record failed the total codec");
                        return error.InputOutput;
                    };
                    if (pt.kind == .striped) return .striped;
                }
                const value = try self.gpa.dupe(u8, v);
                errdefer self.gpa.free(value);
                const l = Layout.decode(value, self.geo) catch {
                    layout_record_corrupt.fire("a carried layout record failed the total codec");
                    return error.InputOutput;
                };
                return .{ .rec = .{ .value = value, .coll_seq = 0, .layout = l } };
            }
            if (@hasDecl(Store, "firstLiveView")) {
                const h = key.xattrNameHash56(LAYOUT_XATTR, self.store.nameKey());
                const start = key.xattrKey(ino, h, 0);
                const end = key.xattrKey(ino, h, std.math.maxInt(u8));
                const VisitOut = union(enum) { striped, rec: LayoutRec, collision, corrupt, oom };
                const VisitCtx = struct {
                    gpa: Allocator,
                    geo: layout.Geometry,
                    skip_striped: bool,
                    fn visit(vc: @This(), k: []const u8, v: []const u8) VisitOut {
                        const xv = record.XattrValue.decode(v) catch return .corrupt;
                        if (!std.mem.eql(u8, xv.name, LAYOUT_XATTR)) return .collision;
                        if (vc.skip_striped) {
                            const pt = layout.resolvePoint(xv.value, vc.geo, null) catch return .corrupt;
                            if (pt.kind == .striped) return .striped;
                        }
                        const dup = vc.gpa.dupe(u8, xv.value) catch return .oom;
                        const l = Layout.decode(dup, vc.geo) catch {
                            vc.gpa.free(dup);
                            return .corrupt;
                        };
                        return .{ .rec = .{ .value = dup, .coll_seq = k[k.len - 1], .layout = l } };
                    }
                };
                const hit = (self.store.firstLiveView(self.gpa, key.TREE_XATTRS, &start, &end, VisitOut, VisitCtx{ .gpa = self.gpa, .geo = self.geo, .skip_striped = skip_striped }, VisitCtx.visit) catch |e| return storeErr(e)) orelse return .none;
                switch (hit) {
                    .striped => return .striped,
                    .rec => |r| return .{ .rec = r },
                    .oom => return error.OutOfMemory,
                    .corrupt => {
                        layout_record_corrupt.fire("a stored layout record failed the total codec");
                        return error.InputOutput;
                    },
                    .collision => {
                        const r = (try self.readLayout(ino)) orelse return .none;
                        if (skip_striped and r.layout.kind == .striped) {
                            self.freeLayout(r);
                            return .striped;
                        }
                        return .{ .rec = r };
                    },
                }
            }
            const striped = skip_striped and ((cached_kind orelse try self.layoutKindView(ino)) orelse .inline_) == .striped;
            if (striped) return .striped;
            return if (try self.readLayout(ino)) |r| .{ .rec = r } else .none;
        }

        fn freeLayout(self: *Self, r: ?LayoutRec) void {
            if (r) |rec| self.gpa.free(rec.value);
        }

        fn kindOf(r: ?LayoutRec) layout.Kind {
            return if (r) |rec| rec.layout.kind else .inline_;
        }

        fn stagingKeyOf(ino: u64, l: Layout) staging.StagingKey {
            return staging.StagingKey.init(l.file_id, ino);
        }

        /// Stage `new` for `ino` (the record Put + the `+ref`/`−ref` diff
        /// in `t`); a refused shape is a caller bug (every layout built
        /// here is admissible) and answers EIO.
        fn publish(self: *Self, t: *tx.KvTx, ino: u64, prev: ?LayoutRec, new: Layout, proofs: []const layout.DmaProof) Error!void {
            layout.publishLayout(t, .{ .ino = ino, .name_key = self.store.nameKey(), .coll_seq = if (prev) |p| p.coll_seq else 0, .prev = if (prev) |p| p.layout else null, .layout = new, .proofs = proofs }, self.data.refsSeam(), self.geo) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InputOutput,
            };
        }

        /// `publish` without staging `DELTA_ALLOC_BYTES`: the caller folds the
        /// new `alloc_bytes` into its own `TREE_INODES` delta in the same `t`.
        fn publishNoAlloc(self: *Self, t: *tx.KvTx, ino: u64, prev: ?LayoutRec, new: Layout, proofs: []const layout.DmaProof) Error!void {
            layout.publishLayout(t, .{ .ino = ino, .name_key = self.store.nameKey(), .coll_seq = if (prev) |p| p.coll_seq else 0, .prev = if (prev) |p| p.layout else null, .layout = new, .proofs = proofs, .skip_alloc_delta = true }, self.data.refsSeam(), self.geo) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InputOutput,
            };
        }

        /// The resident payload of a non-striped layout as ONE image (the
        /// re-stage / promotion source): inline bytes, the ring entry, the
        /// packed tenant window. `out.len ≥ size` (and ≥ the tenant's
        /// grain window). Bytes past the image are zero.
        fn residentImage(self: *Self, ino: u64, r: ?LayoutRec, out: []u8) Error!usize {
            const rec = r orelse {
                @memset(out, 0);
                return 0;
            };
            switch (rec.layout.kind) {
                .inline_ => {
                    const n = @min(out.len, rec.layout.data.len);
                    @memcpy(out[0..n], rec.layout.data[0..n]);
                    if (n < out.len) @memset(out[n..], 0);
                    return n;
                },
                .staged => {
                    if (self.data.stagedLease(stagingKeyOf(ino, rec.layout))) |lease| {
                        defer lease.release();
                        const b = lease.bytes();
                        const n = @min(out.len, b.len);
                        @memcpy(out[0..n], b[0..n]);
                        if (n < out.len) @memset(out[n..], 0);
                        return n;
                    }
                    if (rec.layout.durableCopy()) |m| {
                        const got = (try self.data.readMappingImage(m, out)).len;
                        if (got < out.len) @memset(out[got..], 0);
                        return got;
                    }
                    @memset(out, 0);
                    return 0;
                },
                .packed_ => {
                    const m = rec.layout.durableCopy() orelse return error.InputOutput;
                    const got = (try self.data.readMappingImage(m, out)).len;
                    if (got < out.len) @memset(out[got..], 0);
                    return got;
                },
                .striped => return error.InvalidArgument,
            }
        }

        /// The displaced durable copy/tenant of a non-striped layout and
        /// its ring entry (what a successful publish away from it frees).
        fn noteDisplaced(ino: u64, r: ?LayoutRec, after: *AfterCommit) void {
            const rec = r orelse return;
            switch (rec.layout.kind) {
                .staged => {
                    after.staged = .{ .key = stagingKeyOf(ino, rec.layout), .generation = null };
                    if (rec.layout.durableCopy()) |m| after.push(0, m);
                },
                .packed_ => if (rec.layout.durableCopy()) |m| after.push(0, m),
                .inline_, .striped => {},
            }
        }

        /// After the transaction landed: the ring release, the frees, the
        /// tree-mapped sweep's drain.
        fn afterCommit(self: *Self, after: *AfterCommit) void {
            if (after.staged) |s| self.data.releaseStaged(s.key, s.generation);
            if (after.kvmap_sweep) |sw| {
                fuse_kvmap_sweeps_kicked.inc();
                self.data.drainKvmapSweep(sw.ino, sw.removed);
            }
            if (after.n == 0) return;
            var maps: [MAX_BINDINGS_PER_INO]Mapping = undefined;
            for (after.slice(), 0..) |e, i| maps[i] = e.mapping;
            self.data.freeBindings(self.io, maps[0..after.n]);
            after.freed = true;
        }

        /// The bindings `after` frees are releases: live owners from before
        /// the commit that releases them until after their frees (decision
        /// 0003 §AH.1) — between the two the allocator tracks blocks no
        /// record names, which an online census reads as leaked.
        fn holdAfter(self: *Self, after: *AfterCommit) void {
            assert(!after.held);
            self.data.holdReleases(after.slice());
            after.held = true;
        }

        /// The holds `holdAfter` took, after the frees — or on any path
        /// that leaves without them (a release that never freed is then a
        /// leak the census sees, never a shield).
        fn dropAfter(self: *Self, after: *AfterCommit) void {
            if (after.restore) |r| if (r.alloc) |a| self.gpa.free(a);
            after.restore = null;
            if (!after.held) return;
            if (after.freed and @hasDecl(Data, "dropFreedReleases")) {
                self.data.dropFreedReleases(after.slice());
            } else {
                self.data.dropReleases(after.slice());
            }
            after.held = false;
            after.freed = false;
        }

        /// A commit that did not land after a re-stage (`AfterCommit.restore`),
        /// under the caller's (3.7): the record the committed layout names
        /// gets its pre-op image back; a ring that cannot take it drops the
        /// key (the read's lost arm: EIO on a FAILED volume — never the new
        /// image's zeros).
        fn restoreStaged(self: *Self, after: *AfterCommit) void {
            const r = after.restore orelse return;
            fuse_restage_restores.inc();
            if (r.alloc) |a| {
                _ = self.data.stageImage(r.key, a[0..r.len], .none) catch self.data.releaseStaged(r.key, null);
            } else self.data.releaseStaged(r.key, null);
        }

        /// `min(i64::MAX, block × u32::MAX)`: the striped file ceiling
        /// (`fuse_write_u32_index_refused`'s doc).
        fn maxFileSize(self: *const Self) u64 {
            return @min(@as(u64, std.math.maxInt(i64)), self.block_size * @as(u64, std.math.maxInt(u32)));
        }

        /// KILLPRIV_V2 fold for a tx that is rewriting `v`: the mode strip
        /// and the caps drop, counted once when anything moved.
        fn killpriv(self: *Self, t: *tx.KvTx, ino: u64, v: *InodeValue) Error!void {
            const stripped = killSuidgidMode(v.mode);
            var moved = stripped != v.mode;
            v.mode = stripped;
            var occ: [256]u8 = undefined;
            var n: usize = 0;
            if (try self.findXattr(ino, CAPS_XATTR, &occ, &n)) |hit| {
                self.gpa.free(hit.value);
                try t.stageDelete(key.TREE_XATTRS, &hit.k);
                moved = true;
            }
            if (moved) fuse_killpriv_clears.inc();
        }

        /// The write-side custody of a regular file lands or drops before a
        /// layout is clipped (truncate, O_TRUNC).
        fn settleCustody(self: *Self, ino: u64, kind: layout.Kind) void {
            if (kind == .striped and self.data.hasVolumes()) self.data.flushCustody(self.io, ino);
        }

        /// A corpse's write-side custody at its destroy (the owner's ruling
        /// 2026-11-02, decision 0003 §DC): DISCARDED, never landed — its
        /// parked blocks and its write cache's resident with its claim; the
        /// overlay records and the epoch, whose bytes the device already
        /// holds, land so the plan names their blocks.
        fn discardCustody(self: *Self, ino: u64, rec: ?LayoutRec) void {
            if (!self.data.hasVolumes()) return;
            const kind = kindOf(rec);
            const staged: ?staging.StagingKey = if (kind == .staged) stagingKeyOf(ino, rec.?.layout) else null;
            self.data.discardAtDestroy(self.io, ino, kind == .striped, staged);
        }

        // ---- truncate ----

        /// Truncate `ino` to `size` inside `t`: the layout per kind (module
        /// doc); the inode `Put` the caller stages; `after` collects what
        /// the commit frees.
        fn stageTruncate(self: *Self, c: *Ctx, t: *tx.KvTx, ino: u64, stored: InodeValue, size: u64, after: *AfterCommit, alloc_out: *?u64) Error!void {
            _ = c;
            const old_size = stored.size;
            if (!self.data.hasVolumes() and size > self.inline_max) {
                fuse_write_no_data_volume_refused.inc();
                return error.FileTooBig;
            }
            if (size > self.maxFileSize()) {
                fuse_write_u32_index_refused.inc();
                return error.FileTooBig;
            }
            const rec = try self.readLayout(ino);
            defer self.freeLayout(rec);
            switch (kindOf(rec)) {
                .inline_ => {
                    const r = rec orelse return;
                    if (size >= r.layout.data.len) return;
                    const new_l = Layout.inlineData(size, r.layout.data[0..@intCast(size)]);
                    try self.publishNoAlloc(t, ino, rec, new_l, &.{});
                    alloc_out.* = layout.quotaBytes(new_l, self.block_size);
                },
                .staged => {
                    const r = rec.?;
                    if (size == 0) {
                        const new_l = Layout.inlineData(0, &.{});
                        try self.publishNoAlloc(t, ino, rec, new_l, &.{});
                        alloc_out.* = 0;
                        noteDisplaced(ino, rec, after);
                        return;
                    }
                    if (size >= old_size) return;
                    // Re-stage the clipped image under the same identity;
                    // the whole old image is the failed commit's restore.
                    const buf = try self.gpa.alloc(u8, @intCast(layout.ceilGrain(old_size)));
                    var buf_owned = true;
                    defer if (buf_owned) self.gpa.free(buf);
                    const got = try self.residentImage(ino, rec, buf);
                    const clipped = buf[0..@intCast(@min(size, got))];
                    const k = stagingKeyOf(ino, r.layout);
                    _ = try self.data.stageImage(k, clipped, .none);
                    after.restore = .{ .key = k, .alloc = buf, .len = got };
                    buf_owned = false;
                    const new_l = Layout.staged(size, r.layout.file_id, null);
                    try self.publishNoAlloc(t, ino, rec, new_l, &.{});
                    alloc_out.* = layout.quotaBytes(new_l, self.block_size);
                    if (r.layout.durableCopy()) |m| after.push(0, m);
                    fuse_truncate_restages.inc();
                },
                .packed_ => {
                    const r = rec.?;
                    const m = r.layout.durableCopy() orelse return error.InputOutput;
                    if (size == 0) {
                        const new_l = Layout.inlineData(0, &.{});
                        try self.publishNoAlloc(t, ino, rec, new_l, &.{});
                        alloc_out.* = 0;
                        after.push(0, m);
                        return;
                    }
                    if (size >= m.len) return;
                    if (self.data.isPassthrough()) {
                        // The passthrough shrink: a pure clip (same reference).
                        const new_l = Layout.packedTenant(size, r.layout.file_id, pack.clipTenant(m, @intCast(size)));
                        try self.publishNoAlloc(t, ino, rec, new_l, &.{});
                        alloc_out.* = layout.quotaBytes(new_l, self.block_size);
                        fuse_truncate_packed_clips.inc();
                        return;
                    }
                    // Transformed: a new image — re-staged, promoted later.
                    const buf = try self.gpa.alloc(u8, @intCast(layout.ceilGrain(m.len)));
                    defer self.gpa.free(buf);
                    const got = try self.residentImage(ino, rec, buf);
                    const k = stagingKeyOf(ino, r.layout);
                    _ = try self.data.stageImage(k, buf[0..@intCast(@min(size, got))], .none);
                    // A packed file held no record: a failed commit drops it.
                    after.restore = .{ .key = k, .alloc = null, .len = 0 };
                    const new_l = Layout.staged(size, r.layout.file_id, null);
                    try self.publishNoAlloc(t, ino, rec, new_l, &.{});
                    alloc_out.* = layout.quotaBytes(new_l, self.block_size);
                    after.push(0, m);
                    fuse_truncate_restages.inc();
                },
                .striped => {
                    const r = rec.?;
                    // A truncate AT or below the size clips every binding
                    // past the new EOF — a KEEP_SIZE reservation there
                    // included, at the same size too (ext4's law:
                    // `ext4_setattr` truncates at `ia_size <= oldsize`
                    // "to truncate possible preallocated blocks";
                    // generic/092). A grow keeps them.
                    if (size > old_size) return;
                    if (r.layout.isKvmap()) {
                        // SIZE-FLIP-FIRST (charter §5.6): one head Put
                        // {size, cursor}; the records past the cut are
                        // residue the sweep drains after this commit —
                        // never materialized here, whatever the size.
                        _ = try self.data.stageKvmapShrink(t, ino, r.layout, r.coll_seq, size);
                        after.kvmap_sweep = .{ .ino = ino, .removed = (old_size - size + self.block_size - 1) / self.block_size };
                        fuse_truncate_striped_clips.inc();
                        return;
                    }
                    // Blocks at or past the new end leave the map (their
                    // `−ref` rides this tx). The kept partial block's bytes
                    // past the new end are NOT written here: a mapped EOF
                    // block's tail is never the file's, and every grow
                    // lands [EOF, min(new end, block end)) as the write
                    // path's zeros first (`DataPlane.zeroExtension`,
                    // decision 0003 §AL.1) — so a shrink has no write that
                    // can fail (ENOSPC on a full set, EIO under a failing
                    // device) and nothing owed beyond the law every grow
                    // already pays. (Until 2026-10-22 the shrink wrote the
                    // tail's zeros itself after the commit and logged an
                    // error per refused write: generic/475 under dm-error,
                    // 1,549 lines for zeros the next grow wrote again.)
                    const bs = self.block_size;
                    const keep_blocks: u64 = (size + bs - 1) / bs;
                    var kept: std.ArrayList(layout.MapEntryWire) = .empty;
                    defer kept.deinit(self.gpa);
                    for (r.layout.entries) |e| {
                        if (e.block() < keep_blocks) {
                            try kept.append(self.gpa, e);
                        } else {
                            after.push(e.block(), Mapping.decode(e.mapping, self.geo.chunk) catch return error.InputOutput);
                        }
                    }
                    // The same size with nothing past EOF (nor a foreign
                    // merge's higher layout reach): the map stands.
                    if (size == old_size and r.layout.size <= size and kept.items.len == r.layout.entries.len) return;
                    const new_l = Layout.stripedInline(size, kept.items);
                    try self.publishNoAlloc(t, ino, rec, new_l, &.{});
                    alloc_out.* = layout.quotaBytes(new_l, self.block_size);
                    fuse_truncate_striped_clips.inc();
                },
            }
        }

        // ---- the ops ----

        pub fn init(self: *Self, _: *Ctx, a: filesystem.InitArgs) Error!void {
            self.minor = a.minor;
            self.killpriv_v2 = a.has(abi.FUSE_HANDLE_KILLPRIV_V2);
            self.no_open = a.no_open;
            self.writeback_timer = a.writeback_timer;
            self.serves_locks = a.serves_locks;
            // The directory-parent memo feeds the handover's subtree credit.
            if (@hasDecl(Store, "bindParentMemo")) self.store.bindParentMemo(.{ .ctx = self, .parentOf = parentMemoSeam });
            // The handover's step 0 drains the departing slot's parked stamps
            // and data custody; step 1c verifies cleanliness under `.releasing`;
            // departure seals any open packs and drops local RAM refcounts.
            if (@hasDecl(Store, "bindTimesDrain")) self.store.bindTimesDrain(.{ .ctx = self, .drainSlot = timesDrainSeam, .isSlotDataClean = slotDataCleanSeam, .onSlotDeparted = slotDepartedSeam, .onSlotArrived = slotArrivedSeam });
            if (@hasDecl(Data, "bindClaims")) self.data.bindClaims(.{ .ctx = self, .claimOf = claimSeam });
            fuse_killpriv_negotiated.set(@intFromBool(self.killpriv_v2));
            const syncfs_armed = a.has(abi.FUSE_HAS_SYNCFS);
            fuse_syncfs_armed.set(@intFromBool(syncfs_armed));
            log.info("kv_fs: FUSE 7.{d}; KILLPRIV_V2 {s}; SYNCFS {s}; inline_max {d} B; block {d} B; data volumes {s}; staging {s}", .{ self.minor, if (self.killpriv_v2) "negotiated" else "absent", if (syncfs_armed) "negotiated (sync -f drains the write custody)" else "NOT negotiated (FUSE_HAS_SYNCFS not offered, or declined without a request timeout — decision 0003 §Z: syncfs(2)/sync never reach the daemon; fsync/fdatasync/fsyncdir are the durability points)", self.inline_max, self.block_size, if (self.data.hasVolumes()) "yes" else "NONE (inline only)", if (self.data.stagingOn()) "on" else "off" });
        }

        pub fn destroy(self: *Self, c: *Ctx, _: filesystem.DestroyArgs) void {
            // The dismount sweep: every gathered corpse destroyed, every
            // write custody landed, then every parked stamp journaled (the
            // dismount's durability point).
            self.reclaimDrain(c) catch |e| log.err("kv_fs: dismount reclaim drain failed: {t}", .{e});
            self.landCustody();
            _ = self.drainPendingTimes(c) catch |e| log.err("kv_fs: dismount times drain failed: {t} ({d} refinement(s) stay parked)", .{ e, self.pending.len() });
            self.data_live = false;
        }

        pub fn lookup(self: *Self, c: *Ctx, a: filesystem.LookupArgs) Error!filesystem.Entry {
            try checkName(a.name);
            if (a.parent == inos.ROOT_INO) if (virtual_inodes.classOfName(a.name)) |class| {
                if (self.virtual != null) return self.lookupVirtual(c, class);
            };
            if (std.mem.eql(u8, a.name, ".")) return self.lookupSelf(c, a.parent);
            if (std.mem.eql(u8, a.name, "..")) return self.lookupParent(c, a.parent);
            c.stage(.meta_backend_start);
            var exact_used = false;
            const found = (try self.findChildMode(a.parent, a.name, &exact_used)) orelse {
                c.stage(.meta_backend_done);
                if (exact_used) return error.FileNotFound;
                const t = self.ttlsNow();
                if (!t.negativeEnabled()) return error.FileNotFound;
                return filesystem.Entry.negative(t.negative_ns);
            };
            var v = (try self.readInodeOpt(found.local)) orelse {
                dentry_without_inode.fire("lookup found a dentry whose inode record is absent");
                return error.InputOutput;
            };
            if (economy.isDirMode(v.mode)) v = try self.foldIfStriped(found.global, v);
            c.stage(.meta_backend_done);
            if (economy.isDirMode(v.mode)) self.rememberParent(found.global, a.parent);
            var entry = self.entryOf(found.global, v);
            // Answered via token-free `LookupExact`: never let the kernel cache
            // the dentry past this lookup since no directory token watches it.
            if (exact_used) entry.entry_ttl_ns = 0;
            return entry;
        }

        /// `LOOKUP(nodeid, ".")` — the kernel's handle decode
        /// (`fuse_get_dentry`, charter §4 `FUSE_EXPORT_SUPPORT`): the inode
        /// by nodeid alone, of ANY kind (a file's handle is decoded the same
        /// way; the connected `.` never reaches the daemon — the VFS answers
        /// it from its dcache). A corpse at nlink 0 (unlinked, its destroy
        /// pending) answers ENOENT — the kernel's ESTALE: a handle dies with
        /// its last name, never reopens a file nobody can name. A striped
        /// directory answers its fold. A virtual generation ino answers its
        /// frozen attrs (retired ⇒ ESTALE, as its GETATTR).
        fn lookupSelf(self: *Self, c: *Ctx, ino: u64) Error!filesystem.Entry {
            if (virtual_inodes.isVirtualIno(ino)) {
                const size = self.virtuals.size(ino) orelse return error.StaleHandle;
                return .{ .nodeid = ino, .generation = self.generationOf(ino), .entry_ttl_ns = 0, .attr_ttl_ns = 0, .attr = self.virtualAttr(ino, size) };
            }
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            var v = try self.readInode(try localOf(ino));
            if (v.nlink == 0) return error.FileNotFound;
            if (economy.isDirMode(v.mode)) v = try self.foldIfStriped(ino, v);
            return self.entryOf(ino, v);
        }

        /// `LOOKUP(dir, "..")` — the kernel's reconnect of an evicted
        /// directory (`fuse_get_parent`, walked up to the root by
        /// `reconnect_path`): the root's `..` is itself; any other
        /// directory's is its DURABLE parent record (`economy.PARENT_XATTR`,
        /// the logical parent: a striped directory, never its stripe —
        /// `..` of a child named in a stripe is the hot directory), read
        /// through the token divert for a foreign directory; the RAM memo
        /// is consulted only for a directory created before the record
        /// existed (an older volume: unknown until its next rename). A
        /// non-directory has no `..` (ENOTDIR: the kernel asks it of
        /// directories alone); a corpse (rmdir'd, its destroy pending) and
        /// a parent that is gone answer ENOENT — the kernel's ESTALE.
        fn lookupParent(self: *Self, c: *Ctx, dir: u64) Error!filesystem.Entry {
            if (dir == inos.ROOT_INO) return self.entryOf(dir, try self.readDir(try localOf(dir)));
            if (virtual_inodes.isVirtualIno(dir)) return error.NotDir;
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            const local = try localOf(dir);
            const dv = try self.readInode(local);
            if (!economy.isDirMode(dv.mode)) return error.NotDir;
            if (dv.nlink == 0) return error.FileNotFound;
            const p = (try self.memoDurableParent(dir)) orelse self.parentOf(dir) orelse return error.FileNotFound;
            var pv = try self.readDir(try localOf(p));
            if (pv.nlink == 0) return error.FileNotFound;
            pv = try self.foldIfStriped(p, pv);
            return self.entryOf(p, pv);
        }

        /// The directory's durable parent record, null when it carries none.
        fn durableParentOf(self: *Self, dir_local: u64) Error!?u64 {
            const v = (try self.xattrValue(dir_local, economy.PARENT_XATTR)) orelse return null;
            defer self.gpa.free(v);
            return economy.decodeParent(v) orelse error.InputOutput;
        }

        /// `durableParentOf`, remembered in the memo (the handover's subtree
        /// credit and the ancestry walk read the memo alone).
        fn memoDurableParent(self: *Self, dir: u64) Error!?u64 {
            const p = (try self.durableParentOf(try localOf(dir))) orelse return null;
            self.rememberParent(dir, p);
            return p;
        }

        /// Stage the directory's durable parent record into `t` (mkdir's
        /// own transaction; a rename's, for a directory whose logical
        /// parent changes). A `fresh` mint's chain is empty (slot 0, no
        /// probe); otherwise the record's existing key or the chain's
        /// first free slot.
        fn stageParentRecord(self: *Self, t: *tx.KvTx, dir_local: u64, parent_global: u64, comptime fresh: bool) Error!void {
            const value = economy.encodeParent(parent_global);
            if (fresh) return self.stageXattrPut(t, &key.xattrKey(dir_local, key.xattrNameHash56(economy.PARENT_XATTR, self.store.nameKey()), 0), economy.PARENT_XATTR, &value);
            const k = try self.xattrKeyFor(dir_local, economy.PARENT_XATTR);
            if (k.existing) |e| self.gpa.free(e);
            try self.stageXattrPut(t, &k.k, economy.PARENT_XATTR, &value);
        }

        /// Set a directory's durable parent OUTSIDE the op's own transaction
        /// (the cross-owner paths): a local-slot directory in a transaction
        /// of its own under its exclusive guard, a foreign-slot one as ONE
        /// shipped record verb to its holder (idempotent: a re-issue puts
        /// the same value). A failure leaves the record at the old parent:
        /// the reconnect then finds no name for the directory there and
        /// the kernel treats the handle as detached — never a wrong path.
        fn setDurableParent(self: *Self, c: *Ctx, dir_global: u64, parent_global: u64) Error!void {
            if (self.foreignSlot(dir_global)) {
                _ = try self.shipRecord(dir_global, .{ .setxattr = .{ .name = economy.PARENT_XATTR, .value = &economy.encodeParent(parent_global) } });
                return;
            }
            const local = try localOf(dir_global);
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            try self.stageParentRecord(t, local, parent_global, false);
            t_owned = false;
            try self.commit(c, t);
        }

        /// `(parent, name)` → the dentry, through the striped prelude: a
        /// striped parent routes the name to its stripe (the stripe first,
        /// `D`'s own tree second — LWW).
        pub fn findChild(self: *Self, parent_global: u64, name: []const u8) Error!?Found {
            return self.findChildMode(parent_global, name, null);
        }

        fn findChildMode(self: *Self, parent_global: u64, name: []const u8, exact_used: ?*bool) Error!?Found {
            if (self.stripes) |st| if (try st.mapOf(parent_global)) |map| {
                // A striped parent's name may live at another holder's stripe.
                if (node_cache.try_only) return error.WouldBlock;
                return st.locateMode(&map, name, exact_used);
            };
            return self.findDentryMode(try localOf(parent_global), name, exact_used);
        }

        /// `stat D` of a striped directory is the FOLD over its stripes
        /// (`nlink = D.nlink + Σ (D_i.nlink − 2)`, times = max); any other
        /// directory is its record. The verdict is read off `v` and D's
        /// own tree and a plain one is NOT remembered (decision 0003 §CB.1:
        /// the hint cache is for parents; the first op under D fills it).
        fn foldIfStriped(self: *Self, global: u64, v: InodeValue) Error!InodeValue {
            const st = self.stripes orelse return v;
            const map = (try st.foldMapOf(global, v)) orelse return v;
            // The fold reads every stripe, foreign ones included.
            if (node_cache.try_only) return error.WouldBlock;
            return st.fold(&map, v);
        }

        /// The key parent of a NEW name under `parent`: the stripe of a
        /// striped parent (EEXIST screened over `D`'s own tree, a dying
        /// stripe refused), else the parent itself.
        fn insertParentOf(self: *Self, parent_global: u64, name: []const u8) Error!u64 {
            const st = self.stripes orelse return parent_global;
            const map = (try st.mapOf(parent_global)) orelse return parent_global;
            return st.insertParent(&map, name);
        }

        /// The key parent of a MUTATION of `name` under `parent`: the
        /// stripe (the name re-homed first) of a striped parent, else the
        /// parent itself.
        fn mutationParentOf(self: *Self, parent_global: u64, name: []const u8) Error!u64 {
            const st = self.stripes orelse return parent_global;
            const map = (try st.mapOf(parent_global)) orelse return parent_global;
            return st.mutationParent(&map, name);
        }

        pub fn forget(self: *Self, c: *Ctx, a: filesystem.ForgetArgs) void {
            if (virtual_inodes.isVirtualIno(a.ino)) return self.virtuals.forget(a.ino, a.nlookup);
            if (!a.evicted) return;
            self.forgetParent(a.ino);
            const local = localOf(a.ino) catch return;
            self.data.forgetShape(local);
            // A reader destroys nothing: a corpse is its holder's.
            if (@hasDecl(Store, "isReader") and self.store.isReader()) return;
            // A FOREIGN ino's corpse is its holder's to destroy (at the
            // holder's own forget, under its door): a reader's forget
            // drops its cached view alone — never a destroy on a slot
            // another appender leases (`SlotMoved`).
            if (self.divert) |d| if (d.isForeign(local)) return;
            // The corpse judgement is try-only: the drain worker runs every
            // ring FORGET on its own thread, which drives its handler lane,
            // so a node read that would park it — a demand page, or the
            // cohort wait on a load a fiber of that very lane leads — is
            // the cadence's instead (`destroyCorpses` re-judges nlink).
            // ONLY a record read live, or absent, is judged live: this is
            // the inode's LAST forget, so a corpse judged live here is never
            // destroyed by this daemon — any refusal (`WouldBlock`, a read
            // error) defers to the cadence's blocking re-judgement.
            const judged: enum { corpse, live, deferred } = blk: {
                const was = node_cache.try_only;
                node_cache.try_only = true;
                defer node_cache.try_only = was;
                const v = (self.readInodeOpt(local) catch break :blk .deferred) orelse break :blk .live;
                break :blk if (v.nlink == 0) .corpse else .live;
            };
            switch (judged) {
                .live => {},
                .corpse => {
                    // THE DELETE (decision 0003 §DC): the last name is gone
                    // and the kernel returned its last reference — no fd,
                    // mmap or lookup reaches these bytes again. A deferred
                    // judgement proves nothing: its destroy's re-read does.
                    // Another member reaches them only through this holder
                    // (§DH): registered BEFORE the discard, so a grant from
                    // here on answers `gone`, never the discarded bytes.
                    const may_be_held = self.registerDelete(local);
                    if (self.data.hasVolumes()) self.data.discardAtDelete(local);
                    self.gatherCorpse(c, local);
                    // A grant made before the registration: the destroy's
                    // pass recalls it — now, not at the tick.
                    if (may_be_held) {
                        fuse_delete_kicks.inc();
                        kickCorpses(self);
                    }
                },
                .deferred => {
                    fuse_forget_judgements_deferred.inc();
                    self.gatherCorpse(c, local);
                },
            }
        }

        /// A remote peer's served `set_nlink(post == 0)` turned a locally-held
        /// inode into a corpse (decision 0003 §DH.13(d)):
        /// - Local open fd (`count > 0`): untouched (same-member POSIX §DH.1/§DH.9).
        /// - Idle cached lookup (`count == 0, lookups > 0`): nudge the kernel to
        ///   evict it via `drop_kernel_view` so `FUSE_FORGET` drives the destroy.
        /// - Untracked locally (no `FUSE_FORGET` will ever arrive): re-check
        ///   `nlink == 0`, then register + discard + gather for the reclaim cadence.
        pub fn noteServedCorpse(self: *Self, global: u64) void {
            if (@hasDecl(Store, "isReader") and self.store.isReader()) return;
            const local = localOf(global) catch return;
            if (self.divert) |d| if (d.isForeign(local)) return;
            const v = (self.readInodeOpt(local) catch null) orelse return;
            if (v.nlink != 0) return;
            if (self.opens) |ot| {
                if (ot.get(global)) |ent| {
                    if (ent.count > 0) return;
                    if (self.foreign_watch) |w| w.drop_kernel_view(w.ctx, local);
                    return;
                }
            }
            const may_be_held = self.registerDelete(local);
            if (self.data.hasVolumes()) self.data.discardAtDelete(local);
            var full = false;
            {
                self.reclaim_lock.lock();
                defer self.reclaim_lock.unlock();
                self.reclaim.append(self.gpa, local) catch return;
                self.noteCorpsesPending(1);
                full = self.reclaim.items.len >= RECLAIM_BATCH;
            }
            if (may_be_held) {
                fuse_delete_kicks.inc();
                kickCorpses(self);
            } else if (full) {
                self.reclaim_wake.notifyOne(self.io);
            }
        }

        /// A forgotten corpse joins the batch; a full batch wakes the reclaim
        /// cadence, which destroys it (one entry per `RECLAIM_BATCH`) — never
        /// the forgetting thread: the FUSE drain worker runs every ring
        /// FORGET inline, and its thread drives its handler lane and its
        /// ring, so a destroy parked there (a node read's single flight, the
        /// layout lock, the commit: raw thread parks) would park every fiber
        /// of the lane and every request of its queue with it. A gather
        /// that cannot grow drives the corpse alone (never lost).
        fn gatherCorpse(self: *Self, c: *Ctx, ino: u64) void {
            var full = false;
            {
                self.reclaim_lock.lock();
                defer self.reclaim_lock.unlock();
                self.reclaim.append(self.gpa, ino) catch {
                    fuse_reclaim_queue_overflow.inc();
                    self.destroyCorpses(c, &.{ino}, null) catch |e| log.err("kv_fs: inline corpse destroy of ino {d} failed: {t}", .{ ino, e });
                    return;
                };
                self.noteCorpsesPending(1);
                full = self.reclaim.items.len >= RECLAIM_BATCH;
            }
            if (full) self.reclaim_wake.notifyOne(self.io);
        }

        fn noteCorpsesPending(self: *Self, n: usize) void {
            fuse_reclaim_gathered.set(self.corpses_pending.v.fetchAdd(n, .acq_rel) + n);
        }

        fn noteCorpsesDone(self: *Self, n: usize) void {
            fuse_reclaim_gathered.set(self.corpses_pending.v.fetchSub(n, .acq_rel) - n);
        }

        /// THE GATHER AS SUPPLY (decision 0003 §CR): the data plane's
        /// upstream (`reclaim.Reclaimer.Upstream`) — a delete's blocks wait
        /// in the gather for a full batch or the reclaim tick (up to 5 s:
        /// `rm` of 32 fallocate'd files and an immediate lay-down saw three
        /// of four reservations refused ENOSPC with the rm's blocks
        /// gathered, none destroyed). Pending while a corpse is gathered or
        /// inside a destroy pass (its frees reach the plane at the pass's
        /// end); the kick wakes the cadence for the tail now — never a
        /// destroy on the caller's thread (`gatherCorpse`'s law). Bound by
        /// the mount once `self` stands at its address.
        pub fn corpseUpstream(self: *Self) reclaim_mod.Reclaimer.Upstream {
            return .{ .ctx = self, .pending = &corpsesPendingOf, .kick = &kickCorpses };
        }

        fn corpsesPendingOf(ctx: *anyopaque) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.corpses_pending.v.load(.acquire) != 0;
        }

        fn kickCorpses(ctx: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.corpse_kick.swap(true, .acq_rel)) self.reclaim_wake.notifyOne(self.io);
        }

        /// The cadence's wake asked for the tail (`kickCorpses`): consumed.
        pub fn takeCorpseKick(self: *Self) bool {
            return self.corpse_kick.swap(false, .acq_rel);
        }

        /// Wake the reclaim cadence fiber immediately to run a due directory
        /// stripe flip or drain pending stripe migration rounds.
        pub fn kickStripeFlip(self: *Self) void {
            if (!self.stripe_kick.swap(true, .acq_rel)) self.reclaim_wake.notifyOne(self.io);
        }

        /// Register-then-check predicate for `ReclaimCadence` before parking.
        pub fn hasStripeKick(self: *const Self) bool {
            return self.stripe_kick.load(.acquire);
        }

        /// Consume a pending stripe flip/migration wake.
        pub fn takeStripeKick(self: *Self) bool {
            return self.stripe_kick.swap(false, .acq_rel);
        }

        // ---- THE CROSS-MEMBER DELETE (decision 0003 §DH) ----

        /// The delete of `local`, the holder's side: registered (a mount
        /// with a wire alone — a flat mount has no member to answer; its
        /// filter cell raised SeqCst), THEN the registration filter read
        /// SeqCst: true when a member may hold a grant made before the
        /// registration (`DeleteRegistry`'s Dekker pair), or the registry
        /// could not take it (its destroy is then the only answer, wanted
        /// now).
        fn registerDelete(self: *Self, local: u64) bool {
            const w = self.foreign_watch orelse return false;
            if (!self.deleted.insert(self.gpa, local)) return true;
            return w.may_hold(w.ctx, local);
        }

        /// Did this holder delete `local`, its destroy pending? Registered,
        /// and the record still reads nlink 0 (a deferred judgement found
        /// live leaves at its destroy's re-read). The token holder's grant
        /// and the record ship's served verbs ask it: a live object under a
        /// clear filter cell answers in one load, no lock, no record read.
        pub fn deletedHere(self: *Self, local: u64) bool {
            if (!self.deleted.has(local)) return false;
            const v = (self.readInodeOpt(local) catch return true) orelse return true;
            return v.nlink == 0;
        }

        /// `record_ship.TruncateFace.deleted` over `deletedHere`.
        fn servedDeleted(ctx: *anyopaque, global: u64) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.deletedHere(localOf(global) catch return false);
        }

        /// The reclaim tick: a trailing delete whose record is gone (a
        /// tree-mapped corpse's sweep finished, a failed destroy's corpse
        /// destroyed since) leaves the registry.
        pub fn pruneDeleted(self: *Self) void {
            var buf: [RECLAIM_BATCH]u64 = undefined;
            for (self.deleted.trailingInos(&buf)) |ino| {
                const v = self.readInodeOpt(ino) catch continue;
                if (v == null) self.deleted.remove(ino);
            }
        }

        /// The inode of a nodeid the kernel holds. An absent record — its
        /// holder destroyed it, or deleted it and answers `gone` (a member's
        /// descriptor outlived the file) — answers ESTALE, never ENOENT: the
        /// handle is stale, no name was asked.
        fn readHeld(self: *Self, local: u64) Error!InodeValue {
            return (try self.readInodeOpt(local)) orelse return self.staleBy(local, &fuse_estale_record_gone);
        }

        /// A nodeid op found `local` gone: counted by `cause`, this
        /// mount's kernel view of it dropped (a refused buffered write left
        /// its copied pages uptodate in the page cache; the recall that
        /// would drop them never comes for a file no grant names), ESTALE.
        fn staleBy(self: *Self, local: u64, cause: *counters.ShardedCounter) Error {
            cause.inc();
            if (self.foreign_watch) |w| w.drop_kernel_view(w.ctx, local);
            return error.StaleHandle;
        }

        /// A FileNotFound out of a nodeid op's inner call (the data plane's
        /// resolve, a shipped verb) is the file gone mid-op: ESTALE.
        fn heldErr(self: *Self, local: u64, e: Error, cause: *counters.ShardedCounter) Error {
            return switch (e) {
                error.FileNotFound => self.staleBy(local, cause),
                error.StaleHandle => self.staleBy(local, &fuse_estale_ship_gone),
                else => e,
            };
        }

        /// The kicked drain: every gathered corpse, the tail under
        /// `RECLAIM_BATCH` included, before the tick. While a full heap
        /// defers destroys the tick keeps them (`space_deferred`).
        pub fn reclaimDrainKicked(self: *Self, c: *Ctx) Error!void {
            if (self.space_deferred.load(.acquire)) return;
            fuse_reclaim_kicked_drains.inc();
            return self.drainGather(c, 1, false);
        }

        /// Destroy every gathered corpse, `RECLAIM_BATCH` per entry (the
        /// tick's drain: it retries what a full heap deferred).
        pub fn reclaimDrain(self: *Self, c: *Ctx) Error!void {
            return self.drainGather(c, 1, true);
        }

        /// Destroy FULL batches only (the cadence's wake, `gatherCorpse`):
        /// the tail under `RECLAIM_BATCH` waits for the tick, so a wake that
        /// lands mid-storm never spends an entry on a few corpses (the
        /// `unlink ≤ 1.05 entries/op` economy). While a full heap defers
        /// destroys the wake leaves them to the tick (`space_deferred`).
        pub fn reclaimDrainFull(self: *Self, c: *Ctx) Error!void {
            if (self.space_deferred.load(.acquire)) return;
            return self.drainGather(c, RECLAIM_BATCH, false);
        }

        /// A corpse the heap refused goes back to the gather and the drain
        /// stops there: the next tick retries it (charter §5.3 "Space": a
        /// full heap is a posture, never terminal — deletes return room).
        fn drainGather(self: *Self, c: *Ctx, min_batch: usize, tick: bool) Error!void {
            if (self.destroysHeld()) return;
            while (true) {
                var batch: [RECLAIM_BATCH]u64 = undefined;
                var n: usize = 0;
                {
                    self.reclaim_lock.lock();
                    defer self.reclaim_lock.unlock();
                    if (self.reclaim.items.len < min_batch) break;
                    while (n < RECLAIM_BATCH and self.reclaim.items.len > 0) : (n += 1) batch[n] = self.reclaim.pop().?;
                }
                if (n == 0) break;
                var deferred: Deferred = .{};
                // The pass's frees reached the plane (or it failed): its
                // corpses leave the pending count after a deferred one
                // rejoined the gather.
                defer self.noteCorpsesDone(n);
                try self.destroyCorpses(c, batch[0..n], &deferred);
                if (deferred.n != 0) {
                    self.regather(deferred.slice());
                    self.noteSpaceDeferral(deferred.n);
                    return;
                }
            }
            if (tick and self.space_deferred.swap(false, .acq_rel)) log.info("kv_fs: the deferred corpse destroys landed — the metadata heap took every one", .{});
        }

        /// `SQUEEZEFS_TEST_CORPSE_DESTROY_HOLD`: true while no file exists at
        /// the seam's path (the corpses stay gathered; the cadence never
        /// parks on it). Said once; released for good at the first find.
        fn destroysHeld(self: *Self) bool {
            const path = self.corpse_destroy_hold orelse return false;
            if (self.corpse_destroy_released.load(.acquire)) return false;
            Io.Dir.cwd().access(self.io, path, .{}) catch {
                if (!self.corpse_destroy_said.swap(true, .acq_rel)) log.info("kv_fs: SQUEEZEFS_TEST_CORPSE_DESTROY_HOLD — no corpse is destroyed until {s} exists ({d} gathered)", .{ path, self.corpses_pending.v.load(.acquire) });
                return true;
            };
            self.corpse_destroy_released.store(true, .release);
            log.info("kv_fs: SQUEEZEFS_TEST_CORPSE_DESTROY_HOLD released — the gathered corpses are destroyed", .{});
            return false;
        }

        /// The corpses a destroy pass left for a later one: the heap refused
        /// their entries (`NoSpaceLeft`, a full metadata heap).
        const Deferred = struct {
            inos: [RECLAIM_BATCH]u64 = undefined,
            n: usize = 0,

            fn push(self: *Deferred, ino: u64) void {
                self.inos[self.n] = ino;
                self.n += 1;
            }

            fn slice(self: *const Deferred) []const u64 {
                return self.inos[0..self.n];
            }
        };

        /// Deferred corpses back into the gather. A gather that cannot grow
        /// leaves them to the next mount's sweep (their records stay).
        fn regather(self: *Self, inos_: []const u64) void {
            self.reclaim_lock.lock();
            defer self.reclaim_lock.unlock();
            self.reclaim.appendSlice(self.gpa, inos_) catch {
                fuse_reclaim_queue_overflow.inc();
                log.warn("kv_fs: {d} deferred corpse(s) could not rejoin the gather (out of memory) — the next mount's sweep destroys them", .{inos_.len});
                return;
            };
            self.noteCorpsesPending(inos_.len);
        }

        /// One warning per episode; every deferral counted.
        fn noteSpaceDeferral(self: *Self, n: usize) void {
            fuse_reclaim_space_deferrals.add(n);
            if (!self.space_deferred.swap(true, .acq_rel)) log.warn("kv_fs: {d} corpse destroy(s) deferred — the metadata heap is full (the ENOSPC posture): they stay gathered and the reclaim cadence retries them every tick as deletes return room", .{n});
        }

        /// THE CORPSE SWEEP AT MOUNT: an inode record at `nlink == 0` after
        /// a crash is a corpse whose final FORGET (or the gather it joined)
        /// died with the previous daemon — reachable by no name, unknown to
        /// the kernel (no connection exists yet), its blocks referenced on
        /// the ledger forever. One pass over the native inode tree destroys
        /// every such corpse with its `−ref` riders, `RECLAIM_BATCH` per
        /// entry, before the mount serves. Returns the corpses destroyed.
        /// (fsck C9 is the census at scale; this is the mount's belt.)
        pub const Swept = struct { destroyed: u64 = 0, deferred: u64 = 0 };

        pub fn sweepCorpsesAtMount(self: *Self) Error!Swept {
            const gpa = self.gpa;
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var ctx: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{} };
            // The whole ino-major space: the store merges every slot tree
            // of every member in key order (native locals first, then the
            // guest keyspaces slot by slot).
            var cursor = key.KeyBuf.fromSlice(&key.inodeKey(0));
            const end = key.inodeKey(std.math.maxInt(u64));
            var batch: [RECLAIM_BATCH]u64 = undefined;
            var n: usize = 0;
            var swept: Swept = .{};
            while (true) {
                var kvs: std.ArrayList(tree.KeyValue) = .empty;
                defer tree.deinitKeyValues(gpa, &kvs);
                self.store.range(gpa, key.TREE_INODES, cursor.slice(), &end, SWEEP_PAGE, &kvs) catch |e| return storeErr(e);
                if (kvs.items.len == 0) break;
                // The slot tree interleaves every ino-major kind (`ino ‖
                // kind ‖ …`): only the inode records are read, and the
                // resume cursor is the NEXT ino's inode key.
                for (kvs.items) |kv| {
                    if (kv.key.len != key.INODE_KEY_LEN or kv.key[key.INO_MAJOR_KIND_OFF] != key.TREE_INODES) continue;
                    const v = InodeValue.decode(kv.value) catch continue;
                    if (v.nlink != 0) continue;
                    batch[n] = std.mem.readInt(u64, kv.key[0..8], .big);
                    n += 1;
                    if (n == RECLAIM_BATCH) {
                        try self.sweepBatch(&ctx, batch[0..n], &swept);
                        n = 0;
                    }
                }
                if (kvs.items.len < SWEEP_PAGE) break;
                const last_ino = std.mem.readInt(u64, kvs.items[kvs.items.len - 1].key[0..8], .big);
                if (last_ino == std.math.maxInt(u64)) break;
                cursor = key.KeyBuf.fromSlice(&key.inodeKey(last_ino + 1));
            }
            if (n > 0) try self.sweepBatch(&ctx, batch[0..n], &swept);
            fuse_corpse_sweep_destroyed.add(swept.destroyed);
            if (swept.destroyed != 0) log.info("corpse sweep at mount: {d} corpse(s) left by the previous daemon destroyed, their references released", .{swept.destroyed});
            if (swept.deferred != 0) log.warn("corpse sweep at mount: {d} corpse(s) deferred to the reclaim cadence — the metadata heap is full (the ENOSPC posture); the mount serves and the cadence destroys them as deletes return room", .{swept.deferred});
            return swept;
        }

        /// One sweep batch: destroyed, or — once the heap refused a corpse —
        /// gathered for the cadence untried (a retry may run the
        /// admission's return-room cycles; the mount does not wait on them).
        fn sweepBatch(self: *Self, c: *Ctx, batch: []const u64, swept: *Swept) Error!void {
            // A member may hold a predecessor's corpse open across this
            // daemon's death: deleted before its custody is discarded (§DH).
            for (batch) |ino| _ = self.registerDelete(ino);
            var deferred: Deferred = .{};
            if (swept.deferred == 0) try self.destroyCorpses(c, batch, &deferred) else for (batch) |ino| deferred.push(ino);
            swept.destroyed += batch.len - deferred.n;
            if (deferred.n == 0) return;
            self.regather(deferred.slice());
            swept.deferred += deferred.n;
            fuse_reclaim_space_deferrals.add(deferred.n);
            // The sweep's warning is the episode's one line.
            self.space_deferred.store(true, .release);
        }

        /// One corpse's destroy plan: its xattr keys, its layout's named
        /// bindings (the `−ref` riders) and the framed bytes they cost.
        const Corpse = struct {
            ino: u64,
            triplet: quota_types.QuotaTriplet = .{ .uid = 0, .gid = 0, .projid = 0 },
            alloc_bytes: u64 = 0,
            charge_quota: bool = true,
            kvs: std.ArrayList(tree.KeyValue) = .empty,
            after: AfterCommit = .{},
            bytes: u64 = 0,
            /// Its destroy landed: (5) frees its bindings.
            committed: bool = false,
        };

        /// The destroy rider (charter §5.6): every corpse's inode + xattr
        /// Deletes and its reference releases in ONE entry, members packed
        /// greedily under the whole-entry cap; the blocks go to the
        /// reclaimer AFTER the commit (RES-1).
        ///
        /// The order is the contract. (1) A corpse's write-side custody
        /// SETTLES first, with no lock held (`discardCustody`: its parked
        /// bytes and its resident discarded, decision 0003 §DC): the
        /// overlay's and the epoch's own merges republish the layout onto
        /// the blocks they wrote and free the ones they displaced. (2) THEN
        /// every corpse's (3.7) layout lock, held across the plan read AND
        /// the destroy commit, so the plan names exactly the bindings the
        /// record carries at the commit (the plane's promotion of a staged
        /// corpse takes the same lock).
        /// A plan read BEFORE the settle named the displaced block — freed
        /// twice — and never the fresh one: its `+ref` stayed durable
        /// forever (fstests generic/013: fsstress write+truncate+unlink,
        /// fsck C2/C8 "durable 1 vs derived 0", block_untracked_free_
        /// refusals). The striped mutexes are not reentrant and two batches
        /// may share a stripe: the locks are taken in ONE order (ascending
        /// stripe, each once) — the multi-lock holder's order rule.
        ///
        /// A full metadata heap (`NoSpaceLeft`): with `deferred`, an entry
        /// refused whole is retried corpse by corpse (one corpse needs only
        /// its own leaves' compactions — a batch of scattered corpses is
        /// ONE member needing one per leaf, never admitted at the floor);
        /// the first corpse refused alone and every one after it land in
        /// `deferred`, their records untouched. Without it the refusal is
        /// the caller's error. Every destroy that landed is freed either way.
        fn destroyCorpses(self: *Self, c: *Ctx, corpses: []const u64, deferred: ?*Deferred) Error!void {
            const gpa = self.gpa;
            assert(corpses.len <= RECLAIM_BATCH);
            // A pass that fails leaves its corpses' records standing: their
            // deletes trail until the tick finds each record gone (§DH).
            errdefer for (corpses) |ino| self.deleted.markTrailing(self.gpa, ino);
            // (1) The nlink re-check (a forget of a live inode never reached
            // the gather) and the settle.
            var live: [RECLAIM_BATCH]u64 = undefined;
            var n_live: usize = 0;
            for (corpses) |ino| {
                if (self.divert) |d| if (d.isForeign(ino)) {
                    self.data.clearDeleted(ino);
                    self.deleted.remove(ino);
                    continue;
                };
                const v = (self.readInodeOpt(ino) catch |e| switch (e) {
                    error.SlotMoved => {
                        self.data.clearDeleted(ino);
                        self.deleted.remove(ino);
                        continue;
                    },
                    else => return e,
                }) orelse {
                    self.data.clearDeleted(ino);
                    self.deleted.remove(ino);
                    continue;
                };
                if (v.nlink != 0) {
                    self.data.clearDeleted(ino);
                    self.deleted.remove(ino);
                    continue;
                }
                const rec = self.readLayout(ino) catch |e| switch (e) {
                    error.SlotMoved => {
                        self.data.clearDeleted(ino);
                        self.deleted.remove(ino);
                        continue;
                    },
                    else => return e,
                };
                defer self.freeLayout(rec);
                self.discardCustody(ino, rec);
                live[n_live] = ino;
                n_live += 1;
            }
            if (n_live == 0) return;
            // (2) The locks, ascending stripe (breaking ties by ino), deduplicating
            // any ino gathered twice by a concurrent FORGET + served-corpse notice.
            std.mem.sort(u64, live[0..n_live], {}, struct {
                fn lessThan(_: void, a: u64, b: u64) bool {
                    const sa = layout.LayoutLocks.stripeOf(a);
                    const sb = layout.LayoutLocks.stripeOf(b);
                    return if (sa != sb) sa < sb else a < b;
                }
            }.lessThan);
            var uniq: usize = 0;
            for (live[0..n_live]) |ino| {
                if (uniq > 0 and live[uniq - 1] == ino) continue;
                live[uniq] = ino;
                uniq += 1;
            }
            n_live = uniq;
            var guards: [RECLAIM_BATCH]Data.LayoutGuard = undefined;
            var n_guards: usize = 0;
            defer for (guards[0..n_guards]) |g| g.release(self.io);
            for (live[0..n_live], 0..) |ino, i| {
                if (i > 0 and layout.LayoutLocks.stripeOf(live[i - 1]) == layout.LayoutLocks.stripeOf(ino)) continue;
                guards[n_guards] = self.data.lockLayout(self.io, ino);
                n_guards += 1;
            }
            // (3) The plans, from the records as they stand under the locks.
            var plans: std.ArrayList(Corpse) = .empty;
            defer {
                for (plans.items) |*p| {
                    self.dropAfter(&p.after);
                    tree.deinitKeyValues(gpa, &p.kvs);
                }
                plans.deinit(gpa);
            }
            var payloads: std.ArrayList(u64) = .empty;
            defer payloads.deinit(gpa);
            var sweeps: std.ArrayList(struct { ino: u64, removed: u64 }) = .empty;
            defer sweeps.deinit(gpa);
            // The heap refused a corpse: every later one is deferred untried.
            var refused = false;
            for (live[0..n_live]) |ino| {
                const v = (self.readInodeOpt(ino) catch |e| switch (e) {
                    error.SlotMoved => {
                        self.data.clearDeleted(ino);
                        self.deleted.remove(ino);
                        continue;
                    },
                    else => return e,
                }) orelse continue;
                var p: Corpse = .{
                    .ino = ino,
                    .triplet = .{ .uid = v.uid, .gid = v.gid, .projid = v.projid },
                    .alloc_bytes = v.alloc_bytes,
                    .charge_quota = (v.flags & record.INODE_FLAG_STRIPE) == 0,
                };
                {
                    errdefer tree.deinitKeyValues(gpa, &p.kvs);
                    const start = key.xattrKey(ino, 0, 0);
                    const end = key.xattrKey(ino, key.HASH56_MAX, std.math.maxInt(u8));
                    var slot_moved = false;
                    self.store.range(gpa, key.TREE_XATTRS, &start, &end, 1024, &p.kvs) catch |e| {
                        const mapped = storeErr(e);
                        if (mapped == error.SlotMoved) {
                            slot_moved = true;
                        } else return mapped;
                    };
                    if (slot_moved) {
                        tree.deinitKeyValues(gpa, &p.kvs);
                        self.data.clearDeleted(ino);
                        self.deleted.remove(ino);
                        continue;
                    }
                    var tree_mapped = false;
                    for (p.kvs.items) |kv| {
                        const xv = record.XattrValue.decode(kv.value) catch continue;
                        if (!std.mem.eql(u8, xv.name, LAYOUT_XATTR)) continue;
                        const l = Layout.decode(xv.value, self.geo) catch {
                            layout_record_corrupt.fire("a corpse's layout record failed the total codec");
                            continue;
                        };
                        if (l.isKvmap()) {
                            // A tree-mapped corpse: its own tx marks it
                            // (head {size 0, sweep 0}); the sweep's terminal
                            // chunk destroys the inode and its xattrs.
                            tree_mapped = true;
                            if (refused) {
                                deferred.?.push(ino);
                                break;
                            }
                            self.markKvmapCorpse(c, ino, l) catch |e| {
                                if (e == error.SlotMoved) {
                                    self.data.clearDeleted(ino);
                                    self.deleted.remove(ino);
                                    break;
                                }
                                if (e != error.NoSpaceLeft or deferred == null) return e;
                                refused = true;
                                deferred.?.push(ino);
                                break;
                            };
                            try sweeps.append(gpa, .{ .ino = ino, .removed = (v.size + self.block_size - 1) / self.block_size });
                            break;
                        }
                        if (l.kind == .staged) p.after.staged = .{ .key = stagingKeyOf(ino, l), .generation = null };
                        var it = l.named(self.geo.chunk);
                        while (it.next()) |e| p.after.push(e.block, e.mapping);
                    }
                    if (tree_mapped) {
                        tree.deinitKeyValues(gpa, &p.kvs);
                        continue;
                    }
                    const quota_frame_bytes: u64 = if (self.quotaEnforced()) meta_journal.recordFrameLen(quota_delta.QUOTA_DELTA_KEY_LEN, quota_delta.WIRE_MAX_LEN) else 0;
                    p.bytes = inos.destroyEntryBytes(p.kvs.items.len) + @as(u64, p.after.n) * block_refs.REF_RECORD_JOURNAL_BYTES + quota_frame_bytes;
                    try payloads.ensureUnusedCapacity(gpa, 1);
                    try plans.append(gpa, p);
                }
                payloads.appendAssumeCapacity(p.bytes);
            }
            // (4) The commits, under the locks: every plan's bindings held
            // in flight from before its commit until after (5)'s frees.
            for (plans.items) |*p| self.holdAfter(&p.after);
            var failed: ?Error = null;
            if (plans.items.len != 0) {
                const ranges = try inos.packDestroyEntries(gpa, payloads.items);
                defer gpa.free(ranges);
                runs: for (ranges) |rg| {
                    // Every corpse's part is complete on its own member: a
                    // range is cut where the member changes (one entry per run).
                    var start = rg.start;
                    while (start < rg.end) {
                        var end = start + 1;
                        while (end < rg.end and !self.spansHomes(&.{ globalOf(plans.items[start].ino), globalOf(plans.items[end].ino) })) end += 1;
                        const run = plans.items[start..end];
                        start = end;
                        self.destroyRunOrDefer(c, run, deferred, &refused) catch |e| {
                            failed = e;
                            break :runs;
                        };
                    }
                }
            }
            // (5) The locks drop; the frees, the ring releases and the
            // sweep drains run after them (RES-1; the sweep takes (3.7)) —
            // for every destroy that landed, whatever came after it.
            for (guards[0..n_guards]) |g| g.release(self.io);
            n_guards = 0;
            for (plans.items) |*p| {
                if (!p.committed) continue;
                self.afterCommit(&p.after);
                fuse_reclaim_blocks_freed.add(@intCast(p.after.n));
                self.deleted.remove(p.ino);
            }
            for (sweeps.items) |sw| {
                var after: AfterCommit = .{};
                after.kvmap_sweep = .{ .ino = sw.ino, .removed = sw.removed };
                self.afterCommit(&after);
                // The sweep's terminal chunk destroys the inode (now, or on
                // a meta lane): the record may outlive this pass.
                self.deleted.markTrailing(self.gpa, sw.ino);
            }
            if (failed) |e| return e;
        }

        /// `destroyRun` with the full heap's and moving-slot's answers:
        /// a run refused whole by `NoSpaceLeft` or `SlotMoved` is retried
        /// corpse by corpse so a moved slot never drops still-local sibling
        /// corpses in the same batch and never logs a spurious error.
        fn destroyRunOrDefer(self: *Self, c: *Ctx, run: []Corpse, deferred: ?*Deferred, refused: *bool) Error!void {
            if (!refused.*) {
                if (self.destroyRun(c, run)) |_| return else |e| switch (e) {
                    error.SlotMoved => {
                        if (run.len == 1) {
                            self.data.clearDeleted(run[0].ino);
                            self.deleted.remove(run[0].ino);
                            return;
                        }
                    },
                    error.NoSpaceLeft => {
                        if (deferred == null) return e;
                        if (run.len == 1) refused.* = true;
                    },
                    else => return e,
                }
            }
            for (0..run.len) |i| {
                if (!refused.*) {
                    if (self.destroyRun(c, run[i .. i + 1])) |_| continue else |e| switch (e) {
                        error.SlotMoved => {
                            self.data.clearDeleted(run[i].ino);
                            self.deleted.remove(run[i].ino);
                            continue;
                        },
                        error.NoSpaceLeft => {
                            if (deferred == null) return e;
                            refused.* = true;
                        },
                        else => return e,
                    }
                }
                if (deferred) |d| d.push(run[i].ino);
            }
        }

        /// ONE tx per run (under the caller's (3.7) locks); the frees are
        /// the caller's, after its locks drop.
        fn destroyRun(self: *Self, c: *Ctx, run: []Corpse) Error!void {
            const t = try self.store.begin(@src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var destroyed: u64 = 0;
            for (run) |*p| {
                var xkeys: [1024][]const u8 = undefined;
                for (p.kvs.items, 0..) |kv, i| xkeys[i] = kv.key;
                try inos.stageDestroy(t, p.ino, xkeys[0..p.kvs.items.len]);
                for (p.after.slice()) |e| {
                    try block_refs.stageOps(t, &.{block_refs.released(.{ .vol_tag = e.mapping.vol_tag, .block_idx = e.mapping.blockIdx(self.geo.chunk), .owner_ino = p.ino, .block_index = e.block })});
                }
                if (p.charge_quota) if (self.qsd) |q| try q.stageCredit(p.triplet, p.alloc_bytes, 1, t);
                _ = self.pending.retire(p.ino);
                destroyed += 1;
            }
            // A corpse is an inode no kernel holds (its last FORGET evicted
            // it, or the mount's sweep found it before any lookup): nothing
            // of it to invalidate (decision 0003 §AB.2) — and no name
            // reaches it, so its apply may take one leaf at a time (§BW).
            t.kernel_origin = true;
            t.leafwise = true;
            // A background reclaim: it yields a full heap's room to a user
            // commit waiting for it (`heap_law.SpaceRetryHold.users`).
            t.reclaim = true;
            t_owned = false;
            try self.commit(c, t);
            if (self.qsd) |q| if (q.anyEnforced()) {
                for (run) |*p| {
                    if (p.charge_quota) q.credit(p.triplet, p.alloc_bytes, 1, null) catch {};
                }
            };
            for (run) |*p| p.committed = true;
            fuse_reclaim_destroys.add(destroyed);
            self.destroys.v.noteCommitted(destroyed);
            fuse_reclaim_drains.inc();
        }

        /// The corpse mark of an unlinked tree-mapped file (block_map_tree.md
        /// §4.3 "unlink corpse"): ONE tx with the head Put {size 0, sweep 0},
        /// judged off the durable head alone; the inode record stays (nlink
        /// 0, unreachable) until the sweep destroys it. Idempotent: a mount
        /// sweep that meets an already-marked corpse only re-kicks the drain
        /// (the caller's, after its locks drop). Under the CALLER's (3.7):
        /// the head is re-read under it so the Put's `prev` is the record
        /// the commit lands on (a sweep chunk or a crossing may have moved
        /// it since the gather).
        fn markKvmapCorpse(self: *Self, c: *Ctx, ino: u64, l: Layout) Error!void {
            const head = l.kvmapHead().?;
            if (!(head.sweep == 0 and l.size == 0)) {
                const fresh = try self.readLayout(ino);
                defer self.freeLayout(fresh);
                if (fresh) |cur| if (cur.layout.isKvmap() and !(cur.layout.kvmapHead().?.sweep == 0 and cur.layout.size == 0)) {
                    const t = try self.store.begin(@src());
                    var t_owned = true;
                    errdefer if (t_owned) self.store.abandon(t);
                    try self.data.stageKvmapCorpse(t, ino, cur.layout, cur.coll_seq);
                    t_owned = false;
                    try self.commit(c, t);
                };
            }
            _ = self.pending.retire(ino);
            fuse_reclaim_destroys.inc();
            self.destroys.v.noteCommitted(1);
        }

        /// The try-only `lookup` the FUSE drain worker asks first (decision
        /// 0003 §AB.1): the same resolution under `node_cache.try_only` — a
        /// node the cache does not hold, a foreign slot, a striped parent,
        /// a virtual or dot name is `WouldBlock`, and the lane asks
        /// `lookup`. The answer is the lane's answer: one code path.
        pub fn probe_lookup(self: *Self, c: *Ctx, a: filesystem.LookupArgs) Error!filesystem.Entry {
            if (a.parent == inos.ROOT_INO and virtual_inodes.classOfName(a.name) != null) return error.WouldBlock;
            if (std.mem.eql(u8, a.name, ".") or std.mem.eql(u8, a.name, "..")) return error.WouldBlock;
            const was = node_cache.try_only;
            node_cache.try_only = true;
            defer node_cache.try_only = was;
            return self.lookup(c, a);
        }

        /// The try-only `getattr` (as `probe_lookup`).
        pub fn probe_getattr(self: *Self, c: *Ctx, a: filesystem.GetattrArgs) Error!filesystem.Attr {
            if (virtual_inodes.isVirtualIno(a.ino)) return error.WouldBlock;
            const was = node_cache.try_only;
            node_cache.try_only = true;
            defer node_cache.try_only = was;
            return self.getattr(c, a);
        }

        pub fn getattr(self: *Self, c: *Ctx, a: filesystem.GetattrArgs) Error!filesystem.Attr {
            if (virtual_inodes.isVirtualIno(a.ino)) return self.virtualGetattr(a.ino);
            c.stage(.meta_backend_start);
            const v = self.readHeld(try localOf(a.ino)) catch |e| blk: {
                // The root under an unreachable holder (a parked joiner
                // whose manager died): the kernel revalidates the root
                // before every virtual lookup, so `.stats` stays reachable
                // off the last root entry this mount held — the same
                // exemption the `-o ro` fail-stop gate grants `getattr(1)`.
                if (a.ino == inos.ROOT_INO and errors.classOf(e) == .retryable) if (self.divert) |d| if (d.lastRoot()) |last| break :blk last;
                return e;
            };
            const folded = if (economy.isDirMode(v.mode)) try self.foldIfStriped(a.ino, v) else v;
            c.stage(.meta_backend_done);
            return self.attrReply(a.ino, folded, .checked);
        }

        pub fn setattr(self: *Self, c: *Ctx, a: filesystem.SetattrArgs) Error!filesystem.Attr {
            return self.setattrJudged(c, a, true);
        }

        /// `setattr` with the inode-flags law judged (`judge_flags`) or
        /// already judged by the caller's own law: fallocate's size rise
        /// and stamps ride this path after `refuseFallocate` admitted the
        /// mode (`vfs_fallocate` lets a pure preallocation extend an
        /// append-only file, which `do_truncate`'s law would refuse).
        fn setattrJudged(self: *Self, c: *Ctx, a: filesystem.SetattrArgs, judge_flags: bool) Error!filesystem.Attr {
            // Every mutation of a virtual inode refuses (EACCES, the
            // reference's class for a setattr on a control file).
            if (virtual_inodes.isVirtualIno(a.ino)) return error.AccessDenied;
            const local = try localOf(a.ino);
            var sz_sg: ScopedLocalGuard(op_guard.Guard) = .{ .io = self.io };
            defer sz_sg.deinit();
            if (a.attr.size != null and c.needsLocalOpGuard() and !self.foreignSlot(a.ino)) {
                if (self.op_guards) |guards| sz_sg.bind(c, guards.acquire(self.io, a.ino, .exclusive));
            }
            if (self.foreignSlot(a.ino)) {
                if (c.served) return error.SlotMoved;
                c.releaseOpGuard();
                // A foreign-slot file: ONE shipped verb to its holder
                // (charter §5.5 "Record-level mutations of a foreign-slot
                // file"); the reply is the holder's folded record.
                if (judge_flags) try refuseSetattr(try self.flagsRecordOf(a.ino), a.attr);
                const req = a.attr.toEconomy();
                // This writer's custody of the file lands (and its barrier
                // runs) before the holder's size path reads the layout
                // (§AL.6): the holder cannot land another member's RAM.
                if (req.size != null and self.data.hasVolumes()) {
                    self.data.flushCustody(self.io, local);
                    try self.data.barrierData(self.io, &.{local});
                }
                const rep = try self.shipRecord(a.ino, .{ .setattr = .{ .mode = req.mode, .uid = req.uid, .gid = req.gid, .size = req.size, .atime = req.atime, .mtime = req.mtime, .ctime = req.ctime, .kill_suidgid = a.attr.kill_suidgid, .caller_root = c.uid == 0 } });
                // The holder set the size (no guard of this mount's held
                // it): the ring's high-water follows (decision 0003 §CE).
                if (req.size) |sz| if (self.ring) |r| r.sizeSet(a.ino, sz);
                return self.attrReply(a.ino, rep.inode orelse return error.FileNotFound, .unchecked);
            }
            var after: AfterCommit = .{};
            defer self.dropAfter(&after);
            var old_size: u64 = 0;
            var kind: layout.Kind = .inline_;
            var layout_lock: ?Data.LayoutGuard = null;
            errdefer if (layout_lock) |g| g.release(self.io);
            const has_owner_change = a.attr.uid != null or a.attr.gid != null;
            var xfer_res: quota_qsd.QuotaTransferReservation = .noop;
            errdefer xfer_res.release();
            if (a.attr.size) |sz| {
                const probe = try self.readHeld(local);
                // The flag law BEFORE the size path's side effects (its
                // zeros, its custody settle).
                if (judge_flags) try refuseSetattr(probe, a.attr);
                if (!(probe.mode & S.IFMT == S.IFREG)) return error.InvalidArgument;
                const rec = try self.readLayout(local);
                kind = kindOf(rec);
                self.freeLayout(rec);
                // A striped grow's extension law (decision 0003 §AL): the
                // mapped EOF block's gap is written as zeros here, so the
                // custody flush below lands it BEFORE the size commits — a
                // kill leaves the old size or the zeros, never the bytes the
                // block held past EOF.
                const base = self.claimedSize(local, probe);
                if (kind == .striped and sz > base) self.data.zeroExtension(self.io, local, base, sz) catch |e| return writeError(e);
                // Under the lifecycle's exclusive guard: the custody lands
                // before the clip (the layout read below is then the truth).
                self.settleCustody(local, kind);
                // A parked claim's bytes just landed: their barrier runs
                // before the truncate's tx journals the size it starts from
                // (§AL.5).
                if (kind == .striped and self.pending.claimOf(local) != 0) try self.data.barrierData(self.io, &.{local});
            } else if (has_owner_change and self.quotaEnforced()) {
                const probe = try self.readHeld(local);
                if (judge_flags) try refuseSetattr(probe, a.attr);
                if (probe.mode & S.IFMT == S.IFREG and self.data.hasVolumes()) {
                    const rec = try self.readLayout(local);
                    kind = kindOf(rec);
                    self.freeLayout(rec);
                    self.settleCustody(local, kind);
                }
            }
            // Reserve ownership-transfer quota strictly BEFORE `(3.7)` and `(4a)`.
            if (has_owner_change and self.quotaEnforced()) {
                const pre_v = try self.readHeld(local);
                const old_trip: quota_types.QuotaTriplet = .{ .uid = pre_v.uid, .gid = pre_v.gid, .projid = pre_v.projid };
                const new_trip: quota_types.QuotaTriplet = .{
                    .uid = a.attr.uid orelse pre_v.uid,
                    .gid = a.attr.gid orelse pre_v.gid,
                    .projid = pre_v.projid,
                };
                xfer_res = try self.reserveTransferQuota(old_trip, new_trip, c.uid, pre_v.alloc_bytes);
            }
            if (a.attr.size != null or xfer_res.active) {
                // (3.7) before the 4a set, held across the commit (module doc).
                layout_lock = self.data.lockLayout(self.io, local);
            }
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var stored = try self.readHeld(local);
            // The flag law on the record in hand (the size path judged
            // its probe above, before its side effects).
            if (judge_flags and a.attr.size == null) try refuseSetattr(stored, a.attr);
            const old_alloc_before_trunc = stored.alloc_bytes;
            const old_trip_stored: quota_types.QuotaTriplet = .{ .uid = stored.uid, .gid = stored.gid, .projid = stored.projid };
            var trunc_alloc: ?u64 = null;
            if (a.attr.size) |sz| {
                // The size epoch moves BEFORE the clip, under the guards:
                // a write whose bytes landed before this moment claims no
                // size past it; a write-back unit formed before it merges
                // nothing at or past the new end (`DataPlane.noteSizeSet`).
                try self.noteSizeSet(local, sz);
                stored.size = self.claimedSize(local, stored);
                old_size = stored.size;
                try self.stageTruncate(c, t, local, stored, sz, &after, &trunc_alloc);
            }
            // Under (3.7) still: a re-stage the commit never names is undone.
            errdefer self.restoreStaged(&after);
            var req = a.attr.toEconomy();
            req.alloc_bytes = trunc_alloc;
            // chmod never changes the type: the S_IFMT bits are the record's.
            if (req.mode) |m| req.mode = (stored.mode & S.IFMT) | (m & ~@as(u32, S.IFMT));
            var out = try economy.stageSetattr(t, &self.pending, local, stored, req, now());
            if (out.verdict == .absorbed) {
                t_owned = false;
                self.store.abandon(t);
                self.restoreStaged(&after);
                xfer_res.release();
                if (layout_lock) |g| g.release(self.io);
                layout_lock = null;
                return self.attrReply(a.ino, out.value, .unchecked);
            }
            if (a.attr.kill_suidgid) {
                var v = out.value;
                try self.killpriv(t, local, &v);
                if (v.mode != out.value.mode) {
                    out.value = v;
                    try t.stageDelta(key.TREE_INODES, &key.inodeKey(local), .{ .mask = record.DELTA_MODE, .fields = .{ .mode = v.mode } });
                }
            }
            var trunc_credit_bytes: u64 = 0;
            if (trunc_alloc) |na| if (na < old_alloc_before_trunc) {
                trunc_credit_bytes = old_alloc_before_trunc - na;
                if (self.qsd) |q| try q.stageCredit(old_trip_stored, trunc_credit_bytes, 0, t);
            };
            if (xfer_res.active) {
                xfer_res.alloc_bytes = trunc_alloc orelse old_alloc_before_trunc;
                try xfer_res.stage(t);
            }
            self.holdAfter(&after);
            t_owned = false;
            const clip = if (a.attr.size) |sz| self.pending.clipClaim(local, sz) else null;
            self.commit(c, t) catch |e| {
                if (clip) |cl| _ = try self.pending.parkClaim(local, cl.before);
                return e;
            };
            if (trunc_credit_bytes != 0) if (self.qsd) |q| q.credit(old_trip_stored, trunc_credit_bytes, 0, null) catch {};
            xfer_res.finish();
            if (layout_lock) |g| g.release(self.io);
            layout_lock = null;
            if (a.attr.size == null) {
                _ = self.pending.retire(local);
            } else if (clip) |cl| _ = self.pending.retireIfStill(local, cl.after);
            if (a.attr.size != null) {
                self.afterCommit(&after);
            }
            return self.attrReply(a.ino, out.value, .unchecked);
        }

        // ---- fallocate (charter §6.6; decision 0003 §BH) ----

        /// fallocate(2)'s mode bits (`include/uapi/linux/falloc.h`).
        pub const FALLOC = struct {
            pub const KEEP_SIZE: u32 = 0x01;
            pub const PUNCH_HOLE: u32 = 0x02;
            pub const NO_HIDE_STALE: u32 = 0x04;
            pub const COLLAPSE_RANGE: u32 = 0x08;
            pub const ZERO_RANGE: u32 = 0x10;
            pub const INSERT_RANGE: u32 = 0x20;
            pub const UNSHARE_RANGE: u32 = 0x40;
            /// The modes this filesystem serves; any other bit is EOPNOTSUPP
            /// (`NO_HIDE_STALE` among them: the VFS refuses it the same way).
            pub const SERVED: u32 = KEEP_SIZE | PUNCH_HOLE | COLLAPSE_RANGE | ZERO_RANGE | INSERT_RANGE | UNSHARE_RANGE;
        };

        /// THE LAW PER MODE (charter §6.6), under the lifecycle's EXCLUSIVE
        /// level-1 guard (taker list: "FALLOCATE": a layout change, as a
        /// truncate):
        ///
        /// - mode 0 / `KEEP_SIZE` / `UNSHARE_RANGE` (allocate): `[off, end)`
        ///   is RESERVED — every striped block of the range the map does not
        ///   bind is minted and bound UNWRITTEN (`Data.reserveBlocks`: a
        ///   durable reference, charged to the volume, no device byte; a
        ///   1 GiB fallocate is 256 mints and one publish), so a later write
        ///   inside it lands in place and cannot ENOSPC; reads serve zeros.
        ///   An inline range reserves nothing (the record IS the storage); a
        ///   staged or packed file promotes to striped first (its image on
        ///   its own block, as a write past its arm does). Without
        ///   `KEEP_SIZE` the size rises to `end` under the size epoch
        ///   through the truncate-up path (the extension law's zeros on a
        ///   mapped EOF block, mtime/ctime stamped). No reflink is exposed,
        ///   so `UNSHARE_RANGE` adds nothing to allocate.
        /// - `PUNCH_HOLE | KEEP_SIZE`: `[off, min(end, size))` reads zeros
        ///   and returns its space — the write custody settled first, the
        ///   whole blocks inside leave the map and are freed (`Data.
        ///   punchBlocks`, `df` sees them back), a partial head or tail
        ///   inside a WRITTEN block is zeroed through the write admission
        ///   (in place when W1 admits it); an inline file's record is
        ///   rewritten with zeros, a staged or packed image re-staged with
        ///   them. The size never moves.
        /// - `ZERO_RANGE` (± `KEEP_SIZE`): zeros without returning space —
        ///   the partial edges as the punch's, every whole block of the range
        ///   flipped to its UNWRITTEN twin or reserved fresh (the same
        ///   `reserveBlocks`, zeroing); without `KEEP_SIZE` the size rises
        ///   as allocate's does.
        /// - `COLLAPSE_RANGE` / `INSERT_RANGE`: at the BLOCK grain only
        ///   (`offset` and `length` multiples of the stripe block — the
        ///   filesystem's block for fallocate(2)'s alignment law; else
        ///   EINVAL, as every extent filesystem answers a sub-block shift):
        ///   the map re-indexed in ONE transaction, the data unmoved
        ///   (`Data.shiftBlocks`), a collapse's blocks freed, then the size
        ///   commits (collapse: `end ≥ size` is EINVAL; insert: `off ≥ size`
        ///   is EINVAL, the grown size over the ceiling EFBIG). A tree-
        ///   mapped head or a shift wider than one journal entry answers
        ///   EOPNOTSUPP, counted (`layout_shift_refusals`) — the map stands.
        ///
        /// Every size-growing mode screens the u32 block ceiling (EFBIG);
        /// an immutable or append-only inode refuses EPERM (the inode-flags
        /// law, `vfs_fallocate`'s); a foreign-slot file takes the striped
        /// arm throughout (its records ship to the holder). mtime/ctime
        /// stamp when the file changed (space reserved, zeroed, freed or
        /// moved; the size), never on an idempotent re-reservation.
        pub fn fallocate(self: *Self, c: *Ctx, a: filesystem.FallocateArgs) Error!void {
            if (virtual_inodes.isVirtualIno(a.ino)) return error.AccessDenied;
            var falloc_sg: ScopedLocalGuard(op_guard.Guard) = .{ .io = self.io };
            defer falloc_sg.deinit();
            if (c.needsLocalOpGuard() and !self.foreignSlot(a.ino)) {
                if (self.op_guards) |guards| falloc_sg.bind(c, guards.acquire(self.io, a.ino, .exclusive));
            }
            if (self.foreignSlot(a.ino)) c.releaseOpGuard();
            const mode = a.mode;
            // The inode-flags law first (`inode_flags.fallocateRefused`):
            // an immutable file refuses, an append-only one admits a pure
            // preallocation alone (mode 0 or KEEP_SIZE) — EPERM,
            // `vfs_fallocate`'s own.
            try self.refuseFallocate(a.ino, mode);
            const local = try localOf(a.ino);
            if (mode & ~FALLOC.SERVED != 0) return error.NotSupported;
            if (a.length == 0) return error.InvalidArgument;
            const end = std.math.add(u64, a.offset, a.length) catch return error.FileTooBig;
            const keep = mode & FALLOC.KEEP_SIZE != 0;
            const punch = mode & FALLOC.PUNCH_HOLE != 0;
            const zero = mode & FALLOC.ZERO_RANGE != 0;
            const collapse = mode & FALLOC.COLLAPSE_RANGE != 0;
            const insert = mode & FALLOC.INSERT_RANGE != 0;
            // vfs_fallocate's combination law.
            if (punch and !keep) return error.NotSupported;
            if (punch and zero) return error.NotSupported;
            if (collapse and mode != FALLOC.COLLAPSE_RANGE) return error.InvalidArgument;
            if (insert and mode != FALLOC.INSERT_RANGE) return error.InvalidArgument;
            const probe = try self.readHeld(local);
            if (probe.mode & S.IFMT == S.IFDIR) return error.IsDir;
            if (probe.mode & S.IFMT != S.IFREG) return error.InvalidArgument;
            const grows = !keep and !punch and !collapse;
            // Every mode that names blocks up to `end` (a KEEP_SIZE
            // reservation included) screens the u32 block ceiling; a
            // volume-less set holds no block past its inline bound.
            if (!punch and !collapse and end > self.maxFileSize()) {
                fuse_write_u32_index_refused.inc();
                return error.FileTooBig;
            }
            if (!self.data.hasVolumes() and !punch and !collapse and end > self.inline_max) {
                fuse_write_no_data_volume_refused.inc();
                return error.FileTooBig;
            }
            const bs = self.block_size;
            if (collapse or insert) {
                if (a.offset % bs != 0 or a.length % bs != 0) return error.InvalidArgument;
                return self.fallocateShift(c, local, probe, a.offset, a.length, insert);
            }
            const size = self.claimedSize(local, probe);
            var changed = false;
            if (punch or zero) {
                const upto = @min(end, size);
                if (a.offset < upto) {
                    try self.fallocateZero(c, local, probe, a.offset, upto, zero, &changed);
                }
            }
            if (!punch) {
                // The reservation: allocate's whole range, ZERO_RANGE's whole
                // blocks (the in-bounds edges were zeroed above; a whole
                // block flips, a hole is reserved, nothing past EOF needs a
                // zero).
                const first_b: u64 = if (zero) (a.offset + bs - 1) / bs else a.offset / bs;
                // Exclusive: ZERO_RANGE's whole blocks lie INSIDE the range.
                const end_b: u64 = if (zero) end / bs else (end - 1) / bs + 1;
                if (first_b < end_b) {
                    if (try self.fallocateReserve(c, local, end, @intCast(first_b), @intCast(end_b - 1), zero)) changed = true;
                }
            }
            if (grows and end > size) {
                // The truncate-up path: the extension law's zeros on a
                // mapped EOF block, the size epoch, the size and the stamps
                // in ONE commit (`setattr`'s law for a size set).
                _ = try self.setattrJudged(c, .{ .ino = a.ino, .attr = .{ .size = end } }, false);
                fuse_fallocate_extends.inc();
            } else if (changed) try self.stampTimes(c, a.ino, local);
            try self.stripPrivsAfterFallocate(c, a.ino, local);
        }

        /// The setid strip of a fallocate (`economy.fallocateStripMode`):
        /// the kernel ran `file_modified` before the request and FUSE's
        /// setattr swallowed its ATTR_KILL_* under KILLPRIV_V2, so the
        /// daemon applies the rule itself from the header's caller —
        /// `capable(CAP_FSETID)` and `in_group_p` read off
        /// `/proc/<pid>/status` (`CapEff`, `Gid`, `Groups`), with the
        /// header's uid 0 / gid as the fallback when the caller is gone.
        /// Every successful fallocate, a no-op interior one included (the
        /// kernel strips before it knows). The mode set rides `setattr`
        /// (ctime; a foreign-slot file's ships); `security.capability` is
        /// the kernel's own (its `security_inode_killpriv` sends the
        /// REMOVEXATTR).
        fn stripPrivsAfterFallocate(self: *Self, c: *Ctx, global: u64, local: u64) Error!void {
            const v = try self.readInode(local);
            if (v.mode & (S.ISUID | S.ISGID) == 0) return;
            const m = callerModifier(self.io, c, v.gid);
            const stripped = economy.fallocateStripMode(v.mode, m) orelse return;
            fuse_fallocate_setid_strips.inc();
            _ = try self.setattrJudged(c, .{ .ino = global, .attr = .{ .mode = stripped } }, false);
        }

        /// The caller's standing for the setid rule: `/proc/<pid>/status`
        /// when it still names the process (CapEff bit 4 = CAP_FSETID; the
        /// effective gid and the supplementary groups), else the header's
        /// uid 0 as the capability and its gid as the one group.
        fn callerModifier(io: Io, c: *Ctx, inode_gid: u32) economy.Modifier {
            var m: economy.Modifier = .{ .cap_fsetid = c.uid == 0, .in_group = c.gid == inode_gid };
            var path_buf: [64]u8 = undefined;
            const path = std.fmt.bufPrint(&path_buf, "/proc/{d}/status", .{c.pid}) catch return m;
            var buf: [8192]u8 = undefined;
            const text = Io.Dir.cwd().readFile(io, path, &buf) catch return m;
            var it = std.mem.splitScalar(u8, text, '\n');
            while (it.next()) |line| {
                if (std.mem.startsWith(u8, line, "CapEff:")) {
                    const hex = std.mem.trim(u8, line["CapEff:".len..], " \t");
                    const caps = std.fmt.parseInt(u64, hex, 16) catch continue; // proc(5): CapEff is hex
                    m.cap_fsetid = caps & (1 << CAP_FSETID) != 0;
                } else if (std.mem.startsWith(u8, line, "Gid:")) {
                    // real, effective, saved, fs: the effective one.
                    var f = std.mem.tokenizeAny(u8, line["Gid:".len..], " \t");
                    _ = f.next();
                    const egid = std.fmt.parseInt(u32, f.next() orelse continue, 10) catch continue; // proc(5): decimal ids
                    m.in_group = egid == inode_gid;
                } else if (std.mem.startsWith(u8, line, "Groups:")) {
                    var g = std.mem.tokenizeAny(u8, line["Groups:".len..], " \t");
                    while (g.next()) |tok| {
                        const gid = std.fmt.parseInt(u32, tok, 10) catch continue; // proc(5): decimal ids
                        if (gid == inode_gid) m.in_group = true;
                    }
                }
            }
            return m;
        }

        const CAP_FSETID: u6 = 4; // linux/capability.h

        /// Allocate's reservation of `[first, last]` on a striped file (a
        /// non-striped one promotes first, unless the range lies inside the
        /// inline bound and the file is inline: the record IS the storage).
        /// True iff a block was reserved or zeroed.
        fn fallocateReserve(self: *Self, c: *Ctx, local: u64, end: u64, first: u32, last: u32, zeroing: bool) Error!bool {
            if (!self.data.hasVolumes()) return false;
            const is_foreign = self.foreignSlot(globalOf(local));
            // Pre-reserve promotion quota strictly BEFORE `(3.7)` `layout_lock`.
            var promo_qres: quota_qsd.QuotaReservation = .noop;
            defer promo_qres.release();
            if (!is_foreign and self.quotaEnforced()) {
                const pre_kind = (self.layoutKindView(local) catch null) orelse .inline_;
                if (pre_kind != .striped and !(pre_kind == .inline_ and end <= self.inline_max)) {
                    const pre_v = try self.readHeld(local);
                    const need = (if (pre_v.size > 0) self.block_size else 0) -| pre_v.alloc_bytes;
                    if (need != 0) promo_qres = try self.reserveQuota(.{ .uid = pre_v.uid, .gid = pre_v.gid, .projid = pre_v.projid }, c.uid, need, 0);
                }
            }
            var layout_lock: ?Data.LayoutGuard = self.data.lockLayout(self.io, local);
            defer self.dropLayoutLock(&layout_lock);
            const res_we: u64 = if (is_foreign) self.data.foreignWriteEpoch(local) else 0;
            const rec = try self.readLayout(local);
            defer self.freeLayout(rec);
            const kind = kindOf(rec);
            if (kind != .striped) {
                if (kind == .inline_ and end <= self.inline_max and !is_foreign) return false;
                const v = try self.readInode(local);
                _ = try self.promoteToStriped(c, local, rec, v.size, &promo_qres, res_we);
                fuse_fallocate_promotions.inc();
            }
            self.dropLayoutLock(&layout_lock);
            var reserved_holes = false;
            if (!is_foreign and self.quotaEnforced()) {
                const v_trip = try self.readHeld(local);
                try self.reserveDataHoles(local, .{ .uid = v_trip.uid, .gid = v_trip.gid, .projid = v_trip.projid }, c.uid, first, last);
                reserved_holes = true;
            }
            errdefer if (reserved_holes) self.abortDataHoles(local, first, last);
            const r = self.data.reserveBlocks(self.io, local, first, last, zeroing) catch |e| return writeError(e);
            if (reserved_holes) self.commitDataHoles(local, first, last);
            fuse_fallocate_blocks_reserved.add(r.reserved);
            fuse_fallocate_blocks_zeroed.add(r.zeroed);
            return r.reserved != 0 or r.zeroed != 0;
        }

        /// PUNCH_HOLE's and ZERO_RANGE's in-bounds range `[off, upto)` per
        /// layout kind: inline → the record's bytes zeroed in one tx;
        /// staged / packed → the image re-staged with the zeros (the
        /// truncate's re-stage); striped → the custody settled, the partial
        /// edges inside WRITTEN blocks zeroed through the write admission,
        /// and for the punch the whole blocks freed (ZERO_RANGE's whole
        /// blocks are the reservation's). A foreign-slot file takes the
        /// striped arm. `changed` is set when anything moved.
        fn fallocateZero(self: *Self, c: *Ctx, local: u64, probe: InodeValue, off: u64, upto: u64, zeroing: bool, changed: *bool) Error!void {
            const bs = self.block_size;
            const global = globalOf(local);
            var write_gate: SlotWriteGate = .{ .fs = self };
            defer write_gate.release();
            if (!self.foreignSlot(global)) write_gate = try SlotWriteGate.enter(self, global);
            var layout_lock: ?Data.LayoutGuard = if (self.data.hasVolumes()) self.data.lockLayout(self.io, local) else null;
            defer self.dropLayoutLock(&layout_lock);
            const zero_we: u64 = if (self.foreignSlot(globalOf(local))) self.data.foreignWriteEpoch(local) else 0;
            const rec = try self.readLayout(local);
            defer self.freeLayout(rec);
            var kind = kindOf(rec);
            if (kind != .striped and self.data.hasVolumes() and self.foreignSlot(globalOf(local))) {
                var noop_qres: quota_qsd.QuotaReservation = .noop;
                _ = try self.promoteToStriped(c, local, rec, probe.size, &noop_qres, zero_we);
                fuse_fallocate_promotions.inc();
                kind = .striped;
            }
            switch (kind) {
                .inline_ => {
                    const r = rec orelse return; // never written: zeros already
                    const data_end = @min(upto, r.layout.data.len);
                    if (off >= data_end) return;
                    const buf = try self.gpa.dupe(u8, r.layout.data);
                    defer self.gpa.free(buf);
                    @memset(buf[@intCast(off)..@intCast(data_end)], 0);
                    const t = try self.beginExclusive(local, @src());
                    var t_owned = true;
                    errdefer if (t_owned) self.store.abandon(t);
                    try self.publish(t, local, rec, Layout.inlineData(r.layout.size, buf), &.{});
                    t_owned = false;
                    try self.commit(c, t);
                    changed.* = true;
                },
                .staged, .packed_ => {
                    const r = rec.?;
                    var after: AfterCommit = .{};
                    defer self.dropAfter(&after);
                    const image_len = @max(probe.size, @as(u64, if (r.layout.durableCopy()) |m| m.len else 0));
                    const buf = try self.gpa.alloc(u8, @intCast(layout.ceilGrain(@max(image_len, 1))));
                    defer self.gpa.free(buf);
                    const got = try self.residentImage(local, rec, buf);
                    const data_end = @min(upto, got);
                    if (off >= data_end) return;
                    // The pre-op image is the failed commit's restore (a
                    // staged record's), or nothing (a packed file's).
                    const orig: ?[]u8 = if (kind == .staged) try self.gpa.dupe(u8, buf[0..got]) else null;
                    var orig_owned = true;
                    defer if (orig_owned) if (orig) |o| self.gpa.free(o);
                    @memset(buf[@intCast(off)..@intCast(data_end)], 0);
                    const k = stagingKeyOf(local, r.layout);
                    _ = try self.data.stageImage(k, buf[0..got], .none);
                    after.restore = .{ .key = k, .alloc = orig, .len = got };
                    orig_owned = false;
                    errdefer self.restoreStaged(&after);
                    const t = try self.beginExclusive(local, @src());
                    var t_owned = true;
                    errdefer if (t_owned) self.store.abandon(t);
                    try self.publish(t, local, rec, Layout.staged(r.layout.size, r.layout.file_id, null), &.{});
                    if (r.layout.durableCopy()) |m| after.push(0, m);
                    self.holdAfter(&after);
                    t_owned = false;
                    try self.commit(c, t);
                    self.afterCommit(&after);
                    fuse_truncate_restages.inc();
                    changed.* = true;
                },
                .striped => {
                    self.dropLayoutLock(&layout_lock);
                    // The custody lands first: the whole blocks the punch
                    // frees and the edges it zeroes are the map's truth, not
                    // a parked buffer's (§AL's settle, as the truncate's).
                    self.settleCustody(local, .striped);
                    // The size the edges' zero writes carry is read AFTER
                    // the settle, off the record as it stands: the settle
                    // (or the times drain racing it) journals the parked
                    // size claim and retires it, so the entry probe plus
                    // the claim it saw is stale by exactly that claim — and
                    // a write carrying a size below its offset runs the
                    // extension law, which zeroed [durable size, edge) of
                    // real data (fsx on generic/127: zeros from the last
                    // truncate's size to the punch's edge).
                    const size = self.claimedSize(local, try self.readInode(local));
                    const plan = RangeTiling.of(off, upto, bs);
                    if (plan.head) |e| try self.zeroEdge(local, e.from, e.to, size, changed);
                    if (plan.tail) |e| try self.zeroEdge(local, e.from, e.to, size, changed);
                    if (!zeroing and plan.first_whole < plan.end_whole) {
                        const freed = try self.data.punchBlocks(self.io, local, @intCast(plan.first_whole), @intCast(plan.end_whole - 1));
                        fuse_fallocate_blocks_punched.add(freed);
                        if (freed != 0) changed.* = true;
                    }
                },
            }
        }

        /// A partial edge's zeros inside a WRITTEN block through the write
        /// admission; a hole's or a reservation's reads zeros already.
        fn zeroEdge(self: *Self, local: u64, from: u64, to: u64, size: u64, changed: *bool) Error!void {
            if (to <= from) return;
            if (self.data.boundAt(local, @intCast(from / self.block_size)) != .written) return;
            self.data.zeroRange(self.io, local, from, to - from, size) catch |e| return writeError(e);
            fuse_fallocate_edge_zero_bytes.add(to - from);
            changed.* = true;
        }

        /// COLLAPSE_RANGE / INSERT_RANGE: the striped map's shift (a
        /// non-striped file promotes first), then the size commit under
        /// the size epoch with the stamps.
        fn fallocateShift(self: *Self, c: *Ctx, local: u64, probe: InodeValue, off: u64, len: u64, insert: bool) Error!void {
            const bs = self.block_size;
            const size = self.claimedSize(local, probe);
            if (insert) {
                if (off >= size) return error.InvalidArgument;
                const grown = std.math.add(u64, size, len) catch return error.FileTooBig;
                if (grown > self.maxFileSize()) {
                    fuse_write_u32_index_refused.inc();
                    return error.FileTooBig;
                }
            } else if (off + len >= size) return error.InvalidArgument;
            if (!self.data.hasVolumes()) {
                fuse_fallocate_shift_refusals.inc();
                return error.NotSupported;
            }
            {
                var promo_qres: quota_qsd.QuotaReservation = .noop;
                defer promo_qres.release();
                if (!self.foreignSlot(globalOf(local)) and self.quotaEnforced()) {
                    const pre_kind = (self.layoutKindView(local) catch null) orelse .inline_;
                    if (pre_kind != .striped) {
                        const need = (if (probe.size > 0) self.block_size else 0) -| probe.alloc_bytes;
                        if (need != 0) promo_qres = try self.reserveQuota(.{ .uid = probe.uid, .gid = probe.gid, .projid = probe.projid }, c.uid, need, 0);
                    }
                }
                var layout_lock: ?Data.LayoutGuard = self.data.lockLayout(self.io, local);
                defer self.dropLayoutLock(&layout_lock);
                const shift_we: u64 = if (self.foreignSlot(globalOf(local))) self.data.foreignWriteEpoch(local) else 0;
                const rec = try self.readLayout(local);
                defer self.freeLayout(rec);
                if (kindOf(rec) != .striped) {
                    _ = try self.promoteToStriped(c, local, rec, probe.size, &promo_qres, shift_we);
                    fuse_fallocate_promotions.inc();
                }
            }
            // Every custody lands: the map the shift re-indexes is whole.
            self.settleCustody(local, .striped);
            try self.data.barrierData(self.io, &.{local});
            const freed = self.data.shiftBlocks(self.io, local, .{ .at = @intCast(off / bs), .blocks = @intCast(len / bs), .dir = if (insert) .insert else .collapse }) catch |e| return switch (e) {
                error.Unsupported => blk: {
                    fuse_fallocate_shift_refusals.inc();
                    break :blk error.NotSupported;
                },
                else => |x| x,
            };
            fuse_fallocate_blocks_punched.add(freed);
            fuse_fallocate_shifts.inc();
            const new_size = if (insert) size + len else size - len;
            try self.commitSize(c, local, new_size);
        }

        /// A size set that owes the data plane nothing (the shift moved the
        /// map): the size epoch bumps under the guards, the inode's size
        /// and stamps commit in ONE record, the parked claim retires
        /// (`setattr`'s tail without the truncate's clip and the extension
        /// law — a shift's bytes past its new EOF are the moved blocks' own).
        fn commitSize(self: *Self, c: *Ctx, local: u64, new_size: u64) Error!void {
            if (self.foreignSlot(globalOf(local))) {
                const stamp = now();
                _ = try self.shipRecord(globalOf(local), .{ .setattr = .{ .mode = null, .uid = null, .gid = null, .size = new_size, .atime = null, .mtime = stamp, .ctime = stamp } });
                return;
            }
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            try self.noteSizeSet(local, new_size);
            var stored = try self.readInode(local);
            stored.size = self.claimedSize(local, stored);
            const stamp = now();
            const out = try economy.stageSetattr(t, &self.pending, local, stored, .{ .size = new_size, .mtime = stamp, .ctime = stamp }, stamp);
            if (out.verdict == .absorbed) {
                t_owned = false;
                self.store.abandon(t);
                return;
            }
            t_owned = false;
            const clip = self.pending.clipClaim(local, new_size);
            self.commit(c, t) catch |e| {
                if (clip) |cl| _ = try self.pending.parkClaim(local, cl.before);
                return e;
            };
            if (clip) |cl| _ = self.pending.retireIfStill(local, cl.after);
        }

        /// mtime/ctime of a fallocate that changed the file without moving
        /// its size: a size-less SETATTR of the stamps (the economy's
        /// absorber keeps an echo out; a foreign-slot file's ships).
        fn stampTimes(self: *Self, c: *Ctx, global: u64, local: u64) Error!void {
            _ = local;
            const stamp = now();
            _ = try self.setattrJudged(c, .{ .ino = global, .attr = .{ .mtime = stamp, .ctime = stamp } }, false);
        }

        pub fn readlink(self: *Self, c: *Ctx, a: filesystem.ReadlinkArgs) Error!filesystem.Data {
            const local = try localOf(a.ino);
            var v = try self.readHeld(local);
            if (v.mode & S.IFMT != S.IFLNK) return error.InvalidArgument;
            _ = self.touchAtime(local, &v);
            const target = (try self.xattrValue(local, economy.SYMLINK_XATTR)) orelse return error.InputOutput;
            defer self.gpa.free(target);
            if (target.len > c.window.len) return error.NameTooLong;
            @memcpy(c.window[0..target.len], target);
            return .{ .len = target.len };
        }

        /// create/mkdir/mknod/symlink share the parent-side protocol: the
        /// parent guard as the child's type demands + the D-guard, the
        /// parent read and the EEXIST probe under them, ONE entry.
        const NewChild = struct { mode: u32, rdev: u32 = 0, target: ?[]const u8 = null };

        /// The striped prelude: a striped parent's new name keys the
        /// STRIPE (`hash54 % K`), the `..` memo keeps the directory.
        fn createChild(self: *Self, c: *Ctx, parent_global: u64, name: []const u8, child: NewChild) Error!filesystem.Entry {
            try checkMutableName(parent_global, name);
            if (try self.resumeOpen(c)) |_| return self.ownCreate(c.move.?.subject orelse return error.InputOutput, parent_global);
            const key_parent = try self.insertParentOf(parent_global, name);
            return self.createChildAt(c, key_parent, parent_global, name, child);
        }

        fn createChildAt(self: *Self, c: *Ctx, parent_global: u64, logical_parent: u64, name: []const u8, child: NewChild) Error!filesystem.Entry {
            const is_dir = economy.isDirMode(child.mode);
            const parent = try localOf(parent_global);
            // A directory's depth (charter §5.4; decision 0003 §BZ) decides
            // its member, so a set that CAN spread learns it before the
            // mint (the memo, else the logical parent's record); any other
            // set reads nothing here — the record's byte comes off the
            // guarded parent read below (`recordDepth`).
            const may_spread = is_dir and self.store.dirsMaySpread();
            const place: dir_place.Dir = if (may_spread) try self.childDirPlace(logical_parent) else .{ .depth = 0 };
            const depth = place.depth;
            const kind: dir_place.Child = if (!is_dir) .file else .{ .dir = if (may_spread) place else .{ .depth = dir_place.SATURATED } };
            // The mint first: the child's home decides the arm (a foreign
            // parent or a rotor on another member ⇒ ONE intent). A re-issue
            // reuses the ino its first attempt minted (decision 0003 §X.2).
            const reused: ?u64 = if (c.move) |m| m.subject else null;
            const local = if (reused) |g| try localOf(g) else self.store.allocateIno(parent, false, try self.gatherOptIn(parent), c.pid, kind) catch |e| return storeErr(e);
            const global = globalOf(local);
            noteSubjects(c, global, null);
            if (self.needsIntent(&.{ parent_global, global })) return self.xvCreate(c, parent_global, logical_parent, name, child, local, global, depth, reused != null);
            var attempts: u32 = 0;
            while (true) : (attempts += 1) {
                // Reserve `(0, 1)` inode quota strictly BEFORE taking `(4a)` guards.
                var qres: quota_qsd.QuotaReservation = .noop;
                errdefer qres.release();
                if (self.quotaEnforced()) {
                    const pv0 = try self.readDir(parent);
                    const log_pv0 = try self.logicalParentOf(parent_global, logical_parent, pv0);
                    const gid0: u32 = if (pv0.mode & S.ISGID != 0) pv0.gid else c.gid;
                    const proj0 = inheritedProject(log_pv0, is_dir).projid;
                    qres = try self.reserveQuota(.{ .uid = c.uid, .gid = gid0, .projid = proj0 }, c.uid, 0, 1);
                }
                var plan: economy.GuardPlan = .{};
                plan.inode_reqs[0] = .{ .ino = parent, .mode = if (is_dir) .exclusive else .shared };
                plan.inode_len = 1;
                plan.dentry_reqs[0] = .{ .parent = parent, .name = name, .mode = .exclusive };
                plan.dentry_len = 1;
                const held = try self.lockPlan(&plan);
                const t = try self.beginWith(held, @src());
                var t_owned = true;
                errdefer if (t_owned) self.store.abandon(t);
                const pv = try self.readDir(parent);
                // An immutable directory takes no entry (`may_create`): the key
                // parent's record is in hand; a striped directory's own too.
                try refuseCreateIn(pv);
                try self.refuseLogicalParent(parent_global, logical_parent, false);
                var chain: ChainBuf = .{ .gpa = self.gpa };
                defer chain.deinit();
                var kvs: std.ArrayList(tree.KeyValue) = .empty;
                defer tree.deinitKeyValues(self.gpa, &kvs);
                if (try self.scanChain(parent, name, &chain, &kvs)) |f| {
                    t_owned = false;
                    self.store.abandon(t);
                    qres.release();
                    if (isOwnChild(c, f.global)) return self.ownCreate(f.global, logical_parent);
                    return error.PathAlreadyExists;
                }
                const stamp = now();
                const rec_depth: u8 = if (is_dir) try self.recordDepth(depth, parent_global, logical_parent, pv) else 0;
                const log_pv = try self.logicalParentOf(parent_global, logical_parent, pv);
                const proj = inheritedProject(log_pv, is_dir);
                const actual_gid: u32 = if (pv.mode & S.ISGID != 0) pv.gid else c.gid;
                const max_parent_race_retries: u32 = 4; // bounded retry on concurrent parent chgrp/chproj
                if (qres.active and (actual_gid != qres.triplet.gid or proj.projid != qres.triplet.projid) and attempts < max_parent_race_retries) {
                    t_owned = false;
                    self.store.abandon(t);
                    qres.release();
                    continue;
                }
                const out = if (child.target) |target|
                    economy.stageSymlink(t, .{ .name_key = self.store.nameKey(), .now = stamp, .parent = parent, .parent_value = pv, .name = name, .uid = c.uid, .gid = c.gid, .local_ino = local, .global_ino = global, .target = target, .chain = chain.slice(), .park_parent_times = self.times_park, .projid = proj.projid }) catch |e| return switch (e) {
                        error.SymlinkTargetTooLong, error.NameTooLong => error.NameTooLong,
                        error.DentryChainOverflow => error.NoSpaceLeft,
                        error.OutOfMemory => error.OutOfMemory,
                    }
                else
                    economy.stageCreate(t, .{ .name_key = self.store.nameKey(), .now = stamp, .parent = parent, .parent_value = pv, .name = name, .mode = child.mode, .uid = c.uid, .gid = c.gid, .rdev = child.rdev, .local_ino = local, .global_ino = global, .chain = chain.slice(), .park_parent_times = self.times_park, .flags2 = InodeValue.flags2ForDepth(rec_depth), .projid = proj.projid, .projinherit = proj.projinherit }) catch |e| return switch (e) {
                        error.NameTooLong => error.NameTooLong,
                        error.DentryChainOverflow => error.NoSpaceLeft,
                        error.OutOfMemory => error.OutOfMemory,
                    };
                if (out.parent == .parked_times) try self.parkParentTimes(parent, stamp);
                // A directory's durable parent rides its own create (one record
                // under the fresh ino's keys: the same leaf as its inode).
                if (is_dir) try self.stageParentRecord(t, local, logical_parent, true);
                try qres.stage(0, 1, t);
                t_owned = false;
                self.commit(c, t) catch |e| {
                    if (self.redispatches(e)) {
                        qres.release();
                        return self.xvCreate(c, parent_global, logical_parent, name, child, local, global, depth, true);
                    }
                    return e;
                };
                qres.finish();
                if (self.stripes) |st| {
                    if (parent_global == logical_parent) st.noteLocalInsert(parent_global);
                }
                if (is_dir) {
                    self.rememberParent(global, logical_parent);
                    self.rememberDepth(global, rec_depth);
                }
                return self.entryOf(global, out.child);
            }
        }

        /// The depth a new directory under `logical_parent` records
        /// (`dir_place.childDepth`) and its ordinal under the parent, learned
        /// BEFORE the mint on a set that can spread: `/`'s children are
        /// depth 1, else one below the parent's own byte — off the
        /// directory memo when this daemon made or already read the parent,
        /// else its record (a token read for a foreign parent; a parent
        /// without a byte — made before the field — makes a saturated
        /// child, whose subtree stays on its member). A striped parent's
        /// depth is the directory's, never the stripe's.
        fn childDirPlace(self: *Self, logical_parent: u64) Error!dir_place.Dir {
            const is_root = logical_parent == inos.ROOT_INO;
            if (self.takeOrdinal(logical_parent)) |m| {
                fuse_dir_depth_memo_hits.inc();
                return .{ .depth = dir_place.childDepth(is_root, m.depth), .ordinal = m.placed };
            }
            fuse_dir_depth_reads.inc();
            const pv = (try self.readInodeOpt(try localOf(logical_parent))) orelse return error.FileNotFound;
            const m = self.seedOrdinal(logical_parent, pv);
            return .{ .depth = dir_place.childDepth(is_root, m.depth), .ordinal = m.placed };
        }

        /// The byte the new directory's record carries: `pre` when the
        /// mint needed it; else — a set that cannot spread — off the key
        /// parent's record already in hand (`pv`) when that is the logical
        /// parent, else the logical parent's (a striped parent: `pv` is the
        /// stripe's). The depth is recorded whatever `D` is: a later
        /// `set-dir-spread-depth` reads it.
        fn recordDepth(self: *Self, pre: u8, key_parent: u64, logical_parent: u64, pv: InodeValue) Error!u8 {
            if (pre != 0) return pre;
            if (logical_parent == inos.ROOT_INO) return dir_place.childDepth(true, 0);
            if (key_parent == logical_parent) return dir_place.childDepth(false, pv.dirDepth());
            if (self.memoDepth(logical_parent)) |d| return dir_place.childDepth(false, d);
            const lv = (try self.readInodeOpt(try localOf(logical_parent))) orelse return error.FileNotFound;
            return dir_place.childDepth(false, lv.dirDepth());
        }

        /// The cross-owner create: the EEXIST probe through the divert, the
        /// plan `[CreateInode @ the creator's rotor, InsertDentry @ the
        /// parent's holder]` as ONE intent. A symlink's target rides its
        /// own entry on the child's slot BEFORE the intent (a crash between
        /// leaves an xattr no inode owns: fsck's orphan-xattr class, never a
        /// symlink without its target).
        fn xvCreate(self: *Self, c: *Ctx, parent_global: u64, logical_parent: u64, name: []const u8, child: NewChild, local: u64, global: u64, depth: u8, is_reissue: bool) Error!filesystem.Entry {
            const parent = try localOf(parent_global);
            const foreign_parent = self.foreignSlot(parent_global);
            const striped_foreign = parent_global != logical_parent and foreign_parent;
            if (foreign_parent) self.markHotForeignDir(parent);
            // For a foreign stripe `S_k` of striped dir `D`, read `D`'s cached
            // inode (which is read-mostly once `!map.migrating` and carries the
            // true `ISGID`/`gid`/`IMMUTABLE`/`APPEND`/`projid`) rather than
            // `readDir(S_k)`, which would install a live token on `S_k` right
            // before `XvStep` recalls it. Dying-stripe refusal is enforced
            // atomically by `applier.zig` and mapped to `ENOENT` on failure.
            const pv = if (striped_foreign) try self.readDir(try localOf(logical_parent)) else try self.readDir(parent);
            if (pv.nlink == 0) return error.FileNotFound;
            try refuseCreateIn(pv);
            if (!striped_foreign) try self.refuseLogicalParent(parent_global, logical_parent, false);
            // On a first-attempt foreign create, let `XvStep(insert_dentry)`
            // enforce EEXIST atomically at the holder without installing a
            // throwaway directory token here; keep the check on re-issues so
            // `isOwnChild` recovers our own child.
            if (is_reissue or !foreign_parent) {
                if (try self.findDentry(parent, name)) |f| {
                    if (isOwnChild(c, f.global)) return self.ownCreate(f.global, logical_parent);
                    return error.PathAlreadyExists;
                }
            }
            var mode = child.mode;
            var gid = c.gid;
            if (pv.mode & S.ISGID != 0) {
                gid = pv.gid;
                if (economy.isDirMode(mode)) mode |= S.ISGID;
            }
            var size: u64 = 0;
            if (child.target) |target| {
                if (target.len > economy.SYMLINK_TARGET_MAX) return error.NameTooLong;
                size = target.len;
                const t = try self.store.begin(@src());
                var t_owned = true;
                errdefer if (t_owned) self.store.abandon(t);
                try self.stageXattrPut(t, &key.xattrKey(local, key.xattrNameHash56(economy.SYMLINK_XATTR, self.store.nameKey()), 0), economy.SYMLINK_XATTR, target);
                t.token_quiet = true;
                t_owned = false;
                try self.commit(c, t);
            }
            // A directory's durable parent the same way: its own entry on
            // the child's slot BEFORE the intent (a crash between leaves a
            // record no inode owns — fsck's orphan-xattr class — never a
            // directory without its `..`).
            if (economy.isDirMode(mode)) {
                const t = try self.store.begin(@src());
                var t_owned = true;
                errdefer if (t_owned) self.store.abandon(t);
                try self.stageParentRecord(t, local, logical_parent, true);
                t.token_quiet = true;
                t_owned = false;
                try self.commit(c, t);
            }
            const rec_depth: u8 = if (economy.isDirMode(mode)) try self.recordDepth(depth, parent_global, logical_parent, pv) else 0;
            const log_pv = if (striped_foreign) pv else try self.logicalParentOf(parent_global, logical_parent, pv);
            const proj = inheritedProject(log_pv, economy.isDirMode(mode));
            // Reserve `(0, 1)` inode quota on this creator (the child's holder)
            // before running the cross-owner intent; `xv/applier.zig` stages kind-10
            // `(0, +1)` in `.create_inode` (and `(0, -1)` in `destroyUnnamed` on rollback).
            var qres = try self.reserveQuota(.{ .uid = c.uid, .gid = gid, .projid = proj.projid }, c.uid, 0, 1);
            errdefer qres.release();
            const plan = sym_xv.steps.planCreate(.{ .parent = parent_global, .name = name, .child = global, .mode = mode, .uid = c.uid, .gid = gid, .rdev = child.rdev, .size = size, .now = now(), .flags2 = InodeValue.flags2ForDepth(rec_depth), .projid = proj.projid, .projinherit = proj.projinherit });
            const done = self.runPlan(c, &plan) catch |e| {
                if (e == error.PathAlreadyExists and striped_foreign) {
                    if (self.stripes) |st| try st.refuseDying(parent_global);
                }
                return e;
            };
            qres.finishActual(0, 1);
            if (economy.isDirMode(mode)) {
                self.rememberParent(global, logical_parent);
                self.rememberDepth(global, rec_depth);
            }
            return self.entryOf(global, done.inode(0) orelse return error.InputOutput);
        }

        pub fn symlink(self: *Self, c: *Ctx, a: filesystem.SymlinkArgs) Error!filesystem.Entry {
            return self.createChild(c, a.parent, a.name, .{ .mode = S.IFLNK | 0o777, .target = a.link });
        }

        pub fn mknod(self: *Self, c: *Ctx, a: filesystem.MknodArgs) Error!filesystem.Entry {
            // The kernel already applied the umask (DONT_MASK is not advertised).
            return self.createChild(c, a.parent, a.name, .{ .mode = a.mode, .rdev = a.rdev });
        }

        pub fn mkdir(self: *Self, c: *Ctx, a: filesystem.MkdirArgs) Error!filesystem.Entry {
            return self.createChild(c, a.parent, a.name, .{ .mode = (a.mode & ~@as(u32, S.IFMT)) | S.IFDIR });
        }

        const O_CREAT_BIT: u32 = @bitCast(linux.O{ .CREAT = true });
        const O_EXCL_BIT: u32 = @bitCast(linux.O{ .EXCL = true });

        pub fn create(self: *Self, c: *Ctx, a: filesystem.CreateArgs) Error!filesystem.Created {
            if (self.barrier_hold) |h| if (!self.barrier_hold_fired.swap(true, .monotonic)) h.fire(h.fsyncs);
            const e = self.createChild(c, a.parent, a.name, .{ .mode = (a.mode & ~@as(u32, S.IFMT)) | S.IFREG }) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    // Cross-node `open(O_CREAT)` race without `O_EXCL`: another
                    // node created the name after our kernel's negative lookup
                    // and before `FUSE_CREATE` reached the directory's holder.
                    // POSIX opens the existing regular file (and fails EISDIR
                    // on a directory).
                    if (a.flags & O_CREAT_BIT == 0 or a.flags & O_EXCL_BIT != 0) return error.PathAlreadyExists;
                    const existing = try self.lookup(c, .{ .parent = a.parent, .name = a.name });
                    if (existing.attr.mode & S.IFMT == S.IFDIR) return error.IsDir;
                    if (existing.attr.mode & S.IFMT != S.IFREG) return error.PathAlreadyExists;
                    if (a.flags & O_TRUNC != 0) {
                        var cr_sg: ScopedLocalGuard(op_guard.Guard) = .{ .io = self.io };
                        defer cr_sg.deinit();
                        if (!self.foreignSlot(existing.nodeid) and !c.holdsOpGuard()) {
                            if (self.op_guards) |guards| cr_sg.bind(c, guards.acquire(self.io, existing.nodeid, .exclusive));
                        }
                        _ = try self.open(c, .{ .ino = existing.nodeid, .flags = a.flags, .open_flags = a.open_flags });
                        const fresh = try self.lookup(c, .{ .parent = a.parent, .name = a.name });
                        return .{ .entry = fresh, .fh = self.mintFh(), .open_flags = self.openFlagsFor(existing.nodeid, a.flags) };
                    }
                    return .{ .entry = existing, .fh = self.mintFh(), .open_flags = self.openFlagsFor(existing.nodeid, a.flags) };
                },
                else => return err,
            };
            return .{ .entry = e, .fh = self.mintFh(), .open_flags = self.regularOpenFlags() };
        }

        /// unlink/rmdir: find (no guards) → lock the full set → revalidate
        /// → stage → commit. The striped prelude: a striped parent's name
        /// is re-homed into its stripe first and the stripe is the key
        /// parent; the rmdir of a STRIPED directory is ONE intent over it
        /// and every stripe (`Stripes.rmdir`).
        fn removeChild(self: *Self, c: *Ctx, logical_parent: u64, name: []const u8, want_dir: bool) Error!void {
            try checkMutableName(logical_parent, name);
            if (try self.resumeOpen(c)) |_| {
                if (want_dir) if (c.move.?.subject) |child| self.forgetParent(child);
                return;
            }
            const parent_global = try self.mutationParentOf(logical_parent, name);
            const parent = try localOf(parent_global);
            const probe = (try self.findDentry(parent, name)) orelse return error.FileNotFound;
            if (want_dir and !probe.isDir()) return error.NotDir;
            if (!want_dir and probe.isDir()) return error.IsDir;
            if (want_dir) if (self.stripes) |st| if (try st.victimMapOf(probe.global) != null) {
                // `may_delete` for the striped rmdir (its own intent below).
                try refuseRemoveFrom(try self.flagsRecordOf(parent_global));
                try self.refuseLogicalParent(parent_global, logical_parent, true);
                try refuseRestricted(try self.flagsRecordOf(probe.global));
                c.stage(.meta_backend_start);
                defer c.stage(.meta_backend_done);
                try st.rmdir(parent_global, name, probe.global);
                self.forgetParent(probe.global);
                return;
            };
            if (self.needsIntent(&.{ parent_global, probe.global })) return self.xvRemove(c, parent_global, logical_parent, name, probe, want_dir);
            var plan: economy.GuardPlan = .{};
            const shared = economy.unlinkParentShared(want_dir, parent, probe.local);
            plan.inode_reqs[0] = .{ .ino = parent, .mode = if (shared) .shared else .exclusive };
            plan.inode_reqs[1] = .{ .ino = probe.local, .mode = .exclusive };
            plan.inode_len = 2;
            plan.dentry_reqs[0] = .{ .parent = parent, .name = name, .mode = .exclusive };
            plan.dentry_len = 1;
            const held = try self.lockPlan(&plan);
            const t = try self.beginWith(held, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            // Revalidate under the guards: the same name still names the same child.
            const found = (try self.findDentry(parent, name)) orelse return error.FileNotFound;
            if (found.global != probe.global) return error.FileNotFound;
            const cv = try self.readInode(found.local);
            const pv: ?InodeValue = if (shared) null else try self.readDir(parent);
            // `may_delete` (before the ENOTEMPTY probe, as the kernel's
            // order): an immutable or append-only victim stays; an
            // immutable or append-only directory gives no entry up (the
            // parked-times arm reads the parent's flags alone).
            try refuseRestricted(cv);
            try refuseRemoveFrom(pv orelse try self.flagsRecordOf(parent_global));
            try self.refuseLogicalParent(parent_global, logical_parent, true);
            if (want_dir and try self.dirHasEntries(found.local)) return error.DirectoryNotEmpty;
            const req: economy.Unlink = .{ .now = now(), .parent = parent, .name = name, .pos = found.pos, .child = found.local, .child_value = cv, .is_dir = want_dir, .parent_value = pv, .park_parent_times = self.times_park };
            const out = if (want_dir) try economy.stageRmdir(t, req) else try economy.stageUnlink(t, req);
            if (out.parent == .parked_times) try self.parkParentTimes(parent, req.now);
            t_owned = false;
            self.commit(c, t) catch |e| {
                if (self.redispatches(e)) return self.xvRemove(c, parent_global, logical_parent, name, found, want_dir);
                return e;
            };
            if (want_dir) self.forgetParent(found.global);
        }

        /// The cross-owner unlink/rmdir: the name FIRST, the count second
        /// (its witness at the child's holder); a child with NO record is
        /// the dangling arm (the name goes alone, loud).
        fn xvRemove(self: *Self, c: *Ctx, parent_global: u64, logical_parent: u64, name: []const u8, found: Found, want_dir: bool) Error!void {
            if (self.foreignSlot(parent_global)) self.markHotForeignDir(try localOf(parent_global));
            const cv = try self.readInodeOpt(found.local);
            if (cv == null) sym_xv.ops.stats.xv_cross_owner_dangling_names.fire("a name whose child has no record at its holder");
            if (cv) |v| try refuseRestricted(v);
            try refuseRemoveFrom(try self.flagsRecordOf(parent_global));
            try self.refuseLogicalParent(parent_global, logical_parent, true);
            if (want_dir and try self.dirHasEntriesAt(found)) return error.DirectoryNotEmpty;
            const plan = sym_xv.steps.planUnlink(.{ .parent = parent_global, .name = name, .child = found.global, .child_value = cv, .is_dir = want_dir, .now = now() });
            noteSubjects(c, found.global, null);
            _ = try self.runPlan(c, &plan);
            if (want_dir) self.forgetParent(found.global);
        }

        pub fn unlink(self: *Self, c: *Ctx, a: filesystem.UnlinkArgs) Error!void {
            return self.removeChild(c, a.parent, a.name, false);
        }

        pub fn rmdir(self: *Self, c: *Ctx, a: filesystem.UnlinkArgs) Error!void {
            return self.removeChild(c, a.parent, a.name, true);
        }

        /// The striped prelude: each side's name keys ITS stripe (the
        /// source re-homed first; the destination screened over `D`'s own
        /// tree and re-homed when it exists there) — a rename within one
        /// striped directory across two stripes is the ordinary two-parent
        /// rename, cross-owner when the stripes' holders differ. The
        /// LOGICAL parents stay the `..` memo's and the ancestry walk's.
        pub fn rename(self: *Self, c: *Ctx, a0: filesystem.RenameArgs) Error!void {
            try checkMutableName(a0.parent, a0.name);
            try checkMutableName(a0.newparent, a0.newname);
            if (try self.resumeOpen(c)) |_| return self.ownRename(c, a0);
            var a = a0;
            a.parent = try self.mutationParentOf(a0.parent, a0.name);
            a.newparent = try self.mutationParentOf(a0.newparent, a0.newname);
            return self.renameKeyed(c, a, .{ .old = a0.parent, .new = a0.newparent });
        }

        /// The logical (`..`) parents of a rename whose key parents may be
        /// stripes.
        const LogicalParents = struct { old: u64, new: u64 };

        fn renameKeyed(self: *Self, c: *Ctx, a: filesystem.RenameArgs, logical: LogicalParents) Error!void {
            const flags: economy.RenameFlags = .{ .noreplace = a.flags & RENAME_NOREPLACE != 0, .exchange = a.flags & RENAME_EXCHANGE != 0 };
            const whiteout = a.flags & RENAME_WHITEOUT != 0;
            if (a.flags & ~@as(u32, RENAME_NOREPLACE | RENAME_EXCHANGE | RENAME_WHITEOUT) != 0) return error.InvalidArgument;
            if ((flags.noreplace and flags.exchange) or (whiteout and flags.exchange)) return error.InvalidArgument;
            const old_parent = try localOf(a.parent);
            const new_parent = try localOf(a.newparent);
            // Phase 1: discover both ends without guards.
            const old0 = (try self.findDentry(old_parent, a.name)) orelse return error.FileNotFound;
            const new0 = try self.findDentry(new_parent, a.newname);
            if (flags.exchange and new0 == null) return error.FileNotFound;
            {
                var homes: [4]u64 = .{ a.parent, a.newparent, old0.global, 0 };
                var n: usize = 3;
                if (new0) |d| {
                    homes[3] = d.global;
                    n = 4;
                }
                if (self.needsIntent(homes[0..n])) return self.xvRename(c, a, logical, flags, whiteout, old0, new0);
            }
            // Pre-reserve `(0, 1)` for `RENAME_WHITEOUT` strictly BEFORE `(4a)` guards.
            var wo_qres: quota_qsd.QuotaReservation = .noop;
            errdefer wo_qres.release();
            if (whiteout and self.quotaEnforced()) {
                const old_pv0 = try self.readDir(old_parent);
                const old_log0 = try self.logicalParentOf(a.parent, logical.old, old_pv0);
                const wo_proj0 = inheritedProject(old_log0, false).projid;
                wo_qres = try self.reserveQuota(.{ .uid = 0, .gid = 0, .projid = wo_proj0 }, c.uid, 0, 1);
            }
            // The conservative set: both parents exclusive (≥ what the
            // staged records require), both inodes, both names.
            var plan: economy.GuardPlan = .{};
            plan.inode_reqs[0] = .{ .ino = old_parent, .mode = .exclusive };
            plan.inode_reqs[1] = .{ .ino = new_parent, .mode = .exclusive };
            plan.inode_reqs[2] = .{ .ino = old0.local, .mode = .exclusive };
            plan.inode_len = 3;
            if (new0) |n| {
                plan.inode_reqs[3] = .{ .ino = n.local, .mode = .exclusive };
                plan.inode_len = 4;
            }
            plan.dentry_reqs[0] = .{ .parent = old_parent, .name = a.name, .mode = .exclusive };
            plan.dentry_reqs[1] = .{ .parent = new_parent, .name = a.newname, .mode = .exclusive };
            plan.dentry_len = 2;
            const held = try self.lockPlan(&plan);
            const t = try self.beginWith(held, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            // Phase 2: revalidate and read under the guards.
            var old_chain: ChainBuf = .{ .gpa = self.gpa };
            defer old_chain.deinit();
            var old_kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &old_kvs);
            const old = (try self.scanChain(old_parent, a.name, &old_chain, &old_kvs)) orelse return error.FileNotFound;
            if (old.global != old0.global) return error.FileNotFound;
            var new_chain: ChainBuf = .{ .gpa = self.gpa };
            defer new_chain.deinit();
            var new_kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &new_kvs);
            const new = try self.scanChain(new_parent, a.newname, &new_chain, &new_kvs);
            if ((new == null) != (new0 == null) or (new != null and new.?.global != new0.?.global)) return error.FileNotFound;
            if (new) |n| {
                if (!flags.exchange) {
                    // POSIX: a directory replaces only a directory and vice versa.
                    if (old.isDir() and !n.isDir()) return error.NotDir;
                    if (!old.isDir() and n.isDir()) return error.IsDir;
                }
            }
            const old_pv = try self.readDir(old_parent);
            const new_pv: InodeValue = if (old_parent == new_parent) old_pv else try self.readDir(new_parent);
            const dest_value: ?InodeValue = if (new) |n| try self.readInode(n.local) else null;
            try self.refuseRename(a, logical, old_pv, new_pv, try self.flagsRecordOf(old.global), dest_value, flags.exchange);
            const dest_has_entries = if (new) |n| (n.isDir() and try self.dirHasEntries(n.local)) else false;
            var wo: ?economy.Whiteout = null;
            var wo_projid: u32 = 0;
            if (whiteout) {
                // On the old parent's member: the op stays on two members
                // at most (the dentries' and the moved inode's).
                const l = self.store.allocateIno(old_parent, true, false, c.pid, .file) catch |e| return storeErr(e);
                wo = .{ .local = l, .global = globalOf(l) };
                const old_log = try self.logicalParentOf(a.parent, logical.old, old_pv);
                wo_projid = inheritedProject(old_log, false).projid;
            }
            _ = economy.stageRename(t, .{
                .name_key = self.store.nameKey(),
                .now = now(),
                .old_parent = old_parent,
                .old_name = a.name,
                .new_parent = new_parent,
                .new_name = a.newname,
                .flags = flags,
                .old_pos = old.pos,
                .new_pos = if (new) |n| n.pos else null,
                .new_chain = new_chain.slice(),
                .old_chain = old_chain.slice(),
                .src_local = old.local,
                .dest_local = if (new) |n| n.local else null,
                .old_parent_value = old_pv,
                .new_parent_value = new_pv,
                .dest_value = dest_value,
                .dest_has_entries = dest_has_entries,
                .whiteout = wo,
                .whiteout_projid = wo_projid,
            }) catch |e| return switch (e) {
                error.InvalidFlags => error.InvalidArgument,
                error.SourceNotFound => error.FileNotFound,
                error.TargetExists => error.PathAlreadyExists,
                error.TargetNotEmpty => error.DirectoryNotEmpty,
                error.NameTooLong => error.NameTooLong,
                error.DentryChainOverflow => error.NoSpaceLeft,
                error.OutOfMemory => error.OutOfMemory,
            };
            // A directory's durable parent moves in the rename's own entry
            // (both inodes are held exclusive); an exchange moves both.
            if (logical.old != logical.new) {
                if (old.isDir()) try self.stageParentRecord(t, old.local, logical.new, false);
                if (flags.exchange) if (new) |n| if (n.isDir()) try self.stageParentRecord(t, n.local, logical.old, false);
            }
            if (wo != null) {
                try wo_qres.stage(0, 1, t);
            }
            t_owned = false;
            self.commit(c, t) catch |e| {
                if (self.redispatches(e)) {
                    wo_qres.release();
                    return self.xvRename(c, a, logical, flags, whiteout, old, new);
                }
                return e;
            };
            wo_qres.finish();
            if (old.isDir()) self.rememberParent(old.global, logical.new);
            if (new) |n| {
                if (flags.exchange) {
                    if (n.isDir()) self.rememberParent(n.global, logical.old);
                } else if (n.isDir()) self.forgetParent(n.global);
            }
        }

        /// The cross-owner rename: a directory source takes the set-wide
        /// `dir_rename` lease OUTERMOST and walks the destination's
        /// ancestry on exact data; the destination's witness at ITS holder;
        /// the ENOTEMPTY probe before any step; ONE intent.
        fn xvRename(self: *Self, c: *Ctx, a: filesystem.RenameArgs, logical: LogicalParents, flags: economy.RenameFlags, whiteout: bool, old0: Found, new0: ?Found) Error!void {
            var lease: ?sym_xv.dir_rename.Taker.Held = null;
            defer if (lease) |*l| l.release();
            if (old0.isDir()) {
                if (self.dir_rename) |taker| {
                    lease = taker.take(clock.monotonicNs() + sym_xv.dir_rename.TAKE_WAIT_NS) catch |e| return switch (e) {
                        error.Deferred => error.Deferred,
                        error.HolderUnreachable => error.HolderUnreachable,
                        else => error.InputOutput,
                    };
                }
                if (logical.old != logical.new) sym_xv.dir_rename.refuseRenameIntoOwnSubtree(self.ancestry(), old0.global, logical.new) catch |e| return sym_xv.dir_rename.walkError(e);
            }
            const cv = (try self.readInodeOpt(old0.local)) orelse return error.FileNotFound;
            if (new0) |n| {
                if (!flags.exchange) {
                    if (old0.isDir() and !n.isDir()) return error.NotDir;
                    if (!old0.isDir() and n.isDir()) return error.IsDir;
                    if (flags.noreplace) return error.PathAlreadyExists;
                    if (n.isDir() and try self.dirHasEntriesAt(n)) return error.DirectoryNotEmpty;
                }
            }
            // The flag law over the holders' records (each its token's).
            {
                const old_pv = try self.flagsRecordOf(a.parent);
                const new_pv = if (a.parent == a.newparent) old_pv else try self.flagsRecordOf(a.newparent);
                const dv: ?InodeValue = if (new0) |n| (try self.readInodeOpt(n.local)) orelse return error.FileNotFound else null;
                try self.refuseRename(a, logical, old_pv, new_pv, cv, dv, flags.exchange);
            }
            const stamp = now();
            if (flags.exchange) {
                const n = new0.?;
                const nv = (try self.readInodeOpt(n.local)) orelse return error.FileNotFound;
                const plan = sym_xv.steps.planExchange(.{ .old_parent = a.parent, .old_name = a.name, .new_parent = a.newparent, .new_name = a.newname, .a = old0.global, .a_mode = cv.mode, .b = n.global, .b_mode = nv.mode, .now = stamp });
                noteSubjects(c, old0.global, n.global);
                _ = try self.runPlan(c, &plan);
                if (old0.isDir()) self.rememberParent(old0.global, logical.new);
                if (n.isDir()) self.rememberParent(n.global, logical.old);
                if (logical.old != logical.new) {
                    if (old0.isDir()) self.moveDurableParent(c, old0.global, logical.new);
                    if (n.isDir()) self.moveDurableParent(c, n.global, logical.old);
                }
                return;
            }
            var dest: ?struct { ino: u64, value: InodeValue } = null;
            if (new0) |n| dest = .{ .ino = n.global, .value = (try self.readInodeOpt(n.local)) orelse return error.FileNotFound };
            var wo: ?u64 = null;
            var wo_projid: u32 = 0;
            if (whiteout) {
                const l = self.store.allocateIno(try localOf(a.parent), true, false, c.pid, .file) catch |e| return storeErr(e);
                wo = globalOf(l);
                wo_projid = inheritedProject(try self.flagsRecordOf(logical.old), false).projid;
            }
            const plan = sym_xv.steps.planRename(.{ .old_parent = a.parent, .old_name = a.name, .new_parent = a.newparent, .new_name = a.newname, .child = old0.global, .child_mode = cv.mode, .dest = if (dest) |d| .{ .ino = d.ino, .value = d.value } else null, .whiteout = wo, .whiteout_projid = wo_projid, .now = stamp });
            noteSubjects(c, old0.global, if (new0) |n| n.global else null);
            _ = try self.runPlan(c, &plan);
            if (old0.isDir()) self.rememberParent(old0.global, logical.new);
            if (new0) |n| if (n.isDir()) self.forgetParent(n.global);
            if (old0.isDir() and logical.old != logical.new) self.moveDurableParent(c, old0.global, logical.new);
        }

        /// The cross-owner rename's durable-parent move: AFTER the intent
        /// landed (the move is the rename's truth; this record is the
        /// reconnect path's), so a refusal here never un-renames — it is
        /// logged, and the directory's `..` stays at the old parent until
        /// its next rename (`setDurableParent`'s failure law).
        fn moveDurableParent(self: *Self, c: *Ctx, dir_global: u64, parent_global: u64) void {
            self.setDurableParent(c, dir_global, parent_global) catch |e| log.warn("kv_fs: directory {d}'s durable parent record could not follow its rename to {d}: {t} (its handle reconnect answers ESTALE until its next rename)", .{ dir_global, parent_global, e });
        }

        /// A rename whose intent its re-issue completed: the `..` memo (and
        /// a directory's durable parent — idempotent) as `xvRename` leaves
        /// them, off the subjects its first attempt named (the moved inode;
        /// a replaced or exchanged destination).
        fn ownRename(self: *Self, c: *Ctx, a0: filesystem.RenameArgs) Error!void {
            const m = c.move.?;
            const moved = m.subject orelse return error.InputOutput;
            const exchange = a0.flags & RENAME_EXCHANGE != 0;
            if (try self.readInodeOpt(try localOf(moved))) |v| if (economy.isDirMode(v.mode)) {
                self.rememberParent(moved, a0.newparent);
                if (a0.parent != a0.newparent) self.moveDurableParent(c, moved, a0.newparent);
            };
            const dest = m.subject2 orelse return;
            if (!exchange) return self.forgetParent(dest);
            if (try self.readInodeOpt(try localOf(dest))) |v| if (economy.isDirMode(v.mode)) {
                self.rememberParent(dest, a0.parent);
                if (a0.parent != a0.newparent) self.moveDurableParent(c, dest, a0.parent);
            };
        }

        /// The ancestry walk's seams over this filesystem: the `..` memo
        /// for the parent, the parent's dentry set (through the divert) for
        /// the name, the exact lookup at the parent's holder.
        fn ancestry(self: *Self) sym_xv.dir_rename.Ancestry {
            return .{ .ctx = self, .linkOf = &ancestryLinkOf, .scanParent = &ancestryScan, .lookupExact = &ancestryExact, .stripeOwner = &ancestryStripe };
        }

        fn ancestryLinkOf(_: *anyopaque, _: u64, _: *[255]u8) ?sym_xv.dir_rename.ParentLink {
            // The memo keeps the parent, not the name: every hop takes the
            // scan belt (counted) — a directory rename across holders is rare.
            return null;
        }

        fn ancestryScan(ctx: *anyopaque, dir: u64, name_buf: *[255]u8) ?sym_xv.dir_rename.ParentLink {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const parent = self.parentOf(dir) orelse return null;
            // A striped parent's names live in its stripes: the scan walks
            // every stripe, then the directory's own tree.
            var homes: [sym_xv.stripe.K_MAX + 1]u64 = undefined;
            var n: usize = 0;
            if (self.stripes) |st| if (st.mapOf(parent) catch null) |map| {
                for (map.slice()) |s| {
                    homes[n] = s;
                    n += 1;
                }
            };
            homes[n] = parent;
            n += 1;
            for (homes[0..n]) |home| if (self.scanDirFor(home, dir, name_buf)) |name| return .{ .parent = parent, .name = name };
            return null;
        }

        /// The name under `home` whose child is `child`, if any.
        fn scanDirFor(self: *Self, home: u64, child: u64, name_buf: *[255]u8) ?[]const u8 {
            const hlocal = localOf(home) catch return null;
            var arena_state = std.heap.ArenaAllocator.init(self.gpa);
            defer arena_state.deinit();
            var recs: std.ArrayList(sym_xv.stripe.DirRec) = .empty;
            var after: u64 = 0;
            while (true) {
                recs.clearRetainingCapacity();
                const more = self.dirPage(arena_state.allocator(), hlocal, after, 512, &recs) catch return null;
                for (recs.items) |r| {
                    if (r.child == child and !sym_xv.stripe.isMarkerName(r.name)) {
                        @memcpy(name_buf[0..r.name.len], r.name);
                        return name_buf[0..r.name.len];
                    }
                    after = r.cookie;
                }
                if (!more or recs.items.len == 0) return null;
            }
        }

        fn ancestryExact(ctx: *anyopaque, parent: u64, name: []const u8) errors.Error!?u64 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const f = (try self.findChild(parent, name)) orelse return null;
            return f.global;
        }

        fn ancestryStripe(ctx: *anyopaque, ino: u64) ?u64 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const st = self.stripes orelse return null;
            return st.stripeOwner(ino);
        }

        /// A directory's dentry page at its holder (the divert's dentry set
        /// for a foreign one; the store's range for ours).
        pub fn dirPage(self: *Self, arena: Allocator, dir_local: u64, after: u64, max: usize, out: *std.ArrayList(sym_xv.stripe.DirRec)) Error!bool {
            if (try self.tokenServe(dir_local, .{ .dentries = true, .after = after })) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return false;
                const page = e.pageAfter(after);
                const n = @min(page.len, max);
                for (page[0..n]) |r| try out.append(arena, .{ .cookie = r.cookie, .child = r.child_ino, .file_type = r.file_type, .name = try arena.dupe(u8, r.name) });
                // More follows past this page, or past the window's end.
                return page.len > max or !e.dir_complete;
            }
            return sym_xv.stripe.pageFromStore(Store, self.store, arena, globalOf(dir_local), after, max, out) catch |e| switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                else => error.InputOutput,
            };
        }

        pub fn link(self: *Self, c: *Ctx, a0: filesystem.LinkArgs) Error!filesystem.Entry {
            try checkMutableName(a0.newparent, a0.newname);
            if (virtual_inodes.isVirtualIno(a0.ino)) return error.PermissionDenied;
            if (try self.resumeOpen(c)) |_| {
                const child = try localOf(a0.ino);
                _ = self.pending.retire(child);
                return self.entryInstalled(a0.ino, try self.readInode(child), .unchecked);
            }
            // The striped prelude: the new name keys its stripe.
            var a = a0;
            a.newparent = try self.insertParentOf(a0.newparent, a0.newname);
            const parent = try localOf(a.newparent);
            const child = try localOf(a.ino);
            if (self.needsIntent(&.{ a.newparent, a.ino })) return self.xvLink(c, a, a0.newparent);
            var plan: economy.GuardPlan = .{};
            plan.inode_reqs[0] = .{ .ino = parent, .mode = .exclusive };
            plan.inode_reqs[1] = .{ .ino = child, .mode = .exclusive };
            plan.inode_len = 2;
            plan.dentry_reqs[0] = .{ .parent = parent, .name = a.newname, .mode = .exclusive };
            plan.dentry_len = 1;
            const held = try self.lockPlan(&plan);
            const t = try self.beginWith(held, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            const pv = try self.readDir(parent);
            const cv = try self.readInode(child);
            if (economy.isDirMode(cv.mode)) return error.AccessDenied;
            // `vfs_link`: an immutable or append-only file gains no name;
            // `may_create`: an immutable directory takes none.
            try refuseRestricted(cv);
            try refuseCreateIn(pv);
            const new_log = try self.logicalParentOf(a.newparent, a0.newparent, pv);
            if (a.newparent != a0.newparent) try refuseCreateIn(new_log);
            try refuseProjectCross(new_log, cv);
            var chain: ChainBuf = .{ .gpa = self.gpa };
            defer chain.deinit();
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            if (try self.scanChain(parent, a.newname, &chain, &kvs) != null) return error.PathAlreadyExists;
            const out = economy.stageLink(t, .{ .name_key = self.store.nameKey(), .now = now(), .parent = parent, .parent_value = pv, .name = a.newname, .child = child, .global_child = a.ino, .child_value = cv, .chain = chain.slice() }) catch |e| return switch (e) {
                error.TooManyLinks => error.TooManyLinks,
                error.NameTooLong => error.NameTooLong,
                error.DentryChainOverflow => error.NoSpaceLeft,
                error.OutOfMemory => error.OutOfMemory,
            };
            t_owned = false;
            self.commit(c, t) catch |e| {
                if (self.redispatches(e)) return self.xvLink(c, a, a0.newparent);
                return e;
            };
            _ = self.pending.retire(child);
            return self.entryInstalled(a.ino, out.child, .unchecked);
        }

        /// The cross-owner link: the count FIRST (its witness at the file's
        /// holder; EMLINK before any step), the insert second.
        fn xvLink(self: *Self, c: *Ctx, a: filesystem.LinkArgs, logical_parent: u64) Error!filesystem.Entry {
            const parent = try localOf(a.newparent);
            const child = try localOf(a.ino);
            const pv = try self.readDir(parent);
            const cv = try self.readInode(child);
            if (economy.isDirMode(cv.mode)) return error.AccessDenied;
            try refuseRestricted(cv);
            try refuseCreateIn(pv);
            const new_log = try self.logicalParentOf(a.newparent, logical_parent, pv);
            if (a.newparent != logical_parent) try refuseCreateIn(new_log);
            try refuseProjectCross(new_log, cv);
            if (try self.findDentry(parent, a.newname) != null) return error.PathAlreadyExists;
            const plan = sym_xv.steps.planLink(.{ .parent = a.newparent, .name = a.newname, .ino = a.ino, .child_value = cv, .now = now() }) catch return error.TooManyLinks;
            noteSubjects(c, a.ino, null);
            const done = try self.runPlan(c, &plan);
            _ = self.pending.retire(child);
            return self.entryInstalled(a.ino, done.inode(0) orelse cv, .unchecked);
        }

        pub fn open(self: *Self, c: *Ctx, a: filesystem.OpenArgs) Error!filesystem.Opened {
            if (virtual_inodes.isVirtualIno(a.ino)) {
                // The generation IS the pin, one reference until RELEASE.
                // An `fh` is one open file's: the close mark goes by it. FOPEN_DIRECT_IO: the kernel
                // trusts the read replies (short read = EOF) instead of
                // a cached i_size; a write-intent open is EACCES (0400).
                if (a.flags & @as(u32, @bitCast(linux.O{ .ACCMODE = .WRONLY })) != 0 or a.flags & @as(u32, @bitCast(linux.O{ .ACCMODE = .RDWR })) != 0) return error.AccessDenied;
                if (!self.virtuals.pin(a.ino)) return error.StaleHandle;
                return .{ .fh = self.mintFh(), .open_flags = abi.FOPEN_DIRECT_IO };
            }
            const local = try localOf(a.ino);
            const v = try self.readHeld(local);
            if (economy.isDirMode(v.mode)) return error.IsDir;
            // The served-open arm answers at the open what the kernel's
            // `may_open` would (under zero-message opens the WRITE does).
            if (inode_flags.openRefused(v, a.flags)) return flagRefusal();
            // ATOMIC_O_TRUNC: the truncate rides the open (no separate SETATTR).
            if (a.flags & O_TRUNC != 0 and v.mode & S.IFMT == S.IFREG) {
                var open_sg: ScopedLocalGuard(op_guard.Guard) = .{ .io = self.io };
                defer open_sg.deinit();
                if (c.needsLocalOpGuard() and !self.foreignSlot(a.ino)) {
                    if (self.op_guards) |guards| open_sg.bind(c, guards.acquire(self.io, a.ino, .exclusive));
                }
                // A foreign-slot file's size is its holder's (decision 0003
                // §AL.6): the SETATTR path's shipped verb. The local commit
                // below meets the holder's door, and the move gate re-issues
                // it to its deadline (48 s, then EIO).
                if (self.foreignSlot(a.ino)) {
                    c.releaseOpGuard();
                    _ = try self.setattr(c, .{ .ino = a.ino, .attr = .{ .size = 0, .kill_suidgid = a.open_flags & abi.FUSE_OPEN_KILL_SUIDGID != 0 } });
                    return .{ .fh = self.mintFh(), .open_flags = self.openFlagsFor(a.ino, a.flags) };
                }
                const rec = try self.readLayout(local);
                const kind = kindOf(rec);
                self.freeLayout(rec);
                self.settleCustody(local, kind);
                var after: AfterCommit = .{};
                defer self.dropAfter(&after);
                // (3.7) before the 4a set, held across the commit (module doc).
                var layout_lock: ?Data.LayoutGuard = self.data.lockLayout(self.io, local);
                errdefer if (layout_lock) |g| g.release(self.io);
                const t = try self.beginExclusive(local, @src());
                var t_owned = true;
                errdefer if (t_owned) self.store.abandon(t);
                var stored = try self.readHeld(local);
                // The size epoch moves before the clip (as the truncate's).
                try self.noteSizeSet(local, 0);
                stored.size = self.claimedSize(local, stored);
                const old_alloc_open = stored.alloc_bytes;
                const open_trip: quota_types.QuotaTriplet = .{ .uid = stored.uid, .gid = stored.gid, .projid = stored.projid };
                var trunc_alloc: ?u64 = null;
                try self.stageTruncate(c, t, local, stored, 0, &after, &trunc_alloc);
                stored.size = 0;
                const stamp = now();
                stored.mtime = stamp;
                stored.ctime = stamp;
                var mask: u16 = record.DELTA_SIZE | record.DELTA_ATIME | record.DELTA_TIMES;
                var open_credit: u64 = 0;
                if (trunc_alloc) |ab| {
                    stored.alloc_bytes = ab;
                    mask |= record.DELTA_ALLOC_BYTES;
                    if (ab < old_alloc_open) {
                        open_credit = old_alloc_open - ab;
                        if (self.qsd) |q| try q.stageCredit(open_trip, open_credit, 0, t);
                    }
                }
                if (a.open_flags & abi.FUSE_OPEN_KILL_SUIDGID != 0) {
                    const prev_mode = stored.mode;
                    try self.killpriv(t, local, &stored);
                    if (stored.mode != prev_mode) mask |= record.DELTA_MODE;
                }
                try t.stageDelta(key.TREE_INODES, &key.inodeKey(local), .{ .mask = mask, .fields = stored });
                self.holdAfter(&after);
                t_owned = false;
                const clip = self.pending.clipClaim(local, 0);
                self.commit(c, t) catch |e| {
                    if (clip) |cl| _ = try self.pending.parkClaim(local, cl.before);
                    return e;
                };
                if (open_credit != 0) if (self.qsd) |q| q.credit(open_trip, open_credit, 0, null) catch {};
                layout_lock.?.release(self.io);
                layout_lock = null;
                if (clip) |cl| _ = self.pending.retireIfStill(local, cl.after);
                self.afterCommit(&after);
            }
            return .{ .fh = self.mintFh(), .open_flags = self.openFlagsFor(a.ino, a.flags) };
        }

        pub fn read(self: *Self, c: *Ctx, a: filesystem.ReadArgs) Error!filesystem.Data {
            if (virtual_inodes.isVirtualIno(a.ino)) {
                // The slice of the frozen generation (empty past EOF).
                const n = @min(@as(usize, a.size), c.window.len);
                return .{ .len = self.virtuals.read(a.ino, a.offset, c.window[0..n]) orelse return error.StaleHandle };
            }
            const local = try localOf(a.ino);
            c.stage(.meta_backend_start);
            // Warm local non-inline file: resolve size, times, and layout kind
            // off the plane's 4,096-slot witness-validated compact header table
            // (zero TREE_INODES / TREE_XATTRS KV lookups). Foreign, deleted,
            // stale, `-o ro`, and inline files miss or fall through to `readHeld`.
            if (self.data.hasVolumes()) if (self.data.cachedReadHead(local)) |h| {
                if (h.kind != .inline_) {
                    var v: InodeValue = .{ .size = h.size, .atime = h.atime, .mtime = h.mtime, .ctime = h.ctime };
                    self.pending.fold(local, &v);
                    if (self.fileAccessed(local, &v, a.flags)) c.atime_parked = true;
                    v.size = self.claimedSize(local, v);
                    if (a.offset >= v.size) {
                        c.stage(.meta_backend_done);
                        return .{ .len = 0 };
                    }
                    const want: usize = @intCast(@min(@as(u64, a.size), v.size - a.offset));
                    const n = @min(want, c.window.len);
                    c.stage(.meta_backend_done);
                    c.stage(.read_routed);
                    defer c.stage(.read_return);
                    const pre_info: read_path.FileInfo = .{
                        .size = v.size,
                        .kind = h.kind,
                        .file_id = h.file_id,
                        .durable_copy = h.durable_copy,
                    };
                    const got = self.data.read(self.io, local, a.offset, c.window[0..n], c.window.len > 0, a.flags & O_DIRECT != 0, pre_info) catch |e| return self.heldErr(local, e, &fuse_estale_data_gone);
                    return .{ .len = got };
                }
            };
            var v = try self.readHeld(local);
            if (self.fileAccessed(local, &v, a.flags)) c.atime_parked = true;
            v.size = self.claimedSize(local, v);
            if (a.offset >= v.size) {
                c.stage(.meta_backend_done);
                return .{ .len = 0 };
            }
            const want: usize = @intCast(@min(@as(u64, a.size), v.size - a.offset));
            const n = @min(want, c.window.len);
            // A routed read needs the layout's kind alone (the plane
            // resolves the rest off its view): no copy of the record; the
            // inline arm, whose record IS the payload, copies it.
            const kind_view = if (self.data.hasVolumes()) (self.data.cachedLayoutKind(local) orelse try self.layoutKindView(local)) else null;
            const rec = if (kind_view != null and kind_view.? != .inline_) null else try self.readLayout(local);
            defer self.freeLayout(rec);
            const kind: layout.Kind = kind_view orelse kindOf(rec);
            c.stage(.meta_backend_done);
            switch (kind) {
                .inline_ => {
                    // The record IS the payload: served here for every store.
                    @memset(c.window[0..n], 0);
                    if (rec) |r| if (a.offset < r.layout.data.len) {
                        const avail = r.layout.data[@intCast(a.offset)..];
                        const take = @min(n, avail.len);
                        @memcpy(c.window[0..take], avail[0..take]);
                    };
                    return .{ .len = n };
                },
                .staged, .packed_, .striped => {
                    c.stage(.read_routed);
                    defer c.stage(.read_return);
                    const got = self.data.read(self.io, local, a.offset, c.window[0..n], c.window.len > 0, a.flags & O_DIRECT != 0, null) catch |e| return self.heldErr(local, e, &fuse_estale_data_gone);
                    return .{ .len = got };
                },
            }
        }

        /// THE WRITE ROUTING (module doc): inline ≤ `inline_max` on an
        /// inline file; staged ≤ one block while the set stages (a
        /// non-striped file); else striped — promoting a resident payload
        /// to its own block DURABLY first.
        /// THE SYNC LAW (charter §6.4; fstests generic/703): a WRITE whose
        /// open flags carry `O_DSYNC` (or `O_SYNC`, which includes it) is
        /// its own durability point. The kernel's DIRECT I/O path sends no
        /// FUSE_FSYNC behind such a write — `fs/fuse/file.c`
        /// `fuse_write_flags` ORs the dsync iocb's `O_DSYNC`/`O_SYNC` into
        /// `fuse_write_in.flags` and leaves the sync to the daemon (the
        /// buffered path's `generic_write_sync` is the one that sends an
        /// FSYNC) — so the ack follows the fsync ladder: the bytes landed
        /// and barriered, the metadata that makes them readable journaled
        /// (`fsync`; `datasync` for `O_DSYNC`, the stamps too for `O_SYNC`).
        /// Before this law an `O_DSYNC` io_uring writer's acked bytes sat in
        /// RAM custody until the write-back timer, and a kill -9 lost them
        /// (generic/703: `falloc 0 256M`, fio 64 KiB `direct=1 sync=1`
        /// random writes, a power cut, the digest differed in every slot).
        pub fn write(self: *Self, c: *Ctx, a: filesystem.WriteArgs) Error!filesystem.Written {
            const w = try self.writeArm(c, a);
            if (a.flags & SYNC_FLAGS != 0 and w.size != 0 and !virtual_inodes.isVirtualIno(a.ino)) {
                fuse_write_sync_fsyncs.inc();
                try self.fsync(c, .{ .ino = a.ino, .fh = a.fh, .datasync = a.flags & O_SYNC_BIT == 0 });
            }
            return w;
        }

        const SYNC_FLAGS: u32 = @bitCast(linux.O{ .DSYNC = true, .SYNC = true });
        const O_SYNC_BIT: u32 = @bitCast(linux.O{ .SYNC = true });

        /// Non-blocking pre-screen for worker-inline FUSE W1 direct writes
        /// (mirrors `write` + `writeArm`'s `writeStripedShared` guards),
        /// excluding the slot check which `tryBeginDirectWrite` performs once
        /// inside the Dekker gate.
        fn directWriteEligible(self: *Self, local: u64, flags: u32, write_flags: u32) bool {
            if (self.atime_law.current().read_only) return false;
            if (!self.times_park or self.landing_hold != null or self.write_hold or self.write_hold_pre_guard) return false;
            if (flags & SYNC_FLAGS != 0) return false;
            if (write_flags & abi.FUSE_WRITE_KILL_SUIDGID != 0) return false;
            if (self.foreign_watch) |w| if (w.mayHoldLive(local)) return false;
            return true;
        }

        /// Dekker write-side entry for worker-inline FUSE W1 direct writes:
        /// registers an active local write on `global_ino`'s slot before
        /// checking `slotWriteState`; caller MUST pair a non-null token return
        /// with `endDirectWrite(token)`.
        pub fn tryBeginDirectWrite(self: *Self, global_ino: u64, local: u64, flags: u32, write_flags: u32) ?SlotWriteToken {
            if (!self.directWriteEligible(local, flags, write_flags)) return null;
            const tok: SlotWriteToken = .{
                .lane = currentWriteLane(),
                .bucket = activeWriteBucket(route_table.slotOf(global_ino)),
            };
            // SeqCst RMW pairs with `LeaseTable.beginRelease` and Step 1c's
            // SeqCst load in `isSlotDataClean`.
            _ = self.active_write_lanes[tok.lane].buckets[tok.bucket].fetchAdd(1, .seq_cst);
            if (self.slotWriteState(global_ino) != .local) {
                _ = self.active_write_lanes[tok.lane].buckets[tok.bucket].fetchSub(1, .release);
                return null;
            }
            return tok;
        }

        /// Paired release for `tryBeginDirectWrite`.
        pub fn endDirectWrite(self: *Self, token: SlotWriteToken) void {
            // Release pairs with Step 1c's SeqCst load in `isSlotDataClean`.
            _ = self.active_write_lanes[token.lane].buckets[token.bucket].fetchSub(1, .release);
        }

        /// Non-blocking postlude for a completed worker-inline FUSE W1 direct
        /// write (parks mtime/ctime under a try-locked shared `I{ino}` guard,
        /// falling back to `PendingTimes`'s non-blocking SpinLock if 4a is
        /// momentarily contended, and updates the write counters).
        pub fn finishDirectWritePostlude(self: *Self, local: u64) void {
            if (self.locks.tryLockMany(self.io, &.{.{ .ino = local, .mode = .shared }}, &.{})) |maybe_g| {
                if (maybe_g) |g| {
                    var guard = g;
                    defer guard.release(self.io);
                    self.parkWriteTimes(local, 0) catch {};
                } else {
                    self.parkWriteTimes(local, 0) catch {};
                }
            } else |_| {
                self.parkWriteTimes(local, 0) catch {};
            }
            fuse_write_striped.inc();
            fuse_write_shared_snapshot.inc();
        }

        fn writeArm(self: *Self, c: *Ctx, a: filesystem.WriteArgs) Error!filesystem.Written {
            // A virtual inode is read-only: under no-open (decision 0003 §AF)
            // no OPEN refuses a write-intent open, so the mutation is
            // refused here — EACCES like every other virtual mutation.
            if (virtual_inodes.isVirtualIno(a.ino)) return error.AccessDenied;
            if (self.landing_hold) |h| if (self.writes_seen.fetchAdd(1, .monotonic) + 1 == h.at_write) h.fire(h.at_write);
            const local = try localOf(a.ino);
            if (c.move) |m| if (m.write_landed) |wl| {
                if (c.served) return error.SlotMoved;
                c.releaseOpGuard();
                return self.shipSizeClaim(c, local, wl);
            };
            const len: u64 = if (a.held) |h| h.src.len else a.data.len;
            const end = std.math.add(u64, a.offset, len) catch return error.FileTooBig;
            var args = a;
            var local_sg: ScopedLocalGuard(op_guard.Admission) = .{ .io = self.io };
            defer local_sg.deinit();
            var acquired_here = false;
            var write_gate: SlotWriteGate = .{ .fs = self };
            defer write_gate.release();
            var is_foreign = false;
            if (c.needsLocalOpGuard()) {
                switch (self.slotWriteState(a.ino)) {
                    .releasing => {
                        c.releaseOpGuard();
                        return error.SlotMoved;
                    },
                    .foreign => {
                        if (c.served) return error.SlotMoved;
                        c.releaseOpGuard();
                        is_foreign = true;
                    },
                    .local => {
                        if (self.op_guards) |guards| {
                            var adm = op_guard.admitWrite(guards, self.io, self.op_probe, self.op_shared_enabled, a.ino, a.offset, end);
                            const candidate: op_guard.Class = if (adm.shared_snapshot) |snap| op_guard.classify(snap.classifyInput(end)) else .entire_op;
                            args.class = adm.finalize(candidate);
                            args.shared_size = if (args.class == .shared and adm.shared_snapshot.?.striped_passthrough) adm.shared_snapshot.?.meta_size else null;
                            local_sg.bind(c, adm);
                            acquired_here = true;
                        }
                        switch (SlotWriteGate.enterOrClassify(self, a.ino)) {
                            .local => |g| write_gate = g,
                            .releasing => {
                                c.releaseOpGuard();
                                return error.SlotMoved;
                            },
                            .foreign => {
                                if (c.served) return error.SlotMoved;
                                c.releaseOpGuard();
                                acquired_here = false;
                                is_foreign = true;
                            },
                        }
                    },
                }
            } else {
                switch (SlotWriteGate.enterOrClassify(self, a.ino)) {
                    .local => |g| write_gate = g,
                    .releasing => {
                        c.releaseOpGuard();
                        return error.SlotMoved;
                    },
                    .foreign => {
                        if (c.served) return error.SlotMoved;
                        c.releaseOpGuard();
                        is_foreign = true;
                    },
                }
            }
            var w = try self.writeArmInner(c, local, args, len, end, is_foreign);
            if (acquired_here and local_sg.guard != null) {
                if (self.opens) |opens| {
                    if (w.durable) {
                        opens.noteDurableWrite(a.ino);
                    } else {
                        opens.noteWrite(a.ino, clock.monotonicNs()) catch {
                            self.closeDrain(c, local) catch {};
                        };
                        w.durable = true;
                    }
                }
            }
            return w;
        }

        fn writeArmInner(self: *Self, c: *Ctx, local: u64, a: filesystem.WriteArgs, len: u64, end: u64, is_foreign: bool) Error!filesystem.Written {
            // The Shared class on the admission's EXACT snapshot takes the
            // striped arm with no record read at all (`writeStripedShared`);
            // a foreign-slot file keeps its shipped claim, a KILLPRIV write
            // its record RMW, the strict cadence its per-write commit.
            if (a.shared_size) |size| if (self.data.hasVolumes() and self.times_park and a.write_flags & abi.FUSE_WRITE_KILL_SUIDGID == 0 and !is_foreign) {
                return self.writeStripedShared(c, local, a, size, end);
            };
            // Foreign-slot write while quotas are enforced: route synchronously
            // to the slot holder (`ship_write`) carrying `caller_root` so hard
            // limits return `EDQUOT` immediately and accounting stays 100% on
            // the holder (Holder Law).
            if (is_foreign and self.quotaEnforced() and self.foreign_write != null and self.foreign_claim_hold == null) {
                const bytes = try self.payloadBytes(a);
                if (try self.shipForeignWrite(c, local, a, bytes)) |res| {
                    fuse_write_striped.inc();
                    return .{ .size = res.written };
                }
            }
            // Contended foreign sub-block write: route straight to the holder
            // (`ship_write`) BEFORE `(3.7)` and `layoutKindView`/`readLayout`
            // so we never fetch a fresh token (and trigger `landForGrant` +
            // `recallAndWait` ping-pong on the holder) just to discard it.
            if (is_foreign and self.foreign_write != null and self.foreign_claim_hold == null and self.isContendedForeign(local)) {
                if (len < self.block_size or a.offset % self.block_size != 0) {
                    if (end > self.maxFileSize()) {
                        fuse_write_u32_index_refused.inc();
                        return error.FileTooBig;
                    }
                    const bytes = try self.payloadBytes(a);
                    if (try self.shipForeignWrite(c, local, a, bytes)) |res| {
                        self.markContendedForeign(local);
                        fuse_write_foreign_striped.inc();
                        fuse_write_striped.inc();
                        return .{ .size = res.written };
                    }
                    return error.SlotMoved;
                }
            }
            // Pre-reserve quota for non-striped / promotion writes strictly
            // BEFORE acquiring `(3.7)` `layout_lock` (lock-order law).
            var pre_qres: quota_qsd.QuotaReservation = .noop;
            defer pre_qres.release();
            var skipped_staged_pre_qres = false;
            if (!is_foreign and self.quotaEnforced() and len > 0) {
                const cached0 = if (self.data.hasVolumes()) self.data.cachedReadHead(local) else null;
                const fast_staged_ow = cached0 != null and cached0.?.kind == .staged and end <= @max(cached0.?.size, self.pending.claimOf(local));
                const known_striped = cached0 != null and cached0.?.kind == .striped;
                if (fast_staged_ow) {
                    skipped_staged_pre_qres = true;
                } else if (!known_striped) {
                    const pre_kind: layout.Kind = if (cached0) |h| h.kind else if (self.data.hasVolumes()) ((self.layoutKindView(local) catch null) orelse .inline_) else .inline_;
                    if (pre_kind != .striped) {
                        const pre_v = try self.readHeld(local);
                        const max_reach = @max(pre_v.size, end);
                        const want_alloc: u64 = if (!self.data.hasVolumes() or max_reach <= self.block_size)
                            layout.subBlockQuotaBytes(max_reach, self.block_size)
                        else if (pre_v.size > 0)
                            self.block_size
                        else
                            0;
                        const delta_want = want_alloc -| pre_v.alloc_bytes;
                        if (delta_want != 0) {
                            pre_qres = try self.reserveQuota(.{ .uid = pre_v.uid, .gid = pre_v.gid, .projid = pre_v.projid }, c.uid, delta_want, 0);
                        }
                    }
                }
            }
            // (3.7) BEFORE the layout read, held across the arm's commit
            // (module doc): the inline and staged arms and the striped
            // promotion are layout-record RMWs — against the plane's own
            // promotion of this ino under (3.5)+(3.7), which re-checks the
            // staged identity but cannot see a write whose read→publish→
            // commit interleaves with its own (fsstress -p 20: a staged
            // write's publish overwrote the packed record, its tenant's
            // +ref left durable — fsck C2/C3/C8 on every pack block). The
            // striped arm's data I/O takes none: the plane's uploads take
            // (3.7) themselves inside their (3.5).
            var layout_lock: ?Data.LayoutGuard = self.data.lockLayout(self.io, local);
            errdefer if (layout_lock) |g| g.release(self.io);
            // The staged arm's fast path (its steady state: a 4 KiB rewrite
            // inside a small file's image): the identity and size off the
            // read view, the grain into the resident record in place, the
            // stamp parked — no record read, no record written. Anything it
            // declines (a growing or straddling write, a synced record, a
            // KILLPRIV write, a foreign slot, a missing resident) takes the
            // arms below with the record in hand.
            // One compact header lookup in `read_view.Table.heads` serves the
            // staged fast path, the layout kind check, and `writeStriped`'s
            // prelude (replacing 3–4 separate lookups per non-shared write).
            var cached_head = if (self.data.hasVolumes() and !is_foreign) self.data.cachedReadHead(local) else null;
            if (self.data.hasVolumes() and self.data.stagingOn() and self.times_park and a.write_flags & abi.FUSE_WRITE_KILL_SUIDGID == 0 and !is_foreign) {
                const staged_pt: ?Data.StagedPoint = if (cached_head) |h|
                    (if (h.kind == .staged and h.flags & record.INODE_FLAGS_RESTRICT == 0) .{ .size = @max(h.size, self.pending.claimOf(local)), .file_id = h.file_id } else null)
                else
                    self.data.stagedPointCached(local);
                if (staged_pt) |sp| if (end <= sp.size) {
                    const data = try self.payloadBytes(a);
                    if (try self.data.overwriteStaged(self.io, staging.StagingKey.init(sp.file_id, local), a.offset, data)) |_| {
                        self.data.bumpWriteEpoch(local);
                        {
                            var g = self.locks.lockManyUncancelable(self.io, &.{.{ .ino = local, .mode = .shared }}, &.{}) catch unreachable; // one request fits every plan
                            defer g.release(self.io);
                            try self.parkWriteTimes(local, 0);
                        }
                        self.dropLayoutLock(&layout_lock);
                        fuse_write_staged.inc();
                        fuse_write_staged_parked.inc();
                        fuse_write_staged_fast.inc();
                        write_admit.noteInlineWrite(data.len);
                        return .{ .size = @intCast(data.len) };
                    }
                };
            }
            // Fast staged overwrite declined (e.g. file truncated up past its
            // resident staged image): drop `(3.7)` and reserve any `alloc_bytes`
            // growth before re-staging or promoting.
            if (skipped_staged_pre_qres and self.quotaEnforced()) {
                self.dropLayoutLock(&layout_lock);
                const pre_v = try self.readHeld(local);
                const max_reach = @max(pre_v.size, end);
                const want_alloc: u64 = if (max_reach <= self.block_size)
                    layout.subBlockQuotaBytes(max_reach, self.block_size)
                else if (pre_v.size > 0)
                    self.block_size
                else
                    0;
                const delta_want = want_alloc -| pre_v.alloc_bytes;
                if (delta_want != 0) {
                    pre_qres = try self.reserveQuota(.{ .uid = pre_v.uid, .gid = pre_v.gid, .projid = pre_v.projid }, c.uid, delta_want, 0);
                }
                layout_lock = self.data.lockLayout(self.io, local);
                cached_head = if (self.data.hasVolumes()) self.data.cachedReadHead(local) else null;
            }
            // A striped file's write needs its layout's kind alone (the
            // plane resolves the blocks): reuse the compact header lookup
            // above (zero KV lookup on warm local inos), else the store view.
            // Capture the holder's `write_epoch` BEFORE reading a foreign
            // layout so `promoteToStriped` carries an epoch <= `rec`'s snapshot
            // (a concurrent size-neutral overwrite/repack at the holder moves
            // `write_epoch` and makes `RECORD_SHIP_PUBLISH_PROMOTE` conflict).
            const promote_write_epoch: u64 = if (is_foreign) self.data.foreignWriteEpoch(local) else 0;
            const cached_kind: ?layout.Kind = if (cached_head) |h| h.kind else if (self.data.hasVolumes()) self.data.cachedLayoutKind(local) else null;
            const layout_probe = try self.lookupLayoutForWrite(local, cached_kind);
            const striped = layout_probe == .striped;
            const rec: ?LayoutRec = switch (layout_probe) {
                .rec => |r| r,
                .none, .striped => null,
            };
            defer self.freeLayout(rec);
            const kind: layout.Kind = if (striped) .striped else kindOf(rec);
            if (!self.data.hasVolumes()) {
                if (end > self.inline_max) {
                    fuse_write_no_data_volume_refused.inc();
                    return error.FileTooBig;
                }
                return self.writeInline(c, local, a, rec, end, &layout_lock, &pre_qres);
            }
            // A FOREIGN-slot file (charter §5.5 "the layout publish" of a
            // file another appender holds) is always written through the
            // striped arm: its bytes land on a block of this writer's own
            // grant and every record it needs — the promotion's layout, the
            // merge's, the size claim — is ONE shipped verb to the holder;
            // the inline and staged arms' records would ride a tx the
            // holder's door refuses.
            if (is_foreign) {
                fuse_write_foreign_striped.inc();
                return self.writeStriped(c, local, a, rec, kind, end, &layout_lock, null, &pre_qres, promote_write_epoch);
            }
            // A small write takes the WRITE CACHE where the mount holds one
            // (decision 0003 §CD, the owner's ruling "small files should go
            // through the write cache"): acked from RAM like every staged
            // write, its payload never journaled — the promotion places it
            // in a tenant's slot. A mount without one keeps the inline arm,
            // and so does a RECORD-SIZED file (`layout.inlineRecordMax`):
            // its promotion would land it in the record anyway, so the
            // cache could only add a transaction and a ring record.
            // The staged arm rings the WHOLE file: its bound is the file's
            // reach — `max(size, end)` — never the write's end alone (a
            // file grown past the block by truncate rang a 5 MiB image no
            // promotion could place: fstests generic/030, fsstress). A
            // striped file never takes the arm: its reach is not read.
            const fits_inline = kind == .inline_ and end <= self.inline_max;
            const probe_v: ?InodeValue = if (self.data.stagingOn() and kind != .striped) try self.readHeld(local) else null;
            const reach: ?u64 = if (probe_v) |pv| @max(end, pv.size) else null;
            if (fits_inline and (reach == null or reach.? <= layout.inlineRecordMax())) return self.writeInline(c, local, a, rec, end, &layout_lock, &pre_qres);
            if (reach != null and reach.? <= self.block_size) {
                if (try self.writeStaged(c, local, a, rec, probe_v.?, end, &layout_lock, &pre_qres)) |w| return w;
                // The ring refused a write that fits the record: the
                // cache-less mount's arm for it, never a whole block.
                if (fits_inline) {
                    fuse_write_staged_ring_full_inline.inc();
                    return self.writeInline(c, local, a, rec, end, &layout_lock, &pre_qres);
                }
                // The ring cannot hold the image (no hole, the pool at its
                // cap): the ring is a cache, never the set's capacity — the
                // own-block arm takes the write (the resident image lands
                // durably on its own block, the piece is admitted striped;
                // ENOSPC stays the data plane's own terminal verdict). The
                // payload is in hand already: the striped arm reads it as
                // bytes (rung 9: a 20-writer fsstress burst answered ENOSPC
                // on a volume with 1,700 free blocks).
                fuse_write_staged_ring_full_own_block.inc();
                if (self.quotaEnforced()) {
                    // Ring-full fallback promotes to striped (block 0 = block_size):
                    // drop `(3.7)` and ensure `pre_qres` covers promotion delta.
                    self.dropLayoutLock(&layout_lock);
                    pre_qres.release();
                    const pre_v = try self.readHeld(local);
                    const need = (if (pre_v.size > 0) self.block_size else 0) -| pre_v.alloc_bytes;
                    if (need != 0) pre_qres = try self.reserveQuota(.{ .uid = pre_v.uid, .gid = pre_v.gid, .projid = pre_v.projid }, c.uid, need, 0);
                    layout_lock = self.data.lockLayout(self.io, local);
                }
                var in_hand = a;
                in_hand.data = try self.payloadBytes(a);
                in_hand.held = null;
                return self.writeStriped(c, local, in_hand, rec, kind, end, &layout_lock, cached_head, &pre_qres, 0);
            }
            return self.writeStriped(c, local, a, rec, kind, end, &layout_lock, cached_head, &pre_qres, 0);
        }

        /// The (3.7) guard leaves right after its commit landed (before
        /// `afterCommit`, whose synchronous sweep takes it again).
        fn dropLayoutLock(self: *Self, lock: *?Data.LayoutGuard) void {
            if (lock.*) |g| g.release(self.io);
            lock.* = null;
        }

        /// The payload bytes in hand (a held slot extracted once).
        fn payloadBytes(self: *Self, a: filesystem.WriteArgs) Error![]const u8 {
            const h = a.held orelse return a.data;
            return h.extract(h.ctx, self.io) catch return error.InputOutput;
        }

        fn writeInline(self: *Self, c: *Ctx, local: u64, a: filesystem.WriteArgs, rec: ?LayoutRec, end: u64, layout_lock: *?Data.LayoutGuard, qres: *quota_qsd.QuotaReservation) Error!filesystem.Written {
            const data = try self.payloadBytes(a);
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var v = try self.readHeld(local);
            try self.refuseWriteOn(v, local, a);
            if (v.mode & S.IFMT != S.IFREG) return error.InvalidArgument;
            const old_alloc = v.alloc_bytes;
            // The new image: the old bytes zero-extended to max(old, end), the write overlaid.
            const old_data: []const u8 = if (rec) |r| r.layout.data else &.{};
            const new_len: usize = @intCast(@max(old_data.len, end));
            const buf = try self.gpa.alloc(u8, new_len);
            defer self.gpa.free(buf);
            @memset(buf, 0);
            @memcpy(buf[0..old_data.len], old_data);
            @memcpy(buf[@intCast(a.offset)..@intCast(end)], data);
            const size = @max(v.size, end);
            const new_l = Layout.inlineData(size, buf);
            const new_alloc = layout.quotaBytes(new_l, self.block_size);
            try self.publishNoAlloc(t, local, rec, new_l, &.{});
            try self.stageInodePostlude(t, local, &v, size, a.write_flags, new_alloc);
            const delta_bytes = new_alloc -| old_alloc;
            if (delta_bytes != 0) {
                if (qres.active) {
                    try qres.stage(delta_bytes, 0, t);
                } else if (self.qsd) |q| {
                    try q.stageDebit(.{ .uid = v.uid, .gid = v.gid, .projid = v.projid }, delta_bytes, 0, t);
                }
            }
            t_owned = false;
            try self.commit(c, t);
            if (delta_bytes != 0) {
                if (qres.active) {
                    qres.finish();
                } else if (self.qsd) |q| {
                    q.recordBypassDebit(.{ .uid = v.uid, .gid = v.gid, .projid = v.projid }, delta_bytes, 0) catch {};
                }
            } else {
                qres.release();
            }
            self.data.bumpWriteEpoch(local);
            self.dropLayoutLock(layout_lock);
            _ = self.pending.retire(local);
            fuse_write_inline.inc();
            write_admit.noteInlineWrite(data.len);
            return .{ .size = @intCast(data.len) };
        }

        /// The staged arm (decision 0003 §J.2). An EXTENDING write (at or
        /// past the end: O_APPEND, a sequential small write) into a file
        /// whose ring record has slack lands IN PLACE — the appended bytes
        /// into the slot, no image copied either way; otherwise the whole
        /// payload image is re-staged under the file's identity (a fresh one
        /// for an inline/packed file) with append slack when the write
        /// extends. Then ONE tx: the staged layout (its size) and the
        /// inode's Δ(size, mtime, ctime). A displaced tenant freed after.
        /// Null ⇔ the ring refused the image (nothing recorded, nothing
        /// published): the caller's own-block arm.
        fn writeStaged(self: *Self, c: *Ctx, local: u64, a: filesystem.WriteArgs, rec: ?LayoutRec, probe: InodeValue, end: u64, layout_lock: *?Data.LayoutGuard, qres: *quota_qsd.QuotaReservation) Error!?filesystem.Written {
            const data = try self.payloadBytes(a);
            try self.refuseWriteOn(probe, local, a);
            if (probe.mode & S.IFMT != S.IFREG) return error.InvalidArgument;
            const size = @max(probe.size, end);
            const extending = a.offset >= probe.size;
            const keep_identity = rec != null and rec.?.layout.kind == .staged;
            const file_id = if (keep_identity) rec.?.layout.file_id else self.data.mintFileId(local);
            const k = staging.StagingKey.init(file_id, local);
            // The fast path's point warmed for the next write of this file
            // (a miss, or a stale entry the witness moved past).
            if (keep_identity) _ = try self.data.stagedPoint(local);
            // §8's terminal law at the write cache: the image's growth of
            // the residents' claim on the store must fit the store's free
            // bytes beside the whole claim (`DataPlane.writeCacheAdmits`) —
            // else ENOSPC here, nothing staged, never the own-block arm
            // (which would take a block the residents already claim).
            if (!self.data.writeCacheAdmits(k, size)) {
                fuse_write_staged_store_full_refusals.inc();
                return error.NoSpaceLeft;
            }
            // The resident image's length is the file's size (the ring holds
            // the whole payload), so an extending write appends at its offset.
            var in_place = false;
            var generation: u64 = 0;
            if (extending and keep_identity) {
                if (try self.data.appendStaged(k, a.offset, data)) |g| {
                    generation = g;
                    in_place = true;
                }
            } else if (keep_identity and end <= probe.size) {
                // An overwrite inside the image: into the record's own
                // grain when the record owes no durability yet (the ring's
                // in-place law), else the two-copy re-stage below.
                if (try self.data.overwriteStaged(self.io, k, a.offset, data)) |g| {
                    generation = g;
                    in_place = true;
                }
            }
            if (!in_place) {
                if (rec == null and a.offset == 0 and size == data.len) {
                    // Whole-image first write into a fresh file: pass `data`
                    // straight to the staging ring with zero heap allocation,
                    // zero zero-fill, and zero intermediate memcpy.
                    generation = self.data.stageImage(k, data, if (extending) .append else .none) catch |e| switch (e) {
                        error.NoSpaceLeft => return null,
                        else => |x| return x,
                    };
                } else {
                    const buf = try self.gpa.alloc(u8, @intCast(layout.ceilGrain(size)));
                    defer self.gpa.free(buf);
                    const got = try self.residentImage(local, rec, buf);
                    const image = rebuiltImage(buf, got, @intCast(a.offset), data, @intCast(size));
                    generation = self.data.stageImage(k, image, if (extending) .append else .none) catch |e| switch (e) {
                        error.NoSpaceLeft => return null,
                        else => |x| return x,
                    };
                }
            }
            // §L.6 for the staged arm: a size-neutral overwrite INSIDE the
            // image under the resident identity changes nothing the stored
            // layout record says (same size, same file id) — its only record
            // would be the Δ(mtime, ctime): the stamp parks under the shared
            // guard as a striped size-neutral write's does; nothing commits,
            // no journal bytes. The bytes are the ring's, durable at the
            // ino's fsync (the record's own law); a KILLPRIV write keeps the
            // transaction (its mode strip is a record).
            // THE RECORD'S SIZE IS THE IMAGE'S LENGTH: the promotion
            // dispatches on it and its inline arm clips the image to it
            // (`DataPlane.promoteInline`). A truncate-up raises the inode's
            // size alone, so a write inside the INODE's size but past the
            // record's image re-stages a longer image here and publishes
            // the size it rang (fstests generic/029: 5,120 B truncated to
            // 2,048 and back, the tail rewritten — the record said 2,048,
            // the promotion landed 2,048 bytes of the 5,120 B image, and
            // the tail read zeros after the remount). An in-place overwrite
            // never lengthens the image.
            const record_names_image = keep_identity and (in_place or rec.?.layout.size == size);
            if (record_names_image and end <= probe.size and self.times_park and a.write_flags & abi.FUSE_WRITE_KILL_SUIDGID == 0) {
                self.data.bumpWriteEpoch(local);
                {
                    var g = self.locks.lockManyUncancelable(self.io, &.{.{ .ino = local, .mode = .shared }}, &.{}) catch unreachable; // one request fits every plan
                    defer g.release(self.io);
                    try self.parkWriteTimes(local, 0);
                }
                self.dropLayoutLock(layout_lock);
                fuse_write_staged.inc();
                fuse_write_staged_parked.inc();
                write_admit.noteInlineWrite(data.len);
                return .{ .size = @intCast(data.len) };
            }
            var after: AfterCommit = .{};
            defer self.dropAfter(&after);
            if (!keep_identity) noteDisplaced(local, rec, &after);
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var v = try self.readHeld(local);
            const old_alloc = v.alloc_bytes;
            const new_l = Layout.staged(size, file_id, null);
            const new_alloc = layout.quotaBytes(new_l, self.block_size);
            try self.publishNoAlloc(t, local, rec, new_l, &.{});
            try self.stageInodePostlude(t, local, &v, size, a.write_flags, new_alloc);
            const delta_bytes = new_alloc -| old_alloc;
            if (delta_bytes != 0) {
                if (qres.active) {
                    try qres.stage(delta_bytes, 0, t);
                } else if (self.qsd) |q| {
                    try q.stageDebit(.{ .uid = v.uid, .gid = v.gid, .projid = v.projid }, delta_bytes, 0, t);
                }
            }
            self.holdAfter(&after);
            t_owned = false;
            self.commit(c, t) catch |e| {
                // A whole image under a FRESH identity will never be named:
                // it leaves. Under the file's own identity the re-stage
                // REPLACED the record the committed layout names (the ring
                // retired the old copy), so it stays — the old bytes with
                // this unacked write overlaid, never the ring empty under a
                // staged layout (the read's lost arm: zeros; generic/475 on
                // a FAILED volume). An in-place append stays too (the longer
                // image is the file's, its tail past the durable size
                // invisible).
                if (!in_place and !keep_identity) self.data.releaseStaged(k, generation);
                return e;
            };
            if (delta_bytes != 0) {
                if (qres.active) {
                    qres.finish();
                } else if (self.qsd) |q| {
                    q.recordBypassDebit(.{ .uid = v.uid, .gid = v.gid, .projid = v.projid }, delta_bytes, 0) catch {};
                }
            } else {
                qres.release();
            }
            self.data.bumpWriteEpoch(local);
            self.dropLayoutLock(layout_lock);
            _ = self.pending.retire(local);
            self.afterCommit(&after);
            fuse_write_staged.inc();
            write_admit.noteInlineWrite(data.len);
            return .{ .size = @intCast(data.len) };
        }

        /// The staged arm's rebuilt image in `buf`: the resident bytes
        /// `[0, got)`, ZEROS over every byte of `[got, size)` the resident
        /// image did not cover, then the write's bytes — `size` long. The
        /// zeros are explicit: `buf` is recycled memory, and a tenant read
        /// fills its grain's tail with the slot's dead bytes past the
        /// file's length. Both gaps are holes: the one before a write past
        /// EOF (fstests generic/075: a packed file truncated to an unaligned
        /// size, then written beyond EOF, read a dead write back) and the
        /// one after a write INSIDE an image shorter than the file — a
        /// truncate-up over a staged image raises the size alone, and the
        /// next in-image write rebuilt the tail from garbage (generic/127:
        /// copy_file_range read it out of the hole).
        fn rebuiltImage(buf: []u8, got: usize, offset: usize, data: []const u8, size: usize) []u8 {
            if (got < offset) @memset(buf[got..offset], 0);
            const write_end = offset + data.len;
            const tail_start = @max(got, write_end);
            if (tail_start < size) @memset(buf[tail_start..size], 0);
            @memcpy(buf[offset..write_end], data);
            return buf[0..size];
        }

        /// `write_admit.ParkHook.parked`: the op's station while the data
        /// plane parks it at the parked-buffer cap.
        fn stampParkedPool(ctx: *anyopaque) void {
            const c: *Ctx = @ptrCast(@alignCast(ctx));
            c.stage(.write_parked_pool);
        }

        /// A foreign-slot file's postlude: the size claim as ONE shipped
        /// record verb after the pieces were acked — a CLAIM
        /// (`SETATTR_SIZE_CLAIM`: the holder raises its size to it), never
        /// a size set: the holder's size path would land the extension
        /// law's zeros over the bytes this write's publish just bound (a
        /// joiner's `>>` read back zeros on both mounts). A move-class
        /// refusal records the landed write in the op's attempt state, so
        /// the move gate's re-issue re-runs this claim alone (decision 0003
        /// §X.2).
        fn shipSizeClaim(self: *Self, c: *Ctx, local: u64, wl: filesystem.MoveAttempt.WriteLanded) Error!filesystem.Written {
            if (c.move) |m| m.write_landed = null;
            const global = globalOf(local);
            // If the slot moved TO THIS MOUNT while the write's data bytes were
            // landing (or during a move-gate retry), `shipRecord` returns
            // `SlotMoved` forever because a holder never ships to itself. Apply
            // the landed write's size claim locally on this mount instead.
            if (!self.foreignSlot(global)) {
                return self.applyLandedSizeClaimLocal(c, local, wl);
            }
            const stamp = now();
            _ = self.shipRecord(global, .{ .setattr = .{ .size = wl.size_claim, .size_claim = true, .claim_epoch = wl.size_epoch, .mtime = stamp, .ctime = stamp } }) catch |e| {
                if (errors.isMoveClass(e)) if (c.move) |m| {
                    m.write_landed = wl;
                };
                return e;
            };
            fuse_write_striped.inc();
            return .{ .size = @intCast(wl.written) };
        }

        fn applyLandedSizeClaimLocal(self: *Self, c: *Ctx, local: u64, wl: filesystem.MoveAttempt.WriteLanded) Error!filesystem.Written {
            // The write's bytes and block-map bindings already landed and
            // barriered before `shipSizeClaim`. Under the exclusive inode lock,
            // commit the monotone size raise + times (matching `record_ship`'s
            // `SETATTR_SIZE_CLAIM`), preserving `m.write_landed` if the slot
            // moves away again before the commit lands.
            const t = self.beginExclusive(local, @src()) catch |e| {
                if (errors.isMoveClass(e)) if (c.move) |m| {
                    m.write_landed = wl;
                };
                return e;
            };
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var v = self.readHeld(local) catch |e| {
                if (errors.isMoveClass(e)) if (c.move) |m| {
                    m.write_landed = wl;
                };
                return e;
            };
            const target_size = @max(self.claimedSize(local, v), wl.size_claim);
            try self.stageInodePostlude(t, local, &v, target_size, 0, null);
            t_owned = false;
            self.commit(c, t) catch |e| {
                if (errors.isMoveClass(e)) if (c.move) |m| {
                    m.write_landed = wl;
                };
                return e;
            };
            _ = self.pending.retire(local);
            fuse_write_striped.inc();
            return .{ .size = @intCast(wl.written) };
        }

        /// The striped arm's payload: a held slot rides unmaterialized when
        /// the session can store it straight from the slot; a ring write's
        /// placed sever is adopted (or copied from); every other arm reads
        /// `data`.
        fn stripedPayload(self: *Self, a: filesystem.WriteArgs) Error!write_admit.Payload {
            if (a.held) |h| {
                if (self.data.canStoreHeld()) return .{ .slot = .{ .src = h.src, .ctx = h.ctx, .extract = h.extract } };
                return .{ .bytes = try self.payloadBytes(a) };
            }
            if (a.placed) |p| return .{ .placed = p };
            return .{ .bytes = a.data };
        }

        /// The striped arm off the admission's EXACT Shared snapshot
        /// (`WriteArgs.shared_size`; rung-10-write-iops): the file is striped
        /// on a passthrough set and the write ends within its claimed size,
        /// and under the ino's SHARED op guard neither can change — a size
        /// set, an extension and a layout transition each hold it exclusive
        /// — so the (3.7) layout lock (the inline, staged and promotion
        /// RMWs' guard) is not taken, the kind is not read, and the inode is
        /// read neither before the data I/O nor after it: the write is
        /// size-neutral by construction, its postlude parks the stamp alone
        /// (§L.6 — a claim of 0 under the max law leaves any parked claim
        /// standing, exactly what the record read would have re-parked), and
        /// the shape it would republish is the one it was admitted on.
        /// Measured on 4k randwrite QD32×4: the lock's FIFO courtesy convoyed
        /// one file's 32 writers (a ticked park per write) and the three KV
        /// reads were 2.4 µs of the 11 µs write handler.
        fn writeStripedShared(self: *Self, c: *Ctx, local: u64, a: filesystem.WriteArgs, size: u64, end: u64) Error!filesystem.Written {
            assert(end <= size);
            var reserved_holes = false;
            var first_blk: u32 = 0;
            var last_blk: u32 = 0;
            if (self.quotaEnforced() and a.offset < end) {
                first_blk = @intCast(a.offset / self.block_size);
                last_blk = @intCast((end - 1) / self.block_size);
                var any_hole = false;
                var b: u64 = first_blk;
                while (b <= last_blk) : (b += 1) {
                    if (self.data.boundAt(local, @intCast(b)) == .hole) {
                        any_hole = true;
                        break;
                    }
                }
                if (any_hole) {
                    const trip: quota_types.QuotaTriplet = if (self.data.cachedReadHead(local)) |h|
                        .{ .uid = h.uid, .gid = h.gid, .projid = h.projid }
                    else blk: {
                        const v = try self.readHeld(local);
                        break :blk .{ .uid = v.uid, .gid = v.gid, .projid = v.projid };
                    };
                    try self.reserveDataHoles(local, trip, c.uid, first_blk, last_blk);
                    reserved_holes = true;
                }
            }
            errdefer if (reserved_holes) self.abortDataHoles(local, first_blk, last_blk);
            const payload = try self.stripedPayload(a);
            c.stage(.write_admitted);
            const outcome = self.data.write(self.io, local, a.offset, payload, a.class, .{ .kind = .striped, .size = size, .map_resident = true }, .{ .ctx = c, .parked = &stampParkedPool }) catch |e| return writeError(e);
            if (reserved_holes) self.commitDataHoles(local, first_blk, last_blk);
            c.stage(.write_done);
            if (self.write_hold_pre_guard) self.holdPostlude();
            {
                // SHARED like `writeStriped`'s park arm: two parks commute.
                var g = self.locks.lockManyUncancelable(self.io, &.{.{ .ino = local, .mode = .shared }}, &.{}) catch unreachable; // one request fits every plan
                defer g.release(self.io);
                if (self.write_hold) self.holdPostlude();
                try self.parkWriteTimes(local, 0);
            }
            self.recallIfWatched(local);
            fuse_write_striped.inc();
            fuse_write_shared_snapshot.inc();
            return .{ .size = @intCast(outcome.written), .durable = outcome.pieces > 0 and outcome.count(.patch) == outcome.pieces };
        }

        /// The striped arm: a non-striped file promotes first (its resident
        /// payload DMA'd to its own block, the striped layout naming it
        /// published — block I/O before the type flip), then the data
        /// plane's admission per piece, then the inode's size claim.
        fn writeStriped(self: *Self, c: *Ctx, local: u64, a: filesystem.WriteArgs, rec: ?LayoutRec, kind: layout.Kind, end: u64, layout_lock: *?Data.LayoutGuard, cached_head: ?Data.CachedReadHead, promo_qres: *quota_qsd.QuotaReservation, promote_write_epoch: u64) Error!filesystem.Written {
            if (end > self.maxFileSize()) {
                fuse_write_u32_index_refused.inc();
                return error.FileTooBig;
            }
            const is_foreign = self.foreignSlot(globalOf(local));
            // A foreign-slot file's holder size epoch, off the token BEFORE
            // the size below: the claim carries it, and the holder refuses
            // the claim if a size set landed there since (a truncate crossed
            // this write).
            const claim_epoch = if (is_foreign) try self.foreignSizeEpoch(local) else 0;
            // Warm local striped file: `HeadTable` carries current `size`,
            // `flags`, and `(uid, gid, projid)` under `ino_witness` (only
            // regular files hold a striped layout), avoiding a `TREE_INODES`
            // lookup before the data write.
            const probe: InodeValue = if (kind == .striped and !is_foreign)
                if (cached_head orelse self.data.cachedReadHead(local)) |h|
                    .{ .mode = S.IFREG, .uid = h.uid, .gid = h.gid, .projid = h.projid, .size = h.size, .flags = h.flags }
                else
                    try self.readHeld(local)
            else
                try self.readHeld(local);
            try self.refuseWriteOn(probe, local, a);
            if (probe.mode & S.IFMT != S.IFREG) return error.InvalidArgument;
            // The base is the ACCEPTED size: a claim parked by an earlier
            // write whose bytes are not durable yet is the extension law's
            // mark (§AL.1) — its range is never this write's gap.
            var old_size = self.claimedSize(local, probe);
            // Re-check contended status after token/layout probes: if an
            // external recall landed while fetching the grant, route sub-block
            // writes straight to `ship_write` before touching the OST.
            const write_len = end - a.offset;
            if (is_foreign and self.foreign_write != null and self.foreign_claim_hold == null and self.isContendedForeign(local) and (write_len < self.block_size or a.offset % self.block_size != 0)) {
                self.dropLayoutLock(layout_lock);
                const bytes = try self.payloadBytes(a);
                if (try self.shipForeignWrite(c, local, a, bytes)) |res| {
                    self.markContendedForeign(local);
                    fuse_write_foreign_striped.inc();
                    fuse_write_striped.inc();
                    return .{ .size = res.written };
                }
                return error.SlotMoved;
            }
            const direct_slot = if (is_foreign) contendedSlotIdx(local) else 0;
            if (is_foreign) _ = self.foreign_direct_inflight[direct_slot].fetchAdd(1, .acq_rel);
            defer if (is_foreign) {
                _ = self.foreign_direct_inflight[direct_slot].fetchSub(1, .release);
            };
            // The promotion's layout RMW runs under the (3.7) guard the
            // write took; the data plane's own I/O below runs without it.
            // A foreign promotion that conflicts with a concurrent promotion,
            // staged write, or resize at the holder abandons its mint, marks
            // the file contended, and routes this write straight to the holder.
            if (kind != .striped) {
                if (try self.promoteToStriped(c, local, rec, probe.size, promo_qres, promote_write_epoch)) |sz| {
                    old_size = sz;
                } else {
                    self.markContendedForeign(local);
                    self.dropLayoutLock(layout_lock);
                    if (self.foreign_write != null and self.foreign_claim_hold == null) {
                        const bytes = try self.payloadBytes(a);
                        if (try self.shipForeignWrite(c, local, a, bytes)) |res| {
                            fuse_write_striped.inc();
                            return .{ .size = res.written };
                        }
                    }
                    return error.SlotMoved;
                }
            }
            self.dropLayoutLock(layout_lock);
            // Reserve striped hole blocks strictly AFTER `(3.7)` dropped and
            // BEFORE entering write-path level-(3) locks.
            var reserved_holes = false;
            var first_blk: u32 = 0;
            var last_blk: u32 = 0;
            if (!is_foreign and self.quotaEnforced() and a.offset < end) {
                first_blk = @intCast(a.offset / self.block_size);
                last_blk = @intCast((end - 1) / self.block_size);
                try self.reserveDataHoles(local, .{ .uid = probe.uid, .gid = probe.gid, .projid = probe.projid }, c.uid, first_blk, last_blk);
                reserved_holes = true;
            }
            errdefer if (reserved_holes) self.abortDataHoles(local, first_blk, last_blk);
            const conflict0 = if (is_foreign) self.data.conflictEpoch(local) else 0;
            const payload = try self.stripedPayload(a);
            c.stage(.write_admitted);
            const outcome = self.data.write(self.io, local, a.offset, payload, a.class, .{ .kind = .striped, .size = old_size, .map_resident = true }, .{ .ctx = c, .parked = &stampParkedPool }) catch |e| return writeError(e);
            if (reserved_holes) self.commitDataHoles(local, first_blk, last_blk);
            c.stage(.write_done);
            if (self.write_hold_pre_guard) self.holdPostlude();
            // The postlude: SIZE NEVER LEADS DATA — durably (the ordered law,
            // decision 0003 §AL.5): a size never becomes durable before the
            // bytes it makes readable (the gap's zeros included). A
            // foreign-slot file's claim is ONE shipped record verb, so its
            // custody lands and its data barrier runs first (its stamp
            // never parks here: the holder's record is the fold's authority).
            if (is_foreign) {
                self.data.flushCustody(self.io, local);
                if (self.data.conflictEpoch(local) != conflict0) {
                    // Conditional block-delta merge conflicted with another
                    // concurrent writer on the same block: mark contended and
                    // apply directly at the holder under its block lock.
                    self.markContendedForeign(local);
                    if (self.foreign_write != null) {
                        const bytes = try self.payloadBytes(a);
                        if (try self.shipForeignWrite(c, local, a, bytes)) |res| {
                            fuse_write_striped.inc();
                            return .{ .size = res.written };
                        }
                        return error.SlotMoved;
                    }
                    return error.Deferred;
                }
                if (self.data.hasWriteCustody(local)) {
                    // `flushCustody` left foreign custody parked (transient
                    // merge refusal or mid-write slot move): never ack a
                    // foreign write whose bytes have not landed at the holder.
                    return if (!self.foreignSlot(globalOf(local))) error.SlotMoved else error.Deferred;
                }
                try self.data.barrierData(self.io, &.{local});
                if (self.foreign_claim_hold) |path| if (!self.foreign_claim_held.swap(true, .acq_rel)) holdClaimOnFifo(self.io, local, path);
                return self.shipSizeClaim(c, local, .{ .size_claim = outcome.size_claim, .written = outcome.written, .size_epoch = claim_epoch });
            }
            // The claim this write parked (0 = none): a foreign member's
            // grant must see it before the ack (`landIfWatched`).
            var parked_claim: u64 = 0;
            if (self.times_park and a.write_flags & abi.FUSE_WRITE_KILL_SUIDGID == 0) {
                // §L.6: a size-neutral write's only record would be the
                // 76 B Δ(mtime, ctime) — park the stamp (fold-visible; the
                // drain journals it). An EXTENDING write parks its size
                // claim with it: the drain journals the claim once its
                // bytes are durable (§AL.5). Nothing commits, so the guard
                // is SHARED: two parks commute (a max per field), and every
                // RMW of the parked entry or the stored record — the drain,
                // setattr, absorb — takes it exclusive (rung-10-rangelock).
                var g = self.locks.lockManyUncancelable(self.io, &.{.{ .ino = local, .mode = .shared }}, &.{}) catch unreachable; // one request fits every plan
                defer g.release(self.io);
                if (self.write_hold) self.holdPostlude();
                const v: InodeValue = if (self.data.cachedReadHead(local)) |h|
                    .{ .size = h.size }
                else
                    try self.readHeld(local);
                const size = @max(self.claimedSize(local, v), self.sizeClaimOf(local, outcome));
                parked_claim = if (size > v.size) size else 0;
                try self.parkWriteTimes(local, parked_claim);
            } else {
                const t = try self.beginExclusive(local, @src());
                var t_owned = true;
                errdefer if (t_owned) self.store.abandon(t);
                if (self.write_hold) self.holdPostlude();
                var v = try self.readHeld(local);
                const size = @max(self.claimedSize(local, v), self.sizeClaimOf(local, outcome));
                const claim: u64 = if (size > v.size) size else 0;
                // Strict cadence (an ack is durable): the bytes land and
                // their barrier runs before the claim commits. A KILLPRIV
                // write's record carries the durable size; its claim parks.
                if (!self.times_park and claim != 0) try self.data.fsync(self.io, local, null);
                try self.stageInodePostlude(t, local, &v, if (self.times_park) v.size else size, a.write_flags, null);
                t_owned = false;
                try self.commit(c, t);
                _ = self.pending.retire(local);
                if (self.times_park and claim != 0) {
                    try self.parkWriteTimes(local, claim);
                    parked_claim = claim;
                }
            }
            if (parked_claim != 0) try self.landIfWatched(c, local, parked_claim) else self.recallIfWatched(local);
            fuse_write_striped.inc();
            return .{ .size = @intCast(outcome.written) };
        }

        const O_APPEND_BIT: u32 = @bitCast(linux.O{ .APPEND = true });

        /// Ship `bytes` in ≤ `SHIP_WRITE_MAX` chunks to the file's slot holder.
        /// Returns `null` if a redirect moved the slot to this mount.
        fn shipForeignWrite(self: *Self, c: *Ctx, local: u64, a: filesystem.WriteArgs, bytes: []const u8) Error!?sym_xv.record_ship.WriteFace.WriteResult {
            const fw = self.foreign_write orelse return null;
            var wflags: u16 = 0;
            if (a.flags & O_APPEND_BIT != 0) wflags |= wire_verbs.SHIP_WRITE_APPEND;
            if (a.flags & SYNC_FLAGS != 0) wflags |= wire_verbs.SHIP_WRITE_SYNC;
            if (a.write_flags & abi.FUSE_WRITE_KILL_SUIDGID != 0) wflags |= wire_verbs.SHIP_WRITE_KILL_SUIDGID;
            if (c.uid == 0) wflags |= wire_verbs.SHIP_WRITE_CALLER_ROOT;
            var total_written: u32 = 0;
            var last_size: u64 = 0;
            var last_inode: ?InodeValue = null;
            var pos: usize = 0;
            while (pos < bytes.len or (bytes.len == 0 and pos == 0)) {
                const take = @min(bytes.len - pos, @as(usize, wire_verbs.SHIP_WRITE_MAX));
                const chunk = bytes[pos .. pos + take];
                const res = (fw.write(fw.ctx, globalOf(local), a.offset + pos, chunk, wflags) catch |e| return self.heldErr(local, e, &fuse_estale_ship_gone)) orelse return null;
                total_written += res.written;
                last_size = res.new_size;
                last_inode = res.inode;
                pos += take;
                if (bytes.len == 0) break;
            }
            return .{ .written = total_written, .new_size = last_size, .inode = last_inode };
        }

        /// Recall remote tokens on a size-neutral local write (W1 in-place
        /// patch or parked RAM overwrite) when any peer may hold a grant
        /// (`shared_write_model.W1Watch`). Zero-cost (1 atomic load) when unshared.
        fn recallIfWatched(self: *Self, local: u64) void {
            const w = self.foreign_watch orelse return;
            if (!w.mayHoldLive(local)) return;
            if (w.recall) |r| r(w.ctx, local);
        }

        /// THE WATCHED EXTENSION (the writer half of register-then-check,
        /// `tokens/extension_watch_model.zig`): a size claim parked on a
        /// file a foreign member holds a grant on lands — its custody, then
        /// the claim journaled behind the data barrier (§AL.5) — before the
        /// write is acked, and the journal's pass recalls the grant, so the
        /// member's next append re-grants and takes THIS end of file. A
        /// parked claim commits nothing, so nothing else recalls the
        /// member: alternating appends from two members overwrote each
        /// other at a stale EOF (45 of 54 bytes lost). The filter is read
        /// AFTER the park released the pending stripe's lock — the pairing
        /// with the grant's post-registration check under that lock. No
        /// member holding a grant costs one relaxed load.
        fn landIfWatched(self: *Self, c: *Ctx, local: u64, claim: u64) Error!void {
            const w = self.foreign_watch orelse return;
            if (!w.held(w.ctx, local)) return;
            fuse_write_watched_landings.inc();
            self.data.flushCustody(self.io, local);
            _ = try self.drainTimesOf(c, local, claim);
        }

        /// The grant's post-registration check (`tokens.table.PrepareSeam.
        /// pending`): a size claim parked on `local`, read UNDER the
        /// pending stripe's lock — never the map's relaxed count, which
        /// pairs with nothing.
        pub fn claimParked(self: *Self, local: u64) bool {
            const t = self.pending.parked(local) orelse return false;
            return t.size != 0;
        }

        /// The postlude-hold seam's park: registered on the release BEFORE
        /// `write_held` is published (the test's cue), so a release never
        /// lands in a window the park misses.
        fn holdPostlude(self: *Self) void {
            var n = self.write_hold_release.notified();
            _ = n.enable(self.io);
            _ = self.write_held.fetchAdd(1, .release);
            n.waitUncancelable(self.io);
            _ = self.write_held.fetchSub(1, .release);
        }

        /// The size a landed write may claim, judged under the postlude's
        /// `I{ino}` guard: its end — unless a size-setting commit of the
        /// ino landed since its bytes did (the plane's size epoch moved
        /// past the landing's stamp). The truncate clipped the map and the
        /// claim the end would have raised; the bytes past its cut are
        /// gone by the only serialization left ("write, then truncate"),
        /// so the write claims nothing and the size stands as the truncate
        /// set it (fstests generic/075, 112: fsx's `Size error` right after
        /// a truncate down).
        fn sizeClaimOf(self: *Self, local: u64, outcome: write_admit.Outcome) u64 {
            if (!self.data.sizeSetSince(local, outcome.size_epoch)) return outcome.size_claim;
            fuse_write_size_claims_dropped.inc();
            return 0;
        }

        /// The data plane's write verdicts as the filesystem's.
        fn writeError(e: write_admit.Error) Error {
            return switch (e) {
                error.NoSpaceLeft => error.NoSpaceLeft,
                error.QuotaExceeded => error.QuotaExceeded,
                error.InputOutput => error.InputOutput,
                error.VolumeFailed => error.VolumeFailed,
                error.WriterGuardFenced => error.WriterGuardFenced,
                error.Held => error.Held,
                error.OutOfMemory => error.OutOfMemory,
                error.WorkerShutdown => error.WorkerShutdown,
                error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
                error.FileTooBig => error.FileTooBig,
            };
        }

        /// The write's stamp parked as `local`'s pending refinement (under
        /// the caller's `I{ino}` guard — `PendingTimes`' per-ino law): the
        /// signed monotone max, the same law `fold` serves it by. A park
        /// that crosses the cap wakes the drain ahead of its tick.
        fn parkWriteTimes(self: *Self, local: u64, claim: u64) Error!void {
            const stamp = now();
            switch (try self.pending.parkClaim(local, .{ .mtime = stamp, .ctime = stamp, .size = claim })) {
                .parked => {},
                .parked_wake_drain => self.times_drain_wake.notifyOne(self.io),
            }
            fuse_write_times_parked.inc();
        }

        /// A create's or unlink's parent stamp parked as the parent's
        /// pending refinement (decision 0003 §AV), under the op's SHARED
        /// `I{parent}` guard — parks commute — before its entry commits:
        /// the parent's `mtime`/`ctime` move with the name, never behind
        /// it, and a refused commit leaves at most a harmless advance the
        /// drain journals. The same law as `parkWriteTimes`: fold-visible
        /// on every read, journaled within one flush interval, by
        /// `fsyncdir` and the dismount; the cap wakes the drain early.
        fn parkParentTimes(self: *Self, parent: u64, stamp: u64) Error!void {
            switch (try self.pending.park(parent, stamp, stamp)) {
                .parked => {},
                .parked_wake_drain => self.times_drain_wake.notifyOne(self.io),
            }
            fuse_parent_times_parked.inc();
        }

        /// The stored record UNFOLDED (null when absent): the drain's base —
        /// `economy.drainDelta` measures the parked stamp's advance against
        /// what is durable, and a folded read would already carry it.
        fn readInodeStored(self: *Self, ino: u64) Error!?InodeValue {
            const bytes = (self.store.lookup(self.gpa, key.TREE_INODES, &key.inodeKey(ino)) catch |e| return storeErr(e)) orelse return null;
            defer self.gpa.free(bytes);
            return InodeValue.decode(bytes) catch return error.InputOutput;
        }

        /// Commit one drain batch under ONE canonical exclusive plan (the
        /// ordinary op's width, `dlm.max_requests`): the members whose
        /// stamp still advances the stored record are staged (the rest —
        /// destroyed, or superseded by a committed write — carry nothing);
        /// then every member is retired IF its parked stamp is still the one
        /// drained — the guards drop at the commit's terminal outcome, and a
        /// write that parked a newer stamp before the retire keeps it for
        /// the next drain. A failed commit keeps the batch parked for the
        /// next trigger — except a slot that moved to another appender
        /// (`SlotMoved`), whose refinements this mount can never commit:
        /// those are dropped and counted (`meta_kv_times_echo_foreign_
        /// dropped`), never left to refuse every later batch at the door.
        /// `landed`: a size every byte below which a durability point's own
        /// data leg landed (the claim it found at its entry; 0 for the
        /// cadence) — a floor a concurrent write lowered never clips it.
        /// How the plan's guards are taken: parked for (every committer's
        /// right) or try-only (the slot handover's step-0 drain, which must
        /// never wait: `tryLockPlan`).
        const DrainLocking = enum { park, try_only };

        fn drainTimesBatch(self: *Self, c: *Ctx, batch: []const u64, landed: u64, locking: DrainLocking) Error!u64 {
            assert(batch.len <= dlm.max_requests);
            // The ordered law (§AL.5), BEFORE the guards ((3) is below 4a):
            // each claim as it stands, then its custody floor (every byte
            // under the claim was in custody before the claim parked), then
            // ONE data barrier over the claimants' touched namespaces. The
            // drain journals `min(claim, max(floor, landed))`; a clipped
            // claim stays.
            var claims: [dlm.max_requests]u64 = @splat(0);
            var claimants: [dlm.max_requests]u64 = undefined;
            var n_claimants: usize = 0;
            if (self.data_live) for (batch, claims[0..batch.len]) |ino, *cl| {
                const claim = self.pending.claimOf(ino);
                if (claim == 0) continue;
                // A claim below `landed` was retired by a size-setting
                // commit and parked anew since: its bytes are not the leg's.
                const leg: u64 = if (claim >= landed) landed else 0;
                cl.* = @min(claim, @max(self.data.custodyFloor(self.io, ino), leg));
                claimants[n_claimants] = ino;
                n_claimants += 1;
            };
            if (n_claimants != 0) try self.data.barrierData(self.io, claimants[0..n_claimants]);
            if (self.drain_hold) self.holdPostlude();
            var plan: economy.GuardPlan = .{};
            for (batch) |ino| {
                plan.inode_reqs[plan.inode_len] = .{ .ino = ino, .mode = .exclusive };
                plan.inode_len += 1;
            }
            const held = switch (locking) {
                .park => try self.lockPlan(&plan),
                // The handover's drain: a contended plan stays parked for the
                // cadence's next drain; nothing was taken from `pending`.
                .try_only => (try self.tryLockPlan(&plan)) orelse {
                    fuse_times_drain_lock_busy.inc();
                    return 0;
                },
            };
            const t = try self.beginWith(held, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var drained: [dlm.max_requests]?economy.Times = @splat(null);
            var staged: u64 = 0;
            for (batch, 0..) |ino, i| {
                const parked = self.pending.parked(ino) orelse continue;
                var journal = parked;
                // The snapshot's value was read BEFORE the guards: a
                // size-setting commit that crossed the window clipped (or
                // retired, and a later stamp re-parked) the claim, so the
                // journaled size is capped by the claim AS IT STANDS here —
                // never the pre-truncate end over the new size (fstests
                // generic/075, 112: fsx's `Size error` right after a
                // truncate down).
                journal.size = @min(parked.size, claims[i]);
                // A claim journaled whole retires with the stamp; a clipped
                // (or newer) one stays parked for the next pass.
                if (journal.size == parked.size) drained[i] = parked;
                if ((try economy.stageDrainMember(t, ino, journal, try self.readInodeStored(ino))) == .staged) staged += 1;
            }
            t_owned = false;
            if (staged == 0) {
                self.store.abandon(t);
            } else self.commit(c, t) catch |e| {
                if (e != error.SlotMoved) return e;
                for (batch) |ino| _ = self.pending.retire(ino);
                sym_handover.stats.meta_kv_times_echo_foreign_dropped.add(batch.len);
                return 0;
            };
            for (batch, drained[0..batch.len]) |ino, d| if (d) |times| {
                _ = self.pending.retireIfStill(ino, times);
            };
            if (staged != 0) economy.noteDrainCommitted(staged);
            return staged;
        }

        /// Every ino holding a parked size claim lands its write custody, so
        /// the next drain journals the claim whole (§AL.5): the dismount
        /// and the handover's step 0 — a claim is never dropped with its
        /// bytes still in RAM.
        /// The dismount's landing pass (charter §8 `umount`: an orderly
        /// unmount leaves no acked write in RAM): EVERY write custody of
        /// the mount lands — the size claimants' (§AL.5: their claims
        /// journal behind it in the times drain that follows) and the
        /// size-neutral writers' (an overwrite inside a file under the
        /// write-back timer parks custody and no claim, §AJ: close is no
        /// durability point, so the unmount is — the pass that landed the
        /// claimants alone left such a tail in RAM, fstests generic/029).
        fn landCustody(self: *Self) void {
            if (!self.data_live or !self.data.hasVolumes()) return;
            self.data.flushAllCustody(self.io);
        }

        /// THE TIMES DRAIN (decision 0003 §L.6; charter §5.2 "Journal
        /// economy"): every parked refinement — the write path's stamps,
        /// the absorbed SETATTR echoes — made durable in batched Δ commits,
        /// `dlm.max_requests` inos per entry. Run by the daemon's cadence
        /// (the flush interval; the cap wakes it early), by `fsyncdir` and
        /// the dismount ahead of their barriers, and by tests. Returns the
        /// refinements made durable. A refinement is one inode record,
        /// whole on its home: the snapshot drains one home at a time (an
        /// entry spanning two members is the facade's refusal, and one
        /// holding another holder's ino is its door's).
        pub fn drainPendingTimes(self: *Self, c: *Ctx) Error!u64 {
            var total: u64 = 0;
            // The tick's population, once: an ino re-parked while the tick
            // drains is the next tick's (the cadence's bound), never this
            // one's again.
            var parked: std.ArrayList(u64) = .empty;
            defer parked.deinit(self.gpa);
            try self.pending.snapshotParked(self.gpa, &parked);
            // A foreign-slot ino's refinement is its holder's to journal:
            // the only one a read here parks is an access stamp, shipped
            // (the batches below are this mount's own records).
            var n_local: usize = 0;
            for (parked.items) |ino| {
                if (self.foreignSlot(globalOf(ino))) {
                    self.shipAtimeTouch(ino);
                    continue;
                }
                parked.items[n_local] = ino;
                n_local += 1;
            }
            var rest_all: []u64 = parked.items[0..n_local];
            while (rest_all.len != 0) {
                var rest = rest_all[0..@min(rest_all.len, economy.PENDING_TIMES_DRAIN_BATCH)];
                rest_all = rest_all[rest.len..];
                while (rest.len != 0) {
                    // rest[0]'s home-mates to the front.
                    var n: usize = 1;
                    for (1..rest.len) |j| {
                        if (self.spansHomes(&.{ globalOf(rest[0]), globalOf(rest[j]) })) continue;
                        std.mem.swap(u64, &rest[n], &rest[j]);
                        n += 1;
                    }
                    var i: usize = 0;
                    while (i < n) : (i += dlm.max_requests) {
                        total += try self.drainTimesBatch(c, rest[i..@min(i + dlm.max_requests, n)], 0, .park);
                    }
                    rest = rest[n..];
                }
            }
            return total;
        }

        /// THE HANDOVER'S STEP 0 (`sym_handover.TimesDrain`; charter §5.5):
        /// every stamp parked on an inode of routing slot `slot` committed
        /// as a Δ while this holder's door still admits the slot's commits,
        /// `dlm.max_requests` inos per entry; the other slots' stamps stay
        /// for the cadence. Returns the refinements made durable. The guards
        /// are taken try-only: this runs on the slot cadence's one pass,
        /// which must never wait — a batch whose plan is contended (a
        /// committer parked on the ring's admission holds its guards) stays
        /// parked for the next drain (`times_drain_lock_busy`).
        pub fn drainPendingTimesOfSlot(self: *Self, c: *Ctx, slot: u16) Error!u64 {
            // Flush ALL write-side data custody in `slot` (staged residents,
            // parked blocks, open overlays, rewrite epochs + data barrier)
            // while the door still admits layout publish commits, covering
            // size-neutral overwrites as well as size-extending claims (§AL.5).
            // Skip the data flush when a local write is actively in flight on
            // this slot (Step 1c defers cleanly); the try-only times drain
            // below never blocks.
            const write_active = self.hasActiveSlotWrites(slot, .acquire);
            if (!write_active and self.data_live and self.data.hasVolumes()) {
                if (@hasDecl(Data, "flushCustodyInSlot")) {
                    self.data.flushCustodyInSlot(self.io, slot);
                } else {
                    var claim_inos: std.ArrayList(u64) = .empty;
                    defer claim_inos.deinit(self.gpa);
                    try self.pending.parkedOfSlot(self.gpa, route_table.forestSlotOf(slot), &claim_inos);
                    for (claim_inos.items) |ino| {
                        if (self.pending.claimOf(ino) != 0) self.data.flushCustody(self.io, ino);
                    }
                }
            }
            var inos_of_slot: std.ArrayList(u64) = .empty;
            defer inos_of_slot.deinit(self.gpa);
            try self.pending.parkedOfSlot(self.gpa, route_table.forestSlotOf(slot), &inos_of_slot);
            var total: u64 = 0;
            var i: usize = 0;
            while (i < inos_of_slot.items.len) : (i += dlm.max_requests) {
                total += try self.drainTimesBatch(c, inos_of_slot.items[i..@min(i + dlm.max_requests, inos_of_slot.items.len)], 0, .try_only);
            }
            return total;
        }

        /// Handover Step 1c (`sym_handover.TimesDrain.isSlotDataClean`):
        /// called AFTER `door.beginRelease(slot)` (`.releasing`, SeqCst) and
        /// `door.drain(slot)`. True iff no local write is active on `slot`,
        /// no unlanded write custody sits in `DataPlane` for `slot`, and no
        /// un-journaled size claim remains parked in `PendingTimes` for `slot`.
        pub fn isSlotDataClean(self: *Self, slot: u16) bool {
            // SeqCst loads pair with `SlotWriteGate.enter`'s SeqCst fetchAdd
            // and `SlotWriteGate.release`'s release fetchSub across every lane.
            if (self.hasActiveSlotWrites(slot, .seq_cst)) return false;
            if (self.data_live and self.data.hasVolumes()) {
                if (@hasDecl(Data, "hasWriteCustodyInSlot")) {
                    if (self.data.hasWriteCustodyInSlot(slot)) return false;
                }
            }
            if (self.pending.hasClaimInSlot(route_table.forestSlotOf(slot))) return false;
            return true;
        }

        /// The holder's truncate face (decision 0003 §AL.6): a non-holder's
        /// shipped size change runs THIS filesystem's size path — the
        /// settle, the clip, the extension zeros — on the wire service's
        /// own op context.
        pub fn servedTruncateFace(self: *Self) sym_xv.record_ship.TruncateFace {
            return .{
                .ctx = self,
                .truncate = &servedTruncate,
                .truncate_as = &servedTruncateAs,
                .settle_custody = &servedSettleCustody,
                .stale_claim = &servedStaleClaim,
                .deleted = &servedDeleted,
            };
        }

        /// Holder-side `ship_write` / `ship_fsync` face (`record_ship.WriteFace`).
        pub fn servedWriteFace(self: *Self) sym_xv.record_ship.WriteFace {
            return .{ .ctx = self, .write = &servedWrite, .fsync = &servedFsync };
        }

        fn servedWrite(ctx: *anyopaque, global: u64, offset: u64, data: []const u8, flags: u16) sym_xv.record_ship.WriteFace.WriteResultError!sym_xv.record_ship.WriteFace.WriteResult {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const local = localOf(global) catch return error.InvalidArgument;
            if (self.slotReleasingOrForeign(global)) return error.SlotMoved;
            if (self.deletedHere(local)) return error.Gone;
            const is_append = flags & wire_verbs.SHIP_WRITE_APPEND != 0;
            if (data.len == 0) {
                const cur = (self.readInodeOpt(local) catch return error.Io) orelse return error.Gone;
                return .{ .written = 0, .written_offset = offset, .new_size = self.claimedSize(local, cur), .inode = cur };
            }
            // Level-1 per-inode op guard — the SAME admission law local FUSE
            // writes take (`lifecycle.zig` `.write`): extending, non-striped,
            // and `O_APPEND` writes take `.exclusive` (serializing `old_size`
            // → `zeroExtension` → `data.write` → `parkWriteTimes` and
            // `promoteToStriped` against local writes and sibling `ship_write`s);
            // within-EOF striped writes take `.shared` so multi-block rewrites
            // stay parallel.
            var excl_guard: ?op_guard.Guard = null;
            defer if (excl_guard) |g| g.release(self.io);
            var adm: ?op_guard.Admission = null;
            defer if (adm) |a| a.release(self.io);
            var class: op_guard.Class = .entire_op;
            var shared_size: ?u64 = null;
            if (is_append) {
                if (self.op_guards) |guards| excl_guard = guards.acquire(self.io, global, .exclusive);
            } else {
                const end = op_guard.validateRange(offset, data.len, self.maxFileSize()) catch return error.FileTooBig;
                if (self.op_guards) |guards| {
                    var a = op_guard.admitWrite(guards, self.io, self.op_probe, self.op_shared_enabled, global, offset, end);
                    const candidate: op_guard.Class = if (a.shared_snapshot) |snap| op_guard.classify(snap.classifyInput(end)) else .entire_op;
                    class = a.finalize(candidate);
                    shared_size = if (class == .shared and a.shared_snapshot.?.striped_passthrough) a.shared_snapshot.?.meta_size else null;
                    adm = a;
                }
            }
            // Re-check ownership AFTER acquiring `op_guard`: if the slot moved
            // or started releasing while waiting on `op_guard`, answer
            // `SlotMoved` immediately rather than forwarding an RPC or entering
            // `DataPlane` while holding `op_guard`.
            if (self.slotReleasingOrForeign(global)) return error.SlotMoved;
            if (is_append) self.append_ship_lock.lockUncancelable(self.io);
            defer if (is_append) self.append_ship_lock.unlock(self.io);
            var eff_offset = offset;
            if (is_append) {
                const cur = (self.readInodeOpt(local) catch return error.Io) orelse return error.Gone;
                eff_offset = self.claimedSize(local, cur);
            }
            var open_flags: u32 = 0;
            if (is_append) open_flags |= O_APPEND_BIT;
            if (flags & wire_verbs.SHIP_WRITE_SYNC != 0) open_flags |= SYNC_FLAGS;
            var write_flags: u32 = 0;
            if (flags & wire_verbs.SHIP_WRITE_KILL_SUIDGID != 0) write_flags |= abi.FUSE_WRITE_KILL_SUIDGID;
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            const caller_uid: u32 = if (flags & wire_verbs.SHIP_WRITE_CALLER_ROOT != 0) 0 else 1;
            var c: Ctx = .{ .unique = 0, .uid = caller_uid, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{}, .served = true };
            const w = self.write(&c, .{
                .ino = global,
                .fh = 0,
                .offset = eff_offset,
                .data = data,
                .class = class,
                .shared_size = shared_size,
                .write_flags = write_flags,
                .flags = open_flags,
            }) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.SlotMoved => error.SlotMoved,
                error.StaleHandle, error.FileNotFound => error.Gone,
                error.Deferred => error.Deferred,
                error.PermissionDenied, error.AccessDenied => error.PermissionDenied,
                error.FileTooBig => error.FileTooBig,
                error.NoSpaceLeft => error.NoSpaceLeft,
                error.QuotaExceeded => error.QuotaExceeded,
                error.InvalidArgument => error.InvalidArgument,
                else => error.Io,
            };
            if (self.opens) |opens| {
                if (w.durable) {
                    opens.noteDurableWrite(global);
                } else {
                    opens.noteWrite(global, clock.monotonicNs()) catch {
                        self.closeDrain(&c, local) catch {};
                    };
                }
            }
            if (shared_size) |ss| {
                return .{ .written = w.size, .written_offset = eff_offset, .new_size = ss, .inode = null };
            }
            if (!is_append) {
                const sz = @max(self.pending.claimOf(local), eff_offset + w.size);
                return .{ .written = w.size, .written_offset = eff_offset, .new_size = sz, .inode = null };
            }
            const after = self.readInodeOpt(local) catch null;
            const sz: u64 = if (after) |v| self.claimedSize(local, v) else eff_offset + w.size;
            return .{ .written = w.size, .written_offset = eff_offset, .new_size = sz, .inode = after };
        }

        fn servedFsync(ctx: *anyopaque, global: u64, datasync: bool) sym_xv.record_ship.WriteFace.WriteResultError!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const local = localOf(global) catch return error.InvalidArgument;
            if (self.slotReleasingOrForeign(global)) return error.SlotMoved;
            if (self.deletedHere(local)) return error.Gone;
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{} };
            self.fsync(&c, .{ .ino = global, .fh = 0, .datasync = datasync }) catch |e| return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.SlotMoved => error.SlotMoved,
                error.StaleHandle, error.FileNotFound => error.Gone,
                error.Deferred => error.Deferred,
                error.NoSpaceLeft => error.NoSpaceLeft,
                error.QuotaExceeded => error.QuotaExceeded,
                else => error.Io,
            };
        }

        /// THE CLAIM'S EPOCH (the holder's half): a non-holder's write
        /// claimed under size epoch `epoch` — if a size-setting commit
        /// landed here since, the truncate wins ("write, then truncate"):
        /// the claim is refused and THIS mount's size path runs at the
        /// current size, clipping any block the claimer's publish bound
        /// past the cut after it (`max(size, claim)` regrew the file over
        /// clipped blocks). True = refused.
        fn servedStaleClaim(ctx: *anyopaque, global: u64, epoch: u64) errors.Error!bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            const local = try localOf(global);
            // The wire's epoch is biased by one (`GrantPageHead.size_epoch`).
            if (epoch == 0 or !self.data.hasVolumes() or !self.data.sizeSetSince(local, epoch - 1)) return false;
            const g: ?op_guard.Guard = if (self.op_guards) |guards| guards.acquire(self.io, global, .exclusive) else null;
            defer if (g) |guard| guard.release(self.io);
            if (self.slotReleasingOrForeign(global)) return error.SlotMoved;
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{}, .served = true };
            const v = try self.readInode(local);
            _ = try self.setattr(&c, .{ .ino = global, .attr = .{ .size = self.claimedSize(local, v) } });
            return true;
        }

        /// The holder's size epoch a foreign-slot file's token page carried
        /// (0 = no page: the claim is never judged).
        fn foreignSizeEpoch(self: *Self, local: u64) Error!u64 {
            const served = (try self.tokenServe(local, .{})) orelse return 0;
            defer served.release(self.io);
            const e = served.entry orelse return 0;
            return e.size_epoch;
        }

        /// `SQUEEZEFS_TEST_FOREIGN_CLAIM_HOLD`: park until a writer opens
        /// `path` (the test's release).
        fn holdClaimOnFifo(io: Io, local: u64, path: []const u8) void {
            log.info("foreign write of ino {d}: SQUEEZEFS_TEST_FOREIGN_CLAIM_HOLD — holding between its publish and its claim until a writer opens {s}", .{ local, path });
            const f = Io.Dir.cwd().openFile(io, path, .{}) catch |e| {
                log.warn("foreign write of ino {d}: the claim hold could not open {s} ({t}); not holding", .{ local, path, e });
                return;
            };
            f.close(io);
        }

        fn servedTruncate(ctx: *anyopaque, global: u64, size: u64) errors.Error!void {
            return servedTruncateAs(ctx, global, size, true);
        }

        fn servedTruncateAs(ctx: *anyopaque, global: u64, size: u64, caller_root: bool) errors.Error!void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            // Same level-1 exclusive op_guard as local FUSE `setattr(size)`
            // (`lifecycle.zig`) so a foreign truncate never races a local
            // shared/extending write.
            const g: ?op_guard.Guard = if (self.op_guards) |guards| guards.acquire(self.io, global, .exclusive) else null;
            defer if (g) |guard| guard.release(self.io);
            if (self.slotReleasingOrForeign(global)) return error.SlotMoved;
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var c: Ctx = .{ .unique = 0, .uid = if (caller_root) 0 else 1, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{}, .served = true };
            _ = try self.setattr(&c, .{ .ino = global, .attr = .{ .size = size } });
        }

        fn servedSettleCustody(ctx: *anyopaque, global: u64) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (!self.data_live or !self.data.hasVolumes()) return;
            const local = localOf(global) catch return;
            if (self.data.hasWriteCustody(local)) self.data.flushCustody(self.io, local);
        }

        /// THE GRANT'S LANDING (charter §5.5 tokens, §6.1 coherence —
        /// Lustre's "the writer flushes when another client reads", for
        /// every custody, the write cache's residents being the plane's
        /// `recallResidents`): before a foreign member's grant of `local` is
        /// served, this holder's write custody of it lands (the parked
        /// blocks, extents, overlay records, the rewrite epoch) and its
        /// parked size claim and stamps journal behind their data barrier
        /// (§AL.5's order), so the page carries the size this holder's
        /// acked writes made AND a layout naming their bytes. Before this
        /// law the page carried the stored record alone: a joiner's `>>`
        /// took its offset from the size before the holder's un-journaled
        /// claim and landed over the holder's bytes (a 100 KiB unsynced
        /// file read back as the joiner's 17 bytes). An ino with neither
        /// costs two probes. A drain that fails leaves the claim parked
        /// for the cadence, said and counted; the grant serves what stands.
        pub fn landForGrant(self: *Self, local: u64) void {
            if (!self.data_live or !self.data.hasVolumes()) return;
            const found = self.pending.claimOf(local);
            if (found == 0 and !self.data.hasWriteCustody(local)) return;
            fuse_grant_landings.inc();
            self.data.flushCustody(self.io, local);
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{} };
            _ = self.drainTimesOf(&c, local, found) catch |e| {
                fuse_grant_landing_drain_failures.inc();
                log.warn("kv_fs: ino {d}'s size claim did not journal before a foreign grant ({t}); the page carries the stored size, the cadence retries", .{ local, e });
            };
        }

        /// THE LOCK'S LANDING (decision 0005 §6): the same, before a write lock
        /// on `global` is given up — the next holder may be another mount.
        pub fn landForUnlock(self: *Self, global: u64) void {
            self.landForGrant(localOf(global) catch return);
        }

        /// The data plane's view of a parked size claim (§AL.5).
        fn claimSeam(ctx: *anyopaque, ino: u64) u64 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.pending.claimOf(ino);
        }

        /// Handover Step 0 corpse drain: destroy every gathered corpse belonging
        /// to routing slot `slot` BEFORE the slot leaves this holder, so corpses
        /// never orphan in the moved slot tree nor trigger `SlotMoved` on the
        /// reclaim cadence later.
        pub fn drainCorpsesOfSlot(self: *Self, c: *Ctx, slot: u16) void {
            if (self.destroysHeld()) return;
            while (true) {
                var batch: [RECLAIM_BATCH]u64 = undefined;
                var n: usize = 0;
                {
                    self.reclaim_lock.lock();
                    defer self.reclaim_lock.unlock();
                    var i: usize = 0;
                    while (i < self.reclaim.items.len and n < RECLAIM_BATCH) {
                        if (route_table.slotOfEffective(self.reclaim.items[i]) == slot) {
                            batch[n] = self.reclaim.swapRemove(i);
                            n += 1;
                        } else {
                            i += 1;
                        }
                    }
                }
                if (n == 0) return;
                var deferred: Deferred = .{};
                defer self.noteCorpsesDone(n);
                self.destroyCorpses(c, batch[0..n], &deferred) catch |e| {
                    if (e != error.SlotMoved) log.warn("kv_fs: handover corpse drain of slot {d} failed ({t})", .{ slot, e });
                    return;
                };
                if (deferred.n != 0) {
                    self.regather(deferred.slice());
                    self.noteSpaceDeferral(deferred.n);
                    return;
                }
            }
        }

        /// The handover's step 0 as the plane calls it (its own op context:
        /// the transfer runs on the wire service or the plane's cadence,
        /// never under a FUSE request).
        fn timesDrainSeam(ctx: *anyopaque, slot: u16) u64 {
            const self: *Self = @ptrCast(@alignCast(ctx));
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = self.io, .trace = &trace, .wd_slot = null, .window = &.{} };
            self.drainCorpsesOfSlot(&c, slot);
            return self.drainPendingTimesOfSlot(&c, slot) catch |e| {
                log.warn("kv_fs: the handover's step-0 times drain of slot {d} failed ({t}); the slot's remaining parked refinements meet the moved door at the next drain and are dropped counted", .{ slot, e });
                return 0;
            };
        }

        fn slotDataCleanSeam(ctx: *anyopaque, slot: u16) bool {
            const self: *Self = @ptrCast(@alignCast(ctx));
            return self.isSlotDataClean(slot);
        }

        fn slotDepartedSeam(ctx: *anyopaque, slot: u16) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.data_live and self.data.hasVolumes() and @hasDecl(Data, "onSlotDeparted")) {
                self.data.onSlotDeparted(slot);
            }
        }

        fn slotArrivedSeam(ctx: *anyopaque, slot: u16) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (self.data_live and self.data.hasVolumes() and @hasDecl(Data, "onSlotArrived")) {
                self.data.onSlotArrived(slot);
            }
        }

        /// `fsync(ino)`'s durability covers the ino's parked stamp: ONE Δ
        /// commit ahead of the barriers when one is parked, nothing
        /// otherwise (the common case is one relaxed load). `landed` as
        /// `drainTimesBatch`'s.
        fn drainTimesOf(self: *Self, c: *Ctx, local: u64, landed: u64) Error!u64 {
            if (self.pending.parked(local) == null) return 0;
            if (self.foreignSlot(globalOf(local))) {
                self.shipAtimeTouch(local);
                return 0;
            }
            return self.drainTimesBatch(c, &.{local}, landed, .park);
        }

        /// The drain's foreign arm (charter §4 "Access time", §5.5): a READ
        /// of a foreign-slot file parked its access stamp here; the record
        /// is the holder's, so the stamp travels as ONE shipped setattr
        /// carrying `SETATTR_ATIME_TOUCH` — the holder journals a Δatime
        /// iff it advances and moves no ctime, and recalls NO reader (an
        /// access stamp is no change a token answers for), so the applied
        /// stamp is raised on this mount's cached entry: its atime never
        /// steps back when the stamp leaves the map — batched by the
        /// cadence (one ship per ino per tick at most, whatever the
        /// posture). Whatever the holder answers, the stamp leaves the
        /// map: an access stamp is lazy by law and never a failed read (a
        /// refusal is counted; the next read under the rule stamps again).
        /// A stamp parked anew while the ship was out stays for the next
        /// tick.
        fn shipAtimeTouch(self: *Self, local: u64) void {
            const parked = self.pending.parked(local) orelse return;
            if (parked.atime != 0 and self.foreignAtimeDue(local, parked)) {
                if (self.shipRecord(globalOf(local), .{ .setattr = .{ .atime = parked.atime, .atime_touch = true } })) |_| {
                    fuse_atime_touches_shipped.inc();
                    if (self.tokenServe(local, .{}) catch null) |served| {
                        defer served.release(self.io);
                        if (served.entry) |e| e.raiseAtime(parked.atime);
                    }
                } else |_| fuse_atime_touches_dropped.inc();
            }
            _ = self.pending.retireIfStill(local, parked);
        }

        /// A judged stamp ships as it is; a relatime CANDIDATE (a path that
        /// held no record) is judged here against the holder's record as
        /// the token serves it — the wire carries a stamp the holder
        /// applies, never the rule. A record the token cannot serve now
        /// drops the candidate (the next read under the rule stamps again).
        fn foreignAtimeDue(self: *Self, local: u64, parked: economy.Times) bool {
            if (parked.atime_rule == .judged) return true;
            const served = (self.tokenServe(local, .{}) catch return false) orelse return false;
            defer served.release(self.io);
            const e = served.entry orelse return false;
            var v = e.attrs;
            v.atime = e.atime();
            return parked.atimeApplies(v);
        }

        /// The resident payload to its own block, the striped layout
        /// published (ONE tx), the displaced custody freed after. Returns
        /// the size the striped file starts at. The image DMA'd is at most
        /// ONE block: a resident payload never exceeds it, and a size past
        /// it (a truncate-grown file) is the sparse zero run the striped
        /// layout's `size` names — never a second block of zeros (and never
        /// EFBIG: fstests generic/030).
        fn promoteToStriped(self: *Self, c: *Ctx, local: u64, rec: ?LayoutRec, size: u64, promo_qres: *quota_qsd.QuotaReservation, promote_write_epoch: u64) Error!?u64 {
            var after: AfterCommit = .{};
            defer self.dropAfter(&after);
            var entries: [1]layout.MapEntryWire = undefined;
            var n_entries: usize = 0;
            var ob: ?Data.OwnBlock = null;
            if (size > 0) {
                const image_len = @min(size, self.block_size);
                const buf = try self.gpa.alloc(u8, @intCast(layout.ceilGrain(image_len)));
                defer self.gpa.free(buf);
                _ = try self.residentImage(local, rec, buf);
                ob = try self.data.ownBlock(self.io, local, buf[0..@intCast(image_len)]);
                entries[0] = (layout.MapEntry{ .block = 0, .mapping = ob.?.mapping }).encode();
                n_entries = 1;
            }
            errdefer if (ob) |o| self.data.abandonOwnBlock(o);
            noteDisplaced(local, rec, &after);
            self.holdAfter(&after);
            const proofs: []const layout.DmaProof = if (ob) |o| &.{o.proof} else &.{};
            const new = Layout.stripedInline(size, entries[0..n_entries]);
            if (self.foreignSlot(globalOf(local))) {
                // A foreign-slot file: the promotion's publish is ONE record
                // verb to the holder (charter §5.5 "the layout publish"); the
                // holder stages the record and the `+ref` in its tree. If the
                // holder already promoted, staged, or resized concurrently,
                // `publishForeign` answers `false` — abandon any minted block
                // and let the caller route via `ship_write`.
                c.stage(.meta_backend_start);
                defer c.stage(.meta_backend_done);
                const ok = self.data.publishForeign(self.io, local, new, proofs, true, promote_write_epoch) catch |e| return self.heldErr(local, e, &fuse_estale_ship_gone);
                if (!ok) {
                    if (ob) |o| self.data.abandonOwnBlock(o);
                    ob = null;
                    return null;
                }
            } else {
                const t = try self.beginExclusive(local, @src());
                var t_owned = true;
                errdefer if (t_owned) self.store.abandon(t);
                const v = try self.readHeld(local);
                const new_alloc = layout.quotaBytes(new, self.block_size);
                const delta_bytes = new_alloc -| v.alloc_bytes;
                try self.publish(t, local, rec, new, proofs);
                if (delta_bytes != 0) {
                    if (promo_qres.active) {
                        try promo_qres.stage(delta_bytes, 0, t);
                    } else if (self.qsd) |q| {
                        try q.stageDebit(.{ .uid = v.uid, .gid = v.gid, .projid = v.projid }, delta_bytes, 0, t);
                    }
                }
                t_owned = false;
                try self.commit(c, t);
                if (delta_bytes != 0) {
                    if (promo_qres.active) {
                        promo_qres.finish();
                    } else if (self.qsd) |q| {
                        q.recordBypassDebit(.{ .uid = v.uid, .gid = v.gid, .projid = v.projid }, delta_bytes, 0) catch {};
                    }
                } else {
                    promo_qres.release();
                }
            }
            if (self.promote_kill_after_commit) {
                // The ring release below is outside the transaction: a kill
                // here leaves a record the striped layout does not name.
                log.err("TEST SEAM SQUEEZEFS_TEST_PROMOTE_KILL_AFTER_COMMIT: ino {d}: the striped layout committed, the staging-ring record NOT released — SIGKILL", .{local});
                _ = linux.kill(linux.getpid(), .KILL);
            }
            // The layout names the own block now: its mint's live-owner
            // registration drops (decision 0003 §AH.1).
            if (ob) |o| self.data.ownBlockPublished(o);
            ob = null;
            self.afterCommit(&after);
            fuse_write_promotions_to_striped.inc();
            return size;
        }

        /// The inode's size claim + times + KILLPRIV_V2 in the write's tx:
        /// ONE Δ(size, mtime, ctime) record — the economy's shape (charter
        /// §5.2; decision 0003 §J.2) — under the ino's exclusive guard, so
        /// the Δs of one ino land in commit order and the fold's newest size
        /// is the max; the mode strip (KILLPRIV) rewrites the record whole.
        /// A size-neutral striped write under the coalesced cadence never
        /// reaches here: its stamp is parked (`parkWriteTimes`, §L.6).
        fn stageInodePostlude(self: *Self, t: *tx.KvTx, local: u64, v: *InodeValue, size: u64, write_flags: u32, new_alloc: ?u64) Error!void {
            const stamp = now();
            v.size = @max(v.size, size);
            v.mtime = stamp;
            if (economy.laterThan(stamp, v.ctime)) v.ctime = stamp;
            var mask: u16 = record.DELTA_SIZE | record.DELTA_TIMES;
            if (new_alloc) |ab| if (ab != v.alloc_bytes) {
                v.alloc_bytes = ab;
                mask |= record.DELTA_ALLOC_BYTES;
            };
            if (write_flags & abi.FUSE_WRITE_KILL_SUIDGID != 0) {
                const prev_mode = v.mode;
                try self.killpriv(t, local, v);
                if (v.mode != prev_mode) mask |= record.DELTA_MODE;
                mask |= record.DELTA_ATIME;
            }
            try t.stageDelta(key.TREE_INODES, &key.inodeKey(local), .{ .mask = mask, .fields = v.* });
        }

        /// A FLUSH carries no latched error: what the metadata plane defers
        /// is a parked stamp or size claim, which the close drain journals.
        /// The no-open posture's FLUSH (`drain`) is the RELEASE drain itself
        /// (charter §6.2 "flush at release" — the close the kernel still
        /// tells us about), and the idle drain of an owed ino rides the
        /// same call.
        pub fn flush(self: *Self, c: *Ctx, a: filesystem.FlushArgs) Error!void {
            if (!a.drain or virtual_inodes.isVirtualIno(a.ino)) return;
            const local = localOf(a.ino) catch return;
            try self.closeDrain(c, local);
        }

        /// The close posture's durability point (decision 0003 §AF, §AL.5):
        /// the ino's custody lands, then its parked size claim journals
        /// behind the data barrier — a drained close covers the size its
        /// writes extended to, as it covers their bytes (a kill after it
        /// finds the file whole).
        /// The claim found at entry is the drain's `landed` (the landing
        /// below takes every block parked before it).
        fn closeDrain(self: *Self, c: *Ctx, local: u64) Error!void {
            const found = self.pending.claimOf(local);
            if (self.data.hasVolumes()) self.data.releaseIno(self.io, local);
            if (self.pending.claimOf(local) != 0) _ = try self.drainTimesBatch(c, &.{local}, found, .park);
        }

        /// The no-open FLUSH's try-only twin (decision 0003 §AF), on the
        /// drain worker: success iff `flush` would land and journal nothing
        /// — a virtual inode, an inline-only set, an ino the data plane
        /// holds no write custody for and no size claim is parked on
        /// (`hasWriteCustody`, `claimOf`: spin-locked sections only).
        pub fn probe_flush(self: *Self, _: *Ctx, a: filesystem.FlushArgs) Error!void {
            if (virtual_inodes.isVirtualIno(a.ino)) return;
            const local = localOf(a.ino) catch return;
            if (self.data.hasVolumes() and self.data.hasWriteCustody(local)) return error.WouldBlock;
            if (self.pending.claimOf(local) != 0) return error.WouldBlock;
        }

        /// RELEASE: the write-back class drains (charter §6.2 "flush at
        /// release") — under the close posture; the write-back timer lands
        /// it within `T_wb` instead (decision 0003 §AJ).
        pub fn release(self: *Self, c: *Ctx, a: filesystem.ReleaseArgs) Error!void {
            if (virtual_inodes.isVirtualIno(a.ino)) return self.virtuals.unpin(a.ino);
            if (self.writeback_timer) return;
            const local = localOf(a.ino) catch return;
            try self.closeDrain(c, local);
        }

        /// The write-back timer's drain (decision 0003 §AJ,
        /// `open_table.timerPass`): `ino`'s custody born at or before
        /// `cutoff_ns` lands through the plane; the birth of the custody it
        /// still holds comes back (the timer re-owes it). A landing under a
        /// parked size claim asks for the times drain after the pass.
        pub fn drainAged(self: *Self, ino: u64, cutoff_ns: u64) open_table.Drained {
            const none: open_table.Drained = .{ .landed = false, .kept_born_ns = null };
            if (virtual_inodes.isVirtualIno(ino)) return none;
            const local = localOf(ino) catch return none;
            if (!self.data.hasVolumes()) return none;
            const d = self.data.drainAged(self.io, local, cutoff_ns);
            if (d.landed and self.pending.claimOf(local) != 0) self.claims_landed = true;
            return .{ .landed = d.landed, .kept_born_ns = d.kept_born_ns };
        }

        /// The end of a write-back timer pass: the claims whose bytes it
        /// landed journal now — the times drain wakes once, behind one data
        /// barrier for all of them — not at its next tick (§AL.5: the size
        /// lags acceptance by the landing bound plus one drain, never a
        /// second cadence).
        pub fn afterTimerPass(self: *Self) void {
            if (!self.claims_landed) return;
            self.claims_landed = false;
            self.times_drain_wake.notifyOne(self.io);
        }

        /// fsync (charter §6.4): the ino's parked stamp journaled (§L.6),
        /// the data legs through the plane, then the metadata members
        /// holding an un-durable entry the ino depends on barriered
        /// (decision 0003 §CH: its records, its names, the directories'
        /// names above it — `MetaSet.fsyncIno`).
        pub fn fsync(self: *Self, c: *Ctx, a: filesystem.FsyncArgs) Error!void {
            fuse_fsyncs.inc();
            const t0 = clock.monotonicNs();
            defer fuse_fsync_ns.record(clock.monotonicNs() -| t0);
            const local = try localOf(a.ino);
            // A foreign file its holder deleted has nothing to make durable:
            // its stale handle (its token: RAM while cached).
            if (self.foreignSlot(a.ino)) _ = try self.readHeld(local);
            // The claim this fsync covers: every byte under it was accepted
            // before the data leg below began, so the leg lands it whole.
            const found = self.pending.claimOf(local);
            if (self.data.hasVolumes()) {
                const rec = try self.readLayout(local);
                defer self.freeLayout(rec);
                const staged_key: ?staging.StagingKey = if (rec) |r| (if (r.layout.kind == .staged) stagingKeyOf(local, r.layout) else null) else null;
                c.stage(.write_admitted);
                try self.data.fsync(self.io, local, staged_key);
                c.stage(.write_done);
                // The ordered law (§AL.5): the parked claim journals AFTER
                // its bytes landed behind the data barrier — at least the
                // claim found at entry, whatever custody a concurrent write
                // opened since — then the meta barrier that covers it.
                if (try self.drainTimesOf(c, local, found) != 0) self.store.fsyncIno(local) catch |e| return storeErr(e);
                // Any sub-block `ship_write` landed at the holder: barrier the
                // holder's custody and journal too before returning from fsync.
                if (self.foreignSlot(a.ino)) if (self.foreign_write) |fw| {
                    _ = fw.fsync(fw.ctx, a.ino, a.datasync) catch |e| return self.heldErr(local, e, &fuse_estale_ship_gone);
                };
                return;
            }
            _ = try self.drainTimesOf(c, local, 0);
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            self.store.fsyncIno(local) catch |e| return storeErr(e);
        }

        /// fsyncdir: the syncfs-class durability point — every parked
        /// stamp journaled ahead of the barrier that covers it.
        pub fn fsyncdir(self: *Self, c: *Ctx, _: filesystem.FsyncArgs) Error!void {
            _ = try self.drainPendingTimes(c);
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            self.store.fsync() catch |e| return storeErr(e);
        }

        /// syncfs (FUSE_SYNCFS — the kernel sends it on syncfs(2)/sync(2)
        /// once INIT negotiated `FUSE_HAS_SYNCFS`): a per-file fsync for the
        /// WHOLE mount — every parked stamp journaled, every write-side
        /// authority of the plane drained (the accumulation, the W2 and
        /// device overlays, the staged arm by its lever, the rewrite
        /// epochs, the uploads in flight), the data barrier on every
        /// namespace, the epochs' saves, then the store-wide meta barrier
        /// (every member's coalesced barrier; the strict cadence's per
        /// commit). Custody born after it began is a later write's.
        pub fn syncfs(self: *Self, c: *Ctx, a: filesystem.SyncfsArgs) Error!void {
            if (a.probe) fuse_syncfs_probes.inc() else fuse_syncfs.inc();
            var prof = fsync_mod.SyncfsProf.start();
            defer prof.finish(&fuse_syncfs_phase_ns);
            _ = try self.drainPendingTimes(c);
            prof.mark(.times_drain);
            if (self.data.hasVolumes() and !self.syncfs_keeps_custody) {
                c.stage(.write_admitted);
                try self.data.syncfs(self.io, &prof);
                c.stage(.write_done);
                // The claims whose bytes the data legs just landed (§AL.5).
                if (self.pending.len() != 0) _ = try self.drainPendingTimes(c);
            }
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            self.store.fsync() catch |e| return storeErr(e);
            prof.mark(.meta_barrier);
        }

        /// Directory open flags: on an isolated read-write mount (not
        /// `strictatime`), enable kernel directory page caching
        /// (`FOPEN_CACHE_DIR | FOPEN_KEEP_CACHE`) so repeated walks of large
        /// directory trees avoid daemon `READDIR` round trips. Local mutations
        /// invalidate cached directory pages through VFS (`fuse_dir_changed`);
        /// when a peer joins, `ttl_law.enterPeered` flips `peered = true` and
        /// `flushAll` invalidates tracked directories so peered, read-only,
        /// and strictatime mounts never serve stale directory entries.
        ///
        /// Under `relatime` (without `nodiratime`), if this non-`O_NOATIME`
        /// open sees `relatimeNeedsUpdate` still due (e.g. first plain listing
        /// after creation or after an `O_NOATIME` listing populated the kernel
        /// directory page cache, or after a 24 h relatime rollover), omit
        /// `FOPEN_KEEP_CACHE` while keeping `FOPEN_CACHE_DIR` so the kernel
        /// issues one `READDIR` that updates `atime` and re-caches the reply.
        fn dirOpenFlags(self: *const Self, dv: InodeValue, open_flags: u32) u32 {
            const isolated = if (self.ttl_law) |l| !l.peered.load(.acquire) else false;
            const at = self.atime_law.current();
            if (!isolated or at.read_only or at.posture == .strictatime) return 0;
            const atime_due = atime.fileAccessed(open_flags) and
                at.posture == .relatime and !at.nodiratime and
                atime.relatimeNeedsUpdate(.{ .atime = dv.atime, .mtime = dv.mtime, .ctime = dv.ctime }, now());
            return if (atime_due) abi.FOPEN_CACHE_DIR else abi.FOPEN_CACHE_DIR | abi.FOPEN_KEEP_CACHE;
        }

        pub fn opendir(self: *Self, _: *Ctx, a: filesystem.OpenArgs) Error!filesystem.Opened {
            const dv = try self.readDir(try localOf(a.ino));
            return .{ .fh = self.mintFh(), .open_flags = self.dirOpenFlags(dv, a.flags) };
        }

        pub fn releasedir(_: *Self, _: *Ctx, _: filesystem.ReleaseArgs) Error!void {}

        pub fn readdir(self: *Self, c: *Ctx, a: filesystem.ReaddirArgs) Error!filesystem.Data {
            return self.listDir(c, a, false);
        }

        pub fn readdirplus(self: *Self, c: *Ctx, a: filesystem.ReaddirArgs) Error!filesystem.Data {
            return self.listDir(c, a, true);
        }

        /// Entries per range call: a page of 24+name-byte dirents is ≈ 100
        /// entries; one scan fills a 4 KiB window, a 64 KiB `getdents`
        /// buffer takes a handful.
        const READDIR_SCAN = 128;

        fn listDir(self: *Self, c: *Ctx, a: filesystem.ReaddirArgs, plus: bool) Error!filesystem.Data {
            const dir = try localOf(a.ino);
            var dv = try self.readDir(dir);
            // The virtual control inodes are LOOKUP-ONLY: never listed; their
            // reserved cookies (never emitted) resume as the end of the stream.
            if (virtual_inodes.isReservedCookie(a.offset)) return .{ .len = 0 };
            // The directory was read (every page of a listing is a read;
            // nodiratime and an O_NOATIME directory fd spare it).
            _ = self.fileAccessed(dir, &dv, a.flags);
            const pos = key.decodeReaddirCookie(a.offset) catch return error.InvalidArgument;
            var plain = codec.DirentWriter.init(c.window, a.size);
            var rich = codec.DirentPlusWriter.init(c.window, a.size);
            // `.` and `..`: nodeid 0 in the plus form (the kernel skips their
            // dentry linkage); the `..` ino is the memo's, else the durable
            // parent's (a directory listed before any lookup of it: the
            // mount root after a remount, a reconnected handle), else the
            // dir's own (an older volume's directory, or a corpse).
            if (pos == .start) {
                if (!(try self.emit(&plain, &rich, plus, a.ino, key.READDIR_OFFSET_DOT, dv, ".", true))) return .{ .len = self.written(&plain, &rich, plus) };
            }
            if (pos == .start or pos == .after_dot) {
                const p = self.parentOf(a.ino) orelse try self.memoDurableParent(a.ino) orelse a.ino;
                const pv = (try self.readInodeOpt(try localOf(p))) orelse dv;
                if (!(try self.emit(&plain, &rich, plus, p, key.READDIR_OFFSET_DOTDOT, pv, "..", true))) return .{ .len = self.written(&plain, &rich, plus) };
            }
            c.stage(.meta_backend_start);
            defer c.stage(.meta_backend_done);
            // A foreign directory: the page is the token's cookie-ordered
            // WINDOW strictly after the resume cookie (one binary search); a
            // window that ends before the set does ends the reply there and
            // the kernel's next call, at its last cookie, pages the rest in.
            const after: u64 = switch (pos) {
                .after_entry => a.offset,
                else => 0,
            };
            // A STRIPED directory: the K-way merge of its stripes and its own
            // tree in cookie order (markers never show); every emitted cookie
            // is the exact continuation.
            if (self.stripes) |st| if (try st.mapOf(a.ino)) |map| {
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const arena = arena_state.allocator();
                var cursor = after;
                while (true) {
                    var recs: std.ArrayList(sym_xv.stripe.DirRec) = .empty;
                    try st.readdir(arena, &map, cursor, READDIR_SCAN, &recs);
                    if (recs.items.len == 0) break;
                    if (plus and self.divert != null) {
                        var pf: [wire_verbs.TOKEN_GRANT_BATCH_MAX]u64 = undefined;
                        var n_vis: usize = 0;
                        var n_pf: usize = 0;
                        var est: usize = rich.len;
                        var in_vis = true;
                        for (recs.items) |rec| {
                            if (n_pf == pf.len) break;
                            if (in_vis) {
                                const rec_len = abi.fuse_direntplus.recordLen(rec.name.len);
                                if (est + rec_len > rich.max) in_vis = false else est += rec_len;
                            }
                            const cl = localOf(rec.child) catch continue;
                            pf[n_pf] = cl;
                            n_pf += 1;
                            if (in_vis) n_vis = n_pf;
                        }
                        self.prefetchReaddirForeign(pf[0..n_vis], pf[0..n_pf]);
                    }
                    for (recs.items) |rec| {
                        cursor = rec.cookie;
                        if (!plus and rec.file_type != 0) {
                            if (!(try self.emitPlain(&plain, rec.child, rec.cookie, rec.file_type, rec.name))) return .{ .len = self.written(&plain, &rich, plus) };
                            continue;
                        }
                        const child_local = localOf(rec.child) catch {
                            dentry_without_inode.fire("readdir found a dentry naming a foreign-slot ino");
                            continue;
                        };
                        const cv = (try self.readInodeOpt(child_local)) orelse {
                            dentry_without_inode.fire("readdir found a dentry whose inode record is absent");
                            continue;
                        };
                        if (plus and economy.isDirMode(cv.mode)) self.rememberParent(rec.child, a.ino);
                        if (!(try self.emit(&plain, &rich, plus, rec.child, rec.cookie, cv, rec.name, false))) return .{ .len = self.written(&plain, &rich, plus) };
                    }
                    if (recs.items.len < READDIR_SCAN) break;
                }
                return .{ .len = self.written(&plain, &rich, plus) };
            };
            if (try self.tokenServe(dir, .{ .dentries = true, .after = after })) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return error.FileNotFound;
                const page_recs = e.pageAfter(after);
                if (plus and self.divert != null) {
                    var pf: [wire_verbs.TOKEN_GRANT_BATCH_MAX]u64 = undefined;
                    var n_vis: usize = 0;
                    var n_pf: usize = 0;
                    var est: usize = rich.len;
                    var in_vis = true;
                    for (page_recs) |rec| {
                        if (sym_xv.stripe.isMarkerName(rec.name)) continue;
                        if (n_pf == pf.len) {
                            if (!in_vis) break;
                            self.prefetchReaddirForeign(pf[0..n_vis], pf[0..n_pf]);
                            n_vis = 0;
                            n_pf = 0;
                        }
                        if (in_vis) {
                            const rec_len = abi.fuse_direntplus.recordLen(rec.name.len);
                            if (est + rec_len > rich.max) in_vis = false else est += rec_len;
                        }
                        const cl = localOf(rec.child_ino) catch continue;
                        pf[n_pf] = cl;
                        n_pf += 1;
                        if (in_vis) n_vis = n_pf;
                    }
                    self.prefetchReaddirForeign(pf[0..n_vis], pf[0..n_pf]);
                }
                for (page_recs) |rec| {
                    // The striping markers (NUL-led) never show (the ONE pager).
                    if (sym_xv.stripe.isMarkerName(rec.name)) continue;
                    if (!plus and rec.file_type != 0) {
                        if (!(try self.emitPlain(&plain, rec.child_ino, rec.cookie, rec.file_type, rec.name))) break;
                        continue;
                    }
                    const child_local = localOf(rec.child_ino) catch {
                        dentry_without_inode.fire("readdir found a dentry naming a foreign-slot ino");
                        continue;
                    };
                    const cv = (try self.readInodeOpt(child_local)) orelse {
                        dentry_without_inode.fire("readdir found a dentry whose inode record is absent");
                        continue;
                    };
                    if (plus and economy.isDirMode(cv.mode)) self.rememberParent(rec.child_ino, a.ino);
                    if (!(try self.emit(&plain, &rich, plus, rec.child_ino, rec.cookie, cv, rec.name, false))) break;
                }
                return .{ .len = self.written(&plain, &rich, plus) };
            }
            var cursor: ?[key.DENTRY_KEY_LEN]u8 = switch (pos) {
                .after_entry => |e| nextDentryKey(dir, e.hash54, e.coll_seq),
                else => key.dentryKey(dir, 0, 0),
            };
            const end = key.dentryKey(dir, key.HASH54_MAX, std.math.maxInt(u8));
            scan: while (cursor) |start| {
                var kvs: std.ArrayList(tree.KeyValue) = .empty;
                defer tree.deinitKeyValues(self.gpa, &kvs);
                self.store.range(self.gpa, key.TREE_DENTRIES, &start, &end, READDIR_SCAN, &kvs) catch |e| return storeErr(e);
                if (kvs.items.len == 0) break;
                if (plus and self.divert != null) {
                    var pf: [READDIR_SCAN]u64 = undefined;
                    var n_vis: usize = 0;
                    var n_pf: usize = 0;
                    var est: usize = rich.len;
                    var in_vis = true;
                    for (kvs.items) |kv| {
                        const dent = record.DentryValue.decode(kv.value) catch continue;
                        if (sym_xv.stripe.isMarkerName(dent.name)) continue;
                        if (in_vis) {
                            const rec_len = abi.fuse_direntplus.recordLen(dent.name.len);
                            if (est + rec_len > rich.max) in_vis = false else est += rec_len;
                        }
                        const cl = localOf(dent.child_ino) catch continue;
                        pf[n_pf] = cl;
                        n_pf += 1;
                        if (in_vis) n_vis = n_pf;
                    }
                    self.prefetchReaddirForeign(pf[0..n_vis], pf[0..n_pf]);
                }
                var last_hash: u64 = 0;
                var last_coll: u8 = 0;
                for (kvs.items) |kv| {
                    const dk = key.DentryKey.decode(kv.key) catch return error.InputOutput;
                    last_hash = dk.hash54();
                    last_coll = dk.collSeq();
                    const dent = record.DentryValue.decode(kv.value) catch return error.InputOutput;
                    const cookie = key.encodeReaddirCookie(last_hash, last_coll);
                    if (sym_xv.stripe.isMarkerName(dent.name)) continue;
                    if (!plus and dent.file_type != 0) {
                        if (!(try self.emitPlain(&plain, dent.child_ino, cookie, dent.file_type, dent.name))) break :scan;
                        continue;
                    }
                    const child_local = localOf(dent.child_ino) catch {
                        dentry_without_inode.fire("readdir found a dentry naming a foreign-slot ino");
                        continue;
                    };
                    const cv = (try self.readInodeOpt(child_local)) orelse {
                        dentry_without_inode.fire("readdir found a dentry whose inode record is absent");
                        continue;
                    };
                    if (plus and economy.isDirMode(cv.mode)) self.rememberParent(dent.child_ino, a.ino);
                    if (!(try self.emit(&plain, &rich, plus, dent.child_ino, cookie, cv, dent.name, false))) break :scan;
                }
                if (kvs.items.len < READDIR_SCAN) break;
                cursor = nextDentryKey(dir, last_hash, last_coll);
            }
            return .{ .len = self.written(&plain, &rich, plus) };
        }

        /// Plain `readdir` fast path: emits directly from the dentry's stored
        /// `file_type` without touching the child inode record (0 foreign RPCs).
        fn emitPlain(_: *Self, plain: *codec.DirentWriter, global: u64, cookie: u64, file_type: u8, name: []const u8) Error!bool {
            plain.add(global, cookie, @as(u32, file_type) << 12, name) catch |err| return switch (err) {
                error.Full => false,
                error.EmptyName, error.NameTooLong => error.InputOutput,
            };
            fuse_readdir_entries.inc();
            return true;
        }

        /// The smallest dentry key of `dir` strictly after `(hash54, coll)`;
        /// null past the last one (the key stays 17 bytes — a `keySuccessor`
        /// would lengthen it past the kind's shape).
        fn nextDentryKey(dir: u64, hash54: u64, coll: u8) ?[key.DENTRY_KEY_LEN]u8 {
            const suffix = key.dentryKeySuffix(hash54, coll);
            if (suffix == key.dentryKeySuffix(key.HASH54_MAX, std.math.maxInt(u8))) return null;
            const next = suffix + 1;
            return key.dentryKey(dir, next >> 8, @truncate(next));
        }

        /// One dirent into whichever writer is live; false when it did not fit.
        fn emit(self: *Self, plain: *codec.DirentWriter, rich: *codec.DirentPlusWriter, plus: bool, global: u64, cookie: u64, v: InodeValue, name: []const u8, dot: bool) Error!bool {
            if (plus) {
                var e = self.entryOf(global, v);
                if (dot) e.nodeid = 0;
                rich.add(e, cookie, name) catch |err| return switch (err) {
                    error.Full => false,
                    error.EmptyName, error.NameTooLong => error.InputOutput,
                };
            } else {
                plain.add(global, cookie, v.mode, name) catch |err| return switch (err) {
                    error.Full => false,
                    error.EmptyName, error.NameTooLong => error.InputOutput,
                };
            }
            fuse_readdir_entries.inc();
            return true;
        }

        fn written(_: *Self, plain: *const codec.DirentWriter, rich: *const codec.DirentPlusWriter, plus: bool) usize {
            return if (plus) rich.len else plain.len;
        }

        /// `df`: the data volumes' allocators when the set has them (the
        /// charter's rule), else the metadata heap; `ffree` from the LIVE
        /// inode population (minted − destroyed, + the root), published as
        /// `live_inodes`.
        pub fn statfs(self: *Self, _: *Ctx, a: filesystem.StatfsArgs) Error!filesystem.Statfs {
            const used_inos = inos.publishLiveInodes(&.{self.store.allocatedInos() -| self.destroys.v.load()});
            var total: u64 = 0;
            var free: u64 = 0;
            if (self.data.statfs()) |sp| {
                total = sp.total_bytes;
                free = sp.free_bytes;
            } else {
                const sp = self.store.space();
                total = sp.total_bytes;
                free = sp.free_bytes;
            }
            var out: filesystem.Statfs = .{
                .blocks = total / STATFS_BSIZE,
                .bfree = free / STATFS_BSIZE,
                .bavail = free / STATFS_BSIZE,
                .files = INO_SPACE,
                .ffree = INO_SPACE -| used_inos,
                .bsize = STATFS_BSIZE,
                .namelen = @intCast(NAME_MAX),
                .frsize = STATFS_BSIZE,
            };
            // Project-scoped `df`/`statfs` (ON by default when project quotas
            // are enforced and the queried inode carries a non-zero `projid`).
            if (self.statfs_quota) |sq| {
                if (self.qsd) |q| if (q.statfsProjectEnabled() and (q.enforcedMask() & quota_types.ENFORCE_PROJECT) != 0) {
                    if (a.ino != 0 and !virtual_inodes.isVirtualIno(a.ino)) {
                        if (localOf(a.ino)) |local| {
                            if (self.readHeld(local)) |v| {
                                if (v.projid != 0) {
                                    if (sq.query(sq.ctx, v.projid)) |pq| {
                                        if (pq.bytes_hard != 0) {
                                            const lim_blocks = pq.bytes_hard / STATFS_BSIZE;
                                            const used_blocks = (pq.bytes_used + STATFS_BSIZE - 1) / STATFS_BSIZE;
                                            const rem_blocks = lim_blocks -| used_blocks;
                                            out.blocks = @min(out.blocks, lim_blocks);
                                            out.bfree = @min(out.bfree, rem_blocks);
                                            out.bavail = @min(out.bavail, rem_blocks);
                                        }
                                        if (pq.inodes_hard != 0) {
                                            const rem_inos = pq.inodes_hard -| pq.inodes_used;
                                            out.files = @min(out.files, pq.inodes_hard);
                                            out.ffree = @min(out.ffree, rem_inos);
                                        }
                                    }
                                }
                            } else |_| {}
                        } else |_| {}
                    }
                };
            }
            return out;
        }

        pub fn setxattr(self: *Self, c: *Ctx, a: filesystem.SetxattrArgs) Error!void {
            try checkName(a.name);
            if (virtual_inodes.isVirtualIno(a.ino)) return error.PermissionDenied;
            // `user.squeezefs.stripes` is a COMMAND intercepted BEFORE the
            // allowlist, never a stored value: the explicit flip, at the
            // holder (a non-holder ships it as ONE record verb); unarmed, the
            // name is the reserved family's (the screen's refusal).
            if (std.mem.eql(u8, a.name, sym_xv.stripe.COMMAND_XATTR)) if (self.stripes) |st| {
                c.stage(.meta_backend_start);
                defer c.stage(.meta_backend_done);
                // The flip is a mutation of the directory (`may_write_xattr`).
                try refuseRestricted(try self.flagsRecordOf(a.ino));
                if (self.foreignSlot(a.ino)) {
                    _ = try self.shipRecord(a.ino, .{ .setxattr = .{ .name = a.name, .value = a.value } });
                    return;
                }
                _ = try st.flipExplicit(a.ino, sym_xv.stripe.clampExplicitK(a.value, st.core.k));
                return;
            };
            try screenXattr(a.name, error.PermissionDenied);
            if (a.value.len > record.xattrValueCap(self.store.nodeSize())) return error.ValueTooLarge;
            const local = try localOf(a.ino);
            if (self.foreignSlot(a.ino)) {
                // `may_write_xattr`: an immutable or append-only inode's
                // xattrs stand (the holder's record says which).
                try refuseRestricted(try self.flagsRecordOf(a.ino));
                const present = (try self.xattrValue(local, a.name)) != null;
                if (a.flags & XATTR_CREATE != 0 and present) return error.PathAlreadyExists;
                if (a.flags & XATTR_REPLACE != 0 and !present) return error.NoAttribute;
                _ = try self.shipRecord(a.ino, .{ .setxattr = .{ .name = a.name, .value = a.value } });
                return;
            }
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var v = try self.readHeld(local);
            try refuseRestricted(v);
            const k = try self.xattrKeyFor(local, a.name);
            if (k.existing) |e| self.gpa.free(e);
            if (a.flags & XATTR_CREATE != 0 and k.existing != null) return error.PathAlreadyExists;
            if (a.flags & XATTR_REPLACE != 0 and k.existing == null) return error.NoAttribute;
            try self.stageXattrPut(t, &k.k, a.name, a.value);
            v.ctime = now();
            try t.stageDelta(key.TREE_INODES, &key.inodeKey(local), .{ .mask = record.DELTA_ATIME | record.DELTA_TIMES, .fields = v });
            t_owned = false;
            try self.commit(c, t);
            _ = self.pending.retire(local);
        }

        pub fn getxattr(self: *Self, c: *Ctx, a: filesystem.GetxattrArgs) Error!filesystem.Xattr {
            try checkName(a.name);
            if (virtual_inodes.isVirtualIno(a.ino)) return error.NoAttribute;
            // `user.squeezefs.stripes` is a COMMAND, never a stored value: a
            // read answers the K in force on a STRIPED directory, ENODATA on
            // any other object (the command's read face; never listed).
            if (std.mem.eql(u8, a.name, sym_xv.stripe.COMMAND_XATTR)) {
                const st = self.stripes orelse return error.NoAttribute;
                const map = (try st.mapOf(a.ino)) orelse return error.NoAttribute;
                var buf: [4]u8 = undefined;
                const digits = std.fmt.bufPrint(&buf, "{d}\n", .{map.k}) catch unreachable;
                if (a.size == 0) return .{ .size = @intCast(digits.len) };
                if (digits.len > a.size or digits.len > c.window.len) return error.BufferTooSmall;
                @memcpy(c.window[0..digits.len], digits);
                return .{ .data = digits.len };
            }
            // `user.squeezefs.il0` is SYNTHESIZED by an armed session host,
            // never stored: the daemon's rendezvous blob (charter §7). The
            // read rides the already-authorized kernel path (read access ⇒
            // may read it). Unarmed, the reserved-family screen's ENODATA.
            if (std.mem.eql(u8, a.name, ipc_wire.IL0_XATTR)) {
                const face = self.il0 orelse return error.NoAttribute;
                var blob: [ipc_wire.BLOB_LEN]u8 = undefined;
                face.synthesize(face.ctx, &blob);
                if (a.size == 0) return .{ .size = @intCast(blob.len) };
                if (blob.len > a.size or blob.len > c.window.len) return error.BufferTooSmall;
                @memcpy(c.window[0..blob.len], &blob);
                return .{ .data = blob.len };
            }
            try screenXattr(a.name, error.NoAttribute);
            const local = try localOf(a.ino);
            if (node_cache.test_seams.evict_clean_before_getxattr.load(.acquire)) {
                if (@hasDecl(Store, "evictCleanNodes")) self.store.evictCleanNodes();
            }
            const value = (try self.xattrValue(local, a.name)) orelse {
                // A foreign file gone at its holder carries no attribute
                // either: its stale handle, asked on the miss alone.
                if (self.foreignSlot(a.ino)) _ = try self.readHeld(local);
                return error.NoAttribute;
            };
            defer self.gpa.free(value);
            if (a.size == 0) return .{ .size = @intCast(value.len) };
            if (value.len > a.size or value.len > c.window.len) return error.BufferTooSmall;
            @memcpy(c.window[0..value.len], value);
            return .{ .data = value.len };
        }

        pub fn listxattr(self: *Self, c: *Ctx, a: filesystem.ListxattrArgs) Error!filesystem.Xattr {
            if (virtual_inodes.isVirtualIno(a.ino)) return if (a.size == 0) .{ .size = 0 } else .{ .data = 0 };
            const local = try localOf(a.ino);
            if (try self.tokenServe(local, .{})) |served| {
                defer served.release(self.io);
                const e = served.entry orelse return self.staleBy(local, &fuse_estale_record_gone);
                var total: usize = 0;
                for (e.xattrs) |x| if (!isReservedXattr(x.name)) {
                    total += x.name.len + 1;
                };
                if (a.size == 0) return .{ .size = @intCast(total) };
                if (total > a.size or total > c.window.len) return error.BufferTooSmall;
                var off: usize = 0;
                for (e.xattrs) |x| if (!isReservedXattr(x.name)) {
                    @memcpy(c.window[off..][0..x.name.len], x.name);
                    c.window[off + x.name.len] = 0;
                    off += x.name.len + 1;
                };
                return .{ .data = off };
            }
            var kvs: std.ArrayList(tree.KeyValue) = .empty;
            defer tree.deinitKeyValues(self.gpa, &kvs);
            const start = key.xattrKey(local, 0, 0);
            const end = key.xattrKey(local, key.HASH56_MAX, std.math.maxInt(u8));
            self.store.range(self.gpa, key.TREE_XATTRS, &start, &end, 4096, &kvs) catch |e| return storeErr(e);
            var total: usize = 0;
            for (kvs.items) |kv| {
                const xv = record.XattrValue.decode(kv.value) catch return error.InputOutput;
                if (isReservedXattr(xv.name)) continue;
                total += xv.name.len + 1;
            }
            if (a.size == 0) return .{ .size = @intCast(total) };
            if (total > a.size or total > c.window.len) return error.BufferTooSmall;
            var off: usize = 0;
            for (kvs.items) |kv| {
                const xv = record.XattrValue.decode(kv.value) catch return error.InputOutput;
                if (isReservedXattr(xv.name)) continue;
                @memcpy(c.window[off..][0..xv.name.len], xv.name);
                c.window[off + xv.name.len] = 0;
                off += xv.name.len + 1;
            }
            return .{ .data = off };
        }

        pub fn removexattr(self: *Self, c: *Ctx, a: filesystem.RemovexattrArgs) Error!void {
            try checkName(a.name);
            if (virtual_inodes.isVirtualIno(a.ino)) return error.PermissionDenied;
            try screenXattr(a.name, error.PermissionDenied);
            const local = try localOf(a.ino);
            if (self.foreignSlot(a.ino)) {
                try refuseRestricted(try self.flagsRecordOf(a.ino));
                const rep = try self.shipRecord(a.ino, .{ .removexattr = .{ .name = a.name } });
                if (rep.inode == null) return error.NoAttribute;
                return;
            }
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var v = try self.readHeld(local);
            try refuseRestricted(v);
            var occ: [256]u8 = undefined;
            var n: usize = 0;
            const hit = (try self.findXattr(local, a.name, &occ, &n)) orelse return error.NoAttribute;
            self.gpa.free(hit.value);
            try t.stageDelete(key.TREE_XATTRS, &hit.k);
            v.ctime = now();
            try t.stageDelta(key.TREE_INODES, &key.inodeKey(local), .{ .mask = record.DELTA_ATIME | record.DELTA_TIMES, .fields = v });
            t_owned = false;
            try self.commit(c, t);
            _ = self.pending.retire(local);
        }

        /// FS_IOC_GETFLAGS/SETFLAGS and FS_IOC_FSGETXATTR/FSSETXATTR
        /// (`inode_flags.zig`: the request shape, the flag set, the law);
        /// FS_IOC_FIEMAP (`fiemap.zig`, `fiemapIoctl`: the IPC host's verb
        /// for the interposer — the kernel never forwards it). Any other
        /// command is ENOSYS, which the kernel answers as ENOTTY.
        /// A SET is one record Put (the flags, a new ctime) under the
        /// inode's exclusive guard; a foreign-slot inode's is ONE shipped
        /// setattr verb carrying the attribute bits (charter §5.5).
        pub fn ioctl(self: *Self, c: *Ctx, a: filesystem.IoctlArgs) Error!filesystem.Ioctl {
            if (virtual_inodes.isVirtualIno(a.ino)) return error.NotImplemented;
            if (a.cmd == fiemap.FS_IOC_FIEMAP) return self.fiemapIoctl(c, a);
            const cmd = inode_flags.command(a.cmd) orelse return error.NotImplemented;
            const ok: filesystem.Ioctl = .{ .out = .{ .result = 0, .flags = 0, .in_iovs = 0, .out_iovs = 0 }, .data_len = 0 };
            const local = try localOf(a.ino);
            if (!cmd.isSet()) {
                const v = try self.readHeld(local);
                const n = inode_flags.encodeGet(cmd, v.flags, v.projid, a.out_size, c.window[filesystem.IOCTL_DATA_OFFSET..]) catch return error.InvalidArgument;
                return .{ .out = ok.out, .data_len = n };
            }
            if (a.out_size != 0) return error.InvalidArgument;
            var ioctl_sg: ScopedLocalGuard(op_guard.Guard) = .{ .io = self.io };
            defer ioctl_sg.deinit();
            if (c.needsLocalOpGuard() and !self.foreignSlot(a.ino)) {
                if (self.op_guards) |guards| ioctl_sg.bind(c, guards.acquire(self.io, a.ino, .exclusive));
            }
            if (self.foreignSlot(a.ino)) {
                c.releaseOpGuard();
                const cur = try self.readHeld(local);
                const want = inode_flags.resolveSet(cmd, cur.flags, cur.projid, a.in) catch |e| return setFlagsError(e);
                if (inode_flags.projectChangeRefused(cur, want, c.uid)) return flagRefusal();
                if (want.flags == cur.flags and want.projid == cur.projid) return ok;
                _ = try self.shipRecord(a.ino, .{ .setattr = .{
                    .flags = if (want.flags != cur.flags) (want.flags & record.INODE_FLAGS_ATTR) else null,
                    .projid = if (want.projid != cur.projid) want.projid else null,
                    .caller_root = c.uid == 0,
                } });
                fuse_inode_flag_sets.inc();
                return ok;
            }
            // Pre-check `chproj`, settle write custody, and reserve project
            // transfer quota strictly BEFORE acquiring `(3.7)` and `(4a)`.
            var xfer_res: quota_qsd.QuotaTransferReservation = .noop;
            errdefer xfer_res.release();
            var layout_lock: ?Data.LayoutGuard = null;
            errdefer if (layout_lock) |g| g.release(self.io);
            if (self.quotaEnforced()) {
                const pre_v = try self.readHeld(local);
                const pre_want = inode_flags.resolveSet(cmd, pre_v.flags, pre_v.projid, a.in) catch |e| return setFlagsError(e);
                if (inode_flags.projectChangeRefused(pre_v, pre_want, c.uid)) return flagRefusal();
                if (pre_want.flags == pre_v.flags and pre_want.projid == pre_v.projid) return ok;
                if (pre_want.projid != pre_v.projid) {
                    if (pre_v.mode & S.IFMT == S.IFREG and self.data.hasVolumes()) {
                        const rec0 = try self.readLayout(local);
                        const kind0 = kindOf(rec0);
                        self.freeLayout(rec0);
                        self.settleCustody(local, kind0);
                    }
                    const settled_v = try self.readHeld(local);
                    const old_trip: quota_types.QuotaTriplet = .{ .uid = settled_v.uid, .gid = settled_v.gid, .projid = settled_v.projid };
                    const new_trip: quota_types.QuotaTriplet = .{ .uid = settled_v.uid, .gid = settled_v.gid, .projid = pre_want.projid };
                    xfer_res = try self.reserveTransferQuota(old_trip, new_trip, c.uid, settled_v.alloc_bytes);
                    // (3.7) before `(4a)` so `v.alloc_bytes` cannot move across project transfer.
                    layout_lock = self.data.lockLayout(self.io, local);
                }
            }
            const t = try self.beginExclusive(local, @src());
            var t_owned = true;
            errdefer if (t_owned) self.store.abandon(t);
            var v = try self.readHeld(local);
            const want = inode_flags.resolveSet(cmd, v.flags, v.projid, a.in) catch |e| return setFlagsError(e);
            if (inode_flags.projectChangeRefused(v, want, c.uid)) return flagRefusal();
            if (want.flags == v.flags and want.projid == v.projid) {
                t_owned = false;
                self.store.abandon(t);
                xfer_res.release();
                if (layout_lock) |g| g.release(self.io);
                layout_lock = null;
                return ok;
            }
            var mask: u16 = record.DELTA_ATIME | record.DELTA_TIMES;
            if (want.flags != v.flags) {
                v.flags = want.flags;
                mask |= record.DELTA_FLAGS;
            }
            if (want.projid != v.projid) {
                v.projid = want.projid;
                mask |= record.DELTA_PROJID;
            }
            v.ctime = now();
            try t.stageDelta(key.TREE_INODES, &key.inodeKey(local), .{ .mask = mask, .fields = v });
            if (xfer_res.active) {
                xfer_res.alloc_bytes = v.alloc_bytes;
                try xfer_res.stage(t);
            }
            t_owned = false;
            try self.commit(c, t);
            xfer_res.finish();
            if (layout_lock) |g| g.release(self.io);
            layout_lock = null;
            _ = self.pending.retire(local);
            fuse_inode_flag_sets.inc();
            // The write law tightened: a direct client's WRITE lease of the
            // inode ends (one load when none stands; the lifecycle's
            // exclusive guard recalled before the hold, this catches a
            // grant that slipped in between — decision 0003 §AY).
            if (want.flags & record.INODE_FLAGS_RESTRICT != 0) lease_epoch.recallWrites(local);
            return ok;
        }

        fn setFlagsError(e: inode_flags.SetError) Error {
            return switch (e) {
                error.NotSupported => error.NotSupported,
                error.InvalidArgument => error.InvalidArgument,
            };
        }

        /// FS_IOC_FIEMAP (charter §4 "FIEMAP"; `fiemap.zig` is the law):
        /// one batch of the layout the daemon holds after the file's
        /// striped write custody landed — `FIEMAP_FLAG_SYNC` runs the fsync
        /// data leg first (the write-cache residents promoted, so a synced
        /// map shows no DELALLOC). A foreign-slot inode's layout is the
        /// holder's, read through the token divert as a read reads it
        /// (`readLayout`). The request passed `fiemap.prep` at its caller.
        fn fiemapIoctl(self: *Self, c: *Ctx, a: filesystem.IoctlArgs) Error!filesystem.Ioctl {
            const r = fiemap.decodeRequest(a.in, a.out_size) catch |e| return switch (e) {
                error.InvalidArgument => error.InvalidArgument,
                error.NotSupported => error.NotSupported,
            };
            const out = c.window[filesystem.IOCTL_DATA_OFFSET..];
            if (out.len < @sizeOf(fiemap.Fiemap)) return error.InvalidArgument;
            const local = try localOf(a.ino);
            fuse_fiemap_requests.inc();
            if (self.data.hasVolumes()) {
                if (r.sync()) {
                    const rec = try self.readLayout(local);
                    defer self.freeLayout(rec);
                    const staged_key: ?staging.StagingKey = if (rec) |lr| (if (lr.layout.kind == .staged) stagingKeyOf(local, lr.layout) else null) else null;
                    try self.data.fsync(self.io, local, staged_key);
                    fuse_fiemap_syncs.inc();
                } else if (self.data.hasWriteCustody(local)) self.data.flushCustody(self.io, local);
            }
            const rec = try self.readLayout(local);
            defer self.freeLayout(rec);
            const cap = fiemap.batchCap(r, out.len);
            var em = fiemap.Emitter.init(fiemap.Range.of(r.start, r.length), fiemap.extentsOf(out, cap), r.extent_count == 0);
            if (rec) |lr| try self.fiemapFeed(local, a.ino, lr.layout, &em);
            const n = em.finish();
            return .{ .out = .{ .result = 0, .flags = 0, .in_iovs = 0, .out_iovs = 0 }, .data_len = fiemap.encodeReply(r, n, if (r.extent_count == 0) 0 else n, out) };
        }

        /// The file's runs, ascending, into the emitter (`fiemap.zig`'s
        /// law per layout kind).
        fn fiemapFeed(self: *Self, local: u64, global: u64, l: Layout, em: *fiemap.Emitter) Error!void {
            const encoded = !self.data.isPassthrough();
            switch (l.kind) {
                .inline_ => if (fiemap.inlineRun(@min(l.data.len, l.size))) |r| {
                    _ = em.push(r);
                },
                .staged => {
                    if (self.data.stagedLease(stagingKeyOf(local, l))) |lease| {
                        lease.release();
                        if (fiemap.delallocRun(l.size)) |r| _ = em.push(r);
                        return;
                    }
                    if (l.durableCopy()) |m| {
                        _ = em.push(fiemap.mappingRun(0, m, self.block_size, self.data.volumeOrdinal(m.vol_tag), encoded));
                        return;
                    }
                    // Another member's write cache holds the bytes (a
                    // foreign read recalls them; FIEMAP reports them unplaced).
                    if (self.foreignSlot(global)) if (fiemap.delallocRun(l.size)) |r| {
                        _ = em.push(r);
                    };
                },
                .packed_ => if (l.durableCopy()) |m| {
                    _ = em.push(fiemap.mappingRun(0, m, self.block_size, self.data.volumeOrdinal(m.vol_tag), encoded));
                },
                .striped => {
                    if (l.kvmapHead()) |head| return self.fiemapKvmap(local, head, em, encoded);
                    const from = em.range.firstBlock(self.block_size);
                    for (0..l.entries.len) |i| {
                        const e = l.entry(self.geo.chunk, i);
                        if (e.block < from) continue;
                        if (em.push(fiemap.mappingRun(@as(u64, e.block) * self.block_size, e.mapping, self.block_size, self.data.volumeOrdinal(e.mapping.vol_tag), encoded)) == .done) return;
                    }
                },
            }
        }

        /// A tree-mapped file's runs: the block-map tree paged through the
        /// plane from the range's first block; a RUN record is one run of
        /// consecutive device blocks (one per block on a transformed set).
        fn fiemapKvmap(self: *Self, local: u64, head: Layout.KvmapHead, em: *fiemap.Emitter, encoded: bool) Error!void {
            const Feed = struct {
                fs: *Self,
                em: *fiemap.Emitter,
                encoded: bool,

                fn visit(f: *@This(), r: kvmap.Rec, ceiling: u64) bool {
                    const bs = f.fs.block_size;
                    if (r.special) |m| return f.em.push(fiemap.mappingRun(@as(u64, r.index) * bs, m, bs, f.fs.data.volumeOrdinal(m.vol_tag), f.encoded)) == .more;
                    const end = @min(r.end(), ceiling);
                    var b: u64 = r.index;
                    if (f.encoded) {
                        while (b < end) : (b += 1) {
                            if (f.em.push(fiemap.mappingRun(b * bs, r.bindingAt(@intCast(b), f.fs.geo.chunk), bs, f.fs.data.volumeOrdinal(r.vol_tag), true)) == .done) return false;
                        }
                        return true;
                    }
                    return f.em.push(fiemap.blocksRun(b * bs, (end - b) * bs, f.fs.data.volumeOrdinal(r.vol_tag), r.offset)) == .more;
                }
            };
            var feed: Feed = .{ .fs = self, .em = em, .encoded = encoded };
            const from = em.range.firstBlock(self.block_size);
            if (from >= key.BLOCK_INDEX_MAP_BLOB) return;
            try self.data.walkKvmap(local, head, @intCast(from), &feed, Feed.visit);
        }
    };
}

// ---------------------------------------------------------------------------
// The volume-less data face: a set that formatted no `sqdata://` member.
// Every striped-arm entry is unreachable (`hasVolumes` gates them) and
// says so loud if ever reached.
// ---------------------------------------------------------------------------

pub const NoData = struct {
    /// The derived inline bound at one page (charter §6.1).
    inline_max: u64 = layout.INLINE_MAX_FLOOR,
    /// `lockLayout` acquisitions and the balance (test observables).
    layout_locks_taken: u32 = 0,
    layout_lock_held: u32 = 0,

    pub const OwnBlock = struct { mapping: Mapping, proof: layout.DmaProof };
    pub const Space = struct { total_bytes: u64, free_bytes: u64 };

    pub fn hasVolumes(_: *const NoData) bool {
        return false;
    }
    pub fn stagingOn(_: *const NoData) bool {
        return false;
    }
    pub fn isPassthrough(_: *const NoData) bool {
        return true;
    }
    pub fn blockSize(_: *const NoData) u64 {
        return layout.DEFAULT_CHUNK;
    }
    pub fn inlineMax(self: *const NoData) u64 {
        return self.inline_max;
    }
    pub fn geometry(_: *const NoData) layout.Geometry {
        return .default;
    }
    pub fn refsSeam(_: *NoData) layout.RefsSeam {
        return .{ .ctx = @ptrCast(@constCast(&none_ctx)), .stage_add = &noRef, .stage_release = &noRef };
    }
    const none_ctx: u8 = 0;
    fn noRef(_: *anyopaque, _: *tx.KvTx, _: layout.RefOp) Allocator.Error!void {}
    pub fn forgetShape(_: *NoData, _: u64) void {}
    /// No striped write lands on a volume-less set: no raise to judge.
    pub fn noteSizeSet(_: *NoData, _: u64) Allocator.Error!void {}
    pub fn sizeSetSince(_: *NoData, _: u64, _: u64) bool {
        return false;
    }
    pub fn canStoreHeld(_: *const NoData) bool {
        return false;
    }
    pub fn write(_: *NoData, _: Io, _: u64, _: u64, _: write_admit.Payload, _: op_guard.Class, _: seams.FileView, _: ?write_admit.ParkHook) write_admit.Error!write_admit.Outcome {
        unreachable; // gated by hasVolumes
    }
    pub fn zeroExtension(_: *NoData, _: Io, _: u64, _: u64, _: u64) write_admit.Error!void {
        unreachable; // every layout on this set is inline
    }
    pub fn read(_: *NoData, _: Io, _: u64, _: u64, _: []u8, _: bool, _: bool, _: ?read_path.FileInfo) Error!usize {
        unreachable; // every layout on this set is inline
    }
    pub fn ownBlock(_: *NoData, _: Io, _: u64, _: []const u8) Error!OwnBlock {
        unreachable;
    }
    pub fn abandonOwnBlock(_: *NoData, _: OwnBlock) void {}
    pub fn ownBlockPublished(_: *NoData, _: OwnBlock) void {}
    /// A volume-less set frees nothing, so no release holds a block.
    pub fn holdReleases(_: *NoData, _: []const layout.MapEntry) void {}
    pub fn dropReleases(_: *NoData, _: []const layout.MapEntry) void {}
    pub fn freeBindings(_: *NoData, _: Io, _: []const Mapping) void {}
    pub fn flushCustody(_: *NoData, _: Io, _: u64) void {}
    pub fn discardAtDelete(_: *NoData, _: u64) void {}
    pub fn discardAtDestroy(_: *NoData, _: Io, _: u64, _: bool, _: ?staging.StagingKey) void {}
    pub fn clearDeleted(_: *NoData, _: u64) void {}
    pub fn flushAllCustody(_: *NoData, _: Io) void {}
    pub fn releaseIno(_: *NoData, _: Io, _: u64) void {}
    pub fn drainAged(_: *NoData, _: Io, _: u64, _: u64) open_table.Drained {
        return .{ .landed = false, .kept_born_ns = null };
    }
    pub fn hasWriteCustody(_: *NoData, _: u64) bool {
        return false;
    }
    pub fn custodyFloor(_: *NoData, _: Io, _: u64) u64 {
        return std.math.maxInt(u64);
    }
    pub fn barrierData(_: *NoData, _: Io, _: []const u64) Error!void {}
    /// A volume-less set has no wire: a foreign publish cannot ship.
    pub fn publishForeign(_: *NoData, _: Io, _: u64, _: Layout, _: []const layout.DmaProof, _: bool, _: u64) Error!bool {
        return error.HolderUnreachable;
    }
    pub fn fsync(_: *NoData, _: Io, _: u64, _: ?staging.StagingKey) Error!void {}
    pub fn syncfs(_: *NoData, _: Io, _: *fsync_mod.SyncfsProf) Error!void {}
    pub fn statfs(_: *NoData) ?Space {
        return null;
    }
    pub fn mintFileId(_: *NoData, _: u64) layout.FileId {
        return layout.zero_file_id;
    }
    pub fn writeCacheAdmits(_: *NoData, _: staging.StagingKey, _: u64) bool {
        return true;
    }
    pub fn stageImage(_: *NoData, _: staging.StagingKey, _: []const u8, _: staging.Slack) Error!u64 {
        return error.NotSupported;
    }
    pub fn overwriteStaged(_: *NoData, _: Io, _: staging.StagingKey, _: u64, _: []const u8) Error!?u64 {
        return null;
    }
    pub const StagedPoint = struct { size: u64, file_id: layout.FileId };
    pub fn stagedPoint(_: *NoData, _: u64) Error!?StagedPoint {
        return null;
    }
    pub const CachedReadHead = struct {
        size: u64,
        flags: u32 = 0,
        uid: u32 = 0,
        gid: u32 = 0,
        projid: u32 = 0,
        atime: u64 = 0,
        mtime: u64 = 0,
        ctime: u64 = 0,
        kind: layout.Kind,
        file_id: layout.FileId = layout.zero_file_id,
        durable_copy: ?layout.Mapping = null,
    };
    pub fn stagedPointCached(_: *NoData, _: u64) ?StagedPoint {
        return null;
    }
    pub fn cachedReadHead(_: *NoData, _: u64) ?CachedReadHead {
        return null;
    }
    pub fn cachedLayoutKind(_: *NoData, _: u64) ?layout.Kind {
        return null;
    }
    pub fn conflictEpoch(_: *NoData, _: u64) u64 {
        return 0;
    }
    pub fn bumpWriteEpoch(_: *NoData, _: u64) void {}
    pub fn foreignWriteEpoch(_: *NoData, _: u64) u64 {
        return 0;
    }
    pub fn appendStaged(_: *NoData, _: staging.StagingKey, _: u64, _: []const u8) Error!?u64 {
        return null;
    }
    pub fn releaseStaged(_: *NoData, _: staging.StagingKey, _: ?u64) void {}
    pub fn stagedLease(_: *NoData, _: staging.StagingKey) ?staging.Segment.Lease {
        return null;
    }
    /// No volume, no device address (FIEMAP's physical half).
    pub fn volumeOrdinal(_: *NoData, _: u64) ?u16 {
        return null;
    }
    /// A volume-less set maps no file through the block-map tree.
    pub fn walkKvmap(_: *NoData, _: u64, _: Layout.KvmapHead, _: u32, ctx: anytype, comptime _: fn (@TypeOf(ctx), kvmap.Rec, u64) bool) Error!void {
        return error.InputOutput;
    }
    pub fn readMappingImage(_: *NoData, _: Mapping, _: []u8) Error![]const u8 {
        return error.NotSupported;
    }
    /// The (3.7) layout lock of a plane-less set: nothing to exclude, but
    /// the acquisition is RECORDED (the rail sees (1) → (3.7) → (4a) on
    /// the truncate paths) and counted for the tests.
    pub const LayoutGuard = struct {
        owner: *NoData,

        pub fn release(self: LayoutGuard, _: Io) void {
            lock_order.released(.layout);
            self.owner.layout_lock_held -= 1;
        }
    };
    pub fn lockLayout(self: *NoData, _: Io, _: u64) LayoutGuard {
        lock_order.acquiring(.layout);
        self.layout_locks_taken += 1;
        self.layout_lock_held += 1;
        return .{ .owner = self };
    }
    pub fn stageKvmapShrink(_: *NoData, _: *tx.KvTx, _: u64, _: Layout, _: u8, _: u64) Error!u32 {
        unreachable; // no tree-mapped head exists on a volume-less set
    }
    pub fn stageKvmapCorpse(_: *NoData, _: *tx.KvTx, _: u64, _: Layout, _: u8) Error!void {
        unreachable;
    }
    pub fn drainKvmapSweep(_: *NoData, _: u64, _: u64) void {}
    /// fallocate's block-level acts (charter §6.6): every file of a
    /// volume-less set is inline, so none is ever asked.
    pub const Reserved = write_admit.WritePath.Reserved;
    pub const Shift = seams.MapSeam.Shift;
    pub const ShiftError = Error || error{Unsupported};
    pub const Bound = enum { hole, reserved, written };
    pub fn reserveBlocks(_: *NoData, _: Io, _: u64, _: u32, _: u32, _: bool) write_admit.Error!Reserved {
        unreachable;
    }
    pub fn punchBlocks(_: *NoData, _: Io, _: u64, _: u32, _: u32) Error!u64 {
        unreachable;
    }
    pub fn shiftBlocks(_: *NoData, _: Io, _: u64, _: Shift) ShiftError!u64 {
        unreachable;
    }
    pub fn boundAt(_: *NoData, _: u64, _: u32) Bound {
        unreachable;
    }
    pub fn zeroRange(_: *NoData, _: Io, _: u64, _: u64, _: u64, _: u64) write_admit.Error!void {
        unreachable;
    }
    pub fn inlineMapCap(_: *const NoData) u32 {
        return 64; // stub value; NoData never persists striped layouts
    }
    pub fn kvmapChunk(_: *const NoData) u32 {
        return kvmap.CROSSING_CHUNK;
    }
    pub fn stampBlockMapTree(_: *NoData) Error!void {}
    pub fn sealOpenPackForClone(_: *NoData, _: Mapping) void {}
    pub fn pinForClone(_: *NoData, _: Mapping) bool {
        return true;
    }
    pub fn unpinForClone(_: *NoData, _: Mapping) void {}
    pub fn invalidateMapCache(_: *NoData, _: u64) void {}
};

// ---------------------------------------------------------------------------
// Tests. The in-RAM store runs the POSIX mini-suite through the lifecycle
// on every host; the Linux KV backend runs it through the device path.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// An in-RAM store: a sorted `(kind, key) → value` table that applies a
/// transaction's records on commit with the fold algebra's semantics (Put
/// upserts, Delete removes, a Delta overwrites its masked fields on an
/// existing base and folds to nothing on an absent one).
pub const MemStore = struct {
    pub const StoreError = error{ OutOfMemory, Io, WouldBlock, NoSpaceLeft };

    gpa: Allocator,
    lock: jc.SpinLock = .{},
    entries: std.ArrayList(Row) = .empty,
    /// The seam for the real store's try-only refusals (a demand page, a
    /// load's cohort wait under `node_cache.try_only`): the next N lookups
    /// made try-only answer `try_only_refusal` (`WouldBlock`, the contract;
    /// `Io`, the read failure a caller must treat the same way).
    try_only_refusals: u32 = 0,
    try_only_refusal: StoreError = error.WouldBlock,
    /// Starts past the base so no test ino is identity-mapped between its
    /// local and global forms (`(local − 2) · W + 2`): a global/local mix-up
    /// in a handler is a loud ENOENT here, not a coincidence.
    next_ino: u64 = inos.LOCAL_INO_BASE + 3,
    seed: u64 = 0x5EED_0F_7E57,
    name_key: key.NameKey = .init(0x5EED_0F_7E57),
    node_size_: usize = 65536,
    commits: u64 = 0,
    /// Records the commits carried (Σ staged per commit: an op's record
    /// count is a law the tests pin, decision 0003 §AV).
    records_committed: u64 = 0,
    /// The last commit's `kernel_origin` / `kernel_told` (the kernel
    /// view's law) and `leafwise` (§BW: a corpse's destroy alone).
    last_kernel_origin: bool = false,
    last_kernel_told: bool = false,
    last_leafwise: bool = false,
    fsyncs: u64 = 0,
    /// Value bytes `lookup` and `range` copied out (a view copies none).
    value_bytes_copied: u64 = 0,
    /// Point reads (`lookup`, `lookupView`) and `range`s served.
    reads: u64 = 0,
    /// A real member's fail-stop latch (`journal.FailureLatch`): set,
    /// `isFailed` says so and every commit refuses as the device would.
    failed: bool = false,
    /// A full metadata heap (`heap_law.admitHeapLocked`): set, a commit
    /// staging more Deletes than this refuses `NoSpaceLeft` whole, as a
    /// member whose leaves need more compaction extents than the heap
    /// holds above its floor is refused (null = room for every commit).
    space_room: ?usize = null,

    const Row = struct { kind: u8, k: []u8, v: []u8 };

    pub fn init(gpa: Allocator) Allocator.Error!MemStore {
        var self: MemStore = .{ .gpa = gpa };
        // The root directory, as `format` writes it.
        const root: InodeValue = .{ .mode = S.IFDIR | 0o755, .nlink = 2, .atime = 1, .mtime = 1, .ctime = 1 };
        try self.upsert(key.TREE_INODES, &key.inodeKey(inos.ROOT_INO), &root.encode());
        return self;
    }

    pub fn deinit(self: *MemStore) void {
        for (self.entries.items) |r| {
            self.gpa.free(r.k);
            self.gpa.free(r.v);
        }
        self.entries.deinit(self.gpa);
    }

    pub fn coreError(e: StoreError) errors.Error {
        return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.Io => error.InputOutput,
            error.WouldBlock => error.WouldBlock,
            error.NoSpaceLeft => error.NoSpaceLeft,
        };
    }

    fn order(kind: u8, k: []const u8, r: Row) std.math.Order {
        if (kind != r.kind) return std.math.order(kind, r.kind);
        return key.order(k, r.k);
    }

    /// Index of `(kind, k)` or where it would go.
    fn find(self: *MemStore, kind: u8, k: []const u8) struct { idx: usize, hit: bool } {
        var lo: usize = 0;
        var hi: usize = self.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (order(kind, k, self.entries.items[mid])) {
                .lt => hi = mid,
                .gt => lo = mid + 1,
                .eq => return .{ .idx = mid, .hit = true },
            }
        }
        return .{ .idx = lo, .hit = false };
    }

    fn upsert(self: *MemStore, kind: u8, k: []const u8, v: []const u8) Allocator.Error!void {
        const f = self.find(kind, k);
        const vd = try self.gpa.dupe(u8, v);
        if (f.hit) {
            self.gpa.free(self.entries.items[f.idx].v);
            self.entries.items[f.idx].v = vd;
            return;
        }
        errdefer self.gpa.free(vd);
        const kd = try self.gpa.dupe(u8, k);
        errdefer self.gpa.free(kd);
        try self.entries.insert(self.gpa, f.idx, .{ .kind = kind, .k = kd, .v = vd });
    }

    fn remove(self: *MemStore, kind: u8, k: []const u8) void {
        const f = self.find(kind, k);
        if (!f.hit) return;
        const r = self.entries.orderedRemove(f.idx);
        self.gpa.free(r.k);
        self.gpa.free(r.v);
    }

    pub fn begin(self: *MemStore, site: tx.Site) Allocator.Error!*tx.KvTx {
        const t = try self.gpa.create(tx.KvTx);
        t.* = tx.KvTx.init(self.gpa, site);
        return t;
    }

    pub fn abandon(self: *MemStore, t: *tx.KvTx) void {
        t.deinit();
        self.gpa.destroy(t);
    }

    /// No door: every slot is this store's.
    pub fn enterDoor(_: *MemStore, _: u16, _: *tx.DoorTokens) StoreError!void {}

    /// Apply, then drop the guards with the tx (the terminal outcome).
    pub fn commit(self: *MemStore, t: *tx.KvTx) StoreError!void {
        defer self.abandon(t);
        if (self.failed) return error.Io;
        if (self.space_room) |room| {
            var deletes: usize = 0;
            for (t.staged.items) |s| deletes += @intFromBool(s.kind == .delete);
            if (deletes > room) return error.NoSpaceLeft;
        }
        self.lock.lock();
        defer self.lock.unlock();
        for (t.staged.items) |s| {
            if (key.isJournalOnlyKind(s.tree_id)) continue;
            switch (s.kind) {
                .put => try self.upsert(s.tree_id, s.key, s.value),
                .delete => self.remove(s.tree_id, s.key),
                .delta => {
                    const f = self.find(s.tree_id, s.key);
                    if (!f.hit) continue;
                    var base = InodeValue.decode(self.entries.items[f.idx].v) catch return error.Io;
                    const d = record.InodeDelta.decode(s.value) catch return error.Io;
                    d.apply(&base);
                    const enc = base.encode();
                    try self.upsert(s.tree_id, s.key, &enc);
                },
            }
        }
        self.commits += 1;
        self.records_committed += t.staged.items.len;
        self.last_kernel_origin = t.kernel_origin;
        self.last_kernel_told = t.kernel_told;
        self.last_leafwise = t.leafwise;
    }

    pub fn lookup(self: *MemStore, gpa: Allocator, kind: u8, k: []const u8) StoreError!?[]u8 {
        self.lock.lock();
        defer self.lock.unlock();
        if (node_cache.try_only and self.try_only_refusals > 0) {
            self.try_only_refusals -= 1;
            return self.try_only_refusal;
        }
        self.reads += 1;
        const f = self.find(kind, k);
        if (!f.hit) return null;
        self.value_bytes_copied += self.entries.items[f.idx].v.len;
        return try gpa.dupe(u8, self.entries.items[f.idx].v);
    }

    pub fn lookupView(self: *MemStore, _: Allocator, kind: u8, k: []const u8, comptime T: type, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8) T) StoreError!?T {
        self.lock.lock();
        defer self.lock.unlock();
        // The set's view descends like its lookup: a try-only miss refuses.
        if (node_cache.try_only and self.try_only_refusals > 0) {
            self.try_only_refusals -= 1;
            return self.try_only_refusal;
        }
        self.reads += 1;
        const f = self.find(kind, k);
        if (!f.hit) return null;
        return visit(ctx, self.entries.items[f.idx].v);
    }

    pub fn firstLiveView(self: *MemStore, _: Allocator, kind: u8, start: []const u8, end: []const u8, comptime T: type, ctx: anytype, comptime visit: fn (@TypeOf(ctx), []const u8, []const u8) T) StoreError!?T {
        self.lock.lock();
        defer self.lock.unlock();
        if (key.lessThan(end, start)) return null;
        self.reads += 1;
        const i = self.find(kind, start).idx;
        if (i >= self.entries.items.len) return null;
        const r = self.entries.items[i];
        if (r.kind != kind or key.lessThan(end, r.k)) return null;
        return visit(ctx, r.k, r.v);
    }

    pub fn range(self: *MemStore, gpa: Allocator, kind: u8, start: []const u8, end: []const u8, max: usize, out: *std.ArrayList(tree.KeyValue)) StoreError!void {
        self.lock.lock();
        defer self.lock.unlock();
        self.reads += 1;
        var i = self.find(kind, start).idx;
        var n: usize = 0;
        while (i < self.entries.items.len and n < max) : (i += 1) {
            const r = self.entries.items[i];
            if (r.kind != kind or key.lessThan(end, r.k)) break;
            self.value_bytes_copied += r.v.len;
            try out.append(gpa, .{ .key = try gpa.dupe(u8, r.k), .value = try gpa.dupe(u8, r.v) });
            n += 1;
        }
    }

    pub fn fsync(self: *MemStore) StoreError!void {
        self.fsyncs += 1;
    }

    /// One store, one journal: an inode's fsync is the store's.
    pub fn fsyncIno(self: *MemStore, _: u64) StoreError!void {
        self.fsyncs += 1;
    }

    /// One store, one keyspace: the parent, the mint decision and the
    /// minting stream are the set facade's concerns; every mint is slot
    /// 0's.
    pub fn dirsMaySpread(_: *MemStore) bool {
        return false;
    }

    pub fn allocateIno(self: *MemStore, _: u64, _: bool, _: bool, _: u32, _: dir_place.Child) StoreError!u64 {
        self.lock.lock();
        defer self.lock.unlock();
        const i = self.next_ino;
        self.next_ino += 1;
        return i;
    }

    pub fn allocatedInos(self: *MemStore) u64 {
        self.lock.lock();
        defer self.lock.unlock();
        return self.next_ino - inos.LOCAL_INO_BASE;
    }

    pub fn nameKey(self: *const MemStore) *const key.NameKey {
        return &self.name_key;
    }

    pub fn nodeSize(self: *const MemStore) usize {
        return self.node_size_;
    }

    pub const Space = struct { total_bytes: u64, free_bytes: u64 };

    pub fn space(_: *const MemStore) Space {
        return .{ .total_bytes = 64 << 20, .free_bytes = 48 << 20 };
    }

    pub fn isFailed(self: *const MemStore) bool {
        return self.failed;
    }

    /// Records of one kind (a test's census).
    pub fn countKind(self: *MemStore, kind: u8) usize {
        var n: usize = 0;
        for (self.entries.items) |r| {
            if (r.kind == kind) n += 1;
        }
        return n;
    }
};

pub const MemFs = KvFs(MemStore, NoData);

test "the layout record is the v4 `layout.Layout`: an inline write publishes kind inline with the payload as the record; the data face of a volume-less set is one page inline" {
    var nd: NoData = .{};
    try testing.expectEqual(@as(u64, 4096), nd.inlineMax());
    try testing.expect(!nd.hasVolumes() and !nd.stagingOn());
    const data: [5]u8 = "hello".*;
    const l = Layout.inlineData(5, &data);
    const enc = try l.encodeAlloc(testing.allocator);
    defer testing.allocator.free(enc);
    const back = try Layout.decode(enc, .default);
    try testing.expectEqual(layout.Kind.inline_, back.kind);
    try testing.expectEqualStrings("hello", back.data);
}

test "a file carrying S_ISUID/S_ISGID is served with attr TTL 0 on GETATTR, LOOKUP, CREATE and SETATTR replies — the kernel caches no mode KILLPRIV_V2 is about to clear under it (the WRITE reply carries no attrs and the kernel invalidates none); a plain file keeps the mount's TTL (repro-port: fstests generic/355 — stat after a priv-killing direct write showed the cached -rwSr-Sr--)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const ttl = h.fs.ttls.attr_ns;
    try testing.expect(ttl > 0);
    const plain = try h.create(1, "plain", 0o644);
    const g0 = h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, plain);
    try testing.expectEqual(ttl / std.time.ns_per_s, (abi.decodeExact(abi.fuse_attr_out, g0.outBytes()) orelse return error.TestBadReply).attr_valid);
    // CREATE of a setuid file: the entry's attr TTL is 0.
    const c = h.call(.{ .create = .{ .name = "suid", .flags = 0, .mode = 0o4755, .umask = 0, .open_flags = 0 } }, 1);
    const ce = abi.decodePrefix(abi.fuse_entry_out, c.outBytes()) orelse return error.TestBadReply;
    try testing.expectEqual(@as(u64, 0), ce.attr_valid);
    try testing.expectEqual(@as(u64, 0), ce.attr_valid_nsec);
    const suid = ce.nodeid;
    // GETATTR and LOOKUP: 0 as well.
    const g1 = h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, suid);
    const a1 = abi.decodeExact(abi.fuse_attr_out, g1.outBytes()) orelse return error.TestBadReply;
    try testing.expectEqual(@as(u64, 0), a1.attr_valid);
    try testing.expectEqual(@as(u64, 0), a1.attr_valid_nsec);
    const l1 = try h.entry(h.lookup(1, "suid"));
    try testing.expectEqual(@as(u64, 0), l1.attr_valid);
    // A setgid-only file (the group-exec sgid KILLPRIV clears) too.
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_MODE;
    sa.mode = 0o2755;
    const s1 = h.setattr(plain, sa);
    try testing.expectEqual(@as(u64, 0), (abi.decodeExact(abi.fuse_attr_out, s1.outBytes()) orelse return error.TestBadReply).attr_valid);
    // Once the bits are gone the mount's TTL returns.
    _ = h.write(suid, 0, "y", abi.FUSE_WRITE_KILL_SUIDGID);
    const g2 = h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, suid);
    const a2 = abi.decodeExact(abi.fuse_attr_out, g2.outBytes()) orelse return error.TestBadReply;
    try testing.expectEqual(@as(u32, S.IFREG | 0o755), a2.attr.mode);
    try testing.expectEqual(ttl / std.time.ns_per_s, a2.attr_valid);
}

test "an interception mount is isolated (decision 0003 §CE): under its law every class is T_owner — directories, entries, regular files' attrs on LOOKUP and GETATTR — while a SETATTR or LINK reply of a regular file (installed unchecked) takes the charter's attr class; a kernel size set moves the ring's high-water; a peered law is the charter's classes everywhere" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const short = h.fs.ttls.attr_ns;
    const long = mount_options.isolatedTtlNs(45_000);
    try testing.expect(short < long);
    var law = mount_options.TtlLaw.init(h.fs.ttls, 0, long, false);
    var ring = try ring_inodes.Table.init(testing.allocator, 64);
    defer ring.deinit(testing.allocator);
    h.fs.ttl_law = &law;
    h.fs.ring = &ring;
    const s_of = struct {
        fn attrValid(c: Loopback.Captured) !u64 {
            const a = abi.decodeExact(abi.fuse_attr_out, c.outBytes()) orelse return error.TestBadReply;
            return a.attr_valid * std.time.ns_per_s + a.attr_valid_nsec;
        }
        fn entryValid(e: abi.fuse_entry_out) u64 {
            return e.entry_valid * std.time.ns_per_s + e.entry_valid_nsec;
        }
        fn entryAttrValid(e: abi.fuse_entry_out) u64 {
            return e.attr_valid * std.time.ns_per_s + e.attr_valid_nsec;
        }
    };
    const d = try h.mkdir(1, "d");
    const f = try h.create(d, "f", 0o644);
    var other = f + 1;
    while (ring.stripeOf(other) == ring.stripeOf(f)) other += 1;
    // The isolated classes everywhere: a directory and a file.
    const de = try h.entry(h.lookup(1, "d"));
    try testing.expectEqual(long, s_of.entryValid(de));
    try testing.expectEqual(long, s_of.entryAttrValid(de));
    try testing.expectEqual(long, try s_of.attrValid(h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, d)));
    const fe = try h.entry(h.lookup(d, "f"));
    try testing.expectEqual(long, s_of.entryValid(fe));
    try testing.expectEqual(long, s_of.entryAttrValid(fe));
    try testing.expectEqual(long, try s_of.attrValid(h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f)));
    // SETATTR and LINK replies of a regular file are installed unchecked:
    // the window's class; a directory's SETATTR keeps the mount's.
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_MODE;
    sa.mode = 0o600;
    try testing.expectEqual(short, try s_of.attrValid(h.setattr(f, sa)));
    sa.mode = 0o755;
    try testing.expectEqual(long, try s_of.attrValid(h.setattr(d, sa)));
    const le = try h.entry(h.call(.{ .link = .{ .oldnodeid = f, .newname = "f2" } }, d));
    try testing.expectEqual(long, s_of.entryValid(le));
    try testing.expectEqual(short, s_of.entryAttrValid(le));
    // A truncate through the kernel: the ring's high-water is the new
    // size and its generation moved (a ring write admitted before it
    // raises nothing past it).
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "0123456789", 0).errno());
    ring.word(f).store(@bitCast(ring_inodes.Word{ .hwm = 10, .gen = 0, .last_fire_s = 0 }), .seq_cst);
    var tr = abi.zeroed(abi.fuse_setattr_in);
    tr.valid = abi.FATTR_SIZE;
    tr.size = 3;
    _ = try h.attr(h.setattr(f, tr));
    const w: ring_inodes.Word = @bitCast(ring.word(f).load(.seq_cst));
    try testing.expectEqual(@as(u48, 3), w.hwm);
    try testing.expectEqual(@as(u3, 1), w.gen);
    try testing.expectEqual(@as(u64, 0), ring.word(other).load(.seq_cst));
    // A member joined: the peered classes everywhere.
    try testing.expect(law.enterPeered());
    try testing.expectEqual(short, try s_of.attrValid(h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, d)));
    try testing.expectEqual(short, s_of.entryValid(try h.entry(h.lookup(d, "f"))));
    try testing.expectEqual(short, try s_of.attrValid(h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f)));
}

test "opendir sets FOPEN_CACHE_DIR (omitting FOPEN_KEEP_CACHE while relatime update is due, keeping it once stamped or under O_NOATIME/noatime/nodiratime) and drops to 0 on strictatime, ro, or after enterPeered" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const d = try h.mkdir(1, "cached_dir");
    const openFlags = struct {
        fn of(c: Loopback.Captured) !u32 {
            const o = abi.decodeExact(abi.fuse_open_out, c.outBytes()) orelse return error.TestBadReply;
            return o.open_flags;
        }
    }.of;
    // Default test harness (ttl_law null): 0.
    try testing.expectEqual(@as(u32, 0), try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d)));
    // Isolated RW relatime mount on a fresh dir (atime == mtime):
    // - O_NOATIME keeps cache (`FOPEN_CACHE_DIR | FOPEN_KEEP_CACHE`).
    // - Plain opendir omits `FOPEN_KEEP_CACHE` (`FOPEN_CACHE_DIR` only) so an
    //   earlier O_NOATIME listing cannot suppress the first plain relatime stamp.
    // - After a plain readdir advances atime, plain opendir returns both flags.
    var law = mount_options.TtlLaw.init(.{}, 0, 45 * std.time.ns_per_s, false);
    h.fs.ttl_law = &law;
    const both: u32 = abi.FOPEN_CACHE_DIR | abi.FOPEN_KEEP_CACHE;
    try testing.expectEqual(both, try openFlags(h.call(.{ .opendir = .{ .flags = atime.O_NOATIME, .open_flags = 0 } }, d)));
    try testing.expectEqual(@as(u32, abi.FOPEN_CACHE_DIR), try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d)));
    const entries = try h.opens.trackedEntries(testing.allocator);
    defer testing.allocator.free(entries);
    var saw_dir = false;
    for (entries) |e| if (e.ino == d and e.dir) {
        saw_dir = true;
    };
    try testing.expect(saw_dir);
    awaitCoarseTickAfter(@bitCast(clock.realtimeCoarseNs()));
    _ = h.call(.{ .readdir = .{ .fh = 0, .offset = 0, .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 } }, d);
    try testing.expectEqual(both, try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d)));
    // strictatime disables directory caching so every readdir stamps atime.
    _ = h.fs.atime_law.set(.{ .posture = .strictatime, .read_only = false });
    try testing.expectEqual(@as(u32, 0), try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d)));
    // Read-only disables directory caching (may follow another writer).
    _ = h.fs.atime_law.set(.{ .posture = .relatime, .read_only = true });
    try testing.expectEqual(@as(u32, 0), try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d)));
    // Back to RW noatime (and fresh dir under nodiratime): both flags.
    _ = h.fs.atime_law.set(.{ .posture = .noatime, .read_only = false });
    try testing.expectEqual(both, try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d)));
    const d2 = try h.mkdir(1, "nodir_cached");
    _ = h.fs.atime_law.set(.{ .posture = .relatime, .nodiratime = true, .read_only = false });
    try testing.expectEqual(both, try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d2)));
    // Joining a peer flips to 0 immediately.
    try testing.expect(law.enterPeered());
    try testing.expectEqual(@as(u32, 0), try openFlags(h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, d)));
}

test "the drain worker's try-only LOOKUP / GETATTR (decision 0003 §AB.1) answers exactly what the lane answers — a present name's entry with its lookup reference noted, an absent name's negative entry, a GETATTR's attrs; a virtual or dot name declines to the lane" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const ino = try h.create(1, "f", 0o644);
    const lane = try h.entry(h.lookup(1, "f"));
    var out: codec.OutBuf = undefined;
    const meta: lifecycle.Meta = .{ .unique = 77, .nodeid = 1, .uid = 0, .gid = 0, .pid = 1 };
    const refs0 = h.opens.get(ino).?.lookups;
    const r = h.d.probeMeta(.{ .lookup = .{ .name = "f" } }, meta, &out) orelse return error.TestExpectedEqual;
    const e = abi.decodePrefix(abi.fuse_entry_out, r.out) orelse return error.TestBadReply;
    try testing.expectEqual(lane.nodeid, e.nodeid);
    try testing.expectEqual(lane.attr.size, e.attr.size);
    try testing.expectEqual(refs0 + 1, h.opens.get(ino).?.lookups);
    const neg = h.d.probeMeta(.{ .lookup = .{ .name = "absent" } }, meta, &out) orelse return error.TestExpectedEqual;
    try testing.expectEqual(@as(u64, 0), (abi.decodePrefix(abi.fuse_entry_out, neg.out) orelse return error.TestBadReply).nodeid);
    var gm = meta;
    gm.nodeid = ino;
    const g = h.d.probeMeta(.{ .getattr = .{ .flags = 0, .fh = null } }, gm, &out) orelse return error.TestExpectedEqual;
    try testing.expectEqual(ino, (abi.decodeExact(abi.fuse_attr_out, g.out) orelse return error.TestBadReply).attr.ino);
    try testing.expect(h.d.probeMeta(.{ .lookup = .{ .name = "." } }, meta, &out) == null);
    try testing.expect(h.d.probeMeta(.{ .lookup = .{ .name = ".stats" } }, meta, &out) == null);
}

test "the fallocate setid strip (fstests generic/683; `economy.fallocateStripMode` = `setattr_should_drop_suidgid`): S_ISUID killed when set; S_ISGID when set and the file is group-exec or the caller is outside its group (6666 → 666, 6676 → 676, 6766 → 766, 6777 → 777, 2676 → 676, 2777 → 777, 2666 → 666 for a non-member); CAP_FSETID keeps every bit; a member keeps a non-exec sgid (2666 stays, 6666 → 2666); no setid bit kills nothing" {
    const out = economy.Modifier{ .cap_fsetid = false, .in_group = false };
    const member = economy.Modifier{ .cap_fsetid = false, .in_group = true };
    const root = economy.Modifier{ .cap_fsetid = true, .in_group = false };
    const F = S.IFREG;
    try testing.expectEqual(@as(?u32, F | 0o666), economy.fallocateStripMode(F | 0o6666, out));
    try testing.expectEqual(@as(?u32, F | 0o676), economy.fallocateStripMode(F | 0o6676, out));
    try testing.expectEqual(@as(?u32, F | 0o766), economy.fallocateStripMode(F | 0o6766, out));
    try testing.expectEqual(@as(?u32, F | 0o777), economy.fallocateStripMode(F | 0o6777, out));
    try testing.expectEqual(@as(?u32, F | 0o676), economy.fallocateStripMode(F | 0o2676, out));
    try testing.expectEqual(@as(?u32, F | 0o777), economy.fallocateStripMode(F | 0o2777, out));
    try testing.expectEqual(@as(?u32, F | 0o666), economy.fallocateStripMode(F | 0o2666, out));
    try testing.expectEqual(@as(?u32, null), economy.fallocateStripMode(F | 0o2666, member));
    try testing.expectEqual(@as(?u32, null), economy.fallocateStripMode(F | 0o666, out));
    try testing.expectEqual(@as(?u32, F | 0o2666), economy.fallocateStripMode(F | 0o6666, member));
    try testing.expectEqual(@as(?u32, F | 0o676), economy.fallocateStripMode(F | 0o6676, member));
    for ([_]u32{ 0o6666, 0o6676, 0o6766, 0o6777, 0o2676, 0o2777 }) |m| try testing.expectEqual(@as(?u32, null), economy.fallocateStripMode(F | m, root));
}

test "fallocate strips the setid bits through the dispatcher (generic/683's matrix): a no-op interior `falloc` by a caller outside the file's group (uid 1001, no live pid: the header's standing) takes 6666 → 666, 6676 → 676, 2676 → 676 with the ctime stamped; the same by uid 0 keeps every bit; by a group member 6666 → 2666; a file without setid bits is untouched (no commit)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    const payload: [3000]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &payload, 0).errno());
    const Case = struct { mode: u32, uid: u32, gid: u32, want: u32 };
    const cases = [_]Case{
        .{ .mode = 0o6666, .uid = 1001, .gid = 1001, .want = 0o666 },
        .{ .mode = 0o6676, .uid = 1001, .gid = 1001, .want = 0o676 },
        .{ .mode = 0o2676, .uid = 1001, .gid = 1001, .want = 0o676 },
        .{ .mode = 0o6666, .uid = 0, .gid = 0, .want = 0o6666 },
        .{ .mode = 0o6676, .uid = 0, .gid = 0, .want = 0o6676 },
        .{ .mode = 0o6666, .uid = 1001, .gid = 1000, .want = 0o2666 }, // the file's group (gid 1000)
    };
    for (cases) |cs| {
        var in = abi.zeroed(abi.fuse_setattr_in);
        in.valid = abi.FATTR_MODE;
        in.mode = cs.mode;
        try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
        const before = try h.getattr(f);
        try testing.expectEqual(cs.mode, before.mode & 0o7777);
        const strips0 = fuse_fallocate_setid_strips.load();
        try testing.expectEqual(@as(?linux.E, null), h.fallocateAs(f, 0, 1000, 500, cs.uid, cs.gid, 0));
        const after = try h.getattr(f);
        try testing.expectEqual(cs.want, after.mode & 0o7777);
        if (cs.want != cs.mode) {
            try testing.expectEqual(strips0 + 1, fuse_fallocate_setid_strips.load());
            try testing.expect(after.ctime > before.ctime or (after.ctime == before.ctime and after.ctimensec >= before.ctimensec));
        } else try testing.expectEqual(strips0, fuse_fallocate_setid_strips.load());
    }
    // No setid bits: nothing read past the record, nothing committed.
    var plain = abi.zeroed(abi.fuse_setattr_in);
    plain.valid = abi.FATTR_MODE;
    plain.mode = 0o644;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, plain).errno());
    const commits = h.store.commits;
    try testing.expectEqual(@as(?linux.E, null), h.fallocateAs(f, 0, 1000, 500, 1001, 1001, 0));
    try testing.expectEqual(commits, h.store.commits);
    h.release(f);
}

test "KILLPRIV_V2 mode law: suid always; sgid iff group-exec" {
    try testing.expectEqual(@as(u32, 0o755), killSuidgidMode(0o4755));
    try testing.expectEqual(@as(u32, 0o755), killSuidgidMode(0o6755));
    try testing.expectEqual(@as(u32, 0o2745), killSuidgidMode(0o6745));
    try testing.expectEqual(@as(u32, 0o644), killSuidgidMode(0o644));
}

test "the must-implement set is bound, fallocate among it (charter §6.6); the rung-4 ops default to ENOSYS" {
    try testing.expect(filesystem.Filesystem.implementsMustSet(MemFs));
    try testing.expect(@hasDecl(MemFs, "fallocate"));
    try testing.expect(!@hasDecl(MemFs, "access"));
}

// ---------------------------------------------------------------------------
// The POSIX mini-suite through `lifecycle.dispatch` over the loopback.
// ---------------------------------------------------------------------------

const lifecycle = @import("lifecycle.zig");
const move_gate = @import("move_gate.zig");
const sym_slots = @import("../../meta/sym/slots.zig");
const seam = @import("transport_seam.zig");
const watchdog = @import("watchdog.zig");
const open_table = @import("open_table.zig");
const Loopback = seam.Loopback;
const LoopDispatcher = lifecycle.Dispatcher(Loopback);

/// One mounted `KvFs(MemStore, Data)` behind a dispatcher; every call is a
/// real `dispatch` on slot 0 with a fresh unique, and the captured reply
/// comes back. `Data` is the data face: `NoData` for the mini-suite, a
/// recording double for the paths whose contract is what they tell the
/// data plane.
fn HarnessOf(comptime Data: type) type {
    return struct {
        const Self = @This();
        pub const Fs = KvFs(MemStore, Data);

        store: MemStore,
        data: Data,
        fs: Fs,
        lb: Loopback,
        reg: watchdog.Registry,
        guards: op_guard.Table,
        opens: open_table.OpenTable,
        d: LoopDispatcher,
        unique: u64 = 2,

        const slot = Loopback.slot(0);
        const window_bytes = 8192;

        fn init(self: *Self) !void {
            return self.initPosture(false);
        }

        /// `init` in the given open posture, INIT negotiated (minor 45).
        fn initPosture(self: *Self, no_open: bool) !void {
            return self.initWriteback(no_open, .close);
        }

        /// `initPosture` under a write-back posture; the timer's INIT is
        /// negotiated in either open arm.
        fn initWriteback(self: *Self, no_open: bool, writeback: open_table.Posture) !void {
            self.store = try MemStore.init(testing.allocator);
            self.data = .{};
            self.guards = try op_guard.Table.init(testing.allocator, 64);
            self.opens = try open_table.OpenTable.init(testing.allocator, 64);
            self.fs = try Fs.mount(testing.allocator, testing.io, &self.store, &self.data, .{ .dlm_stripes = 64, .op_guards = &self.guards, .opens = &self.opens });
            self.lb = try Loopback.init(testing.allocator, 1, window_bytes);
            self.reg = try watchdog.Registry.init(testing.allocator, 1);
            self.unique = 2;
            self.d = LoopDispatcher.init(&self.lb, .{ .fs = filesystem.Filesystem.of(Fs, &self.fs), .io = testing.io, .registry = &self.reg, .guards = &self.guards, .opens = &self.opens, .no_open = no_open, .writeback = writeback });
            if (no_open or writeback == .timer) try self.d.initFilesystem(abi.FUSE_HANDLE_KILLPRIV_V2, 45, false, false);
        }

        fn deinit(self: *Self) void {
            self.opens.deinit();
            self.guards.deinit();
            self.reg.deinit();
            self.lb.deinit();
            self.fs.unmount();
            self.store.deinit();
        }

        fn call(self: *Self, req: codec.Request, nodeid: u64) Loopback.Captured {
            return self.callAs(req, nodeid, 1000, 1000, 7);
        }

        /// A request under another caller's header (uid/gid/pid).
        fn callAs(self: *Self, req: codec.Request, nodeid: u64, uid: u32, gid: u32, pid: u32) Loopback.Captured {
            const u = self.unique;
            self.unique += abi.FUSE_REQ_ID_STEP;
            const before = self.lb.replyCount(slot);
            self.d.dispatch(req, .{ .unique = u, .nodeid = nodeid, .uid = uid, .gid = gid, .pid = pid }, slot, null);
            std.debug.assert(self.lb.replyCount(slot) == before + 1);
            const c = self.lb.captured(slot).?;
            std.debug.assert(c.header.unique == u);
            return c;
        }

        /// A no-reply op (FORGET/BATCH_FORGET/INTERRUPT).
        fn fire(self: *Self, req: codec.Request, nodeid: u64) void {
            const before = self.lb.replyCount(slot);
            self.d.dispatch(req, .{ .unique = self.unique, .nodeid = nodeid, .uid = 1000, .gid = 1000, .pid = 7 }, slot, null);
            self.unique += abi.FUSE_REQ_ID_STEP;
            std.debug.assert(self.lb.replyCount(slot) == before);
        }

        fn errnoOf(c: Loopback.Captured) ?linux.E {
            return c.errno();
        }

        fn entry(self: *Self, c: Loopback.Captured) !abi.fuse_entry_out {
            _ = self;
            if (c.errno()) |e| {
                std.debug.print("expected an entry, got errno {t}\n", .{e});
                return error.TestUnexpectedErrno;
            }
            return abi.decodeExact(abi.fuse_entry_out, c.outBytes()) orelse error.TestBadReply;
        }

        fn attr(self: *Self, c: Loopback.Captured) !abi.fuse_attr {
            _ = self;
            if (c.errno()) |e| {
                std.debug.print("expected attrs, got errno {t}\n", .{e});
                return error.TestUnexpectedErrno;
            }
            return (abi.decodeExact(abi.fuse_attr_out, c.outBytes()) orelse return error.TestBadReply).attr;
        }

        fn lookup(self: *Self, parent: u64, name: []const u8) Loopback.Captured {
            return self.call(.{ .lookup = .{ .name = name } }, parent);
        }

        fn mkdir(self: *Self, parent: u64, name: []const u8) !u64 {
            return (try self.entry(self.call(.{ .mkdir = .{ .name = name, .mode = 0o755, .umask = 0 } }, parent))).nodeid;
        }

        /// CREATE: the entry's ino (the handle is open until `release`).
        fn create(self: *Self, parent: u64, name: []const u8, mode: u32) !u64 {
            const c = self.call(.{ .create = .{ .name = name, .flags = 0, .mode = mode, .umask = 0, .open_flags = 0 } }, parent);
            if (c.errno()) |e| {
                std.debug.print("create: errno {t}\n", .{e});
                return error.TestUnexpectedErrno;
            }
            const e = abi.decodePrefix(abi.fuse_entry_out, c.outBytes()) orelse return error.TestBadReply;
            return e.nodeid;
        }

        fn write(self: *Self, ino: u64, offset: u64, data: []const u8, write_flags: u32) Loopback.Captured {
            return self.writeFlags(ino, offset, data, write_flags, 0);
        }

        /// A WRITE under open flags (`fuse_write_in.flags`: O_DSYNC, O_SYNC …).
        fn writeFlags(self: *Self, ino: u64, offset: u64, data: []const u8, write_flags: u32, flags: u32) Loopback.Captured {
            const in: abi.fuse_write_in = .{ .fh = 1, .offset = offset, .size = @intCast(data.len), .write_flags = write_flags, .lock_owner = 0, .flags = flags, .padding = 0 };
            return self.call(.{ .write = .{ .in = in, .data = data } }, ino);
        }

        fn read(self: *Self, ino: u64, offset: u64, size: u32) Loopback.Captured {
            const in: abi.fuse_read_in = .{ .fh = 1, .offset = offset, .size = size, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
            return self.call(.{ .read = in }, ino);
        }

        fn getattr(self: *Self, ino: u64) !abi.fuse_attr {
            return self.attr(self.call(.{ .getattr = .{ .flags = 0, .fh = null } }, ino));
        }

        fn setattr(self: *Self, ino: u64, in: abi.fuse_setattr_in) Loopback.Captured {
            return self.call(.{ .setattr = in }, ino);
        }

        fn fallocate(self: *Self, ino: u64, mode: u32, offset: u64, length: u64) ?linux.E {
            return self.call(.{ .fallocate = .{ .fh = 1, .offset = offset, .length = length, .mode = mode, .padding = 0 } }, ino).errno();
        }

        fn fallocateAs(self: *Self, ino: u64, mode: u32, offset: u64, length: u64, uid: u32, gid: u32, pid: u32) ?linux.E {
            return self.callAs(.{ .fallocate = .{ .fh = 1, .offset = offset, .length = length, .mode = mode, .padding = 0 } }, ino, uid, gid, pid).errno();
        }

        fn release(self: *Self, ino: u64) void {
            _ = self.call(.{ .release = .{ .fh = 1, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, ino);
        }

        fn forget(self: *Self, ino: u64, n: u64) void {
            self.fire(.{ .forget = .{ .nlookup = n } }, ino);
        }

        /// Every name a READDIR of `dir` yields from `offset`, joined by ','.
        fn readdirNames(self: *Self, dir: u64, offset: u64, buf: []u8) ![]const u8 {
            const in: abi.fuse_read_in = .{ .fh = 1, .offset = offset, .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
            const c = self.call(.{ .readdir = in }, dir);
            if (c.errno()) |e| {
                std.debug.print("readdir: errno {t}\n", .{e});
                return error.TestUnexpectedErrno;
            }
            var w: std.Io.Writer = .fixed(buf);
            var off: usize = 0;
            var first = true;
            while (off + abi.fuse_dirent.NAME_OFFSET <= c.body.len) {
                const d = abi.decodePrefix(abi.fuse_dirent, c.body[off..]).?;
                const name = c.body[off + abi.fuse_dirent.NAME_OFFSET ..][0..d.namelen];
                if (!first) try w.writeByte(',');
                first = false;
                try w.writeAll(name);
                off += abi.fuse_dirent.recordLen(d.namelen);
            }
            return w.buffered();
        }

        /// The cookie READDIR stamped on entry `name` (the continuation offset).
        fn readdirCookie(self: *Self, dir: u64, name: []const u8) !u64 {
            const in: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
            const c = self.call(.{ .readdir = in }, dir);
            var off: usize = 0;
            while (off + abi.fuse_dirent.NAME_OFFSET <= c.body.len) {
                const d = abi.decodePrefix(abi.fuse_dirent, c.body[off..]).?;
                const n = c.body[off + abi.fuse_dirent.NAME_OFFSET ..][0..d.namelen];
                if (std.mem.eql(u8, n, name)) return d.off;
                off += abi.fuse_dirent.recordLen(d.namelen);
            }
            return error.TestNameNotListed;
        }
    };
}

const Harness = HarnessOf(NoData);

test "a request the kernel sent is kernel-origin WITHOUT a move gate (a flat mount arms none): its conveyor tells its kernel nothing of its own change — else every name it makes is INVAL_ENTRY'd back, d_invalidate throws a mount off a fresh directory and a cwd under it answers getcwd ENOENT (repro-port: LTP linkat02, fanotify13, dirtyc0w_shmem, msgget01 on a cache-path mount); a tool's direct call stays a change the kernel must hear; a caller that tells the kernel itself (the IPC host's handoffs) commits `kernel_told`, its origin unchanged" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // Through the lifecycle's dispatch, as the kernel's requests arrive.
    _ = try h.mkdir(1, "mntpoint");
    try testing.expect(h.store.last_kernel_origin);
    // A tool's call (no lifecycle, no gate): the kernel did not ask.
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    defer tr.finish();
    var win: [64]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    _ = try h.fs.mkdir(&c, .{ .parent = 1, .name = "tool-made", .mode = 0o755, .umask = 0 });
    try testing.expect(!h.store.last_kernel_origin);
    try testing.expect(!h.store.last_kernel_told);
    // A caller that tells the kernel itself (the IPC host's handoffs): its
    // commits are `kernel_told` and keep their non-kernel origin.
    c.kernel_told = true;
    _ = try h.fs.mkdir(&c, .{ .parent = 1, .name = "ring-told", .mode = 0o755, .umask = 0 });
    try testing.expect(h.store.last_kernel_told);
    try testing.expect(!h.store.last_kernel_origin);
}

/// A data face WITH volumes whose write side holds custody: `flushCustody`
/// lands it as the plane's upload merge does — the layout republished onto
/// a fresh block in one tx (`+ref` new, `−ref` displaced), the displaced
/// block freed by the flush itself. Every `freeBindings` and every staged
/// `±ref` is recorded: what the handler tells the data plane IS the
/// contract under test. Everything else answers as `NoData`.
const SettlingData = struct {
    base: NoData = .{},
    store: ?*MemStore = null,
    /// The custody armed to land at the next flush of `ino`: block 0 moves
    /// `from` → `to`.
    merge: ?struct { ino: u64, size: u64, from: Mapping, to: Mapping } = null,
    flushes: u32 = 0,
    /// The deletes (`discardAtDelete`), the destroy's discards with what
    /// the destroy named (`discardAtDestroy`), and the marks it cleared
    /// for inos it found no corpse (`clearDeleted`).
    deletes: std.ArrayList(u64) = .empty,
    destroy_discards: std.ArrayList(struct { ino: u64, striped: bool, staged: ?staging.StagingKey }) = .empty,
    cleared: std.ArrayList(u64) = .empty,
    /// The last extension law asked of the plane (`zeroExtension`) and
    /// the custody flushes that had run before it.
    extension: ?struct { old_size: u64, new_size: u64, flushes_before: u32 } = null,
    /// The plane can land no byte: every striped `write` answers this (a
    /// full set's ENOSPC, a failing device's EIO), recorded nowhere.
    write_refuse: ?write_admit.Error = null,
    /// The write-back custody a test arms (`hasWriteCustody`) and the
    /// RELEASE-class drains that landed it (`releaseIno`).
    custody_of: ?u64 = null,
    /// The armed custody's lowest covered byte (`custodyFloor`) and the
    /// ordered law's data barriers the times drain asked for.
    custody_floor: u64 = 0,
    /// A concurrent write's custody opened right after fsync's data leg
    /// (an overlay record, a rewrite epoch) with its floor here.
    reopen_floor: ?u64 = null,
    data_barriers: u32 = 0,
    barrier_inos: usize = 0,
    in_release: ?struct { ctx: *anyopaque, call: *const fn (*anyopaque) void } = null,
    /// Runs inside the settle (`flushCustody`, `discardAtDestroy`): the
    /// times drain racing it.
    on_flush: ?struct { ctx: *anyopaque, call: *const fn (*anyopaque) void } = null,
    write_back_drains: u32 = 0,
    /// The (3.7) balance observed inside the flush: a held lock there is
    /// the deadlock the plane's own merge would meet.
    locks_held_at_flush: u32 = 0,
    locks_taken_at_flush: u32 = 0,
    freed: std.ArrayList(Mapping) = .empty,
    adds: std.ArrayList(layout.RefOp) = .empty,
    releases: std.ArrayList(layout.RefOp) = .empty,
    /// The releases held in flight (decision 0003 §AH.1), each with the
    /// store's commit count at its hold: a free must find its binding held
    /// by a hold a commit has followed since (the releasing commit).
    held: std.ArrayList(struct { m: Mapping, commits: u64 }) = .empty,
    unheld_frees: u32 = 0,
    late_holds: u32 = 0,
    unheld_drops: u32 = 0,
    /// The staging ring, when the test turns it on: the largest image
    /// staged (the ring holds whole files ≤ one block, never more); the
    /// ring FULL (no hole for the image, the pool at its cap): every stage
    /// refuses `NoSpaceLeft`.
    staging: bool = false,
    stage_refuse: bool = false,
    /// The STORE cannot cover the write cache's residents plus the image
    /// (`writeCacheAdmits` false): the staged arm answers ENOSPC, never the
    /// own-block arm.
    store_full: bool = false,
    staged_max: u64 = 0,
    staged_images: u32 = 0,
    /// A REAL RAM ring behind the staged arm (the append law's test): the
    /// segment, its pool, and the image they live over.
    ring: ?*RamRing = null,

    /// The mount-wide drains (`syncfs`) and the store's counts each found.
    syncfs_calls: u32 = 0,
    commits_at_syncfs: u64 = 0,
    fsyncs_at_syncfs: u64 = 0,
    /// The plane's size epochs over the same core (built on first use: the
    /// double is a plain default value).
    epochs: ?size_epoch.SizeEpochs = null,
    /// The own-block promotions: the largest image DMA'd (≤ one block);
    /// `own_blocks_settled` the ones published or abandoned since (each a
    /// live owner until then).
    own_block_max: u64 = 0,
    own_blocks: u32 = 0,
    own_blocks_settled: u32 = 0,
    next_block_off: u64 = 0,
    /// The striped data writes: `(offset, len, the file view's size)`.
    writes: std.ArrayList(struct { offset: u64, len: u64, view_size: u64 }) = .empty,
    /// The level-1 guard probe at the flush: `guards` + the FUSE nodeid
    /// whose guard the op under test must hold EXCLUSIVE while the custody
    /// settles; `shared_refused_at_flush` records a shared taker's verdict.
    guards: ?*op_guard.Table = null,
    guard_nodeid: u64 = 0,
    shared_refused_at_flush: ?bool = null,
    /// fallocate's block-level acts, recorded (what the handler asks IS the
    /// contract): the RAM block map `bound` per `(ino, block)`, the calls,
    /// and the refusals a test arms.
    bound: std.AutoHashMapUnmanaged(u64, Bound) = .empty,
    reservations: std.ArrayList(Fallocated) = .empty,
    punches: std.ArrayList(Punched) = .empty,
    shifts: std.ArrayList(Shifted) = .empty,
    reserve_refuse: ?write_admit.Error = null,
    shift_unsupported: bool = false,
    clone_pins: u64 = 0,
    clone_unpins: u64 = 0,
    clone_pin_refuse: bool = false,

    pub const Reserved = write_admit.WritePath.Reserved;
    pub const Shift = seams.MapSeam.Shift;
    pub const ShiftError = Error || error{Unsupported};
    pub const Bound = enum { hole, reserved, written };
    pub const Fallocated = struct { ino: u64, first: u32, last: u32, zeroing: bool };
    pub const Punched = struct { ino: u64, first: u32, last: u32 };
    pub const Shifted = struct { ino: u64, s: Shift };

    pub const RamRing = struct {
        image: []u8,
        seg: staging.Segment,
        pool: staging.Pool,

        fn init(cap: usize) !*RamRing {
            const r = try testing.allocator.create(RamRing);
            errdefer testing.allocator.destroy(r);
            r.image = try testing.allocator.alloc(u8, cap);
            errdefer testing.allocator.free(r.image);
            @memset(r.image, 0);
            r.seg = try staging.Segment.init(testing.allocator, r.image, .none);
            r.pool = staging.Pool.init(testing.allocator, .none);
            return r;
        }

        fn deinit(self: *RamRing) void {
            self.pool.deinit();
            self.seg.deinit();
            testing.allocator.free(self.image);
            testing.allocator.destroy(self);
        }
    };

    pub const OwnBlock = NoData.OwnBlock;
    pub const Space = NoData.Space;
    /// The base's guard; its release runs `in_release` once, armed: the
    /// window a size-setting commit leaves between its landing (the 4a
    /// guard dropped) and its retire of the parked claim.
    pub const LayoutGuard = struct {
        base: NoData.LayoutGuard,
        owner: *SettlingData,

        pub fn release(self: LayoutGuard, io: Io) void {
            self.base.release(io);
            const hook = self.owner.in_release orelse return;
            self.owner.in_release = null;
            hook.call(hook.ctx);
        }
    };

    fn deinit(self: *SettlingData) void {
        if (self.epochs) |*e| e.deinit();
        self.bound.deinit(testing.allocator);
        self.reservations.deinit(testing.allocator);
        self.punches.deinit(testing.allocator);
        self.shifts.deinit(testing.allocator);
        self.freed.deinit(testing.allocator);
        self.adds.deinit(testing.allocator);
        self.releases.deinit(testing.allocator);
        self.held.deinit(testing.allocator);
        self.writes.deinit(testing.allocator);
        self.deletes.deinit(testing.allocator);
        self.destroy_discards.deinit(testing.allocator);
        self.cleared.deinit(testing.allocator);
    }

    fn commitsNow(self: *const SettlingData) u64 {
        return if (self.store) |s| s.commits else 0;
    }

    fn heldIndex(self: *const SettlingData, m: Mapping) ?usize {
        for (self.held.items, 0..) |h, i| if (h.m.vol_tag == m.vol_tag and h.m.offset == m.offset) return i;
        return null;
    }

    fn holdOne(self: *SettlingData, m: Mapping) void {
        self.held.append(testing.allocator, .{ .m = m, .commits = self.commitsNow() }) catch unreachable;
    }

    fn dropOne(self: *SettlingData, m: Mapping) void {
        const i = self.heldIndex(m) orelse {
            self.unheld_drops += 1;
            return;
        };
        _ = self.held.swapRemove(i);
    }

    /// The striped layout `[0 → m]` of `ino` published through the store
    /// (the own-block shape a staged file promotes to).
    fn publishStriped(self: *SettlingData, ino: u64, size: u64, prev: ?Layout, m: Mapping) !void {
        const store = self.store.?;
        const entries = [_]layout.MapEntryWire{(layout.MapEntry{ .block = 0, .mapping = m }).encode()};
        const t = try store.begin(@src());
        {
            errdefer store.abandon(t);
            const proof: layout.DmaProof = .{ .vol_tag = m.vol_tag, .offset = m.offset, .len = layout.DEFAULT_CHUNK, .completed_ns = 1 };
            try layout.publishLayout(t, .{ .ino = ino, .name_key = store.nameKey(), .prev = prev, .layout = Layout.stripedInline(size, &entries), .proofs = &.{proof} }, self.refsSeam(), .default);
        }
        try store.commit(t);
    }

    pub fn hasVolumes(_: *const SettlingData) bool {
        return true;
    }
    pub fn stagingOn(self: *const SettlingData) bool {
        return self.staging;
    }
    pub fn isPassthrough(_: *const SettlingData) bool {
        return true;
    }
    pub fn blockSize(_: *const SettlingData) u64 {
        return layout.DEFAULT_CHUNK;
    }
    pub fn inlineMax(self: *const SettlingData) u64 {
        return self.base.inline_max;
    }
    pub fn geometry(_: *const SettlingData) layout.Geometry {
        return .default;
    }
    /// The plane's seam: the ledger record rides the tx (so the store's
    /// block-ref tree is the in-process C2/C8 oracle) and the op is noted.
    pub fn refsSeam(self: *SettlingData) layout.RefsSeam {
        return .{ .ctx = self, .stage_add = &recordAdd, .stage_release = &recordRelease };
    }
    fn refOf(op: layout.RefOp) block_refs.Reference {
        return .{ .vol_tag = op.vol_tag, .block_idx = op.block_idx, .owner_ino = op.owner_ino, .block_index = op.block_index };
    }
    fn recordAdd(ctx: *anyopaque, t: *tx.KvTx, op: layout.RefOp) Allocator.Error!void {
        const self: *SettlingData = @ptrCast(@alignCast(ctx));
        try block_refs.stageOps(t, &.{block_refs.taken(refOf(op))});
        try self.adds.append(testing.allocator, op);
    }
    fn recordRelease(ctx: *anyopaque, t: *tx.KvTx, op: layout.RefOp) Allocator.Error!void {
        const self: *SettlingData = @ptrCast(@alignCast(ctx));
        try block_refs.stageOps(t, &.{block_refs.released(refOf(op))});
        try self.releases.append(testing.allocator, op);
    }
    pub fn forgetShape(self: *SettlingData, ino: u64) void {
        self.epochsOf().forget(ino);
    }
    fn epochsOf(self: *SettlingData) *size_epoch.SizeEpochs {
        if (self.epochs == null) self.epochs = size_epoch.SizeEpochs.init(testing.allocator, 16) catch unreachable;
        return &self.epochs.?;
    }
    pub fn noteSizeSet(self: *SettlingData, ino: u64) Allocator.Error!void {
        return self.epochsOf().bump(ino);
    }
    pub fn sizeSetSince(self: *SettlingData, ino: u64, seen: u64) bool {
        return self.epochsOf().setSince(ino, seen);
    }
    pub fn canStoreHeld(_: *const SettlingData) bool {
        return false;
    }
    /// The striped data write: recorded, every byte acked, the landing
    /// stamped with the ino's size epoch as the plane's is.
    pub fn write(self: *SettlingData, _: Io, ino: u64, offset: u64, payload: write_admit.Payload, _: op_guard.Class, view: seams.FileView, _: ?write_admit.ParkHook) write_admit.Error!write_admit.Outcome {
        if (self.write_refuse) |e| return e;
        const n = payload.len();
        self.writes.append(testing.allocator, .{ .offset = offset, .len = n, .view_size = view.size }) catch return error.OutOfMemory;
        return .{ .written = n, .size_claim = offset + n, .size_epoch = self.epochsOf().current(ino), .pieces = 1 };
    }
    pub fn zeroExtension(self: *SettlingData, _: Io, _: u64, old_size: u64, new_size: u64) write_admit.Error!void {
        if (self.write_refuse) |e| return e; // the plane's zeros go through its write
        self.extension = .{ .old_size = old_size, .new_size = new_size, .flushes_before = self.flushes };
    }
    pub fn read(_: *SettlingData, _: Io, _: u64, _: u64, _: []u8, _: bool, _: bool, _: ?read_path.FileInfo) Error!usize {
        unreachable;
    }
    /// The plane's own-block DMA: one block at most (the plane's own
    /// refusal), the image length recorded.
    pub fn ownBlock(self: *SettlingData, _: Io, _: u64, image: []const u8) Error!OwnBlock {
        if (image.len > layout.DEFAULT_CHUNK) return error.FileTooBig;
        self.own_blocks += 1;
        self.own_block_max = @max(self.own_block_max, image.len);
        const off = self.next_block_off;
        self.next_block_off += layout.DEFAULT_CHUNK;
        return .{ .mapping = Mapping.wholeBlock(0x11, off, 1), .proof = .{ .vol_tag = 0x11, .offset = off, .len = layout.DEFAULT_CHUNK, .completed_ns = 1 } };
    }
    pub fn abandonOwnBlock(self: *SettlingData, _: OwnBlock) void {
        self.own_blocks_settled += 1;
    }
    pub fn ownBlockPublished(self: *SettlingData, _: OwnBlock) void {
        self.own_blocks_settled += 1;
    }
    pub fn holdReleases(self: *SettlingData, entries: []const layout.MapEntry) void {
        for (entries) |e| self.holdOne(e.mapping);
    }
    pub fn dropReleases(self: *SettlingData, entries: []const layout.MapEntry) void {
        for (entries) |e| self.dropOne(e.mapping);
    }
    /// Every free is a release's: held, by a hold its commit followed.
    pub fn freeBindings(self: *SettlingData, _: Io, maps: []const Mapping) void {
        for (maps) |m| {
            self.freed.append(testing.allocator, m) catch unreachable;
            const i = self.heldIndex(m) orelse {
                self.unheld_frees += 1;
                continue;
            };
            if (self.held.items[i].commits == self.commitsNow()) self.late_holds += 1;
        }
    }
    /// The custody lands: the plane's merge under its own (3.5)+(3.7).
    pub fn flushCustody(self: *SettlingData, io: Io, ino: u64) void {
        self.flushes += 1;
        self.settle(io, ino);
    }
    /// The delete: the ino's custody discarded, never landed.
    pub fn discardAtDelete(self: *SettlingData, ino: u64) void {
        self.deletes.append(testing.allocator, ino) catch unreachable;
        if (self.custody_of == ino) self.custody_of = null;
    }
    /// The destroy's settle: the parked custody discarded, the custody whose
    /// bytes the device holds (the armed merge: an epoch's save) landed.
    pub fn discardAtDestroy(self: *SettlingData, io: Io, ino: u64, striped: bool, staged: ?staging.StagingKey) void {
        self.destroy_discards.append(testing.allocator, .{ .ino = ino, .striped = striped, .staged = staged }) catch unreachable;
        if (self.custody_of == ino) self.custody_of = null;
        self.settle(io, ino);
    }
    pub fn clearDeleted(self: *SettlingData, ino: u64) void {
        self.cleared.append(testing.allocator, ino) catch unreachable;
    }
    fn settle(self: *SettlingData, io: Io, ino: u64) void {
        self.locks_held_at_flush = self.base.layout_lock_held;
        self.locks_taken_at_flush = self.base.layout_locks_taken;
        if (self.on_flush) |h| h.call(h.ctx);
        if (self.guards) |g| {
            if (g.tryAcquire(io, self.guard_nodeid, .shared)) |held| {
                held.release(io);
                self.shared_refused_at_flush = false;
            } else self.shared_refused_at_flush = true;
        }
        const m = self.merge orelse return;
        if (m.ino != ino) return;
        self.merge = null;
        const prev_entries = [_]layout.MapEntryWire{(layout.MapEntry{ .block = 0, .mapping = m.from }).encode()};
        self.holdOne(m.from);
        self.publishStriped(ino, m.size, Layout.stripedInline(m.size, &prev_entries), m.to) catch unreachable;
        self.freeBindings(io, &.{m.from});
        self.dropOne(m.from);
    }
    /// The write-back drain: the armed custody (`custody_of`) lands.
    pub fn releaseIno(self: *SettlingData, _: Io, ino: u64) void {
        self.write_back_drains += 1;
        if (self.custody_of == ino) self.custody_of = null;
    }
    /// The unmount's landing pass: every armed custody lands — the merge
    /// (`flushCustody`'s) and the write-back custody (`releaseIno`'s).
    pub fn flushAllCustody(self: *SettlingData, io: Io) void {
        if (self.merge) |m| self.flushCustody(io, m.ino);
        if (self.custody_of) |ino| self.releaseIno(io, ino);
    }
    /// The timer's drain: the armed custody lands whatever the cutoff.
    pub fn drainAged(self: *SettlingData, _: Io, ino: u64, _: u64) open_table.Drained {
        if (self.custody_of != ino) return .{ .landed = false, .kept_born_ns = null };
        self.write_back_drains += 1;
        self.custody_of = null;
        return .{ .landed = true, .kept_born_ns = null };
    }
    pub fn hasWriteCustody(self: *SettlingData, ino: u64) bool {
        return self.custody_of == ino;
    }
    pub fn hasWriteCustodyInSlot(self: *SettlingData, slot: u16) bool {
        const target = route_table.forestSlotOf(slot);
        if (self.custody_of) |ino| if (key.forestSlotOfIno(ino) == target) return true;
        if (self.merge) |m| if (key.forestSlotOfIno(m.ino) == target) return true;
        return false;
    }
    pub fn flushCustodyInSlot(self: *SettlingData, io: Io, slot: u16) void {
        const target = route_table.forestSlotOf(slot);
        var flushed = false;
        if (self.merge) |m| if (key.forestSlotOfIno(m.ino) == target) {
            self.flushCustody(io, m.ino);
            flushed = true;
        };
        if (self.custody_of) |ino| if (key.forestSlotOfIno(ino) == target) {
            self.releaseIno(io, ino);
            flushed = true;
        };
        if (flushed) self.barrierData(io, &.{}) catch {};
    }
    /// The armed custody covers from `custody_floor` up.
    pub fn custodyFloor(self: *SettlingData, _: Io, ino: u64) u64 {
        return if (self.custody_of == ino) self.custody_floor else std.math.maxInt(u64);
    }
    pub fn barrierData(self: *SettlingData, _: Io, claimants: []const u64) Error!void {
        self.data_barriers += 1;
        self.barrier_inos += claimants.len;
    }
    pub fn publishForeign(_: *SettlingData, _: Io, _: u64, _: Layout, _: []const layout.DmaProof, _: bool, _: u64) Error!bool {
        return error.HolderUnreachable;
    }
    /// fsync's DUR-1: the armed custody lands.
    pub fn fsync(self: *SettlingData, _: Io, ino: u64, _: ?staging.StagingKey) Error!void {
        if (self.custody_of == ino) self.custody_of = null;
        if (self.reopen_floor) |f| {
            self.custody_of = ino;
            self.custody_floor = f;
        }
    }
    /// The mount-wide drain: counted, with the store's commit and barrier
    /// counts it found (the parked stamps journaled BEFORE it, the meta
    /// barrier AFTER it) and a data-leg span marked.
    pub fn syncfs(self: *SettlingData, _: Io, prof: *fsync_mod.SyncfsProf) Error!void {
        self.syncfs_calls += 1;
        if (self.store) |st| {
            self.commits_at_syncfs = st.commits;
            self.fsyncs_at_syncfs = st.fsyncs;
        }
        prof.mark(.data_flush);
    }
    pub fn statfs(_: *SettlingData) ?Space {
        return null;
    }
    pub fn mintFileId(_: *SettlingData, _: u64) layout.FileId {
        return layout.zero_file_id;
    }
    /// The store's side of the staged admission: the double's store covers
    /// every image unless the test says the store is full — and, the
    /// plane's claim rule (`staging.StoreClaim`), an image that fits
    /// `inline_max` claims nothing of it.
    pub fn writeCacheAdmits(self: *SettlingData, _: staging.StagingKey, image_len: u64) bool {
        return !self.store_full or image_len <= self.base.inline_max;
    }
    pub fn stageImage(self: *SettlingData, k: staging.StagingKey, image: []const u8, slack: staging.Slack) Error!u64 {
        if (!self.staging) return error.NotSupported;
        if (self.stage_refuse) return error.NoSpaceLeft;
        self.staged_images += 1;
        self.staged_max = @max(self.staged_max, image.len);
        if (self.ring) |r| {
            const s = staging.stageWrite(&r.pool, &r.seg, null, k, image, 1, slack) catch |e| return switch (e) {
                error.StorageFull => error.NoSpaceLeft,
                error.OutOfMemory => error.OutOfMemory,
            };
            return s.generation;
        }
        return self.staged_images;
    }
    /// In place through the RAM ring when the test mounted one; without a
    /// ring every staged write re-stages the whole image.
    pub fn appendStaged(self: *SettlingData, k: staging.StagingKey, at: u64, data: []const u8) Error!?u64 {
        const r = self.ring orelse return null;
        const s = (staging.appendStaged(&r.pool, &r.seg, k, at, data, 1) catch return error.OutOfMemory) orelse return null;
        return s.generation;
    }
    /// The fast path's view, off the store's records (the plane's read
    /// view stands in for both lookups there); the cached face is the same
    /// read (the double has no cache to warm).
    pub const StagedPoint = NoData.StagedPoint;
    pub const CachedReadHead = NoData.CachedReadHead;
    pub fn stagedPointCached(self: *SettlingData, ino: u64) ?StagedPoint {
        return self.stagedPoint(ino) catch null;
    }
    pub fn cachedReadHead(_: *SettlingData, _: u64) ?CachedReadHead {
        return null;
    }
    pub fn cachedLayoutKind(_: *SettlingData, _: u64) ?layout.Kind {
        return null;
    }
    pub fn conflictEpoch(_: *SettlingData, _: u64) u64 {
        return 0;
    }
    pub fn bumpWriteEpoch(_: *SettlingData, _: u64) void {}
    pub fn foreignWriteEpoch(_: *SettlingData, _: u64) u64 {
        return 0;
    }
    pub fn stagedPoint(self: *SettlingData, ino: u64) Error!?NoData.StagedPoint {
        if (!self.staging or self.ring == null) return null;
        const store = self.store orelse return null;
        const xk = key.xattrKey(ino, key.xattrNameHash56(LAYOUT_XATTR, store.nameKey()), 0);
        const bytes = (store.lookup(testing.allocator, key.TREE_XATTRS, &xk) catch return error.InputOutput) orelse return null;
        defer testing.allocator.free(bytes);
        const xv = record.XattrValue.decode(bytes) catch return error.InputOutput;
        const l = Layout.decode(xv.value, .default) catch return error.InputOutput;
        if (l.kind != .staged) return null;
        const iv = (store.lookup(testing.allocator, key.TREE_INODES, &key.inodeKey(ino)) catch return error.InputOutput) orelse return null;
        defer testing.allocator.free(iv);
        const v = InodeValue.decode(iv) catch return error.InputOutput;
        return .{ .size = v.size, .file_id = l.file_id };
    }
    pub fn overwriteStaged(self: *SettlingData, io: Io, k: staging.StagingKey, at: u64, data: []const u8) Error!?u64 {
        const r = self.ring orelse return null;
        const s = (try staging.overwriteStaged(&r.pool, &r.seg, io, k, at, data, 1)) orelse return null;
        return s.generation;
    }
    pub fn releaseStaged(self: *SettlingData, k: staging.StagingKey, generation: ?u64) void {
        const r = self.ring orelse return;
        if (generation) |g| {
            _ = staging.releaseStaged(&r.pool, &r.seg, null, k, g);
        } else if (r.seg.remove(k, null)) _ = r.pool.credit(k.file_id, null);
    }
    pub fn stagedLease(self: *SettlingData, k: staging.StagingKey) ?staging.Segment.Lease {
        const r = self.ring orelse return null;
        return r.seg.get(k);
    }
    /// The settling double binds every block on one volume, ordinal 0.
    pub fn volumeOrdinal(_: *SettlingData, _: u64) ?u16 {
        return 0;
    }
    /// The settling double publishes inline maps alone.
    pub fn walkKvmap(_: *SettlingData, _: u64, _: Layout.KvmapHead, _: u32, ctx: anytype, comptime _: fn (@TypeOf(ctx), kvmap.Rec, u64) bool) Error!void {
        return error.InputOutput;
    }
    pub fn readMappingImage(_: *SettlingData, _: Mapping, _: []u8) Error![]const u8 {
        return error.NotSupported;
    }
    pub fn lockLayout(self: *SettlingData, io: Io, ino: u64) LayoutGuard {
        return .{ .base = self.base.lockLayout(io, ino), .owner = self };
    }
    pub fn stageKvmapShrink(_: *SettlingData, _: *tx.KvTx, _: u64, _: Layout, _: u8, _: u64) Error!u32 {
        unreachable;
    }
    pub fn stageKvmapCorpse(_: *SettlingData, _: *tx.KvTx, _: u64, _: Layout, _: u8) Error!void {
        unreachable;
    }
    pub fn drainKvmapSweep(_: *SettlingData, _: u64, _: u64) void {}

    // ---- fallocate's block-level acts (recorded) ----
    fn boundKey(ino: u64, block: u32) u64 {
        return ino << 32 | block;
    }
    pub fn setBound(self: *SettlingData, ino: u64, block: u32, b: Bound) void {
        self.bound.put(testing.allocator, boundKey(ino, block), b) catch unreachable;
    }
    pub fn reserveBlocks(self: *SettlingData, _: Io, ino: u64, first: u32, last: u32, zeroing: bool) write_admit.Error!Reserved {
        if (self.reserve_refuse) |e| return e;
        self.reservations.append(testing.allocator, .{ .ino = ino, .first = first, .last = last, .zeroing = zeroing }) catch return error.OutOfMemory;
        var out: Reserved = .{};
        var b = first;
        while (b <= last) : (b += 1) {
            switch (self.boundAt(ino, b)) {
                .hole => {
                    self.setBound(ino, b, .reserved);
                    out.reserved += 1;
                },
                .written => if (zeroing) {
                    self.setBound(ino, b, .reserved);
                    out.zeroed += 1;
                },
                .reserved => {},
            }
        }
        return out;
    }
    pub fn punchBlocks(self: *SettlingData, _: Io, ino: u64, first: u32, last: u32) Error!u64 {
        self.punches.append(testing.allocator, .{ .ino = ino, .first = first, .last = last }) catch return error.OutOfMemory;
        var freed: u64 = 0;
        var b = first;
        while (b <= last) : (b += 1) {
            if (self.boundAt(ino, b) == .hole) continue;
            self.setBound(ino, b, .hole);
            freed += 1;
        }
        return freed;
    }
    pub fn shiftBlocks(self: *SettlingData, _: Io, ino: u64, s: Shift) ShiftError!u64 {
        if (self.shift_unsupported) return error.Unsupported;
        self.shifts.append(testing.allocator, .{ .ino = ino, .s = s }) catch return error.OutOfMemory;
        return 0;
    }
    pub fn boundAt(self: *SettlingData, ino: u64, block: u32) Bound {
        return self.bound.get(boundKey(ino, block)) orelse .hole;
    }
    /// A PUNCH/ZERO edge's zeros: the double's striped write records it.
    pub fn zeroRange(self: *SettlingData, _: Io, _: u64, offset: u64, len: u64, size: u64) write_admit.Error!void {
        if (self.write_refuse) |e| return e;
        self.writes.append(testing.allocator, .{ .offset = offset, .len = len, .view_size = size }) catch return error.OutOfMemory;
    }
    pub fn inlineMapCap(_: *const SettlingData) u32 {
        return 64;
    }
    pub fn kvmapChunk(_: *const SettlingData) u32 {
        return kvmap.CROSSING_CHUNK;
    }
    pub fn stampBlockMapTree(_: *SettlingData) Error!void {}
    pub fn sealOpenPackForClone(_: *SettlingData, _: Mapping) void {}
    pub fn pinForClone(self: *SettlingData, _: Mapping) bool {
        if (self.clone_pin_refuse) return false;
        self.clone_pins += 1;
        return true;
    }
    pub fn unpinForClone(self: *SettlingData, _: Mapping) void {
        self.clone_unpins += 1;
    }
    pub fn invalidateMapCache(_: *SettlingData, _: u64) void {}
};

test "the corpse destroy settles the write-side custody BEFORE it reads the layout it frees, under (3.7): the flush's merge moved the file onto a fresh block — the plan frees the fresh block once and the displaced one never again (repro-port: fstests generic/013, fsstress write+truncate+unlink — fsck C2/C8 `durable 1 vs derived 0`, block_untracked_free_refusals)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    const lf = try H.Fs.localOf(f);
    const size: u64 = 1 << 20;
    const from = Mapping.wholeBlock(0x11, 0, 1);
    const to = Mapping.wholeBlock(0x11, layout.DEFAULT_CHUNK, 2);
    // The own-block shape: striped over `from`; the write side holds
    // custody of block 0 whose bytes the device already holds (an epoch's
    // save) that lands as `to` when the destroy settles it.
    try h.data.publishStriped(lf, size, null, from);
    h.data.merge = .{ .ino = lf, .size = size, .from = from, .to = to };
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    h.release(f);
    h.forget(f, 1);
    try testing.expectEqual(@as(usize, 1), h.fs.reclaim.items.len);
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    try h.fs.reclaimDrain(&c);
    tr.finish();
    // Frees: `from` once (the flush's merge), `to` once (the destroy).
    try testing.expectEqual(@as(usize, 2), h.data.freed.items.len);
    try testing.expect(h.data.freed.items[0].eql(from));
    try testing.expect(h.data.freed.items[1].eql(to));
    // The durable ledger: `+from` (the publish), `+to −from` (the merge)
    // through the seam; the destroy rider's `−to` rides the handler's own
    // tx — the block-ref tree ends EMPTY (the fsck C2/C8 oracle in-process:
    // a `+to` left behind is "durable 1 vs derived 0").
    try testing.expectEqual(@as(usize, 2), h.data.adds.items.len);
    try testing.expectEqual(@as(usize, 1), h.data.releases.items.len);
    try testing.expectEqual(from.blockIdx(layout.DEFAULT_CHUNK), h.data.releases.items[0].block_idx);
    try testing.expectEqual(@as(usize, 0), h.store.countKind(key.TREE_BLOCK_REFS));
    try testing.expectEqual(@as(usize, 0), h.store.countKind(key.TREE_XATTRS));
    // The custody settled exactly once, through the destroy's discard
    // (never the truncate's landing), with no (3.7) held (the plane's
    // merge takes it) and before the destroy's own acquisition.
    try testing.expectEqual(@as(usize, 1), h.data.destroy_discards.items.len);
    try testing.expectEqual(@as(u32, 0), h.data.flushes);
    try testing.expectEqual(@as(u32, 0), h.data.locks_held_at_flush);
    try testing.expectEqual(@as(u32, 0), h.data.locks_taken_at_flush);
    try testing.expectEqual(@as(u32, 1), h.data.base.layout_locks_taken);
    try testing.expectEqual(@as(u32, 0), h.data.base.layout_lock_held);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f).errno().?);
}

test "a mkdir on a set that cannot spread (one member, D = 0, one healthy member) reads NO parent record for its depth and asks the mint for a directory at the saturated depth; the child still records its depth off the guarded parent read — /a 1, /a/b 2, /a/b/c 3 — and a legacy parent's child records 255 (decision 0003 §BZ)" {
    const H = HarnessOf(NoData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const reads0 = fuse_dir_depth_reads.load();
    const hits0 = fuse_dir_depth_memo_hits.load();
    const a = try h.mkdir(1, "a");
    const b = try h.mkdir(a, "b");
    const c = try h.mkdir(b, "c");
    _ = try h.create(c, "f", 0o644);
    try testing.expectEqual(reads0, fuse_dir_depth_reads.load());
    try testing.expectEqual(hits0, fuse_dir_depth_memo_hits.load());
    try testing.expectEqual(@as(u8, 1), (try h.fs.readInodeStored(try H.Fs.localOf(a))).?.dirDepth());
    try testing.expectEqual(@as(u8, 2), (try h.fs.readInodeStored(try H.Fs.localOf(b))).?.dirDepth());
    try testing.expectEqual(@as(u8, 3), (try h.fs.readInodeStored(try H.Fs.localOf(c))).?.dirDepth());
    try testing.expectEqual(@as(u8, 3), h.fs.memoDepth(c).?);
    // A directory made before the field (no byte): its child saturates.
    {
        const l = try H.Fs.localOf(b);
        var v = (try h.fs.readInodeStored(l)).?;
        v.flags2 = 0;
        const t = try h.store.begin(@src());
        try t.stagePut(key.TREE_INODES, &key.inodeKey(l), &v.encode());
        try h.store.commit(t);
    }
    const legacy_child = try h.mkdir(b, "d");
    try testing.expectEqual(dir_place.SATURATED, (try h.fs.readInodeStored(try H.Fs.localOf(legacy_child))).?.dirDepth());
    try testing.expectEqual(reads0, fuse_dir_depth_reads.load());
    // rmdir drops the memo with the parent's.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rmdir = .{ .name = "d" } }, b).errno());
    try testing.expectEqual(@as(?u8, null), h.fs.memoDepth(legacy_child));
}

test "the `..` memo and the depth memo through a churn of fresh directories (decision 0003 §CU): 12 rounds of 20,000 remembered then forgotten — after every round's removals a miss reads ≤ 2 slots on the mean, at every peak ≤ 8.5 (the load bound), neither table grows past the peak's 32,768 slots, every lookup answers exactly, and the `.stats` gauges read the scan's level" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const n: u64 = 20_000;
    const c0 = h.fs.memoCensus();
    // Inos are never reused: every round's directories are fresh keys.
    var next: u64 = 1 << 20;
    for (0..12) |_| {
        const base = next;
        while (next < base + n) : (next += 1) {
            h.fs.rememberParent(next, next - 1);
            h.fs.rememberDepth(next, @truncate(next));
        }
        const peak = h.fs.memoCensus();
        h.fs.publishMemoGauges();
        try testing.expectEqual(peak.parents.entries, fuse_parent_memo_entries.load());
        try testing.expectEqual(peak.parents.slots, fuse_parent_memo_slots.load());
        try testing.expectEqual(peak.parents.displacement, fuse_parent_memo_displacement.load());
        try testing.expectEqual(peak.depths.entries, fuse_dir_depth_memo_entries.load());
        try testing.expectEqual(peak.depths.slots, fuse_dir_depth_memo_slots.load());
        try testing.expectEqual(peak.depths.displacement, fuse_dir_depth_memo_displacement.load());
        for ([_]u64_map.Census{ peak.parents, peak.depths }, [_]u64_map.Census{ c0.parents, c0.depths }) |c, z| {
            try testing.expectEqual(z.entries + n, c.entries);
            try testing.expect(c.slots <= 32_768);
            try testing.expect(c.miss_probes * 2 <= c.slots * 17);
        }
        var k = base;
        while (k < next) : (k += 97) {
            try testing.expectEqual(@as(?u64, k - 1), h.fs.parentOf(k));
            try testing.expectEqual(@as(?u8, @truncate(k)), h.fs.memoDepth(k));
        }
        k = base;
        while (k < next) : (k += 1) h.fs.forgetParent(k);
        const after = h.fs.memoCensus();
        for ([_]u64_map.Census{ after.parents, after.depths }, [_]u64_map.Census{ c0.parents, c0.depths }) |c, z| {
            try testing.expectEqual(z.entries, c.entries);
            try testing.expect(c.slots <= 32_768);
            try testing.expect(c.miss_probes <= 2 * c.slots);
        }
        k = base;
        while (k < next) : (k += 97) {
            try testing.expectEqual(@as(?u64, null), h.fs.parentOf(k));
            try testing.expectEqual(@as(?u8, null), h.fs.memoDepth(k));
        }
    }
}

test "a FORGET whose corpse judgement would park the drain worker (the inode read refused try-only: a demand page, a load a fiber of its own lane leads) defers the judgement to the gather: the cadence re-judges nlink there, destroys the corpse and leaves the live inode" {
    const H = HarnessOf(NoData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    const g = try h.create(1, "g", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    h.release(f);
    h.release(g);
    const deferred0 = fuse_forget_judgements_deferred.load();
    const destroyed0 = fuse_reclaim_destroys.load();
    // The corpse's read refused: gathered unjudged, counted.
    h.store.try_only_refusals = 1;
    h.forget(f, 1);
    try testing.expectEqual(@as(u32, 0), h.store.try_only_refusals);
    try testing.expectEqual(deferred0 + 1, fuse_forget_judgements_deferred.load());
    try testing.expectEqual(@as(usize, 1), h.fs.reclaim.items.len);
    // A LIVE inode's refused read is gathered the same way (the cadence
    // is the judge), never destroyed.
    h.store.try_only_refusals = 1;
    h.forget(g, 1);
    try testing.expectEqual(deferred0 + 2, fuse_forget_judgements_deferred.load());
    try testing.expectEqual(@as(usize, 2), h.fs.reclaim.items.len);
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    defer tr.finish();
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    try h.fs.reclaimDrain(&c);
    try testing.expectEqual(destroyed0 + 1, fuse_reclaim_destroys.load());
    // The destroy names only a corpse: it commits leafwise (§BW), with
    // nothing of its kernel to invalidate.
    try testing.expect(h.store.last_leafwise and h.store.last_kernel_origin);
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, g).errno());
    // Judged on the spot when the read serves: a corpse gathers, a live
    // inode does not. A name's change (the unlink) is never leafwise.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "g" } }, 1).errno());
    try testing.expect(!h.store.last_leafwise);
    h.forget(g, 1);
    try testing.expectEqual(deferred0 + 2, fuse_forget_judgements_deferred.load());
    try testing.expectEqual(@as(usize, 1), h.fs.reclaim.items.len);
}

test "a FORGET whose corpse judgement read FAILED (not WouldBlock: the set face answered a try-only miss as Corrupt → InputOutput until the mdtest row's lost inode) is deferred like a refusal — never judged live: this is the inode's LAST forget, so the corpse joins the gather and the cadence destroys it" {
    const H = HarnessOf(NoData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    h.release(f);
    const deferred0 = fuse_forget_judgements_deferred.load();
    const destroyed0 = fuse_reclaim_destroys.load();
    h.store.try_only_refusals = 1;
    h.store.try_only_refusal = error.Io;
    h.forget(f, 1);
    try testing.expectEqual(@as(u32, 0), h.store.try_only_refusals);
    try testing.expectEqual(deferred0 + 1, fuse_forget_judgements_deferred.load());
    try testing.expectEqual(@as(usize, 1), h.fs.reclaim.items.len);
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    defer tr.finish();
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    try h.fs.reclaimDrain(&c);
    try testing.expectEqual(destroyed0 + 1, fuse_reclaim_destroys.load());
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f).errno().?);
}

test "a release is a live owner of its block from before its releasing commit until its free (decision 0003 §AH.1; the online fsck's `[C2] leaked` window — between the two the allocator tracks a block no record names): every binding the handler frees after a commit — the corpse destroy's, a truncate's, an O_TRUNC open's — is held in flight by a hold its commit followed and dropped after the free; the own block a promotion mints stays a live owner until its publish lands; nothing stays held" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const bs = layout.DEFAULT_CHUNK;
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    // (a) The corpse destroy, after the custody settles onto a fresh block.
    const f = try h.create(1, "f", 0o644);
    const lf = try H.Fs.localOf(f);
    const from = Mapping.wholeBlock(0x11, 0, 1);
    const to = Mapping.wholeBlock(0x11, bs, 2);
    try h.data.publishStriped(lf, bs, null, from);
    h.data.merge = .{ .ino = lf, .size = bs, .from = from, .to = to };
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    h.release(f);
    h.forget(f, 1);
    try h.fs.reclaimDrain(&c);
    // (b) A truncate to zero of a striped file (its inode sized first).
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    const g = try h.create(1, "g", 0o644);
    const mg = Mapping.wholeBlock(0x11, 2 * bs, 3);
    try h.data.publishStriped(try H.Fs.localOf(g), bs, null, mg);
    sa.size = bs;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(g, sa).errno());
    sa.size = 0;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(g, sa).errno());
    h.release(g);
    // (c) An O_TRUNC open of a striped file.
    const k = try h.create(1, "k", 0o644);
    const mk = Mapping.wholeBlock(0x11, 3 * bs, 4);
    try h.data.publishStriped(try H.Fs.localOf(k), bs, null, mk);
    sa.size = bs;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(k, sa).errno());
    h.release(k);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .open = .{ .flags = O_TRUNC, .open_flags = 0 } }, k).errno());
    h.release(k);
    // (d) A promotion to an own block (an empty file grown past the block,
    // then written past the inline bound through the striped arm).
    const p = try h.create(1, "p", 0o644);
    sa.size = 2 * bs;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(p, sa).errno());
    const two_pages: [8192]u8 = @splat('P');
    try testing.expectEqual(@as(?linux.E, null), h.write(p, 0, &two_pages, 0).errno());
    h.release(p);
    tr.finish();
    // Every free: `from` (the custody's merge), `to` (the destroy), `mg`
    // (the truncate), `mk` (the O_TRUNC) — each held across its commit.
    try testing.expectEqual(@as(usize, 4), h.data.freed.items.len);
    try testing.expectEqual(@as(u32, 0), h.data.unheld_frees);
    try testing.expectEqual(@as(u32, 0), h.data.late_holds);
    try testing.expectEqual(@as(u32, 0), h.data.unheld_drops);
    try testing.expectEqual(@as(usize, 0), h.data.held.items.len);
    try testing.expectEqual(@as(u32, 1), h.data.own_blocks);
    try testing.expectEqual(h.data.own_blocks, h.data.own_blocks_settled);
}

test "a file grown past one block by truncate is written through the striped arm: the promotion DMAs at most one block of the resident image (the tail is the sparse zero run the size names) and the staged arm never rings an image above one block (repro-port: fstests generic/030 — `truncate 5017k` then `pwrite 0 5017k` answered EFBIG; fsstress left unpromotable ring images behind)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const bs = layout.DEFAULT_CHUNK;
    const grown: u64 = 5017 * 1024;
    // (a) An empty (inline, no record) file grown past the block.
    const f = try h.create(1, "f", 0o644);
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = grown;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(grown, (try h.getattr(f)).size);
    const two_pages: [8192]u8 = @splat('X');
    const w = h.write(f, 0, &two_pages, 0);
    try testing.expectEqual(@as(?linux.E, null), w.errno());
    try testing.expectEqual(@as(u32, 1), h.data.own_blocks);
    try testing.expectEqual(bs, h.data.own_block_max);
    try testing.expectEqual(@as(usize, 1), h.data.writes.items.len);
    try testing.expectEqual(grown, h.data.writes.items[0].view_size);
    try testing.expectEqual(grown, (try h.getattr(f)).size);
    const rec = (try h.fs.readLayout(try H.Fs.localOf(f))).?;
    defer h.fs.freeLayout(rec);
    try testing.expectEqual(layout.Kind.striped, rec.layout.kind);
    try testing.expectEqual(grown, rec.layout.size);
    h.release(f);
    // (b) A staged file (the ring on) grown past the block: the next write
    // leaves the ring for the striped arm instead of ringing 5 MiB.
    h.data.staging = true;
    const g = try h.create(1, "g", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(g, 0, &two_pages, 0).errno());
    try testing.expectEqual(@as(u32, 1), h.data.staged_images);
    try testing.expectEqual(@as(?linux.E, null), h.setattr(g, in).errno());
    try testing.expectEqual(@as(?linux.E, null), h.write(g, 4096, "tail", 0).errno());
    try testing.expectEqual(@as(u32, 1), h.data.staged_images);
    try testing.expect(h.data.staged_max <= bs);
    try testing.expectEqual(@as(u32, 2), h.data.own_blocks);
    try testing.expectEqual(bs, h.data.own_block_max);
    try testing.expectEqual(grown, (try h.getattr(g)).size);
    h.release(g);
}

test "decision 0003 §AL.5 — THE ORDERED LAW: an extending striped write's size claim parks fold-visible and the times drain journals it only up to its custody floor behind a data barrier, so at every kill point (before the drain, mid-drain, landed but undrained, drained) the durable size covers durable bytes alone; a later write's gap starts at the earlier claim (the extension law's mark, §AL.1), never inside that write's range; fsync forces both" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const f = try h.create(1, "f", 0o644);
    const l = try H.Fs.localOf(f);
    const big: [8192]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, big.len), (try h.fs.readInodeStored(l)).?.size);
    // A: 100 B at the EOF, its bytes in custody from the EOF up.
    h.data.custody_of = l;
    h.data.custody_floor = big.len;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, big.len, big[0..100], 0).errno());
    try testing.expectEqual(@as(u64, 8292), (try h.getattr(f)).size);
    // B past A with a gap: its base — the gap's start — is A's claim.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 20_000, big[0..10], 0).errno());
    try testing.expectEqual(@as(u64, 8292), h.data.writes.items[h.data.writes.items.len - 1].view_size);
    try testing.expectEqual(@as(u64, 20_010), (try h.getattr(f)).size);
    // Killed before the drain: the durable size is the old EOF.
    try testing.expectEqual(@as(u64, big.len), (try h.fs.readInodeStored(l)).?.size);
    // A drain while custody holds every byte past the EOF: nothing advances.
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, big.len), (try h.fs.readInodeStored(l)).?.size);
    // Mid-drain: A's bytes landed, B's gap and bytes still in custody.
    h.data.custody_floor = 8292;
    const barriers0 = h.data.data_barriers;
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, 8292), (try h.fs.readInodeStored(l)).?.size);
    try testing.expectEqual(barriers0 + 1, h.data.data_barriers);
    try testing.expectEqual(@as(u64, 20_010), (try h.getattr(f)).size);
    // Landed, not yet drained: still A's end; drained: the whole claim.
    h.data.custody_of = null;
    try testing.expectEqual(@as(u64, 8292), (try h.fs.readInodeStored(l)).?.size);
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, 20_010), (try h.fs.readInodeStored(l)).?.size);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.claimOf(l));
    // fsync forces both: the custody lands, then the claim journals.
    h.data.custody_of = l;
    h.data.custody_floor = 20_010;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 20_010, big[0..50], 0).errno());
    try testing.expectEqual(@as(u64, 20_010), (try h.fs.readInodeStored(l)).?.size);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .fsync = .{ .fh = 1, .datasync = false } }, f).errno());
    try testing.expectEqual(@as(u64, 20_060), (try h.fs.readInodeStored(l)).?.size);
    h.release(f);
}

test "decision 0003 §AL.5 — a truncate supersedes the parked size claim it folded: a times drain in the window between the truncate's landing (its 4a guard dropped at the commit's terminal outcome) and its retire must not journal the claim over the new size (the LD_PRELOAD battery's `truncate -s 3M` read back 64 MiB on the VM)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    const l = try H.Fs.localOf(f);
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const big: [8192]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    _ = try h.fs.drainPendingTimes(&ctx);
    // An extending write parks its claim; then the shrink.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, big.len, &big, 0).errno());
    try testing.expectEqual(@as(u64, 2 * big.len), h.fs.pending.claimOf(l));
    const Window = struct {
        fs: *H.Fs,
        ctx: *filesystem.Ctx,
        fn drain(p: *anyopaque) void {
            const w: *@This() = @ptrCast(@alignCast(p));
            _ = w.fs.drainPendingTimes(w.ctx) catch |e| std.debug.panic("drain in the window: {t}", .{e});
        }
    };
    var window: Window = .{ .fs = &h.fs, .ctx = &ctx };
    h.data.in_release = .{ .ctx = &window, .call = &Window.drain };
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = 100;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expect(h.data.in_release == null);
    try testing.expectEqual(@as(u64, 100), (try h.fs.readInodeStored(l)).?.size);
    try testing.expectEqual(@as(u64, 100), (try h.getattr(f)).size);
    h.release(f);
}

test "decision 0003 §AL.5 — an fsynced extension is durable at its full size: a write that opens custody under the claim right after fsync's data leg (an overlay record, a rewrite epoch: the floor drops below the claim) never clips the claim the fsync found" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const f = try h.create(1, "f", 0o644);
    const l = try H.Fs.localOf(f);
    const big: [8192]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    _ = try h.fs.drainPendingTimes(&ctx);
    h.data.custody_of = l;
    h.data.custody_floor = big.len;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, big.len, big[0..100], 0).errno());
    h.data.reopen_floor = 4096;
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .fsync = .{ .fh = 1, .datasync = false } }, f).errno());
    try testing.expectEqual(@as(u64, 8292), (try h.fs.readInodeStored(l)).?.size);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.claimOf(l));
    // The cadence's drain keeps the floor's law: the reopened custody pins
    // a later claim below it.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 8292, big[0..8], 0).errno());
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, 8292), (try h.fs.readInodeStored(l)).?.size);
    h.data.reopen_floor = null;
    h.data.custody_of = null;
    h.release(f);
}

test "decision 0003 §AL.5 with §AF/§AJ — a size claim rides each posture's landing: the close posture's drained FLUSH lands the custody then journals the claim (and its try-only probe declines while a claim is parked, its custody landed or not); the write-back timer's pass that lands a claimant's custody wakes the times drain once, at the pass's end" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const f = try h.create(1, "f", 0o644);
    const l = try H.Fs.localOf(f);
    const big: [8192]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    _ = try h.fs.drainPendingTimes(&ctx);
    // The close posture: an extension in custody, its claim parked.
    h.data.custody_of = l;
    h.data.custody_floor = big.len;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, big.len, big[0..100], 0).errno());
    const close: filesystem.FlushArgs = .{ .ino = f, .fh = 1, .lock_owner = 0, .drain = true };
    try testing.expectError(error.WouldBlock, h.fs.probe_flush(&ctx, close));
    // Its custody landed on its own: the claim alone still declines the probe.
    h.data.custody_of = null;
    try testing.expectError(error.WouldBlock, h.fs.probe_flush(&ctx, close));
    h.data.custody_of = l;
    const barriers0 = h.data.data_barriers;
    try h.fs.flush(&ctx, close);
    try testing.expect(!h.data.hasWriteCustody(l));
    try testing.expectEqual(barriers0 + 1, h.data.data_barriers);
    try testing.expectEqual(@as(u64, 8292), (try h.fs.readInodeStored(l)).?.size);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.claimOf(l));
    try h.fs.probe_flush(&ctx, close);
    // The timer: a pass that lands nothing under a claim wakes nothing.
    h.data.custody_of = l;
    h.data.custody_floor = 8292;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 8292, big[0..8], 0).errno());
    var wake = h.fs.times_drain_wake.notified();
    try testing.expect(!wake.enable(testing.io));
    wake.cancel(testing.io);
    _ = h.fs.drainAged(f + 1, std.math.maxInt(u64));
    h.fs.afterTimerPass();
    wake = h.fs.times_drain_wake.notified();
    try testing.expect(!wake.enable(testing.io));
    wake.cancel(testing.io);
    // The pass lands the claimant's custody: ONE wake at its end, and the
    // drain it wakes journals the claim whole.
    try testing.expect(h.fs.drainAged(f, std.math.maxInt(u64)).landed);
    try testing.expectEqual(@as(u64, 8292), (try h.fs.readInodeStored(l)).?.size);
    h.fs.afterTimerPass();
    h.fs.afterTimerPass();
    wake = h.fs.times_drain_wake.notified();
    try testing.expect(wake.enable(testing.io));
    wake.waitUncancelable(testing.io);
    wake = h.fs.times_drain_wake.notified();
    try testing.expect(!wake.enable(testing.io));
    wake.cancel(testing.io);
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, 8300), (try h.fs.readInodeStored(l)).?.size);
    h.release(f);
}

test "the dismount sweep lands EVERY write custody, not the size claimants' alone (charter §8 `umount`; fstests generic/029 under the write-back timer: an overwrite INSIDE a file parks custody and no size claim, and an orderly unmount within T_wb left its bytes in RAM): `destroy` lands the size-neutral writer's custody as it lands a claimant's, and the claimant's claim journals behind it" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.initWriteback(false, .timer);
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const f = try h.create(1, "f", 0o644);
    const l = try H.Fs.localOf(f);
    const big: [8192]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    _ = try h.fs.drainPendingTimes(&ctx);
    // The overwrite inside the file: custody parked, no claim (§L.6).
    h.data.custody_of = l;
    h.data.custody_floor = 0;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 100, big[0..100], 0).errno());
    try testing.expectEqual(@as(u64, 0), h.fs.pending.claimOf(l));
    try testing.expect(h.data.hasWriteCustody(l));
    h.release(f);
    // The claimant beside it: an extension whose claim is parked.
    const g = try h.create(1, "g", 0o644);
    const lg = try H.Fs.localOf(g);
    try testing.expectEqual(@as(?linux.E, null), h.write(g, 0, &big, 0).errno());
    try testing.expectEqual(@as(u64, 8192), h.fs.pending.claimOf(lg));
    h.release(g);
    const drains0 = h.data.write_back_drains;
    h.fs.destroy(&ctx, .{});
    try testing.expect(!h.data.hasWriteCustody(l));
    try testing.expect(h.data.write_back_drains > drains0);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.claimOf(lg));
    try testing.expectEqual(@as(u64, 8192), (try h.fs.readInodeStored(lg)).?.size);
}

test "decision 0003 §AL — a striped truncate-up asks the plane for the extension law's zeros over [old size, new size) BEFORE its custody lands and its size commits (a kill leaves the old size or the zeros, never what the EOF block held past EOF); an inline grow and a shrink ask nothing" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = 100;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expect(h.data.extension == null);
    // A write past the inline cap promotes the file to striped; then the grow.
    const big: [8192]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    in.size = 3 * big.len + 5;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    const x = h.data.extension.?;
    try testing.expectEqual(@as(u64, big.len), x.old_size);
    try testing.expectEqual(in.size, x.new_size);
    try testing.expectEqual(x.flushes_before + 1, h.data.flushes);
    try testing.expectEqual(in.size, (try h.getattr(f)).size);
    h.data.extension = null;
    in.size = 10;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expect(h.data.extension == null);
    h.release(f);
}

test "a striped shrink asks the plane for NO write of its own: the kept block's bytes past the new EOF are owed by the extension law (decision 0003 §AL.1 — every grow of a mapped EOF block lands [EOF, min(new end, block end)) as the write path's zeros first), so a plane that can land no byte (a full set's ENOSPC, a failing device's EIO) refuses nothing and logs nothing — the truncate succeeds, the size moves, the next grow asks for the zeros over the whole kept tail (generic/475 under dm-error: 1,549 `tail zero-complete failed (NoSpaceLeft)` error lines for a zero write the grow repeats anyway)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    // Two blocks and a bit, striped; then the plane can land nothing.
    const bs = layout.DEFAULT_CHUNK;
    const big: []u8 = try testing.allocator.alloc(u8, 2 * bs + 5);
    defer testing.allocator.free(big);
    @memset(big, 'X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, big, 0).errno());
    const writes0 = h.data.writes.items.len;
    const clips0 = fuse_truncate_striped_clips.load();
    h.data.write_refuse = error.NoSpaceLeft;
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = bs + 10; // a kept partial block: [bs + 10, 2 bs) is the tail
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(in.size, (try h.getattr(f)).size);
    try testing.expectEqual(clips0 + 1, fuse_truncate_striped_clips.load());
    try testing.expectEqual(writes0, h.data.writes.items.len); // nothing asked of the plane
    try testing.expect(h.data.extension == null);
    // The grow pays the tail (and refuses when the plane cannot — the size
    // then stays): the zeros asked are exactly [old size, new size).
    in.size = bs + 5000;
    try testing.expectEqual(@as(?linux.E, linux.E.NOSPC), h.setattr(f, in).errno());
    try testing.expectEqual(@as(u64, bs + 10), (try h.getattr(f)).size);
    h.data.write_refuse = null;
    h.data.extension = null;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    const x = h.data.extension.?;
    try testing.expectEqual(@as(u64, bs + 10), x.old_size);
    try testing.expectEqual(in.size, x.new_size);
    try testing.expectEqual(in.size, (try h.getattr(f)).size);
    h.release(f);
}

test "a truncate to the SAME size clips every binding past EOF: a KEEP_SIZE reservation there leaves the map, its reference released in the truncate's tx and its block freed after it (ext4's law — `ext4_setattr` runs `ext4_truncate` at `ia_size <= oldsize`, \"even if i_size didn't change to truncate possible preallocated blocks\"; fstests generic/092's purpose); a same-size truncate with nothing past EOF publishes no layout; a truncate UP keeps the reservation past its new EOF (red: the striped arm returned at `size >= old size`, the reservation stayed charged)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const bs = layout.DEFAULT_CHUNK;
    const f = try h.create(1, "f", 0o644);
    const local = try H.Fs.localOf(f);
    // generic/092 on 4 MiB blocks: `falloc -k 0 10M` + `pwrite 0 5M` leave
    // blocks 0 and 1 written and block 2 reserved past the EOF.
    const Map3 = struct {
        fn publish(hp: *H, ino: u64, size: u64) !void {
            const ms = [_]Mapping{ Mapping.wholeBlock(0x11, 0, 1), Mapping.wholeBlock(0x11, layout.DEFAULT_CHUNK, 1), Mapping.unwrittenBlock(0x11, 2 * layout.DEFAULT_CHUNK, 1) };
            var wire: [3]layout.MapEntryWire = undefined;
            for (ms, &wire, 0..) |m, *e, b| e.* = (layout.MapEntry{ .block = @intCast(b), .mapping = m }).encode();
            const proofs = [_]layout.DmaProof{
                .{ .vol_tag = 0x11, .offset = 0, .len = layout.DEFAULT_CHUNK, .completed_ns = 1 },
                .{ .vol_tag = 0x11, .offset = layout.DEFAULT_CHUNK, .len = layout.DEFAULT_CHUNK, .completed_ns = 1 },
            };
            const rec = try hp.fs.readLayout(ino);
            defer hp.fs.freeLayout(rec);
            const t = try hp.store.begin(@src());
            {
                errdefer hp.store.abandon(t);
                try layout.publishLayout(t, .{ .ino = ino, .name_key = hp.store.nameKey(), .coll_seq = if (rec) |r| r.coll_seq else 0, .prev = if (rec) |r| r.layout else null, .layout = Layout.stripedInline(size, &wire), .proofs = &proofs }, hp.data.refsSeam(), .default);
            }
            try hp.store.commit(t);
        }
        fn count(hp: *H, ino: u64) !usize {
            const rec = try hp.fs.readLayout(ino);
            defer hp.fs.freeLayout(rec);
            return rec.?.layout.entries.len;
        }
    };
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = bs + bs / 4;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try Map3.publish(&h, local, in.size);
    try testing.expectEqual(@as(usize, 3), try Map3.count(&h, local));
    // `truncate 5M` at 5M: block 2 leaves the map, released and freed.
    const clips0 = fuse_truncate_striped_clips.load();
    const rel0 = h.data.releases.items.len;
    const freed0 = h.data.freed.items.len;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(@as(usize, 2), try Map3.count(&h, local));
    try testing.expectEqual(clips0 + 1, fuse_truncate_striped_clips.load());
    try testing.expectEqual(rel0 + 1, h.data.releases.items.len);
    try testing.expectEqual(@as(u32, 2), h.data.releases.items[rel0].block_index);
    try testing.expectEqual(freed0 + 1, h.data.freed.items.len);
    try testing.expectEqual(@as(u64, 2 * bs), h.data.freed.items[freed0].offset);
    try testing.expectEqual(@as(u32, 0), h.data.unheld_frees);
    try testing.expectEqual(in.size, (try h.getattr(f)).size);
    // Nothing past EOF: the same-size truncate stamps and clips nothing.
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(clips0 + 1, fuse_truncate_striped_clips.load());
    try testing.expectEqual(freed0 + 1, h.data.freed.items.len);
    // `falloc -k 5M 5M` + `truncate 7M`: a truncate UP keeps the reservation.
    try Map3.publish(&h, local, in.size);
    in.size = 2 * bs + bs / 4;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(@as(usize, 3), try Map3.count(&h, local));
    try testing.expectEqual(clips0 + 1, fuse_truncate_striped_clips.load());
    try testing.expectEqual(freed0 + 1, h.data.freed.items.len);
    try testing.expectEqual(in.size, (try h.getattr(f)).size);
    h.release(f);
}

// Rung 9 (the external suites' fsstress rounds): a 20-writer burst of 3–4 MiB
// files outran the ring's promotion — `staging ring full: a 3.5 MB record
// found no hole in a 343 MB segment with 155 live entries` — and the
// application saw ENOSPC on a volume with 1,700 free blocks. The ring is a
// cache, never the set's capacity: an image the ring cannot hold takes the
// OWN-BLOCK arm (the resident image promoted durably, the write admitted
// striped); ENOSPC stays the data plane's own terminal verdict.
test "the staged arm when the ring is FULL: the write takes the own-block arm instead of answering ENOSPC — the resident image lands on its own block, the layout flips to striped, the piece is admitted; a fresh file likewise; the refusal stays the plane's (repro-port: fsstress 20-writer burst, `staging ring full … refusing StorageFull`)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    const bs = layout.DEFAULT_CHUNK;
    const own_block0 = fuse_write_staged_ring_full_own_block.load();
    // (a) A staged resident of 1 MiB; then the ring fills (every stage
    // refuses): the next write — a 2.5 MiB tail that would re-stage a
    // 3.5 MiB image — promotes the resident to its own block and goes
    // striped. Nothing is answered ENOSPC; the image rang nothing.
    const f = try h.create(1, "f", 0o644);
    const one_mib: []u8 = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(one_mib);
    @memset(one_mib, 'A');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, one_mib, 0).errno());
    try testing.expectEqual(@as(u32, 1), h.data.staged_images);
    h.data.stage_refuse = true;
    const tail: []u8 = try testing.allocator.alloc(u8, (5 << 20) / 2);
    defer testing.allocator.free(tail);
    @memset(tail, 'B');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 1 << 20, tail, 0).errno());
    try testing.expectEqual(@as(u32, 1), h.data.staged_images); // the ring saw no second image
    try testing.expectEqual(@as(u32, 1), h.data.own_blocks); // the 1 MiB resident promoted
    try testing.expectEqual(@as(u64, 1 << 20), h.data.own_block_max);
    try testing.expectEqual(@as(usize, 1), h.data.writes.items.len); // the tail admitted striped
    try testing.expectEqual(@as(u64, 1 << 20), h.data.writes.items[0].offset);
    try testing.expectEqual(@as(u64, (5 << 20) / 2), h.data.writes.items[0].len);
    try testing.expectEqual(own_block0 + 1, fuse_write_staged_ring_full_own_block.load());
    try testing.expectEqual(@as(u64, (7 << 20) / 2), (try h.getattr(f)).size);
    {
        const rec = (try h.fs.readLayout(try H.Fs.localOf(f))).?;
        defer h.fs.freeLayout(rec);
        try testing.expectEqual(layout.Kind.striped, rec.layout.kind);
    }
    h.release(f);
    // (b) A fresh file's first write while the ring is full: no resident to
    // promote (zero own-block DMAs), the write admitted striped at once.
    const g = try h.create(1, "g", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(g, 0, one_mib, 0).errno());
    try testing.expectEqual(@as(u32, 1), h.data.own_blocks);
    try testing.expectEqual(@as(usize, 2), h.data.writes.items.len);
    try testing.expectEqual(own_block0 + 2, fuse_write_staged_ring_full_own_block.load());
    try testing.expect(h.data.staged_max <= bs);
    h.release(g);
    // (c) The ring heals: a small file stages again.
    h.data.stage_refuse = false;
    const k = try h.create(1, "k", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(k, 0, one_mib[0..8192], 0).errno());
    try testing.expectEqual(@as(u32, 2), h.data.staged_images);
    h.release(k);
}

// The other direction of the same law: the ring is never the set's
// capacity, so a STORE that cannot cover the ring's residents plus the
// image refuses the write ENOSPC before anything is staged — never the
// own-block arm, which would take a block the residents already claim
// (generic/750: 1,481 residents admitted onto a filled 16 GiB scratch and
// FAILED at the dismount; every fsync of them EIO).
test "the staged arm when the STORE is full (the write cache's claim uncovered): a fresh file's write answers ENOSPC before staging — nothing rang, no own-block arm, no striped piece, counted fuse_write_staged_store_full_refusals; the store covering again, the same write stages (red: the write was acked into the ring and its fsync answered EIO)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    const refusals0 = fuse_write_staged_store_full_refusals.load();
    const own_block0 = fuse_write_staged_ring_full_own_block.load();
    const f = try h.create(1, "f", 0o644);
    const image: []u8 = try testing.allocator.alloc(u8, 1 << 20);
    defer testing.allocator.free(image);
    @memset(image, 'A');
    h.data.store_full = true;
    try testing.expectEqual(@as(?linux.E, .NOSPC), h.write(f, 0, image, 0).errno());
    try testing.expectEqual(@as(u32, 0), h.data.staged_images);
    try testing.expectEqual(@as(u32, 0), h.data.own_blocks);
    try testing.expectEqual(@as(usize, 0), h.data.writes.items.len);
    try testing.expectEqual(refusals0 + 1, fuse_write_staged_store_full_refusals.load());
    try testing.expectEqual(own_block0, fuse_write_staged_ring_full_own_block.load());
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).size);
    // Space returned: the write stages.
    h.data.store_full = false;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());
    try testing.expectEqual(@as(u32, 1), h.data.staged_images);
    try testing.expectEqual(@as(u64, 1 << 20), (try h.getattr(f)).size);
    h.release(f);
}

// Decision 0003 §CD (the owner's ruling "small files should go through the
// write cache"): a fresh file's first write of ≤ `inline_max` was the INLINE
// arm on every mount — one transaction carrying the payload, ≈ 10–13 KiB of
// metadata-device writes per 4 KiB file (§CA.5) and the journal ring's full
// stalls under 32–64 ranks.
test "a small write on a mount WITH a write cache takes the cache, never the inline record: a fresh file's 4 KiB first write rings its image whole and ONE commit names the staged record (no payload journaled); a record-sized file (≤ layout.inlineRecordMax) commits to its record at once, one byte more rings; the ring refusing it, the write takes the INLINE arm — never a whole block; a store too full for the residents' claim still admits it (a payload that fits the record claims nothing of the store) (red: the inline arm)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    h.data.ring = try SettlingData.RamRing.init(64 << 20);
    defer h.data.ring.?.deinit();
    const inline0 = fuse_write_inline.load();
    const staged0 = fuse_write_staged.load();
    const fallback0 = fuse_write_staged_ring_full_inline.load();
    const own0 = fuse_write_staged_ring_full_own_block.load();
    var page: [4096]u8 = undefined;
    for (&page, 0..) |*b, i| b.* = @truncate(i *% 7 +% 1);
    const f = try h.create(1, "f", 0o644);
    const local = try H.Fs.localOf(f);
    const commits0 = h.store.commits;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &page, 0).errno());
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(inline0, fuse_write_inline.load());
    try testing.expectEqual(staged0 + 1, fuse_write_staged.load());
    {
        const rec = (try h.fs.readLayout(local)).?;
        defer h.fs.freeLayout(rec);
        try testing.expectEqual(layout.Kind.staged, rec.layout.kind);
        try testing.expectEqual(@as(u64, 4096), rec.layout.size);
        try testing.expectEqual(@as(usize, 0), rec.layout.data.len);
        const lease = h.data.ring.?.seg.get(staging.StagingKey.init(rec.layout.file_id, local)).?;
        defer lease.release();
        try testing.expectEqualSlices(u8, &page, lease.bytes());
    }
    try testing.expectEqual(@as(u64, 4096), (try h.getattr(f)).size);
    h.release(f);
    // A RECORD-SIZED file (≤ `layout.inlineRecordMax`): the record is its
    // promotion's home, so its write commits there at once — no ring
    // record, no second transaction at the promotion; one byte past the
    // bound rings.
    const t = try h.create(1, "t", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(t, 0, page[0..@intCast(layout.inlineRecordMax())], 0).errno());
    try testing.expectEqual(inline0 + 1, fuse_write_inline.load());
    try testing.expectEqual(staged0 + 1, fuse_write_staged.load());
    try testing.expectEqual(@as(usize, 1), h.data.ring.?.seg.live());
    try testing.expectEqual(@as(?linux.E, null), h.write(t, layout.inlineRecordMax(), page[0..1], 0).errno());
    try testing.expectEqual(staged0 + 2, fuse_write_staged.load());
    try testing.expectEqual(@as(usize, 2), h.data.ring.?.seg.live());
    h.release(t);
    // The ring refuses: the record holds the small write, as on a mount
    // without a write cache.
    h.data.stage_refuse = true;
    const g = try h.create(1, "g", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(g, 0, page[0..512], 0).errno());
    try testing.expectEqual(fallback0 + 1, fuse_write_staged_ring_full_inline.load());
    try testing.expectEqual(own0, fuse_write_staged_ring_full_own_block.load());
    try testing.expectEqual(inline0 + 2, fuse_write_inline.load());
    try testing.expectEqual(@as(u32, 0), h.data.own_blocks);
    try testing.expectEqual(@as(usize, 0), h.data.writes.items.len);
    {
        const rec = (try h.fs.readLayout(try H.Fs.localOf(g))).?;
        defer h.fs.freeLayout(rec);
        try testing.expectEqual(layout.Kind.inline_, rec.layout.kind);
        try testing.expectEqualSlices(u8, page[0..512], rec.layout.data);
    }
    h.release(g);
    // The store cannot cover the residents' claim: a payload that fits the
    // record claims none of it (its promotion's fallback is the record).
    h.data.stage_refuse = false;
    h.data.store_full = true;
    const k = try h.create(1, "k", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(k, 0, &page, 0).errno());
    try testing.expectEqual(staged0 + 3, fuse_write_staged.load());
    {
        const rec = (try h.fs.readLayout(try H.Fs.localOf(k))).?;
        defer h.fs.freeLayout(rec);
        try testing.expectEqual(layout.Kind.staged, rec.layout.kind);
    }
    h.release(k);
}

test "the staged append law (repro-port: fstests generic/069 `append_writer` — 4-byte O_APPEND writes re-staged a 1–2 MiB image each, ≈ 3 ms and 2–4 MiB moved per append on c36b531): M small appends to a staged file land IN PLACE in the record's slack — ring bytes moved ≤ 11 × bytes appended (§J.2), ONE commit per append carrying a Δ(size, mtime, ctime), the image byte-exact, a re-stage only when the slack is exhausted" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    h.data.ring = try SettlingData.RamRing.init(64 << 20);
    defer h.data.ring.?.deinit();
    const appends0 = staging.stats.staging_appends.load();
    const abytes0 = staging.stats.staging_append_bytes.load();
    const restages0 = staging.stats.staging_restages.load();
    const rbytes0 = staging.stats.staging_restage_bytes.load();
    // The file crosses the inline bound with its first write: staged from then on.
    const f = try h.create(1, "log", 0o644);
    const head: []u8 = try testing.allocator.alloc(u8, 6000);
    defer testing.allocator.free(head);
    @memset(head, 'H');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, head, 0).errno());
    const commits0 = h.store.commits;
    // M 4-byte appends at EOF (the integers append_writer writes).
    const m: u32 = 3000;
    var size: u64 = head.len;
    var i: u32 = 0;
    while (i < m) : (i += 1) {
        const word = std.mem.toBytes(std.mem.nativeToLittle(u32, i));
        try testing.expectEqual(@as(?linux.E, null), h.write(f, size, &word, 0).errno());
        size += 4;
    }
    const appended: u64 = 4 * m;
    const appends = staging.stats.staging_appends.load() - appends0;
    const restages = staging.stats.staging_restages.load() - restages0;
    const moved = (staging.stats.staging_append_bytes.load() - abytes0) + (staging.stats.staging_restage_bytes.load() - rbytes0);
    // The law: moved ≤ 11 × appended; nearly every append in place (the
    // re-stages are the slack exhaustions of the geometric chain).
    try testing.expectEqual(@as(u64, m), appends + restages);
    try testing.expect(restages <= 8);
    try testing.expect(moved <= staging.STAGED_APPEND_MOVED_BOUND * appended);
    // ONE commit per append (the Δ record; the conveyor is the RAM store here).
    try testing.expectEqual(@as(u64, m), h.store.commits - commits0);
    try testing.expectEqual(size, (try h.getattr(f)).size);
    // The ring holds ONE record of the file (the image the reads serve),
    // byte-exact: the head, then every integer in order; its layout names
    // the size.
    const rec = (try h.fs.readLayout(try H.Fs.localOf(f))).?;
    defer h.fs.freeLayout(rec);
    try testing.expectEqual(layout.Kind.staged, rec.layout.kind);
    try testing.expectEqual(size, rec.layout.size);
    const lease = h.data.ring.?.seg.get(staging.StagingKey.init(rec.layout.file_id, try H.Fs.localOf(f))).?;
    defer lease.release();
    const img = lease.bytes();
    try testing.expectEqual(@as(usize, size), img.len);
    try testing.expect(std.mem.allEqual(u8, img[0..head.len], 'H'));
    i = 0;
    while (i < m) : (i += 1) try testing.expectEqual(i, std.mem.readInt(u32, img[head.len + 4 * i ..][0..4], .little));
    try testing.expectEqual(@as(usize, 1), h.data.ring.?.seg.live());
    h.release(f);
}

test "a size-neutral overwrite inside a staged image commits NOTHING (§L.6 for the staged arm) and, inside one grain of an unsynced record, lands IN PLACE (no re-stage, no image moved): the stamp parked (fold-visible: mtime moves, the size stands), zero transactions — red before: one commit per rewrite publishing the layout record already stored, the 1.1 k/s staged arm's second half; a write that grows the file, a straddling one and a KILLPRIV one keep their transaction" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    h.data.ring = try SettlingData.RamRing.init(64 << 20);
    defer h.data.ring.?.deinit();
    const parked0 = fuse_write_staged_parked.load();
    const inplace0 = staging.stats.staging_inplace_overwrites.load();
    const restages0 = staging.stats.staging_restages.load();
    const fast0 = fuse_write_staged_fast.load();
    const f = try h.create(1, "small", 0o644);
    const lf = try H.Fs.localOf(f);
    var image: [16384]u8 = @splat('A');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &image, 0).errno());
    const commits0 = h.store.commits;
    // Rewrites inside the image: no commit, the stamp parked, the bytes the ring's.
    var patch: [4096]u8 = @splat('B');
    for (0..4) |i| try testing.expectEqual(@as(?linux.E, null), h.write(f, @intCast(4096 * i), &patch, 0).errno());
    try testing.expectEqual(commits0, h.store.commits);
    try testing.expectEqual(parked0 + 4, fuse_write_staged_parked.load());
    try testing.expectEqual(inplace0 + 4, staging.stats.staging_inplace_overwrites.load());
    try testing.expectEqual(restages0, staging.stats.staging_restages.load());
    try testing.expectEqual(fast0 + 4, fuse_write_staged_fast.load());
    try testing.expect(h.fs.pending.parked(lf) != null);
    try testing.expectEqual(@as(u64, image.len), (try h.getattr(f)).size);
    @memset(&image, 'B');
    {
        const rec = (try h.fs.readLayout(lf)).?;
        defer h.fs.freeLayout(rec);
        try testing.expectEqual(layout.Kind.staged, rec.layout.kind);
        const lease = h.data.ring.?.seg.get(staging.StagingKey.init(rec.layout.file_id, lf)).?;
        defer lease.release();
        try testing.expectEqualSlices(u8, &image, lease.bytes());
    }
    // A straddling write grows the file: its transaction carries the size.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 14336, &patch, 0).errno());
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(@as(u64, 18432), (try h.getattr(f)).size);
    // A KILLPRIV write inside the image: the mode strip is a record.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &patch, abi.FUSE_WRITE_KILL_SUIDGID).errno());
    try testing.expectEqual(commits0 + 2, h.store.commits);
    try testing.expectEqual(parked0 + 4, fuse_write_staged_parked.load());
    h.release(f);
}

// generic/475 on a FAILED volume (the latch agent's logs): `staged payload
// unreachable … serving N zero bytes` milliseconds after the latch, reads
// answering ZEROS for a staged file's acked bytes. A write that re-stages
// the whole image under the file's OWN identity replaces the resident
// record (`Segment.put` retires the old copy), and its failed commit then
// released the key — the only copy — while the committed layout still named
// it: every later read of the file met the ring empty under a staged layout.
test "a same-identity re-stage whose commit FAILS keeps the record the committed layout names: the ring still holds the file's bytes under its key, never empty under a staged layout (the lost arm's zeros)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    h.data.ring = try SettlingData.RamRing.init(64 << 20);
    defer h.data.ring.?.deinit();
    const f = try h.create(1, "victim", 0o644);
    const lf = try H.Fs.localOf(f);
    var image: [16384]u8 = @splat('A');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &image, 0).errno());
    const rec = (try h.fs.readLayout(lf)).?;
    defer h.fs.freeLayout(rec);
    try testing.expectEqual(layout.Kind.staged, rec.layout.kind);
    const k = staging.StagingKey.init(rec.layout.file_id, lf);
    // The volume latches FAILED: every commit refuses. A straddling write
    // (inside the image, past its end) re-stages the whole image under the
    // same identity, then its commit answers EIO.
    h.store.failed = true;
    defer h.store.failed = false;
    var patch: [4096]u8 = @splat('B');
    try testing.expectEqual(@as(?linux.E, .IO), h.write(f, 14336, &patch, 0).errno());
    // The committed layout is unchanged — and the ring still holds its record.
    {
        const now = (try h.fs.readLayout(lf)).?;
        defer h.fs.freeLayout(now);
        try testing.expectEqual(layout.Kind.staged, now.layout.kind);
        try testing.expectEqualSlices(u8, &rec.layout.file_id, &now.layout.file_id);
        try testing.expectEqual(@as(u64, image.len), now.layout.size);
    }
    const lease = h.data.ring.?.seg.get(k) orelse return error.RingEmptyUnderAStagedLayout;
    defer lease.release();
    try testing.expectEqualSlices(u8, image[0..14336], lease.bytes()[0..14336]);
    h.release(f);
}

// The same law for a truncate's and a punch's re-stage: both replace the
// staged record under the file's own identity BEFORE their commit, so a
// failed commit (a FAILED volume: every commit refuses) left the clipped or
// zeroed image under a layout that still names the old bytes — reads past
// the cut, or across the punched range, served zeros.
test "a staged truncate's and a staged punch's failed commit restore the record the committed layout names: the ring still holds the file's old bytes (never the clipped image under the old size, never zeros across the punched range)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    h.data.ring = try SettlingData.RamRing.init(64 << 20);
    defer h.data.ring.?.deinit();
    const f = try h.create(1, "victim", 0o644);
    const lf = try H.Fs.localOf(f);
    var image: [16384]u8 = @splat('A');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &image, 0).errno());
    const rec = (try h.fs.readLayout(lf)).?;
    defer h.fs.freeLayout(rec);
    try testing.expectEqual(layout.Kind.staged, rec.layout.kind);
    const k = staging.StagingKey.init(rec.layout.file_id, lf);
    h.store.failed = true;
    defer h.store.failed = false;
    // The truncate to 8 KiB: its commit answers EIO.
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = 8192;
    try testing.expectEqual(@as(?linux.E, .IO), h.setattr(f, in).errno());
    {
        const lease = h.data.ring.?.seg.get(k) orelse return error.RingEmptyUnderAStagedLayout;
        defer lease.release();
        try testing.expectEqual(@as(usize, image.len), lease.bytes().len);
        try testing.expectEqualSlices(u8, &image, lease.bytes());
    }
    // The punch of [4 KiB, 12 KiB): its commit answers EIO.
    try testing.expectEqual(@as(?linux.E, .IO), h.fallocate(f, H.Fs.FALLOC.PUNCH_HOLE | H.Fs.FALLOC.KEEP_SIZE, 4096, 8192));
    {
        const lease = h.data.ring.?.seg.get(k) orelse return error.RingEmptyUnderAStagedLayout;
        defer lease.release();
        try testing.expectEqualSlices(u8, &image, lease.bytes());
    }
    const now = (try h.fs.readLayout(lf)).?;
    defer h.fs.freeLayout(now);
    try testing.expectEqual(@as(u64, image.len), now.layout.size);
    h.release(f);
}

test "the staged arm's rebuilt image ZEROES the gap between the resident bytes and an extending write past the slack (repro-port: fstests generic/075 fsx — a packed file truncated to an unaligned size, then written beyond EOF, read a dead write's bytes back from the gap; the rebuild buffer is recycled memory: never zeros by luck, never another file's bytes)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    h.data.ring = try SettlingData.RamRing.init(64 << 20);
    defer h.data.ring.?.deinit();
    const f = try h.create(1, "gap", 0o644);
    const head: [100]u8 = @splat('A');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &head, 0).errno());
    // Past the record's slack (one grain): no in-place append — the image
    // is rebuilt from the resident bytes and the write, in a buffer of
    // `ceilGrain(size)` bytes. Recycled memory, as the daemon's allocator
    // hands it: the same size dirtied and freed just before.
    const far: u64 = 8000;
    const dirty = try testing.allocator.alloc(u8, @intCast(layout.ceilGrain(far + 4)));
    @memset(dirty, 0xee);
    testing.allocator.free(dirty);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, far, "BBBB", 0).errno());
    const k = staging.StagingKey.init(layout.zero_file_id, try H.Fs.localOf(f));
    const lease = h.data.ring.?.seg.get(k).?;
    defer lease.release();
    const b = lease.bytes();
    try testing.expectEqual(far + 4, b.len);
    for (b[0..head.len]) |x| try testing.expectEqual(@as(u8, 'A'), x);
    for (b[head.len..@intCast(far)]) |x| try testing.expectEqual(@as(u8, 0), x);
    try testing.expectEqualStrings("BBBB", b[@intCast(far)..]);
    // The rebuild itself over a buffer full of a dead write's bytes (what a
    // tenant read leaves in its grain's tail, what a recycled buffer holds):
    // the gap reads zeros, nothing else moves.
    var stale: [12288]u8 = @splat(0xee);
    @memset(stale[0..100], 'A');
    const img = H.Fs.rebuiltImage(&stale, 100, 8000, "BBBB", 8004);
    try testing.expectEqual(@as(usize, 8004), img.len);
    for (img[0..100]) |x| try testing.expectEqual(@as(u8, 'A'), x);
    for (img[100..8000]) |x| try testing.expectEqual(@as(u8, 0), x);
    try testing.expectEqualStrings("BBBB", img[8000..]);
    for (stale[8004..]) |x| try testing.expectEqual(@as(u8, 0xee), x);
    // A write INSIDE an image shorter than the file (a truncate-up raised
    // the size alone): the tail past the write up to the size is a hole too.
    var stale2: [12288]u8 = @splat(0xee);
    @memset(stale2[0..100], 'A');
    const img2 = H.Fs.rebuiltImage(&stale2, 100, 40, "BBBB", 8004);
    for (img2[0..40]) |x| try testing.expectEqual(@as(u8, 'A'), x);
    try testing.expectEqualStrings("BBBB", img2[40..44]);
    for (img2[44..100]) |x| try testing.expectEqual(@as(u8, 'A'), x);
    for (img2[100..8004]) |x| try testing.expectEqual(@as(u8, 0), x);
}

test "§L.6 the write-stamp park (repro-port: frag-512b-write — 533 k size-neutral 512 B overwrites cost 533 k journal entries, 1.56 per 4 KiB window, 2.6 KB of metadata device per op): a size-neutral striped write commits NOTHING — its (mtime, ctime) is parked, fold-visible on getattr while the stored record lags; the drain commits ONE Δ entry per ≤ 16 parked inos and a retire never drops a stamp parked after it; fsync(ino) drains that ino; an extending write parks its size claim and the drain journals it (§AL.5); the cap wakes the cadence; strict mode commits per write" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    // Four files past the inline bound: striped from their first write.
    var files: [4]u64 = undefined;
    var names: [4][2]u8 = undefined;
    for (&files, &names, 0..) |*f, *nm, i| {
        nm.* = .{ 'f', @intCast('0' + i) };
        f.* = try h.create(1, nm, 0o644);
        try testing.expectEqual(@as(?linux.E, null), h.write(f.*, 0, image, 0).errno());
    }
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    // The creates parked the root's stamp (§AV): drained here so the
    // counts below are the writes' alone.
    try testing.expectEqual(@as(u64, 5), try h.fs.drainPendingTimes(&ctx));
    const commits0 = h.store.commits;
    const parked0 = fuse_write_times_parked.load();
    const drains0 = economy.stats.meta_kv_times_echo_drain_commits.load();
    const drained0 = economy.stats.meta_kv_times_echo_drained.load();
    const stored_before = (try h.fs.readInodeStored(try H.Fs.localOf(files[0]))).?;
    // The stamps are the COARSE clock's (`now`): a stamp inside the tick
    // of the last committed one advances nothing (the drain then stages
    // nothing, rightly), so the overwrites below start on a later tick.
    awaitCoarseTickAfter(stored_before.mtime);
    // 100 size-neutral 512 B overwrites per file: zero commits, every one parked.
    var sector: [512]u8 = @splat('s');
    var i: u32 = 0;
    while (i < 100) : (i += 1) {
        for (files) |f| try testing.expectEqual(@as(?linux.E, null), h.write(f, @as(u64, (i * 37) % 15) * 512, &sector, 0).errno());
    }
    try testing.expectEqual(commits0, h.store.commits);
    try testing.expectEqual(parked0 + 400, fuse_write_times_parked.load());
    try testing.expectEqual(@as(u64, 4), h.fs.pending.len());
    // Fold-visible: the served mtime advanced, the stored record did not.
    const served = try h.getattr(files[0]);
    const served_mtime_ns = served.mtime * std.time.ns_per_s + served.mtimensec;
    try testing.expect(economy.laterThan(served_mtime_ns, stored_before.mtime));
    try testing.expectEqual(stored_before.mtime, (try h.fs.readInodeStored(try H.Fs.localOf(files[0]))).?.mtime);
    // The drain: ONE entry carrying the four Δs; the stored record now
    // carries exactly the served stamp; nothing stays parked.
    try testing.expectEqual(@as(u64, 4), try h.fs.drainPendingTimes(&ctx));
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(drains0 + 1, economy.stats.meta_kv_times_echo_drain_commits.load());
    try testing.expectEqual(drained0 + 4, economy.stats.meta_kv_times_echo_drained.load());
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    try testing.expectEqual(served_mtime_ns, (try h.fs.readInodeStored(try H.Fs.localOf(files[0]))).?.mtime);
    // A drain with nothing parked commits nothing.
    try testing.expectEqual(@as(u64, 0), try h.fs.drainPendingTimes(&ctx));
    try testing.expectEqual(commits0 + 1, h.store.commits);
    // The conditional retire: a stamp parked AFTER the drained one stands.
    const l0 = try H.Fs.localOf(files[0]);
    const older: economy.Times = .{ .mtime = served_mtime_ns, .ctime = served_mtime_ns };
    awaitCoarseTickAfter(served_mtime_ns);
    try testing.expectEqual(@as(?linux.E, null), h.write(files[0], 0, &sector, 0).errno());
    try testing.expect(!h.fs.pending.retireIfStill(l0, older));
    try testing.expectEqual(@as(u64, 1), h.fs.pending.len());
    // fsync(ino) drains that ino alone: one commit, the stamp durable.
    try testing.expectEqual(@as(?linux.E, null), h.write(files[1], 0, &sector, 0).errno());
    try testing.expectEqual(@as(u64, 2), h.fs.pending.len());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .fsync = .{ .fh = 1, .datasync = false } }, files[0]).errno());
    try testing.expectEqual(commits0 + 2, h.store.commits);
    try testing.expectEqual(@as(u64, 1), h.fs.pending.len());
    try testing.expect(h.fs.pending.parked(l0) == null);
    const a0 = try h.getattr(files[0]);
    try testing.expectEqual(a0.mtime * std.time.ns_per_s + a0.mtimensec, (try h.fs.readInodeStored(l0)).?.mtime);
    // An fsync with nothing parked commits nothing.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .fsync = .{ .fh = 1, .datasync = false } }, files[0]).errno());
    try testing.expectEqual(commits0 + 2, h.store.commits);
    // An extending write parks its size claim with its stamp (the ordered
    // law, decision 0003 §AL.5): nothing commits, the claim is
    // fold-visible, the stored size lags; the drain journals it once no
    // custody holds the bytes under it (none here) — ONE Δ(size, times).
    const l1 = try H.Fs.localOf(files[1]);
    try testing.expectEqual(@as(?linux.E, null), h.write(files[1], 8192, &sector, 0).errno());
    try testing.expectEqual(commits0 + 2, h.store.commits);
    try testing.expectEqual(@as(u64, 8192 + 512), (try h.getattr(files[1])).size);
    try testing.expect((try h.fs.readInodeStored(l1)).?.size < 8192 + 512);
    try testing.expectEqual(@as(u64, 1), try h.fs.drainPendingTimes(&ctx));
    try testing.expectEqual(commits0 + 3, h.store.commits);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    try testing.expectEqual(@as(u64, 8192 + 512), (try h.fs.readInodeStored(l1)).?.size);
    // Strict mode: the size-neutral write commits as before.
    h.fs.times_park = false;
    try testing.expectEqual(@as(?linux.E, null), h.write(files[2], 0, &sector, 0).errno());
    try testing.expectEqual(commits0 + 4, h.store.commits);
    try testing.expectEqual(parked0 + 403, fuse_write_times_parked.load());
    h.fs.times_park = true;
    // The cap: the park that crosses PENDING_TIMES_DRAIN_CAP wakes the
    // cadence (a permit stored for its next registration).
    var wake = h.fs.times_drain_wake.notified();
    try testing.expect(!wake.enable(testing.io));
    wake.cancel(testing.io);
    const cap: usize = @intCast(economy.PENDING_TIMES_DRAIN_CAP);
    const crowd = try testing.allocator.alloc(u64, cap);
    defer testing.allocator.free(crowd);
    var name_buf: [8]u8 = undefined;
    for (crowd, 0..) |*f, n| {
        f.* = try h.create(1, try std.fmt.bufPrint(&name_buf, "c{d}", .{n}), 0o644);
        try testing.expectEqual(@as(?linux.E, null), h.write(f.*, 0, image, 0).errno());
    }
    // The crowd's first writes parked their size claims and the creates
    // the root's stamp (§AV): drained, so the cap below is crossed by the
    // overwrites' parks alone.
    try testing.expectEqual(@as(u64, cap + 1), try h.fs.drainPendingTimes(&ctx));
    awaitCoarseTickAfter(@bitCast(clock.realtimeCoarseNs()));
    for (crowd) |f| try testing.expectEqual(@as(?linux.E, null), h.write(f, 512, &sector, 0).errno());
    try testing.expectEqual(economy.PENDING_TIMES_DRAIN_CAP, h.fs.pending.len());
    wake = h.fs.times_drain_wake.notified();
    try testing.expect(wake.enable(testing.io));
    wake.waitUncancelable(testing.io);
    // The drain over the cap's population: ⌈cap / 16⌉ entries.
    const commits_cap = h.store.commits;
    try testing.expectEqual(economy.PENDING_TIMES_DRAIN_CAP, try h.fs.drainPendingTimes(&ctx));
    try testing.expectEqual(commits_cap + (economy.PENDING_TIMES_DRAIN_CAP + dlm.max_requests - 1) / dlm.max_requests, h.store.commits);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    for (crowd) |f| h.release(f);
    for (files) |f| h.release(f);
}

test "§AV the parent-stamp park (mdtest -np 32 creates at 41 k/s: the parent's Δ(mtime, ctime) was the one record of every create and unlink that landed on a SHARED leaf — 4,483 records in one leaf between two writebacks, every apply an O(overlay) re-merge on the journal lane): N creates commit N entries of exactly 2 records (inode + dentry) and N unlinks N entries of 2 (dentry delete + child put); the parent's stored record never moves, its served mtime/ctime do (fold-visible), a mkdir's exclusive Put carries the folded stamp, fsyncdir drains the park in ONE entry; strict mode stages the Δ as before" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const dir = try h.mkdir(1, "d");
    const dl = try Harness.Fs.localOf(dir);
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    // A directory child never parks (the mkdir's parent arm is the
    // exclusive Put): nothing is pending before the creates.
    try testing.expectEqual(@as(u64, 0), try h.fs.drainPendingTimes(&ctx));
    const stored0 = (try h.fs.readInodeStored(dl)).?;
    awaitCoarseTickAfter(stored0.mtime);
    const commits0 = h.store.commits;
    const records0 = h.store.records_committed;
    const parked0 = fuse_parent_times_parked.load();
    // 64 creates: 64 entries, 128 records; the parent is a parked stamp.
    var files: [64]u64 = undefined;
    var name_buf: [8]u8 = undefined;
    for (&files, 0..) |*f, i| f.* = try h.create(dir, try std.fmt.bufPrint(&name_buf, "f{d}", .{i}), 0o644);
    try testing.expectEqual(commits0 + 64, h.store.commits);
    try testing.expectEqual(records0 + 128, h.store.records_committed);
    try testing.expectEqual(parked0 + 64, fuse_parent_times_parked.load());
    try testing.expectEqual(@as(u64, 1), h.fs.pending.len());
    try testing.expectEqual(stored0.mtime, (try h.fs.readInodeStored(dl)).?.mtime);
    const served = try h.getattr(dir);
    const served_mtime_ns = served.mtime * std.time.ns_per_s + served.mtimensec;
    try testing.expect(economy.laterThan(served_mtime_ns, stored0.mtime));
    try testing.expect(economy.laterThan(served.ctime * std.time.ns_per_s + served.ctimensec, stored0.ctime));
    // A lookup serves the same folded stamp (the entry's attrs).
    const looked = try h.entry(h.lookup(1, "d"));
    try testing.expectEqual(served_mtime_ns, looked.attr.mtime * std.time.ns_per_s + looked.attr.mtimensec);
    // A directory child: the exclusive Put carries the folded stamp and
    // the nlink shift — journaled, never parked; the fourth record is the
    // child's durable parent (`economy.PARENT_XATTR`).
    awaitCoarseTickAfter(served_mtime_ns);
    const sub = try h.mkdir(dir, "sub");
    try testing.expectEqual(commits0 + 65, h.store.commits);
    try testing.expectEqual(records0 + 132, h.store.records_committed);
    try testing.expectEqual(parked0 + 64, fuse_parent_times_parked.load());
    const after_mkdir = (try h.fs.readInodeStored(dl)).?;
    try testing.expectEqual(@as(u32, 3), after_mkdir.nlink);
    try testing.expect(economy.laterThan(after_mkdir.mtime, served_mtime_ns) or after_mkdir.mtime == served_mtime_ns);
    // 64 unlinks: 64 entries of 2 records; the stamp parks again.
    awaitCoarseTickAfter(after_mkdir.mtime);
    for (files, 0..) |f, i| {
        h.release(f);
        try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = try std.fmt.bufPrint(&name_buf, "f{d}", .{i}) } }, dir).errno());
    }
    try testing.expectEqual(commits0 + 129, h.store.commits);
    try testing.expectEqual(records0 + 260, h.store.records_committed);
    try testing.expectEqual(parked0 + 128, fuse_parent_times_parked.load());
    try testing.expectEqual(after_mkdir.mtime, (try h.fs.readInodeStored(dl)).?.mtime);
    const served2 = try h.getattr(dir);
    try testing.expect(economy.laterThan(served2.mtime * std.time.ns_per_s + served2.mtimensec, after_mkdir.mtime));
    // fsyncdir: the drain's ONE entry of ONE Δ, then the stored record
    // carries the served stamp and nothing stays parked.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .fsyncdir = .{ .fh = 1, .datasync = false } }, dir).errno());
    try testing.expectEqual(commits0 + 130, h.store.commits);
    try testing.expectEqual(records0 + 261, h.store.records_committed);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    try testing.expectEqual(served2.mtime * std.time.ns_per_s + served2.mtimensec, (try h.fs.readInodeStored(dl)).?.mtime);
    // rmdir of the empty sub: the exclusive arm (nlink back to 2), 3 records.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rmdir = .{ .name = "sub" } }, dir).errno());
    try testing.expectEqual(records0 + 264, h.store.records_committed);
    try testing.expectEqual(@as(u32, 2), (try h.fs.readInodeStored(dl)).?.nlink);
    _ = sub;
    // Strict mode: the Δ rides the entry (3 records), nothing parks.
    h.fs.times_park = false;
    defer h.fs.times_park = true;
    const strict = try h.create(dir, "strict", 0o644);
    try testing.expectEqual(records0 + 267, h.store.records_committed);
    try testing.expectEqual(parked0 + 128, fuse_parent_times_parked.load());
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    h.release(strict);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "strict" } }, dir).errno());
    try testing.expectEqual(records0 + 270, h.store.records_committed);
}

/// One op on its own thread against a harness's filesystem (the rangelock
/// pins): a striped write (Shared-classed: level 1 admits disjoint
/// in-EOF writes side by side), a truncate, or the times drain.
const PostludeOp = struct {
    fs: *HarnessOf(SettlingData).Fs,
    ino: u64,
    kind: enum { write, truncate, drain, handover_drain },
    offset: u64 = 0,
    size: u64 = 0,
    done: std.atomic.Value(bool) = .init(false),
    err: ?anyerror = null,

    fn run(op: *PostludeOp) void {
        var trace = op_trace.OpTrace.begin(0, .other);
        defer trace.finish();
        var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
        const sector: [512]u8 = @splat('w');
        switch (op.kind) {
            .write => _ = op.fs.write(&ctx, .{ .ino = op.ino, .fh = 1, .offset = op.offset, .data = &sector, .class = .shared, .write_flags = 0, .flags = 0 }) catch |e| {
                op.err = e;
            },
            .truncate => _ = op.fs.setattr(&ctx, .{ .ino = op.ino, .attr = .{ .size = op.size } }) catch |e| {
                op.err = e;
            },
            .drain => _ = op.fs.drainPendingTimes(&ctx) catch |e| {
                op.err = e;
            },
            .handover_drain => _ = op.fs.drainPendingTimesOfSlot(&ctx, 0) catch |e| {
                op.err = e;
            },
        }
        op.done.store(true, .release);
    }

    fn spawn(op: *PostludeOp) !std.Thread {
        return std.Thread.spawn(.{}, run, .{op});
    }
};

/// Until `op` finished or a waiter parked on `ino`'s `I` stripe — the two
/// observables a rangelock pin tells apart.
fn awaitDoneOrParked(fs: *HarnessOf(SettlingData).Fs, ino: u64, op: *const PostludeOp) !bool {
    const lock = &fs.locks.inode.locks[fs.locks.inodeStripe(try HarnessOf(SettlingData).Fs.localOf(ino))];
    while (!op.done.load(.acquire) and lock.waiters(testing.io) == 0) std.Thread.yield() catch {};
    return op.done.load(.acquire);
}

/// Start a striped write to `[offset, offset + 512)` of `ino` and return
/// once it is parked inside its postlude (`SQUEEZEFS_TEST_WRITE_POSTLUDE_HOLD`).
fn holdWriteInPostlude(fs: *HarnessOf(SettlingData).Fs, op: *PostludeOp) !std.Thread {
    const held0 = fs.write_held.load(.acquire);
    fs.write_hold = true;
    const t = try op.spawn();
    while (fs.write_held.load(.acquire) == held0) std.Thread.yield() catch {};
    // Only the one write holds: the ops spawned after this see it off.
    fs.write_hold = false;
    return t;
}

test "rangelock: a size-neutral striped write to a DISJOINT range of a file proceeds while another write to that file is held inside its postlude's `I{ino}` section (red: the postlude's exclusive guard serialized every write of one file — 51 % of the writes of 1M seq write ×4 waited on it, mean 10.3 ms, rung-10-slabcopy)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());
    var a: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .write, .offset = 0 };
    const ta = try holdWriteInPostlude(&h.fs, &a);
    var b: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .write, .offset = 4096 };
    const tb = try b.spawn();
    const proceeded = try awaitDoneOrParked(&h.fs, f, &b);
    h.fs.write_hold_release.notifyWaiters(testing.io);
    ta.join();
    tb.join();
    try testing.expect(proceeded);
    try testing.expectEqual(@as(?anyerror, null), a.err);
    try testing.expectEqual(@as(?anyerror, null), b.err);
    // Both stamps parked, nothing committed per write (§L.6).
    try testing.expect(h.fs.pending.parked(try H.Fs.localOf(f)) != null);
    h.release(f);
}

test "rangelock: what stays ordered behind a write held inside its postlude — a truncate of the same file and the times drain wait for it (both take the `I{ino}` guard exclusive); an extending write beside it parks its size claim and the held write's park never lowers it (the claim merge is a max)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());
    // The claim: level 1 orders an extending write after a Shared one in
    // the product; the postlude's merge must not depend on it.
    {
        var a: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .write, .offset = 0 };
        const ta = try holdWriteInPostlude(&h.fs, &a);
        var ext: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .write, .offset = 8192 };
        const te = try ext.spawn();
        _ = try awaitDoneOrParked(&h.fs, f, &ext);
        h.fs.write_hold_release.notifyWaiters(testing.io);
        ta.join();
        te.join();
        try testing.expectEqual(@as(?anyerror, null), ext.err);
        try testing.expectEqual(@as(u64, 8192 + 512), (try h.getattr(f)).size);
    }
    // The drain and a truncate: parked behind the held write, done after it.
    inline for (.{ .drain, .truncate }) |kind| {
        var a: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .write, .offset = 0 };
        const ta = try holdWriteInPostlude(&h.fs, &a);
        var op: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = kind, .size = 1024 };
        const t = try op.spawn();
        const early = try awaitDoneOrParked(&h.fs, f, &op);
        h.fs.write_hold_release.notifyWaiters(testing.io);
        ta.join();
        t.join();
        try testing.expect(!early);
        try testing.expectEqual(@as(?anyerror, null), op.err);
    }
    try testing.expectEqual(@as(u64, 1024), (try h.getattr(f)).size);
    h.release(f);
}

test "the slot handover's step-0 drain never waits for a guard: with the file's `I{ino}` guard held in a write's postlude, `drainPendingTimesOfSlot` returns at once with the batch left parked and `fuse_times_drain_lock_busy` counted; the cadence drain of the same file parks behind the guard as before (F14, 2026-12-06: the cadence pass parked in acquireGuardUncancelable behind the tick's drain, itself parked on the ring)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());
    try testing.expectEqual(@as(u16, 0), route_table.slotOf(f));
    const busy0 = fuse_times_drain_lock_busy.load();
    // The guard held: a write parked inside its postlude.
    var a: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .write, .offset = 0 };
    const ta = try holdWriteInPostlude(&h.fs, &a);
    // The handover's drain: done, not parked (red before the fix: parked
    // behind the guard until the test released the write).
    var hd: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .handover_drain };
    const th = try hd.spawn();
    const early = try awaitDoneOrParked(&h.fs, f, &hd);
    try testing.expect(early);
    th.join();
    try testing.expectEqual(@as(?anyerror, null), hd.err);
    try testing.expectEqual(busy0 + 1, fuse_times_drain_lock_busy.load());
    // The cadence drain of the same file: parked behind the guard, as before.
    var cd: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .drain };
    const tc = try cd.spawn();
    const early_c = try awaitDoneOrParked(&h.fs, f, &cd);
    try testing.expect(!early_c);
    h.fs.write_hold_release.notifyWaiters(testing.io);
    ta.join();
    tc.join();
    try testing.expectEqual(@as(?anyerror, null), cd.err);
    h.release(f);
}

test "the times drain journals a size claim as it stands UNDER its guards, never the value it snapshotted before them: a truncate crossing the window (the snapshot, the data barrier, then the exclusive guards) clips and retires the claim, a later stamp re-parks the ino, and the drain would journal the pre-truncate end over the new size (repro-port: fstests generic/075 and 112 — fsx's `Size error: expected 0x1636fb stat 0x939576` right after a truncate down)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    const f = try h.create(1, "f", 0o644);
    // An extending striped write: its size claim (8192) parks (§AL.5).
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());
    const local = try H.Fs.localOf(f);
    try testing.expectEqual(@as(u64, 8192), h.fs.pending.claimOf(local));
    // The drain snapshots the claim and parks before its guards.
    const held0 = h.fs.write_held.load(.acquire);
    h.fs.drain_hold = true;
    var d: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .drain };
    const td = try d.spawn();
    while (h.fs.write_held.load(.acquire) == held0) std.Thread.yield() catch {};
    h.fs.drain_hold = false;
    // The truncate crosses the window: the claim clips and retires, the
    // size commits at 4096.
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = 4096;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(@as(u64, 4096), (try h.getattr(f)).size);
    // A size-neutral write re-parks a stamp on the ino (what a kernel page
    // writeback or a copy does after the truncate).
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image[0..512], 0).errno());
    h.fs.write_hold_release.notifyWaiters(testing.io);
    td.join();
    try testing.expectEqual(@as(?anyerror, null), d.err);
    // The drain journaled nothing above the truncated size.
    try testing.expectEqual(@as(u64, 4096), (try h.getattr(f)).size);
    try testing.expectEqual(@as(u64, 4096), (try h.fs.readInode(local)).size);
    h.release(f);
}

/// Start a striped write of `op` and return once it is parked AFTER its
/// bytes landed and BEFORE its postlude's `I{ino}` guard
/// (`write_hold_pre_guard`): the window a size-setting commit crosses whole.
fn holdWriteBeforeGuard(fs: *HarnessOf(SettlingData).Fs, op: *PostludeOp) !std.Thread {
    const held0 = fs.write_held.load(.acquire);
    fs.write_hold_pre_guard = true;
    const t = try op.spawn();
    while (fs.write_held.load(.acquire) == held0) std.Thread.yield() catch {};
    fs.write_hold_pre_guard = false;
    return t;
}

test "a truncate down that lands BETWEEN a striped write's data landing and its postlude: the postlude parks no size claim — the size is the truncate's, a read at it is EOF, and a write landing AFTER the truncate claims its end as before (red: the postlude re-parked `max(claimed size, the write's end)` — the pre-truncate end over the new size; fstests generic/075, 112: fsx's `Size error: expected 0x49b4e0 stat 0x800000` right after a TRUNCATE DOWN)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());
    const local = try H.Fs.localOf(f);
    // An extending write to [16384, 16896): its bytes land, then it parks
    // before its postlude's guard.
    var w: PostludeOp = .{ .fs = &h.fs, .ino = f, .kind = .write, .offset = 16384 };
    const dropped0 = fuse_write_size_claims_dropped.load();
    const tw = try holdWriteBeforeGuard(&h.fs, &w);
    // The truncate crosses whole: down to 4096, inside the first write.
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = 4096;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(@as(u64, 4096), (try h.getattr(f)).size);
    h.fs.write_hold_release.notifyWaiters(testing.io);
    tw.join();
    try testing.expectEqual(@as(?anyerror, null), w.err);
    // The write claimed nothing: the size stands as the truncate set it —
    // the attr, the parked claim, the stored record, the read's EOF.
    try testing.expectEqual(@as(u64, 4096), (try h.getattr(f)).size);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.claimOf(local));
    try testing.expectEqual(@as(u64, 4096), (try h.fs.readInode(local)).size);
    try testing.expectEqual(@as(usize, 0), h.read(f, 4096, 512).body.len);
    try testing.expectEqual(dropped0 + 1, fuse_write_size_claims_dropped.load());
    // A write landing after the truncate is current: its end is the size.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 16384, image[0..512], 0).errno());
    try testing.expectEqual(@as(u64, 16896), (try h.getattr(f)).size);
    try testing.expectEqual(dropped0 + 1, fuse_write_size_claims_dropped.load());
    h.release(f);
}

test "a striped write reads its layout's kind off the borrowed record: the store copies the same bytes for a write into a file whose map names 768 blocks (a 3 GiB file) as into one naming 1 (red: every write copied and decoded the whole record — the lanes' 275 µs per 4 KiB write on 3 GiB files, rung-10-perf-baseline)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const gpa = testing.allocator;
    const image = try gpa.alloc(u8, 8192);
    defer gpa.free(image);
    @memset(image, 'I');
    var copied: [2]u64 = undefined;
    for ([_]usize{ 1, 768 }, &copied, 0..) |blocks, *out, i| {
        const name = [_]u8{ 'f', @intCast('0' + i) };
        const f = try h.create(1, &name, 0o644);
        try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());
        const local = try H.Fs.localOf(f);
        const rec = (try h.fs.readLayout(local)).?;
        defer h.fs.freeLayout(rec);
        try testing.expectEqual(layout.Kind.striped, rec.layout.kind);
        const entries = try gpa.alloc(layout.MapEntryWire, blocks);
        defer gpa.free(entries);
        for (entries, 0..) |*e, b| e.* = (layout.MapEntry{ .block = @intCast(b), .mapping = Mapping.wholeBlock(1, b * layout.DEFAULT_CHUNK, 1) }).encode();
        const big: layout.XattrLayout = .{ .layout = Layout.stripedInline(rec.layout.size, entries) };
        const buf = try gpa.alloc(u8, big.encodedLen());
        defer gpa.free(buf);
        try h.store.upsert(key.TREE_XATTRS, &key.xattrKey(local, key.xattrNameHash56(LAYOUT_XATTR, h.store.nameKey()), rec.coll_seq), big.encodeInto(buf));
        const before = h.store.value_bytes_copied;
        try testing.expectEqual(@as(?linux.E, null), h.write(f, 512, image[0..512], 0).errno());
        out.* = h.store.value_bytes_copied - before;
        h.release(f);
    }
    try testing.expectEqual(copied[0], copied[1]);
}

// rung-10-write-iops: a 4 KiB randwrite handler was 11 µs, of which three
// KV reads (the layout kind, the inode before and after the data) 2.4 µs and
// the (3.7) layout lock a ticked park per write — its FIFO courtesy convoyed
// one file's 32 writers behind a waiter's wake.
test "a Shared-class write on the admission's EXACT snapshot reads no record and takes no layout lock: the data lands under the snapshot's size, the stamp parks, the size stands (a parked claim of an earlier extension included); a Shared write whose snapshot is not exact, an extending write and a KILLPRIV write keep the record path" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: [8192]u8 = @splat('I');
    const f = try h.create(1, "f", 0o644);
    // The lay-down (exclusive: the first write promotes to striped).
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &image, 0).errno());
    try testing.expectEqual(@as(u64, 8192), (try h.getattr(f)).size);
    // The admission's probe: the plane's exact snapshot of `f` — striped
    // on a passthrough set, claimed size as published.
    const Probe = struct {
        var size: u64 = 0;
        var exact: bool = true;
        fn probe(_: ?*anyopaque, _: u64, _: u64, end: u64) ?op_guard.SharedProbe {
            return .{ .size_floor = size, .meta_size = size, .block_size = layout.DEFAULT_CHUNK, .range_fully_mapped = null, .narrow = end <= size, .striped_passthrough = exact };
        }
    };
    Probe.size = 8192;
    h.d.probe = .{ .ctx = null, .probe_fn = &Probe.probe };
    const snap0 = fuse_write_shared_snapshot.load();
    const parked0 = fuse_write_times_parked.load();
    const mtime0 = (try h.getattr(f)).mtime;
    const reads0 = h.store.reads;
    const locks0 = h.data.base.layout_locks_taken;
    const writes0 = h.data.writes.items.len;
    // 1. Shared, exact: no KV read, no layout lock, the data landed under
    //    the snapshot's size, the stamp parked, the size unchanged.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 4096, image[0..512], 0).errno());
    try testing.expectEqual(reads0, h.store.reads);
    try testing.expectEqual(locks0, h.data.base.layout_locks_taken);
    try testing.expectEqual(snap0 + 1, fuse_write_shared_snapshot.load());
    try testing.expectEqual(parked0 + 1, fuse_write_times_parked.load());
    try testing.expectEqual(writes0 + 1, h.data.writes.items.len);
    try testing.expectEqual(@as(u64, 8192), h.data.writes.items[writes0].view_size);
    try testing.expectEqual(@as(u64, 4096), h.data.writes.items[writes0].offset);
    const after = try h.getattr(f);
    try testing.expectEqual(@as(u64, 8192), after.size);
    try testing.expect(after.mtime >= mtime0);
    // 2. An extending write (exclusive: the probe says not narrow) parks
    //    its claim through the record path.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 8192, image[0..4096], 0).errno());
    try testing.expectEqual(snap0 + 1, fuse_write_shared_snapshot.load());
    try testing.expect(h.store.reads > reads0);
    try testing.expectEqual(@as(u64, 12288), (try h.getattr(f)).size);
    // 3. A Shared write beside the parked claim leaves it standing (the
    //    max law): the size the readers see is the claim's.
    Probe.size = 12288;
    const reads1 = h.store.reads;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image[0..4096], 0).errno());
    try testing.expectEqual(snap0 + 2, fuse_write_shared_snapshot.load());
    try testing.expectEqual(reads1, h.store.reads);
    try testing.expectEqual(@as(u64, 12288), (try h.getattr(f)).size);
    // 4. A KILLPRIV write keeps the record RMW.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image[0..4096], abi.FUSE_WRITE_KILL_SUIDGID).errno());
    try testing.expectEqual(snap0 + 2, fuse_write_shared_snapshot.load());
    try testing.expect(h.store.reads > reads1);
    // 5. A snapshot that is not exact (a transformed set's row) re-derives.
    Probe.exact = false;
    const reads2 = h.store.reads;
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image[0..4096], 0).errno());
    try testing.expectEqual(snap0 + 2, fuse_write_shared_snapshot.load());
    try testing.expect(h.store.reads > reads2);
    h.release(f);
}

test "FUSE_SYNCFS is a per-file fsync for the whole mount: every parked stamp journaled in ONE Δ entry BEFORE the plane's drain, the plane's mount-wide drain once, the store-wide meta barrier AFTER it; counted, its phases exact-sum; a volume-less set journals and barriers alone" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    var files: [2]u64 = undefined;
    for (&files, [_][]const u8{ "s0", "s1" }) |*f, name| {
        f.* = try h.create(1, name, 0o644);
        try testing.expectEqual(@as(?linux.E, null), h.write(f.*, 0, image, 0).errno());
    }
    awaitCoarseTickAfter((try h.fs.readInodeStored(try H.Fs.localOf(files[1]))).?.mtime);
    var sector: [512]u8 = @splat('s');
    for (files) |f| try testing.expectEqual(@as(?linux.E, null), h.write(f, 512, &sector, 0).errno());
    // Two write stamps and the root's (the creates' park, §AV): one entry.
    try testing.expectEqual(@as(u64, 3), h.fs.pending.len());
    const commits0 = h.store.commits;
    const fsyncs0 = h.store.fsyncs;
    const calls0 = fuse_syncfs.load();
    const total0 = fuse_syncfs_phase_ns.total.snapshot();
    var legs0: [fsync_mod.SyncfsPhase.legs]counters.LatencyHistogram.Snapshot = undefined;
    inline for (@typeInfo(fsync_mod.SyncfsPhase).@"enum".field_names[0..fsync_mod.SyncfsPhase.legs], 0..) |name, i| legs0[i] = @field(fuse_syncfs_phase_ns, name).snapshot();
    try testing.expectEqual(@as(?linux.E, null), h.call(.syncfs, 1).errno());
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(@as(u32, 1), h.data.syncfs_calls);
    try testing.expectEqual(commits0 + 1, h.data.commits_at_syncfs);
    try testing.expectEqual(fsyncs0, h.data.fsyncs_at_syncfs);
    try testing.expectEqual(fsyncs0 + 1, h.store.fsyncs);
    for (files) |f| {
        const a = try h.getattr(f);
        try testing.expectEqual(a.mtime * std.time.ns_per_s + a.mtimensec, (try h.fs.readInodeStored(try H.Fs.localOf(f))).?.mtime);
    }
    try testing.expectEqual(calls0 + 1, fuse_syncfs.load());
    const total1 = fuse_syncfs_phase_ns.total.snapshot();
    try testing.expectEqual(total0.count + 1, total1.count);
    var legs_sum: u64 = 0;
    inline for (@typeInfo(fsync_mod.SyncfsPhase).@"enum".field_names[0..fsync_mod.SyncfsPhase.legs], 0..) |name, i| {
        const now = @field(fuse_syncfs_phase_ns, name).snapshot();
        try testing.expectEqual(legs0[i].count + 1, now.count);
        legs_sum += now.sum_ns - legs0[i].sum_ns;
    }
    try testing.expectEqual(total1.sum_ns - total0.sum_ns, legs_sum);
    for (files) |f| h.release(f);
    // A volume-less set: the stamps and the barrier, nothing else.
    var m: HarnessOf(NoData) = undefined;
    try m.init();
    defer m.deinit();
    const mf = try m.create(1, "m", 0o644);
    const mfsyncs0 = m.store.fsyncs;
    try testing.expectEqual(@as(?linux.E, null), m.call(.syncfs, 1).errno());
    try testing.expectEqual(mfsyncs0 + 1, m.store.fsyncs);
    m.release(mf);
}

test "the bring-up probe's FUSE_SYNCFS is a whole syncfs counted apart: fuse_syncfs_probes +1 and fuse_syncfs unchanged, the plane's drain and the store's barrier ran; the verdict publishes fuse_syncfs_reaches, and one that contradicts INIT's FUSE_HAS_SYNCFS negotiation is loud (a promised syncfs that never arrived is an error)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const calls0 = fuse_syncfs.load();
    const probes0 = fuse_syncfs_probes.load();
    const fsyncs0 = h.store.fsyncs;
    h.d.armSyncfsProbe();
    try testing.expectEqual(@as(?linux.E, null), h.call(.syncfs, 1).errno());
    try testing.expect(h.d.endSyncfsProbe());
    try testing.expectEqual(calls0, fuse_syncfs.load());
    try testing.expectEqual(probes0 + 1, fuse_syncfs_probes.load());
    try testing.expectEqual(@as(u32, 1), h.data.syncfs_calls);
    try testing.expectEqual(fsyncs0 + 1, h.store.fsyncs);
    // An application's syncfs after the probe ended is counted as one.
    try testing.expectEqual(@as(?linux.E, null), h.call(.syncfs, 1).errno());
    try testing.expectEqual(calls0 + 1, fuse_syncfs.load());
    try testing.expectEqual(probes0 + 1, fuse_syncfs_probes.load());
    // The verdict beside the negotiation: agreement is silent either way.
    const armed0 = fuse_syncfs_armed.load();
    defer fuse_syncfs_armed.set(armed0);
    fuse_syncfs_armed.set(1);
    publishSyncfsProbe(true);
    try testing.expectEqual(@as(u64, 1), fuse_syncfs_reaches.load());
    fuse_syncfs_armed.set(0);
    publishSyncfsProbe(false);
    try testing.expectEqual(@as(u64, 0), fuse_syncfs_reaches.load());
    // Negotiated, never arrived: the kernel broke its INIT contract.
    fuse_syncfs_armed.set(1);
    log.testing.expectErrorLogs(1);
    publishSyncfsProbe(false);
    try log.testing.expectAllFired();
    try testing.expectEqual(@as(u64, 0), fuse_syncfs_reaches.load());
}

test "the handover's step 0 (rung 10 item 4): drainPendingTimesOfSlot commits the parked stamps of ONE routing slot in one Δ entry — the stored records of that slot carry their served mtimes, another slot's stamp stays parked for the cadence, a slot with nothing to refine commits nothing; the binding is the plane's TimesDrain seam" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image: []u8 = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'I');
    // Four striped files (the RAM store mints every ino on slot 0).
    var files: [4]u64 = undefined;
    var names: [4][2]u8 = undefined;
    for (&files, &names, 0..) |*f, *nm, i| {
        nm.* = .{ 'h', @intCast('0' + i) };
        f.* = try h.create(1, nm, 0o644);
        try testing.expectEqual(@as(?linux.E, null), h.write(f.*, 0, image, 0).errno());
        try testing.expectEqual(@as(u16, 0), route_table.slotOf(f.*));
    }
    // The overwrites start on a tick past EVERY stored stamp (the four
    // first writes may straddle a tick): the last-written file's is the max.
    const stored_before = (try h.fs.readInodeStored(try H.Fs.localOf(files[3]))).?;
    awaitCoarseTickAfter(stored_before.mtime);
    var sector: [512]u8 = @splat('s');
    for (files) |f| try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &sector, 0).errno());
    // A stamp parked on another slot's keyspace (guest slot 5): the drain
    // of slot 0 must leave it.
    const foreign = key.guestLocalIno(5, 77);
    const stamp: u64 = @bitCast(clock.realtimeCoarseNs());
    try testing.expect(try h.fs.pending.park(foreign, stamp, stamp) == .parked);
    // Four write stamps, the root's (the creates' park, §AV) and the
    // foreign one.
    try testing.expectEqual(@as(u64, 6), h.fs.pending.len());
    const commits0 = h.store.commits;
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    // Slot 0: ONE commit carrying the five Δs; the foreign stamp stays.
    const served = try h.getattr(files[1]);
    try testing.expectEqual(@as(u64, 5), try h.fs.drainPendingTimesOfSlot(&ctx, 0));
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(@as(u64, 1), h.fs.pending.len());
    try testing.expect(h.fs.pending.parked(foreign) != null);
    const l1 = try H.Fs.localOf(files[1]);
    try testing.expect(h.fs.pending.parked(l1) == null);
    try testing.expectEqual(served.mtime * std.time.ns_per_s + served.mtimensec, (try h.fs.readInodeStored(l1)).?.mtime);
    // Slot 0 again: nothing parked, no commit.
    try testing.expectEqual(@as(u64, 0), try h.fs.drainPendingTimesOfSlot(&ctx, 0));
    try testing.expectEqual(commits0 + 1, h.store.commits);
    // Slot 5 through the seam the plane binds (its own op context): the
    // stamp names no stored record — nothing to refine, no commit, the
    // park retired.
    try testing.expectEqual(@as(u64, 0), H.Fs.timesDrainSeam(&h.fs, 5));
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    // The seam over a slot with work: the count it answers is the drain's.
    // (Past files[2]'s OWN stored mtime: the four writes above can span coarse
    // ticks, and a rewrite inside the tick files[2] already holds parks nothing —
    // waiting on files[1]'s served stamp failed this on a loaded kamrui.)
    awaitCoarseTickAfter((try h.fs.readInodeStored(try H.Fs.localOf(files[2]))).?.mtime);
    try testing.expectEqual(@as(?linux.E, null), h.write(files[2], 0, &sector, 0).errno());
    try testing.expectEqual(@as(u64, 1), H.Fs.timesDrainSeam(&h.fs, 0));
    try testing.expectEqual(commits0 + 2, h.store.commits);
    for (files) |f| h.release(f);
}

test "handover data safety: drainPendingTimesOfSlot flushes size-neutral write custody (not only size claims) and barriers it before the slot releases, while isSlotDataClean rejects active writes, dirty custody, and parked size claims until drained" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    const local = try H.Fs.localOf(f);
    // Clean initially.
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 0));
    // Active local write in flight: isSlotDataClean returns false, and Step 0
    // skips flushing custody while the writer is active.
    h.data.custody_of = local;
    var gate = try H.Fs.SlotWriteGate.enter(&h.fs, f);
    try testing.expect(!H.Fs.slotDataCleanSeam(&h.fs, 0));
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 5));
    _ = H.Fs.timesDrainSeam(&h.fs, 0);
    try testing.expectEqual(@as(?u64, local), h.data.custody_of);
    gate.release();
    // Writer exited, dirty size-neutral custody remains (`claimOf == 0`):
    // still NOT clean until Step 0 drains and barriers it.
    try testing.expectEqual(@as(u64, 0), h.fs.pending.claimOf(local));
    try testing.expect(!H.Fs.slotDataCleanSeam(&h.fs, 0));
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 5));
    const barriers0 = h.data.data_barriers;
    _ = H.Fs.timesDrainSeam(&h.fs, 0);
    try testing.expectEqual(@as(?u64, null), h.data.custody_of);
    try testing.expect(h.data.data_barriers > barriers0);
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 0));
    // Un-journaled size claim in PendingTimes: NOT clean until drained.
    _ = try h.fs.pending.parkClaim(local, .{ .size = 4096 });
    try testing.expect(!H.Fs.slotDataCleanSeam(&h.fs, 0));
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 5));
    _ = H.Fs.timesDrainSeam(&h.fs, 0);
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 0));
    h.release(f);
}

/// The coarse clock (`now`) past `stamp`: the stamps a test compares must
/// sit on different ticks (4 ms on the venue; the macOS clock is fine).
fn awaitCoarseTickAfter(stamp: u64) void {
    while (!economy.laterThan(@bitCast(clock.realtimeCoarseNs()), stamp)) std.atomic.spinLoopHint();
}

test "the sync law (charter §6.4; fstests generic/703): a WRITE whose open flags carry O_DSYNC runs the fsync ladder before its ack — the ino's write custody lands (the plane's fsync), the parked stamp journals behind the store's barrier — as a datasync; O_SYNC as a full sync; a plain write leaves its custody to the timer; a zero-length sync write syncs nothing (red: the kernel's direct-IO path sends no FUSE_FSYNC behind a dsync write, and an acked O_DSYNC io_uring write sat in RAM until the write-back timer)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    const local = try H.Fs.localOf(f);
    const big: [8192]u8 = @splat('S');
    // Striped (past the inline bound); the write-back custody armed.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    h.data.custody_of = local;
    const fsyncs0 = h.store.fsyncs;
    const synced0 = fuse_write_sync_fsyncs.load();
    // A plain write: the custody stays (the timer's).
    try testing.expectEqual(@as(?linux.E, null), h.write(f, big.len, &big, 0).errno());
    try testing.expectEqual(@as(?u64, local), h.data.custody_of);
    try testing.expectEqual(synced0, fuse_write_sync_fsyncs.load());
    // O_DSYNC: the plane's fsync landed the custody, the store barriered.
    const dsync: u32 = @bitCast(linux.O{ .DSYNC = true });
    try testing.expectEqual(@as(?linux.E, null), h.writeFlags(f, 2 * big.len, &big, 0, dsync).errno());
    try testing.expectEqual(@as(?u64, null), h.data.custody_of);
    try testing.expectEqual(synced0 + 1, fuse_write_sync_fsyncs.load());
    try testing.expect(h.store.fsyncs > fsyncs0);
    // O_SYNC (the kernel ORs both bits): the same ladder.
    h.data.custody_of = local;
    const osync: u32 = @bitCast(linux.O{ .DSYNC = true, .SYNC = true });
    try testing.expectEqual(@as(?linux.E, null), h.writeFlags(f, 3 * big.len, &big, 0, osync).errno());
    try testing.expectEqual(@as(?u64, null), h.data.custody_of);
    try testing.expectEqual(synced0 + 2, fuse_write_sync_fsyncs.load());
    // A zero-length sync write syncs nothing.
    h.data.custody_of = local;
    try testing.expectEqual(@as(?linux.E, null), h.writeFlags(f, 4 * big.len, &.{}, 0, dsync).errno());
    try testing.expectEqual(@as(?u64, local), h.data.custody_of);
    try testing.expectEqual(synced0 + 2, fuse_write_sync_fsyncs.load());
    h.release(f);
}

test "fallocate (charter §6.6) — the mode law and the inline arms on a volume-less set: a zero length is EINVAL, an unknown bit, PUNCH without KEEP_SIZE and PUNCH with ZERO are EOPNOTSUPP, COLLAPSE with any other bit is EINVAL, a directory EISDIR; mode 0 inside the inline bound reserves nothing and extends the size with mtime/ctime, KEEP_SIZE there changes nothing (no stamp); past the bound EFBIG (the set's largest file); PUNCH zeroes the record's bytes and keeps the size; ZERO_RANGE past EOF extends" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    const d = try h.mkdir(1, "d");
    const KEEP = Harness.Fs.FALLOC.KEEP_SIZE;
    const PUNCH = Harness.Fs.FALLOC.PUNCH_HOLE;
    const ZERO = Harness.Fs.FALLOC.ZERO_RANGE;
    const COLLAPSE = Harness.Fs.FALLOC.COLLAPSE_RANGE;
    // The mode law.
    try testing.expectEqual(@as(?linux.E, .INVAL), h.fallocate(f, 0, 0, 0));
    try testing.expectEqual(@as(?linux.E, .OPNOTSUPP), h.fallocate(f, 0x80, 0, 10));
    try testing.expectEqual(@as(?linux.E, .OPNOTSUPP), h.fallocate(f, Harness.Fs.FALLOC.NO_HIDE_STALE, 0, 10));
    try testing.expectEqual(@as(?linux.E, .OPNOTSUPP), h.fallocate(f, PUNCH, 0, 10));
    try testing.expectEqual(@as(?linux.E, .OPNOTSUPP), h.fallocate(f, PUNCH | KEEP | ZERO, 0, 10));
    try testing.expectEqual(@as(?linux.E, .INVAL), h.fallocate(f, COLLAPSE | KEEP, 0, 10));
    try testing.expectEqual(@as(?linux.E, .ISDIR), h.fallocate(d, 0, 0, 10));
    // mode 0 inside the inline bound: the size rises, the stamps move.
    const a0 = try h.getattr(f);
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, 0, 0, 1000));
    const a1 = try h.getattr(f);
    try testing.expectEqual(@as(u64, 1000), a1.size);
    try testing.expect(a1.mtime > a0.mtime or (a1.mtime == a0.mtime and a1.mtimensec >= a0.mtimensec));
    // KEEP_SIZE inside the bound: nothing to reserve, nothing changes.
    const commits = h.store.commits;
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, KEEP, 0, 2000));
    try testing.expectEqual(commits, h.store.commits);
    try testing.expectEqual(@as(u64, 1000), (try h.getattr(f)).size);
    // Past the bound on a volume-less set: EFBIG (as a write is), counted.
    const refused0 = fuse_write_no_data_volume_refused.load();
    try testing.expectEqual(@as(?linux.E, .FBIG), h.fallocate(f, 0, 0, h.fs.inline_max + 1));
    try testing.expectEqual(refused0 + 1, fuse_write_no_data_volume_refused.load());
    // PUNCH_HOLE on an inline file: the bytes in range read zeros, the
    // size stands, the rest is intact.
    const payload: [600]u8 = @splat('P');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &payload, 0).errno());
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, PUNCH | KEEP, 100, 200));
    const r = h.read(f, 0, 1000);
    try testing.expectEqual(@as(usize, 1000), r.body.len);
    try testing.expect(std.mem.allEqual(u8, r.body[0..100], 'P'));
    try testing.expect(std.mem.allEqual(u8, r.body[100..300], 0));
    try testing.expect(std.mem.allEqual(u8, r.body[300..600], 'P'));
    try testing.expect(std.mem.allEqual(u8, r.body[600..1000], 0));
    try testing.expectEqual(@as(u64, 1000), (try h.getattr(f)).size);
    // ZERO_RANGE past EOF without KEEP_SIZE: the size rises to its end.
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO, 900, 300));
    try testing.expectEqual(@as(u64, 1200), (try h.getattr(f)).size);
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO | KEEP, 1100, 300));
    try testing.expectEqual(@as(u64, 1200), (try h.getattr(f)).size);
    // A shift on a volume-less set: the block grain is unreachable.
    try testing.expectEqual(@as(?linux.E, .INVAL), h.fallocate(f, COLLAPSE, 0, 100));
    // The inode-flags law is the first line (`vfs_fallocate`'s): APPEND-
    // only admits a pure preallocation alone (mode 0 and KEEP_SIZE: "we
    // can only allow pure fallocate on append only files"), IMMUTABLE
    // refuses every mode.
    h.release(f);
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_APPEND_FL, false));
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, KEEP, 0, 100));
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, 0, 0, 1300));
    try testing.expectEqual(@as(?linux.E, .PERM), h.fallocate(f, PUNCH | KEEP, 0, 100));
    try testing.expectEqual(@as(?linux.E, .PERM), h.fallocate(f, ZERO | KEEP, 0, 100));
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_IMMUTABLE_FL, false));
    try testing.expectEqual(@as(?linux.E, .PERM), h.fallocate(f, KEEP, 0, 100));
    try testing.expectEqual(@as(?linux.E, .PERM), h.fallocate(f, PUNCH | KEEP, 0, 100));
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, 0, false));
}

test "a PUNCH/ZERO edge carries the file's size as it stands AFTER the settle (fsx on generic/127: zeros where data was written): a striped file whose acked writes hold a parked size claim past the durable size — the settle (the times drain racing it) journals the claim and retires it — zeroes an edge past the durable size with a write that names the claimed size, never the stale probe's (a write naming a size below its offset runs the extension law and zeroes [durable size, edge) of real data)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const PUNCH = H.Fs.FALLOC.PUNCH_HOLE;
    const KEEP = H.Fs.FALLOC.KEEP_SIZE;
    const f = try h.create(1, "f", 0o644);
    const local = try H.Fs.localOf(f);
    // Striped at 8 KiB durable; the acked writes' claim says 100 000.
    const big: [8192]u8 = @splat('X');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &big, 0).errno());
    h.data.setBound(local, 0, .written);
    _ = try h.fs.pending.parkClaim(local, .{ .mtime = 5, .ctime = 5, .size = 100_000 });
    try testing.expectEqual(@as(u64, 100_000), h.fs.pending.claimOf(local));
    try testing.expectEqual(@as(u64, 100_000), (try h.getattr(f)).size);
    // The settle journals the claim as the drain would: the record's size
    // becomes 100 000 and the parked claim retires.
    const DrainOf = struct {
        var hp: *H = undefined;
        var ino: u64 = 0;
        fn run(_: *anyopaque) void {
            var v = hp.fs.readInode(ino) catch unreachable;
            v.size = 100_000;
            hp.store.upsert(key.TREE_INODES, &key.inodeKey(ino), &v.encode()) catch unreachable;
            const cur = hp.fs.pending.parked(ino) orelse unreachable;
            std.debug.assert(hp.fs.pending.retireIfStill(ino, cur));
        }
    };
    DrainOf.hp = &h;
    DrainOf.ino = local;
    h.data.on_flush = .{ .ctx = &h, .call = &DrainOf.run };
    const writes0 = h.data.writes.items.len;
    // PUNCH [90 000, 95 000): an edge inside block 0, past the durable 8 KiB.
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, PUNCH | KEEP, 90_000, 5_000));
    try testing.expectEqual(writes0 + 1, h.data.writes.items.len);
    try testing.expectEqual(@as(u64, 90_000), h.data.writes.items[writes0].offset);
    try testing.expectEqual(@as(u64, 5_000), h.data.writes.items[writes0].len);
    try testing.expectEqual(@as(u64, 100_000), h.data.writes.items[writes0].view_size);
    try testing.expectEqual(@as(u64, 100_000), (try h.getattr(f)).size);
    h.data.on_flush = null;
    h.release(f);
}

test "fallocate (charter §6.6) — the striped arms through the plane's face: allocate reserves every block of the range (KEEP_SIZE: the size stands; without it the size rises through the truncate-up path with the extension law), an inline file past its bound promotes first; PUNCH settles the custody, zeroes a partial edge inside a WRITTEN block only (a hole or a reservation reads zeros already) and frees the whole blocks; ZERO_RANGE zeroes the edges and flips/reserves the whole blocks without freeing; COLLAPSE/INSERT need block alignment, shift the map after the custody landed and move the size; a shift the plane refuses is EOPNOTSUPP with the size standing; a refused reservation is ENOSPC" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const bs = layout.DEFAULT_CHUNK;
    const KEEP = H.Fs.FALLOC.KEEP_SIZE;
    const PUNCH = H.Fs.FALLOC.PUNCH_HOLE;
    const ZERO = H.Fs.FALLOC.ZERO_RANGE;
    const COLLAPSE = H.Fs.FALLOC.COLLAPSE_RANGE;
    const INSERT = H.Fs.FALLOC.INSERT_RANGE;
    const f = try h.create(1, "f", 0o644);
    const local = try H.Fs.localOf(f);
    // 1. allocate KEEP_SIZE on a fresh (inline, empty) file past the bound:
    //    the file promotes (an empty striped map) and blocks 0..2 reserve;
    //    the size stays 0; a reservation stamps the times.
    const prom0 = fuse_fallocate_promotions.load();
    const a0 = try h.getattr(f);
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, KEEP, 0, 3 * bs));
    try testing.expectEqual(prom0 + 1, fuse_fallocate_promotions.load());
    try testing.expectEqual(@as(usize, 1), h.data.reservations.items.len);
    try testing.expectEqual(SettlingData.Fallocated{ .ino = local, .first = 0, .last = 2, .zeroing = false }, h.data.reservations.items[0]);
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).size);
    {
        const rec = try h.fs.readLayout(local);
        defer h.fs.freeLayout(rec);
        try testing.expectEqual(layout.Kind.striped, rec.?.layout.kind);
    }
    try testing.expectEqual(SettlingData.Bound.reserved, h.data.boundAt(local, 2));
    const a1 = try h.getattr(f);
    try testing.expect(a1.ctime > a0.ctime or (a1.ctime == a0.ctime and a1.ctimensec >= a0.ctimensec));
    // An idempotent re-reservation changes nothing and commits nothing.
    const commits = h.store.commits;
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, KEEP, 0, 3 * bs));
    try testing.expectEqual(commits, h.store.commits);
    // 2. allocate without KEEP_SIZE: blocks 3..4 reserve and the size rises
    //    to the end through the truncate-up path (the extension law asked
    //    over [0, end) — nothing mapped at EOF, so it writes nothing).
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, 0, 3 * bs + 10, 2 * bs));
    try testing.expectEqual(@as(usize, 3), h.data.reservations.items.len); // the idempotent ask was asked too
    try testing.expectEqual(SettlingData.Fallocated{ .ino = local, .first = 3, .last = 5, .zeroing = false }, h.data.reservations.items[2]);
    try testing.expectEqual(@as(u64, 5 * bs + 10), (try h.getattr(f)).size);
    try testing.expectEqual(@as(u64, 0), h.data.extension.?.old_size);
    try testing.expectEqual(@as(u64, 5 * bs + 10), h.data.extension.?.new_size);
    // 3. PUNCH_HOLE over [bs + 100, 4 bs + 100): blocks 1 and 2 written, 3
    //    reserved, 4 a hole — the custody settles, the head edge inside
    //    block 1 is zeroed through the write admission, the tail edge in
    //    block 4 (a hole) is not, blocks 2..3 are punched (2 freed), the
    //    size stands.
    h.data.setBound(local, 0, .written);
    h.data.setBound(local, 1, .written);
    h.data.setBound(local, 2, .written);
    h.data.setBound(local, 4, .hole);
    const flushes0 = h.data.flushes;
    const writes0 = h.data.writes.items.len;
    const punched0 = fuse_fallocate_blocks_punched.load();
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, PUNCH | KEEP, bs + 100, 3 * bs));
    try testing.expectEqual(flushes0 + 1, h.data.flushes);
    try testing.expectEqual(writes0 + 1, h.data.writes.items.len);
    try testing.expectEqual(@as(u64, bs + 100), h.data.writes.items[writes0].offset);
    try testing.expectEqual(@as(u64, bs - 100), h.data.writes.items[writes0].len);
    try testing.expectEqual(@as(usize, 1), h.data.punches.items.len);
    try testing.expectEqual(SettlingData.Punched{ .ino = local, .first = 2, .last = 3 }, h.data.punches.items[0]);
    try testing.expectEqual(punched0 + 2, fuse_fallocate_blocks_punched.load());
    try testing.expectEqual(SettlingData.Bound.hole, h.data.boundAt(local, 2));
    try testing.expectEqual(SettlingData.Bound.hole, h.data.boundAt(local, 3));
    try testing.expectEqual(@as(u64, 5 * bs + 10), (try h.getattr(f)).size);
    // A punch past EOF touches nothing.
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, PUNCH | KEEP, 10 * bs, bs));
    try testing.expectEqual(@as(usize, 1), h.data.punches.items.len);
    // 4. ZERO_RANGE | KEEP_SIZE over [100, 2 bs + 100): the head edge in
    //    block 0 zeroed, block 1 flipped (zeroing), block 2 (a hole after
    //    the punch) reserved, the tail edge in block 2 — a reservation now
    //    — written nothing; the size stands.
    const writes1 = h.data.writes.items.len;
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO | KEEP, 100, 2 * bs));
    try testing.expectEqual(writes1 + 1, h.data.writes.items.len);
    try testing.expectEqual(@as(u64, 100), h.data.writes.items[writes1].offset);
    try testing.expectEqual(@as(u64, bs - 100), h.data.writes.items[writes1].len);
    try testing.expectEqual(@as(usize, 4), h.data.reservations.items.len);
    try testing.expectEqual(SettlingData.Fallocated{ .ino = local, .first = 1, .last = 1, .zeroing = true }, h.data.reservations.items[3]);
    try testing.expectEqual(SettlingData.Bound.reserved, h.data.boundAt(local, 1));
    try testing.expectEqual(@as(u64, 5 * bs + 10), (try h.getattr(f)).size);
    // ZERO_RANGE without KEEP_SIZE past EOF: the whole blocks reserve, the size rises.
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO, 5 * bs, 2 * bs));
    try testing.expectEqual(SettlingData.Fallocated{ .ino = local, .first = 5, .last = 6, .zeroing = true }, h.data.reservations.items[4]);
    try testing.expectEqual(@as(u64, 7 * bs), (try h.getattr(f)).size);
    // A ZERO_RANGE inside ONE block ([100, 300) of the written block 0, and
    // [bs + 100, 2 bs) of block 1): an edge write each, NO whole block
    // flipped — the block's other bytes are the file's.
    const writes2 = h.data.writes.items.len;
    const res2 = h.data.reservations.items.len;
    h.data.setBound(local, 1, .written);
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO | KEEP, 100, 200));
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO | KEEP, bs + 100, bs - 100));
    try testing.expectEqual(writes2 + 2, h.data.writes.items.len);
    try testing.expectEqual(@as(u64, 200), h.data.writes.items[writes2].len);
    try testing.expectEqual(@as(u64, bs - 100), h.data.writes.items[writes2 + 1].len);
    try testing.expectEqual(res2, h.data.reservations.items.len);
    try testing.expectEqual(SettlingData.Bound.written, h.data.boundAt(local, 1));
    // 5. COLLAPSE / INSERT: the block grain, the custody landed and
    //    barriered, the shift, the size.
    try testing.expectEqual(@as(?linux.E, .INVAL), h.fallocate(f, COLLAPSE, 100, bs));
    try testing.expectEqual(@as(?linux.E, .INVAL), h.fallocate(f, COLLAPSE, bs, 100));
    try testing.expectEqual(@as(?linux.E, .INVAL), h.fallocate(f, COLLAPSE, 6 * bs, bs)); // reaches EOF
    try testing.expectEqual(@as(?linux.E, .INVAL), h.fallocate(f, INSERT, 7 * bs, bs)); // at EOF
    const flushes1 = h.data.flushes;
    const barriers0 = h.data.data_barriers;
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, COLLAPSE, bs, 2 * bs));
    try testing.expectEqual(flushes1 + 1, h.data.flushes);
    try testing.expectEqual(barriers0 + 1, h.data.data_barriers);
    try testing.expectEqual(@as(usize, 1), h.data.shifts.items.len);
    try testing.expectEqual(SettlingData.Shift{ .at = 1, .blocks = 2, .dir = .collapse }, h.data.shifts.items[0].s);
    try testing.expectEqual(@as(u64, 5 * bs), (try h.getattr(f)).size);
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, INSERT, 0, bs));
    try testing.expectEqual(SettlingData.Shift{ .at = 0, .blocks = 1, .dir = .insert }, h.data.shifts.items[1].s);
    try testing.expectEqual(@as(u64, 6 * bs), (try h.getattr(f)).size);
    // A shift the plane refuses: EOPNOTSUPP, counted, the size standing.
    h.data.shift_unsupported = true;
    const ref0 = fuse_fallocate_shift_refusals.load();
    try testing.expectEqual(@as(?linux.E, .OPNOTSUPP), h.fallocate(f, COLLAPSE, bs, bs));
    try testing.expectEqual(ref0 + 1, fuse_fallocate_shift_refusals.load());
    try testing.expectEqual(@as(u64, 6 * bs), (try h.getattr(f)).size);
    h.data.shift_unsupported = false;
    // 6. A reservation the store cannot cover: ENOSPC, the size standing.
    h.data.reserve_refuse = error.NoSpaceLeft;
    try testing.expectEqual(@as(?linux.E, .NOSPC), h.fallocate(f, 0, 20 * bs, bs));
    try testing.expectEqual(@as(u64, 6 * bs), (try h.getattr(f)).size);
    h.data.reserve_refuse = null;
    // The u32 block ceiling: EFBIG, counted.
    const u32_0 = fuse_write_u32_index_refused.load();
    try testing.expectEqual(@as(?linux.E, .FBIG), h.fallocate(f, KEEP, bs * @as(u64, std.math.maxInt(u32)), bs));
    try testing.expectEqual(u32_0 + 1, fuse_write_u32_index_refused.load());
    h.release(f);
}

test "RangeTiling: every in-bounds PUNCH/ZERO range is tiled exactly once by its head edge, its whole blocks and its tail edge — each edge a partial block (never a whole one, never two blocks), the whole blocks whole — for every `[off, upto)` over five blocks of 8 and of 1 (the unit block has no edges)" {
    for ([_]u64{ 8, 1 }) |bs| {
        var off: u64 = 0;
        while (off < 5 * bs) : (off += 1) {
            var upto = off + 1;
            while (upto <= 5 * bs) : (upto += 1) {
                const p = RangeTiling.of(off, upto, bs);
                var hits: [40]u8 = @splat(0);
                for ([_]?RangeTiling.Span{ p.head, p.tail }) |edge| if (edge) |e| {
                    try testing.expect(e.from < e.to);
                    try testing.expectEqual(e.from / bs, (e.to - 1) / bs);
                    try testing.expect(e.to - e.from < bs);
                    for (e.from..e.to) |i| hits[i] += 1;
                };
                for (p.first_whole..p.end_whole) |b| for (b * bs..(b + 1) * bs) |i| {
                    hits[i] += 1;
                };
                for (hits, 0..) |n, i| try testing.expectEqual(@as(u8, @intFromBool(i >= off and i < upto)), n);
            }
        }
    }
}

test "fallocate (charter §6.6; fstests generic/695) — a PUNCH/ZERO range that STARTS on a block boundary and ends inside that block is the block's partial edge: `fpunch 8M 2M` and `fzero 8M 2M` on 4 MiB blocks zero [8M, 10M) through the write admission (red: the head edge needs an unaligned start, the tail edge a later block than the start's, no whole block fits — the call answered 0 with the bytes standing, and generic/695 read 0xab back at [8M, 10M) after its fsync and power cut); the range ending ON a later boundary is a head edge alone, and one from an unaligned start into a later block's middle is a head edge, the whole blocks and a tail edge" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const bs = layout.DEFAULT_CHUNK;
    const KEEP = H.Fs.FALLOC.KEEP_SIZE;
    const PUNCH = H.Fs.FALLOC.PUNCH_HOLE;
    const ZERO = H.Fs.FALLOC.ZERO_RANGE;
    const f = try h.create(1, "f", 0o644);
    const local = try H.Fs.localOf(f);
    // generic/695's file: three blocks, every one written, sized 3 bs.
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, 0, 0, 3 * bs));
    for (0..3) |b| h.data.setBound(local, @intCast(b), .written);
    const w0 = h.data.writes.items.len;
    const res0 = h.data.reservations.items.len;
    // `fpunch 2M 2M` (a head edge ending on the boundary), then `fpunch 8M 2M`.
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, PUNCH | KEEP, bs / 2, bs / 2));
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, PUNCH | KEEP, 2 * bs, bs / 2));
    // `fzero 4M 2M` and, without KEEP_SIZE inside the size, `fzero 8M 1M`.
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO | KEEP, bs, bs / 2));
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, ZERO, 2 * bs, bs / 4));
    const want = [_]struct { offset: u64, len: u64 }{
        .{ .offset = bs / 2, .len = bs / 2 },
        .{ .offset = 2 * bs, .len = bs / 2 },
        .{ .offset = bs, .len = bs / 2 },
        .{ .offset = 2 * bs, .len = bs / 4 },
    };
    try testing.expectEqual(w0 + want.len, h.data.writes.items.len);
    for (want, h.data.writes.items[w0..]) |w, got| {
        try testing.expectEqual(w.offset, got.offset);
        try testing.expectEqual(w.len, got.len);
        try testing.expectEqual(3 * bs, got.view_size);
    }
    // Nothing whole inside any of them: no punch, no flip, the size stands.
    try testing.expectEqual(@as(usize, 0), h.data.punches.items.len);
    try testing.expectEqual(res0, h.data.reservations.items.len);
    try testing.expectEqual(@as(u64, 3 * bs), (try h.getattr(f)).size);
    // [100, 2 bs + 100): the head [100, bs), block 1 whole, the tail [2 bs, 2 bs + 100).
    const w1 = h.data.writes.items.len;
    try testing.expectEqual(@as(?linux.E, null), h.fallocate(f, PUNCH | KEEP, 100, 2 * bs));
    try testing.expectEqual(w1 + 2, h.data.writes.items.len);
    try testing.expectEqual(@as(u64, 100), h.data.writes.items[w1].offset);
    try testing.expectEqual(@as(u64, bs - 100), h.data.writes.items[w1].len);
    try testing.expectEqual(@as(u64, 2 * bs), h.data.writes.items[w1 + 1].offset);
    try testing.expectEqual(@as(u64, 100), h.data.writes.items[w1 + 1].len);
    try testing.expectEqual(@as(usize, 1), h.data.punches.items.len);
    try testing.expectEqual(SettlingData.Punched{ .ino = local, .first = 1, .last = 1 }, h.data.punches.items[0]);
    h.release(f);
}

test "POSIX: create → write → read → stat; an overlay write grows the file; a write past the inline bound on a volume-less set is EFBIG and counted; truncate clips, empties at 0 and zero-extends" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    try testing.expect(f >= 2);
    try testing.expectEqual(@as(u32, 1), h.opens.get(f).?.count);
    const a0 = try h.getattr(f);
    try testing.expectEqual(@as(u64, 0), a0.size);
    try testing.expectEqual(@as(u32, S.IFREG | 0o644), a0.mode);
    try testing.expectEqual(@as(u32, 1), a0.nlink);
    try testing.expectEqual(@as(u32, 1000), a0.uid);
    var payload: [100]u8 = undefined;
    for (&payload, 0..) |*b, i| b.* = @intCast(i);
    const w = h.write(f, 0, &payload, 0);
    try testing.expectEqual(@as(u32, 100), (abi.decodeExact(abi.fuse_write_out, w.outBytes()) orelse return error.TestBadReply).size);
    const r = h.read(f, 0, 4096);
    try testing.expectEqualSlices(u8, &payload, r.body);
    // Overlay at 50: the file grows to 150; bytes 0..50 keep, 50..150 are the new write.
    var second: [100]u8 = @splat(0xEE);
    _ = h.write(f, 50, &second, 0);
    const a1 = try h.getattr(f);
    try testing.expectEqual(@as(u64, 150), a1.size);
    try testing.expect(a1.mtime * std.time.ns_per_s + a1.mtimensec >= a0.mtime * std.time.ns_per_s + a0.mtimensec);
    const r2 = h.read(f, 0, 4096);
    try testing.expectEqual(@as(usize, 150), r2.body.len);
    try testing.expectEqualSlices(u8, payload[0..50], r2.body[0..50]);
    try testing.expectEqualSlices(u8, &second, r2.body[50..150]);
    // A partial read inside the file and one past EOF.
    try testing.expectEqualSlices(u8, payload[10..20], h.read(f, 10, 10).body);
    try testing.expectEqual(@as(usize, 0), h.read(f, 150, 10).body.len);
    // Past the inline bound: EFBIG, counted, nothing changed.
    const refused0 = fuse_write_no_data_volume_refused.load();
    const far = h.write(f, 4000, &payload, 0);
    try testing.expectEqual(linux.E.FBIG, far.errno().?);
    try testing.expectEqual(refused0 + 1, fuse_write_no_data_volume_refused.load());
    try testing.expectEqual(@as(u64, 150), (try h.getattr(f)).size);
    // Truncate to 30: the data clips.
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    sa.size = 30;
    const t1 = try h.attr(h.setattr(f, sa));
    try testing.expectEqual(@as(u64, 30), t1.size);
    try testing.expectEqualSlices(u8, payload[0..30], h.read(f, 0, 4096).body);
    // Extend to 50 by truncate: zeros past the data.
    sa.size = 50;
    _ = h.setattr(f, sa);
    const ext = h.read(f, 0, 4096);
    try testing.expectEqual(@as(usize, 50), ext.body.len);
    try testing.expectEqualSlices(u8, payload[0..30], ext.body[0..30]);
    try testing.expect(std.mem.allEqual(u8, ext.body[30..50], 0));
    // Truncate to 0: the record carries an empty inline payload.
    sa.size = 0;
    _ = h.setattr(f, sa);
    try testing.expectEqual(@as(usize, 0), h.read(f, 0, 4096).body.len);
    const empty = (try h.fs.readLayout(try MemFs.localOf(f))).?;
    defer testing.allocator.free(empty.value);
    try testing.expectEqual(@as(usize, 0), empty.layout.data.len);
    // Truncate past the inline bound refuses.
    sa.size = 8192;
    try testing.expectEqual(linux.E.FBIG, h.setattr(f, sa).errno().?);
    h.release(f);
    try testing.expectEqual(@as(u32, 0), h.opens.get(f).?.count);
}

test "every layout-record RMW of the filesystem takes the data face's (3.7) layout lock exactly once, held across its commit (balance 0): a WRITE on the inline/staged arm (repro-port: fsstress -p 20 — a write's staged→staged publish raced the plane's promotion under (3.5)+(3.7) and overwrote the packed record, leaving its +ref durable: fsck C2/C3/C8 on every pack block), a truncate (SETATTR size, O_TRUNC) before its 4a set, a refused size included; a chmod takes none; the lock-order rail stays silent across (1) → (3.7) → (4a)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const inv0 = lock_order.lock_order_inversions.load();
    const f = try h.create(1, "f", 0o644);
    // The write: the lock around its layout read → publish → commit.
    _ = h.write(f, 0, "0123456789", 0);
    try testing.expectEqual(@as(u32, 1), h.data.layout_locks_taken);
    try testing.expectEqual(@as(u32, 0), h.data.layout_lock_held);
    // A refused write (EFBIG past the volume-less inline bound) releases too.
    var big: [4097]u8 = @splat('x');
    try testing.expectEqual(linux.E.FBIG, h.write(f, 0, &big, 0).errno().?);
    try testing.expectEqual(@as(u32, 2), h.data.layout_locks_taken);
    try testing.expectEqual(@as(u32, 0), h.data.layout_lock_held);
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    sa.size = 4;
    try testing.expectEqual(@as(u64, 4), (try h.attr(h.setattr(f, sa))).size);
    try testing.expectEqual(@as(u32, 3), h.data.layout_locks_taken);
    try testing.expectEqual(@as(u32, 0), h.data.layout_lock_held);
    // The refusal path (EFBIG past the inline bound) releases too.
    sa.size = 1 << 20;
    try testing.expectEqual(linux.E.FBIG, h.setattr(f, sa).errno().?);
    try testing.expectEqual(@as(u32, 4), h.data.layout_locks_taken);
    try testing.expectEqual(@as(u32, 0), h.data.layout_lock_held);
    // A chmod: no layout mutation, no lock.
    var sm = abi.zeroed(abi.fuse_setattr_in);
    sm.valid = abi.FATTR_MODE;
    sm.mode = 0o600;
    try testing.expectEqual(@as(u32, S.IFREG | 0o600), (try h.attr(h.setattr(f, sm))).mode);
    try testing.expectEqual(@as(u32, 4), h.data.layout_locks_taken);
    // A size the file already has (no layout mutation) still balances.
    sa.size = 4;
    _ = h.setattr(f, sa);
    try testing.expectEqual(@as(u32, 5), h.data.layout_locks_taken);
    try testing.expectEqual(@as(u32, 0), h.data.layout_lock_held);
    h.release(f);
    // O_TRUNC rides the open under the lock.
    const op = h.call(.{ .open = .{ .flags = O_TRUNC, .open_flags = 0 } }, f);
    try testing.expectEqual(@as(?linux.E, null), op.errno());
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).size);
    try testing.expectEqual(@as(u32, 6), h.data.layout_locks_taken);
    try testing.expectEqual(@as(u32, 0), h.data.layout_lock_held);
    h.release(f);
    try testing.expectEqual(inv0, lock_order.lock_order_inversions.load());
}

test "no-open through the POSIX layer (decision 0003 §AF): INIT hands the posture down; a CREATE's reply leaves the kernel its FLUSH (no FOPEN_NOFLUSH — no RELEASE comes once the connection latched) where the control arm's sets it; OPEN answers ENOSYS; the worker's probe answers a FLUSH of a file without custody (and of a virtual inode) and declines one with custody; the lane's FLUSH lands the custody through the data plane's RELEASE drain and replies OK; an O_TRUNC open's SETATTR(size 0) truncates" {
    const H = HarnessOf(SettlingData);
    var ctl: H = undefined;
    try ctl.initPosture(false);
    defer ctl.deinit();
    defer ctl.data.deinit();
    try ctl.d.initFilesystem(abi.FUSE_HANDLE_KILLPRIV_V2, 45, false, false);
    const cc = ctl.call(.{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, 1);
    const ctl_open = abi.decodeExact(abi.fuse_open_out, cc.outBytes()[@sizeOf(abi.fuse_entry_out)..]).?;
    try testing.expect(ctl_open.open_flags & abi.FOPEN_NOFLUSH != 0);

    var h: H = undefined;
    try h.initPosture(true);
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    try testing.expect(h.fs.no_open);
    const c = h.call(.{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, 1);
    try testing.expectEqual(@as(?linux.E, null), c.errno());
    const oo = abi.decodeExact(abi.fuse_open_out, c.outBytes()[@sizeOf(abi.fuse_entry_out)..]).?;
    try testing.expectEqual(@as(u32, 0), oo.open_flags & abi.FOPEN_NOFLUSH);
    try testing.expect(oo.open_flags & abi.FOPEN_KEEP_CACHE != 0);
    const f = (abi.decodePrefix(abi.fuse_entry_out, c.outBytes()) orelse return error.TestBadReply).nodeid;
    try testing.expectEqual(@as(u32, 0), h.opens.get(f).?.count);
    try testing.expectEqual(linux.E.NOSYS, h.call(.{ .open = .{ .flags = 0, .open_flags = 0 } }, f).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "hello", 0).errno());
    // No custody: the worker's probe answers; the plane is never drained.
    var out: codec.OutBuf = undefined;
    const fl = codec.Request{ .flush = .{ .fh = 0, .lock_owner = 0 } };
    const meta: lifecycle.Meta = .{ .unique = 100, .nodeid = f, .uid = 1000, .gid = 1000, .pid = 7 };
    try testing.expect(h.d.probeMeta(fl, meta, &out) != null);
    try testing.expectEqual(@as(u32, 0), h.data.write_back_drains);
    // Custody: the probe declines, the lane's FLUSH drains, then OK.
    h.data.custody_of = try H.Fs.localOf(f);
    try testing.expect(h.d.probeMeta(fl, meta, &out) == null);
    try testing.expectEqual(@as(?linux.E, null), h.call(fl, f).errno());
    try testing.expectEqual(@as(u32, 1), h.data.write_back_drains);
    try testing.expectEqual(@as(?u64, null), h.data.custody_of);
    try testing.expect(h.d.probeMeta(fl, meta, &out) != null);
    // A virtual inode's close: answered by the probe (no custody, ever);
    // a write through a write-intent open no OPEN refused is EACCES.
    var vmeta = meta;
    vmeta.nodeid = virtual_inodes.GEN_INO_FIRST;
    try testing.expect(h.d.probeMeta(fl, vmeta, &out) != null);
    try testing.expectEqual(linux.E.ACCES, h.write(virtual_inodes.GEN_INO_FIRST, 0, "x", 0).errno().?);
    // The O_TRUNC open's SETATTR(size 0): the bytes go.
    var in = abi.zeroed(abi.fuse_setattr_in);
    in.valid = abi.FATTR_SIZE;
    in.size = 0;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, in).errno());
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).size);
}

test "the write-back timer through the POSIX layer (decision 0003 §AJ): a CREATE's reply carries FOPEN_NOFLUSH in BOTH open arms (close is no durability point — no FLUSH is ever owed), the control arm's OPEN too; a FLUSH answers ENOSYS and RELEASE drains nothing; the timer's `drainAged` lands the custody through the plane and says so; a virtual inode and an ino holding nothing land nothing" {
    const H = HarnessOf(SettlingData);
    for ([_]bool{ true, false }) |no_open| {
        var h: H = undefined;
        try h.initWriteback(no_open, .timer);
        defer h.deinit();
        defer h.data.deinit();
        h.data.store = &h.store;
        try testing.expect(h.fs.writeback_timer);
        const c = h.call(.{ .create = .{ .name = "f", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, 1);
        try testing.expectEqual(@as(?linux.E, null), c.errno());
        const oo = abi.decodeExact(abi.fuse_open_out, c.outBytes()[@sizeOf(abi.fuse_entry_out)..]).?;
        try testing.expect(oo.open_flags & abi.FOPEN_NOFLUSH != 0);
        const f = (abi.decodePrefix(abi.fuse_entry_out, c.outBytes()) orelse return error.TestBadReply).nodeid;
        if (!no_open) {
            const o = h.call(.{ .open = .{ .flags = 0, .open_flags = 0 } }, f);
            try testing.expectEqual(@as(?linux.E, null), o.errno());
            try testing.expect(abi.decodeExact(abi.fuse_open_out, o.outBytes()).?.open_flags & abi.FOPEN_NOFLUSH != 0);
        }
        try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "hello", 0).errno());
        h.data.custody_of = try H.Fs.localOf(f);
        // The close: FLUSH is ENOSYS (the latch), RELEASE drains nothing.
        const fl = codec.Request{ .flush = .{ .fh = 0, .lock_owner = 0 } };
        try testing.expectEqual(linux.E.NOSYS, h.call(fl, f).errno().?);
        try testing.expectEqual(@as(?linux.E, null), h.call(.{ .release = .{ .fh = 0, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, f).errno());
        try testing.expectEqual(@as(u32, 0), h.data.write_back_drains);
        // The timer's drain lands it.
        try testing.expectEqual(open_table.Drained{ .landed = true, .kept_born_ns = null }, h.fs.drainAged(f, std.math.maxInt(u64)));
        try testing.expectEqual(@as(u32, 1), h.data.write_back_drains);
        try testing.expectEqual(@as(?u64, null), h.data.custody_of);
        try testing.expectEqual(open_table.Drained{ .landed = false, .kept_born_ns = null }, h.fs.drainAged(f, std.math.maxInt(u64)));
        try testing.expectEqual(open_table.Drained{ .landed = false, .kept_born_ns = null }, h.fs.drainAged(virtual_inodes.GEN_INO_FIRST, std.math.maxInt(u64)));
    }
}

// The level-1 taker list says "SETATTR iff size" — and the O_TRUNC open IS a
// size set (ATOMIC_O_TRUNC: the kernel sends no SETATTR). Without the
// exclusive guard the open's truncate ran beside Shared-class writes
// admitted on `end ≤ shape size`: the inode's size dropped under them and
// the data plane fired `write_shared_class_violation` (×6 across fstests
// pass 2, ×1 in a fsstress round).
test "an O_TRUNC open truncates under the level-1 EXCLUSIVE guard exactly as SETATTR-size does: a shared taker is refused while the custody settles; a plain open takes no guard" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    const lf = try H.Fs.localOf(f);
    try h.data.publishStriped(lf, 1 << 20, null, Mapping.wholeBlock(0x11, 0, 1));
    h.data.guards = &h.guards;
    h.data.guard_nodeid = f;
    // The control: SETATTR size holds the exclusive guard across the settle.
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    sa.size = 4096;
    try testing.expectEqual(@as(u64, 4096), (try h.attr(h.setattr(f, sa))).size);
    try testing.expectEqual(@as(u32, 1), h.data.flushes);
    try testing.expectEqual(@as(?bool, true), h.data.shared_refused_at_flush);
    // The O_TRUNC open: the same guard, the same exclusion.
    h.data.shared_refused_at_flush = null;
    const op = h.call(.{ .open = .{ .flags = O_TRUNC, .open_flags = 0 } }, f);
    try testing.expectEqual(@as(?linux.E, null), op.errno());
    try testing.expectEqual(@as(u32, 2), h.data.flushes);
    try testing.expectEqual(@as(?bool, true), h.data.shared_refused_at_flush);
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).size);
    h.release(f);
    // A plain open settles nothing and takes no guard: a shared taker is admitted meanwhile.
    h.data.shared_refused_at_flush = null;
    const g = h.guards.acquire(testing.io, f, .shared);
    const plain = h.call(.{ .open = .{ .flags = 0, .open_flags = 0 } }, f);
    g.release(testing.io);
    try testing.expectEqual(@as(?linux.E, null), plain.errno());
    try testing.expectEqual(@as(u32, 2), h.data.flushes);
    h.release(f);
    h.release(f);
}

test "POSIX: mkdir/readdir/rmdir — dot entries, cookie continuation, ENOTEMPTY, a removed directory looks up negative; lookup of . and .." {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const d = try h.mkdir(1, "d");
    const root_after = try h.getattr(1);
    try testing.expectEqual(@as(u32, 3), root_after.nlink);
    try testing.expectEqual(@as(u32, 2), (try h.getattr(d)).nlink);
    const a = try h.create(d, "a", 0o600);
    const b = try h.create(d, "b", 0o600);
    h.release(a);
    h.release(b);
    var buf: [256]u8 = undefined;
    const names = try h.readdirNames(d, 0, &buf);
    try testing.expect(std.mem.startsWith(u8, names, ".,..,"));
    try testing.expect(std.mem.indexOf(u8, names, "a") != null and std.mem.indexOf(u8, names, "b") != null);
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, names, ",") + 1);
    // Continuation from the cookie of the first real entry yields only the other.
    const first_name = names[5..6];
    const cookie = try h.readdirCookie(d, first_name);
    try testing.expect(cookie >= key.READDIR_COOKIE_BIAS);
    const rest = try h.readdirNames(d, cookie, &buf);
    try testing.expectEqual(@as(usize, 1), rest.len);
    try testing.expect(!std.mem.eql(u8, rest, first_name));
    // From offset 1 (`.` consumed): `..` then the entries.
    try testing.expect(std.mem.startsWith(u8, try h.readdirNames(d, key.READDIR_OFFSET_DOT, &buf), "..,"));
    // A bad cookie is EINVAL.
    const bad: abi.fuse_read_in = .{ .fh = 1, .offset = std.math.maxInt(u64), .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    try testing.expectEqual(linux.E.INVAL, h.call(.{ .readdir = bad }, d).errno().?);
    // rmdir refuses a non-empty directory; unlink refuses a directory.
    try testing.expectEqual(linux.E.NOTEMPTY, h.call(.{ .rmdir = .{ .name = "d" } }, 1).errno().?);
    try testing.expectEqual(linux.E.ISDIR, h.call(.{ .unlink = .{ .name = "d" } }, 1).errno().?);
    try testing.expectEqual(linux.E.NOTDIR, h.call(.{ .rmdir = .{ .name = "a" } }, d).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "a" } }, d).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "b" } }, d).errno());
    try testing.expectEqual(linux.E.NOENT, h.call(.{ .unlink = .{ .name = "a" } }, d).errno().?);
    // `.` and `..` resolve through the memo.
    try testing.expectEqual(d, (try h.entry(h.lookup(d, "."))).nodeid);
    try testing.expectEqual(@as(u64, 1), (try h.entry(h.lookup(d, ".."))).nodeid);
    try testing.expectEqual(@as(u64, 1), (try h.entry(h.lookup(1, ".."))).nodeid);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rmdir = .{ .name = "d" } }, 1).errno());
    try testing.expectEqual(@as(u32, 2), (try h.getattr(1)).nlink);
    // Negative entry: nodeid 0 with the negative TTL.
    const neg = try h.entry(h.lookup(1, "d"));
    try testing.expectEqual(@as(u64, 0), neg.nodeid);
    try testing.expectEqual(@as(u64, 1), neg.entry_valid);
    // ENAMETOOLONG on a 256-byte name; EEXIST on a duplicate.
    const long: [256]u8 = @splat('x');
    try testing.expectEqual(linux.E.NAMETOOLONG, h.lookup(1, &long).errno().?);
    _ = try h.mkdir(1, "e");
    try testing.expectEqual(linux.E.EXIST, h.call(.{ .mkdir = .{ .name = "e", .mode = 0o755, .umask = 0 } }, 1).errno().?);
}

test "export handles (FUSE_EXPORT_SUPPORT): LOOKUP(nodeid, \".\") answers a file, a symlink and a directory by nodeid alone — the handle decode; a corpse at nlink 0 is ENOENT (the kernel's ESTALE); every entry carries the set's ONE generation and the root's is 0; LOOKUP(dir, \"..\") resolves from the DURABLE parent on a FRESH open of the same store (no memo) — after mkdir, after a rename across parents, after an exchange; the root's `..` is itself; a file's `..` is ENOTDIR" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const d = try h.mkdir(1, "d");
    const d2 = try h.mkdir(1, "d2");
    const sub = try h.mkdir(d, "sub");
    const f = try h.create(d, "f", 0o644);
    h.release(f);
    const l = (try h.entry(h.call(.{ .symlink = .{ .name = "l", .link = "f" } }, d))).nodeid;
    // "." by nodeid alone, whatever the kind.
    const ef = try h.entry(h.lookup(f, "."));
    try testing.expectEqual(f, ef.nodeid);
    try testing.expectEqual(S.IFREG, ef.attr.mode & S.IFMT);
    const el = try h.entry(h.lookup(l, "."));
    try testing.expectEqual(l, el.nodeid);
    try testing.expectEqual(S.IFLNK, el.attr.mode & S.IFMT);
    const es = try h.entry(h.lookup(sub, "."));
    try testing.expectEqual(sub, es.nodeid);
    try testing.expectEqual(S.IFDIR, es.attr.mode & S.IFMT);
    // The generation law: one value per set (inos are never reused), never
    // 0 — except the root's, which the kernel forces to 0.
    try testing.expect(ef.generation != 0);
    try testing.expectEqual(ef.generation, el.generation);
    try testing.expectEqual(ef.generation, es.generation);
    try testing.expectEqual(ef.generation, (try h.entry(h.lookup(d, "f"))).generation);
    try testing.expectEqual(@as(u64, 0), (try h.entry(h.lookup(1, "."))).generation);
    try testing.expectEqual(@as(u64, 0), (try h.entry(h.lookup(d, ".."))).generation);
    // A corpse (unlinked, not yet forgotten) is no handle target.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, d).errno());
    try testing.expectEqual(@as(u32, 0), (try h.getattr(f)).nlink);
    try testing.expectEqual(linux.E.NOENT, h.lookup(f, ".").errno().?);
    // A non-directory has no `..` (the kernel asks it of directories alone).
    try testing.expectEqual(linux.E.NOTDIR, h.lookup(l, "..").errno().?);

    // A FRESH filesystem over the same store: the memo is empty, the
    // durable parent answers.
    const Fresh = struct {
        fn dotdot(store: *MemStore, data: *NoData, dir: u64) !?u64 {
            var fs2 = try Harness.Fs.mount(testing.allocator, testing.io, store, data, .{ .dlm_stripes = 64 });
            defer fs2.unmount();
            var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
            defer tr.finish();
            var win: [64]u8 = undefined;
            var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
            const e = fs2.lookup(&c, .{ .parent = dir, .name = ".." }) catch |e| switch (e) {
                error.FileNotFound => return null,
                else => return e,
            };
            return e.nodeid;
        }
    };
    try testing.expectEqual(@as(?u64, d), try Fresh.dotdot(&h.store, &h.data, sub));
    try testing.expectEqual(@as(?u64, 1), try Fresh.dotdot(&h.store, &h.data, d));
    try testing.expectEqual(@as(?u64, 1), try Fresh.dotdot(&h.store, &h.data, 1));
    // A rename across parents moves the durable parent with the name.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename = .{ .newdir = d2, .flags = 0, .name = "sub", .newname = "moved" } }, d).errno());
    try testing.expectEqual(@as(?u64, d2), try Fresh.dotdot(&h.store, &h.data, sub));
    // An exchange of a directory with a file across parents: the directory's
    // durable parent follows it the other way.
    const g = try h.create(d, "g", 0o644);
    h.release(g);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename2 = .{ .newdir = d, .flags = RENAME_EXCHANGE, .name = "moved", .newname = "g" } }, d2).errno());
    try testing.expectEqual(sub, (try h.entry(h.lookup(d, "g"))).nodeid);
    try testing.expectEqual(@as(?u64, d), try Fresh.dotdot(&h.store, &h.data, sub));
    // Two directories exchanged across parents: both follow.
    const other = try h.mkdir(d2, "other");
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename2 = .{ .newdir = d2, .flags = RENAME_EXCHANGE, .name = "g", .newname = "other" } }, d).errno());
    try testing.expectEqual(@as(?u64, d2), try Fresh.dotdot(&h.store, &h.data, sub));
    try testing.expectEqual(@as(?u64, d), try Fresh.dotdot(&h.store, &h.data, other));
    // A removed directory's `..` is gone with it: the handle is stale.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rmdir = .{ .name = "g" } }, d).errno());
    try testing.expectEqual(@as(?u64, null), try Fresh.dotdot(&h.store, &h.data, other));
}

test "POSIX: rename — plain, replace, NOREPLACE → EEXIST, EXCHANGE, a directory move updates `..`, a name across directories" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const x = try h.create(1, "x", 0o644);
    h.release(x);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "x", .newname = "y" } }, 1).errno());
    try testing.expectEqual(@as(u64, 0), (try h.entry(h.lookup(1, "x"))).nodeid);
    try testing.expectEqual(x, (try h.entry(h.lookup(1, "y"))).nodeid);
    try testing.expectEqual(linux.E.NOENT, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "x", .newname = "q" } }, 1).errno().?);
    // Replace: z's inode drops to nlink 0 (a corpse until FORGET).
    const z = try h.create(1, "z", 0o644);
    h.release(z);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "y", .newname = "z" } }, 1).errno());
    try testing.expectEqual(x, (try h.entry(h.lookup(1, "z"))).nodeid);
    try testing.expectEqual(@as(u32, 0), (try h.getattr(z)).nlink);
    // NOREPLACE over an existing name.
    const w = try h.create(1, "w", 0o644);
    h.release(w);
    try testing.expectEqual(linux.E.EXIST, h.call(.{ .rename2 = .{ .newdir = 1, .flags = RENAME_NOREPLACE, .name = "w", .newname = "z" } }, 1).errno().?);
    // EXCHANGE swaps the two names' inos.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename2 = .{ .newdir = 1, .flags = RENAME_EXCHANGE, .name = "w", .newname = "z" } }, 1).errno());
    try testing.expectEqual(x, (try h.entry(h.lookup(1, "w"))).nodeid);
    try testing.expectEqual(w, (try h.entry(h.lookup(1, "z"))).nodeid);
    try testing.expectEqual(linux.E.INVAL, h.call(.{ .rename2 = .{ .newdir = 1, .flags = RENAME_EXCHANGE | RENAME_NOREPLACE, .name = "w", .newname = "z" } }, 1).errno().?);
    // A directory move: both parents' nlink shift and `..` follows.
    const d1 = try h.mkdir(1, "d1");
    const d2 = try h.mkdir(1, "d2");
    const sub = try h.mkdir(d1, "sub");
    try testing.expectEqual(@as(u32, 3), (try h.getattr(d1)).nlink);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename = .{ .newdir = d2, .flags = 0, .name = "sub", .newname = "moved" } }, d1).errno());
    try testing.expectEqual(@as(u32, 2), (try h.getattr(d1)).nlink);
    try testing.expectEqual(@as(u32, 3), (try h.getattr(d2)).nlink);
    try testing.expectEqual(d2, (try h.entry(h.lookup(sub, ".."))).nodeid);
    try testing.expectEqual(sub, (try h.entry(h.lookup(d2, "moved"))).nodeid);
    // An EXCHANGE of a directory with a file across parents moves the
    // `..` the other way: d2 gives its directory up (3 → 2), d1 receives
    // it (2 → 3), and back again (generic/025's crossdir dire/regu cell).
    const f1 = try h.create(d1, "f", 0o644);
    h.release(f1);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename2 = .{ .newdir = d1, .flags = RENAME_EXCHANGE, .name = "moved", .newname = "f" } }, d2).errno());
    try testing.expectEqual(@as(u32, 3), (try h.getattr(d1)).nlink);
    try testing.expectEqual(@as(u32, 2), (try h.getattr(d2)).nlink);
    try testing.expectEqual(sub, (try h.entry(h.lookup(d1, "f"))).nodeid);
    try testing.expectEqual(f1, (try h.entry(h.lookup(d2, "moved"))).nodeid);
    try testing.expectEqual(d1, (try h.entry(h.lookup(sub, ".."))).nodeid);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename2 = .{ .newdir = d2, .flags = RENAME_EXCHANGE, .name = "f", .newname = "moved" } }, d1).errno());
    try testing.expectEqual(@as(u32, 2), (try h.getattr(d1)).nlink);
    try testing.expectEqual(@as(u32, 3), (try h.getattr(d2)).nlink);
    try testing.expectEqual(d2, (try h.entry(h.lookup(sub, ".."))).nodeid);
    // A directory cannot replace a file and vice versa.
    try testing.expectEqual(linux.E.ISDIR, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "w", .newname = "d1" } }, 1).errno().?);
    try testing.expectEqual(linux.E.NOTDIR, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "d1", .newname = "w" } }, 1).errno().?);
}

test "POSIX: symlink/readlink and link/unlink — nlink moves through the economy, the target rides the create entry, a directory cannot be linked" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const l = (try h.entry(h.call(.{ .symlink = .{ .name = "l", .link = "/target/path" } }, 1))).nodeid;
    const la = try h.getattr(l);
    try testing.expectEqual(@as(u32, S.IFLNK | 0o777), la.mode);
    try testing.expectEqual(@as(u64, 12), la.size);
    const rl = h.call(.readlink, l);
    try testing.expectEqualStrings("/target/path", rl.body);
    const long_target: [4096]u8 = @splat('t');
    try testing.expectEqual(linux.E.NAMETOOLONG, h.call(.{ .symlink = .{ .name = "l2", .link = &long_target } }, 1).errno().?);
    const f = try h.create(1, "f", 0o644);
    h.release(f);
    try testing.expectEqual(linux.E.INVAL, h.call(.readlink, f).errno().?);
    const linked = try h.entry(h.call(.{ .link = .{ .oldnodeid = f, .newname = "f2" } }, 1));
    try testing.expectEqual(f, linked.nodeid);
    try testing.expectEqual(@as(u32, 2), linked.attr.nlink);
    try testing.expectEqual(@as(u32, 2), (try h.getattr(f)).nlink);
    try testing.expectEqual(linux.E.EXIST, h.call(.{ .link = .{ .oldnodeid = f, .newname = "f2" } }, 1).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    try testing.expectEqual(@as(u32, 1), (try h.getattr(f)).nlink);
    try testing.expectEqual(f, (try h.entry(h.lookup(1, "f2"))).nodeid);
    const d = try h.mkdir(1, "d");
    try testing.expectEqual(linux.E.ACCES, h.call(.{ .link = .{ .oldnodeid = d, .newname = "dlink" } }, 1).errno().?);
    // mknod: a fifo with the mode and rdev the kernel sent.
    const fifo = try h.entry(h.call(.{ .mknod = .{ .name = "p", .mode = S.IFIFO | 0o600, .rdev = 0, .umask = 0 } }, 1));
    try testing.expectEqual(@as(u32, S.IFIFO | 0o600), fifo.attr.mode);
    const dev = try h.entry(h.call(.{ .mknod = .{ .name = "c", .mode = S.IFCHR | 0o600, .rdev = 0x0501, .umask = 0 } }, 1));
    try testing.expectEqual(@as(u32, 0x0501), dev.attr.rdev);
}

test "POSIX: xattrs — set/get/list/remove, the size probe, ERANGE, CREATE/REPLACE flags, E2BIG, the reserved names are screened" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    _ = h.write(f, 0, "data", 0);
    h.release(f);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .getxattr = .{ .name = "user.a", .size = 0 } }, f).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "user.a", .value = "alpha", .flags = 0 } }, f).errno());
    const probe = h.call(.{ .getxattr = .{ .name = "user.a", .size = 0 } }, f);
    try testing.expectEqual(@as(u32, 5), (abi.decodeExact(abi.fuse_getxattr_out, probe.outBytes()) orelse return error.TestBadReply).size);
    try testing.expectEqual(linux.E.RANGE, h.call(.{ .getxattr = .{ .name = "user.a", .size = 3 } }, f).errno().?);
    try testing.expectEqualStrings("alpha", h.call(.{ .getxattr = .{ .name = "user.a", .size = 64 } }, f).body);
    try testing.expectEqual(linux.E.EXIST, h.call(.{ .setxattr = .{ .name = "user.a", .value = "x", .flags = XATTR_CREATE } }, f).errno().?);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .setxattr = .{ .name = "user.b", .value = "x", .flags = XATTR_REPLACE } }, f).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "user.a", .value = "beta", .flags = XATTR_REPLACE } }, f).errno());
    try testing.expectEqualStrings("beta", h.call(.{ .getxattr = .{ .name = "user.a", .size = 64 } }, f).body);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "user.b", .value = "", .flags = 0 } }, f).errno());
    // The list hides `layout` and `system.symlink`.
    const lp = h.call(.{ .listxattr = .{ .size = 0 } }, f);
    try testing.expectEqual(@as(u32, 14), (abi.decodeExact(abi.fuse_getxattr_out, lp.outBytes()) orelse return error.TestBadReply).size);
    const list = h.call(.{ .listxattr = .{ .size = 256 } }, f);
    try testing.expectEqual(@as(usize, 14), list.body.len);
    try testing.expect(std.mem.indexOf(u8, list.body, "user.a\x00") != null);
    try testing.expect(std.mem.indexOf(u8, list.body, "user.b\x00") != null);
    try testing.expect(std.mem.indexOf(u8, list.body, "layout") == null);
    try testing.expectEqual(linux.E.RANGE, h.call(.{ .listxattr = .{ .size = 5 } }, f).errno().?);
    // Reserved names (the allowlist's complement): EPERM on set/remove,
    // ENODATA on get, each counted; POSIX ACLs EOPNOTSUPP.
    const refused0 = fuse_reserved_xattr_refusals.load();
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = "layout", .value = "x", .flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .getxattr = .{ .name = "layout", .size = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .removexattr = .{ .name = "system.symlink" } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = "job:enroll", .value = "x", .flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = "user.squeezefs.stripes", .value = "4", .flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .getxattr = .{ .name = "client:abc", .size = 0 } }, f).errno().?);
    try testing.expectEqual(refused0 + 6, fuse_reserved_xattr_refusals.load());
    try testing.expectEqual(linux.E.OPNOTSUPP, h.call(.{ .setxattr = .{ .name = "system.posix_acl_access", .value = "x", .flags = 0 } }, f).errno().?);
    // The admitted families beside `user.*`.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "trusted.x", .value = "t", .flags = 0 } }, f).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "security.capability", .value = "c", .flags = 0 } }, f).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .removexattr = .{ .name = "trusted.x" } }, f).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .removexattr = .{ .name = "security.capability" } }, f).errno());
    // E2BIG past the record cap; removal; a second removal is ENODATA.
    const huge: [70000]u8 = @splat('v');
    try testing.expectEqual(linux.E.@"2BIG", h.call(.{ .setxattr = .{ .name = "user.big", .value = &huge, .flags = 0 } }, f).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .removexattr = .{ .name = "user.a" } }, f).errno());
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .removexattr = .{ .name = "user.a" } }, f).errno().?);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .getxattr = .{ .name = "user.a", .size = 0 } }, f).errno().?);
    // The data record is untouched by the xattr traffic.
    try testing.expectEqualStrings("data", h.read(f, 0, 64).body);
}

test "an inode read decodes the borrowed record — no copy, no allocation: with the filesystem's allocator refusing every request the read of a present inode serves its value and an absent one null" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o640);
    h.release(f);
    var refusing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 0 });
    const gpa0 = h.fs.gpa;
    h.fs.gpa = refusing.allocator();
    defer h.fs.gpa = gpa0;
    const v = (try h.fs.readInodeOpt(try Harness.Fs.localOf(f))) orelse return error.TestExpectedInode;
    try testing.expectEqual(@as(u32, S.IFREG | 0o640), v.mode);
    try testing.expectEqual(@as(?InodeValue, null), try h.fs.readInodeOpt(try Harness.Fs.localOf(f) + 1000));
    try testing.expectEqual(@as(usize, 0), refusing.allocations);
}

// ---------------------------------------------------------------------------
// Inode flags (charter §4; `inode_flags.zig`).
// ---------------------------------------------------------------------------

/// `ioctl(cmd)` on `ino` as the kernel's `fuse_priv_ioctl` sends it (`fh`
/// 0 under zero-message opens, `FUSE_IOCTL_DIR` on a directory, in/out
/// sizes by the command's direction).
fn flagIoctl(h: *Harness, ino: u64, cmd: u32, in: []const u8, out_size: u32, dir: bool) Loopback.Captured {
    const flags: u32 = if (dir) abi.FUSE_IOCTL_DIR else 0;
    return h.call(.{ .ioctl = .{ .in = .{ .fh = 0, .flags = flags, .cmd = cmd, .arg = 0, .in_size = @intCast(in.len), .out_size = out_size }, .data = in } }, ino);
}

fn getFlags(h: *Harness, ino: u64, dir: bool) !u32 {
    const c = flagIoctl(h, ino, inode_flags.FS_IOC_GETFLAGS, &.{}, inode_flags.FLAGS_WORD_LEN, dir);
    if (c.errno()) |e| {
        std.debug.print("FS_IOC_GETFLAGS: errno {t}\n", .{e});
        return error.TestUnexpectedErrno;
    }
    const out = abi.decodeExact(abi.fuse_ioctl_out, c.outBytes()) orelse return error.TestBadReply;
    try testing.expectEqual(@as(i32, 0), out.result);
    try testing.expectEqual(@as(u32, 0), out.flags);
    try testing.expectEqual(@as(usize, inode_flags.FLAGS_WORD_LEN), c.body.len);
    return std.mem.readInt(u32, c.body[0..inode_flags.FLAGS_WORD_LEN], .little);
}

fn setFlags(h: *Harness, ino: u64, fl: u32, dir: bool) ?linux.E {
    var w: [inode_flags.FLAGS_WORD_LEN]u8 = undefined;
    std.mem.writeInt(u32, &w, fl, .little);
    return flagIoctl(h, ino, inode_flags.FS_IOC_SETFLAGS, &w, 0, dir).errno();
}

fn setXflags(h: *Harness, ino: u64, xflags: u32) ?linux.E {
    var x = inode_flags.Fsxattr.zero;
    x.fsx_xflags = xflags;
    return flagIoctl(h, ino, inode_flags.FS_IOC_FSSETXATTR, &std.mem.toBytes(x), 0, false).errno();
}

fn writeWith(h: *Harness, ino: u64, offset: u64, data: []const u8, o_flags: u32) ?linux.E {
    const in: abi.fuse_write_in = .{ .fh = 1, .offset = offset, .size = @intCast(data.len), .write_flags = 0, .lock_owner = 0, .flags = o_flags, .padding = 0 };
    return h.call(.{ .write = .{ .in = in, .data = data } }, ino).errno();
}

const o_wronly: u32 = @bitCast(linux.O{ .ACCMODE = .WRONLY });
const o_append_w: u32 = @bitCast(linux.O{ .ACCMODE = .WRONLY, .APPEND = true });

/// FS_IOC_FIEMAP as the IPC host's verb hands it over: one `struct
/// fiemap` in (`fiemap.prep` passed it), `out_size` = 32 + 56 × `count`.
fn fiemapCall(h: anytype, ino: u64, start: u64, len: u64, flags: u32, count: u32) Loopback.Captured {
    const f: fiemap.Fiemap = .{ .fm_start = start, .fm_length = len, .fm_flags = flags, .fm_mapped_extents = 0, .fm_extent_count = count, .fm_reserved = 0 };
    return fiemapRaw(h, ino, std.mem.asBytes(&f), @intCast(@sizeOf(fiemap.Fiemap) + @as(usize, count) * @sizeOf(fiemap.Extent)));
}

fn fiemapRaw(h: anytype, ino: u64, in: []const u8, out_size: u32) Loopback.Captured {
    return h.call(.{ .ioctl = .{ .in = .{ .fh = 0, .flags = 0, .cmd = fiemap.FS_IOC_FIEMAP, .arg = 0, .in_size = @intCast(in.len), .out_size = out_size }, .data = in } }, ino);
}

/// The reply's header and its extents (copied out of the capture).
fn fiemapReply(c: Loopback.Captured, out: []fiemap.Extent) !struct { mapped: u32, n: usize } {
    if (c.errno()) |e| {
        std.debug.print("FS_IOC_FIEMAP: errno {t}\n", .{e});
        return error.TestUnexpectedErrno;
    }
    const io_out = abi.decodeExact(abi.fuse_ioctl_out, c.outBytes()) orelse return error.TestBadReply;
    try testing.expectEqual(@as(i32, 0), io_out.result);
    try testing.expect(c.body.len >= @sizeOf(fiemap.Fiemap));
    try testing.expectEqual(@as(usize, 0), (c.body.len - @sizeOf(fiemap.Fiemap)) % @sizeOf(fiemap.Extent));
    const h = std.mem.bytesToValue(fiemap.Fiemap, c.body[0..@sizeOf(fiemap.Fiemap)]);
    const n = (c.body.len - @sizeOf(fiemap.Fiemap)) / @sizeOf(fiemap.Extent);
    for (0..n) |i| out[i] = std.mem.bytesToValue(fiemap.Extent, c.body[@sizeOf(fiemap.Fiemap) + i * @sizeOf(fiemap.Extent) ..][0..@sizeOf(fiemap.Extent)]);
    return .{ .mapped = h.fm_mapped_extents, .n = n };
}

/// Publish `l` as `ino`'s layout (the displaced one's references move).
fn fiemapPublish(h: anytype, ino: u64, l: Layout, proofs: []const layout.DmaProof) !void {
    const prev = try h.fs.readLayout(ino);
    defer h.fs.freeLayout(prev);
    const t = try h.store.begin(@src());
    {
        errdefer h.store.abandon(t);
        try layout.publishLayout(t, .{ .ino = ino, .name_key = h.store.nameKey(), .coll_seq = if (prev) |p| p.coll_seq else 0, .prev = if (prev) |p| p.layout else null, .layout = l, .proofs = proofs }, h.data.refsSeam(), .default);
    }
    try h.store.commit(t);
}

test "fiemap through the dispatcher (charter §4 FIEMAP): inline data is one DATA_INLINE|NOT_ALIGNED|UNKNOWN extent; a striped map's contiguous written blocks merge, a hole is a gap, a reservation is UNWRITTEN, LAST on the last; the count alone; a batch of one stops without LAST; a range clips at the grain; a packed tenant is its slot at its address (aligned, never DATA_TAIL); a staged file's durable copy is its extent; the custody lands first (SYNC runs the fsync leg instead); XATTR is EOPNOTSUPP (prep's EBADR is the caller's), a malformed size EINVAL" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const bs = layout.DEFAULT_CHUNK;
    const all = std.math.maxInt(u64);
    var ex: [8]fiemap.Extent = undefined;
    const f = try h.create(1, "f", 0o644);
    h.release(f);
    const local = try H.Fs.localOf(f);
    // Empty: no extent.
    try testing.expectEqual(@as(u32, 0), (try fiemapReply(fiemapCall(&h, f, 0, all, 0, 8), &ex)).mapped);
    // Inline: the record's bytes.
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "hello fiemap", 0).errno());
    {
        const r = try fiemapReply(fiemapCall(&h, f, 0, all, 0, 8), &ex);
        try testing.expectEqual(@as(u32, 1), r.mapped);
        try testing.expectEqual(@as(u64, 12), ex[0].fe_length);
        try testing.expectEqual(@as(u64, 0), ex[0].fe_physical);
        try testing.expectEqual(fiemap.FIEMAP_EXTENT_DATA_INLINE | fiemap.FIEMAP_EXTENT_NOT_ALIGNED | fiemap.FIEMAP_EXTENT_UNKNOWN | fiemap.FIEMAP_EXTENT_LAST, ex[0].fe_flags);
    }
    // A striped map: blocks 0 and 1 written and contiguous on the device,
    // block 2 a hole, block 3 reserved, block 5 written elsewhere.
    const m0 = Mapping.wholeBlock(0xA, 0, 1);
    const m1 = Mapping.wholeBlock(0xA, bs, 2);
    const m3 = Mapping.unwrittenBlock(0xA, 8 * bs, 3);
    const m5 = Mapping.wholeBlock(0xA, 20 * bs, 4);
    const entries = [_]layout.MapEntryWire{
        (layout.MapEntry{ .block = 0, .mapping = m0 }).encode(),
        (layout.MapEntry{ .block = 1, .mapping = m1 }).encode(),
        (layout.MapEntry{ .block = 3, .mapping = m3 }).encode(),
        (layout.MapEntry{ .block = 5, .mapping = m5 }).encode(),
    };
    const proofs = [_]layout.DmaProof{
        .{ .vol_tag = 0xA, .offset = 0, .len = 2 * bs, .completed_ns = 1 },
        .{ .vol_tag = 0xA, .offset = 20 * bs, .len = bs, .completed_ns = 1 },
    };
    try fiemapPublish(&h, local, Layout.stripedInline(5 * bs + 100, &entries), &proofs);
    const requests0 = fuse_fiemap_requests.load();
    {
        const r = try fiemapReply(fiemapCall(&h, f, 0, all, 0, 8), &ex);
        try testing.expectEqual(@as(u32, 3), r.mapped);
        try testing.expectEqual(@as(usize, 3), r.n);
        try testing.expectEqual(@as(u64, 0), ex[0].fe_logical);
        try testing.expectEqual(2 * bs, ex[0].fe_length);
        try testing.expectEqual(fiemap.physOf(0, 0, 0).?, ex[0].fe_physical);
        try testing.expectEqual(@as(u32, 0), ex[0].fe_flags);
        try testing.expectEqual(3 * bs, ex[1].fe_logical);
        try testing.expectEqual(fiemap.FIEMAP_EXTENT_UNWRITTEN, ex[1].fe_flags);
        try testing.expectEqual(fiemap.physOf(0, 8 * bs, 0).?, ex[1].fe_physical);
        try testing.expectEqual(5 * bs, ex[2].fe_logical);
        try testing.expectEqual(fiemap.FIEMAP_EXTENT_LAST, ex[2].fe_flags);
    }
    try testing.expectEqual(requests0 + 1, fuse_fiemap_requests.load());
    // The count alone: the header, no extent.
    {
        const c = fiemapCall(&h, f, 0, all, 0, 0);
        const r = try fiemapReply(c, &ex);
        try testing.expectEqual(@as(u32, 3), r.mapped);
        try testing.expectEqual(@as(usize, 0), r.n);
    }
    // A batch of one: the first extent, not LAST (the caller asks again
    // from its end and the next batch begins at the reservation).
    {
        var r = try fiemapReply(fiemapCall(&h, f, 0, all, 0, 1), &ex);
        try testing.expectEqual(@as(usize, 1), r.n);
        try testing.expectEqual(@as(u32, 0), ex[0].fe_flags & fiemap.FIEMAP_EXTENT_LAST);
        const next = ex[0].fe_logical + ex[0].fe_length;
        r = try fiemapReply(fiemapCall(&h, f, next, all - next, 0, 1), &ex);
        try testing.expectEqual(3 * bs, ex[0].fe_logical);
    }
    // A range inside the reservation clips at the grain.
    {
        const r = try fiemapReply(fiemapCall(&h, f, 3 * bs + 5000, 100, 0, 8), &ex);
        try testing.expectEqual(@as(usize, 1), r.n);
        try testing.expectEqual(3 * bs + 4096, ex[0].fe_logical);
        try testing.expectEqual(@as(u64, 4096), ex[0].fe_length);
        try testing.expectEqual(fiemap.FIEMAP_EXTENT_UNWRITTEN | fiemap.FIEMAP_EXTENT_LAST, ex[0].fe_flags);
    }
    // The striped custody lands before the map is read; SYNC runs the
    // fsync data leg instead (the armed custody gone with it).
    {
        h.data.custody_of = local;
        const flushes0 = h.data.flushes;
        _ = try fiemapReply(fiemapCall(&h, f, 0, all, 0, 8), &ex);
        try testing.expectEqual(flushes0 + 1, h.data.flushes);
        const syncs0 = fuse_fiemap_syncs.load();
        _ = try fiemapReply(fiemapCall(&h, f, 0, all, fiemap.FIEMAP_FLAG_SYNC, 8), &ex);
        try testing.expectEqual(syncs0 + 1, fuse_fiemap_syncs.load());
        try testing.expectEqual(@as(?u64, null), h.data.custody_of);
        try testing.expectEqual(flushes0 + 1, h.data.flushes);
    }
    // A second file: staged, the ring no longer holding it — its durable
    // copy; then promoted to a packed tenant — its slot at offset + rel_off.
    const g = try h.create(1, "g", 0o644);
    h.release(g);
    const glocal = try H.Fs.localOf(g);
    const fid: layout.FileId = @splat(7);
    const copy = Mapping.wholeBlock(0xA, 31 * bs, 9);
    try fiemapPublish(&h, glocal, Layout.staged(bs - 1, fid, copy), &.{.{ .vol_tag = 0xA, .offset = 31 * bs, .len = bs, .completed_ns = 1 }});
    {
        const r = try fiemapReply(fiemapCall(&h, g, 0, all, 0, 8), &ex);
        try testing.expectEqual(@as(usize, 1), r.n);
        try testing.expectEqual(bs, ex[0].fe_length);
        try testing.expectEqual(fiemap.physOf(0, 31 * bs, 0).?, ex[0].fe_physical);
        try testing.expectEqual(fiemap.FIEMAP_EXTENT_LAST, ex[0].fe_flags);
    }
    const tenant = Mapping.tenant(0xA, 30 * bs, 0, 3 * 4096, 10_000);
    try fiemapPublish(&h, glocal, Layout.packedTenant(10_000, fid, tenant), &.{.{ .vol_tag = 0xA, .offset = 30 * bs + 3 * 4096, .len = 12_288, .completed_ns = 1 }});
    {
        const r = try fiemapReply(fiemapCall(&h, g, 0, all, 0, 8), &ex);
        try testing.expectEqual(@as(usize, 1), r.n);
        try testing.expectEqual(@as(u64, 12_288), ex[0].fe_length);
        try testing.expectEqual(fiemap.physOf(0, 30 * bs + 3 * 4096, 0).?, ex[0].fe_physical);
        try testing.expectEqual(fiemap.FIEMAP_EXTENT_LAST, ex[0].fe_flags);
    }
    // Refusals: XATTR (prep refuses it EBADR before any batch), a size
    // that is not 32 + 56 × count; a virtual inode stays ENOSYS.
    try testing.expectEqual(@as(?linux.E, .OPNOTSUPP), fiemapCall(&h, f, 0, all, fiemap.FIEMAP_FLAG_XATTR, 8).errno());
    {
        const fm: fiemap.Fiemap = .{ .fm_start = 0, .fm_length = all, .fm_flags = 0, .fm_mapped_extents = 0, .fm_extent_count = 8, .fm_reserved = 0 };
        try testing.expectEqual(@as(?linux.E, .INVAL), fiemapRaw(&h, f, std.mem.asBytes(&fm), 32 + 7 * 56).errno());
    }
    try testing.expectEqual(@as(?linux.E, .NOSYS), fiemapCall(&h, virtual_inodes.STATS_INODE, 0, all, 0, 8).errno());
}

test "inode flags: the four ioctls serve the record — GETFLAGS 4 B and FSGETXATTR 28 B exactly (a wrong out_size EINVAL), SETFLAGS/FSSETXATTR store IMMUTABLE/APPEND, move ctime and count a set; the word read back is a no-op; a bit the record cannot hold is EOPNOTSUPP; an unknown command and a virtual inode are ENOSYS (the kernel's ENOTTY); a directory serves them too" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    h.release(f);
    const d = try h.mkdir(1, "d");
    const sets0 = fuse_inode_flag_sets.load();
    try testing.expectEqual(@as(u32, 0), try getFlags(&h, f, false));
    const ctime0 = (try h.fs.readInodeOpt(try MemFs.localOf(f))).?.ctime;
    awaitCoarseTickAfter(ctime0);
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_IMMUTABLE_FL, false));
    try testing.expectEqual(inode_flags.FS_IMMUTABLE_FL, try getFlags(&h, f, false));
    try testing.expect(economy.laterThan((try h.fs.readInodeOpt(try MemFs.localOf(f))).?.ctime, ctime0));
    try testing.expectEqual(sets0 + 1, fuse_inode_flag_sets.load());
    // The second pair agrees, and sets.
    {
        const c = flagIoctl(&h, f, inode_flags.FS_IOC_FSGETXATTR, &.{}, @sizeOf(inode_flags.Fsxattr), false);
        try testing.expectEqual(@as(?linux.E, null), c.errno());
        try testing.expectEqual(@as(usize, @sizeOf(inode_flags.Fsxattr)), c.body.len);
        const x = std.mem.bytesToValue(inode_flags.Fsxattr, c.body[0..@sizeOf(inode_flags.Fsxattr)]);
        try testing.expectEqual(inode_flags.FS_XFLAG_IMMUTABLE, x.fsx_xflags);
        try testing.expectEqual(@as(u32, 0), x.fsx_projid);
    }
    try testing.expectEqual(@as(?linux.E, null), setXflags(&h, f, inode_flags.FS_XFLAG_APPEND));
    try testing.expectEqual(inode_flags.FS_APPEND_FL, try getFlags(&h, f, false));
    try testing.expectEqual(sets0 + 2, fuse_inode_flag_sets.load());
    // The word read back: nothing moves (no set counted, ctime stands).
    const ctime1 = (try h.fs.readInodeOpt(try MemFs.localOf(f))).?.ctime;
    awaitCoarseTickAfter(ctime1);
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_APPEND_FL, false));
    try testing.expectEqual(sets0 + 2, fuse_inode_flag_sets.load());
    try testing.expectEqual(ctime1, (try h.fs.readInodeOpt(try MemFs.localOf(f))).?.ctime);
    // Bits the record cannot hold.
    try testing.expectEqual(linux.E.OPNOTSUPP, setFlags(&h, f, inode_flags.FS_APPEND_FL | 0x00000040, false).?); // + FS_NODUMP_FL
    try testing.expectEqual(linux.E.OPNOTSUPP, setXflags(&h, f, 0x00000800).?); // FS_XFLAG_NODUMP
    try testing.expectEqual(inode_flags.FS_APPEND_FL, try getFlags(&h, f, false));
    // The argument sizes are the command's.
    try testing.expectEqual(linux.E.INVAL, flagIoctl(&h, f, inode_flags.FS_IOC_GETFLAGS, &.{}, 8, false).errno().?);
    try testing.expectEqual(linux.E.INVAL, flagIoctl(&h, f, inode_flags.FS_IOC_SETFLAGS, "ab", 0, false).errno().?);
    // Not ours: ENOSYS, which the kernel's fuse_send_ioctl answers as ENOTTY.
    try testing.expectEqual(linux.E.NOSYS, flagIoctl(&h, f, linux.IOCTL.IOR('f', 11, u64), &.{}, 8, false).errno().?);
    try testing.expectEqual(linux.E.NOSYS, flagIoctl(&h, virtual_inodes.GEN_INO_FIRST, inode_flags.FS_IOC_GETFLAGS, &.{}, 4, false).errno().?);
    // A directory.
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, d, inode_flags.FS_IMMUTABLE_FL, true));
    try testing.expectEqual(inode_flags.FS_IMMUTABLE_FL, try getFlags(&h, d, true));
    // Cleared: the record's STRIPE bit is never touched (none here), the
    // attribute bits go.
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, 0, false));
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, d, 0, true));
    try testing.expectEqual(@as(u32, 0), try getFlags(&h, f, false));
    try testing.expectEqual(@as(u32, 0), try getFlags(&h, d, true));
}

test "inode flags: IMMUTABLE refuses every mutating handler with EPERM — write at 0 and at EOF, setattr (mode, owner, size, NOW times, explicit times), setxattr/removexattr, unlink, rename as source and as target, link; reads, getattr and getxattr pass; an immutable directory takes no create/mkdir/mknod/symlink/link, gives no entry up (unlink, rename out, rmdir) and takes none in; chattr -i restores" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    _ = h.write(f, 0, "hello", 0);
    h.release(f);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "user.k", .value = "v", .flags = 0 } }, f).errno());
    const other = try h.create(1, "other", 0o644);
    h.release(other);
    const d = try h.mkdir(1, "d");
    const child = try h.create(d, "child", 0o644);
    h.release(child);
    const refusals0 = fuse_inode_flag_refusals.load();
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_IMMUTABLE_FL, false));
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, d, inode_flags.FS_IMMUTABLE_FL, true));
    // The file.
    try testing.expectEqual(linux.E.PERM, writeWith(&h, f, 0, "X", o_wronly).?);
    try testing.expectEqual(linux.E.PERM, writeWith(&h, f, 5, "X", o_append_w).?);
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_MODE;
    sa.mode = 0o600;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_UID;
    sa.uid = 1;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_SIZE;
    sa.size = 0;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_ATIME | abi.FATTR_ATIME_NOW | abi.FATTR_MTIME | abi.FATTR_MTIME_NOW;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_MTIME;
    sa.mtime = 7;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = "user.n", .value = "v", .flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = "user.k", .value = "w", .flags = XATTR_REPLACE } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .removexattr = .{ .name = "user.k" } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .unlink = .{ .name = "f" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "f", .newname = "g" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "other", .newname = "f" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .link = .{ .oldnodeid = f, .newname = "lnk" } }, 1).errno().?);
    // The reads pass; the record stands.
    try testing.expectEqualStrings("hello", h.read(f, 0, 64).body);
    try testing.expectEqual(@as(u64, 5), (try h.getattr(f)).size);
    try testing.expectEqualStrings("v", h.call(.{ .getxattr = .{ .name = "user.k", .size = 64 } }, f).body);
    try testing.expectEqual(f, (try h.entry(h.lookup(1, "f"))).nodeid);
    // The directory.
    try testing.expectEqual(linux.E.PERM, h.call(.{ .create = .{ .name = "new", .flags = 0, .mode = 0o644, .umask = 0, .open_flags = 0 } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .mkdir = .{ .name = "new", .mode = 0o755, .umask = 0 } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .mknod = .{ .name = "new", .mode = S.IFIFO | 0o600, .rdev = 0, .umask = 0 } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .symlink = .{ .name = "new", .link = "other" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .link = .{ .oldnodeid = other, .newname = "new" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .unlink = .{ .name = "child" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = d, .flags = 0, .name = "child", .newname = "new" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "child", .newname = "out" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = d, .flags = 0, .name = "other", .newname = "new" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "d", .newname = "moved" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rmdir = .{ .name = "d" } }, 1).errno().?);
    try testing.expectEqual(child, (try h.entry(h.lookup(d, "child"))).nodeid);
    try testing.expect(fuse_inode_flag_refusals.load() >= refusals0 + 24);
    // The flag itself may change (the kernel checked CAP_LINUX_IMMUTABLE):
    // cleared, the file takes a write and the directory an entry.
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, 0, false));
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, d, 0, true));
    try testing.expectEqual(@as(?linux.E, null), writeWith(&h, f, 5, "!", o_wronly));
    try testing.expectEqualStrings("hello!", h.read(f, 0, 64).body);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .mkdir = .{ .name = "new", .mode = 0o755, .umask = 0 } }, d).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "child" } }, d).errno());
}

test "inode flags: APPEND-only admits an O_APPEND write at EOF alone (no O_APPEND, or any other offset: EPERM), refuses truncate, mode/owner and explicit times (NOW times pass), xattr changes, unlink, rename, link; an append-only directory takes entries and gives none up (unlink, rmdir, rename out, a replacing rename in) while a fresh rename in passes; the fallocate hook admits preallocation alone" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    _ = h.write(f, 0, "hello", 0);
    h.release(f);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "user.k", .value = "v", .flags = 0 } }, f).errno());
    const d = try h.mkdir(1, "d");
    const child = try h.create(d, "child", 0o644);
    h.release(child);
    const victim = try h.create(1, "victim", 0o644);
    h.release(victim);
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_APPEND_FL, false));
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, d, inode_flags.FS_APPEND_FL, true));
    // Writes.
    try testing.expectEqual(@as(?linux.E, null), writeWith(&h, f, 5, " tail", o_append_w));
    try testing.expectEqual(linux.E.PERM, writeWith(&h, f, 10, "X", o_wronly).?);
    try testing.expectEqual(linux.E.PERM, writeWith(&h, f, 0, "X", o_append_w).?);
    try testing.expectEqual(linux.E.PERM, writeWith(&h, f, 11, "X", o_append_w).?);
    try testing.expectEqualStrings("hello tail", h.read(f, 0, 64).body);
    // Setattr.
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_MODE;
    sa.mode = 0o600;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_GID;
    sa.gid = 1;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_ATIME | abi.FATTR_MTIME;
    sa.mtime = 7;
    try testing.expectEqual(linux.E.PERM, h.setattr(f, sa).errno().?);
    sa.valid = abi.FATTR_ATIME | abi.FATTR_ATIME_NOW | abi.FATTR_MTIME | abi.FATTR_MTIME_NOW;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, sa).errno());
    // The rest of the victim law.
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = "user.n", .value = "v", .flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .removexattr = .{ .name = "user.k" } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .unlink = .{ .name = "f" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "f", .newname = "g" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "victim", .newname = "f" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .link = .{ .oldnodeid = f, .newname = "lnk" } }, 1).errno().?);
    // The directory: entries in, none out.
    const new = try h.create(d, "new", 0o644);
    h.release(new);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .mkdir = .{ .name = "newdir", .mode = 0o755, .umask = 0 } }, d).errno());
    try testing.expectEqual(linux.E.PERM, h.call(.{ .unlink = .{ .name = "child" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rmdir = .{ .name = "newdir" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = d, .flags = 0, .name = "new", .newname = "new2" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = "new", .newname = "out" } }, d).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = d, .flags = 0, .name = "victim", .newname = "child" } }, 1).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename = .{ .newdir = d, .flags = 0, .name = "victim", .newname = "fresh" } }, 1).errno());
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rmdir = .{ .name = "d" } }, 1).errno().?);
    sa.valid = abi.FATTR_MODE;
    try testing.expectEqual(linux.E.PERM, h.setattr(d, sa).errno().?);
    // The fallocate hook (the handler's first line): preallocation alone.
    try h.fs.refuseFallocate(f, 0);
    try h.fs.refuseFallocate(f, 0x01); // FALLOC_FL_KEEP_SIZE
    try testing.expectError(error.PermissionDenied, h.fs.refuseFallocate(f, 0x02 | 0x01)); // PUNCH_HOLE | KEEP_SIZE
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_IMMUTABLE_FL, false));
    try testing.expectError(error.PermissionDenied, h.fs.refuseFallocate(f, 0x01));
    try h.fs.refuseFallocate(victim, 0x02 | 0x01);
}

test "inode flags: the served-open arm answers at the OPEN what may_open would — write intent on an immutable file EPERM, read-only passes; append-only: write intent without O_APPEND EPERM, with it passes, any O_TRUNC EPERM (under zero-message opens the kernel asks no OPEN and the WRITE/SETATTR answer)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    _ = h.write(f, 0, "hello", 0);
    h.release(f);
    const o_rdonly: u32 = @bitCast(linux.O{ .ACCMODE = .RDONLY });
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_IMMUTABLE_FL, false));
    try testing.expectEqual(linux.E.PERM, h.call(.{ .open = .{ .flags = o_wronly, .open_flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .open = .{ .flags = o_rdonly | O_TRUNC, .open_flags = 0 } }, f).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .open = .{ .flags = o_rdonly, .open_flags = 0 } }, f).errno());
    h.release(f);
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, f, inode_flags.FS_APPEND_FL, false));
    try testing.expectEqual(linux.E.PERM, h.call(.{ .open = .{ .flags = o_wronly, .open_flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .open = .{ .flags = o_append_w | O_TRUNC, .open_flags = 0 } }, f).errno().?);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .open = .{ .flags = o_append_w, .open_flags = 0 } }, f).errno());
    h.release(f);
    try testing.expectEqual(@as(u64, 5), (try h.getattr(f)).size);
}

fn flagIoctlAs(h: *Harness, ino: u64, cmd: u32, in: []const u8, out_size: u32, dir: bool, uid: u32) Loopback.Captured {
    const flags: u32 = if (dir) abi.FUSE_IOCTL_DIR else 0;
    return h.callAs(.{ .ioctl = .{ .in = .{ .fh = 0, .flags = flags, .cmd = cmd, .arg = 0, .in_size = @intCast(in.len), .out_size = out_size }, .data = in } }, ino, uid, uid, 7);
}

fn getFsxattr(h: *Harness, ino: u64, dir: bool) !inode_flags.Fsxattr {
    const c = flagIoctl(h, ino, inode_flags.FS_IOC_FSGETXATTR, &.{}, @sizeOf(inode_flags.Fsxattr), dir);
    if (c.errno()) |e| {
        std.debug.print("FS_IOC_FSGETXATTR: errno {t}\n", .{e});
        return error.TestUnexpectedErrno;
    }
    try testing.expectEqual(@as(usize, @sizeOf(inode_flags.Fsxattr)), c.body.len);
    return std.mem.bytesToValue(inode_flags.Fsxattr, c.body[0..@sizeOf(inode_flags.Fsxattr)]);
}

fn setFsxattrAs(h: *Harness, ino: u64, xflags: u32, projid: u32, dir: bool, uid: u32) ?linux.E {
    var x = inode_flags.Fsxattr.zero;
    x.fsx_xflags = xflags;
    x.fsx_projid = projid;
    return flagIoctlAs(h, ino, inode_flags.FS_IOC_FSSETXATTR, &std.mem.toBytes(x), 0, dir, uid).errno();
}

test "phase 1: alloc_bytes and st_blocks track pre-compression 4 KiB grain across empty, inline, sparse truncate, truncate-down, O_TRUNC, and survive concurrent metadata deltas (chmod/chown/link/unlink/setxattr/removexattr/ioctl)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.fs.inline_max = 16 * 1024;
    const f = try h.create(1, "f", 0o644);
    h.release(f);
    // Empty file: 0 alloc_bytes, 0 st_blocks.
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).blocks);
    // Sparse truncate-up of empty file: size grows, st_blocks stays 0.
    const sparse_len = h.fs.inline_max;
    var sa: abi.fuse_setattr_in = std.mem.zeroes(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    sa.size = sparse_len;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, sa).errno());
    try testing.expectEqual(sparse_len, (try h.getattr(f)).size);
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).blocks);
    // Write 100 B at offset 0: 4 KiB grain = 8 blocks of 512 B.
    const buf100: [100]u8 = @splat('a');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &buf100, 0).errno());
    try testing.expectEqual(@as(u64, 8), (try h.getattr(f)).blocks);
    // Write 5000 B: 8 KiB = 16 blocks.
    const buf5000: [5000]u8 = @splat('b');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &buf5000, 0).errno());
    try testing.expectEqual(@as(u64, 16), (try h.getattr(f)).blocks);
    // Concurrent (4a) metadata ops use stageDelta and NEVER clobber alloc_bytes.
    sa = std.mem.zeroes(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_MODE;
    sa.mode = 0o600;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, sa).errno());
    sa = std.mem.zeroes(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_UID | abi.FATTR_GID;
    sa.uid = 2000;
    sa.gid = 2000;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, sa).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .link = .{ .oldnodeid = f, .newname = "f_link" } }, 1).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f_link" } }, 1).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "user.k", .value = "v", .flags = 0 } }, f).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .removexattr = .{ .name = "user.k" } }, f).errno());
    try testing.expectEqual(@as(?linux.E, null), setFsxattrAs(&h, f, 0, 77, false, 0));
    try testing.expectEqual(@as(u64, 16), (try h.getattr(f)).blocks);
    // Truncate down to 100 B: 4 KiB = 8 blocks.
    sa = std.mem.zeroes(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    sa.size = 100;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, sa).errno());
    try testing.expectEqual(@as(u64, 8), (try h.getattr(f)).blocks);
    // Truncate up to inline_max: sparse tail charges 0, stays 8 blocks.
    sa.size = sparse_len;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f, sa).errno());
    try testing.expectEqual(@as(u64, 8), (try h.getattr(f)).blocks);
    // O_TRUNC drops size and alloc_bytes to 0.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .open = .{ .flags = o_wronly | O_TRUNC, .open_flags = 0 } }, f).errno());
    h.release(f);
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).size);
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).blocks);
}

test "phase 1: projid, PROJINHERIT ioctls (GETFLAGS/SETFLAGS + FSGETXATTR/FSSETXATTR), non-root/restricted EPERM, child inheritance (create/mkdir/mknod/symlink/whiteout), and cross-project EXDEV on rename/RENAME_EXCHANGE/link" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const p1 = try h.mkdir(1, "p1");
    const p2 = try h.mkdir(1, "p2");
    const plain = try h.mkdir(1, "plain");
    // Non-root (uid 1000) cannot set projid or PROJINHERIT; root (uid 0) can.
    try testing.expectEqual(linux.E.PERM, setFsxattrAs(&h, p1, inode_flags.FS_XFLAG_PROJINHERIT, 100, true, 1000).?);
    try testing.expectEqual(@as(?linux.E, null), setFsxattrAs(&h, p1, inode_flags.FS_XFLAG_PROJINHERIT, 100, true, 0));
    try testing.expectEqual(@as(?linux.E, null), setFsxattrAs(&h, p2, inode_flags.FS_XFLAG_PROJINHERIT, 200, true, 0));
    // No-op set by non-root passes.
    try testing.expectEqual(@as(?linux.E, null), setFsxattrAs(&h, p1, inode_flags.FS_XFLAG_PROJINHERIT, 100, true, 1000));
    // GETFLAGS and FSGETXATTR agree.
    try testing.expectEqual(inode_flags.FS_PROJINHERIT_FL, try getFlags(&h, p1, true));
    const x1 = try getFsxattr(&h, p1, true);
    try testing.expectEqual(inode_flags.FS_XFLAG_PROJINHERIT, x1.fsx_xflags);
    try testing.expectEqual(@as(u32, 100), x1.fsx_projid);
    // Restricted (immutable) inode refuses projid/PROJINHERIT change even for root.
    const imm = try h.create(1, "imm", 0o644);
    h.release(imm);
    try testing.expectEqual(@as(?linux.E, null), setFlags(&h, imm, inode_flags.FS_IMMUTABLE_FL, false));
    try testing.expectEqual(linux.E.PERM, setFsxattrAs(&h, imm, inode_flags.FS_XFLAG_IMMUTABLE, 42, false, 0).?);
    try testing.expectEqual(linux.E.PERM, setFsxattrAs(&h, imm, inode_flags.FS_XFLAG_IMMUTABLE | inode_flags.FS_XFLAG_PROJINHERIT, 0, false, 0).?);

    // Inheritance: create, mkdir, mknod, symlink inside p1.
    const f1 = try h.create(p1, "f1", 0o644);
    h.release(f1);
    const sub = try h.mkdir(p1, "sub");
    const fifo = (try h.entry(h.call(.{ .mknod = .{ .name = "fifo", .mode = S.IFIFO | 0o644, .rdev = 0, .umask = 0 } }, p1))).nodeid;
    const sym = (try h.entry(h.call(.{ .symlink = .{ .name = "sym", .link = "f1" } }, p1))).nodeid;
    const xf1 = try getFsxattr(&h, f1, false);
    try testing.expectEqual(@as(u32, 100), xf1.fsx_projid);
    try testing.expectEqual(@as(u32, 0), xf1.fsx_xflags);
    const xsub = try getFsxattr(&h, sub, true);
    try testing.expectEqual(@as(u32, 100), xsub.fsx_projid);
    try testing.expectEqual(inode_flags.FS_XFLAG_PROJINHERIT, xsub.fsx_xflags);
    try testing.expectEqual(@as(u32, 100), (try getFsxattr(&h, fifo, false)).fsx_projid);
    try testing.expectEqual(@as(u32, 100), (try getFsxattr(&h, sym, false)).fsx_projid);
    // Grandchild inside sub inherits 100 too.
    const gf = try h.create(sub, "gf", 0o644);
    h.release(gf);
    try testing.expectEqual(@as(u32, 100), (try getFsxattr(&h, gf, false)).fsx_projid);

    // Cross-project EXDEV on rename, RENAME_EXCHANGE, and link (even as root uid 0).
    const f2 = try h.create(p2, "f2", 0o644);
    h.release(f2);
    const fp = try h.create(plain, "fp", 0o644);
    h.release(fp);
    try testing.expectEqual(linux.E.XDEV, h.callAs(.{ .rename = .{ .newdir = p2, .flags = 0, .name = "f1", .newname = "moved" } }, p1, 0, 0, 7).errno().?);
    try testing.expectEqual(linux.E.XDEV, h.callAs(.{ .rename = .{ .newdir = p1, .flags = 0, .name = "fp", .newname = "moved" } }, plain, 0, 0, 7).errno().?);
    try testing.expectEqual(linux.E.XDEV, h.callAs(.{ .rename = .{ .newdir = p2, .flags = 2, .name = "f1", .newname = "f2" } }, p1, 0, 0, 7).errno().?); // RENAME_EXCHANGE
    try testing.expectEqual(linux.E.XDEV, h.callAs(.{ .rename = .{ .newdir = plain, .flags = 2, .name = "f1", .newname = "fp" } }, p1, 0, 0, 7).errno().?); // RENAME_EXCHANGE reverse direction (fp -> p1)
    try testing.expectEqual(linux.E.XDEV, h.callAs(.{ .link = .{ .oldnodeid = f1, .newname = "hard" } }, p2, 0, 0, 7).errno().?);
    try testing.expectEqual(linux.E.XDEV, h.callAs(.{ .link = .{ .oldnodeid = fp, .newname = "hard" } }, p1, 0, 0, 7).errno().?);
    // Same-project rename & link succeed; rename OUT of p1 into plain succeeds (and RENAME_WHITEOUT inherits p1's projid 100).
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .link = .{ .oldnodeid = f1, .newname = "f1_hard" } }, sub).errno());
    try testing.expectEqual(@as(?linux.E, null), h.callAs(.{ .rename = .{ .newdir = plain, .flags = 4, .name = "f1", .newname = "out_f1" } }, p1, 0, 0, 7).errno()); // RENAME_WHITEOUT
    const wo = (try h.entry(h.lookup(p1, "f1"))).nodeid;
    try testing.expectEqual(@as(u32, 100), (try getFsxattr(&h, wo, false)).fsx_projid);
    // out_f1 kept projid 100, so renaming it back into p1 succeeds!
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .rename = .{ .newdir = sub, .flags = 0, .name = "out_f1", .newname = "back" } }, plain).errno());
}

const Il0Stub = struct {
    calls: u32 = 0,
    fn synthesize(ctx: *anyopaque, out: *[ipc_wire.BLOB_LEN]u8) void {
        const self: *Il0Stub = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        @memset(out, 0);
        @memcpy(out[0..8], "SQZIL0\x00\x00");
        out[8] = 1;
    }
};

test "the il0 rendezvous xattr: ENODATA until the session host arms it; armed, GETXATTR answers the 312 B blob (size probe, ERANGE, the bytes), LISTXATTR filters it, SETXATTR/REMOVEXATTR refuse EPERM, and it is never stored" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    h.release(f);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .getxattr = .{ .name = ipc_wire.IL0_XATTR, .size = 0 } }, f).errno().?);
    var stub: Il0Stub = .{};
    h.fs.bindIl0(.{ .ctx = &stub, .synthesize = &Il0Stub.synthesize });
    const probe = h.call(.{ .getxattr = .{ .name = ipc_wire.IL0_XATTR, .size = 0 } }, f);
    try testing.expectEqual(@as(u32, ipc_wire.BLOB_LEN), (abi.decodeExact(abi.fuse_getxattr_out, probe.outBytes()) orelse return error.TestBadReply).size);
    try testing.expectEqual(linux.E.RANGE, h.call(.{ .getxattr = .{ .name = ipc_wire.IL0_XATTR, .size = 100 } }, f).errno().?);
    const got = h.call(.{ .getxattr = .{ .name = ipc_wire.IL0_XATTR, .size = 4096 } }, f);
    try testing.expectEqual(@as(usize, ipc_wire.BLOB_LEN), got.body.len);
    try testing.expectEqualStrings("SQZIL0\x00\x00", got.body[0..8]);
    try testing.expectEqual(@as(u32, 3), stub.calls);
    // The directory's root answers it too (the shim reads it off any fd of the mount).
    try testing.expectEqual(@as(usize, ipc_wire.BLOB_LEN), h.call(.{ .getxattr = .{ .name = ipc_wire.IL0_XATTR, .size = 4096 } }, 1).body.len);
    // Filtered from the list; EPERM on set/remove; nothing stored.
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = "user.a", .value = "alpha", .flags = 0 } }, f).errno());
    const list = h.call(.{ .listxattr = .{ .size = 256 } }, f);
    try testing.expect(std.mem.indexOf(u8, list.body, "il0") == null);
    try testing.expect(std.mem.indexOf(u8, list.body, "user.a\x00") != null);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = ipc_wire.IL0_XATTR, .value = "x", .flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .removexattr = .{ .name = ipc_wire.IL0_XATTR } }, f).errno().?);
    try testing.expectEqual(@as(?[]u8, null), try h.fs.xattrValue(try MemFs.localOf(f), ipc_wire.IL0_XATTR));
}

test "the xattr allowlist: user.* yes (minus user.squeezefs.*), security.* and trusted.* yes; layout / system.symlink / job:* / client:* / writer_claim / the format record no" {
    try testing.expect(MemFs.xattrNameAllowed("user.x"));
    try testing.expect(MemFs.xattrNameAllowed("user.mime_type"));
    try testing.expect(!MemFs.xattrNameAllowed("user.squeezefs.x"));
    try testing.expect(!MemFs.xattrNameAllowed("user.squeezefs.il0"));
    // The ONE user-settable name of the reserved family.
    try testing.expect(MemFs.xattrNameAllowed("user.squeezefs.gather"));
    try testing.expect(MemFs.xattrNameAllowed("security.capability"));
    try testing.expect(MemFs.xattrNameAllowed("trusted.x"));
    try testing.expect(!MemFs.xattrNameAllowed("layout"));
    try testing.expect(!MemFs.xattrNameAllowed("system.symlink"));
    try testing.expect(!MemFs.xattrNameAllowed("job:x"));
    try testing.expect(!MemFs.xattrNameAllowed("client:x"));
    try testing.expect(!MemFs.xattrNameAllowed("writer_claim"));
    try testing.expect(!MemFs.xattrNameAllowed("format_config"));
    try testing.expect(!MemFs.xattrNameAllowed("system.posix_acl_access"));
    try testing.expect(!MemFs.xattrNameAllowed(""));
}

/// A test renderer: a fixed payload per class, counting builds.
const FakeVirtual = struct {
    builds: u32 = 0,

    fn build(ctx: *anyopaque, class: virtual_inodes.Class, gpa: Allocator) Allocator.Error!virtual_inodes.Owned {
        const self: *FakeVirtual = @ptrCast(@alignCast(ctx));
        self.builds += 1;
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        out.writer.print("{{\"class\":\"{s}\",\"build\":{d}}}\n", .{ @tagName(class), self.builds }) catch return error.OutOfMemory;
        const buf = out.writer.buffer;
        const len = out.writer.end;
        out.writer.buffer = &.{};
        return .{ .buf = buf, .len = len };
    }

    fn face(self: *FakeVirtual) VirtualFace {
        return .{ .ctx = self, .build = build };
    }
};

test ".stats/.config/.trace: lookup-only generation inos (never listed, both TTLs 0, mode 0400 + mount uid/gid, size exact, blocks = ceil(size/512)); two lookups mint two frozen generations; open pins, reads slice, release + forget retire; a retired generation is ESTALE; unbound they are negative" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // Unbound: a plain negative lookup (the loopback has no renderer).
    try testing.expectEqual(@as(u64, 0), (try h.entry(h.lookup(1, ".stats"))).nodeid);
    var fake: FakeVirtual = .{};
    h.fs.bindVirtual(fake.face());
    h.fs.uid = 1234;
    h.fs.gid = 5678;
    const e1 = try h.entry(h.lookup(1, ".stats"));
    try testing.expect(virtual_inodes.isVirtualIno(e1.nodeid));
    try testing.expectEqual(virtual_inodes.Class.stats, virtual_inodes.classOf(e1.nodeid));
    try testing.expectEqual(@as(u64, 0), e1.entry_valid);
    try testing.expectEqual(@as(u32, 0), e1.entry_valid_nsec);
    try testing.expectEqual(@as(u64, 0), e1.attr_valid);
    try testing.expectEqual(@as(u32, S.IFREG | 0o400), e1.attr.mode);
    try testing.expectEqual(@as(u32, 1234), e1.attr.uid);
    try testing.expectEqual(@as(u32, 5678), e1.attr.gid);
    try testing.expectEqual(@as(u32, 1), e1.attr.nlink);
    const payload1 = "{\"class\":\"stats\",\"build\":1}\n";
    try testing.expectEqual(@as(u64, payload1.len), e1.attr.size);
    try testing.expectEqual(@as(u64, 1), e1.attr.blocks);
    try testing.expectEqual(@as(u32, 1), fake.builds);
    // A second lookup mints a DISTINCT generation; the first stays frozen.
    const e2 = try h.entry(h.lookup(1, ".config"));
    try testing.expect(e2.nodeid != e1.nodeid);
    try testing.expectEqual(virtual_inodes.Class.config, virtual_inodes.classOf(e2.nodeid));
    const a1 = try h.getattr(e1.nodeid);
    try testing.expectEqual(@as(u64, payload1.len), a1.size);
    // OPEN: DIRECT_IO, an fh of its own; READ slices the snapshot.
    const o = h.call(.{ .open = .{ .flags = 0, .open_flags = 0 } }, e1.nodeid);
    const oo = abi.decodeExact(abi.fuse_open_out, o.outBytes()) orelse return error.TestBadReply;
    const o_again = h.call(.{ .open = .{ .flags = 0, .open_flags = 0 } }, e1.nodeid);
    try testing.expect(abi.decodeExact(abi.fuse_open_out, o_again.outBytes()).?.fh != oo.fh);
    _ = h.call(.{ .release = .{ .fh = oo.fh + 1, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, e1.nodeid);
    try testing.expect(oo.open_flags & abi.FOPEN_DIRECT_IO != 0);
    try testing.expectEqualStrings(payload1, h.read(e1.nodeid, 0, 4096).body);
    try testing.expectEqualStrings("build\":1}\n", h.read(e1.nodeid, payload1.len - 10, 4096).body);
    try testing.expectEqual(@as(usize, 0), h.read(e1.nodeid, payload1.len, 4096).body.len);
    // A write-intent open is refused by the mode; every mutation refuses.
    try testing.expectEqual(linux.E.ACCES, h.call(.{ .open = .{ .flags = @bitCast(linux.O{ .ACCMODE = .WRONLY }), .open_flags = 0 } }, e1.nodeid).errno().?);
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    try testing.expectEqual(linux.E.ACCES, h.setattr(e1.nodeid, sa).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .setxattr = .{ .name = "user.x", .value = "v", .flags = 0 } }, e1.nodeid).errno().?);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .getxattr = .{ .name = "user.x", .size = 0 } }, e1.nodeid).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .unlink = .{ .name = ".stats" } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .mkdir = .{ .name = ".trace", .mode = 0o755, .umask = 0 } }, 1).errno().?);
    try testing.expectEqual(linux.E.PERM, h.call(.{ .rename = .{ .newdir = 1, .flags = 0, .name = ".config", .newname = "x" } }, 1).errno().?);
    // Never listed by readdir; the reserved cookies resume as the end.
    var buf: [512]u8 = undefined;
    const names = try h.readdirNames(1, 0, &buf);
    try testing.expect(std.mem.indexOf(u8, names, ".stats") == null and std.mem.indexOf(u8, names, ".config") == null);
    try testing.expectEqual(@as(usize, 0), (try h.readdirNames(1, virtual_inodes.READDIR_STATS_COOKIE, &buf)).len);
    // RELEASE drops the fh pin; FORGET the kernel's; the ring still holds it.
    h.release(e1.nodeid);
    h.forget(e1.nodeid, 1);
    try testing.expectEqual(@as(u64, payload1.len), (try h.getattr(e1.nodeid)).size);
    // Past the ring cap the first generation retires: ESTALE.
    var i: usize = 0;
    while (i < virtual_inodes.REGISTRY_CAP) : (i += 1) {
        const e = try h.entry(h.lookup(1, ".trace"));
        h.forget(e.nodeid, 1);
    }
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, e1.nodeid).errno().?);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .open = .{ .flags = 0, .open_flags = 0 } }, e1.nodeid).errno().?);
    try testing.expectEqual(linux.E.STALE, h.read(e1.nodeid, 0, 16).errno().?);
    // `.stats` in a subdirectory is an ordinary name.
    const d = try h.mkdir(1, "d");
    const sub = try h.create(d, ".stats", 0o644);
    try testing.expect(!virtual_inodes.isVirtualIno(sub));
    h.release(sub);
}

test "clone: an inline source copies its bytes into a NEW inode; a striped source's dest carries an identical map and every binding a SHARED +ref on BOTH owners (refcount 2) with nothing copied; a staged source and a directory refuse" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var tr = op_trace.OpTrace.begin(1, .other);
    defer tr.finish();
    var win: [64]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 1000, .gid = 1000, .pid = 7, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    // Inline.
    const f = try h.create(1, "f", 0o640);
    _ = h.write(f, 0, "hello clone", 0);
    h.release(f);
    const out = try h.fs.cloneFile(&c, f, 1, "f.clone");
    try testing.expect(out.dest_ino != f);
    try testing.expectEqual(@as(u64, 0), out.blocks_shared);
    try testing.expectEqual(@as(u64, 11), out.inline_bytes);
    try testing.expectEqualStrings("hello clone", h.read(out.dest_ino, 0, 64).body);
    const da = try h.getattr(out.dest_ino);
    try testing.expectEqual(@as(u64, 11), da.size);
    try testing.expectEqual(@as(u32, S.IFREG | 0o640), da.mode);
    // The dest is independent: a write to it leaves the source alone.
    _ = h.write(out.dest_ino, 0, "HELLO", 0);
    try testing.expectEqualStrings("hello clone", h.read(f, 0, 64).body);
    // Striped: a hand-laid two-block map on a fresh inode (the volume-less
    // data face never writes one; the refs plane is the store's).
    const g = try h.create(1, "g", 0o644);
    h.release(g);
    const gl = try MemFs.localOf(g);
    const chunk = layout.DEFAULT_CHUNK;
    const entries = [_]layout.MapEntryWire{
        (layout.MapEntry{ .block = 0, .mapping = Mapping.wholeBlock(0x10, 3 * chunk, 1) }).encode(),
        (layout.MapEntry{ .block = 1, .mapping = Mapping.wholeBlock(0x10, 9 * chunk, 1) }).encode(),
    };
    {
        const t = try h.store.begin(@src());
        const enc = try Layout.stripedInline(2 * chunk, &entries).encodeAlloc(testing.allocator);
        defer testing.allocator.free(enc);
        const k = try h.fs.xattrKeyFor(gl, LAYOUT_XATTR);
        try h.fs.stageXattrPut(t, &k.k, LAYOUT_XATTR, enc);
        var gv = try h.fs.readInode(gl);
        gv.size = 2 * chunk;
        try t.stagePut(key.TREE_INODES, &key.inodeKey(gl), &gv.encode());
        try block_refs.stageOps(t, &.{ block_refs.taken(.{ .vol_tag = 0x10, .block_idx = 3, .owner_ino = gl, .block_index = 0 }), block_refs.taken(.{ .vol_tag = 0x10, .block_idx = 9, .owner_ino = gl, .block_index = 1 }) });
        try h.store.commit(t);
    }
    const refs_before = h.store.countKind(key.TREE_BLOCK_REFS);
    const sout = try h.fs.cloneFile(&c, g, 1, "g.clone");
    try testing.expectEqual(@as(u64, 2), sout.blocks_shared);
    try testing.expectEqual(@as(u64, 0), sout.inline_bytes);
    const dl = try MemFs.localOf(sout.dest_ino);
    try testing.expectEqual(@as(u64, 2 * chunk), (try h.getattr(sout.dest_ino)).size);
    // The maps are identical.
    const src_rec = (try h.fs.readLayout(gl)).?;
    defer testing.allocator.free(src_rec.value);
    const dst_rec = (try h.fs.readLayout(dl)).?;
    defer testing.allocator.free(dst_rec.value);
    try testing.expectEqualSlices(u8, src_rec.value, dst_rec.value);
    // refcount 1 → 2 per block, every record SHARED.
    try testing.expectEqual(refs_before + 2, h.store.countKind(key.TREE_BLOCK_REFS));
    for ([_]u64{ 3, 9 }) |blk| {
        for ([_]u64{ gl, dl }) |owner| {
            const idx: u32 = if (blk == 3) 0 else 1;
            const rk = key.blockRefKey(0x10, blk, owner, idx);
            const v = (try h.store.lookup(testing.allocator, key.TREE_BLOCK_REFS, &rk)).?;
            defer testing.allocator.free(v);
            try testing.expect((try record.BlockRefValue.decode(v)).shared);
        }
    }
    // Refusals: a directory, a staged source.
    const d = try h.mkdir(1, "d");
    try testing.expectError(error.NotAFile, h.fs.cloneFile(&c, d, 1, "d.clone"));
    const st = try h.create(1, "s", 0o644);
    h.release(st);
    const sl = try MemFs.localOf(st);
    {
        const t = try h.store.begin(@src());
        const enc = try Layout.staged(100, layout.zero_file_id, null).encodeAlloc(testing.allocator);
        defer testing.allocator.free(enc);
        const k = try h.fs.xattrKeyFor(sl, LAYOUT_XATTR);
        try h.fs.stageXattrPut(t, &k.k, LAYOUT_XATTR, enc);
        try h.store.commit(t);
    }
    try testing.expectError(error.StagedSource, h.fs.cloneFile(&c, st, 1, "s.clone"));
    try testing.expectEqual(@as(u64, 0), (try h.entry(h.lookup(1, "s.clone"))).nodeid);
    // A clone onto an existing name is EEXIST; onto a virtual name EPERM.
    try testing.expectError(error.PathAlreadyExists, h.fs.cloneFile(&c, f, 1, "f.clone"));
    try testing.expectError(error.PermissionDenied, h.fs.cloneFile(&c, f, 1, ".stats"));
}

test "clone: tree-mapped (kvmap) source clones chunked across >512 blocks, skips unwritten, excludes swept residue, and writes SHARED +refs on both owners" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var tr = op_trace.OpTrace.begin(1, .other);
    defer tr.finish();
    var win: [64]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 1000, .gid = 1000, .pid = 7, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };

    const src = try h.create(1, "big", 0o644);
    h.release(src);
    const sl = try MemFs.localOf(src);
    const chunk = layout.DEFAULT_CHUNK;
    const size = 800 * chunk;
    // Populate kvmap: run [0, 600), point at 700, unwritten at 750, and a swept
    // residue point at 850 above the live sweep cursor 800.
    {
        const t = try h.store.begin(@src());
        try kvmap.stagePut(t, sl, .{ .index = 0, .len = 600, .vol_tag = 0x10, .offset = 10 * chunk, .incarnation = 1 });
        try kvmap.stagePut(t, sl, kvmap.Rec.point(700, Mapping.wholeBlock(0x20, 50 * chunk, 5)));
        try kvmap.stagePut(t, sl, kvmap.Rec.point(750, Mapping.unwrittenBlock(0x10, 900 * chunk, 1)));
        try kvmap.stagePut(t, sl, kvmap.Rec.point(850, Mapping.wholeBlock(0x10, 950 * chunk, 1)));
        const enc = try Layout.stripedKvmap(size, 800, kvmap.FIRST_MAP_GEN).encodeAlloc(testing.allocator);
        defer testing.allocator.free(enc);
        const k = try h.fs.xattrKeyFor(sl, LAYOUT_XATTR);
        try h.fs.stageXattrPut(t, &k.k, LAYOUT_XATTR, enc);
        var sv = try h.fs.readInode(sl);
        sv.size = size;
        try t.stagePut(key.TREE_INODES, &key.inodeKey(sl), &sv.encode());
        var b: u32 = 0;
        while (b < 600) : (b += 1) {
            try block_refs.stageOps(t, &.{block_refs.taken(.{ .vol_tag = 0x10, .block_idx = 10 + b, .owner_ino = sl, .block_index = b })});
        }
        try block_refs.stageOps(t, &.{
            block_refs.taken(.{ .vol_tag = 0x20, .block_idx = 50, .owner_ino = sl, .block_index = 700 }),
            block_refs.taken(.{ .vol_tag = 0x10, .block_idx = 900, .owner_ino = sl, .block_index = 750 }),
            block_refs.taken(.{ .vol_tag = 0x10, .block_idx = 950, .owner_ino = sl, .block_index = 850 }),
        });
        try h.store.commit(t);
    }

    const refs_before = h.store.countKind(key.TREE_BLOCK_REFS);
    const out = try h.fs.cloneFile(&c, src, 1, "big.clone");
    try testing.expectEqual(@as(u64, 601), out.blocks_shared);
    try testing.expectEqual(@as(u64, 0), out.inline_bytes);
    const dl = try MemFs.localOf(out.dest_ino);
    try testing.expectEqual(size, (try h.getattr(out.dest_ino)).size);

    const drec = (try h.fs.readLayout(dl)).?;
    defer testing.allocator.free(drec.value);
    try testing.expect(drec.layout.isKvmap());
    try testing.expectEqual(@as(?u32, null), drec.layout.kvmapHead().?.sweep);
    try testing.expectEqual(size, drec.layout.size);

    const ms = kvmap.Store.from(MemStore, &h.store);
    const rep = try kvmap.verifyBlockMap(ms, testing.allocator, dl, chunk);
    try testing.expectEqual(@as(u64, 601), rep.indices);
    try testing.expectEqual(@as(u64, 0), rep.run_foreign_shadows);
    // Spot-check shared mappings, skipped unwritten, and excluded sweep residue.
    try testing.expectEqual(Mapping.wholeBlock(0x10, 10 * chunk, 1), (try kvmap.lookup(ms, testing.allocator, dl, 0, chunk)).?);
    try testing.expectEqual(Mapping.wholeBlock(0x10, 609 * chunk, 600), (try kvmap.lookup(ms, testing.allocator, dl, 599, chunk)).?);
    try testing.expectEqual(Mapping.wholeBlock(0x20, 50 * chunk, 5), (try kvmap.lookup(ms, testing.allocator, dl, 700, chunk)).?);
    try testing.expectEqual(@as(?Mapping, null), try kvmap.lookup(ms, testing.allocator, dl, 650, chunk));
    try testing.expectEqual(@as(?Mapping, null), try kvmap.lookup(ms, testing.allocator, dl, 750, chunk));
    try testing.expectEqual(@as(?Mapping, null), try kvmap.lookup(ms, testing.allocator, dl, 850, chunk));
    // Exactly 601 new durable refs added, all SHARED on both src and dest.
    try testing.expectEqual(refs_before + 601, h.store.countKind(key.TREE_BLOCK_REFS));
    for ([_]struct { vol: u64, blk: u64, idx: u32 }{
        .{ .vol = 0x10, .blk = 10, .idx = 0 },
        .{ .vol = 0x10, .blk = 609, .idx = 599 },
        .{ .vol = 0x20, .blk = 50, .idx = 700 },
    }) |chk| {
        for ([_]u64{ sl, dl }) |owner| {
            const rk = key.blockRefKey(chk.vol, chk.blk, owner, chk.idx);
            const v = (try h.store.lookup(testing.allocator, key.TREE_BLOCK_REFS, &rk)).?;
            defer testing.allocator.free(v);
            try testing.expect((try record.BlockRefValue.decode(v)).shared);
        }
    }
}

test "FUSE_COPY_FILE_RANGE: inline copy, EOF, overlap EINVAL, flags EINVAL, dir EISDIR, immutable EPERM, plus striped zero-DMA CoW, idempotent re-clone, and inline-to-kvmap crossing" {
    // 1. Volume-less inline + POSIX edge cases through lifecycle.
    {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        const a = try h.create(1, "a", 0o644);
        const b = try h.create(1, "b", 0o644);
        const dir = try h.mkdir(1, "d");
        _ = h.write(a, 0, "0123456789abcdef", 0);

        const cfr = struct {
            fn call(hh: *Harness, ino_in: u64, off_in: u64, ino_out: u64, off_out: u64, len: u64, flags: u64) Loopback.Captured {
                return hh.call(.{ .copy_file_range = .{
                    .fh_in = 1,
                    .off_in = off_in,
                    .nodeid_out = ino_out,
                    .fh_out = 2,
                    .off_out = off_out,
                    .len = len,
                    .flags = flags,
                } }, ino_in);
            }
        }.call;

        // Invalid flags -> EINVAL; directory -> EISDIR; self-overlap -> EINVAL.
        try testing.expectEqual(linux.E.INVAL, cfr(&h, a, 0, b, 0, 4, 1).errno().?);
        try testing.expectEqual(linux.E.ISDIR, cfr(&h, dir, 0, b, 0, 4, 0).errno().?);
        try testing.expectEqual(linux.E.ISDIR, cfr(&h, a, 0, dir, 0, 4, 0).errno().?);
        try testing.expectEqual(linux.E.INVAL, cfr(&h, a, 2, a, 4, 4, 0).errno().?);

        // Partial copy + EOF past src size.
        const r1 = cfr(&h, a, 4, b, 2, 6, 0);
        try testing.expectEqual(@as(?linux.E, null), r1.errno());
        try testing.expectEqual(@as(u32, 6), abi.decodeExact(abi.fuse_write_out, r1.outBytes()).?.size);
        try testing.expectEqualSlices(u8, "\x00\x00456789", h.read(b, 0, 16).body);

        const r_eof = cfr(&h, a, 100, b, 0, 16, 0);
        try testing.expectEqual(@as(?linux.E, null), r_eof.errno());
        try testing.expectEqual(@as(u32, 0), abi.decodeExact(abi.fuse_write_out, r_eof.outBytes()).?.size);

        // Disjoint self-copy succeeds.
        const r_self = cfr(&h, a, 0, a, 16, 4, 0);
        try testing.expectEqual(@as(?linux.E, null), r_self.errno());
        try testing.expectEqual(@as(u32, 4), abi.decodeExact(abi.fuse_write_out, r_self.outBytes()).?.size);
        try testing.expectEqualStrings("0123456789abcdef0123", h.read(a, 0, 32).body);

        // Immutable destination refuses EPERM.
        const bl = try MemFs.localOf(b);
        {
            const t = try h.store.begin(@src());
            var bv = try h.fs.readInode(bl);
            bv.flags |= record.INODE_FLAG_IMMUTABLE;
            try t.stagePut(key.TREE_INODES, &key.inodeKey(bl), &bv.encode());
            try h.store.commit(t);
        }
        try testing.expectEqual(linux.E.PERM, cfr(&h, a, 0, b, 0, 4, 0).errno().?);
        h.release(a);
        h.release(b);
    }

    // 2. Striped zero-DMA CoW + idempotent re-clone + inline-to-kvmap crossing
    //    via SettlingData.
    {
        const H = HarnessOf(SettlingData);
        var h: H = undefined;
        try h.init();
        defer h.deinit();
        defer h.data.deinit();
        h.data.store = &h.store;

        const src = try h.create(1, "s", 0o644);
        const dst = try h.create(1, "d", 0o644);
        const sl = try H.Fs.localOf(src);
        const dl = try H.Fs.localOf(dst);
        const bs = layout.DEFAULT_CHUNK;

        // Seed src with 40 striped blocks (fits inlineMapCap=64) and dst with 40
        // different blocks at [0..40). Copying src [0..40) to dst [40..80) crosses
        // dst past inlineMapCap (80 > 64) into kvmap with zero DMA writes.
        var src_entries: [40]layout.MapEntryWire = undefined;
        var dst_entries: [40]layout.MapEntryWire = undefined;
        for (0..40) |i| {
            src_entries[i] = (layout.MapEntry{ .block = @intCast(i), .mapping = Mapping.wholeBlock(0x10, (@as(u64, i) + 1) * bs, 1) }).encode();
            dst_entries[i] = (layout.MapEntry{ .block = @intCast(i), .mapping = Mapping.wholeBlock(0x10, (@as(u64, i) + 100) * bs, 1) }).encode();
        }
        {
            const t = try h.store.begin(@src());
            const senc = try Layout.stripedInline(40 * bs, &src_entries).encodeAlloc(testing.allocator);
            defer testing.allocator.free(senc);
            const sk = try h.fs.xattrKeyFor(sl, LAYOUT_XATTR);
            try h.fs.stageXattrPut(t, &sk.k, LAYOUT_XATTR, senc);
            var sv = try h.fs.readInode(sl);
            sv.size = 40 * bs;
            try t.stagePut(key.TREE_INODES, &key.inodeKey(sl), &sv.encode());

            const denc = try Layout.stripedInline(40 * bs, &dst_entries).encodeAlloc(testing.allocator);
            defer testing.allocator.free(denc);
            const dk = try h.fs.xattrKeyFor(dl, LAYOUT_XATTR);
            try h.fs.stageXattrPut(t, &dk.k, LAYOUT_XATTR, denc);
            var dv = try h.fs.readInode(dl);
            dv.size = 40 * bs;
            try t.stagePut(key.TREE_INODES, &key.inodeKey(dl), &dv.encode());
            for (0..40) |i| {
                try block_refs.stageOps(t, &.{
                    block_refs.taken(.{ .vol_tag = 0x10, .block_idx = i + 1, .owner_ino = sl, .block_index = @intCast(i) }),
                    block_refs.taken(.{ .vol_tag = 0x10, .block_idx = i + 100, .owner_ino = dl, .block_index = @intCast(i) }),
                });
            }
            try h.store.commit(t);
        }

        // First: inline-map CoW copy of src[0..4) into a fresh empty file `e`,
        // then idempotent re-clone onto the exact same range of `e` (0 new pins!).
        const e = try h.create(1, "e", 0o644);
        const cow0 = fuse_copy_file_range_cow_blocks.load();
        const r_cow = h.call(.{ .copy_file_range = .{ .fh_in = 1, .off_in = 0, .nodeid_out = e, .fh_out = 2, .off_out = 0, .len = 4 * bs, .flags = 0 } }, src);
        try testing.expectEqual(@as(?linux.E, null), r_cow.errno());
        try testing.expectEqual(@as(u32, @intCast(4 * bs)), abi.decodeExact(abi.fuse_write_out, r_cow.outBytes()).?.size);
        try testing.expectEqual(@as(u64, 4), h.data.clone_pins);
        try testing.expectEqual(@as(u64, 0), h.data.clone_unpins);
        try testing.expectEqual(@as(usize, 0), h.data.writes.items.len);
        try testing.expectEqual(cow0 + 4, fuse_copy_file_range_cow_blocks.load());
        // Re-cloning the exact same blocks onto `e` is idempotent: 0 extra pins, 0 frees!
        const r_idem = h.call(.{ .copy_file_range = .{ .fh_in = 1, .off_in = 0, .nodeid_out = e, .fh_out = 2, .off_out = 0, .len = 4 * bs, .flags = 0 } }, src);
        try testing.expectEqual(@as(?linux.E, null), r_idem.errno());
        try testing.expectEqual(@as(u64, 4), h.data.clone_pins);
        try testing.expectEqual(@as(usize, 0), h.data.freed.items.len);

        // Second: copy src[0..40) onto dst[40..80) -> crosses dst from inline map to kvmap!
        const r_cross = h.call(.{ .copy_file_range = .{ .fh_in = 1, .off_in = 0, .nodeid_out = dst, .fh_out = 2, .off_out = 40 * bs, .len = 40 * bs, .flags = 0 } }, src);
        try testing.expectEqual(@as(?linux.E, null), r_cross.errno());
        try testing.expectEqual(@as(u32, @intCast(40 * bs)), abi.decodeExact(abi.fuse_write_out, r_cross.outBytes()).?.size);
        try testing.expectEqual(@as(u64, 44), h.data.clone_pins);
        try testing.expectEqual(@as(u64, 80 * bs), (try h.getattr(dst)).size);
        const drec = (try h.fs.readLayout(dl)).?;
        defer testing.allocator.free(drec.value);
        try testing.expect(drec.layout.isKvmap());
        const ms = kvmap.Store.from(MemStore, &h.store);
        try testing.expectEqual(Mapping.wholeBlock(0x10, 100 * bs, 1), (try kvmap.lookup(ms, testing.allocator, dl, 0, bs)).?);
        try testing.expectEqual(Mapping.wholeBlock(0x10, 139 * bs, 1), (try kvmap.lookup(ms, testing.allocator, dl, 39, bs)).?);
        try testing.expectEqual(Mapping.wholeBlock(0x10, 1 * bs, 1), (try kvmap.lookup(ms, testing.allocator, dl, 40, bs)).?);
        try testing.expectEqual(Mapping.wholeBlock(0x10, 40 * bs, 1), (try kvmap.lookup(ms, testing.allocator, dl, 79, bs)).?);

        h.release(src);
        h.release(dst);
        h.release(e);
    }
}

test "POSIX: fsync reaches the store's barrier; statfs reports the heap in pages, NAME_MAX and the ino space; opendir refuses a file; open refuses a directory" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .fsync = .{ .fh = 1, .datasync = false } }, f).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .fsyncdir = .{ .fh = 1, .datasync = true } }, 1).errno());
    try testing.expectEqual(@as(u64, 2), h.store.fsyncs);
    const st = abi.decodeExact(abi.fuse_statfs_out, h.call(.statfs, 1).outBytes()) orelse return error.TestBadReply;
    try testing.expectEqual(@as(u64, (64 << 20) / 4096), st.st.blocks);
    try testing.expectEqual(@as(u64, (48 << 20) / 4096), st.st.bfree);
    try testing.expectEqual(@as(u32, 255), st.st.namelen);
    try testing.expectEqual(@as(u32, 4096), st.st.bsize);
    try testing.expect(st.st.ffree < st.st.files);
    try testing.expectEqual(linux.E.NOTDIR, h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.ISDIR, h.call(.{ .open = .{ .flags = 0, .open_flags = 0 } }, 1).errno().?);
    const od = h.call(.{ .opendir = .{ .flags = 0, .open_flags = 0 } }, 1);
    try testing.expectEqual(@as(?linux.E, null), od.errno());
    _ = h.call(.{ .releasedir = .{ .fh = 1, .flags = 0, .release_flags = 0, .lock_owner = 0 } }, 1);
    // ENOSYS for the rung-4 and never ops; access under default_permissions.
    try testing.expectEqual(linux.E.NOSYS, h.call(.{ .access = .{ .mask = 4 } }, 1).errno().?);
    // fallocate is served (charter §6.6): a zero length is the VFS's EINVAL.
    try testing.expectEqual(linux.E.INVAL, h.call(.{ .fallocate = abi.zeroed(abi.fuse_fallocate_in) }, f).errno().?);
    h.release(f);
}

test "the parked joiner's `.stats` under a dead manager (rung 10 item 5a): getattr(1) whose token serve refuses retryable (the root's holder dead) is served off the divert's last root entry — the exemption the -o ro fail-stop gate grants getattr(1); with no root ever served the move gate retries the refusal and answers EIO past the lattice's deadline (decision 0003 §X.1: never EAGAIN); another ino never falls back" {
    const H = HarnessOf(NoData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    // A divert whose every slot is a DEAD holder's: the serve refuses
    // HolderUnreachable before any dial.
    const Dead = struct {
        fn homeOf(_: *anyopaque, _: u16) read_divert.Home {
            return .{ .dead = .{ .holder = 4 } };
        }
        fn refresh(_: *anyopaque, _: u16, _: u32) read_divert.Home {
            return .{ .dead = .{ .holder = 4 } };
        }
        fn dial(_: *anyopaque, _: u64, _: u32) ?read_divert.cache.Link {
            return null;
        }
    };
    var marker: u8 = 0;
    var d = read_divert.Divert.init(testing.allocator, testing.io, .{ .ctx = &marker, .homeOf = &Dead.homeOf, .refresh = &Dead.refresh, .dial = &Dead.dial }, 1, 0, read_divert.cache.RecallSink.none, read_divert.cache.SelfLease.always, read_divert.cache.recordsBudgetBytes(0));
    defer d.deinit();
    h.fs.bindDivert(&d);
    // The product's move gate in front: a dead holder that never resolves
    // within the lattice's deadline is EIO, loud.
    var mv = sym_slots.moves.Moves.init(testing.io);
    var gate: move_gate.MoveGate = .{ .inner = filesystem.Filesystem.of(H.Fs, &h.fs), .moves = &mv, .deadline_ns = 3 * sym_slots.moves.REPOLL_MIN_NS };
    h.d = LoopDispatcher.init(&h.lb, .{ .fs = gate.filesystem(), .io = testing.io, .registry = &h.reg, .guards = &h.guards, .opens = &h.opens });
    // No root ever served under a token: retried, then EIO.
    try testing.expectEqual(@as(?linux.E, .IO), h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, 1).errno());
    // The last root entry: served, with its words.
    d.last_root = .{ .mode = S.IFDIR | 0o755, .nlink = 9, .mtime = 777 * std.time.ns_per_s, .ctime = 777 * std.time.ns_per_s };
    const served0 = read_divert.stats.dlm_token_root_served_last.load();
    const a = try h.getattr(1);
    try testing.expectEqual(@as(u32, 9), a.nlink);
    try testing.expectEqual(@as(u64, 777), a.mtime);
    try testing.expectEqual(served0 + 1, read_divert.stats.dlm_token_root_served_last.load());
    // Any other ino under the dead holder: retried, then EIO.
    try testing.expectEqual(@as(?linux.E, .IO), h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, 2).errno());
    try testing.expectEqual(served0 + 1, read_divert.stats.dlm_token_root_served_last.load());
}

test "unlinked-open file: readable until the final FORGET; the forget gathers the corpse; the drain destroys inode + layout in ONE commit; open_count_stranded stays 0 and the open table closes" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const inodes0 = h.store.countKind(key.TREE_INODES);
    const xattrs0 = h.store.countKind(key.TREE_XATTRS);
    const f = try h.create(1, "f", 0o644);
    _ = h.write(f, 0, "payload", 0);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    // Open and unlinked: still readable, nlink 0.
    try testing.expectEqual(@as(u32, 0), (try h.getattr(f)).nlink);
    try testing.expectEqualStrings("payload", h.read(f, 0, 64).body);
    try testing.expectEqual(inodes0 + 1, h.store.countKind(key.TREE_INODES));
    h.release(f);
    const commits0 = h.store.commits;
    const stranded0 = counters.tripwireCount("open_count_stranded");
    // The CREATE counted one lookup reference; the final FORGET evicts it.
    h.forget(f, 1);
    try testing.expectEqual(stranded0, counters.tripwireCount("open_count_stranded"));
    try testing.expectEqual(@as(?open_table.Entry, null), h.opens.get(f));
    // Gathered, not yet destroyed (the batch is 64).
    try testing.expectEqual(inodes0 + 1, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 1), h.fs.reclaim.items.len);
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    try h.fs.reclaimDrain(&c);
    tr.finish();
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(inodes0, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(xattrs0, h.store.countKind(key.TREE_XATTRS));
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f).errno().?);
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
    // A forget of a LIVE inode never gathers.
    const g = try h.create(1, "g", 0o644);
    h.release(g);
    h.forget(g, 1);
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
    try testing.expectEqual(@as(u64, 0), h.opens.openCount());
}

test "a FORGET that fills the corpse gather destroys nothing on the forgetting thread — the full batch is the reclaim cadence's (the FUSE drain worker runs every ring FORGET inline, and its thread drives its handler lane and its ring: a destroy parked there — a node read's single flight, the layout lock, the commit — parks every fiber of the lane with it; the kamrui mdtest wedge: one create parked at `handler_entry`, the umount behind it)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const inodes0 = h.store.countKind(key.TREE_INODES);
    var corpses: [RECLAIM_BATCH]u64 = undefined;
    var name_buf: [16]u8 = undefined;
    for (&corpses, 0..) |*ino, i| {
        const name = try std.fmt.bufPrint(&name_buf, "c{d}", .{i});
        ino.* = try h.create(1, name, 0o644);
        try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = name } }, 1).errno());
        h.release(ino.*);
    }
    const commits0 = h.store.commits;
    for (corpses) |ino| h.forget(ino, 1);
    // The 64th corpse filled the batch: gathered, none destroyed here, the
    // cadence woken (its permit stands).
    try testing.expectEqual(commits0, h.store.commits);
    var wake = h.fs.reclaim_wake.notified();
    try testing.expect(wake.enable(testing.io));
    try testing.expectEqual(@as(usize, RECLAIM_BATCH), h.fs.reclaim.items.len);
    try testing.expectEqual(inodes0 + RECLAIM_BATCH, h.store.countKind(key.TREE_INODES));
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    // A tail corpse past the batch: the wake's drain takes full batches only.
    const tail = try h.create(1, "tail", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "tail" } }, 1).errno());
    h.release(tail);
    h.forget(tail, 1);
    const commits1 = h.store.commits;
    try h.fs.reclaimDrainFull(&c);
    // The wake's drain: the whole batch in ONE destroy entry, the tail kept.
    try testing.expectEqual(commits1 + 1, h.store.commits);
    try testing.expectEqual(inodes0 + 1, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 1), h.fs.reclaim.items.len);
    try h.fs.reclaimDrainFull(&c);
    try testing.expectEqual(@as(usize, 1), h.fs.reclaim.items.len);
    // The tick's drain takes the tail.
    try h.fs.reclaimDrain(&c);
    tr.finish();
    try testing.expectEqual(commits1 + 2, h.store.commits);
    try testing.expectEqual(inodes0, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
}

test "the corpse gather is the data plane's upstream supply (decision 0003 §CR): pending from the gather until the pass that destroys it returns, a corpse the full heap defers still pending; the kick wakes the cadence once and its drain takes the tail under a batch before the tick" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const up = h.fs.corpseUpstream();
    try testing.expect(!up.pending(up.ctx));
    const inodes0 = h.store.countKind(key.TREE_INODES);
    var name_buf: [16]u8 = undefined;
    for (0..3) |i| {
        const name = try std.fmt.bufPrint(&name_buf, "k{d}", .{i});
        const ino = try h.create(1, name, 0o644);
        try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = name } }, 1).errno());
        h.release(ino);
        h.forget(ino, 1);
    }
    try testing.expectEqual(@as(usize, 3), h.fs.reclaim.items.len);
    try testing.expect(up.pending(up.ctx));
    try testing.expectEqual(@as(u64, 3), fuse_reclaim_gathered.load());
    // The kick: the cadence's permit stands, the flag consumed once.
    up.kick(up.ctx);
    up.kick(up.ctx);
    var wake = h.fs.reclaim_wake.notified();
    try testing.expect(wake.enable(testing.io));
    try testing.expect(h.fs.takeCorpseKick());
    try testing.expect(!h.fs.takeCorpseKick());
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    // The full-batch drain leaves the tail; the kicked drain takes it.
    try h.fs.reclaimDrainFull(&c);
    try testing.expect(up.pending(up.ctx));
    const kicked0 = fuse_reclaim_kicked_drains.load();
    try h.fs.reclaimDrainKicked(&c);
    tr.finish();
    try testing.expectEqual(kicked0 + 1, fuse_reclaim_kicked_drains.load());
    try testing.expectEqual(inodes0, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
    try testing.expect(!up.pending(up.ctx));
    try testing.expectEqual(@as(u64, 0), fuse_reclaim_gathered.load());
}

test "THE DELETE discards a corpse's custody and never lands it (the owner's ruling 2026-11-02, decision 0003 §DC): the FORGET that proves a corpse — nlink 0, the kernel's last reference returned — hands it to the data plane's discard at once; a live file's forget and a deferred judgement (the try-only read refused) discard nothing there; the destroy re-judges every gathered ino, discards each corpse's custody before its plan — the striped kind named, a staged corpse's resident named by its key, nothing landed through the truncate's settle — and clears the delete's mark of an ino it finds live" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    const lf = try H.Fs.localOf(f);
    const d = try h.create(1, "d", 0o644);
    const ld = try H.Fs.localOf(d);
    const g = try h.create(1, "g", 0o644);
    const e = try h.create(1, "e", 0o644);
    const le = try H.Fs.localOf(e);
    try h.data.publishStriped(lf, 1 << 20, null, Mapping.wholeBlock(0x11, 0, 1));
    const fid: layout.FileId = @splat(9);
    try fiemapPublish(&h, ld, Layout.staged(100, fid, null), &.{});
    h.data.custody_of = lf;
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "d" } }, 1).errno());
    for ([_]u64{ f, d, g, e }) |x| h.release(x);
    // A live file's last forget: nothing discarded, nothing gathered.
    h.forget(g, 1);
    try testing.expectEqual(@as(usize, 0), h.data.deletes.items.len);
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
    // f's FORGET proves its corpse: its custody discarded at once.
    h.forget(f, 1);
    try testing.expectEqualSlices(u64, &.{lf}, h.data.deletes.items);
    try testing.expectEqual(@as(?u64, null), h.data.custody_of);
    // d's and e's reads refused: gathered unjudged, nothing discarded.
    h.store.try_only_refusals = 1;
    h.forget(d, 1);
    h.store.try_only_refusals = 1;
    h.forget(e, 1);
    try testing.expectEqualSlices(u64, &.{lf}, h.data.deletes.items);
    try testing.expectEqual(@as(usize, 3), h.fs.reclaim.items.len);
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    try h.fs.reclaimDrain(&c);
    tr.finish();
    // The two corpses discarded (f striped; d staged, its resident named),
    // the live e's mark cleared, nothing landed.
    try testing.expectEqual(@as(usize, 2), h.data.destroy_discards.items.len);
    for (h.data.destroy_discards.items) |x| {
        if (x.ino == lf) {
            try testing.expect(x.striped);
            try testing.expectEqual(@as(?staging.StagingKey, null), x.staged);
        } else {
            try testing.expectEqual(ld, x.ino);
            try testing.expect(!x.striped);
            try testing.expect(x.staged.?.eql(staging.StagingKey.init(fid, ld)));
        }
    }
    try testing.expectEqualSlices(u64, &.{le}, h.data.cleared.items);
    try testing.expectEqual(@as(u32, 0), h.data.flushes);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f).errno().?);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, d).errno().?);
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
}

/// A wire's faces as `KvFs.ForeignWatch` sees them, recorded: the
/// registration filter's answer (`may`) and what the delete had done when
/// it read it; the kernel views dropped.
fn DeleteWatch(comptime H: type) type {
    return struct {
        h: *H,
        may: bool = true,
        looks: u32 = 0,
        registered_at_look: bool = false,
        discards_at_look: usize = 0,
        dropped: [8]u64 = @splat(0),
        n_dropped: usize = 0,

        const W = @This();

        fn held(_: *anyopaque, _: u64) bool {
            return false;
        }
        fn mayHold(ctx: *anyopaque, local: u64) bool {
            const w: *W = @ptrCast(@alignCast(ctx));
            w.looks += 1;
            w.registered_at_look = w.h.fs.deleted.has(local);
            if (@hasField(@TypeOf(w.h.data), "deletes")) w.discards_at_look = w.h.data.deletes.items.len;
            return w.may;
        }
        fn drop(ctx: *anyopaque, local: u64) void {
            const w: *W = @ptrCast(@alignCast(ctx));
            if (w.n_dropped < w.dropped.len) w.dropped[w.n_dropped] = local;
            w.n_dropped += 1;
        }
        fn face(w: *W) H.Fs.ForeignWatch {
            return .{ .ctx = w, .held = &held, .may_hold = &mayHold, .drop_kernel_view = &drop };
        }
    };
}

test "THE CROSS-MEMBER DELETE, the holder's side (the owner's ruling 2026-11-03, decision 0003 §DH): on a mount with a wire the FORGET that proves a corpse REGISTERS it before the data plane's discard, THEN reads the registration filter and kicks the destroy when a member may hold a grant made before it — `deletedHere` answers true until the destroy commits; a member holding no grant kicks nothing; a deferred judgement registers nothing; a flat mount registers nothing; a trailing delete leaves the registry once the tick finds its record gone" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    var w: DeleteWatch(H) = .{ .h = &h };
    h.fs.bindForeignWatch(w.face());
    const f = try h.create(1, "f", 0o644);
    const lf = try H.Fs.localOf(f);
    const g = try h.create(1, "g", 0o644);
    const lg = try H.Fs.localOf(g);
    const e = try h.create(1, "e", 0o644);
    const le = try H.Fs.localOf(e);
    for ([_][]const u8{ "f", "g", "e" }) |name| try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = name } }, 1).errno());
    for ([_]u64{ f, g, e }) |x| h.release(x);
    const reg0 = h.fs.deleted.count();
    // Unlinked, not yet forgotten: alive to every member.
    try testing.expect(!h.fs.deletedHere(lf));
    const kicks0 = fuse_delete_kicks.load();
    _ = h.fs.takeCorpseKick();
    h.forget(f, 1);
    try testing.expectEqual(@as(u32, 1), w.looks);
    try testing.expect(w.registered_at_look);
    try testing.expectEqual(@as(usize, 0), w.discards_at_look);
    try testing.expectEqualSlices(u64, &.{lf}, h.data.deletes.items);
    try testing.expect(h.fs.deletedHere(lf));
    try testing.expectEqual(kicks0 + 1, fuse_delete_kicks.load());
    try testing.expect(h.fs.takeCorpseKick());
    // No member holds a grant on `g`: registered, nothing kicked.
    w.may = false;
    h.forget(g, 1);
    try testing.expect(h.fs.deletedHere(lg));
    try testing.expectEqual(kicks0 + 1, fuse_delete_kicks.load());
    try testing.expect(!h.fs.takeCorpseKick());
    // A judgement the try-only read refused proves nothing: unregistered.
    h.store.try_only_refusals = 1;
    h.forget(e, 1);
    try testing.expect(!h.fs.deletedHere(le));
    try testing.expectEqual(reg0 + 2, h.fs.deleted.count());
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    try h.fs.reclaimDrain(&c);
    tr.finish();
    // The destroys committed: every delete leaves the registry.
    try testing.expect(!h.fs.deletedHere(lf) and !h.fs.deletedHere(lg));
    try testing.expectEqual(reg0, h.fs.deleted.count());
    // A trailing delete (its record outlived its pass) leaves at the tick
    // once the record is gone, never while it stands.
    const x = try h.create(1, "x", 0o644);
    const lx = try H.Fs.localOf(x);
    try testing.expect(h.fs.deleted.insert(testing.allocator, lx));
    try testing.expect(h.fs.deleted.insert(testing.allocator, lx + 1000));
    h.fs.deleted.markTrailing(testing.allocator, lx);
    h.fs.deleted.markTrailing(testing.allocator, lx + 1000);
    h.fs.pruneDeleted();
    try testing.expect(h.fs.deleted.has(lx));
    try testing.expect(!h.fs.deleted.has(lx + 1000));
    h.fs.deleted.remove(lx);
    try testing.expectEqual(reg0, h.fs.deleted.count());
    // A flat mount (no wire): no member to answer, nothing registered.
    h.fs.bindForeignWatch(null);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "x" } }, 1).errno());
    h.release(x);
    h.forget(x, 1);
    try testing.expect(!h.fs.deleted.has(lx));
}

test "THE DELETE REGISTRY'S FILTER (decision 0003 §DH.14): a live object's check takes no lock — 10,000 checks of live inos over an empty registry ask no shard (`fuse_delete_registry_looks` unchanged), and over one holding 256 deleted inos only the checks whose cell another deleted ino raised do (each counted once); a deleted ino is found under its shard's lock and, removed, clears its cell; a shard's lock and cells share one cache line, its set's header the next (decision 0003 §DH.21); the fields written per op or per delete — `next_fh`, the memos, the destroy tally, the gather's count — sit on cache lines of their own" {
    const gpa = testing.allocator;
    var reg = try DeleteRegistry.init(gpa);
    defer reg.deinit(gpa);
    const live0: u64 = 1 << 20;
    const looks0 = fuse_delete_registry_looks.load();
    for (live0..live0 + 10_000) |ino| try testing.expect(!reg.has(ino));
    try testing.expectEqual(looks0, fuse_delete_registry_looks.load());

    const dead0: u64 = 1 << 40;
    for (dead0..dead0 + 256) |ino| try testing.expect(reg.insert(gpa, ino));
    var raised: u64 = 0;
    for (live0..live0 + 10_000) |ino| {
        if (reg.cell(ino).load(.monotonic) != 0) raised += 1;
        try testing.expect(!reg.has(ino));
    }
    try testing.expectEqual(looks0 + raised, fuse_delete_registry_looks.load());
    // 256 deleted inos raise at most 256 of the 3,840 cells (1/15 of them;
    // Fibonacci hashing spreads consecutive inos evenly).
    try testing.expect(raised * 8 < 10_000);
    for (dead0..dead0 + 256) |ino| try testing.expect(reg.has(ino));
    for (dead0..dead0 + 256) |ino| reg.remove(ino);
    for (reg.shards) |*sh| for (&sh.head.cells) |*c| try testing.expectEqual(@as(u32, 0), c.load(.monotonic));
    try testing.expectEqual(@as(u64, 0), reg.count());
    // A delete touches one shard: its lock word and every cell on one
    // 64 B line, the set's header on the next.
    for (reg.shards) |*sh| {
        const line = @intFromPtr(&sh.head.lock) / @sizeOf(DeleteRegistry.Head);
        try testing.expectEqual(line, (@intFromPtr(&sh.head.cells[DeleteRegistry.SHARD_CELLS - 1]) + @sizeOf(u32) - 1) / @sizeOf(DeleteRegistry.Head));
        try testing.expectEqual(line + 1, @intFromPtr(&sh.set) / @sizeOf(DeleteRegistry.Head));
    }
    for (dead0..dead0 + 256) |ino| try testing.expect(!reg.has(ino));

    const Fs = Harness.Fs;
    inline for (.{ "next_fh", "memo", "destroys", "corpses_pending" }) |name| {
        try testing.expectEqual(@as(usize, 0), @offsetOf(Fs, name) % std.atomic.cache_line);
        try testing.expectEqual(@as(usize, 0), @sizeOf(@FieldType(Fs, name)) % std.atomic.cache_line);
    }
}

test "THE MEMO'S LAYOUT (decision 0003 §DH.16): a mkdir takes the memo's spin lock four times while every waiter spins on its word — the word and each map's header (`parents`, `depths`) sit alone in cache-line blocks of their own, so the holder's reads and writes of a header never meet a line the waiters pull away; the memo itself starts a block of `KvFs` and fills whole blocks" {
    const Fs = Harness.Fs;
    const Memo = @FieldType(Fs, "memo");
    try testing.expectEqual(@as(usize, 0), @offsetOf(Fs, "memo") % std.atomic.cache_line);
    try testing.expectEqual(@as(usize, 0), @sizeOf(Memo) % std.atomic.cache_line);
    const fields = .{ "lock", "parents", "depths" };
    inline for (fields, 0..) |name, i| {
        try testing.expectEqual(@as(usize, 0), @offsetOf(Memo, name) % std.atomic.cache_line);
        try testing.expect(@sizeOf(@FieldType(Memo, name)) <= std.atomic.cache_line);
        inline for (fields, 0..) |other, j| if (i != j) try testing.expect(@offsetOf(Memo, name) != @offsetOf(Memo, other));
    }
}

test "THE CROSS-MEMBER DELETE, the member's side (decision 0003 §DH): every nodeid op whose inode record is gone answers ESTALE — getattr, open, read, write, a size setattr, a mode setattr, setxattr — counted and dropping this mount's kernel view of it; a name op on the gone name is negative (a lookup) or ENOENT (an unlink) as ever" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var w: DeleteWatch(Harness) = .{ .h = &h, .may = false };
    h.fs.bindForeignWatch(w.face());
    const f = try h.create(1, "f", 0o644);
    _ = h.write(f, 0, "payload", 0);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    h.release(f);
    h.forget(f, 1);
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    var win: [16]u8 = undefined;
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &win };
    try h.fs.reclaimDrain(&c);
    tr.finish();
    const gone0 = fuse_estale_record_gone.load();
    try testing.expectEqual(linux.E.STALE, h.call(.{ .getattr = .{ .flags = 0, .fh = null } }, f).errno().?);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .open = .{ .flags = 2, .open_flags = 0 } }, f).errno().?);
    try testing.expectEqual(linux.E.STALE, h.read(f, 0, 7).errno().?);
    try testing.expectEqual(linux.E.STALE, h.write(f, 0, "late", 0).errno().?);
    var size: abi.fuse_setattr_in = std.mem.zeroes(abi.fuse_setattr_in);
    size.valid = abi.FATTR_SIZE;
    size.size = 1;
    try testing.expectEqual(linux.E.STALE, h.setattr(f, size).errno().?);
    var mode: abi.fuse_setattr_in = std.mem.zeroes(abi.fuse_setattr_in);
    mode.valid = abi.FATTR_MODE;
    mode.mode = 0o600;
    try testing.expectEqual(linux.E.STALE, h.setattr(f, mode).errno().?);
    try testing.expectEqual(linux.E.STALE, h.call(.{ .setxattr = .{ .name = "user.x", .value = "v", .flags = 0 } }, f).errno().?);
    try testing.expectEqual(gone0 + 7, fuse_estale_record_gone.load());
    try testing.expectEqual(@as(usize, 7), w.n_dropped);
    for (w.dropped[0..7]) |d| try testing.expectEqual(try Harness.Fs.localOf(f), d);
    try testing.expectEqual(@as(u64, 0), (try h.entry(h.lookup(1, "f"))).nodeid);
    try testing.expectEqual(linux.E.NOENT, h.call(.{ .unlink = .{ .name = "f" } }, 1).errno().?);
}

test "the corpse sweep at mount: an unlinked file whose FORGET died with the daemon (nlink 0, no dentry) is destroyed by the next mount's sweep with its layout; live files are untouched; a clean store sweeps nothing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const inodes0 = h.store.countKind(key.TREE_INODES);
    const xattrs0 = h.store.countKind(key.TREE_XATTRS);
    const f = try h.create(1, "f", 0o644);
    _ = h.write(f, 0, "payload", 0);
    const live = try h.create(1, "live", 0o644);
    _ = h.write(live, 0, "kept", 0);
    h.release(live);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f" } }, 1).errno());
    h.release(f);
    // The daemon dies here: no FORGET, the corpse record stays.
    try testing.expectEqual(inodes0 + 2, h.store.countKind(key.TREE_INODES));
    var next = try MemFs.mount(testing.allocator, testing.io, &h.store, &h.data, .{ .dlm_stripes = 16 });
    defer next.unmount();
    const swept0 = fuse_corpse_sweep_destroyed.load();
    try testing.expectEqual(MemFs.Swept{ .destroyed = 1 }, try next.sweepCorpsesAtMount());
    try testing.expectEqual(swept0 + 1, fuse_corpse_sweep_destroyed.load());
    try testing.expectEqual(inodes0 + 1, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(xattrs0 + 1, h.store.countKind(key.TREE_XATTRS));
    try testing.expect((try next.readInodeOpt(try MemFs.localOf(f))) == null);
    try testing.expectEqual(@as(u32, 1), (try next.readInode(try MemFs.localOf(live))).nlink);
    // Idempotent: a second sweep finds nothing.
    try testing.expectEqual(MemFs.Swept{ .destroyed = 0 }, try next.sweepCorpsesAtMount());
}

/// `n` unlinked, released files (each an inode + its layout record: two
/// Deletes to destroy) into `out`; `forget` gathers each as the kernel's
/// last FORGET would, else they stay corpses for a mount's sweep.
fn makeCorpses(h: *Harness, prefix: []const u8, out: []u64, forget: bool) !void {
    for (out, 0..) |*ino, i| {
        var nb: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "{s}{d}", .{ prefix, i });
        ino.* = try h.create(1, name, 0o644);
        _ = h.write(ino.*, 0, "payload", 0);
        try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = name } }, 1).errno());
        h.release(ino.*);
        if (forget) h.forget(ino.*, 1);
    }
}

test "a FULL metadata heap never fails the corpse sweep at mount: the destroys it refuses wait in the reclaim cadence's gather and land once deletes return room (rung-10-dm-error-unmount.md, seen (b): `the corpse sweep at mount failed (NoSpaceLeft)` refused the mount of a full volume)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const inodes0 = h.store.countKind(key.TREE_INODES);
    var corpses: [3]u64 = undefined;
    try makeCorpses(&h, "c", &corpses, false);
    // The daemon dies here; the heap is full when the next mount sweeps.
    h.store.space_room = 0;
    var next = try MemFs.mount(testing.allocator, testing.io, &h.store, &h.data, .{ .dlm_stripes = 16 });
    defer next.unmount();
    const deferrals0 = fuse_reclaim_space_deferrals.load();
    try testing.expectEqual(MemFs.Swept{ .deferred = 3 }, try next.sweepCorpsesAtMount());
    try testing.expectEqual(deferrals0 + 3, fuse_reclaim_space_deferrals.load());
    try testing.expect(next.space_deferred.load(.acquire));
    try testing.expectEqual(inodes0 + 3, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 3), next.reclaim.items.len);
    // Deletes returned room: the cadence's tick destroys every one.
    h.store.space_room = null;
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    defer tr.finish();
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &.{} };
    try next.reclaimDrain(&c);
    try testing.expectEqual(inodes0, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 0), next.reclaim.items.len);
    try testing.expect(!next.space_deferred.load(.acquire));
}

test "a corpse batch the full heap refuses whole is destroyed corpse by corpse; a corpse still refused stays gathered for the next tick — never dropped, never an error to the cadence" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const inodes0 = h.store.countKind(key.TREE_INODES);
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    defer tr.finish();
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &.{} };
    var four: [4]u64 = undefined;
    try makeCorpses(&h, "a", &four, true);
    try testing.expectEqual(@as(usize, 4), h.fs.reclaim.items.len);
    // Room for one corpse's Deletes, never two: the batch's one entry is
    // refused whole, each corpse alone lands.
    h.store.space_room = 3;
    try h.fs.reclaimDrain(&c);
    try testing.expectEqual(inodes0, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
    // No room at all: refused, kept.
    var two: [2]u64 = undefined;
    try makeCorpses(&h, "b", &two, true);
    h.store.space_room = 0;
    try h.fs.reclaimDrain(&c);
    try testing.expectEqual(inodes0 + 2, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 2), h.fs.reclaim.items.len);
    try testing.expect(h.fs.space_deferred.load(.acquire));
    // Room again: the next tick destroys them.
    h.store.space_room = null;
    try h.fs.reclaimDrain(&c);
    try testing.expectEqual(inodes0, h.store.countKind(key.TREE_INODES));
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
}

test "the corpse sweep pages through a slot tree that interleaves inode, dentry and xattr records (> SWEEP_PAGE of them): only the corpses go, every live file stays" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    // 500 files = 500 inodes + 500 dentries + 500 layout records.
    var files: [500]u64 = undefined;
    for (&files, 0..) |*ino, i| {
        var nb: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "f{d}", .{i});
        ino.* = try h.create(1, name, 0o644);
        _ = h.write(ino.*, 0, "x", 0);
        h.release(ino.*);
    }
    // Three corpses whose forgets never come: the first, one mid-page, the last.
    for ([_]usize{ 0, 250, 499 }) |i| {
        var nb: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&nb, "f{d}", .{i});
        try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = name } }, 1).errno());
    }
    const inodes0 = h.store.countKind(key.TREE_INODES);
    var next = try MemFs.mount(testing.allocator, testing.io, &h.store, &h.data, .{ .dlm_stripes = 16 });
    defer next.unmount();
    try testing.expectEqual(MemFs.Swept{ .destroyed = 3 }, try next.sweepCorpsesAtMount());
    try testing.expectEqual(inodes0 - 3, h.store.countKind(key.TREE_INODES));
    for (files, 0..) |ino, i| {
        const present = (try next.readInodeOpt(try MemFs.localOf(ino))) != null;
        try testing.expectEqual(i != 0 and i != 250 and i != 499, present);
    }
}

test "the SETATTR echo is absorbed (zero commits) while real news commits; nlookup closure: every entry reply is one reference and the batch forget returns them all" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const stranded0 = counters.tripwireCount("open_count_stranded");
    const f = try h.create(1, "f", 0o644);
    h.release(f);
    const a = try h.getattr(f);
    const commits0 = h.store.commits;
    const absorbed0 = economy.stats.meta_kv_times_echo_absorbed.load();
    // The kernel's writeback-cache echo: times-only, mtime == stored, ctime ahead.
    var echo = abi.zeroed(abi.fuse_setattr_in);
    echo.valid = abi.FATTR_MTIME | abi.FATTR_CTIME;
    echo.mtime = a.mtime;
    echo.mtimensec = a.mtimensec;
    echo.ctime = a.ctime + 1;
    echo.ctimensec = 0;
    const r = try h.attr(h.setattr(f, echo));
    try testing.expectEqual(commits0, h.store.commits);
    try testing.expectEqual(absorbed0 + 1, economy.stats.meta_kv_times_echo_absorbed.load());
    try testing.expectEqual(a.ctime + 1, r.ctime);
    // The folded view serves the refined ctime; the stored record still carries the old one.
    try testing.expectEqual(a.ctime + 1, (try h.getattr(f)).ctime);
    // chmod is real news: one commit, the mode and a bumped ctime.
    var chmod = abi.zeroed(abi.fuse_setattr_in);
    chmod.valid = abi.FATTR_MODE;
    chmod.mode = 0o600;
    const m = try h.attr(h.setattr(f, chmod));
    try testing.expectEqual(commits0 + 1, h.store.commits);
    try testing.expectEqual(@as(u32, S.IFREG | 0o600), m.mode);
    // nlookup closure: three lookups + the create = 4 references; a batch
    // returning 3 keeps the entry, the last one evicts.
    _ = try h.entry(h.lookup(1, "f"));
    _ = try h.entry(h.lookup(1, "f"));
    _ = try h.entry(h.lookup(1, "f"));
    try testing.expectEqual(@as(u64, 4), h.opens.get(f).?.lookups);
    const entries = [_]abi.fuse_forget_one{ .{ .nodeid = f, .nlookup = 2 }, .{ .nodeid = f, .nlookup = 1 } };
    h.fire(.{ .batch_forget = .{ .entries = &entries } }, 0);
    try testing.expectEqual(@as(u64, 1), h.opens.get(f).?.lookups);
    h.forget(f, 1);
    try testing.expectEqual(@as(?open_table.Entry, null), h.opens.get(f));
    try testing.expectEqual(stranded0, counters.tripwireCount("open_count_stranded"));
}

test "POSIX utimensat: an explicit atime/mtime set (no ctime on the wire — the kernel sends FATTR_CTIME only under the writeback cache) marks the status change: ctime advances to now, never stays at the backdated value; an atime-only set and the UTIME_NOW pair do too (repro-port: `touch -d` on the venue left ctime unmoved)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o644);
    h.release(f);
    const created = try h.getattr(f);
    // Backdate every stamp explicitly (an exact set is verbatim), so a
    // later "now" is observable inside one coarse clock tick.
    const past: u64 = 1_000_000;
    var back = abi.zeroed(abi.fuse_setattr_in);
    back.valid = abi.FATTR_ATIME | abi.FATTR_MTIME | abi.FATTR_CTIME;
    back.atime = past;
    back.mtime = past;
    back.ctime = past;
    const b = try h.attr(h.setattr(f, back));
    try testing.expectEqual(past, b.ctime);
    // utimensat(2) with two exact times: FATTR_ATIME | FATTR_MTIME, no ctime.
    var ut = abi.zeroed(abi.fuse_setattr_in);
    ut.valid = abi.FATTR_ATIME | abi.FATTR_MTIME;
    ut.atime = past + 7;
    ut.mtime = past + 9;
    const u = try h.attr(h.setattr(f, ut));
    try testing.expectEqual(past + 7, u.atime);
    try testing.expectEqual(past + 9, u.mtime);
    try testing.expect(u.ctime >= created.ctime);
    try testing.expectEqual(u.ctime, (try h.getattr(f)).ctime);
    // Backdate again; an atime-only set (`touch -a -d`) is a status change too.
    _ = try h.attr(h.setattr(f, back));
    var at = abi.zeroed(abi.fuse_setattr_in);
    at.valid = abi.FATTR_ATIME;
    at.atime = past + 3;
    const a = try h.attr(h.setattr(f, at));
    try testing.expectEqual(past + 3, a.atime);
    try testing.expectEqual(past, a.mtime);
    try testing.expect(a.ctime >= created.ctime);
    // Backdate again; `touch` = ATIME_NOW | MTIME_NOW: all three move to now.
    _ = try h.attr(h.setattr(f, back));
    var nw = abi.zeroed(abi.fuse_setattr_in);
    nw.valid = abi.FATTR_ATIME | abi.FATTR_MTIME | abi.FATTR_ATIME_NOW | abi.FATTR_MTIME_NOW;
    const n = try h.attr(h.setattr(f, nw));
    try testing.expect(n.atime >= created.ctime);
    try testing.expect(n.mtime >= created.ctime);
    try testing.expect(n.ctime >= created.ctime);
    // An explicit ctime on the wire (the writeback flush's shape) is verbatim.
    var ex = abi.zeroed(abi.fuse_setattr_in);
    ex.valid = abi.FATTR_MTIME | abi.FATTR_CTIME;
    ex.mtime = past + 20;
    ex.ctime = past + 21;
    const x = try h.attr(h.setattr(f, ex));
    try testing.expectEqual(past + 21, x.ctime);
}

test "charter §4 'Access time' — the handler applies the mount's atime law on READ, READDIR and READLINK: under relatime (the kernel's default) the first read after a modification moves atime (the GETATTR after it shows the stamp, ctime and mtime unmoved), a second read does not, a write makes the next read move it again, a chmod (ctime) too; nodiratime spares the directory's listing and not the file's read; strictatime moves it on every read; noatime and ro never; the drain journals the stamp as a Δatime (the stored record carries it, nothing else moved)" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const touches0 = fuse_atime_touches.load();
    const d = try h.mkdir(1, "d");
    const f = try h.create(d, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "aaa\n", 0).errno());
    h.release(f);
    const l = (try h.entry(h.call(.{ .symlink = .{ .name = "l", .link = "f" } }, d))).nodeid;
    // Backdate every stamp so a read's "now" is observable inside one tick.
    const past: u64 = 1_000_000_000;
    var back = abi.zeroed(abi.fuse_setattr_in);
    back.valid = abi.FATTR_ATIME | abi.FATTR_MTIME | abi.FATTR_CTIME;
    back.atime = past;
    back.mtime = past;
    back.ctime = past;
    for ([_]u64{ f, d, l }) |ino| _ = try h.attr(h.setattr(ino, back));
    // relatime: atime = mtime = ctime ⇒ the first read moves atime alone.
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    const a1 = try h.getattr(f);
    try testing.expect(a1.atime > past);
    try testing.expectEqual(past, a1.mtime);
    try testing.expectEqual(past, a1.ctime);
    try testing.expectEqual(touches0 + 1, fuse_atime_touches.load());
    // A second read: atime ahead of mtime and ctime ⇒ nothing.
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    try testing.expectEqual(a1.atime, (try h.getattr(f)).atime);
    try testing.expectEqual(touches0 + 1, fuse_atime_touches.load());
    // A write moves mtime past atime ⇒ the next read stamps again (every
    // stamp backdated: the coarse clock need not tick between two steps).
    var later = back;
    later.atime = past;
    later.mtime = past + 5;
    later.ctime = past;
    _ = try h.attr(h.setattr(f, later));
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    const a2 = try h.getattr(f);
    try testing.expect(a2.atime > past + 5);
    try testing.expectEqual(past + 5, a2.mtime);
    try testing.expectEqual(touches0 + 2, fuse_atime_touches.load());
    // The drain: the STORED record carries the stamp (a Δatime), mtime and
    // ctime as they were.
    _ = try h.fs.drainPendingTimes(&ctx);
    const stored = (try h.fs.readInodeStored(try Harness.Fs.localOf(f))).?;
    try testing.expectEqual(a2.atime * std.time.ns_per_s + a2.atimensec, stored.atime);
    try testing.expectEqual((past + 5) * std.time.ns_per_s, stored.mtime);
    try testing.expectEqual(past * std.time.ns_per_s, stored.ctime);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    // READDIR under relatime: the directory's first listing moves its atime
    // (created = all equal); a listing under nodiratime does not, while the
    // file's read beside it does.
    var names: [512]u8 = undefined;
    _ = try h.readdirNames(d, 0, &names);
    const d1 = try h.getattr(d);
    try testing.expect(d1.atime > past);
    try testing.expectEqual(touches0 + 3, fuse_atime_touches.load());
    _ = try h.attr(h.setattr(d, back));
    _ = try h.attr(h.setattr(f, back));
    try testing.expect(h.fs.atime_law.set(.{ .posture = .relatime, .nodiratime = true }));
    _ = try h.readdirNames(d, 0, &names);
    try testing.expectEqual(past, (try h.getattr(d)).atime);
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    try testing.expect((try h.getattr(f)).atime > past);
    try testing.expectEqual(touches0 + 4, fuse_atime_touches.load());
    // READLINK under relatime: the link's first read moves its atime.
    _ = h.fs.atime_law.set(.{ .posture = .relatime });
    try testing.expectEqual(@as(?linux.E, null), h.call(.readlink, l).errno());
    try testing.expect((try h.getattr(l)).atime > past);
    try testing.expectEqual(touches0 + 5, fuse_atime_touches.load());
    // strictatime: every read moves it — a backdated atime ahead of mtime
    // and ctime (relatime would say no) moves on the first read, and on the
    // next after another backdate.
    _ = h.fs.atime_law.set(.{ .posture = .strictatime });
    var ahead = abi.zeroed(abi.fuse_setattr_in);
    ahead.valid = abi.FATTR_ATIME | abi.FATTR_MTIME | abi.FATTR_CTIME;
    ahead.atime = past + 10;
    ahead.mtime = past;
    ahead.ctime = past;
    _ = try h.attr(h.setattr(f, ahead));
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    try testing.expect((try h.getattr(f)).atime > past + 10);
    _ = try h.attr(h.setattr(f, ahead));
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    try testing.expect((try h.getattr(f)).atime > past + 10);
    try testing.expectEqual(touches0 + 7, fuse_atime_touches.load());
    // noatime: never; a read-only law: never (strictatime notwithstanding).
    _ = try h.attr(h.setattr(f, back));
    _ = try h.attr(h.setattr(d, back));
    _ = h.fs.atime_law.set(.{ .posture = .noatime });
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    _ = try h.readdirNames(d, 0, &names);
    try testing.expectEqual(past, (try h.getattr(f)).atime);
    try testing.expectEqual(past, (try h.getattr(d)).atime);
    _ = h.fs.atime_law.set(.{ .posture = .strictatime, .read_only = true });
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    try testing.expectEqual(past, (try h.getattr(f)).atime);
    try testing.expectEqual(touches0 + 7, fuse_atime_touches.load());
    // Back to relatime: a chmod moved ctime past atime ⇒ the read stamps.
    _ = h.fs.atime_law.set(.{ .posture = .relatime });
    var mode = abi.zeroed(abi.fuse_setattr_in);
    mode.valid = abi.FATTR_MODE;
    mode.mode = 0o600;
    const m = try h.attr(h.setattr(f, mode));
    try testing.expect(m.ctime > m.atime);
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    try testing.expect((try h.getattr(f)).atime >= m.ctime);
    try testing.expectEqual(touches0 + 8, fuse_atime_touches.load());
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
}

test "charter §4 'Access time' — a read the handler never sees (the interception host's ring fast path, `note_read`) parks a relatime CANDIDATE without the record: it shows and drains only where relatime_need_update holds (a settled file: dropped by the drain, no Δ; a file written since: the stamp lands), a hot file parks once per drain, strictatime parks judged, noatime parks nothing" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "aaa\n", 0).errno());
    h.release(f);
    const local = try Harness.Fs.localOf(f);
    // A settled file: atime ahead of mtime and ctime, and RECENT (a stamp
    // a day old is relatime's third clause; the wire's seconds).
    const past: u64 = clock.realtimeCoarseS() - 100;
    var settled = abi.zeroed(abi.fuse_setattr_in);
    settled.valid = abi.FATTR_ATIME | abi.FATTR_MTIME | abi.FATTR_CTIME;
    settled.atime = past + 10;
    settled.mtime = past;
    settled.ctime = past;
    _ = try h.attr(h.setattr(f, settled));
    // The create's parent stamp (§AV) out of the way: the map starts empty.
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    const t0 = fuse_atime_touches.load();
    try testing.expect(h.fs.note_read(&ctx, .{ .ino = f, .flags = 0 }));
    try testing.expectEqual(t0 + 1, fuse_atime_touches.load());
    try testing.expectEqual(@as(u64, 1), h.fs.pending.len());
    // The candidate does not show over a settled record...
    try testing.expectEqual(past + 10, (try h.getattr(f)).atime);
    // ...a second note parks nothing (one per drain tick)...
    try testing.expect(!h.fs.note_read(&ctx, .{ .ino = f, .flags = 0 }));
    try testing.expectEqual(t0 + 1, fuse_atime_touches.load());
    // ...and the drain drops it: no Δ, the stored record unmoved.
    try testing.expectEqual(@as(u64, 0), try h.fs.drainPendingTimes(&ctx));
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    try testing.expectEqual((past + 10) * std.time.ns_per_s, (try h.fs.readInodeStored(local)).?.atime);
    // A file written since (mtime past atime): the candidate shows and lands.
    var written = settled;
    written.mtime = past + 20;
    written.ctime = past + 20;
    _ = try h.attr(h.setattr(f, written));
    _ = h.fs.note_read(&ctx, .{ .ino = f, .flags = 0 });
    const shown = try h.getattr(f);
    try testing.expect(shown.atime >= past + 20);
    try testing.expectEqual(past + 20, shown.mtime);
    try testing.expectEqual(past + 20, shown.ctime);
    try testing.expectEqual(@as(u64, 1), try h.fs.drainPendingTimes(&ctx));
    const stored = (try h.fs.readInodeStored(local)).?;
    try testing.expectEqual(shown.atime * std.time.ns_per_s + shown.atimensec, stored.atime);
    try testing.expectEqual((past + 20) * std.time.ns_per_s, stored.ctime);
    // strictatime: the candidate is judged — it lands over a settled record.
    _ = try h.attr(h.setattr(f, settled));
    _ = h.fs.atime_law.set(.{ .posture = .strictatime });
    _ = h.fs.note_read(&ctx, .{ .ino = f, .flags = 0 });
    try testing.expect((try h.getattr(f)).atime > past + 10);
    try testing.expectEqual(@as(u64, 1), try h.fs.drainPendingTimes(&ctx));
    // noatime: nothing parks.
    _ = h.fs.atime_law.set(.{ .posture = .noatime });
    const t1 = fuse_atime_touches.load();
    try testing.expect(!h.fs.note_read(&ctx, .{ .ino = f, .flags = 0 }));
    try testing.expectEqual(t1, fuse_atime_touches.load());
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
}

test "charter §4 'Access time' — O_NOATIME (LTP open12): under strictatime a READ, a READDIR and a READDIRPLUS whose `fuse_read_in.flags` carry the description's O_NOATIME move nothing (the GETATTR after shows the stamp standing, nothing parks, no touch counts), and `note_read` handed it parks nothing; the same reads without it move atime; READLINK (no description) keeps the mount's law" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var ctx: filesystem.Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const d = try h.mkdir(1, "d");
    const f = try h.create(d, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "aaa\n", 0).errno());
    h.release(f);
    const l = (try h.entry(h.call(.{ .symlink = .{ .name = "l", .link = "f" } }, d))).nodeid;
    const past: u64 = 1_000_000_000;
    var back = abi.zeroed(abi.fuse_setattr_in);
    back.valid = abi.FATTR_ATIME | abi.FATTR_MTIME | abi.FATTR_CTIME;
    back.atime = past;
    back.mtime = past;
    back.ctime = past;
    for ([_]u64{ f, d, l }) |ino| _ = try h.attr(h.setattr(ino, back));
    _ = h.fs.atime_law.set(.{ .posture = .strictatime });
    _ = try h.fs.drainPendingTimes(&ctx);
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    const t0 = fuse_atime_touches.load();
    // The kernel's word for `open(…, O_NOATIME)`, spelled apart from the law's.
    const o_noatime: u32 = @bitCast(linux.O{ .NOATIME = true });
    const o_directory: u32 = @bitCast(linux.O{ .DIRECTORY = true });
    const rd: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 4, .read_flags = 0, .lock_owner = 0, .flags = o_noatime, .padding = 0 };
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .read = rd }, f).errno());
    try testing.expectEqual(past, (try h.getattr(f)).atime);
    const dir_in: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = o_noatime | o_directory, .padding = 0 };
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .readdir = dir_in }, d).errno());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .readdirplus = dir_in }, d).errno());
    try testing.expectEqual(past, (try h.getattr(d)).atime);
    _ = h.fs.note_read(&ctx, .{ .ino = f, .flags = o_noatime });
    try testing.expectEqual(@as(u64, 0), h.fs.pending.len());
    try testing.expectEqual(t0, fuse_atime_touches.load());
    try testing.expectEqual(past, (try h.getattr(f)).atime);
    // The same reads without the flag: each moves (strictatime).
    try testing.expectEqual(@as(?linux.E, null), h.read(f, 0, 4).errno());
    try testing.expect((try h.getattr(f)).atime > past);
    try testing.expectEqual(t0 + 1, fuse_atime_touches.load());
    var plain_dir = dir_in;
    plain_dir.flags = o_directory;
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .readdirplus = plain_dir }, d).errno());
    try testing.expect((try h.getattr(d)).atime > past);
    try testing.expectEqual(t0 + 2, fuse_atime_touches.load());
    _ = try h.fs.drainPendingTimes(&ctx);
    _ = try h.attr(h.setattr(f, back));
    _ = h.fs.note_read(&ctx, .{ .ino = f, .flags = 0 });
    try testing.expect((try h.getattr(f)).atime > past);
    try testing.expectEqual(t0 + 3, fuse_atime_touches.load());
    // READLINK: the mount's law alone.
    try testing.expectEqual(@as(?linux.E, null), h.call(.readlink, l).errno());
    try testing.expect((try h.getattr(l)).atime > past);
    try testing.expectEqual(t0 + 4, fuse_atime_touches.load());
    _ = try h.fs.drainPendingTimes(&ctx);
}

test "KILLPRIV_V2: a flagged write clears suid (and sgid only with group-exec) and drops security.capability in the write's commit; an unflagged write clears nothing; a flagged truncate and an O_TRUNC open fold the strip too" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const f = try h.create(1, "f", 0o6755);
    try testing.expectEqual(@as(u32, S.IFREG | 0o6755), (try h.getattr(f)).mode);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .setxattr = .{ .name = CAPS_XATTR, .value = "caps", .flags = 0 } }, f).errno());
    const clears0 = fuse_killpriv_clears.load();
    const commits0 = h.store.commits;
    _ = h.write(f, 0, "x", 0);
    try testing.expectEqual(@as(u32, S.IFREG | 0o6755), (try h.getattr(f)).mode);
    try testing.expectEqual(clears0, fuse_killpriv_clears.load());
    _ = h.write(f, 0, "y", abi.FUSE_WRITE_KILL_SUIDGID);
    try testing.expectEqual(@as(u32, S.IFREG | 0o755), (try h.getattr(f)).mode);
    try testing.expectEqual(clears0 + 1, fuse_killpriv_clears.load());
    try testing.expectEqual(commits0 + 2, h.store.commits);
    try testing.expectEqual(linux.E.NODATA, h.call(.{ .getxattr = .{ .name = CAPS_XATTR, .size = 0 } }, f).errno().?);
    // sgid without group-exec survives (the mandatory-locking marker).
    const g = try h.create(1, "g", 0o2745);
    _ = h.write(g, 0, "y", abi.FUSE_WRITE_KILL_SUIDGID);
    try testing.expectEqual(@as(u32, S.IFREG | 0o2745), (try h.getattr(g)).mode);
    // A flagged truncate (chown/truncate's FATTR_KILL_SUIDGID).
    const t = try h.create(1, "t", 0o4711);
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE | abi.FATTR_KILL_SUIDGID;
    sa.size = 0;
    const ta = try h.attr(h.setattr(t, sa));
    try testing.expectEqual(@as(u32, S.IFREG | 0o711), ta.mode);
    // An O_TRUNC open with FUSE_OPEN_KILL_SUIDGID truncates and strips in one commit.
    const o = try h.create(1, "o", 0o4755);
    _ = h.write(o, 0, "content", 0);
    h.release(o);
    const commits1 = h.store.commits;
    const op = h.call(.{ .open = .{ .flags = O_TRUNC, .open_flags = abi.FUSE_OPEN_KILL_SUIDGID } }, o);
    try testing.expectEqual(@as(?linux.E, null), op.errno());
    try testing.expectEqual(commits1 + 1, h.store.commits);
    const oa = try h.getattr(o);
    try testing.expectEqual(@as(u64, 0), oa.size);
    try testing.expectEqual(@as(u32, S.IFREG | 0o755), oa.mode);
    try testing.expectEqual(@as(usize, 0), h.read(o, 0, 64).body.len);
    h.release(o);
    h.release(f);
    h.release(g);
    h.release(t);
}

test "READDIRPLUS lists entries with attrs and both TTL classes, counts a lookup reference per entry, and the dots carry nodeid 0" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const d = try h.mkdir(1, "d");
    const a = try h.create(d, "a", 0o644);
    h.release(a);
    const sub = try h.mkdir(d, "sub");
    const l0 = h.opens.get(a).?.lookups;
    const in: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 4096, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    const c = h.call(.{ .readdirplus = in }, d);
    try testing.expectEqual(@as(?linux.E, null), c.errno());
    var off: usize = 0;
    var n: usize = 0;
    var seen_sub = false;
    while (off + abi.fuse_direntplus.NAME_OFFSET <= c.body.len) : (n += 1) {
        const rec = abi.decodePrefix(abi.fuse_direntplus, c.body[off..]).?;
        const name = c.body[off + abi.fuse_direntplus.NAME_OFFSET ..][0..rec.dirent.namelen];
        if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
            try testing.expectEqual(@as(u64, 0), rec.entry_out.nodeid);
        } else if (std.mem.eql(u8, name, "sub")) {
            seen_sub = true;
            try testing.expectEqual(sub, rec.entry_out.nodeid);
            try testing.expectEqual(@as(u32, S.IFDIR | 0o755), rec.entry_out.attr.mode);
            try testing.expectEqual(@as(u32, 4), rec.dirent.type);
            try testing.expectEqual(@as(u64, 1), rec.entry_out.entry_valid);
            try testing.expectEqual(@as(u64, 1), rec.entry_out.attr_valid);
        }
        off += abi.fuse_direntplus.recordLen(rec.dirent.namelen);
    }
    try testing.expectEqual(@as(usize, 4), n);
    try testing.expect(seen_sub);
    try testing.expectEqual(l0 + 1, h.opens.get(a).?.lookups);
    try testing.expectEqual(d, (try h.entry(h.lookup(sub, ".."))).nodeid);
}

test "every reply's errno is a row of the ONE table" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const probes = [_]struct { req: codec.Request, nodeid: u64, want: errors.Error }{
        .{ .req = .{ .lookup = .{ .name = "" } }, .nodeid = 1, .want = error.InvalidArgument },
        // A nodeid whose record is gone: the stale handle (decision 0003 §DH).
        .{ .req = .{ .getattr = .{ .flags = 0, .fh = null } }, .nodeid = 999, .want = error.StaleHandle },
        .{ .req = .{ .rmdir = .{ .name = "nope" } }, .nodeid = 1, .want = error.FileNotFound },
        .{ .req = .{ .opendir = .{ .flags = 0, .open_flags = 0 } }, .nodeid = 999, .want = error.FileNotFound },
        .{ .req = .{ .removexattr = .{ .name = "user.x" } }, .nodeid = 1, .want = error.NoAttribute },
        .{ .req = .{ .bmap = .{ .block = 0, .blocksize = 4096 } }, .nodeid = 1, .want = error.NotImplemented },
    };
    for (probes) |p| {
        const c = h.call(p.req, p.nodeid);
        try testing.expectEqual(errors.toErrno(p.want), c.errno().?);
    }
}

test "quotas in KvFs: hard byte & inode enforcement, Local Quota Valve zero-delay delete reuse, truncate/O_TRUNC credit, root bypass, chown/chproj atomic transfer, true deletion, and project-scoped statfs" {
    const quota_qmt = @import("../../meta/quota/qmt.zig");
    const gpa = testing.allocator;

    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.data.inline_max = 16384;
    h.fs.inline_max = 16384;

    var qmt = quota_qmt.Qmt.init(gpa, testing.io, 1 << 20);
    defer qmt.deinit();
    var qsd = quota_qsd.Qsd.init(gpa, testing.io, 1);
    defer qsd.deinit();

    const Bridge = struct {
        qmt: *quota_qmt.Qmt,
        qsd: *quota_qsd.Qsd,

        fn acquire(ctx: *anyopaque, qkey: quota_types.QuotaKey, min_bytes: u64, min_inodes: u64, deltas: quota_qsd.CellDeltas) anyerror!quota_qsd.AcquireReply {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            return b.qmt.acquireWithDeltas(1, qkey, min_bytes, min_inodes, deltas);
        }

        fn statfsProject(ctx: *anyopaque, projid: u32) ?MemFs.ProjectQuotaView {
            const b: *@This() = @ptrCast(@alignCast(ctx));
            const qkey: quota_types.QuotaKey = .{ .qtype = .project, .id = projid };
            const snap = b.qmt.queryKey(qkey);
            const lim = snap.limits orelse return null;
            const d = b.qsd.peekUnsyncedDelta(qkey);
            const used_b: u64 = if (d.dbytes >= 0)
                snap.usage.bytes + @as(u64, @intCast(d.dbytes))
            else
                snap.usage.bytes -| @as(u64, @intCast(-d.dbytes));
            const used_i: u64 = if (d.dinodes >= 0)
                snap.usage.inodes + @as(u64, @intCast(d.dinodes))
            else
                snap.usage.inodes -| @as(u64, @intCast(-d.dinodes));
            return .{
                .bytes_hard = lim.bytes_hard,
                .bytes_used = used_b,
                .inodes_hard = lim.inodes_hard,
                .inodes_used = used_i,
            };
        }
    };

    var bridge: Bridge = .{ .qmt = &qmt, .qsd = &qsd };
    qsd.bindAcquire(.{ .ctx = &bridge, .acquire = &Bridge.acquire });
    h.fs.bindQsd(&qsd);
    defer h.fs.bindQsd(null);
    h.fs.bindProjectStatfs(.{ .ctx = &bridge, .query = &Bridge.statfsProject });
    defer h.fs.bindProjectStatfs(null);

    // Enable U+G+P enforcement with project-scoped statfs ON.
    var cfg = qmt.getConfig();
    cfg.enforced_mask = quota_types.ENFORCE_ALL;
    cfg.statfs_project = true;
    cfg = try qmt.setConfig(cfg);
    qsd.applyConfig(cfg);

    // Set uid 1000 limits: soft 4 KiB / hard 8 KiB, hard 2 inodes.
    const uid1000: quota_types.QuotaKey = .{ .qtype = .user, .id = 1000 };
    _ = try qmt.setLimit(uid1000, .{ .bytes_soft = 4096, .bytes_hard = 8192, .inodes_soft = 0, .inodes_hard = 2 });
    qsd.applyConfig(qmt.getConfig());

    // 1. Inode hard limit (2) + Local Quota Valve zero-delay delete reuse.
    const f1 = try h.create(1, "f1", 0o644);
    const f2 = try h.create(1, "f2", 0o644);
    // 3rd create hits exact inode hard limit -> EDQUOT.
    try testing.expectEqual(linux.E.DQUOT, h.call(.{ .create = .{ .name = "f3", .mode = S.IFREG | 0o644, .flags = 0, .umask = 0, .open_flags = 0 } }, 1).errno().?);

    // Unlink + release + forget f2 (corpse sits gathered, NOT manually drained!).
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "f2" } }, 1).errno());
    h.release(f2);
    h.forget(f2, 1);

    // Immediately creating f3 fires Local Quota Valve -> drains corpse -> credits 1 inode -> SUCCEEDS!
    const f3 = try h.create(1, "f3", 0o644);

    // 2. Byte hard limit (8 KiB) + truncate / O_TRUNC immediate credit reuse.
    const payload: [4096]u8 = @splat('x');
    try testing.expectEqual(@as(?linux.E, null), h.write(f1, 0, &payload, 0).errno());
    try testing.expectEqual(@as(?linux.E, null), h.write(f3, 0, &payload, 0).errno());
    // Writing another 4 KiB into f1 (growing from 4 KiB -> 8 KiB, total 12 KiB > 8 KiB) -> EDQUOT!
    try testing.expectEqual(linux.E.DQUOT, h.write(f1, 4096, &payload, 0).errno().?);

    // Truncate f3 to 0 -> immediately credits 4 KiB -> f1 can immediately grow to 8 KiB!
    var sa = abi.zeroed(abi.fuse_setattr_in);
    sa.valid = abi.FATTR_SIZE;
    sa.size = 0;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f3, sa).errno());
    try testing.expectEqual(@as(?linux.E, null), h.write(f1, 4096, &payload, 0).errno());

    // Open f1 with O_TRUNC -> immediately credits 8 KiB -> f3 can write 8 KiB!
    h.release(f1);
    const open_trunc = h.call(.{ .open = .{ .flags = O_TRUNC, .open_flags = 0 } }, f1);
    try testing.expectEqual(@as(?linux.E, null), open_trunc.errno());
    try testing.expectEqual(@as(?linux.E, null), h.write(f3, 0, &payload, 0).errno());
    try testing.expectEqual(@as(?linux.E, null), h.write(f3, 4096, &payload, 0).errno());
    // Now at 8 KiB again: writing 1 byte into f1 -> 4 KiB grain -> EDQUOT!
    try testing.expectEqual(linux.E.DQUOT, h.write(f1, 0, "a", 0).errno().?);

    // 3. Root (uid 0) bypasses enforcement on f1 (owned by uid 1000) and is still accounted!
    const win0: abi.fuse_write_in = .{ .fh = 1, .offset = 0, .size = payload.len, .write_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    const root_w = h.callAs(.{ .write = .{ .in = win0, .data = &payload } }, f1, 0, 0, 1);
    try testing.expectEqual(@as(?linux.E, null), root_w.errno());

    // 4. chown atomic transfer + enforcement:
    // Give uid 1001 hard limit = 4 KiB, 1 inode.
    const uid1001: quota_types.QuotaKey = .{ .qtype = .user, .id = 1001 };
    _ = try qmt.setLimit(uid1001, .{ .bytes_soft = 0, .bytes_hard = 4096, .inodes_soft = 0, .inodes_hard = 1 });
    qsd.applyConfig(qmt.getConfig());

    // Non-root chown of 8 KiB file f3 to uid 1001 -> EDQUOT (exceeds 4 KiB)!
    var ch_fail = abi.zeroed(abi.fuse_setattr_in);
    ch_fail.valid = abi.FATTR_UID;
    ch_fail.uid = 1001;
    try testing.expectEqual(linux.E.DQUOT, h.callAs(.{ .setattr = ch_fail }, f3, 1000, 1000, 7).errno().?);
    try testing.expectEqual(@as(u32, 1000), (try h.getattr(f3)).uid);

    // Non-root chown of 4 KiB file f1 to uid 1001 -> succeeds (4 KiB <= 4 KiB, 1 <= 1)!
    try testing.expectEqual(@as(?linux.E, null), h.callAs(.{ .setattr = ch_fail }, f1, 1000, 1000, 7).errno());
    try testing.expectEqual(@as(u32, 1001), (try h.getattr(f1)).uid);

    // 5. True deletion of uid 1001's rule -> no 0/0/0/0 ghost -> uid 1001 can now write past 4 KiB!
    try testing.expect(try qmt.deleteLimit(uid1001));
    qsd.deleteCachedRule(uid1001, qmt.getConfig().config_gen);
    const win1: abi.fuse_write_in = .{ .fh = 1, .offset = 4096, .size = payload.len, .write_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    const w1001 = h.callAs(.{ .write = .{ .in = win1, .data = &payload } }, f1, 1001, 1000, 7);
    try testing.expectEqual(@as(?linux.E, null), w1001.errno());

    // 6. Project chproj transfer + project-scoped statfs!
    const p10: quota_types.QuotaKey = .{ .qtype = .project, .id = 10 };
    const p20: quota_types.QuotaKey = .{ .qtype = .project, .id = 20 };
    _ = try qmt.setLimit(p10, .{ .bytes_soft = 0, .bytes_hard = 16384, .inodes_soft = 0, .inodes_hard = 4 });
    _ = try qmt.setLimit(p20, .{ .bytes_soft = 0, .bytes_hard = 4096, .inodes_soft = 0, .inodes_hard = 1 });
    qsd.applyConfig(qmt.getConfig());

    // Create project directory (as root so uid 1000's 2-inode cap doesn't block mkdir), assign projid 10 + PROJINHERIT.
    const pdir_rep = h.callAs(.{ .mkdir = .{ .name = "pdir", .mode = S.IFDIR | 0o755, .umask = 0 } }, 1, 0, 0, 1);
    const pdir = (try h.entry(pdir_rep)).nodeid;
    var fsx: inode_flags.Fsxattr = .zero;
    fsx.fsx_xflags = inode_flags.FS_XFLAG_PROJINHERIT;
    fsx.fsx_projid = 10;
    const setx_in: abi.fuse_ioctl_in = .{ .fh = 0, .flags = 0, .cmd = inode_flags.FS_IOC_FSSETXATTR, .arg = 0, .in_size = @sizeOf(inode_flags.Fsxattr), .out_size = 0 };
    try testing.expectEqual(@as(?linux.E, null), h.callAs(.{ .ioctl = .{ .in = setx_in, .data = std.mem.asBytes(&fsx) } }, pdir, 0, 0, 1).errno());

    // Non-root cannot arbitrarily change projid (EPERM, Linux/ext4/XFS semantics).
    var fsx20: inode_flags.Fsxattr = .zero;
    fsx20.fsx_projid = 20;
    try testing.expectEqual(linux.E.PERM, h.callAs(.{ .ioctl = .{ .in = setx_in, .data = std.mem.asBytes(&fsx20) } }, f3, 1000, 1000, 7).errno().?);

    // Root moves 8 KiB file f3 into project 10 (limit 16 KiB, 4 inodes) -> atomically transfers usage!
    var fsx10: inode_flags.Fsxattr = .zero;
    fsx10.fsx_projid = 10;
    try testing.expectEqual(@as(?linux.E, null), h.callAs(.{ .ioctl = .{ .in = setx_in, .data = std.mem.asBytes(&fsx10) } }, f3, 0, 0, 1).errno());

    // Project-scoped statfs on `pdir` (projid 10): hard = 16 KiB (4 blocks of 4 KiB), used = 8 KiB (2 blocks), free = 2 blocks; files = 4, used = 2 (pdir + f3), ffree = 2!
    const st_on_rep = h.call(.statfs, pdir);
    try testing.expectEqual(@as(?linux.E, null), st_on_rep.errno());
    const st_on = (abi.decodeExact(abi.fuse_statfs_out, st_on_rep.outBytes()) orelse return error.TestBadReply).st;
    try testing.expectEqual(@as(u64, 4), st_on.blocks);
    try testing.expectEqual(@as(u64, 2), st_on.bfree);
    try testing.expectEqual(@as(u64, 2), st_on.bavail);
    try testing.expectEqual(@as(u64, 4), st_on.files);
    try testing.expectEqual(@as(u64, 2), st_on.ffree);

    // Non-root (uid 1001, unlimited user quota) creates a file inside `pdir` -> inherits projid 10,
    // writes 8 KiB (reaching exact 16 KiB project hard limit), and next 4 KiB write hits EDQUOT!
    const pf_rep = h.callAs(.{ .create = .{ .name = "pf", .mode = S.IFREG | 0o644, .flags = 0, .umask = 0, .open_flags = 0 } }, pdir, 1001, 1000, 7);
    try testing.expectEqual(@as(?linux.E, null), pf_rep.errno());
    const pf = (abi.decodePrefix(abi.fuse_entry_out, pf_rep.outBytes()) orelse return error.TestBadReply).nodeid;
    try testing.expectEqual(@as(?linux.E, null), h.callAs(.{ .write = .{ .in = win0, .data = &payload } }, pf, 1001, 1000, 7).errno());
    try testing.expectEqual(@as(?linux.E, null), h.callAs(.{ .write = .{ .in = win1, .data = &payload } }, pf, 1001, 1000, 7).errno());
    const win2: abi.fuse_write_in = .{ .fh = 1, .offset = 8192, .size = payload.len, .write_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };
    try testing.expectEqual(linux.E.DQUOT, h.callAs(.{ .write = .{ .in = win2, .data = &payload } }, pf, 1001, 1000, 7).errno().?);
    h.release(pf);

    // Toggle statfs_project OFF -> statfs returns full filesystem totals (> 4 blocks, > 4 files)!
    var cfg_off = qmt.getConfig();
    cfg_off.statfs_project = false;
    qsd.applyConfig(try qmt.setConfig(cfg_off));
    const st_off_rep = h.call(.statfs, pdir);
    try testing.expectEqual(@as(?linux.E, null), st_off_rep.errno());
    const st_off = (abi.decodeExact(abi.fuse_statfs_out, st_off_rep.outBytes()) orelse return error.TestBadReply).st;
    try testing.expect(st_off.files > 4);

    h.release(f1);
    h.release(f3);
}

test "servedWrite acquires level-1 op_guard: an extending ship_write waits for a concurrent local extending write to park its size claim rather than reading stale EOF and zeroing its bytes (red: servedWrite bypassed op_guard, ran concurrently with write_hold_pre_guard, and passed stale view_size 8192 instead of 12288 — the exact ior-hard zero-overwrite)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'A');
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());

    // Thread 1: local extending write [8192..12288) under level-1 exclusive op_guard,
    // parked right after `data.write` and before `parkWriteTimes` (size claim 12288).
    const LocalOp = struct {
        h: *H,
        ino: u64,
        buf: []const u8,
        err: ?anyerror = null,
        fn run(self: *@This()) void {
            const g = self.h.guards.acquire(testing.io, self.ino, .exclusive);
            defer g.release(testing.io);
            var trace = op_trace.OpTrace.begin(0, .other);
            defer trace.finish();
            var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
            _ = self.h.fs.write(&c, .{ .ino = self.ino, .fh = 0, .offset = 8192, .data = self.buf, .write_flags = 0, .flags = 0 }) catch |e| {
                self.err = e;
            };
        }
    };
    const held0 = h.fs.write_held.load(.acquire);
    h.fs.write_hold_pre_guard = true;
    var lop: LocalOp = .{ .h = &h, .ino = f, .buf = image[0..4096] };
    const t_local = try std.Thread.spawn(.{}, LocalOp.run, .{&lop});
    while (h.fs.write_held.load(.acquire) == held0) std.Thread.yield() catch {};
    h.fs.write_hold_pre_guard = false;

    // Thread 2: remote `ship_write` extending [16384..20480) via `servedWriteFace`.
    const ShipOp = struct {
        fs: *H.Fs,
        ino: u64,
        buf: []const u8,
        done: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,
        fn run(self: *@This()) void {
            const face = self.fs.servedWriteFace();
            _ = face.write(face.ctx, self.ino, 16384, self.buf, 0) catch |e| {
                self.err = e;
            };
            self.done.store(true, .release);
        }
    };
    var sop: ShipOp = .{ .fs = &h.fs, .ino = f, .buf = image[0..4096] };
    const t_ship = try std.Thread.spawn(.{}, ShipOp.run, .{&sop});
    const stripe = h.guards.stripeOf(f);
    while (!sop.done.load(.acquire) and h.guards.locks[stripe].waiters(testing.io) == 0) std.Thread.yield() catch {};
    const parked_on_guard = !sop.done.load(.acquire);

    h.fs.write_hold_release.notifyWaiters(testing.io);
    t_local.join();
    t_ship.join();
    try testing.expectEqual(@as(?anyerror, null), lop.err);
    try testing.expectEqual(@as(?anyerror, null), sop.err);
    try testing.expect(parked_on_guard);
    // Find the write at offset 16384: it must have observed view_size 12288 (not stale 8192).
    var seen_view: ?u64 = null;
    for (h.data.writes.items) |wr| {
        if (wr.offset == 16384) seen_view = wr.view_size;
    }
    try testing.expectEqual(@as(?u64, 12288), seen_view);
    h.release(f);
}

test "servedTruncateAs acquires level-1 exclusive op_guard: a foreign truncate waits for an active shared write guard before shrinking the inode" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const image = try testing.allocator.alloc(u8, 8192);
    defer testing.allocator.free(image);
    @memset(image, 'T');
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, image, 0).errno());

    const shared_g = h.guards.acquire(testing.io, f, .shared);
    var released = false;
    defer if (!released) shared_g.release(testing.io);

    const TruncOp = struct {
        fs: *H.Fs,
        ino: u64,
        done: std.atomic.Value(bool) = .init(false),
        err: ?anyerror = null,
        fn run(self: *@This()) void {
            const face = self.fs.servedTruncateFace();
            face.truncate_as.?(face.ctx, self.ino, 4096, true) catch |e| {
                self.err = e;
            };
            self.done.store(true, .release);
        }
    };
    var top: TruncOp = .{ .fs = &h.fs, .ino = f };
    const t_trunc = try std.Thread.spawn(.{}, TruncOp.run, .{&top});
    const stripe = h.guards.stripeOf(f);
    while (!top.done.load(.acquire) and h.guards.locks[stripe].waiters(testing.io) == 0) std.Thread.yield() catch {};
    const parked_on_guard = !top.done.load(.acquire);
    shared_g.release(testing.io);
    released = true;
    t_trunc.join();
    try testing.expectEqual(@as(?anyerror, null), top.err);
    try testing.expect(parked_on_guard);
    try testing.expectEqual(@as(u64, 4096), (try h.getattr(f)).size);
    h.release(f);
}

test "shipSizeClaim applies write_landed locally when the slot moved to this mount instead of spinning SlotMoved" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    var buf: [4096]u8 = @splat('W');
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, &buf, 0).errno());
    try testing.expectEqual(@as(u64, 4096), (try h.getattr(f)).size);

    // Simulate MoveGate re-issuing a foreign write whose data bytes already
    // landed before the slot moved TO this mount (now `!foreignSlot(f)`).
    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var attempt: filesystem.MoveAttempt = .{
        .write_landed = .{ .size_claim = 12288, .written = 4096, .size_epoch = 7 },
    };
    var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{}, .move = &attempt };
    const wr = try h.fs.write(&c, .{ .ino = f, .fh = 0, .offset = 8192, .data = &buf, .write_flags = 0, .flags = 0 });
    try testing.expectEqual(@as(u32, 4096), wr.size);
    try testing.expectEqual(@as(?filesystem.MoveAttempt.WriteLanded, null), attempt.write_landed);
    try testing.expectEqual(@as(u64, 12288), (try h.getattr(f)).size);

    // Monotonicity: a landed claim smaller than the current size never shrinks it.
    attempt.write_landed = .{ .size_claim = 2048, .written = 512, .size_epoch = 7 };
    const wr2 = try h.fs.write(&c, .{ .ino = f, .fh = 0, .offset = 0, .data = buf[0..512], .write_flags = 0, .flags = 0 });
    try testing.expectEqual(@as(u32, 512), wr2.size);
    try testing.expectEqual(@as(?filesystem.MoveAttempt.WriteLanded, null), attempt.write_landed);
    try testing.expectEqual(@as(u64, 12288), (try h.getattr(f)).size);
    h.release(f);
}

test "create with O_CREAT (without O_EXCL) opens an existing regular file instead of returning EEXIST; O_EXCL still fails EEXIST and a directory fails EISDIR" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.write(f, 0, "hello world 1234", 0).errno());
    const d = try h.mkdir(1, "d");
    _ = d;

    const o_creat: u32 = @bitCast(linux.O{ .CREAT = true, .ACCMODE = .RDWR });
    const o_excl: u32 = @bitCast(linux.O{ .CREAT = true, .EXCL = true, .ACCMODE = .RDWR });
    const o_trunc: u32 = @bitCast(linux.O{ .CREAT = true, .TRUNC = true, .ACCMODE = .RDWR });

    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };

    // Cross-node create race without O_EXCL: opens existing regular file, preserves contents.
    const opened = try h.fs.create(&c, .{ .parent = 1, .name = "f", .mode = 0o644, .flags = o_creat, .umask = 0, .open_flags = 0 });
    try testing.expectEqual(f, opened.entry.nodeid);
    try testing.expectEqual(@as(u64, 16), opened.entry.attr.size);

    // With O_TRUNC (without O_EXCL): opens existing regular file and truncates to 0.
    const trunced = try h.fs.create(&c, .{ .parent = 1, .name = "f", .mode = 0o644, .flags = o_trunc, .umask = 0, .open_flags = 0 });
    try testing.expectEqual(f, trunced.entry.nodeid);
    try testing.expectEqual(@as(u64, 0), trunced.entry.attr.size);
    try testing.expectEqual(@as(u64, 0), (try h.getattr(f)).size);

    // With O_EXCL: still fails PathAlreadyExists.
    try testing.expectError(error.PathAlreadyExists, h.fs.create(&c, .{ .parent = 1, .name = "f", .mode = 0o644, .flags = o_excl, .umask = 0, .open_flags = 0 }));

    // Without O_CREAT (flags = 0): still fails PathAlreadyExists.
    try testing.expectError(error.PathAlreadyExists, h.fs.create(&c, .{ .parent = 1, .name = "f", .mode = 0o644, .flags = 0, .umask = 0, .open_flags = 0 }));

    // On an existing directory: fails IsDir.
    try testing.expectError(error.IsDir, h.fs.create(&c, .{ .parent = 1, .name = "d", .mode = 0o644, .flags = o_creat, .umask = 0, .open_flags = 0 }));
    h.release(f);
}

test "contended foreign sub-block write shortcuts to shipForeignWrite before layoutKindView/readLayout (zero token lookups)" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    const local = route_table.effectiveIno(f);

    // Mark `f` foreign and contended, and bind a mock `foreign_write` + a
    // `divert` whose resolver says foreign and whose serve counts token fetches.
    const MockFw = struct {
        calls: u32 = 0,
        fn write(ctx: *anyopaque, _: u64, _: u64, data: []const u8, _: u16) Error!?sym_xv.record_ship.WriteFace.WriteResult {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return .{ .written = @intCast(data.len), .new_size = data.len, .inode = null };
        }
        fn fsync(_: *anyopaque, _: u64, _: bool) Error!?void {
            return {};
        }
    };
    var fw: MockFw = .{};
    h.fs.bindForeignWrite(.{ .ctx = &fw, .write = &MockFw.write, .fsync = &MockFw.fsync });

    const sym_tokens = @import("../../meta/sym/tokens.zig");
    const Res = struct {
        grants: u32 = 0,
        fn homeOf(_: *anyopaque, _: u16) read_divert.Home {
            return .{ .foreign = .{ .holder = 2, .identity = 2 } };
        }
        fn refresh(_: *anyopaque, _: u16, _: u32) read_divert.Home {
            return .{ .foreign = .{ .holder = 2, .identity = 2 } };
        }
        fn dial(ctx: *anyopaque, _: sym_tokens.table.ClientId, _: u32) ?sym_tokens.cache.Link {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.grants += 1;
            return null; // any attempt to fetch a token fails HolderUnreachable!
        }
    };
    const XvRes = struct {
        fn homeOf(_: *anyopaque, _: u16) sym_xv.ops.Home {
            return .{ .unreachable_ = .{ .holder = 2 } };
        }
        fn refresh(_: *anyopaque, _: u16) sym_xv.ops.Home {
            return .{ .unreachable_ = .{ .holder = 2 } };
        }
        fn localSlots(_: *anyopaque, _: []u16) []u16 {
            return &.{};
        }
        fn ownHome(_: *anyopaque) ?u16 {
            return null;
        }
        fn linkOf(_: *anyopaque, _: u32) ?sym_xv.ops.Link {
            return null;
        }
    };
    var xv_marker: u8 = 0;
    var xv_plane = try H.Fs.XvPlane.init(testing.allocator, testing.io, &h.store, &h.fs.locks, 1, 0, 1, .{
        .ctx = &xv_marker,
        .homeOf = &XvRes.homeOf,
        .refresh = &XvRes.refresh,
        .localSlots = &XvRes.localSlots,
        .ownHome = &XvRes.ownHome,
        .linkOf = &XvRes.linkOf,
    }, .{}, 4096);
    defer xv_plane.deinit();
    h.fs.xv = &xv_plane;
    defer h.fs.xv = null;

    var res: Res = .{};
    var div = read_divert.Divert.init(testing.allocator, testing.io, .{ .ctx = &res, .homeOf = &Res.homeOf, .refresh = &Res.refresh, .dial = &Res.dial }, 1, 0, sym_tokens.cache.RecallSink.none, sym_tokens.cache.SelfLease.always, 64 * 1024);
    defer div.deinit();
    h.fs.bindDivert(&div);
    defer h.fs.divert = null;
    h.fs.markContendedForeign(local);

    var trace = op_trace.OpTrace.begin(0, .other);
    defer trace.finish();
    var c: Ctx = .{ .unique = 0, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &trace, .wd_slot = null, .window = &.{} };
    const buf: [512]u8 = @splat('X');
    const wr = try h.fs.write(&c, .{ .ino = f, .fh = 0, .offset = 0, .data = &buf, .write_flags = 0, .flags = 0 });
    try testing.expectEqual(@as(u32, 512), wr.size);
    try testing.expectEqual(@as(u32, 1), fw.calls);
    try testing.expectEqual(@as(u32, 0), res.grants);
    // External recall marks an idle foreign file contended AND marks foreign
    // directories hot (even when `foreign_direct_inflight` is non-zero).
    const f2: u64 = 9999;
    const local2 = try H.Fs.localOf(f2);
    try testing.expect(!h.fs.isContendedForeign(local2));
    try testing.expect(!h.fs.isHotForeignDir(local2));
    const slot2 = H.Fs.contendedSlotIdx(local2);
    _ = h.fs.foreign_direct_inflight[slot2].fetchAdd(1, .acq_rel);
    h.fs.noteForeignRecalled(f2);
    _ = h.fs.foreign_direct_inflight[slot2].fetchSub(1, .release);
    try testing.expect(!h.fs.isContendedForeign(local2));
    try testing.expect(h.fs.isHotForeignDir(local2));
    h.fs.noteForeignRecalled(f2);
    try testing.expect(h.fs.isContendedForeign(local2));
    // Contended or multi-opener foreign write-intent opens set FOPEN_DIRECT_IO
    // (clearing FOPEN_KEEP_CACHE) while preserving FOPEN_PARALLEL_DIRECT_WRITES;
    // solo uncontended foreign opens, O_RDONLY, and local opens stay cached.
    const rdonly: u32 = @bitCast(linux.O{ .ACCMODE = .RDONLY });
    const wronly: u32 = @bitCast(linux.O{ .ACCMODE = .WRONLY });
    const rdwr: u32 = @bitCast(linux.O{ .ACCMODE = .RDWR });
    // `f2` was just recalled -> contended -> FOPEN_DIRECT_IO on write-intent opens, cached on O_RDONLY.
    try testing.expect((h.fs.openFlagsFor(f2, wronly) & abi.FOPEN_DIRECT_IO) != 0);
    try testing.expect((h.fs.openFlagsFor(f2, rdwr) & abi.FOPEN_DIRECT_IO) != 0);
    try testing.expect((h.fs.openFlagsFor(f2, rdwr) & abi.FOPEN_KEEP_CACHE) == 0);
    try testing.expect((h.fs.openFlagsFor(f2, rdonly) & abi.FOPEN_DIRECT_IO) == 0);
    const f3: u64 = 10001;
    const local3 = try H.Fs.localOf(f3);
    try testing.expect(!h.fs.isContendedForeign(local3));
    // 1st open of uncontended foreign file: stays buffered (no FOPEN_DIRECT_IO) and uncontended.
    try testing.expect((h.fs.openFlagsFor(f3, rdwr) & abi.FOPEN_DIRECT_IO) == 0);
    try testing.expect(!h.fs.isContendedForeign(local3));
    _ = try h.opens.addOpen(f3);
    defer _ = h.opens.removeOpen(f3);
    // 2nd concurrent write-intent open pre-marks contended AND sets FOPEN_DIRECT_IO.
    try testing.expect((h.fs.openFlagsFor(f3, rdwr) & abi.FOPEN_DIRECT_IO) != 0);
    try testing.expect(h.fs.isContendedForeign(local3));
    h.release(f);
}

test "SlotWriteGate multi-lane handover safety: active write on a worker thread's lane blocks isSlotDataClean for its slot bucket and releases cleanly across thread boundaries" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    const f = try h.create(1, "f", 0o644);
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 0));

    // Spawn a second OS thread so it claims a distinct per-thread write lane,
    // enter SlotWriteGate there, and hand the gate back to the main thread to
    // verify both cross-lane detection in `isSlotDataClean` and fiber-migrated
    // release on a different OS thread.
    const State = struct {
        fs: *H.Fs,
        ino: u64,
        gate: ?H.Fs.SlotWriteGate = null,
        fn run(s: *@This()) void {
            s.gate = H.Fs.SlotWriteGate.enter(s.fs, s.ino) catch unreachable;
        }
    };
    var st: State = .{ .fs = &h.fs, .ino = f };
    const th = try std.Thread.spawn(.{}, State.run, .{&st});
    th.join();
    var gate = st.gate.?;
    try testing.expect(!H.Fs.slotDataCleanSeam(&h.fs, 0));
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 5));
    // Release on THIS (different) thread: must decrement the worker's lane.
    gate.release();
    try testing.expect(H.Fs.slotDataCleanSeam(&h.fs, 0));
    h.release(f);
}

test "writeStaged zero-copy fast path and sparse truncate-up: fresh 4 KiB write stages directly without intermediate copy, sparse truncate-up still zero-pads tail, and lookupLayoutForWrite handles coll_seq > 0 fallback" {
    const H = HarnessOf(SettlingData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();
    defer h.data.deinit();
    h.data.store = &h.store;
    h.data.staging = true;
    const ring = try SettlingData.RamRing.init(1 << 20);
    defer ring.deinit();
    h.data.ring = ring;

    // 1. Fresh 4 KiB file: zero-copy fast path (rec == null, offset == 0, size == data.len).
    const f1 = try h.create(1, "fresh4k", 0o644);
    const local1 = try H.Fs.localOf(f1);
    const payload: [4096]u8 = @splat(0x5A);
    const reads0 = h.store.reads;
    const w1 = h.write(f1, 0, &payload, 0);
    try testing.expectEqual(@as(?linux.E, null), w1.errno());
    try testing.expectEqual(@as(u32, 4096), abi.decodePrefix(abi.fuse_write_out, w1.outBytes()).?.size);
    // Single xattr firstLiveView (1) + probe readHeld (1) + beginExclusive readHeld (1) + op_guard probe (1) = 4 reads total (down from 6).
    try testing.expectEqual(@as(u64, 4), h.store.reads - reads0);
    const rec1 = (try h.fs.readLayout(local1)).?;
    defer h.fs.freeLayout(rec1);
    try testing.expectEqual(layout.Kind.staged, rec1.layout.kind);
    const lease1 = h.data.stagedLease(staging.StagingKey.init(rec1.layout.file_id, local1)).?;
    defer lease1.release();
    try testing.expectEqualSlices(u8, &payload, lease1.bytes());

    // 2. Sparse truncate-up to 8192 B (rec == null, probe.size == 8192), then write 4096 B at 0:
    // MUST NOT take zero-copy shortcut because size (8192) != data.len (4096); tail [4096..8192] must be zeros.
    const f2 = try h.create(1, "sparse8k", 0o644);
    const local2 = try H.Fs.localOf(f2);
    var sin = abi.zeroed(abi.fuse_setattr_in);
    sin.valid = abi.FATTR_SIZE;
    sin.size = 8192;
    try testing.expectEqual(@as(?linux.E, null), h.setattr(f2, sin).errno());
    const w2 = h.write(f2, 0, &payload, 0);
    try testing.expectEqual(@as(?linux.E, null), w2.errno());
    try testing.expectEqual(@as(u32, 4096), abi.decodePrefix(abi.fuse_write_out, w2.outBytes()).?.size);
    const rec2 = (try h.fs.readLayout(local2)).?;
    defer h.fs.freeLayout(rec2);
    const lease2 = h.data.stagedLease(staging.StagingKey.init(rec2.layout.file_id, local2)).?;
    defer lease2.release();
    try testing.expectEqual(@as(usize, 8192), lease2.bytes().len);
    try testing.expectEqualSlices(u8, &payload, lease2.bytes()[0..4096]);
    for (lease2.bytes()[4096..8192]) |b| try testing.expectEqual(@as(u8, 0), b);

    // 3. Simulated hash56 collision at coll_seq = 0 with real layout at coll_seq = 1:
    // lookupLayoutForWrite must fall back to full chain scan and recover coll_seq = 1.
    const f3 = try h.create(1, "coll", 0o644);
    const local3 = try H.Fs.localOf(f3);
    const h56 = key.xattrNameHash56(LAYOUT_XATTR, h.store.nameKey());
    var dummy_buf: [32]u8 = undefined;
    const dummy_enc = (record.XattrValue{ .name = "user.colliding", .value = "x" }).encodeInto(&dummy_buf) catch unreachable;
    try h.store.upsert(key.TREE_XATTRS, &key.xattrKey(local3, h56, 0), dummy_enc);
    const inl_l = Layout.inlineData(4, "abcd");
    const xl = layout.XattrLayout{ .layout = inl_l };
    const lbuf = try testing.allocator.alloc(u8, xl.encodedLen());
    defer testing.allocator.free(lbuf);
    try h.store.upsert(key.TREE_XATTRS, &key.xattrKey(local3, h56, 1), xl.encodeInto(lbuf));
    const probed = try h.fs.lookupLayoutForWrite(local3, null);
    try testing.expect(probed == .rec);
    defer h.fs.freeLayout(probed.rec);
    try testing.expectEqual(@as(u8, 1), probed.rec.coll_seq);
    try testing.expectEqualSlices(u8, "abcd", probed.rec.layout.data);

    h.release(f1);
    h.release(f2);
    h.release(f3);
}

test "plain readdir skips child inode reads (0 foreign token grants) while readdirplus batches foreign children via token_grant_batch" {
    const H = HarnessOf(NoData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();

    const dir = try h.mkdir(1, "d");
    var child_inos: [10]u64 = undefined;
    for (0..10) |i| {
        var name_buf: [16]u8 = undefined;
        const nm = try std.fmt.bufPrint(&name_buf, "f{d}", .{i});
        child_inos[i] = try h.create(dir, nm, 0o644);
    }
    const sub = try h.mkdir(dir, "sub");

    const sym_tokens = @import("../../meta/sym/tokens.zig");
    const MockLink = struct {
        dir_ino: u64,
        children: []const u64,
        sub_ino: u64,
        single_grants: u32 = 0,
        child_single_grants: u32 = 0,
        batch_grants: u32 = 0,
        batch_items: u32 = 0,
        scratch: [65536]u8 = undefined,

        fn call(ctx: *anyopaque, req: wire_verbs.Request) errors.Error!wire_verbs.Reply {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            switch (req) {
                .token_grant => |r| {
                    self.single_grants += 1;
                    if (r.head.object == route_table.effectiveIno(self.dir_ino)) {
                        var db: @import("../../wire/codec.zig").Builder = .init(&self.scratch);
                        var n_dir: u32 = 0;
                        for (self.children, 0..) |ci, i| {
                            var nm_buf: [16]u8 = undefined;
                            const nm = std.fmt.bufPrint(&nm_buf, "f{d}", .{i}) catch unreachable;
                            wire_verbs.GrantPage.encodeDir(&db, .{ .head = .{ .cookie = i + 10, .child_ino = ci, .file_type = 8, .name_len = @intCast(nm.len), .reserved = @splat(0) }, .name = nm }) catch return error.OutOfMemory;
                            n_dir += 1;
                        }
                        wire_verbs.GrantPage.encodeDir(&db, .{ .head = .{ .cookie = 100, .child_ino = self.sub_ino, .file_type = 4, .name_len = 3, .reserved = @splat(0) }, .name = "sub" }) catch return error.OutOfMemory;
                        n_dir += 1;
                        const dv: record.InodeValue = .{ .mode = 0o040755, .nlink = 3 };
                        return .{ .token_grant = .{
                            .head = .{ .kind = 0, .flags = wire_verbs.PAGE_XATTRS_COMPLETE | wire_verbs.PAGE_HAS_DIR | wire_verbs.PAGE_DIR_COMPLETE, .reserved = 0, .n_xattrs = 0, .n_dir = n_dir, .holder = 2, .attrs = std.mem.bytesToValue(wire_verbs.InodeValueWire, &dv.encode()), .reserved2 = @splat(0) },
                            .xattrs_bytes = "",
                            .dir_bytes = db.written(),
                        } };
                    }
                    if (r.head.object != 1) self.child_single_grants += 1;
                    const fv: record.InodeValue = .{ .mode = if (r.head.object == route_table.effectiveIno(self.sub_ino)) 0o040755 else 0o100644, .nlink = 1, .size = 42 };
                    return .{ .token_grant = .{
                        .head = .{ .kind = 0, .flags = wire_verbs.PAGE_XATTRS_COMPLETE, .reserved = 0, .n_xattrs = 0, .n_dir = 0, .holder = 2, .attrs = std.mem.bytesToValue(wire_verbs.InodeValueWire, &fv.encode()), .reserved2 = @splat(0) },
                        .xattrs_bytes = "",
                        .dir_bytes = "",
                    } };
                },
                .token_grant_batch => |r| {
                    self.batch_grants += 1;
                    self.batch_items += @intCast(r.items.len);
                    var ob: @import("../../wire/codec.zig").Builder = .init(&self.scratch);
                    for (r.items) |obj| {
                        const fv: record.InodeValue = .{ .mode = if (obj == route_table.effectiveIno(self.sub_ino)) 0o040755 else 0o100644, .nlink = 1, .size = 42 };
                        wire_verbs.GrantBatchPage.encodeItem(&ob, .{
                            .head = .{
                                .object = obj,
                                .kind = @backingInt(wire_verbs.BatchGrantKind.granted),
                                .flags = wire_verbs.PAGE_XATTRS_COMPLETE,
                                .n_xattrs = 0,
                                .holder = 0,
                                .attrs = std.mem.bytesToValue(wire_verbs.InodeValueWire, &fv.encode()),
                                .reserved = @splat(0),
                            },
                            .xattrs_bytes = "",
                        }) catch return error.OutOfMemory;
                    }
                    return .{ .token_grant_batch = .{ .head = .{ .n = @intCast(r.items.len), .reserved = 0 }, .items_bytes = ob.written() } };
                },
                .token_release => |r| return .{ .token_release = .{ .count = r.head.n, .reserved = 0 } },
                .ping => return .{ .ping = .{} },
                else => return error.NotSupported,
            }
        }
    };
    const Res = struct {
        link: sym_tokens.cache.Link,
        fn homeOf(_: *anyopaque, _: u16) read_divert.Home {
            return .{ .foreign = .{ .holder = 2, .identity = 2 } };
        }
        fn refresh(_: *anyopaque, _: u16, _: u32) read_divert.Home {
            return .{ .foreign = .{ .holder = 2, .identity = 2 } };
        }
        fn dial(ctx: *anyopaque, _: sym_tokens.table.ClientId, _: u32) ?sym_tokens.cache.Link {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.link;
        }
    };
    var ml: MockLink = .{ .dir_ino = dir, .children = &child_inos, .sub_ino = sub };
    var res: Res = .{ .link = .{ .ctx = &ml, .call = &MockLink.call } };
    var div = read_divert.Divert.init(testing.allocator, testing.io, .{ .ctx = &res, .homeOf = &Res.homeOf, .refresh = &Res.refresh, .dial = &Res.dial }, 1, 0, sym_tokens.cache.RecallSink.none, sym_tokens.cache.SelfLease.always, 1 << 20);
    defer div.deinit();
    h.fs.bindDivert(&div);
    defer h.fs.divert = null;

    const in: abi.fuse_read_in = .{ .fh = 1, .offset = 0, .size = 8192, .read_flags = 0, .lock_owner = 0, .flags = 0, .padding = 0 };

    // 1) Plain readdir: fetches only `dir` (and `..` parent = 1), ZERO child token_grants!
    const rd = h.call(.{ .readdir = in }, dir);
    try testing.expectEqual(@as(?linux.E, null), rd.errno());
    try testing.expect(rd.body.len > 0);
    // Verify emitted dirents carry exact DT_REG (8) / DT_DIR (4) types without child reads.
    var off: usize = 0;
    var n_entries: usize = 0;
    var saw_f0 = false;
    var saw_sub = false;
    while (off + abi.fuse_dirent.NAME_OFFSET <= rd.body.len) : (n_entries += 1) {
        const rec = abi.decodePrefix(abi.fuse_dirent, rd.body[off..]).?;
        const name = rd.body[off + abi.fuse_dirent.NAME_OFFSET ..][0..rec.namelen];
        if (std.mem.eql(u8, name, "f0")) {
            saw_f0 = true;
            try testing.expectEqual(@as(u32, 8), rec.type);
        } else if (std.mem.eql(u8, name, "sub")) {
            saw_sub = true;
            try testing.expectEqual(@as(u32, 4), rec.type);
        }
        off += abi.fuse_dirent.recordLen(rec.namelen);
    }
    try testing.expectEqual(@as(usize, 13), n_entries); // ., .., f0..f9, sub
    try testing.expect(saw_f0 and saw_sub);
    try testing.expectEqual(@as(u32, 0), ml.child_single_grants);
    try testing.expectEqual(@as(u32, 0), ml.batch_grants);

    // 2) Readdirplus: triggers ONE `token_grant_batch` covering all 11 children and ZERO single child grants!
    const singles_before_plus = ml.single_grants;
    const rdp = h.call(.{ .readdirplus = in }, dir);
    try testing.expectEqual(@as(?linux.E, null), rdp.errno());
    try testing.expect(rdp.body.len > 0);
    try testing.expectEqual(@as(u32, 1), ml.batch_grants);
    try testing.expectEqual(@as(u32, 11), ml.batch_items);
    try testing.expectEqual(@as(u32, 0), ml.child_single_grants);
    try testing.expectEqual(singles_before_plus, ml.single_grants);
}

test "noteServedCorpse (decision 0003 §DH.13(d)): untracked nlink-0 corpse is gathered and destroyed (with duplicate-gather dedup), idle cached lookup is pruned, and open fd is kept POSIX" {
    const H = HarnessOf(NoData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();

    // Wire a mock ForeignWatch to observe `drop_kernel_view` nudges.
    const Watch = struct {
        drops: u32 = 0,
        last_dropped: u64 = 0,
        fn held(_: *anyopaque, _: u64) bool {
            return false;
        }
        fn mayHold(_: *anyopaque, _: u64) bool {
            return false;
        }
        fn drop(ctx: *anyopaque, local: u64) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.drops += 1;
            self.last_dropped = local;
        }
    };
    var watch: Watch = .{};
    h.fs.bindForeignWatch(.{ .ctx = &watch, .held = &Watch.held, .may_hold = &Watch.mayHold, .drop_kernel_view = &Watch.drop });
    defer h.fs.bindForeignWatch(null);

    // 1) Untracked nlink-0 corpse (remote unlink after holder forgot inode):
    //    noteServedCorpse registers + gathers it; duplicate calls dedup safely in destroyCorpses.
    const f1 = try h.create(1, "served_corpse_1", 0o644);
    const local1 = try H.Fs.localOf(f1);
    h.release(f1);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "served_corpse_1" } }, 1).errno());
    // Clear OpenTable tracking as if this holder's kernel never cached f1.
    _ = h.opens.returnLookups(f1, 100);
    try testing.expectEqual(@as(?open_table.Entry, null), h.opens.get(f1));

    const pend0 = fuse_reclaim_gathered.load();
    h.fs.noteServedCorpse(f1);
    h.fs.noteServedCorpse(f1); // simulate concurrent FORGET + served notice duplicate
    try testing.expectEqual(pend0 + 2, fuse_reclaim_gathered.load());
    try testing.expect(h.fs.deletedHere(local1));
    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    defer tr.finish();
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &.{} };
    try h.fs.reclaimDrain(&c);
    try testing.expectEqual(pend0, fuse_reclaim_gathered.load());
    try testing.expect(!h.fs.deletedHere(local1));
    try testing.expectEqual(@as(?InodeValue, null), try h.fs.readInodeOpt(local1));

    // 2) Cached lookup with 0 open fds: nudges kernel via drop_kernel_view, does not gather early.
    const f2 = try h.create(1, "served_corpse_2", 0o644);
    const local2 = try H.Fs.localOf(f2);
    h.release(f2); // count == 0, lookups >= 1
    // Still live (nlink == 1, e.g. compensated rename): no drop, no gather.
    const drops0 = watch.drops;
    h.fs.noteServedCorpse(f2);
    try testing.expectEqual(drops0, watch.drops);
    try testing.expectEqual(pend0, fuse_reclaim_gathered.load());
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "served_corpse_2" } }, 1).errno());
    h.fs.noteServedCorpse(f2);
    try testing.expectEqual(drops0 + 1, watch.drops);
    try testing.expectEqual(local2, watch.last_dropped);
    try testing.expectEqual(pend0, fuse_reclaim_gathered.load());

    // 3) Locally open fd (`count > 0`): untouched (no drop, no gather — §DH.1/§DH.9 POSIX).
    const f3 = try h.create(1, "served_corpse_3", 0o644);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "served_corpse_3" } }, 1).errno());
    h.fs.noteServedCorpse(f3);
    try testing.expectEqual(drops0 + 1, watch.drops);
    try testing.expectEqual(pend0, fuse_reclaim_gathered.load());
    h.release(f3);
}

test "drainCorpsesOfSlot destroys gathered corpses of the departing slot only, leaving other slots queued" {
    const H = HarnessOf(NoData);
    var h: H = undefined;
    try h.init();
    defer h.deinit();

    const f1 = try h.create(1, "handover_corpse_1", 0o644);
    const local1 = try H.Fs.localOf(f1);
    const slot1 = route_table.slotOfEffective(local1);
    h.release(f1);
    try testing.expectEqual(@as(?linux.E, null), h.call(.{ .unlink = .{ .name = "handover_corpse_1" } }, 1).errno());
    _ = h.opens.returnLookups(f1, 100);
    h.fs.noteServedCorpse(f1);
    try testing.expect(h.fs.reclaim.items.len >= 1);

    var tr = @import("op_trace.zig").OpTrace.begin(1, .other);
    defer tr.finish();
    var c: Ctx = .{ .unique = 1, .uid = 0, .gid = 0, .pid = 0, .io = testing.io, .trace = &tr, .wd_slot = null, .window = &.{} };

    // Draining an unrelated slot leaves f1 queued.
    const other_slot: u16 = if (slot1 == 0) 1 else 0;
    h.fs.drainCorpsesOfSlot(&c, other_slot);
    try testing.expect(try h.fs.readInodeOpt(local1) != null);

    // Draining slot1 destroys f1 cleanly before handover!
    h.fs.drainCorpsesOfSlot(&c, slot1);
    try testing.expectEqual(@as(?InodeValue, null), try h.fs.readInodeOpt(local1));
    try testing.expectEqual(@as(usize, 0), h.fs.reclaim.items.len);
}
