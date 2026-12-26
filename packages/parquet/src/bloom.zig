//! Split block bloom filters.
//! https://github.com/apache/parquet-format/blob/master/BloomFilter.md

const std = @import("std");

const Block = [8]u32;
const salt: Block = .{ 0x47b6137b, 0x44974d91, 0x8824ad5b, 0xa2b7289d, 0x705495c7, 0x2df1424b, 0x9efc4947, 0x5c6bfb31 };

pub fn hash(plain: []const u8) u64 {
    return std.hash.XxHash64.hash(0, plain);
}

/// Bytes for `n` distinct values, with about 1% false positives. A power of
/// two, which some readers insist on.
pub fn size(n: usize) usize {
    const wanted = std.math.clamp(n *| 21 / 16, @sizeOf(Block), 128 << 20);
    return std.math.ceilPowerOfTwoAssert(usize, wanted);
}

pub fn insert(filter: []align(4) u8, h: u64) void {
    const blocks: []Block = @ptrCast(filter);
    const block = &blocks[@intCast(((h >> 32) * blocks.len) >> 32)];
    const x: @Vector(8, u32) = @splat(@truncate(h));
    const bits: @Vector(8, u5) = @intCast(x *% @as(@Vector(8, u32), salt) >> @splat(27));
    block.* = @as(@Vector(8, u32), block.*) | @as(@Vector(8, u32), @splat(1)) << bits;
}

pub fn mayHave(filter: []align(4) const u8, h: u64) bool {
    const blocks: []const Block = @ptrCast(filter);
    const block: @Vector(8, u32) = blocks[@intCast(((h >> 32) * blocks.len) >> 32)];
    const x: @Vector(8, u32) = @splat(@truncate(h));
    const bits: @Vector(8, u5) = @intCast(x *% @as(@Vector(8, u32), salt) >> @splat(27));
    const mask = @as(@Vector(8, u32), @splat(1)) << bits;
    return @reduce(.And, block & mask == mask);
}

test mayHave {
    var filter: [1024]u8 align(4) = @splat(0);
    for (0..800) |i| insert(&filter, hash(std.mem.asBytes(&i)));
    var wrong: usize = 0;
    for (0..800) |i| try std.testing.expect(mayHave(&filter, hash(std.mem.asBytes(&i))));
    for (800..10_800) |i| wrong += @intFromBool(mayHave(&filter, hash(std.mem.asBytes(&i))));
    try std.testing.expect(wrong < 500);
}
