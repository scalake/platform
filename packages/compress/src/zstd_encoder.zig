const std = @import("std");
const zstd = @import("zstd.zig");
const resolve = @import("zstd_decoder.zig").resolve;
const matchLength = @import("snappy.zig").matchLength;
const Allocator = std.mem.Allocator;

/// Bits written lowest first. Readers go through them from the back.
const Bits = struct {
    out: []u8,
    len: usize = 0,
    word: u64 = 0,
    used: u7 = 0,

    /// At most 31 bits. `out` must have room, which the callers see to.
    inline fn put(self: *Bits, value: u64, n: u6) void {
        std.debug.assert(value >> n == 0);
        self.word |= value << @intCast(self.used);
        self.used += n;
        if (self.used >= 32) {
            std.mem.writeInt(u32, self.out[self.len..][0..4], @truncate(self.word), .little);
            self.len += 4;
            self.word >>= 32;
            self.used -= 32;
        }
    }

    /// Whole bytes, filled up with zeros. Returns all of them.
    fn finish(self: *Bits) []u8 {
        while (self.used > 0) : (self.used -|= 8) {
            self.out[self.len] = @truncate(self.word);
            self.len += 1;
            self.word >>= 8;
        }
        return self.out[0..self.len];
    }

    /// Marks the end for readers that start there.
    fn close(self: *Bits) []u8 {
        self.put(1, 1);
        return self.finish();
    }
};

/// A finite state entropy code, for writing.
const Fse = struct {
    log: u4 = 0,
    next: [512]u16 = undefined,
    symbols: [64]Transform = undefined,

    const Transform = struct { bits: u32, find: i32 };

    fn single(self: *Fse) void {
        self.log = 0;
        self.next[0] = 1;
        @memset(&self.symbols, .{ .bits = 0, .find = 0 });
    }

    fn build(self: *Fse, counts: []const i16, log: u4) void {
        const size = @as(u32, 1) << log;
        var spread: [512]u8 = undefined;
        zstd.spread(counts, log, spread[0..size]);
        var first: [65]u32 = undefined;
        first[0] = 0;
        for (counts, 0..) |count, i| first[i + 1] = first[i] + @abs(count);
        var at = first;
        for (spread[0..size], 0..) |symbol, state| {
            self.next[at[symbol]] = @intCast(size + state);
            at[symbol] += 1;
        }
        for (counts, 0..) |signed, i| {
            const count: u32 = @abs(signed);
            const before: i32 = @intCast(first[i]);
            if (count == 0) continue;
            if (count == 1) {
                self.symbols[i] = .{ .bits = (@as(u32, log) << 16) - size, .find = before - 1 };
                continue;
            }
            const most: u5 = @intCast(log - std.math.log2_int(u32, count - 1));
            self.symbols[i] = .{ .bits = (@as(u32, most) << 16) - (count << most), .find = before - @as(i32, @intCast(count)) };
        }
        self.log = log;
    }

    fn start(self: *const Fse, symbol: u8) u32 {
        if (self.log == 0) return 1;
        const t = self.symbols[symbol];
        const n: u5 = @intCast((t.bits + (1 << 15)) >> 16);
        const value = (@as(u32, n) << 16) - t.bits;
        return self.next[@intCast(@as(i32, @intCast(value >> n)) + t.find)];
    }

    inline fn encode(self: *const Fse, state: *u32, symbol: u8, bits: *Bits) void {
        if (self.log == 0) return;
        const t = self.symbols[symbol];
        const n: u5 = @intCast((state.* +% t.bits) >> 16);
        bits.put(state.* & ((@as(u32, 1) << n) - 1), n);
        state.* = self.next[@intCast(@as(i32, @intCast(state.* >> n)) + t.find)];
    }

    fn end(self: *const Fse, state: u32, bits: *Bits) void {
        bits.put(state & ((@as(u32, 1) << self.log) - 1), self.log);
    }
};

/// Scales counts so that they add up to `1 << log` and none that was there
/// becomes zero.
fn normalize(histogram: []const u32, total: u32, log: u4, counts: []i16) void {
    const size = @as(u32, 1) << log;
    var left: i32 = @intCast(size);
    for (histogram, counts) |n, *count| {
        const share = (@as(u64, n) * size + total / 2) / total;
        count.* = if (n == 0) 0 else @intCast(@max(1, share));
        left -= count.*;
    }
    while (left != 0) {
        // The most frequent symbol notices a change least
        const largest = std.mem.indexOfMax(i16, counts);
        const change = if (left > 0) left else @max(left, -@divTrunc(@as(i32, counts[largest]) + 1, 2));
        counts[largest] += @intCast(change);
        left -= change;
    }
}

/// The counterpart of `Table.read` in the decoder.
fn writeCounts(counts: []const i16, log: u4, out: []u8) []u8 {
    var bits: Bits = .{ .out = out };
    bits.put(log - 5, 4);
    var remaining: i32 = @as(i32, 1) << log;
    var i: usize = 0;
    while (remaining > 0) {
        const width: u6 = @intCast(std.math.log2_int(u32, @intCast(remaining + 1)) + 1);
        const half = (@as(u32, 1) << @intCast(width - 1)) - 1;
        const short = (@as(u32, 1) << @intCast(width)) - 1 - @as(u32, @intCast(remaining + 1));
        const count = counts[i];
        i += 1;
        const value: u32 = @intCast(count + 1);
        if (value < short) bits.put(value, width - 1) else bits.put(if (value > half) value + short else value, width);
        remaining -= @intCast(@abs(count));
        if (count == 0) {
            var zeros: usize = 0;
            while (counts[i + zeros] == 0) zeros += 1;
            i += zeros;
            while (zeros >= 3) : (zeros -= 3) bits.put(3, 2);
            bits.put(zeros, 2);
        }
    }
    return bits.finish();
}

const Sequence = struct { literals: u32, match: u32, offset_value: u32 };

/// About 1.5 MB of tables and buffers, to be reused.
pub const Encoder = struct {
    long: [1 << long_bits]u32,
    short: [1 << short_bits]u32,
    literals: [zstd.max_block]u8,
    sequences: [zstd.max_block / min_match + 1]Sequence,
    codes: [3][zstd.max_block / min_match + 1]u8,
    block: [2 * zstd.max_block]u8,

    const long_bits = 17;
    const short_bits = 16;
    const min_match = 5;
    /// Matches do not reach further back, so readers need no more memory.
    const window = 8 << 20;

    pub const Options = struct { checksum: bool = false };

    /// Appends one frame that states its length.
    pub fn compress(self: *Encoder, gpa: Allocator, in: []const u8, out: *std.ArrayList(u8), options: Options) (Allocator.Error || error{InputTooLong})!void {
        if (in.len >= 1 << 32) return error.InputTooLong; // positions are 32 bits
        const size: u32 = @intCast(in.len);
        // With a small length readers need just that much
        const single_segment = in.len <= window;
        const code: u8 = if (size < 256 and single_segment) 0 else if (size >= 256 and size < 65536 + 256) 1 else 2;
        try out.ensureUnusedCapacity(gpa, 20);
        out.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, zstd.magic)));
        out.appendAssumeCapacity(code << 6 | @as(u8, @intFromBool(single_segment)) << 5 | @as(u8, @intFromBool(options.checksum)) << 2);
        if (!single_segment) out.appendAssumeCapacity((23 - 10) << 3);
        switch (code) {
            0 => out.appendAssumeCapacity(@intCast(size)),
            1 => out.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u16, @intCast(size - 256)))),
            else => out.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, size))),
        }

        @memset(&self.long, 0);
        @memset(&self.short, 0);
        var recent: [3]usize = .{ 1, 4, 8 };
        var at: usize = 0;
        while (true) {
            const end = @min(in.len, at + zstd.max_block);
            const last = end == in.len;
            try self.compressBlock(gpa, in, at, end, last, &recent, out);
            at = end;
            if (last) break;
        }
        if (options.checksum) {
            const hash: u32 = @truncate(std.hash.XxHash64.hash(0, in));
            try out.appendSlice(gpa, &std.mem.toBytes(std.mem.nativeToLittle(u32, hash)));
        }
    }

    fn compressBlock(self: *Encoder, gpa: Allocator, in: []const u8, start: usize, end: usize, last: bool, recent: *[3]usize, out: *std.ArrayList(u8)) Allocator.Error!void {
        const raw = in[start..end];
        const header = struct {
            fn bytes(is_last: bool, kind: u2, size: usize) [3]u8 {
                const word: u24 = @intCast(size << 3 | @as(usize, kind) << 1 | @intFromBool(is_last));
                return .{ @truncate(word), @truncate(word >> 8), @truncate(word >> 16) };
            }
        }.bytes;
        try out.ensureUnusedCapacity(gpa, raw.len + 3);
        if (raw.len > 3 and std.mem.allEqual(u8, raw, raw[0])) {
            out.appendSliceAssumeCapacity(&header(last, 1, raw.len));
            out.appendAssumeCapacity(raw[0]);
            return;
        }
        var distances = recent.*;
        if (raw.len >= 32) {
            const found = self.findMatches(in[0..end], start, &distances);
            if (self.encodeBlock(found.literals, found.sequences, raw.len)) |bytes| {
                // A raw block would leave the distances as they were
                recent.* = distances;
                out.appendSliceAssumeCapacity(&header(last, 2, bytes.len));
                out.appendSliceAssumeCapacity(bytes);
                return;
            }
        }
        out.appendSliceAssumeCapacity(&header(last, 0, raw.len));
        out.appendSliceAssumeCapacity(raw);
    }

    const Found = struct { literals: usize, sequences: usize };

    fn hashLong(word: u64) usize {
        return @intCast((word *% 0xcf1bbcdcb7a56463) >> (64 - long_bits));
    }

    fn hashShort(word: u64) usize {
        return @intCast(((word << 24) *% 889523592379) >> (64 - short_bits));
    }

    /// Fills `literals` and `sequences` for the bytes from `start` on.
    fn findMatches(self: *Encoder, in: []const u8, start: usize, recent: *[3]usize) Found {
        var found: Found = .{ .literals = 0, .sequences = 0 };
        var emitted = start;
        var i = start + @intFromBool(start == 0);
        const lowest = struct {
            fn of(at: usize) usize {
                return at -| window;
            }
        }.of;
        while (i + 9 <= in.len) {
            const word = std.mem.readInt(u64, in[i..][0..8], .little);
            const long = &self.long[hashLong(word)];
            const short = &self.short[hashShort(word)];
            const long_at: usize = long.*;
            const short_at: usize = short.*;
            long.* = @intCast(i);
            short.* = @intCast(i);

            var from: usize = undefined;
            var n: usize = 0;
            const again = i + 1 - @min(recent[0], i + 1);
            if (recent[0] <= i and again >= lowest(i + 1) and
                std.mem.readInt(u32, in[again..][0..4], .little) == @as(u32, @truncate(word >> 8)))
            {
                // The last distance once more costs next to nothing
                i += 1;
                from = again;
                n = 4 + matchLength(in, from + 4, i + 4);
            } else if (long_at < i and long_at >= lowest(i) and std.mem.readInt(u64, in[long_at..][0..8], .little) == word) {
                from = long_at;
                n = 8 + matchLength(in, from + 8, i + 8);
            } else if (short_at < i and short_at >= lowest(i) and
                (std.mem.readInt(u64, in[short_at..][0..8], .little) ^ word) << 24 == 0)
            {
                from = short_at;
                n = min_match + matchLength(in, from + min_match, i + min_match);
                // A longer one may start at the next byte
                const next_word = std.mem.readInt(u64, in[i + 1 ..][0..8], .little);
                const next = &self.long[hashLong(next_word)];
                const next_at: usize = next.*;
                next.* = @intCast(i + 1);
                if (next_at <= i and next_at >= lowest(i + 1) and std.mem.readInt(u64, in[next_at..][0..8], .little) == next_word) {
                    const longer = 8 + matchLength(in, next_at + 8, i + 9);
                    if (longer > n) {
                        i += 1;
                        from = next_at;
                        n = longer;
                    }
                }
            } else {
                i += 1 + (i - emitted) / 256;
                continue;
            }
            while (i > emitted and from > lowest(i) and in[i - 1] == in[from - 1]) {
                i -= 1;
                from -= 1;
                n += 1;
            }
            const literals = in[emitted..i];
            @memcpy(self.literals[found.literals..][0..literals.len], literals);
            found.literals += literals.len;
            self.sequences[found.sequences] = .{
                .literals = @intCast(literals.len),
                .match = @intCast(n),
                .offset_value = offsetValue(recent, i - from, literals.len),
            };
            found.sequences += 1;

            // Two positions inside the match, for what comes later
            for ([_]usize{ i + 2, i + n - 2 }) |at| if (at + 8 <= in.len) {
                const w = std.mem.readInt(u64, in[at..][0..8], .little);
                self.long[hashLong(w)] = @intCast(at);
                self.short[hashShort(w)] = @intCast(at);
            };
            i += n;
            emitted = i;
        }
        const rest = in[emitted..];
        @memcpy(self.literals[found.literals..][0..rest.len], rest);
        found.literals += rest.len;
        return found;
    }

    fn offsetValue(recent: *[3]usize, distance: usize, literals: usize) u32 {
        const value: u32 = if (literals > 0)
            if (distance == recent[0]) 1 else if (distance == recent[1]) 2 else if (distance == recent[2]) 3 else @intCast(distance + 3)
        else if (distance == recent[1]) 1 else if (distance == recent[2]) 2 else if (distance + 1 == recent[0]) 3 else @intCast(distance + 3);
        const resolved = resolve(recent, value, literals) catch unreachable;
        std.debug.assert(resolved == distance);
        return value;
    }

    /// The content of a compressed block, or null if that is no gain.
    fn encodeBlock(self: *Encoder, n_literals: usize, n_sequences: usize, raw_size: usize) ?[]const u8 {
        var at = writeLiterals(self.literals[0..n_literals], &self.block);
        const out = self.block[at..];
        if (n_sequences < 128) {
            out[0] = @intCast(n_sequences);
            at += 1;
        } else if (n_sequences < 0x7f00) {
            out[0] = @intCast((n_sequences >> 8) + 128);
            out[1] = @truncate(n_sequences);
            at += 2;
        } else {
            out[0] = 255;
            std.mem.writeInt(u16, out[1..3], @intCast(n_sequences - 0x7f00), .little);
            at += 3;
        }
        if (n_sequences > 0) at = self.writeSequences(self.sequences[0..n_sequences], at);
        return if (at < raw_size) self.block[0..at] else null;
    }

    fn writeSequences(self: *Encoder, sequences: []const Sequence, start: usize) usize {
        const n = sequences.len;
        for (sequences, self.codes[0][0..n], self.codes[1][0..n], self.codes[2][0..n]) |s, *ll, *of, *ml| {
            ll.* = lengthCode(&zstd.literal_length_codes, 16, s.literals);
            of.* = std.math.log2_int(u32, s.offset_value);
            ml.* = lengthCode(&zstd.match_length_codes, 32, s.match);
        }
        const modes = &self.block[start];
        modes.* = 0;
        var at = start + 1;
        var tables: [3]Fse = undefined;
        for (&tables, 0..) |*table, i| {
            const mode, const size = chooseTable(@enumFromInt(i), self.codes[i][0..n], table, self.block[at..]);
            modes.* |= @as(u8, mode) << @intCast(6 - 2 * i);
            at += size;
        }

        // From the last to the first, because it is read from the back
        var bits: Bits = .{ .out = self.block[at..] };
        var states: [3]u32 = undefined;
        for (&states, &tables, 0..) |*state, *table, i| state.* = table.start(self.codes[i][n - 1]);
        var i = n;
        while (i > 0) {
            i -= 1;
            if (i + 1 < n) for ([_]usize{ 1, 2, 0 }) |k| tables[k].encode(&states[k], self.codes[k][i], &bits);
            const s = sequences[i];
            const ll = zstd.literal_length_codes[self.codes[0][i]];
            const ml = zstd.match_length_codes[self.codes[2][i]];
            bits.put(s.literals - ll.base, ll.bits);
            bits.put(s.match - ml.base, ml.bits);
            const code = self.codes[1][i];
            bits.put(s.offset_value - (@as(u32, 1) << @intCast(code)), @intCast(code));
        }
        for ([_]usize{ 2, 1, 0 }) |k| tables[k].end(states[k], &bits);
        return at + bits.close().len;
    }

    fn lengthCode(codes: []const zstd.Code, plain: usize, value: u32) u8 {
        const first = codes[0].base;
        if (value < first + plain) return @intCast(value - first);
        var low = plain;
        var high = codes.len;
        while (high - low > 1) {
            const middle = (low + high) / 2;
            if (codes[middle].base <= value) low = middle else high = middle;
        }
        return @intCast(low);
    }

    /// The cheapest table for `codes`: its mode and the bytes it took in `out`.
    fn chooseTable(kind: zstd.Kind, codes: []const u8, table: *Fse, out: []u8) struct { u2, usize } {
        const p = zstd.parameters(kind);
        var histogram: [64]u32 = @splat(0);
        for (codes) |code| histogram[code] += 1;
        var n = histogram.len;
        while (histogram[n - 1] == 0) n -= 1;
        if (histogram[codes[0]] == codes.len) {
            out[0] = codes[0];
            table.single();
            return .{ 1, 1 };
        }
        const default_cost: f64 = if (n > p.default.len) std.math.inf(f64) else cost(histogram[0..n], p.default[0..n], p.default_log);
        const total: u32 = @intCast(codes.len);
        const log = tableLog(total, n, p.max_log);
        var counts: [64]i16 = undefined;
        normalize(histogram[0..n], total, log, counts[0..n]);
        const description = writeCounts(counts[0..n], log, out);
        const own_cost = cost(histogram[0..n], counts[0..n], log) + @as(f64, @floatFromInt(description.len * 8));
        if (default_cost <= own_cost) {
            table.build(p.default, p.default_log);
            return .{ 0, 0 };
        }
        table.build(counts[0..n], log);
        return .{ 2, description.len };
    }

    fn cost(histogram: []const u32, counts: []const i16, log: u4) f64 {
        var bits: f64 = 0;
        for (histogram, counts) |n, count| {
            if (n > 0) bits += @as(f64, @floatFromInt(n)) * (@as(f64, @floatFromInt(log)) - std.math.log2(@as(f64, @floatFromInt(@abs(count)))));
        }
        return bits;
    }

    fn tableLog(total: u32, symbols: usize, max: u4) u4 {
        const needed = std.math.log2_int_ceil(usize, symbols) + 1;
        const useful = std.math.log2_int(u32, total) -| 1;
        return @intCast(std.math.clamp(@max(needed, useful), 5, max));
    }
};

const Codes = struct {
    log: u4,
    /// How many symbols, up to the last one used
    count: usize,
    values: [256]u16,
    lengths: [256]u4,
};

/// Writes the literals of a block and returns how many bytes that took.
fn writeLiterals(literals: []const u8, out: []u8) usize {
    if (literals.len > 0 and std.mem.allEqual(u8, literals, literals[0]) and literals.len > 3) {
        const at = literalsHeader(1, literals.len, out);
        out[at] = literals[0];
        return at + 1;
    }
    if (literals.len >= 64) if (writeHuffman(literals, out)) |size| return size;
    const at = literalsHeader(0, literals.len, out);
    @memcpy(out[at..][0..literals.len], literals);
    return at + literals.len;
}

fn literalsHeader(kind: u8, size: usize, out: []u8) usize {
    if (size < 32) {
        out[0] = @intCast(kind | size << 3);
        return 1;
    }
    if (size < 4096) {
        std.mem.writeInt(u16, out[0..2], @intCast(kind | 1 << 2 | size << 4), .little);
        return 2;
    }
    std.mem.writeInt(u24, out[0..3], @intCast(kind | 3 << 2 | size << 4), .little);
    return 3;
}

fn writeHuffman(literals: []const u8, out: []u8) ?usize {
    var histogram: [256]u32 = @splat(0);
    for (literals) |c| histogram[c] += 1;
    const codes = buildCodes(&histogram);
    var bits: usize = 0;
    for (histogram, codes.lengths) |n, length| bits += n * @as(usize, length);
    if (bits / 8 + 20 >= literals.len) return null;

    const four = literals.len >= 1024;
    const format: u8, const width: u6, const header: usize = if (literals.len < 1024) .{ 0, 10, 3 } else if (literals.len < 16384) .{ 2, 14, 4 } else .{ 3, 18, 5 };
    var at = header + (writeWeights(&codes, out[header..]) orelse return null);
    if (four) {
        const jump = at;
        at += 6;
        const part = (literals.len + 3) / 4;
        for (0..4) |i| {
            const piece = literals[part * i .. @min(literals.len, part * (i + 1))];
            const size = writeStream(piece, &codes, out[at..]);
            if (i < 3) std.mem.writeInt(u16, out[jump + 2 * i ..][0..2], std.math.cast(u16, size) orelse return null, .little);
            at += size;
        }
    } else at += writeStream(literals, &codes, out[at..]);
    const size = at - header;
    if (size >= literals.len) return null; // also keeps it within the width
    const word: u64 = 2 | @as(u64, format) << 2 | @as(u64, literals.len) << 4 | @as(u64, size) << (4 + width);
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, word, .little);
    @memcpy(out[0..header], bytes[0..header]);
    return at;
}

fn writeStream(literals: []const u8, codes: *const Codes, out: []u8) usize {
    var bits: Bits = .{ .out = out };
    var i = literals.len;
    while (i > 0) {
        i -= 1;
        bits.put(codes.values[literals[i]], codes.lengths[literals[i]]);
    }
    return bits.close().len;
}

/// Huffman codes of at most 11 bits. At least two symbols must be in use.
fn buildCodes(histogram: *const [256]u32) Codes {
    const max_log = 11;
    var symbols: [256]u8 = undefined;
    var n: usize = 0;
    for (histogram, 0..) |count, symbol| if (count > 0) {
        symbols[n] = @intCast(symbol);
        n += 1;
    };
    std.debug.assert(n >= 2);
    std.mem.sortUnstable(u8, symbols[0..n], histogram, struct {
        fn lessThan(h: *const [256]u32, a: u8, b: u8) bool {
            return h[a] < h[b];
        }
    }.lessThan);

    // Join the two rarest until one is left: leaves first, then inner nodes in
    // the order they are made, both ascending
    var weights: [511]u32 = undefined;
    var parents: [511]u16 = undefined;
    for (symbols[0..n], weights[0..n]) |symbol, *weight| weight.* = histogram[symbol];
    var leaf: usize = 0;
    var inner: usize = n;
    for (n..2 * n - 1) |node| {
        var sum: u32 = 0;
        for (0..2) |_| {
            const pick = if (leaf < n and (inner >= node or weights[leaf] <= weights[inner])) &leaf else &inner;
            sum += weights[pick.*];
            parents[pick.*] = @intCast(node);
            pick.* += 1;
        }
        weights[node] = sum;
    }
    var depths: [511]u16 = undefined;
    depths[2 * n - 2] = 0;
    var node = 2 * n - 2;
    while (node > 0) {
        node -= 1;
        depths[node] = depths[parents[node]] + 1;
    }

    // Shorten what is too long, then lengthen others until the codes fit again
    var lengths: [256]u4 = undefined; // of `symbols`, rarest first
    var room: i32 = 1 << max_log;
    for (lengths[0..n], depths[0..n]) |*length, depth| {
        length.* = @intCast(@min(depth, max_log));
        room -= @as(i32, 1) << (max_log - length.*);
    }
    while (room < 0) {
        for (lengths[0..n]) |*length| {
            if (length.* == max_log) continue;
            length.* += 1;
            room += @as(i32, 1) << (max_log - length.*);
            break;
        }
    }
    // There may be room left now: the most frequent get shorter codes
    var i = n;
    while (i > 0 and room > 0) {
        i -= 1;
        while (lengths[i] > 1 and room >= @as(i32, 1) << (max_log - lengths[i])) {
            room -= @as(i32, 1) << (max_log - lengths[i]);
            lengths[i] -= 1;
        }
    }
    std.debug.assert(room == 0);

    var codes: Codes = .{ .log = std.mem.max(u4, lengths[0..n]), .count = 0, .values = undefined, .lengths = @splat(0) };
    for (symbols[0..n], lengths[0..n]) |symbol, length| codes.lengths[symbol] = length;
    // The order of the decoder's table: longest codes first, then by symbol
    var at: u32 = 0;
    var length = codes.log;
    while (length > 0) : (length -= 1) {
        for (codes.lengths, 0..) |l, symbol| if (l == length) {
            codes.values[symbol] = @intCast(at >> (codes.log - length));
            at += @as(u32, 1) << (codes.log - length);
            codes.count = @max(codes.count, symbol + 1);
        };
    }
    return codes;
}

/// Describes the codes. The last symbol is left out: it follows from the others.
fn writeWeights(codes: *const Codes, out: []u8) ?usize {
    var weights: [255]u8 = undefined;
    const n = codes.count - 1;
    var histogram: [12]u32 = @splat(0);
    for (weights[0..n], codes.lengths[0..n]) |*weight, length| {
        weight.* = if (length == 0) 0 else @as(u8, codes.log) + 1 - length;
        histogram[weight.*] += 1;
    }
    const plain = if (n <= 128) 1 + (n + 1) / 2 else null;
    if (n > 2 and std.mem.max(u32, &histogram) < n) {
        var kinds = histogram.len;
        while (histogram[kinds - 1] == 0) kinds -= 1;
        const log = Encoder.tableLog(@intCast(n), kinds, 6);
        var counts: [12]i16 = undefined;
        normalize(histogram[0..kinds], @intCast(n), log, counts[0..kinds]);
        var table: Fse = .{};
        table.build(counts[0..kinds], log);
        const size = writeCounts(counts[0..kinds], log, out[1..]).len;
        var bits: Bits = .{ .out = out[1 + size ..] };
        // Two states take turns. The first weight belongs to the first.
        var states: [2]u32 = undefined;
        states[(n - 1) % 2] = table.start(weights[n - 1]);
        states[(n - 2) % 2] = table.start(weights[n - 2]);
        var i = n - 2;
        while (i > 0) {
            i -= 1;
            table.encode(&states[i % 2], weights[i], &bits);
        }
        table.end(states[1], &bits);
        table.end(states[0], &bits);
        const all = size + bits.close().len;
        if (all < 128 and (plain == null or 1 + all < plain.?)) {
            out[0] = @intCast(all);
            return 1 + all;
        }
    }
    const size = plain orelse return null;
    out[0] = @intCast(127 + n);
    @memset(out[1..size], 0);
    for (weights[0..n], 0..) |weight, i| out[1 + i / 2] |= if (i % 2 == 0) weight << 4 else weight;
    return size;
}
