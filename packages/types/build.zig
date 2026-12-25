const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const types = b.addModule("types", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the unit tests and the cast matrix");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = types })).step);
    const matrix = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/matrix.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "types", .module = types }},
    }) });
    test_step.dependOn(&b.addRunArtifact(matrix).step);

    const interop = b.addLibrary(.{
        .name = "interop",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/interop.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "types", .module = types }},
        }),
    });
    b.step("interop", "Build the library that tests/interop.py drives")
        .dependOn(&b.addInstallArtifact(interop, .{}).step);
}
