const std = @import("std");
const exec = @import("exec");
const plan = @import("plan");
const sql = @import("sql");
const storage = @import("storage");
const textfile = @import("textfile");
const Files = @import("files.zig").Files;
const testing = std.testing;

/// The rows as JSON lines, or what went wrong.
fn answer(arena: std.mem.Allocator, files: *Files, text: []const u8, batch_rows: usize) ![]const u8 {
    const parsed = try sql.parse(arena, text);
    if (parsed.errors.len > 0) return parsed.errors[0].message;
    const p = switch (try plan.bind(arena, files.catalog(), parsed.statements[0].kind.query, .{})) {
        .plan => |p| p,
        .fault => |f| return f.message,
    };
    var ctx: exec.Context = .init(testing.allocator);
    defer ctx.deinit();
    ctx.batch_rows = batch_rows;
    var out: std.Io.Writer.Allocating = .init(arena);
    var writer: textfile.write.Json = .{ .gpa = testing.allocator, .out = &out.writer };
    rows(&ctx, p, &writer) catch |err| switch (err) {
        error.Failed => return try arena.dupe(u8, ctx.fault.?.message),
        else => return err,
    };
    return out.written();
}

fn rows(ctx: *exec.Context, p: plan.Plan, writer: *textfile.write.Json) !void {
    var q: exec.Query = try .open(ctx, p);
    defer q.close();
    while (try q.nextBatch(p.columns)) |batch| {
        defer batch.release();
        try writer.write(batch);
    }
}

test "text files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var local: storage.Local = try .init(testing.allocator, io, tmp.dir, .{ .sync = false });
    defer local.deinit();
    for ([_][2][]const u8{
        .{ "a/1.csv", "x,s\n1,a\n2,\n" },
        .{ "a/2.csv", "x,s\n3,\"c,d\"\n" },
        .{ "b/1.csv", "x,s\n1,a\n" },
        .{ "b/2.csv", "x,t\n1,a\n" },
        .{ "c.tsv", "x\ty\n1\t2.5\n" },
        .{ "bad.csv", "x,y\n1,2\n3\n4,5\n" },
        .{ "late.csv", "x\n" ++ "1\n" ** 10_000 ++ "z\n" },
        .{ "bad.json", "{\"x\":1}\n[2]\n" },
        .{ "n.csv", "1;-\n2;5\n" },
        .{ "j.jsonl", "{\"x\":1,\"y\":[1,2]}\n{\"x\":null,\"y\":[]}\n" },
        .{ "docs/r.md", "---\ntitle: Hi\n---\n# One\n" },
        .{ "docs/s/t.md", "text\n" },
        .{ "e.csv", "" },
    }) |file| _ = try local.storage().put(file[0], file[1], .always);

    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    var files: Files = .init(testing.allocator, io, &environ);
    defer files.deinit();

    // $ is the folder
    const cases = [_][2][]const u8{
        .{ "select * from read_csv('$/a/*.csv')", "{\"x\":1,\"s\":\"a\"}\n{\"x\":2,\"s\":null}\n{\"x\":3,\"s\":\"c,d\"}\n" },
        .{ "select s from '$/a/1.csv' as t where t.x = 1", "{\"s\":\"a\"}\n" },
        .{ "select count(*) as n, sum(x) as x from read_csv(['$/a/2.csv', '$/a/1.csv'])", "{\"n\":3,\"x\":6}\n" },
        .{ "select x + y as z from '$/c.tsv'", "{\"z\":3.5}\n" },
        .{ "select column1 from read_csv('$/n.csv', header = false, sep = ';', nullstr = '-')", "{\"column1\":null}\n{\"column1\":5}\n" },
        .{ "select y[1] as y, x from '$/j.jsonl'", "{\"y\":1,\"x\":1}\n{\"y\":null,\"x\":null}\n" },
        .{ "select title, replace(path, '$', '') as path, length(headings) as n from markdown('$/docs/**')", "{\"title\":\"Hi\",\"path\":\"/docs/r.md\",\"n\":1}\n{\"title\":null,\"path\":\"/docs/s/t.md\",\"n\":0}\n" },
        .{ "select x from '$/bad.csv' limit 0", "" },
        .{ "select count(*) as n from (select x from '$/late.csv' limit 10000) as t", "{\"n\":10000}\n" },
        // Mistakes
        .{ "select x from '$/bad.csv'", "$/bad.csv, line 3: there are too few fields" },
        .{ "select x + 1 from '$/late.csv' where x > 1", "$/late.csv, line 10002, column x: the value does not fit the type of its column" },
        .{ "select x from '$/bad.json' where x > 5", "$/bad.json, line 2: this is JSON, but no object" },
        .{ "select * from read_csv('$/b/*.csv')", "$/b/2.csv: it has other columns than the first file" },
        .{ "select * from '$/none.csv'", "$/none.csv: there is no such file" },
        .{ "select * from '$/nowhere/none.csv'", "$/nowhere/none.csv: there is no such file" },
        .{ "select * from read_csv('$/a/*.txt')", "no file is like '$/a/*.txt'" },
        .{ "select * from '$/e.csv'", "$/e.csv: there are no columns" },
        .{ "select * from read_parquet('$/c.tsv')", "$/c.tsv: this is no Parquet file, or it is cut off" },
        .{ "select * from '$/a'", "'$/a' has no ending that says what it is. Use read_parquet, read_csv, read_json, markdown or iceberg_scan" },
        .{ "select * from read_csv('$/a/')", "'$/a/' names no file" },
        .{ "select * from read_csv()", "read_csv takes a path or a list of paths, and options by name" },
        .{ "select * from read_csv('$/a/1.csv', colour = 1)", "read_csv has no option colour" },
        .{ "select * from read_csv('$/a/1.csv', sep = 'ab')", "sep is one character" },
        .{ "select * from read_json('$/j.jsonl', header = true)", "read_json has no option header" },
        .{ "select * from read_csv('http://x/a.csv')", "'http://x/a.csv': files are read from folders and from s3://" },
        .{ "select * from read_csv('s3://x')", "'s3://x' names no file" },
        .{ "select * from read_xml('a')", "there is no table function read_xml" },
        .{ "select t.x from '$/a/1.csv' as t order by x desc", "{\"x\":2}\n{\"x\":1}\n" },
        .{ "with t as (select x from '$/a/1.csv') select x from t where x > (select min(x) from t)", "{\"x\":2}\n" },
    };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| for ([_]usize{ 1, 2, 100 }) |batch_rows| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const text = try std.mem.replaceOwned(u8, arena, case[0], "$", root);
        const expected = try std.mem.replaceOwned(u8, arena, case[1], "$", root);
        const got = answer(arena, &files, text, batch_rows) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
        testing.expectEqualStrings(expected, got) catch |err| {
            std.debug.print("{s}\n", .{case[0]});
            return err;
        };
    };
}
