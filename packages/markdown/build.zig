const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tests = b.addTest(.{ .root_module = package(b, target, optimize, "src/root.zig") });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);
    b.modules.put(b.allocator, "markdown", tests.root_module) catch @panic("OOM");

    // Fast, with every check still on
    const interop_module = b.createModule(.{
        .root_source_file = b.path("tests/interop.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
    });
    const markdown = package(b, target, .ReleaseSafe, "src/root.zig");
    interop_module.addImport("markdown", markdown);
    interop_module.addImport("columnar", markdown.import_table.get("columnar").?);
    interop_module.addImport("storage", markdown.import_table.get("storage").?);
    const interop = b.addLibrary(.{ .name = "interop", .linkage = .dynamic, .root_module = interop_module });
    b.step("interop", "Build the library that tests/interop.py drives")
        .dependOn(&b.addInstallArtifact(interop, .{}).step);

    const fuzz = b.addExecutable(.{ .name = "fuzz", .root_module = package(b, target, .ReleaseSafe, "src/fuzz.zig") });
    b.step("fuzz-install", "Build the fuzzer").dependOn(&b.addInstallArtifact(fuzz, .{}).step);
    const run = b.addRunArtifact(fuzz);
    if (b.args) |args| run.addArgs(args);
    b.step("fuzz", "Read random documents: zig build fuzz -- SECONDS [SEED]").dependOn(&run.step);
}

fn package(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, root: []const u8) *std.Build.Module {
    const module = b.createModule(.{ .root_source_file = b.path(root), .target = target, .optimize = optimize });
    for ([_][]const u8{ "types", "columnar", "storage", "textfile" }) |name| {
        module.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    }
    return module;
}
