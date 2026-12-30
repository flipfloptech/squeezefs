//! The kernel's type information (BTF), read for what the lock programs
//! (`bpf.zig`) need: the ids of functions, and the offsets of struct members.
//! Decoding only: bytes in, numbers out.

const std = @import("std");
const fuzzkit = @import("../core/fuzzkit.zig");

pub const Kind = enum(u7) {
    int = 1,
    ptr = 2,
    array = 3,
    @"struct" = 4,
    @"union" = 5,
    @"enum" = 6,
    func = 12,
    func_proto = 13,
    @"var" = 14,
    datasec = 15,
    decl_tag = 17,
    enum64 = 19,
    _,
};

/// `BTF_MAGIC`, `linux/btf.h`.
const MAGIC = 0xeB9F;
/// `struct btf_header` without the layout section (kernels before 7.1), and with it.
const HEADER_MIN = 24;
const HEADER_LAYOUT = 32;

pub const Error = error{BadBtf};

/// One blob. A module's is split: its type ids and string offsets continue
/// where its base (vmlinux) ends.
pub const Btf = struct {
    types: []const u8,
    strings: []const u8,
    /// What follows each kind's `btf_type`, where the kernel says: 4 bytes per kind.
    layout: []const u8,
    base: ?*const Btf,
    first_id: u32,
    /// Ids up to here, exclusive.
    end_id: u32,

    pub fn parse(blob: []const u8, base: ?*const Btf) Error!Btf {
        if (blob.len < HEADER_MIN or std.mem.readInt(u16, blob[0..2], .native) != MAGIC) return error.BadBtf;
        const hdr_len = word(blob, 4) orelse return error.BadBtf; // `hdr_len`, after magic, version and flags
        if (hdr_len < HEADER_MIN or hdr_len > blob.len) return error.BadBtf;
        const body = blob[hdr_len..];
        // `struct btf_header`: the offset and length pairs of types, strings and layout.
        var self: Btf = .{
            .types = try section(blob, body, 8),
            .strings = try section(blob, body, 16),
            .layout = if (hdr_len >= HEADER_LAYOUT) try section(blob, body, 24) else &.{},
            .base = base,
            .first_id = if (base) |b| b.end_id else 1,
            .end_id = 0,
        };
        self.end_id = self.first_id;
        var it = self.iterate();
        while (try it.next()) |_| self.end_id += 1;
        return self;
    }

    fn section(blob: []const u8, body: []const u8, at: usize) Error![]const u8 {
        const off: usize = word(blob, at) orelse return error.BadBtf;
        const len: usize = word(blob, at + 4) orelse return error.BadBtf; // the word after the offset
        if (off > body.len or len > body.len - off) return error.BadBtf;
        return body[off..][0..len];
    }

    pub const Type = struct {
        id: u32,
        name_off: u32,
        kind: Kind,
        vlen: u32,
        /// Member offsets carry a bit-field size in their top byte.
        kind_flag: bool,
        /// A size or a type id, by kind.
        size_or_type: u32,
        tail: []const u8,
    };

    pub const Iterator = struct {
        btf: *const Btf,
        off: usize = 0,
        id: u32,

        pub fn next(self: *Iterator) Error!?Type {
            const t = self.btf.types;
            if (self.off == t.len) return null;
            // `struct btf_type`, three words: name; vlen in bits 0–23, kind in
            // 24–30, kind_flag in 31; size or type.
            const info = word(t, self.off + 4) orelse return error.BadBtf;
            const last = word(t, self.off + 8) orelse return error.BadBtf;
            const kind: Kind = @fromBackingInt(@as(u7, @truncate(info >> 24)));
            const vlen = info & 0xff_ffff;
            const tail = std.math.cast(usize, try self.btf.tailLen(kind, vlen)) orelse return error.BadBtf;
            const at = self.off + 12;
            if (tail > t.len - at) return error.BadBtf;
            const out: Type = .{ .id = self.id, .name_off = word(t, self.off).?, .kind = kind, .vlen = vlen, .kind_flag = info >> 31 != 0, .size_or_type = last, .tail = t[at..][0..tail] };
            self.off = at + tail;
            self.id += 1;
            return out;
        }
    };

    pub fn iterate(self: *const Btf) Iterator {
        return .{ .btf = self, .id = self.first_id };
    }

    fn tailLen(self: *const Btf, kind: Kind, vlen: u32) Error!u64 {
        // `struct btf_layout`, 4 bytes: the size of what follows the type, the
        // size of each of its elements, flags. Without one: `linux/btf.h`'s.
        const at = 4 * @as(usize, @backingInt(kind));
        if (at + 4 <= self.layout.len) return self.layout[at] + @as(u64, self.layout[at + 1]) * vlen;
        // One word; `struct btf_array`, three; three words and two words an element.
        return switch (kind) {
            .int, .@"var", .decl_tag => 4,
            .array => 12,
            .@"struct", .@"union", .datasec, .enum64 => 12 * @as(u64, vlen),
            .@"enum", .func_proto => 8 * @as(u64, vlen),
            // PTR, FWD, TYPEDEF, VOLATILE, CONST, RESTRICT, FUNC, FLOAT, TYPE_TAG.
            else => |k| if (@backingInt(k) <= 18 and @backingInt(k) != 0) 0 else error.BadBtf,
        };
    }

    pub fn name(self: *const Btf, off: u32) []const u8 {
        const base_len: u32 = if (self.base) |b| @intCast(b.strings.len) else 0;
        if (off < base_len) return self.base.?.name(off);
        const at = off - base_len;
        if (at >= self.strings.len) return "";
        const s = self.strings[at..];
        return s[0 .. std.mem.indexOfScalar(u8, s, 0) orelse s.len];
    }

    /// The id of function `want` in this blob.
    pub fn func(self: *const Btf, want: []const u8) ?u32 {
        var it = self.iterate();
        while (it.next() catch null) |t| {
            if (t.kind == .func and std.mem.eql(u8, self.name(t.name_off), want)) return t.id;
        }
        return null;
    }

    /// The byte offset of member `field` of struct `want` in this blob. A
    /// name can be declared more than once: the first that has the member counts.
    pub fn member(self: *const Btf, want: []const u8, field: []const u8) ?u32 {
        var it = self.iterate();
        while (it.next() catch null) |t| {
            if (t.kind != .@"struct" or !std.mem.eql(u8, self.name(t.name_off), want)) continue;
            for (0..t.vlen) |i| {
                // `struct btf_member`, three words: name, type, and the offset
                // in bits (under a kind_flag, bits 0–23; the rest a bit-field's size).
                const m = 12 * i;
                if (!std.mem.eql(u8, self.name(word(t.tail, m).?), field)) continue;
                const raw = word(t.tail, m + 8).?;
                const bits = if (t.kind_flag) raw & 0xff_ffff else raw;
                // A bit-field has no byte offset.
                if (bits % 8 != 0 or (t.kind_flag and raw >> 24 != 0)) return null;
                return bits / 8;
            }
        }
        return null;
    }
};

fn word(bytes: []const u8, at: usize) ?u32 {
    if (at > bytes.len or bytes.len - at < @sizeOf(u32)) return null;
    return std.mem.readInt(u32, bytes[at..][0..4], .native);
}

/// Builds a blob from words and names: the types `bpf.zig` declares itself.
pub fn build(comptime names: []const [:0]const u8, comptime types: []const u32) []const u8 {
    comptime {
        var strings: []const u8 = "\x00";
        for (names) |n| strings = strings ++ n ++ "\x00";
        const type_len: u32 = 4 * types.len;
        const header = std.mem.toBytes(@as(u16, MAGIC)) ++ [_]u8{ 1, 0 } ++
            std.mem.toBytes([5]u32{ HEADER_MIN, 0, type_len, type_len, strings.len });
        const words = std.mem.toBytes(types[0..types.len].*);
        const out = header ++ words ++ strings[0..strings.len].*;
        return &out;
    }
}

/// The offset of `want` in the string section `build(names, …)` lays out.
pub fn nameOff(comptime names: []const [:0]const u8, comptime want: []const u8) u32 {
    comptime {
        var off: u32 = 1;
        for (names) |n| {
            if (std.mem.eql(u8, n, want)) return off;
            off += n.len + 1;
        }
        @compileError("no name '" ++ want ++ "'");
    }
}

pub fn infoOf(kind: Kind, vlen: u24) u32 {
    return @as(u32, @backingInt(kind)) << 24 | vlen; // the kind is bits 24–30
}

// ---------------------------------------------------------------------------

const testing = std.testing;

test "btf: function ids and member offsets, in a base and in a module split from it" {
    const names: []const [:0]const u8 = &.{ "int", "inode", "i_mode", "i_sb", "open" };
    const n = struct {
        fn off(comptime s: []const u8) u32 {
            return nameOff(names, s);
        }
    };
    const base_blob = comptime build(names, &.{
        n.off("int"),   infoOf(.int, 0),       4,                      1 << 24 | 32,
        n.off("inode"), infoOf(.@"struct", 2), 16,                     n.off("i_mode"),
        1,              0,                     n.off("i_sb"),          1,
        64,             0,                     infoOf(.func_proto, 1), 1,
        0,              1,                     n.off("open"),          infoOf(.func, 1),
        3,
    });
    const base = try Btf.parse(base_blob, null);
    try testing.expectEqual(@as(u32, 5), base.end_id);
    try testing.expectEqual(@as(?u32, 4), base.func("open"));
    try testing.expectEqual(@as(?u32, null), base.func("inode"));
    try testing.expectEqual(@as(?u32, 8), base.member("inode", "i_sb"));
    try testing.expectEqual(@as(?u32, null), base.member("inode", "none"));

    // The module: names continue at the end of the base's, and so do ids. Its
    // struct uses a base name; the second member is a bit-field.
    const own: []const [:0]const u8 = &.{ "fuse_release", "fuse_file" };
    const at = 28;
    try testing.expectEqual(@as(usize, at), base.strings.len);
    const bits = 1 << 31;
    const split = try Btf.parse(comptime build(own, &.{
        at + nameOff(own, "fuse_file"),    infoOf(.@"struct", 2) | bits, 16,
        n.off("i_sb"),                     1,                            32,
        n.off("i_mode"),                   1,                            3 << 24 | 64,
        at + nameOff(own, "fuse_release"), infoOf(.func, 1),             3,
    }), &base);
    try testing.expectEqual(@as(?u32, 6), split.func("fuse_release"));
    try testing.expectEqual(@as(?u32, 4), split.member("fuse_file", "i_sb"));
    try testing.expectEqual(@as(?u32, null), split.member("fuse_file", "i_mode"));
}

test "btf: an unknown kind is skipped by the kernel's own layout, and refused without one; damaged blobs are refused" {
    const names: []const [:0]const u8 = &.{"f"};
    // Kind 20 with one 8-byte element, then a function.
    const types = comptime [_]u32{ 0, infoOf(@fromBackingInt(20), 1), 0, 7, 7, 1, infoOf(.func, 0), 0 };
    try testing.expectError(error.BadBtf, Btf.parse(comptime build(names, &types), null));
    var with: std.ArrayList(u8) = .empty;
    defer with.deinit(testing.allocator);
    const plain = comptime build(names, &types);
    const body_len: u32 = plain.len - HEADER_MIN;
    try with.appendSlice(testing.allocator, plain[0..HEADER_MIN]);
    std.mem.writeInt(u32, with.items[4..8], HEADER_LAYOUT, .native);
    try with.appendSlice(testing.allocator, std.mem.asBytes(&[2]u32{ body_len, 4 * 21 }));
    try with.appendSlice(testing.allocator, plain[HEADER_MIN..]);
    var layout: [4 * 21]u8 = @splat(0);
    layout[4 * 20 + 1] = 8;
    try with.appendSlice(testing.allocator, &layout);
    const got = try Btf.parse(with.items, null);
    try testing.expectEqual(@as(?u32, 2), got.func("f"));
    for (0..with.items.len) |len| try testing.expectError(error.BadBtf, Btf.parse(with.items[0..len], null));
}

/// Whatever parses answers every question asked of it.
fn parseFuzz(_: void, smith: *testing.Smith) !void {
    var buf: [512]u8 = undefined;
    const blob = buf[0..smith.slice(&buf)];
    const base = Btf.parse(blob, null) catch return;
    _ = base.func("f");
    _ = base.member("f", "f");
    const split = try Btf.parse(blob, &base);
    try testing.expectEqual(base.end_id - base.first_id, split.end_id - split.first_id);
    _ = split.func("f");
    _ = split.member("f", "f");
}

test "fuzz: Btf.parse is total on arbitrary bytes, and so are the lookups in what it takes" {
    const names: []const [:0]const u8 = &.{"f"};
    try fuzzkit.fuzz({}, parseFuzz, .{ .corpus = &.{
        fuzzkit.slice(build(names, &.{ 1, infoOf(.@"struct", 1), 8, 1, 1, 0, 1, infoOf(.func, 0), 1 })),
        fuzzkit.slice(build(names, &.{ 1, infoOf(.@"struct", 1) | 1 << 31, 8, 1, 1, 3 << 24 | 8 })),
    } });
}
