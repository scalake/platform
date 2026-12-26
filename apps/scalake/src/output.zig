//! Writes the rows of a query: as a table to read, or as CSV, JSON or Parquet.

const std = @import("std");
const columnar = @import("columnar");
const parquet = @import("parquet");
const textfile = @import("textfile");
const types = @import("types");
const width = @import("width.zig");
const Allocator = std.mem.Allocator;
const Batch = columnar.Batch;
const Field = columnar.Field;
const Writer = std.Io.Writer;

pub const Format = enum {
    table,
    csv,
    json,
    parquet,

    pub fn ofPath(path: []const u8) ?Format {
        const endings: std.StaticStringMapWithEql(Format, std.ascii.eqlIgnoreCase) = .initComptime(.{
            .{ ".csv", .csv }, .{ ".json", .json }, .{ ".jsonl", .json }, .{ ".ndjson", .json }, .{ ".parquet", .parquet },
        });
        return endings.get(std.fs.path.extension(path));
    }
};

pub const Error = textfile.write.Error || parquet.writer.Error || error{SameNames};

pub const Sink = union(enum) {
    table: Table,
    csv: textfile.write.Csv,
    json: textfile.write.Json,
    parquet: parquet.Writer,

    pub fn init(gpa: Allocator, format: Format, out: *Writer, fields: []const Field, max_rows: usize) Error!Sink {
        if (format == .json or format == .parquet) for (fields, 0..) |field, i| {
            for (fields[0..i]) |other| if (std.mem.eql(u8, field.name, other.name)) return error.SameNames;
        };
        return switch (format) {
            .table => .{ .table = .{ .arena = .init(gpa), .fields = fields, .max_rows = max_rows } },
            .csv => csv: {
                var writer: textfile.write.Csv = .{ .gpa = gpa, .out = out, .options = .{} };
                // No rows have a header, too
                var none: textfile.Rows = try .init(gpa, fields);
                defer none.deinit();
                const batch = (none.finish(true) catch return error.OutOfMemory).?;
                defer batch.release();
                try writer.write(batch);
                break :csv .{ .csv = writer };
            },
            .json => .{ .json = .{ .gpa = gpa, .out = out } },
            .parquet => .{ .parquet = try .init(gpa, out, fields, .{}) },
        };
    }

    pub fn deinit(s: *Sink) void {
        switch (s.*) {
            .table => |*t| t.arena.deinit(),
            .parquet => |*w| w.deinit(),
            .csv, .json => {},
        }
    }

    pub fn write(s: *Sink, batch: *const Batch) Error!void {
        switch (s.*) {
            inline else => |*to| try to.write(batch),
        }
    }

    /// Whether more rows would not show
    pub fn isFull(s: *const Sink) bool {
        return s.* == .table and s.table.more;
    }
};

pub const Table = struct {
    arena: std.heap.ArenaAllocator,
    fields: []const Field,
    /// 0 for all
    max_rows: usize,
    /// Row after row. Null for NULL.
    cells: std.ArrayList(?[]const u8) = .empty,
    rows: usize = 0,
    /// There are rows that were left out
    more: bool = false,

    /// Of one value. No screen shows more.
    const longest = 2000;

    pub fn write(t: *Table, batch: *const Batch) Error!void {
        const arena = t.arena.allocator();
        var scratch: std.heap.ArenaAllocator = .init(t.arena.child_allocator);
        defer scratch.deinit();
        const all = if (t.max_rows == 0) batch.length else @min(batch.length, t.max_rows - t.rows);
        t.more = all < batch.length;
        for (0..all) |row| {
            for (batch.columns) |array| {
                const value = try array.get(scratch.allocator(), row);
                try t.cells.append(arena, if (value == .null) null else try text(arena, scratch.allocator(), value, array.type));
            }
            _ = scratch.reset(.retain_capacity);
        }
        t.rows += all;
    }

    fn text(arena: Allocator, scratch: Allocator, value: types.Value, t: types.DataType) Error![]const u8 {
        var plain: Writer.Allocating = .init(scratch);
        switch (t) {
            .list, .@"struct", .map => textfile.write.writeJson(scratch, &plain.writer, value, t, .utc) catch |err| return outOfMemory(err),
            else => plain.writer.writeAll((try types.cast(scratch, value, t, .string, .utc)).bytes) catch return error.OutOfMemory,
        }
        var safe: Writer.Allocating = .init(arena);
        const written = plain.written();
        width.writeSafe(&safe.writer, written[0..@min(written.len, longest)], .nothing) catch return error.OutOfMemory;
        return safe.written();
    }

    fn isNumber(t: types.DataType) bool {
        return switch (t) {
            .int8, .int16, .int32, .int64, .float32, .float64, .decimal => true,
            else => false,
        };
    }

    /// Cut to `columns` cells, if given
    pub fn draw(t: *Table, w: *Writer, columns: ?usize) Error!void {
        const arena = t.arena.allocator();
        const names = try arena.alloc([]const u8, t.fields.len);
        const widths = try arena.alloc(usize, t.fields.len);
        for (names, widths, t.fields) |*name, *n, field| {
            var safe: Writer.Allocating = .init(arena);
            width.writeSafe(&safe.writer, field.name, .nothing) catch return error.OutOfMemory;
            name.* = safe.written();
            n.* = @max(1, cellsOf(name.*));
        }
        for (t.cells.items, 0..) |cell, i| {
            const n = &widths[i % widths.len];
            n.* = @max(n.*, cellsOf(cell orelse "NULL"));
        }
        const count = if (columns) |c| fit(widths, @max(c, 20)) else widths.len;

        for (names[0..count], widths[0..count], t.fields[0..count], 0..) |name, n, field, i| {
            if (i > 0) try w.writeAll("│");
            try drawCell(w, name, n, isNumber(field.type), i + 1 == count);
        }
        try w.writeByte('\n');
        for (widths[0..count], 0..) |n, i| {
            if (i > 0) try w.writeAll("┼");
            for (0..n + 2) |_| try w.writeAll("─");
        }
        try w.writeByte('\n');
        for (0..t.rows) |row| {
            const cells = t.cells.items[row * widths.len ..][0..count];
            for (cells, widths[0..count], t.fields[0..count], 0..) |cell, n, field, i| {
                if (i > 0) try w.writeAll("│");
                try drawCell(w, cell orelse "NULL", n, isNumber(field.type), i + 1 == count);
            }
            try w.writeByte('\n');
        }
        if (count < widths.len) try w.print("{d} more columns do not fit: name those you need, or use .format json\n", .{widths.len - count});
    }

    /// Makes the widest columns narrower, but not less than 8 cells. Gives how
    /// many columns fit then.
    fn fit(widths: []usize, columns: usize) usize {
        const narrowest = 8;
        var count: usize = 0;
        var least: usize = 0;
        for (widths) |n| {
            const next = least + @min(n, narrowest) + 2 + @intFromBool(count > 0);
            if (next > columns) break;
            least = next;
            count += 1;
        }
        // One always shows, if only in part
        count = @max(count, 1);
        const shown = widths[0..count];
        const room = columns - @min(columns, 3 * count - 1);
        while (true) {
            var sum: usize = 0;
            for (shown) |n| sum += n;
            if (sum <= room) return count;
            const widest = std.mem.max(usize, shown);
            var second: usize = narrowest;
            var same: usize = 0;
            for (shown) |n| if (n == widest) {
                same += 1;
            } else {
                second = @max(second, n);
            };
            if (widest <= narrowest) return count;
            const each = std.math.divCeil(usize, sum - room, same) catch unreachable;
            for (shown) |*n| if (n.* == widest) {
                n.* = @max(second, widest -| each);
            };
        }
    }

    fn cellsOf(s: []const u8) usize {
        var n: usize = 0;
        var characters: width.Characters = .{ .text = s };
        while (characters.next()) |c| n += width.of(c.value);
        return n;
    }

    fn drawCell(w: *Writer, s: []const u8, n: usize, right: bool, last: bool) Writer.Error!void {
        const cells = cellsOf(s);
        try w.writeByte(' ');
        if (cells <= n) {
            if (right) try w.splatByteAll(' ', n - cells);
            try w.writeAll(s);
            if (last) return;
            if (!right) try w.splatByteAll(' ', n - cells);
        } else {
            var used: usize = 0;
            var characters: width.Characters = .{ .text = s };
            while (characters.next()) |c| {
                if (used + width.of(c.value) > n - 1) break;
                used += width.of(c.value);
                try w.writeAll(c.bytes);
            }
            try w.writeAll("…");
            if (last) return;
            try w.splatByteAll(' ', n - 1 - used);
        }
        try w.writeByte(' ');
    }
};

fn outOfMemory(err: textfile.write.Error) Error {
    return if (err == error.WriteFailed) error.OutOfMemory else err;
}

test "columns are made to fit" {
    const testing = std.testing;
    for ([_]struct { [3]usize, usize, [3]usize, usize }{
        .{ .{ 5, 5, 5 }, 80, .{ 5, 5, 5 }, 3 },
        .{ .{ 100, 5, 100 }, 33, .{ 10, 5, 10 }, 3 },
        .{ .{ 100, 60, 5 }, 73, .{ 30, 30, 5 }, 3 },
        .{ .{ 100, 100, 100 }, 21, .{ 8, 8, 100 }, 2 },
    }) |case| {
        var widths = case[0];
        try testing.expectEqual(case[3], Table.fit(&widths, case[1]));
        try testing.expectEqual(case[2], widths);
    }
}
