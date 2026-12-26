//! Parses the text of a paragraph or heading, for its links and plain text.
//! Follows the algorithm in the appendix of the CommonMark specification.

const std = @import("std");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;

pub const Target = struct { url: []const u8, title: []const u8 };
pub const References = std.StringHashMapUnmanaged(Target);

pub const Link = struct {
    url: []const u8,
    title: []const u8,
    /// Without markup. For an image its description.
    text: []const u8,
    is_image: bool,
    /// Where it begins in the source
    at: usize,
};

/// A piece of the text, in order
const Item = struct {
    text: []const u8 = "",
    /// For `*` and `_`: how many are left
    count: usize = 0,
};

const Delimiter = struct {
    item: usize,
    c: u8,
    left: usize,
    original: usize,
    can_open: bool,
    can_close: bool,
    previous: ?usize,
    next: ?usize = null,
};

const Bracket = struct {
    item: usize,
    /// Of the `[` in the source
    at: usize,
    /// The last delimiter before it
    delimiter: ?usize,
    is_image: bool,
    active: bool = true,
    /// Another bracket opens after it
    has_inner: bool = false,
};

const Found = struct { target: Target, first: usize, last: usize, is_image: bool, at: usize };

pub const Result = struct { text: []const u8, links: []const Link };

pub fn parse(arena: Allocator, source: []const u8, references: *const References) Allocator.Error!Result {
    var p: Parser = .{ .arena = arena, .s = source, .references = references };
    while (p.i < source.len) try p.step();
    p.emphasis(null);

    // Links are found when they end. The table has them where they begin.
    std.mem.sort(Found, p.found.items, {}, struct {
        fn before(_: void, a: Found, b: Found) bool {
            return a.at < b.at;
        }
    }.before);
    var links: std.ArrayList(Link) = try .initCapacity(arena, p.found.items.len);
    var image_end: usize = 0;
    for (p.found.items) |f| {
        // The description of an image is only text
        if (f.last <= image_end) continue;
        if (f.is_image) image_end = f.last;
        links.appendAssumeCapacity(.{
            .url = f.target.url,
            .title = f.target.title,
            .text = try p.plain(p.items.items[f.first..f.last]),
            .is_image = f.is_image,
            .at = f.at,
        });
    }
    return .{ .text = try p.plain(p.items.items), .links = links.items };
}

const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    references: *const References,
    items: std.ArrayList(Item) = .empty,
    delimiters: std.ArrayList(Delimiter) = .empty,
    top: ?usize = null,
    brackets: std.ArrayList(Bracket) = .empty,
    /// All brackets before this one are inactive
    inactive: usize = 0,
    found: std.ArrayList(Found) = .empty,
    /// The last run of backticks of each length, once one was looked for
    ticks: ?std.AutoHashMapUnmanaged(usize, usize) = null,
    /// Ends of raw HTML that do not come any more
    missing: std.EnumSet(End) = .empty,

    const End = enum { comment, instruction, declaration, cdata };

    /// Of `*` and `_`, in the source order
    fn plain(p: *Parser, items: []const Item) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (items) |item| {
            try out.appendSlice(p.arena, item.text[0..if (item.count > 0) @min(item.count, item.text.len) else item.text.len]);
        }
        return out.items;
    }

    fn peek(p: *const Parser) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }

    fn add(p: *Parser, s: []const u8) Allocator.Error!void {
        try p.items.append(p.arena, .{ .text = s });
    }

    fn step(p: *Parser) Allocator.Error!void {
        switch (p.s[p.i]) {
            '\n' => try p.newline(),
            '\\' => {
                p.i += 1;
                if (p.peek() == '\n') {
                    try p.newline();
                } else if (p.i < p.s.len and text.isAsciiPunctuation(p.s[p.i])) {
                    try p.add(p.s[p.i..][0..1]);
                    p.i += 1;
                } else try p.add("\\");
            },
            '`' => try p.code(),
            '*', '_' => |c| try p.delimiter(c),
            '[' => try p.open(false),
            '!' => if (p.i + 1 < p.s.len and p.s[p.i + 1] == '[') {
                p.i += 1;
                try p.open(true);
            } else {
                p.i += 1;
                try p.add("!");
            },
            ']' => try p.close(),
            '<' => {
                if (try p.autolink()) return;
                if (p.html()) |end| p.i = end else {
                    p.i += 1;
                    try p.add("<");
                }
            },
            '&' => if (text.entity(p.s[p.i..])) |e| {
                p.i += e.length;
                try p.add(try p.arena.dupe(u8, e.buffer[0..e.size]));
            } else {
                p.i += 1;
                try p.add("&");
            },
            else => {
                const end = std.mem.indexOfAnyPos(u8, p.s, p.i, "\n\\`*_[]!<&") orelse p.s.len;
                try p.add(p.s[p.i..end]);
                p.i = end;
            },
        }
    }

    /// Ends of lines become a space. Those around them go.
    fn newline(p: *Parser) Allocator.Error!void {
        if (p.items.items.len > 0) {
            const last = &p.items.items[p.items.items.len - 1];
            // Only what was a space in the source, not `&#32;`
            const is_source = last.text.len > 0 and @intFromPtr(last.text.ptr) + last.text.len == @intFromPtr(p.s.ptr) + p.i;
            if (is_source and last.count == 0) last.text = std.mem.trimEnd(u8, last.text, " ");
        }
        try p.add(" ");
        p.i += 1;
        while (p.peek() == ' ') p.i += 1;
    }

    fn runLength(s: []const u8, start: usize, c: u8) usize {
        var i = start;
        while (i < s.len and s[i] == c) i += 1;
        return i - start;
    }

    fn code(p: *Parser) Allocator.Error!void {
        const start = p.i;
        const n = runLength(p.s, start, '`');
        p.i += n;
        if (p.ticks == null) {
            p.ticks = .empty;
            var i = start;
            while (std.mem.indexOfScalarPos(u8, p.s, i, '`')) |at| {
                const length = runLength(p.s, at, '`');
                try p.ticks.?.put(p.arena, length, at);
                i = at + length;
            }
        }
        if ((p.ticks.?.get(n) orelse 0) <= start) return p.add(p.s[start..p.i]);
        var i = p.i;
        const end = while (true) {
            const at = std.mem.indexOfScalarPos(u8, p.s, i, '`').?;
            const length = runLength(p.s, at, '`');
            if (length == n) break at;
            i = at + length;
        };
        const content = try p.arena.dupe(u8, p.s[p.i..end]);
        std.mem.replaceScalar(u8, content, '\n', ' ');
        const is_padded = content.len > 2 and content[0] == ' ' and content[content.len - 1] == ' ' and std.mem.indexOfNone(u8, content, " ") != null;
        try p.add(if (is_padded) content[1 .. content.len - 1] else content);
        p.i = end + n;
    }

    fn delimiter(p: *Parser, c: u8) Allocator.Error!void {
        const start = p.i;
        const n = runLength(p.s, start, c);
        p.i += n;
        const before = charBefore(p.s, start);
        const after = charAt(p.s, p.i);
        const space_after = text.isSpace(after);
        const space_before = text.isSpace(before);
        const mark_after = text.isPunctuation(after);
        const mark_before = text.isPunctuation(before);
        const left = !space_after and (!mark_after or space_before or mark_before);
        const right = !space_before and (!mark_before or space_after or mark_after);
        const index = p.delimiters.items.len;
        try p.delimiters.append(p.arena, .{
            .item = p.items.items.len,
            .c = c,
            .left = n,
            .original = n,
            .can_open = left and (c == '*' or !right or mark_before),
            .can_close = right and (c == '*' or !left or mark_after),
            .previous = p.top,
        });
        try p.items.append(p.arena, .{ .text = p.s[start..p.i], .count = n });
        if (p.top) |top| p.delimiters.items[top].next = index;
        p.top = index;
    }

    fn remove(p: *Parser, index: usize) void {
        const d = p.delimiters.items[index];
        if (d.previous) |i| p.delimiters.items[i].next = d.next;
        if (d.next) |i| p.delimiters.items[i].previous = d.previous else p.top = d.previous;
    }

    /// Pairs the delimiters after `bottom` and forgets them.
    fn emphasis(p: *Parser, bottom: ?usize) void {
        const all = p.delimiters.items;
        const low: isize = if (bottom) |b| @intCast(b) else -1;
        var lowest: [2][2][3]isize = @splat(@splat(@splat(low)));
        var closer = p.top;
        while (closer) |i| {
            const previous = all[i].previous orelse break;
            if (@as(isize, @intCast(previous)) <= low) break;
            closer = previous;
        }
        if (closer) |i| if (@as(isize, @intCast(i)) <= low) {
            closer = null;
        };
        while (closer) |ci| {
            const close_ = &all[ci];
            if (!close_.can_close) {
                closer = close_.next;
                continue;
            }
            const limit = &lowest[@intFromBool(close_.c == '*')][@intFromBool(close_.can_open)][close_.original % 3];
            var opener = close_.previous;
            const oi = while (opener) |i| : (opener = all[i].previous) {
                if (@as(isize, @intCast(i)) <= limit.*) break null;
                const o = all[i];
                const is_odd = (close_.can_open or o.can_close) and close_.original % 3 != 0 and (o.original + close_.original) % 3 == 0;
                if (o.c == close_.c and o.can_open and !is_odd) break i;
            } else null;
            if (oi) |index| {
                const open_ = &all[index];
                const n: usize = if (close_.left >= 2 and open_.left >= 2) 2 else 1;
                for ([_]*Delimiter{ open_, close_ }) |d| {
                    d.left -= n;
                    const item = &p.items.items[d.item];
                    item.count = d.left;
                    if (d.left == 0) item.text = "";
                }
                // What is between them can match nothing outside
                open_.next = ci;
                close_.previous = index;
                if (open_.left == 0) p.remove(index);
                if (close_.left == 0) {
                    closer = close_.next;
                    p.remove(ci);
                }
            } else {
                closer = close_.next;
                limit.* = if (close_.previous) |i| @intCast(i) else -1;
                if (!close_.can_open) p.remove(ci);
            }
        }
        while (p.top) |i| {
            if (@as(isize, @intCast(i)) <= low) break;
            p.remove(i);
        }
    }

    fn open(p: *Parser, is_image: bool) Allocator.Error!void {
        if (p.brackets.items.len > 0) p.brackets.items[p.brackets.items.len - 1].has_inner = true;
        try p.brackets.append(p.arena, .{ .item = p.items.items.len, .at = p.i, .delimiter = p.top, .is_image = is_image });
        try p.add(if (is_image) "![" else "[");
        p.i += 1;
    }

    fn close(p: *Parser) Allocator.Error!void {
        p.i += 1;
        const after = p.i;
        const opener = p.brackets.getLastOrNull() orelse return p.add("]");
        const index = p.brackets.items.len - 1;
        if (!opener.is_image and (index < p.inactive or !opener.active)) {
            p.brackets.items.len = index;
            p.inactive = @min(p.inactive, index);
            return p.add("]");
        }
        const target = try p.destination() orelse blk: {
            p.i = after;
            const label = labelLength(p.s[after..]);
            p.i += label;
            const name = if (label > 2) p.s[after..p.i] else if (!opener.has_inner and after - opener.at <= 1001) p.s[opener.at..after] else break :blk null;
            break :blk p.references.get(try text.normalizeLabel(p.arena, name[1 .. name.len - 1]));
        } orelse {
            p.i = after;
            p.brackets.items.len = index;
            p.inactive = @min(p.inactive, index);
            return p.add("]");
        };
        try p.found.append(p.arena, .{
            .target = target,
            .first = opener.item + 1,
            .last = p.items.items.len,
            .is_image = opener.is_image,
            .at = opener.at - @intFromBool(opener.is_image),
        });
        p.items.items[opener.item].text = "";
        p.emphasis(opener.delimiter);
        p.brackets.items.len = index;
        // No links in links
        p.inactive = if (opener.is_image) @min(p.inactive, index) else index;
    }

    /// `(url "title")`
    fn destination(p: *Parser) Allocator.Error!?Target {
        if (p.peek() != '(') return null;
        p.i += 1;
        p.skipSpace();
        const url = linkUrl(p.s, &p.i) orelse return null;
        const end = p.i;
        p.skipSpace();
        const title = if (p.i > end) linkTitle(p.s, &p.i) else null;
        p.skipSpace();
        if (p.peek() != ')') return null;
        p.i += 1;
        return .{ .url = try text.unescape(p.arena, url), .title = try text.unescape(p.arena, title orelse "") };
    }

    fn skipSpace(p: *Parser) void {
        p.i = skipSpaceAndLine(p.s, p.i);
    }

    fn autolink(p: *Parser) Allocator.Error!bool {
        const start = p.i + 1;
        const end = std.mem.indexOfAnyPos(u8, p.s, start, "<> \t\n") orelse return false;
        if (p.s[end] != '>') return false;
        const s = p.s[start..end];
        for (s) |c| if (c < 0x20 or c == 0x7f) return false;
        const is_url = isUrl(s);
        if (!is_url and !isEmail(s)) return false;
        const url = if (is_url) s else try std.mem.concat(p.arena, u8, &.{ "mailto:", s });
        try p.found.append(p.arena, .{
            .target = .{ .url = url, .title = "" },
            .first = p.items.items.len,
            .last = p.items.items.len + 1,
            .is_image = false,
            .at = p.i,
        });
        try p.add(s);
        p.i = end + 1;
        return true;
    }

    /// Where the raw HTML ends that begins here.
    fn html(p: *Parser) ?usize {
        const s = p.s[p.i..];
        if (std.mem.startsWith(u8, s, "<!--")) {
            if (std.mem.startsWith(u8, s[4..], ">")) return p.i + 5;
            if (std.mem.startsWith(u8, s[4..], "->")) return p.i + 6;
            return p.until(.comment, 4, "-->");
        }
        if (std.mem.startsWith(u8, s, "<?")) return p.until(.instruction, 2, "?>");
        if (std.mem.startsWith(u8, s, "<![CDATA[")) return p.until(.cdata, 9, "]]>");
        if (s.len > 2 and s[1] == '!' and std.ascii.isAlphabetic(s[2])) return p.until(.declaration, 2, ">");
        return if (tag(s)) |n| p.i + n else null;
    }

    fn until(p: *Parser, kind: End, skip: usize, end: []const u8) ?usize {
        if (p.missing.contains(kind)) return null;
        if (std.mem.indexOfPos(u8, p.s, p.i + skip, end)) |at| return at + end.len;
        p.missing.insert(kind);
        return null;
    }
};

fn charAt(s: []const u8, i: usize) u21 {
    if (i >= s.len) return '\n';
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch unreachable;
    return std.unicode.utf8Decode(s[i..][0..n]) catch unreachable;
}

fn charBefore(s: []const u8, end: usize) u21 {
    if (end == 0) return '\n';
    var i = end - 1;
    while (s[i] & 0xc0 == 0x80) i -= 1;
    return charAt(s, i);
}

pub fn skipSpaceAndLine(s: []const u8, start: usize) usize {
    var i = start;
    var lines: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        ' ', '\t' => {},
        '\n' => {
            if (lines == 1) break;
            lines += 1;
        },
        else => break,
    };
    return i;
}

/// The length of `[label]`, or 0.
pub fn labelLength(s: []const u8) usize {
    if (s.len == 0 or s[0] != '[') return 0;
    var i: usize = 1;
    while (i < s.len and i <= 1000) : (i += 1) switch (s[i]) {
        '[' => return 0,
        ']' => return i + 1,
        '\\' => if (i + 1 < s.len and text.isAsciiPunctuation(s[i + 1])) {
            i += 1;
        },
        else => {},
    };
    return 0;
}

/// Reads a destination, still with its escapes.
pub fn linkUrl(s: []const u8, at: *usize) ?[]const u8 {
    var i = at.*;
    if (i < s.len and s[i] == '<') {
        i += 1;
        const start = i;
        while (i < s.len) : (i += 1) switch (s[i]) {
            '\n', '<' => return null,
            '>' => {
                at.* = i + 1;
                return s[start..i];
            },
            '\\' => if (i + 1 < s.len and text.isAsciiPunctuation(s[i + 1])) {
                i += 1;
            },
            else => {},
        };
        return null;
    }
    const start = i;
    var depth: usize = 0;
    while (i < s.len) : (i += 1) switch (s[i]) {
        '\\' => if (i + 1 < s.len and text.isAsciiPunctuation(s[i + 1])) {
            i += 1;
        },
        '(' => {
            depth += 1;
            if (depth > 32) return null; // like other parsers, or it takes too long
        },
        ')' => {
            if (depth == 0) break;
            depth -= 1;
        },
        0...0x20, 0x7f => break,
        else => {},
    };
    if (depth != 0) return null;
    if (i == start and (i == s.len or s[i] != ')')) return null;
    at.* = i;
    return s[start..i];
}

/// Reads a title, still with its escapes.
pub fn linkTitle(s: []const u8, at: *usize) ?[]const u8 {
    var i = at.*;
    if (i >= s.len) return null;
    const end: u8 = switch (s[i]) {
        '"', '\'' => |c| c,
        '(' => ')',
        else => return null,
    };
    i += 1;
    const start = i;
    while (i < s.len) : (i += 1) {
        if (s[i] == end) {
            at.* = i + 1;
            return s[start..i];
        }
        if (s[i] == '(' and end == ')') return null;
        if (s[i] == '\\' and i + 1 < s.len and text.isAsciiPunctuation(s[i + 1])) i += 1;
    }
    return null;
}

fn isUrl(s: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon < 2 or colon > 32 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s[0..colon]) |c| if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '.' and c != '-') return false;
    return true;
}

fn isEmail(s: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, s, '@') orelse return false;
    if (at == 0) return false;
    for (s[0..at]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".!#$%&'*+/=?^_`{|}~-", c) == null) return false;
    var labels = std.mem.splitScalar(u8, s[at + 1 ..], '.');
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    }
    return true;
}

fn skipWhite(s: []const u8, start: usize) usize {
    var i = start;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t' or s[i] == '\n')) i += 1;
    return i;
}

/// The length of the opening or closing tag that `s` begins with.
pub fn tag(s: []const u8) ?usize {
    var i: usize = 1;
    const is_closing = s.len > 1 and s[1] == '/';
    if (is_closing) i += 1;
    if (i >= s.len or !std.ascii.isAlphabetic(s[i])) return null;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '-')) i += 1;
    while (true) {
        const next = skipWhite(s, i);
        if (next >= s.len) return null;
        if (s[next] == '>') return next + 1;
        if (is_closing) return null;
        if (s[next] == '/') return if (next + 1 < s.len and s[next + 1] == '>') next + 2 else null;
        // An attribute, after a space
        if (next == i or !(std.ascii.isAlphabetic(s[next]) or s[next] == '_' or s[next] == ':')) return null;
        i = next;
        while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or std.mem.indexOfScalar(u8, "_.:-", s[i]) != null)) i += 1;
        const equals = skipWhite(s, i);
        if (equals >= s.len or s[equals] != '=') continue;
        i = skipWhite(s, equals + 1);
        if (i >= s.len) return null;
        if (s[i] == '"' or s[i] == '\'') {
            i = (std.mem.indexOfScalarPos(u8, s, i + 1, s[i]) orelse return null) + 1;
        } else {
            const start = i;
            while (i < s.len and s[i] > 0x20 and std.mem.indexOfScalar(u8, "\"'=<>`", s[i]) == null) i += 1;
            if (i == start) return null;
        }
    }
}
