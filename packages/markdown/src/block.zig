//! Parses the structure of a Markdown document, line by line. Follows the
//! algorithm in the appendix of the CommonMark specification.

const std = @import("std");
const inlines = @import("inline.zig");
const text = @import("text.zig");
const Allocator = std.mem.Allocator;

pub const Heading = struct { level: u8, text: []const u8, line: usize };
pub const Link = struct { url: []const u8, title: []const u8, text: []const u8, is_image: bool, line: usize };
pub const Code = struct {
    /// The first word of `info`
    language: []const u8,
    info: []const u8,
    code: []const u8,
    line: usize,
};

/// What a document has, in its order. Lines count from 1.
pub const Document = struct {
    headings: []const Heading,
    links: []const Link,
    code: []const Code,
};

/// Containers beyond this depth are text. No real document has them, and each
/// line looks at all.
const deepest = 200;

/// `source` must be UTF-8. `first_line` is the number of its first line.
pub fn parse(arena: Allocator, source: []const u8, first_line: usize) Allocator.Error!Document {
    var p: Parser = .{ .arena = arena, .number = first_line - 1 };
    try p.nodes.append(arena, .{ .kind = .document, .parent = 0, .line = first_line });
    var rest = source;
    while (rest.len > 0) {
        const end = std.mem.indexOfAny(u8, rest, "\r\n") orelse rest.len;
        var line = rest[0..end];
        rest = rest[@min(rest.len, if (std.mem.startsWith(u8, rest[end..], "\r\n")) end + 2 else end + 1)..];
        if (std.mem.indexOfScalar(u8, line, 0) != null) line = try std.mem.replaceOwned(u8, arena, line, "\x00", "\u{fffd}");
        try p.addLine(line);
    }
    while (p.tip != 0) try p.finalize(p.tip);

    var headings: std.ArrayList(Heading) = .empty;
    var links: std.ArrayList(Link) = .empty;
    var code: std.ArrayList(Code) = .empty;
    for (p.nodes.items) |node| {
        const content = node.content.items;
        switch (node.kind) {
            .paragraph, .heading => {
                const trimmed = std.mem.trim(u8, content, " \t\n");
                const start = @intFromPtr(trimmed.ptr) - @intFromPtr(content.ptr);
                const result = try inlines.parse(arena, trimmed, &p.references);
                if (node.kind == .heading) try headings.append(arena, .{ .level = node.level, .text = result.text, .line = node.line });
                var line = node.line + node.skipped_lines;
                var counted: usize = 0;
                for (result.links) |link| {
                    line += std.mem.count(u8, content[counted .. start + link.at], "\n");
                    counted = start + link.at;
                    try links.append(arena, .{ .url = link.url, .title = link.title, .text = link.text, .is_image = link.is_image, .line = line });
                }
            },
            .code => {
                const info = std.mem.trim(u8, node.info, " \t");
                const word = info[0 .. std.mem.indexOfAny(u8, info, " \t") orelse info.len];
                try code.append(arena, .{
                    .language = try text.unescape(arena, word),
                    .info = try text.unescape(arena, info),
                    .code = content,
                    .line = node.line,
                });
            },
            else => {},
        }
    }
    return .{ .headings = headings.items, .links = links.items, .code = code.items };
}

const Kind = enum { document, quote, list, item, paragraph, heading, code, html, rule, removed };

const Node = struct {
    kind: Kind,
    parent: usize,
    line: usize,
    open: bool = true,
    previous: ?usize = null,
    last_child: ?usize = null,
    content: std.ArrayList(u8) = .empty,
    /// Lines of link definitions that are no longer in `content`
    skipped_lines: usize = 0,
    /// Of a heading, or the kind of an HTML block
    level: u8 = 0,
    /// Of a fence; 0 for code that is indented
    fence: usize = 0,
    fence_char: u8 = 0,
    info: []const u8 = "",
    /// Of a fence or the marker of an item
    indent: usize = 0,
    padding: usize = 0,
    /// `-`, `+`, `*`, `.` or `)`
    marker: u8 = 0,
};

const Parser = struct {
    arena: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    references: inlines.References = .empty,
    /// The deepest open block
    tip: usize = 0,
    old_tip: usize = 0,
    last_matched: usize = 0,
    all_closed: bool = true,
    depth: usize = 0,
    number: usize,

    // The current line
    line: []const u8 = "",
    offset: usize = 0,
    column: usize = 0,
    /// The offset is at a tab of which some columns are used up
    in_tab: bool = false,
    next: usize = 0,
    next_column: usize = 0,
    indent: usize = 0,
    blank: bool = false,

    fn at(p: *const Parser, i: usize) u8 {
        return if (i < p.line.len) p.line[i] else 0;
    }

    fn findNext(p: *Parser) void {
        var i = p.offset;
        var columns = p.column;
        while (i < p.line.len) : (i += 1) switch (p.line[i]) {
            ' ' => columns += 1,
            '\t' => columns += 4 - columns % 4,
            else => break,
        };
        p.blank = i == p.line.len;
        p.next = i;
        p.next_column = columns;
        p.indent = columns - p.column;
    }

    fn advanceNext(p: *Parser) void {
        p.offset = p.next;
        p.column = p.next_column;
        p.in_tab = false;
    }

    fn advance(p: *Parser, count: usize, by_columns: bool) void {
        var n = count;
        while (n > 0 and p.offset < p.line.len) {
            if (p.line[p.offset] != '\t') {
                p.in_tab = false;
                p.offset += 1;
                p.column += 1;
                n -= 1;
                continue;
            }
            const width = 4 - p.column % 4;
            if (by_columns) {
                p.in_tab = width > n;
                const used = @min(n, width);
                p.column += used;
                if (!p.in_tab) p.offset += 1;
                n -= used;
            } else {
                p.in_tab = false;
                p.column += width;
                p.offset += 1;
                n -= 1;
            }
        }
    }

    fn isSpaceAt(p: *const Parser, i: usize) bool {
        return i < p.line.len and (p.line[i] == ' ' or p.line[i] == '\t');
    }

    fn node(p: *Parser, index: usize) *Node {
        return &p.nodes.items[index];
    }

    fn addLine(p: *Parser, line: []const u8) Allocator.Error!void {
        p.line = line;
        p.number += 1;
        p.offset = 0;
        p.column = 0;
        p.in_tab = false;
        p.old_tip = p.tip;
        var container: usize = 0;
        while (p.node(container).last_child) |child| {
            if (!p.node(child).open) break;
            p.findNext();
            switch (try p.continues(child)) {
                .yes => container = child,
                .no => break,
                .ended => return,
            }
        }
        p.all_closed = container == p.old_tip;
        p.last_matched = container;

        const kind = p.node(container).kind;
        var is_leaf = kind == .code or kind == .html;
        while (!is_leaf) {
            p.findNext();
            is_leaf = switch (try p.start(container)) {
                .none => break p.advanceNext(),
                .container => false,
                .leaf => true,
            };
            container = p.tip;
        }

        if (!p.all_closed and !p.blank and p.node(p.tip).kind == .paragraph) return p.append(p.tip); // a lazy line
        try p.closeUnmatched();
        switch (p.node(container).kind) {
            .paragraph, .code => try p.append(container),
            .html => {
                try p.append(container);
                if (closesHtml(p.node(container).level, line[p.offset..])) try p.finalize(container);
            },
            else => if (p.offset < line.len and !p.blank) {
                const paragraph = try p.add(.paragraph);
                p.advanceNext();
                try p.append(paragraph);
            },
        }
    }

    fn append(p: *Parser, index: usize) Allocator.Error!void {
        const content = &p.node(index).content;
        if (p.in_tab) {
            p.offset += 1;
            try content.appendNTimes(p.arena, ' ', 4 - p.column % 4);
        }
        try content.appendSlice(p.arena, p.line[p.offset..]);
        try content.append(p.arena, '\n');
    }

    fn add(p: *Parser, kind: Kind) Allocator.Error!usize {
        while (!canContain(p.node(p.tip).kind, kind)) try p.finalize(p.tip);
        const index = p.nodes.items.len;
        try p.nodes.append(p.arena, .{ .kind = kind, .parent = p.tip, .line = p.number, .previous = p.node(p.tip).last_child });
        p.node(p.tip).last_child = index;
        p.tip = index;
        p.depth += 1;
        return index;
    }

    fn canContain(parent: Kind, child: Kind) bool {
        return switch (parent) {
            .document, .quote, .item => child != .item,
            .list => child == .item,
            else => false,
        };
    }

    fn closeUnmatched(p: *Parser) Allocator.Error!void {
        if (p.all_closed) return;
        while (p.old_tip != p.last_matched) {
            const parent = p.node(p.old_tip).parent;
            try p.finalize(p.old_tip);
            p.old_tip = parent;
        }
        p.all_closed = true;
    }

    fn finalize(p: *Parser, index: usize) Allocator.Error!void {
        const n = p.node(index);
        n.open = false;
        p.tip = n.parent;
        p.depth -= 1;
        switch (n.kind) {
            .paragraph => {
                try p.takeReferences(index);
                if (std.mem.indexOfNone(u8, n.content.items, " \t\n") != null) return;
                n.kind = .removed;
                p.node(n.parent).last_child = n.previous;
            },
            .code => {
                const content = n.content.items;
                if (n.fence > 0) {
                    // The first line is what stands after the fence
                    const end = std.mem.indexOfScalar(u8, content, '\n').?;
                    n.info = content[0..end];
                    n.content.items = content[end + 1 ..];
                } else {
                    const end = if (std.mem.lastIndexOfNone(u8, content, " \t\n")) |i| std.mem.indexOfScalarPos(u8, content, i, '\n').? + 1 else 0;
                    n.content.items = content[0..end];
                }
            },
            else => {},
        }
    }

    /// Removes link definitions from the beginning of a paragraph.
    fn takeReferences(p: *Parser, index: usize) Allocator.Error!void {
        const n = p.node(index);
        while (std.mem.startsWith(u8, n.content.items, "[")) {
            const length = try p.reference(n.content.items) orelse return;
            n.skipped_lines += std.mem.count(u8, n.content.items[0..length], "\n");
            n.content.items = n.content.items[length..];
        }
    }

    fn reference(p: *Parser, s: []const u8) Allocator.Error!?usize {
        const label = inlines.labelLength(s);
        if (label == 0 or label >= s.len or s[label] != ':') return null;
        var i = inlines.skipSpaceAndLine(s, label + 1);
        const url = inlines.linkUrl(s, &i) orelse return null;
        const url_end = i;
        i = inlines.skipSpaceAndLine(s, i);
        var title = if (i > url_end) inlines.linkTitle(s, &i) else null;
        const end = if (title != null) lineEnd(s, i) orelse blk: {
            title = null;
            break :blk lineEnd(s, url_end) orelse return null;
        } else lineEnd(s, url_end) orelse return null;
        const name = try text.normalizeLabel(p.arena, s[1 .. label - 1]);
        if (name.len == 0) return null;
        const entry = try p.references.getOrPut(p.arena, name);
        if (!entry.found_existing) entry.value_ptr.* = .{
            .url = try text.unescape(p.arena, url),
            .title = try text.unescape(p.arena, title orelse ""),
        };
        return end;
    }

    /// After the end of the line, if nothing else is on it.
    fn lineEnd(s: []const u8, start_: usize) ?usize {
        const i = std.mem.indexOfNonePos(u8, s, start_, " \t") orelse return s.len;
        return if (s[i] == '\n') i + 1 else null;
    }

    fn continues(p: *Parser, index: usize) Allocator.Error!enum { yes, no, ended } {
        const n = p.node(index);
        switch (n.kind) {
            .document, .list => {},
            .quote => {
                if (p.indent >= 4 or p.at(p.next) != '>') return .no;
                p.advanceNext();
                p.advance(1, false);
                if (p.isSpaceAt(p.offset)) p.advance(1, true);
            },
            .item => if (p.blank) {
                if (n.last_child == null) return .no;
                p.advanceNext();
            } else if (p.indent >= n.indent + n.padding) p.advance(n.indent + n.padding, true) else return .no,
            .heading, .rule, .removed => return .no,
            .code => if (n.fence > 0) {
                const length = runLength(p.line, p.next, n.fence_char);
                if (p.indent <= 3 and length >= n.fence and isBlank(p.line[p.next + length ..])) {
                    // Everything below has been closed with it
                    try p.finalize(index);
                    return .ended;
                }
                var i = n.indent;
                while (i > 0 and p.isSpaceAt(p.offset)) : (i -= 1) p.advance(1, true);
            } else if (p.indent >= 4) p.advance(4, true) else if (p.blank) p.advanceNext() else return .no,
            .html => if (p.blank and n.level >= 6) return .no,
            .paragraph => if (p.blank) return .no,
        }
        return .yes;
    }

    fn start(p: *Parser, container: usize) Allocator.Error!enum { none, container, leaf } {
        const c = p.at(p.next);
        const rest = p.line[p.next..];
        const kind = p.node(container).kind;
        if (p.indent < 4) {
            if (c == '>' and p.depth < deepest) {
                p.advanceNext();
                p.advance(1, false);
                if (p.isSpaceAt(p.offset)) p.advance(1, true);
                try p.closeUnmatched();
                _ = try p.add(.quote);
                return .container;
            }
            if (c == '#') {
                const level = runLength(rest, 0, '#');
                if (level <= 6 and (level == rest.len or rest[level] == ' ' or rest[level] == '\t')) {
                    try p.closeUnmatched();
                    const n = p.node(try p.add(.heading));
                    n.level = @intCast(level);
                    var content = std.mem.trim(u8, rest[level..], " \t");
                    // Marks at the end, if a space is before them
                    const without = std.mem.trimEnd(u8, content, "#");
                    if (without.len == 0 or without[without.len - 1] == ' ' or without[without.len - 1] == '\t') content = std.mem.trimEnd(u8, without, " \t");
                    try n.content.appendSlice(p.arena, content);
                    return p.endLine();
                }
            }
            if (c == '`' or c == '~') {
                const length = runLength(rest, 0, c);
                if (length >= 3 and (c == '~' or std.mem.indexOfScalar(u8, rest[length..], '`') == null)) {
                    try p.closeUnmatched();
                    const n = p.node(try p.add(.code));
                    n.fence = length;
                    n.fence_char = c;
                    n.indent = p.indent;
                    p.advanceNext();
                    p.advance(length, false);
                    return .leaf;
                }
            }
            if (c == '<') if (htmlKind(rest)) |level| {
                const is_lazy = !p.all_closed and !p.blank and p.node(p.tip).kind == .paragraph;
                if (level < 7 or (kind != .paragraph and !is_lazy)) {
                    try p.closeUnmatched();
                    p.node(try p.add(.html)).level = level;
                    return .leaf;
                }
            };
            if (kind == .paragraph and (c == '=' or c == '-') and isBlank(rest[runLength(rest, 0, c)..])) {
                try p.closeUnmatched();
                try p.takeReferences(container);
                const n = p.node(container);
                if (n.content.items.len > 0) {
                    n.kind = .heading;
                    n.level = if (c == '=') 1 else 2;
                    return p.endLine();
                }
            }
            if (isRule(rest)) {
                try p.closeUnmatched();
                _ = try p.add(.rule);
                return p.endLine();
            }
        }
        if ((p.indent < 4 or kind == .list) and p.depth < deepest) if (p.listMarker(kind)) |item| {
            try p.closeUnmatched();
            const tip = p.node(p.tip);
            if (tip.kind != .list or tip.marker != item.marker) p.node(try p.add(.list)).marker = item.marker;
            const n = p.node(try p.add(.item));
            n.indent = item.indent;
            n.padding = item.padding;
            return .container;
        };
        if (p.indent >= 4 and p.node(p.tip).kind != .paragraph and !p.blank) {
            p.advance(4, true);
            try p.closeUnmatched();
            _ = try p.add(.code);
            return .leaf;
        }
        return .none;
    }

    fn endLine(p: *Parser) @typeInfo(@typeInfo(@TypeOf(start)).@"fn".return_type.?).error_union.payload {
        p.offset = p.line.len;
        return .leaf;
    }

    fn listMarker(p: *Parser, container: Kind) ?struct { marker: u8, indent: usize, padding: usize } {
        if (p.indent >= 4) return null;
        const rest = p.line[p.next..];
        if (rest.len == 0) return null;
        var length: usize = 1;
        const marker = switch (rest[0]) {
            '*', '+', '-' => |c| c,
            '0'...'9' => blk: {
                while (length < rest.len and std.ascii.isDigit(rest[length])) length += 1;
                if (length > 9 or length == rest.len or (rest[length] != '.' and rest[length] != ')')) return null;
                if (container == .paragraph and (std.fmt.parseInt(u32, rest[0..length], 10) catch unreachable) != 1) return null;
                length += 1;
                break :blk rest[length - 1];
            },
            else => return null,
        };
        if (length < rest.len and rest[length] != ' ' and rest[length] != '\t') return null;
        // An empty item cannot interrupt a paragraph
        if (container == .paragraph and isBlank(rest[length..])) return null;

        const indent = p.indent;
        p.advanceNext();
        p.advance(length, true);
        const offset = p.offset;
        const column = p.column;
        while (true) {
            p.advance(1, true);
            if (p.column - column >= 5 or !p.isSpaceAt(p.offset)) break;
        }
        const spaces = p.column - column;
        if (spaces >= 1 and spaces < 5 and p.offset < p.line.len) return .{ .marker = marker, .indent = indent, .padding = length + spaces };
        p.offset = offset;
        p.column = column;
        p.in_tab = false;
        if (p.isSpaceAt(p.offset)) p.advance(1, true);
        return .{ .marker = marker, .indent = indent, .padding = length + 1 };
    }
};

fn runLength(s: []const u8, start: usize, c: u8) usize {
    var i = start;
    while (i < s.len and s[i] == c) i += 1;
    return i - start;
}

fn isBlank(s: []const u8) bool {
    return std.mem.indexOfNone(u8, s, " \t") == null;
}

fn isRule(s: []const u8) bool {
    if (s.len == 0 or (s[0] != '*' and s[0] != '_' and s[0] != '-')) return false;
    var count: usize = 0;
    for (s) |c| if (c == s[0]) {
        count += 1;
    } else if (c != ' ' and c != '\t') return false;
    return count >= 3;
}

const verbatim = [_][]const u8{ "script", "pre", "textarea", "style" };
const block_tags = [_][]const u8{
    "address",  "article",  "aside",   "base",     "basefont", "blockquote", "body",   "caption", "center",   "col",
    "colgroup", "dd",       "details", "dialog",   "dir",      "div",        "dl",     "dt",      "fieldset", "figcaption",
    "figure",   "footer",   "form",    "frame",    "frameset", "h1",         "h2",     "h3",      "h4",       "h5",
    "h6",       "head",     "header",  "hr",       "html",     "iframe",     "legend", "li",      "link",     "main",
    "menu",     "menuitem", "nav",     "noframes", "ol",       "optgroup",   "option", "p",       "param",    "search",
    "section",  "summary",  "table",   "tbody",    "td",       "tfoot",      "th",     "thead",   "title",    "tr",
    "track",    "ul",
};

/// Which of the seven conditions of the specification begins a block.
fn htmlKind(s: []const u8) ?u8 {
    if (std.mem.startsWith(u8, s, "<!--")) return 2;
    if (std.mem.startsWith(u8, s, "<?")) return 3;
    if (std.mem.startsWith(u8, s, "<![CDATA[")) return 5;
    if (s.len > 2 and s[1] == '!' and std.ascii.isAlphabetic(s[2])) return 4;
    const is_closing = s.len > 1 and s[1] == '/';
    const start: usize = if (is_closing) 2 else 1;
    var end = start;
    while (end < s.len and std.ascii.isAlphanumeric(s[end])) end += 1;
    const name = s[start..end];
    const has_end = end == s.len or s[end] == ' ' or s[end] == '\t' or s[end] == '>';
    if (!is_closing and has_end) for (verbatim) |v| if (std.ascii.eqlIgnoreCase(name, v)) return 1;
    if (has_end or std.mem.startsWith(u8, s[end..], "/>")) for (block_tags) |b| if (std.ascii.eqlIgnoreCase(name, b)) return 6;
    if (inlines.tag(s)) |n| if (isBlank(s[n..])) return 7;
    return null;
}

fn closesHtml(kind: u8, s: []const u8) bool {
    return switch (kind) {
        1 => for (verbatim) |name| {
            var i: usize = 0;
            while (std.mem.indexOfPos(u8, s, i, "</")) |found| : (i = found + 2) {
                const rest = s[found + 2 ..];
                if (rest.len > name.len and std.ascii.startsWithIgnoreCase(rest, name) and rest[name.len] == '>') break;
            } else continue;
            break true;
        } else false,
        2 => std.mem.indexOf(u8, s, "-->") != null,
        3 => std.mem.indexOf(u8, s, "?>") != null,
        4 => std.mem.indexOfScalar(u8, s, '>') != null,
        5 => std.mem.indexOf(u8, s, "]]>") != null,
        else => false,
    };
}

test "lines and texts" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const d = try parse(arena.allocator(),
        \\# One *two* `three`
        \\
        \\[r]: /u "t"
        \\[a
        \\b](c) and ![pic [r]](d "e")
        \\
        \\- ~~~ zig test
        \\  x
        \\  ~~~
        \\
    , 5);
    try std.testing.expectEqualDeep(&[_]Heading{.{ .level = 1, .text = "One two three", .line = 5 }}, d.headings);
    try std.testing.expectEqualDeep(&[_]Link{
        .{ .url = "c", .title = "", .text = "a b", .is_image = false, .line = 8 },
        .{ .url = "d", .title = "e", .text = "pic r", .is_image = true, .line = 9 },
    }, d.links);
    try std.testing.expectEqualDeep(&[_]Code{.{ .language = "zig", .info = "zig test", .code = "x\n", .line = 11 }}, d.code);
}
