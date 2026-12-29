//! Rewrites UPDATE, DELETE and MERGE into a query of the rows that remain, and
//! INSERT into one of the rows as the table has them.

const std = @import("std");
const plan = @import("plan");
const sql = @import("sql");
const types = @import("types");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Error = error{ Unsupported, OutOfMemory } || Writer.Error;

/// The rows of a query for the columns `names`, in the order of the table
pub fn insertSql(arena: Allocator, columns: []const types.DataType.Field, names: []const sql.ast.Name, query: *const sql.ast.Query) Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("select ");
    for (columns, 0..) |column, i| {
        if (i > 0) try w.writeAll(", ");
        const is_named = for (names) |name| {
            if (std.ascii.eqlIgnoreCase(name.text, column.name)) break true;
        } else false;
        if (is_named) try ident(w, column.name) else {
            try w.writeAll("cast(null as ");
            try plan.coerce.write(w, column.type);
            try w.writeByte(')');
        }
        try w.writeAll(" as ");
        try ident(w, column.name);
    }
    try w.writeAll(" from (");
    try sql.print.query(w, query);
    try w.writeAll(") as \"__scalake_rows\"(");
    for (names, 0..) |name, i| {
        if (i > 0) try w.writeAll(", ");
        try ident(w, name.text);
    }
    try w.writeByte(')');
    return out.written();
}

pub fn deleteSql(arena: Allocator, table: []const u8, alias: ?sql.ast.Name, where: ?*const sql.ast.Expr) Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    try out.writer.writeAll("select * from ");
    try ident(&out.writer, table);
    try asAlias(&out.writer, alias);
    if (where) |pred| {
        try out.writer.writeAll(" where not coalesce((");
        try sql.print.expression(&out.writer, pred.*);
        try out.writer.writeAll("), false)");
    } else {
        try out.writer.writeAll(" where false");
    }
    return out.written();
}

pub fn updateSql(arena: Allocator, table: []const u8, alias: ?sql.ast.Name, columns: []const types.DataType.Field, set: []const sql.ast.Assignment, where: ?*const sql.ast.Expr) Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    try out.writer.writeAll("select ");
    for (columns, 0..) |column, i| {
        if (i > 0) try out.writer.writeAll(", ");
        if (assignment(set, column.name)) |value| {
            if (where) |pred| {
                try out.writer.writeAll("case when coalesce((");
                try sql.print.expression(&out.writer, pred.*);
                try out.writer.writeAll("), false) then (");
                try sql.print.expression(&out.writer, value);
                try out.writer.writeAll(") else ");
                try ident(&out.writer, column.name);
                try out.writer.writeAll(" end");
            } else {
                try out.writer.writeByte('(');
                try sql.print.expression(&out.writer, value);
                try out.writer.writeByte(')');
            }
        } else try ident(&out.writer, column.name);
        try out.writer.writeAll(" as ");
        try ident(&out.writer, column.name);
    }
    try out.writer.writeAll(" from ");
    try ident(&out.writer, table);
    try asAlias(&out.writer, alias);
    return out.written();
}

pub fn mergeSql(arena: Allocator, merge: sql.ast.Merge, columns: []const types.DataType.Field) Error![]const u8 {
    if (merge.table.len != 1) return error.Unsupported;
    var matched: ?sql.ast.Merge.Clause = null;
    var unmatched: ?sql.ast.Merge.Clause = null;
    for (merge.clauses) |clause| {
        switch (clause.when) {
            .matched => {
                if (matched != null) return error.Unsupported;
                matched = clause;
            },
            .not_matched => {
                if (unmatched != null) return error.Unsupported;
                unmatched = clause;
            },
            .not_matched_by_source => return error.Unsupported,
        }
    }

    const target = if (merge.alias) |alias| alias.text else merge.table[0].text;
    const source_alias = try aliasOf(merge.source);

    var source: Writer.Allocating = .init(arena);
    try printSource(&source.writer, merge.source);

    var on: Writer.Allocating = .init(arena);
    try sql.print.expression(&on.writer, merge.on);
    if (matched) |clause| if (clause.condition) |extra| {
        try on.writer.writeAll(" and (");
        try sql.print.expression(&on.writer, extra);
        try on.writer.writeByte(')');
    };

    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("select ");
    for (columns, 0..) |column, i| {
        if (i > 0) try w.writeAll(", ");
        if (matched) |clause| switch (clause.action) {
            .update => |set| if (set.len == 0) {
                // SET *
                try w.writeAll("case when ");
                try ident(w, source_alias);
                try w.writeAll(".\"__scalake_match\" then ");
                try ident(w, source_alias);
                try w.writeByte('.');
                try ident(w, column.name);
                try w.writeAll(" else ");
                try ident(w, target);
                try w.writeByte('.');
                try ident(w, column.name);
                try w.writeAll(" end");
            } else if (assignment(set, column.name)) |value| {
                try w.writeAll("case when ");
                try ident(w, source_alias);
                try w.writeAll(".\"__scalake_match\" then (");
                try sql.print.expression(w, value);
                try w.writeAll(") else ");
                try ident(w, target);
                try w.writeByte('.');
                try ident(w, column.name);
                try w.writeAll(" end");
            } else {
                try ident(w, target);
                try w.writeByte('.');
                try ident(w, column.name);
            },
            .delete, .nothing => {
                try ident(w, target);
                try w.writeByte('.');
                try ident(w, column.name);
            },
            .insert => return error.Unsupported,
        } else {
            try ident(w, target);
            try w.writeByte('.');
            try ident(w, column.name);
        }
        try w.writeAll(" as ");
        try ident(w, column.name);
    }
    try w.writeAll(" from ");
    try ident(w, merge.table[0].text);
    try w.writeAll(" as ");
    try ident(w, target);
    try w.writeAll(" left join (select *, true as \"__scalake_match\" from ");
    try w.writeAll(source.written());
    try w.writeAll(") as ");
    try ident(w, source_alias);
    try w.writeAll(" on ");
    try w.writeAll(on.written());
    if (matched) |clause| if (clause.action == .delete) {
        try w.writeAll(" where ");
        try ident(w, source_alias);
        try w.writeAll(".\"__scalake_match\" is null");
    };

    if (unmatched) |clause| switch (clause.action) {
        .insert => |insert| {
            try w.writeAll(" union all select ");
            if (insert.values == null and insert.columns.len == 0) {
                for (columns, 0..) |column, i| {
                    if (i > 0) try w.writeAll(", ");
                    try ident(w, source_alias);
                    try w.writeByte('.');
                    try ident(w, column.name);
                }
            } else if (insert.values) |row| {
                if (insert.columns.len == 0) {
                    if (row.len != columns.len) return error.Unsupported;
                    for (row, 0..) |value, i| {
                        if (i > 0) try w.writeAll(", ");
                        try sql.print.expression(w, value);
                    }
                } else {
                    if (row.len != insert.columns.len) return error.Unsupported;
                    for (columns, 0..) |column, i| {
                        if (i > 0) try w.writeAll(", ");
                        if (insertValue(insert.columns, row, column.name)) |value| {
                            try sql.print.expression(w, value);
                        } else try w.writeAll("null");
                    }
                }
            } else return error.Unsupported;
            try w.writeAll(" from ");
            try w.writeAll(source.written());
            try w.writeAll(" as ");
            try ident(w, source_alias);
            try w.writeAll(" anti join ");
            try ident(w, merge.table[0].text);
            try w.writeAll(" as ");
            try ident(w, target);
            try w.writeAll(" on ");
            try sql.print.expression(w, merge.on);
            if (clause.condition) |extra| {
                // Not in ON: a row that fails it would count as not matched
                try w.writeAll(" where (");
                try sql.print.expression(w, extra);
                try w.writeByte(')');
            }
        },
        .nothing => {},
        else => return error.Unsupported,
    };
    return out.written();
}

pub fn mergeCheckSql(arena: Allocator, merge: sql.ast.Merge, columns: []const types.DataType.Field) Error![]const u8 {
    const target = if (merge.alias) |alias| alias.text else merge.table[0].text;
    const source_alias = try aliasOf(merge.source);
    var source: Writer.Allocating = .init(arena);
    try printSource(&source.writer, merge.source);
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("select 1 from ");
    try ident(w, merge.table[0].text);
    try w.writeAll(" as ");
    try ident(w, target);
    try w.writeAll(" join ");
    try w.writeAll(source.written());
    try w.writeAll(" as ");
    try ident(w, source_alias);
    try w.writeAll(" on ");
    try sql.print.expression(w, merge.on);
    try w.writeAll(" group by ");
    for (columns, 0..) |column, i| {
        if (i > 0) try w.writeAll(", ");
        try ident(w, target);
        try w.writeByte('.');
        try ident(w, column.name);
    }
    try w.writeAll(" having count(*) > 1 limit 1");
    return out.written();
}

fn asAlias(w: *Writer, alias: ?sql.ast.Name) Writer.Error!void {
    const name = alias orelse return;
    try w.writeAll(" as ");
    try ident(w, name.text);
}

fn aliasOf(table: sql.ast.Table) Error![]const u8 {
    if (table.alias) |alias| return alias.text;
    return switch (table.kind) {
        .name => |path| if (path.len == 1) path[0].text else error.Unsupported,
        else => error.Unsupported,
    };
}

fn assignment(set: []const sql.ast.Assignment, column: []const u8) ?sql.ast.Expr {
    for (set) |item| {
        if (item.column.len == 1 and std.ascii.eqlIgnoreCase(item.column[0].text, column)) return item.value;
    }
    return null;
}

fn insertValue(names: []const sql.ast.Name, row: []const sql.ast.Expr, column: []const u8) ?sql.ast.Expr {
    for (names, row) |name, value| {
        if (std.ascii.eqlIgnoreCase(name.text, column)) return value;
    }
    return null;
}

fn printSource(w: *Writer, table: sql.ast.Table) Error!void {
    switch (table.kind) {
        .name => |path| {
            if (path.len != 1) return error.Unsupported;
            try ident(w, path[0].text);
        },
        .query => |query| {
            try w.writeByte('(');
            try sql.print.query(w, query);
            try w.writeByte(')');
        },
        else => return error.Unsupported,
    }
}

pub fn ident(w: *Writer, name: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (name) |c| {
        if (c == '"') try w.writeByte('"');
        try w.writeByte(c);
    }
    try w.writeByte('"');
}
