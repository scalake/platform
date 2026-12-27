const std = @import("std");
const types = @import("types");
const sql = @import("sql");
const plan = @import("plan");
const columnar = @import("columnar");
const dates = @import("dates.zig");
const eval = @import("eval.zig");
const testing = std.testing;

/// Computes `SELECT expression` and gives its text, or the message.
fn say(arena: std.mem.Allocator, expression: []const u8) ![]const u8 {
    var memory: plan.Memory = .init(arena);
    const source = try std.fmt.allocPrint(arena, "select {s}", .{expression});
    const parsed = try sql.parse(arena, source);
    if (parsed.errors.len > 0) return std.mem.concat(arena, u8, &.{ "!", parsed.errors[0].message });
    const p = switch (try plan.bind(arena, memory.catalog(), parsed.statements[0].kind.query, .{})) {
        .plan => |p| p,
        .fault => |f| return std.mem.concat(arena, u8, &.{ "!", f.message }),
    };
    const e = p.root.project.items[0].expr;
    var ev: eval.Evaluator = .{ .arena = arena, .now = 1_700_000_000_000_000 };
    var input: eval.Input = .{ .ids = &.{}, .columns = &.{}, .length = 3 };
    const out = ev.evaluate(e, &input) catch |err| switch (err) {
        error.Failed => return std.mem.concat(arena, u8, &.{ "!", ev.fault.?.message }),
        else => |x| return x,
    };
    const value = try out.get(arena, 2);
    var text: std.Io.Writer.Allocating = .init(arena);
    try show(arena, &text.writer, value, e.type, false);
    return text.written();
}

/// Writes values the way DuckDB does.
fn show(arena: std.mem.Allocator, w: *std.Io.Writer, value: types.Value, t: types.DataType, nested: bool) !void {
    if (value == .null) return w.writeAll("NULL");
    switch (t) {
        .list => |l| {
            for (value.items, 0..) |v, i| {
                try w.writeAll(if (i == 0) "[" else ", ");
                try show(arena, w, v, l.element, true);
            }
            try w.writeAll(if (value.items.len == 0) "[]" else "]");
        },
        .string => try w.print("{s}{s}{0s}", .{ if (nested and value.bytes.len == 0) "'" else "", value.bytes }),
        else => try w.writeAll((try types.cast(arena, value, t, .string, .utc)).bytes),
    }
}

test "values" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const cases = @embedFile("values.tsv");
    var lines = std.mem.tokenizeScalar(u8, cases, '\n');
    var count: usize = 0;
    var bad: usize = 0;
    while (lines.next()) |line| {
        if (line[0] == '#') continue;
        _ = arena_state.reset(.retain_capacity);
        // An expression, its value and maybe why it differs from DuckDB
        var parts = std.mem.splitScalar(u8, line, '\t');
        const expression = parts.next().?;
        const expected = parts.next().?;
        const got = try say(arena_state.allocator(), expression);
        count += 1;
        if (std.mem.eql(u8, got, expected)) continue;
        std.debug.print("{s} | {s} | {s}\n", .{ expression, expected, got });
        bad += 1;
    }
    try testing.expect(count > 100);
    try testing.expectEqual(0, bad);
}

test "an hour that comes twice" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zone = types.Zone.find("Europe/Zurich").?;
    // 2024-10-27 02:15, first in summer time and then an hour later again
    const first: i64 = (1_729_987_200 + 900) * std.time.us_per_s;
    const hour = std.time.us_per_hour;
    for ([_]i64{ first, first + hour }) |at| {
        var ev: eval.Evaluator = .{ .arena = arena, .zone = zone };
        ev.types = .{ .first = .string, .last = .timestamp_tz, .result = .timestamp_tz };
        try testing.expectEqual(at - 15 * std.time.us_per_min, try dates.truncate(&ev, "hour", at));
        try testing.expectEqual(@divExact(at - first, hour), try dates.difference(&ev, "hour", first, at));
        // The day has 25 hours
        try testing.expectEqual(1_729_980_000 * std.time.us_per_s, try dates.truncate(&ev, "day", at));
    }
}

test "days and hours in a zone" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const zone = types.Zone.find("Europe/Zurich").?;
    // 2024-10-26 02:15, and the same time a day later, which happens twice
    const start: i64 = (1_729_900_800 + 900) * std.time.us_per_s;
    const hour = std.time.us_per_hour;
    for ([_]struct { i64, i64, types.Interval }{
        .{ start, start + 24 * hour, .{ .days = 1 } },
        // From winter time it is the second one
        .{ start + 49 * hour, start + 25 * hour, .{ .days = -1 } },
        // The hour goes last, unless something is below zero
        .{ start + 24 * hour, start + 50 * hour, .{ .days = 1, .micros = hour } },
        .{ start + 25 * hour, start + 49 * hour, .{ .days = 1, .micros = -hour } },
        .{ start + 24 * hour, start, .{ .days = -1, .micros = hour } },
    }) |case| {
        var ev: eval.Evaluator = .{ .arena = arena_state.allocator(), .zone = zone };
        try testing.expectEqual(case[1], try dates.addInstant(&ev, case[0], case[2]));
    }
}

test "conditions protect what comes after them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var memory: plan.Memory = .init(arena);
    try memory.run("create table t (x integer)");
    var b: columnar.ValueBuilder = try .init(arena, .int32);
    for ([_]?i32{ 0, 5, null, -2 }) |x| try b.append(if (x) |v| .{ .int = v } else .null);
    const column = try b.finish();
    const cases = .{
        .{ "x <> 0 and 10 // x > 1", [_]?bool{ false, true, null, false } },
        .{ "x = 0 or 10 // x > 1", [_]?bool{ true, true, null, false } },
        .{ "case when x = 0 then null else 10 // x > 1 end", [_]?bool{ null, true, null, false } },
        .{ "coalesce(nullif(x, 0), 1) = 1 or 10 // x > 1", [_]?bool{ true, true, true, false } },
    };
    inline for (cases) |case| {
        const parsed = try sql.parse(arena, "select " ++ case[0] ++ " from t");
        const p = (try plan.bind(arena, memory.catalog(), parsed.statements[0].kind.query, .{})).plan;
        var ev: eval.Evaluator = .{ .arena = arena };
        const id = p.root.project.input.scan.columns[0].id;
        var input: eval.Input = .{ .ids = &.{id}, .columns = &.{column}, .length = 4 };
        const out = try ev.evaluate(p.root.project.items[0].expr, &input);
        for (case[1], 0..) |expected, i| try testing.expectEqual(expected, if (out.isNull(i)) null else out.value(.boolean, i));
    }
}
