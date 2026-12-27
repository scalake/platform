//! Copies of plans in which expressions are replaced.

const std = @import("std");
const plan = @import("plan");
const eval = @import("eval.zig");
const Error = @import("operators.zig").Error;
const Allocator = std.mem.Allocator;
const logical = plan.logical;
const Expr = logical.Expr;
const Node = logical.Node;

pub fn new(arena: Allocator, value: anytype) Allocator.Error!*const @TypeOf(value) {
    const pointer = try arena.create(@TypeOf(value));
    pointer.* = value;
    return pointer;
}

pub fn columnExpr(c: logical.Column) Expr {
    return .{ .type = c.type, .nullable = c.nullable, .span = .{ .start = 0, .end = 0 }, .kind = .{ .column = c } };
}

pub fn conjunction(arena: Allocator, conditions: []const Expr) Allocator.Error!?Expr {
    if (conditions.len == 0) return null;
    if (conditions.len == 1) return conditions[0];
    return .{ .type = .boolean, .span = conditions[0].span, .kind = .{ .@"and" = try arena.dupe(Expr, conditions) } };
}

/// A filter that asks what costs little first. What may fail comes last, so that
/// it is asked of the fewest rows.
pub fn cheapFirst(arena: Allocator, input: *const Node, conditions: []const Expr) Allocator.Error!*const Node {
    const sorted = try arena.dupe(Expr, conditions);
    std.mem.sort(Expr, sorted, {}, struct {
        fn before(_: void, a: Expr, b: Expr) bool {
            return cost(a) < cost(b);
        }
    }.before);
    return filter(arena, input, sorted);
}

fn cost(e: Expr) u2 {
    return if (eval.mayFail(e)) 2 else @intFromBool(searchesText(e));
}

pub fn searchesText(e: Expr) bool {
    return switch (e.kind) {
        .not => |x| searchesText(x.*),
        .@"and", .@"or" => |items| for (items) |x| {
            if (searchesText(x)) break true;
        } else false,
        .call => |c| for ([_][]const u8{ "like", "ilike", "contains", "position" }) |name| {
            if (std.mem.eql(u8, c.function.name, name)) break true;
        } else for (c.arguments) |x| {
            if (searchesText(x)) break true;
        } else false,
        else => false,
    };
}

pub fn filter(arena: Allocator, input: *const Node, conditions: []const Expr) Allocator.Error!*const Node {
    return new(arena, @as(Node, .{ .filter = .{ .input = input, .predicate = try conjunction(arena, conditions) orelse return input } }));
}

/// Calls `context.expr(Expr) Error!Expr` for the parts of an expression or the
/// expressions of a node, and puts the results in their places.
pub fn Mapper(comptime Context: type) type {
    return struct {
        arena: Allocator,
        context: Context,
        const Self = @This();

        pub fn list(m: Self, items: []const Expr) Error![]const Expr {
            const out = try m.arena.alloc(Expr, items.len);
            for (out, items) |*o, i| o.* = try m.context.expr(i);
            return out;
        }
        pub fn one(m: Self, e: *const Expr) Error!*const Expr {
            return new(m.arena, try m.context.expr(e.*));
        }
        pub fn maybe(m: Self, e: ?Expr) Error!?Expr {
            return if (e) |x| try m.context.expr(x) else null;
        }
        pub fn orders(m: Self, items: []const logical.Order) Error![]const logical.Order {
            const out = try m.arena.dupe(logical.Order, items);
            for (out) |*o| o.expr = try m.context.expr(o.expr);
            return out;
        }
        pub fn named(m: Self, items: []const logical.Named) Error![]const logical.Named {
            const out = try m.arena.dupe(logical.Named, items);
            for (out) |*o| o.expr = try m.context.expr(o.expr);
            return out;
        }

        /// The parts of `e`. Of a subquery these are the operands, not its plan.
        pub fn parts(m: Self, e: Expr) Error!Expr {
            var out = e;
            switch (out.kind) {
                .constant, .column => {},
                .cast => |*c| c.operand = try m.one(c.operand),
                .call => |*c| c.arguments = try m.list(c.arguments),
                .@"and", .@"or", .@"struct", .list => |*items| items.* = try m.list(items.*),
                .not, .is_null => |*x| x.* = try m.one(x.*),
                .distinct => |*d| {
                    d.left = try m.one(d.left);
                    d.right = try m.one(d.right);
                },
                .in => |*i| {
                    i.operand = try m.one(i.operand);
                    i.items = try m.list(i.items);
                },
                .case => |*c| {
                    const branches = try m.arena.alloc(Expr.Branch, c.branches.len);
                    for (branches, c.branches) |*b, from| b.* = .{ .when = try m.context.expr(from.when), .then = try m.context.expr(from.then) };
                    c.* = .{ .branches = branches, .otherwise = try m.one(c.otherwise) };
                },
                .map => |*x| {
                    const pairs = try m.arena.alloc(Expr.Pair, x.len);
                    for (pairs, x.*) |*p, from| p.* = .{ .key = try m.context.expr(from.key), .value = try m.context.expr(from.value) };
                    x.* = pairs;
                },
                .field => |*f| f.operand = try m.one(f.operand),
                .each => |*x| {
                    x.list = try m.one(x.list);
                    x.body = try m.one(x.body);
                    if (x.initial) |i| x.initial = try m.one(i);
                },
                .subquery => |*s| switch (s.kind) {
                    .scalar, .exists => {},
                    inline .any, .all => |*x| x.operands = try m.list(x.operands),
                },
            }
            return out;
        }

        /// The expressions of this node, but not of those below it
        pub fn own(m: Self, n: *const Node) Error!Node {
            var out = n.*;
            switch (out) {
                .one, .scan, .cte, .limit, .set, .with, .recursive => {},
                .values => |*v| {
                    const rows = try m.arena.alloc([]const Expr, v.rows.len);
                    for (rows, v.rows) |*row, from| row.* = try m.list(from);
                    v.rows = rows;
                },
                .filter => |*f| f.predicate = try m.context.expr(f.predicate),
                .project => |*p| p.items = try m.named(p.items),
                .unnest => |*x| x.items = try m.named(x.items),
                .aggregate => |*a| {
                    a.keys = try m.named(a.keys);
                    const calls = try m.arena.dupe(logical.Aggregate, a.calls);
                    for (calls) |*c| {
                        c.arguments = try m.list(c.arguments);
                        c.order_by = try m.orders(c.order_by);
                        c.filter = try m.maybe(c.filter);
                    }
                    a.calls = calls;
                },
                .window => |*x| {
                    const calls = try m.arena.dupe(logical.WindowCall, x.calls);
                    for (calls) |*c| {
                        c.arguments = try m.list(c.arguments);
                        c.filter = try m.maybe(c.filter);
                        c.partition_by = try m.list(c.partition_by);
                        c.order_by = try m.orders(c.order_by);
                        for ([_]*logical.WindowCall.Bound{ &c.frame.start, &c.frame.end }) |b| switch (b.*) {
                            .preceding, .following => |*e| e.* = try m.context.expr(e.*),
                            else => {},
                        };
                        if (c.frame.range) |*range| {
                            range.key = try m.context.expr(range.key);
                            range.start = try m.maybe(range.start);
                            range.end = try m.maybe(range.end);
                        }
                    }
                    x.calls = calls;
                },
                .join => |*j| j.condition = try m.maybe(j.condition),
                .sort => |*s| s.by = try m.orders(s.by),
                .distinct => |*d| d.on = try m.list(d.on),
            }
            return out;
        }
    };
}

/// Replaces the nodes right below `n` by `f(context, node)`.
pub fn below(arena: Allocator, n: *Node, context: anytype, f: fn (@TypeOf(context), *const Node) Error!*const Node) Error!void {
    switch (n.*) {
        .one, .scan, .values, .cte => {},
        inline .filter, .project, .unnest, .aggregate, .window, .sort, .limit, .distinct => |*x| x.input = try f(context, x.input),
        .join => |*j| {
            j.left = try f(context, j.left);
            j.right = try f(context, j.right);
        },
        .set => |*s| {
            const inputs = try arena.dupe(Node.Input, s.inputs);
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
