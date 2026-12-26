//! What tests/interop.py calls.

const std = @import("std");
const plan = @import("plan");
const sql = @import("sql");
const gpa = std.heap.smp_allocator;

const Column = struct { name: []const u8, type: []const u8, nullable: bool };

/// Tables made by a script of CREATE TABLE. Null if it has a mistake.
export fn open(script: [*]const u8, size: usize) ?*plan.Memory {
    const memory = gpa.create(plan.Memory) catch @panic("OOM");
    memory.* = .init(gpa);
    memory.run(script[0..size]) catch {
        memory.deinit();
        gpa.destroy(memory);
        return null;
    };
    return memory;
}

/// Gives the columns and the plan of a query, or what is wrong with it.
export fn bind(memory: *const plan.Memory, source: [*]const u8, size: usize, bytes: *[*]const u8, len: *usize) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    bindInner(memory, source[0..size], &out.writer) catch @panic("OOM");
    const written = out.toOwnedSlice() catch @panic("OOM");
    bytes.* = written.ptr;
    len.* = written.len;
}

fn bindInner(memory: *const plan.Memory, source: []const u8, w: *std.Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parsed = try sql.parse(arena, source);
    var message: std.Io.Writer.Allocating = .init(arena);
    if (parsed.errors.len > 0) {
        try parsed.errors[0].write(source, &message.writer);
        return std.json.Stringify.value(.{ .syntax = message.written() }, .{}, w);
    }
    const p = switch (try plan.bind(arena, memory.catalog(), parsed.statements[0].kind.query, .{})) {
        .plan => |p| p,
        .fault => |f| {
            try f.write(source, &message.writer);
            return std.json.Stringify.value(.{ .fault = message.written() }, .{}, w);
        },
    };
    const columns = try arena.alloc(Column, p.columns.len);
    for (columns, p.columns) |*column, c| {
        var name: std.Io.Writer.Allocating = .init(arena);
        try plan.writeType(&name.writer, c.type);
        column.* = .{ .name = c.name, .type = name.written(), .nullable = c.nullable };
    }
    var text: std.Io.Writer.Allocating = .init(arena);
    try plan.explain(&text.writer, p);
    try std.json.Stringify.value(.{ .columns = columns, .plan = text.written() }, .{}, w);
}

export fn free(bytes: [*]const u8, len: usize) void {
    gpa.free(bytes[0..len]);
}
