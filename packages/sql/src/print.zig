//! Writes trees as SQL, with parentheses around everything that has parts. What
//! comes out parses to the same tree again.

const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("token.zig");
const Expr = ast.Expr;
const Writer = std.Io.Writer;
const Error = Writer.Error;

pub fn statement(w: *Writer, s: ast.Statement) Error!void {
    switch (s.kind) {
        .query => |q| try query(w, q),
        .explain => |e| {
            try w.writeAll(if (e.analyze) "EXPLAIN ANALYZE " else "EXPLAIN ");
            try statement(w, e.statement.*);
        },
        .create_table => |c| try createTable(w, c),
        .create_view => |v| {
            try w.print("CREATE {s}{s}VIEW {s}", .{ if (v.replace) "OR REPLACE " else "", if (v.temporary) "TEMPORARY " else "", if (v.if_not_exists) "IF NOT EXISTS " else "" });
            try path(w, v.name);
            if (v.columns.len > 0) try names(w, v.columns);
            try w.writeAll(" AS ");
            try query(w, v.query);
        },
        .create_schema => |c| {
            try w.print("CREATE SCHEMA {s}", .{if (c.if_not_exists) "IF NOT EXISTS " else ""});
            try path(w, c.name);
        },
        .drop => |d| {
            try w.print("DROP {s} {s}", .{ switch (d.what) {
                .table => "TABLE",
                .view => "VIEW",
                .schema => "SCHEMA",
            }, if (d.if_exists) "IF EXISTS " else "" });
            for (d.names, 0..) |n, i| {
                if (i > 0) try w.writeAll(", ");
                try path(w, n);
            }
            if (d.cascade) |c| try w.writeAll(if (c) " CASCADE" else " RESTRICT");
        },
        .alter_table => |a| {
            try w.print("ALTER TABLE {s}", .{if (a.if_exists) "IF EXISTS " else ""});
            try path(w, a.name);
            try change(w, a.change);
        },
        .insert => |i| {
            try w.writeAll(if (i.overwrite) "INSERT OVERWRITE " else "INSERT INTO ");
            try path(w, i.table);
            try w.writeByte(' ');
            if (i.columns.len > 0) {
                try names(w, i.columns);
                try w.writeByte(' ');
            }
            if (i.source) |q| try query(w, q) else try w.writeAll("DEFAULT VALUES");
        },
        .update => |u| {
            try w.writeAll("UPDATE ");
            try aliased(w, u.table, u.alias);
            try w.writeAll(" SET ");
            try assignments(w, u.set);
            if (u.from.len > 0) try w.writeAll(" FROM ");
            try tables(w, u.from);
            try clause(w, " WHERE ", u.where);
        },
        .delete => |d| {
            try w.writeAll("DELETE FROM ");
            try aliased(w, d.table, d.alias);
            if (d.using.len > 0) try w.writeAll(" USING ");
            try tables(w, d.using);
            try clause(w, " WHERE ", d.where);
        },
        .merge => |m| try merge(w, m),
        .truncate => |t| {
            try w.writeAll("TRUNCATE TABLE ");
            try path(w, t);
        },
        .optimize => |o| {
            try w.writeAll("OPTIMIZE ");
            try path(w, o.table);
            try clause(w, " WHERE ", o.where);
        },
    }
}

fn createTable(w: *Writer, c: ast.CreateTable) Error!void {
    try w.print("CREATE {s}{s}TABLE {s}", .{ if (c.replace) "OR REPLACE " else "", if (c.temporary) "TEMPORARY " else "", if (c.if_not_exists) "IF NOT EXISTS " else "" });
    try path(w, c.name);
    if (c.columns.len + c.constraints.len > 0) {
        try w.writeAll(" (");
        for (c.columns, 0..) |one, i| {
            if (i > 0) try w.writeAll(", ");
            try column(w, one);
        }
        for (c.constraints, 0..) |one, i| {
            if (i + c.columns.len > 0) try w.writeAll(", ");
            try constraint(w, one, true);
        }
        try w.writeByte(')');
    }
    if (c.format) |f| {
        try w.writeAll(" USING ");
        try name(w, f);
    }
    if (c.partitioned_by.len > 0) {
        try w.writeAll(" PARTITIONED BY (");
        try list(w, c.partitioned_by);
        try w.writeByte(')');
    }
    if (c.comment) |text| {
        try w.writeAll(" COMMENT ");
        try string(w, text);
    }
    if (c.query) |q| {
        try w.writeAll(" AS ");
        try query(w, q);
    }
}

fn column(w: *Writer, c: ast.CreateTable.Column) Error!void {
    try name(w, c.name);
    try w.writeByte(' ');
    try dataType(w, c.type);
    if (c.not_null) try w.writeAll(" NOT NULL");
    if (c.default) |value| {
        try w.writeAll(" DEFAULT ");
        try operand(w, value.*);
    }
    if (c.generated) |value| {
        try w.writeAll(" GENERATED ALWAYS AS (");
        try expression(w, value.*);
        try w.writeByte(')');
    }
    if (c.comment) |text| {
        try w.writeAll(" COMMENT ");
        try string(w, text);
    }
    for (c.constraints) |one| {
        try w.writeByte(' ');
        try constraint(w, one, false);
    }
}

fn constraint(w: *Writer, c: ast.CreateTable.Constraint, of_table: bool) Error!void {
    if (c.name) |n| {
        try w.writeAll("CONSTRAINT ");
        try name(w, n);
        try w.writeByte(' ');
    }
    switch (c.kind) {
        .primary_key => |columns| {
            try w.writeAll("PRIMARY KEY");
            if (of_table) try names(w, columns);
        },
        .unique => |columns| {
            try w.writeAll("UNIQUE");
            if (of_table) try names(w, columns);
        },
        .check => |e| {
            try w.writeAll("CHECK (");
            try expression(w, e);
            try w.writeByte(')');
        },
        .foreign_key => |f| {
            if (of_table) {
                try w.writeAll("FOREIGN KEY ");
                try names(w, f.columns);
                try w.writeByte(' ');
            }
            try w.writeAll("REFERENCES ");
            try path(w, f.table);
            if (f.references.len > 0) try names(w, f.references);
        },
    }
}

fn change(w: *Writer, c: ast.Change) Error!void {
    switch (c) {
        .add_column => |a| {
            try w.writeAll(if (a.if_not_exists) " ADD COLUMN IF NOT EXISTS " else " ADD COLUMN ");
            try column(w, a.column);
        },
        .drop_column => |d| {
            try w.writeAll(if (d.if_exists) " DROP COLUMN IF EXISTS " else " DROP COLUMN ");
            try name(w, d.name);
        },
        .rename_column => |r| {
            try w.writeAll(" RENAME COLUMN ");
            try name(w, r.from);
            try w.writeAll(" TO ");
            try name(w, r.to);
        },
        .rename => |n| {
            try w.writeAll(" RENAME TO ");
            try name(w, n);
        },
        .set_type => |s| {
            try alterColumn(w, s.column, " SET DATA TYPE ");
            try dataType(w, s.type);
        },
        .set_default => |s| {
            try alterColumn(w, s.column, " SET DEFAULT ");
            try expression(w, s.value);
        },
        .drop_default => |n| try alterColumn(w, n, " DROP DEFAULT"),
        .set_not_null => |n| try alterColumn(w, n, " SET NOT NULL"),
        .drop_not_null => |n| try alterColumn(w, n, " DROP NOT NULL"),
        .expire_snapshots => |e| {
            try w.writeAll(" EXPIRE SNAPSHOTS");
            try clause(w, " OLDER THAN ", e.older_than);
            try clause(w, " RETAIN LAST ", e.retain_last);
        },
    }
}

fn alterColumn(w: *Writer, n: ast.Name, what: []const u8) Error!void {
    try w.writeAll(" ALTER COLUMN ");
    try name(w, n);
    try w.writeAll(what);
}

fn merge(w: *Writer, m: ast.Merge) Error!void {
    try w.writeAll("MERGE INTO ");
    try aliased(w, m.table, m.alias);
    try w.writeAll(" USING ");
    try table(w, m.source);
    try w.writeAll(" ON ");
    try expression(w, m.on);
    for (m.clauses) |c| {
        try w.writeAll(switch (c.when) {
            .matched => " WHEN MATCHED",
            .not_matched => " WHEN NOT MATCHED",
            .not_matched_by_source => " WHEN NOT MATCHED BY SOURCE",
        });
        if (c.condition) |e| {
            try w.writeAll(" AND ");
            try operand(w, e);
        }
        try w.writeAll(" THEN ");
        switch (c.action) {
            .nothing => try w.writeAll("DO NOTHING"),
            .delete => try w.writeAll("DELETE"),
            .update => |set| {
                try w.writeAll("UPDATE SET ");
                if (set.len == 0) try w.writeByte('*');
                try assignments(w, set);
            },
            .insert => |i| {
                try w.writeAll("INSERT ");
                const values = i.values orelse {
                    try w.writeByte('*');
                    continue;
                };
                if (i.columns.len > 0) {
                    try names(w, i.columns);
                    try w.writeByte(' ');
                }
                try w.writeAll("VALUES (");
                try list(w, values);
                try w.writeByte(')');
            },
        }
    }
}

fn assignments(w: *Writer, items: []const ast.Assignment) Error!void {
    for (items, 0..) |a, i| {
        if (i > 0) try w.writeAll(", ");
        try path(w, a.column);
        try w.writeAll(" = ");
        try expression(w, a.value);
    }
}

fn aliased(w: *Writer, p: ast.Path, alias: ?ast.Name) Error!void {
    try path(w, p);
    if (alias) |a| {
        try w.writeAll(" AS ");
        try name(w, a);
    }
}

fn clause(w: *Writer, word: []const u8, e: ?*const Expr) Error!void {
    if (e) |value| {
        try w.writeAll(word);
        try expression(w, value.*);
    }
}

// Names and types

fn name(w: *Writer, n: ast.Name) Error!void {
    if (!n.quoted and isPlain(n.text)) if (lexer.keywordOf(n.text) == null) return w.writeAll(n.text);
    try w.writeByte('"');
    for (n.text) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}

fn isPlain(text: []const u8) bool {
    for (text, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '_' => {},
        '0'...'9' => if (i == 0) return false,
        else => return false,
    };
    return text.len > 0;
}

fn path(w: *Writer, p: ast.Path) Error!void {
    for (p, 0..) |n, i| {
        if (i > 0) try w.writeByte('.');
        try name(w, n);
    }
}

fn names(w: *Writer, items: []const ast.Name) Error!void {
    try w.writeByte('(');
    for (items, 0..) |n, i| {
        if (i > 0) try w.writeAll(", ");
        try name(w, n);
    }
    try w.writeByte(')');
}

pub fn dataType(w: *Writer, t: ast.DataType) Error!void {
    switch (t.kind) {
        .named => |n| {
            const zoned = std.mem.endsWith(u8, n.name, " with time zone");
            const word = if (zoned) n.name[0 .. n.name.len - " with time zone".len] else n.name;
            if (std.mem.eql(u8, word, "double precision") or isPlain(word)) try w.writeAll(word) else try name(w, .{ .text = word, .span = undefined });
            for (n.arguments, 0..) |a, i| try w.print("{s}{s}", .{ if (i == 0) "(" else ", ", a });
            if (n.arguments.len > 0) try w.writeByte(')');
            if (zoned) try w.writeAll(" with time zone");
        },
        .array => |a| {
            try dataType(w, a.element.*);
            try w.print("[{s}]", .{a.size orelse ""});
        },
        .@"struct" => |fields| {
            try w.writeAll("STRUCT(");
            for (fields, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                try name(w, f.name);
                try w.writeByte(' ');
                try dataType(w, f.type);
            }
            try w.writeByte(')');
        },
        .map => |m| {
            try w.writeAll("MAP(");
            try dataType(w, m.key.*);
            try w.writeAll(", ");
            try dataType(w, m.value.*);
            try w.writeByte(')');
        },
    }
}

fn string(w: *Writer, text: []const u8) Error!void {
    try w.writeByte('\'');
    for (text) |c| {
        if (c == '\'') try w.writeByte('\'');
        try w.writeByte(c);
    }
    try w.writeByte('\'');
}

// Expressions

fn list(w: *Writer, items: []const Expr) Error!void {
    for (items, 0..) |e, i| {
        if (i > 0) try w.writeAll(", ");
        try expression(w, e);
    }
}

/// Part of something larger
fn operand(w: *Writer, e: Expr) Error!void {
    const needs = switch (e.kind) {
        .unary, .binary, .@"and", .@"or", .not, .is, .is_distinct, .between, .in_list, .in_query, .quantified, .like, .interval, .typed, .collate, .lambda => true,
        else => false,
    };
    if (needs) try w.writeByte('(');
    try expression(w, e);
    if (needs) try w.writeByte(')');
}

pub fn expression(w: *Writer, e: Expr) Error!void {
    switch (e.kind) {
        .null => try w.writeAll("NULL"),
        .default => try w.writeAll("DEFAULT"),
        .boolean => |b| try w.writeAll(if (b) "TRUE" else "FALSE"),
        .integer, .decimal, .float => |digits| try w.writeAll(digits),
        .string => |text| try string(w, text),
        .blob => |bytes| try w.print("X'{X}'", .{bytes}),
        .parameter => |p| if (p.len == 0) try w.writeByte('?') else try w.print("${s}", .{p}),
        .typed => |t| {
            try dataType(w, t.type);
            try w.writeByte(' ');
            try string(w, t.text);
        },
        .interval => |i| {
            try w.writeAll("INTERVAL ");
            const plain = switch (i.value.kind) {
                .string, .integer, .decimal, .parameter => true,
                else => false,
            };
            if (!plain) try w.writeByte('(');
            try expression(w, i.value.*);
            if (!plain) try w.writeByte(')');
            if (i.unit) |u| try w.print(" {t}", .{u});
        },
        .column => |p| try path(w, p),
        .star => |s| {
            for (s.of) |n| {
                try name(w, n);
                try w.writeByte('.');
            }
            try w.writeByte('*');
            if (s.exclude.len > 0) {
                try w.writeAll(" EXCLUDE ");
                try names(w, s.exclude);
            }
            for (s.replace, 0..) |r, i| {
                try w.writeAll(if (i == 0) " REPLACE (" else ", ");
                try expression(w, r.value);
                try w.writeAll(" AS ");
                try name(w, r.name);
            }
            if (s.replace.len > 0) try w.writeByte(')');
            for (s.rename, 0..) |r, i| {
                try w.writeAll(if (i == 0) " RENAME (" else ", ");
                try name(w, r.from);
                try w.writeAll(" AS ");
                try name(w, r.to);
            }
            if (s.rename.len > 0) try w.writeByte(')');
            if (s.like) |l| {
                try w.writeAll(if (l.negated) " NOT " else " ");
                try w.writeAll(switch (l.kind) {
                    .like => "LIKE ",
                    .ilike => "ILIKE ",
                    .similar => "SIMILAR TO ",
                    .glob => "GLOB ",
                });
                try string(w, l.pattern);
            }
        },
        .unary => |u| {
            try w.writeAll(@tagName(u.op));
            try operand(w, u.operand.*);
        },
        .binary => |b| {
            try operand(w, b.left.*);
            try w.print(" {t} ", .{b.op});
            try operand(w, b.right.*);
        },
        .@"and", .@"or" => |items| for (items, 0..) |item, i| {
            if (i > 0) try w.writeAll(if (e.kind == .@"and") " AND " else " OR ");
            try operand(w, item);
        },
        .not => |inner| {
            try w.writeAll("NOT ");
            try operand(w, inner.*);
        },
        .is => |i| {
            try operand(w, i.operand.*);
            try w.print(" IS {s}{s}", .{ if (i.negated) "NOT " else "", switch (i.what) {
                .null => "NULL",
                .true => "TRUE",
                .false => "FALSE",
                .unknown => "UNKNOWN",
            } });
        },
        .is_distinct => |i| {
            try operand(w, i.left.*);
            try w.writeAll(if (i.negated) " IS NOT DISTINCT FROM " else " IS DISTINCT FROM ");
            try operand(w, i.right.*);
        },
        .between => |b| {
            try operand(w, b.operand.*);
            try w.writeAll(if (b.negated) " NOT BETWEEN " else " BETWEEN ");
            try operand(w, b.low.*);
            try w.writeAll(" AND ");
            try operand(w, b.high.*);
        },
        .in_list => |i| {
            try operand(w, i.operand.*);
            try w.writeAll(if (i.negated) " NOT IN (" else " IN (");
            try list(w, i.items);
            try w.writeByte(')');
        },
        .in_query => |i| {
            try operand(w, i.operand.*);
            try w.writeAll(if (i.negated) " NOT IN (" else " IN (");
            try query(w, i.query);
            try w.writeByte(')');
        },
        .quantified => |q| {
            try operand(w, q.operand.*);
            try w.print(" {t} {s} (", .{ q.op, if (q.all) "ALL" else "ANY" });
            try query(w, q.query);
            try w.writeByte(')');
        },
        .like => |l| {
            try operand(w, l.operand.*);
            try w.print(" {s}{s} ", .{ if (l.negated) "NOT " else "", switch (l.kind) {
                .like => "LIKE",
                .ilike => "ILIKE",
                .similar => "SIMILAR TO",
                .glob => "GLOB",
            } });
            try operand(w, l.pattern.*);
            if (l.escape) |x| {
                try w.writeAll(" ESCAPE ");
                try operand(w, x.*);
            }
        },
        .case => |c| {
            try w.writeAll("CASE");
            if (c.operand) |o| {
                try w.writeByte(' ');
                try operand(w, o.*);
            }
            for (c.branches) |b| {
                try w.writeAll(" WHEN ");
                try expression(w, b.when);
                try w.writeAll(" THEN ");
                try expression(w, b.then);
            }
            try clause(w, " ELSE ", c.otherwise);
            try w.writeAll(" END");
        },
        .cast => |c| {
            try w.writeAll(if (c.is_try) "TRY_CAST(" else "CAST(");
            try expression(w, c.operand.*);
            try w.writeAll(" AS ");
            try dataType(w, c.type);
            try w.writeByte(')');
        },
        .extract => |x| {
            try w.writeAll("EXTRACT(");
            if (isPlain(x.field) and lexer.keywordOf(x.field) == null or unit(x.field)) try w.writeAll(x.field) else try string(w, x.field);
            try w.writeAll(" FROM ");
            try expression(w, x.operand.*);
            try w.writeByte(')');
        },
        .call => |c| try call(w, c),
        .exists => |q| {
            try w.writeAll("EXISTS (");
            try query(w, q);
            try w.writeByte(')');
        },
        .query => |q| {
            try w.writeByte('(');
            try query(w, q);
            try w.writeByte(')');
        },
        .array => |items| {
            try w.writeByte('[');
            try list(w, items);
            try w.writeByte(']');
        },
        .row => |items| {
            try w.writeAll("ROW(");
            try list(w, items);
            try w.writeByte(')');
        },
        .@"struct" => |entries| {
            for (entries, 0..) |entry, i| {
                try w.writeAll(if (i == 0) "{" else ", ");
                try string(w, entry.name.text);
                try w.writeAll(": ");
                try expression(w, entry.value);
            }
            try w.writeByte('}');
        },
        .map => |pairs| {
            try w.writeAll("MAP {");
            for (pairs, 0..) |pair, i| {
                if (i > 0) try w.writeAll(", ");
                try expression(w, pair.key);
                try w.writeAll(": ");
                try expression(w, pair.value);
            }
            try w.writeByte('}');
        },
        .subscript => |s| {
            try operand(w, s.operand.*);
            try w.writeByte('[');
            try expression(w, s.index.*);
            try w.writeByte(']');
        },
        .slice => |s| {
            try operand(w, s.operand.*);
            try w.writeByte('[');
            if (s.from) |from| try operand(w, from.*);
            try w.writeAll(" : ");
            if (s.to) |to| try operand(w, to.*);
            try w.writeByte(']');
        },
        .field => |f| {
            // `a.b` alone would be a column, `1.b` a number
            const plain = f.operand.kind == .subscript or f.operand.kind == .field or f.operand.kind == .call;
            if (!plain) try w.writeByte('(');
            try expression(w, f.operand.*);
            if (!plain) try w.writeByte(')');
            try w.writeByte('.');
            try name(w, f.name);
        },
        .collate => |c| {
            try operand(w, c.operand.*);
            try w.writeAll(" COLLATE ");
            try path(w, c.collation);
        },
        .lambda => |l| {
            try w.writeAll("LAMBDA ");
            for (l.parameters, 0..) |p, i| {
                if (i > 0) try w.writeAll(", ");
                try name(w, p);
            }
            try w.writeAll(": ");
            try expression(w, l.body.*);
        },
    }
}

fn unit(text: []const u8) bool {
    return std.meta.stringToEnum(ast.Unit, text) != null;
}

fn call(w: *Writer, c: ast.Call) Error!void {
    if (c.name.len == 1 and !c.name[0].quoted and c.arguments.len == 2 and std.mem.eql(u8, c.name[0].text, "position")) {
        try w.writeAll("position(");
        try operand(w, c.arguments[1].value);
        try w.writeAll(" IN ");
        try operand(w, c.arguments[0].value);
        return w.writeByte(')');
    }
    for (c.name, 0..) |n, i| {
        if (i > 0) try w.writeByte('.');
        // Some systems tell "coalesce" from coalesce
        const keyword = lexer.keywordOf(n.text);
        if (!n.quoted and isPlain(n.text) and (keyword == null or lexer.class(keyword.?) != .reserved)) try w.writeAll(n.text) else try name(w, n);
    }
    try w.writeAll(if (c.distinct) "(DISTINCT " else "(");
    for (c.arguments, 0..) |a, i| {
        if (i > 0) try w.writeAll(", ");
        if (a.name) |n| {
            try name(w, n);
            try w.writeAll(" => ");
        }
        if (a.unpack) try w.writeByte('*');
        try expression(w, a.value);
    }
    if (c.order_by.len > 0) try orderBy(w, c.order_by, c.arguments.len > 0);
    // Alone in the parentheses, IGNORE would be an argument
    const is_empty = c.arguments.len == 0 and c.order_by.len == 0;
    if (!is_empty) try nulls(w, c);
    try w.writeByte(')');
    if (c.within_group.len > 0) {
        try w.writeAll(" WITHIN GROUP (");
        try orderBy(w, c.within_group, false);
        try w.writeByte(')');
    }
    if (c.filter) |f| {
        try w.writeAll(" FILTER (WHERE ");
        try expression(w, f.*);
        try w.writeByte(')');
    }
    if (is_empty) try nulls(w, c);
    if (c.over) |over| {
        try w.writeAll(" OVER ");
        switch (over) {
            .name => |n| try name(w, n),
            .window => |o| try window(w, o),
        }
    }
}

fn nulls(w: *Writer, c: ast.Call) Error!void {
    if (c.nulls) |n| try w.writeAll(if (n == .ignore) " IGNORE NULLS" else " RESPECT NULLS");
}

fn orderBy(w: *Writer, items: []const ast.Order, space: bool) Error!void {
    try w.writeAll(if (space) " ORDER BY " else "ORDER BY ");
    for (items, 0..) |o, i| {
        if (i > 0) try w.writeAll(", ");
        try operand(w, o.expr);
        try direction(w, o.descending, o.nulls_first);
    }
}

fn direction(w: *Writer, descending: ?bool, nulls_first: ?bool) Error!void {
    if (descending) |d| try w.writeAll(if (d) " DESC" else " ASC");
    if (nulls_first) |n| try w.writeAll(if (n) " NULLS FIRST" else " NULLS LAST");
}

fn window(w: *Writer, o: ast.Window) Error!void {
    try w.writeByte('(');
    var space = false;
    if (o.base) |n| {
        try name(w, n);
        space = true;
    }
    if (o.partition_by.len > 0) {
        try w.writeAll(if (space) " PARTITION BY " else "PARTITION BY ");
        try list(w, o.partition_by);
        space = true;
    }
    if (o.order_by.len > 0) {
        try orderBy(w, o.order_by, space);
        space = true;
    }
    if (o.frame) |f| {
        if (space) try w.writeByte(' ');
        try w.writeAll(switch (f.unit) {
            .rows => "ROWS ",
            .range => "RANGE ",
            .groups => "GROUPS ",
        });
        if (f.end != null) try w.writeAll("BETWEEN ");
        try bound(w, f.start);
        if (f.end) |end| {
            try w.writeAll(" AND ");
            try bound(w, end);
        }
        if (f.exclude) |x| try w.writeAll(switch (x) {
            .current => " EXCLUDE CURRENT ROW",
            .group => " EXCLUDE GROUP",
            .ties => " EXCLUDE TIES",
            .others => " EXCLUDE NO OTHERS",
        });
    }
    try w.writeByte(')');
}

fn bound(w: *Writer, b: ast.Window.Bound) Error!void {
    switch (b) {
        .unbounded_preceding => try w.writeAll("UNBOUNDED PRECEDING"),
        .unbounded_following => try w.writeAll("UNBOUNDED FOLLOWING"),
        .current => try w.writeAll("CURRENT ROW"),
        .preceding, .following => |e| {
            try operand(w, e.*);
            try w.writeAll(if (b == .preceding) " PRECEDING" else " FOLLOWING");
        },
    }
}

// Queries

pub fn query(w: *Writer, q: *const ast.Query) Error!void {
    for (q.with, 0..) |c, i| {
        try w.writeAll(if (i > 0) ", " else if (q.recursive) "WITH RECURSIVE " else "WITH ");
        try name(w, c.name);
        if (c.columns.len > 0) try names(w, c.columns);
        try w.writeAll(if (c.materialized) |m| (if (m) " AS MATERIALIZED (" else " AS NOT MATERIALIZED (") else " AS (");
        try query(w, c.query);
        try w.writeByte(')');
    }
    if (q.with.len > 0) try w.writeByte(' ');
    try body(w, q.body);
    switch (q.order_by) {
        .items => |items| if (items.len > 0) try orderBy(w, items, true),
        .all => |o| {
            try w.writeAll(" ORDER BY ALL");
            try direction(w, o.descending, o.nulls_first);
        },
    }
    if (q.limit) |e| {
        try w.writeAll(" LIMIT ");
        try operand(w, e.*);
        if (q.is_percent) try w.writeAll(" PERCENT");
    }
    if (q.offset) |e| {
        try w.writeAll(" OFFSET ");
        try operand(w, e.*);
    }
}

fn body(w: *Writer, b: ast.Query.Body) Error!void {
    switch (b) {
        .select => |s| try select(w, s),
        .values => |rows| {
            try w.writeAll("VALUES ");
            for (rows, 0..) |row, i| {
                try w.writeAll(if (i > 0) ", (" else "(");
                try list(w, row);
                try w.writeByte(')');
            }
        },
        .query => |q| {
            try w.writeByte('(');
            try query(w, q);
            try w.writeByte(')');
        },
        .describe, .summarize => |q| {
            try w.writeAll(if (b == .describe) "DESCRIBE (" else "SUMMARIZE (");
            try query(w, q);
            try w.writeByte(')');
        },
        .show_tables => try w.writeAll("SHOW TABLES"),
        .set => |s| for (s.items, 0..) |item, i| {
            if (i > 0) {
                try w.writeAll(switch (s.op) {
                    .@"union" => " UNION ",
                    .intersect => " INTERSECT ",
                    .except => " EXCEPT ",
                });
                if (s.all) try w.writeAll("ALL ");
                if (s.by_name) try w.writeAll("BY NAME ");
            }
            // INTERSECT needs none within the others, and what came first none either
            try body(w, item);
        },
    }
}

fn select(w: *Writer, s: *const ast.Select) Error!void {
    try w.writeAll("SELECT ");
    if (s.distinct) |on| {
        try w.writeAll("DISTINCT ");
        if (on.len > 0) {
            try w.writeAll("ON (");
            try list(w, on);
            try w.writeAll(") ");
        }
    }
    for (s.items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try expression(w, item.expr);
        if (item.alias) |a| {
            try w.writeAll(" AS ");
            try name(w, a);
        }
    }
    if (s.from.len > 0) try w.writeAll(" FROM ");
    try tables(w, s.from);
    try clause(w, " WHERE ", s.where);
    switch (s.group_by) {
        .all => try w.writeAll(" GROUP BY ALL"),
        .items => |items| if (items.len > 0) {
            try w.writeAll(" GROUP BY ");
            try groups(w, items);
        },
    }
    try clause(w, " HAVING ", s.having);
    for (s.windows, 0..) |n, i| {
        try w.writeAll(if (i == 0) " WINDOW " else ", ");
        try name(w, n.name);
        try w.writeAll(" AS ");
        try window(w, n.window);
    }
    try clause(w, " QUALIFY ", s.qualify);
    if (s.sample) |x| try sample(w, " USING SAMPLE ", x);
}

fn groups(w: *Writer, items: []const ast.Select.Group) Error!void {
    for (items, 0..) |g, i| {
        if (i > 0) try w.writeAll(", ");
        switch (g) {
            .expr => |e| try expression(w, e),
            .rollup, .cube => |inner| {
                try w.writeAll(if (g == .cube) "CUBE (" else "ROLLUP (");
                try list(w, inner);
                try w.writeByte(')');
            },
            .sets => |inner| {
                try w.writeAll("GROUPING SETS (");
                try groups(w, inner);
                try w.writeByte(')');
            },
            .empty => try w.writeAll("()"),
        }
    }
}

fn tables(w: *Writer, items: []const ast.Table) Error!void {
    for (items, 0..) |t, i| {
        if (i > 0) try w.writeAll(", ");
        try table(w, t);
    }
}

fn table(w: *Writer, t: ast.Table) Error!void {
    if (t.lateral) try w.writeAll("LATERAL ");
    switch (t.kind) {
        .name => |p| try path(w, p),
        .file => |text| try string(w, text),
        .function => |c| {
            try call(w, c);
            if (t.ordinality) try w.writeAll(" WITH ORDINALITY");
        },
        .query => |q| {
            try w.writeByte('(');
            try query(w, q);
            try w.writeByte(')');
        },
        .join => |j| {
            try w.writeByte('(');
            try table(w, j.left);
            if (j.condition == .natural) try w.writeAll(" NATURAL");
            try w.writeAll(switch (j.kind) {
                .inner => " JOIN ",
                .left => " LEFT JOIN ",
                .right => " RIGHT JOIN ",
                .full => " FULL JOIN ",
                .cross => " CROSS JOIN ",
                .semi => " SEMI JOIN ",
                .anti => " ANTI JOIN ",
                .positional => " POSITIONAL JOIN ",
            });
            try table(w, j.right);
            switch (j.condition) {
                .none, .natural => {},
                .on => |e| {
                    try w.writeAll(" ON ");
                    try expression(w, e);
                },
                .using => |columns| {
                    try w.writeAll(" USING ");
                    try names(w, columns);
                },
            }
            try w.writeByte(')');
        },
    }
    if (t.version) |version| {
        try w.writeAll(" VERSION AS OF ");
        try expression(w, version.*);
    }
    if (t.alias) |a| {
        try w.writeAll(" AS ");
        try name(w, a);
        if (t.columns.len > 0) try names(w, t.columns);
    }
    if (t.sample) |s| try sample(w, " TABLESAMPLE ", s);
}

fn sample(w: *Writer, before: []const u8, s: ast.Sample) Error!void {
    try w.writeAll(before);
    if (s.method) |m| try w.print("{t} (", .{m});
    try w.print("{s} {s}", .{ s.count, if (s.is_percent) "PERCENT" else "ROWS" });
    if (s.method != null) try w.writeByte(')');
}
