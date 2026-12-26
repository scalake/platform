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
