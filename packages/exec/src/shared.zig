//! WITH: rows that are computed once and read more than once.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const keys = @import("keys.zig");
const operators = @import("operators.zig");
const spill = @import("spill.zig");
const Crew = @import("crew.zig").Crew;
const sets = @import("sets.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Base = operators.Base;
const Chunk = operators.Chunk;
const Context = operators.Context;
const DataType = types.DataType;
const Error = operators.Error;
const Operator = operators.Operator;

pub const Map = std.AutoHashMapUnmanaged(usize, *Shared);

/// Chunks that stay
const Kept = struct {
    arena: std.heap.ArenaAllocator,
    chunks: std.ArrayList(Chunk) = .empty,

    fn init(ctx: *Context) Kept {
        return .{ .arena = .init(ctx.allocator()) };
    }

    fn add(k: *Kept, ctx: *Context, scratch: Allocator, column_types: []const DataType, chunk: Chunk, chosen: ?[]const u32) Error!Chunk {
        const arena = k.arena.allocator();
        const picks = try scratch.alloc(columnar.Pick, if (chosen) |c| c.len else chunk.length);
        for (picks, 0..) |*pick, i| {
            const n = if (chosen) |c| c[i] else i;
            pick.* = .{ .row = if (chunk.rows) |rows| rows[n] else @intCast(n) };
        }
        const columns = try arena.alloc(Array, column_types.len);
        for (columns, chunk.columns, column_types) |*c, from, t| c.* = columnar.copy(arena, t, &.{from}, picks) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
        };
        const out: Chunk = .{ .columns = columns, .length = picks.len };
        try k.chunks.append(arena, out);
        return out;
    }
};

pub const Shared = struct {
    base: Base,
    /// Null for the rows of a loop: they are all there
    input: ?sets.Input,
    types: []const DataType,
    kept: Kept,
    /// The chunks after those, once memory is short. Each reader reads for itself.
    file: ?spill.File = null,
    /// With one reader nothing needs to be kept.
    readers: usize = 0,
    /// The number of chunks, once `prepare` was called
    orders: u64 = 0,
    done: bool = false,
    /// Around `prepare`: crews in different threads may need the same rows
    mutex: std.Io.Mutex = .init,

    pub fn init(ctx: *Context, arena: Allocator, input: ?sets.Input, columns: []const plan.logical.Column) Allocator.Error!Shared {
        const out = try arena.alloc(DataType, columns.len);
        for (out, columns) |*t, c| t.* = c.type;
        return .{ .base = .init(ctx), .input = input, .types = out, .kept = .init(ctx) };
    }

    pub fn close(s: *Shared) void {
        if (s.input) |input| input.operator.close();
        s.kept.arena.deinit();
        if (s.file) |*file| file.close(s.base.ctx.allocator());
        s.base.arena.deinit();
    }

    /// Computes all rows, for readers on several threads
    pub fn prepare(s: *Shared, _: *Crew) Error!void {
        const io = s.base.ctx.io.?;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        while (s.input != null and try s.more()) try s.base.ctx.check();
        s.orders = s.count();
    }

    fn count(s: *const Shared) usize {
        return s.kept.chunks.items.len + if (s.file) |file| file.chunks.items.len else 0;
    }

    /// Chunk `i`, or null after the last. One from the file lives in the arena of `reader`.
    fn get(s: *Shared, reader: *Base, i: usize) Error!?Chunk {
        while (i >= s.count()) {
            if (s.input == null) return null;
            if (s.readers == 1) return s.fetch();
            if (!try s.more()) return null;
        }
        const kept = s.kept.chunks.items;
        if (i < kept.len) return kept[i];
        _ = reader.arena.reset(reader.ctx.retained());
        return try s.file.?.read(reader.ctx, reader.arena.allocator(), i - kept.len, s.types);
    }

    /// The next rows of the input. They live until the next call.
    fn fetch(s: *Shared) Error!?Chunk {
        while (!s.done) {
            _ = s.base.arena.reset(s.base.ctx.retained());
            const chunk = try s.input.?.next(s.base.arena.allocator()) orelse {
                s.done = true;
                break;
            };
            if (chunk.length > 0) return chunk;
        }
        return null;
    }

    /// Keeps one more chunk. False if there is none.
    fn more(s: *Shared) Error!bool {
        const chunk = try s.fetch() orelse return false;
        const ctx = s.base.ctx;
        const scratch = s.base.arena.allocator();
        // Readers may use the chunks that are there, so they stay.
        if (s.file == null and ctx.isCrowded(s.kept.arena.queryCapacity(), 4)) s.file = try .create(ctx, ctx.spill.?);
        const file = if (s.file) |*file| file else {
            _ = try s.kept.add(ctx, scratch, s.types, chunk, null);
            return true;
        };
        const picks = try scratch.alloc(columnar.Pick, chunk.length);
        for (picks, 0..) |*pick, i| pick.* = .{ .row = if (chunk.rows) |rows| rows[i] else @intCast(i) };
        const columns = try scratch.alloc(Array, s.types.len);
        for (columns, chunk.columns, s.types) |*c, from, t| c.* = columnar.copy(scratch, t, &.{from}, picks) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
        };
        try file.write(ctx, scratch, columns, chunk.length, 0);
        return true;
    }
};

pub const Reader = struct {
    base: Base,
    shared: *Shared,
    at: usize = 0,

    pub fn next(op: *Reader) Error!?Chunk {
        const chunk = try op.shared.get(&op.base, op.at) orelse return null;
        op.at += 1;
        return chunk;
    }
    pub fn close(_: *Reader) void {}
};

/// Of rows that are all there
pub const PartReader = struct {
    base: Base,
    shared: *Shared,
    /// The next chunk that nobody took
    at: *std.atomic.Value(usize),

    pub fn next(op: *PartReader) Error!?Chunk {
        const i = op.at.fetchAdd(1, .monotonic);
        // All are there, so this changes nothing that others look at
        if (i >= op.shared.orders) return null;
        var chunk = (try op.shared.get(&op.base, i)).?;
        chunk.order = i;
        op.base.ctx.order = i;
        return chunk;
    }
    pub fn close(_: *PartReader) void {}
};

pub const With = struct {
    base: Base,
    shared: *Shared,
    input: Operator,

    pub fn next(op: *With) Error!?Chunk {
        return op.input.next();
    }
    pub fn close(op: *With) void {
        op.input.close();
        op.shared.close();
    }
};

/// WITH RECURSIVE
pub const Recursive = struct {
    base: Base,
    node: Node,
    first: sets.Input,
    /// What `step` may read. The rows that came last are in it as well.
    around: Map,
    last: *Shared,
    fresh: Kept,
    /// The operators of the current round
    round: std.heap.ArenaAllocator,
    step: ?sets.Input = null,
    is_first: bool = true,
    /// Without ALL: the rows that were there
    table: keys.Table,

    const Node = @FieldType(plan.logical.Node, "recursive");

    pub fn init(ctx: *Context, arena: Allocator, first: sets.Input, node: Node) Error!Recursive {
        var around = try ctx.shared.clone(arena);
        // Each round reads them from the start
        var others = around.valueIterator();
        while (others.next()) |other| other.*.readers += 2;
        const last = try arena.create(Shared);
        last.* = try .init(ctx, arena, null, node.columns);
        try around.put(arena, node.index, last);
        return .{
            .base = .init(ctx),
            .node = node,
            .first = first,
            .around = around,
            .last = last,
            .fresh = .init(ctx),
            .round = .init(ctx.allocator()),
            .table = .{ .gpa = ctx.allocator() },
        };
    }

    pub fn close(op: *Recursive) void {
        if (op.step) |step| step.operator.close();
        op.round.deinit();
        op.fresh.arena.deinit();
        op.last.close();
        op.table.deinit();
        op.first.operator.close();
    }

    pub fn next(op: *Recursive) Error!?Chunk {
        const ctx = op.base.ctx;
        while (true) {
            try ctx.check();
            _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            const scratch = op.base.arena.allocator();
            const from = if (op.is_first) op.first else op.step orelse return null;
            if (try from.next(scratch)) |chunk| {
                if (chunk.length == 0) continue;
                const chosen = if (op.node.all) null else try op.onlyNew(scratch, chunk);
                if (chosen) |c| if (c.len == 0) continue;
                return try op.fresh.add(ctx, scratch, op.last.types, chunk, chosen);
            }
            op.is_first = false;
            if (op.step) |step| step.operator.close();
            op.step = null;
            if (op.fresh.chunks.items.len == 0) return null;
            op.last.kept.arena.deinit();
            op.last.kept = op.fresh;
            op.fresh = .init(ctx);

            _ = op.round.reset(.{ .retain_with_limit = 1 << 20 });
            const arena = op.round.allocator();
            ctx.shared = try op.around.clone(arena);
            defer ctx.shared = .empty;
            const step = try operators.build(ctx, arena, op.node.step.node);
            errdefer step.close();
            op.step = .{ .operator = step, .at = try operators.places(arena, step.ids, op.node.step.columns) };
        }
    }

    fn onlyNew(op: *Recursive, scratch: Allocator, chunk: Chunk) Error![]const u32 {
        const ctx = op.base.ctx;
        const picks = try scratch.alloc(columnar.Pick, chunk.length);
        for (picks, 0..) |*pick, i| pick.* = .{ .row = if (chunk.rows) |rows| rows[i] else @intCast(i) };
        const columns = try scratch.alloc(?Array, chunk.columns.len);
        var ev = op.base.evaluator();
        for (columns, chunk.columns, op.last.types) |*c, from, t| c.* = ev.gather(t, &.{from}, picks) catch |err| return op.base.failed(&ev, err);
        const numbers = try scratch.alloc(u32, chunk.length);
        var before = op.table.count;
        op.table.findAll(try keys.encodeAll(scratch, null, columns, op.last.types, chunk.length), numbers) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyGroups => return ctx.fail(.{ .start = 0, .end = 0 }, "there are more than 4 billion different rows", .{}),
        };
        var out: std.ArrayList(u32) = .empty;
        for (numbers, 0..) |number, i| if (number == before) {
            try out.append(scratch, @intCast(i));
            before += 1;
        };
        return out.items;
    }
};
