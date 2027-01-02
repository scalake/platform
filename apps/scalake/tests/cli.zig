const std = @import("std");
const testing = std.testing;
const exe = @import("test_options").exe;

const Expected = struct { code: u8, stdout: []const u8 = "", stderr: []const u8 = "" };

/// Runs the binary and checks the exit code, and that each stream contains the
/// given text. An empty expectation means the stream must be empty.
fn expectRun(args: []const []const u8, expected: Expected) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.append(testing.allocator, exe);
    try argv.appendSlice(testing.allocator, args);

    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = argv.items });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);

    try testing.expectEqual(std.process.Child.Term{ .exited = expected.code }, result.term);
    try expectStream(expected.stdout, result.stdout);
    try expectStream(expected.stderr, result.stderr);
}

fn expectStream(expected: []const u8, actual: []const u8) !void {
    if (expected.len == 0) return testing.expectEqualStrings("", actual);
    if (std.mem.indexOf(u8, actual, expected) == null) {
        std.debug.print("expected to find: {s}\nin: {s}\n", .{ expected, actual });
        return error.TextNotFound;
    }
}

test "version prints the version and exits 0" {
    try expectRun(&.{"version"}, .{ .code = 0, .stdout = "scalake 0.0.1\ncommit  " });
}

test "help and no arguments print usage on stdout" {
    try expectRun(&.{"help"}, .{ .code = 0, .stdout = "Usage: scalake <command>" });
    try expectRun(&.{}, .{ .code = 0, .stdout = "Usage: scalake <command>" });
}

test "the usual flag spellings work" {
    try expectRun(&.{"--version"}, .{ .code = 0, .stdout = "scalake 0.0.1" });
    try expectRun(&.{"--help"}, .{ .code = 0, .stdout = "Usage: scalake <command>" });
}

test "an unknown command is named on stderr and exits 2" {
    try expectRun(&.{"qeury"}, .{ .code = 2, .stderr = "unknown command 'qeury'" });
}

test "an extra argument is refused" {
    try expectRun(&.{ "version", "now" }, .{ .code = 2, .stderr = "unexpected argument 'now'" });
}

test "a reader that has gone away is not an error" {
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "sh", "-c", "{ sleep 0.2; \"$0\" help; echo \"code $?\" >&2; } | :", exe },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("code 0\n", result.stderr);
}

test "output that cannot be written is a failure" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest; // needs /dev/full
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "sh", "-c", "\"$0\" help > /dev/full", exe },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
    try expectStream("cannot write the output: NoSpaceLeft", result.stderr);
}

test "a query over its memory limit goes on on disk" {
    const query = "select count(*) as n from (select distinct range from range(300000))";
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buffer, ".zig-cache/tmp/{s}/spill", .{&tmp.sub_path});

    try expectRun(&.{ "sql", "--memory-limit", "4MiB", "--spill-dir", dir, query }, .{ .code = 0, .stdout = "n\n300000\n" });
    // Nothing stays there
    const spill = try tmp.dir.openDir(testing.io, "spill", .{ .iterate = true });
    defer spill.close(testing.io);
    var entries = spill.iterate();
    try testing.expectEqual(null, try entries.next(testing.io));

    // It did write, as it may not write this little
    try expectRun(&.{ "sql", "--memory-limit", "4MiB", "--spill-dir", dir, "--spill-quota", "1KB", query }, .{ .code = 1, .stdout = "n\n", .stderr = "more than the 1000B that it may write to .zig-cache" });
    try expectRun(&.{ "sql", "--memory-limit", "4MiB", "--spill-dir", exe, query }, .{ .code = 1, .stdout = "n\n", .stderr = "where rows go that do not fit into memory: it is not a directory" });
    try expectRun(&.{ "sql", "--memory-limit", "16", query }, .{ .code = 2, .stderr = "not a size such as 16GB: '16'" });
    // Without a limit nothing is written, so any folder will do
    try expectRun(&.{ "sql", "--spill-dir", exe, query }, .{ .code = 0, .stdout = "n\n300000\n" });
}

test "a table by its name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\cd "$1" && "$0" sql "create table notes (id int, status text)" &&
        \\"$0" sql "insert into notes values (1, 'open'), (2, 'done')" &&
        \\"$0" sql --format csv "select status, id from notes where id > 1"
    ;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = buffer[0..try std.Io.Dir.cwd().realPathFile(testing.io, exe, &buffer)];
    var dir: [256]u8 = undefined;
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ "sh", "-c", script, program, try std.fmt.bufPrint(&dir, ".zig-cache/tmp/{s}", .{&tmp.sub_path}) },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("", result.stderr);
    try expectStream("status,id\ndone,2\n", result.stdout);
}

/// Runs a script in a folder of its own. It ends with the error, if one is
/// expected, and otherwise prints `stdout`.
fn expectScript(script: []const u8, expected: Expected) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = buffer[0..try std.Io.Dir.cwd().realPathFile(testing.io, exe, &buffer)];
    const result = try std.process.run(testing.allocator, testing.io, .{
        .argv = &.{ program, "sql", "--format", "csv", script },
        .cwd = .{ .dir = tmp.dir },
    });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    errdefer std.debug.print("in: {s}\n{s}", .{ script, result.stderr });
    try testing.expectEqualStrings(expected.stdout, result.stdout);
    try expectStream(expected.stderr, result.stderr);
    try testing.expectEqual(std.process.Child.Term{ .exited = expected.code }, result.term);
}

const two_rows = "create table t (a int, b int); insert into t values (1, 10), (2, 20);";

test "insert puts values into the columns that it names" {
    try expectScript(two_rows ++ "insert into t (b, a) values (30, 3); select * from t order by a", .{ .code = 0, .stdout = "a,b\n1,10\n2,20\n3,30\n" });
    try expectScript(two_rows ++ "insert into t (B) select 5; select * from t order by b", .{ .code = 0, .stdout = "a,b\n,5\n1,10\n2,20\n" });
    try expectScript(two_rows ++ "insert into t (a, c) values (3, 30)", .{ .code = 1, .stderr = "the table has no column c" });
    try expectScript(two_rows ++ "insert into t (a, a) values (3, 30)", .{ .code = 1, .stderr = "column a is named twice" });
    try expectScript(two_rows ++ "insert into t (a, b) values (3)", .{ .code = 1, .stderr = "Error at line 1" });
}

test "insert overwrite leaves only the new rows" {
    try expectScript(two_rows ++ "insert overwrite t values (7, 70); select * from t", .{ .code = 0, .stdout = "a,b\n7,70\n" });
    try expectScript(two_rows ++ "insert overwrite t select * from t where a = 2; select * from t", .{ .code = 0, .stdout = "a,b\n2,20\n" });
}

test "merge keeps to the conditions of its clauses" {
    const tables = two_rows ++ "create table s (a int, b int); insert into s values (1, 11), (5, 50), (6, 60);";
    try expectScript(tables ++ "merge into t using s on t.a = s.a when not matched and s.b > 50 then insert (a, b) values (s.a, s.b); select * from t order by a", .{ .code = 0, .stdout = "a,b\n1,10\n2,20\n6,60\n" });
    try expectScript(tables ++ "merge into t using s on t.a = s.a when matched then update set * when not matched then insert *; select * from t order by a", .{ .code = 0, .stdout = "a,b\n1,11\n2,20\n5,50\n6,60\n" });
    try expectScript(tables ++ "merge into t using s on t.a = s.a when matched then update set c = 1", .{ .code = 1, .stderr = "the table has no column c" });
    try expectScript(tables ++ "merge into t using s on t.a = s.a when not matched then insert (a, c) values (1, 2)", .{ .code = 1, .stderr = "the table has no column c" });
}

test "update and delete know the table by its alias" {
    try expectScript(two_rows ++ "update t as x set b = x.b + 1 where x.a = 1; select * from t order by a", .{ .code = 0, .stdout = "a,b\n1,11\n2,20\n" });
    try expectScript(two_rows ++ "delete from t x where x.a = 1; select * from t", .{ .code = 0, .stdout = "a,b\n2,20\n" });
    try expectScript(two_rows ++ "update t set c = 1", .{ .code = 1, .stderr = "the table has no column c" });
    // A fault of the query that the statement becomes
    try expectScript(two_rows ++ "update t set b = 1 where nothing_like_this = 1", .{ .code = 1, .stderr = "nothing_like_this" });
}

test "a view has the rows of its query" {
    const view = two_rows ++ "create view v as select a, b * 2 as c from t where a > 1;";
    try expectScript(view ++ "select * from v", .{ .code = 0, .stdout = "a,c\n2,40\n" });
    try expectScript(view ++ "insert into t values (3, 30); select c from v order by c", .{ .code = 0, .stdout = "c\n40\n60\n" });
    try expectScript(view ++ "select x.c, v.a from v as x join v on x.a = v.a", .{ .code = 0, .stdout = "c,a\n40,2\n" });
    try expectScript(two_rows ++ "create view v (x) as select a, b from t; select * from v order by x", .{ .code = 0, .stdout = "x,b\n1,10\n2,20\n" });
    try expectScript(view ++ "create view w as with t as (select 7 as z) select v.c, t.z from v, t; select * from w", .{ .code = 0, .stdout = "c,z\n40,7\n" });
    try expectScript(view ++ "create table u as select * from v; select * from u", .{ .code = 0, .stdout = "a,c\n2,40\n" });
}

test "a view sees nothing of the query around it" {
    const view = two_rows ++ "create view v as select a from t;";
    try expectScript(view ++ "with t as (select 9 as a) select v.a from v, t order by 1", .{ .code = 0, .stdout = "a\n1\n2\n" });
    try expectScript(two_rows ++ "create view v as select a, a + 1 as d from t; select (select max(d) from v where v.a = t.a) as m from t order by 1", .{ .code = 0, .stdout = "m\n2\n3\n" });
}

test "views are replaced and dropped" {
    const view = two_rows ++ "create view v as select a from t;";
    try expectScript(view ++ "create or replace view v as select b from t; select * from v order by b", .{ .code = 0, .stdout = "b\n10\n20\n" });
    try expectScript(view ++ "create view if not exists v as select b from t; select * from v order by a", .{ .code = 0, .stdout = "a\n1\n2\n" });
    try expectScript(view ++ "drop view v; create table v (z int); insert into v values (5); select * from v", .{ .code = 0, .stdout = "z\n5\n" });
    try expectScript(view ++ "drop view v; drop view if exists v, w; select count(*) as n from t", .{ .code = 0, .stdout = "n\n2\n" });
    try expectScript(view ++ "show tables; drop view v; show tables", .{ .code = 0, .stdout = "name\nt\nv\nname\nt\n" });
    for ([_][2][]const u8{
        .{ "create view v as select b from t", "the view v already exists" },
        .{ "create table v (z int)", "a view has this name" },
        .{ "create or replace view t as select 1 as x", "a table has this name" },
        .{ "create view if not exists t as select 1 as x", "a table has this name" },
        .{ "drop view t", "t is a table" },
        .{ "drop view if exists t", "t is a table" },
        .{ "drop view w", "there is no view w" },
        .{ "drop view v; select * from v", "there is no table v" },
        .{ "drop table t", "only DROP VIEW can run yet" },
        .{ "create view \"../v\" as select 1 as x", "a view cannot have this name" },
        .{ "create temporary view w as select 1 as x", "TEMPORARY is not supported yet" },
        .{ "create or replace view if not exists w as select 1 as x", "OR REPLACE and IF NOT EXISTS" },
        .{ "create view w as select a, a from t", "two columns are called a" },
        .{ "create view w (x, y) as select a from t", "2 names for 1 column" },
        .{ "create view w as select nothing from t", "there is no column nothing" },
        .{ "explain create view w as select 1 as x", "EXPLAIN is for queries" },
        .{ "select * from v version as of 1", "a view has no versions" },
    }) |case| {
        const script = try std.mem.concat(testing.allocator, u8, &.{ view, case[0] });
        defer testing.allocator.free(script);
        try expectScript(script, .{ .code = 1, .stderr = case[1] });
    }
}

test "a view is not written to" {
    const view = two_rows ++ "create view v as select a, b from t;";
    for ([_][]const u8{
        "insert into v values (3, 30)",
        "insert into v (a) values (3)",
        "insert overwrite v values (3, 30)",
        "update v set b = 1",
        "delete from v",
        "merge into v using t on v.a = t.a when matched then delete",
    }) |change| {
        const script = try std.mem.concat(testing.allocator, u8, &.{ view, change });
        defer testing.allocator.free(script);
        try expectScript(script, .{ .code = 1, .stderr = "v is a view, and only tables can be written" });
    }
}

test "a view that reads itself is refused" {
    const views = "create view v as select 1 as a; create view w as select a from v;";
    try expectScript(views ++ "create or replace view v as select a from v", .{ .code = 1, .stderr = "v would read itself" });
    try expectScript(views ++ "create or replace view v as select a from w", .{ .code = 1, .stderr = "v would read itself" });
}

test "a mistake in a view is shown where the view is named" {
    const views = "create view v as select 1 as a; create view w as select a + 1 as long_name_for_a_column from v;";
    try expectScript(views ++ "create or replace view v as select 1 as b; select * from w", .{ .code = 1, .stderr = "in the view w: there is no column a" });
    try expectScript(views ++ "drop view v; select * from w", .{ .code = 1, .stderr = "in the view w: there is no table v" });
    try expectScript("create view v as select 1 as a; create view w as select * from v; create or replace view v as select 1 as a, 2 as b; select * from w", .{ .code = 1, .stderr = "its columns are no longer those that it was made with" });
    // Only known when it runs. The place is one of a short query, though the view is long
    try expectScript("create view v as select 'this text is no number at all' as a; create view w as select 1 as b, cast(a as int) as c from v; select * from w", .{ .code = 1, .stdout = "b,c\n", .stderr = "Error at line 1" });
}

test "columns are added, renamed and dropped" {
    try expectScript(two_rows ++ "alter table t add column c text; insert into t values (3, 30, 'x'); select * from t order by a", .{ .code = 0, .stdout = "a,b,c\n1,10,\n2,20,\n3,30,x\n" });
    try expectScript(two_rows ++ "alter table t rename column B to z; insert into t values (3, 30); select z, a from t order by a", .{ .code = 0, .stdout = "z,a\n10,1\n20,2\n30,3\n" });
    try expectScript(two_rows ++ "alter table t drop column a; insert into t values (30); select * from t order by b", .{ .code = 0, .stdout = "b\n10\n20\n30\n" });
    // Values stay with their column, whatever has its name now
    try expectScript(two_rows ++ "alter table t drop column b; alter table t add column b int; insert into t values (3, 30); select * from t order by a", .{ .code = 0, .stdout = "a,b\n1,\n2,\n3,30\n" });
    try expectScript(two_rows ++ "alter table t rename a to x; alter table t rename b to a; alter table t rename x to b; select a, b from t order by a", .{ .code = 0, .stdout = "a,b\n10,1\n20,2\n" });
    try expectScript(two_rows ++ "alter table t add column if not exists B text; alter table t drop column if exists z; alter table if exists u add column c int; select * from t order by a", .{ .code = 0, .stdout = "a,b\n1,10\n2,20\n" });
    // A name that JSON has to escape
    try expectScript(two_rows ++ "alter table t rename a to \"a \"\"q\"\"\"; select b from t where \"a \"\"q\"\"\" = 2", .{ .code = 0, .stdout = "b\n20\n" });
}

test "rows without a column that came later are still found" {
    const added = two_rows ++ "alter table t add column c int; insert into t values (3, 30, 300), (4, 40, null);";
    try expectScript(added ++ "select a from t where c is null order by a", .{ .code = 0, .stdout = "a\n1\n2\n4\n" });
    try expectScript(added ++ "select a from t where c = 300", .{ .code = 0, .stdout = "a\n3\n" });
    try expectScript(added ++ "select a from t where coalesce(c, 7) = 7 and b > 10 order by a", .{ .code = 0, .stdout = "a\n2\n4\n" });
    try expectScript(added ++ "select c from t order by c nulls first limit 3", .{ .code = 0, .stdout = "c\n\n\n\n" });
    try expectScript(added ++ "select count(*) as n, count(c) as c, min(c) as low, max(a) as high from t", .{ .code = 0, .stdout = "n,c,low,high\n4,1,300,4\n" });
    try expectScript(added ++ "update t set c = a where c is null; delete from t where a = 1; select * from t order by a", .{ .code = 0, .stdout = "a,b,c\n2,20,2\n3,30,300\n4,40,4\n" });
    // Several threads reading files with and without the new column
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\"$0" sql "create table t (a int, b int); insert into t values (1, 10), (2, 20); alter table t add column c int; insert into t values (3, 30, 300), (4, 40, null)" &&
        \\"$0" sql --threads 4 --format csv "select a from t where c = 300 order by a; select a from t where c is null order by a"
    ;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = buffer[0..try std.Io.Dir.cwd().realPathFile(testing.io, exe, &buffer)];
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "sh", "-c", script, program }, .cwd = .{ .dir = tmp.dir } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings("a\n3\na\n1\n2\n4\n", result.stdout);
}

test "alter table refuses what it cannot keep" {
    for ([_][2][]const u8{
        .{ "alter table t add column B int", "the table already has a column b" },
        .{ "alter table t add column c int default 5", "DEFAULT is not supported yet" },
        .{ "alter table t add column c int not null", "NOT NULL" },
        .{ "alter table t add column c int primary key", "constraints are not supported yet" },
        .{ "alter table t add column c int[]", "a nested column is not supported yet" },
        .{ "alter table t drop column c", "the table has no column c" },
        .{ "alter table t drop column a; alter table t drop column b", "the only column" },
        .{ "alter table t rename column c to d", "the table has no column c" },
        .{ "alter table t rename column a to B", "the table already has a column b" },
        .{ "alter table t rename to u", "only ADD, DROP and RENAME COLUMN and EXPIRE SNAPSHOTS can run yet" },
        .{ "alter table t alter column a type bigint", "only ADD, DROP and RENAME COLUMN and EXPIRE SNAPSHOTS can run yet" },
        .{ "alter table u add column c int", "there is no table u" },
        .{ "create view v as select 1 as a; alter table v add column c int", "v is a view" },
        .{ "explain alter table t add column c int", "EXPLAIN is for queries" },
    }) |case| {
        const script = try std.mem.concat(testing.allocator, u8, &.{ two_rows, case[0] });
        defer testing.allocator.free(script);
        try expectScript(script, .{ .code = 1, .stderr = case[1] });
    }
}

test "an old version keeps its columns" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const script =
        \\"$0" sql "create table t (a int, b int); insert into t values (1, 10)" &&
        \\id=$(sed 's/.*"current-snapshot-id":\([0-9]*\).*/\1/' "warehouse/t/metadata/$(cat warehouse/t/metadata/version-hint.text).metadata.json") &&
        \\"$0" sql "alter table t rename a to x; alter table t drop b; alter table t add b text; insert into t values (2, 'new')" &&
        \\"$0" sql --format csv "select * from t order by x; select * from t version as of $id"
    ;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = buffer[0..try std.Io.Dir.cwd().realPathFile(testing.io, exe, &buffer)];
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "sh", "-c", script, program }, .cwd = .{ .dir = tmp.dir } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings("x,b\n1,\n2,new\na,b\n1,10\n", result.stdout);
}

test "explain changes nothing" {
    try expectScript(two_rows ++ "explain delete from t", .{ .code = 1, .stderr = "EXPLAIN is for queries" });
}

test "create table refuses what it would forget" {
    try expectScript(two_rows ++ "create table if not exists t (z int); select * from t order by a", .{ .code = 0, .stdout = "a,b\n1,10\n2,20\n" });
    for ([_][2][]const u8{
        .{ "create table n (a int default 5)", "DEFAULT is not supported yet" },
        .{ "create table n (a int generated always as (1))", "GENERATED is not supported yet" },
        .{ "create table n (a int primary key)", "constraints are not supported yet" },
        .{ "create table n (a int, check (a > 0))", "constraints are not supported yet" },
        .{ "create temporary table n (a int)", "TEMPORARY is not supported yet" },
        .{ "create table n (a int) using delta", "only tables of Iceberg" },
        .{ "create table n (x int) as select 1 as a", "columns and a query" },
    }) |case| try expectScript(case[0], .{ .code = 1, .stderr = case[1] });
}

test "the cache can be set" {
    try expectRun(&.{ "sql", "--cache-memory", "0", "--cache-size", "1GB", "select 1 as x" }, .{ .code = 0, .stdout = "1" });
    try expectRun(&.{ "sql", "--cache-memory", "much", "select 1" }, .{ .code = 2, .stderr = "not a size" });
    try expectRun(&.{ "sql", "--cache-dir", "/dev/null/x", "select 1" }, .{ .code = 2, .stderr = "cannot use this folder: '/dev/null/x'" });
}

test "explain analyze runs the query and counts" {
    try expectRun(&.{ "sql", "explain analyze select * from range(5) where range > 2" }, .{ .code = 0, .stdout = "2 rows in " });
    try expectRun(&.{ "sql", "explain analyze select * from range(5) where range > 2" }, .{ .code = 0, .stdout = "gave 5 rows" });
    try expectRun(&.{ "sql", "explain analyze select 1 / 0 + cast('x' as int)" }, .{ .code = 1, .stderr = "x" });
}

test "optimize compacts small files while keeping time travel and refusing unsupported cases" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = buffer[0..try std.Io.Dir.cwd().realPathFile(testing.io, exe, &buffer)];

    const setup =
        \\"$0" sql "create table t (a int, b text); insert into t values (1, 'one'); insert into t values (2, 'two'); insert into t values (3, 'three')" &&
        \\id=$(sed 's/.*"current-snapshot-id":\([0-9]*\).*/\1/' "warehouse/t/metadata/$(cat warehouse/t/metadata/version-hint.text).metadata.json") &&
        \\before_files=$(ls -1 warehouse/t/data/*.parquet | wc -l | tr -d ' ') &&
        \\"$0" sql "alter table t add column c int; alter table t rename column b to label; insert into t values (4, 'four', 40)" &&
        \\"$0" sql "optimize t; optimize table t" &&
        \\after_snap=$(cat warehouse/t/metadata/version-hint.text) &&
        \\"$0" sql --format csv "select * from t order by a; select * from t version as of $id order by a" &&
        \\echo "before=$before_files"
    ;
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "sh", "-c", setup, program }, .cwd = .{ .dir = tmp.dir } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings("a,label,c\n1,one,\n2,two,\n3,three,\n4,four,40\na,b\n1,one\n2,two\n3,three\nbefore=3\n", result.stdout);

    // Check current snapshot points to 1 data file (manifest count / summary)
    const meta_name = try tmp.dir.readFileAlloc(testing.io, "warehouse/t/metadata/version-hint.text", testing.allocator, .limited(256));
    defer testing.allocator.free(meta_name);
    const meta_path = try std.fmt.allocPrint(testing.allocator, "warehouse/t/metadata/{s}.metadata.json", .{std.mem.trim(u8, meta_name, " \t\r\n")});
    defer testing.allocator.free(meta_path);
    const meta_json = try tmp.dir.readFileAlloc(testing.io, meta_path, testing.allocator, .limited(1024 * 1024));
    defer testing.allocator.free(meta_json);
    try expectStream("\"operation\":\"replace\"", meta_json);
    try expectStream("\"total-data-files\":\"1\"", meta_json);

    // Refusals
    try expectScript(two_rows ++ "explain optimize t", .{ .code = 1, .stderr = "EXPLAIN is for queries" });
    try expectScript(two_rows ++ "optimize t where a = 1", .{ .code = 1, .stderr = "WHERE" });
    try expectScript(two_rows ++ "optimize s.t", .{ .code = 1, .stderr = "a table name of more than one part is not supported yet" });
    try expectScript(two_rows ++ "optimize missing_table", .{ .code = 1, .stderr = "there is no table missing_table" });
    try expectScript(two_rows ++ "create view v as select a from t; optimize v", .{ .code = 1, .stderr = "v is a view" });
}

test "expire snapshots removes expired versions and files while keeping retained versions readable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = buffer[0..try std.Io.Dir.cwd().realPathFile(testing.io, exe, &buffer)];

    const script =
        \\"$0" sql "create table t (a int, b text); insert into t values (1, 'first')" &&
        \\s1=$(sed 's/.*"current-snapshot-id":\([0-9]*\).*/\1/' "warehouse/t/metadata/$(cat warehouse/t/metadata/version-hint.text).metadata.json") &&
        \\"$0" sql "insert overwrite t values (2, 'second')" &&
        \\s2=$(sed 's/.*"current-snapshot-id":\([0-9]*\).*/\1/' "warehouse/t/metadata/$(cat warehouse/t/metadata/version-hint.text).metadata.json") &&
        \\"$0" sql "insert into t values (3, 'third')" &&
        \\before_files=$(ls -1 warehouse/t/data/*.parquet | wc -l | tr -d ' ') &&
        \\"$0" sql "alter table t expire snapshots retain last 2; alter table if exists missing_t expire snapshots" &&
        \\after_two=$(ls -1 warehouse/t/data/*.parquet | wc -l | tr -d ' ') &&
        \\"$0" sql --format csv "select * from t order by a; select * from t version as of $s2 order by a" &&
        \\if "$0" sql "select * from t version as of $s1" 2>err.txt; then exit 1; fi &&
        \\grep -q "has no snapshot" err.txt &&
        \\"$0" sql "alter table t expire snapshots older than '2099-01-01T00:00:00Z'" &&
        \\if "$0" sql "select * from t version as of $s2" 2>err2.txt; then exit 1; fi &&
        \\grep -q "has no snapshot" err2.txt &&
        \\"$0" sql --format csv "select * from t order by a" &&
        \\echo "files=$before_files->$after_two"
    ;
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "sh", "-c", script, program }, .cwd = .{ .dir = tmp.dir } });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    try testing.expectEqualStrings("", result.stderr);
    try testing.expectEqualStrings("a,b\n2,second\n3,third\na,b\n2,second\na,b\n2,second\n3,third\nfiles=3->2\n", result.stdout);

    for ([_][2][]const u8{
        .{ "explain alter table t expire snapshots", "EXPLAIN is for queries" },
        .{ "alter table t expire snapshots retain last 0", "RETAIN LAST needs a whole number of at least 1" },
        .{ "alter table t expire snapshots retain last -1", "RETAIN LAST needs a whole number of at least 1" },
        .{ "alter table t expire snapshots retain last 'two'", "RETAIN LAST needs a whole number of at least 1" },
        .{ "alter table t expire snapshots older than 123", "OLDER THAN needs a timestamp" },
        .{ "alter table t expire snapshots older than 'not-a-timestamp'", "not-a-timestamp" },
        .{ "alter table s.t expire snapshots", "a table name of more than one part is not supported yet" },
        .{ "alter table missing_table expire snapshots", "there is no table missing_table" },
        .{ "create view v as select a from t; alter table v expire snapshots", "v is a view" },
    }) |case| {
        const full = try std.mem.concat(testing.allocator, u8, &.{ two_rows, case[0] });
        defer testing.allocator.free(full);
        try expectScript(full, .{ .code = 1, .stderr = case[1] });
    }
}

test "only pages from this computer get the token of the server" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = path_buffer[0..try std.Io.Dir.cwd().realPathFile(io, exe, &path_buffer)];
    var child = try std.process.spawn(io, .{ .argv = &.{ program, "serve", "--port", "0" }, .cwd = .{ .dir = tmp.dir }, .stdin = .ignore, .stdout = .pipe, .stderr = .ignore });
    defer child.kill(io);
    var line_buffer: [256]u8 = undefined;
    var stdout = child.stdout.?.readerStreaming(io, &line_buffer);
    const line = try stdout.interface.takeDelimiterExclusive('\n');
    const from = std.mem.indexOf(u8, line, "127.0.0.1:").? + "127.0.0.1:".len;
    const port = try std.fmt.parseInt(u16, line[from..std.mem.indexOfScalarPos(u8, line, from, ' ').?], 10);

    const Case = struct { method: []const u8 = "GET", host: []const u8 = "127.0.0.1", origin: []const u8 = "", status: []const u8 };
    for ([_]Case{
        // These once ended the server
        .{ .method = "POST", .status = "411" },
        .{ .method = "POST", .host = "example.com", .status = "411" },
        .{ .status = "200" },
        .{ .origin = "Origin: http://localhost:5174\r\n", .status = "200" },
        .{ .origin = "Origin: https://example.com\r\n", .status = "403" },
        .{ .origin = "Origin: null\r\n", .status = "403" },
        // A name of someone else that leads here
        .{ .host = "example.com", .status = "403" },
    }) |case| {
        const address = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        const stream = try address.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var out_buffer: [512]u8 = undefined;
        var writer = stream.writer(io, &out_buffer);
        try writer.interface.print("{s} /v1/local-session HTTP/1.1\r\nHost: {s}\r\n{s}Connection: close\r\n\r\n", .{ case.method, case.host, case.origin });
        try writer.interface.flush();
        var in_buffer: [2048]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        const answer = try reader.interface.allocRemaining(testing.allocator, .limited(4096));
        defer testing.allocator.free(answer);
        try expectStream(case.status, answer[0..@min(answer.len, 16)]);
        const has_token = std.mem.indexOf(u8, answer, "\"token\"") != null;
        try testing.expectEqual(std.mem.eql(u8, case.status, "200"), has_token);
        try testing.expect(std.mem.indexOf(u8, answer, "allow-origin: *") == null);
    }
}

fn appendBe32(buf: *std.ArrayList(u8), value: u32) !void {
    var raw: [4]u8 = undefined;
    std.mem.writeInt(u32, &raw, value, .big);
    try buf.appendSlice(testing.allocator, &raw);
}

fn pgStartupPacket(user: []const u8) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(testing.allocator);
    try appendBe32(&buf, 0);
    try appendBe32(&buf, 196608); // v3.0
    try buf.appendSlice(testing.allocator, "user\x00");
    try buf.appendSlice(testing.allocator, user);
    try buf.append(testing.allocator, 0);
    try buf.appendSlice(testing.allocator, "database\x00scalake\x00\x00");
    std.mem.writeInt(u32, buf.items[0..4], @intCast(buf.items.len), .big);
    return buf.toOwnedSlice(testing.allocator);
}

fn pgMessage(tag: u8, payload: []const u8, trailing_nul: bool) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(testing.allocator);
    try buf.append(testing.allocator, tag);
    const total: u32 = @intCast(4 + payload.len + @intFromBool(trailing_nul));
    try appendBe32(&buf, total);
    try buf.appendSlice(testing.allocator, payload);
    if (trailing_nul) try buf.append(testing.allocator, 0);
    return buf.toOwnedSlice(testing.allocator);
}

const PgFrame = struct {
    tag: u8,
    payload: []u8,
};

fn readPgFrame(reader: *std.Io.Reader) !PgFrame {
    const tag = try reader.takeByte();
    var len_bytes: [4]u8 = undefined;
    try reader.readSliceAll(&len_bytes);
    const len = std.mem.readInt(u32, &len_bytes, .big);
    if (len < 4 or len > (1 << 20)) return error.InvalidFrame;
    const payload = try testing.allocator.alloc(u8, len - 4);
    errdefer testing.allocator.free(payload);
    try reader.readSliceAll(payload);
    return .{ .tag = tag, .payload = payload };
}

test "postgres wire denies bad credentials and returns the same rows as HTTP" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const program = path_buffer[0..try std.Io.Dir.cwd().realPathFile(io, exe, &path_buffer)];
    var child = try std.process.spawn(io, .{
        .argv = &.{ program, "serve", "--port", "0", "--pg-port", "0" },
        .cwd = .{ .dir = tmp.dir },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);

    var line_buffer: [256]u8 = undefined;
    var stdout = child.stdout.?.readerStreaming(io, &line_buffer);
    const line = try stdout.interface.takeDelimiterExclusive('\n');
    const http_from = std.mem.indexOf(u8, line, "http://127.0.0.1:").? + "http://127.0.0.1:".len;
    const http_port = try std.fmt.parseInt(u16, line[http_from..std.mem.indexOfScalarPos(u8, line, http_from, ' ').?], 10);
    const pg_from = std.mem.indexOf(u8, line, "postgres://127.0.0.1:").? + "postgres://127.0.0.1:".len;
    const pg_port = try std.fmt.parseInt(u16, line[pg_from..std.mem.indexOfScalarPos(u8, line, pg_from, ' ').?], 10);

    // Fetch local session token over HTTP
    const token = blk: {
        const http_addr = try std.Io.net.IpAddress.parse("127.0.0.1", http_port);
        const stream = try http_addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var out_buf: [256]u8 = undefined;
        var writer = stream.writer(io, &out_buf);
        try writer.interface.writeAll("GET /v1/local-session HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        try writer.interface.flush();
        var in_buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &in_buf);
        const resp = try reader.interface.allocRemaining(testing.allocator, .limited(4096));
        defer testing.allocator.free(resp);
        const key = "\"token\":\"";
        const start = std.mem.indexOf(u8, resp, key).? + key.len;
        const end = std.mem.indexOfScalarPos(u8, resp, start, '"').?;
        break :blk try testing.allocator.dupe(u8, resp[start..end]);
    };
    defer testing.allocator.free(token);

    // 1. Bad password must be denied with SQLSTATE 28P01 and never echoed
    {
        const pg_addr = try std.Io.net.IpAddress.parse("127.0.0.1", pg_port);
        const stream = try pg_addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var out_buf: [512]u8 = undefined;
        var in_buf: [1024]u8 = undefined;
        var writer = stream.writer(io, &out_buf);
        var reader = stream.reader(io, &in_buf);

        // SSLRequest -> 'N'
        try writer.interface.writeAll("\x00\x00\x00\x08\x04\xd2\x16\x2f");
        try writer.interface.flush();
        try testing.expectEqual(@as(u8, 'N'), try reader.interface.takeByte());

        const startup = try pgStartupPacket("local");
        defer testing.allocator.free(startup);
        try writer.interface.writeAll(startup);
        try writer.interface.flush();

        const challenge = try readPgFrame(&reader.interface);
        defer testing.allocator.free(challenge.payload);
        try testing.expectEqual(@as(u8, 'R'), challenge.tag);
        try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, challenge.payload[0..4], .big));

        const wrong = "wrong-secret-never-echo";
        const pw = try pgMessage('p', wrong, true);
        defer testing.allocator.free(pw);
        try writer.interface.writeAll(pw);
        try writer.interface.flush();

        const denied = try readPgFrame(&reader.interface);
        defer testing.allocator.free(denied.payload);
        try testing.expectEqual(@as(u8, 'E'), denied.tag);
        try expectStream("28P01", denied.payload);
        try testing.expect(std.mem.indexOf(u8, denied.payload, wrong) == null);
    }

    // 2. Valid token authenticates on pg_port, keeps connection open while HTTP also queries, and rows match
    {
        const pg_addr = try std.Io.net.IpAddress.parse("127.0.0.1", pg_port);
        const stream = try pg_addr.connect(io, .{ .mode = .stream });
        defer stream.close(io);
        var out_buf: [1024]u8 = undefined;
        var in_buf: [4096]u8 = undefined;
        var writer = stream.writer(io, &out_buf);
        var reader = stream.reader(io, &in_buf);

        const startup = try pgStartupPacket("local");
        defer testing.allocator.free(startup);
        try writer.interface.writeAll(startup);
        try writer.interface.flush();

        const challenge = try readPgFrame(&reader.interface);
        testing.allocator.free(challenge.payload);

        const pw = try pgMessage('p', token, true);
        defer testing.allocator.free(pw);
        try writer.interface.writeAll(pw);
        try writer.interface.flush();

        const auth_ok = try readPgFrame(&reader.interface);
        defer testing.allocator.free(auth_ok.payload);
        try testing.expectEqual(@as(u8, 'R'), auth_ok.tag);
        try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, auth_ok.payload[0..4], .big));

        while (true) {
            const frame = try readPgFrame(&reader.interface);
            defer testing.allocator.free(frame.payload);
            if (frame.tag == 'Z') break;
        }

        const q = try pgMessage('Q', "create table items (id int, label varchar); insert into items values (1, 'Ada'), (2, 'Lin'); select id, label from items order by id", true);
        defer testing.allocator.free(q);
        try writer.interface.writeAll(q);
        try writer.interface.flush();

        var data_rows: std.ArrayList([]u8) = .empty;
        defer {
            for (data_rows.items) |r| testing.allocator.free(r);
            data_rows.deinit(testing.allocator);
        }
        while (true) {
            const frame = try readPgFrame(&reader.interface);
            if (frame.tag == 'D') {
                try data_rows.append(testing.allocator, frame.payload);
            } else {
                const done = frame.tag == 'Z';
                testing.allocator.free(frame.payload);
                if (done) break;
            }
        }
        try testing.expectEqual(@as(usize, 2), data_rows.items.len);

        // While the Postgres TCP session stays open, HTTP /v1/sql runs the same query and sees the same rows
        const sql = "select id, label from items order by id";
        const http_addr = try std.Io.net.IpAddress.parse("127.0.0.1", http_port);
        const http_stream = try http_addr.connect(io, .{ .mode = .stream });
        defer http_stream.close(io);
        var http_out: [512]u8 = undefined;
        var http_writer = http_stream.writer(io, &http_out);
        try http_writer.interface.print(
            "POST /v1/sql HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
            .{ token, sql.len, sql },
        );
        try http_writer.interface.flush();
        var http_in: [2048]u8 = undefined;
        var http_reader = http_stream.reader(io, &http_in);
        const http_resp = try http_reader.interface.allocRemaining(testing.allocator, .limited(4096));
        defer testing.allocator.free(http_resp);
        try expectStream("\"rows\":[[1,\"Ada\"],[2,\"Lin\"]]", http_resp);

        const bye = try pgMessage('X', "", false);
        defer testing.allocator.free(bye);
        try writer.interface.writeAll(bye);
        try writer.interface.flush();
    }
}
