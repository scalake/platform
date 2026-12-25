const std = @import("std");
const zstd = @import("zstd.zig");
const lz4 = @import("lz4.zig");
const Output = @import("output.zig").Output;
const Error = @import("output.zig").Error;
const Allocator = std.mem.Allocator;
const Reader = lz4.Reader;

const State = struct { symbol: u8, bits: u8, base: u16 };

/// The states of one finite state entropy code.
fn Table(comptime max_log: u4) type {
    return struct {
        log: u4 = 0,
        states: [1 << max_log]State = undefined,
        present: bool = false,

        const Self = @This();

        fn single(self: *Self, symbol: u8) void {
            self.* = .{ .present = true };
            self.states[0] = .{ .symbol = symbol, .bits = 0, .base = 0 };
        }

        /// `counts` must add up to the number of states.
        fn build(self: *Self, counts: []const i16, log: u4) void {
            const size = @as(usize, 1) << log;
            var symbols: [1 << max_log]u8 = undefined;
            zstd.spread(counts, log, symbols[0..size]);
            var next: [256]u16 = undefined;
            for (counts, next[0..counts.len]) |count, *n| n.* = @intCast(@abs(count));
            for (symbols[0..size], self.states[0..size]) |symbol, *state| {
                const n = next[symbol];
                next[symbol] += 1;
                const bits = log - std.math.log2_int(u16, n);
                state.* = .{ .symbol = symbol, .bits = bits, .base = @intCast((@as(u32, n) << bits) - size) };
            }
            self.log = log;
            self.present = true;
        }

        /// Reads a table description and returns its length.
        fn read(self: *Self, in: []const u8, max_symbols: usize) error{Corrupt}!usize {
            var bits: Forward = .{ .in = in };
            const log = std.math.cast(u4, bits.take(4) + 5) orelse return error.Corrupt;
            if (log > max_log) return error.Corrupt;
            var counts: [256]i16 = undefined;
            var n: usize = 0;
            var remaining: i32 = @as(i32, 1) << log;
            while (remaining > 0) {
                if (n >= max_symbols) return error.Corrupt;
                // Small values take one bit less
                const width = std.math.log2_int(u32, @intCast(remaining + 1)) + 1;
                const half = (@as(u32, 1) << @intCast(width - 1)) - 1;
                const short = (@as(u32, 1) << @intCast(width)) - 1 - @as(u32, @intCast(remaining + 1));
                var value = bits.peek(width);
                if (value & half < short) {
                    value &= half;
                    bits.at += width - 1;
                } else {
                    if (value > half) value -= short;
                    bits.at += width;
                }
                const count: i16 = @intCast(@as(i32, @intCast(value)) - 1);
                counts[n] = count;
                n += 1;
                remaining -= @intCast(@abs(count));
                if (count == 0) while (true) {
                    const zeros = bits.take(2);
                    if (zeros > max_symbols - n) return error.Corrupt;
                    @memset(counts[n..][0..zeros], 0);
                    n += zeros;
                    if (zeros != 3) break;
                };
            }
            if (remaining != 0 or bits.at > in.len * 8) return error.Corrupt;
            self.build(counts[0..n], log);
            return (bits.at + 7) / 8;
        }
    };
}

/// Bits from the front, lowest first. Past the end come zeros.
const Forward = struct {
    in: []const u8,
    at: usize = 0,

    fn peek(self: *Forward, n: u6) u32 {
        const byte = @min(self.at / 8, self.in.len);
        var word: [8]u8 = @splat(0);
        const part = self.in[byte..@min(byte + 8, self.in.len)];
        @memcpy(word[0..part.len], part);
        const value = std.mem.readInt(u64, &word, .little) >> @intCast(self.at % 8);
        return @intCast(value & ((@as(u64, 1) << n) - 1));
    }

    fn take(self: *Forward, n: u6) u32 {
        defer self.at += n;
        return self.peek(n);
    }
};

/// Bits from the back, highest first, as Zstandard writes its streams. Before
/// the beginning come zeros, and `left` turns negative.
const Backward = struct {
    in: []const u8,
    left: isize,

    fn init(in: []const u8) error{Corrupt}!Backward {
        // The highest set bit marks the end
        if (in.len == 0 or in[in.len - 1] == 0) return error.Corrupt;
        return .{ .in = in, .left = @intCast(in.len * 8 - 8 + std.math.log2_int(u8, in[in.len - 1])) };
    }

    inline fn load(self: *const Backward, byte: usize) u64 {
        if (byte + 8 <= self.in.len) return std.mem.readInt(u64, self.in[byte..][0..8], .little);
        var word: [8]u8 = @splat(0);
        const part = self.in[byte..];
        @memcpy(word[0..part.len], part);
        return std.mem.readInt(u64, &word, .little);
    }

    /// At most 56 bits.
    inline fn peek(self: *const Backward, n: u6) u64 {
        const mask = (@as(u64, 1) << n) - 1;
        const start = self.left - n;
        if (start >= 0) {
            const at: usize = @intCast(start);
            return self.load(at / 8) >> @intCast(at % 8) & mask;
        }
        if (self.left <= 0) return 0;
        const have: u6 = @intCast(self.left);
        return (self.load(0) & ((@as(u64, 1) << have) - 1)) << @intCast(n - have);
    }

    inline fn take(self: *Backward, n: u6) u64 {
        const value = self.peek(n);
        self.left -= n;
        return value;
    }
};

const Huffman = struct {
    /// Zero when there is no table yet
    log: u4 = 0,
    entries: [1 << max_log]Entry = undefined,

    const max_log = 11;
    const Entry = struct { symbol: u8, bits: u8 };

    /// Returns the length of the description.
    fn read(self: *Huffman, in: []const u8) error{Corrupt}!usize {
        if (in.len == 0) return error.Corrupt;
        var weights: [256]u8 = undefined;
        var n: usize = 0;
        var used: usize = 1;
        if (in[0] >= 128) {
            n = in[0] - 127;
            used += (n + 1) / 2;
            if (used > in.len) return error.Corrupt;
            for (weights[0..n], 0..) |*weight, i| {
                const pair = in[1 + i / 2];
                weight.* = if (i % 2 == 0) pair >> 4 else pair & 15;
            }
        } else {
            used += in[0];
            if (used > in.len) return error.Corrupt;
            n = try readWeights(in[1..used], &weights);
        }

        // The last weight is what fills the table
        var total: u32 = 0;
        for (weights[0..n]) |weight| {
            if (weight > max_log) return error.Corrupt;
            if (weight > 0) total += @as(u32, 1) << @intCast(weight - 1);
        }
        if (total == 0) return error.Corrupt;
        const log = std.math.log2_int(u32, total) + 1;
        if (log > max_log) return error.Corrupt;
        const missing = (@as(u32, 1) << @intCast(log)) - total;
        if (!std.math.isPowerOfTwo(missing)) return error.Corrupt;
        weights[n] = std.math.log2_int(u32, missing) + 1;
        n += 1;

        var at: usize = 0;
        for (1..@as(usize, log) + 1) |weight| {
            for (weights[0..n], 0..) |w, symbol| {
                if (w != weight) continue;
                const span = @as(usize, 1) << @intCast(weight - 1);
                @memset(self.entries[at..][0..span], .{ .symbol = @intCast(symbol), .bits = @intCast(log + 1 - weight) });
                at += span;
            }
        }
        self.log = @intCast(log);
        return used;
    }

    fn readWeights(in: []const u8, weights: *[256]u8) error{Corrupt}!usize {
        var table: Table(6) = .{};
        const used = try table.read(in, 256);
        var bits: Backward = try .init(in[used..]);
        var a: usize = @intCast(bits.take(table.log));
        var b: usize = @intCast(bits.take(table.log));
        if (bits.left < 0) return error.Corrupt;
        var n: usize = 0;
        // Two states take turns until the bits run out
        while (n < 254) {
            weights[n] = table.states[a].symbol;
            n += 1;
            const state = table.states[a];
            a = state.base + @as(usize, @intCast(bits.take(@intCast(state.bits))));
            if (bits.left < 0) {
                weights[n] = table.states[b].symbol;
                return n + 1;
            }
            std.mem.swap(usize, &a, &b);
        }
        return error.Corrupt;
    }

    fn decode(self: *const Huffman, in: []const u8, out: []u8) error{Corrupt}!void {
        var bits: Backward = try .init(in);
        const log: u6 = self.log;
        var i: usize = 0;
        // 56 bits hold five symbols of up to 11
        while (i + 5 <= out.len and bits.left >= 56) : (i += 5) {
            var word = bits.peek(56) << 8;
            var used: usize = 0;
            inline for (0..5) |k| {
                const entry = self.entries[@intCast(word >> @intCast(64 - @as(u7, log)))];
                out[i + k] = entry.symbol;
                word <<= @intCast(entry.bits);
                used += entry.bits;
            }
            bits.left -= @intCast(used);
        }
        while (i < out.len) : (i += 1) {
            const entry = self.entries[@intCast(bits.peek(log))];
            out[i] = entry.symbol;
            bits.left -= entry.bits;
        }
        if (bits.left != 0) return error.Corrupt;
    }
};

/// About 170 KB of tables and buffers, to be reused.
pub const Decoder = struct {
    huffman: Huffman,
    literal_lengths: Table(9),
    offsets: Table(8),
    match_lengths: Table(9),
    recent: [3]usize,
    buffer: [zstd.max_block]u8,

    /// One or more frames.
    pub fn decompress(self: *Decoder, in: []const u8, out: *Output) Error!void {
        if (in.len == 0) return error.Corrupt;
        var r: Reader = .{ .rest = in };
        while (r.rest.len > 0) {
            const number = try r.int(u32);
            if (number & 0xfffffff0 == 0x184D2A50) {
                _ = try r.take(try r.int(u32));
            } else if (number == zstd.magic) {
                try self.frame(&r, out);
            } else return error.Corrupt;
        }
    }

    /// The length that the first frame states, if it does.
    pub fn statedLength(in: []const u8) ?u64 {
        var r: Reader = .{ .rest = in };
        if ((r.int(u32) catch return null) != zstd.magic) return null;
        return (readHeader(&r) catch return null).size;
    }

    const Header = struct { size: ?u64, window: u64, checksum: bool };

    fn readHeader(r: *Reader) Error!Header {
        const descriptor = try r.int(u8);
        const single_segment = descriptor >> 5 & 1 == 1;
        if (descriptor & 8 != 0) return error.Corrupt; // reserved
        var window: u64 = 0;
        if (!single_segment) {
            const byte = try r.int(u8);
            const base = @as(u64, 1) << @intCast(10 + (byte >> 3));
            window = base + base / 8 * (byte & 7);
        }
        const dictionary: u32 = switch (@as(u2, @truncate(descriptor))) {
            0 => 0,
            1 => try r.int(u8),
            2 => try r.int(u16),
            3 => try r.int(u32),
        };
        if (dictionary != 0) return error.UnsupportedDictionary;
        const size: ?u64 = switch (@as(u2, @intCast(descriptor >> 6))) {
            0 => if (single_segment) try r.int(u8) else null,
            1 => @as(u64, try r.int(u16)) + 256,
            2 => try r.int(u32),
            3 => try r.int(u64),
        };
        return .{ .size = size, .window = if (single_segment) size.? else window, .checksum = descriptor & 4 != 0 };
    }

    fn frame(self: *Decoder, r: *Reader, out: *Output) Error!void {
        const header = try readHeader(r);
        // The whole output is at hand, so a large window costs nothing
        if (header.size) |n| if (n > out.limit - out.len) return error.TooLong;
        const block_limit: usize = @intCast(@min(header.window, zstd.max_block));
        const start = out.len;
        self.huffman.log = 0;
        self.literal_lengths.present = false;
        self.offsets.present = false;
        self.match_lengths.present = false;
        self.recent = .{ 1, 4, 8 };
        while (true) {
            const word = try r.int(u24);
            const size: usize = word >> 3;
            if (size > block_limit) return error.Corrupt;
            switch (@as(u2, @truncate(word >> 1))) {
                0 => try out.append(try r.take(size)),
                1 => try out.appendRepeated(try r.int(u8), size),
                2 => {
                    const before = out.len;
                    try self.block(try r.take(size), out, start, before + block_limit);
                },
                3 => return error.Corrupt,
            }
            if (word & 1 == 1) break;
        }
        const content = out.bytes[start..out.len];
        if (header.size) |n| if (n != content.len) return error.Corrupt;
        if (header.checksum and try r.int(u32) != @as(u32, @truncate(std.hash.XxHash64.hash(0, content)))) return error.Corrupt;
    }

    fn block(self: *Decoder, in: []const u8, out: *Output, start: usize, end: usize) Error!void {
        var r: Reader = .{ .rest = in };
        var literals = try self.readLiterals(&r);
        const first = try r.int(u8);
        const count: usize = if (first < 128)
            first
        else if (first < 255)
            (@as(usize, first) - 128) << 8 | try r.int(u8)
        else
            @as(usize, try r.int(u16)) + 0x7f00;
        if (count == 0) {
            if (r.rest.len != 0 or literals.len > end - out.len) return error.Corrupt;
            return out.append(literals);
        }
        const modes = try r.int(u8);
        if (modes & 3 != 0) return error.Corrupt;
        try readTable(&self.literal_lengths, .literal_length, @truncate(modes >> 6), &r);
        try readTable(&self.offsets, .offset, @truncate(modes >> 4), &r);
        try readTable(&self.match_lengths, .match_length, @truncate(modes >> 2), &r);

        var bits: Backward = try .init(r.rest);
        var ll: usize = @intCast(bits.take(self.literal_lengths.log));
        var of: usize = @intCast(bits.take(self.offsets.log));
        var ml: usize = @intCast(bits.take(self.match_lengths.log));
        for (0..count) |i| {
            const ll_state = self.literal_lengths.states[ll];
            const of_state = self.offsets.states[of];
            const ml_state = self.match_lengths.states[ml];
            const value = (@as(u64, 1) << @intCast(of_state.symbol)) + bits.take(@intCast(of_state.symbol));
            const ml_code = zstd.match_length_codes[ml_state.symbol];
            const match = ml_code.base + @as(usize, @intCast(bits.take(ml_code.bits)));
            const ll_code = zstd.literal_length_codes[ll_state.symbol];
            const length = ll_code.base + @as(usize, @intCast(bits.take(ll_code.bits)));
            if (i + 1 < count) {
                ll = ll_state.base + @as(usize, @intCast(bits.take(@intCast(ll_state.bits))));
                ml = ml_state.base + @as(usize, @intCast(bits.take(@intCast(ml_state.bits))));
                of = of_state.base + @as(usize, @intCast(bits.take(@intCast(of_state.bits))));
            }
            if (bits.left < 0 or length > literals.len or length + match > end - out.len) return error.Corrupt;
            try out.append(literals[0..length]);
            literals = literals[length..];
            const distance = try resolve(&self.recent, @intCast(value), length);
            try out.repeat(start, distance, match);
        }
        if (bits.left != 0 or literals.len > end - out.len) return error.Corrupt;
        try out.append(literals);
    }

    fn readTable(table: anytype, kind: zstd.Kind, mode: u2, r: *Reader) error{Corrupt}!void {
        const p = zstd.parameters(kind);
        switch (mode) {
            0 => table.build(p.default, p.default_log),
            1 => {
                const symbol = try r.int(u8);
                if (symbol >= p.max_symbols) return error.Corrupt;
                table.single(symbol);
            },
            2 => _ = try r.take(try table.read(r.rest, p.max_symbols)),
            3 => if (!table.present) return error.Corrupt,
        }
    }

    /// The bytes that sequences take from, in `in` or in `buffer`.
    fn readLiterals(self: *Decoder, r: *Reader) error{Corrupt}![]const u8 {
        const first = try r.int(u8);
        const kind: u2 = @truncate(first);
        const format: u2 = @truncate(first >> 2);
        if (kind < 2) {
            const size: usize = switch (format) {
                0, 2 => first >> 3,
                1 => first >> 4 | @as(usize, try r.int(u8)) << 4,
                3 => first >> 4 | @as(usize, try r.int(u16)) << 4,
            };
            if (kind == 0) return r.take(size);
            if (size > self.buffer.len) return error.Corrupt;
            @memset(self.buffer[0..size], try r.int(u8));
            return self.buffer[0..size];
        }
        const width: u5 = switch (format) {
            0, 1 => 10,
            2 => 14,
            3 => 18,
        };
        const sizes: u64 = first >> 4 | switch (format) {
            0, 1 => @as(u64, try r.int(u16)) << 4,
            2 => @as(u64, try r.int(u24)) << 4,
            3 => @as(u64, try r.int(u32)) << 4,
        };
        const size: usize = @intCast(sizes & ((@as(u64, 1) << width) - 1));
        const packed_size: usize = @intCast(sizes >> width);
        if (size > self.buffer.len) return error.Corrupt;
        var in = try r.take(packed_size);
        if (kind == 2) in = in[try self.huffman.read(in)..] else if (self.huffman.log == 0) return error.Corrupt;
        const out = self.buffer[0..size];
        if (format == 0) {
            try self.huffman.decode(in, out);
            return out;
        }
        if (in.len < 6) return error.Corrupt;
        const part = (size + 3) / 4;
        if (part * 3 > size) return error.Corrupt;
        var rest = in[6..];
        for (0..4) |i| {
            const n = if (i < 3) std.mem.readInt(u16, in[2 * i ..][0..2], .little) else rest.len;
            if (n > rest.len) return error.Corrupt;
            try self.huffman.decode(rest[0..n], if (i < 3) out[part * i ..][0..part] else out[part * 3 ..]);
            rest = rest[n..];
        }
        return out;
    }
};

/// Turns an offset value into a distance and remembers it. The values 1 to 3
/// mean one of the last three distances.
pub fn resolve(recent: *[3]usize, value: usize, literal_length: usize) error{Corrupt}!usize {
    if (value > 3) {
        // One by one: a single assignment would overwrite what it still reads
        recent[2] = recent[1];
        recent[1] = recent[0];
        recent[0] = value - 3;
        return value - 3;
    }
    const index = value - 1 + @intFromBool(literal_length == 0);
    if (index == 0) return recent[0];
    const distance = if (index == 3) recent[0] -% 1 else recent[index];
    if (distance == 0) return error.Corrupt;
    if (index > 1) recent[2] = recent[1];
    recent[1] = recent[0];
    recent[0] = distance;
    return distance;
}

test "the last three distances" {
    // From the table in section 3.1.1.5 of the RFC
    const steps = [_]struct { value: usize, literals: usize, distance: usize, after: [3]usize }{
        .{ .value = 1114, .literals = 11, .distance = 1111, .after = .{ 1111, 1, 4 } },
        .{ .value = 1, .literals = 22, .distance = 1111, .after = .{ 1111, 1, 4 } },
        .{ .value = 2225, .literals = 22, .distance = 2222, .after = .{ 2222, 1111, 1 } },
        .{ .value = 1114, .literals = 111, .distance = 1111, .after = .{ 1111, 2222, 1111 } },
        .{ .value = 3336, .literals = 33, .distance = 3333, .after = .{ 3333, 1111, 2222 } },
        .{ .value = 2, .literals = 22, .distance = 1111, .after = .{ 1111, 3333, 2222 } },
        .{ .value = 3, .literals = 33, .distance = 2222, .after = .{ 2222, 1111, 3333 } },
        .{ .value = 3, .literals = 0, .distance = 2221, .after = .{ 2221, 2222, 1111 } },
        .{ .value = 1, .literals = 0, .distance = 2222, .after = .{ 2222, 2221, 1111 } },
    };
    var recent: [3]usize = .{ 1, 4, 8 };
    for (steps) |step| {
        try std.testing.expectEqual(step.distance, try resolve(&recent, step.value, step.literals));
        try std.testing.expectEqual(step.after, recent);
    }
}
