//! Zstandard, RFC 8878. This file has what both directions share.

const std = @import("std");

pub const Decoder = @import("zstd_decoder.zig").Decoder;
pub const Encoder = @import("zstd_encoder.zig").Encoder;

pub const magic = 0xFD2FB528;
pub const max_block = 128 << 10;

/// The three numbers of a sequence each have a table of their own.
pub const Kind = enum { literal_length, offset, match_length };

pub const Parameters = struct {
    max_log: u4,
    max_symbols: u8,
    default_log: u4,
    default: []const i16,
};

pub fn parameters(kind: Kind) Parameters {
    return switch (kind) {
        .literal_length => .{ .max_log = 9, .max_symbols = 36, .default_log = 6, .default = &.{
            4, 3, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 1, 1,  1,  2,  2,
            2, 2, 2, 2, 2, 2, 2, 3, 2, 1, 1, 1, 1, 1, -1, -1, -1, -1,
        } },
        .offset => .{ .max_log = 8, .max_symbols = 32, .default_log = 5, .default = &.{
            1, 1, 1, 1, 1, 1, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1,
        } },
        .match_length => .{ .max_log = 9, .max_symbols = 53, .default_log = 6, .default = &.{
            1, 4, 3, 2, 2, 2, 2, 2, 2, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1,  1,  1,  1,  1,  1,  1,  1,
            1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1, -1, -1, -1, -1,
        } },
    };
}

/// A code stands for `base` plus the value of `bits` more bits.
pub const Code = struct { base: u32, bits: u5 };

pub const literal_length_codes = codes(16, 0, &.{ 1, 1, 1, 1, 2, 2, 3, 3, 4, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 });
pub const match_length_codes = codes(32, 3, &.{ 1, 1, 1, 1, 2, 2, 3, 3, 4, 4, 5, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 });

fn codes(comptime plain: usize, comptime first: u32, comptime bits: []const u5) [plain + bits.len]Code {
    var all: [plain + bits.len]Code = undefined;
    var base: u32 = first;
    for (&all, 0..) |*code, i| {
        code.* = .{ .base = base, .bits = if (i < plain) 0 else bits[i - plain] };
        base += @as(u32, 1) << code.bits;
    }
    return all;
}

comptime {
    // Spot checks against the tables of the RFC
    const assert = std.debug.assert;
    assert(literal_length_codes[24].base == 48 and literal_length_codes[25].base == 64);
    assert(literal_length_codes[35].base == 65536 and literal_length_codes.len == 36);
    assert(match_length_codes[42].base == 99 and match_length_codes[43].base == 131);
    assert(match_length_codes[52].base == 65539 and match_length_codes.len == 53);
}

/// Spreads the symbols over the states. Both sides must do it alike.
pub fn spread(counts: []const i16, log: u4, symbols: []u8) void {
    const size = @as(usize, 1) << log;
    std.debug.assert(symbols.len == size);
    var high = size;
    for (counts, 0..) |count, symbol| if (count == -1) {
        high -= 1;
        symbols[high] = @intCast(symbol);
    };
    const step = (size >> 1) + (size >> 3) + 3;
    var at: usize = 0;
    for (counts, 0..) |count, symbol| {
        if (count <= 0) continue;
        for (0..@intCast(count)) |_| {
            symbols[at] = @intCast(symbol);
            while (true) {
                at = (at + step) & (size - 1);
                if (at < high) break;
            }
        }
    }
}

test {
    _ = @import("zstd_decoder.zig");
    _ = @import("zstd_encoder.zig");
}
