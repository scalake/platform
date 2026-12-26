//! Thrift's compact protocol, for the structs declared in format.zig.
//! https://github.com/apache/thrift/blob/master/doc/specs/thrift-compact-protocol.md

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{Corrupt} || Allocator.Error;

const Wire = enum(u4) { stop, true, false, byte, i16, i32, i64, double, binary, list, set, map, @"struct", uuid, _ };

pub const Reader = struct {
    rest: []const u8,

    pub fn take(r: *Reader, n: usize) error{Corrupt}![]const u8 {
        if (n > r.rest.len) return error.Corrupt;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    pub fn byte(r: *Reader) error{Corrupt}!u8 {
        return (try r.take(1))[0];
    }

    pub fn varint(r: *Reader) error{Corrupt}!u64 {
        var value: u64 = 0;
        for (0..10) |i| {
            const b = try r.byte();
            if (i == 9 and b > 1) return error.Corrupt;
            value |= @as(u64, b & 0x7f) << @intCast(7 * i);
            if (b < 0x80) return value;
        }
        return error.Corrupt;
    }

    pub fn zigzag(r: *Reader) error{Corrupt}!i64 {
        const n = try r.varint();
        return @bitCast((n >> 1) ^ (0 -% (n & 1)));
    }

    /// Reads a struct. Its type declares `ids`, the number of each field in
    /// order. A field without a default is required; unknown ones are skipped.
    /// Lists come from `arena`, and binary values point into the input.
    pub fn read(r: *Reader, arena: Allocator, comptime T: type) Error!T {
        const fields = @typeInfo(T).@"struct".fields;
        comptime std.debug.assert(fields.len == T.ids.len);
        var value: T = undefined;
        var seen: [fields.len]bool = @splat(false);
        var id: i16 = 0;
        while (true) {
            const header = try r.byte();
            const wire: Wire = @enumFromInt(header & 15);
            if (wire == .stop) break;
            id = if (header >> 4 == 0)
                std.math.cast(i16, try r.zigzag()) orelse return error.Corrupt
            else
                std.math.add(i16, id, header >> 4) catch return error.Corrupt;
            inline for (fields, T.ids, 0..) |field, field_id, i| {
                if (id == field_id) {
                    // Some writers use numbers of later standard fields for
                    // their own. Like other readers, pass over those.
                    if (@typeInfo(field.type) == .optional and !fits(NotOptional(field.type), wire, r.rest)) {
                        try r.skip(wire, 0);
                        break;
                    }
                    @field(value, field.name) = try r.one(arena, NotOptional(field.type), wire);
                    seen[i] = true;
                    break;
                }
            } else try r.skip(wire, 0);
        }
        inline for (fields, seen) |field, was_seen| if (!was_seen) {
            if (field.defaultValue()) |default| @field(value, field.name) = default else return error.Corrupt;
        };
        return value;
    }

    fn one(r: *Reader, arena: Allocator, comptime T: type, wire: Wire) Error!T {
        if (T == bool) return switch (wire) {
            .true => true,
            .false => false,
            else => error.Corrupt,
        };
        if (T == []const u8) {
            if (wire != .binary) return error.Corrupt;
            return r.take(std.math.cast(usize, try r.varint()) orelse return error.Corrupt);
        }
        switch (@typeInfo(T)) {
            .int => {
                // Another width than declared is a sign of damage
                if (wire != @as(Wire, switch (T) {
                    i8 => .byte,
                    i16 => .i16,
                    i32 => .i32,
                    i64 => .i64,
                    else => comptime unreachable,
                })) return error.Corrupt;
                if (T == i8) return @bitCast(try r.byte());
                const n = try r.zigzag();
                return std.math.cast(T, n) orelse error.Corrupt;
            },
            .@"enum" => |info| return @enumFromInt(try r.one(arena, info.tag_type, wire)),
            .@"struct" => return if (wire == .@"struct") r.read(arena, T) else error.Corrupt,
            .pointer => |info| {
                if (wire != .list) return error.Corrupt;
                const n, const element = try r.listHeader();
                // Grown step by step: the stated length may be a lie
                var list: std.ArrayList(info.child) = .empty;
                for (0..n) |_| try list.append(arena, if (info.child == bool) switch (element) {
                    // Here the value is not in the type
                    .true, .false => switch (try r.byte()) {
                        1 => true,
                        0, 2 => false,
                        else => return error.Corrupt,
                    },
                    else => return error.Corrupt,
                } else try r.one(arena, info.child, element));
                return list.toOwnedSlice(arena);
            },
            else => comptime unreachable,
        }
    }

    fn listHeader(r: *Reader) error{Corrupt}!struct { usize, Wire } {
        const header = try r.byte();
        const n = if (header >> 4 == 15) try r.varint() else header >> 4;
        if (n > r.rest.len) return error.Corrupt; // every element takes a byte
        return .{ @intCast(n), @enumFromInt(header & 15) };
    }

    fn skip(r: *Reader, wire: Wire, depth: usize) error{Corrupt}!void {
        if (depth > 32) return error.Corrupt;
        switch (wire) {
            .true, .false => {},
            .byte => _ = try r.byte(),
            .i16, .i32, .i64 => _ = try r.varint(),
            .double => _ = try r.take(8),
            .uuid => _ = try r.take(16),
            .binary => _ = try r.take(std.math.cast(usize, try r.varint()) orelse return error.Corrupt),
            .list, .set => {
                const n, const element = try r.listHeader();
                for (0..n) |_| try r.skipElement(element, depth);
            },
            .map => {
                const n = try r.varint();
                if (n == 0) return;
                if (n > r.rest.len) return error.Corrupt;
                const kinds = try r.byte();
                for (0..@intCast(n)) |_| {
                    try r.skipElement(@enumFromInt(kinds >> 4), depth);
                    try r.skipElement(@enumFromInt(kinds & 15), depth);
                }
            },
            .@"struct" => while (true) {
                const header = try r.byte();
                const field: Wire = @enumFromInt(header & 15);
                if (field == .stop) return;
                if (header >> 4 == 0) _ = try r.varint();
                try r.skip(field, depth + 1);
            },
            .stop, _ => return error.Corrupt,
        }
    }

    /// Outside of a struct a boolean has a byte of its own.
    fn skipElement(r: *Reader, wire: Wire, depth: usize) error{Corrupt}!void {
        if (wire == .true or wire == .false) _ = try r.byte() else try r.skip(wire, depth + 1);
    }
};

/// Appends a struct. Fields that are null are left out.
pub fn write(gpa: Allocator, out: *std.ArrayList(u8), value: anytype) Allocator.Error!void {
    const T = @TypeOf(value);
    var last: i16 = 0;
    inline for (@typeInfo(T).@"struct".fields, T.ids) |field, id| skip: {
        const v = if (@typeInfo(field.type) == .optional) @field(value, field.name) orelse break :skip else @field(value, field.name);
        const wire: u8 = if (@TypeOf(v) == bool) (if (v) 1 else 2) else @intFromEnum(comptime wireOf(@TypeOf(v)));
        if (id > last and id - last < 16) {
            try out.append(gpa, @as(u8, @intCast(id - last)) << 4 | wire);
        } else {
            try out.append(gpa, wire);
            try writeZigzag(gpa, out, id);
        }
        last = id;
        if (@TypeOf(v) != bool) try writeOne(gpa, out, v);
    }
    try out.append(gpa, 0);
}

fn fits(comptime T: type, wire: Wire, rest: []const u8) bool {
    if (T == bool) return wire == .true or wire == .false;
    if (wire != comptime wireOf(T)) return false;
    if (comptime wireOf(T) != .list) return true;
    // A list begins with the type of its elements
    return rest.len == 0 or fits(std.meta.Child(T), @enumFromInt(rest[0] & 15), "");
}

fn wireOf(comptime T: type) Wire {
    if (T == bool) return .true;
    if (T == []const u8) return .binary;
    return switch (@typeInfo(T)) {
        .int => switch (T) {
            i8 => .byte,
            i16 => .i16,
            i32 => .i32,
            i64 => .i64,
            else => unreachable,
        },
        .@"enum" => .i32,
        .@"struct" => .@"struct",
        .pointer => .list,
        else => unreachable,
    };
}

fn writeOne(gpa: Allocator, out: *std.ArrayList(u8), v: anytype) Allocator.Error!void {
    const T = @TypeOf(v);
    if (T == bool) return out.append(gpa, if (v) 1 else 2);
    if (T == i8) return out.append(gpa, @bitCast(v));
    if (T == []const u8) {
        try writeVarint(gpa, out, v.len);
        return out.appendSlice(gpa, v);
    }
    switch (@typeInfo(T)) {
        .int => try writeZigzag(gpa, out, v),
        .@"enum" => try writeZigzag(gpa, out, @intFromEnum(v)),
        .@"struct" => try write(gpa, out, v),
        .pointer => |info| {
            const wire = @as(u8, @intFromEnum(comptime wireOf(info.child)));
            if (v.len < 15) {
                try out.append(gpa, @as(u8, @intCast(v.len)) << 4 | wire);
            } else {
                try out.append(gpa, 0xf0 | wire);
                try writeVarint(gpa, out, v.len);
            }
            for (v) |element| try writeOne(gpa, out, element);
        },
        else => comptime unreachable,
    }
}

fn writeZigzag(gpa: Allocator, out: *std.ArrayList(u8), v: i64) Allocator.Error!void {
    try writeVarint(gpa, out, @bitCast(v << 1 ^ v >> 63));
}

pub fn writeVarint(gpa: Allocator, out: *std.ArrayList(u8), v: u64) Allocator.Error!void {
    var rest = v;
    while (rest >= 0x80) : (rest >>= 7) try out.append(gpa, @as(u8, @truncate(rest)) | 0x80);
    try out.append(gpa, @intCast(rest));
}

fn NotOptional(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}

test "what is written reads back" {
    const Inner = struct {
        a: i64,
        b: ?bool = null,
        pub const ids = .{ 1, 40 };
    };
    const Outer = struct {
        names: []const []const u8,
        small: i8,
        off: bool,
        missing: ?i32 = null,
        inner: []const Inner,
        pub const ids = .{ 3, 4, 5, 6, 30 };
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const value: Outer = .{
        .names = &(.{"x"} ** 20),
        .small = -3,
        .off = false,
        .inner = &.{ .{ .a = std.math.minInt(i64), .b = true }, .{ .a = std.math.maxInt(i64) } },
    };
    var out: std.ArrayList(u8) = .empty;
    try write(arena.allocator(), &out, value);
    var r: Reader = .{ .rest = out.items };
    try std.testing.expectEqualDeep(value, try r.read(arena.allocator(), Outer));
    try std.testing.expectEqual(0, r.rest.len);
}

test "an optional field of another type is passed over" {
    const Text = struct {
        a: []const u8,
        pub const ids = .{1};
    };
    const Optional = struct {
        a: ?i32 = null,
        b: i32 = 0,
        pub const ids = .{ 1, 2 };
    };
    const Required = struct {
        a: i32,
        pub const ids = .{1};
    };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(std.testing.allocator);
    try write(std.testing.allocator, &out, Text{ .a = "word" });
    var r: Reader = .{ .rest = out.items };
    try std.testing.expectEqual(Optional{}, try r.read(std.testing.failing_allocator, Optional));
    r = .{ .rest = out.items };
    try std.testing.expectError(error.Corrupt, r.read(std.testing.failing_allocator, Required));
}

test "known, unknown and missing fields" {
    const Inner = struct {
        a: i32,
        pub const ids = .{1};
    };
    const Outer = struct {
        flag: bool,
        name: ?[]const u8 = null,
        inner: []const Inner,
        pub const ids = .{ 1, 2, 20 };
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    // flag, an unknown map of byte to bool, then field 20 with a long header
    var r: Reader = .{ .rest = &.{ 0x11, 0x3b, 1, 0x31, 9, 1, 0x0c - 3, 40, 0x2c, 0x15, 3, 0, 0x15, 4, 0, 0, 77 } };
    const value = try r.read(arena.allocator(), Outer);
    try std.testing.expect(value.flag and value.name == null);
    try std.testing.expectEqualSlices(Inner, &.{ .{ .a = -2 }, .{ .a = 2 } }, value.inner);
    try std.testing.expectEqualSlices(u8, &.{77}, r.rest);

    r = .{ .rest = &.{ 0x11, 0 } };
    try std.testing.expectError(error.Corrupt, r.read(arena.allocator(), Outer));
    r = .{ .rest = &.{ 0x11, 0x09, 40, 0xfc, 0xff, 0xff, 0x03 } };
    try std.testing.expectError(error.Corrupt, r.read(arena.allocator(), Outer));
}
