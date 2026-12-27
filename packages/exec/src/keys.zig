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
