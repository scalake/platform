//! Finds out what the names in a query mean and which types come out.

const std = @import("std");
const sql = @import("sql");
const types = @import("types");
const catalog = @import("catalog.zig");
const coerce = @import("coerce.zig");
const functions = @import("functions.zig");
const macros = @import("macros.zig");
const logical = @import("logical.zig");
const ast = sql.ast;
const Allocator = std.mem.Allocator;
const Column = logical.Column;
const DataType = types.DataType;
const Expr = logical.Expr;
const Id = logical.Id;
const Named = logical.Named;
const Node = logical.Node;
const Order = logical.Order;
const Span = sql.Span;

pub const Options = struct {
    /// In which text without an offset is read as an instant
    zone: types.Zone = .utc,
    /// The view that the query is for, which it cannot read
    view: ?[]const u8 = null,
};

pub const Result = union(enum) { plan: logical.Plan, fault: sql.Error };

/// The plan points into `query`, which must live as long.
pub fn bind(arena: Allocator, tables: catalog.Catalog, query: *const ast.Query, options: Options) catalog.Error!Result {
    var b: Binder = .{ .arena = arena, .tables = tables, .options = options };
    if (options.view) |name| try b.views.append(arena, name);
    const bound = b.bindQuery(query) catch |err| switch (err) {
        error.Refused => return .{ .fault = b.fault.? },
        else => |e| return e,
    };
    for (bound.columns) |c| try b.use(c.id);
    for (b.scans.items) |node| {
        var columns: std.ArrayList(Column) = .empty;
        var positions: std.ArrayList(usize) = .empty;
        for (node.scan.columns, node.scan.positions) |c, position| if (b.used.contains(c.id)) {
            try columns.append(arena, c);
            try positions.append(arena, position);
        };
        node.scan.columns = columns.items;
        node.scan.positions = positions.items;
    }
    return .{ .plan = .{ .root = bound.node, .columns = bound.columns, .next_id = b.next_id + 1, .next_cte = b.next_cte } };
}

/// Each level takes stack
const max_views = 32;

/// A copy of a part of a query that is all at one place
fn placed(arena: Allocator, part: anytype, span: Span) Allocator.Error!@TypeOf(part) {
    const T = @TypeOf(part);
    if (T == Span) return span;
    switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var out: T = undefined;
            inline for (info.fields) |field| @field(out, field.name) = try placed(arena, @field(part, field.name), span);
            return out;
        },
        .@"union" => switch (part) {
            inline else => |value, tag| return @unionInit(T, @tagName(tag), try placed(arena, value, span)),
        },
        .optional => return if (part) |value| try placed(arena, value, span) else null,
        .pointer => |info| {
            if (info.child == u8) return part;
            if (info.size == .one) {
                const out = try arena.create(info.child);
                out.* = try placed(arena, part.*, span);
                return out;
            }
            const out = try arena.alloc(info.child, part.len);
            for (out, part) |*to, from| to.* = try placed(arena, from, span);
            return out;
        },
        else => return part,
    }
}

/// Refused: `fault` says why.
const Error = error{Refused} || catalog.Error;

const Bound = struct {
    node: *const Node,
    columns: []const Column,
    /// The literal that a column is, as in `SELECT NULL`: such a column takes
    /// the type of what it is united with
    literals: []const ?Expr,
};

/// A column that can be named
const Item = struct {
    /// The alias, or the path of the table
    table: []const []const u8,
    column: Column,
    /// Joined with USING: found only as `table.column`
    hidden: bool = false,
};

const Scope = struct {
    parent: ?*Scope,
    depth: usize,
    items: []const Item,

    fn has(s: *const Scope, id: Id) bool {
        for (s.items) |item| if (item.column.id == id) return true;
        return false;
    }
};

/// Where an expression stands
const Clause = enum {
    where,
    on,
    group,
    values,
    limit,
    select,
    having,
    qualify,
    order,

    fn text(c: Clause) []const u8 {
        return switch (c) {
            .where => "WHERE",
            .on => "ON",
            .group => "GROUP BY",
            .values => "VALUES",
            .limit => "LIMIT",
            .select => "SELECT",
            .having => "HAVING",
            .qualify => "QUALIFY",
            .order => "ORDER BY",
        };
    }
};

/// What the expressions of a SELECT need computed before them
const Capture = struct {
    aggregates: std.ArrayList(logical.Aggregate) = .empty,
    /// Known from HAVING on
    groups: []const Named = &.{},
    windows: std.ArrayList(logical.WindowCall) = .empty,
    /// The lists of UNNEST, with the columns of their elements
    unnests: std.ArrayList(Named) = .empty,
    aliases: std.ArrayList(Named) = .empty,
    named_windows: []const ast.Select.NamedWindow = &.{},

    fn isAggregate(c: *const Capture, id: Id) bool {
        for (c.aggregates.items) |a| if (a.column.id == id) return true;
        return false;
    }
    fn isWindow(c: *const Capture, id: Id) bool {
        for (c.windows.items) |w| if (w.column.id == id) return true;
        return false;
    }
    fn hasUnnest(c: *const Capture, arena: Allocator, e: Expr) Allocator.Error!bool {
        if (c.unnests.items.len == 0) return false;
        var ids: std.ArrayList(Id) = .empty;
        try logical.columnsOf(arena, e, &ids);
        for (c.unnests.items) |u| if (std.mem.indexOfScalar(Id, ids.items, u.column.id) != null) return true;
        return false;
    }
};

const Cte = struct {
    name: []const u8,
    index: usize,
    /// Null while it is being bound
    bound: ?Bound,
    used: bool = false,
};

const Frame = struct { depth: usize, outer: std.ArrayList(Id) = .empty };

/// For which of its columns an expression with COLUMNS is being bound
const Choice = struct {
    index: usize = 0,
    /// Null if there was no COLUMNS
    count: ?usize = null,
    name: []const u8 = "",
    pattern: ?[]const u8 = null,
};

/// Its arguments, which are named a, b and c
const BoundMacro = struct { arguments: []const Expr, span: Span };

const Binder = struct {
    arena: Allocator,
    tables: catalog.Catalog,
    options: Options,
    fault: ?sql.Error = null,
    next_id: Id = 0,
    next_cte: usize = 0,
    used: std.AutoHashMapUnmanaged(Id, void) = .empty,
    scans: std.ArrayList(*Node) = .empty,
    ctes: std.ArrayList(Cte) = .empty,
    /// Those that are being bound, each within the one before
    views: std.ArrayList([]const u8) = .empty,
    /// Subqueries around the current place
    frames: std.ArrayList(*Frame) = .empty,
    scope: ?*Scope = null,
    clause: Clause = .select,
    capture: ?*Capture = null,
    /// The function of `macros.zig` that is being bound
    macro: ?*const BoundMacro = null,
    /// Where COLUMNS can stand
    choice: ?*Choice = null,
    /// Within TRY: whether a value turned out to be impossible
    trying: ?*bool = null,
    /// Within the arguments of an aggregate, a window function or UNNEST, or in a LAMBDA
    inside: enum { none, aggregate, window, unnest, lambda } = .none,

    fn fail(b: *Binder, span: Span, comptime format: []const u8, args: anytype) Error {
        b.fault = .{ .span = if (b.macro) |m| m.span else span, .message = try std.fmt.allocPrint(b.arena, format, args) };
        return error.Refused;
    }

    fn new(b: *Binder, value: anytype) Allocator.Error!*const @TypeOf(value) {
        const pointer = try b.arena.create(@TypeOf(value));
        pointer.* = value;
        return pointer;
    }

    fn node(b: *Binder, value: Node) Allocator.Error!*const Node {
        return b.new(value);
    }

    fn id(b: *Binder) Id {
        b.next_id += 1;
        return b.next_id;
    }

    fn use(b: *Binder, column: Id) Allocator.Error!void {
        try b.used.put(b.arena, column, {});
    }

    fn typeName(b: *Binder, t: DataType) Allocator.Error![]const u8 {
        var out: std.Io.Writer.Allocating = .init(b.arena);
        coerce.write(&out.writer, t) catch return error.OutOfMemory;
        return out.written();
    }

    /// Of an expression, for messages
    fn describe(b: *Binder, e: Expr) Allocator.Error![]const u8 {
        return if (e.is_literal and e.isNull()) "NULL" else b.typeName(e.type);
    }

    // Names

    fn same(x: []const u8, y: []const u8) bool {
        return std.ascii.eqlIgnoreCase(x, y);
    }

    /// The closest of `candidates`, as the end of a message
    fn hint(b: *Binder, name: []const u8, candidates: []const []const u8) Allocator.Error![]const u8 {
        var least: usize = @max(2, name.len / 3 + 1);
        var best: ?[]const u8 = null;
        for (candidates) |c| {
            const d = distance(name, c);
            if (d < least) {
                least = d;
                best = c;
            }
        }
        return if (best) |c| std.fmt.allocPrint(b.arena, ". Did you mean {s}?", .{c}) else "";
    }

    fn pathText(b: *Binder, path: ast.Path) Allocator.Error![]const u8 {
        const parts = try b.arena.alloc([]const u8, path.len);
        for (parts, path) |*part, n| part.* = n.text;
        return std.mem.join(b.arena, ".", parts);
    }

    fn matchesTable(item: Item, path: ast.Path) bool {
        if (path.len > item.table.len) return false;
        for (item.table[item.table.len - path.len ..], path) |x, y| if (!same(x, y.text)) return false;
        return true;
    }

    fn columnExpr(b: *Binder, c: Column, span: Span) Allocator.Error!Expr {
        try b.use(c.id);
        return .{ .type = c.type, .nullable = c.nullable, .span = span, .kind = .{ .column = c } };
    }

    fn pathSpan(path: ast.Path) Span {
        return path[0].span.to(path[path.len - 1].span);
    }

    /// `a`, `t.a`, `s.t.a`, and fields of a struct behind any of them
    fn bindColumn(b: *Binder, path: ast.Path) Error!Expr {
        const span = pathSpan(path);
        var scope = b.scope;
        while (scope) |s| : (scope = s.parent) {
            var qualifiers = path.len;
            while (qualifiers > 0) {
                qualifiers -= 1;
                var found: ?Column = null;
                for (s.items) |item| {
                    if (!same(item.column.name, path[qualifiers].text)) continue;
                    if (if (qualifiers == 0) item.hidden else !matchesTable(item, path[0..qualifiers])) continue;
                    if (found != null) return b.ambiguous(s, path[qualifiers], span);
                    found = item.column;
                }
                const c = found orelse continue;
                if (path.len == 1 and s == b.scope and try b.isAliasInstead(c)) break;
                for (b.frames.items) |f| if (s.depth < f.depth and std.mem.indexOfScalar(Id, f.outer.items, c.id) == null) {
                    try f.outer.append(b.arena, c.id);
                };
                var e = try b.columnExpr(c, span);
                for (path[qualifiers + 1 ..]) |field_name| e = try b.bindField(e, field_name);
                return e;
            }
        }
        if (b.macro) |m| if (path.len == 1 and path[0].text.len == 1 and path[0].text[0] -% 'a' < m.arguments.len) return m.arguments[path[0].text[0] - 'a'];
        // After the columns, so that an alias never hides one
        if (path.len == 1) {
            if (b.capture) |capture| for (capture.aliases.items) |a| {
                if (!same(a.column.name, path[0].text)) continue;
                switch (b.clause) {
                    .group, .having, .qualify, .order => {
                        var e = a.expr;
                        if ((b.clause != .order or b.inside != .none) and try capture.hasUnnest(b.arena, e)) {
                            return b.fail(span, "{s} is made by UNNEST, which {s} cannot use. Put UNNEST in FROM", .{ path[0].text, if (b.clause == .order) "an aggregate or window function" else b.clause.text() });
                        }
                        const has_window = uses(e, capture, .windows);
                        if (has_window and b.clause == .having) return b.fail(span, "{s} is a window function, which cannot stand in HAVING. QUALIFY is for conditions on them", .{path[0].text});
                        if (b.inside != .none and has_window or b.inside == .aggregate and uses(e, capture, .any)) {
                            return b.fail(span, "{s} is an aggregate or window function, which cannot stand within another one", .{path[0].text});
                        }
                        e.span = span;
                        return e;
                    },
                    else => {},
                }
            };
            for ([_][]const u8{ "current_date", "current_timestamp" }, [_]*const functions.Function{ functions.get("current_date"), functions.get("now") }) |name, f| {
                if (same(name, path[0].text)) return b.bindCall(f, span, &.{}, f.result.type, false);
            }
        }
        return b.unknownColumn(path);
    }

    /// In HAVING a column that no group has would be an error. If the result has
    /// a column of that name, that one is meant.
    fn isAliasInstead(b: *Binder, c: Column) Error!bool {
        if (b.clause != .having or b.inside != .none) return false;
        const capture = b.capture orelse return false;
        const is_alias = for (capture.aliases.items) |a| {
            if (same(a.column.name, c.name)) break true;
        } else false;
        if (!is_alias) return false;
        var grouped: std.ArrayList(Id) = .empty;
        for (capture.groups) |k| try logical.columnsOf(b.arena, k.expr, &grouped);
        return std.mem.indexOfScalar(Id, grouped.items, c.id) == null;
    }

    fn ambiguous(b: *Binder, s: *const Scope, name: ast.Name, span: Span) Error {
        var list: std.ArrayList(u8) = .empty;
        for (s.items) |item| {
            if (item.hidden or !same(item.column.name, name.text)) continue;
            if (list.items.len > 0) try list.appendSlice(b.arena, " or ");
            if (item.table.len > 0) try list.print(b.arena, "{s}.", .{item.table[item.table.len - 1]});
            try list.appendSlice(b.arena, item.column.name);
        }
        return b.fail(span, "{s} is in more than one table. Write {s}", .{ name.text, list.items });
    }

    fn unknownColumn(b: *Binder, path: ast.Path) Error {
        const last = path[path.len - 1];
        const s = b.scope orelse return b.fail(pathSpan(path), "there is no column {s} here", .{last.text});
        if (path.len > 1) {
            const is_table = for (s.items) |item| {
                if (matchesTable(item, path[0 .. path.len - 1])) break true;
            } else false;
            if (!is_table) {
                var tables: std.ArrayList([]const u8) = .empty;
                for (s.items) |item| if (item.table.len > 0) try tables.append(b.arena, item.table[item.table.len - 1]);
                return b.fail(pathSpan(path[0 .. path.len - 1]), "there is no table {s} in FROM{s}", .{ try b.pathText(path[0 .. path.len - 1]), try b.hint(path[path.len - 2].text, tables.items) });
            }
        }
        if (path.len == 1) if (b.capture) |capture| for (capture.aliases.items) |a| if (same(a.column.name, last.text)) {
            return b.fail(last.span, "{s} is a name of the result, which {s} cannot use yet. Repeat its expression", .{ last.text, b.clause.text() });
        };
        var names: std.ArrayList([]const u8) = .empty;
        var scope: ?*const Scope = s;
        while (scope) |one| : (scope = one.parent) for (one.items) |item| {
            if (path.len > 1 and !matchesTable(item, path[0 .. path.len - 1])) continue;
            try names.append(b.arena, item.column.name);
        };
        return b.fail(pathSpan(path), "there is no column {s}{s}", .{ try b.pathText(path), try b.hint(last.text, names.items) });
    }

    fn bindField(b: *Binder, e: Expr, name: ast.Name) Error!Expr {
        const span = e.span.to(name.span);
        if (e.type != .@"struct") return b.fail(span, "{s} has no fields, so there is no {s} in it", .{ try b.describe(e), name.text });
        const fields = e.type.@"struct";
        const names = try b.arena.alloc([]const u8, fields.len);
        for (fields, names, 0..) |f, *n, i| {
            n.* = f.name;
            if (same(f.name, name.text)) return .{
                .type = f.type,
                .nullable = e.nullable or f.nullable,
                .span = span,
                .kind = .{ .field = .{ .operand = try b.new(e), .index = i } },
            };
        }
        return b.fail(name.span, "there is no field {s}{s}", .{ name.text, try b.hint(name.text, names) });
    }

    // Types

    /// `e` as `to`, whatever it takes. Literals change right here.
    fn cast(b: *Binder, e: Expr, to: DataType, is_try: bool) Error!Expr {
        if (e.type.eql(to)) {
            var out = e;
            out.is_literal = false;
            return out;
        }
        if (e.isNull()) return .{ .type = to, .span = e.span, .kind = .{ .constant = .null } };
        if (!types.castable(e.type, to)) return b.fail(e.span, "{s} cannot become {s}", .{ try b.describe(e), try b.typeName(to) });
        if (e.kind == .constant) {
            if (types.cast(b.arena, e.kind.constant, e.type, to, b.options.zone)) |value| {
                return .{ .type = to, .nullable = value == .null, .span = e.span, .kind = .{ .constant = value } };
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    if (is_try) return .{ .type = to, .span = e.span, .kind = .{ .constant = .null } };
                    if (b.trying) |failed| {
                        failed.* = true;
                        return .{ .type = to, .span = e.span, .kind = .{ .constant = .null } };
                    }
                    if (err == error.OutOfRange) return b.fail(e.span, "this value is too large for {s}", .{try b.typeName(to)});
                    return b.fail(e.span, "this is no {s}", .{try b.typeName(to)});
                },
            }
        }
        return .{ .type = to, .nullable = e.nullable or is_try, .span = e.span, .kind = .{ .cast = .{ .operand = try b.new(e), .is_try = is_try } } };
    }

    /// The common type of all, with every one cast to it. `what` they are is
    /// for the message.
    fn unify(b: *Binder, items: []Expr, what: []const u8) Error!DataType {
        const all = switch (try coerce.unify(b.arena, items)) {
            .all => |all| all,
            .conflict => |c| return b.fail(c[1].span, "{s} need one type, but {s} and {s} have none in common", .{ what, try b.describe(c[0]), try b.describe(c[1]) }),
        };
        for (items) |*e| e.* = try b.cast(e.*, all.type, false);
        return all.type;
    }

    fn sqlType(b: *Binder, t: ast.DataType) Error!DataType {
        return switch (try coerce.fromSql(b.arena, t)) {
            .type => |out| out,
            .unknown => |name| b.fail(t.span, "there is no type {s}", .{name}),
        };
    }

    // Expressions

    fn bindCall(b: *Binder, f: *const functions.Function, span: Span, arguments: []const Expr, t: DataType, nullable: bool) Allocator.Error!Expr {
        return .{ .type = t, .nullable = nullable, .span = span, .kind = .{ .call = .{ .function = f, .arguments = try b.arena.dupe(Expr, arguments) } } };
    }

    fn constant(value: types.Value, t: DataType, span: Span) Expr {
        return .{ .type = t, .nullable = value == .null, .span = span, .kind = .{ .constant = value } };
    }

    fn literal(value: types.Value, t: DataType, span: Span) Expr {
        var e = constant(value, t, span);
        e.is_literal = true;
        return e;
    }

    fn integerLiteral(b: *Binder, value: i128, span: Span) Error!Expr {
        if (std.math.cast(i32, value) != null) return literal(.{ .int = value }, .int32, span);
        if (std.math.cast(i64, value) != null) return literal(.{ .int = value }, .int64, span);
        var digits: u8 = 0;
        var rest = @abs(value);
        while (rest > 0) : (rest /= 10) digits += 1;
        if (digits > coerce.max_precision) return b.fail(span, "a number has 38 digits at most", .{});
        return constant(.{ .int = value }, .{ .decimal = .{ .precision = digits, .scale = 0 } }, span);
    }

    fn bindBoolean(b: *Binder, e: Expr, what: []const u8) Error!Expr {
        if (e.type == .boolean or (e.is_literal and e.isNull())) return b.cast(e, .boolean, false);
        return b.fail(e.span, "{s} needs a condition, but this is {s}", .{ what, try b.describe(e) });
    }

    fn bindAll(b: *Binder, items: []const ast.Expr) Error![]Expr {
        const out = try b.arena.alloc(Expr, items.len);
        for (out, items) |*e, item| e.* = try b.bindExpr(item);
        return out;
    }

    fn bindExpr(b: *Binder, e: ast.Expr) Error!Expr {
        var out = try b.exprInner(e);
        out.span = if (b.macro) |m| m.span else e.span;
        return out;
    }

    fn exprInner(b: *Binder, e: ast.Expr) Error!Expr {
        const span = e.span;
        switch (e.kind) {
            .null => return literal(.null, .int32, span),
            .boolean => |v| return constant(.{ .boolean = v }, .boolean, span),
            .integer, .decimal, .float => return b.bindNumber(e),
            .string => |v| return literal(.{ .bytes = v }, .string, span),
            .blob => |v| return constant(.{ .bytes = v }, .binary, span),
            .typed => |t| return b.cast(literal(.{ .bytes = t.text }, .string, span), try b.sqlType(t.type), false),
            .interval => |i| return b.bindInterval(i.value.*, i.unit, span),
            .column => |path| return b.bindColumn(path),
            .unary => |u| return b.bindUnary(u.op, u.operand.*, span),
            .binary => |x| {
                if (x.left.kind == .row and x.right.kind == .row) {
                    const sides = try b.bindAlike(&.{ x.left.*, x.right.* });
                    return b.bindBinary(x.op, sides[0], sides[1], span);
                }
                const l = try b.bindExpr(x.left.*);
                return b.bindBinary(x.op, l, try b.bindExpr(x.right.*), span);
            },
            .@"and", .@"or" => |items| {
                const out = try b.bindAll(items);
                var nullable = false;
                for (out) |*o| {
                    o.* = try b.bindBoolean(o.*, if (e.kind == .@"and") "AND" else "OR");
                    nullable = nullable or o.nullable;
                }
                return .{ .type = .boolean, .nullable = nullable, .span = span, .kind = if (e.kind == .@"and") .{ .@"and" = out } else .{ .@"or" = out } };
            },
            .not => |inner| return b.bindNot(try b.bindBoolean(try b.bindExpr(inner.*), "NOT")),
            .is => |i| return b.bindIs(try b.bindExpr(i.operand.*), i, span),
            .is_distinct => |d| {
                const sides = try b.bindAlike(&.{ d.left.*, d.right.* });
                _ = try b.unify(sides, "both sides of IS DISTINCT FROM");
                return .{ .type = .boolean, .nullable = false, .span = span, .kind = .{ .distinct = .{ .left = try b.new(sides[0]), .right = try b.new(sides[1]), .negated = d.negated } } };
            },
            .between => |x| {
                const all = try b.bindAlike(&.{ x.operand.*, x.low.*, x.high.* });
                const low = try b.bindBinary(.@">=", all[0], all[1], span);
                const high = try b.bindBinary(.@"<=", all[0], all[2], span);
                const both: Expr = .{ .type = .boolean, .nullable = low.nullable or high.nullable, .span = span, .kind = .{ .@"and" = try b.arena.dupe(Expr, &.{ low, high }) } };
                return if (x.negated) b.bindNot(both) else both;
            },
            .in_list => |x| {
                const items = try b.bindAlike(try std.mem.concat(b.arena, ast.Expr, &.{ &.{x.operand.*}, x.items }));
                _ = try b.unify(items, "the values of IN");
                var nullable = false;
                for (items) |item| nullable = nullable or item.nullable;
                const in: Expr = .{ .type = .boolean, .nullable = nullable, .span = span, .kind = .{ .in = .{ .operand = &items[0], .items = items[1..] } } };
                return if (x.negated) b.bindNot(in) else in;
            },
            .in_query => |x| {
                const in = try b.compareQuery(x.operand.*, .@"=", false, x.query, span);
                return if (x.negated) b.bindNot(in) else in;
            },
            .quantified => |x| return b.compareQuery(x.operand.*, x.op, x.all, x.query, span),
            .exists => |q| {
                const s = try b.bindSubquery(q);
                return .{ .type = .boolean, .nullable = false, .span = span, .kind = .{ .subquery = .{ .plan = s.bound.node, .columns = &.{}, .outer = s.outer, .kind = .exists } } };
            },
            .query => |q| {
                const s = try b.bindSubquery(q);
                if (s.bound.columns.len != 1) return b.fail(span, "a query in place of a value needs one column, this one has {d}", .{s.bound.columns.len});
                return .{ .type = s.bound.columns[0].type, .span = span, .kind = .{ .subquery = .{ .plan = s.bound.node, .columns = s.bound.columns, .outer = s.outer, .kind = .scalar } } };
            },
            .like => |l| {
                var arguments: std.ArrayList(Expr) = .empty;
                try arguments.appendSlice(b.arena, &.{ try b.bindExpr(l.operand.*), try b.bindExpr(l.pattern.*) });
                if (l.escape) |x| try arguments.append(b.arena, try b.bindExpr(x.*));
                const out = try b.resolve(functions.overloads(switch (l.kind) {
                    .like => "like",
                    .ilike => "ilike",
                    .similar => "similar_to",
                    .glob => "glob",
                }), switch (l.kind) {
                    .like => "LIKE",
                    .ilike => "ILIKE",
                    .similar => "SIMILAR TO",
                    .glob => "GLOB",
                }, arguments.items, span);
                return if (l.negated) b.bindNot(out) else out;
            },
            .case => |c| return b.bindCase(c.operand, c.branches, c.otherwise, span),
            .cast => |c| return b.cast(try b.bindExpr(c.operand.*), try b.sqlType(c.type), c.is_try),
            .extract => |x| return b.datePart(x.field, try b.bindExpr(x.operand.*), span),
            .call => |c| return b.functionCall(c, span),
            .array => |items| {
                if (items.len == 0) return .{ .type = try functions.listOf(b.arena, .int32), .nullable = false, .span = span, .kind = .{ .list = &.{} } };
                const out = try b.bindAll(items);
                return .{ .type = try functions.listOf(b.arena, try b.unify(out, "the values of a list")), .nullable = false, .span = span, .kind = .{ .list = out } };
            },
            .@"struct" => |entries| {
                const out = try b.arena.alloc(Expr, entries.len);
                const fields = try b.arena.alloc(DataType.Field, entries.len);
                for (entries, out, fields, 0..) |entry, *o, *f, i| {
                    o.* = try b.bindExpr(entry.value);
                    o.* = try b.cast(o.*, o.type, false);
                    f.* = .{ .name = entry.name.text, .type = o.type, .nullable = true };
                    for (fields[0..i]) |before| if (same(before.name, f.name)) return b.fail(entry.name.span, "the field {s} is there twice", .{f.name});
                }
                return .{ .type = .{ .@"struct" = fields }, .nullable = false, .span = span, .kind = .{ .@"struct" = out } };
            },
            .map => |pairs| return b.bindMap(pairs, span),
            .subscript => |s| return b.subscript(try b.bindExpr(s.operand.*), try b.bindExpr(s.index.*), span),
            .slice => |s| {
                const from = if (s.from) |from| try b.bindExpr(from.*) else constant(.{ .int = 1 }, .int64, span);
                const to = if (s.to) |to| try b.bindExpr(to.*) else constant(.{ .int = -1 }, .int64, span);
                return b.resolve(functions.overloads("slice"), "a slice", &.{ try b.bindExpr(s.operand.*), from, to }, span);
            },
            .field => |f| return b.bindField(try b.bindExpr(f.operand.*), f.name),
            .star => return b.fail(span, "* can only stand in the list of SELECT and in COUNT(*)", .{}),
            .default => return b.fail(span, "DEFAULT can only stand in what is stored", .{}),
            .row => |items| return b.rowOf(try b.bindAll(items), span),
            .parameter => return b.fail(span, "parameters are not supported yet", .{}),
            .collate => return b.fail(span, "COLLATE is not supported yet", .{}),
            .lambda => return b.fail(span, "a LAMBDA can only stand in functions like LIST_TRANSFORM", .{}),
        }
    }

    fn random(b: *Binder, span: Span) Error!Expr {
        return b.bindCall(functions.get("random"), span, &.{constant(.{ .int = b.id() }, .int64, span)}, .float64, false);
    }

    /// Any of the rows, as many as asked for
    fn sampled(b: *Binder, input: *const Node, s: ast.Sample) Error!*const Node {
        const count = std.fmt.parseFloat(f64, s.count) catch return b.fail(s.span, "a sample needs a number", .{});
        if (s.is_percent and count > 100) return b.fail(s.span, "a sample has at most 100 percent of the rows", .{});
        const any = try b.random(s.span);
        if (s.is_percent and s.method != .reservoir) {
            const share = constant(.{ .float = count / 100 }, .float64, s.span);
            return b.node(.{ .filter = .{ .input = input, .predicate = try b.bindBinary(.@"<", any, share, s.span) } });
        }
        const mixed = try b.node(.{ .sort = .{ .input = input, .by = try b.arena.dupe(Order, &.{direction(any, null, null)}) } });
        if (s.is_percent) return b.percentOf(mixed, count, 0, .nearest, s.span);
        if (s.method == .bernoulli or s.method == .system) return b.fail(s.span, "{t} needs a percentage. RESERVOIR takes a number of rows", .{s.method.?});
        const rows = std.fmt.parseInt(u64, s.count, 10) catch return b.fail(s.span, "a sample needs a whole number of rows", .{});
        return b.node(.{ .limit = .{ .input = mixed, .limit = rows, .offset = 0 } });
    }

    /// The numbers of the rows, from 1, in a column next to the others
    fn numbered(b: *Binder, input: *const Node, with_count: ?*Column) Error!struct { node: *const Node, column: Column } {
        const number: Column = .{ .id = b.id(), .name = "number", .type = .int64, .nullable = false };
        var calls: std.ArrayList(logical.WindowCall) = .empty;
        const frame: @FieldType(logical.WindowCall, "frame") = .{ .unit = .range, .start = .unbounded_preceding, .end = .unbounded_following };
        try calls.append(b.arena, .{ .column = number, .function = functions.get("row_number"), .arguments = &.{}, .partition_by = &.{}, .order_by = &.{}, .frame = frame });
        if (with_count) |c| {
            c.* = .{ .id = b.id(), .name = "count", .type = .int64, .nullable = false };
            try calls.append(b.arena, .{ .column = c.*, .function = functions.get("count_star"), .arguments = &.{}, .partition_by = &.{}, .order_by = &.{}, .frame = frame });
        }
        return .{ .node = try b.node(.{ .window = .{ .input = input, .calls = calls.items } }), .column = number };
    }

    /// The first rows, as many as this share of all
    fn percentOf(b: *Binder, input: *const Node, percent: f64, offset: u64, rounding: enum { down, nearest }, span: Span) Error!*const Node {
        var count: Column = undefined;
        const rows = try b.numbered(input, &count);
        const number = try b.columnExpr(rows.column, span);
        var share = try b.bindBinary(.@"*", constant(.{ .float = percent / 100 }, .float64, span), try b.cast(try b.columnExpr(count, span), .float64, false), span);
        if (rounding == .nearest) share = try b.bindBinary(.@"+", share, constant(.{ .float = 0.5 }, .float64, span), span);
        const whole = try b.resolve(functions.overloads("floor"), "floor", &.{share}, span);
        const skipped = constant(.{ .int = offset }, .int64, span);
        const end = try b.bindBinary(.@"+", whole, try b.cast(skipped, .float64, false), span);
        const both = try b.arena.dupe(Expr, &.{
            try b.bindBinary(.@"<=", try b.cast(number, .float64, false), end, span),
            try b.bindBinary(.@">", number, skipped, span),
        });
        return b.node(.{ .filter = .{ .input = rows.node, .predicate = .{ .type = .boolean, .nullable = false, .span = span, .kind = .{ .@"and" = both } } } });
    }

    /// Values that are compared. Of rows, each place gets one type.
    fn bindAlike(b: *Binder, items: []const ast.Expr) Error![]Expr {
        const width = if (items[0].kind == .row) items[0].kind.row.len else 0;
        for (items) |i| if (width == 0 or i.kind != .row or i.kind.row.len != width) return b.bindAll(items);
        const rows = try b.arena.alloc([]Expr, items.len);
        for (rows, items) |*row, i| row.* = try b.bindAll(i.kind.row);
        const place = try b.arena.alloc(Expr, items.len);
        for (0..width) |k| {
            for (place, rows) |*p, row| p.* = row[k];
            _ = try b.unify(place, "the values that are compared");
            for (place, rows) |p, row| row[k] = p;
        }
        const out = try b.arena.alloc(Expr, items.len);
        for (out, rows, items) |*o, row, i| o.* = try b.rowOf(row, i.span);
        return out;
    }

    /// `(1, 'a')`: a struct whose fields have no names
    fn rowOf(b: *Binder, items: []Expr, span: Span) Error!Expr {
        if (items.len == 0) return b.fail(span, "a row needs a value", .{});
        const fields = try b.arena.alloc(DataType.Field, items.len);
        for (items, fields) |*i, *f| {
            i.* = try b.cast(i.*, i.type, false);
            f.* = .{ .name = "", .type = i.type, .nullable = true };
        }
        return .{ .type = .{ .@"struct" = fields }, .nullable = false, .span = span, .kind = .{ .@"struct" = items } };
    }

    /// The columns that COLUMNS stands for
    fn chosen(b: *Binder, c: ast.Call, span: Span) Error![]const Named {
        if (b.inside == .lambda) return b.fail(span, "COLUMNS cannot stand in a LAMBDA", .{});
        if (c.arguments.len != 1) return b.fail(span, "COLUMNS takes *, a pattern in quotes, or a list of names", .{});
        const scope = b.scope orelse return b.fail(span, "COLUMNS needs a FROM", .{});
        var out: std.ArrayList(Named) = .empty;
        const what = c.arguments[0].value;
        switch (what.kind) {
            .star => |s| try b.bindStar(s, what.span, scope, &out),
            .string => |pattern| {
                const r = try b.compilePattern(pattern, what.span);
                for (scope.items) |item| if (!item.hidden and try b.matches(&r, item.column.name, false, &.{}, what.span)) {
                    try out.append(b.arena, .{ .column = item.column, .expr = try b.columnExpr(item.column, span) });
                };
                if (out.items.len == 0) return b.fail(what.span, "no column has a name like this", .{});
            },
            .array => |names| {
                const found = try b.arena.alloc(bool, names.len);
                @memset(found, false);
                for (names) |n| if (n.kind != .string) return b.fail(n.span, "this has to be the name of a column in quotes", .{});
                // In the order of the table
                for (scope.items) |item| if (!item.hidden) {
                    var wanted = false;
                    for (names, found) |n, *was| if (same(n.kind.string, item.column.name)) {
                        was.* = true;
                        wanted = true;
                    };
                    if (wanted) try out.append(b.arena, .{ .column = item.column, .expr = try b.columnExpr(item.column, span) });
                };
                for (names, found) |n, was| if (!was) return b.fail(n.span, "there is no column {s}", .{n.kind.string});
            },
            .lambda => return b.fail(what.span, "COLUMNS with a LAMBDA is not supported yet. A pattern in quotes can choose names", .{}),
            else => return b.fail(what.span, "COLUMNS takes *, a pattern in quotes, or a list of names", .{}),
        }
        if (out.items.len == 0) return b.fail(span, "COLUMNS needs at least one column", .{});
        return out.items;
    }

    fn compilePattern(b: *Binder, pattern: []const u8, span: Span) Error!types.regex.Regex {
        var message: []const u8 = "";
        return types.regex.Regex.compile(b.arena, pattern, .{}, &message) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return b.fail(span, "this is no regular expression: {s}", .{message}),
        };
    }

    fn matches(b: *Binder, r: *const types.regex.Regex, name: []const u8, whole: bool, slots: []types.regex.Slot, span: Span) Error!bool {
        var m: types.regex.Matcher = .{ .gpa = b.arena };
        return m.match(r, name, 0, whole, slots) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLong => return b.fail(span, "this pattern takes too much memory", .{}),
        };
    }

    /// Once for each column that COLUMNS in it stands for
    fn bindEvery(b: *Binder, e: ast.Expr, alias: ?ast.Name, out: *std.ArrayList(Named)) Error!void {
        var choice: Choice = .{};
        const saved = b.choice;
        defer b.choice = saved;
        b.choice = &choice;
        while (true) {
            const x = try b.bindExpr(e);
            const name = if (choice.count == null) (if (alias) |a| a.text else try b.nameOf(e)) else if (alias) |a| try b.aliasOf(a, choice) else choice.name;
            try out.append(b.arena, .{ .expr = x, .column = .{ .id = 0, .name = name, .type = x.type, .nullable = x.nullable } });
            choice.index += 1;
            if (choice.index >= choice.count orelse 1) return;
        }
    }

    /// `\1` in the alias of COLUMNS is the first group of its pattern
    fn aliasOf(b: *Binder, alias: ast.Name, choice: Choice) Error![]const u8 {
        const pattern = choice.pattern orelse return alias.text;
        if (std.mem.indexOfScalar(u8, alias.text, '\\') == null) return alias.text;
        const r = try b.compilePattern(pattern, alias.span);
        var slots: [20]types.regex.Slot = undefined;
        _ = try b.matches(&r, choice.name, false, &slots, alias.span);
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < alias.text.len) : (i += 1) {
            if (alias.text[i] == '\\' and i + 1 < alias.text.len and std.ascii.isDigit(alias.text[i + 1])) {
                i += 1;
                const g = alias.text[i] - '0';
                if (g >= r.groups) return b.fail(alias.span, "the pattern has no group {d}", .{g});
                if (slots[2 * g] != types.regex.unset) try out.appendSlice(b.arena, choice.name[slots[2 * g]..slots[2 * g + 1]]);
            } else try out.append(b.arena, alias.text[i]);
        }
        return out.items;
    }

    /// A condition. With COLUMNS it has to be true for each of them.
    fn bindCondition(b: *Binder, e: ast.Expr, what: []const u8) Error!Expr {
        var all: std.ArrayList(Named) = .empty;
        try b.bindEvery(e, .{ .text = "", .span = e.span }, &all);
        const out = try b.arena.alloc(Expr, all.items.len);
        var nullable = false;
        for (out, all.items) |*o, x| {
            o.* = try b.bindBoolean(x.expr, what);
            nullable = nullable or o.nullable;
        }
        if (out.len == 1) return out[0];
        return .{ .type = .boolean, .nullable = nullable, .span = e.span, .kind = .{ .@"and" = out } };
    }

    /// A list of what the only column of a query has
    fn arrayOf(b: *Binder, q: *const ast.Query, span: Span) Error!Expr {
        const s = try b.bindSubquery(q);
        if (s.bound.columns.len != 1) return b.fail(q.span, "ARRAY needs a query with one column, this one has {d}", .{s.bound.columns.len});
        const from = s.bound.columns[0];
        const m = try b.match(functions.overloads("list"), "list", &.{try b.columnExpr(from, span)}, span);
        const column: Column = .{ .id = b.id(), .name = "array", .type = m.result };
        const calls = try b.arena.dupe(logical.Aggregate, &.{.{ .column = column, .function = m.function, .arguments = try b.arena.dupe(Expr, &.{try b.cast(try b.columnExpr(from, span), m.types[0], false)}) }});
        const plan = try b.node(.{ .aggregate = .{ .input = s.bound.node, .keys = &.{}, .sets = &.{&.{}}, .calls = calls } });
        const list: Expr = .{ .type = m.result, .span = span, .kind = .{ .subquery = .{ .plan = plan, .columns = try b.arena.dupe(Column, &.{column}), .outer = s.outer, .kind = .scalar } } };
        const empty: Expr = .{ .type = m.result, .nullable = false, .span = span, .kind = .{ .list = &.{} } };
        return b.resolve(functions.overloads("coalesce"), "coalesce", &.{ list, empty }, span);
    }

    fn bindNumber(b: *Binder, e: ast.Expr) Error!Expr {
        switch (e.kind) {
            .integer => |digits| {
                const is_hex = digits.len > 2 and digits[1] == 'x' or digits.len > 2 and digits[1] == 'X';
                const value = std.fmt.parseInt(i128, if (is_hex) digits[2..] else digits, if (is_hex) 16 else 10) catch {
                    return b.fail(e.span, "a number has 38 digits at most", .{});
                };
                return b.integerLiteral(value, e.span);
            },
            .decimal => |digits| {
                const point = std.mem.indexOfScalar(u8, digits, '.').?;
                const scale = digits.len - point - 1;
                const whole = std.mem.trimStart(u8, digits[0..point], "0");
                const precision = @max(1, whole.len + scale + @intFromBool(whole.len == 0 and point > 0));
                if (precision > coerce.max_precision) return b.fail(e.span, "a number has 38 digits at most", .{});
                const t: DataType.Decimal = .{ .precision = @intCast(precision), .scale = @intCast(scale) };
                const value = types.decimal.parse(digits, t) catch return b.fail(e.span, "this is no number", .{});
                return constant(.{ .int = value }, .{ .decimal = t }, e.span);
            },
            else => return constant(.{ .float = std.fmt.parseFloat(f64, e.kind.float) catch unreachable }, .float64, e.span),
        }
    }

    fn bindNot(b: *Binder, e: Expr) Allocator.Error!Expr {
        return .{ .type = .boolean, .nullable = e.nullable, .span = e.span, .kind = .{ .not = try b.new(e) } };
    }

    fn bindIs(b: *Binder, operand: Expr, i: @FieldType(ast.Expr.Kind, "is"), span: Span) Error!Expr {
        if (i.what == .null) {
            const out: Expr = .{ .type = .boolean, .nullable = false, .span = span, .kind = .{ .is_null = try b.new(operand) } };
            return if (i.negated) b.bindNot(out) else out;
        }
        const condition = try b.bindBoolean(operand, "IS");
        if (i.what == .unknown) {
            const out: Expr = .{ .type = .boolean, .nullable = false, .span = span, .kind = .{ .is_null = try b.new(condition) } };
            return if (i.negated) b.bindNot(out) else out;
        }
        const value = constant(.{ .boolean = i.what == .true }, .boolean, span);
        return .{ .type = .boolean, .nullable = false, .span = span, .kind = .{ .distinct = .{ .left = try b.new(condition), .right = try b.new(value), .negated = !i.negated } } };
    }

    fn bindInterval(b: *Binder, value: ast.Expr, unit: ?ast.Unit, span: Span) Error!Expr {
        const e = try b.bindExpr(value);
        const u = unit orelse {
            if (e.type != .string) return b.fail(span, "an interval of a number needs a unit, as in INTERVAL 3 DAY", .{});
            return b.cast(e, .interval, false);
        };
        if (e.kind == .constant and !e.isNull()) {
            const n = switch (e.kind.constant) {
                .bytes => |text| std.mem.trim(u8, text, " "),
                .int => try std.fmt.allocPrint(b.arena, "{s}", .{(try b.cast(e, .string, false)).kind.constant.bytes}),
                else => "",
            };
            // `INTERVAL '1 day' DAY` says it twice
            _ = std.fmt.parseFloat(f64, n) catch return b.fail(value.span, "a number is needed before the unit", .{});
            const text = try std.fmt.allocPrint(b.arena, "{s} {t}", .{ n, u });
            return b.cast(literal(.{ .bytes = text }, .string, span), .interval, false);
        }
        const name = literal(.{ .bytes = @tagName(u) }, .string, span);
        return b.resolve(functions.overloads("to_interval"), "INTERVAL", &.{ name, e }, span);
    }

    fn bindUnary(b: *Binder, op: ast.Unary, operand: ast.Expr, span: Span) Error!Expr {
        const e = try b.bindExpr(operand);
        switch (op) {
            .@"~" => return b.resolve(functions.overloads("bit_not"), "~", &.{e}, span),
            .@"+", .@"-" => {
                if (e.is_literal and e.isNull()) return e;
                if (!coerce.isNumber(e.type) and !(e.type == .interval and op == .@"-")) return b.fail(span, "{t} needs a number, but this is {s}", .{ op, try b.describe(e) });
                if (op == .@"+") return e;
                if (e.kind == .constant) switch (e.kind.constant) {
                    .int => |v| if (e.is_literal) return b.integerLiteral(-v, span) else if (coerce.isInteger(e.type) and -v <= e.type.integerRange().?.max and -v >= e.type.integerRange().?.min or e.type == .decimal) return constant(.{ .int = -v }, e.type, span),
                    .float => |v| return constant(.{ .float = -v }, e.type, span),
                    else => {},
                };
                return b.bindCall(functions.get("negate"), span, &.{e}, e.type, e.nullable);
            },
        }
    }

    fn bindBinary(b: *Binder, op: ast.Binary, l: Expr, r: Expr, span: Span) Error!Expr {
        const arithmetic: coerce.Arithmetic = switch (op) {
            inline .@"+", .@"-", .@"*", .@"/", .@"//", .@"%", .@"^" => |o| @field(coerce.Arithmetic, @tagName(o)),
            .@"->", .@"->>" => return b.fail(span, "{t} is not supported yet", .{op}),
            .@"~", .@"!~" => {
                const out = try b.resolve(functions.overloads("regexp_matches"), "~", &.{ l, r }, span);
                return if (op == .@"~") out else b.bindNot(out);
            },
            .@"||" => return b.concat(l, r, span),
            else => return b.resolve(functions.overloads(@tagName(op)), @tagName(op), &.{ l, r }, span),
        };
        return b.calculate(arithmetic, l, r, span);
    }

    fn calculate(b: *Binder, op: coerce.Arithmetic, l: Expr, r: Expr, span: Span) Error!Expr {
        if (l.is_literal and l.isNull() and r.is_literal and r.isNull()) return literal(.null, .int32, span);
        const o = coerce.arithmetic(op, l, r) orelse {
            if (l.type == .decimal and r.type == .decimal and op == .@"*") return b.fail(span, "this product has more than 38 digits after the point. Cast one side to DOUBLE or to fewer digits", .{});
            const text = l.type == .string or r.type == .string;
            return b.fail(span, "{s} {t} {s} is not possible{s}", .{ try b.describe(l), op, try b.describe(r), if (text) ". Text needs a CAST first" else "" });
        };
        const f = &functions.overloads(switch (op) {
            .@"%" => "mod",
            .@"//" => "divide",
            .@"^" => "pow",
            else => @tagName(op),
        })[0];
        return b.bindCall(f, span, &.{ try b.cast(l, o.left, false), try b.cast(r, o.right, false) }, o.result, l.nullable or r.nullable);
    }

    fn concat(b: *Binder, l: Expr, r: Expr, span: Span) Error!Expr {
        var sides = [_]Expr{ l, r };
        // Text takes in what is next to it: 'a' || 1
        if (l.type == .string or r.type == .string) for (&sides) |*side| switch (side.type) {
            .list, .@"struct", .map, .binary => {},
            else => side.* = try b.cast(side.*, .string, false),
        };
        return b.resolve(functions.overloads("||"), "||", &sides, span);
    }

    fn bindCase(b: *Binder, operand: ?*const ast.Expr, branches: []const ast.Expr.Branch, otherwise: ?*const ast.Expr, span: Span) Error!Expr {
        const subject: ?Expr = if (operand) |o| try b.bindExpr(o.*) else null;
        const out = try b.arena.alloc(Expr.Branch, branches.len);
        const values = try b.arena.alloc(Expr, branches.len + 1);
        for (branches, out, values[0..branches.len]) |branch, *o, *v| {
            const when = try b.bindExpr(branch.when);
            o.when = if (subject) |s| try b.bindBinary(.@"=", s, when, branch.when.span) else try b.bindBoolean(when, "WHEN");
            v.* = try b.bindExpr(branch.then);
        }
        values[branches.len] = if (otherwise) |o| try b.bindExpr(o.*) else literal(.null, .int32, span);
        // Nothing but NULL has no type yet
        for (values) |v| {
            if (!v.is_literal or !v.isNull()) break;
        } else return literal(.null, .int32, span);
        const t = try b.unify(values, "the results of CASE");
        var nullable = false;
        for (values) |v| nullable = nullable or v.nullable;
        for (out, values[0..branches.len]) |*o, v| o.then = v;
        return .{ .type = t, .nullable = nullable, .span = span, .kind = .{ .case = .{ .branches = out, .otherwise = &values[branches.len] } } };
    }

    fn bindMap(b: *Binder, pairs: []const ast.Expr.Pair, span: Span) Error!Expr {
        const keys = try b.arena.alloc(Expr, pairs.len);
        const values = try b.arena.alloc(Expr, pairs.len);
        const out = try b.arena.alloc(Expr.Pair, pairs.len);
        for (pairs, keys, values) |p, *k, *v| {
            k.* = try b.bindExpr(p.key);
            v.* = try b.bindExpr(p.value);
        }
        const t: DataType.Map = if (pairs.len == 0) .{ .key = .int32, .value = .int32 } else .{ .key = try b.unify(keys, "the keys of a map"), .value = try b.unify(values, "the values of a map") };
        for (keys, values, out) |k, v, *o| o.* = .{ .key = k, .value = v };
        return .{ .type = .{ .map = try b.new(t) }, .nullable = false, .span = span, .kind = .{ .map = out } };
    }

    fn subscript(b: *Binder, operand: Expr, index: Expr, span: Span) Error!Expr {
        switch (operand.type) {
            .map => |m| {
                if (coerce.cost(index, m.key) == null) return b.fail(index.span, "the keys of this map are {s}, not {s}", .{ try b.typeName(m.key), try b.describe(index) });
                return b.bindCall(functions.get("map_at"), span, &.{ operand, try b.cast(index, m.key, false) }, m.value, true);
            },
            .@"struct" => |fields| {
                // A row has no names
                if (fields.len > 0 and fields[0].name.len == 0) {
                    const n = if (index.kind == .constant and index.kind.constant == .int) index.kind.constant.int else 0;
                    if (n < 1 or n > fields.len) return b.fail(index.span, "this row has the fields 1 to {d}", .{fields.len});
                    const f = fields[@intCast(n - 1)];
                    return .{ .type = f.type, .nullable = operand.nullable or f.nullable, .span = span, .kind = .{ .field = .{ .operand = try b.new(operand), .index = @intCast(n - 1) } } };
                }
                if (index.kind != .constant or index.type != .string) return b.fail(index.span, "a field needs a name in quotes", .{});
                return b.bindField(operand, .{ .text = index.kind.constant.bytes, .span = index.span });
            },
            else => return b.resolve(functions.overloads("element_at"), "a subscript", &.{ operand, index }, span),
        }
    }

    fn datePart(b: *Binder, part: []const u8, e: Expr, span: Span) Error!Expr {
        const names = [_][]const u8{ "year", "quarter", "month", "week", "day", "dayofweek", "isodow", "dayofyear", "hour", "minute", "second", "millisecond", "microsecond", "epoch" };
        const plain = if (part.len > 4 and part[part.len - 1] == 's') part[0 .. part.len - 1] else part;
        for (names) |name| {
            const candidates = functions.overloads(plain);
            if (candidates.len > 0 and std.mem.eql(u8, candidates[0].name, name)) return b.resolve(candidates, name, &.{e}, span);
        }
        return b.fail(span, "there is no part {s} of a date{s}", .{ part, try b.hint(part, &names) });
    }

    /// Finds the overload for bound arguments. `shown` is what the user wrote.
    fn resolve(b: *Binder, candidates: []const functions.Function, shown: []const u8, arguments: []const Expr, span: Span) Error!Expr {
        const m = try b.match(candidates, shown, arguments, span);
        if (m.function == functions.get("coalesce")) for (arguments) |a| {
            if (!a.is_literal or !a.isNull()) break;
        } else return literal(.null, .int32, span);
        const out = try b.arena.alloc(Expr, arguments.len);
        for (out, arguments, m.types) |*o, a, t| o.* = try b.cast(a, t, false);
        return b.bindCall(m.function, span, out, m.result, m.nullable);
    }

    fn match(b: *Binder, candidates: []const functions.Function, shown: []const u8, arguments: []const Expr, span: Span) Error!functions.Match {
        if (try functions.resolve(b.arena, candidates, arguments)) |m| return m;
        var list: std.ArrayList(u8) = .empty;
        for (arguments, 0..) |a, i| try list.print(b.arena, "{s}{s}", .{ if (i > 0) ", " else "", try b.describe(a) });
        const f = candidates[0];
        if (f.params.len == 2 and f.params[0] == .same and !f.variadic) {
            return b.fail(span, "{s} {s} {s} is not possible{s}", .{ try b.describe(arguments[0]), shown, try b.describe(arguments[1]), if (arguments[0].type == .string or arguments[1].type == .string) ". Text needs a CAST first" else "" });
        }
        var wanted: std.ArrayList(u8) = .empty;
        for (candidates, 0..) |c, i| {
            if (i > 0) try wanted.appendSlice(b.arena, " or ");
            try wanted.append(b.arena, '(');
            for (c.params, 0..) |p, k| {
                if (k == c.params.len - c.optional) try wanted.append(b.arena, '[');
                if (k > 0) try wanted.appendSlice(b.arena, ", ");
                try wanted.appendSlice(b.arena, switch (p) {
                    .any, .element => "any",
                    .same => "value",
                    .integer => "BIGINT",
                    .float => "DOUBLE",
                    .string => "VARCHAR",
                    .binary => "BLOB",
                    .timestamp_tz => "TIMESTAMP WITH TIME ZONE",
                    else => |t| try std.ascii.allocUpperString(b.arena, @tagName(t)),
                });
            }
            if (c.variadic) try wanted.appendSlice(b.arena, ", ...");
            if (c.optional > 0) try wanted.append(b.arena, ']');
            try wanted.append(b.arena, ')');
        }
        return b.fail(span, "{s} takes {s}, not ({s})", .{ shown, wanted.items, list.items });
    }

    fn functionCall(b: *Binder, given: ast.Call, span: Span) Error!Expr {
        var c = given;
        for (given.arguments) |x| if (x.unpack) {
            // As if the names were written there
            var all: std.ArrayList(ast.Call.Argument) = .empty;
            for (given.arguments) |a| {
                if (!a.unpack) {
                    try all.append(b.arena, a);
                    continue;
                }
                const inner = a.value.kind.call;
                if (inner.arguments.len == 1 and inner.arguments[0].value.kind == .star) {
                    const s = inner.arguments[0].value.kind.star;
                    if (s.replace.len + s.rename.len > 0) return b.fail(a.value.span, "REPLACE and RENAME are not supported in *COLUMNS", .{});
                }
                for (try b.chosen(inner, a.value.span)) |n| {
                    const path = try b.arena.dupe(ast.Name, &.{.{ .text = n.column.name, .quoted = true, .span = a.value.span }});
                    try all.append(b.arena, .{ .value = .{ .span = a.value.span, .kind = .{ .column = path } } });
                }
            }
            c.arguments = all.items;
            break;
        };
        const last = c.name[c.name.len - 1];
        const name = last.text;
        if (c.name.len > 1) return b.fail(pathSpan(c.name), "functions in schemas are not supported", .{});
        for (c.arguments) |a| if (a.name) |n| return b.fail(n.span, "{s} has no named arguments", .{name});
        const plain = !c.distinct and c.order_by.len == 0 and c.filter == null and c.over == null and c.within_group.len == 0;
        if (plain) {
            if (same(name, "columns")) {
                const choice = b.choice orelse return b.fail(span, "COLUMNS cannot stand here", .{});
                const all = try b.chosen(c, span);
                if (choice.count) |n| if (n != all.len) return b.fail(span, "every COLUMNS of an expression needs as many columns, here {d} and {d}", .{ n, all.len });
                choice.count = all.len;
                choice.name = all[choice.index].column.name;
                if (c.arguments[0].value.kind == .string) choice.pattern = c.arguments[0].value.kind.string;
                return all[choice.index].expr;
            }
            if (same(name, "random")) {
                if (c.arguments.len > 0) return b.fail(span, "RANDOM takes nothing", .{});
                return b.random(span);
            }
            if (same(name, "array") and c.arguments.len == 1 and c.arguments[0].value.kind == .query) return b.arrayOf(c.arguments[0].value.kind.query, span);
            if (same(name, "row") and c.arguments.len > 0) return b.rowOf(try b.bindArguments(c), span);
            if (same(name, "struct_extract") and c.arguments.len == 2) return b.subscript(try b.bindExpr(c.arguments[0].value), try b.bindExpr(c.arguments[1].value), span);
            if (same(name, "try")) {
                if (c.arguments.len != 1) return b.fail(span, "TRY takes one value", .{});
                var failed = false;
                const saved = b.trying;
                defer b.trying = saved;
                b.trying = &failed;
                const e = try b.bindExpr(c.arguments[0].value);
                if (failed) return constant(.null, e.type, span);
                return b.bindCall(functions.get("try"), span, &.{try b.cast(e, e.type, false)}, e.type, true);
            }
            if (same(name, "if") or same(name, "iff")) {
                if (c.arguments.len != 3) return b.fail(span, "{s} takes a condition and two values", .{name});
                return b.bindCase(null, &.{.{ .when = c.arguments[0].value, .then = c.arguments[1].value }}, &c.arguments[2].value, span);
            }
            if (same(name, "nullif")) {
                if (c.arguments.len != 2) return b.fail(span, "NULLIF takes two values", .{});
                const first = try b.bindExpr(c.arguments[0].value);
                const second = try b.bindExpr(c.arguments[1].value);
                const branches = try b.arena.dupe(Expr.Branch, &.{.{ .when = try b.bindBinary(.@"=", first, second, span), .then = constant(.null, first.type, span) }});
                return .{ .type = first.type, .span = span, .kind = .{ .case = .{ .branches = branches, .otherwise = try b.new(try b.cast(first, first.type, false)) } } };
            }
            if ((same(name, "date_part") or same(name, "datepart")) and c.arguments.len == 2 and c.arguments[0].value.kind == .string) {
                return b.datePart(try std.ascii.allocLowerString(b.arena, c.arguments[0].value.kind.string), try b.bindExpr(c.arguments[1].value), span);
            }
        }
        if (same(name, "unnest")) return b.unnestList(try b.unnestArgument(c, span), span);
        if (plain) if (try b.listFunction(name, c, span)) |e| return e;
        for (each_functions) |f| if (same(name, f[0])) {
            if (!plain) return b.fail(span, "{s} is no aggregate: DISTINCT, ORDER BY, FILTER and OVER cannot stand here", .{name});
            return b.bindEach(f[1], c, name, span);
        };
        const candidates = functions.overloads(name);
        if (candidates.len == 0) {
            var names: std.ArrayList([]const u8) = .empty;
            for (functions.all) |f| if (std.ascii.isAlphabetic(f.name[0])) try names.append(b.arena, f.name);
            return b.fail(last.span, "there is no function {s}{s}", .{ name, try b.hint(name, names.items) });
        }
        if (candidates[0].kind != .scalar) return b.collect(c, name, candidates, span);
        if (!plain) return b.fail(span, "{s} is no aggregate: DISTINCT, ORDER BY, FILTER and OVER cannot stand here", .{name});
        const arguments = try b.bindArguments(c);
        if (candidates[0].result == .special) {
            if (arguments.len != 2) return b.fail(span, "{s} takes two values", .{name});
            return switch (candidates[0].name[0]) {
                '%' => b.calculate(.@"%", arguments[0], arguments[1], span),
                '^' => b.calculate(.@"^", arguments[0], arguments[1], span),
                '/' => b.calculate(.@"//", arguments[0], arguments[1], span),
                else => b.fail(last.span, "there is no function {s}", .{name}),
            };
        }
        return b.resolve(candidates, name, arguments, span);
    }

    /// Functions of lists and maps that no overload describes, and those that stand
    /// for an expression. Null if it is none of them.
    fn listFunction(b: *Binder, name: []const u8, c: ast.Call, span: Span) Error!?Expr {
        if (macros.find(name, c.arguments.len)) |m| {
            const parsed = try sql.parse(b.arena, try std.mem.concat(b.arena, u8, &.{ "SELECT ", m[2] }));
            const bound: BoundMacro = .{ .arguments = try b.bindArguments(c), .span = span };
            const saved = .{ b.scope, b.macro };
            defer b.scope, b.macro = saved;
            // It sees nothing of the query
            var scope: Scope = .{ .parent = null, .depth = if (b.scope) |s| s.depth else 0, .items = &.{} };
            b.scope = &scope;
            b.macro = &bound;
            return try b.bindExpr(parsed.statements[0].kind.query.body.select.items[0].expr);
        }
        const is = struct {
            fn f(x: []const u8, names: []const []const u8) bool {
                for (names) |n| if (same(n, x)) return true;
                return false;
            }
        }.f;
        if (is(name, &.{ "list_aggregate", "list_aggr", "array_aggregate", "array_aggr", "aggregate" })) {
            if (c.arguments.len < 2) return b.fail(span, "{s} takes a list, the name of an aggregate, and what that takes besides", .{name});
            const which = c.arguments[1].value;
            if (which.kind != .string) return b.fail(which.span, "{s} needs the name of an aggregate in quotes", .{name});
            const arguments = try b.bindArguments(c);
            return try b.aggregateList(which.kind.string, arguments[0], arguments[2..], span);
        }
        // `list_sum(list)`
        if (c.arguments.len == 1 and std.ascii.startsWithIgnoreCase(name, "list_") and functions.overloads(name).len == 0) {
            const candidates = functions.overloads(name[5..]);
            if (candidates.len > 0 and candidates[0].kind == .aggregate) return try b.aggregateList(name[5..], try b.bindExpr(c.arguments[0].value), &.{}, span);
        }
        if (is(name, &.{ "list_concat", "list_cat", "array_concat", "array_cat" })) {
            const lists = try b.bindArguments(c);
            if (lists.len == 0) return b.fail(span, "{s} takes lists", .{name});
            // Nothing is an empty list here
            var out: ?Expr = null;
            for (lists) |l| {
                if (l.type != .list and !l.isNull()) return b.fail(l.span, "{s} takes lists, not {s}", .{ name, try b.describe(l) });
                const empty: Expr = .{ .type = try functions.listOf(b.arena, .int32), .nullable = false, .span = l.span, .kind = .{ .list = &.{} } };
                const there = if (l.isNull()) empty else try b.resolve(functions.overloads("coalesce"), "coalesce", &.{ l, try b.cast(empty, l.type, false) }, span);
                out = if (out) |before| try b.resolve(functions.overloads("||"), "||", &.{ before, there }, span) else there;
            }
            return out.?;
        }
        const reversed = is(name, &.{ "list_reverse_sort", "array_reverse_sort" });
        if (reversed or is(name, &.{ "list_sort", "array_sort", "list_grade_up", "array_grade_up", "grade_up" })) {
            if (c.arguments.len == 0 or c.arguments.len > 3) return b.fail(span, "{s} takes a list, and how to sort it: 'DESC', 'NULLS FIRST'", .{name});
            var how: i128 = @intFromBool(reversed);
            for (c.arguments[1..], 0..) |a, i| {
                const word = if (a.value.kind == .string) a.value.kind.string else "";
                if (same(word, "desc") and i == 0) how ^= 1 else if (same(word, "nulls first")) how |= 2 else if (!same(word, "asc") and !same(word, "nulls last")) {
                    return b.fail(a.value.span, "this has to be 'ASC' or 'DESC', or 'NULLS FIRST' or 'NULLS LAST' after it", .{});
                }
            }
            const list = try b.bindExpr(c.arguments[0].value);
            return try b.resolve(functions.overloads(if (reversed) "list_sort" else name), name, if (how == 0) &.{list} else &.{ list, constant(.{ .int = how }, .int64, span) }, span);
        }
        if (is(name, &.{ "list_where", "array_where", "list_select", "array_select", "list_inner_product", "list_dot_product", "list_cosine_similarity", "list_distance" })) {
            if (c.arguments.len != 2) return b.fail(span, "{s} takes two lists", .{name});
            const lists = try b.bindArguments(c);
            for (lists) |*l| {
                if (l.isNull()) l.* = constant(.null, try functions.listOf(b.arena, .int32), l.span);
                if (l.type != .list) return b.fail(l.span, "{s} takes two lists, not {s}", .{ name, try b.describe(l.*) });
            }
            if (is(name, &.{ "list_where", "array_where" })) {
                lists[1] = try b.cast(lists[1], try functions.listOf(b.arena, .boolean), false);
            } else if (is(name, &.{ "list_select", "array_select" })) {
                lists[1] = try b.cast(lists[1], try functions.listOf(b.arena, .int64), false);
            } else {
                for (lists) |l| if (!coerce.isNumber(l.type.list.element)) return b.fail(l.span, "{s} takes two lists of numbers, not {s}", .{ name, try b.describe(l) });
                const single = lists[0].type.list.element == .float32 and lists[1].type.list.element == .float32;
                for (lists) |*l| l.* = try b.cast(l.*, try functions.listOf(b.arena, if (single) .float32 else .float64), false);
            }
            return try b.resolve(functions.overloads(name), name, lists, span);
        }
        if (same(name, "range") or same(name, "generate_series")) {
            if (c.arguments.len == 0 or c.arguments.len > 3) return b.fail(span, "{s} takes where to start, where to end, and the step", .{name});
            var all: [3]Expr = .{ constant(.{ .int = 0 }, .int64, span), undefined, constant(.{ .int = 1 }, .int64, span) };
            const given = try b.bindArguments(c);
            if (given.len == 1) all[1] = given[0] else @memcpy(all[0..given.len], given);
            return try b.resolve(functions.overloads(name), name, &all, span);
        }
        if (same(name, "flatten") and c.arguments.len == 1) {
            const list = try b.bindExpr(c.arguments[0].value);
            if (!list.isNull() and (list.type != .list or list.type.list.element != .list)) return b.fail(list.span, "flatten takes a list of lists, not {s}", .{try b.describe(list)});
            if (list.isNull()) return list;
            return try b.resolve(functions.overloads(name), name, &.{list}, span);
        }
        if (same(name, "map_entries") and c.arguments.len == 1) {
            const m = try b.bindExpr(c.arguments[0].value);
            if (m.type != .map) return b.fail(m.span, "map_entries takes a map, not {s}", .{try b.describe(m)});
            const fields = try b.arena.dupe(DataType.Field, &.{ .{ .name = "key", .type = m.type.map.key, .nullable = false }, .{ .name = "value", .type = m.type.map.value, .nullable = true } });
            return try b.bindCall(functions.get("map_entries"), span, &.{m}, try functions.listOf(b.arena, .{ .@"struct" = fields }), m.nullable);
        }
        if (same(name, "map_from_entries") and c.arguments.len == 1) {
            const l = try b.bindExpr(c.arguments[0].value);
            if (l.type != .list or l.type.list.element != .@"struct" or l.type.list.element.@"struct".len != 2) return b.fail(l.span, "map_from_entries takes a list of structs of a key and a value, not {s}", .{try b.describe(l)});
            const fields = l.type.list.element.@"struct";
            const m: DataType.Map = .{ .key = fields[0].type, .value = fields[1].type };
            return try b.bindCall(functions.get("map_from_entries"), span, &.{l}, .{ .map = try b.new(m) }, l.nullable);
        }
        return null;
    }

    /// `name` over the elements of a list. `more` are its other arguments.
    fn aggregateList(b: *Binder, name: []const u8, given: Expr, more: []const Expr, span: Span) Error!Expr {
        const candidates = functions.overloads(name);
        if (candidates.len == 0 or candidates[0].kind != .aggregate or std.mem.eql(u8, candidates[0].name, "grouping")) return b.fail(span, "there is no aggregate {s}", .{name});
        const list = if (given.isNull()) constant(.null, try functions.listOf(b.arena, .int32), given.span) else given;
        if (list.type != .list) return b.fail(list.span, "the elements of a list can be put together, not {s}", .{try b.describe(list)});
        const column: Column = .{ .id = b.id(), .name = "x", .type = list.type.list.element };
        var arguments: std.ArrayList(Expr) = .empty;
        try arguments.append(b.arena, .{ .type = column.type, .span = span, .kind = .{ .column = column } });
        for (more) |m| {
            if (m.kind != .constant) return b.fail(m.span, "{s} needs a constant here", .{name});
            try arguments.append(b.arena, m);
        }
        if (std.mem.eql(u8, candidates[0].name, "string_agg")) {
            arguments.items[0] = try b.cast(arguments.items[0], .string, false);
            if (more.len == 0) try arguments.append(b.arena, constant(.{ .bytes = "," }, .string, span));
        }
        const m = try b.match(candidates, name, arguments.items, span);
        const fields = try b.arena.alloc(DataType.Field, m.types.len);
        for (arguments.items, m.types, fields) |*a, t, *f| {
            a.* = try b.cast(a.*, t, false);
            f.* = .{ .name = "", .type = t, .nullable = true };
        }
        return .{ .type = m.result, .nullable = list.nullable or !m.function.never_null, .span = span, .kind = .{ .each = .{
            .op = .aggregate,
            .function = m.function,
            .list = try b.new(list),
            .parameters = try b.arena.dupe(Column, &.{column}),
            .body = try b.new(Expr{ .type = .{ .@"struct" = fields }, .nullable = false, .span = span, .kind = .{ .@"struct" = arguments.items } }),
        } } };
    }

    const EachOp = @FieldType(Expr.Each, "op");
    const each_functions = [_]struct { []const u8, EachOp }{
        .{ "list_transform", .transform }, .{ "array_transform", .transform }, .{ "list_apply", .transform },
        .{ "array_apply", .transform },    .{ "apply", .transform },           .{ "list_filter", .filter },
        .{ "array_filter", .filter },      .{ "filter", .filter },             .{ "list_reduce", .reduce },
        .{ "array_reduce", .reduce },      .{ "reduce", .reduce },
    };

    /// `list_transform(list, LAMBDA x: x + 1)`
    fn bindEach(b: *Binder, op: EachOp, c: ast.Call, name: []const u8, span: Span) Error!Expr {
        const most: usize = if (op == .reduce) 3 else 2;
        if (c.arguments.len < 2 or c.arguments.len > most or c.arguments[1].value.kind != .lambda) {
            return b.fail(span, "{s} takes a list and a LAMBDA{s}, like {s}(list, {s})", .{ name, if (op == .reduce) ", and what to start with" else "", name, if (op == .reduce) "LAMBDA x, y: x + y" else "LAMBDA x: x > 1" });
        }
        const lambda = c.arguments[1].value.kind.lambda;
        var list = try b.bindExpr(c.arguments[0].value);
        if (list.isNull()) list = constant(.null, try functions.listOf(b.arena, .int32), list.span);
        if (list.type != .list) return b.fail(list.span, "{s} takes a list, not {s}", .{ name, try b.describe(list) });
        const least: usize = if (op == .reduce) 2 else 1;
        if (lambda.parameters.len < least or lambda.parameters.len > 2) {
            return b.fail(c.arguments[1].value.span, "the LAMBDA of {s} takes {s}", .{ name, if (op == .reduce) "the result so far and an element" else "an element, and its number if needed" });
        }
        const columns = try b.arena.alloc(Column, lambda.parameters.len);
        for (columns, lambda.parameters, 0..) |*column, n, i| {
            for (lambda.parameters[0..i]) |before| if (same(before.text, n.text)) return b.fail(n.span, "the name {s} is used twice", .{n.text});
            column.* = .{ .id = b.id(), .name = n.text, .type = list.type.list.element };
        }
        if (op != .reduce) {
            if (columns.len == 2) {
                columns[1].type = .int64;
                columns[1].nullable = false;
            }
            var body = try b.lambdaBody(columns, lambda.body.*);
            body = if (op == .filter) try b.bindBoolean(body, "the LAMBDA of a filter") else try b.cast(body, body.type, false);
            return .{
                .type = if (op == .filter) list.type else try functions.listOf(b.arena, body.type),
                .nullable = list.nullable,
                .span = span,
                .kind = .{ .each = .{ .op = op, .list = try b.new(list), .parameters = columns, .body = try b.new(body) } },
            };
        }
        // The result so far, the elements and what comes out are of one type
        var t = list.type.list.element;
        var initial: ?Expr = null;
        if (c.arguments.len == 3) {
            var sides = [_]Expr{ .{ .type = t, .span = list.span, .kind = .{ .column = columns[1] } }, try b.bindExpr(c.arguments[2].value) };
            t = try b.unify(&sides, "the list and what to start with");
            initial = sides[1];
        }
        var body: Expr = undefined;
        for (0..2) |_| {
            for (columns) |*column| column.type = t;
            body = try b.lambdaBody(columns, lambda.body.*);
            if (body.type.eql(t)) break;
            var sides = [_]Expr{ .{ .type = t, .span = list.span, .kind = .{ .column = columns[0] } }, body };
            t = try b.unify(&sides, "the list and the LAMBDA");
        }
        for (columns) |*column| column.type = t;
        body = try b.cast(try b.lambdaBody(columns, lambda.body.*), t, false);
        if (initial) |*i| i.* = try b.cast(i.*, t, false);
        list = try b.cast(list, try functions.listOf(b.arena, t), false);
        return .{ .type = t, .span = span, .kind = .{ .each = .{
            .op = op,
            .list = try b.new(list),
            .parameters = columns,
            .body = try b.new(body),
            .initial = if (initial) |i| try b.new(i) else null,
        } } };
    }

    fn lambdaBody(b: *Binder, parameters: []const Column, body: ast.Expr) Error!Expr {
        const saved = .{ b.scope, b.inside };
        defer b.scope, b.inside = saved;
        const items = try b.arena.alloc(Item, parameters.len);
        for (items, parameters) |*item, c| item.* = .{ .table = &.{}, .column = c };
        var scope: Scope = .{ .parent = b.scope, .depth = if (b.scope) |s| s.depth else 0, .items = items };
        b.scope = &scope;
        b.inside = .lambda;
        return b.bindExpr(body);
    }

    /// What UNNEST in SELECT takes apart
    fn unnestArgument(b: *Binder, c: ast.Call, span: Span) Error!Expr {
        if (b.capture == null or b.clause != .select or b.inside != .none) return b.fail(span, "UNNEST can only stand in the list of SELECT and in FROM, and not within another function", .{});
        if (c.arguments.len != 1 or c.distinct or c.order_by.len > 0 or c.filter != null or c.over != null) return b.fail(span, "UNNEST takes one list", .{});
        b.inside = .unnest;
        defer b.inside = .none;
        return b.bindExpr(c.arguments[0].value);
    }

    /// The column of the elements. A node below makes it.
    fn unnestList(b: *Binder, list: Expr, span: Span) Error!Expr {
        const item = try b.elements(list);
        try b.capture.?.unnests.append(b.arena, item);
        return b.columnExpr(item.column, span);
    }

    fn elements(b: *Binder, list: Expr) Error!Named {
        const e = if (list.isNull()) constant(.null, try functions.listOf(b.arena, .int32), list.span) else list;
        if (e.type != .list) return b.fail(e.span, "UNNEST takes a list, not {s}", .{try b.describe(e)});
        return .{ .column = .{ .id = b.id(), .name = "unnest", .type = e.type.list.element }, .expr = e };
    }

    fn bindArguments(b: *Binder, c: ast.Call) Error![]Expr {
        const out = try b.arena.alloc(Expr, c.arguments.len);
        for (out, c.arguments) |*o, a| o.* = try b.bindExpr(a.value);
        return out;
    }

    /// An aggregate or a window function: computed by a node below, here stands
    /// its column.
    fn collect(b: *Binder, c: ast.Call, name: []const u8, all_candidates: []const functions.Function, span: Span) Error!Expr {
        var candidates = all_candidates;
        const is_window = c.over != null;
        const capture = b.capture orelse return b.fail(span, "{s} cannot stand in {s}{s}", .{ name, b.clause.text(), if (b.clause == .where and !is_window) ". HAVING is for conditions on groups" else "" });
        if (!is_window and candidates[0].kind == .window) return b.fail(span, "{s} needs OVER (...)", .{name});
        switch (b.clause) {
            .select, .order, .qualify => {},
            .having => if (is_window) return b.fail(span, "a window function cannot stand in HAVING. QUALIFY is for conditions on them", .{}),
            else => return b.fail(span, "{s} cannot stand in {s}{s}", .{ name, b.clause.text(), if (b.clause == .where and !is_window) ". HAVING is for conditions on groups" else "" }),
        }
        if (b.inside == .lambda) return b.fail(span, "{s} cannot stand in a LAMBDA", .{name});
        if (b.inside == .aggregate) return b.fail(span, "{s} cannot stand within another aggregate", .{name});
        if (b.inside == .window and is_window) return b.fail(span, "a window function cannot stand within another one", .{});

        const before = b.inside;
        b.inside = if (is_window) .window else .aggregate;
        defer b.inside = before;
        const is_star = c.arguments.len == 1 and c.arguments[0].value.kind == .star and c.arguments[0].value.kind.star.of.len == 0;
        var given: []Expr = &.{};
        if (std.mem.eql(u8, candidates[0].name, "count") and (is_star or c.arguments.len == 0)) {
            if (c.distinct) return b.fail(span, "COUNT(DISTINCT *) is not supported", .{});
            candidates = functions.overloads("count_star");
        } else given = try b.bindArguments(c);

        var order_by: []const Order = if (c.order_by.len > 0) try b.bindOrders(c.order_by) else &.{};
        const aggregate_name = candidates[0].name;
        if (c.within_group.len > 0) {
            const group = try b.bindOrders(c.within_group);
            if (std.mem.startsWith(u8, aggregate_name, "quantile")) {
                if (group.len != 1 or given.len != 1 or group[0].descending) return b.fail(span, "{s} takes a share and one ascending ORDER BY", .{name});
                given = try b.arena.dupe(Expr, &.{ group[0].expr, given[0] });
            } else if (std.mem.eql(u8, aggregate_name, "string_agg")) order_by = group else return b.fail(span, "{s} has no WITHIN GROUP", .{name});
        }
        if (std.mem.eql(u8, aggregate_name, "string_agg") and given.len == 1) {
            given = try b.arena.dupe(Expr, &.{ given[0], constant(.{ .bytes = "," }, .string, span) });
        }
        if (std.mem.eql(u8, aggregate_name, "grouping")) {
            if (given.len == 0 or is_window) return b.fail(span, "GROUPING takes expressions of GROUP BY", .{});
            // Which of the sets this row belongs to: one bit for each argument
            const e: logical.Aggregate = .{ .column = .{ .id = b.id(), .name = "grouping", .type = .int64, .nullable = false }, .function = functions.get("grouping"), .arguments = given };
            try capture.aggregates.append(b.arena, e);
            return b.columnExpr(e.column, span);
        }
        const m = try b.match(candidates, name, given, span);
        for (given, m.types) |*g, t| g.* = try b.cast(g.*, t, false);
        const filter: ?Expr = if (c.filter) |f| try b.bindBoolean(try b.bindExpr(f.*), "FILTER") else null;
        const result: Column = .{ .id = b.id(), .name = m.function.name, .type = m.result, .nullable = m.nullable };
        if (!is_window) {
            if (c.nulls != null) return b.fail(span, "IGNORE NULLS is only for window functions", .{});
            const a: logical.Aggregate = .{ .column = result, .function = m.function, .arguments = given, .distinct = c.distinct, .order_by = order_by, .filter = filter };
            for (capture.aggregates.items) |x| if (sameAggregate(x, a)) return b.columnExpr(x.column, span);
            try capture.aggregates.append(b.arena, a);
            return b.columnExpr(result, span);
        }
        if (order_by.len > 0) return b.fail(span, "ORDER BY among the arguments is not supported with OVER", .{});
        if (m.function.kind == .window and (c.distinct or filter != null)) return b.fail(span, "{s} has no DISTINCT and no FILTER", .{name});
        if (c.nulls != null and (m.function.kind != .window or given.len == 0)) return b.fail(span, "{s} has no IGNORE NULLS", .{name});
        const w = try b.bindWindow(c.over.?, capture, span);
        try capture.windows.append(b.arena, .{
            .column = result,
            .function = m.function,
            .arguments = given,
            .distinct = c.distinct,
            .ignore_nulls = c.nulls == .ignore,
            .filter = filter,
            .partition_by = w.partition_by,
            .order_by = w.order_by,
            .frame = w.frame,
        });
        return b.columnExpr(result, span);
    }

    const BoundWindow = struct { partition_by: []const Expr, order_by: []const Order, frame: logical.WindowCall.Frame };

    fn bindWindow(b: *Binder, over: ast.Call.Over, capture: *const Capture, span: Span) Error!BoundWindow {
        var partition_by: []const ast.Expr = &.{};
        var order_by: []const ast.Order = &.{};
        var frame: ?ast.Window.Frame = null;
        var name: ?ast.Name = switch (over) {
            .name => |n| n,
            .window => |w| blk: {
                partition_by = w.partition_by;
                order_by = w.order_by;
                frame = w.frame;
                break :blk w.base;
            },
        };
        // A window may be made from another one, but not in a circle
        for (0..capture.named_windows.len + 1) |_| {
            const n = name orelse break;
            const base = for (capture.named_windows) |x| {
                if (same(x.name.text, n.text)) break x.window;
            } else return b.fail(n.span, "there is no window {s}", .{n.text});
            if (base.partition_by.len > 0) {
                if (partition_by.len > 0) return b.fail(n.span, "{s} has a PARTITION BY already", .{n.text});
                partition_by = base.partition_by;
            }
            if (base.order_by.len > 0) {
                if (order_by.len > 0) return b.fail(n.span, "{s} has an ORDER BY already", .{n.text});
                order_by = base.order_by;
            }
            if (base.frame) |f| frame = frame orelse f;
            name = base.base;
        } else return b.fail(span, "these windows are made from each other", .{});

        const partitions = try b.bindAll(partition_by);
        for (partitions) |*p| p.* = try b.cast(p.*, p.type, false);
        const by = try b.bindOrders(order_by);
        const f = frame orelse return .{ .partition_by = partitions, .order_by = by, .frame = .{
            .unit = .range,
            .start = .unbounded_preceding,
            .end = if (by.len > 0) .current else .unbounded_following,
        } };
        const start = try b.bindBound(f.start, f, by);
        const end: logical.WindowCall.Bound = if (f.end) |e| try b.bindBound(e, f, by) else .current;
        if (rank(start) > rank(end) or start == .unbounded_following or end == .unbounded_preceding) return b.fail(span, "this window ends before it starts", .{});
        return .{ .partition_by = partitions, .order_by = by, .frame = .{
            .unit = switch (f.unit) {
                .rows => .rows,
                .range => .range,
                .groups => .groups,
            },
            .start = start,
            .end = end,
            .exclude = switch (f.exclude orelse .others) {
                .others => .none,
                .current => .current,
                .group => .group,
                .ties => .ties,
            },
            .range = if (f.unit == .range) try b.bindRange(start, end, by) else null,
        } };
    }

    fn bindRange(b: *Binder, start: logical.WindowCall.Bound, end: logical.WindowCall.Bound, by: []const Order) Error!?logical.WindowCall.Range {
        var limits = [_]?Expr{ null, null };
        for (&limits, [_]logical.WindowCall.Bound{ start, end }) |*l, x| {
            const distance_ = switch (x) {
                .preceding, .following => |e| e,
                else => continue,
            };
            const back = (x == .preceding) != by[0].descending;
            l.* = try b.bindBinary(if (back) .@"-" else .@"+", by[0].expr, distance_, distance_.span);
        }
        const some = limits[0] orelse limits[1] orelse return null;
        const t = if (limits[0] != null and limits[1] != null) try coerce.common(b.arena, limits[0].?, limits[1].?) orelse some.type else some.type;
        for (&limits) |*l| if (l.*) |e| {
            l.* = try b.cast(e, t, false);
        };
        return .{ .key = try b.cast(by[0].expr, t, false), .start = limits[0], .end = limits[1] };
    }

    fn rank(bound_: logical.WindowCall.Bound) u8 {
        return switch (bound_) {
            .unbounded_preceding => 0,
            .preceding => 1,
            .current => 2,
            .following => 3,
            .unbounded_following => 4,
        };
    }

    fn bindBound(b: *Binder, from: ast.Window.Bound, f: ast.Window.Frame, by: []const Order) Error!logical.WindowCall.Bound {
        const value = switch (from) {
            .unbounded_preceding => return .unbounded_preceding,
            .unbounded_following => return .unbounded_following,
            .current => return .current,
            .preceding, .following => |v| v.*,
        };
        var e = try b.bindExpr(value);
        if (f.unit == .range) {
            if (by.len != 1) return b.fail(value.span, "RANGE with a distance needs one ORDER BY", .{});
            const o = coerce.arithmetic(.@"+", by[0].expr, e) orelse return b.fail(value.span, "{s} is no distance between values of {s}", .{ try b.describe(e), try b.describe(by[0].expr) });
            e = try b.cast(e, o.right, false);
        } else {
            if (!coerce.isInteger(e.type)) return b.fail(value.span, "a number of rows is needed, but this is {s}", .{try b.describe(e)});
            e = try b.cast(e, .int64, false);
            if (e.kind == .constant and e.kind.constant.int < 0) return b.fail(value.span, "a number of rows cannot be negative", .{});
        }
        return if (from == .preceding) .{ .preceding = e } else .{ .following = e };
    }

    fn bindOrders(b: *Binder, items: []const ast.Order) Error![]const Order {
        const out = try b.arena.alloc(Order, items.len);
        for (out, items) |*o, item| {
            const e = try b.bindExpr(item.expr);
            o.* = direction(try b.cast(e, e.type, false), item.descending, item.nulls_first);
        }
        return out;
    }

    /// Nulls come last, whatever the direction, as in DuckDB.
    fn direction(e: Expr, descending: ?bool, nulls_first: ?bool) Order {
        return .{ .expr = e, .descending = descending orelse false, .nulls_first = nulls_first orelse false };
    }

    // Subqueries

    fn bindSubquery(b: *Binder, q: *const ast.Query) Error!struct { bound: Bound, outer: []const Id } {
        if (b.inside == .lambda) return b.fail(q.span, "a query cannot stand in a LAMBDA", .{});
        if (b.trying != null) return b.fail(q.span, "a query cannot stand in TRY", .{});
        const saved = .{ b.clause, b.capture, b.inside, b.choice };
        defer b.clause, b.capture, b.inside, b.choice = saved;
        b.choice = null;
        b.capture = null;
        b.inside = .none;
        var frame: Frame = .{ .depth = if (b.scope) |s| s.depth + 1 else 0 };
        try b.frames.append(b.arena, &frame);
        defer _ = b.frames.pop();
        const bound_query = try b.bindQuery(q);
        for (bound_query.columns) |c| try b.use(c.id);
        return .{ .bound = bound_query, .outer = frame.outer.items };
    }

    /// `a IN (SELECT …)`, `a < ALL (SELECT …)`
    fn compareQuery(b: *Binder, operand: ast.Expr, op: ast.Binary, is_all: bool, q: *const ast.Query, span: Span) Error!Expr {
        const operands = if (operand.kind == .row) try b.bindAll(operand.kind.row) else try b.arena.dupe(Expr, &.{try b.bindExpr(operand)});
        const s = try b.bindSubquery(q);
        if (s.bound.columns.len != operands.len) return b.fail(q.span, "this query needs {d} column{s} to compare with, it has {d}", .{ operands.len, if (operands.len == 1) "" else "s", s.bound.columns.len });
        const f = &functions.overloads(@tagName(op))[0];
        // Both sides get the same types, below in a projection of the query
        const values = try b.arena.alloc(Expr, operands.len);
        for (values, operands, s.bound.columns, s.bound.literals) |*v, *o, c, l| {
            const sides = [_]Expr{ o.*, l orelse try b.columnExpr(c, q.span) };
            const t = try coerce.common(b.arena, sides[0], sides[1]) orelse {
                return b.fail(span, "{s} {t} {s} is not possible{s}", .{ try b.describe(sides[0]), op, try b.describe(sides[1]), if (sides[0].type == .string or sides[1].type == .string) ". Text needs a CAST first" else "" });
            };
            o.* = try b.cast(sides[0], t, false);
            v.* = try b.cast(sides[1], t, false);
        }
        const plan = try b.converted(s.bound, values);
        const quantified: std.meta.Child(@TypeOf(&@as(@FieldType(@FieldType(Expr.Subquery, "kind"), "any"), undefined))) = .{ .op = f, .operands = operands };
        return .{ .type = .boolean, .span = span, .kind = .{ .subquery = .{
            .plan = plan.node,
            .columns = plan.columns,
            .outer = s.outer,
            .kind = if (is_all) .{ .all = .{ .op = quantified.op, .operands = quantified.operands } } else .{ .any = .{ .op = quantified.op, .operands = quantified.operands } },
        } } };
    }

    /// The query with `values` instead of its columns, if they differ.
    fn converted(b: *Binder, from: Bound, values: []const Expr) Error!Node.Input {
        const differs = for (values, from.columns) |v, c| {
            if (v.kind != .column or v.kind.column.id != c.id) break true;
        } else false;
        if (!differs) return .{ .node = from.node, .columns = from.columns };
        const items = try b.arena.alloc(Named, values.len);
        const columns = try b.arena.alloc(Column, values.len);
        for (items, columns, values, from.columns) |*item, *c, v, old| {
            c.* = if (v.kind == .column) v.kind.column else .{ .id = b.id(), .name = old.name, .type = v.type, .nullable = v.nullable };
            item.* = .{ .column = c.*, .expr = v };
        }
        return .{ .node = try b.node(.{ .project = .{ .input = from.node, .items = items } }), .columns = columns };
    }

    // Queries

    fn bindQuery(b: *Binder, q: *const ast.Query) Error!Bound {
        const outer_ctes = b.ctes.items.len;
        for (q.with, 0..) |w, i| {
            for (q.with[0..i]) |before| if (same(before.name.text, w.name.text)) return b.fail(w.name.span, "the name {s} is used twice in WITH", .{w.name.text});
            try b.bindWith(w, q.recursive);
        }
        var out = try b.modified(q);
        // The first ones may be needed by the later ones
        var i = b.ctes.items.len;
        while (i > outer_ctes) {
            i -= 1;
            const c = b.ctes.items[i];
            if (c.used) out.node = try b.node(.{ .with = .{ .index = c.index, .name = c.name, .plan = c.bound.?.node, .columns = c.bound.?.columns, .input = out.node } });
        }
        b.ctes.shrinkRetainingCapacity(outer_ctes);
        return out;
    }

    fn bindWith(b: *Binder, w: ast.Query.With, recursive: bool) Error!void {
        const saved = .{ b.scope, b.clause, b.capture, b.inside };
        defer b.scope, b.clause, b.capture, b.inside = saved;
        b.scope = null;
        b.capture = null;
        b.inside = .none;
        const index = b.next_cte;
        b.next_cte += 1;
        const at = b.ctes.items.len;
        // Only so that its own name gives the right message
        if (recursive) try b.ctes.append(b.arena, .{ .name = w.name.text, .index = index, .bound = null });
        var bound_query = (if (recursive) try b.bindRecursive(w, at) else null) orelse try b.bindQuery(w.query);
        b.ctes.shrinkRetainingCapacity(at);
        for (bound_query.columns) |c| try b.use(c.id);
        bound_query.columns = try b.renamed(bound_query.columns, w.columns);
        try b.ctes.append(b.arena, .{ .name = w.name.text, .index = index, .bound = bound_query });
    }

    /// Null if it does not read itself.
    fn bindRecursive(b: *Binder, w: ast.Query.With, at: usize) Error!?Bound {
        const q = w.query;
        if (q.body != .set or q.body.set.op != .@"union" or q.body.set.by_name or q.with.len > 0) return null;
        const items = q.body.set.items;
        const start = if (items.len == 2) items[0] else ast.Query.Body{ .set = .{ .op = .@"union", .all = q.body.set.all, .by_name = false, .items = items[0 .. items.len - 1] } };
        const first = try b.bindBody(start, q.span);
        const columns = try b.arena.dupe(Column, try b.renamed(first.columns, w.columns));
        // Later rows may have nulls where the first ones have none
        for (columns) |*c| c.* = .{ .id = b.id(), .name = c.name, .type = c.type };
        const index = b.next_cte;
        b.next_cte += 1;
        b.ctes.items[at] = .{ .name = w.name.text, .index = index, .bound = .{ .node = first.node, .columns = columns, .literals = first.literals } };
        const step = try b.bindBody(items[items.len - 1], q.span);
        const used = b.ctes.items[at].used;
        b.ctes.items[at].bound = null;
        if (!used) return null;
        if (q.limit != null or q.offset != null or q.order_by != .items or q.order_by.items.len > 0) return b.fail(q.span, "{s} reads itself, so ORDER BY and LIMIT can only stand where it is read", .{w.name.text});
        if (step.columns.len != columns.len) return b.fail(q.span, "the queries have {d} and {d} columns, but need the same number", .{ columns.len, step.columns.len });
        for (first.columns) |c| try b.use(c.id);
        // The first rows say what the types are
        const values = try b.arena.alloc(Expr, columns.len);
        for (values, step.columns, step.literals, columns) |*v, c, l, wanted| v.* = try b.cast(l orelse try b.columnExpr(c, q.span), wanted.type, false);
        const literals = try b.arena.alloc(?Expr, columns.len);
        @memset(literals, null);
        return .{
            .node = try b.node(.{ .recursive = .{
                .index = index,
                .name = w.name.text,
                .all = q.body.set.all,
                .columns = columns,
                .first = .{ .node = first.node, .columns = first.columns },
                .step = try b.converted(step, values),
            } }),
            .columns = columns,
            .literals = literals,
        };
    }

    fn renamed(b: *Binder, columns: []const Column, names: []const ast.Name) Error![]const Column {
        if (names.len == 0) return columns;
        if (names.len > columns.len) return b.fail(names[columns.len].span, "there are {d} names for {d} column{s}", .{ names.len, columns.len, if (columns.len == 1) "" else "s" });
        const out = try b.arena.dupe(Column, columns);
        for (out[0..names.len], names) |*c, n| c.name = n.text;
        return out;
    }

    /// With ORDER BY and LIMIT
    fn modified(b: *Binder, q: *const ast.Query) Error!Bound {
        var out = if (q.body == .select) try b.bindSelect(q.body.select, q.order_by, q.span) else blk: {
            var inner = try b.bindBody(q.body, q.span);
            inner.node = try b.sortOutput(inner, q.order_by);
            break :blk inner;
        };
        if (q.limit != null or q.offset != null) {
            const offset: u64 = if (q.offset) |e| try b.bindCount(e.*, "OFFSET") else 0;
            if (q.is_percent) {
                const e = try b.bindExpr(q.limit.?.*);
                const share = if (e.kind == .constant and coerce.isNumber(e.type)) try b.cast(e, .float64, false) else e;
                if (share.kind != .constant or share.kind.constant != .float or !(share.kind.constant.float >= 0 and share.kind.constant.float <= 100)) return b.fail(q.limit.?.span, "LIMIT needs a number from 0 to 100 before %", .{});
                out.node = try b.percentOf(out.node, share.kind.constant.float, offset, .down, q.limit.?.span);
                return out;
            }
            const limit: ?u64 = if (q.limit) |e| try b.bindCount(e.*, "LIMIT") else null;
            out.node = try b.node(.{ .limit = .{ .input = out.node, .limit = limit, .offset = offset } });
        }
        return out;
    }

    fn bindCount(b: *Binder, e: ast.Expr, what: []const u8) Error!u64 {
        const saved = .{ b.scope, b.clause, b.capture };
        defer b.scope, b.clause, b.capture = saved;
        b.scope = null;
        b.clause = .limit;
        b.capture = null;
        const value = try b.bindExpr(e);
        if (value.kind != .constant or value.kind.constant != .int or !coerce.isInteger(value.type)) return b.fail(e.span, "{s} needs a whole number", .{what});
        return std.math.cast(u64, value.kind.constant.int) orelse b.fail(e.span, "{s} cannot be negative", .{what});
    }

    fn bindBody(b: *Binder, from: ast.Query.Body, span: Span) Error!Bound {
        switch (from) {
            .select => |s| return b.bindSelect(s, .{ .items = &.{} }, span),
            .query => |q| return b.bindQuery(q),
            .values => |rows| return b.bindValues(rows),
            .set => |s| return b.bindSet(s, span),
            .describe => |q| return b.describeQuery(q, span),
            .summarize => |q| return b.summarizeQuery(q),
            .show_tables => {
                const names = try b.tables.names(b.arena);
                const sorted = try b.arena.dupe([]const u8, names);
                std.mem.sort([]const u8, sorted, {}, struct {
                    fn before(_: void, x: []const u8, y: []const u8) bool {
                        return std.mem.lessThan(u8, x, y);
                    }
                }.before);
                const rows = try b.arena.alloc([]const ?[]const u8, sorted.len);
                for (rows, sorted) |*row, name| row.* = try b.arena.dupe(?[]const u8, &.{name});
                return b.texts(&.{"name"}, rows, span);
            },
        }
    }

    /// Rows of text. Null is NULL.
    fn texts(b: *Binder, names: []const []const u8, rows: []const []const ?[]const u8, span: Span) Error!Bound {
        const columns = try b.arena.alloc(Column, names.len);
        for (columns, names) |*c, name| c.* = .{ .id = b.id(), .name = name, .type = .string };
        const out = try b.arena.alloc([]Expr, rows.len);
        for (out, rows) |*cells, row| {
            cells.* = try b.arena.alloc(Expr, names.len);
            for (cells.*, row) |*cell, value| cell.* = .{ .type = .string, .nullable = value == null, .span = span, .kind = .{ .constant = if (value) |v| .{ .bytes = v } else .null } };
        }
        const literals = try b.arena.alloc(?Expr, names.len);
        @memset(literals, null);
        return .{ .node = try b.node(.{ .values = .{ .columns = columns, .rows = out } }), .columns = columns, .literals = literals };
    }

    fn describeQuery(b: *Binder, q: *const ast.Query, span: Span) Error!Bound {
        const inner = try b.bindQuery(q);
        // Of a table it is a promise, of a query only what is known
        const is_table = q.body == .select and q.body.select.items.len == 1 and q.body.select.items[0].expr.kind == .star and q.body.select.from.len == 1 and q.body.select.from[0].kind == .name;
        const rows = try b.arena.alloc([]const ?[]const u8, inner.columns.len);
        for (rows, inner.columns) |*row, c| row.* = try b.arena.dupe(?[]const u8, &.{ c.name, try b.typeName(c.type), if (c.nullable or !is_table) "YES" else "NO", null, null, null });
        return b.texts(&.{ "column_name", "column_type", "null", "key", "default", "extra" }, rows, span);
    }

    /// One pass that calculates everything, and then a row for each column. It
    /// is written in SQL, around the query as it was parsed.
    fn summarizeQuery(b: *Binder, q: *const ast.Query) Error!Bound {
        const inner = try b.bindQuery(q);
        var all: std.Io.Writer.Allocating = .init(b.arena);
        var rows: std.Io.Writer.Allocating = .init(b.arena);
        const names = try b.arena.alloc(ast.Name, inner.columns.len);
        const w = &all.writer;
        const r = &rows.writer;
        for (inner.columns, names, 0..) |c, *name, i| {
            name.* = .{ .text = try std.fmt.allocPrint(b.arena, "c{d}", .{i}), .span = q.span };
            b.summarizeColumn(w, r, c, i) catch |err| return switch (err) {
                error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
            };
        }
        const text = try std.fmt.allocPrint(b.arena, "WITH \"summarized numbers\" AS (SELECT count(*) AS n{s} FROM \"summarized rows\") SELECT * FROM ({s}) ORDER BY i", .{ all.written(), rows.written() });
        const parsed = try sql.parse(b.arena, text);
        std.debug.assert(parsed.errors.len == 0);
        var out = parsed.statements[0].kind.query.*;
        out.span = q.span;
        out.with = try std.mem.concat(b.arena, ast.Query.With, &.{ &.{.{ .name = .{ .text = "summarized rows", .span = q.span }, .columns = names, .materialized = null, .query = q }}, out.with });
        var bound = b.bindQuery(&out) catch |err| {
            // It points into a text that nobody has seen
            if (b.fault) |*fault| fault.span = q.span;
            return err;
        };
        // The number only orders them
        bound.columns = bound.columns[1..];
        bound.literals = bound.literals[1..];
        return bound;
    }

    fn summarizeColumn(b: *Binder, w: *std.Io.Writer, r: *std.Io.Writer, c: Column, i: usize) (Allocator.Error || std.Io.Writer.Error)!void {
        // The mean of a time is taken from its microseconds
        const Way = struct { in: []const u8, out: []const u8 = "", tail: []const u8 = "" };
        const way: ?Way = switch (c.type) {
            .date => .{ .in = "epoch_us(CAST(c{d} AS TIMESTAMP))", .out = "make_timestamp(", .tail = ")" },
            .timestamp => .{ .in = "epoch_us(c{d})", .out = "make_timestamp(", .tail = ")" },
            .timestamp_tz => .{ .in = "epoch_us(c{d})", .out = "timezone('UTC', make_timestamp(", .tail = "))" },
            .time => .{ .in = "epoch_us(DATE '1970-01-01' + c{d})", .out = "CAST(make_timestamp(", .tail = ") AS TIME)" },
            else => if (coerce.isNumber(c.type)) .{ .in = "c{d}" } else null,
        };
        try w.print(", CAST(min(c{d}) AS VARCHAR) AS l{0d}, CAST(max(c{0d}) AS VARCHAR) AS h{0d}, approx_count_distinct(c{0d}) AS u{0d}, count(c{0d}) AS k{0d}", .{i});
        const is_number = coerce.isNumber(c.type);
        var value: []const u8 = "";
        if (way) |x| {
            value = try std.mem.replaceOwned(u8, b.arena, x.in, "{d}", try std.fmt.allocPrint(b.arena, "{d}", .{i}));
            const mean = if (is_number) "avg(CAST({s} AS DOUBLE))" else "CAST(avg({s}) AS BIGINT)";
            try w.print(", CAST({s}{s}{s} AS VARCHAR) AS a{d}", .{ x.out, try std.mem.replaceOwned(u8, b.arena, mean, "{s}", value), x.tail, i });
            for ([_][]const u8{ "0.25", "0.5", "0.75" }, 0..) |share, j| {
                const kind = if (is_number) try b.typeName(c.type) else "BIGINT";
                const at = try std.fmt.allocPrint(b.arena, "{s}CAST(approx_quantile({s}, {s}) AS {s}){s}", .{ x.out, value, share, kind, x.tail });
                const shown = if (c.type == .date) try std.fmt.allocPrint(b.arena, "CAST({s} AS DATE)", .{at}) else at;
                try w.print(", CAST({s} AS VARCHAR) AS q{d}_{d}", .{ shown, j, i });
            }
            if (is_number) try w.print(", CAST(stddev_samp(CAST({s} AS DOUBLE)) AS VARCHAR) AS s{d}", .{ value, i });
        }
        const name = try std.mem.replaceOwned(u8, b.arena, c.name, "'", "''");
        const type_text = try std.mem.replaceOwned(u8, b.arena, try b.typeName(c.type), "'", "''");
        if (i > 0) try r.writeAll(" UNION ALL ");
        try r.print("SELECT {d} AS i, '{s}' AS column_name, '{s}' AS column_type, l{0d} AS min, h{0d} AS max, u{0d} AS approx_unique, ", .{ i, name, type_text });
        if (way != null) try r.print("a{d} AS avg, ", .{i}) else try r.writeAll("CAST(NULL AS VARCHAR) AS avg, ");
        if (is_number) try r.print("s{d} AS std, ", .{i}) else try r.writeAll("CAST(NULL AS VARCHAR) AS std, ");
        for ([_][]const u8{ "q25", "q50", "q75" }, 0..) |q, j| {
            if (way != null) try r.print("q{d}_{d} AS {s}, ", .{ j, i, q }) else try r.print("CAST(NULL AS VARCHAR) AS {s}, ", .{q});
        }
        try r.print("n AS count, CASE WHEN n > 0 THEN CAST(100 * (1 - k{d} / n) AS DECIMAL(9,2)) END AS null_percentage FROM \"summarized numbers\"", .{i});
    }

    fn bindValues(b: *Binder, rows: []const []const ast.Expr) Error!Bound {
        const saved = .{ b.clause, b.capture };
        defer b.clause, b.capture = saved;
        b.clause = .values;
        b.capture = null;
        const width = rows[0].len;
        const out = try b.arena.alloc([]Expr, rows.len);
        for (out, rows) |*o, row| {
            if (row.len != width) return b.fail(row[0].span.to(row[row.len - 1].span), "this row has {d} values, the first one has {d}", .{ row.len, width });
            o.* = try b.bindAll(row);
        }
        const columns = try b.arena.alloc(Column, width);
        const literals = try b.arena.alloc(?Expr, width);
        const cells = try b.arena.alloc(Expr, rows.len);
        for (columns, literals, 0..) |*c, *l, i| {
            for (cells, out) |*cell, row| cell.* = row[i];
            l.* = if (rows.len == 1 and cells[0].is_literal) cells[0] else null;
            const t = try b.unify(cells, "the values of a column");
            var nullable = false;
            for (cells, out) |cell, row| {
                row[i] = cell;
                nullable = nullable or cell.nullable;
            }
            c.* = .{ .id = b.id(), .name = try std.fmt.allocPrint(b.arena, "col{d}", .{i}), .type = t, .nullable = nullable };
        }
        return .{ .node = try b.node(.{ .values = .{ .columns = columns, .rows = out } }), .columns = columns, .literals = literals };
    }

    const no_column: Id = std.math.maxInt(Id);

    /// Gives all the same columns in the same order, with NULL for what one does
    /// not have.
    fn alignByName(b: *Binder, inputs: []Bound, span: Span) Error!void {
        var names: std.ArrayList([]const u8) = .empty;
        for (inputs) |input| for (input.columns, 0..) |c, i| {
            for (input.columns[0..i]) |before| if (same(before.name, c.name)) return b.fail(span, "UNION BY NAME needs names that differ, and {s} is there twice", .{c.name});
            for (names.items) |known| {
                if (same(known, c.name)) break;
            } else try names.append(b.arena, c.name);
        };
        for (inputs) |*input| {
            const columns = try b.arena.alloc(Column, names.items.len);
            const literals = try b.arena.alloc(?Expr, names.items.len);
            for (columns, literals, names.items) |*c, *l, name| {
                for (input.columns, input.literals) |have, value| if (same(have.name, name)) {
                    c.* = have;
                    l.* = value;
                    break;
                } else {
                    // The literal stands for it
                    c.* = .{ .id = no_column, .name = name, .type = .int32 };
                    l.* = .{ .type = .int32, .is_literal = true, .span = span, .kind = .{ .constant = .null } };
                };
            }
            input.columns = columns;
            input.literals = literals;
        }
    }

    fn bindSet(b: *Binder, s: ast.Query.Set, span: Span) Error!Bound {
        if (s.by_name and s.op != .@"union") return b.fail(span, "only UNION goes BY NAME", .{});
        const inputs = try b.arena.alloc(Bound, s.items.len);
        for (inputs, s.items) |*input, item| input.* = try b.bindBody(item, span);
        if (s.by_name) try b.alignByName(inputs, span);
        const width = inputs[0].columns.len;
        for (inputs[1..]) |input| if (input.columns.len != width) {
            return b.fail(span, "the queries have {d} and {d} columns, but need the same number", .{ width, input.columns.len });
        };
        const cells = try b.arena.alloc([]Expr, s.items.len);
        for (cells, inputs) |*c, input| {
            c.* = try b.arena.alloc(Expr, width);
            for (c.*, input.columns, input.literals) |*e, column_, l| {
                try b.use(column_.id);
                e.* = l orelse try b.columnExpr(column_, span);
            }
        }
        const columns = try b.arena.alloc(Column, width);
        const line = try b.arena.alloc(Expr, s.items.len);
        for (columns, inputs[0].columns, 0..) |*c, first, i| {
            var nullable = false;
            for (line, cells) |*e, row| {
                e.* = row[i];
                nullable = nullable or e.nullable;
            }
            const t = try b.unify(line, try std.fmt.allocPrint(b.arena, "the queries' columns {s}", .{first.name}));
            for (line, cells, inputs) |e, row, input| {
                // An untyped literal that kept its type is the column as before
                row[i] = if (e.kind == .constant and input.columns[i].id != no_column and e.type.eql(input.columns[i].type)) try b.columnExpr(input.columns[i], span) else e;
            }
            c.* = .{ .id = b.id(), .name = first.name, .type = t, .nullable = nullable };
        }
        const out = try b.arena.alloc(Node.Input, s.items.len);
        for (out, inputs, cells) |*o, input, row| o.* = try b.converted(input, row);
        const literals = try b.arena.alloc(?Expr, width);
        @memset(literals, null);
        return .{
            .node = try b.node(.{ .set = .{ .op = switch (s.op) {
                .@"union" => .@"union",
                .intersect => .intersect,
                .except => .except,
            }, .all = s.all, .columns = columns, .inputs = out } }),
            .columns = columns,
            .literals = literals,
        };
    }

    /// ORDER BY of what is not a SELECT: only the columns that come out
    fn sortOutput(b: *Binder, from: Bound, order_by: ast.Query.OrderBy) Error!*const Node {
        if (order_by == .items and order_by.items.len == 0) return from.node;
        const saved = .{ b.scope, b.clause, b.capture };
        defer b.scope, b.clause, b.capture = saved;
        const items = try b.arena.alloc(Item, from.columns.len);
        for (items, from.columns) |*item, c| item.* = .{ .table = &.{}, .column = c };
        var scope: Scope = .{ .parent = b.scope, .depth = if (b.scope) |s| s.depth + 1 else 0, .items = items };
        b.scope = &scope;
        b.clause = .order;
        b.capture = null;
        var by: std.ArrayList(Order) = .empty;
        switch (order_by) {
            .all => |o| for (from.columns) |c| try by.append(b.arena, direction(try b.columnExpr(c, .{ .start = 0, .end = 0 }), o.descending, o.nulls_first)),
            .items => |list| for (list) |o| {
                const e = if (try b.ordinal(o.expr, from.columns.len)) |i| try b.columnExpr(from.columns[i], o.expr.span) else try b.bindExpr(o.expr);
                try by.append(b.arena, direction(e, o.descending, o.nulls_first));
            },
        }
        return b.node(.{ .sort = .{ .input = from.node, .by = by.items } });
    }

    /// `ORDER BY 2`
    fn ordinal(b: *Binder, e: ast.Expr, width: usize) Error!?usize {
        if (e.kind != .integer) return null;
        const n = std.fmt.parseInt(usize, e.kind.integer, 10) catch 0;
        if (n == 0 or n > width) return b.fail(e.span, "there is no column {s}, the result has {d}", .{ e.kind.integer, width });
        return n - 1;
    }

    // SELECT

    fn bindSelect(b: *Binder, s: *const ast.Select, order_by: ast.Query.OrderBy, span: Span) Error!Bound {
        const saved = .{ b.scope, b.clause, b.capture, b.inside };
        defer b.scope, b.clause, b.capture, b.inside = saved;
        b.capture = null;
        b.inside = .none;

        var from = try b.fromClause(s.from);
        if (s.sample) |x| from.node = try b.sampled(from.node, x);
        var scope: Scope = .{ .parent = b.scope, .depth = if (b.scope) |outer| outer.depth + 1 else 0, .items = from.items };
        b.scope = &scope;
        // Known without their expressions, for the message
        var capture: Capture = .{ .named_windows = s.windows };
        if (s.where) |w| {
            for (s.items) |item| if (item.alias) |a| try capture.aliases.append(b.arena, .{ .column = .{ .id = 0, .name = a.text, .type = .int32 }, .expr = undefined });
            b.capture = &capture;
            b.clause = .where;
            from.node = try b.node(.{ .filter = .{ .input = from.node, .predicate = try b.bindCondition(w.*, "WHERE") } });
            capture.aliases = .empty;
        }
        b.capture = &capture;

        b.clause = .select;
        var items: std.ArrayList(Named) = .empty;
        for (s.items) |item| {
            if (item.expr.kind == .star) {
                try b.bindStar(item.expr.kind.star, item.expr.span, &scope, &items);
                continue;
            }
            if (item.expr.kind == .call and item.expr.kind.call.name.len == 1 and same(item.expr.kind.call.name[0].text, "unnest")) {
                const from_list = try b.unnestArgument(item.expr.kind.call, item.expr.span);
                // The fields of a struct become columns
                if (from_list.type == .@"struct") {
                    for (from_list.type.@"struct") |f| {
                        const e = try b.bindField(from_list, .{ .text = f.name, .span = item.expr.span });
                        try items.append(b.arena, .{ .expr = e, .column = .{ .id = 0, .name = f.name, .type = e.type, .nullable = e.nullable } });
                    }
                } else {
                    const e = try b.unnestList(from_list, item.expr.span);
                    try items.append(b.arena, .{ .expr = e, .column = .{ .id = 0, .name = if (item.alias) |a| a.text else "unnest", .type = e.type, .nullable = e.nullable } });
                }
                continue;
            }
            try b.bindEvery(item.expr, item.alias, &items);
        }
        // Only now, so that they do not see each other
        for (items.items, 0..) |item, i| {
            const again = for (items.items[0..i]) |before| {
                if (same(before.column.name, item.column.name)) break true;
            } else false;
            if (!again) try capture.aliases.append(b.arena, item);
        }

        b.clause = .group;
        const groups = try b.bindGrouping(s.group_by, items.items, &capture);
        for (groups.keys) |k| if (try capture.hasUnnest(b.arena, k.expr)) return b.fail(k.expr.span, "GROUP BY cannot use UNNEST of the same SELECT. Put UNNEST in FROM", .{});
        capture.groups = groups.keys;
        b.clause = .having;
        var having: ?Expr = if (s.having) |e| try b.bindCondition(e.*, "HAVING") else null;
        b.clause = .qualify;
        var qualify: ?Expr = if (s.qualify) |e| try b.bindCondition(e.*, "QUALIFY") else null;
        b.clause = .select;
        const on = if (s.distinct) |on| try b.bindAll(on) else &[_]Expr{};
        b.clause = .order;
        var by: std.ArrayList(Order) = .empty;
        switch (order_by) {
            .all => |o| for (items.items) |item| try by.append(b.arena, direction(item.expr, o.descending, o.nulls_first)),
            .items => |list| for (list) |o| {
                const e = if (try b.ordinal(o.expr, items.items.len)) |i| items.items[i].expr else try b.orderExpr(o.expr, &capture);
                try by.append(b.arena, direction(e, o.descending, o.nulls_first));
            },
        }

        // Groups
        const has_groups = groups.keys.len > 0 or groups.sets.len > 0;
        if (has_groups or capture.aggregates.items.len > 0 or having != null) {
            const r: Regroup = .{ .b = b, .scope = &scope, .keys = groups.keys, .capture = &capture, .explicit = has_groups, .nulls = for (groups.keys) |k| {
                if (k.column.nullable and !k.expr.nullable) break true;
            } else false };
            for (items.items) |*item| item.expr = try r.expr(item.expr);
            if (having) |*e| e.* = try r.expr(e.*);
            if (qualify) |*e| e.* = try r.expr(e.*);
            for (@constCast(on)) |*e| e.* = try r.expr(e.*);
            for (by.items) |*o| o.expr = try r.expr(o.expr);
            for (capture.windows.items) |*w| w.* = try r.window(w.*);
            for (capture.unnests.items) |*u| u.expr = try r.expr(u.expr);
            for (capture.aggregates.items) |a| if (std.mem.eql(u8, a.function.name, "grouping")) for (a.arguments) |e| {
                const is_key = for (groups.keys) |k| {
                    if (sameExpr(k.expr, e)) break true;
                } else false;
                if (!is_key) return b.fail(e.span, "GROUPING takes expressions of GROUP BY, this is none", .{});
            };
            var sets = groups.sets;
            if (!has_groups) sets = &.{&.{}};
            from.node = try b.node(.{ .aggregate = .{ .input = from.node, .keys = groups.keys, .sets = sets, .calls = capture.aggregates.items } });
        }
        if (having) |e| from.node = try b.node(.{ .filter = .{ .input = from.node, .predicate = e } });
        if (capture.windows.items.len > 0) from.node = try b.node(.{ .window = .{ .input = from.node, .calls = capture.windows.items } });
        if (qualify) |e| {
            if (capture.windows.items.len == 0) return b.fail(s.qualify.?.span, "QUALIFY needs a window function. HAVING and WHERE are for the rest", .{});
            from.node = try b.node(.{ .filter = .{ .input = from.node, .predicate = e } });
        }

        if (capture.unnests.items.len > 0) from.node = try b.node(.{ .unnest = .{ .input = from.node, .items = capture.unnests.items } });

        // The result
        const columns = try b.arena.alloc(Column, items.items.len);
        const literals = try b.arena.alloc(?Expr, items.items.len);
        for (items.items, columns, literals, 0..) |*item, *c, *l, i| {
            l.* = if (item.expr.is_literal) item.expr else null;
            item.expr.is_literal = false;
            // A column that is there twice becomes two: ROLLUP can take one of them away
            const again = item.expr.kind == .column and for (columns[0..i]) |before| {
                if (before.id == item.expr.kind.column.id) break true;
            } else false;
            c.* = .{ .id = if (item.expr.kind == .column and !again) item.expr.kind.column.id else b.id(), .name = item.column.name, .type = item.expr.type, .nullable = item.expr.nullable };
            item.column = c.*;
        }
        // What only ORDER BY and DISTINCT ON need goes along, and is dropped at the end
        const width = items.items.len;
        for (by.items) |*o| o.expr = try b.resultColumn(&items, o.expr);
        const on_columns = try b.arena.alloc(Expr, on.len);
        for (on_columns, on) |*o, e| o.* = try b.resultColumn(&items, e);
        if (s.distinct != null and on.len == 0 and items.items.len > width) {
            return b.fail(items.items[width].expr.span, "with DISTINCT, ORDER BY can only use what is selected", .{});
        }
        var out = try b.node(.{ .project = .{ .input = from.node, .items = items.items } });
        if (s.distinct != null and on.len == 0) out = try b.node(.{ .distinct = .{ .input = out, .on = &.{}, .columns = columns } });
        if (by.items.len > 0) out = try b.node(.{ .sort = .{ .input = out, .by = by.items } });
        if (on.len > 0) out = try b.node(.{ .distinct = .{ .input = out, .on = on_columns, .columns = columns } });
        if (items.items.len > width) {
            const kept = try b.arena.alloc(Named, width);
            for (kept, columns) |*k, c| k.* = .{ .column = c, .expr = try b.columnExpr(c, span) };
            out = try b.node(.{ .project = .{ .input = out, .items = kept } });
        }
        return .{ .node = out, .columns = columns, .literals = literals };
    }

    /// The column of the result that is `e`, added if there is none
    fn resultColumn(b: *Binder, items: *std.ArrayList(Named), e: Expr) Error!Expr {
        for (items.items) |item| if (sameExpr(item.expr, e)) return b.columnExpr(item.column, e.span);
        var added = e;
        added.is_literal = false;
        const c: Column = if (e.kind == .column) e.kind.column else .{ .id = b.id(), .name = "order", .type = e.type, .nullable = e.nullable };
        try items.append(b.arena, .{ .column = c, .expr = added });
        return b.columnExpr(c, e.span);
    }

    /// A name alone means a column of the result first
    fn orderExpr(b: *Binder, e: ast.Expr, capture: *const Capture) Error!Expr {
        if (e.kind == .column and e.kind.column.len == 1) for (capture.aliases.items) |a| if (same(a.column.name, e.kind.column[0].text)) {
            var out = a.expr;
            out.span = e.span;
            return out;
        };
        return b.bindExpr(e);
    }

    /// How a column without an alias is called
    fn nameOf(b: *Binder, e: ast.Expr) Error![]const u8 {
        switch (e.kind) {
            .column => |path| return path[path.len - 1].text,
            .field => |f| return f.name.text,
            .cast => |c| if (c.operand.kind == .column) return b.nameOf(c.operand.*),
            else => {},
        }
        var out: std.Io.Writer.Allocating = .init(b.arena);
        sql.print.expression(&out.writer, e) catch return error.OutOfMemory;
        return out.written();
    }

    fn bindStar(b: *Binder, s: ast.Expr.Star, span: Span, scope: *const Scope, out: *std.ArrayList(Named)) Error!void {
        if (scope.items.len == 0) return b.fail(span, "* needs a FROM", .{});
        const first = out.items.len;
        const seen = try b.arena.alloc(bool, s.exclude.len + s.replace.len + s.rename.len);
        @memset(seen, false);
        const like: ?types.regex.Regex = if (s.like) |l| (if (l.kind == .similar) try b.compilePattern(l.pattern, span) else null) else null;
        next: for (scope.items) |item| {
            if (if (s.of.len > 0) !matchesTable(item, s.of) else item.hidden) continue;
            for (s.exclude, 0..) |n, i| if (same(n.text, item.column.name)) {
                seen[i] = true;
                continue :next;
            };
            if (s.like) |l| {
                const is_like = switch (l.kind) {
                    .like => types.like.like(item.column.name, l.pattern, ""),
                    .glob => types.like.glob(item.column.name, l.pattern),
                    .similar => try b.matches(&like.?, item.column.name, true, &.{}, span),
                    .ilike => blk: {
                        var texts_: [2]std.ArrayList(u8) = .{ .empty, .empty };
                        for (&texts_, [_][]const u8{ item.column.name, l.pattern }) |*to, from| try types.like.changeCase(b.arena, to, from, .lower);
                        break :blk types.like.like(texts_[0].items, texts_[1].items, "");
                    },
                };
                if (is_like == l.negated) continue;
            }
            var c = item.column;
            var e = try b.columnExpr(c, span);
            for (s.replace, s.exclude.len..) |r, i| if (same(r.name.text, item.column.name)) {
                seen[i] = true;
                e = try b.bindExpr(r.value);
                c = .{ .id = 0, .name = item.column.name, .type = e.type, .nullable = e.nullable };
            };
            for (s.rename, s.exclude.len + s.replace.len..) |r, i| if (same(r.from.text, item.column.name)) {
                seen[i] = true;
                c.name = r.to.text;
            };
            try out.append(b.arena, .{ .column = c, .expr = e });
        }
        for (seen, 0..) |was, i| if (!was) {
            const n = if (i < s.exclude.len) s.exclude[i] else if (i < s.exclude.len + s.replace.len) s.replace[i - s.exclude.len].name else s.rename[i - s.exclude.len - s.replace.len].from;
            return b.fail(n.span, "there is no column {s} in *", .{n.text});
        };
        if (out.items.len == first) {
            if (s.exclude.len > 0 or s.like != null) return b.fail(span, "nothing is left of *", .{});
            return b.fail(span, "there is no table {s} in FROM", .{try b.pathText(s.of)});
        }
    }

    // GROUP BY

    const Groups = struct { keys: []const Named, sets: []const []const usize };

    fn bindGrouping(b: *Binder, from: ast.Select.Grouping, items: []const Named, capture: *const Capture) Error!Groups {
        var keys: std.ArrayList(Named) = .empty;
        const g: GroupBuilder = .{ .b = b, .items = items, .capture = capture, .keys = &keys };
        switch (from) {
            .all => {
                var one: std.ArrayList(usize) = .empty;
                for (items) |item| if (!uses(item.expr, capture, .any)) try one.append(b.arena, try g.key(item.expr));
                return .{ .keys = keys.items, .sets = try b.arena.dupe([]const usize, &.{one.items}) };
            },
            .items => |list| {
                if (list.len == 0) return .{ .keys = &.{}, .sets = &.{} };
                // `a, ROLLUP (b)`: every set of the one with every set of the other
                var sets: []const []const usize = &.{&.{}};
                for (list) |item| {
                    const next = try g.sets(item);
                    if (sets.len * next.len > 4096) return b.fail(groupSpan(item), "these are more than 4096 grouping sets", .{});
                    var product: std.ArrayList([]const usize) = .empty;
                    for (sets) |x| for (next) |y| {
                        var both: std.ArrayList(usize) = .empty;
                        for ([_][]const usize{ x, y }) |half| for (half) |k| if (std.mem.indexOfScalar(usize, both.items, k) == null) try both.append(b.arena, k);
                        try product.append(b.arena, both.items);
                    };
                    sets = product.items;
                }
                for (keys.items, 0..) |*k, i| for (sets) |one| if (std.mem.indexOfScalar(usize, one, i) == null) {
                    k.column.nullable = true;
                };
                return .{ .keys = keys.items, .sets = sets };
            },
        }
    }

    fn groupSpan(g: ast.Select.Group) Span {
        return switch (g) {
            .expr => |e| e.span,
            .rollup, .cube => |list| list[0].span.to(list[list.len - 1].span),
            .sets => |list| groupSpan(list[0]),
            .empty => .{ .start = 0, .end = 0 },
        };
    }

    const GroupBuilder = struct {
        b: *Binder,
        items: []const Named,
        capture: *const Capture,
        keys: *std.ArrayList(Named),

        /// The index of a key, added if it is new
        fn key(g: GroupBuilder, from: Expr) Error!usize {
            if (uses(from, g.capture, .any)) return g.b.fail(from.span, "an aggregate or window function cannot stand in GROUP BY", .{});
            for (g.keys.items, 0..) |k, i| if (sameExpr(k.expr, from)) return i;
            var e = from;
            e.is_literal = false;
            // A plain column stays the same one
            const c: Column = if (e.kind == .column) e.kind.column else .{ .id = g.b.id(), .name = "key", .type = e.type, .nullable = e.nullable };
            try g.keys.append(g.b.arena, .{ .column = c, .expr = e });
            return g.keys.items.len - 1;
        }

        /// `(a, b)` are two keys
        fn part(g: GroupBuilder, e: ast.Expr) Error![]const usize {
            var out: std.ArrayList(usize) = .empty;
            for (if (e.kind == .row) e.kind.row else &[_]ast.Expr{e}) |item| {
                const bound_expr = if (try g.b.ordinal(item, g.items.len)) |i| g.items[i].expr else try g.b.bindExpr(item);
                var spanned = bound_expr;
                spanned.span = item.span;
                try out.append(g.b.arena, try g.key(spanned));
            }
            return out.items;
        }

        fn sets(g: GroupBuilder, from: ast.Select.Group) Error![]const []const usize {
            const arena = g.b.arena;
            var out: std.ArrayList([]const usize) = .empty;
            switch (from) {
                .empty => try out.append(arena, &.{}),
                .expr => |e| try out.append(arena, try g.part(e)),
                .sets => |list| for (list) |item| try out.appendSlice(arena, try g.sets(item)),
                .rollup => |list| {
                    var all_keys: std.ArrayList(usize) = .empty;
                    try out.append(arena, &.{});
                    for (list) |e| {
                        try all_keys.appendSlice(arena, try g.part(e));
                        try out.append(arena, try arena.dupe(usize, all_keys.items));
                    }
                    std.mem.reverse([]const usize, out.items);
                },
                .cube => |list| {
                    if (list.len > 12) return g.b.fail(groupSpan(from), "CUBE takes 12 expressions at most", .{});
                    const parts = try arena.alloc([]const usize, list.len);
                    for (parts, list) |*p, e| p.* = try g.part(e);
                    var mask: usize = @as(usize, 1) << @intCast(list.len);
                    while (mask > 0) {
                        mask -= 1;
                        var one: std.ArrayList(usize) = .empty;
                        for (parts, 0..) |p, i| if (mask >> @intCast(list.len - 1 - i) & 1 == 1) try one.appendSlice(arena, p);
                        try out.append(arena, one.items);
                    }
                },
            }
            return out.items;
        }
    };

    /// Rewrites expressions so that they use what comes out of the groups.
    const Regroup = struct {
        b: *Binder,
        scope: *const Scope,
        keys: []const Named,
        capture: *const Capture,
        explicit: bool,
        /// Some rows have nulls in place of keys
        nulls: bool,

        fn expr(r: Regroup, e: Expr) Error!Expr {
            for (r.keys) |k| if (sameExpr(k.expr, e)) {
                var out = try r.b.columnExpr(k.column, e.span);
                out.is_literal = e.is_literal;
                return out;
            };
            var out = e;
            if (r.nulls) switch (e.kind) {
                .constant, .column, .is_null, .distinct, .@"struct", .list, .map, .each, .subquery => {},
                .call => |c| out.nullable = !c.function.never_null,
                else => out.nullable = true,
            };
            switch (e.kind) {
                .constant => {},
                .column => |c| if (r.scope.has(c.id)) return r.missing(c.name, e.span),
                .cast => |c| out.kind.cast.operand = try r.pointer(c.operand),
                .call => |c| out.kind.call.arguments = try r.list(c.arguments),
                .@"and" => |items| out.kind = .{ .@"and" = try r.list(items) },
                .@"or" => |items| out.kind = .{ .@"or" = try r.list(items) },
                .not => |x| out.kind = .{ .not = try r.pointer(x) },
                .is_null => |x| out.kind = .{ .is_null = try r.pointer(x) },
                .distinct => |d| {
                    out.kind.distinct.left = try r.pointer(d.left);
                    out.kind.distinct.right = try r.pointer(d.right);
                },
                .in => |i| out.kind = .{ .in = .{ .operand = try r.pointer(i.operand), .items = try r.list(i.items) } },
                .case => |c| {
                    const branches = try r.b.arena.alloc(Expr.Branch, c.branches.len);
                    for (branches, c.branches) |*x, y| x.* = .{ .when = try r.expr(y.when), .then = try r.expr(y.then) };
                    out.kind = .{ .case = .{ .branches = branches, .otherwise = try r.pointer(c.otherwise) } };
                },
                .@"struct" => |items| out.kind = .{ .@"struct" = try r.list(items) },
                .list => |items| out.kind = .{ .list = try r.list(items) },
                .map => |pairs| {
                    const list_ = try r.b.arena.alloc(Expr.Pair, pairs.len);
                    for (list_, pairs) |*x, y| x.* = .{ .key = try r.expr(y.key), .value = try r.expr(y.value) };
                    out.kind = .{ .map = list_ };
                },
                .field => |f| out.kind.field.operand = try r.pointer(f.operand),
                .each => |x| {
                    out.nullable = true;
                    out.kind.each.list = try r.pointer(x.list);
                    out.kind.each.body = try r.pointer(x.body);
                    if (x.initial) |i| out.kind.each.initial = try r.pointer(i);
                },
                .subquery => |s| {
                    for (s.outer) |id_| for (r.scope.items) |item| {
                        if (item.column.id == id_ and !r.isKey(id_)) return r.missing(item.column.name, e.span);
                    };
                    switch (s.kind) {
                        .scalar, .exists => {},
                        .any => |x| out.kind.subquery.kind.any.operands = try r.list(x.operands),
                        .all => |x| out.kind.subquery.kind.all.operands = try r.list(x.operands),
                    }
                },
            }
            return out;
        }

        fn isKey(r: Regroup, id_: Id) bool {
            for (r.keys) |k| if (k.column.id == id_) return true;
            return false;
        }

        fn missing(r: Regroup, name: []const u8, span: Span) Error {
            if (!r.explicit) return r.b.fail(span, "{s} has a value for each row, but the aggregates give one row for all. Add GROUP BY {s}, or put it in an aggregate", .{ name, name });
            return r.b.fail(span, "{s} is not in GROUP BY. Add it there, or put it in an aggregate like ANY_VALUE({s})", .{ name, name });
        }

        fn pointer(r: Regroup, e: *const Expr) Error!*const Expr {
            return r.b.new(try r.expr(e.*));
        }

        fn list(r: Regroup, items: []const Expr) Error![]const Expr {
            const out = try r.b.arena.alloc(Expr, items.len);
            for (out, items) |*o, e| o.* = try r.expr(e);
            return out;
        }

        fn window(r: Regroup, w: logical.WindowCall) Error!logical.WindowCall {
            var out = w;
            out.arguments = try r.list(w.arguments);
            out.partition_by = try r.list(w.partition_by);
            const by = try r.b.arena.dupe(Order, w.order_by);
            for (by) |*o| o.expr = try r.expr(o.expr);
            out.order_by = by;
            if (w.filter) |f| out.filter = try r.expr(f);
            for ([_]*logical.WindowCall.Bound{ &out.frame.start, &out.frame.end }) |x| switch (x.*) {
                .preceding, .following => |*e| e.* = try r.expr(e.*),
                else => {},
            };
            if (out.frame.range) |*range| {
                range.key = try r.expr(range.key);
                if (range.start) |*e| e.* = try r.expr(e.*);
                if (range.end) |*e| e.* = try r.expr(e.*);
            }
            return out;
        }
    };

    /// Whether an aggregate or window function is in it
    fn uses(e: Expr, capture: *const Capture, what: enum { any, windows }) bool {
        const any = struct {
            fn of(items: []const Expr, c: *const Capture, w: @TypeOf(what)) bool {
                for (items) |i| if (uses(i, c, w)) return true;
                return false;
            }
        }.of;
        return switch (e.kind) {
            .constant => false,
            .column => |c| capture.isWindow(c.id) or what == .any and capture.isAggregate(c.id),
            .cast => |c| uses(c.operand.*, capture, what),
            .call => |c| any(c.arguments, capture, what),
            .@"and", .@"or", .@"struct", .list => |items| any(items, capture, what),
            .not, .is_null => |x| uses(x.*, capture, what),
            .distinct => |d| uses(d.left.*, capture, what) or uses(d.right.*, capture, what),
            .in => |i| uses(i.operand.*, capture, what) or any(i.items, capture, what),
            .case => |c| for (c.branches) |x| {
                if (uses(x.when, capture, what) or uses(x.then, capture, what)) break true;
            } else uses(c.otherwise.*, capture, what),
            .map => |pairs| for (pairs) |p| {
                if (uses(p.key, capture, what) or uses(p.value, capture, what)) break true;
            } else false,
            .field => |f| uses(f.operand.*, capture, what),
            .each => |x| uses(x.list.*, capture, what) or uses(x.body.*, capture, what) or if (x.initial) |i| uses(i.*, capture, what) else false,
            .subquery => |s| switch (s.kind) {
                .scalar, .exists => false,
                .any => |x| any(x.operands, capture, what),
                .all => |x| any(x.operands, capture, what),
            },
        };
    }

    // FROM

    const From = struct { node: *const Node, items: []const Item };

    fn fromClause(b: *Binder, tables: []const ast.Table) Error!From {
        if (tables.len == 0) return .{ .node = try b.node(.one), .items = &.{} };
        var out = try b.bindTable(tables[0]);
        for (tables[1..]) |t| {
            const right, const lateral = try b.bindBeside(out, t);
            out = .{
                .node = try b.node(.{ .join = .{ .left = out.node, .right = right.node, .kind = .cross, .condition = null, .lateral = lateral } }),
                .items = try b.together(out.items, right.items, t.span),
            };
        }
        return out;
    }

    /// A query or function may use the columns of what stands left of it, with or
    /// without the word LATERAL.
    fn bindBeside(b: *Binder, left: From, t: ast.Table) Error!struct { From, bool } {
        const saved = b.scope;
        defer b.scope = saved;
        var scope: Scope = .{ .parent = saved, .depth = if (saved) |s| s.depth + 1 else 0, .items = left.items };
        b.scope = &scope;
        var frame: Frame = .{ .depth = scope.depth + 1 };
        try b.frames.append(b.arena, &frame);
        defer _ = b.frames.pop();
        var right = try b.bindTable(t);
        for (frame.outer.items) |id_| {
            if (scope.has(id_)) break;
        } else return .{ right, false };
        // A column that only passes through must not be the one of the left side
        var columns: std.ArrayList(Named) = .empty;
        const items = try b.arena.dupe(Item, right.items);
        for (items) |*item| {
            const known = for (columns.items) |c| {
                if (c.expr.kind.column.id == item.column.id) break c.column.id;
            } else null;
            const again = known orelse b.id();
            if (known == null) {
                var c = item.column;
                c.id = again;
                try columns.append(b.arena, .{ .column = c, .expr = try b.columnExpr(item.column, t.span) });
            }
            item.column.id = again;
        }
        right = .{ .node = try b.node(.{ .project = .{ .input = right.node, .items = columns.items } }), .items = items };
        return .{ right, true };
    }

    fn sameTable(x: []const []const u8, y: []const []const u8) bool {
        if (x.len != y.len or x.len == 0) return false;
        for (x, y) |p, q| if (!same(p, q)) return false;
        return true;
    }

    fn together(b: *Binder, left: []const Item, right: []const Item, span: Span) Error![]const Item {
        var last: []const []const u8 = &.{};
        for (right) |r| {
            if (sameTable(r.table, last)) continue;
            last = r.table;
            for (left) |l| if (sameTable(l.table, r.table)) return b.fail(span, "the table {s} is there twice. Give one of them another name with AS", .{r.table[r.table.len - 1]});
        }
        return std.mem.concat(b.arena, Item, &.{ left, right });
    }

    fn bindTable(b: *Binder, t: ast.Table) Error!From {
        var out = try b.wholeTable(t);
        if (t.sample) |s| out.node = try b.sampled(out.node, s);
        return out;
    }

    fn wholeTable(b: *Binder, t: ast.Table) Error!From {
        if (t.ordinality and !same(t.kind.function.name[t.kind.function.name.len - 1].text, "unnest")) return b.fail(t.span, "WITH ORDINALITY is only for UNNEST", .{});
        switch (t.kind) {
            .join => |j| {
                const out = try b.bindJoin(j, t.span);
                if (t.alias == null) return out;
                const columns = try b.arena.alloc(Column, out.items.len);
                var n: usize = 0;
                for (out.items) |item| if (!item.hidden) {
                    columns[n] = item.column;
                    n += 1;
                };
                return b.aliased(out.node, columns[0..n], t, &.{});
            },
            .query => |q| {
                const bound_query = try b.bindQuery(q);
                return b.aliased(bound_query.node, bound_query.columns, t, &.{});
            },
            .file => |path| return b.tableFunction(t, .{ .name = null, .arguments = &.{.{ .value = .{ .bytes = path } }} }, &.{}),
            .function => |c| {
                if (c.distinct or c.order_by.len > 0 or c.within_group.len > 0 or c.nulls != null or c.filter != null or c.over != null) return b.fail(t.span, "a table function takes only arguments", .{});
                if (c.name.len == 1 and same(c.name[0].text, "unnest")) return b.unnestTable(c, t);
                const arguments = try b.arena.alloc(catalog.Request.Argument, c.arguments.len);
                for (arguments, c.arguments) |*out, a| {
                    var name = a.name;
                    var value = a.value;
                    // There are no columns here, so `header = true` is an option
                    if (name == null and value.kind == .binary and value.kind.binary.op == .@"=" and value.kind.binary.left.kind == .column and value.kind.binary.left.kind.column.len == 1) {
                        name = value.kind.binary.left.kind.column[0];
                        value = value.kind.binary.right.*;
                    }
                    out.* = .{ .name = if (name) |n| n.text else null, .value = try b.constantValue(try b.bindExpr(value)) };
                }
                return b.tableFunction(t, .{ .name = c.name[c.name.len - 1].text, .arguments = arguments }, c.name);
            },
            .name => |path| {
                if (path.len == 1) {
                    var i = b.ctes.items.len;
                    while (i > 0) {
                        i -= 1;
                        const c = &b.ctes.items[i];
                        if (!same(c.name, path[0].text)) continue;
                        const from = c.bound orelse return b.fail(t.span, "{s} reads itself. That needs WITH RECURSIVE {s} AS (first rows UNION [ALL] next rows)", .{ c.name, c.name });
                        c.used = true;
                        const columns = try b.arena.dupe(Column, from.columns);
                        for (columns) |*x| x.id = b.id();
                        return b.aliased(try b.node(.{ .cte = .{ .index = c.index, .name = c.name, .columns = columns } }), columns, t, path);
                    }
                }
                const parts = try b.arena.alloc([]const u8, path.len);
                for (parts, path) |*p, n| p.* = n.text;
                var version: ?i64 = null;
                if (t.version) |expr| {
                    version = switch (expr.kind) {
                        .integer => std.fmt.parseInt(i64, expr.kind.integer, 10) catch return b.fail(expr.span, "VERSION AS OF needs a snapshot id", .{}),
                        else => return b.fail(expr.span, "VERSION AS OF needs a snapshot id", .{}),
                    };
                }
                const found = try b.tables.tableAt(b.arena, parts, version) orelse {
                    if (version) |v| if (try b.tables.tableAt(b.arena, parts, null)) |latest| {
                        if (latest.view) |view| return b.bindView(latest.name, view, t, path);
                        return b.fail(t.version.?.span, "the table {s} has no snapshot {d}", .{ try b.pathText(path), v });
                    };
                    var names: std.ArrayList([]const u8) = .empty;
                    try names.appendSlice(b.arena, try b.tables.names(b.arena));
                    for (b.ctes.items) |c| try names.append(b.arena, c.name);
                    return b.fail(pathSpan(path), "there is no table {s}{s}", .{ try b.pathText(path), try b.hint(path[path.len - 1].text, names.items) });
                };
                if (found.view) |view| return b.bindView(found.name, view, t, path);
                return b.bindScan(found, t, path);
            },
        }
    }

    /// Binds the query of a view, which sees nothing of the query around it.
    fn bindView(b: *Binder, name: []const u8, view: catalog.View, t: ast.Table, path: ast.Path) Error!From {
        const span = pathSpan(path);
        if (t.version != null) return b.fail(span, "{s} is a view, and a view has no versions", .{name});
        for (b.views.items) |open| if (same(open, name)) return b.fail(span, "{s} would read itself", .{name});
        if (b.views.items.len == max_views) return b.fail(span, "views are nested more than {d} levels deep", .{max_views});
        const text = view.sql orelse return b.fail(span, "the view {s} is written in the SQL of another engine", .{name});
        const parsed = try sql.parse(b.arena, text);
        if (parsed.errors.len > 0 or parsed.statements.len != 1 or parsed.statements[0].kind != .query) return b.fail(span, "the view {s} has a text that is no query", .{name});
        // Nobody sees that text, so that all faults are where the view is named
        const query = try placed(b.arena, parsed.statements[0].kind.query, span);
        const bound = blk: {
            const saved = .{ b.scope, b.clause, b.capture, b.macro, b.choice, b.trying, b.inside, b.ctes, b.frames };
            defer b.scope, b.clause, b.capture, b.macro, b.choice, b.trying, b.inside, b.ctes, b.frames = saved;
            b.scope = null;
            b.clause = .select;
            b.capture = null;
            b.macro = null;
            b.choice = null;
            b.trying = null;
            b.inside = .none;
            b.ctes = .empty;
            b.frames = .empty;
            try b.views.append(b.arena, name);
            defer _ = b.views.pop();
            break :blk b.bindQuery(query) catch |err| {
                if (err == error.Refused) if (b.fault) |*fault| {
                    fault.message = try std.fmt.allocPrint(b.arena, "in the view {s}: {s}", .{ name, fault.message });
                };
                return err;
            };
        };
        const is_same = bound.columns.len == view.columns.len and for (bound.columns, view.columns) |c, wanted| {
            if (!std.mem.eql(u8, c.name, wanted)) break false;
        } else true;
        if (!is_same) return b.fail(span, "the view {s} has to be made again: its columns are no longer those that it was made with", .{name});
        return b.aliased(bound.node, bound.columns, t, path);
    }

    /// `FROM UNNEST(list)`
    fn unnestTable(b: *Binder, c: ast.Call, t: ast.Table) Error!From {
        if (c.arguments.len != 1 or c.arguments[0].name != null) return b.fail(t.span, "UNNEST takes one list", .{});
        const saved = .{ b.clause, b.capture, b.inside };
        defer b.clause, b.capture, b.inside = saved;
        b.capture = null;
        b.inside = .none;
        var item = try b.elements(try b.bindExpr(c.arguments[0].value));
        if (t.alias) |a| item.column.name = a.text;
        const number: ?Column = if (t.ordinality) .{ .id = b.id(), .name = "ordinality", .type = .int64, .nullable = false } else null;
        var columns = [_]Column{ item.column, number orelse undefined };
        const n = try b.node(.{ .unnest = .{ .input = try b.node(.one), .items = try b.arena.dupe(Named, &.{item}), .ordinal = number } });
        return b.aliased(n, columns[0..if (number == null) 1 else 2], t, c.name);
    }

    fn tableFunction(b: *Binder, t: ast.Table, request: catalog.Request, path: ast.Path) Error!From {
        return switch (try b.tables.function(b.arena, request)) {
            .table => |found| b.bindScan(found, t, path),
            .refused => |message| b.fail(t.span, "{s}", .{message}),
            .unknown => if (request.name) |name| b.fail(t.span, "there is no table function {s}", .{name}) else b.fail(t.span, "files cannot be read here", .{}),
        };
    }

    /// Arguments of table functions are known before any row is.
    fn constantValue(b: *Binder, e: Expr) Error!types.Value {
        switch (e.kind) {
            .constant => |v| return v,
            .list => |items| {
                const out = try b.arena.alloc(types.Value, items.len);
                for (out, items) |*v, item| v.* = try b.constantValue(item);
                return .{ .items = out };
            },
            else => return b.fail(e.span, "a table function takes only constants", .{}),
        }
    }

    fn bindScan(b: *Binder, found: catalog.Table, t: ast.Table, path: ast.Path) Error!From {
        const columns = try b.arena.alloc(Column, found.columns.len);
        const positions = try b.arena.alloc(usize, columns.len);
        for (columns, found.columns, positions, 0..) |*c, f, *position, i| {
            c.* = .{ .id = b.id(), .name = f.name, .type = f.type, .nullable = f.nullable };
            position.* = i;
        }
        const scan = try b.arena.create(Node);
        const counts = try b.arena.create(logical.Counts);
        counts.* = .{};
        scan.* = .{ .scan = .{ .counts = counts, .table = found.name, .alias = if (t.alias) |a| a.text else null, .columns = columns, .positions = positions, .source = found.source } };
        try b.scans.append(b.arena, scan);
        return b.aliased(scan, columns, t, path);
    }

    fn aliased(b: *Binder, from: *const Node, columns: []const Column, t: ast.Table, path: ast.Path) Error!From {
        const names = try b.renamed(columns, t.columns);
        const table_path = if (t.alias) |a| try b.arena.dupe([]const u8, &.{a.text}) else blk: {
            const parts = try b.arena.alloc([]const u8, path.len);
            for (parts, path) |*p, n| p.* = n.text;
            break :blk parts;
        };
        const items = try b.arena.alloc(Item, names.len);
        for (items, names) |*item, c| item.* = .{ .table = table_path, .column = c };
        return .{ .node = from, .items = items };
    }

    fn bindJoin(b: *Binder, j: *const ast.Join, span: Span) Error!From {
        const left = try b.bindTable(j.left);
        const right, const lateral = try b.bindBeside(left, j.right);
        if (j.kind == .positional) {
            if (lateral) return b.fail(j.right.span, "columns of the left side cannot be used here with POSITIONAL JOIN", .{});
            const l = try b.numbered(left.node, null);
            const r = try b.numbered(right.node, null);
            const x = try b.columnExpr(l.column, span);
            const y = try b.columnExpr(r.column, span);
            const joined = try b.node(.{ .join = .{ .left = l.node, .right = r.node, .kind = .full, .condition = try b.bindBinary(.@"=", x, y, span) } });
            const number = try b.bindCall(functions.get("coalesce"), span, &.{ x, y }, .int64, false);
            const all = try b.arena.dupe(Item, try b.together(left.items, right.items, j.right.span));
            for (all) |*item| item.column.nullable = true;
            return .{ .node = try b.node(.{ .sort = .{ .input = joined, .by = try b.arena.dupe(Order, &.{direction(number, null, null)}) } }), .items = all };
        }
        if (lateral and j.kind != .inner and j.kind != .left and j.kind != .cross) return b.fail(j.right.span, "columns of the left side can only be used here with INNER, LEFT or CROSS JOIN", .{});
        const items = try b.arena.dupe(Item, try b.together(left.items, right.items, j.right.span));
        const kind: Node.JoinKind = switch (j.kind) {
            .positional => unreachable,
            inline else => |k| @field(Node.JoinKind, @tagName(k)),
        };
        // Columns with the same name on both sides
        var shared: std.ArrayList(ast.Name) = .empty;
        switch (j.condition) {
            .using => |names| try shared.appendSlice(b.arena, names),
            .natural => for (left.items) |l| if (!l.hidden) for (right.items) |r| if (!r.hidden and same(l.column.name, r.column.name)) {
                try shared.append(b.arena, .{ .text = l.column.name, .span = span });
                break;
            },
            else => {},
        }
        if (j.condition == .natural and shared.items.len == 0) return b.fail(span, "NATURAL JOIN needs a column that both tables have", .{});

        var condition: ?Expr = null;
        var merged: std.ArrayList(Item) = .empty;
        var full: std.ArrayList(Named) = .empty;
        var equal: std.ArrayList(Expr) = .empty;
        for (shared.items) |n| {
            const l = try b.bindSide(items[0..left.items.len], n, "left");
            const r = try b.bindSide(items[left.items.len..], n, "right");
            const x = try b.columnExpr(l.column, n.span);
            const y = try b.columnExpr(r.column, n.span);
            try equal.append(b.arena, try b.bindBinary(.@"=", x, y, n.span));
            l.hidden = true;
            r.hidden = true;
            var c = if (kind == .right) r.column else l.column;
            if (kind == .full) {
                var sides = [_]Expr{ x, y };
                const t = try b.unify(&sides, "the columns of USING");
                const both = try b.bindCall(functions.get("coalesce"), n.span, &sides, t, l.column.nullable or r.column.nullable);
                c = .{ .id = b.id(), .name = l.column.name, .type = t, .nullable = both.nullable };
                try full.append(b.arena, .{ .column = c, .expr = both });
            }
            try merged.append(b.arena, .{ .table = &.{}, .column = c });
        }
        if (equal.items.len == 1) condition = equal.items[0] else if (equal.items.len > 1) {
            condition = .{ .type = .boolean, .span = span, .kind = .{ .@"and" = equal.items } };
        }
        if (j.condition == .on) {
            const saved = .{ b.scope, b.clause, b.capture };
            defer b.scope, b.clause, b.capture = saved;
            var scope: Scope = .{ .parent = b.scope, .depth = if (b.scope) |s| s.depth + 1 else 0, .items = items };
            b.scope = &scope;
            b.clause = .on;
            b.capture = null;
            condition = try b.bindBoolean(try b.bindExpr(j.condition.on), "ON");
        }
        var out = try b.node(.{ .join = .{ .left = left.node, .right = right.node, .kind = kind, .condition = condition, .lateral = lateral } });
        // An outer join adds rows of nulls
        for (items[0..left.items.len]) |*item| item.column.nullable = item.column.nullable or kind == .right or kind == .full;
        for (items[left.items.len..]) |*item| item.column.nullable = item.column.nullable or kind == .left or kind == .full;
        if (kind == .semi or kind == .anti) return .{ .node = out, .items = left.items };
        if (full.items.len > 0) {
            // The merged columns next to all others
            for (items) |item| try full.append(b.arena, .{ .column = item.column, .expr = .{ .type = item.column.type, .nullable = item.column.nullable, .span = span, .kind = .{ .column = item.column } } });
            for (items) |item| try b.use(item.column.id);
            out = try b.node(.{ .project = .{ .input = out, .items = full.items } });
        }
        return .{ .node = out, .items = try std.mem.concat(b.arena, Item, &.{ merged.items, items }) };
    }

    fn bindSide(b: *Binder, items: []Item, n: ast.Name, which: []const u8) Error!*Item {
        var found: ?*Item = null;
        for (items) |*item| if (!item.hidden and same(item.column.name, n.text)) {
            if (found != null) return b.fail(n.span, "{s} is in more than one table on the {s} side", .{ n.text, which });
            found = item;
        };
        return found orelse b.fail(n.span, "there is no column {s} on the {s} side", .{ n.text, which });
    }
};

// Equality

/// Computes the same. Subqueries never do, they are only compared by place.
pub fn sameExpr(a: Expr, b: Expr) bool {
    return alike(a, b, null);
}

/// Parameters of two lambdas that stand for each other
const Twins = struct { a: []const Column, b: []const Column, around: ?*const Twins };

fn alike(a: Expr, b: Expr, twins: ?*const Twins) bool {
    if (std.meta.activeTag(a.kind) != b.kind or !a.type.eql(b.type)) return false;
    return switch (a.kind) {
        .constant => |x| x.eql(b.kind.constant),
        .column => |x| {
            var t = twins;
            while (t) |pair| : (t = pair.around) for (pair.a, pair.b) |p, q| {
                if (p.id == x.id or q.id == b.kind.column.id) return p.id == x.id and q.id == b.kind.column.id;
            };
            return x.id == b.kind.column.id;
        },
        .cast => |x| x.is_try == b.kind.cast.is_try and alike(x.operand.*, b.kind.cast.operand.*, twins),
        .call => |x| x.function == b.kind.call.function and sameListOf(x.arguments, b.kind.call.arguments, twins),
        .@"and" => |x| sameListOf(x, b.kind.@"and", twins),
        .@"or" => |x| sameListOf(x, b.kind.@"or", twins),
        .not => |x| alike(x.*, b.kind.not.*, twins),
        .is_null => |x| alike(x.*, b.kind.is_null.*, twins),
        .distinct => |x| x.negated == b.kind.distinct.negated and alike(x.left.*, b.kind.distinct.left.*, twins) and alike(x.right.*, b.kind.distinct.right.*, twins),
        .in => |x| alike(x.operand.*, b.kind.in.operand.*, twins) and sameListOf(x.items, b.kind.in.items, twins),
        .case => |x| x.branches.len == b.kind.case.branches.len and for (x.branches, b.kind.case.branches) |p, q| {
            if (!alike(p.when, q.when, twins) or !alike(p.then, q.then, twins)) break false;
        } else alike(x.otherwise.*, b.kind.case.otherwise.*, twins),
        .@"struct" => |x| sameListOf(x, b.kind.@"struct", twins),
        .list => |x| sameListOf(x, b.kind.list, twins),
        .map => |x| x.len == b.kind.map.len and for (x, b.kind.map) |p, q| {
            if (!alike(p.key, q.key, twins) or !alike(p.value, q.value, twins)) break false;
        } else true,
        .field => |x| x.index == b.kind.field.index and alike(x.operand.*, b.kind.field.operand.*, twins),
        .each => |x| {
            const y = b.kind.each;
            if (x.op != y.op or x.function != y.function or x.parameters.len != y.parameters.len or (x.initial == null) != (y.initial == null)) return false;
            if (x.initial) |i| if (!alike(i.*, y.initial.?.*, twins)) return false;
            for (x.parameters, y.parameters) |p, q| if (!p.type.eql(q.type)) return false;
            return alike(x.list.*, y.list.*, twins) and alike(x.body.*, y.body.*, &.{ .a = x.parameters, .b = y.parameters, .around = twins });
        },
        .subquery => |x| x.plan == b.kind.subquery.plan,
    };
}

fn sameListOf(a: []const Expr, b: []const Expr, twins: ?*const Twins) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!alike(x, y, twins)) return false;
    return true;
}

fn sameList(a: []const Expr, b: []const Expr) bool {
    return sameListOf(a, b, null);
}

fn sameAggregate(a: logical.Aggregate, b: logical.Aggregate) bool {
    if (a.function != b.function or a.distinct != b.distinct or !sameList(a.arguments, b.arguments)) return false;
    if ((a.filter == null) != (b.filter == null) or a.order_by.len != b.order_by.len) return false;
    if (a.filter) |f| if (!sameExpr(f, b.filter.?)) return false;
    for (a.order_by, b.order_by) |x, y| if (x.descending != y.descending or x.nulls_first != y.nulls_first or !sameExpr(x.expr, y.expr)) return false;
    return true;
}

/// Characters to add, remove or change
fn distance(a: []const u8, b: []const u8) usize {
    if (a.len > 63 or b.len > 63) return std.math.maxInt(usize);
    var row: [64]usize = undefined;
    for (0..b.len + 1) |j| row[j] = j;
    for (a, 1..) |c, i| {
        var before = row[0];
        row[0] = i;
        for (b, 1..) |d, j| {
            const cost = before + @intFromBool(std.ascii.toLower(c) != std.ascii.toLower(d));
            before = row[j];
            row[j] = @min(cost, row[j - 1] + 1, row[j] + 1);
        }
    }
    return row[b.len];
}
