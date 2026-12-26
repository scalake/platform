//! What tests/interop.py calls. Results are JSON.

const std = @import("std");
const markdown = @import("markdown");
const storage = @import("storage");
const gpa = std.heap.smp_allocator;

fn give(out: *std.Io.Writer.Allocating, bytes: *[*]const u8, len: *usize) void {
    const all = out.toOwnedSlice() catch @panic("OOM");
    bytes.* = all.ptr;
    len.* = all.len;
}

export fn parse(source: [*]const u8, size: usize, bytes: *[*]const u8, len: *usize) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const document = markdown.block.parse(arena.allocator(), source[0..size], 1) catch @panic("OOM");
    var out: std.Io.Writer.Allocating = .init(gpa);
    std.json.Stringify.value(document, .{}, &out.writer) catch @panic("OOM");
    give(&out, bytes, len);
}

export fn yaml(source: [*]const u8, size: usize, bytes: *[*]const u8, len: *usize) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const result = markdown.yaml.toJson(arena.allocator(), source[0..size]) catch @panic("OOM");
    var out: std.Io.Writer.Allocating = .init(gpa);
    switch (result) {
        .json => |json| out.writer.writeAll(json) catch @panic("OOM"),
        .fault => |fault| std.json.Stringify.value(.{ fault.line, fault.reason }, .{}, &out.writer) catch @panic("OOM"),
    }
    give(&out, bytes, len);
}

/// Counts what is allocated.
const Counting = struct {
    now: usize = 0,
    peak: usize = 0,

    fn allocator(self: *Counting) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = release } };
    }
    fn change(self: *Counting, old: usize, new: usize) void {
        self.now = self.now - old + new;
        self.peak = @max(self.peak, self.now);
    }
    fn alloc(context: *anyopaque, n: usize, alignment: std.mem.Alignment, address: usize) ?[*]u8 {
        const result = gpa.rawAlloc(n, alignment, address) orelse return null;
        change(@ptrCast(@alignCast(context)), 0, n);
        return result;
    }
    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, n: usize, address: usize) bool {
        if (!gpa.rawResize(memory, alignment, n, address)) return false;
        change(@ptrCast(@alignCast(context)), memory.len, n);
        return true;
    }
    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, n: usize, address: usize) ?[*]u8 {
        const result = gpa.rawRemap(memory, alignment, n, address) orelse return null;
        change(@ptrCast(@alignCast(context)), memory.len, n);
        return result;
    }
    fn release(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, address: usize) void {
        gpa.rawFree(memory, alignment, address);
        change(@ptrCast(@alignCast(context)), memory.len, 0);
    }
};

/// Scans a folder and gives counts, sums and the most memory in use.
export fn scan(path: [*:0]const u8, pattern: [*:0]const u8, batch_files: usize, bytes: *[*]const u8, len: *usize) void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    scanInner(std.mem.span(path), std.mem.span(pattern), batch_files, &out) catch |err| {
        out.clearRetainingCapacity();
        std.json.Stringify.value(@errorName(err), .{}, &out.writer) catch @panic("OOM");
    };
    give(&out, bytes, len);
}

fn scanInner(path: []const u8, pattern: []const u8, batch_files: usize, out: *std.Io.Writer.Allocating) !void {
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer dir.close(io);
    var counting: Counting = .{};
    const counted = counting.allocator();
    var local: storage.Local = try .init(counted, io, dir, .{});
    defer local.deinit();
    var source: markdown.Source = try .open(counted, local.storage(), pattern, .{ .batch_files = batch_files });
    defer source.deinit();
    const after_open = counting.peak;

    var rows: usize = 0;
    var errors: usize = 0;
    var number_sum: i128 = 0;
    var elements: [3]usize = @splat(0);
    var body: usize = 0;
    while (try source.next()) |batch| {
        defer batch.release();
        rows += batch.length;
        for (batch.fields, batch.columns) |field, column| for (0..batch.length) |row| {
            if (column.isNull(row)) continue;
            if (std.mem.eql(u8, field.name, "error")) errors += 1;
            if (std.mem.eql(u8, field.name, "number")) number_sum += column.value(.int64, row);
            if (std.mem.eql(u8, field.name, "body")) body += column.value(.string, row).len;
            for ([_][]const u8{ "headings", "links", "code_blocks" }, &elements) |name, *n| {
                if (std.mem.eql(u8, field.name, name)) n.* += column.elements(row).length;
            }
        };
    }
    var types: [32][]const u8 = undefined;
    for (source.columns, types[0..source.columns.len]) |column, *t| t.* = @tagName(column.type);
    try std.json.Stringify.value(.{
        .rows = rows,
        .errors = errors,
        .number_sum = number_sum,
        .elements = elements,
        .body = body,
        .types = types[0..source.columns.len],
        .peak_open = after_open,
        .peak = counting.peak,
    }, .{}, &out.writer);
}

export fn free(bytes: [*]const u8, len: usize) void {
    gpa.free(bytes[0..len]);
}
