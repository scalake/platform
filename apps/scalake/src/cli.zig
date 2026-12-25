//! The command line: reads arguments, writes to the given streams, and returns
//! the exit code.

const std = @import("std");
const core = @import("core");
const Writer = std.Io.Writer;

pub const Exit = enum(u8) { ok = 0, failure = 1, usage = 2 };

const Command = enum { help, version };

const usage =
    \\Usage: scalake <command>
    \\
    \\Commands:
    \\  version  Print the version, commit, Zig version and target
    \\  help     Print this text
    \\
;

/// `args` leaves out the program name.
pub fn run(args: []const []const u8, commit: ?[]const u8, stdout: *Writer, stderr: *Writer) Writer.Error!Exit {
    if (args.len == 0) {
        try stdout.writeAll(usage);
        return .ok;
    }
    const command = parse(args[0]) orelse
        return refuse(stderr, "unknown command", args[0]);
    if (args.len > 1) return refuse(stderr, "unexpected argument", args[1]);

    switch (command) {
        .help => try stdout.writeAll(usage),
        .version => try stdout.print("{f}", .{core.Version{ .commit = commit }}),
    }
    return .ok;
}

fn parse(word: []const u8) ?Command {
    const flags = std.StaticStringMap(Command).initComptime(.{
        .{ "-h", .help },
        .{ "--help", .help },
        .{ "-V", .version },
        .{ "--version", .version },
    });
    return flags.get(word) orelse std.meta.stringToEnum(Command, word);
}

fn refuse(stderr: *Writer, problem: []const u8, word: []const u8) Writer.Error!Exit {
    try stderr.print("scalake: {s} '{f}'\nRun 'scalake help' for usage.\n", .{
        problem,
        std.ascii.hexEscape(word, .lower),
    });
    return .usage;
}

test "control characters in an argument are escaped" {
    var out_buffer: [64]u8 = undefined;
    var err_buffer: [256]u8 = undefined;
    var out: Writer = .fixed(&out_buffer);
    var err: Writer = .fixed(&err_buffer);
    try std.testing.expectEqual(Exit.usage, try run(&.{"\x1b[2J"}, null, &out, &err));
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "'\\x1b[2J'") != null);
}
