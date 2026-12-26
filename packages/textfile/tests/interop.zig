//! What tests/interop.py calls. Errors come back as their names.

const std = @import("std");
const columnar = @import("columnar");
const textfile = @import("textfile");
const memory = @import("storage").memory;
const c = columnar.c_data;
const gpa = std.heap.smp_allocator;

const Options = extern struct { header: bool, delimiter: u8, escape: u8, chunk: usize, max_rejects: u64 };

const Open = struct {
    bytes: []const u8,
    reader: union(enum) { csv: textfile.csv.Reader, json: textfile.json.Reader },
    rejects: std.Io.Writer.Allocating = .init(gpa),
};

/// `schema` and `array` are an empty batch with the wanted columns, or null.
export fn open(bytes: [*]const u8, len: usize, is_csv: bool, o: *const Options, schema: ?*c.ArrowSchema, array: ?*c.ArrowArray, out: **Open) ?[*:0]const u8 {
    openInner(bytes[0..len], is_csv, o, schema, array, out) catch |err| return @errorName(err);
    return null;
}

fn openInner(bytes: []const u8, is_csv: bool, o: *const Options, schema: ?*c.ArrowSchema, array: ?*c.ArrowArray, out: **Open) !void {
    const given = if (schema) |s| try c.importBatch(gpa, s, array.?) else null;
    defer if (given) |batch| batch.release();
    const columns = if (given) |batch| batch.fields else null;
    const self = try gpa.create(Open);
    errdefer gpa.destroy(self);
    self.bytes = bytes;
    self.rejects = .init(gpa);
    const object = memory.object(&self.bytes);
    self.reader = if (is_csv) .{ .csv = try .open(gpa, object, .{
        .columns = columns,
        .header = o.header,
        .delimiter = o.delimiter,
        .escape = o.escape,
        .chunk = o.chunk,
        .max_rejects = o.max_rejects,
    }) } else .{ .json = try .open(gpa, object, .{ .columns = columns, .chunk = o.chunk, .max_rejects = o.max_rejects }) };
    out.* = self;
}

/// "end" after the last batch. `rejects` gets a line for each bad row.
export fn next(self: *Open, schema: *c.ArrowSchema, array: *c.ArrowArray, rejects: *[*]const u8, len: *usize) ?[*:0]const u8 {
    const batch = (nextInner(self) catch |err| return @errorName(err)) orelse return "end";
    defer batch.release();
    rejects.* = self.rejects.written().ptr;
    len.* = self.rejects.written().len;
    c.exportBatch(batch, schema, array) catch |err| return @errorName(err);
    return null;
}

fn nextInner(self: *Open) !?*columnar.Batch {
    self.rejects.clearRetainingCapacity();
    switch (self.reader) {
        inline else => |*reader| {
            const batch = try reader.next(1000);
            for (reader.rejects.list.items) |r| {
                try self.rejects.writer.print("{d} {d} {d} {d} {t}\n", .{ r.line, r.offset, r.length, if (r.column) |n| @as(i64, @intCast(n)) else -1, r.reason });
            }
            return batch;
        },
    }
}

export fn close(self: *Open) void {
    switch (self.reader) {
        inline else => |*reader| reader.deinit(),
    }
    self.rejects.deinit();
    gpa.destroy(self);
}

export fn write(schema: *c.ArrowSchema, array: *c.ArrowArray, is_csv: bool, delimiter: u8, bytes: *[*]u8, len: *usize) ?[*:0]const u8 {
    const all = writeInner(schema, array, is_csv, delimiter) catch |err| return @errorName(err);
    bytes.* = all.ptr;
    len.* = all.len;
    return null;
}

fn writeInner(schema: *c.ArrowSchema, array: *c.ArrowArray, is_csv: bool, delimiter: u8) ![]u8 {
    const batch = try c.importBatch(gpa, schema, array);
    defer batch.release();
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    if (is_csv) {
        var writer: textfile.write.Csv = .{ .gpa = gpa, .out = &out.writer, .options = .{ .delimiter = delimiter } };
        try writer.write(batch);
    } else {
        var writer: textfile.write.Json = .{ .gpa = gpa, .out = &out.writer };
        try writer.write(batch);
    }
    return out.toOwnedSlice();
}

export fn free(bytes: [*]u8, len: usize) void {
    gpa.free(bytes[0..len]);
}
