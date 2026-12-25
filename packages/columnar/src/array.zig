const std = @import("std");
const assert = std.debug.assert;

/// Every buffer starts on this boundary and is zero-padded to it.
pub const alignment: std.mem.Alignment = .@"64";

pub const Type = enum {
    boolean,
    int8,
    int16,
    int32,
    int64,
    uint8,
    uint16,
    uint32,
    uint64,
    float32,
    float64,
    /// UTF-8 text
    string,
    /// Any bytes
    binary,

    /// The Zig type of one value.
    pub fn Value(comptime self: Type) type {
        return switch (self) {
            .boolean => bool,
            .int8 => i8,
            .int16 => i16,
            .int32 => i32,
            .int64 => i64,
            .uint8 => u8,
            .uint16 => u16,
            .uint32 => u32,
            .uint64 => u64,
            .float32 => f32,
            .float64 => f64,
            .string, .binary => []const u8,
        };
    }

    pub fn isView(self: Type) bool {
        return self == .string or self == .binary;
    }

    /// Bytes per value in the data buffer. Booleans are packed as bits.
    pub fn width(self: Type) ?usize {
        return switch (self) {
            .boolean => null,
            .int8, .uint8 => 1,
            .int16, .uint16 => 2,
            .int32, .uint32, .float32 => 4,
            .int64, .uint64, .float64 => 8,
            .string, .binary => @sizeOf(View),
        };
    }

    /// Bytes the data buffer needs for `count` values.
    pub fn dataSize(self: Type, count: usize) usize {
        return if (self.width()) |w| count * w else bitmapSize(count);
    }
};

/// One string or binary value: up to 12 bytes inline, or a prefix and a
/// position in one of the array's blocks.
pub const View = extern struct {
    len: i32,
    data: extern union {
        inlined: [inline_max]u8,
        ref: extern struct { prefix: [4]u8, block: i32, offset: i32 },
    },

    pub const inline_max = 12;

    pub const empty: View = .{ .len = 0, .data = .{ .inlined = @splat(0) } };

    pub fn isInline(self: View) bool {
        return self.len <= inline_max;
    }
};

comptime {
    assert(@sizeOf(View) == 16);
    // The layout is little-endian, and so is every platform we build for.
    assert(@import("builtin").cpu.arch.endian() == .little);
}

pub fn bitmapSize(bits: usize) usize {
    return bits / 8 + @intFromBool(bits % 8 != 0);
}

pub fn getBit(bitmap: [*]const u8, index: usize) bool {
    return bitmap[index / 8] >> @intCast(index % 8) & 1 != 0;
}

/// Counts the zero bits in `[offset, offset + length)`.
pub fn countUnset(bitmap: [*]const u8, offset: usize, length: usize) usize {
    var set: usize = 0;
    var i = offset;
    const end = offset + length;
    while (i < end and i % 8 != 0) : (i += 1) set += @intFromBool(getBit(bitmap, i));
    while (i + 64 <= end) : (i += 64) set += @popCount(std.mem.readInt(u64, bitmap[i / 8 ..][0..8], .little));
    while (i < end) : (i += 1) set += @intFromBool(getBit(bitmap, i));
    return length - set;
}

/// One column. It borrows its buffers from the batch it belongs to.
pub const Array = struct {
    type: Type,
    length: usize,
    /// Position of the first value in the buffers.
    offset: usize = 0,
    null_count: usize = 0,
    /// One bit per value, 0 for null. Absent when nothing is null.
    validity: ?[*]const u8 = null,
    data: [*]align(8) const u8,
    /// Where values too long to be inline live.
    blocks: []const []const u8 = &.{},

    pub fn isNull(self: Array, row: usize) bool {
        assert(row < self.length);
        const validity = self.validity orelse return false;
        return !getBit(validity, self.offset + row);
    }

    /// The value at `row`, which must not be null.
    pub fn value(self: Array, comptime t: Type, row: usize) t.Value() {
        assert(self.type == t);
        assert(!self.isNull(row));
        return switch (t) {
            .boolean => getBit(self.data, self.offset + row),
            .string, .binary => self.bytes(&self.views()[row]),
            else => self.values(t)[row],
        };
    }

    /// All values of a fixed-width column.
    pub fn values(self: Array, comptime t: Type) []const t.Value() {
        comptime assert(t != .boolean and !t.isView());
        assert(self.type == t);
        const all: [*]const t.Value() = @ptrCast(self.data);
        return all[self.offset..][0..self.length];
    }

    pub fn views(self: Array) []const View {
        assert(self.type.isView());
        const all: [*]const View = @ptrCast(self.data);
        return all[self.offset..][0..self.length];
    }

    fn bytes(self: Array, view: *const View) []const u8 {
        const len: usize = @intCast(view.len);
        if (view.isInline()) return view.data.inlined[0..len];
        const ref = view.data.ref;
        return self.blocks[@intCast(ref.block)][@intCast(ref.offset)..][0..len];
    }

    /// Part of the column, without copying.
    pub fn slice(self: Array, start: usize, length: usize) Array {
        assert(start + length <= self.length);
        var part = self;
        part.offset += start;
        part.length = length;
        part.null_count = if (self.validity) |v| countUnset(v, part.offset, length) else 0;
        return part;
    }

    /// Whether both columns hold the same values and nulls. Floats compare by
    /// bits, so a NaN equals itself.
    pub fn eql(a: Array, b: Array) bool {
        if (a.type != b.type or a.length != b.length) return false;
        switch (a.type) {
            inline else => |t| for (0..a.length) |row| {
                if (a.isNull(row) != b.isNull(row)) return false;
                if (a.isNull(row)) continue;
                const x = a.value(t, row);
                const y = b.value(t, row);
                const same = switch (t) {
                    .string, .binary => std.mem.eql(u8, x, y),
                    .float32 => @as(u32, @bitCast(x)) == @as(u32, @bitCast(y)),
                    .float64 => @as(u64, @bitCast(x)) == @as(u64, @bitCast(y)),
                    else => x == y,
                };
                if (!same) return false;
            },
        }
        return true;
    }
};

test "countUnset agrees with counting one by one" {
    var prng: std.Random.DefaultPrng = .init(1);
    var bitmap: [64]u8 = undefined;
    prng.random().bytes(&bitmap);
    for (0..80) |offset| for (0..400) |length| {
        var expected: usize = 0;
        for (offset..offset + length) |i| expected += @intFromBool(!getBit(&bitmap, i));
        try std.testing.expectEqual(expected, countUnset(&bitmap, offset, length));
    };
}
