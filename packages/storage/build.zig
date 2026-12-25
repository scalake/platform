const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const types = b.dependency("types", .{ .target = target, .optimize = optimize }).module("types");
    const storage = b.addModule("storage", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "types", .module = types }},
    });
    const tests = b.addTest(.{ .root_module = storage });
    b.step("test", "Run the unit tests and the conformance suite").dependOn(&b.addRunArtifact(tests).step);

    const s3 = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/s3.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "storage", .module = storage }},
    }) });
    const run = b.addRunArtifact(s3);
    run.has_side_effects = true; // the server is not an input the cache knows
    b.step("test-s3", "Run the conformance suite against SCALAKE_TEST_BUCKET").dependOn(&run.step);
}
