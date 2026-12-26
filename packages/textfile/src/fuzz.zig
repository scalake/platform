//! Makes broken CSV and JSON files and reads each twice, cut in two ways. Both
//! must give the same rows and rejects, every byte must be accounted for, and
//! nothing may crash or leak. Run with: zig build fuzz -- SECONDS [SEED]

const std = @import("std");
const columnar = @import("columnar");
const csv = @import("csv.zig");
const json = @import("json.zig");
const memory = @import("storage").memory;
const Allocator = std.mem.Allocator;

/// Rows, rejects and errors as text
fn digest(gpa: Allocator, out: *std.Io.Writer, reader: anytype, max_rows: usize) !void {
    for (reader.columns) |column| try out.print("{s} {t}\n", .{ column.name, column.type });
    while (true) {
        const batch = reader.next(max_rows) catch |err| {
            if (err != error.TooManyRejects) return err;
            const last = reader.rejects.list.getLast();
            return out.print("{t} at {d}\n", .{ err, last.offset });
        } orelse return;
        defer batch.release();
        for (reader.rejects.list.items) |r| {
            try out.print("reject {d} {d} {d} {?d} {t} {x}\n", .{ r.line, r.offset, r.length, r.column, r.reason, r.text });
        }
        var writer: @import("write.zig").Json = .{ .gpa = gpa, .out = out };
        try writer.write(batch);
    }
}

fn read(gpa: Allocator, bytes: []const u8, is_csv: bool, options: anytype, chunk: usize, max_rows: usize) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const object = memory.object(&bytes);
    if (is_csv) {
        var o: csv.Options = options[0];
        o.chunk = chunk;
        if (csv.Reader.open(gpa, object, o)) |opened| {
            var reader = opened;
            defer reader.deinit();
            try digest(gpa, &out.writer, &reader, max_rows);
        } else |err| try out.writer.print("{t}\n", .{err});
    } else {
        var o: json.Options = options[1];
        o.chunk = chunk;
        if (json.Reader.open(gpa, object, o)) |opened| {
            var reader = opened;
            defer reader.deinit();
            try digest(gpa, &out.writer, &reader, max_rows);
        } else |err| try out.writer.print("{t}\n", .{err});
    }
    return out.toOwnedSlice();
}

const csv_pieces = [_][]const u8{ ",", ",", ",", "\n", "\n", "\r\n", "\r", "\"", "\"", "\"\"", "\\", "\\\"", "a", "1", "2.5", "true", "2024-01-01", " ", "\xff", "é", "\x00", "some longer text that goes on over sixty-four bytes, to and fro" };
const json_pieces = [_][]const u8{ "{", "}", "[", "]", ",", ":", "\"", "\"a\"", "\"b\":", "\n", "\\", "\\u00e9", "\\ud83d\\ude00", "null", "true", "1", "-2.5e3", "\"2024-01-01\"", " ", "\xff", "é", "\x01", "{\"a\":1,\"b\":[1,2]}\n", "{\"a\":2,\"b\":[]}\n", "{\"a\":3,\"c\":{\"d\":\"some longer text\"}}\n" };

pub fn round(gpa: Allocator, random: std.Random) !void {
    const is_csv = random.boolean();
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    const pieces: []const []const u8 = if (is_csv) &csv_pieces else &json_pieces;
    if (is_csv and random.boolean()) try source.appendSlice(gpa, "x,y\n");
    for (0..random.uintLessThan(usize, 120)) |_| {
        // Whole rows now and then, so that not everything is broken
        if (is_csv and random.uintLessThan(u8, 4) == 0) try source.appendSlice(gpa, "1,\"x\"\n");
        try source.appendSlice(gpa, pieces[random.uintLessThan(usize, pieces.len)]);
    }
    const max_record: usize = if (random.boolean()) 1 << 20 else random.intRangeAtMost(usize, 1, 100);
    const sample = random.uintLessThan(usize, 20);
    const max_rejects: u64 = if (random.uintLessThan(u8, 4) == 0) random.uintLessThan(u64, 4) else 1 << 40;
    const two = [_]columnar.Field{ .{ .name = "a", .type = .int32 }, .{ .name = "b", .type = .string } };
    const columns: ?[]const columnar.Field = if (random.uintLessThan(u8, 3) == 0) &two else null;
    const options = .{
        csv.Options{
            .header = random.boolean() and columns == null,
            .quote = if (random.uintLessThan(u8, 8) == 0) null else '"',
            .escape = if (random.uintLessThan(u8, 4) == 0) '\\' else '"',
            .columns = columns,
            .sample_rows = sample,
            .max_rejects = max_rejects,
            .max_record = max_record,
        },
        json.Options{ .columns = columns, .sample_rows = sample, .max_rejects = max_rejects, .max_record = max_record, .unknown_keys = if (random.boolean()) .ignore else .reject },
    };
    const max_rows = random.intRangeAtMost(usize, 1, 50);
    const whole = try read(gpa, source.items, is_csv, options, 1 << 20, max_rows);
    defer gpa.free(whole);
    const cut = try read(gpa, source.items, is_csv, options, random.intRangeAtMost(usize, 1, 70), max_rows);
    defer gpa.free(cut);
    if (!std.mem.eql(u8, whole, cut)) {
        std.debug.print("source: {f}\nwhole:\n{s}\ncut:\n{s}\n", .{ std.zig.fmtString(source.items), whole, cut });
        return error.CutsDiffer;
    }
}

test "the cut makes no difference" {
    var prng: std.Random.DefaultPrng = .init(9);
    for (0..500) |_| try round(std.testing.allocator, prng.random());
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
    std.debug.print("{d} broken files, no failure\n", .{rounds.load(.monotonic)});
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
