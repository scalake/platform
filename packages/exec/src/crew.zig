//! Threads that work on one query together.
//!
//! A part of a plan that can be split has one set of operators for each thread.
//! They take the pieces of a table from a common list, so a fast thread takes
//! more. What needs all rows first, such as the right side of a join, is a step:
//! the whole crew works on one step after the other, and then on the rows that
//! come out.

const std = @import("std");
const columnar = @import("columnar");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Array = columnar.Array;
const Base = operators.Base;
const Chunk = operators.Chunk;
const Context = operators.Context;
const Error = operators.Error;
const Operator = operators.Operator;

pub const Crew = struct {
    /// Of the thread that asks for the rows
    ctx: *Context,
    /// One for each thread, for steps
    contexts: []const *Context,
    /// All that there are
    all: std.ArrayList(*Context) = .empty,
    stop: operators.Stop,

    pub fn init(ctx: *Context, arena: Allocator) Allocator.Error!*Crew {
        const crew = try arena.create(Crew);
        crew.* = .{ .ctx = ctx, .contexts = &.{}, .stop = .{ .around = ctx.stop } };
        crew.contexts = try crew.more(arena, ctx.threads);
        return crew;
    }

    /// Contexts for as many threads. Two threads never use the same one.
    pub fn more(crew: *Crew, arena: Allocator, count: usize) Allocator.Error![]const *Context {
        const ctx = crew.ctx;
        const contexts = try arena.alloc(*Context, count);
        try crew.all.ensureUnusedCapacity(arena, count);
        for (contexts) |*slot| {
            const c = try arena.create(Context);
            slot.* = c;
            crew.all.appendAssumeCapacity(c);
            c.* = .init(ctx.allocator());
            c.is_part = true;
            c.whole = ctx.whole orelse ctx;
            c.spill = ctx.spill;
            c.zone = ctx.zone;
            c.now = ctx.now;
            c.io = ctx.io;
            c.batch_rows = ctx.batch_rows;
            c.cancel = ctx.cancel;
            c.stop = &crew.stop;
            c.pruned = ctx.pruned;
            c.analyze = ctx.analyze;
            c.rows_total = ctx.rows_total orelse &ctx.rows_read;
        }
        return contexts;
    }

    pub fn deinit(crew: *Crew) void {
        for (crew.all.items) |c| c.deinit();
    }

    /// Calls `f(context, i)` for each `i` below `count`, at the same time. If there
    /// are not enough threads, some are not called: the others find their work.
    /// `contexts` have what was said about a failure.
    pub fn run(crew: *Crew, contexts: []const *Context, context: anytype, comptime f: fn (@TypeOf(context), usize) Error!void) Error!void {
        const Work = struct {
            crew: *Crew,
            context: @TypeOf(context),
            err: ?Error = null,

            fn go(w: *@This(), i: usize) void {
                f(w.context, i) catch |err| {
                    w.err = err;
                    w.crew.stop.flag.store(true, .monotonic);
                };
            }
        };
        const gpa = crew.ctx.allocator();
        const count = contexts.len;
        const works = try gpa.alloc(Work, count);
        defer gpa.free(works);
        const threads = try gpa.alloc(std.Thread, count);
        defer gpa.free(threads);
        @memset(works, .{ .crew = crew, .context = context });
        var started: usize = 1;
        while (started < count) : (started += 1) {
            threads[started] = std.Thread.spawn(.{}, Work.go, .{ &works[started], started }) catch break;
        }
        works[0].go(0);
        for (threads[1..started]) |t| t.join();
        // The others only stopped because of the first
        for (works, 0..) |w, i| if (w.err) |err| if (err != error.Canceled) return crew.ctx.adopt(contexts[i], err);
        for (works) |w| if (w.err) |err| return err;
    }
};

/// Something that the crew does before rows come out
pub const Step = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, crew: *Crew) Error!void,

    pub fn of(comptime T: type, self: *T) Step {
        return .{ .context = self, .run = struct {
            fn f(context: *anyopaque, crew: *Crew) Error!void {
                return T.prepare(@ptrCast(@alignCast(context)), crew);
            }
        }.f };
    }
};

/// Something that threads share, closed after their operators
pub const Common = struct {
    context: *anyopaque,
    close: *const fn (context: *anyopaque) void,

    pub fn of(comptime T: type, self: *T) Common {
        return .{ .context = self, .close = struct {
            fn f(context: *anyopaque) void {
                T.close(@ptrCast(@alignCast(context)));
            }
        }.f };
    }
};

/// Operators that give all rows together, each for one thread.
///
/// Every chunk has an `order`. An operator gives them ascending, and no two have
/// the same: in this order the rows are those of a single thread. Only where rows
/// without a partner in an outer join come depends on the size of the pieces.
pub const Pipe = struct {
    operators: []Operator,
    /// Those of the operators
    contexts: []const *Context,
    /// All orders are below the sum of these. Known after the steps.
    orders: []const *const u64,

    pub fn close(p: Pipe) void {
        for (p.operators) |o| o.close();
    }
};

/// What is built for one crew
pub const Builder = struct {
    crew: *Crew,
    /// Only while operators are built
    arena: Allocator,
    steps: std.ArrayList(Step) = .empty,
    commons: std.ArrayList(Common) = .empty,

    /// To build something that is not split. It may have a
    /// crew of its own.
    pub fn alone(b: *Builder) Allocator.Error!*Context {
        const ctx = (try b.crew.more(b.arena, 1))[0];
        ctx.threads = b.crew.ctx.threads;
        ctx.shared = try b.crew.ctx.shared.clone(b.arena);
        return ctx;
    }

    pub fn close(b: *Builder) void {
        var i = b.commons.items.len;
        while (i > 0) : (i -= 1) b.commons.items[i - 1].close(b.commons.items[i - 1].context);
        b.crew.deinit();
    }
};

/// Hands on the chunks of all threads, in their order
pub const Gather = struct {
    base: Base,
    builder: Builder,
    pipe: Pipe,
    state: enum { new, alone, together } = .new,
    queues: []Queue = &.{},
    /// One for each queue. The first `started` run.
    threads: []std.Thread = &.{},
    started: usize = 0,
    /// The rows that were handed out last
    last: ?Item = null,

    const Item = struct { arena: std.heap.ArenaAllocator, chunk: Chunk };

    /// From one thread to the one that asks for the rows
    const Queue = struct {
        mutex: Io.Mutex = .init,
        /// The reader waits for a chunk, or the end
        came: Io.Condition = .init,
        /// The thread waits for room
        taken: Io.Condition = .init,
        items: [room]Item = undefined,
        first: usize = 0,
        count: usize = 0,
        /// The memory of the items
        bytes: usize = 0,
        done: bool = false,
        err: ?Error = null,
        /// Of the reader alone: the next chunk
        head: ?Item = null,
        /// Of the reader alone: nothing comes after `head`
        ended: bool = false,

        /// So many chunks of a thread wait at most
        const room = 16;

        /// Null after the last
        fn take(q: *Queue, io: Io) ?Item {
            q.mutex.lockUncancelable(io);
            defer q.mutex.unlock(io);
            while (q.count == 0) {
                if (q.done) return null;
                q.came.waitUncancelable(io, &q.mutex);
            }
            const item = q.items[q.first];
            q.first = (q.first + 1) % room;
            q.count -= 1;
            q.bytes -= item.arena.queryCapacity();
            // The thread sleeps until there is enough to do. If its chunks are
            // large, that may be one.
            if (q.count == room / 2 or q.count == 0) q.taken.signal(io);
            return item;
        }

        /// `most`: bytes that may wait
        fn put(q: *Queue, io: Io, ctx: *const Context, item: Item, most: usize) error{Canceled}!void {
            q.mutex.lockUncancelable(io);
            defer q.mutex.unlock(io);
            const bytes = item.arena.queryCapacity();
            // One always has room, or nothing would go on
            while (q.count == room or (q.count > 0 and q.bytes + bytes > most)) {
                // First, as `close` signals only once after it has set the flag
                try ctx.check();
                q.taken.waitUncancelable(io, &q.mutex);
            }
            q.items[(q.first + q.count) % room] = item;
            q.count += 1;
            q.bytes += bytes;
            if (q.count == 1) q.came.signal(io);
        }

        fn end(q: *Queue, io: Io, err: ?Error) void {
            q.mutex.lockUncancelable(io);
            defer q.mutex.unlock(io);
            q.err = err;
            q.done = true;
            q.came.signal(io);
        }
    };

    pub fn init(ctx: *Context, builder: Builder, pipe: Pipe) Gather {
        return .{ .base = .init(ctx), .builder = builder, .pipe = pipe };
    }

    pub fn close(op: *Gather) void {
        if (op.started > 0) {
            const io = op.base.ctx.io.?;
            op.builder.crew.stop.flag.store(true, .monotonic);
            for (op.queues) |*q| {
                q.mutex.lockUncancelable(io);
                q.taken.signal(io);
                q.mutex.unlock(io);
            }
            for (op.threads[0..op.started]) |t| t.join();
        }
        for (op.queues) |*q| {
            if (q.head) |*item| item.arena.deinit();
            for (0..q.count) |i| q.items[(q.first + i) % Queue.room].arena.deinit();
        }
        if (op.last) |*last| last.arena.deinit();
        op.base.ctx.allocator().free(op.queues);
        op.base.ctx.allocator().free(op.threads);
        op.pipe.close();
        op.builder.close();
    }

    pub fn next(op: *Gather) Error!?Chunk {
        const crew = op.builder.crew;
        if (op.state == .new) {
            for (op.builder.steps.items) |step| try step.run(step.context, crew);
            var orders: u64 = 0;
            for (op.pipe.orders) |o| orders += o.*;
            const count: usize = @intCast(@min(op.pipe.operators.len, orders));
            op.state = .alone;
            if (count > 1) try op.start(count);
        }
        if (op.state == .alone) return op.pipe.operators[0].next() catch |err| return op.base.ctx.adopt(op.pipe.contexts[0], err);

        if (op.last) |*last| last.arena.deinit();
        op.last = null;
        const io = op.base.ctx.io.?;
        // The first in order is known once each thread has one or has ended
        var best: ?usize = null;
        var lowest: u64 = std.math.maxInt(u64);
        for (op.queues, 0..) |*q, i| {
            if (q.head == null and !q.ended) {
                q.head = q.take(io);
                q.ended = q.head == null;
            }
            // Its thread has ended, so the order is that of the rows that it failed at
            const order = if (q.head) |item| item.chunk.order else if (q.err != null) op.pipe.contexts[i].order else continue;
            if (best == null or order < lowest) {
                best = i;
                lowest = order;
            }
        }
        const i = best orelse return null;
        const q = &op.queues[i];
        op.last = q.head orelse return op.base.ctx.adopt(op.pipe.contexts[i], q.err.?);
        q.head = null;
        return op.last.?.chunk;
    }

    fn start(op: *Gather, count: usize) Error!void {
        const gpa = op.base.ctx.allocator();
        op.threads = try gpa.alloc(std.Thread, count);
        op.queues = try gpa.alloc(Queue, count);
        for (op.queues) |*q| q.* = .{};
        for (op.threads, 0..) |*t, i| {
            t.* = std.Thread.spawn(.{}, work, .{ op, i }) catch {
                // The others find their work. Without any, this one does all.
                if (i == 0) return;
                for (op.queues[i..]) |*q| q.ended = true;
                break;
            };
            op.started = i + 1;
        }
        op.state = .together;
    }

    fn work(op: *Gather, i: usize) void {
        op.queues[i].end(op.base.ctx.io.?, if (op.fill(i)) null else |err| err);
    }

    fn fill(op: *Gather, i: usize) Error!void {
        const ctx = op.pipe.contexts[i];
        // All that waits together takes an eighth of the memory at most
        const most = ctx.whole.?.memory_limit / 8 / op.queues.len;
        while (try op.pipe.operators[i].next()) |chunk| {
            if (chunk.length == 0) continue;
            // The operator uses its memory again
            var item: Item = .{ .arena = .init(ctx.allocator()), .chunk = undefined };
            errdefer item.arena.deinit();
            item.chunk = try copied(ctx, item.arena.allocator(), chunk);
            try op.queues[i].put(op.base.ctx.io.?, ctx, item, most);
        }
    }
};

/// Gives the rows of one operator to several threads, in small pieces: each of
/// them may find many partners in the joins that follow.
pub const Spread = struct {
    ctx: *Context,
    input: Operator,
    mutex: Io.Mutex = .init,
    chunk: ?Chunk = null,
    /// How much of `chunk` was given
    at: usize = 0,
    order: u64 = 0,
    err: ?Error = null,
    done: bool = false,

    pub fn close(s: *Spread) void {
        s.input.close();
    }

    fn take(s: *Spread, own: *Context, arena: Allocator) Error!?Chunk {
        const io = own.io.?;
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        own.order = s.order;
        if (s.err) |err| return own.adopt(s.ctx, err);
        while (s.chunk == null or s.at == s.chunk.?.length) {
            if (s.done) return null;
            const found = s.input.next() catch |err| {
                s.err = err;
                return own.adopt(s.ctx, err);
            };
            // The rows before are gone, whatever comes
            s.chunk = found;
            s.at = 0;
            s.done = found == null;
        }
        const chunk = s.chunk.?;
        const count = @min(chunk.length - s.at, @max(1, own.batch_rows / 16));
        const rows = try arena.alloc(u32, count);
        for (rows, s.at..) |*row, i| row.* = if (chunk.rows) |all| all[i] else @intCast(i);
        s.at += count;
        defer s.order += 1;
        return try copied(own, arena, .{ .columns = chunk.columns, .rows = rows, .length = count, .order = s.order });
    }
};

/// One thread's end of `Spread`
pub const SpreadReader = struct {
    base: Base,
    spread: *Spread,

    pub fn next(op: *SpreadReader) Error!?Chunk {
        return op.spread.take(op.base.ctx, op.base.arena.allocator());
    }
    pub fn close(_: *SpreadReader) void {}
};

/// The rows of a chunk that count, in memory of their own
pub fn copied(ctx: *Context, arena: Allocator, chunk: Chunk) Error!Chunk {
    const picks = try arena.alloc(columnar.Pick, chunk.length);
    for (picks, 0..) |*pick, i| pick.* = .{ .row = if (chunk.rows) |rows| rows[i] else @intCast(i) };
    const columns = try arena.alloc(Array, chunk.columns.len);
    for (columns, chunk.columns) |*c, from| c.* = columnar.copy(arena, from.type, &.{from}, picks) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ValueTooLong => return ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
    };
    return .{ .columns = columns, .length = chunk.length, .order = chunk.order };
}
