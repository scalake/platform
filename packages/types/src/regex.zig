//! Regular expressions with the syntax and the meaning of RE2. No pattern takes
//! more than |program| * |text| steps.

const std = @import("std");
const like = @import("like.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    ignore_case: bool = false,
    /// `.` also matches a new line
    dot_newline: bool = false,
};

const last = 0x10ffff;
const max_repeat = 1000;
const max_depth = 250;
const max_program = 50_000;
/// Of the memory for the positions already tried
const max_visited = 256 << 20;

const Range = struct { from: u21, to: u21 };

const Class = struct {
    ascii: [2]u64,
    ranges: []const Range,

    fn has(c: *const Class, letter: u21) bool {
        if (letter < 128) return c.ascii[letter >> 6] >> @intCast(letter & 63) & 1 != 0;
        var low: usize = 0;
        var high = c.ranges.len;
        while (low < high) {
            const middle = (low + high) / 2;
            const r = c.ranges[middle];
            if (letter < r.from) high = middle else if (letter > r.to) low = middle + 1 else return true;
        }
        return false;
    }
};

const Look = enum(u32) { text_start, text_end, line_start, line_end, word, not_word };

const Node = union(enum) {
    empty,
    char: u21,
    class: []const Range,
    look: Look,
    cat: []const Node,
    either: []const Node,
    repeat: struct { of: *const Node, min: u32, max: ?u32, greedy: bool },
    group: struct { index: u32, of: *const Node },
};

/// What an instruction does, before it goes to `x`
const Instruction = struct {
    op: enum { char, class, look, save, split, match },
    /// The character, class, look or slot. The second choice of a split.
    y: u32 = 0,
    x: u32 = 0,
};

pub const Regex = struct {
    code: []const Instruction,
    classes: []const Class,
    start: u32,
    /// With the whole match, which is 0
    groups: usize,
    /// Only a match at the start of the text is possible
    anchored: bool,
    /// The bytes that a match can start with. Null if it can be empty.
    first: ?[256]bool,

    pub const Error = error{Invalid} || Allocator.Error;

    /// All stays in the arena. With `error.Invalid`, `message` says why.
    pub fn compile(arena: Allocator, pattern: []const u8, options: Options, message: *[]const u8) Error!Regex {
        var p: Parser = .{ .arena = arena, .s = pattern, .message = message, .flags = .{ .i = options.ignore_case, .s = options.dot_newline } };
        const tree = try p.alternatives(0);
        if (p.i < p.s.len) return p.fail("a ) has no (", .{});
        var c: Compiler = .{ .arena = arena, .message = message };
        // From the end to the start, as each part needs to know what follows
        const end = try c.add(.{ .op = .match });
        const start = try c.node(tree, end);
        var r: Regex = .{
            .code = c.code.items,
            .classes = c.classes.items,
            .start = start,
            .groups = p.groups,
            .anchored = startsWithText(tree),
            .first = undefined,
        };
        r.first = try r.firstBytes(arena);
        return r;
    }

    fn startsWithText(tree: Node) bool {
        return switch (tree) {
            .look => |l| l == .text_start,
            .cat => |parts| parts.len > 0 and startsWithText(parts[0]),
            .group => |g| startsWithText(g.of.*),
            else => false,
        };
    }

    fn firstBytes(r: *const Regex, arena: Allocator) Allocator.Error!?[256]bool {
        var out: [256]bool = @splat(false);
        const seen = try arena.alloc(bool, r.code.len);
        @memset(seen, false);
        var stack: std.ArrayList(u32) = .empty;
        try stack.append(arena, r.start);
        while (stack.pop()) |pc| {
            if (seen[pc]) continue;
            seen[pc] = true;
            const in = r.code[pc];
            switch (in.op) {
                .match => return null,
                .split => {
                    try stack.append(arena, in.x);
                    try stack.append(arena, in.y);
                },
                .save, .look => try stack.append(arena, in.x),
                .char => if (in.y < 128) {
                    out[in.y] = true;
                } else @memset(out[128..], true),
                .class => {
                    const class = &r.classes[in.y];
                    for (out[0..128], 0..) |*byte, c| byte.* = byte.* or class.has(@intCast(c));
                    // Which of these it is does not matter much
                    if (class.ranges.len > 0 and class.ranges[class.ranges.len - 1].to >= 128) @memset(out[128..], true);
                },
            }
        }
        return out;
    }
};

const Flags = struct { i: bool = false, m: bool = false, s: bool = false, u: bool = false };

const Parser = struct {
    arena: Allocator,
    s: []const u8,
    i: usize = 0,
    flags: Flags = .{},
    groups: u32 = 1,
    names: std.StringHashMapUnmanaged(void) = .empty,
    message: *[]const u8,
    /// The product of the counts of repeats inside of each other, for the last atom
    product: u64 = 1,

    const Error = Regex.Error;

    fn fail(p: *Parser, comptime format: []const u8, args: anytype) Error {
        p.message.* = try std.fmt.allocPrint(p.arena, format, args);
        return error.Invalid;
    }

    fn at(p: *const Parser, text: []const u8) bool {
        return std.mem.startsWith(u8, p.s[p.i..], text);
    }
    /// What was read, in whole characters
    fn since(p: *Parser, start: usize) []const u8 {
        while (p.i < p.s.len and p.s[p.i] & 0xc0 == 0x80) p.i += 1;
        return p.s[start..p.i];
    }
    fn letter(p: *Parser) u21 {
        const n = like.step(p.s[p.i..]);
        defer p.i += n;
        return std.unicode.utf8Decode(p.s[p.i..][0..n]) catch 0xfffd;
    }

    /// Up to a ) or the end
    fn alternatives(p: *Parser, depth: usize) Error!Node {
        if (depth > max_depth) return p.fail("groups are nested deeper than {d}", .{max_depth});
        const outer = p.flags;
        defer p.flags = outer;
        var all: std.ArrayList(Node) = .empty;
        var product: u64 = 1;
        while (true) {
            try all.append(p.arena, try p.sequence(depth));
            product = @max(product, p.product);
            if (!p.at("|")) break;
            p.i += 1;
        }
        p.product = product;
        return if (all.items.len == 1) all.items[0] else .{ .either = all.items };
    }

    fn sequence(p: *Parser, depth: usize) Error!Node {
        var parts: std.ArrayList(Node) = .empty;
        var most: u64 = 1;
        while (p.i < p.s.len and p.s[p.i] != '|' and p.s[p.i] != ')') {
            if (p.at("\\Q")) {
                p.i += 2;
                while (p.i < p.s.len and !p.at("\\E")) try parts.append(p.arena, try p.char(p.letter()));
                p.i = @min(p.i + 2, p.s.len);
                if (parts.items.len == 0) continue;
                p.product = 1;
            } else {
                try parts.append(p.arena, try p.atom(depth) orelse {
                    if (p.i < p.s.len and std.mem.indexOfScalar(u8, "*+?", p.s[p.i]) != null) return p.fail("nothing comes before {c}", .{p.s[p.i]});
                    continue;
                });
            }
            const before = p.i;
            if (try p.repeat()) |r| {
                const of = try p.arena.create(Node);
                of.* = parts.items[parts.items.len - 1];
                parts.items[parts.items.len - 1] = .{ .repeat = .{ .of = of, .min = r.min, .max = r.max, .greedy = r.greedy } };
                if (r.counted) p.product *= @max(1, r.max orelse r.min);
                if (p.product > max_repeat) return p.fail("repeats inside of repeats make more than {d}", .{max_repeat});
                if (try p.repeat() != null) return p.fail("{s} repeats what repeats already", .{p.since(before)});
            }
            most = @max(most, p.product);
        }
        p.product = most;
        return switch (parts.items.len) {
            0 => .empty,
            1 => parts.items[0],
            else => .{ .cat = parts.items },
        };
    }

    const Repeat = struct { min: u32, max: ?u32, greedy: bool, counted: bool = false };

    fn repeat(p: *Parser) Error!?Repeat {
        if (p.i == p.s.len) return null;
        var out: Repeat = switch (p.s[p.i]) {
            '*' => .{ .min = 0, .max = null, .greedy = true },
            '+' => .{ .min = 1, .max = null, .greedy = true },
            '?' => .{ .min = 0, .max = 1, .greedy = true },
            '{' => counts: {
                // Anything else is just a brace
                const end = std.mem.indexOfScalarPos(u8, p.s, p.i, '}') orelse return null;
                const inside = p.s[p.i + 1 .. end];
                const low, const high = std.mem.cutScalar(u8, inside, ',') orelse .{ inside, inside };
                const has_end = std.mem.indexOfScalar(u8, inside, ',') == null or high.len > 0;
                const min = number(low) orelse return null;
                const max = if (has_end) number(high) orelse return null else null;
                if (min > max_repeat or (max orelse 0) > max_repeat or min > max orelse min) {
                    return p.fail("{s} is no count up to {d}", .{ p.s[p.i .. end + 1], max_repeat });
                }
                p.i = end;
                break :counts .{ .min = min, .max = max, .greedy = true, .counted = true };
            },
            else => return null,
        };
        p.i += 1;
        if (p.at("?")) {
            p.i += 1;
            out.greedy = false;
        }
        if (p.flags.u) out.greedy = !out.greedy;
        return out;
    }

    fn number(digits: []const u8) ?u32 {
        if (digits.len == 0) return null;
        for (digits) |c| if (!std.ascii.isDigit(c)) return null;
        if (digits.len > 1 and digits[0] == '0') return null;
        return std.fmt.parseInt(u32, digits, 10) catch max_repeat + 1;
    }

    /// Null for a group that only sets flags, and where no atom starts
    fn atom(p: *Parser, depth: usize) Error!?Node {
        p.product = 1;
        switch (p.s[p.i]) {
            '*', '+', '?' => return null,
            '(' => return p.group(depth),
            '[' => return try p.bracket(),
            '\\' => return try p.escape(),
            '.' => {
                p.i += 1;
                return .{ .class = if (p.flags.s) &.{.{ .from = 0, .to = last }} else &.{ .{ .from = 0, .to = '\n' - 1 }, .{ .from = '\n' + 1, .to = last } } };
            },
            '^' => {
                p.i += 1;
                return .{ .look = if (p.flags.m) .line_start else .text_start };
            },
            '$' => {
                p.i += 1;
                return .{ .look = if (p.flags.m) .line_end else .text_end };
            },
            '{' => {
                const before = p.i;
                if (try p.repeat() != null) return p.fail("nothing comes before {s}", .{p.since(before)});
                return try p.char(p.letter());
            },
            else => return try p.char(p.letter()),
        }
    }

    fn char(p: *Parser, c: u21) Error!Node {
        if (!p.flags.i) return .{ .char = c };
        const ranges = try sorted(p.arena, try withCases(p.arena, &.{.{ .from = c, .to = c }}));
        return if (ranges.len == 1 and ranges[0].from == ranges[0].to) .{ .char = c } else .{ .class = ranges };
    }

    fn group(p: *Parser, depth: usize) Error!?Node {
        const start = p.i;
        p.i += 1;
        if (p.at("?")) {
            p.i += 1;
            if (p.at("P<") or p.at("<")) {
                p.i += if (p.at("P")) 2 else 1;
                const end = std.mem.indexOfScalarPos(u8, p.s, p.i, '>') orelse return p.fail("the name of a group does not end", .{});
                const name = p.s[p.i..end];
                for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return p.fail("'{s}' is no name for a group", .{name});
                if (name.len == 0) return p.fail("a group has an empty name", .{});
                if ((try p.names.getOrPut(p.arena, name)).found_existing) return p.fail("two groups are called {s}", .{name});
                p.i = end + 1;
            } else {
                var flags = p.flags;
                var value = true;
                var any = false;
                while (true) {
                    if (p.i == p.s.len) return p.fail("a ( has no )", .{});
                    const c = p.s[p.i];
                    p.i += 1;
                    switch (c) {
                        'i' => flags.i = value,
                        'm' => flags.m = value,
                        's' => flags.s = value,
                        'U' => flags.u = value,
                        '-' => {
                            if (!value) return p.fail("{s} is not supported", .{p.since(start)});
                            value = false;
                            any = false;
                            continue;
                        },
                        ':', ')' => {
                            if (!value and !any) return p.fail("{s} is not supported", .{p.since(start)});
                            if (c == ')') {
                                p.flags = flags;
                                return null;
                            }
                            const outer = p.flags;
                            defer p.flags = outer;
                            p.flags = flags;
                            const inside = try p.alternatives(depth + 1);
                            try p.close();
                            return inside;
                        },
                        else => return p.fail("{s} is not supported", .{p.since(start)}),
                    }
                    any = true;
                }
            }
        }
        const index = p.groups;
        p.groups += 1;
        const of = try p.arena.create(Node);
        of.* = try p.alternatives(depth + 1);
        try p.close();
        return .{ .group = .{ .index = index, .of = of } };
    }

    fn close(p: *Parser) Error!void {
        if (!p.at(")")) return p.fail("a ( has no )", .{});
        p.i += 1;
    }

    fn escape(p: *Parser) Error!Node {
        if (p.i + 1 == p.s.len) return p.fail("the pattern ends with a \\", .{});
        const c = p.s[p.i + 1];
        const look: ?Look = switch (c) {
            'A' => .text_start,
            'z' => .text_end,
            'b' => .word,
            'B' => .not_word,
            else => null,
        };
        if (look) |l| {
            p.i += 2;
            return .{ .look = l };
        }
        if (try p.perlClass()) |ranges| return .{ .class = ranges };
        return p.char(try p.escaped());
    }

    /// \d and the like
    fn perlClass(p: *Parser) Error!?[]const Range {
        if (p.s[p.i] != '\\' or p.i + 1 == p.s.len) return null;
        const c = p.s[p.i + 1];
        const ranges: []const Range = switch (std.ascii.toLower(c)) {
            'd' => &.{.{ .from = '0', .to = '9' }},
            's' => &.{ .{ .from = '\t', .to = '\n' }, .{ .from = 0x0c, .to = '\r' }, .{ .from = ' ', .to = ' ' } },
            'w' => &.{ .{ .from = '0', .to = '9' }, .{ .from = 'A', .to = 'Z' }, .{ .from = '_', .to = '_' }, .{ .from = 'a', .to = 'z' } },
            'p' => return p.fail("\\{c} is not supported yet", .{c}),
            else => return null,
        };
        p.i += 2;
        return try p.classOf(ranges, std.ascii.isUpper(c));
    }

    fn classOf(p: *Parser, ranges: []const Range, negated: bool) Error![]const Range {
        const all = try sorted(p.arena, if (p.flags.i) try withCases(p.arena, ranges) else ranges);
        return if (negated) try others(p.arena, all) else all;
    }

    fn escaped(p: *Parser) Error!u21 {
        const start = p.i;
        p.i += 1;
        if (p.i == p.s.len) return p.fail("the pattern ends with a \\", .{});
        const c = p.s[p.i];
        p.i += 1;
        switch (c) {
            'a' => return 0x07,
            'f' => return 0x0c,
            'n' => return '\n',
            'r' => return '\r',
            't' => return '\t',
            'v' => return 0x0b,
            '0'...'7' => {
                // \1 would be a group from before
                const more = p.i < p.s.len and p.s[p.i] >= '0' and p.s[p.i] <= '7';
                if (c == '0' or more) {
                    var value: u21 = c - '0';
                    for (0..2) |_| if (p.i < p.s.len and p.s[p.i] >= '0' and p.s[p.i] <= '7') {
                        value = value * 8 + (p.s[p.i] - '0');
                        p.i += 1;
                    };
                    return value;
                }
            },
            'x' => {
                const rest = p.s[p.i..];
                const digits = if (rest.len > 0 and rest[0] == '{') digits: {
                    const end = std.mem.indexOfScalar(u8, rest, '}') orelse rest.len;
                    p.i += @min(end + 1, rest.len);
                    break :digits rest[1..end];
                } else digits: {
                    p.i += @min(2, rest.len);
                    break :digits if (rest.len < 2) "" else rest[0..2];
                };
                const is_hex = for (digits) |d| {
                    if (!std.ascii.isHex(d)) break false;
                } else digits.len > 0;
                if (is_hex) if (std.fmt.parseInt(u21, digits, 16)) |value| {
                    if (value <= last) return value;
                } else |_| {};
            },
            else => if (c < 128 and !std.ascii.isAlphanumeric(c)) return c,
        }
        return p.fail("{s} means nothing", .{p.since(start)});
    }

    fn bracket(p: *Parser) Error!Node {
        p.i += 1;
        const negated = p.at("^");
        if (negated) p.i += 1;
        var ranges: std.ArrayList(Range) = .empty;
        var is_first = true;
        while (true) : (is_first = false) {
            if (p.i == p.s.len) return p.fail("a [ has no ]", .{});
            if (p.s[p.i] == ']' and !is_first) break;
            if (p.at("[:")) if (std.mem.indexOfPos(u8, p.s, p.i + 2, ":]")) |end| {
                const word = p.s[p.i + 2 .. end];
                const is_not = std.mem.startsWith(u8, word, "^");
                const named = posix(word[@intFromBool(is_not)..]) orelse return p.fail("there is no class [:{s}:]", .{word});
                try ranges.appendSlice(p.arena, try p.classOf(named, is_not));
                p.i = end + 2;
                continue;
            };
            if (try p.perlClass()) |class| {
                try ranges.appendSlice(p.arena, class);
                continue;
            }
            const item = p.i;
            const from = if (p.s[p.i] == '\\') try p.escaped() else p.letter();
            var to = from;
            if (p.at("-") and p.i + 1 < p.s.len and p.s[p.i + 1] != ']') {
                p.i += 1;
                to = if (p.s[p.i] == '\\') try p.escaped() else p.letter();
                if (to < from) return p.fail("{s} goes backwards", .{p.since(item)});
            }
            try ranges.appendSlice(p.arena, try p.classOf(&.{.{ .from = from, .to = to }}, false));
        }
        p.i += 1;
        const all = try sorted(p.arena, ranges.items);
        return .{ .class = if (negated) try others(p.arena, all) else all };
    }

    fn posix(name: []const u8) ?[]const Range {
        const names: std.StaticStringMap([]const Range) = .initComptime(.{
            .{ "alnum", &[_]Range{ .{ .from = '0', .to = '9' }, .{ .from = 'A', .to = 'Z' }, .{ .from = 'a', .to = 'z' } } },
            .{ "alpha", &[_]Range{ .{ .from = 'A', .to = 'Z' }, .{ .from = 'a', .to = 'z' } } },
            .{ "ascii", &[_]Range{.{ .from = 0, .to = 0x7f }} },
            .{ "blank", &[_]Range{ .{ .from = '\t', .to = '\t' }, .{ .from = ' ', .to = ' ' } } },
            .{ "cntrl", &[_]Range{ .{ .from = 0, .to = 0x1f }, .{ .from = 0x7f, .to = 0x7f } } },
            .{ "digit", &[_]Range{.{ .from = '0', .to = '9' }} },
            .{ "graph", &[_]Range{.{ .from = '!', .to = '~' }} },
            .{ "lower", &[_]Range{.{ .from = 'a', .to = 'z' }} },
            .{ "print", &[_]Range{.{ .from = ' ', .to = '~' }} },
            .{ "punct", &[_]Range{ .{ .from = '!', .to = '/' }, .{ .from = ':', .to = '@' }, .{ .from = '[', .to = '`' }, .{ .from = '{', .to = '~' } } },
            .{ "space", &[_]Range{ .{ .from = '\t', .to = '\r' }, .{ .from = ' ', .to = ' ' } } },
            .{ "upper", &[_]Range{.{ .from = 'A', .to = 'Z' }} },
            .{ "word", &[_]Range{ .{ .from = '0', .to = '9' }, .{ .from = 'A', .to = 'Z' }, .{ .from = '_', .to = '_' }, .{ .from = 'a', .to = 'z' } } },
            .{ "xdigit", &[_]Range{ .{ .from = '0', .to = '9' }, .{ .from = 'A', .to = 'F' }, .{ .from = 'a', .to = 'f' } } },
        });
        return names.get(name);
    }
};

/// In order, without gaps between neighbours
fn sorted(arena: Allocator, ranges: []const Range) Allocator.Error![]const Range {
    const all = try arena.dupe(Range, ranges);
    std.mem.sortUnstable(Range, all, {}, struct {
        fn less(_: void, a: Range, b: Range) bool {
            return a.from < b.from;
        }
    }.less);
    var n: usize = 0;
    for (all) |r| {
        if (n > 0 and r.from <= @as(u32, all[n - 1].to) + 1) {
            all[n - 1].to = @max(all[n - 1].to, r.to);
        } else {
            all[n] = r;
            n += 1;
        }
    }
    return all[0..n];
}

fn others(arena: Allocator, all: []const Range) Allocator.Error![]const Range {
    var out: std.ArrayList(Range) = .empty;
    var from: u32 = 0;
    for (all) |r| {
        if (r.from > from) try out.append(arena, .{ .from = @intCast(from), .to = r.from - 1 });
        from = @as(u32, r.to) + 1;
    }
    if (from <= last) try out.append(arena, .{ .from = @intCast(from), .to = last });
    return out.items;
}

/// Adds the letters that differ only in case
fn withCases(arena: Allocator, ranges: []const Range) Allocator.Error![]const Range {
    var out: std.ArrayList(Range) = .empty;
    try out.appendSlice(arena, ranges);
    const inAny = struct {
        fn has(all: []const Range, c: u21) bool {
            for (all) |r| if (c >= r.from and c <= r.to) return true;
            return false;
        }
    }.has;
    // k, K and the sign for Kelvin: a letter that was added brings others
    var added = true;
    while (added) {
        added = false;
        for ('a'..'z' + 1) |c| {
            const lower: u21 = @intCast(c);
            const upper = lower - 32;
            const has_lower = inAny(out.items, lower);
            if (has_lower == inAny(out.items, upper)) continue;
            const other = if (has_lower) upper else lower;
            try out.append(arena, .{ .from = other, .to = other });
            added = true;
        }
        var pairs: like.Pairs = .{};
        while (pairs.next()) |pair| {
            const has = inAny(out.items, pair[0]);
            if (has == inAny(out.items, pair[1])) continue;
            // Only in Turkish are these the letters i and I
            if (pair[0] == 0x130 or pair[0] == 0x131) continue;
            const other = pair[@intFromBool(has)];
            try out.append(arena, .{ .from = other, .to = other });
            added = true;
        }
    }
    return out.items;
}

const Compiler = struct {
    arena: Allocator,
    message: *[]const u8,
    code: std.ArrayList(Instruction) = .empty,
    classes: std.ArrayList(Class) = .empty,

    fn add(c: *Compiler, in: Instruction) Regex.Error!u32 {
        if (c.code.items.len == max_program) {
            c.message.* = "the pattern is too large";
            return error.Invalid;
        }
        try c.code.append(c.arena, in);
        return @intCast(c.code.items.len - 1);
    }

    fn split(c: *Compiler, inside: u32, after: u32, greedy: bool) Regex.Error!u32 {
        return c.add(.{ .op = .split, .x = if (greedy) inside else after, .y = if (greedy) after else inside });
    }

    /// Code for `n` that goes on at `next`. Gives where it starts.
    fn node(c: *Compiler, n: Node, next: u32) Regex.Error!u32 {
        switch (n) {
            .empty => return next,
            .char => |letter| return c.add(.{ .op = .char, .y = letter, .x = next }),
            .look => |look| return c.add(.{ .op = .look, .y = @intFromEnum(look), .x = next }),
            .class => |ranges| {
                var class: Class = .{ .ascii = .{ 0, 0 }, .ranges = ranges };
                for (0..128) |i| for (ranges) |r| if (i >= r.from and i <= r.to) {
                    class.ascii[i >> 6] |= @as(u64, 1) << @intCast(i & 63);
                };
                try c.classes.append(c.arena, class);
                return c.add(.{ .op = .class, .y = @intCast(c.classes.items.len - 1), .x = next });
            },
            .cat => |parts| {
                var at = next;
                var i = parts.len;
                while (i > 0) {
                    i -= 1;
                    at = try c.node(parts[i], at);
                }
                return at;
            },
            .either => |parts| {
                var at = try c.node(parts[parts.len - 1], next);
                var i = parts.len - 1;
                while (i > 0) {
                    i -= 1;
                    const one = try c.node(parts[i], next);
                    at = try c.add(.{ .op = .split, .x = one, .y = at });
                }
                return at;
            },
            .group => |g| {
                const end = try c.add(.{ .op = .save, .y = 2 * g.index + 1, .x = next });
                return c.add(.{ .op = .save, .y = 2 * g.index, .x = try c.node(g.of.*, end) });
            },
            .repeat => |r| {
                var at = next;
                if (r.max) |max| {
                    // x{2,4} is xx(x(x)?)?
                    for (r.min..max) |_| at = try c.split(try c.node(r.of.*, at), next, r.greedy);
                } else {
                    // One or more. None at all is a choice of its own: that keeps
                    // the order right if x can be empty.
                    const loop = try c.add(.{ .op = .split });
                    const start = try c.node(r.of.*, loop);
                    c.code.items[loop] = .{ .op = .split, .x = if (r.greedy) start else next, .y = if (r.greedy) next else start };
                    at = if (r.min == 0) try c.split(start, next, r.greedy) else start;
                }
                for (0..if (r.max == null) r.min -| 1 else r.min) |_| at = try c.node(r.of.*, at);
                return at;
            },
        }
    }
};

/// Where groups start and end
pub const Slot = u32;
pub const unset = std.math.maxInt(Slot);

/// The memory of a search, to be used again.
pub const Matcher = struct {
    gpa: Allocator,
    /// A bit for each instruction at each position from the start of the search
    visited: std.ArrayList(u64) = .empty,
    jobs: std.ArrayList(Job) = .empty,

    const Job = union(enum) { go: struct { pc: u32, at: Slot }, restore: struct { slot: u32, value: Slot } };

    /// The first match from `from` on, or, if `whole`, one of the whole text.
    /// `slots` get start and end of as many groups as they have room for.
    pub fn match(m: *Matcher, r: *const Regex, text: []const u8, from: usize, whole: bool, slots: []Slot) error{ TooLong, OutOfMemory }!bool {
        if (text.len >= unset) return error.TooLong;
        @memset(slots, unset);
        m.visited.clearRetainingCapacity();
        var at = from;
        while (true) {
            if (!whole) if (r.first) |*first| {
                while (at < text.len and !first[text[at]]) at += 1;
                if (at == text.len) return false;
            };
            if ((r.anchored or whole) and at > 0) return false;
            if (try m.run(r, text, from, at, whole, slots)) |end| {
                if (slots.len > 0) slots[0] = @intCast(at);
                if (slots.len > 1) slots[1] = end;
                return true;
            }
            if (at == text.len) return false;
            at += like.step(text[at..]);
        }
    }

    /// Gives the end. What was visited from an earlier start leads nowhere.
    fn run(m: *Matcher, r: *const Regex, text: []const u8, base: usize, start: usize, whole: bool, slots: []Slot) error{ TooLong, OutOfMemory }!?Slot {
        m.jobs.clearRetainingCapacity();
        var pc = r.start;
        var at: Slot = @intCast(start);
        while (true) {
            // Goes on until this way ends
            while (true) {
                const bit = (at - base) * r.code.len + pc;
                const word = bit / 64;
                if (word >= m.visited.items.len) {
                    if (word * 8 > max_visited) return error.TooLong;
                    try m.visited.appendNTimes(m.gpa, 0, word + 1 - m.visited.items.len);
                }
                const mask = @as(u64, 1) << @intCast(bit % 64);
                if (m.visited.items[word] & mask != 0) break;
                m.visited.items[word] |= mask;
                const in = r.code[pc];
                switch (in.op) {
                    .char => {
                        if (at == text.len) break;
                        if (text[at] < 128) {
                            if (text[at] != in.y) break;
                            at += 1;
                        } else {
                            const n = like.step(text[at..]);
                            if ((std.unicode.utf8Decode(text[at..][0..n]) catch 0xfffd) != in.y) break;
                            at += @intCast(n);
                        }
                    },
                    .class => {
                        if (at == text.len) break;
                        const class = &r.classes[in.y];
                        if (text[at] < 128) {
                            if (!class.has(text[at])) break;
                            at += 1;
                        } else {
                            const n = like.step(text[at..]);
                            if (!class.has(std.unicode.utf8Decode(text[at..][0..n]) catch 0xfffd)) break;
                            at += @intCast(n);
                        }
                    },
                    .look => if (!holds(@enumFromInt(in.y), text, at)) break,
                    .save => if (in.y < slots.len) {
                        try m.jobs.append(m.gpa, .{ .restore = .{ .slot = in.y, .value = slots[in.y] } });
                        slots[in.y] = at;
                    },
                    .split => try m.jobs.append(m.gpa, .{ .go = .{ .pc = in.y, .at = at } }),
                    .match => {
                        if (whole and at < text.len) break;
                        return at;
                    },
                }
                pc = in.x;
            }
            // Back to the last choice
            while (true) switch (m.jobs.pop() orelse return null) {
                .restore => |job| slots[job.slot] = job.value,
                .go => |job| {
                    pc = job.pc;
                    at = job.at;
                    break;
                },
            };
        }
    }

    fn holds(look: Look, text: []const u8, at: usize) bool {
        const isWord = struct {
            fn is(c: u8) bool {
                return std.ascii.isAlphanumeric(c) or c == '_';
            }
        }.is;
        return switch (look) {
            .text_start => at == 0,
            .text_end => at == text.len,
            .line_start => at == 0 or text[at - 1] == '\n',
            .line_end => at == text.len or text[at] == '\n',
            .word, .not_word => {
                const before = at > 0 and isWord(text[at - 1]);
                const after = at < text.len and isWord(text[at]);
                return (before != after) == (look == .word);
            },
        };
    }
};

const testing = std.testing;

fn expect(pattern: []const u8, text: []const u8, expected: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var message: []const u8 = "";
    const r = try Regex.compile(arena, pattern, .{}, &message);
    var m: Matcher = .{ .gpa = arena };
    var slots: [2]Slot = undefined;
    const found = try m.match(&r, text, 0, false, &slots);
    if (expected) |e| {
        try testing.expect(found);
        try testing.expectEqualStrings(e, text[slots[0]..slots[1]]);
    } else try testing.expect(!found);
}

test "the first match, and in it the first choice" {
    try expect("a+", "baac", "aa");
    try expect("a+?", "baac", "a");
    try expect("a|ab", "ab", "a");
    try expect("(?i)É[a-c]+", "xéBCd", "éBC");
    try expect("^b", "ab", null);
    try expect("(?m)^b$", "a\nb\nc", "b");
    try expect("(a*)+$", "aab", "");
    try expect("[^\\d\\s]{2,3}", "1a bcde", "bcd");
    try expect("\\bfoo\\b", "afoo foo", "foo");
    try expect("a.c", "a\nc", null);
}

test "time does not explode" {
    try expect("(a*)*b", "a" ** 5000, null);
    try expect("(a|aa)+$", "a" ** 5000 ++ "b", null);
    try expect("(x+x+)+y", "x" ** 3000, null);
}

test "what is wrong is named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for ([_][]const u8{
        "(",      ")",      "[a",    "*a",     "a**",                   "a{2}{3}",        "a{1001}",       "\\1",
        "[b-a]",  "\\pL",   "(?z)",  "a{3,2}", "[[:x:]]",               "(?P<a>)(?P<a>)", "(a{100}){100}", "\\",
        "\\x{z}", "[a-\\d", "(?P<a", "(?i",    "((((a{9}){9}){9}){9})",
        "\\é",
        "(?-)",   "x{2}{",
    }) |pattern| {
        var message: []const u8 = "";
        const result = Regex.compile(arena_state.allocator(), pattern, .{}, &message);
        if (std.mem.eql(u8, pattern, "x{2}{")) {
            _ = try result;
            continue;
        }
        try testing.expectError(error.Invalid, result);
        try testing.expect(message.len > 0);
    }
}
