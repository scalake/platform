//! Turns the bytes of a terminal into keys.

const std = @import("std");

pub const Key = union(enum) {
    char: u21,
    /// 'a' for Ctrl+A
    ctrl: u8,
    enter,
    tab,
    backspace,
    delete,
    left,
    right,
    up,
    down,
    home,
    end,
    word_left,
    word_right,
    delete_word,
    paste_start,
    paste_end,
    /// Nothing that we know
    other,
};

pub const Found = struct { key: Key, length: usize };

/// The first key. Null if more bytes are needed.
pub fn first(bytes: []const u8) ?Found {
    if (bytes.len == 0) return null;
    switch (bytes[0]) {
        '\r', '\n' => return .{ .key = .enter, .length = 1 },
        '\t' => return .{ .key = .tab, .length = 1 },
        0x7f, 0x08 => return .{ .key = .backspace, .length = 1 },
        0x1b => return escape(bytes),
        0x01...0x07, 0x0b, 0x0c, 0x0e...0x1a => |c| return .{ .key = .{ .ctrl = c + 'a' - 1 }, .length = 1 },
        0x00, 0x1c...0x1f => return .{ .key = .other, .length = 1 },
        else => {},
    }
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .key = .other, .length = 1 };
    if (bytes.len < length) return null;
    const c = std.unicode.utf8Decode(bytes[0..length]) catch return .{ .key = .other, .length = 1 };
    return .{ .key = .{ .char = c }, .length = length };
}

fn escape(bytes: []const u8) ?Found {
    if (bytes.len < 2) return null;
    switch (bytes[1]) {
        '[' => {},
        'O' => {
            if (bytes.len < 3) return null;
            return .{ .key = letter(bytes[2], false), .length = 3 };
        },
        'b' => return .{ .key = .word_left, .length = 2 },
        'f' => return .{ .key = .word_right, .length = 2 },
        0x7f, 0x08 => return .{ .key = .delete_word, .length = 2 },
        // Two escapes: the second may start a key
        0x1b => return .{ .key = .other, .length = 1 },
        else => return .{ .key = .other, .length = 2 },
    }
    const end = for (bytes[2..], 2..) |c, i| {
        if (c >= 0x40 and c <= 0x7e) break i;
        // No sequence has such a byte
        if (c < 0x20 or c > 0x7e) return .{ .key = .other, .length = i };
    } else return if (bytes.len > 32) .{ .key = .other, .length = bytes.len } else null;
    const arguments = bytes[2..end];
    if (bytes[end] != '~') {
        // ;5 is Ctrl, ;3 is Alt
        const by_word = std.mem.endsWith(u8, arguments, ";5") or std.mem.endsWith(u8, arguments, ";3");
        return .{ .key = letter(bytes[end], by_word), .length = end + 1 };
    }
    const names: std.StaticStringMap(Key) = .initComptime(.{
        .{ "1", .home },          .{ "7", .home },        .{ "4", .end }, .{ "8", .end }, .{ "3", .delete },
        .{ "200", .paste_start }, .{ "201", .paste_end },
    });
    return .{ .key = names.get(arguments) orelse .other, .length = end + 1 };
}

fn letter(c: u8, by_word: bool) Key {
    return switch (c) {
        'A' => .up,
        'B' => .down,
        'C' => if (by_word) .word_right else .right,
        'D' => if (by_word) .word_left else .left,
        'H' => .home,
        'F' => .end,
        else => .other,
    };
}

test "keys, also when their bytes come one at a time" {
    const cases = [_]struct { []const u8, Key }{
        .{ "a", .{ .char = 'a' } },
        .{ "é", .{ .char = 'é' } },
        .{ "🦆", .{ .char = '🦆' } },
        .{ "\x01", .{ .ctrl = 'a' } },
        .{ "\x1b[A", .up },
        .{ "\x1bOB", .down },
        .{ "\x1b[1;5C", .word_right },
        .{ "\x1b[3~", .delete },
        .{ "\x1b[200~", .paste_start },
        .{ "\x1bb", .word_left },
        .{ "\x1b[99;99u", .other },
        .{ "\x7f", .backspace },
    };
    for (cases) |case| {
        for (0..case[0].len) |n| try std.testing.expectEqual(null, first(case[0][0..n]));
        const found = first(case[0]).?;
        try std.testing.expectEqual(case[1], found.key);
        try std.testing.expectEqual(case[0].len, found.length);
    }
}

test "any bytes end" {
    var prng: std.Random.DefaultPrng = .init(19);
    var bytes: [64]u8 = undefined;
    for (0..20_000) |_| {
        prng.random().bytes(&bytes);
        if (prng.random().boolean()) @memcpy(bytes[0..2], "\x1b[");
        var i: usize = 0;
        while (first(bytes[i..])) |found| {
            try std.testing.expect(found.length > 0);
            i += found.length;
        }
        try std.testing.expect(bytes.len - i < 40);
    }
}
