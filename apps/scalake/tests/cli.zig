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
