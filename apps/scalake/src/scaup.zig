//! Runs queries in scaupdb, a faster engine that needs all it reads in memory and
//! knows less SQL. It only gets what both engines answer in the same way, and
//! refuses the rest. The binder has checked the query before.

const std = @import("std");
const columnar = @import("columnar");
const exec = @import("exec");
const plan = @import("plan");
const scaupdb = @import("scaupdb");
const sql = @import("sql");
const types = @import("types");
const Allocator = std.mem.Allocator;
const Column = plan.logical.Column;
const logical = plan.logical;

pub const Choice = enum {
    scalake,
    /// scaupdb, or Scalake for what that refuses
    auto,
    /// scaupdb, or an error
    scaupdb,
};

pub const Answer = union(enum) { rows: *Rows, refused: []const u8 };

/// The rows of a query. All of them are in memory.
pub const Rows = struct {
    ctx: *exec.Context,
    memory: Memory,
    db: scaupdb.Database,
    /// What the result lives in
    arena: std.heap.ArenaAllocator,
    result: scaupdb.Result = undefined,
    next_row: usize = 0,

    pub fn close(r: *Rows) void {
        r.arena.deinit();
        r.db.deinit();
        r.ctx.gpa.destroy(r);
    }

    pub fn nextBatch(r: *Rows, columns: []const Column) exec.Error!?*columnar.Batch {
        try r.ctx.check();
        const table = r.result.table;
        const from = r.next_row;
        const count = @min(table.rows - from, r.ctx.batch_rows);
        if (count == 0) return null;
        r.next_row += count;
        const batch: *columnar.Batch = try .create(r.ctx.gpa);
        errdefer batch.release();
        const arena = batch.allocator();
        const fields = try arena.alloc(columnar.Field, columns.len);
        const arrays = try arena.alloc(columnar.Array, columns.len);
        for (fields, arrays, columns, table.columns) |*field, *array, column, given| {
            field.* = .{ .name = column.name, .type = column.type, .nullable = column.nullable };
            array.* = arrayOf(arena, column.type, given, from, count) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ValueTooLong => return r.ctx.fail(nowhere, "a column has more than 2 GB in one batch", .{}),
            };
        }
        batch.finish(fields, arrays, count) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return r.ctx.fail(nowhere, "scaupdb gave other rows than the query has: {s}", .{@errorName(err)}),
        };
        return batch;
    }

    /// Runs the query. Gives a reason if its result is not what is wanted.
    fn start(r: *Rows, text: []const u8, columns: []const Column) !?[]const u8 {
        const arena = r.arena.allocator();
        var parser = try r.db.parser(arena, text);
        const statement = try parser.next() orelse return "there is no query";
        if (statement != .select) return "it is no query";
        r.result = try r.db.execute(arena, statement) orelse return "it gave no rows";
        const table = r.result.table;
        if (table.columns.len != columns.len) return "it sees other columns";
        for (table.columns, columns) |given, wanted| if (!isSame(given, wanted.type, table.rows)) return "a column of the result would have another type";
        return null;
    }
};

const nowhere = sql.Span{ .start = 0, .end = 0 };

/// `text` is one query, and `p` what the binder made of it. The message of a
/// refusal lives in `arena`.
pub fn run(ctx: *exec.Context, arena: Allocator, text: []const u8, p: plan.Plan) exec.Error!Answer {
    // The binder has replaced those of constants
    if (std.ascii.indexOfIgnoreCase(text, "try_cast") != null) return .{ .refused = "it reads less text with TRY_CAST" };
    if (whyNot(p)) |why| return .{ .refused = why };
    const r = try ctx.gpa.create(Rows);
    r.* = .{
        .ctx = ctx,
        .memory = .{ .ctx = ctx },
        .db = .{ .gpa = r.memory.allocator(), .io = ctx.io.?, .threads = ctx.threads },
        .arena = undefined,
    };
    r.arena = .init(r.db.allocator());
    const why = r.start(text, p.columns) catch |err| why: {
        // This is how a query is ended: it gets no more memory
        ctx.check() catch |e| {
            r.close();
            return e;
        };
        break :why switch (err) {
            error.Sql => try arena.dupe(u8, r.db.diag.message),
            error.OutOfMemory => "it needs more memory",
        };
    } orelse return .{ .rows = r };
    r.close();
    ctx.over_limit.store(false, .monotonic);
    return .{ .refused = why };
}

/// Why its answer could be another one than ours. `tests/engines.py` found these.
fn whyNot(p: plan.Plan) ?[]const u8 {
    var look: Look = .{};
    look.visit(p.root);
    if (look.why == null and look.may_be_nan and look.compares_floats) return "it orders NaN in another way";
    return look.why;
}

const Look = struct {
    why: ?[]const u8 = null,
    may_be_nan: bool = false,
    compares_floats: bool = false,

    /// Goes to everything in a plan, whatever it is made of
    fn visit(l: *Look, value: anytype) void {
        const T = @TypeOf(value);
        switch (T) {
            logical.DataType, Column, []const Column, sql.Span, types.Value, *const plan.functions.Function => return,
            logical.Expr => l.expr(value),
            logical.Node => l.node(value),
            logical.Aggregate => l.aggregate(value),
            logical.WindowCall => {
                l.keys(value.partition_by);
                for (value.order_by) |o| l.key(o.expr.type);
                for (value.arguments) |a| if (isFloat(a.type)) {
                    l.compares_floats = true;
                };
            },
            else => {},
        }
        switch (@typeInfo(T)) {
            .pointer => |x| if (x.size == .slice) {
                if (@typeInfo(x.child) != .int) for (value) |item| l.visit(item);
            } else if (x.child != anyopaque) l.visit(value.*),
            .optional => if (value) |x| l.visit(x),
            .@"struct" => |x| inline for (x.fields) |field| l.visit(@field(value, field.name)),
            .@"union" => switch (value) {
                inline else => |x| if (@TypeOf(x) != void) l.visit(x),
            },
            else => {},
        }
    }

    fn expr(l: *Look, e: logical.Expr) void {
        switch (e.kind) {
            .cast => |c| if (isFloat(e.type) and c.operand.type == .string) {
                l.may_be_nan = true;
            },
            .call => |c| {
                const is = struct {
                    fn is(name: []const u8, names: []const []const u8) bool {
                        for (names) |n| if (std.mem.eql(u8, name, n)) return true;
                        return false;
                    }
                }.is;
                const name = c.function.name;
                if (is(name, &.{ "%", "//" }) and !isNotZero(c.arguments[1])) l.why = "it gives NULL for a division by zero";
                if (is(name, &.{"/"}) and !isNotZero(c.arguments[1])) l.may_be_nan = true;
                for (c.arguments) |a| if (isFloat(a.type)) {
                    if (is(name, &.{ "<", "<=", ">", ">=", "<>", "greatest", "least" })) l.compares_floats = true;
                    // As a key of a join too
                    if (is(name, &.{"="})) l.key(a.type);
                };
            },
            .distinct => |d| l.key(d.left.type),
            .in => |i| l.key(i.operand.type),
            .subquery => |s| {
                if (s.kind != .scalar) for (s.columns) |c| l.key(c.type);
                if ((s.kind == .any or s.kind == .all) and s.outer.len > 0) l.why = "it can give other rows for NOT IN with a correlated subquery";
                if (s.kind == .scalar and s.outer.len > 0 and !isNullOfNothing(s.plan)) l.why = "it gives NULL for a subquery without rows";
            },
            else => {},
        }
    }

    fn node(l: *Look, n: logical.Node) void {
        switch (n) {
            .scan => |s| for (s.columns) |c| if (isFloat(c.type)) {
                l.may_be_nan = true;
            },
            .aggregate => |a| for (a.keys) |k| l.key(k.column.type),
            .sort => |s| for (s.by) |o| l.key(o.expr.type),
            .distinct => |d| {
                l.keys(d.on);
                for (d.columns) |c| l.key(c.type);
            },
            .set => |s| if (s.op != .@"union" or !s.all) for (s.columns) |c| l.key(c.type),
            .recursive => |r| if (!r.all) for (r.columns) |c| l.key(c.type),
            else => {},
        }
    }

    fn aggregate(l: *Look, a: logical.Aggregate) void {
        for (a.arguments) |x| if (isFloat(x.type)) {
            if (a.distinct) l.key(x.type);
            const only_adds = for ([_][]const u8{ "sum", "avg", "count" }) |name| {
                if (std.mem.eql(u8, a.function.name, name)) break true;
            } else false;
            if (!only_adds) l.compares_floats = true;
        };
    }

    fn keys(l: *Look, items: []const logical.Expr) void {
        for (items) |e| l.key(e.type);
    }
    fn key(l: *Look, t: logical.DataType) void {
        if (isFloat(t)) l.why = "it tells 0.0 from -0.0";
    }
};

fn isFloat(t: logical.DataType) bool {
    return t == .float64 or t == .float32;
}

fn isNotZero(e: logical.Expr) bool {
    return switch (e.kind) {
        .constant => |v| switch (v) {
            .int => |x| x != 0,
            .float => |x| x != 0,
            else => false,
        },
        // 0.4 can become 0
        .cast => |c| (isFloat(e.type) or c.operand.type.integerRange() != null) and isNotZero(c.operand.*),
        else => false,
    };
}

/// Whether a subquery of one value gives null if it finds no rows, or is a plain
/// count. Only that comes out right.
fn isNullOfNothing(n: *const logical.Node) bool {
    if (n.* != .project or n.project.items.len != 1 or n.project.input.* != .aggregate) return false;
    const a = n.project.input.aggregate;
    if (a.keys.len > 0) return false;
    const e = n.project.items[0].expr;
    if (e.kind == .column) return true;
    for (a.calls) |c| if (std.mem.startsWith(u8, c.function.name, "count")) return false;
    return isStrict(e);
}

fn isStrict(e: logical.Expr) bool {
    return switch (e.kind) {
        .column => true,
        .constant => |v| v != .null,
        .cast => |c| isStrict(c.operand.*),
        .call => |c| for ([_][]const u8{ "+", "-", "*", "/" }) |name| {
            if (std.mem.eql(u8, c.function.name, name)) break for (c.arguments) |a| {
                if (!isStrict(a)) break false;
            } else true;
        } else false,
        else => false,
    };
}

/// Memory of the query, until it is cancelled
const Memory = struct {
    ctx: *exec.Context,

    fn allocator(m: *Memory) Allocator {
        return .{ .ptr = m, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn of(context: *anyopaque) *Memory {
        return @ptrCast(@alignCast(context));
    }
    fn alloc(context: *anyopaque, length: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const m = of(context);
        m.ctx.check() catch return null;
        return m.ctx.allocator().rawAlloc(length, alignment, ra);
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, ra: usize) bool {
        return of(context).ctx.allocator().rawResize(memory, alignment, length, ra);
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, length: usize, ra: usize) ?[*]u8 {
        return of(context).ctx.allocator().rawRemap(memory, alignment, length, ra);
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        of(context).ctx.allocator().rawFree(memory, alignment, ra);
    }
};

/// Whether every value of the column is one of the type
fn isSame(given: anytype, wanted: columnar.DataType, rows: usize) bool {
    return switch (given.type.kind) {
        .bigint => switch (wanted) {
            .decimal => |d| d.scale == 0 and (d.precision > 18 or rows == 0 or @max(@abs(given.min), @abs(given.max)) < std.math.pow(u64, 10, d.precision)),
            else => {
                const range = wanted.integerRange() orelse return false;
                return rows == 0 or (given.min >= range.min and given.max <= range.max);
            },
        },
        // 18 digits are the most that it has
        .decimal => wanted == .decimal and wanted.decimal.scale == given.type.scale and wanted.decimal.precision >= given.type.precision,
        .date => wanted == .date and (rows == 0 or (given.min >= std.math.minInt(i32) and given.max <= std.math.maxInt(i32))),
        .timestamp => wanted == .timestamp,
        .varchar => wanted == .string,
        .boolean => wanted == .boolean,
        .double => wanted == .float64,
    };
}

fn arrayOf(arena: Allocator, t: columnar.DataType, given: anytype, from: usize, count: usize) error{ OutOfMemory, ValueTooLong }!columnar.Array {
    switch (t) {
        inline .boolean, .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .date, .timestamp, .float64, .decimal, .string => |_, tag| {
            const Builder = columnar.Builder(tag);
            var builder: Builder = if (tag == .decimal) .initDecimal(arena, t.decimal) else .init(arena);
            try builder.reserve(count);
            switch (given.values) {
                inline else => |values| for (values[from..][0..count], from..) |value, row| {
                    if (given.valid) |bits| if (bits[row / 64] >> @intCast(row % 64) & 1 == 0) {
                        try builder.appendNull();
                        continue;
                    };
                    const v: i64 = value;
                    try builder.append(switch (tag) {
                        .boolean => v != 0,
                        .float64 => @bitCast(v),
                        .string => given.strings.?.items[@intCast(v)],
                        else => @intCast(v),
                    });
                },
            }
            return builder.finish();
        },
        // `isSame` lets no other pass
        else => unreachable,
    }
}
