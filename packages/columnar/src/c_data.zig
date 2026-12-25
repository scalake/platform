//! The Arrow C data interface: batches change hands inside one process without
//! copying. https://arrow.apache.org/docs/format/CDataInterface.html

const std = @import("std");
const array = @import("array.zig");
const Array = array.Array;
const Type = array.Type;
const View = array.View;
const Batch = @import("batch.zig").Batch;
const Field = @import("batch.zig").Field;
const Allocator = std.mem.Allocator;

pub const ArrowSchema = extern struct {
    format: [*:0]const u8,
    name: ?[*:0]const u8 = null,
    metadata: ?[*]const u8 = null,
    flags: i64 = 0,
    n_children: i64 = 0,
    children: ?[*]*ArrowSchema = null,
    dictionary: ?*ArrowSchema = null,
    release: ?*const fn (*ArrowSchema) callconv(.c) void,
    private_data: ?*anyopaque = null,

    const nullable: i64 = 2;
};

pub const ArrowArray = extern struct {
    length: i64,
    null_count: i64,
    offset: i64 = 0,
    n_buffers: i64,
    n_children: i64 = 0,
    buffers: ?[*]const ?*const anyopaque,
    children: ?[*]*ArrowArray = null,
    dictionary: ?*ArrowArray = null,
    release: ?*const fn (*ArrowArray) callconv(.c) void,
    private_data: ?*anyopaque = null,
};

const formats = std.enums.directEnumArray(Type, [:0]const u8, 0, .{
    .boolean = "b",
    .int8 = "c",
    .int16 = "s",
    .int32 = "i",
    .int64 = "l",
    .uint8 = "C",
    .uint16 = "S",
    .uint32 = "I",
    .uint64 = "L",
    .float32 = "f",
    .float64 = "g",
    .string = "vu",
    .binary = "vz",
});

fn typeOf(format: []const u8) ?Type {
    for (formats, 0..) |f, i| if (std.mem.eql(u8, f, format)) return @enumFromInt(i);
    return null;
}

// Export
//
// A consumer may move a child out and release the parent, so every node has its
// own arena and every array node its own reference to the batch.

/// Hands out a batch as a struct array. The caller keeps its own reference.
/// On error nothing is written that needs releasing.
pub fn exportBatch(batch: *Batch, schema: *ArrowSchema, out: *ArrowArray) Allocator.Error!void {
    schema.* = try exportSchema(batch);
    errdefer schema.release.?(schema);
    out.* = try exportStruct(batch);
}

const SchemaNode = struct { arena: std.heap.ArenaAllocator };

fn schemaNode(gpa: Allocator) Allocator.Error!*SchemaNode {
    const node = try gpa.create(SchemaNode);
    node.* = .{ .arena = .init(gpa) };
    return node;
}

fn exportSchema(batch: *const Batch) Allocator.Error!ArrowSchema {
    const node = try schemaNode(batch.gpa);
    errdefer releaseSchemaNode(node);
    const arena = node.arena.allocator();

    const children = try arena.alloc(*ArrowSchema, batch.fields.len);
    var done: usize = 0;
    errdefer for (children[0..done]) |child| child.release.?(child);
    for (children, batch.fields) |*child, field| {
        child.* = try arena.create(ArrowSchema);
        child.*.* = try exportField(batch.gpa, field);
        done += 1;
    }
    return .{
        .format = "+s",
        .name = "",
        .metadata = if (batch.metadata) |m| (try arena.dupe(u8, m)).ptr else null,
        .n_children = @intCast(children.len),
        .children = children.ptr,
        .release = releaseSchema,
        .private_data = node,
    };
}

fn exportField(gpa: Allocator, field: Field) Allocator.Error!ArrowSchema {
    const node = try schemaNode(gpa);
    errdefer releaseSchemaNode(node);
    const arena = node.arena.allocator();
    return .{
        .format = formats[@intFromEnum(field.type)],
        .name = try arena.dupeZ(u8, field.name),
        .metadata = if (field.metadata) |m| (try arena.dupe(u8, m)).ptr else null,
        .flags = if (field.nullable) ArrowSchema.nullable else 0,
        .release = releaseSchema,
        .private_data = node,
    };
}

fn releaseSchemaNode(node: *SchemaNode) void {
    const gpa = node.arena.child_allocator;
    node.arena.deinit();
    gpa.destroy(node);
}

fn releaseSchema(schema: *ArrowSchema) callconv(.c) void {
    for (childrenOf(ArrowSchema, schema)) |child| if (child.release) |release| release(child);
    schema.release = null;
    releaseSchemaNode(@ptrCast(@alignCast(schema.private_data.?)));
}

const ArrayNode = struct { arena: std.heap.ArenaAllocator, batch: *Batch };

fn arrayNode(batch: *Batch) Allocator.Error!*ArrayNode {
    const node = try batch.gpa.create(ArrayNode);
    node.* = .{ .arena = .init(batch.gpa), .batch = batch.retain() };
    return node;
}

fn exportStruct(batch: *Batch) Allocator.Error!ArrowArray {
    const node = try arrayNode(batch);
    errdefer releaseArrayNode(node);
    const arena = node.arena.allocator();

    const children = try arena.alloc(*ArrowArray, batch.columns.len);
    var done: usize = 0;
    errdefer for (children[0..done]) |child| child.release.?(child);
    for (children, batch.columns) |*child, column| {
        child.* = try arena.create(ArrowArray);
        child.*.* = try exportColumn(batch, column);
        done += 1;
    }
    const buffers = try arena.alloc(?*const anyopaque, 1);
    buffers[0] = null;
    return .{
        .length = @intCast(batch.length),
        .null_count = 0,
        .n_buffers = 1,
        .buffers = buffers.ptr,
        .n_children = @intCast(children.len),
        .children = children.ptr,
        .release = releaseArray,
        .private_data = node,
    };
}

fn exportColumn(batch: *Batch, column: Array) Allocator.Error!ArrowArray {
    const node = try arrayNode(batch);
    errdefer releaseArrayNode(node);
    const arena = node.arena.allocator();

    // Views carry their blocks, then one buffer with the length of each block
    const extra = if (column.type.isView()) column.blocks.len + 1 else 0;
    const buffers = try arena.alloc(?*const anyopaque, 2 + extra);
    buffers[0] = column.validity;
    buffers[1] = column.data;
    if (extra > 0) {
        const lengths = try arena.alloc(i64, column.blocks.len);
        for (column.blocks, lengths, buffers[2..][0..lengths.len]) |block, *length, *buffer| {
            length.* = @intCast(block.len);
            buffer.* = block.ptr;
        }
        buffers[buffers.len - 1] = lengths.ptr;
    }
    return .{
        .length = @intCast(column.length),
        .null_count = @intCast(column.null_count),
        .offset = if (column.length == 0) 0 else @intCast(column.offset),
        .n_buffers = @intCast(buffers.len),
        .buffers = buffers.ptr,
        .release = releaseArray,
        .private_data = node,
    };
}

fn releaseArrayNode(node: *ArrayNode) void {
    const batch = node.batch;
    const gpa = node.arena.child_allocator;
    node.arena.deinit();
    gpa.destroy(node);
    batch.release();
}

fn releaseArray(out: *ArrowArray) callconv(.c) void {
    for (childrenOf(ArrowArray, out)) |child| if (child.release) |release| release(child);
    out.release = null;
    releaseArrayNode(@ptrCast(@alignCast(out.private_data.?)));
}

fn childrenOf(comptime T: type, node: *const T) []const *T {
    if (node.n_children <= 0) return &.{};
    return (node.children orelse return &.{})[0..@intCast(node.n_children)];
}

// Import

pub const ImportError = error{
    /// The structs break the rules of the interface.
    InvalidArray,
    /// The schema and the array describe different shapes.
    SchemaMismatch,
    /// A type Scalake does not have.
    UnsupportedType,
    /// Dictionary-encoded columns.
    UnsupportedDictionary,
    /// Rows that are null as a whole.
    UnsupportedNullRows,
    /// A buffer that does not start on the boundary its type needs.
    MisalignedBuffer,
    /// A view that points outside its blocks.
    InvalidView,
    /// Text that is not UTF-8.
    InvalidText,
} || Batch.FinishError;

/// Takes over a struct array as a batch. On success both structs are consumed.
/// On error they still belong to the caller, untouched.
pub fn importBatch(gpa: Allocator, schema: *ArrowSchema, in: *ArrowArray) ImportError!*Batch {
    if (schema.release == null or in.release == null) return error.InvalidArray;
    if (!std.mem.eql(u8, std.mem.span(schema.format), "+s")) return error.UnsupportedType;
    if (schema.n_children != in.n_children) return error.SchemaMismatch;
    const length = try count(in.length);
    const offset = try count(in.offset);

    const batch = try Batch.create(gpa);
    errdefer batch.release();
    const arena = batch.allocator();

    if (try validityOf(in)) |validity| {
        if (array.countUnset(validity, offset, length) != 0) return error.UnsupportedNullRows;
    }

    const field_schemas = childrenOf(ArrowSchema, schema);
    const children = childrenOf(ArrowArray, in);
    if (field_schemas.len != try count(schema.n_children) or children.len != field_schemas.len) return error.InvalidArray;

    const fields = try arena.alloc(Field, children.len);
    const columns = try arena.alloc(Array, children.len);
    for (field_schemas, children, fields, columns) |field_schema, child, *field, *column| {
        if (field_schema.dictionary != null) return error.UnsupportedDictionary;
        field.* = .{
            .name = if (field_schema.name) |name| std.mem.span(name) else "",
            .type = typeOf(std.mem.span(field_schema.format)) orelse return error.UnsupportedType,
            .nullable = field_schema.flags & ArrowSchema.nullable != 0,
            .metadata = try metadataOf(field_schema),
        };
        column.* = try importColumn(arena, field.type, child, offset, length);
    }
    try batch.finish(fields, columns, length);
    if (try metadataOf(schema)) |m| batch.metadata = try arena.dupe(u8, m);

    // Nothing can fail any more, so ownership moves here
    batch.imported = in.*;
    in.release = null;
    schema.release.?(schema);
    return batch;
}

fn importColumn(arena: Allocator, t: Type, in: *const ArrowArray, parent_offset: usize, length: usize) ImportError!Array {
    const child_length = try count(in.length);
    const end = std.math.add(usize, parent_offset, length) catch return error.InvalidArray;
    if (child_length < end) return error.InvalidArray;
    const offset = std.math.add(usize, try count(in.offset), parent_offset) catch return error.InvalidArray;

    const n_buffers = try count(in.n_buffers);
    if (if (t.isView()) n_buffers < 3 else n_buffers != 2) return error.InvalidArray;
    const buffers = (in.buffers orelse return error.InvalidArray)[0..n_buffers];

    const validity = try validityOf(in);
    const null_count = if (validity) |v| array.countUnset(v, offset, length) else 0;
    var column: Array = .{
        .type = t,
        .length = length,
        .offset = offset,
        .null_count = null_count,
        .validity = if (null_count == 0) null else validity,
        .data = undefined,
    };
    if (buffers[1]) |data| {
        const needed: usize = switch (t) {
            .boolean => 1,
            else => @min(t.width().?, 8),
        };
        if (@intFromPtr(data) % needed != 0) return error.MisalignedBuffer;
        if (@intFromPtr(data) % 8 == 0) {
            column.data = @ptrCast(@alignCast(data));
        } else {
            // Legal for narrow types. Copying keeps one alignment everywhere.
            const size = t.dataSize(std.math.add(usize, offset, length) catch return error.InvalidArray);
            const copy = try arena.alignedAlloc(u8, array.alignment, @max(size, 1));
            const source: [*]const u8 = @ptrCast(data);
            @memcpy(copy[0..size], source[0..size]);
            column.data = copy.ptr;
        }
    } else {
        if (length != 0) return error.InvalidArray;
        const nothing = try arena.alignedAlloc(u8, array.alignment, array.alignment.toByteUnits());
        @memset(nothing, 0);
        column.data = nothing.ptr;
        column.offset = 0;
        column.validity = null;
    }
    if (t.isView()) {
        column.blocks = try importBlocks(arena, buffers[2..]);
        try checkViews(column);
    }
    return column;
}

fn importBlocks(arena: Allocator, buffers: []const ?*const anyopaque) ImportError![]const []const u8 {
    const blocks = try arena.alloc([]const u8, buffers.len - 1);
    if (blocks.len == 0) return blocks;
    const last = buffers[blocks.len] orelse return error.InvalidArray;
    if (@intFromPtr(last) % @alignOf(i64) != 0) return error.MisalignedBuffer;
    const lengths: [*]const i64 = @ptrCast(@alignCast(last));
    for (blocks, buffers[0..blocks.len], lengths) |*block, buffer, length| {
        const size = try count(length);
        const start: [*]const u8 = @ptrCast(buffer orelse {
            if (size != 0) return error.InvalidArray;
            block.* = &.{};
            continue;
        });
        block.* = start[0..size];
    }
    return blocks;
}

/// Reading a string never checks bounds in release builds, so every view is
/// checked once here. Null rows are skipped: their content is unspecified, and
/// no caller may read them from an imported column.
fn checkViews(column: Array) ImportError!void {
    for (column.views(), 0..) |*view, row| {
        if (column.isNull(row)) continue;
        if (view.len < 0) return error.InvalidView;
        const len: usize = @intCast(view.len);
        const bytes = if (view.isInline()) view.data.inlined[0..len] else long: {
            const ref = view.data.ref;
            if (ref.block < 0 or ref.offset < 0) return error.InvalidView;
            if (ref.block >= column.blocks.len) return error.InvalidView;
            const block = column.blocks[@intCast(ref.block)];
            const start: usize = @intCast(ref.offset);
            if (start > block.len or block.len - start < len) return error.InvalidView;
            const bytes = block[start..][0..len];
            // Comparisons trust the prefix
            if (!std.mem.eql(u8, bytes[0..4], &ref.prefix)) return error.InvalidView;
            break :long bytes;
        };
        if (column.type == .string and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidText;
    }
}

fn validityOf(in: *const ArrowArray) ImportError!?[*]const u8 {
    if (in.null_count == 0) return null;
    if (in.n_buffers < 1) return error.InvalidArray;
    const buffers = in.buffers orelse return error.InvalidArray;
    return @ptrCast(buffers[0] orelse {
        // -1 means "not counted", which without a bitmap is zero
        if (in.null_count > 0) return error.InvalidArray;
        return null;
    });
}

fn count(n: i64) ImportError!usize {
    return std.math.cast(usize, n) orelse error.InvalidArray;
}

/// The metadata has no length of its own. It is walked: a count of pairs, then
/// for each key and value a length and that many bytes.
fn metadataOf(schema: *const ArrowSchema) ImportError!?[]const u8 {
    const start = schema.metadata orelse return null;
    const pairs = std.mem.readInt(i32, start[0..4], .native);
    if (pairs < 0) return error.InvalidArray;
    var end: usize = 4;
    for (0..2 * @as(usize, @intCast(pairs))) |_| {
        const length = std.mem.readInt(i32, start[end..][0..4], .native);
        if (length < 0) return error.InvalidArray;
        end += 4 + @as(usize, @intCast(length));
    }
    return start[0..end];
}

const testing = std.testing;
const Builder = @import("builder.zig").Builder;

fn sample(gpa: Allocator) !*Batch {
    const batch = try Batch.create(gpa);
    errdefer batch.release();
    var ids: Builder(.int64) = .init(batch.allocator());
    var names: Builder(.string) = .init(batch.allocator());
    for (0..20) |i| {
        try ids.append(@intCast(i));
        if (i % 3 == 0) try names.appendNull() else try names.append("a name too long to be inline"[0 .. i + 8]);
    }
    try batch.finish(
        &.{ .{ .name = "id", .type = .int64, .nullable = false }, .{ .name = "name", .type = .string } },
        &.{ try ids.finish(), try names.finish() },
        20,
    );
    return batch;
}

fn roundTrip(gpa: Allocator) !void {
    const batch = try sample(gpa);
    defer batch.release();
    var schema: ArrowSchema = undefined;
    var exported: ArrowArray = undefined;
    try exportBatch(batch, &schema, &exported);
    errdefer {
        schema.release.?(&schema);
        exported.release.?(&exported);
    }
    const back = try importBatch(gpa, &schema, &exported);
    defer back.release();
    try testing.expect(schema.release == null and exported.release == null);
    try testing.expectEqual(batch.length, back.length);
    for (batch.fields, back.fields, batch.columns, back.columns) |f, g, a, b| {
        try testing.expectEqualDeep(f, g);
        try testing.expect(a.eql(b));
    }
}

test "a round trip keeps everything, and running out of memory anywhere leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, roundTrip, .{});
}

test "a child moved out outlives its parent and the batch" {
    const batch = try sample(testing.allocator);
    var schema: ArrowSchema = undefined;
    var exported: ArrowArray = undefined;
    try exportBatch(batch, &schema, &exported);
    batch.release();
    schema.release.?(&schema);

    var child = exported.children.?[0].*;
    exported.children.?[0].release = null;
    exported.release.?(&exported);

    const values: [*]const i64 = @ptrCast(@alignCast(child.buffers.?[1].?));
    try testing.expectEqual(19, values[19]);
    child.release.?(&child);
}

/// Exports the sample, lets `damage` change it, and expects the import to fail
/// with `expected` and leave both structs with the caller.
fn expectRefused(expected: anyerror, damage: *const fn (*ArrowSchema, *ArrowArray) void) !void {
    const batch = try sample(testing.allocator);
    defer batch.release();
    var schema: ArrowSchema = undefined;
    var exported: ArrowArray = undefined;
    try exportBatch(batch, &schema, &exported);
    const release_schema = schema.release.?;
    const release_array = exported.release.?;
    const n_children = exported.n_children;
    defer {
        exported.n_children = n_children;
        release_schema(&schema);
        release_array(&exported);
    }
    damage(&schema, &exported);
    try testing.expectError(expected, importBatch(testing.allocator, &schema, &exported));
}

fn firstLongView(a: *ArrowArray) *View {
    const views: [*]View = @ptrCast(@alignCast(@constCast(a.children.?[1].buffers.?[1].?)));
    return for (views[0..20]) |*view| {
        if (!view.isInline()) break view;
    } else unreachable;
}

test "damaged input is refused by name" {
    const Damage = struct {
        fn format(s: *ArrowSchema, _: *ArrowArray) void {
            s.children.?[0].format = "tdD";
        }
        fn columns(_: *ArrowSchema, a: *ArrowArray) void {
            a.n_children = 1;
        }
        fn short(_: *ArrowSchema, a: *ArrowArray) void {
            a.children.?[0].length = 19;
        }
        fn negative(_: *ArrowSchema, a: *ArrowArray) void {
            a.children.?[0].offset = -1;
        }
        fn huge(_: *ArrowSchema, a: *ArrowArray) void {
            a.offset = std.math.maxInt(i64);
        }
        fn buffers(_: *ArrowSchema, a: *ArrowArray) void {
            a.children.?[0].n_buffers = 1;
        }
        fn block(_: *ArrowSchema, a: *ArrowArray) void {
            firstLongView(a).data.ref.block = 7;
        }
        fn offset(_: *ArrowSchema, a: *ArrowArray) void {
            firstLongView(a).data.ref.offset = 1 << 30;
        }
        fn length(_: *ArrowSchema, a: *ArrowArray) void {
            firstLongView(a).len = -5;
        }
        fn prefix(_: *ArrowSchema, a: *ArrowArray) void {
            firstLongView(a).data.ref.prefix = "zzzz".*;
        }
        fn text(_: *ArrowSchema, a: *ArrowArray) void {
            const views: [*]View = @ptrCast(@alignCast(@constCast(a.children.?[1].buffers.?[1].?)));
            views[1].data.inlined[0] = 0xff;
        }
        fn released(_: *ArrowSchema, a: *ArrowArray) void {
            a.release = null;
        }
    };
    try expectRefused(error.UnsupportedType, Damage.format);
    try expectRefused(error.SchemaMismatch, Damage.columns);
    try expectRefused(error.InvalidArray, Damage.short);
    try expectRefused(error.InvalidArray, Damage.negative);
    try expectRefused(error.InvalidArray, Damage.huge);
    try expectRefused(error.InvalidArray, Damage.buffers);
    try expectRefused(error.InvalidView, Damage.block);
    try expectRefused(error.InvalidView, Damage.offset);
    try expectRefused(error.InvalidView, Damage.length);
    try expectRefused(error.InvalidView, Damage.prefix);
    try expectRefused(error.InvalidText, Damage.text);
    try expectRefused(error.InvalidArray, Damage.released);
}

test "an empty slice is exported without an offset" {
    // pyarrow rejects an empty view column whose offset is past its buffer
    const batch = try sample(testing.allocator);
    defer batch.release();
    var exported = try exportColumn(batch, batch.columns[1].slice(20, 0));
    defer exported.release.?(&exported);
    try testing.expectEqual(0, exported.offset);
}
