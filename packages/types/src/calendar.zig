//! The proleptic Gregorian calendar, years 0001 to 9999.

const std = @import("std");

pub const micros_per_second = 1_000_000;
pub const micros_per_day = 86_400 * micros_per_second;

pub const min_day = daysFromCivil(1, 1, 1);
pub const max_day = daysFromCivil(9999, 12, 31);
pub const min_timestamp = @as(i64, min_day) * micros_per_day;
pub const max_timestamp = (@as(i64, max_day) + 1) * micros_per_day - 1;

pub const Civil = struct { year: i32, month: u8, day: u8 };

/// Days since 1970-01-01. After Howard Hinnant's `days_from_civil`: years start
/// in March, so the leap day comes last.
pub fn daysFromCivil(year: i32, month: u8, day: u8) i32 {
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const year_of_era = y - era * 400;
    const shifted: i32 = if (month > 2) @as(i32, month) - 3 else @as(i32, month) + 9;
    const day_of_year = @divFloor(153 * shifted + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) - @divFloor(year_of_era, 100) + day_of_year;
    return era * 146_097 + day_of_era - 719_468;
}

pub fn civilFromDays(days: i32) Civil {
    const z = days + 719_468;
    const era = @divFloor(z, 146_097);
    const doe = z - era * 146_097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36_524) - @divFloor(doe, 146_096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const month: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    return .{
        .year = yoe + era * 400 + @intFromBool(month <= 2),
        .month = month,
        .day = @intCast(doy - @divFloor(153 * mp + 2, 5) + 1),
    };
}

pub fn daysInMonth(year: i32, month: u8) u8 {
    return switch (month) {
        2 => if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

test "every day from 0001 to 9999 converts both ways, in order" {
    var expected: Civil = .{ .year = 1, .month = 1, .day = 1 };
    var day = min_day;
    while (day <= max_day) : (day += 1) {
        const civil = civilFromDays(day);
        if (!std.meta.eql(expected, civil)) return error.WrongDate;
        if (daysFromCivil(civil.year, civil.month, civil.day) != day) return error.WrongDay;
        if (expected.day < daysInMonth(expected.year, expected.month)) {
            expected.day += 1;
        } else {
            expected.day = 1;
            expected.month = expected.month % 12 + 1;
            if (expected.month == 1) expected.year += 1;
        }
    }
    try std.testing.expectEqual(10_000, expected.year);
    try std.testing.expectEqual(0, daysFromCivil(1970, 1, 1));
}
