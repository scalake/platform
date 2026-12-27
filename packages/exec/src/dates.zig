//! Functions on dates, times and intervals.

const std = @import("std");
const types = @import("types");
const plan = @import("plan");
const columnar = @import("columnar");
const eval = @import("eval.zig");
const functions = @import("functions.zig");
const kernels = @import("kernels.zig");
const calendar = types.calendar;
const Datum = eval.Datum;
const Error = eval.Error;
const Evaluator = eval.Evaluator;
const Expr = plan.logical.Expr;
const Interval = types.Interval;
const RowError = functions.RowError;
const rows = functions.rows;
const wrong = functions.wrong;

const second = calendar.micros_per_second;
const minute = 60 * second;
const hour = 60 * minute;
const day = calendar.micros_per_day;

fn dayOf(micros: i64) i32 {
    return @intCast(@divFloor(micros, day));
}
fn timeOf(micros: i64) i64 {
    return @mod(micros, day);
}

fn timestamp(days: i64, micros: i64) RowError!i64 {
    const out = std.math.add(i64, std.math.mul(i64, days, day) catch return error.OutOfRange, micros) catch return error.OutOfRange;
    if (out < calendar.min_timestamp or out > calendar.max_timestamp) return error.OutOfRange;
    return out;
}

fn date(days: i64) RowError!i32 {
    if (days < calendar.min_day or days > calendar.max_day) return error.OutOfRange;
    return @intCast(days);
}

/// A day that the month does not have becomes its last one.
fn addMonths(days: i32, months: i32) RowError!i32 {
    if (months == 0) return days;
    const from = calendar.civilFromDays(days);
    const total = @as(i64, from.year) * 12 + from.month - 1 + months;
    const year = @divFloor(total, 12);
    if (year < 1 or year > 9999) return error.OutOfRange;
    const month: u8 = @intCast(@mod(total, 12) + 1);
    return calendar.daysFromCivil(@intCast(year), month, @min(from.day, calendar.daysInMonth(@intCast(year), month)));
}

pub fn addLocal(at: i64, v: Interval) RowError!i64 {
    return timestamp(@as(i64, try addMonths(dayOf(at), v.months)) + v.days, std.math.add(i64, timeOf(at), v.micros) catch return error.OutOfRange);
}

/// Months and days pass on the calendar of the zone, hours as they are. With a
/// part below zero the hours go first, as in DuckDB.
pub fn addInstant(ev: *Evaluator, at: i64, v: Interval) RowError!i64 {
    const is_back = v.months < 0 or v.days < 0 or v.micros < 0;
    var out = at;
    if (is_back) out = try timestamp(0, std.math.add(i64, out, v.micros) catch return error.OutOfRange);
    if (v.months != 0) out = try types.text.toInstant(try addLocal(try types.text.toLocal(out, ev.zone), .{ .months = v.months }), ev.zone);
    out = try addDays(ev, out, v.days);
    return if (is_back) out else timestamp(0, std.math.add(i64, out, v.micros) catch return error.OutOfRange);
}

/// Of a time that happens twice, the one with the offset that it had before
fn addDays(ev: *Evaluator, at: i64, days: i32) RowError!i64 {
    if (days == 0) return at;
    const there = try types.text.toLocal(at, ev.zone);
    const target = try addLocal(there, .{ .days = days });
    const kept = target - (there - at);
    return if (try types.text.toLocal(kept, ev.zone) == target) kept else types.text.toInstant(target, ev.zone);
}

pub fn negate(_: *Evaluator, v: Interval) RowError!Interval {
    return addIntervals(.{}, v, -1);
}

fn addIntervals(a: Interval, b: Interval, comptime factor: i2) RowError!Interval {
    const f = struct {
        fn f(comptime T: type, x: T, y: T) RowError!T {
            return (if (factor == 1) std.math.add(T, x, y) else std.math.sub(T, x, y)) catch error.OutOfRange;
        }
    }.f;
    return .{ .months = try f(i32, a.months, b.months), .days = try f(i32, a.days, b.days), .micros = try f(i64, a.micros, b.micros) };
}

/// What is left of a month becomes days of 1/30, what is left of a day hours.
fn scale(v: Interval, factor: f64) RowError!Interval {
    const months = @as(f64, @floatFromInt(v.months)) * factor;
    const days = @as(f64, @floatFromInt(v.days)) * factor + (months - @trunc(months)) * 30;
    const micros = @round(@as(f64, @floatFromInt(v.micros)) * factor + (days - @trunc(days)) * day);
    if (!(@abs(months) < 2147483648) or !(@abs(days) < 2147483648) or !(@abs(micros) < 9.2e18)) return error.OutOfRange;
    return .{ .months = @intFromFloat(@trunc(months)), .days = @intFromFloat(@trunc(days)), .micros = @intFromFloat(micros) };
}

fn between(a: i64, b: i64) Interval {
    const micros = a - b;
    return .{ .days = @intCast(@divTrunc(micros, day)), .micros = @rem(micros, day) };
}

pub fn subtract_dates(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return rows(struct {
        fn f(_: *Evaluator, a: i32, b: i32) i64 {
            return @as(i64, a) - b;
        }
    }.f)(ev, e, data, length);
}

/// `+`, `-`, `*` and `/` that are not on numbers alone
pub fn calculate(ev: *Evaluator, e: Expr, data: []const Datum, length: usize, comptime op: kernels.Arithmetic) Error!Datum {
    const F = struct {
        const minus = op == .sub;
        fn dateDays(_: *Evaluator, a: i32, b: i32) RowError!i32 {
            return date(if (minus) @as(i64, a) - b else @as(i64, a) + b);
        }
        fn dateTime(_: *Evaluator, a: i32, b: i64) RowError!i64 {
            return timestamp(a, b);
        }
        fn timeDate(_: *Evaluator, a: i64, b: i32) RowError!i64 {
            return timestamp(b, a);
        }
        fn step(ev_: *Evaluator, a: i64, b: Interval) RowError!i64 {
            const v = if (minus) try addIntervals(.{}, b, -1) else b;
            return switch (ev_.types.result) {
                .time => @intCast(@mod(@as(i128, a) + v.micros, day)),
                .timestamp => addLocal(a, v),
                else => addInstant(ev_, a, v),
            };
        }
        fn stepFrom(ev_: *Evaluator, a: Interval, b: i64) RowError!i64 {
            return step(ev_, b, a);
        }
        fn intervals(_: *Evaluator, a: Interval, b: Interval) RowError!Interval {
            return addIntervals(a, b, if (minus) -1 else 1);
        }
        fn timestamps(ev_: *Evaluator, a: i64, b: i64) RowError!Interval {
            if (ev_.types.first == .timestamp) return between(a, b);
            // Whole days on the calendar, then what is left
            const x = try types.text.toLocal(a, ev_.zone);
            const y = try types.text.toLocal(b, ev_.zone);
            var days: i64 = @divTrunc(x - y, day);
            var rest = a - try types.text.toInstant(try timestamp(0, y + days * day), ev_.zone);
            if (days > 0 and rest < 0 or days < 0 and rest > 0) {
                days -= std.math.sign(days);
                rest = a - try types.text.toInstant(try timestamp(0, y + days * day), ev_.zone);
            }
            return .{ .days = @intCast(days), .micros = rest };
        }
        fn times(ev_: *Evaluator, a: Interval, b: f64) RowError!Interval {
            if (op == .div and b == 0) return wrong(ev_, "division by zero. NULLIF(x, 0) gives NULL instead", .{});
            return scale(a, if (op == .div) 1 / b else b);
        }
        fn timesFrom(_: *Evaluator, a: f64, b: Interval) RowError!Interval {
            return scale(b, a);
        }
    };
    const a = data[0].array.type;
    const b = data[1].array.type;
    const handler = switch (e.type) {
        .date => rows(F.dateDays),
        .interval => if (b == .float64) rows(F.times) else if (a == .float64) rows(F.timesFrom) else if (a == .interval) rows(F.intervals) else rows(F.timestamps),
        else => if (a == .date) rows(F.dateTime) else if (b == .date) rows(F.timeDate) else if (a == .interval) rows(F.stepFrom) else rows(F.step),
    };
    return handler(ev, e, data, length);
}

// Parts

pub const Part = enum { year, quarter, month, day, week, dayofweek, isodow, dayofyear, hour, minute, second, millisecond, microsecond, century, decade, millennium, era, isoyear, yearweek };

fn isoDay(days: i32) i32 {
    return @mod(days + 3, 7) + 1;
}

/// The week with the first Thursday of the year is its first.
fn isoWeek(days: i32) struct { year: i32, week: i32 } {
    const thursday = days - isoDay(days) + 4;
    const year = calendar.civilFromDays(thursday).year;
    return .{ .year = year, .week = @divFloor(thursday - calendar.daysFromCivil(year, 1, 1), 7) + 1 };
}

fn dayOfYear(days: i32) i32 {
    return days - calendar.daysFromCivil(calendar.civilFromDays(days).year, 1, 1) + 1;
}

fn partOf(comptime which: Part, days: i32, time: i64) i64 {
    return switch (which) {
        .year => calendar.civilFromDays(days).year,
        .quarter => (calendar.civilFromDays(days).month - 1) / 3 + 1,
        .month => calendar.civilFromDays(days).month,
        .day => calendar.civilFromDays(days).day,
        .week => isoWeek(days).week,
        .dayofweek => @mod(days + 4, 7),
        .isodow => isoDay(days),
        .dayofyear => dayOfYear(days),
        .hour => @divTrunc(time, hour),
        .minute => @rem(@divTrunc(time, minute), 60),
        .second => @rem(@divTrunc(time, second), 60),
        .millisecond => @divTrunc(@rem(time, minute), 1000),
        .microsecond => @rem(time, minute),
        // There is no year 0, and the first century begins with year 1
        .century => @divFloor(calendar.civilFromDays(days).year - 1, 100) + 1,
        .millennium => @divFloor(calendar.civilFromDays(days).year - 1, 1000) + 1,
        .decade => @divFloor(calendar.civilFromDays(days).year, 10),
        .era => 1,
        .isoyear => isoWeek(days).year,
        .yearweek => @as(i64, isoWeek(days).year) * 100 + isoWeek(days).week,
    };
}

pub fn part(comptime which: Part) *const fn (*Evaluator, Expr, []const Datum, usize) Error!Datum {
    return &struct {
        fn ofDate(_: *Evaluator, days: i32) i64 {
            return partOf(which, days, 0);
        }
        fn ofTime(_: *Evaluator, time: i64) i64 {
            return partOf(which, 0, time);
        }
        fn ofTimestamp(ev: *Evaluator, at: i64) RowError!i64 {
            const there = try local(ev, at);
            return partOf(which, dayOf(there), timeOf(there));
        }
        fn ofInterval(_: *Evaluator, v: Interval) i64 {
            return switch (which) {
                .year => @divTrunc(v.months, 12),
                .quarter => @divTrunc(@rem(v.months, 12), 3) + 1,
                .month => @rem(v.months, 12),
                .day => v.days,
                .century => @divTrunc(v.months, 1200),
                .decade => @divTrunc(v.months, 120),
                .millennium => @divTrunc(v.months, 12_000),
                .hour, .minute, .second, .millisecond, .microsecond => partOf(which, 0, v.micros),
                // The registry has none of these
                else => 0,
            };
        }
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            return switch (data[0].array.type) {
                .date => rows(ofDate),
                .time => rows(ofTime),
                .interval => rows(ofInterval),
                else => rows(ofTimestamp),
            }(ev, e, data, length);
        }
    }.run;
}

pub fn epoch(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    const F = struct {
        fn ofTimestamp(_: *Evaluator, at: i64) f64 {
            return @as(f64, @floatFromInt(at)) / second;
        }
        /// A year has 365.25 days here, a month 30.
        fn ofInterval(_: *Evaluator, v: Interval) f64 {
            const days = @as(f64, @floatFromInt(@divTrunc(v.months, 12))) * 365.25 + @as(f64, @floatFromInt(@rem(v.months, 12))) * 30 + @as(f64, @floatFromInt(v.days));
            return days * 86_400 + @as(f64, @floatFromInt(v.micros)) / second;
        }
    };
    return (if (data[0].array.type == .interval) rows(F.ofInterval) else rows(F.ofTimestamp))(ev, e, data, length);
}

pub const Unit = enum { microsecond, millisecond, second, minute, hour, day, week, month, quarter, year, decade, century, millennium };

const units = std.StaticStringMapWithEql(Unit, std.ascii.eqlIgnoreCase).initComptime(.{
    .{ "microsecond", .microsecond }, .{ "microseconds", .microsecond }, .{ "us", .microsecond },
    .{ "millisecond", .millisecond }, .{ "milliseconds", .millisecond }, .{ "ms", .millisecond },
    .{ "second", .second },           .{ "seconds", .second },           .{ "sec", .second },
    .{ "s", .second },                .{ "minute", .minute },            .{ "minutes", .minute },
    .{ "min", .minute },              .{ "m", .minute },                 .{ "hour", .hour },
    .{ "hours", .hour },              .{ "h", .hour },                   .{ "day", .day },
    .{ "days", .day },                .{ "d", .day },                    .{ "week", .week },
    .{ "weeks", .week },              .{ "w", .week },                   .{ "month", .month },
    .{ "months", .month },            .{ "mon", .month },                .{ "quarter", .quarter },
    .{ "quarters", .quarter },        .{ "year", .year },                .{ "years", .year },
    .{ "y", .year },                  .{ "decade", .decade },            .{ "decades", .decade },
    .{ "century", .century },         .{ "centuries", .century },        .{ "millennium", .millennium },
    .{ "millennia", .millennium },
});

fn findUnit(ev: *Evaluator, name: []const u8) RowError!Unit {
    return units.get(name) orelse wrong(ev, "there is no unit {s} of time", .{name});
}

fn unitMicros(unit: Unit) ?i64 {
    return switch (unit) {
        .microsecond => 1,
        .millisecond => 1000,
        .second => second,
        .minute => minute,
        .hour => hour,
        else => null,
    };
}

/// Which one it is, counted from some first one
fn numberOf(unit: Unit, days: i32) i64 {
    const civil = calendar.civilFromDays(days);
    return switch (unit) {
        .day => days,
        .week => @divFloor(days + 3, 7),
        .month => @as(i64, civil.year) * 12 + civil.month - 1,
        .quarter => @as(i64, civil.year) * 4 + (civil.month - 1) / 3,
        .year => civil.year,
        .decade => @divFloor(civil.year, 10),
        .century => @divFloor(civil.year, 100),
        .millennium => @divFloor(civil.year, 1000),
        else => unreachable,
    };
}

fn startOf(unit: Unit, number: i64) RowError!i32 {
    const months: i64 = switch (unit) {
        .day => return date(number),
        .week => return date(number * 7 - 3),
        .month => number,
        .quarter => number * 3,
        .year => number * 12,
        .decade => number * 120,
        .century => number * 1200,
        .millennium => number * 12_000,
        else => unreachable,
    };
    const year = @divFloor(months, 12);
    // Decade 0 starts before the first year there is
    if (year < 1) return error.OutOfRange;
    return calendar.daysFromCivil(@intCast(year), @intCast(@mod(months, 12) + 1), 1);
}

pub fn truncate(ev: *Evaluator, name: []const u8, at: i64) RowError!i64 {
    const unit = try findUnit(ev, name);
    const in_zone = ev.types.result == .timestamp_tz;
    const there = if (in_zone) try types.text.toLocal(at, ev.zone) else at;
    // Within a day the instant only moves back, also when a clock changes
    if (unitMicros(unit)) |micros| return at - @mod(there, micros);
    const start = try timestamp(try startOf(unit, numberOf(unit, dayOf(there))), 0);
    return if (in_zone) try types.text.toInstant(start, ev.zone) else start;
}

/// How often a new one began from `a` to `b`
pub fn difference(ev: *Evaluator, name: []const u8, a: i64, b: i64) RowError!i64 {
    const unit = try findUnit(ev, name);
    if (unitMicros(unit)) |micros| return @divFloor(b, micros) - @divFloor(a, micros);
    const in_zone = ev.types.last == .timestamp_tz;
    const x = if (in_zone) try types.text.toLocal(a, ev.zone) else a;
    const y = if (in_zone) try types.text.toLocal(b, ev.zone) else b;
    // Weeks are seven days each, whatever day they start on
    if (unit == .week) return @divTrunc(@as(i64, dayOf(y)) - dayOf(x), 7);
    return numberOf(unit, dayOf(y)) - numberOf(unit, dayOf(x));
}

/// From three numbers, or from the days since 1970
pub fn make(ev: *Evaluator, y: i64, month_or_none: ?i64, day_or_none: ?i64) RowError!i32 {
    const m = month_or_none orelse {
        if (y < calendar.daysFromCivil(1, 1, 1) or y > calendar.daysFromCivil(9999, 12, 31)) return wrong(ev, "there is no day {d} days from 1970", .{y});
        return @intCast(y);
    };
    const d = day_or_none.?;
    if (y < 1 or y > 9999 or m < 1 or m > 12 or d < 1 or d > calendar.daysInMonth(@intCast(y), @intCast(m))) {
        return wrong(ev, "there is no day {d}-{d}-{d}", .{ y, m, d });
    }
    return calendar.daysFromCivil(@intCast(y), @intCast(m), @intCast(d));
}

/// From a number to a timestamp, or back
pub fn epochMilliseconds(ev: *Evaluator, at: i64) RowError!i64 {
    // The nearest one, and of two the one away from 1970
    if (ev.types.first != .int64) return @divTrunc(if (at < 0) at - 500 else at + 500, 1000);
    return std.math.mul(i64, at, 1000) catch error.OutOfRange;
}

pub fn epochMicroseconds(_: *Evaluator, at: i64) i64 {
    return at;
}
pub fn epochNanoseconds(_: *Evaluator, at: i64) RowError!i64 {
    return std.math.mul(i64, at, 1000) catch error.OutOfRange;
}
pub fn fromEpoch(_: *Evaluator, seconds: f64) RowError!i64 {
    const micros = @round(seconds * second);
    if (!(@abs(micros) < 9.2e18)) return error.OutOfRange;
    return timestamp(0, @intFromFloat(micros));
}

pub fn dayName(ev: *Evaluator, at: i64) RowError![]const u8 {
    return day_names[@intCast(@mod(@as(i64, dayOf(try local(ev, at))) + 4, 7))];
}
pub fn monthName(ev: *Evaluator, at: i64) RowError![]const u8 {
    return month_names[calendar.civilFromDays(dayOf(try local(ev, at))).month - 1];
}
/// Days since noon in 4714 before Christ, here from midnight
pub fn julian(ev: *Evaluator, at: i64) RowError!f64 {
    const there = try local(ev, at);
    return @as(f64, @floatFromInt(@as(i64, dayOf(there)) + 2_440_588)) + @as(f64, @floatFromInt(timeOf(there))) / day;
}
pub fn daysInMonth(ev: *Evaluator, at: i64) RowError!i64 {
    const civil = calendar.civilFromDays(dayOf(try local(ev, at)));
    return calendar.daysInMonth(civil.year, civil.month);
}

fn clock(ev: *Evaluator, h: i64, m: i64, s: f64) RowError!i64 {
    const is_time = h >= 0 and h <= 23 and m >= 0 and m <= 59 and s >= 0 and s < 61;
    // A leap second is the first of the next minute
    const out = if (is_time) h * hour + m * minute + @as(i64, @intFromFloat(@round(s * second))) else day;
    return if (out < day) out else wrong(ev, "there is no time {d}:{d}:{d}", .{ h, m, s });
}
pub fn makeTime(ev: *Evaluator, h: i64, m: i64, s: f64) RowError!i64 {
    return clock(ev, h, m, s);
}
pub fn makeTimestamp(ev: *Evaluator, y: i64, month: i64, d: i64, h: i64, m: i64, s: f64) RowError!i64 {
    return timestamp(try make(ev, y, month, d), try clock(ev, h, m, s));
}
pub fn fromMicroseconds(_: *Evaluator, at: i64) RowError!i64 {
    return timestamp(0, at);
}

/// `to_days(3)` and its like
pub fn intervalOf(comptime unit: Unit) @TypeOf(rows(epochMicroseconds)) {
    return rows(struct {
        fn f(_: *Evaluator, n: i64) RowError!Interval {
            const count: struct { months: i64 = 0, days: i64 = 0, micros: i64 = 0 } = switch (unit) {
                .day => .{ .days = 1 },
                .week => .{ .days = 7 },
                .month => .{ .months = 1 },
                .quarter => .{ .months = 3 },
                .year => .{ .months = 12 },
                .decade => .{ .months = 120 },
                .century => .{ .months = 1200 },
                .millennium => .{ .months = 12_000 },
                else => .{ .micros = unitMicros(unit).? },
            };
            return .{
                .months = std.math.cast(i32, std.math.mul(i64, n, count.months) catch return error.OutOfRange) orelse return error.OutOfRange,
                .days = std.math.cast(i32, std.math.mul(i64, n, count.days) catch return error.OutOfRange) orelse return error.OutOfRange,
                .micros = std.math.mul(i64, n, count.micros) catch return error.OutOfRange,
            };
        }
    }.f);
}

/// On the calendar of the session if it is an instant
fn local(ev: *Evaluator, at: i64) RowError!i64 {
    return if (ev.types.first == .timestamp_tz) try types.text.toLocal(at, ev.zone) else at;
}

pub fn lastDay(ev: *Evaluator, at: i64) RowError!i32 {
    const civil = calendar.civilFromDays(dayOf(try local(ev, at)));
    return calendar.daysFromCivil(civil.year, civil.month, calendar.daysInMonth(civil.year, civil.month));
}

pub fn changeZone(ev: *Evaluator, name: []const u8, at: i64) RowError!i64 {
    const zone = types.Zone.find(name) orelse return wrong(ev, "there is no time zone {s}", .{name});
    return if (ev.types.last == .timestamp_tz) types.text.toLocal(at, zone) else types.text.toInstant(at, zone);
}

pub fn now(ev: *Evaluator) i64 {
    return ev.now;
}

pub fn today(ev: *Evaluator) RowError!i32 {
    return dayOf(try types.text.toLocal(ev.now, ev.zone));
}

pub fn toInterval(ev: *Evaluator, name: []const u8, amount: f64) RowError!Interval {
    const unit = try findUnit(ev, name);
    if (unitMicros(unit)) |micros| return scale(.{ .micros = micros }, amount);
    if (@trunc(amount) != amount) return wrong(ev, "an interval has whole {s}s, not {d}", .{ name, amount });
    return scale(switch (unit) {
        .day => .{ .days = 1 },
        .week => .{ .days = 7 },
        .month => .{ .months = 1 },
        .quarter => .{ .months = 3 },
        else => .{ .months = 12 },
    }, amount);
}

// Text by a pattern

const month_names = [_][]const u8{ "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December" };
const day_names = [_][]const u8{ "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" };

pub fn format(ev: *Evaluator, at: i64, pattern: []const u8) RowError![]const u8 {
    try formatInto(ev, try local(ev, at), pattern);
    return ev.text.items;
}

fn formatInto(ev: *Evaluator, at: i64, pattern: []const u8) RowError!void {
    const days = dayOf(at);
    const time = timeOf(at);
    const civil = calendar.civilFromDays(days);
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] != '%') {
            try ev.text.append(ev.arena, pattern[i]);
            continue;
        }
        i += 1;
        const short = i < pattern.len and pattern[i] == '-';
        if (short) i += 1;
        if (i >= pattern.len) return wrong(ev, "the pattern ends with %", .{});
        const h: u32 = @intCast(@divTrunc(time, hour));
        const week_day: u32 = @intCast(@mod(days + 4, 7));
        const year_day: u32 = @intCast(dayOfYear(days) - 1);
        const number: struct { u32, u8 } = switch (pattern[i]) {
            'Y' => .{ @intCast(civil.year), 4 },
            'y' => .{ @intCast(@mod(civil.year, 100)), 2 },
            'm' => .{ civil.month, 2 },
            'd' => .{ civil.day, 2 },
            'H' => .{ h, 2 },
            'I' => .{ (h + 11) % 12 + 1, 2 },
            'M' => .{ @intCast(@rem(@divTrunc(time, minute), 60)), 2 },
            'S' => .{ @intCast(@rem(@divTrunc(time, second), 60)), 2 },
            'f' => .{ @intCast(@rem(time, second)), 6 },
            'g' => .{ @intCast(@divTrunc(@rem(time, second), 1000)), 3 },
            'j' => .{ year_day + 1, 3 },
            'w' => .{ week_day, 1 },
            'u' => .{ (week_day + 6) % 7 + 1, 1 },
            // Weeks that start on Sunday or Monday; days before the first are week 0
            'U' => .{ (year_day + 7 - week_day) / 7, 2 },
            'W' => .{ (year_day + 7 - (week_day + 6) % 7) / 7, 2 },
            'V' => .{ @intCast(isoWeek(days).week), 2 },
            'G' => .{ @intCast(isoWeek(days).year), 4 },
            else => {
                try ev.text.appendSlice(ev.arena, switch (pattern[i]) {
                    'a' => day_names[week_day][0..3],
                    'A' => day_names[week_day],
                    'b' => month_names[civil.month - 1][0..3],
                    'B' => month_names[civil.month - 1],
                    'p' => if (h < 12) "AM" else "PM",
                    '%' => "%",
                    else => return wrong(ev, "a pattern has no %{c}", .{pattern[i]}),
                });
                continue;
            },
        };
        try ev.text.print(ev.arena, "{[n]d:0>[w]}", .{ .n = number[0], .w = if (short) 1 else number[1] });
    }
}

pub fn parse(ev: *Evaluator, value: []const u8, pattern: []const u8) RowError!i64 {
    var year: i64 = 1900;
    var month: i64 = 1;
    var month_day: i64 = 1;
    var h: i64 = 0;
    var afternoon: ?bool = null;
    var micros: i64 = 0;
    var s: usize = 0;
    var i: usize = 0;
    const bad = struct {
        fn f(e: *Evaluator, v: []const u8, p: []const u8) RowError {
            return wrong(e, "'{s}' does not look like '{s}'", .{ v, p });
        }
    }.f;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] != '%') {
            if (s >= value.len or value[s] != pattern[i]) return bad(ev, value, pattern);
            s += 1;
            continue;
        }
        i += 1;
        if (i < pattern.len and pattern[i] == '-') i += 1;
        if (i >= pattern.len) return wrong(ev, "the pattern ends with %", .{});
        const width: usize = switch (pattern[i]) {
            'Y' => 4,
            'y', 'm', 'd', 'H', 'I', 'M', 'S' => 2,
            'f' => 6,
            'g' => 3,
            'p' => {
                if (value.len < s + 2) return bad(ev, value, pattern);
                const half = value[s..][0..2];
                afternoon = if (std.ascii.eqlIgnoreCase(half, "pm")) true else if (std.ascii.eqlIgnoreCase(half, "am")) false else return bad(ev, value, pattern);
                s += 2;
                continue;
            },
            'b', 'B' => {
                month = for (month_names, 1..) |name, n| {
                    const shown = if (pattern[i] == 'b') name[0..3] else name;
                    if (std.ascii.startsWithIgnoreCase(value[s..], shown)) {
                        s += shown.len;
                        break @intCast(n);
                    }
                } else return bad(ev, value, pattern);
                continue;
            },
            'a', 'A' => {
                s += for (day_names) |name| {
                    const shown = if (pattern[i] == 'a') name[0..3] else name;
                    if (std.ascii.startsWithIgnoreCase(value[s..], shown)) break shown.len;
                } else return bad(ev, value, pattern);
                continue;
            },
            '%' => {
                if (s >= value.len or value[s] != '%') return bad(ev, value, pattern);
                s += 1;
                continue;
            },
            else => return wrong(ev, "a pattern to read has no %{c}", .{pattern[i]}),
        };
        const start = s;
        var number: i64 = 0;
        while (s < value.len and s - start < width and std.ascii.isDigit(value[s])) : (s += 1) number = number * 10 + (value[s] - '0');
        if (s == start) return bad(ev, value, pattern);
        switch (pattern[i]) {
            'Y' => year = number,
            'y' => year = if (number < 69) 2000 + number else 1900 + number,
            'm' => month = number,
            'd' => month_day = number,
            'H' => h = number,
            'I' => {
                if (number < 1 or number > 12) return bad(ev, value, pattern);
                h = @mod(number, 12);
                afternoon = afternoon orelse false;
            },
            'M' => if (number < 60) {
                micros += number * minute;
            } else return bad(ev, value, pattern),
            'S' => if (number < 60) {
                micros += number * second;
            } else return bad(ev, value, pattern),
            else => {
                // Digits after the point: 5 is .5
                for (s - start..6) |_| number *= 10;
                micros += number;
            },
        }
    }
    if (s != value.len or h > 23) return bad(ev, value, pattern);
    if (afternoon == true and h < 12) h += 12;
    return timestamp(try make(ev, year, month, month_day), h * hour + micros);
}
