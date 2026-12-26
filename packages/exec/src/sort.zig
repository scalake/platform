//! ORDER BY, and the first rows of it.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const eval = @import("eval.zig");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Base = operators.Base;
const Chunk = operators.Chunk;
const Context = operators.Context;
const DataType = types.DataType;
const Error = operators.Error;
const Operator = operators.Operator;
const Order = plan.logical.Order;
const Pick = columnar.Pick;
const spill = @import("spill.zig");

/// Rows that are equal keep the order in which they came.
pub const Sort = struct {
    base: Base,
    input: Operator,
    by: []const Order,
    column_types: []const DataType,
    /// How many of the first rows are needed. Null for all.
    keep: ?usize,

    /// Holds the rows
    kept: std.heap.ArenaAllocator,
    /// For each column the parts, one a chunk
    columns: []std.ArrayList(Array),
    sorter: Sorter,
    /// Once enough rows are there: the key of the last one that counts
    last: ?[]u8 = null,
    /// The next entry to hand out. Null until all rows came.
    at: ?usize = null,
    /// Sorted rows that did not fit into memory
    runs: ?Runs = null,

    pub fn init(ctx: *Context, arena: Allocator, input: Operator, by: []const Order, column_types: []const DataType, keep: ?usize) Allocator.Error!Sort {
        const columns = try arena.alloc(std.ArrayList(Array), column_types.len);
        @memset(columns, .empty);
        return .{
            .base = .init(ctx),
            .input = input,
            .by = by,
            .column_types = column_types,
            .keep = keep,
            .kept = .init(ctx.allocator()),
            .columns = columns,
            .sorter = .init(ctx, strideOf(by)),
        };
    }

    pub fn close(op: *Sort) void {
        const gpa = op.base.ctx.allocator();
        for (op.columns) |*parts| parts.deinit(gpa);
        op.sorter.deinit();
        if (op.last) |last| gpa.free(last);
        op.kept.deinit();
        if (op.runs) |*runs| runs.close();
        op.input.close();
    }

    pub fn next(op: *Sort) Error!?Chunk {
        const ctx = op.base.ctx;
        if (op.at == null) {
            while (try op.input.next()) |chunk| {
                try ctx.check();
                _ = op.base.arena.reset(op.base.ctx.retained());
                if (chunk.length > 0) try op.add(chunk);
                // Seldom enough that sorting them costs little for each row
                if (op.keep) |keep| if (op.sorter.entries.items.len >= 2 *| @max(keep, ctx.batch_rows)) try op.shrink(keep);
                if (ctx.isCrowded(op.held(), 2)) try op.write();
            }
            if (op.runs) |*runs| {
                try op.write();
                try runs.start();
            } else try op.sorter.sort();
            op.sorter.keys.deinit(ctx.allocator());
            op.sorter.keys = .{ .stride = 0 };
            op.at = 0;
        }
        const from = op.at.?;
        if (op.runs) |*runs| {
            const chunk = try runs.next(op.base.arena.allocator(), @min(ctx.batch_rows, (op.keep orelse std.math.maxInt(usize)) - from)) orelse return null;
            op.at = from + chunk.length;
            return .{ .columns = chunk.columns[0..op.columns.len], .length = chunk.length };
        }
        const n = @min(@min(op.sorter.entries.items.len, op.keep orelse std.math.maxInt(usize)) - from, ctx.batch_rows);
        if (n == 0) return null;
        op.at = from + n;
        const arena = op.base.arena.allocator();
        const out = try arena.alloc(Array, op.columns.len);
        try op.pick(arena, op.sorter.entries.items[from..][0..n], out, columnar.gather);
        return .{ .columns = out, .length = n };
    }

    fn add(op: *Sort, chunk: Chunk) Error!void {
        const gpa = op.base.ctx.allocator();
        const arena = op.base.arena.allocator();
        var ev = op.base.evaluator();
        var input = try op.base.input(op.input.ids, chunk);
        const by = try arena.alloc(Array, op.by.len);
        for (by, op.by) |*a, o| a.* = ev.evaluate(o.expr, &input) catch |err| return op.base.failed(&ev, err);
        const encoded = try encodeAll(arena, op.by, by, chunk.length, op.sorter.keys.stride);

        const part: u32 = @intCast(op.sorter.starts.items.len);
        const start = op.sorter.entries.items.len;
        var picks: std.ArrayList(Pick) = try .initCapacity(arena, chunk.length);
        for (0..chunk.length) |i| {
            const key = encoded.get(i);
            // An equal one came later than those that are there
            if (op.last) |last| if (std.mem.order(u8, key, last) != .lt) continue;
            try op.sorter.append(part, @intCast(picks.items.len), key);
            picks.appendAssumeCapacity(.{ .row = if (chunk.rows) |rows| rows[i] else @intCast(i) });
        }
        if (picks.items.len == 0) return;
        try op.sorter.starts.append(gpa, start);
        for (op.columns, op.column_types, chunk.columns) |*parts, t, column| {
            try parts.append(gpa, try op.checked(columnar.copy(op.kept.allocator(), t, &.{column}, picks.items)));
        }
    }

    /// About how many bytes it would give back
    fn held(op: *const Sort) usize {
        return op.kept.queryCapacity() + op.sorter.held();
    }

    /// Sorts the rows that are there, and moves them to disk.
    fn write(op: *Sort) Error!void {
        const ctx = op.base.ctx;
        const gpa = ctx.allocator();
        const s = &op.sorter;
        if (s.entries.items.len == 0) return;
        if (op.runs == null) op.runs = try .init(ctx, op.column_types);
        try s.sort();
        const all = s.entries.items[0..@min(s.entries.items.len, op.keep orelse std.math.maxInt(usize))];
        const runs = &op.runs.?;
        var from: usize = 0;
        while (from < all.len) {
            try ctx.check();
            _ = op.base.arena.reset(op.base.ctx.retained());
            const arena = op.base.arena.allocator();
            const some = all[from..@min(all.len, from + ctx.batch_rows)];
            const out = try arena.alloc(Array, op.columns.len + 1);
            try op.pick(arena, some, out[0..op.columns.len], columnar.copy);
            var by: columnar.ValueBuilder = try .init(arena, .binary);
            for (some) |e| try op.fits(by.append(.{ .bytes = s.keyOf(e) }));
            out[op.columns.len] = try by.finish();
            try runs.file.write(ctx, arena, out, some.len, 0);
            from += some.len;
        }
        try runs.end();

        for (op.columns) |*parts| parts.clearAndFree(gpa);
        const stride = s.keys.stride;
        s.deinit();
        s.* = .init(ctx, stride);
        _ = op.kept.reset(.free_all);
    }

    /// Drops all but the first `keep` rows.
    fn shrink(op: *Sort, keep: usize) Error!void {
        const gpa = op.base.ctx.allocator();
        try op.sorter.sort();
        const first = op.sorter.entries.items[0..keep];

        var kept: std.heap.ArenaAllocator = .init(gpa);
        errdefer kept.deinit();
        const columns = try op.base.arena.allocator().alloc(Array, op.columns.len);
        try op.pick(kept.allocator(), first, columns, columnar.copy);
        var keys: Keys = .{ .stride = op.sorter.keys.stride };
        errdefer keys.deinit(gpa);
        for (first) |e| try keys.append(gpa, op.sorter.keyOf(e));
        if (keep > 0) {
            const last = try gpa.dupe(u8, op.sorter.keyOf(first[keep - 1]));
            if (op.last) |old| gpa.free(old);
            op.last = last;
        }

        for (first, 0..) |*e, i| e.* = .{ .prefix = e.prefix, .part = 0, .row = @intCast(i) };
        op.sorter.entries.shrinkRetainingCapacity(keep);
        op.sorter.starts.shrinkRetainingCapacity(1);
        for (op.columns, columns) |*parts, column| {
            parts.clearRetainingCapacity();
            parts.appendAssumeCapacity(column);
        }
        op.sorter.keys.deinit(gpa);
        op.sorter.keys = keys;
        op.kept.deinit();
        op.kept = kept;
    }

    fn pick(op: *Sort, arena: Allocator, entries: []const Entry, out: []Array, comptime how: anytype) Error!void {
        const picks = try op.base.arena.allocator().alloc(Pick, entries.len);
        for (picks, entries) |*p, e| p.* = .{ .part = e.part, .row = e.row };
        for (out, op.columns, op.column_types) |*o, parts, t| o.* = try op.checked(how(arena, t, parts.items, picks));
    }

    fn fits(op: *Sort, result: anytype) Error!void {
        result catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return op.base.ctx.fail(.{ .start = 0, .end = 0 }, "the keys of a sort have more than 2 GB in one batch", .{}),
            error.TypeMismatch, error.UnexpectedNull => unreachable,
        };
    }

    fn checked(op: *Sort, result: (Allocator.Error || error{ValueTooLong})!Array) Error!Array {
        return result catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.ValueTooLong => op.base.ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
        };
    }
};

/// Sorted rows on disk, with their keys as the last column. Rows that are equal
/// come from the earlier run first.
const Runs = struct {
    ctx: *Context,
    column_types: []const DataType,
    file: spill.File,
    /// After the last chunk of each run
    ends: std.ArrayList(usize) = .empty,
    /// One for each run that is being merged
    cursors: []Cursor = &.{},
    /// Those that have rows left, the one with the first row at the top
    heap: std.ArrayList(u32) = .empty,
    /// Its rows are used up. The rows given last may point into them, so it goes
    /// on with the next call.
    empty: ?u32 = null,

    const Cursor = struct {
        arena: std.heap.ArenaAllocator,
        next: usize,
        end: usize,
        rows: Chunk = .{ .columns = &.{}, .length = 0 },
        row: u32 = 0,

        fn key(c: *const Cursor) []const u8 {
            return c.rows.columns[c.rows.columns.len - 1].value(.binary, c.row);
        }
    };

    fn init(ctx: *Context, column_types: []const DataType) Error!Runs {
        const gpa = ctx.allocator();
        const all = try gpa.alloc(DataType, column_types.len + 1);
        errdefer gpa.free(all);
        @memcpy(all[0..column_types.len], column_types);
        all[column_types.len] = .binary;
        return .{ .ctx = ctx, .column_types = all, .file = try .create(ctx, ctx.spill.?) };
    }

    fn close(r: *Runs) void {
        const gpa = r.ctx.allocator();
        r.forget();
        r.heap.deinit(gpa);
        r.ends.deinit(gpa);
        r.file.close(gpa);
        gpa.free(r.column_types);
    }

    fn forget(r: *Runs) void {
        for (r.cursors) |*c| c.arena.deinit();
        r.ctx.allocator().free(r.cursors);
        r.cursors = &.{};
        r.heap.clearRetainingCapacity();
        r.empty = null;
    }

    /// The chunks written since the last call are one run.
    fn end(r: *Runs) Error!void {
        try r.ends.append(r.ctx.allocator(), r.file.chunks.items.len);
    }

    /// How many runs may be merged at a time. Each holds a chunk in memory, and
    /// an arena may be half as large again.
    fn most(r: *const Runs) usize {
        var largest: usize = 1;
        for (r.file.chunks.items) |c| largest = @max(largest, c.bytes);
        const limit = (r.ctx.whole orelse r.ctx).memory_limit;
        return std.math.clamp(limit / 4 / (largest + largest / 2), 2, 64);
    }

    /// No more rows come. Merges runs until few enough are left.
    fn start(r: *Runs) Error!void {
        const gpa = r.ctx.allocator();
        while (r.ends.items.len > r.most()) {
            const at_once = r.most();
            var fewer: Runs = try .init(r.ctx, r.column_types[0 .. r.column_types.len - 1]);
            errdefer fewer.close();
            var from: usize = 0;
            while (from < r.ends.items.len) : (from += at_once) {
                try r.open(from, @min(r.ends.items.len, from + at_once));
                var arena_state: std.heap.ArenaAllocator = .init(gpa);
                defer arena_state.deinit();
                while (true) {
                    try r.ctx.check();
                    _ = arena_state.reset(r.ctx.retained());
                    const arena = arena_state.allocator();
                    const chunk = try r.nextBy(arena, r.ctx.batch_rows, columnar.copy) orelse break;
                    try fewer.file.write(r.ctx, arena, chunk.columns, chunk.length, 0);
                }
                r.forget();
                try fewer.end();
            }
            r.close();
            r.* = fewer;
        }
        try r.open(0, r.ends.items.len);
    }

    fn open(r: *Runs, from: usize, to: usize) Error!void {
        const gpa = r.ctx.allocator();
        try r.heap.ensureTotalCapacity(gpa, to - from);
        r.cursors = try gpa.alloc(Cursor, to - from);
        for (r.cursors, from..) |*c, i| c.* = .{ .arena = .init(gpa), .next = if (i == 0) 0 else r.ends.items[i - 1], .end = r.ends.items[i] };
        for (0..r.cursors.len) |i| if (try r.load(@intCast(i))) r.push(@intCast(i));
    }

    /// Whether there was another chunk
    fn load(r: *Runs, i: u32) Error!bool {
        const c = &r.cursors[i];
        _ = c.arena.reset(.retain_capacity);
        c.rows = .{ .columns = &.{}, .length = 0 };
        if (c.next == c.end) return false;
        c.rows = try r.file.read(r.ctx, c.arena.allocator(), c.next, r.column_types);
        c.next += 1;
        c.row = 0;
        return true;
    }

    fn next(r: *Runs, arena: Allocator, max: usize) Error!?Chunk {
        return r.nextBy(arena, max, columnar.gather);
    }

    fn nextBy(r: *Runs, arena: Allocator, max: usize, comptime how: anytype) Error!?Chunk {
        if (r.empty) |i| {
            r.empty = null;
            if (try r.load(i)) r.push(i);
        }
        var picks: std.ArrayList(Pick) = .empty;
        while (picks.items.len < max and r.heap.items.len > 0) {
            const i = r.heap.items[0];
            const c = &r.cursors[i];
            try picks.append(arena, .{ .part = i, .row = c.row });
            c.row += 1;
            if (c.row == c.rows.length) {
                r.heap.items[0] = r.heap.items[r.heap.items.len - 1];
                r.heap.items.len -= 1;
                r.empty = i;
            }
            r.sink();
            if (r.empty != null) break;
        }
        if (picks.items.len == 0) return null;
        const out = try arena.alloc(Array, r.column_types.len);
        // Runs that have ended have no columns
        var live: std.ArrayList(*const Cursor) = .empty;
        const places = try arena.alloc(u32, r.cursors.len);
        for (r.cursors, places) |*c, *place| if (c.rows.length > 0) {
            place.* = @intCast(live.items.len);
            try live.append(arena, c);
        };
        for (picks.items) |*p| p.part = places[p.part];
        const parts = try arena.alloc(Array, live.items.len);
        for (out, r.column_types, 0..) |*o, t, k| {
            for (parts, live.items) |*p, c| p.* = c.rows.columns[k];
            o.* = how(arena, t, parts, picks.items) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ValueTooLong => return r.ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
            };
        }
        return .{ .columns = out, .length = picks.items.len };
    }

    fn isBefore(r: *const Runs, a: u32, b: u32) bool {
        return switch (std.mem.order(u8, r.cursors[a].key(), r.cursors[b].key())) {
            .lt => true,
            .gt => false,
            .eq => a < b,
        };
    }

    fn push(r: *Runs, i: u32) void {
        r.heap.appendAssumeCapacity(i);
        const h = r.heap.items;
        var at = h.len - 1;
        while (at > 0 and r.isBefore(h[at], h[(at - 1) / 2])) : (at = (at - 1) / 2) std.mem.swap(u32, &h[at], &h[(at - 1) / 2]);
    }

    /// Puts the one at the top where it belongs
    fn sink(r: *Runs) void {
        const h = r.heap.items;
        var at: usize = 0;
        while (true) {
            var first = at;
            for ([_]usize{ 2 * at + 1, 2 * at + 2 }) |child| {
                if (child < h.len and r.isBefore(h[child], h[first])) first = child;
            }
            if (first == at) return;
            std.mem.swap(u32, &h[at], &h[first]);
            at = first;
        }
    }
};

/// Puts rows in the order of their keys
pub const Sorter = struct {
    ctx: *Context,
    /// The number of the first row of each part
    starts: std.ArrayList(usize) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    keys: Keys,

    pub fn init(ctx: *Context, stride: usize) Sorter {
        return .{ .ctx = ctx, .keys = .{ .stride = stride } };
    }

    pub fn deinit(op: *Sorter) void {
        const gpa = op.ctx.allocator();
        op.starts.deinit(gpa);
        op.entries.deinit(gpa);
        op.keys.deinit(gpa);
    }

    pub fn held(op: *const Sorter) usize {
        return op.entries.capacity * @sizeOf(Entry) + op.keys.bytes.capacity + op.keys.ends.capacity * 8;
    }

    pub fn append(op: *Sorter, part: u32, row: u32, key: []const u8) Allocator.Error!void {
        const gpa = op.ctx.allocator();
        try op.entries.append(gpa, .{ .prefix = prefixOf(key), .part = part, .row = row });
        try op.keys.append(gpa, key);
    }

    pub fn keyOf(op: *const Sorter, e: Entry) []const u8 {
        return op.keys.get(op.number(e));
    }

    pub fn number(op: *const Sorter, e: Entry) usize {
        return op.starts.items[e.part] + e.row;
    }

    /// Runs that fit into the cache are sorted, then merged two by two.
    pub fn sort(op: *Sorter) Error!void {
        const gpa = op.ctx.allocator();
        const run = 1 << 16;
        const n = op.entries.items.len;
        var start: usize = 0;
        while (start < n) : (start += run) {
            try op.ctx.check();
            std.mem.sortUnstable(Entry, op.entries.items[start..@min(n, start + run)], @as(*const Sorter, op), lessThan);
        }
        if (n <= run) return;
        const other = try gpa.alloc(Entry, n);
        defer gpa.free(other);
        var from = op.entries.items;
        var to = other;
        var width: usize = run;
        while (width < n) : (width *= 2) {
            start = 0;
            while (start < n) : (start += 2 * width) {
                const middle = @min(n, start + width);
                const end = @min(n, middle + width);
                try op.merge(from[start..middle], from[middle..end], to[start..end]);
            }
            std.mem.swap([]Entry, &from, &to);
        }
        if (from.ptr != op.entries.items.ptr) @memcpy(op.entries.items, from);
    }

    fn merge(op: *const Sorter, a: []const Entry, b: []const Entry, out: []Entry) Error!void {
        var i: usize = 0;
        var j: usize = 0;
        // Often they are in order already
        if (b.len > 0 and !op.lessThan(b[0], a[a.len - 1])) i = a.len;
        @memcpy(out[0..i], a[0..i]);
        while (i < a.len and j < b.len) {
            if ((i + j) % (1 << 16) == 0) try op.ctx.check();
            const second = op.lessThan(b[j], a[i]);
            out[i + j] = if (second) b[j] else a[i];
            if (second) j += 1 else i += 1;
        }
        @memcpy(out[i + j ..][0 .. a.len - i], a[i..]);
        @memcpy(out[a.len + j ..], b[j..]);
    }

    fn lessThan(op: *const Sorter, a: Entry, b: Entry) bool {
        if (a.prefix != b.prefix) return a.prefix < b.prefix;
        if (op.keys.stride == 0 or op.keys.stride > 8) switch (std.mem.order(u8, op.keys.get(op.number(a)), op.keys.get(op.number(b)))) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        };
        return if (a.part != b.part) a.part < b.part else a.row < b.row;
    }
};

pub const Entry = struct {
    /// The start of the key as a number. No key is the start of another, so
    /// zeros may fill it up.
    prefix: u64,
    part: u32,
    row: u32,
};

fn prefixOf(key: []const u8) u64 {
    var bytes: [8]u8 = @splat(0);
    const n = @min(8, key.len);
    @memcpy(bytes[0..n], key[0..n]);
    return std.mem.readInt(u64, &bytes, .big);
}

/// Keys, one after the other
pub const Keys = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// The size of each. 0 if they differ: then `ends` has where each ends.
    stride: usize,
    ends: std.ArrayList(u64) = .empty,

    fn deinit(k: *Keys, gpa: Allocator) void {
        k.bytes.deinit(gpa);
        k.ends.deinit(gpa);
    }
    fn append(k: *Keys, gpa: Allocator, key: []const u8) Allocator.Error!void {
        try k.bytes.appendSlice(gpa, key);
        if (k.stride == 0) try k.ends.append(gpa, k.bytes.items.len);
    }
    pub fn get(k: *const Keys, i: usize) []const u8 {
        if (k.stride > 0) return k.bytes.items[i * k.stride ..][0..k.stride];
        return k.bytes.items[@intCast(if (i == 0) 0 else k.ends.items[i - 1])..@intCast(k.ends.items[i])];
    }
};

/// The size of a value in a key, if all have the same
fn sizeOf(t: DataType) ?usize {
    return switch (t) {
        .boolean => 1,
        .interval => 16,
        .string, .binary, .list, .map, .@"struct" => null,
        else => columnar.array.slotSize(t),
    };
}

pub fn strideOf(by: []const Order) usize {
    var stride: usize = 0;
    for (by) |o| stride += 1 + (sizeOf(o.expr.type) orelse return 0);
    return stride;
}

pub fn encodeAll(arena: Allocator, by: []const Order, columns: []const Array, length: usize, stride: usize) Allocator.Error!Keys {
    var keys: Keys = .{ .stride = stride };
    if (stride == 0) {
        for (0..length) |i| {
            for (by, columns) |o, a| {
                try keys.bytes.append(arena, @intFromBool(a.isNull(i) != o.nulls_first));
                if (a.isNull(i)) continue;
                const start = keys.bytes.items.len;
                try encode(arena, &keys.bytes, a, i);
                if (o.descending) for (keys.bytes.items[start..]) |*byte| {
                    byte.* = ~byte.*;
                };
            }
            try keys.ends.append(arena, keys.bytes.items.len);
        }
        return keys;
    }
    try keys.bytes.appendNTimes(arena, 0, stride * length);
    const bytes = keys.bytes.items;
    var at: usize = 0;
    for (by, columns) |o, a| {
        defer at += 1 + sizeOf(o.expr.type).?;
        switch (o.expr.type) {
            .string, .binary, .list, .map, .@"struct" => unreachable,
            inline else => |_, k| for (0..length) |i| {
                const slot = bytes[i * stride + at ..];
                slot[0] = @intFromBool(a.isNull(i) != o.nulls_first);
                if (a.isNull(i)) continue;
                const number = ordered(a.value(k, i));
                const value = if (o.descending) ~number else number;
                std.mem.writeInt(@TypeOf(value), slot[1..][0..@sizeOf(@TypeOf(value))], value, .big);
            },
        }
    }
    return keys;
}

/// Bytes in the order of the values. Within a list or struct a null comes after
/// all else, whatever was said about nulls.
fn encode(arena: Allocator, out: *std.ArrayList(u8), a: Array, row: usize) Allocator.Error!void {
    switch (a.type) {
        // 0 ends it, a 0 in it is followed by 255
        inline .string, .binary => |_, k| {
            var rest = a.value(k, row);
            while (std.mem.indexOfScalar(u8, rest, 0)) |zero| {
                try out.appendSlice(arena, rest[0 .. zero + 1]);
                try out.append(arena, 255);
                rest = rest[zero + 1 ..];
            }
            try out.appendSlice(arena, rest);
            try out.appendSlice(arena, &.{ 0, 0 });
        },
        .list, .map => {
            const elements = a.elements(row);
            for (0..elements.length) |i| {
                try out.append(arena, 1);
                try encodeInner(arena, out, elements, i);
            }
            try out.append(arena, 0);
        },
        .@"struct" => for (0..a.children.len) |i| try encodeInner(arena, out, a.field(i), row),
        inline else => |_, k| {
            const number = ordered(a.value(k, row));
            var bytes: [@sizeOf(@TypeOf(number))]u8 = undefined;
            std.mem.writeInt(@TypeOf(number), &bytes, number, .big);
            try out.appendSlice(arena, &bytes);
        },
    }
}

fn encodeInner(arena: Allocator, out: *std.ArrayList(u8), a: Array, row: usize) Allocator.Error!void {
    try out.append(arena, @intFromBool(a.isNull(row)));
    if (!a.isNull(row)) try encode(arena, out, a, row);
}

fn Unsigned(comptime T: type) type {
    return switch (T) {
        bool => u8,
        types.Interval => u128,
        else => std.meta.Int(.unsigned, @bitSizeOf(T)),
    };
}

/// A number without a sign that has the same order. NaN is the largest, and
/// both zeros are one.
fn ordered(v: anytype) Unsigned(@TypeOf(v)) {
    const T = @TypeOf(v);
    const U = Unsigned(T);
    const top = @as(U, 1) << (@bitSizeOf(U) - 1);
    switch (T) {
        bool => return @intFromBool(v),
        types.Interval => return @as(u128, @bitCast(@as(i128, eval.normal(v)))) ^ top,
        f32, f64 => {
            const bits: U = @bitCast(if (v == 0) @as(T, 0) else if (v != v) std.math.nan(T) else v);
            return if (bits & top != 0) ~bits else bits | top;
        },
        else => return if (@typeInfo(T).int.signedness == .signed) @as(U, @bitCast(v)) ^ top else v,
    }
}

test "the order of the bytes is the order of the values" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const inf = std.math.inf(f64);
    const cases = .{
        .{ DataType.float64, .{ -inf, -2.5, -1e-300, 0.0, 1e-300, 1.0, inf, std.math.nan(f64) }, "float" },
        .{ DataType.int32, .{ -2147483648, -1, 0, 1, 256, 2147483647 }, "int" },
        .{ DataType.uint64, .{ 0, 255, 256, 18446744073709551615 }, "int" },
        .{ DataType.string, .{ "", "\x00", "\x00\x00", "\x00a", "\x01", "a", "a\x00", "a\x00b", "ab", "b", "\xff" }, "bytes" },
    };
    inline for (cases) |case| {
        var b: columnar.ValueBuilder = try .init(arena, case[0]);
        inline for (case[1]) |v| try b.append(@unionInit(types.Value, case[2], v));
        const a = try b.finish();
        for ([_]bool{ false, true }) |descending| {
            const by = [_]Order{.{ .expr = .{ .type = case[0], .span = .{ .start = 0, .end = 0 }, .kind = undefined }, .descending = descending, .nulls_first = false }};
            const keys = try encodeAll(arena, &by, &.{a}, a.length, strideOf(&by));
            for (1..a.length) |i| {
                try std.testing.expectEqual(if (descending) std.math.Order.gt else .lt, std.mem.order(u8, keys.get(i - 1), keys.get(i)));
            }
        }
    }
    try std.testing.expectEqual(ordered(@as(f64, 0.0)), ordered(@as(f64, -0.0)));
}
