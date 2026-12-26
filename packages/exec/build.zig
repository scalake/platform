const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const root = module(b, "src/root.zig", target, optimize, true);
    // Finds memory that two threads use at the same time without a lock
    const tsan = b.option(bool, "tsan", "Test with the thread sanitizer") orelse false;
    if (tsan) root.sanitize_thread = true;
    // The other code generator ignores the sanitizer without a word
    const tests = b.addTest(.{ .root_module = root, .use_llvm = if (tsan) true else null });
    b.step("test", "Run the unit tests").dependOn(&b.addRunArtifact(tests).step);

    // Fast, with every check still on
    const interop_module = module(b, "tests/interop.zig", target, .ReleaseSafe, false);
    // Without it a thread started in the process of Python has no thread-locals
    interop_module.link_libc = true;
    interop_module.addImport("exec", module(b, "src/root.zig", target, .ReleaseSafe, false));
    const interop = b.addLibrary(.{ .name = "interop", .linkage = .dynamic, .root_module = interop_module });
    b.step("interop", "Build the library that tests/interop.py drives")
        .dependOn(&b.addInstallArtifact(interop, .{}).step);
}

fn module(b: *std.Build, path: []const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, public: bool) *std.Build.Module {
    const options: std.Build.Module.CreateOptions = .{ .root_source_file = b.path(path), .target = target, .optimize = optimize };
    const out = if (public) b.addModule("exec", options) else b.createModule(options);
    for ([_][]const u8{ "types", "columnar", "sql", "plan" }) |name| {
        out.addImport(name, b.dependency(name, .{ .target = target, .optimize = optimize }).module(name));
    }
    return out;
}
