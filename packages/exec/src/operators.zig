//! Runs plans. Each operator pulls chunks from the ones below it.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const sql = @import("sql");
const plan = @import("plan");
const eval = @import("eval.zig");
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
    fault: ?sql.Error = null,
    messages: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator) Context {
        return .{ .gpa = gpa, .messages = .init(gpa) };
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

const Operator = struct {
    ids: []const Id,
    context: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        next: *const fn (context: *anyopaque) Error!?Chunk,
        close: *const fn (context: *anyopaque) void,
    };

    fn next(op: Operator) Error!?Chunk {
        return op.vtable.next(op.context);
    }
    fn close(op: Operator) void {
        op.vtable.close(op.context);
    }

    fn of(comptime T: type, self: *T, ids: []const Id) Operator {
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
const Base = struct {
    ctx: *Context,
    arena: std.heap.ArenaAllocator,

    fn init(ctx: *Context) Base {
        return .{ .ctx = ctx, .arena = .init(ctx.gpa) };
    }

    fn evaluator(base: *Base) eval.Evaluator {
        return .{ .arena = base.arena.allocator(), .zone = base.ctx.zone, .now = base.ctx.now };
    }

    /// Keeps the message of an evaluator when its memory goes
    fn failed(base: *Base, ev: *const eval.Evaluator, err: eval.Error) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return base.ctx.fail(ev.fault.?.span, "{s}", .{ev.fault.?.message});
    }

    fn input(base: *Base, ids: []const Id, chunk: Chunk) Allocator.Error!eval.Input {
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
        var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const order = try arena.alloc(usize, p.columns.len);
        const root = try build(ctx, arena, p.root);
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
            const chunk = try q.root.next() orelse {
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
            array.* = columnar.gather(arena, column.type, &.{chunk.columns[at]}, picks) catch |err| switch (err) {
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

fn build(ctx: *Context, arena: Allocator, node: *const Node) Error!Operator {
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
            self.* = .{ .base = .init(ctx), .input = try build(ctx, arena, p.input), .items = p.items };
            return .of(Project, self, ids);
        },
        .limit => |l| {
            const self = try arena.create(Limit);
            self.* = .{ .base = .init(ctx), .input = try build(ctx, arena, l.input), .skip = l.offset, .left = l.limit };
            return .of(Limit, self, self.input.ids);
        },
        .aggregate => |a| {
            if (a.keys.len > 0 or a.sets.len != 1) return ctx.fail(.{ .start = 0, .end = 0 }, "GROUP BY is not supported yet", .{});
            const ids = try arena.alloc(Id, a.calls.len);
            for (ids, a.calls) |*id, call| {
                id.* = call.column.id;
                const name = call.function.name; // count or count_star
                if (call.distinct or call.filter != null or (!std.mem.startsWith(u8, name, "count") and !(std.mem.eql(u8, name, "sum") and call.column.type != .interval))) {
                    return ctx.fail(.{ .start = 0, .end = 0 }, "the aggregate {s}{s} is not supported yet", .{ name, if (call.distinct) " with DISTINCT" else if (call.filter != null) " with FILTER" else "" });
                }
            }
            const self = try arena.create(Total);
            const totals = try arena.alloc(Total.Sum, a.calls.len);
            @memset(totals, .{});
            self.* = .{ .base = .init(ctx), .input = try build(ctx, arena, a.input), .calls = a.calls, .totals = totals };
            return .of(Total, self, ids);
        },
        inline else => |_, kind| return ctx.fail(.{ .start = 0, .end = 0 }, "{s} is not supported yet", .{switch (kind) {
            .join => "a join",
            .sort => "ORDER BY",
            .window => "a window function",
            .distinct => "DISTINCT",
            .set => "UNION, INTERSECT or EXCEPT",
            .with, .cte => "WITH",
            else => comptime unreachable,
        }}),
    }
}

const Scan = struct {
    base: Base,
    reader: Reader,

    fn next(op: *Scan) Error!?Chunk {
        const rows = try op.reader.vtable.next(op.reader.context, op.base.ctx, op.base.ctx.batch_rows) orelse return null;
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

/// Aggregates of all rows together
const Total = struct {
    base: Base,
    input: Operator,
    calls: []const plan.logical.Aggregate,
    totals: []Sum,
    done: bool = false,

    const Sum = struct { count: i64 = 0, whole: i128 = 0, float: f64 = 0 };

    fn next(op: *Total) Error!?Chunk {
        if (op.done) return null;
        op.done = true;
        const arena = op.base.arena.allocator();
        while (try op.input.next()) |chunk| {
            try op.base.ctx.check();
            _ = op.base.arena.reset(.retain_capacity);
            var ev = op.base.evaluator();
            var input = try op.base.input(op.input.ids, chunk);
            for (op.calls, op.totals) |call, *total| {
                if (call.arguments.len == 0) {
                    total.count += @intCast(chunk.length);
                    continue;
                }
                const column = ev.evaluate(call.arguments[0], &input) catch |err| return op.base.failed(&ev, err);
                total.count += @intCast(column.length - column.null_count);
                if (call.column.type != .int64) try op.add(call, total, column);
            }
        }
        const columns = try arena.alloc(Array, op.calls.len);
        for (columns, op.calls, op.totals) |*column, call, total| {
            const value: types.Value = switch (call.column.type) {
                .int64 => .{ .int = total.count },
                .float64 => if (total.count == 0) .null else .{ .float = total.float },
                else => if (total.count == 0) .null else .{ .int = total.whole },
            };
            var ev = op.base.evaluator();
            column.* = (ev.constant(call.column.type, value) catch |err| return op.base.failed(&ev, err)).array;
        }
        return .{ .columns = columns, .length = 1 };
    }

    fn add(op: *Total, call: plan.logical.Aggregate, total: *Sum, column: Array) Error!void {
        switch (column.type) {
            inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal => |_, k| {
                const limit = types.decimal.pow10(types.decimal.max_precision);
                for (column.values(k), 0..) |v, i| {
                    if (column.isNull(i)) continue;
                    // Both are less than 10^38, and twice that still fits
                    total.whole = std.math.add(i128, total.whole, v) catch limit;
                    if (@abs(total.whole) >= limit) return op.base.ctx.fail(call.arguments[0].span, "the sum has more than 38 digits", .{});
                }
            },
            inline .float32, .float64 => |_, k| for (column.values(k), 0..) |v, i| {
                if (!column.isNull(i)) total.float += v;
            },
            else => unreachable,
        }
    }

    fn close(op: *Total) void {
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
        return .{ .context = self, .vtable = &.{ .table = table, .names = names } };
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
    const p = (try plan.bind(arena, tables.catalog(), parsed.statements[0].kind.query, .{})).plan;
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
