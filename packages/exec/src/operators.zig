//! Runs plans. Each operator pulls chunks from the ones below it.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const sql = @import("sql");
const plan = @import("plan");
const estimate = @import("estimate.zig");
const optimize = @import("optimize.zig");
const eval = @import("eval.zig");
const arrange = @import("arrange.zig");
const group = @import("group.zig");
const join = @import("join.zig");
const list_operators = @import("lists.zig");
const crews = @import("crew.zig");
const Blocks = @import("blocks.zig").Blocks;
const rewrite = @import("rewrite.zig");
const aggregates = @import("aggregates.zig");
const sets = @import("sets.zig");
const shared = @import("shared.zig");
const prune = @import("prune.zig");
const spills = @import("spill.zig");
const sieves = @import("sieve.zig");
const sort = @import("sort.zig");
const unnest = @import("unnest.zig");
const window = @import("window.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Expr = plan.logical.Expr;
const Id = plan.logical.Id;
const Counts = plan.logical.Counts;
const Node = plan.logical.Node;

/// Failed: `Context.fault` says why.
pub const Error = eval.Error || error{Canceled};

/// What all operators of a query share. It must not move while the query runs.
pub const Context = struct {
    gpa: Allocator,
    blocks: Blocks,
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
    /// Where rows go that do not fit. Without it the query ends at the limit.
    spill: ?*spills.Spill = null,
    /// How many threads the query may use. More than one need `io`.
    threads: usize = 1,
    io: ?std.Io = null,
    // The context of one thread of a crew:
    /// The memory is counted by the context of the query
    is_part: bool = false,
    /// The context of the query
    whole: ?*const Context = null,
    /// Set when the others have no use for its rows
    stop: ?*const Stop = null,
    /// `rows_read` of the query
    rows_total: ?*std.atomic.Value(u64) = null,
    /// Counts what all scans read and leave out, if someone wants to know
    pruned: ?*Counts = null,
    /// Each scan counts for itself instead
    analyze: bool = false,
    /// Of the rows that were read last
    order: u64 = 0,
    /// For RANDOM. Each thread has its own.
    random: ?std.Random.DefaultPrng = null,
    /// While operators are built: the rows of each `with` around them
    shared: shared.Map = .empty,

    pub fn init(gpa: Allocator) Context {
        return .{ .gpa = gpa, .blocks = .{ .child = gpa }, .messages = .init(gpa) };
    }

    /// For all that a query holds. It counts, and keeps to the limit.
    pub fn allocator(ctx: *Context) Allocator {
        if (ctx.is_part) return ctx.gpa;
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
        return ctx.blocks.allocator().rawAlloc(length, alignment, ra) orelse {
            ctx.give(length);
            return null;
        };
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, ra: usize) bool {
        const ctx: *Context = @ptrCast(@alignCast(context));
        const more = length -| memory.len;
        if (!ctx.take(more)) return false;
        const done = ctx.blocks.allocator().rawResize(memory, alignment, length, ra);
        ctx.give(if (done) memory.len -| length else more);
        return done;
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, ra: usize) ?[*]u8 {
        const ctx: *Context = @ptrCast(@alignCast(context));
        const more = length -| memory.len;
        if (!ctx.take(more)) return null;
        const moved = ctx.blocks.allocator().rawRemap(memory, alignment, length, ra);
        ctx.give(if (moved != null) memory.len -| length else more);
        return moved;
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const ctx: *Context = @ptrCast(@alignCast(context));
        ctx.blocks.allocator().rawFree(memory, alignment, ra);
        ctx.give(memory.len);
    }

    /// What a thread may keep of the memory for one chunk, for the next
    pub fn retained(ctx: *const Context) std.heap.ArenaAllocator.ResetMode {
        return .{ .retain_with_limit = @min(16 << 20, ctx.memoryPart(64)) };
    }

    /// Whether an operator that holds this many bytes should write them to disk.
    /// Few bytes are not worth it. `share`: the query may use one part in so many
    /// before; the rest is for what the operator needs to go on, and for others.
    pub fn isCrowded(ctx: *const Context, held: usize, share: usize) bool {
        if (ctx.spill == null) return false;
        const all = ctx.whole orelse ctx;
        return all.memory_used.load(.monotonic) > all.memory_limit / share and held > all.memory_limit / 64;
    }

    /// The same for one that will need `more` bytes to go on, as others do that work
    /// beside it, `at_once` with it. Here `held` counts what all its threads hold.
    pub fn willBeCrowded(ctx: *const Context, held: usize, more: usize, at_once: usize) bool {
        if (ctx.spill == null) return false;
        const all = ctx.whole orelse ctx;
        return all.memory_used.load(.monotonic) +| more *| at_once > all.memory_limit / 2 and held +| more > all.memory_limit / 32 / at_once;
    }

    /// One part in so many of the memory, for each thread
    pub fn memoryPart(ctx: *const Context, share: usize) usize {
        const all = ctx.whole orelse ctx;
        return all.memory_limit / share / @max(1, all.threads);
    }

    /// Says why there is no memory, if it was the limit
    fn explain(ctx: *Context, err: Error) Error {
        if (err != error.OutOfMemory or !ctx.over_limit.load(.monotonic)) return err;
        return ctx.fail(.{ .start = 0, .end = 0 }, "the query needs more memory than its limit of {Bi:.1}", .{ctx.memory_limit});
    }

    pub fn deinit(ctx: *Context) void {
        ctx.messages.deinit();
        ctx.blocks.deinit();
    }

    pub fn fail(ctx: *Context, span: sql.Span, comptime format: []const u8, args: anytype) Error {
        ctx.fault = .{ .span = span, .message = try std.fmt.allocPrint(ctx.messages.allocator(), format, args) };
        return error.Failed;
    }

    /// Hands on what the context of another thread knows about a failure
    pub fn adopt(ctx: *Context, other: *const Context, err: Error) Error {
        if (err == error.Failed) if (other.fault) |fault| return ctx.fail(fault.span, "{s}", .{fault.message});
        return err;
    }

    pub fn check(ctx: *const Context) error{Canceled}!void {
        if (ctx.cancel) |flag| if (flag.load(.monotonic)) return error.Canceled;
        var stop = ctx.stop;
        while (stop) |s| : (stop = s.around) if (s.flag.load(.monotonic)) return error.Canceled;
    }
};

/// Tells the threads of a crew to end, and all crews that they have started
pub const Stop = struct {
    flag: std.atomic.Value(bool) = .init(false),
    around: ?*const Stop,
};

/// Where the rows of a table come from. `Table.source` points to one.
pub const Source = struct {
    context: *const anyopaque,
    /// The reader gives the columns at these positions of the table, in this order.
    open: *const fn (context: *const anyopaque, ctx: *Context, request: Request) Error!Reader,
    /// Null if the rows can only be read by one thread, or are too few
    split: ?*const fn (context: *const anyopaque, ctx: *Context, request: Request) Error!Split = null,
    /// Null if the table does not know them without being read
    statistics: ?*const estimate.Statistics = null,

    /// Lives as long as the query
    pub const Request = struct {
        positions: []const usize,
        /// Rows that cannot meet it need not be given. Its columns are those of
        /// `positions`, in that order.
        check: ?prune.Check = null,
        counts: ?*Counts = null,
        /// See `Node.Scan`
        only_ends: bool = false,
    };

    fn request(ctx: *const Context, arena: Allocator, s: Node.Scan) Error!Request {
        Counts.add(countsOf(ctx, s), .runs, 1);
        return .{ .positions = s.positions, .check = try prune.checkOf(arena, s.columns, s.conditions), .counts = countsOf(ctx, s), .only_ends = s.only_ends };
    }

    fn countsOf(ctx: *const Context, s: Node.Scan) ?*Counts {
        return if (ctx.analyze) s.counts else ctx.pruned;
    }
};

/// Readers for several threads that share the pieces of a table
pub const Split = struct {
    context: *anyopaque,
    vtable: *const VTable,
    /// `Rows.order` is always less
    orders: u64,

    pub const VTable = struct {
        reader: *const fn (context: *anyopaque, ctx: *Context) Error!Reader,
        /// After all readers
        close: *const fn (context: *anyopaque) void,
    };
};

/// Rows that have a number, in pieces that threads take one by one
pub const Pieces = struct {
    rows: u64,
    size: u64,
    next: std.atomic.Value(u64) = .init(0),

    pub const Piece = struct { order: u64, from: u64, to: u64 };

    pub fn count(p: *const Pieces) u64 {
        return std.math.divCeil(u64, p.rows, p.size) catch unreachable;
    }
    pub fn take(p: *Pieces) ?Piece {
        if (p.next.load(.monotonic) >= p.count()) return null;
        const i = p.next.fetchAdd(1, .monotonic);
        if (i >= p.count()) return null;
        return .{ .order = i, .from = i * p.size, .to = @min(p.rows, (i + 1) * p.size) };
    }
};

pub const Reader = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// At most `max_rows`. Null at the end. Valid until the next call.
        next: *const fn (context: *anyopaque, ctx: *Context, max_rows: usize) Error!?Rows,
        close: *const fn (context: *anyopaque) void,
    };
    /// `order`: the number of the piece. A reader gives them ascending.
    pub const Rows = struct { columns: []const Array, length: usize, order: u64 = 0 };
};

/// Rows of a few columns. Valid until its operator is asked for the next.
pub const Chunk = struct {
    columns: []const Array,
    /// Which rows of the columns count. All if null.
    rows: ?[]const u32 = null,
    /// How many count
    length: usize,
    /// See `crew.Pipe`
    order: u64 = 0,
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
                    _ = op.base.arena.reset(op.base.ctx.retained());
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
        return .{ .ctx = base.ctx, .arena = base.arena.allocator(), .zone = base.ctx.zone, .now = base.ctx.now };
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
    /// What runs. It lives as long as the query.
    plan: plan.Plan,
    /// After an error or the end there is nothing more
    done: bool = false,

    /// `p` must live as long as the query.
    pub fn open(ctx: *Context, p: plan.Plan) Error!Query {
        // The limit does not count what waits to be used again
        ctx.blocks.most_kept = @min(ctx.blocks.most_kept, ctx.memory_limit / 16);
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
        return .{ .arena = arena_state, .ctx = ctx, .root = root, .order = order, .plan = flat };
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
    if (ctx.threads < 2 or !canSplit(ctx, node)) return buildOne(ctx, arena, node, keep);
    var b: crews.Builder = .{ .crew = try .init(ctx, arena), .arena = arena };
    errdefer b.close();
    const pipe = try split(&b, node);
    errdefer pipe.close();
    const self = try arena.create(crews.Gather);
    self.* = .init(ctx, b, pipe);
    return .of(crews.Gather, self, pipe.operators[0].ids);
}

/// Whether more than one thread finds work there
fn canSplit(ctx: *Context, node: *const Node) bool {
    return switch (node.*) {
        .scan => |s| if (s.source) |source| @as(*const Source, @ptrCast(@alignCast(source))).split != null else false,
        inline .filter, .project, .unnest => |x| canSplit(ctx, x.input),
        .with => |w| canSplit(ctx, w.input),
        .aggregate => |a| for (a.calls) |c| {
            if (!aggregates.canMerge(c)) break false;
        } else canSplit(ctx, a.input),
        .distinct => |d| d.on.len == 0 and canSplit(ctx, d.input),
        .join => |j| canSplit(ctx, j.left) or canSplit(ctx, j.right),
        .set => |s| s.op == .@"union" and s.all and for (s.inputs) |i| {
            if (!canSplit(ctx, i.node)) break false;
        } else true,
        .cte => true,
        .one, .values, .window, .sort, .limit, .recursive => false,
    };
}

/// Operators that share the work of a node
fn split(b: *crews.Builder, node: *const Node) Error!crews.Pipe {
    const arena = b.arena;
    const ctx = b.crew.ctx;
    if (!canSplit(ctx, node)) {
        const one = try arena.create(Operator);
        const own = try arena.dupe(*Context, &.{try b.alone()});
        one.* = try buildOne(own[0], arena, node, null);
        return .{ .operators = one[0..1], .contexts = own, .orders = &.{&just_one} };
    }
    switch (node.*) {
        .scan => |s| {
            const source: *const Source = @ptrCast(@alignCast(s.source.?));
            const pieces = try arena.create(Split);
            pieces.* = try source.split.?(source.context, ctx, try Source.request(ctx, arena, s));
            {
                errdefer pieces.vtable.close(pieces.context);
                try b.commons.append(arena, .{ .context = pieces.context, .close = pieces.vtable.close });
            }
            const count: usize = @intCast(std.math.clamp(pieces.orders, 1, ctx.threads));
            const Make = struct {
                pieces: *Split,
                counts: ?*Counts,
                ids: []const Id,
                sieves: []const Node.Sieve,
                fn make(m: @This(), own: *Context, a: Allocator, _: usize) Error!Operator {
                    const self = try a.create(Scan);
                    const askers = try askersOf(a, m.sieves, m.ids);
                    self.* = .{ .base = .init(own), .reader = try m.pieces.vtable.reader(m.pieces.context, own), .counts = m.counts, .askers = askers };
                    return .of(Scan, self, m.ids);
                }
            };
            return several(b, count, Make{ .pieces = pieces, .counts = Source.countsOf(ctx, s), .ids = try idsOf(arena, s.columns), .sieves = s.sieves }, &pieces.orders);
        },
        .filter => |f| {
            const input = try split(b, f.input);
            const conditions = if (f.predicate.kind == .@"and") f.predicate.kind.@"and" else try arena.dupe(Expr, &.{f.predicate});
            errdefer input.close();
            for (input.operators, 0..) |*o, i| {
                const self = try arena.create(Filter);
                self.* = .{ .base = .init(input.contexts[i]), .input = o.*, .conditions = conditions, .askers = try askersOf(arena, f.sieves, o.ids) };
                o.* = .of(Filter, self, o.ids);
            }
            return input;
        },
        .project => |p| {
            const input = try split(b, p.input);
            errdefer input.close();
            const ids = try arena.alloc(Id, p.items.len);
            for (ids, p.items) |*id, item| id.* = item.column.id;
            for (input.operators, 0..) |*o, i| {
                const self = try arena.create(Project);
                self.* = .{ .base = .init(input.contexts[i]), .input = o.*, .items = p.items };
                o.* = .of(Project, self, ids);
            }
            return input;
        },
        .unnest => |u| {
            const input = try split(b, u.input);
            errdefer input.close();
            const ids = try list_operators.Expand.idsOf(arena, input.operators[0].ids, u);
            for (input.operators, 0..) |*o, i| {
                const self = try arena.create(list_operators.Expand);
                self.* = .init(input.contexts[i], o.*, u);
                o.* = .of(list_operators.Expand, self, ids);
            }
            return input;
        },
        .with => |w| {
            const rows = try arena.create(shared.Shared);
            {
                const from = try build(ctx, arena, w.plan);
                rows.* = shared.Shared.init(ctx, arena, .{ .operator = from, .at = &.{} }, w.columns) catch |err| {
                    from.close();
                    return err;
                };
                errdefer rows.close();
                rows.input.?.at = try places(arena, from.ids, w.columns);
                try b.commons.append(arena, .of(shared.Shared, rows));
            }
            try ctx.shared.put(arena, w.index, rows);
            return split(b, w.input);
        },
        .cte => |c| {
            const rows = ctx.shared.get(c.index).?;
            // Threads need chunks that stay
            rows.readers += 2;
            try b.steps.append(arena, .of(shared.Shared, rows));
            const at = try arena.create(std.atomic.Value(usize));
            at.* = .init(0);
            const Make = struct {
                rows: *shared.Shared,
                at: *std.atomic.Value(usize),
                ids: []const Id,
                fn make(m: @This(), own: *Context, a: Allocator, _: usize) Error!Operator {
                    const self = try a.create(shared.PartReader);
                    self.* = .{ .base = .init(own), .shared = m.rows, .at = m.at };
                    return .of(shared.PartReader, self, m.ids);
                }
            };
            return several(b, ctx.threads, Make{ .rows = rows, .at = at, .ids = try idsOf(arena, c.columns) }, &rows.orders);
        },
        .set => |s| {
            const pipes = try arena.alloc(crews.Pipe, s.inputs.len);
            var opened: usize = 0;
            errdefer for (pipes[0..opened]) |p| p.close();
            var count: usize = 1;
            var orders: std.ArrayList(*const u64) = .empty;
            for (pipes, s.inputs) |*p, input| {
                p.* = try split(b, input.node);
                opened += 1;
                count = @max(count, p.operators.len);
                try orders.appendSlice(arena, p.orders);
            }
            // A thread has none of the inputs that have fewer operators.
            const lists = try arena.alloc(std.ArrayList(sets.Input), count);
            @memset(lists, .empty);
            const before = try arena.alloc(std.ArrayList([]const *const u64), count);
            @memset(before, .empty);
            const theirs = try arena.alloc(std.ArrayList(*const Context), count);
            @memset(theirs, .empty);
            const contexts = try b.crew.more(arena, count);
            var passed: usize = 0;
            for (pipes, s.inputs) |p, input| {
                for (p.operators, 0..) |o, i| {
                    try lists[i].append(arena, .{ .operator = o, .at = try places(arena, o.ids, input.columns) });
                    try before[i].append(arena, orders.items[0..passed]);
                    try theirs[i].append(arena, p.contexts[i]);
                }
                passed += p.orders.len;
            }
            const ids = try idsOf(arena, s.columns);
            const out = try arena.alloc(Operator, count);
            for (out, lists, before, 0..) |*o, list, b4, i| {
                const self = try arena.create(sets.Union);
                self.* = .{ .base = .init(contexts[i]), .inputs = list.items, .parts = .{ .before = b4.items, .contexts = theirs[i].items } };
                o.* = .of(sets.Union, self, ids);
            }
            return .{ .operators = out, .contexts = contexts, .orders = orders.items };
        },
        .distinct => |d| {
            // Groups without anything to compute about them
            const items = try arena.alloc(plan.logical.Named, d.columns.len);
            const set = try arena.alloc(usize, items.len);
            for (items, set, d.columns, 0..) |*item, *at, column, i| {
                item.* = .{ .column = column, .expr = rewrite.columnExpr(column) };
                at.* = i;
            }
            return splitGroups(b, .{ .input = d.input, .keys = items, .sets = try arena.dupe([]const usize, &.{set}), .calls = &.{} });
        },
        .aggregate => |a| return splitGroups(b, a),
        .join => |j| {
            // Rows of the right side without a partner are known at the very end
            const alone = j.kind == .right or j.kind == .full;
            const left: crews.Pipe = if (alone) blk: {
                const one = try arena.create(Operator);
                const own = try arena.dupe(*Context, &.{try b.alone()});
                one.* = try build(own[0], arena, j.left);
                break :blk .{ .operators = one[0..1], .contexts = own, .orders = &.{&just_one} };
            } else try spread(b, try split(b, j.left));
            errdefer left.close();
            const right = try arena.create(join.Right);
            {
                const from = try split(b, j.right);
                errdefer from.close();
                const left_ids = left.operators[0].ids;
                const right_ids = from.operators[0].ids;
                right.* = try .init(ctx, from.contexts, arena, left_ids, from.operators, from.orders, j, try typesOf(arena, j.left, left_ids), try typesOf(arena, j.right, right_ids));
                try b.commons.ensureUnusedCapacity(arena, 1);
                try b.steps.ensureUnusedCapacity(arena, 1);
            }
            b.commons.appendAssumeCapacity(.of(join.Right, right));
            b.steps.appendAssumeCapacity(.of(join.Right, right));
            const ids = try joinIds(arena, right, left.operators[0].ids);
            for (left.operators, 0..) |*o, i| {
                const self = try arena.create(join.Join);
                self.* = .init(left.contexts[i], o.*, right, false);
                o.* = .of(join.Join, self, ids);
            }
            return left;
        },
        else => unreachable,
    }
}

const just_one: u64 = 1;

/// If one operator gives all rows, its rows for all threads
fn spread(b: *crews.Builder, pipe: crews.Pipe) Error!crews.Pipe {
    if (pipe.operators.len > 1) return pipe;
    const all = try b.arena.create(crews.Spread);
    {
        errdefer pipe.close();
        all.* = .{ .ctx = pipe.contexts[0], .input = pipe.operators[0] };
        try b.commons.append(b.arena, .of(crews.Spread, all));
    }
    const Make = struct {
        all: *crews.Spread,
        fn make(m: @This(), own: *Context, a: Allocator, _: usize) Error!Operator {
            const self = try a.create(crews.SpreadReader);
            self.* = .{ .base = .init(own), .spread = m.all };
            return .of(crews.SpreadReader, self, m.all.input.ids);
        }
    };
    // How many pieces there will be is not known
    return several(b, b.crew.ctx.threads, Make{ .all = all }, &spread_orders);
}

const spread_orders: u64 = 1 << 48;

/// The operators of `count` threads
fn several(b: *crews.Builder, count: usize, m: anytype, orders: *const u64) Error!crews.Pipe {
    const out = try b.arena.alloc(Operator, count);
    const contexts = try b.crew.more(b.arena, count);
    const all_orders = try b.arena.dupe(*const u64, &.{orders});
    var made: usize = 0;
    errdefer for (out[0..made]) |o| o.close();
    for (out, contexts, 0..) |*o, own, i| {
        o.* = try m.make(own, b.arena, i);
        made += 1;
    }
    return .{ .operators = out, .contexts = contexts, .orders = all_orders };
}

fn splitGroups(b: *crews.Builder, a: @FieldType(Node, "aggregate")) Error!crews.Pipe {
    const arena = b.arena;
    const input = try split(b, a.input);
    const ids = try groupIds(arena, a);
    const count = input.operators.len;
    const workers = blk: {
        errdefer input.close();
        const workers = try arena.alloc(group.Group, count);
        const column_types = try typesOf(arena, a.input, input.operators[0].ids);
        for (workers, input.operators, 0..) |*w, o, i| w.* = try .init(input.contexts[i], arena, o, o.ids, column_types, a);
        break :blk workers;
    };
    if (count == 1) {
        input.operators[0] = .of(group.Group, &workers[0], ids);
        return input;
    }
    const groups = try arena.create(group.Groups);
    {
        errdefer input.close();
        groups.* = try .init(b.crew.ctx, arena, workers, input.contexts, input.orders);
        try b.commons.ensureUnusedCapacity(arena, 1);
        try b.steps.ensureUnusedCapacity(arena, 1);
    }
    b.commons.appendAssumeCapacity(.of(group.Groups, groups));
    b.steps.appendAssumeCapacity(.of(group.Groups, groups));
    const Make = struct {
        groups: *group.Groups,
        ids: []const Id,
        fn make(m: @This(), own: *Context, c: Allocator, _: usize) Error!Operator {
            const self = try c.create(group.GroupsReader);
            self.* = .{ .base = .init(own), .groups = m.groups };
            return .of(group.GroupsReader, self, m.ids);
        }
    };
    return several(b, count, Make{ .groups = groups, .ids = ids }, &groups.orders);
}

fn groupIds(arena: Allocator, a: @FieldType(Node, "aggregate")) Allocator.Error![]const Id {
    const ids = try arena.alloc(Id, a.keys.len + a.calls.len);
    for (ids[0..a.keys.len], a.keys) |*id, key| id.* = key.column.id;
    for (ids[a.keys.len..], a.calls) |*id, call| id.* = call.column.id;
    return ids;
}

fn joinIds(arena: Allocator, right: *const join.Right, left_ids: []const Id) Allocator.Error![]const Id {
    if (right.kind == .semi or right.kind == .anti) return left_ids;
    const right_ids = right.inputs[0].ids;
    const ids = try arena.alloc(Id, right.out.len);
    for (ids, right.out) |*id, at| id.* = if (at < left_ids.len) left_ids[at] else right_ids[at - left_ids.len];
    return ids;
}

/// For one thread. What is below may still be for more.
fn buildOne(ctx: *Context, arena: Allocator, node: *const Node, keep: ?usize) Error!Operator {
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
            self.* = .{ .base = .init(ctx), .reader = try source.open(source.context, ctx, try Source.request(ctx, arena, s)), .counts = Source.countsOf(ctx, s), .askers = try askersOf(arena, s.sieves, ids) };
            return .of(Scan, self, ids);
        },
        .filter => |f| {
            const self = try arena.create(Filter);
            const conditions = if (f.predicate.kind == .@"and") f.predicate.kind.@"and" else try arena.dupe(Expr, &.{f.predicate});
            self.* = .{ .base = .init(ctx), .input = try build(ctx, arena, f.input), .conditions = conditions, .askers = &.{} };
            self.askers = try askersOf(arena, f.sieves, self.input.ids);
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
        .unnest => |u| {
            const self = try arena.create(list_operators.Expand);
            const input = try build(ctx, arena, u.input);
            errdefer input.close();
            self.* = .init(ctx, input, u);
            return .of(list_operators.Expand, self, try list_operators.Expand.idsOf(arena, input.ids, u));
        },
        .aggregate => |a| {
            const ids = try groupIds(arena, a);
            const self = try arena.create(group.Group);
            const input = try build(ctx, arena, a.input);
            errdefer input.close();
            self.* = try .init(ctx, arena, input, input.ids, try typesOf(arena, a.input, input.ids), a);
            return .of(group.Group, self, ids);
        },
        .distinct => |d| {
            const self = try arena.create(group.Distinct);
            const input = try build(ctx, arena, d.input);
            errdefer input.close();
            self.* = try .init(ctx, arena, input, try typesOf(arena, d.input, input.ids), d);
            return .of(group.Distinct, self, input.ids);
        },
        .join => |j| {
            const left = try build(ctx, arena, j.left);
            errdefer left.close();
            const input = try arena.create(Operator);
            input.* = try build(ctx, arena, j.right);
            errdefer input.close();
            const right = try arena.create(join.Right);
            right.* = try .init(ctx, &.{ctx}, arena, left.ids, input[0..1], &.{&just_one}, j, try typesOf(arena, j.left, left.ids), try typesOf(arena, j.right, input.ids));
            const self = try arena.create(join.Join);
            self.* = .init(ctx, left, right, true);
            return .of(join.Join, self, try joinIds(arena, right, left.ids));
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
            const column_types = try arena.alloc(types.DataType, s.columns.len);
            for (column_types, s.columns) |*t, column| t.* = column.type;
            if (s.op == .@"union") {
                const self = try arena.create(sets.Union);
                self.* = .{ .base = .init(ctx), .inputs = inputs };
                if (s.all) return .of(sets.Union, self, ids);
                const distinct = try arena.create(group.Distinct);
                distinct.* = try .init(ctx, arena, .of(sets.Union, self, ids), column_types, .{ .input = node, .on = &.{}, .columns = s.columns });
                return .of(group.Distinct, distinct, ids);
            }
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
    counts: ?*Counts,
    askers: []sieves.Asker,

    fn next(op: *Scan) Error!?Chunk {
        const ctx = op.base.ctx;
        while (try op.reader.vtable.next(op.reader.context, ctx, ctx.batch_rows)) |rows| {
            ctx.order = rows.order;
            Counts.add(op.counts, .given, rows.length);
            _ = (ctx.rows_total orelse &ctx.rows_read).fetchAdd(rows.length, .monotonic);
            _ = op.base.arena.reset(.retain_capacity);
            var chunk: Chunk = .{ .columns = rows.columns, .length = rows.length, .order = rows.order };
            try askAll(op.askers, &op.base, &chunk);
            if (chunk.length > 0) return chunk;
            try ctx.check();
        }
        return null;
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

fn askAll(askers: []sieves.Asker, base: *Base, chunk: *Chunk) Error!void {
    for (askers) |*a| {
        const chosen = try a.choose(base.arena.allocator(), chunk.columns, chunk.rows, chunk.length) orelse continue;
        chunk.rows = chosen;
        chunk.length = chosen.len;
    }
}

fn askersOf(arena: Allocator, all: []const Node.Sieve, ids: []const Id) Allocator.Error![]sieves.Asker {
    const out = try arena.alloc(sieves.Asker, all.len);
    for (out, all) |*a, s| a.* = .{ .sieve = @ptrCast(@alignCast(s.keys)), .at = std.mem.indexOfScalar(Id, ids, s.column.id).?, .passes_null = s.passes_null };
    return out;
}

const Filter = struct {
    base: Base,
    input: Operator,
    /// Asked after the conditions
    askers: []sieves.Asker,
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
            try askAll(op.askers, &op.base, &chunk);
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
        return .{ .columns = columns, .length = chunk.length, .order = chunk.order };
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
    fn open(context: *const anyopaque, _: *Context, _: Source.Request) Error!Reader {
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
    fn table(context: *const anyopaque, _: Allocator, _: []const []const u8, _: ?i64) plan.catalog.Error!?plan.Table {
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
        // A column that is there twice, of which ROLLUP takes one away
        .{ "select coalesce(b, -1) from (select k as a, k as b from (select x % 2 as k from t) u) v group by rollup (a, b)", &[_]i64{ -1, -1, -1, 0, 1 } },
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
        // The text has no fixed length, and no row on the right has a key
        .{ "select x from (select x, 'n' || x as s from t) l join (values (null::varchar, 1)) r(z, y) on s = z and x = y", &[_]i64{} },
        .{ "select x from (select x, 'n' || x as s from t) l join (values ('n1', 1), ('n2', 1)) r(z, y) on s = z and x = y", &[_]i64{1} },
        .{ "select count(*) from (select nullif(x, 3) as x from t) l join (values (null), (5)) r(y) on x is not distinct from y", &[_]i64{2} },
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
        .{ "select unnest([x, x + 10, null])::bigint from t where x < 2 order by 1 nulls last limit 4", &[_]i64{ 0, 1, 10, 11 } },
        .{ "select coalesce(unnest([x]), -1) + coalesce(unnest([1, 2]), 0) from t where x < 2", &[_]i64{ 1, 1, 2, 1 } },
        .{ "select n from (select unnest([[1, 2, 3], [], null, [4]]) as l) a, unnest(l) with ordinality as u(y, n) where y <> 2", &[_]i64{ 1, 3, 1 } },
        .{ "select x * 100 + y from t, unnest([x, 7]) u(y) where x between 2 and 3", &[_]i64{ 202, 207, 303, 307 } },
        .{ "select coalesce(y, -1)::bigint from t left join unnest(case when x = 1 then [5, 6] end) u(y) on y > 5 where x < 3", &[_]i64{ -1, 6, -1 } },
        .{ "select y from t a, lateral (select b.x + a.x as y from range(40) b(x) where b.x < a.x order by b.x desc limit 1) c where a.x < 4", &[_]i64{ 1, 3, 5 } },
        .{ "select (select sum(y) from range(40) b(x), (select b.x + a.x as y) c where b.x < 3)::bigint from t a where a.x < 3", &[_]i64{ 3, 6, 9 } },
        .{ "select coalesce(n, -1)::bigint from t a left join (select count(*) as n from range(40) b(x) where b.x < a.x) c on a.x > 1 where a.x < 4", &[_]i64{ -1, -1, 2, 3 } },
        .{ "select unnest([y * x + i for y, i in [3, null, 4] if y > 3])::bigint from t where x < 3", &[_]i64{ 3, 7, 11 } },
        .{ "select list_reduce([x, 2, 3], lambda a, y: a * 10 + y)::bigint from t where x in (1, 4)", &[_]i64{ 123, 423 } },
        .{ "select length(list_filter(list_transform([1, 2, 3], lambda y: [y, x]), lambda l: length(list_filter(l, lambda z: z > x)) > 0)) from t where x < 4", &[_]i64{ 3, 2, 1, 0 } },
        .{ "select coalesce(try(12 // (x - 2)), -1) from t where x < 5", &[_]i64{ -12, -6, -1, 6, 12 } },
        .{ "select length(array(select y from (values (1), (2)) b(y) where y <= x)) from t where x < 4", &[_]i64{ 0, 1, 2, 2 } },
        .{ "select x from t where (x % 5, x) in ((2, 7), (3, 7), (0, 10))", &[_]i64{ 7, 10 } },
        .{ "select columns(*) + 1 from (select x from t where x > 37) b", &[_]i64{ 39, 40 } },
        .{ "select x from t where x > all([35, x // 2, 36])", &[_]i64{ 37, 38, 39 } },
        .{ "select x from t limit 5% offset 1", &[_]i64{ 1, 2 } },
        .{ "select coalesce(x, -1) + y * 100 from (select x from t limit 2) positional join (values (1), (2), (3)) b(y)", &[_]i64{ 100, 201, 299 } },
        .{ "select count(x) from t using sample 7 rows", &[_]i64{7} },
        .{ "select count(*) from (select random() as r from t) where r >= 0 and r < 1 and r = r", &[_]i64{40} },
        .{ "select list_sum([x, 2, null])::bigint + list_count([x, null]) + length(list_concat([x], null, [1, 2])) from t where x < 3", &[_]i64{ 6, 7, 8 } },
        .{ "select coalesce(list_max(list_filter([1, x], lambda y: y > 1)), -1) from t where x < 4", &[_]i64{ -1, -1, 2, 3 } },
        .{ "select list_aggregate(range(x), 'quantile_disc', 0.5) from t where x between 3 and 5", &[_]i64{ 1, 1, 2 } },
        .{ "select unnest(list_reverse(generate_series(x, x + 2))) from t where x < 2", &[_]i64{ 2, 1, 0, 3, 2, 1 } },
        .{ "select list_reduce([]::bigint[], lambda a, y: a + y, x) from t where x < 2", &[_]i64{ 0, 1 } },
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
    try stopsAnywhere("select sum(try(100 // (x % 3)))::bigint from t", 1, 700);
    try stopsAnywhere("select list_mode(range(x)) + length(list_aggregate(range(x), 'string_agg', '-')) from t where x > 30", 9, 1500);
    try stopsAnywhere("select y * 100 + z from t, unnest(list_transform([x, 1, 2], lambda v: v + x)) u(y), (select max(b.x) as z from range(40) b(x) where b.x < y) c where x > 36", 9, 3000);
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

test "threads give the rows of one thread, and give everything back" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();
    const cases = [_][]const u8{
        "select range from range(3000) where range % 2 = 0",
        "select range * 2 from range(3000) limit 7 offset 1000",
        "select cast(sum(range % 7) as bigint) from range(3000)",
        "select range % 700, count(*) from range(30000) group by 1 order by 1",
        "select a.range from range(3000) a join range(1000, 5000) b on a.range = b.range",
        "select a.range + b.range from (select range from range(40) limit 30) a join range(3000) b on a.range = b.range % 32",
        "select range from range(3000) union all select range from range(500) where range > 3",
    };
    for (cases) |text| {
        var answers: [2]std.ArrayList(i64) = undefined;
        for (&answers, [_]usize{ 1, 8 }) |*answer, threads| {
            var ctx: Context = .init(std.testing.allocator);
            defer ctx.deinit();
            ctx.batch_rows = 16;
            ctx.threads = threads;
            ctx.io = threaded.io();
            var numbers: Numbers = .{ .batches = 0, .size = 0, .arena = .init(std.testing.allocator) };
            answer.* = try runTest(&numbers, &ctx, text);
            try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        }
        defer for (&answers) |*answer| answer.deinit(std.testing.allocator);
        try std.testing.expectEqualSlices(i64, answers[0].items, answers[1].items);
    }
}

test "a sort that does not fit goes to disk, in the same order" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/spill", .{tmp.sub_path});
    defer gpa.free(path);
    const cases = [_][]const u8{
        // Equal ones keep their order
        "select range from range(8000) order by range % 10",
        "select range from range(8000) order by (range * 7919 % 8000) || ' and more than twelve' desc",
        "select range from range(8000) order by range * 7919 % 1000, range desc limit 3000",
        "select cast(l[1] as bigint) from (select range as r, [range, 1] as l from range(8000)) order by r * 7919 % 8000",
    };
    for (cases) |text| {
        var answers: [3]std.ArrayList(i64) = undefined;
        // With the last, too many runs to merge at once
        for (&answers, [_]usize{ std.math.maxInt(usize), 512 << 10, 160 << 10 }) |*answer, limit| {
            var ctx: Context = .init(gpa);
            defer ctx.deinit();
            ctx.batch_rows = 32;
            ctx.memory_limit = limit;
            var spill: spills.Spill = .{ .io = std.testing.io, .path = path };
            ctx.spill = &spill;
            errdefer std.debug.print("{s} with {d}: {s}\n", .{ text, limit, if (ctx.fault) |f| f.message else "" });
            var numbers: Numbers = .{ .batches = 0, .size = 0, .arena = .init(gpa) };
            answer.* = try runTest(&numbers, &ctx, text);
            try std.testing.expectEqual(limit < 1 << 40, spill.written.load(.monotonic) > 0);
            try std.testing.expectEqual(0, spill.used.load(.monotonic));
            try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        }
        defer for (&answers) |*answer| answer.deinit(gpa);
        try std.testing.expectEqualSlices(i64, answers[0].items, answers[1].items);
        try std.testing.expectEqualSlices(i64, answers[0].items, answers[2].items);
    }
    // Each read and write fails once
    var at: usize = 0;
    while (true) : (at += 1) {
        var ctx: Context = .init(gpa);
        defer ctx.deinit();
        ctx.batch_rows = 256;
        ctx.memory_limit = 256 << 10;
        var spill: spills.Spill = .{ .io = std.testing.io, .path = path, .fail_at = at };
        ctx.spill = &spill;
        var numbers: Numbers = .{ .batches = 0, .size = 0, .arena = .init(gpa) };
        const result = runTest(&numbers, &ctx, cases[0]);
        try std.testing.expectEqual(0, spill.used.load(.monotonic));
        try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        if (result) |found| {
            var rows = found;
            rows.deinit(gpa);
            break;
        } else |err| {
            try std.testing.expectEqual(error.Failed, err);
            try std.testing.expect(std.mem.endsWith(u8, ctx.fault.?.message, "the disk failed"));
        }
    }
    try std.testing.expect(at > 50);
}

test "rows that do not fit go to disk" {
    const gpa = std.testing.allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}/spill", .{tmp.sub_path});
    defer gpa.free(path);
    const cases = [_][]const u8{
        "select range % 12000 + 100000 * count(*) from range(16000) group by range % 12000",
        "select distinct (range * 7) % 16000 from range(20000)",
        "select length(k) + 10 * cast(sum(n) as bigint) from (select 'a longer text ' || (range % 5000) as k, range as n from range(9000)) group by k",
        // Need all rows of a group, in order
        "select list(range)[2] + count(distinct range % 5) from range(12000) group by range % 6000",
        "select a.range + length(s) from range(20000) a join (select range * 3 as k, 'text of ' || range as s from range(9000)) b on a.range = b.k",
        "select a.range + coalesce(length(s), 100000) from range(9000) a left join (select range * 3 as k, 'text of ' || range as s from range(9000)) b on a.range = b.k and b.k % 2 = 0",
        "select coalesce(a.range, -k) + coalesce(length(s), 100000) from range(9000) a full join (select range * 3 as k, 'text of ' || range as s from range(9000)) b on a.range = b.k",
        "select a.range from range(9000) a where exists (select 1 from (select range * 3 as k, 'text of ' || range as s from range(9000)) b where a.range = b.k)",
        "select range + cast(sum(range) over (partition by range % 5000 order by range) as bigint) + 7 * row_number() over (partition by range % 5000, range % 2 order by range desc) from range(15000)",
        "with w as materialized (select range as n, 'text of ' || range as s from range(12000)) select n + length(s) from w union all select n - length(s) from w",
        "select a.range from range(9000) a where not exists (select 1 from (select range * 3 as k, 'text of ' || range as s from range(9000)) b where a.range = b.k)",
        "select 10 * count(*) + grouping(a, b) from (select range % 3000 as a, range % 4 as b from range(12000)) group by grouping sets ((a), (a, b), (b), ())",
    };
    for (cases) |text| {
        var answers: [3]std.ArrayList(i64) = undefined;
        for (&answers, [_]usize{ 1, 1, 4 }, 0..) |*answer, threads, i| {
            var ctx: Context = .init(gpa);
            defer ctx.deinit();
            ctx.batch_rows = 256;
            ctx.threads = threads;
            ctx.io = threaded.io();
            var spill: spills.Spill = .{ .io = threaded.io(), .path = path };
            ctx.spill = &spill;
            if (i > 0) ctx.memory_limit = threads * 640 << 10;
            errdefer std.debug.print("{s} with {d}: {s}\n", .{ text, threads, if (ctx.fault) |f| f.message else "" });
            var numbers: Numbers = .{ .batches = 0, .size = 0, .arena = .init(gpa) };
            answer.* = try runTest(&numbers, &ctx, text);
            std.mem.sort(i64, answer.items, {}, std.sort.asc(i64));
            if (threads == 1) try std.testing.expectEqual(i > 0, spill.written.load(.monotonic) > 0);
            try std.testing.expectEqual(0, spill.used.load(.monotonic));
            try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        }
        defer for (&answers) |*answer| answer.deinit(gpa);
        try std.testing.expectEqualSlices(i64, answers[0].items, answers[1].items);
        try std.testing.expectEqualSlices(i64, answers[0].items, answers[2].items);
    }
    // Reads and writes fail, on one thread and on several
    var at: usize = 0;
    while (at < 400) : (at += 1 + at) for ([_][]const u8{ cases[0], cases[1], cases[6], cases[8], cases[9] }) |text| for ([_]usize{ 1, 4 }) |threads| {
        var ctx: Context = .init(gpa);
        defer ctx.deinit();
        ctx.batch_rows = 1024;
        ctx.threads = threads;
        ctx.io = threaded.io();
        ctx.memory_limit = threads * 768 << 10;
        var spill: spills.Spill = .{ .io = threaded.io(), .path = path, .fail_at = at };
        ctx.spill = &spill;
        var numbers: Numbers = .{ .batches = 0, .size = 0, .arena = .init(gpa) };
        errdefer std.debug.print("{s} with {d}, call {d} fails: {s}\n", .{ text, threads, at, if (ctx.fault) |f| f.message else "" });
        const result = runTest(&numbers, &ctx, text);
        try std.testing.expectEqual(0, spill.used.load(.monotonic));
        try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));
        if (result) |found| {
            var rows = found;
            rows.deinit(gpa);
            try std.testing.expect(spill.calls.load(.monotonic) <= at);
        } else |err| {
            try std.testing.expectEqual(error.Failed, err);
            try std.testing.expect(std.mem.endsWith(u8, ctx.fault.?.message, "the disk failed"));
        }
    };
}
