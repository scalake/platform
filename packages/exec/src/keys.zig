//! Values as bytes, and a table that finds the number of such a key.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const eval = @import("eval.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const DataType = types.DataType;
const Layout = columnar.array.Layout;
const Value = types.Value;

pub const Mode = enum {
    /// Equal values have equal bytes: 0.0 and -0.0, 1 month and 30 days
    equal,
    /// The value can be had back as it was
    exact,
};

/// Appends a null flag and the value.
pub fn encode(gpa: Allocator, out: *std.ArrayList(u8), a: Array, row: usize, comptime mode: Mode) Allocator.Error!void {
    if (a.isNull(row)) return out.append(gpa, 0);
    try out.append(gpa, 1);
    switch (a.type) {
        .boolean => try out.append(gpa, @intFromBool(a.value(.boolean, row))),
        inline .string, .binary => |_, k| {
            const bytes = a.value(k, row);
            try out.appendSlice(gpa, std.mem.asBytes(&@as(u32, @intCast(bytes.len))));
            try out.appendSlice(gpa, bytes);
        },
        .list, .map => {
            const elements = a.elements(row);
            try out.appendSlice(gpa, std.mem.asBytes(&@as(u32, @intCast(elements.length))));
            for (0..elements.length) |i| try encode(gpa, out, elements, i, mode);
        },
        .@"struct" => for (0..a.children.len) |i| try encode(gpa, out, a.field(i), row, mode),
        inline else => |_, k| {
            const v = bitsOf(a.value(k, row), mode);
            try out.appendSlice(gpa, std.mem.asBytes(&v));
        },
    }
}

/// What a value of a fixed type is stored as
fn Bits(comptime T: type, comptime mode: Mode) type {
    return if (T == types.Interval and mode == .equal) i128 else T;
}

inline fn bitsOf(v: anytype, comptime mode: Mode) Bits(@TypeOf(v), mode) {
    if (mode == .exact) return v;
    return switch (@TypeOf(v)) {
        f32, f64 => |T| if (v == 0) 0 else if (v != v) std.math.nan(T) else v,
        types.Interval => eval.normal(v),
        else => v,
    };
}

/// Reads what `encode` wrote and moves `rest` on. Text stays where it is.
/// Intervals must be `exact`.
pub fn decode(arena: Allocator, t: DataType, rest: *[]const u8) Allocator.Error!Value {
    if (take(rest, 1)[0] == 0) return .null;
    switch (t) {
        .boolean => return .{ .boolean = take(rest, 1)[0] != 0 },
        .string, .binary => return .{ .bytes = take(rest, takeCount(rest)) },
        .list => |l| {
            const items = try arena.alloc(Value, takeCount(rest));
            for (items) |*item| item.* = try decode(arena, l.element, rest);
            return .{ .items = items };
        },
        .@"struct" => |fields| {
            const items = try arena.alloc(Value, fields.len);
            for (items, fields) |*item, f| item.* = try decode(arena, f.type, rest);
            return .{ .items = items };
        },
        .map => |m| {
            const entries = try arena.alloc(Value.Entry, takeCount(rest));
            for (entries) |*entry| {
                _ = take(rest, 1); // an entry is a struct and never null
                entry.key = try decode(arena, m.key, rest);
                entry.value = try decode(arena, m.value, rest);
            }
            return .{ .entries = entries };
        },
        inline else => |_, k| {
            const T = columnar.array.Scalar(k);
            const v = std.mem.bytesToValue(T, take(rest, @sizeOf(T))[0..@sizeOf(T)]);
            return switch (T) {
                f32, f64 => .{ .float = v },
                types.Interval => .{ .interval = v },
                else => if (k == .date) .{ .date = v } else if (k == .time or k == .timestamp or k == .timestamp_tz) .{ .micros = v } else .{ .int = v },
            };
        },
    }
}

fn takeCount(rest: *[]const u8) u32 {
    return std.mem.readInt(u32, take(rest, 4)[0..4], .little);
}

fn take(rest: *[]const u8, count: usize) []const u8 {
    defer rest.* = rest.*[count..];
    return rest.*[0..count];
}

/// Whether `equal` loses more of a value than the sign of a zero
pub fn needsOriginal(t: DataType) bool {
    return switch (t) {
        .interval => true,
        .list => |l| needsOriginal(l.element),
        .map => |m| needsOriginal(m.key) or needsOriginal(m.value),
        .@"struct" => |fields| for (fields) |f| {
            if (needsOriginal(f.type)) break true;
        } else false,
        else => false,
    };
}

pub fn fixedSize(t: DataType) ?usize {
    return switch (Layout.of(t)) {
        .bits => 1,
        .fixed => columnar.array.slotSize(t),
        else => null,
    };
}

/// The keys of a chunk, one after the other
pub const Encoded = struct {
    bytes: []const u8,
    /// Size of each if all are the same
    stride: usize,
    /// Else where each ends
    ends: []const usize,

    /// These of the keys, in memory of their own
    pub fn pick(e: Encoded, arena: Allocator, rows: []const u32) Allocator.Error!Encoded {
        if (e.stride > 0) {
            const bytes = try arena.alloc(u8, rows.len * e.stride);
            for (rows, 0..) |row, i| @memcpy(bytes[i * e.stride ..][0..e.stride], e.get(row));
            return .{ .bytes = bytes, .stride = e.stride, .ends = &.{} };
        }
        const ends = try arena.alloc(usize, rows.len);
        var length: usize = 0;
        for (rows, ends) |row, *end| {
            length += e.get(row).len;
            end.* = length;
        }
        const bytes = try arena.alloc(u8, length);
        for (rows, ends) |row, end| {
            const from = e.get(row);
            @memcpy(bytes[end - from.len ..][0..from.len], from);
        }
        return .{ .bytes = bytes, .stride = 0, .ends = ends };
    }

    pub fn get(e: Encoded, i: usize) []const u8 {
        if (e.stride > 0) return e.bytes[i * e.stride ..][0..e.stride];
        return e.bytes[if (i == 0) 0 else e.ends[i - 1]..e.ends[i]];
    }
};

/// `prefix` goes before each key. A column that is null here counts as null.
pub fn encodeAll(arena: Allocator, prefix: ?[]const u32, columns: []const ?Array, column_types: []const DataType, length: usize) Allocator.Error!Encoded {
    var stride: usize = if (prefix != null) 4 else 0;
    for (column_types) |t| stride += 1 + (fixedSize(t) orelse {
        stride = 0;
        break;
    });
    if (stride > 0) {
        const bytes = try arena.alloc(u8, stride * length);
        @memset(bytes, 0);
        var at: usize = 0;
        if (prefix) |values| {
            for (values, 0..) |v, i| std.mem.writeInt(u32, bytes[i * stride ..][0..4], v, .little);
            at = 4;
        }
        for (columns, column_types) |column, t| {
            defer at += 1 + fixedSize(t).?;
            const a = column orelse continue;
            switch (t) {
                .boolean => for (0..length) |i| if (!a.isNull(i)) {
                    bytes[i * stride + at ..][0..2].* = .{ 1, @intFromBool(a.value(.boolean, i)) };
                },
                .string, .binary, .list, .map, .@"struct" => unreachable,
                inline else => |_, k| for (a.values(k), 0..) |v, i| if (!a.isNull(i)) {
                    const slot = bytes[i * stride + at ..];
                    slot[0] = 1;
                    const bits = bitsOf(v, .equal);
                    slot[1..][0..@sizeOf(@TypeOf(bits))].* = std.mem.toBytes(bits);
                },
            }
        }
        return .{ .bytes = bytes, .stride = stride, .ends = &.{} };
    }
    if (for (column_types) |t| {
        if (fixedSize(t) == null and t != .string and t != .binary) break false;
    } else true) return encodeTexts(arena, prefix, columns, column_types, length);
    var out: std.ArrayList(u8) = .empty;
    const ends = try arena.alloc(usize, length);
    for (ends, 0..) |*end, i| {
        if (prefix) |values| try out.appendSlice(arena, std.mem.asBytes(&values[i]));
        for (columns) |column| if (column) |a| try encode(arena, &out, a, i, .equal) else try out.append(arena, 0);
        end.* = out.items.len;
    }
    return .{ .bytes = out.items, .stride = 0, .ends = ends };
}

/// The same bytes as from `encode`, column by column: first how long each key
/// is, and then all that goes into it.
fn encodeTexts(arena: Allocator, prefix: ?[]const u32, columns: []const ?Array, column_types: []const DataType, length: usize) Allocator.Error!Encoded {
    const ends = try columnar.allocUnfilled(arena, usize, null, length);
    @memset(ends, columns.len + @as(usize, if (prefix != null) 4 else 0));
    for (columns, column_types) |column, t| {
        const a = column orelse continue;
        if (fixedSize(t)) |size| {
            for (ends, 0..) |*end, i| end.* += if (a.isNull(i)) 0 else size;
        } else for (ends, a.views(), 0..) |*end, *view, i| end.* += if (a.isNull(i)) 0 else 4 + @as(usize, @intCast(view.len));
    }
    // Where the next piece of each key goes. At last this is where it ends.
    var total: usize = 0;
    for (ends) |*end| {
        const size = end.*;
        end.* = total;
        total += size;
    }
    const bytes = try columnar.allocUnfilled(arena, u8, null, total);
    if (prefix) |values| for (values, ends) |v, *end| {
        bytes[end.*..][0..4].* = std.mem.toBytes(v);
        end.* += 4;
    };
    for (columns, column_types) |column, t| {
        const a = column orelse {
            for (ends) |*end| {
                bytes[end.*] = 0;
                end.* += 1;
            }
            continue;
        };
        switch (t) {
            .list, .map, .@"struct" => unreachable,
            inline else => |_, k| for (ends, 0..) |*end, i| {
                const is_null = a.isNull(i);
                bytes[end.*] = @intFromBool(!is_null);
                end.* += 1;
                if (is_null) continue;
                const to = bytes[end.*..];
                switch (k) {
                    .string, .binary => {
                        const text = a.value(k, i);
                        to[0..4].* = std.mem.toBytes(@as(u32, @intCast(text.len)));
                        // Most are short, and a call for a few bytes takes longer than they do
                        if (text.len < 8) {
                            for (text, to[4..][0..text.len]) |c, *slot| slot.* = c;
                        } else @memcpy(to[4..][0..text.len], text);
                        end.* += 4 + text.len;
                    },
                    .boolean => {
                        to[0] = @intFromBool(a.value(.boolean, i));
                        end.* += 1;
                    },
                    else => {
                        const v = bitsOf(a.value(k, i), .equal);
                        to[0..@sizeOf(@TypeOf(v))].* = std.mem.toBytes(v);
                        end.* += @sizeOf(@TypeOf(v));
                    },
                }
            },
        }
    }
    return .{ .bytes = bytes, .stride = 0, .ends = ends };
}

/// Numbers keys in the order in which they first come. All must have been
/// encoded for the same types.
pub const Table = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    stride: usize = 0,
    ends: std.ArrayList(u64) = .empty,
    count: u32 = 0,
    /// The upper half of the hash, and the number plus one. 0 is free.
    slots: []u64 = &.{},

    pub fn deinit(t: *Table) void {
        t.bytes.deinit(t.gpa);
        t.ends.deinit(t.gpa);
        t.gpa.free(t.slots);
    }

    /// Forgets all keys, not the memory
    pub fn clear(t: *Table) void {
        t.bytes.clearRetainingCapacity();
        t.ends.clearRetainingCapacity();
        t.count = 0;
        @memset(t.slots, 0);
    }

    pub fn key(t: *const Table, number: usize) []const u8 {
        if (t.stride > 0) return t.bytes.items[number * t.stride ..][0..t.stride];
        const start = if (number == 0) 0 else t.ends.items[number - 1];
        return t.bytes.items[@intCast(start)..@intCast(t.ends.items[number])];
    }

    /// The next value of a key, see `decode`
    pub fn read(t: *const Table, arena: Allocator, data_type: DataType, rest: *[]const u8) Allocator.Error!Value {
        const value = try decode(arena, data_type, rest);
        // Where all keys have one size, a null has the size of a value
        if (value == .null and t.stride > 0) _ = take(rest, fixedSize(data_type).?);
        return value;
    }

    /// The numbers of the keys, new ones added
    pub fn findAll(t: *Table, wanted: Encoded, numbers: []u32) (Allocator.Error || error{TooManyGroups})!void {
        t.stride = wanted.stride;
        while ((@as(u64, t.count) + numbers.len) * 4 > t.slots.len * 3) try t.grow();
        // Most of the time goes into waiting for memory, so ask for it early
        const ahead = 64;
        var hashes: [ahead]u64 = undefined;
        var at: usize = 0;
        while (at < numbers.len) {
            const some = numbers[at..][0..@min(ahead, numbers.len - at)];
            for (some, hashes[0..some.len], at..) |_, *h, i| {
                h.* = hash(wanted.get(i));
                @prefetch(&t.slots[@intCast(h.* & (t.slots.len - 1))], .{});
            }
            if (t.stride > 0) for (hashes[0..some.len]) |h| {
                const slot = t.slots[@intCast(h & (t.slots.len - 1))];
                if (slot >> 32 == h >> 32 and slot != 0) @prefetch(t.key(@intCast((slot & 0xffff_ffff) - 1)).ptr, .{});
            };
            for (some, hashes[0..some.len], at..) |*number, h, i| number.* = try t.find(wanted.get(i), h);
            at += some.len;
        }
    }

    pub const missing = std.math.maxInt(u32);

    /// The numbers of the keys, `missing` for those that are not there
    pub fn lookup(t: *const Table, wanted: Encoded, numbers: []u32) void {
        lookupIn(t[0..1], wanted, numbers, null);
    }

    /// There must be a free slot.
    fn find(t: *Table, wanted: []const u8, h: u64) (Allocator.Error || error{TooManyGroups})!u32 {
        const mask = t.slots.len - 1;
        var i: usize = @intCast(h & mask);
        while (t.slots[i] != 0) : (i = (i + 1) & mask) {
            const slot = t.slots[i];
            if (slot >> 32 != h >> 32) continue;
            const number: u32 = @intCast((slot & 0xffff_ffff) - 1);
            if (eql(t.key(number), wanted)) return number;
        }
        if (t.count == std.math.maxInt(u32) - 1) return error.TooManyGroups;
        if (t.stride == 0) try t.ends.ensureUnusedCapacity(t.gpa, 1);
        try t.bytes.appendSlice(t.gpa, wanted);
        if (t.stride == 0) t.ends.appendAssumeCapacity(t.bytes.items.len);
        t.slots[i] = h >> 32 << 32 | (t.count + 1);
        t.count += 1;
        return t.count - 1;
    }

    /// Bytes that `deinit` gives back
    pub fn held(t: *const Table) usize {
        return t.bytes.capacity + t.ends.capacity * 8 + t.slots.len * 8;
    }

    /// Once nothing is looked up any more
    pub fn forgetSlots(t: *Table) void {
        t.gpa.free(t.slots);
        t.slots = &.{};
    }

    fn grow(t: *Table) Allocator.Error!void {
        // Nothing of the old slots is needed, so they go first
        const size = @max(1024, t.slots.len * 2);
        t.gpa.free(t.slots);
        t.slots = &.{};
        t.slots = try t.gpa.alloc(u64, size);
        @memset(t.slots, 0);
        for (0..t.count) |number| {
            const h = hash(t.key(number));
            var i: usize = @intCast(h & (size - 1));
            while (t.slots[i] != 0) i = (i + 1) & (size - 1);
            t.slots[i] = h >> 32 << 32 | (number + 1);
        }
    }
};

/// Which of so many tables has the key. `count` is a power of two.
pub fn tableOf(h: u64, count: usize) usize {
    return if (count == 1) 0 else @intCast(h >> @intCast(64 - @as(u7, std.math.log2_int(usize, count))));
}

/// Looks up keys that are spread over tables by `tableOf`. `found_in` gets the
/// table of each. May be null for a single one.
pub fn lookupIn(tables: []const Table, wanted: Encoded, numbers: []u32, found_in: ?[]u8) void {
    const ahead = 64;
    var hashes: [ahead]u64 = undefined;
    var at: usize = 0;
    while (at < numbers.len) {
        const some = numbers[at..][0..@min(ahead, numbers.len - at)];
        for (hashes[0..some.len], at..) |*h, i| {
            h.* = hash(wanted.get(i));
            const t = &tables[tableOf(h.*, tables.len)];
            if (t.count > 0) @prefetch(&t.slots[@intCast(h.* & (t.slots.len - 1))], .{});
        }
        for (some, hashes[0..some.len], at..) |*number, h, k| {
            const which = tableOf(h, tables.len);
            if (found_in) |f| f[k] = @intCast(which);
            const t = &tables[which];
            number.* = Table.missing;
            if (t.count == 0) continue;
            std.debug.assert(t.stride == wanted.stride);
            const mask = t.slots.len - 1;
            var i: usize = @intCast(h & mask);
            while (t.slots[i] != 0) : (i = (i + 1) & mask) {
                if (t.slots[i] >> 32 != h >> 32) continue;
                const found: u32 = @intCast((t.slots[i] & 0xffff_ffff) - 1);
                if (eql(t.key(found), wanted.get(k))) {
                    number.* = found;
                    break;
                }
            }
        }
        at += some.len;
    }
}

/// Another one of `count` parts at each depth, whatever parts it was in before
pub fn partOf(key: []const u8, depth: u32, count: usize) u8 {
    return @intCast(std.hash.Wyhash.hash(depth + 1, key) & (count - 1));
}

/// Most keys are one or two numbers, for which this is wyhash without its loops
pub fn hash(bytes: []const u8) u64 {
    const n = bytes.len;
    if (n > 16) return std.hash.Wyhash.hash(0, bytes);
    var a: u64 = 0;
    var b: u64 = 0;
    if (n >= 8) {
        a = std.mem.readInt(u64, bytes[0..8], .little);
        b = std.mem.readInt(u64, bytes[n - 8 ..][0..8], .little);
    } else if (n >= 4) {
        a = std.mem.readInt(u32, bytes[0..4], .little);
        b = std.mem.readInt(u32, bytes[n - 4 ..][0..4], .little);
    } else if (n > 0) {
        a = @as(u64, bytes[0]) << 16 | @as(u64, bytes[n / 2]) << 8 | bytes[n - 1];
    }
    const first = mixed(a ^ 0xa0761d6478bd642f, b ^ 0xe7037ed1a0b428db);
    return mixed(first ^ n, 0x8ebc6af09c88c6e3);
}

inline fn mixed(a: u64, b: u64) u64 {
    const both = @as(u128, a) * b;
    return @as(u64, @truncate(both)) ^ @as(u64, @intCast(both >> 64));
}

/// `std.mem.eql` for keys, most of which are short
inline fn eql(a: []const u8, b: []const u8) bool {
    const n = a.len;
    if (n != b.len) return false;
    if (n > 16) return std.mem.eql(u8, a, b);
    if (n >= 8) return (std.mem.readInt(u64, a[0..8], .little) ^ std.mem.readInt(u64, b[0..8], .little)) |
        (std.mem.readInt(u64, a[n - 8 ..][0..8], .little) ^ std.mem.readInt(u64, b[n - 8 ..][0..8], .little)) == 0;
    if (n >= 4) return (std.mem.readInt(u32, a[0..4], .little) ^ std.mem.readInt(u32, b[0..4], .little)) |
        (std.mem.readInt(u32, a[n - 4 ..][0..4], .little) ^ std.mem.readInt(u32, b[n - 4 ..][0..4], .little)) == 0;
    for (a, b) |x, y| if (x != y) return false;
    return true;
}

test "keys of every length" {
    var a: [40]u8 = undefined;
    for (&a, 0..) |*c, i| c.* = @truncate(i * 7);
    for (0..a.len) |n| {
        var b = a;
        try std.testing.expect(eql(a[0..n], b[0..n]));
        try std.testing.expect(!eql(a[0..n], b[0 .. n + 1]));
        for (0..n) |i| {
            b[i] ^= 0x10;
            try std.testing.expect(!eql(a[0..n], b[0..n]));
            try std.testing.expect(hash(a[0..n]) != hash(b[0..n]));
            b[i] ^= 0x10;
        }
        try std.testing.expectEqual(hash(a[0..n]), hash(b[0..n]));
    }
}

/// Remembers the numbers of keys that came lately. For few groups that is all of
/// them, so most rows need no table. Only for keys that fit into 16 bytes, where
/// equal keys have equal bytes.
pub const Recent = struct {
    keys: [size]u128 = undefined,
    numbers: [size]u32 = @splat(Table.missing),
    count: usize = 0,
    /// Bytes that each text can use, with one for its length
    room: usize,
    is_on: bool = true,
    /// Of the chunks so far: more that needed the table than not?
    score: i32 = 0,

    const size = 512;
    /// Rows at a time, as their keys lie on the stack
    const block = 512;
    /// Half of the slots stay free, so that a search is short
    const most_keys = size / 2;

    /// Null if such keys do not fit
    pub fn of(column_types: []const DataType) ?Recent {
        var fixed: usize = 0;
        var texts: usize = 0;
        for (column_types) |t| switch (t) {
            // Different bytes can be equal
            .float32, .float64, .interval, .list, .@"struct", .map => return null,
            .string, .binary => texts += 1,
            else => fixed += 1 + fixedSize(t).?,
        };
        if (fixed + 2 * texts > 16 or column_types.len == 0) return null;
        return .{ .room = if (texts == 0) 0 else @min((16 - fixed) / texts, 1 + columnar.View.inline_max) };
    }

    /// Once the numbers mean other groups
    pub fn forget(r: *Recent) void {
        r.numbers = @splat(Table.missing);
        r.count = 0;
    }

    /// Each key in 16 bytes. False if a text is too long.
    fn pack(r: *const Recent, columns: []const ?Array, column_types: []const DataType, from: usize, out: []u128) bool {
        @memset(out, 0);
        var at: usize = 0;
        for (columns, column_types) |column, t| {
            const shift: u7 = @intCast(at * 8);
            const a = column.?.slice(from, out.len);
            switch (t) {
                .float32, .float64, .interval, .list, .@"struct", .map => unreachable,
                .string, .binary => {
                    at += r.room;
                    const most = r.room - 1;
                    var is_long = false;
                    // The length comes after the text, 255 for null
                    const after: u7 = @intCast(most * 8);
                    for (out, a.views(), 0..) |*o, *view, i| {
                        if (a.null_count > 0 and a.isNull(i)) {
                            o.* |= @as(u128, 255) << after << shift;
                            continue;
                        }
                        const n: u32 = @bitCast(view.len);
                        if (n > most) {
                            is_long = true;
                            continue;
                        }
                        const bits = @as(u128, @bitCast(view.*)) >> 32 & masks[n];
                        o.* |= (bits | @as(u128, n) << after) << shift;
                    }
                    if (is_long) return false;
                },
                .boolean => {
                    at += 2;
                    for (out, 0..) |*o, i| if (!a.isNull(i)) {
                        o.* |= @as(u128, 1 | @as(u16, @intFromBool(a.value(.boolean, i))) << 8) << shift;
                    };
                },
                inline else => |_, k| {
                    const values = a.values(k);
                    const T = std.meta.Int(.unsigned, @bitSizeOf(@TypeOf(values[0])));
                    at += 1 + @sizeOf(T);
                    // No number of 16 bytes fits next to its mark
                    if (@sizeOf(T) == 16) unreachable else for (out, values, 0..) |*o, v, i| {
                        if (a.null_count == 0 or !a.isNull(i)) o.* |= (1 | @as(u128, @as(T, @bitCast(v))) << 8) << shift;
                    }
                },
            }
        }
        return true;
    }

    const masks: [columnar.View.inline_max + 1]u128 = blk: {
        var all: [columnar.View.inline_max + 1]u128 = undefined;
        for (&all, 0..) |*m, n| m.* = (1 << (8 * n)) - 1;
        break :blk all;
    };

    /// Where it is, or could go
    fn slotOf(r: *const Recent, key: u128) usize {
        var slot = firstSlot(key);
        while (r.numbers[slot] != Table.missing and r.keys[slot] != key) slot = (slot + 1) % size;
        return slot;
    }

    fn firstSlot(key: u128) usize {
        const low: u64 = @truncate(key);
        const high: u64 = @truncate(key >> 64);
        return @intCast(((low ^ high *% 0x9e37_79b9_7f4a_7c15) *% 0xd6e8_feb8_6659_fd93) >> 55);
    }

    /// The numbers of the rows. False if one is not known, and then none counts.
    pub fn lookup(r: *Recent, columns: []const ?Array, column_types: []const DataType, numbers: []u32) bool {
        const found = r.lookupAll(columns, column_types, numbers);
        r.judge(found);
        return found;
    }

    fn lookupAll(r: *const Recent, columns: []const ?Array, column_types: []const DataType, numbers: []u32) bool {
        var some: [block]u128 = undefined;
        var at: usize = 0;
        while (at < numbers.len) : (at += block) {
            const part = numbers[at..@min(at + block, numbers.len)];
            if (!r.pack(columns, column_types, at, some[0..part.len])) return false;
            var worst: u32 = 0;
            for (some[0..part.len], part) |key, *number| {
                number.* = r.numbers[r.slotOf(key)];
                worst = @max(worst, number.*);
            }
            if (worst == Table.missing) return false;
        }
        return true;
    }

    /// What the table found
    pub fn learn(r: *Recent, columns: []const ?Array, column_types: []const DataType, numbers: []const u32) void {
        var some: [block]u128 = undefined;
        var at: usize = 0;
        while (at < numbers.len) : (at += block) {
            const part = numbers[at..@min(at + block, numbers.len)];
            if (!r.pack(columns, column_types, at, some[0..part.len])) return;
            for (some[0..part.len], part) |key, number| {
                const slot = r.slotOf(key);
                if (r.numbers[slot] != Table.missing) continue;
                if (r.count == most_keys) return;
                r.keys[slot] = key;
                r.numbers[slot] = number;
                r.count += 1;
            }
        }
    }

    /// Keeps count, and gives up where most chunks need the table
    fn judge(r: *Recent, found: bool) void {
        r.score = std.math.clamp(r.score + @as(i32, if (found) -1 else 1), -16, 16);
        if (r.score >= 16) r.is_on = false;
    }
};

test "recent keys have the numbers of the table" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    try std.testing.expect(Recent.of(&.{ .int64, .int64 }) == null);
    try std.testing.expect(Recent.of(&.{.float64}) == null);
    try std.testing.expect(Recent.of(&.{.{ .decimal = .{ .precision = 38, .scale = 0 } }}) == null);
    for ([_][]const DataType{ &.{ .string, .string }, &.{.string}, &.{ .int32, .boolean, .date }, &.{ .int8, .string, .uint16 }, &.{ .binary, .int64 } }) |column_types| {
        for ([_]usize{ 2, 40, 3000 }) |different| {
            var t: Table = .{ .gpa = gpa };
            defer t.deinit();
            var r = Recent.of(column_types).?;
            var found_all: usize = 0;
            for (0..40) |_| {
                const columns = try arena.alloc(?Array, column_types.len);
                for (columns, column_types) |*c, column_type| {
                    var b: columnar.ValueBuilder = try .init(arena, column_type);
                    for (0..200) |_| {
                        const n = random.uintLessThan(usize, different);
                        try b.append(if (n == 1) .null else switch (column_type) {
                            .boolean => .{ .boolean = n % 2 == 0 },
                            // Also "", and texts that differ only by a zero at the end
                            .string, .binary => .{ .bytes = switch (n) {
                                0 => "",
                                2 => "\x00",
                                3 => "\x00\x00",
                                else => try std.fmt.allocPrint(arena, "{d}", .{n}),
                            } },
                            .date => .{ .date = @intCast(n) },
                            .int8 => .{ .int = @as(i8, @truncate(@as(i64, @intCast(n)))) },
                            else => .{ .int = n },
                        });
                    }
                    c.* = try b.finish();
                }
                var expected: [200]u32 = undefined;
                try t.findAll(try encodeAll(arena, null, columns, column_types, 200), &expected);
                var numbers: [200]u32 = undefined;
                if (r.lookup(columns, column_types, &numbers)) {
                    found_all += 1;
                    try std.testing.expectEqualSlices(u32, &expected, &numbers);
                } else r.learn(columns, column_types, &expected);
            }
            if (different == 2) try std.testing.expect(found_all == 39);
        }
    }
    // One too long for its place
    var b: columnar.ValueBuilder = try .init(arena, .string);
    try b.append(.{ .bytes = "12345678" });
    const long = try b.finish();
    var one: [1]u128 = undefined;
    try std.testing.expect(!Recent.of(&.{ .string, .string }).?.pack(&.{ long, long }, &.{ .string, .string }, 0, &one));
}

test "the table numbers keys as a map does" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    for ([_][]const DataType{ &.{.int32}, &.{ .int64, .float64, .boolean }, &.{ .string, .int8 }, &.{.{ .list = &.{ .element = .string } }} }) |column_types| {
        var t: Table = .{ .gpa = gpa };
        defer t.deinit();
        var known: std.StringHashMapUnmanaged(u32) = .empty;
        for (0..20) |_| {
            const columns = try arena.alloc(?Array, column_types.len);
            for (columns, column_types) |*c, column_type| {
                var b: columnar.ValueBuilder = try .init(arena, column_type);
                for (0..300) |_| {
                    const n = random.uintLessThan(u8, 90);
                    const text = try std.fmt.allocPrint(arena, "{d}", .{n});
                    try b.append(if (n < 5) .null else switch (column_type) {
                        .float64 => .{ .float = if (n < 40) -0.0 else 0.0 },
                        .boolean => .{ .boolean = n > 40 },
                        .string => .{ .bytes = text },
                        .list => .{ .items = &.{ .{ .bytes = text }, .null } },
                        else => .{ .int = n },
                    });
                }
                c.* = try b.finish();
            }
            const encoded = try encodeAll(arena, null, columns, column_types, 300);
            var numbers: [300]u32 = undefined;
            try t.findAll(encoded, &numbers);
            for (numbers, 0..) |number, i| {
                const found = try known.getOrPut(arena, encoded.get(i));
                if (!found.found_existing) found.value_ptr.* = known.count() - 1;
                try std.testing.expectEqual(found.value_ptr.*, number);
                var rest = t.key(number);
                for (columns, column_types) |c, column_type| {
                    const v = try t.read(arena, column_type, &rest);
                    if (column_type != .float64) try std.testing.expect(v.eql(try c.?.get(arena, i)));
                }
                try std.testing.expectEqual(0, rest.len);
            }
        }
        try std.testing.expectEqual(known.count(), t.count);
    }
}
