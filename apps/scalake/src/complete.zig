//! What Tab can put behind the cursor.

const std = @import("std");
const plan = @import("plan");
const sql = @import("sql");
const files = @import("files");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Found = struct {
    /// Where the text begins that the words replace
    from: usize,
    /// Sorted, each once
    words: []const []const u8,
};

pub fn find(arena: Allocator, io: Io, commands: []const []const u8, text: []const u8, cursor: usize) Allocator.Error!Found {
    const before = text[0..cursor];
    if (quoteBefore(before)) |quote| return path(arena, io, before, quote + 1);
    if (before.len > 0 and before[0] == '.') return ofWords(arena, before, 0, &.{commands});

    var from = cursor;
    while (from > 0 and (std.ascii.isAlphanumeric(before[from - 1]) or before[from - 1] == '_')) from -= 1;
    if (from == cursor) return .{ .from = from, .words = &.{} };
    var functions: std.ArrayList([]const u8) = .empty;
    for (plan.functions.all) |f| if (std.ascii.isAlphabetic(f.name[0])) try functions.append(arena, f.name);
    return ofWords(arena, before, from, &.{ std.meta.fieldNames(sql.token.Keyword), functions.items, files.function_names });
}

/// The quote that is open at the end
fn quoteBefore(before: []const u8) ?usize {
    var lexer: sql.token.Lexer = .{ .s = before };
    while (true) {
        const t = lexer.next() catch {
            const start = lexer.fault.span.start;
            if (start < before.len and before[start] == '\'') return start;
            if (lexer.i >= before.len) return null;
            continue;
        };
        if (t.kind == .end) return null;
    }
}

/// In capitals if the word was begun so
fn ofWords(arena: Allocator, before: []const u8, from: usize, lists: []const []const []const u8) Allocator.Error!Found {
    const begun = before[from..];
    const upper = std.ascii.isUpper(begun[0]) and std.ascii.isUpper(begun[begun.len - 1]);
    var words: std.ArrayList([]const u8) = .empty;
    for (lists) |list| for (list) |word| {
        if (!std.ascii.startsWithIgnoreCase(word, begun)) continue;
        try words.append(arena, if (upper) try std.ascii.allocUpperString(arena, word) else word);
    };
    return .{ .from = from, .words = sorted(words.items) };
}

fn sorted(words: [][]const u8) []const []const u8 {
    std.mem.sortUnstable([]const u8, words, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    var n: usize = 0;
    for (words) |word| {
        if (n > 0 and std.mem.eql(u8, words[n - 1], word)) continue;
        words[n] = word;
        n += 1;
    }
    return words[0..n];
}

/// Files and folders of this machine
fn path(arena: Allocator, io: Io, before: []const u8, start: usize) Allocator.Error!Found {
    const written = before[start..];
    const from = start + if (std.mem.lastIndexOfScalar(u8, written, '/')) |i| i + 1 else 0;
    const folder = try std.mem.replaceOwned(u8, arena, before[start..from], "''", "'");
    const begun = try std.mem.replaceOwned(u8, arena, before[from..], "''", "'");
    var words: std.ArrayList([]const u8) = .empty;
    const nothing: Found = .{ .from = from, .words = &.{} };
    var dir = Io.Dir.cwd().openDir(io, if (folder.len == 0) "." else folder, .{ .iterate = true }) catch return nothing;
    defer dir.close(io);
    var entries = dir.iterate();
    while (entries.next(io) catch null) |entry| {
        if (!std.mem.startsWith(u8, entry.name, begun)) continue;
        if (entry.name[0] == '.' and begun.len == 0) continue;
        // It would have to be typed, too
        if (!isPlain(entry.name)) continue;
        const kind = if (entry.kind == .sym_link or entry.kind == .unknown)
            (dir.statFile(io, entry.name, .{}) catch continue).kind
        else
            entry.kind;
        const name = try std.mem.replaceOwned(u8, arena, entry.name, "'", "''");
        try words.append(arena, try std.mem.concat(arena, u8, &.{ name, if (kind == .directory) "/" else "'" }));
    }
    return .{ .from = from, .words = sorted(words.items) };
}

fn isPlain(name: []const u8) bool {
    const width = @import("width.zig");
    var characters: width.Characters = .{ .text = name };
    while (characters.next()) |c| if (c.value == 0xfffd or width.isUnsafe(c.value)) return false;
    return true;
}

/// What all words start with
pub fn common(words: []const []const u8) []const u8 {
    var length = words[0].len;
    for (words[1..]) |word| length = std.mem.indexOfDiff(u8, words[0][0..length], word) orelse length;
    while (length > 0 and length < words[0].len and words[0][length] & 0xc0 == 0x80) length -= 1;
    return words[0][0..length];
}

/// Whether Enter can run it: it is empty, a command, or ends with a semicolon
pub fn isWhole(text: []const u8) bool {
    const trimmed = std.mem.trim(u8, text, " \t\n");
    if (trimmed.len == 0 or trimmed[0] == '.') return true;
    var lexer: sql.token.Lexer = .{ .s = text };
    var last: sql.token.Kind = .end;
    while (true) {
        const t = lexer.next() catch {
            last = .end;
            continue;
        };
        if (t.kind == .end) return last == .@";";
        last = t.kind;
    }
}

test "words, commands and files" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const commands = [_][]const u8{ ".export", ".help" };
    for ([_]struct { []const u8, usize, []const u8 }{
        .{ "select recur", 7, "recursive" },
        .{ "RECUR", 0, "RECURSIVE" },
        .{ ".e", 0, ".export" },
        .{ "select * from read_parq", 14, "read_parquet" },
        .{ "select 'a' || recur", 14, "recursive" },
    }) |case| {
        const found = try find(arena, testing.io, &commands, case[0], case[0].len);
        try testing.expectEqual(1, found.words.len);
        try testing.expectEqual(case[1], found.from);
        try testing.expectEqualStrings(case[2], found.words[0]);
    }
    try testing.expectEqualStrings("ab", common(&.{ "abc", "abd", "ab" }));
    for ([_][]const u8{ "", ".help", "select 1;", "select 1; -- done", "a;\n" }) |text| try testing.expect(isWhole(text));
    for ([_][]const u8{ "select 1", "select ';", "/* ;", "select 1; select" }) |text| try testing.expect(!isWhole(text));
}
