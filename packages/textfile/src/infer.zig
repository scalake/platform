//! Finds a type for values of a sample.

const std = @import("std");
const types = @import("types");
const text = types.text;
const DataType = types.DataType;
const Allocator = std.mem.Allocator;

pub const Guess = struct {
    kind: Kind = .nothing,
    /// There was an integer that a float64 cannot hold
    wide: bool = false,
    element: ?*Guess = null,
    fields: std.StringArrayHashMapUnmanaged(Guess) = .empty,

    pub const Kind = enum { nothing, boolean, integer, float, date, time, timestamp, timestamp_tz, string, list, object };

    /// Widens the guess so that it also holds a value of `kind`. Text holds
    /// everything.
    pub fn add(self: *Guess, kind: Kind, wide: bool) void {
        self.wide = self.wide or wide;
        if (kind == .nothing or kind == self.kind) return;
        if (self.kind == .nothing) {
            self.kind = kind;
        } else if (isPair(self.kind, kind, .integer, .float)) {
            self.kind = if (self.wide) .string else .float;
        } else if (isPair(self.kind, kind, .date, .timestamp)) {
            self.kind = .timestamp;
        } else self.kind = .string;
        // A later integer may be the first wide one
        if (self.kind == .float and self.wide) self.kind = .string;
    }

    fn isPair(a: Kind, b: Kind, x: Kind, y: Kind) bool {
        return (a == x and b == y) or (a == y and b == x);
    }

    pub fn toType(self: *const Guess, arena: Allocator) Allocator.Error!DataType {
        return switch (self.kind) {
            .nothing, .string => .string,
            .boolean => .boolean,
            .integer => .int64,
            .float => if (self.wide) .string else .float64,
            .date => .date,
            .time => .time,
            .timestamp => .timestamp,
            .timestamp_tz => .timestamp_tz,
            .list => {
                const list = try arena.create(DataType.List);
                list.* = .{ .element = if (self.element) |e| try e.toType(arena) else .string };
                return .{ .list = list };
            },
            .object => {
                if (self.fields.count() == 0) return .string;
                const fields = try arena.alloc(DataType.Field, self.fields.count());
                for (fields, self.fields.keys(), self.fields.values()) |*f, name, *guess| {
                    f.* = .{ .name = name, .type = try guess.toType(arena) };
                }
                return .{ .@"struct" = fields };
            },
        };
    }
};

pub const Scalar = struct { Guess.Kind, bool };

/// Numbers only count if writing them again would not lose anything that
/// matters: `007` and `+41` stay text, and so do integers beyond 64 bits.
pub fn ofText(s: []const u8) Scalar {
    if (s.len == 0) return .{ .string, false };
    switch (s[0]) {
        't', 'T', 'f', 'F' => {
            const is_boolean = std.ascii.eqlIgnoreCase(s, "true") or std.ascii.eqlIgnoreCase(s, "false");
            return .{ if (is_boolean) .boolean else .string, false };
        },
        '-', '.', '0'...'9' => {},
        else => return .{ .string, false },
    }
    if (isNumber(s)) return ofNumber(s);
    return .{ ofTime(s), false };
}

/// `s` looks like a JSON number.
pub fn ofNumber(s: []const u8) Scalar {
    if (std.mem.indexOfAny(u8, s, ".eE") == null and !std.mem.eql(u8, s, "-0")) {
        const n = std.fmt.parseInt(i64, s, 10) catch return .{ .string, false };
        return .{ .integer, @abs(n) > 1 << 53 };
    }
    _ = text.parseFloat(f64, s) catch return .{ .string, false };
    return .{ .float, false };
}

/// Like in JSON, but `.5` is fine too.
fn isNumber(s: []const u8) bool {
    var i: usize = @intFromBool(s[0] == '-');
    const whole = digits(s, &i);
    if (whole > 1 and s[i - whole] == '0') return false;
    if (i < s.len and s[i] == '.') {
        i += 1;
        if (digits(s, &i) == 0) return false;
    } else if (whole == 0) return false;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        if (i < s.len and (s[i] == '+' or s[i] == '-')) i += 1;
        if (digits(s, &i) == 0) return false;
    }
    return i == s.len;
}

fn digits(s: []const u8, i: *usize) usize {
    const start = i.*;
    while (i.* < s.len and std.ascii.isDigit(s[i.*])) i.* += 1;
    return i.* - start;
}

pub fn ofTime(s: []const u8) Guess.Kind {
    if (matches(s, "00:00:00")) return if (text.parseTime(s)) |_| .time else |_| .string;
    if (!matches(s, "0000-00-00")) return .string;
    if (s.len == 10) return if (text.parseDate(s)) |_| .date else |_| .string;
    if (s[10] != ' ' and s[10] != 'T') return .string;
    if (text.parseTimestamp(s)) |_| return .timestamp else |_| {}
    return if (text.parseInstant(s, .utc)) |_| .timestamp_tz else |_| .string;
}

/// Whether `s` begins like `shape`, where 0 is any digit.
fn matches(s: []const u8, shape: []const u8) bool {
    if (s.len < shape.len) return false;
    for (s[0..shape.len], shape) |c, want| {
        if (if (want == '0') !std.ascii.isDigit(c) else c != want) return false;
    }
    return true;
}

test ofText {
    const cases = [_]struct { []const u8, Guess.Kind }{
        .{ "true", .boolean },                      .{ "FALSE", .boolean },
        .{ "t", .string },                          .{ "0", .integer },
        .{ "-12", .integer },                       .{ "007", .string },
        .{ "+41", .string },                        .{ "9223372036854775807", .integer },
        .{ "1.5e3", .float },                       .{ ".5", .float },
        .{ "-0", .float },                          .{ "9223372036854775808", .string },
        .{ "1.", .string },                         .{ "1e999", .string },
        .{ "-", .string },                          .{ "1 ", .string },
        .{ "2024-02-29", .date },                   .{ "2023-02-29", .string },
        .{ "12:30:00.5", .time },                   .{ "2024-02-29T12:30:00", .timestamp },
        .{ "2024-02-29 12:30:00Z", .timestamp_tz }, .{ "inf", .string },
        .{ "", .string },                           .{ "0x10", .string },
    };
    for (cases) |case| try std.testing.expectEqual(case[1], ofText(case[0])[0]);
}

test "guesses widen" {
    const wide: i64 = (1 << 53) + 1;
    var buffer: [20]u8 = undefined;
    const wide_text = try std.fmt.bufPrint(&buffer, "{d}", .{wide});
    const cases = [_]struct { []const []const u8, Guess.Kind }{
        .{ &.{ "1", "1.5" }, .float },
        .{ &.{ wide_text, "1" }, .integer },
        .{ &.{ wide_text, "1.5" }, .string },
        .{ &.{ "1.5", wide_text }, .string },
        .{ &.{ "2024-01-01", "2024-01-01 00:00:00" }, .timestamp },
        .{ &.{ "2024-01-01", "1" }, .string },
        .{ &.{ "true", "x", "true" }, .string },
    };
    for (cases) |case| {
        var guess: Guess = .{};
        for (case[0]) |s| {
            const kind, const is_wide = ofText(s);
            guess.add(kind, is_wide);
        }
        try std.testing.expectEqual(case[1], guess.kind);
    }
}
