const std = @import("std");
const builtin = @import("builtin");

/// The one Zig version Scalake builds with. Keep in step with /.prototools.
pub const zig_version = "0.16.0";

comptime {
    if (!std.mem.eql(u8, builtin.zig_version_string, zig_version)) @compileError(
        "Scalake needs Zig " ++ zig_version ++ ", this is Zig " ++ builtin.zig_version_string,
    );
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core = b.addModule("core", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{ .root_module = core });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);
}
