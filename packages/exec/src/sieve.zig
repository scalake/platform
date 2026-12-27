//! The keys that the right side of a join has, asked where the left side is read.
//! Rows that can find no partner go no further than that.
//!
//! It only ever saves work: until the keys are there, or if the join went to disk,
//! all rows pass, and the join looks up those that did.

const std = @import("std");
const columnar = @import("columnar");
const types = @import("types");
const keys = @import("keys.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const DataType = types.DataType;

pub const Sieve = struct {
    state: std.atomic.Value(State) = .init(.empty),
    /// Of the smallest key, and how far the largest is from it
    low: u64 = 0,
    span: u64 = 0,
    bits: []u64 = &.{},
    /// A bit for each value from `low` on. Else a bloom filter.
    is_exact: bool = true,
    /// Whether a scan asks it. Known once the plan is made.
    is_asked: bool = false,

    const State = enum(u8) { empty, busy, ready };

    /// Whether the values of a type can be asked for
    pub fn takes(t: DataType) bool {
        return switch (t) {
            .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .date, .timestamp => true,
            else => false,
        };
    }

    /// Takes the keys of the tables. The value is at `at` in each, after a byte that
    /// says whether it is null. False if somebody else has filled it.
    pub fn fill(s: *Sieve, gpa: Allocator, tables: []const keys.Table, t: DataType, at: usize) Allocator.Error!bool {
        if (s.state.cmpxchgStrong(.empty, .busy, .acquire, .monotonic) != null) return false;
        errdefer s.state.store(.empty, .release);
        switch (t) {
            inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .date, .timestamp => |_, k| try s.fillAs(columnar.array.Scalar(k), gpa, tables, at),
            else => unreachable,
        }
        s.state.store(.ready, .release);
        return true;
    }

    fn fillAs(s: *Sieve, comptime T: type, gpa: Allocator, tables: []const keys.Table, at: usize) Allocator.Error!void {
        var low: i64 = std.math.maxInt(i64);
        var high: i64 = std.math.minInt(i64);
        var count: u64 = 0;
        for (tables) |*table| for (0..table.count) |n| {
            const v = valueOf(T, table.key(n), at) orelse continue;
            low = @min(low, v);
            high = @max(high, v);
            count += 1;
        };
        // Nothing passes, but a null perhaps
        if (count == 0) {
            low = 0;
            high = 0;
        }
        s.low = @bitCast(low);
        s.span = @as(u64, @bitCast(high)) -% s.low;
        s.is_exact = s.span < @max(1 << 16, count *| 64) and s.span < 1 << 28;
        const words = if (s.is_exact) s.span / 64 + 1 else std.math.ceilPowerOfTwoAssert(u64, std.math.clamp(count / 4, 1, 1 << 22));
        s.bits = try gpa.alloc(u64, @intCast(words));
        @memset(s.bits, 0);
        for (tables) |*table| for (0..table.count) |n| {
            const v = valueOf(T, table.key(n), at) orelse continue;
            const x = @as(u64, @bitCast(v)) -% s.low;
            if (s.is_exact) {
                s.bits[@intCast(x / 64)] |= @as(u64, 1) << @intCast(x % 64);
            } else {
                const place = s.placeOf(x);
                s.bits[place.word] |= place.mask;
            }
        };
    }

    pub fn empty(s: *Sieve, gpa: Allocator) void {
        s.state.store(.busy, .release);
        gpa.free(s.bits);
        s.bits = &.{};
        s.state.store(.empty, .release);
    }

    pub fn isReady(s: *const Sieve) bool {
        return s.state.load(.acquire) == .ready;
    }

    /// Those of the rows that may find a partner. `out` has room for all, and may be
    /// `rows` itself. Without `rows` it is about the first `out.len`.
    pub fn choose(s: *const Sieve, a: Array, rows: ?[]const u32, passes_null: bool, out: []u32) usize {
        switch (a.type) {
            inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .date, .timestamp => |_, k| {
                const values = a.values(k);
                return if (s.is_exact) s.chooseAs(true, values, a, rows, passes_null, out) else s.chooseAs(false, values, a, rows, passes_null, out);
            },
            else => unreachable,
        }
    }

    fn chooseAs(s: *const Sieve, comptime is_exact: bool, values: anytype, a: Array, rows: ?[]const u32, passes_null: bool, out: []u32) usize {
        var n: usize = 0;
        for (0..out.len) |i| {
            const row: u32 = if (rows) |r| r[i] else @intCast(i);
            const x = @as(u64, @bitCast(@as(i64, values[row]))) -% s.low;
            var has = false;
            if (x <= s.span) {
                if (is_exact) {
                    has = s.bits[@intCast(x / 64)] >> @intCast(x % 64) & 1 != 0;
                } else {
                    const place = s.placeOf(x);
                    has = s.bits[place.word] & place.mask == place.mask;
                }
            }
            if (a.null_count > 0 and a.isNull(row)) has = passes_null;
            out[n] = row;
            n += @intFromBool(has);
        }
        return n;
    }

    /// Two bits of one word
    fn placeOf(s: *const Sieve, x: u64) struct { word: usize, mask: u64 } {
        const h = (x ^ x >> 32) *% 0x9e3779b97f4a7c15;
        const mask = @as(u64, 1) << @intCast(h >> 58) | @as(u64, 1) << @intCast(h >> 52 & 63);
        return .{ .word = @intCast((h >> 20) & (s.bits.len - 1)), .mask = mask };
    }

    fn valueOf(comptime T: type, key: []const u8, at: usize) ?i64 {
        if (key[at] == 0) return null;
        return std.mem.bytesToValue(T, key[at + 1 ..][0..@sizeOf(T)]);
    }
};

/// Asks a sieve for as long as that pays.
pub const Asker = struct {
    sieve: *const Sieve,
    /// Where its column is in a chunk
    at: usize,
    passes_null: bool,
    asked: u64 = 0,
    passed: u64 = 0,

    /// Null if all rows pass
    pub fn choose(a: *Asker, arena: Allocator, columns: []const Array, rows: ?[]const u32, length: usize) Allocator.Error!?[]const u32 {
        if (length == 0 or !a.sieve.isReady()) return null;
        if (a.asked > 1 << 15 and a.passed > a.asked / 4 * 3) return null;
        const out = try arena.alloc(u32, length);
        const n = a.sieve.choose(columns[a.at], rows, a.passes_null, out);
        a.asked += length;
        a.passed += n;
        return if (n == length) null else out[0..n];
    }
};

test "a sieve keeps every key" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    // Close together, far apart, and at both ends
    for ([_][2]i64{ .{ 0, 1000 }, .{ -500, 500 }, .{ -1 << 50, 1 << 50 }, .{ std.math.minInt(i64), std.math.maxInt(i64) } }) |range| {
        const column_types: []const DataType = &.{ .int8, .int64 };
        var known: std.AutoHashMapUnmanaged(i64, void) = .empty;
        var first: columnar.ValueBuilder = try .init(arena, .int8);
        var second: columnar.ValueBuilder = try .init(arena, .int64);
        try second.append(.{ .int = range[0] });
        try second.append(.{ .int = range[1] });
        try known.put(arena, range[0], {});
        try known.put(arena, range[1], {});
        for (0..300) |i| {
            const v = random.intRangeAtMost(i64, range[0], range[1]);
            if (i % 50 == 0) try second.append(.null) else {
                try second.append(.{ .int = v });
                try known.put(arena, v, {});
            }
        }
        for (0..302) |_| try first.append(.{ .int = random.int(i8) });
        var table: keys.Table = .{ .gpa = gpa };
        defer table.deinit();
        const numbers = try arena.alloc(u32, 302);
        try table.findAll(try keys.encodeAll(arena, null, &.{ try first.finish(), try second.finish() }, column_types, 302), numbers);
        var sieve: Sieve = .{};
        try std.testing.expect(!sieve.isReady());
        try std.testing.expect(try sieve.fill(gpa, (&table)[0..1], .int64, 2));
        defer sieve.empty(gpa);
        try std.testing.expect(!try sieve.fill(gpa, (&table)[0..1], .int64, 2));
        try std.testing.expectEqual(range[1] - 1000 <= range[0], sieve.is_exact);

        var asked: columnar.ValueBuilder = try .init(arena, .int64);
        var wanted: std.ArrayList(?i64) = .empty;
        var them = known.keyIterator();
        while (them.next()) |k| try wanted.append(arena, k.*);
        for (0..2000) |_| try wanted.append(arena, if (random.uintLessThan(u8, 20) == 0) null else random.int(i64) >> random.int(u6));
        for (wanted.items) |w| try asked.append(if (w) |v| .{ .int = v } else .null);
        const a = try asked.finish();
        const out = try arena.alloc(u32, wanted.items.len);
        for ([_]bool{ true, false }) |passes_null| {
            const chosen = out[0..sieve.choose(a, null, passes_null, out)];
            var at: usize = 0;
            for (wanted.items, 0..) |w, row| {
                const passes = at < chosen.len and chosen[at] == row;
                at += @intFromBool(passes);
                if (w) |v| {
                    if (known.contains(v)) try std.testing.expect(passes);
                    if (sieve.is_exact) try std.testing.expectEqual(known.contains(v), passes);
                } else try std.testing.expectEqual(passes_null, passes);
            }
            try std.testing.expectEqual(chosen.len, at);
        }
    }
}
