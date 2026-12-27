//! The cache of objects on S3 that all queries of a process share.

const std = @import("std");
const storage = @import("storage");
const sizeOf = @import("shell.zig").sizeOf;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Settings = struct {
    /// Null is the default, which stays small beside a memory limit
    memory: ?u64 = null,
    dir: ?[]const u8 = null,
    disk: u64 = (storage.Cache.Options{}).disk,

    pub const names = [_][]const u8{ "SCALAKE_CACHE_MEMORY", "SCALAKE_CACHE_SIZE" };

    /// Gives the name of a variable that is not a size.
    pub fn read(s: *Settings, environ: *const std.process.Environ.Map) ?[]const u8 {
        if (valueOf(environ, names[0])) |text| s.memory = parse(text) orelse return names[0];
        if (valueOf(environ, names[1])) |text| s.disk = parse(text) orelse return names[1];
        if (valueOf(environ, "SCALAKE_CACHE_DIR")) |text| s.dir = text;
        return null;
    }

    fn valueOf(environ: *const std.process.Environ.Map, name: []const u8) ?[]const u8 {
        const text = environ.get(name) orelse return null;
        return if (text.len > 0) text else null;
    }

    /// A size, or 0 to keep nothing
    pub fn parse(text: []const u8) ?u64 {
        return if (std.mem.eql(u8, text, "0")) 0 else sizeOf(text);
    }

    pub fn open(s: Settings, gpa: Allocator, io: Io, memory_limit: ?u64) error{ IoFailed, Canceled }!storage.Cache {
        const usual = (storage.Cache.Options{}).memory;
        return .init(gpa, io, .{
            .memory = s.memory orelse if (memory_limit) |limit| @min(usual, limit / 8) else usual,
            .dir = if (s.disk > 0) s.dir else null,
            .disk = s.disk,
        });
    }
};

test Settings {
    var environ: std.process.Environ.Map = .init(std.testing.allocator);
    defer environ.deinit();
    var s: Settings = .{};
    try std.testing.expectEqual(null, s.read(&environ));
    try environ.put("SCALAKE_CACHE_MEMORY", "0");
    try environ.put("SCALAKE_CACHE_DIR", "");
    try std.testing.expectEqual(null, s.read(&environ));
    try std.testing.expectEqual(0, s.memory);
    try std.testing.expectEqual(null, s.dir);
    try environ.put("SCALAKE_CACHE_SIZE", "5");
    try std.testing.expectEqualStrings("SCALAKE_CACHE_SIZE", s.read(&environ).?);

    var small = try (Settings{}).open(std.testing.allocator, std.testing.io, 80 << 20);
    defer small.deinit();
    try std.testing.expectEqual(10 << 20, small.options.memory);
}
