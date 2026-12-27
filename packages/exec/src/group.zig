//! GROUP BY and DISTINCT.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const Crew = @import("crew.zig").Crew;
const aggregates = @import("aggregates.zig");
const keys = @import("keys.zig");
const operators = @import("operators.zig");
const spill = @import("spill.zig");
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
const Value = types.Value;

/// What one aggregate remembers about all groups
pub const Call = struct {
    call: plan.logical.Aggregate,
    /// Of the arguments
    types: []const DataType,
    how: union(enum) {
        state: aggregates.State,
        rows: struct { rows: aggregates.Rows, what: aggregates.Rows.What },
        /// GROUPING: its value for each of the sets
        grouping: []const i64,
    },
    /// With DISTINCT: groups with arguments that were there
    seen: ?keys.Table = null,

    pub fn init(ctx: *Context, arena: Allocator, call: plan.logical.Aggregate) Allocator.Error!Call {
        const argument_types = try arena.alloc(DataType, call.arguments.len);
        for (argument_types, call.arguments) |*t, argument| t.* = argument.type;
        var c: Call = .{ .call = call, .types = argument_types, .how = undefined };
        if (call.distinct) c.seen = .{ .gpa = ctx.allocator() };
        const what = std.meta.stringToEnum(aggregates.Rows.What, call.function.name);
        const by_order = switch (what orelse .median) {
            .first, .last, .any_value => call.order_by.len > 0,
            else => what != null,
        };
        if (by_order) {
            const ordered = switch (what.?) {
                .median, .quantile_cont, .quantile_disc, .mad, .entropy => &.{},
                else => call.order_by,
            };
            c.how = .{ .rows = .{ .what = what.?, .rows = .{
                .arena = .init(ctx.allocator()),
                .argument_count = call.arguments.len,
                .order_by = ordered,
            } } };
        } else c.how = .{ .state = .of(call) };
        return c;
    }

    pub fn deinit(c: *Call, gpa: Allocator) void {
        if (c.seen) |*seen| seen.deinit();
        switch (c.how) {
            .state => |*s| s.deinit(gpa),
            .rows => |*r| r.rows.deinit(gpa),
            .grouping => {},
        }
    }

    /// Forgets all groups, and gives their memory back
    fn renew(c: *Call, ctx: *Context) void {
        const gpa = ctx.allocator();
        if (c.how != .grouping) c.deinit(gpa);
        if (c.call.distinct) c.seen = .{ .gpa = gpa };
        switch (c.how) {
            .state => |*s| s.* = .of(c.call),
            .rows => |*r| r.rows = .{ .arena = .init(gpa), .argument_count = r.rows.argument_count, .order_by = r.rows.order_by },
            .grouping => {},
        }
    }

    /// About how many bytes it holds for so many groups
    fn held(c: *const Call, count: usize) usize {
        const seen = if (c.seen) |s| s.held() else 0;
        return seen + switch (c.how) {
            .state => count * 24,
            .rows => |r| r.rows.arena.queryCapacity() + r.rows.entries.capacity * @sizeOf(aggregates.Rows.Entry),
            .grouping => 0,
        };
    }

    /// Room for so many groups
    pub fn grow(c: *Call, gpa: Allocator, count: usize) Allocator.Error!void {
        if (c.how == .state) try c.how.state.grow(gpa, count);
    }

    /// `u` changes if some rows were there before. With DISTINCT it has all rows of
    /// its arguments.
    pub fn add(c: *Call, u: *aggregates.Update) Error!void {
        if (c.seen) |*seen| try c.onlyNew(seen, u);
        switch (c.how) {
            .state => |*state| try state.update(u.*),
            .rows => |*r| try r.rows.add(u.*, r.what),
            .grouping => unreachable,
        }
    }

    /// No more rows come
    pub fn end(c: *Call, gpa: Allocator, count: usize) Allocator.Error!void {
        // Room for what comes now
        if (c.seen) |*seen| {
            seen.deinit();
            c.seen = null;
        }
        if (c.how == .rows) try c.how.rows.rows.sort(gpa, count);
    }

    pub fn finish(c: *Call, arena: Allocator, group: usize) Allocator.Error!Value {
        return switch (c.how) {
            .state => |*s| s.finish(arena, group),
            .rows => |*r| r.rows.finish(arena, group, r.what),
            .grouping => unreachable,
        };
    }

    fn onlyNew(c: *const Call, seen: *keys.Table, u: *aggregates.Update) Error!void {
        const ctx = u.ctx;
        const arena = u.scratch;
        const args = try arena.alloc(?Array, c.types.len);
        for (args, u.args[0..args.len]) |*a, arg| a.* = arg;
        const encoded = try keys.encodeAll(arena, u.groups, args, c.types, u.groups.len);
        const numbers = try arena.alloc(u32, u.groups.len);
        var before = seen.count;
        seen.findAll(encoded, numbers) catch |err| return tooMany(ctx, err);
        var rows: std.ArrayList(u32) = .empty;
        var groups: std.ArrayList(u32) = .empty;
        for (numbers, u.groups, 0..) |number, g, i| if (number == before) {
            try rows.append(arena, @intCast(i));
            try groups.append(arena, g);
            before += 1;
        };
        u.rows = rows.items;
        u.groups = groups.items;
    }
};

/// If memory is short, the groups that are there stay. Rows of others go to
/// disk, divided by their key, and each part is grouped later by itself. So an
/// aggregate needs no way to write down what it remembers.
pub const Group = struct {
    base: Base,
    /// Null if the groups come from others
    input: ?Operator,
    /// The columns of the rows
    ids: []const Id,
    column_types: []const DataType,
    node: Node,
    key_types: []const DataType,
    calls: []Call,
    /// For keys that the table does not hold as they were written: the first of
    /// each group
    originals: []?aggregates.State,
    table: keys.Table,
    /// Before the table is asked. Null for keys that are too large, or several sets.
    recent: ?*keys.Recent = null,
    /// How many groups there are
    count: usize = 0,
    /// The next group to hand out. Null until all rows came.
    at: ?usize = null,
    /// Where rows of new groups go. Null while all have room.
    parts: ?spill.Parts = null,
    /// More rows for the groups that are there
    more: ?spill.File = null,
    /// Rows of other groups, for later
    rest: std.ArrayList(Rest) = .empty,
    /// How often the rows were divided
    depth: u32 = 0,

    const Rest = struct { file: spill.File, depth: u32 };
    const Node = @FieldType(plan.logical.Node, "aggregate");
    /// So many files at a time
    const part_count = 16;

    pub fn init(ctx: *Context, arena: Allocator, input: ?Operator, ids: []const Id, column_types: []const DataType, node: Node) Error!Group {
        const key_types = try arena.alloc(DataType, node.keys.len);
        const originals = try arena.alloc(?aggregates.State, node.keys.len);
        for (key_types, originals, node.keys) |*t, *original, key| {
            t.* = key.expr.type;
            original.* = if (keys.needsOriginal(t.*)) .{ .pick = .{ .how = .first, .held = .{ .type = t.* }, .by = null } } else null;
        }
        const calls = try arena.alloc(Call, node.calls.len);
        for (calls, node.calls) |*c, call| {
            if (std.mem.eql(u8, call.function.name, "grouping")) {
                if (call.arguments.len > 63) return ctx.fail(call.arguments[63].span, "GROUPING takes 63 expressions at most", .{});
                const masks = try arena.alloc(i64, node.sets.len);
                for (masks, node.sets) |*mask, set| {
                    mask.* = 0;
                    for (call.arguments) |argument| {
                        const key = for (node.keys, 0..) |k, i| {
                            if (plan.sameExpr(k.expr, argument)) break i;
                        } else unreachable;
                        mask.* = mask.* * 2 + @intFromBool(std.mem.indexOfScalar(usize, set, key) == null);
                    }
                }
                c.* = .{ .call = call, .types = &.{}, .how = .{ .grouping = masks } };
            } else c.* = try .init(ctx, arena, call);
        }
        var recent: ?*keys.Recent = null;
        if (input != null and node.sets.len == 1 and node.sets[0].len == node.keys.len) if (keys.Recent.of(key_types)) |r| {
            recent = try arena.create(keys.Recent);
            recent.?.* = r;
        };
        return .{ .base = .init(ctx), .recent = recent, .input = input, .ids = ids, .column_types = column_types, .node = node, .key_types = key_types, .calls = calls, .originals = originals, .table = .{ .gpa = ctx.allocator() } };
    }

    pub fn close(op: *Group) void {
        const gpa = op.base.ctx.allocator();
        for (op.originals) |*original| if (original.*) |*o| o.deinit(gpa);
        for (op.calls) |*c| c.deinit(gpa);
        op.table.deinit();
        if (op.parts) |*parts| parts.close();
        if (op.more) |*file| file.close(gpa);
        for (op.rest.items) |*r| r.file.close(gpa);
        op.rest.deinit(gpa);
        if (op.input) |input| input.close();
    }

    /// Whether the memory goes to groups, and not for a single one
    fn isCrowded(op: *const Group) bool {
        if (op.isTotal()) return false;
        var held = op.table.held();
        var grows = op.node.sets.len > 1;
        for (op.calls) |*c| {
            held += c.held(op.count);
            grows = grows or c.seen != null or c.how == .rows;
        }
        // Groups that stay may still need more, a row may add one for each set, and
        // those of several threads are held twice for a moment.
        return op.base.ctx.isCrowded(held, if (grows or op.base.ctx.is_part) 4 else 2);
    }

    /// Forgets all groups, and gives their memory back
    fn renew(op: *Group) void {
        const gpa = op.base.ctx.allocator();
        for (op.originals) |*original| if (original.*) |*o| {
            const t = o.pick.held.type;
            o.deinit(gpa);
            o.* = .{ .pick = .{ .how = .first, .held = .{ .type = t }, .by = null } };
        };
        for (op.calls) |*c| c.renew(op.base.ctx);
        op.table.deinit();
        op.table = .{ .gpa = gpa };
        if (op.recent) |r| r.forget();
        op.count = 0;
        op.at = null;
    }

    /// All rows are one group, and that is there without any
    fn isTotal(op: *const Group) bool {
        return op.node.keys.len == 0 and op.node.sets.len == 1;
    }

    pub fn next(op: *Group) Error!?Chunk {
        while (true) {
            if (op.at == null) {
                if (op.input != null and op.depth == 0) {
                    try op.collect();
                    try op.addEmpty();
                }
                if (op.more) |*file| {
                    try op.collectFile(file);
                    file.close(op.base.ctx.allocator());
                    op.more = null;
                }
                try op.end();
            }
            if (try op.hand()) |chunk| return chunk;
            const next_one = op.rest.pop() orelse return null;
            op.renew();
            op.more = next_one.file;
            op.depth = next_one.depth;
        }
    }

    /// Takes all rows in
    fn collect(op: *Group) Error!void {
        while (try op.input.?.next()) |chunk| {
            try op.base.ctx.check();
            _ = op.base.arena.reset(op.base.ctx.retained());
            if (chunk.length > 0) try op.addSets(chunk, 0, op.node.sets.len);
        }
    }

    fn collectFile(op: *Group, file: *const spill.File) Error!void {
        const ctx = op.base.ctx;
        var arena_state: std.heap.ArenaAllocator = .init(ctx.allocator());
        defer arena_state.deinit();
        for (file.chunks.items, 0..) |place, i| {
            try ctx.check();
            _ = arena_state.reset(ctx.retained());
            _ = op.base.arena.reset(ctx.retained());
            const chunk = try file.read(ctx, arena_state.allocator(), i, op.column_types);
            // It was written for one of the sets
            try op.addSets(chunk, place.tag, place.tag + 1);
        }
    }

    /// Adds the rows to their groups in these of the sets, or puts them aside.
    fn addSets(op: *Group, chunk: Chunk, first: usize, end_set: usize) Error!void {
        const ctx = op.base.ctx;
        if (op.parts) |*parts| {
            for (first..end_set) |s| {
                const encoded = try op.keysOf(chunk, s);
                const arena = op.base.arena.allocator();
                const numbers = try arena.alloc(u32, chunk.length);
                op.table.lookup(encoded, numbers);
                var known: std.ArrayList(u32) = .empty;
                var others: std.ArrayList(u32) = .empty;
                var part_of: std.ArrayList(u8) = .empty;
                for (numbers, 0..) |number, i| if (number == keys.Table.missing) {
                    try others.append(arena, @intCast(i));
                    try part_of.append(arena, keys.partOf(encoded.get(i), op.depth, part_count));
                } else try known.append(arena, if (chunk.rows) |r| r[i] else @intCast(i));
                try parts.write(ctx, arena, op.column_types, chunk, others.items, part_of.items, @intCast(s));
                if (known.items.len > 0) try op.add(.{ .columns = chunk.columns, .rows = known.items, .length = known.items.len }, s, s + 1);
            }
        } else {
            try op.add(chunk, first, end_set);
            if (op.isCrowded()) op.parts = try .init(ctx, part_count);
        }
    }

    /// The keys of the rows for one of the sets
    fn keysOf(op: *Group, chunk: Chunk, set: usize) Error!keys.Encoded {
        const arena = op.base.arena.allocator();
        var ev = op.base.evaluator();
        var input = try op.base.input(op.ids, chunk);
        const used = try arena.alloc(?Array, op.node.keys.len);
        @memset(used, null);
        for (op.node.sets[set]) |k| used[k] = ev.evaluate(op.node.keys[k].expr, &input) catch |err| return op.base.failed(&ev, err);
        return keys.encodeAll(arena, try op.prefix(arena, set, chunk.length), used, op.key_types, chunk.length);
    }

    /// No more rows come.
    fn end(op: *Group) Error!void {
        if (op.parts) |*parts| {
            try op.rest.ensureUnusedCapacity(op.base.ctx.allocator(), parts.files.len);
            for (parts.files, 0..) |*file, i| if (file.chunks.items.len > 0) {
                op.rest.appendAssumeCapacity(.{ .file = parts.take(i), .depth = op.depth + 1 });
            };
            parts.close();
            op.parts = null;
        }
        for (op.calls) |*c| try c.end(op.base.ctx.allocator(), op.count);
        op.table.forgetSlots();
        op.at = 0;
    }

    /// Forgets all groups. Only for those that can be merged.
    fn clear(op: *Group) void {
        const gpa = op.base.ctx.allocator();
        for (op.originals) |*original| if (original.*) |*o| o.clear(gpa);
        for (op.calls) |*c| if (c.how == .state) c.how.state.clear(gpa);
        op.table.clear();
        if (op.recent) |r| r.forget();
        op.count = 0;
    }

    fn mergeSome(op: *Group, other: *const Group, from: []const u32) Error!void {
        const at_once = 4096;
        var at: usize = 0;
        while (at < from.len) : (at += at_once) {
            try op.base.ctx.check();
            try op.merge(other, from[at..@min(from.len, at + at_once)]);
        }
    }

    /// Adds these groups of another one for the same node
    fn merge(op: *Group, other: *const Group, from: []const u32) Error!void {
        const ctx = op.base.ctx;
        _ = op.base.arena.reset(op.base.ctx.retained());
        const arena = op.base.arena.allocator();
        const into = try arena.alloc(u32, from.len);
        if (op.isTotal()) {
            @memset(into, 0);
            op.count = 1;
        } else {
            const all: keys.Encoded = .{ .bytes = other.table.bytes.items, .stride = other.table.stride, .ends = other.table.ends.items };
            op.table.findAll(try all.pick(arena, from), into) catch |err| return tooMany(ctx, err);
            op.count = op.table.count;
        }
        const gpa = ctx.allocator();
        for (op.originals, other.originals, op.node.keys) |*mine, theirs, key| if (mine.*) |*o| {
            try o.grow(gpa, op.count);
            try o.merge(.{ .ctx = ctx, .scratch = arena, .from = from, .into = into, .span = key.expr.span }, &theirs.?);
        };
        for (op.calls, other.calls) |*mine, *theirs| if (mine.how != .grouping) {
            try mine.grow(gpa, op.count);
            const span: @FieldType(aggregates.Merge, "span") = if (mine.call.arguments.len > 0) mine.call.arguments[0].span else .{ .start = 0, .end = 0 };
            try mine.how.state.merge(.{ .ctx = ctx, .scratch = arena, .from = from, .into = into, .span = span }, &theirs.how.state);
        };
    }

    /// `first` to `end_set`: the sets
    fn add(op: *Group, chunk: Chunk, first: usize, end_set: usize) Error!void {
        const ctx = op.base.ctx;
        const arena = op.base.arena.allocator();
        const n = chunk.length;
        var ev = op.base.evaluator();
        var input = try op.base.input(op.ids, chunk);
        const columns = try arena.alloc(Array, op.node.keys.len);
        for (columns, op.node.keys) |*column, key| {
            column.* = ev.evaluate(key.expr, &input) catch |err| return op.base.failed(&ev, err);
        }
        // The groups of the rows, for one set after the other
        const some_sets = op.node.sets[first..end_set];
        const groups = try arena.alloc(u32, n * some_sets.len);
        if (op.isTotal()) {
            @memset(groups, 0);
            op.count = 1;
        } else for (some_sets, 0..) |set, s| {
            const used = try arena.alloc(?Array, columns.len);
            @memset(used, null);
            for (set) |k| used[k] = columns[k];
            const recent = if (op.recent) |x| (if (x.is_on) x else null) else null;
            if (recent) |x| if (x.lookup(used, op.key_types, groups)) continue;
            const encoded = try keys.encodeAll(arena, try op.prefix(arena, first + s, n), used, op.key_types, n);
            op.table.findAll(encoded, groups[s * n ..][0..n]) catch |err| return tooMany(ctx, err);
            if (recent) |x| x.learn(used, op.key_types, groups);
            op.count = op.table.count;
        }
        const gpa = ctx.allocator();
        for (op.originals, columns, 0..) |*original, column, k| if (original.*) |*o| {
            try o.grow(gpa, op.count);
            for (some_sets, 0..) |set, s| if (std.mem.indexOfScalar(usize, set, k) != null) {
                try o.update(.{ .ctx = ctx, .scratch = arena, .groups = groups[s * n ..][0..n], .rows = null, .args = &.{column}, .span = op.node.keys[k].expr.span });
            };
        };

        for (op.calls) |*c| {
            if (c.how == .grouping) continue;
            try c.grow(gpa, op.count);
            // Nothing is computed for rows that the filter drops
            var some = input;
            var chosen: ?[]const u32 = null;
            if (c.call.filter) |filter| {
                chosen = ev.select(filter, &input) catch |err| return op.base.failed(&ev, err);
                if (chosen.?.len == 0) continue;
                some = input.some(&ev, chosen.?) catch |err| return op.base.failed(&ev, err);
            }
            const args = try arena.alloc(Array, c.call.arguments.len + c.call.order_by.len);
            for (args, 0..) |*arg, i| {
                const e = if (i < c.call.arguments.len) c.call.arguments[i] else c.call.order_by[i - c.call.arguments.len].expr;
                arg.* = ev.evaluate(e, &some) catch |err| return op.base.failed(&ev, err);
            }
            for (0..some_sets.len) |s| {
                var u: aggregates.Update = .{
                    .ctx = ctx,
                    .scratch = arena,
                    .groups = groups[s * n ..][0..n],
                    .rows = null,
                    .args = args,
                    .span = if (c.call.arguments.len > 0) c.call.arguments[0].span else .{ .start = 0, .end = 0 },
                };
                if (chosen) |rows| {
                    const own = try arena.alloc(u32, rows.len);
                    for (own, rows) |*g, row| g.* = u.groups[row];
                    u.groups = own;
                }
                try c.add(&u);
            }
        }
    }

    /// `()` is a group even if there was no row
    fn addEmpty(op: *Group) Error!void {
        const ctx = op.base.ctx;
        if (op.isTotal()) {
            op.count = 1;
        } else if (op.count == 0) for (op.node.sets, 0..) |set, s| if (set.len == 0) {
            const arena = op.base.arena.allocator();
            const used = try arena.alloc(?Array, op.node.keys.len);
            @memset(used, null);
            var number: [1]u32 = undefined;
            op.table.findAll(try keys.encodeAll(arena, try op.prefix(arena, s, 1), used, op.key_types, 1), &number) catch |err| return tooMany(ctx, err);
            op.count = op.table.count;
        };
        for (op.originals) |*original| if (original.*) |*o| try o.grow(ctx.allocator(), op.count);
        for (op.calls) |*c| try c.grow(ctx.allocator(), op.count);
    }

    /// Rows of two sets are never one group
    fn prefix(op: *const Group, arena: Allocator, set: usize, n: usize) Allocator.Error!?[]const u32 {
        if (op.node.sets.len == 1) return null;
        const out = try arena.alloc(u32, n);
        @memset(out, @intCast(set));
        return out;
    }

    fn hand(op: *Group) Error!?Chunk {
        const from = op.at.?;
        const n = @min(op.count - from, op.base.ctx.batch_rows);
        if (n == 0) return null;
        op.at = from + n;
        const arena = op.base.arena.allocator();
        // Values that are only needed until they are in their column
        var scratch_state: std.heap.ArenaAllocator = .init(op.base.ctx.allocator());
        defer scratch_state.deinit();
        const scratch = scratch_state.allocator();

        const builders = try arena.alloc(columnar.ValueBuilder, op.node.keys.len + op.calls.len);
        for (builders[0..op.key_types.len], op.key_types) |*b, t| b.* = try .init(arena, t);
        for (builders[op.key_types.len..], op.calls) |*b, c| b.* = try .init(arena, c.call.column.type);
        const sets = try arena.alloc(u32, n);
        @memset(sets, 0);
        if (!op.isTotal()) for (from..from + n, sets) |g, *set| {
            var rest = op.table.key(g);
            if (op.node.sets.len > 1) {
                set.* = std.mem.readInt(u32, rest[0..4], .little);
                rest = rest[4..];
            }
            for (builders[0..op.key_types.len], op.key_types, op.originals) |*b, t, *original| {
                var value = try op.table.read(scratch, t, &rest);
                if (value != .null) if (original.*) |*o| {
                    value = try o.finish(scratch, g);
                };
                try op.append(b, value);
            }
        };
        for (builders[op.key_types.len..], op.calls) |*b, *c| {
            for (from..from + n, sets) |g, set| {
                _ = scratch_state.reset(.retain_capacity);
                try op.append(b, if (c.how == .grouping) .{ .int = c.how.grouping[set] } else try c.finish(scratch, g));
            }
        }
        const columns = try arena.alloc(Array, builders.len);
        for (columns, builders) |*column, *b| column.* = try b.finish();
        return .{ .columns = columns, .length = n };
    }

    fn append(op: *Group, b: *columnar.ValueBuilder, value: Value) Error!void {
        b.append(value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return op.base.ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
            error.TypeMismatch, error.UnexpectedNull => unreachable,
        };
    }
};

fn tooMany(ctx: *Context, err: anyerror) Error {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return ctx.fail(.{ .start = 0, .end = 0 }, "there are more than 4 billion groups", .{});
}

/// Groups that several threads find. Each has a table of its own for its rows.
/// The keys are divided by their hash into parts, to which all tables are added:
/// at the end, or as soon as one is large. So no more than a few groups are held
/// twice.
pub const Groups = struct {
    ctx: *Context,
    workers: []Group,
    contexts: []const *Context,
    /// The orders of their inputs
    input_orders: []const *const u64,
    parts: []Group,
    locks: []std.Io.Mutex,
    /// For each worker, while its groups are added
    lists: []List,
    /// What came out: `parts`, or the only worker that found something
    result: []Group = &.{},
    /// How many there are
    orders: u64 = 0,
    taken: std.atomic.Value(usize) = .init(0),
    /// Some groups are in `parts`
    is_large: std.atomic.Value(bool) = .init(false),
    crew: *Crew = undefined,
    /// If memory is short: the rows that come then, in as many files as `parts`
    files: ?spill.Parts = null,
    /// Set after `files`
    is_full: std.atomic.Value(bool) = .init(false),
    lock: std.Io.Mutex = .init,

    /// The groups, those of the first part first
    const List = struct {
        groups: []u32 = &.{},
        starts: []usize = &.{},

        fn deinit(l: *List, gpa: Allocator) void {
            gpa.free(l.groups);
            gpa.free(l.starts);
            l.* = .{};
        }
        fn of(l: List, part: usize) []const u32 {
            return l.groups[l.starts[part]..l.starts[part + 1]];
        }
    };
    /// Fewer are merged by one thread
    const few = 4096;
    /// A table of more leaves the cache.
    const many = 1 << 16;

    pub fn init(ctx: *Context, arena: Allocator, workers: []Group, contexts: []const *Context, input_orders: []const *const u64) Error!Groups {
        // More than threads, as some have more to do
        const parts = try arena.alloc(Group, @min(128, std.math.ceilPowerOfTwoAssert(usize, workers.len * 4)));
        for (parts) |*part| part.* = try .init(ctx, arena, null, workers[0].ids, workers[0].column_types, workers[0].node);
        const locks = try arena.alloc(std.Io.Mutex, parts.len);
        @memset(locks, .init);
        const lists = try arena.alloc(List, workers.len);
        @memset(lists, .{});
        return .{ .ctx = ctx, .workers = workers, .contexts = contexts, .input_orders = input_orders, .parts = parts, .locks = locks, .lists = lists };
    }

    pub fn close(s: *Groups) void {
        for ([_][]Group{ s.workers, s.parts }) |groups| for (groups) |*g| {
            g.close();
            g.base.arena.deinit();
        };
        for (s.lists) |*l| l.deinit(s.ctx.allocator());
        if (s.files) |*files| files.close();
    }

    pub fn prepare(s: *Groups, crew: *Crew) Error!void {
        s.crew = crew;
        var orders: u64 = 0;
        for (s.input_orders) |o| orders += o.*;
        try crew.run(s.contexts[0..@intCast(std.math.clamp(orders, 1, s.workers.len))], s, collect);
        var total: usize = 0;
        var busy: usize = 0;
        for (s.workers, 0..) |w, i| if (w.count > 0) {
            total += w.count;
            busy = if (busy == 0) i + 1 else s.workers.len + 1;
        };
        const is_large = s.is_large.load(.monotonic);
        if (!is_large and busy <= s.workers.len) {
            s.result = s.workers[@max(1, busy) - 1 ..][0..1];
            try s.result[0].addEmpty();
            try s.result[0].end();
        } else {
            s.result = if (!is_large and total <= few) s.parts[0..1] else s.parts;
            const contexts = crew.contexts[0..if (s.result.len == 1) 1 else s.workers.len];
            s.taken.store(0, .monotonic);
            try crew.run(contexts, s, divideAll);
            s.taken.store(0, .monotonic);
            try crew.run(contexts, s, mergeAll);
        }
        s.taken.store(0, .monotonic);
        s.orders = s.result.len;
    }

    fn collect(s: *Groups, i: usize) Error!void {
        const g = &s.workers[i];
        while (try g.input.?.next()) |chunk| {
            try g.base.ctx.check();
            _ = g.base.arena.reset(g.base.ctx.retained());
            if (chunk.length == 0) continue;
            if (s.is_full.load(.acquire)) {
                if (g.count > 0) try s.handOver(i);
                if (g.table.slots.len > 0) g.renew();
                try s.putAside(g, chunk);
                continue;
            }
            try g.add(chunk, 0, g.node.sets.len);
            if (g.count > many) try s.handOver(i);
            const is_crowded = if (s.is_large.load(.monotonic) and !g.isTotal()) g.base.ctx.isCrowded(std.math.maxInt(usize), 4) else g.isCrowded();
            if (is_crowded) try s.fill(g.base.ctx);
        }
    }

    /// From now on, rows go to disk.
    fn fill(s: *Groups, ctx: *Context) Error!void {
        const io = s.ctx.io.?;
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (s.is_full.load(.monotonic)) return;
        // Whoever fails says so in its own context.
        var files: spill.Parts = try .init(ctx, s.parts.len);
        files.ctx = s.ctx;
        s.files = files;
        s.is_large.store(true, .monotonic);
        s.is_full.store(true, .release);
    }

    fn putAside(s: *Groups, g: *Group, chunk: Chunk) Error!void {
        const arena = g.base.arena.allocator();
        const all = try arena.alloc(u32, chunk.length);
        for (all, 0..) |*row, i| row.* = @intCast(i);
        const part_of = try arena.alloc(u8, chunk.length);
        for (0..g.node.sets.len) |set| {
            const encoded = try g.keysOf(chunk, set);
            for (part_of, 0..) |*p, i| p.* = @intCast(keys.tableOf(keys.hash(encoded.get(i)), s.parts.len));
            try s.files.?.write(g.base.ctx, arena, g.column_types, chunk, all, part_of, @intCast(set));
        }
    }

    /// Adds all groups of a worker to the parts, while others may do the same.
    fn handOver(s: *Groups, i: usize) Error!void {
        const io = s.ctx.io.?;
        const g = &s.workers[i];
        const l = &s.lists[i];
        s.is_large.store(true, .monotonic);
        try s.divide(g, l, s.parts.len);
        // First those that nobody else is at. Each worker starts at another one.
        var waits: [128]bool = @splat(false);
        for ([_]bool{ false, true }) |is_second| for (0..s.parts.len) |k| {
            const p = (k + i * 4) % s.parts.len;
            if (is_second) {
                if (!waits[p]) continue;
                s.locks[p].lockUncancelable(io);
            } else if (!s.locks[p].tryLock()) {
                waits[p] = true;
                continue;
            }
            defer s.locks[p].unlock(io);
            s.parts[p].base.ctx = g.base.ctx;
            try s.parts[p].mergeSome(g, l.of(p));
            // All parts together would keep a lot
            _ = s.parts[p].base.arena.reset(.free_all);
        };
        l.deinit(s.ctx.allocator());
        g.clear();
    }

    fn divideAll(s: *Groups, _: usize) Error!void {
        while (true) {
            const w = s.taken.fetchAdd(1, .monotonic);
            if (w >= s.workers.len) return;
            try s.divide(&s.workers[w], &s.lists[w], s.result.len);
        }
    }

    fn divide(s: *Groups, g: *const Group, l: *List, count: usize) Error!void {
        const gpa = s.ctx.allocator();
        l.starts = try gpa.alloc(usize, count + 1);
        @memset(l.starts, 0);
        l.groups = try gpa.alloc(u32, g.count);
        if (count == 1) {
            for (l.groups, 0..) |*n, i| n.* = @intCast(i);
            l.starts[1] = g.count;
            return;
        }
        const part_of = try gpa.alloc(u8, g.count);
        defer gpa.free(part_of);
        for (part_of, 0..) |*p, i| {
            p.* = @intCast(keys.tableOf(keys.hash(g.table.key(i)), count));
            l.starts[p.*] += 1;
        }
        // Where each part ends, and from there down to where it starts
        var at: usize = 0;
        for (l.starts) |*start| {
            at += start.*;
            start.* = at;
        }
        var i = g.count;
        while (i > 0) {
            i -= 1;
            l.starts[part_of[i]] -= 1;
            l.groups[l.starts[part_of[i]]] = @intCast(i);
        }
    }

    fn mergeAll(s: *Groups, thread: usize) Error!void {
        while (true) {
            const p = s.taken.fetchAdd(1, .monotonic);
            if (p >= s.result.len) return;
            const part = &s.result[p];
            part.base.ctx = s.crew.contexts[thread];
            for (s.workers, s.lists) |*w, l| try part.mergeSome(w, l.of(p));
            _ = part.base.arena.reset(.free_all);
            // The rest is read when the part is handed out, one for each thread
            if (s.files) |*files| {
                if (files.files[p].chunks.items.len > 0) part.more = files.take(p);
            } else try part.end();
        }
    }
};

/// Hands out what `Groups` found
pub const GroupsReader = struct {
    base: Base,
    groups: *Groups,
    current: ?*Group = null,
    order: u64 = 0,

    pub fn next(op: *GroupsReader) Error!?Chunk {
        while (true) {
            if (op.current) |g| {
                _ = g.base.arena.reset(op.base.ctx.retained());
                if (try g.next()) |found| {
                    var chunk = found;
                    chunk.order = op.order;
                    return chunk;
                }
                // Room for the next one
                g.renew();
                op.current = null;
            }
            const p = op.groups.taken.fetchAdd(1, .monotonic);
            if (p >= op.groups.result.len) return null;
            op.current = &op.groups.result[p];
            op.current.?.base.ctx = op.base.ctx;
            op.order = p;
            op.base.ctx.order = p;
        }
    }
    pub fn close(_: *GroupsReader) void {}
};

/// The first row of each value. Nothing waits for the end. If memory is short,
/// rows with values that were not there yet go to disk, divided by their value.
pub const Distinct = struct {
    base: Base,
    input: Operator,
    node: Node,
    types: []const DataType,
    column_types: []const DataType,
    table: keys.Table,
    parts: ?spill.Parts = null,
    rest: std.ArrayList(Group.Rest) = .empty,
    /// The file that is being read, and its next chunk
    file: ?Group.Rest = null,
    at: usize = 0,
    /// Of the chunk from the file
    held: std.heap.ArenaAllocator,

    const Node = @FieldType(plan.logical.Node, "distinct");

    pub fn init(ctx: *Context, arena: Allocator, input: Operator, column_types: []const DataType, node: Node) Error!Distinct {
        const out = try arena.alloc(DataType, if (node.on.len > 0) node.on.len else node.columns.len);
        for (out, 0..) |*t, i| t.* = if (node.on.len > 0) node.on[i].type else node.columns[i].type;
        return .{ .base = .init(ctx), .input = input, .node = node, .types = out, .column_types = column_types, .table = .{ .gpa = ctx.allocator() }, .held = .init(ctx.allocator()) };
    }

    pub fn close(op: *Distinct) void {
        const gpa = op.base.ctx.allocator();
        op.table.deinit();
        if (op.parts) |*parts| parts.close();
        for (op.rest.items) |*r| r.file.close(gpa);
        op.rest.deinit(gpa);
        if (op.file) |*f| f.file.close(gpa);
        op.held.deinit();
        op.input.close();
    }

    /// The next rows, from the input or a file
    fn pull(op: *Distinct) Error!?Chunk {
        const ctx = op.base.ctx;
        const gpa = ctx.allocator();
        while (true) {
            if (op.file) |*f| {
                if (op.at < f.file.chunks.items.len) {
                    _ = op.held.reset(ctx.retained());
                    op.at += 1;
                    return try f.file.read(ctx, op.held.allocator(), op.at - 1, op.column_types);
                }
            } else if (op.at == 0) {
                if (try op.input.next()) |chunk| return chunk;
                op.at = 1;
            }
            const depth = if (op.file) |f| f.depth else 0;
            if (op.parts) |*parts| {
                try op.rest.ensureUnusedCapacity(gpa, parts.files.len);
                for (parts.files, 0..) |*file, i| if (file.chunks.items.len > 0) {
                    op.rest.appendAssumeCapacity(.{ .file = parts.take(i), .depth = depth + 1 });
                };
                parts.close();
                op.parts = null;
            }
            const next_one = op.rest.pop() orelse return null;
            if (op.file) |*f| f.file.close(gpa);
            op.file = next_one;
            op.at = 0;
            op.table.deinit();
            op.table = .{ .gpa = gpa };
        }
    }

    pub fn next(op: *Distinct) Error!?Chunk {
        while (try op.pull()) |chunk| {
            try op.base.ctx.check();
            _ = op.base.arena.reset(op.base.ctx.retained());
            const arena = op.base.arena.allocator();
            var ev = op.base.evaluator();
            var input = try op.base.input(op.input.ids, chunk);
            const columns = try arena.alloc(?Array, op.types.len);
            for (columns, 0..) |*column, i| {
                column.* = (if (op.node.on.len > 0) ev.evaluate(op.node.on[i], &input) else input.column(&ev, op.node.columns[i].id)) catch |err| return op.base.failed(&ev, err);
            }
            const numbers = try arena.alloc(u32, chunk.length);
            var before = op.table.count;
            const encoded = try keys.encodeAll(arena, null, columns, op.types, chunk.length);
            if (op.parts) |*parts| {
                op.table.lookup(encoded, numbers);
                var others: std.ArrayList(u32) = .empty;
                var part_of: std.ArrayList(u8) = .empty;
                for (numbers, 0..) |number, i| if (number == keys.Table.missing) {
                    try others.append(arena, @intCast(i));
                    try part_of.append(arena, keys.partOf(encoded.get(i), if (op.file) |f| f.depth else 0, Group.part_count));
                };
                try parts.write(op.base.ctx, arena, op.column_types, chunk, others.items, part_of.items, 0);
                continue;
            }
            op.table.findAll(encoded, numbers) catch |err| return tooMany(op.base.ctx, err);
            var rows: std.ArrayList(u32) = .empty;
            for (numbers, 0..) |number, i| if (number == before) {
                try rows.append(arena, if (chunk.rows) |r| r[i] else @intCast(i));
                before += 1;
            };
            // The rows of DISTINCT ON come in an order that must stay.
            if (op.node.on.len == 0 and op.base.ctx.isCrowded(op.table.held(), 2)) op.parts = try .init(op.base.ctx, Group.part_count);
            if (rows.items.len > 0) return .{ .columns = chunk.columns, .rows = rows.items, .length = rows.items.len, .order = chunk.order };
        }
        return null;
    }
};
