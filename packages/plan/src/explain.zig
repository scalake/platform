//! Shows plans as text. A column is `name#id`, its input is indented below.

const std = @import("std");
const types = @import("types");
const coerce = @import("coerce.zig");
const logical = @import("logical.zig");
const Column = logical.Column;
const Expr = logical.Expr;
const Node = logical.Node;
const Writer = std.Io.Writer;
const Error = Writer.Error;

pub fn plan(w: *Writer, p: logical.Plan) Error!void {
    try w.writeAll("Output");
    for (p.columns, 0..) |c, i| {
        try w.writeAll(if (i == 0) " " else ", ");
        try column(w, c);
        try w.writeByte(' ');
        try coerce.write(w, c.type);
        if (!c.nullable) try w.writeAll(" NOT NULL");
    }
    try w.writeByte('\n');
    try node(w, p.root, 1);
}

/// What a scan did, once it ran
fn counted(w: *Writer, c: *const logical.Counts, depth: usize) Error!void {
    if (c.runs.load(.monotonic) == 0) return;
    try w.splatByteAll(' ', depth * 2 + 4);
    try w.print("gave {d} rows", .{c.given.load(.monotonic)});
    const files = c.files.load(.monotonic);
    const skipped = c.files_skipped.load(.monotonic);
    if (skipped > 0) try w.print(", skipped {d} of {d} files", .{ skipped, files + skipped });
    if (files > 0) try w.print(", opened {d} file{s}, read {d} of {d} bytes", .{ files, if (files == 1) "" else "s", c.fetched.load(.monotonic), c.size.load(.monotonic) });
    const cached = c.cached.load(.monotonic);
    if (cached > 0) try w.print(", {d} of them from the cache", .{cached});
    const groups = c.groups.load(.monotonic);
    if (groups > 0) try w.print(", skipped {d} of {d} row groups", .{ c.groups_skipped.load(.monotonic) + c.groups_filtered.load(.monotonic), groups });
    const rows = c.rows_skipped.load(.monotonic);
    if (rows > 0) try w.print(" and {d} of {d} rows in the others", .{ rows, c.rows.load(.monotonic) });
    try w.writeByte('\n');
}

fn column(w: *Writer, c: Column) Error!void {
    // Long names are expressions, the number is enough
    if (c.name.len <= 40) return w.print("{s}#{d}", .{ c.name, c.id });
    return w.print("#{d}", .{c.id});
}

fn columns(w: *Writer, list: []const Column) Error!void {
    for (list, 0..) |c, i| {
        if (i > 0) try w.writeAll(", ");
        try column(w, c);
    }
}

fn sieved(w: *Writer, sieves: []const Node.Sieve, depth: usize) Error!void {
    if (sieves.len == 0) return;
    try w.splatByteAll(' ', depth * 2 + 4);
    try w.writeAll("only keys of the joins above: ");
    for (sieves, 0..) |s, i| {
        if (i > 0) try w.writeAll(", ");
        try column(w, s.column);
    }
    try w.writeByte('\n');
}

fn node(w: *Writer, n: *const Node, depth: usize) Error!void {
    try w.splatByteAll(' ', depth * 2);
    switch (n.*) {
        .one => try w.writeAll("One row\n"),
        .scan => |s| {
            try w.print("Scan {s}", .{s.table});
            if (s.alias) |a| if (!std.mem.eql(u8, a, s.table)) try w.print(" AS {s}", .{a});
            try w.writeAll(" [");
            try columns(w, s.columns);
            try w.writeAll("]\n");
            try sieved(w, s.sieves, depth);
            if (s.only_ends) {
                try w.splatByteAll(' ', depth * 2 + 2);
                try w.writeAll("only the smallest and largest values\n");
            }
            if (s.counts) |c| try counted(w, c, depth);
        },
        .values => |v| {
            try w.writeAll("Values [");
            try columns(w, v.columns);
            try w.writeAll("]\n");
            for (v.rows) |row| {
                try w.splatByteAll(' ', depth * 2 + 2);
                try w.writeByte('(');
                try exprs(w, row, depth);
                try w.writeAll(")\n");
            }
        },
        .filter => |f| {
            try w.writeAll("Filter ");
            try expr(w, f.predicate, depth);
            try w.writeByte('\n');
            try sieved(w, f.sieves, depth);
            try node(w, f.input, depth + 1);
        },
        .project => |p| {
            try w.writeAll("Project ");
            try named(w, p.items, depth);
            try w.writeByte('\n');
            try node(w, p.input, depth + 1);
        },
        .unnest => |u| {
            try w.writeAll("Unnest ");
            try named(w, u.items, depth);
            if (u.ordinal) |c| try w.print(" with ordinality {s}", .{c.name});
            try w.writeByte('\n');
            try node(w, u.input, depth + 1);
        },
        .aggregate => |a| {
            try w.writeAll("Aggregate");
            if (a.keys.len > 0) {
                try w.writeAll(" by ");
                try named(w, a.keys, depth);
            }
            const plain = a.sets.len == 1 and a.sets[0].len == a.keys.len;
            if (!plain) {
                try w.writeAll(" sets ");
                for (a.sets, 0..) |set, i| {
                    try w.writeAll(if (i > 0) ", (" else "(");
                    for (set, 0..) |k, j| {
                        if (j > 0) try w.writeAll(", ");
                        try column(w, a.keys[k].column);
                    }
                    try w.writeByte(')');
                }
            }
            try w.writeByte('\n');
            for (a.calls) |c| {
                try w.splatByteAll(' ', depth * 2 + 4);
                try column(w, c.column);
                try w.print(" = {s}({s}", .{ c.function.name, if (c.distinct) "DISTINCT " else "" });
                try exprs(w, c.arguments, depth + 1);
                if (c.order_by.len > 0) {
                    try w.writeAll(" ORDER BY ");
                    try orders(w, c.order_by, depth + 1);
                }
                try w.writeByte(')');
                if (c.filter) |f| {
                    try w.writeAll(" FILTER ");
                    try expr(w, f, depth + 1);
                }
                try w.writeByte('\n');
            }
            try node(w, a.input, depth + 1);
        },
        .window => |x| {
            try w.writeAll("Window\n");
            for (x.calls) |c| {
                try w.splatByteAll(' ', depth * 2 + 4);
                try column(w, c.column);
                try w.print(" = {s}({s}", .{ c.function.name, if (c.distinct) "DISTINCT " else "" });
                try exprs(w, c.arguments, depth + 1);
                try w.print("{s})", .{if (c.ignore_nulls) " IGNORE NULLS" else ""});
                if (c.filter) |f| {
                    try w.writeAll(" FILTER ");
                    try expr(w, f, depth + 1);
                }
                if (c.partition_by.len > 0) {
                    try w.writeAll(" PARTITION BY ");
                    try exprs(w, c.partition_by, depth + 1);
                }
                if (c.order_by.len > 0) {
                    try w.writeAll(" ORDER BY ");
                    try orders(w, c.order_by, depth + 1);
                }
                try w.print(" {t} ", .{c.frame.unit});
                try bound(w, c.frame.start, depth + 1);
                try w.writeAll(" to ");
                try bound(w, c.frame.end, depth + 1);
                if (c.frame.exclude != .none) try w.print(" without {t}", .{c.frame.exclude});
                try w.writeByte('\n');
            }
            try node(w, x.input, depth + 1);
        },
        .join => |j| {
            try w.print("Join {t}", .{j.kind});
            if (j.condition) |c| {
                try w.writeAll(" on ");
                try expr(w, c, depth);
            }
            try w.writeByte('\n');
            try node(w, j.left, depth + 1);
            try node(w, j.right, depth + 1);
        },
        .sort => |s| {
            try w.writeAll("Sort ");
            try orders(w, s.by, depth);
            try w.writeByte('\n');
            try node(w, s.input, depth + 1);
        },
        .limit => |l| {
            try w.writeAll("Limit");
            if (l.limit) |x| try w.print(" {d}", .{x});
            if (l.offset > 0) try w.print(" offset {d}", .{l.offset});
            try w.writeByte('\n');
            try node(w, l.input, depth + 1);
        },
        .distinct => |d| {
            try w.writeAll("Distinct");
            if (d.on.len > 0) {
                try w.writeAll(" on ");
                try exprs(w, d.on, depth);
            }
            try w.writeByte('\n');
            try node(w, d.input, depth + 1);
        },
        .set => |s| {
            try w.print("{s}{s} [", .{ switch (s.op) {
                .@"union" => "Union",
                .intersect => "Intersect",
                .except => "Except",
            }, if (s.all) " all" else "" });
            try columns(w, s.columns);
            try w.writeAll("]\n");
            for (s.inputs) |i| {
                try w.splatByteAll(' ', depth * 2 + 2);
                try w.writeAll("Input [");
                try columns(w, i.columns);
                try w.writeAll("]\n");
                try node(w, i.node, depth + 2);
            }
        },
        .with => |x| {
            try w.print("With {s} (cte {d}) [", .{ x.name, x.index });
            try columns(w, x.columns);
            try w.writeAll("]\n");
            try node(w, x.plan, depth + 2);
            try node(w, x.input, depth + 1);
        },
        .recursive => |r| {
            try w.print("Repeat {s} (cte {d}){s} [", .{ r.name, r.index, if (r.all) " all" else "" });
            try columns(w, r.columns);
            try w.writeAll("]\n");
            for ([_]Node.Input{ r.first, r.step }) |i| {
                try w.splatByteAll(' ', depth * 2 + 2);
                try w.writeAll("Input [");
                try columns(w, i.columns);
                try w.writeAll("]\n");
                try node(w, i.node, depth + 2);
            }
        },
        .cte => |c| {
            try w.print("Read {s} (cte {d}) [", .{ c.name, c.index });
            try columns(w, c.columns);
            try w.writeAll("]\n");
        },
    }
}

fn bound(w: *Writer, b: logical.WindowCall.Bound, depth: usize) Error!void {
    switch (b) {
        .unbounded_preceding => try w.writeAll("start"),
        .unbounded_following => try w.writeAll("end"),
        .current => try w.writeAll("current"),
        .preceding => |e| {
            try w.writeByte('-');
            try expr(w, e, depth);
        },
        .following => |e| {
            try w.writeByte('+');
            try expr(w, e, depth);
        },
    }
}

fn named(w: *Writer, items: []const logical.Named, depth: usize) Error!void {
    for (items, 0..) |item, i| {
        if (i > 0) try w.writeAll(", ");
        try column(w, item.column);
        if (item.expr.kind == .column and item.expr.kind.column.id == item.column.id) continue;
        try w.writeAll(" = ");
        try expr(w, item.expr, depth);
    }
}

fn orders(w: *Writer, list: []const logical.Order, depth: usize) Error!void {
    for (list, 0..) |o, i| {
        if (i > 0) try w.writeAll(", ");
        try expr(w, o.expr, depth);
        if (o.descending) try w.writeAll(" DESC");
        if (o.nulls_first) try w.writeAll(" NULLS FIRST");
    }
}

fn exprs(w: *Writer, list: []const Expr, depth: usize) Error!void {
    for (list, 0..) |e, i| {
        if (i > 0) try w.writeAll(", ");
        try expr(w, e, depth);
    }
}

fn joined(w: *Writer, list: []const Expr, word: []const u8, depth: usize) Error!void {
    try w.writeByte('(');
    for (list, 0..) |e, i| {
        if (i > 0) try w.writeAll(word);
        try expr(w, e, depth);
    }
    try w.writeByte(')');
}

fn expr(w: *Writer, e: Expr, depth: usize) Error!void {
    switch (e.kind) {
        .constant => |v| try constant(w, v, e.type),
        .column => |c| try column(w, c),
        .cast => |c| {
            try w.writeAll(if (c.is_try) "try_cast(" else "cast(");
            try expr(w, c.operand.*, depth);
            try w.writeAll(" AS ");
            try coerce.write(w, e.type);
            try w.writeByte(')');
        },
        .call => |c| {
            const is_operator = !std.ascii.isAlphabetic(c.function.name[0]);
            if (is_operator and c.arguments.len == 2) {
                try w.writeByte('(');
                try expr(w, c.arguments[0], depth);
                try w.print(" {s} ", .{c.function.name});
                try expr(w, c.arguments[1], depth);
            } else {
                try w.print("{s}(", .{c.function.name});
                try exprs(w, c.arguments, depth);
            }
            try w.writeByte(')');
        },
        .@"and" => |list| try joined(w, list, " AND ", depth),
        .@"or" => |list| try joined(w, list, " OR ", depth),
        .not => |x| {
            try w.writeAll("NOT ");
            try expr(w, x.*, depth);
        },
        .is_null => |x| {
            try w.writeAll("is_null(");
            try expr(w, x.*, depth);
            try w.writeByte(')');
        },
        .distinct => |d| {
            try w.writeByte('(');
            try expr(w, d.left.*, depth);
            try w.writeAll(if (d.negated) " IS NOT DISTINCT FROM " else " IS DISTINCT FROM ");
            try expr(w, d.right.*, depth);
            try w.writeByte(')');
        },
        .in => |i| {
            try expr(w, i.operand.*, depth);
            try w.writeAll(" IN (");
            try exprs(w, i.items, depth);
            try w.writeByte(')');
        },
        .case => |c| {
            try w.writeAll("CASE");
            for (c.branches) |b| {
                try w.writeAll(" WHEN ");
                try expr(w, b.when, depth);
                try w.writeAll(" THEN ");
                try expr(w, b.then, depth);
            }
            try w.writeAll(" ELSE ");
            try expr(w, c.otherwise.*, depth);
            try w.writeAll(" END");
        },
        .@"struct" => |list| {
            try w.writeByte('{');
            for (list, e.type.@"struct", 0..) |x, f, i| {
                if (i > 0) try w.writeAll(", ");
                try w.print("{s}: ", .{f.name});
                try expr(w, x, depth);
            }
            try w.writeByte('}');
        },
        .list => |list| {
            try w.writeByte('[');
            try exprs(w, list, depth);
            try w.writeByte(']');
        },
        .map => |pairs| {
            try w.writeAll("MAP {");
            for (pairs, 0..) |p, i| {
                if (i > 0) try w.writeAll(", ");
                try expr(w, p.key, depth);
                try w.writeAll(": ");
                try expr(w, p.value, depth);
            }
            try w.writeByte('}');
        },
        .field => |f| {
            try expr(w, f.operand.*, depth);
            try w.print(".{s}", .{f.operand.type.@"struct"[f.index].name});
        },
        .each => |x| {
            if (x.function) |f| try w.print("list_{s}(", .{f.name}) else try w.print("list_{t}(", .{x.op});
            try expr(w, x.list.*, depth);
            try w.writeAll(", lambda ");
            for (x.parameters, 0..) |p, i| try w.print("{s}{s}", .{ if (i > 0) ", " else "", p.name });
            try w.writeAll(": ");
            try expr(w, x.body.*, depth);
            if (x.initial) |i| {
                try w.writeAll(", ");
                try expr(w, i.*, depth);
            }
            try w.writeByte(')');
        },
        .subquery => |s| {
            switch (s.kind) {
                .scalar => try w.writeAll("scalar"),
                .exists => try w.writeAll("exists"),
                inline .any, .all => |x, tag| {
                    try joined(w, x.operands, ", ", depth);
                    try w.print(" {s} {t}", .{ x.op.name, tag });
                },
            }
            if (s.outer.len > 0) {
                try w.writeAll(" outer");
                for (s.outer) |id| try w.print(" #{d}", .{id});
            }
            try w.writeAll(" (\n");
            try node(w, s.plan, depth + 3);
            try w.splatByteAll(' ', depth * 2 + 4);
            try w.writeByte(')');
        },
    }
}

fn constant(w: *Writer, v: types.Value, t: logical.DataType) Error!void {
    if (v == .null) return w.writeAll("NULL");
    switch (t) {
        .boolean, .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal, .float32, .float64 => {},
        .string => {
            try w.writeByte('\'');
            for (v.bytes) |c| try w.writeAll(if (c == '\'') "''" else &.{c});
            return w.writeByte('\'');
        },
        .binary => return w.print("x'{x}'", .{v.bytes}),
        else => {
            try coerce.write(w, t);
            try w.writeByte(' ');
        },
    }
    // Plans are short: what does not fit the buffer is cut
    var buffer: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    const text = types.cast(fixed.allocator(), v, t, .string, .utc) catch return w.writeAll("...");
    if (t == .date or t == .time or t == .timestamp or t == .timestamp_tz or t == .interval) return w.print("'{s}'", .{text.bytes});
    return w.writeAll(text.bytes);
}
