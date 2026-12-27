//! All kinds of joins.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const arrange = @import("arrange.zig");
const keys = @import("keys.zig");
const operators = @import("operators.zig");
const Sieve = @import("sieve.zig").Sieve;
const spill = @import("spill.zig");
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
///
/// If memory is short, both sides are divided by the hash of their keys. Each part
/// is on disk then, and is joined later as if it were all there is.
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
    node: Kind,
    left_ids: []const Id,
    /// How often the rows were divided
    depth: u32 = 0,
    /// Whether they can be. Without keys, or if all have the same, they cannot.
    can_divide: bool,
    /// The parts on disk, once `is_full` is set
    parted: Parted = undefined,
    is_full: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,
    /// Those collected so far
    row_count: std.atomic.Value(usize) = .init(0),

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
    /// How many of `node.sieves` have our keys
    sieves_filled: usize = 0,
    taken: std.atomic.Value(usize) = .init(0),

    /// What the tables and lists need for a row, besides its key: two slots or more,
    /// where the key starts, its chain, the place of the row and the one after it
    const table_bytes = 56;

    const Kind = @FieldType(plan.logical.Node, "join");
    const Chain = struct { first: u32, last: u32 };

    const Parted = struct {
        right: spill.Parts,
        left: spill.Parts,
        /// The columns of each side that are written
        right_at: []const usize,
        left_at: []const usize,
        /// Of the right side
        rows: u64 = 0,
        /// The next part to join
        taken: std.atomic.Value(usize) = .init(0),
        /// How many threads divide the left side at the moment. No part is joined
        /// before all rows are in their files.
        busy: usize = 0,
        is_broken: bool = false,
        ended: std.Io.Condition = .init,
    };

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
        const can_divide = ctx.spill != null and found.items.len > 0;
        var key_ids: std.ArrayList(Id) = .empty;
        // To divide the rows again, their keys are needed again
        if (can_divide) for (found.items) |key| try plan.logical.columnsOf(arena, key.right, &key_ids);
        for (is_kept, left_ids.len..) |*k, i| k.* = std.mem.indexOfScalar(usize, out, i) != null or std.mem.indexOfScalar(usize, at, i) != null or std.mem.indexOfScalar(Id, key_ids.items, all[i]) != null;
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
            .node = node,
            .left_ids = left_ids,
            .can_divide = can_divide,
            .collectors = collectors,
            .contexts = contexts,
            .tables = tables,
            .chains = chains,
        };
    }

    pub fn close(r: *Right) void {
        const gpa = r.ctx.allocator();
        for (r.node.sieves[0..r.sieves_filled]) |s| sieveOf(s).empty(gpa);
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
        if (r.is_full.load(.monotonic)) {
            r.parted.right.close();
            r.parted.left.close();
            gpa.free(r.parted.right_at);
            gpa.free(r.parted.left_at);
        }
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
        if (r.is_full.load(.monotonic)) {
            // Some had ended before
            try r.run(count, putAside);
            for (r.parted.right.files) |f| r.parted.rows += f.rows;
            r.ready = true;
            return;
        }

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
        // Of a part, the left side was read already
        if (r.depth == 0) try r.fillSieves();
        r.ready = true;
    }

    fn sieveOf(s: plan.logical.Node.Sieve) *Sieve {
        return @ptrCast(@alignCast(s.keys));
    }

    fn fillSieves(r: *Right) Error!void {
        // Keys of different lengths have no place for a column
        for (r.keys) |key| if (keys.fixedSize(key.left.type) == null) return;
        for (r.node.sieves) |s| {
            var at: usize = 0;
            for (r.keys) |key| {
                if (key.left.kind == .column and key.left.kind.column.id == s.column.id) break;
                at += 1 + keys.fixedSize(key.left.type).?;
            } else return;
            if (!try sieveOf(s).fill(r.ctx.allocator(), r.tables, s.column.type, at)) return;
            r.sieves_filled += 1;
        }
    }

    /// Takes in the rows of one input
    fn collect(r: *Right, i: usize) Error!void {
        const c = &r.collectors[i];
        const ctx = c.base.ctx;
        const kept = c.kept.allocator();
        while (try r.inputs[i].next()) |chunk| {
            try ctx.check();
            if (chunk.length == 0) continue;
            _ = c.base.arena.reset(ctx.retained());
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
            const held = c.kept.queryCapacity() + c.early.queryCapacity();
            if (r.is_full.load(.acquire)) {
                if (held > ctx.memoryPart(32)) try r.putAside(i);
            } else if (r.can_divide) {
                const rows = r.row_count.fetchAdd(chunk.length, .monotonic) + chunk.length;
                // Below the first level each thread joins a part of its own
                const at_once = if (r.depth == 0) 1 else (ctx.whole orelse ctx).threads;
                const more = rows * table_bytes + c.early.queryCapacity() * r.inputs.len;
                if (ctx.willBeCrowded(held * r.inputs.len, more, at_once)) try r.toDisk(ctx);
            }
        }
    }

    /// From now on, all rows go to disk.
    fn toDisk(r: *Right, ctx: *Context) Error!void {
        const io = ctx.spill.?.io;
        const gpa = r.ctx.allocator();
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        if (r.is_full.load(.monotonic)) return;
        const right_at = try placesOf(gpa, r.is_kept);
        errdefer gpa.free(right_at);
        const left_at = try r.leftPlaces(gpa);
        errdefer gpa.free(left_at);
        const count = @max(16, r.tables.len);
        var right: spill.Parts = try .init(ctx, count);
        errdefer right.close();
        var left: spill.Parts = try .init(ctx, count);
        // Whoever made them may be gone before they are closed.
        right.ctx = r.ctx;
        left.ctx = r.ctx;
        r.parted = .{ .right = right, .left = left, .right_at = right_at, .left_at = left_at };
        r.is_full.store(true, .release);
    }

    /// The columns of the left side that are needed again
    fn leftPlaces(r: *const Right, gpa: Allocator) Allocator.Error![]const usize {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var ids: std.ArrayList(Id) = .empty;
        for (r.keys) |key| try plan.logical.columnsOf(arena, key.left, &ids);
        const is_needed = try arena.alloc(bool, r.left_ids.len);
        for (is_needed, r.left_ids, 0..) |*needed, id, i| {
            needed.* = r.kind == .semi or r.kind == .anti or std.mem.indexOfScalar(usize, r.out, i) != null or
                std.mem.indexOfScalar(usize, r.residual_at, i) != null or std.mem.indexOfScalar(Id, ids.items, id) != null;
        }
        return placesOf(gpa, is_needed);
    }

    /// Writes the rows that a thread has.
    fn putAside(r: *Right, i: usize) Error!void {
        const c = &r.collectors[i];
        const ctx = c.base.ctx;
        if (c.parts.items.len == 0) return;
        try ctx.check();
        _ = c.base.arena.reset(ctx.retained());
        const arena = c.base.arena.allocator();
        const pieces = try arena.alloc(spill.Parts.Piece, c.parts.items.len);
        for (pieces, c.parts.items) |*piece, part| {
            const has_key = try arena.alloc(bool, part.length);
            @memset(has_key, part.rows == null);
            if (part.rows) |rows| for (rows) |row| {
                has_key[row] = true;
            };
            piece.* = .{ .columns = try some(Array, arena, part.columns, r.parted.right_at), .part_of = try r.partsOf(arena, part.encoded, has_key) };
        }
        try r.parted.right.writeAll(ctx, arena, try some(DataType, arena, r.types, r.parted.right_at), pieces, 0);
        c.parts.clearRetainingCapacity();
        _ = c.kept.reset(ctx.retained());
        _ = c.early.reset(ctx.retained());
    }

    /// The file of each row
    fn partsOf(r: *const Right, arena: Allocator, encoded: keys.Encoded, has_key: []const bool) Allocator.Error![]const u8 {
        const out = try arena.alloc(u8, has_key.len);
        const count = r.parted.right.files.len;
        // Rows whose key is null find nobody, so any file will do. In one they
        // could be too many.
        for (out, has_key, 0..) |*p, has, k| p.* = if (has) keys.partOf(encoded.get(k), r.depth, count) else @intCast(k % count);
        return out;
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
                _ = base.arena.reset(base.ctx.retained());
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

fn some(comptime T: type, arena: Allocator, all: []const T, places: []const usize) Allocator.Error![]const T {
    const out = try arena.alloc(T, places.len);
    for (out, places) |*to, at| to.* = all[at];
    return out;
}

/// Where it is true
fn placesOf(gpa: Allocator, which: []const bool) Allocator.Error![]const usize {
    const out = try gpa.alloc(usize, std.mem.count(bool, which, &.{true}));
    var n: usize = 0;
    for (which, 0..) |is, i| if (is) {
        out[n] = i;
        n += 1;
    };
    return out;
}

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

    // If the sides are on disk:
    /// The left one is
    is_divided: bool = false,
    /// Joins one part. It lives in `of_part`.
    inner: ?Operator = null,
    of_part: std.heap.ArenaAllocator,
    part: usize = 0,

    pub fn init(ctx: *Context, left: Operator, right: *Right, is_alone: bool) Join {
        return .{ .base = .init(ctx), .left = left, .right = right, .is_alone = is_alone, .of_chunk = .init(ctx.allocator()), .of_part = .init(ctx.allocator()) };
    }

    pub fn close(op: *Join) void {
        op.base.ctx.allocator().free(op.right_found);
        op.of_chunk.deinit();
        if (op.inner) |inner| inner.close();
        op.of_part.deinit();
        op.left.close();
        if (op.is_alone) op.right.close();
    }

    fn givesPairs(op: *const Join) bool {
        return op.right.kind != .semi and op.right.kind != .anti;
    }

    pub fn next(op: *Join) Error!?Chunk {
        const right = op.right;
        if (!right.ready) try right.get();
        if (right.is_full.load(.monotonic)) return op.nextPart();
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
            _ = op.base.arena.reset(op.base.ctx.retained());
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

    /// Joins one part after the other.
    fn nextPart(op: *Join) Error!?Chunk {
        const ctx = op.base.ctx;
        const parted = &op.right.parted;
        if (!op.is_divided) try op.divide();
        while (true) {
            if (op.inner) |inner| {
                if (try inner.next()) |found| {
                    var chunk = found;
                    chunk.order = op.part;
                    return chunk;
                }
                op.inner = null;
                inner.close();
            }
            op.part = parted.taken.fetchAdd(1, .monotonic);
            if (op.part >= parted.right.files.len) return null;
            ctx.order = op.part;
            const has_left = parted.left.files[op.part].rows > 0;
            const has_right = parted.right.files[op.part].rows > 0;
            if (switch (op.right.kind) {
                .inner, .cross, .semi => has_left and has_right,
                .left, .single, .anti => has_left,
                .right => has_right,
                .full => has_left or has_right,
            }) try op.open(op.part);
        }
    }

    /// Writes the left rows of this thread, and waits for the others. Whoever
    /// comes later finds no rows left.
    fn divide(op: *Join) Error!void {
        const ctx = op.base.ctx;
        const right = op.right;
        const parted = &right.parted;
        const io = ctx.spill.?.io;
        {
            right.lock.lockUncancelable(io);
            defer right.lock.unlock(io);
            parted.busy += 1;
        }
        const result = op.divideRows();
        op.is_divided = true;
        right.lock.lockUncancelable(io);
        defer right.lock.unlock(io);
        parted.busy -= 1;
        if (std.meta.isError(result)) parted.is_broken = true;
        if (parted.busy == 0 or parted.is_broken) parted.ended.broadcast(io);
        try result;
        // The others give no rows meanwhile, so they wait for nobody. If one is
        // cancelled it says so here.
        while (parted.busy > 0 and !parted.is_broken) parted.ended.waitUncancelable(io, &right.lock);
        if (parted.is_broken) return error.Canceled;
    }

    fn divideRows(op: *Join) Error!void {
        const ctx = op.base.ctx;
        const right = op.right;
        const places = right.parted.left_at;
        const column_types = try some(DataType, op.of_part.allocator(), right.left_types, places);
        // The rows that are not written yet
        const kept = op.of_chunk.allocator();
        var pieces: std.ArrayList(spill.Parts.Piece) = .empty;
        defer pieces.deinit(ctx.allocator());
        while (true) {
            const next_one = try op.left.next();
            if (pieces.items.len > 0 and (next_one == null or op.of_chunk.queryCapacity() > ctx.memoryPart(32))) {
                _ = op.base.arena.reset(ctx.retained());
                try right.parted.left.writeAll(ctx, op.base.arena.allocator(), column_types, pieces.items, 0);
                pieces.clearRetainingCapacity();
                _ = op.of_chunk.reset(ctx.retained());
            }
            const chunk = next_one orelse break;
            try ctx.check();
            if (chunk.length == 0) continue;
            _ = op.base.arena.reset(ctx.retained());
            const arena = op.base.arena.allocator();
            const encoded = try encode(&op.base, arena, right.keys, .left, op.left.ids, chunk);
            const has_key = try arena.alloc(bool, chunk.length);
            for (has_key, 0..) |*has, i| has.* = !encoded.isNull(i);
            const picks = try arena.alloc(Pick, chunk.length);
            for (picks, 0..) |*p, i| p.* = .{ .row = rowOf(chunk, i) };
            const columns = try kept.alloc(Array, places.len);
            for (columns, column_types, places) |*column, t, at| {
                column.* = columnar.copy(kept, t, &.{chunk.columns[at]}, picks) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ValueTooLong => return ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
                };
            }
            try pieces.append(ctx.allocator(), .{ .columns = columns, .part_of = try right.partsOf(kept, encoded.keys, has_key) });
        }
    }

    /// A join of one part, with nothing but its files
    fn open(op: *Join, part: usize) Error!void {
        const ctx = op.base.ctx;
        const right = op.right;
        const parted = &right.parted;
        _ = op.of_part.reset(.free_all);
        const arena = op.of_part.allocator();
        const rows = parted.right.files[part].rows;

        const left = try reader(ctx, arena, &parted.left, part, right.left_ids, right.left_types, parted.left_at);
        errdefer left.close();
        const inputs = try arena.alloc(Operator, 1);
        inputs[0] = try reader(ctx, arena, &parted.right, part, right.inputs[0].ids, right.types, parted.right_at);
        errdefer inputs[0].close();
        const contexts = try arena.dupe(*Context, &.{ctx});
        const small = try arena.create(Right);
        small.* = try .init(ctx, contexts, arena, left.ids, inputs, &.{&one_order}, right.node, try some(DataType, arena, right.left_types, parted.left_at), try some(DataType, arena, right.types, parted.right_at));
        small.depth = right.depth + 1;
        // Nearly all have the same key: dividing them brings nothing.
        if (rows > parted.rows - parted.rows / 10) small.can_divide = false;
        const self = try arena.create(Join);
        self.* = .init(ctx, left, small, true);
        op.inner = .of(Join, self, &.{});
    }

    const one_order: u64 = 1;

    fn reader(ctx: *Context, arena: Allocator, parts: *spill.Parts, part: usize, ids: []const Id, column_types: []const DataType, places: []const usize) Allocator.Error!Operator {
        const self = try arena.create(spill.FileReader);
        const some_types = try some(DataType, arena, column_types, places);
        self.* = .{ .base = .init(ctx), .file = parts.take(part), .column_types = some_types };
        return .of(spill.FileReader, self, try some(Id, arena, ids, places));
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
        // Room for a batch, or for a pair of each row if that is less. It grows.
        const room = @min(max, chunk.length - op.row);
        var a = try listOf(Pick, arena, room);
        var b = try listOf(Pick, arena, room);
        var from = try listOf(u32, arena, room);
        var to = try listOf(u32, arena, room);
        while (op.row < chunk.length and a.items.len < max) {
            // One partner is enough
            if (op.candidate == none or (!op.givesPairs() and op.left_found[op.row])) {
                op.row += 1;
                op.candidate = if (op.row < chunk.length) op.starts[op.row] else none;
                continue;
            }
            if (a.items.len == a.capacity) {
                const more = @min(max, a.capacity * 2);
                a = try longer(Pick, arena, a, more);
                b = try longer(Pick, arena, b, more);
                from = try longer(u32, arena, from, more);
                to = try longer(u32, arena, to, more);
            }
            a.appendAssumeCapacity(.{ .row = rowOf(chunk, op.row) });
            b.appendAssumeCapacity(right.rows[op.candidate]);
            from.appendAssumeCapacity(@intCast(op.row));
            to.appendAssumeCapacity(op.candidate);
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

    fn listOf(comptime T: type, arena: Allocator, room: usize) Allocator.Error!std.ArrayList(T) {
        return .initBuffer(try columnar.allocUnfilled(arena, T, null, room));
    }

    fn longer(comptime T: type, arena: Allocator, list: std.ArrayList(T), room: usize) Allocator.Error!std.ArrayList(T) {
        var out = try listOf(T, arena, room);
        out.appendSliceAssumeCapacity(list.items);
        return out;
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
