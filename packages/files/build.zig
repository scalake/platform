const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tests = b.addTest(.{ .root_module = module(b, "src/root.zig", target, optimize, true) });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);

    // Fast, with every check still on
    const interop_module = module(b, "tests/interop.zig", target, .ReleaseSafe, false);
    interop_module.addImport("files", module(b, "src/root.zig", target, .ReleaseSafe, false));
    interop_module.link_libc = true; // for the environment of the script
    const interop = b.addLibrary(.{ .name = "interop", .linkage = .dynamic, .root_module = interop_module });
    b.step("interop", "Build the library that tests/interop.py drives")
        .dependOn(&b.addInstallArtifact(interop, .{}).step);
}

fn module(b: *std.Build, path: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, public: bool) *std.Build.Module {
    const options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path(path), .target = target, .optimize = optimize };
    const out = if (public) b.addModule("files", options) else b.createModule(options);
    for ([_][]const u8{ "types", "columnar", "storage", "parquet", "textfile", "markdown", "iceberg", "sql", "plan", "exec" }) |name| {
        out.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    }
    return out;
}
