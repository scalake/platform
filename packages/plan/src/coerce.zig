//! Which types go together, and what comes out.

const std = @import("std");
const sql = @import("sql");
const types = @import("types");
const logical = @import("logical.zig");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;
const Expr = logical.Expr;

pub const max_precision = types.decimal.max_precision;

pub const FromSql = union(enum) {
    type: DataType,
    /// The part that is not known
    unknown: []const u8,
};

pub fn fromSql(arena: Allocator, t: sql.ast.DataType) Allocator.Error!FromSql {
    switch (t.kind) {
        .named => |n| {
            if (named(n.name)) |plain| {
                // varchar(10) limits nothing, as in DuckDB
                if (n.arguments.len > @intFromBool(plain == .string)) return .{ .unknown = n.name };
                return .{ .type = plain };
            }
            if (!std.mem.eql(u8, n.name, "decimal") and !std.mem.eql(u8, n.name, "numeric") and !std.mem.eql(u8, n.name, "dec")) return .{ .unknown = n.name };
            var sizes: [2]u8 = .{ 18, 3 };
            if (n.arguments.len > 2) return .{ .unknown = n.name };
            for (n.arguments, 0..) |a, i| sizes[i] = std.fmt.parseInt(u8, a, 10) catch return .{ .unknown = n.name };
            if (n.arguments.len == 1) sizes[1] = 0;
            if (sizes[0] == 0 or sizes[0] > max_precision or sizes[1] > sizes[0]) return .{ .unknown = "a decimal of that size" };
            return .{ .type = .{ .decimal = .{ .precision = sizes[0], .scale = sizes[1] } } };
        },
        .array => |a| {
            if (a.size != null) return .{ .unknown = "an array of fixed size" };
            const element = switch (try fromSql(arena, a.element.*)) {
                .type => |e| e,
                else => |u| return u,
            };
            const list = try arena.create(DataType.List);
            list.* = .{ .element = element };
            return .{ .type = .{ .list = list } };
        },
        .@"struct" => |fields| {
            const out = try arena.alloc(DataType.Field, fields.len);
            for (out, fields) |*field, from| field.* = .{ .name = from.name.text, .type = switch (try fromSql(arena, from.type)) {
                .type => |e| e,
                else => |u| return u,
            } };
            return .{ .type = .{ .@"struct" = out } };
        },
        .map => |m| {
            const map = try arena.create(DataType.Map);
            map.* = .{
                .key = switch (try fromSql(arena, m.key.*)) {
                    .type => |e| e,
                    else => |u| return u,
                },
                .value = switch (try fromSql(arena, m.value.*)) {
                    .type => |e| e,
                    else => |u| return u,
                },
            };
            return .{ .type = .{ .map = map } };
        },
    }
}

const type_names: std.StaticStringMap(DataType) = .initComptime(.{
    .{ "boolean", .boolean },                       .{ "bool", .boolean },
    .{ "tinyint", .int8 },                          .{ "int1", .int8 },
    .{ "smallint", .int16 },                        .{ "int2", .int16 },
    .{ "integer", .int32 },                         .{ "int", .int32 },
    .{ "int4", .int32 },                            .{ "bigint", .int64 },
    .{ "int8", .int64 },                            .{ "long", .int64 },
    .{ "utinyint", .uint8 },                        .{ "usmallint", .uint16 },
    .{ "uinteger", .uint32 },                       .{ "ubigint", .uint64 },
    .{ "real", .float32 },                          .{ "float4", .float32 },
    .{ "float", .float32 },                         .{ "double", .float64 },
    .{ "double precision", .float64 },              .{ "float8", .float64 },
    .{ "varchar", .string },                        .{ "text", .string },
    .{ "string", .string },                         .{ "char", .string },
    .{ "character", .string },                      .{ "bpchar", .string },
    .{ "blob", .binary },                           .{ "bytea", .binary },
    .{ "binary", .binary },                         .{ "varbinary", .binary },
    .{ "date", .date },                             .{ "time", .time },
    .{ "timestamp", .timestamp },                   .{ "datetime", .timestamp },
    .{ "timestamp with time zone", .timestamp_tz }, .{ "timestamptz", .timestamp_tz },
    .{ "interval", .interval },
});

fn named(name: []const u8) ?DataType {
    return type_names.get(name);
}

pub fn write(w: *std.Io.Writer, t: DataType) std.Io.Writer.Error!void {
    try w.writeAll(switch (t) {
        .boolean => "BOOLEAN",
        .int8 => "TINYINT",
        .int16 => "SMALLINT",
        .int32 => "INTEGER",
        .int64 => "BIGINT",
        .uint8 => "UTINYINT",
        .uint16 => "USMALLINT",
        .uint32 => "UINTEGER",
        .uint64 => "UBIGINT",
        .float32 => "FLOAT",
        .float64 => "DOUBLE",
        .string => "VARCHAR",
        .binary => "BLOB",
        .date => "DATE",
        .time => "TIME",
        .timestamp => "TIMESTAMP",
        .timestamp_tz => "TIMESTAMP WITH TIME ZONE",
        .interval => "INTERVAL",
        .decimal => |d| return w.print("DECIMAL({d},{d})", .{ d.precision, d.scale }),
        .list => |l| {
            try write(w, l.element);
            return w.writeAll("[]");
        },
        .@"struct" => |fields| {
            try w.writeAll("STRUCT(");
            for (fields, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                if (f.name.len > 0) try w.print("{s} ", .{f.name});
                try write(w, f.type);
            }
            return w.writeByte(')');
        },
        .map => |m| {
            try w.writeAll("MAP(");
            try write(w, m.key);
            try w.writeAll(", ");
            try write(w, m.value);
            return w.writeByte(')');
        },
    });
}

pub fn isInteger(t: DataType) bool {
    return t.integerRange() != null;
}

pub fn isNumber(t: DataType) bool {
    return isInteger(t) or t == .decimal or t == .float32 or t == .float64;
}

/// The decimal that holds every value of an integer type
pub fn asDecimal(t: DataType) ?DataType.Decimal {
    return switch (t) {
        .decimal => |d| d,
        .int8, .uint8 => .{ .precision = 3, .scale = 0 },
        .int16, .uint16 => .{ .precision = 5, .scale = 0 },
        .int32, .uint32 => .{ .precision = 10, .scale = 0 },
        .int64 => .{ .precision = 19, .scale = 0 },
        .uint64 => .{ .precision = 20, .scale = 0 },
        else => null,
    };
}

/// Of a literal only the digits it has
fn decimalOf(e: Expr) ?DataType.Decimal {
    if (e.is_literal and e.kind == .constant and e.kind.constant == .int and isInteger(e.type)) {
        var digits: u8 = 1;
        var rest = @abs(e.kind.constant.int) / 10;
        while (rest > 0) : (rest /= 10) digits += 1;
        return .{ .precision = digits, .scale = 0 };
    }
    return asDecimal(e.type);
}

fn limited(whole: u16, scale: u8) DataType {
    return .{ .decimal = .{ .precision = @intCast(@min(max_precision, whole + scale)), .scale = scale } };
}

/// Whether this is an integer that is written out and has a place in `t`
pub fn literalFits(e: Expr, t: DataType) bool {
    if (!e.is_literal or e.kind != .constant or e.kind.constant != .int) return false;
    const range = t.integerRange() orelse return false;
    return e.kind.constant.int >= range.min and e.kind.constant.int <= range.max;
}

/// The type that holds the values of both. Null if there is none.
pub fn common(arena: Allocator, a: Expr, b: Expr) Allocator.Error!?DataType {
    if (a.isNull() and a.is_literal) return b.type;
    if (b.isNull() and b.is_literal) return a.type;
    // Text without a type becomes what the other one is
    if (a.is_literal and a.type == .string and b.type != .string) return b.type;
    if (b.is_literal and b.type == .string and a.type != .string) return a.type;
    if (!b.is_literal and literalFits(a, b.type)) return b.type;
    if (!a.is_literal and literalFits(b, a.type)) return a.type;
    if (isNumber(a.type) and isNumber(b.type)) if (decimalOf(a)) |x| if (decimalOf(b)) |y| {
        if (a.type == .decimal or b.type == .decimal) return limited(@max(x.precision - x.scale, y.precision - y.scale), @max(x.scale, y.scale));
    };
    return commonType(arena, a.type, b.type);
}

pub const Unified = union(enum) {
    /// Has the type of all. It is a literal if all are.
    all: Expr,
    conflict: [2]Expr,
};

/// The type that all of these go into. Literals come last, as each has to fit
/// into what the others are.
pub fn unify(arena: Allocator, items: []const Expr) Allocator.Error!Unified {
    var all: ?Expr = null;
    for ([_]bool{ false, true }) |is_literal| for (items) |e| {
        if (e.is_literal != is_literal) continue;
        const before = all orelse {
            all = e;
            continue;
        };
        const t = try common(arena, before, e) orelse return .{ .conflict = .{ before, e } };
        const free = before.is_literal and e.is_literal;
        if (before.isNull() or !free) all = e;
        all.?.type = t;
        all.?.is_literal = free;
    };
    return .{ .all = all.? };
}

pub fn commonType(arena: Allocator, a: DataType, b: DataType) Allocator.Error!?DataType {
    if (a.eql(b)) return a;
    if (isNumber(a) and isNumber(b)) {
        // A float with anything else: only a double holds enough of both
        if (a == .float32 or a == .float64 or b == .float32 or b == .float64) return .float64;
        if (a == .decimal or b == .decimal) {
            const x = asDecimal(a).?;
            const y = asDecimal(b).?;
            return limited(@max(x.precision - x.scale, y.precision - y.scale), @max(x.scale, y.scale));
        }
        const x = a.integerRange().?;
        const y = b.integerRange().?;
        for ([_]DataType{ .int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64 }) |t| {
            const r = t.integerRange().?;
            if (r.min <= @min(x.min, y.min) and r.max >= @max(x.max, y.max)) return t;
        }
        return .{ .decimal = .{ .precision = 20, .scale = 0 } };
    }
    const pair: [2]?u8 = .{ dateRank(a), dateRank(b) };
    if (pair[0] != null and pair[1] != null) return if (pair[0].? > pair[1].?) a else b;
    if (a == .list and b == .list) {
        const list = try arena.create(DataType.List);
        list.* = .{ .element = try commonType(arena, a.list.element, b.list.element) orelse return null, .nullable = a.list.nullable or b.list.nullable };
        return .{ .list = list };
    }
    if (a == .@"struct" and b == .@"struct" and a.@"struct".len == b.@"struct".len) {
        const fields = try arena.alloc(DataType.Field, a.@"struct".len);
        for (fields, a.@"struct", b.@"struct") |*f, x, y| {
            if (!std.ascii.eqlIgnoreCase(x.name, y.name)) return null;
            f.* = .{ .name = x.name, .type = try commonType(arena, x.type, y.type) orelse return null, .nullable = x.nullable or y.nullable };
        }
        return .{ .@"struct" = fields };
    }
    if (a == .map and b == .map) {
        const map = try arena.create(DataType.Map);
        map.* = .{
            .key = try commonType(arena, a.map.key, b.map.key) orelse return null,
            .value = try commonType(arena, a.map.value, b.map.value) orelse return null,
        };
        return .{ .map = map };
    }
    return null;
}

fn dateRank(t: DataType) ?u8 {
    return switch (t) {
        .date => 0,
        .timestamp => 1,
        .timestamp_tz => 2,
        else => null,
    };
}

fn bits(r: DataType.Range) u32 {
    return 128 - @as(u32, @clz(r.max - r.min));
}

/// How far `to` is from what `e` is. Null if it takes an explicit cast.
pub fn cost(e: Expr, to: DataType) ?u32 {
    if (e.type.eql(to)) return 0;
    if (e.is_literal and e.isNull()) return 1;
    if (e.is_literal and e.type == .string) return switch (to) {
        .list, .@"struct", .map => null,
        else => 200,
    };
    if (isInteger(e.type)) {
        if (to.integerRange()) |r| {
            const from = e.type.integerRange().?;
            if (r.min > from.min or r.max < from.max) return null;
            return 1 + bits(r) - bits(from);
        }
        if (to == .decimal) return if (to.decimal.precision - to.decimal.scale >= asDecimal(e.type).?.precision) 70 else null;
        if (to == .float64) return 80;
        return null;
    }
    return switch (e.type) {
        .decimal => |d| switch (to) {
            .decimal => |t| if (t.scale >= d.scale and t.precision - t.scale >= d.precision - d.scale) 1 else null,
            .float64 => 4,
            else => null,
        },
        .float32 => if (to == .float64) 1 else null,
        .date => if (to == .timestamp) 2 else if (to == .timestamp_tz) 4 else null,
        .timestamp => if (to == .timestamp_tz) 3 else null,
        else => null,
    };
}

pub const Arithmetic = enum { @"+", @"-", @"*", @"/", @"//", @"%", @"^" };
pub const Operation = struct { left: DataType, right: DataType, result: DataType };

/// The types both sides are cast to and the one that comes out.
pub fn arithmetic(op: Arithmetic, l: Expr, r: Expr) ?Operation {
    var a = l.type;
    var b = r.type;
    if (l.is_literal and l.isNull()) a = if (r.is_literal and r.isNull()) .int32 else b;
    if (r.is_literal and r.isNull()) b = a;
    // Text next to a number is one: '1' + 2
    if (l.is_literal and l.type == .string and !l.isNull() and isNumber(b)) a = if (isInteger(b)) .int64 else .float64;
    if (r.is_literal and r.type == .string and !r.isNull() and isNumber(a)) b = if (isInteger(a)) .int64 else .float64;
    if (isNumber(a) and isNumber(b)) return numbers(op, l, r, a, b);
    const same = struct {
        fn of(x: DataType, y: DataType, z: DataType) Operation {
            return .{ .left = x, .right = y, .result = z };
        }
    }.of;
    switch (op) {
        .@"+", .@"-" => {
            const plus = op == .@"+";
            if (b == .interval) switch (a) {
                .date => return same(.timestamp, .interval, .timestamp),
                .timestamp, .timestamp_tz, .time, .interval => return same(a, .interval, a),
                else => return null,
            };
            if (plus and a == .interval) switch (b) {
                .date => return same(.interval, .timestamp, .timestamp),
                .timestamp, .timestamp_tz, .time => return same(.interval, b, b),
                else => return null,
            };
            if (a == .date and isInteger(b) and fits32(r, b)) return same(.date, .int32, .date);
            if (plus and b == .date and isInteger(a) and fits32(l, a)) return same(.int32, .date, .date);
            if (plus and a == .date and b == .time) return same(.date, .time, .timestamp);
            if (plus and a == .time and b == .date) return same(.time, .date, .timestamp);
            if (!plus and a == .date and b == .date) return same(.date, .date, .int64);
            if (!plus) if (dateRank(a)) |x| if (dateRank(b)) |y| {
                const t: DataType = if (@max(x, y) == 2) .timestamp_tz else .timestamp;
                return same(t, t, .interval);
            };
            return null;
        },
        .@"*" => {
            if (a == .interval and isNumber(b)) return same(.interval, .float64, .interval);
            if (b == .interval and isNumber(a)) return same(.float64, .interval, .interval);
            return null;
        },
        .@"/" => return if (a == .interval and isNumber(b)) same(.interval, .float64, .interval) else null,
        else => return null,
    }
}

fn fits32(e: Expr, t: DataType) bool {
    if (e.is_literal and e.kind == .constant and e.kind.constant == .int) return std.math.cast(i32, e.kind.constant.int) != null;
    const range = t.integerRange().?;
    return range.min >= std.math.minInt(i32) and range.max <= std.math.maxInt(i32);
}

fn numbers(op: Arithmetic, l: Expr, r: Expr, a: DataType, b: DataType) ?Operation {
    const floats: Operation = .{ .left = .float64, .right = .float64, .result = .float64 };
    if (op == .@"^") return floats;
    if (a == .float32 and b == .float32) return .{ .left = a, .right = a, .result = a };
    if (op == .@"/" or a == .float32 or a == .float64 or b == .float32 or b == .float64) return floats;
    if (a != .decimal and b != .decimal) {
        // No integer has room for a UBIGINT and a sign: a literal gives way
        if (a == .uint64 and literalFits(r, a) or b == .uint64 and literalFits(l, b)) return .{ .left = .uint64, .right = .uint64, .result = .uint64 };
        const x = a.integerRange().?;
        const y = b.integerRange().?;
        for ([_]DataType{ .int8, .uint8, .int16, .uint16, .int32, .uint32, .int64, .uint64 }) |t| {
            const range = t.integerRange().?;
            if (range.min > @min(x.min, y.min) or range.max < @max(x.max, y.max)) continue;
            // With neither of the two types there is room for more, as in DuckDB
            const out = if (t.eql(a) or t.eql(b)) t else .int64;
            return .{ .left = out, .right = out, .result = out };
        }
    }
    // Only a cast literal has another type than it had
    const x = (if (a.eql(l.type)) decimalOf(l) else asDecimal(a)).?;
    const y = (if (b.eql(r.type)) decimalOf(r) else asDecimal(b)).?;
    const whole = @max(x.precision - x.scale, y.precision - y.scale);
    const scale = @max(x.scale, y.scale);
    switch (op) {
        .@"+", .@"-" => {
            const t = limited(@as(u16, whole) + 1, scale);
            return .{ .left = t, .right = t, .result = t };
        },
        .@"*" => {
            const digits = @as(u16, x.scale) + y.scale;
            // More would lose digits without a word
            if (digits > max_precision) return null;
            return .{
                .left = .{ .decimal = x },
                .right = .{ .decimal = y },
                .result = limited(@as(u16, x.precision - x.scale) + (y.precision - y.scale), @intCast(digits)),
            };
        },
        .@"%" => {
            const t = limited(whole, scale);
            return .{ .left = t, .right = t, .result = t };
        },
        .@"//" => {
            // Whole numbers stay exact
            if (scale > 0) return floats;
            const t = limited(whole, 0);
            return .{ .left = t, .right = t, .result = t };
        },
        else => return floats,
    }
}
