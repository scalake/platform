//! Just enough XML for the answers of S3: elements by name, and their text.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// The elements called `name`, in order. They must not nest in themselves.
pub const Elements = struct {
    rest: []const u8,
    name: []const u8,

    /// What is between the tags, not decoded.
    pub fn next(self: *Elements) ?[]const u8 {
        while (std.mem.indexOfScalar(u8, self.rest, '<')) |open| {
            const tag = self.rest[open + 1 ..];
            self.rest = tag;
            if (!std.mem.startsWith(u8, tag, self.name)) continue;
            const after = tag[self.name.len..];
            if (after.len == 0 or (after[0] != '>' and after[0] != ' ' and after[0] != '/')) continue;
            const close = std.mem.indexOfScalar(u8, after, '>') orelse return null;
            const content = after[close + 1 ..];
            if (close > 0 and after[close - 1] == '/') {
                self.rest = content;
                return "";
            }
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, content, from, "</")) |end| : (from = end + 2) {
                const name = content[end + 2 ..];
                if (!std.mem.startsWith(u8, name, self.name)) continue;
                if (name.len == self.name.len or name[self.name.len] != '>') continue;
                self.rest = name[self.name.len + 1 ..];
                return content[0..end];
            }
            return null;
        }
        return null;
    }
};

pub fn elements(document: []const u8, name: []const u8) Elements {
    return .{ .rest = document, .name = name };
}

/// The decoded text of the first element called `name`.
pub fn text(arena: Allocator, document: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    var found = elements(document, name);
    return try decode(arena, found.next() orelse return null);
}

fn decode(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, raw, '&') == null) return raw;
    const names = [_]struct { []const u8, u8 }{
        .{ "&quot;", '"' },  .{ "&amp;", '&' }, .{ "&lt;", '<' },   .{ "&gt;", '>' },
        .{ "&apos;", '\'' }, .{ "&#34;", '"' }, .{ "&#39;", '\'' }, .{ "&#x22;", '"' },
    };
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    outer: while (i < raw.len) {
        for (names) |entry| if (std.mem.startsWith(u8, raw[i..], entry[0])) {
            try out.append(arena, entry[1]);
            i += entry[0].len;
            continue :outer;
        };
        try out.append(arena, raw[i]);
        i += 1;
    }
    return out.items;
}

test "elements" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const document = "<?xml?><R xmlns=\"x\"><KeyCount>2</KeyCount><Key>a &amp;&quot;b</Key><Key/><Key>c</Key></R>";
    var keys = elements(document, "Key");
    try std.testing.expectEqualStrings("a &amp;&quot;b", keys.next().?);
    try std.testing.expectEqualStrings("", keys.next().?);
    try std.testing.expectEqualStrings("c", keys.next().?);
    try std.testing.expectEqual(null, keys.next());
    try std.testing.expectEqualStrings("a &\"b", (try text(arena.allocator(), document, "Key")).?);
    try std.testing.expectEqual(null, try text(arena.allocator(), "<Key>cut", "Key"));

    var prng: std.Random.DefaultPrng = .init(1);
    var buffer: [30]u8 = undefined;
    for (0..50_000) |_| {
        const input = buffer[0..prng.random().uintAtMost(usize, buffer.len)];
        for (input) |*c| c.* = "<>/Key &amp;"[prng.random().uintLessThan(usize, 12)];
        var found = elements(input, "Key");
        while (found.next()) |_| {}
    }
}
