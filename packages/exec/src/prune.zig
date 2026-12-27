//! Says from the smallest and largest value of columns whether any of their rows
//! can meet a condition, so that the others need not be read. When in doubt a row
//! can: the condition itself is still asked of each row that is read.

const std = @import("std");
const columnar = @import("columnar");
const plan = @import("plan");
const types = @import("types");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;
const Expr = plan.logical.Expr;
const Order = std.math.Order;
const Value = types.Value;

pub const Op = enum { eq, ne, lt, le, gt, ge };

/// A part of a condition that bounds can say something about
pub const Check = union(enum) {
    /// True as far as one knows
    unknown,
    never,
    all: []const Check,
    any: []const Check,
    is_null: usize,
    is_not_null: usize,
    compare: struct { operand: Operand, op: Op, value: Value },

    /// A column, by its position in the scan, perhaps converted
    pub const Operand = struct {
        column: usize,
        /// That of the column, then what it is cast to, one after the other
        types: []const DataType,
    };
};

/// What is known of the values of a column in some rows
pub const Facts = struct {
    rows: u64,
    nulls: ?u64 = null,
    /// Smallest and largest value that is not null. NaN is the largest there is,
    /// and must be the second one if there may be any.
    bounds: ?[2]Value = null,
};

/// The conditions of a scan. Null if they say nothing about bounds.
pub fn checkOf(arena: Allocator, columns: []const plan.logical.Column, conditions: []const Expr) Allocator.Error!?Check {
    const maker: Maker = .{ .arena = arena, .columns = columns };
    const check = try maker.group(conditions, true, false);
    return if (check == .unknown) null else check;
}

const Maker = struct {
    arena: Allocator,
    columns: []const plan.logical.Column,

    /// With `negated`: whether the expression can be false.
    fn of(m: Maker, e: Expr, negated: bool) Allocator.Error!Check {
        switch (e.kind) {
            .constant => |v| {
                if (v == .null) return .never;
                return if (v == .boolean and v.boolean == negated) .never else .unknown;
            },
            .column => return m.compare(e, .eq, .{ .boolean = !negated }, e.type),
            .@"and" => |items| return m.group(items, !negated, negated),
            .@"or" => |items| return m.group(items, negated, negated),
            .not => |x| return m.of(x.*, !negated),
            .is_null => |x| {
                if (x.kind != .column) return .unknown;
                const i = m.position(x.kind.column.id) orelse return .unknown;
                return if (negated) .{ .is_not_null = i } else .{ .is_null = i };
            },
            .in => |in| {
                if (negated) return .unknown;
                const checks = try m.arena.alloc(Check, in.items.len);
                for (checks, in.items) |*c, item| {
                    if (item.kind != .constant) return .unknown;
                    c.* = try m.compare(in.operand.*, .eq, item.kind.constant, item.type);
                    if (c.* == .unknown) return .unknown;
                }
                return .{ .any = checks };
            },
            .call => |c| {
                if (c.arguments.len != 2) return .unknown;
                const names: std.StaticStringMap(Op) = comptime .initComptime(.{
                    .{ "=", .eq }, .{ "<>", .ne }, .{ "<", .lt }, .{ "<=", .le }, .{ ">", .gt }, .{ ">=", .ge },
                });
                var op = names.get(c.function.name) orelse return .unknown;
                if (negated) op = switch (op) {
                    .eq => .ne,
                    .ne => .eq,
                    .lt => .ge,
                    .le => .gt,
                    .gt => .le,
                    .ge => .lt,
                };
                const a, const b = c.arguments[0..2].*;
                if (b.kind == .constant) return m.compare(a, op, b.kind.constant, b.type);
                if (a.kind != .constant) return .unknown;
                return m.compare(b, switch (op) {
                    .eq, .ne => op,
                    .lt => .gt,
                    .le => .ge,
                    .gt => .lt,
                    .ge => .le,
                }, a.kind.constant, a.type);
            },
            else => return .unknown,
        }
    }

    fn group(m: Maker, items: []const Expr, every: bool, negated: bool) Allocator.Error!Check {
        var checks: std.ArrayList(Check) = .empty;
        for (items) |item| {
            const c = try m.of(item, negated);
            if (c != .unknown) try checks.append(m.arena, c) else if (!every) return .unknown;
        }
        if (checks.items.len == 0 and every) return .unknown;
        return if (every) .{ .all = checks.items } else .{ .any = checks.items };
    }

    fn compare(m: Maker, operand: Expr, op: Op, value: Value, value_type: DataType) Allocator.Error!Check {
        if (value == .null) return .never;
        const is_same = operand.type.eql(value_type) or (operand.type.integerRange() != null and value_type.integerRange() != null);
        if (!is_same or !hasBounds(operand.type)) return .unknown;
        // From the outside in
        var chain: std.ArrayList(DataType) = .empty;
        var e = operand;
        while (e.kind == .cast) : (e = e.kind.cast.operand.*) {
            if (!keepsOrder(e.kind.cast.operand.type, e.type)) return .unknown;
            try chain.append(m.arena, e.type);
        }
        if (e.kind != .column) return .unknown;
        try chain.append(m.arena, e.type);
        std.mem.reverse(DataType, chain.items);
        const i = m.position(e.kind.column.id) orelse return .unknown;
        return .{ .compare = .{ .operand = .{ .column = i, .types = chain.items }, .op = op, .value = value } };
    }

    fn position(m: Maker, id: plan.logical.Id) ?usize {
        for (m.columns, 0..) |c, i| if (c.id == id) return i;
        return null;
    }
};

fn hasBounds(t: DataType) bool {
    return isNumber(t) or switch (t) {
        .boolean, .string, .binary, .date, .time, .timestamp, .timestamp_tz => true,
        else => false,
    };
}

fn isNumber(t: DataType) bool {
    return t.integerRange() != null or t == .decimal or t == .float32 or t == .float64;
}

/// Whether a value that is not less than another never becomes less than it
fn keepsOrder(from: DataType, to: DataType) bool {
    return from.eql(to) or (isNumber(from) and isNumber(to)) or (from == .date and to == .timestamp);
}

/// Whether the check can be true for a row. `source.facts(column)` gives the
/// `Facts` of a column of the scan. If it has `mayHave(column, value)`, that says
/// whether the column may have a value of its own type.
pub fn mayBeTrue(check: Check, source: anytype) bool {
    switch (check) {
        .unknown => return true,
        .never => return false,
        .all => |items| {
            for (items) |c| if (!mayBeTrue(c, source)) return false;
            return true;
        },
        .any => |items| {
            for (items) |c| if (mayBeTrue(c, source)) return true;
            return false;
        },
        .is_null => |column| {
            const nulls = source.facts(column).nulls orelse return true;
            return nulls > 0;
        },
        .is_not_null => |column| {
            const facts: Facts = source.facts(column);
            return facts.nulls == null or facts.nulls.? < facts.rows;
        },
        .compare => |c| {
            const facts: Facts = source.facts(c.operand.column);
            if (facts.nulls) |n| if (n >= facts.rows) return false;
            var bounds = facts.bounds orelse return true;
            for (c.operand.types[0 .. c.operand.types.len - 1], c.operand.types[1..]) |from, to| for (&bounds) |*b| {
                // Numbers and times need no memory
                var none: std.heap.FixedBufferAllocator = .init(&.{});
                b.* = types.cast(none.allocator(), b.*, from, to, .utc) catch return true;
            };
            const low = order(bounds[0], c.value) orelse return true;
            const high = order(bounds[1], c.value) orelse return true;
            if (comptime hasFilters(@TypeOf(source))) if (c.op == .eq) {
                const is_own = for (c.operand.types[1..]) |t| {
                    if (t.integerRange() == null or c.operand.types[0].integerRange() == null) break false;
                } else true;
                if (low == .gt or high == .lt or (is_own and !source.mayHave(c.operand.column, c.value))) return false;
            };
            return switch (c.op) {
                .eq => low != .gt and high != .lt,
                .ne => low != .eq or high != .eq,
                .lt => low == .lt,
                .le => low != .gt,
                .gt => high == .gt,
                .ge => high != .lt,
            };
        },
    }
}

/// The columns that a condition is about
pub fn columnsOf(arena: Allocator, check: Check, out: *std.ArrayList(usize)) Allocator.Error!void {
    const column = switch (check) {
        .unknown, .never => return,
        .all, .any => |items| {
            for (items) |c| try columnsOf(arena, c, out);
            return;
        },
        .is_null, .is_not_null => |column| column,
        .compare => |c| c.operand.column,
    };
    if (std.mem.indexOfScalar(usize, out.items, column) == null) try out.append(arena, column);
}

/// Whether a row can meet a condition. `arrays` are numbered as its columns, and
/// only those need to be there.
pub fn mayMeet(check: Check, arrays: []const columnar.Array, row: usize) bool {
    const Row = struct {
        arrays: []const columnar.Array,
        row: usize,
        pub fn facts(r: @This(), column: usize) Facts {
            const a = r.arrays[column];
            if (a.isNull(r.row)) return .{ .rows = 1, .nulls = 1 };
            // What needs memory has no order either
            var none: std.heap.FixedBufferAllocator = .init(&.{});
            const value = a.get(none.allocator(), r.row) catch return .{ .rows = 1, .nulls = 0 };
            return .{ .rows = 1, .nulls = 0, .bounds = .{ value, value } };
        }
    };
    return mayBeTrue(check, Row{ .arrays = arrays, .row = row });
}

/// The same condition on a file in which some columns have one value.
/// `places.of(column)` gives that, or the number of the column in the file.
pub fn settle(arena: Allocator, check: Check, places: anytype) Allocator.Error!Check {
    switch (check) {
        .unknown, .never => return check,
        inline .all, .any => |items, tag| {
            var out: std.ArrayList(Check) = .empty;
            for (items) |item| {
                const c = try settle(arena, item, places);
                // Decides alone, and says nothing
                const ends: Check = if (tag == .all) .never else .unknown;
                const empty: Check = if (tag == .all) .unknown else .never;
                if (std.meta.activeTag(c) == std.meta.activeTag(ends)) return ends;
                if (std.meta.activeTag(c) != std.meta.activeTag(empty)) try out.append(arena, c);
            }
            if (out.items.len == 0) return if (tag == .all) .unknown else .never;
            return @unionInit(Check, @tagName(tag), out.items);
        },
        inline .is_null, .is_not_null => |column, tag| switch (places.of(column)) {
            .column => |at| return @unionInit(Check, @tagName(tag), at),
            .value => |v| return known(check, v),
        },
        .compare => |c| switch (places.of(c.operand.column)) {
            .column => |at| return .{ .compare = .{ .operand = .{ .column = at, .types = c.operand.types }, .op = c.op, .value = c.value } },
            .value => |v| return known(check, v),
        },
    }
}

/// Where a column of a scan is, for `settle`
pub const Place = union(enum) { column: usize, value: Value };

fn known(check: Check, v: Value) Check {
    const One = struct {
        value: Value,
        pub fn facts(o: @This(), _: usize) Facts {
            return if (o.value == .null) .{ .rows = 1, .nulls = 1 } else .{ .rows = 1, .nulls = 0, .bounds = .{ o.value, o.value } };
        }
    };
    return if (mayBeTrue(check, One{ .value = v })) .unknown else .never;
}

test settle {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const Places = struct {
        // Column 0 is 5, column 1 is null, and column 2 the first of the file
        pub fn of(_: @This(), column: usize) Place {
            return switch (column) {
                0 => .{ .value = .{ .int = 5 } },
                1 => .{ .value = .null },
                else => .{ .column = column - 2 },
            };
        }
    };
    const is = struct {
        fn is(column: usize, op: Op, n: i128) Check {
            return .{ .compare = .{ .operand = .{ .column = column, .types = &.{.int64} }, .op = op, .value = .{ .int = n } } };
        }
    }.is;
    const cases = [_]struct { Check, Check }{
        .{ is(0, .eq, 5), .unknown },
        .{ is(0, .gt, 5), .never },
        .{ is(1, .eq, 5), .never },
        .{ .{ .is_null = 1 }, .unknown },
        .{ .{ .is_null = 0 }, .never },
        .{ .{ .is_not_null = 1 }, .never },
        .{ .{ .is_not_null = 2 }, .{ .is_not_null = 0 } },
        .{ .{ .all = &.{ is(0, .eq, 5), is(2, .lt, 9) } }, .{ .all = &.{is(0, .lt, 9)} } },
        .{ .{ .all = &.{ is(2, .lt, 9), is(0, .ne, 5) } }, .never },
        .{ .{ .any = &.{ is(2, .lt, 9), is(0, .eq, 5) } }, .unknown },
        .{ .{ .any = &.{ is(0, .eq, 4), is(3, .ge, 1) } }, .{ .any = &.{is(1, .ge, 1)} } },
        .{ .{ .any = &.{ is(0, .eq, 4), is(1, .eq, 4) } }, .never },
    };
    for (cases) |case| try testing.expectEqualDeep(case[1], try settle(arena.allocator(), case[0], Places{}));
}

fn hasFilters(comptime Source: type) bool {
    return @hasDecl(switch (@typeInfo(Source)) {
        .pointer => |p| p.child,
        else => Source,
    }, "mayHave");
}

/// As the comparisons of SQL: NaN is the largest number and equal to itself
fn order(a: Value, b: Value) ?Order {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return null;
    return switch (a) {
        .float => |x| {
            const y = b.float;
            if (std.math.isNan(x) or std.math.isNan(y)) return std.math.order(@intFromBool(std.math.isNan(x)), @intFromBool(std.math.isNan(y)));
            return std.math.order(x, y);
        },
        .boolean => |x| std.math.order(@intFromBool(x), @intFromBool(b.boolean)),
        .bytes => |x| std.mem.order(u8, x, b.bytes),
        inline .int, .date, .micros => |x, tag| std.math.order(x, @field(b, @tagName(tag))),
        else => null,
    };
}

const testing = std.testing;

test mayBeTrue {
    const One = struct {
        f: Facts,
        fn facts(o: @This(), _: usize) Facts {
            return o.f;
        }
    };
    const nan = std.math.nan(f64);
    const ops = [_]Op{ .eq, .ne, .lt, .le, .gt, .ge };
    // All ranges of a few values against all values: a value within that meets
    // the condition must not be skipped, and one is there for each that is kept,
    // as the numbers are neighbours
    const numbers = [_]f64{ -1, 0, 1, 2, nan };
    for (numbers, 0..) |low, i| for (numbers[i..], i..) |high, j| for (numbers) |v| for (ops) |op| {
        const source: One = .{ .f = .{ .rows = 9, .nulls = 1, .bounds = .{ .{ .float = low }, .{ .float = high } } } };
        const check: Check = .{ .compare = .{ .operand = .{ .column = 0, .types = &.{.float64} }, .op = op, .value = .{ .float = v } } };
        var any = false;
        for (numbers[i .. j + 1]) |x| {
            const o = order(.{ .float = x }, .{ .float = v }).?;
            any = any or switch (op) {
                .eq => o == .eq,
                .ne => o != .eq,
                .lt => o == .lt,
                .le => o != .gt,
                .gt => o == .gt,
                .ge => o != .lt,
            };
        }
        try testing.expectEqual(any, mayBeTrue(check, source));
    };

    const of_nulls: One = .{ .f = .{ .rows = 3, .nulls = 3 } };
    const without: One = .{ .f = .{ .rows = 3, .nulls = 0 } };
    const nothing: One = .{ .f = .{ .rows = 3 } };
    const compared: Check = .{ .compare = .{ .operand = .{ .column = 0, .types = &.{.int32} }, .op = .ne, .value = .{ .int = 1 } } };
    try testing.expect(!mayBeTrue(compared, of_nulls));
    try testing.expect(!mayBeTrue(.{ .is_not_null = 0 }, of_nulls));
    try testing.expect(mayBeTrue(.{ .is_null = 0 }, of_nulls));
    try testing.expect(!mayBeTrue(.{ .is_null = 0 }, without));
    for ([_]Check{ compared, .{ .is_null = 0 }, .{ .is_not_null = 0 } }) |c| try testing.expect(mayBeTrue(c, nothing));

    // 1.004 rounds to 1.00, so that = 1.00 holds
    const cast: Check = .{ .compare = .{ .operand = .{ .column = 0, .types = &.{ .float64, .{ .decimal = .{ .precision = 5, .scale = 2 } } } }, .op = .eq, .value = .{ .int = 100 } } };
    try testing.expect(mayBeTrue(cast, One{ .f = .{ .rows = 1, .bounds = .{ .{ .float = 1.004 }, .{ .float = 1.004 } } } }));
    try testing.expect(!mayBeTrue(cast, One{ .f = .{ .rows = 1, .bounds = .{ .{ .float = 1.006 }, .{ .float = 2 } } } }));
    // One that cannot be converted says nothing
    try testing.expect(mayBeTrue(cast, One{ .f = .{ .rows = 1, .bounds = .{ .{ .float = 2 }, .{ .float = nan } } } }));
}

test mayMeet {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var arrays: [2]columnar.Array = undefined;
    var numbers: columnar.ValueBuilder = try .init(arena, .float64);
    var names: columnar.ValueBuilder = try .init(arena, .string);
    for ([_]Value{ .{ .float = 1 }, .null, .{ .float = std.math.nan(f64) }, .{ .float = 3 } }) |v| try numbers.append(v);
    for ([_]Value{ .{ .bytes = "a" }, .{ .bytes = "b" }, .null, .{ .bytes = "a name that is not short" } }) |v| try names.append(v);
    arrays[0] = try numbers.finish();
    arrays[1] = try names.finish();

    const above: Check = .{ .compare = .{ .operand = .{ .column = 0, .types = &.{.float64} }, .op = .gt, .value = .{ .float = 2 } } };
    const named: Check = .{ .compare = .{ .operand = .{ .column = 1, .types = &.{.string} }, .op = .le, .value = .{ .bytes = "a" } } };
    const cases = [_]struct { Check, [4]bool }{
        // NaN is above all numbers
        .{ above, .{ false, false, true, true } },
        .{ named, .{ true, false, false, false } },
        .{ .{ .is_null = 0 }, .{ false, true, false, false } },
        .{ .{ .is_not_null = 1 }, .{ true, true, false, true } },
        .{ .{ .any = &.{ above, named } }, .{ true, false, true, true } },
        .{ .{ .all = &.{ above, .{ .is_null = 1 } } }, .{ false, false, true, false } },
        .{ .unknown, .{ true, true, true, true } },
        .{ .never, .{ false, false, false, false } },
    };
    for (cases) |case| for (case[1], 0..) |expected, row| try testing.expectEqual(expected, mayMeet(case[0], &arrays, row));

    var columns: std.ArrayList(usize) = .empty;
    try columnsOf(arena, .{ .any = &.{ named, .{ .all = &.{ above, .{ .is_null = 1 } } } } }, &columns);
    try testing.expectEqualSlices(usize, &.{ 1, 0 }, columns.items);
}
