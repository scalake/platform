const std = @import("std");
const columnar = @import("columnar");
const compress = @import("compress");
const types = @import("types");
const bounds = @import("bounds.zig");
const bloom = @import("bloom.zig");
const storage = @import("storage");
const assemble = @import("assemble.zig");
const Index = @import("index.zig").Index;
const Range = @import("index.zig").Range;
const column = @import("column.zig");
const format = @import("format.zig");
const schema = @import("schema.zig");
const thrift = @import("thrift.zig");
const Batch = columnar.Batch;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No Parquet file, or not all of it.
    NotParquet,
    /// The file, or a column asked for, is encrypted.
    Encrypted,
    /// The data of a column is in another file.
    UnsupportedExternalFile,
} || schema.Error || column.Error || assemble.Error || storage.Error;

/// The metadata of an open file.
pub const File = struct {
    object: storage.Object,
    arena: std.heap.ArenaAllocator,
    columns: []const schema.Column,
    row_groups: []const format.RowGroup,
    rows: u64,
    /// For each leaf whether its bounds have the order of its type
    ordered: []const bool,
    /// The stated size of a column leaves out a dictionary page's header
    sizes_too_small: bool,

    /// Reads the footer. `object` must stay open as long as the file is used.
    pub fn open(gpa: Allocator, object: storage.Object) Error!File {
        return openAs(gpa, object, .{});
    }

    pub const OpenOptions = struct {
        /// Bytes of which the file does not say what they are become text. Some
        /// old programs write text so.
        binary_as_string: bool = false,
    };

    pub fn openAs(gpa: Allocator, object: storage.Object, options: OpenOptions) Error!File {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();

        // Most footers fit in the first read
        const tail_size: usize = @intCast(@min(object.size, 64 << 10));
        if (tail_size < 12) return error.NotParquet;
        const tail = try arena.alloc(u8, tail_size);
        try object.read(&.{.{ .offset = object.size - tail_size, .buffer = tail }});
        const magic = tail[tail_size - 4 ..];
        if (std.mem.eql(u8, magic, "PARE")) return error.Encrypted;
        if (!std.mem.eql(u8, magic, "PAR1")) return error.NotParquet;
        const size = std.mem.readInt(u32, tail[tail_size - 8 ..][0..4], .little);
        if (size > object.size - 12) return error.NotParquet;
        var footer = tail[0 .. tail_size - 8];
        if (size <= footer.len) {
            footer = footer[footer.len - size ..];
        } else {
            footer = try arena.alloc(u8, size);
            try object.read(&.{.{ .offset = object.size - 8 - size, .buffer = footer }});
        }

        var r: thrift.Reader = .{ .rest = footer };
        const meta = try r.read(arena, format.FileMetaData);
        const elements = try arena.dupe(format.SchemaElement, meta.schema);
        if (options.binary_as_string) for (elements) |*e| {
            if (e.type == .byte_array and e.logical_type == null and e.converted_type == null) e.converted_type = .utf8;
        };
        const columns = try schema.columns(arena, elements);
        const leaves = if (columns.len == 0) 0 else columns[columns.len - 1].first_leaf + columns[columns.len - 1].leaf_count;
        var rows: u64 = 0;
        for (meta.row_groups) |group| {
            if (group.columns.len != leaves) return error.Corrupt;
            rows = std.math.add(u64, rows, std.math.cast(u64, group.num_rows) orelse return error.Corrupt) catch return error.Corrupt;
        }
        const ordered = try arena.alloc(bool, leaves);
        for (ordered, 0..) |*o, i| o.* = if (meta.column_orders) |all| all.len == leaves and all[i].type_order != null else false;
        return .{ .object = object, .arena = arena_state, .ordered = ordered, .columns = columns, .row_groups = meta.row_groups, .rows = rows, .sizes_too_small = isOldParquetMr(meta.created_by orelse "") };
    }

    pub fn deinit(self: *File) void {
        self.arena.deinit();
    }

    /// What the file says about the values of a column in a row group
    pub const Facts = struct {
        rows: u64,
        nulls: ?u64 = null,
        /// None is smaller than the first or larger than the second. NaN is the
        /// largest number, and the second one unless there is none for sure.
        bounds: ?[2]types.Value = null,
        /// Both bounds are values of the column for sure, not only near them
        exact: bool = false,
    };

    /// Lists and structs have none.
    pub fn facts(self: *const File, group: usize, index: usize) Facts {
        const g = self.row_groups[group];
        const rows: u64 = @intCast(g.num_rows);
        const from = self.columns[index];
        if (from.leaf_count != 1) return .{ .rows = rows };
        const meta = g.columns[from.first_leaf].meta_data orelse return .{ .rows = rows };
        if (from.leaves.len != 1 or meta.type != from.leaves[0].physical) return .{ .rows = rows };
        return self.factsOf(index, rows, meta.statistics orelse return .{ .rows = rows });
    }

    /// The same for some of the rows, for which the file says this
    pub fn factsOf(self: *const File, index: usize, rows: u64, s: format.Statistics) Facts {
        var out: Facts = .{ .rows = rows };
        const from = self.columns[index];
        const node = from.node catch return out;
        if (from.leaves.len != 1) return out;
        const leaf = from.leaves[0];
        if (leaf.max_rep > 0 or leaf.max_def > 1 or !node.type.eql(leaf.type)) return out;
        if (s.null_count) |n| if (n >= 0 and n <= rows) {
            out.nulls = @intCast(n);
        };
        if (!self.ordered[from.first_leaf]) return out;
        const low = bounds.decode(leaf, s.min_value orelse return out, .min) orelse return out;
        var high = bounds.decode(leaf, s.max_value orelse return out, .max) orelse return out;
        const wrong = switch (low) {
            .float => |v| v > high.float,
            .bytes => |v| std.mem.order(u8, v, high.bytes) == .gt,
            .boolean => |v| v and !high.boolean,
            inline .int, .date, .micros => |v, tag| v > @field(high, @tagName(tag)),
            else => true,
        };
        if (wrong) return out;
        if (low == .float and s.nan_count != @as(?i64, 0)) high = .{ .float = std.math.nan(f64) };
        out.bounds = .{ low, high };
        out.exact = switch (leaf.type) {
            // NaN, and zeros with a sign
            .float32, .float64 => false,
            // Often cut, and old writers do not say so
            .string, .binary => s.is_min_value_exact == true and s.is_max_value_exact == true,
            // Nanoseconds are rounded
            .time, .timestamp, .timestamp_tz => leaf.unit != .nanos and s.is_min_value_exact != false and s.is_max_value_exact != false,
            else => s.is_min_value_exact != false and s.is_max_value_exact != false,
        };
        return out;
    }

    /// Which values a column of a row group may have
    pub const Filter = struct {
        leaf: schema.Leaf,
        blocks: []align(4) const u8,

        pub fn mayHave(f: Filter, value: types.Value) bool {
            var buffer: [16]u8 = undefined;
            return bloom.mayHave(f.blocks, bloom.hash(bounds.plain(&buffer, f.leaf, value) orelse return true));
        }
    };

    /// The bloom filter of a column. Null if there is none that can be used, or
    /// only one with more than `most` bytes.
    pub fn filter(self: *const File, arena: Allocator, group: usize, index: usize, most: u64) (storage.Error || Allocator.Error)!?Filter {
        const from = self.columns[index];
        if (from.leaves.len != 1 or from.leaves[0].max_rep > 0) return null;
        const leaf = from.leaves[0];
        const meta = self.row_groups[group].columns[from.first_leaf].meta_data orelse return null;
        if (meta.type != leaf.physical) return null;
        const start = std.math.cast(u64, meta.bloom_filter_offset orelse return null) orelse return null;
        if (start == 0 or start >= self.object.size) return null;
        // Old files do not say how long it is. A header has less than 32 bytes.
        const stated = std.math.cast(u64, meta.bloom_filter_length orelse 32) orelse return null;
        if (stated > most) return null;
        const first = try arena.alloc(u8, @intCast(@min(stated, self.object.size - start)));
        try self.object.read(&.{.{ .offset = start, .buffer = first }});
        var r: thrift.Reader = .{ .rest = first };
        const header = r.read(arena, format.BloomFilterHeader) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
        if (header.algorithm.first == null or header.hash.first == null or header.compression.first == null) return null;
        const size = std.math.cast(usize, header.num_bytes) orelse return null;
        const at = start + first.len - r.rest.len;
        if (size == 0 or size % 32 != 0 or size > most or size > self.object.size - at) return null;
        const blocks = try arena.alignedAlloc(u8, .@"4", size);
        const have = @min(size, r.rest.len);
        @memcpy(blocks[0..have], r.rest[0..have]);
        if (have < size) try self.object.read(&.{.{ .offset = at + have, .buffer = blocks[have..] }});
        return .{ .leaf = leaf, .blocks = blocks };
    }

    pub const Options = struct {
        /// Columns of the file, by position
        columns: []const usize,
        verify_checksums: bool = true,
        /// Only these rows, with the pages that have them. The index is of the
        /// same columns.
        some: ?struct {
            index: *const Index,
            rows: []const Range,
            /// Of the same row group, with pages that need not be fetched again
            earlier: ?*const RowGroup = null,
        } = null,
    };

    /// Fetches the chosen columns of a row group. The file must outlive the
    /// result.
    pub fn rowGroup(self: *const File, gpa: Allocator, index: usize, options: Options) Error!RowGroup {
        const group = self.row_groups[index];
        const rows = std.math.cast(usize, group.num_rows) orelse return error.Corrupt;
        const picked = try gpa.alloc(Picked, options.columns.len);
        var count: usize = 0;
        errdefer {
            for (picked[0..count]) |*p| p.deinit(gpa);
            gpa.free(picked);
        }
        const context = try gpa.create(compress.Context);
        context.* = .init(gpa);
        errdefer {
            context.deinit();
            gpa.destroy(context);
        }

        var ranges: std.ArrayList(storage.Range) = .empty;
        defer ranges.deinit(gpa);
        for (picked, options.columns) |*p, c| {
            const from = &self.columns[c];
            _ = try from.node;
            p.* = .{ .from = from, .leaves = try gpa.alloc(Picked.Leaf, from.leaf_count) };
            const nth = count;
            count += 1;
            const leaves = p.leaves;
            p.leaves.len = 0;
            // The slice grows with what is ready, so that an error frees just that
            for (from.leaves, leaves, group.columns[from.first_leaf..][0..from.leaf_count], 0..) |leaf, *ready, chunk, l| {
                const meta, const offset, const size = try self.locate(chunk);
                if (meta.type != leaf.physical) return error.Corrupt;
                if (options.some) |some| {
                    ready.* = try pickPages(gpa, context, leaf, meta, offset, some.index, some.index.columns[nth][l], some.rows, if (some.earlier) |e| e.leafOf(from, l) else null, &ranges, options.verify_checksums);
                    p.leaves.len += 1;
                    continue;
                }
                const bytes = try columnar.allocUnfilled(gpa, u8, null, size);
                errdefer columnar.freeUnfilled(gpa, bytes);
                try ranges.append(gpa, .{ .offset = offset, .buffer = bytes });
                ready.* = .{
                    .chunk = bytes,
                    .reader = try .init(gpa, context, leaf, meta, bytes, options.verify_checksums),
                    .output = .{ .gpa = gpa, .arena = gpa },
                };
                p.leaves.len += 1;
            }
        }
        const wanted = try gpa.dupe(Range, if (options.some) |some| some.rows else &.{.{ .from = 0, .to = rows }});
        errdefer gpa.free(wanted);
        var bytes: u64 = 0;
        for (ranges.items) |r| bytes += r.buffer.len;
        try self.object.read(ranges.items);
        if (options.some != null) {
            ranges.clearRetainingCapacity();
            for (picked) |*p| for (p.leaves) |*leaf| if (leaf.late) |offset| {
                const size = leaf.chunk.len - leaf.reader.pages.rest.len;
                if (column.needDictionary(leaf.reader.pages)) {
                    leaf.late = null;
                    leaf.reader.pages = .{ .rest = leaf.chunk };
                    try ranges.append(gpa, .{ .offset = offset, .buffer = leaf.chunk[0..size] });
                    bytes += size;
                }
            };
            if (ranges.items.len > 0) try self.object.read(ranges.items);
        }
        return .{ .gpa = gpa, .context = context, .columns = picked, .wanted = wanted, .is_whole = options.some == null, .bytes = bytes };
    }

    /// The dictionary, and the pages that have one of the rows, one after the
    /// other
    fn pickPages(gpa: Allocator, context: *compress.Context, leaf: schema.Leaf, meta: format.ColumnMetaData, start: u64, index: *const Index, pages: []const format.PageLocation, wanted: []const Range, earlier: ?*const Picked.Leaf, ranges: *std.ArrayList(storage.Range), verify: bool) Error!Picked.Leaf {
        const before: usize = if (pages.len == 0) 0 else @intCast(@as(u64, @intCast(pages[0].offset)) - start);
        var chosen: std.ArrayList(usize) = .empty;
        defer chosen.deinit(gpa);
        var size = before;
        var r: usize = 0;
        for (pages, 0..) |page, i| {
            const has = index.rowsOf(pages, i);
            while (r < wanted.len and wanted[r].to <= has.from) r += 1;
            if (r == wanted.len) break;
            if (wanted[r].from >= has.to) continue;
            try chosen.append(gpa, i);
            size += @intCast(page.compressed_page_size);
        }
        const bytes = try columnar.allocUnfilled(gpa, u8, null, size);
        errdefer columnar.freeUnfilled(gpa, bytes);
        const page_rows = try gpa.alloc(u64, chosen.items.len);
        errdefer gpa.free(page_rows);
        // Rows of those pages that come before each range and after the one before it
        const skips = try gpa.alloc(u64, wanted.len);
        errdefer gpa.free(skips);
        @memset(skips, 0);
        const numbers = try gpa.dupe(usize, chosen.items);
        errdefer gpa.free(numbers);

        // A large dictionary waits until a page is there that uses it
        const has_dictionary = if (earlier) |e| e.late == null else false;
        const is_late = !has_dictionary and before > late_dictionary and chosen.items.len > 0 and someWithout(meta);
        if (has_dictionary) @memcpy(bytes[0..before], earlier.?.chunk[0..before]) else if (before > 0 and !is_late) try ranges.append(gpa, .{ .offset = start, .buffer = bytes[0..before] });
        var at = before;
        for (chosen.items, page_rows) |i, *n| {
            const length: usize = @intCast(pages[i].compressed_page_size);
            if (if (earlier) |e| e.page(pages, before, i) else null) |known| {
                @memcpy(bytes[at..][0..length], known);
            } else try ranges.append(gpa, .{ .offset = @intCast(pages[i].offset), .buffer = bytes[at..][0..length] });
            at += length;
            const has = index.rowsOf(pages, i);
            n.* = has.to - has.from;
            var done: u64 = 0;
            for (wanted, skips) |w, *skip| {
                const from = @max(has.from, done);
                const to = @min(has.to, w.from);
                if (to > from) skip.* += to - from;
                done = w.to;
                if (done >= has.to) break;
            }
        }
        var reader: column.Reader = try .init(gpa, context, leaf, meta, bytes, verify);
        reader.page_rows = page_rows;
        if (is_late) reader.pages = .{ .rest = bytes[before..] };
        return .{ .chosen = numbers, .late = if (is_late) start else null, .chunk = bytes, .reader = reader, .output = .{ .gpa = gpa, .arena = gpa }, .page_rows = page_rows, .skips = skips };
    }

    /// Bytes that are worth another request
    const late_dictionary = 64 << 10;

    /// Whether the file says that it has pages that do not use the dictionary
    fn someWithout(meta: format.ColumnMetaData) bool {
        for (meta.encoding_stats orelse return false) |s| {
            const has_data = s.page_type == .data_page or s.page_type == .data_page_v2;
            if (has_data and s.count > 0 and !column.usesDictionary(s.encoding)) return true;
        }
        return false;
    }

    pub fn locate(self: *const File, chunk: format.ColumnChunk) Error!struct { format.ColumnMetaData, u64, usize } {
        if (chunk.crypto_metadata != null) return error.Encrypted;
        if (chunk.file_path != null) return error.UnsupportedExternalFile;
        const meta = chunk.meta_data orelse return error.Corrupt;
        var start = meta.data_page_offset;
        // Some writers put 0 when there is no dictionary
        if (meta.dictionary_page_offset) |at| if (at > 0 and at < start) {
            start = at;
        };
        const offset = std.math.cast(u64, start) orelse return error.Corrupt;
        var size = std.math.cast(usize, meta.total_compressed_size) orelse return error.Corrupt;
        if (offset > self.object.size or size > self.object.size - offset) return error.Corrupt;
        if (self.sizes_too_small) size = @intCast(@min(size + 100, self.object.size - offset));
        return .{ meta, offset, size };
    }
};

/// parquet-mr before 1.2.9, see PARQUET-816. The first versions gave no number.
fn isOldParquetMr(created_by: []const u8) bool {
    const name = "parquet-mr";
    if (!std.mem.startsWith(u8, created_by, name)) return false;
    const prefix = name ++ " version ";
    if (!std.mem.startsWith(u8, created_by, prefix)) return true;
    var numbers = std.mem.tokenizeAny(u8, created_by[prefix.len..], ".- ");
    var version: [3]u32 = undefined;
    for (&version) |*n| n.* = std.fmt.parseInt(u32, numbers.next() orelse return false, 10) catch return false;
    return std.mem.order(u32, &version, &.{ 1, 2, 9 }) == .lt;
}

test isOldParquetMr {
    for ([_][]const u8{ "parquet-mr", "parquet-mr version 1.2.8 (build x)", "parquet-mr version 0.9.10-SNAPSHOT" }) |old| try std.testing.expect(isOldParquetMr(old));
    for ([_][]const u8{ "", "parquet-mr version 1.2.9", "parquet-mr version 1.13.1 (build x)", "parquet-cpp version 1.0.0", "parquet-mr version x" }) |new| try std.testing.expect(!isOldParquetMr(new));
}

const Picked = struct {
    from: *const schema.Column,
    leaves: []Leaf,

    const Leaf = struct {
        chunk: []u8,
        reader: column.Reader,
        output: column.Output,
        /// Where the dictionary is, if it was not fetched with the pages
        late: ?u64 = null,
        // If only some pages were fetched:
        page_rows: []const u64 = &.{},
        /// Their numbers
        chosen: []const usize = &.{},
        /// Rows to leave out before each range
        skips: []const u64 = &.{},

        /// The bytes of a page, if they were fetched
        fn page(self: *const Leaf, pages: []const format.PageLocation, before: usize, wanted: usize) ?[]const u8 {
            var at = before;
            for (self.chosen) |i| {
                const length: usize = @intCast(pages[i].compressed_page_size);
                if (i == wanted) return self.chunk[at..][0..length];
                at += length;
            }
            return null;
        }
    };

    fn deinit(self: *Picked, gpa: Allocator) void {
        for (self.leaves) |*leaf| {
            columnar.freeUnfilled(gpa, leaf.chunk);
            gpa.free(leaf.page_rows);
            gpa.free(leaf.chosen);
            gpa.free(leaf.skips);
            leaf.reader.deinit();
            leaf.output.deinit();
        }
        gpa.free(self.leaves.ptr[0..self.from.leaf_count]);
    }
};

/// The chosen columns of one row group, compressed in memory and decoded batch
/// by batch. For one thread.
pub const RowGroup = struct {
    gpa: Allocator,
    context: *compress.Context,
    columns: []Picked,
    /// The ranges that are left
    wanted: []Range,
    /// The range that is read, and rows of it that were
    range: usize = 0,
    at: u64 = 0,
    is_whole: bool,
    /// That were fetched
    bytes: u64,
    /// After an error of `next`: the column it is about
    failed: ?[]const u8 = null,

    pub fn deinit(self: *RowGroup) void {
        for (self.columns) |*p| p.deinit(self.gpa);
        self.gpa.free(self.columns);
        self.gpa.free(self.wanted);
        self.context.deinit();
        self.gpa.destroy(self.context);
    }

    fn leafOf(self: *const RowGroup, from: *const schema.Column, leaf: usize) ?*const Picked.Leaf {
        return for (self.columns) |*p| {
            if (p.from == from) break &p.leaves[leaf];
        } else null;
    }

    /// The next rows, at most `max_rows`, or null after the last. The caller
    /// releases the batch. After an error there is nothing more to read.
    pub fn next(self: *RowGroup, max_rows: usize) (Error || Batch.FinishError)!?*Batch {
        std.debug.assert(max_rows > 0);
        while (self.range < self.wanted.len and self.at == self.wanted[self.range].to - self.wanted[self.range].from) {
            self.range += 1;
            self.at = 0;
        }
        if (self.range == self.wanted.len) return null;
        const range = self.wanted[self.range];
        const left: usize = @intCast(range.to - range.from - self.at);
        const rows = @min(left, max_rows);
        const batch: *Batch = try .create(self.gpa);
        errdefer batch.release();
        const arena = batch.allocator();
        const fields = try arena.alloc(columnar.Field, self.columns.len);
        const arrays = try arena.alloc(columnar.Array, self.columns.len);
        for (self.columns, fields, arrays) |*p, *field, *array| {
            errdefer self.failed = p.from.name;
            if (self.at == 0) for (p.leaves) |*leaf| if (leaf.skips.len > 0) try skipRows(self.gpa, leaf, leaf.skips[self.range], max_rows);
            array.* = try readColumn(self.gpa, arena, p, rows, self.is_whole and rows == left);
            const node = &(p.from.node catch unreachable);
            field.* = .{ .name = p.from.name, .type = node.type, .nullable = node.nullable };
        }
        try batch.finish(fields, arrays, rows);
        self.at += rows;
        return batch;
    }

    fn skipRows(gpa: Allocator, leaf: *Picked.Leaf, count: u64, max_rows: usize) Error!void {
        if (count == 0) return;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var left = count;
        while (left > 0) {
            const n: usize = @intCast(@min(left, @max(max_rows, 1024)));
            leaf.output.reset(arena.allocator());
            try leaf.reader.read(n, &leaf.output);
            _ = arena.reset(.retain_capacity);
            left -= n;
        }
    }

    fn readColumn(gpa: Allocator, arena: Allocator, p: *Picked, rows: usize, last: bool) Error!columnar.Array {
        const outputs = try gpa.alloc(column.Output, p.leaves.len);
        defer gpa.free(outputs);
        for (p.leaves, outputs) |*leaf, *output| {
            leaf.output.reset(arena);
            try leaf.reader.read(rows, &leaf.output);
            if (last and !leaf.reader.done()) return error.RowCountMismatch;
            output.* = leaf.output; // to look at only
        }
        const array = try assemble.build(arena, &(p.from.node catch unreachable), outputs, p.from.first_leaf);
        if (array.length != rows) return error.Corrupt;
        return array;
    }
};
