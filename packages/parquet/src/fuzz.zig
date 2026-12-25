//! Damages files and reads them. Nothing may crash, leak or read beyond its
//! memory. Run with: zig build fuzz -- SECONDS FILES

const std = @import("std");
const File = @import("file.zig").File;
const memory = @import("storage").memory;
const Allocator = std.mem.Allocator;

/// Reads all columns one by one, so an error in one does not hide the others.
pub fn readAll(gpa: Allocator, bytes: []const u8, verify_checksums: bool, max_rows: usize) !void {
    var file: File = try .open(gpa, memory.object(&bytes));
    defer file.deinit();
    for (0..@min(file.row_groups.len, 4)) |g| for (0..file.columns.len) |c| {
        readColumn(gpa, &file, g, c, verify_checksums, max_rows) catch {};
    };
}

fn readColumn(gpa: Allocator, file: *const File, group: usize, column: usize, verify_checksums: bool, max_rows: usize) !void {
    var rows = try file.rowGroup(gpa, group, .{ .columns = &.{column}, .verify_checksums = verify_checksums });
    defer rows.deinit();
    // A damaged count may promise billions of rows
    for (0..50) |_| {
        const batch = try rows.next(max_rows) orelse return;
        defer batch.release();
        // Looks at every value, which finds positions that lead nowhere
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        for (batch.columns) |array| {
            for (0..array.length) |row| {
                std.mem.doNotOptimizeAway(try array.get(arena.allocator(), row));
                if (row % 256 == 0) _ = arena.reset(.retain_capacity);
            }
        }
    }
}

const Debug = std.heap.DebugAllocator(.{ .enable_memory_limit = true });

pub fn round(seed: u64, files: []const []const u8) !void {
    var debug: Debug = .init;
    debug.requested_memory_limit = 64 << 20;
    const gpa = debug.allocator();
    {
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        const original = files[random.uintLessThan(usize, files.len)];
        const bytes = try std.heap.page_allocator.dupe(u8, original);
        defer std.heap.page_allocator.free(bytes);
        const footer = @min(bytes.len, 2048);
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
            const at = switch (random.uintLessThan(usize, 3)) {
                0 => random.uintLessThan(usize, bytes.len),
                1 => random.uintLessThan(usize, @min(bytes.len, 256)),
                else => bytes.len - 1 - random.uintLessThan(usize, footer),
            };
            switch (random.uintLessThan(usize, 3)) {
                0 => bytes[at] = random.int(u8),
                1 => bytes[at] ^= @as(u8, 1) << random.int(u3),
                else => bytes[at] = ([_]u8{ 0, 1, 0x7f, 0x80, 0xfe, 0xff })[random.uintLessThan(usize, 6)],
            }
        }
        readAll(gpa, bytes, random.uintLessThan(usize, 4) == 0, random.intRangeAtMost(usize, 1, 5000)) catch {};
    }
    if (debug.deinit() == .leak) return error.Leak;
}

threadlocal var current_seed: u64 = 0;
pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, address: ?usize) noreturn {
        std.debug.print("while fuzzing with seed {d}\n", .{current_seed});
        std.debug.defaultPanic(message, address);
    }
}.panic);

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3) return error.Usage;
    const seconds = try std.fmt.parseInt(u64, args[1], 10);
    var files: std.ArrayList([]const u8) = .empty;
    for (args[2..]) |path| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, path, arena, .limited(1 << 20));
        try files.append(arena, bytes);
    }
    const workers = try std.Thread.getCpuCount();
    const threads = try arena.alloc(std.Thread, workers);
    var rounds: std.atomic.Value(u64) = .init(0);
    const start: u64 = @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(init.io).nanoseconds)));
    for (threads, 0..) |*thread, i| thread.* = try .spawn(.{}, work, .{ init.io, start +% i * 1_000_000_007, seconds, files.items, &rounds });
    for (threads) |thread| thread.join();
    std.debug.print("{d} damaged files, no failure\n", .{rounds.load(.monotonic)});
}

fn work(io: std.Io, first: u64, seconds: u64, files: []const []const u8, rounds: *std.atomic.Value(u64)) void {
    const start = std.Io.Clock.awake.now(io);
    var seed = first;
    while (start.untilNow(io, .awake).toSeconds() < seconds) : (seed +%= 1) {
        current_seed = seed;
        round(seed, files) catch |err| std.debug.panic("{t}", .{err});
        _ = rounds.fetchAdd(1, .monotonic);
    }
}

test "what is not a file" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "", "PAR1", "PAR1PAR1PAR1", "PAR1\xff\xff\xff\x7fPAR1", "PAR1....\x04\x00\x00\x00PAR2" }) |bytes| {
        try std.testing.expectError(error.NotParquet, readAll(gpa, bytes, true, 10));
    }
    try std.testing.expectError(error.Encrypted, readAll(gpa, "PARE....\x04\x00\x00\x00PARE", true, 10));
    try std.testing.expectError(error.Corrupt, readAll(gpa, "PAR1\x00\x01\x00\x00\x00PAR1", true, 10));
}
