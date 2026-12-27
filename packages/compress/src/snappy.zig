//! Snappy blocks, without the framing format.
//! https://github.com/google/snappy/blob/main/format_description.txt

const std = @import("std");
const Output = @import("output.zig").Output;
const Error = @import("output.zig").Error;
const Allocator = std.mem.Allocator;

/// The length the input claims to have when decompressed.
pub fn decompressedLength(in: []const u8) error{Corrupt}!u32 {
    return (try readLength(in))[0];
}

fn readLength(in: []const u8) error{Corrupt}!struct { u32, usize } {
    var value: u64 = 0;
    for (0..@min(in.len, 5)) |i| {
        value |= @as(u64, in[i] & 0x7f) << @intCast(7 * i);
        if (in[i] < 0x80) return .{ std.math.cast(u32, value) orelse return error.Corrupt, i + 1 };
    }
    return error.Corrupt;
}

pub fn decompress(in: []const u8, out: *Output) Error!void {
    const length, var i = try readLength(in);
    if (length > out.limit - out.len) return error.TooLong;
    const start = out.len;
    while (i < in.len) {
        i = try hurry(in, i, out, start, length);
        if (i == in.len) break;
        const tag = in[i];
        i += 1;
        if (tag & 3 == 0) {
            var n: usize = tag >> 2;
            if (n >= 60) {
                const size = n - 59;
                if (size > in.len - i) return error.Corrupt;
                n = std.mem.readVarInt(u32, in[i..][0..size], .little);
                i += size;
            }
            n += 1;
            if (n > in.len - i or n > length - (out.len - start)) return error.Corrupt;
            try out.append(in[i..][0..n]);
            i += n;
            continue;
        }
        const size: usize = switch (@as(u2, @truncate(tag))) {
            0 => unreachable,
            1 => 1,
            2 => 2,
            3 => 4,
        };
        if (size > in.len - i) return error.Corrupt;
        const n: usize, const distance: usize = switch (size) {
            1 => .{ 4 + (tag >> 2 & 7), @as(usize, tag >> 5) << 8 | in[i] },
            2 => .{ 1 + (tag >> 2), std.mem.readInt(u16, in[i..][0..2], .little) },
            else => .{ 1 + (tag >> 2), std.mem.readInt(u32, in[i..][0..4], .little) },
        };
        i += size;
        if (n > length - (out.len - start)) return error.Corrupt;
        try out.repeat(start, distance, n);
    }
    if (out.len - start != length) return error.Corrupt;
}

/// Does the same for as long as both sides have room for more than is needed, so that
/// 16 bytes are copied where there are fewer. Returns where it stopped.
fn hurry(in: []const u8, first: usize, out: *Output, start: usize, length: usize) error{Corrupt}!usize {
    // The largest element is 64 bytes long, and its last 16 may begin with its end.
    const room = 80;
    var i = first;
    var at = out.len;
    defer out.len = at;
    const end = @min(start + length, out.bytes.len);
    if (end < room or in.len < 32) return i;
    const to = out.bytes;
    while (i <= in.len - 32 and at <= end - room) {
        const tag = in[i];
        if (tag & 3 == 0) {
            const n = @as(usize, tag >> 2) + 1;
            if (n > 16) return i;
            to[at..][0..16].* = in[i + 1 ..][0..16].*;
            i += 1 + n;
            at += n;
            continue;
        }
        const n: usize, const distance: usize = switch (@as(u2, @truncate(tag))) {
            0 => unreachable,
            1 => .{ 4 + @as(usize, tag >> 2 & 7), @as(usize, tag >> 5) << 8 | in[i + 1] },
            2 => .{ 1 + @as(usize, tag >> 2), std.mem.readInt(u16, in[i + 1 ..][0..2], .little) },
            3 => .{ 1 + @as(usize, tag >> 2), std.mem.readInt(u32, in[i + 1 ..][0..4], .little) },
        };
        i += @as(usize, 1) + ([4]u8{ 0, 1, 2, 4 })[tag & 3];
        if (distance == 0 or distance > at - start) return error.Corrupt;
        const from = at - distance;
        if (distance >= 16) {
            var k: usize = 0;
            while (k < n) : (k += 16) to[at + k ..][0..16].* = to[from + k ..][0..16].*;
        } else if (distance >= 8) {
            var k: usize = 0;
            while (k < n) : (k += 8) to[at + k ..][0..8].* = to[from + k ..][0..8].*;
        } else for (0..n) |k| {
            to[at + k] = to[from + k];
        }
        at += n;
    }
    return i;
}

/// Matches do not reach across blocks, so a position fits 16 bits.
const block_size = 1 << 16;
const hash_bits = 14;

pub fn compress(gpa: Allocator, in: []const u8, out: *std.ArrayList(u8)) (Allocator.Error || error{InputTooLong})!void {
    var length = std.math.cast(u32, in.len) orelse return error.InputTooLong;
    // Longest result: all literals
    try out.ensureUnusedCapacity(gpa, 32 + in.len + in.len / 6);
    while (length >= 0x80) : (length >>= 7) out.appendAssumeCapacity(@as(u8, @truncate(length)) | 0x80);
    out.appendAssumeCapacity(@intCast(length));
    var blocks = std.mem.window(u8, in, block_size, block_size);
    while (blocks.next()) |block| if (block.len > 0) compressBlock(block, out);
}

fn compressBlock(in: []const u8, out: *std.ArrayList(u8)) void {
    var table: [1 << hash_bits]u16 = @splat(0);
    var emitted: usize = 0;
    var i: usize = 1;
    var misses: usize = 32;
    while (i + 8 <= in.len) {
        const word = std.mem.readInt(u32, in[i..][0..4], .little);
        const slot = &table[(word *% 0x1e35a7bd) >> (32 - hash_bits)];
        const candidate: usize = slot.*;
        slot.* = @intCast(i);
        if (candidate >= i or std.mem.readInt(u32, in[candidate..][0..4], .little) != word) {
            // The longer nothing matches, the larger the steps
            i += misses >> 5;
            misses += 1;
            continue;
        }
        misses = 32;
        literal(in[emitted..i], out);
        const n = 4 + matchLength(in, candidate + 4, i + 4);
        copy(i - candidate, n, out);
        i += n;
        emitted = i;
    }
    literal(in[emitted..], out);
}

pub fn matchLength(in: []const u8, from: usize, at: usize) usize {
    var n: usize = 0;
    while (at + n + 8 <= in.len) : (n += 8) {
        const difference = std.mem.readInt(u64, in[from + n ..][0..8], .little) ^ std.mem.readInt(u64, in[at + n ..][0..8], .little);
        if (difference != 0) return n + @ctz(difference) / 8;
    }
    while (at + n < in.len and in[from + n] == in[at + n]) n += 1;
    return n;
}

fn literal(bytes: []const u8, out: *std.ArrayList(u8)) void {
    if (bytes.len == 0) return;
    const n = bytes.len - 1; // at most 65535
    if (n < 60) {
        out.appendAssumeCapacity(@intCast(n << 2));
    } else if (n < 256) {
        out.appendSliceAssumeCapacity(&.{ 60 << 2, @intCast(n) });
    } else out.appendSliceAssumeCapacity(&.{ 61 << 2, @truncate(n), @intCast(n >> 8) });
    out.appendSliceAssumeCapacity(bytes);
}

fn copy(distance: usize, length: usize, out: *std.ArrayList(u8)) void {
    var n = length;
    while (n > 0) {
        if (n >= 4 and n <= 11 and distance < 2048) {
            const tag = 1 | (n - 4) << 2 | (distance >> 8) << 5;
            out.appendSliceAssumeCapacity(&.{ @intCast(tag), @truncate(distance) });
            return;
        }
        // Never leaves fewer than 4, which would not fit the short form
        const part: usize = if (n > 64 and n < 68) 60 else @min(n, 64);
        out.appendSliceAssumeCapacity(&.{ @intCast(2 | (part - 1) << 2), @truncate(distance), @intCast(distance >> 8) });
        n -= part;
    }
}
