//! Random data through every codec, and damaged data through every decoder.
//! The tests run it briefly, `zig build fuzz` for as long as it is told.

const std = @import("std");
const root = @import("root.zig");
const Codec = root.Codec;

const codecs = std.enums.values(Codec);

pub const Fuzzer = struct {
    gpa: std.mem.Allocator,
    context: root.Context,
    prng: std.Random.DefaultPrng,
    input: std.ArrayList(u8) = .empty,
    compressed: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, seed: u64) Fuzzer {
        return .{ .gpa = gpa, .context = .init(gpa), .prng = .init(seed) };
    }

    pub fn deinit(self: *Fuzzer) void {
        self.context.deinit();
        self.input.deinit(self.gpa);
        self.compressed.deinit(self.gpa);
    }

    /// One input through one codec and back, then damaged a number of times.
    pub fn round(self: *Fuzzer, max_len: usize) !void {
        const random = self.prng.random();
        try self.generate(max_len);
        const codec = codecs[random.uintLessThan(usize, codecs.len)];
        self.compressed.clearRetainingCapacity();
        try self.context.compress(self.gpa, codec, self.input.items, &self.compressed);

        const copy = try self.gpa.alloc(u8, self.input.items.len);
        defer self.gpa.free(copy);
        try self.context.decompressInto(codec, self.compressed.items, copy);
        if (!std.mem.eql(u8, copy, self.input.items)) return error.RoundTripDiffers;
        const grown = try self.context.decompressAlloc(self.gpa, codec, self.compressed.items, copy.len);
        defer self.gpa.free(grown);
        if (!std.mem.eql(u8, grown, copy)) return error.RoundTripDiffers;

        for (0..20) |_| {
            try self.damage();
            // Exactly sized memory, so that a read beyond it can be noticed
            const damaged = try self.gpa.dupe(u8, self.compressed.items);
            defer self.gpa.free(damaged);
            self.context.decompressInto(codec, damaged, copy) catch |err| if (err == error.OutOfMemory) return err;
            const limit = max_len * 2;
            if (self.context.decompressAlloc(self.gpa, codec, damaged, limit)) |bytes| {
                defer self.gpa.free(bytes);
                if (bytes.len > limit) return error.LimitIgnored;
            } else |err| if (err == error.OutOfMemory) return err;
        }
    }

    /// Runs, repeats from before and noise, in random proportions.
    fn generate(self: *Fuzzer, max_len: usize) !void {
        const random = self.prng.random();
        self.input.clearRetainingCapacity();
        // Small sizes have the special cases
        const len = random.uintAtMost(usize, if (random.boolean()) @min(300, max_len) else max_len);
        const letters = random.intRangeAtMost(usize, 1, 256);
        const noise = random.uintLessThan(usize, 100);
        while (self.input.items.len < len) {
            const have = self.input.items.len;
            const n = @min(len - have, 1 + random.uintLessThan(usize, @as(usize, 1) << random.intRangeAtMost(u4, 1, 12)));
            try self.input.ensureUnusedCapacity(self.gpa, n);
            if (random.uintLessThan(usize, 100) < noise or have == 0) {
                for (0..n) |_| {
                    // Uneven, so that entropy coding has something to do
                    const c = @min(random.uintLessThan(usize, letters), random.uintLessThan(usize, letters));
                    self.input.appendAssumeCapacity(@intCast(c));
                }
            } else {
                const from = random.uintLessThan(usize, have);
                for (0..n) |i| self.input.appendAssumeCapacity(self.input.items[from + i]);
            }
        }
    }

    fn damage(self: *Fuzzer) !void {
        const random = self.prng.random();
        const bytes = &self.compressed;
        for (0..random.intRangeAtMost(usize, 1, 4)) |_| {
            const len = bytes.items.len;
            // Headers and tables are at the front
            const reach = if (random.boolean()) @min(len, 64) else len;
            const at = if (reach == 0) 0 else random.uintLessThan(usize, reach);
            switch (random.uintLessThan(usize, 7)) {
                0 => if (len > 0) bytes.shrinkRetainingCapacity(at),
                1 => try bytes.insert(self.gpa, at, random.int(u8)),
                2 => if (len > 0) {
                    _ = bytes.orderedRemove(at);
                },
                3 => if (len > 0) {
                    bytes.items[at] = ([_]u8{ 0, 1, 127, 128, 254, 255 })[random.uintLessThan(usize, 6)];
                },
                4 => if (len > 0) {
                    bytes.items[at] = random.int(u8);
                },
                else => if (len > 0) {
                    bytes.items[at] ^= @as(u8, 1) << random.int(u3);
                },
            }
        }
    }
};

test "a short run of the fuzzer" {
    var fuzzer: Fuzzer = .init(std.testing.allocator, 6);
    defer fuzzer.deinit();
    for (0..600) |_| try fuzzer.round(20_000);
}

test "lengths around the edges of blocks and windows" {
    const gpa = std.testing.allocator;
    var context: root.Context = .init(gpa);
    defer context.deinit();
    const all = try gpa.alloc(u8, (8 << 20) + 300_000);
    defer gpa.free(all);
    // Repeats at the largest distances, between stretches of noise
    var prng: std.Random.DefaultPrng = .init(7);
    prng.random().bytes(all);
    for (all[100_000..200_000]) |*c| c.* = 'a' + c.* % 4;
    @memcpy(all[8 << 20 ..][0..200_000], all[0..200_000]);
    for (codecs) |codec| for ([_]usize{
        0, 1, 2, 3, 4, 12, 13, 31, 32, 63, 64, 255, 256, 257, 1023, 1024, 4095, 4096, 16383, 16384, 65535, 65536, 65537, 65791, 65792, 131071, 131072, 131073, 262144, all.len,
    }) |len| for ([_][]const u8{ all[0..len], all[@min(100_000, all.len - len)..][0..len] }) |input| {
        var compressed: std.ArrayList(u8) = .empty;
        defer compressed.deinit(gpa);
        try context.compress(gpa, codec, input, &compressed);
        const copy = try context.decompressAlloc(gpa, codec, compressed.items, len);
        defer gpa.free(copy);
        try std.testing.expect(std.mem.eql(u8, input, copy));
        if (len > 0) try std.testing.expectError(error.TooLong, context.decompressAlloc(gpa, codec, compressed.items, len - 1));
    };
}

/// `fuzz SECONDS [SEED]`, one worker per core. The seed of a failure repeats it.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 60;
    const first: u64 = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(init.io).nanoseconds)));
    const workers = try std.Thread.getCpuCount();
    const threads = try init.arena.allocator().alloc(std.Thread, workers);
    var rounds: std.atomic.Value(u64) = .init(0);
    std.debug.print("fuzzing for {d} s, {d} workers, seed {d}\n", .{ seconds, workers, first });
    for (threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, work, .{ init.io, first +% i * 1_000_000_007, seconds, &rounds });
    for (threads) |thread| thread.join();
    std.debug.print("{d} rounds, no failure\n", .{rounds.load(.monotonic)});
}

fn work(io: std.Io, first: u64, seconds: u64, rounds: *std.atomic.Value(u64)) void {
    const start = std.Io.Clock.awake.now(io);
    var seed = first;
    while (start.untilNow(io, .awake).toSeconds() < seconds) : (seed +%= 1) {
        // A small number of rounds per seed, so that a failure is quick to repeat.
        // The debug allocator notices leaks and writes outside of memory.
        current_seed = seed;
        var debug: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
        var fuzzer: Fuzzer = .init(debug.allocator(), seed);
        for (0..50) |_| fuzzer.round(200_000) catch |err| std.debug.panic("seed {d}: {t}", .{ seed, err });
        fuzzer.deinit();
        if (debug.deinit() == .leak) std.debug.panic("seed {d}: leak", .{seed});
        _ = rounds.fetchAdd(50, .monotonic);
    }
}

threadlocal var current_seed: u64 = 0;
pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, address: ?usize) noreturn {
        std.debug.print("while fuzzing with seed {d}\n", .{current_seed});
        std.debug.defaultPanic(message, address);
    }
}.panic);
