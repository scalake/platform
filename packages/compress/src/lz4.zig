//! LZ4 blocks and frames.
//! https://github.com/lz4/lz4/tree/dev/doc

const std = @import("std");
const Output = @import("output.zig").Output;
const Error = @import("output.zig").Error;
const matchLength = @import("snappy.zig").matchLength;
const Allocator = std.mem.Allocator;
const XxHash32 = std.hash.XxHash32;

/// A block does not know its own length, so `out` ends up with whatever it held.
/// Matches reach back to `start`.
pub fn decompressBlock(in: []const u8, out: *Output, start: usize) Error!void {
    var i: usize = 0;
    while (i < in.len) {
        const token = in[i];
        i += 1;
        const literals = try length(in, &i, token >> 4);
        if (literals > in.len - i) return error.Corrupt;
        try out.append(in[i..][0..literals]);
        i += literals;
        if (i == in.len) return; // the last sequence has no match
        if (in.len - i < 2) return error.Corrupt;
        const distance = std.mem.readInt(u16, in[i..][0..2], .little);
        i += 2;
        const n = try length(in, &i, token & 15);
        try out.repeat(start, distance, n + 4);
    }
    return error.Corrupt; // must end with literals
}

fn length(in: []const u8, i: *usize, nibble: u8) error{Corrupt}!usize {
    var n: usize = nibble;
    if (nibble != 15) return n;
    while (i.* < in.len) {
        const byte = in[i.*];
        i.* += 1;
        n += byte;
        if (byte != 255) return n;
    }
    return error.Corrupt;
}

const hash_bits = 14;

pub fn compressBlock(gpa: Allocator, in: []const u8, out: *std.ArrayList(u8)) (Allocator.Error || error{InputTooLong})!void {
    if (in.len > 0x7e000000) return error.InputTooLong; // the limit of the format
    try out.ensureUnusedCapacity(gpa, in.len + in.len / 255 + 16);
    var table: [1 << hash_bits]u32 = @splat(0);
    var emitted: usize = 0;
    var i: usize = 1;
    var misses: usize = 64;
    // No match starts in the last 12 bytes, or reaches the last 5
    while (i + 12 <= in.len) {
        const word = std.mem.readInt(u32, in[i..][0..4], .little);
        const slot = &table[(word *% 2654435761) >> (32 - hash_bits)];
        const candidate: usize = slot.*;
        slot.* = @intCast(i);
        if (candidate >= i or i - candidate > 65535 or std.mem.readInt(u32, in[candidate..][0..4], .little) != word) {
            i += misses >> 6;
            misses += 1;
            continue;
        }
        misses = 64;
        const n = matchLength(in[0 .. in.len - 5], candidate + 4, i + 4);
        sequence(in[emitted..i], .{ .distance = @intCast(i - candidate), .length = n }, out);
        i += n + 4;
        emitted = i;
    }
    sequence(in[emitted..], null, out);
}

const Match = struct {
    distance: u16,
    /// Without the first four bytes
    length: usize,
};

fn sequence(literals: []const u8, match: ?Match, out: *std.ArrayList(u8)) void {
    const extra = if (match) |m| m.length else 0;
    out.appendAssumeCapacity(@intCast(@as(usize, @min(literals.len, 15)) << 4 | @min(extra, 15)));
    lengthBytes(literals.len, out);
    out.appendSliceAssumeCapacity(literals);
    const m = match orelse return;
    out.appendSliceAssumeCapacity(&.{ @truncate(m.distance), @intCast(m.distance >> 8) });
    lengthBytes(extra, out);
}

fn lengthBytes(n: usize, out: *std.ArrayList(u8)) void {
    if (n < 15) return;
    out.appendNTimesAssumeCapacity(255, (n - 15) / 255);
    out.appendAssumeCapacity(@intCast((n - 15) % 255));
}

const magic = 0x184D2204;

const Flags = packed struct(u8) {
    dictionary: bool = false,
    reserved: bool = false,
    content_checksum: bool = false,
    content_size: bool = false,
    block_checksum: bool = false,
    independent: bool = true,
    version: u2 = 1,
};

/// One or more frames.
pub fn decompressFrame(in: []const u8, out: *Output) Error!void {
    var r: Reader = .{ .rest = in };
    if (in.len == 0) return error.Corrupt;
    while (r.rest.len > 0) {
        const number = try r.int(u32);
        if (number & 0xfffffff0 == 0x184D2A50) { // skippable
            _ = try r.take(try r.int(u32));
            continue;
        }
        if (number != magic) return error.Corrupt;
        const descriptor = r.rest;
        const flags: Flags = @bitCast(try r.int(u8));
        const size_code = try r.int(u8);
        if (flags.version != 1 or flags.reserved or size_code & 0x8f != 0 or size_code >> 4 < 4) return error.Corrupt;
        const max_block = @as(usize, 1) << @intCast(8 + 2 * (size_code >> 4));
        const expected: ?u64 = if (flags.content_size) try r.int(u64) else null;
        if (flags.dictionary) return error.UnsupportedDictionary;
        const described = descriptor[0 .. descriptor.len - r.rest.len];
        if (try r.int(u8) != @as(u8, @truncate(XxHash32.hash(0, described) >> 8))) return error.Corrupt;
        if (expected) |n| if (n > out.limit - out.len) return error.TooLong;

        const start = out.len;
        while (true) {
            const word = try r.int(u32);
            if (word == 0) break;
            const block = try r.take(word & 0x7fffffff);
            if (block.len > max_block) return error.Corrupt;
            if (flags.block_checksum and try r.int(u32) != XxHash32.hash(0, block)) return error.Corrupt;
            const before = out.len;
            if (word >> 31 == 1) {
                try out.append(block);
            } else try decompressBlock(block, out, if (flags.independent) before else start);
            if (out.len - before > max_block) return error.Corrupt;
        }
        const content = out.bytes[start..out.len];
        if (flags.content_checksum and try r.int(u32) != XxHash32.hash(0, content)) return error.Corrupt;
        if (expected) |n| if (n != content.len) return error.Corrupt;
    }
}

pub const Reader = struct {
    rest: []const u8,

    pub fn take(r: *Reader, n: usize) error{Corrupt}![]const u8 {
        if (n > r.rest.len) return error.Corrupt;
        defer r.rest = r.rest[n..];
        return r.rest[0..n];
    }

    pub fn int(r: *Reader, comptime T: type) error{Corrupt}!T {
        const size = @divExact(@bitSizeOf(T), 8); // three bytes for a u24
        return std.mem.readInt(T, (try r.take(size))[0..size], .little);
    }
};

/// One frame with its length and a checksum.
pub fn compressFrame(gpa: Allocator, in: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    const block_size = 4 << 20;
    var header: [15]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], magic, .little);
    header[4] = @bitCast(Flags{ .content_checksum = true, .content_size = true });
    header[5] = 7 << 4;
    std.mem.writeInt(u64, header[6..14], in.len, .little);
    header[14] = @truncate(XxHash32.hash(0, header[4..14]) >> 8);
    try out.appendSlice(gpa, &header);
    var i: usize = 0;
    while (i < in.len) : (i += block_size) {
        const block = in[i..@min(in.len, i + block_size)];
        const at = out.items.len;
        try out.appendNTimes(gpa, 0, 4);
        compressBlock(gpa, block, out) catch |err| switch (err) {
            error.InputTooLong => unreachable,
            error.OutOfMemory => return error.OutOfMemory,
        };
        var size: u32 = @intCast(out.items.len - at - 4);
        if (size >= block.len) {
            out.shrinkRetainingCapacity(at + 4);
            try out.appendSlice(gpa, block);
            size = @intCast(block.len | 1 << 31);
        }
        std.mem.writeInt(u32, out.items[at..][0..4], size, .little);
    }
    var end: [8]u8 = @splat(0);
    std.mem.writeInt(u32, end[4..], XxHash32.hash(0, in), .little);
    try out.appendSlice(gpa, &end);
}
