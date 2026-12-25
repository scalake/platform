//! gzip, RFC 1952 and 1951. Compression uses the standard library. Its
//! decompressor (Zig 0.16.0) panics on damaged input, so that is done here.

const std = @import("std");
const Output = @import("output.zig").Output;
const Error = @import("output.zig").Error;
const Reader = @import("lz4.zig").Reader;
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;

/// One or more members.
pub fn decompress(in: []const u8, out: *Output) Error!void {
    if (in.len == 0) return error.Corrupt;
    var r: Reader = .{ .rest = in };
    while (r.rest.len > 0) {
        try skipHeader(&r);
        const start = out.len;
        var bits: Bits = .{ .rest = r.rest };
        try inflate(&bits, out, start);
        r.rest = try bits.unread(r.rest);
        const content = out.bytes[start..out.len];
        if (try r.int(u32) != std.hash.Crc32.hash(content)) return error.Corrupt;
        if (try r.int(u32) != @as(u32, @truncate(content.len))) return error.Corrupt;
    }
}

fn skipHeader(r: *Reader) error{Corrupt}!void {
    if (try r.int(u24) != 0x088b1f) return error.Corrupt;
    const flags = try r.int(u8);
    if (flags & 0xe0 != 0) return error.Corrupt; // reserved
    _ = try r.take(6);
    if (flags & 4 != 0) _ = try r.take(try r.int(u16));
    // A file name and a comment, each ended by a zero
    for ([_]u8{ 8, 16 }) |flag| if (flags & flag != 0) {
        const end = std.mem.indexOfScalar(u8, r.rest, 0) orelse return error.Corrupt;
        _ = try r.take(end + 1);
    };
    if (flags & 2 != 0) _ = try r.take(2);
}

/// Bits from the front, lowest first. Past the end come zeros, which
/// `exhausted` reports.
const Bits = struct {
    rest: []const u8,
    word: u64 = 0,
    have: u7 = 0,
    /// Zero bytes added past the end
    missing: usize = 0,

    /// At least 56 bits from here on.
    inline fn fill(self: *Bits) void {
        while (self.have <= 56) {
            var byte: u64 = 0;
            if (self.rest.len > 0) {
                byte = self.rest[0];
                self.rest = self.rest[1..];
            } else self.missing += 1;
            self.word |= byte << @intCast(self.have);
            self.have += 8;
        }
    }

    inline fn peek(self: *const Bits, n: u6) usize {
        return @intCast(self.word & ((@as(u64, 1) << n) - 1));
    }

    inline fn skip(self: *Bits, n: u6) void {
        self.word >>= n;
        self.have -= n;
    }

    inline fn take(self: *Bits, n: u6) usize {
        defer self.skip(n);
        return self.peek(n);
    }

    /// Whether bits were used that the input does not have.
    fn exhausted(self: *const Bits) bool {
        return self.missing * 8 > self.have;
    }

    /// The input from the next whole byte on. `all` is what it started with.
    fn unread(self: *const Bits, all: []const u8) error{Corrupt}![]const u8 {
        if (self.exhausted()) return error.Corrupt;
        const back = self.have / 8 - self.missing;
        return all[all.len - self.rest.len - back ..];
    }
};

/// A Huffman code of up to 15 bits. Short codes are looked up, long ones are
/// counted out bit by bit.
fn Code(comptime max_symbols: usize, comptime fast_bits: u4) type {
    return struct {
        fast: [1 << fast_bits]Entry,
        counts: [16]u16,
        symbols: [max_symbols]u16,

        const Self = @This();
        /// Zero bits: the code is longer, or there is none
        const Entry = packed struct(u16) { bits: u4, symbol: u12 };

        fn build(self: *Self, lengths: []const u4) error{Corrupt}!void {
            self.counts = @splat(0);
            for (lengths) |length| self.counts[length] += 1;
            self.counts[0] = 0;
            var left: i32 = 1;
            var longest: usize = 0;
            for (self.counts[1..], 1..) |count, length| {
                left = left * 2 - count;
                if (left < 0) return error.Corrupt; // more codes than there can be
                if (count > 0) longest = length;
            }
            // A single code of one bit, or none at all, may leave a gap
            if (left > 0 and longest > 1) return error.Corrupt;

            var offsets: [16]u16 = undefined;
            var next: [16]u16 = undefined;
            offsets[1] = 0;
            next[1] = 0;
            for (1..15) |i| {
                offsets[i + 1] = offsets[i] + self.counts[i];
                next[i + 1] = (next[i] + self.counts[i]) << 1;
            }
            @memset(&self.fast, .{ .bits = 0, .symbol = 0 });
            for (lengths, 0..) |length, symbol| {
                if (length == 0) continue;
                self.symbols[offsets[length]] = @intCast(symbol);
                offsets[length] += 1;
                const code = next[length];
                next[length] += 1;
                if (length > fast_bits) continue;
                var at: usize = @bitReverse(code) >> @intCast(16 - @as(u5, length));
                while (at < self.fast.len) : (at += @as(usize, 1) << length) {
                    self.fast[at] = .{ .bits = length, .symbol = @intCast(symbol) };
                }
            }
        }

        inline fn read(self: *const Self, bits: *Bits) error{Corrupt}!usize {
            const entry = self.fast[bits.peek(fast_bits)];
            if (entry.bits == 0) return self.readLong(bits);
            bits.skip(entry.bits);
            return entry.symbol;
        }

        fn readLong(self: *const Self, bits: *Bits) error{Corrupt}!usize {
            var code: usize = 0;
            var first: usize = 0;
            var index: usize = 0;
            for (self.counts[1..], 1..) |count, length| {
                code |= bits.word >> @intCast(length - 1) & 1;
                if (code < first + count) {
                    bits.skip(@intCast(length));
                    return self.symbols[index + code - first];
                }
                index += count;
                first = (first + count) << 1;
                code <<= 1;
            }
            return error.Corrupt;
        }
    };
}

const Step = struct { base: u16, bits: u4 };

const length_steps = steps(29, 3, 4, 8);
const distance_steps = steps(30, 1, 2, 4);

/// Each `group` codes need one bit more than the ones before.
fn steps(comptime n: usize, comptime first: u16, comptime group: usize, comptime plain: usize) [n]Step {
    var all: [n]Step = undefined;
    var base: usize = first;
    for (&all, 0..) |*step, i| {
        const bits = if (i < plain) 0 else (i - plain) / group + 1;
        step.* = .{ .base = base, .bits = bits };
        base += 1 << bits;
    }
    if (n == 29) all[28] = .{ .base = 258, .bits = 0 };
    return all;
}

comptime {
    const assert = std.debug.assert;
    assert(length_steps[27].base == 227 and length_steps[27].bits == 5);
    assert(distance_steps[29].base == 24577 and distance_steps[29].bits == 13);
}

const Literals = Code(288, 10);
const Distances = Code(32, 8);

fn inflate(bits: *Bits, out: *Output, start: usize) Error!void {
    var literals: Literals = undefined;
    var distances: Distances = undefined;
    while (true) {
        bits.fill();
        const last = bits.take(1) == 1;
        switch (bits.take(2)) {
            0 => {
                bits.skip(@intCast(bits.have % 8));
                bits.fill();
                const n = bits.take(16);
                if (n ^ bits.take(16) != 0xffff) return error.Corrupt;
                // What was read ahead first, then the rest at once
                var left = n;
                while (left > 0 and bits.have > 0) : (left -= 1) {
                    if (bits.exhausted()) return error.Corrupt;
                    try out.append(&.{@intCast(bits.take(8))});
                }
                if (bits.exhausted() or left > bits.rest.len) return error.Corrupt;
                try out.append(bits.rest[0..left]);
                bits.rest = bits.rest[left..];
            },
            1 => {
                var lengths: [288]u4 = undefined;
                @memset(lengths[0..144], 8);
                @memset(lengths[144..256], 9);
                @memset(lengths[256..280], 7);
                @memset(lengths[280..], 8);
                try literals.build(&lengths);
                try distances.build(&(@as([32]u4, @splat(5))));
                try block(bits, &literals, &distances, out, start);
            },
            2 => {
                try readCodes(bits, &literals, &distances);
                try block(bits, &literals, &distances, out, start);
            },
            else => return error.Corrupt,
        }
        if (last) return;
    }
}

fn readCodes(bits: *Bits, literals: *Literals, distances: *Distances) error{Corrupt}!void {
    bits.fill();
    const n_literals = bits.take(5) + 257;
    const n_distances = bits.take(5) + 1;
    const n_lengths = bits.take(4) + 4;
    if (n_literals > 286 or n_distances > 30) return error.Corrupt;
    var lengths: [286 + 30]u4 = @splat(0);
    const order = [_]u8{ 16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15 };
    for (order[0..n_lengths]) |symbol| {
        bits.fill();
        lengths[symbol] = @intCast(bits.take(3));
    }
    var code: Code(19, 7) = undefined;
    try code.build(lengths[0..19]);
    @memset(lengths[0..19], 0);
    var i: usize = 0;
    const total = n_literals + n_distances;
    while (i < total) {
        bits.fill();
        const symbol = try code.read(bits);
        if (symbol < 16) {
            lengths[i] = @intCast(symbol);
            i += 1;
            continue;
        }
        if (symbol == 16 and i == 0) return error.Corrupt;
        const value = if (symbol == 16) lengths[i - 1] else 0;
        const n = switch (symbol) {
            16 => 3 + bits.take(2),
            17 => 3 + bits.take(3),
            else => 11 + bits.take(7),
        };
        if (n > total - i) return error.Corrupt;
        @memset(lengths[i..][0..n], value);
        i += n;
    }
    if (lengths[256] == 0) return error.Corrupt; // could never end
    try literals.build(lengths[0..n_literals]);
    try distances.build(lengths[n_literals..total]);
}

fn block(bits: *Bits, literals: *const Literals, distances: *const Distances, out: *Output, start: usize) Error!void {
    while (true) {
        bits.fill(); // enough for a length and a distance: 48 bits
        if (bits.exhausted()) return error.Corrupt;
        const symbol = try literals.read(bits);
        if (symbol < 256) {
            try out.reserve(1);
            out.bytes[out.len] = @intCast(symbol);
            out.len += 1;
            continue;
        }
        if (symbol == 256) return;
        if (symbol > 285) return error.Corrupt;
        const length = length_steps[symbol - 257];
        const n = length.base + bits.take(length.bits);
        const code = try distances.read(bits);
        if (code > 29) return error.Corrupt;
        const distance = distance_steps[code];
        try out.repeat(start, distance.base + bits.take(distance.bits), n);
    }
}

pub fn compress(gpa: Allocator, in: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    var allocating: std.Io.Writer.Allocating = .fromArrayList(gpa, out);
    defer out.* = allocating.toArrayList();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const stream = try gpa.create(flate.Compress);
    defer gpa.destroy(stream);
    allocating.ensureUnusedCapacity(64) catch return error.OutOfMemory;
    stream.* = flate.Compress.init(&allocating.writer, window, .gzip, .default) catch return error.OutOfMemory;
    stream.writer.writeAll(in) catch return error.OutOfMemory;
    stream.finish() catch return error.OutOfMemory;
}
