//! How characters show in a terminal.

const std = @import("std");
const Writer = std.Io.Writer;

const Range = struct { u21, u21 };

/// Combining marks, joiners and variation selectors
const none = [_]Range{
    .{ 0x300, 0x36f },     .{ 0x483, 0x489 },   .{ 0x591, 0x5bd },   .{ 0x610, 0x61a },   .{ 0x64b, 0x65f },
    .{ 0x670, 0x670 },     .{ 0x6d6, 0x6dc },   .{ 0x6df, 0x6e4 },   .{ 0x900, 0x902 },   .{ 0x93c, 0x93c },
    .{ 0x941, 0x948 },     .{ 0x94d, 0x94d },   .{ 0xe31, 0xe31 },   .{ 0xe34, 0xe3a },   .{ 0xe47, 0xe4e },
    .{ 0x1ab0, 0x1aff },   .{ 0x1dc0, 0x1dff }, .{ 0x200b, 0x200f }, .{ 0x2060, 0x2064 }, .{ 0x20d0, 0x20f0 },
    .{ 0x302a, 0x302d },   .{ 0x3099, 0x309a }, .{ 0xfe00, 0xfe0f }, .{ 0xfe20, 0xfe2f }, .{ 0xfeff, 0xfeff },
    .{ 0xe0100, 0xe01ef },
};

/// East Asian wide characters and emoji
const two = [_]Range{
    .{ 0x1100, 0x115f },   .{ 0x231a, 0x231b },   .{ 0x23e9, 0x23ec },   .{ 0x23f0, 0x23f0 },   .{ 0x23f3, 0x23f3 },
    .{ 0x25fd, 0x25fe },   .{ 0x2614, 0x2615 },   .{ 0x2648, 0x2653 },   .{ 0x267f, 0x267f },   .{ 0x2693, 0x2693 },
    .{ 0x26a1, 0x26a1 },   .{ 0x26aa, 0x26ab },   .{ 0x26bd, 0x26be },   .{ 0x26c4, 0x26c5 },   .{ 0x26ce, 0x26ce },
    .{ 0x26d4, 0x26d4 },   .{ 0x26ea, 0x26ea },   .{ 0x26f2, 0x26f3 },   .{ 0x26f5, 0x26f5 },   .{ 0x26fa, 0x26fa },
    .{ 0x26fd, 0x26fd },   .{ 0x2705, 0x2705 },   .{ 0x270a, 0x270b },   .{ 0x2728, 0x2728 },   .{ 0x274c, 0x274c },
    .{ 0x274e, 0x274e },   .{ 0x2753, 0x2755 },   .{ 0x2757, 0x2757 },   .{ 0x2795, 0x2797 },   .{ 0x27b0, 0x27b0 },
    .{ 0x27bf, 0x27bf },   .{ 0x2b1b, 0x2b1c },   .{ 0x2b50, 0x2b50 },   .{ 0x2b55, 0x2b55 },   .{ 0x2e80, 0x303e },
    .{ 0x3041, 0xa4cf },   .{ 0xa960, 0xa97c },   .{ 0xac00, 0xd7a3 },   .{ 0xf900, 0xfaff },   .{ 0xfe30, 0xfe6f },
    .{ 0xff00, 0xff60 },   .{ 0xffe0, 0xffe6 },   .{ 0x16fe0, 0x18df2 }, .{ 0x1b000, 0x1b2fb }, .{ 0x1f004, 0x1f004 },
    .{ 0x1f0cf, 0x1f0cf }, .{ 0x1f18e, 0x1f18e }, .{ 0x1f191, 0x1f19a }, .{ 0x1f200, 0x1f320 }, .{ 0x1f32d, 0x1f335 },
    .{ 0x1f337, 0x1f37c }, .{ 0x1f37e, 0x1f393 }, .{ 0x1f3a0, 0x1f3ca }, .{ 0x1f3cf, 0x1f3d3 }, .{ 0x1f3e0, 0x1f3f0 },
    .{ 0x1f3f4, 0x1f3f4 }, .{ 0x1f3f8, 0x1f43e }, .{ 0x1f440, 0x1f440 }, .{ 0x1f442, 0x1f4fc }, .{ 0x1f4ff, 0x1f53d },
    .{ 0x1f54b, 0x1f567 }, .{ 0x1f57a, 0x1f57a }, .{ 0x1f595, 0x1f596 }, .{ 0x1f5a4, 0x1f5a4 }, .{ 0x1f5fb, 0x1f64f },
    .{ 0x1f680, 0x1f6c5 }, .{ 0x1f6cc, 0x1f6cc }, .{ 0x1f6d0, 0x1f6d2 }, .{ 0x1f6d5, 0x1f6d7 }, .{ 0x1f6dc, 0x1f6df },
    .{ 0x1f6eb, 0x1f6ec }, .{ 0x1f6f4, 0x1f6fc }, .{ 0x1f7e0, 0x1f7f0 }, .{ 0x1f90c, 0x1f9ff }, .{ 0x1fa70, 0x1faff },
    .{ 0x20000, 0x3fffd },
};

fn within(ranges: []const Range, c: u21) bool {
    var low: usize = 0;
    var high = ranges.len;
    while (low < high) {
        const middle = (low + high) / 2;
        if (c < ranges[middle][0]) high = middle else if (c > ranges[middle][1]) low = middle + 1 else return true;
    }
    return false;
}

/// The cells that a character takes
pub fn of(c: u21) usize {
    if (c < 0x300) return 1;
    return if (within(&none, c)) 0 else if (within(&two, c)) 2 else 1;
}

/// Control characters, and those that change the direction of the text around them
pub fn isUnsafe(c: u21) bool {
    return switch (c) {
        0...0x1f, 0x7f...0x9f, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => true,
        else => false,
    };
}

pub const Character = struct {
    /// U+FFFD for bytes that are not UTF-8
    value: u21,
    bytes: []const u8,
};

pub const Characters = struct {
    text: []const u8,
    i: usize = 0,

    pub fn next(self: *Characters) ?Character {
        if (self.i >= self.text.len) return null;
        const start = self.i;
        // 0 for a byte that starts no character
        const length = std.unicode.utf8ByteSequenceLength(self.text[start]) catch 0;
        const end = start + length;
        const value: ?u21 = if (length == 0 or end > self.text.len) null else std.unicode.utf8Decode(self.text[start..end]) catch null;
        self.i = if (value == null) start + 1 else end;
        return .{ .value = value orelse 0xfffd, .bytes = self.text[start..self.i] };
    }
};

/// Text of unknown origin for a terminal. What could steer the terminal is escaped.
pub fn writeSafe(w: *Writer, text: []const u8, keep: enum { lines, nothing }) Writer.Error!void {
    var characters: Characters = .{ .text = text };
    while (characters.next()) |c| {
        if (!isUnsafe(c.value)) {
            if (c.value == 0xfffd) try w.writeAll("\u{fffd}") else try w.writeAll(c.bytes);
        } else switch (c.value) {
            '\n' => try w.writeAll(if (keep == .lines) "\n" else "\\n"),
            '\t' => try w.writeAll(if (keep == .lines) "\t" else "\\t"),
            '\r' => try w.writeAll("\\r"),
            else => |v| if (v < 0x80) try w.print("\\x{x:0>2}", .{v}) else try w.print("\\u{{{x}}}", .{v}),
        }
    }
}

test "what could steer a terminal is escaped" {
    var buffer: [200]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try writeSafe(&w, "a\x1b[2J\n\u{9b}é\u{202e}\xff\xe3\x81", .nothing);
    try std.testing.expectEqualStrings("a\\x1b[2J\\n\\u{9b}é\\u{202e}\u{fffd}\u{fffd}\u{fffd}", w.buffered());
}

test "widths" {
    for ([_]struct { u21, usize }{ .{ 'a', 1 }, .{ 'é', 1 }, .{ 0x301, 0 }, .{ '日', 2 }, .{ '🦆', 2 }, .{ '│', 1 }, .{ '한', 2 } }) |case| {
        try std.testing.expectEqual(case[1], of(case[0]));
    }
    // The search needs them in order
    for ([_][]const Range{ &none, &two }) |ranges| for (ranges[1..], ranges[0 .. ranges.len - 1]) |r, before| {
        try std.testing.expect(before[0] <= before[1] and before[1] < r[0]);
    };
}
