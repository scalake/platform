const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const types = b.dependency("types", .{ .target = target, .optimize = optimize }).module("types");
    const columnar = b.addModule("columnar", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "types", .module = types }},
    });

    const tests = b.addTest(.{ .root_module = columnar });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);

    const interop = b.addLibrary(.{
        .name = "interop",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/interop.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "columnar", .module = columnar }, .{ .name = "types", .module = types } },
        }),
    });
    b.step("interop", "Build the library that tests/interop.py drives")
        .dependOn(&b.addInstallArtifact(interop, .{}).step);
}
