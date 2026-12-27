//! Computes expressions for all rows of a batch at once.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const sql = @import("sql");
const plan = @import("plan");
const casts = @import("casts.zig");
const functions = @import("functions.zig");
const lists = @import("lists.zig");
const kernels = @import("kernels.zig");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const DataType = types.DataType;
const Expr = plan.logical.Expr;
const Id = plan.logical.Id;
const Pick = columnar.Pick;
const Order = std.math.Order;

/// Failed: `Evaluator.fault` says why.
pub const Error = error{Failed} || Allocator.Error;

/// A column, or one value for all rows
pub const Datum = struct {
    array: Array,
    constant: bool = false,

    pub fn row(d: Datum, i: usize) usize {
        return if (d.constant) 0 else i;
    }
    pub fn isNull(d: Datum, i: usize) bool {
        return d.array.isNull(d.row(i));
    }
    pub fn isNothing(d: Datum) bool {
        return d.constant and d.array.isNull(0);
    }
};

/// The rows expressions are computed for: all of the columns, or some
pub const Input = struct {
    ids: []const Id,
    columns: []const Array,
    length: usize,
    rows: ?[]const u32 = null,
    /// The columns at `rows`, once they were needed
    taken: []?Array = &.{},

    pub fn column(in: *Input, ev: *Evaluator, id: Id) Error!Array {
        const at = std.mem.indexOfScalar(Id, in.ids, id).?;
        const rows = in.rows orelse return in.columns[at];
        if (in.taken[at] == null) {
            in.taken[at] = try ev.take(in.columns[at], rows);
        }
        return in.taken[at].?;
    }

    /// Only the rows at `positions` of these
    pub fn some(in: *const Input, ev: *Evaluator, positions: []const u32) Error!Input {
        const taken = try ev.arena.alloc(?Array, in.ids.len);
        @memset(taken, null);
        var rows = positions;
        if (in.rows) |before| {
            const both = try columnar.allocUnfilled(ev.arena, u32, null, positions.len);
            for (both, positions) |*b, p| b.* = before[p];
            rows = both;
        }
        return .{ .ids = in.ids, .columns = in.columns, .length = positions.len, .rows = rows, .taken = taken };
    }
};

pub const Evaluator = struct {
    /// Of the query, for aggregates over lists. None while a query is planned.
    ctx: ?*operators.Context = null,
    /// Holds the results and all in between
    arena: Allocator,
    zone: types.Zone = .utc,
    /// When the query started, in microseconds since 1970
    now: i64 = 0,
    fault: ?sql.Error = null,
    /// Of the arguments and the result of the function that runs
    types: struct { first: DataType, last: DataType, result: DataType } = undefined,
    /// Room for functions to write their text in
    text: std.ArrayList(u8) = .empty,
    more_text: std.ArrayList(u8) = .empty,
    /// The last regular expression. Most columns have only one.
    regex: functions.Pattern = .{},

    /// One value for each row
    pub fn evaluate(ev: *Evaluator, e: Expr, input: *Input) Error!Array {
        // Nothing is computed for nobody, so nothing can fail
        if (input.length == 0) return ev.gather(e.type, &.{}, &.{});
        return ev.expand(try ev.eval(e, input), input.length);
    }

    /// The positions of the rows for which the condition is true
    pub fn select(ev: *Evaluator, condition: Expr, input: *Input) Error![]u32 {
        if (input.length == 0) return &.{};
        const d = try ev.eval(condition, input);
        const out = try columnar.allocUnfilled(ev.arena, u32, null, input.length);
        var n: usize = 0;
        if (whole(d)) |b| {
            for (0..(input.length + 7) / 8) |at| {
                var bits_ = b.values[at] & b.known(at);
                if ((at + 1) * 8 > input.length) bits_ &= (@as(u8, 1) << @intCast(input.length % 8)) - 1;
                while (bits_ != 0) : (bits_ &= bits_ - 1) {
                    out[n] = @intCast(at * 8 + @ctz(bits_));
                    n += 1;
                }
            }
        } else for (0..input.length) |i| if (isTrue(d, i)) {
            out[n] = @intCast(i);
            n += 1;
        };
        return out[0..n];
    }

    pub fn fail(ev: *Evaluator, span: sql.Span, comptime format: []const u8, args: anytype) Error {
        ev.fault = .{ .span = span, .message = try std.fmt.allocPrint(ev.arena, format, args) };
        return error.Failed;
    }

    pub fn typeName(ev: *Evaluator, t: DataType) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(ev.arena);
        plan.writeType(&out.writer, t) catch return error.OutOfMemory;
        return out.written();
    }

    pub fn take(ev: *Evaluator, from: Array, rows: []const u32) Error!Array {
        return columnar.take(ev.arena, from, rows) catch |err| ev.gatherFailed(err);
    }

    fn gatherFailed(ev: *Evaluator, err: (Allocator.Error || error{ValueTooLong})) Error {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ValueTooLong => ev.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
        };
    }

    pub fn gather(ev: *Evaluator, t: DataType, parts: []const Array, picks: []const Pick) Error!Array {
        return columnar.gather(ev.arena, t, parts, picks) catch |err| ev.gatherFailed(err);
    }

    pub fn expand(ev: *Evaluator, d: Datum, length: usize) Error!Array {
        if (!d.constant) return d.array;
        const picks = try ev.arena.alloc(Pick, length);
        @memset(picks, .{ .row = 0 });
        return ev.gather(d.array.type, &.{d.array}, picks);
    }

    pub fn nothing(ev: *Evaluator, t: DataType) Error!Datum {
        return .{ .array = try ev.gather(t, &.{}, &.{.none}), .constant = true };
    }

    pub fn constant(ev: *Evaluator, t: DataType, value: types.Value) Error!Datum {
        var b: columnar.ValueBuilder = try .init(ev.arena, t);
        b.append(value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable,
        };
        return .{ .array = try b.finish(), .constant = true };
    }

    pub fn eval(ev: *Evaluator, e: Expr, input: *Input) Error!Datum {
        switch (e.kind) {
            .constant => |v| return ev.constant(e.type, v),
            .column => |c| return .{ .array = try input.column(ev, c.id) },
            .cast => |c| return casts.cast(ev, e, try ev.eval(c.operand.*, input), c.is_try),
            .call => |c| {
                if (std.mem.eql(u8, c.function.name, "coalesce")) return ev.coalesce(e, c.arguments, input);
                if (std.mem.eql(u8, c.function.name, "try")) return ev.attempt(e, c.arguments[0], input);
                const arguments = try ev.arena.alloc(Datum, c.arguments.len);
                for (arguments, c.arguments) |*d, a| d.* = try ev.eval(a, input);
                return functions.call(ev, e, arguments, input.length);
            },
            .@"and" => |items| return ev.logic(items, false, input),
            .@"or" => |items| return ev.logic(items, true, input),
            .not => |x| {
                const d = try ev.eval(x.*, input);
                var out = try ev.bits(d.array.length, d.constant);
                if (whole(d)) |b| {
                    for (out.values[0 .. (d.array.length + 7) / 8], b.values) |*o, v| o.* = ~v;
                    var result = out.finish();
                    result.array.validity = b.validity;
                    result.array.null_count = d.array.null_count;
                    return result;
                }
                for (0..d.array.length) |i| out.put(i, if (d.array.isNull(i)) null else !d.array.value(.boolean, i));
                return out.finish();
            },
            .is_null => |x| {
                const d = try ev.eval(x.*, input);
                var out = try ev.bits(d.array.length, d.constant);
                for (0..d.array.length) |i| out.put(i, d.array.isNull(i));
                return out.finish();
            },
            .distinct => |x| {
                const a = try ev.eval(x.left.*, input);
                const b = try ev.eval(x.right.*, input);
                var out = try ev.bitsFor(&.{ a, b }, input.length);
                for (0..out.length) |i| {
                    const same = if (a.isNull(i) or b.isNull(i)) a.isNull(i) == b.isNull(i) else order(a.array, a.row(i), b.array, b.row(i)) == .eq;
                    out.put(i, same == x.negated);
                }
                return out.finish();
            },
            .in => |x| {
                const operand = try ev.eval(x.operand.*, input);
                if (try functions.isOneOf(ev, operand, x.items, input.length)) |d| return d;
                var out: ?Datum = null;
                for (x.items) |item| {
                    const equal = try functions.compare(ev, .eq, operand, try ev.eval(item, input), input.length);
                    out = if (out) |before| try ev.combine(before, equal, true, input.length) else equal;
                }
                return out.?;
            },
            .case => |c| return ev.case(e, c.branches, c.otherwise.*, input),
            .@"struct" => |items| {
                const columns = try ev.arena.alloc(Array, items.len);
                for (columns, items) |*column, item| column.* = try ev.expand(try ev.eval(item, input), input.length);
                return .{ .array = .{ .type = e.type, .length = input.length, .data = (try columnar.allocBuffer(ev.arena, 0)).ptr, .children = columns } };
            },
            .list => |items| {
                const parts = try ev.arena.alloc(Datum, items.len);
                for (parts, items) |*p, item| p.* = try ev.eval(item, input);
                const picks = try ev.arena.alloc(Pick, items.len * input.length);
                for (picks, 0..) |*p, i| p.* = .{ .part = @intCast(i % items.len), .row = @intCast(parts[i % items.len].row(i / items.len)) };
                return ev.list(e.type, try ev.gather(e.type.list.element, try ev.arrays(parts), picks), items.len, input.length);
            },
            .map => |pairs| {
                const keys = try ev.arena.alloc(Expr, pairs.len);
                const values = try ev.arena.alloc(Expr, pairs.len);
                for (pairs, keys, values) |p, *k, *v| {
                    k.* = p.key;
                    v.* = p.value;
                }
                return ev.map(e, keys, values, input);
            },
            .field => |f| {
                const d = try ev.eval(f.operand.*, input);
                var out = d.array.field(f.index);
                if (d.array.null_count > 0) {
                    // A field of nothing is nothing
                    const picks = try ev.arena.alloc(Pick, out.length);
                    for (picks, 0..) |*p, i| p.* = if (d.array.isNull(i)) .none else .{ .row = @intCast(i) };
                    out = try ev.gather(out.type, &.{out}, picks);
                }
                return .{ .array = out, .constant = d.constant };
            },
            .each => |x| return lists.each(ev, e, x, input),
            .subquery => return ev.fail(e.span, "this subquery is not supported yet", .{}),
        }
    }

    pub fn arrays(ev: *Evaluator, parts: []const Datum) Allocator.Error![]Array {
        const out = try ev.arena.alloc(Array, parts.len);
        for (out, parts) |*o, p| o.* = p.array;
        return out;
    }

    /// Lists of `width` elements each
    fn list(ev: *Evaluator, t: DataType, child: Array, width: usize, length: usize) Error!Datum {
        const data = try columnar.allocBuffer(ev.arena, (length + 1) * 4);
        const offsets: [*]i32 = @ptrCast(data.ptr);
        for (0..length + 1) |i| offsets[i] = @intCast(i * width);
        return .{ .array = .{ .type = t, .length = length, .data = data.ptr, .children = try ev.arena.dupe(Array, &.{child}) } };
    }

    fn map(ev: *Evaluator, e: Expr, key_exprs: []const Expr, value_exprs: []const Expr, input: *Input) Error!Datum {
        const width = key_exprs.len;
        const entries = try columnar.builder.entriesType(ev.arena, e.type);
        var columns: [2]Array = undefined;
        for (&columns, [_][]const Expr{ key_exprs, value_exprs }, entries.@"struct") |*column, exprs, f| {
            const parts = try ev.arena.alloc(Datum, width);
            for (parts, exprs) |*p, x| p.* = try ev.eval(x, input);
            const picks = try ev.arena.alloc(Pick, width * input.length);
            for (picks, 0..) |*p, i| p.* = .{ .part = @intCast(i % width), .row = @intCast(parts[i % width].row(i / width)) };
            column.* = try ev.gather(f.type, try ev.arrays(parts), picks);
        }
        const keys = columns[0];
        if (keys.null_count > 0) return ev.fail(e.span, "a key of a map cannot be NULL", .{});
        for (0..input.length) |row| for (0..width) |i| for (0..i) |j| {
            if (order(keys, row * width + i, keys, row * width + j) == .eq) return ev.fail(e.span, "a map has the same key twice", .{});
        };
        return ev.list(e.type, .{
            .type = entries,
            .length = keys.length,
            .data = (try columnar.allocBuffer(ev.arena, 0)).ptr,
            .children = try ev.arena.dupe(Array, &columns),
        }, width, input.length);
    }

    /// TRY: where `x` fails there is null.
    fn attempt(ev: *Evaluator, e: Expr, x: Expr, input: *Input) Error!Datum {
        if (ev.eval(x, input)) |d| return d else |err| if (err != error.Failed) return err;
        // While a query is planned not all can be computed
        if (ev.ctx == null) return error.Failed;
        ev.fault = null;
        var ids: std.ArrayList(plan.logical.Id) = .empty;
        try plan.logical.columnsOf(ev.arena, x, &ids);
        if (ids.items.len == 0) return ev.nothing(e.type);
        const picks = try ev.arena.alloc(Pick, input.length);
        @memset(picks, .none);
        var parts: std.ArrayList(Array) = .empty;
        const positions = try ev.arena.alloc(u32, input.length);
        for (positions, 0..) |*p, i| p.* = @intCast(i);
        try ev.attemptHalves(x, input, positions, picks, &parts);
        if (parts.items.len == 0) return ev.nothing(e.type);
        return .{ .array = try ev.gather(e.type, parts.items, picks) };
    }

    /// Some of these rows fail. The halves are tried until it is known which.
    fn attemptHalves(ev: *Evaluator, x: Expr, input: *Input, rows: []const u32, picks: []Pick, parts: *std.ArrayList(Array)) Error!void {
        if (rows.len <= 1) return;
        for ([_][]const u32{ rows[0 .. rows.len / 2], rows[rows.len / 2 ..] }) |half| {
            var some = try input.some(ev, half);
            if (ev.eval(x, &some)) |d| {
                for (half, 0..) |row, i| if (!d.isNull(i)) {
                    picks[row] = .{ .part = @intCast(parts.items.len), .row = @intCast(d.row(i)) };
                };
                try parts.append(ev.arena, d.array);
            } else |err| {
                if (err != error.Failed) return err;
                ev.fault = null;
                try ev.attemptHalves(x, input, half, picks, parts);
            }
        }
    }

    // Conditions

    /// AND, and OR if `winner` is true: the value that settles the result.
    fn logic(ev: *Evaluator, items: []const Expr, winner: bool, input: *Input) Error!Datum {
        var out = try ev.eval(items[0], input);
        for (items[1..]) |item| {
            if (out.constant) {
                if (!out.array.isNull(0) and out.array.value(.boolean, 0) == winner) return out;
            } else if (mayFail(item)) {
                // `x <> 0 AND 1 // x > 2`: only for rows that are still open
                var open: std.ArrayList(u32) = .empty;
                for (0..input.length) |i| {
                    if (out.array.isNull(i) or out.array.value(.boolean, i) != winner) try open.append(ev.arena, @intCast(i));
                }
                if (open.items.len == 0) return out;
                if (open.items.len < input.length) {
                    var some = try input.some(ev, open.items);
                    const part = try ev.eval(item, &some);
                    const picks = try ev.arena.alloc(Pick, input.length);
                    // For the others whatever does not change them
                    @memset(picks, .none);
                    for (open.items, 0..) |row, k| picks[row] = .{ .row = @intCast(part.row(k)) };
                    out = try ev.combine(out, .{ .array = try ev.gather(.boolean, &.{part.array}, picks) }, winner, input.length);
                    continue;
                }
            }
            out = try ev.combine(out, try ev.eval(item, input), winner, input.length);
        }
        return out;
    }

    fn combine(ev: *Evaluator, a: Datum, b: Datum, winner: bool, length: usize) Error!Datum {
        var out = try ev.bitsFor(&.{ a, b }, length);
        if (whole(a)) |x| if (whole(b)) |y| {
            const count = (length + 7) / 8;
            if (a.array.null_count == 0 and b.array.null_count == 0) {
                if (winner) {
                    for (out.values[0..count], x.values, y.values) |*o, v, w| o.* = v | w;
                } else for (out.values[0..count], x.values, y.values) |*o, v, w| o.* = v & w;
                return out.finish();
            }
            for (0..count) |at| {
                // Where each is surely the winner, and where the other one
                const flip: u8 = if (winner) 0 else 0xff;
                const wins = ((x.values[at] ^ flip) & x.known(at)) | ((y.values[at] ^ flip) & y.known(at));
                const loses = x.known(at) & y.known(at) & ~wins;
                out.values[at] = if (winner) wins else loses;
                out.validity[at] = wins | loses;
            }
            out.null_count = columnar.array.countUnset(out.validity, 0, length);
            return out.finish();
        };
        for (0..out.length) |i| {
            const x: ?bool = if (a.isNull(i)) null else a.array.value(.boolean, a.row(i));
            const y: ?bool = if (b.isNull(i)) null else b.array.value(.boolean, b.row(i));
            out.put(i, if (x == winner or y == winner) winner else if (x == null or y == null) null else !winner);
        }
        return out.finish();
    }

    fn case(ev: *Evaluator, e: Expr, branches: []const Expr.Branch, otherwise: Expr, input: *Input) Error!Datum {
        const picks = try ev.arena.alloc(Pick, input.length);
        var parts: std.ArrayList(Array) = .empty;
        var open = try ev.arena.alloc(u32, input.length);
        for (open, 0..) |*o, i| o.* = @intCast(i);
        for (branches) |branch| {
            if (open.len == 0) break;
            var some = if (open.len == input.length) input.* else try input.some(ev, open);
            const condition = try ev.eval(branch.when, &some);
            var chosen: std.ArrayList(u32) = .empty;
            var rest: std.ArrayList(u32) = .empty;
            for (open, 0..) |row, i| try (if (isTrue(condition, i)) &chosen else &rest).append(ev.arena, row);
            try ev.branch_(branch.then, chosen.items, input, &parts, picks);
            open = rest.items;
        }
        try ev.branch_(otherwise, open, input, &parts, picks);
        return .{ .array = try ev.gather(e.type, parts.items, picks) };
    }

    fn branch_(ev: *Evaluator, e: Expr, rows: []const u32, input: *Input, parts: *std.ArrayList(Array), picks: []Pick) Error!void {
        if (rows.len == 0) return;
        var some = if (rows.len == input.length) input.* else try input.some(ev, rows);
        const value = try ev.eval(e, &some);
        for (rows, 0..) |row, i| picks[row] = .{ .part = @intCast(parts.items.len), .row = @intCast(value.row(i)) };
        try parts.append(ev.arena, value.array);
    }

    fn coalesce(ev: *Evaluator, e: Expr, items: []const Expr, input: *Input) Error!Datum {
        const picks = try ev.arena.alloc(Pick, input.length);
        @memset(picks, .none);
        var parts: std.ArrayList(Array) = .empty;
        var open = try ev.arena.alloc(u32, input.length);
        for (open, 0..) |*o, i| o.* = @intCast(i);
        for (items) |item| {
            if (open.len == 0) break;
            var some = if (open.len == input.length) input.* else try input.some(ev, open);
            const value = try ev.eval(item, &some);
            var rest: std.ArrayList(u32) = .empty;
            for (open, 0..) |row, i| {
                if (value.isNull(i)) try rest.append(ev.arena, row) else picks[row] = .{ .part = @intCast(parts.items.len), .row = @intCast(value.row(i)) };
            }
            try parts.append(ev.arena, value.array);
            open = rest.items;
        }
        return .{ .array = try ev.gather(e.type, parts.items, picks) };
    }

    // Results of true and false

    pub fn bits(ev: *Evaluator, length: usize, is_constant: bool) Allocator.Error!Bits {
        const size = (length + 7) / 8;
        return .{
            .values = (try columnar.allocBuffer(ev.arena, size)).ptr,
            .validity = (try columnar.allocBuffer(ev.arena, size)).ptr,
            .length = length,
            .constant = is_constant,
        };
    }

    /// One value if all of `from` are
    pub fn bitsFor(ev: *Evaluator, from: []const Datum, length: usize) Allocator.Error!Bits {
        const one = allConstant(from);
        return ev.bits(if (one) 1 else length, one);
    }
};

pub fn allConstant(data: []const Datum) bool {
    return for (data) |d| {
        if (!d.constant) break false;
    } else true;
}

pub const Bits = struct {
    values: [*]align(64) u8,
    validity: [*]align(64) u8,
    length: usize,
    constant: bool,
    null_count: usize = 0,

    pub fn put(b: *Bits, i: usize, value: ?bool) void {
        if (value) |v| {
            columnar.setBit(b.validity, i);
            if (v) columnar.setBit(b.values, i);
        } else b.null_count += 1;
    }

    pub fn finish(b: Bits) Datum {
        return .{ .constant = b.constant, .array = .{
            .type = .boolean,
            .length = b.length,
            .null_count = b.null_count,
            .validity = if (b.null_count > 0) b.validity else null,
            .data = b.values,
        } };
    }
};

/// A value for each row whose bits start with the first of a byte
const Whole = struct {
    values: [*]const u8,
    validity: ?[*]const u8,

    fn known(w: Whole, at: usize) u8 {
        return if (w.validity) |v| v[at] else 0xff;
    }
};

fn whole(d: Datum) ?Whole {
    if (d.constant or d.array.offset % 8 != 0) return null;
    const from = d.array.offset / 8;
    return .{ .values = d.array.data + from, .validity = if (d.array.null_count == 0) null else d.array.validity.? + from };
}

fn isTrue(d: Datum, i: usize) bool {
    return !d.isNull(i) and d.array.value(.boolean, d.row(i));
}

/// Of whole numbers only 0 fails, and -1 where the result is one too large.
fn dividesByConstant(name: []const u8, arguments: []const Expr) bool {
    if (!std.mem.eql(u8, name, "%") and !std.mem.eql(u8, name, "//")) return false;
    const by = arguments[1];
    return switch (by.type) {
        .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64 => by.kind == .constant and by.kind.constant == .int and by.kind.constant.int > 0,
        else => false,
    };
}

/// Whether a value may be impossible to compute. True when in doubt.
pub fn mayFail(e: Expr) bool {
    const any = struct {
        fn of(items: []const Expr) bool {
            for (items) |i| if (mayFail(i)) return true;
            return false;
        }
    }.of;
    return switch (e.kind) {
        .constant, .column => false,
        .cast => |c| !(c.is_try or casts.isSafe(c.operand.type, e.type)) or mayFail(c.operand.*),
        .call => |c| !(dividesByConstant(c.function.name, c.arguments) or functions.isSafe(c.function.name, e.type) or functions.isLikeWithoutEscape(c.function.name, c.arguments.len)) or any(c.arguments),
        .@"and", .@"or", .@"struct", .list => |items| any(items),
        .not, .is_null => |x| mayFail(x.*),
        .distinct => |d| mayFail(d.left.*) or mayFail(d.right.*),
        .in => |i| mayFail(i.operand.*) or any(i.items),
        .case => |c| for (c.branches) |b| {
            if (mayFail(b.when) or mayFail(b.then)) break true;
        } else mayFail(c.otherwise.*),
        .field => |f| mayFail(f.operand.*),
        .each => |x| x.op == .reduce or x.op == .aggregate or mayFail(x.list.*) or mayFail(x.body.*),
        .map, .subquery => true,
    };
}

/// Any two values of one type. Within lists and structs nulls are the largest
/// and equal to each other; `a` and `b` themselves are not null.
pub fn order(a: Array, i: usize, b: Array, j: usize) Order {
    switch (a.type) {
        .boolean => return std.math.order(@intFromBool(a.value(.boolean, i)), @intFromBool(b.value(.boolean, j))),
        inline .string, .binary => |_, k| return std.mem.order(u8, a.value(k, i), b.value(k, j)),
        .interval => return std.math.order(normal(a.value(.interval, i)), normal(b.value(.interval, j))),
        .list, .map => return orderRows(a.elements(i), b.elements(j)),
        .@"struct" => {
            for (a.children, b.children) |x, y| {
                const o = orderNullable(x, a.offset + i, y, b.offset + j);
                if (o != .eq) return o;
            }
            return .eq;
        },
        inline else => |_, k| return kernels.order(columnar.array.Scalar(k), a.value(k, i), b.value(k, j)),
    }
}

fn orderRows(a: Array, b: Array) Order {
    for (0..@min(a.length, b.length)) |i| {
        const o = orderNullable(a, i, b, i);
        if (o != .eq) return o;
    }
    return std.math.order(a.length, b.length);
}

pub fn orderNullable(a: Array, i: usize, b: Array, j: usize) Order {
    const x = a.isNull(i);
    const y = b.isNull(j);
    if (x or y) return std.math.order(@intFromBool(x), @intFromBool(y));
    return order(a, i, b, j);
}

/// For comparison a month has 30 days and a day 24 hours.
pub fn normal(v: types.Interval) i128 {
    return (@as(i128, v.months) * 30 + v.days) * types.calendar.micros_per_day + v.micros;
}

test "conditions on a part of a column" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var a: columnar.ValueBuilder = try .init(arena, .boolean);
    var b: columnar.ValueBuilder = try .init(arena, .boolean);
    const values = [_]types.Value{ .null, .{ .boolean = true }, .{ .boolean = false } };
    for (0..90) |i| {
        try a.append(values[i % 7 % 3]);
        try b.append(values[i % 11 % 3]);
    }
    const columns = [_]Array{ try a.finish(), try b.finish() };
    const column = struct {
        fn of(id: Id) Expr {
            return .{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = .{ .id = id, .name = "", .type = .boolean, .nullable = true } } };
        }
    }.of;
    const left = column(0);
    const both = [_]Expr{ .{ .type = .boolean, .span = left.span, .kind = .{ .not = &left } }, column(1) };
    for ([_]usize{ 0, 1, 8, 13, 16 }) |from| for ([_]usize{ 1, 7, 8, 9, 64, 71 }) |length| {
        const parts = [_]Array{ columns[0].slice(from, length), columns[1].slice(from, length) };
        for ([_]bool{ true, false }) |any| {
            var ctx: @import("operators.zig").Context = .init(gpa);
            defer ctx.deinit();
            var base: @import("operators.zig").Base = .init(&ctx);
            defer base.arena.deinit();
            var ev = base.evaluator();
            var input: Input = .{ .ids = &.{ 0, 1 }, .columns = &parts, .length = length };
            const condition: Expr = .{ .type = .boolean, .span = left.span, .kind = if (any) .{ .@"or" = &both } else .{ .@"and" = &both } };
            const d = try ev.eval(condition, &input);
            const chosen = try ev.select(condition, &input);
            var n: usize = 0;
            for (0..length) |i| {
                const x: ?bool = if (parts[0].isNull(i)) null else !parts[0].value(.boolean, i);
                const y: ?bool = if (parts[1].isNull(i)) null else parts[1].value(.boolean, i);
                const expected: ?bool = if (x == any or y == any) any else if (x == null or y == null) null else !any;
                try std.testing.expectEqual(expected, if (d.isNull(i)) null else d.array.value(.boolean, d.row(i)));
                if (expected == true) {
                    try std.testing.expectEqual(i, chosen[n]);
                    n += 1;
                }
            }
            try std.testing.expectEqual(n, chosen.len);
        }
    };
}
