//! What tests/interop.py calls. Errors come back as their names.

const std = @import("std");
const columnar = @import("columnar");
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

fn buildBatch(rows: usize, null_every: usize, out_schema: *c.ArrowSchema, out: *c.ArrowArray) !void {
    const types = comptime std.enums.values(columnar.Type);
    const batch = try columnar.Batch.create(gpa);
    defer batch.release();
    var fields: [types.len]columnar.Field = undefined;
    var columns: [types.len]columnar.Array = undefined;
    inline for (types, &fields, &columns) |t, *field, *column| {
        field.* = .{ .name = @tagName(t), .type = t };
        var builder: columnar.Builder(t) = .init(batch.allocator());
        for (0..rows) |row| {
            if (null_every != 0 and row % null_every == 0) {
                try builder.appendNull();
                continue;
            }
            var text: [64]u8 = undefined;
            try builder.append(switch (t) {
                .boolean => row % 3 == 0,
                .float32, .float64 => @as(t.Value(), @floatFromInt(row)) / 4,
                .string => try std.fmt.bufPrint(&text, "né {d}{s}", .{ row, ("x" ** 40)[0 .. row % 40] }),
                .binary => blk: {
                    @memset(&text, @truncate(row));
                    break :blk text[0 .. row % 64];
                },
                else => @truncate(@as(if (@typeInfo(t.Value()).int.signedness == .signed) i64 else u64, @intCast(row)) *% 40503),
            });
        }
        column.* = try builder.finish();
    }
    try batch.finish(&fields, &columns, rows);
    try c.exportBatch(batch, out_schema, out);
}
