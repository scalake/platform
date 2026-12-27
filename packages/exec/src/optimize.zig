//! Rewrites a plan into one that gives the same rows with less work. The new one
//! may avoid an error, and never adds one: what may fail is not moved.

const std = @import("std");
const plan = @import("plan");
const Sieve = @import("sieve.zig").Sieve;
const arrange = @import("arrange.zig");
const Estimator = @import("estimate.zig").Estimator;
const eval = @import("eval.zig");
const operators = @import("operators.zig");
const rewrite = @import("rewrite.zig");
const unnest = @import("unnest.zig");
const Allocator = std.mem.Allocator;
const Context = operators.Context;
const Error = operators.Error;
const logical = plan.logical;
const Column = logical.Column;
const Expr = logical.Expr;
const Id = logical.Id;
const Named = logical.Named;
const Node = logical.Node;
const columnExpr = rewrite.columnExpr;
const Needed = std.DynamicBitSetUnmanaged;

pub fn optimize(ctx: *Context, arena: Allocator, given: plan.Plan) Error!plan.Plan {
    const flat = try unnest.unnest(ctx, arena, given);
    var o: Optimizer = .{ .ctx = ctx, .arena = arena, .next_id = flat.next_id, .estimator = .{ .arena = arena } };
    var root = try o.inlined(flat.root);
    root = try o.folded(root);
    root = try o.push(root, &.{});
    root = try o.ordered(root);
    root = try o.pruned(root, try o.needs(flat.columns));
    root = try o.shared(root);
    root = try o.sieved(root, &.{});
    return .{ .root = root, .columns = flat.columns, .next_id = o.next_id, .next_cte = flat.next_cte };
}

const Optimizer = struct {
    ctx: *Context,
    arena: Allocator,
    next_id: Id,
    estimator: Estimator,

    fn node(o: *Optimizer, value: Node) Allocator.Error!*const Node {
        return rewrite.new(o.arena, value);
    }

    // WITH that is read once

    fn inlined(o: *Optimizer, n: *const Node) Error!*const Node {
        var out = n.*;
        if (out == .with) {
            var count: usize = 0;
            readers(out.with.input, out.with.index, 1, &count);
            if (count == 0) return o.inlined(out.with.input);
            if (count == 1) return o.inlined(try (Inliner{ .o = o, .with = out.with }).at(out.with.input));
        }
        try rewrite.below(o.arena, &out, o, inlined);
        return o.node(out);
    }

    const Inliner = struct {
        o: *Optimizer,
        with: @FieldType(Node, "with"),

        fn at(i: Inliner, n: *const Node) Error!*const Node {
            if (n.* == .cte and n.cte.index == i.with.index) {
                const items = try i.o.arena.alloc(Named, n.cte.columns.len);
                for (items, n.cte.columns, i.with.columns) |*item, column, from| item.* = .{ .column = column, .expr = columnExpr(from) };
                return i.o.node(.{ .project = .{ .input = i.with.plan, .items = items } });
            }
            var out = n.*;
            try rewrite.below(i.o.arena, &out, i, at);
            return i.o.node(out);
        }
    };

    /// `each`: how much one reader counts. In a loop it reads more than once.
    fn readers(n: *const Node, index: usize, each: usize, count: *usize) void {
        switch (n.*) {
            .cte => |c| if (c.index == index) {
                count.* += each;
            },
            .one, .scan, .values => {},
            inline .filter, .project, .unnest, .aggregate, .window, .sort, .limit, .distinct => |x| readers(x.input, index, each, count),
            .join => |j| {
                readers(j.left, index, each, count);
                readers(j.right, index, each, count);
            },
            .set => |s| for (s.inputs) |i| readers(i.node, index, each, count),
            .with => |w| {
                readers(w.plan, index, each, count);
                readers(w.input, index, each, count);
            },
            .recursive => |r| {
                readers(r.first.node, index, each, count);
                readers(r.step.node, index, 2, count);
            },
        }
    }

    // Constants

    fn folded(o: *Optimizer, n: *const Node) Error!*const Node {
        var out = try (rewrite.Mapper(Folder){ .arena = o.arena, .context = .{ .o = o } }).own(n);
        try rewrite.below(o.arena, &out, o, folded);
        return o.node(out);
    }

    const Folder = struct {
        o: *Optimizer,

        pub fn expr(f: Folder, given: Expr) Error!Expr {
            const o = f.o;
            const e = try (rewrite.Mapper(Folder){ .arena = o.arena, .context = f }).parts(given);
            switch (e.kind) {
                .constant, .column, .subquery, .field, .@"struct", .list, .map, .each => return e,
                .@"and" => |items| return o.logic(e, items, false),
                .@"or" => |items| return o.logic(e, items, true),
                .case => |c| {
                    var branches: std.ArrayList(Expr.Branch) = .empty;
                    var otherwise = c.otherwise;
                    for (c.branches) |*b| {
                        if (b.when.kind == .constant) {
                            if (!isTrue(b.when)) continue;
                            otherwise = &b.then;
                            break;
                        }
                        try branches.append(o.arena, b.*);
                    }
                    if (branches.items.len == 0) return otherwise.*;
                    var out = e;
                    out.kind = .{ .case = .{ .branches = branches.items, .otherwise = otherwise } };
                    return out;
                },
                .cast => |c| if (c.operand.kind != .constant) return e,
                // Not from `nullable`: behind an outer join it may be wrong
                .not, .is_null => |x| if (x.kind != .constant) return e,
                .distinct => |d| if (d.left.kind != .constant or d.right.kind != .constant) return e,
                .in => |i| {
                    if (i.operand.kind != .constant) return e;
                    for (i.items) |x| if (x.kind != .constant) return e;
                },
                .call => |c| {
                    for (c.arguments) |x| if (x.kind != .constant) return e;
                    // Their values can be large, or are new for each row
                    for ([_][]const u8{ "repeat", "lpad", "rpad", "random" }) |name| if (std.mem.eql(u8, c.function.name, name)) return e;
                },
            }
            switch (e.type) {
                .list, .@"struct", .map => return e,
                else => {},
            }
            var ev: eval.Evaluator = .{ .arena = o.arena, .zone = o.ctx.zone, .now = o.ctx.now };
            var input: eval.Input = .{ .ids = &.{}, .columns = &.{}, .length = 1 };
            const found = ev.eval(e, &input) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                // It fails when a row needs it
                error.Failed => return e,
            };
            var out = e;
            out.kind = .{ .constant = try found.array.get(o.arena, 0) };
            return out;
        }
    };

    fn boolean(like: Expr, value: bool) Expr {
        var out = like;
        out.nullable = false;
        out.kind = .{ .constant = .{ .boolean = value } };
        return out;
    }

    fn isTrue(e: Expr) bool {
        return e.kind == .constant and e.kind.constant == .boolean and e.kind.constant.boolean;
    }

    /// AND, and OR if `winner` is true: the value that settles it
    fn logic(o: *Optimizer, e: Expr, items: []const Expr, winner: bool) Error!Expr {
        var left: std.ArrayList(Expr) = .empty;
        for (items) |given| {
            const same_kind = if (winner) given.kind == .@"or" else given.kind == .@"and";
            for (if (!same_kind) &[_]Expr{given} else if (winner) given.kind.@"or" else given.kind.@"and") |x| {
                if (x.kind == .constant and x.kind.constant == .boolean) {
                    if (x.kind.constant.boolean == winner) return boolean(e, winner);
                    continue;
                }
                for (left.items) |before| {
                    if (plan.sameExpr(before, x)) break;
                } else try left.append(o.arena, x);
            }
        }
        if (left.items.len == 0) return boolean(e, !winner);
        if (left.items.len == 1) return left.items[0];
        var out = e;
        out.kind = if (winner) .{ .@"or" = left.items } else .{ .@"and" = left.items };
        return out;
    }

    // Conditions

    const Conditions = std.ArrayList(Expr);

    fn idsIn(o: *Optimizer, e: Expr) Allocator.Error![]const Id {
        var out: std.ArrayList(Id) = .empty;
        try logical.columnsOf(o.arena, e, &out);
        return out.items;
    }

    /// The rows of `n` for which all conditions are true. None of them may fail.
    fn push(o: *Optimizer, n: *const Node, given: []const Expr) Error!*const Node {
        var conditions: Conditions = .empty;
        for (given) |c| {
            if (isTrue(c)) continue;
            // Null or false
            if (c.kind == .constant) return o.nothing(n);
            for (conditions.items) |before| {
                if (plan.sameExpr(before, c)) break;
            } else try conditions.append(o.arena, c);
        }
        const wanted = conditions.items;
        // Those that stay above
        var above: Conditions = .empty;
        var down: Conditions = .empty;
        var out = n.*;
        switch (out) {
            .filter => |f| {
                var safe: std.ArrayList(arrange.Condition) = .empty;
                try arrange.split(o.arena, f.predicate, &safe, &above);
                for (safe.items) |c| try down.append(o.arena, c.expr);
                try down.appendSlice(o.arena, wanted);
                return rewrite.cheapFirst(o.arena, try o.push(f.input, down.items), above.items);
            },
            .one, .scan, .values, .cte, .limit, .recursive => {
                try above.appendSlice(o.arena, wanted);
                try rewrite.below(o.arena, &out, o, pushNothing);
            },
            .sort => |*s| s.input = try o.push(s.input, wanted),
            .with => |*w| {
                w.plan = try o.push(w.plan, &.{});
                w.input = try o.push(w.input, wanted);
            },
            .project => |*p| {
                for (wanted) |c| {
                    const below = try o.replaced(c, p.items);
                    if (eval.mayFail(below)) try above.append(o.arena, c) else try down.append(o.arena, below);
                }
                p.input = try o.push(p.input, down.items);
            },
            .unnest => |*u| {
                for (wanted) |c| {
                    const ids = try o.idsIn(c);
                    const goes = ids.len > 0 and for (ids) |id| {
                        const is_made = for (u.items) |i| {
                            if (i.column.id == id) break true;
                        } else if (u.ordinal) |number| number.id == id else false;
                        if (is_made) break false;
                    } else true;
                    try (if (goes) &down else &above).append(o.arena, c);
                }
                u.input = try o.push(u.input, down.items);
            },
            .aggregate => |*a| {
                // What decides about a whole group
                var keys: std.ArrayList(Named) = .empty;
                for (a.keys, 0..) |key, i| {
                    if (!isExact(key.column.type)) continue;
                    for (a.sets) |set| {
                        if (std.mem.indexOfScalar(usize, set, i) == null) break;
                    } else if (a.sets.len > 0) try keys.append(o.arena, key);
                }
                for (wanted) |c| {
                    const below = try o.replaced(c, keys.items);
                    const goes = try o.isAbout(c, keys.items) and !eval.mayFail(below);
                    try if (goes) down.append(o.arena, below) else above.append(o.arena, c);
                }
                a.input = try o.push(a.input, down.items);
            },
            .window => |*w| {
                for (wanted) |c| {
                    const ids = try o.idsIn(c);
                    const goes = ids.len > 0 and for (ids) |id| {
                        for (w.calls) |call| {
                            for (call.partition_by) |by| {
                                if (by.kind == .column and by.kind.column.id == id and isExact(by.type)) break;
                            } else break;
                        } else continue;
                        break false;
                    } else true;
                    try (if (goes) &down else &above).append(o.arena, c);
                }
                w.input = try o.push(w.input, down.items);
            },
            .distinct => |*d| {
                for (wanted) |c| {
                    const ids = try o.idsIn(c);
                    const goes = ids.len > 0 and for (ids) |id| {
                        if (d.on.len > 0) {
                            for (d.on) |by| {
                                if (by.kind == .column and by.kind.column.id == id and isExact(by.type)) break;
                            } else break false;
                        } else for (d.columns) |by| {
                            if (by.id == id and isExact(by.type)) break;
                        } else break false;
                    } else true;
                    try (if (goes) &down else &above).append(o.arena, c);
                }
                d.input = try o.push(d.input, down.items);
            },
            .set => |*s| {
                for (wanted) |c| {
                    const goes = (s.op == .@"union" and s.all) or for (try o.idsIn(c)) |id| {
                        for (s.columns) |column| {
                            if (column.id == id and !isExact(column.type)) break;
                        } else continue;
                        break false;
                    } else true;
                    try (if (goes) &down else &above).append(o.arena, c);
                }
                const inputs = try o.arena.dupe(Node.Input, s.inputs);
                for (inputs) |*input| {
                    const items = try o.arena.alloc(Named, s.columns.len);
                    for (items, s.columns, input.columns) |*item, column, from| item.* = .{ .column = column, .expr = columnExpr(from) };
                    const parts = try o.arena.alloc(Expr, down.items.len);
                    for (parts, down.items) |*part, c| part.* = try o.replaced(c, items);
                    input.node = try o.push(input.node, parts);
                }
                s.inputs = inputs;
            },
            .join => return o.pushJoin(n, wanted),
        }
        return rewrite.cheapFirst(o.arena, try o.node(out), above.items);
    }

    fn pushNothing(o: *Optimizer, n: *const Node) Error!*const Node {
        return o.push(n, &.{});
    }

    fn nothing(o: *Optimizer, n: *const Node) Error!*const Node {
        return o.node(.{ .values = .{ .columns = try arrange.columns(o.arena, n), .rows = &.{} } });
    }

    fn pushJoin(o: *Optimizer, n: *const Node, wanted: []const Expr) Error!*const Node {
        var j = n.join;
        const left_ids = try arrange.idsOf(o.arena, j.left);
        const right_ids = try arrange.idsOf(o.arena, j.right);
        var on: std.ArrayList(arrange.Condition) = .empty;
        var late: Conditions = .empty;
        if (j.condition) |c| try arrange.split(o.arena, c, &on, &late);
        // With at most one partner nothing can go wrong
        if (j.kind == .single and try o.isUnique(j.right, on.items, right_ids)) j.kind = .left;
        // A condition that is never true for the nulls of a missing row drops it
        for (wanted) |c| {
            if ((j.kind == .left or j.kind == .full) and neverTrue(c, right_ids)) j.kind = if (j.kind == .left) .inner else .right;
            if ((j.kind == .right or j.kind == .full) and neverTrue(c, left_ids)) j.kind = if (j.kind == .right) .inner else .left;
        }

        var above: Conditions = .empty;
        var left: Conditions = .empty;
        var right: Conditions = .empty;
        var both: Conditions = .empty;
        if (j.kind == .inner or j.kind == .cross) {
            // Those above also give what all branches of an OR have
            for (wanted) |c| try arrange.split(o.arena, c, &on, &late);
        } else for (wanted) |c| {
            const ids = try o.idsIn(c);
            const goes: ?*Conditions = if (ids.len == 0) null else switch (j.kind) {
                .left, .single, .semi, .anti => if (arrange.within(ids, left_ids)) &left else null,
                .right => if (arrange.within(ids, right_ids)) &right else null,
                else => null,
            };
            try (goes orelse &above).append(o.arena, c);
        }
        for (on.items) |c| {
            const goes: ?*Conditions = switch (j.kind) {
                .inner, .cross => if (c.ids.len == 0) &above else if (arrange.within(c.ids, left_ids)) &left else if (arrange.within(c.ids, right_ids)) &right else null,
                .semi => if (c.ids.len == 0) null else if (arrange.within(c.ids, left_ids)) &left else if (arrange.within(c.ids, right_ids)) &right else null,
                .left, .single, .anti => if (c.ids.len > 0 and arrange.within(c.ids, right_ids)) &right else null,
                .right => if (c.ids.len > 0 and arrange.within(c.ids, left_ids)) &left else null,
                .full => null,
            };
            try (goes orelse &both).append(o.arena, c.expr);
            if (goes != null) continue;
            switch (j.kind) {
                .inner, .cross, .semi => {
                    if (try arrange.sideOf(o.arena, c.expr, left_ids)) |e| try left.append(o.arena, e);
                    if (try arrange.sideOf(o.arena, c.expr, right_ids)) |e| try right.append(o.arena, e);
                },
                else => {},
            }
        }
        try both.appendSlice(o.arena, late.items);
        j.condition = try rewrite.conjunction(o.arena, both.items);
        if (j.kind == .cross and j.condition != null) j.kind = .inner;
        for (above.items) |c| if (c.kind == .constant and !isTrue(c)) return o.nothing(n);
        j.left = try o.push(j.left, left.items);
        j.right = try o.push(j.right, right.items);
        return rewrite.cheapFirst(o.arena, try o.node(.{ .join = j }), above.items);
    }

    /// Whether equal values cannot be told apart. `-0.0 = 0.0`, and a month is
    /// equal to 30 days.
    fn isExact(t: logical.DataType) bool {
        return switch (t) {
            .float32, .float64, .interval, .list, .@"struct", .map => false,
            else => true,
        };
    }

    fn isAbout(o: *Optimizer, e: Expr, items: []const Named) Error!bool {
        const ids = try o.idsIn(e);
        return ids.len > 0 and for (ids) |id| {
            for (items) |i| {
                if (i.column.id == id) break;
            } else break false;
        } else true;
    }

    /// `e` with the expressions behind these columns
    fn replaced(o: *Optimizer, e: Expr, items: []const Named) Error!Expr {
        const Replacer = struct {
            arena: Allocator,
            items: []const Named,
            pub fn expr(r: @This(), x: Expr) Error!Expr {
                if (x.kind == .column) return for (r.items) |i| {
                    if (i.column.id == x.kind.column.id) break i.expr;
                } else x;
                return (rewrite.Mapper(@This()){ .arena = r.arena, .context = r }).parts(x);
            }
        };
        const out = try (Replacer{ .arena = o.arena, .items = items }).expr(e);
        return (Folder{ .o = o }).expr(out);
    }

    // What a condition is if all of `ids` are null

    fn isNothing(e: Expr, ids: []const Id) bool {
        return switch (e.kind) {
            .constant => |v| v == .null,
            .column => |c| std.mem.indexOfScalar(Id, ids, c.id) != null,
            .cast => |c| isNothing(c.operand.*, ids),
            .not => |x| isNothing(x.*, ids),
            .call => |c| {
                const strict: std.StaticStringMap(void) = .initComptime(.{ .{"="}, .{"<>"}, .{"<"}, .{"<="}, .{">"}, .{">="}, .{"+"}, .{"-"}, .{"*"}, .{"/"}, .{"like"} });
                if (!strict.has(c.function.name)) return false;
                return for (c.arguments) |a| {
                    if (isNothing(a, ids)) break true;
                } else false;
            },
            .in => |i| isNothing(i.operand.*, ids),
            else => false,
        };
    }

    fn neverTrue(e: Expr, ids: []const Id) bool {
        return switch (e.kind) {
            .constant => !isTrue(e),
            .@"and" => |items| for (items) |x| {
                if (neverTrue(x, ids)) break true;
            } else false,
            .@"or" => |items| for (items) |x| {
                if (!neverTrue(x, ids)) break false;
            } else true,
            .not => |x| switch (x.kind) {
                .is_null => |y| isNothing(y.*, ids),
                else => isNothing(e, ids),
            },
            else => isNothing(e, ids),
        };
    }

    // The order of inner joins

    fn ordered(o: *Optimizer, n: *const Node) Error!*const Node {
        if (n.* == .with) try o.estimator.define(n.with.index, n.with.plan, n.with.columns);
        return o.orderedIn(try arrange.arrange(o.arena, n, &o.estimator) orelse try o.turned(n));
    }

    /// An outer join with its smaller side on the right, where the tables are made
    fn turned(o: *Optimizer, n: *const Node) Error!*const Node {
        if (n.* != .join) return n;
        var j = n.join;
        j.kind = switch (j.kind) {
            .left => .right,
            .right => .left,
            .full => .full,
            else => return n,
        };
        const left = try o.estimator.rows(j.left) orelse return n;
        const right = try o.estimator.rows(j.right) orelse return n;
        // Only a join that keeps the rows of its left side alone has all threads look
        // up rows
        const threads: f64 = @floatFromInt(@max(1, if (o.ctx.whole) |whole| whole.threads else o.ctx.threads));
        const factor: f64 = switch (j.kind) {
            .left => 1 / threads,
            .right => 2 * threads,
            else => 2,
        };
        if (right < left * factor) return n;
        std.mem.swap(*const Node, &j.left, &j.right);
        return o.node(.{ .join = j });
    }

    /// Below a node that is in order already
    fn orderedIn(o: *Optimizer, n: *const Node) Error!*const Node {
        var out = n.*;
        if (arrange.isInner(n)) try rewrite.below(o.arena, &out, o, inOrder) else try rewrite.below(o.arena, &out, o, ordered);
        return o.node(out);
    }

    fn inOrder(o: *Optimizer, n: *const Node) Error!*const Node {
        return if (arrange.isInner(n)) o.orderedIn(n) else o.ordered(n);
    }

    // Columns that nobody reads

    fn needs(o: *Optimizer, columns: []const Column) Error!Needed {
        var out: Needed = try .initEmpty(o.arena, o.next_id);
        for (columns) |c| out.set(c.id);
        return out;
    }

    fn also(o: *Optimizer, needed: *Needed, expressions: []const Expr) Error!void {
        for (expressions) |e| for (try o.idsIn(e)) |id| needed.set(id);
    }

    fn chosen(o: *Optimizer, columns: []const Column, needed: Needed) Error![]const Column {
        var out: std.ArrayList(Column) = .empty;
        for (columns) |c| if (needed.isSet(c.id)) try out.append(o.arena, c);
        return out.items;
    }

    /// Tells a scan what the filters right above it ask, so that it can leave out
    /// what no row of can meet.
    fn told(o: *Optimizer, n: *const Node, condition: Expr) Error!*const Node {
        var out = n.*;
        switch (out) {
            .filter => |*f| f.input = try o.told(f.input, condition),
            .scan => |*s| s.conditions = try std.mem.concat(o.arena, Expr, &.{ s.conditions, &.{condition} }),
            else => return n,
        }
        return o.node(out);
    }

    /// The columns of the result may be more than `given`.
    fn pruned(o: *Optimizer, n: *const Node, given: Needed) Error!*const Node {
        var needed = try given.clone(o.arena);
        var out = n.*;
        switch (out) {
            .one, .cte => return n,
            .scan => |*s| {
                var columns: std.ArrayList(Column) = .empty;
                var positions: std.ArrayList(usize) = .empty;
                for (s.columns, s.positions) |c, p| if (needed.isSet(c.id)) {
                    try columns.append(o.arena, c);
                    try positions.append(o.arena, p);
                };
                s.columns = columns.items;
                s.positions = positions.items;
            },
            .values => |*v| {
                const rows = try o.arena.alloc([]const Expr, v.rows.len);
                for (rows, v.rows) |*row, from| {
                    var kept: Conditions = .empty;
                    for (v.columns, from) |c, e| if (needed.isSet(c.id)) try kept.append(o.arena, e);
                    row.* = kept.items;
                }
                v.columns = try o.chosen(v.columns, needed);
                v.rows = rows;
            },
            .filter => |*f| {
                try o.also(&needed, &.{f.predicate});
                f.input = try o.told(try o.pruned(f.input, needed), f.predicate);
            },
            .project => |*p| {
                var items: std.ArrayList(Named) = .empty;
                var reads = try o.needs(&.{});
                for (p.items) |i| if (needed.isSet(i.column.id)) {
                    try items.append(o.arena, i);
                    try o.also(&reads, &.{i.expr});
                };
                p.items = items.items;
                p.input = try o.pruned(p.input, reads);
            },
            .unnest => |*u| u.input = try o.pruned(u.input, try o.under(&out, needed)),
            .aggregate => |*a| {
                var calls: std.ArrayList(logical.Aggregate) = .empty;
                for (a.calls) |c| if (needed.isSet(c.column.id)) try calls.append(o.arena, c);
                a.calls = calls.items;
                a.input = try o.pruned(a.input, try o.under(&out, .{ .bit_length = 0 }));
            },
            .window => |*w| {
                var calls: std.ArrayList(logical.WindowCall) = .empty;
                for (w.calls) |c| if (needed.isSet(c.column.id)) try calls.append(o.arena, c);
                if (calls.items.len == 0) return o.pruned(w.input, needed);
                w.calls = calls.items;
                w.input = try o.pruned(w.input, try o.under(&out, needed));
            },
            .sort, .distinct => {
                needed = try o.under(&out, needed);
                switch (out) {
                    .distinct => |*d| {
                        if (d.on.len == 0) for (d.columns) |c| needed.set(c.id);
                        d.input = try o.pruned(d.input, needed);
                    },
                    .sort => |*s| s.input = try o.pruned(s.input, needed),
                    else => unreachable,
                }
            },
            .limit => |*l| l.input = try o.pruned(l.input, needed),
            .join => |*j| {
                const right = try arrange.columns(o.arena, j.right);
                if (j.kind == .left and (try o.chosen(right, needed)).len == 0) {
                    var on: std.ArrayList(arrange.Condition) = .empty;
                    var late: Conditions = .empty;
                    if (j.condition) |c| try arrange.split(o.arena, c, &on, &late);
                    if (late.items.len == 0 and try o.isUnique(j.right, on.items, try arrange.idsOf(o.arena, j.right))) return o.pruned(j.left, needed);
                }
                if (j.kind != .semi and j.kind != .anti) j.needed = try o.chosen(try arrange.columns(o.arena, n), needed);
                if (j.condition) |c| try o.also(&needed, &.{c});
                j.left = try o.pruned(j.left, needed);
                j.right = try o.pruned(j.right, needed);
            },
            .set => |*s| {
                const all = !(s.op == .@"union" and s.all);
                const inputs = try o.arena.alloc(Node.Input, s.inputs.len);
                for (inputs, s.inputs) |*input, from| {
                    var columns: std.ArrayList(Column) = .empty;
                    for (from.columns, s.columns) |c, to| if (all or needed.isSet(to.id)) try columns.append(o.arena, c);
                    input.* = .{ .columns = columns.items, .node = try o.pruned(from.node, try o.needs(columns.items)) };
                }
                if (!all) s.columns = try o.chosen(s.columns, needed);
                s.inputs = inputs;
            },
            .with => |*w| {
                w.plan = try o.pruned(w.plan, try o.needs(w.columns));
                w.input = try o.pruned(w.input, needed);
            },
            .recursive => |*r| {
                r.first.node = try o.pruned(r.first.node, try o.needs(r.first.columns));
                r.step.node = try o.pruned(r.step.node, try o.needs(r.step.columns));
            },
        }
        return o.node(out);
    }

    /// `needed` and what the expressions of the node read
    fn under(o: *Optimizer, n: *const Node, needed: Needed) Error!Needed {
        const Reader = struct {
            o: *Optimizer,
            needed: *Needed,
            pub fn expr(r: @This(), e: Expr) Error!Expr {
                try r.o.also(r.needed, &.{e});
                return e;
            }
        };
        var out = if (needed.bit_length == 0) try o.needs(&.{}) else try needed.clone(o.arena);
        _ = try (rewrite.Mapper(Reader){ .arena = o.arena, .context = .{ .o = o, .needed = &out } }).own(n);
        return out;
    }

    /// Whether at most one row of `right` can meet these conditions for given
    /// values of the other side
    fn isUnique(o: *Optimizer, right: *const Node, on: []const arrange.Condition, right_ids: []const Id) Error!bool {
        var ids: std.ArrayList(Id) = .empty;
        for (on) |c| {
            const sides = arrange.equality(c.expr) orelse continue;
            for ([_]*const Expr{ sides.left, sides.right }, [_]*const Expr{ sides.right, sides.left }) |mine, other| {
                if (mine.kind != .column or std.mem.indexOfScalar(Id, right_ids, mine.kind.column.id) == null) continue;
                const reads = try o.idsIn(other.*);
                for (reads) |id| {
                    if (std.mem.indexOfScalar(Id, right_ids, id) != null) break;
                } else try ids.append(o.arena, mine.kind.column.id);
            }
        }
        return o.isKey(right, ids.items);
    }

    /// Whether no two rows have the same values in all of these columns
    fn isKey(o: *Optimizer, n: *const Node, ids: []const Id) Error!bool {
        const has = struct {
            fn all(columns: []const Column, among: []const Id) bool {
                return for (columns) |c| {
                    if (std.mem.indexOfScalar(Id, among, c.id) == null) break false;
                } else true;
            }
        }.all;
        return switch (n.*) {
            .one => true,
            .values => |v| v.rows.len < 2,
            .aggregate => |a| a.sets.len == 1 and for (a.sets[0]) |i| {
                if (std.mem.indexOfScalar(Id, ids, a.keys[i].column.id) == null) break false;
            } else true,
            .distinct => |d| (d.on.len == 0 and has(d.columns, ids)) or try o.isKey(d.input, ids),
            .set => |s| !(s.op == .@"union" and s.all) and !s.all and has(s.columns, ids),
            .limit => |l| (l.limit != null and l.limit.? <= 1) or try o.isKey(l.input, ids),
            inline .filter, .sort, .window, .with => |x| o.isKey(x.input, ids),
            .project => |p| {
                var inner: std.ArrayList(Id) = .empty;
                for (p.items) |i| if (i.expr.kind == .column and std.mem.indexOfScalar(Id, ids, i.column.id) != null) try inner.append(o.arena, i.expr.kind.column.id);
                return o.isKey(p.input, inner.items);
            },
            .join => |j| (j.kind == .semi or j.kind == .anti) and try o.isKey(j.left, ids),
            .scan, .cte, .recursive, .unnest => false,
        };
    }

    // Keys of joins that are asked where the other side is read

    /// `given` is about columns of `n`. Rows that do not pass are of no use above.
    fn sieved(o: *Optimizer, n: *const Node, given: []const Node.Sieve) Error!*const Node {
        var out = n.*;
        switch (out) {
            .scan => |*s| s.sieves = asked(given),
            .filter => |*f| if (f.input.* == .scan and !rewrite.searchesText(f.predicate)) {
                f.sieves = asked(given);
            } else {
                f.input = try o.sieved(f.input, given);
            },
            .sort => |*s| s.input = try o.sieved(s.input, given),
            .distinct => |*d| d.input = try o.sieved(d.input, if (d.on.len == 0) given else &.{}),
            .project => |*p| p.input = try o.sieved(p.input, try o.renamed(given, p.items)),
            .aggregate => |*a| {
                var keys: std.ArrayList(Named) = .empty;
                for (a.keys, 0..) |key, i| {
                    for (a.sets) |set| {
                        if (std.mem.indexOfScalar(usize, set, i) == null) break;
                    } else if (a.sets.len > 0) try keys.append(o.arena, key);
                }
                const input = try o.sieved(a.input, try o.renamed(given, keys.items));
                a.input = input;
                if (input.* == .scan and asksForEnds(a.*)) {
                    var scan = input.scan;
                    scan.only_ends = scan.conditions.len == 0 and scan.sieves.len == 0;
                    a.input = try o.node(.{ .scan = scan });
                }
            },
            .with => |*w| {
                w.plan = try o.sieved(w.plan, &.{});
                w.input = try o.sieved(w.input, given);
            },
            .join => |*j| {
                const left_ids = try arrange.idsOf(o.arena, j.left);
                const right_ids = try arrange.idsOf(o.arena, j.right);
                var left: std.ArrayList(Node.Sieve) = .empty;
                var right: std.ArrayList(Node.Sieve) = .empty;
                for (given) |s| {
                    // A column of semi and anti joins is always of the left side
                    const in_left = std.mem.indexOfScalar(Id, left_ids, s.column.id) != null;
                    switch (j.kind) {
                        .inner, .cross => try (if (in_left) &left else &right).append(o.arena, s),
                        .left, .single, .semi, .anti => if (in_left) try left.append(o.arena, s),
                        .right => if (!in_left) try right.append(o.arena, s),
                        .full => {},
                    }
                }
                var own: std.ArrayList(Node.Sieve) = .empty;
                const condition: Expr = j.condition orelse plan.logical.Expr{ .type = .boolean, .span = .{ .start = 0, .end = 0 }, .kind = .{ .constant = .{ .boolean = true } } };
                if (j.kind == .inner or j.kind == .semi or j.kind == .right) for (if (condition.kind == .@"and") condition.kind.@"and" else &[_]Expr{condition}) |c| {
                    const sides = arrange.equality(c) orelse continue;
                    if (!arrange.isKey(sides, left_ids, right_ids)) continue;
                    const key = if (arrange.about(sides.left.*, left_ids)) sides.left else sides.right;
                    if (key.kind != .column or !Sieve.takes(key.type)) continue;
                    for (own.items) |s| {
                        if (s.column.id == key.kind.column.id) break;
                    } else {
                        const keys = try o.arena.create(Sieve);
                        keys.* = .{};
                        try own.append(o.arena, .{ .column = key.kind.column, .passes_null = sides.null_equal, .keys = keys });
                    }
                };
                try left.appendSlice(o.arena, own.items);
                j.left = try o.sieved(j.left, left.items);
                j.right = try o.sieved(j.right, right.items);
                var used: std.ArrayList(Node.Sieve) = .empty;
                for (own.items) |s| if (sieveOf(s).is_asked) try used.append(o.arena, s);
                j.sieves = used.items;
            },
            else => try rewrite.below(o.arena, &out, o, sievedFromHere),
        }
        return o.node(out);
    }

    fn sieveOf(s: Node.Sieve) *Sieve {
        return @ptrCast(@alignCast(s.keys));
    }

    fn asked(given: []const Node.Sieve) []const Node.Sieve {
        for (given) |s| sieveOf(s).is_asked = true;
        return given;
    }

    /// Whether it is MIN and MAX of columns, over all rows
    fn asksForEnds(a: @FieldType(Node, "aggregate")) bool {
        if (a.keys.len > 0 or a.sets.len != 1 or a.calls.len == 0) return false;
        return for (a.calls) |c| {
            if (!std.mem.eql(u8, c.function.name, "min") and !std.mem.eql(u8, c.function.name, "max")) break false;
            if (c.filter != null or c.arguments.len != 1 or c.arguments[0].kind != .column) break false;
        } else true;
    }

    fn sievedFromHere(o: *Optimizer, n: *const Node) Error!*const Node {
        return o.sieved(n, &.{});
    }

    /// What it says of the columns that the items only pass on
    fn renamed(o: *Optimizer, given: []const Node.Sieve, items: []const Named) Error![]const Node.Sieve {
        var out: std.ArrayList(Node.Sieve) = .empty;
        for (given) |s| for (items) |i| {
            if (i.column.id != s.column.id or i.expr.kind != .column) continue;
            try out.append(o.arena, .{ .column = i.expr.kind.column, .passes_null = s.passes_null, .keys = s.keys });
            break;
        };
        return out.items;
    }

    // Expressions that are there twice

    const Seen = struct { expr: Expr, size: usize, count: usize = 1, always: bool };

    const Finder = struct {
        o: *Optimizer,
        list: std.ArrayList(Seen) = .empty,
        /// Whether what comes next is computed for every row
        always: bool = true,

        fn all(f: *Finder, items: []const Expr) Error!usize {
            var size: usize = 0;
            for (items) |i| size += try f.look(i);
            return size;
        }

        /// How many parts it has
        fn look(f: *Finder, e: Expr) Error!usize {
            const before = f.always;
            defer f.always = before;
            const size = 1 + switch (e.kind) {
                .constant, .column, .subquery => return 1,
                .cast => |c| try f.look(c.operand.*),
                .call => |c| blk: {
                    if (std.mem.eql(u8, c.function.name, "coalesce")) f.always = false;
                    break :blk try f.all(c.arguments);
                },
                .@"and", .@"or" => |items| blk: {
                    const one = try f.look(items[0]);
                    f.always = false;
                    break :blk one + try f.all(items[1..]);
                },
                .@"struct", .list => |items| try f.all(items),
                .not, .is_null => |x| try f.look(x.*),
                .distinct => |d| try f.look(d.left.*) + try f.look(d.right.*),
                .in => |i| try f.look(i.operand.*) + try f.all(i.items),
                .case => |c| blk: {
                    var n = try f.look(c.branches[0].when);
                    f.always = false;
                    for (c.branches, 0..) |b, i| {
                        if (i > 0) n += try f.look(b.when);
                        n += try f.look(b.then);
                    }
                    break :blk n + try f.look(c.otherwise.*);
                },
                .map => |pairs| blk: {
                    var n: usize = 0;
                    for (pairs) |p| n += try f.look(p.key) + try f.look(p.value);
                    break :blk n;
                },
                .field => |x| return 1 + try f.look(x.operand.*),
                // The body has columns that are nowhere else
                .each => |x| 1 + try f.look(x.list.*),
            };
            if (size == 1) return 1;
            for (f.list.items) |*s| if (s.size == size and plan.sameExpr(s.expr, e)) {
                s.count += 1;
                s.always = s.always or before;
                return size;
            };
            // Enough is enough: the list is searched for each part
            if (f.list.items.len < 1000) try f.list.append(f.o.arena, .{ .expr = e, .size = size, .always = before });
            return size;
        }
    };

    /// The largest one that is worth a column of its own
    fn repeated(o: *Optimizer, n: *const Node) Error!?Expr {
        var f: Finder = .{ .o = o };
        switch (n.*) {
            .project => |p| for (p.items) |i| {
                _ = try f.look(i.expr);
            },
            .aggregate => |a| {
                for (a.keys) |k| _ = try f.look(k.expr);
                for (a.calls) |c| {
                    // Others are left out before they are computed
                    f.always = c.filter == null;
                    _ = try f.all(c.arguments);
                    f.always = false;
                    for (c.order_by) |by| _ = try f.look(by.expr);
                    if (c.filter) |x| _ = try f.look(x);
                }
            },
            else => unreachable,
        }
        var best: ?Seen = null;
        for (f.list.items) |s| {
            if (s.count > 1 and s.always and (best == null or s.size > best.?.size)) best = s;
        }
        return if (best) |b| b.expr else null;
    }

    const Swapper = struct {
        arena: Allocator,
        from: Expr,
        to: Expr,
        pub fn expr(s: Swapper, e: Expr) Error!Expr {
            if (plan.sameExpr(e, s.from)) return s.to;
            return (rewrite.Mapper(Swapper){ .arena = s.arena, .context = s }).parts(e);
        }
    };

    fn shared(o: *Optimizer, n: *const Node) Error!*const Node {
        var out = n.*;
        switch (out) {
            .project, .aggregate => {
                var items: std.ArrayList(Named) = .empty;
                while (try o.repeated(&out)) |e| {
                    const column: Column = .{ .id = o.next_id, .name = "shared", .type = e.type, .nullable = e.nullable };
                    o.next_id += 1;
                    try items.append(o.arena, .{ .column = column, .expr = e });
                    out = try (rewrite.Mapper(Swapper){ .arena = o.arena, .context = .{ .arena = o.arena, .from = e, .to = columnExpr(column) } }).own(&out);
                }
                if (items.items.len > 0) switch (out) {
                    inline .project, .aggregate => |*x| {
                        // And the columns that are read besides
                        const reads = try o.under(&out, .{ .bit_length = 0 });
                        for (try arrange.columns(o.arena, x.input)) |c| if (reads.isSet(c.id)) try items.append(o.arena, .{ .column = c, .expr = columnExpr(c) });
                        x.input = try o.node(.{ .project = .{ .input = x.input, .items = items.items } });
                    },
                    else => unreachable,
                };
            },
            else => {},
        }
        try rewrite.below(o.arena, &out, o, shared);
        return o.node(out);
    }
};

// `plans.txt` holds what we made of each query when it was last read by a
// person.
test "what becomes of plans" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memory: plan.Memory = .init(arena);
    try memory.run("create table t (a int not null, b varchar, c decimal(9,2)); create table u (a int, d date)");
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.tokenizeScalar(u8, @embedFile("plans.sql"), '\n');
    while (lines.next()) |line| {
        try out.writer.print("{s}\n", .{line});
        if (std.mem.startsWith(u8, line, "--")) continue;
        const parsed = try @import("sql").parse(arena, line);
        try testing.expectEqual(0, parsed.errors.len);
        var ctx: Context = .init(testing.allocator);
        defer ctx.deinit();
        const p = (try plan.bind(arena, memory.catalog(), parsed.statements[0].kind.query, .{})).plan;
        try plan.explain(&out.writer, try optimize(&ctx, arena, p));
        try out.writer.writeByte('\n');
    }
    try testing.expectEqualStrings(@embedFile("plans.txt"), out.written());
}

test "the order of joins follows from the sizes of the tables" {
    const testing = std.testing;
    const Sized = struct {
        memory: *const plan.Memory,

        fn table(context: *const anyopaque, arena: Allocator, path: []const []const u8, version: ?i64) plan.catalog.Error!?plan.Table {
            const self: *const @This() = @ptrCast(@alignCast(context));
            const from = self.memory.catalog();
            var out = try from.vtable.table(from.context, arena, path, version) orelse return null;
            const rows: u64 = switch (out.name[0]) {
                'b' => 1_000_000,
                'm' => 1000,
                's' => 10,
                else => return out,
            };
            const ranges = try arena.alloc(@import("estimate.zig").Statistics.Range, out.columns.len);
            for (ranges, 0..) |*range, i| range.* = .{ .low = .{ .int = 1 }, .high = .{ .int = if (i == 0) rows else 10 } };
            const statistics = try arena.create(@import("estimate.zig").Statistics);
            statistics.* = .{ .rows = rows, .columns = ranges };
            const source = try arena.create(operators.Source);
            source.* = .{ .context = undefined, .open = undefined, .statistics = statistics };
            out.source = source;
            return out;
        }

        fn names(_: *const anyopaque, _: Allocator) plan.catalog.Error![]const []const u8 {
            return &.{};
        }
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memory: plan.Memory = .init(arena);
    try memory.run("create table big (k int, m int); create table mid (m int, s int); create table small (s int, v int); create table odd (k int)");
    const sized: Sized = .{ .memory = &memory };
    const catalog: plan.Catalog = .{ .context = &sized, .vtable = &.{ .table = Sized.table, .names = Sized.names } };
    for ([_][2][]const u8{
        // The small ones first, and never the big one into a table
        .{ "select count(*) from small, mid, big where small.s = mid.s and mid.m = big.m and small.v = 3", "big(mid small)" },
        .{ "select count(*) from small join big on small.s = big.m", "big small" },
        .{ "select count(*) from small left join big on small.s = big.m", "big small" },
        .{ "select count(*) from big left join small on small.s = big.m", "big small" },
        // Nobody knows how large it is
        .{ "select count(*) from odd join mid on odd.k = mid.m join big on big.m = mid.m", "(odd mid) big" },
    }) |case| {
        const parsed = try @import("sql").parse(arena, case[0]);
        var ctx: Context = .init(testing.allocator);
        defer ctx.deinit();
        const p = try optimize(&ctx, arena, (try plan.bind(arena, catalog, parsed.statements[0].kind.query, .{})).plan);
        var out: std.Io.Writer.Allocating = .init(arena);
        try shape(&out.writer, p.root, false);
        try testing.expectEqualStrings(case[1], out.written());
    }
}

/// The tables of a plan, with brackets around joins below others
fn shape(out: *std.Io.Writer, n: *const Node, is_below: bool) std.Io.Writer.Error!void {
    switch (n.*) {
        .scan => |s| try out.writeAll(s.table),
        .join => |j| {
            if (is_below) try out.writeByte('(');
            try shape(out, j.left, true);
            if (j.right.* != .join) try out.writeByte(' ');
            try shape(out, j.right, true);
            if (is_below) try out.writeByte(')');
        },
        inline .project, .aggregate, .filter => |x| try shape(out, x.input, is_below),
        else => unreachable,
    }
}
