//! Guesses how many rows a node gives, from what the tables know of themselves.
//! Only the speed of a plan depends on it, never its rows.

const std = @import("std");
const plan = @import("plan");
const types = @import("types");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Expr = plan.logical.Expr;
const Id = plan.logical.Id;
const Node = plan.logical.Node;

/// What a table knows without reading its rows
pub const Statistics = struct {
    rows: u64,
    /// For each column of the table
    columns: []const Range,

    /// The smallest and the largest value, and how many different ones there may be
    pub const Range = struct { low: ?types.Value = null, high: ?types.Value = null, distinct: ?u64 = null };
};

/// What is known of a column where it comes from
pub const Fact = struct {
    /// Of its table
    rows: f64,
    low: ?f64 = null,
    high: ?f64 = null,
    /// How many different values, at most
    distinct: ?f64 = null,
};

pub const Estimator = struct {
    arena: Allocator,
    facts: std.AutoHashMapUnmanaged(Id, Fact) = .empty,
    /// By the index of a WITH
    commons: std.AutoHashMapUnmanaged(usize, Common) = .empty,

    const Common = struct { rows: ?f64, columns: []const plan.logical.Column };

    /// Null if a table does not say how many it has
    pub fn rows(e: *Estimator, n: *const Node) Allocator.Error!?f64 {
        switch (n.*) {
            .one => return 1,
            .scan => |s| {
                const source: *const operators.Source = @ptrCast(@alignCast(s.source orelse return null));
                const known = source.statistics orelse return null;
                const count: f64 = @floatFromInt(known.rows);
                for (s.columns, s.positions) |column, at| try e.facts.put(e.arena, column.id, factOf(column.type, count, known.columns[at]));
                return count;
            },
            .values => |v| return @floatFromInt(v.rows.len),
            .filter => |f| {
                const from = try e.rows(f.input) orelse return null;
                return from * e.share(f.predicate);
            },
            .project => |p| {
                const from = try e.rows(p.input) orelse return null;
                for (p.items) |i| if (e.factOfExpr(i.expr)) |fact| try e.facts.put(e.arena, i.column.id, fact);
                return from;
            },
            // A guess: nothing is known about lists
            .unnest => |u| return 4 * (try e.rows(u.input) orelse return null),
            .aggregate => |a| {
                const from = try e.rows(a.input) orelse return null;
                var groups: f64 = 1;
                for (a.keys) |k| {
                    const fact = e.factOfExpr(k.expr);
                    if (fact) |f| try e.facts.put(e.arena, k.column.id, f);
                    groups *= if (fact) |f| f.distinct orelse @sqrt(from) else @sqrt(from);
                }
                return if (a.keys.len == 0) 1 else @max(1, @min(groups, from));
            },
            .join => |j| {
                const left = try e.rows(j.left);
                const right = try e.rows(j.right);
                const l = left orelse return null;
                const r = right orelse return null;
                return switch (j.kind) {
                    .semi, .anti => l / 2,
                    .single => l,
                    .cross => l * r,
                    .inner, .left, .right, .full => blk: {
                        const pairs = l * r * if (j.condition) |c| e.share(c) else 1;
                        const with_left = if (j.kind == .left or j.kind == .full) @max(pairs, l) else pairs;
                        break :blk if (j.kind == .right or j.kind == .full) @max(with_left, r) else with_left;
                    },
                };
            },
            inline .sort, .window => |x| return e.rows(x.input),
            .distinct => |d| return e.rows(d.input),
            .limit => |l| {
                const from = try e.rows(l.input);
                const most: f64 = @floatFromInt(l.limit orelse return from);
                return @min(most, from orelse most);
            },
            .set => |s| {
                var total: f64 = 0;
                for (s.inputs) |i| total += try e.rows(i.node) orelse return null;
                return total;
            },
            .with => |w| {
                try e.define(w.index, w.plan, w.columns);
                return e.rows(w.input);
            },
            .cte => |c| {
                const common = e.commons.get(c.index) orelse return null;
                for (c.columns, common.columns) |to, from| if (e.facts.get(from.id)) |fact| try e.facts.put(e.arena, to.id, fact);
                return common.rows;
            },
            .recursive => return null,
        }
    }

    pub fn define(e: *Estimator, index: usize, n: *const Node, columns: []const plan.logical.Column) Allocator.Error!void {
        if (e.commons.contains(index)) return;
        try e.commons.put(e.arena, index, .{ .rows = try e.rows(n), .columns = columns });
    }

    fn factOf(t: types.DataType, count: f64, range: Statistics.Range) Fact {
        var out: Fact = .{ .rows = count };
        if (range.distinct) |d| out.distinct = @max(1, @min(count, @as(f64, @floatFromInt(d))));
        const low = number(range.low orelse return out, t) orelse return out;
        const high = number(range.high orelse return out, t) orelse return out;
        if (!(low <= high)) return out;
        out.low = low;
        out.high = high;
        const step: f64 = switch (t) {
            .decimal => |d| std.math.pow(f64, 10, -@as(f64, @floatFromInt(d.scale))),
            .float32, .float64 => return out,
            else => 1,
        };
        out.distinct = @max(1, @min(count, (high - low) / step + 1));
        return out;
    }

    /// Of a column, perhaps converted
    pub fn factOfExpr(e: *const Estimator, given: Expr) ?Fact {
        var x = given;
        while (x.kind == .cast) x = x.kind.cast.operand.*;
        return if (x.kind == .column) e.facts.get(x.kind.column.id) else null;
    }

    /// Which part of the rows meets a condition
    pub fn share(e: *const Estimator, x: Expr) f64 {
        switch (x.kind) {
            .constant => |v| return if (v == .boolean and v.boolean) 1 else 0,
            .@"and" => |items| {
                var out: f64 = 1;
                for (items) |i| out *= e.share(i);
                return out;
            },
            .@"or" => |items| {
                var out: f64 = 0;
                for (items) |i| out += e.share(i);
                return @min(out, 1);
            },
            .not => |i| return 1 - e.share(i.*),
            .is_null => return 0.05,
            .in => |i| {
                const count: f64 = @floatFromInt(i.items.len);
                return @min(0.9, count * e.shareOfOne(i.operand.*));
            },
            .distinct => |d| return if (d.negated) e.equal(d.left.*, d.right.*) else 0.9,
            .call => |c| {
                if (c.arguments.len != 2) return unknown_share;
                const a = c.arguments[0];
                const b = c.arguments[1];
                const Op = enum { @"=", @"<>", @"<", @"<=", @">", @">=" };
                return switch (std.meta.stringToEnum(Op, c.function.name) orelse return unknown_share) {
                    .@"=" => e.equal(a, b),
                    .@"<>" => 0.9,
                    .@"<", .@"<=" => e.below(a, b),
                    .@">", .@">=" => e.below(b, a),
                };
            },
            else => return unknown_share,
        }
    }

    const unknown_share = 0.25;

    fn equal(e: *const Estimator, a: Expr, b: Expr) f64 {
        if (constant(a) != null) return e.shareOfOne(b);
        if (constant(b) != null) return e.shareOfOne(a);
        const left = e.factOfExpr(a);
        const right = e.factOfExpr(b);
        var most: f64 = 1;
        for ([_]?Fact{ left, right }) |fact| if (fact) |f| {
            most = @max(most, f.distinct orelse f.rows);
        };
        return if (most > 1) 1 / most else unknown_share;
    }

    /// Of rows with one value
    fn shareOfOne(e: *const Estimator, x: Expr) f64 {
        const fact = e.factOfExpr(x) orelse return 0.05;
        return 1 / (fact.distinct orelse return 0.05);
    }

    /// `a < b`, one of which is a constant
    fn below(e: *const Estimator, a: Expr, b: Expr) f64 {
        const limit = constant(b) orelse constant(a) orelse return unknown_share;
        const fact = e.factOfExpr(if (constant(b) != null) a else b) orelse return unknown_share;
        const low = fact.low orelse return unknown_share;
        const high = fact.high orelse return unknown_share;
        if (high <= low) return 0.5;
        const part = std.math.clamp((limit - low) / (high - low), 0, 1);
        // Never nothing: the bounds may be of one of many files
        return @max(0.001, if (constant(b) != null) part else 1 - part);
    }

    fn constant(x: Expr) ?f64 {
        return if (x.kind == .constant) number(x.kind.constant, x.type) else null;
    }
};

/// Where a value is on a line
fn number(v: types.Value, t: types.DataType) ?f64 {
    return switch (v) {
        .int => |i| @as(f64, @floatFromInt(i)) / switch (t) {
            .decimal => |d| std.math.pow(f64, 10, @floatFromInt(d.scale)),
            else => 1,
        },
        .float => |f| if (std.math.isFinite(f)) f else null,
        .boolean => |b| @floatFromInt(@intFromBool(b)),
        .date => |d| @floatFromInt(d),
        .micros => |m| @floatFromInt(m),
        else => null,
    };
}
