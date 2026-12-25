const std = @import("std");
const storage = @import("storage.zig");

/// Bytes in memory as an object. Both must outlive it.
pub fn object(bytes: *const []const u8) storage.Object {
    return .{ .context = @ptrCast(@constCast(bytes)), .vtable = &.{ .read = read, .close = close }, .size = bytes.len, .etag = .{} };
}

fn read(context: *anyopaque, ranges: []const storage.Range) storage.Error!void {
    const bytes: *const []const u8 = @ptrCast(@alignCast(context));
    for (ranges) |range| @memcpy(range.buffer, bytes.*[@intCast(range.offset)..][0..range.buffer.len]);
}

fn close(_: *anyopaque) void {}
