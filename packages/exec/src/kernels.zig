//! Loops over whole columns of numbers. Each has a SIMD and a scalar path that
//! give the same bits.

const std = @import("std");
const builtin = @import("builtin");

pub const Arithmetic = enum { add, sub, mul, div };
pub const Comparison = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,

    pub fn holds(c: Comparison, o: std.math.Order) bool {
        return switch (c) {
            .eq => o == .eq,
            .ne => o != .eq,
            .lt => o == .lt,
            .le => o != .gt,
            .gt => o == .gt,
            .ge => o != .lt,
        };
    }
};

/// Values, or one that stands for all rows
pub fn Side(comptime T: type) type {
    return union(enum) {
        many: []const T,
        one: T,

        inline fn at(s: @This(), i: usize) T {
            return switch (s) {
                .many => |v| v[i],
                .one => |v| v,
            };
        }
        inline fn vector(s: @This(), comptime n: usize, i: usize) @Vector(n, T) {
            return switch (s) {
                .many => |v| v[i..][0..n].*,
                .one => |v| @splat(v),
            };
        }
    };
}

fn isFloat(comptime T: type) bool {
    return @typeInfo(T) == .float;
}

/// Null if the result does not fit. Floats never fail.
pub fn calculateOne(comptime op: Arithmetic, comptime T: type, a: T, b: T) ?T {
    if (comptime isFloat(T)) return switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
    };
    const result = switch (op) {
        .add => @addWithOverflow(a, b),
        .sub => @subWithOverflow(a, b),
        .mul => @mulWithOverflow(a, b),
        .div => comptime unreachable,
    };
    return if (result[1] == 0) result[0] else null;
}

/// Fills `out`. Returns whether some result did not fit: such rows hold
/// nothing of use, and may be null anyway.
pub fn calculate(comptime op: Arithmetic, comptime T: type, comptime simd: bool, a: Side(T), b: Side(T), out: []T) bool {
    // One loop for each shape, so that nothing is decided within
    return switch (a) {
        .many => |x| switch (b) {
            .many => |y| calculateLoop(op, T, simd, .{ .many = x }, .{ .many = y }, out),
            .one => |y| calculateLoop(op, T, simd, .{ .many = x }, .{ .one = y }, out),
        },
        .one => |x| calculateLoop(op, T, simd, .{ .one = x }, b, out),
    };
}

inline fn calculateLoop(comptime op: Arithmetic, comptime T: type, comptime simd: bool, a: Side(T), b: Side(T), out: []T) bool {
    var failed = false;
    var i: usize = 0;
    // No machine has lanes of 128 bits to calculate with
    if (simd and T != i128) {
        const n = 64 / @sizeOf(T);
        var bad: @Vector(n, u1) = @splat(0);
        while (i + n <= out.len) : (i += n) {
            const x = a.vector(n, i);
            const y = b.vector(n, i);
            if (comptime isFloat(T)) {
                out[i..][0..n].* = switch (op) {
                    .add => x + y,
                    .sub => x - y,
                    .mul => x * y,
                    .div => x / y,
                };
            } else {
                const result = switch (op) {
                    .add => @addWithOverflow(x, y),
                    .sub => @subWithOverflow(x, y),
                    .mul => @mulWithOverflow(x, y),
                    .div => comptime unreachable,
                };
                out[i..][0..n].* = result[0];
                bad |= result[1];
            }
        }
        failed = @reduce(.Or, bad) != 0;
    }
    if (simd and T == i128 and op != .div) {
        var bad: u1 = 0;
        while (i < out.len) : (i += 1) {
            const x = a.at(i);
            const y = b.at(i);
            if (op == .mul) {
                // Nearly all decimals are short, and then their product always fits
                const short_x: i64 = @truncate(x);
                const short_y: i64 = @truncate(y);
                if (short_x == x and short_y == y) {
                    out[i] = std.math.mulWide(i64, short_x, short_y);
                    continue;
                }
            }
            const result = switch (op) {
                .add => @addWithOverflow(x, y),
                .sub => @subWithOverflow(x, y),
                .mul => @mulWithOverflow(x, y),
                .div => comptime unreachable,
            };
            out[i] = result[0];
            bad |= result[1];
        }
        return bad != 0;
    }
    while (i < out.len) : (i += 1) {
        out[i] = calculateOne(op, T, a.at(i), b.at(i)) orelse blk: {
            failed = true;
            break :blk 0;
        };
    }
    return failed;
}

/// NaN is the largest number and equal to itself.
pub fn order(comptime T: type, a: T, b: T) std.math.Order {
    if (comptime isFloat(T)) {
        if (a != a) return if (b != b) .eq else .gt;
        if (b != b) return .lt;
    }
    return std.math.order(a, b);
}

/// Writes one bit for each row.
pub fn compare(comptime op: Comparison, comptime T: type, comptime simd: bool, a: Side(T), b: Side(T), out: [*]u8, length: usize) void {
    var i: usize = 0;
    if (simd and T != i128) {
        const n = 64;
        while (i + n <= length) : (i += n) {
            const bits: u64 = @bitCast(compareVectors(op, T, n, a.vector(n, i), b.vector(n, i)));
            std.mem.writeInt(u64, out[i / 8 ..][0..8], bits, .little);
        }
    }
    while (i < length) : (i += 1) {
        const mask = @as(u8, 1) << @intCast(i % 8);
        if (op.holds(order(T, a.at(i), b.at(i)))) out[i / 8] |= mask else out[i / 8] &= ~mask;
    }
}

inline fn compareVectors(comptime op: Comparison, comptime T: type, comptime n: usize, x: @Vector(n, T), y: @Vector(n, T)) @Vector(n, bool) {
    if (comptime !isFloat(T)) return switch (op) {
        .eq => x == y,
        .ne => x != y,
        .lt => x < y,
        .le => x <= y,
        .gt => x > y,
        .ge => x >= y,
    };
    const x_nan = x != x;
    const y_nan = y != y;
    return switch (op) {
        .eq => (x == y) | (x_nan & y_nan),
        .ne => ~compareVectors(.eq, T, n, x, y),
        .lt => (x < y) | (~x_nan & y_nan),
        .le => (x <= y) | y_nan,
        .gt => compareVectors(.lt, T, n, y, x),
        .ge => compareVectors(.le, T, n, y, x),
    };
}

test "SIMD and scalar paths agree" {
    const gpa = std.testing.allocator;
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    inline for (.{ i8, i16, i32, i64, u8, u16, u32, u64, i128, f32, f64 }) |T| {
        const largest = 200;
        const x = try gpa.alloc(T, largest);
        defer gpa.free(x);
        const y = try gpa.alloc(T, largest);
        defer gpa.free(y);
        var out: [2][largest]T = undefined;
        var bits: [2][largest / 8]u8 = undefined;
        for (0..60) |round| {
            for ([_][]T{ x, y }) |side| for (side) |*v| {
                // Both the edges and numbers close to each other
                v.* = if (comptime isFloat(T)) switch (r.uintLessThan(u8, 8)) {
                    0 => std.math.nan(T),
                    1 => -std.math.nan(T),
                    2 => std.math.inf(T),
                    3 => -0.0,
                    4 => 0,
                    else => @floatFromInt(r.intRangeAtMost(i8, -3, 3)),
                } else switch (r.uintLessThan(u8, 40 + 1)) {
                    0 => std.math.maxInt(T),
                    1 => std.math.minInt(T),
                    2 => r.int(T),
                    3, 4 => std.math.cast(T, r.int(i64)) orelse 1,
                    else => r.uintLessThan(u7, 5),
                };
            };
            const n = r.uintAtMost(usize, largest);
            const a: Side(T) = if (round % 3 == 0) .{ .one = x[0] } else .{ .many = x[0..n] };
            const b: Side(T) = if (round % 3 == 1) .{ .one = y[0] } else .{ .many = y[0..n] };
            inline for (comptime std.enums.values(Arithmetic)[0..if (isFloat(T)) 4 else 3]) |op| {
                const failed = calculate(op, T, true, a, b, out[0][0..n]);
                try std.testing.expectEqual(calculate(op, T, false, a, b, out[1][0..n]), failed);
                // Which NaN it is differs between machines and means nothing
                for (0..n) |i| {
                    if (calculateOne(op, T, a.at(i), b.at(i)) == null) continue;
                    try std.testing.expectEqual(.eq, order(T, out[0][i], out[1][i]));
                }
            }
            inline for (comptime std.enums.values(Comparison)) |op| {
                bits = @splat(@splat(0));
                compare(op, T, true, a, b, &bits[0], n);
                compare(op, T, false, a, b, &bits[1], n);
                try std.testing.expectEqualSlices(u8, &bits[0], &bits[1]);
            }
        }
    }
}
