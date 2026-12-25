//! The library every part of Scalake is built from.

const std = @import("std");
const builtin = @import("builtin");

/// What a build says about itself, in the form people paste into bug reports.
pub const Version = struct {
    /// The commit the binary was built from, or null outside a git checkout.
    commit: ?[]const u8 = null,

    pub const number = "0.0.1";

    pub fn format(self: Version, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print(
            \\scalake {s}
            \\commit  {s}
            \\zig     {s}
            \\target  {t}-{t}
            \\
        , .{
            number,
            self.commit orelse "unknown",
            builtin.zig_version_string,
            builtin.cpu.arch,
            builtin.os.tag,
        });
    }
};

test "version text with a commit" {
    var buffer: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{Version{ .commit = "abc1234" }});
    try std.testing.expectEqualStrings(
        "scalake 0.0.1\ncommit  abc1234\nzig     " ++ builtin.zig_version_string ++
            "\ntarget  " ++ @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "\n",
        text,
    );
}

test "version text without a commit" {
    var buffer: [256]u8 = undefined;
    const text = try std.fmt.bufPrint(&buffer, "{f}", .{Version{}});
    try std.testing.expect(std.mem.indexOf(u8, text, "\ncommit  unknown\n") != null);
}
