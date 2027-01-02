const std = @import("std");
const parser = @import("parser.zig");
const print = @import("print.zig");
const testing = std.testing;

/// What we print for `source`, or the errors, a line for each.
fn show(arena: std.mem.Allocator, source: []const u8) ![]const u8 {
    const result = try parser.parse(arena, source);
    var out: std.Io.Writer.Allocating = .init(arena);
    for (result.statements, 0..) |s, i| {
        if (i > 0) try out.writer.writeAll("; ");
        try print.statement(&out.writer, s);
    }
    for (result.errors) |e| {
        const at = parser.place(source, e.span.start);
        try out.writer.print("{s}{d}:{d} {s}", .{ if (out.written().len > 0) "\n" else "", at.line, at.column, e.message });
    }
    return out.written();
}

fn check(cases: []const [2][]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for (cases) |c| {
        try testing.expectEqualStrings(c[1], try show(arena.allocator(), c[0]));
    }
}

test "expressions" {
    try check(&.{
        .{ "select 1+2*3-4", "SELECT (1 + (2 * 3)) - 4" },
        .{ "select not a = b and c or d", "SELECT ((NOT (a = b)) AND c) OR d" },
        .{ "select -a^2, a::int[]::text, x.y.z", "SELECT (-a) ^ 2, CAST(CAST(a AS int[]) AS text), x.y.z" },
        .{ "select a between 1 and 2 and b", "SELECT (a BETWEEN 1 AND 2) AND b" },
        .{ "select ((select 1) union (select 2)), ((select 1) + 1)", "SELECT ((SELECT 1) UNION (SELECT 2)), (SELECT 1) + 1" },
        .{ "select exists ((select 1) union select 2)", "SELECT EXISTS ((SELECT 1) UNION SELECT 2)" },
        .{ "select array[a, 1], position('a' in b), trim(both from c)", "SELECT [a, 1], position('a' IN b), trim(c)" },
        .{ "select é 'x', \"q r\" 'y'", "SELECT \"é\" 'x', \"q r\" 'y'" },
        .{ "select date '2024-01-01' + interval 3 months", "SELECT (date '2024-01-01') + (INTERVAL 3 month)" },
        .{ "select E'a\\n\\x41''', $$it's$$, x'0aFF', 1_000", "SELECT 'a\nA''', 'it''s', X'0AFF', 1000" },
        .{ "select count(*) filter (where a), sum(distinct b) over (partition by c order by d rows 1 preceding)", "SELECT count(*) FILTER (WHERE a), sum(DISTINCT b) OVER (PARTITION BY c ORDER BY d ROWS 1 PRECEDING)" },
        .{ "select list[1], f(x).y, {'a': 1}, map {1: 2}, [1, 2][1:2]", "SELECT list[1], f(x).y, {'a': 1}, MAP {1: 2}, [1, 2][1 : 2]" },
    });
}

test "queries" {
    try check(&.{
        .{ "from t; from t select a, where b order by a,; (from t) limit 1", "SELECT * FROM t; SELECT a FROM t WHERE b ORDER BY a; (SELECT * FROM t) LIMIT 1" },
        .{ "select [1, 2,], f(1,), a in (1,), from t group by a,", "SELECT [1, 2], f(1), a IN (1) FROM t GROUP BY a" },
        .{ "describe t; show t; summarize from 'a.csv'; show tables", "DESCRIBE (SELECT * FROM t); DESCRIBE (SELECT * FROM t); SUMMARIZE (SELECT * FROM 'a.csv'); SHOW TABLES" },
        .{ "select a not glob '*' from (describe select 1)", "SELECT a NOT GLOB '*' FROM (DESCRIBE (SELECT 1))" },
        .{ "select a b from t, u as v(x) where 1=1 group by all order by 1 desc limit 5", "SELECT a AS b FROM t, u AS v(x) WHERE 1 = 1 GROUP BY ALL ORDER BY 1 DESC LIMIT 5" },
        .{ "select 1 union all select 2 union all select 3 intersect select 4", "SELECT 1 UNION ALL SELECT 2 UNION ALL SELECT 3 INTERSECT SELECT 4" },
        .{ "foo 1", "1:1 expected a statement, found foo" },
        .{ "select * from a join b join c on x on y", "SELECT * FROM (a JOIN (b JOIN c ON x) ON y)" },
        .{ "select * exclude (a) replace (b+1 as b) from 'x.parquet'", "SELECT * EXCLUDE (a) REPLACE (b + 1 AS b) FROM 'x.parquet'" },
        .{ "with recursive t(n) as (values (1) union all select n+1 from t) select * from t", "WITH RECURSIVE t(n) AS (VALUES (1) UNION ALL SELECT n + 1 FROM t) SELECT * FROM t" },
        .{ "select a from t group by grouping sets ((a, b), rollup (c), ())", "SELECT a FROM t GROUP BY GROUPING SETS (ROW(a, b), ROLLUP (c), ())" },
        .{ "select 1; ; select 2;", "SELECT 1; SELECT 2" },
    });
}

test "definitions and changes" {
    try check(&.{
        .{ "create table if not exists s.t (a int not null default 1, b decimal(10,2) primary key, check (a > 0)) using iceberg partitioned by (day(a))", "CREATE TABLE IF NOT EXISTS s.t (a int NOT NULL DEFAULT 1, b decimal(10, 2) PRIMARY KEY, CHECK (a > 0)) USING iceberg PARTITIONED BY (day(a))" },
        .{ "create or replace temp view v as select 1", "CREATE OR REPLACE TEMPORARY VIEW v AS SELECT 1" },
        .{ "insert into t (a, b) values (1, default)", "INSERT INTO t (a, b) VALUES (1, DEFAULT)" },
        .{ "update t x set a = a + 1, b = default from u where x.i = u.i", "UPDATE t AS x SET a = a + 1, b = DEFAULT FROM u WHERE x.i = u.i" },
        .{ "delete from t where a in (select b from u)", "DELETE FROM t WHERE a IN (SELECT b FROM u)" },
        .{ "merge into t using u on t.a = u.a when matched and u.d then delete when matched then update set * when not matched then insert *", "MERGE INTO t USING u ON t.a = u.a WHEN MATCHED AND u.d THEN DELETE WHEN MATCHED THEN UPDATE SET * WHEN NOT MATCHED THEN INSERT *" },
        .{ "alter table t alter a type bigint", "ALTER TABLE t ALTER COLUMN a SET DATA TYPE bigint" },
        .{ "drop table if exists a, b cascade", "DROP TABLE IF EXISTS a, b CASCADE" },
        .{ "explain analyze select 1", "EXPLAIN ANALYZE SELECT 1" },
        .{ "select * from notes version as of 12", "SELECT * FROM notes VERSION AS OF 12" },
        .{ "select * from notes version", "SELECT * FROM notes AS version" },
        .{ "select * from a version join b on true", "SELECT * FROM (a AS version JOIN b ON TRUE)" },
        .{ "select row_number() ignore nulls over w, first(a ignore nulls) from t", "SELECT row_number() IGNORE NULLS OVER w, first(a IGNORE NULLS) FROM t" },
        .{ "optimize notes", "OPTIMIZE notes" },
        .{ "optimize table s.notes", "OPTIMIZE s.notes" },
        .{ "optimize table notes where id > 1", "OPTIMIZE notes WHERE id > 1" },
        .{ "explain optimize notes", "EXPLAIN OPTIMIZE notes" },
        .{ "select optimize from optimize", "SELECT \"optimize\" FROM \"optimize\"" },
        .{ "alter table notes expire snapshots", "ALTER TABLE notes EXPIRE SNAPSHOTS" },
        .{ "alter table if exists s.notes expire snapshots older than '2026-01-01T00:00:00Z'", "ALTER TABLE IF EXISTS s.notes EXPIRE SNAPSHOTS OLDER THAN '2026-01-01T00:00:00Z'" },
        .{ "alter table notes expire snapshots retain last 3", "ALTER TABLE notes EXPIRE SNAPSHOTS RETAIN LAST 3" },
        .{ "alter table notes expire snapshots retain last 2 older than timestamp '2026-01-01 00:00:00'", "ALTER TABLE notes EXPIRE SNAPSHOTS OLDER THAN timestamp '2026-01-01 00:00:00' RETAIN LAST 2" },
        .{ "select expire, snapshots, older, than, retain from t", "SELECT expire, snapshots, older, than, retain FROM t" },
    });
}

test "mistakes" {
    try check(&.{
        .{ "SELCT 1", "1:1 expected a statement, found SELCT. Did you mean SELECT?" },
        .{ "select a form t", "1:10 did you mean FROM instead of form?" },
        .{ "select a from t wehre b = 1", "1:17 did you mean WHERE instead of wehre?" },
        .{ "select a,, b from t", "1:10 expected an expression, found ," },
        // Each clause and each statement on its own
        .{ "select a + from t where )\n; select 1;\nselect (2", "SELECT 1\n1:12 expected an expression, found FROM\n1:25 expected an expression, found )\n3:10 expected ), found the end" },
        .{ "select + from t where < 3 order 1", "1:10 expected an expression, found FROM\n1:23 expected an expression, found <\n1:33 expected BY, found 1" },
        .{ "select a < b < c", "1:14 comparisons cannot be chained. Use AND, or parentheses" },
        .{ "select a || b << 1", "1:15 what stands before << needs parentheses" },
        .{ "select a in (1) + 2", "1:17 what stands before + needs parentheses" },
        .{ "select a limit 1 where b", "1:18 WHERE cannot stand here. The order is FROM, WHERE, GROUP BY, HAVING, WINDOW, QUALIFY, UNION, ORDER BY, LIMIT" },
        .{ "select 'é' x, 'a", "1:15 this text is never closed" },
        .{ "select 1 from t asof join u on a", "1:17 ASOF JOIN is not supported" },
        .{ "insert into t values (1) returning a", "1:26 RETURNING is not supported" },
        .{ "select a b c from t", "1:12 expected , or FROM, found c" },
    });
}

test "the place of an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "SELECT 'é',\n  \tü + FROM t";
    const result = try parser.parse(arena.allocator(), source);
    var out: std.Io.Writer.Allocating = .init(arena.allocator());
    try result.errors[0].write(source, &out.writer);
    try testing.expectEqualStrings(
        \\line 2, column 8: expected an expression, found FROM
        \\     ü + FROM t
        \\         ^^^^
        \\
    , out.written());
}

test "depth is limited" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ "(", "1" }, .{ "- ", "1" }, .{ "1+", "1" }, .{ "f(", "1" }, .{ "case when ", "1" }, .{ "(select ", "1" }, .{ "a[", "1" }, .{ "not ", "1" } }) |c| {
        var source: std.ArrayList(u8) = .empty;
        try source.appendSlice(arena.allocator(), "select ");
        for (0..20_000) |_| try source.appendSlice(arena.allocator(), c[0]);
        try source.appendSlice(arena.allocator(), c[1]);
        const result = try parser.parse(arena.allocator(), source.items);
        try testing.expectEqualStrings("this is nested more than 500 levels deep", result.errors[0].message);
        try testing.expectEqual(1, result.errors.len);
    }
    // Long is not deep
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena.allocator(), "select a = 0");
    for (0..20_000) |_| try source.appendSlice(arena.allocator(), " or a = 1");
    for (0..2_000) |_| try source.appendSlice(arena.allocator(), " union all select 1");
    try testing.expectEqual(0, (try parser.parse(arena.allocator(), source.items)).errors.len);
}
