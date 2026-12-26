const std = @import("std");
const columnar = @import("columnar");
const compress = @import("compress");
const types = @import("types");
const bounds = @import("bounds.zig");
const storage = @import("storage");
const assemble = @import("assemble.zig");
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
    };

    /// Lists and structs have none.
    pub fn facts(self: *const File, group: usize, index: usize) Facts {
        const g = self.row_groups[group];
        var out: Facts = .{ .rows = @intCast(g.num_rows) };
        const from = self.columns[index];
        const node = from.node catch return out;
        if (from.leaves.len != 1) return out;
        const leaf = from.leaves[0];
        if (leaf.max_rep > 0 or leaf.max_def > 1 or !node.type.eql(leaf.type)) return out;
        const meta = g.columns[from.first_leaf].meta_data orelse return out;
        if (meta.type != leaf.physical) return out;
        const s = meta.statistics orelse return out;
        if (s.null_count) |n| if (n >= 0 and n <= g.num_rows) {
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
        return out;
    }

    pub const Options = struct {
        /// Columns of the file, by position
        columns: []const usize,
        verify_checksums: bool = true,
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
            count += 1;
            const leaves = p.leaves;
            p.leaves.len = 0;
            // The slice grows with what is ready, so that an error frees just that
            for (from.leaves, leaves, group.columns[from.first_leaf..][0..from.leaf_count]) |leaf, *ready, chunk| {
                const meta, const offset, const size = try self.locate(chunk);
                if (meta.type != leaf.physical) return error.Corrupt;
                const bytes = try gpa.alloc(u8, size);
                errdefer gpa.free(bytes);
                try ranges.append(gpa, .{ .offset = offset, .buffer = bytes });
                ready.* = .{
                    .chunk = bytes,
                    .reader = try .init(gpa, context, leaf, meta, bytes, options.verify_checksums),
                    .output = .{ .gpa = gpa, .arena = gpa },
                };
                p.leaves.len += 1;
            }
        }
        try self.object.read(ranges.items);
        return .{ .gpa = gpa, .context = context, .columns = picked, .rows_left = rows };
    }

    fn locate(self: *const File, chunk: format.ColumnChunk) Error!struct { format.ColumnMetaData, u64, usize } {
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
    };

    fn deinit(self: *Picked, gpa: Allocator) void {
        for (self.leaves) |*leaf| {
            gpa.free(leaf.chunk);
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
    rows_left: usize,
    /// After an error of `next`: the column it is about
    failed: ?[]const u8 = null,

    pub fn deinit(self: *RowGroup) void {
        for (self.columns) |*p| p.deinit(self.gpa);
        self.gpa.free(self.columns);
        self.context.deinit();
        self.gpa.destroy(self.context);
    }

    /// The next rows, at most `max_rows`, or null after the last. The caller
    /// releases the batch. After an error there is nothing more to read.
    pub fn next(self: *RowGroup, max_rows: usize) (Error || Batch.FinishError)!?*Batch {
        std.debug.assert(max_rows > 0);
        if (self.rows_left == 0) return null;
        const rows = @min(self.rows_left, max_rows);
        const batch: *Batch = try .create(self.gpa);
        errdefer batch.release();
        const arena = batch.allocator();
        const fields = try arena.alloc(columnar.Field, self.columns.len);
        const arrays = try arena.alloc(columnar.Array, self.columns.len);
        for (self.columns, fields, arrays) |*p, *field, *array| {
            errdefer self.failed = p.from.name;
            array.* = try readColumn(self.gpa, arena, p, rows, rows == self.rows_left);
            const node = &(p.from.node catch unreachable);
            field.* = .{ .name = p.from.name, .type = node.type, .nullable = node.nullable };
        }
        try batch.finish(fields, arrays, rows);
        self.rows_left -= rows;
        return batch;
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
