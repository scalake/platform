//! Decoders for the values and levels of a page. All of them read on demand,
//! so a page that claims more than it has costs nothing until it is read.
//! https://github.com/apache/parquet-format/blob/master/Encodings.md

const std = @import("std");
const Reader = @import("thrift.zig").Reader;
const Allocator = std.mem.Allocator;

pub const Error = error{Corrupt} || Allocator.Error;

/// `width` bits from position `bit`, lowest first. They must be there.
inline fn bitsAt(in: []const u8, bit: usize, width: u7) u64 {
    const byte = bit / 8;
    const shift: u6 = @intCast(bit % 8);
    if (width <= 56 and in.len - byte >= 8) {
        const mask = (@as(u64, 1) << @intCast(width)) - 1;
        return std.mem.readInt(u64, in[byte..][0..8], .little) >> shift & mask;
    }
    var padded: [16]u8 = @splat(0);
    const part = in[byte..@min(in.len, byte + 9)];
    @memcpy(padded[0..part.len], part);
    const mask = (@as(u128, 1) << width) - 1;
    return @truncate(std.mem.readInt(u128, &padded, .little) >> shift & mask);
}

/// Values that start with a byte, 8 at a time. After the last there must be 8 bytes
/// more, as each is read with what follows it.
fn unpack(comptime T: type, comptime width: usize, in: []const u8, out: []T) void {
    const groups = out.len / 8;
    if (groups == 0) return;
    std.debug.assert(in.len >= groups * width + 8);
    const mask = (1 << width) - 1;
    for (0..groups) |g| {
        const from = in[g * width ..][0 .. width + 8];
        const to = out[g * 8 ..][0..8];
        inline for (0..8) |k| {
            const bit = k * width;
            to[k] = @intCast(std.mem.readInt(u32, from[bit / 8 ..][0..4], .little) >> (bit % 8) & mask);
        }
    }
}

test "values are unpacked in any pieces" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    for (1..33) |width| {
        const count = 8 * 40;
        const in = try gpa.alloc(u8, 2 + 40 * width);
        defer gpa.free(in);
        random.bytes(in);
        // Bit-packed groups, 40 of them
        in[0] = 40 << 1 | 1;
        const bytes = in[1..][0 .. 40 * width];
        for (0..50) |_| {
            var hybrid: Hybrid = .{ .in = .{ .rest = in[0 .. 1 + bytes.len] }, .width = @intCast(width) };
            var out: [count]u32 = undefined;
            var done: usize = 0;
            while (done < count) {
                const n = random.intRangeAtMost(usize, 1, @min(count - done, random.uintLessThan(usize, 100) + 1));
                try hybrid.read(u32, out[done..][0..n]);
                done += n;
            }
            for (out, 0..) |v, i| try std.testing.expectEqual(bitsAt(bytes, i * width, @intCast(width)), v);
        }
    }
}

/// Runs of one value mixed with bit-packed values.
pub const Hybrid = struct {
    in: Reader,
    /// 0 to 32
    width: u6,
    left: usize = 0,
    /// Null in a run of one value
    literals: ?[]const u8 = null,
    bit: usize = 0,
    value: u32 = 0,

    pub fn init(in: []const u8, width: u6) Hybrid {
        std.debug.assert(width <= 32);
        return .{ .in = .{ .rest = in }, .width = width };
    }

    pub fn read(self: *Hybrid, comptime T: type, out: []T) error{Corrupt}!void {
        // There is only one value then, and some writers write nothing at all
        if (self.width == 0) return @memset(out, 0);
        var done: usize = 0;
        while (done < out.len) {
            if (self.left == 0) try self.nextRun();
            const part = out[done..][0..@min(self.left, out.len - done)];
            if (self.literals) |literals| {
                // The last run may be cut off, as long as nobody needs the rest
                if (part.len > (literals.len * 8 - self.bit) / self.width) return error.Corrupt;
                var at: usize = 0;
                // Up to a byte that a value starts with. From there on, 8 of them
                // take as many bytes as each has bits.
                while (at < part.len and self.bit % 8 != 0) : (at += 1) try self.one(T, literals, &part[at]);
                switch (self.width) {
                    inline 1...@min(@bitSizeOf(T), 24) => |width| {
                        const from = literals[self.bit / 8 ..];
                        const groups = @min((part.len - at) / 8, (from.len -| 8) / width);
                        unpack(T, width, from, part[at..][0 .. groups * 8]);
                        at += groups * 8;
                        self.bit += groups * 8 * width;
                    },
                    else => {},
                }
                while (at < part.len) : (at += 1) try self.one(T, literals, &part[at]);
            } else @memset(part, std.math.cast(T, self.value) orelse return error.Corrupt);
            self.left -= part.len;
            done += part.len;
        }
    }

    fn one(self: *Hybrid, comptime T: type, literals: []const u8, out: *T) error{Corrupt}!void {
        out.* = std.math.cast(T, bitsAt(literals, self.bit, self.width)) orelse return error.Corrupt;
        self.bit += self.width;
    }

    fn nextRun(self: *Hybrid) error{Corrupt}!void {
        const header = std.math.cast(u32, try self.in.varint()) orelse return error.Corrupt;
        if (header & 1 == 1) {
            const size = @as(u64, header >> 1) * self.width;
            self.left = @as(usize, header >> 1) * 8;
            self.literals = try self.in.take(@intCast(@min(size, self.in.rest.len)));
            self.bit = 0;
        } else {
            self.left = header >> 1;
            self.literals = null;
            self.value = std.mem.readVarInt(u32, try self.in.take((@as(usize, self.width) + 7) / 8), .little);
            if (self.width < 32 and self.value >> @intCast(self.width) != 0) return error.Corrupt;
        }
    }
};

/// The levels of old files: highest bit first, without runs.
pub const BitPacked = struct {
    in: []const u8,
    width: u6,
    bit: usize = 0,

    pub fn read(self: *BitPacked, out: []u8) error{Corrupt}!void {
        if (out.len > (self.in.len * 8 - self.bit) / self.width) return error.Corrupt;
        for (out) |*level| {
            level.* = 0;
            for (0..self.width) |_| {
                level.* = level.* << 1 | (self.in[self.bit / 8] >> @intCast(7 - self.bit % 8) & 1);
                self.bit += 1;
            }
        }
    }
};

/// DELTA_BINARY_PACKED
pub const Delta = struct {
    in: Reader,
    miniblocks: usize,
    per_miniblock: usize,
    /// Values still to come
    left: usize,
    first: bool = true,
    last: i64,
    min_delta: i64 = 0,
    /// Of the miniblocks that follow the current one
    widths: []const u8 = &.{},
    width: u7 = 0,
    bits: []const u8 = &.{},
    bit: usize = 0,
    left_in_miniblock: usize = 0,

    pub fn init(in: []const u8) error{Corrupt}!Delta {
        var r: Reader = .{ .rest = in };
        const block = try r.varint();
        const miniblocks = try r.varint();
        const total = try r.varint();
        const first = try r.zigzag();
        if (miniblocks == 0 or block > 1 << 31 or block % miniblocks != 0 or total > 1 << 31) return error.Corrupt;
        const per_miniblock = block / miniblocks;
        if (per_miniblock == 0 or per_miniblock % 8 != 0) return error.Corrupt;
        return .{
            .in = r,
            .miniblocks = @intCast(miniblocks),
            .per_miniblock = @intCast(per_miniblock),
            .left = @intCast(total),
            .last = first,
        };
    }

    pub fn read(self: *Delta, comptime T: type, out: []T) error{Corrupt}!void {
        if (out.len > self.left) return error.Corrupt;
        self.left -= out.len;
        var done: usize = 0;
        if (self.first and out.len > 0) {
            self.first = false;
            out[0] = @truncate(self.last);
            done = 1;
        }
        while (done < out.len) {
            if (self.left_in_miniblock == 0) try self.nextMiniblock();
            const part = out[done..][0..@min(self.left_in_miniblock, out.len - done)];
            if (self.width > 0 and part.len > (self.bits.len * 8 - self.bit) / self.width) return error.Corrupt;
            for (part) |*v| {
                const delta: i64 = if (self.width == 0) 0 else @bitCast(bitsAt(self.bits, self.bit, self.width));
                self.bit += self.width;
                self.last +%= self.min_delta +% delta;
                v.* = @truncate(self.last);
            }
            self.left_in_miniblock -= part.len;
            done += part.len;
        }
    }

    fn nextMiniblock(self: *Delta) error{Corrupt}!void {
        if (self.widths.len == 0) {
            self.min_delta = try self.in.zigzag();
            self.widths = try self.in.take(self.miniblocks);
        }
        if (self.widths[0] > 64) return error.Corrupt;
        self.width = @intCast(self.widths[0]);
        self.widths = self.widths[1..];
        const size = self.per_miniblock / 8 * self.width;
        self.bits = try self.in.take(@min(size, self.in.rest.len));
        self.bit = 0;
        self.left_in_miniblock = self.per_miniblock;
    }

    /// What follows after the last value.
    fn end(self: Delta) error{Corrupt}![]const u8 {
        var copy = self;
        if (copy.left > 0) copy.left -= 1; // the first is in the header
        while (copy.left > 0) {
            try copy.nextMiniblock();
            copy.left -|= copy.per_miniblock;
        }
        return copy.in.rest;
    }
};

/// Space for values that are not in one piece in the page.
pub const Scratch = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Scratch) void {
        self.bytes.deinit(self.gpa);
    }
};

/// How many values are decoded in one step.
pub const step = 1024;

/// The values of one page. Nulls are not among them.
pub const Values = union(enum) {
    none,
    /// Also for byte arrays, each after its length
    plain: Reader,
    bits: struct { in: []const u8, bit: usize = 0 },
    runs: Hybrid,
    /// Positions in the dictionary
    dictionary: Hybrid,
    delta: Delta,
    delta_length: struct { lengths: Delta, bytes: Reader },
    delta_bytes: struct { prefixes: Delta, lengths: Delta, bytes: Reader },
    /// First byte of every value, then all second bytes and so on
    split: struct { in: []const u8, count: usize, at: usize = 0 },

    pub fn deltaLength(in: []const u8) error{Corrupt}!Values {
        const lengths: Delta = try .init(in);
        return .{ .delta_length = .{ .lengths = lengths, .bytes = .{ .rest = try lengths.end() } } };
    }

    pub fn deltaBytes(in: []const u8) error{Corrupt}!Values {
        const prefixes: Delta = try .init(in);
        const lengths: Delta = try .init(try prefixes.end());
        return .{ .delta_bytes = .{ .prefixes = prefixes, .lengths = lengths, .bytes = .{ .rest = try lengths.end() } } };
    }

    pub fn splitStreams(in: []const u8, width: usize) error{Corrupt}!Values {
        if (in.len % width != 0) return error.Corrupt;
        return .{ .split = .{ .in = in, .count = in.len / width } };
    }

    /// Fills `out`, of at most `step` values. `length` is that of a fixed length
    /// byte array, or 0. Byte arrays point into the page or into `scratch`, until
    /// the next call; `last` keeps the last one of DELTA_BYTE_ARRAY.
    pub fn read(self: *Values, comptime P: type, out: []P, length: usize, scratch: *Scratch, last: *Scratch) Error!void {
        std.debug.assert(out.len <= step);
        if (out.len == 0) return;
        const is_bytes = P == []const u8;
        switch (self.*) {
            .none, .dictionary => return error.Corrupt,
            .plain => |*in| {
                if (P == bool) return error.Corrupt;
                if (is_bytes) {
                    for (out) |*v| {
                        const n = if (length > 0) length else std.mem.readInt(u32, (try in.take(4))[0..4], .little);
                        v.* = try in.take(n);
                    }
                } else @memcpy(std.mem.sliceAsBytes(out), try in.take(out.len * @sizeOf(P)));
            },
            .bits => |*b| {
                if (P != bool or out.len > b.in.len * 8 - b.bit) return error.Corrupt;
                for (out) |*v| {
                    v.* = b.in[b.bit / 8] >> @intCast(b.bit % 8) & 1 == 1;
                    b.bit += 1;
                }
            },
            .runs => |*runs| {
                if (P != bool) return error.Corrupt;
                var bits: [step]u8 = undefined;
                try runs.read(u8, bits[0..out.len]);
                for (out, bits[0..out.len]) |*v, bit| v.* = bit != 0;
            },
            .delta => |*delta| if (P == i32 or P == i64) try delta.read(P, out) else return error.Corrupt,
            .delta_length => |*d| {
                if (!is_bytes) return error.Corrupt;
                var lengths: [step]i64 = undefined;
                try d.lengths.read(i64, lengths[0..out.len]);
                for (out, lengths[0..out.len]) |*v, n| v.* = try d.bytes.take(std.math.cast(usize, n) orelse return error.Corrupt);
            },
            .delta_bytes => |*d| {
                if (!is_bytes) return error.Corrupt;
                var prefixes: [step]i64 = undefined;
                var lengths: [step]i64 = undefined;
                try d.prefixes.read(i64, prefixes[0..out.len]);
                try d.lengths.read(i64, lengths[0..out.len]);
                scratch.bytes.clearRetainingCapacity();
                // Positions first: the memory moves while it grows
                var ends: [step]usize = undefined;
                var previous = last.bytes.items;
                for (out, 0..) |_, i| {
                    const prefix = std.math.cast(usize, prefixes[i]) orelse return error.Corrupt;
                    const suffix = try d.bytes.take(std.math.cast(usize, lengths[i]) orelse return error.Corrupt);
                    if (prefix > previous.len) return error.Corrupt;
                    if (length > 0 and prefix + suffix.len != length) return error.Corrupt;
                    const start = scratch.bytes.items.len;
                    const in_scratch = i > 0;
                    const previous_start = if (in_scratch) start - previous.len else 0;
                    try scratch.bytes.ensureUnusedCapacity(scratch.gpa, prefix + suffix.len);
                    const source = if (in_scratch) scratch.bytes.items[previous_start..][0..prefix] else previous[0..prefix];
                    scratch.bytes.appendSliceAssumeCapacity(source);
                    scratch.bytes.appendSliceAssumeCapacity(suffix);
                    previous = scratch.bytes.items[start..];
                    ends[i] = scratch.bytes.items.len;
                }
                last.bytes.clearRetainingCapacity();
                try last.bytes.appendSlice(last.gpa, previous);
                var start: usize = 0;
                for (out, ends[0..out.len]) |*v, end| {
                    v.* = scratch.bytes.items[start..end];
                    start = end;
                }
            },
            .split => |*s| {
                if (out.len > s.count - s.at) return error.Corrupt;
                if (is_bytes) {
                    try scratch.bytes.resize(scratch.gpa, out.len * length);
                    for (out, 0..) |*v, i| v.* = scratch.bytes.items[i * length ..][0..length];
                    unsplit(s.in, s.count, s.at, scratch.bytes.items, length);
                } else if (P == bool or P == [12]u8) {
                    return error.Corrupt;
                } else unsplit(s.in, s.count, s.at, std.mem.sliceAsBytes(out), @sizeOf(P));
                s.at += out.len;
            },
        }
    }

    fn unsplit(in: []const u8, count: usize, at: usize, out: []u8, width: usize) void {
        for (0..width) |stream| {
            const from = in[stream * count + at ..][0 .. out.len / width];
            for (from, 0..) |byte, i| out[i * width + stream] = byte;
        }
    }
};

const testing = std.testing;

test "runs and bit-packed values" {
    // The numbers 0 to 7 with three bits each, from the format's description
    var packed_values: Hybrid = .init(&.{ 0x03, 0x88, 0xc6, 0xfa, 0x0a, 5 }, 3);
    var out: [13]u8 = undefined;
    try packed_values.read(u8, out[0..3]);
    try packed_values.read(u8, out[3..]);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6, 7, 5, 5, 5, 5, 5 }, &out);
    try testing.expectError(error.Corrupt, packed_values.read(u8, out[0..1]));
    var too_large: Hybrid = .init(&.{ 0x0a, 9 }, 3);
    try testing.expectError(error.Corrupt, too_large.read(u8, out[0..1]));

    var old: BitPacked = .{ .in = &.{ 0x05, 0x39, 0x77 }, .width = 3 };
    try old.read(out[0..8]);
    try testing.expectEqualSlices(u8, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }, out[0..8]);
}

test "deltas" {
    // Both examples of the format's description, with blocks of 128 and 4 parts
    var same: Delta = try .init(&.{ 0x80, 1, 4, 5, 2, 2, 0, 0, 0, 0 });
    var out: [8]i64 = undefined;
    try same.read(i64, out[0..5]);
    try testing.expectEqualSlices(i64, &.{ 1, 2, 3, 4, 5 }, out[0..5]);
    try testing.expectError(error.Corrupt, same.read(i64, out[0..1]));

    const mixed: Delta = try .init(&[_]u8{ 0x80, 1, 4, 8, 14, 3, 2, 0, 0, 0, 0xc0, 0x3f } ++ [_]u8{0} ** 6 ++ "rest".*);
    var copy = mixed;
    try copy.read(i64, out[0..2]);
    try copy.read(i64, out[2..]);
    try testing.expectEqualSlices(i64, &.{ 7, 5, 3, 1, 2, 3, 4, 5 }, &out);
    try testing.expectEqualStrings("rest", try mixed.end());
}

test "strings that share a beginning" {
    // From the format's description: axis, axle, babble, babyhood
    var scratch: Scratch = .{ .gpa = testing.allocator };
    defer scratch.deinit();
    var last: Scratch = .{ .gpa = testing.allocator };
    defer last.deinit();
    // Prefixes 0 2 0 3: deltas 2 -2 3, lowest -2, so 4 0 5 in three bits
    // Suffixes 4 2 6 5: deltas -2 4 -1, lowest -2, so 0 6 1 in three bits
    const in = [_]u8{ 0x80, 1, 4, 4, 0, 3, 3, 0, 0, 0, 0x44, 0x01 } ++ [_]u8{0} ** 10 ++
        [_]u8{ 0x80, 1, 4, 4, 8, 3, 3, 0, 0, 0, 0x70, 0x00 } ++ [_]u8{0} ** 10 ++ "axislebabbleyhood".*;
    for ([_]usize{ 1, 3, 4 }) |first| {
        var values: Values = try .deltaBytes(&in);
        last.bytes.clearRetainingCapacity();
        var out: [4][]const u8 = undefined;
        const expected = [_][]const u8{ "axis", "axle", "babble", "babyhood" };
        try values.read([]const u8, out[0..first], 0, &scratch, &last);
        for (expected[0..first], out[0..first]) |a, b| try testing.expectEqualStrings(a, b);
        try values.read([]const u8, out[first..], 0, &scratch, &last);
        for (expected[first..], out[first..]) |a, b| try testing.expectEqualStrings(a, b);
    }
}
