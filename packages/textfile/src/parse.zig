//! A strict JSON parser. It turns a text into a flat list of nodes and checks
//! all of RFC 8259, and that no object has the same key twice.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ InvalidJson, TooDeep, DuplicateKey, InvalidUnicode } || Allocator.Error;

pub const Node = struct {
    kind: Kind,
    /// Whether a string has escapes
    escaped: bool = false,
    /// In the text. For strings without the quotes.
    start: u32,
    end: u32,
    /// The node after this one and all it contains. The nodes of an object
    /// are keys and values in turn.
    next: u32,

    pub const Kind = enum { null, true, false, number, string, array, object };
};

const deepest = 128;

/// `source` must be UTF-8 and shorter than 4 GB. The first node is the value.
pub fn parse(gpa: Allocator, scratch: Allocator, nodes: *std.ArrayList(Node), source: []const u8) Error!void {
    nodes.clearRetainingCapacity();
    var p: Parser = .{ .gpa = gpa, .scratch = scratch, .nodes = nodes, .s = source };
    p.space();
    try p.value(0);
    p.space();
    if (p.i != source.len) return error.InvalidJson;
}

const Parser = struct {
    gpa: Allocator,
    scratch: Allocator,
    nodes: *std.ArrayList(Node),
    s: []const u8,
    i: usize = 0,

    fn space(p: *Parser) void {
        while (p.i < p.s.len) : (p.i += 1) switch (p.s[p.i]) {
            ' ', '\t', '\n', '\r' => {},
            else => return,
        };
    }

    fn peek(p: *const Parser) u8 {
        return if (p.i < p.s.len) p.s[p.i] else 0;
    }

    fn expect(p: *Parser, c: u8) Error!void {
        if (p.peek() != c) return error.InvalidJson;
        p.i += 1;
    }

    fn value(p: *Parser, depth: usize) Error!void {
        switch (p.peek()) {
            '"' => try p.string(),
            '{' => try p.object(depth),
            '[' => try p.array(depth),
            't' => try p.word(.true),
            'f' => try p.word(.false),
            'n' => try p.word(.null),
            '-', '0'...'9' => try p.number(),
            else => return error.InvalidJson,
        }
    }

    fn add(p: *Parser, node: Node) Error!void {
        try p.nodes.append(p.gpa, node);
    }

    fn word(p: *Parser, kind: Node.Kind) Error!void {
        const name = @tagName(kind);
        if (!std.mem.startsWith(u8, p.s[p.i..], name)) return error.InvalidJson;
        try p.leaf(kind, p.i, p.i + name.len, false);
        p.i += name.len;
    }

    fn leaf(p: *Parser, kind: Node.Kind, start: usize, end: usize, escaped: bool) Error!void {
        try p.add(.{ .kind = kind, .start = @intCast(start), .end = @intCast(end), .escaped = escaped, .next = @intCast(p.nodes.items.len + 1) });
    }

    fn number(p: *Parser) Error!void {
        const start = p.i;
        if (p.peek() == '-') p.i += 1;
        if (p.peek() == '0') p.i += 1 else try p.digits();
        if (p.peek() == '.') {
            p.i += 1;
            try p.digits();
        }
        if (p.peek() == 'e' or p.peek() == 'E') {
            p.i += 1;
            if (p.peek() == '+' or p.peek() == '-') p.i += 1;
            try p.digits();
        }
        try p.leaf(.number, start, p.i, false);
    }

    fn digits(p: *Parser) Error!void {
        const start = p.i;
        while (std.ascii.isDigit(p.peek())) p.i += 1;
        if (p.i == start) return error.InvalidJson;
    }

    fn string(p: *Parser) Error!void {
        p.i += 1;
        const start = p.i;
        var escaped = false;
        while (true) {
            p.i = plainEnd(p.s, p.i);
            switch (p.peek()) {
                '"' => break,
                '\\' => {
                    escaped = true;
                    p.i += 1;
                    switch (p.peek()) {
                        '"', '\\', '/', 'b', 'f', 'n', 'r', 't' => p.i += 1,
                        'u' => {
                            const first = try p.hex();
                            if (first >= 0xdc00 and first < 0xe000) return error.InvalidUnicode;
                            if (first >= 0xd800 and first < 0xdc00) {
                                if (!std.mem.startsWith(u8, p.s[p.i..], "\\u")) return error.InvalidUnicode;
                                p.i += 1;
                                const second = try p.hex();
                                if (second < 0xdc00 or second >= 0xe000) return error.InvalidUnicode;
                            }
                        },
                        else => return error.InvalidJson,
                    }
                },
                else => return error.InvalidJson, // a control character or the end
            }
        }
        try p.leaf(.string, start, p.i, escaped);
        p.i += 1;
    }

    /// Reads `uXXXX`.
    fn hex(p: *Parser) Error!u16 {
        if (p.s.len - p.i < 5) return error.InvalidJson;
        defer p.i += 5;
        return hexOf(p.s[p.i + 1 ..][0..4]) orelse error.InvalidJson;
    }

    fn array(p: *Parser, depth: usize) Error!void {
        if (depth == deepest) return error.TooDeep;
        const at = p.nodes.items.len;
        try p.leaf(.array, p.i, 0, false);
        p.i += 1;
        p.space();
        if (p.peek() != ']') while (true) {
            p.space();
            try p.value(depth + 1);
            p.space();
            if (p.peek() == ']') break;
            try p.expect(',');
        };
        p.close(at);
    }

    fn object(p: *Parser, depth: usize) Error!void {
        if (depth == deepest) return error.TooDeep;
        const at = p.nodes.items.len;
        var count: usize = 0;
        try p.leaf(.object, p.i, 0, false);
        p.i += 1;
        p.space();
        if (p.peek() != '}') while (true) {
            p.space();
            if (p.peek() != '"') return error.InvalidJson;
            try p.string();
            p.space();
            try p.expect(':');
            p.space();
            try p.value(depth + 1);
            count += 1;
            p.space();
            if (p.peek() == '}') break;
            try p.expect(',');
        };
        p.close(at);
        try p.checkKeys(at, count);
    }

    fn close(p: *Parser, at: usize) void {
        p.i += 1;
        p.nodes.items[at].end = @intCast(p.i);
        p.nodes.items[at].next = @intCast(p.nodes.items.len);
    }

    fn checkKeys(p: *Parser, at: usize, count: usize) Error!void {
        const nodes = p.nodes.items;
        if (count <= 12) {
            var a = at + 1;
            while (a < nodes.len) : (a = nodes[a + 1].next) {
                const key = try unescape(p.scratch, p.s, nodes[a]);
                var b = nodes[a + 1].next;
                while (b < nodes.len) : (b = nodes[b + 1].next) {
                    if (std.mem.eql(u8, key, try unescape(p.scratch, p.s, nodes[b]))) return error.DuplicateKey;
                }
            }
            return;
        }
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(p.scratch);
        try seen.ensureTotalCapacity(p.scratch, @intCast(count));
        var a = at + 1;
        while (a < nodes.len) : (a = nodes[a + 1].next) {
            if ((try seen.getOrPut(p.scratch, try unescape(p.scratch, p.s, nodes[a]))).found_existing) return error.DuplicateKey;
        }
    }
};

/// The first quote, backslash or control character from `start` on, or the end.
fn plainEnd(s: []const u8, start: usize) usize {
    const V = @Vector(16, u8);
    var i = start;
    while (i + 16 <= s.len) : (i += 16) {
        const v: V = s[i..][0..16].*;
        const found = @as(u16, @bitCast(v == @as(V, @splat('"')))) | @as(u16, @bitCast(v == @as(V, @splat('\\')))) |
            @as(u16, @bitCast(v < @as(V, @splat(0x20))));
        if (found != 0) return i + @ctz(found);
    }
    while (i < s.len and s[i] != '"' and s[i] != '\\' and s[i] >= 0x20) i += 1;
    return i;
}

fn hexOf(s: *const [4]u8) ?u16 {
    var n: u16 = 0;
    for (s) |c| n = n << 4 | (std.fmt.charToDigit(c, 16) catch return null);
    return n;
}

/// The content of a string node. Points into `source` if it can.
pub fn unescape(arena: Allocator, source: []const u8, node: Node) Allocator.Error![]const u8 {
    const s = source[node.start..node.end];
    if (!node.escaped) return s;
    const out = try arena.alloc(u8, s.len); // never longer
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] != '\\') {
            out[n] = s[i];
            n += 1;
            i += 1;
            continue;
        }
        const c = s[i + 1];
        i += 2;
        if (c != 'u') {
            out[n] = switch (c) {
                'b' => 8,
                'f' => 12,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => c,
            };
            n += 1;
            continue;
        }
        // The parser has checked the digits and the pairs
        var code: u21 = hexOf(s[i..][0..4]).?;
        i += 4;
        if (code >= 0xd800 and code < 0xdc00) {
            code = 0x10000 + ((code - 0xd800) << 10) + (hexOf(s[i + 2 ..][0..4]).? - 0xdc00);
            i += 6;
        }
        n += std.unicode.utf8Encode(code, out[n..]) catch unreachable;
    }
    return out[0..n];
}

test parse {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var nodes: std.ArrayList(Node) = .empty;
    const source = " {\"a\\u00e9\\ud83d\\ude00\": [1, -0.5e+3, true], \"b\": {}} ";
    try parse(a, a, &nodes, source);
    try std.testing.expectEqual(8, nodes.items.len);
    try std.testing.expectEqualStrings("aé😀", try unescape(a, source, nodes.items[1]));
    try std.testing.expectEqualStrings("-0.5e+3", source[nodes.items[4].start..nodes.items[4].end]);
    try std.testing.expectEqual(6, nodes.items[2].next);
    try std.testing.expectError(error.DuplicateKey, parse(a, a, &nodes, "[{\"a\": 1, \"\\u0061\": 2}]"));
    try std.testing.expectError(error.InvalidUnicode, parse(a, a, &nodes, "\"\\ud800\""));
    try std.testing.expectError(error.TooDeep, parse(a, a, &nodes, "[" ** 200));
    try std.testing.expectError(error.InvalidJson, parse(a, a, &nodes, "[1,]"));
}
