//! Inner joins with the conditions above them, in an order that has keys.

const std = @import("std");
const plan = @import("plan");
const eval = @import("eval.zig");
const Allocator = std.mem.Allocator;
const Expr = plan.logical.Expr;
const Column = plan.logical.Column;
const columnsOf = plan.logical.columnsOf;
const Id = plan.logical.Id;
const Node = plan.logical.Node;

const Relation = struct { node: *const Node, ids: []const Id, used: bool = false };
const Condition = struct { expr: Expr, ids: []const Id, used: bool = false };

/// The same rows from joins that ask each condition as early as they can.
/// Conditions that may fail stay above all joins, as fewer rows get there.
/// Null if `node` is no inner join.
pub fn arrange(arena: Allocator, node: *const Node) Allocator.Error!?*const Node {
    if (!isInner(node)) return null;
    var relations: std.ArrayList(Relation) = .empty;
    var safe: std.ArrayList(Condition) = .empty;
    var late: std.ArrayList(Expr) = .empty;
    try flatten(arena, node, &relations, &safe, &late);

    // Conditions on one relation go below
    for (relations.items) |*r| r.node = try filtered(arena, r.node, try takeAll(arena, safe.items, r.ids));

    // Relations that equalities connect, and only then the rest
    var out: ?Relation = null;
    while (first(relations.items)) |start| {
        start.used = true;
        var group = start.*;
        while (connected(relations.items, safe.items, group.ids)) |next| {
            next.used = true;
            group = try joined(arena, group, next.*, safe.items);
        }
        out = if (out) |o| try joined(arena, o, group, safe.items) else group;
    }
    // Those without a column
    for (safe.items) |c| if (!c.used) try late.append(arena, c.expr);
    return try filtered(arena, out.?.node, late.items);
}

fn isInner(node: *const Node) bool {
    return switch (node.*) {
        .join => |j| j.kind == .inner or j.kind == .cross,
        .filter => |f| isInner(f.input),
        else => false,
    };
}

fn flatten(arena: Allocator, node: *const Node, relations: *std.ArrayList(Relation), safe: *std.ArrayList(Condition), late: *std.ArrayList(Expr)) Allocator.Error!void {
    if (!isInner(node)) return relations.append(arena, .{ .node = node, .ids = try idsOf(arena, node) });
    const condition: ?Expr = switch (node.*) {
        .join => |j| blk: {
            try flatten(arena, j.left, relations, safe, late);
            try flatten(arena, j.right, relations, safe, late);
            break :blk j.condition;
        },
        .filter => |f| blk: {
            try flatten(arena, f.input, relations, safe, late);
            break :blk f.predicate;
        },
        else => unreachable,
    };
    if (condition) |c| try split(arena, c, safe, late);
}

fn split(arena: Allocator, e: Expr, safe: *std.ArrayList(Condition), late: *std.ArrayList(Expr)) Allocator.Error!void {
    if (e.kind == .@"and") {
        for (e.kind.@"and") |x| try split(arena, x, safe, late);
        return;
    }
    // What all branches of an OR ask for is true if the OR is
    if (e.kind == .@"or") for (branch(&e.kind.@"or"[0])) |x| {
        const everywhere = for (e.kind.@"or"[1..]) |*other| {
            for (branch(other)) |y| {
                if (plan.sameExpr(x, y)) break;
            } else break false;
        } else true;
        if (everywhere and !eval.mayFail(x)) try split(arena, x, safe, late);
    };
    if (eval.mayFail(e)) return late.append(arena, e);
    var ids: std.ArrayList(Id) = .empty;
    try columnsOf(arena, e, &ids);
    try safe.append(arena, .{ .expr = e, .ids = ids.items });
}

fn branch(e: *const Expr) []const Expr {
    return if (e.kind == .@"and") e.kind.@"and" else e[0..1];
}

fn within(ids: []const Id, all: []const Id) bool {
    return for (ids) |id| {
        if (std.mem.indexOfScalar(Id, all, id) == null) break false;
    } else true;
}

fn takeAll(arena: Allocator, conditions: []Condition, ids: []const Id) Allocator.Error![]const Expr {
    var out: std.ArrayList(Expr) = .empty;
    for (conditions) |*c| if (!c.used and c.ids.len > 0 and within(c.ids, ids)) {
        c.used = true;
        try out.append(arena, c.expr);
    };
    return out.items;
}

fn first(relations: []Relation) ?*Relation {
    return for (relations) |*r| {
        if (!r.used) break r;
    } else null;
}

fn connected(relations: []Relation, conditions: []const Condition, ids: []const Id) ?*Relation {
    for (relations) |*r| if (!r.used) for (conditions) |c| if (!c.used) {
        const sides = equality(c.expr) orelse continue;
        if (isKey(sides, ids, r.ids)) return r;
    };
    return null;
}

pub const Sides = struct { left: *const Expr, right: *const Expr, null_equal: bool };

/// `=` and IS NOT DISTINCT FROM
pub fn equality(e: Expr) ?Sides {
    switch (e.kind) {
        .call => |c| if (std.mem.eql(u8, c.function.name, "=") and c.arguments[0].type.eql(c.arguments[1].type)) {
            return .{ .left = &c.arguments[0], .right = &c.arguments[1], .null_equal = false };
        },
        // `negated` is IS NOT DISTINCT FROM
        .distinct => |d| if (d.negated and d.left.type.eql(d.right.type)) return .{ .left = d.left, .right = d.right, .null_equal = true },
        else => {},
    }
    return null;
}

/// Whether one side is about `a` only and the other about `b` only
pub fn isKey(s: Sides, a: []const Id, b: []const Id) bool {
    return (about(s.left.*, a) and about(s.right.*, b)) or (about(s.left.*, b) and about(s.right.*, a));
}

/// Whether it has columns, and all of them are among these
pub fn about(e: Expr, ids: []const Id) bool {
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var found: std.ArrayList(Id) = .empty;
    // Too many to look at: no key then
    columnsOf(fixed.allocator(), e, &found) catch return false;
    return found.items.len > 0 and within(found.items, ids);
}

fn joined(arena: Allocator, a: Relation, b: Relation, conditions: []Condition) Allocator.Error!Relation {
    const ids = try std.mem.concat(arena, Id, &.{ a.ids, b.ids });
    const on = try takeAll(arena, conditions, ids);
    const node = try arena.create(Node);
    node.* = .{ .join = .{ .left = a.node, .right = b.node, .kind = .inner, .condition = try conjunction(arena, on) } };
    return .{ .node = node, .ids = ids };
}

fn filtered(arena: Allocator, node: *const Node, conditions: []const Expr) Allocator.Error!*const Node {
    const predicate = try conjunction(arena, conditions) orelse return node;
    const out = try arena.create(Node);
    out.* = .{ .filter = .{ .input = node, .predicate = predicate } };
    return out;
}

fn conjunction(arena: Allocator, conditions: []const Expr) Allocator.Error!?Expr {
    if (conditions.len == 0) return null;
    if (conditions.len == 1) return conditions[0];
    return .{ .type = .boolean, .span = conditions[0].span, .kind = .{ .@"and" = try arena.dupe(Expr, conditions) } };
}

fn idsOf(arena: Allocator, node: *const Node) Allocator.Error![]const Id {
    const from = try columns(arena, node);
    const out = try arena.alloc(Id, from.len);
    for (out, from) |*id, column| id.* = column.id;
    return out;
}

/// The columns of a node, in any order
pub fn columns(arena: Allocator, node: *const Node) Allocator.Error![]const Column {
    var out: std.ArrayList(Column) = .empty;
    try addColumns(arena, node, &out);
    return out.items;
}

fn addColumns(arena: Allocator, node: *const Node, out: *std.ArrayList(Column)) Allocator.Error!void {
    switch (node.*) {
        .one => {},
        inline .scan, .values, .cte, .set, .recursive => |x| try out.appendSlice(arena, x.columns),
        inline .filter, .sort, .limit, .distinct, .with => |x| try addColumns(arena, x.input, out),
        .project => |p| for (p.items) |i| try out.append(arena, i.column),
        .aggregate => |a| {
            for (a.keys) |k| try out.append(arena, k.column);
            for (a.calls) |c| try out.append(arena, c.column);
        },
        .window => |w| {
            try addColumns(arena, w.input, out);
            for (w.calls) |c| try out.append(arena, c.column);
        },
        .join => |j| {
            try addColumns(arena, j.left, out);
            if (j.kind != .semi and j.kind != .anti) try addColumns(arena, j.right, out);
        },
    }
}
