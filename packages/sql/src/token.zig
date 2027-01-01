//! Cuts SQL into tokens.

const std = @import("std");

pub const Span = struct {
    start: u32,
    end: u32,

    pub fn to(a: Span, b: Span) Span {
        return .{ .start = a.start, .end = @max(a.end, b.end) };
    }
};

pub const Token = struct {
    kind: Kind,
    span: Span,
    /// Of an unquoted word
    keyword: ?Keyword = null,

    pub fn text(t: Token, source: []const u8) []const u8 {
        return source[t.span.start..t.span.end];
    }
};

pub const Kind = enum {
    word,
    /// "a" or `a`
    quoted_name,
    integer,
    /// With a point
    decimal,
    /// With an exponent
    float,
    string,
    /// E'a\n'
    escape_string,
    /// $$a$$ or $x$a$x$
    dollar_string,
    /// X'0F'
    blob,
    /// ? or $1 or $name
    parameter,
    end,

    @"(",
    @")",
    @"[",
    @"]",
    @"{",
    @"}",
    @",",
    @";",
    @".",
    @":",
    @"::",
    @"=>",
    @"=",
    @"<>",
    @"<",
    @"<=",
    @">",
    @">=",
    @"+",
    @"-",
    @"*",
    @"/",
    @"//",
    @"%",
    @"^",
    @"**",
    @"||",
    @"|",
    @"&",
    @"<<",
    @">>",
    @"~",
    @"!~",
    @"->",
    @"->>",
};

/// What a word may stand for without quotes.
pub const Class = enum {
    /// Only a keyword, or a name after `AS` or a point
    reserved,
    /// Also a function or type
    function,
    /// Anything
    free,
};

// zig fmt: off
const reserved = [_][]const u8{
    "all", "and", "any", "as", "asc", "both", "case", "cast", "check", "collate", "constraint", "create", "default", "desc",
    "describe", "distinct", "else", "end", "except", "false", "fetch", "for", "foreign", "from", "group", "having", "in",
    "intersect", "into", "lambda", "lateral", "leading", "limit", "not", "null", "offset", "on", "only", "or", "order", "pivot",
    "primary", "qualify", "references", "select", "show", "some", "summarize", "symmetric", "table", "then", "to", "trailing",
    "true", "union", "unique", "unpivot", "using", "when", "where", "window", "with",
};
const function = [_][]const u8{
    "anti", "asof", "at", "by", "collation", "cross", "full", "generated", "glob", "ilike", "inner", "is", "isnull", "join", "left",
    "like", "map", "natural", "notnull", "outer", "overlaps", "positional", "right", "semi", "similar", "struct", "tablesample", "try_cast",
};
const free = [_][]const u8{
    "action", "add", "alter", "always", "analyze", "array", "between", "cascade", "column", "columns", "comment", "cube", "current", "data", "date",
    "day", "delete", "do", "drop", "escape", "exclude", "exists", "explain", "extract", "filter", "first", "following", "groups",
    "grouping", "if", "ignore", "insert", "interval", "key", "last", "local", "matched", "materialized", "merge", "name", "next", "no",
    "nothing", "nulls", "optimize", "others", "over", "overwrite", "partition", "partitioned", "position", "preceding", "precision", "range", "recursive",
    "rename", "replace", "respect", "restrict", "rollup", "row", "rows", "schema", "set", "sets", "source", "substring", "target", "temp", "temporary",
    "ties", "time", "timestamp", "trim", "truncate", "type", "unbounded", "unknown", "update", "values", "varying", "view", "within",
    "without", "zone",
};
// zig fmt: on

pub const Keyword = blk: {
    const all = reserved ++ function ++ free;
    var names: [all.len][]const u8 = undefined;
    var values: [all.len]u16 = undefined;
    for (all, 0..) |name, i| {
        names[i] = name;
        values[i] = i;
    }
    const final_names = names;
    const final_values = values;
    break :blk @Enum(u16, .exhaustive, &final_names, &final_values);
};

pub fn class(keyword: Keyword) Class {
    const i = @intFromEnum(keyword);
    return if (i < reserved.len) .reserved else if (i < reserved.len + function.len) .function else .free;
}

const keywords: std.StaticStringMapWithEql(Keyword, std.ascii.eqlIgnoreCase) = blk: {
    @setEvalBranchQuota(20_000);
    const all = std.enums.values(Keyword);
    var pairs: [all.len]struct { []const u8, Keyword } = undefined;
    for (all, &pairs) |k, *pair| pair.* = .{ @tagName(k), k };
    break :blk .initComptime(pairs);
};

pub fn keywordOf(word: []const u8) ?Keyword {
    return keywords.get(word);
}

pub const Fault = struct { span: Span, message: []const u8 };

pub const Lexer = struct {
    s: []const u8,
    i: usize = 0,
    /// Set together with `error.Syntax`
    fault: Fault = undefined,

    pub const Error = error{Syntax};

    fn at(l: *const Lexer, ahead: usize) u8 {
        return if (l.i + ahead < l.s.len) l.s[l.i + ahead] else 0;
    }

    fn fail(l: *Lexer, start: usize, end: usize, message: []const u8) Error {
        l.fault = .{ .span = .{ .start = @intCast(start), .end = @intCast(end) }, .message = message };
        // Go on behind it
        l.i = @max(end, start + 1);
        return error.Syntax;
    }

    fn skip(l: *Lexer) Error!void {
        while (l.i < l.s.len) switch (l.s[l.i]) {
            ' ', '\t', '\n', '\r', 0x0b, 0x0c => l.i += 1,
            '-' => {
                if (l.at(1) != '-') return;
                l.i = std.mem.indexOfScalarPos(u8, l.s, l.i, '\n') orelse l.s.len;
            },
            '/' => {
                if (l.at(1) != '*') return;
                const start = l.i;
                var depth: usize = 0;
                while (l.i < l.s.len) {
                    if (l.at(0) == '/' and l.at(1) == '*') {
                        depth += 1;
                        l.i += 2;
                    } else if (l.at(0) == '*' and l.at(1) == '/') {
                        depth -= 1;
                        l.i += 2;
                        if (depth == 0) break;
                    } else l.i += 1;
                }
                if (depth > 0) return l.fail(start, l.s.len, "this comment is never closed");
            },
            // A no-break space from a web page, a byte order mark
            0xc2 => if (l.at(1) == 0xa0) {
                l.i += 2;
            } else return,
            0xef => if (l.at(1) == 0xbb and l.at(2) == 0xbf) {
                l.i += 3;
            } else return,
            else => return,
        };
    }

    /// `s` must be UTF-8. After an error the next call goes on behind it.
    pub fn next(l: *Lexer) Error!Token {
        try l.skip();
        const start = l.i;
        if (start == l.s.len) return l.token(.end, start);
        switch (l.s[start]) {
            'a'...'z', 'A'...'Z', '_', 0x80...0xff => {
                if (l.at(1) == '\'') switch (l.s[start]) {
                    'e', 'E' => {
                        l.i += 1;
                        return l.quoted(start, '\'', .escape_string);
                    },
                    'x', 'X' => {
                        l.i += 1;
                        const t = try l.quoted(start, '\'', .blob);
                        const digits = l.s[start + 2 .. l.i - 1];
                        for (digits) |c| if (!std.ascii.isHex(c)) return l.fail(start, l.i, "only hexadecimal digits may stand here");
                        if (digits.len % 2 == 1) return l.fail(start, l.i, "two digits are needed for each byte");
                        return t;
                    },
                    else => {},
                };
                l.word();
                var t = l.token(.word, start);
                t.keyword = keywordOf(l.s[start..l.i]);
                return t;
            },
            '0'...'9' => return l.number(start),
            '\'' => return l.quoted(start, '\'', .string),
            '"' => return l.quoted(start, '"', .quoted_name),
            '`' => return l.quoted(start, '`', .quoted_name),
            '?' => {
                l.i += 1;
                return l.token(.parameter, start);
            },
            '$' => return l.dollar(start),
            '.' => if (std.ascii.isDigit(l.at(1))) return l.number(start),
            '!' => if (l.at(1) == '=') {
                l.i += 2;
                return l.token(.@"<>", start);
            },
            '=' => if (l.at(1) == '=') {
                l.i += 2;
                return l.token(.@"=", start);
            },
            // `f(a := 1)`, in which DuckDB sees the same as in =>
            ':' => if (l.at(1) == '=') {
                l.i += 2;
                return l.token(.@"=>", start);
            },
            else => {},
        }
        inline for (.{ 3, 2, 1 }) |len| if (start + len <= l.s.len) {
            const word_ = l.s[start..][0..len];
            inline for (std.enums.values(Kind)) |kind| {
                const name = @tagName(kind);
                if (name.len == len and !std.ascii.isAlphabetic(name[0]) and std.mem.eql(u8, name, word_)) {
                    l.i += len;
                    return l.token(kind, start);
                }
            }
        };
        return l.fail(start, start + 1, "this character has no meaning in SQL");
    }

    fn token(l: *const Lexer, kind: Kind, start: usize) Token {
        return .{ .kind = kind, .span = .{ .start = @intCast(start), .end = @intCast(l.i) } };
    }

    fn word(l: *Lexer) void {
        while (l.i < l.s.len) : (l.i += 1) switch (l.s[l.i]) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '$' => {},
            0x80...0xff => if (l.s[l.i] == 0xc2 and l.at(1) == 0xa0) return,
            else => return,
        };
    }

    fn quoted(l: *Lexer, start: usize, quote: u8, kind: Kind) Error!Token {
        l.i += 1;
        while (l.i < l.s.len) : (l.i += 1) {
            if (l.s[l.i] == '\\' and kind == .escape_string) {
                l.i += 1;
            } else if (l.s[l.i] == quote) {
                if (l.at(1) != quote) {
                    l.i += 1;
                    if (kind == .quoted_name and l.i - start == 2) return l.fail(start, l.i, "a name cannot be empty");
                    return l.token(kind, start);
                }
                l.i += 1;
            }
        }
        // Marking the rest of the script would not help
        const line = std.mem.indexOfScalarPos(u8, l.s, start, '\n') orelse l.s.len;
        const err = l.fail(start, line, if (quote == '\'') "this text is never closed" else "this name is never closed");
        l.i = l.s.len;
        return err;
    }

    fn dollar(l: *Lexer, start: usize) Error!Token {
        l.i += 1;
        while (l.i < l.s.len and (std.ascii.isAlphanumeric(l.s[l.i]) or l.s[l.i] == '_' or l.s[l.i] >= 0x80)) l.i += 1;
        if (l.at(0) != '$' or std.ascii.isDigit(l.at(0)) or std.ascii.isDigit(l.s[start + 1])) {
            if (l.i == start + 1) return l.fail(start, l.i, "a parameter needs a number or name");
            return l.token(.parameter, start);
        }
        l.i += 1;
        const tag = l.s[start..l.i];
        const end = std.mem.indexOfPos(u8, l.s, l.i, tag) orelse {
            const err = l.fail(start, l.i, "this text is never closed");
            l.i = l.s.len;
            return err;
        };
        l.i = end + tag.len;
        return l.token(.dollar_string, start);
    }

    fn skipDigits(l: *Lexer) bool {
        const start = l.i;
        while (std.ascii.isDigit(l.at(0)) or (l.at(0) == '_' and l.i > start and std.ascii.isDigit(l.at(1)))) l.i += 1;
        return l.i > start;
    }

    fn number(l: *Lexer, start: usize) Error!Token {
        var kind: Kind = .integer;
        if (l.at(0) == '0' and (l.at(1) == 'x' or l.at(1) == 'X') and std.ascii.isHex(l.at(2))) {
            l.i += 2;
            while (std.ascii.isHex(l.at(0))) l.i += 1;
        } else {
            _ = l.skipDigits();
            if (l.at(0) == '.' and l.at(1) != '.') {
                kind = .decimal;
                l.i += 1;
                _ = l.skipDigits();
            }
            if (l.at(0) == 'e' or l.at(0) == 'E') {
                const sign: usize = @intFromBool(l.at(1) == '+' or l.at(1) == '-');
                if (std.ascii.isDigit(l.at(1 + sign))) {
                    kind = .float;
                    l.i += 1 + sign;
                    _ = l.skipDigits();
                }
            }
        }
        const end = l.i;
        l.word();
        if (l.i > end) return l.fail(start, l.i, "a number cannot go on with letters");
        return l.token(kind, start);
    }
};

test Lexer {
    const source = "SELECT a.\"b\"\"c\",1.5e3 x'0f'-- c\n/* /* */ */ <>!= ->> $1 $$a'$$ E'\\'' .5 1. é ?";
    var l: Lexer = .{ .s = source };
    const want = [_]Kind{ .word, .word, .@".", .quoted_name, .@",", .float, .blob, .@"<>", .@"<>", .@"->>", .parameter, .dollar_string, .escape_string, .decimal, .decimal, .word, .parameter, .end };
    for (want) |kind| try std.testing.expectEqual(kind, (try l.next()).kind);
    for ([_][]const u8{ "'a", "/* a", "1a", "\"\"", "x'0'", "#", "$" }) |bad| {
        l = .{ .s = bad };
        try std.testing.expectError(error.Syntax, l.next());
        try std.testing.expectEqual(.end, (try l.next()).kind);
    }
}
