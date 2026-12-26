//! GROUP BY and DISTINCT.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const aggregates = @import("aggregates.zig");
const keys = @import("keys.zig");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Base = operators.Base;
const Chunk = operators.Chunk;
const Context = operators.Context;
const DataType = types.DataType;
const Error = operators.Error;
const Expr = plan.logical.Expr;
const Operator = operators.Operator;
const Value = types.Value;

/// What one aggregate remembers about all groups
pub const Call = struct {
    call: plan.logical.Aggregate,
    /// Of the arguments
    types: []const DataType,
    how: union(enum) {
        state: aggregates.State,
        rows: struct { rows: aggregates.Rows, what: aggregates.Rows.What },
        /// GROUPING: its value for each of the sets
        grouping: []const i64,
    },
    /// With DISTINCT: groups with arguments that were there
    seen: ?keys.Table = null,

    pub fn init(ctx: *Context, arena: Allocator, call: plan.logical.Aggregate) Allocator.Error!Call {
        const argument_types = try arena.alloc(DataType, call.arguments.len);
        for (argument_types, call.arguments) |*t, argument| t.* = argument.type;
        var c: Call = .{ .call = call, .types = argument_types, .how = undefined };
        if (call.distinct) c.seen = .{ .gpa = ctx.allocator() };
        const what = std.meta.stringToEnum(aggregates.Rows.What, call.function.name);
        const by_order = switch (what orelse .median) {
            .first, .last, .any_value => call.order_by.len > 0,
            else => what != null,
        };
        if (by_order) {
            const ordered = switch (what.?) {
                .median, .quantile_cont, .quantile_disc => &.{},
                else => call.order_by,
            };
            c.how = .{ .rows = .{ .what = what.?, .rows = .{
                .arena = .init(ctx.allocator()),
                .argument_count = call.arguments.len,
                .order_by = ordered,
            } } };
        } else c.how = .{ .state = .of(call) };
        return c;
    }

    pub fn deinit(c: *Call, gpa: Allocator) void {
        if (c.seen) |*seen| seen.deinit();
        switch (c.how) {
            .state => |*s| s.deinit(gpa),
            .rows => |*r| r.rows.deinit(gpa),
            .grouping => {},
        }
    }

    /// Room for so many groups
    pub fn grow(c: *Call, gpa: Allocator, count: usize) Allocator.Error!void {
        if (c.how == .state) try c.how.state.grow(gpa, count);
    }

    /// `u` changes if some rows were there before. With DISTINCT it has all rows of
    /// its arguments.
    pub fn add(c: *Call, u: *aggregates.Update) Error!void {
        if (c.seen) |*seen| try c.onlyNew(seen, u);
        switch (c.how) {
            .state => |*state| try state.update(u.*),
            .rows => |*r| try r.rows.add(u.*, r.what),
            .grouping => unreachable,
        }
    }

    /// No more rows come
    pub fn end(c: *Call, gpa: Allocator, count: usize) Allocator.Error!void {
        // Room for what comes now
        if (c.seen) |*seen| {
            seen.deinit();
            c.seen = null;
        }
        if (c.how == .rows) try c.how.rows.rows.sort(gpa, count);
    }

    pub fn finish(c: *Call, arena: Allocator, group: usize) Allocator.Error!Value {
        return switch (c.how) {
            .state => |*s| s.finish(arena, group),
            .rows => |*r| r.rows.finish(arena, group, r.what),
            .grouping => unreachable,
        };
    }

    fn onlyNew(c: *const Call, seen: *keys.Table, u: *aggregates.Update) Error!void {
        const ctx = u.ctx;
        const arena = u.scratch;
        const args = try arena.alloc(?Array, c.types.len);
        for (args, u.args[0..args.len]) |*a, arg| a.* = arg;
        const encoded = try keys.encodeAll(arena, u.groups, args, c.types, u.groups.len);
        const numbers = try arena.alloc(u32, u.groups.len);
        var before = seen.count;
        seen.findAll(encoded, numbers) catch |err| return tooMany(ctx, err);
        var rows: std.ArrayList(u32) = .empty;
        var groups: std.ArrayList(u32) = .empty;
        for (numbers, u.groups, 0..) |number, g, i| if (number == before) {
            try rows.append(arena, @intCast(i));
            try groups.append(arena, g);
            before += 1;
        };
        u.rows = rows.items;
        u.groups = groups.items;
    }
};

pub const Group = struct {
    base: Base,
    input: Operator,
    node: Node,
    key_types: []const DataType,
    calls: []Call,
    /// For keys that the table does not hold as they were written: the first of
    /// each group
    originals: []?aggregates.State,
    table: keys.Table,
    /// How many groups there are
    count: usize = 0,
    /// The next group to hand out. Null until all rows came.
    at: ?usize = null,

    const Node = @FieldType(plan.logical.Node, "aggregate");

    pub fn init(ctx: *Context, arena: Allocator, input: Operator, node: Node) Error!Group {
        const key_types = try arena.alloc(DataType, node.keys.len);
        const originals = try arena.alloc(?aggregates.State, node.keys.len);
        for (key_types, originals, node.keys) |*t, *original, key| {
            t.* = key.expr.type;
            original.* = if (keys.needsOriginal(t.*)) .{ .pick = .{ .how = .first, .held = .{ .type = t.* }, .by = null } } else null;
        }
        const calls = try arena.alloc(Call, node.calls.len);
        for (calls, node.calls) |*c, call| {
            if (std.mem.eql(u8, call.function.name, "grouping")) {
                if (call.arguments.len > 63) return ctx.fail(call.arguments[63].span, "GROUPING takes 63 expressions at most", .{});
                const masks = try arena.alloc(i64, node.sets.len);
                for (masks, node.sets) |*mask, set| {
                    mask.* = 0;
                    for (call.arguments) |argument| {
                        const key = for (node.keys, 0..) |k, i| {
                            if (plan.sameExpr(k.expr, argument)) break i;
                        } else unreachable;
                        mask.* = mask.* * 2 + @intFromBool(std.mem.indexOfScalar(usize, set, key) == null);
                    }
                }
                c.* = .{ .call = call, .types = &.{}, .how = .{ .grouping = masks } };
            } else c.* = try .init(ctx, arena, call);
        }
        return .{ .base = .init(ctx), .input = input, .node = node, .key_types = key_types, .calls = calls, .originals = originals, .table = .{ .gpa = ctx.allocator() } };
    }

    pub fn close(op: *Group) void {
        const gpa = op.base.ctx.allocator();
        for (op.originals) |*original| if (original.*) |*o| o.deinit(gpa);
        for (op.calls) |*c| c.deinit(gpa);
        op.table.deinit();
        op.input.close();
    }

    /// All rows are one group, and that is there without any
    fn isTotal(op: *const Group) bool {
        return op.node.keys.len == 0 and op.node.sets.len == 1;
    }

    pub fn next(op: *Group) Error!?Chunk {
        const ctx = op.base.ctx;
        if (op.at == null) {
            while (try op.input.next()) |chunk| {
                try ctx.check();
                _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
                if (chunk.length > 0) try op.add(chunk);
            }
            _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            try op.addEmpty();
            for (op.calls) |*c| try c.end(ctx.allocator(), op.count);
            op.table.forgetSlots();
            op.at = 0;
        }
        return op.hand();
    }

    fn add(op: *Group, chunk: Chunk) Error!void {
        const ctx = op.base.ctx;
        const arena = op.base.arena.allocator();
        const n = chunk.length;
        var ev = op.base.evaluator();
        var input = try op.base.input(op.input.ids, chunk);
        const columns = try arena.alloc(Array, op.node.keys.len);
        for (columns, op.node.keys) |*column, key| {
            column.* = ev.evaluate(key.expr, &input) catch |err| return op.base.failed(&ev, err);
        }
        // The groups of the rows, for one set after the other
        const groups = try arena.alloc(u32, n * op.node.sets.len);
        if (op.isTotal()) {
            @memset(groups, 0);
            op.count = 1;
        } else for (op.node.sets, 0..) |set, s| {
            const used = try arena.alloc(?Array, columns.len);
            @memset(used, null);
            for (set) |k| used[k] = columns[k];
            const encoded = try keys.encodeAll(arena, try op.prefix(arena, s, n), used, op.key_types, n);
            op.table.findAll(encoded, groups[s * n ..][0..n]) catch |err| return tooMany(ctx, err);
            op.count = op.table.count;
        }
        const gpa = ctx.allocator();
        for (op.originals, columns, 0..) |*original, column, k| if (original.*) |*o| {
            try o.grow(gpa, op.count);
            for (op.node.sets, 0..) |set, s| if (std.mem.indexOfScalar(usize, set, k) != null) {
                try o.update(.{ .ctx = ctx, .scratch = arena, .groups = groups[s * n ..][0..n], .rows = null, .args = &.{column}, .span = op.node.keys[k].expr.span });
            };
        };

        for (op.calls) |*c| {
            if (c.how == .grouping) continue;
            try c.grow(gpa, op.count);
            // Nothing is computed for rows that the filter drops
            var some = input;
            var chosen: ?[]const u32 = null;
            if (c.call.filter) |filter| {
                chosen = ev.select(filter, &input) catch |err| return op.base.failed(&ev, err);
                if (chosen.?.len == 0) continue;
                some = input.some(&ev, chosen.?) catch |err| return op.base.failed(&ev, err);
            }
            const args = try arena.alloc(Array, c.call.arguments.len + c.call.order_by.len);
            for (args, 0..) |*arg, i| {
                const e = if (i < c.call.arguments.len) c.call.arguments[i] else c.call.order_by[i - c.call.arguments.len].expr;
                arg.* = ev.evaluate(e, &some) catch |err| return op.base.failed(&ev, err);
            }
            for (0..op.node.sets.len) |s| {
                var u: aggregates.Update = .{
                    .ctx = ctx,
                    .scratch = arena,
                    .groups = groups[s * n ..][0..n],
                    .rows = null,
                    .args = args,
                    .span = if (c.call.arguments.len > 0) c.call.arguments[0].span else .{ .start = 0, .end = 0 },
                };
                if (chosen) |rows| {
                    const own = try arena.alloc(u32, rows.len);
                    for (own, rows) |*g, row| g.* = u.groups[row];
                    u.groups = own;
                }
                try c.add(&u);
            }
        }
    }

    /// `()` is a group even if there was no row
    fn addEmpty(op: *Group) Error!void {
        const ctx = op.base.ctx;
        if (op.isTotal()) {
            op.count = 1;
        } else if (op.count == 0) for (op.node.sets, 0..) |set, s| if (set.len == 0) {
            const arena = op.base.arena.allocator();
            const used = try arena.alloc(?Array, op.node.keys.len);
            @memset(used, null);
            var number: [1]u32 = undefined;
            op.table.findAll(try keys.encodeAll(arena, try op.prefix(arena, s, 1), used, op.key_types, 1), &number) catch |err| return tooMany(ctx, err);
            op.count = op.table.count;
        };
        for (op.originals) |*original| if (original.*) |*o| try o.grow(ctx.allocator(), op.count);
        for (op.calls) |*c| try c.grow(ctx.allocator(), op.count);
    }

    /// Rows of two sets are never one group
    fn prefix(op: *const Group, arena: Allocator, set: usize, n: usize) Allocator.Error!?[]const u32 {
        if (op.node.sets.len == 1) return null;
        const out = try arena.alloc(u32, n);
        @memset(out, @intCast(set));
        return out;
    }

    fn hand(op: *Group) Error!?Chunk {
        const from = op.at.?;
        const n = @min(op.count - from, op.base.ctx.batch_rows);
        if (n == 0) return null;
        op.at = from + n;
        const arena = op.base.arena.allocator();
        // Values that are only needed until they are in their column
        var scratch_state: std.heap.ArenaAllocator = .init(op.base.ctx.allocator());
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        const builders = try arena.alloc(columnar.ValueBuilder, op.node.keys.len + op.calls.len);
        for (builders[0..op.key_types.len], op.key_types) |*b, t| b.* = try .init(arena, t);
        for (builders[op.key_types.len..], op.calls) |*b, c| b.* = try .init(arena, c.call.column.type);
        const sets = try arena.alloc(u32, n);
        @memset(sets, 0);
        if (!op.isTotal()) for (from..from + n, sets) |g, *set| {
            var rest = op.table.key(g);
            if (op.node.sets.len > 1) {
                set.* = std.mem.readInt(u32, rest[0..4], .little);
                rest = rest[4..];
            }
            for (builders[0..op.key_types.len], op.key_types, op.originals) |*b, t, *original| {
                var value = try op.table.read(scratch, t, &rest);
                if (value != .null) if (original.*) |*o| {
                    value = try o.finish(scratch, g);
                };
                try op.append(b, value);
            }
        };
        for (builders[op.key_types.len..], op.calls) |*b, *c| {
            for (from..from + n, sets) |g, set| {
                _ = scratch_state.reset(.retain_capacity);
                try op.append(b, if (c.how == .grouping) .{ .int = c.how.grouping[set] } else try c.finish(scratch, g));
            }
        }
        const columns = try arena.alloc(Array, builders.len);
        for (columns, builders) |*column, *b| column.* = try b.finish();
        return .{ .columns = columns, .length = n };
    }

    fn append(op: *Group, b: *columnar.ValueBuilder, value: Value) Error!void {
        b.append(value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return op.base.ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
            error.TypeMismatch, error.UnexpectedNull => unreachable,
        };
    }
};

fn tooMany(ctx: *Context, err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return ctx.fail(.{ .start = 0, .end = 0 }, "there are more than 4 billion groups", .{});
}

/// The first row of each value. Nothing waits for the end.
pub const Distinct = struct {
    base: Base,
    input: Operator,
    node: Node,
    types: []const DataType,
    table: keys.Table,

    const Node = @FieldType(plan.logical.Node, "distinct");

    pub fn init(ctx: *Context, arena: Allocator, input: Operator, node: Node) Error!Distinct {
        const out = try arena.alloc(DataType, if (node.on.len > 0) node.on.len else node.columns.len);
        for (out, 0..) |*t, i| t.* = if (node.on.len > 0) node.on[i].type else node.columns[i].type;
        return .{ .base = .init(ctx), .input = input, .node = node, .types = out, .table = .{ .gpa = ctx.allocator() } };
    }

    pub fn close(op: *Distinct) void {
        op.table.deinit();
        op.input.close();
    }

    pub fn next(op: *Distinct) Error!?Chunk {
        while (try op.input.next()) |chunk| {
            try op.base.ctx.check();
            _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            const arena = op.base.arena.allocator();
            var ev = op.base.evaluator();
            var input = try op.base.input(op.input.ids, chunk);
            const columns = try arena.alloc(?Array, op.types.len);
            for (columns, 0..) |*column, i| {
                column.* = (if (op.node.on.len > 0) ev.evaluate(op.node.on[i], &input) else input.column(&ev, op.node.columns[i].id)) catch |err| return op.base.failed(&ev, err);
            }
            const numbers = try arena.alloc(u32, chunk.length);
            var before = op.table.count;
            op.table.findAll(try keys.encodeAll(arena, null, columns, op.types, chunk.length), numbers) catch |err| return tooMany(op.base.ctx, err);
            var rows: std.ArrayList(u32) = .empty;
            for (numbers, 0..) |number, i| if (number == before) {
                try rows.append(arena, if (chunk.rows) |r| r[i] else @intCast(i));
                before += 1;
            };
            if (rows.items.len > 0) return .{ .columns = chunk.columns, .rows = rows.items, .length = rows.items.len };
        }
        return null;
    }
};
