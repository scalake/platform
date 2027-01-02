//! Local identity for single-user localhost serve. No passwords.

const std = @import("std");
const Io = std.Io;

pub const Identity = struct {
    user: []const u8,
    token: []const u8,
};

pub fn load(gpa: std.mem.Allocator, io: Io, environ: *const std.process.Environ.Map) !Identity {
    const user = environ.get("USER") orelse environ.get("LOGNAME") orelse "local";
    const warehouse = environ.get("SCALAKE_WAREHOUSE") orelse "warehouse";
    Io.Dir.cwd().createDirPath(io, warehouse) catch {};
    const dir_path = try std.fmt.allocPrint(gpa, "{s}/.scalake", .{warehouse});
    defer gpa.free(dir_path);
    Io.Dir.cwd().createDirPath(io, dir_path) catch {};
    const path = try std.fmt.allocPrint(gpa, "{s}/session", .{dir_path});
    defer gpa.free(path);

    if (readToken(gpa, io, path)) |token| {
        return .{ .user = try gpa.dupe(u8, user), .token = token };
    } else |_| {}

    var raw: [16]u8 = undefined;
    io.random(&raw);
    const token = try std.fmt.allocPrint(gpa, "{x}", .{&raw});
    try writeToken(io, path, token);
    return .{ .user = try gpa.dupe(u8, user), .token = token };
}

fn readToken(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]u8 {
    const file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var buffer: [128]u8 = undefined;
    const n = try file.readPositionalAll(io, &buffer, 0);
    const text = std.mem.trim(u8, buffer[0..n], " \t\r\n");
    if (text.len == 0) return error.InvalidToken;
    return gpa.dupe(u8, text);
}

fn writeToken(io: Io, path: []const u8, token: []const u8) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{
        .truncate = true,
        .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
    });
    defer file.close(io);
    try file.writeStreamingAll(io, token);
}

pub fn validToken(identity: Identity, token: []const u8) bool {
    if (token.len == 0 or token.len != identity.token.len) return false;
    var diff: u8 = 0;
    for (token, identity.token) |a, b| diff |= a ^ b;
    return diff == 0;
}

pub fn authorized(identity: Identity, header: ?[]const u8) bool {
    const value = header orelse return false;
    const prefix = "Bearer ";
    if (value.len <= prefix.len) return false;
    if (!std.ascii.startsWithIgnoreCase(value, prefix)) return false;
    return validToken(identity, value[prefix.len..]);
}

test validToken {
    const id: Identity = .{ .user = "eva", .token = "0123456789abcdef0123456789abcdef" };
    try std.testing.expect(validToken(id, "0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!validToken(id, ""));
    try std.testing.expect(!validToken(id, "0123456789abcdef"));
    try std.testing.expect(!validToken(id, "0123456789abcdef0123456789abcdee"));
    try std.testing.expect(authorized(id, "Bearer 0123456789abcdef0123456789abcdef"));
    try std.testing.expect(authorized(id, "bearer 0123456789abcdef0123456789abcdef"));
    try std.testing.expect(!authorized(id, null));
    try std.testing.expect(!authorized(id, "Bearer wrong"));
}
