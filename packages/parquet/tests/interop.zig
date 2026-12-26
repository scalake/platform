//! What tests/interop.py calls. Errors come back as their names.

const std = @import("std");
const columnar = @import("columnar");
const parquet = @import("parquet");
const memory = @import("storage").memory;
const c = columnar.c_data;
const gpa = std.heap.smp_allocator;

const Open = struct {
    bytes: []const u8,
    file: parquet.File,
    group: usize = 0,
    rows: ?parquet.RowGroup = null,
    column: [1]usize,
    all: []usize,
    max_rows: usize,
};

/// Opens a file to read one column, or all if `column` is negative.
export fn open(bytes: [*]const u8, len: usize, column: i64, max_rows: usize, out: **Open) ?[*:0]const u8 {
    openInner(bytes[0..len], column, max_rows, out) catch |err| return @errorName(err);
    return null;
}

fn openInner(bytes: []const u8, column: i64, max_rows: usize, out: **Open) !void {
    const self = try gpa.create(Open);
    errdefer gpa.destroy(self);
    self.* = .{ .bytes = bytes, .file = undefined, .column = undefined, .all = undefined, .max_rows = max_rows };
    self.file = try .open(gpa, memory.object(&self.bytes));
    self.all = try gpa.alloc(usize, if (column < 0) self.file.columns.len else 1);
    for (self.all, 0..) |*n, i| n.* = if (column < 0) i else @intCast(column);
    out.* = self;
}

export fn column_count(self: *Open) usize {
    return self.file.columns.len;
}

/// "end" after the last batch.
export fn next(self: *Open, schema: *c.ArrowSchema, array: *c.ArrowArray) ?[*:0]const u8 {
    const batch = (nextInner(self) catch |err| return @errorName(err)) orelse return "end";
    defer batch.release();
    c.exportBatch(batch, schema, array) catch |err| return @errorName(err);
    return null;
}

fn nextInner(self: *Open) !?*columnar.Batch {
    while (true) {
        if (self.rows) |*rows| {
            if (try rows.next(self.max_rows)) |batch| return batch;
            rows.deinit();
            self.rows = null;
        }
        if (self.group == self.file.row_groups.len) return null;
        self.rows = try self.file.rowGroup(gpa, self.group, .{ .columns = self.all });
        self.group += 1;
    }
}

export fn close(self: *Open) void {
    if (self.rows) |*rows| rows.deinit();
    gpa.free(self.all);
    self.file.deinit();
    gpa.destroy(self);
}

const Writing = struct {
    out: std.Io.Writer.Allocating,
    writer: ?parquet.Writer = null,
    options: Options,
    blooms: []const usize,

    const Options = extern struct { codec: u32, dictionary: bool, page_rows: usize, page_bytes: usize, dictionary_bytes: usize, group_rows: usize };
};

export fn writer_create(options: *const Writing.Options, blooms: [*]const usize, bloom_count: usize) ?*Writing {
    const self = gpa.create(Writing) catch return null;
    self.* = .{ .out = .init(gpa), .options = options.*, .blooms = gpa.dupe(usize, blooms[0..bloom_count]) catch return null };
    return self;
}

export fn writer_write(self: *Writing, schema: *c.ArrowSchema, array: *c.ArrowArray) ?[*:0]const u8 {
    writeInner(self, schema, array) catch |err| return @errorName(err);
    return null;
}

fn writeInner(self: *Writing, schema: *c.ArrowSchema, array: *c.ArrowArray) !void {
    const batch = try c.importBatch(gpa, schema, array);
    defer batch.release();
    if (self.writer == null) self.writer = try .init(gpa, &self.out.writer, batch.fields, .{
        .pages = .{
            .codec = @enumFromInt(self.options.codec),
            .dictionary = self.options.dictionary,
            .page_rows = self.options.page_rows,
            .page_bytes = self.options.page_bytes,
            .dictionary_bytes = self.options.dictionary_bytes,
        },
        .row_group_rows = self.options.group_rows,
        .bloom_filters = self.blooms,
    });
    try self.writer.?.write(batch);
}

export fn writer_finish(self: *Writing, bytes: *[*]const u8, len: *usize) ?[*:0]const u8 {
    self.writer.?.finish() catch |err| return @errorName(err);
    bytes.* = self.out.written().ptr;
    len.* = self.out.written().len;
    return null;
}

export fn writer_close(self: *Writing) void {
    if (self.writer) |*writer| writer.deinit();
    self.out.deinit();
    gpa.free(self.blooms);
    gpa.destroy(self);
}
