//! The smallest and largest value of a page or column, as the format defines
//! them, so that readers can skip data.

const std = @import("std");
const columnar = @import("columnar");
const format = @import("format.zig");
const Leaf = @import("schema.zig").Leaf;
const Allocator = std.mem.Allocator;

pub const Bounds = struct {
    /// Whether there was a value that counts. NaN does not.
    any: bool = false,
    nulls: u64 = 0,
    nans: u64 = 0,
    /// Integers of every kind, and the digits of decimals
    int: [2]i128 = undefined,
    float: [2]f64 = undefined,
    bytes: [2]std.ArrayList(u8) = .{ .empty, .empty },

    pub fn deinit(self: *Bounds, gpa: Allocator) void {
        for (&self.bytes) |*b| b.deinit(gpa);
    }

    pub fn reset(self: *Bounds) void {
        self.any = false;
        self.nulls = 0;
        self.nans = 0;
    }

    pub fn addInt(self: *Bounds, low: i128, high: i128) void {
        self.int = if (self.any) .{ @min(self.int[0], low), @max(self.int[1], high) } else .{ low, high };
        self.any = true;
    }

    pub fn addFloat(self: *Bounds, v: f64) void {
        if (std.math.isNan(v)) {
            self.nans += 1;
            return;
        }
        self.float = if (self.any) .{ @min(self.float[0], v), @max(self.float[1], v) } else .{ v, v };
        self.any = true;
    }

    pub fn addBytes(self: *Bounds, gpa: Allocator, v: []const u8) Allocator.Error!void {
        for (&self.bytes, [_]std.math.Order{ .lt, .gt }) |*bound, better| {
            if (self.any and std.mem.order(u8, v, bound.items) != better) continue;
            bound.clearRetainingCapacity();
            try bound.appendSlice(gpa, v);
        }
        self.any = true;
    }

    pub fn merge(self: *Bounds, gpa: Allocator, leaf: Leaf, other: *const Bounds) Allocator.Error!void {
        self.nulls += other.nulls;
        self.nans += other.nans;
        if (!other.any) return;
        switch (leaf.type) {
            .string, .binary => for (other.bytes) |b| try self.addBytes(gpa, b.items),
            .float32, .float64 => for (other.float) |v| self.addFloat(v),
            else => self.addInt(other.int[0], other.int[1]),
        }
    }

    pub const Encoded = struct {
        min: []const u8,
        max: []const u8,
        min_exact: bool = true,
        max_exact: bool = true,
    };

    /// Null if nothing can be said about the values.
    pub fn encode(self: *const Bounds, arena: Allocator, leaf: Leaf) Allocator.Error!?Encoded {
        if (!self.any) return null;
        switch (leaf.type) {
            .interval => return null, // without a defined order
            .string, .binary => {
                const low = self.bytes[0].items;
                const high = self.bytes[1].items;
                const is_text = leaf.type == .string;
                const min = shorten(low, is_text);
                const max = if (high.len > longest) try roundUp(arena, shorten(high, is_text), is_text) else null;
                return .{
                    .min = try arena.dupe(u8, min),
                    .max = max orelse try arena.dupe(u8, high),
                    .min_exact = min.len == low.len,
                    .max_exact = max == null,
                };
            },
            .float32, .float64 => {
                // Zeros compare equal, so the bounds must cover both
                const low = if (self.float[0] == 0) -0.0 else self.float[0];
                const high = if (self.float[1] == 0) 0.0 else self.float[1];
                if (leaf.type == .float64) return .{ .min = try bytesOf(arena, low), .max = try bytesOf(arena, high) };
                return .{ .min = try bytesOf(arena, @as(f32, @floatCast(low))), .max = try bytesOf(arena, @as(f32, @floatCast(high))) };
            },
            else => {
                var all: [2][]const u8 = undefined;
                for (&all, self.int) |*bytes, v| bytes.* = switch (leaf.physical) {
                    .boolean => try bytesOf(arena, @as(u8, @intCast(v))),
                    .int32 => try bytesOf(arena, @as(i32, @truncate(v))),
                    .int64 => try bytesOf(arena, @as(i64, @truncate(v))),
                    else => big: {
                        var buffer: [16]u8 = undefined;
                        break :big try arena.dupe(u8, bigEndian(&buffer, v, leaf.length));
                    },
                };
                return .{ .min = all[0], .max = all[1] };
            },
        }
    }
};

fn bytesOf(arena: Allocator, v: anytype) Allocator.Error![]const u8 {
    return arena.dupe(u8, std.mem.asBytes(&v));
}

/// The last `length` bytes of a number, highest first.
pub fn bigEndian(buffer: *[16]u8, v: i128, length: usize) []const u8 {
    std.mem.writeInt(i128, buffer, v, .big);
    return buffer[16 - length ..];
}

/// Longer bounds are cut, to keep the index small.
const longest = 64;

fn shorten(v: []const u8, is_text: bool) []const u8 {
    if (v.len <= longest) return v;
    var n: usize = longest;
    // Not in the middle of a character
    if (is_text) while (n > 0 and v[n] & 0xc0 == 0x80) {
        n -= 1;
    };
    return v[0..n];
}

/// Something larger than everything that begins with `v`, or null if there is
/// nothing of that kind.
fn roundUp(arena: Allocator, v: []const u8, is_text: bool) Allocator.Error!?[]const u8 {
    var n = v.len;
    while (n > 0) {
        if (!is_text) {
            n -= 1;
            if (v[n] == 0xff) continue;
            const copy = try arena.dupe(u8, v[0 .. n + 1]);
            copy[n] += 1;
            return copy;
        }
        n -= 1;
        while (n > 0 and v[n] & 0xc0 == 0x80) n -= 1;
        const size = std.unicode.utf8ByteSequenceLength(v[n]) catch return null;
        if (n + size > v.len) return null;
        const c = std.unicode.utf8Decode(v[n..][0..size]) catch return null;
        if (c == 0x10ffff) continue;
        var buffer: [4]u8 = undefined;
        const next: u21 = if (c == 0xd7ff) 0xe000 else c + 1; // over the surrogates
        const len = std.unicode.utf8Encode(next, &buffer) catch unreachable;
        return try std.mem.concat(arena, u8, &.{ v[0..n], buffer[0..len] });
    }
    return null;
}

test "bounds of long text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const leaf: Leaf = .{ .physical = .byte_array, .length = 0, .type = .string, .unit = .micros, .max_def = 0, .max_rep = 0 };
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "a" ** 64, "a" ** 64, "a" ** 64 },
        .{ "a" ** 65, "a" ** 64, "a" ** 63 ++ "b" },
        .{ "a" ** 63 ++ "é", "a" ** 63, "a" ** 62 ++ "b" },
        .{ "a" ** 60 ++ "\u{10ffff}x", "a" ** 60 ++ "\u{10ffff}", "a" ** 59 ++ "b" },
        .{ "a" ** 61 ++ "\u{d7ff}x", "a" ** 61 ++ "\u{d7ff}", "a" ** 61 ++ "\u{e000}" },
        .{ "\u{10ffff}" ** 17, "\u{10ffff}" ** 16, "\u{10ffff}" ** 17 },
    };
    for (cases) |case| {
        var bounds: Bounds = .{};
        try bounds.addBytes(arena, case[0]);
        const encoded = (try bounds.encode(arena, leaf)).?;
        try std.testing.expectEqualStrings(case[1], encoded.min);
        try std.testing.expectEqualStrings(case[2], encoded.max);
        try std.testing.expectEqual(std.mem.eql(u8, case[0], case[1]), encoded.min_exact);
        try std.testing.expectEqual(std.mem.eql(u8, case[0], case[2]), encoded.max_exact);
    }
}
