//! Turns front matter into JSON. This is the part of YAML 1.2 that people write
//! by hand: mappings, sequences, both in block and flow style, and all scalars.
//! Anchors, tags, merge keys and the like are refused.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Not YAML
    Invalid,
    /// YAML, but not of the part that is read
    Unsupported,
    /// Something other than keys and values
    NotAMapping,
} || Allocator.Error;

const deepest = 64;

pub const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    depth: usize = 0,
    out: std.ArrayList(u8) = .empty,

    /// The line of the last error, from 1.
    pub fn line(p: *const Parser) usize {
        return std.mem.count(u8, p.s[0..@min(p.i, p.s.len)], "\n") + 1;
    }

    /// `s` must be UTF-8.
    pub fn parse(p: *Parser) Error![]const u8 {
        for (p.s) |c| if ((c < 0x20 and c != '\n' and c != '\r' and c != '\t') or c == 0x7f) return error.Invalid;
        const indent = try p.nextLine() orelse return "{}";
        p.i += indent;
        if (p.at(0) == '{') {
            try p.flow();
            try p.endOfLine();
        } else {
            if (p.at(0) == '%') return error.Unsupported;
            if (try p.keyHere() == null) return if (p.at(0) == '&' or p.at(0) == '!' or p.at(0) == '?') error.Unsupported else error.NotAMapping;
            try p.mapping(indent);
        }
        if (try p.nextLine() != null) return error.Invalid;
        return p.out.items;
    }

    fn at(p: *const Parser, ahead: usize) u8 {
        return if (p.i + ahead < p.s.len) p.s[p.i + ahead] else '\n';
    }

    fn put(p: *Parser, s: []const u8) Error!void {
        try p.out.appendSlice(p.arena, s);
    }

    fn enter(p: *Parser) Error!void {
        p.depth += 1;
        if (p.depth > deepest) return error.Unsupported;
    }

    /// Goes to the start of the next line with content. Returns its indent.
    fn nextLine(p: *Parser) Error!?usize {
        while (p.i < p.s.len) {
            const start = p.i;
            while (p.i < p.s.len and p.s[p.i] == ' ') p.i += 1;
            const indent = p.i - start;
            while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t')) p.i += 1;
            if (p.i < p.s.len and p.s[p.i] != '\n' and p.s[p.i] != '#') {
                if (p.i - start != indent) return error.Invalid; // a tab as indent
                p.i = start;
                return indent;
            }
            p.skipLine();
        }
        return null;
    }

    fn skipLine(p: *Parser) void {
        p.i = if (std.mem.indexOfScalarPos(u8, p.s, p.i, '\n')) |end| end + 1 else p.s.len;
    }

    fn skipSpace(p: *Parser) void {
        while (p.i < p.s.len and (p.s[p.i] == ' ' or p.s[p.i] == '\t')) p.i += 1;
    }

    fn isComment(p: *const Parser) bool {
        return p.at(0) == '#' and (p.i == 0 or p.s[p.i - 1] == ' ' or p.s[p.i - 1] == '\t' or p.s[p.i - 1] == '\n');
    }

    /// Only a comment may follow.
    fn endOfLine(p: *Parser) Error!void {
        p.skipSpace();
        if (p.at(0) != '\n' and !p.isComment()) return error.Invalid;
        p.skipLine();
    }

    const Key = struct { text: []const u8, end: usize };

    /// The key that begins here, if the line has one.
    fn keyHere(p: *Parser) Error!?Key {
        const start = p.i;
        defer p.i = start;
        const c = p.at(0);
        var text: []const u8 = undefined;
        if (c == '"' or c == '\'') {
            text = p.quoted() catch |err| return if (err == error.Invalid) null else err;
            if (std.mem.indexOfScalar(u8, p.s[start..p.i], '\n') != null) return null;
            p.skipSpace();
            if (p.at(0) != ':') return null;
        } else {
            if (!p.startsPlain(false)) return null;
            p.i = p.plainEnd(false);
            if (p.at(0) != ':') return null;
            text = std.mem.trimEnd(u8, p.s[start..p.i], " \t");
            if (std.mem.eql(u8, text, "<<")) return error.Unsupported;
        }
        const next = p.at(1);
        if (next != ' ' and next != '\t' and next != '\n') return null;
        return .{ .text = text, .end = p.i + 1 };
    }

    fn startsPlain(p: *const Parser, in_flow: bool) bool {
        return switch (p.at(0)) {
            ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`', '\n', ' ', '\t' => false,
            '-', '?', ':' => switch (p.at(1)) {
                ' ', '\t', '\n' => false,
                ',', '[', ']', '{', '}' => !in_flow,
                else => true,
            },
            else => true,
        };
    }

    /// Where a plain scalar ends on this line: at a comment, or at the colon of
    /// a key.
    fn plainEnd(p: *const Parser, in_flow: bool) usize {
        var i = p.i;
        while (i < p.s.len) : (i += 1) switch (p.s[i]) {
            '\n' => break,
            ':' => {
                const next = if (i + 1 < p.s.len) p.s[i + 1] else '\n';
                if (next == ' ' or next == '\t' or next == '\n') break;
                if (in_flow and std.mem.indexOfScalar(u8, ",[]{}", next) != null) break;
            },
            '#' => if (i > 0 and (p.s[i - 1] == ' ' or p.s[i - 1] == '\t')) break,
            ',', '[', ']', '{', '}' => if (in_flow) break,
            else => {},
        };
        return i;
    }

    /// `p.i` is at the first key, `indent` its column.
    fn mapping(p: *Parser, indent: usize) Error!void {
        try p.enter();
        defer p.depth -= 1;
        try p.put("{");
        while (true) {
            const key = try p.keyHere() orelse return if (p.at(0) == '?' or p.at(0) == '&' or p.at(0) == '!' or p.at(0) == '*') error.Unsupported else error.Invalid;
            try p.string(key.text);
            try p.put(":");
            p.i = key.end;
            try p.value(indent, true);
            const next = try p.nextLine() orelse break;
            if (next < indent) break;
            if (next > indent) return error.Invalid;
            p.i += next;
            try p.put(",");
        }
        try p.put("}");
    }

    fn isDash(p: *const Parser) bool {
        return p.at(0) == '-' and (p.at(1) == ' ' or p.at(1) == '\t' or p.at(1) == '\n');
    }

    fn sequence(p: *Parser, indent: usize) Error!void {
        try p.enter();
        defer p.depth -= 1;
        try p.put("[");
        while (true) {
            p.i += 1;
            // `- a: 1` begins a mapping at the column of `a`
            const start = p.i;
            while (p.at(0) == ' ') p.i += 1;
            const column = indent + 1 + p.i - start;
            if (p.i > start and p.isDash()) {
                try p.sequence(column);
            } else if (p.i > start and try p.keyHere() != null) {
                try p.mapping(column);
            } else try p.value(indent, false);
            const next = try p.nextLine() orelse break;
            if (next < indent) break;
            if (next > indent) return error.Invalid;
            p.i += next;
            if (!p.isDash()) {
                p.i -= next; // a key of the mapping around it, or an error there
                break;
            }
            try p.put(",");
        }
        try p.put("]");
    }

    /// What stands after a key or a dash, on this line or below it.
    fn value(p: *Parser, parent: usize, after_key: bool) Error!void {
        p.skipSpace();
        if (p.at(0) == '\n' or p.isComment()) {
            p.skipLine();
            const indent = try p.nextLine() orelse return p.put("null");
            const start = p.i;
            p.i += indent;
            // A sequence may stand right below its key
            if (indent == parent and after_key and p.isDash()) return p.sequence(indent);
            if (indent <= parent) {
                p.i = start;
                return p.put("null");
            }
            if (p.isDash()) return p.sequence(indent);
            if (try p.keyHere() != null) return p.mapping(indent);
        }
        switch (p.at(0)) {
            '"', '\'' => {
                const text = try p.quoted();
                try p.endOfLine();
                try p.string(text);
            },
            '[', '{' => {
                try p.flow();
                try p.endOfLine();
            },
            '|', '>' => try p.blockScalar(parent),
            '&', '*', '!' => return error.Unsupported,
            else => {
                if (!p.startsPlain(false)) return if (p.at(0) == '?') error.Unsupported else error.Invalid;
                try p.plain(parent);
            },
        }
    }

    fn plain(p: *Parser, parent: usize) Error!void {
        var text: std.ArrayList(u8) = .empty;
        const start = p.i;
        var end = p.plainEnd(false);
        try text.appendSlice(p.arena, std.mem.trimEnd(u8, p.s[start..end], " \t"));
        while (true) {
            p.i = end;
            if (p.at(0) == ':') return error.Invalid; // `a: b: c`
            if (p.at(0) == '#') {
                p.skipLine();
                break;
            }
            // Lines with a larger indent go on with the text
            p.i = @min(p.s.len, p.i + 1);
            const after = p.i;
            var blank: usize = 0;
            while (p.i < p.s.len) {
                const from = p.i;
                p.skipSpace();
                if (p.i >= p.s.len) break;
                if (p.at(0) != '\n') {
                    p.i = from;
                    break;
                }
                blank += 1;
                p.i += 1;
            }
            var indent: usize = 0;
            while (p.at(indent) == ' ') indent += 1;
            if (p.i >= p.s.len or indent <= parent) {
                p.i = after;
                break;
            }
            p.skipSpace();
            if (p.at(0) == '#') break;
            if (blank == 0) try text.append(p.arena, ' ') else try text.appendNTimes(p.arena, '\n', blank);
            const from = p.i;
            end = p.plainEnd(false);
            try text.appendSlice(p.arena, std.mem.trimEnd(u8, p.s[from..end], " \t"));
        }
        try p.scalar(text.items);
    }

    fn quoted(p: *Parser) Error![]const u8 {
        const quote = p.at(0);
        p.i += 1;
        var text: std.ArrayList(u8) = .empty;
        var kept: usize = 0; // escaped spaces stay at the end of a line
        while (p.i < p.s.len) {
            const c = p.s[p.i];
            if (c == quote) {
                p.i += 1;
                if (quote == '"' or p.i >= p.s.len or p.s[p.i] != '\'') return text.items;
                p.i += 1;
                try text.append(p.arena, '\'');
            } else if (c == '\\' and quote == '"') {
                p.i += 1;
                try p.escape(&text);
                kept = text.items.len;
            } else if (c == '\n') {
                while (text.items.len > kept and (text.items[text.items.len - 1] == ' ' or text.items[text.items.len - 1] == '\t')) text.items.len -= 1;
                const breaks = p.foldLines();
                if (breaks == 1) try text.append(p.arena, ' ') else try text.appendNTimes(p.arena, '\n', breaks - 1);
                kept = text.items.len;
            } else {
                try text.append(p.arena, c);
                p.i += 1;
            }
        }
        return error.Invalid;
    }

    /// Skips ends of lines and the space around them. Returns how many.
    fn foldLines(p: *Parser) usize {
        var n: usize = 0;
        while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
            '\n' => n += 1,
            ' ', '\t' => {},
            else => break,
        };
        return n;
    }

    fn escape(p: *Parser, text: *std.ArrayList(u8)) Error!void {
        if (p.i >= p.s.len) return error.Invalid;
        const c = p.at(0);
        p.i += 1;
        const digits: usize = switch (c) {
            'x' => 2,
            'u' => 4,
            'U' => 8,
            '\n' => {
                p.i -= 1;
                const breaks = p.foldLines();
                return text.appendNTimes(p.arena, '\n', breaks - 1);
            },
            else => 0,
        };
        const code: u21 = switch (c) {
            '0' => 0,
            'a' => 7,
            'b' => 8,
            't', '\t' => '\t',
            'n' => '\n',
            'v' => 11,
            'f' => 12,
            'r' => '\r',
            'e' => 27,
            ' ', '"', '/', '\\' => c,
            'N' => 0x85,
            '_' => 0xa0,
            'L' => 0x2028,
            'P' => 0x2029,
            'x', 'u', 'U' => blk: {
                if (p.s.len - @min(p.s.len, p.i) < digits) return error.Invalid;
                const word = p.s[p.i..][0..digits];
                for (word) |d| if (!std.ascii.isHex(d)) return error.Invalid;
                p.i += digits;
                break :blk std.math.cast(u21, std.fmt.parseInt(u32, word, 16) catch unreachable) orelse return error.Invalid;
            },
            else => return error.Invalid,
        };
        var buffer: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(code, &buffer) catch return error.Invalid;
        try text.appendSlice(p.arena, buffer[0..n]);
    }

    fn blockScalar(p: *Parser, parent: usize) Error!void {
        const folded = p.at(0) == '>';
        p.i += 1;
        var chomp: u8 = 0;
        var indent: usize = 0;
        while (true) : (p.i += 1) switch (p.at(0)) {
            '+', '-' => |c| if (chomp != 0) return error.Invalid else {
                chomp = c;
            },
            '1'...'9' => |c| if (indent != 0) return error.Invalid else {
                indent = parent + c - '0';
            },
            else => break,
        };
        if (p.at(0) != '\n' and p.at(0) != ' ' and p.at(0) != '\t') return error.Invalid;
        try p.endOfLine();
        if (indent == 0) {
            // That of the first line that is not blank
            var i = p.i;
            var longest: usize = 0;
            while (i < p.s.len) {
                const from = i;
                while (i < p.s.len and p.s[i] == ' ') i += 1;
                if (i < p.s.len and p.s[i] != '\n') {
                    indent = i - from;
                    break;
                }
                longest = @max(longest, i - from);
                i += 1;
            }
            if (indent <= parent) indent = @max(parent + 1, longest) else if (longest > indent) return error.Invalid;
        }

        var text: std.ArrayList(u8) = .empty;
        var is_first = true;
        var had_space = false;
        var pending: usize = 0; // ends of lines, that of the last content first
        var has_break = false;
        while (p.i < p.s.len) {
            const end = std.mem.indexOfScalarPos(u8, p.s, p.i, '\n') orelse p.s.len;
            var n: usize = 0;
            while (n < indent and p.i + n < end and p.s[p.i + n] == ' ') n += 1;
            if (p.i + n == end) {
                pending += @intFromBool(end < p.s.len); // blank
                p.i = @min(p.s.len, end + 1);
                continue;
            }
            if (n < indent) break;
            const has_space = p.s[p.i + n] == ' ' or p.s[p.i + n] == '\t';
            if (folded and !is_first and !had_space and !has_space) {
                if (pending == 1) try text.append(p.arena, ' ') else try text.appendNTimes(p.arena, '\n', pending - 1);
            } else try text.appendNTimes(p.arena, '\n', pending);
            try text.appendSlice(p.arena, p.s[p.i + n .. end]);
            is_first = false;
            had_space = has_space;
            has_break = end < p.s.len;
            pending = @intFromBool(has_break);
            p.i = @min(p.s.len, end + 1);
        }
        if (chomp == '+') try text.appendNTimes(p.arena, '\n', pending) else if (chomp == 0 and has_break and !is_first) try text.append(p.arena, '\n');
        try p.string(text.items);
    }

    fn flowSpace(p: *Parser) void {
        while (p.i < p.s.len) switch (p.s[p.i]) {
            ' ', '\t', '\n' => p.i += 1,
            '#' => if (p.isComment()) p.skipLine() else return,
            else => return,
        };
    }

    fn flow(p: *Parser) Error!void {
        try p.enter();
        defer p.depth -= 1;
        const is_mapping = p.at(0) == '{';
        const end: u8 = if (is_mapping) '}' else ']';
        try p.put(p.s[p.i..][0..1]);
        p.i += 1;
        var is_first = true;
        while (true) {
            p.flowSpace();
            if (p.i >= p.s.len) return error.Invalid;
            if (p.s[p.i] == end) break;
            if (!is_first) try p.put(",");
            is_first = false;
            if (is_mapping) {
                const is_quoted = p.at(0) == '"' or p.at(0) == '\'';
                try p.string(try p.flowText() orelse return error.Unsupported);
                try p.put(":");
                p.flowSpace();
                if (p.i < p.s.len and p.s[p.i] == ':' and (is_quoted or std.mem.indexOfScalar(u8, " \t\n,[]{}", p.at(1)) != null)) {
                    p.i += 1;
                    p.flowSpace();
                    if (p.i >= p.s.len) return error.Invalid;
                    if (p.s[p.i] == ',' or p.s[p.i] == end) try p.put("null") else try p.flowValue();
                } else try p.put("null");
            } else try p.flowItem();
            p.flowSpace();
            if (p.i >= p.s.len) return error.Invalid;
            if (p.s[p.i] == ',') {
                p.i += 1;
            } else if (p.s[p.i] != end) return error.Invalid;
        }
        p.i += 1;
        try p.put(if (is_mapping) "}" else "]");
    }

    /// An element of a sequence. `[a: b]` is short for `[{a: b}]`.
    fn flowItem(p: *Parser) Error!void {
        if (p.at(0) == '[' or p.at(0) == '{') return p.flowValue();
        const start = p.i;
        const start_out = p.out.items.len;
        try p.flowValue();
        const end = p.i;
        p.skipSpace();
        const is_quoted = p.s[start] == '"' or p.s[start] == '\'';
        const is_key = p.i < p.s.len and p.s[p.i] == ':' and (is_quoted or std.mem.indexOfScalar(u8, " \t\n,[]{}", p.at(1)) != null);
        if (!is_key or std.mem.indexOfScalar(u8, p.s[start..p.i], '\n') != null) {
            p.i = end;
            return;
        }
        p.out.items.len = start_out;
        p.i = start;
        try p.put("{");
        try p.string((try p.flowText()).?);
        try p.put(":");
        p.skipSpace();
        p.i += 1;
        p.flowSpace();
        if (p.i >= p.s.len) return error.Invalid;
        if (p.s[p.i] == ',' or p.s[p.i] == ']') try p.put("null") else try p.flowValue();
        try p.put("}");
    }

    fn flowValue(p: *Parser) Error!void {
        switch (p.at(0)) {
            '[', '{' => try p.flow(),
            '"', '\'' => try p.string(try p.quoted()),
            '&', '*', '!' => return error.Unsupported,
            else => try p.scalar(try p.flowText() orelse return if (p.at(0) == '?') error.Unsupported else error.Invalid),
        }
    }

    /// A key or a plain scalar, maybe over several lines.
    fn flowText(p: *Parser) Error!?[]const u8 {
        if (p.at(0) == '"' or p.at(0) == '\'') return try p.quoted();
        if (!p.startsPlain(true)) return null;
        var text: std.ArrayList(u8) = .empty;
        while (true) {
            const end = p.plainEnd(true);
            try text.appendSlice(p.arena, std.mem.trimEnd(u8, p.s[p.i..end], " \t"));
            p.i = end;
            if (p.i >= p.s.len or p.s[p.i] != '\n') break;
            const breaks = p.foldLines();
            if (p.i >= p.s.len or std.mem.indexOfScalar(u8, ",[]{}:#", p.s[p.i]) != null) break;
            if (breaks == 1) try text.append(p.arena, ' ') else try text.appendNTimes(p.arena, '\n', breaks - 1);
        }
        return text.items;
    }

    /// A plain scalar by the YAML 1.2 core rules, but numbers with leading zeros
    /// stay text: they are mostly codes.
    fn scalar(p: *Parser, s: []const u8) Error!void {
        for ([_][]const u8{ "", "~", "null", "Null", "NULL" }) |word| if (std.mem.eql(u8, s, word)) return p.put("null");
        for ([_][]const u8{ "true", "True", "TRUE" }) |word| if (std.mem.eql(u8, s, word)) return p.put("true");
        for ([_][]const u8{ "false", "False", "FALSE" }) |word| if (std.mem.eql(u8, s, word)) return p.put("false");
        for ([_][]const u8{ "0x", "0o" }, [_]u8{ 16, 8 }) |prefix, base| if (std.mem.startsWith(u8, s, prefix)) {
            if (std.mem.indexOfAny(u8, s, "_+-") == null) if (std.fmt.parseInt(u64, s[2..], base)) |n| {
                var buffer: [20]u8 = undefined;
                return p.put(std.fmt.bufPrint(&buffer, "{d}", .{n}) catch unreachable);
            } else |_| {};
            return p.string(s);
        };
        return if (try p.number(s)) |n| p.put(n) else p.string(s);
    }

    /// The number as JSON writes it.
    fn number(p: *Parser, s: []const u8) Error!?[]const u8 {
        const negative = s[0] == '-';
        const digits = if (negative or s[0] == '+') s[1..] else s;
        const whole = countDigits(digits, 0);
        var i = whole;
        var fraction: usize = 0;
        if (i < digits.len and digits[i] == '.') {
            fraction = countDigits(digits, i + 1);
            i += 1 + fraction;
        }
        if (whole + fraction == 0 or (whole > 1 and digits[0] == '0')) return null;
        const mantissa = i;
        if (i < digits.len and (digits[i] == 'e' or digits[i] == 'E')) {
            i += 1;
            if (i < digits.len and (digits[i] == '+' or digits[i] == '-')) i += 1;
            const exponent = countDigits(digits, i);
            if (exponent == 0) return null;
            i += exponent;
        }
        if (i != digits.len) return null;
        return try std.mem.concat(p.arena, u8, &.{
            if (negative) "-" else "",
            if (whole == 0) "0" else "",
            digits[0..mantissa],
            if (mantissa > whole and fraction == 0) "0" else "",
            digits[mantissa..],
        });
    }

    fn countDigits(s: []const u8, start: usize) usize {
        var i = start;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        return i - @min(start, i);
    }

    fn string(p: *Parser, s: []const u8) Error!void {
        try p.put("\"");
        for (s) |c| switch (c) {
            '"' => try p.put("\\\""),
            '\\' => try p.put("\\\\"),
            0...0x1f => {
                var buffer: [6]u8 = undefined;
                try p.put(std.fmt.bufPrint(&buffer, "\\u{x:0>4}", .{c}) catch unreachable);
            },
            else => try p.out.append(p.arena, c),
        };
        try p.put("\"");
    }
};

/// JSON, or the line and the reason why not.
pub const Result = union(enum) { json: []const u8, fault: struct { line: usize, reason: []const u8 } };

pub fn toJson(arena: Allocator, source: []const u8) Allocator.Error!Result {
    const s = if (std.mem.indexOfScalar(u8, source, '\r') == null) source else try std.mem.replaceOwned(u8, arena, source, "\r\n", "\n");
    var p: Parser = .{ .arena = arena, .s = s };
    if (p.parse()) |json| return .{ .json = json } else |err| return .{ .fault = .{ .line = p.line(), .reason = switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => "not YAML",
        error.Unsupported => "YAML that is not supported",
        error.NotAMapping => "no keys and values",
    } } };
}

test toJson {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "", "{}" },
        .{ "a: 1\nb: [x, \"y\", {z: }] # c\nd:\n- 1.5\n-\n  - e: f g\n    h: 007\n", "{\"a\":1,\"b\":[\"x\",\"y\",{\"z\":null}],\"d\":[1.5,[{\"e\":\"f g\",\"h\":\"007\"}]]}" },
        .{ "a: |\n  x\n   y\n\nb: >-\n  x\n  y\n\n  z\nc: 'it''s'\nd: x\n  y\n", "{\"a\":\"x\\u000a y\\u000a\",\"b\":\"x y\\u000az\",\"c\":\"it's\",\"d\":\"x y\"}" },
        .{ "a: no\nb: 0x1F\nc: .5\nd: +3.\ne: 2024-01-01\nf: http://x#y", "{\"a\":\"no\",\"b\":31,\"c\":0.5,\"d\":3.0,\"e\":\"2024-01-01\",\"f\":\"http://x#y\"}" },
    };
    for (cases) |case| try std.testing.expectEqualStrings(case[1], (try toJson(arena.allocator(), case[0])).json);
    const bad = [_]struct { []const u8, usize }{
        .{ "a: b: c", 1 }, .{ "a: 1\n  b: 2", 2 }, .{ "a: 1\nb: &x 2", 2 }, .{ "- 1", 1 }, .{ "a: [1", 1 }, .{ "a:\n\tb: 1", 2 }, .{ "word", 1 },
    };
    for (bad) |case| try std.testing.expectEqual(case[1], (try toJson(arena.allocator(), case[0])).fault.line);
}
