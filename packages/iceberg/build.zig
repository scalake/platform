const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tests = b.addTest(.{ .root_module = module(b, target, optimize, true) });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);
}

fn module(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, public: bool) *std.Build.Module {
    const options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize };
    const out = if (public) b.addModule("iceberg", options) else b.createModule(options);
    for ([_][]const u8{ "types", "storage", "compress", "columnar", "parquet" }) |name| {
        out.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    }
    return out;
}
