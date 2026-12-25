//! Decimals: an i128 of unscaled digits, at most 38 of them.
//! Everything rounds half away from zero.

const std = @import("std");
const Decimal = @import("value.zig").DataType.Decimal;

pub const max_precision = 38;

pub fn pow10(exponent: usize) i128 {
    const table = comptime blk: {
        var t: [max_precision + 1]i128 = undefined;
        t[0] = 1;
        for (1..t.len) |i| t[i] = t[i - 1] * 10;
        break :blk t;
    };
    return table[exponent];
}

/// The value if it has at most `precision` digits.
pub fn fit(unscaled: i128, precision: u8) ?i128 {
    return if (@abs(unscaled) < @abs(pow10(precision))) unscaled else null;
}

fn divideRounded(n: i128, divisor: i128) i128 {
    const quotient = @divTrunc(n, divisor);
    const rest = @abs(@rem(n, divisor));
    // `rest` can be close to 10^38, so doubling it needs the unsigned range
    if (rest * 2 < @abs(divisor)) return quotient;
    return if (n < 0) quotient - 1 else quotient + 1;
}

pub fn rescale(unscaled: i128, from_scale: u8, to: Decimal) ?i128 {
    if (to.scale >= from_scale) {
        const product = std.math.mul(i128, unscaled, pow10(to.scale - from_scale)) catch return null;
        return fit(product, to.precision);
    }
    return fit(divideRounded(unscaled, pow10(from_scale - to.scale)), to.precision);
}

pub fn toInteger(unscaled: i128, scale: u8) i128 {
    return divideRounded(unscaled, pow10(scale));
}

/// Rounds the exact binary value, so 1.005 (stored as 1.00499…) gives 1.00.
pub fn fromFloat(number: f64, to: Decimal) ?i128 {
    if (!std.math.isFinite(number)) return null;
    if (@abs(number) >= 1e38) return null;
    if (number == 0) return 0;
    const parts = std.math.frexp(number);
    // number == mantissa * 2^exponent, exactly
    const mantissa: i64 = @intFromFloat(parts.significand * (1 << 53));
    const exponent = parts.exponent - 53;
    const scaled: u512 = @as(u512, @abs(mantissa)) * @as(u512, @intCast(pow10(to.scale)));
    const magnitude: u512 = if (exponent >= 0)
        scaled << @intCast(exponent)
    else if (exponent < -256)
        0 // scaled < 2^180, so this is far below one half
    else blk: {
        const shift: u9 = @intCast(-exponent);
        break :blk (scaled + (@as(u512, 1) << (shift - 1))) >> shift;
    };
    const unsigned = std.math.cast(i128, magnitude) orelse return null;
    return fit(if (number < 0) -unsigned else unsigned, to.precision);
}

pub const ParseError = error{ InvalidText, OutOfRange };

/// Reads `[+-]digits[.digits][e[+-]digits]`.
pub fn parse(text: []const u8, to: Decimal) ParseError!i128 {
    var rest = text;
    const negative = rest.len > 0 and rest[0] == '-';
    if (rest.len > 0 and (rest[0] == '-' or rest[0] == '+')) rest = rest[1..];

    const mantissa_end = std.mem.indexOfAny(u8, rest, "eE") orelse rest.len;
    const mantissa = rest[0..mantissa_end];
    const point = std.mem.indexOfScalar(u8, mantissa, '.') orelse mantissa.len;
    const whole = mantissa[0..point];
    const fraction = if (point < mantissa.len) mantissa[point + 1 ..] else "";
    if (whole.len + fraction.len == 0) return error.InvalidText;
    for (whole) |c| if (!std.ascii.isDigit(c)) return error.InvalidText;
    for (fraction) |c| if (!std.ascii.isDigit(c)) return error.InvalidText;

    var exponent: i64 = 0;
    if (mantissa_end < rest.len) {
        const digits = rest[mantissa_end + 1 ..];
        const unsigned = if (digits.len > 0 and (digits[0] == '-' or digits[0] == '+')) digits[1..] else digits;
        if (unsigned.len == 0) return error.InvalidText;
        for (unsigned) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidText;
            // Past this the result is zero or out of range whatever follows
            exponent = @min(exponent * 10 + (c - '0'), 1 << 40);
        }
        if (digits[0] == '-') exponent = -exponent;
    }

    // Digits in front of the rounding position
    const wanted = @as(i64, @intCast(whole.len)) + exponent + to.scale;
    const available = whole.len + fraction.len;
    var unscaled: i128 = 0;
    var i: usize = 0;
    while (i < wanted) : (i += 1) {
        if (i >= available and unscaled == 0) break;
        const digit: u8 = if (i < whole.len) whole[i] - '0' else if (i < available) fraction[i - whole.len] - '0' else 0;
        if (unscaled >= pow10(max_precision - 1)) return error.OutOfRange;
        unscaled = unscaled * 10 + digit;
    }
    if (wanted >= 0 and wanted < available) {
        const next: usize = @intCast(wanted);
        const digit = if (next < whole.len) whole[next] else fraction[next - whole.len];
        if (digit >= '5') unscaled += 1;
    }
    return fit(if (negative) -unscaled else unscaled, to.precision) orelse error.OutOfRange;
}

pub fn write(writer: *std.Io.Writer, unscaled: i128, scale: u8) std.Io.Writer.Error!void {
    const magnitude = @abs(unscaled);
    const unit: u128 = @intCast(pow10(scale));
    if (unscaled < 0) try writer.writeByte('-');
    try writer.print("{d}", .{magnitude / unit});
    if (scale == 0) return;
    var digits: [max_precision]u8 = undefined;
    var fraction = magnitude % unit;
    var i: usize = scale;
    while (i > 0) : (fraction /= 10) {
        i -= 1;
        digits[i] = '0' + @as(u8, @intCast(fraction % 10));
    }
    try writer.print(".{s}", .{digits[0..scale]});
}

test "text and rounding" {
    const cases = .{
        .{ "1.005", 5, 2, 101 },   .{ "-1.005", 5, 2, -101 },      .{ "1e3", 10, 0, 1000 },
        .{ "1234e-2", 4, 1, 123 }, .{ "0.05", 2, 1, 1 },           .{ "0.049", 2, 1, 0 },
        .{ ".5", 1, 0, 1 },        .{ "0e999999999999", 3, 0, 0 }, .{ "1e-999999999999", 3, 0, 0 },
    };
    inline for (cases) |c| {
        try std.testing.expectEqual(c[3], try parse(c[0], .{ .precision = c[1], .scale = c[2] }));
    }
    const widest: Decimal = .{ .precision = 38, .scale = 0 };
    try std.testing.expectEqual(pow10(38) - 1, try parse("9" ** 38, widest));
    try std.testing.expectError(error.OutOfRange, parse("9" ** 38 ++ ".5", widest));
    try std.testing.expectError(error.OutOfRange, parse("1e999999999999999999999", widest));
    for ([_][]const u8{ "", "-", ".", "e5", "1e", "1e+", "1.2.3", "1 ", "0x1" }) |bad|
        try std.testing.expectError(error.InvalidText, parse(bad, widest));
}

test "rescaling at the edge of the range" {
    const edge = pow10(38) - 1;
    try std.testing.expectEqual(null, rescale(edge, 1, .{ .precision = 37, .scale = 0 }));
    try std.testing.expectEqual(1, rescale(edge, 38, .{ .precision = 1, .scale = 0 }));
    try std.testing.expectEqual(null, rescale(edge, 0, .{ .precision = 38, .scale = 1 }));
}
