//! From the schema of a file to the types of its columns.

const std = @import("std");
const columnar = @import("columnar");
const format = @import("format.zig");
const DataType = columnar.DataType;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The schema contradicts itself.
    Corrupt,
    /// A type that Scalake does not have.
    UnsupportedType,
} || Allocator.Error;

/// A value, or a list, struct or map of them, and how the levels describe it.
pub const Node = struct {
    type: DataType,
    nullable: bool,
    /// From this definition level on, there is a value here.
    def: u8,
    /// From this definition level on, there is a place here, for a value or null.
    slot_def: u8,
    /// How many lists this is in.
    rep: u8,
    /// The first leaf in or below this node. Its levels describe the node too.
    leaf: usize,
    shape: Shape,

    pub const Shape = union(enum) {
        leaf: Leaf,
        fields: []const Node,
        /// The elements of a list, or the entries of a map
        elements: *const Node,
    };
};

pub const Leaf = struct {
    physical: format.Type,
    /// Of a FIXED_LEN_BYTE_ARRAY
    length: usize,
    type: DataType,
    unit: Unit,
    max_def: u8,
    max_rep: u8,
};

pub const Unit = enum { millis, micros, nanos };

/// A column of the table. Its type may be one that cannot be read.
pub const Column = struct {
    name: []const u8,
    /// What Iceberg knows the column by, if the file says it
    id: ?i32 = null,
    node: error{ Corrupt, UnsupportedType }!Node,
    first_leaf: usize,
    leaf_count: usize,
    /// All leaves in order, if the type can be read
    leaves: []const Leaf = &.{},
};

const max_depth = 64;

const Raw = struct {
    element: *const format.SchemaElement,
    children: []const Raw,
    def: u8,
    rep: u8,
    leaf: usize,

    fn repeated(self: Raw) bool {
        return self.element.repetition == .repeated;
    }
    fn optional(self: Raw) bool {
        return self.element.repetition == .optional;
    }
};

const Parser = struct {
    arena: Allocator,
    rest: []const format.SchemaElement,
    leaves: usize = 0,

    fn next(self: *Parser, def: u8, rep: u8, depth: usize) Error!Raw {
        if (self.rest.len == 0 or depth > max_depth) return error.Corrupt;
        const element = &self.rest[0];
        self.rest = self.rest[1..];
        var raw: Raw = .{ .element = element, .children = &.{}, .def = def, .rep = rep, .leaf = self.leaves };
        if (depth > 0) switch (element.repetition orelse return error.Corrupt) {
            .required => {},
            .optional => raw.def += 1,
            .repeated => {
                raw.def += 1;
                raw.rep += 1;
            },
            _ => return error.Corrupt,
        };
        if (element.type != null and depth > 0) {
            self.leaves += 1;
            return raw;
        }
        const n = std.math.cast(usize, element.num_children orelse 0) orelse return error.Corrupt;
        if (n > self.rest.len) return error.Corrupt;
        const children = try self.arena.alloc(Raw, n);
        for (children) |*child| child.* = try self.next(raw.def, raw.rep, depth + 1);
        raw.children = children;
        return raw;
    }
};

/// All of it comes from `arena` or points into `elements`.
pub fn columns(arena: Allocator, elements: []const format.SchemaElement) Error![]const Column {
    var parser: Parser = .{ .arena = arena, .rest = elements };
    const root = try parser.next(0, 0, 0);
    if (parser.rest.len != 0) return error.Corrupt;
    const all = try arena.alloc(Column, root.children.len);
    for (all, root.children, 0..) |*column, raw, i| {
        const end = if (i + 1 < all.len) root.children[i + 1].leaf else parser.leaves;
        column.* = .{
            .name = raw.element.name,
            .id = raw.element.field_id,
            .first_leaf = raw.leaf,
            .leaf_count = end - raw.leaf,
            .node = convert(arena, raw, 0) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Corrupt => error.Corrupt,
                error.UnsupportedType => error.UnsupportedType,
            },
        };
        const node = &(column.node catch continue);
        const leaves = try arena.alloc(Leaf, column.leaf_count);
        collect(node, leaves, column.first_leaf);
        column.leaves = leaves;
    }
    return all;
}

fn collect(node: *const Node, leaves: []Leaf, first: usize) void {
    switch (node.shape) {
        .leaf => |leaf| leaves[node.leaf - first] = leaf,
        .elements => |element| collect(element, leaves, first),
        .fields => |fields| for (fields) |*field| collect(field, leaves, first),
    }
}

fn convert(arena: Allocator, raw: Raw, slot_def: u8) Error!Node {
    if (!raw.repeated()) return convertOne(arena, raw, raw.optional(), slot_def);
    // Repeated without being in a LIST: a list that is never null
    const element = try convertOne(arena, raw, false, raw.def);
    return list(arena, element, false, raw.def - 1, slot_def, raw.rep - 1);
}

fn list(arena: Allocator, element: Node, nullable: bool, def: u8, slot_def: u8, rep: u8) Error!Node {
    const node = try arena.create(Node);
    node.* = element;
    const t = try arena.create(DataType.List);
    t.* = .{ .element = element.type, .nullable = element.nullable };
    return .{
        .type = .{ .list = t },
        .nullable = nullable,
        .def = def,
        .slot_def = slot_def,
        .rep = rep,
        .leaf = element.leaf,
        .shape = .{ .elements = node },
    };
}

/// One value of `raw`, whether or not it is repeated.
fn convertOne(arena: Allocator, raw: Raw, nullable: bool, slot_def: u8) Error!Node {
    const annotation = Annotation.of(raw.element);
    var node: Node = .{
        .type = undefined,
        .nullable = nullable,
        .def = raw.def,
        .slot_def = slot_def,
        .rep = raw.rep,
        .leaf = raw.leaf,
        .shape = undefined,
    };
    if (raw.element.type) |physical| {
        const t, const unit = try leafType(raw.element, physical, annotation);
        node.type = t;
        node.shape = .{ .leaf = .{
            .physical = physical,
            .length = if (physical == .fixed_len_byte_array) @intCast(raw.element.type_length.?) else 0,
            .type = t,
            .unit = unit,
            .max_def = raw.def,
            .max_rep = raw.rep,
        } };
        return node;
    }
    switch (annotation) {
        .variant => return error.UnsupportedType,
        .list => {
            const repeated = try onlyRepeatedChild(raw);
            const element = if (isElement(raw, repeated))
                try convertOne(arena, repeated, false, repeated.def)
            else
                try convert(arena, repeated.children[0], repeated.def);
            return list(arena, element, nullable, raw.def, slot_def, raw.rep);
        },
        .map => {
            const entry = try onlyRepeatedChild(raw);
            if (entry.children.len == 0 or entry.children.len > 2 or entry.children[0].repeated()) return error.Corrupt;
            const key = try convert(arena, entry.children[0], entry.def);
            // Without values it is a set
            if (entry.children.len == 1) return list(arena, key, nullable, raw.def, slot_def, raw.rep);
            const value = try convert(arena, entry.children[1], entry.def);
            const map = try arena.create(DataType.Map);
            map.* = .{ .key = key.type, .value = value.type, .nullable = value.nullable };
            const entries = try arena.create(Node);
            entries.* = .{
                .type = try columnar.builder.entriesType(arena, .{ .map = map }),
                .nullable = false,
                .def = entry.def,
                .slot_def = entry.def,
                .rep = entry.rep,
                .leaf = entry.leaf,
                .shape = .{ .fields = try arena.dupe(Node, &.{ key, value }) },
            };
            node.type = .{ .map = map };
            node.shape = .{ .elements = entries };
        },
        else => {
            if (raw.children.len == 0) return error.UnsupportedType;
            const fields = try arena.alloc(DataType.Field, raw.children.len);
            const nodes = try arena.alloc(Node, raw.children.len);
            for (fields, nodes, raw.children) |*field, *child, raw_child| {
                child.* = try convert(arena, raw_child, slot_def);
                field.* = .{ .name = raw_child.element.name, .type = child.type, .nullable = child.nullable };
            }
            node.type = .{ .@"struct" = fields };
            node.shape = .{ .fields = nodes };
        },
    }
    return node;
}

fn onlyRepeatedChild(raw: Raw) error{Corrupt}!Raw {
    if (raw.children.len != 1 or !raw.children[0].repeated()) return error.Corrupt;
    return raw.children[0];
}

/// Whether the repeated child of a LIST is the element itself and not a wrapper
/// around it: rules 1 to 4 for backward compatibility in the format's
/// LogicalTypes.md.
fn isElement(parent: Raw, repeated: Raw) bool {
    if (repeated.children.len != 1 or repeated.children[0].repeated()) return true;
    const name = repeated.element.name;
    if (std.mem.eql(u8, name, "array")) return true;
    const suffix = "_tuple";
    return std.mem.endsWith(u8, name, suffix) and std.mem.eql(u8, name[0 .. name.len - suffix.len], parent.element.name);
}

const Annotation = union(enum) {
    none,
    string,
    float16,
    interval,
    date,
    time: ?Unit,
    timestamp: struct { ?Unit, bool },
    integer: struct { i8, bool },
    decimal: struct { precision: i32, scale: i32 },
    list,
    map,
    variant,

    fn of(element: *const format.SchemaElement) Annotation {
        if (element.logical_type) |t| {
            if (t.string != null or t.json != null or t.@"enum" != null) return .string;
            if (t.list != null or t.finite_vector != null) return .list;
            if (t.map != null) return .map;
            if (t.variant != null) return .variant;
            if (t.float16 != null) return .float16;
            if (t.date != null) return .date;
            if (t.decimal) |d| return .{ .decimal = .{ .precision = d.precision, .scale = d.scale } };
            if (t.integer) |i| return .{ .integer = .{ i.bit_width, i.is_signed } };
            if (t.time) |time| return .{ .time = unitOf(time.unit) };
            if (t.timestamp) |time| return .{ .timestamp = .{ unitOf(time.unit), time.is_adjusted_to_utc } };
        }
        // Also for a logical type that is not known
        return switch (element.converted_type orelse return .none) {
            .utf8, .json, .@"enum" => .string,
            .list => .list,
            .map, .map_key_value => .map,
            .date => .date,
            .interval => .interval,
            .decimal => .{ .decimal = .{ .precision = element.precision orelse 0, .scale = element.scale orelse 0 } },
            .time_millis => .{ .time = .millis },
            .time_micros => .{ .time = .micros },
            // Older than the distinction, and defined as UTC
            .timestamp_millis => .{ .timestamp = .{ .millis, true } },
            .timestamp_micros => .{ .timestamp = .{ .micros, true } },
            .uint_8 => .{ .integer = .{ 8, false } },
            .uint_16 => .{ .integer = .{ 16, false } },
            .uint_32 => .{ .integer = .{ 32, false } },
            .uint_64 => .{ .integer = .{ 64, false } },
            .int_8 => .{ .integer = .{ 8, true } },
            .int_16 => .{ .integer = .{ 16, true } },
            .int_32 => .{ .integer = .{ 32, true } },
            .int_64 => .{ .integer = .{ 64, true } },
            .bson, _ => .none,
        };
    }

    fn unitOf(unit: format.TimeUnit) ?Unit {
        if (unit.millis != null) return .millis;
        if (unit.micros != null) return .micros;
        return if (unit.nanos != null) .nanos else null;
    }
};

/// An annotation that does not apply to the physical type is ignored, as the
/// format asks for.
fn leafType(element: *const format.SchemaElement, physical: format.Type, annotation: Annotation) Error!struct { DataType, Unit } {
    const length = element.type_length orelse 0;
    if (physical == .fixed_len_byte_array and length <= 0) return error.Corrupt;
    switch (annotation) {
        .decimal => |d| switch (physical) {
            .int32, .int64, .byte_array, .fixed_len_byte_array => {
                if (d.precision < 1 or d.scale < 0 or d.scale > d.precision) return error.Corrupt;
                if (d.precision > 38) return error.UnsupportedType;
                return .{ .{ .decimal = .{ .precision = @intCast(d.precision), .scale = @intCast(d.scale) } }, .micros };
            },
            else => {},
        },
        .time => |unit| if (physical == .int32 or physical == .int64) return .{ .time, unit orelse return error.UnsupportedType },
        .timestamp => |t| if (physical == .int64 or (physical == .fixed_len_byte_array and length == 12)) {
            return .{ if (t[1]) .timestamp_tz else .timestamp, t[0] orelse return error.UnsupportedType };
        },
        else => {},
    }
    return .{ switch (physical) {
        .boolean => .boolean,
        .float => .float32,
        .double => .float64,
        .int96 => .timestamp,
        .int32 => switch (annotation) {
            .date => .date,
            .integer => |i| switch (i[0]) {
                8 => if (i[1]) .int8 else .uint8,
                16 => if (i[1]) .int16 else .uint16,
                else => if (i[1]) .int32 else .uint32,
            },
            else => .int32,
        },
        .int64 => if (annotation == .integer and !annotation.integer[1]) .uint64 else .int64,
        .byte_array => if (annotation == .string) .string else .binary,
        .fixed_len_byte_array => if (annotation == .float16 and length == 2)
            .float32
        else if (annotation == .interval and length == 12)
            .interval
        else
            .binary,
        _ => return error.Corrupt,
    }, .micros };
}

test "the examples for backward compatibility" {
    const E = format.SchemaElement;
    const l: format.LogicalType = .{ .list = .{} };
    const root: E = .{ .name = "m", .num_children = 1 };
    const str: E = .{ .name = "str", .type = .byte_array, .repetition = .required, .converted_type = .utf8 };
    const outer: E = .{ .name = "my_list", .repetition = .optional, .num_children = 1, .logical_type = l };
    const cases = [_]struct { []const E, DataType }{
        .{ &.{ root, outer, .{ .name = "element", .type = .int32, .repetition = .repeated } }, .{ .list = &.{ .element = .int32, .nullable = false } } },
        .{ &.{ root, outer, .{ .name = "element", .repetition = .repeated, .num_children = 2 }, str, .{ .name = "num", .type = .int32, .repetition = .required } }, .{ .list = &.{
            .element = .{ .@"struct" = &.{ .{ .name = "str", .type = .string, .nullable = false }, .{ .name = "num", .type = .int32, .nullable = false } } },
            .nullable = false,
        } } },
        .{ &.{ root, outer, .{ .name = "array", .repetition = .repeated, .num_children = 1, .converted_type = .list }, .{ .name = "array", .type = .int32, .repetition = .repeated } }, .{ .list = &.{
            .element = .{ .list = &.{ .element = .int32, .nullable = false } },
            .nullable = false,
        } } },
        .{ &.{ root, outer, .{ .name = "array", .repetition = .repeated, .num_children = 1 }, str }, .{ .list = &.{
            .element = .{ .@"struct" = &.{.{ .name = "str", .type = .string, .nullable = false }} },
            .nullable = false,
        } } },
        .{ &.{ root, outer, .{ .name = "my_list_tuple", .repetition = .repeated, .num_children = 1 }, str }, .{ .list = &.{
            .element = .{ .@"struct" = &.{.{ .name = "str", .type = .string, .nullable = false }} },
            .nullable = false,
        } } },
        .{ &.{ root, outer, .{ .name = "element", .repetition = .repeated, .num_children = 1 }, .{ .name = "str", .type = .byte_array, .repetition = .optional, .converted_type = .utf8 } }, .{ .list = &.{ .element = .string } } },
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (cases) |case| {
        const all = try columns(arena.allocator(), case[0]);
        try std.testing.expect(case[1].eql((try all[0].node).type));
    }
}
