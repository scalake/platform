//! The page index of a row group: where the pages of its columns are, and what
//! values they have. With it a reader fetches only pages of rows that it wants.

const std = @import("std");
const storage = @import("storage");
const file = @import("file.zig");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const File = file.File;
const Allocator = std.mem.Allocator;

/// Rows of a row group, without the last
pub const Range = struct { from: u64, to: u64 };

pub const Index = struct {
    rows: u64,
    /// For each column asked for, the pages of each leaf
    columns: []const []const []const format.PageLocation,
    /// For each column asked for, what is known of its pages
    bounds: []const ?format.ColumnIndex,
    from: *const File,
    group: usize,
    positions: []const usize,
    /// Bytes that were read for it
    bytes: u64,

    /// Of some of its columns, by their place in `positions`
    pub fn part(self: *const Index, arena: Allocator, which: []const usize) Allocator.Error!Index {
        const columns = try arena.alloc([]const []const format.PageLocation, which.len);
        const bounds = try arena.alloc(?format.ColumnIndex, which.len);
        const positions = try arena.alloc(usize, which.len);
        for (which, columns, bounds, positions) |w, *c, *b, *p| {
            c.* = self.columns[w];
            b.* = self.bounds[w];
            p.* = self.positions[w];
        }
        var out = self.*;
        out.columns = columns;
        out.bounds = bounds;
        out.positions = positions;
        return out;
    }

    /// Null if the file has none, or one that cannot be right. `positions` are
    /// columns of the file, and must live as long as the result.
    pub fn open(arena: Allocator, from: *const File, group: usize, positions: []const usize) (storage.Error || Allocator.Error)!?Index {
        const g = from.row_groups[group];
        const rows = std.math.cast(u64, g.num_rows) orelse return null;
        var ranges: std.ArrayList(storage.Range) = .empty;
        var bytes: u64 = 0;
        for (positions) |p| {
            const c = from.columns[p];
            for (g.columns[c.first_leaf..][0..c.leaf_count], 0..) |chunk, i| {
                try ranges.append(arena, try place(arena, from, chunk.offset_index_offset, chunk.offset_index_length) orelse return null);
                if (i == 0) if (try place(arena, from, chunk.column_index_offset, chunk.column_index_length)) |r| try ranges.append(arena, r);
            }
        }
        for (ranges.items) |r| bytes += r.buffer.len;
        try from.object.read(ranges.items);

        const columns = try arena.alloc([]const []const format.PageLocation, positions.len);
        const bounds = try arena.alloc(?format.ColumnIndex, positions.len);
        var at: usize = 0;
        for (columns, bounds, positions) |*column, *b, p| {
            const c = from.columns[p];
            const leaves = try arena.alloc([]const format.PageLocation, c.leaf_count);
            b.* = null;
            for (leaves, g.columns[c.first_leaf..][0..c.leaf_count], 0..) |*leaf, chunk, i| {
                const offsets = try parse(arena, format.OffsetIndex, ranges.items[at].buffer) orelse return null;
                at += 1;
                leaf.* = offsets.page_locations;
                if (!isPossible(from, chunk, leaf.*, rows)) return null;
                if (i == 0 and chunk.column_index_offset != null and chunk.column_index_length != null) {
                    if (try place(arena, from, chunk.column_index_offset, chunk.column_index_length) == null) continue;
                    const found = try parse(arena, format.ColumnIndex, ranges.items[at].buffer);
                    at += 1;
                    const n = leaf.len;
                    if (found) |x| if (x.null_pages.len == n and x.min_values.len == n and x.max_values.len == n and
                        (x.null_counts == null or x.null_counts.?.len == n) and (x.nan_counts == null or x.nan_counts.?.len == n))
                    {
                        b.* = x;
                    };
                }
            }
            column.* = leaves;
        }
        return .{ .rows = rows, .columns = columns, .bounds = bounds, .from = from, .group = group, .positions = positions, .bytes = bytes };
    }

    fn place(arena: Allocator, from: *const File, offset: ?i64, length: ?i32) Allocator.Error!?storage.Range {
        const at = std.math.cast(u64, offset orelse return null) orelse return null;
        const size = std.math.cast(usize, length orelse return null) orelse return null;
        if (size == 0 or at > from.object.size or size > from.object.size - at) return null;
        return .{ .offset = at, .buffer = try arena.alloc(u8, size) };
    }

    fn parse(arena: Allocator, comptime T: type, bytes: []const u8) Allocator.Error!?T {
        var r: thrift.Reader = .{ .rest = bytes };
        return r.read(arena, T) catch |err| if (err == error.OutOfMemory) error.OutOfMemory else null;
    }

    fn isPossible(from: *const File, chunk: format.ColumnChunk, pages: []const format.PageLocation, rows: u64) bool {
        _, const start, const size = from.locate(chunk) catch return false;
        if (pages.len == 0) return rows == 0;
        if (pages[0].first_row_index != 0) return false;
        var end: u64 = start;
        for (pages, 0..) |page, i| {
            const offset = std.math.cast(u64, page.offset) orelse return false;
            const length = std.math.cast(u64, page.compressed_page_size) orelse return false;
            if (offset < end or length > start + size or offset > start + size - length) return false;
            end = offset + length;
            const first = std.math.cast(u64, page.first_row_index) orelse return false;
            if (first >= rows or (i > 0 and page.first_row_index <= pages[i - 1].first_row_index)) return false;
        }
        return true;
    }

    pub fn rowsOf(self: *const Index, pages: []const format.PageLocation, i: usize) Range {
        return .{
            .from = @intCast(pages[i].first_row_index),
            .to = if (i + 1 < pages.len) @intCast(pages[i + 1].first_row_index) else self.rows,
        };
    }

    /// Of the page with this row. `column` counts the columns asked for.
    pub fn facts(self: *const Index, column: usize, row: u64) File.Facts {
        const c = self.from.columns[self.positions[column]];
        const index = self.bounds[column] orelse return .{ .rows = self.rows };
        if (c.leaf_count != 1) return .{ .rows = self.rows };
        const pages = self.columns[column][0];
        const i = pageOf(pages, row);
        const range = self.rowsOf(pages, i);
        const rows = range.to - range.from;
        if (index.null_pages[i]) return .{ .rows = rows, .nulls = rows };
        return self.from.factsOf(self.positions[column], rows, .{
            .null_count = if (index.null_counts) |n| n[i] else null,
            .min_value = index.min_values[i],
            .max_value = index.max_values[i],
            .nan_count = if (index.nan_counts) |n| n[i] else null,
        });
    }

    fn pageOf(pages: []const format.PageLocation, row: u64) usize {
        const after = std.sort.upperBound(format.PageLocation, pages, row, struct {
            fn order(r: u64, page: format.PageLocation) std.math.Order {
                return std.math.order(r, @as(u64, @intCast(page.first_row_index)));
            }
        }.order);
        return after - 1;
    }

    /// The ranges of rows for which `wanted.may(index, row)` holds, where `row` is
    /// the first of rows that lie in the same page of each column with bounds.
    pub fn select(self: *const Index, arena: Allocator, wanted: anytype) Allocator.Error![]const Range {
        var starts: std.ArrayList(u64) = .empty;
        for (self.columns, self.bounds) |leaves, bounds| if (bounds != null) {
            for (leaves[0]) |page| try starts.append(arena, @intCast(page.first_row_index));
        };
        if (starts.items.len == 0) try starts.append(arena, 0);
        std.mem.sort(u64, starts.items, {}, std.sort.asc(u64));
        var out: std.ArrayList(Range) = .empty;
        for (starts.items, 0..) |from, i| {
            const to = if (i + 1 < starts.items.len) starts.items[i + 1] else self.rows;
            if (from == to or !wanted.may(self, from)) continue;
            if (out.items.len > 0 and out.items[out.items.len - 1].to == from) {
                out.items[out.items.len - 1].to = to;
            } else try out.append(arena, .{ .from = from, .to = to });
        }
        return out.items;
    }
};

const testing = std.testing;

test "only the pages that are wanted" {
    const columnar = @import("columnar");
    const types = @import("types");
    const Writer = @import("writer.zig").Writer;
    const gpa = testing.allocator;
    const fields = [_]columnar.Field{
        .{ .name = "i", .type = .int32, .nullable = false },
        .{ .name = "n", .type = .int64, .nullable = true },
        .{ .name = "l", .type = .{ .list = &.{ .element = .int32, .nullable = true } }, .nullable = true },
    };
    const batch: *columnar.Batch = try .create(gpa);
    defer batch.release();
    const rows = 1000;
    const some = [_]types.Value{ .{ .int = 1 }, .null, .{ .int = 2 } };
    var arrays: [fields.len]columnar.Array = undefined;
    for (&arrays, fields, 0..) |*array, field, c| {
        var builder: columnar.ValueBuilder = try .init(batch.allocator(), field.type);
        for (0..rows) |i| try builder.append(switch (c) {
            0 => .{ .int = i },
            // Only nulls in the third page
            1 => if (i % 7 == 0 or i / 100 == 2) .null else .{ .int = i / 10 },
            else => if (i % 5 == 0) .null else .{ .items = some[0 .. i % 4] },
        });
        array.* = try builder.finish();
    }
    try batch.finish(&fields, &arrays, rows);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var writer: Writer = try .init(gpa, &out.writer, &fields, .{ .pages = .{ .page_rows = 100 } });
    defer writer.deinit();
    try writer.write(batch);
    try writer.finish();
    const bytes: []const u8 = out.written();
    var opened: File = try .open(gpa, storage.memory.object(&bytes));
    defer opened.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const positions = [_]usize{ 0, 1, 2 };
    const index = (try Index.open(arena, &opened, 0, &positions)).?;
    try testing.expect(index.columns[0][0].len > 3);
    for (0..rows) |row| {
        const i = index.facts(0, row);
        try testing.expect(i.bounds.?[0].int <= row and row <= i.bounds.?[1].int);
        try testing.expectEqual(0, i.nulls);
        try testing.expectEqual(null, index.facts(2, row).bounds);
    }

    // Ranges that begin and end anywhere, in batches of different sizes
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    for (0..200) |_| {
        var ranges: std.ArrayList(Range) = .empty;
        var at: u64 = r.uintLessThan(u64, 400);
        while (at < rows) {
            const to = @min(rows, at + 1 + r.uintLessThan(u64, 250));
            try ranges.append(arena, .{ .from = at, .to = to });
            at = to + 1 + r.uintLessThan(u64, 300);
        }
        // Half of the time after some columns of more rows, whose pages it takes
        const which = ([_][]const usize{ &.{0}, &.{ 2, 1 } })[r.uintLessThan(usize, 2)];
        const part_index = try index.part(arena, which);
        const more = [_]Range{.{ .from = if (ranges.items.len > 0) ranges.items[0].from else 0, .to = rows }};
        var first: ?@import("file.zig").RowGroup = if (r.boolean()) try opened.rowGroup(gpa, 0, .{ .columns = part_index.positions, .some = .{ .index = &part_index, .rows = &more } }) else null;
        defer if (first) |*f| f.deinit();
        var group = try opened.rowGroup(gpa, 0, .{ .columns = &positions, .some = .{ .index = &index, .rows = ranges.items, .earlier = if (first) |*f| f else null } });
        defer group.deinit();
        if (first != null) {
            // Nothing that was there is fetched again
            var alone = try opened.rowGroup(gpa, 0, .{ .columns = &positions, .some = .{ .index = &index, .rows = ranges.items } });
            defer alone.deinit();
            if (ranges.items.len > 0) try testing.expect(group.bytes < alone.bytes);
        }
        for (ranges.items) |range| {
            var from: usize = @intCast(range.from);
            while (from < range.to) {
                const part = (try group.next(1 + r.uintLessThan(usize, 150))).?;
                defer part.release();
                for (part.columns, batch.columns) |a, b| try testing.expect(a.eql(b.slice(from, part.length)));
                from += part.length;
            }
            try testing.expectEqual(range.to, from);
        }
        try testing.expectEqual(null, try group.next(1));
    }
}
