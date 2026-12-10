//! THE FIDELITY TIER (charter §8 "a fidelity tier stands the fabric up
//! through the product's own verbs with zero mocks", §11 release gate;
//! `docs/porting/ops_nvmet_keys.md` §5): `zig build nvmet-smoke` runs the
//! library's `nvmet fidelity:` tests with the built binary as
//! `./squeezefs` in the cwd (the `smoke` pattern) against the venue's
//! REAL kernel nvmet target — nvmet-loop for the latency-shaped rows,
//! nvmet-tcp on 127.0.0.1 for anything fabric-sensitive — with NO nvme-cli,
//! no modprobe, no losetup: every assertion the reference made with
//! `nvme`/`jq` is made through `nvmeof list --json`, `nvmeof resv-report
//! --json`, `.stats` and the ledger (quirk Q14). Every object carries the
//! harness marker `:fideli-` (refused by `adopt`) and rides the port-id
//! slice 54000–54999 (the allocator probes past another run's ports); every
//! tcp listener takes a TCP port of the run's own (`Rig.tcpPort`, the
//! kernel's ephemeral choice held by a probe socket), so concurrent gate
//! runs on one venue never meet; teardown removes ONLY what the leg made; a leg ends
//! with a zero-residue census (none of its subsystems, ports, controllers
//! or records survive). Root, `/dev/nvme-fabrics`, `/dev/fuse` and the
//! 7.2.6-sqz venue are required; anything less skips LOUDLY.
//!
//! Legs: `roundtrip-{loop,tcp}` (G1), `pr-matrix-{loop,tcp}` + the
//! registration-survives-disconnect row (tcp), `fidelity-mount` (THE row
//! charter §8 names: the metadata and data volumes ARE connected
//! namespaces; PR armed for real; a second identity refused; `kill -9` →
//! remount adopts the host's standing registration; `umount` → zero
//! registrants), `co-located mounts` and `stale sibling` (one host
//! identity per host, decision 0003 §DF), `sigstop-preempt` (a stopped holder is preempted past
//! `T_owner`; resumed, its next beat reads the usurpation and its barrier
//! answers the device's `-EBADE` — FAILED), F9/F9b (a grace
//! reap carries the page's host key), F1 (a successor's preempt-all), F2
//! (two successors; the later preempt-all wins), F3 (the kept hold stays
//! WEAR), F4 (a member death fenced by the manager's own client), decision
//! 0004 §8.2, and F10 (a busy co-located joiner
//! survives the superseded manager's takeover, decision 0004 §8.2); the blind-rule
//! refusals F15, F16 and F16b (a daemon with its own `/run`, a second hostname on
//! the host, the host's name moved under a running sibling — decision 0004 §4.4.2,
//! KD19; `spawnMountNs` puts a leg in the namespace, `expectRefused` reads the
//! reason from its log),
//! `g2-restore-tcp` (the PTPL
//! lapse: the subsystem wiped by hand under a live mount, `restore`
//! rebuilds it with the recorded uuid, the heartbeat re-acquires:
//! `writer_guard_pr_reacquires` grows, `writer_guard_fenced` stays 0),
//! `crash-window` (law 6 on the real tree), `adopt`, `pr-registrants` (64
//! real registrants: the two-step report reads 64 + 64 × 64 B), `loudfail`
//! and `storage-list`; the slow drain (decision 0004 §8.2): `slow-drain-
//! {loop,tcp}` and P17's `teardown-during-drain-{loop,tcp}` on a null_blk
//! namespace (the stock null_blk module is loaded with no default device
//! when absent, as the smoke's dm rows load theirs), F7a (a joiner's node
//! read across a 50 ms preempt-all drain), and the opt-in
//! `keepalive-teardown-during-drain-tcp`.

const std = @import("std");
const testkit = @import("../../core/testkit.zig");
const testkit_threads = @import("../../core/testkit_threads.zig");
const builtin = @import("builtin");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const clock = @import("../../core/clock.zig");
const log = @import("../../core/log.zig");
const knobs = @import("../../core/knobs.zig");
const json_scan = @import("../../core/json_scan.zig");
const checksum = @import("../../core/checksum.zig");
const uring_fs = @import("../../io/uring_fs.zig");
const nvme = @import("../../meta/guard/nvme_cmd.zig");
const pr = @import("../../meta/guard/pr.zig");
const pr_linux = @import("../../meta/guard/pr_linux.zig");
const lease_clock = @import("../../meta/guard/lease_clock.zig");
const configfs = @import("configfs.zig");
const ledger = @import("ledger.zig");
const storage = @import("storage.zig");
const pr_legs = @import("pr_legs.zig");
const initiator = @import("initiator.zig");
const journal_tail = @import("../../meta/journal_tail.zig");
const multipath = @import("multipath.zig");
const superblock = @import("../../meta/superblock.zig");
const appender_page = @import("../../meta/sym/appender_page.zig");
const fencing = @import("../../meta/sym/membership/fencing.zig");

comptime {
    if (builtin.os.tag != .linux) @compileError("ops/nvmet/fidelity is Linux only (charter §1.2); gate the import on builtin.os.tag");
}

const testing = std.testing;

const root_knob = "SQUEEZEFS_TEST_FIDELITY_ROOT";
const hosts_knob = "SQUEEZEFS_TEST_FIDELITY_HOSTS";
const soak_cycles_knob = "SQUEEZEFS_TEST_SOAK_CYCLES";
const soak_journal_mb_knob = "SQUEEZEFS_TEST_SOAK_JOURNAL_MB";
const soak_log_dir_knob = "SQUEEZEFS_TEST_SOAK_LOG_DIR";
const state_dir_knob = "SQUEEZEFS_NVMEOF_STATE_DIR";
const port_base_knob = "SQUEEZEFS_NVMET_PORT_ID_BASE";
const hostnqn_knob = "SQUEEZEFS_HOSTNQN";
const hostid_knob = "SQUEEZEFS_HOSTID";

/// The harness's own identities (RFC 4122-shaped, never a host's real
/// one): A rides the rig's base env (the venue container has an EMPTY
/// `/etc/machine-id`, so the derived default refuses there by design —
/// the first mount's identity is explicit here), B is the second
/// association's.
/// The rig's name for the host's default identity (`ident` null) in the Y
/// posture's first-identity rule.
const host_default_ident = "<host default>";
const ident_a: initiator.HostPair = .{ .hostnqn = "nqn.2014-08.org.nvmexpress:uuid:a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0", .hostid = "a0a0a0a0-a0a0-4a0a-8a0a-a0a0a0a0a0a0" };
const ident_b: initiator.HostPair = .{ .hostnqn = "nqn.2014-08.org.nvmexpress:uuid:b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0", .hostid = "b0b0b0b0-b0b0-4b0b-8b0b-b0b0b0b0b0b0" };

/// 127.0.0.1, the address every tcp leg listens and connects on.
const loopback_v4: u32 = 0x7f00_0001;
/// A meta volume of 1 GiB and a data volume of 2 GiB (sparse on ext4).
const meta_len: u64 = 1 << 30;
const data_len: u64 = 2 << 30;
/// 64 MiB of O_DIRECT round trip per G1 leg, 4 MiB per op.
const roundtrip_len: usize = 64 << 20;
const roundtrip_chunk: usize = 4 << 20;
const ready_wait_ns: u64 = 60 * std.time.ns_per_s;
const exit_wait_ns: u64 = 60 * std.time.ns_per_s;
/// The G2 bound: nvme-tcp's `reconnect_delay` (10 s) + one heartbeat
/// (10 s) + the admin scan, with margin.
const g2_wait_ns: u64 = 120 * std.time.ns_per_s;

const Connected = struct {
    subnqn: [256]u8 = undefined,
    subnqn_len: usize = 0,
    device: [40]u8 = undefined,
    device_len: usize = 0,
    char: [40]u8 = undefined,
    char_len: usize = 0,
    instance: u32 = 0,
    /// The explicit identity the connect rode (null = the rig's base pair).
    hostnqn_buf: [256]u8 = undefined,
    hostnqn_len: usize = 0,
    hostid_buf: [64]u8 = undefined,
    hostid_len: usize = 0,
    /// Where the controller lives (its device name is that host's).
    host: Host = .local,

    fn ident(self: *const Connected) ?initiator.HostPair {
        if (self.hostnqn_len == 0) return null;
        return .{ .hostnqn = self.hostnqn_buf[0..self.hostnqn_len], .hostid = self.hostid_buf[0..self.hostid_len] };
    }

    fn nqn(self: *const Connected) []const u8 {
        return self.subnqn[0..self.subnqn_len];
    }
    fn dev(self: *const Connected) []const u8 {
        return self.device[0..self.device_len];
    }
    fn chr(self: *const Connected) []const u8 {
        return self.char[0..self.char_len];
    }
};

/// The Y posture (decision 0004 §8.4): under `nvme_core.multipath=Y` the
/// kernel merges every path to a subsystem into one head whatever host
/// identity opened it, so a row that stands TWO identities up on this
/// kernel cannot be what it says it is — it skips by name and runs
/// cross-host on the Y rig. The first identity a rig connects (the host
/// default counts as one) is free; a different one under Y is the skip.
fn secondIdentityUnderY(param: multipath.MultipathParam, first: ?[]const u8, this: []const u8) bool {
    if (param != .on) return false;
    const f = first orelse return false;
    return !std.mem.eql(u8, f, this);
}

test "the Y posture: a second host identity on one kernel skips under multipath=Y only; the first identity, the same identity again, and any identity under N or an absent parameter run" {
    try testing.expect(!secondIdentityUnderY(.on, null, "a"));
    try testing.expect(!secondIdentityUnderY(.on, "a", "a"));
    try testing.expect(secondIdentityUnderY(.on, "a", "b"));
    try testing.expect(secondIdentityUnderY(.on, "default", "b"));
    try testing.expect(!secondIdentityUnderY(.off, "a", "b"));
    try testing.expect(!secondIdentityUnderY(.absent, "a", "b"));
}

/// Where an identity's processes run (decision 0004 §8.4 item 3, the
/// cross-host Y rig): this kernel, or an Incus guest — one NVMe host
/// identity each under `nvme_core.multipath=Y` — reached through
/// `incus exec`. Every per-identity action of the rig is a `squeezefs`
/// process or a shell in the mountpoint, so the host is a routing tag on
/// the connection and the daemon; the target and the rig stay here.
const Host = union(enum) {
    local,
    guest: []const u8,

    fn name(self: Host) []const u8 {
        return switch (self) {
            .local => "local",
            .guest => |g| g,
        };
    }
};

/// `SQUEEZEFS_TEST_FIDELITY_HOSTS` parsed: `guests=<B>,<C> ip=<addr>
/// share=<dir>`.
const Hosts = struct {
    guest_b: []u8,
    guest_c: []u8,
    /// The address the shares listen on and every identity connects to.
    listen_ip: []u8,
    /// A directory the guests see at the same path; the staged binary's
    /// copy lives under it for this run.
    share_dir: []u8,
    shared_bin: [:0]u8,
    /// Guests whose run root (`<root>/state`, `<root>/hosts`) exists.
    rooted_b: bool = false,
    rooted_c: bool = false,

    fn parse(gpa: Allocator, text: []const u8, pid: linux.pid_t) !Hosts {
        var guests: ?[]const u8 = null;
        var ip: ?[]const u8 = null;
        var share: ?[]const u8 = null;
        var it = std.mem.tokenizeScalar(u8, text, ' ');
        while (it.next()) |word| {
            const eq = std.mem.indexOfScalar(u8, word, '=') orelse return error.HostsSyntax;
            const k = word[0..eq];
            const v = word[eq + 1 ..];
            if (std.mem.eql(u8, k, "guests")) guests = v else if (std.mem.eql(u8, k, "ip")) ip = v else if (std.mem.eql(u8, k, "share")) share = v else return error.HostsSyntax;
        }
        const g = guests orelse return error.HostsSyntax;
        const comma = std.mem.indexOfScalar(u8, g, ',') orelse return error.HostsSyntax;
        if (comma == 0 or comma + 1 >= g.len) return error.HostsSyntax;
        const b = try gpa.dupe(u8, g[0..comma]);
        errdefer gpa.free(b);
        const c = try gpa.dupe(u8, g[comma + 1 ..]);
        errdefer gpa.free(c);
        const li = try gpa.dupe(u8, ip orelse return error.HostsSyntax);
        errdefer gpa.free(li);
        const sd = try std.fmt.allocPrint(gpa, "{s}/fideli-{d}", .{ share orelse return error.HostsSyntax, pid });
        errdefer gpa.free(sd);
        const sb = try std.fmt.allocPrintSentinel(gpa, "{s}/squeezefs", .{sd}, 0);
        return .{ .guest_b = b, .guest_c = c, .listen_ip = li, .share_dir = sd, .shared_bin = sb };
    }

    fn deinit(self: *Hosts, gpa: Allocator) void {
        gpa.free(self.guest_b);
        gpa.free(self.guest_c);
        gpa.free(self.listen_ip);
        gpa.free(self.share_dir);
        gpa.free(self.shared_bin);
    }
};

test "the cross-host rig's knob parses `guests=B,C ip=ADDR share=DIR` in any order and refuses a missing or malformed part" {
    var h = try Hosts.parse(testing.allocator, "ip=10.41.166.1 guests=sqz-y1,sqz-y2 share=/repo/.zig-cache/tmp", 7);
    defer h.deinit(testing.allocator);
    try testing.expectEqualStrings("sqz-y1", h.guest_b);
    try testing.expectEqualStrings("sqz-y2", h.guest_c);
    try testing.expectEqualStrings("10.41.166.1", h.listen_ip);
    try testing.expectEqualStrings("/repo/.zig-cache/tmp/fideli-7", h.share_dir);
    try testing.expectEqualStrings("/repo/.zig-cache/tmp/fideli-7/squeezefs", h.shared_bin);
    try testing.expectError(error.HostsSyntax, Hosts.parse(testing.allocator, "guests=sqz-y1 ip=1.2.3.4 share=/d", 7));
    try testing.expectError(error.HostsSyntax, Hosts.parse(testing.allocator, "guests=a,b share=/d", 7));
    try testing.expectError(error.HostsSyntax, Hosts.parse(testing.allocator, "guests=a,b ip=1.2.3.4", 7));
    try testing.expectError(error.HostsSyntax, Hosts.parse(testing.allocator, "guests=a,b ip=1.2.3.4 share=/d bogus", 7));
}

const Rig = struct {
    gpa: Allocator,
    io: Io,
    bin: [:0]u8,
    root: [:0]u8,
    state: [:0]u8,
    env: std.process.Environ.Map,
    pool: *uring_fs.Pool,
    pid: linux.pid_t,
    /// The cross-host Y rig when `SQUEEZEFS_TEST_FIDELITY_HOSTS` is set.
    hosts: ?Hosts = null,
    /// The manifest: what this leg made and must remove.
    shares: std.ArrayList([]u8) = .empty,
    /// Shares removed during the leg: their NQN strings, freed at teardown.
    unshared: std.ArrayList([]u8) = .empty,
    connects: std.ArrayList(Connected) = .empty,
    /// The hostnqn of the first identity this rig connected (the host
    /// default as `host_default_ident`); the Y posture's reference.
    first_ident: ?[]const u8 = null,
    /// Live daemons (foreground mounts) with their log files.
    daemons: std.ArrayList(Daemon) = .empty,
    /// The probe sockets holding this run's TCP service ports (`tcpPort`).
    port_probes: std.ArrayList(linux.fd_t) = .empty,
    /// Each share's tcp port (0 on loop): a connect asked for port 0 on a
    /// tcp leg — a loop row under the cross-host rig — is given the share's.
    share_ports: std.ArrayList(struct { nqn: []const u8, port: u16 }) = .empty,

    const Daemon = struct {
        child: std.process.Child,
        /// The local child: the daemon itself, or the `incus exec` that
        /// streams a guest daemon's output into the log.
        pid: linux.pid_t,
        log_path: [:0]u8,
        mp: [:0]u8,
        log_file: Io.File,
        /// Already waited (killed, umounted or died on its own).
        reaped: bool = false,
        host: Host = .local,
        /// The daemon's pid on its guest (the shell prelude's `$$`, read
        /// from the log once it prints), the target of its signals.
        remote_pid: ?linux.pid_t = null,
    };

    fn init(gpa: Allocator, io: Io) !*Rig {
        const self = try gpa.create(Rig);
        errdefer gpa.destroy(self);
        var proc_env = try std.testing.environ.createMap(gpa);
        defer proc_env.deinit();
        const base = knobs.present(proc_env.get(root_knob)) orelse "/build/fideli";
        const pid = linux.getpid();
        var cwd_buf: [linux.PATH_MAX]u8 = undefined;
        const n = Io.Dir.cwd().realPath(io, &cwd_buf) catch return error.NoCwd;
        self.* = .{
            .gpa = gpa,
            .io = io,
            .bin = try std.fmt.allocPrintSentinel(gpa, "{s}/squeezefs", .{cwd_buf[0..n]}, 0),
            .root = try std.fmt.allocPrintSentinel(gpa, "{s}-{d}", .{ base, pid }, 0),
            .state = try std.fmt.allocPrintSentinel(gpa, "{s}-{d}/state", .{ base, pid }, 0),
            .env = std.process.Environ.Map.init(gpa),
            .pool = undefined,
            .pid = pid,
        };
        try Io.Dir.cwd().createDirPath(io, self.root);
        try self.env.put("PATH", "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
        try self.env.put(state_dir_knob, self.state);
        // The host registries under the run's root, never the host's /run
        // (review minor 3 of decision 0003 §DJ): every process of the run
        // shares them; the root goes at the teardown.
        var hosts_buf: [linux.PATH_MAX]u8 = undefined;
        try self.env.put("SQUEEZEFS_TEST_HOST_REGISTRY_DIR", try std.fmt.bufPrint(&hosts_buf, "{s}/hosts", .{self.root}));
        try self.env.put(port_base_knob, "54000");
        try self.env.put(hostnqn_knob, ident_a.hostnqn);
        try self.env.put(hostid_knob, ident_a.hostid);
        self.pool = try uring_fs.Pool.init(gpa, uring_fs.Config.fixed(1, uring_fs.nofileSoftAsFound()));
        _ = linux.prctl(@backingInt(linux.PR.SET_CHILD_SUBREAPER), 1, 0, 0, 0);
        if (knobs.present(proc_env.get(hosts_knob))) |text| {
            self.hosts = try Hosts.parse(gpa, text, pid);
            // The staged binary, where the guests see it at the same path.
            try Io.Dir.cwd().createDirPath(io, self.hosts.?.share_dir);
            const cp = try std.process.run(gpa, io, .{ .argv = &.{ "cp", self.bin, self.hosts.?.shared_bin }, .environ_map = &self.env });
            defer self.freeRun(cp);
            if (!cp.term.success()) return error.SharedBinCopy;
        }
        return self;
    }

    // ---- the cross-host Y rig: hosts and routing ----

    /// The host an identity's processes run on: the rig's own identity (and
    /// the host default) here; B and C in their guests when the knob is set.
    fn hostOf(self: *Rig, ident: ?initiator.HostPair) Host {
        return self.hostOfHostnqn(if (ident) |i| i.hostnqn else null);
    }

    /// The same from an environment's `SQUEEZEFS_HOSTNQN` (a row that
    /// spawns under an explicit env: the identity beside a seam knob).
    fn hostOfHostnqn(self: *Rig, hostnqn: ?[]const u8) Host {
        const h = &(self.hosts orelse return .local);
        const nqn = hostnqn orelse return .local;
        if (std.mem.eql(u8, nqn, ident_b.hostnqn)) return .{ .guest = h.guest_b };
        if (std.mem.eql(u8, nqn, ident_c.hostnqn)) return .{ .guest = h.guest_c };
        return .local;
    }

    /// The address the shares listen on and every identity connects to.
    fn listenIp(self: *Rig) []const u8 {
        return if (self.hosts) |h| h.listen_ip else "127.0.0.1";
    }

    /// A row's transport under the cross-host rig: loop has no second host,
    /// so a loop leg runs on tcp there.
    fn hostTransport(self: *Rig, wanted: configfs.Trtype) configfs.Trtype {
        return if (self.hosts != null) .tcp else wanted;
    }

    /// `argv` as a process on `host`: itself here; through `incus exec`
    /// with `env` passed row by row on a guest (`cwd` the guest's working
    /// directory when given). The local env for `incus` itself is the rig's.
    fn runOn(self: *Rig, host: Host, argv: []const []const u8, env: *const std.process.Environ.Map, cwd: ?[]const u8) !std.process.RunResult {
        switch (host) {
            .local => return std.process.run(self.gpa, self.io, .{ .argv = argv, .environ_map = env, .cwd = if (cwd) |c| .{ .path = c } else .inherit }),
            .guest => |g| {
                var full: std.ArrayList([]const u8) = .empty;
                defer full.deinit(self.gpa);
                var owned: std.ArrayList([]u8) = .empty;
                defer {
                    for (owned.items) |o| self.gpa.free(o);
                    owned.deinit(self.gpa);
                }
                try self.incusExecPrefix(&full, &owned, g, env, cwd);
                try full.appendSlice(self.gpa, argv);
                return std.process.run(self.gpa, self.io, .{ .argv = full.items, .environ_map = &self.env });
            },
        }
    }

    /// `incus exec <guest> [--cwd DIR] --env K=V… --` with the run root
    /// made on the guest once.
    fn incusExecPrefix(self: *Rig, full: *std.ArrayList([]const u8), owned: *std.ArrayList([]u8), guest: []const u8, env: *const std.process.Environ.Map, cwd: ?[]const u8) !void {
        try self.ensureGuestRoot(guest);
        try full.appendSlice(self.gpa, &.{ "incus", "exec", guest, "--force-noninteractive" });
        if (cwd) |c| try full.appendSlice(self.gpa, &.{ "--cwd", c });
        var it = env.iterator();
        while (it.next()) |kv| {
            const kvs = try std.fmt.allocPrint(self.gpa, "{s}={s}", .{ kv.key_ptr.*, kv.value_ptr.* });
            try owned.append(self.gpa, kvs);
            try full.appendSlice(self.gpa, &.{ "--env", kvs });
        }
        try full.append(self.gpa, "--");
    }

    /// The guest's copy of this run's root — the state dir, the host
    /// registries, the mountpoints — under ITS `/build` (a real host's
    /// own `/run` semantics; nothing of it is shared).
    fn ensureGuestRoot(self: *Rig, guest: []const u8) !void {
        const h = &self.hosts.?;
        const flag = if (std.mem.eql(u8, guest, h.guest_b)) &h.rooted_b else &h.rooted_c;
        if (flag.*) return;
        var hb: [linux.PATH_MAX]u8 = undefined;
        const hosts_dir = try std.fmt.bufPrint(&hb, "{s}/hosts", .{self.root});
        const r = try std.process.run(self.gpa, self.io, .{ .argv = &.{ "incus", "exec", guest, "--force-noninteractive", "--", "mkdir", "-p", self.state, hosts_dir }, .environ_map = &self.env });
        defer self.freeRun(r);
        if (!r.term.success()) {
            std.debug.print("\n--- {s}: the run root could not be made ({f}) ---\n{s}\n", .{ guest, r.term, r.stderr });
            return error.GuestRoot;
        }
        flag.* = true;
    }

    /// A signal to a daemon wherever it runs.
    fn signal(self: *Rig, d: usize, sig: linux.SIG) !void {
        const dm = &self.daemons.items[d];
        switch (dm.host) {
            .local => _ = linux.kill(dm.pid, sig),
            .guest => {
                const rp = try self.remotePid(d);
                var sb: [8]u8 = undefined;
                var pb: [16]u8 = undefined;
                const r = try self.runOn(dm.host, &.{ "kill", try std.fmt.bufPrint(&sb, "-{d}", .{@backingInt(sig)}), try std.fmt.bufPrint(&pb, "{d}", .{rp}) }, &self.env, null);
                self.freeRun(r);
            },
        }
    }

    /// A helper process beside a daemon, on its host (a row's reader or
    /// writer in the mountpoint): the local child is the process itself,
    /// or the `incus exec` that ends with it.
    fn spawnOn(self: *Rig, host: Host, argv: []const []const u8, env: *const std.process.Environ.Map, cwd: []const u8) !std.process.Child {
        switch (host) {
            .local => return std.process.spawn(self.io, .{ .argv = argv, .cwd = .{ .path = cwd }, .environ_map = env, .stdin = .ignore }),
            .guest => |g| {
                var full: std.ArrayList([]const u8) = .empty;
                defer full.deinit(self.gpa);
                var owned: std.ArrayList([]u8) = .empty;
                defer {
                    for (owned.items) |o| self.gpa.free(o);
                    owned.deinit(self.gpa);
                }
                try self.incusExecPrefix(&full, &owned, g, env, cwd);
                try full.appendSlice(self.gpa, argv);
                return std.process.spawn(self.io, .{ .argv = full.items, .environ_map = &self.env, .stdin = .ignore });
            },
        }
    }

    /// `path` exists on `host`.
    fn existsOn(self: *Rig, host: Host, path: [:0]const u8) bool {
        switch (host) {
            .local => return linux.errno(linux.access(path.ptr, linux.F_OK)) == .SUCCESS,
            .guest => {
                const r = self.runOn(host, &.{ "test", "-e", path }, &self.env, null) catch return false;
                defer self.freeRun(r);
                return r.term.success();
            },
        }
    }

    /// A seam's FIFO for the daemon under `ident`: made on ITS host (a
    /// path under the run root exists on every host of the run).
    fn mkfifoFor(self: *Rig, ident: ?initiator.HostPair, path: [:0]const u8) !void {
        switch (self.hostOf(ident)) {
            .local => if (linux.errno(linux.mknodat(linux.AT.FDCWD, path.ptr, linux.S.IFIFO | 0o600, 0)) != .SUCCESS) return error.Fifo,
            .guest => |g| {
                const r = try self.runOn(.{ .guest = g }, &.{ "mkfifo", "-m", "600", path }, &self.env, null);
                defer self.freeRun(r);
                if (!r.term.success()) return error.Fifo;
            },
        }
    }

    /// The seam released: the FIFO opened for writing on the daemon's host
    /// (its holder's read side is open, so the open completes at once);
    /// bounded by `deadline_ns` — `Timeout` past it, nothing released.
    fn releaseFifoFor(self: *Rig, ident: ?initiator.HostPair, path: [:0]const u8, deadline_ns: u64) !void {
        switch (self.hostOf(ident)) {
            .local => return releaseFifoBounded(path, deadline_ns),
            .guest => |g| {
                var tb: [16]u8 = undefined;
                const secs = try std.fmt.bufPrint(&tb, "{d}", .{@max(deadline_ns / std.time.ns_per_s, 1)});
                const r = try self.runOn(.{ .guest = g }, &.{ "timeout", secs, "sh", "-c", "exec 3>\"$0\"", path }, &self.env, null);
                defer self.freeRun(r);
                if (!r.term.success()) return error.Timeout;
            },
        }
    }

    /// Live controllers of `nqn` on every host of the rig — the census a
    /// row states as "the rig's connect and host B's".
    fn controllersOfEverywhere(self: *Rig, nqn: []const u8) !u32 {
        var n = try self.controllersOf(nqn, null);
        const h = &(self.hosts orelse return n);
        for ([_][]const u8{ h.guest_b, h.guest_c }) |g| {
            const r = try self.runOn(.{ .guest = g }, &.{ "sh", "-c", "grep -lxF \"$0\" /sys/class/nvme/nvme*/subsysnqn 2>/dev/null | wc -l", nqn }, &self.env, null);
            defer self.freeRun(r);
            n += std.fmt.parseInt(u32, std.mem.trim(u8, r.stdout, " \n"), 10) catch 0;
        }
        return n;
    }

    /// The daemon alive on its host (`kill -0` on a guest: its `incus exec`
    /// here outlives it by a beat).
    fn daemonAlive(self: *Rig, d: usize) bool {
        const dm = &self.daemons.items[d];
        switch (dm.host) {
            .local => return alive(dm.pid),
            .guest => {
                const rp = self.remotePid(d) catch return false;
                var pb: [16]u8 = undefined;
                const r = self.runOn(dm.host, &.{ "kill", "-0", std.fmt.bufPrint(&pb, "{d}", .{rp}) catch unreachable }, &self.env, null) catch return false;
                defer self.freeRun(r);
                return r.term.success();
            },
        }
    }

    fn remotePid(self: *Rig, d: usize) !linux.pid_t {
        if (self.daemons.items[d].remote_pid) |p| return p;
        try self.readRemotePid(d);
        return self.daemons.items[d].remote_pid.?;
    }

    /// The guest daemon's pid: the shell prelude's line in its log.
    fn readRemotePid(self: *Rig, d: usize) !void {
        try self.awaitLog(d, remote_pid_needle, ready_wait_ns);
        const text = try self.readLog(d);
        defer self.gpa.free(text);
        const line = lineAfter(text, remote_pid_needle) orelse return error.NoRemotePid;
        self.daemons.items[d].remote_pid = std.fmt.parseInt(linux.pid_t, std.mem.trim(u8, line, " \r"), 10) catch return error.NoRemotePid;
    }

    const remote_pid_needle = "rig: remote pid ";

    /// Teardown by manifest: daemons killed, controllers disconnected,
    /// shares unshared; then the residue census.
    fn deinit(self: *Rig) void {
        for (self.daemons.items, 0..) |*d, i| {
            if (!d.reaped) {
                switch (d.host) {
                    .local => _ = linux.kill(d.pid, .KILL),
                    .guest => self.signal(i, .KILL) catch {},
                }
                _ = d.child.wait(self.io) catch {};
                d.reaped = true;
            }
            switch (d.host) {
                .local => _ = linux.umount2(d.mp.ptr, linux.MNT.DETACH),
                .guest => if (self.runOn(d.host, &.{ "umount", "-l", d.mp }, &self.env, null)) |r| self.freeRun(r) else |_| {},
            }
            d.log_file.close(self.io);
            self.gpa.free(d.log_path);
            self.gpa.free(d.mp);
        }
        self.daemons.deinit(self.gpa);
        for (self.connects.items) |*c| switch (c.host) {
            .local => disconnectQuiet(c),
            // The guest's controller: the verb under the identity, quietly.
            .guest => self.disconnectVerbQuiet(c),
        };
        self.connects.deinit(self.gpa);
        for (self.shares.items) |s| {
            // Every controller of a harness subsystem is the harness's own
            // (a killed daemon's associations included): deleted before
            // the share goes, so a failed leg leaves no controller behind.
            const ctrls = initiator.listControllers(self.gpa, initiator.SYSFS_ROOT) catch &.{};
            defer self.gpa.free(ctrls);
            for (ctrls) |c| if (std.mem.eql(u8, c.subsysnqnOf(), s)) {
                initiator.deleteController(c.instance) catch {};
                _ = initiator.awaitControllerGone(c.instance);
            };
            // The verb first; a share whose record a leg deleted (the
            // ledger-loss rows) is torn down by the walk — the harness's
            // own objects are its own to remove.
            var removed = false;
            if (self.sqz(&.{ "nvmeof", "unshare", s })) |r| {
                removed = r.term.success();
                self.freeRun(r);
            } else |_| {}
            if (!removed) self.teardownByWalk(s);
            self.gpa.free(s);
        }
        self.shares.deinit(self.gpa);
        for (self.unshared.items) |s| self.gpa.free(s);
        self.unshared.deinit(self.gpa);
        for (self.port_probes.items) |fd| _ = linux.close(fd);
        self.port_probes.deinit(self.gpa);
        self.share_ports.deinit(self.gpa);
        self.pool.deinit();
        Io.Dir.cwd().deleteTree(self.io, self.root) catch {};
        if (self.hosts) |*h| {
            for ([_]struct { g: []const u8, rooted: bool }{ .{ .g = h.guest_b, .rooted = h.rooted_b }, .{ .g = h.guest_c, .rooted = h.rooted_c } }) |e| {
                if (!e.rooted) continue;
                if (std.process.run(self.gpa, self.io, .{ .argv = &.{ "incus", "exec", e.g, "--force-noninteractive", "--", "rm", "-rf", self.root }, .environ_map = &self.env })) |r| self.freeRun(r) else |_| {}
            }
            Io.Dir.cwd().deleteTree(self.io, h.share_dir) catch {};
            h.deinit(self.gpa);
        }
        self.env.deinit();
        self.gpa.free(self.bin);
        self.gpa.free(self.root);
        self.gpa.free(self.state);
        self.gpa.destroy(self);
    }

    /// Teardown of a leg's subsystem straight through configfs (its live
    /// listeners' port ids; ports go last-out), for objects whose record
    /// a leg removed on purpose.
    fn teardownByWalk(self: *Rig, nqn: []const u8) void {
        const fs = configfs.RealFs.face();
        var walk = configfs.walkLive(fs, self.gpa) catch return;
        defer walk.deinit(self.gpa);
        const live = walk.find(nqn) orelse return;
        var ids: [16]u16 = undefined;
        var n: usize = 0;
        for (live.listeners) |l| if (n < ids.len) {
            ids[n] = l.port_id;
            n += 1;
        };
        _ = configfs.teardown(fs, self.gpa, .{ .subnqn = nqn, .port_ids = ids[0..n], .allow_hosts = &.{}, .host_named_elsewhere = struct {
            fn f(_: *const anyopaque, _: []const u8) bool {
                return true;
            }
        }.f, .ctx = @ptrCast(self) }) catch {};
    }

    fn sqz(self: *Rig, argv_tail: []const []const u8) !std.process.RunResult {
        return self.sqzEnv(argv_tail, &self.env);
    }

    fn sqzEnv(self: *Rig, argv_tail: []const []const u8, env: *const std.process.Environ.Map) !std.process.RunResult {
        return self.sqzEnvOn(.local, argv_tail, env);
    }

    /// The verb on `host`: the staged binary here, its shared copy on a guest.
    fn sqzEnvOn(self: *Rig, host: Host, argv_tail: []const []const u8, env: *const std.process.Environ.Map) !std.process.RunResult {
        var argv: [24][]const u8 = undefined;
        argv[0] = self.binOn(host);
        for (argv_tail, 0..) |a, i| argv[i + 1] = a;
        return self.runOn(host, argv[0 .. argv_tail.len + 1], env, null);
    }

    fn binOn(self: *Rig, host: Host) []const u8 {
        return switch (host) {
            .local => self.bin,
            .guest => self.hosts.?.shared_bin,
        };
    }

    /// The teardown's disconnect of a guest's controller: the verb under
    /// its identity, nothing judged.
    fn disconnectVerbQuiet(self: *Rig, c: *const Connected) void {
        var env_b: ?std.process.Environ.Map = if (c.ident()) |i| (self.envWith(i) catch null) else null;
        defer if (env_b) |*e| e.deinit();
        const r = self.sqzEnvOn(c.host, &.{ "nvmeof", "disconnect", "--identity-only", c.nqn() }, if (env_b) |*e| e else &self.env) catch return;
        self.freeRun(r);
    }

    fn freeRun(self: *Rig, r: std.process.RunResult) void {
        self.gpa.free(r.stdout);
        self.gpa.free(r.stderr);
    }

    /// Run and REQUIRE success; both streams printed on failure.
    fn sqzOk(self: *Rig, argv_tail: []const []const u8) ![]u8 {
        const r = try self.sqz(argv_tail);
        defer self.gpa.free(r.stderr);
        if (!r.term.success()) {
            std.debug.print("\n--- squeezefs {s} failed ({f}) ---\n--- stdout ---\n{s}\n--- stderr ---\n{s}\n", .{ argv_tail[0], r.term, r.stdout, r.stderr });
            self.gpa.free(r.stdout);
            return error.VerbFailed;
        }
        return r.stdout;
    }

    /// An env with the second identity pair.
    fn envWith(self: *Rig, ident: initiator.HostPair) !std.process.Environ.Map {
        var e = try self.envWithKnob(hostnqn_knob, ident.hostnqn);
        errdefer e.deinit();
        try e.put(hostid_knob, ident.hostid);
        return e;
    }

    /// The rig's env plus one knob row.
    fn envWithKnob(self: *Rig, key: []const u8, value: []const u8) !std.process.Environ.Map {
        var e = std.process.Environ.Map.init(self.gpa);
        errdefer e.deinit();
        var it = self.env.iterator();
        while (it.next()) |kv| try e.put(kv.key_ptr.*, kv.value_ptr.*);
        try e.put(key, value);
        return e;
    }

    fn nqnFor(self: *Rig, buf: *[256]u8, name: []const u8) []const u8 {
        return std.fmt.bufPrint(buf, "nqn.2026-10.io.squeezefs:fideli-{d}-{s}", .{ self.pid, name }) catch unreachable;
    }

    /// A subsystem this run made (its harness NQNs and its hand-built
    /// one): the host-global censuses judge only these — a concurrent
    /// run's objects come and go beside them.
    fn ownsNqn(self: *Rig, nqn: []const u8) bool {
        var b: [64]u8 = undefined;
        const harness = std.fmt.bufPrint(&b, "nqn.2026-10.io.squeezefs:fideli-{d}-", .{self.pid}) catch unreachable;
        var hb: [64]u8 = undefined;
        const hand = std.fmt.bufPrint(&hb, "nqn.2026-10.example:hand-{d}", .{self.pid}) catch unreachable;
        return std.mem.startsWith(u8, nqn, harness) or std.mem.eql(u8, nqn, hand);
    }

    /// A TCP service port of this run's own: the kernel's ephemeral choice
    /// (`bind(127.0.0.1:0)` + `getsockname`), its probe socket held bound —
    /// SO_REUSEADDR, never listening — until the rig ends, so no concurrent
    /// run's `bind(0)` is handed it; nvmet-tcp's listener binds it beside
    /// the probe (`nvmet_tcp_add_port` sets SO_REUSEADDR, and only a
    /// LISTENING holder conflicts). Two gate runs on one venue (several
    /// worktrees) never meet on a port — the fixed ports they shared did.
    fn tcpPort(self: *Rig) !u16 {
        const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(rc) != .SUCCESS) return error.PortProbeFailed;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        const on: c_int = 1;
        if (linux.errno(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&on), @sizeOf(c_int))) != .SUCCESS) return error.PortProbeFailed;
        var addr: linux.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, loopback_v4) };
        if (linux.errno(linux.bind(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in))) != .SUCCESS) return error.PortProbeFailed;
        var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
        if (linux.errno(linux.getsockname(fd, @ptrCast(&addr), &len)) != .SUCCESS) return error.PortProbeFailed;
        try self.port_probes.append(self.gpa, fd);
        return std.mem.bigToNative(u16, addr.port);
    }

    /// This run's meta and data service ports on tcp; 0 (unused) on loop.
    fn servicePorts(self: *Rig, transport: configfs.Trtype) ![2]u16 {
        if (transport == .loop) return .{ 0, 0 };
        return .{ try self.tcpPort(), try self.tcpPort() };
    }

    /// `share --create-size` under the harness NQN; recorded in the manifest.
    fn share(self: *Rig, name: []const u8, size: u64, transport: configfs.Trtype, port: u16) ![]u8 {
        var bb: [linux.PATH_MAX]u8 = undefined;
        const backing = try std.fmt.bufPrint(&bb, "{s}/{s}.img", .{ self.root, name });
        return self.shareWith(name, backing, size, transport, port);
    }

    /// `share` of a backing that exists (a block device the leg made);
    /// `size` non-null creates a file backing of that size.
    fn shareWith(self: *Rig, name: []const u8, backing: []const u8, size: ?u64, transport: configfs.Trtype, port: u16) ![]u8 {
        var nb: [256]u8 = undefined;
        const nqn = self.nqnFor(&nb, name);
        var sb: [32]u8 = undefined;
        var pb: [8]u8 = undefined;
        const port_text = try std.fmt.bufPrint(&pb, "{d}", .{port});
        var argv: [12][]const u8 = undefined;
        var n: usize = 0;
        for ([_][]const u8{ "nvmeof", "share", "--subnqn", nqn }) |a| {
            argv[n] = a;
            n += 1;
        }
        const tail: []const []const u8 = switch (transport) {
            .loop => &.{ "--transport", "loop" },
            .tcp => &.{ "--ip", self.listenIp(), "--port", port_text },
        };
        for (tail) |a| {
            argv[n] = a;
            n += 1;
        }
        if (size) |s| {
            argv[n] = "--create-size";
            argv[n + 1] = try std.fmt.bufPrint(&sb, "{d}", .{s});
            n += 2;
        }
        argv[n] = backing;
        n += 1;
        const out = try self.sqzOk(argv[0..n]);
        defer self.gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "shared ") != null);
        try testing.expect(std.mem.indexOf(u8, out, "resv_enable=1") != null);
        const owned = try self.gpa.dupe(u8, nqn);
        try self.shares.append(self.gpa, owned);
        try self.share_ports.append(self.gpa, .{ .nqn = owned, .port = port });
        return owned;
    }

    /// The port `connect` uses: the caller's, or the share's own when a
    /// loop-written row runs on tcp under the cross-host rig.
    fn portFor(self: *Rig, nqn: []const u8, transport: configfs.Trtype, port: u16) u16 {
        if (port != 0 or transport == .loop) return port;
        for (self.share_ports.items) |sp| if (std.mem.eql(u8, sp.nqn, nqn)) return sp.port;
        return port;
    }

    /// The NQN string stays the rig's until its teardown: the caller still
    /// holds it (the residue census after the unshare reads it).
    fn unshare(self: *Rig, nqn: []const u8) !void {
        const out = try self.sqzOk(&.{ "nvmeof", "unshare", nqn });
        defer self.gpa.free(out);
        try self.rememberUnshared(nqn);
    }

    fn rememberUnshared(self: *Rig, nqn: []const u8) !void {
        for (self.shares.items, 0..) |s, i| if (std.mem.eql(u8, s, nqn)) {
            try self.unshared.ensureUnusedCapacity(self.gpa, 1);
            self.unshared.appendAssumeCapacity(self.shares.orderedRemove(i));
            break;
        };
    }

    fn connect(self: *Rig, nqn: []const u8, transport: configfs.Trtype, port: u16, ident: ?initiator.HostPair, extra: []const []const u8) !Connected {
        return self.connectAt(nqn, transport, self.listenIp(), self.portFor(nqn, transport, port), ident, extra);
    }

    /// `nvmeof connect` to one listener address (a second path of a share
    /// connected by hand — the metadata volume's multipath).
    fn connectAt(self: *Rig, nqn: []const u8, transport: configfs.Trtype, ip: []const u8, port: u16, ident: ?initiator.HostPair, extra: []const []const u8) !Connected {
        const this_ident: []const u8 = if (ident) |i| i.hostnqn else host_default_ident;
        const host = self.hostOf(ident);
        // A guest is a kernel of its own: the Y rule judges this kernel's identities.
        if (host == .local and secondIdentityUnderY(multipath.readMultipathParam(), self.first_ident, this_ident)) {
            return testkit.skip(@src(), .no_kernel_feature, "nvme_core.multipath=Y: a second host identity on this kernel would merge into the first's head; this row runs cross-host on the Y rig (decision 0004 §8.4)");
        }
        if (host == .local and self.first_ident == null) self.first_ident = this_ident;
        var env_b: ?std.process.Environ.Map = if (ident) |i| try self.envWith(i) else null;
        defer if (env_b) |*e| e.deinit();
        var argv: [16][]const u8 = undefined;
        var n: usize = 0;
        argv[n] = "nvmeof";
        argv[n + 1] = "connect";
        n += 2;
        var pb: [8]u8 = undefined;
        if (transport == .loop) {
            argv[n] = "--transport";
            argv[n + 1] = "loop";
            n += 2;
        } else {
            argv[n] = "--ip";
            argv[n + 1] = ip;
            argv[n + 2] = "--port";
            argv[n + 3] = try std.fmt.bufPrint(&pb, "{d}", .{port});
            n += 4;
        }
        for (extra) |e| {
            argv[n] = e;
            n += 1;
        }
        argv[n] = nqn;
        n += 1;
        const r = try self.sqzEnvOn(host, argv[0..n], if (env_b) |*e| e else &self.env);
        defer self.freeRun(r);
        if (!r.term.success()) {
            std.debug.print("\n--- connect {s} on {s} failed ({f}) ---\n{s}\n{s}\n", .{ nqn, host.name(), r.term, r.stdout, r.stderr });
            return error.ConnectFailed;
        }
        var c: Connected = .{ .host = host };
        if (ident) |i| {
            @memcpy(c.hostnqn_buf[0..i.hostnqn.len], i.hostnqn);
            c.hostnqn_len = i.hostnqn.len;
            @memcpy(c.hostid_buf[0..i.hostid.len], i.hostid);
            c.hostid_len = i.hostid.len;
        }
        @memcpy(c.subnqn[0..nqn.len], nqn);
        c.subnqn_len = nqn.len;
        if (lineAfter(r.stdout, "  timeouts ") == null) return error.ConnectOutput;
        const dev = lineAfter(r.stdout, "  device ") orelse return error.ConnectOutput;
        @memcpy(c.device[0..dev.len], dev);
        c.device_len = dev.len;
        const chr = lineAfter(r.stdout, "  char ") orelse return error.ConnectOutput;
        @memcpy(c.char[0..chr.len], chr);
        c.char_len = chr.len;
        c.instance = std.fmt.parseInt(u32, lineAfter(r.stdout, "  instance ") orelse return error.ConnectOutput, 10) catch return error.ConnectOutput;
        try self.connects.append(self.gpa, c);
        return c;
    }

    fn disconnect(self: *Rig, c: *const Connected) !void {
        var env_b: ?std.process.Environ.Map = if (c.ident()) |i| try self.envWith(i) else null;
        defer if (env_b) |*e| e.deinit();
        const r = try self.sqzEnvOn(c.host, &.{ "nvmeof", "disconnect", "--identity-only", c.nqn() }, if (env_b) |*e| e else &self.env);
        defer self.freeRun(r);
        if (!r.term.success()) {
            std.debug.print("\n--- disconnect {s} on {s} failed ({f}) ---\n{s}\n", .{ c.nqn(), c.host.name(), r.term, r.stderr });
            return error.DisconnectFailed;
        }
        self.forget(c);
    }

    /// Drop a controller the leg removed by hand from the manifest: its
    /// instance number may be another run's controller by the teardown.
    fn forget(self: *Rig, c: *const Connected) void {
        for (self.connects.items, 0..) |cc, i| if (cc.instance == c.instance) {
            _ = self.connects.orderedRemove(i);
            break;
        };
    }

    fn disconnectQuiet(c: *const Connected) void {
        initiator.deleteController(c.instance) catch {};
        _ = initiator.awaitControllerGone(c.instance);
    }

    fn listJson(self: *Rig) ![]u8 {
        return self.sqzOk(&.{ "nvmeof", "list", "--json" });
    }

    /// `config set-fabric-endpoints` for the set's FIRST data volume: the
    /// record that makes the data volume the daemon's own connect.
    fn setDataEndpoint(self: *Rig, meta_uri: []const u8, transport: configfs.Trtype, port: u16, data_nqn: []const u8) !void {
        const show = try self.sqzOk(&.{ "config", "show", "--json", meta_uri });
        defer self.gpa.free(show);
        const tag = json_scan.string(show, "vol_tag") orelse return error.NoVolTag;
        var spec: [400]u8 = undefined;
        const word = switch (transport) {
            .tcp => try std.fmt.bufPrint(&spec, "{s}=tcp:{s}:{d}:{s}", .{ tag, self.listenIp(), port, data_nqn }),
            .loop => try std.fmt.bufPrint(&spec, "{s}=loop:::{s}", .{ tag, data_nqn }),
        };
        const out = try self.sqzOk(&.{ "config", "set-fabric-endpoints", meta_uri, word });
        defer self.gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "fabric endpoints set") != null);
    }

    /// The controllers of `nqn` under `ident`, deleted (a daemon's
    /// leftovers after a kill -9 are the rig's to sweep); the count.
    fn disconnectIdentity(self: *Rig, nqn: []const u8, ident: initiator.HostPair) !u32 {
        const host = self.hostOf(ident);
        if (host == .guest) {
            // The guest's sysfs is its own: the verb there, its count read
            // ("disconnected N controller(s) of …"); it waits the controllers out itself.
            var env_b = try self.envWith(ident);
            defer env_b.deinit();
            const r = try self.sqzEnvOn(host, &.{ "nvmeof", "disconnect", "--identity-only", nqn }, &env_b);
            defer self.freeRun(r);
            if (!r.term.success()) {
                // Nothing under the identity: 0, as the sysfs walk answers here.
                if (std.mem.indexOf(u8, r.stderr, "no connected controller found") != null) return 0;
                std.debug.print("\n--- disconnect {s} on {s} failed ({f}) ---\n{s}\n", .{ nqn, host.name(), r.term, r.stderr });
                return error.DisconnectFailed;
            }
            const after = lineAfter(r.stdout, "disconnected ") orelse return error.DisconnectOutput;
            const sp = std.mem.indexOfScalar(u8, after, ' ') orelse return error.DisconnectOutput;
            return std.fmt.parseInt(u32, after[0..sp], 10) catch return error.DisconnectOutput;
        }
        const n = try initiator.disconnect(self.gpa, .{ .subsysnqn = nqn, .identity = .{ .hostnqn = ident.hostnqn, .hostid = ident.hostid } });
        const deadline = clock.monotonicNs() + initiator.DISCONNECT_WAIT_S * std.time.ns_per_s;
        while (clock.monotonicNs() < deadline) {
            if ((try self.controllersOf(nqn, ident)) == 0) break;
            sleepMs(50);
        }
        return n;
    }

    /// Live controllers of `nqn` carrying `ident` (null = any identity).
    fn controllersOf(self: *Rig, nqn: []const u8, ident: ?initiator.HostPair) !u32 {
        const ctrls = try initiator.listControllers(self.gpa, initiator.SYSFS_ROOT);
        defer self.gpa.free(ctrls);
        var n: u32 = 0;
        for (ctrls) |c| {
            if (!std.mem.eql(u8, c.subsysnqnOf(), nqn)) continue;
            if (ident) |i| if (!c.hasIdentity(i.hostnqn, i.hostid)) continue;
            n += 1;
        }
        return n;
    }

    /// `/sys/class/nvme` as a sorted census of `nvme<N>` names, for the
    /// "as it was" comparison around a mount.
    fn controllerCensus(self: *Rig) ![]u8 {
        const ctrls = try initiator.listControllers(self.gpa, initiator.SYSFS_ROOT);
        defer self.gpa.free(ctrls);
        var out: Io.Writer.Allocating = .init(self.gpa);
        errdefer out.deinit();
        for (ctrls) |c| {
            if (!self.ownsNqn(c.subsysnqnOf())) continue;
            try out.writer.print("{s}:{s}:{s}\n", .{ c.nameOf(), c.subsysnqnOf(), c.hostnqnOf() });
        }
        return out.toOwnedSlice();
    }

    fn resvReportJson(self: *Rig, dev: []const u8) ![]u8 {
        return self.sqzOk(&.{ "nvmeof", "resv-report", "--json", dev });
    }

    /// The ledger record of `nqn`.
    fn ledgerRecord(self: *Rig, nqn: []const u8) !?ledger.Record {
        var store = try ledger.Store.init(self.gpa, self.pool, self.state);
        var l = try store.load();
        defer l.deinit(self.gpa);
        const r = l.find(nqn) orelse return null;
        return try r.clone(self.gpa);
    }

    /// O_DIRECT round trip of `roundtrip_len` random bytes through the
    /// io_uring file layer on the block node; the content read back
    /// equals what was written (hash64 per chunk).
    fn roundTrip(self: *Rig, dev: []const u8) !void {
        _ = uring_fs.registerMetaDevice(self.gpa, &self.env, dev) catch return error.DirectOpenRefused;
        var buf = try uring_fs.AlignedBuf.zeroed(self.gpa, roundtrip_chunk, 4096);
        defer buf.deinit();
        var sums: [roundtrip_len / roundtrip_chunk]u64 = undefined;
        var prng = std.Random.DefaultPrng.init(@intCast(self.pid));
        for (&sums, 0..) |*s, i| {
            prng.random().bytes(buf.bytes);
            s.* = checksum.hash64(buf.bytes);
            try self.pool.writeAt(dev, i * roundtrip_chunk, buf.bytes);
        }
        try self.pool.fdatasync(dev);
        for (sums, 0..) |s, i| {
            var res = try self.pool.readAt(dev, i * roundtrip_chunk, roundtrip_chunk);
            defer res.deinit();
            try testing.expectEqual(s, checksum.hash64(res.bytes()));
        }
    }

    // ---- daemons (foreground mounts) ----

    fn spawnMount(self: *Rig, name: []const u8, meta_uri: []const u8, ident: ?initiator.HostPair, extra: []const []const u8) !usize {
        var env_b: ?std.process.Environ.Map = if (ident) |i| try self.envWith(i) else null;
        defer if (env_b) |*e| e.deinit();
        return self.spawnMountEnvOn(self.hostOf(ident), name, meta_uri, if (env_b) |*e| e else &self.env, extra);
    }

    /// A foreground mount under an explicit environment (a knob row set
    /// beside the rig's identity).
    fn spawnMountEnv(self: *Rig, name: []const u8, meta_uri: []const u8, env: *const std.process.Environ.Map, extra: []const []const u8) !usize {
        return self.spawnMountEnvOn(self.hostOfHostnqn(env.get(hostnqn_knob)), name, meta_uri, env, extra);
    }

    /// The daemon on `host`. On a guest: `incus exec` runs a shell that
    /// prints its pid (the daemon's, `exec` keeps it), makes the
    /// mountpoint under the guest's own run root and execs the shared
    /// binary; its output streams into the local log, so the log readers
    /// are the same, and the local child is the `incus exec`.
    fn spawnMountEnvOn(self: *Rig, host: Host, name: []const u8, meta_uri: []const u8, env: *const std.process.Environ.Map, extra: []const []const u8) !usize {
        const mp = try std.fmt.allocPrintSentinel(self.gpa, "{s}/mnt-{s}", .{ self.root, name }, 0);
        errdefer self.gpa.free(mp);
        if (host == .local) _ = linux.mkdir(mp.ptr, 0o755);
        const log_path = try std.fmt.allocPrintSentinel(self.gpa, "{s}/{s}.log", .{ self.root, name }, 0);
        errdefer self.gpa.free(log_path);
        const log_file = try Io.Dir.cwd().createFile(self.io, log_path, .{ .truncate = false });
        errdefer log_file.close(self.io);
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(self.gpa);
        var owned: std.ArrayList([]u8) = .empty;
        defer {
            for (owned.items) |o| self.gpa.free(o);
            owned.deinit(self.gpa);
        }
        switch (host) {
            .local => {
                try argv.appendSlice(self.gpa, &.{ self.bin, "mount" });
                try argv.appendSlice(self.gpa, extra);
                try argv.appendSlice(self.gpa, &.{ meta_uri, mp });
            },
            .guest => |g| {
                try self.incusExecPrefix(&argv, &owned, g, env, null);
                var line: Io.Writer.Allocating = .init(self.gpa);
                defer line.deinit();
                try line.writer.print("echo '{s}'$$; mkdir -p '{s}'; exec '{s}' mount", .{ remote_pid_needle, mp, self.hosts.?.shared_bin });
                for (extra) |e| try line.writer.print(" '{s}'", .{e});
                try line.writer.print(" '{s}' '{s}'", .{ meta_uri, mp });
                const script = try self.gpa.dupe(u8, line.written());
                try owned.append(self.gpa, script);
                try argv.appendSlice(self.gpa, &.{ "sh", "-c", script });
            },
        }
        const child = try std.process.spawn(self.io, .{ .argv = argv.items, .environ_map = if (host == .local) env else &self.env, .stdin = .ignore, .stdout = .{ .file = log_file }, .stderr = .{ .file = log_file } });
        try self.daemons.append(self.gpa, .{ .child = child, .pid = child.id.?, .log_path = log_path, .mp = mp, .log_file = log_file, .host = host });
        return self.daemons.items.len - 1;
    }

    fn readLog(self: *Rig, d: usize) ![]u8 {
        return Io.Dir.cwd().readFileAlloc(self.io, self.daemons.items[d].log_path, self.gpa, .limited(16 << 20));
    }

    /// The daemon's last `n` log lines (a miss's diagnosis).
    fn printLogTail(self: *Rig, d: usize, n: usize) void {
        const text = self.readLog(d) catch return;
        defer self.gpa.free(text);
        var start = text.len;
        var lines: usize = 0;
        while (start > 0 and lines <= n) : (start -= 1) {
            if (text[start - 1] == '\n') lines += 1;
        }
        std.debug.print("--- the last {d} lines of {s}'s log ---\n{s}\n", .{ n, self.daemons.items[d].mp, text[start..] });
    }

    /// Bounded poll of the daemon's log for a needle; a dead daemon fails.
    fn awaitLog(self: *Rig, d: usize, needle: []const u8, deadline_ns: u64) !void {
        const deadline = clock.monotonicNs() + deadline_ns;
        while (true) {
            const text = try self.readLog(d);
            defer self.gpa.free(text);
            if (std.mem.indexOf(u8, text, needle) != null) return;
            if (!alive(self.daemons.items[d].pid)) {
                std.debug.print("\n--- daemon died waiting for '{s}' ---\n{s}\n", .{ needle, text });
                return error.DaemonDied;
            }
            if (clock.monotonicNs() >= deadline) {
                std.debug.print("\n--- timed out waiting for '{s}' ---\n{s}\n", .{ needle, text });
                // A live daemon that never printed the line is stuck somewhere:
                // its threads and parked fibers (a bring-up hang after a claim
                // reclaim, "the early claim probes" 2026-12-06, printed nothing).
                const dm = self.daemons.items[d];
                if (dm.host == .local and !dm.reaped) testkit_threads.printWedge(self.io, "", dm.pid, dm.log_path, self.gpa);
                return error.Timeout;
            }
            sleepMs(50);
        }
    }

    /// How a leg's daemon enters the world, for the blind-rule refusals
    /// (decision 0004 §4.4.2, KD19, rows F15, F16, F16b). Every step runs in the
    /// forked child between `fork` and `execve`, on an argv and environ built
    /// before it, so a row needs no `unshare`, `nsenter` or `mount` binary.
    const Ns = struct {
        /// A MOUNT namespace of its own, made recursively private so nothing it
        /// mounts reaches the host.
        mount_ns: bool = false,
        /// With `mount_ns`: a tmpfs over the host's registry root — a container's
        /// own `/run`, which pid 1's view does not have (F15).
        tmpfs_registry: bool = false,
        /// A UTS namespace of its own under this hostname (F16): the set's second
        /// hostname on the host. With `uts_of`, this changes THAT namespace's name
        /// instead — the host's name moving under a running sibling (F16b).
        hostname: ?[:0]const u8 = null,
        /// Live in `pid`'s UTS namespace rather than this process's: F16b's two
        /// daemons share the one namespace whose name changes between them.
        uts_of: ?linux.pid_t = null,
    };

    /// `spawnMount` under a namespace posture. The child reports a failed
    /// namespace step on a `CLOEXEC` pipe, so an EOF there is the exec's own
    /// success and a byte says which step refused.
    fn spawnMountNs(self: *Rig, name: []const u8, meta_uri: []const u8, env: *const std.process.Environ.Map, ns: Ns, extra: []const []const u8) !usize {
        const gpa = self.gpa;
        const mp = try std.fmt.allocPrintSentinel(gpa, "{s}/mnt-{s}", .{ self.root, name }, 0);
        // Once the daemon record exists, `deinit` frees these. An earlier error
        // still has to, including a namespace step that refuses after the append.
        var owned_by_daemon = false;
        errdefer if (!owned_by_daemon) gpa.free(mp);
        _ = linux.mkdir(mp.ptr, 0o755);
        const log_path = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}.log", .{ self.root, name }, 0);
        errdefer if (!owned_by_daemon) gpa.free(log_path);
        const log_file = try Io.Dir.cwd().createFile(self.io, log_path, .{ .truncate = false });
        errdefer if (!owned_by_daemon) log_file.close(self.io);
        // argv, environ and the registry root are complete before the fork: the
        // child allocates nothing between `unshare` and `execve`.
        var words: [12]?[*:0]const u8 = undefined; // the extras; the parent frees them after the fork
        var word_n: usize = 0;
        var argv: [20]?[*:0]const u8 = undefined;
        var n: usize = 0;
        argv[n] = self.bin.ptr;
        n += 1;
        argv[n] = "mount";
        n += 1;
        for (extra) |e| {
            words[word_n] = @ptrCast(try std.fmt.allocPrintSentinel(gpa, "{s}", .{e}, 0));
            argv[n] = words[word_n];
            word_n += 1;
            n += 1;
        }
        const uri = try std.fmt.allocPrintSentinel(gpa, "{s}", .{meta_uri}, 0);
        argv[n] = @ptrCast(uri);
        n += 1;
        argv[n] = mp.ptr;
        n += 1;
        argv[n] = null; // the sentinel sits at `n`; the slice length is the argument count
        const argv_z: [:null]?[*:0]const u8 = argv[0..n :null];
        // One slot per variable, plus the sentinel `allocSentinel` stores past
        // the length. Slicing `0 .. len + 1 : null` reads one past that slot.
        const env_keys = env.keys();
        const envp = try gpa.allocSentinel(?[*:0]const u8, env_keys.len, null);
        var nfilled: usize = 0;
        errdefer {
            for (envp[0..nfilled]) |slot| gpa.free(std.mem.span(slot.?));
            gpa.free(envp);
            gpa.free(uri);
            for (words[0..word_n]) |w| gpa.free(std.mem.span(w.?));
        }
        for (env_keys, env.values()) |k, v| {
            envp[nfilled] = @ptrCast(try std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ k, v }, 0));
            nfilled += 1;
        }
        const envp_z = envp;
        // The host's registry root, as the daemon itself names it (§4.4.2).
        var reg_b: [linux.PATH_MAX:0]u8 = undefined;
        const reg_root: [:0]const u8 = blk: {
            const hosts = journal_tail.HeldDir.runtimeOf(.hosts).slice();
            @memcpy(reg_b[0..hosts.len], hosts);
            reg_b[hosts.len] = 0;
            break :blk reg_b[0..hosts.len :0];
        };
        var err_fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&err_fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) {
            _ = linux.close(err_fds[0]);
            _ = linux.close(err_fds[1]);
            return error.Fork;
        }
        if (rc == 0) {
            _ = linux.close(err_fds[0]);
            const die = struct {
                fn at(pipe: linux.fd_t, step: u8) noreturn {
                    var b = step;
                    _ = linux.write(pipe, @ptrCast(&b), 1);
                    linux.exit_group(64);
                }
            }.at;
            if (ns.uts_of) |p| {
                // Enter the keeper's UTS namespace: one hostname for both daemons.
                var nb: [64:0]u8 = undefined;
                const np = std.fmt.bufPrintSentinel(&nb, "/proc/{d}/ns/uts", .{p}, 0) catch die(err_fds[1], 10);
                const nsfd = linux.open(np.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
                if (linux.errno(nsfd) != .SUCCESS) die(err_fds[1], 11);
                if (linux.errno(linux.setns(@intCast(nsfd), linux.CLONE.NEWUTS)) != .SUCCESS) die(err_fds[1], 12);
                _ = linux.close(@intCast(nsfd));
            } else if (ns.hostname != null) {
                if (linux.errno(linux.unshare(linux.CLONE.NEWUTS)) != .SUCCESS) die(err_fds[1], 13);
            }
            if (ns.hostname) |h| {
                if (linux.errno(linux.syscall2(.sethostname, @intFromPtr(h.ptr), h.len)) != .SUCCESS) die(err_fds[1], 14);
            }
            if (ns.mount_ns) {
                if (linux.errno(linux.unshare(linux.CLONE.NEWNS)) != .SUCCESS) die(err_fds[1], 15);
                // Nothing this namespace mounts reaches back out.
                if (linux.errno(linux.mount(null, "/", null, linux.MS.REC | linux.MS.PRIVATE, 0)) != .SUCCESS) die(err_fds[1], 16);
                if (ns.tmpfs_registry) {
                    // mount(2) needs the directory. One parent: `/run` exists,
                    // `/run/squeezefs` may not. EEXIST is the directory already there.
                    if (std.mem.lastIndexOfScalar(u8, reg_root, '/')) |slash| {
                        var parent: [linux.PATH_MAX]u8 = undefined;
                        const p = std.fmt.bufPrintSentinel(&parent, "{s}", .{reg_root[0..slash]}, 0) catch die(err_fds[1], 19);
                        _ = linux.mkdir(p.ptr, 0o755);
                    }
                    const mk = linux.mkdir(reg_root.ptr, 0o755);
                    const me = linux.errno(mk);
                    if (me != .SUCCESS and me != .EXIST) die(err_fds[1], 19);
                    if (linux.errno(linux.mount("tmpfs", reg_root.ptr, "tmpfs", 0, 0)) != .SUCCESS) die(err_fds[1], 17);
                }
            }
            _ = linux.dup2(log_file.handle, 1);
            _ = linux.dup2(log_file.handle, 2);
            if (log_file.handle > 2) _ = linux.close(log_file.handle);
            _ = linux.execve(self.bin.ptr, argv_z.ptr, envp_z.ptr);
            die(err_fds[1], 18);
        }
        _ = linux.close(err_fds[1]);
        var step: u8 = 0;
        const got = linux.read(err_fds[0], @ptrCast(&step), 1);
        _ = linux.close(err_fds[0]);
        const child: std.process.Child = .{ .id = @intCast(rc), .thread_handle = {}, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
        try self.daemons.append(gpa, .{ .child = child, .pid = @intCast(rc), .log_path = log_path, .mp = mp, .log_file = log_file });
        owned_by_daemon = true;
        if (linux.errno(got) == .SUCCESS and got == 1) {
            std.debug.print("\n--- the mount's namespace step {d} refused ---\n", .{step});
            return error.NamespaceRefused;
        }
        for (envp[0..nfilled]) |slot| gpa.free(std.mem.span(slot.?));
        gpa.free(envp);
        gpa.free(uri);
        for (words[0..word_n]) |w| gpa.free(std.mem.span(w.?));
        nfilled = 0;
        word_n = 0;
        return self.daemons.items.len - 1;
    }

    /// A mount that must refuse: the daemon exits and its log names KD19's
    /// reason. The log is read after the exit, so nothing races the write.
    fn expectRefused(self: *Rig, d: usize, reason: []const u8) !void {
        const dm = &self.daemons.items[d];
        const deadline = clock.monotonicNs() + ready_wait_ns;
        while (alive(dm.pid) and clock.monotonicNs() < deadline) sleepMs(20);
        const lived = alive(dm.pid);
        const term = try dm.child.wait(self.io);
        dm.reaped = true;
        const text = try self.readLog(d);
        defer self.gpa.free(text);
        if (lived) {
            std.debug.print("\n--- the mount was expected to refuse ({s}) and is still up ---\n{s}\n", .{ reason, text });
            return error.NotRefused;
        }
        if (std.mem.indexOf(u8, text, reason) == null) {
            std.debug.print("\n--- the refusal does not name '{s}' ---\n{s}\n", .{ reason, text });
            return error.ReasonMissing;
        }
        try testing.expect(!term.success());
    }

    /// The same refusal's log, again for the sentence the operator needs: the
    /// remedy KD19 promised in the line.
    fn expectRefusedText(self: *Rig, d: usize, needle: []const u8) !void {
        const text = try self.readLog(d);
        defer self.gpa.free(text);
        if (std.mem.indexOf(u8, text, needle) == null) {
            std.debug.print("\n--- the refusal does not say '{s}' ---\n{s}\n", .{ needle, text });
            return error.RemedyMissing;
        }
    }

    /// The orderly stop of a leg that mounted in a namespace of its own: SIGTERM
    /// (`cli/daemon.zig`'s orderly stop), which unmounts where the mount lives.
    /// `squeezefs umount` from this namespace could not reach it: a private mount
    /// namespace's mounts are invisible to the host's.
    fn termMount(self: *Rig, d: usize) !void {
        const dm = &self.daemons.items[d];
        _ = linux.kill(dm.pid, .TERM);
        const deadline = clock.monotonicNs() + exit_wait_ns;
        while (alive(dm.pid) and clock.monotonicNs() < deadline) sleepMs(20);
        _ = try dm.child.wait(self.io);
        dm.reaped = true;
        if (alive(dm.pid)) return error.DaemonStuck;
    }

    /// A parked child in a NEW UTS namespace under `name`: F16b's namespace, held
    /// open so both of the row's daemons enter it, and whose name the row changes
    /// while one of them runs. Teardown kills it.
    fn utsKeeper(name: [:0]const u8) !linux.pid_t {
        var ready_fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&ready_fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) return error.Fork;
        if (rc == 0) {
            _ = linux.close(ready_fds[0]);
            if (linux.errno(linux.unshare(linux.CLONE.NEWUTS)) != .SUCCESS) linux.exit_group(3);
            if (linux.errno(linux.syscall2(.sethostname, @intFromPtr(name.ptr), name.len)) != .SUCCESS) linux.exit_group(4);
            const one: u8 = 1;
            _ = linux.write(ready_fds[1], @ptrCast(&one), 1);
            _ = linux.close(ready_fds[1]);
            _ = linux.pause();
            linux.exit_group(0);
        }
        _ = linux.close(ready_fds[1]);
        var done: u8 = 0;
        if (linux.errno(linux.read(ready_fds[0], @ptrCast(&done), 1)) != .SUCCESS or done != 1) {
            _ = linux.close(ready_fds[0]);
            _ = linux.kill(@intCast(rc), .KILL);
            return error.KeeperRefused;
        }
        _ = linux.close(ready_fds[0]);
        return @intCast(rc);
    }

    /// The mount's `.stats` document.
    fn stats(self: *Rig, d: usize) ![]u8 {
        const dm = &self.daemons.items[d];
        var pb: [linux.PATH_MAX]u8 = undefined;
        const p = try std.fmt.bufPrint(&pb, "{s}/.stats", .{dm.mp});
        switch (dm.host) {
            .local => return Io.Dir.cwd().readFileAlloc(self.io, p, self.gpa, .limited(16 << 20)),
            .guest => {
                const r = try self.runOn(dm.host, &.{ "cat", p }, &self.env, null);
                defer self.gpa.free(r.stderr);
                if (!r.term.success()) {
                    self.gpa.free(r.stdout);
                    return error.FileNotFound;
                }
                return r.stdout;
            },
        }
    }

    /// Poll `.stats` until `key == want` (bounded).
    fn awaitStat(self: *Rig, d: usize, key: []const u8, want: u64, deadline_ns: u64) ![]u8 {
        const deadline = clock.monotonicNs() + deadline_ns;
        while (true) {
            const text = self.stats(d) catch |e| {
                if (clock.monotonicNs() >= deadline) return e;
                sleepMs(200);
                continue;
            };
            if (json_scan.number(text, key)) |v| if (v == want) return text;
            if (clock.monotonicNs() >= deadline) {
                std.debug.print("\n--- {s} never reached {d}: {?d} ---\n", .{ key, want, json_scan.number(text, key) });
                // The guard's words beside the counter (a continued manager
                // that never fenced: did it heartbeat at all? F3 under load,
                // 2026-12-08), then the daemon's threads and parked fibers.
                std.debug.print("--- the guard's words: heartbeats {?d} failures {?d} fenced {?d} volume_fenced {?d} pr_reacquires {?d} preempts {?d} claims_committed {?d}; lease: self_beats {?d} owner_beats {?d} parks {?d}; meta_checkpoints {?d} journal_fenced {?d}; uptime_s {?d}\n", .{ json_scan.number(text, "writer_guard_heartbeats"), json_scan.number(text, "writer_guard_heartbeat_failures"), json_scan.number(text, "writer_guard_fenced"), json_scan.number(text, "volume_fenced"), json_scan.number(text, "writer_guard_pr_reacquires"), json_scan.number(text, "writer_guard_preempts"), json_scan.number(text, "writer_guard_claims_committed"), json_scan.number(text, "lease_clock_self_beats"), json_scan.number(text, "lease_clock_owner_beats"), json_scan.number(text, "lease_clock_parks"), json_scan.number(text, "meta_checkpoint_cycles"), json_scan.number(text, "meta_journal_fenced"), json_scan.number(text, "uptime_s") });
                const dm = &self.daemons.items[d];
                if (dm.host == .local and !dm.reaped) testkit_threads.printWedge(self.io, "", dm.pid, dm.log_path, self.gpa);
                self.printLogTail(d, 60);
                return text;
            }
            self.gpa.free(text);
            sleepMs(500);
        }
    }

    /// `awaitStat` for the first of several keys to reach `want`: the
    /// stats text when one does, the last text (with the words printed)
    /// at the deadline.
    fn awaitStatAny(self: *Rig, d: usize, keys: []const []const u8, want: u64, deadline_ns: u64) ![]u8 {
        const deadline = clock.monotonicNs() + deadline_ns;
        while (true) {
            const text = self.stats(d) catch |e| {
                if (clock.monotonicNs() >= deadline) return e;
                sleepMs(200);
                continue;
            };
            for (keys) |key| if (json_scan.number(text, key)) |v| if (v >= want) return text;
            if (clock.monotonicNs() >= deadline) {
                std.debug.print("\n--- none of {d} keys reached {d} ({s} {?d}) ---\n", .{ keys.len, want, keys[0], json_scan.number(text, keys[0]) });
                const dm = &self.daemons.items[d];
                if (dm.host == .local and !dm.reaped) testkit_threads.printWedge(self.io, "", dm.pid, dm.log_path, self.gpa);
                self.printLogTail(d, 60);
                return text;
            }
            self.gpa.free(text);
            sleepMs(500);
        }
    }

    fn kill9(self: *Rig, d: usize) !void {
        const dm = &self.daemons.items[d];
        try self.signal(d, .KILL);
        _ = try dm.child.wait(self.io);
        dm.reaped = true;
        switch (dm.host) {
            .local => _ = linux.umount2(dm.mp.ptr, linux.MNT.DETACH),
            .guest => {
                const r = try self.runOn(dm.host, &.{ "umount", "-l", dm.mp }, &self.env, null);
                self.freeRun(r);
            },
        }
    }

    fn umount(self: *Rig, d: usize) !void {
        const dm = &self.daemons.items[d];
        const r = try self.sqzEnvOn(dm.host, &.{ "umount", dm.mp }, &self.env);
        defer self.freeRun(r);
        if (!r.term.success()) {
            std.debug.print("\n--- squeezefs umount {s} on {s} failed ({f}) ---\n--- stdout ---\n{s}\n--- stderr ---\n{s}\n", .{ dm.mp, dm.host.name(), r.term, r.stdout, r.stderr });
            return error.VerbFailed;
        }
        // The local child: the daemon, or the `incus exec` that ends with it.
        const deadline = clock.monotonicNs() + exit_wait_ns;
        while (alive(dm.pid) and clock.monotonicNs() < deadline) sleepMs(20);
        _ = try dm.child.wait(self.io);
        dm.reaped = true;
    }

    /// `sh -c script` with the mount as cwd, on the daemon's host; the
    /// result as it is (a row that judges the exit itself).
    fn shOn(self: *Rig, d: usize, script: []const u8) !std.process.RunResult {
        const dm = &self.daemons.items[d];
        return self.runOn(dm.host, &.{ "sh", "-c", script }, &self.env, dm.mp);
    }

    /// `sh -e -c script` with the mount as cwd, on the daemon's host.
    fn onMount(self: *Rig, d: usize, script: []const u8) ![]u8 {
        const dm = &self.daemons.items[d];
        const r = try self.runOn(dm.host, &.{ "sh", "-e", "-c", script }, &self.env, dm.mp);
        defer self.gpa.free(r.stderr);
        if (!r.term.success()) {
            std.debug.print("\n--- mount script failed ({f}): {s}\n{s}\n{s}\n", .{ r.term, script, r.stdout, r.stderr });
            self.gpa.free(r.stdout);
            return error.ScriptFailed;
        }
        return r.stdout;
    }

    /// `sh -e -c script` with the mount as cwd, inside the daemon's mount
    /// namespace. A `MS_PRIVATE` namespace's FUSE mount is invisible to this
    /// process (F15's C), and this process is multithreaded, so `setns` is
    /// refused here: the child enters the namespace, then execs.
    fn onMountNs(self: *Rig, d: usize, script: []const u8) ![]u8 {
        const gpa = self.gpa;
        const dm = &self.daemons.items[d];
        const script_z = try std.fmt.allocPrintSentinel(gpa, "{s}", .{script}, 0);
        defer gpa.free(script_z);
        var out_fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&out_fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
        var err_fds: [2]linux.fd_t = undefined;
        if (linux.errno(linux.pipe2(&err_fds, .{ .CLOEXEC = true })) != .SUCCESS) {
            _ = linux.close(out_fds[0]);
            _ = linux.close(out_fds[1]);
            return error.Pipe;
        }
        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) {
            _ = linux.close(out_fds[0]);
            _ = linux.close(out_fds[1]);
            _ = linux.close(err_fds[0]);
            _ = linux.close(err_fds[1]);
            return error.Fork;
        }
        if (rc == 0) {
            _ = linux.close(out_fds[0]);
            _ = linux.close(err_fds[0]);
            const die = struct {
                fn at(code: u8) noreturn {
                    linux.exit_group(code);
                }
            }.at;
            var nb: [64:0]u8 = undefined;
            const np = std.fmt.bufPrintSentinel(&nb, "/proc/{d}/ns/mnt", .{dm.pid}, 0) catch die(11);
            const nsfd = linux.open(np.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
            if (linux.errno(nsfd) != .SUCCESS) die(12);
            if (linux.errno(linux.setns(@intCast(nsfd), linux.CLONE.NEWNS)) != .SUCCESS) die(13);
            _ = linux.close(@intCast(nsfd));
            if (linux.errno(linux.chdir(dm.mp.ptr)) != .SUCCESS) die(14);
            _ = linux.dup2(out_fds[1], 1);
            _ = linux.dup2(err_fds[1], 2);
            if (out_fds[1] > 2) _ = linux.close(out_fds[1]);
            if (err_fds[1] > 2) _ = linux.close(err_fds[1]);
            const argv = [_:null]?[*:0]const u8{ "sh", "-e", "-c", script_z.ptr };
            const envp = [_:null]?[*:0]const u8{"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"};
            _ = linux.execve("/bin/sh", &argv, &envp);
            die(18);
        }
        _ = linux.close(out_fds[1]);
        _ = linux.close(err_fds[1]);
        const stdout = readFdAll(gpa, out_fds[0]) catch |e| {
            _ = linux.close(err_fds[0]);
            var ignored: i32 = 0;
            _ = linux.waitpid(@intCast(rc), &ignored, 0);
            return e;
        };
        errdefer gpa.free(stdout);
        const stderr = readFdAll(gpa, err_fds[0]) catch |e| {
            var ignored: i32 = 0;
            _ = linux.waitpid(@intCast(rc), &ignored, 0);
            return e;
        };
        defer gpa.free(stderr);
        var status: i32 = 0;
        if (linux.errno(linux.waitpid(@intCast(rc), &status, 0)) != .SUCCESS) return error.Wait;
        const st: u32 = @bitCast(status);
        if (!linux.W.IFEXITED(st) or linux.W.EXITSTATUS(st) != 0) {
            std.debug.print("\n--- mount script failed in the daemon's mount namespace (status {d}, exit {d}): {s}\n{s}\n{s}\n", .{ st, linux.W.EXITSTATUS(st), script, stdout, stderr });
            return error.ScriptFailed;
        }
        return stdout;
    }
};

/// Read an fd to EOF and close it. An empty read is still an allocated slice,
/// so the caller can free it.
fn readFdAll(gpa: Allocator, fd: linux.fd_t) ![]u8 {
    defer _ = linux.close(fd);
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(gpa);
    var tmp: [4096]u8 = undefined;
    while (true) {
        const n = linux.read(fd, &tmp, tmp.len);
        const e = linux.errno(n);
        if (e == .INTR) continue;
        if (e != .SUCCESS) return error.Read;
        if (n == 0) break;
        try buf.appendSlice(gpa, tmp[0..n]);
        if (buf.items.len > (1 << 20)) return error.TooBig;
    }
    if (buf.items.len == 0) {
        buf.deinit(gpa);
        return gpa.alloc(u8, 0);
    }
    return buf.toOwnedSlice(gpa);
}

fn lineAfter(text: []const u8, prefix: []const u8) ?[]const u8 {
    const at = std.mem.indexOf(u8, text, prefix) orelse return null;
    const rest = text[at + prefix.len ..];
    const end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    return rest[0..end];
}

fn alive(pid: linux.pid_t) bool {
    var pb: [64]u8 = undefined;
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/proc/{d}/stat", .{pid}) catch return false;
    const text = Io.Dir.cwd().readFile(testing.io, path, &buf) catch return false;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return false;
    if (close + 2 >= text.len) return false;
    return text[close + 2] != 'Z' and text[close + 2] != 'X';
}

fn sleepMs(ms: u64) void {
    var ts: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&ts, &ts);
}

/// The venue: root, the binary beside the cwd, `/dev/nvme-fabrics`, the
/// nvmet tree (preflight mounts configfs), `/dev/fuse`.
fn venue(gpa: Allocator, io: Io) !*Rig {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, "squeezefs", 0, .{ .TYPE = true }, &st)) != .SUCCESS) return testkit.skip(@src(), .other_step, "no ./squeezefs in the cwd — the tier runs under `zig build nvmet-smoke`");
    if (linux.geteuid() != 0) return testkit.skip(@src(), .no_root, "the nvmet target needs root");
    if (linux.errno(linux.statx(linux.AT.FDCWD, initiator.FABRICS_DEV, 0, .{ .TYPE = true }, &st)) != .SUCCESS) return testkit.skip(@src(), .no_device, initiator.FABRICS_DEV ++ " absent");
    var e: ?linux.E = null;
    if (configfs.preflight(&e) != .ready) return testkit.skip(@src(), .no_kernel_feature, "the kernel nvmet target is not ready (configfs preflight)");
    return Rig.init(gpa, io) catch |err| switch (err) {
        error.RingSetupFailed => testkit.skip(@src(), .no_kernel_feature, "the io_uring file layer's ring did not set up on this host"),
        else => err,
    };
}

/// The zero-residue census for a NQN: no subsystem, no record, no
/// controller of it.
/// After our last link left, the port is gone — or it carries only links
/// another run made (an older binary's loop share joins any loop port; two
/// runs racing for one free id share it).
fn expectPortLastOut(rig: *Rig, port_id: u16) !void {
    var walk = try configfs.walkLive(configfs.RealFs.face(), rig.gpa);
    defer walk.deinit(rig.gpa);
    const p = walk.ports.find(port_id) orelse return;
    try testing.expect(p.links.len > 0);
    for (p.links) |l| try testing.expect(!rig.ownsNqn(l));
}

/// `"subnqn":"<nqn>"` inside the list's `foreign_live` array (its entries
/// carry arrays of their own: the array ends where the next key begins).
fn foreignLiveNames(lj: []const u8, nqn: []const u8) bool {
    const at = std.mem.indexOf(u8, lj, "\"foreign_live\":[") orelse return false;
    const end = std.mem.indexOfPos(u8, lj, at, "],\"connected_fabric_disks\":") orelse lj.len;
    var nb: [320]u8 = undefined;
    const needle = std.fmt.bufPrint(&nb, "\"subnqn\":\"{s}\"", .{nqn}) catch return false;
    return std.mem.indexOf(u8, lj[at..end], needle) != null;
}

fn expectNoResidue(rig: *Rig, nqn: []const u8) !void {
    var walk = try configfs.walkLive(configfs.RealFs.face(), rig.gpa);
    defer walk.deinit(rig.gpa);
    try testing.expect(walk.find(nqn) == null);
    for (walk.ports.entries) |p| for (p.links) |l| try testing.expect(!std.mem.eql(u8, l, nqn));
    try testing.expect((try rig.ledgerRecord(nqn)) == null);
    const ctrls = try initiator.listControllers(rig.gpa, initiator.SYSFS_ROOT);
    defer rig.gpa.free(ctrls);
    for (ctrls) |c| try testing.expect(!std.mem.eql(u8, c.subsysnqnOf(), nqn));
}

/// A small configfs port id of this run's own for a hand-built foreign
/// share: below the product's and the harness's ranges, keyed by the pid
/// so two runs start apart, the first id no port holds (the probe — a
/// concurrent run's port is skipped, never reused).
fn smallPortId(fs: configfs.Fs, pid: linux.pid_t) !u16 {
    const span: u16 = configfs.PORT_ID_BASE_DEFAULT - 1;
    var id: u16 = 1 + @as(u16, @intCast(@mod(pid, span)));
    var tries: u16 = 0;
    var pb: [32]u8 = undefined;
    while (tries < span) : (tries += 1) {
        if (!fs.exists(try std.fmt.bufPrint(&pb, "ports/{d}", .{id}))) return id;
        id = if (id == span) 1 else id + 1;
    }
    return error.PortRangeExhausted;
}

fn roundtripLeg(transport: configfs.Trtype) !void {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const port = (try rig.servicePorts(transport))[0];
    const nqn = try rig.share("rt", meta_len, transport, port);
    // The live tree: resv_enable 1, the uuid the ledger recorded.
    var walk = try configfs.walkLive(configfs.RealFs.face(), gpa);
    defer walk.deinit(gpa);
    const live = walk.find(nqn).?;
    try testing.expect(live.enabled);
    var rec = (try rig.ledgerRecord(nqn)).?;
    defer rec.deinit(gpa);
    try testing.expectEqual(rec.ns_uuid, live.device_uuid.?);
    try testing.expectEqual(ledger.State.active, rec.state);
    try testing.expect(configfs.isHarnessPortId(rec.listeners[0].port_id));
    var b: [16]u8 = undefined;
    var pb: [512]u8 = undefined;
    try testing.expectEqualStrings("1", try configfs.RealFs.face().readAttr(try std.fmt.bufPrint(&pb, "subsystems/{s}/namespaces/1/resv_enable", .{nqn}), &b));
    const lj = try rig.listJson();
    defer gpa.free(lj);
    try testing.expect(std.mem.indexOf(u8, lj, "\"classification\":\"managed\"") != null);
    // Connect under the derived identity; the namespace carries the uuid.
    const c = try rig.connect(nqn, transport, port, null, &.{});
    try testing.expect(std.mem.startsWith(u8, c.dev(), "/dev/nvme"));
    try testing.expect(std.mem.startsWith(u8, c.chr(), "/dev/ng"));
    const ns = (try initiator.controllerNamespace(gpa, initiator.SYSFS_ROOT, c.instance)).?;
    try testing.expectEqual(rec.ns_uuid, ns.uuid.?);
    const lj2 = try rig.listJson();
    defer gpa.free(lj2);
    try testing.expect(std.mem.indexOf(u8, lj2, "\"connected_fabric_disks\":[{") != null);
    try rig.roundTrip(c.dev());
    // The report verb on a fresh namespace: regctl 0, RESCAP ≠ 0.
    const rr = try rig.resvReportJson(c.dev());
    defer gpa.free(rr);
    try testing.expectEqual(@as(?u64, 0), json_scan.number(rr, "regctl"));
    try testing.expect(json_scan.number(rr, "rescap").? != 0);
    try rig.disconnect(&c);
    try rig.unshare(nqn);
    try expectNoResidue(rig, nqn);
    // The port object went last-out unless another run's link rides it.
    try expectPortLastOut(rig, rec.listeners[0].port_id);
}

test "nvmet fidelity: rig-unshare-keeps-nqn — the residue census after an unshare reads the share's NQN, so the rig keeps the string until its teardown; with another live share whose NQN has the same length, the census compares every byte of it (a freed NQN reads 0x55 under the test allocator, or faults once its page is unmapped: the segfault at configfs.zig:621 in the PTPL-less restart and lapse early-end rows)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const port = (try rig.servicePorts(.loop))[0];
    const nqn = try rig.share("nqkeep1", 1 << 20, .loop, port);
    const other = try rig.share("nqkeep2", 1 << 20, .loop, port);
    try testing.expectEqual(nqn.len, other.len);
    const before = try gpa.dupe(u8, nqn);
    defer gpa.free(before);
    try rig.unshare(nqn);
    try testing.expectEqualStrings(before, nqn);
    try expectNoResidue(rig, nqn);
    try rig.unshare(other);
    try expectNoResidue(rig, other);
}

test "nvmet fidelity: roundtrip-loop — share → list managed+live → connect → the namespace carries the ledger's uuid → 64 MiB O_DIRECT round trip → resv-report → disconnect → unshare → zero residue" {
    try roundtripLeg(.loop);
}

test "nvmet fidelity: roundtrip-tcp — the same on nvmet-tcp over 127.0.0.1" {
    try roundtripLeg(.tcp);
}

/// A loop port built by hand the way an operator builds one: `addr_trtype
/// = loop`, no address, a subsystem of its own linked (so it is enabled),
/// on the run's own small id below both ranges. Removed by `deinit`
/// whatever state a failed row left it in.
const ForeignLoopPort = struct {
    nqn_buf: [64]u8 = undefined,
    nqn_len: usize = 0,
    id: u16,

    fn nqn(self: *const ForeignLoopPort) []const u8 {
        return self.nqn_buf[0..self.nqn_len];
    }

    fn stand(rig: *Rig) !ForeignLoopPort {
        const fs = configfs.RealFs.face();
        var self: ForeignLoopPort = .{ .id = try smallPortId(fs, rig.pid) };
        self.nqn_len = (try std.fmt.bufPrint(&self.nqn_buf, "nqn.2026-10.example:loopfg-{d}", .{rig.pid})).len;
        errdefer self.deinit();
        var pb: [512]u8 = undefined;
        var tb: [128]u8 = undefined;
        try fs.mkdir(try std.fmt.bufPrint(&pb, "subsystems/{s}", .{self.nqn()}));
        try fs.mkdir(try std.fmt.bufPrint(&pb, "ports/{d}", .{self.id}));
        try fs.writeAttr(try std.fmt.bufPrint(&pb, "ports/{d}/addr_trtype", .{self.id}), "loop");
        try fs.symlink(try std.fmt.bufPrint(&tb, "subsystems/{s}", .{self.nqn()}), try std.fmt.bufPrint(&pb, "ports/{d}/subsystems/{s}", .{ self.id, self.nqn() }));
        return self;
    }

    /// The port's links as the walk read them (sorted).
    fn links(self: *const ForeignLoopPort, walk: *const configfs.Walk) ![]const []u8 {
        const p = walk.ports.find(self.id) orelse return error.ForeignPortGone;
        return p.links;
    }

    fn deinit(self: *const ForeignLoopPort) void {
        const fs = configfs.RealFs.face();
        var pb: [512]u8 = undefined;
        fs.unlink(std.fmt.bufPrint(&pb, "ports/{d}/subsystems/{s}", .{ self.id, self.nqn() }) catch unreachable) catch {};
        fs.rmdir(std.fmt.bufPrint(&pb, "subsystems/{s}", .{self.nqn()}) catch unreachable) catch {};
        // A share that joined the port still links it: its own teardown
        // removes the port last-out.
        fs.rmdir(std.fmt.bufPrint(&pb, "ports/{d}", .{self.id}) catch unreachable) catch {};
    }
};

test "nvmet fidelity: roundtrip-loop beside a foreign loop port — an operator's enabled loop port (no address, a subsystem of its own, an id below both ranges) stands before the share; the share takes a harness port of its own, never one that existed before it; the connect reaches it and the namespace carries the ledger's uuid; unshare leaves the foreign port and its one link as they were" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const fs = configfs.RealFs.face();
    const foreign = try ForeignLoopPort.stand(rig);
    defer foreign.deinit();
    var before = try configfs.snapshotPorts(fs, gpa);
    defer before.deinit(gpa);
    const nqn = try rig.share("lf", meta_len, .loop, 0);
    var rec = (try rig.ledgerRecord(nqn)).?;
    defer rec.deinit(gpa);
    const port_id = rec.listeners[0].port_id;
    try testing.expect(configfs.isHarnessPortId(port_id));
    try testing.expect(before.find(port_id) == null);
    {
        var walk = try configfs.walkLive(fs, gpa);
        defer walk.deinit(gpa);
        const fl = try foreign.links(&walk);
        try testing.expectEqual(@as(usize, 1), fl.len);
        try testing.expectEqualStrings(foreign.nqn(), fl[0]);
    }
    const c = try rig.connect(nqn, .loop, 0, null, &.{});
    const ns = (try initiator.controllerNamespace(gpa, initiator.SYSFS_ROOT, c.instance)).?;
    try testing.expectEqual(rec.ns_uuid, ns.uuid.?);
    try rig.disconnect(&c);
    try rig.unshare(nqn);
    try expectNoResidue(rig, nqn);
    try expectPortLastOut(rig, port_id);
    var walk = try configfs.walkLive(fs, gpa);
    defer walk.deinit(gpa);
    const fl = try foreign.links(&walk);
    try testing.expectEqual(@as(usize, 1), fl.len);
    try testing.expectEqualStrings(foreign.nqn(), fl[0]);
    var b: [64]u8 = undefined;
    var pb: [64]u8 = undefined;
    try testing.expectEqualStrings("", try fs.readAttr(try std.fmt.bufPrint(&pb, "ports/{d}/addr_traddr", .{foreign.id}), &b));
}

fn prMatrixLeg(transport: configfs.Trtype) !void {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const port = (try rig.servicePorts(transport))[0];
    const nqn = try rig.share("pr", meta_len, transport, port);
    const a = try rig.connect(nqn, transport, port, null, &.{});
    const b = try rig.connect(nqn, transport, port, ident_b, &.{});
    const out = try rig.sqzOk(&.{ "nvmeof", "resv-report", "--json", "--pr-matrix", "--peer", b.dev(), a.dev() });
    defer gpa.free(out);
    std.debug.print("\npr-matrix ({s}): {s}\n", .{ transport.name(), out });
    try testing.expectEqual(@as(?bool, true), json_scan.boolean(out, "all_ok"));
    // Zero residue after the matrix.
    const rr = try rig.resvReportJson(a.dev());
    defer gpa.free(rr);
    try testing.expectEqual(@as(?u64, 0), json_scan.number(rr, "regctl"));
    if (transport == .tcp) {
        // Registration persists across the holder's DISCONNECT: nvmet keys
        // registrations by host id, not by controller.
        const dev_a = switch (pr_linux.resolve(gpa, a.dev())) {
            .device => |d| d,
            .none => return error.NotAnNvmeNamespace,
        };
        var client = try pr.Client.init(gpa, dev_a.face(), dev_a.nsid, 0xD15C_0000_0000_0001);
        _ = try client.probeRescap();
        _ = try client.registerLadder();
        client.deinit();
        dev_a.deinit();
        try rig.disconnect(&a);
        const a2 = try rig.connect(nqn, transport, port, null, &.{});
        const rr2 = try rig.resvReportJson(a2.dev());
        defer gpa.free(rr2);
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr2, "regctl"));
        try testing.expect(std.mem.indexOf(u8, rr2, "\"rkey\":\"d15c000000000001\"") != null);
        // Drain it.
        const dev_a2 = switch (pr_linux.resolve(gpa, a2.dev())) {
            .device => |d| d,
            .none => return error.NotAnNvmeNamespace,
        };
        defer dev_a2.deinit();
        var c2 = try pr.Client.init(gpa, dev_a2.face(), dev_a2.nsid, 0xD15C_0000_0000_0001);
        defer c2.deinit();
        try c2.unregister(0xD15C_0000_0000_0001);
        try rig.disconnect(&a2);
    } else {
        try rig.disconnect(&a);
    }
    try rig.disconnect(&b);
    try rig.unshare(nqn);
    try expectNoResidue(rig, nqn);
}

test "nvmet fidelity: pr-matrix-loop — the real reservation legs (RESCAP, EDS-first, idempotent register, the spec-strict own-stale ladder, the two-identity WE fence as -EBADE, WERO rtype 3 with the fencing binding, the holder's preempt of a registrant's key (a no-op on nvmet 7.3 under WERO, spec under rtype 5), preempt-and-abort, zero residue, shared identity) on nvmet-loop" {
    try prMatrixLeg(.loop);
}

test "nvmet fidelity: pr-matrix-tcp — the same legs on nvmet-tcp, plus a registration surviving the holder's disconnect" {
    try prMatrixLeg(.tcp);
}

// ---- the slow drain (decision 0004 §8.2, PR-2): a preempt-all's drain on a
//      null_blk namespace whose every command completes `slow_completion_ns`
//      after its submission ----

/// The slow backend's completion delay. The drain lasts until the victim's
/// admitted write completes, so the legs' probes (a report, a read's six
/// attempts, a write, two barriers: each a round trip of tens of µs) run
/// inside it after the victim's kill-to-unregister instant (2–12 ms on the
/// venue) with room under load; F7a's 50 ms (decision 0004 §8.2) × 20.
const slow_completion_ns: u64 = 1000 * std.time.ns_per_ms;
const slow_size_mib: u64 = 64;
/// The legs' verdict bound for one observable (the write reaching the
/// backend, the victim's unregistration in a report, the drain's end): a
/// miss fails the leg; the backend answers within `slow_completion_ns`.
const drain_wait_ns: u64 = 30 * std.time.ns_per_s;
/// A round whose probes all ran after the drain ended proves nothing and
/// runs again, at most this many times.
const drain_rounds_max: u32 = 3;
/// Opt-in for the keep-alive-expiry variant of the P17 leg (decision 0004
/// R12): it can oops the TARGET host — run it on a disposable venue only.
const fatal_teardown_knob = "SQUEEZEFS_TEST_NVMET_FATAL_TEARDOWN";

/// null_blk's configfs, loading the stock module with no default device
/// when it is absent (as the smoke's dm rows load theirs).
fn nullBlkReady(rig: *Rig) bool {
    if (storage.NullBlk.available()) return true;
    const r = std.process.run(rig.gpa, rig.io, .{ .argv = &.{ "modprobe", "null_blk", "nr_devices=0" }, .environ_map = &rig.env }) catch return false;
    rig.freeRun(r);
    return storage.NullBlk.available();
}

/// A null_blk-backed share connected under both identities, the PR pair
/// over it, and a second device on B's association: B's own device carries
/// the preempt-all for its whole drain (one command per Device), so B's
/// barrier rides the second. The victim's admitted write rides a pool of its
/// own: a pool worker waits in its ring for a completion before it takes
/// the next request, so a probe behind that write would wait for it.
const SlowPair = struct {
    nb: storage.NullBlk,
    w_pool: *uring_fs.Pool,
    nqn: []const u8,
    a: Connected,
    b: Connected,
    a_path: []u8,
    b_path: []u8,
    pair: pr_legs.Pair,
    dev_b2: *pr_linux.Device,
    b2: *pr.Client,
    a_deleted: bool = false,

    fn open(rig: *Rig, transport: configfs.Trtype, tag: []const u8) !SlowPair {
        if (!nullBlkReady(rig)) return testkit.skip(@src(), .no_kernel_feature, "null_blk (its configfs) — the slow drain's backend");
        const gpa = rig.gpa;
        var nb_name: [32]u8 = undefined;
        const nb = try storage.NullBlk.create(try std.fmt.bufPrint(&nb_name, "sqzdrain{s}{d}", .{ tag, rig.pid }), slow_size_mib, slow_completion_ns);
        errdefer nb.destroy();
        var db: [48]u8 = undefined;
        const port = (try rig.servicePorts(transport))[0];
        const nqn = try rig.shareWith("drain", nb.devPath(&db), null, transport, port);
        errdefer rig.unshare(nqn) catch {};
        const a = try rig.connect(nqn, transport, port, null, &.{});
        const b = try rig.connect(nqn, transport, port, ident_b, &.{});
        const a_path = try gpa.dupe(u8, a.dev());
        errdefer gpa.free(a_path);
        const b_path = try gpa.dupe(u8, b.dev());
        errdefer gpa.free(b_path);
        var pair = try pr_legs.Pair.open(gpa, &rig.env, rig.pool, a_path, b_path);
        errdefer pair.close();
        const dev_b2 = switch (pr_linux.resolve(gpa, b_path)) {
            .device => |d| d,
            .none => return error.NotAnNvmeNamespace,
        };
        errdefer dev_b2.deinit();
        const extra = try openExtra(gpa, dev_b2.face(), dev_b2.nsid);
        for ([_]*pr.Client{ pair.a, pair.b, pair.a_twin, extra.b2 }) |c| _ = c.probeRescap() catch {};
        return .{ .nb = nb, .w_pool = extra.w_pool, .nqn = nqn, .a = a, .b = b, .a_path = a_path, .b_path = b_path, .pair = pair, .dev_b2 = dev_b2, .b2 = extra.b2 };
    }

    fn openExtra(gpa: Allocator, ns: nvme.Namespace, nsid: u32) !struct { b2: *pr.Client, w_pool: *uring_fs.Pool } {
        const b2 = try gpa.create(pr.Client);
        errdefer gpa.destroy(b2);
        b2.* = try pr.Client.init(gpa, ns, nsid, pr_legs.key_b1);
        errdefer b2.deinit();
        const w_pool = try uring_fs.Pool.init(gpa, uring_fs.Config.fixed(1, uring_fs.nofileSoftAsFound()));
        return .{ .b2 = b2, .w_pool = w_pool };
    }

    fn close(self: *SlowPair, rig: *Rig) void {
        self.w_pool.deinit();
        if (!self.a_deleted) self.pair.reset();
        self.b2.deinit();
        rig.gpa.destroy(self.b2);
        self.dev_b2.deinit();
        self.pair.close();
        if (!self.a_deleted) rig.disconnect(&self.a) catch {};
        rig.disconnect(&self.b) catch {};
        rig.unshare(self.nqn) catch {};
        self.nb.destroy();
        rig.gpa.free(self.a_path);
        rig.gpa.free(self.b_path);
    }

    /// Victim A holds WEAR, B registered; A's write submitted and held by
    /// the backend (admitted at the target: its access check passed and its
    /// per-controller ref is taken, so the drain waits for it).
    fn arm(self: *SlowPair) !uring_fs.WriteCompletion {
        const p = &self.pair;
        p.reset();
        pr_legs.wear(p);
        self.b2.rtype = nvme.RTYPE_WEAR;
        _ = try p.a.registerLadder();
        try p.a.acquire();
        _ = try p.b.registerLadder();
        var w = try self.w_pool.submitWriteAtBatch(p.a_block, &.{.{ .offset = 0, .data = p.buf.bytes }});
        errdefer _ = w.wait() catch {};
        const deadline = clock.monotonicNs() + drain_wait_ns;
        while ((self.nb.inflightWrites() orelse 0) == 0) {
            if (clock.monotonicNs() >= deadline) return error.WriteNeverReachedTheBackend;
            sleepMs(1);
        }
        return w;
    }

    /// The drain began: the report (P14: it takes no pr_sem) no longer
    /// lists the victim. Rides A's device, so call it before anything
    /// parks on that device.
    fn awaitVictimUnregistered(self: *SlowPair) !void {
        const deadline = clock.monotonicNs() + drain_wait_ns;
        while (true) {
            var rep = try self.pair.a_twin.report();
            const gone = !rep.registered(pr_legs.key_a1);
            rep.deinit(self.pair.gpa);
            if (gone) return;
            if (clock.monotonicNs() >= deadline) return error.VictimNeverUnregistered;
            sleepMs(1);
        }
    }
};

test "PR-2 S1: controller manifest removal uses the instance helper and leaves other controllers owned" {
    var rig: Rig = undefined;
    rig.gpa = testing.allocator;
    rig.connects = .empty;
    defer rig.connects.deinit(rig.gpa);
    const a: Connected = .{ .instance = 7 };
    const b: Connected = .{ .instance = 8 };
    try rig.connects.append(rig.gpa, a);
    try rig.connects.append(rig.gpa, b);
    rig.forget(&a);
    try testing.expectEqual(@as(usize, 1), rig.connects.items.len);
    try testing.expectEqual(b.instance, rig.connects.items[0].instance);
    rig.forget(&a);
    try testing.expectEqual(@as(usize, 1), rig.connects.items.len);
}

test "PR-2 C6: unshare bookkeeping OOM keeps the NQN owned until an allocation-safe transfer" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    const gpa = failing.allocator();
    var rig: Rig = undefined;
    rig.gpa = gpa;
    rig.shares = .empty;
    rig.unshared = .empty;
    defer rig.shares.deinit(gpa);
    defer rig.unshared.deinit(gpa);
    const nqn = try gpa.dupe(u8, "nqn.test:owned");
    defer gpa.free(nqn);
    try rig.shares.append(gpa, nqn);
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, rig.rememberUnshared(nqn));
    try testing.expectEqual(@as(usize, 1), rig.shares.items.len);
    try testing.expectEqual(@as(usize, 0), rig.unshared.items.len);
    failing.fail_index = std.math.maxInt(usize);
    try rig.rememberUnshared(nqn);
    try testing.expectEqual(@as(usize, 0), rig.shares.items.len);
    try testing.expectEqualStrings(nqn, rig.unshared.items[0]);
}

test "PR-2 C6: a failed write-pool allocation releases the initialized barrier Client arena" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    var marker: u8 = 0;
    const Unused = struct {
        fn issue(_: *anyopaque, _: nvme.Queue, _: *const nvme.UringCmd) @import("../../core/errors.zig").Error!nvme.Completion {
            return .{ .status = nvme.STATUS_SUCCESS };
        }
    };
    try testing.expectError(error.OutOfMemory, SlowPair.openExtra(failing.allocator(), .{ .ctx = &marker, .issue = Unused.issue }, 1));
    try testing.expectEqual(failing.allocated_bytes, failing.freed_bytes);
}

const PreemptAllRun = struct {
    c: *pr.Client,
    err: ?anyerror = null,
    done: std.atomic.Value(bool) = .init(false),
    end_ns: u64 = 0,

    fn run(self: *PreemptAllRun) void {
        self.c.preemptAllAndAbort() catch |e| {
            self.err = e;
        };
        self.end_ns = clock.monotonicNs();
        self.done.store(true, .release);
    }
};

const BarrierRun = struct {
    c: *pr.Client,
    dev: *pr_linux.Device,
    nb: *const storage.NullBlk,
    preempt: *const PreemptAllRun,
    answer: pr.Barrier = .unknown,
    issued: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    overlapped: bool = false,
    write_complete_at_return: bool = false,

    fn submitted(ctx: *anyopaque) void {
        const self: *BarrierRun = @ptrCast(@alignCast(ctx));
        // This hook follows native SQ consumption, not thread creation.
        self.overlapped = self.dev.ring.sqReady() == 0 and self.dev.ring.cqReady() == 0 and
            !self.preempt.done.load(.acquire) and (self.nb.inflightWrites() orelse 0) != 0;
        self.issued.store(true, .release);
    }

    fn run(self: *BarrierRun) void {
        self.answer = self.c.drainBarrier();
        self.write_complete_at_return = if (self.nb.inflightWrites()) |n| n == 0 else false;
        self.done.store(true, .release);
    }
};

/// One slow drain: what the victim saw and what the barriers answered.
const DrainRound = struct {
    eio_reads: u32 = 0,
    /// EIO reads after both native submissions, while both are unreaped.
    /// TCP may park these probes behind its PR command instead of refusing.
    eio_with_barriers_pending: u32 = 0,
    registered_barrier_overlap: bool = false,
    victim_barrier_overlap: bool = false,
    barriers_after_write: bool = false,
    /// EIO reads submitted after the preempt-all or a barrier returned: a
    /// barrier that did not wait for the drain, or refs not resurrected.
    late_eio: u32 = 0,
    write_refused: ?bool = null,
    other: ?anyerror = null,
    preempt: ?anyerror = null,
    registered_barrier: pr.Barrier = .unknown,
    victim_barrier: pr.Barrier = .unknown,
    admitted_write: ?anyerror = null,
    read_after: ?anyerror = null,
    write_after_refused: bool = false,
    /// Diagnostics: from the preempt-all's issue to the report without the
    /// victim (its unregister, after the kill's confirm), and to its return.
    unregistered_ms: u64 = 0,
    preempt_ms: u64 = 0,
    ok_reads: u32 = 0,
    slowest_read_ms: u64 = 0,

    fn proves(self: *const DrainRound) bool {
        return self.eio_reads != 0 and self.registered_barrier_overlap and self.victim_barrier_overlap;
    }
};

test "PR-2 C5: false done flags and an EIO read before barrier issue prove no barrier overlap" {
    const unissued: DrainRound = .{ .eio_reads = 1, .eio_with_barriers_pending = 1 };
    try testing.expect(!unissued.proves());
    var issued = unissued;
    issued.registered_barrier_overlap = true;
    try testing.expect(!issued.proves());
    issued.victim_barrier_overlap = true;
    issued.eio_with_barriers_pending = 0;
    try testing.expect(issued.proves());
}

/// A probe read of the victim's: EIO counted (and judged against what had
/// returned before it was submitted), success released.
fn probeRead(p: *pr_legs.Pair, out: *DrainRound, returned: bool, pending: bool) bool {
    const t = clock.monotonicNs();
    defer out.slowest_read_ms = @max(out.slowest_read_ms, (clock.monotonicNs() - t) / std.time.ns_per_ms);
    if (p.pool.readAt(p.a_block, 0, pr_legs.PROBE_WRITE_LEN)) |res| {
        var rr = res;
        rr.deinit();
        out.ok_reads += 1;
        return false;
    } else |e| switch (e) {
        error.InputOutput => {
            out.eio_reads += 1;
            if (pending) out.eio_with_barriers_pending += 1;
            if (returned) out.late_eio += 1;
            return true;
        },
        else => {
            out.other = e;
            return false;
        },
    }
}

fn slowDrainRound(sp: *SlowPair, out: *DrainRound) !void {
    const p = &sp.pair;
    var w = try sp.arm();
    defer w.deinit();
    var s: PreemptAllRun = .{ .c = p.b };
    const t0 = clock.monotonicNs();
    var ts: ?std.Thread = try std.Thread.spawn(.{}, PreemptAllRun.run, .{&s});
    var t_reg: BarrierRun = .{ .c = sp.b2, .dev = sp.dev_b2, .nb = &sp.nb, .preempt = &s };
    var t_victim: BarrierRun = .{ .c = p.a, .dev = p.dev_a, .nb = &sp.nb, .preempt = &s };
    var tr: ?std.Thread = null;
    var tv: ?std.Thread = null;
    defer {
        for ([_]?std.Thread{ ts, tr, tv }) |t| if (t) |th| th.join();
        sp.dev_b2.test_after_submit = null;
        p.dev_a.test_after_submit = null;
    }
    // The victim's registration goes after its refs' kill is confirmed
    // (P9), so from here its refs are dead until the drain ends; the report
    // takes no pr_sem (P14). A probe read before this point could be
    // admitted and wait out the backend's delay itself. The report rides
    // A's device: before A's barrier parks there.
    try sp.awaitVictimUnregistered();
    out.unregistered_ms = (clock.monotonicNs() - t0) / std.time.ns_per_ms;
    sp.dev_b2.test_after_submit = .{ .ctx = &t_reg, .fire = BarrierRun.submitted };
    p.dev_a.test_after_submit = .{ .ctx = &t_victim, .fire = BarrierRun.submitted };
    tr = try std.Thread.spawn(.{}, BarrierRun.run, .{&t_reg});
    const deadline = t0 + drain_wait_ns;
    // The victim's barrier follows its first EIO read: on nvmet-tcp a PR
    // command waiting on pr_sem holds its whole I/O queue (it executes in
    // the queue's io_work), so a probe read behind it on that queue parks
    // until the drain ends instead of answering EIO.
    while (!(s.done.load(.acquire) and t_reg.done.load(.acquire) and (tv == null or t_victim.done.load(.acquire))) and clock.monotonicNs() < deadline) {
        const returned = s.done.load(.acquire) or t_reg.done.load(.acquire) or t_victim.done.load(.acquire);
        const pending = t_reg.issued.load(.acquire) and t_victim.issued.load(.acquire) and
            !t_reg.done.load(.acquire) and !t_victim.done.load(.acquire);
        if (probeRead(p, out, returned, pending) and out.write_refused == null) {
            out.write_refused = if (p.pool.writeAt(p.a_block, pr_legs.PROBE_WRITE_LEN, p.buf.bytes)) false else |we| we == error.ReservationConflict;
        }
        if (tv == null and out.eio_reads != 0) tv = try std.Thread.spawn(.{}, BarrierRun.run, .{&t_victim});
    }
    if (tv == null) tv = try std.Thread.spawn(.{}, BarrierRun.run, .{&t_victim});
    ts.?.join();
    out.preempt_ms = (s.end_ns - t0) / std.time.ns_per_ms;
    tr.?.join();
    tv.?.join();
    ts = null;
    tr = null;
    tv = null;
    out.preempt = s.err;
    out.registered_barrier = t_reg.answer;
    out.victim_barrier = t_victim.answer;
    out.registered_barrier_overlap = t_reg.overlapped;
    out.victim_barrier_overlap = t_victim.overlapped;
    out.barriers_after_write = t_reg.write_complete_at_return and t_victim.write_complete_at_return;
    out.admitted_write = if (w.wait()) null else |e| e;
    if (p.pool.readAt(p.a_block, 0, pr_legs.PROBE_WRITE_LEN)) |res| {
        var rr = res;
        rr.deinit();
    } else |e| {
        out.read_after = e;
    }
    out.write_after_refused = if (p.pool.writeAt(p.a_block, pr_legs.PROBE_WRITE_LEN, p.buf.bytes)) false else |e| e == error.ReservationConflict;
}

fn slowDrainLeg(transport: configfs.Trtype) !void {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    var sp = try SlowPair.open(rig, transport, if (transport == .tcp) "t" else "l");
    defer sp.close(rig);
    var round: DrainRound = .{};
    var rounds: u32 = 0;
    while (rounds < drain_rounds_max) {
        round = .{};
        rounds += 1;
        try slowDrainRound(&sp, &round);
        std.debug.print("\nround {d}: EIO reads {d} ({d} pending, {d} late), ok reads {d}, slowest {d} ms, gone {d} ms, returned {d} ms\n", .{ rounds, round.eio_reads, round.eio_with_barriers_pending, round.late_eio, round.ok_reads, round.slowest_read_ms, round.unregistered_ms, round.preempt_ms });
        std.debug.print("native barrier overlap: B {}, A {}, both returned after the retained write {}\n", .{ round.registered_barrier_overlap, round.victim_barrier_overlap, round.barriers_after_write });
        if (round.proves()) break;
    }
    std.debug.print("\nslow drain ({s}, {d} round(s)): victim reads EIO {d} ({d} while the barriers were outstanding, {d} after a return), victim write refused {?}, other {?s}; preempt-all {?s}; B's barrier {s}, A's barrier {s}; the admitted write {?s}; after the drain: read {?s}, write refused {}; from the preempt-all's issue: the victim gone from the report {d} ms, the preempt-all returned {d} ms\n", .{ transport.name(), rounds, round.eio_reads, round.eio_with_barriers_pending, round.late_eio, round.write_refused, if (round.other) |e| @errorName(e) else null, if (round.preempt) |e| @errorName(e) else null, @tagName(round.registered_barrier), @tagName(round.victim_barrier), if (round.admitted_write) |e| @errorName(e) else null, if (round.read_after) |e| @errorName(e) else null, round.write_after_refused, round.unregistered_ms, round.preempt_ms });
    try testing.expect(round.proves());
    try testing.expect(round.barriers_after_write);
    try testing.expectEqual(@as(?anyerror, null), round.preempt);
    try testing.expectEqual(@as(u32, 0), round.late_eio);
    try testing.expectEqual(@as(?bool, true), round.write_refused);
    try testing.expectEqual(@as(?anyerror, null), round.other);
    try testing.expectEqual(pr.Barrier.registered, round.registered_barrier);
    try testing.expectEqual(pr.Barrier.unregistered, round.victim_barrier);
    try testing.expectEqual(@as(?anyerror, null), round.admitted_write);
    try testing.expectEqual(@as(?anyerror, null), round.read_after);
    try testing.expect(round.write_after_refused);
}

test "nvmet fidelity: slow-drain-loop — on a null_blk namespace completing every command 1 s late, a preempt-all's victim with a write admitted: its reads end EIO for the whole drain (P9b), its write ends -EBADE (P9a), the admitted write lands (the drain waits for it, P9); the registered host's drain barrier and the victim's, issued inside the drain, answer registered and unregistered only once it ended — no read submitted after a return sees the drain (P15)" {
    try slowDrainLeg(.loop);
}

test "nvmet fidelity: slow-drain-tcp — the same on nvmet-tcp" {
    try slowDrainLeg(.tcp);
}

/// The kernel log's records from `start` on (root reads `/dev/kmsg`); a
/// splat naming nvmet or a per-cpu ref fails the P17 legs.
const KmsgWatch = struct {
    fd: ?linux.fd_t,

    const markers = [_][]const u8{ "BUG:", "Oops", "WARNING:", "KASAN", "KFENCE", "general protection fault", "list_del corruption", "refcount_t:" };

    fn start() !KmsgWatch {
        return startAt("/dev/kmsg");
    }

    fn startAt(path: [:0]const u8) !KmsgWatch {
        const rc = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return error.KernelLogUnavailable;
        const fd: linux.fd_t = @intCast(rc);
        errdefer _ = linux.close(fd);
        if (linux.errno(linux.lseek(fd, 0, linux.SEEK.END)) != .SUCCESS) return error.KernelLogSeekFailed;
        return .{ .fd = fd };
    }

    fn deinit(self: *KmsgWatch) void {
        if (self.fd) |fd| _ = linux.close(fd);
        self.fd = null;
    }

    /// Every record since `start` when one carries a splat marker and one
    /// names nvmet or a per-cpu ref; empty otherwise.
    fn splat(self: *KmsgWatch, gpa: Allocator) ![]u8 {
        const fd = self.fd orelse return error.KernelLogUnavailable;
        defer self.deinit();
        var all: Io.Writer.Allocating = .init(gpa);
        defer all.deinit();
        var rec: [8192]u8 = undefined;
        while (true) {
            const n = linux.read(fd, &rec, rec.len);
            switch (linux.errno(n)) {
                .SUCCESS => {
                    if (n == 0) return error.KernelLogReadFailed;
                    try all.writer.writeAll(rec[0..n]);
                },
                .AGAIN => break,
                .INTR => continue,
                .PIPE => return error.KernelLogOverrun,
                else => return error.KernelLogReadFailed,
            }
        }
        const text = all.written();
        var marked = false;
        for (markers) |m| if (std.mem.indexOf(u8, text, m) != null) {
            marked = true;
        };
        if (!marked or (std.mem.indexOf(u8, text, "nvmet") == null and std.mem.indexOf(u8, text, "percpu_ref") == null)) return gpa.alloc(u8, 0);
        return gpa.dupe(u8, text);
    }
};

test "PR-2 C7: unavailable kernel-log observation is not a clean no-splat result" {
    var watch: KmsgWatch = .{ .fd = null };
    if (watch.splat(testing.allocator)) |text| {
        defer testing.allocator.free(text);
        return error.TestExpectedError;
    } else |e| try testing.expectEqual(@as(anyerror, error.KernelLogUnavailable), e);
}

test "PR-2 C7: a real kernel-log read error is not the EAGAIN end of the current stream" {
    var watch: KmsgWatch = .{ .fd = -1 };
    if (watch.splat(testing.allocator)) |text| {
        defer testing.allocator.free(text);
        return error.TestExpectedError;
    } else |e| try testing.expectEqual(@as(anyerror, error.KernelLogReadFailed), e);
}

test "PR-2 C7: kernel-log open failure is explicit and EAGAIN is a successfully observed empty stream" {
    try testing.expectError(error.KernelLogUnavailable, KmsgWatch.startAt("/proc/self/sqz-no-kmsg"));
    var fds: [2]linux.fd_t = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })));
    defer _ = linux.close(fds[1]);
    var watch: KmsgWatch = .{ .fd = fds[0] };
    defer watch.deinit();
    const text = try watch.splat(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 0), text.len);
    try testing.expect(watch.fd == null);
}

const TeardownVariant = enum {
    /// The victim host deletes its controller mid-drain (`nvme disconnect`).
    disconnect,
    /// The target tears the victim's controller down mid-drain through
    /// `nvmet_ctrl_fatal_error` — what its keep-alive timer calls on
    /// expiry (`core.c:404-422`) — via nvmet's debugfs `state` file.
    keepalive_fatal,
};

/// P17 (decision 0004 §2.2, R12, §8.2): the victim's controller torn down
/// while a preempt-all drains its admitted write.
fn teardownLeg(transport: configfs.Trtype, variant: TeardownVariant) !void {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    var sp = try SlowPair.open(rig, transport, if (transport == .tcp) "t" else "l");
    defer sp.close(rig);
    const p = &sp.pair;
    var kmsg = try KmsgWatch.start();
    defer kmsg.deinit();
    var w = try sp.arm();
    defer w.deinit();
    var s: PreemptAllRun = .{ .c = p.b };
    var ts: ?std.Thread = try std.Thread.spawn(.{}, PreemptAllRun.run, .{&s});
    defer if (ts) |t| t.join();
    try sp.awaitVictimUnregistered();
    const t0 = clock.monotonicNs();
    switch (variant) {
        .disconnect => {
            try initiator.deleteController(sp.a.instance);
            _ = initiator.awaitControllerGone(sp.a.instance);
            sp.a_deleted = true;
            rig.forget(&sp.a);
        },
        .keepalive_fatal => {
            var cb: [16]u8 = undefined;
            const cntlid = std.mem.trim(u8, initiator.readSysfs(&cb, "/sys/class/nvme/nvme{d}/cntlid", .{sp.a.instance}) orelse return error.NoCntlid, " \t\r\n");
            var pb: [512]u8 = undefined;
            const path = try std.fmt.bufPrintSentinel(&pb, "/sys/kernel/debug/nvmet/{s}/ctrl{s}/state", .{ sp.nqn, cntlid }, 0);
            const rc = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
            if (linux.errno(rc) != .SUCCESS) return error.NoNvmetDebugfsState;
            defer _ = linux.close(@intCast(rc));
            if (linux.errno(linux.write(@intCast(rc), "fatal", 5)) != .SUCCESS) return error.FatalWriteRefused;
        },
    }
    ts.?.join();
    ts = null;
    const drained_ms = (s.end_ns -| t0) / std.time.ns_per_ms;
    const admitted = w.wait();
    const victim_barrier = p.a.drainBarrier();
    var rep = try sp.b2.report();
    defer rep.deinit(gpa);
    const text = try kmsg.splat(gpa);
    defer gpa.free(text);
    std.debug.print("\nteardown during the drain ({s}, {s}): preempt-all {?s} {d} ms after the teardown began; the admitted write {s}; the victim's barrier {s}; report rtype {d}, regctl {d}, B registered {}, A registered {}; kernel splat naming nvmet: {s}\n{s}\n", .{ transport.name(), @tagName(variant), if (s.err) |e| @errorName(e) else null, drained_ms, if (admitted) |_| "landed" else |e| @errorName(e), @tagName(victim_barrier), rep.rtype, rep.regctl, rep.registered(pr_legs.key_b1), rep.registered(pr_legs.key_a1), if (text.len == 0) "none" else "YES", text });
    try testing.expectEqual(@as(usize, 0), text.len);
    try testing.expectEqual(@as(?anyerror, null), s.err);
    try testing.expect(rep.rtype == nvme.RTYPE_WEAR and rep.registered(pr_legs.key_b1) and !rep.registered(pr_legs.key_a1));
    if (variant == .disconnect) {
        try admitted;
        try testing.expectEqual(pr.Barrier.unknown, victim_barrier);
    }
}

test "nvmet fidelity: teardown-during-drain-loop — P17: the victim host deletes its controller while a preempt-all drains its admitted write; the graceful host delete waits for its I/O (not a resurrection-before-free proof): the preempt-all succeeds, the write lands, the victim's barrier on its deleted controller answers unknown, and the kernel log carries no nvmet splat" {
    try teardownLeg(.loop, .disconnect);
}

test "nvmet fidelity: teardown-during-drain-tcp — P17's disconnect on nvmet-tcp" {
    try teardownLeg(.tcp, .disconnect);
}

test "nvmet fidelity: keepalive-teardown-during-drain-tcp — P17's keep-alive-expiry variant (opt-in, SQUEEZEFS_TEST_NVMET_FATAL_TEARDOWN=1, a DISPOSABLE venue only): the target tears the victim's tcp controller down mid-drain, so its queue release and the abort work race for the per-namespace ref (decision 0004 R12)" {
    var env = try std.testing.environ.createMap(testing.allocator);
    defer env.deinit();
    if (knobs.present(env.get(fatal_teardown_knob)) == null) return testkit.skip(@src(), .no_seam, fatal_teardown_knob ++ " unset: the keep-alive-expiry teardown races nvmet's abort work for a freed per-controller ref (decision 0004 R12) and can oops the target host — a disposable venue only");
    try teardownLeg(.tcp, .keepalive_fatal);
}

/// A set whose data volume is the DAEMON's connect: meta + data shares,
/// both connected by the operator for `format` (the data node's only use
/// before the record), the data volume's `fabric_endpoint` record set,
/// the operator's data association released — the daemon connects its
/// own at mount.
const DaemonSet = struct {
    meta_nqn: []const u8,
    data_nqn: []const u8,
    cm: Connected,
    meta_uri_buf: [64]u8 = undefined,
    meta_uri_len: usize = 0,
    /// The data device path `format` wrote into the set config.
    data_dev: [40]u8 = undefined,
    data_dev_len: usize = 0,

    fn metaUri(self: *const DaemonSet) []const u8 {
        return self.meta_uri_buf[0..self.meta_uri_len];
    }

    fn dataDev(self: *const DaemonSet) []const u8 {
        return self.data_dev[0..self.data_dev_len];
    }
};

fn daemonSet(rig: *Rig, prefix: []const u8, transport: configfs.Trtype, ports: [2]u16, format_extra: []const []const u8) !DaemonSet {
    return daemonSetFormat(rig, prefix, transport, ports, &.{"--single-writer"}, format_extra);
}

/// The same set, formatted SYMMETRIC (the default format): every later
/// mount of it joins the manager.
fn symmetricSet(rig: *Rig, prefix: []const u8, transport: configfs.Trtype, ports: [2]u16) !DaemonSet {
    return daemonSetFormat(rig, prefix, transport, ports, &.{}, &.{});
}

fn daemonSetFormat(rig: *Rig, prefix: []const u8, transport: configfs.Trtype, ports: [2]u16, mode: []const []const u8, format_extra: []const []const u8) !DaemonSet {
    return daemonSetSized(rig, prefix, transport, ports, mode, format_extra, data_len);
}

fn daemonSetSized(rig: *Rig, prefix: []const u8, transport: configfs.Trtype, ports: [2]u16, mode: []const []const u8, format_extra: []const []const u8, data_size: u64) !DaemonSet {
    return daemonSetKeepingData(rig, prefix, transport, ports, mode, format_extra, data_size, meta_len, false);
}

fn daemonSetFormatMeta(rig: *Rig, prefix: []const u8, transport: configfs.Trtype, ports: [2]u16, format_extra: []const []const u8, meta_size: u64) !DaemonSet {
    return daemonSetKeepingData(rig, prefix, transport, ports, &.{}, format_extra, data_len, meta_size, false);
}

/// `keep_data` leaves the formatting connect up, so the device path stored
/// in the set config still names that namespace (fsck opens it by path).
fn daemonSetKeepingData(rig: *Rig, prefix: []const u8, transport: configfs.Trtype, ports: [2]u16, mode: []const []const u8, format_extra: []const []const u8, data_size: u64, meta_size: u64, keep_data: bool) !DaemonSet {
    var mb: [64]u8 = undefined;
    var db: [64]u8 = undefined;
    const meta_nqn = try rig.share(try std.fmt.bufPrint(&mb, "{s}meta", .{prefix}), meta_size, transport, ports[0]);
    const data_nqn = try rig.share(try std.fmt.bufPrint(&db, "{s}data", .{prefix}), data_size, transport, ports[1]);
    const cm = try rig.connect(meta_nqn, transport, ports[0], null, &.{});
    const cd = try rig.connect(data_nqn, transport, ports[1], null, &.{});
    var out: DaemonSet = .{ .meta_nqn = meta_nqn, .data_nqn = data_nqn, .cm = cm };
    out.meta_uri_len = (try std.fmt.bufPrint(&out.meta_uri_buf, "sqmeta://{s}", .{cm.dev()})).len;
    var du: [64]u8 = undefined;
    const data_uri = try std.fmt.bufPrint(&du, "sqdata://{s}", .{cd.dev()});
    var argv: [12][]const u8 = undefined;
    var n: usize = 0;
    argv[n] = "format";
    n += 1;
    for (mode) |e| {
        argv[n] = e;
        n += 1;
    }
    for (format_extra) |e| {
        argv[n] = e;
        n += 1;
    }
    argv[n] = out.metaUri();
    argv[n + 1] = data_uri;
    n += 2;
    const fmt_out = try rig.sqzOk(argv[0..n]);
    defer rig.gpa.free(fmt_out);
    try testing.expect(std.mem.indexOf(u8, fmt_out, "data volumes 1") != null);
    const dev = cd.dev();
    @memcpy(out.data_dev[0..dev.len], dev);
    out.data_dev_len = dev.len;
    try rig.setDataEndpoint(out.metaUri(), transport, ports[1], data_nqn);
    if (!keep_data) try rig.disconnect(&cd);
    return out;
}

/// fsck opens the data path recorded at format. The kernel reuses nvme
/// instance numbers after a disconnect, so bind the live namespace over
/// that path when they differ. Returns whether a bind is mounted.
fn bindDataForFsck(rig: *Rig, set: *const DaemonSet, transport: configfs.Trtype) !bool {
    // On tcp an identity's association to a target is one (EALREADY for a
    // second): the set's own, REUSED by the daemon, is still the stored
    // device after the daemon's death — nothing to connect or bind. Loop
    // gives every connect a controller of its own, hence the bind below.
    if (transport == .tcp and (try rig.controllersOf(set.data_nqn, ident_a)) > 0) return false;
    const live = try rig.connect(set.data_nqn, transport, 0, null, &.{});
    if (std.mem.eql(u8, live.dev(), set.dataDev())) return false;
    var live_buf: [64]u8 = undefined;
    const live_z = try std.fmt.bufPrintSentinel(&live_buf, "{s}", .{live.dev()}, 0);
    var stored_buf: [64]u8 = undefined;
    const stored_z = try std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, stored_z.ptr, 0, .{ .TYPE = true }, &st)) != .SUCCESS) try touchPath(stored_z);
    if (linux.errno(linux.mount(live_z.ptr, stored_z.ptr, null, linux.MS.BIND, 0)) != .SUCCESS) return error.BindFailed;
    return true;
}

/// THE row (charter §8): meta + data shares → connect both → format on
/// the connected namespaces → the data volume's endpoint record → mount
/// (the daemon connects the data volume itself) → PR armed → a second
/// identity refused → kill -9 → remount under the same host key, the
/// host's registration adopted (the data association REUSED) → umount →
/// the inherited hold stays (regctl 1), the association released.
fn mountLeg(transport: configfs.Trtype) !void {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const ports = try rig.servicePorts(transport);
    const set = try daemonSet(rig, "", transport, ports, &.{});
    const meta_nqn = set.meta_nqn;
    const data_nqn = set.data_nqn;
    const cm = set.cm;
    const meta_uri = set.metaUri();
    // Mount A under the rig's identity: the data volume is its own connect.
    const a = try rig.spawnMount("a", meta_uri, null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    const st = try rig.stats(a);
    defer gpa.free(st);
    try testing.expectEqualStrings("flock+pr", json_scan.string(st, "writer_guard_mode").?);
    try testing.expect(json_scan.number(st, "pr_rescap").? != 0);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st, "pr_rtype"));
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st, "pr_registrants_per_namespace"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st, "pr_own_stale_recoveries"));
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st, "fabric_daemon_connects"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st, "fabric_daemon_reuses"));
    try testing.expect(std.mem.indexOf(u8, st, data_nqn) != null);
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_a));
    const pr_key = json_scan.string(st, "pr_key").?;
    // The device agrees: the holder IS the mount's key (through the ng twin
    // of the META connection, under the SAME association).
    const rr = try rig.resvReportJson(cm.dev());
    defer gpa.free(rr);
    try testing.expectEqualStrings(pr_key, json_scan.string(rr, "holder_key").?);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
    // 8 MiB written and synced by the file (`sync -d`: the kill below needs
    // a durability point, and syncfs reaches no daemon on a stock 7.3 —
    // decision 0003 §DB.3); its checksum.
    const sum = try rig.onMount(a, "head -c 8388608 /dev/urandom > payload && sync -d payload && cksum payload | cut -d' ' -f1");
    defer gpa.free(sum);
    // A second mount under a SECOND identity pair (its own connect of the
    // meta share): refused — the claim is fresh (the ladder's first rung).
    const cm_b = try rig.connect(meta_nqn, transport, ports[0], ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    const b = try rig.spawnMount("b", meta_uri_b, ident_b, &.{});
    {
        const dm = &rig.daemons.items[b];
        const deadline = clock.monotonicNs() + ready_wait_ns;
        while (alive(dm.pid) and clock.monotonicNs() < deadline) sleepMs(20);
        try testing.expect(!alive(dm.pid));
        const term = try dm.child.wait(rig.io);
        dm.reaped = true;
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
        const text = try rig.readLog(b);
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "single-writer guard") != null);
    }
    try rig.disconnect(&cm_b);
    // kill -9 → remount under the same identity: the SAME host key (one per
    // host identity and set, decision 0003 §DF) — the host is still
    // registered, so the remount adopts it (an idempotent register, no
    // own-stale recovery) and takes the reservation over. The data
    // association the killed daemon left (its pair, its subsystem) is
    // REUSED, never a second connect.
    try rig.kill9(a);
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_a));
    const a2 = try rig.spawnMount("a2", meta_uri, null, &.{});
    try rig.awaitLog(a2, "ready: ", ready_wait_ns);
    const st2 = try rig.stats(a2);
    defer gpa.free(st2);
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st2, "pr_own_stale_recoveries"));
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st2, "pr_host_adoptions"));
    try testing.expectEqualStrings(pr_key, json_scan.string(st2, "pr_key").?);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st2, "pr_registrants_per_namespace"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st2, "writer_guard_fenced"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st2, "fabric_daemon_connects"));
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st2, "fabric_daemon_reuses"));
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_a));
    const sum2 = try rig.onMount(a2, "cksum payload | cut -d' ' -f1");
    defer gpa.free(sum2);
    try testing.expectEqualStrings(sum, sum2);
    // umount: the hold a2 INHERITED from the killed incarnation stays (one
    // registration, Write Exclusive): a hold this incarnation did not
    // acquire on an unreserved namespace may carry a predecessor's fence —
    // released, it would re-admit every host that preempt fenced (review 4
    // blocker 2); the next mount adopts or preempts it. The daemon's data
    // association released with it.
    try rig.umount(a2);
    const rr2 = try rig.resvReportJson(cm.dev());
    defer gpa.free(rr2);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(rr2, "regctl"));
    try testing.expectEqual(@as(?u64, nvme.RTYPE_WRITE_EXCLUSIVE), json_scan.number(rr2, "rtype"));
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, null));
    const log2 = try rig.readLog(a2);
    defer gpa.free(log2);
    try testing.expect(std.mem.indexOf(u8, log2, "under this mount's identity released") != null);
    try rig.disconnect(&cm);
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

/// The daemon-owned data-plane connect (the rung-8a3 owed row): a mount
/// by endpoint record with NO pre-connected namespace connects, serves and
/// disconnects leaving `/sys/class/nvme` as it was; without the record the
/// §5.2 ladder refuses the mount naming the verb; a namespace ANOTHER
/// identity connected is never touched by the daemon's release.
fn daemonConnectLeg(transport: configfs.Trtype) !void {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const ports = try rig.servicePorts(transport);
    const meta_nqn = try rig.share("dcmeta", meta_len, transport, ports[0]);
    const data_nqn = try rig.share("dcdata", data_len, transport, ports[1]);
    const cm = try rig.connect(meta_nqn, transport, ports[0], null, &.{});
    const cd = try rig.connect(data_nqn, transport, ports[1], null, &.{});
    var mu: [64]u8 = undefined;
    var du: [64]u8 = undefined;
    const meta_uri = try std.fmt.bufPrint(&mu, "sqmeta://{s}", .{cm.dev()});
    const data_uri = try std.fmt.bufPrint(&du, "sqdata://{s}", .{cd.dev()});
    const fmt_out = try rig.sqzOk(&.{ "format", "--single-writer", meta_uri, data_uri });
    gpa.free(fmt_out);
    // RED: an explicit pair, a data volume with NO record — the ladder
    // refuses UNIFORMLY (the operator's controller under the SAME pair
    // included), naming the verb.
    {
        const r = try rig.spawnMount("dc-norec", meta_uri, null, &.{});
        const dm = &rig.daemons.items[r];
        const deadline = clock.monotonicNs() + ready_wait_ns;
        while (alive(dm.pid) and clock.monotonicNs() < deadline) sleepMs(20);
        try testing.expect(!alive(dm.pid));
        const term = try dm.child.wait(rig.io);
        dm.reaped = true;
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
        const text = try rig.readLog(r);
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "set-fabric-endpoints") != null);
    }
    try rig.setDataEndpoint(meta_uri, transport, ports[1], data_nqn);
    // The operator's data association released: NO pre-connected namespace.
    try rig.disconnect(&cd);
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, null));
    const before = try rig.controllerCensus();
    defer gpa.free(before);
    // The mount connects, serves, and its umount disconnects.
    const a = try rig.spawnMount("dc-a", meta_uri, null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    const st = try rig.stats(a);
    defer gpa.free(st);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st, "fabric_daemon_connects"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st, "fabric_daemon_reuses"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st, "fabric_ladder_refusals"));
    var needle: [320]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, st, try std.fmt.bufPrint(&needle, "\"subnqn\":\"{s}\",\"device\":", .{data_nqn})) != null);
    try testing.expect(std.mem.indexOf(u8, st, "\"reused\":false") != null);
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_a));
    const sum = try rig.onMount(a, "head -c 8388608 /dev/urandom > payload && sync -f . && cksum payload | cut -d' ' -f1");
    defer gpa.free(sum);
    const during = try rig.controllerCensus();
    defer gpa.free(during);
    try rig.umount(a);
    const after = try rig.controllerCensus();
    defer gpa.free(after);
    try testing.expectEqualStrings(before, after);
    const log_a = try rig.readLog(a);
    defer gpa.free(log_a);
    try testing.expect(std.mem.indexOf(u8, log_a, "1 controller(s) of ") != null and std.mem.indexOf(u8, log_a, "under this mount's identity released") != null);
    std.debug.print("\ndaemon-connect ({s}): /sys/class/nvme before the mount:\n{s}during (the daemon's own association beside the operator's meta connect):\n{s}after the umount:\n{s}fabric_daemon_connects {?d} fabric_daemon_reuses {?d} fabric_ladder_refusals {?d}\n", .{ transport.name(), before, during, after, json_scan.number(st, "fabric_daemon_connects"), json_scan.number(st, "fabric_daemon_reuses"), json_scan.number(st, "fabric_ladder_refusals") });
    // A namespace ANOTHER process connected (identity B) is never the
    // daemon's to release: the mount connects its OWN beside it and its
    // umount leaves B's standing; the payload reads back through the
    // daemon's fresh association.
    const cd_b = try rig.connect(data_nqn, transport, ports[1], ident_b, &.{});
    const a2 = try rig.spawnMount("dc-a2", meta_uri, null, &.{});
    try rig.awaitLog(a2, "ready: ", ready_wait_ns);
    try testing.expectEqual(@as(u32, 2), try rig.controllersOf(data_nqn, null));
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_a));
    const sum2 = try rig.onMount(a2, "cksum payload | cut -d' ' -f1");
    defer gpa.free(sum2);
    try testing.expectEqualStrings(sum, sum2);
    try rig.umount(a2);
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_b));
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, ident_a));
    try rig.disconnect(&cd_b);
    try rig.disconnect(&cm);
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

test "nvmet fidelity: daemon-connect-loop — a mount by endpoint record with NO pre-connected namespace connects the data volume itself (fabric_daemon_connects 1, the bound row names the subsystem), serves, and its umount releases exactly its own association (/sys/class/nvme as it was); without the record the ladder refuses naming set-fabric-endpoints; a namespace another identity connected survives the daemon's release" {
    try daemonConnectLeg(.loop);
}

test "nvmet fidelity: daemon-connect-tcp — the same over nvmet-tcp on 127.0.0.1" {
    try daemonConnectLeg(.tcp);
}

/// `share --ip A --ip B …` of a RAM-backed file (`/build/tmp` is the
/// venue's RAM-backed scratch on a ≥ 64 GiB host) under the harness NQN;
/// recorded in the manifest, the backing removed with the rig.
fn shareMulti(rig: *Rig, name: []const u8, size: u64, ips: []const []const u8, port: u16, backing: []const u8) ![]u8 {
    var nb: [256]u8 = undefined;
    const nqn = rig.nqnFor(&nb, name);
    var sb: [32]u8 = undefined;
    const size_text = try std.fmt.bufPrint(&sb, "{d}", .{size});
    var pb: [8]u8 = undefined;
    const port_text = try std.fmt.bufPrint(&pb, "{d}", .{port});
    var argv: [24][]const u8 = undefined;
    var n: usize = 0;
    for ([_][]const u8{ "nvmeof", "share", "--subnqn", nqn }) |a| {
        argv[n] = a;
        n += 1;
    }
    for (ips) |ip| {
        argv[n] = "--ip";
        argv[n + 1] = ip;
        n += 2;
    }
    for ([_][]const u8{ "--port", port_text, "--create-size", size_text, backing }) |a| {
        argv[n] = a;
        n += 1;
    }
    const out = try rig.sqzOk(argv[0..n]);
    defer rig.gpa.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "shared ") != null);
    for (ips) |ip| {
        var needle: [64]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, out, try std.fmt.bufPrint(&needle, "listener tcp {s}:{d}", .{ ip, port })) != null);
    }
    const owned = try rig.gpa.dupe(u8, nqn);
    try rig.shares.append(rig.gpa, owned);
    return owned;
}

/// The instances of `nqn`'s controllers under `ident`, ascending.
fn instancesOf(rig: *Rig, nqn: []const u8, ident: initiator.HostPair, out: *[16]u32) ![]const u32 {
    const ctrls = try initiator.listControllers(rig.gpa, initiator.SYSFS_ROOT);
    defer rig.gpa.free(ctrls);
    var n: usize = 0;
    for (ctrls) |c| {
        if (!std.mem.eql(u8, c.subsysnqnOf(), nqn) or !c.hasIdentity(ident.hostnqn, ident.hostid) or n == out.len) continue;
        out[n] = c.instance;
        n += 1;
    }
    std.mem.sort(u32, out[0..n], {}, std.sort.asc(u32));
    return out[0..n];
}

/// The per-path block stats of `instances`, each path's hidden node
/// awaited (the kernel's scan of a later path is asynchronous).
fn pathStats(rig: *Rig, instances: []const u32, nodes: *[16][32]u8, out: *[16]multipath.BlockStat) !void {
    const deadline = clock.monotonicNs() + ready_wait_ns;
    for (instances, 0..) |inst, i| {
        nodes[i] = @splat(0);
        while (true) {
            if (try multipath.pathNode(rig.gpa, initiator.SYSFS_ROOT, inst, &nodes[i])) |node| {
                if (multipath.readNodeStat(initiator.SYSFS_ROOT, inst, node)) |st| {
                    out[i] = st;
                    break;
                }
            }
            if (clock.monotonicNs() >= deadline) return error.PathNodeTimeout;
            sleepMs(50);
        }
    }
}

test "nvmet fidelity: multipath-tcp — RAM-backed metadata and data shares with TWO tcp listeners each (127.0.0.1 and 127.0.0.2); the metadata head connected by hand on both paths under the one pair (rule 2 per path accepts, fabric_meta_bound lists both live, the policy set on it too); the data endpoint record naming both paths plus a DEAD third (127.0.0.3, no listener): the daemon connects both under its one identity (fabric_daemon_connects 2, fabric_paths_degraded 1, fabric_paths_live 2) and ONE head serves them (one nvme-subsys, both hidden path nodes under it); the DEFAULT iopolicy (round-robin) written and read back on both subsystems → a parallel write workload lands sectors on BOTH paths; kill -9 → remount under an explicit queue-depth REUSES both paths (fabric_daemon_reuses 2), flips both subsystems to it and its cold serial read-back is measured per path; umount releases both → a mount under the default again reconnects both, reads round-robin back and four parallel cold readers land read sectors on BOTH; `nvmeof status` names the subsystem, its policy and every path; zero residue" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    if (multipath.readMultipathParam() != .on) return testkit.skip(@src(), .no_kernel_feature, "nvme_core.multipath is not Y on this kernel (no native multipath head)");
    const ports = try rig.servicePorts(.tcp);
    var bb: [linux.PATH_MAX]u8 = undefined;
    var mbb: [linux.PATH_MAX]u8 = undefined;
    const meta_backing = try std.fmt.bufPrintSentinel(&mbb, "/build/tmp/fideli-mpath-meta-{d}.img", .{rig.pid}, 0);
    defer _ = linux.unlink(meta_backing.ptr);
    const backing = try std.fmt.bufPrintSentinel(&bb, "/build/tmp/fideli-mpath-{d}.img", .{rig.pid}, 0);
    defer _ = linux.unlink(backing.ptr);
    // The METADATA share too has two listeners: the operator connects both
    // paths by hand under the one pair (the product's own initiator, the
    // timeouts it derives) and the mount meets a head.
    const meta_nqn = try shareMulti(rig, "mpmeta", meta_len, &.{ "127.0.0.1", "127.0.0.2" }, ports[0], meta_backing);
    const data_nqn = try shareMulti(rig, "mpdata", data_len, &.{ "127.0.0.1", "127.0.0.2" }, ports[1], backing);
    const cm = try rig.connect(meta_nqn, .tcp, ports[0], null, &.{});
    const cm2 = try rig.connectAt(meta_nqn, .tcp, "127.0.0.2", ports[0], null, &.{});
    try testing.expectEqualStrings(cm.dev(), cm2.dev());
    try testing.expectEqual(@as(u32, 2), try rig.controllersOf(meta_nqn, ident_a));
    const cd = try rig.connect(data_nqn, .tcp, ports[1], null, &.{});
    var mu: [64]u8 = undefined;
    var du: [64]u8 = undefined;
    const meta_uri = try std.fmt.bufPrint(&mu, "sqmeta://{s}", .{cm.dev()});
    const data_uri = try std.fmt.bufPrint(&du, "sqdata://{s}", .{cd.dev()});
    const fmt_out = try rig.sqzOk(&.{ "format", "--single-writer", meta_uri, data_uri });
    gpa.free(fmt_out);
    // The record: both live paths and a dead one, one subsystem.
    {
        const show = try rig.sqzOk(&.{ "config", "show", "--json", meta_uri });
        defer gpa.free(show);
        const tag = json_scan.string(show, "vol_tag") orelse return error.NoVolTag;
        var spec: [1024]u8 = undefined;
        const word = try std.fmt.bufPrint(&spec, "{s}=tcp:127.0.0.1:{d}:{s},tcp:127.0.0.2:{d}:{s},tcp:127.0.0.3:{d}:{s}", .{ tag, ports[1], data_nqn, ports[1], data_nqn, ports[1], data_nqn });
        const out = try rig.sqzOk(&.{ "config", "set-fabric-endpoints", meta_uri, word });
        defer gpa.free(out);
        try testing.expect(std.mem.indexOf(u8, out, "(3 paths)") != null);
        const get = try rig.sqzOk(&.{ "config", "get-fabric-endpoints", "--json", meta_uri });
        defer gpa.free(get);
        try testing.expect(std.mem.indexOf(u8, get, "\"traddr\":\"127.0.0.1\"") != null and std.mem.indexOf(u8, get, "\"traddr\":\"127.0.0.2\"") != null and std.mem.indexOf(u8, get, "\"traddr\":\"127.0.0.3\"") != null);
        const get_text = try rig.sqzOk(&.{ "config", "get-fabric-endpoints", meta_uri });
        defer gpa.free(get_text);
        try testing.expectEqual(@as(usize, 3), std.mem.count(u8, get_text, "  path tcp:127.0.0."));
    }
    try rig.disconnect(&cd);
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, null));
    // Mount A under the DEFAULT policy (`round-robin`, owner ruling
    // 2026-10-18: every bio alternates, so both paths carry bytes whatever
    // the daemon's in-flight depth); two paths up, the dead one loud.
    const a = try rig.spawnMount("mp-a", meta_uri, null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    const st = try rig.stats(a);
    defer gpa.free(st);
    try testing.expectEqual(@as(?u64, 2), json_scan.number(st, "fabric_daemon_connects"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st, "fabric_daemon_reuses"));
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st, "fabric_paths_degraded"));
    // 2 data paths + the metadata head's 2 paths.
    try testing.expectEqual(@as(?u64, 4), json_scan.number(st, "fabric_paths_live"));
    try testing.expectEqual(@as(?u64, 2), json_scan.number(st, "fabric_iopolicy_sets"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st, "fabric_iopolicy_failures"));
    try testing.expect(std.mem.indexOf(u8, st, "\"iopolicy\":\"round-robin\",\"paths_failed\":1,\"paths\":[{\"instance\":") != null);
    {
        // The metadata head: judged per path under the pair, its policy
        // set, both paths listed live.
        var needle: [400]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, st, try std.fmt.bufPrint(&needle, "\"fabric_meta_bound\":[{{\"path\":\"{s}\",\"subsystem\":\"nvme-subsys", .{cm.dev()})) != null);
        try testing.expect(std.mem.indexOf(u8, st, try std.fmt.bufPrint(&needle, "\"subsysnqn\":\"{s}\",\"iopolicy\":\"round-robin\",\"paths\":[{{\"instance\":{d},\"transport\":\"tcp\",\"traddr\":\"127.0.0.1\",\"trsvcid\":\"{d}\",\"state\":\"live\"}},{{\"instance\":{d},\"transport\":\"tcp\",\"traddr\":\"127.0.0.2\",\"trsvcid\":\"{d}\",\"state\":\"live\"}}]}}", .{ meta_nqn, cm.instance, ports[0], cm2.instance, ports[0] })) != null);
        var msb: [32]u8 = undefined;
        const meta_sub = (try multipath.subsystemOf(gpa, initiator.SYSFS_ROOT, cm.instance, &msb)).?;
        var mpb: [32]u8 = undefined;
        try testing.expectEqualStrings("round-robin", multipath.readIopolicy(initiator.SYSFS_ROOT, meta_sub, &mpb).?);
        const log_a = try rig.readLog(a);
        defer gpa.free(log_a);
        try testing.expect(std.mem.indexOf(u8, log_a, "(2 path(s) under this mount's identity pair): iopolicy round-robin") != null);
        try testing.expect(std.mem.indexOf(u8, log_a, "fast_io_fail_tmo 45 s, ctrl_loss_tmo 90 s, reconnect_delay 10 s") != null);
    }
    try testing.expect(std.mem.indexOf(u8, st, "\"traddr\":\"127.0.0.1\"") != null and std.mem.indexOf(u8, st, "\"traddr\":\"127.0.0.2\"") != null);
    {
        const log_a = try rig.readLog(a);
        defer gpa.free(log_a);
        try testing.expect(std.mem.indexOf(u8, log_a, "DEGRADED — 1 of 3 path(s)") != null);
        try testing.expect(std.mem.indexOf(u8, log_a, "127.0.0.3") != null);
    }
    // Two controllers under our identity, ONE head: both hidden path nodes
    // name the same head and one subsystem dir lists both.
    var ib: [16]u32 = undefined;
    const insts = try instancesOf(rig, data_nqn, ident_a, &ib);
    try testing.expectEqual(@as(usize, 2), insts.len);
    var nodes: [16][32]u8 = @splat(@splat(0));
    var before: [16]multipath.BlockStat = undefined;
    try pathStats(rig, insts, &nodes, &before);
    const n0 = multipath.splitPathNodeName(std.mem.sliceTo(&nodes[0], 0)) orelse return error.NotAPathNode;
    const n1 = multipath.splitPathNodeName(std.mem.sliceTo(&nodes[1], 0)) orelse return error.NotAPathNode;
    try testing.expectEqual(n0.head, n1.head);
    var sb0: [32]u8 = undefined;
    var sb1: [32]u8 = undefined;
    const sub0 = (try multipath.subsystemOf(gpa, initiator.SYSFS_ROOT, insts[0], &sb0)).?;
    const sub1 = (try multipath.subsystemOf(gpa, initiator.SYSFS_ROOT, insts[1], &sb1)).?;
    try testing.expectEqualStrings(sub0, sub1);
    var hb: [32]u8 = undefined;
    var head_dev: [40]u8 = undefined;
    const head = (try multipath.headOf(gpa, initiator.SYSFS_ROOT, sub0, &hb)).?;
    try testing.expect(std.mem.indexOf(u8, st, try std.fmt.bufPrint(&head_dev, "\"device\":\"/dev/{s}\"", .{head})) != null);
    var pb: [32]u8 = undefined;
    try testing.expectEqualStrings("round-robin", multipath.readIopolicy(initiator.SYSFS_ROOT, sub0, &pb).?);
    const hv = try multipath.headVerdict(gpa, initiator.SYSFS_ROOT, insts, ident_a, &sb0);
    try testing.expectEqual(multipath.HeadVerdict.exactly_ours, hv.verdict);
    // `nvmeof status`: the subsystem, its policy, both paths.
    {
        const sj = try rig.sqzOk(&.{ "nvmeof", "status", "--json" });
        defer gpa.free(sj);
        var needle: [320]u8 = undefined;
        try testing.expect(std.mem.indexOf(u8, sj, try std.fmt.bufPrint(&needle, "\"subsysnqn\":\"{s}\",\"iopolicy\":\"round-robin\",\"head\":\"/dev/{s}\"", .{ data_nqn, head })) != null);
        try testing.expect(std.mem.indexOf(u8, sj, "\"traddr\":\"127.0.0.1\"") != null and std.mem.indexOf(u8, sj, "\"traddr\":\"127.0.0.2\"") != null);
        const stx = try rig.sqzOk(&.{ "nvmeof", "status" });
        defer gpa.free(stx);
        try testing.expect(std.mem.indexOf(u8, stx, try std.fmt.bufPrint(&needle, "{s} {s}\n  iopolicy round-robin; head {s}; 2 path(s)\n", .{ sub0, data_nqn, head })) != null);
    }
    // The write workload: four 64 MiB files in parallel, synced.
    const sums = try rig.onMount(a, "for i in 1 2 3 4; do head -c 67108864 /dev/urandom > p$i & done; wait; sync -d p1 p2 p3 p4 && cksum p1 p2 p3 p4 | cut -d' ' -f1");
    defer gpa.free(sums);
    var after_write: [16]multipath.BlockStat = undefined;
    try pathStats(rig, insts, &nodes, &after_write);
    const w0 = after_write[0].write_sectors - before[0].write_sectors;
    const w1 = after_write[1].write_sectors - before[1].write_sectors;
    std.debug.print("\nmultipath-tcp: {s} ({s}) round-robin (the default), 4 × 64 MiB written: write sectors per path nvme{d} {d}, nvme{d} {d}\n", .{ sub0, head, insts[0], w0, insts[1], w1 });
    try testing.expect(w0 > 0 and w1 > 0);
    // kill -9 → remount under an EXPLICIT `queue-depth` (the knob's other
    // arm, the measured line: a path is chosen by in-flight count and ties
    // go to the first, so a lone serial stream stays on one link): both
    // paths REUSED (never a second connect), the dead one degraded again,
    // both subsystems flipped to the knob; the cold serial read-back of
    // every file reaches the device (the sum is the assertion).
    try rig.kill9(a);
    try testing.expectEqual(@as(u32, 2), try rig.controllersOf(data_nqn, ident_a));
    var env_qd = try rig.envWithKnob("SQUEEZEFS_FABRIC_IOPOLICY", "queue-depth");
    defer env_qd.deinit();
    const a2 = try rig.spawnMountEnv("mp-a2", meta_uri, &env_qd, &.{});
    try rig.awaitLog(a2, "ready: ", ready_wait_ns);
    const st2 = try rig.stats(a2);
    defer gpa.free(st2);
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st2, "fabric_daemon_connects"));
    try testing.expectEqual(@as(?u64, 2), json_scan.number(st2, "fabric_daemon_reuses"));
    try testing.expectEqual(@as(?u64, 1), json_scan.number(st2, "fabric_paths_degraded"));
    try testing.expectEqual(@as(?u64, 4), json_scan.number(st2, "fabric_paths_live"));
    try testing.expectEqual(@as(?u64, 2), json_scan.number(st2, "fabric_iopolicy_sets"));
    try testing.expect(std.mem.indexOf(u8, st2, "\"iopolicy\":\"queue-depth\",\"paths_failed\":1,") != null);
    try testing.expect(std.mem.indexOf(u8, st2, "\"iopolicy\":\"queue-depth\",\"paths\":[{\"instance\":") != null);
    try testing.expectEqualStrings("queue-depth", multipath.readIopolicy(initiator.SYSFS_ROOT, sub0, &pb).?);
    try testing.expectEqual(@as(u32, 2), try rig.controllersOf(data_nqn, ident_a));
    const sums2 = try rig.onMount(a2, "cksum p1 p2 p3 p4 | cut -d' ' -f1");
    defer gpa.free(sums2);
    try testing.expectEqualStrings(sums, sums2);
    var after_read: [16]multipath.BlockStat = undefined;
    try pathStats(rig, insts, &nodes, &after_read);
    const r0 = after_read[0].read_sectors - after_write[0].read_sectors;
    const r1 = after_read[1].read_sectors - after_write[1].read_sectors;
    std.debug.print("multipath-tcp: queue-depth (explicit), 4 × 64 MiB read cold by one serial reader: read sectors per path nvme{d} {d}, nvme{d} {d}\n", .{ insts[0], r0, insts[1], r1 });
    // 256 MiB of files = 524288 sectors of device reads at least.
    try testing.expect(r0 + r1 >= (4 * 64 << 20) / 512);
    // umount: every path released.
    try rig.umount(a2);
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, null));
    {
        const log2 = try rig.readLog(a2);
        defer gpa.free(log2);
        try testing.expect(std.mem.indexOf(u8, log2, "2 controller(s) of ") != null and std.mem.indexOf(u8, log2, "under this mount's identity released") != null);
    }
    // Mount A3 under the DEFAULT again: fresh connects, both subsystems
    // back to `round-robin`, four parallel cold readers land read sectors
    // on BOTH paths.
    const a3 = try rig.spawnMount("mp-a3", meta_uri, null, &.{});
    try rig.awaitLog(a3, "ready: ", ready_wait_ns);
    const st3 = try rig.stats(a3);
    defer gpa.free(st3);
    try testing.expectEqual(@as(?u64, 2), json_scan.number(st3, "fabric_daemon_connects"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st3, "fabric_daemon_reuses"));
    try testing.expectEqual(@as(?u64, 4), json_scan.number(st3, "fabric_paths_live"));
    try testing.expect(std.mem.indexOf(u8, st3, "\"iopolicy\":\"round-robin\",\"paths_failed\":1,") != null);
    try testing.expect(std.mem.indexOf(u8, st3, "\"iopolicy\":\"round-robin\",\"paths\":[{\"instance\":") != null);
    const insts3 = try instancesOf(rig, data_nqn, ident_a, &ib);
    try testing.expectEqual(@as(usize, 2), insts3.len);
    var sb3: [32]u8 = undefined;
    const sub3 = (try multipath.subsystemOf(gpa, initiator.SYSFS_ROOT, insts3[0], &sb3)).?;
    try testing.expectEqualStrings("round-robin", multipath.readIopolicy(initiator.SYSFS_ROOT, sub3, &pb).?);
    var before3: [16]multipath.BlockStat = undefined;
    try pathStats(rig, insts3, &nodes, &before3);
    const sums3 = try rig.onMount(a3, "for f in p1 p2 p3 p4; do cat $f > /dev/null & done; wait; cksum p1 p2 p3 p4 | cut -d' ' -f1");
    defer gpa.free(sums3);
    try testing.expectEqualStrings(sums, sums3);
    var after3: [16]multipath.BlockStat = undefined;
    try pathStats(rig, insts3, &nodes, &after3);
    const q0 = after3[0].read_sectors - before3[0].read_sectors;
    const q1 = after3[1].read_sectors - before3[1].read_sectors;
    std.debug.print("multipath-tcp: round-robin (the default), 4 × 64 MiB read cold by 4 parallel readers: read sectors per path nvme{d} {d}, nvme{d} {d}\n", .{ insts3[0], q0, insts3[1], q1 });
    try testing.expect(q0 > 0 and q1 > 0);
    try testing.expect(q0 + q1 >= (4 * 64 << 20) / 512);
    try rig.umount(a3);
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, null));
    // The metadata paths are the operator's: both still stand after the
    // umount, one `--identity-only` disconnect releases both.
    try testing.expectEqual(@as(u32, 2), try rig.controllersOf(meta_nqn, ident_a));
    try rig.disconnect(&cm);
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(meta_nqn, null));
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

test "nvmet fidelity: fidelity-mount (loop) — THE row: the metadata and data volumes ARE connected namespaces (the data volume the daemon's own connect from its endpoint record); format → mount → PR armed for real (holder == pr_key, regctl 1) → a second identity refused → kill -9 → remount adopts the host's standing registration under the same host key (pr_host_adoptions 1, pr_own_stale_recoveries 0, payload intact) and REUSES the data association → umount → the inherited hold stays (regctl 1, rtype 1: review 4 blocker 2), the association released → disconnect → unshare" {
    try mountLeg(.loop);
}

test "nvmet fidelity: guard-tcp — the kill -9 remount row on nvmet-tcp" {
    try mountLeg(.tcp);
}

test "nvmet fidelity: sigstop-preempt — a SIGSTOPped holder is preempted by a second identity past T_owner; resumed, its next beat reads the usurpation (writer_guard_fenced 1, the latch FAILED by the fence class) while the second mount's writes land and its own answer EIO" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try daemonSet(rig, "s", transport, try rig.servicePorts(transport), &.{});
    const meta_nqn = set.meta_nqn;
    const data_nqn = set.data_nqn;
    const cm = set.cm;
    const meta_uri = set.metaUri();
    const a = try rig.spawnMount("sa", meta_uri, null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    // Synced by the file, so A's write has landed before the STOP (§DB.3).
    const w0 = try rig.onMount(a, "echo before > f && sync -d f");
    gpa.free(w0);
    // Stop A: its claim ages past T_owner (45 s) and its beats stop.
    _ = linux.kill(rig.daemons.items[a].pid, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    // B under the second identity: a stale claim on a PR substrate — the
    // recovery ladder's PR rung preempts A's key.
    const cm_b = try rig.connect(meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    const b = try rig.spawnMount("sb", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(b, "ready: ", ready_wait_ns);
    const stb = try rig.stats(b);
    defer gpa.free(stb);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(stb, "writer_guard_preempts"));
    const wb = try rig.onMount(b, "echo after > g && sync -f . && cat f");
    defer gpa.free(wb);
    try testing.expectEqualStrings("before\n", wb);
    // Resume A: its next beat finds a foreign holder — fenced; the latch
    // reads failed and B's writes keep landing.
    _ = linux.kill(rig.daemons.items[a].pid, .CONT);
    const seen = try rig.awaitStat(a, "writer_guard_fenced", 1, 30 * std.time.ns_per_s);
    gpa.free(seen);
    // A render writes the volume's verdict (`meta.set`) BEFORE the
    // process-wide counter (`meta.guard`), and the fence latches the verdict
    // before it counts: the render that first shows the count may have read
    // the verdict ahead of the latch. Both are judged on a render begun
    // after the count was seen — the latch never clears, the count is paid
    // once per latch.
    const sta = try rig.stats(a);
    defer gpa.free(sta);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(sta, "writer_guard_fenced"));
    // The latch's verdict: FAILED by the fence class (`fenced`).
    try testing.expectEqualStrings("fenced", json_scan.string(sta, "writer_guard_verdict").?);
    const wb2 = try rig.onMount(b, "echo again > h && sync -f . && cat h");
    defer gpa.free(wb2);
    try testing.expectEqualStrings("again\n", wb2);
    // A's own writes are refused (EIO: the volume is FAILED).
    {
        const r = try std.process.run(gpa, rig.io, .{ .argv = &.{ "sh", "-c", "echo x > z" }, .cwd = .{ .path = rig.daemons.items[a].mp }, .environ_map = &rig.env });
        defer rig.freeRun(r);
        try testing.expect(!r.term.success());
    }
    // B's data association is B's own (identity B beside A's).
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_b));
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(data_nqn, ident_a));
    try rig.kill9(a);
    try rig.umount(b);
    // B released exactly its own; the killed A's leftover is the rig's.
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, ident_b));
    try testing.expectEqual(@as(u32, 1), try rig.disconnectIdentity(data_nqn, ident_a));
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

test "nvmet fidelity: g2-restore-tcp — the PTPL lapse: the subsystem wiped by hand under a LIVE tcp mount; list shows down; restore rebuilds it with the recorded uuid; the controller reconnects; the heartbeat re-acquires (writer_guard_pr_reacquires 1, writer_guard_fenced 0); the payload is intact; a second restore is a verified no-op" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const ports = try rig.servicePorts(.tcp);
    const set = try daemonSet(rig, "g", .tcp, ports, &.{});
    const meta_nqn = set.meta_nqn;
    const data_nqn = set.data_nqn;
    const cm = set.cm;
    const meta_uri = set.metaUri();
    const a = try rig.spawnMount("ga", meta_uri, null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    const sum = try rig.onMount(a, "head -c 4194304 /dev/urandom > payload && sync -f . && cksum payload | cut -d' ' -f1");
    defer gpa.free(sum);
    var rec = (try rig.ledgerRecord(meta_nqn)).?;
    defer rec.deinit(gpa);
    // The wipe by hand (the target host "rebooted"): the meta subsystem's
    // objects removed through configfs directly — marker-attested, the
    // ledger untouched.
    try testing.expect(configfs.isHarnessNqn(meta_nqn));
    var ids: [ledger.MAX_LISTENERS]u16 = undefined;
    _ = try configfs.teardown(configfs.RealFs.face(), gpa, .{ .subnqn = meta_nqn, .port_ids = rec.portIds(&ids), .allow_hosts = &.{}, .host_named_elsewhere = struct {
        fn f(_: *const anyopaque, _: []const u8) bool {
            return true;
        }
    }.f, .ctx = @ptrCast(&rig) });
    const lj = try rig.listJson();
    defer gpa.free(lj);
    try testing.expect(std.mem.indexOf(u8, lj, "\"classification\":\"down\"") != null);
    const ro = try rig.sqzOk(&.{ "nvmeof", "restore" });
    defer gpa.free(ro);
    try testing.expect(std.mem.indexOf(u8, ro, ": restored") != null);
    var walk = try configfs.walkLive(configfs.RealFs.face(), gpa);
    defer walk.deinit(gpa);
    try testing.expectEqual(rec.ns_uuid, walk.find(meta_nqn).?.device_uuid.?);
    // The host controller reconnects and the daemon's beat re-acquires.
    const sta = try rig.awaitStat(a, "writer_guard_pr_reacquires", 1, g2_wait_ns);
    defer gpa.free(sta);
    try testing.expectEqual(@as(?u64, 1), json_scan.number(sta, "writer_guard_pr_reacquires"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(sta, "writer_guard_fenced"));
    const sum2 = try rig.onMount(a, "cksum payload | cut -d' ' -f1");
    defer gpa.free(sum2);
    try testing.expectEqualStrings(sum, sum2);
    const ro2 = try rig.sqzOk(&.{ "nvmeof", "restore" });
    defer gpa.free(ro2);
    try testing.expect(std.mem.indexOf(u8, ro2, "verified no-op") != null);
    try rig.umount(a);
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(data_nqn, null));
    try rig.disconnect(&cm);
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

/// `sh -c script` on a daemon's mount: whether it exited 0 (a refused
/// write is the expected answer of a fenced mount).
/// The `nth` (0-based) space-separated number after `needle` in `path`.
fn fileNumberAfter(rig: *Rig, path: []const u8, needle: []const u8, nth: usize) ?u64 {
    const text = Io.Dir.cwd().readFileAlloc(rig.io, path, rig.gpa, .limited(1 << 20)) catch return null;
    defer rig.gpa.free(text);
    const at = std.mem.indexOf(u8, text, needle) orelse return null;
    const rest = text[at + needle.len ..];
    const line_end = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
    var it = std.mem.tokenizeScalar(u8, rest[0..line_end], ' ');
    var i: usize = 0;
    while (it.next()) |tok| : (i += 1) if (i == nth) return std.fmt.parseInt(u64, tok, 10) catch null;
    return null;
}

/// `path` exists and contains `needle` (a marker file a guest process writes).
fn fileHas(rig: *Rig, path: []const u8, needle: []const u8) bool {
    const text = Io.Dir.cwd().readFileAlloc(rig.io, path, rig.gpa, .limited(1 << 20)) catch return false;
    defer rig.gpa.free(text);
    return std.mem.indexOf(u8, text, needle) != null;
}

fn scriptSucceeds(rig: *Rig, d: usize, script: []const u8) !bool {
    const r = try rig.shOn(d, script);
    defer rig.freeRun(r);
    return r.term.success();
}

/// A stats number that must be present (a missing key is the red's answer,
/// never a panic in the runner).
fn statNumber(text: []const u8, key: []const u8) !u64 {
    return json_scan.number(text, key) orelse {
        std.debug.print("\n--- .stats carries no \"{s}\" ---\n", .{key});
        return error.StatMissing;
    };
}

test "nvmet fidelity: co-located mounts — ONE host identity for every mount of a set on a host (owner ruling 2026-11-02, option C): a symmetric set on nvmet-loop, the manager A and a joiner B on this host under the one identity; ONE controller of the data subsystem serves both; ONE registration of the host under the manager's WEAR hold (regctl 1, decision 0004 §4.8), A registered it, B adopted it (the same key, no device mutation); both read each other's files; B's umount leaves the shared association and the registration standing (A reads B's file and writes on), A's umount releases them all (no controller, regctl 0)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "co", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const a = try rig.spawnMount("co-a", set.metaUri(), null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    const b = try rig.spawnMount("co-b", set.metaUri(), null, &.{});
    try rig.awaitLog(b, "ready: ", ready_wait_ns);
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(set.data_nqn, ident_a));
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
        try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
        const sa = try rig.stats(a);
        defer gpa.free(sa);
        const sb = try rig.stats(b);
        defer gpa.free(sb);
        try testing.expectEqual(@as(u64, 1), try statNumber(sa, "pr_host_registrations"));
        try testing.expectEqual(@as(u64, 0), try statNumber(sb, "pr_host_registrations"));
        try testing.expectEqual(@as(u64, 1), try statNumber(sb, "pr_host_adoptions"));
        const key_a = json_scan.string(sa, "pr_key") orelse return error.StatMissing;
        const key_b = json_scan.string(sb, "pr_key") orelse return error.StatMissing;
        try testing.expectEqualStrings(key_a, key_b);
        try testing.expectEqualStrings(key_a, json_scan.string(rr, "holder_key") orelse return error.StatMissing);
        // holder_key and the one registrant. WEAR: that registrant holds.
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, rr, key_a));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, rr, "\"holds_reservation\":true"));
    }
    const sum_a = try rig.onMount(a, "head -c 1048576 /dev/urandom > fa && sync -d fa && cksum fa | cut -d' ' -f1");
    defer gpa.free(sum_a);
    const seen_b = try rig.onMount(b, "cksum fa | cut -d' ' -f1");
    defer gpa.free(seen_b);
    try testing.expectEqualStrings(sum_a, seen_b);
    const sum_b = try rig.onMount(b, "head -c 1048576 /dev/urandom > fb && sync -d fb && cksum fb | cut -d' ' -f1");
    defer gpa.free(sum_b);
    // B leaves: the association and the registration are the host's, and
    // A still mounts on them.
    try rig.umount(b);
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(set.data_nqn, ident_a));
    try testing.expect(try scriptSucceeds(rig, a, "cksum fb > /dev/null && head -c 1048576 /dev/urandom > fc && sync -d fc"));
    const seen_a = try rig.onMount(a, "cksum fb | cut -d' ' -f1");
    defer gpa.free(seen_a);
    try testing.expectEqualStrings(sum_b, seen_a);
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
    }
    try rig.umount(a);
    try testing.expectEqual(@as(u32, 0), try rig.controllersOf(set.data_nqn, null));
    // The rig's own connect of the metadata subsystem remains.
    try testing.expectEqual(@as(u32, 1), try rig.controllersOf(set.meta_nqn, null));
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, 0), json_scan.number(rr, "regctl"));
    }
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// Open a FIFO for write: a daemon parked opening it for read proceeds.
fn releaseFifo(path: [:0]const u8) void {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) == .SUCCESS) _ = linux.close(@intCast(rc));
}

/// Wait until daemon `d` either logged `ready: ` or exited; true = ready.
fn readyOrDead(rig: *Rig, d: usize) !bool {
    const deadline = clock.monotonicNs() + ready_wait_ns;
    while (clock.monotonicNs() < deadline) {
        const text = try rig.readLog(d);
        defer rig.gpa.free(text);
        if (std.mem.indexOf(u8, text, "ready: ") != null) return true;
        if (!alive(rig.daemons.items[d].pid)) return false;
        sleepMs(50);
    }
    return error.DaemonNeitherReadyNorDead;
}

const ident_c: initiator.HostPair = .{ .hostnqn = "nqn.2014-08.org.nvmexpress:uuid:c0c0c0c0-c0c0-4c0c-8c0c-c0c0c0c0c0c0", .hostid = "c0c0c0c0-c0c0-4c0c-8c0c-c0c0c0c0c0c0" };
const ident_d: initiator.HostPair = .{ .hostnqn = "nqn.2014-08.org.nvmexpress:uuid:d0d0d0d0-d0d0-4d0d-8d0d-d0d0d0d0d0d0", .hostid = "d0d0d0d0-d0d0-4d0d-8d0d-d0d0d0d0d0d0" };

test "nvmet fidelity: pr5 F2 — two successors (decision 0004 §8.2) — one manager per volume and per-host fencing's safety rule on a three-host set: B (host A's manager) and A (a joiner on host A) under host A's one identity (B registers the host, A adopts); B frozen (SIGSTOP) past the claim's TTL; two successors on hosts B and C race for the role — P1 arbitrates and parks before its claim (SQUEEZEFS_TEST_GATE_ARBITRATED_HOLD), P2 arbitrates meanwhile: the device keeps ONE holder (WEAR, rtype 5): P2's preempt-all removes P1's host, P2 binds and P1 never does; host A was fenced by the takeover — a fresh mount on host A whose kill of B is refused (SQUEEZEFS_TEST_SIBLING_KILL_REFUSED) refuses its registration loud by name and exits, B alive; A's fsync then re-registers, killing the superseded B (decision 0004 §4.5.5), and the write lands; A2, after A is killed, adopts the standing registration, joins P2 and writes; P2 reads both" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport = rig.hostTransport(.loop);
    const set = try symmetricSet(rig, "ss", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, 0, ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    // Host A: the manager B, then the joiner A.
    const b = try rig.spawnMount("ss-b", set.metaUri(), null, &.{});
    try rig.awaitLog(b, "ready: ", ready_wait_ns);
    const a = try rig.spawnMount("ss-a", set.metaUri(), null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    {
        const sb = try rig.stats(b);
        defer gpa.free(sb);
        try testing.expectEqual(@as(u64, 1), try statNumber(sb, "pr_host_registrations"));
        const sa = try rig.stats(a);
        defer gpa.free(sa);
        try testing.expectEqual(@as(u64, 1), try statNumber(sa, "pr_host_adoptions"));
        // Host A is the one registrant.
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
    }
    try testing.expect(try scriptSucceeds(rig, a, "mkdir da && echo a > da/a && sync -d da/a"));
    const before = try rig.onMount(b, "echo before > f && sync -d f && cat f");
    defer gpa.free(before);
    try testing.expectEqualStrings("before\n", before);
    // B frozen: its claim ages past the TTL (its beats stop).
    try rig.signal(b, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    // Two successors race for the manager role.
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/p1-arbitrated.fifo", .{rig.root}, 0);
    try rig.mkfifoFor(ident_b, fifo);
    var env_p1 = try rig.envWith(ident_b);
    defer env_p1.deinit();
    try env_p1.put("SQUEEZEFS_TEST_GATE_ARBITRATED_HOLD", fifo);
    const p1 = try rig.spawnMountEnv("ss-p1", meta_uri_b, &env_p1, &.{});
    try rig.awaitLog(p1, "SQUEEZEFS_TEST_GATE_ARBITRATED_HOLD — the gate holds", ready_wait_ns);
    const p2 = try rig.spawnMount("ss-p2", meta_uri_c, ident_c, &.{});
    const p2_ready = try readyOrDead(rig, p2);
    try rig.releaseFifoFor(ident_b, fifo, 10 * std.time.ns_per_s);
    const p1_ready = try readyOrDead(rig, p1);
    // ONE manager: P2's preempt-all removed P1's host; P1 never binds.
    try testing.expect(p2_ready);
    try testing.expect(!p1_ready);
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
        const sp = try rig.stats(p2);
        defer gpa.free(sp);
        try testing.expect(try statNumber(sp, "writer_guard_preempt_alls") >= 1);
    }
    // A stale sibling that can be neither proven dead nor killed refuses the
    // registration loud by name: the mount exits, B lives on, host A stays
    // unregistered. This runs before A's fsync, which kills B.
    {
        var env_r = try rig.envWithKnob("SQUEEZEFS_TEST_SIBLING_KILL_REFUSED", "1");
        defer env_r.deinit();
        const r = try rig.spawnMountEnv("ss-refused", set.metaUri(), &env_r, &.{});
        try testing.expect(!try readyOrDead(rig, r));
        const dm = &rig.daemons.items[r];
        const term = try dm.child.wait(rig.io);
        dm.reaped = true;
        try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
        const text = try rig.readLog(r);
        defer gpa.free(text);
        // B, or A (evicted while its manager was gone, its region recovered by
        // P2) — whichever stale sibling the rule meets first is named.
        const named = std.mem.indexOf(u8, text, "REFUSING to register this host: the stale sibling pid ") != null;
        if (!named) std.debug.print("\n--- the refused mount's log ---\n{s}\n", .{text});
        try testing.expect(named);
        try testing.expect(rig.daemonAlive(b));
        // P2's preempt-all left host C; the refused mount registered nothing.
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
    }
    // Host A was fenced by the takeover. A's fsync re-registers through the
    // rule, which kills the superseded B, and the write lands (decision
    // 0004 §4.5.5). Host C and host A are the registrants.
    // ls separates a lookup of da from the create. The shell's exit is the
    // create's, or the sync's once the create lands.
    const wrote = rig.shOn(a, "ls -d da; echo LS:$?; echo x > da/z; cr=$?; echo CR:$cr; if [ \"$cr\" -ne 0 ]; then exit \"$cr\"; fi; sync -d da/z; sy=$?; echo SY:$sy; exit $sy") catch |e| {
        std.debug.print("\n--- A's fsync spawn failed: {s} ---\n", .{@errorName(e)});
        return e;
    };
    defer rig.freeRun(wrote);
    if (!wrote.term.success()) {
        std.debug.print("\n--- A's fsync failed ({f}) ---\n--- stdout ---\n{s}\n--- stderr ---\n{s}\n", .{ wrote.term, wrote.stdout, wrote.stderr });
        std.debug.print("--- B alive {any} ---\n", .{rig.daemonAlive(b)});
        if (rig.stats(a)) |sa| {
            defer gpa.free(sa);
            std.debug.print("--- A kills {?d} regs {?d} adopts {?d} parked {?d} parks {?d} fenced {?d} ---\n", .{
                json_scan.number(sa, "pr_stale_sibling_kills"),
                json_scan.number(sa, "pr_host_registrations"),
                json_scan.number(sa, "pr_host_adoptions"),
                json_scan.number(sa, "appender_parked"),
                json_scan.number(sa, "appender_parks"),
                json_scan.number(sa, "volume_fenced"),
            });
        } else |e| std.debug.print("--- A's stats unreadable: {s} ---\n", .{@errorName(e)});
        if (rig.resvReportJson(cm.dev())) |rr| {
            defer gpa.free(rr);
            std.debug.print("--- report rtype {?d} regctl {?d} ---\n", .{ json_scan.number(rr, "rtype"), json_scan.number(rr, "regctl") });
        } else |e| std.debug.print("--- report unreadable: {s} ---\n", .{@errorName(e)});
        if (rig.readLog(a)) |text| {
            defer gpa.free(text);
            const from = std.mem.indexOf(u8, text, "appender park:") orelse 0;
            std.debug.print("--- A's log from the park ---\n{s}\n", .{text[from..]});
        } else |e| std.debug.print("--- A's log unreadable: {s} ---\n", .{@errorName(e)});
    }
    try testing.expect(wrote.term.success());
    try testing.expect(!rig.daemonAlive(b));
    {
        const sa = try rig.stats(a);
        defer gpa.free(sa);
        try testing.expect((try statNumber(sa, "pr_stale_sibling_kills")) >= 1);
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, 2), json_scan.number(rr, "regctl"));
    }
    // A is stopped by hand. B is already dead, so A2 adopts or registers
    // without a kill and joins P2.
    try rig.kill9(a);
    const a2 = try rig.spawnMount("ss-a2", set.metaUri(), null, &.{});
    try rig.awaitLog(a2, "ready: ", ready_wait_ns);
    try testing.expect(!rig.daemonAlive(b));
    {
        const s2 = try rig.stats(a2);
        defer gpa.free(s2);
        const admitted = (try statNumber(s2, "pr_host_registrations")) + (try statNumber(s2, "pr_host_adoptions"));
        try testing.expectEqual(@as(u64, 1), admitted);
        try testing.expectEqual(@as(u64, 0), try statNumber(s2, "pr_stale_sibling_kills"));
        try testing.expectEqual(@as(u64, 0), try statNumber(s2, "pr_stale_sibling_refusals"));
    }
    const after = try rig.onMount(a2, "mkdir d2 && echo after > d2/g && sync -d d2/g && cat f da/z d2/g");
    defer gpa.free(after);
    try testing.expectEqualStrings("before\nx\nafter\n", after);
    const seen = try rig.onMount(p2, "cat da/z d2/g");
    defer gpa.free(seen);
    try testing.expectEqualStrings("x\nafter\n", seen);
    // The pin is already checked. A joiner's leave releases its slots over
    // the manager; under a loaded venue that serve exceeds umount's 32 s
    // exit budget (the same bound F7b kills past).
    try rig.kill9(b);
    try rig.kill9(p1);
    try rig.kill9(a2);
    try rig.kill9(p2);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: a remote joiner never registers or writes before its claim check (review round 3 major 2) — M on host B is the manager; J on host A mounts over M's fresh claim: J's writer attempt refuses before its host registers or its open writes (a held tail, the replay's fold), so the report's generation moves by J's one registration as a joiner" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "rj", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    const m = try rig.spawnMount("rj-m", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, m, "mkdir dm && echo m > dm/m && sync -d dm/m"));
    const gen0 = blk: {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        break :blk json_scan.number(rr, "generation") orelse return error.StatMissing;
    };
    const j = try rig.spawnMount("rj-j", set.metaUri(), null, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    const gen1 = blk: {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        break :blk json_scan.number(rr, "generation") orelse return error.StatMissing;
    };
    try testing.expectEqual(gen0 + 1, gen1);
    const seen = try rig.onMount(j, "cat dm/m");
    defer gpa.free(seen);
    try testing.expectEqualStrings("m\n", seen);
    try rig.umount(j);
    try rig.umount(m);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F3 — a superseded manager never wins the hold back (decision 0004 §4.12, §8.2) nor writes over its successor's acked data (review 4 blocker 2) — M0 (host A), its last files unsynced, frozen past its claim's TTL; the successor S (host B) takes over by a preempt-all, writes ds/s and unmounts cleanly: a hold taken by a preempt STAYS (regctl 1, rtype 5 — the next mount adopts it; releasing the last registrant would re-admit every host the preempt fenced); S2 on host B adopts the standing hold, reads ds/s, writes ds/t and unmounts: the inherited hold stays too; M0 resumed is refused at its first write or its beat (writer_guard_fenced 1, writer_guard_pr_reacquires 0) — its checkpoint lands nothing; a remount reads ds/s and ds/t back" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport = rig.hostTransport(.loop);
    const set = try symmetricSet(rig, "lp", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    const m0 = try rig.spawnMount("lp-m0", set.metaUri(), null, &.{});
    try rig.awaitLog(m0, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, m0, "echo before > f && sync -d f"));
    // Unsynced: M0's checkpoint has nodes, bitmap pages and a ledger record
    // to land when it resumes.
    try testing.expect(try scriptSucceeds(rig, m0, "mkdir d0 && for i in $(seq 1 200); do echo $i > d0/f$i; done"));
    try rig.signal(m0, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    const s = try rig.spawnMount("lp-s", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, s, "mkdir ds && echo s > ds/s && sync -d ds/s"));
    try rig.umount(s);
    try expectHoldStands(rig, cm.dev());
    const s2 = try rig.spawnMount("lp-s2", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s2, "ready: ", ready_wait_ns);
    {
        const seen = try rig.onMount(s2, "cat ds/s");
        defer gpa.free(seen);
        try testing.expectEqualStrings("s\n", seen);
    }
    try testing.expect(try scriptSucceeds(rig, s2, "echo t > ds/t && sync -d ds/t"));
    try rig.umount(s2);
    try expectHoldStands(rig, cm.dev());
    try rig.signal(m0, .CONT);
    // The continued manager fail-stops by whichever of the guard's two
    // detections comes first: a reservation conflict at its first write
    // (`writer_guard_fenced`), or appender 0's page naming another term at
    // its first checkpoint (`writer_guard_identity_failures`, decision 0004
    // §4.4.2) — under load the page read runs before any write (25 loaded
    // runs, 13 of them the page path, 2026-12-08). Either way it writes
    // nothing: the law is `!m0_wrote` below.
    const st = try rig.awaitStatAny(m0, &.{ "writer_guard_fenced", "writer_guard_identity_failures" }, 1, 30 * std.time.ns_per_s);
    defer gpa.free(st);
    const fenced = json_scan.number(st, "writer_guard_fenced") orelse 0;
    const usurped = json_scan.number(st, "writer_guard_identity_failures") orelse 0;
    std.debug.print("\n--- F3: M0 continued: fenced {d} (a write's reservation conflict), identity failures {d} (the page's term) ---\n", .{ fenced, usurped });
    try testing.expect(fenced + usurped >= 1);
    try testing.expectEqual(@as(?u64, 0), json_scan.number(st, "writer_guard_pr_reacquires"));
    const m0_wrote = scriptSucceeds(rig, m0, "echo x > z && sync -d z") catch false;
    try testing.expect(!m0_wrote);
    try rig.kill9(m0);
    const r = try rig.spawnMount("lp-r", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(r, "ready: ", ready_wait_ns);
    {
        const seen = try rig.onMount(r, "cat ds/s ds/t");
        defer gpa.free(seen);
        try testing.expectEqualStrings("s\nt\n", seen);
    }
    try rig.umount(r);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// After a takeover successor's clean last unmount: its hold stands under
/// WEAR with its host's one registration (decision 0004 §4.12).
fn expectHoldStands(rig: *Rig, dev: []const u8) !void {
    const rr = try rig.resvReportJson(dev);
    defer rig.gpa.free(rr);
    const regctl = json_scan.number(rr, "regctl");
    const rtype = json_scan.number(rr, "rtype");
    if (regctl != 1 or rtype != nvme.RTYPE_WEAR) std.debug.print("\n--- the report after the takeover's last unmount: {s} ---\n", .{rr});
    try testing.expectEqual(@as(?u64, 1), regctl);
    try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), rtype);
}

test "nvmet fidelity: a live manager that took over during another open's rule is never preempted (review 5 major 1) — X (host A) parks after its first claim probe (SQUEEZEFS_TEST_EARLY_PROBE_HOLD, no claim yet: a rule that takes its 30 s lock, 10 s kill and 10 s drain); W (host B) mounts, binds and writes dw/w; X, released, reads the claim again right before its hold, finds W's fresh claim and refuses its writer open WITHOUT a preempt — it joins W: W's host stays registered and holding, W writes on (writer_guard_fenced 0), X reads W's files and preempted nothing" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "pm", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/x-probed.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_x = try rig.envWithKnob("SQUEEZEFS_TEST_EARLY_PROBE_HOLD", fifo);
    defer env_x.deinit();
    const x = try rig.spawnMountEnv("pm-x", set.metaUri(), &env_x, &.{});
    try rig.awaitLog(x, "SQUEEZEFS_TEST_EARLY_PROBE_HOLD — the open holds", ready_wait_ns);
    const w = try rig.spawnMount("pm-w", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(w, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, w, "mkdir dw && echo w > dw/w && sync -d dw/w"));
    const w_key = blk: {
        const sw = try rig.stats(w);
        defer gpa.free(sw);
        break :blk try gpa.dupe(u8, json_scan.string(sw, "pr_key") orelse return error.StatMissing);
    };
    defer gpa.free(w_key);
    releaseFifo(fifo);
    try testing.expect(try readyOrDead(rig, x));
    {
        const sx = try rig.stats(x);
        defer gpa.free(sx);
        try testing.expectEqual(@as(u64, 0), try statNumber(sx, "writer_guard_preempts"));
    }
    try testing.expect(try scriptSucceeds(rig, w, "echo y > dw/y && sync -d dw/y"));
    {
        const sw = try rig.stats(w);
        defer gpa.free(sw);
        try testing.expectEqual(@as(u64, 0), try statNumber(sw, "writer_guard_fenced"));
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqualStrings(w_key, json_scan.string(rr, "holder_key") orelse return error.StatMissing);
    }
    const seen = try rig.onMount(x, "cat dw/w dw/y");
    defer gpa.free(seen);
    try testing.expectEqualStrings("w\ny\n", seen);
    try rig.umount(x);
    try rig.umount(w);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 an open parked before its hold loses the manager race (decision 0004 §4.4) — O (host A) parks after its second claim probe, right before its hold (SQUEEZEFS_TEST_EARLY_HOLD_PARK, no claim yet); W (host B) mounts, binds and writes dw/w, and W's preempt-all removes the parked O; O, released, is unregistered, refuses the manager hold and joins; W stays the manager (writer_guard_claimed, writer_guard_preempt_alls 1) and a later write lands; O reads both files" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "pp", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/o-prehold.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_o = try rig.envWithKnob("SQUEEZEFS_TEST_EARLY_HOLD_PARK", fifo);
    defer env_o.deinit();
    const o = try rig.spawnMountEnv("pp-o", set.metaUri(), &env_o, &.{});
    try rig.awaitLog(o, "SQUEEZEFS_TEST_EARLY_HOLD_PARK — the open holds", ready_wait_ns);
    const w = try rig.spawnMount("pp-w", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(w, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, w, "mkdir dw && echo w > dw/w && sync -d dw/w"));
    releaseFifo(fifo);
    // Step 6: a host the standing WEAR reservation no longer names refuses
    // the manager hold. The symmetric join door then admits that open.
    try testing.expect(try readyOrDead(rig, o));
    {
        const so = try rig.stats(o);
        defer gpa.free(so);
        try testing.expectEqual(@as(?bool, null), json_scan.boolean(so, "writer_guard_claimed"));
    }
    {
        const sw = try rig.stats(w);
        defer gpa.free(sw);
        try testing.expectEqual(@as(?bool, true), json_scan.boolean(sw, "writer_guard_claimed"));
        try testing.expectEqual(@as(u64, 1), try statNumber(sw, "writer_guard_preempt_alls"));
        try testing.expect(try statNumber(sw, "writer_guard_preempt_all_victims") >= 1);
    }
    const seen = try rig.onMount(o, "cat dw/w");
    defer gpa.free(seen);
    try testing.expectEqualStrings("w\n", seen);
    try testing.expect(try scriptSucceeds(rig, w, "echo x > dw/z && sync -d dw/z"));
    const seen_z = try rig.onMount(o, "cat dw/z");
    defer gpa.free(seen_z);
    try testing.expectEqualStrings("x\n", seen_z);
    try rig.kill9(w);
    try rig.umount(o);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// The ring of the probe-cost row: a 256 MiB override on the 1 GiB meta
/// volume (the derived ring caps at 32 MiB; `--meta-journal-mb` reaches 1 GiB).
const probe_cost_ring_mib: u64 = 256;

test "nvmet fidelity: the early claim probes' cost on a large ring, as counter deltas (review 4 minor 6) — a symmetric set formatted with a 256 MiB ring: every NVMe writer open replays the claim privately three times (the probe before the rule, right before the hold, under the hold — review 5 major 1), each reading both superblock copies, the ledger and the WHOLE ring; the first open and a kill -9 remount each count 3 probes, ≥ 3 × the ring in bytes, and the frames they replayed (printed)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    var jb: [16]u8 = undefined;
    const ring_mib = try std.fmt.bufPrint(&jb, "{d}", .{probe_cost_ring_mib});
    const set = try daemonSetFormat(rig, "pc", transport, try rig.servicePorts(transport), &.{}, &.{ "--meta-journal-mb", ring_mib });
    const cm = set.cm;
    const ring_bytes = probe_cost_ring_mib << 20;
    const a = try rig.spawnMount("pc-a", set.metaUri(), null, &.{});
    try rig.awaitLog(a, "ready: ", ready_wait_ns);
    const first = try probeCost(rig, a);
    try testing.expect(try scriptSucceeds(rig, a, "mkdir d && for i in $(seq 1 2000); do echo $i > d/f$i; done && sync -d d/f2000"));
    try rig.kill9(a);
    const a2 = try rig.spawnMount("pc-a2", set.metaUri(), null, &.{});
    try rig.awaitLog(a2, "ready: ", ready_wait_ns);
    const second = try probeCost(rig, a2);
    std.debug.print("\nprobe cost (ring {d} MiB): first open {d} probes, {d} B, {d} frames; kill -9 remount {d} probes, {d} B, {d} frames\n", .{ probe_cost_ring_mib, first.probes, first.bytes, first.frames, second.probes, second.bytes, second.frames });
    for ([_]ProbeCost{ first, second }) |c| {
        try testing.expectEqual(@as(u64, 3), c.probes);
        try testing.expect(c.bytes >= 3 * ring_bytes - 3 * (16 << 10));
    }
    try rig.umount(a2);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

const ProbeCost = struct { probes: u64, bytes: u64, frames: u64 };

fn probeCost(rig: *Rig, d: usize) !ProbeCost {
    const st = try rig.stats(d);
    defer rig.gpa.free(st);
    return .{ .probes = try statNumber(st, "writer_guard_claim_probes"), .bytes = try statNumber(st, "writer_guard_claim_probe_bytes"), .frames = try statNumber(st, "writer_guard_claim_probe_frames") };
}

/// The membership `T_owner` of the member-death row (the smoke rows' value).
const member_t_owner_ms: u64 = 3000;

test "nvmet fidelity: pr5 F4 — member death, no fencer (decision 0004 §4.8, §8.2) — M (host B) manages WEAR; X (host A) writes behind a held landing (SQUEEZEFS_TEST_LANDING_HOLD_AT_WRITE) and is SIGSTOPped; M's own client preempt-and-aborts X's key (appender_recovery_preempts 1, meta_pr_preempt_kept 0, regctl 1, rtype 5, X's key gone); X's held windows, released and X resumed, are refused at the device (a reservation conflict, -EBADE)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport = rig.hostTransport(.loop);
    const set = try symmetricSet(rig, "f4", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    var tb: [16]u8 = undefined;
    const t_owner = try std.fmt.bufPrint(&tb, "{d}", .{member_t_owner_ms});
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/f4-landing.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    try env_m.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    var env_x = try rig.envWithKnob("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    defer env_x.deinit();
    // X's second FUSE WRITE arms the hold: that write's commit and every
    // later one admitted and acked, never issued until the FIFO opens.
    try env_x.put("SQUEEZEFS_TEST_LANDING_HOLD_AT_WRITE", "2");
    try env_x.put("SQUEEZEFS_TEST_LANDING_HOLD_RELEASE", fifo);
    const m = try rig.spawnMountEnv("f4-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const x = try rig.spawnMountEnv("f4-x", set.metaUri(), &env_x, &.{});
    try rig.awaitLog(x, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, x, "mkdir dx && echo a > dx/a && sync -d dx/a && echo b > dx/b"));
    try rig.awaitLog(x, "test seam: SQUEEZEFS_TEST_LANDING_HOLD_AT_WRITE", ready_wait_ns);
    try rig.awaitLog(x, "SQUEEZEFS_TEST_LANDING_HOLD_RELEASE — the release waits", ready_wait_ns);
    const key_x = try statString(rig, x, "pr_key");
    defer gpa.free(key_x);
    const key_m = try statString(rig, m, "pr_key");
    defer gpa.free(key_m);
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
        try testing.expectEqual(@as(?u64, 2), json_scan.number(rr, "regctl"));
        try testing.expect(std.mem.indexOf(u8, rr, key_x) != null);
    }
    try rig.signal(x, .STOP);
    const sm = try rig.awaitStat(m, "appender_recoveries", 1, ready_wait_ns);
    defer gpa.free(sm);
    try testing.expectEqual(@as(u64, 1), try statNumber(sm, "appender_recoveries"));
    try testing.expectEqual(@as(u64, 1), try statNumber(sm, "appender_recovery_preempts"));
    try testing.expectEqual(@as(u64, 0), try statNumber(sm, "meta_pr_preempt_kept"));
    try testing.expectEqual(@as(u64, 0), try statNumber(sm, "appender_recovery_refences"));
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expect(std.mem.indexOf(u8, rr, key_x) == null);
        try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
        try testing.expectEqualStrings(key_m, json_scan.string(rr, "holder_key") orelse return error.StatMissing);
        // holder_key and the one registrant. WEAR: that registrant holds.
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, rr, key_m));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, rr, "\"holds_reservation\":true"));
    }
    releaseFifo(fifo);
    try rig.signal(x, .CONT);
    try rig.awaitLog(x, "SQUEEZEFS_TEST_LANDING_HOLD_RELEASE released", 30 * std.time.ns_per_s);
    try rig.awaitLog(x, "journal: reservation-conflict errno at", 30 * std.time.ns_per_s);
    try rig.kill9(x);
    try rig.umount(m);
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
        try testing.expectEqualStrings(key_m, json_scan.string(rr, "holder_key") orelse return error.StatMissing);
    }
    // The rig's connect and host B's (on its host). No fencing-registrant controller.
    try testing.expectEqual(@as(u32, 2), try rig.controllersOfEverywhere(set.meta_nqn));
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// The data-fence row's data volume: 32 MiB at 64 KiB blocks (510 usable),
/// so a fill to ENOSPC takes every free block — the dead member's grant
/// window's among them.
const data_fence_volume: u64 = 32 << 20;

/// Open the FIFO's write end once its reader is there (`ENXIO` until then),
/// bounded: a held write whose process died never wedges the row.
fn releaseFifoBounded(path: [:0]const u8, deadline_ns: u64) !void {
    const deadline = clock.monotonicNs() + deadline_ns;
    while (true) {
        const rc = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                _ = linux.close(@intCast(rc));
                return;
            },
            .NXIO => {},
            else => return error.FifoRefused,
        }
        if (clock.monotonicNs() >= deadline) return error.Timeout;
        sleepMs(20);
    }
}

test "nvmet fidelity: a member's death fences its host on the DATA namespace before its extents are reallocated (decision 0003 §DJ) — X (host A, a joiner) writes one whole block, a block of its grant window, and the write is held past X's own gates (SQUEEZEFS_TEST_DATA_WRITE_HOLD); X is SIGSTOPped; M (host B) evicts and recovers it; M unmounts (the allocation lease's pages released: X's unpublished window is free for the next holder) and M2 (host B) mounts and fills the data volume to ENOSPC with 'G' blocks — X's window block among them; X resumed, its held write reaches the device and is refused (a reservation conflict), and every byte M2 wrote reads back exact from a fresh mount" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try daemonSetSized(rig, "df", transport, try rig.servicePorts(transport), &.{}, &.{ "--block-size", "65536" }, data_fence_volume);
    const cm = set.cm;
    var tb: [16]u8 = undefined;
    const t_owner = try std.fmt.bufPrint(&tb, "{d}", .{member_t_owner_ms});
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/x-data-write.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    try env_m.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    var env_x = try rig.envWithKnob("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    defer env_x.deinit();
    try env_x.put("SQUEEZEFS_TEST_DATA_WRITE_HOLD", fifo);
    const m = try rig.spawnMountEnv("df-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const x = try rig.spawnMountEnv("df-x", set.metaUri(), &env_x, &.{});
    try rig.awaitLog(x, "ready: ", ready_wait_ns);
    {
        // Each host registered itself on the data namespace at its admission,
        // M reserving it (WEAR).
        const sm = try rig.stats(m);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "data_pr_registrations"));
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "data_pr_reservations"));
        const sx = try rig.stats(x);
        defer gpa.free(sx);
        try testing.expectEqual(@as(u64, 1), try statNumber(sx, "data_pr_registrations"));
        try testing.expectEqual(@as(u64, 0), try statNumber(sx, "data_pr_reservations"));
    }
    // X's first data write: one whole block of its own file, written through
    // to a block of its grant window — in the background (its DMA is held).
    try testing.expect(try scriptSucceeds(rig, x, "mkdir dx && (head -c 65536 /dev/zero | tr '\\000' X > dx/x) </dev/null >/dev/null 2>&1 &"));
    try rig.awaitLog(x, "SQUEEZEFS_TEST_DATA_WRITE_HOLD — data volume", ready_wait_ns);
    _ = linux.kill(rig.daemons.items[x].pid, .STOP);
    {
        const sm = try rig.awaitStat(m, "appender_recoveries", 1, ready_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "appender_recoveries"));
        // The recovery fenced host A on the data namespace (M's own client).
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "data_pr_preempts"));
        try testing.expectEqual(@as(u64, 0), try statNumber(sm, "data_pr_fence_failures"));
    }
    // M's clean unmount releases its allocation lease and the bitmap pages:
    // the next holder's bitmap is the durable references', X's window free.
    try rig.umount(m);
    const m2 = try rig.spawnMountEnv("df-m2", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m2, "ready: ", ready_wait_ns);
    {
        // M kept host B's registration (a preempt landed under it, the kept
        // law): M2 adopts; nothing to reconcile.
        const s2 = try rig.stats(m2);
        defer gpa.free(s2);
        try testing.expectEqual(@as(u64, 1), try statNumber(s2, "data_pr_adoptions"));
        try testing.expectEqual(@as(u64, 0), try statNumber(s2, "data_pr_reconcile_preempts"));
    }
    // The fill: one 'G' block per file, each synced, until the store answers
    // ENOSPC — every free block taken; the failed file goes.
    const filled = blk: {
        const out = try rig.onMount(m2, "i=0; while head -c 65536 /dev/zero | tr '\\000' G > g$i && sync -d g$i; do i=$((i+1)); done; rm -f g$i; echo $i");
        defer gpa.free(out);
        break :blk try std.fmt.parseInt(u64, std.mem.trim(u8, out, " \n"), 10);
    };
    try testing.expect(filled > 0);
    // X resumed: its held write reaches the device.
    _ = linux.kill(rig.daemons.items[x].pid, .CONT);
    try releaseFifoBounded(fifo, 30 * std.time.ns_per_s);
    try rig.awaitLog(x, "the held write at offset", 30 * std.time.ns_per_s);
    // Byte-exact from a fresh mount (no cache of M2's): every file 'G' whole.
    try rig.umount(m2);
    const m3 = try rig.spawnMountEnv("df-m3", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m3, "ready: ", ready_wait_ns);
    {
        const out = try rig.onMount(m3, "printf '%s %s\\n' \"$(cat g* | wc -c)\" \"$(cat g* | tr -d G | wc -c)\"");
        defer gpa.free(out);
        var it = std.mem.tokenizeAny(u8, out, " \n");
        const total = try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10);
        const foreign = try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10);
        try testing.expectEqual(@as(u64, 0), foreign);
        try testing.expectEqual(filled * 65536, total);
    }
    // The device refused X's write (EBADE: X's data device latched the fence
    // class).
    {
        const text = try rig.readLog(x);
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "the held write at offset") != null);
        try testing.expect(std.mem.indexOf(u8, text, "completed: refused") != null);
        try testing.expect(std.mem.indexOf(u8, text, "reservation-conflict errno class") != null);
    }
    try rig.kill9(x);
    try rig.umount(m3);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// The reaped-member rows' bound on the successor's recovery: its grace
/// (`member_t_owner_ms`), the reap's tick and one recovery, with margin.
const reap_wait_ns: u64 = 30 * std.time.ns_per_s;

/// The successor's recovery counters a reaped member's death shows, printed
/// before the row asserts them (the red's evidence names every one).
fn printReapCounters(sm: []const u8) void {
    std.debug.print("\n--- the successor's recovery: appender_recoveries {?d}, appender_recovery_preempts {?d}, data_pr_preempts {?d}, data_pr_reconcile_preempts {?d}, writer_guard_preempt_alls {?d}, appender_recovery_key_from_page {?d} ---\n", .{ json_scan.number(sm, "appender_recoveries"), json_scan.number(sm, "appender_recovery_preempts"), json_scan.number(sm, "data_pr_preempts"), json_scan.number(sm, "data_pr_reconcile_preempts"), json_scan.number(sm, "writer_guard_preempt_alls"), json_scan.number(sm, "appender_recovery_key_from_page") });
}

/// The successor's preempt-all (decision 0004 §4.4) removes the dead host
/// on metadata. A same-host remount pays no fence debt. The reconcile
/// leaves the key because the appender page is still Live, and recovery's
/// data preempt fences it. Either data counter is that fence.
fn expectReapedHostFenced(sm: []const u8) !void {
    try testing.expectEqual(@as(u64, 1), try statNumber(sm, "appender_recoveries"));
    const meta_fenced = (try statNumber(sm, "appender_recovery_preempts")) + (try statNumber(sm, "writer_guard_preempt_alls"));
    const data_fenced = (try statNumber(sm, "data_pr_preempts")) + (try statNumber(sm, "data_pr_reconcile_preempts"));
    try testing.expect(meta_fenced >= 1);
    try testing.expect(data_fenced >= 1);
    try testing.expectEqual(@as(u64, 0), try statNumber(sm, "data_pr_fence_failures"));
}

test "nvmet fidelity: pr5 F9 — a member reaped at a successor's grace deadline is FENCED with its appender page's host key (decision 0004 §2.4 G-b, KD8, §4.4) — M (host B) manages, X (host A) a joiner writes behind a held landing (SQUEEZEFS_TEST_LANDING_HOLD_AT_WRITE) and is SIGSTOPped; M is killed and M2 (host B) mounts: X's row is expected, X never re-asserts and the deadline reaps it with its page's host_key — M2's preempt-all removes host A and the reconcile leaves host A's key because its page is still Live, and recovery's data preempt fences it before the region is released; host A's key is gone from the report; X resumed is refused at the device (its journal's reservation-conflict line)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f9", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    var tb: [16]u8 = undefined;
    const t_owner = try std.fmt.bufPrint(&tb, "{d}", .{member_t_owner_ms});
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/x-landing.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    try env_m.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    var env_x = try rig.envWithKnob("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    defer env_x.deinit();
    try env_x.put("SQUEEZEFS_TEST_LANDING_HOLD_AT_WRITE", "2");
    try env_x.put("SQUEEZEFS_TEST_LANDING_HOLD_RELEASE", fifo);
    const m = try rig.spawnMountEnv("f9-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const x = try rig.spawnMountEnv("f9-x", set.metaUri(), &env_x, &.{});
    try rig.awaitLog(x, "ready: ", ready_wait_ns);
    const key_x = try statString(rig, x, "pr_key");
    defer gpa.free(key_x);
    try testing.expect(try scriptSucceeds(rig, x, "mkdir dx && echo a > dx/a && sync -d dx/a && echo b > dx/b"));
    try rig.awaitLog(x, "test seam: SQUEEZEFS_TEST_LANDING_HOLD_AT_WRITE", ready_wait_ns);
    try rig.awaitLog(x, "SQUEEZEFS_TEST_LANDING_HOLD_RELEASE — the release waits", ready_wait_ns);
    // X frozen, then its manager killed well inside X's lease (M never
    // evicts it): the successor's roster is the only thing naming X.
    _ = linux.kill(rig.daemons.items[x].pid, .STOP);
    try rig.kill9(m);
    const m2 = try rig.spawnMountEnv("f9-m2", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m2, "ready: ", ready_wait_ns);
    {
        const sm = try rig.awaitStat(m2, "appender_recoveries", 1, reap_wait_ns);
        defer gpa.free(sm);
        printReapCounters(sm);
        try expectReapedHostFenced(sm);
    }
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expect(std.mem.indexOf(u8, rr, key_x) == null);
    }
    // X resumed with its held windows released: the device refuses them.
    releaseFifo(fifo);
    _ = linux.kill(rig.daemons.items[x].pid, .CONT);
    try rig.awaitLog(x, "SQUEEZEFS_TEST_LANDING_HOLD_RELEASE released", 30 * std.time.ns_per_s);
    try rig.awaitLog(x, "journal: reservation-conflict errno at", 30 * std.time.ns_per_s);
    try rig.kill9(x);
    try rig.umount(m2);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F9b — a member whose row was LOST is still expected, reaped and fenced (decision 0004 §2.4 G-b, KD17, §4.4) — M (host B) manages and drops X's member row (SQUEEZEFS_TEST_MEMBER_ROW_DROP: a manager dead within the flush interval after the join); X (host A) writes and syncs a file and is SIGSTOPped; M is killed and M2 (host B) mounts: no row names X, its Live appender page opens M2's grace by itself, X never re-asserts and the deadline reaps it with its page's host_key — M2's preempt-all removes host A and the reconcile leaves host A's key because its page is still Live, and recovery's data preempt fences it before the region is released; host A's key is gone, and X's acked file reads back whole through M2" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f9b", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    var tb: [16]u8 = undefined;
    const t_owner = try std.fmt.bufPrint(&tb, "{d}", .{member_t_owner_ms});
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    try env_m.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    var env_m_drop = try rig.envWith(ident_b);
    defer env_m_drop.deinit();
    try env_m_drop.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    try env_m_drop.put("SQUEEZEFS_TEST_MEMBER_ROW_DROP", "1");
    var env_x = try rig.envWithKnob("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    defer env_x.deinit();
    const m = try rig.spawnMountEnv("f9b-m", meta_uri_b, &env_m_drop, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const x = try rig.spawnMountEnv("f9b-x", set.metaUri(), &env_x, &.{});
    try rig.awaitLog(x, "ready: ", ready_wait_ns);
    try rig.awaitLog(m, "SQUEEZEFS_TEST_MEMBER_ROW_DROP — this join's member row is NOT written", ready_wait_ns);
    const key_x = try statString(rig, x, "pr_key");
    defer gpa.free(key_x);
    try testing.expect(try scriptSucceeds(rig, x, "mkdir dx && echo x > dx/x && sync -d dx/x"));
    _ = linux.kill(rig.daemons.items[x].pid, .STOP);
    try rig.kill9(m);
    const m2 = try rig.spawnMountEnv("f9b-m2", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m2, "ready: ", ready_wait_ns);
    {
        const sm = try rig.awaitStat(m2, "appender_recoveries", 1, reap_wait_ns);
        defer gpa.free(sm);
        printReapCounters(sm);
        try expectReapedHostFenced(sm);
    }
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        try testing.expect(std.mem.indexOf(u8, rr, key_x) == null);
    }
    {
        const out = try rig.onMount(m2, "cat dx/x");
        defer gpa.free(out);
        try testing.expectEqualStrings("x\n", out);
    }
    try rig.kill9(x);
    try rig.umount(m2);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F15 — a daemon with its own `/run` is refused; one in a private MOUNT namespace that keeps the host's `/run` is accepted (decision 0004 §4.4.2, KD19) — a symmetric set whose manager M mounts as usual; B mounts with a tmpfs over the host's registry root (a container's own `/run`: pid 1's view has no such directory), and its writer open refuses with `registry_root` before any registration — the report's registrants are exactly what they were; C, in a mount namespace that keeps the host's registry root (systemd's `PrivateTmp=`, `ProtectSystem=` shape: the same inode, so the comparison passes), is admitted and reads M's file" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    // Seam-off mounts register under the host's `/run`. Remove those lines
    // after the daemons are gone: a kill leaves them, and the next row must
    // not inherit a dead sibling.
    defer Io.Dir.cwd().deleteTree(testing.io, "/run/squeezefs") catch {};
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f15", transport, try rig.servicePorts(transport));
    const m = try rig.spawnMount("f15-m", set.metaUri(), ident_a, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, m, "mkdir f15 && echo m > f15/m && sync -d f15/m"));
    // This row is the run's one user of the HOST's registry root: the rig's
    // seam exempts the comparison by construction (§4.4.2), so `off` here.
    var env_run = try rig.envWith(ident_a);
    defer env_run.deinit();
    try env_run.put("SQUEEZEFS_TEST_HOST_REGISTRY_DIR", "off");
    const rr0 = try rig.resvReportJson(set.cm.dev());
    defer gpa.free(rr0);
    const regctl0 = json_scan.number(rr0, "regctl");
    // B: its own `/run`. The refusal names the reason and the remedy, and it
    // lands before the device is touched.
    const b = try rig.spawnMountNs("f15-blind", set.metaUri(), &env_run, .{ .mount_ns = true, .tmpfs_registry = true }, &.{});
    try rig.expectRefused(b, "(reason registry_root)");
    try rig.expectRefusedText(b, "run the daemon with the host's /run");
    {
        const rr = try rig.resvReportJson(set.cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(regctl0, json_scan.number(rr, "regctl"));
    }
    // C: a private namespace that keeps the host's registry root passes — the
    // siblings are still visible, so the rule can still judge them.
    const c = try rig.spawnMountNs("f15-kept", set.metaUri(), &env_run, .{ .mount_ns = true }, &.{});
    try rig.awaitLog(c, "ready: ", ready_wait_ns);
    {
        // C's FUSE mount is in its own mount namespace.
        const out = try rig.onMountNs(c, "cat f15/m");
        defer gpa.free(out);
        try testing.expectEqualStrings("m\n", out);
        const wrote = try rig.onMountNs(c, "echo c > f15/c && sync -d f15/c");
        gpa.free(wrote);
    }
    // C's mount lives in its own namespace, invisible to `squeezefs umount` from
    // this one: the daemon's orderly stop is the way out.
    try rig.termMount(c);
    try rig.umount(m);
    try rig.disconnect(&set.cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F16 — a live sibling under another hostname is refused (decision 0004 §4.4.2, KD19) — a symmetric set whose manager M mounts; B mounts in its own UTS namespace under a SECOND hostname of this host, sharing the registry: every page judgement B would make is by a node token it cannot read, so B refuses with `node_token_hostname` while M lives and registers nothing; once M is gone, the same shape mounts and writes" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f16", transport, try rig.servicePorts(transport));
    var hb: [96:0]u8 = undefined;
    const other = try std.fmt.bufPrintSentinel(&hb, "fideli-{d}-other", .{rig.pid}, 0);
    const m = try rig.spawnMount("f16-m", set.metaUri(), ident_a, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const rr0 = try rig.resvReportJson(set.cm.dev());
    defer gpa.free(rr0);
    const regctl0 = json_scan.number(rr0, "regctl");
    var env_a = try rig.envWith(ident_a);
    defer env_a.deinit();
    const b = try rig.spawnMountNs("f16-blind", set.metaUri(), &env_a, .{ .hostname = other }, &.{});
    try rig.expectRefused(b, "(reason node_token_hostname)");
    try rig.expectRefusedText(b, "one hostname per host for one set");
    {
        const rr = try rig.resvReportJson(set.cm.dev());
        defer gpa.free(rr);
        try testing.expectEqual(regctl0, json_scan.number(rr, "regctl"));
    }
    // M leaves; nothing of the host's is left to judge, so B's shape registers.
    try rig.umount(m);
    const c = try rig.spawnMountNs("f16-alone", set.metaUri(), &env_a, .{ .hostname = other }, &.{});
    try rig.awaitLog(c, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, c, "mkdir f16 && echo c > f16/c && sync -d f16/c"));
    try rig.umount(c);
    try rig.disconnect(&set.cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F16b — the host's name changes while a sibling of the set runs (decision 0004 §4.4.2, KD19) — M and B share ONE UTS namespace (one keeper process holds it): M mounts under the old name, then B enters the same namespace and changes its name, so the two carry different node tokens inside one namespace and B refuses with `node_token_renamed`, naming its remedy (restart the old daemons or restore the name); once M is remounted under the new name the two agree and both mounts write and read each other's files" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f16b", transport, try rig.servicePorts(transport));
    var ob: [96:0]u8 = undefined;
    var nb: [96:0]u8 = undefined;
    const old_name = try std.fmt.bufPrintSentinel(&ob, "fideli-{d}-old", .{rig.pid}, 0);
    const new_name = try std.fmt.bufPrintSentinel(&nb, "fideli-{d}-new", .{rig.pid}, 0);
    const keeper = try Rig.utsKeeper(old_name);
    defer _ = linux.kill(keeper, .KILL);
    var env_a = try rig.envWith(ident_a);
    defer env_a.deinit();
    const m = try rig.spawnMountNs("f16b-old", set.metaUri(), &env_a, .{ .uts_of = keeper }, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, m, "mkdir f16b && echo m > f16b/m && sync -d f16b/m"));
    // B enters the SAME namespace and moves its hostname: M keeps the old token,
    // so neither can judge the other, and this namespace says the name changed.
    const b = try rig.spawnMountNs("f16b-blind", set.metaUri(), &env_a, .{ .uts_of = keeper, .hostname = new_name }, &.{});
    try rig.expectRefused(b, "(reason node_token_renamed)");
    try rig.expectRefusedText(b, "restart them (or restore the name)");
    // M remounted under the name the namespace carries now: the tokens agree.
    try rig.umount(m);
    const m2 = try rig.spawnMountNs("f16b-old-again", set.metaUri(), &env_a, .{ .uts_of = keeper }, &.{});
    try rig.awaitLog(m2, "ready: ", ready_wait_ns);
    const c = try rig.spawnMountNs("f16b-new", set.metaUri(), &env_a, .{ .uts_of = keeper }, &.{});
    try rig.awaitLog(c, "ready: ", ready_wait_ns);
    {
        const out = try rig.onMount(c, "cat f16b/m");
        defer gpa.free(out);
        try testing.expectEqualStrings("m\n", out);
        try testing.expect(try scriptSucceeds(rig, c, "echo c > f16b/c && sync -d f16b/c"));
        const back = try rig.onMount(m2, "cat f16b/c");
        defer gpa.free(back);
        try testing.expectEqualStrings("c\n", back);
    }
    try rig.umount(c);
    try rig.umount(m2);
    try rig.disconnect(&set.cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// A `--daemon --supervise` mount: the write cache's posture (no write
/// cache without a supervisor). The daemon pid is the one in the ready
/// line; the supervisor is its parent. `deinit` kills whatever is left.
const SupervisedMount = struct {
    pid: linux.pid_t,
    parent: linux.pid_t = 0,
    mp: [:0]u8,
    log_path: [:0]u8,

    fn deinit(self: *SupervisedMount, rig: *Rig) void {
        if (self.pid != 0) _ = linux.kill(self.pid, .KILL);
        if (self.parent > 1) _ = linux.kill(self.parent, .KILL);
        if (self.mp.len != 0) _ = linux.umount2(self.mp.ptr, linux.MNT.DETACH);
        rig.gpa.free(self.mp);
        rig.gpa.free(self.log_path);
        self.pid = 0;
        self.parent = 0;
    }

    /// `squeezefs umount`, then the daemon and its supervisor are gone.
    fn umount(self: *SupervisedMount, rig: *Rig) !void {
        const out = try rig.sqzOk(&.{ "umount", self.mp });
        rig.gpa.free(out);
        const deadline = clock.monotonicNs() + exit_wait_ns;
        while (self.pid != 0 and alive(self.pid) and clock.monotonicNs() < deadline) sleepMs(20);
        if (self.pid != 0 and alive(self.pid)) return error.DaemonStuck;
        if (self.parent > 1) {
            const parent_deadline = clock.monotonicNs() + 5 * std.time.ns_per_s;
            while (alive(self.parent) and clock.monotonicNs() < parent_deadline) sleepMs(20);
            if (alive(self.parent)) _ = linux.kill(self.parent, .KILL);
        }
        self.pid = 0;
        self.parent = 0;
    }
};

fn pidFromReadyLog(text: []const u8) ?linux.pid_t {
    const at = std.mem.indexOf(u8, text, "ready: ") orelse return null;
    const key = "(pid ";
    const p = std.mem.indexOf(u8, text[at..], key) orelse return null;
    const rest = text[at + p + key.len ..];
    const end = std.mem.indexOfAny(u8, rest, " ;)") orelse return null;
    return std.fmt.parseInt(linux.pid_t, rest[0..end], 10) catch null;
}

fn ppidOf(pid: linux.pid_t) ?linux.pid_t {
    var pb: [64]u8 = undefined;
    var buf: [512]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/proc/{d}/stat", .{pid}) catch return null;
    const text = Io.Dir.cwd().readFile(testing.io, path, &buf) catch return null;
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var it = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    _ = it.next() orelse return null;
    return std.fmt.parseInt(linux.pid_t, it.next() orelse return null, 10) catch null;
}

fn spawnSupervisedMount(rig: *Rig, name: []const u8, meta_uri: []const u8, env: *const std.process.Environ.Map) !SupervisedMount {
    const mp = try std.fmt.allocPrintSentinel(rig.gpa, "{s}/mnt-{s}", .{ rig.root, name }, 0);
    errdefer rig.gpa.free(mp);
    _ = linux.mkdir(mp.ptr, 0o755);
    const log_path = try std.fmt.allocPrintSentinel(rig.gpa, "{s}/{s}.log", .{ rig.root, name }, 0);
    errdefer rig.gpa.free(log_path);
    const log_file = try Io.Dir.cwd().createFile(rig.io, log_path, .{ .truncate = false });
    log_file.close(rig.io);
    const r = try rig.sqzEnv(&.{ "mount", "--daemon", "--supervise", "--log-file", log_path, meta_uri, mp }, env);
    defer rig.freeRun(r);
    if (!r.term.success()) {
        const text = Io.Dir.cwd().readFileAlloc(rig.io, log_path, rig.gpa, .limited(1 << 20)) catch null;
        defer if (text) |t| rig.gpa.free(t);
        std.debug.print("\n--- supervised mount of {s} ({f}) ---\n{s}\n--- log ---\n{s}\n", .{ mp, r.term, r.stderr, text orelse "" });
        return error.MountFailed;
    }
    const deadline = clock.monotonicNs() + ready_wait_ns;
    while (clock.monotonicNs() < deadline) {
        const text = try Io.Dir.cwd().readFileAlloc(rig.io, log_path, rig.gpa, .limited(16 << 20));
        defer rig.gpa.free(text);
        if (std.mem.indexOf(u8, text, "supervisor: watching daemon ") != null) {
            if (pidFromReadyLog(text)) |pid| {
                return .{ .pid = pid, .parent = ppidOf(pid) orelse 0, .mp = mp, .log_path = log_path };
            }
        }
        sleepMs(50);
    }
    const text = Io.Dir.cwd().readFileAlloc(rig.io, log_path, rig.gpa, .limited(1 << 20)) catch null;
    defer if (text) |t| rig.gpa.free(t);
    std.debug.print("\n--- supervised mount of {s} never became ready ---\n{s}\n", .{ mp, text orelse "" });
    if (text) |body| {
        if (pidFromReadyLog(body)) |pid| {
            if (ppidOf(pid)) |parent| {
                if (parent > 1) _ = linux.kill(parent, .KILL);
            }
            _ = linux.kill(pid, .KILL);
        }
    }
    _ = linux.umount2(mp.ptr, linux.MNT.DETACH);
    return error.Timeout;
}

fn readRel(rig: *Rig, mp: []const u8, rel: []const u8) ![]u8 {
    var pb: [linux.PATH_MAX]u8 = undefined;
    const p = try std.fmt.bufPrint(&pb, "{s}/{s}", .{ mp, rel });
    return Io.Dir.cwd().readFileAlloc(rig.io, p, rig.gpa, .limited(1 << 20));
}

fn readAcked(rig: *Rig, mp: []const u8) !u64 {
    const text = readRel(rig, mp, "acked") catch return 0;
    defer rig.gpa.free(text);
    return std.fmt.parseInt(u64, std.mem.trim(u8, text, " \n"), 10) catch 0;
}

fn awaitAckedAbove(rig: *Rig, mp: []const u8, floor: u64, deadline_ns: u64) !u64 {
    const deadline = clock.monotonicNs() + deadline_ns;
    while (true) {
        const n = try readAcked(rig, mp);
        if (n > floor) return n;
        if (clock.monotonicNs() >= deadline) {
            std.debug.print("\n--- acked stayed {d} (wanted above {d}) ---\n", .{ n, floor });
            return error.Timeout;
        }
        sleepMs(200);
    }
}

fn statsAt(rig: *Rig, mp: []const u8) ![]u8 {
    return readRel(rig, mp, ".stats");
}

/// Poll `.stats` until `key` is at least `min`.
fn awaitStatAtLeast(rig: *Rig, mp: []const u8, key: []const u8, min: u64, deadline_ns: u64) ![]u8 {
    const deadline = clock.monotonicNs() + deadline_ns;
    while (true) {
        const text = statsAt(rig, mp) catch |e| {
            if (clock.monotonicNs() >= deadline) return e;
            sleepMs(200);
            continue;
        };
        if (json_scan.number(text, key)) |v| if (v >= min) return text;
        if (clock.monotonicNs() >= deadline) {
            std.debug.print("\n--- {s} never reached {d}: {?d} ---\n", .{ key, min, json_scan.number(text, key) });
            rig.gpa.free(text);
            return error.Timeout;
        }
        rig.gpa.free(text);
        sleepMs(500);
    }
}

fn touchPath(path: [:0]const u8) !void {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return error.TouchFailed;
    _ = linux.close(@intCast(rc));
}

fn printF1Joiner(rig: *Rig, j: usize) void {
    const text = rig.readLog(j) catch return;
    defer rig.gpa.free(text);
    std.debug.print("\n--- F1 J: park {d} listener-moved {d} reclaim {d} reregistered {d} poisoned {d} fenced-log {d} ---\n", .{
        @intFromBool(std.mem.indexOf(u8, text, "appender park: T_self") != null),
        @intFromBool(std.mem.indexOf(u8, text, "the manager's listener moved to") != null),
        @intFromBool(std.mem.indexOf(u8, text, "admitted the reclaim") != null),
        @intFromBool(std.mem.indexOf(u8, text, "re-registered this host") != null),
        @intFromBool(std.mem.indexOf(u8, text, "POISONED") != null),
        @intFromBool(std.mem.indexOf(u8, text, "member-fence beat") != null),
    });
    printLogTailFile(rig, rig.daemons.items[j].log_path, 30);
}

fn printLogTailFile(rig: *Rig, path: []const u8, n: usize) void {
    const text = Io.Dir.cwd().readFileAlloc(rig.io, path, rig.gpa, .limited(16 << 20)) catch return;
    defer rig.gpa.free(text);
    var start = text.len;
    var lines: usize = 0;
    while (start > 0 and lines <= n) : (start -= 1) {
        if (text[start - 1] == '\n') lines += 1;
    }
    std.debug.print("--- the last {d} lines of {s} ---\n{s}\n", .{ n, path, text[start..] });
}

/// Lines that name the page check, the park, or the reclaim. The rig deletes
/// its directory on the way out, so a miss has to print before the expect.
fn printLogNeedles(rig: *Rig, path: []const u8) void {
    const text = Io.Dir.cwd().readFileAlloc(rig.io, path, rig.gpa, .limited(16 << 20)) catch return;
    defer rig.gpa.free(text);
    const needles = [_][]const u8{
        "appender 0",
        "superseded",
        "unreadable",
        "FAILED",
        "fail-stop",
        "re-registered",
        "admitted the reclaim",
        "appender park",
        "fence debt",
        "preempt-all",
        "listener moved",
        "POISONED",
        "member-fence",
        "succession",
        "refusing",
        "latching",
        "link was lost",
        "re-points",
        "under key",
        "T_self",
        "withdrawn",
        "TRIPWIRE",
        "poisoning",
        "got no reply",
        "slot leases",
        "released by appender",
        "REASSERT_HOLD",
        "ring grew",
        "GrowRing",
    };
    std.debug.print("--- needles in {s} ---\n", .{path});
    var line_start: usize = 0;
    var shown: usize = 0;
    while (line_start < text.len and shown < 160) {
        const rest = text[line_start..];
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len;
        const line = rest[0..nl];
        for (needles) |n| if (std.mem.indexOf(u8, line, n) != null) {
            std.debug.print("{s}\n", .{line});
            shown += 1;
            break;
        };
        line_start += nl;
        if (line_start < text.len and text[line_start] == '\n') line_start += 1;
    }
    if (shown == 160) std.debug.print("--- needle cap ---\n", .{});
}

fn unlinkPath(path: [:0]const u8) void {
    _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
}

fn printF10Counters(st: []const u8) void {
    std.debug.print("\n--- JA: data_pr_refusals_held {?d}, data_pr_write_refusals {?d}, data_dma_fence_refusals {?d}, data_pr_succession_reregistrations {?d}, pr_stale_sibling_kills {?d}, writer_guard_fenced {?d}, fuse_write_promotions_to_striped {?d}, layout_promoted_block {?d} ---\n", .{
        json_scan.number(st, "data_pr_refusals_held"),
        json_scan.number(st, "data_pr_write_refusals"),
        json_scan.number(st, "data_dma_fence_refusals"),
        json_scan.number(st, "data_pr_succession_reregistrations"),
        json_scan.number(st, "pr_stale_sibling_kills"),
        json_scan.number(st, "writer_guard_fenced"),
        json_scan.number(st, "fuse_write_promotions_to_striped"),
        json_scan.number(st, "layout_promoted_block"),
    });
}

/// One block per file. `acked` advances only after `sync -d` returns.
/// `F10_HOLD` and `F10_STOP` are paths OFF the mount: releasing the hold
/// is not a FUSE unlink (that unlink, issued while the manager was frozen,
/// wedged at meta_backend_start and the supervisor SIGABRTed the daemon).
const f10_writer =
    \\mkdir -p busy
    \\i=0
    \\while [ ! -e "$F10_STOP" ]; do
    \\  if [ -e "$F10_HOLD" ]; then
    \\    sleep 0.05
    \\    continue
    \\  fi
    \\  i=$((i+1))
    \\  if head -c 65536 /dev/zero | tr '\000' A > "busy/f$i" && sync -d "busy/f$i"; then
    \\    echo "$i" > acked
    \\  else
    \\    echo "fail $i" >> fails
    \\    rm -f "busy/f$i"
    \\  fi
    \\  sleep 0.05
    \\done
;

test "nvmet fidelity: pr5 F1 — succession re-registration (decision 0004 §8.2, §4.4, §4.7) — M (host A) manages, J (host C) writes and fsyncs; M is SIGSTOPped past the claim TTL; S (host B) mounts: one preempt-all (writer_guard_preempt_alls 1) removes every other registrant (writer_guard_preempt_all_victims >= 2) and the namespace stays WEAR (rtype 5); S reads J's acked bytes; J's key is back, writer_guard_fenced is 0, and J reads its own bytes; the succession window settles early (writer_guard_succession_early_settles 1); S's admission pays the fence debt (data_pr_debt_preempts >= 1) and the reconcile after the window settles preempts nothing else (data_pr_reconcile_preempts 0)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport = rig.hostTransport(.loop);
    const set = try symmetricSet(rig, "f1", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, 0, ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    const m = try rig.spawnMount("f1-m", set.metaUri(), null, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMount("f1-j", meta_uri_c, ident_c, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, j, "mkdir dj && echo j > dj/j && sync -d dj/j"));
    try rig.signal(m, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    const s = try rig.spawnMount("f1-s", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    {
        const seen = try rig.onMount(s, "cat dj/j");
        defer gpa.free(seen);
        try testing.expectEqualStrings("j\n", seen);
    }
    const rr = try rig.resvReportJson(cm.dev());
    defer gpa.free(rr);
    const ss = try rig.stats(s);
    defer gpa.free(ss);
    std.debug.print("\n--- F1 after S binds: rtype {?d} regctl {?d}; writer_guard_preempts {?d} writer_guard_preempt_alls {?d} writer_guard_preempt_all_victims {?d}; identity_failures {?d} identity_unreadable {?d} fenced {?d} ---\n", .{
        json_scan.number(rr, "rtype"),
        json_scan.number(rr, "regctl"),
        json_scan.number(ss, "writer_guard_preempts"),
        json_scan.number(ss, "writer_guard_preempt_alls"),
        json_scan.number(ss, "writer_guard_preempt_all_victims"),
        json_scan.number(ss, "writer_guard_identity_failures"),
        json_scan.number(ss, "writer_guard_identity_unreadable_beats"),
        json_scan.number(ss, "writer_guard_fenced"),
    });
    try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
    try testing.expectEqual(@as(u64, 1), try statNumber(ss, "writer_guard_preempt_alls"));
    try testing.expect(try statNumber(ss, "writer_guard_preempt_all_victims") >= 2);
    // J's bytes come back through the successor's token plane. `timeout`
    // bounds a channel that stayed on M's frozen socket (the move gate
    // would otherwise sit for its full deadline, then answer EIO).
    const seen = rig.onMount(j, "timeout 70 cat dj/j") catch |e| {
        printF1Joiner(rig, j);
        return e;
    };
    defer gpa.free(seen);
    if (!std.mem.eql(u8, seen, "j\n")) {
        printF1Joiner(rig, j);
        std.debug.print("\n--- J read {s} ---\n", .{seen});
        return error.JBytesLost;
    }
    const js = try rig.stats(j);
    defer gpa.free(js);
    try testing.expectEqual(@as(u64, 0), try statNumber(js, "writer_guard_fenced"));
    // J's cat can be served from its page cache while the reclaim is still
    // in flight. Membership cadence is 5 s; wait for the unpark, don't
    // sample it.
    const back_deadline = clock.monotonicNs() + 12 * std.time.ns_per_s;
    var parked = try statNumber(js, "appender_parked");
    while (parked != 0 and clock.monotonicNs() < back_deadline) {
        sleepMs(200);
        const again = try rig.stats(j);
        defer gpa.free(again);
        parked = try statNumber(again, "appender_parked");
    }
    if (parked != 0) {
        std.debug.print("\n--- F1 J still parked: identity_failures {?d} unreadable {?d} fenced {?d}; S identity_failures {?d} unreadable {?d} ---\n", .{
            json_scan.number(js, "writer_guard_identity_failures"),
            json_scan.number(js, "writer_guard_identity_unreadable_beats"),
            json_scan.number(js, "writer_guard_fenced"),
            json_scan.number(ss, "writer_guard_identity_failures"),
            json_scan.number(ss, "writer_guard_identity_unreadable_beats"),
        });
        printF1Joiner(rig, j);
        printLogNeedles(rig, rig.daemons.items[j].log_path);
        printLogNeedles(rig, rig.daemons.items[s].log_path);
        printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
    }
    try testing.expectEqual(@as(u64, 0), parked);
    const key_j = try statString(rig, j, "pr_key");
    defer gpa.free(key_j);
    const rr_j = try rig.resvReportJson(cm.dev());
    defer gpa.free(rr_j);
    if (std.mem.indexOf(u8, rr_j, key_j) == null) {
        printF1Joiner(rig, j);
        std.debug.print("\n--- J's key {s} is absent from the report (regctl {?d}) ---\n{s}\n", .{ key_j, json_scan.number(rr_j, "regctl"), rr_j });
        return error.JKeyAbsent;
    }
    // The membership cadence is 5 s. J is back before this poll; the next
    // tick settles the window.
    const settle_deadline = clock.monotonicNs() + 12 * std.time.ns_per_s;
    var early: u64 = 0;
    while (true) {
        const st = try rig.stats(s);
        early = json_scan.number(st, "writer_guard_succession_early_settles") orelse 0;
        const settled = json_scan.number(st, "writer_guard_succession_settles") orelse 0;
        if (early >= 1 and settled >= 1) {
            gpa.free(st);
            break;
        }
        if (clock.monotonicNs() >= settle_deadline) {
            std.debug.print("\n--- F1: succession window did not settle early (early {d}, settles {d}, grace remaining {?d}, members {?d}, J key {s}) ---\n", .{ early, settled, json_scan.number(st, "membership_grace_remaining_ms"), json_scan.number(st, "membership_members"), key_j });
            gpa.free(st);
            printLogTailFile(rig, rig.daemons.items[s].log_path, 50);
            return error.NoEarlySettle;
        }
        gpa.free(st);
        sleepMs(200);
    }
    const dst = try rig.stats(s);
    defer gpa.free(dst);
    const debt = json_scan.number(dst, "data_pr_debt_preempts") orelse 0;
    const reconciled = json_scan.number(dst, "data_pr_reconcile_preempts") orelse 0;
    std.debug.print("\n--- F1 debt: data_pr_debt_preempts {d}, data_pr_reconcile_preempts {d} ---\n", .{ debt, reconciled });
    if (debt < 1 or reconciled != 0) printLogTailFile(rig, rig.daemons.items[s].log_path, 50);
    try testing.expect(debt >= 1);
    try testing.expectEqual(@as(u64, 0), reconciled);
    try rig.umount(j);
    try rig.kill9(m);
    try rig.umount(s);
    const bound = try bindDataForFsck(rig, &set, transport);
    defer if (bound) {
        var stored_buf: [64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0)) |stored_z| {
            _ = linux.umount2(stored_z.ptr, linux.MNT.DETACH);
        } else |_| {}
    };
    const fsck = try rig.sqz(&.{ "fsck", "--offline", "--scrub", set.metaUri() });
    defer rig.freeRun(fsck);
    if (!fsck.term.success() or std.mem.indexOf(u8, fsck.stdout, "findings: 0 (clean)") == null) {
        std.debug.print("\n--- fsck --offline --scrub ({f}) ---\n{s}\n--- stderr ---\n{s}\n", .{ fsck.term, fsck.stdout, fsck.stderr });
        return error.FsckNotClean;
    }
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F5 — a lapse inside the succession window (decision 0004 §8.2, §4.9) — tcp: M (host A) manages, J (host C) writes and fsyncs; J is SIGSTOPped, then M past the claim TTL; S (host B) mounts and preempts-all once; J, still stopped, has no lapse re-registration; both subsystems are wiped and restored (the namespace is unreserved, nvmet keeps no PTPL) before J is continued; J re-registers through the lapse path (meta_pr_lapse_reregistrations >= 1); S's re-acquire is not a second preempt-all (writer_guard_preempt_alls stays 1, grace 600 s); the window settles and the data reconcile runs once" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .tcp;
    const ports = try rig.servicePorts(transport);
    const set = try symmetricSet(rig, "f5", transport, ports);
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, ports[0], ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, ports[0], ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    const m = try rig.spawnMount("f5-m", set.metaUri(), null, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMount("f5-j", meta_uri_c, ident_c, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, j, "mkdir dj && echo j > dj/j && sync -d dj/j"));
    // Stopped before S binds, so the succession re-registration cannot land
    // before the target restart. Stats of a stopped daemon would block.
    try rig.signal(j, .STOP);
    try rig.signal(m, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    var env_s = try rig.envWith(ident_b);
    defer env_s.deinit();
    try env_s.put("SQUEEZEFS_TEST_LAPSE_GRACE_S", "600");
    const s = try rig.spawnMountEnv("f5-s", meta_uri_b, &env_s, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    {
        const ss = try rig.stats(s);
        defer gpa.free(ss);
        try testing.expectEqual(@as(u64, 1), try statNumber(ss, "writer_guard_preempt_alls"));
    }
    {
        const jlog = try rig.readLog(j);
        defer gpa.free(jlog);
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, jlog, "after the lapse"));
    }
    try restartSubsystems(rig, &.{ set.meta_nqn, set.data_nqn });
    {
        const deadline = clock.monotonicNs() + 15 * std.time.ns_per_s;
        while (true) {
            if (rig.resvReportJson(cm.dev())) |rr| {
                const rtype = json_scan.number(rr, "rtype") orelse 0;
                if (rtype == 0) {
                    gpa.free(rr);
                    break;
                }
                if (clock.monotonicNs() >= deadline) {
                    std.debug.print("\n--- F5 namespace not unreserved after the restart: {s} ---\n", .{rr});
                    gpa.free(rr);
                    return error.NamespaceReserved;
                }
                gpa.free(rr);
            } else |e| {
                if (clock.monotonicNs() >= deadline) {
                    std.debug.print("\n--- F5 reservation report unread after the restart: {s} ---\n", .{@errorName(e)});
                    return e;
                }
            }
            sleepMs(200);
        }
    }
    try rig.signal(j, .CONT);
    const deadline = clock.monotonicNs() + g2_wait_ns;
    var lapses: u64 = 0;
    var settles: u64 = 0;
    var preempts: u64 = 0;
    var reconciles: usize = 0;
    while (true) {
        if (rig.stats(j)) |sj| {
            lapses = json_scan.number(sj, "meta_pr_lapse_reregistrations") orelse 0;
            gpa.free(sj);
        } else |_| {}
        if (rig.stats(s)) |ss| {
            settles = json_scan.number(ss, "writer_guard_succession_settles") orelse 0;
            preempts = json_scan.number(ss, "writer_guard_preempt_alls") orelse 0;
            gpa.free(ss);
        } else |_| {}
        if (rig.readLog(s)) |slog| {
            reconciles = std.mem.count(u8, slog, "succession reconcile over");
            gpa.free(slog);
        } else |_| {}
        if (lapses >= 1 and settles >= 1 and preempts == 1 and reconciles == 1) break;
        if (clock.monotonicNs() >= deadline) {
            std.debug.print("\n--- F5: lapse rereg {d}, preempt_alls {d}, settles {d}, reconcile lines {d} ---\n", .{ lapses, preempts, settles, reconciles });
            printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
            printLogTailFile(rig, rig.daemons.items[j].log_path, 40);
            return error.LapseWindow;
        }
        sleepMs(200);
    }
    std.debug.print("\n--- F5: lapse rereg {d}, preempt_alls {d}, settles {d}, reconcile lines {d} ---\n", .{ lapses, preempts, settles, reconciles });
    try rig.kill9(m);
    try rig.umount(j);
    try rig.umount(s);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F6 — two metadata volumes (decision 0004 §8.2) — tcp, twoMetaSet: M (host B) manages both, J (host C) joins both and spreads directories over them; M is SIGSTOPped past the claim TTL; S (host A) preempts-all on both namespaces (writer_guard_preempt_alls 2, victims >= 4); J re-registers once on each volume; a write issued into the window lands, and only once both succession lines are in J's log" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const set = try twoMetaSet(rig, "f6", data_fence_volume);
    var cm_b: [2]Connected = undefined;
    var ub: [160]u8 = undefined;
    const meta_uri_b = try set.connectHost(rig, ident_b, &cm_b, &ub);
    var cm_c: [2]Connected = undefined;
    var uc: [160]u8 = undefined;
    const meta_uri_c = try set.connectHost(rig, ident_c, &cm_c, &uc);
    // The format connect is already host A. A second connect is EALREADY.
    const m = try rig.spawnMount("f6-m", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMount("f6-j", meta_uri_c, ident_c, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, j, "for d in d0 d1 d2 d3; do mkdir $d && echo j > $d/j; done && sync -f ."));
    {
        const sj = try rig.stats(j);
        defer gpa.free(sj);
        try testing.expect(try statNumber(sj, "routing_dir_place_remote") >= 1);
    }
    _ = linux.kill(rig.daemons.items[m].pid, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    const s = try rig.spawnMount("f6-s", set.metaUri(), null, &.{});
    const ss = try rig.awaitStat(s, "writer_guard_preempt_alls", 2, g2_wait_ns);
    defer gpa.free(ss);
    try testing.expect(try statNumber(ss, "writer_guard_preempt_all_victims") >= 4);
    // The write is the held window. It returns only after both volumes
    // have re-registered (C2: live on every joined volume).
    if (!try scriptSucceeds(rig, j, "echo x > d0/z && sync -d d0/z && cat d0/j")) {
        printLogNeedles(rig, rig.daemons.items[j].log_path);
        printLogNeedles(rig, rig.daemons.items[s].log_path);
        return error.HeldWrite;
    }
    const jlog = try rig.readLog(j);
    defer gpa.free(jlog);
    const lines = std.mem.count(u8, jlog, "after a succession");
    var paths: [2][]const u8 = .{ "", "" };
    var npaths: usize = 0;
    var rest = jlog;
    while (std.mem.indexOf(u8, rest, "after a succession")) |at| {
        const line = rest[0..at];
        const mark = std.mem.lastIndexOf(u8, line, "meta volume ") orelse break;
        const tail = line[mark + "meta volume ".len ..];
        const path = tail[0 .. std.mem.indexOfAny(u8, tail, ": ") orelse tail.len];
        if (npaths < paths.len) {
            paths[npaths] = path;
            npaths += 1;
        }
        rest = rest[at + "after a succession".len ..];
    }
    std.debug.print("\n--- F6: preempt_alls {d}, victims {d}, succession lines {d}, paths {d} ---\n", .{
        try statNumber(ss, "writer_guard_preempt_alls"),
        try statNumber(ss, "writer_guard_preempt_all_victims"),
        lines,
        npaths,
    });
    try testing.expectEqual(@as(usize, 2), lines);
    try testing.expectEqual(@as(usize, 2), npaths);
    try testing.expect(!std.mem.eql(u8, paths[0], paths[1]));
    const sj = try rig.stats(j);
    defer gpa.free(sj);
    try testing.expectEqual(@as(u64, 0), try statNumber(sj, "writer_guard_fenced"));
    try rig.kill9(m);
    try rig.umount(j);
    try rig.umount(s);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    for (0..2) |v| {
        try rig.disconnect(&cm_b[v]);
        try rig.disconnect(&cm_c[v]);
        try rig.disconnect(&set.cm[v]);
    }
    try rig.unshare(set.data_nqn);
    for (set.meta_nqn) |nqn| try rig.unshare(nqn);
    try expectNoResidue(rig, set.data_nqn);
    for (set.meta_nqn) |nqn| try expectNoResidue(rig, nqn);
}

/// Host C's writes on its metadata namespace, staggered so the preempt-all's
/// pre-kill window admits one whose 50 ms timer starts after the ioctl
/// (decision 0004 §8.2 F7a, A7). Offsets sit at the end of the volume: a
/// fresh format's live nodes are at the front of the heap.
/// `metaWriteFlood` for a joiner on a GUEST (the cross-host rig): 32
/// threads of 4 KiB O_DIRECT `pwrite`s at the flood's offsets — the GIL
/// drops around the syscall, so ~32 writes stay in flight — `FLOODING`
/// once every thread runs and `REFUSED <errno>` at the first EIO/EBADE
/// into argv[3] (a file under the shared directory, read here at once);
/// argv[4] appearing stops it. argv[1] the device, argv[2] the base offset.
const f7a_guest_flood =
    \\import os, sys, threading, mmap
    \\dev, base, out, stop = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
    \\fd = os.open(dev, os.O_WRONLY | os.O_DIRECT)
    \\buf = mmap.mmap(-1, 4096)
    \\lock = threading.Lock()
    \\state = {"refused": False}
    \\def note(line):
    \\    with lock:
    \\        with open(out, "a") as f:
    \\            f.write(line + "\n")
    \\def w(i):
    \\    while not os.path.exists(stop):
    \\        try:
    \\            os.pwrite(fd, buf, base + i * 4096)
    \\        except OSError as e:
    \\            with lock:
    \\                first = not state["refused"]
    \\                state["refused"] = True
    \\            if first:
    \\                alive = sum(1 for t in ths if t.is_alive()) - 1
    \\                note("REFUSED %d %d" % (e.errno, alive))
    \\            return
    \\ths = [threading.Thread(target=w, args=(i,)) for i in range(32)]
    \\for t in ths: t.start()
    \\note("FLOODING")
    \\for t in ths: t.join()
;

const FloodCtl = struct {
    stop: std.atomic.Value(bool) = .init(false),
    /// Set once the pipeline is full, just before the preempt-all is released.
    arm: std.atomic.Value(bool) = .init(false),
    /// A write completed EIO or EBADE after `arm` (the drain is refusing new commands).
    refused: std.atomic.Value(bool) = .init(false),
    /// EBADE specifically: the host is unregistered (P9a), not the kill-to-unregister instant.
    ebade: std.atomic.Value(bool) = .init(false),
    submitted: std.atomic.Value(u32) = .init(0),
    /// The flood's OWN writes still outstanding when its first refusal
    /// completed (the others in flight beside the refused one): the drain
    /// window judged from inside — the rig's poll then a sysfs read trailed
    /// the 60 ms window under load (2 of 2 gates, 2026-12-04, with the Y
    /// guests running) and read 0.
    inflight_at_refusal: std.atomic.Value(u32) = .init(0),
};

fn metaWriteFlood(ctl: *FloodCtl, path: [:0]const u8) void {
    const rc = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .DIRECT = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var ring = linux.IoUring.init(64, 0) catch return;
    defer ring.deinit();
    var bufs: [32][4096]u8 align(4096) = undefined;
    for (&bufs) |*b| @memset(b, 0);
    var cqes: [32]linux.io_uring_cqe = undefined;
    var free_mask: u32 = 0xFFFF_FFFF;
    var inflight: u32 = 0;
    const base = meta_len - 32 * 4096;
    const eio = -@as(i32, @backingInt(linux.E.IO));
    const ebade = -@as(i32, @backingInt(linux.E.BADE));
    while (!ctl.stop.load(.acquire) or inflight != 0) {
        const stopping = ctl.stop.load(.acquire);
        const armed = ctl.arm.load(.acquire);
        if (!stopping and free_mask != 0) {
            if (ring.get_sqe()) |sqe| {
                const bit = @ctz(free_mask);
                free_mask &= ~(@as(u32, 1) << @as(u5, @truncate(bit)));
                sqe.prep_write(fd, &bufs[bit], base + @as(u64, bit) * 4096);
                sqe.user_data = bit;
                inflight += 1;
                ctl.submitted.store(ctl.submitted.load(.monotonic) + 1, .monotonic);
                _ = ring.submit() catch {};
            } else |_| {}
        }
        const wait: u32 = if (free_mask == 0 or stopping) 1 else 0;
        // Before the preempt, a millisecond apart so completions stay
        // staggered. Once armed, submit the instant a slot frees.
        if (wait == 0 and !armed) sleepMs(1);
        const n = ring.copy_cqes(&cqes, wait) catch break;
        for (cqes[0..n]) |cqe| {
            if (cqe.user_data < 32) free_mask |= @as(u32, 1) << @as(u5, @intCast(cqe.user_data));
            inflight -|= 1;
            if (armed and cqe.res == ebade) ctl.ebade.store(true, .release);
            if (armed and (cqe.res == eio or cqe.res == ebade) and !ctl.refused.load(.acquire)) {
                ctl.inflight_at_refusal.store(inflight, .release);
                ctl.refused.store(true, .release);
            }
        }
    }
    var spins: u32 = 0;
    while (inflight != 0 and spins < 32) : (spins += 1) {
        const n = ring.copy_cqes(&cqes, 1) catch break;
        if (n == 0) break;
        for (cqes[0..n]) |cqe| {
            if (cqe.user_data < 32) free_mask |= @as(u32, 1) << @as(u5, @intCast(cqe.user_data));
            inflight -|= 1;
        }
    }
}

test "nvmet fidelity: pr5 F7a — a joiner's node read during a preempt-all drain (decision 0004 §8.2) — null_blk metadata completes in 60 ms; J's controller has a write in flight when S preempts-all and J reads an evicted xattr node; the read returns, meta_pr_drain_barriers and meta_pr_read_retries_after_drain are at least 1, and writer_guard_preempt_all_ns is at least 50 ms" {
    const gpa = testing.allocator;
    var nb_slot: ?storage.NullBlk = null;
    defer if (nb_slot) |*nb| nb.destroy();
    const rig = try venue(gpa, testing.io);
    defer rig.deinit();
    if (!nullBlkReady(rig)) return testkit.skip(@src(), .no_kernel_feature, "null_blk (its configfs) — F7a's metadata backend");
    var name_buf: [32]u8 = undefined;
    const dev_name = std.fmt.bufPrint(&name_buf, "sqzf7a{d}", .{rig.pid}) catch unreachable;
    // The timed ioctl starts while a write is already in flight (one 50 ms
    // run: 49.5 ms). Join on this device serves in ~7 s against a 10 s reply
    // bound, so 80 ms misses the bound and 60 ms still joins.
    nb_slot = try storage.NullBlk.create(dev_name, meta_len >> 20, 60_000_000); // completion_nsec
    var devb: [48]u8 = undefined;
    const backing = nb_slot.?.devPath(&devb);
    const mount_wait_ns: u64 = 180 * std.time.ns_per_s;
    const ports = try rig.servicePorts(.tcp);
    const meta_nqn = try rig.shareWith("f7ameta", backing, null, .tcp, ports[0]);
    const data_nqn = try rig.share("f7adata", data_fence_volume, .tcp, ports[1]);
    const cm = try rig.connect(meta_nqn, .tcp, ports[0], null, &.{});
    const cd = try rig.connect(data_nqn, .tcp, ports[1], null, &.{});
    var mu: [64]u8 = undefined;
    const meta_uri = try std.fmt.bufPrint(&mu, "sqmeta://{s}", .{cm.dev()});
    var du: [64]u8 = undefined;
    const data_uri = try std.fmt.bufPrint(&du, "sqdata://{s}", .{cd.dev()});
    // Default 256 KiB nodes: a 1 MiB node on this device outruns the 10 s join reply.
    const fmt_out = try rig.sqzOk(&.{ "format", meta_uri, data_uri });
    defer gpa.free(fmt_out);
    try testing.expect(std.mem.indexOf(u8, fmt_out, "data volumes 1") != null);
    try rig.setDataEndpoint(meta_uri, .tcp, ports[1], data_nqn);
    try rig.disconnect(&cd);

    const m = try rig.spawnMount("f7a-m", meta_uri, null, &.{});
    try rig.awaitLog(m, "ready: ", mount_wait_ns);
    const cm_c = try rig.connect(meta_nqn, .tcp, ports[0], ident_c, &.{});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    // Membership T_owner stays above the claim wait: the on-disk claim TTL is
    // unchanged, so S can still take over, and J does not park at T_self first.
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    // 1 MiB cannot hold the fill. 4 MiB sometimes did, under a loaded venue,
    // so the later getxattr hit and the drain barrier never moved.
    try env_j.put("SQUEEZEFS_META_NODE_CACHE_MB", "1");
    try env_j.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", "600000");
    // Budget evictions still left mine/t's clean leaf cached about one run
    // in three, so the drain getxattr never reached the device and the
    // barrier counters stayed 0: the drain read evicts every clean leaf
    // first. The fill's setxattrs are untouched.
    try env_j.put("SQUEEZEFS_TEST_EVICT_CLEAN_NODES_ON_GETXATTR", "1");
    const j = try rig.spawnMountEnv("f7a-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", mount_wait_ns);
    try rig.awaitLog(j, "test seam: SQUEEZEFS_TEST_EVICT_CLEAN_NODES_ON_GETXATTR", mount_wait_ns);
    // 60 KiB xattrs spill into leaves. The second batch's publish evicts the
    // first batch's clean leaf, and getxattr re-reads it.
    //
    // The four files the drain reads (`f7a_reader`: mine/t, u, v, w) carry
    // twelve such xattrs, 720 KiB: on a forest every mint slot is its own
    // tree with a PINNED root, and the rotor spreads these files over ~60
    // slots, so a file's slot tree is a single root-leaf — 3–4 values,
    // pinned, never evicted, every read a RAM hit (65 mapped nodes, 65
    // pinned, the seam's clock empty). Overflowing the two trees puts
    // `user.p` in a leaf under an interior root, which the seam evicts.
    const fill =
        \\mkdir -p mine && python3 -c '
        \\import os
        \\blob = b"x"*60000
        \\def put(p):
        \\    fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o644)
        \\    os.close(fd)
        \\    os.setxattr(p, "user.p", blob)
        \\for p in ("mine/t", "mine/u", "mine/v", "mine/w"):
        \\    put(p)
        \\    for i in range(11):
        \\        os.setxattr(p, "user.f%d" % i, blob)
        \\for i in range(40):
        \\    put("mine/f%d" % i)
        \\' && sync -f mine && python3 -c '
        \\import os
        \\blob = b"x"*60000
        \\for i in range(8):
        \\    p = "mine/g%d" % i
        \\    fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o644)
        \\    os.close(fd)
        \\    os.setxattr(p, "user.p", blob)
        \\' && sync -f mine
    ;
    const filled = try rig.shOn(j, fill);
    defer rig.freeRun(filled);
    if (!filled.term.success()) {
        std.debug.print("\n--- F7a fill failed ({f}) ---\n{s}\n{s}\n", .{ filled.term, filled.stdout, filled.stderr });
        printLogTailFile(rig, rig.daemons.items[j].log_path, 40);
        return error.FillFailed;
    }
    const pre = try rig.stats(j);
    defer gpa.free(pre);
    var evicted = try statNumber(pre, "meta_kv_node_cache_evictions");
    // A loaded venue can still be flushing the first batch, so those
    // nodes are dirty and the sweep skips them. One eviction can also be
    // a later leaf, leaving mine/t cached. One more clean wave always.
    const more =
        \\python3 -c '
        \\import os
        \\blob = b"x"*60000
        \\for i in range(40, 80):
        \\    p = "mine/e%d" % i
        \\    fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o644)
        \\    os.close(fd)
        \\    os.setxattr(p, "user.p", blob)
        \\' && sync -f mine
    ;
    const again = try rig.shOn(j, more);
    defer rig.freeRun(again);
    if (!again.term.success()) {
        std.debug.print("\n--- F7a second fill failed ({f}) ---\n{s}\n{s}\n", .{ again.term, again.stdout, again.stderr });
        return error.FillFailed;
    }
    const pre2 = try rig.stats(j);
    defer gpa.free(pre2);
    evicted = try statNumber(pre2, "meta_kv_node_cache_evictions");
    std.debug.print("\n--- F7a fill: node-cache evictions {d} ---\n", .{evicted});
    if (evicted == 0) {
        printLogTailFile(rig, rig.daemons.items[j].log_path, 40);
        return error.NodeNotEvicted;
    }
    // The drain reader opens mine/t now, while M is alive (see `f7a_reader`).
    var ready_buf: [linux.PATH_MAX]u8 = undefined;
    const ready = try std.fmt.bufPrintSentinel(&ready_buf, "{s}/f7a-ready", .{rig.root}, 0);
    var go_buf: [linux.PATH_MAX]u8 = undefined;
    const go = try std.fmt.bufPrintSentinel(&go_buf, "{s}/f7a-go.fifo", .{rig.root}, 0);
    // The reader, its ready file and its go FIFO live on J's host.
    const host_j = rig.daemons.items[j].host;
    try rig.mkfifoFor(ident_c, go);
    var renv = try rig.envWithKnob("F7A_READY", ready);
    defer renv.deinit();
    try renv.put("F7A_GO", go);
    var reader = try rig.spawnOn(host_j, &.{ "python3", "-c", f7a_reader }, &renv, rig.daemons.items[j].mp);
    var reader_done = false;
    defer if (!reader_done) {
        if (reader.id) |pid| _ = linux.kill(pid, .KILL);
        _ = reader.wait(rig.io) catch {};
    };
    const ready_deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
    while (!rig.existsOn(host_j, ready)) {
        if (reader.id) |pid| if (!alive(pid)) {
            printLogTailFile(rig, rig.daemons.items[j].log_path, 40);
            return error.ReaderDiedBeforeReady;
        };
        if (clock.monotonicNs() >= ready_deadline) {
            printLogTailFile(rig, rig.daemons.items[j].log_path, 60);
            return error.ReaderNotReady;
        }
        sleepMs(20);
    }
    try rig.signal(m, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);

    const cm_b = try rig.connect(meta_nqn, .tcp, ports[0], ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var fb: [linux.PATH_MAX]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/f7a-preempt.fifo", .{rig.root}, 0);
    try rig.mkfifoFor(ident_b, fifo);
    var env_s = try rig.envWith(ident_b);
    defer env_s.deinit();
    try env_s.put("SQUEEZEFS_TEST_PREEMPT_ALL_HOLD", fifo);

    var flood: FloodCtl = .{};
    var flood_thread: ?std.Thread = null;
    var flood_joined = false;
    // J on a guest (the cross-host rig): the flood is a python writer there
    // (`f7a_guest_flood`), its markers in a file under the shared directory
    // this process reads at once, its stop a file there too.
    var flood_proc: ?std.process.Child = null;
    var flood_out_buf: [linux.PATH_MAX]u8 = undefined;
    var flood_stop_buf: [linux.PATH_MAX]u8 = undefined;
    const flood_out: [:0]const u8 = if (rig.hosts) |h| try std.fmt.bufPrintSentinel(&flood_out_buf, "{s}/f7a-flood.out", .{h.share_dir}, 0) else "";
    const flood_stop: [:0]const u8 = if (rig.hosts) |h| try std.fmt.bufPrintSentinel(&flood_stop_buf, "{s}/f7a-flood.stop", .{h.share_dir}, 0) else "";
    defer if (!flood_joined) {
        if (flood_thread) |t| {
            flood.stop.store(true, .release);
            t.join();
        }
        if (flood_proc) |*fp| {
            touchPath(flood_stop) catch {};
            _ = fp.wait(rig.io) catch {};
        }
    };

    const s = try rig.spawnMountEnv("f7a-s", meta_uri_b, &env_s, &.{});
    errdefer {
        printLogTailFile(rig, rig.daemons.items[j].log_path, 40);
        printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
    }
    try rig.awaitLog(s, "SQUEEZEFS_TEST_PREEMPT_ALL_HOLD — the preempt-all parks", mount_wait_ns);

    var devz: [linux.PATH_MAX]u8 = undefined;
    const zpath = try std.fmt.bufPrintSentinel(&devz, "{s}", .{cm_c.dev()}, 0);
    switch (host_j) {
        .local => flood_thread = try std.Thread.spawn(.{}, metaWriteFlood, .{ &flood, zpath }),
        .guest => {
            var base_buf: [24]u8 = undefined;
            flood_proc = try rig.spawnOn(host_j, &.{ "python3", "-c", f7a_guest_flood, zpath, try std.fmt.bufPrint(&base_buf, "{d}", .{meta_len - 32 * 4096}), flood_out, flood_stop }, &rig.env, rig.root);
        },
    }
    const wr_deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
    while (true) {
        const queued = if (host_j == .local) flood.submitted.load(.monotonic) >= 32 else fileHas(rig, flood_out, "FLOODING");
        const in_flight = if (nb_slot) |*nb| (nb.inflightWrites() orelse 0) > 0 else false;
        if (queued and in_flight) break;
        if (clock.monotonicNs() >= wr_deadline) {
            std.debug.print("\n--- F7a: submitted {d}, inflight never held ---\n", .{flood.submitted.load(.monotonic)});
            return error.NoInflightWrite;
        }
        sleepMs(1);
    }
    flood.arm.store(true, .release);
    // The fd is already open. The reader's storm starts now, before the
    // preempt-all is released, so reads are in flight across the whole
    // ~60 ms drain whatever the venue's load (see `f7a_reader`).
    if (reader.id) |pid| if (!alive(pid)) {
        const dead = try reader.wait(rig.io);
        reader_done = true;
        std.debug.print("\n--- F7a: reader died before the drain read ({f}) ---\n", .{dead});
        return error.ReadSurfaced;
    };
    try rig.releaseFifoFor(ident_c, go, 5 * std.time.ns_per_s);
    try rig.releaseFifoFor(ident_b, fifo, 10 * std.time.ns_per_s);
    const refuse_deadline = clock.monotonicNs() + 5 * std.time.ns_per_s;
    while (if (host_j == .local) !flood.refused.load(.acquire) else !fileHas(rig, flood_out, "REFUSED")) {
        if (clock.monotonicNs() >= refuse_deadline) return error.DrainRefusedNeverSeen;
        sleepMs(1);
    }
    // The window from inside the flood (its writes outstanding at its first
    // refusal); null_blk's count now is the view from outside, informative.
    const nb_now = if (nb_slot) |*nb| nb.inflightWrites() orelse 0 else 0;
    const still: u64 = switch (host_j) {
        .local => flood.inflight_at_refusal.load(.acquire),
        .guest => fileNumberAfter(rig, flood_out, "REFUSED ", 1) orelse 0,
    };
    std.debug.print("\n--- F7a: drain refusal, the flood's writes in flight at it {d} (null_blk now {d}) ---\n", .{ still, nb_now });
    if (still == 0) return error.DrainWindowMissed;
    const reader_deadline = clock.monotonicNs() + 60 * std.time.ns_per_s;
    var reader_finished = false;
    while (clock.monotonicNs() < reader_deadline) {
        if (reader.id) |pid| if (!alive(pid)) {
            reader_finished = true;
            break;
        };
        sleepMs(50);
    }
    flood.stop.store(true, .release);
    if (flood_thread) |t| t.join();
    if (flood_proc) |*fp| {
        try touchPath(flood_stop);
        _ = try fp.wait(rig.io);
    }
    flood_joined = true;
    if (!reader_finished) return error.ReadSurfaced;
    const read_term = try reader.wait(rig.io);
    reader_done = true;
    const read_ok = read_term.success();

    try rig.awaitLog(s, "ready: ", mount_wait_ns);
    const sj = try rig.stats(j);
    defer gpa.free(sj);
    const ss = try rig.stats(s);
    defer gpa.free(ss);
    const barriers = try statNumber(sj, "meta_pr_drain_barriers");
    const retries = try statNumber(sj, "meta_pr_read_retries_after_drain");
    const preempt_ns = try statNumber(ss, "writer_guard_preempt_all_ns");
    // The node cache's movement since the fill: a storm whose reads never
    // left RAM (an unevictable leaf) shows 0 loads here with the read ok.
    const Delta = struct {
        fn of(after: []const u8, before: []const u8, name: []const u8) !u64 {
            return (statNumber(after, name) catch 0) -| (statNumber(before, name) catch 0);
        }
    };
    std.debug.print("\n--- F7a: preempt_all_ns {d}, barriers {d}, retries {d}, read {s}; since the fill: loads {d}, misses {d}, hits {d}, evictions {d}, divert local {d}, holder {d}, token hits {d} ---\n", .{
        preempt_ns,
        barriers,
        retries,
        if (read_ok) "ok" else "fail",
        try Delta.of(sj, pre2, "meta_kv_node_cache_loads"),
        try Delta.of(sj, pre2, "meta_kv_node_cache_misses"),
        try Delta.of(sj, pre2, "meta_kv_node_cache_hits"),
        try Delta.of(sj, pre2, "meta_kv_node_cache_evictions"),
        try Delta.of(sj, pre2, "dlm_token_local_reads"),
        try Delta.of(sj, pre2, "dlm_token_reader_holder_resolves"),
        try Delta.of(sj, pre2, "dlm_token_hits"),
    });
    if (!read_ok) return error.ReadSurfaced;
    try testing.expect(barriers >= 1);
    try testing.expect(retries >= 1);
    try testing.expect(preempt_ns >= 50 * std.time.ns_per_ms);

    try rig.kill9(m);
    try rig.umount(j);
    try rig.umount(s);
    _ = try rig.disconnectIdentity(data_nqn, ident_a);
    _ = try rig.disconnectIdentity(data_nqn, ident_b);
    _ = try rig.disconnectIdentity(data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

/// The integer after `mark` in a mount line (`T_self 42756 ms`).
fn memberClockMs(text: []const u8, mark: []const u8) ?u64 {
    const at = std.mem.indexOf(u8, text, mark) orelse return null;
    const rest = text[at + mark.len ..];
    const end = std.mem.indexOfScalar(u8, rest, ' ') orelse rest.len;
    return std.fmt.parseInt(u64, rest[0..end], 10) catch null;
}

/// F7a's drain reader: opens `mine/t` while the manager is up, then waits
/// off the mount. A path getxattr after the stop looks `mine` up in the
/// root — and a plain `python3 -c` lists its cwd at startup — and ino 1 is
/// the frozen manager's: either can park at `meta_backend_start` until the
/// successor admits the reclaim, long after the 60 ms drain.
///
/// One read issued after the refusal missed the drain about one loaded
/// gate in five (every miss came with `preempt_all_ns` ≥ 61 ms against
/// 59–60 on a pass: a J read admitted just before the preempt, drained
/// with the writes, and nothing of J's touched the device inside the
/// window). So from the go, before the preempt-all is released, until 1 s
/// later, reads go back to back: each evicts the leaf and takes the
/// device's 60 ms, so one is in flight at every instant of the drain, and
/// the read issued inside it is the barrier and the retry. One stream per
/// leaf — four threads on one fd made 20,077 reads a second with 2
/// evictions: the concurrent holders kept the leaf referenced and the seam
/// could not evict it. One stream per file, four files (four leaves),
/// each started 15 ms after the last: streams started together run in
/// lockstep — every read takes the device's 60 ms, so their submissions
/// cluster once per 60 ms and a ~60 ms drain catches the cluster or
/// misses it (the train, 2026-11-30: two streams, 9 real reads, barriers
/// 0; four streams, 24 reads, barriers 0 one run in three). Staggered,
/// a submission lands every ~15 ms. Every read must return.
const f7a_reader =
    \\import os, sys, threading, time
    \\fds = [os.open(p, os.O_RDONLY) for p in ("mine/t", "mine/u", "mine/v", "mine/w")]
    \\os.close(os.open(os.environ["F7A_READY"], os.O_CREAT | os.O_WRONLY, 0o600))
    \\os.read(os.open(os.environ["F7A_GO"], os.O_RDONLY), 1)
    \\failed, reads = [], [0, 0, 0, 0]
    \\def stream(i):
    \\    time.sleep(i * 0.015)
    \\    end = time.monotonic() + 1.0
    \\    while time.monotonic() < end and not failed:
    \\        try:
    \\            os.getxattr(fds[i], "user.p")
    \\            reads[i] += 1
    \\        except OSError as e:
    \\            failed.append(e)
    \\threads = [threading.Thread(target=stream, args=(i,)) for i in range(4)]
    \\for t in threads: t.start()
    \\for t in threads: t.join()
    \\print(f"--- F7a reader: {reads} reads, failed {failed} ---", file=sys.stderr)
    \\raise SystemExit(1 if failed else 0)
;

/// Opens `mine/t` while the manager is up, then waits off the mount.
/// `fsetxattr` on that fd does not readdir the root (ino 1 is the manager's;
/// a path setxattr after the stop sticks at `meta_backend_start`).
const f7b_writer =
    \\import os
    \\fd = os.open("mine/t", os.O_RDONLY)
    \\os.close(os.open(os.environ["F7B_READY"], os.O_CREAT | os.O_WRONLY, 0o600))
    \\os.read(os.open(os.environ["F7B_GO"], os.O_RDONLY), 1)
    \\os.setxattr(fd, "user.p", b"x")
;

test "nvmet fidelity: pr5 F7b — a joiner's write during a preempt-all drain (decision 0004 §8.2) — null_blk metadata completes in 50 ms; J's write is issued while the drain still has a command in flight and the host is unregistered; the write ends EBADE, is held, re-registered and retried, and writer_guard_fenced stays 0" {
    const gpa = testing.allocator;
    var nb_slot: ?storage.NullBlk = null;
    defer if (nb_slot) |*nb| nb.destroy();
    const rig = try venue(gpa, testing.io);
    defer rig.deinit();
    if (!nullBlkReady(rig)) return testkit.skip(@src(), .no_kernel_feature, "null_blk (its configfs) — F7b's metadata backend");
    var name_buf: [32]u8 = undefined;
    const dev_name = std.fmt.bufPrint(&name_buf, "sqzf7b{d}", .{rig.pid}) catch unreachable;
    nb_slot = try storage.NullBlk.create(dev_name, meta_len >> 20, 50_000_000);
    var devb: [48]u8 = undefined;
    const backing = nb_slot.?.devPath(&devb);
    const mount_wait_ns: u64 = 180 * std.time.ns_per_s;
    const ports = try rig.servicePorts(.tcp);
    const meta_nqn = try rig.shareWith("f7bmeta", backing, null, .tcp, ports[0]);
    const data_nqn = try rig.share("f7bdata", data_fence_volume, .tcp, ports[1]);
    const cm = try rig.connect(meta_nqn, .tcp, ports[0], null, &.{});
    const cd = try rig.connect(data_nqn, .tcp, ports[1], null, &.{});
    var mu: [64]u8 = undefined;
    const meta_uri = try std.fmt.bufPrint(&mu, "sqmeta://{s}", .{cm.dev()});
    var du: [64]u8 = undefined;
    const data_uri = try std.fmt.bufPrint(&du, "sqdata://{s}", .{cd.dev()});
    const fmt_out = try rig.sqzOk(&.{ "format", meta_uri, data_uri });
    defer gpa.free(fmt_out);
    try testing.expect(std.mem.indexOf(u8, fmt_out, "data volumes 1") != null);
    try rig.setDataEndpoint(meta_uri, .tcp, ports[1], data_nqn);
    try rig.disconnect(&cd);

    // J's T_self is the grant's clock, derived by the manager. A knob on J
    // does not move it, and the default (about 43 s) parks J before the
    // claim wait ends, so the write never reaches the drain.
    var env_m = try rig.envWithKnob("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", "600000");
    defer env_m.deinit();
    const m = try rig.spawnMountEnv("f7b-m", meta_uri, &env_m, &.{});
    try rig.awaitLog(m, "T_owner 600000", mount_wait_ns);
    try rig.awaitLog(m, "ready: ", mount_wait_ns);
    const cm_c = try rig.connect(meta_nqn, .tcp, ports[0], ident_c, &.{});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    const j = try rig.spawnMount("f7b-j", meta_uri_c, ident_c, &.{});
    try rig.awaitLog(j, "ready: ", mount_wait_ns);
    const joined = try rig.readLog(j);
    defer gpa.free(joined);
    const t_self = memberClockMs(joined, "T_self ") orelse return error.NoMemberClock;
    if (t_self < 120_000) {
        std.debug.print("\n--- F7b: J T_self {d} ms — the grant is still the default ---\n", .{t_self});
        return error.JoinerClockShort;
    }
    // mine/t is J's. Open it while M is alive: a path setxattr after the
    // stop readdirs ino 1 and never reaches the journal.
    try testing.expect(try scriptSucceeds(rig, j, "mkdir mine && touch mine/t"));
    var ready_buf: [linux.PATH_MAX]u8 = undefined;
    const ready = try std.fmt.bufPrintSentinel(&ready_buf, "{s}/f7b-ready", .{rig.root}, 0);
    var go_buf: [linux.PATH_MAX]u8 = undefined;
    const go = try std.fmt.bufPrintSentinel(&go_buf, "{s}/f7b-go.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, go.ptr, linux.S.IFIFO | 0o600, 0)));
    var wenv = try rig.envWithKnob("F7B_READY", ready);
    defer wenv.deinit();
    try wenv.put("F7B_GO", go);
    var writer = try std.process.spawn(rig.io, .{
        .argv = &.{ "python3", "-c", f7b_writer },
        .cwd = .{ .path = rig.daemons.items[j].mp },
        .environ_map = &wenv,
        .stdin = .ignore,
    });
    var writer_done = false;
    defer if (!writer_done) {
        if (writer.id) |pid| _ = linux.kill(pid, .KILL);
        _ = writer.wait(rig.io) catch {};
    };
    const ready_deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
    while (linux.errno(linux.access(ready.ptr, linux.F_OK)) != .SUCCESS) {
        if (writer.id) |pid| if (!alive(pid)) {
            printLogTailFile(rig, rig.daemons.items[j].log_path, 40);
            return error.WriterDiedBeforeReady;
        };
        if (clock.monotonicNs() >= ready_deadline) return error.WriterNotReady;
        sleepMs(20);
    }
    _ = linux.kill(rig.daemons.items[m].pid, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    const before = try rig.readLog(j);
    defer gpa.free(before);
    if (std.mem.indexOf(u8, before, "appender park: T_self") != null) {
        std.debug.print("\n--- F7b: J parked at T_self before the drain ---\n", .{});
        return error.ParkedBeforeDrain;
    }

    const cm_b = try rig.connect(meta_nqn, .tcp, ports[0], ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var fb: [linux.PATH_MAX]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/f7b-preempt.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_s = try rig.envWith(ident_b);
    defer env_s.deinit();
    try env_s.put("SQUEEZEFS_TEST_PREEMPT_ALL_HOLD", fifo);

    var flood: FloodCtl = .{};
    var flood_thread: ?std.Thread = null;
    var flood_joined = false;
    defer if (!flood_joined) {
        if (flood_thread) |t| {
            flood.stop.store(true, .release);
            t.join();
        }
    };

    const s = try rig.spawnMountEnv("f7b-s", meta_uri_b, &env_s, &.{});
    errdefer {
        printLogTailFile(rig, rig.daemons.items[j].log_path, 40);
        printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
    }
    try rig.awaitLog(s, "SQUEEZEFS_TEST_PREEMPT_ALL_HOLD — the preempt-all parks", mount_wait_ns);

    var devz: [linux.PATH_MAX]u8 = undefined;
    const zpath = try std.fmt.bufPrintSentinel(&devz, "{s}", .{cm_c.dev()}, 0);
    flood_thread = try std.Thread.spawn(.{}, metaWriteFlood, .{ &flood, zpath });
    const wr_deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
    while (true) {
        const queued = flood.submitted.load(.monotonic) >= 32;
        const in_flight = if (nb_slot) |*nb| (nb.inflightWrites() orelse 0) > 0 else false;
        if (queued and in_flight) break;
        if (clock.monotonicNs() >= wr_deadline) {
            std.debug.print("\n--- F7b: submitted {d}, inflight never held ---\n", .{flood.submitted.load(.monotonic)});
            return error.NoInflightWrite;
        }
        sleepMs(1);
    }
    flood.arm.store(true, .release);
    releaseFifo(fifo);
    const refuse_deadline = clock.monotonicNs() + 5 * std.time.ns_per_s;
    while (!flood.ebade.load(.acquire)) {
        if (clock.monotonicNs() >= refuse_deadline) return error.DrainEbadeNeverSeen;
        sleepMs(1);
    }
    const nb_now = if (nb_slot) |*nb| nb.inflightWrites() orelse 0 else 0;
    const still = flood.inflight_at_refusal.load(.acquire);
    std.debug.print("\n--- F7b: EBADE, the flood's writes in flight at it {d} (null_blk now {d}) ---\n", .{ still, nb_now });
    if (still == 0) return error.DrainWindowMissed;
    // The fd is already open. Releasing the fifo is the issue instant.
    if (writer.id) |pid| if (!alive(pid)) {
        const dead = try writer.wait(rig.io);
        writer_done = true;
        std.debug.print("\n--- F7b: writer died before the drain write ({f}) ---\n", .{dead});
        printLogTailFile(rig, rig.daemons.items[j].log_path, 60);
        printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
        return error.WriteNotRetried;
    };
    releaseFifoBounded(go, 5 * std.time.ns_per_s) catch |e| {
        printLogTailFile(rig, rig.daemons.items[j].log_path, 60);
        printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
        return e;
    };
    const writer_deadline = clock.monotonicNs() + 60 * std.time.ns_per_s;
    var writer_finished = false;
    while (clock.monotonicNs() < writer_deadline) {
        if (writer.id) |pid| if (!alive(pid)) {
            writer_finished = true;
            break;
        };
        sleepMs(50);
    }
    flood.stop.store(true, .release);
    if (flood_thread) |t| t.join();
    flood_joined = true;
    if (!writer_finished) {
        printLogTailFile(rig, rig.daemons.items[j].log_path, 60);
        printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
        return error.WriteNotRetried;
    }
    const term = try writer.wait(rig.io);
    writer_done = true;
    if (!term.success()) {
        std.debug.print("\n--- F7b: writer {f} ---\n", .{term});
        printLogTailFile(rig, rig.daemons.items[j].log_path, 60);
        printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
        return error.WriteNotRetried;
    }

    try rig.awaitLog(j, "appender park: a metadata succession is pending", mount_wait_ns);
    try rig.awaitLog(j, "re-registered this host under key", mount_wait_ns);
    try rig.awaitLog(s, "ready: ", mount_wait_ns);
    const jl = try rig.readLog(j);
    defer gpa.free(jl);
    const sj = try rig.stats(j);
    defer gpa.free(sj);
    const fenced = try statNumber(sj, "writer_guard_fenced");
    const latched = std.mem.indexOf(u8, jl, "reservation-conflict errno") != null;
    std.debug.print("\n--- F7b: write ok, fenced {d}, latched {} ---\n", .{ fenced, latched });
    try testing.expectEqual(@as(u64, 0), fenced);
    try testing.expect(!latched);

    // Each slot release barriers this 50 ms device (~300 ms). J holds 64
    // rotor slots, which misses `umount`'s 32 s exit budget.
    try rig.kill9(m);
    try rig.kill9(j);
    try rig.kill9(s);
    _ = try rig.disconnectIdentity(data_nqn, ident_a);
    _ = try rig.disconnectIdentity(data_nqn, ident_b);
    _ = try rig.disconnectIdentity(data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

test "nvmet fidelity: F10 — a busy co-located joiner of the superseded manager survives the takeover (decision 0004 §8.2, G-c, round-4 issue 1) — M (host A) manages, JA (host A, supervised, the write cache) keeps writing and fsyncing one 64 KiB block across the takeover; M is SIGSTOPped past the claim TTL and S (host B) mounts: S's admission pays the fence debt and fences host A on data while JA is mid-flight (data_pr_debt_preempts >= 1) — a refused data write is re-admitted (held while metadata is pending, or one synchronous retry once metadata has settled; data_dma_fence_refusals 0, no data fence latch), JA kills M at its metadata re-registration (pr_stale_sibling_kills ≥ 1), data re-registers (data_pr_succession_reregistrations ≥ 1), a later fsync lands, every fsynced block is whole on JA and on S, and fsck --offline --scrub is clean (red on dev: JA's data device latches, its fsyncs answer EIO)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try daemonSetSized(rig, "f10", transport, try rig.servicePorts(transport), &.{}, &.{ "--block-size", "65536" }, 256 << 20);
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    const m = try rig.spawnMount("f10-m", set.metaUri(), null, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    var ja = try spawnSupervisedMount(rig, "f10-ja", set.metaUri(), &rig.env);
    defer ja.deinit(rig);
    const ja_log = try Io.Dir.cwd().readFileAlloc(rig.io, ja.log_path, gpa, .limited(1 << 20));
    defer gpa.free(ja_log);
    if (std.mem.indexOf(u8, ja_log, "write cache: the memfd") == null) {
        std.debug.print("\n--- JA's log has no write cache ---\n{s}\n", .{ja_log});
        return error.NoWriteCache;
    }
    var hold_buf: [linux.PATH_MAX]u8 = undefined;
    const hold = try std.fmt.bufPrintSentinel(&hold_buf, "{s}/f10-hold", .{rig.root}, 0);
    var stop_buf: [linux.PATH_MAX]u8 = undefined;
    const stop = try std.fmt.bufPrintSentinel(&stop_buf, "{s}/f10-stop", .{rig.root}, 0);
    var wenv = try rig.envWithKnob("F10_HOLD", hold);
    defer wenv.deinit();
    try wenv.put("F10_STOP", stop);
    var writer = try std.process.spawn(rig.io, .{ .argv = &.{ "sh", "-c", f10_writer }, .cwd = .{ .path = ja.mp }, .environ_map = &wenv, .stdin = .ignore });
    var writer_done = false;
    defer if (!writer_done) {
        if (writer.id) |pid| _ = linux.kill(pid, .KILL);
        _ = writer.wait(rig.io) catch {};
    };
    _ = try awaitAckedAbove(rig, ja.mp, 3, ready_wait_ns);
    // Park the writer between files before freezing M, so no FUSE request
    // is outstanding for the claim-TTL wait.
    try touchPath(hold);
    {
        const deadline = clock.monotonicNs() + 30 * std.time.ns_per_s;
        var last = try readAcked(rig, ja.mp);
        var stable: u32 = 0;
        while (stable < 5) {
            if (clock.monotonicNs() >= deadline) {
                printLogTailFile(rig, ja.log_path, 40);
                return error.WriterNotParked;
            }
            sleepMs(200);
            const n = try readAcked(rig, ja.mp);
            if (n == last) stable += 1 else {
                stable = 0;
                last = n;
            }
        }
    }
    const pid_m = rig.daemons.items[m].pid;
    _ = linux.kill(pid_m, .STOP);
    std.debug.print("\nF10: M stopped; waiting {d} ms for its claim to age (JA's writer is paused)\n", .{lease_clock.T_OWNER_MS + 5_000});
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    // The hold file is on the rig's ext4 root. Unlinking it does not enter
    // JA. Writes resume as S's open starts, so JA is mid-flight at the
    // admission reconcile.
    unlinkPath(hold);
    const s = try rig.spawnMount("f10-s", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    {
        const ss = try rig.awaitStat(s, "data_pr_debt_preempts", 1, g2_wait_ns);
        defer gpa.free(ss);
        try testing.expect(try statNumber(ss, "data_pr_debt_preempts") >= 1);
    }
    const st = awaitStatAtLeast(rig, ja.mp, "data_pr_succession_reregistrations", 1, g2_wait_ns) catch |e| {
        printLogTailFile(rig, ja.log_path, 80);
        return e;
    };
    defer gpa.free(st);
    printF10Counters(st);
    // `data_pr_write_refusals` counts a synchronous retry as well as a
    // latch (`tryReadmit`'s `.retry`). The latch is `data_dma_fence_refusals`
    // and the reservation-conflict log. A refusal while metadata is still
    // pending is `data_pr_refusals_held`; one that arrives after the
    // metadata re-registration is the retry. Either re-admits.
    const held_n = try statNumber(st, "data_pr_refusals_held");
    const retry_n = try statNumber(st, "data_pr_write_refusals");
    try testing.expect(held_n + retry_n >= 1);
    try testing.expectEqual(@as(u64, 0), try statNumber(st, "data_dma_fence_refusals"));
    try testing.expect(try statNumber(st, "data_pr_succession_reregistrations") >= 1);
    try testing.expect(try statNumber(st, "pr_stale_sibling_kills") >= 1);
    try testing.expectEqual(@as(u64, 0), try statNumber(st, "writer_guard_fenced"));
    const promotions = (json_scan.number(st, "fuse_write_promotions_to_striped") orelse 0) + (json_scan.number(st, "layout_promoted_block") orelse 0);
    try testing.expect(promotions >= 1);
    try testing.expect(!alive(pid_m));
    const acked_at_hold = try readAcked(rig, ja.mp);
    // Proves a fsync landed after the takeover. The count itself is racy:
    // the writer can finish one more file before it sees the stop file.
    _ = try awaitAckedAbove(rig, ja.mp, acked_at_hold, g2_wait_ns);
    try touchPath(stop);
    const writer_deadline = clock.monotonicNs() + ready_wait_ns;
    while (clock.monotonicNs() < writer_deadline) {
        // A finished writer is a zombie until waited. The stop file ends
        // the loop at its next check.
        if (writer.id) |pid| {
            if (!alive(pid)) break;
        }
        sleepMs(100);
    }
    if (writer.id) |pid| {
        if (alive(pid)) return error.WriterStuck;
    }
    _ = try writer.wait(rig.io);
    writer_done = true;
    const acked = try readAcked(rig, ja.mp);
    try testing.expect(acked > acked_at_hold);
    if (readRel(rig, ja.mp, "fails")) |fails| {
        defer gpa.free(fails);
        std.debug.print("\n--- JA's fsyncs that returned an error ---\n{s}\n", .{fails});
        return error.FsyncFailed;
    } else |_| {}
    const check = "n=$(cat acked); ok=0; bad=0; k=1; while [ \"$k\" -le \"$n\" ]; do if [ \"$(wc -c < busy/f$k)\" = 65536 ] && [ \"$(tr -d A < busy/f$k | wc -c)\" = 0 ]; then ok=$((ok+1)); else bad=$((bad+1)); fi; k=$((k+1)); done; echo \"$n $ok $bad\"";
    const seen_ja = try std.process.run(gpa, rig.io, .{ .argv = &.{ "sh", "-c", check }, .cwd = .{ .path = ja.mp }, .environ_map = &rig.env });
    defer gpa.free(seen_ja.stderr);
    if (!seen_ja.term.success()) {
        std.debug.print("\n--- JA's byte check failed ---\n{s}\n{s}\n", .{ seen_ja.stdout, seen_ja.stderr });
        gpa.free(seen_ja.stdout);
        return error.ScriptFailed;
    }
    defer gpa.free(seen_ja.stdout);
    var it = std.mem.tokenizeAny(u8, seen_ja.stdout, " \n");
    const n = try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10);
    const ok = try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10);
    const bad = try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10);
    try testing.expectEqual(acked, n);
    try testing.expectEqual(n, ok);
    try testing.expectEqual(@as(u64, 0), bad);
    const seen_s = try rig.onMount(s, check);
    defer gpa.free(seen_s);
    try testing.expectEqualStrings(std.mem.trim(u8, seen_ja.stdout, " \n"), std.mem.trim(u8, seen_s, " \n"));
    const ja_after = try Io.Dir.cwd().readFileAlloc(rig.io, ja.log_path, gpa, .limited(16 << 20));
    defer gpa.free(ja_after);
    try testing.expect(std.mem.indexOf(u8, ja_after, "POISONED") == null);
    try testing.expect(std.mem.indexOf(u8, ja_after, "reservation-conflict errno") == null);
    try ja.umount(rig);
    try rig.kill9(m);
    try rig.umount(s);
    // fsck opens the data path recorded at format. Reconnect the namespace
    // and bind it over that path when the kernel has reused the number.
    const bound = try bindDataForFsck(rig, &set, transport);
    defer if (bound) {
        var stored_buf: [64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0)) |stored_z| {
            _ = linux.umount2(stored_z.ptr, linux.MNT.DETACH);
        } else |_| {}
    };
    const fsck = try rig.sqz(&.{ "fsck", "--offline", "--scrub", set.metaUri() });
    defer rig.freeRun(fsck);
    if (!fsck.term.success() or std.mem.indexOf(u8, fsck.stdout, "findings: 0 (clean)") == null) {
        std.debug.print("\n--- fsck --offline --scrub ({f}) ---\n{s}\n--- stderr ---\n{s}\n", .{ fsck.term, fsck.stdout, fsck.stderr });
        return error.FsckNotClean;
    }
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: a PTPL-less target restart under a running set (review MAJOR 2 of decision 0003 §DJ) — tcp: M (host B) manages, J (host C) a live joiner, X (host A) frozen with a held data write and recovered by M (its host preempted on data); both subsystems wiped by hand and restored (nvmet keeps no PTPL: every registration and reservation forgotten) and the controllers reconnect; once M holds the metadata namespace again J writes and syncs — never fail-stopped —, M re-reserves the data namespace WEAR with every live host registered, X resumed is refused by the device, and J's bytes read back exact" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .tcp;
    const ports = try rig.servicePorts(transport);
    const set = try daemonSetSized(rig, "lp", transport, ports, &.{}, &.{ "--block-size", "65536" }, data_fence_volume);
    const cm = set.cm;
    var tb: [16]u8 = undefined;
    const t_owner = try std.fmt.bufPrint(&tb, "{d}", .{member_t_owner_ms});
    const cm_b = try rig.connect(set.meta_nqn, transport, ports[0], ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, ports[0], ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/x-lapse-write.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    try env_m.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    try env_j.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    var env_x = try rig.envWithKnob("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    defer env_x.deinit();
    try env_x.put("SQUEEZEFS_TEST_DATA_WRITE_HOLD", fifo);
    const m = try rig.spawnMountEnv("lp-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMountEnv("lp-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    const x = try rig.spawnMountEnv("lp-x", set.metaUri(), &env_x, &.{});
    try rig.awaitLog(x, "ready: ", ready_wait_ns);
    // X's first data write, held past its own gates; X frozen and recovered.
    try testing.expect(try scriptSucceeds(rig, x, "mkdir dx && (head -c 65536 /dev/zero | tr '\\000' X > dx/x) </dev/null >/dev/null 2>&1 &"));
    try rig.awaitLog(x, "SQUEEZEFS_TEST_DATA_WRITE_HOLD — data volume", ready_wait_ns);
    _ = linux.kill(rig.daemons.items[x].pid, .STOP);
    {
        const sm = try rig.awaitStat(m, "appender_recoveries", 1, ready_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "data_pr_preempts"));
    }
    // The target restart: both subsystems' objects removed through configfs
    // (marker-attested, the ledger untouched) and rebuilt by `restore` — the
    // namespaces enabled afresh with no registrant and no reservation.
    for ([_][]const u8{ set.meta_nqn, set.data_nqn }) |nqn| {
        try testing.expect(configfs.isHarnessNqn(nqn));
        var rec = (try rig.ledgerRecord(nqn)).?;
        defer rec.deinit(gpa);
        var ids: [ledger.MAX_LISTENERS]u16 = undefined;
        _ = try configfs.teardown(configfs.RealFs.face(), gpa, .{ .subnqn = nqn, .port_ids = rec.portIds(&ids), .allow_hosts = &.{}, .host_named_elsewhere = struct {
            fn f(_: *const anyopaque, _: []const u8) bool {
                return true;
            }
        }.f, .ctx = @ptrCast(&rig) });
    }
    const ro = try rig.sqzOk(&.{ "nvmeof", "restore" });
    defer gpa.free(ro);
    try testing.expect(std.mem.indexOf(u8, ro, ": restored") != null);
    // The controllers reconnect and M holds the metadata namespace again.
    {
        const sm = try rig.awaitStat(m, "writer_guard_pr_reacquires", 1, g2_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 0), try statNumber(sm, "writer_guard_fenced"));
    }
    // J was never fail-stopped: it writes and syncs under M's hold.
    try testing.expect(try scriptSucceeds(rig, j, "head -c 262144 /dev/zero | tr '\\000' L > jl && sync -f . && sync -d jl"));
    // M re-reserved the data namespace (every live host re-registered first).
    {
        const sm = try rig.awaitStat(m, "data_pr_lapse_rereservations", 1, g2_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 0), try statNumber(sm, "data_pr_fence_failures"));
        const sj = try rig.stats(j);
        defer gpa.free(sj);
        try testing.expect(try statNumber(sj, "data_pr_lapse_reregistrations") >= 1);
        try testing.expect(try statNumber(sj, "meta_pr_lapse_reregistrations") >= 1);
    }
    // X resumed: its held write reaches the device and is refused.
    _ = linux.kill(rig.daemons.items[x].pid, .CONT);
    try releaseFifoBounded(fifo, 30 * std.time.ns_per_s);
    try rig.awaitLog(x, "the held write at offset", 30 * std.time.ns_per_s);
    {
        const text = try rig.readLog(x);
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "completed: refused") != null);
        try testing.expect(std.mem.indexOf(u8, text, "reservation-conflict errno class") != null);
    }
    // J's bytes, exact, and J writes on.
    {
        const out = try rig.onMount(j, "printf '%s %s\\n' \"$(wc -c < jl)\" \"$(tr -d L < jl | wc -c)\"; head -c 65536 /dev/zero | tr '\\000' K > jk && sync -d jk");
        defer gpa.free(out);
        var it = std.mem.tokenizeAny(u8, out, " \n");
        try testing.expectEqual(@as(u64, 262144), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
        try testing.expectEqual(@as(u64, 0), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
    }
    try rig.kill9(x);
    try rig.umount(j);
    try rig.umount(m);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// A PTPL-less target restart of both subsystems: their configfs objects
/// removed (marker-attested, the ledger untouched) and rebuilt by `restore`
/// — the namespaces enabled afresh with no registrant and no reservation.
fn restartTarget(rig: *Rig, set: anytype) !void {
    return restartSubsystems(rig, &.{ set.meta_nqn, set.data_nqn });
}

/// The same restart of the named subsystems only (one target of several).
fn restartSubsystems(rig: *Rig, nqns: []const []const u8) !void {
    const gpa = rig.gpa;
    for (nqns) |nqn| {
        try testing.expect(configfs.isHarnessNqn(nqn));
        var rec = (try rig.ledgerRecord(nqn)).?;
        defer rec.deinit(gpa);
        var ids: [ledger.MAX_LISTENERS]u16 = undefined;
        _ = try configfs.teardown(configfs.RealFs.face(), gpa, .{ .subnqn = nqn, .port_ids = rec.portIds(&ids), .allow_hosts = &.{}, .host_named_elsewhere = struct {
            fn f(_: *const anyopaque, _: []const u8) bool {
                return true;
            }
        }.f, .ctx = @ptrCast(rig) });
    }
    const ro = try rig.sqzOk(&.{ "nvmeof", "restore" });
    defer gpa.free(ro);
    try testing.expect(std.mem.indexOf(u8, ro, ": restored") != null);
}

/// The beats a lapse took, read off the manager's `.stats` (the evidence's
/// window, counted in beats, never in wall time).
fn printLapseBeats(rig: *Rig, d: usize, what: []const u8) !void {
    const sm = try rig.stats(d);
    defer rig.gpa.free(sm);
    std.debug.print("\n{s}: writer_guard_lapse_beats {?d}, writer_guard_lapse_early_ends {?d}, data_pr_lapse_beats {?d}, data_pr_lapse_early_rereservations {?d}, data_pr_lapse_kicks {?d}\n", .{ what, json_scan.number(sm, "writer_guard_lapse_beats"), json_scan.number(sm, "writer_guard_lapse_early_ends"), json_scan.number(sm, "data_pr_lapse_beats"), json_scan.number(sm, "data_pr_lapse_early_rereservations"), json_scan.number(sm, "data_pr_lapse_kicks") });
}

test "nvmet fidelity: the lapse grace ends early once every live host is back (decision 0003 §DL) — tcp: M (host B) manages under a lapse grace far past the row's bound (SQUEEZEFS_TEST_LAPSE_GRACE_S 600), J (host C) a live joiner; both subsystems wiped and restored (nvmet keeps no PTPL); J's beat re-registers its host on both namespaces, and M takes the metadata hold back as soon as every live member's host key in the census is registered there (writer_guard_lapse_early_ends 1, never the grace) and re-reserves the data namespace WEAR at once (data_pr_lapse_early_rereservations 1); J writes and syncs under both; the lapse's beats printed" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .tcp;
    const ports = try rig.servicePorts(transport);
    const set = try daemonSetSized(rig, "le", transport, ports, &.{}, &.{ "--block-size", "65536" }, data_fence_volume);
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, ports[0], ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, ports[0], ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    try env_m.put("SQUEEZEFS_TEST_LAPSE_GRACE_S", "600");
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    const m = try rig.spawnMountEnv("le-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMountEnv("le-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, j, "head -c 65536 /dev/zero | tr '\\000' P > jp && sync -d jp"));
    try restartTarget(rig, set);
    // The controllers reconnect; J's beat re-registers its host; M's hold
    // returns long before its 600 s grace.
    {
        const sm = try rig.awaitStat(m, "writer_guard_pr_reacquires", 1, g2_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "writer_guard_pr_reacquires"));
        try testing.expectEqual(@as(u64, 0), try statNumber(sm, "writer_guard_fenced"));
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "writer_guard_lapse_early_ends"));
    }
    {
        const sm = try rig.awaitStat(m, "data_pr_lapse_rereservations", 1, g2_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "data_pr_lapse_rereservations"));
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "data_pr_lapse_early_rereservations"));
        const sj = try rig.stats(j);
        defer gpa.free(sj);
        try testing.expect(try statNumber(sj, "meta_pr_lapse_reregistrations") >= 1);
        try testing.expect(try statNumber(sj, "data_pr_lapse_reregistrations") >= 1);
    }
    try printLapseBeats(rig, m, "the lapse grace's early end (M)");
    // J writes and syncs under the returned hold and reservation.
    {
        const out = try rig.onMount(j, "head -c 262144 /dev/zero | tr '\\000' L > jl && sync -d jl && printf '%s %s\\n' \"$(wc -c < jl)\" \"$(tr -d L < jl | wc -c)\"");
        defer gpa.free(out);
        var it = std.mem.tokenizeAny(u8, out, " \n");
        try testing.expectEqual(@as(u64, 262144), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
        try testing.expectEqual(@as(u64, 0), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
    }
    try rig.umount(j);
    try rig.umount(m);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: a member slow on data past the lapse's re-reservation is re-admitted at its refused write, never fail-stopped (decision 0003 §DL) — tcp: M (host B) manages, J (host C) a live joiner whose first lapse beat parks after its metadata re-registration (SQUEEZEFS_TEST_LAPSE_BEAT_HOLD); both subsystems wiped and restored; M takes the hold back and re-reserves the data namespace once the grace passed without J; J's write and sync meet the reservation conflict, and J — registered on the metadata namespace, its page Live, inside the lapse — re-registers its host through the rule and retries (data_pr_refusal_readmissions ≥ 1, no fence latched); its bytes read back exact and it writes on after its beat resumes" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .tcp;
    const ports = try rig.servicePorts(transport);
    const set = try daemonSetSized(rig, "ls", transport, ports, &.{}, &.{ "--block-size", "65536" }, data_fence_volume);
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, ports[0], ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, ports[0], ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/j-lapse-beat.fifo", .{rig.root}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    try env_j.put("SQUEEZEFS_TEST_LAPSE_BEAT_HOLD", fifo);
    const m = try rig.spawnMountEnv("ls-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMountEnv("ls-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, j, "head -c 65536 /dev/zero | tr '\\000' P > jp && sync -d jp"));
    try restartTarget(rig, set);
    // J's beat re-registers its host on the metadata namespace, then parks
    // before its data namespace; M re-reserves without it once the grace
    // passed.
    try rig.awaitLog(j, "SQUEEZEFS_TEST_LAPSE_BEAT_HOLD — the lapse beat parks", g2_wait_ns);
    {
        const sm = try rig.awaitStat(m, "data_pr_lapse_rereservations", 1, g2_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "data_pr_lapse_rereservations"));
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "writer_guard_pr_reacquires"));
    }
    // J writes and syncs: its first data write meets the conflict, J is
    // re-admitted and the write retried.
    try testing.expect(try scriptSucceeds(rig, j, "head -c 262144 /dev/zero | tr '\\000' S > js && sync -d js"));
    {
        const sj = try rig.stats(j);
        defer gpa.free(sj);
        try testing.expect(try statNumber(sj, "data_pr_write_refusals") >= 1);
        try testing.expect(try statNumber(sj, "data_pr_refusal_readmissions") >= 1);
        try testing.expectEqual(@as(u64, 0), try statNumber(sj, "data_dma_fence_refusals"));
    }
    try releaseFifoBounded(fifo, 30 * std.time.ns_per_s);
    try rig.awaitLog(j, "SQUEEZEFS_TEST_LAPSE_BEAT_HOLD — the lapse beat resumes", 30 * std.time.ns_per_s);
    {
        const out = try rig.onMount(j, "printf '%s %s\\n' \"$(wc -c < js)\" \"$(tr -d S < js | wc -c)\"; head -c 65536 /dev/zero | tr '\\000' K > jk && sync -d jk");
        defer gpa.free(out);
        var it = std.mem.tokenizeAny(u8, out, " \n");
        try testing.expectEqual(@as(u64, 262144), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
        try testing.expectEqual(@as(u64, 0), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
    }
    try rig.umount(j);
    try rig.umount(m);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// A symmetric set of TWO metadata volumes and one data volume on nvmet-tcp,
/// each subsystem on a port of its own: formatted over the rig's connects
/// (`sqmeta://<meta0>,<meta1>`), the data volume's endpoint record set (the
/// daemon's own connect), its formatting connect released.
const TwoMetaSet = struct {
    meta_nqn: [2][]const u8,
    data_nqn: []const u8,
    ports: [3]u16,
    cm: [2]Connected,
    uri_buf: [160]u8 = undefined,
    uri_len: usize = 0,

    fn metaUri(self: *const TwoMetaSet) []const u8 {
        return self.uri_buf[0..self.uri_len];
    }

    /// Both metadata subsystems connected under `ident`: the set's URI for
    /// a mount of that host (`buf` holds it).
    fn connectHost(self: *const TwoMetaSet, rig: *Rig, ident: initiator.HostPair, out: *[2]Connected, buf: []u8) ![]const u8 {
        for (0..2) |v| out[v] = try rig.connect(self.meta_nqn[v], .tcp, self.ports[v], ident, &.{});
        return std.fmt.bufPrint(buf, "sqmeta://{s},{s}", .{ out[0].dev(), out[1].dev() });
    }
};

fn twoMetaSet(rig: *Rig, prefix: []const u8, data_size: u64) !TwoMetaSet {
    const ports: [3]u16 = .{ try rig.tcpPort(), try rig.tcpPort(), try rig.tcpPort() };
    var nb: [64]u8 = undefined;
    const m0 = try rig.share(try std.fmt.bufPrint(&nb, "{s}meta0", .{prefix}), meta_len, .tcp, ports[0]);
    const m1 = try rig.share(try std.fmt.bufPrint(&nb, "{s}meta1", .{prefix}), meta_len, .tcp, ports[1]);
    const d = try rig.share(try std.fmt.bufPrint(&nb, "{s}data", .{prefix}), data_size, .tcp, ports[2]);
    var out: TwoMetaSet = .{ .meta_nqn = .{ m0, m1 }, .data_nqn = d, .ports = ports, .cm = undefined };
    out.cm[0] = try rig.connect(m0, .tcp, ports[0], null, &.{});
    out.cm[1] = try rig.connect(m1, .tcp, ports[1], null, &.{});
    const cd = try rig.connect(d, .tcp, ports[2], null, &.{});
    out.uri_len = (try std.fmt.bufPrint(&out.uri_buf, "sqmeta://{s},{s}", .{ out.cm[0].dev(), out.cm[1].dev() })).len;
    var du: [64]u8 = undefined;
    const fmt_out = try rig.sqzOk(&.{ "format", "--block-size", "65536", out.metaUri(), try std.fmt.bufPrint(&du, "sqdata://{s}", .{cd.dev()}) });
    defer rig.gpa.free(fmt_out);
    try testing.expect(std.mem.indexOf(u8, fmt_out, "data volumes 1") != null);
    try rig.setDataEndpoint(out.metaUri(), .tcp, ports[2], d);
    try rig.disconnect(&cd);
    return out;
}

test "nvmet fidelity: a restart of ANOTHER metadata volume's target than volume 0's never fail-stops a live joiner (decision 0003 §DN, §DL.8(b)) — tcp, a symmetric set of two metadata volumes: M (host B) manages both, J (host C) a live joiner of both, its directories spread over both members; only volume 1's metadata subsystem wiped and restored (nvmet keeps no PTPL: its registrations and its reservation forgotten, volume 0's and the data namespace's untouched); J's lapse beat re-registers its host on volume 1's namespace and volume 1's guard takes its hold back as soon as every live member's host key is registered THERE (writer_guard_lapse_early_ends 1, inside a grace of 60 s); J writes and syncs into every directory under the returned hold — never fail-stopped — and its bytes read back exact" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const set = try twoMetaSet(rig, "mv", data_fence_volume);
    var cm_b: [2]Connected = undefined;
    var ub: [160]u8 = undefined;
    const meta_uri_b = try set.connectHost(rig, ident_b, &cm_b, &ub);
    var cm_c: [2]Connected = undefined;
    var uc: [160]u8 = undefined;
    const meta_uri_c = try set.connectHost(rig, ident_c, &cm_c, &uc);
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    // A grace the row's bound covers: without the joiner's beat on volume 1
    // the hold returns after it and the joiner's next write there is refused.
    try env_m.put("SQUEEZEFS_TEST_LAPSE_GRACE_S", "60");
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    const m = try rig.spawnMountEnv("mv-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMountEnv("mv-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    // Root children spread round-robin over the members (§BZ): J's
    // directories land on both volumes, their files beside them.
    try testing.expect(try scriptSucceeds(rig, j, "for d in d0 d1 d2 d3; do mkdir $d && head -c 65536 /dev/zero | tr '\\000' P > $d/p; done && sync -f ."));
    {
        const sj = try rig.stats(j);
        defer gpa.free(sj);
        try testing.expect(try statNumber(sj, "routing_dir_place_remote") >= 1);
    }
    try restartSubsystems(rig, &.{set.meta_nqn[1]});
    // The controllers reconnect; volume 1's guard holds again.
    {
        const sm = try rig.awaitStat(m, "writer_guard_pr_reacquires", 1, g2_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "writer_guard_pr_reacquires"));
        try testing.expectEqual(@as(u64, 0), try statNumber(sm, "writer_guard_fenced"));
    }
    // J was never fail-stopped: it writes and syncs into every directory —
    // those on volume 1 included — under the returned hold.
    if (!try scriptSucceeds(rig, j, "for d in d0 d1 d2 d3; do head -c 262144 /dev/zero | tr '\\000' L > $d/l; done && sync -f .")) {
        rig.printLogTail(j, 40);
        return error.JoinerFailStopped;
    }
    {
        const sm = try rig.stats(m);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 1), try statNumber(sm, "writer_guard_lapse_early_ends"));
        // The data namespace never lapsed.
        try testing.expectEqual(@as(u64, 0), try statNumber(sm, "data_pr_lapses"));
        const sj = try rig.stats(j);
        defer gpa.free(sj);
        try testing.expect(try statNumber(sj, "meta_pr_lapse_reregistrations") >= 1);
        try testing.expectEqual(@as(u64, 0), try statNumber(sj, "data_pr_lapse_reregistrations"));
        // Per volume: on volume 1, never on volume 0.
        const v0 = std.mem.indexOf(u8, sj, "\"meta_vol_index\":0,") orelse return error.StatMissing;
        const v1 = std.mem.indexOf(u8, sj, "\"meta_vol_index\":1,") orelse return error.StatMissing;
        try testing.expectEqual(@as(u64, 0), try statNumber(sj[v0..], "meta_lapse_reregistrations"));
        try testing.expect(try statNumber(sj[v1..], "meta_lapse_reregistrations") >= 1);
    }
    try printLapseBeats(rig, m, "a restart of volume 1's metadata target (M)");
    {
        const out = try rig.onMount(j, "cat d0/l d1/l d2/l d3/l | wc -c; cat d0/l d1/l d2/l d3/l | tr -d L | wc -c; head -c 65536 /dev/zero | tr '\\000' K > d1/k && sync -f .");
        defer gpa.free(out);
        var it = std.mem.tokenizeAny(u8, out, " \n");
        try testing.expectEqual(@as(u64, 4 * 262144), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
        try testing.expectEqual(@as(u64, 0), try std.fmt.parseInt(u64, it.next() orelse return error.ScriptFailed, 10));
    }
    try rig.umount(j);
    try rig.umount(m);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    for (0..2) |v| {
        try rig.disconnect(&cm_c[v]);
        try rig.disconnect(&cm_b[v]);
        try rig.disconnect(&set.cm[v]);
    }
    try rig.unshare(set.data_nqn);
    for (set.meta_nqn) |nqn| try rig.unshare(nqn);
    try expectNoResidue(rig, set.data_nqn);
    for (set.meta_nqn) |nqn| try expectNoResidue(rig, nqn);
}

test "nvmet fidelity: a re-join in place refused AFTER its data re-admission never leaves the data fence on the closed successors (decision 0003 §DN.9; the safety review's MAJOR on §DN.7(b)) — tcp, a symmetric set of two metadata volumes: M (host B) manages; J (host C) joined both under SQUEEZEFS_TEST_REJOIN_MEMBER_REFUSED, idle-clean; J's member beat held past T_owner: M evicts and recovers it (its host preempted on both metadata namespaces and on data); released, J re-joins in place — its successors join every volume and its data fence re-admits the data namespace under them — then its membership join is refused and the successors close unpublished: J poisoned and alive, its data fence's beat runs on through the predecessor's clients and the predecessor's pages, never through a closed successor's device or backend (before: a use after free — the beat issued its report through the successor's freed pr_linux.Device)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const set = try twoMetaSet(rig, "rr", data_fence_volume);
    var cm_b: [2]Connected = undefined;
    var ub: [160]u8 = undefined;
    const meta_uri_b = try set.connectHost(rig, ident_b, &cm_b, &ub);
    var cm_c: [2]Connected = undefined;
    var uc: [160]u8 = undefined;
    const meta_uri_c = try set.connectHost(rig, ident_c, &cm_c, &uc);
    var tb: [16]u8 = undefined;
    const t_owner = try std.fmt.bufPrint(&tb, "{d}", .{member_t_owner_ms});
    // The hold's FIFO is named now and created when the hold should begin.
    var fb: [128]u8 = undefined;
    const fifo = try std.fmt.bufPrintSentinel(&fb, "{s}/j-member-beat.fifo", .{rig.root}, 0);
    var env_m = try rig.envWith(ident_b);
    defer env_m.deinit();
    try env_m.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    try env_j.put("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", t_owner);
    try env_j.put("SQUEEZEFS_TEST_MEMBERSHIP_BEAT_HOLD", fifo);
    try env_j.put("SQUEEZEFS_TEST_REJOIN_MEMBER_REFUSED", "1");
    const m = try rig.spawnMountEnv("rr-m", meta_uri_b, &env_m, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const j = try rig.spawnMountEnv("rr-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);
    // J's directories on both members, landed: J idle-clean.
    try testing.expect(try scriptSucceeds(rig, j, "for d in d0 d1 d2 d3; do mkdir $d && echo j > $d/f; done && sync -f ."));
    {
        const sj = try rig.stats(j);
        defer gpa.free(sj);
        try testing.expect(try statNumber(sj, "routing_dir_place_remote") >= 1);
    }
    // J's member beat held: M evicts it at T_owner and recovers its region
    // on both volumes — its host fenced on metadata and on data.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(linux.AT.FDCWD, fifo.ptr, linux.S.IFIFO | 0o600, 0)));
    try rig.awaitLog(j, "the member's beat holds", ready_wait_ns);
    {
        const sm = try rig.awaitStat(m, "appender_recoveries", 2, g2_wait_ns);
        defer gpa.free(sm);
        try testing.expectEqual(@as(u64, 2), try statNumber(sm, "appender_recoveries"));
        try testing.expect(try statNumber(sm, "data_pr_preempts") >= 1);
    }
    // Released: J re-joins in place, its data re-admitted under the
    // successors, its membership join refused, the successors closed.
    try releaseFifoBounded(fifo, 30 * std.time.ns_per_s);
    try rig.awaitLog(j, "the successor's membership join was refused", g2_wait_ns);
    try rig.awaitLog(j, "this joined mount is POISONED", ready_wait_ns);
    // J's data fence beats on after the successors closed — every beat
    // reports through each metadata client and reads every volume's pages
    // (a poisoned mount answers `.stats` EIO: its log is the witness). A
    // fence left on the successors issues through their freed devices.
    try rig.awaitLog(j, "the data fence's first beat after the refused re-join ran on the predecessor", g2_wait_ns);
    {
        const text = try rig.readLog(j);
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "the data fence is re-pointed at the predecessor") != null);
        try testing.expect(std.mem.indexOf(u8, text, "RE-JOINED IN PLACE") == null);
    }
    try rig.umount(j);
    try rig.umount(m);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    for (0..2) |v| {
        try rig.disconnect(&cm_c[v]);
        try rig.disconnect(&cm_b[v]);
        try rig.disconnect(&set.cm[v]);
    }
    try rig.unshare(set.data_nqn);
    for (set.meta_nqn) |nqn| try rig.unshare(nqn);
    try expectNoResidue(rig, set.data_nqn);
    for (set.meta_nqn) |nqn| try expectNoResidue(rig, nqn);
}

test "nvmet fidelity: a metadata mount pointed at a fencer-prefixed controller's namespace node is refused by name (decision 0003 §DG.16, until PR-8) — a controller whose hostnqn starts with the fencing-registrant prefix; a mount of its block node never registers: it exits naming that node; `appender clear` on that node is refused the same way" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const nqn = try rig.share("fz", meta_len, .loop, 0);
    const ident_residue: initiator.HostPair = .{
        .hostnqn = "nqn.2026-10.io.squeezefs:fencer:fafafafa-fafa-4afa-8afa-fafafafafafa",
        .hostid = "fafafafa-fafa-4afa-8afa-fafafafafafa",
    };
    const cf = try rig.connect(nqn, .loop, 0, ident_residue, &.{});
    var ub: [64]u8 = undefined;
    const meta_uri = try std.fmt.bufPrint(&ub, "sqmeta://{s}", .{cf.dev()});
    var env_z = try rig.envWithKnob("SQUEEZEFS_TEST_MEMBERSHIP_T_OWNER_MS", "3000");
    defer env_z.deinit();
    _ = env_z.swapRemove(hostnqn_knob);
    _ = env_z.swapRemove(hostid_knob);
    const z = try rig.spawnMountEnv("fz-z", meta_uri, &env_z, &.{});
    try testing.expect(!(try readyOrDead(rig, z)));
    {
        const text = try rig.readLog(z);
        defer gpa.free(text);
        try testing.expect(std.mem.indexOf(u8, text, "use the host's own node of the namespace (decision 0003 §DG.16)") != null);
    }
    {
        const r = try rig.sqzEnv(&.{ "appender", "clear", meta_uri, "1" }, &env_z);
        defer rig.freeRun(r);
        try testing.expect(!r.term.success());
        try testing.expect(std.mem.indexOf(u8, r.stderr, "fencing registrant") != null);
    }
    try rig.disconnect(&cf);
    try rig.unshare(nqn);
    try expectNoResidue(rig, nqn);
}

/// A stats string that must be present, owned by the caller.
fn statString(rig: *Rig, d: usize, key: []const u8) ![]u8 {
    const st = try rig.stats(d);
    defer rig.gpa.free(st);
    const v = json_scan.string(st, key) orelse {
        std.debug.print("\n--- .stats carries no \"{s}\" ---\n", .{key});
        return error.StatMissing;
    };
    return rig.gpa.dupe(u8, v);
}

test "nvmet fidelity: crash-window — W-N1: a share with a TEST-NET-1 listener fails at its second port link (EADDRNOTAVAIL) leaving a PENDING record claiming both ids; a second share of the backing refuses mid-window; restore finalizes; unshare removes both ports. W-N2: a never-linkable share → pending → the subsystem wiped by hand → restore garbage-collects it and sweeps the port shell" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    var nb: [256]u8 = undefined;
    const nqn = try gpa.dupe(u8, rig.nqnFor(&nb, "cw1"));
    try rig.shares.append(gpa, nqn);
    var bb: [linux.PATH_MAX]u8 = undefined;
    const backing = try std.fmt.bufPrint(&bb, "{s}/cw1.img", .{rig.root});
    var p1b: [8]u8 = undefined;
    const p1 = try std.fmt.bufPrint(&p1b, "{d}", .{try rig.tcpPort()});
    const r = try rig.sqz(&.{ "nvmeof", "share", "--subnqn", nqn, "--ip", "127.0.0.1", "--ip", "192.0.2.55", "--port", p1, "--create-size", "67108864", backing });
    defer rig.freeRun(r);
    try testing.expect(!r.term.success());
    try testing.expect(std.mem.indexOf(u8, r.stderr, "PENDING record claims what exists") != null);
    var rec = (try rig.ledgerRecord(nqn)).?;
    defer rec.deinit(gpa);
    try testing.expectEqual(ledger.State.pending, rec.state);
    try testing.expectEqual(@as(usize, 2), rec.listeners.len);
    var ids: [ledger.MAX_LISTENERS]u16 = undefined;
    try testing.expectEqual(@as(usize, 2), rec.portIds(&ids).len);
    const r2 = try rig.sqz(&.{ "nvmeof", "share", "--subnqn", "nqn.2026-10.io.squeezefs:fideli-cw1b", "--transport", "loop", backing });
    defer rig.freeRun(r2);
    try testing.expect(!r2.term.success());
    try testing.expect(std.mem.indexOf(u8, r2.stderr, "PENDING share") != null);
    const ro = try rig.sqzOk(&.{ "nvmeof", "restore" });
    defer gpa.free(ro);
    try testing.expect(std.mem.indexOf(u8, ro, "pending intent finalized") != null);
    const uo = try rig.sqzOk(&.{ "nvmeof", "unshare", nqn });
    defer gpa.free(uo);
    try testing.expect(std.mem.indexOf(u8, uo, "ports removed 2") != null);
    for (rig.shares.items, 0..) |s, i| if (std.mem.eql(u8, s, nqn)) {
        gpa.free(rig.shares.orderedRemove(i));
        break;
    };
    try expectNoResidue(rig, nqn);
    // W-N2.
    const nqn2 = try gpa.dupe(u8, rig.nqnFor(&nb, "cw2"));
    try rig.shares.append(gpa, nqn2);
    const backing2 = try std.fmt.bufPrint(&bb, "{s}/cw2.img", .{rig.root});
    var p2b: [8]u8 = undefined;
    const p2 = try std.fmt.bufPrint(&p2b, "{d}", .{try rig.tcpPort()});
    const r3 = try rig.sqz(&.{ "nvmeof", "share", "--subnqn", nqn2, "--ip", "192.0.2.66", "--port", p2, "--create-size", "67108864", backing2 });
    defer rig.freeRun(r3);
    try testing.expect(!r3.term.success());
    var rec2 = (try rig.ledgerRecord(nqn2)).?;
    defer rec2.deinit(gpa);
    try testing.expectEqual(ledger.State.pending, rec2.state);
    const shell_id = rec2.listeners[0].port_id;
    var pb: [64]u8 = undefined;
    try testing.expect(configfs.RealFs.face().exists(try std.fmt.bufPrint(&pb, "ports/{d}", .{shell_id})));
    // The manual wipe of the subsystem (the namespace is live without a listener).
    _ = try configfs.teardown(configfs.RealFs.face(), gpa, .{ .subnqn = nqn2, .port_ids = &.{}, .allow_hosts = &.{}, .host_named_elsewhere = struct {
        fn f(_: *const anyopaque, _: []const u8) bool {
            return true;
        }
    }.f, .ctx = @ptrCast(&rig) });
    const ro2 = try rig.sqzOk(&.{ "nvmeof", "restore" });
    defer gpa.free(ro2);
    try testing.expect(std.mem.indexOf(u8, ro2, "garbage-collected") != null);
    try testing.expect(!configfs.RealFs.face().exists(try std.fmt.bufPrint(&pb, "ports/{d}", .{shell_id})));
    for (rig.shares.items, 0..) |s, i| if (std.mem.eql(u8, s, nqn2)) {
        gpa.free(rig.shares.orderedRemove(i));
        break;
    };
    try expectNoResidue(rig, nqn2);
}

test "nvmet fidelity: adopt — A1: a hand-built foreign share with a small-int port id is connected, listed foreign, adopted with configfs untouched (the record carries the live uuid and the out-of-range id), re-adopt refuses, unshare removes the small-int port; A2: the ledger file deleted → list foreign → adopt (ledger_loss) → restore no-op; A3: a :fideli- NQN refuses [adopt_harness_owned]" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const fs = configfs.RealFs.face();
    // A1: hand-built through configfs (not the product's verb) on a small
    // port id outside both ranges — the run's own (`smallPortId`).
    var nb: [256]u8 = undefined;
    const hand = try std.fmt.bufPrint(&nb, "nqn.2026-10.example:hand-{d}", .{rig.pid});
    var bb: [linux.PATH_MAX]u8 = undefined;
    const backing = try std.fmt.bufPrint(&bb, "{s}/hand.img", .{rig.root});
    {
        const f = try Io.Dir.cwd().createFile(rig.io, backing, .{ .truncate = true });
        defer f.close(rig.io);
        try f.setLength(rig.io, 64 << 20);
    }
    // A tcp listener: a loop connect without an address reaches only the
    // FIRST loop port on the host, so a hand-built address-less loop port
    // would be unreachable beside any other (a concurrent run's); tcp
    // addresses the port by ip:port.
    const hand_port = try rig.tcpPort();
    var hl = try configfs.Listener.tcp("127.0.0.1", hand_port);
    hl.port_id = try smallPortId(fs, rig.pid);
    var hand_dir_b: [32]u8 = undefined;
    const hand_dir = try std.fmt.bufPrint(&hand_dir_b, "ports/{d}", .{hl.port_id});
    // The run's own namespace uuid: the host's nvme core ignores a
    // namespace whose uuid another subsystem already shows (a concurrent
    // run's hand share), so the pid rides its last four bytes.
    var hand_uuid: [16]u8 = .{ 0x7a, 0x7a, 0x7a, 0x7a, 0x11, 0x11, 0x41, 0x11, 0x81, 0x11, 1, 2, 0, 0, 0, 0 };
    std.mem.writeInt(u32, hand_uuid[12..16], @intCast(rig.pid), .big);
    _ = try configfs.apply(fs, .{ .subnqn = hand, .backing_path = backing, .ns_uuid = hand_uuid, .allow_hosts = &.{}, .listeners = &.{hl} });
    const hand_owned = try gpa.dupe(u8, hand);
    try rig.shares.append(gpa, hand_owned);
    const c = try rig.connect(hand, .tcp, hand_port, null, &.{});
    const lj = try rig.listJson();
    defer gpa.free(lj);
    try testing.expect(foreignLiveNames(lj, hand));
    var before = try configfs.walkLive(fs, gpa);
    defer before.deinit(gpa);
    const ao = try rig.sqzOk(&.{ "nvmeof", "adopt", hand });
    defer gpa.free(ao);
    try testing.expect(std.mem.indexOf(u8, ao, "adopted ") != null and std.mem.indexOf(u8, ao, "foreign") != null);
    var after = try configfs.walkLive(fs, gpa);
    defer after.deinit(gpa);
    // configfs untouched: the share and its port read as before.
    const hs_before = before.find(hand).?;
    const hs_after = after.find(hand).?;
    try testing.expectEqual(hs_before.listeners.len, hs_after.listeners.len);
    try testing.expectEqual(hs_before.listeners[0].port_id, hs_after.listeners[0].port_id);
    try testing.expectEqualSlices(u32, hs_before.nsids, hs_after.nsids);
    try testing.expect(before.ports.find(hl.port_id) != null and after.ports.find(hl.port_id) != null);
    var rec = (try rig.ledgerRecord(hand)).?;
    defer rec.deinit(gpa);
    try testing.expect(rec.adopted and rec.adopt_class == .foreign);
    try testing.expectEqual(hand_uuid, rec.ns_uuid);
    try testing.expectEqual(hl.port_id, rec.listeners[0].port_id);
    const ra = try rig.sqz(&.{ "nvmeof", "adopt", hand });
    defer rig.freeRun(ra);
    try testing.expect(!ra.term.success() and std.mem.indexOf(u8, ra.stderr, "[adopt_already_ledgered]") != null);
    try rig.roundTrip(c.dev());
    try rig.disconnect(&c);
    try rig.unshare(hand);
    try testing.expect(!fs.exists(hand_dir));
    try expectNoResidue(rig, hand);
    // A2: a product share, the ledger file deleted, adopt as ledger_loss.
    const own = try rig.share("lost", 64 << 20, .loop, 0);
    var lp: [linux.PATH_MAX]u8 = undefined;
    _ = linux.unlink(try std.fmt.bufPrintSentinel(&lp, "{s}/{s}", .{ rig.state, ledger.FILE_NAME }, 0));
    const lj2 = try rig.listJson();
    defer gpa.free(lj2);
    try testing.expect(foreignLiveNames(lj2, own));
    // A3: the harness marker refuses adoption.
    const r3 = try rig.sqz(&.{ "nvmeof", "adopt", own });
    defer rig.freeRun(r3);
    try testing.expect(!r3.term.success() and std.mem.indexOf(u8, r3.stderr, "[adopt_harness_owned]") != null);
    // The marked share lost its record: the harness tears its objects down
    // by the walk (adopt refused it by design).
    rig.teardownByWalk(own);
    for (rig.shares.items, 0..) |s, i| if (std.mem.eql(u8, s, own)) {
        gpa.free(rig.shares.orderedRemove(i));
        break;
    };
    // The ledger-loss class needs an unmarked product NQN on a tcp port of
    // the PRODUCT range (a harness port id refuses adoption): share it
    // with the product base, lose the ledger, adopt, restore, unshare.
    var env_prod = try rig.envWith(ident_a);
    defer env_prod.deinit();
    try env_prod.put(port_base_knob, "53000");
    var nb2: [256]u8 = undefined;
    const plain = try std.fmt.bufPrint(&nb2, "{s}{d}-plain", .{ configfs.OWNERSHIP_NQN_PREFIX, rig.pid });
    const plain_backing = try std.fmt.bufPrint(&bb, "{s}/plain.img", .{rig.root});
    const plain_owned = try gpa.dupe(u8, plain);
    try rig.shares.append(gpa, plain_owned);
    {
        var ppb: [8]u8 = undefined;
        const pp = try std.fmt.bufPrint(&ppb, "{d}", .{try rig.tcpPort()});
        const r = try rig.sqzEnv(&.{ "nvmeof", "share", "--subnqn", plain, "--ip", "127.0.0.1", "--port", pp, "--create-size", "67108864", plain_backing }, &env_prod);
        defer rig.freeRun(r);
        if (!r.term.success()) std.debug.print("\n--- plain share failed ---\n{s}\n", .{r.stderr});
        try testing.expect(r.term.success());
    }
    _ = linux.unlink(try std.fmt.bufPrintSentinel(&lp, "{s}/{s}", .{ rig.state, ledger.FILE_NAME }, 0));
    const ao2 = try rig.sqzOk(&.{ "nvmeof", "adopt", plain });
    defer gpa.free(ao2);
    try testing.expect(std.mem.indexOf(u8, ao2, "(ledger_loss") != null);
    const ro = try rig.sqzOk(&.{ "nvmeof", "restore" });
    defer gpa.free(ro);
    try testing.expect(std.mem.indexOf(u8, ro, "verified no-op") != null);
    try rig.unshare(plain);
    try expectNoResidue(rig, plain);
    try testing.expect(!fs.exists(try std.fmt.bufPrint(&nb2, "ports/{d}", .{configfs.firstCandidate(53000, "tcp:127.0.0.1:4470")})));
}

test "nvmet fidelity: pr-registrants — 64 loop connects (nr_io_queues 1) under 64 identities each register a key through their /dev/ng node; the product's two-step report reads regctl 64 and 64 + 64 × 64 bytes (past the 4 KiB a fixed read truncates at 63); cap 0; drained to 0" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const n_hosts: u32 = 64;
    const nqn = try rig.share("many", 64 << 20, .loop, 0);
    var conns: [n_hosts]Connected = undefined;
    var i: u32 = 0;
    while (i < n_hosts) : (i += 1) {
        var hb: [128]u8 = undefined;
        var ib: [64]u8 = undefined;
        const hostid = try std.fmt.bufPrint(&ib, "cccccccc-{x:0>4}-4ccc-8ccc-cccccccccccc", .{i});
        const hostnqn = try std.fmt.bufPrint(&hb, "{s}{s}", .{ initiator.HOSTNQN_UUID_PREFIX, hostid });
        conns[i] = try rig.connect(nqn, .loop, 0, .{ .hostnqn = hostnqn, .hostid = hostid }, &.{ "--nr-io-queues", "1" });
        const dev = switch (pr_linux.resolve(gpa, conns[i].dev())) {
            .device => |d| d,
            .none => return error.NotAnNvmeNamespace,
        };
        defer dev.deinit();
        var client = try pr.Client.init(gpa, dev.face(), dev.nsid, 0xC000_0000_0000_0000 | @as(u64, i));
        defer client.deinit();
        _ = try client.probeRescap();
        try testing.expectEqual(pr.LadderOutcome.registered, try client.registerLadder());
    }
    const rr = try rig.resvReportJson(conns[0].dev());
    defer gpa.free(rr);
    try testing.expectEqual(@as(?u64, n_hosts), json_scan.number(rr, "regctl"));
    try testing.expectEqual(@as(?u64, 64 + 64 * n_hosts), json_scan.number(rr, "report_bytes"));
    try testing.expectEqual(@as(?u64, 0), json_scan.number(rr, "registrant_cap"));
    // Drain: every registrant unregisters its own key.
    i = 0;
    while (i < n_hosts) : (i += 1) {
        const dev = switch (pr_linux.resolve(gpa, conns[i].dev())) {
            .device => |d| d,
            .none => return error.NotAnNvmeNamespace,
        };
        defer dev.deinit();
        var client = try pr.Client.init(gpa, dev.face(), dev.nsid, 0xC000_0000_0000_0000 | @as(u64, i));
        defer client.deinit();
        try client.unregister(0xC000_0000_0000_0000 | @as(u64, i));
    }
    const rr2 = try rig.resvReportJson(conns[0].dev());
    defer gpa.free(rr2);
    try testing.expectEqual(@as(?u64, 0), json_scan.number(rr2, "regctl"));
    i = 0;
    while (i < n_hosts) : (i += 1) try rig.disconnect(&conns[i]);
    try rig.unshare(nqn);
    try expectNoResidue(rig, nqn);
}

test "nvmet fidelity: loudfail + storage-list — the binary's refusals name their remediation (an unledgered unshare, --nr-io-queues 0 before any side effect, target stop, a missing backing, a '..' host); `storage list` names a connected namespace with its class; `target status` counts" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const r1 = try rig.sqz(&.{ "nvmeof", "unshare", "nqn.2026-10.io.squeezefs:fideli-never" });
    defer rig.freeRun(r1);
    try testing.expect(!r1.term.success() and std.mem.indexOf(u8, r1.stderr, "never tears down target objects it did not record") != null);
    const ctrls_before = try initiator.listControllers(gpa, initiator.SYSFS_ROOT);
    defer gpa.free(ctrls_before);
    const r2 = try rig.sqz(&.{ "nvmeof", "connect", "--transport", "loop", "--nr-io-queues", "0", "nqn.2026-10.io.squeezefs:fideli-never" });
    defer rig.freeRun(r2);
    try testing.expect(!r2.term.success() and std.mem.indexOf(u8, r2.stderr, "refused before any side effect") != null);
    const ctrls_after = try initiator.listControllers(gpa, initiator.SYSFS_ROOT);
    defer gpa.free(ctrls_after);
    try testing.expectEqual(ctrls_before.len, ctrls_after.len);
    const r3 = try rig.sqz(&.{ "nvmeof", "target", "stop" });
    defer rig.freeRun(r3);
    try testing.expect(!r3.term.success() and std.mem.indexOf(u8, r3.stderr, "not a process") != null);
    const r4 = try rig.sqz(&.{ "nvmeof", "share", "--transport", "loop", "/build/fideli-does-not-exist.img" });
    defer rig.freeRun(r4);
    try testing.expect(!r4.term.success() and std.mem.indexOf(u8, r4.stderr, "--create-size") != null);
    var bb: [linux.PATH_MAX]u8 = undefined;
    const backing = try std.fmt.bufPrint(&bb, "{s}/lf.img", .{rig.root});
    const r5 = try rig.sqz(&.{ "nvmeof", "share", "--transport", "loop", "--allow-host", "../x", "--create-size", "1048576", backing });
    defer rig.freeRun(r5);
    try testing.expect(!r5.term.success() and std.mem.indexOf(u8, r5.stderr, "--allow-host") != null);
    // storage list with a connected, formatted share.
    const nqn = try rig.share("st", meta_len, .loop, 0);
    const c = try rig.connect(nqn, .loop, 0, null, &.{});
    var mu: [64]u8 = undefined;
    const meta_uri = try std.fmt.bufPrint(&mu, "sqmeta://{s}", .{c.dev()});
    const fo = try rig.sqzOk(&.{ "format", "--single-writer", meta_uri });
    gpa.free(fo);
    const sl = try rig.sqzOk(&.{ "storage", "list", "--json" });
    defer gpa.free(sl);
    var needle: [128]u8 = undefined;
    try testing.expect(std.mem.indexOf(u8, sl, try std.fmt.bufPrint(&needle, "\"device\":\"{s}\"", .{c.dev()})) != null);
    try testing.expect(std.mem.indexOf(u8, sl, "\"class\":\"meta\"") != null);
    const sv = try rig.sqzOk(&.{ "storage", "validate", c.dev() });
    defer gpa.free(sv);
    try testing.expect(std.mem.indexOf(u8, sv, "squeezefs metadata member") != null and std.mem.indexOf(u8, sv, "RESCAP 0x") != null);
    const ts = try rig.sqzOk(&.{ "nvmeof", "target", "status", "--json" });
    defer gpa.free(ts);
    try testing.expect(json_scan.number(ts, "resv_enabled_namespaces").? >= 1);
    try rig.disconnect(&c);
    try rig.unshare(nqn);
    try expectNoResidue(rig, nqn);
}

const MetaSector = struct { sb: superblock.Superblock, gen: u64 };

fn metaSector(rig: *Rig, dev: []const u8) !MetaSector {
    _ = uring_fs.registerMetaDevice(rig.gpa, &rig.env, dev) catch return error.DirectOpenRefused;
    var res = try rig.pool.readAt(dev, 0, superblock.sector_len);
    defer res.deinit();
    const bytes = res.bytes();
    if (bytes.len < superblock.sector_len) return error.ShortRead;
    const decoded = superblock.classifySector0(bytes[0..superblock.sector_len], null) catch return error.Corrupt;
    switch (decoded) {
        .v5 => |sb| return .{ .sb = sb, .gen = superblock.sectorGeneration(bytes) },
        else => return error.Corrupt,
    }
}

/// Format's only live page is appender 0's Free page in slot 1 (layout 2,
/// host key 0). The other three slots stay blank. A planted layout-1 page
/// is the file-image unit's job.
fn expectAppender0V2(rig: *Rig, dev: []const u8, sb: superblock.Superblock) !void {
    const offs = appender_page.appender0PageOffsets(sb.journal.start);
    for (offs, 0..) |off, i| {
        var res = try rig.pool.readAt(dev, off, appender_page.PAGE_LEN);
        defer res.deinit();
        const buf = res.bytes();
        if (buf.len < appender_page.PAGE_LEN) return error.ShortRead;
        if (i == 1) {
            try testing.expectEqual(appender_page.LAYOUT_VERSION, std.mem.readInt(u16, buf[4..][0..2], .little));
            try testing.expectEqual(@as(u64, 0), std.mem.readInt(u64, buf[appender_page.HOST_KEY_OFF..][0..8], .little));
        } else {
            try testing.expect(std.mem.allEqual(u8, buf[0..appender_page.PAGE_LEN], 0));
        }
    }
}

test "nvmet fidelity: pr5 F8 — a set formatted without bit 4, reserved WERO by the pr legs, is refused by name and converted (decision 0004 §8.2)" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const ports = try rig.servicePorts(transport);
    const meta_nqn = try rig.share("f8meta", meta_len, transport, ports[0]);
    const data_nqn = try rig.share("f8data", data_len, transport, ports[1]);
    const cm = try rig.connect(meta_nqn, transport, ports[0], null, &.{});
    const cd = try rig.connect(data_nqn, transport, ports[1], null, &.{});
    var mu: [64]u8 = undefined;
    var du: [64]u8 = undefined;
    const meta_uri = try std.fmt.bufPrint(&mu, "sqmeta://{s}", .{cm.dev()});
    const data_uri = try std.fmt.bufPrint(&du, "sqdata://{s}", .{cd.dev()});
    var fmt_env = try rig.envWithKnob("SQUEEZEFS_TEST_FORMAT_WITHOUT_META_WEAR", "1");
    defer fmt_env.deinit();
    const fmt_r = try rig.sqzEnv(&.{ "format", meta_uri, data_uri }, &fmt_env);
    defer rig.freeRun(fmt_r);
    if (!fmt_r.term.success()) {
        std.debug.print("\n--- format failed ({f}) ---\n{s}\n{s}\n", .{ fmt_r.term, fmt_r.stdout, fmt_r.stderr });
        return error.VerbFailed;
    }
    try testing.expect(std.mem.indexOf(u8, fmt_r.stdout, "data volumes 1") != null);
    try rig.disconnect(&cd);

    // The pr-legs key on a second host. The same host would be this host's
    // stale key: convert-pr's register ladder would unregister it before
    // the reservation is retyped.
    const cm_b = try rig.connect(meta_nqn, transport, 0, ident_b, &.{});
    const dev_b = switch (pr_linux.resolve(gpa, cm_b.dev())) {
        .device => |d| d,
        .none => return error.NotAnNvmeNamespace,
    };
    const holder = try gpa.create(pr.Client);
    holder.* = pr.Client.init(gpa, dev_b.face(), dev_b.nsid, pr_legs.key_a1) catch |e| {
        gpa.destroy(holder);
        dev_b.deinit();
        return e;
    };
    var hold_open = true;
    defer if (hold_open) {
        holder.deinit();
        gpa.destroy(holder);
        dev_b.deinit();
    };
    try fencing.acquireManagerHold(holder);
    var key_txt: [16]u8 = undefined;
    const key_hex = std.fmt.bufPrint(&key_txt, "{x:0>16}", .{pr_legs.key_a1}) catch unreachable;
    const before = try metaSector(rig, cm.dev());
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        std.debug.print("\n--- F8: before mount rtype {?d} regctl {?d} holder {s} bit4 {} gen {d} ---\n", .{
            json_scan.number(rr, "rtype"),
            json_scan.number(rr, "regctl"),
            json_scan.string(rr, "holder_key") orelse "none",
            before.sb.metaPrAllRegistrantsStamped(),
            before.gen,
        });
        try testing.expect(before.sb.symmetricPlaneStamped());
        try testing.expect(!before.sb.metaPrAllRegistrantsStamped());
        try testing.expectEqual(@as(?u64, nvme.RTYPE_WERO), json_scan.number(rr, "rtype"));
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
        try testing.expectEqualStrings(key_hex, json_scan.string(rr, "holder_key") orelse return error.StatMissing);
    }

    const m = try rig.spawnMount("f8", meta_uri, null, &.{});
    try testing.expect(!try readyOrDead(rig, m));
    const dm = &rig.daemons.items[m];
    const term = try dm.child.wait(rig.io);
    dm.reaped = true;
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
    const text = try rig.readLog(m);
    defer gpa.free(text);
    var needle: [160]u8 = undefined;
    const named = try std.fmt.bufPrint(&needle, "squeezefs claim convert-pr sqmeta://{s} --all-mounts-down", .{cm.dev()});
    if (std.mem.indexOf(u8, text, named) == null or std.mem.indexOf(u8, text, "no META_PR_ALL_REGISTRANTS") == null) std.debug.print("\n--- the refused mount's log ---\n{s}\n", .{text});
    try testing.expect(std.mem.indexOf(u8, text, named) != null);
    try testing.expect(std.mem.indexOf(u8, text, "no META_PR_ALL_REGISTRANTS") != null);
    try testing.expect(std.mem.indexOf(u8, text, "ready: ") == null);

    const converted = try rig.sqzOk(&.{ "claim", "convert-pr", "--all-mounts-down", meta_uri });
    defer gpa.free(converted);
    try testing.expect(std.mem.indexOf(u8, converted, "converted to META_PR_ALL_REGISTRANTS (decision 0004 §6.4)") != null);
    const after = try metaSector(rig, cm.dev());
    {
        const rr = try rig.resvReportJson(cm.dev());
        defer gpa.free(rr);
        std.debug.print("\n--- F8: converted rtype {?d} regctl {?d} holder {s} bit4 {} gen {d} -> {d} ---\n", .{
            json_scan.number(rr, "rtype"),
            json_scan.number(rr, "regctl"),
            json_scan.string(rr, "holder_key") orelse "none",
            after.sb.metaPrAllRegistrantsStamped(),
            before.gen,
            after.gen,
        });
        try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
        try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
        try testing.expect(std.mem.indexOf(u8, rr, key_hex) == null);
    }
    try testing.expect(after.sb.metaPrAllRegistrantsStamped());
    try testing.expect(after.gen > before.gen);
    try expectAppender0V2(rig, cm.dev(), after.sb);

    const again_out = try rig.sqzOk(&.{ "claim", "convert-pr", "--all-mounts-down", meta_uri });
    defer gpa.free(again_out);
    try testing.expect(std.mem.indexOf(u8, again_out, "already META_PR_ALL_REGISTRANTS — nothing to convert") != null);
    const again = try metaSector(rig, cm.dev());
    try testing.expect(again.sb.metaPrAllRegistrantsStamped());
    try testing.expectEqual(after.gen, again.gen);

    holder.deinit();
    gpa.destroy(holder);
    dev_b.deinit();
    hold_open = false;
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(data_nqn);
    try rig.unshare(meta_nqn);
    try expectNoResidue(rig, meta_nqn);
    try expectNoResidue(rig, data_nqn);
}

test "nvmet fidelity: pr5 F11 — a successor beside a live joiner on its host (decision 0004 §8.2, §4.4.3) — M (host A) manages, JB (host B) writes and fsyncs; M is SIGSTOPped past the claim TTL; S mounts on host B beside JB: step 3 adopts host B (pr_host_adoptions 1, pr_host_registrations 0) and one preempt-all (writer_guard_preempt_alls 1) removes only the other host (writer_guard_preempt_all_victims 1), leaving WEAR (rtype 5, regctl 1); JB's key never leaves and JB is not refused (writer_guard_fenced 0, data_pr_refusals_held 0, data_pr_write_refusals 0, data_pr_succession_reregistrations 0, no succession re-registration); JB reads its bytes, a later write lands, and the window settles early" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f11", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    const m = try rig.spawnMount("f11-m", set.metaUri(), null, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    const jb = try rig.spawnMount("f11-jb", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(jb, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, jb, "mkdir djb && echo jb > djb/jb && sync -d djb/jb"));
    const key_jb = try statString(rig, jb, "pr_key");
    defer gpa.free(key_jb);
    {
        const j0 = try rig.stats(jb);
        defer gpa.free(j0);
        try testing.expectEqual(@as(u64, 1), try statNumber(j0, "pr_host_registrations"));
        try testing.expectEqual(@as(u64, 0), try statNumber(j0, "pr_host_adoptions"));
    }
    const before = try rig.resvReportJson(cm.dev());
    defer gpa.free(before);
    std.debug.print("\n--- F11: before S rtype {?d} regctl {?d} key {s} ---\n", .{
        json_scan.number(before, "rtype"),
        json_scan.number(before, "regctl"),
        key_jb,
    });
    try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(before, "rtype"));
    try testing.expectEqual(@as(?u64, 2), json_scan.number(before, "regctl"));
    if (std.mem.indexOf(u8, before, key_jb) == null) {
        std.debug.print("\n--- F11: JB's key {s} is absent before S ---\n{s}\n", .{ key_jb, before });
        return error.JbKeyAbsent;
    }
    const pid_m = rig.daemons.items[m].pid;
    _ = linux.kill(pid_m, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    // S and JB share host B's controller. Step 3 finds that host registered.
    const s = try rig.spawnMount("f11-s", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    {
        const seen = try rig.onMount(s, "cat djb/jb");
        defer gpa.free(seen);
        try testing.expectEqualStrings("jb\n", seen);
    }
    const rr = try rig.resvReportJson(cm.dev());
    defer gpa.free(rr);
    const ss = try rig.stats(s);
    defer gpa.free(ss);
    std.debug.print("\n--- F11: after S rtype {?d} regctl {?d} preempt_alls {?d} victims {?d} adoptions {?d} registrations {?d} ---\n", .{
        json_scan.number(rr, "rtype"),
        json_scan.number(rr, "regctl"),
        json_scan.number(ss, "writer_guard_preempt_alls"),
        json_scan.number(ss, "writer_guard_preempt_all_victims"),
        json_scan.number(ss, "pr_host_adoptions"),
        json_scan.number(ss, "pr_host_registrations"),
    });
    try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
    // Host A is the only other host id. Host B stays, one registrant.
    try testing.expectEqual(@as(?u64, 1), json_scan.number(rr, "regctl"));
    try testing.expectEqual(@as(u64, 1), try statNumber(ss, "writer_guard_preempt_alls"));
    try testing.expectEqual(@as(u64, 1), try statNumber(ss, "writer_guard_preempt_all_victims"));
    try testing.expectEqual(@as(u64, 1), try statNumber(ss, "pr_host_adoptions"));
    try testing.expectEqual(@as(u64, 0), try statNumber(ss, "pr_host_registrations"));
    try testing.expectEqual(@as(u64, 0), try statNumber(ss, "pr_stale_sibling_kills"));
    if (std.mem.indexOf(u8, rr, key_jb) == null) {
        std.debug.print("\n--- F11: JB's key {s} left the report (regctl {?d}) ---\n{s}\n", .{ key_jb, json_scan.number(rr, "regctl"), rr });
        return error.JbKeyAbsent;
    }
    const seen = rig.onMount(jb, "timeout 70 cat djb/jb") catch |e| {
        printLogNeedles(rig, rig.daemons.items[jb].log_path);
        printLogTailFile(rig, rig.daemons.items[jb].log_path, 40);
        return e;
    };
    defer gpa.free(seen);
    if (!std.mem.eql(u8, seen, "jb\n")) {
        std.debug.print("\n--- F11 JB read {s} ---\n", .{seen});
        printLogNeedles(rig, rig.daemons.items[jb].log_path);
        return error.JbBytesLost;
    }
    // Membership cadence is 5 s. JB is already registered, so the window
    // settles on the re-assert and the park does not stick.
    const settle_deadline = clock.monotonicNs() + 12 * std.time.ns_per_s;
    var early: u64 = 0;
    var settled: u64 = 0;
    var parked: u64 = 0;
    while (true) {
        const st = try rig.stats(s);
        early = json_scan.number(st, "writer_guard_succession_early_settles") orelse 0;
        settled = json_scan.number(st, "writer_guard_succession_settles") orelse 0;
        gpa.free(st);
        const js = try rig.stats(jb);
        parked = json_scan.number(js, "appender_parked") orelse 1;
        gpa.free(js);
        if (early >= 1 and settled >= 1 and parked == 0) break;
        if (clock.monotonicNs() >= settle_deadline) {
            std.debug.print("\n--- F11: window did not settle with JB running (early {d}, settles {d}, parked {d}) ---\n", .{ early, settled, parked });
            printLogNeedles(rig, rig.daemons.items[jb].log_path);
            printLogNeedles(rig, rig.daemons.items[s].log_path);
            printLogTailFile(rig, rig.daemons.items[s].log_path, 40);
            printLogTailFile(rig, rig.daemons.items[jb].log_path, 40);
            return error.NoEarlySettle;
        }
        sleepMs(200);
    }
    if (!try scriptSucceeds(rig, jb, "timeout 30 sh -c 'echo more >> djb/jb && sync -d djb/jb'")) {
        printLogNeedles(rig, rig.daemons.items[jb].log_path);
        printLogTailFile(rig, rig.daemons.items[jb].log_path, 40);
        return error.JbWriteRefused;
    }
    {
        const more = try rig.onMount(jb, "timeout 30 cat djb/jb");
        defer gpa.free(more);
        try testing.expectEqualStrings("jb\nmore\n", more);
    }
    const j_end = try rig.stats(jb);
    defer gpa.free(j_end);
    std.debug.print("\n--- F11 JB: fenced {?d} refusals_held {?d} write_refusals {?d} succession_rereg {?d} registrations {?d} kills {?d} parked {?d} ---\n", .{
        json_scan.number(j_end, "writer_guard_fenced"),
        json_scan.number(j_end, "data_pr_refusals_held"),
        json_scan.number(j_end, "data_pr_write_refusals"),
        json_scan.number(j_end, "data_pr_succession_reregistrations"),
        json_scan.number(j_end, "pr_host_registrations"),
        json_scan.number(j_end, "pr_stale_sibling_kills"),
        json_scan.number(j_end, "appender_parked"),
    });
    try testing.expectEqual(@as(u64, 0), try statNumber(j_end, "writer_guard_fenced"));
    try testing.expectEqual(@as(u64, 0), try statNumber(j_end, "data_pr_refusals_held"));
    try testing.expectEqual(@as(u64, 0), try statNumber(j_end, "data_pr_write_refusals"));
    try testing.expectEqual(@as(u64, 0), try statNumber(j_end, "data_pr_succession_reregistrations"));
    try testing.expectEqual(@as(u64, 1), try statNumber(j_end, "pr_host_registrations"));
    try testing.expectEqual(@as(u64, 0), try statNumber(j_end, "pr_stale_sibling_kills"));
    try testing.expectEqual(@as(u64, 0), try statNumber(j_end, "appender_parked"));
    const jb_log = try rig.readLog(jb);
    defer gpa.free(jb_log);
    if (std.mem.indexOf(u8, jb_log, "re-registered this host") != null) {
        printLogNeedles(rig, rig.daemons.items[jb].log_path);
        return error.JbReregistered;
    }
    const dst = try rig.stats(s);
    defer gpa.free(dst);
    const debt = json_scan.number(dst, "data_pr_debt_preempts") orelse 0;
    const reconciled = json_scan.number(dst, "data_pr_reconcile_preempts") orelse 0;
    std.debug.print("\n--- F11 debt: data_pr_debt_preempts {d}, data_pr_reconcile_preempts {d} ---\n", .{ debt, reconciled });
    if (debt < 1 or reconciled != 0) printLogTailFile(rig, rig.daemons.items[s].log_path, 50);
    try testing.expect(debt >= 1);
    try testing.expectEqual(@as(u64, 0), reconciled);
    const rr_end = try rig.resvReportJson(cm.dev());
    defer gpa.free(rr_end);
    if (std.mem.indexOf(u8, rr_end, key_jb) == null) {
        std.debug.print("\n--- F11: JB's key {s} left after the write (regctl {?d}) ---\n{s}\n", .{ key_jb, json_scan.number(rr_end, "regctl"), rr_end });
        return error.JbKeyAbsent;
    }
    try testing.expectEqual(@as(?u64, 1), json_scan.number(rr_end, "regctl"));
    try rig.umount(jb);
    try rig.kill9(m);
    try rig.umount(s);
    const bound = try bindDataForFsck(rig, &set, transport);
    defer if (bound) {
        var stored_buf: [64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0)) |stored_z| {
            _ = linux.umount2(stored_z.ptr, linux.MNT.DETACH);
        } else |_| {}
    };
    const fsck = try rig.sqz(&.{ "fsck", "--offline", "--scrub", set.metaUri() });
    defer rig.freeRun(fsck);
    if (!fsck.term.success() or std.mem.indexOf(u8, fsck.stdout, "findings: 0 (clean)") == null) {
        std.debug.print("\n--- fsck --offline --scrub ({f}) ---\n{s}\n--- stderr ---\n{s}\n", .{ fsck.term, fsck.stdout, fsck.stderr });
        return error.FsckNotClean;
    }
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

test "nvmet fidelity: pr5 F13 — a registry-blind superseded manager (decision 0004 §8.2, review issue 3) — M0's host-registry directory is not JA's (SQUEEZEFS_TEST_HOST_REGISTRY_DIR pointed elsewhere for M0); S binds; JA re-registers host A and does not kill M0 (pr_stale_sibling_kills 0); M0 resumed fails its page check at its first beat (writer_guard_identity_failures 1) and issues no recovery or reconcile mutation" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport = rig.hostTransport(.loop);
    const set = try symmetricSet(rig, "f13", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    // A different directory from the rig's `{root}/hosts`. The seam exempts
    // the registry-root comparison; JA's rule then cannot see M0's line.
    var blind_buf: [linux.PATH_MAX]u8 = undefined;
    const blind = try std.fmt.bufPrintSentinel(&blind_buf, "{s}/hosts-m0", .{rig.root}, 0);
    const mk = linux.errno(linux.mkdir(blind.ptr, 0o755));
    if (mk != .SUCCESS and mk != .EXIST) return error.BlindDir;
    var env_m0 = try rig.envWithKnob("SQUEEZEFS_TEST_HOST_REGISTRY_DIR", blind);
    defer env_m0.deinit();
    const m0 = try rig.spawnMountEnv("f13-m0", set.metaUri(), &env_m0, &.{});
    try rig.awaitLog(m0, "ready: ", ready_wait_ns);
    try testing.expect(try scriptSucceeds(rig, m0, "echo m0 > f13 && sync -d f13"));
    const ja = try rig.spawnMount("f13-ja", set.metaUri(), null, &.{});
    try rig.awaitLog(ja, "ready: ", ready_wait_ns);
    const before = try rig.resvReportJson(cm.dev());
    defer gpa.free(before);
    std.debug.print("\n--- F13: before S rtype {?d} regctl {?d} ---\n", .{
        json_scan.number(before, "rtype"),
        json_scan.number(before, "regctl"),
    });
    try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(before, "rtype"));
    // M0 and JA share host A's one registration.
    try testing.expectEqual(@as(?u64, 1), json_scan.number(before, "regctl"));
    // Frozen until CONT, so these cannot move across the takeover.
    const pre = try rig.stats(m0);
    defer gpa.free(pre);
    try testing.expectEqual(@as(u64, 0), try statNumber(pre, "writer_guard_identity_failures"));
    try testing.expectEqual(@as(u64, 0), try statNumber(pre, "writer_guard_fenced"));
    const mutation_names = [_][]const u8{
        "appender_recovery_preempts",
        "appender_recovery_refences",
        "appender_recovery_keys_absent",
        "appender_recovery_own_key_guards",
        "pr_preempts_unheld_refused",
        "meta_pr_preempt_kept",
        "data_pr_preempts",
        "data_pr_debt_preempts",
        "data_pr_reconcile_preempts",
        "writer_guard_pr_reacquires",
        "writer_guard_fenced",
        "writer_guard_preempt_alls",
        "writer_guard_identity_unreadable_beats",
    };
    var frozen: [mutation_names.len]u64 = undefined;
    for (mutation_names, 0..) |name, i| {
        frozen[i] = try statNumber(pre, name);
    }
    try rig.signal(m0, .STOP);
    sleepMs(lease_clock.T_OWNER_MS + 5_000);
    const s = try rig.spawnMount("f13-s", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    {
        const seen = try rig.onMount(s, "cat f13");
        defer gpa.free(seen);
        try testing.expectEqualStrings("m0\n", seen);
    }
    const key_s = try statString(rig, s, "pr_key");
    defer gpa.free(key_s);
    const ss = try rig.stats(s);
    defer gpa.free(ss);
    std.debug.print("\n--- F13: S bound preempt_alls {?d} victims {?d} ---\n", .{
        json_scan.number(ss, "writer_guard_preempt_alls"),
        json_scan.number(ss, "writer_guard_preempt_all_victims"),
    });
    try testing.expectEqual(@as(u64, 1), try statNumber(ss, "writer_guard_preempt_alls"));
    try testing.expectEqual(@as(u64, 1), try statNumber(ss, "writer_guard_preempt_all_victims"));
    // CONT before this log is F3: the device refuses an unregistered host.
    // The log is JA's metadata rule, after it has re-registered host A.
    try rig.awaitLog(ja, "after a succession", g2_wait_ns);
    const jst = try rig.stats(ja);
    defer gpa.free(jst);
    const kills = try statNumber(jst, "pr_stale_sibling_kills");
    const parked = try statNumber(jst, "appender_parked");
    std.debug.print("\n--- F13: JA re-registered kills {d} parked {d} ---\n", .{ kills, parked });
    if (kills != 0 or !rig.daemonAlive(m0)) {
        rig.printLogTail(ja, 40);
        return error.RuleSawM0;
    }
    if (parked != 0) {
        const jp = try rig.awaitStat(ja, "appender_parked", 0, 15 * std.time.ns_per_s);
        defer gpa.free(jp);
        try testing.expectEqual(@as(u64, 0), try statNumber(jp, "appender_parked"));
    }
    try rig.signal(m0, .CONT);
    const st = try rig.awaitStat(m0, "writer_guard_identity_failures", 1, 30 * std.time.ns_per_s);
    defer gpa.free(st);
    const failures = try statNumber(st, "writer_guard_identity_failures");
    std.debug.print("\n--- F13: M0 identity_failures {d} unreadable {d} fenced {d} recovery_preempts {d} reconcile {d} ---\n", .{
        failures,
        json_scan.number(st, "writer_guard_identity_unreadable_beats") orelse 0,
        json_scan.number(st, "writer_guard_fenced") orelse 0,
        json_scan.number(st, "appender_recovery_preempts") orelse 0,
        json_scan.number(st, "data_pr_reconcile_preempts") orelse 0,
    });
    try testing.expectEqual(@as(u64, 1), failures);
    for (mutation_names, 0..) |name, i| {
        const got = try statNumber(st, name);
        if (got != frozen[i]) {
            std.debug.print("\n--- F13: {s} moved {d} -> {d} ---\n", .{ name, frozen[i], got });
            rig.printLogTail(m0, 40);
            return error.MutationIssued;
        }
    }
    // One heartbeat past the fail-stop: a mutation the page check did not
    // gate would land on the next poll.
    const quiet_deadline = clock.monotonicNs() + 12 * std.time.ns_per_s;
    var quiet_err: ?anyerror = null;
    while (clock.monotonicNs() < quiet_deadline) {
        const cur = rig.stats(m0) catch |e| {
            quiet_err = e;
            sleepMs(200);
            continue;
        };
        defer gpa.free(cur);
        quiet_err = null;
        if (try statNumber(cur, "writer_guard_identity_failures") != 1) return error.IdentityFailuresMoved;
        for (mutation_names, 0..) |name, i| {
            const got = try statNumber(cur, name);
            if (got != frozen[i]) {
                std.debug.print("\n--- F13: {s} moved {d} -> {d} after the fail-stop ---\n", .{ name, frozen[i], got });
                rig.printLogTail(m0, 40);
                return error.MutationIssued;
            }
        }
        sleepMs(500);
    }
    if (quiet_err != null) return error.StatsUnreadable;
    const rr = try rig.resvReportJson(cm.dev());
    defer gpa.free(rr);
    std.debug.print("\n--- F13: after resume rtype {?d} regctl {?d} ---\n", .{
        json_scan.number(rr, "rtype"),
        json_scan.number(rr, "regctl"),
    });
    try testing.expectEqual(@as(?u64, nvme.RTYPE_WEAR), json_scan.number(rr, "rtype"));
    // Host A is back (JA) and host B stayed. M0 did not unregister S.
    try testing.expectEqual(@as(?u64, 2), json_scan.number(rr, "regctl"));
    if (std.mem.indexOf(u8, rr, key_s) == null) {
        std.debug.print("\n--- F13: S's key {s} left the report ---\n{s}\n", .{ key_s, rr });
        return error.SuccessorUnregistered;
    }
    try rig.umount(ja);
    try rig.kill9(m0);
    try rig.umount(s);
    const bound = try bindDataForFsck(rig, &set, transport);
    defer if (bound) {
        var stored_buf: [64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0)) |stored_z| {
            _ = linux.umount2(stored_z.ptr, linux.MNT.DETACH);
        } else |_| {}
    };
    const fsck = try rig.sqz(&.{ "fsck", "--offline", "--scrub", set.metaUri() });
    defer rig.freeRun(fsck);
    if (!fsck.term.success() or std.mem.indexOf(u8, fsck.stdout, "findings: 0 (clean)") == null) {
        std.debug.print("\n--- fsck --offline --scrub ({f}) ---\n{s}\n--- stderr ---\n{s}\n", .{ fsck.term, fsck.stdout, fsck.stderr });
        return error.FsckNotClean;
    }
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

/// The slot cadence's view when a row waited in vain for its handover
/// attempt (F12, F14): the counters the cadence moves and J's slot-lease
/// and membership needles (the rig deletes its directory afterwards).
fn printNoHandoverDiagnostics(rig: *Rig, j: usize, label: []const u8) void {
    const names = [_][]const u8{ "slot_rotor", "slot_acquires", "slot_forced_shrinks", "slot_lru_releases", "slot_handovers", "slot_handover_deferrals", "slot_offers", "slot_door_parks", "slot_door_resumed", "slot_cadence_passes", "slot_cadence_idle_candidates", "slot_cadence_release_attempts", "slot_cadence_busy", "slot_cadence_smo_waits", "slot_handover_drains_under_park", "fuse_times_drain_lock_busy", "joined_ring_grows", "joined_ring_grow_deferrals", "meta_kv_journal_full_stalls", "meta_conveyor_must_not_wait_refusals" };
    std.debug.print("\n--- {s}: the cadence's words:", .{label});
    for (names) |name| std.debug.print(" {s} {d}", .{ name, f12Stat(rig, j, name) catch 0 });
    std.debug.print(" ---\n", .{});
    printLogNeedles(rig, rig.daemons.items[j].log_path);
    // A cadence pass in flight (`slot_cadence_busy` 1) is stuck in its
    // release attempt: J's threads name the step (2026-12-04, F14).
    const d = rig.daemons.items[j];
    if (!d.reaped and d.host == .local) testkit_threads.printWedge(rig.io, "j", d.pid, d.log_path, rig.gpa);
}

fn f12Stat(rig: *Rig, d: usize, key: []const u8) !u64 {
    const text = try rig.stats(d);
    defer rig.gpa.free(text);
    return statNumber(text, key);
}

fn f12LogHas(rig: *Rig, d: usize, needle: []const u8) !bool {
    const text = try rig.readLog(d);
    defer rig.gpa.free(text);
    return std.mem.indexOf(u8, text, needle) != null;
}

/// SIGSTOP is visible as `T` after the last syscall. A GrowRing already in
/// the manager completes until then and can spend the stall.
fn f12Stopped(pid: linux.pid_t) bool {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return false;
    const fd = linux.open(path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(fd));
    var buf: [512]u8 = undefined;
    const n = linux.read(@intCast(fd), &buf, buf.len);
    if (linux.errno(n) != .SUCCESS or n == 0) return false;
    const text = buf[0..n];
    const paren = std.mem.lastIndexOfScalar(u8, text, ')') orelse return false;
    if (paren + 2 >= text.len) return false;
    return text[paren + 2] == 'T';
}

fn f12Burst(mp: [:0]const u8, stop: *std.atomic.Value(bool), tag: u8) void {
    var blob: [8192]u8 = @splat('y');
    var path_buf: [linux.PATH_MAX]u8 = undefined;
    var i: usize = 0;
    while (!stop.load(.acquire) and i < 2000) : (i += 1) {
        const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/mine/q{d}-{d}", .{ mp, tag, i }, 0) catch return;
        const fd = linux.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o644);
        if (linux.errno(fd) != .SUCCESS) continue;
        _ = linux.close(@intCast(fd));
        _ = linux.setxattr(path.ptr, "user.q", &blob, blob.len, 0);
    }
}

const F12Read = struct {
    path: [*:0]const u8,
    done: std.atomic.Value(bool) = .init(false),
    n: usize = 0,
    err: u16 = 0,
    buf: [60_000]u8 = undefined,

    fn go(self: *F12Read) void {
        const rc = linux.getxattr(self.path, "user.p", &self.buf, self.buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => self.n = rc,
            else => |e| self.err = @backingInt(e),
        }
        self.done.store(true, .release);
    }
};

test "nvmet fidelity: pr5 F12 — a member held unregistered through a slot handover, a GrowRing and a node read (decision 0004 §8.2) — the joiner stays unregistered while the hold file exists; the handover, the growth drain and the cache-miss read meet that window and complete after the file is removed; no FAILED latch, no noteFailure move, no EIO" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f12", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, 0, ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});

    var hold_buf: [linux.PATH_MAX]u8 = undefined;
    const hold = try std.fmt.bufPrintSentinel(&hold_buf, "{s}/f12-reassert-hold", .{rig.root}, 0);
    const hf = try Io.Dir.cwd().createFile(rig.io, hold, .{ .truncate = true });
    hf.close(rig.io);

    const m = try rig.spawnMount("f12-m", set.metaUri(), null, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    try env_j.put("SQUEEZEFS_TEST_SUCCESSION_REASSERT_HOLD", hold);
    try env_j.put("SQUEEZEFS_SYM_MINT_SLOTS", "1");
    try env_j.put("SQUEEZEFS_SYM_T_IDLE_MS", "80000");
    try env_j.put("SQUEEZEFS_META_NODE_CACHE_MB", "1");
    const j = try rig.spawnMountEnv("f12-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);

    var read_started = false;
    var read_joined = false;
    var read_slot: F12Read = undefined;
    var read_th: std.Thread = undefined;
    defer if (read_started and !read_joined) {
        _ = linux.kill(rig.daemons.items[j].pid, .KILL);
        read_th.join();
    };
    var burst_stop = std.atomic.Value(bool).init(false);
    var burst_th: [4]std.Thread = undefined;
    var burst_n: usize = 0;
    var burst_joined = false;
    defer if (!burst_joined) {
        burst_stop.store(true, .release);
        if (burst_n != 0) _ = linux.kill(rig.daemons.items[j].pid, .KILL);
        for (burst_th[0..burst_n]) |t| t.join();
    };

    const leases0 = try f12Stat(rig, j, "slot_leases_held");
    const fill =
        \\mkdir -p mine && python3 -c '
        \\import os, time
        \\blob = b"x"*60000
        \\def put(p):
        \\    fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o644)
        \\    os.close(fd)
        \\    os.setxattr(p, "user.p", blob)
        \\    time.sleep(0.1)
        \\put("mine/t")
        \\for i in range(40):
        \\    put("mine/f%d" % i)
        \\' && sync -f mine
    ;
    const filled = try std.process.run(rig.gpa, rig.io, .{ .argv = &.{ "sh", "-c", fill }, .cwd = .{ .path = rig.daemons.items[j].mp }, .environ_map = &rig.env });
    defer rig.freeRun(filled);
    if (!filled.term.success()) {
        std.debug.print("\n--- F12 fill failed ({f}) ---\n{s}\n{s}\n", .{ filled.term, filled.stdout, filled.stderr });
        rig.printLogTail(j, 40);
        // A fill's create that met a slot move that never resolved (EIO after
        // 90 s, 2026-12-05 22:59Z): the cadence's counters and J's threads
        // and parked fibers, as for the no-handover miss.
        printNoHandoverDiagnostics(rig, j, "F12");
        return error.FillFailed;
    }
    var overflows = try f12Stat(rig, j, "affinity_ceiling_overflows");
    var spills = try f12Stat(rig, j, "affinity_ceiling_spills");
    var evicted = try f12Stat(rig, j, "meta_kv_node_cache_evictions");
    var leases = try f12Stat(rig, j, "slot_leases_held");
    if ((overflows < 1 and spills < 1) or evicted < 1 or leases <= leases0) {
        const more =
            \\python3 -c '
            \\import os, time
            \\blob = b"x"*60000
            \\for i in range(40, 120):
            \\    p = "mine/e%d" % i
            \\    fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o644)
            \\    os.close(fd)
            \\    os.setxattr(p, "user.p", blob)
            \\    time.sleep(0.1)
            \\' && sync -f mine
        ;
        const again = try std.process.run(rig.gpa, rig.io, .{ .argv = &.{ "sh", "-c", more }, .cwd = .{ .path = rig.daemons.items[j].mp }, .environ_map = &rig.env });
        defer rig.freeRun(again);
        if (!again.term.success()) {
            std.debug.print("\n--- F12 second fill failed ({f}) ---\n{s}\n{s}\n", .{ again.term, again.stdout, again.stderr });
            printNoHandoverDiagnostics(rig, j, "F12");
            return error.FillFailed;
        }
        overflows = try f12Stat(rig, j, "affinity_ceiling_overflows");
        spills = try f12Stat(rig, j, "affinity_ceiling_spills");
        evicted = try f12Stat(rig, j, "meta_kv_node_cache_evictions");
        leases = try f12Stat(rig, j, "slot_leases_held");
    }
    std.debug.print("\n--- F12 fill: overflows {d} spills {d} evictions {d} leases {d} -> {d} ---\n", .{ overflows, spills, evicted, leases0, leases });
    if (overflows < 1 and spills < 1) {
        rig.printLogTail(j, 30);
        return error.SpillMissed;
    }
    if (evicted < 1) return error.NodeNotEvicted;
    if (leases <= leases0) return error.SpillMissed;

    // A fast fill's EWMA derives the 16 MiB ceiling. There a stall is
    // consumed and the window never sees an ask. Wait out grows that the
    // paced fill already decided, then stop the manager before the burst.
    var grows0 = try f12Stat(rig, j, "joined_ring_grows");
    var stable: u8 = 0;
    const settle_deadline = clock.monotonicNs() + 5 * std.time.ns_per_s;
    while (stable < 2 and clock.monotonicNs() < settle_deadline) {
        sleepMs(400);
        const g = f12Stat(rig, j, "joined_ring_grows") catch grows0;
        if (g == grows0) {
            stable += 1;
        } else {
            grows0 = g;
            stable = 0;
        }
    }
    if (try f12LogHas(rig, j, "16777216 B")) {
        rig.printLogTail(j, 20);
        return error.GrowthBeforeWindow;
    }
    const stalls0 = try f12Stat(rig, j, "meta_kv_journal_full_stalls");
    const stop_ns = clock.monotonicNs();
    _ = linux.kill(rig.daemons.items[m].pid, .STOP);
    const stop_deadline = clock.monotonicNs() + 2 * std.time.ns_per_s;
    while (!f12Stopped(rig.daemons.items[m].pid) and clock.monotonicNs() < stop_deadline) sleepMs(20);
    if (!f12Stopped(rig.daemons.items[m].pid)) {
        std.debug.print("\n--- F12: manager did not reach state T ---\n", .{});
        return error.GrowthNotDue;
    }
    for (0..4) |tag| {
        burst_th[burst_n] = try std.Thread.spawn(.{}, f12Burst, .{ rig.daemons.items[j].mp, &burst_stop, @as(u8, @intCast(tag)) });
        burst_n += 1;
    }
    const burst_deadline = clock.monotonicNs() + 20 * std.time.ns_per_s;
    var stalls = stalls0;
    while (stalls == stalls0 and clock.monotonicNs() < burst_deadline) {
        sleepMs(200);
        stalls = f12Stat(rig, j, "meta_kv_journal_full_stalls") catch stalls0;
    }
    burst_stop.store(true, .release);
    for (burst_th[0..burst_n]) |t| t.join();
    burst_joined = true;
    const burst_end = clock.monotonicNs();
    stalls = try f12Stat(rig, j, "meta_kv_journal_full_stalls");
    std.debug.print("\n--- F12 burst: stalls {d} -> {d} grows {d} ---\n", .{ stalls0, stalls, grows0 });
    if (stalls == stalls0) {
        rig.printLogTail(j, 40);
        return error.GrowthNotDue;
    }
    // Before S mounts: the window's Held cycles must not move these.
    // A snapshot after the Held log would freeze the move in as the baseline.
    const failure_names = [_][]const u8{
        "journal_lane_write_failures",
        "journal_lane_barrier_failures",
        "journal_lane_volumes_failed",
        "writer_guard_fenced",
    };
    var frozen: [failure_names.len]u64 = undefined;
    for (failure_names, 0..) |name, i| frozen[i] = try f12Stat(rig, j, name);
    std.debug.print("\n--- F12 frozen: write {d} barrier {d} volumes {d} fenced {d} ---\n", .{ frozen[0], frozen[1], frozen[2], frozen[3] });
    if (frozen[3] != 0) return error.NoteFailureMoved;

    const stale_ns = (lease_clock.T_OWNER_MS + 5_000) * std.time.ns_per_ms;
    const since_stop = clock.monotonicNs() - stop_ns;
    if (since_stop < stale_ns) sleepMs((stale_ns - since_stop) / std.time.ns_per_ms);

    const s = try rig.spawnMount("f12-s", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    try rig.awaitLog(j, "SQUEEZEFS_TEST_SUCCESSION_REASSERT_HOLD", g2_wait_ns);
    if (try f12LogHas(rig, j, "released by appender")) {
        rig.printLogTail(j, 40);
        return error.SlotReleasedEarly;
    }
    const grows_hold = try f12Stat(rig, j, "joined_ring_grows");
    if (grows_hold != grows0) {
        std.debug.print("\n--- F12 grows before the window {d} -> {d} ---\n", .{ grows0, grows_hold });
        rig.printLogTail(j, 40);
        return error.GrowthBeforeWindow;
    }
    rig.awaitLog(j, "growth drain cycle failed (Held)", 30 * std.time.ns_per_s) catch |e| {
        rig.printLogTail(j, 40);
        return e;
    };

    const shrinks0 = try f12Stat(rig, j, "slot_forced_shrinks");
    // The cadence's passes under the hold: on a joiner the kick rides the
    // checkpoint, which a held page write ends before the kick, and the
    // tick's kick needs `succession_reassert_growth` — so the passes between
    // the burst's end and the deferral say whether the cadence ran at all
    // (the 2026-12-04 miss: no attempt in 100 s).
    const passes0 = try f12Stat(rig, j, "slot_cadence_passes");

    // The park poisons at 90 s. T_idle is 80 s, so the rotor slot is quiet
    // inside that budget and not while the host is still registered.
    const idle_at = @min(burst_end + 82 * std.time.ns_per_s, stop_ns + 110 * std.time.ns_per_s);
    const now_idle = clock.monotonicNs();
    if (now_idle < idle_at) sleepMs((idle_at - now_idle) / std.time.ns_per_ms);
    rig.awaitLog(j, "did not land this tick (HandoverDeferred)", 20 * std.time.ns_per_s) catch |e| {
        std.debug.print("\n--- F12: burst_end+{d} s / stop+{d} s ---", .{ (clock.monotonicNs() - burst_end) / std.time.ns_per_s, (clock.monotonicNs() - stop_ns) / std.time.ns_per_s });
        printNoHandoverDiagnostics(rig, j, "F12");
        return e;
    };
    const passes_hold = try f12Stat(rig, j, "slot_cadence_passes");
    const candidates_hold = try f12Stat(rig, j, "slot_cadence_idle_candidates");
    const attempts_hold = try f12Stat(rig, j, "slot_cadence_release_attempts");
    if (try f12LogHas(rig, j, "released by appender")) return error.SlotReleasedEarly;

    const misses0 = try f12Stat(rig, j, "meta_kv_node_cache_misses");
    var xp: [linux.PATH_MAX]u8 = undefined;
    const xpath = try std.fmt.bufPrintSentinel(&xp, "{s}/mine/t", .{rig.daemons.items[j].mp}, 0);
    read_slot = .{ .path = xpath };
    read_th = try std.Thread.spawn(.{}, F12Read.go, .{&read_slot});
    read_started = true;
    sleepMs(100);

    if (linux.errno(linux.unlink(hold)) != .SUCCESS) return error.HoldRelease;
    try rig.awaitLog(j, "after a succession", g2_wait_ns);
    const read_deadline = clock.monotonicNs() + 60 * std.time.ns_per_s;
    while (!read_slot.done.load(.acquire)) {
        if (clock.monotonicNs() >= read_deadline) {
            rig.printLogTail(j, 30);
            return error.ReadSurfaced;
        }
        sleepMs(200);
    }
    read_th.join();
    read_joined = true;
    if (read_slot.err != 0 or read_slot.n != 60_000) {
        std.debug.print("\n--- F12 read: errno {d} n {d} ---\n", .{ read_slot.err, read_slot.n });
        return error.ReadSurfaced;
    }
    for (read_slot.buf[0..read_slot.n]) |b| {
        if (b != 'x') return error.ReadSurfaced;
    }

    rig.awaitLog(j, "released by appender", g2_wait_ns) catch |e| {
        rig.printLogTail(j, 40);
        return e;
    };
    const grow_deadline = clock.monotonicNs() + 60 * std.time.ns_per_s;
    var grows: u64 = grows_hold;
    while (grows == grows_hold and clock.monotonicNs() < grow_deadline) {
        sleepMs(200);
        grows = f12Stat(rig, j, "joined_ring_grows") catch grows_hold;
    }
    const shrinks = try f12Stat(rig, j, "slot_forced_shrinks");
    const misses = try f12Stat(rig, j, "meta_kv_node_cache_misses");
    std.debug.print("\n--- F12 done: grows {d} -> {d} shrinks {d} -> {d} misses {d} -> {d}; cadence under the hold: passes {d} -> {d}, idle candidates {d}, release attempts {d} ---\n", .{ grows_hold, grows, shrinks0, shrinks, misses0, misses, passes0, passes_hold, candidates_hold, attempts_hold });
    if (grows == grows_hold) {
        rig.printLogTail(j, 40);
        return error.RingDidNotGrow;
    }
    if (shrinks == shrinks0) return error.SlotNotReleased;
    if (misses == misses0) return error.NodeNotMissed;
    for (failure_names, 0..) |name, i| {
        const got = try f12Stat(rig, j, name);
        if (got != frozen[i]) {
            std.debug.print("\n--- F12: {s} moved {d} -> {d} ---\n", .{ name, frozen[i], got });
            rig.printLogTail(j, 40);
            return error.NoteFailureMoved;
        }
    }
    if (try f12LogHas(rig, j, "latching the volume FAILED")) {
        rig.printLogTail(j, 40);
        return error.VolumeFailedLatched;
    }

    try rig.umount(j);
    try rig.kill9(m);
    try rig.umount(s);
    const bound = try bindDataForFsck(rig, &set, transport);
    defer if (bound) {
        var stored_buf: [64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0)) |stored_z| {
            _ = linux.umount2(stored_z.ptr, linux.MNT.DETACH);
        } else |_| {}
    };
    const fsck = try rig.sqz(&.{ "fsck", "--offline", "--scrub", set.metaUri() });
    defer rig.freeRun(fsck);
    if (!fsck.term.success() or std.mem.indexOf(u8, fsck.stdout, "findings: 0 (clean)") == null) {
        std.debug.print("\n--- fsck --offline --scrub ({f}) ---\n{s}\n--- stderr ---\n{s}\n", .{ fsck.term, fsck.stdout, fsck.stderr });
        return error.FsckNotClean;
    }
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

fn f14Class(rig: *Rig, d: usize, class: []const u8) !u64 {
    const text = try rig.stats(d);
    defer rig.gpa.free(text);
    const obj = json_scan.object(text, "meta_pr_held_returns") orelse {
        std.debug.print("\n--- F14: .stats carries no meta_pr_held_returns ---\n", .{});
        return error.StatMissing;
    };
    return statNumber(obj, class);
}

/// 48 mode flips, the cold offer floor (17) with the handover row's margin.
/// Errno is counted; a refused flip is the parked window's answer.
const F14Storm = struct {
    path: [*:0]const u8,
    done: std.atomic.Value(bool) = .init(false),
    ok: std.atomic.Value(u32) = .init(0),
    fail: std.atomic.Value(u32) = .init(0),

    fn go(self: *F14Storm) void {
        var i: u32 = 0;
        while (i < 48) : (i += 1) {
            const rc = if (i % 2 == 0)
                linux.chmod(self.path, 0o600)
            else
                linux.chmod(self.path, 0o644);
            if (linux.errno(rc) == .SUCCESS) {
                _ = self.ok.fetchAdd(1, .monotonic);
            } else {
                _ = self.fail.fetchAdd(1, .monotonic);
            }
        }
        self.done.store(true, .release);
    }
};

test "nvmet fidelity: pr5 F14 — a held handover beside the member's carriage and reclaim (decision 0004 §8.2) — the handover and the cycle answer Held and release their locks; the carriage install and the reclaim complete; the joiner re-registers and both operations land on the next tick; no FAILED latch" {
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer rig.deinit();
    const transport: configfs.Trtype = .loop;
    const set = try symmetricSet(rig, "f14", transport, try rig.servicePorts(transport));
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, 0, ident_c, &.{});
    var mu_b: [64]u8 = undefined;
    const meta_uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const meta_uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});

    var hold_buf: [linux.PATH_MAX]u8 = undefined;
    const hold = try std.fmt.bufPrintSentinel(&hold_buf, "{s}/f14-reassert-hold", .{rig.root}, 0);
    const hf = try Io.Dir.cwd().createFile(rig.io, hold, .{ .truncate = true });
    hf.close(rig.io);

    const m = try rig.spawnMount("f14-m", set.metaUri(), null, &.{});
    try rig.awaitLog(m, "ready: ", ready_wait_ns);
    var env_j = try rig.envWith(ident_c);
    defer env_j.deinit();
    try env_j.put("SQUEEZEFS_TEST_SUCCESSION_REASSERT_HOLD", hold);
    try env_j.put("SQUEEZEFS_SYM_MINT_SLOTS", "1");
    try env_j.put("SQUEEZEFS_SYM_T_IDLE_MS", "80000");
    try env_j.put("SQUEEZEFS_META_NODE_CACHE_MB", "1");
    const j = try rig.spawnMountEnv("f14-j", meta_uri_c, &env_j, &.{});
    try rig.awaitLog(j, "ready: ", ready_wait_ns);

    // The manager mints this file. The joiner must not look it up until the
    // successor admits the reclaim: the first ship then asks the new manager.
    const hot = try std.process.run(rig.gpa, rig.io, .{ .argv = &.{ "sh", "-c", "mkdir -p hot && : > hot/t" }, .cwd = .{ .path = rig.daemons.items[m].mp }, .environ_map = &rig.env });
    defer rig.freeRun(hot);
    if (!hot.term.success()) {
        std.debug.print("\n--- F14 hot file failed ({f}) ---\n{s}\n{s}\n", .{ hot.term, hot.stdout, hot.stderr });
        return error.HotCreateFailed;
    }

    var storm_started = false;
    var storm_joined = false;
    var storm: F14Storm = undefined;
    var storm_th: std.Thread = undefined;
    defer if (storm_started and !storm_joined) {
        _ = linux.kill(rig.daemons.items[j].pid, .KILL);
        storm_th.join();
    };
    var burst_stop = std.atomic.Value(bool).init(false);
    var burst_th: [4]std.Thread = undefined;
    var burst_n: usize = 0;
    var burst_joined = false;
    defer if (!burst_joined) {
        burst_stop.store(true, .release);
        if (burst_n != 0) _ = linux.kill(rig.daemons.items[j].pid, .KILL);
        for (burst_th[0..burst_n]) |t| t.join();
    };

    const leases0 = try f12Stat(rig, j, "slot_leases_held");
    const fill =
        \\mkdir -p mine && python3 -c '
        \\import os, time
        \\blob = b"x"*60000
        \\def put(p):
        \\    fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o644)
        \\    os.close(fd)
        \\    os.setxattr(p, "user.p", blob)
        \\    time.sleep(0.1)
        \\put("mine/t")
        \\for i in range(40):
        \\    put("mine/f%d" % i)
        \\' && sync -f mine
    ;
    const filled = try std.process.run(rig.gpa, rig.io, .{ .argv = &.{ "sh", "-c", fill }, .cwd = .{ .path = rig.daemons.items[j].mp }, .environ_map = &rig.env });
    defer rig.freeRun(filled);
    if (!filled.term.success()) {
        std.debug.print("\n--- F14 fill failed ({f}) ---\n{s}\n{s}\n", .{ filled.term, filled.stdout, filled.stderr });
        rig.printLogTail(j, 40);
        // A fill's create that met a slot move that never resolved (EIO after
        // 90 s, 2026-12-05 22:59Z): the cadence's counters and J's threads
        // and parked fibers, as for the no-handover miss.
        printNoHandoverDiagnostics(rig, j, "F14");
        return error.FillFailed;
    }
    var overflows = try f12Stat(rig, j, "affinity_ceiling_overflows");
    var spills = try f12Stat(rig, j, "affinity_ceiling_spills");
    var evicted = try f12Stat(rig, j, "meta_kv_node_cache_evictions");
    var leases = try f12Stat(rig, j, "slot_leases_held");
    if ((overflows < 1 and spills < 1) or evicted < 1 or leases <= leases0) {
        const more =
            \\python3 -c '
            \\import os, time
            \\blob = b"x"*60000
            \\for i in range(40, 120):
            \\    p = "mine/e%d" % i
            \\    fd = os.open(p, os.O_CREAT | os.O_WRONLY, 0o644)
            \\    os.close(fd)
            \\    os.setxattr(p, "user.p", blob)
            \\    time.sleep(0.1)
            \\' && sync -f mine
        ;
        const again = try std.process.run(rig.gpa, rig.io, .{ .argv = &.{ "sh", "-c", more }, .cwd = .{ .path = rig.daemons.items[j].mp }, .environ_map = &rig.env });
        defer rig.freeRun(again);
        if (!again.term.success()) {
            std.debug.print("\n--- F14 second fill failed ({f}) ---\n{s}\n{s}\n", .{ again.term, again.stdout, again.stderr });
            return error.FillFailed;
        }
        overflows = try f12Stat(rig, j, "affinity_ceiling_overflows");
        spills = try f12Stat(rig, j, "affinity_ceiling_spills");
        evicted = try f12Stat(rig, j, "meta_kv_node_cache_evictions");
        leases = try f12Stat(rig, j, "slot_leases_held");
    }
    std.debug.print("\n--- F14 fill: overflows {d} spills {d} evictions {d} leases {d} -> {d} ---\n", .{ overflows, spills, evicted, leases0, leases });
    if (overflows < 1 and spills < 1) {
        rig.printLogTail(j, 30);
        return error.SpillMissed;
    }
    if (evicted < 1) return error.NodeNotEvicted;
    if (leases <= leases0) return error.SpillMissed;

    var grows0 = try f12Stat(rig, j, "joined_ring_grows");
    var stable: u8 = 0;
    const settle_deadline = clock.monotonicNs() + 5 * std.time.ns_per_s;
    while (stable < 2 and clock.monotonicNs() < settle_deadline) {
        sleepMs(400);
        const g = f12Stat(rig, j, "joined_ring_grows") catch grows0;
        if (g == grows0) {
            stable += 1;
        } else {
            grows0 = g;
            stable = 0;
        }
    }
    if (try f12LogHas(rig, j, "16777216 B")) {
        rig.printLogTail(j, 20);
        return error.GrowthBeforeWindow;
    }
    const stalls0 = try f12Stat(rig, j, "meta_kv_journal_full_stalls");
    const stop_ns = clock.monotonicNs();
    _ = linux.kill(rig.daemons.items[m].pid, .STOP);
    const stop_deadline = clock.monotonicNs() + 2 * std.time.ns_per_s;
    while (!f12Stopped(rig.daemons.items[m].pid) and clock.monotonicNs() < stop_deadline) sleepMs(20);
    if (!f12Stopped(rig.daemons.items[m].pid)) {
        std.debug.print("\n--- F14: manager did not reach state T ---\n", .{});
        return error.GrowthNotDue;
    }
    for (0..4) |tag| {
        burst_th[burst_n] = try std.Thread.spawn(.{}, f12Burst, .{ rig.daemons.items[j].mp, &burst_stop, @as(u8, @intCast(tag)) });
        burst_n += 1;
    }
    const burst_deadline = clock.monotonicNs() + 20 * std.time.ns_per_s;
    var stalls = stalls0;
    while (stalls == stalls0 and clock.monotonicNs() < burst_deadline) {
        sleepMs(200);
        stalls = f12Stat(rig, j, "meta_kv_journal_full_stalls") catch stalls0;
    }
    burst_stop.store(true, .release);
    for (burst_th[0..burst_n]) |t| t.join();
    burst_joined = true;
    stalls = try f12Stat(rig, j, "meta_kv_journal_full_stalls");
    std.debug.print("\n--- F14 burst: stalls {d} -> {d} grows {d} ---\n", .{ stalls0, stalls, grows0 });
    if (stalls == stalls0) {
        rig.printLogTail(j, 40);
        return error.GrowthNotDue;
    }
    const failure_names = [_][]const u8{
        "journal_lane_write_failures",
        "journal_lane_barrier_failures",
        "journal_lane_volumes_failed",
        "writer_guard_fenced",
    };
    var frozen: [failure_names.len]u64 = undefined;
    for (failure_names, 0..) |name, i| frozen[i] = try f12Stat(rig, j, name);
    std.debug.print("\n--- F14 frozen: write {d} barrier {d} volumes {d} fenced {d} ---\n", .{ frozen[0], frozen[1], frozen[2], frozen[3] });
    if (frozen[3] != 0) return error.NoteFailureMoved;

    const stale_ns = (lease_clock.T_OWNER_MS + 5_000) * std.time.ns_per_ms;
    const since_stop = clock.monotonicNs() - stop_ns;
    if (since_stop < stale_ns) sleepMs((stale_ns - since_stop) / std.time.ns_per_ms);

    const s = try rig.spawnMount("f14-s", meta_uri_b, ident_b, &.{});
    try rig.awaitLog(s, "ready: ", ready_wait_ns);
    try rig.awaitLog(j, "SQUEEZEFS_TEST_SUCCESSION_REASSERT_HOLD", 30 * std.time.ns_per_s);
    if (try f12LogHas(rig, j, "released by appender")) {
        rig.printLogTail(j, 40);
        return error.SlotReleasedEarly;
    }
    const grows_hold = try f12Stat(rig, j, "joined_ring_grows");
    if (grows_hold != grows0) {
        std.debug.print("\n--- F14 grows before the window {d} -> {d} ---\n", .{ grows0, grows_hold });
        rig.printLogTail(j, 40);
        return error.GrowthBeforeWindow;
    }
    rig.awaitLog(j, "admitted the reclaim", 30 * std.time.ns_per_s) catch |e| {
        rig.printLogTail(j, 40);
        return e;
    };
    // A wire offer stands for one renew interval plus 40 ms, and the
    // follower accepts it on an 80 ms tick. An offer pushed just after a
    // renewal expires before that tick. Anchor on a renewal, then ship
    // mid-interval so the next grant still has seconds of the stand left.
    const shrinks0 = try f12Stat(rig, j, "slot_forced_shrinks");
    const offers0 = try f12Stat(rig, j, "joined_wire_offers_accepted");
    const renew0 = f12Stat(rig, j, "member_renewals") catch 0;
    const renew_by = clock.monotonicNs() + 12 * std.time.ns_per_s;
    var renews = renew0;
    while (renews <= renew0 and clock.monotonicNs() < renew_by) {
        sleepMs(200);
        renews = f12Stat(rig, j, "member_renewals") catch renews;
    }
    sleepMs(3_000);
    var hot_buf: [linux.PATH_MAX]u8 = undefined;
    const hot_path = try std.fmt.bufPrintSentinel(&hot_buf, "{s}/hot/t", .{rig.daemons.items[j].mp}, 0);
    storm = .{ .path = hot_path.ptr };
    storm_th = try std.Thread.spawn(.{}, F14Storm.go, .{&storm});
    storm_started = true;
    rig.awaitLog(j, "growth drain cycle failed (Held)", 30 * std.time.ns_per_s) catch |e| {
        rig.printLogTail(j, 40);
        return e;
    };

    // The park poisons about 90 s after the T_self park. One renew interval
    // after this mid-interval ship covers the grant and the follower, and
    // the cap stays inside that poison. A deferral for Busy is not the
    // handover.
    const idle_at = @min(clock.monotonicNs() + 16 * std.time.ns_per_s, stop_ns + 110 * std.time.ns_per_s);
    var offers = offers0;
    var handover_seen = false;
    var handover_n: u64 = 0;
    while (true) {
        offers = f12Stat(rig, j, "joined_wire_offers_accepted") catch offers;
        if (!handover_seen) handover_seen = f12LogHas(rig, j, "did not land this tick (HandoverDeferred)") catch false;
        if (handover_seen and handover_n < 1) handover_n = f14Class(rig, j, "handover") catch handover_n;
        if (offers != offers0 and handover_seen and handover_n >= 1) break;
        if (clock.monotonicNs() >= idle_at) break;
        sleepMs(200);
    }
    if (offers == offers0) {
        const ships = f12Stat(rig, s, "slot_ships") catch 0;
        const pushed = f12Stat(rig, s, "slot_offers_pushed") catch 0;
        const served = f12Stat(rig, s, "record_served") catch 0;
        const reactive = f12Stat(rig, j, "joined_wire_reactive_grants") catch 0;
        const refusals = f12Stat(rig, s, "slot_acquire_refusals") catch 0;
        const handovers = f12Stat(rig, s, "slot_handovers") catch 0;
        const renews_now = f12Stat(rig, j, "member_renewals") catch 0;
        std.debug.print("\n--- F14 offer missed: J offers {d} (was {d}) reactive {d} S ships {d} pushed {d} served {d} refusals {d} handovers {d} renewals {d} -> {d} storm ok {d} fail {d} handover {d} ---\n", .{ offers, offers0, reactive, ships, pushed, served, refusals, handovers, renew0, renews_now, storm.ok.load(.monotonic), storm.fail.load(.monotonic), @as(u8, @intFromBool(handover_seen)) });
        rig.printLogTail(j, 40);
        rig.printLogTail(s, 40);
        return error.OfferMissed;
    }
    if (handover_n < 1) {
        const extra = clock.monotonicNs() + 20 * std.time.ns_per_s;
        while (handover_n < 1 and clock.monotonicNs() < extra) {
            sleepMs(200);
            if (!handover_seen) handover_seen = f12LogHas(rig, j, "did not land this tick (HandoverDeferred)") catch false;
            if (handover_seen) handover_n = f14Class(rig, j, "handover") catch handover_n;
        }
    }
    if (!handover_seen) {
        printNoHandoverDiagnostics(rig, j, "F14");
        return error.Timeout;
    }
    if (try f12LogHas(rig, j, "released by appender")) return error.SlotReleasedEarly;
    const shrinks_hold = try f12Stat(rig, j, "slot_forced_shrinks");
    if (shrinks_hold != shrinks0) return error.SlotReleasedEarly;
    const grows_still = try f12Stat(rig, j, "joined_ring_grows");
    if (grows_still != grows_hold) return error.GrowthBeforeWindow;

    handover_n = try f14Class(rig, j, "handover");
    const checkpoint_n = try f14Class(rig, j, "checkpoint");
    const grow_n = try f14Class(rig, j, "grow_ring");
    var total = handover_n + checkpoint_n + grow_n;
    for ([_][]const u8{ "lane", "bitmap", "leave", "open" }) |name| {
        total += try f14Class(rig, j, name);
    }
    std.debug.print("\n--- F14 held: handover {d} checkpoint {d} grow_ring {d} total {d} offers {d} -> {d} ---\n", .{ handover_n, checkpoint_n, grow_n, total, offers0, offers });
    if (handover_n < 1 or (checkpoint_n < 1 and grow_n < 1) or total < 2) {
        // The release attempted (HandoverDeferred logged) but never met the
        // device: the cadence's counters say which step deferred it (the
        // twelfth miss: step 1b's door drain, a park's own commit in flight).
        printNoHandoverDiagnostics(rig, j, "F14");
        rig.printLogTail(j, 40);
        return error.HeldReturnsShort;
    }

    if (linux.errno(linux.unlink(hold)) != .SUCCESS) return error.HoldRelease;
    try rig.awaitLog(j, "after a succession", g2_wait_ns);
    rig.awaitLog(j, "released by appender", g2_wait_ns) catch |e| {
        rig.printLogTail(j, 40);
        return e;
    };
    const grow_deadline = clock.monotonicNs() + 60 * std.time.ns_per_s;
    var grows: u64 = grows_hold;
    while (grows == grows_hold and clock.monotonicNs() < grow_deadline) {
        sleepMs(200);
        grows = f12Stat(rig, j, "joined_ring_grows") catch grows_hold;
    }
    const shrinks = try f12Stat(rig, j, "slot_forced_shrinks");
    std.debug.print("\n--- F14 done: grows {d} -> {d} shrinks {d} -> {d} storm ok {d} fail {d} ---\n", .{ grows_hold, grows, shrinks0, shrinks, storm.ok.load(.monotonic), storm.fail.load(.monotonic) });
    if (grows == grows_hold) {
        rig.printLogTail(j, 40);
        return error.RingDidNotGrow;
    }
    if (shrinks == shrinks0) return error.SlotNotReleased;
    for (failure_names, 0..) |name, i| {
        const got = try f12Stat(rig, j, name);
        if (got != frozen[i]) {
            std.debug.print("\n--- F14: {s} moved {d} -> {d} ---\n", .{ name, frozen[i], got });
            rig.printLogTail(j, 40);
            return error.NoteFailureMoved;
        }
    }
    if (try f12LogHas(rig, j, "latching the volume FAILED")) {
        rig.printLogTail(j, 40);
        return error.VolumeFailedLatched;
    }

    const storm_deadline = clock.monotonicNs() + 60 * std.time.ns_per_s;
    while (!storm.done.load(.acquire) and clock.monotonicNs() < storm_deadline) sleepMs(200);
    if (!storm.done.load(.acquire)) {
        std.debug.print("\n--- F14 storm still running: ok {d} fail {d} ---\n", .{ storm.ok.load(.monotonic), storm.fail.load(.monotonic) });
        return error.StormStuck;
    }
    storm_th.join();
    storm_joined = true;

    try rig.umount(j);
    try rig.kill9(m);
    try rig.umount(s);
    const bound = try bindDataForFsck(rig, &set, transport);
    defer if (bound) {
        var stored_buf: [64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0)) |stored_z| {
            _ = linux.umount2(stored_z.ptr, linux.MNT.DETACH);
        } else |_| {}
    };
    const fsck = try rig.sqz(&.{ "fsck", "--offline", "--scrub", set.metaUri() });
    defer rig.freeRun(fsck);
    if (!fsck.term.success() or std.mem.indexOf(u8, fsck.stdout, "findings: 0 (clean)") == null) {
        std.debug.print("\n--- fsck --offline --scrub ({f}) ---\n{s}\n--- stderr ---\n{s}\n", .{ fsck.term, fsck.stdout, fsck.stderr });
        return error.FsckNotClean;
    }
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}

const soak_ready_ns: u64 = 180 * std.time.ns_per_s;
// `--meta-journal-mb 1024` makes appender 0's fixed ring 1 GiB, and that
// length is charged against the heap/16 ring budget (manager join
// remaining, bind census). Two joiners may grow to the 32 MiB ceiling:
// heap/16 >= 1 GiB + 64 MiB ⇒ heap >= 17 GiB; plus the journal and the
// fixed structures ⇒ 20 GiB. A 2 GiB volume formats but refuses the first
// join (`JoinAppender refused for capacity`).
const soak_meta_large: u64 = 20 << 30;

const SoakWriter = struct {
    rig: *Rig,
    d: usize,
    dir: []const u8,
    tag: []const u8,
    stop: *std.atomic.Value(bool),
    fsynced: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    fn run(self: *SoakWriter) void {
        var i: u64 = 0;
        while (!self.stop.load(.acquire)) {
            i += 1;
            var line: [256]u8 = undefined;
            // 200 s covers T_self + grace, so a write started at a clean
            // manager unmount can land after the joiner reclaims.
            const cmd = std.fmt.bufPrint(&line, "mkdir -p {s} && n=0 && while [ $n -lt 400 ]; do printf '{s}-{d}\\n' > {s}/f{d} && sync -d {s}/f{d} && exit 0; n=$((n+1)); sleep 0.5; done; exit 1", .{ self.dir, self.tag, i, self.dir, i, self.dir, i }) catch {
                self.failed.store(true, .release);
                return;
            };
            const ok = scriptSucceeds(self.rig, self.d, cmd) catch false;
            if (!ok) {
                self.failed.store(true, .release);
                return;
            }
            self.fsynced.store(i, .release);
        }
    }
};

fn soakHarnessU32(env: *const std.process.Environ.Map, key: []const u8, fallback: u32, lo: u32, hi: u32) u32 {
    const raw = knobs.present(env.get(key)) orelse return fallback;
    const n = std.fmt.parseInt(u32, raw, 10) catch return fallback;
    if (n < lo or n > hi) return fallback;
    return n;
}

fn soakCopyLogs(rig: *Rig) void {
    const dest = std.testing.environ.getPosix(soak_log_dir_knob) orelse return;
    for (rig.daemons.items) |d| {
        const name = std.fs.path.basename(d.log_path);
        var out_buf: [512]u8 = undefined;
        const out = std.fmt.bufPrint(&out_buf, "{s}/{s}", .{ dest, name }) catch continue;
        const r = std.process.run(rig.gpa, rig.io, .{ .argv = &.{ "cp", "-a", d.log_path, out } }) catch continue;
        defer rig.freeRun(r);
    }
}

fn soakReadStats(rig: *Rig, d: usize) ![]u8 {
    // A joiner mid-re-registration can answer EIO on `.stats` (errno 5).
    // Zig 0.17 maps that to `error.Unexpected`. Retry past the window.
    const deadline = clock.monotonicNs() + 20 * std.time.ns_per_s;
    var last: ?anyerror = null;
    while (clock.monotonicNs() < deadline) {
        if (rig.stats(d)) |st| return st else |e| {
            last = e;
            sleepMs(200);
        }
    }
    return last orelse error.Timeout;
}

fn soakStat(rig: *Rig, d: usize, key: []const u8) u64 {
    const st = soakReadStats(rig, d) catch return 0;
    defer rig.gpa.free(st);
    return json_scan.number(st, key) orelse 0;
}

fn soakAssertHealthy(rig: *Rig, d: usize, who: []const u8) !void {
    const st = soakReadStats(rig, d) catch |e| {
        std.debug.print("\n--- soak {s} stats unreadable: {t} ---\n", .{ who, e });
        rig.printLogTail(d, 40);
        return e;
    };
    defer rig.gpa.free(st);
    const expiries = json_scan.number(st, "appender_park_expiries") orelse 0;
    const fenced = json_scan.number(st, "writer_guard_fenced") orelse 0;
    const vol = json_scan.number(st, "volume_fenced") orelse 0;
    const kept = json_scan.number(st, "meta_pr_preempt_kept") orelse 0;
    const in_win = json_scan.number(st, "data_pr_reconcile_in_window") orelse 0;
    if (expiries != 0 or fenced != 0 or vol != 0 or kept != 0 or in_win != 0) {
        std.debug.print("\n--- soak {s} fail-stop: expiries {d} fenced {d} volume_fenced {d} preempt_kept {d} reconcile_in_window {d} ---\n", .{ who, expiries, fenced, vol, kept, in_win });
        rig.printLogTail(d, 40);
        return error.SoakFailStop;
    }
}

test "nvmet fidelity: pr6 succession soak (decision 0004 §8.3) — two joiners on two hosts write and fsync throughout, plus one data writer; the manager cycles SIGKILL, SIGSTOP past the claim TTL, and a clean unmount; a successor on a fourth host takes over each time; 0 fail-stops, appender_park_expiries 0, settles equal the cycle count with almost all early, fsynced bytes back, fsck 0, meta_pr_preempt_kept 0, data_pr_reconcile_in_window 0" {
    if (std.testing.environ.getPosix(soak_cycles_knob) == null) {
        return testkit.skip(@src(), .other_step, "the 20-succession soak runs under `zig build succession-soak` (hang limit 2 h); the gate's nvmet-smoke does not run it");
    }
    const gpa = testing.allocator;
    var rig = try venue(gpa, testing.io);
    defer {
        soakCopyLogs(rig);
        rig.deinit();
    }
    if (std.testing.environ.getPosix(soak_cycles_knob)) |v| try rig.env.put(soak_cycles_knob, v);
    if (std.testing.environ.getPosix(soak_journal_mb_knob)) |v| try rig.env.put(soak_journal_mb_knob, v);
    const cycles = soakHarnessU32(&rig.env, soak_cycles_knob, 20, 1, 100);
    const journal_mb = soakHarnessU32(&rig.env, soak_journal_mb_knob, 0, 0, 1024);
    const transport: configfs.Trtype = .loop;
    const ports = try rig.servicePorts(transport);
    var jb: [16]u8 = undefined;
    const set = if (journal_mb == 0)
        try symmetricSet(rig, "soak", transport, ports)
    else blk: {
        const ring = try std.fmt.bufPrint(&jb, "{d}", .{journal_mb});
        break :blk try daemonSetFormatMeta(rig, "soak", transport, ports, &.{ "--meta-journal-mb", ring }, soak_meta_large);
    };
    const cm = set.cm;
    const cm_b = try rig.connect(set.meta_nqn, transport, 0, ident_b, &.{});
    const cm_c = try rig.connect(set.meta_nqn, transport, 0, ident_c, &.{});
    const cm_d = try rig.connect(set.meta_nqn, transport, 0, ident_d, &.{});
    var mu_b: [64]u8 = undefined;
    const uri_b = try std.fmt.bufPrint(&mu_b, "sqmeta://{s}", .{cm_b.dev()});
    var mu_c: [64]u8 = undefined;
    const uri_c = try std.fmt.bufPrint(&mu_c, "sqmeta://{s}", .{cm_c.dev()});
    var mu_d: [64]u8 = undefined;
    const uri_d = try std.fmt.bufPrint(&mu_d, "sqmeta://{s}", .{cm_d.dev()});
    const uri_a = set.metaUri();

    var mgr = try rig.spawnMount("soak-m", uri_a, ident_a, &.{});
    try rig.awaitLog(mgr, "ready: ", soak_ready_ns);
    const j1 = try rig.spawnMount("soak-j1", uri_b, ident_b, &.{});
    try rig.awaitLog(j1, "ready: ", soak_ready_ns);
    const j2 = try rig.spawnMount("soak-j2", uri_c, ident_c, &.{});
    try rig.awaitLog(j2, "ready: ", soak_ready_ns);
    try testing.expect(try scriptSucceeds(rig, j1, "mkdir -p j1 data && echo seed > j1/seed && sync -d j1/seed"));
    try testing.expect(try scriptSucceeds(rig, j2, "mkdir -p j2 && echo seed > j2/seed && sync -d j2/seed"));

    var stop = std.atomic.Value(bool).init(false);
    var w1: SoakWriter = .{ .rig = rig, .d = j1, .dir = "j1", .tag = "j1", .stop = &stop };
    var w2: SoakWriter = .{ .rig = rig, .d = j2, .dir = "j2", .tag = "j2", .stop = &stop };
    var wd: SoakWriter = .{ .rig = rig, .d = j1, .dir = "data", .tag = "data", .stop = &stop };
    const t1 = try std.Thread.spawn(.{}, SoakWriter.run, .{&w1});
    const t2 = try std.Thread.spawn(.{}, SoakWriter.run, .{&w2});
    const td = try std.Thread.spawn(.{}, SoakWriter.run, .{&wd});

    var settles_total: u64 = 0;
    var early_total: u64 = 0;
    var extensions_total: u64 = 0;
    var mgr_on_a = true;
    const modes = [_][]const u8{ "kill", "stop", "umount" };

    var cycle: u32 = 0;
    while (cycle < cycles) : (cycle += 1) {
        if (w1.failed.load(.acquire) or w2.failed.load(.acquire) or wd.failed.load(.acquire)) {
            stop.store(true, .release);
            t1.join();
            t2.join();
            td.join();
            return error.WriterFailed;
        }
        const mode = modes[cycle % 3];
        const next_uri = if (mgr_on_a) uri_d else uri_a;
        const next_ident: initiator.HostPair = if (mgr_on_a) ident_d else ident_a;
        var name_buf: [32]u8 = undefined;
        const sname = try std.fmt.bufPrint(&name_buf, "soak-s{d}", .{cycle});

        if (std.mem.eql(u8, mode, "kill")) {
            try rig.kill9(mgr);
        } else if (std.mem.eql(u8, mode, "stop")) {
            _ = linux.kill(rig.daemons.items[mgr].pid, .STOP);
            sleepMs(lease_clock.T_OWNER_MS + 5_000);
        } else {
            try rig.umount(mgr);
        }

        const s = try rig.spawnMount(sname, next_uri, next_ident, &.{});
        const t_ready = clock.monotonicNs();
        try rig.awaitLog(s, "ready: ", soak_ready_ns);
        if (std.mem.eql(u8, mode, "stop")) try rig.kill9(mgr);

        // The successor's grace is T_self + T_owner, so a member who
        // parks at T_self after a clean manager leave can still reclaim.
        // Wait past that bound.
        const settle_deadline = clock.monotonicNs() + (lease_clock.T_OWNER_MS * 2 + 20_000) * std.time.ns_per_ms;
        var settles: u64 = 0;
        var early: u64 = 0;
        while (clock.monotonicNs() < settle_deadline) {
            if (soakReadStats(rig, s)) |st| {
                settles = json_scan.number(st, "writer_guard_succession_settles") orelse 0;
                early = json_scan.number(st, "writer_guard_succession_early_settles") orelse 0;
                gpa.free(st);
                if (settles >= 1) break;
            } else |_| {}
            sleepMs(200);
        }
        const window_ms = (clock.monotonicNs() - t_ready) / std.time.ns_per_ms;
        if (settles < 1) {
            stop.store(true, .release);
            t1.join();
            t2.join();
            td.join();
            std.debug.print("\n--- soak cycle {d}: window did not settle ---\n", .{cycle + 1});
            rig.printLogTail(s, 50);
            return error.NoSettle;
        }
        const ss = try soakReadStats(rig, s);
        defer gpa.free(ss);
        const probes = json_scan.number(ss, "writer_guard_claim_probes") orelse 0;
        const probe_bytes = json_scan.number(ss, "writer_guard_claim_probe_bytes") orelse 0;
        const frames = json_scan.number(ss, "writer_guard_claim_probe_frames") orelse 0;
        const ext_j1 = soakStat(rig, j1, "meta_pr_park_extensions");
        const ext_j2 = soakStat(rig, j2, "meta_pr_park_extensions");
        std.debug.print("\n--- soak cycle {d}/{d} mode={s} settles={d} early={d} extensions={d}+{d} probes={d} probe_bytes={d} frames={d} window_ms={d} ---\n", .{ cycle + 1, cycles, mode, settles, early, ext_j1, ext_j2, probes, probe_bytes, frames, window_ms });
        try soakAssertHealthy(rig, j1, "j1");
        try soakAssertHealthy(rig, j2, "j2");
        try soakAssertHealthy(rig, s, "s");
        settles_total += settles;
        early_total += early;
        extensions_total += ext_j1 + ext_j2;
        mgr = s;
        mgr_on_a = !mgr_on_a;
    }

    stop.store(true, .release);
    t1.join();
    t2.join();
    td.join();
    if (w1.failed.load(.acquire) or w2.failed.load(.acquire) or wd.failed.load(.acquire)) {
        std.debug.print("\n--- soak writer failed: j1={s} fsynced={d}, j2={s} fsynced={d}, data={s} fsynced={d} ---\n", .{
            if (w1.failed.load(.acquire)) "FAILED" else "ok",
            w1.fsynced.load(.acquire),
            if (w2.failed.load(.acquire)) "FAILED" else "ok",
            w2.fsynced.load(.acquire),
            if (wd.failed.load(.acquire)) "FAILED" else "ok",
            wd.fsynced.load(.acquire),
        });
        rig.printLogTail(j1, 80);
        rig.printLogTail(j2, 80);
        rig.printLogTail(mgr, 40);
        return error.WriterFailed;
    }

    const n1 = w1.fsynced.load(.acquire);
    const n2 = w2.fsynced.load(.acquire);
    const nd = wd.fsynced.load(.acquire);
    var check_buf: [768]u8 = undefined;
    const check = try std.fmt.bufPrint(&check_buf,
        \\python3 -c '
        \\import pathlib
        \\for tag, n in (("j1", {d}), ("j2", {d}), ("data", {d})):
        \\    d = pathlib.Path(tag)
        \\    for i in range(1, n + 1):
        \\        t = (d / ("f%d" % i)).read_text()
        \\        assert t.startswith("%s-%d" % (tag, i)), (tag, i, t[:40])
        \\print("ok", {d}, {d}, {d})
        \\'
    , .{ n1, n2, nd, n1, n2, nd });
    const seen = rig.onMount(j1, check) catch |e| {
        std.debug.print("\n--- soak fsynced-byte check failed ---\n", .{});
        return e;
    };
    defer gpa.free(seen);
    std.debug.print("\n--- soak totals: settles {d} early {d} extensions {d} fsynced j1={d} j2={d} data={d} ---\n{s}", .{ settles_total, early_total, extensions_total, n1, n2, nd, seen });
    try testing.expectEqual(cycles, @as(u32, @intCast(settles_total)));
    try testing.expect(early_total >= (if (cycles >= 20) @as(u64, 18) else cycles));
    try testing.expect(n1 >= 1 and n2 >= 1 and nd >= 1);

    try rig.umount(j1);
    try rig.umount(j2);
    try rig.umount(mgr);
    const soak_bound = try bindDataForFsck(rig, &set, transport);
    defer if (soak_bound) {
        var stored_buf: [64]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&stored_buf, "{s}", .{set.dataDev()}, 0)) |stored_z| {
            _ = linux.umount2(stored_z.ptr, linux.MNT.DETACH);
        } else |_| {}
    };
    const soak_fsck = try rig.sqz(&.{ "fsck", "--offline", "--scrub", set.metaUri() });
    defer rig.freeRun(soak_fsck);
    if (!soak_fsck.term.success() or std.mem.indexOf(u8, soak_fsck.stdout, "findings: 0 (clean)") == null) {
        std.debug.print("\n--- fsck --offline --scrub ({f}) ---\n{s}\n--- stderr ---\n{s}\n", .{ soak_fsck.term, soak_fsck.stdout, soak_fsck.stderr });
        return error.FsckNotClean;
    }
    _ = try rig.disconnectIdentity(set.data_nqn, ident_a);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_b);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_c);
    _ = try rig.disconnectIdentity(set.data_nqn, ident_d);
    try rig.disconnect(&cm_d);
    try rig.disconnect(&cm_c);
    try rig.disconnect(&cm_b);
    try rig.disconnect(&cm);
    try rig.unshare(set.data_nqn);
    try rig.unshare(set.meta_nqn);
    try expectNoResidue(rig, set.meta_nqn);
    try expectNoResidue(rig, set.data_nqn);
}
