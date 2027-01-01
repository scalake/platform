//! Writes columnar batches as a Parquet file.

const std = @import("std");
const columnar = @import("columnar");
const compress = @import("compress");
const column = @import("column_writer.zig");
const format = @import("format.zig");
const schema = @import("schema.zig");
const thrift = @import("thrift.zig");
const Array = columnar.Array;
const Batch = columnar.Batch;
const DataType = columnar.DataType;
const Node = schema.Node;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Deeper than 64 levels, or a struct without fields.
    UnsupportedType,
    /// The batch does not have the columns that the writer was made for.
    SchemaMismatch,
    /// A null inside of a nested value whose type allows none.
    UnexpectedNull,
} || column.Error || std.Io.Writer.Error;

pub const Options = struct {
    pages: column.Options = .{},
    row_group_rows: usize = 1 << 20,
    /// A row group also ends when its compressed columns reach this size.
    row_group_bytes: usize = 512 << 20,
    /// Columns that get a bloom filter, by position. Of a nested column all
    /// parts get one. Booleans never do.
    bloom_filters: []const usize = &.{},
    /// One for each column. Without them they are counted from 1.
    field_ids: ?[]const i32 = null,
};

/// Rows that are taken from a batch at once. Pages end between them.
const step = 128;
/// Rows between two looks at the size of the row group.
const slice_rows = 32 * step;

pub const Writer = struct {
    gpa: Allocator,
    /// For the schema and all that goes into the footer
    arena: std.heap.ArenaAllocator,
    out: *std.Io.Writer,
    written: u64,
    options: Options,
    context: compress.Context,
    elements: []const format.SchemaElement,
    columns: []const schema.Column,
    fields: []const columnar.Field,
    leaves: []column.Writer,
    paths: []const []const []const u8,
    rows_in_group: usize = 0,
    rows: u64 = 0,
    groups: std.ArrayList(format.RowGroup) = .empty,
    indexes: std.ArrayList(Index) = .empty,
    buffer: std.ArrayList(u8) = .empty,

    const Index = struct { column: ?format.ColumnIndex, offset: format.OffsetIndex };

    /// `out` must outlive the writer and be flushed by the caller. After an
    /// error the file is incomplete, and only `deinit` may follow.
    pub fn init(gpa: Allocator, out: *std.Io.Writer, fields: []const columnar.Field, options: Options) Error!Writer {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        const own_fields = try arena.dupe(columnar.Field, fields);
        var elements: Elements = .{ .arena = arena };
        try elements.list.append(arena, .{ .name = "schema", .num_children = @intCast(fields.len) });
        for (own_fields, 0..) |*field, i| {
            field.name = try arena.dupe(u8, field.name);
            field.type = try field.type.dupe(arena);
            field.metadata = null;
            const at = elements.list.items.len;
            try elements.add(field.name, field.type, field.nullable);
            elements.list.items[at].field_id = if (options.field_ids) |ids| ids[i] else @intCast(i + 1);
        }
        // Parsed like a file's schema, so that the levels are what readers expect
        const columns = schema.columns(arena, elements.list.items) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Corrupt, error.UnsupportedType => error.UnsupportedType,
        };
        var leaf_count: usize = 0;
        for (columns) |*c| {
            _ = c.node catch return error.UnsupportedType;
            leaf_count += c.leaf_count;
        }
        const leaves = try arena.alloc(column.Writer, leaf_count);
        for (columns, 0..) |*c, i| {
            const has_bloom = std.mem.indexOfScalar(usize, options.bloom_filters, i) != null;
            for (c.leaves, leaves[c.first_leaf..][0..c.leaf_count]) |leaf, *w| w.* = .init(gpa, leaf, options.pages, has_bloom);
        }
        const paths = try elements.paths();
        std.debug.assert(paths.len == leaf_count);
        try out.writeAll("PAR1");
        return .{
            .gpa = gpa,
            .arena = arena_state,
            .out = out,
            .written = 4,
            .options = options,
            .context = .init(gpa),
            .elements = elements.list.items,
            .columns = columns,
            .fields = own_fields,
            .leaves = leaves,
            .paths = paths,
        };
    }

    pub fn deinit(self: *Writer) void {
        for (self.leaves) |*leaf| leaf.deinit();
        self.context.deinit();
        self.buffer.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn write(self: *Writer, batch: *const Batch) Error!void {
        if (batch.fields.len != self.fields.len) return error.SchemaMismatch;
        for (batch.fields, self.fields) |a, b| {
            if (!std.mem.eql(u8, a.name, b.name) or !a.type.eql(b.type) or (a.nullable and !b.nullable)) return error.SchemaMismatch;
        }
        var start: usize = 0;
        while (start < batch.length) {
            const n = @min(batch.length - start, slice_rows, self.options.row_group_rows - self.rows_in_group);
            for (self.columns, batch.columns) |*c, array| {
                var at = start;
                while (at < start + n) : (at += step) try self.addRows(c, array, at, @min(step, start + n - at));
            }
            start += n;
            self.rows_in_group += n;
            var held: usize = 0;
            for (self.leaves) |*leaf| held += leaf.held();
            if (self.rows_in_group == self.options.row_group_rows or held >= self.options.row_group_bytes) try self.finishGroup();
        }
    }

    fn addRows(self: *Writer, c: *const schema.Column, array: Array, start: usize, n: usize) Error!void {
        const node = &(c.node catch unreachable);
        const leaves = self.leaves[c.first_leaf..][0..c.leaf_count];
        if (node.shape == .leaf) {
            if (!node.nullable and array.null_count > 0) return error.UnexpectedNull;
            try leaves[0].addFlat(array, start, n);
        } else for (start..start + n) |row| try shred(node, leaves, c.first_leaf, array, row, 0, 0);
        try finishRows(node, leaves, c.first_leaf, &self.context, array, n);
    }

    /// Takes a nested value apart. `def` is the level of what is around it.
    fn shred(node: *const Node, leaves: []column.Writer, first: usize, array: Array, row: usize, rep: u8, def: u8) Error!void {
        if (array.isNull(row)) {
            if (!node.nullable) return error.UnexpectedNull;
            return addNulls(node, leaves, first, rep, def);
        }
        switch (node.shape) {
            .leaf => try leaves[node.leaf - first].addValue(rep, row),
            .fields => |fields| for (fields, array.children) |*field, child| {
                try shred(field, leaves, first, child, array.offset + row, rep, node.def);
            },
            .elements => |element| {
                const range = array.offsets()[row..][0..2];
                if (range[0] == range[1]) return addNulls(element, leaves, first, rep, node.def);
                for (@intCast(range[0])..@intCast(range[1])) |i| {
                    try shred(element, leaves, first, array.children[0], i, if (i == range[0]) rep else element.rep, element.slot_def);
                }
            },
        }
    }

    fn addNulls(node: *const Node, leaves: []column.Writer, first: usize, rep: u8, def: u8) Error!void {
        switch (node.shape) {
            .leaf => try leaves[node.leaf - first].addNull(rep, def),
            .fields => |fields| for (fields) |*field| try addNulls(field, leaves, first, rep, def),
            .elements => |element| try addNulls(element, leaves, first, rep, def),
        }
    }

    fn finishRows(node: *const Node, leaves: []column.Writer, first: usize, context: *compress.Context, array: Array, n: usize) Error!void {
        switch (node.shape) {
            .leaf => try leaves[node.leaf - first].finishRows(context, array, n),
            .fields => |fields| for (fields, array.children) |*field, child| try finishRows(field, leaves, first, context, child, n),
            .elements => |element| try finishRows(element, leaves, first, context, array.children[0], n),
        }
    }

    fn emit(self: *Writer, bytes: []const u8) Error!void {
        try self.out.writeAll(bytes);
        self.written += bytes.len;
    }

    fn emitStruct(self: *Writer, value: anytype) Error!void {
        self.buffer.clearRetainingCapacity();
        try thrift.write(self.gpa, &self.buffer, value);
        try self.emit(self.buffer.items);
    }

    fn finishGroup(self: *Writer) Error!void {
        if (self.rows_in_group == 0) return;
        const arena = self.arena.allocator();
        const group_start = self.written;
        const chunks = try arena.alloc(format.ColumnChunk, self.leaves.len);
        var uncompressed: usize = 0;
        for (self.leaves, chunks, self.paths) |*leaf, *chunk, path| {
            try leaf.finishPage(&self.context);
            const start = self.written;
            self.buffer.clearRetainingCapacity();
            try leaf.dictionaryPage(&self.context, &self.buffer);
            try self.emit(self.buffer.items);
            const data_start = self.written;
            try self.emit(leaf.data.items);
            uncompressed += leaf.uncompressed;

            var encodings: std.ArrayList(format.Encoding) = .empty;
            try encodings.append(arena, .rle);
            if (leaf.has_plain_page or leaf.has_dictionary_page) try encodings.append(arena, .plain);
            if (leaf.has_dictionary_page) try encodings.append(arena, .rle_dictionary);
            const bounds = try leaf.group_bounds.encode(arena, leaf.leaf);
            const is_float = leaf.leaf.type == .float32 or leaf.leaf.type == .float64;
            chunk.* = .{ .meta_data = .{
                .type = leaf.leaf.physical,
                .encodings = encodings.items,
                .path_in_schema = path,
                .codec = switch (self.options.pages.codec) {
                    .uncompressed => .uncompressed,
                    .snappy => .snappy,
                    .gzip => .gzip,
                    .zstd => .zstd,
                    .lz4 => .lz4_raw,
                },
                .num_values = @intCast(leaf.group_places),
                .total_uncompressed_size = @intCast(leaf.uncompressed),
                .total_compressed_size = @intCast(self.written - start),
                .data_page_offset = @intCast(data_start),
                .dictionary_page_offset = if (leaf.has_dictionary_page) @intCast(start) else null,
                .statistics = .{
                    .null_count = @intCast(leaf.group_bounds.nulls),
                    .min_value = if (bounds) |b| b.min else null,
                    .max_value = if (bounds) |b| b.max else null,
                    .is_min_value_exact = if (bounds) |b| b.min_exact else null,
                    .is_max_value_exact = if (bounds) |b| b.max_exact else null,
                    .nan_count = if (is_float) @intCast(leaf.group_bounds.nans) else null,
                },
            } };
            try self.indexes.append(arena, try pageIndex(arena, leaf, data_start, is_float));
        }
        const compressed = self.written - group_start;
        for (self.leaves, chunks) |*leaf, *chunk| if (leaf.has_bloom) {
            self.buffer.clearRetainingCapacity();
            try leaf.bloomFilter(&self.buffer);
            chunk.meta_data.?.bloom_filter_offset = @intCast(self.written);
            chunk.meta_data.?.bloom_filter_length = @intCast(self.buffer.items.len);
            try self.emit(self.buffer.items);
        };
        for (self.leaves) |*leaf| leaf.reset();
        try self.groups.append(arena, .{
            .columns = chunks,
            .total_byte_size = @intCast(uncompressed),
            .num_rows = @intCast(self.rows_in_group),
            .file_offset = @intCast(group_start),
            .total_compressed_size = @intCast(compressed),
        });
        self.rows += self.rows_in_group;
        self.rows_in_group = 0;
    }

    fn pageIndex(arena: Allocator, leaf: *const column.Writer, data_start: u64, is_float: bool) Allocator.Error!Index {
        const pages = leaf.pages.items;
        const locations = try arena.alloc(format.PageLocation, pages.len);
        const null_pages = try arena.alloc(bool, pages.len);
        const mins = try arena.alloc([]const u8, pages.len);
        const maxs = try arena.alloc([]const u8, pages.len);
        const nulls = try arena.alloc(i64, pages.len);
        const nans = try arena.alloc(i64, pages.len);
        var has_index = true;
        for (pages, 0..) |page, i| {
            locations[i] = .{
                .offset = @intCast(data_start + page.offset),
                .compressed_page_size = @intCast(page.size),
                .first_row_index = @intCast(page.first_row),
            };
            // Values without bounds: only NaN, or a type without an order. The
            // format then wants no index at all.
            if (page.has_values and page.bounds == null) has_index = false;
            null_pages[i] = !page.has_values;
            mins[i] = if (page.bounds) |b| try arena.dupe(u8, b.min) else "";
            maxs[i] = if (page.bounds) |b| try arena.dupe(u8, b.max) else "";
            nulls[i] = @intCast(page.nulls);
            nans[i] = @intCast(page.nans);
        }
        return .{
            .offset = .{ .page_locations = locations },
            .column = if (!has_index) null else .{
                .null_pages = null_pages,
                .min_values = mins,
                .max_values = maxs,
                // Always allowed. Nobody has asked for the other two yet.
                .boundary_order = .unordered,
                .null_counts = nulls,
                .nan_counts = if (is_float) nans else null,
            },
        };
    }

    /// Writes what is left and the footer.
    pub fn finish(self: *Writer) Error!void {
        try self.finishGroup();
        const arena = self.arena.allocator();
        var i: usize = 0;
        for (self.groups.items) |group| for (@constCast(group.columns)) |*chunk| {
            if (self.indexes.items[i].column) |index| {
                chunk.column_index_offset = @intCast(self.written);
                try self.emitStruct(index);
                chunk.column_index_length = @intCast(self.buffer.items.len);
            }
            i += 1;
        };
        i = 0;
        for (self.groups.items) |group| for (@constCast(group.columns)) |*chunk| {
            chunk.offset_index_offset = @intCast(self.written);
            try self.emitStruct(self.indexes.items[i].offset);
            chunk.offset_index_length = @intCast(self.buffer.items.len);
            i += 1;
        };
        const orders = try arena.alloc(format.ColumnOrder, self.leaves.len);
        @memset(orders, .{ .type_order = .{} });
        try self.emitStruct(format.FileMetaData{
            .schema = self.elements,
            .num_rows = @intCast(self.rows),
            .row_groups = self.groups.items,
            .created_by = "scalake",
            .column_orders = orders,
        });
        var end: [8]u8 = "0000PAR1".*;
        std.mem.writeInt(u32, end[0..4], std.math.cast(u32, self.buffer.items.len) orelse return error.TooLarge, .little);
        try self.emit(&end);
    }
};

const Elements = struct {
    arena: Allocator,
    list: std.ArrayList(format.SchemaElement) = .empty,

    fn add(self: *Elements, name: []const u8, t: DataType, nullable: bool) Allocator.Error!void {
        var e: format.SchemaElement = .{ .name = name, .repetition = if (nullable) .optional else .required };
        switch (t) {
            .boolean => e.type = .boolean,
            .int32 => e.type = .int32,
            .int64 => e.type = .int64,
            .float32 => e.type = .float,
            .float64 => e.type = .double,
            .binary => e.type = .byte_array,
            inline .int8, .int16, .uint8, .uint16, .uint32, .uint64 => |_, kind| {
                const bits = @bitSizeOf(columnar.array.Scalar(kind));
                const signed = @typeInfo(columnar.array.Scalar(kind)).int.signedness == .signed;
                e.type = if (bits == 64) .int64 else .int32;
                e.logical_type = .{ .integer = .{ .bit_width = bits, .is_signed = signed } };
                e.converted_type = switch (kind) {
                    .int8 => .int_8,
                    .int16 => .int_16,
                    .uint8 => .uint_8,
                    .uint16 => .uint_16,
                    .uint32 => .uint_32,
                    .uint64 => .uint_64,
                    else => comptime unreachable,
                };
            },
            .decimal => |d| {
                e.type = if (d.precision <= 9) .int32 else if (d.precision <= 18) .int64 else .fixed_len_byte_array;
                if (d.precision > 18) e.type_length = decimalLength(d.precision);
                e.logical_type = .{ .decimal = .{ .scale = d.scale, .precision = d.precision } };
                e.converted_type = .decimal;
                e.scale = d.scale;
                e.precision = d.precision;
            },
            .string => {
                e.type = .byte_array;
                e.logical_type = .{ .string = .{} };
                e.converted_type = .utf8;
            },
            .date => {
                e.type = .int32;
                e.logical_type = .{ .date = .{} };
                e.converted_type = .date;
            },
            .time => {
                // The older annotation would say that it is in UTC
                e.type = .int64;
                e.logical_type = .{ .time = .{ .is_adjusted_to_utc = false, .unit = .{ .micros = .{} } } };
            },
            .timestamp, .timestamp_tz => {
                e.type = .int64;
                e.logical_type = .{ .timestamp = .{ .is_adjusted_to_utc = t == .timestamp_tz, .unit = .{ .micros = .{} } } };
                if (t == .timestamp_tz) e.converted_type = .timestamp_micros;
            },
            .interval => {
                e.type = .fixed_len_byte_array;
                e.type_length = 12;
                e.converted_type = .interval;
            },
            .list => |list| {
                e.num_children = 1;
                e.logical_type = .{ .list = .{} };
                e.converted_type = .list;
                try self.list.append(self.arena, e);
                try self.list.append(self.arena, .{ .name = "list", .repetition = .repeated, .num_children = 1 });
                return self.add("element", list.element, list.nullable);
            },
            .map => |map| {
                e.num_children = 1;
                e.logical_type = .{ .map = .{} };
                e.converted_type = .map;
                try self.list.append(self.arena, e);
                try self.list.append(self.arena, .{ .name = "key_value", .repetition = .repeated, .num_children = 2 });
                try self.add("key", map.key, false);
                return self.add("value", map.value, map.nullable);
            },
            .@"struct" => |fields| {
                e.num_children = @intCast(fields.len);
                try self.list.append(self.arena, e);
                for (fields) |field| try self.add(field.name, field.type, field.nullable);
                return;
            },
        }
        try self.list.append(self.arena, e);
    }

    /// The names that lead to each leaf.
    fn paths(self: *Elements) Allocator.Error![]const []const []const u8 {
        var all: std.ArrayList([]const []const u8) = .empty;
        var path: std.ArrayList([]const u8) = .empty;
        var at: usize = 1;
        for (0..@intCast(self.list.items[0].num_children.?)) |_| try self.walk(&at, &path, &all);
        return all.items;
    }

    fn walk(self: *Elements, at: *usize, path: *std.ArrayList([]const u8), all: *std.ArrayList([]const []const u8)) Allocator.Error!void {
        const e = self.list.items[at.*];
        at.* += 1;
        try path.append(self.arena, e.name);
        defer _ = path.pop();
        if (e.type != null) return all.append(self.arena, try self.arena.dupe([]const u8, path.items));
        for (0..@intCast(e.num_children.?)) |_| try self.walk(at, path, all);
    }
};

/// The fewest bytes that hold every number of `precision` digits.
fn decimalLength(precision: u8) i32 {
    const largest = @import("types").decimal.pow10(precision) - 1;
    return @divFloor(@as(i32, std.math.log2_int(u128, @intCast(largest))) + 1, 8) + 1;
}

test decimalLength {
    try std.testing.expectEqual(1, decimalLength(2));
    try std.testing.expectEqual(2, decimalLength(3));
    try std.testing.expectEqual(4, decimalLength(9));
    try std.testing.expectEqual(8, decimalLength(18));
    try std.testing.expectEqual(9, decimalLength(19));
    try std.testing.expectEqual(16, decimalLength(38));
}

test "refusals have a name" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const empty = [_]columnar.Field{.{ .name = "s", .type = .{ .@"struct" = &.{} } }};
    try std.testing.expectError(error.UnsupportedType, Writer.init(gpa, &out.writer, &empty, .{}));

    const fields = [_]columnar.Field{.{ .name = "d", .type = .{ .decimal = .{ .precision = 3, .scale = 0 } } }};
    const batch: *Batch = try .create(gpa);
    defer batch.release();
    var builder: columnar.ValueBuilder = try .init(batch.allocator(), fields[0].type);
    try builder.append(.{ .int = 1000 });
    try batch.finish(&fields, &.{try builder.finish()}, 1);
    {
        var writer: Writer = try .init(gpa, &out.writer, &fields, .{});
        defer writer.deinit();
        try std.testing.expectError(error.ValueOutOfRange, writer.write(batch));
    }
    const other = [_]columnar.Field{.{ .name = "e", .type = fields[0].type }};
    var writer: Writer = try .init(gpa, &out.writer, &other, .{});
    defer writer.deinit();
    try std.testing.expectError(error.SchemaMismatch, writer.write(batch));
}

test "what is written reads back" {
    const gpa = std.testing.allocator;
    const Value = @import("types").Value;
    const point: DataType = .{ .@"struct" = &.{
        .{ .name = "x", .type = .int32, .nullable = false },
        .{ .name = "tags", .type = .{ .list = &.{ .element = .string } } },
    } };
    const fields = [_]columnar.Field{
        .{ .name = "id", .type = .int64, .nullable = false },
        .{ .name = "word", .type = .string },
        .{ .name = "points", .type = .{ .map = &.{ .key = .string, .value = point } } },
        .{ .name = "wait", .type = .interval },
    };
    const words = [_]Value{ .{ .bytes = "one" }, .null, .{ .bytes = "a longer word than fits" }, .{ .bytes = "" } };
    const points = [_]Value{
        .{ .entries = &.{
            .{ .key = .{ .bytes = "a" }, .value = .{ .items = &.{ .{ .int = 1 }, .{ .items = &.{ .{ .bytes = "x" }, .null } } } } },
            .{ .key = .{ .bytes = "b" }, .value = .null },
        } },
        .null,
        .{ .entries = &.{} },
        .{ .entries = &.{.{ .key = .{ .bytes = "c" }, .value = .{ .items = &.{ .{ .int = 2 }, .{ .items = &.{} } } } }} },
        .{ .entries = &.{.{ .key = .{ .bytes = "d" }, .value = .{ .items = &.{ .{ .int = 3 }, .null } } }} },
    };
    const batch: *Batch = try .create(gpa);
    defer batch.release();
    const rows = 1000;
    var arrays: [fields.len]Array = undefined;
    for (&arrays, fields, 0..) |*array, field, c| {
        var builder: columnar.ValueBuilder = try .init(batch.allocator(), field.type);
        for (0..rows) |i| try builder.append(switch (c) {
            0 => .{ .int = i },
            1 => words[i % words.len],
            2 => points[i % points.len],
            else => .{ .interval = .{ .months = 1, .days = 2, .micros = @intCast(i * 1000) } },
        });
        array.* = try builder.finish();
    }
    try batch.finish(&fields, &arrays, rows);

    for (std.enums.values(column.Codec)) |codec| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var writer: Writer = try .init(gpa, &out.writer, &fields, .{
            .pages = .{ .codec = codec, .page_rows = 200, .dictionary_bytes = 500 },
            .row_group_rows = 700,
            .bloom_filters = &.{ 0, 2 },
        });
        defer writer.deinit();
        try writer.write(batch);
        try writer.finish();

        const bytes: []const u8 = out.written();
        var file: @import("file.zig").File = try .open(gpa, @import("storage").memory.object(&bytes));
        defer file.deinit();
        try std.testing.expectEqual(2, file.row_groups.len);
        var at: usize = 0;
        for (0..file.row_groups.len) |g| {
            var group = try file.rowGroup(gpa, g, .{ .columns = &.{ 0, 1, 2, 3 } });
            defer group.deinit();
            while (try group.next(300)) |part| {
                defer part.release();
                for (part.columns, batch.columns) |a, b| try std.testing.expect(a.eql(b.slice(at, part.length)));
                at += part.length;
            }
        }
        try std.testing.expectEqual(rows, at);
    }
}
