//! What tests/interop.py calls.

const std = @import("std");
const sql = @import("sql");
const gpa = std.heap.smp_allocator;

/// Gives the statements as we print them, and the errors.
export fn parse(source: [*]const u8, size: usize, bytes: *[*]const u8, len: *usize) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    parseInner(source[0..size], &out.writer) catch @panic("OOM");
    const written = out.toOwnedSlice() catch @panic("OOM");
    bytes.* = written.ptr;
    len.* = written.len;
}

fn parseInner(source: []const u8, w: *std.Io.Writer) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const result = try sql.parse(arena, source);
    const statements = try arena.alloc([]const u8, result.statements.len);
    for (statements, result.statements) |*text, s| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try sql.print.statement(&out.writer, s);
        text.* = out.written();
    }
    const errors = try arena.alloc([]const u8, result.errors.len);
    for (errors, result.errors) |*text, e| {
        var out: std.Io.Writer.Allocating = .init(arena);
        try e.write(source, &out.writer);
        text.* = out.written();
    }
    try std.json.Stringify.value(.{ .statements = statements, .errors = errors }, .{}, w);
}

export fn free(bytes: [*]const u8, len: usize) void {
    gpa.free(bytes[0..len]);
}
