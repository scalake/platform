//! Inner joins with the conditions above them, in an order that has keys.

const std = @import("std");
const plan = @import("plan");
const Estimator = @import("estimate.zig").Estimator;
const eval = @import("eval.zig");
const rewrite = @import("rewrite.zig");
const Allocator = std.mem.Allocator;
const Expr = plan.logical.Expr;
const Column = plan.logical.Column;
const columnsOf = plan.logical.columnsOf;
const Id = plan.logical.Id;
const Node = plan.logical.Node;

const Relation = struct { node: *const Node, ids: []const Id, used: bool = false };
pub const Condition = struct { expr: Expr, ids: []const Id, used: bool = false };
/// One that may fail. `join` tells the joins apart whose ON has it, null is a filter.
const Late = struct { expr: Expr, join: ?usize, used: bool = false };

/// The same rows from joins that ask each condition as early as they can.
/// Conditions that may fail stay above all joins, as fewer rows get there. Only
/// an equality that would be asked of all rows anyway is a key nevertheless:
/// without one, a join compares every row with every other.
/// Null if `node` is no inner join.
pub fn arrange(arena: Allocator, node: *const Node, estimator: *Estimator) Allocator.Error!?*const Node {
    if (!isInner(node)) return null;
    var relations: std.ArrayList(Relation) = .empty;
    var safe: std.ArrayList(Condition) = .empty;
    var late: std.ArrayList(Late) = .empty;
    try flatten(arena, node, &relations, &safe, &late);

    // Conditions on one relation go below
    for (relations.items) |*r| {
        // What an OR gave may have been pushed there before
        var asked: std.ArrayList(Condition) = .empty;
        var ignored: std.ArrayList(Expr) = .empty;
        var at = r.node;
        while (at.* == .filter) : (at = at.filter.input) try split(arena, at.filter.predicate, &asked, &ignored);
        var new: std.ArrayList(Expr) = .empty;
        for (try takeAll(arena, safe.items, r.ids)) |e| {
            for (asked.items) |a| {
                if (plan.sameExpr(a.expr, e)) break;
            } else try new.append(arena, e);
        }
        r.node = try rewrite.cheapFirst(arena, r.node, new.items);
    }

    // Relations that equalities connect, and only then the rest
    var out: ?Relation = null;
    while (first(relations.items)) |start| {
        start.used = true;
        var members: std.ArrayList(Relation) = .empty;
        try members.append(arena, start.*);
        var ids = start.ids;
        while (connected(relations.items, safe.items, ids)) |next| {
            next.used = true;
            try members.append(arena, next.*);
            ids = try std.mem.concat(arena, Id, &.{ ids, next.ids });
        }
        const group = try cheapest(arena, members.items, safe.items, estimator) orelse blk: {
            var all = members.items[0];
            for (members.items[1..]) |next| all = try joined(arena, all, next, safe.items, &.{}, false);
            break :blk all;
        };
        out = if (out) |o| try joined(arena, o, group, safe.items, late.items, first(relations.items) == null) else group;
    }
    var above: std.ArrayList(Expr) = .empty;
    for (late.items) |l| if (!l.used) try above.append(arena, l.expr);
    // Those without a column
    for (safe.items) |c| if (!c.used) try above.append(arena, c.expr);
    return try rewrite.cheapFirst(arena, out.?.node, above.items);
}

/// Joins them in the order that should take the least work, with the smaller side of
/// each join on the right. Null if there are too many to try all, or if one does not
/// say how many rows it has.
fn cheapest(arena: Allocator, members: []const Relation, conditions: []Condition, estimator: *Estimator) Allocator.Error!?Relation {
    const Set = u16;
    const most = 10;
    if (members.len < 2 or members.len > most) return null;
    var search: Search = .{ .arena = arena, .members = members, .conditions = conditions };
    const count = @as(usize, 1) << @intCast(members.len);
    const sizes = try arena.alloc(f64, count);
    @memset(sizes, 1);
    for (members, 0..) |m, i| sizes[@as(usize, 1) << @intCast(i)] = @max(1, try estimator.rows(m.node) orelse return null);

    // What each condition is about, and which part of the pairs meets it
    const Edge = struct { all: Set, left: Set = 0, right: Set = 0, share: f64, distinct: [2]f64 = .{ 1, 1 }, rows: [2]f64 = .{ 1, 1 }, keys: usize = 0 };
    var edges: std.ArrayList(Edge) = .empty;
    each: for (conditions) |c| {
        if (c.used or c.ids.len == 0) continue;
        const all = search.setOf(c.ids) orelse continue;
        if (@popCount(all) < 2) continue;
        var edge: Edge = .{ .all = all, .share = estimator.share(c.expr) };
        if (equality(c.expr)) |sides| {
            edge.left = try search.setOfExpr(sides.left.*);
            edge.right = try search.setOfExpr(sides.right.*);
            if (edge.left & edge.right != 0 or edge.left == 0 or edge.right == 0) {
                edge.left = 0;
                edge.right = 0;
            } else {
                for ([_]*const Expr{ sides.left, sides.right }, &edge.distinct, &edge.rows, [_]Set{ edge.left, edge.right }) |side, *distinct, *rows, set| {
                    const fact = estimator.factOfExpr(side.*);
                    rows.* = if (fact) |f| f.rows else if (@popCount(set) == 1) sizes[set] else 1;
                    distinct.* = if (fact) |f| f.distinct orelse f.rows else rows.*;
                }
                edge.keys = 1;
                if (edge.left > edge.right) {
                    std.mem.swap(Set, &edge.left, &edge.right);
                    std.mem.swap(f64, &edge.distinct[0], &edge.distinct[1]);
                    std.mem.swap(f64, &edge.rows[0], &edge.rows[1]);
                }
                // Several columns of the same tables are one key
                for (edges.items) |*before| if (before.keys > 0 and before.left == edge.left and before.right == edge.right) {
                    for (&before.distinct, edge.distinct) |*d, more| d.* *= more;
                    before.keys += 1;
                    continue :each;
                };
            }
        }
        try edges.append(arena, edge);
    }
    for (edges.items) |*edge| if (edge.keys > 0) {
        const a = @min(edge.distinct[0], edge.rows[0]);
        const b = @min(edge.distinct[1], edge.rows[1]);
        // Columns that depend on each other have fewer pairs than they could have
        edge.share = 1 / @max(1, if (edge.keys == 1) @max(a, b) else @min(a, b));
    };

    for (1..count) |set| {
        if (@popCount(set) < 2) continue;
        const lowest = set & (~set + 1);
        sizes[set] = sizes[lowest] * sizes[set ^ lowest];
        for (edges.items) |edge| {
            if (edge.all & set == edge.all and edge.all & lowest != 0) sizes[set] *= edge.share;
        }
    }
    const costs = try arena.alloc(f64, count);
    const lefts = try arena.alloc(Set, count);
    for (1..count) |set| {
        costs[set] = if (@popCount(set) == 1) 0 else std.math.inf(f64);
        lefts[set] = 0;
        if (@popCount(set) == 1) continue;
        var left = (set - 1) & set;
        while (left != 0) : (left = (left - 1) & set) {
            const right = set ^ left;
            // A row costs more in a table than one that is looked up there
            const cost = costs[left] + costs[right] + sizes[left] + 3 * sizes[right] + sizes[set];
            if (!(cost < costs[set])) continue;
            for (edges.items) |edge| {
                if (edge.keys == 0) continue;
                if (edge.left & left == edge.left and edge.right & right == edge.right) break;
                if (edge.left & right == edge.left and edge.right & left == edge.right) break;
            } else continue;
            costs[set] = cost;
            lefts[set] = @intCast(left);
        }
    }
    if (std.math.isInf(costs[count - 1])) return null;
    search.lefts = lefts;
    return try search.build(count - 1);
}

const Search = struct {
    arena: Allocator,
    members: []const Relation,
    conditions: []Condition,
    lefts: []const u16 = &.{},

    /// The members that have these columns. Null if another one has some.
    fn setOf(s: *const Search, ids: []const Id) ?u16 {
        var out: u16 = 0;
        for (ids) |id| {
            for (s.members, 0..) |m, i| {
                if (std.mem.indexOfScalar(Id, m.ids, id) == null) continue;
                out |= @as(u16, 1) << @intCast(i);
                break;
            } else return null;
        }
        return out;
    }

    fn setOfExpr(s: *const Search, e: Expr) Allocator.Error!u16 {
        var ids: std.ArrayList(Id) = .empty;
        try columnsOf(s.arena, e, &ids);
        return s.setOf(ids.items) orelse 0;
    }

    fn build(s: *const Search, set: usize) Allocator.Error!Relation {
        if (@popCount(set) == 1) return s.members[@ctz(set)];
        const left = try s.build(s.lefts[set]);
        const right = try s.build(set ^ s.lefts[set]);
        return joined(s.arena, left, right, s.conditions, &.{}, false);
    }
};

pub fn isInner(node: *const Node) bool {
    return switch (node.*) {
        .join => |j| j.kind == .inner or j.kind == .cross,
        .filter => |f| isInner(f.input),
        else => false,
    };
}

fn flatten(arena: Allocator, node: *const Node, relations: *std.ArrayList(Relation), safe: *std.ArrayList(Condition), late: *std.ArrayList(Late)) Allocator.Error!void {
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
    var mine: std.ArrayList(Expr) = .empty;
    if (condition) |c| try split(arena, c, safe, &mine);
    if (node.* == .filter) {
        for (mine.items) |e| try late.append(arena, .{ .expr = e, .join = null });
    } else if (mine.items.len > 0) {
        // A join looks at its keys first
        const left = try idsOf(arena, node.join.left);
        const right = try idsOf(arena, node.join.right);
        const number = late.items.len;
        for ([_]bool{ true, false }) |wants_keys| for (mine.items) |e| {
            const is_key = if (equality(e)) |s| isKey(s, left, right) else false;
            if (is_key == wants_keys) try late.append(arena, .{ .expr = e, .join = number });
        };
    }
}

/// The parts of an AND
pub fn split(arena: Allocator, e: Expr, safe: *std.ArrayList(Condition), late: *std.ArrayList(Expr)) Allocator.Error!void {
    for (safe.items) |c| if (plan.sameExpr(c.expr, e)) return;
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

/// What an OR over several tables asks of these columns alone: one of its
/// branches is true, and so is the part of it that is about them. Null if a
/// branch asks nothing of them.
pub fn sideOf(arena: Allocator, e: Expr, ids: []const Id) Allocator.Error!?Expr {
    if (e.kind != .@"or") return null;
    const branches = try arena.alloc(Expr, e.kind.@"or".len);
    for (branches, e.kind.@"or") |*out, *b| {
        var mine: std.ArrayList(Expr) = .empty;
        for (branch(b)) |x| {
            if (about(x, ids) and !eval.mayFail(x)) {
                try mine.append(arena, x);
            } else if (try sideOf(arena, x, ids)) |part| try mine.append(arena, part);
        }
        out.* = try rewrite.conjunction(arena, mine.items) orelse return null;
    }
    var out = e;
    out.kind = .{ .@"or" = branches };
    return out;
}

fn branch(e: *const Expr) []const Expr {
    return if (e.kind == .@"and") e.kind.@"and" else e[0..1];
}

pub fn within(ids: []const Id, all: []const Id) bool {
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

/// The keys among the conditions that may fail. They are asked of all rows of both
/// sides, so only those are taken for which nothing drops rows before: all that
/// come earlier are keys already. Of a filter it is one, and only if nothing
/// else is left to join.
fn takeKeys(arena: Allocator, late: []Late, a: []const Id, b: []const Id, of_filter: bool) Allocator.Error![]const Expr {
    var out: std.ArrayList(Expr) = .empty;
    var from: ?usize = null;
    for (late) |*l| {
        if (l.used) continue;
        const sides = equality(l.expr) orelse break;
        if (!isKey(sides, a, b)) break;
        if (out.items.len > 0 and (l.join == null or l.join != from)) break;
        if (l.join == null and !of_filter) break;
        from = l.join;
        l.used = true;
        try out.append(arena, l.expr);
    }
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

fn joined(arena: Allocator, a: Relation, b: Relation, conditions: []Condition, late: []Late, is_last: bool) Allocator.Error!Relation {
    const ids = try std.mem.concat(arena, Id, &.{ a.ids, b.ids });
    const safe = try takeAll(arena, conditions, ids);
    const on = try std.mem.concat(arena, Expr, &.{ safe, try takeKeys(arena, late, a.ids, b.ids, safe.len == 0 and is_last) });
    const node = try arena.create(Node);
    node.* = .{ .join = .{ .left = a.node, .right = b.node, .kind = .inner, .condition = try rewrite.conjunction(arena, on) } };
    return .{ .node = node, .ids = ids };
}

pub fn idsOf(arena: Allocator, node: *const Node) Allocator.Error![]const Id {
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
        .unnest => |u| {
            try addColumns(arena, u.input, out);
            for (u.items) |i| try out.append(arena, i.column);
            if (u.ordinal) |c| try out.append(arena, c);
        },
        .aggregate => |a| {
            for (a.keys) |k| try out.append(arena, k.column);
            for (a.calls) |c| try out.append(arena, c.column);
        },
        .window => |w| {
            try addColumns(arena, w.input, out);
            for (w.calls) |c| try out.append(arena, c.column);
        },
        .join => |j| {
            if (j.needed) |needed| return out.appendSlice(arena, needed);
            try addColumns(arena, j.left, out);
            if (j.kind != .semi and j.kind != .anti) try addColumns(arena, j.right, out);
        },
    }
}
