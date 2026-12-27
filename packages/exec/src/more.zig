//! Functions on single values that DuckDB has beyond the SQL standard: distances
//! between texts, encodings, hashes, and mathematics.

const std = @import("std");
const types = @import("types");
const eval = @import("eval.zig");
const functions = @import("functions.zig");
const text = @import("like.zig");
const Evaluator = eval.Evaluator;
const RowError = functions.RowError;
const wrong = functions.wrong;

// Numbers

pub fn cotangent(x: f64) f64 {
    return 1 / std.math.tan(x);
}
pub fn atanh(x: f64) f64 {
    return if (@abs(x) == 1) std.math.copysign(std.math.inf(f64), x) else if (@abs(x) > 1) std.math.nan(f64) else std.math.atanh(x);
}
/// The next even whole number away from zero
pub fn even(x: f64) f64 {
    if (!std.math.isFinite(x)) return x;
    const up = @ceil(@abs(x));
    const out = if (@rem(up, 2) == 0) up else up + 1;
    return if (x < 0) -out else out;
}
pub fn gamma(x: f64) f64 {
    return std.math.gamma(f64, x);
}
pub fn logGamma(x: f64) f64 {
    return std.math.lgamma(f64, x);
}
pub fn isFinite(_: *Evaluator, x: f64) bool {
    return std.math.isFinite(x);
}
pub fn signBit(_: *Evaluator, x: f64) bool {
    return std.math.signbit(x);
}
pub fn nextAfter(_: *Evaluator, x: f64, y: f64) f64 {
    return std.math.nextAfter(f64, x, y);
}
/// Rounded down
pub fn divide(_: *Evaluator, x: f64, y: f64) f64 {
    return @floor(x / y);
}
/// With the sign of the divisor
pub fn floorMod(_: *Evaluator, x: f64, y: f64) f64 {
    const rest = @rem(x, y);
    return if (rest != 0 and std.math.signbit(rest) != std.math.signbit(y)) rest + y else rest;
}
pub fn factorial(ev: *Evaluator, n: i64) RowError!i128 {
    if (n < 0) return wrong(ev, "there is no factorial of {d}", .{n});
    if (n > 33) return error.OutOfRange;
    var out: i128 = 1;
    var i: i64 = 2;
    while (i <= n) : (i += 1) out *= i;
    return out;
}
pub fn greatestDivisor(_: *Evaluator, a: i64, b: i64) RowError!i64 {
    if (a == 0 and b == 0) return 0;
    return std.math.cast(i64, std.math.gcd(@as(u64, @abs(a)), @as(u64, @abs(b)))) orelse error.OutOfRange;
}
pub fn leastMultiple(_: *Evaluator, a: i64, b: i64) RowError!i64 {
    if (a == 0 or b == 0) return 0;
    const d = std.math.gcd(@as(u64, @abs(a)), @as(u64, @abs(b)));
    return std.math.cast(i64, @as(u128, @abs(a)) / d * @abs(b)) orelse error.OutOfRange;
}

// Distances, in characters

fn charactersOf(ev: *Evaluator, value: []const u8) RowError![]const u21 {
    const out = try ev.arena.alloc(u21, value.len);
    var count: usize = 0;
    var i: usize = 0;
    while (i < value.len) : (count += 1) {
        const n = text.step(value[i..]);
        out[count] = std.unicode.utf8Decode(value[i..][0..n]) catch value[i];
        i += n;
    }
    return out[0..count];
}

pub fn levenshtein(ev: *Evaluator, x_: []const u8, y_: []const u8) RowError!i64 {
    const a = try charactersOf(ev, x_);
    const b = try charactersOf(ev, y_);
    if (a.len == 0) return @intCast(b.len);
    var row = try ev.arena.alloc(usize, b.len + 1);
    for (row, 0..) |*r, i| r.* = i;
    for (a, 1..) |x, i| {
        var corner = row[0];
        row[0] = i;
        for (b, 1..) |y, j| {
            const above = row[j];
            row[j] = @min(@min(above, row[j - 1]) + 1, corner + @intFromBool(x != y));
            corner = above;
        }
    }
    return @intCast(row[b.len]);
}

/// Letters that changed places count once, also with others between them.
pub fn damerauLevenshtein(ev: *Evaluator, x_: []const u8, y_: []const u8) RowError!i64 {
    const a = try charactersOf(ev, x_);
    const b = try charactersOf(ev, y_);
    const width = b.len + 2;
    const most = a.len + b.len;
    const cells = try ev.arena.alloc(usize, std.math.mul(usize, a.len + 2, width) catch return error.TooLong);
    @memset(cells, 0);
    cells[0] = most;
    for (0..a.len + 1) |i| {
        cells[(i + 1) * width] = most;
        cells[(i + 1) * width + 1] = i;
    }
    for (0..b.len + 1) |j| {
        cells[j + 1] = most;
        cells[width + j + 1] = j;
    }
    var last: std.AutoHashMapUnmanaged(u21, usize) = .empty;
    for (a, 1..) |x, i| {
        var match: usize = 0;
        for (b, 1..) |y, j| {
            const from = last.get(y) orelse 0;
            const to = match;
            if (x == y) match = j;
            cells[(i + 1) * width + j + 1] = @min(
                cells[i * width + j] + @intFromBool(x != y),
                @min(cells[(i + 1) * width + j], cells[i * width + j + 1]) + 1,
                cells[from * width + to] + (i - from - 1) + 1 + (j - to - 1),
            );
        }
        try last.put(ev.arena, x, i);
    }
    return @intCast(cells[(a.len + 1) * width + b.len + 1]);
}

pub fn hamming(ev: *Evaluator, x_: []const u8, y_: []const u8) RowError!i64 {
    const a = try charactersOf(ev, x_);
    const b = try charactersOf(ev, y_);
    if (a.len != b.len) return wrong(ev, "both texts must be as long", .{});
    var out: i64 = 0;
    for (a, b) |x, y| out += @intFromBool(x != y);
    return out;
}

/// The share of the characters in one of them that are in both
pub fn jaccard(ev: *Evaluator, a: []const u8, b: []const u8) RowError!f64 {
    if (a.len == 0 or b.len == 0) return wrong(ev, "JACCARD needs text, and one is empty", .{});
    var in_first: std.AutoHashMapUnmanaged(u21, bool) = .empty;
    for (try charactersOf(ev, a)) |c| try in_first.put(ev.arena, c, false);
    var all: usize = in_first.count();
    var both: usize = 0;
    for (try charactersOf(ev, b)) |c| {
        const found = try in_first.getOrPut(ev.arena, c);
        if (!found.found_existing) all += 1 else if (!found.value_ptr.*) both += 1;
        found.value_ptr.* = true;
    }
    return @as(f64, @floatFromInt(both)) / @as(f64, @floatFromInt(all));
}

fn jaro(ev: *Evaluator, a: []const u21, b: []const u21) RowError!f64 {
    if (a.len == 0 or b.len == 0) return 0;
    const reach = @max(a.len, b.len) / 2 -| 1;
    const used = try ev.arena.alloc(bool, a.len + b.len);
    @memset(used, false);
    var matches: usize = 0;
    for (a, 0..) |x, i| {
        const end = @min(b.len, i + reach + 1);
        for (@min(end, i -| reach)..end) |j| if (!used[a.len + j] and b[j] == x) {
            used[i] = true;
            used[a.len + j] = true;
            matches += 1;
            break;
        };
    }
    if (matches == 0) return 0;
    var moved: usize = 0;
    var j: usize = 0;
    for (a, 0..) |x, i| if (used[i]) {
        while (!used[a.len + j]) j += 1;
        moved += @intFromBool(b[j] != x);
        j += 1;
    };
    const m: f64 = @floatFromInt(matches);
    return (m / @as(f64, @floatFromInt(a.len)) + m / @as(f64, @floatFromInt(b.len)) + (m - @as(f64, @floatFromInt(moved / 2))) / m) / 3;
}
pub fn jaroSimilarity(ev: *Evaluator, a: []const u8, b: []const u8, least: ?f64) RowError!f64 {
    const out = try jaro(ev, try charactersOf(ev, a), try charactersOf(ev, b));
    return if (out < least orelse 0) 0 else out;
}
/// More for the same beginning, of up to four characters
pub fn jaroWinkler(ev: *Evaluator, x_: []const u8, y_: []const u8, least: ?f64) RowError!f64 {
    const a = try charactersOf(ev, x_);
    const b = try charactersOf(ev, y_);
    var out = try jaro(ev, a, b);
    if (out > 0.7) {
        var same: usize = 0;
        while (same < @min(4, a.len, b.len) and a[same] == b[same]) same += 1;
        out += @as(f64, @floatFromInt(same)) * 0.1 * (1 - out);
    }
    return if (out < least orelse 0) 0 else out;
}

// Hashes and encodings

fn hashed(comptime H: type) fn (*Evaluator, []const u8) RowError![]const u8 {
    return struct {
        fn f(ev: *Evaluator, value: []const u8) RowError![]const u8 {
            var digest: [H.digest_length]u8 = undefined;
            H.hash(value, &digest, .{});
            try ev.text.appendSlice(ev.arena, &std.fmt.bytesToHex(digest, .lower));
            return ev.text.items;
        }
    }.f;
}
pub const sha1 = hashed(std.crypto.hash.Sha1);
pub const sha256 = hashed(std.crypto.hash.sha2.Sha256);

pub fn hexText(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    try ev.text.print(ev.arena, "{X}", .{value});
    return ev.text.items;
}
pub fn hexNumber(ev: *Evaluator, value: i64) RowError![]const u8 {
    try ev.text.print(ev.arena, "{X}", .{@as(u64, @bitCast(value))});
    return ev.text.items;
}
/// A first digit may stand alone.
pub fn unhex(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    var rest = value;
    if (rest.len % 2 == 1) {
        try ev.text.append(ev.arena, digit(rest[0], 16) orelse return badDigit(ev, rest[0]));
        rest = rest[1..];
    }
    var i: usize = 0;
    while (i < rest.len) : (i += 2) {
        const high = digit(rest[i], 16) orelse return badDigit(ev, rest[i]);
        const low = digit(rest[i + 1], 16) orelse return badDigit(ev, rest[i + 1]);
        try ev.text.append(ev.arena, high * 16 + low);
    }
    return ev.text.items;
}
fn digit(c: u8, base: u8) ?u8 {
    return std.fmt.charToDigit(c, base) catch null;
}
fn badDigit(ev: *Evaluator, c: u8) RowError {
    return wrong(ev, "'{f}' is no digit", .{std.zig.fmtString(&.{c})});
}
pub fn binaryText(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    for (value) |c| try ev.text.print(ev.arena, "{b:0>8}", .{c});
    return ev.text.items;
}
pub fn binaryNumber(ev: *Evaluator, value: i64) RowError![]const u8 {
    try ev.text.print(ev.arena, "{b}", .{@as(u64, @bitCast(value))});
    return ev.text.items;
}
pub fn toBase64(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    const encoder = std.base64.standard.Encoder;
    const out = try ev.text.addManyAsSlice(ev.arena, encoder.calcSize(value.len));
    return encoder.encode(out, value);
}
pub fn fromBase64(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(value) catch return wrong(ev, "this is not base64", .{});
    const out = try ev.text.addManyAsSlice(ev.arena, size);
    decoder.decode(out, value) catch return wrong(ev, "this is not base64", .{});
    return out;
}
pub fn encode(_: *Evaluator, value: []const u8) []const u8 {
    return value;
}
pub fn decode(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    if (!std.unicode.utf8ValidateSlice(value)) return wrong(ev, "these bytes are not UTF-8", .{});
    return value;
}
pub fn urlEncode(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    for (value) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try ev.text.append(ev.arena, c),
        else => try ev.text.print(ev.arena, "%{X:0>2}", .{c}),
    };
    return ev.text.items;
}
/// A % without two digits stays as it is.
pub fn urlDecode(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (value[i] == '%' and i + 2 < value.len) if (digit(value[i + 1], 16)) |high| if (digit(value[i + 2], 16)) |low| {
            try ev.text.append(ev.arena, high * 16 + low);
            i += 2;
            continue;
        };
        try ev.text.append(ev.arena, value[i]);
    }
    if (!std.unicode.utf8ValidateSlice(ev.text.items)) return wrong(ev, "the decoded bytes are not UTF-8", .{});
    return ev.text.items;
}

// Text

pub fn bitLength(_: *Evaluator, value: []const u8) i64 {
    return @as(i64, @intCast(value.len)) * 8;
}
pub fn unicode(_: *Evaluator, value: []const u8) i32 {
    if (value.len == 0) return -1;
    return std.unicode.utf8Decode(value[0..text.step(value)]) catch -1;
}
/// Letters of `from` become those at the same place in `to`, or go
pub fn translate(ev: *Evaluator, value: []const u8, from: []const u8, to: []const u8) RowError![]const u8 {
    var i: usize = 0;
    while (i < value.len) {
        const letter = value[i..][0..text.step(value[i..])];
        i += letter.len;
        var a: usize = 0;
        var b: usize = 0;
        const with: []const u8 = while (a < from.len) {
            const other = from[a..][0..text.step(from[a..])];
            const by = if (b < to.len) to[b..][0..text.step(to[b..])] else "";
            if (std.mem.eql(u8, letter, other)) break by;
            a += other.len;
            b += by.len;
        } else letter;
        try ev.text.appendSlice(ev.arena, with);
    }
    return ev.text.items;
}
/// So that a regular expression means the text itself
pub fn escapePattern(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    for (value) |c| {
        if (c == 0) {
            try ev.text.appendSlice(ev.arena, "\\x00");
            continue;
        }
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c < 0x80) try ev.text.append(ev.arena, '\\');
        try ev.text.append(ev.arena, c);
    }
    return ev.text.items;
}

fn bytesAs(ev: *Evaluator, bytes: i64, base: u64, names: []const []const u8) RowError![]const u8 {
    if (bytes < 0) try ev.text.append(ev.arena, '-');
    const n: u64 = @abs(bytes);
    var unit: u64 = 1;
    var k: usize = 0;
    while (k + 1 < names.len and n / unit >= base) : (k += 1) unit *= base;
    if (k == 0) {
        try ev.text.print(ev.arena, "{d} {s}", .{ n, if (n == 1) "byte" else "bytes" });
    } else {
        // One digit, cut off, from whole ones of the unit below
        try ev.text.print(ev.arena, "{d}.{d} {s}", .{ n / unit, n / (unit / base) % base * 10 / base, names[k] });
    }
    return ev.text.items;
}
pub fn formatBytes(ev: *Evaluator, bytes: i64) RowError![]const u8 {
    return bytesAs(ev, bytes, 1024, &.{ "", "KiB", "MiB", "GiB", "TiB", "PiB" });
}
pub fn formatDecimalBytes(ev: *Evaluator, bytes: i64) RowError![]const u8 {
    return bytesAs(ev, bytes, 1000, &.{ "", "kB", "MB", "GB", "TB", "PB" });
}

fn lastSlash(path: []const u8) ?usize {
    return std.mem.lastIndexOfAny(u8, path, "/\\");
}
/// With true as the second argument, without the extension
pub fn fileName(_: *Evaluator, path: []const u8, without: ?bool) []const u8 {
    const name = if (lastSlash(path)) |i| path[i + 1 ..] else path;
    if (!(without orelse false)) return name;
    return if (std.mem.lastIndexOfScalar(u8, name, '.')) |i| name[0..i] else name;
}

test "distances" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var ev: Evaluator = undefined;
    ev.arena = arena_state.allocator();
    ev.text = .empty;
    for ([_]struct { []const u8, []const u8, i64, i64 }{
        .{ "", "", 0, 0 },     .{ "", "abc", 3, 3 },   .{ "kitten", "sitting", 3, 3 },
        .{ "äb", "bä", 2, 1 },
        .{ "ab", "ba", 2, 1 }, .{ "ca", "abc", 3, 2 },
    }) |case| {
        try std.testing.expectEqual(case[2], try levenshtein(&ev, case[0], case[1]));
        try std.testing.expectEqual(case[3], try damerauLevenshtein(&ev, case[0], case[1]));
        try std.testing.expectEqual(case[3], try damerauLevenshtein(&ev, case[1], case[0]));
    }
    try std.testing.expectEqual(0, try jaroSimilarity(&ev, "aaaaaaaaaaaab", "b", null));
    try std.testing.expectApproxEqAbs(0.9444444, try jaroSimilarity(&ev, "martha", "marhta", null), 1e-6);
    try std.testing.expectApproxEqAbs(0.9611111, try jaroWinkler(&ev, "martha", "marhta", null), 1e-6);
}
