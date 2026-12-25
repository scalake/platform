const std = @import("std");
const types = @import("types");
const DataType = types.DataType;
const Kind = DataType.Kind;
const Value = types.Value;
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

/// Every buffer starts on this boundary and is zero-padded to it.
pub const alignment: std.mem.Alignment = .@"64";

/// What the data buffer of a column holds.
pub const Layout = enum {
    /// One bit per value
    bits,
    /// One value of `Slot(kind)` each
    fixed,
    /// One `View` per value
    views,
    /// `length + 1` positions in the child, for lists and maps
    offsets,
    /// Nothing: the values are in the children
    none,

    pub fn of(kind: Kind) Layout {
        return switch (kind) {
            .boolean => .bits,
            .string, .binary => .views,
            .list, .map => .offsets,
            .@"struct" => .none,
            else => .fixed,
        };
    }
};

/// The Zig type of one value of a scalar column.
pub fn Scalar(comptime kind: Kind) type {
    return switch (kind) {
        .boolean => bool,
        .int8 => i8,
        .int16 => i16,
        .int32, .date => i32,
        .int64, .time, .timestamp, .timestamp_tz => i64,
        .uint8 => u8,
        .uint16 => u16,
        .uint32 => u32,
        .uint64 => u64,
        .float32 => f32,
        .float64 => f64,
        .decimal => i128,
        .interval => types.Interval,
        .string, .binary => []const u8,
        .list, .@"struct", .map => @compileError("nested columns are read through their children"),
    };
}

/// Bytes per value in the data buffer, for every layout but bits and none.
pub fn slotSize(kind: Kind) usize {
    return switch (kind) {
        .string, .binary => @sizeOf(View),
        .list, .map => @sizeOf(i32),
        .boolean, .@"struct" => unreachable,
        inline else => |k| @sizeOf(Scalar(k)),
    };
}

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
    assert(@sizeOf(types.Interval) == 16);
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
    type: DataType,
    length: usize,
    /// Position of the first value in the buffers, and in a struct's children.
    offset: usize = 0,
    null_count: usize = 0,
    /// One bit per value, 0 for null. Absent when nothing is null.
    validity: ?[*]const u8 = null,
    data: [*]align(16) const u8,
    /// Where strings too long to be inline live.
    blocks: []const []const u8 = &.{},
    /// The elements of a list; the fields of a struct; for a map one struct of
    /// key and value.
    children: []const Array = &.{},

    pub fn isNull(self: Array, row: usize) bool {
        assert(row < self.length);
        const validity = self.validity orelse return false;
        return !getBit(validity, self.offset + row);
    }

    /// The value at `row` of a scalar column, which must not be null.
    pub fn value(self: Array, comptime kind: Kind, row: usize) Scalar(kind) {
        assert(self.type == kind);
        assert(!self.isNull(row));
        return switch (comptime Layout.of(kind)) {
            .bits => getBit(self.data, self.offset + row),
            .views => self.bytes(&self.views()[row]),
            else => self.values(kind)[row],
        };
    }

    /// All values of a fixed-width column.
    pub fn values(self: Array, comptime kind: Kind) []const Scalar(kind) {
        comptime assert(Layout.of(kind) == .fixed);
        assert(self.type == kind);
        const all: [*]const Scalar(kind) = @ptrCast(self.data);
        return all[self.offset..][0..self.length];
    }

    pub fn views(self: Array) []const View {
        assert(Layout.of(self.type) == .views);
        const all: [*]const View = @ptrCast(self.data);
        return all[self.offset..][0..self.length];
    }

    /// For a list or map: row `i` holds the child rows from `offsets()[i]` up to
    /// `offsets()[i + 1]`.
    pub fn offsets(self: Array) []const i32 {
        assert(Layout.of(self.type) == .offsets);
        const all: [*]const i32 = @ptrCast(self.data);
        return all[self.offset..][0 .. self.length + 1];
    }

    fn bytes(self: Array, view: *const View) []const u8 {
        const len: usize = @intCast(view.len);
        if (view.isInline()) return view.data.inlined[0..len];
        const ref = view.data.ref;
        return self.blocks[@intCast(ref.block)][@intCast(ref.offset)..][0..len];
    }

    /// The elements of row `row` of a list, or the entries of a map.
    pub fn elements(self: Array, row: usize) Array {
        const range = self.offsets()[row..][0..2];
        return self.children[0].slice(@intCast(range[0]), @intCast(range[1] - range[0]));
    }

    /// Field `index` of a struct column, with one row per row of the struct.
    pub fn field(self: Array, index: usize) Array {
        assert(self.type == .@"struct");
        return self.children[index].slice(self.offset, self.length);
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

    /// Row `row` as a single value of any type. Strings point into the column.
    pub fn get(self: Array, arena: Allocator, row: usize) Allocator.Error!Value {
        if (self.isNull(row)) return .null;
        switch (self.type) {
            .boolean => return .{ .boolean = self.value(.boolean, row) },
            inline .float32, .float64 => |_, k| return .{ .float = self.value(k, row) },
            inline .string, .binary => |_, k| return .{ .bytes = self.value(k, row) },
            .date => return .{ .date = self.value(.date, row) },
            inline .time, .timestamp, .timestamp_tz => |_, k| return .{ .micros = self.value(k, row) },
            .interval => return .{ .interval = self.value(.interval, row) },
            .list => {
                const part = self.elements(row);
                const items = try arena.alloc(Value, part.length);
                for (items, 0..) |*item, i| item.* = try part.get(arena, i);
                return .{ .items = items };
            },
            .@"struct" => {
                const items = try arena.alloc(Value, self.children.len);
                for (items, self.children) |*item, child| item.* = try child.get(arena, self.offset + row);
                return .{ .items = items };
            },
            .map => {
                const part = self.elements(row);
                const entries = try arena.alloc(Value.Entry, part.length);
                for (entries, 0..) |*entry, i| entry.* = .{
                    .key = try part.children[0].get(arena, part.offset + i),
                    .value = try part.children[1].get(arena, part.offset + i),
                };
                return .{ .entries = entries };
            },
            inline else => |_, k| return .{ .int = self.value(k, row) },
        }
    }

    /// Whether both columns hold the same values and nulls. Floats compare by
    /// bits, so a NaN equals itself.
    pub fn eql(a: Array, b: Array) bool {
        if (!a.type.eql(b.type) or a.length != b.length) return false;
        return for (0..a.length) |row| {
            if (!a.rowEql(row, b, row)) break false;
        } else true;
    }

    fn rowEql(a: Array, i: usize, b: Array, j: usize) bool {
        if (a.isNull(i) or b.isNull(j)) return a.isNull(i) and b.isNull(j);
        switch (a.type) {
            .list, .map => return a.elements(i).eql(b.elements(j)),
            .@"struct" => return for (a.children, b.children) |x, y| {
                if (!x.rowEql(a.offset + i, y, b.offset + j)) break false;
            } else true,
            inline .string, .binary => |_, k| return std.mem.eql(u8, a.value(k, i), b.value(k, j)),
            inline .float32, .float64 => |_, k| {
                const x = a.value(k, i);
                const y = b.value(k, j);
                return std.mem.eql(u8, std.mem.asBytes(&x), std.mem.asBytes(&y));
            },
            inline else => |_, k| return std.meta.eql(a.value(k, i), b.value(k, j)),
        }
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
