//! Compression for whole buffers: Snappy, LZ4, gzip and Zstandard.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const snappy = @import("snappy.zig");
pub const lz4 = @import("lz4.zig");
pub const gzip = @import("gzip.zig");
pub const zstd = @import("zstd.zig");
pub const Output = @import("output.zig").Output;
pub const Error = @import("output.zig").Error;

pub const Codec = enum {
    /// A block without framing
    snappy,
    /// A block without framing, which does not know its length
    lz4_block,
    lz4_frame,
    gzip,
    zstd,
};

/// Scratch memory for any number of calls, one at a time.
pub const Context = struct {
    gpa: Allocator,
    decoder: ?*zstd.Decoder = null,
    encoder: ?*zstd.Encoder = null,

    pub fn init(gpa: Allocator) Context {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Context) void {
        if (self.decoder) |d| self.gpa.destroy(d);
        if (self.encoder) |e| self.gpa.destroy(e);
    }

    /// Fills `out` exactly.
    pub fn decompressInto(self: *Context, codec: Codec, in: []const u8, out: []u8) Error!void {
        var output: Output = .fixed(out);
        try self.decompress(codec, in, &output);
        if (output.len != out.len) return error.Corrupt;
    }

    /// For input of unknown length, which is refused beyond `limit`.
    pub fn decompressAlloc(self: *Context, gpa: Allocator, codec: Codec, in: []const u8, limit: usize) Error![]u8 {
        var output: Output = .growing(gpa, limit);
        errdefer output.deinit();
        try self.decompress(codec, in, &output);
        return output.toOwnedSlice();
    }

    fn decompress(self: *Context, codec: Codec, in: []const u8, out: *Output) Error!void {
        switch (codec) {
            .snappy => try snappy.decompress(in, out),
            .lz4_block => try lz4.decompressBlock(in, out, out.len),
            .lz4_frame => try lz4.decompressFrame(in, out),
            .gzip => try gzip.decompress(in, out),
            .zstd => {
                if (self.decoder == null) self.decoder = try self.gpa.create(zstd.Decoder);
                try self.decoder.?.decompress(in, out);
            },
        }
    }

    /// Appends the compressed `in` to `out`, whose memory is `gpa`'s.
    pub fn compress(self: *Context, gpa: Allocator, codec: Codec, in: []const u8, out: *std.ArrayList(u8)) (Allocator.Error || error{InputTooLong})!void {
        switch (codec) {
            .snappy => try snappy.compress(gpa, in, out),
            .lz4_block => try lz4.compressBlock(gpa, in, out),
            .lz4_frame => try lz4.compressFrame(gpa, in, out),
            .gzip => try gzip.compress(gpa, in, out),
            .zstd => {
                if (self.encoder == null) self.encoder = try self.gpa.create(zstd.Encoder);
                try self.encoder.?.compress(gpa, in, out, .{});
            },
        }
    }
};

test {
    _ = zstd;
    _ = @import("fuzz.zig");
}
