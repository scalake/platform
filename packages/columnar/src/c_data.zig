//! The Arrow C data interface: batches change hands inside one process without
//! copying. https://arrow.apache.org/docs/format/CDataInterface.html

const std = @import("std");
const array = @import("array.zig");
const types = @import("types");
const Array = array.Array;
const DataType = types.DataType;
const Interval = types.Interval;
const Layout = array.Layout;
const View = array.View;
const Batch = @import("batch.zig").Batch;
const Field = @import("batch.zig").Field;
const entriesType = @import("builder.zig").entriesType;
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
    const map_keys_sorted: i64 = 4;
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

/// The types whose format never varies. Decimals carry their size.
const formats = std.StaticStringMap(DataType).initComptime(.{
    .{ "b", DataType.boolean },      .{ "c", DataType.int8 },               .{ "s", DataType.int16 },
    .{ "i", DataType.int32 },        .{ "l", DataType.int64 },              .{ "C", DataType.uint8 },
    .{ "S", DataType.uint16 },       .{ "I", DataType.uint32 },             .{ "L", DataType.uint64 },
    .{ "f", DataType.float32 },      .{ "g", DataType.float64 },            .{ "vu", DataType.string },
    .{ "vz", DataType.binary },      .{ "tdD", DataType.date },             .{ "ttu", DataType.time },
    .{ "tsu:", DataType.timestamp }, .{ "tsu:UTC", DataType.timestamp_tz }, .{ "tin", DataType.interval },
});

fn formatOf(arena: Allocator, t: DataType) Allocator.Error![:0]const u8 {
    switch (t) {
        .decimal => |d| return std.fmt.allocPrintSentinel(arena, "d:{d},{d}", .{ d.precision, d.scale }, 0),
        .list => return "+l",
        .@"struct" => return "+s",
        .map => return "+m",
        else => for (formats.keys(), formats.values()) |format, known| {
            if (known.eql(t)) return arena.dupeZ(u8, format);
        } else unreachable,
    }
}

/// Reads a type and everything nested in it. The names are copied.
fn typeOf(arena: Allocator, schema: *const ArrowSchema) ImportError!DataType {
    if (schema.dictionary != null) return error.UnsupportedDictionary;
    const format = std.mem.span(schema.format);
    if (formats.get(format)) |known| return known;
    if (std.mem.startsWith(u8, format, "d:")) {
        var parts = std.mem.splitScalar(u8, format[2..], ',');
        const precision = std.fmt.parseInt(u8, parts.first(), 10) catch return error.UnsupportedType;
        const scale = std.fmt.parseInt(u8, parts.next() orelse "", 10) catch return error.UnsupportedType;
        // A third part is a width other than 128 bits
        if (parts.next() != null or precision < 1 or precision > 38 or scale > precision) return error.UnsupportedType;
        return .{ .decimal = .{ .precision = precision, .scale = scale } };
    }
    if (std.mem.startsWith(u8, format, "tsu:")) return error.UnsupportedZone;

    const children = childrenOf(ArrowSchema, schema);
    if (children.len != try count(schema.n_children)) return error.InvalidArray;
    if (std.mem.eql(u8, format, "+s")) {
        const fields = try arena.alloc(DataType.Field, children.len);
        for (children, fields) |child, *field| field.* = try nestedField(arena, child);
        return .{ .@"struct" = fields };
    }
    if (std.mem.eql(u8, format, "+l")) {
        if (children.len != 1) return error.InvalidArray;
        const element = try nestedField(arena, children[0]);
        const list = try arena.create(DataType.List);
        list.* = .{ .element = element.type, .nullable = element.nullable };
        return .{ .list = list };
    }
    if (std.mem.eql(u8, format, "+m")) {
        if (schema.flags & ArrowSchema.map_keys_sorted != 0) return error.UnsupportedType;
        if (children.len != 1) return error.InvalidArray;
        const entries = try typeOf(arena, children[0]);
        if (entries != .@"struct" or entries.@"struct".len != 2) return error.InvalidArray;
        const map = try arena.create(DataType.Map);
        map.* = .{
            .key = entries.@"struct"[0].type,
            .value = entries.@"struct"[1].type,
            .nullable = entries.@"struct"[1].nullable,
        };
        return .{ .map = map };
    }
    return error.UnsupportedType;
}

fn nestedField(arena: Allocator, schema: *const ArrowSchema) ImportError!DataType.Field {
    // Our nested types have nowhere to keep it, and losing it would be silent
    if (try metadataOf(schema)) |metadata| {
        if (std.mem.readInt(i32, metadata[0..4], .native) != 0) return error.UnsupportedMetadata;
    }
    return .{
        .name = try arena.dupe(u8, if (schema.name) |name| std.mem.span(name) else ""),
        .type = try typeOf(arena, schema),
        .nullable = isNullable(schema),
    };
}

fn isNullable(schema: *const ArrowSchema) bool {
    return schema.flags & ArrowSchema.nullable != 0;
}

// Export
//
// A consumer may move a child out and release the parent, so every node has its
// own arena and every array node its own reference to the batch.

pub const ExportError = error{
    /// Arrow counts intervals in nanoseconds, which reach 292 years.
    IntervalTooLong,
} || Allocator.Error;

/// Hands out a batch as a struct array. The caller keeps its own reference.
/// On error nothing is written that needs releasing.
pub fn exportBatch(batch: *Batch, schema: *ArrowSchema, out: *ArrowArray) ExportError!void {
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
    const children = try exportFields(batch.gpa, arena, batch.fields);
    errdefer releaseAll(ArrowSchema, children);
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

fn exportFields(gpa: Allocator, arena: Allocator, fields: []const Field) Allocator.Error![]*ArrowSchema {
    const children = try arena.alloc(*ArrowSchema, fields.len);
    var done: usize = 0;
    errdefer releaseAll(ArrowSchema, children[0..done]);
    for (children, fields) |*child, field| {
        child.* = try arena.create(ArrowSchema);
        child.*.* = try exportField(gpa, field);
        done += 1;
    }
    return children;
}

fn exportField(gpa: Allocator, field: Field) Allocator.Error!ArrowSchema {
    const node = try schemaNode(gpa);
    errdefer releaseSchemaNode(node);
    const arena = node.arena.allocator();

    const nested: []const Field = switch (field.type) {
        .list => |list| &.{.{ .name = "item", .type = list.element, .nullable = list.nullable }},
        .map => &.{.{ .name = "entries", .type = try entriesType(arena, field.type), .nullable = false }},
        .@"struct" => |fields| blk: {
            const nested = try arena.alloc(Field, fields.len);
            for (fields, nested) |f, *n| n.* = .{ .name = f.name, .type = f.type, .nullable = f.nullable };
            break :blk nested;
        },
        else => &.{},
    };
    const children = try exportFields(gpa, arena, nested);
    errdefer releaseAll(ArrowSchema, children);
    return .{
        .format = try formatOf(arena, field.type),
        .name = try arena.dupeZ(u8, field.name),
        .metadata = if (field.metadata) |m| (try arena.dupe(u8, m)).ptr else null,
        .flags = if (field.nullable) ArrowSchema.nullable else 0,
        .n_children = @intCast(children.len),
        .children = if (children.len == 0) null else children.ptr,
        .release = releaseSchema,
        .private_data = node,
    };
}

/// Releases children that were made before a sibling failed.
fn releaseAll(comptime T: type, nodes: []const *T) void {
    for (nodes) |node| node.release.?(node);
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

fn exportStruct(batch: *Batch) ExportError!ArrowArray {
    const node = try arrayNode(batch);
    errdefer releaseArrayNode(node);
    const arena = node.arena.allocator();
    const children = try exportColumns(batch, arena, batch.columns);
    errdefer releaseAll(ArrowArray, children);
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

fn exportColumns(batch: *Batch, arena: Allocator, columns: []const Array) ExportError![]*ArrowArray {
    const children = try arena.alloc(*ArrowArray, columns.len);
    var done: usize = 0;
    errdefer releaseAll(ArrowArray, children[0..done]);
    for (children, columns) |*child, column| {
        child.* = try arena.create(ArrowArray);
        child.*.* = try exportColumn(batch, column);
        done += 1;
    }
    return children;
}

fn exportColumn(batch: *Batch, column: Array) ExportError!ArrowArray {
    const node = try arrayNode(batch);
    errdefer releaseArrayNode(node);
    const arena = node.arena.allocator();
    const layout: Layout = .of(column.type);

    // Views carry their blocks, then one buffer with the length of each block
    const buffers = try arena.alloc(?*const anyopaque, switch (layout) {
        .none => 1,
        .views => column.blocks.len + 3,
        else => 2,
    });
    buffers[0] = column.validity;
    if (buffers.len > 1) buffers[1] = column.data;
    if (column.type == .interval) buffers[1] = (try intervalsToArrow(arena, column)).ptr;
    if (layout == .views) {
        const lengths = try arena.alloc(i64, column.blocks.len);
        for (column.blocks, lengths, buffers[2..][0..lengths.len]) |block, *length, *buffer| {
            length.* = @intCast(block.len);
            buffer.* = block.ptr;
        }
        buffers[buffers.len - 1] = lengths.ptr;
    }
    const children = try exportColumns(batch, arena, column.children);
    return .{
        .length = @intCast(column.length),
        .null_count = @intCast(column.null_count),
        .offset = if (column.length == 0) 0 else @intCast(column.offset),
        .n_buffers = @intCast(buffers.len),
        .buffers = buffers.ptr,
        .n_children = @intCast(children.len),
        .children = if (children.len == 0) null else children.ptr,
        .release = releaseArray,
        .private_data = node,
    };
}

/// Arrow's interval has our layout with nanoseconds in place of microseconds.
/// This is the one type that is copied.
fn intervalsToArrow(arena: Allocator, column: Array) ExportError![]align(64) const Interval {
    const copy = try arena.alignedAlloc(Interval, array.alignment, @max(1, column.offset + column.length));
    @memset(copy, .{});
    for (column.values(.interval), copy[column.offset..][0..column.length], 0..) |in, *out, row| {
        if (column.isNull(row)) continue;
        out.* = in;
        out.micros = std.math.mul(i64, in.micros, 1000) catch return error.IntervalTooLong;
    }
    return copy;
}

fn intervalsFromArrow(arena: Allocator, column: Array) ImportError![]align(64) const Interval {
    const copy = try arena.alignedAlloc(Interval, array.alignment, @max(1, column.offset + column.length));
    @memset(copy, .{});
    for (column.values(.interval), copy[column.offset..][0..column.length], 0..) |in, *out, row| {
        if (column.isNull(row)) continue;
        if (@rem(in.micros, 1000) != 0) return error.UnsupportedPrecision;
        out.* = in;
        out.micros = @divExact(in.micros, 1000);
    }
    return copy;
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
    /// A timestamp whose zone is not UTC. The instant would survive, the name not.
    UnsupportedZone,
    /// Intervals with a part below a microsecond.
    UnsupportedPrecision,
    /// Metadata on a field inside another type.
    UnsupportedMetadata,
    /// Dictionary-encoded columns.
    UnsupportedDictionary,
    /// Rows that are null as a whole.
    UnsupportedNullRows,
    /// A buffer that does not start on the boundary its type needs.
    MisalignedBuffer,
    /// List positions that go backwards or outside the elements.
    InvalidOffsets,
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
        field.* = .{
            .name = if (field_schema.name) |name| std.mem.span(name) else "",
            .type = try typeOf(arena, field_schema),
            .nullable = isNullable(field_schema),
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

/// Rows `[parent_offset, parent_offset + length)` of `in`, and the same of every
/// child, checked so that reading them stays inside the buffers.
fn importColumn(arena: Allocator, t: DataType, in: *const ArrowArray, parent_offset: usize, length: usize) ImportError!Array {
    const end = std.math.add(usize, parent_offset, length) catch return error.InvalidArray;
    if (try count(in.length) < end) return error.InvalidArray;
    if (in.dictionary != null) return error.UnsupportedDictionary;
    const offset = std.math.add(usize, try count(in.offset), parent_offset) catch return error.InvalidArray;
    _ = std.math.add(usize, offset, length) catch return error.InvalidArray;

    const layout: Layout = .of(t);
    const n_buffers = try count(in.n_buffers);
    if (switch (layout) {
        .none => n_buffers != 1,
        .views => n_buffers < 3,
        else => n_buffers != 2,
    }) return error.InvalidArray;
    const buffers = (in.buffers orelse return error.InvalidArray)[0..n_buffers];

    const validity = try validityOf(in);
    const null_count = if (validity) |v| array.countUnset(v, offset, length) else 0;
    var column: Array = .{
        .type = t,
        .length = length,
        .offset = offset,
        .null_count = null_count,
        .validity = if (null_count == 0) null else validity,
        .data = &no_data,
    };
    if (layout != .none) try importData(arena, &column, buffers[1]);
    if (layout == .views) {
        column.blocks = try importBlocks(arena, buffers[2..]);
        try checkViews(column);
    }
    if (t == .interval) column.data = @ptrCast((try intervalsFromArrow(arena, column)).ptr);

    const children = childrenOf(ArrowArray, in);
    if (children.len != try count(in.n_children)) return error.InvalidArray;
    switch (t) {
        .list => |list| try importElements(arena, &column, children, list.element, list.nullable),
        .map => try importElements(arena, &column, children, try entriesType(arena, t), false),
        .@"struct" => |fields| {
            if (children.len != fields.len) return error.SchemaMismatch;
            const imported = try arena.alloc(Array, fields.len);
            for (imported, children, fields) |*child, foreign, field| {
                child.* = try importColumn(arena, field.type, foreign, 0, column.offset + length);
                if (!field.nullable) try checkNoNulls(column, child.*);
            }
            column.children = imported;
        },
        else => if (children.len != 0) return error.InvalidArray,
    }
    return column;
}

/// Zeros for a column that has no rows: one offset, or one value.
const no_data: [64]u8 align(64) = @splat(0);

fn importData(arena: Allocator, column: *Array, buffer: ?*const anyopaque) ImportError!void {
    const data = buffer orelse {
        if (column.length != 0) return error.InvalidArray;
        column.data = &no_data;
        column.offset = 0;
        column.validity = null;
        return;
    };
    const layout: Layout = .of(column.type);
    // The interface asks for 8 bytes at most, also for 16-byte values
    const required = if (layout == .bits) 1 else @min(array.slotSize(column.type), 8);
    if (@intFromPtr(data) % required != 0) return error.MisalignedBuffer;
    if (@intFromPtr(data) % 16 == 0) {
        column.data = @ptrCast(@alignCast(data));
        return;
    }
    // Copying keeps one alignment everywhere
    const slots = column.offset + column.length + @intFromBool(layout == .offsets and column.length > 0);
    const size = if (layout == .bits)
        array.bitmapSize(slots)
    else
        std.math.mul(usize, slots, array.slotSize(column.type)) catch return error.InvalidArray;
    const copy = try arena.alignedAlloc(u8, array.alignment, @max(size, no_data.len));
    const source: [*]const u8 = @ptrCast(data);
    @memcpy(copy[0..size], source[0..size]);
    @memset(copy[size..], 0);
    column.data = copy.ptr;
}

/// The child of a list or map, with every position checked against it.
fn importElements(arena: Allocator, column: *Array, children: []const *const ArrowArray, element: DataType, nullable: bool) ImportError!void {
    if (children.len != 1) return error.InvalidArray;
    if (column.length == 0) {
        // An empty list may come without a single offset
        column.offset = 0;
        column.validity = null;
        column.data = &no_data;
    }
    var end: i32 = 0;
    const offsets = column.offsets();
    if (offsets[0] < 0) return error.InvalidOffsets;
    for (offsets) |next| {
        if (next < end) return error.InvalidOffsets;
        end = next;
    }
    if (end > try count(children[0].length)) return error.InvalidOffsets;
    const child = try arena.create(Array);
    child.* = try importColumn(arena, element, children[0], 0, @intCast(end));
    if (!nullable and child.null_count != 0) {
        for (0..column.length) |row| {
            if (column.isNull(row)) continue;
            if (column.elements(row).null_count != 0) return error.UnexpectedNull;
        }
    }
    column.children = child[0..1];
}

/// A field that allows no nulls may still have them under a null struct.
fn checkNoNulls(parent: Array, child: Array) ImportError!void {
    if (child.null_count == 0) return;
    for (0..parent.length) |row| {
        if (!parent.isNull(row) and child.isNull(parent.offset + row)) return error.UnexpectedNull;
    }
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

const nested_type: DataType = .{ .map = &.{
    .key = .string,
    .value = .{ .list = &.{ .element = .interval, .nullable = false } },
} };

fn sample(gpa: Allocator) !*Batch {
    const batch = try Batch.create(gpa);
    errdefer batch.release();
    var ids: Builder(.int64) = .init(batch.allocator());
    var names: Builder(.string) = .init(batch.allocator());
    var nested: @import("builder.zig").ValueBuilder = try .init(batch.allocator(), nested_type);
    for (0..20) |i| {
        try nested.append(if (i % 4 == 0) .null else .{ .entries = &.{.{
            .key = .{ .bytes = "k" },
            .value = .{ .items = &.{ .{ .interval = .{ .days = @intCast(i) } }, .{ .interval = .{ .micros = 5 } } } },
        }} });
        try ids.append(@intCast(i));
        if (i % 3 == 0) try names.appendNull() else try names.append("a name too long to be inline"[0 .. i + 8]);
    }
    try batch.finish(
        &.{
            .{ .name = "id", .type = .int64, .nullable = false },
            .{ .name = "name", .type = .string },
            .{ .name = "nested", .type = nested_type },
        },
        &.{ try ids.finish(), try names.finish(), try nested.finish() },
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
            s.children.?[0].format = "+vl";
        }
        fn columns(_: *ArrowSchema, a: *ArrowArray) void {
            a.n_children = 2;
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
        fn zone(s: *ArrowSchema, _: *ArrowArray) void {
            s.children.?[0].format = "tsu:Europe/Zurich";
        }
        fn precision(_: *ArrowSchema, a: *ArrowArray) void {
            const values = a.children.?[2].children.?[0].children.?[1].children.?[0];
            const intervals: [*]Interval = @ptrCast(@alignCast(@constCast(values.buffers.?[1].?)));
            intervals[1].micros += 1;
        }
        fn backwards(_: *ArrowSchema, a: *ArrowArray) void {
            const offsets: [*]i32 = @ptrCast(@alignCast(@constCast(a.children.?[2].buffers.?[1].?)));
            offsets[3] = 0;
        }
        fn outside(_: *ArrowSchema, a: *ArrowArray) void {
            a.children.?[2].children.?[0].length = 3;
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
    try expectRefused(error.UnsupportedZone, Damage.zone);
    try expectRefused(error.UnsupportedPrecision, Damage.precision);
    try expectRefused(error.InvalidOffsets, Damage.backwards);
    try expectRefused(error.InvalidOffsets, Damage.outside);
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
