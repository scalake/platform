//! What every storage backend must do. Backends call `run` from their tests.

const std = @import("std");
const storage = @import("storage.zig");
const Storage = storage.Storage;
const Range = storage.Range;
const testing = std.testing;
const Io = std.Io;

/// Works on keys below `prefix`, which must be empty, and removes them again.
pub fn run(gpa: std.mem.Allocator, io: Io, s: Storage, comptime prefix: []const u8) !void {
    try objects(gpa, s, prefix ++ "objects/");
    try ranges(gpa, s, prefix ++ "ranges/");
    try conditions(s, prefix ++ "conditions/");
    try listing(gpa, s, prefix ++ "listing/");
    try racing(gpa, io, s, prefix ++ "racing/");
    try clear(gpa, s, prefix);
}

fn clear(gpa: std.mem.Allocator, s: Storage, prefix: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    while (true) {
        const page = try s.list(arena.allocator(), .{ .prefix = prefix });
        for (page.entries) |entry| try s.delete(entry.key);
        if (!page.truncated) break;
    }
    try testing.expectEqual(0, (try s.list(arena.allocator(), .{ .prefix = prefix })).entries.len);
}

fn expectContent(gpa: std.mem.Allocator, s: Storage, key: []const u8, expected: []const u8) !void {
    const object = try s.open(key);
    defer object.close();
    try testing.expectEqual(expected.len, object.size);
    const buffer = try gpa.alloc(u8, expected.len);
    defer gpa.free(buffer);
    try object.read(&.{.{ .offset = 0, .buffer = buffer }});
    try testing.expectEqualSlices(u8, expected, buffer);
}

fn objects(gpa: std.mem.Allocator, s: Storage, comptime prefix: []const u8) !void {
    const key = prefix ++ "a b/é+%?#&=.txt";
    try testing.expectError(error.NotFound, s.open(key));
    const first = try s.put(key, "first", .always);
    try expectContent(gpa, s, key, "first");

    const old = try s.open(key);
    defer old.close();
    try testing.expect(old.etag.eql(first));
    const second = try s.put(key, "other", .always);
    try testing.expect(!first.eql(second));
    try expectContent(gpa, s, key, "other");
    // An open object is one version: the old bytes, or a refusal
    var buffer: [5]u8 = undefined;
    if (old.read(&.{.{ .offset = 0, .buffer = &buffer }})) |_| {
        try testing.expectEqualStrings("first", &buffer);
    } else |err| try testing.expectEqual(error.ObjectChanged, err);

    _ = try s.put(key, "", .always);
    try expectContent(gpa, s, key, "");
    try s.delete(key);
    try s.delete(key);
    try testing.expectError(error.NotFound, s.open(key));

    try testing.expectError(error.InvalidKey, s.open("../outside"));
    try testing.expectError(error.InvalidKey, s.put("/etc/outside", "", .always));
    try testing.expectError(error.InvalidKey, s.delete("a//b"));
}

fn ranges(gpa: std.mem.Allocator, s: Storage, comptime prefix: []const u8) !void {
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    const content = try gpa.alloc(u8, 200_003);
    defer gpa.free(content);
    random.bytes(content);
    _ = try s.put(prefix ++ "data", content, .always);
    const object = try s.open(prefix ++ "data");
    defer object.close();

    // More ranges than any queue is deep: overlapping, empty, and at both ends
    var list: [300]Range = undefined;
    for (&list, 0..) |*range, i| {
        const len = if (i % 50 == 0) 0 else random.uintAtMost(usize, 1000);
        const offset = switch (i % 10) {
            0 => 0,
            1 => content.len - len,
            else => random.uintAtMost(usize, content.len - len),
        };
        range.* = .{ .offset = offset, .buffer = try gpa.alloc(u8, len) };
    }
    defer for (list) |range| gpa.free(range.buffer);
    try object.read(&list);
    for (list) |range| try testing.expectEqualSlices(u8, content[@intCast(range.offset)..][0..range.buffer.len], range.buffer);

    try object.read(&.{});
    var buffer: [2]u8 = undefined;
    try object.read(&.{.{ .offset = content.len, .buffer = buffer[0..0] }});
    try testing.expectError(error.RangeOutOfBounds, object.read(&.{.{ .offset = content.len - 1, .buffer = &buffer }}));
    try testing.expectError(error.RangeOutOfBounds, object.read(&.{.{ .offset = std.math.maxInt(u64), .buffer = &buffer }}));
}

fn conditions(s: Storage, comptime prefix: []const u8) !void {
    const key = prefix ++ "a";
    const first = try s.put(key, "1", .if_absent);
    try testing.expectError(error.PreconditionFailed, s.put(key, "2", .if_absent));
    const second = try s.put(key, "2", .{ .if_match = first });
    try testing.expectError(error.PreconditionFailed, s.put(key, "3", .{ .if_match = first }));
    // The same bytes as before are fine for either answer, but not lost
    _ = try s.put(key, "3", .{ .if_match = second });
    try s.delete(key);
    if (s.put(key, "4", .{ .if_match = second })) |_| {
        return error.MatchedMissingObject;
    } else |err| switch (err) {
        error.PreconditionFailed, error.NotFound => {}, // S3 says not found
        else => return err,
    }
    _ = try s.put(key, "5", .if_absent);
}

fn listing(gpa: std.mem.Allocator, s: Storage, comptime prefix: []const u8) !void {
    // In byte order. A folder sorts by its slash, after '-' and '.'
    const names = [_][]const u8{ "a-b", "a.txt", "a/b", "a/b0", "a/c/d", "a0", "b/a", "b/é", "é" };
    var order = names;
    var prng: std.Random.DefaultPrng = .init(5);
    prng.random().shuffle([]const u8, &order);
    var key_buffer: [200]u8 = undefined;
    for (order) |name| _ = try s.put(try std.fmt.bufPrint(&key_buffer, prefix ++ "{s}", .{name}), name, .always);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (1..names.len + 2) |limit| {
        var seen: usize = 0;
        var after: ?[]const u8 = null;
        while (true) {
            const page = try s.list(arena, .{ .prefix = prefix, .after = after, .limit = limit });
            try testing.expect(page.entries.len <= limit);
            for (page.entries) |entry| {
                try testing.expectEqualStrings(names[seen], entry.key[prefix.len..]);
                try testing.expectEqual(names[seen].len, entry.size);
                const object = try s.open(entry.key);
                defer object.close();
                try testing.expect(object.etag.eql(entry.etag));
                seen += 1;
            }
            if (!page.truncated) break;
            after = page.entries[page.entries.len - 1].key;
        }
        try testing.expectEqual(names.len, seen);
    }

    const cases = .{ .{ "a", 6 }, .{ "a/", 3 }, .{ "a/b", 2 }, .{ "a/c/", 1 }, .{ "b/a", 1 }, .{ "c", 0 }, .{ "a/b/", 0 } };
    inline for (cases) |case| {
        const page = try s.list(arena, .{ .prefix = prefix ++ case[0] });
        try testing.expectEqual(case[1], page.entries.len);
        try testing.expect(!page.truncated);
    }
    // `after` need not exist
    const rest = try s.list(arena, .{ .prefix = prefix, .after = prefix ++ "a/bb" });
    try testing.expectEqualStrings(prefix ++ "a/c/d", rest.entries[0].key);
}

const Race = struct {
    s: Storage,
    key: []const u8,
    created: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),

    const threads = 8;
    const rounds = 10;

    fn create(race: *Race) void {
        if (race.s.put(race.key, "0", .if_absent)) |_| {
            _ = race.created.fetchAdd(1, .monotonic);
        } else |err| if (err != error.PreconditionFailed) race.failed.store(true, .monotonic);
    }

    fn count(race: *Race) void {
        for (0..rounds) |_| race.increment() catch race.failed.store(true, .monotonic);
    }

    fn increment(race: *Race) !void {
        while (true) {
            const object = try race.s.open(race.key);
            defer object.close();
            var buffer: [20]u8 = undefined;
            const text = buffer[0..@intCast(object.size)];
            object.read(&.{.{ .offset = 0, .buffer = text }}) catch |err| {
                if (err == error.ObjectChanged) continue else return err;
            };
            const n = try std.fmt.parseInt(usize, text, 10);
            const next = try std.fmt.bufPrint(&buffer, "{d}", .{n + 1});
            _ = race.s.put(race.key, next, .{ .if_match = object.etag }) catch |err| {
                if (err == error.PreconditionFailed) continue else return err;
            };
            return;
        }
    }
};

fn racing(gpa: std.mem.Allocator, io: Io, s: Storage, comptime prefix: []const u8) !void {
    var race: Race = .{ .s = s, .key = prefix ++ "counter" };
    inline for (.{ Race.create, Race.count }) |function| {
        var group: Io.Group = .init;
        defer group.cancel(io);
        for (0..Race.threads) |_| try group.concurrent(io, function, .{&race});
        try group.await(io);
    }
    try testing.expect(!race.failed.load(.monotonic));
    try testing.expectEqual(1, race.created.load(.monotonic));
    try expectContent(gpa, s, race.key, std.fmt.comptimePrint("{d}", .{Race.threads * Race.rounds}));
}
