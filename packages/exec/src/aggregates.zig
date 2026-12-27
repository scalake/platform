//! What aggregates remember about each group.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const sql = @import("sql");
const plan = @import("plan");
const eval = @import("eval.zig");
const kernels = @import("kernels.zig");
const keys = @import("keys.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Context = @import("operators.zig").Context;
const DataType = types.DataType;
const Error = @import("operators.zig").Error;
const Pick = columnar.Pick;
const Value = types.Value;

/// Rows for the aggregates: `rows[i]` of the arguments belongs to `groups[i]`.
pub const Update = struct {
    ctx: *Context,
    scratch: Allocator,
    groups: []const u32,
    /// All rows in order if null
    rows: ?[]const u32,
    args: []const Array,
    span: sql.Span,

    fn row(u: Update, i: usize) usize {
        return if (u.rows) |rows| rows[i] else i;
    }
};

pub const Merge = struct { ctx: *Context, scratch: Allocator, from: []const u32, into: []const u32, span: sql.Span };

/// Whether several threads can compute it, each for some of the rows. Not if the
/// order counts, or if all rows are needed.
pub fn canMerge(call: plan.logical.Aggregate) bool {
    if (call.distinct or call.order_by.len > 0) return false;
    const alone: std.StaticStringMap(void) = .initComptime(.{ .{"list"}, .{"string_agg"}, .{"median"}, .{"quantile_cont"}, .{"quantile_disc"}, .{"first"}, .{"last"}, .{"approx_quantile"}, .{"mode"}, .{"mad"}, .{"entropy"} });
    return !alone.has(call.function.name);
}

/// Those that look at a row once
pub const State = union(enum) {
    count: Count,
    sum_whole: SumWhole,
    sum_float: SumFloat,
    sum_interval: SumInterval,
    pick: Picked,
    truth: Truth,
    moments: Moments,
    bits: Bits,
    exact: Exact,
    shape: Shape,
    pairs: Pairs,
    distinct: Distinct,
    digest: Digest,

    /// Not for those that need all their values: they have `Rows`.
    pub fn of(call: plan.logical.Aggregate) State {
        const Name = enum { count_star, count, count_if, sum, avg, min, max, arg_min, arg_max, any_value, first, last, bool_and, bool_or, stddev_samp, stddev_pop, var_samp, var_pop, corr, covar_samp, covar_pop, approx_count_distinct, approx_quantile, bit_and, bit_or, bit_xor, product, geomean, sum_exact, avg_exact, wavg, sem, skewness, kurtosis, kurtosis_pop, regr_avgx, regr_avgy, regr_intercept, regr_r2, regr_slope, regr_sxx, regr_sxy, regr_syy, regr_count };
        const name = std.meta.stringToEnum(Name, call.function.name).?;
        const t = call.column.type;
        return switch (name) {
            .count_star => .{ .count = .{ .what = .rows } },
            .count => .{ .count = .{ .what = .values } },
            .count_if => .{ .count = .{ .what = .true_ones } },
            .sum, .avg => switch (t) {
                .interval => .{ .sum_interval = .{ .average = name == .avg } },
                .float64 => .{ .sum_float = .{ .average = name == .avg } },
                else => .{ .sum_whole = .{} },
            },
            inline .min, .max, .arg_min, .arg_max, .any_value, .first, .last => |n| .{ .pick = .{
                .how = switch (n) {
                    .min, .arg_min => .least,
                    .max, .arg_max => .greatest,
                    .any_value => .any,
                    .first => .first,
                    .last => .last,
                    else => comptime unreachable,
                },
                .held = .{ .type = t },
                .by = if (n == .arg_min or n == .arg_max) .{ .type = call.arguments[1].type } else null,
            } },
            .bool_and => .{ .truth = .{ .wanted = false } },
            .bool_or => .{ .truth = .{ .wanted = true } },
            .stddev_samp => .{ .moments = .{ .root = true, .sample = true } },
            .stddev_pop => .{ .moments = .{ .root = true, .sample = false } },
            .var_samp => .{ .moments = .{ .root = false, .sample = true } },
            .var_pop => .{ .moments = .{ .root = false, .sample = false } },
            .sem => .{ .moments = .{ .root = true, .sample = false, .of_mean = true } },
            inline .bit_and, .bit_or, .bit_xor => |n| .{ .bits = .{ .how = @field(@FieldType(Bits, "how"), @tagName(n)) } },
            inline .product, .geomean, .sum_exact, .avg_exact, .wavg => |n| .{ .exact = .{ .how = @field(@FieldType(Exact, "how"), @tagName(n)) } },
            inline .skewness, .kurtosis, .kurtosis_pop => |n| .{ .shape = .{ .how = @field(@FieldType(Shape, "how"), @tagName(n)) } },
            inline .regr_avgx, .regr_avgy, .regr_intercept, .regr_r2, .regr_slope, .regr_sxx, .regr_sxy, .regr_syy, .regr_count => |n| .{ .pairs = .{ .what = @field(@FieldType(Pairs, "what"), @tagName(n)) } },
            .corr => .{ .pairs = .{ .what = .corr } },
            .covar_samp => .{ .pairs = .{ .what = .sample } },
            .covar_pop => .{ .pairs = .{ .what = .population } },
            .approx_count_distinct => .{ .distinct = .{} },
            .approx_quantile => .{ .digest = .{} },
        };
    }

    pub fn deinit(s: *State, gpa: Allocator) void {
        switch (s.*) {
            inline else => |*x| x.deinit(gpa),
        }
    }

    /// Room for so many groups
    pub fn grow(s: *State, gpa: Allocator, groups: usize) Allocator.Error!void {
        switch (s.*) {
            inline else => |*x| try x.grow(gpa, groups),
        }
    }

    pub fn update(s: *State, u: Update) Error!void {
        if (u.groups.len == 0) return;
        switch (s.*) {
            inline else => |*x| try x.update(u),
        }
    }

    /// Forgets all groups. What is needed again soon keeps its memory.
    pub fn clear(s: *State, gpa: Allocator) void {
        switch (s.*) {
            .pick => |*x| {
                x.deinit(gpa);
                x.held = .{ .type = x.held.type };
                if (x.by) |*by| by.* = .{ .type = by.type };
            },
            .distinct => |*x| {
                x.deinit(gpa);
                x.* = .{};
            },
            .digest => unreachable, // `canMerge` leaves it out
            inline else => |*x| inline for (@typeInfo(@TypeOf(x.*)).@"struct".fields) |f| {
                if (@hasDecl(if (@typeInfo(f.type) == .@"struct") f.type else struct {}, "clearRetainingCapacity")) @field(x, f.name).clearRetainingCapacity();
            },
        }
    }

    /// Adds what another one of the same kind knows about its groups `from` to
    /// `into`. Both are as long.
    pub fn merge(s: *State, m: Merge, other: *const State) Error!void {
        switch (s.*) {
            inline else => |*x, tag| try x.merge(m, &@field(other, @tagName(tag))),
        }
    }

    pub fn finish(s: *State, arena: Allocator, group: usize) Allocator.Error!Value {
        switch (s.*) {
            inline else => |*x| return x.finish(arena, group),
        }
    }
};

fn fill(comptime T: type, gpa: Allocator, list: *std.ArrayList(T), length: usize, value: T) Allocator.Error!void {
    if (length > list.items.len) try list.appendNTimes(gpa, value, length - list.items.len);
}

const Count = struct {
    what: enum { rows, values, true_ones },
    counts: std.ArrayList(i64) = .empty,

    fn deinit(s: *Count, gpa: Allocator) void {
        s.counts.deinit(gpa);
    }
    fn grow(s: *Count, gpa: Allocator, groups: usize) !void {
        try fill(i64, gpa, &s.counts, groups, 0);
    }
    fn update(s: *Count, u: Update) Error!void {
        const counts = s.counts.items;
        if (s.what == .rows or (s.what == .values and u.args[0].null_count == 0)) {
            for (u.groups) |g| counts[g] += 1;
            return;
        }
        const a = u.args[0];
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (!a.isNull(row) and (s.what == .values or a.value(.boolean, row))) counts[g] += 1;
        }
    }
    fn merge(s: *Count, m: Merge, other: *const Count) Error!void {
        for (m.from, m.into) |a, b| s.counts.items[b] += other.counts.items[a];
    }
    fn finish(s: *Count, _: Allocator, group: usize) !Value {
        return .{ .int = s.counts.items[group] };
    }
};

const SumWhole = struct {
    sums: std.ArrayList(i128) = .empty,
    seen: std.ArrayList(bool) = .empty,

    fn deinit(s: *SumWhole, gpa: Allocator) void {
        s.sums.deinit(gpa);
        s.seen.deinit(gpa);
    }
    fn grow(s: *SumWhole, gpa: Allocator, groups: usize) !void {
        try fill(i128, gpa, &s.sums, groups, 0);
        try fill(bool, gpa, &s.seen, groups, false);
    }
    fn update(s: *SumWhole, u: Update) Error!void {
        const a = u.args[0];
        const limit = types.decimal.pow10(types.decimal.max_precision);
        switch (a.type) {
            inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal => |_, k| {
                const values = a.values(k);
                if (u.rows == null and a.null_count == 0) {
                    const sums = s.sums.items;
                    const seen = s.seen.items;
                    for (u.groups, values[0..u.groups.len]) |g, v| {
                        const sum = sums[g] + v;
                        sums[g] = sum;
                        seen[g] = true;
                        if (@abs(sum) >= limit) return u.ctx.fail(u.span, "the sum has more than 38 digits", .{});
                    }
                    return;
                }
                for (u.groups, 0..) |g, i| {
                    const row = u.row(i);
                    if (a.isNull(row)) continue;
                    // Both are less than 10^38, and twice that still fits
                    s.sums.items[g] += values[row];
                    s.seen.items[g] = true;
                    if (@abs(s.sums.items[g]) >= limit) return u.ctx.fail(u.span, "the sum has more than 38 digits", .{});
                }
            },
            else => unreachable,
        }
    }
    fn merge(s: *SumWhole, m: Merge, other: *const SumWhole) Error!void {
        for (m.from, m.into) |a, b| if (other.seen.items[a]) {
            s.sums.items[b] += other.sums.items[a];
            s.seen.items[b] = true;
            if (@abs(s.sums.items[b]) >= types.decimal.pow10(types.decimal.max_precision)) return m.ctx.fail(m.span, "the sum has more than 38 digits", .{});
        };
    }
    fn finish(s: *SumWhole, _: Allocator, group: usize) !Value {
        return if (s.seen.items[group]) .{ .int = s.sums.items[group] } else .null;
    }
};

const SumFloat = struct {
    average: bool,
    sums: std.ArrayList(f64) = .empty,
    counts: std.ArrayList(u64) = .empty,

    fn deinit(s: *SumFloat, gpa: Allocator) void {
        s.sums.deinit(gpa);
        s.counts.deinit(gpa);
    }
    fn grow(s: *SumFloat, gpa: Allocator, groups: usize) !void {
        try fill(f64, gpa, &s.sums, groups, 0);
        try fill(u64, gpa, &s.counts, groups, 0);
    }
    fn update(s: *SumFloat, u: Update) Error!void {
        const a = u.args[0];
        switch (a.type) {
            inline .float32, .float64 => |_, k| {
                const values = a.values(k);
                if (u.rows == null and a.null_count == 0) {
                    const sums = s.sums.items;
                    const counts = s.counts.items;
                    for (u.groups, values[0..u.groups.len]) |g, v| {
                        sums[g] += v;
                        counts[g] += 1;
                    }
                    return;
                }
                for (u.groups, 0..) |g, i| {
                    const row = u.row(i);
                    if (a.isNull(row)) continue;
                    s.sums.items[g] += values[row];
                    s.counts.items[g] += 1;
                }
            },
            else => unreachable,
        }
    }
    fn merge(s: *SumFloat, m: Merge, other: *const SumFloat) Error!void {
        for (m.from, m.into) |a, b| if (other.counts.items[a] > 0) {
            s.sums.items[b] += other.sums.items[a];
            s.counts.items[b] += other.counts.items[a];
        };
    }
    fn finish(s: *SumFloat, _: Allocator, group: usize) !Value {
        const n = s.counts.items[group];
        if (n == 0) return .null;
        const sum = s.sums.items[group];
        return .{ .float = if (s.average) sum / @as(f64, @floatFromInt(n)) else sum };
    }
};

const SumInterval = struct {
    average: bool,
    sums: std.ArrayList(types.Interval) = .empty,
    counts: std.ArrayList(u64) = .empty,

    fn deinit(s: *SumInterval, gpa: Allocator) void {
        s.sums.deinit(gpa);
        s.counts.deinit(gpa);
    }
    fn grow(s: *SumInterval, gpa: Allocator, groups: usize) !void {
        try fill(types.Interval, gpa, &s.sums, groups, .{});
        try fill(u64, gpa, &s.counts, groups, 0);
    }
    fn update(s: *SumInterval, u: Update) Error!void {
        for (u.groups, 0..) |g, i| {
            if (u.args[0].isNull(u.row(i))) continue;
            const v = u.args[0].value(.interval, u.row(i));
            try s.add(u.ctx, u.span, g, v, 1);
        }
    }
    fn add(s: *SumInterval, ctx: *Context, span: sql.Span, group: u32, v: types.Interval, count: u64) Error!void {
        const sum = &s.sums.items[group];
        inline for (.{ "months", "days", "micros" }) |part| {
            @field(sum, part) = std.math.add(@TypeOf(@field(v, part)), @field(sum, part), @field(v, part)) catch
                return ctx.fail(span, "the sum of the intervals is out of range", .{});
        }
        s.counts.items[group] += count;
    }
    fn merge(s: *SumInterval, m: Merge, other: *const SumInterval) Error!void {
        for (m.from, m.into) |a, b| try s.add(m.ctx, m.span, b, other.sums.items[a], other.counts.items[a]);
    }
    fn finish(s: *SumInterval, _: Allocator, group: usize) !Value {
        const count = s.counts.items[group];
        if (count == 0) return .null;
        const sum = s.sums.items[group];
        if (!s.average) return .{ .interval = sum };
        // What is left of a month is counted in days, and of a day in hours
        const n: i128 = count;
        const days = @as(i128, sum.days) + @rem(sum.months, n) * 30;
        const micros = @as(i128, sum.micros) + @rem(days, n) * types.calendar.micros_per_day;
        return .{ .interval = .{
            .months = @intCast(@divTrunc(sum.months, n)),
            .days = @intCast(@divTrunc(days, n)),
            .micros = @intCast(@divTrunc(micros, n)),
        } };
    }
};

/// One value of any type for each group. Up to 16 bytes are kept in place.
const Held = struct {
    type: DataType,
    cells: std.ArrayList(Cell) = .empty,
    tags: std.ArrayList(Tag) = .empty,

    const Tag = enum(u8) { none, null, value };
    const Cell = extern union {
        bytes: [16]u8,
        /// Written by `keys.encode`. The memory is used again for the next value.
        away: extern struct { ptr: ?[*]u8 = null, length: u32 = 0, capacity: u32 = 0 },
    };

    fn isInPlace(h: *const Held) bool {
        return switch (columnar.array.Layout.of(h.type)) {
            .bits, .fixed => true,
            else => false,
        };
    }
    fn deinit(h: *Held, gpa: Allocator) void {
        if (!h.isInPlace()) for (h.cells.items) |c| if (c.away.ptr) |ptr| gpa.free(ptr[0..c.away.capacity]);
        h.cells.deinit(gpa);
        h.tags.deinit(gpa);
    }
    fn grow(h: *Held, gpa: Allocator, groups: usize) !void {
        try fill(Cell, gpa, &h.cells, groups, .{ .away = .{} });
        try fill(Tag, gpa, &h.tags, groups, .none);
    }

    fn set(h: *Held, u: Update, group: u32, a: Array, row: usize) Error!void {
        if (a.isNull(row)) {
            h.tags.items[group] = .null;
            return;
        }
        const cell = &h.cells.items[group];
        switch (h.type) {
            .boolean => cell.bytes[0] = @intFromBool(a.value(.boolean, row)),
            .string, .binary, .list, .map, .@"struct" => {
                var out: std.ArrayList(u8) = .empty;
                try keys.encode(u.scratch, &out, a, row, .exact);
                const length = std.math.cast(u32, out.items.len) orelse return u.ctx.fail(u.span, "a value has more than 4 GB", .{});
                const gpa = u.ctx.allocator();
                if (cell.away.capacity < length) {
                    const capacity: u32 = @intCast(@min(std.math.maxInt(u32), @as(u64, length) + length / 4));
                    const bigger = try gpa.alloc(u8, capacity);
                    if (cell.away.ptr) |ptr| gpa.free(ptr[0..cell.away.capacity]);
                    cell.away = .{ .ptr = bigger.ptr, .capacity = capacity };
                }
                @memcpy(cell.away.ptr.?[0..length], out.items);
                cell.away.length = length;
            },
            inline else => |_, k| {
                const v = a.value(k, row);
                cell.bytes[0..@sizeOf(@TypeOf(v))].* = std.mem.toBytes(v);
            },
        }
        h.tags.items[group] = .value;
    }

    /// Points into the cell
    fn get(h: *const Held, arena: Allocator, group: usize) Allocator.Error!Value {
        if (h.tags.items[group] != .value) return .null;
        const cell = &h.cells.items[group];
        var rest: []const u8 = undefined;
        var buffer: [17]u8 = undefined;
        if (h.isInPlace()) {
            buffer = .{1} ++ cell.bytes;
            rest = &buffer;
        } else rest = cell.away.ptr.?[0..cell.away.length];
        return keys.decode(arena, h.type, &rest);
    }

    /// How a value that is not null compares with the one held
    fn order(h: *const Held, u: Update, group: u32, a: Array, row: usize) Error!std.math.Order {
        const cell = &h.cells.items[group];
        switch (h.type) {
            .boolean => return std.math.order(@intFromBool(a.value(.boolean, row)), cell.bytes[0]),
            // After the flag and the length
            inline .string, .binary => |_, k| return std.mem.order(u8, a.value(k, row), cell.away.ptr.?[5..cell.away.length]),
            .list, .map, .@"struct" => {
                var b: columnar.ValueBuilder = try .init(u.scratch, h.type);
                b.append(try h.get(u.scratch, group)) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable,
                };
                return eval.order(a, row, try b.finish(), 0);
            },
            .interval => return std.math.order(eval.normal(a.value(.interval, row)), eval.normal(std.mem.bytesToValue(types.Interval, &cell.bytes))),
            inline else => |_, k| {
                const T = columnar.array.Scalar(k);
                return kernels.order(T, a.value(k, row), std.mem.bytesToValue(T, cell.bytes[0..@sizeOf(T)]));
            },
        }
    }
};

/// The value of one of the rows
const Picked = struct {
    how: enum { least, greatest, any, first, last },
    held: Held,
    /// What decides, if not the value
    by: ?Held,

    fn deinit(s: *Picked, gpa: Allocator) void {
        s.held.deinit(gpa);
        if (s.by) |*by| by.deinit(gpa);
    }
    fn grow(s: *Picked, gpa: Allocator, groups: usize) !void {
        try s.held.grow(gpa, groups);
        if (s.by) |*by| try by.grow(gpa, groups);
    }
    fn update(s: *Picked, u: Update) Error!void {
        const a = u.args[0];
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            const is_new = s.held.tags.items[g] == .none;
            switch (s.how) {
                .last => try s.held.set(u, g, a, row),
                .first => if (is_new) try s.held.set(u, g, a, row),
                .any => if (is_new and !a.isNull(row)) try s.held.set(u, g, a, row),
                .least, .greatest => {
                    // A row without one of the two does not count
                    const wanted: std.math.Order = if (s.how == .least) .lt else .gt;
                    if (a.isNull(row)) continue;
                    if (s.by) |*by| {
                        if (u.args[1].isNull(row)) continue;
                        if (!is_new and try by.order(u, g, u.args[1], row) != wanted) continue;
                        try by.set(u, g, u.args[1], row);
                    } else if (!is_new and try s.held.order(u, g, a, row) != wanted) continue;
                    try s.held.set(u, g, a, row);
                },
            }
        }
    }
    /// What the other one holds is looked at like rows.
    fn merge(s: *Picked, m: Merge, other: *const Picked) Error!void {
        var values: columnar.ValueBuilder = try .init(m.scratch, s.held.type);
        var by: ?columnar.ValueBuilder = if (s.by) |x| try .init(m.scratch, x.type) else null;
        var into: std.ArrayList(u32) = .empty;
        for (m.from, m.into) |a, b| {
            if (other.held.tags.items[a] == .none) continue;
            try into.append(m.scratch, b);
            try put(m, &values, try other.held.get(m.scratch, a));
            if (by) |*x| try put(m, x, try other.by.?.get(m.scratch, a));
        }
        if (into.items.len == 0) return;
        const args = [_]Array{ try values.finish(), if (by) |*x| try x.finish() else undefined };
        try s.update(.{ .ctx = m.ctx, .scratch = m.scratch, .groups = into.items, .rows = null, .args = args[0..if (by == null) 1 else 2], .span = m.span });
    }
    fn put(m: Merge, b: *columnar.ValueBuilder, value: Value) Error!void {
        b.append(value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return m.ctx.fail(m.span, "a column has more than 2 GB in one batch", .{}),
            error.TypeMismatch, error.UnexpectedNull => unreachable,
        };
    }
    fn finish(s: *Picked, arena: Allocator, group: usize) !Value {
        return s.held.get(arena, group);
    }
};

const Truth = struct {
    /// The value that decides, once it is there
    wanted: bool,
    found: std.ArrayList(Found) = .empty,

    const Found = enum(u8) { nothing, other, wanted };

    fn deinit(s: *Truth, gpa: Allocator) void {
        s.found.deinit(gpa);
    }
    fn grow(s: *Truth, gpa: Allocator, groups: usize) !void {
        try fill(Found, gpa, &s.found, groups, .nothing);
    }
    fn update(s: *Truth, u: Update) Error!void {
        const a = u.args[0];
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (a.isNull(row)) continue;
            const found = &s.found.items[g];
            if (a.value(.boolean, row) == s.wanted) found.* = .wanted else if (found.* == .nothing) found.* = .other;
        }
    }
    fn merge(s: *Truth, m: Merge, other: *const Truth) Error!void {
        for (m.from, m.into) |a, b| {
            const found = &s.found.items[b];
            found.* = @enumFromInt(@max(@intFromEnum(found.*), @intFromEnum(other.found.items[a])));
        }
    }
    fn finish(s: *Truth, _: Allocator, group: usize) !Value {
        return switch (s.found.items[group]) {
            .nothing => .null,
            .other => .{ .boolean = !s.wanted },
            .wanted => .{ .boolean = s.wanted },
        };
    }
};

/// Welford's way: exact enough when the values are large and close together
const Moments = struct {
    root: bool,
    sample: bool,
    /// The error of the mean
    of_mean: bool = false,
    groups: std.ArrayList(One) = .empty,

    const One = struct { count: f64 = 0, mean: f64 = 0, squares: f64 = 0 };

    fn deinit(s: *Moments, gpa: Allocator) void {
        s.groups.deinit(gpa);
    }
    fn grow(s: *Moments, gpa: Allocator, groups: usize) !void {
        try fill(One, gpa, &s.groups, groups, .{});
    }
    fn update(s: *Moments, u: Update) Error!void {
        const a = u.args[0];
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (a.isNull(row)) continue;
            const v = a.value(.float64, row);
            const one = &s.groups.items[g];
            one.count += 1;
            const difference = v - one.mean;
            one.mean += difference / one.count;
            one.squares += difference * (v - one.mean);
        }
    }
    /// Chan, Golub and LeVeque, 1979
    fn merge(s: *Moments, m: Merge, other: *const Moments) Error!void {
        for (m.from, m.into) |a, b| {
            const x = other.groups.items[a];
            const one = &s.groups.items[b];
            if (x.count == 0) continue;
            const count = one.count + x.count;
            const difference = x.mean - one.mean;
            one.squares += x.squares + difference * difference * one.count * x.count / count;
            one.mean += difference * x.count / count;
            one.count = count;
        }
    }
    fn finish(s: *Moments, _: Allocator, group: usize) !Value {
        const one = s.groups.items[group];
        const n = one.count - @as(f64, if (s.sample) 1 else 0);
        if (n <= 0) return .null;
        const variance = one.squares / n;
        if (s.of_mean) return .{ .float = @sqrt(variance) / @sqrt(n) };
        return .{ .float = if (s.root) @sqrt(variance) else variance };
    }
};

const Bits = struct {
    how: enum { bit_and, bit_or, bit_xor },
    values: std.ArrayList(i64) = .empty,
    seen: std.ArrayList(bool) = .empty,

    fn deinit(s: *Bits, gpa: Allocator) void {
        s.values.deinit(gpa);
        s.seen.deinit(gpa);
    }
    fn grow(s: *Bits, gpa: Allocator, groups: usize) !void {
        try fill(i64, gpa, &s.values, groups, if (s.how == .bit_and) -1 else 0);
        try fill(bool, gpa, &s.seen, groups, false);
    }
    fn add(s: *Bits, group: u32, v: i64) void {
        const to = &s.values.items[group];
        switch (s.how) {
            .bit_and => to.* &= v,
            .bit_or => to.* |= v,
            .bit_xor => to.* ^= v,
        }
        s.seen.items[group] = true;
    }
    fn update(s: *Bits, u: Update) Error!void {
        for (u.groups, 0..) |g, i| if (!u.args[0].isNull(u.row(i))) s.add(g, u.args[0].value(.int64, u.row(i)));
    }
    fn merge(s: *Bits, m: Merge, other: *const Bits) Error!void {
        for (m.from, m.into) |a, b| if (other.seen.items[a]) s.add(b, other.values.items[a]);
    }
    fn finish(s: *Bits, _: Allocator, group: usize) !Value {
        return if (s.seen.items[group]) .{ .int = s.values.items[group] } else .null;
    }
};

/// Sums that also keep what rounding took away (Neumaier), and products
const Exact = struct {
    how: enum { product, geomean, sum_exact, avg_exact, wavg },
    groups: std.ArrayList(One) = .empty,

    const Sum = struct {
        value: f64 = 0,
        rest: f64 = 0,
        fn add(s: *Sum, v: f64) void {
            const sum = s.value + v;
            if (std.math.isFinite(sum)) s.rest += if (@abs(s.value) >= @abs(v)) (s.value - sum) + v else (v - sum) + s.value;
            s.value = sum;
        }
        fn get(s: Sum) f64 {
            return s.value + s.rest;
        }
    };
    const One = struct { count: u64 = 0, sum: Sum = .{}, weights: Sum = .{}, product: f64 = 1 };

    fn deinit(s: *Exact, gpa: Allocator) void {
        s.groups.deinit(gpa);
    }
    fn grow(s: *Exact, gpa: Allocator, groups: usize) !void {
        try fill(One, gpa, &s.groups, groups, .{});
    }
    fn update(s: *Exact, u: Update) Error!void {
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (u.args[0].isNull(row) or (s.how == .wavg and u.args[1].isNull(row))) continue;
            const v = u.args[0].value(.float64, row);
            const one = &s.groups.items[g];
            one.count += 1;
            switch (s.how) {
                .product => one.product *= v,
                .geomean => one.sum.add(@log(v)),
                .sum_exact, .avg_exact => one.sum.add(v),
                .wavg => {
                    const weight = u.args[1].value(.float64, row);
                    one.sum.add(v * weight);
                    one.weights.add(weight);
                },
            }
        }
    }
    fn merge(s: *Exact, m: Merge, other: *const Exact) Error!void {
        for (m.from, m.into) |a, b| {
            const x = other.groups.items[a];
            const one = &s.groups.items[b];
            one.count += x.count;
            one.product *= x.product;
            inline for (.{ "sum", "weights" }) |name| {
                @field(one, name).add(@field(x, name).value);
                @field(one, name).add(@field(x, name).rest);
            }
        }
    }
    fn finish(s: *Exact, _: Allocator, group: usize) !Value {
        const one = s.groups.items[group];
        if (one.count == 0) return .null;
        const n: f64 = @floatFromInt(one.count);
        return .{ .float = switch (s.how) {
            .product => one.product,
            .geomean => @exp(one.sum.get() / n),
            .sum_exact => one.sum.get(),
            .avg_exact => one.sum.get() / n,
            .wavg => one.sum.get() / one.weights.get(),
        } };
    }
};

/// How lopsided the values are and how long their tails. Pébay, 2008
const Shape = struct {
    how: enum { skewness, kurtosis, kurtosis_pop },
    groups: std.ArrayList(One) = .empty,

    const One = struct {
        count: f64 = 0,
        mean: f64 = 0,
        two: f64 = 0,
        three: f64 = 0,
        four: f64 = 0,

        fn add(a: *One, b: One) void {
            if (b.count == 0) return;
            if (a.count == 0) {
                a.* = b;
                return;
            }
            const n = a.count + b.count;
            const d = b.mean - a.mean;
            const e = d / n;
            const both = a.count * b.count;
            const four = a.four + b.four + d * e * e * e * both * (a.count * a.count - both + b.count * b.count) + 6 * e * e * (a.count * a.count * b.two + b.count * b.count * a.two) + 4 * e * (a.count * b.three - b.count * a.three);
            const three = a.three + b.three + d * e * e * both * (a.count - b.count) + 3 * e * (a.count * b.two - b.count * a.two);
            a.* = .{ .count = n, .mean = a.mean + e * b.count, .two = a.two + b.two + d * e * both, .three = three, .four = four };
        }
    };

    fn deinit(s: *Shape, gpa: Allocator) void {
        s.groups.deinit(gpa);
    }
    fn grow(s: *Shape, gpa: Allocator, groups: usize) !void {
        try fill(One, gpa, &s.groups, groups, .{});
    }
    fn update(s: *Shape, u: Update) Error!void {
        for (u.groups, 0..) |g, i| if (!u.args[0].isNull(u.row(i))) s.groups.items[g].add(.{ .count = 1, .mean = u.args[0].value(.float64, u.row(i)) });
    }
    fn merge(s: *Shape, m: Merge, other: *const Shape) Error!void {
        for (m.from, m.into) |a, b| s.groups.items[b].add(other.groups.items[a]);
    }
    fn finish(s: *Shape, _: Allocator, group: usize) !Value {
        const one = s.groups.items[group];
        const n = one.count;
        if (n < @as(f64, switch (s.how) {
            .skewness => 3,
            .kurtosis => 4,
            .kurtosis_pop => 2,
        })) return .null;
        if (one.two == 0) return .null;
        const tails = n * one.four / (one.two * one.two);
        return .{ .float = switch (s.how) {
            .skewness => @sqrt(n * (n - 1)) / (n - 2) * @sqrt(n) * one.three / std.math.pow(f64, one.two, 1.5),
            .kurtosis => (n - 1) / ((n - 2) * (n - 3)) * ((n + 1) * tails - 3 * (n - 1)),
            .kurtosis_pop => tails - 3,
        } };
    }
};

const Pairs = struct {
    what: enum { corr, sample, population, regr_avgx, regr_avgy, regr_intercept, regr_r2, regr_slope, regr_sxx, regr_sxy, regr_syy, regr_count },
    groups: std.ArrayList(One) = .empty,

    const One = struct { count: f64 = 0, x: f64 = 0, y: f64 = 0, xy: f64 = 0, xx: f64 = 0, yy: f64 = 0 };

    fn deinit(s: *Pairs, gpa: Allocator) void {
        s.groups.deinit(gpa);
    }
    fn grow(s: *Pairs, gpa: Allocator, groups: usize) !void {
        try fill(One, gpa, &s.groups, groups, .{});
    }
    fn update(s: *Pairs, u: Update) Error!void {
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (u.args[0].isNull(row) or u.args[1].isNull(row)) continue;
            const x = u.args[0].value(.float64, row);
            const y = u.args[1].value(.float64, row);
            const one = &s.groups.items[g];
            one.count += 1;
            const dx = x - one.x;
            const dy = y - one.y;
            one.x += dx / one.count;
            one.y += dy / one.count;
            one.xy += dx * (y - one.y);
            one.xx += dx * (x - one.x);
            one.yy += dy * (y - one.y);
        }
    }
    fn merge(s: *Pairs, m: Merge, other: *const Pairs) Error!void {
        for (m.from, m.into) |a, b| {
            const o = other.groups.items[a];
            const one = &s.groups.items[b];
            if (o.count == 0) continue;
            const count = one.count + o.count;
            const dx = o.x - one.x;
            const dy = o.y - one.y;
            const weight = one.count * o.count / count;
            one.xy += o.xy + dx * dy * weight;
            one.xx += o.xx + dx * dx * weight;
            one.yy += o.yy + dy * dy * weight;
            one.x += dx * o.count / count;
            one.y += dy * o.count / count;
            one.count = count;
        }
    }
    fn finish(s: *Pairs, _: Allocator, group: usize) !Value {
        const one = s.groups.items[group];
        if (s.what == .regr_count) return .{ .int = @intFromFloat(one.count) };
        if (one.count == 0 or (s.what == .sample and one.count == 1)) return .null;
        return .{
            .float = switch (s.what) {
                .corr => one.xy / (@sqrt(one.xx) * @sqrt(one.yy)),
                .sample => one.xy / (one.count - 1),
                .population => one.xy / one.count,
                // The first argument is y there, and x here
                .regr_avgx => one.y,
                .regr_avgy => one.x,
                .regr_sxx => one.yy,
                .regr_syy => one.xx,
                .regr_sxy => one.xy,
                .regr_slope => one.xy / one.yy,
                .regr_intercept => if (one.yy == 0) return .null else one.x - one.xy / one.yy * one.y,
                .regr_r2 => if (one.yy == 0) return .null else if (one.xx == 0) 1 else one.xy / one.xx * (one.xy / one.yy),
                .regr_count => unreachable,
            },
        };
    }
};

/// HyperLogLog with 4096 registers: 1.6% standard error. Before it is worth
/// that much memory, the hashes themselves are kept and the count is exact.
const Distinct = struct {
    groups: std.ArrayList(One) = .empty,

    const One = struct {
        /// A set of hashes; as many bytes as `registers` when it is full
        hashes: []u64 = &.{},
        count: u32 = 0,
        registers: ?*[4096]u8 = null,
    };

    fn deinit(s: *Distinct, gpa: Allocator) void {
        for (s.groups.items) |one| {
            gpa.free(one.hashes);
            if (one.registers) |r| gpa.destroy(r);
        }
        s.groups.deinit(gpa);
    }
    fn grow(s: *Distinct, gpa: Allocator, groups: usize) !void {
        try fill(One, gpa, &s.groups, groups, .{});
    }
    fn update(s: *Distinct, u: Update) Error!void {
        const a = u.args[0];
        const gpa = u.ctx.allocator();
        var out: std.ArrayList(u8) = .empty;
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (a.isNull(row)) continue;
            out.clearRetainingCapacity();
            try keys.encode(u.scratch, &out, a, row, .equal);
            const h = @max(1, keys.hash(out.items));
            try add(gpa, &s.groups.items[g], h);
        }
    }
    fn add(gpa: Allocator, one: *One, h: u64) Allocator.Error!void {
        if (one.registers) |r| return put(r, h);
        if (one.count * 4 >= one.hashes.len * 3) {
            if (one.hashes.len == 512) {
                try spread(gpa, one);
                return put(one.registers.?, h);
            }
            const bigger = try gpa.alloc(u64, @max(8, one.hashes.len * 2));
            @memset(bigger, 0);
            for (one.hashes) |x| if (x != 0) {
                _ = insert(bigger, x);
            };
            gpa.free(one.hashes);
            one.hashes = bigger;
        }
        one.count += @intFromBool(insert(one.hashes, h));
    }
    /// From hashes to registers
    fn spread(gpa: Allocator, one: *One) Allocator.Error!void {
        const r = try gpa.create([4096]u8);
        @memset(r, 0);
        for (one.hashes) |x| if (x != 0) put(r, x);
        one.registers = r;
        gpa.free(one.hashes);
        one.hashes = &.{};
    }
    fn merge(s: *Distinct, m: Merge, other: *const Distinct) Error!void {
        const gpa = m.ctx.allocator();
        for (m.from, m.into) |a, b| {
            const x = other.groups.items[a];
            const one = &s.groups.items[b];
            if (x.registers) |r| {
                if (one.registers == null) try spread(gpa, one);
                for (one.registers.?, r) |*mine, theirs| mine.* = @max(mine.*, theirs);
            } else for (x.hashes) |h| if (h != 0) try add(gpa, one, h);
        }
    }
    fn insert(set: []u64, h: u64) bool {
        var i: usize = @intCast(h & (set.len - 1));
        while (set[i] != 0) : (i = (i + 1) & (set.len - 1)) if (set[i] == h) return false;
        set[i] = h;
        return true;
    }
    fn put(r: *[4096]u8, h: u64) void {
        const rank: u8 = @min(53, @clz(h << 12) + 1);
        const register = &r[@intCast(h >> 52)];
        register.* = @max(register.*, rank);
    }
    fn finish(s: *Distinct, _: Allocator, group: usize) !Value {
        const one = s.groups.items[group];
        const r = one.registers orelse return .{ .int = one.count };
        const m = 4096.0;
        var sum: f64 = 0;
        var zeros: f64 = 0;
        for (r) |rank| {
            sum += std.math.ldexp(@as(f64, 1), -@as(i32, rank));
            if (rank == 0) zeros += 1;
        }
        const estimate = 0.7213 / (1.0 + 1.079 / m) * m * m / sum;
        const better = if (estimate <= 2.5 * m and zeros > 0) m * @log(m / zeros) else estimate;
        return .{ .int = @intFromFloat(@round(better)) };
    }
};

/// A merging t-digest: values close to each other become one with a weight,
/// fewer of them near both ends.
const Digest = struct {
    groups: std.ArrayList(One) = .empty,
    share: ?f64 = null,

    const Point = struct { value: f64, weight: f64 = 1 };
    const One = struct { points: std.ArrayList(Point) = .empty, is_sorted: bool = false };
    const most = 512;

    fn deinit(s: *Digest, gpa: Allocator) void {
        for (s.groups.items) |*one| one.points.deinit(gpa);
        s.groups.deinit(gpa);
    }
    fn grow(s: *Digest, gpa: Allocator, groups: usize) !void {
        try fill(One, gpa, &s.groups, groups, .{});
    }
    fn update(s: *Digest, u: Update) Error!void {
        const a = u.args[0];
        s.share = try shareOf(u, u.args[1], s.share);
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (a.isNull(row)) continue;
            const one = &s.groups.items[g];
            if (one.points.items.len == most) shorten(&one.points);
            try one.points.append(u.ctx.allocator(), .{ .value = a.value(.float64, row) });
            one.is_sorted = false;
        }
    }
    fn lessThan(_: void, a: Point, b: Point) bool {
        return kernels.order(f64, a.value, b.value) == .lt;
    }
    fn shorten(points: *std.ArrayList(Point)) void {
        const p = points.items;
        std.mem.sort(Point, p, {}, lessThan);
        var total: f64 = 0;
        for (p) |x| total += x.weight;
        var out: usize = 0;
        var before: f64 = 0;
        for (p[1..]) |x| {
            const weight = p[out].weight + x.weight;
            const q = (before + weight / 2) / total;
            if (weight <= 4 * total * q * (1 - q) / 200) {
                p[out].value += (x.value - p[out].value) * x.weight / weight;
                p[out].weight = weight;
            } else {
                before += p[out].weight;
                out += 1;
                p[out] = x;
            }
        }
        points.shrinkRetainingCapacity(out + 1);
    }
    /// `canMerge` leaves it out: it would depend on which thread had which rows.
    fn merge(_: *Digest, _: Merge, _: *const Digest) Error!void {
        unreachable;
    }
    fn finish(s: *Digest, _: Allocator, group: usize) !Value {
        const p = s.groups.items[group].points.items;
        if (p.len == 0) return .null;
        std.mem.sort(Point, p, {}, lessThan);
        var total: f64 = 0;
        for (p) |x| total += x.weight;
        // Each point stands in the middle of its weight
        const wanted = s.share.? * (total - 1) + 0.5;
        var before: f64 = 0;
        for (p, 0..) |x, i| {
            const middle = before + x.weight / 2;
            if (wanted <= middle or i + 1 == p.len) {
                if (i == 0 or wanted >= middle) return .{ .float = x.value };
                const previous = before - p[i - 1].weight / 2;
                return .{ .float = p[i - 1].value + (x.value - p[i - 1].value) * (wanted - previous) / (middle - previous) };
            }
            before += x.weight;
        }
        unreachable;
    }
};

/// The second argument of a quantile. It must be the same for all rows.
fn shareOf(u: Update, a: Array, known: ?f64) Error!f64 {
    var share = known;
    for (0..u.groups.len) |i| {
        const v = if (a.isNull(u.row(i))) std.math.nan(f64) else a.value(.float64, u.row(i));
        if (!(v >= 0 and v <= 1)) return u.ctx.fail(u.span, "the share of a quantile is a number from 0 to 1", .{});
        if (share) |s| if (s != v) return u.ctx.fail(u.span, "the share of a quantile must be the same for all rows", .{});
        share = v;
    }
    return share.?;
}

/// The rows of an aggregate that needs them all, or in an order. They are kept
/// until the last one came.
pub const Rows = struct {
    arena: std.heap.ArenaAllocator,
    argument_count: usize,
    order_by: []const plan.logical.Order,
    parts: std.ArrayList([]const Array) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    /// Where the entries of each group start, once sorted
    starts: []usize = &.{},
    share: ?f64 = null,

    pub const Entry = struct { group: u32, part: u32, row: u32 };

    pub fn deinit(s: *Rows, gpa: Allocator) void {
        s.arena.deinit();
        s.parts.deinit(gpa);
        s.entries.deinit(gpa);
        gpa.free(s.starts);
    }

    /// `u.args` has the values to order by after the arguments.
    pub fn add(s: *Rows, u: Update, what: What) Error!void {
        if (u.groups.len == 0) return;
        const skip_null = switch (what) {
            .list, .first, .last => false,
            else => true,
        };
        if (what == .quantile_cont or what == .quantile_disc) s.share = try shareOf(u, u.args[1], s.share);
        const gpa = u.ctx.allocator();
        const part: u32 = @intCast(s.parts.items.len);
        var picks: std.ArrayList(Pick) = .empty;
        for (u.groups, 0..) |g, i| {
            const row = u.row(i);
            if (skip_null and u.args[0].isNull(row)) continue;
            try s.entries.append(gpa, .{ .group = g, .part = part, .row = @intCast(picks.items.len) });
            try picks.append(u.scratch, .{ .row = @intCast(row) });
        }
        const kept = try s.arena.allocator().alloc(Array, u.args.len);
        for (kept, u.args) |*k, a| k.* = columnar.copy(s.arena.allocator(), a.type, &.{a}, picks.items) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ValueTooLong => return u.ctx.fail(u.span, "the values of a batch have more than 2 GB", .{}),
        };
        try s.parts.append(gpa, kept);
    }

    fn lessThan(s: *const Rows, a: Entry, b: Entry) bool {
        if (a.group != b.group) return a.group < b.group;
        const x = s.parts.items[a.part];
        const y = s.parts.items[b.part];
        for (s.order_by, s.argument_count..) |o, k| {
            const x_null = x[k].isNull(a.row);
            const y_null = y[k].isNull(b.row);
            if (x_null != y_null) return x_null == o.nulls_first;
            if (x_null) continue;
            switch (eval.order(x[k], a.row, y[k], b.row)) {
                .eq => {},
                .lt => return !o.descending,
                .gt => return o.descending,
            }
        }
        return if (a.part != b.part) a.part < b.part else a.row < b.row;
    }

    pub fn sort(s: *Rows, gpa: Allocator, groups: usize) Allocator.Error!void {
        std.mem.sortUnstable(Entry, s.entries.items, @as(*const Rows, s), lessThan);
        s.starts = try gpa.alloc(usize, groups + 1);
        var at: usize = 0;
        for (s.starts, 0..) |*start, g| {
            while (at < s.entries.items.len and s.entries.items[at].group < g) at += 1;
            start.* = at;
        }
    }

    pub fn of(s: *const Rows, group: usize) []const Entry {
        return s.entries.items[s.starts[group]..s.starts[group + 1]];
    }
    fn array(s: *const Rows, e: Entry, argument: usize) Array {
        return s.parts.items[e.part][argument];
    }

    fn medianOf(values: []f64) f64 {
        std.mem.sortUnstable(f64, values, {}, struct {
            fn f(_: void, a: f64, b: f64) bool {
                return kernels.order(f64, a, b) == .lt;
            }
        }.f);
        const low = values[(values.len - 1) / 2];
        const high = values[values.len / 2];
        return if (low == high) low else low + (high - low) / 2;
    }

    pub const What = enum { list, string_agg, median, quantile_cont, quantile_disc, first, last, any_value, mode, mad, entropy };

    pub fn finish(s: *const Rows, arena: Allocator, group: usize, what: What) Allocator.Error!Value {
        const entries = s.of(group);
        if (entries.len == 0) return if (what == .entropy) .{ .float = 0 } else .null;
        switch (what) {
            .first, .any_value => return s.array(entries[0], 0).get(arena, entries[0].row),
            .last => {
                const e = entries[entries.len - 1];
                return s.array(e, 0).get(arena, e.row);
            },
            .list => {
                const items = try arena.alloc(Value, entries.len);
                for (items, entries) |*item, e| item.* = try s.array(e, 0).get(arena, e.row);
                return .{ .items = items };
            },
            .string_agg => {
                var out: std.ArrayList(u8) = .empty;
                for (entries, 0..) |e, i| {
                    const separator = s.array(e, 1);
                    if (i > 0 and !separator.isNull(e.row)) try out.appendSlice(arena, separator.value(.string, e.row));
                    try out.appendSlice(arena, s.array(e, 0).value(.string, e.row));
                }
                return .{ .bytes = out.items };
            },
            // Equal ones side by side, and the first of them in front
            .mode, .entropy => {
                const sorted = try arena.dupe(Entry, entries);
                std.mem.sort(Entry, sorted, s, struct {
                    fn f(rows: *const Rows, a: Entry, b: Entry) bool {
                        return eval.order(rows.array(a, 0), a.row, rows.array(b, 0), b.row) == .lt;
                    }
                }.f);
                var most: usize = 0;
                var best = sorted[0];
                var sum: f64 = 0;
                var start: usize = 0;
                while (start < sorted.len) {
                    const first = sorted[start];
                    var end = start + 1;
                    while (end < sorted.len and eval.order(s.array(first, 0), first.row, s.array(sorted[end], 0), sorted[end].row) == .eq) end += 1;
                    const count = end - start;
                    const is_earlier = first.part < best.part or (first.part == best.part and first.row < best.row);
                    if (count > most or (count == most and is_earlier)) {
                        most = count;
                        best = first;
                    }
                    const share = @as(f64, @floatFromInt(count)) / @as(f64, @floatFromInt(sorted.len));
                    sum -= share * @log2(share);
                    start = end;
                }
                return if (what == .mode) s.array(best, 0).get(arena, best.row) else .{ .float = sum };
            },
            // The median of how far the values are from their median
            .mad => {
                const values = try arena.alloc(f64, entries.len);
                for (values, entries) |*v, e| v.* = s.array(e, 0).value(.float64, e.row);
                const middle = medianOf(values);
                for (values) |*v| v.* = @abs(v.* - middle);
                return .{ .float = medianOf(values) };
            },
            .median, .quantile_cont => {
                const values = try arena.alloc(f64, entries.len);
                for (values, entries) |*v, e| v.* = s.array(e, 0).value(.float64, e.row);
                std.mem.sortUnstable(f64, values, {}, struct {
                    fn f(_: void, a: f64, b: f64) bool {
                        return kernels.order(f64, a, b) == .lt;
                    }
                }.f);
                const at = (if (what == .median) 0.5 else s.share.?) * @as(f64, @floatFromInt(values.len - 1));
                const low = values[@intFromFloat(@floor(at))];
                const high = values[@intFromFloat(@ceil(at))];
                return .{ .float = if (low == high) low else low + (high - low) * (at - @floor(at)) };
            },
            .quantile_disc => {
                const sorted = try arena.dupe(Entry, entries);
                std.mem.sortUnstable(Entry, sorted, s, struct {
                    fn f(rows: *const Rows, a: Entry, b: Entry) bool {
                        return eval.order(rows.array(a, 0), a.row, rows.array(b, 0), b.row) == .lt;
                    }
                }.f);
                const n: f64 = @floatFromInt(sorted.len);
                const at = @max(1, n - @floor(n - s.share.? * n)) - 1;
                const e = sorted[@intFromFloat(at)];
                return s.array(e, 0).get(arena, e.row);
            },
        }
    }
};

test "distinct values are counted within a few percent" {
    const gpa = std.testing.allocator;
    var ctx: Context = .init(gpa);
    defer ctx.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    for ([_]usize{ 1, 380, 5_000, 200_000 }) |count| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        var b: columnar.Builder(.int64) = .init(arena);
        for (0..count * 2) |i| try b.append(@intCast(i % count * 7));
        const groups = try arena.alloc(u32, count * 2);
        @memset(groups, 0);
        var s: Distinct = .{};
        defer s.deinit(ctx.allocator());
        try s.grow(ctx.allocator(), 1);
        try s.update(.{ .ctx = &ctx, .scratch = arena, .groups = groups, .rows = null, .args = &.{try b.finish()}, .span = .{ .start = 0, .end = 0 } });
        const found: f64 = @floatFromInt((try s.finish(arena, 0)).int);
        const right: f64 = @floatFromInt(count);
        if (count < 384) try std.testing.expectEqual(right, found);
        try std.testing.expectApproxEqRel(right, found, 0.06);
    }
}
