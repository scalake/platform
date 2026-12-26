//! Reads random Markdown, front matter and patterns. Nothing may crash, leak or
//! take long. Run with: zig build fuzz -- SECONDS [SEED]

const std = @import("std");
const textfile = @import("textfile");
const block = @import("block.zig");
const glob = @import("storage").glob;
const yaml = @import("yaml.zig");
const Allocator = std.mem.Allocator;

const markdown_pieces = [_][]const u8{ "\n", "\n", "\n\n", " ", "    ", "\t", "> ", "- ", "1. ", "# ", " #", "```", "~~~", "---", "===", "*", "**", "_", "`", "``", "[", "]", "](", ")", "(", "![", "[a]: /u", "<", ">", "<http://a.b>", "<div>", "<!--", "-->", "<b c='d'>", "&amp;", "&", "&#x", "\\", "a", "é", "€", "\u{a0}", "\"", "'", ":", "\x00", "\r", "=", "-" };
const yaml_pieces = [_][]const u8{ "\n", "\n", "\n", " ", "  ", "\t", "a", "b", "a: ", "b: ", "- ", ": ", ":", "[", "]", "{", "}", ",", "\"", "'", "|", ">", "+", "-", "2", "#", " # x", "&a", "*a", "!t", "\\", "\\x41", "\\n", "é", "1.5", "0x1f", "true", "~", "<<: ", "?", "%", "\r\n" };
const glob_pieces = [_][]const u8{ "*", "**", "/", "?", "[", "]", "a", "b", "-", "!", "\\", "é" };

fn build(gpa: Allocator, random: std.Random, pieces: []const []const u8, max: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    const repeated = random.uintLessThan(u8, 8) == 0;
    var piece = pieces[random.uintLessThan(usize, pieces.len)];
    const other = pieces[random.uintLessThan(usize, pieces.len)];
    for (0..random.uintLessThan(usize, if (repeated) max * 20 else max)) |i| {
        if (!repeated) piece = pieces[random.uintLessThan(usize, pieces.len)];
        try out.appendSlice(gpa, if (repeated and i % 2 == 1) other else piece);
    }
    return out.toOwnedSlice(gpa);
}

pub fn round(gpa: Allocator, random: std.Random) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const document = try build(gpa, random, &markdown_pieces, 100);
    defer gpa.free(document);
    const lines = std.mem.count(u8, document, "\n") + std.mem.count(u8, document, "\r") + 1;
    const parsed = try block.parse(arena, document, 1);
    inline for (.{ parsed.headings, parsed.links, parsed.code }) |list| for (list) |element| {
        if (element.line == 0 or element.line > lines) return error.WrongLine;
        if (!std.unicode.utf8ValidateSlice(if (@hasField(@TypeOf(element), "code")) element.code else element.text)) return error.NotUtf8;
    };

    const front = try build(gpa, random, &yaml_pieces, 40);
    defer gpa.free(front);
    switch (try yaml.toJson(arena, front)) {
        .fault => {},
        // Whatever comes out must be JSON
        .json => |json| {
            var nodes: std.ArrayList(textfile.parse.Node) = .empty;
            defer nodes.deinit(gpa);
            textfile.parse.parse(gpa, arena, &nodes, json) catch |err| if (err != error.DuplicateKey) return err;
        },
    }

    const pattern = try build(gpa, random, &glob_pieces, 20);
    defer gpa.free(pattern);
    const key = try build(gpa, random, glob_pieces[2..], 20);
    defer gpa.free(key);
    if (glob.matches(pattern, key) and !std.mem.startsWith(u8, key, glob.prefix(pattern))) return error.WrongPrefix;
}

test "random input" {
    var prng: std.Random.DefaultPrng = .init(10);
    for (0..300) |_| try round(std.testing.allocator, prng.random());
}

fn seedRounds(seed: u64) !void {
    var debug: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var prng: std.Random.DefaultPrng = .init(seed);
    for (0..50) |_| try round(debug.allocator(), prng.random());
    if (debug.deinit() == .leak) return error.Leak;
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const seconds = if (args.len > 1) try std.fmt.parseInt(u64, args[1], 10) else 60;
    const first: u64 = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else @truncate(@as(u96, @bitCast(std.Io.Clock.real.now(init.io).nanoseconds)));
    const threads = try init.arena.allocator().alloc(std.Thread, @max(1, try std.Thread.getCpuCount() / 2));
    var rounds: std.atomic.Value(u64) = .init(0);
    std.debug.print("fuzzing for {d} s, {d} workers, seed {d}\n", .{ seconds, threads.len, first });
    for (threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, work, .{ init.io, first +% i * 1_000_000_007, seconds, &rounds });
    for (threads) |thread| thread.join();
    std.debug.print("{d} rounds, no failure\n", .{rounds.load(.monotonic)});
}

fn work(io: std.Io, first: u64, seconds: u64, rounds: *std.atomic.Value(u64)) void {
    const start = std.Io.Clock.awake.now(io);
    var seed = first;
    while (start.untilNow(io, .awake).toSeconds() < seconds) : (seed +%= 1) {
        current_seed = seed;
        seedRounds(seed) catch |err| std.debug.panic("seed {d}: {t}", .{ seed, err });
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
