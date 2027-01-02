//! Reads SQL into trees. Everything in a tree lives in the arena or the source.

const std = @import("std");
const ast = @import("ast.zig");
const lexer = @import("token.zig");
const Allocator = std.mem.Allocator;
const Expr = ast.Expr;
const Keyword = lexer.Keyword;
const Kind = lexer.Kind;
const Span = lexer.Span;
const Token = lexer.Token;

pub const Error = struct {
    span: Span,
    message: []const u8,

    /// The message, its place, and the line with a mark under it.
    pub fn write(e: Error, source: []const u8, out: *std.Io.Writer) std.Io.Writer.Error!void {
        const at = place(source, e.span.start);
        const start = e.span.start - at.byte;
        const end = std.mem.indexOfScalarPos(u8, source, start, '\n') orelse source.len;
        // Of a long line only what is near
        const from = nearby(source, start, @max(start, e.span.start -| 60));
        const until = nearby(source, from, @min(end, @as(usize, e.span.start) + 60));
        try out.print("line {d}, column {d}: {s}\n  ", .{ at.line, at.column, e.message });
        for (source[from..until]) |c| try out.writeByte(if (c < ' ') ' ' else c);
        try out.writeAll("\n  ");
        try out.splatByteAll(' ', std.unicode.utf8CountCodepoints(source[from..e.span.start]) catch 0);
        const marked = source[e.span.start..std.math.clamp(e.span.end, e.span.start, @max(until, e.span.start))];
        try out.splatByteAll('^', @max(1, std.unicode.utf8CountCodepoints(marked) catch 1));
        try out.writeByte('\n');
    }

    fn nearby(source: []const u8, start: usize, i: usize) usize {
        var at = i;
        while (at > start and at < source.len and source[at] & 0xc0 == 0x80) at -= 1;
        return at;
    }
};

pub const Place = struct {
    /// Both from 1, the column in characters
    line: usize,
    column: usize,
    /// Within the line, from 0
    byte: usize,
};

pub fn place(source: []const u8, offset: usize) Place {
    const start = if (std.mem.lastIndexOfScalar(u8, source[0..offset], '\n')) |i| i + 1 else 0;
    return .{
        .line = std.mem.count(u8, source[0..start], "\n") + 1,
        .column = (std.unicode.utf8CountCodepoints(source[start..offset]) catch offset - start) + 1,
        .byte = offset - start,
    };
}

pub const Result = struct {
    /// Those without an error
    statements: []const ast.Statement,
    /// In the order of the source
    errors: []const Error,
};

pub const max_errors = 20;
/// Of trees, so that whoever walks them needs little stack
pub const max_depth = 500;

/// Statements are separated by semicolons.
pub fn parse(arena: Allocator, source: []const u8) Allocator.Error!Result {
    var p: Parser = .{ .arena = arena, .source = source };
    if (source.len > std.math.maxInt(u32) / 2) {
        return p.only(.{ .start = 0, .end = 0 }, "a script cannot be larger than 2 GB");
    }
    if (!std.unicode.utf8ValidateSlice(source)) return p.only(.{ .start = 0, .end = 0 }, "the script is not UTF-8");
    var tokens: std.ArrayList(Token) = .empty;
    var l: lexer.Lexer = .{ .s = source };
    while (true) {
        const token = l.next() catch {
            if (p.errors.items.len < max_errors) try p.errors.append(arena, .{ .span = l.fault.span, .message = l.fault.message });
            // It mostly stood for some value
            try tokens.append(arena, .{ .kind = .integer, .span = l.fault.span });
            continue;
        };
        try tokens.append(arena, token);
        if (token.kind == .end) break;
    }
    p.tokens = tokens.items;
    if (p.errors.items.len == 0) try p.script() else {
        // What such a script means is a guess: only its tokens are reported
        p.statements.clearRetainingCapacity();
    }
    return .{ .statements = p.statements.items, .errors = p.errors.items };
}

const chained = "comparisons cannot be chained. Use AND, or parentheses";

/// Syntax: there is an entry in `errors`.
const Failure = error{Syntax} || Allocator.Error;

const Parser = struct {
    arena: Allocator,
    source: []const u8,
    tokens: []const Token = &.{},
    i: usize = 0,
    errors: std.ArrayList(Error) = .empty,
    statements: std.ArrayList(ast.Statement) = .empty,
    /// Open brackets before `i`
    brackets: usize = 0,
    nesting: usize = 0,
    /// Of the highest tree read since the current one began
    height: usize = 0,
    too_deep: bool = false,

    fn only(p: *Parser, span: Span, message: []const u8) Allocator.Error!Result {
        try p.errors.append(p.arena, .{ .span = span, .message = message });
        return .{ .statements = &.{}, .errors = p.errors.items };
    }

    // Tokens

    fn peek(p: *const Parser) Token {
        return p.tokens[p.i];
    }

    fn ahead(p: *const Parser, n: usize) Token {
        return p.tokens[@min(p.i + n, p.tokens.len - 1)];
    }

    fn isWord(p: *const Parser, n: usize, word: []const u8) bool {
        const t = p.ahead(n);
        return t.kind == .word and std.ascii.eqlIgnoreCase(t.text(p.source), word);
    }

    fn advance(p: *Parser) Token {
        const t = p.tokens[p.i];
        switch (t.kind) {
            .@"(", .@"[", .@"{" => p.brackets += 1,
            .@")", .@"]", .@"}" => p.brackets -|= 1,
            .end => return t,
            else => {},
        }
        p.i += 1;
        return t;
    }

    fn at(p: *const Parser, keyword: Keyword) bool {
        return p.peek().keyword == keyword;
    }

    fn accept(p: *Parser, keyword: Keyword) bool {
        if (!p.at(keyword)) return false;
        _ = p.advance();
        return true;
    }

    /// All or none
    fn acceptAll(p: *Parser, words: []const Keyword) bool {
        for (words, 0..) |word, i| if (p.ahead(i).keyword != word) return false;
        for (words) |_| _ = p.advance();
        return true;
    }

    fn acceptKind(p: *Parser, kind: Kind) bool {
        if (p.peek().kind != kind) return false;
        _ = p.advance();
        return true;
    }

    fn expect(p: *Parser, keyword: Keyword) Failure!void {
        if (!p.accept(keyword)) return p.unexpected(try std.ascii.allocUpperString(p.arena, @tagName(keyword)));
    }

    fn expectKind(p: *Parser, kind: Kind) Failure!void {
        if (!p.acceptKind(kind)) return p.unexpected(@tagName(kind));
    }

    /// From a token to the last one read
    fn since(p: *const Parser, start: usize) Span {
        return p.tokens[start].span.to(p.tokens[@max(start, p.i -| 1)].span);
    }

    // Errors

    fn fail(p: *Parser, span: Span, comptime format: []const u8, args: anytype) Failure {
        try p.errors.append(p.arena, .{ .span = span, .message = try std.fmt.allocPrint(p.arena, format, args) });
        return error.Syntax;
    }

    fn unsupported(p: *Parser, span: Span, what: []const u8) Failure {
        return p.fail(span, "{s} is not supported", .{what});
    }

    /// `expected` is for people: `a name`, `FROM`.
    fn unexpected(p: *Parser, expected: []const u8) Failure {
        const t = p.peek();
        // `SELECT a FORM t` takes FORM for a name and stops at t
        if (p.i > 0) if (likeKeyword(p.tokens[p.i - 1], p.source)) |keyword| {
            return p.fail(p.tokens[p.i - 1].span, "did you mean {s} instead of {s}?", .{ keyword, p.tokens[p.i - 1].text(p.source) });
        };
        if (likeKeyword(t, p.source)) |keyword| {
            return p.fail(t.span, "expected {s}, found {s}. Did you mean {s}?", .{ expected, t.text(p.source), keyword });
        }
        return p.fail(t.span, "expected {s}, found {s}", .{ expected, try p.describe(t) });
    }

    fn describe(p: *Parser, t: Token) Allocator.Error![]const u8 {
        const text = t.text(p.source);
        if (t.kind == .end) return "the end";
        if (t.keyword) |k| if (lexer.class(k) != .free) return std.ascii.allocUpperString(p.arena, text);
        if (text.len <= 40) return text;
        var end: usize = 37;
        while (text[end] & 0xc0 == 0x80) end -= 1;
        return std.fmt.allocPrint(p.arena, "{s}...", .{text[0..end]});
    }

    /// After an error in a clause: goes to the next one of the same query.
    fn recover(p: *Parser, err: Failure, brackets: usize) Failure!void {
        if (err != error.Syntax or p.too_deep or p.errors.items.len >= max_errors) return err;
        while (true) {
            const t = p.peek();
            if (t.kind == .end or t.kind == .@";" or p.brackets < brackets) return;
            if (p.brackets == brackets and (t.kind == .@")" or isClause(t))) return;
            _ = p.advance();
        }
    }

    fn isClause(t: Token) bool {
        return switch (t.keyword orelse return false) {
            .from, .where, .group, .having, .window, .qualify, .order, .limit, .offset, .fetch, .@"union", .intersect, .except => true,
            else => false,
        };
    }

    /// Whether a list goes on. A comma may also end it, as in DuckDB.
    fn another(p: *Parser) bool {
        if (!p.acceptKind(.@",")) return false;
        const t = p.peek();
        return !(t.kind == .end or t.kind == .@";" or t.kind == .@")" or t.kind == .@"]" or t.kind == .@"}" or isClause(t));
    }

    /// After a clause: anything else than another one is a mistake here, where
    /// what was expected is still known.
    fn endClause(p: *Parser, expected: []const u8) Failure!void {
        const t = p.peek();
        if (t.kind == .end or t.kind == .@";" or t.kind == .@")" or isClause(t)) return;
        if (p.at(.using) and p.isWord(1, "sample")) return;
        try p.refuseKnown();
        return p.unexpected(expected);
    }

    /// Names what other systems have here and we do not.
    fn refuseKnown(p: *Parser) Failure!void {
        const t = p.peek();
        if (t.kind != .word) return;
        const others = [_][]const u8{ "returning", "tablesample", "pivot", "unpivot", "for", "into", "lateral", "asof", "positional", "sample", "cluster", "distribute", "sort", "connect", "start", "using" };
        for (others) |word| if (std.ascii.eqlIgnoreCase(word, t.text(p.source))) {
            return p.unsupported(t.span, try std.ascii.allocUpperString(p.arena, t.text(p.source)));
        };
        if (t.keyword == .on and std.ascii.eqlIgnoreCase(p.ahead(1).text(p.source), "conflict")) return p.unsupported(t.span, "ON CONFLICT");
    }

    // Depth

    fn enter(p: *Parser) Failure!usize {
        p.nesting += 1;
        const outer = p.height;
        p.height = 0;
        if (p.nesting > max_depth) return p.tooDeep();
        return outer;
    }

    fn leave(p: *Parser, outer: usize) void {
        p.nesting -= 1;
        p.height = @max(outer, p.height + 1);
    }

    /// What was read became part of something larger.
    fn grow(p: *Parser) Failure!void {
        p.height += 1;
        if (p.height + p.nesting > max_depth) return p.tooDeep();
    }

    fn tooDeep(p: *Parser) Failure {
        p.too_deep = true;
        return p.fail(p.peek().span, "this is nested more than {d} levels deep", .{max_depth});
    }

    fn new(p: *Parser, value: anytype) Allocator.Error!*const @TypeOf(value) {
        const pointer = try p.arena.create(@TypeOf(value));
        pointer.* = value;
        return pointer;
    }

    // Names

    const Allowed = enum {
        /// Of a column or table, by itself
        free,
        /// Also what cannot be mistaken for a clause
        function,
        /// After `AS` or a point
        any,
    };

    fn isName(t: Token, allowed: Allowed) bool {
        if (t.kind == .quoted_name) return true;
        if (t.kind != .word) return false;
        const class = lexer.class(t.keyword orelse return true);
        return switch (allowed) {
            .free => class == .free,
            .function => class != .reserved,
            .any => true,
        };
    }

    fn readName(p: *Parser, allowed: Allowed) Failure!ast.Name {
        if (!isName(p.peek(), allowed)) return p.unexpected("a name");
        return p.toName(p.advance());
    }

    fn toName(p: *Parser, t: Token) Allocator.Error!ast.Name {
        const text = t.text(p.source);
        if (t.kind != .quoted_name) return .{ .text = text, .span = t.span };
        return .{ .text = try p.unquote(text), .quoted = true, .span = t.span };
    }

    /// Without the quotes, and each doubled one once
    fn unquote(p: *Parser, text: []const u8) Allocator.Error![]const u8 {
        const quote = text[0];
        const inner = text[1 .. text.len - 1];
        if (std.mem.indexOfScalar(u8, inner, quote) == null) return inner;
        return std.mem.replaceOwned(u8, p.arena, inner, &.{ quote, quote }, &.{quote});
    }

    fn readPath(p: *Parser) Failure!ast.Path {
        var names: std.ArrayList(ast.Name) = .empty;
        try names.append(p.arena, try p.readName(.free));
        while (p.acceptKind(.@".")) try names.append(p.arena, try p.readName(.any));
        return names.items;
    }

    /// `(a, b)`
    fn nameList(p: *Parser) Failure![]const ast.Name {
        try p.expectKind(.@"(");
        var list: std.ArrayList(ast.Name) = .empty;
        while (true) {
            try list.append(p.arena, try p.readName(.free));
            if (!p.acceptKind(.@",")) break;
        }
        try p.expectKind(.@")");
        return list.items;
    }

    fn isString(t: Token) bool {
        return t.kind == .string or t.kind == .escape_string or t.kind == .dollar_string;
    }

    fn readString(p: *Parser) Failure![]const u8 {
        const t = p.peek();
        if (!isString(t)) return p.unexpected("text in single quotes");
        _ = p.advance();
        const text = t.text(p.source);
        switch (t.kind) {
            .string => return p.unquote(text),
            .dollar_string => {
                const tag = std.mem.indexOfScalarPos(u8, text, 1, '$').? + 1;
                return text[tag .. text.len - tag];
            },
            else => {},
        }
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 2;
        while (i < text.len - 1) : (i += 1) {
            if (text[i] == '\'') i += 1;
            if (text[i] != '\\') {
                try out.append(p.arena, text[i]);
                continue;
            }
            i += 1;
            const digits: usize = switch (text[i]) {
                'x' => 2,
                'u' => 4,
                'U' => 8,
                else => 0,
            };
            const code: u21 = switch (text[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'b' => 8,
                'f' => 12,
                '\\', '\'', '"' => text[i],
                'x', 'u', 'U' => blk: {
                    const word = text[i + 1 .. @min(text.len - 1, i + 1 + digits)];
                    const code = if (word.len == digits) std.fmt.parseInt(u32, word, 16) catch null else null;
                    i += digits;
                    // One byte alone would not always be UTF-8
                    if (code == null or code.? == 0 or code.? > (if (digits == 2) @as(u32, 0x7f) else 0x10ffff)) break :blk 0;
                    break :blk @intCast(code.?);
                },
                else => 0,
            };
            var buffer: [4]u8 = undefined;
            const n = if (code == 0) 0 else std.unicode.utf8Encode(code, &buffer) catch 0;
            if (n == 0) return p.fail(t.span, "this text has a backslash with an unknown meaning", .{});
            try out.appendSlice(p.arena, buffer[0..n]);
        }
        return out.items;
    }

    // Expressions, by the precedence of PostgreSQL

    fn expression(p: *Parser) Failure!Expr {
        return p.above(1);
    }

    fn expressions(p: *Parser) Failure![]const Expr {
        var items: std.ArrayList(Expr) = .empty;
        while (true) {
            try items.append(p.arena, try p.expression());
            if (!p.another()) return items.items;
        }
    }

    const Operator = struct { op: ast.Binary, level: u8 };

    fn operator(kind: Kind) ?Operator {
        return switch (kind) {
            .@"**" => .{ .op = .@"^", .level = 10 },
            inline else => |k| {
                if (!@hasField(ast.Binary, @tagName(k))) return null;
                const op = @field(ast.Binary, @tagName(k));
                return .{
                    .op = op,
                    .level = switch (op) {
                        .@"=", .@"<>", .@"<", .@"<=", .@">", .@">=" => 5,
                        .@"+", .@"-" => 8,
                        .@"*", .@"/", .@"//", .@"%" => 9,
                        .@"^" => 10,
                        // Like LIKE
                        .@"~", .@"!~" => 6,
                        else => 7,
                    },
                };
            },
        };
    }

    /// An expression whose operators all bind at least as strong as `min`.
    fn above(p: *Parser, min: u8) Failure!Expr {
        const outer = try p.enter();
        defer p.leave(outer);
        const start = p.i;
        var left = try p.prefix(min);
        // How strong the last operator of `left` binds
        var level: u8 = if (p.tokens[start].kind == .@"(") 99 else switch (left.kind) {
            .not => 3,
            .unary => |u| if (u.op == .@"~") 8 else 13,
            .lambda => 0,
            else => 99,
        };
        while (true) {
            const kind = try p.suffix(&left, min, &level) orelse return left;
            try p.grow();
            left = .{ .span = p.since(start), .kind = kind };
        }
    }

    /// Before an operator that takes in all of `left`. `a IN (b) + c` could only
    /// mean `(a IN (b)) + c`, but does not look like it.
    fn bind(p: *Parser, left: *u8, level: u8) Failure!void {
        if (level > left.* or (level == left.* and level == 6)) {
            return p.fail(p.peek().span, "what stands before {s} needs parentheses", .{try p.describe(p.peek())});
        }
        left.* = level;
    }

    /// What follows `left` and takes it in, if anything.
    fn suffix(p: *Parser, left: *Expr, min: u8, bound: *u8) Failure!?Expr.Kind {
        const t = p.peek();
        if (operator(t.kind)) |o| {
            if (o.level < min) return null;
            // PostgreSQL, DuckDB and SQLite each read `a || b << c` in their own way
            if (bound.* == 7 and left.kind == .binary) switch (o.op) {
                .@"|", .@"&", .@"<<", .@">>" => switch (left.kind.binary.op) {
                    .@"||", .@"->", .@"->>" => bound.* = 0,
                    else => {},
                },
                else => {},
            };
            try p.bind(bound, o.level);
            _ = p.advance();
            if (o.level == 5) if (try p.quantified(left.*, o.op)) |kind| return kind;
            const right = try p.above(o.level + 1);
            if (o.level == 5) if (operator(p.peek().kind)) |again| if (again.level == 5) {
                return p.fail(p.peek().span, chained, .{});
            };
            return .{ .binary = .{ .op = o.op, .left = try p.new(left.*), .right = try p.new(right) } };
        }
        switch (t.kind) {
            .@"[" => {
                try p.bind(bound, 14);
                return try p.subscript(left.*);
            },
            .@"::" => {
                try p.bind(bound, 14);
                _ = p.advance();
                return .{ .cast = .{ .operand = try p.new(left.*), .type = try p.dataType(), .is_try = false } };
            },
            .@"." => {
                try p.bind(bound, 14);
                _ = p.advance();
                return .{ .field = .{ .operand = try p.new(left.*), .name = try p.readName(.any) } };
            },
            .word => {},
            else => return null,
        }
        switch (t.keyword orelse return null) {
            .@"or", .@"and" => |k| {
                const level: u8 = if (k == .@"or") 1 else 2;
                if (level < min) return null;
                try p.bind(bound, level);
                var items: std.ArrayList(Expr) = .empty;
                try items.append(p.arena, left.*);
                while (p.accept(k)) try items.append(p.arena, try p.above(level + 1));
                return if (k == .@"or") .{ .@"or" = items.items } else .{ .@"and" = items.items };
            },
            .is => {
                if (min > 4) return null;
                const again = bound.* == 4;
                try p.bind(bound, 4);
                _ = p.advance();
                const negated = p.accept(.not);
                const operand = try p.new(left.*);
                if (p.accept(.null)) return .{ .is = .{ .operand = operand, .what = .null, .negated = negated } };
                if (p.accept(.true)) return .{ .is = .{ .operand = operand, .what = .true, .negated = negated } };
                if (p.accept(.false)) return .{ .is = .{ .operand = operand, .what = .false, .negated = negated } };
                if (p.accept(.unknown)) return .{ .is = .{ .operand = operand, .what = .unknown, .negated = negated } };
                if (!p.accept(.distinct)) return p.unexpected("NULL, TRUE, FALSE, UNKNOWN or DISTINCT FROM");
                try p.expect(.from);
                if (left.kind == .is_distinct and again) return p.fail(t.span, chained, .{});
                return .{ .is_distinct = .{ .left = operand, .right = try p.new(try p.above(5)), .negated = negated } };
            },
            .isnull, .notnull => |k| {
                if (min > 4) return null;
                try p.bind(bound, 4);
                _ = p.advance();
                return .{ .is = .{ .operand = try p.new(left.*), .what = .null, .negated = k == .notnull } };
            },
            .not => {
                const next = p.ahead(1).keyword orelse return null;
                switch (next) {
                    .between, .in, .like, .ilike, .similar, .glob => {},
                    else => return null,
                }
                if (min > 6) return null;
                try p.bind(bound, 6);
                _ = p.advance();
                return try p.range(left.*, true);
            },
            .between, .in, .like, .ilike, .similar, .glob => {
                if (min > 6) return null;
                try p.bind(bound, 6);
                return try p.range(left.*, false);
            },
            .at => {
                if (min > 11 or p.ahead(1).keyword != .time) return null;
                try p.bind(bound, 11);
                _ = p.advance();
                _ = p.advance();
                try p.expect(.zone);
                const zone = try p.above(13);
                // Is it the zone or the result? PostgreSQL and DuckDB do not agree
                if (p.at(.collate)) return p.fail(p.peek().span, "what stands before COLLATE needs parentheses", .{});
                const arguments = try p.arena.dupe(ast.Call.Argument, &.{ .{ .value = zone }, .{ .value = left.* } });
                return .{ .call = .{ .name = try p.known("timezone", t.span), .arguments = arguments } };
            },
            .collate => {
                if (min > 12) return null;
                try p.bind(bound, 12);
                _ = p.advance();
                return .{ .collate = .{ .operand = try p.new(left.*), .collation = try p.readPath() } };
            },
            else => return null,
        }
    }

    fn known(p: *Parser, function: []const u8, span: Span) Allocator.Error!ast.Path {
        return p.arena.dupe(ast.Name, &.{.{ .text = function, .span = span }});
    }

    /// `= ANY (SELECT …)`
    fn quantified(p: *Parser, left: Expr, op: ast.Binary) Failure!?Expr.Kind {
        const all = p.at(.all);
        if ((!all and !p.at(.any) and !p.at(.some)) or p.ahead(1).kind != .@"(") return null;
        _ = p.advance();
        _ = p.advance();
        // `ANY (list)` is ANY over its elements
        const q = if (p.startsQuery() or p.peek().kind == .@"(") try p.wantQuery() else blk: {
            const list = try p.expression();
            const items = try p.arena.dupe(ast.Select.Item, &.{.{ .expr = .{ .span = list.span, .kind = try p.simpleCall("unnest", list.span, &.{list}) } }});
            break :blk try p.new(ast.Query{ .span = list.span, .body = .{ .select = try p.new(ast.Select{ .items = items }) } });
        };
        try p.expectKind(.@")");
        return .{ .quantified = .{ .op = op, .operand = try p.new(left), .all = all, .query = q } };
    }

    fn range(p: *Parser, left: Expr, negated: bool) Failure!Expr.Kind {
        const operand = try p.new(left);
        const t = p.advance();
        switch (t.keyword.?) {
            .between => {
                if (p.at(.symmetric)) return p.unsupported(p.peek().span, "BETWEEN SYMMETRIC");
                const low = try p.new(try p.above(7));
                try p.expect(.@"and");
                return .{ .between = .{ .operand = operand, .low = low, .high = try p.new(try p.above(7)), .negated = negated } };
            },
            .in => {
                try p.expectKind(.@"(");
                if (p.startsQuery()) {
                    const q = try p.readQuery();
                    try p.expectKind(.@")");
                    return .{ .in_query = .{ .operand = operand, .query = q, .negated = negated } };
                }
                const start = p.i;
                const first = try p.queryOr(try p.expression(), start);
                if (first.kind == .query and p.acceptKind(.@")")) {
                    return .{ .in_query = .{ .operand = operand, .query = first.kind.query, .negated = negated } };
                }
                var items: std.ArrayList(Expr) = .empty;
                try items.append(p.arena, first);
                while (p.another()) try items.append(p.arena, try p.expression());
                if (!p.acceptKind(.@")")) return p.unexpected(", or )");
                return .{ .in_list = .{ .operand = operand, .items = items.items, .negated = negated } };
            },
            else => |k| {
                if (k == .similar) try p.expect(.to);
                const pattern = try p.new(try p.above(7));
                const escape: ?*const Expr = if (k != .glob and p.accept(.escape)) try p.new(try p.above(7)) else null;
                return .{ .like = .{
                    .operand = operand,
                    .pattern = pattern,
                    .escape = escape,
                    .kind = if (k == .like) .like else if (k == .ilike) .ilike else if (k == .glob) .glob else .similar,
                    .negated = negated,
                } };
            },
        }
    }

    fn subscript(p: *Parser, left: Expr) Failure!Expr.Kind {
        _ = p.advance();
        const operand = try p.new(left);
        const from: ?*const Expr = if (p.peek().kind == .@":") null else try p.new(try p.expression());
        if (p.acceptKind(.@":")) {
            const to: ?*const Expr = if (p.peek().kind == .@"]") null else try p.new(try p.expression());
            if (p.peek().kind == .@":") return p.unsupported(p.peek().span, "a step in a slice");
            try p.expectKind(.@"]");
            return .{ .slice = .{ .operand = operand, .from = from, .to = to } };
        }
        try p.expectKind(.@"]");
        return .{ .subscript = .{ .operand = operand, .index = from.? } };
    }

    fn prefix(p: *Parser, min: u8) Failure!Expr {
        const start = p.i;
        const t = p.peek();
        const text = t.text(p.source);
        const kind: Expr.Kind = switch (t.kind) {
            .integer, .decimal, .float => blk: {
                _ = p.advance();
                const digits = if (std.mem.indexOfScalar(u8, text, '_') == null) text else try std.mem.replaceOwned(u8, p.arena, text, "_", "");
                break :blk switch (t.kind) {
                    .integer => .{ .integer = digits },
                    .decimal => .{ .decimal = digits },
                    else => .{ .float = digits },
                };
            },
            .string, .escape_string, .dollar_string => .{ .string = try p.readString() },
            .blob => blk: {
                _ = p.advance();
                const bytes = try p.arena.alloc(u8, (text.len - 3) / 2);
                _ = std.fmt.hexToBytes(bytes, text[2 .. text.len - 1]) catch unreachable;
                break :blk .{ .blob = bytes };
            },
            .parameter => blk: {
                _ = p.advance();
                break :blk .{ .parameter = text[1..] };
            },
            .@"(" => return p.parentheses(),
            .@"[" => blk: {
                _ = p.advance();
                const items: []const Expr = if (p.peek().kind == .@"]") &.{} else try p.expressions();
                if (items.len == 1 and p.isWord(0, "for")) break :blk try p.comprehension(items[0], t.span);
                if (!p.acceptKind(.@"]")) return p.unexpected(", or ]");
                break :blk .{ .array = items };
            },
            .@"{" => .{ .@"struct" = try p.entries() },
            .@"-", .@"+", .@"~" => blk: {
                _ = p.advance();
                const op: ast.Unary = if (t.kind == .@"-") .@"-" else if (t.kind == .@"+") .@"+" else .@"~";
                // PostgreSQL takes ~ for one of the weaker operators
                break :blk .{ .unary = .{ .op = op, .operand = try p.new(try p.above(if (op == .@"~") 8 else 13)) } };
            },
            .word => try p.wordExpr(t, min),
            .quoted_name => try p.columnOrCall(),
            else => return p.unexpected("an expression"),
        };
        return .{ .span = p.since(start), .kind = kind };
    }

    fn wordExpr(p: *Parser, t: Token, min: u8) Failure!Expr.Kind {
        const next = p.ahead(1);
        const is_call = next.kind == .@"(";
        const keyword = t.keyword orelse return p.columnOrCall();
        switch (keyword) {
            .null, .true, .false => {
                _ = p.advance();
                return if (keyword == .null) .null else .{ .boolean = keyword == .true };
            },
            .not => if (min <= 3) {
                _ = p.advance();
                return .{ .not = try p.new(try p.above(3)) };
            },
            .case => return p.readCase(),
            .cast, .try_cast => if (is_call) return p.readCast(keyword == .try_cast),
            .exists => if (is_call) return p.readExists(),
            .interval => switch (next.kind) {
                .string, .escape_string, .dollar_string, .integer, .decimal, .@"(", .parameter => return p.readInterval(),
                else => {},
            },
            .extract => if (is_call) return p.readExtract(),
            .substring => if (is_call) return p.substring(),
            .position => if (is_call) return p.position(),
            .trim => if (is_call) return p.trim(),
            .array => if (next.kind == .@"[") {
                _ = p.advance();
                return (try p.prefix(min)).kind;
            } else if (is_call) {
                const inner = p.ahead(2).keyword;
                if (inner == .select or inner == .with) return p.arrayOfQuery();
            },
            .row => if (is_call) return p.readRow(),
            .map => if (next.kind == .@"{") return p.readMap(),
            .lambda => return p.readLambda(),
            .time, .timestamp => if (next.keyword == .with or next.keyword == .without) return p.typed(),
            else => {},
        }
        return p.columnOrCall();
    }

    // These are not in `wordExpr` because it is on the stack once per level, and
    // a debug build gives every value of every branch a place there. `endCall` and
    // `readStar` are on their own for the same reason.

    fn readCast(p: *Parser, is_try: bool) Failure!Expr.Kind {
        _ = p.advance();
        _ = p.advance();
        const operand = try p.new(try p.expression());
        try p.expect(.as);
        const to = try p.dataType();
        try p.expectKind(.@")");
        return .{ .cast = .{ .operand = operand, .type = to, .is_try = is_try } };
    }

    fn readExists(p: *Parser) Failure!Expr.Kind {
        _ = p.advance();
        _ = p.advance();
        const q = try p.wantQuery();
        try p.expectKind(.@")");
        return .{ .exists = q };
    }

    fn readExtract(p: *Parser) Failure!Expr.Kind {
        _ = p.advance();
        _ = p.advance();
        const field = if (isString(p.peek())) try p.readString() else (try p.readName(.function)).text;
        try p.expect(.from);
        const operand = try p.new(try p.expression());
        try p.expectKind(.@")");
        return .{ .extract = .{ .field = try std.ascii.allocLowerString(p.arena, field), .operand = operand } };
    }

    /// `position(a IN b)` and with a comma
    fn position(p: *Parser) Failure!Expr.Kind {
        const span = p.advance().span;
        _ = p.advance();
        const part = try p.above(7);
        if (p.accept(.in)) {
            const whole = try p.above(7);
            try p.expectKind(.@")");
            return p.simpleCall("position", span, &.{ whole, part });
        }
        try p.expectKind(.@",");
        const second = try p.expression();
        try p.expectKind(.@")");
        return p.simpleCall("position", span, &.{ part, second });
    }

    /// `ARRAY(SELECT …)`
    fn arrayOfQuery(p: *Parser) Failure!Expr.Kind {
        const span = p.advance().span;
        const start = p.i;
        _ = p.advance();
        const q = try p.readQuery();
        try p.expectKind(.@")");
        return p.simpleCall("array", span, &.{.{ .span = p.since(start), .kind = .{ .query = q } }});
    }

    fn readRow(p: *Parser) Failure!Expr.Kind {
        _ = p.advance();
        _ = p.advance();
        const items: []const Expr = if (p.peek().kind == .@")") &.{} else try p.expressions();
        try p.expectKind(.@")");
        return .{ .row = items };
    }

    /// `MAP {'a': 1}`
    fn readMap(p: *Parser) Failure!Expr.Kind {
        _ = p.advance();
        _ = p.advance();
        var pairs: std.ArrayList(Expr.Pair) = .empty;
        while (p.peek().kind != .@"}") {
            const key = try p.expression();
            try p.expectKind(.@":");
            try pairs.append(p.arena, .{ .key = key, .value = try p.expression() });
            if (!p.acceptKind(.@",")) break;
        }
        try p.expectKind(.@"}");
        return .{ .map = pairs.items };
    }

    /// `LAMBDA x, y: x + y`
    fn readLambda(p: *Parser) Failure!Expr.Kind {
        _ = p.advance();
        var parameters: std.ArrayList(ast.Name) = .empty;
        while (true) {
            try parameters.append(p.arena, try p.readName(.free));
            if (!p.acceptKind(.@",")) break;
        }
        try p.expectKind(.@":");
        return .{ .lambda = .{ .parameters = parameters.items, .body = try p.new(try p.expression()) } };
    }

    fn simpleCall(p: *Parser, function: []const u8, span: Span, values: []const Expr) Failure!Expr.Kind {
        const arguments = try p.arena.alloc(ast.Call.Argument, values.len);
        for (arguments, values) |*argument, value| argument.* = .{ .value = value };
        return .{ .call = .{ .name = try p.known(function, span), .arguments = arguments } };
    }

    /// `[x + 1 FOR x IN list IF x > 2]` from FOR on. It means the same as calls of
    /// LIST_TRANSFORM and LIST_FILTER.
    fn comprehension(p: *Parser, body: Expr, span: Span) Failure!Expr.Kind {
        const start = p.i;
        _ = p.advance();
        var parameters: std.ArrayList(ast.Name) = .empty;
        while (true) {
            try parameters.append(p.arena, try p.readName(.free));
            if (!p.acceptKind(.@",")) break;
        }
        try p.expect(.in);
        var list = try p.expression();
        var condition: ?Expr = null;
        if (p.isWord(0, "if")) {
            _ = p.advance();
            condition = try p.expression();
        }
        if (!p.acceptKind(.@"]")) return p.unexpected("]");
        const whole = p.since(start);
        if (condition) |c| {
            if (parameters.items.len == 1) {
                list = .{ .span = whole, .kind = try p.simpleCall("list_filter", span, &.{ list, try p.lambda(parameters.items, c) }) };
            } else {
                // The number is the one before the filter. So both happen in one LAMBDA, whose
                // values are in structs as they can be null.
                const name: ast.Name = .{ .text = "value", .span = span };
                const row: Expr = .{ .span = whole, .kind = .{ .column = try p.arena.dupe(ast.Name, &.{name}) } };
                const wrapped: Expr = .{ .span = body.span, .kind = .{ .@"struct" = try p.arena.dupe(Expr.Entry, &.{.{ .name = name, .value = body }}) } };
                const some: Expr = .{ .span = body.span, .kind = .{ .case = .{ .operand = null, .branches = try p.arena.dupe(Expr.Branch, &.{.{ .when = c, .then = wrapped }}), .otherwise = null } } };
                const all: Expr = .{ .span = whole, .kind = try p.simpleCall("list_transform", span, &.{ list, try p.lambda(parameters.items, some) }) };
                const there: Expr = .{ .span = whole, .kind = .{ .is = .{ .operand = try p.new(row), .what = .null, .negated = true } } };
                const kept: Expr = .{ .span = whole, .kind = try p.simpleCall("list_filter", span, &.{ all, try p.lambda(&.{name}, there) }) };
                const value: Expr = .{ .span = body.span, .kind = .{ .field = .{ .operand = try p.new(row), .name = name } } };
                return p.simpleCall("list_transform", span, &.{ kept, try p.lambda(&.{name}, value) });
            }
        }
        return p.simpleCall("list_transform", span, &.{ list, try p.lambda(parameters.items, body) });
    }

    fn lambda(p: *Parser, parameters: []const ast.Name, body: Expr) Failure!Expr {
        return .{ .span = body.span, .kind = .{ .lambda = .{ .parameters = try p.arena.dupe(ast.Name, parameters), .body = try p.new(body) } } };
    }

    /// `substring(a FROM 1 FOR 2)` and with commas
    fn substring(p: *Parser) Failure!Expr.Kind {
        const span = p.advance().span;
        _ = p.advance();
        var values: std.ArrayList(Expr) = .empty;
        try values.append(p.arena, try p.expression());
        if (p.accept(.from)) {
            try values.append(p.arena, try p.expression());
            if (p.accept(.@"for")) try values.append(p.arena, try p.expression());
        } else if (p.at(.@"for")) {
            try values.append(p.arena, .{ .span = p.advance().span, .kind = .{ .integer = "1" } });
            try values.append(p.arena, try p.expression());
        } else while (p.acceptKind(.@",")) try values.append(p.arena, try p.expression());
        try p.expectKind(.@")");
        return p.simpleCall("substring", span, values.items);
    }

    /// `trim(LEADING 'x' FROM a)` becomes `ltrim(a, 'x')`
    fn trim(p: *Parser) Failure!Expr.Kind {
        const span = p.advance().span;
        _ = p.advance();
        var function: []const u8 = "trim";
        const has_side = p.at(.leading) or p.at(.trailing) or p.at(.both);
        if (has_side) function = switch (p.advance().keyword.?) {
            .leading => "ltrim",
            .trailing => "rtrim",
            else => "trim",
        };
        var values: std.ArrayList(Expr) = .empty;
        if (!(has_side and p.accept(.from))) {
            const first = try p.expression();
            if (p.accept(.from)) {
                try values.appendSlice(p.arena, &.{ try p.expression(), first });
            } else try values.append(p.arena, first);
        }
        if (values.items.len < 2) {
            if (values.items.len == 0) try values.append(p.arena, try p.expression());
            while (p.acceptKind(.@",")) try values.append(p.arena, try p.expression());
        }
        try p.expectKind(.@")");
        return p.simpleCall(function, span, values.items);
    }

    fn readCase(p: *Parser) Failure!Expr.Kind {
        _ = p.advance();
        const operand: ?*const Expr = if (p.at(.when)) null else try p.new(try p.expression());
        var branches: std.ArrayList(Expr.Branch) = .empty;
        while (p.accept(.when)) {
            const when = try p.expression();
            try p.expect(.then);
            try branches.append(p.arena, .{ .when = when, .then = try p.expression() });
        }
        if (branches.items.len == 0) return p.unexpected("WHEN");
        const otherwise: ?*const Expr = if (p.accept(.@"else")) try p.new(try p.expression()) else null;
        if (!p.accept(.end)) return p.unexpected(if (otherwise == null) "WHEN, ELSE or END" else "END");
        return .{ .case = .{ .operand = operand, .branches = branches.items, .otherwise = otherwise } };
    }

    fn readInterval(p: *Parser) Failure!Expr.Kind {
        _ = p.advance();
        const start = p.i;
        const value: Expr = if (p.peek().kind == .@"(") blk: {
            _ = p.advance();
            const inner = try p.expression();
            try p.expectKind(.@")");
            break :blk .{ .span = p.since(start), .kind = inner.kind };
        } else try p.prefix(13);
        const unit = unitOf(p.peek().text(p.source));
        if (unit != null and p.peek().kind == .word) {
            _ = p.advance();
            if (p.at(.to)) return p.unsupported(p.peek().span, "an interval with a range of units");
        }
        return .{ .interval = .{ .value = try p.new(value), .unit = unit } };
    }

    fn unitOf(text: []const u8) ?ast.Unit {
        for (std.enums.values(ast.Unit)) |unit| {
            const word = @tagName(unit);
            if (std.ascii.startsWithIgnoreCase(text, word) and
                (text.len == word.len or (text.len == word.len + 1 and std.ascii.toLower(text[word.len]) == 's'))) return unit;
        }
        return null;
    }

    fn typed(p: *Parser) Failure!Expr.Kind {
        const t = try p.dataType();
        return .{ .typed = .{ .type = t, .text = try p.readString() } };
    }

    /// `{'a': 1, b: 2}`
    fn entries(p: *Parser) Failure![]const Expr.Entry {
        _ = p.advance();
        var items: std.ArrayList(Expr.Entry) = .empty;
        while (true) {
            const t = p.peek();
            const key: ast.Name = if (isString(t)) .{ .text = try p.readString(), .quoted = true, .span = t.span } else try p.readName(.any);
            try p.expectKind(.@":");
            try items.append(p.arena, .{ .name = key, .value = try p.expression() });
            if (!p.acceptKind(.@",")) break;
        }
        if (!p.acceptKind(.@"}")) return p.unexpected(", or }");
        return items.items;
    }

    fn columnOrCall(p: *Parser) Failure!Expr.Kind {
        const t = p.peek();
        const next = p.ahead(1);
        // `date '2024-01-01'`
        if (isString(next) and isName(t, .function)) return p.typed();
        if (!isName(t, if (next.kind == .@"(") .function else .free)) return p.unexpected("an expression");
        var parts: std.ArrayList(ast.Name) = .empty;
        try parts.append(p.arena, try p.toName(p.advance()));
        while (p.acceptKind(.@".")) try parts.append(p.arena, try p.readName(.any));
        if (p.peek().kind == .@"(") return .{ .call = try p.readCall(parts.items) };
        return .{ .column = parts.items };
    }

    /// `p.i` is at the parenthesis.
    fn readCall(p: *Parser, function: ast.Path) Failure!ast.Call {
        _ = p.advance();
        var c: ast.Call = .{ .name = function };
        if (p.accept(.distinct)) c.distinct = true else _ = p.accept(.all);
        c.arguments = try p.callArguments();
        try p.endCall(&c);
        return c;
    }

    fn callArguments(p: *Parser) Failure![]const ast.Call.Argument {
        var arguments: std.ArrayList(ast.Call.Argument) = .empty;
        if (p.peek().kind != .@")" and !p.at(.order)) while (true) {
            const argument = try arguments.addOne(p.arena);
            argument.* = .{ .value = undefined };
            if (p.ahead(1).kind == .@"=>") {
                argument.name = try p.readName(.any);
                _ = p.advance();
            }
            if (p.peek().kind == .@"*" and p.isWord(1, "columns") and p.ahead(2).kind == .@"(") {
                _ = p.advance();
                argument.unpack = true;
                argument.value = try p.expression();
                if (argument.value.kind != .call) return p.fail(argument.value.span, "only COLUMNS(...) can follow this *", .{});
            } else argument.value = try p.starOr();
            if (!p.another()) break;
        };
        return arguments.items;
    }

    /// What follows the arguments, and the parenthesis
    fn endCall(p: *Parser, c: *ast.Call) Failure!void {
        if (p.at(.order)) c.order_by = try p.orderBy();
        try p.nulls(c);
        if (!p.acceptKind(.@")")) return p.unexpected(", or )");
        if (p.at(.within) and p.ahead(1).keyword == .group) {
            _ = p.advance();
            _ = p.advance();
            try p.expectKind(.@"(");
            c.within_group = try p.orderBy();
            try p.expectKind(.@")");
        }
        if (p.at(.filter) and p.ahead(1).kind == .@"(") {
            _ = p.advance();
            _ = p.advance();
            _ = p.accept(.where);
            c.filter = try p.new(try p.expression());
            try p.expectKind(.@")");
        }
        if (c.nulls == null) try p.nulls(c);
        if (p.at(.over) and (p.ahead(1).kind == .@"(" or isName(p.ahead(1), .free))) {
            _ = p.advance();
            c.over = if (p.peek().kind == .@"(") .{ .window = try p.readWindow() } else .{ .name = try p.readName(.free) };
        }
    }

    fn nulls(p: *Parser, c: *ast.Call) Failure!void {
        if (p.acceptAll(&.{ .ignore, .nulls })) c.nulls = .ignore;
        if (p.acceptAll(&.{ .respect, .nulls })) c.nulls = .respect;
    }

    /// `*`, `t.*` with what may follow, or an expression
    fn starOr(p: *Parser) Failure!Expr {
        var n: usize = 0;
        while (isName(p.ahead(n), if (n == 0) .free else .any) and p.ahead(n + 1).kind == .@".") n += 2;
        return if (p.ahead(n).kind == .@"*") p.readStar() else p.expression();
    }

    fn readStar(p: *Parser) Failure!Expr {
        const start = p.i;
        var star: Expr.Star = .{};
        var of: std.ArrayList(ast.Name) = .empty;
        while (p.peek().kind != .@"*") {
            try of.append(p.arena, try p.toName(p.advance()));
            _ = p.advance();
        }
        _ = p.advance();
        star.of = of.items;
        // EXCEPT is also what stands between two queries
        const next = p.ahead(1).kind;
        const is_except = p.at(.except) and next == .@"(" and p.ahead(2).keyword != .select and p.ahead(2).keyword != .with and p.ahead(2).keyword != .values and p.ahead(2).kind != .@"(";
        if (is_except or (p.at(.exclude) and (next == .@"(" or isName(p.ahead(1), .free)))) {
            _ = p.advance();
            star.exclude = if (p.peek().kind == .@"(") try p.nameList() else try p.arena.dupe(ast.Name, &.{try p.readName(.free)});
        }
        if (p.at(.replace) and p.ahead(1).kind == .@"(") {
            _ = p.advance();
            _ = p.advance();
            var items: std.ArrayList(Expr.Entry) = .empty;
            while (true) {
                const value = try p.expression();
                try p.expect(.as);
                try items.append(p.arena, .{ .value = value, .name = try p.readName(.any) });
                if (!p.acceptKind(.@",")) break;
            }
            try p.expectKind(.@")");
            star.replace = items.items;
        }
        if (p.at(.rename) and p.ahead(1).kind == .@"(") {
            _ = p.advance();
            _ = p.advance();
            var items: std.ArrayList(Expr.Star.Rename) = .empty;
            while (true) {
                const from = try p.readName(.free);
                try p.expect(.as);
                try items.append(p.arena, .{ .from = from, .to = try p.readName(.any) });
                if (!p.acceptKind(.@",")) break;
            }
            try p.expectKind(.@")");
            star.rename = items.items;
        }
        const negated = p.at(.not);
        if (p.ahead(@intFromBool(negated)).keyword) |k| switch (k) {
            .like, .ilike, .similar, .glob => {
                if (negated) _ = p.advance();
                _ = p.advance();
                if (k == .similar) try p.expect(.to);
                if (!isString(p.peek())) return p.unexpected("a pattern in quotes");
                star.like = .{ .pattern = try p.readString(), .negated = negated, .kind = switch (k) {
                    .like => .like,
                    .ilike => .ilike,
                    .glob => .glob,
                    else => .similar,
                } };
            },
            else => {},
        };
        return .{ .span = p.since(start), .kind = .{ .star = star } };
    }

    /// `(1 + 2)`, `(1, 2)`, `(SELECT 1)`, `((SELECT 1) UNION (SELECT 2))`
    fn parentheses(p: *Parser) Failure!Expr {
        const start = p.i;
        _ = p.advance();
        if (p.startsQuery()) {
            const q = try p.readQuery();
            try p.expectKind(.@")");
            return .{ .span = p.since(start), .kind = .{ .query = q } };
        }
        const inner = p.i;
        var first = try p.queryOr(try p.expression(), inner);
        if (p.peek().kind == .@",") {
            var items: std.ArrayList(Expr) = .empty;
            try items.append(p.arena, first);
            while (p.acceptKind(.@",")) try items.append(p.arena, try p.expression());
            if (!p.acceptKind(.@")")) return p.unexpected(", or )");
            return .{ .span = p.since(start), .kind = .{ .row = items.items } };
        }
        try p.expectKind(.@")");
        first.span = p.since(start);
        return first;
    }

    /// If `first` is a query in parentheses that goes on as a larger one, all of it.
    fn queryOr(p: *Parser, first: Expr, start: usize) Failure!Expr {
        if (first.kind != .query or !p.continuesQuery()) return first;
        const q = try p.queryFrom(.{ .query = first.kind.query }, start);
        return .{ .span = p.since(start), .kind = .{ .query = q } };
    }

    // Types

    fn dataType(p: *Parser) Failure!ast.DataType {
        const outer = try p.enter();
        defer p.leave(outer);
        const start = p.i;
        const t = p.peek();
        if (!isName(t, .function)) return p.unexpected("a type");
        _ = p.advance();
        const word = try std.ascii.allocLowerString(p.arena, t.text(p.source));
        var result: ast.DataType = .{ .span = undefined, .kind = undefined };
        if (t.keyword == .@"struct" or (t.keyword == .row and p.peek().kind == .@"(")) {
            try p.expectKind(.@"(");
            var fields: std.ArrayList(ast.DataType.Field) = .empty;
            while (true) {
                const field = try p.readName(.any);
                try fields.append(p.arena, .{ .name = field, .type = try p.dataType() });
                if (!p.acceptKind(.@",")) break;
            }
            if (!p.acceptKind(.@")")) return p.unexpected(", or )");
            result.kind = .{ .@"struct" = fields.items };
        } else if (t.keyword == .map) {
            try p.expectKind(.@"(");
            const key = try p.new(try p.dataType());
            try p.expectKind(.@",");
            result.kind = .{ .map = .{ .key = key, .value = try p.new(try p.dataType()) } };
            try p.expectKind(.@")");
        } else {
            // x::integer < y compares
            const nested = std.StaticStringMap(void).initComptime(.{ .{ "array", {} }, .{ "list", {} } });
            if (p.peek().kind == .@"<" and nested.has(word)) return p.unsupported(p.peek().span, "a type in angle brackets");
            var type_name = if (t.kind == .quoted_name) try p.unquote(word) else word;
            if (std.mem.eql(u8, word, "double") and p.accept(.precision)) type_name = "double precision";
            if ((std.mem.eql(u8, word, "character") or std.mem.eql(u8, word, "char")) and p.accept(.varying)) type_name = "varchar";
            var arguments: std.ArrayList([]const u8) = .empty;
            if (p.acceptKind(.@"(")) {
                while (true) {
                    if (p.peek().kind != .integer) return p.unexpected("a number");
                    try arguments.append(p.arena, p.advance().text(p.source));
                    if (!p.acceptKind(.@",")) break;
                }
                try p.expectKind(.@")");
            }
            if (t.keyword == .time or t.keyword == .timestamp) {
                if (p.acceptAll(&.{ .with, .time, .zone })) {
                    type_name = if (t.keyword == .time) "time with time zone" else "timestamp with time zone";
                } else _ = p.acceptAll(&.{ .without, .time, .zone });
            }
            result.kind = .{ .named = .{ .name = type_name, .arguments = arguments.items } };
        }
        result.span = p.since(start);
        while (p.peek().kind == .@"[" and (p.ahead(1).kind == .@"]" or (p.ahead(1).kind == .integer and p.ahead(2).kind == .@"]"))) {
            _ = p.advance();
            const size: ?[]const u8 = if (p.peek().kind == .integer) p.advance().text(p.source) else null;
            _ = p.advance();
            try p.grow();
            const element = try p.new(result);
            result = .{ .span = p.since(start), .kind = .{ .array = .{ .element = element, .size = size } } };
        }
        return result;
    }

    // Queries

    fn startsQuery(p: *const Parser) bool {
        return p.at(.select) or p.at(.with) or p.at(.from) or p.at(.describe) or p.at(.summarize) or p.at(.show) or (p.at(.values) and p.ahead(1).kind == .@"(");
    }

    fn continuesQuery(p: *const Parser) bool {
        return switch (p.peek().keyword orelse return false) {
            .@"union", .intersect, .except, .order, .limit, .offset, .fetch => true,
            else => false,
        };
    }

    fn readQuery(p: *Parser) Failure!*const ast.Query {
        return p.queryFrom(null, p.i);
    }

    /// `first` was read already.
    fn queryFrom(p: *Parser, first: ?ast.Query.Body, start: usize) Failure!*const ast.Query {
        const outer = try p.enter();
        defer p.leave(outer);
        if (first != null) try p.grow();
        var q: ast.Query = .{ .span = undefined, .body = undefined };
        if (first == null and p.accept(.with)) {
            q.recursive = p.accept(.recursive);
            var with: std.ArrayList(ast.Query.With) = .empty;
            while (true) {
                const with_name = try p.readName(.free);
                const columns: []const ast.Name = if (p.peek().kind == .@"(") try p.nameList() else &.{};
                try p.expect(.as);
                var materialized: ?bool = null;
                if (p.acceptAll(&.{ .not, .materialized })) materialized = false else if (p.accept(.materialized)) materialized = true;
                try p.expectKind(.@"(");
                const inner = try p.readQuery();
                try p.expectKind(.@")");
                try with.append(p.arena, .{ .name = with_name, .columns = columns, .materialized = materialized, .query = inner });
                if (!p.acceptKind(.@",")) break;
            }
            q.with = with.items;
        }
        q.body = try p.readBody(0, first);
        const brackets = p.brackets;
        p.modifiers(&q) catch |err| try p.recover(err, brackets);
        q.span = p.since(start);
        if (q.body == .query and q.with.len == 0 and q.limit == null and q.offset == null and q.order_by == .items and q.order_by.items.len == 0) return q.body.query;
        return p.new(q);
    }

    fn modifiers(p: *Parser, q: *ast.Query) Failure!void {
        if (p.at(.order)) {
            if (p.ahead(1).keyword == .by and p.ahead(2).keyword == .all) {
                for (0..3) |_| _ = p.advance();
                const o = try p.readDirection(undefined);
                q.order_by = .{ .all = .{ .descending = o.descending, .nulls_first = o.nulls_first } };
            } else q.order_by = .{ .items = try p.orderBy() };
            try p.endClause(", or LIMIT");
        }
        while (true) {
            if (q.limit == null and p.accept(.limit)) {
                if (p.isPercentage()) {
                    q.limit = try p.new(try p.prefix(0));
                    _ = p.advance();
                    q.is_percent = true;
                } else if (!p.accept(.all)) {
                    q.limit = try p.new(try p.expression());
                    q.is_percent = p.acceptWord("percent");
                }
            } else if (q.offset == null and p.accept(.offset)) {
                q.offset = try p.new(try p.expression());
                if (!p.accept(.rows)) _ = p.accept(.row);
            } else if (q.limit == null and p.accept(.fetch)) {
                if (!p.accept(.first) and !p.accept(.next)) return p.unexpected("FIRST");
                q.limit = if (p.at(.row) or p.at(.rows))
                    try p.new(Expr{ .span = p.peek().span, .kind = .{ .integer = "1" } })
                else
                    try p.new(try p.above(13));
                if (!p.accept(.rows) and !p.accept(.row)) return p.unexpected("ROWS");
                try p.expect(.only);
            } else break;
        }
        const t = p.peek();
        if (isClause(t)) return p.fail(t.span, "{s} cannot stand here. The order is FROM, WHERE, GROUP BY, HAVING, WINDOW, QUALIFY, UNION, ORDER BY, LIMIT", .{try p.describe(t)});
    }

    /// `10%`, after which no number follows
    fn isPercentage(p: *const Parser) bool {
        if (p.peek().kind != .integer and p.peek().kind != .decimal or p.ahead(1).kind != .@"%") return false;
        const after = p.ahead(2);
        return switch (after.kind) {
            .end, .@";", .@")" => true,
            else => switch (after.keyword orelse return false) {
                .offset, .@"union", .intersect, .except => true,
                else => false,
            },
        };
    }

    fn readBody(p: *Parser, level: u8, first: ?ast.Query.Body) Failure!ast.Query.Body {
        var left = if (level == 0) try p.readBody(1, first) else first orelse try p.simpleBody();
        var items: std.ArrayList(ast.Query.Body) = .empty;
        while (true) {
            const Op = @FieldType(ast.Query.Set, "op");
            const op: Op = switch (p.peek().keyword orelse return left) {
                .@"union" => .@"union",
                .except => .except,
                .intersect => .intersect,
                else => return left,
            };
            if ((op == .intersect) != (level == 1)) return left;
            _ = p.advance();
            const all = p.accept(.all);
            if (!all) _ = p.accept(.distinct);
            const by_name = p.at(.by) and std.ascii.eqlIgnoreCase(p.ahead(1).text(p.source), "name");
            if (by_name) {
                _ = p.advance();
                _ = p.advance();
            }
            const right = if (level == 0) try p.readBody(1, null) else try p.simpleBody();
            // The same again goes on with the list, unless `left` came from parentheses
            const same = items.items.len > 0 and left == .set and left.set.op == op and left.set.all == all and left.set.by_name == by_name;
            if (!same) {
                try p.grow();
                items = .empty;
                try items.append(p.arena, left);
            }
            try items.append(p.arena, right);
            left = .{ .set = .{ .op = op, .all = all, .by_name = by_name, .items = items.items } };
        }
    }

    fn simpleBody(p: *Parser) Failure!ast.Query.Body {
        if (p.at(.select) or p.at(.from)) return .{ .select = try p.selectBody() };
        if (p.at(.describe) or p.at(.summarize) or p.at(.show)) return p.about();
        if (p.at(.values) and p.ahead(1).kind == .@"(") {
            _ = p.advance();
            var rows: std.ArrayList([]const Expr) = .empty;
            while (true) {
                try rows.append(p.arena, try p.storedValues());
                if (!p.acceptKind(.@",")) break;
            }
            return .{ .values = rows.items };
        }
        if (p.acceptKind(.@"(")) {
            const inner = try p.readQuery();
            try p.expectKind(.@")");
            return .{ .query = inner };
        }
        return p.unexpected("SELECT");
    }

    /// `DESCRIBE t`, `SUMMARIZE SELECT 1`, `SHOW TABLES`
    fn about(p: *Parser) Failure!ast.Query.Body {
        const outer = try p.enter();
        defer p.leave(outer);
        const word = p.advance().keyword.?;
        if (word == .show and std.ascii.eqlIgnoreCase(p.peek().text(p.source), "tables")) {
            _ = p.advance();
            return .show_tables;
        }
        const start = p.i;
        const q = if (word != .show and (p.startsQuery() or p.peek().kind == .@"(")) try p.readQuery() else blk: {
            const from = try p.arena.alloc(ast.Table, 1);
            from[0] = try p.simpleTable();
            break :blk try p.allOf(from, start);
        };
        return if (word == .summarize) .{ .summarize = q } else .{ .describe = q };
    }

    fn allOf(p: *Parser, from: []const ast.Table, start: usize) Failure!*const ast.Query {
        const span = p.since(start);
        const s = try p.new(ast.Select{ .items = try p.everything(span), .from = from });
        return p.new(ast.Query{ .span = span, .body = .{ .select = s } });
    }

    fn everything(p: *Parser, span: Span) Failure![]const ast.Select.Item {
        return p.arena.dupe(ast.Select.Item, &.{.{ .expr = .{ .span = span, .kind = .{ .star = .{} } } }});
    }

    /// `(1, DEFAULT)`
    fn storedValues(p: *Parser) Failure![]const Expr {
        try p.expectKind(.@"(");
        var items: std.ArrayList(Expr) = .empty;
        while (true) {
            try items.append(p.arena, try p.storedValue());
            if (!p.another()) break;
        }
        if (!p.acceptKind(.@")")) return p.unexpected(", or )");
        return items.items;
    }

    fn storedValue(p: *Parser) Failure!Expr {
        if (p.at(.default)) return .{ .span = p.advance().span, .kind = .default };
        return p.expression();
    }

    fn selectBody(p: *Parser) Failure!*const ast.Select {
        var s: ast.Select = .{ .items = &.{} };
        const brackets = p.brackets;
        const start = p.i;
        // FROM may come first, and is enough
        const from_first = p.accept(.from);
        if (from_first) {
            p.fromClause(&s) catch |err| try p.recover(err, brackets);
            s.items = try p.everything(p.since(start));
        }
        if (p.accept(.select)) p.selectItems(&s) catch |err| try p.recover(err, brackets);
        if (!from_first and p.accept(.from)) p.fromClause(&s) catch |err| try p.recover(err, brackets);
        if (p.accept(.where)) p.filterClause(&s.where) catch |err| try p.recover(err, brackets);
        if (p.accept(.group)) p.groupBy(&s) catch |err| try p.recover(err, brackets);
        if (p.accept(.having)) p.filterClause(&s.having) catch |err| try p.recover(err, brackets);
        if (p.accept(.window)) p.namedWindows(&s) catch |err| try p.recover(err, brackets);
        if (p.accept(.qualify)) p.filterClause(&s.qualify) catch |err| try p.recover(err, brackets);
        if (p.at(.using) and p.isWord(1, "sample")) {
            _ = p.advance();
            _ = p.advance();
            s.sample = try p.readSample();
        }
        return p.new(s);
    }

    fn selectItems(p: *Parser, s: *ast.Select) Failure!void {
        if (p.accept(.distinct)) {
            s.distinct = &.{};
            if (p.accept(.on)) {
                try p.expectKind(.@"(");
                s.distinct = try p.expressions();
                try p.expectKind(.@")");
            }
        } else _ = p.accept(.all);
        var items: std.ArrayList(ast.Select.Item) = .empty;
        while (true) {
            var item: ast.Select.Item = .{ .expr = try p.starOr() };
            if (item.expr.kind != .star) {
                // Of COLUMNS, `AS 'new_\1'` makes the names of a pattern
                if (p.at(.as) and isString(p.ahead(1))) {
                    _ = p.advance();
                    const span = p.peek().span;
                    item.alias = .{ .text = try p.readString(), .quoted = true, .span = span };
                } else if (p.accept(.as)) item.alias = try p.readName(.any) else if (isName(p.peek(), .free)) item.alias = try p.readName(.free);
            }
            try items.append(p.arena, item);
            if (!p.another()) break;
        }
        s.items = items.items;
        try p.endClause(", or FROM");
    }

    fn fromClause(p: *Parser, s: *ast.Select) Failure!void {
        s.from = try p.tables();
        if (p.at(.select)) return;
        try p.endClause(", or WHERE");
    }

    fn filterClause(p: *Parser, out: *?*const Expr) Failure!void {
        out.* = try p.new(try p.expression());
        try p.endClause("AND, OR or the next clause");
    }

    fn groupBy(p: *Parser, s: *ast.Select) Failure!void {
        try p.expect(.by);
        s.group_by = if (p.accept(.all)) .all else .{ .items = try p.readGroups() };
        try p.endClause(", or HAVING");
    }

    fn readGroups(p: *Parser) Failure![]const ast.Select.Group {
        const outer = try p.enter();
        defer p.leave(outer);
        var items: std.ArrayList(ast.Select.Group) = .empty;
        while (true) {
            const is_call = p.ahead(1).kind == .@"(";
            if (p.peek().kind == .@"(" and p.ahead(1).kind == .@")") {
                _ = p.advance();
                _ = p.advance();
                try items.append(p.arena, .empty);
            } else if (is_call and (p.at(.rollup) or p.at(.cube))) {
                const is_cube = p.advance().keyword == .cube;
                _ = p.advance();
                const inner = try p.expressions();
                try p.expectKind(.@")");
                try items.append(p.arena, if (is_cube) .{ .cube = inner } else .{ .rollup = inner });
            } else if (p.acceptAll(&.{ .grouping, .sets })) {
                try p.expectKind(.@"(");
                const inner = try p.readGroups();
                try p.expectKind(.@")");
                try items.append(p.arena, .{ .sets = inner });
            } else try items.append(p.arena, .{ .expr = try p.expression() });
            if (!p.another()) return items.items;
        }
    }

    fn namedWindows(p: *Parser, s: *ast.Select) Failure!void {
        var items: std.ArrayList(ast.Select.NamedWindow) = .empty;
        while (true) {
            const window_name = try p.readName(.free);
            try p.expect(.as);
            try items.append(p.arena, .{ .name = window_name, .window = try p.readWindow() });
            if (!p.acceptKind(.@",")) break;
        }
        s.windows = items.items;
        try p.endClause(", or ORDER BY");
    }

    fn orderBy(p: *Parser) Failure![]const ast.Order {
        try p.expect(.order);
        try p.expect(.by);
        var items: std.ArrayList(ast.Order) = .empty;
        while (true) {
            try items.append(p.arena, try p.readDirection(try p.expression()));
            if (!p.another()) return items.items;
        }
    }

    fn readDirection(p: *Parser, value: Expr) Failure!ast.Order {
        var o: ast.Order = .{ .expr = value };
        if (p.accept(.asc)) o.descending = false else if (p.accept(.desc)) o.descending = true;
        if (p.accept(.nulls)) {
            if (p.accept(.first)) o.nulls_first = true else if (p.accept(.last)) o.nulls_first = false else return p.unexpected("FIRST or LAST");
        }
        return o;
    }

    fn readWindow(p: *Parser) Failure!ast.Window {
        try p.expectKind(.@"(");
        var w: ast.Window = .{};
        const t = p.peek();
        const next = p.ahead(1);
        const is_frame = (t.keyword == .rows or t.keyword == .range or t.keyword == .groups) and next.kind != .@")";
        if (isName(t, .free) and !(t.keyword == .partition and next.keyword == .by) and !is_frame) w.base = try p.readName(.free);
        if (p.accept(.partition)) {
            try p.expect(.by);
            w.partition_by = try p.expressions();
        }
        if (p.at(.order)) w.order_by = try p.orderBy();
        if (p.at(.rows) or p.at(.range) or p.at(.groups)) {
            const unit = p.advance().keyword.?;
            const between = p.accept(.between);
            const start = try p.readBound();
            var end: ?ast.Window.Bound = null;
            if (between) {
                try p.expect(.@"and");
                end = try p.readBound();
            }
            w.frame = .{ .unit = if (unit == .rows) .rows else if (unit == .range) .range else .groups, .start = start, .end = end };
            if (p.accept(.exclude)) {
                w.frame.?.exclude = if (p.accept(.current)) blk: {
                    try p.expect(.row);
                    break :blk .current;
                } else if (p.accept(.group)) .group else if (p.accept(.ties)) .ties else if (p.accept(.no)) blk: {
                    try p.expect(.others);
                    break :blk .others;
                } else return p.unexpected("CURRENT ROW, GROUP, TIES or NO OTHERS");
            }
        }
        if (!p.acceptKind(.@")")) return p.unexpected(if (w.frame != null) ")" else if (w.order_by.len > 0) ", or ROWS or )" else "PARTITION BY, ORDER BY, ROWS or )");
        return w;
    }

    fn readBound(p: *Parser) Failure!ast.Window.Bound {
        if (p.accept(.unbounded)) {
            if (p.accept(.preceding)) return .unbounded_preceding;
            if (p.accept(.following)) return .unbounded_following;
            return p.unexpected("PRECEDING or FOLLOWING");
        }
        if (p.accept(.current)) {
            try p.expect(.row);
            return .current;
        }
        const value = try p.new(try p.above(7));
        if (p.accept(.preceding)) return .{ .preceding = value };
        if (p.accept(.following)) return .{ .following = value };
        return p.unexpected("PRECEDING or FOLLOWING");
    }

    // Tables

    fn tables(p: *Parser) Failure![]const ast.Table {
        var items: std.ArrayList(ast.Table) = .empty;
        while (true) {
            try items.append(p.arena, try p.tableOrJoin());
            if (!p.acceptKind(.@",")) return items.items;
        }
    }

    fn tableOrJoin(p: *Parser) Failure!ast.Table {
        const outer = try p.enter();
        defer p.leave(outer);
        const start = p.i;
        var left = try p.simpleTable();
        while (try p.joinWith(left, start)) |joined| left = joined;
        return left;
    }

    fn joinWith(p: *Parser, left: ast.Table, start: usize) Failure!?ast.Table {
        const Side = @FieldType(ast.Join, "kind");
        const natural = p.accept(.natural);
        var kind: Side = .inner;
        const t = p.peek();
        switch (t.keyword orelse return if (natural) p.unexpected("JOIN") else null) {
            .join => {},
            .inner, .cross, .semi, .anti => |k| {
                _ = p.advance();
                kind = switch (k) {
                    .inner => .inner,
                    .cross => .cross,
                    .semi => .semi,
                    else => .anti,
                };
            },
            .left, .right, .full => |k| {
                _ = p.advance();
                kind = if (k == .left) .left else if (k == .right) .right else .full;
                if (k == .left and p.accept(.semi)) kind = .semi else if (k == .left and p.accept(.anti)) kind = .anti else _ = p.accept(.outer);
            },
            .positional => {
                _ = p.advance();
                kind = .positional;
            },
            .asof => return p.unsupported(t.span, "ASOF JOIN"),
            else => return if (natural) p.unexpected("JOIN") else null,
        }
        try p.expect(.join);
        const right_start = p.i;
        var right = try p.simpleTable();
        var condition: @FieldType(ast.Join, "condition") = .none;
        if (natural) {
            if (kind == .cross or kind == .positional) return p.fail(t.span, "a {s} JOIN cannot be NATURAL", .{if (kind == .cross) "CROSS" else "POSITIONAL"});
            condition = .natural;
        } else if (kind != .cross and kind != .positional) {
            // `a JOIN b JOIN c ON … ON …`
            while (!p.at(.on) and !p.at(.using)) right = try p.joinWith(right, right_start) orelse return p.unexpected("ON or USING");
            condition = if (p.accept(.on)) .{ .on = try p.expression() } else blk: {
                _ = p.advance();
                break :blk .{ .using = try p.nameList() };
            };
        }
        try p.grow();
        return .{ .span = p.since(start), .kind = .{ .join = try p.new(ast.Join{ .left = left, .right = right, .kind = kind, .condition = condition }) } };
    }

    fn simpleTable(p: *Parser) Failure!ast.Table {
        const outer = try p.enter();
        defer p.leave(outer);
        const start = p.i;
        var result: ast.Table = .{ .span = undefined, .kind = undefined };
        result.lateral = p.accept(.lateral);
        const t = p.peek();
        if (isString(t)) {
            result.kind = .{ .file = try p.readString() };
        } else if (t.kind == .@"(") {
            _ = p.advance();
            if (p.startsQuery()) {
                result.kind = .{ .query = try p.readQuery() };
            } else {
                const inner_start = p.i;
                const inner = try p.tableOrJoin();
                if (inner.kind == .query and inner.alias == null and p.continuesQuery()) {
                    result.kind = .{ .query = try p.queryFrom(.{ .query = inner.kind.query }, inner_start) };
                } else {
                    const lateral = result.lateral;
                    result = inner;
                    result.lateral = lateral or inner.lateral;
                }
            }
            try p.expectKind(.@")");
        } else {
            if (!isName(t, if (p.ahead(1).kind == .@"(") .function else .free)) return p.unexpected("a table");
            var parts: std.ArrayList(ast.Name) = .empty;
            try parts.append(p.arena, try p.toName(p.advance()));
            while (p.acceptKind(.@".")) try parts.append(p.arena, try p.readName(.any));
            result.kind = if (p.peek().kind == .@"(") .{ .function = try p.readCall(parts.items) } else .{ .name = parts.items };
        }
        if (result.kind == .function and p.at(.with) and p.isWord(1, "ordinality")) {
            for (0..2) |_| _ = p.advance();
            result.ordinality = true;
        }
        // Without AS OF it is the name of the table
        if (p.isWord(0, "version") and p.ahead(1).keyword == .as and p.isWord(2, "of")) {
            for (0..3) |_| _ = p.advance();
            result.version = try p.new(try p.expression());
        } else if (p.isWord(0, "timestamp") and p.ahead(1).keyword == .as and p.isWord(2, "of")) {
            return p.fail(p.peek().span, "TIMESTAMP AS OF is not supported yet", .{});
        }
        const has_as = p.accept(.as);
        if (has_as or isName(p.peek(), .free)) {
            if (result.alias != null) return p.fail(p.peek().span, "this table has a name already", .{});
            result.alias = try p.readName(.free);
            if (p.peek().kind == .@"(") result.columns = try p.nameList();
        }
        if (p.accept(.tablesample)) result.sample = try p.readSample();
        result.span = p.since(start);
        return result;
    }

    /// `10`, `10%`, `10 ROWS (RESERVOIR)`, `BERNOULLI (10%)`
    fn readSample(p: *Parser) Failure!ast.Sample {
        const start = p.i;
        const Method = @typeInfo(@FieldType(ast.Sample, "method")).optional.child;
        var method: ?Method = try p.sampleMethod(Method);
        const in_parentheses = p.acceptKind(.@"(");
        if (method != null and !in_parentheses) return p.unexpected("(");
        const number = p.peek();
        if (number.kind != .integer and number.kind != .decimal) return p.unexpected("a number of rows or a percentage");
        _ = p.advance();
        const is_percent = p.acceptKind(.@"%") or p.acceptWord("percent");
        if (!is_percent and !p.accept(.rows)) _ = p.accept(.row);
        if (in_parentheses) try p.expectKind(.@")") else if (p.acceptKind(.@"(")) {
            method = try p.sampleMethod(Method) orelse return p.unexpected("BERNOULLI, SYSTEM or RESERVOIR");
            if (p.peek().kind == .@",") return p.unsupported(p.peek().span, "a seed for a sample");
            try p.expectKind(.@")");
        }
        if (p.isWord(0, "repeatable")) return p.unsupported(p.peek().span, "REPEATABLE");
        return .{ .span = p.since(start), .count = number.text(p.source), .is_percent = is_percent, .method = method };
    }

    fn sampleMethod(p: *Parser, comptime Method: type) Failure!?Method {
        inline for (@typeInfo(Method).@"enum".fields) |f| if (p.acceptWord(f.name)) return @enumFromInt(f.value);
        return null;
    }

    fn acceptWord(p: *Parser, word: []const u8) bool {
        if (!p.isWord(0, word)) return false;
        _ = p.advance();
        return true;
    }

    // Statements

    fn script(p: *Parser) Allocator.Error!void {
        while (true) {
            while (p.acceptKind(.@";")) {}
            if (p.peek().kind == .end) return;
            const count = p.errors.items.len;
            p.brackets = 0;
            p.nesting = 0;
            p.height = 0;
            p.too_deep = false;
            if (p.lastStatement()) |s| {
                if (p.errors.items.len == count) try p.statements.append(p.arena, s);
            } else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
            if (p.errors.items.len >= max_errors) return;
            // After an error to the next statement
            while (p.peek().kind != .end and p.peek().kind != .@";") _ = p.advance();
        }
    }

    fn lastStatement(p: *Parser) Failure!ast.Statement {
        const count = p.errors.items.len;
        const s = try p.statement();
        // One error is enough where the rest was skipped
        if (p.peek().kind != .end and p.peek().kind != .@";" and p.errors.items.len == count) {
            try p.refuseKnown();
            return p.unexpected("; or the end");
        }
        return s;
    }

    fn statement(p: *Parser) Failure!ast.Statement {
        const start = p.i;
        const t = p.peek();
        const kind: ast.Statement.Kind = if (p.startsQuery() or t.kind == .@"(")
            .{ .query = try p.readQuery() }
        else switch (t.keyword orelse return p.unexpected("a statement")) {
            .explain => blk: {
                _ = p.advance();
                const analyze = p.accept(.analyze);
                if (p.at(.explain)) return p.unexpected("a statement");
                break :blk .{ .explain = .{ .analyze = analyze, .statement = try p.new(try p.statement()) } };
            },
            .create => try p.create(),
            .drop => try p.drop(),
            .alter => try p.alter(),
            .insert => try p.insert(),
            .update => try p.update(),
            .delete => try p.delete(),
            .merge => try p.merge(),
            .truncate => blk: {
                _ = p.advance();
                _ = p.accept(.table);
                break :blk .{ .truncate = try p.readPath() };
            },
            .optimize => try p.optimize(),
            else => return p.unexpected("a statement"),
        };
        return .{ .span = p.since(start), .kind = kind };
    }

    fn ifNotExists(p: *Parser) bool {
        return p.acceptAll(&.{ .@"if", .not, .exists });
    }

    fn create(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        const replace = p.acceptAll(&.{ .@"or", .replace });
        const temporary = p.accept(.temporary) or p.accept(.temp);
        if (p.accept(.schema)) {
            if (replace or temporary) return p.unsupported(p.tokens[p.i - 1].span, "OR REPLACE or TEMPORARY for a schema");
            const if_not_exists = p.ifNotExists();
            return .{ .create_schema = .{ .if_not_exists = if_not_exists, .name = try p.readPath() } };
        }
        if (p.accept(.view)) {
            const if_not_exists = p.ifNotExists();
            const view = try p.readPath();
            const columns: []const ast.Name = if (p.peek().kind == .@"(") try p.nameList() else &.{};
            try p.expect(.as);
            return .{ .create_view = .{ .name = view, .columns = columns, .replace = replace, .temporary = temporary, .if_not_exists = if_not_exists, .query = try p.wantQuery() } };
        }
        if (!p.accept(.table)) return p.unexpected("TABLE, VIEW or SCHEMA");
        const if_not_exists = p.ifNotExists();
        var c: ast.CreateTable = .{ .name = try p.readPath(), .replace = replace, .temporary = temporary, .if_not_exists = if_not_exists };
        if (p.peek().kind == .@"(") {
            _ = p.advance();
            var columns: std.ArrayList(ast.CreateTable.Column) = .empty;
            var constraints: std.ArrayList(ast.CreateTable.Constraint) = .empty;
            while (true) {
                if (try p.readConstraint(true)) |rule| try constraints.append(p.arena, rule) else try columns.append(p.arena, try p.columnDefinition());
                if (!p.acceptKind(.@",")) break;
            }
            if (!p.acceptKind(.@")")) return p.unexpected(", or )");
            c.columns = columns.items;
            c.constraints = constraints.items;
        }
        while (true) {
            if (c.format == null and p.accept(.using)) {
                c.format = try p.readName(.free);
            } else if (c.partitioned_by.len == 0 and p.accept(.partitioned)) {
                try p.expect(.by);
                try p.expectKind(.@"(");
                c.partitioned_by = try p.expressions();
                try p.expectKind(.@")");
            } else if (c.comment == null and p.accept(.comment)) {
                c.comment = try p.readString();
            } else break;
        }
        if (p.accept(.as)) c.query = try p.wantQuery();
        if (c.query == null and c.columns.len == 0) return p.unexpected("the columns or AS");
        return .{ .create_table = c };
    }

    fn wantQuery(p: *Parser) Failure!*const ast.Query {
        if (!p.startsQuery() and p.peek().kind != .@"(") return p.unexpected("a query");
        return p.readQuery();
    }

    fn columnDefinition(p: *Parser) Failure!ast.CreateTable.Column {
        const column_name = try p.readName(.free);
        var c: ast.CreateTable.Column = .{ .name = column_name, .type = try p.dataType() };
        var constraints: std.ArrayList(ast.CreateTable.Constraint) = .empty;
        while (true) {
            if (p.acceptAll(&.{ .not, .null })) {
                c.not_null = true;
            } else if (p.accept(.null)) {
                // As it is anyway
            } else if (c.default == null and p.accept(.default)) {
                c.default = try p.new(try p.above(7));
            } else if (c.generated == null and p.accept(.generated)) {
                try p.expect(.always);
                try p.expect(.as);
                if (!p.acceptKind(.@"(")) return p.unexpected("(");
                c.generated = try p.new(try p.expression());
                try p.expectKind(.@")");
            } else if (c.comment == null and p.accept(.comment)) {
                c.comment = try p.readString();
            } else if (try p.readConstraint(false)) |rule| {
                try constraints.append(p.arena, rule);
            } else break;
        }
        c.constraints = constraints.items;
        return c;
    }

    fn readConstraint(p: *Parser, of_table: bool) Failure!?ast.CreateTable.Constraint {
        const constraint_name: ?ast.Name = if (p.accept(.constraint)) try p.readName(.free) else null;
        if (p.acceptAll(&.{ .primary, .key })) {
            return .{ .name = constraint_name, .kind = .{ .primary_key = if (of_table) try p.nameList() else &.{} } };
        }
        if (p.accept(.unique)) return .{ .name = constraint_name, .kind = .{ .unique = if (of_table) try p.nameList() else &.{} } };
        if (p.accept(.check)) {
            try p.expectKind(.@"(");
            const rule = try p.expression();
            try p.expectKind(.@")");
            return .{ .name = constraint_name, .kind = .{ .check = rule } };
        }
        if (if (of_table) p.acceptAll(&.{ .foreign, .key }) else p.at(.references)) {
            const columns: []const ast.Name = if (of_table) try p.nameList() else &.{};
            try p.expect(.references);
            const target = try p.readPath();
            const references: []const ast.Name = if (p.peek().kind == .@"(") try p.nameList() else &.{};
            return .{ .name = constraint_name, .kind = .{ .foreign_key = .{ .columns = columns, .table = target, .references = references } } };
        }
        if (constraint_name != null) return p.unexpected("PRIMARY KEY, UNIQUE, CHECK or REFERENCES");
        return null;
    }

    fn drop(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        const What = @FieldType(@FieldType(ast.Statement.Kind, "drop"), "what");
        const what: What = if (p.accept(.table)) .table else if (p.accept(.view)) .view else if (p.accept(.schema)) .schema else return p.unexpected("TABLE, VIEW or SCHEMA");
        const if_exists = p.acceptAll(&.{ .@"if", .exists });
        var items: std.ArrayList(ast.Path) = .empty;
        while (true) {
            try items.append(p.arena, try p.readPath());
            if (!p.acceptKind(.@",")) break;
        }
        const cascade: ?bool = if (p.accept(.cascade)) true else if (p.accept(.restrict)) false else null;
        return .{ .drop = .{ .what = what, .names = items.items, .if_exists = if_exists, .cascade = cascade } };
    }

    fn alter(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        try p.expect(.table);
        const if_exists = p.acceptAll(&.{ .@"if", .exists });
        const target = try p.readPath();
        const change: ast.Change = if (p.accept(.add)) blk: {
            _ = p.accept(.column);
            const if_not_exists = p.ifNotExists();
            break :blk .{ .add_column = .{ .if_not_exists = if_not_exists, .column = try p.columnDefinition() } };
        } else if (p.accept(.drop)) blk: {
            _ = p.accept(.column);
            const only_if = p.acceptAll(&.{ .@"if", .exists });
            break :blk .{ .drop_column = .{ .if_exists = only_if, .name = try p.readName(.free) } };
        } else if (p.accept(.rename)) blk: {
            if (p.accept(.to)) break :blk .{ .rename = try p.readName(.free) };
            _ = p.accept(.column);
            const old = try p.readName(.free);
            try p.expect(.to);
            break :blk .{ .rename_column = .{ .from = old, .to = try p.readName(.free) } };
        } else if (p.accept(.alter)) blk: {
            _ = p.accept(.column);
            const target_column = try p.readName(.free);
            if (p.accept(.type) or p.acceptAll(&.{ .set, .data, .type })) break :blk .{ .set_type = .{ .column = target_column, .type = try p.dataType() } };
            if (p.acceptAll(&.{ .set, .default })) break :blk .{ .set_default = .{ .column = target_column, .value = try p.expression() } };
            if (p.acceptAll(&.{ .drop, .default })) break :blk .{ .drop_default = target_column };
            if (p.acceptAll(&.{ .set, .not, .null })) break :blk .{ .set_not_null = target_column };
            if (p.acceptAll(&.{ .drop, .not, .null })) break :blk .{ .drop_not_null = target_column };
            return p.unexpected("TYPE, SET or DROP");
        } else if (p.isWord(0, "expire")) blk: {
            _ = p.advance();
            if (!p.isWord(0, "snapshots")) return p.unexpected("SNAPSHOTS");
            _ = p.advance();
            var older_than: ?*const Expr = null;
            var retain_last: ?*const Expr = null;
            while (true) {
                if (older_than == null and p.isWord(0, "older")) {
                    _ = p.advance();
                    if (!p.isWord(0, "than")) return p.unexpected("THAN");
                    _ = p.advance();
                    older_than = try p.new(try p.expression());
                } else if (retain_last == null and p.isWord(0, "retain")) {
                    _ = p.advance();
                    try p.expect(.last);
                    retain_last = try p.new(try p.expression());
                } else break;
            }
            break :blk .{ .expire_snapshots = .{ .older_than = older_than, .retain_last = retain_last } };
        } else return p.unexpected("ADD, DROP, RENAME, ALTER or EXPIRE SNAPSHOTS");
        return .{ .alter_table = .{ .name = target, .if_exists = if_exists, .change = change } };
    }

    fn insert(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        const overwrite = p.accept(.overwrite);
        if (overwrite) _ = p.accept(.into) else try p.expect(.into);
        const target = try p.readPath();
        const has_columns = p.peek().kind == .@"(" and p.ahead(1).keyword != .select and p.ahead(1).keyword != .with and p.ahead(1).kind != .@"(";
        const columns: []const ast.Name = if (has_columns) try p.nameList() else &.{};
        const source: ?*const ast.Query = if (p.acceptAll(&.{ .default, .values })) null else try p.wantQuery();
        return .{ .insert = .{ .table = target, .overwrite = overwrite, .columns = columns, .source = source } };
    }

    fn assignments(p: *Parser) Failure![]const ast.Assignment {
        var items: std.ArrayList(ast.Assignment) = .empty;
        while (true) {
            const target = try p.readPath();
            try p.expectKind(.@"=");
            try items.append(p.arena, .{ .column = target, .value = try p.storedValue() });
            if (!p.acceptKind(.@",")) return items.items;
        }
    }

    /// `t`, `t AS a`. SET is a word that may follow.
    fn optionalAlias(p: *Parser) Failure!?ast.Name {
        if (p.accept(.as)) return try p.readName(.free);
        if (p.at(.set) or !isName(p.peek(), .free)) return null;
        return try p.readName(.free);
    }

    fn optionalWhere(p: *Parser) Failure!?*const Expr {
        return if (p.accept(.where)) try p.new(try p.expression()) else null;
    }

    fn update(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        const target = try p.readPath();
        const target_alias = try p.optionalAlias();
        try p.expect(.set);
        const set = try p.assignments();
        const other: []const ast.Table = if (p.accept(.from)) try p.tables() else &.{};
        return .{ .update = .{ .table = target, .alias = target_alias, .set = set, .from = other, .where = try p.optionalWhere() } };
    }

    fn delete(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        try p.expect(.from);
        const target = try p.readPath();
        const target_alias = try p.optionalAlias();
        const using: []const ast.Table = if (p.accept(.using)) try p.tables() else &.{};
        return .{ .delete = .{ .table = target, .alias = target_alias, .using = using, .where = try p.optionalWhere() } };
    }

    fn merge(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        try p.expect(.into);
        const target = try p.readPath();
        const target_alias = try p.optionalAlias();
        try p.expect(.using);
        const source = try p.simpleTable();
        try p.expect(.on);
        const on = try p.expression();
        var clauses: std.ArrayList(ast.Merge.Clause) = .empty;
        while (p.accept(.when)) {
            var c: ast.Merge.Clause = .{ .when = .matched, .condition = null, .action = .nothing };
            if (p.accept(.not)) c.when = .not_matched;
            try p.expect(.matched);
            if (c.when == .not_matched and p.accept(.by)) {
                if (p.accept(.source)) c.when = .not_matched_by_source else if (!p.accept(.target)) return p.unexpected("SOURCE or TARGET");
            }
            if (p.accept(.@"and")) c.condition = try p.expression();
            try p.expect(.then);
            const t = p.peek();
            if (p.acceptAll(&.{ .do, .nothing })) {
                // Said already
            } else if (c.when != .not_matched and p.accept(.delete)) {
                c.action = .delete;
            } else if (c.when != .not_matched and p.accept(.update)) {
                try p.expect(.set);
                c.action = .{ .update = if (c.when == .matched and p.acceptKind(.@"*")) &.{} else try p.assignments() };
            } else if (c.when == .not_matched and p.accept(.insert)) {
                if (p.acceptKind(.@"*")) {
                    c.action = .{ .insert = .{ .columns = &.{}, .values = null } };
                } else {
                    const columns: []const ast.Name = if (p.peek().kind == .@"(") try p.nameList() else &.{};
                    try p.expect(.values);
                    c.action = .{ .insert = .{ .columns = columns, .values = try p.storedValues() } };
                }
            } else {
                if (t.keyword == .insert or t.keyword == .update or t.keyword == .delete) {
                    return p.fail(t.span, "{s} cannot stand here: only rows that are not in the target can be inserted, and only rows that are can be changed", .{try std.ascii.allocUpperString(p.arena, t.text(p.source))});
                }
                return p.unexpected(if (c.when == .not_matched) "INSERT or DO NOTHING" else "UPDATE, DELETE or DO NOTHING");
            }
            try clauses.append(p.arena, c);
        }
        if (clauses.items.len == 0) return p.unexpected("WHEN");
        return .{ .merge = .{ .table = target, .alias = target_alias, .source = source, .on = on, .clauses = clauses.items } };
    }

    fn optimize(p: *Parser) Failure!ast.Statement.Kind {
        _ = p.advance();
        _ = p.accept(.table);
        const target = try p.readPath();
        const where: ?*const ast.Expr = if (p.accept(.where)) try p.new(try p.expression()) else null;
        return .{ .optimize = .{ .table = target, .where = where } };
    }
};

/// The keyword that `t` is one or two typing errors away from.
fn likeKeyword(t: Token, source: []const u8) ?[]const u8 {
    if (t.kind != .word or t.keyword != null) return null;
    const text = t.text(source);
    if (text.len < 3 or text.len > 10) return null;
    const words = [_][]const u8{ "SELECT", "FROM", "WHERE", "GROUP", "HAVING", "ORDER", "LIMIT", "OFFSET", "UNION", "INTERSECT", "EXCEPT", "WINDOW", "QUALIFY", "JOIN", "INNER", "LEFT", "USING", "CREATE", "INSERT", "UPDATE", "DELETE", "TABLE", "VALUES", "BETWEEN", "DISTINCT", "WITH", "ALTER", "TRUNCATE", "EXPLAIN", "OPTIMIZE" };
    var best: ?[]const u8 = null;
    var least: usize = if (text.len <= 5) 2 else 3;
    for (words) |word| {
        const d = distance(text, word);
        if (d < least) {
            least = d;
            best = word;
        }
    }
    return best;
}

/// Characters to add, remove, change or swap with the next one
fn distance(a: []const u8, b: []const u8) usize {
    var rows: [3][12]usize = undefined;
    for (0..b.len + 1) |j| rows[1][j] = j;
    for (a, 1..) |c, i| {
        const row = &rows[2];
        row[0] = i;
        for (b, 1..) |d, j| {
            const cost = @intFromBool(std.ascii.toUpper(c) != d);
            row[j] = @min(row[j - 1] + 1, rows[1][j] + 1, rows[1][j - 1] + cost);
            if (i > 1 and j > 1 and std.ascii.toUpper(c) == b[j - 2] and std.ascii.toUpper(a[i - 2]) == d) row[j] = @min(row[j], rows[0][j - 2] + 1);
        }
        rows[0] = rows[1];
        rows[1] = rows[2];
    }
    return rows[1][b.len];
}
