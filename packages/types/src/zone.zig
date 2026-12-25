//! IANA time zones, from the compiled files of one tzdata release that are part
//! of the binary. Results do not depend on the machine.

const std = @import("std");
const calendar = @import("calendar.zig");

const database = @embedFile("zones.bin");

fn int(comptime T: type, bytes: []const u8, index: usize) T {
    return std.mem.readInt(T, bytes[index * @sizeOf(T) ..][0..@sizeOf(T)], .big);
}

const Entry = struct {
    name: []const u8,
    data: []const u8,

    fn at(index: usize) Entry {
        const fields = database[4 + 16 * index ..][0..16];
        var n: [4]u32 = undefined;
        for (&n, 0..) |*v, i| v.* = std.mem.readInt(u32, fields[4 * i ..][0..4], .little);
        return .{ .name = database[n[0]..][0..n[1]], .data = database[n[2]..][0..n[3]] };
    }
};

pub fn count() usize {
    return std.mem.readInt(u32, database[0..4], .little);
}

/// The name of the zone at `index`, in byte order.
pub fn nameAt(index: usize) []const u8 {
    return Entry.at(index).name;
}

pub const Zone = struct {
    /// Instants where the offset changes, big-endian i64 seconds
    transitions: []const u8 = "",
    /// For each transition, the index of the type that starts there
    indices: []const u8 = "",
    /// Six bytes each: i32 offset, is-dst, abbreviation
    types: []const u8 = &@as([6]u8, @splat(0)),
    /// What holds after the last transition
    rule: ?Rule = null,

    pub const utc: Zone = .{};

    /// Finds a zone by its IANA name. Case matters.
    pub fn find(name: []const u8) ?Zone {
        var low: usize = 0;
        var high = count();
        while (low < high) {
            const middle = low + (high - low) / 2;
            const entry: Entry = .at(middle);
            switch (std.mem.order(u8, entry.name, name)) {
                .eq => return parse(entry.data),
                .lt => low = middle + 1,
                .gt => high = middle,
            }
        }
        return null;
    }

    /// Reads the 64-bit half of a TZif file (RFC 9636).
    fn parse(data: []const u8) Zone {
        const header = 44;
        // The first half repeats the data in 32 bits, for old readers
        const second = data[header + bodySize(data, 4) ..];
        const n_times = int(u32, second[32..], 0);
        const n_types = int(u32, second[36..], 0);
        const body = second[header..];
        const footer = body[bodySize(second, 8)..];
        const rule = std.mem.trim(u8, footer, "\n");
        return .{
            .transitions = body[0 .. n_times * 8],
            .indices = body[n_times * 8 ..][0..n_times],
            .types = body[n_times * 9 ..][0 .. n_types * 6],
            .rule = if (rule.len == 0) null else Rule.parse(rule),
        };
    }

    fn bodySize(header: []const u8, time_size: usize) usize {
        const n = header[20..44];
        const utc_count = int(u32, n, 0);
        const std_count = int(u32, n, 1);
        const leaps = int(u32, n, 2);
        const times = int(u32, n, 3);
        const types = int(u32, n, 4);
        const chars = int(u32, n, 5);
        return times * (time_size + 1) + types * 6 + chars + leaps * (time_size + 4) + std_count + utc_count;
    }

    fn typeOffset(self: Zone, index: usize) i32 {
        return std.mem.readInt(i32, self.types[index * 6 ..][0..4], .big);
    }

    /// Seconds to add to UTC to get local time.
    pub fn offsetAt(self: Zone, utc_seconds: i64) i32 {
        const total = self.indices.len;
        if (total == 0 or utc_seconds < int(i64, self.transitions, 0)) {
            if (total == 0) if (self.rule) |rule| return rule.offsetAt(utc_seconds);
            return self.typeOffset(0);
        }
        if (utc_seconds >= int(i64, self.transitions, total - 1)) {
            if (self.rule) |rule| return rule.offsetAt(utc_seconds);
            return self.typeOffset(self.indices[total - 1]);
        }
        var low: usize = 0; // transitions[low] <= utc_seconds < transitions[high]
        var high = total - 1;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (int(i64, self.transitions, middle) <= utc_seconds) low = middle else high = middle;
        }
        return self.typeOffset(self.indices[low]);
    }

    /// The instant of a local time. A time that happens twice means the first.
    /// One that is skipped is read with the offset from before the change.
    pub fn toUtc(self: Zone, local_seconds: i64) i64 {
        const before = self.offsetAt(local_seconds - 86_400);
        const after = self.offsetAt(local_seconds + 86_400);
        const early = local_seconds - @max(before, after);
        const late = local_seconds - @min(before, after);
        if (self.offsetAt(early) == @max(before, after)) return early;
        if (self.offsetAt(late) == @min(before, after)) return late;
        return local_seconds - before;
    }
};

/// A POSIX TZ rule such as `CET-1CEST,M3.5.0,M10.5.0/3`.
const Rule = struct {
    standard: i32,
    daylight: ?Daylight = null,

    const Daylight = struct { offset: i32, start: Change, end: Change };

    const Change = struct {
        day: union(enum) {
            /// Week 5 means the last one
            weekday: struct { month: u8, week: u8, day: u8 },
            /// 1 to 365, never counting February 29
            julian: u16,
            /// 0 to 365
            ordinal: u16,
        },
        /// Local seconds after midnight. May be negative or beyond a day.
        time: i32 = 2 * 3600,

        /// Local seconds since 1970 of this change in `year`.
        fn at(self: Change, year: i32) i64 {
            const day = switch (self.day) {
                .weekday => |w| blk: {
                    const first = calendar.daysFromCivil(year, w.month, 1);
                    // 1970-01-01 was a Thursday
                    const weekday = @mod(first + 4, 7);
                    var day = 1 + @mod(@as(i32, w.day) - weekday, 7) + 7 * (@as(i32, w.week) - 1);
                    if (day > calendar.daysInMonth(year, w.month)) day -= 7;
                    break :blk first + day - 1;
                },
                .julian => |n| calendar.daysFromCivil(year, 1, 1) + n - 1 +
                    @intFromBool(n >= 60 and calendar.daysInMonth(year, 2) == 29),
                .ordinal => |n| calendar.daysFromCivil(year, 1, 1) + n,
            };
            return @as(i64, day) * 86_400 + self.time;
        }
    };

    fn offsetAt(self: Rule, utc_seconds: i64) i32 {
        const dst = self.daylight orelse return self.standard;
        const local_day: i32 = @intCast(@divFloor(utc_seconds + self.standard, 86_400));
        const year = calendar.civilFromDays(local_day).year;
        const start = dst.start.at(year) - self.standard;
        const end = dst.end.at(year) - dst.offset;
        const summer = if (start < end)
            utc_seconds >= start and utc_seconds < end
        else // South of the equator summer spans the new year
            utc_seconds >= start or utc_seconds < end;
        return if (summer) dst.offset else self.standard;
    }

    /// The input is our own data, checked against zoneinfo, so a rule that does
    /// not parse is a bug in the database.
    fn parse(source: []const u8) Rule {
        var p: Parser = .{ .rest = source };
        p.name();
        var rule: Rule = .{ .standard = -p.time() };
        if (p.rest.len == 0) return rule;
        p.name();
        const offset = if (p.rest[0] == ',') rule.standard + 3600 else -p.time();
        p.expect(',');
        const start = p.change();
        p.expect(',');
        rule.daylight = .{ .offset = offset, .start = start, .end = p.change() };
        std.debug.assert(p.rest.len == 0);
        return rule;
    }

    const Parser = struct {
        rest: []const u8,

        fn expect(p: *Parser, c: u8) void {
            std.debug.assert(p.rest[0] == c);
            p.rest = p.rest[1..];
        }
        fn accept(p: *Parser, c: u8) bool {
            if (p.rest.len == 0 or p.rest[0] != c) return false;
            p.rest = p.rest[1..];
            return true;
        }
        fn name(p: *Parser) void {
            if (p.accept('<')) {
                p.rest = p.rest[std.mem.indexOfScalar(u8, p.rest, '>').? + 1 ..];
            } else while (p.rest.len > 0 and std.ascii.isAlphabetic(p.rest[0])) p.rest = p.rest[1..];
        }
        fn number(p: *Parser) u16 {
            var n: u16 = 0;
            while (p.rest.len > 0 and std.ascii.isDigit(p.rest[0])) : (p.rest = p.rest[1..]) n = n * 10 + (p.rest[0] - '0');
            return n;
        }
        fn time(p: *Parser) i32 {
            const negative = p.accept('-');
            _ = p.accept('+');
            var seconds: i32 = @as(i32, p.number()) * 3600;
            if (p.accept(':')) seconds += @as(i32, p.number()) * 60;
            if (p.accept(':')) seconds += p.number();
            return if (negative) -seconds else seconds;
        }
        fn change(p: *Parser) Change {
            var result: Change = .{ .day = undefined };
            if (p.accept('M')) {
                const month = p.number();
                p.expect('.');
                const week = p.number();
                p.expect('.');
                result.day = .{ .weekday = .{ .month = @intCast(month), .week = @intCast(week), .day = @intCast(p.number()) } };
            } else if (p.accept('J')) {
                result.day = .{ .julian = p.number() };
            } else result.day = .{ .ordinal = p.number() };
            if (p.accept('/')) result.time = p.time();
            return result;
        }
    };
};

test "summer time that happens twice or never" {
    const zurich = Zone.find("Europe/Zurich").?;
    // 2024-03-31 02:30 does not exist: read as UTC+1, it is 01:30 UTC
    try std.testing.expectEqual(1711848600, zurich.toUtc(1711852200));
    // 2024-10-27 02:30 happens twice: the first is still UTC+2
    try std.testing.expectEqual(1729989000, zurich.toUtc(1729996200));
    // Far beyond the last recorded transition: 2500-07-01
    try std.testing.expectEqual(7200, zurich.offsetAt(16740777600));
}

test "names" {
    try std.testing.expect(Zone.find("Mars/Olympus") == null);
    try std.testing.expect(Zone.find("") == null);
    for (0..count()) |i| try std.testing.expect(Zone.find(nameAt(i)) != null);
}
