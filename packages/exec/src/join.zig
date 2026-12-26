//! All kinds of joins.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const arrange = @import("arrange.zig");
const keys = @import("keys.zig");
const operators = @import("operators.zig");
const Crew = @import("crew.zig").Crew;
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

const none = std.math.maxInt(u32);

pub const Key = struct { left: Expr, right: Expr, null_equal: bool };

/// All rows of the right side, with tables to find them by their keys. Threads
/// that look up rows share it. Without keys every row finds every other.
pub const Right = struct {
    ctx: *Context,
    /// They give the rows together.
    inputs: []const Operator,
    input_orders: []const *const u64,
    kind: plan.logical.Node.JoinKind,
    keys: []const Key,
    /// Asked of the pairs with equal keys
    residual: ?Expr,
    /// The columns of the residual: where they are among those of both sides
    residual_ids: []const Id,
    residual_at: []const usize,
    /// The columns that come out, as places among those of both sides
    out: []const usize,
    /// Those of the right side that are needed after their keys were looked at
    is_kept: []const bool,
    left_types: []const DataType,
    types: []const DataType,

    collectors: []Collector,
    contexts: []const *Context,
    /// All of them, in order
    parts: []Part = &.{},
    /// For each column the parts
    columns: [][]Array = &.{},
    /// Where each row is
    rows: []Pick = &.{},
    /// The row after each with the same key. `none` ends.
    after: []u32 = &.{},
    /// Each has the keys with the hashes of `keys.tableOf`.
    tables: []keys.Table = &.{},
    /// The first and last row of each key of a table
    chains: []std.ArrayList(Chain) = &.{},
    ready: bool = false,
    crew: ?*Crew = null,
    taken: std.atomic.Value(usize) = .init(0),

    const Kind = @FieldType(plan.logical.Node, "join");
    const Chain = struct { first: u32, last: u32 };

    /// One chunk
    const Part = struct {
        order: u64,
        /// The number of its first row
        start: usize = 0,
        length: usize,
        columns: []const Array,
        encoded: keys.Encoded,
        /// Rows with a key, those of the first table first. Null if these are all.
        rows: ?[]const u32,
        /// Where the rows of each table start, and the end
        starts: []const u32,
    };

    /// What one thread brings
    const Collector = struct {
        base: Base,
        /// For the rows
        kept: std.heap.ArenaAllocator,
        /// For what is only needed until the tables are full
        early: std.heap.ArenaAllocator,
        parts: std.ArrayList(Part) = .empty,
    };

    pub fn init(ctx: *Context, contexts: []const *Context, arena: Allocator, left_ids: []const Id, inputs: []const Operator, input_orders: []const *const u64, node: Kind, left_types: []const DataType, right_types: []const DataType) Error!Right {
        const right_ids = inputs[0].ids;
        var found: std.ArrayList(Key) = .empty;
        var others: std.ArrayList(Expr) = .empty;
        if (node.condition) |c| {
            for (if (c.kind == .@"and") c.kind.@"and" else &[_]Expr{c}) |e| {
                if (arrange.equality(e)) |s| if (arrange.isKey(s, left_ids, right_ids)) {
                    const straight = arrange.about(s.left.*, left_ids);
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
        const all = try std.mem.concat(arena, Id, &.{ left_ids, right_ids });
        const at = try arena.alloc(usize, ids.items.len);
        for (at, ids.items) |*a, id| a.* = std.mem.indexOfScalar(Id, all, id) orelse
            return ctx.fail(residual.?.span, "a join with a column of the query around it is not supported yet", .{});
        const out = try arena.alloc(usize, if (node.kind == .semi or node.kind == .anti) 0 else if (node.needed) |n| n.len else all.len);
        for (out, 0..) |*o, i| o.* = if (node.needed) |n| std.mem.indexOfScalar(Id, all, n[i].id).? else i;
        const is_kept = try arena.alloc(bool, right_ids.len);
        for (is_kept, left_ids.len..) |*k, i| k.* = std.mem.indexOfScalar(usize, out, i) != null or std.mem.indexOfScalar(usize, at, i) != null;
        const collectors = try arena.alloc(Collector, inputs.len);
        for (collectors, contexts) |*c, own| c.* = .{ .base = .init(own), .kept = .init(own.allocator()), .early = .init(own.allocator()) };
        const table_count = if (inputs.len == 1) 1 else @min(128, std.math.ceilPowerOfTwoAssert(usize, inputs.len * 4));
        const tables = try arena.alloc(keys.Table, table_count);
        @memset(tables, .{ .gpa = ctx.allocator() });
        const chains = try arena.alloc(std.ArrayList(Chain), table_count);
        @memset(chains, .empty);
        return .{
            .ctx = ctx,
            .inputs = inputs,
            .input_orders = input_orders,
            .kind = node.kind,
            .keys = found.items,
            .residual = residual,
            .residual_ids = ids.items,
            .residual_at = at,
            .out = out,
            .is_kept = is_kept,
            .left_types = left_types,
            .types = right_types,
            .collectors = collectors,
            .contexts = contexts,
            .tables = tables,
            .chains = chains,
        };
    }

    pub fn close(r: *Right) void {
        const gpa = r.ctx.allocator();
        for (r.tables) |*t| t.deinit();
        for (r.chains) |*c| c.deinit(gpa);
        for (r.columns) |parts| gpa.free(parts);
        gpa.free(r.columns);
        gpa.free(r.parts);
        gpa.free(r.rows);
        gpa.free(r.after);
        for (r.collectors) |*c| {
            c.base.arena.deinit();
            c.kept.deinit();
            c.early.deinit();
            c.parts.deinit(gpa);
        }
        for (r.inputs) |i| i.close();
    }

    pub fn prepare(r: *Right, crew: *Crew) Error!void {
        r.crew = crew;
        return r.get();
    }

    /// `f` on all threads there are
    fn run(r: *Right, count: usize, comptime f: fn (*Right, usize) Error!void) Error!void {
        r.taken.store(0, .monotonic);
        if (r.crew) |crew| return crew.run(r.contexts[0..count], r, f);
        return f(r, 0);
    }

    pub fn get(r: *Right) Error!void {
        const gpa = r.ctx.allocator();
        var orders: u64 = 0;
        for (r.input_orders) |o| orders += o.*;
        const count: usize = @intCast(std.math.clamp(orders, 1, r.inputs.len));
        try r.run(count, collect);

        var part_count: usize = 0;
        for (r.collectors) |c| part_count += c.parts.items.len;
        r.parts = try gpa.alloc(Part, part_count);
        var at: usize = 0;
        for (r.collectors) |c| {
            @memcpy(r.parts[at..][0..c.parts.items.len], c.parts.items);
            at += c.parts.items.len;
        }
        std.mem.sort(Part, r.parts, {}, struct {
            fn f(_: void, a: Part, b: Part) bool {
                return a.order < b.order;
            }
        }.f);
        var total: usize = 0;
        for (r.parts) |*p| {
            p.start = total;
            total += p.length;
        }
        if (total >= none) return r.ctx.fail(.{ .start = 0, .end = 0 }, "the right side of a join has more than 4 billion rows", .{});
        r.columns = try gpa.alloc([]Array, r.is_kept.len);
        @memset(r.columns, &.{});
        for (r.columns, 0..) |*parts, i| if (r.is_kept[i]) {
            parts.* = try gpa.alloc(Array, r.parts.len);
            for (parts.*, r.parts) |*a, p| a.* = p.columns[i];
        };
        r.rows = try gpa.alloc(Pick, total);
        r.after = try gpa.alloc(u32, total);
        try r.run(count, number);
        if (r.keys.len > 0) try r.run(count, fill);
        for (r.collectors) |*c| _ = c.early.reset(.free_all);
        r.ready = true;
    }

    /// Takes in the rows of one input
    fn collect(r: *Right, i: usize) Error!void {
        const c = &r.collectors[i];
        const ctx = c.base.ctx;
        const kept = c.kept.allocator();
        while (try r.inputs[i].next()) |chunk| {
            try ctx.check();
            if (chunk.length == 0) continue;
            _ = c.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            const picks = try c.base.arena.allocator().alloc(Pick, chunk.length);
            for (picks, 0..) |*pick, k| pick.* = .{ .row = rowOf(chunk, k) };
            const columns = try kept.alloc(Array, chunk.columns.len);
            for (columns, chunk.columns, r.is_kept) |*to, column, is_kept| if (is_kept) {
                to.* = columnar.copy(kept, column.type, &.{column}, picks) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ValueTooLong => return ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
                };
            };
            var part: Part = .{ .order = chunk.order, .length = chunk.length, .columns = columns, .encoded = undefined, .rows = null, .starts = &.{} };
            if (r.keys.len > 0) try r.divide(c, chunk, &part);
            try c.parts.append(ctx.allocator(), part);
        }
    }

    /// Finds the table of each row
    fn divide(r: *Right, c: *Collector, chunk: Chunk, part: *Part) Error!void {
        const early = c.early.allocator();
        const encoded = try encode(&c.base, early, r.keys, .right, r.inputs[0].ids, chunk);
        part.encoded = encoded.keys;
        const starts = try early.alloc(u32, r.tables.len + 1);
        part.starts = starts;
        if (r.tables.len == 1 and encoded.strict.len == 0) {
            starts[0..2].* = .{ 0, @intCast(chunk.length) };
            return;
        }
        @memset(starts, 0);
        const nowhere = std.math.maxInt(u8);
        const table_of = try c.base.arena.allocator().alloc(u8, chunk.length);
        for (table_of, 0..) |*t, i| {
            t.* = if (encoded.isNull(i)) nowhere else if (r.tables.len == 1) 0 else @intCast(keys.tableOf(keys.hash(encoded.keys.get(i)), r.tables.len));
            if (t.* != nowhere) starts[t.*] += 1;
        }
        var at: u32 = 0;
        for (starts) |*s| {
            at += s.*;
            s.* = at;
        }
        const rows = try early.alloc(u32, at);
        var i = chunk.length;
        while (i > 0) {
            i -= 1;
            if (table_of[i] == nowhere) continue;
            starts[table_of[i]] -= 1;
            rows[starts[table_of[i]]] = @intCast(i);
        }
        part.rows = rows;
    }

    fn number(r: *Right, _: usize) Error!void {
        while (true) {
            const p = r.taken.fetchAdd(1, .monotonic);
            if (p >= r.parts.len) return;
            const part = r.parts[p];
            for (r.rows[part.start..][0..part.length], 0..) |*row, i| row.* = .{ .part = @intCast(p), .row = @intCast(i) };
            const after = r.after[part.start..][0..part.length];
            if (r.keys.len > 0) @memset(after, none) else for (after, part.start + 1..) |*a, i| a.* = if (i < r.rows.len) @intCast(i) else none;
        }
    }

    fn fill(r: *Right, thread: usize) Error!void {
        const base = &r.collectors[thread].base;
        const gpa = r.ctx.allocator();
        while (true) {
            const n = r.taken.fetchAdd(1, .monotonic);
            if (n >= r.tables.len) return;
            const table = &r.tables[n];
            const chains = &r.chains[n];
            for (r.parts) |part| {
                const count = part.starts[n + 1] - part.starts[n];
                if (count == 0) continue;
                try base.ctx.check();
                _ = base.arena.reset(.{ .retain_with_limit = 16 << 20 });
                const arena = base.arena.allocator();
                const mine: ?[]const u32 = if (part.rows) |all| all[part.starts[n]..][0..count] else null;
                const numbers = try arena.alloc(u32, count);
                table.findAll(if (mine) |m| try part.encoded.pick(arena, m) else part.encoded, numbers) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooManyGroups => return base.ctx.fail(.{ .start = 0, .end = 0 }, "a join has more than 4 billion keys", .{}),
                };
                if (table.count > chains.items.len) try chains.appendNTimes(gpa, .{ .first = none, .last = none }, table.count - chains.items.len);
                for (numbers, 0..) |k, i| {
                    const row: u32 = @intCast(part.start + if (mine) |m| m[i] else i);
                    const chain = &chains.items[k];
                    if (chain.first == none) chain.first = row else r.after[chain.last] = row;
                    chain.last = row;
                }
            }
        }
    }
};

fn rowOf(chunk: Chunk, i: usize) u32 {
    return if (chunk.rows) |rows| rows[i] else @intCast(i);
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

/// `out` holds the keys, the arena of `base` the rest.
fn encode(base: *Base, out: Allocator, wanted: []const Key, comptime side: enum { left, right }, ids: []const Id, chunk: Chunk) Error!Encoded {
    const arena = base.arena.allocator();
    var ev = base.evaluator();
    var input = try base.input(ids, chunk);
    const columns = try arena.alloc(?Array, wanted.len);
    const column_types = try arena.alloc(DataType, wanted.len);
    var strict: std.ArrayList(Array) = .empty;
    for (columns, column_types, wanted) |*column, *t, key| {
        const e = @field(key, @tagName(side));
        const a = ev.evaluate(e, &input) catch |err| return base.failed(&ev, err);
        column.* = a;
        t.* = e.type;
        if (!key.null_equal and a.null_count > 0) try strict.append(arena, a);
    }
    return .{ .keys = try keys.encodeAll(out, null, columns, column_types, chunk.length), .strict = strict.items };
}

/// Looks up each row of the left side in the right one.
pub const Join = struct {
    base: Base,
    left: Operator,
    right: *Right,
    /// Whether it is the only one that uses `right`
    is_alone: bool,
    /// Right rows that found a partner, for RIGHT and FULL
    right_found: []bool = &.{},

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

    pub fn init(ctx: *Context, left: Operator, right: *Right, is_alone: bool) Join {
        return .{ .base = .init(ctx), .left = left, .right = right, .is_alone = is_alone, .of_chunk = .init(ctx.allocator()) };
    }

    pub fn close(op: *Join) void {
        op.base.ctx.allocator().free(op.right_found);
        op.of_chunk.deinit();
        op.left.close();
        if (op.is_alone) op.right.close();
    }

    fn givesPairs(op: *const Join) bool {
        return op.right.kind != .semi and op.right.kind != .anti;
    }

    pub fn next(op: *Join) Error!?Chunk {
        const right = op.right;
        if (!right.ready) try right.get();
        if (right.rows.len == 0) switch (right.kind) {
            .inner, .cross, .semi, .right => return null,
            .left, .single, .full, .anti => {},
        };
        if ((right.kind == .right or right.kind == .full) and op.right_found.len == 0) {
            op.right_found = try op.base.ctx.allocator().alloc(bool, right.rows.len);
            @memset(op.right_found, false);
        }
        while (op.rest == null) {
            try op.base.ctx.check();
            _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            if (op.chunk == null) {
                op.chunk = try op.left.next() orelse {
                    op.rest = if (right.kind == .right or right.kind == .full) 0 else right.rows.len;
                    break;
                };
                try op.start();
            }
            if (try op.pairs()) |out| return out;
            if (op.row < op.chunk.?.length) continue;
            // All pairs of this chunk are out. Now its rows by themselves.
            const chunk = op.chunk.?;
            op.chunk = null;
            const wanted = switch (right.kind) {
                .inner, .cross, .right => continue,
                .left, .single, .full, .anti => false,
                .semi => true,
            };
            var alone: std.ArrayList(u32) = try .initCapacity(op.base.arena.allocator(), chunk.length);
            for (op.left_found, 0..) |found, i| if (found == wanted) alone.appendAssumeCapacity(rowOf(chunk, i));
            if (alone.items.len == 0) continue;
            if (!op.givesPairs()) return .{ .columns = chunk.columns, .rows = alone.items, .length = alone.items.len, .order = chunk.order };
            const arena = op.base.arena.allocator();
            const a = try arena.alloc(Pick, alone.items.len);
            for (a, alone.items) |*pick, row| pick.* = .{ .row = row };
            const b = try arena.alloc(Pick, a.len);
            @memset(b, .none);
            return try op.give(chunk, a, b);
        }
        return op.restOfRight();
    }

    /// Right rows without a partner
    fn restOfRight(op: *Join) Error!?Chunk {
        const arena = op.base.arena.allocator();
        const rows = op.right.rows;
        var b: std.ArrayList(Pick) = .empty;
        while (op.rest.? < rows.len and b.items.len < op.base.ctx.batch_rows) : (op.rest.? += 1) {
            if (!op.right_found[op.rest.?]) try b.append(arena, rows[op.rest.?]);
        }
        if (b.items.len == 0) return null;
        const a = try arena.alloc(Pick, b.items.len);
        @memset(a, .none);
        return try op.give(null, a, b.items);
    }

    /// The columns of both sides at these rows. Without a left chunk all of the left is null.
    fn give(op: *Join, left: ?Chunk, a: []const Pick, b: []const Pick) Error!Chunk {
        var ev = op.base.evaluator();
        const right = op.right;
        const n = op.left.ids.len;
        const out = try op.base.arena.allocator().alloc(Array, right.out.len);
        for (out, right.out) |*o, at| {
            o.* = (if (at < n)
                ev.gather(right.left_types[at], if (left) |l| l.columns[at .. at + 1] else &.{}, a)
            else
                ev.gather(right.types[at - n], right.columns[at - n], b)) catch |err| return op.base.failed(&ev, err);
        }
        return .{ .columns = out, .length = a.len, .order = if (left) |l| l.order else 0 };
    }

    /// The next pairs of the chunk, at most a batch. Null if there are none, which
    /// is not the end: `row` says that.
    fn pairs(op: *Join) Error!?Chunk {
        const ctx = op.base.ctx;
        const right = op.right;
        const chunk = op.chunk.?;
        const arena = op.base.arena.allocator();
        // One partner says all
        if (!op.givesPairs() and right.residual == null) {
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
            try a.append(arena, .{ .row = rowOf(chunk, op.row) });
            try b.append(arena, right.rows[op.candidate]);
            try from.append(arena, @intCast(op.row));
            try to.append(arena, op.candidate);
            op.candidate = right.after[op.candidate];
        }
        if (a.items.len == 0) return null;
        if (right.residual) |residual| {
            var ev = op.base.evaluator();
            const columns = try arena.alloc(Array, right.residual_at.len);
            for (columns, right.residual_at) |*column, at| {
                const n = op.left.ids.len;
                column.* = (if (at < n) ev.gather(right.left_types[at], chunk.columns[at .. at + 1], a.items) else ev.gather(right.types[at - n], right.columns[at - n], b.items)) catch |err| return op.base.failed(&ev, err);
            }
            var input = try op.base.input(right.residual_ids, .{ .columns = columns, .length = a.items.len });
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
            if (right.kind == .single and op.left_found[row]) return ctx.fail(.{ .start = 0, .end = 0 }, "a query in place of a value gave more than one row", .{});
            op.left_found[row] = true;
        }
        if (op.right_found.len > 0) for (to.items) |row| {
            op.right_found[row] = true;
        };
        if (a.items.len == 0 or !op.givesPairs()) return null;
        return try op.give(chunk, a.items, b.items);
    }

    /// Looks up the rows of a new left chunk
    fn start(op: *Join) Error!void {
        const chunk = op.chunk.?;
        const right = op.right;
        _ = op.of_chunk.reset(.{ .retain_with_limit = 1 << 20 });
        const arena = op.of_chunk.allocator();
        op.left_found = try arena.alloc(bool, chunk.length);
        @memset(op.left_found, false);
        const starts = try arena.alloc(u32, chunk.length);
        op.starts = starts;
        op.row = 0;
        if (right.keys.len == 0) {
            @memset(starts, if (right.rows.len > 0) 0 else none);
        } else if (chunk.length > 0) {
            const scratch = op.base.arena.allocator();
            const encoded = try encode(&op.base, scratch, right.keys, .left, op.left.ids, chunk);
            const tables = try scratch.alloc(u8, chunk.length);
            keys.lookupIn(right.tables, encoded.keys, starts, tables);
            for (starts, tables, 0..) |*s, t, i| {
                s.* = if (s.* == keys.Table.missing or encoded.isNull(i)) none else right.chains[t].items[s.*].first;
            }
        }
        op.candidate = if (chunk.length > 0) starts[0] else none;
    }
};
