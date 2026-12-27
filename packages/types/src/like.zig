//! LIKE, and the case of letters.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Bytes of the character at the start of `text`. Text is valid UTF-8, but
/// nothing breaks if it is not.
pub fn step(text: []const u8) usize {
    return @min(text.len, std.unicode.utf8ByteSequenceLength(text[0]) catch 1);
}

pub fn countCharacters(text: []const u8) usize {
    var n: usize = 0;
    // Every byte but those that continue a character
    for (text) |c| n += @intFromBool(c & 0xc0 != 0x80);
    return n;
}

/// The position after `count` characters
pub fn skip(text: []const u8, count: usize) usize {
    if (count >= text.len) return text.len;
    var i: usize = 0;
    var left = count;
    while (left > 0 and i < text.len) : (left -= 1) i += step(text[i..]);
    return i;
}

/// Whether a pattern ends with its escape character, which escapes nothing.
pub fn endsWithEscape(pattern: []const u8, escape: []const u8) bool {
    if (escape.len == 0) return false;
    var i: usize = 0;
    while (i < pattern.len) {
        if (std.mem.startsWith(u8, pattern[i..], escape)) {
            i += escape.len;
            if (i >= pattern.len) return true;
        }
        i += step(pattern[i..]);
    }
    return false;
}

/// The patterns of a shell: `*`, `?`, `[a-c]`, `[!a]` and `\`. As in DuckDB.
pub fn glob(text: []const u8, pattern: []const u8) bool {
    var t: usize = 0;
    var p: usize = 0;
    // Where to go on after the last star if it takes one character more
    var star: ?usize = null;
    var from: usize = 0;
    while (true) {
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            star = p;
            from = t;
            continue;
        }
        if (t == text.len) return p == pattern.len;
        const n = step(text[t..]);
        if (globOne(text[t..][0..n], pattern[p..])) |used| {
            t += n;
            p += used;
        } else {
            p = star orelse return false;
            from += step(text[from..]);
            t = from;
        }
    }
}

/// The bytes of the pattern that took this character. Null if it does not fit.
fn globOne(character: []const u8, pattern: []const u8) ?usize {
    if (pattern.len == 0) return null;
    switch (pattern[0]) {
        '?' => return 1,
        '[' => {
            var i: usize = 1;
            const negated = i < pattern.len and pattern[i] == '!';
            i += @intFromBool(negated);
            const start = i;
            var found = false;
            // A bracket that comes first is one of the characters
            while (i < pattern.len and (pattern[i] != ']' or i == start)) {
                const low = step(pattern[i..]);
                const dash = i + low;
                if (dash + 1 < pattern.len and pattern[dash] == '-' and pattern[dash + 1] != ']') {
                    const high = step(pattern[dash + 1 ..]);
                    // The order of UTF-8 is that of the characters
                    if (!std.mem.lessThan(u8, character, pattern[i..dash]) and !std.mem.lessThan(u8, pattern[dash + 1 ..][0..high], character)) found = true;
                    i = dash + 1 + high;
                } else {
                    if (std.mem.eql(u8, character, pattern[i..dash])) found = true;
                    i = dash;
                }
            }
            if (i >= pattern.len or found == negated) return null;
            return i + 1;
        },
        '\\' => return if (pattern.len > 1 and std.mem.startsWith(u8, pattern[1..], character)) 1 + character.len else null,
        else => return if (std.mem.startsWith(u8, pattern, character)) character.len else null,
    }
}

/// `%` is any text, `_` one character. `escape` is one character or empty.
/// Takes at most |text| * |pattern| steps.
pub fn like(text: []const u8, pattern: []const u8, escape: []const u8) bool {
    var t: usize = 0;
    var p: usize = 0;
    // Where to go on when what follows the last % does not match
    var retry: ?struct { t: usize, p: usize } = null;
    while (true) {
        if (p < pattern.len) {
            const escaped = escape.len > 0 and std.mem.startsWith(u8, pattern[p..], escape) and p + escape.len < pattern.len;
            if (!escaped and pattern[p] == '%') {
                p += 1;
                if (p == pattern.len) return true;
                retry = .{ .t = t, .p = p };
                continue;
            }
            if (t < text.len) {
                const from = if (escaped) p + escape.len else p;
                const n = step(pattern[from..]);
                const m = step(text[t..]);
                if (!escaped and pattern[p] == '_' or std.mem.eql(u8, pattern[from..][0..n], text[t..][0..m])) {
                    p = from + n;
                    t += m;
                    continue;
                }
            }
        } else if (t == text.len) return true;
        const r = &(retry orelse return false);
        if (r.t >= text.len) return false;
        r.t += step(text[r.t..]);
        t = r.t;
        p = r.p;
    }
}

/// A pattern that is asked of many texts. Only of `%` and characters: null if there
/// is a `_`.
pub const Pattern = struct {
    /// What the text starts and ends with, and what it has in between, in this order
    first: []const u8,
    last: []const u8 = "",
    middle: []const []const u8 = &.{},
    /// Without a `%` it is the whole text.
    is_open: bool = false,

    pub fn of(arena: Allocator, pattern: []const u8) Allocator.Error!?Pattern {
        if (std.mem.indexOfScalar(u8, pattern, '_') != null) return null;
        const from = std.mem.indexOfScalar(u8, pattern, '%') orelse return .{ .first = pattern };
        const to = std.mem.lastIndexOfScalar(u8, pattern, '%').?;
        var middle: std.ArrayList([]const u8) = .empty;
        var parts = std.mem.tokenizeScalar(u8, pattern[from..to], '%');
        while (parts.next()) |part| try middle.append(arena, part);
        return .{ .first = pattern[0..from], .last = pattern[to + 1 ..], .middle = middle.items, .is_open = true };
    }

    /// Characters are the same if their bytes are, and none starts within another.
    pub fn fits(p: Pattern, text: []const u8) bool {
        if (!p.is_open) return std.mem.eql(u8, text, p.first);
        if (text.len < p.first.len + p.last.len) return false;
        if (!std.mem.startsWith(u8, text, p.first) or !std.mem.endsWith(u8, text, p.last)) return false;
        var rest = text[p.first.len .. text.len - p.last.len];
        for (p.middle) |part| rest = rest[(find(rest, part) orelse return false) + part.len ..];
        return true;
    }
};

/// Where `wanted` is first, which has a byte at least. Looks for its first and last
/// byte in 16 places at once.
pub fn find(text: []const u8, wanted: []const u8) ?usize {
    const n = 16;
    const Block = @Vector(n, u8);
    if (text.len < wanted.len) return null;
    const places = text.len - wanted.len + 1;
    const last = wanted.len - 1;
    if (places < n) {
        for (0..places) |i| {
            if (text[i] == wanted[0] and text[i + last] == wanted[last] and std.mem.eql(u8, text[i..][0..wanted.len], wanted)) return i;
        }
        return null;
    }
    const a: Block = @splat(wanted[0]);
    const b: Block = @splat(wanted[last]);
    var i: usize = 0;
    while (true) {
        const x: Block = text[i..][0..n].*;
        const y: Block = text[i + last ..][0..n].*;
        var both: u16 = @as(u16, @bitCast(x == a)) & @as(u16, @bitCast(y == b));
        while (both != 0) : (both &= both - 1) {
            const at = i + @ctz(both);
            if (std.mem.eql(u8, text[at..][0..wanted.len], wanted)) return at;
        }
        if (i + n == places) return null;
        // The last ones again, with some that were asked before
        i = @min(i + n, places - n);
    }
}

test "a prepared pattern fits what LIKE does" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var fitting: usize = 0;
    for (0..60_000) |_| {
        var text: [80]u8 = undefined;
        var pattern: [12]u8 = undefined;
        const t = text[0..random.uintAtMost(usize, text.len)];
        const p = pattern[0..random.uintAtMost(usize, pattern.len)];
        for (t) |*c| c.* = "aabc"[random.uintLessThan(usize, 4)];
        for (p) |*c| c.* = "aabc%%"[random.uintLessThan(usize, 6)];
        const does = like(t, p, "");
        try std.testing.expectEqual(does, (try Pattern.of(arena_state.allocator(), p)).?.fits(t));
        if (p.len > 0) try std.testing.expectEqual(std.mem.indexOf(u8, t, p), find(t, p));
        fitting += @intFromBool(does);
    }
    try std.testing.expect(fitting > 5000);
    try std.testing.expectEqual(null, try Pattern.of(arena_state.allocator(), "a_%"));
}

const table = @embedFile("case.bin");
pub const Case = enum { lower, upper };

fn readTable(at: usize) u32 {
    return std.mem.readInt(u32, table[at * 4 ..][0..4], .little);
}

fn change(letter: u21, to: Case) u21 {
    if (letter < 128) return if (to == .lower) std.ascii.toLower(@intCast(letter)) else std.ascii.toUpper(@intCast(letter));
    const skipped = if (to == .lower) 0 else 1 + 2 * readTable(0);
    var low: usize = 0;
    var high: usize = readTable(skipped);
    while (low < high) {
        const middle = low + (high - low) / 2;
        const found = readTable(skipped + 1 + 2 * middle);
        if (found == letter) return @intCast(readTable(skipped + 2 + 2 * middle));
        if (found < letter) low = middle + 1 else high = middle;
    }
    return letter;
}

/// Every letter outside of ASCII with the one that it becomes in another case
pub const Pairs = struct {
    to: Case = .lower,
    i: usize = 0,

    pub fn next(p: *Pairs) ?[2]u21 {
        const skipped = if (p.to == .lower) 0 else 1 + 2 * readTable(0);
        if (p.i == readTable(skipped)) {
            if (p.to == .upper) return null;
            p.* = .{ .to = .upper };
            return p.next();
        }
        defer p.i += 1;
        return .{ @intCast(readTable(skipped + 1 + 2 * p.i)), @intCast(readTable(skipped + 2 + 2 * p.i)) };
    }
};

pub fn changeCase(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8, to: Case) Allocator.Error!void {
    try out.ensureUnusedCapacity(gpa, text.len);
    var i: usize = 0;
    while (i < text.len) {
        const n = step(text[i..]);
        if (n == 1) {
            try out.append(gpa, if (to == .lower) std.ascii.toLower(text[i]) else std.ascii.toUpper(text[i]));
        } else if (std.unicode.utf8Decode(text[i..][0..n])) |letter| {
            var buffer: [4]u8 = undefined;
            const m = std.unicode.utf8Encode(change(letter, to), &buffer) catch unreachable;
            try out.appendSlice(gpa, buffer[0..m]);
        } else |_| try out.appendSlice(gpa, text[i..][0..n]);
        i += n;
    }
}

test like {
    const yes = .{ .{ "", "" }, .{ "", "%" }, .{ "abc", "a%" }, .{ "abc", "%b%" }, .{ "aäb", "a_b" }, .{ "ababac", "%abac" }, .{ "a%", "a$%" }, .{ "a_b", "a$_b" }, .{ "$", "$$" }, .{ "xyz", "%%z" } };
    const no = .{ .{ "a", "" }, .{ "", "_" }, .{ "abc", "a" }, .{ "ab", "a$%" }, .{ "ä", "__" }, .{ "axb", "a$_b" }, .{ "abab", "%abac" } };
    inline for (yes) |c| try std.testing.expect(like(c[0], c[1], "$"));
    inline for (no) |c| try std.testing.expect(!like(c[0], c[1], "$"));
    // Not exponential
    try std.testing.expect(!like("a" ** 5000, "%a" ** 200 ++ "b", ""));
}
