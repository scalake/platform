const std = @import("std");
const calendar = @import("calendar.zig");
const decimal = @import("decimal.zig");
const text = @import("text.zig");
const DataType = @import("value.zig").DataType;
const Value = @import("value.zig").Value;
const Zone = @import("zone.zig").Zone;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No value of the one type can become the other.
    NotCastable,
    /// The value does not fit the target type.
    OutOfRange,
    /// The text does not spell a value of the target type.
    InvalidText,
    /// Two keys of a map became equal.
    DuplicateKey,
    /// A null where the target type allows none.
    UnexpectedNull,
} || Allocator.Error;

/// Whether the types have a cast at all. A particular value may still not fit.
pub fn castable(from: DataType, to: DataType) bool {
    return switch (from) {
        .string => switch (to) {
            .list, .@"struct", .map => false,
            else => true,
        },
        .binary => to == .binary or to == .string,
        .date => switch (to) {
            .date, .string, .timestamp, .timestamp_tz => true,
            else => false,
        },
        .timestamp => switch (to) {
            .timestamp, .string, .date, .time, .timestamp_tz => true,
            else => false,
        },
        .timestamp_tz => switch (to) {
            .timestamp_tz, .string, .date, .timestamp => true,
            else => false,
        },
        .time => to == .time or to == .string,
        .interval => to == .interval or to == .string,
        .list => |item| to == .list and castable(item.element, to.list.element),
        .@"struct" => |fields| to == .@"struct" and fields.len == to.@"struct".len and
            for (fields, to.@"struct") |f, t| {
                if (!std.mem.eql(u8, f.name, t.name) or !castable(f.type, t.type)) break false;
            } else true,
        .map => |map| to == .map and castable(map.key, to.map.key) and castable(map.value, to.map.value),
        else => switch (to) { // boolean and every number
            .binary, .date, .time, .timestamp, .timestamp_tz, .interval, .list, .@"struct", .map => false,
            else => true,
        },
    };
}

/// Converts `value`. Null stays null. New memory comes from `arena`; the result
/// may also point into `value`. `zone` is where local times are, for casts
/// between instants and local dates, times and text.
pub fn cast(arena: Allocator, value: Value, from: DataType, to: DataType, zone: Zone) Error!Value {
    if (!castable(from, to)) return error.NotCastable;
    return convert(arena, value, from, to, zone);
}

/// `castable` has already been checked for the whole type.
fn convert(arena: Allocator, value: Value, from: DataType, to: DataType, zone: Zone) Error!Value {
    if (value == .null) return .null;
    if (to == .string) return .{ .bytes = try toText(arena, value, from, zone) };
    return switch (from) {
        .string => fromText(arena, value.bytes, to, zone),
        .boolean => fromInteger(@intFromBool(value.boolean), to),
        .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64 => fromInteger(value.int, to),
        .float32, .float64 => fromFloat(value.float, to),
        .decimal => |d| fromDecimal(value.int, d.scale, to),
        .date => switch (to) {
            .date => value,
            .timestamp => .{ .micros = midnight(value.date) },
            .timestamp_tz => .{ .micros = try text.toInstant(midnight(value.date), zone) },
            else => unreachable,
        },
        .timestamp => switch (to) {
            .timestamp_tz => .{ .micros = try text.toInstant(value.micros, zone) },
            else => fromLocal(value.micros, to),
        },
        .timestamp_tz => switch (to) {
            .timestamp_tz => value,
            else => fromLocal(try text.toLocal(value.micros, zone), to),
        },
        .binary, .time, .interval => value,
        .list => |item| {
            const items = try arena.alloc(Value, value.items.len);
            for (value.items, items) |in, *out| {
                if (in == .null and !to.list.nullable) return error.UnexpectedNull;
                out.* = try convert(arena, in, item.element, to.list.element, zone);
            }
            return .{ .items = items };
        },
        .@"struct" => |fields| {
            const items = try arena.alloc(Value, fields.len);
            for (value.items, items, fields, to.@"struct") |in, *out, f, t| {
                if (in == .null and !t.nullable) return error.UnexpectedNull;
                out.* = try convert(arena, in, f.type, t.type, zone);
            }
            return .{ .items = items };
        },
        .map => |map| {
            const entries = try arena.alloc(Value.Entry, value.entries.len);
            for (value.entries, entries, 0..) |in, *out, i| {
                if (in.value == .null and !to.map.nullable) return error.UnexpectedNull;
                out.key = try convert(arena, in.key, map.key, to.map.key, zone);
                out.value = try convert(arena, in.value, map.value, to.map.value, zone);
                for (entries[0..i]) |earlier| if (earlier.key.eql(out.key)) return error.DuplicateKey;
            }
            return .{ .entries = entries };
        },
    };
}

fn midnight(day: i32) i64 {
    return @as(i64, day) * calendar.micros_per_day;
}

fn fromLocal(micros: i64, to: DataType) Value {
    return switch (to) {
        .timestamp => .{ .micros = micros },
        .date => .{ .date = @intCast(@divFloor(micros, calendar.micros_per_day)) },
        .time => .{ .micros = @mod(micros, calendar.micros_per_day) },
        else => unreachable,
    };
}

fn fromInteger(n: i128, to: DataType) Error!Value {
    return switch (to) {
        .boolean => .{ .boolean = n != 0 },
        .float32 => .{ .float = @as(f32, @floatFromInt(n)) },
        .float64 => .{ .float = @floatFromInt(n) },
        .decimal => |d| .{ .int = decimal.rescale(n, 0, d) orelse return error.OutOfRange },
        else => {
            const range = to.integerRange().?;
            if (n < range.min or n > range.max) return error.OutOfRange;
            return .{ .int = n };
        },
    };
}

fn fromFloat(number: f64, to: DataType) Error!Value {
    switch (to) {
        // NaN is not zero, so it is true, as in C
        .boolean => return .{ .boolean = number != 0 },
        .float64 => return .{ .float = number },
        .float32 => {
            const narrow: f32 = @floatCast(number);
            if (std.math.isInf(narrow) and !std.math.isInf(number)) return error.OutOfRange;
            return .{ .float = narrow };
        },
        .decimal => |d| return .{ .int = decimal.fromFloat(number, d) orelse return error.OutOfRange },
        else => {
            if (!(@abs(number) < 1e30)) return error.OutOfRange; // also NaN
            return fromInteger(roundHalfEven(number), to);
        },
    }
}

fn roundHalfEven(number: f64) i128 {
    const below = @floor(number);
    const rest = number - below; // exact
    const n: i128 = @intFromFloat(below);
    if (rest < 0.5) return n;
    if (rest > 0.5) return n + 1;
    return n + @mod(n, 2);
}

fn fromDecimal(unscaled: i128, scale: u8, to: DataType) Error!Value {
    switch (to) {
        .boolean => return .{ .boolean = unscaled != 0 },
        .decimal => |d| return .{ .int = decimal.rescale(unscaled, scale, d) orelse return error.OutOfRange },
        // Through text, which rounds once and correctly
        inline .float32, .float64 => |_, tag| {
            var buffer: [64]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buffer);
            decimal.write(&writer, unscaled, scale) catch unreachable; // at most 41 bytes
            const T = if (tag == .float32) f32 else f64;
            return .{ .float = std.fmt.parseFloat(T, writer.buffered()) catch unreachable };
        },
        else => return fromInteger(decimal.toInteger(unscaled, scale), to),
    }
}

fn fromText(arena: Allocator, source: []const u8, to: DataType, zone: Zone) Error!Value {
    return switch (to) {
        .boolean => .{ .boolean = try text.parseBoolean(source) },
        .float32 => .{ .float = try text.parseFloat(f32, source) },
        .float64 => .{ .float = try text.parseFloat(f64, source) },
        .decimal => |d| .{ .int = try decimal.parse(text.trim(source), d) },
        .binary => .{ .bytes = try text.parseBinary(arena, source) },
        .date => .{ .date = try text.parseDate(source) },
        .time => .{ .micros = try text.parseTime(source) },
        .timestamp => .{ .micros = try text.parseTimestamp(source) },
        .timestamp_tz => .{ .micros = try text.parseInstant(source, zone) },
        .interval => .{ .interval = try text.parseInterval(source) },
        .string, .list, .@"struct", .map => unreachable,
        else => fromInteger(try text.parseInteger(source), to),
    };
}

fn toText(arena: Allocator, value: Value, from: DataType, zone: Zone) Error![]const u8 {
    if (from == .string) return value.bytes;
    if (from == .binary) {
        var out: std.Io.Writer.Allocating = .init(arena);
        text.writeBinary(&out.writer, value.bytes) catch return error.OutOfMemory;
        return out.written();
    }
    var buffer: [96]u8 = undefined; // longer than any of the texts below
    var writer: std.Io.Writer = .fixed(&buffer);
    (switch (from) {
        .boolean => writer.print("{}", .{value.boolean}),
        .float32 => text.writeFloat(&writer, f32, @floatCast(value.float)),
        .float64 => text.writeFloat(&writer, f64, value.float),
        .decimal => |d| decimal.write(&writer, value.int, d.scale),
        .date => text.writeDate(&writer, value.date),
        .time => text.writeTime(&writer, @intCast(value.micros)),
        .timestamp => text.writeTimestamp(&writer, value.micros),
        .timestamp_tz => text.writeInstant(
            &writer,
            try text.toLocal(value.micros, zone),
            zone.offsetAt(@divFloor(value.micros, calendar.micros_per_second)),
        ),
        .interval => text.writeInterval(&writer, value.interval),
        .string, .binary, .list, .@"struct", .map => unreachable,
        else => writer.print("{d}", .{value.int}),
    }) catch unreachable;
    return arena.dupe(u8, writer.buffered());
}
