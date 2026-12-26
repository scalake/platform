//! Turns every subquery into a join, so that none runs once per row.
//!
//! For a subquery with columns of the query around it, the different values of
//! these columns are computed once. The subquery is rewritten to give its rows
//! for each of them, and these rows are joined back on the values. See Neumann
//! and Kemper, Unnesting Arbitrary Queries, 2015.

const std = @import("std");
const types = @import("types");
const plan = @import("plan");
const arrange = @import("arrange.zig");
const eval = @import("eval.zig");
const Context = @import("operators.zig").Context;
const Error = @import("operators.zig").Error;
const Allocator = std.mem.Allocator;
const logical = plan.logical;
const Column = logical.Column;
const Expr = logical.Expr;
const Id = logical.Id;
const Node = logical.Node;
const Subquery = Expr.Subquery;

pub fn unnest(ctx: *Context, arena: Allocator, p: plan.Plan) Error!*const Node {
    var u: Unnest = .{ .ctx = ctx, .arena = arena, .next_id = p.next_id, .next_cte = p.next_cte };
    return u.flat(p.root);
}

const nowhere: @FieldType(Expr, "span") = .{ .start = 0, .end = 0 };

fn columnExpr(c: Column) Expr {
    return .{ .type = c.type, .nullable = c.nullable, .span = nowhere, .kind = .{ .column = c } };
}

fn boolean(value: ?bool) Expr {
    return .{ .type = .boolean, .nullable = value == null, .span = nowhere, .kind = .{ .constant = if (value) |v| .{ .boolean = v } else .null } };
}

/// The outer values, which are the rows of a `with`
const Outer = struct { index: usize, ids: []const Id, columns: []const Column };
/// A node that gives its rows for each of the outer values, and these as columns
const Pushed = struct { node: *const Node, by: []const Column };

/// Rewrites expressions.
const Walker = struct {
    u: *Unnest,
    /// Columns to replace
    ids: []const Id = &.{},
    with: []const Column = &.{},
    found: bool = false,
    /// Where the rows of subqueries can be joined to. Without any, they stay.
    sides: []*const Node = &.{},
    done: std.ArrayList(struct { from: Expr, to: Expr }) = .empty,

    fn list(w: *Walker, items: []const Expr) Error![]const Expr {
        const out = try w.u.arena.alloc(Expr, items.len);
        for (out, items) |*o, i| o.* = try w.expr(i);
        return out;
    }
    fn one(w: *Walker, e: *const Expr) Error!*const Expr {
        return w.u.new(try w.expr(e.*));
    }
    fn maybe(w: *Walker, e: ?Expr) Error!?Expr {
        return if (e) |x| try w.expr(x) else null;
    }
    fn orders(w: *Walker, items: []const logical.Order) Error![]const logical.Order {
        const out = try w.u.arena.dupe(logical.Order, items);
        for (out) |*o| o.expr = try w.expr(o.expr);
        return out;
    }
    fn named(w: *Walker, items: []const logical.Named) Error![]const logical.Named {
        const out = try w.u.arena.dupe(logical.Named, items);
        for (out) |*o| o.expr = try w.expr(o.expr);
        return out;
    }

    fn expr(w: *Walker, e: Expr) Error!Expr {
        var out = e;
        switch (out.kind) {
            .constant => {},
            .column => |*c| if (std.mem.indexOfScalar(Id, w.ids, c.id)) |i| {
                w.found = true;
                if (w.with.len > 0) c.* = w.with[i];
            },
            .cast => |*c| c.operand = try w.one(c.operand),
            .call => |*c| c.arguments = try w.list(c.arguments),
            .@"and", .@"or", .@"struct", .list => |*items| items.* = try w.list(items.*),
            .not, .is_null => |*x| x.* = try w.one(x.*),
            .distinct => |*d| {
                d.left = try w.one(d.left);
                d.right = try w.one(d.right);
            },
            .in => |*i| {
                i.operand = try w.one(i.operand);
                i.items = try w.list(i.items);
            },
            .case => |*c| {
                const branches = try w.u.arena.alloc(Expr.Branch, c.branches.len);
                for (branches, c.branches) |*b, from| b.* = .{ .when = try w.expr(from.when), .then = try w.expr(from.then) };
                c.* = .{ .branches = branches, .otherwise = try w.one(c.otherwise) };
            },
            .map => |*m| {
                const pairs = try w.u.arena.alloc(Expr.Pair, m.len);
                for (pairs, m.*) |*p, from| p.* = .{ .key = try w.expr(from.key), .value = try w.expr(from.value) };
                m.* = pairs;
            },
            .field => |*f| f.operand = try w.one(f.operand),
            .subquery => |*s| {
                switch (s.kind) {
                    .scalar, .exists => {},
                    inline .any, .all => |*x| x.operands = try w.list(x.operands),
                }
                if (w.sides.len == 0) {
                    s.plan = try w.deep(s.plan);
                    return out;
                }
                // GROUP BY and GROUPING must see the same column for the same query
                for (w.done.items) |d| if (plan.sameExpr(d.from, out)) return d.to;
                const to = try w.u.lift(w.sides, out);
                try w.done.append(w.u.arena, .{ .from = out, .to = to });
                return to;
            },
        }
        return out;
    }

    /// The expressions of this node, but not of those below it
    fn own(w: *Walker, n: *const Node) Error!Node {
        const arena = w.u.arena;
        var out = n.*;
        switch (out) {
            .one, .scan, .cte, .limit, .set, .with, .recursive => {},
            .values => |*v| {
                const rows = try arena.alloc([]const Expr, v.rows.len);
                for (rows, v.rows) |*row, from| row.* = try w.list(from);
                v.rows = rows;
            },
            .filter => |*f| f.predicate = try w.expr(f.predicate),
            .project => |*p| p.items = try w.named(p.items),
            .aggregate => |*a| {
                a.keys = try w.named(a.keys);
                const calls = try arena.dupe(logical.Aggregate, a.calls);
                for (calls) |*c| {
                    c.arguments = try w.list(c.arguments);
                    c.order_by = try w.orders(c.order_by);
                    c.filter = try w.maybe(c.filter);
                }
                a.calls = calls;
            },
            .window => |*x| {
                const calls = try arena.dupe(logical.WindowCall, x.calls);
                for (calls) |*c| {
                    c.arguments = try w.list(c.arguments);
                    c.filter = try w.maybe(c.filter);
                    c.partition_by = try w.list(c.partition_by);
                    c.order_by = try w.orders(c.order_by);
                    for ([_]*logical.WindowCall.Bound{ &c.frame.start, &c.frame.end }) |b| switch (b.*) {
                        .preceding, .following => |*e| e.* = try w.expr(e.*),
                        else => {},
                    };
                    if (c.frame.range) |*range| {
                        range.key = try w.expr(range.key);
                        range.start = try w.maybe(range.start);
                        range.end = try w.maybe(range.end);
                    }
                }
                x.calls = calls;
            },
            .join => |*j| j.condition = try w.maybe(j.condition),
            .sort => |*s| s.by = try w.orders(s.by),
            .distinct => |*d| d.on = try w.list(d.on),
        }
        return out;
    }

    /// All expressions, also those of subqueries
    fn deep(w: *Walker, n: *const Node) Error!*const Node {
        var out = try w.own(n);
        try w.u.below(&out, w, deep);
        return w.u.new(out);
    }
};

const Unnest = struct {
    ctx: *Context,
    arena: Allocator,
    next_id: Id,
    next_cte: usize,

    fn new(u: *Unnest, value: anytype) Allocator.Error!*const @TypeOf(value) {
        const pointer = try u.arena.create(@TypeOf(value));
        pointer.* = value;
        return pointer;
    }
    fn node(u: *Unnest, value: Node) Allocator.Error!*const Node {
        return u.new(value);
    }
    fn column(u: *Unnest, name: []const u8, t: types.DataType, nullable: bool) Column {
        defer u.next_id += 1;
        return .{ .id = u.next_id, .name = name, .type = t, .nullable = nullable };
    }
    /// The same columns with ids of their own
    fn fresh(u: *Unnest, from: []const Column) Allocator.Error![]const Column {
        const out = try u.arena.alloc(Column, from.len);
        for (out, from) |*o, c| o.* = u.column(c.name, c.type, c.nullable);
        return out;
    }
    fn cte(u: *Unnest) usize {
        defer u.next_cte += 1;
        return u.next_cte;
    }
    fn conjunction(u: *Unnest, items: []const Expr) Allocator.Error!?Expr {
        if (items.len == 0) return null;
        if (items.len == 1) return items[0];
        return .{ .type = .boolean, .span = items[0].span, .kind = .{ .@"and" = try u.arena.dupe(Expr, items) } };
    }
    fn filter(u: *Unnest, input: *const Node, items: []const Expr) Allocator.Error!*const Node {
        return u.node(.{ .filter = .{ .input = input, .predicate = try u.conjunction(items) orelse return input } });
    }
    fn not(u: *Unnest, e: Expr) Allocator.Error!Expr {
        return .{ .type = .boolean, .nullable = e.nullable, .span = e.span, .kind = .{ .not = try u.new(e) } };
    }
    fn isNull(u: *Unnest, e: Expr) Allocator.Error!Expr {
        return .{ .type = .boolean, .nullable = false, .span = e.span, .kind = .{ .is_null = try u.new(e) } };
    }
    fn call(u: *Unnest, function: *const plan.functions.Function, a: Expr, b: Expr) Allocator.Error!Expr {
        return .{ .type = .boolean, .span = a.span, .kind = .{ .call = .{ .function = function, .arguments = try u.arena.dupe(Expr, &.{ a, b }) } } };
    }
    /// Nulls are equal here
    fn same(u: *Unnest, a: Column, b: Column) Allocator.Error!Expr {
        return .{ .type = .boolean, .nullable = false, .span = nowhere, .kind = .{ .distinct = .{ .left = try u.new(columnExpr(a)), .right = try u.new(columnExpr(b)), .negated = true } } };
    }
    fn sameAll(u: *Unnest, out: *std.ArrayList(Expr), a: []const Column, b: []const Column) Allocator.Error!void {
        for (a, b) |x, y| try out.append(u.arena, try u.same(x, y));
    }
    fn join(u: *Unnest, kind: Node.JoinKind, left: *const Node, right: *const Node, condition: ?Expr) Allocator.Error!*const Node {
        return u.node(.{ .join = .{ .left = left, .right = right, .kind = kind, .condition = condition } });
    }

    fn below(u: *Unnest, n: *Node, context: anytype, f: fn (@TypeOf(context), *const Node) Error!*const Node) Error!void {
        switch (n.*) {
            .one, .scan, .values, .cte => {},
            inline .filter, .project, .aggregate, .window, .sort, .limit, .distinct => |*x| x.input = try f(context, x.input),
            .join => |*j| {
                j.left = try f(context, j.left);
                j.right = try f(context, j.right);
            },
            .set => |*s| {
                const inputs = try u.arena.dupe(Node.Input, s.inputs);
                for (inputs) |*i| i.node = try f(context, i.node);
                s.inputs = inputs;
            },
            .with => |*x| {
                x.plan = try f(context, x.plan);
                x.input = try f(context, x.input);
            },
            .recursive => |*r| {
                r.first.node = try f(context, r.first.node);
                r.step.node = try f(context, r.step.node);
            },
        }
    }

    // Finding subqueries

    fn has(e: Expr) bool {
        const any = struct {
            fn of(items: []const Expr) bool {
                return for (items) |i| {
                    if (has(i)) break true;
                } else false;
            }
        }.of;
        return switch (e.kind) {
            .subquery => true,
            .constant, .column => false,
            .cast => |c| has(c.operand.*),
            .call => |c| any(c.arguments),
            .@"and", .@"or", .@"struct", .list => |items| any(items),
            .not, .is_null => |x| has(x.*),
            .distinct => |d| has(d.left.*) or has(d.right.*),
            .in => |i| has(i.operand.*) or any(i.items),
            .case => |c| for (c.branches) |b| {
                if (has(b.when) or has(b.then)) break true;
            } else has(c.otherwise.*),
            .map => |pairs| for (pairs) |p| {
                if (has(p.key) or has(p.value)) break true;
            } else false,
            .field => |f| has(f.operand.*),
        };
    }

    /// The same rows, without a subquery anywhere
    fn flat(u: *Unnest, n: *const Node) Error!*const Node {
        switch (n.*) {
            .values => |v| for (v.rows) |row| {
                for (row) |e| if (has(e)) return u.flat(try u.asUnion(n));
            },
            .join => |j| if (j.condition) |c| if (has(c) and (j.kind == .inner or j.kind == .cross)) {
                return u.flat(try u.filter(try u.join(.cross, j.left, j.right, null), &.{c}));
            },
            else => {},
        }
        var out = n.*;
        try u.below(&out, u, flat);
        switch (out) {
            .filter => |f| return u.filtered(f.input, f.predicate),
            .join => |*j| {
                var sides = [_]*const Node{ j.left, j.right };
                var w: Walker = .{ .u = u, .sides = &sides };
                j.condition = try w.maybe(j.condition);
                j.left = sides[0];
                j.right = sides[1];
            },
            inline .project, .aggregate, .window, .sort, .distinct => |x| {
                var sides = [_]*const Node{x.input};
                var w: Walker = .{ .u = u, .sides = &sides };
                out = try w.own(&out);
                switch (out) {
                    inline .project, .aggregate, .window, .sort, .distinct => |*y| y.input = sides[0],
                    else => unreachable,
                }
            },
            else => {},
        }
        return u.new(out);
    }

    /// One query without a table for each row
    fn asUnion(u: *Unnest, n: *const Node) Error!*const Node {
        const v = n.values;
        const one = try u.node(.one);
        const inputs = try u.arena.alloc(Node.Input, v.rows.len);
        for (inputs, v.rows) |*input, row| {
            const columns = try u.fresh(v.columns);
            const items = try u.arena.alloc(logical.Named, row.len);
            for (items, columns, row) |*item, c, e| item.* = .{ .column = c, .expr = e };
            input.* = .{ .node = try u.node(.{ .project = .{ .input = one, .items = items } }), .columns = columns };
        }
        return u.node(.{ .set = .{ .op = .@"union", .all = true, .columns = v.columns, .inputs = inputs } });
    }

    // Conditions

    fn split(u: *Unnest, e: Expr, out: *std.ArrayList(Expr)) Allocator.Error!void {
        if (e.kind != .@"and") return out.append(u.arena, e);
        for (e.kind.@"and") |x| try u.split(x, out);
    }

    /// One condition after the other. Those that need less come first.
    fn filtered(u: *Unnest, input: *const Node, predicate: Expr) Error!*const Node {
        if (!has(predicate)) return u.filter(input, &.{predicate});
        var all: std.ArrayList(Expr) = .empty;
        try u.split(predicate, &all);
        var easy: std.ArrayList(Expr) = .empty;
        for (all.items) |e| if (!has(e)) try easy.append(u.arena, e);
        var out = try u.filter(input, easy.items);
        const ids = try u.idsOf(input);
        for ([_]bool{ false, true }) |correlated| for (all.items) |e| {
            if (!has(e) or try u.reads(e, ids) != correlated) continue;
            if (try u.asSemi(out, e)) |semi| {
                out = semi;
                continue;
            }
            var sides = [_]*const Node{out};
            var w: Walker = .{ .u = u, .sides = &sides };
            const condition = try w.expr(e);
            out = try u.filter(sides[0], &.{condition});
        };
        return out;
    }

    /// Whether a subquery in it has one of these columns
    fn reads(u: *Unnest, e: Expr, ids: []const Id) Error!bool {
        // The columns outside of subqueries do not count
        var outside: std.ArrayList(Id) = .empty;
        try collect(u, e, ids, &outside);
        return outside.items.len > 0;
    }
    fn collect(u: *Unnest, e: Expr, ids: []const Id, out: *std.ArrayList(Id)) Error!void {
        const Finder = struct {
            u: *Unnest,
            ids: []const Id,
            out: *std.ArrayList(Id),

            fn look(f: *@This(), x: Expr) Error!void {
                switch (x.kind) {
                    .subquery => |s| {
                        for (f.ids) |id| if (try f.u.touches(s.plan, &.{id})) try f.out.append(f.u.arena, id);
                        switch (s.kind) {
                            .scalar, .exists => {},
                            inline .any, .all => |y| for (y.operands) |o| try f.look(o),
                        }
                    },
                    .constant, .column => {},
                    .cast => |c| try f.look(c.operand.*),
                    .call => |c| for (c.arguments) |a| try f.look(a),
                    .@"and", .@"or", .@"struct", .list => |items| for (items) |i| try f.look(i),
                    .not, .is_null => |y| try f.look(y.*),
                    .distinct => |d| {
                        try f.look(d.left.*);
                        try f.look(d.right.*);
                    },
                    .in => |i| {
                        try f.look(i.operand.*);
                        for (i.items) |y| try f.look(y);
                    },
                    .case => |c| {
                        for (c.branches) |b| {
                            try f.look(b.when);
                            try f.look(b.then);
                        }
                        try f.look(c.otherwise.*);
                    },
                    .map => |pairs| for (pairs) |p| {
                        try f.look(p.key);
                        try f.look(p.value);
                    },
                    .field => |y| try f.look(y.operand.*),
                }
            }
        };
        var f: Finder = .{ .u = u, .ids = ids, .out = out };
        try f.look(e);
    }

    /// EXISTS, NOT EXISTS and IN as conditions only choose rows.
    fn asSemi(u: *Unnest, input: *const Node, e: Expr) Error!?*const Node {
        const negated = e.kind == .not;
        const inner = if (negated) e.kind.not.* else e;
        if (inner.kind != .subquery) return null;
        const s = inner.kind.subquery;
        switch (s.kind) {
            .exists => return try u.attach(input, if (negated) .anti else .semi, s.plan, &.{}, &.{}, null),
            .any => |x| {
                if (negated or !std.mem.eql(u8, x.op.name, "=")) return null;
                for (x.operands) |o| if (has(o)) return null;
                var ids: std.ArrayList(Id) = .empty;
                var safe = true;
                for (x.operands) |o| {
                    try logical.columnsOf(u.arena, o, &ids);
                    safe = safe and !eval.mayFail(o);
                }
                if (ids.items.len == 0 or !safe or try u.touchesAny(s.plan, input)) return try u.attach(input, .semi, s.plan, s.columns, x.operands, x.op);
                return try u.sink(input, ids.items, s, x.operands, x.op);
            },
            else => return null,
        }
    }

    /// Joins as close to the table as it can, so that later joins have fewer rows.
    fn sink(u: *Unnest, input: *const Node, ids: []const Id, s: Subquery, operands: []const Expr, op: *const plan.functions.Function) Error!*const Node {
        var out = input.*;
        switch (out) {
            .filter => |*f| {
                f.input = try u.sink(f.input, ids, s, operands, op);
                return u.new(out);
            },
            .join => |*j| if (j.kind == .inner or j.kind == .cross) {
                for ([_]**const Node{ &j.left, &j.right }) |side| {
                    const have = try u.idsOf(side.*);
                    const all = for (ids) |id| {
                        if (std.mem.indexOfScalar(Id, have, id) == null) break false;
                    } else true;
                    if (!all) continue;
                    side.* = try u.sink(side.*, ids, s, operands, op);
                    return u.new(out);
                }
            },
            else => {},
        }
        return u.attach(input, .semi, s.plan, s.columns, operands, op);
    }

    // Subqueries as values

    /// Joins the subquery to the side that has its columns. Gives what stands in
    /// its place.
    fn lift(u: *Unnest, sides: []*const Node, e: Expr) Error!Expr {
        const s = e.kind.subquery;
        const side = try u.sideOf(sides, s) orelse
            return u.ctx.fail(e.span, "a subquery with columns of both sides is not supported yet in the ON of an outer join", .{});
        switch (s.kind) {
            .scalar => {
                const value = u.column(s.columns[0].name, s.columns[0].type, true);
                side.* = try u.attach(side.*, .single, try u.projected(s.plan, &.{value}, &.{columnExpr(s.columns[0])}), &.{}, &.{}, null);
                return columnExpr(value);
            },
            .exists => {
                const there = u.column("there", .boolean, false);
                side.* = try u.attach(side.*, .left, try u.distinct(try u.projected(s.plan, &.{there}, &.{boolean(true)}), &.{there}), &.{}, &.{}, null);
                return u.not(try u.isNull(columnExpr(there)));
            },
            .any => |x| {
                if (x.operands.len == 1 and std.mem.eql(u8, x.op.name, "=")) return u.liftIn(side, s, x.operands[0], x.op);
                return u.liftAny(side, s, try u.compared(e, x.operands, s.columns, x.op));
            },
            // For all, unless there is one for which it is not
            .all => |x| return u.not(try u.liftAny(side, s, try u.not(try u.compared(e, x.operands, s.columns, x.op)))),
        }
    }

    fn sideOf(u: *Unnest, sides: []*const Node, s: Subquery) Error!?**const Node {
        if (sides.len == 1) return &sides[0];
        const left = try u.idsOf(sides[0]);
        const right = try u.idsOf(sides[1]);
        var on = [_]bool{ try u.touches(s.plan, left), try u.touches(s.plan, right) };
        switch (s.kind) {
            .scalar, .exists => {},
            inline .any, .all => |x| for (x.operands) |o| {
                var ids: std.ArrayList(Id) = .empty;
                try logical.columnsOf(u.arena, o, &ids);
                for (ids.items) |id| {
                    on[0] = on[0] or std.mem.indexOfScalar(Id, left, id) != null;
                    on[1] = on[1] or std.mem.indexOfScalar(Id, right, id) != null;
                }
            },
        }
        if (on[0] and on[1]) return null;
        return &sides[@intFromBool(on[1])];
    }

    fn compared(u: *Unnest, e: Expr, operands: []const Expr, columns: []const Column, op: *const plan.functions.Function) Error!Expr {
        if (operands.len == 1) return u.call(op, operands[0], columnExpr(columns[0]));
        const differ = std.mem.eql(u8, op.name, "<>");
        if (!differ and !std.mem.eql(u8, op.name, "=")) return u.ctx.fail(e.span, "rows can only be compared with = and <> here", .{});
        const each = try u.arena.alloc(Expr, operands.len);
        for (each, operands, columns) |*x, o, c| x.* = try u.call(op, o, columnExpr(c));
        return .{ .type = .boolean, .span = e.span, .kind = if (differ) .{ .@"or" = each } else .{ .@"and" = each } };
    }

    /// True if one is equal, false if all differ, and null if that is not known
    fn liftIn(u: *Unnest, side: **const Node, s: Subquery, operand: Expr, op: *const plan.functions.Function) Error!Expr {
        const c = s.columns[0];
        const value = u.column(c.name, c.type, c.nullable);
        const there = u.column("there", .boolean, false);
        const known = !operand.nullable and !c.nullable;
        const nulls = u.column("nulls", .boolean, true);
        if (!known) {
            // Whether there is a null among them. Null itself if there is nothing.
            const is_null = u.column("is_null", .boolean, false);
            const flags = try u.projected(s.plan, &.{is_null}, &.{try u.isNull(columnExpr(c))});
            side.* = try u.attach(side.*, .left, try u.total(flags, &.{.{ .column = nulls, .function = plan.functions.get("bool_or"), .arguments = try u.arena.dupe(Expr, &.{columnExpr(is_null)}) }}), &.{}, &.{}, null);
        }
        const values = try u.distinct(try u.projected(s.plan, &.{ value, there }, &.{ columnExpr(c), boolean(true) }), &.{ value, there });
        side.* = try u.attach(side.*, .left, values, &.{value}, &.{operand}, op);
        const found = try u.not(try u.isNull(columnExpr(there)));
        if (known) return found;
        const unknown: Expr = .{ .type = .boolean, .nullable = false, .span = operand.span, .kind = .{ .@"or" = try u.arena.dupe(Expr, &.{ columnExpr(nulls), try u.isNull(operand) }) } };
        return u.choice(&.{
            .{ .when = found, .then = boolean(true) },
            .{ .when = try u.isNull(columnExpr(nulls)), .then = boolean(false) },
            .{ .when = unknown, .then = boolean(null) },
        }, boolean(false));
    }

    /// Whether it is true for one row
    fn liftAny(u: *Unnest, side: **const Node, s: Subquery, condition: Expr) Error!Expr {
        const truth = u.column("truth", .boolean, true);
        const yes = u.column("yes", .boolean, true);
        const unknown = u.column("unknown", .boolean, true);
        const rows = try u.projected(s.plan, &.{truth}, &.{condition});
        const or_ = plan.functions.get("bool_or");
        const totals = try u.total(rows, &.{
            .{ .column = yes, .function = or_, .arguments = try u.arena.dupe(Expr, &.{columnExpr(truth)}) },
            .{ .column = unknown, .function = or_, .arguments = try u.arena.dupe(Expr, &.{try u.isNull(columnExpr(truth))}) },
        });
        side.* = try u.attach(side.*, .left, totals, &.{}, &.{}, null);
        return u.choice(&.{
            .{ .when = columnExpr(yes), .then = boolean(true) },
            .{ .when = columnExpr(unknown), .then = boolean(null) },
        }, boolean(false));
    }

    fn choice(u: *Unnest, branches: []const Expr.Branch, otherwise: Expr) Allocator.Error!Expr {
        return .{ .type = .boolean, .span = nowhere, .kind = .{ .case = .{ .branches = try u.arena.dupe(Expr.Branch, branches), .otherwise = try u.new(otherwise) } } };
    }
    fn projected(u: *Unnest, input: *const Node, columns: []const Column, values: []const Expr) Allocator.Error!*const Node {
        const items = try u.arena.alloc(logical.Named, columns.len);
        for (items, columns, values) |*item, c, e| item.* = .{ .column = c, .expr = e };
        return u.node(.{ .project = .{ .input = input, .items = items } });
    }
    fn distinct(u: *Unnest, input: *const Node, columns: []const Column) Allocator.Error!*const Node {
        return u.node(.{ .distinct = .{ .input = input, .on = &.{}, .columns = try u.arena.dupe(Column, columns) } });
    }
    fn total(u: *Unnest, input: *const Node, calls: []const logical.Aggregate) Allocator.Error!*const Node {
        return u.node(.{ .aggregate = .{ .input = input, .keys = &.{}, .sets = &.{&.{}}, .calls = try u.arena.dupe(logical.Aggregate, calls) } });
    }

    // Joining them

    fn idsOf(u: *Unnest, n: *const Node) Allocator.Error![]const Id {
        const columns = try arrange.columns(u.arena, n);
        const out = try u.arena.alloc(Id, columns.len);
        for (out, columns) |*id, c| id.* = c.id;
        return out;
    }
    fn touches(u: *Unnest, n: *const Node, ids: []const Id) Error!bool {
        var w: Walker = .{ .u = u, .ids = ids };
        _ = try w.deep(n);
        return w.found;
    }
    fn touchesAny(u: *Unnest, n: *const Node, input: *const Node) Error!bool {
        return u.touches(n, try u.idsOf(input));
    }

    /// Joins the rows of `query` to `input`, each for its outer values, and where
    /// `values op operands` as well.
    fn attach(u: *Unnest, input: *const Node, kind: Node.JoinKind, query: *const Node, values: []const Column, operands: []const Expr, op: ?*const plan.functions.Function) Error!*const Node {
        var on: std.ArrayList(Expr) = .empty;
        const own = try u.fresh(values);
        for (operands, own) |o, v| try on.append(u.arena, try u.call(op.?, o, columnExpr(v)));
        // Its columns may be those of the input, which a join cannot tell apart
        const renamed = if (values.len == 0) query else blk: {
            const all = try arrange.columns(u.arena, query);
            var columns: std.ArrayList(Column) = .empty;
            var from: std.ArrayList(Expr) = .empty;
            for (values, own) |v, o| {
                try columns.append(u.arena, o);
                try from.append(u.arena, columnExpr(v));
            }
            if (kind != .semi) for (all) |c| {
                const taken = for (values) |v| {
                    if (v.id == c.id) break true;
                } else false;
                if (taken) continue;
                try columns.append(u.arena, c);
                try from.append(u.arena, columnExpr(c));
            };
            break :blk try u.projected(query, columns.items, from.items);
        };

        const all = try arrange.columns(u.arena, input);
        var outer: std.ArrayList(Column) = .empty;
        for (all) |c| if (try u.touches(renamed, &.{c.id})) {
            const twice = for (outer.items) |o| {
                if (o.id == c.id) break true;
            } else false;
            if (!twice) try outer.append(u.arena, c);
        };
        if (outer.items.len == 0) return u.join(kind, input, try u.flat(renamed), try u.conjunction(on.items));

        // The input is read twice: for its values, and to be joined
        const rows = u.cte();
        const again = try u.fresh(all);
        const chosen = try u.arena.alloc(Column, outer.items.len);
        const ids = try u.arena.alloc(Id, outer.items.len);
        for (chosen, ids, outer.items) |*c, *id, o| {
            id.* = o.id;
            c.* = for (all, again) |x, y| {
                if (x.id == o.id) break y;
            } else unreachable;
        }
        const by: Outer = .{ .index = u.cte(), .ids = ids, .columns = chosen };
        const pushed = try u.push(renamed, &by);
        try u.sameAll(&on, outer.items, pushed.by);
        const main = try u.node(.{ .cte = .{ .index = rows, .name = "rows", .columns = all } });
        const joined = try u.join(kind, main, try u.flat(pushed.node), try u.conjunction(on.items));
        const different = try u.distinct(try u.node(.{ .cte = .{ .index = rows, .name = "rows", .columns = again } }), chosen);
        return u.node(.{ .with = .{
            .index = rows,
            .name = "rows",
            .plan = input,
            .columns = all,
            .input = try u.node(.{ .with = .{ .index = by.index, .name = "outer", .plan = different, .columns = chosen, .input = joined } }),
        } });
    }

    fn read(u: *Unnest, o: *const Outer) Error!Pushed {
        const columns = try u.fresh(o.columns);
        return .{ .node = try u.node(.{ .cte = .{ .index = o.index, .name = "outer", .columns = columns } }), .by = columns };
    }

    /// The rows of `n` for each of the outer values
    fn push(u: *Unnest, n: *const Node, o: *const Outer) Error!Pushed {
        if (!try u.touches(n, o.ids)) {
            const all = try u.read(o);
            if (n.* == .one) return all;
            return .{ .node = try u.join(.cross, n, all.node, null), .by = all.by };
        }
        switch (n.*) {
            .one, .scan, .cte, .recursive => unreachable,
            .values => return u.push(try u.asUnion(n), o),
            .filter, .sort => {
                const input = try u.push(if (n.* == .filter) n.filter.input else n.sort.input, o);
                var w: Walker = .{ .u = u, .ids = o.ids, .with = input.by };
                var out = try w.own(n);
                switch (out) {
                    inline .filter, .sort => |*x| x.input = input.node,
                    else => unreachable,
                }
                return .{ .node = try u.new(out), .by = input.by };
            },
            .project => |p| {
                const input = try u.push(p.input, o);
                var w: Walker = .{ .u = u, .ids = o.ids, .with = input.by };
                var items: std.ArrayList(logical.Named) = .empty;
                try items.appendSlice(u.arena, try w.named(p.items));
                for (input.by) |c| try items.append(u.arena, .{ .column = c, .expr = columnExpr(c) });
                return .{ .node = try u.node(.{ .project = .{ .input = input.node, .items = items.items } }), .by = input.by };
            },
            .distinct => |d| {
                const input = try u.push(d.input, o);
                var w: Walker = .{ .u = u, .ids = o.ids, .with = input.by };
                var on: std.ArrayList(Expr) = .empty;
                try on.appendSlice(u.arena, try w.list(d.on));
                if (d.on.len > 0) for (input.by) |c| try on.append(u.arena, columnExpr(c));
                const columns = try std.mem.concat(u.arena, Column, &.{ d.columns, input.by });
                return .{ .node = try u.node(.{ .distinct = .{ .input = input.node, .on = on.items, .columns = columns } }), .by = input.by };
            },
            .window => |x| {
                const input = try u.push(x.input, o);
                var w: Walker = .{ .u = u, .ids = o.ids, .with = input.by };
                var out = try w.own(n);
                const calls = try u.arena.dupe(logical.WindowCall, out.window.calls);
                for (calls) |*c| c.partition_by = try u.partitions(c.partition_by, input.by);
                out.window = .{ .input = input.node, .calls = calls };
                return .{ .node = try u.new(out), .by = input.by };
            },
            .limit => |l| {
                const input = try u.push(l.input, o);
                // The number of each row among those of the same outer values. They
                // are in the right order already.
                const number = u.column("number", .int64, false);
                const numbered = try u.node(.{ .window = .{ .input = input.node, .calls = try u.arena.dupe(logical.WindowCall, &.{.{
                    .column = number,
                    .function = plan.functions.get("row_number"),
                    .arguments = &.{},
                    .partition_by = try u.partitions(&.{}, input.by),
                    .order_by = &.{},
                    .frame = .{ .unit = .range, .start = .unbounded_preceding, .end = .unbounded_following },
                }}) } });
                var conditions: std.ArrayList(Expr) = .empty;
                const whole = struct {
                    fn f(v: u64) Expr {
                        return .{ .type = .int64, .nullable = false, .span = nowhere, .kind = .{ .constant = .{ .int = @min(v, std.math.maxInt(i64)) } } };
                    }
                }.f;
                if (l.offset > 0) try conditions.append(u.arena, try u.call(&plan.functions.overloads(">")[0], columnExpr(number), whole(l.offset)));
                if (l.limit) |limit| try conditions.append(u.arena, try u.call(&plan.functions.overloads("<=")[0], columnExpr(number), whole(limit +| l.offset)));
                return .{ .node = try u.filter(numbered, conditions.items), .by = input.by };
            },
            .aggregate => |a| return u.pushAggregate(n, a, o),
            .join => |j| return u.pushJoin(j, o),
            .set => |s| {
                const by = try u.fresh(o.columns);
                const inputs = try u.arena.alloc(Node.Input, s.inputs.len);
                for (inputs, s.inputs) |*i, from| {
                    const input = try u.push(from.node, o);
                    i.* = .{ .node = input.node, .columns = try std.mem.concat(u.arena, Column, &.{ from.columns, input.by }) };
                }
                var out = s;
                out.inputs = inputs;
                out.columns = try std.mem.concat(u.arena, Column, &.{ s.columns, by });
                return .{ .node = try u.node(.{ .set = out }), .by = by };
            },
            // The query of a WITH cannot have columns from around it.
            .with => |x| {
                const input = try u.push(x.input, o);
                var out = x;
                out.input = input.node;
                return .{ .node = try u.node(.{ .with = out }), .by = input.by };
            },
        }
    }

    fn partitions(u: *Unnest, some: []const Expr, by: []const Column) Allocator.Error![]const Expr {
        const out = try u.arena.alloc(Expr, some.len + by.len);
        @memcpy(out[0..some.len], some);
        for (out[some.len..], by) |*e, c| e.* = columnExpr(c);
        return out;
    }

    fn pushAggregate(u: *Unnest, n: *const Node, a: @FieldType(Node, "aggregate"), o: *const Outer) Error!Pushed {
        var input = try u.push(a.input, o);
        const is_total = a.keys.len == 0 and a.sets.len == 1;
        var there: ?Column = null;
        if (is_total) {
            // A total is there without any row, so there is one for each outer value.
            there = u.column("there", .boolean, true);
            const columns = try arrange.columns(u.arena, input.node);
            const values = try u.arena.alloc(Expr, columns.len + 1);
            for (values[0..columns.len], columns) |*e, c| e.* = columnExpr(c);
            values[columns.len] = boolean(true);
            const marked = try u.projected(input.node, try std.mem.concat(u.arena, Column, &.{ columns, &.{there.?} }), values);
            const all = try u.read(o);
            var on: std.ArrayList(Expr) = .empty;
            try u.sameAll(&on, all.by, input.by);
            input = .{ .node = try u.join(.left, all.node, marked, try u.conjunction(on.items)), .by = all.by };
        }
        var w: Walker = .{ .u = u, .ids = o.ids, .with = input.by };
        var out = (try w.own(n)).aggregate;
        out.input = input.node;
        const by = try u.fresh(o.columns);
        const own = try u.arena.alloc(logical.Named, a.keys.len + by.len);
        @memcpy(own[0..a.keys.len], out.keys);
        for (own[a.keys.len..], by, input.by) |*k, c, from| k.* = .{ .column = c, .expr = columnExpr(from) };
        out.keys = own;
        const sets = try u.arena.alloc([]const usize, a.sets.len);
        for (sets, a.sets) |*set, from| {
            if (from.len == 0 and !is_total) return u.ctx.fail(nowhere, "ROLLUP, CUBE or an empty grouping set is not supported yet in a subquery with columns from around it", .{});
            const more = try u.arena.alloc(usize, from.len + by.len);
            @memcpy(more[0..from.len], from);
            for (more[from.len..], a.keys.len..) |*k, i| k.* = i;
            set.* = more;
        }
        out.sets = sets;
        if (there) |t| {
            const calls = try u.arena.dupe(logical.Aggregate, out.calls);
            for (calls) |*c| {
                if (std.mem.eql(u8, c.function.name, "grouping")) continue;
                const is_there = try u.not(try u.isNull(columnExpr(t)));
                c.filter = if (c.filter) |f| try u.conjunction(&.{ is_there, f }) else is_there;
            }
            out.calls = calls;
        }
        return .{ .node = try u.node(.{ .aggregate = out }), .by = by };
    }

    fn pushJoin(u: *Unnest, j: @FieldType(Node, "join"), o: *const Outer) Error!Pushed {
        const in_left = try u.touches(j.left, o.ids);
        const in_right = try u.touches(j.right, o.ids);
        var out = j;
        // The values are needed on one side only, if the other one adds no rows
        // by itself.
        const left_is_enough = !in_right and switch (j.kind) {
            .inner, .cross, .left, .single, .semi, .anti => true,
            .right, .full => false,
        };
        const right_is_enough = !in_left and (j.kind == .inner or j.kind == .cross or j.kind == .right);
        var on: std.ArrayList(Expr) = .empty;
        var by: []const Column = undefined;
        if (left_is_enough) {
            const left = try u.push(j.left, o);
            out.left = left.node;
            by = left.by;
        } else if (right_is_enough) {
            const right = try u.push(j.right, o);
            out.right = right.node;
            by = right.by;
        } else {
            const left = try u.push(j.left, o);
            const right = try u.push(j.right, o);
            out.left = left.node;
            out.right = right.node;
            by = if (j.kind == .right) right.by else left.by;
            try u.sameAll(&on, left.by, right.by);
            if (out.kind == .cross) out.kind = .inner;
            if (j.kind == .full) {
                var w: Walker = .{ .u = u, .ids = o.ids, .with = left.by };
                if (j.condition) |c| try on.append(u.arena, try w.expr(c));
                out.condition = try u.conjunction(on.items);
                const both = try u.node(.{ .join = out });
                // Whichever side has a row
                by = try u.fresh(o.columns);
                const have = try arrange.columns(u.arena, both);
                const columns = try std.mem.concat(u.arena, Column, &.{ have, by });
                const values = try u.arena.alloc(Expr, columns.len);
                for (values[0..have.len], have) |*e, c| e.* = columnExpr(c);
                for (values[have.len..], left.by, right.by) |*e, l, r| {
                    e.* = .{ .type = l.type, .span = nowhere, .kind = .{ .case = .{
                        .branches = try u.arena.dupe(Expr.Branch, &.{.{ .when = try u.isNull(columnExpr(l)), .then = columnExpr(r) }}),
                        .otherwise = try u.new(columnExpr(l)),
                    } } };
                }
                return .{ .node = try u.projected(both, columns, values), .by = by };
            }
        }
        var w: Walker = .{ .u = u, .ids = o.ids, .with = by };
        if (j.condition) |c| try on.append(u.arena, try w.expr(c));
        out.condition = try u.conjunction(on.items);
        if (out.kind == .cross and out.condition != null) out.kind = .inner;
        return .{ .node = try u.node(.{ .join = out }), .by = by };
    }
};
