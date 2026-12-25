const std = @import("std");
const cli = @import("cli.zig");
const commit = @import("build_options").commit;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [512]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &out_buffer);
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &err_buffer);

    const exit = execute(args[@min(1, args.len)..], &stdout.interface, &stderr.interface) catch {
        if (stdout.err) |err| {
            // The reader closed the pipe, as `head` does. That is its choice.
            if (err == error.BrokenPipe) return @intFromEnum(cli.Exit.ok);
            stderr.interface.print("scalake: cannot write the output: {t}\n", .{err}) catch {};
            stderr.interface.flush() catch {};
        }
        return @intFromEnum(cli.Exit.failure);
    };
    return @intFromEnum(exit);
}

fn execute(args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) std.Io.Writer.Error!cli.Exit {
    const exit = try cli.run(args, commit, stdout, stderr);
    try stdout.flush();
    try stderr.flush();
    return exit;
}

test {
    _ = cli;
}
