const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const compress = b.addModule("compress", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = compress });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);

    const fuzz = b.addExecutable(.{
        .name = "fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/fuzz.zig"),
            .target = target,
            // Fast, with every check still on
            .optimize = .ReleaseSafe,
        }),
    });
    const run = b.addRunArtifact(fuzz);
    if (b.args) |args| run.addArgs(args);
    b.step("fuzz", "Fuzz all codecs: zig build fuzz -- SECONDS [SEED]").dependOn(&run.step);

    const interop = b.addLibrary(.{
        .name = "interop",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/interop.zig"),
            .target = target,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "compress", .module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
            }) }},
        }),
    });
    b.step("interop", "Build the library that tests/interop.py drives")
        .dependOn(&b.addInstallArtifact(interop, .{}).step);
}
