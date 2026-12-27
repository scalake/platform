const std = @import("std");
// Also refuses any Zig version but the pinned one
const core_build = @import("core");

comptime {
    _ = core_build.zig_version;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const commit = b.option([]const u8, "commit", "The commit to report in `scalake version`");

    const strip = b.option(bool, "strip", "Leave out what a debugger needs");

    const core = b.dependency("core", .{ .target = target, .optimize = optimize });
    const options = b.addOptions();
    options.addOption(?[]const u8, "commit", if (commit) |c| (if (c.len == 0) null else c) else null);

    const exe = b.addExecutable(.{
        .name = "scalake",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "core", .module = core.module("core") }},
        }),
    });
    for ([_][]const u8{ "types", "columnar", "parquet", "textfile", "sql", "plan", "exec", "storage", "files", "authdog" }) |name| {
        exe.root_module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    }
    exe.root_module.addImport("scaupdb", b.dependency("scaupdb", .{ .target = target, .optimize = optimize }).module("scaupdb"));
    exe.root_module.addOptions("build_options", options);
    b.installArtifact(exe);

    // The tests run the binary as a person would.
    const test_options = b.addOptions();
    test_options.addOptionPath("exe", exe.getEmittedBin());
    const tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/cli.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    tests.root_module.addOptions("test_options", test_options);
    const unit_tests = b.addTest(.{ .root_module = exe.root_module });

    const test_step = b.step("test", "Run the unit and command line tests");
    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
