//! The files in golden/ hold what we said when they were last read by a person.
//! `python tests/interop.py --record` writes them again.

const std = @import("std");
const sql = @import("sql");
const plan = @import("root.zig");
const testing = std.testing;

const Fixture = struct {
    arena: std.heap.ArenaAllocator,
    memory: plan.Memory,

    fn init(script: []const u8) !Fixture {
        var f: Fixture = .{ .arena = .init(testing.allocator), .memory = .init(testing.allocator) };
        errdefer f.memory.deinit();
        try f.memory.run(script);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.memory.deinit();
        f.arena.deinit();
    }

    /// The plan, or the message
    fn say(f: *Fixture, source: []const u8) ![]const u8 {
        const arena = f.arena.allocator();
        const parsed = try sql.parse(arena, source);
        try testing.expectEqual(0, parsed.errors.len);
        var out: std.Io.Writer.Allocating = .init(arena);
        switch (try plan.bind(arena, f.memory.catalog(), parsed.statements[0].kind.query, .{})) {
            .plan => |p| try plan.explain(&out.writer, p),
            .fault => |e| try e.write(source, &out.writer),
        }
        return std.mem.trim(u8, out.written(), "\n");
    }

    fn golden(f: *Fixture, text: []const u8, starts: []const u8) !usize {
        var count: usize = 0;
        var sections = std.mem.splitSequence(u8, std.mem.trim(u8, text, "\n"), starts);
        while (sections.next()) |section| {
            if (std.mem.trim(u8, section, "\n").len == 0) continue;
            const split = std.mem.indexOf(u8, section, "\n----\n") orelse return error.TestUnexpectedResult;
            // The number of a query is on the first line
            const from = if (starts[starts.len - 1] == 'Q') std.mem.indexOfScalar(u8, section, '\n').? + 1 else 0;
            const source = std.mem.trim(u8, section[from..split], "\n");
            try testing.expectEqualStrings(std.mem.trim(u8, section[split + 6 ..], "\n"), try f.say(source));
            count += 1;
        }
        return count;
    }
};

test "the plans of TPC-H" {
    var f: Fixture = try .init(@embedFile("golden/schema.sql"));
    defer f.deinit();
    try testing.expectEqual(22, try f.golden(@embedFile("golden/tpch.txt"), "-- Q"));
}

test "every class of mistake" {
    var f: Fixture = try .init(@embedFile("golden/schema.sql"));
    defer f.deinit();
    try testing.expect(try f.golden(@embedFile("golden/errors.txt"), "\n\n") > 60);
}

test "more plans" {
    var f: Fixture = try .init("create table t (a int not null, b varchar, c decimal(9,2)); create table u (a int, d date)");
    defer f.deinit();
    const text = @embedFile("golden/plans.txt");
    try testing.expect(try f.golden(text, "\n\n") > 10);
}

test "no memory at any point" {
    var f: Fixture = try .init("create table t (a int not null, b varchar, c decimal(9,2)); create table u (a int, d date)");
    defer f.deinit();
    const arena = f.arena.allocator();
    const source = "with x as (select a, sum(c) s from t group by a) select x.a, rank() over (order by s) r from x where exists (select 1 from u where u.a = x.a) order by r limit 3";
    const parsed = try sql.parse(arena, source);
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: std.mem.Allocator, catalog: plan.Catalog, query: *const sql.ast.Query) !void {
            var inner: std.heap.ArenaAllocator = .init(gpa);
            defer inner.deinit();
            const result = try plan.bind(inner.allocator(), catalog, query, .{});
            try testing.expect(result == .plan);
        }
    }.run, .{ f.memory.catalog(), parsed.statements[0].kind.query });
}
