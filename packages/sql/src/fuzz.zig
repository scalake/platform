//! Parses random SQL. Nothing may crash or leak, and what is printed must
//! parse to the same again. Run with: zig build fuzz -- SECONDS [SEED]

const std = @import("std");
const parser = @import("parser.zig");
const print = @import("print.zig");
const Allocator = std.mem.Allocator;

// zig fmt: off
const pieces = [_][]const u8{
    "select", "from", "where", "group by", "having", "order by", "limit", "offset", "union", "all", "intersect", "except", "with", "recursive", "as", "values",
    "join", "left", "cross", "natural", "on", "using", "lateral", "distinct", "case", "when", "then", "else", "end", "and", "or", "not", "is", "null", "true",
    "between", "in", "like", "ilike", "similar to", "escape", "exists", "any", "cast", "try_cast", "interval", "extract", "substring", "trim", "position", "for", "leading",
    "date", "timestamp", "time", "zone", "at", "collate", "array", "row", "map", "struct", "lambda", "over", "partition by", "rows", "range", "unbounded", "preceding", "current row", "following",
    "filter", "within group", "ignore nulls", "nulls first", "desc", "grouping sets", "rollup", "cube", "window", "qualify", "exclude", "replace", "rename", "fetch first", "only",
    "create table", "create view", "create schema", "if not exists", "drop table", "alter table", "add column", "rename column", "to", "type", "set", "default", "not null", "primary key", "references", "check", "constraint",
    "insert into", "overwrite", "update", "delete from", "merge into", "matched", "do nothing", "truncate", "optimize", "expire snapshots", "older than", "retain last", "explain", "analyze", "partitioned by", "comment",
    "a", "b", "t", "u", "f", "int", "varchar", "\"q q\"", "`b`", "é", "1", "2.5", "1e3", "0x1F", "'x'", "'it''s'", "E'\\n'", "$$d$$", "x'0f'", "?", "$1", "day", "'1 day'",
    "(", ")", "(", ")", "(", ")", "[", "]", "{", "}", ",", ",", ",", ";", ".", ":", "::", "=>", "=", "<>", "<", ">=", "+", "-", "*", "*", "/", "//", "%", "^", "**", "||", "|", "&", "<<", "~", "!~", "->", "->>",
    "-- c\n", "/* c */", "/*", "'", "\"", "#", "\\", "\x00", "\n",
};

/// Close to what is right, so that more than the first words are read.
const templates = [_][]const u8{
    "select a, b + 1 as c from t join u on t.a = u.a where a in (1, 2) and not b group by a, b having count(*) > 1 order by a desc limit 5",
    "with x(a) as (select 1), y as (select 2 union all select 3) select x.*, y.a::int from x, y where exists (select 1 from z)",
    "select sum(a) filter (where b) over (partition by c order by d rows between 1 preceding and current row), case a when 1 then 2 else 3 end from (values (1, 'a')) as t(a, b)",
    "select extract(year from a), substring(a from 1 for 2), trim(leading 'x' from a), interval '1' day, cast(a as decimal(10, 2)), a[1:2], {'a': 1}, map {1: 2}, [1, 2] from t",
    "create table if not exists s.t (a int not null default 1, b struct(x int, y varchar[]) unique, primary key (a), check (a > 0)) using iceberg partitioned by (a) comment 'c'",
    "merge into t as x using (select 1 as a) as u on x.a = u.a when matched and u.b then update set a = 1 when not matched then insert (a) values (1)",
    "insert into t (a, b) select 1, 2; update t set a = 1 from u where t.a = u.a; delete from t using u where true; alter table t alter column a set data type int",
    "select * exclude (a) replace (1 as b) from t left join (u cross join v) using (a) group by grouping sets ((a), rollup (b), ()) qualify row_number() over w = 1",
};
// zig fmt: on

fn build(gpa: Allocator, random: std.Random) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    if (random.boolean()) {
        // One of those, with some words lost, doubled or changed
        const rate = random.intRangeAtMost(u32, 5, 60);
        var words = std.mem.tokenizeAny(u8, templates[random.uintLessThan(usize, templates.len)], " ");
        while (words.next()) |word| {
            const change = random.uintLessThan(u32, rate);
            if (change == 0) continue;
            if (change <= 2) try out.appendSlice(gpa, pieces[random.uintLessThan(usize, pieces.len)]);
            try out.append(gpa, ' ');
            if (change != 1) try out.appendSlice(gpa, word);
            try out.append(gpa, ' ');
        }
        return out.toOwnedSlice(gpa);
    }
    const repeated = random.uintLessThan(u8, 10) == 0;
    var piece = pieces[random.uintLessThan(usize, pieces.len)];
    const other = pieces[random.uintLessThan(usize, pieces.len)];
    if (random.boolean()) try out.appendSlice(gpa, "select ");
    for (0..random.uintLessThan(usize, if (repeated) 3000 else 40)) |i| {
        if (!repeated) piece = pieces[random.uintLessThan(usize, pieces.len)];
        try out.appendSlice(gpa, if (repeated and i % 2 == 1) other else piece);
        if (random.uintLessThan(u8, 5) > 0) try out.append(gpa, ' ');
    }
    return out.toOwnedSlice(gpa);
}

fn printAll(arena: Allocator, result: parser.Result) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    for (result.statements) |s| {
        try print.statement(&out.writer, s);
        try out.writer.writeAll(";\n");
    }
    return out.written();
}

pub fn round(gpa: Allocator, random: std.Random) !void {
    const source = try build(gpa, random);
    defer gpa.free(source);
    try checkSource(gpa, source);
}

pub fn checkSource(gpa: Allocator, source: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try parser.parse(arena, source);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    if (result.errors.len > parser.max_errors) return error.TooManyErrors;
    for (result.errors) |e| {
        if (e.span.start > e.span.end or e.span.end > source.len) return error.WrongPlace;
        try e.write(source, &discard.writer);
    }
    const first = try printAll(arena, result);
    const again = try parser.parse(arena, first);
    if (again.errors.len > 0) {
        // The parentheses may cross the limit
        if (std.mem.startsWith(u8, again.errors[0].message, "this is nested")) return;
        std.debug.print("{s}\nprinted as {s}\n{s}\n", .{ source, first, again.errors[0].message });
        return error.NotSql;
    }
    if (again.statements.len != result.statements.len or !std.mem.eql(u8, first, try printAll(arena, again))) {
        std.debug.print("{s}\nprinted as {s}\nthen as {s}\n", .{ source, first, try printAll(arena, again) });
        return error.NotTheSame;
    }
}

test "random input" {
    var prng: std.Random.DefaultPrng = .init(11);
    for (0..500) |_| try round(std.testing.allocator, prng.random());
}

fn seedRounds(seed: u64) !void {
    var debug: std.heap.DebugAllocator(.{ .thread_safe = false }) = .init;
    var prng: std.Random.DefaultPrng = .init(seed);
    for (0..200) |_| try round(debug.allocator(), prng.random());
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
        _ = rounds.fetchAdd(200, .monotonic);
    }
}

threadlocal var current_seed: u64 = 0;
pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, address: ?usize) noreturn {
        std.debug.print("while fuzzing with seed {d}\n", .{current_seed});
        std.debug.defaultPanic(message, address);
    }
}.panic);
