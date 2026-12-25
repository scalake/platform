const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The input does not follow the format, or a checksum is wrong.
    Corrupt,
    /// The output would be longer than the caller allows.
    TooLong,
    /// The input needs a dictionary, which there is no way to supply.
    UnsupportedDictionary,
} || Allocator.Error;

/// Where decompressed bytes go. Nothing is written beyond `limit`, whatever the
/// input asks for.
pub const Output = struct {
    /// Null for a buffer of fixed size
    gpa: ?Allocator,
    bytes: []u8,
    len: usize = 0,
    limit: usize,

    pub fn fixed(buffer: []u8) Output {
        return .{ .gpa = null, .bytes = buffer, .limit = buffer.len };
    }

    pub fn growing(gpa: Allocator, limit: usize) Output {
        return .{ .gpa = gpa, .bytes = &.{}, .limit = limit };
    }

    pub fn deinit(out: *Output) void {
        if (out.gpa) |gpa| gpa.free(out.bytes);
    }

    pub fn toOwnedSlice(out: *Output) Allocator.Error![]u8 {
        const all = try out.gpa.?.realloc(out.bytes, out.len);
        out.bytes = &.{};
        out.len = 0;
        return all;
    }

    /// Makes room for `n` more bytes.
    pub inline fn reserve(out: *Output, n: usize) Error!void {
        if (n > out.bytes.len - out.len) try out.grow(n);
    }

    fn grow(out: *Output, n: usize) Error!void {
        @branchHint(.unlikely);
        if (n > out.limit - out.len) return error.TooLong;
        const gpa = out.gpa.?; // a fixed buffer is as long as its limit
        const wanted = @max(out.len + n, @min(out.limit, @max(out.bytes.len *| 2, 4096)));
        out.bytes = try gpa.realloc(out.bytes, wanted);
    }

    pub inline fn append(out: *Output, bytes: []const u8) Error!void {
        try out.reserve(bytes.len);
        @memcpy(out.bytes[out.len..][0..bytes.len], bytes);
        out.len += bytes.len;
    }

    pub fn appendRepeated(out: *Output, byte: u8, n: usize) Error!void {
        try out.reserve(n);
        @memset(out.bytes[out.len..][0..n], byte);
        out.len += n;
    }

    /// Repeats `n` bytes from `distance` bytes back, not looking further back
    /// than `start`. The two may overlap.
    pub inline fn repeat(out: *Output, start: usize, distance: usize, n: usize) Error!void {
        if (distance == 0 or distance > out.len - start) return error.Corrupt;
        try out.reserve(n);
        const to = out.bytes[out.len..].ptr;
        const from = to - distance;
        out.len += n;
        // 16 at a time may write past the end of the match, not of the buffer
        if (distance >= 16 and out.bytes.len - out.len >= 16) {
            var i: usize = 0;
            while (i < n) : (i += 16) to[i..][0..16].* = from[i..][0..16].*;
        } else for (0..n) |i| to[i] = from[i];
    }
};
