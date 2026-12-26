//! A text of one or more lines that is being typed. It knows nothing of the
//! terminal but its size, and draws itself as text with escape sequences.

const std = @import("std");
const width = @import("width.zig");
const Key = @import("keys.zig").Key;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const prompt = "scalake> ";
const more = "      -> ";
const tab_width = 4;

pub const Size = struct { columns: usize = 80, rows: usize = 24 };

pub const Editor = struct {
    gpa: Allocator,
    text: std.ArrayList(u8) = .empty,
    /// In bytes, before a character that takes cells
    cursor: usize = 0,
    /// Earlier texts, the newest last
    entries: []const []const u8 = &.{},
    /// Which of them is shown. Their count for the text that is new.
    at: usize = 0,
    /// The new text while an entry is shown
    draft: std.ArrayList(u8) = .empty,
    pasting: bool = false,
    /// The row of the cursor in what was drawn last
    drawn_row: usize = 0,

    pub const Action = enum { draw, none, submit, complete, cancel, end, clear_screen };

    pub fn deinit(e: *Editor) void {
        e.text.deinit(e.gpa);
        e.draft.deinit(e.gpa);
    }

    pub fn start(e: *Editor, entries: []const []const u8) void {
        e.text.clearRetainingCapacity();
        e.draft.clearRetainingCapacity();
        e.entries = entries;
        e.at = entries.len;
        e.cursor = 0;
        e.pasting = false;
        e.drawn_row = 0;
    }

    pub fn feed(e: *Editor, key: Key) Allocator.Error!Action {
        if (e.pasting) {
            switch (key) {
                .paste_end => e.pasting = false,
                .char => |c| if (!width.isUnsafe(c)) try e.insertCharacter(c),
                .enter => try e.insert("\n"),
                .tab => try e.insert("\t"),
                else => {},
            }
            return .draw;
        }
        switch (key) {
            .char => |c| if (!width.isUnsafe(c)) try e.insertCharacter(c),
            .enter => return .submit,
            .tab => return .complete,
            .paste_start => e.pasting = true,
            .paste_end, .other => return .none,
            .backspace => e.remove(e.before(e.cursor), e.cursor),
            .delete => e.remove(e.cursor, e.after(e.cursor)),
            .left => e.cursor = e.before(e.cursor),
            .right => e.cursor = e.after(e.cursor),
            .home => e.cursor = e.lineStart(),
            .end => e.cursor = e.lineEnd(),
            .word_left => e.cursor = e.wordStart(),
            .word_right => e.cursor = e.wordEnd(),
            .delete_word => e.remove(e.wordStart(), e.cursor),
            .up => try e.up(),
            .down => try e.down(),
            .ctrl => |c| switch (c) {
                'a' => e.cursor = e.lineStart(),
                'b' => e.cursor = e.before(e.cursor),
                'c' => return .cancel,
                'd' => if (e.text.items.len == 0) return .end else e.remove(e.cursor, e.after(e.cursor)),
                'e' => e.cursor = e.lineEnd(),
                'f' => e.cursor = e.after(e.cursor),
                'k' => {
                    // At the end of a line, the next one joins it
                    const end = e.lineEnd();
                    e.remove(e.cursor, if (end == e.cursor) @min(end + 1, e.text.items.len) else end);
                },
                'l' => return .clear_screen,
                'n' => try e.down(),
                'p' => try e.up(),
                'u' => e.remove(e.lineStart(), e.cursor),
                'w' => e.remove(e.wordStart(), e.cursor),
                else => return .none,
            },
        }
        return .draw;
    }

    pub fn insert(e: *Editor, bytes: []const u8) Allocator.Error!void {
        try e.text.insertSlice(e.gpa, e.cursor, bytes);
        e.cursor += bytes.len;
    }
    fn insertCharacter(e: *Editor, c: u21) Allocator.Error!void {
        var buffer: [4]u8 = undefined;
        try e.insert(buffer[0 .. std.unicode.utf8Encode(c, &buffer) catch return]);
    }
    /// Leaves the cursor at `from`
    pub fn remove(e: *Editor, from: usize, to: usize) void {
        e.text.replaceRangeAssumeCapacity(from, to - from, "");
        e.cursor = from;
    }

    fn character(e: *const Editor, i: usize) width.Character {
        var characters: width.Characters = .{ .text = e.text.items, .i = i };
        return characters.next().?;
    }
    /// A character and the marks on it are one step
    fn after(e: *const Editor, from: usize) usize {
        if (from == e.text.items.len) return from;
        var i = from + e.character(from).bytes.len;
        while (i < e.text.items.len) {
            const c = e.character(i);
            if (width.of(c.value) > 0) break;
            i += c.bytes.len;
        }
        return i;
    }
    fn before(e: *const Editor, from: usize) usize {
        var i = from;
        while (i > 0) {
            i -= 1;
            while (i > 0 and e.text.items[i] & 0xc0 == 0x80) i -= 1;
            if (width.of(e.character(i).value) > 0) break;
        }
        return i;
    }

    fn lineStart(e: *const Editor) usize {
        return if (std.mem.lastIndexOfScalar(u8, e.text.items[0..e.cursor], '\n')) |i| i + 1 else 0;
    }
    fn lineEnd(e: *const Editor) usize {
        return std.mem.indexOfScalarPos(u8, e.text.items, e.cursor, '\n') orelse e.text.items.len;
    }
    fn isWord(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_' or c >= 0x80;
    }
    fn wordStart(e: *const Editor) usize {
        var i = e.cursor;
        while (i > 0 and !isWord(e.text.items[i - 1])) i -= 1;
        while (i > 0 and isWord(e.text.items[i - 1])) i -= 1;
        return i;
    }
    fn wordEnd(e: *const Editor) usize {
        var i = e.cursor;
        while (i < e.text.items.len and !isWord(e.text.items[i])) i += 1;
        while (i < e.text.items.len and isWord(e.text.items[i])) i += 1;
        return i;
    }

    /// To the line above, or from the first line to the entry before
    fn up(e: *Editor) Allocator.Error!void {
        const line = e.lineStart();
        if (line > 0) {
            const steps = e.stepsTo(line);
            e.cursor = line - 1;
            e.cursor = e.lineStart();
            return e.goOn(steps);
        }
        if (e.at == 0) return;
        if (e.at == e.entries.len) {
            e.draft.clearRetainingCapacity();
            try e.draft.appendSlice(e.gpa, e.text.items);
        }
        try e.show(e.at - 1);
    }
    fn down(e: *Editor) Allocator.Error!void {
        const end = e.lineEnd();
        if (end < e.text.items.len) {
            const steps = e.stepsTo(e.lineStart());
            e.cursor = end + 1;
            return e.goOn(steps);
        }
        if (e.at < e.entries.len) try e.show(e.at + 1);
    }
    fn stepsTo(e: *const Editor, line: usize) usize {
        var steps: usize = 0;
        var i = line;
        while (i < e.cursor) : (steps += 1) i = e.after(i);
        return steps;
    }
    fn goOn(e: *Editor, steps: usize) void {
        const end = e.lineEnd();
        for (0..steps) |_| if (e.cursor < end) {
            e.cursor = e.after(e.cursor);
        };
    }
    fn show(e: *Editor, at: usize) Allocator.Error!void {
        const text = if (at == e.entries.len) e.draft.items else e.entries[at];
        try e.text.ensureTotalCapacity(e.gpa, text.len);
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(text);
        e.at = at;
        e.cursor = text.len;
    }

    const Row = struct { start: usize, end: usize, lead: []const u8 };

    /// Replaces what was drawn last. If all rows do not fit, those around the
    /// cursor show. `finally` leaves the cursor below the whole text.
    pub fn draw(e: *Editor, w: *Writer, size: Size, how: enum { editing, finally }) (Allocator.Error || Writer.Error)!void {
        const columns = @max(size.columns, 20);
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(e.gpa);
        var row: Row = .{ .start = 0, .end = 0, .lead = prompt };
        var column = prompt.len;
        var cursor_row: usize = 0;
        var cursor_column: usize = 0;
        var characters: width.Characters = .{ .text = e.text.items };
        while (true) {
            const i = characters.i;
            const next = characters.next();
            const cells = if (next) |c| cellsOf(c.value) else 0;
            // The cursor behind a full row stands in the next one
            if (column + cells > columns or (next == null and column == columns)) {
                row.end = i;
                try rows.append(e.gpa, row);
                row = .{ .start = i, .end = i, .lead = "" };
                column = 0;
            }
            if (i == e.cursor) {
                cursor_row = rows.items.len;
                cursor_column = column;
            }
            const c = next orelse break;
            if (c.value == '\n') {
                row.end = i;
                try rows.append(e.gpa, row);
                row = .{ .start = characters.i, .end = 0, .lead = more };
                column = more.len;
            } else column += cells;
        }
        row.end = e.text.items.len;
        try rows.append(e.gpa, row);

        const height = @max(size.rows, 2);
        const all = rows.items.len;
        const top = if (how == .finally or all <= height) 0 else @min(cursor_row -| height / 2, all - height);
        const visible = if (how == .finally) rows.items else rows.items[top..@min(all, top + height)];

        try w.writeAll("\x1b[?25l");
        if (e.drawn_row > 0) try w.print("\x1b[{d}A", .{e.drawn_row});
        try w.writeAll("\r\x1b[J");
        for (visible, 0..) |r, k| {
            if (k > 0) try w.writeAll("\r\n");
            try w.writeAll(r.lead);
            var tabs = std.mem.splitScalar(u8, e.text.items[r.start..r.end], '\t');
            try w.writeAll(tabs.first());
            while (tabs.next()) |part| {
                try w.splatByteAll(' ', tab_width);
                try w.writeAll(part);
            }
        }
        if (how == .finally) {
            e.drawn_row = 0;
            return w.writeAll("\r\n\x1b[?25h");
        }
        e.drawn_row = cursor_row - top;
        const below = visible.len - 1 - e.drawn_row;
        if (below > 0) try w.print("\x1b[{d}A", .{below});
        try w.writeByte('\r');
        if (cursor_column > 0) try w.print("\x1b[{d}C", .{cursor_column});
        try w.writeAll("\x1b[?25h");
    }

    fn cellsOf(c: u21) usize {
        return switch (c) {
            '\t' => tab_width,
            '\n' => 0,
            else => width.of(c),
        };
    }
};

const testing = std.testing;

fn typed(e: *Editor, bytes: []const u8) !void {
    const keys = @import("keys.zig");
    var i: usize = 0;
    while (keys.first(bytes[i..])) |found| : (i += found.length) _ = try e.feed(found.key);
}

test "editing" {
    const left = "\x1b[D";
    const up = "\x1b[A";
    const down = "\x1b[B";
    const cases = [_]struct { []const u8, []const u8, usize }{
        .{ "abc" ++ left ++ "\x7fd", "adc", 2 },
        .{ "abc def" ++ "\x17", "abc ", 4 },
        .{ "abc def\x01\x1b[1;5C!", "abc! def", 4 },
        .{ "ab\x01\x0b", "", 0 },
        .{ "e\u{301}x" ++ left ++ left ++ "a", "ae\u{301}x", 1 },
        .{ "日本\x7f", "日", 3 },
        .{ "\x1b[200~a\r\tb\x1b[31m\x01\x1b[201~c", "a\n\tbc", 5 },
        // The same place in the line above, or its end
        .{ "\x1b[200~ab\rcdef\x1b[201~" ++ up ++ "X", "abX\ncdef", 3 },
        .{ "\x1b[200~abcd\rc\x1b[201~" ++ up ++ "X" ++ down ++ "Y", "aXbcd\ncY", 8 },
        // At the end of a line Ctrl+K joins the next
        .{ "\x1b[200~ab\rcd\x1b[201~" ++ up ++ "\x05\x0b", "abcd", 2 },
        .{ up ++ up ++ up, "one", 3 },
        .{ "new" ++ up ++ "!" ++ down, "new", 3 },
        .{ up ++ "!", "two\nlines!", 10 },
    };
    for (cases) |case| {
        var e: Editor = .{ .gpa = testing.allocator };
        defer e.deinit();
        e.start(&.{ "one", "two\nlines" });
        try typed(&e, case[0]);
        try testing.expectEqualStrings(case[1], e.text.items);
        try testing.expectEqual(case[2], e.cursor);
    }
}

test "any keys leave whole characters, and any size can be drawn" {
    var prng: std.Random.DefaultPrng = .init(19);
    const random = prng.random();
    const some = [_]Key{
        .{ .char = 'a' },
        .{ .char = '日' },
        .{ .char = 0x301 },
        .{ .char = ' ' },
        .enter,
        .backspace,
        .delete,
        .left,
        .right,
        .up,
        .down,
        .home,
        .end,
        .word_left,
        .word_right,
        .delete_word,
        .paste_start,
        .paste_end,
        .tab,
        .{ .ctrl = 'k' },
        .{ .ctrl = 'u' },
        .{ .ctrl = 'w' },
    };
    for (0..200) |_| {
        var e: Editor = .{ .gpa = testing.allocator };
        defer e.deinit();
        e.start(&.{ "one", "two\nlines" });
        for (0..200) |_| {
            _ = try e.feed(some[random.uintLessThan(usize, some.len)]);
            try testing.expect(std.unicode.utf8ValidateSlice(e.text.items));
            try testing.expect(e.cursor <= e.text.items.len);
            try testing.expect(e.cursor == e.text.items.len or e.text.items[e.cursor] & 0xc0 != 0x80);
            var buffer: [4096]u8 = undefined;
            var w: Writer.Discarding = .init(&buffer);
            const size: Size = .{ .columns = random.uintLessThan(usize, 40), .rows = random.uintLessThan(usize, 6) };
            try e.draw(&w.writer, size, .editing);
            try testing.expect(e.drawn_row < @max(size.rows, 2));
        }
    }
}
