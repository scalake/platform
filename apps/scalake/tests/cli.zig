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
