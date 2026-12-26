//! Window functions. All rows are kept, and come out in the order they came in.
//!
//! If memory is short and all calls divide the rows by the same expression, the
//! rows go to disk by its hash. Each part then runs by itself, one after the other.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const aggregates = @import("aggregates.zig");
const eval = @import("eval.zig");
const group = @import("group.zig");
const keys = @import("keys.zig");
const operators = @import("operators.zig");
const sort = @import("sort.zig");
const spill = @import("spill.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Base = operators.Base;
const Chunk = operators.Chunk;
const Context = operators.Context;
const DataType = types.DataType;
const Error = operators.Error;
const Expr = plan.logical.Expr;
const Operator = operators.Operator;
const Order = plan.logical.Order;
const Pick = columnar.Pick;
const Value = types.Value;
const WindowCall = plan.logical.WindowCall;

/// The values of an expression, one array a chunk
const Parts = std.ArrayList(Array);

pub const Window = struct {
    base: Base,
    input: Operator,
    input_types: []const DataType,
    /// Holds the rows and the results
    kept: std.heap.ArenaAllocator,
    columns: []Parts,
    lengths: std.ArrayList(usize) = .empty,
    sorts: []Sort,
    calls: []Call,
    /// The next chunk to give and its first row. Null until all rows came.
    at: ?struct { part: usize, row: usize } = null,

    window_calls: []const WindowCall,
    /// What all calls divide the rows by. Without any the rows stay together.
    common: []const Expr,
    row_count: u64 = 0,
    /// How often the rows were divided
    depth: u32 = 0,
    /// The rows on disk, and those that go there next
    files: ?spill.Parts = null,
    pieces: std.ArrayList(spill.Parts.Piece) = .empty,
    /// The window of the current file. It lives in `of_file`.
    inner: ?Operator = null,
    of_file: std.heap.ArenaAllocator,
    file: usize = 0,

    const file_count = 16;

    pub fn init(ctx: *Context, arena: Allocator, input: Operator, calls: []const WindowCall, input_types: []const DataType) Allocator.Error!Window {
        var sorts: std.ArrayList(Sort) = .empty;
        const own = try arena.alloc(Call, calls.len);
        for (own, calls) |*c, call| {
            const n = for (sorts.items, 0..) |s, i| {
                if (s.is(call)) break i;
            } else sorts.items.len;
            if (n == sorts.items.len) try sorts.append(arena, try .init(ctx, arena, call));
            const arguments = try arena.alloc(Parts, call.arguments.len);
            @memset(arguments, .empty);
            c.* = .{ .call = call, .sort = n, .arguments = arguments };
        }
        const columns = try arena.alloc(Parts, input_types.len);
        @memset(columns, .empty);
        return .{ .base = .init(ctx), .input = input, .input_types = input_types, .kept = .init(ctx.allocator()), .columns = columns, .sorts = sorts.items, .calls = own, .window_calls = calls, .common = if (ctx.spill == null) &.{} else try commonOf(arena, calls), .of_file = .init(ctx.allocator()) };
    }

    fn commonOf(arena: Allocator, calls: []const WindowCall) Allocator.Error![]const Expr {
        var out: std.ArrayList(Expr) = .empty;
        for (calls[0].partition_by) |e| {
            for (calls[1..]) |call| {
                for (call.partition_by) |other| {
                    if (plan.sameExpr(e, other)) break;
                } else break;
            } else try out.append(arena, e);
        }
        return out.items;
    }

    pub fn close(op: *Window) void {
        if (op.inner) |inner| inner.close();
        op.of_file.deinit();
        if (op.files) |*files| files.close();
        op.pieces.deinit(op.base.ctx.allocator());
        for (op.sorts) |*s| s.deinit();
        op.kept.deinit();
        op.input.close();
    }

    pub fn next(op: *Window) Error!?Chunk {
        const ctx = op.base.ctx;
        if (op.at == null) {
            while (try op.input.next()) |chunk| {
                try ctx.check();
                if (chunk.length == 0) continue;
                _ = op.base.arena.reset(ctx.retained());
                op.row_count += chunk.length;
                if (op.files != null) {
                    try op.putAside(chunk);
                    if (op.kept.queryCapacity() > ctx.memoryPart(32)) try op.write();
                    continue;
                }
                try op.add(chunk);
                if (op.common.len > 0 and op.isCrowded()) try op.toDisk();
            }
            if (op.files != null) try op.write();
            for (op.sorts) |*s| try s.finish();
            for (op.calls) |*c| {
                var run: Run = .{ .op = op, .call = c, .sort = &op.sorts[c.sort], .out = undefined, .scratch = .init(ctx.allocator()), .held = .init(ctx.allocator()) };
                defer run.deinit();
                try run.all();
            }
            op.at = .{ .part = 0, .row = 0 };
        }
        if (op.files != null) return op.nextOfFiles();
        const at = &op.at.?;
        if (at.part == op.lengths.items.len) return null;
        const n = op.lengths.items[at.part];
        const arena = op.base.arena.allocator();
        const out = try arena.alloc(Array, op.columns.len + op.calls.len);
        for (out[0..op.columns.len], op.columns) |*o, parts| o.* = parts.items[at.part];
        const picks = try arena.alloc(Pick, n);
        var ev = op.base.evaluator();
        for (out[op.columns.len..], op.calls) |*o, c| {
            for (picks, op.sorts[c.sort].places[at.row..][0..n]) |*pick, place| {
                pick.* = .{ .part = @intCast(place / ctx.batch_rows), .row = @intCast(place % ctx.batch_rows) };
            }
            o.* = ev.gather(c.call.column.type, c.results.items, picks) catch |err| return op.base.failed(&ev, err);
        }
        at.part += 1;
        at.row += n;
        return .{ .columns = out, .length = n };
    }

    fn isCrowded(op: *const Window) bool {
        var held = op.kept.queryCapacity();
        for (op.sorts) |*s| held += s.table.held() + s.sorter.held();
        // To sort, the places and the results
        const more = op.row_count * (24 * op.sorts.len + 32 * op.calls.len);
        return op.base.ctx.willBeCrowded(held, more, 1);
    }

    /// From now on all rows go to disk.
    fn toDisk(op: *Window) Error!void {
        const ctx = op.base.ctx;
        op.files = try .init(ctx, file_count);
        // What was computed for the rows is not needed, only they are.
        for (op.sorts) |*s| s.clear();
        for (op.lengths.items, 0..) |n, i| {
            _ = op.base.arena.reset(ctx.retained());
            const columns = try op.kept.allocator().alloc(Array, op.columns.len);
            for (columns, op.columns) |*c, parts| c.* = parts.items[i];
            try op.addPiece(columns, n);
        }
        try op.write();
        op.lengths = .empty;
        @memset(op.columns, .empty);
        for (op.calls) |*c| {
            @memset(c.arguments, .empty);
            c.* = .{ .call = c.call, .sort = c.sort, .arguments = c.arguments };
        }
    }

    fn putAside(op: *Window, chunk: Chunk) Error!void {
        const picks = try op.base.arena.allocator().alloc(Pick, chunk.length);
        for (picks, 0..) |*pick, i| pick.* = .{ .row = if (chunk.rows) |rows| rows[i] else @intCast(i) };
        const columns = try op.kept.allocator().alloc(Array, op.columns.len);
        for (columns, op.input_types, chunk.columns) |*c, t, from| c.* = try op.copy(t, from, picks);
        try op.addPiece(columns, chunk.length);
    }

    fn addPiece(op: *Window, columns: []const Array, n: usize) Error!void {
        const arena = op.base.arena.allocator();
        var ev = op.base.evaluator();
        var input = try op.base.input(op.input.ids, .{ .columns = columns, .length = n });
        const values = try arena.alloc(?Array, op.common.len);
        const column_types = try arena.alloc(DataType, op.common.len);
        for (values, column_types, op.common) |*v, *t, e| {
            v.* = ev.evaluate(e, &input) catch |err| return op.base.failed(&ev, err);
            t.* = e.type;
        }
        const encoded = try keys.encodeAll(arena, null, values, column_types, n);
        const part_of = try op.kept.allocator().alloc(u8, n);
        for (part_of, 0..) |*p, i| p.* = keys.partOf(encoded.get(i), op.depth, file_count);
        try op.pieces.append(op.base.ctx.allocator(), .{ .columns = columns, .part_of = part_of });
    }

    fn write(op: *Window) Error!void {
        const ctx = op.base.ctx;
        if (op.pieces.items.len > 0) {
            _ = op.base.arena.reset(ctx.retained());
            try op.files.?.writeAll(ctx, op.base.arena.allocator(), op.input_types, op.pieces.items, 0);
        }
        op.pieces.clearRetainingCapacity();
        _ = op.kept.reset(ctx.retained());
    }

    fn nextOfFiles(op: *Window) Error!?Chunk {
        const ctx = op.base.ctx;
        const files = &op.files.?;
        while (true) {
            if (op.inner) |inner| {
                if (try inner.next()) |chunk| return chunk;
                op.inner = null;
                inner.close();
            }
            if (op.file == file_count) return null;
            defer op.file += 1;
            const rows = files.files[op.file].rows;
            if (rows == 0) continue;
            _ = op.of_file.reset(.free_all);
            const arena = op.of_file.allocator();
            const reader = try arena.create(spill.FileReader);
            const self = try arena.create(Window);
            reader.* = .{ .base = .init(ctx), .file = files.take(op.file), .column_types = op.input_types };
            const input: Operator = .of(spill.FileReader, reader, op.input.ids);
            errdefer input.close();
            self.* = try .init(ctx, arena, input, op.window_calls, op.input_types);
            self.depth = op.depth + 1;
            // Nearly all have the same key: dividing them brings nothing.
            if (rows > op.row_count - op.row_count / 10) self.common = &.{};
            op.inner = .of(Window, self, &.{});
        }
    }

    fn copy(op: *Window, t: DataType, from: Array, picks: []const Pick) Error!Array {
        return columnar.copy(op.kept.allocator(), t, &.{from}, picks) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ValueTooLong => op.base.ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
        };
    }

    fn add(op: *Window, chunk: Chunk) Error!void {
        const ctx = op.base.ctx;
        const arena = op.base.arena.allocator();
        const kept = op.kept.allocator();
        const n = chunk.length;
        var ev = op.base.evaluator();
        var input = try op.base.input(op.input.ids, chunk);
        const straight = try arena.alloc(Pick, n);
        for (straight, 0..) |*pick, i| pick.* = .{ .row = @intCast(i) };
        const picks = try arena.alloc(Pick, n);
        for (picks, 0..) |*pick, i| pick.* = .{ .row = if (chunk.rows) |rows| rows[i] else @intCast(i) };
        const part: u32 = @intCast(op.lengths.items.len);
        try op.lengths.append(kept, n);
        for (op.columns, op.input_types, chunk.columns) |*parts, t, column| try parts.append(kept, try op.copy(t, column, picks));

        for (op.sorts) |*s| {
            const by = try arena.alloc(Array, 1 + s.order_by.len);
            const partitions = try arena.alloc(u32, n);
            @memset(partitions, 0);
            if (s.partition_by.len > 0) {
                const columns = try arena.alloc(?Array, s.partition_by.len);
                const column_types = try arena.alloc(DataType, columns.len);
                for (columns, column_types, s.partition_by) |*c, *t, e| {
                    c.* = ev.evaluate(e, &input) catch |err| return op.base.failed(&ev, err);
                    t.* = e.type;
                }
                s.table.findAll(try keys.encodeAll(arena, null, columns, column_types, n), partitions) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooManyGroups => return ctx.fail(.{ .start = 0, .end = 0 }, "there are more than 4 billion partitions", .{}),
                };
            }
            var numbers: columnar.Builder(.uint32) = .init(arena);
            for (partitions) |p| try numbers.append(p);
            by[0] = try numbers.finish();
            for (by[1..], s.order_by) |*a, o| a.* = ev.evaluate(o.expr, &input) catch |err| return op.base.failed(&ev, err);
            const encoded = try sort.encodeAll(arena, s.by, by, n, s.sorter.keys.stride);
            const before = s.sorter.entries.items.len;
            if (n >= std.math.maxInt(u32) - before) return ctx.fail(.{ .start = 0, .end = 0 }, "a window function has more than 4 billion rows", .{});
            try s.sorter.starts.append(ctx.allocator(), before);
            for (0..n) |i| try s.sorter.append(part, @intCast(i), encoded.get(i));
        }
        for (op.calls) |*c| {
            for (c.arguments, c.call.arguments) |*parts, e| try op.keep(parts, e, &ev, &input, straight);
            if (c.call.filter) |e| try op.keep(&c.filter, e, &ev, &input, straight);
            if (c.call.frame.range) |r| {
                try op.keep(&c.key, r.key, &ev, &input, straight);
                if (r.start) |e| try op.keep(&c.start, e, &ev, &input, straight);
                if (r.end) |e| try op.keep(&c.end, e, &ev, &input, straight);
                continue;
            }
            for ([_]WindowCall.Bound{ c.call.frame.start, c.call.frame.end }, [_]*Parts{ &c.start, &c.end }) |bound, parts| switch (bound) {
                .preceding, .following => |e| try op.keep(parts, e, &ev, &input, straight),
                else => {},
            };
        }
    }

    fn keep(op: *Window, parts: *Parts, e: Expr, ev: *eval.Evaluator, input: *eval.Input, picks: []const Pick) Error!void {
        const a = ev.evaluate(e, input) catch |err| return op.base.failed(ev, err);
        try parts.append(op.kept.allocator(), try op.copy(e.type, a, picks));
    }
};

const Call = struct {
    call: WindowCall,
    /// Which of the sorts it needs
    sort: usize,
    arguments: []Parts,
    filter: Parts = .empty,
    /// The distances of the frame. With RANGE where it starts and ends, to be
    /// compared with `key`.
    start: Parts = .empty,
    end: Parts = .empty,
    key: Parts = .empty,
    /// In the order of the sort, one array for each batch
    results: Parts = .empty,
};

/// Rows by partition and in order. Calls with the same OVER share it.
const Sort = struct {
    partition_by: []const Expr,
    order_by: []const Order,
    /// The number of the partition comes first.
    by: []const Order,
    sorter: sort.Sorter,
    table: keys.Table,
    /// Where each row is once sorted
    places: []u32 = &.{},

    fn init(ctx: *Context, arena: Allocator, call: WindowCall) Allocator.Error!Sort {
        const by = try arena.alloc(Order, 1 + call.order_by.len);
        by[0] = .{ .expr = .{ .type = .uint32, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = .null } }, .descending = false, .nulls_first = false };
        @memcpy(by[1..], call.order_by);
        return .{ .partition_by = call.partition_by, .order_by = call.order_by, .by = by, .sorter = .init(ctx, sort.strideOf(by)), .table = .{ .gpa = ctx.allocator() } };
    }

    fn is(s: Sort, call: WindowCall) bool {
        if (s.partition_by.len != call.partition_by.len or s.order_by.len != call.order_by.len) return false;
        for (s.partition_by, call.partition_by) |a, b| if (!plan.sameExpr(a, b)) return false;
        for (s.order_by, call.order_by) |a, b| {
            if (a.descending != b.descending or a.nulls_first != b.nulls_first or !plan.sameExpr(a.expr, b.expr)) return false;
        }
        return true;
    }

    fn deinit(s: *Sort) void {
        s.sorter.ctx.allocator().free(s.places);
        s.sorter.deinit();
        s.table.deinit();
    }

    /// Forgets all rows, and gives their memory back
    fn clear(s: *Sort) void {
        const ctx = s.sorter.ctx;
        s.sorter.deinit();
        s.table.deinit();
        s.sorter = .init(ctx, sort.strideOf(s.by));
        s.table = .{ .gpa = ctx.allocator() };
    }

    fn finish(s: *Sort) Error!void {
        s.table.forgetSlots();
        try s.sorter.sort();
        s.places = try s.sorter.ctx.allocator().alloc(u32, s.sorter.entries.items.len);
        for (s.sorter.entries.items, 0..) |e, i| s.places[s.sorter.number(e)] = @intCast(i);
    }

    fn samePartition(s: *const Sort, a: usize, b: usize) bool {
        // Nothing but the prefix holds the null byte and the number.
        return s.sorter.entries.items[a].prefix >> 24 == s.sorter.entries.items[b].prefix >> 24;
    }
    fn samePeer(s: *const Sort, a: usize, b: usize) bool {
        const x = s.sorter.entries.items[a];
        const y = s.sorter.entries.items[b];
        return x.prefix == y.prefix and std.mem.eql(u8, s.sorter.keyOf(x), s.sorter.keyOf(y));
    }
};

const Frame = struct { from: usize, to: usize };

/// One call over all rows. Rows are numbered in the order of the sort.
const Run = struct {
    op: *Window,
    call: *Call,
    sort: *const Sort,
    out: Out,
    scratch: std.heap.ArenaAllocator,
    /// Holds the last value
    held: std.heap.ArenaAllocator,

    /// The current partition
    first: usize = 0,
    end: usize = 0,
    /// Where its groups of equal rows start, and then its end
    peers: std.ArrayList(usize) = .empty,
    /// Its rows with a key that is not null, for RANGE
    keyed: Frame = .{ .from = 0, .to = 0 },

    state: ?group.Call = null,
    /// Arguments of a few rows in a row
    block: struct { from: usize = 0, to: usize = 0, arguments: []const Array = &.{}, chosen: []const bool = &.{}, arena: ?std.heap.ArenaAllocator = null } = .{},

    /// The group of `state` that each row waits for, when each frame is one
    frames: std.ArrayList(u32) = .empty,
    /// Rows to look at, and for which group
    rows: std.ArrayList(u32) = .empty,
    groups: std.ArrayList(u32) = .empty,
    count: u32 = 0,
    seen_rows: usize = 0,

    /// The results so far. Either values or where they are.
    const Out = struct { builder: columnar.ValueBuilder, picks: std.ArrayList(Pick) = .empty, count: usize = 0 };

    const Function = enum { row_number, rank, dense_rank, percent_rank, cume_dist, ntile, lag, lead, first_value, last_value, nth_value };

    fn gpa(r: *Run) Allocator {
        return r.op.base.ctx.allocator();
    }

    fn deinit(r: *Run) void {
        if (r.state) |*s| s.deinit(r.gpa());
        if (r.block.arena) |*a| a.deinit();
        r.peers.deinit(r.gpa());
        for ([_]*std.ArrayList(u32){ &r.frames, &r.rows, &r.groups }) |list| list.deinit(r.gpa());
        r.out.picks.deinit(r.gpa());
        r.scratch.deinit();
        r.held.deinit();
    }

    fn fail(r: *Run, comptime format: []const u8, args: anytype) Error {
        return r.op.base.ctx.fail(r.span(), format, args);
    }

    fn all(r: *Run) Error!void {
        r.out = .{ .builder = try .init(r.op.kept.allocator(), r.call.call.column.type) };
        const n = r.sort.sorter.entries.items.len;
        const function = std.meta.stringToEnum(Function, r.call.call.function.name);
        while (r.end < n) {
            try r.op.base.ctx.check();
            r.first = r.end;
            r.peers.clearRetainingCapacity();
            try r.peers.append(r.gpa(), r.first);
            r.end += 1;
            while (r.end < n and r.sort.samePartition(r.first, r.end)) : (r.end += 1) {
                if (!r.sort.samePeer(r.end - 1, r.end)) try r.peers.append(r.gpa(), r.end);
            }
            try r.peers.append(r.gpa(), r.end);
            if (r.call.call.frame.range != null) {
                r.keyed = .{ .from = r.first, .to = r.end };
                while (r.keyed.from < r.end and r.isNull(r.call.key, r.keyed.from)) r.keyed.from += 1;
                while (r.keyed.to > r.keyed.from and r.isNull(r.call.key, r.keyed.to - 1)) r.keyed.to -= 1;
            }
            if (function) |f| try r.numbers(f) else try r.aggregate();
        }
        if (function == null) try r.endFrames();
        try r.flush();
    }

    // Results

    fn put(r: *Run, value: Value) Error!void {
        r.out.builder.append(value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return r.fail("the results of a batch have more than 2 GB", .{}),
            error.TypeMismatch, error.UnexpectedNull => unreachable,
        };
        try r.counted();
    }
    fn putPick(r: *Run, pick: Pick) Error!void {
        try r.out.picks.append(r.gpa(), pick);
        try r.counted();
    }
    fn counted(r: *Run) Error!void {
        r.out.count += 1;
        if (r.out.count % 1024 == 0) try r.op.base.ctx.check();
        if (r.out.count == r.op.base.ctx.batch_rows) try r.flush();
    }
    fn flush(r: *Run) Error!void {
        if (r.out.count == 0) return;
        const arena = r.op.kept.allocator();
        const t = r.call.call.column.type;
        if (r.out.picks.items.len > 0) {
            // The third argument of LAG is what stands for a row that is not there
            const parts = if (r.call.arguments.len > 2) try std.mem.concat(r.scratch.allocator(), Array, &.{ r.call.arguments[0].items, r.call.arguments[2].items }) else r.call.arguments[0].items;
            const a = columnar.gather(arena, t, parts, r.out.picks.items) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ValueTooLong => return r.fail("the results of a batch have more than 2 GB", .{}),
            };
            try r.call.results.append(arena, a);
            r.out.picks.clearRetainingCapacity();
        } else {
            try r.call.results.append(arena, try r.out.builder.finish());
            r.out.builder = try .init(arena, t);
        }
        r.out.count = 0;
    }

    // Values of a row

    fn isNull(r: *const Run, parts: Parts, row: usize) bool {
        const e = r.sort.sorter.entries.items[row];
        return parts.items[e.part].isNull(e.row);
    }
    fn whole(r: *const Run, parts: Parts, row: usize) ?i64 {
        const e = r.sort.sorter.entries.items[row];
        return if (parts.items[e.part].isNull(e.row)) null else parts.items[e.part].value(.int64, e.row);
    }
    fn pickOf(r: *const Run, row: usize) Pick {
        const e = r.sort.sorter.entries.items[row];
        return .{ .part = e.part, .row = e.row };
    }

    // Frames

    fn distance(r: *Run, parts: Parts, row: usize) Error!usize {
        const n = r.whole(parts, row) orelse return r.fail("the distance of a frame cannot be null", .{});
        if (n < 0) return r.fail("the distance of a frame cannot be negative", .{});
        // More than any partition has, and safe to add
        return @intCast(@min(n, std.math.maxInt(u32)));
    }

    /// The first row of the key order that is not before the limit, or with
    /// `after` the first behind it
    fn search(r: *Run, limits: Parts, row: usize, after: bool) usize {
        const wanted = r.pickOf(row);
        const descending = r.call.call.order_by[0].descending;
        var low = r.keyed.from;
        var high = r.keyed.to;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const at = r.pickOf(middle);
            const o = eval.order(r.call.key.items[at.part], at.row, limits.items[wanted.part], wanted.row);
            const before = if (descending) o == .gt else o == .lt;
            if (before or (after and o == .eq)) low = middle + 1 else high = middle;
        }
        return low;
    }

    /// Null if the distance or the key is: then it is about the equal rows.
    fn limit(r: *Run, limits: Parts, row: usize, preceding: bool, after: bool) Error!?usize {
        if (r.isNull(r.call.key, row) or r.isNull(limits, row)) return null;
        const at = r.pickOf(row);
        const o = eval.order(limits.items[at.part], at.row, r.call.key.items[at.part], at.row);
        const wrong: std.math.Order = if (preceding != r.call.call.order_by[0].descending) .gt else .lt;
        if (o == wrong) return r.fail("the distance of a frame cannot be negative", .{});
        return r.search(limits, row, after);
    }

    /// `p` is the number of the group of equal rows that the row is in.
    fn frame(r: *Run, row: usize, p: usize) Error!Frame {
        const f = r.call.call.frame;
        const groups = r.peers.items.len - 1;
        const from = switch (f.start) {
            .unbounded_preceding => r.first,
            .unbounded_following => r.end,
            .current => if (f.unit == .rows) row else r.peers.items[p],
            .preceding => switch (f.unit) {
                .rows => row - @min(row - r.first, try r.distance(r.call.start, row)),
                .groups => r.peers.items[p - @min(p, try r.distance(r.call.start, row))],
                .range => try r.limit(r.call.start, row, true, false) orelse r.peers.items[p],
            },
            .following => switch (f.unit) {
                .rows => @min(r.end, row + try r.distance(r.call.start, row)),
                .groups => r.peers.items[@min(groups, p + try r.distance(r.call.start, row))],
                .range => try r.limit(r.call.start, row, false, false) orelse r.peers.items[p],
            },
        };
        const to = switch (f.end) {
            .unbounded_preceding => r.first,
            .unbounded_following => r.end,
            .current => if (f.unit == .rows) row + 1 else r.peers.items[p + 1],
            .preceding => switch (f.unit) {
                .rows => @max(r.first, (row + 1) -| try r.distance(r.call.end, row)),
                .groups => r.peers.items[(p + 1) -| try r.distance(r.call.end, row)],
                .range => try r.limit(r.call.end, row, true, true) orelse r.peers.items[p + 1],
            },
            .following => switch (f.unit) {
                .rows => @min(r.end, row + 1 + try r.distance(r.call.end, row)),
                .groups => r.peers.items[@min(groups, p + 1 + try r.distance(r.call.end, row))],
                .range => try r.limit(r.call.end, row, false, true) orelse r.peers.items[p + 1],
            },
        };
        return .{ .from = from, .to = @max(from, to) };
    }

    fn excluded(r: *const Run, other: usize, row: usize, p: usize) bool {
        const equal = other >= r.peers.items[p] and other < r.peers.items[p + 1];
        return switch (r.call.call.frame.exclude) {
            .none => false,
            .current => other == row,
            .group => equal,
            .ties => equal and other != row,
        };
    }

    // Functions of the place of a row

    fn numbers(r: *Run, function: Function) Error!void {
        const count = r.end - r.first;
        const of = struct {
            fn int(n: usize) Value {
                return .{ .int = @intCast(n) };
            }
            fn share(a: usize, b: usize) Value {
                return .{ .float = if (b == 0) 0 else @as(f64, @floatFromInt(a)) / @as(f64, @floatFromInt(b)) };
            }
        };
        var p: usize = 0;
        for (r.first..r.end) |row| {
            if (row == r.peers.items[p + 1]) p += 1;
            const place = row - r.first;
            const before = r.peers.items[p] - r.first;
            switch (function) {
                .row_number => try r.put(of.int(place + 1)),
                .rank => try r.put(of.int(before + 1)),
                .dense_rank => try r.put(of.int(p + 1)),
                .percent_rank => try r.put(of.share(before, count - 1)),
                .cume_dist => try r.put(of.share(r.peers.items[p + 1] - r.first, count)),
                .ntile => {
                    const n = r.whole(r.call.arguments[0], row) orelse {
                        try r.put(.null);
                        continue;
                    };
                    if (n <= 0) return r.fail("NTILE needs a number greater than zero", .{});
                    const tiles: usize = @intCast(n);
                    const size = count / tiles;
                    // The first ones have one row more
                    const larger = count % tiles * (size + 1);
                    try r.put(of.int(if (place < larger) place / (size + 1) + 1 else count % tiles + (place - larger) / size + 1));
                },
                .lag, .lead => try r.putPick(r.shifted(row, function == .lag)),
                .first_value, .last_value, .nth_value => {
                    const f = try r.frame(row, p);
                    const n: i64 = if (function == .nth_value) r.whole(r.call.arguments[1], row) orelse 0 else 1;
                    try r.putPick(if (n <= 0) .none else r.nth(f, row, p, @intCast(n), function == .last_value));
                },
            }
        }
    }

    fn shifted(r: *const Run, row: usize, is_lag: bool) Pick {
        const arguments = r.call.arguments;
        const given = if (arguments.len > 1) r.whole(arguments[1], row) orelse return .none else 1;
        const back = is_lag == (given >= 0);
        var steps = @abs(given);
        var at = row;
        const ignore = r.call.call.ignore_nulls;
        if (!ignore and steps <= (if (back) row - r.first else r.end - 1 - row)) {
            const n: usize = @intCast(steps);
            return r.pickOf(if (back) row - n else row + n);
        }
        if (ignore) while (true) {
            if (steps == 0) return r.pickOf(at);
            if (at == (if (back) r.first else r.end - 1)) break;
            at = if (back) at - 1 else at + 1;
            if (!r.isNull(arguments[0], at)) steps -= 1;
        };
        if (arguments.len < 3) return .none;
        const own = r.pickOf(row);
        return .{ .part = @intCast(arguments[0].items.len + own.part), .row = own.row };
    }

    fn nth(r: *const Run, f: Frame, row: usize, p: usize, n: u64, from_end: bool) Pick {
        const ignore = r.call.call.ignore_nulls;
        if (!ignore and r.call.call.frame.exclude == .none) {
            if (n > f.to - f.from) return .none;
            return r.pickOf(if (from_end) f.to - @as(usize, @intCast(n)) else f.from + @as(usize, @intCast(n - 1)));
        }
        var left = n;
        for (0..f.to - f.from) |i| {
            const at = if (from_end) f.to - 1 - i else f.from + i;
            if (r.excluded(at, row, p) or (ignore and r.isNull(r.call.arguments[0], at))) continue;
            left -= 1;
            if (left == 0) return r.pickOf(at);
        }
        return .none;
    }

    // Aggregates

    fn aggregateCall(r: *Run) plan.logical.Aggregate {
        const c = r.call.call;
        return .{ .column = c.column, .function = c.function, .arguments = c.arguments, .distinct = c.distinct };
    }

    fn renew(r: *Run) Error!*group.Call {
        if (r.state) |*s| s.deinit(r.gpa());
        r.state = null;
        r.state = try .init(r.op.base.ctx, r.op.kept.allocator(), r.aggregateCall());
        r.count = 0;
        return &r.state.?;
    }

    fn aggregate(r: *Run) Error!void {
        const f = r.call.call.frame;
        if (r.state == null) _ = try r.renew();
        const at_once = r.state.?.how == .state and f.exclude == .none;
        if (at_once and f.start == .unbounded_preceding) return r.growing();
        if (at_once and f.end == .unbounded_following and r.isAnyOrder()) return r.shrinking();
        return r.eachFrame();
    }

    /// Whether the order of the rows does not matter, and the value has no memory
    fn isAnyOrder(r: *Run) bool {
        const c = r.call.call;
        if (c.distinct) return false;
        switch (c.column.type) {
            .string, .binary, .list, .map, .@"struct" => return false,
            else => {},
        }
        for ([_][]const u8{ "count_star", "count", "count_if", "sum", "avg", "min", "max", "bool_and", "bool_or" }) |name| {
            if (std.mem.eql(u8, c.function.name, name)) return true;
        }
        return false;
    }

    /// A group without rows, for a new start
    fn another(r: *Run) Error!u32 {
        if (r.count >= 1024) _ = try r.renew();
        r.count += 1;
        try r.state.?.grow(r.gpa(), r.count);
        return r.count - 1;
    }

    /// Frames that all start at the first row: each has the rows of the one before.
    fn growing(r: *Run) Error!void {
        var g = try r.another();
        var done = r.first;
        var value: ?Value = null;
        var p: usize = 0;
        for (r.first..r.end) |row| {
            if (row == r.peers.items[p + 1]) p += 1;
            const f = try r.frame(row, p);
            if (f.to < done) {
                g = try r.another();
                done = r.first;
                value = null;
            }
            if (value == null or f.to > done) {
                try r.update(g, done, f.to);
                done = f.to;
                _ = r.held.reset(.retain_capacity);
                value = try r.state.?.finish(r.held.allocator(), g);
            }
            try r.put(value.?);
        }
    }

    /// The same from the other end
    fn shrinking(r: *Run) Error!void {
        const values = try r.gpa().alloc(Value, r.end - r.first);
        defer r.gpa().free(values);
        var g = try r.another();
        var done = r.end;
        var p = r.peers.items.len - 2;
        var row = r.end;
        while (row > r.first) {
            row -= 1;
            if (row < r.peers.items[p]) p -= 1;
            const f = try r.frame(row, p);
            if (f.from > done) {
                g = try r.another();
                done = r.end;
            }
            try r.update(g, f.from, done);
            done = f.from;
            values[row - r.first] = try r.state.?.finish(r.scratch.allocator(), g);
        }
        for (values) |v| try r.put(v);
    }

    fn update(r: *Run, g: u32, from: usize, to: usize) Error!void {
        var at = from;
        while (at < to) {
            if (at < r.block.from or at >= r.block.to) try r.load(at);
            const end = @min(to, r.block.to);
            _ = r.scratch.reset(.{ .retain_with_limit = 1 << 20 });
            const arena = r.scratch.allocator();
            var rows: std.ArrayList(u32) = try .initCapacity(arena, end - at);
            for (at..end) |row| if (r.block.chosen.len == 0 or r.block.chosen[row - r.block.from]) rows.appendAssumeCapacity(@intCast(row - r.block.from));
            const groups = try arena.alloc(u32, rows.items.len);
            @memset(groups, g);
            var u: aggregates.Update = .{ .ctx = r.op.base.ctx, .scratch = arena, .groups = groups, .rows = rows.items, .args = r.block.arguments, .span = r.span() };
            if (r.call.call.distinct) {
                // It looks at all rows of its arguments.
                const picks = try arena.alloc(Pick, rows.items.len);
                for (picks, rows.items) |*pick, row| pick.* = r.pickOf(r.block.from + row);
                u.args = try r.gathered(arena, picks);
                u.rows = null;
            }
            try r.state.?.add(&u);
            at = end;
        }
    }

    fn span(r: *const Run) @FieldType(Expr, "span") {
        return if (r.call.call.arguments.len > 0) r.call.call.arguments[0].span else .{ .start = 0, .end = 0 };
    }

    /// The arguments of the rows around `at`
    fn load(r: *Run, at: usize) Error!void {
        const ctx = r.op.base.ctx;
        try ctx.check();
        if (r.block.arena == null) r.block.arena = .init(ctx.allocator());
        _ = r.block.arena.?.reset(.{ .retain_with_limit = 16 << 20 });
        const arena = r.block.arena.?.allocator();
        // Aligned, so that it does not matter from where they are asked for
        const from = at / ctx.batch_rows * ctx.batch_rows;
        const to = @min(from + ctx.batch_rows, r.sort.sorter.entries.items.len);
        const picks = try arena.alloc(Pick, to - from);
        for (picks, from..) |*pick, row| pick.* = r.pickOf(row);
        r.block.arguments = try r.gathered(arena, picks);
        r.block.chosen = &.{};
        if (r.call.call.filter != null) {
            const chosen = try arena.alloc(bool, picks.len);
            for (chosen, from..) |*c, row| c.* = r.isChosen(row);
            r.block.chosen = chosen;
        }
        r.block.from = from;
        r.block.to = to;
    }

    fn isChosen(r: *const Run, row: usize) bool {
        if (r.call.call.filter == null) return true;
        const at = r.pickOf(row);
        const a = r.call.filter.items[at.part];
        return !a.isNull(at.row) and a.value(.boolean, at.row);
    }

    fn gathered(r: *Run, arena: Allocator, picks: []const Pick) Error![]const Array {
        const out = try arena.alloc(Array, r.call.arguments.len);
        for (out, r.call.arguments, r.call.call.arguments) |*o, parts, e| o.* = columnar.gather(arena, e.type, parts.items, picks) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return r.fail("the values of a batch have more than 2 GB", .{}),
        };
        return out;
    }

    /// Any frames: each is a group with rows of its own.
    fn eachFrame(r: *Run) Error!void {
        const memory = r.gpa();
        var last: ?Frame = null;
        var p: usize = 0;
        for (r.first..r.end) |row| {
            if (row == r.peers.items[p + 1]) p += 1;
            const f = try r.frame(row, p);
            const is_same = r.call.call.frame.exclude == .none and last != null and last.?.from == f.from and last.?.to == f.to;
            if (!is_same) {
                r.count += 1;
                for (f.from..f.to) |other| {
                    if (r.excluded(other, row, p) or !r.isChosen(other)) continue;
                    try r.rows.append(memory, @intCast(other));
                    try r.groups.append(memory, r.count - 1);
                    if (r.rows.items.len == 1 << 16) try r.feed();
                }
            }
            try r.frames.append(memory, r.count - 1);
            last = f;
            if (r.frames.items.len >= r.op.base.ctx.batch_rows or r.seen_rows > 1 << 22) {
                try r.endFrames();
                last = null;
            }
        }
    }

    fn feed(r: *Run) Error!void {
        const ctx = r.op.base.ctx;
        try ctx.check();
        _ = r.scratch.reset(.{ .retain_with_limit = 16 << 20 });
        const arena = r.scratch.allocator();
        const picks = try arena.alloc(Pick, r.rows.items.len);
        for (picks, r.rows.items) |*pick, row| pick.* = r.pickOf(row);
        try r.state.?.grow(r.gpa(), r.count);
        var u: aggregates.Update = .{ .ctx = ctx, .scratch = arena, .groups = r.groups.items, .rows = null, .args = try r.gathered(arena, picks), .span = r.span() };
        try r.state.?.add(&u);
        r.seen_rows += r.rows.items.len;
        r.rows.clearRetainingCapacity();
        r.groups.clearRetainingCapacity();
    }

    fn endFrames(r: *Run) Error!void {
        if (r.frames.items.len == 0) return;
        if (r.rows.items.len > 0) try r.feed();
        const s = &r.state.?;
        try s.grow(r.gpa(), r.count);
        try s.end(r.gpa(), r.count);
        for (r.frames.items) |g| {
            _ = r.held.reset(.{ .retain_with_limit = 1 << 20 });
            try r.put(try s.finish(r.held.allocator(), g));
        }
        r.frames.clearRetainingCapacity();
        r.seen_rows = 0;
        _ = try r.renew();
    }
};
