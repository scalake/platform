//! How values are written, and read back.

const std = @import("std");
const calendar = @import("calendar.zig");
const Interval = @import("value.zig").Interval;
const Zone = @import("zone.zig").Zone;
const Writer = std.Io.Writer;

pub const ParseError = error{ InvalidText, OutOfRange };

pub fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

// Reading

const Scanner = struct {
    rest: []const u8,

    fn done(s: Scanner) bool {
        return s.rest.len == 0;
    }
    fn accept(s: *Scanner, c: u8) bool {
        if (s.rest.len == 0 or s.rest[0] != c) return false;
        s.rest = s.rest[1..];
        return true;
    }
    fn expect(s: *Scanner, c: u8) ParseError!void {
        if (!s.accept(c)) return error.InvalidText;
    }
    /// A run of digits, `min` to `max` long.
    fn digits(s: *Scanner, min: usize, max: usize) ParseError![]const u8 {
        var n: usize = 0;
        while (n < s.rest.len and std.ascii.isDigit(s.rest[n])) n += 1;
        if (n < min or n > max) return error.InvalidText;
        defer s.rest = s.rest[n..];
        return s.rest[0..n];
    }
    /// At most four digits, so it always fits.
    fn number(s: *Scanner, min: usize, max: usize) ParseError!u16 {
        std.debug.assert(max <= 4);
        var n: u16 = 0;
        for (try s.digits(min, max)) |c| n = n * 10 + (c - '0');
        return n;
    }

    fn date(s: *Scanner) ParseError!i32 {
        const year = try s.number(4, 4);
        try s.expect('-');
        const month = try s.number(1, 2);
        try s.expect('-');
        const day = try s.number(1, 2);
        if (year == 0 or month < 1 or month > 12) return error.OutOfRange;
        if (day < 1 or day > calendar.daysInMonth(year, @intCast(month))) return error.OutOfRange;
        return calendar.daysFromCivil(year, @intCast(month), @intCast(day));
    }

    /// Microseconds after midnight.
    fn time(s: *Scanner) ParseError!i64 {
        const hour = try s.number(1, 2);
        if (hour > 23) return error.OutOfRange;
        return @as(i64, hour) * 3600 * calendar.micros_per_second + try s.minutes();
    }

    /// `:MM[:SS[.ffffff]]`. Digits after the sixth are dropped.
    fn minutes(s: *Scanner) ParseError!i64 {
        try s.expect(':');
        const minute = try s.number(1, 2);
        const second = if (s.accept(':')) try s.number(1, 2) else return checked(minute, 0) orelse error.OutOfRange;
        const whole = checked(minute, second) orelse return error.OutOfRange;
        if (!s.accept('.')) return whole;
        return whole + fraction(try s.digits(1, std.math.maxInt(usize)));
    }

    fn checked(minute: u16, second: u16) ?i64 {
        if (minute > 59 or second > 59) return null;
        return (@as(i64, minute) * 60 + second) * calendar.micros_per_second;
    }

    /// `Z`, `+HH[:MM[:SS]]` or a zone name after a space.
    fn offset(s: *Scanner) ParseError!union(enum) { none, seconds: i32, named: Zone } {
        const spaced = s.accept(' ');
        if (s.done()) return if (spaced) error.InvalidText else .none;
        if (std.mem.eql(u8, s.rest, "Z")) {
            s.rest = "";
            return .{ .seconds = 0 };
        }
        if (s.rest[0] == '+' or s.rest[0] == '-') {
            const negative = s.rest[0] == '-';
            s.rest = s.rest[1..];
            const hour = try s.number(1, 2);
            const minute = if (s.accept(':')) try s.number(2, 2) else 0;
            const second = if (minute != 0 and s.accept(':')) try s.number(2, 2) else 0;
            if (!s.done()) return error.InvalidText;
            // The widest offset ever used is below 16 hours
            if (hour > 15 or minute > 59 or second > 59) return error.OutOfRange;
            const total = (@as(i32, hour) * 60 + minute) * 60 + second;
            return .{ .seconds = if (negative) -total else total };
        }
        if (!spaced) return error.InvalidText;
        const zone = Zone.find(s.rest) orelse return error.InvalidText;
        s.rest = "";
        return .{ .named = zone };
    }
};

fn fraction(digits: []const u8) i64 {
    var micros: i64 = 0;
    for (0..6) |i| micros = micros * 10 + if (i < digits.len) digits[i] - '0' else 0;
    return micros;
}

pub fn parseBoolean(text: []const u8) ParseError!bool {
    const word = trim(text);
    for ([_][]const u8{ "true", "t", "yes", "y", "1" }) |yes| if (std.ascii.eqlIgnoreCase(word, yes)) return true;
    for ([_][]const u8{ "false", "f", "no", "n", "0" }) |no| if (std.ascii.eqlIgnoreCase(word, no)) return false;
    return error.InvalidText;
}

/// Only whole numbers: `1.5` and `1e3` are refused, not rounded.
pub fn parseInteger(text: []const u8) ParseError!i128 {
    const word = trim(text);
    const signed = word.len > 0 and (word[0] == '-' or word[0] == '+');
    const digits = if (signed) word[1..] else word;
    if (digits.len == 0) return error.InvalidText;
    for (digits) |c| if (!std.ascii.isDigit(c)) return error.InvalidText;
    return std.fmt.parseInt(i128, word, 10) catch error.OutOfRange;
}

pub fn parseFloat(comptime T: type, text: []const u8) ParseError!T {
    const word = trim(text);
    const unsigned = if (word.len > 0 and (word[0] == '-' or word[0] == '+')) word[1..] else word;
    const names = [_][]const u8{ "nan", "inf", "infinity" };
    const named = for (names) |name| {
        if (std.ascii.eqlIgnoreCase(unsigned, name)) break true;
    } else false;
    // The library also reads hexadecimal and underscores, which SQL text is not
    if (!named) for (unsigned) |c| switch (c) {
        '0'...'9', '.', 'e', 'E', '+', '-' => {},
        else => return error.InvalidText,
    };
    const number = std.fmt.parseFloat(T, word) catch return error.InvalidText;
    if (!named and !std.math.isFinite(number)) return error.OutOfRange;
    return number;
}

/// ASCII as is, other bytes as `\xHH`.
pub fn parseBinary(arena: std.mem.Allocator, text: []const u8) (ParseError || std.mem.Allocator.Error)![]const u8 {
    const bytes = try arena.alloc(u8, text.len);
    var length: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (length += 1) {
        if (text[i] == '\\') {
            if (text.len - i < 4 or text[i + 1] != 'x') return error.InvalidText;
            const high = std.fmt.charToDigit(text[i + 2], 16) catch return error.InvalidText;
            const low = std.fmt.charToDigit(text[i + 3], 16) catch return error.InvalidText;
            bytes[length] = high << 4 | low;
            i += 4;
        } else {
            if (!std.ascii.isAscii(text[i])) return error.InvalidText;
            bytes[length] = text[i];
            i += 1;
        }
    }
    return bytes[0..length];
}

pub fn parseDate(text: []const u8) ParseError!i32 {
    var s: Scanner = .{ .rest = trim(text) };
    const day = try s.date();
    if (!s.done()) return error.InvalidText;
    return day;
}

pub fn parseTime(text: []const u8) ParseError!i64 {
    var s: Scanner = .{ .rest = trim(text) };
    const micros = try s.time();
    if (!s.done()) return error.InvalidText;
    return micros;
}

fn dateAndTime(s: *Scanner) ParseError!i64 {
    const midnight = @as(i64, try s.date()) * calendar.micros_per_day;
    if (s.done()) return midnight;
    if (!s.accept('T')) try s.expect(' ');
    return midnight + try s.time();
}

/// Text that names an offset is refused: dropping it would change the meaning.
pub fn parseTimestamp(text: []const u8) ParseError!i64 {
    var s: Scanner = .{ .rest = trim(text) };
    const micros = try dateAndTime(&s);
    if (!s.done()) return error.InvalidText;
    return micros;
}

/// Without an offset the text is local time in `zone`.
pub fn parseInstant(text: []const u8, zone: Zone) ParseError!i64 {
    var s: Scanner = .{ .rest = trim(text) };
    const local = try dateAndTime(&s);
    return switch (try s.offset()) {
        .none => toInstant(local, zone),
        .seconds => |seconds| inRange(local - @as(i64, seconds) * calendar.micros_per_second),
        .named => |named| toInstant(local, named),
    };
}

fn inRange(micros: i64) error{OutOfRange}!i64 {
    if (micros < calendar.min_timestamp or micros > calendar.max_timestamp) return error.OutOfRange;
    return micros;
}

pub fn toInstant(local: i64, zone: Zone) error{OutOfRange}!i64 {
    const seconds = @divFloor(local, calendar.micros_per_second);
    const part = @mod(local, calendar.micros_per_second);
    return inRange(zone.toUtc(seconds) * calendar.micros_per_second + part);
}

pub fn toLocal(instant: i64, zone: Zone) error{OutOfRange}!i64 {
    const offset = zone.offsetAt(@divFloor(instant, calendar.micros_per_second));
    return inRange(instant + @as(i64, offset) * calendar.micros_per_second);
}

const Unit = enum {
    year,
    month,
    week,
    day,
    hour,
    minute,
    second,
    millisecond,
    microsecond,

    const names = std.StaticStringMapWithEql(Unit, std.ascii.eqlIgnoreCase).initComptime(.{
        .{ "year", .year },               .{ "years", .year },
        .{ "month", .month },             .{ "months", .month },
        .{ "week", .week },               .{ "weeks", .week },
        .{ "day", .day },                 .{ "days", .day },
        .{ "hour", .hour },               .{ "hours", .hour },
        .{ "minute", .minute },           .{ "minutes", .minute },
        .{ "second", .second },           .{ "seconds", .second },
        .{ "millisecond", .millisecond }, .{ "milliseconds", .millisecond },
        .{ "microsecond", .microsecond }, .{ "microseconds", .microsecond },
    });

    fn micros(unit: Unit) i64 {
        return switch (unit) {
            .year, .month, .week, .day => unreachable,
            .hour => 3600 * calendar.micros_per_second,
            .minute => 60 * calendar.micros_per_second,
            .second => calendar.micros_per_second,
            .millisecond => 1000,
            .microsecond => 1,
        };
    }
};

/// `1 year 2 months -3 days 04:05:06.5`: signed amounts with units, and at most
/// one time. Only units of an hour or less may have a fraction.
pub fn parseInterval(text: []const u8) ParseError!Interval {
    var s: Scanner = .{ .rest = trim(text) };
    if (s.done()) return error.InvalidText;
    var months: i64 = 0;
    var days: i64 = 0;
    var micros: i64 = 0;
    var seen_time = false;
    while (!s.done()) {
        const sign: i64 = if (s.accept('-')) -1 else 1;
        if (sign == 1) _ = s.accept('+');
        const digits = try s.digits(1, 18);
        const amount = std.fmt.parseInt(i64, digits, 10) catch unreachable; // 18 digits fit
        if (s.rest.len > 0 and s.rest[0] == ':') {
            if (seen_time) return error.InvalidText;
            seen_time = true;
            const hours = try multiply(amount, Unit.hour.micros());
            micros = try add(micros, sign * try add(hours, try s.minutes()));
        } else {
            const part = if (s.accept('.')) try s.digits(1, 18) else "";
            while (s.accept(' ')) {}
            var end: usize = 0;
            while (end < s.rest.len and std.ascii.isAlphabetic(s.rest[end])) end += 1;
            const unit = Unit.names.get(s.rest[0..end]) orelse return error.InvalidText;
            s.rest = s.rest[end..];
            switch (unit) {
                .year, .month, .week, .day => {
                    if (part.len > 0) return error.InvalidText;
                    switch (unit) {
                        .year => months = try add(months, try multiply(sign * amount, 12)),
                        .month => months = try add(months, sign * amount),
                        .week => days = try add(days, try multiply(sign * amount, 7)),
                        else => days = try add(days, sign * amount),
                    }
                },
                else => {
                    const whole = try multiply(amount, unit.micros());
                    // Six digits of the largest unit, an hour, stay far below i64
                    const rest = @divTrunc(fraction(part) * unit.micros(), 1_000_000);
                    micros = try add(micros, sign * try add(whole, rest));
                },
            }
        }
        if (s.done()) break;
        try s.expect(' ');
        while (s.accept(' ')) {}
    }
    return .{
        .months = std.math.cast(i32, months) orelse return error.OutOfRange,
        .days = std.math.cast(i32, days) orelse return error.OutOfRange,
        .micros = micros,
    };
}

fn add(a: i64, b: i64) ParseError!i64 {
    return std.math.add(i64, a, b) catch error.OutOfRange;
}

fn multiply(a: i64, b: i64) ParseError!i64 {
    return std.math.mul(i64, a, b) catch error.OutOfRange;
}

// Writing

/// The shortest text that reads back as the same number. Always has a point or
/// an exponent, so it still looks like a float.
pub fn writeFloat(writer: *Writer, comptime T: type, number: T) Writer.Error!void {
    if (std.math.isNan(number)) return writer.writeAll("nan");
    if (std.math.isInf(number)) return writer.writeAll(if (number < 0) "-inf" else "inf");
    if (number == 0) return writer.writeAll(if (std.math.signbit(number)) "-0.0" else "0.0");

    var buffer: [64]u8 = undefined;
    const scientific = std.fmt.bufPrint(&buffer, "{e}", .{@abs(number)}) catch unreachable;
    const e = std.mem.indexOfScalar(u8, scientific, 'e').?;
    const exponent = std.fmt.parseInt(i32, scientific[e + 1 ..], 10) catch unreachable;
    var digits_buffer: [32]u8 = undefined;
    digits_buffer[0] = scientific[0];
    var n: usize = 1;
    if (e > 2) {
        @memcpy(digits_buffer[1..][0 .. e - 2], scientific[2..e]);
        n = e - 1;
        if (n == 2 and digits_buffer[1] == '0') n = 1;
    }
    const digits = digits_buffer[0..n];

    if (number < 0) try writer.writeByte('-');
    if (exponent < -4 or exponent >= 16) {
        try writer.writeByte(digits[0]);
        if (digits.len > 1) try writer.print(".{s}", .{digits[1..]});
        return writer.print("e{c}{d:0>2}", .{ @as(u8, if (exponent < 0) '-' else '+'), @abs(exponent) });
    }
    if (exponent < 0) {
        try writer.writeAll("0.");
        try writer.splatByteAll('0', @intCast(-exponent - 1));
        return writer.writeAll(digits);
    }
    const whole: usize = @intCast(exponent + 1);
    if (digits.len > whole) return writer.print("{s}.{s}", .{ digits[0..whole], digits[whole..] });
    try writer.writeAll(digits);
    try writer.splatByteAll('0', whole - digits.len);
    try writer.writeAll(".0");
}

pub fn writeBinary(writer: *Writer, bytes: []const u8) Writer.Error!void {
    for (bytes) |c| switch (c) {
        '\\', '\'', '"', 0...31, 127...255 => try writer.print("\\x{X:0>2}", .{c}),
        else => try writer.writeByte(c),
    };
}

pub fn writeDate(writer: *Writer, days: i32) Writer.Error!void {
    const civil = calendar.civilFromDays(days);
    try writer.print("{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u32, @intCast(civil.year)), civil.month, civil.day });
}

/// `HH:MM:SS`, then the fraction without trailing zeros.
pub fn writeTime(writer: *Writer, micros: u64) Writer.Error!void {
    const seconds = micros / calendar.micros_per_second;
    try writer.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ seconds / 3600, seconds / 60 % 60, seconds % 60 });
    const rest = micros % calendar.micros_per_second;
    if (rest == 0) return;
    var buffer: [6]u8 = undefined;
    const digits = std.fmt.bufPrint(&buffer, "{d:0>6}", .{rest}) catch unreachable;
    try writer.print(".{s}", .{std.mem.trimEnd(u8, digits, "0")});
}

pub fn writeTimestamp(writer: *Writer, micros: i64) Writer.Error!void {
    try writeDate(writer, @intCast(@divFloor(micros, calendar.micros_per_day)));
    try writer.writeByte(' ');
    try writeTime(writer, @intCast(@mod(micros, calendar.micros_per_day)));
}

/// `local` is the instant already moved to its zone.
pub fn writeInstant(writer: *Writer, local: i64, offset: i32) Writer.Error!void {
    try writeTimestamp(writer, local);
    const seconds = @abs(offset);
    try writer.print("{c}{d:0>2}", .{ @as(u8, if (offset < 0) '-' else '+'), seconds / 3600 });
    if (seconds % 3600 != 0) try writer.print(":{d:0>2}", .{seconds / 60 % 60});
    if (seconds % 60 != 0) try writer.print(":{d:0>2}", .{seconds % 60});
}

pub fn writeInterval(writer: *Writer, interval: Interval) Writer.Error!void {
    var separator: []const u8 = "";
    const parts = .{
        .{ @divTrunc(interval.months, 12), "year" },
        .{ @rem(interval.months, 12), "month" },
        .{ interval.days, "day" },
    };
    inline for (parts) |part| if (part[0] != 0) {
        try writer.print("{s}{d} {s}{s}", .{ separator, part[0], part[1], if (@abs(part[0]) == 1) "" else "s" });
        separator = " ";
    };
    if (interval.micros == 0 and separator.len > 0) return;
    try writer.writeAll(separator);
    if (interval.micros < 0) try writer.writeByte('-');
    try writeTime(writer, @abs(interval.micros));
}

test "random bytes never crash a parser, and what parses writes back the same" {
    var prng: std.Random.DefaultPrng = .init(20261225);
    const random = prng.random();
    const alphabet = "0123456789-+:. eETZnainfyears month\\x\xff/";
    var buffer: [40]u8 = undefined;
    var out: [128]u8 = undefined;
    for (0..200_000) |_| {
        const input = buffer[0..random.uintAtMost(usize, buffer.len)];
        for (input) |*c| c.* = alphabet[random.uintLessThan(usize, alphabet.len)];
        var arena_buffer: [64]u8 = undefined;
        var arena: std.heap.FixedBufferAllocator = .init(&arena_buffer);
        _ = parseBoolean(input) catch {};
        _ = parseInteger(input) catch {};
        _ = parseBinary(arena.allocator(), input) catch {};
        _ = parseTime(input) catch {};
        _ = parseInstant(input, .utc) catch {};
        if (parseFloat(f64, input)) |number| {
            var writer: Writer = .fixed(&out);
            try writeFloat(&writer, f64, number);
            const again = try parseFloat(f64, writer.buffered());
            try std.testing.expect(again == number or std.math.isNan(number));
        } else |_| {}
        if (parseInterval(input)) |interval| {
            var writer: Writer = .fixed(&out);
            try writeInterval(&writer, interval);
            try std.testing.expectEqual(interval, try parseInterval(writer.buffered()));
        } else |_| {}
    }
}

test "every float32 bit pattern sampled reads back" {
    var prng: std.Random.DefaultPrng = .init(3);
    var out: [64]u8 = undefined;
    for (0..200_000) |_| {
        const number: f32 = @bitCast(prng.random().int(u32));
        if (!std.math.isFinite(number)) continue;
        var writer: Writer = .fixed(&out);
        try writeFloat(&writer, f32, number);
        try std.testing.expectEqual(number, try parseFloat(f32, writer.buffered()));
    }
}
