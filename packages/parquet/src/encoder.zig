//! The counterpart of encodings.zig, for the encodings that are written.

const std = @import("std");
const thrift = @import("thrift.zig");
const Hybrid = @import("encodings.zig").Hybrid;
const Allocator = std.mem.Allocator;

/// Appends runs of one value and bit-packed values, whichever is shorter.
pub fn hybrid(comptime T: type, gpa: Allocator, out: *std.ArrayList(u8), values: []const T, width: u6) Allocator.Error!void {
    if (width == 0) {
        if (values.len > 0) try thrift.writeVarint(gpa, out, @as(u64, values.len) << 1);
        return;
    }
    // A short run is not worth the headers around it
    const shortest = @max(8, 32 / @as(usize, width));
    var start: usize = 0; // of what is to be bit-packed
    var i: usize = 0;
    while (i < values.len) {
        var end = i + 1;
        while (end < values.len and values[end] == values[i]) end += 1;
        // Bit-packed values come in groups of eight, so the run may lose some
        const run_start = start + std.mem.alignForward(usize, i - start, 8);
        if (end >= run_start + shortest) {
            try pack(T, gpa, out, values[start..run_start], width);
            try thrift.writeVarint(gpa, out, @as(u64, end - run_start) << 1);
            var bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &bytes, values[i], .little);
            try out.appendSlice(gpa, bytes[0 .. (@as(usize, width) + 7) / 8]);
            start = end;
        }
        i = end;
    }
    try pack(T, gpa, out, values[start..], width);
}

fn pack(comptime T: type, gpa: Allocator, out: *std.ArrayList(u8), values: []const T, width: u6) Allocator.Error!void {
    if (values.len == 0) return;
    const groups = (values.len + 7) / 8;
    try thrift.writeVarint(gpa, out, @as(u64, groups) << 1 | 1);
    const bytes = try out.addManyAsSlice(gpa, groups * width);
    var word: u64 = 0;
    var used: u6 = 0;
    var at: usize = 0;
    for (values) |v| {
        word |= @as(u64, v) << used;
        used += width;
        while (used >= 8) {
            bytes[at] = @truncate(word);
            at += 1;
            word >>= 8;
            used -= 8;
        }
    }
    if (used > 0) {
        bytes[at] = @truncate(word);
        at += 1;
    }
    @memset(bytes[at..], 0);
}

test "runs of all lengths read back" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(8);
    const random = prng.random();
    var values: [3000]u32 = undefined;
    for (0..33) |width| for (0..20) |_| {
        const n = random.uintAtMost(usize, values.len);
        const mask: u32 = @truncate((@as(u64, 1) << @intCast(width)) - 1);
        const longest = random.intRangeAtMost(usize, 1, 60);
        var i: usize = 0;
        while (i < n) {
            const end = @min(n, i + random.intRangeAtMost(usize, 1, longest));
            @memset(values[i..end], random.int(u32) & mask);
            i = end;
        }
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        try hybrid(u32, gpa, &out, values[0..n], @intCast(width));
        var reader: Hybrid = .init(out.items, @intCast(width));
        var back: [values.len]u32 = undefined;
        try reader.read(u32, back[0..n]);
        try std.testing.expectEqualSlices(u32, values[0..n], back[0..n]);
        if (width > 0) try std.testing.expectEqual(0, reader.in.rest.len);
    };
}
