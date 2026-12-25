//! Runs every row of casts.tsv, recorded from DuckDB. Where Scalake answers
//! differently on purpose, differences.tsv says why.

const std = @import("std");
const types = @import("types");
const DataType = types.DataType;
const Value = types.Value;

const recorded = @embedFile("casts.tsv");
const differences = @embedFile("differences.tsv");

const names = std.StaticStringMap(DataType).initComptime(.{
    .{ "BOOLEAN", DataType.boolean },
    .{ "TINYINT", DataType.int8 },
    .{ "SMALLINT", DataType.int16 },
    .{ "INTEGER", DataType.int32 },
    .{ "BIGINT", DataType.int64 },
    .{ "UTINYINT", DataType.uint8 },
    .{ "USMALLINT", DataType.uint16 },
    .{ "UINTEGER", DataType.uint32 },
    .{ "UBIGINT", DataType.uint64 },
    .{ "FLOAT", DataType.float32 },
    .{ "DOUBLE", DataType.float64 },
    .{ "DECIMAL(4,1)", DataType{ .decimal = .{ .precision = 4, .scale = 1 } } },
    .{ "DECIMAL(10,2)", DataType{ .decimal = .{ .precision = 10, .scale = 2 } } },
    .{ "DECIMAL(38,0)", DataType{ .decimal = .{ .precision = 38, .scale = 0 } } },
    .{ "VARCHAR", DataType.string },
    .{ "BLOB", DataType.binary },
    .{ "DATE", DataType.date },
    .{ "TIME", DataType.time },
    .{ "TIMESTAMP", DataType.timestamp },
    .{ "TIMESTAMP WITH TIME ZONE", DataType.timestamp_tz },
    .{ "INTERVAL", DataType.interval },
});

const Row = struct {
    from: []const u8,
    to: []const u8,
    input: []const u8,
    result: []const u8,
    reason: []const u8,

    fn parse(line: []const u8) Row {
        var parts = std.mem.splitScalar(u8, line, '\t');
        return .{
            .from = parts.next().?,
            .to = parts.next().?,
            .input = parts.next().?,
            .result = parts.next().?,
            .reason = parts.rest(),
        };
    }
};

const Rows = struct {
    lines: std.mem.SplitIterator(u8, .scalar),

    fn of(file: []const u8) Rows {
        return .{ .lines = std.mem.splitScalar(u8, file, '\n') };
    }
    fn next(self: *Rows) ?Row {
        while (self.lines.next()) |line| if (line.len > 0 and line[0] != '#') return .parse(line);
        return null;
    }
};

fn describe(arena: std.mem.Allocator, result: types.CastError!Value, t: DataType, zone: types.Zone) ![]const u8 {
    const value = result catch |err| return switch (err) {
        error.NotCastable => "!unsupported",
        error.OutOfRange, error.InvalidText => "!error",
        else => err,
    };
    return (try types.cast(arena, value, t, .string, zone)).bytes;
}

test "every recorded cast, alone and inside a list, a struct and a map" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zone = types.Zone.find("America/New_York").?;

    var expected_differences: std.StringHashMapUnmanaged(Row) = .empty;
    var listed: Rows = .of(differences);
    while (listed.next()) |row| {
        try std.testing.expect(row.reason.len > 0);
        const key = try std.mem.join(arena, "\t", &.{ row.from, row.to, row.input });
        try expected_differences.put(arena, key, row);
    }

    var wrong: usize = 0;
    var total: usize = 0;
    var rows: Rows = .of(recorded);
    while (rows.next()) |row| {
        total += 1;
        const from = names.get(row.from).?;
        const to = names.get(row.to).?;
        const source = try types.cast(arena, .{ .bytes = row.input }, .string, from, zone);
        const result = types.cast(arena, source, from, to, zone);
        const actual = try describe(arena, result, to, zone);

        const key = try std.mem.join(arena, "\t", &.{ row.from, row.to, row.input });
        const expected = if (expected_differences.fetchRemove(key)) |difference| blk: {
            if (std.mem.eql(u8, difference.value.result, row.result)) {
                std.debug.print("listed as a difference but equal: {s}\n", .{key});
                wrong += 1;
            }
            break :blk difference.value.result;
        } else row.result;
        if (!std.mem.eql(u8, expected, actual)) {
            std.debug.print("{s}\t{s}\t{s}\t{s}\t(DuckDB {s})\n", .{ row.from, row.to, row.input, actual, row.result });
            wrong += 1;
        }
        try expectNested(arena, source, result, from, to, zone);
    }
    var unused = expected_differences.keyIterator();
    while (unused.next()) |key| {
        std.debug.print("difference without a recorded cast: {s}\n", .{key.*});
        wrong += 1;
    }
    try std.testing.expect(total > 5000);
    try std.testing.expectEqual(0, wrong);
}

fn expectNested(arena: std.mem.Allocator, source: Value, result: types.CastError!Value, from: DataType, to: DataType, zone: types.Zone) !void {
    const items: Value = .{ .items = &.{ source, .null } };
    const list = types.cast(arena, items, .{ .list = &.{ .element = from } }, .{ .list = &.{ .element = to } }, zone);
    const fields = types.cast(
        arena,
        items,
        .{ .@"struct" = &.{ .{ .name = "a", .type = from }, .{ .name = "b", .type = from } } },
        .{ .@"struct" = &.{ .{ .name = "a", .type = to }, .{ .name = "b", .type = to } } },
        zone,
    );
    const map = types.cast(
        arena,
        .{ .entries = &.{.{ .key = source, .value = source }} },
        .{ .map = &.{ .key = from, .value = from } },
        .{ .map = &.{ .key = to, .value = to } },
        zone,
    );
    const value = result catch |err| {
        try std.testing.expectError(err, list);
        try std.testing.expectError(err, fields);
        try std.testing.expectError(err, map);
        return;
    };
    for ([_]Value{ try list, try fields }) |nested| {
        try std.testing.expect(nested.items[0].eql(value));
        try std.testing.expect(nested.items[1] == .null);
    }
    const entry = (try map).entries[0];
    try std.testing.expect(entry.key.eql(value) and entry.value.eql(value));
}

test "nested types cast only to the same shape" {
    const one: DataType = .{ .@"struct" = &.{.{ .name = "a", .type = .int32 }} };
    const other: DataType = .{ .@"struct" = &.{.{ .name = "b", .type = .int32 }} };
    const two: DataType = .{ .@"struct" = &.{ .{ .name = "a", .type = .int32 }, .{ .name = "b", .type = .int32 } } };
    const list: DataType = .{ .list = &.{ .element = .int32 } };
    const map: DataType = .{ .map = &.{ .key = .int32, .value = .int32 } };
    const nested = [_]DataType{ list, one, map };
    for (nested, 0..) |a, i| {
        for (nested, 0..) |b, j| try std.testing.expectEqual(i == j, types.castable(a, b));
        for (names.values()) |scalar| {
            try std.testing.expect(!types.castable(a, scalar));
            try std.testing.expect(!types.castable(scalar, a));
        }
    }
    try std.testing.expect(!types.castable(one, other));
    try std.testing.expect(!types.castable(one, two));
    try std.testing.expect(!types.castable(list, .{ .list = &.{ .element = .date } }));
}

test "a null is refused where the target allows none" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.UnexpectedNull, types.cast(
        arena.allocator(),
        .{ .items = &.{.null} },
        .{ .list = &.{ .element = .int32 } },
        .{ .list = &.{ .element = .int64, .nullable = false } },
        .utc,
    ));
}

test "keys that become equal are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const entries: Value = .{ .entries = &.{
        .{ .key = .{ .float = 1.1 }, .value = .null },
        .{ .key = .{ .float = 1.2 }, .value = .null },
    } };
    try std.testing.expectError(error.DuplicateKey, types.cast(
        arena.allocator(),
        entries,
        .{ .map = &.{ .key = .float64, .value = .string } },
        .{ .map = &.{ .key = .int32, .value = .string } },
        .utc,
    ));
}
