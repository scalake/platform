const std = @import("std");

pub const DataType = union(enum) {
    boolean,
    int8,
    int16,
    int32,
    int64,
    uint8,
    uint16,
    uint32,
    uint64,
    float32,
    float64,
    decimal: Decimal,
    /// UTF-8 text
    string,
    /// Any bytes
    binary,
    /// A day, without a time
    date,
    /// A time of day, below 24:00
    time,
    /// A calendar date and time that belongs to no zone
    timestamp,
    /// An instant. The zone it is shown in is a setting, not part of the value.
    timestamp_tz,
    interval,
    list: *const List,
    @"struct": []const Field,
    map: *const Map,

    pub const Decimal = struct {
        /// Total digits, 1 to 38
        precision: u8,
        /// Digits after the point, at most `precision`
        scale: u8,
    };
    pub const List = struct { element: DataType, nullable: bool = true };
    pub const Field = struct { name: []const u8, type: DataType, nullable: bool = true };
    /// Keys are never null.
    pub const Map = struct { key: DataType, value: DataType, nullable: bool = true };

    pub const Kind = std.meta.Tag(DataType);

    pub const Range = struct { min: i128, max: i128 };

    pub fn eql(a: DataType, b: DataType) bool {
        if (a != @as(Kind, b)) return false;
        return switch (a) {
            .decimal => |x| std.meta.eql(x, b.decimal),
            .list => |x| x.nullable == b.list.nullable and x.element.eql(b.list.element),
            .@"struct" => |x| x.len == b.@"struct".len and for (x, b.@"struct") |f, g| {
                if (f.nullable != g.nullable or !std.mem.eql(u8, f.name, g.name) or !f.type.eql(g.type)) break false;
            } else true,
            .map => |x| x.nullable == b.map.nullable and x.key.eql(b.map.key) and x.value.eql(b.map.value),
            else => true,
        };
    }

    /// A copy that owns its names and nested types.
    pub fn dupe(self: DataType, arena: std.mem.Allocator) std.mem.Allocator.Error!DataType {
        switch (self) {
            .list => |list| {
                const copy = try arena.create(List);
                copy.* = .{ .element = try list.element.dupe(arena), .nullable = list.nullable };
                return .{ .list = copy };
            },
            .@"struct" => |fields| {
                const copy = try arena.alloc(Field, fields.len);
                for (fields, copy) |f, *c| c.* = .{
                    .name = try arena.dupe(u8, f.name),
                    .type = try f.type.dupe(arena),
                    .nullable = f.nullable,
                };
                return .{ .@"struct" = copy };
            },
            .map => |map| {
                const copy = try arena.create(Map);
                copy.* = .{ .key = try map.key.dupe(arena), .value = try map.value.dupe(arena), .nullable = map.nullable };
                return .{ .map = copy };
            },
            else => return self,
        }
    }

    /// What fits, for the integer types.
    pub fn integerRange(self: DataType) ?Range {
        return switch (self) {
            inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64 => |_, tag| {
                const T = switch (tag) {
                    .int8 => i8,
                    .int16 => i16,
                    .int32 => i32,
                    .int64 => i64,
                    .uint8 => u8,
                    .uint16 => u16,
                    .uint32 => u32,
                    .uint64 => u64,
                    else => comptime unreachable,
                };
                return .{ .min = std.math.minInt(T), .max = std.math.maxInt(T) };
            },
            else => null,
        };
    }
};

/// Months, days and time are kept apart: a month has no fixed number of days,
/// and a day is not always 24 hours.
pub const Interval = extern struct { months: i32 = 0, days: i32 = 0, micros: i64 = 0 };

/// One value. Which SQL type it has is known from its `DataType`.
pub const Value = union(enum) {
    null,
    boolean: bool,
    /// Every integer type, and the unscaled digits of a decimal
    int: i128,
    /// A float32 is held exactly
    float: f64,
    /// string and binary
    bytes: []const u8,
    /// Days since 1970-01-01
    date: i32,
    /// Microseconds since midnight, or since 1970-01-01 00:00:00 for timestamps
    micros: i64,
    interval: Interval,
    /// Elements of a list, fields of a struct
    items: []const Value,
    entries: []const Entry,

    pub const Entry = struct { key: Value, value: Value };

    /// Same value. Floats compare by bits.
    pub fn eql(a: Value, b: Value) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .null => true,
            .float => |x| @as(u64, @bitCast(x)) == @as(u64, @bitCast(b.float)),
            .bytes => |x| std.mem.eql(u8, x, b.bytes),
            .interval => |x| std.meta.eql(x, b.interval),
            .items => |x| x.len == b.items.len and for (x, b.items) |i, j| {
                if (!i.eql(j)) break false;
            } else true,
            .entries => |x| x.len == b.entries.len and for (x, b.entries) |i, j| {
                if (!i.key.eql(j.key) or !i.value.eql(j.value)) break false;
            } else true,
            inline .boolean, .int, .date, .micros => |x, tag| x == @field(b, @tagName(tag)),
        };
    }
};
