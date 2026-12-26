//! Patterns for keys: `*` and `?` within a name, `[a-z]` and `[!a-z]` for one
//! character, `**` for any number of folders. A backslash takes the next
//! character as it is.

const std = @import("std");
const interface = @import("storage.zig");
const Allocator = std.mem.Allocator;

/// How all matching keys begin.
pub fn prefix(pattern: []const u8) []const u8 {
    return pattern[0 .. std.mem.indexOfAny(u8, pattern, "*?[\\") orelse pattern.len];
}

pub fn matches(pattern: []const u8, key: []const u8) bool {
    var p: usize = 0;
    var k: usize = 0;
    // Where to go on if what follows the last `**` does not fit
    var retry: ?struct { p: usize, k: usize } = null;
    while (true) {
        const part = segment(pattern, p);
        if (part != null and std.mem.eql(u8, part.?, "**")) {
            p += 3;
            // At the end it needs a name, or `a/**` would match `a/`
            if (p > pattern.len) return k < key.len;
            retry = .{ .p = p, .k = k };
            continue;
        }
        const name = segment(key, k);
        if (part == null and name == null) return true;
        if (part != null and name != null and matchesName(part.?, name.?)) {
            p += part.?.len + 1;
            k += name.?.len + 1;
            continue;
        }
        if (retry) |*r| {
            const skipped = segment(key, r.k) orelse return false;
            r.k += skipped.len + 1;
            p = r.p;
            k = r.k;
        } else return false;
    }
}

/// Null past the end. After a slash at the end comes an empty name.
fn segment(s: []const u8, start: usize) ?[]const u8 {
    if (start > s.len) return null;
    return s[start .. std.mem.indexOfScalarPos(u8, s, start, '/') orelse s.len];
}

fn matchesName(pattern: []const u8, name: []const u8) bool {
    var p: usize = 0;
    var n: usize = 0;
    var retry: ?struct { p: usize, n: usize } = null;
    while (p < pattern.len or n < name.len) {
        if (p < pattern.len and pattern[p] == '*') {
            p += 1;
            retry = .{ .p = p, .n = n };
            continue;
        }
        if (p < pattern.len and n < name.len) {
            const size = std.unicode.utf8ByteSequenceLength(name[n]) catch 1;
            if (matchOne(pattern[p..], name[n..@min(name.len, n + size)])) |used| {
                p += used;
                n += size;
                continue;
            }
        }
        if (retry) |*r| {
            if (r.n >= name.len) return false;
            r.n += std.unicode.utf8ByteSequenceLength(name[r.n]) catch 1;
            p = r.p;
            n = r.n;
        } else return false;
    }
    return true;
}

/// How much of the pattern stands for `c`, if it does.
fn matchOne(pattern: []const u8, c: []const u8) ?usize {
    switch (pattern[0]) {
        '?' => return 1,
        '[' => {
            const negated = pattern.len > 1 and (pattern[1] == '!' or pattern[1] == '^');
            const start: usize = if (negated) 2 else 1;
            // A bracket right at the beginning is one of the characters
            const end = std.mem.indexOfScalarPos(u8, pattern, @min(pattern.len, start + 1), ']') orelse return if (std.mem.eql(u8, c, "[")) 1 else null;
            var found = false;
            var characters: std.unicode.Utf8Iterator = .{ .bytes = pattern[start..end], .i = 0 };
            while (characters.nextCodepointSlice()) |low| {
                var high = low;
                const rest = characters.bytes[characters.i..];
                if (rest.len > 1 and rest[0] == '-') {
                    characters.i += 1;
                    high = characters.nextCodepointSlice().?;
                }
                // UTF-8 sorts like the characters
                if (std.mem.order(u8, low, c) != .gt and std.mem.order(u8, c, high) != .gt) found = true;
            }
            return if (found != negated) end + 1 else null;
        },
        else => {
            const start: usize = if (pattern[0] == '\\' and pattern.len > 1) 1 else 0;
            return if (std.mem.startsWith(u8, pattern[start..], c)) start + c.len else null;
        },
    }
}

/// The files that a pattern names, a page of the listing at a time.
pub const Files = struct {
    store: interface.Storage,
    pattern: []const u8,
    page: std.heap.ArenaAllocator,
    entries: []const interface.Entry = &.{},
    index: usize = 0,
    more: bool = true,

    pub fn init(gpa: Allocator, store: interface.Storage, pattern: []const u8) Files {
        return .{ .store = store, .pattern = pattern, .page = .init(gpa) };
    }

    pub fn deinit(self: *Files) void {
        self.page.deinit();
    }

    /// The entry is valid until the next call.
    pub fn next(self: *Files) interface.Error!?interface.Entry {
        while (true) {
            if (self.index < self.entries.len) {
                defer self.index += 1;
                const entry = self.entries[self.index];
                if (matches(self.pattern, entry.key)) return entry;
                continue;
            }
            if (!self.more) return null;
            var buffer: [1024]u8 = undefined;
            const last: ?[]const u8 = if (self.entries.len == 0) null else blk: {
                const key = self.entries[self.entries.len - 1].key;
                @memcpy(buffer[0..key.len], key); // keys are not longer
                break :blk buffer[0..key.len];
            };
            _ = self.page.reset(.retain_capacity);
            const page = try self.store.list(self.page.allocator(), .{ .prefix = prefix(self.pattern), .after = last });
            self.entries = page.entries;
            self.index = 0;
            self.more = page.truncated;
        }
    }
};

test matches {
    const yes = [_][2][]const u8{
        .{ "a/**", "a/b" },         .{ "a/**", "a/b/c" },           .{ "**", "x/y" },                   .{ "**/*.md", "x.md" },
        .{ "**/*.md", "a/b/x.md" }, .{ "a/**/b/*.md", "a/b/x.md" }, .{ "a/**/b/*.md", "a/b/c/b/x.md" },
        .{ "a?c", "aéc" },
        .{ "[a-c]x", "bx" },
        .{ "[!a-c]x", "éx" },
        .{ "\\*x", "*x" },          .{ "*a*b*", "xxaxxbxx" },       .{ "[]a]", "]" },                   .{ "a[", "a[" },
    };
    const no = [_][2][]const u8{
        .{ "a/**", "a" }, .{ "a/**", "ab/c" }, .{ "*.md", "a/x.md" }, .{ "a/*", "a/b/c" }, .{ "[!a-c]x", "bx" }, .{ "\\*x", "ax" }, .{ "a", "ab" }, .{ "**/b", "a/c" },
        .{ "a/", "a" },   .{ "a", "a/" },      .{ "a/**", "a/" },     .{ "**/", "a" },
    };
    for (yes) |c| std.testing.expect(matches(c[0], c[1])) catch |err| {
        std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        return err;
    };
    for (no) |c| std.testing.expect(!matches(c[0], c[1])) catch |err| {
        std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        return err;
    };
    try std.testing.expectEqualStrings("docs/", prefix("docs/**"));
}
