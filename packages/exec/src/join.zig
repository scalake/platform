//! All kinds of joins.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const arrange = @import("arrange.zig");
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
const Id = plan.logical.Id;
const Operator = operators.Operator;
const Pick = columnar.Pick;

/// Keeps the right side and looks up each row of the left one in it. Without
/// keys every row finds every other.
pub const Join = struct {
    base: Base,
    left: Operator,
    right: Operator,
    kind: plan.logical.Node.JoinKind,
    keys: []const Key,
    /// Asked of the pairs with equal keys
    residual: ?Expr,
    /// The columns of the residual: where they are among those of both sides
    residual_ids: []const Id,
    residual_at: []const usize,
    /// The columns that come out, as places among those of both sides
    out: []const usize,
    /// Right columns that are needed after their keys were looked at
    is_kept: []const bool,
    left_types: []const DataType,
    right_types: []const DataType,

    /// Holds the right side
    kept: std.heap.ArenaAllocator,
    ready: bool = false,
    /// For each right column the parts, one a chunk
    columns: []std.ArrayList(Array) = &.{},
    /// Where each right row is
    rows: std.ArrayList(Pick) = .empty,
    table: keys.Table,
    /// The first and last row of each key, and the row after each. `none` ends.
    chains: std.ArrayList(Chain) = .empty,
    after: std.ArrayList(u32) = .empty,
    /// Right rows that found a partner, for RIGHT and FULL
    right_found: std.ArrayList(bool) = .empty,

    /// Lives as long as a left chunk
    of_chunk: std.heap.ArenaAllocator,
    chunk: ?Chunk = null,
    /// Where the chain of each left row starts
    starts: []const u32 = &.{},
    left_found: []bool = &.{},
    /// The next pair
    row: usize = 0,
    candidate: u32 = none,
    /// The next right row to give without a partner. Null while there are pairs.
    rest: ?usize = null,

    pub const Key = struct { left: Expr, right: Expr, null_equal: bool };
    const Chain = struct { first: u32, last: u32 };
    const none = std.math.maxInt(u32);
    const Kind = @FieldType(plan.logical.Node, "join");

    pub fn init(ctx: *Context, arena: Allocator, left: Operator, right: Operator, node: Kind, left_types: []const DataType, right_types: []const DataType) Error!Join {
        var found: std.ArrayList(Key) = .empty;
        var others: std.ArrayList(Expr) = .empty;
        if (node.condition) |c| {
            for (if (c.kind == .@"and") c.kind.@"and" else &[_]Expr{c}) |e| {
                if (arrange.equality(e)) |s| if (arrange.isKey(s, left.ids, right.ids)) {
                    const straight = arrange.about(s.left.*, left.ids);
                    try found.append(arena, .{
                        .left = if (straight) s.left.* else s.right.*,
                        .right = if (straight) s.right.* else s.left.*,
                        .null_equal = s.null_equal,
                    });
                    continue;
                };
                try others.append(arena, e);
            }
        }
        const residual: ?Expr = switch (others.items.len) {
            0 => null,
            1 => others.items[0],
            else => .{ .type = .boolean, .span = others.items[0].span, .kind = .{ .@"and" = others.items } },
        };
        var ids: std.ArrayList(Id) = .empty;
        if (residual) |r| try plan.logical.columnsOf(arena, r, &ids);
        const at = try arena.alloc(usize, ids.items.len);
        for (at, ids.items) |*a, id| {
            a.* = std.mem.indexOfScalar(Id, left.ids, id) orelse left.ids.len + (std.mem.indexOfScalar(Id, right.ids, id) orelse
                return ctx.fail(residual.?.span, "a join with a column of the query around it is not supported yet", .{}));
        }
        const all = try std.mem.concat(arena, Id, &.{ left.ids, right.ids });
        const out = try arena.alloc(usize, if (node.kind == .semi or node.kind == .anti) 0 else if (node.needed) |n| n.len else all.len);
        for (out, 0..) |*o, i| o.* = if (node.needed) |n| std.mem.indexOfScalar(Id, all, n[i].id).? else i;
        const is_kept = try arena.alloc(bool, right.ids.len);
        for (is_kept, left.ids.len..) |*k, i| k.* = std.mem.indexOfScalar(usize, out, i) != null or std.mem.indexOfScalar(usize, at, i) != null;
        return .{
            .base = .init(ctx),
            .out = out,
            .is_kept = is_kept,
            .left = left,
            .right = right,
            .kind = node.kind,
            .keys = found.items,
            .residual = residual,
            .residual_ids = ids.items,
            .residual_at = at,
            .left_types = left_types,
            .right_types = right_types,
            .kept = .init(ctx.allocator()),
            .of_chunk = .init(ctx.allocator()),
            .table = .{ .gpa = ctx.allocator() },
        };
    }

    pub fn close(op: *Join) void {
        const gpa = op.base.ctx.allocator();
        op.table.deinit();
        op.rows.deinit(gpa);
        op.chains.deinit(gpa);
        op.after.deinit(gpa);
        op.right_found.deinit(gpa);
        op.kept.deinit();
        op.of_chunk.deinit();
        op.left.close();
        op.right.close();
    }

    fn givesPairs(op: *const Join) bool {
        return op.kind != .semi and op.kind != .anti;
    }

    pub fn next(op: *Join) Error!?Chunk {
        if (!op.ready) try op.keep();
        const nobody = op.rows.items.len == 0;
        if (nobody) switch (op.kind) {
            .inner, .cross, .semi, .right => return null,
            .left, .single, .full, .anti => {},
        };
        while (op.rest == null) {
            try op.base.ctx.check();
            _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            if (op.chunk == null) {
                op.chunk = try op.left.next() orelse {
                    op.rest = if (op.kind == .right or op.kind == .full) 0 else op.rows.items.len;
                    break;
                };
                try op.start();
            }
            if (try op.pairs()) |out| return out;
            if (op.row < op.chunk.?.length) continue;
            // All pairs of this chunk are out. Now its rows by themselves.
            const chunk = op.chunk.?;
            op.chunk = null;
            const wanted = switch (op.kind) {
                .inner, .cross, .right => continue,
                .left, .single, .full, .anti => false,
                .semi => true,
            };
            var alone: std.ArrayList(u32) = try .initCapacity(op.base.arena.allocator(), chunk.length);
            for (op.left_found, 0..) |found, i| if (found == wanted) alone.appendAssumeCapacity(leftRow(chunk, i));
            if (alone.items.len == 0) continue;
            if (!op.givesPairs()) return .{ .columns = chunk.columns, .rows = alone.items, .length = alone.items.len };
            const arena = op.base.arena.allocator();
            const a = try arena.alloc(Pick, alone.items.len);
            for (a, alone.items) |*pick, row| pick.* = .{ .row = row };
            const b = try arena.alloc(Pick, a.len);
            @memset(b, .none);
            return try op.give(chunk.columns, a, b);
        }
        return op.restOfRight();
    }

    fn leftRow(chunk: Chunk, i: usize) u32 {
        return if (chunk.rows) |rows| rows[i] else @intCast(i);
    }

    /// Right rows without a partner
    fn restOfRight(op: *Join) Error!?Chunk {
        const arena = op.base.arena.allocator();
        var b: std.ArrayList(Pick) = .empty;
        while (op.rest.? < op.rows.items.len and b.items.len < op.base.ctx.batch_rows) : (op.rest.? += 1) {
            if (!op.right_found.items[op.rest.?]) try b.append(arena, op.rows.items[op.rest.?]);
        }
        if (b.items.len == 0) return null;
        const a = try arena.alloc(Pick, b.items.len);
        @memset(a, .none);
        return try op.give(null, a, b.items);
    }

    /// The columns of both sides at these rows. Without a left chunk all of the left is null.
    fn give(op: *Join, left: ?[]const Array, a: []const Pick, b: []const Pick) Error!Chunk {
        var ev = op.base.evaluator();
        const n = op.left.ids.len;
        const out = try op.base.arena.allocator().alloc(Array, op.out.len);
        for (out, op.out) |*o, at| {
            o.* = (if (at < n)
                ev.gather(op.left_types[at], if (left) |l| l[at .. at + 1] else &.{}, a)
            else
                ev.gather(op.right_types[at - n], op.columns[at - n].items, b)) catch |err| return op.base.failed(&ev, err);
        }
        return .{ .columns = out, .length = a.len };
    }

    /// The next pairs of the chunk, at most a batch. Null if there are none, which
    /// is not the end: `row` says that.
    fn pairs(op: *Join) Error!?Chunk {
        const ctx = op.base.ctx;
        const chunk = op.chunk.?;
        const arena = op.base.arena.allocator();
        // One partner says all
        if (!op.givesPairs() and op.residual == null) {
            for (op.left_found, op.starts) |*found, s| found.* = s != none;
            op.row = chunk.length;
            return null;
        }
        const max = ctx.batch_rows;
        var a: std.ArrayList(Pick) = .empty;
        var b: std.ArrayList(Pick) = .empty;
        var from: std.ArrayList(u32) = .empty;
        var to: std.ArrayList(u32) = .empty;
        while (op.row < chunk.length and a.items.len < max) {
            // One partner is enough
            if (op.candidate == none or (!op.givesPairs() and op.left_found[op.row])) {
                op.row += 1;
                op.candidate = if (op.row < chunk.length) op.starts[op.row] else none;
                continue;
            }
            try a.append(arena, .{ .row = leftRow(chunk, op.row) });
            try b.append(arena, op.rows.items[op.candidate]);
            try from.append(arena, @intCast(op.row));
            try to.append(arena, op.candidate);
            op.candidate = op.after.items[op.candidate];
        }
        if (a.items.len == 0) return null;
        if (op.residual) |residual| {
            var ev = op.base.evaluator();
            const columns = try arena.alloc(Array, op.residual_at.len);
            for (columns, op.residual_at) |*column, at| {
                const n = op.left.ids.len;
                column.* = (if (at < n) ev.gather(op.left_types[at], chunk.columns[at .. at + 1], a.items) else ev.gather(op.right_types[at - n], op.columns[at - n].items, b.items)) catch |err| return op.base.failed(&ev, err);
            }
            var input = try op.base.input(op.residual_ids, .{ .columns = columns, .length = a.items.len });
            const chosen = ev.select(residual, &input) catch |err| return op.base.failed(&ev, err);
            for (chosen, 0..) |c, i| {
                a.items[i] = a.items[c];
                b.items[i] = b.items[c];
                from.items[i] = from.items[c];
                to.items[i] = to.items[c];
            }
            for ([_]*std.ArrayList(Pick){ &a, &b }) |list| list.shrinkRetainingCapacity(chosen.len);
            for ([_]*std.ArrayList(u32){ &from, &to }) |list| list.shrinkRetainingCapacity(chosen.len);
        }
        for (from.items) |row| {
            if (op.kind == .single and op.left_found[row]) return ctx.fail(.{ .start = 0, .end = 0 }, "a query in place of a value gave more than one row", .{});
            op.left_found[row] = true;
        }
        if (op.right_found.items.len > 0) for (to.items) |row| {
            op.right_found.items[row] = true;
        };
        if (a.items.len == 0 or !op.givesPairs()) return null;
        return try op.give(chunk.columns, a.items, b.items);
    }

    /// Looks up the rows of a new left chunk
    fn start(op: *Join) Error!void {
        const chunk = op.chunk.?;
        _ = op.of_chunk.reset(.{ .retain_with_limit = 1 << 20 });
        const arena = op.of_chunk.allocator();
        op.left_found = try arena.alloc(bool, chunk.length);
        @memset(op.left_found, false);
        const starts = try arena.alloc(u32, chunk.length);
        op.starts = starts;
        op.row = 0;
        if (op.keys.len == 0) {
            @memset(starts, if (op.rows.items.len > 0) 0 else none);
        } else if (chunk.length > 0) {
            const encoded = try op.encode(.left, op.left.ids, chunk);
            op.table.lookup(encoded.keys, starts);
            for (starts, 0..) |*s, i| {
                s.* = if (s.* == keys.Table.missing or encoded.isNull(i)) none else op.chains.items[s.*].first;
            }
        }
        op.candidate = if (chunk.length > 0) starts[0] else none;
    }

    const Encoded = struct {
        keys: keys.Encoded,
        /// Those of which a null equals nothing
        strict: []const Array,

        fn isNull(e: Encoded, i: usize) bool {
            return for (e.strict) |a| {
                if (a.isNull(i)) break true;
            } else false;
        }
    };

    fn encode(op: *Join, comptime side: enum { left, right }, ids: []const Id, chunk: Chunk) Error!Encoded {
        const arena = op.base.arena.allocator();
        var ev = op.base.evaluator();
        var input = try op.base.input(ids, chunk);
        const columns = try arena.alloc(?Array, op.keys.len);
        const column_types = try arena.alloc(DataType, op.keys.len);
        var strict: std.ArrayList(Array) = .empty;
        for (columns, column_types, op.keys) |*column, *t, key| {
            const e = @field(key, @tagName(side));
            const a = ev.evaluate(e, &input) catch |err| return op.base.failed(&ev, err);
            column.* = a;
            t.* = e.type;
            if (!key.null_equal and a.null_count > 0) try strict.append(arena, a);
        }
        return .{ .keys = try keys.encodeAll(arena, null, columns, column_types, chunk.length), .strict = strict.items };
    }

    fn keep(op: *Join) Error!void {
        const ctx = op.base.ctx;
        const gpa = ctx.allocator();
        const kept = op.kept.allocator();
        op.columns = try kept.alloc(std.ArrayList(Array), op.right.ids.len);
        @memset(op.columns, .empty);
        var part: u32 = 0;
        while (try op.right.next()) |chunk| {
            try ctx.check();
            if (chunk.length == 0) continue;
            _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            const arena = op.base.arena.allocator();
            const picks = try arena.alloc(Pick, chunk.length);
            for (picks, 0..) |*pick, i| pick.* = .{ .row = leftRow(chunk, i) };
            for (op.columns, chunk.columns, op.is_kept) |*parts, column, is_kept| {
                if (!is_kept) continue;
                try parts.append(kept, columnar.copy(kept, column.type, &.{column}, picks) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ValueTooLong => return ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
                });
            }
            const before: u32 = @intCast(op.rows.items.len);
            if (chunk.length >= none - before) return ctx.fail(.{ .start = 0, .end = 0 }, "the right side of a join has more than 4 billion rows", .{});
            for (0..chunk.length) |i| try op.rows.append(gpa, .{ .part = part, .row = @intCast(i) });
            try op.after.appendNTimes(gpa, none, chunk.length);
            part += 1;
            if (op.keys.len == 0) {
                // One chain of all
                if (before > 0) op.after.items[before - 1] = before;
                for (op.after.items[before .. op.after.items.len - 1], before + 1..) |*after, i| after.* = @intCast(i);
                continue;
            }
            const encoded = try op.encode(.right, op.right.ids, chunk);
            const numbers = try arena.alloc(u32, chunk.length);
            op.table.findAll(encoded.keys, numbers) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManyGroups => return ctx.fail(.{ .start = 0, .end = 0 }, "a join has more than 4 billion keys", .{}),
            };
            if (op.table.count > op.chains.items.len) try op.chains.appendNTimes(gpa, .{ .first = none, .last = none }, op.table.count - op.chains.items.len);
            for (numbers, before..) |number, row| {
                if (encoded.isNull(row - before)) continue;
                const chain = &op.chains.items[number];
                if (chain.first == none) chain.first = @intCast(row) else op.after.items[chain.last] = @intCast(row);
                chain.last = @intCast(row);
            }
        }
        if (op.kind == .right or op.kind == .full) try op.right_found.appendNTimes(gpa, false, op.rows.items.len);
        op.ready = true;
    }
};
