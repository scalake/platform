//! One config file for bind address, data directory, memory, and storage keys.

const std = @import("std");
const Io = std.Io;

pub const Config = struct {
    bind: ?[]const u8 = null,
    port: ?u16 = null,
    data_dir: ?[]const u8 = null,
    memory_limit: ?[]const u8 = null,
    aws_access_key_id: ?[]const u8 = null,
    aws_secret_access_key: ?[]const u8 = null,
    aws_region: ?[]const u8 = null,
};

pub fn load(gpa: std.mem.Allocator, io: Io, path: []const u8) !Config {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [64 << 10]u8 = undefined;
    const n = try file.readPositionalAll(io, &buffer, 0);
    return parse(gpa, buffer[0..n]);
}

pub fn parse(gpa: std.mem.Allocator, text: []const u8) !Config {
    var config: Config = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidConfig;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, line[eq + 1 ..], " \t");
        const owned = try gpa.dupe(u8, value);
        if (std.mem.eql(u8, key, "bind")) config.bind = owned else if (std.mem.eql(u8, key, "port")) config.port = std.fmt.parseInt(u16, value, 10) catch return error.InvalidConfig else if (std.mem.eql(u8, key, "data_dir")) config.data_dir = owned else if (std.mem.eql(u8, key, "memory_limit")) config.memory_limit = owned else if (std.mem.eql(u8, key, "aws_access_key_id")) config.aws_access_key_id = owned else if (std.mem.eql(u8, key, "aws_secret_access_key")) config.aws_secret_access_key = owned else if (std.mem.eql(u8, key, "aws_region")) config.aws_region = owned else return error.InvalidConfig;
    }
    return config;
}
