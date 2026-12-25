//! What tests/interop.py calls. Errors come back as their names.

const std = @import("std");
const columnar = @import("columnar");
const types = @import("types");
const DataType = types.DataType;
const Value = types.Value;
const c = columnar.c_data;

/// Counts what is still allocated, so the script can prove nothing leaked.
const Counting = struct {
    live: std.atomic.Value(usize) = .init(0),

    const vtable: std.mem.Allocator.VTable = .{ .alloc = alloc, .resize = resize, .remap = remap, .free = free };
    const backing = std.heap.smp_allocator;

    fn of(context: *anyopaque) *Counting {
        return @ptrCast(@alignCast(context));
    }
    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const result = backing.rawAlloc(len, alignment, ra) orelse return null;
        _ = of(context).live.fetchAdd(len, .monotonic);
        return result;
    }
    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }
    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }
    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        _ = of(context).live.fetchSub(memory.len, .monotonic);
        backing.rawFree(memory, alignment, ra);
    }
};

var counting: Counting = .{};
const gpa: std.mem.Allocator = .{ .ptr = &counting, .vtable = &Counting.vtable };

export fn live_bytes() usize {
    return counting.live.load(.monotonic);
}

/// Imports a batch and exports it again.
export fn round_trip(in_schema: *c.ArrowSchema, in: *c.ArrowArray, out_schema: *c.ArrowSchema, out: *c.ArrowArray) ?[*:0]const u8 {
    const batch = c.importBatch(gpa, in_schema, in) catch |err| return @errorName(err);
    defer batch.release();
    c.exportBatch(batch, out_schema, out) catch |err| return @errorName(err);
    return null;
}

/// Builds a batch with one column per type. The script computes the same values
/// by the same rule. Every `null_every`th row is null, none when it is 0.
export fn build(rows: usize, null_every: usize, out_schema: *c.ArrowSchema, out: *c.ArrowArray) ?[*:0]const u8 {
    buildBatch(rows, null_every, out_schema, out) catch |err| return @errorName(err);
    return null;
}

const element: DataType = .int32;
const all_types = [_]struct { [:0]const u8, DataType }{
    .{ "boolean", .boolean },
    .{ "int8", .int8 },
    .{ "int16", .int16 },
    .{ "int32", .int32 },
    .{ "int64", .int64 },
    .{ "uint8", .uint8 },
    .{ "uint16", .uint16 },
    .{ "uint32", .uint32 },
    .{ "uint64", .uint64 },
    .{ "float32", .float32 },
    .{ "float64", .float64 },
    .{ "string", .string },
    .{ "binary", .binary },
    .{ "decimal", .{ .decimal = .{ .precision = 38, .scale = 3 } } },
    .{ "date", .date },
    .{ "time", .time },
    .{ "timestamp", .timestamp },
    .{ "timestamp_tz", .timestamp_tz },
    .{ "interval", .interval },
    .{ "list", .{ .list = &.{ .element = element } } },
    .{ "struct", .{ .@"struct" = &.{ .{ .name = "a", .type = element, .nullable = false }, .{ .name = "b", .type = .string } } } },
    .{ "map", .{ .map = &.{ .key = .string, .value = .{ .list = &.{ .element = element } } } } },
};

fn buildBatch(rows: usize, null_every: usize, out_schema: *c.ArrowSchema, out: *c.ArrowArray) !void {
    const batch = try columnar.Batch.create(gpa);
    defer batch.release();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var fields: [all_types.len]columnar.Field = undefined;
    var columns: [all_types.len]columnar.Array = undefined;
    for (all_types, &fields, &columns) |entry, *field, *column| {
        const name, const t = entry;
        field.* = .{ .name = name, .type = t };
        var builder: columnar.ValueBuilder = try .init(batch.allocator(), t);
        for (0..rows) |row| {
            const is_null = null_every != 0 and row % null_every == 0;
            try builder.append(if (is_null) .null else try valueAt(scratch.allocator(), t, row));
        }
        column.* = try builder.finish();
    }
    try batch.finish(&fields, &columns, rows);
    try c.exportBatch(batch, out_schema, out);
}

fn valueAt(arena: std.mem.Allocator, t: DataType, row: usize) !Value {
    const n: i64 = @intCast(row);
    return switch (t) {
        .boolean => .{ .boolean = row % 3 == 0 },
        .float32, .float64 => .{ .float = @as(f64, @floatFromInt(row)) / 4 },
        .string => .{ .bytes = try std.fmt.allocPrint(arena, "né {d}{s}", .{ row, ("x" ** 40)[0 .. row % 40] }) },
        .binary => blk: {
            const bytes = try arena.alloc(u8, row % 64);
            @memset(bytes, @truncate(row));
            break :blk .{ .bytes = bytes };
        },
        .decimal => .{ .int = @as(i128, n) * -(std.math.pow(i128, 10, 30) + 7) },
        .date => .{ .date = @intCast(n * 5 - 7000) },
        .time => .{ .micros = n * 1_000_003 },
        .timestamp, .timestamp_tz => .{ .micros = (n - 500) * 86_399_999_999 },
        .interval => .{ .interval = .{ .months = @intCast(n), .days = @intCast(-n), .micros = n * 1_000_001 } },
        .list => .{ .items = try listAt(arena, row) },
        .@"struct" => .{ .items = try arena.dupe(Value, &.{
            .{ .int = n },
            if (row % 5 == 0) .null else try valueAt(arena, .string, row),
        }) },
        .map => blk: {
            const entries = try arena.alloc(Value.Entry, row % 3);
            for (entries, 0..) |*entry, i| entry.* = .{
                .key = .{ .bytes = try std.fmt.allocPrint(arena, "key {d}", .{i}) },
                .value = if (i == 1) .null else .{ .items = try listAt(arena, row) },
            };
            break :blk .{ .entries = entries };
        },
        inline else => |_, kind| .{ .int = wrap(columnar.array.Scalar(kind), n * 40503) },
    };
}

fn wrap(comptime T: type, n: i64) T {
    return if (@typeInfo(T).int.signedness == .signed) @truncate(n) else @truncate(@as(u64, @bitCast(n)));
}

fn listAt(arena: std.mem.Allocator, row: usize) ![]const Value {
    const items = try arena.alloc(Value, row % 4);
    for (items, 0..) |*item, i| item.* = if (i == 2) .null else .{ .int = @intCast(row + i) };
    return items;
}
