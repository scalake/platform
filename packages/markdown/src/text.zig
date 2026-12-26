//! What characters are, and how they are written in Markdown.

const std = @import("std");
const Allocator = std.mem.Allocator;

const entities = @embedFile("tables/entities.txt");
const folds = @embedFile("tables/folds.txt");
const punctuation = @embedFile("tables/punctuation.bin");

/// Finds `key` in sorted lines of a key, a space and a value.
fn find(table: []const u8, key: []const u8) ?[]const u8 {
    var low: usize = 0;
    var high = table.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const start = if (std.mem.lastIndexOfScalar(u8, table[low..middle], '\n')) |i| low + i + 1 else low;
        const end = std.mem.indexOfScalarPos(u8, table, start, '\n').?;
        const space = std.mem.indexOfScalarPos(u8, table, start, ' ').?;
        switch (std.mem.order(u8, table[start..space], key)) {
            .eq => return table[space + 1 .. end],
            .lt => low = end + 1,
            .gt => high = start,
        }
    }
    return null;
}

pub fn isSpace(c: u21) bool {
    return switch (c) {
        ' ', '\t', '\n', 0x0c, '\r', 0xa0, 0x1680, 0x2000...0x200a, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}

pub fn isAsciiPunctuation(c: u8) bool {
    return switch (c) {
        '!'...'/', ':'...'@', '['...'`', '{'...'~' => true,
        else => false,
    };
}

pub fn isPunctuation(c: u21) bool {
    if (c < 0x80) return isAsciiPunctuation(@intCast(c));
    var low: usize = 0;
    var high = punctuation.len / 8;
    while (low < high) {
        const middle = low + (high - low) / 2;
        const range = punctuation[middle * 8 ..][0..8];
        if (c < std.mem.readInt(u32, range[0..4], .little)) {
            high = middle;
        } else if (c > std.mem.readInt(u32, range[4..8], .little)) {
            low = middle + 1;
        } else return true;
    }
    return false;
}

pub const Entity = struct { length: usize, buffer: [8]u8, size: usize };

/// The entity that `s` begins with, at its `&`.
pub fn entity(s: []const u8) ?Entity {
    const end = std.mem.indexOfScalarPos(u8, s[0..@min(s.len, 40)], 0, ';') orelse return null;
    const name = s[1..end];
    if (name.len == 0) return null;
    var result: Entity = .{ .length = end + 1, .buffer = undefined, .size = 0 };
    if (name[0] != '#') {
        const value = if (std.mem.eql(u8, name, "NewLine")) "\n" else find(entities, name) orelse return null;
        @memcpy(result.buffer[0..value.len], value);
        result.size = value.len;
        return result;
    }
    const is_hex = name.len > 1 and (name[1] == 'x' or name[1] == 'X');
    const digits = name[if (is_hex) 2 else 1..];
    if (digits.len == 0 or digits.len > @as(usize, if (is_hex) 6 else 7)) return null;
    for (digits) |c| if (!(if (is_hex) std.ascii.isHex(c) else std.ascii.isDigit(c))) return null;
    const n = std.fmt.parseInt(u32, digits, if (is_hex) 16 else 10) catch unreachable;
    const is_valid = n != 0 and n <= 0x10ffff and !(n >= 0xd800 and n < 0xe000);
    result.size = std.unicode.utf8Encode(if (is_valid) @intCast(n) else 0xfffd, &result.buffer) catch unreachable;
    return result;
}

/// Resolves backslashes and entities.
pub fn unescape(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, s, "\\&") == null) return s;
    var out: std.ArrayList(u8) = try .initCapacity(arena, s.len);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == '\\' and i + 1 < s.len and isAsciiPunctuation(s[i + 1])) {
            try out.append(arena, s[i + 1]);
            i += 2;
        } else if (s[i] == '&') {
            if (entity(s[i..])) |e| {
                try out.appendSlice(arena, e.buffer[0..e.size]);
                i += e.length;
            } else {
                try out.append(arena, '&');
                i += 1;
            }
        } else {
            try out.append(arena, s[i]);
            i += 1;
        }
    }
    return out.items;
}

/// Labels of links match without regard to case and the amount of space.
pub fn normalizeLabel(arena: Allocator, label: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, label, " \t\r\n");
    while (words.next()) |word| {
        if (out.items.len > 0) try out.append(arena, ' ');
        var i: usize = 0;
        while (i < word.len) {
            const n = std.unicode.utf8ByteSequenceLength(word[i]) catch unreachable;
            const c = word[i..][0..n];
            if (n == 1) try out.append(arena, std.ascii.toLower(c[0])) else try out.appendSlice(arena, find(folds, c) orelse c);
            i += n;
        }
    }
    return out.items;
}

test "tables" {
    try std.testing.expectEqualStrings("Æ", entity("&AElig;").?.buffer[0..2]);
    try std.testing.expectEqualStrings("\u{200c}", entity("&zwnj;x").?.buffer[0..3]);
    try std.testing.expectEqual(2, entity("&NotEqualTilde;").?.size - 3);
    try std.testing.expectEqual(null, entity("&nosuch;"));
    try std.testing.expectEqual(1, entity("&#35;").?.size);
    try std.testing.expect(isPunctuation(0x20ac) and isPunctuation(0x201c) and !isPunctuation(0xe9));
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("strasse ἀγω", try normalizeLabel(arena.allocator(), " STRAẞE\n ἈΓΩ "));
}
