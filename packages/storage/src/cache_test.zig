const std = @import("std");
const interface = @import("storage.zig");
const conformance = @import("conformance.zig");
const Cache = @import("cache.zig").Cache;
const Cached = @import("cache.zig").Cached;
const Local = @import("local.zig").Local;
const Range = interface.Range;
const testing = std.testing;
const io = testing.io;

/// One object, and what is asked of it
const Fake = struct {
    bytes: []const u8,
    version: u8 = 1,
    fetched: std.atomic.Value(u64) = .init(0),

    fn storage(f: *Fake) interface.Storage {
        return .{ .context = f, .vtable = &.{ .open = open, .put = undefined, .list = undefined, .delete = undefined } };
    }

    fn open(context: *anyopaque, _: []const u8) interface.Error!interface.Object {
        const f: *Fake = @ptrCast(@alignCast(context));
        return .{ .context = f, .vtable = &.{ .read = read, .close = close }, .size = f.bytes.len, .etag = interface.ETag.init(&.{f.version}).? };
    }

    fn read(context: *anyopaque, ranges: []const Range) interface.Error!void {
        const f: *Fake = @ptrCast(@alignCast(context));
        for (ranges) |range| {
            @memcpy(range.buffer, f.bytes[@intCast(range.offset)..][0..range.buffer.len]);
            _ = f.fetched.fetchAdd(range.buffer.len, .monotonic);
        }
    }

    fn close(_: *anyopaque) void {}
};

fn pathOf(tmp: *const testing.TmpDir, buffer: []u8) ![]const u8 {
    return buffer[0..try tmp.dir.realPath(io, buffer)];
}

fn expectRead(object: interface.Object, content: []const u8, offset: usize, len: usize) !void {
    const buffer = try testing.allocator.alloc(u8, len);
    defer testing.allocator.free(buffer);
    @memset(buffer, 0xaa);
    try object.read(&.{.{ .offset = offset, .buffer = buffer }});
    try testing.expectEqualSlices(u8, content[offset..][0..len], buffer);
}

fn makeContent(len: usize) ![]u8 {
    const content = try testing.allocator.alloc(u8, len);
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(content);
    return content;
}

test "a store behind a cache is a store" {
    for ([_]struct { u64, bool }{ .{ 1 << 20, false }, .{ 0, true }, .{ 5000, true } }) |case| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var kept = testing.tmpDir(.{ .iterate = true });
        defer kept.cleanup();
        var local: Local = try .init(testing.allocator, io, tmp.dir, .{});
        defer local.deinit();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var cache: Cache = try .init(testing.allocator, io, .{ .memory = case[0], .dir = if (case[1]) try pathOf(&kept, &buffer) else null });
        defer cache.deinit();
        var cached: Cached = .{ .cache = &cache, .inner = local.storage(), .name = "x" };
        try conformance.run(testing.allocator, io, cached.storage(), "");
    }
}

test "random ranges, with room for all and for little" {
    const content = try makeContent(300_000);
    defer testing.allocator.free(content);
    // Bytes in memory, a folder, and bytes in it
    for ([_]struct { u64, bool, u64 }{
        .{ 1 << 30, false, 0 }, .{ 0, true, 1 << 30 },      .{ 1 << 30, true, 1 << 30 },
        .{ 100_000, false, 0 }, .{ 60_000, true, 1 << 30 }, .{ 20_000, true, 200_000 },
        .{ 0, true, 200_000 },
    }) |case| {
        var kept = testing.tmpDir(.{ .iterate = true });
        defer kept.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var cache: Cache = try .init(testing.allocator, io, .{ .memory = case[0], .dir = if (case[1]) try pathOf(&kept, &buffer) else null, .disk = case[2] });
        defer cache.deinit();
        var fake: Fake = .{ .bytes = content };
        var cached: Cached = .{ .cache = &cache, .inner = fake.storage(), .name = "x" };
        const has_room = @max(case[0], case[2]) == 1 << 30;

        var prng: std.Random.DefaultPrng = .init(3);
        const r = prng.random();
        const seen = try testing.allocator.alloc(bool, content.len);
        defer testing.allocator.free(seen);
        @memset(seen, false);
        for (0..60) |_| {
            const object = try cached.storage().open("a");
            defer object.close();
            for (0..5) |_| {
                var arena: std.heap.ArenaAllocator = .init(testing.allocator);
                defer arena.deinit();
                const ranges = try arena.allocator().alloc(Range, r.uintAtMost(usize, 8));
                var wanted: u64 = 0;
                var fresh: u64 = 0;
                for (ranges) |*range| {
                    const len = r.uintAtMost(usize, if (r.boolean()) 100 else 20_000);
                    range.* = .{ .offset = r.uintAtMost(usize, content.len - len), .buffer = try arena.allocator().alloc(u8, len) };
                    @memset(range.buffer, 0xaa);
                    wanted += len;
                    // Twice in one read is fetched twice
                    for (seen[@intCast(range.offset)..][0..len]) |s| fresh += @intFromBool(!s);
                }
                const fetched = fake.fetched.load(.monotonic);
                const had = object.cached();
                try object.read(ranges);
                for (ranges) |range| try testing.expectEqualSlices(u8, content[@intCast(range.offset)..][0..range.buffer.len], range.buffer);
                const now = fake.fetched.load(.monotonic) - fetched;
                try testing.expectEqual(wanted, now + object.cached() - had);
                if (has_room) try testing.expectEqual(fresh, now);
                for (ranges) |range| @memset(seen[@intCast(range.offset)..][0..range.buffer.len], true);
                try testing.expect(cache.used() <= case[0]);
                if (case[1]) try testing.expect(try bytesIn(kept.dir) <= case[2]);
            }
        }
    }
}

fn bytesIn(dir: std.Io.Dir) !u64 {
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    var sum: u64 = 0;
    while (try walker.next(io)) |entry| if (entry.kind == .file) {
        sum += (try entry.dir.statFile(io, entry.basename, .{})).size;
    };
    return sum;
}

test "a changed object, another store and another process" {
    const content = try makeContent(50_000);
    defer testing.allocator.free(content);
    const other = try testing.allocator.dupe(u8, content);
    defer testing.allocator.free(other);
    std.mem.reverse(u8, other);
    var kept = testing.tmpDir(.{ .iterate = true });
    defer kept.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const options: Cache.Options = .{ .dir = try pathOf(&kept, &buffer) };
    var fake: Fake = .{ .bytes = content };
    {
        var cache: Cache = try .init(testing.allocator, io, options);
        defer cache.deinit();
        var cached: Cached = .{ .cache = &cache, .inner = fake.storage(), .name = "x" };
        const old = try cached.storage().open("a");
        defer old.close();
        try expectRead(old, content, 100, 9000);
        // Same size, same key
        fake.bytes = other;
        fake.version = 2;
        const new = try cached.storage().open("a");
        defer new.close();
        try expectRead(new, other, 100, 9000);
        try expectRead(old, content, 100, 9000);
        try testing.expectEqual(18_000, fake.fetched.load(.monotonic));

        var elsewhere: Fake = .{ .bytes = content, .version = 2 };
        var second: Cached = .{ .cache = &cache, .inner = elsewhere.storage(), .name = "y" };
        const object = try second.storage().open("a");
        defer object.close();
        try expectRead(object, content, 100, 9000);
    }
    var cache: Cache = try .init(testing.allocator, io, options);
    defer cache.deinit();
    var cached: Cached = .{ .cache = &cache, .inner = fake.storage(), .name = "x" };
    const object = try cached.storage().open("a");
    defer object.close();
    try expectRead(object, other, 200, 8000);
    try testing.expectEqual(18_000, fake.fetched.load(.monotonic));
    try testing.expectEqual(8000, object.cached());
}

test "damaged files are not used" {
    const content = try makeContent(200_000);
    defer testing.allocator.free(content);
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    var damaged: usize = 0;
    for (0..150) |round| {
        var kept = testing.tmpDir(.{ .iterate = true });
        defer kept.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const options: Cache.Options = .{ .memory = 0, .dir = try pathOf(&kept, &buffer) };
        var fake: Fake = .{ .bytes = content };
        // Before the cache is opened again, or while it is open
        var cache: Cache = try .init(testing.allocator, io, options);
        var is_open = true;
        defer if (is_open) cache.deinit();
        var cached: Cached = .{ .cache = &cache, .inner = fake.storage(), .name = "x" };
        {
            const object = try cached.storage().open("a");
            defer object.close();
            try expectRead(object, content, 0, content.len);
            if (round % 2 == 0) {
                try damage(kept.dir, r);
                try expectRead(object, content, 0, content.len);
                try expectRead(object, content, 0, content.len);
            }
        }
        if (round % 2 == 1) {
            cache.deinit();
            is_open = false;
            try damage(kept.dir, r);
            cache = try .init(testing.allocator, io, options);
            is_open = true;
            const object = try cached.storage().open("a");
            defer object.close();
            try expectRead(object, content, 0, content.len);
        }
        damaged += @intFromBool(fake.fetched.load(.monotonic) > content.len);
    }
    // A changed header is only seen when the file is opened again
    try testing.expect(damaged > 100);
}

fn damage(dir: std.Io.Dir, r: std.Random) !void {
    var walker = try dir.walk(testing.allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| if (entry.kind == .file) {
        const file = try entry.dir.openFile(io, entry.basename, .{ .mode = .read_write });
        defer file.close(io);
        const size = (try file.stat(io)).size;
        switch (r.uintLessThan(u8, 3)) {
            0 => try file.setLength(io, r.uintLessThan(u64, size)),
            1 => {
                const at = r.uintLessThan(u64, size);
                var byte: [1]u8 = undefined;
                _ = try file.readPositionalAll(io, &byte, at);
                byte[0] ^= @as(u8, 1) << r.int(u3);
                try file.writePositionalAll(io, &byte, at);
            },
            else => try entry.dir.deleteFile(io, entry.basename),
        }
    };
}

test "files that are not ours stay" {
    var kept = testing.tmpDir(.{ .iterate = true });
    defer kept.cleanup();
    try kept.dir.createDirPath(io, "v1/photos");
    try kept.dir.createDirPath(io, "v1/" ++ "ab" ** 32);
    const mine = [_][]const u8{ "v1/photos/0123456789abcdef", "v1/notes", "v1/" ++ "ab" ** 32 ++ "/a.txt" };
    for (mine) |path| try kept.dir.writeFile(io, .{ .sub_path = path, .data = "x" ** 5000 });
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const content = try makeContent(100_000);
    defer testing.allocator.free(content);
    var cache: Cache = try .init(testing.allocator, io, .{ .memory = 0, .dir = try pathOf(&kept, &buffer), .disk = 30_000 });
    defer cache.deinit();
    var fake: Fake = .{ .bytes = content };
    var cached: Cached = .{ .cache = &cache, .inner = fake.storage(), .name = "x" };
    const object = try cached.storage().open("a");
    defer object.close();
    for (0..20) |i| try expectRead(object, content, i * 5000, 5000);
    for (mine) |path| try testing.expectEqual(5000, (try kept.dir.statFile(io, path, .{})).size);
}

test "several threads" {
    const content = try makeContent(400_000);
    defer testing.allocator.free(content);
    var kept = testing.tmpDir(.{ .iterate = true });
    defer kept.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    var cache: Cache = try .init(testing.allocator, io, .{ .memory = 90_000, .dir = try pathOf(&kept, &buffer), .disk = 500_000 });
    defer cache.deinit();
    var fake: Fake = .{ .bytes = content };
    var cached: Cached = .{ .cache = &cache, .inner = fake.storage(), .name = "x" };
    const Work = struct {
        fn run(store: interface.Storage, bytes: []const u8, seed: u64, failed: *std.atomic.Value(bool)) void {
            readAll(store, bytes, seed) catch failed.store(true, .monotonic);
        }
        fn readAll(store: interface.Storage, bytes: []const u8, seed: u64) !void {
            var prng: std.Random.DefaultPrng = .init(seed);
            const r = prng.random();
            for (0..60) |_| {
                const object = try store.open("a");
                defer object.close();
                for (0..4) |_| {
                    const len = r.uintAtMost(usize, 15_000);
                    try expectRead(object, bytes, r.uintAtMost(usize, bytes.len - len), len);
                }
            }
        }
    };
    var failed: std.atomic.Value(bool) = .init(false);
    var threads: [6]std.Thread = undefined;
    for (&threads, 0..) |*t, i| t.* = try .spawn(.{}, Work.run, .{ cached.storage(), content, i, &failed });
    for (threads) |t| t.join();
    try testing.expect(!failed.load(.monotonic));
    try testing.expect(cache.used() <= 90_000);
}

test "without memory for the cache a read still works" {
    const content = try makeContent(30_000);
    defer testing.allocator.free(content);
    var fail_at: usize = 0;
    var tolerated: usize = 0;
    // From this allocation on all fail. The first belong to the open and the read
    // themselves, those after them to what is kept
    while (true) : (fail_at += 1) {
        var kept = testing.tmpDir(.{ .iterate = true });
        defer kept.cleanup();
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        var failing: std.testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = fail_at });
        var cache: Cache = try .init(failing.allocator(), io, .{ .dir = try pathOf(&kept, &buffer) });
        defer cache.deinit();
        var fake: Fake = .{ .bytes = content };
        var cached: Cached = .{ .cache = &cache, .inner = fake.storage(), .name = "x" };
        for (0..2) |round| {
            const object = cached.storage().open("a") catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            defer object.close();
            expectRead(object, content, 10, 20_000) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                continue;
            };
            if (round == 0 and failing.has_induced_failure) tolerated += 1;
        }
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(tolerated > 5);
}
