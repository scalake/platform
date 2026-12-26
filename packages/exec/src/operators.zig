//! Runs plans. Each operator pulls chunks from the ones below it.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const sql = @import("sql");
const plan = @import("plan");
const optimize = @import("optimize.zig");
const eval = @import("eval.zig");
const arrange = @import("arrange.zig");
const group = @import("group.zig");
const join = @import("join.zig");
const sets = @import("sets.zig");
const shared = @import("shared.zig");
const sort = @import("sort.zig");
const unnest = @import("unnest.zig");
const window = @import("window.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Expr = plan.logical.Expr;
const Id = plan.logical.Id;
const Node = plan.logical.Node;

/// Failed: `Context.fault` says why.
pub const Error = eval.Error || error{Canceled};

/// What all operators of a query share. It must not move while the query runs.
pub const Context = struct {
    gpa: Allocator,
    zone: types.Zone = .utc,
    /// When the query started, in microseconds since 1970
    now: i64 = 0,
    /// Rows a chunk has at most
    batch_rows: usize = 8192,
    /// Set by another thread to end the query. It is looked at before each chunk.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Rows that came from tables so far. Another thread may look at it.
    rows_read: std.atomic.Value(u64) = .init(0),
    /// Without it a plan runs as it was written. For tests, as that can take ages.
    optimize: bool = true,
    fault: ?sql.Error = null,
    messages: std.heap.ArenaAllocator,
    /// Bytes that the query may hold at a time
    memory_limit: usize = std.math.maxInt(usize),
    memory_used: std.atomic.Value(usize) = .init(0),
    /// Whether the limit was the reason for `error.OutOfMemory`
    over_limit: std.atomic.Value(bool) = .init(false),
    /// While operators are built: the rows of each `with` around them
    shared: shared.Map = .empty,

    pub fn init(gpa: Allocator) Context {
        return .{ .gpa = gpa, .messages = .init(gpa) };
    }

    /// For all that a query holds. It counts, and keeps to the limit.
    pub fn allocator(ctx: *Context) Allocator {
        return .{ .ptr = ctx, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn take(ctx: *Context, bytes: usize) bool {
        const before = ctx.memory_used.fetchAdd(bytes, .monotonic);
        if (bytes <= ctx.memory_limit and before <= ctx.memory_limit - bytes) return true;
        _ = ctx.memory_used.fetchSub(bytes, .monotonic);
        ctx.over_limit.store(true, .monotonic);
        return false;
    }
    fn give(ctx: *Context, bytes: usize) void {
        _ = ctx.memory_used.fetchSub(bytes, .monotonic);
    }
    fn alloc(context: *anyopaque, length: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const ctx: *Context = @ptrCast(@alignCast(context));
        if (!ctx.take(length)) return null;
        return ctx.gpa.rawAlloc(length, alignment, ra) orelse {
            ctx.give(length);
            return null;
        };
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, ra: usize) bool {
        const ctx: *Context = @ptrCast(@alignCast(context));
        const more = length -| memory.len;
        if (!ctx.take(more)) return false;
        const done = ctx.gpa.rawResize(memory, alignment, length, ra);
        ctx.give(if (done) memory.len -| length else more);
        return done;
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, ra: usize) ?[*]u8 {
        const ctx: *Context = @ptrCast(@alignCast(context));
        const more = length -| memory.len;
        if (!ctx.take(more)) return null;
        const moved = ctx.gpa.rawRemap(memory, alignment, length, ra);
        ctx.give(if (moved != null) memory.len -| length else more);
        return moved;
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const ctx: *Context = @ptrCast(@alignCast(context));
        ctx.gpa.rawFree(memory, alignment, ra);
        ctx.give(memory.len);
    }

    /// Says why there is no memory, if it was the limit
    fn explain(ctx: *Context, err: Error) Error {
        if (err != error.OutOfMemory or !ctx.over_limit.load(.monotonic)) return err;
        return ctx.fail(.{ .start = 0, .end = 0 }, "the query needs more memory than its limit of {Bi:.1}", .{ctx.memory_limit});
    }

    pub fn deinit(ctx: *Context) void {
        ctx.messages.deinit();
    }

    pub fn fail(ctx: *Context, span: sql.Span, comptime format: []const u8, args: anytype) Error {
        ctx.fault = .{ .span = span, .message = try std.fmt.allocPrint(ctx.messages.allocator(), format, args) };
        return error.Failed;
    }

    pub fn check(ctx: *const Context) error{Canceled}!void {
        if (ctx.cancel) |flag| if (flag.load(.monotonic)) return error.Canceled;
    }
};

/// Where the rows of a table come from. `Table.source` points to one.
pub const Source = struct {
    context: *const anyopaque,
    /// The reader gives the columns at these positions of the table, in this order.
    open: *const fn (context: *const anyopaque, ctx: *Context, positions: []const usize) Error!Reader,
};

pub const Reader = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// At most `max_rows`. Null at the end. Valid until the next call.
        next: *const fn (context: *anyopaque, ctx: *Context, max_rows: usize) Error!?Rows,
        close: *const fn (context: *anyopaque) void,
    };
    pub const Rows = struct { columns: []const Array, length: usize };
};

/// Rows of a few columns. Valid until its operator is asked for the next.
pub const Chunk = struct {
    columns: []const Array,
    /// Which rows of the columns count. All if null.
    rows: ?[]const u32 = null,
    /// How many count
    length: usize,
};

pub const Operator = struct {
    ids: []const Id,
    context: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        next: *const fn (context: *anyopaque) Error!?Chunk,
        close: *const fn (context: *anyopaque) void,
    };

    pub fn next(op: Operator) Error!?Chunk {
        return op.vtable.next(op.context);
    }
    pub fn close(op: Operator) void {
        op.vtable.close(op.context);
    }

    pub fn of(comptime T: type, self: *T, ids: []const Id) Operator {
        return .{ .ids = ids, .context = self, .vtable = &.{
            .next = struct {
                fn f(context: *anyopaque) Error!?Chunk {
                    const op: *T = @ptrCast(@alignCast(context));
                    try op.base.ctx.check();
                    _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
                    return op.next();
                }
            }.f,
            .close = struct {
                fn f(context: *anyopaque) void {
                    const op: *T = @ptrCast(@alignCast(context));
                    op.close();
                    op.base.arena.deinit();
                }
            }.f,
        } };
    }
};

/// What every operator has. The arena lives from one chunk to the next.
pub const Base = struct {
    ctx: *Context,
    arena: std.heap.ArenaAllocator,

    pub fn init(ctx: *Context) Base {
        return .{ .ctx = ctx, .arena = .init(ctx.allocator()) };
    }

    pub fn evaluator(base: *Base) eval.Evaluator {
        return .{ .arena = base.arena.allocator(), .zone = base.ctx.zone, .now = base.ctx.now };
    }

    /// Keeps the message of an evaluator when its memory goes
    pub fn failed(base: *Base, ev: *const eval.Evaluator, err: eval.Error) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return base.ctx.fail(ev.fault.?.span, "{s}", .{ev.fault.?.message});
    }

    pub fn input(base: *Base, ids: []const Id, chunk: Chunk) Allocator.Error!eval.Input {
        const taken = try base.arena.allocator().alloc(?Array, ids.len);
        @memset(taken, null);
        return .{ .ids = ids, .columns = chunk.columns, .length = chunk.length, .rows = chunk.rows, .taken = taken };
    }
};

/// A running query
pub const Query = struct {
    /// Holds the operators
    arena: std.heap.ArenaAllocator,
    ctx: *Context,
    root: Operator,
    /// Where each column of the result is in a chunk
    order: []const usize,
    /// After an error or the end there is nothing more
    done: bool = false,

    /// `p` must live as long as the query.
    pub fn open(ctx: *Context, p: plan.Plan) Error!Query {
        return openInner(ctx, p) catch |err| ctx.explain(err);
    }

    fn openInner(ctx: *Context, p: plan.Plan) Error!Query {
        var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator());
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const order = try arena.alloc(usize, p.columns.len);
        ctx.shared = .empty;
        defer ctx.shared = .empty;
        const flat = if (ctx.optimize) try optimize.optimize(ctx, arena, p) else try unnest.unnest(ctx, arena, p);
        const root = try build(ctx, arena, flat.root);
        for (order, p.columns) |*at, column| at.* = std.mem.indexOfScalar(Id, root.ids, column.id).?;
        return .{ .arena = arena_state, .ctx = ctx, .root = root, .order = order };
    }

    pub fn close(q: *Query) void {
        q.root.close();
        q.arena.deinit();
    }

    /// Never empty. Null at the end.
    pub fn next(q: *Query) Error!?Chunk {
        while (!q.done) {
            errdefer q.done = true;
            const found = q.root.next() catch |err| return q.ctx.explain(err);
            const chunk = found orelse {
                q.done = true;
                break;
            };
            if (chunk.length > 0) return chunk;
        }
        return null;
    }

    /// The next rows of the result as a batch of their own. The caller releases
    /// it.
    pub fn nextBatch(q: *Query, columns: []const plan.logical.Column) Error!?*columnar.Batch {
        const chunk = try q.next() orelse return null;
        const batch: *columnar.Batch = try .create(q.ctx.gpa);
        errdefer batch.release();
        const arena = batch.allocator();
        const picks = try arena.alloc(columnar.Pick, chunk.length);
        for (picks, 0..) |*pick, i| pick.* = .{ .row = if (chunk.rows) |rows| rows[i] else @intCast(i) };
        const fields = try arena.alloc(columnar.Field, columns.len);
        const arrays = try arena.alloc(Array, columns.len);
        for (fields, arrays, columns, q.order) |*field, *array, column, at| {
            field.* = .{ .name = column.name, .type = column.type, .nullable = column.nullable };
            array.* = columnar.copy(arena, column.type, &.{chunk.columns[at]}, picks) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ValueTooLong => return q.ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
            };
        }
        batch.finish(fields, arrays, chunk.length) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return q.ctx.fail(.{ .start = 0, .end = 0 }, "a source broke its promise about a column: {s}", .{@errorName(err)}),
        };
        return batch;
    }
};

fn idsOf(arena: Allocator, columns: []const plan.logical.Column) Allocator.Error![]Id {
    const ids = try arena.alloc(Id, columns.len);
    for (ids, columns) |*id, column| id.* = column.id;
    return ids;
}

pub fn places(arena: Allocator, ids: []const Id, columns: []const plan.logical.Column) Allocator.Error![]const usize {
    const out = try arena.alloc(usize, columns.len);
    for (out, columns) |*at, column| at.* = std.mem.indexOfScalar(Id, ids, column.id).?;
    return out;
}

fn typesOf(arena: Allocator, node: *const Node, ids: []const Id) Allocator.Error![]const types.DataType {
    const columns = try arrange.columns(arena, node);
    const out = try arena.alloc(types.DataType, ids.len);
    for (out, ids) |*t, id| t.* = for (columns) |column| {
        if (column.id == id) break column.type;
    } else unreachable;
    return out;
}

pub fn build(ctx: *Context, arena: Allocator, node: *const Node) Error!Operator {
    return buildFirst(ctx, arena, node, null);
}

/// `keep`: only so many of the first rows are needed. A sort can use that.
fn buildFirst(ctx: *Context, arena: Allocator, node: *const Node, keep: ?usize) Error!Operator {
    switch (node.*) {
        .one => {
            const self = try arena.create(Values);
            self.* = .{ .base = .init(ctx), .rows = &.{&.{}}, .types = &.{} };
            return .of(Values, self, &.{});
        },
        .values => |v| {
            const column_types = try arena.alloc(types.DataType, v.columns.len);
            for (column_types, v.columns) |*t, column| t.* = column.type;
            const self = try arena.create(Values);
            self.* = .{ .base = .init(ctx), .rows = v.rows, .types = column_types };
            return .of(Values, self, try idsOf(arena, v.columns));
        },
        .scan => |s| {
            const source: *const Source = @ptrCast(@alignCast(s.source orelse
                return ctx.fail(.{ .start = 0, .end = 0 }, "the table {s} has no rows to read", .{s.table})));
            const self = try arena.create(Scan);
            const ids = try idsOf(arena, s.columns);
            self.* = .{ .base = .init(ctx), .reader = try source.open(source.context, ctx, s.positions) };
            return .of(Scan, self, ids);
        },
        .filter => |f| {
            const self = try arena.create(Filter);
            const conditions = if (f.predicate.kind == .@"and") f.predicate.kind.@"and" else try arena.dupe(Expr, &.{f.predicate});
            self.* = .{ .base = .init(ctx), .input = try build(ctx, arena, f.input), .conditions = conditions };
            return .of(Filter, self, self.input.ids);
        },
        .project => |p| {
            const ids = try arena.alloc(Id, p.items.len);
            for (ids, p.items) |*id, item| id.* = item.column.id;
            const self = try arena.create(Project);
            self.* = .{ .base = .init(ctx), .input = try buildFirst(ctx, arena, p.input, keep), .items = p.items };
            return .of(Project, self, ids);
        },
        .limit => |l| {
            const needed: ?usize = if (l.limit) |n| std.math.cast(usize, n +| l.offset) else null;
            const self = try arena.create(Limit);
            self.* = .{ .base = .init(ctx), .input = try buildFirst(ctx, arena, l.input, needed), .skip = l.offset, .left = l.limit };
            return .of(Limit, self, self.input.ids);
        },
        .aggregate => |a| {
            const ids = try arena.alloc(Id, a.keys.len + a.calls.len);
            for (ids[0..a.keys.len], a.keys) |*id, key| id.* = key.column.id;
            for (ids[a.keys.len..], a.calls) |*id, call| id.* = call.column.id;
            const self = try arena.create(group.Group);
            const input = try build(ctx, arena, a.input);
            errdefer input.close();
            self.* = try .init(ctx, arena, input, a);
            return .of(group.Group, self, ids);
        },
        .distinct => |d| {
            const self = try arena.create(group.Distinct);
            const input = try build(ctx, arena, d.input);
            errdefer input.close();
            self.* = try .init(ctx, arena, input, d);
            return .of(group.Distinct, self, input.ids);
        },
        .join => |j| {
            const self = try arena.create(join.Join);
            const left = try build(ctx, arena, j.left);
            errdefer left.close();
            const right = try build(ctx, arena, j.right);
            errdefer right.close();
            self.* = try .init(ctx, arena, left, right, j, try typesOf(arena, j.left, left.ids), try typesOf(arena, j.right, right.ids));
            const ids = if (self.kind == .semi or self.kind == .anti) left.ids else blk: {
                const ids = try arena.alloc(Id, self.out.len);
                for (ids, self.out) |*id, at| id.* = if (at < left.ids.len) left.ids[at] else right.ids[at - left.ids.len];
                break :blk ids;
            };
            return .of(join.Join, self, ids);
        },
        .sort => |s| {
            const self = try arena.create(sort.Sort);
            const input = try build(ctx, arena, s.input);
            errdefer input.close();
            self.* = try .init(ctx, arena, input, s.by, try typesOf(arena, s.input, input.ids), keep);
            return .of(sort.Sort, self, input.ids);
        },
        .set => |s| {
            const inputs = try arena.alloc(sets.Input, s.inputs.len);
            var opened: usize = 0;
            errdefer for (inputs[0..opened]) |i| i.operator.close();
            for (inputs, s.inputs) |*input, from| {
                const at = try arena.alloc(usize, from.columns.len);
                input.* = .{ .operator = try build(ctx, arena, from.node), .at = at };
                opened += 1;
                for (at, from.columns) |*a, column| a.* = std.mem.indexOfScalar(Id, input.operator.ids, column.id).?;
            }
            const ids = try idsOf(arena, s.columns);
            if (s.op == .@"union") {
                const self = try arena.create(sets.Union);
                self.* = .{ .base = .init(ctx), .inputs = inputs };
                if (s.all) return .of(sets.Union, self, ids);
                const distinct = try arena.create(group.Distinct);
                distinct.* = try .init(ctx, arena, .of(sets.Union, self, ids), .{ .input = node, .on = &.{}, .columns = s.columns });
                return .of(group.Distinct, distinct, ids);
            }
            const column_types = try arena.alloc(types.DataType, s.columns.len);
            for (column_types, s.columns) |*t, column| t.* = column.type;
            const self = try arena.create(sets.Compare);
            self.* = .{ .base = .init(ctx), .inputs = inputs, .types = column_types, .is_except = s.op == .except, .all = s.all, .table = .{ .gpa = ctx.allocator() } };
            return .of(sets.Compare, self, ids);
        },
        .window => |w| {
            const self = try arena.create(window.Window);
            const input = try build(ctx, arena, w.input);
            errdefer input.close();
            const ids = try arena.alloc(Id, input.ids.len + w.calls.len);
            @memcpy(ids[0..input.ids.len], input.ids);
            for (ids[input.ids.len..], w.calls) |*id, call| id.* = call.column.id;
            self.* = try .init(ctx, arena, input, w.calls, try typesOf(arena, w.input, input.ids));
            return .of(window.Window, self, ids);
        },
        .with => |w| {
            const rows = try arena.create(shared.Shared);
            const from = try build(ctx, arena, w.plan);
            rows.* = shared.Shared.init(ctx, arena, .{ .operator = from, .at = &.{} }, w.columns) catch |err| {
                from.close();
                return err;
            };
            errdefer rows.close();
            rows.input.?.at = try places(arena, from.ids, w.columns);
            try ctx.shared.put(arena, w.index, rows);
            const self = try arena.create(shared.With);
            self.* = .{ .base = .init(ctx), .shared = rows, .input = try buildFirst(ctx, arena, w.input, keep) };
            return .of(shared.With, self, self.input.ids);
        },
        .cte => |c| {
            const self = try arena.create(shared.Reader);
            const rows = ctx.shared.get(c.index).?;
            const ids = try idsOf(arena, c.columns);
            rows.readers += 1;
            self.* = .{ .base = .init(ctx), .shared = rows };
            return .of(shared.Reader, self, ids);
        },
        .recursive => |r| {
            const self = try arena.create(shared.Recursive);
            const first = try build(ctx, arena, r.first.node);
            errdefer first.close();
            const ids = try idsOf(arena, r.columns);
            self.* = try .init(ctx, arena, .{ .operator = first, .at = try places(arena, first.ids, r.first.columns) }, r);
            return .of(shared.Recursive, self, ids);
        },
    }
}

const Scan = struct {
    base: Base,
    reader: Reader,

    fn next(op: *Scan) Error!?Chunk {
        const rows = try op.reader.vtable.next(op.reader.context, op.base.ctx, op.base.ctx.batch_rows) orelse return null;
        _ = op.base.ctx.rows_read.fetchAdd(rows.length, .monotonic);
        return .{ .columns = rows.columns, .length = rows.length };
    }
    fn close(op: *Scan) void {
        op.reader.vtable.close(op.reader.context);
    }
};

const Values = struct {
    base: Base,
    rows: []const []const Expr,
    types: []const types.DataType,
    at: usize = 0,

    fn next(op: *Values) Error!?Chunk {
        const rows = op.rows[op.at..][0..@min(op.rows.len - op.at, op.base.ctx.batch_rows)];
        if (rows.len == 0) return null;
        op.at += rows.len;
        const arena = op.base.arena.allocator();
        const columns = try arena.alloc(Array, op.types.len);
        const parts = try arena.alloc(Array, rows.len);
        const picks = try arena.alloc(columnar.Pick, rows.len);
        for (picks, 0..) |*pick, i| pick.* = .{ .part = @intCast(i), .row = 0 };
        var ev = op.base.evaluator();
        for (columns, op.types, 0..) |*column, t, k| {
            for (parts, rows) |*part, row| {
                var input: eval.Input = .{ .ids = &.{}, .columns = &.{}, .length = 1 };
                part.* = ev.evaluate(row[k], &input) catch |err| return op.base.failed(&ev, err);
            }
            column.* = ev.gather(t, parts, picks) catch |err| return op.base.failed(&ev, err);
        }
        return .{ .columns = columns, .length = rows.len };
    }
    fn close(_: *Values) void {}
};

const Filter = struct {
    base: Base,
    input: Operator,
    /// Each is asked only about the rows for which those before it are true.
    conditions: []const Expr,

    fn next(op: *Filter) Error!?Chunk {
        while (try op.input.next()) |from| {
            var chunk = from;
            for (op.conditions) |condition| {
                if (chunk.length == 0) break;
                var ev = op.base.evaluator();
                var input = try op.base.input(op.input.ids, chunk);
                const chosen = ev.select(condition, &input) catch |err| return op.base.failed(&ev, err);
                if (chosen.len == chunk.length) continue;
                if (chunk.rows) |rows| for (chosen) |*c| {
                    c.* = rows[c.*];
                };
                chunk.rows = chosen;
                chunk.length = chosen.len;
            }
            if (chunk.length > 0) return chunk;
            try op.base.ctx.check();
            _ = op.base.arena.reset(.retain_capacity);
        }
        return null;
    }
    fn close(op: *Filter) void {
        op.input.close();
    }
};

const Project = struct {
    base: Base,
    input: Operator,
    items: []const plan.logical.Named,

    fn next(op: *Project) Error!?Chunk {
        const chunk = try op.input.next() orelse return null;
        const columns = try op.base.arena.allocator().alloc(Array, op.items.len);
        var ev = op.base.evaluator();
        var input = try op.base.input(op.input.ids, chunk);
        for (columns, op.items) |*column, item| {
            column.* = ev.evaluate(item.expr, &input) catch |err| return op.base.failed(&ev, err);
        }
        return .{ .columns = columns, .length = chunk.length };
    }
    fn close(op: *Project) void {
        op.input.close();
    }
};

const Limit = struct {
    base: Base,
    input: Operator,
    skip: u64,
    /// Null for all
    left: ?u64,

    fn next(op: *Limit) Error!?Chunk {
        while (true) {
            // Not one chunk more than needed
            if (op.left == 0) return null;
            const chunk = try op.input.next() orelse return null;
            const start: usize = @intCast(@min(op.skip, chunk.length));
            op.skip -= start;
            const count: usize = @intCast(@min(op.left orelse std.math.maxInt(u64), chunk.length - start));
            if (op.left) |*left| left.* -= count;
            if (count == 0) continue;
            if (count == chunk.length) return chunk;
            if (chunk.rows) |rows| return .{ .columns = chunk.columns, .rows = rows[start..][0..count], .length = count };
            const columns = try op.base.arena.allocator().alloc(Array, chunk.columns.len);
            for (columns, chunk.columns) |*out, column| out.* = column.slice(start, count);
            return .{ .columns = columns, .length = count };
        }
    }
    fn close(op: *Limit) void {
        op.input.close();
    }
};

// Tests

/// Counts what is asked of it
const Numbers = struct {
    batches: usize,
    size: usize,
    opened: usize = 0,
    closed: usize = 0,
    pulls: usize = 0,
    fail_at: ?usize = null,
    cancel_at: ?usize = null,
    flag: std.atomic.Value(bool) = .init(false),
    arena: std.heap.ArenaAllocator,
    array: [1]Array = undefined,

    fn source(self: *Numbers) Source {
        return .{ .context = self, .open = open };
    }
    fn open(context: *const anyopaque, _: *Context, _: []const usize) Error!Reader {
        const self: *Numbers = @ptrCast(@alignCast(@constCast(context)));
        self.opened += 1;
        return .{ .context = self, .vtable = &.{ .next = next, .close = close } };
    }
    fn next(context: *anyopaque, ctx: *Context, max: usize) Error!?Reader.Rows {
        const self: *Numbers = @ptrCast(@alignCast(context));
        if (self.pulls == self.batches) return null;
        if (self.fail_at == self.pulls) return ctx.fail(.{ .start = 0, .end = 0 }, "broken", .{});
        if (self.cancel_at == self.pulls) self.flag.store(true, .monotonic);
        _ = self.arena.reset(.free_all);
        var b: columnar.ValueBuilder = try .init(self.arena.allocator(), .int64);
        for (0..@min(max, self.size)) |i| b.append(.{ .int = self.pulls * self.size + i }) catch return error.OutOfMemory;
        self.pulls += 1;
        self.array = .{try b.finish()};
        return .{ .columns = &self.array, .length = self.array[0].length };
    }
    fn close(context: *anyopaque) void {
        const self: *Numbers = @ptrCast(@alignCast(context));
        self.closed += 1;
        self.arena.deinit();
    }
};

const TestCatalog = struct {
    source: *const Source,

    fn catalog(self: *const TestCatalog) plan.Catalog {
        return .{ .context = self, .vtable = &.{ .table = table, .names = names, .function = function } };
    }
    fn function(_: *const anyopaque, arena: Allocator, request: plan.catalog.Request) plan.catalog.Error!plan.catalog.Answer {
        return @import("range.zig").table(arena, request);
    }
    fn table(context: *const anyopaque, _: Allocator, _: []const []const u8) plan.catalog.Error!?plan.Table {
        const self: *const TestCatalog = @ptrCast(@alignCast(context));
        return .{ .name = "t", .columns = &.{.{ .name = "x", .type = .int64, .nullable = false }}, .source = self.source };
    }
    fn names(_: *const anyopaque, _: Allocator) plan.catalog.Error![]const []const u8 {
        return &.{};
    }
};

fn runTest(numbers: *Numbers, ctx: *Context, text: []const u8) !std.ArrayList(i64) {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = numbers.source();
    const tables: TestCatalog = .{ .source = &source };
    const parsed = try sql.parse(arena, text);
    const p = switch (try plan.bind(arena, tables.catalog(), parsed.statements[0].kind.query, .{})) {
        .plan => |p| p,
        .fault => |f| {
            std.debug.print("{s}: {s}\n", .{ text, f.message });
            return error.TestUnexpectedResult;
        },
    };
    var q: Query = try .open(ctx, p);
    defer q.close();
    var out: std.ArrayList(i64) = .empty;
    errdefer out.deinit(std.testing.allocator);
    while (try q.nextBatch(p.columns)) |batch| {
        defer batch.release();
        try out.appendSlice(std.testing.allocator, batch.columns[0].values(.int64));
    }
    return out;
}

test "only what is needed is pulled" {
    const cases = .{
        // The query, its rows, and pulls out of 10 batches of 4
        .{ "select x from t limit 3", &[_]i64{ 0, 1, 2 }, 1 },
        .{ "select x from t limit 4", &[_]i64{ 0, 1, 2, 3 }, 1 },
        .{ "select x from t limit 2 offset 3", &[_]i64{ 3, 4 }, 2 },
        .{ "select x from t limit 0", &[_]i64{}, 0 },
        .{ "select x from t where x % 5 = 4 limit 2 offset 1", &[_]i64{ 9, 14 }, 4 },
        .{ "select x from t where x > 7 and x % 2 = 0 and 100 // (x - 7) > 10 limit 3", &[_]i64{ 8, 10, 12 }, 4 },
        .{ "select x * 2 from t offset 38", &[_]i64{ 76, 78 }, 10 },
        .{ "select count(x) + 0 from t where x < 0", &[_]i64{0}, 10 },
        .{ "select count(*) from t", &[_]i64{40}, 10 },
    };
    inline for (cases) |case| {
        var ctx: Context = .init(std.testing.allocator);
        defer ctx.deinit();
        var numbers: Numbers = .{ .batches = 10, .size = 4, .arena = .init(std.testing.allocator) };
        var rows = runTest(&numbers, &ctx, case[0]) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case[0], if (ctx.fault) |f| f.message else "" });
            return err;
        };
        defer rows.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(i64, case[1], rows.items);
        try std.testing.expectEqual(case[2], numbers.pulls);
        try std.testing.expectEqual(numbers.opened, numbers.closed);
    }
}

test "failure and cancel give everything back" {
    var ctx: Context = .init(std.testing.allocator);
    defer ctx.deinit();
    const text = "select x + 1 from t where x % 2 = 0 limit 1000";
    var broken: Numbers = .{ .batches = 10, .size = 4, .fail_at = 3, .arena = .init(std.testing.allocator) };
    try std.testing.expectError(error.Failed, runTest(&broken, &ctx, text));
    try std.testing.expectEqualStrings("broken", ctx.fault.?.message);
    try std.testing.expectEqual(1, broken.closed);

    var stopped: Numbers = .{ .batches = 10, .size = 4, .cancel_at = 5, .arena = .init(std.testing.allocator) };
    ctx.cancel = &stopped.flag;
    try std.testing.expectError(error.Canceled, runTest(&stopped, &ctx, text));
    try std.testing.expectEqual(6, stopped.pulls);
    try std.testing.expectEqual(1, stopped.closed);

    // In the middle of an expression
    ctx.cancel = null;
    var divided: Numbers = .{ .batches = 10, .size = 4, .arena = .init(std.testing.allocator) };
    try std.testing.expectError(error.Failed, runTest(&divided, &ctx, "select 1 // (x - 6) from t"));
    try std.testing.expect(std.mem.startsWith(u8, ctx.fault.?.message, "division by zero"));
}

test "groups" {
    const cases = .{
        .{ "select x % 3 from t group by 1", &[_]i64{ 0, 1, 2 } },
        .{ "select count(*) from t group by x % 3", &[_]i64{ 14, 13, 13 } },
        .{ "select sum(distinct x % 4)::bigint from t", &[_]i64{6} },
        .{ "select count(*) filter (where x > 35) + count(distinct x // 10) from t", &[_]i64{8} },
        .{ "select count(*) from t group by rollup (x % 2)", &[_]i64{ 20, 20, 40 } },
        .{ "select count(*) from t where x < 0 group by x", &[_]i64{} },
        .{ "select count(*) from t where x < 0 group by rollup (x)", &[_]i64{0} },
        .{ "select grouping(x % 2, x) from t where x = 1 group by cube (x % 2, x)", &[_]i64{ 0, 1, 2, 3 } },
        .{ "select list(x order by x % 3 desc, x)[3] from t", &[_]i64{8} },
        .{ "select length(string_agg(distinct (x % 7)::varchar)) from t", &[_]i64{13} },
        .{ "select median(x)::bigint from t where x < 9", &[_]i64{4} },
        // An alias, unless a group has the column
        .{ "select max(x) as x from (select x, x % 3 as k from t) t group by k having x > 37", &[_]i64{ 38, 39 } },
        .{ "select max(x) + 100 as x from t group by x // 10 having x // 10 = 1", &[_]i64{119} },
        .{ "select distinct x // 15 from t", &[_]i64{ 0, 1, 2 } },
        .{ "select distinct on (x // 15) x from t", &[_]i64{ 0, 15, 30 } },
        .{ "select x * 10 + y from t, (values (1), (2), (3), (4)) b(y) where x in (0, 39)", &[_]i64{ 1, 2, 3, 4, 391, 392, 393, 394 } },
        .{ "select x from t, (select 1 where false) b", &[_]i64{} },
    };
    inline for (cases) |case| {
        for ([_]usize{ 1, 3, 8192 }) |batch_rows| {
            var ctx: Context = .init(std.testing.allocator);
            defer ctx.deinit();
            ctx.batch_rows = batch_rows;
            // The reader gives no more than it is asked for
            const size: usize = if (batch_rows < 4) 1 else 4;
            var numbers: Numbers = .{ .batches = 40 / size, .size = size, .arena = .init(std.testing.allocator) };
            var rows = runTest(&numbers, &ctx, case[0]) catch |err| {
                std.debug.print("{s}: {s}\n", .{ case[0], if (ctx.fault) |f| f.message else "" });
                return err;
            };
            defer rows.deinit(std.testing.allocator);
            // Groups have no order
            var expected = case[1][0..].*;
            std.mem.sort(i64, &expected, {}, std.sort.asc(i64));
            std.mem.sort(i64, rows.items, {}, std.sort.asc(i64));
            std.testing.expectEqualSlices(i64, &expected, rows.items) catch |err| {
                std.debug.print("{s}\n", .{case[0]});
                return err;
            };
            try std.testing.expectEqual(numbers.opened, numbers.closed);
            try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        }
    }
}

test "joins" {
    const v = "(values (0), (1), (1), (3), (null), (77)) v(y)";
    const cases = .{
        .{ "select x * 100 + y from t join " ++ v ++ " on x = y", &[_]i64{ 0, 101, 101, 303 } },
        .{ "select x * 100 + y from t, " ++ v ++ " where x + 1 = y and x < 5", &[_]i64{ 1, 1, 203 } },
        .{ "select x from t left join " ++ v ++ " on x = y where x < 4", &[_]i64{ 0, 1, 1, 2, 3 } },
        .{ "select coalesce(x, -1) from t right join " ++ v ++ " on x = y", &[_]i64{ -1, -1, 0, 1, 1, 3 } },
        .{ "select coalesce(x, -1) + coalesce(y, -1) from (select x from t where x < 3) t full join " ++ v ++ " on x = y", &[_]i64{ -2, 0, 2, 2, 1, 2, 76 } },
        .{ "select x from t semi join " ++ v ++ " on x = y", &[_]i64{ 0, 1, 3 } },
        .{ "select x from t semi join " ++ v ++ " on x = y and x + y > 0", &[_]i64{ 1, 3 } },
        .{ "select x from t anti join " ++ v ++ " on x < y or x = 39", &[_]i64{} },
        .{ "select count(*) from t anti join " ++ v ++ " on x = y", &[_]i64{37} },
        .{ "select count(*) from t join " ++ v ++ " on x > y", &[_]i64{39 + 38 + 38 + 36} },
        .{ "select count(*) from " ++ v ++ " join " ++ "(values (null), (1)) w(z) on y is not distinct from z", &[_]i64{3} },
        // Only x = 7 divides by zero, and nothing equals it
        .{ "select x from t, " ++ v ++ " where 10 // (x - 7) < 0 and x = y", &[_]i64{ 0, 1, 1, 3 } },
        .{ "select x from t left join (select 1 as y where false) v on x = y where x > 37", &[_]i64{ 38, 39 } },
        // The key is in every branch
        .{ "select a.i + b.i from range(3000) a(i), range(3000) b(i) where (a.i = b.i and a.i < 2) or (a.i > 2998 and a.i = b.i)", &[_]i64{ 0, 2, 5998 } },
        // Nothing connects a and c, until b does
        .{ "select a.i + b.i + c.i from range(3000) a(i), range(3000) c(i), range(3000) b(i) where a.i = b.i and b.i = c.i and a.i > 2997", &[_]i64{ 8994, 8997 } },
    };
    inline for (cases) |case| {
        for ([_]usize{ 1, 3, 8192 }) |batch_rows| {
            var ctx: Context = .init(std.testing.allocator);
            defer ctx.deinit();
            ctx.batch_rows = batch_rows;
            const size: usize = if (batch_rows < 4) 1 else 4;
            var numbers: Numbers = .{ .batches = 40 / size, .size = size, .arena = .init(std.testing.allocator) };
            errdefer std.debug.print("{s}: {s}\n", .{ case[0], if (ctx.fault) |f| f.message else "" });
            var rows = try runTest(&numbers, &ctx, case[0]);
            defer rows.deinit(std.testing.allocator);
            var expected = case[1][0..].*;
            std.mem.sort(i64, &expected, {}, std.sort.asc(i64));
            std.mem.sort(i64, rows.items, {}, std.sort.asc(i64));
            try std.testing.expectEqualSlices(i64, &expected, rows.items);
            try std.testing.expectEqual(numbers.opened, numbers.closed);
            try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        }
    }
}

test "sorts and set operations" {
    const v = "(values (3), (null), (1), (3), (2)) v(y)";
    const cases = .{
        .{ "select x from t order by x desc limit 3", &[_]i64{ 39, 38, 37 }, true },
        .{ "select x from t order by x % 7, x desc limit 3 offset 4", &[_]i64{ 7, 0, 36 }, true },
        // Equal ones as they came
        .{ "select x from t order by x % 20 limit 5", &[_]i64{ 0, 20, 1, 21, 2 }, true },
        .{ "select x from t where x < 12 order by x::varchar", &[_]i64{ 0, 1, 10, 11, 2, 3, 4, 5, 6, 7, 8, 9 }, true },
        .{ "select x from t order by x limit 0", &[_]i64{}, true },
        .{ "select x from t order by -x offset 38", &[_]i64{ 1, 0 }, true },
        .{ "select coalesce(y, -1)::bigint from " ++ v ++ " order by y desc nulls first", &[_]i64{ -1, 3, 3, 2, 1 }, true },
        .{ "select coalesce(y, -1)::bigint from " ++ v ++ " order by y", &[_]i64{ 1, 2, 3, 3, -1 }, true },
        .{ "select distinct on (x % 3) x from t order by x % 3 desc, x desc", &[_]i64{ 38, 37, 39 }, true },
        .{ "select y::bigint from " ++ v ++ " where y > 1 union all select x from t where x < 2", &[_]i64{ 3, 3, 2, 0, 1 }, false },
        .{ "select coalesce(z, -1) from (select y::bigint z from " ++ v ++ " union select x from t where x < 2)", &[_]i64{ -1, 0, 1, 2, 3 }, false },
        .{ "select x from t intersect select y from " ++ v, &[_]i64{ 1, 2, 3 }, false },
        .{ "select x // 2 from t intersect all select y from " ++ v, &[_]i64{ 1, 2, 3, 3 }, false },
        .{ "select x // 10 from t except select y from " ++ v, &[_]i64{0}, false },
        .{ "select x // 2 from t where x < 8 except all select y from " ++ v, &[_]i64{ 0, 0, 1, 2 }, false },
        .{ "select x from t where x < 9 except select 1 except select y from " ++ v ++ " order by 1 desc limit 4", &[_]i64{ 8, 7, 6, 5 }, true },
        .{ "select x from t union all select 100 order by x desc limit 2", &[_]i64{ 100, 39 }, true },
    };
    inline for (cases) |case| {
        for ([_]usize{ 1, 3, 8192 }) |batch_rows| {
            var ctx: Context = .init(std.testing.allocator);
            defer ctx.deinit();
            ctx.batch_rows = batch_rows;
            const size: usize = if (batch_rows < 4) 1 else 4;
            var numbers: Numbers = .{ .batches = 40 / size, .size = size, .arena = .init(std.testing.allocator) };
            errdefer std.debug.print("{s}: {s}\n", .{ case[0], if (ctx.fault) |f| f.message else "" });
            var rows = try runTest(&numbers, &ctx, case[0]);
            defer rows.deinit(std.testing.allocator);
            var expected = case[1][0..].*;
            if (!case[2]) {
                std.mem.sort(i64, &expected, {}, std.sort.asc(i64));
                std.mem.sort(i64, rows.items, {}, std.sort.asc(i64));
            }
            try std.testing.expectEqualSlices(i64, &expected, rows.items);
            try std.testing.expectEqual(numbers.opened, numbers.closed);
            try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        }
    }
}

test "the first rows of many need little memory, and all rows are merged in order" {
    var ctx: Context = .init(std.testing.allocator);
    defer ctx.deinit();
    ctx.memory_limit = 4 << 20;
    var numbers: Numbers = .{ .batches = 0, .size = 4, .arena = .init(std.testing.allocator) };
    var first = try runTest(&numbers, &ctx, "select range from range(600000) order by range * 7919 % 1000, range desc limit 5");
    first.deinit(std.testing.allocator);
    ctx.memory_limit = std.math.maxInt(usize);
    var rows = try runTest(&numbers, &ctx, "select (range * 7919) % 300007 as k from range(300007) order by k");
    defer rows.deinit(std.testing.allocator);
    try std.testing.expectEqual(300007, rows.items.len);
    for (rows.items, 0..) |found, i| try std.testing.expectEqual(@as(i64, @intCast(i)), found);
}

test "subqueries, WITH and windows" {
    const v = "(values (3), (null), (1), (3), (2)) v(y)";
    const cases = .{
        .{ "select x from t where x = (select max(y) from " ++ v ++ ")", &[_]i64{3} },
        .{ "select x from t where x in (select y from " ++ v ++ ")", &[_]i64{ 1, 2, 3 } },
        // A null among them: not known for the rest
        .{ "select x from t where x not in (select y from " ++ v ++ ")", &[_]i64{} },
        .{ "select x from t where x < 6 and x not in (select y from " ++ v ++ " where y > 1)", &[_]i64{ 0, 1, 4, 5 } },
        .{ "select x from t where x < 5 and (x not in (select y from " ++ v ++ ")) is null", &[_]i64{ 0, 4 } },
        .{ "select x from t where not exists (select 1 from " ++ v ++ " where y <= x)", &[_]i64{0} },
        .{ "select x from t where x < all (select y from " ++ v ++ " where y is not null)", &[_]i64{0} },
        .{ "select x from t where x > 37 or x < any (select y from " ++ v ++ ")", &[_]i64{ 0, 1, 2, 38, 39 } },
        // A count of nothing is 0
        .{ "select (select count(*) from " ++ v ++ " where y = x) from t where x < 5", &[_]i64{ 0, 1, 1, 2, 0 } },
        .{ "select coalesce((select y from " ++ v ++ " where y < x order by y desc limit 1), -1)::bigint from t where x < 5", &[_]i64{ -1, -1, 1, 2, 3 } },
        .{ "select (select sum(y) from " ++ v ++ " where y < t.x and exists (select 1 from range(3) r(z) where z = y and z < t.x))::bigint from t where x between 2 and 4", &[_]i64{ 1, 3, 3 } },
        .{ "with a as (select x from t where x < 3) select a.x + b.x from a, a b", &[_]i64{ 0, 1, 2, 1, 2, 3, 2, 3, 4 } },
        .{ "with a as (select x from t), b as (select x from a where x < 2) select x from b", &[_]i64{ 0, 1 } },
        .{ "with recursive a(n) as (select x from t where x = 1 union all select n * 2 from a where n < 20) select n from a", &[_]i64{ 1, 2, 4, 8, 16, 32 } },
        .{ "with recursive a(n) as (select x from t where x < 2 union select (n + 1) % 4 from a) select n from a", &[_]i64{ 0, 1, 2, 3 } },
        .{ "with recursive a(n) as (select x from t where x < 1 union all select n + 1 from a) select n from a limit 3", &[_]i64{ 0, 1, 2 } },
        .{ "select row_number() over (partition by x % 3 order by x desc) from t where x < 7", &[_]i64{ 3, 2, 2, 2, 1, 1, 1 } },
        .{ "select sum(x) over (order by x rows between 1 preceding and 1 following)::bigint from t where x < 4", &[_]i64{ 1, 3, 6, 5 } },
        .{ "select sum(x) over (order by x desc)::bigint from t where x < 4", &[_]i64{ 6, 6, 5, 3 } },
        .{ "select max(x) over (order by x range between 1 following and unbounded following) from t where x < 4 qualify x < 3", &[_]i64{ 3, 3, 3 } },
        .{ "select count(*) over (order by x // 2 groups between 1 preceding and current row exclude ties) from t where x < 5", &[_]i64{ 1, 1, 3, 3, 3 } },
        .{ "select lag(x, 2, -1) over (order by x) from t where x < 4", &[_]i64{ -1, -1, 0, 1 } },
        .{ "select count(distinct x // 2) over (order by x) from t where x < 4", &[_]i64{ 1, 1, 2, 2 } },
        .{ "select ntile(3) over (order by x) from t where x < 5", &[_]i64{ 1, 1, 2, 2, 3 } },
    };
    inline for (cases) |case| {
        for ([_]usize{ 1, 3, 8192 }) |batch_rows| {
            var ctx: Context = .init(std.testing.allocator);
            defer ctx.deinit();
            ctx.batch_rows = batch_rows;
            const size: usize = if (batch_rows < 4) 1 else 4;
            var numbers: Numbers = .{ .batches = 40 / size, .size = size, .arena = .init(std.testing.allocator) };
            errdefer std.debug.print("{s}: {s}\n", .{ case[0], if (ctx.fault) |f| f.message else "" });
            var rows = try runTest(&numbers, &ctx, case[0]);
            defer rows.deinit(std.testing.allocator);
            var expected = case[1][0..].*;
            std.mem.sort(i64, &expected, {}, std.sort.asc(i64));
            std.mem.sort(i64, rows.items, {}, std.sort.asc(i64));
            try std.testing.expectEqualSlices(i64, &expected, rows.items);
            try std.testing.expectEqual(numbers.opened, numbers.closed);
            try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        }
    }
    var ctx: Context = .init(std.testing.allocator);
    defer ctx.deinit();
    var numbers: Numbers = .{ .batches = 1, .size = 4, .arena = .init(std.testing.allocator) };
    try std.testing.expectError(error.Failed, runTest(&numbers, &ctx, "select x from t where x = (select y from " ++ v ++ ")"));
    try std.testing.expectEqualStrings("a query in place of a value gave more than one row", ctx.fault.?.message);
}

test "aggregates that DuckDB does not have or only estimates" {
    const cases = .{
        // The months, days and hours each have their own sum, and an average hands down what is left
        .{ "select (sum(to_months) = interval '3 months 3 days')::int::bigint from (values (interval '1 month'), (interval '2 months 3 days'), (null)) v(to_months)", 1, 0 },
        .{ "select (avg(i) = interval '1 month 16 days 12 hours')::int::bigint from (values (interval '1 month'), (interval '2 months 3 days'), (null)) v(i)", 1, 0 },
        .{ "select approx_quantile(range, 0.5)::bigint from range(100000)", 50000, 500 },
        .{ "select approx_quantile(range, 0.01)::bigint from range(100000)", 1000, 100 },
        .{ "select approx_quantile(range, 0.999)::bigint from range(100000)", 99900, 50 },
        .{ "select approx_quantile(range % 10, 1)::bigint from range(100000)", 9, 0 },
        .{ "select (sum(generate_series) filter (where generate_series > 0))::bigint from generate_series(10, 0, -5)", 15, 0 },
    };
    inline for (cases) |case| {
        var ctx: Context = .init(std.testing.allocator);
        defer ctx.deinit();
        var numbers: Numbers = .{ .batches = 1, .size = 4, .arena = .init(std.testing.allocator) };
        var rows = runTest(&numbers, &ctx, case[0]) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case[0], if (ctx.fault) |f| f.message else "" });
            return err;
        };
        defer rows.deinit(std.testing.allocator);
        errdefer std.debug.print("{s}: {any}\n", .{ case[0], rows.items });
        try std.testing.expectEqual(1, rows.items.len);
        try std.testing.expect(@abs(rows.items[0] - case[1]) <= case[2]);
    }
}

test "a query stops at its limit, wherever it is, and gives everything back" {
    try stopsAnywhere("select x // 3, list(x), string_agg(distinct x || ' and more than twelve'), max(x || ''), approx_count_distinct(x), median(x) from t group by x // 3", 14, 1500);
    try stopsAnywhere("select x from t order by x || ' and more than twelve' desc limit 9", 9, 200);
    try stopsAnywhere("select x from t except all select range from range(3) intersect select 5", 40, 200);
    try stopsAnywhere("select sum(x) over (partition by x % 3 order by x rows between 1 preceding and 1 following exclude current row)::bigint from t where exists (select 1 from range(9) r(y) where y = x)", 9, 600);
    try stopsAnywhere("with recursive a(n) as (select x from t where x < 3 union select n + 1 from a where n < 8) select n from a", 9, 600);
}

fn stopsAnywhere(text: []const u8, count: usize, step: usize) !void {
    var limit: usize = 0;
    while (true) : (limit += step) {
        var ctx: Context = .init(std.testing.allocator);
        defer ctx.deinit();
        ctx.batch_rows = 4;
        ctx.memory_limit = limit;
        var numbers: Numbers = .{ .batches = 10, .size = 4, .arena = .init(std.testing.allocator) };
        const result = runTest(&numbers, &ctx, text);
        try std.testing.expectEqual(numbers.opened, numbers.closed);
        try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        if (result) |found| {
            var rows = found;
            defer rows.deinit(std.testing.allocator);
            try std.testing.expectEqual(count, rows.items.len);
            break;
        } else |err| {
            try std.testing.expectEqual(error.Failed, err);
            try std.testing.expect(std.mem.startsWith(u8, ctx.fault.?.message, "the query needs more memory than its limit"));
        }
    }
    try std.testing.expect(limit > 10 * step);
}
