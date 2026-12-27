//! UNNEST, and LAMBDAs over the elements of lists.

const std = @import("std");
const columnar = @import("columnar");
const plan = @import("plan");
const eval = @import("eval.zig");
const group = @import("group.zig");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Column = plan.logical.Column;
const Datum = eval.Datum;
const Evaluator = eval.Evaluator;
const Expr = plan.logical.Expr;
const Id = plan.logical.Id;
const Input = eval.Input;
const Pick = columnar.Pick;

pub fn each(ev: *Evaluator, e: Expr, x: Expr.Each, input: *Input) eval.Error!Datum {
    const given = try ev.eval(x.list.*, input);
    if (given.isNothing()) return ev.nothing(e.type);
    const list = try ev.expand(given, input.length);
    if (x.op == .reduce) return reduce(ev, e, x, list, input);

    // All elements of all lists are computed at once
    const offsets = try columnar.allocUnfilled(ev.arena, i32, .@"64", input.length + 1);
    const from = list.offsets();
    offsets[0] = 0;
    for (0..input.length) |i| offsets[i + 1] = offsets[i] + if (list.isNull(i)) 0 else from[i + 1] - from[i];
    const total: usize = @intCast(offsets[input.length]);
    const parents = try columnar.allocUnfilled(ev.arena, u32, null, total);
    const elements = try columnar.allocUnfilled(ev.arena, u32, null, total);
    const numbers = try columnar.allocUnfilled(ev.arena, i64, .@"64", total);
    for (0..input.length) |i| {
        const start: usize = @intCast(offsets[i]);
        const end: usize = @intCast(offsets[i + 1]);
        for (parents[start..end], elements[start..end], numbers[start..end], 0..) |*p, *k, *n, at| {
            p.* = @intCast(i);
            k.* = @intCast(@as(usize, @intCast(from[i])) + at);
            n.* = @intCast(at + 1);
        }
    }
    const values = try ev.take(list.children[0], elements);
    var own = [_]Array{ values, .{ .type = .int64, .length = total, .data = @ptrCast(numbers.ptr) } };
    var inner = try around(ev, x, input, parents, own[0..x.parameters.len]);

    if (x.op == .aggregate) return aggregate(ev, e, x, list, parents, &inner);
    var out: Array = .{ .type = e.type, .length = input.length, .data = @ptrCast(offsets.ptr) };
    if (list.null_count > 0) {
        const validity = try columnar.allocBuffer(ev.arena, (input.length + 7) / 8);
        @memset(validity, 0);
        for (0..input.length) |i| if (!list.isNull(i)) columnar.setBit(validity.ptr, i);
        out.validity = validity.ptr;
        out.null_count = list.null_count;
    }
    if (x.op == .transform) {
        out.children = try ev.arena.dupe(Array, &.{try ev.evaluate(x.body.*, &inner)});
        return .{ .array = out };
    }
    const kept = try ev.select(x.body.*, &inner);
    out.children = try ev.arena.dupe(Array, &.{try ev.take(values, kept)});
    var at: usize = 0;
    for (offsets[1..]) |*end| {
        while (at < kept.len and kept[at] < end.*) at += 1;
        end.* = @intCast(at);
    }
    return .{ .array = out };
}

/// Each list is a group of its elements
fn aggregate(ev: *Evaluator, e: Expr, x: Expr.Each, list: Array, parents: []const u32, inner: *Input) eval.Error!Datum {
    const ctx = ev.ctx orelse return ev.fail(e.span, "an aggregate over a list cannot be computed here", .{});
    const arguments = x.body.kind.@"struct";
    var call = try group.Call.init(ctx, ev.arena, .{
        .column = .{ .id = 0, .name = "", .type = e.type },
        .function = x.function.?,
        .arguments = arguments,
    });
    defer call.deinit(ctx.allocator());
    const failed = struct {
        fn f(ev_: *Evaluator, c: *const operators.Context, err: operators.Error) eval.Error {
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Failed => ev_.fault = c.fault,
                error.Canceled => ev_.fault = .{ .span = .{ .start = 0, .end = 0 }, .message = "the query was cancelled" },
            }
            return error.Failed;
        }
    }.f;
    try call.grow(ctx.allocator(), list.length);
    if (parents.len > 0) {
        const values = try ev.arena.alloc(Array, arguments.len);
        for (values, arguments) |*v, a| v.* = try ev.evaluate(a, inner);
        var u: @typeInfo(@typeInfo(@TypeOf(group.Call.add)).@"fn".params[1].type.?).pointer.child = .{ .ctx = ctx, .scratch = ev.arena, .groups = parents, .rows = null, .args = values, .span = e.span };
        call.add(&u) catch |err| return failed(ev, ctx, err);
    }
    try call.end(ctx.allocator(), list.length);
    var out: columnar.ValueBuilder = try .init(ev.arena, e.type);
    for (0..list.length) |i| {
        out.append(if (list.isNull(i)) .null else try call.finish(ev.arena, i)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return ev.fail(e.span, "a column has more than 2 GB in one batch", .{}),
            else => unreachable,
        };
    }
    return .{ .array = try out.finish() };
}

/// What the body of a LAMBDA sees: its parameters, and the columns of `rows`
fn around(ev: *Evaluator, x: Expr.Each, input: *Input, rows: []const u32, own: []const Array) eval.Error!Input {
    var ids: std.ArrayList(Id) = .empty;
    try plan.logical.columnsOf(ev.arena, x.body.*, &ids);
    var columns: std.ArrayList(Array) = .empty;
    try columns.appendSlice(ev.arena, own);
    var all: std.ArrayList(Id) = .empty;
    for (x.parameters) |p| try all.append(ev.arena, p.id);
    for (ids.items) |id| {
        if (std.mem.indexOfScalar(Id, all.items, id) != null) continue;
        try all.append(ev.arena, id);
        try columns.append(ev.arena, try ev.take(try input.column(ev, id), rows));
    }
    return .{ .ids = all.items, .columns = columns.items, .length = rows.len };
}

/// One step for the next element of all lists that have one, over and over
fn reduce(ev: *Evaluator, e: Expr, x: Expr.Each, list: Array, input: *Input) eval.Error!Datum {
    const from = list.offsets();
    // Where the result of each row is: in one of the steps
    const picks = try ev.arena.alloc(Pick, input.length);
    var parts: std.ArrayList(Array) = .empty;
    var active: std.ArrayList(u32) = .empty;
    if (x.initial) |i| try parts.append(ev.arena, try ev.evaluate(i.*, input)) else try parts.append(ev.arena, list.children[0]);
    for (picks, 0..) |*p, i| {
        p.* = .none;
        if (list.isNull(i)) continue;
        if (x.initial == null and from[i] == from[i + 1]) return ev.fail(e.span, "an empty list has no result without a value to start with, which is the third argument", .{});
        p.* = .{ .part = 0, .row = @intCast(if (x.initial == null) @as(usize, @intCast(from[i])) else i) };
        try active.append(ev.arena, @intCast(i));
    }
    var step: usize = if (x.initial == null) 1 else 0;
    while (true) : (step += 1) {
        var n: usize = 0;
        for (active.items) |row| if (from[row] + @as(i64, @intCast(step)) < from[row + 1]) {
            active.items[n] = row;
            n += 1;
        };
        if (n == 0) break;
        active.shrinkRetainingCapacity(n);
        const before = try ev.arena.alloc(u32, n);
        const elements = try ev.arena.alloc(u32, n);
        const last: u32 = @intCast(parts.items.len - 1);
        for (before, elements, active.items, 0..) |*b, *k, row, i| {
            b.* = picks[row].row;
            k.* = @intCast(@as(usize, @intCast(from[row])) + step);
            picks[row] = .{ .part = last + 1, .row = @intCast(i) };
        }
        const own = [_]Array{ try ev.take(parts.items[last], before), try ev.take(list.children[0], elements) };
        var inner = try around(ev, x, input, active.items, &own);
        try parts.append(ev.arena, try ev.evaluate(x.body.*, &inner));
    }
    return .{ .array = try ev.gather(e.type, parts.items, picks) };
}

/// The rows of UNNEST, in pieces: one list can have more than fit a chunk
pub const Expand = struct {
    base: operators.Base,
    input: operators.Operator,
    items: []const plan.logical.Named,
    has_ordinal: bool,
    /// Holds the lists of the chunk that is being taken apart
    held: std.heap.ArenaAllocator,
    chunk: operators.Chunk = .{ .columns = &.{}, .length = 0 },
    lists: []const Array = &.{},
    /// The next row, and the next element of it
    row: usize = 0,
    element: usize = 0,

    pub fn init(ctx: *operators.Context, input: operators.Operator, u: @FieldType(plan.logical.Node, "unnest")) Expand {
        return .{ .base = .init(ctx), .input = input, .items = u.items, .has_ordinal = u.ordinal != null, .held = .init(ctx.allocator()) };
    }

    pub fn idsOf(arena: Allocator, input: []const Id, u: @FieldType(plan.logical.Node, "unnest")) Allocator.Error![]const Id {
        var out: std.ArrayList(Id) = .empty;
        try out.appendSlice(arena, input);
        for (u.items) |i| try out.append(arena, i.column.id);
        if (u.ordinal) |c| try out.append(arena, c.id);
        return out.items;
    }

    pub fn next(op: *Expand) operators.Error!?operators.Chunk {
        const arena = op.base.arena.allocator();
        const most = op.base.ctx.batch_rows;
        const parents = try columnar.allocUnfilled(arena, u32, null, most);
        const numbers = try columnar.allocUnfilled(arena, i64, .@"64", most);
        const picks = try arena.alloc([]Pick, op.items.len);
        for (picks) |*p| p.* = try arena.alloc(Pick, most);
        while (true) {
            var n: usize = 0;
            while (op.row < op.chunk.length and n < most) {
                var longest: usize = 0;
                for (op.lists) |l| longest = @max(longest, width(l, op.row));
                const count = @min(longest - op.element, most - n);
                @memset(parents[n..][0..count], @intCast(if (op.chunk.rows) |rows| rows[op.row] else op.row));
                for (numbers[n..][0..count], op.element + 1..) |*number, k| number.* = @intCast(k);
                for (op.lists, picks) |l, p| {
                    const have = width(l, op.row);
                    const start: usize = if (have == 0) 0 else @intCast(l.offsets()[op.row]);
                    for (p[n..][0..count], op.element..) |*pick, k| pick.* = if (k < have) .{ .row = @intCast(start + k) } else .none;
                }
                n += count;
                op.element += count;
                if (op.element == longest) {
                    op.row += 1;
                    op.element = 0;
                }
            }
            if (n > 0) return try op.piece(arena, parents[0..n], numbers[0..n], picks);
            try op.base.ctx.check();
            _ = op.held.reset(.retain_capacity);
            op.lists = &.{};
            op.chunk = try op.input.next() orelse {
                op.chunk = .{ .columns = &.{}, .length = 0 };
                return null;
            };
            op.row = 0;
            op.element = 0;
            var ev = op.base.evaluator();
            ev.arena = op.held.allocator();
            var input = try op.base.input(op.input.ids, op.chunk);
            const lists = try ev.arena.alloc(Array, op.items.len);
            for (lists, op.items) |*l, item| l.* = ev.evaluate(item.expr, &input) catch |err| return op.base.failed(&ev, err);
            op.lists = lists;
        }
    }

    fn width(list: Array, row: usize) usize {
        if (list.isNull(row)) return 0;
        const range = list.offsets()[row..][0..2];
        return @intCast(range[1] - range[0]);
    }

    fn piece(op: *Expand, arena: Allocator, parents: []const u32, numbers: []align(64) i64, picks: []const []Pick) operators.Error!operators.Chunk {
        var ev = op.base.evaluator();
        const before = op.chunk.columns.len;
        const columns = try arena.alloc(Array, before + op.items.len + @intFromBool(op.has_ordinal));
        for (columns[0..before], op.chunk.columns) |*to, from| to.* = ev.take(from, parents) catch |err| return op.base.failed(&ev, err);
        for (columns[before..][0..op.items.len], op.lists, op.items, picks) |*to, l, item, p| {
            to.* = ev.gather(item.column.type, l.children[0..1], p[0..parents.len]) catch |err| return op.base.failed(&ev, err);
        }
        if (op.has_ordinal) columns[columns.len - 1] = .{ .type = .int64, .length = numbers.len, .data = @ptrCast(numbers.ptr) };
        return .{ .columns = columns, .length = parents.len, .order = op.chunk.order };
    }

    pub fn close(op: *Expand) void {
        op.input.close();
        op.held.deinit();
    }
};
