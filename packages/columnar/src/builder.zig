const std = @import("std");
const array = @import("array.zig");
const types = @import("types");
const Array = array.Array;
const DataType = types.DataType;
const Kind = DataType.Kind;
const Layout = array.Layout;
const Value = types.Value;
const View = array.View;
const Allocator = std.mem.Allocator;

/// Builds one scalar column. All memory comes from `arena`, normally a batch's, and
/// the finished column points straight at it.
pub fn Builder(comptime kind: Kind) type {
    return struct {
        arena: Allocator,
        type: DataType,
        length: usize = 0,
        null_count: usize = 0,
        validity: Buffer(u8) = .empty,
        data: Buffer(Slot) = .empty,
        blocks: if (is_view) Blocks else void = if (is_view) .{} else {},

        const Self = @This();
        const is_view = Layout.of(kind) == .views;
        /// Booleans are packed, eight to a byte.
        const Slot = switch (Layout.of(kind)) {
            .bits => u8,
            .views => View,
            else => array.Scalar(kind),
        };

        pub const AppendError = Allocator.Error || if (is_view) error{ValueTooLong} else error{};

        pub fn init(arena: Allocator) Self {
            if (kind == .decimal) @compileError("use initDecimal");
            return .{ .arena = arena, .type = kind };
        }

        /// Appended values are the unscaled digits and must fit the precision.
        pub fn initDecimal(arena: Allocator, decimal: DataType.Decimal) Self {
            comptime std.debug.assert(kind == .decimal);
            return .{ .arena = arena, .type = .{ .decimal = decimal } };
        }

        /// Room for `count` values in total, so appends up to there do not move
        /// the buffers. Moved buffers stay in the arena until it is freed.
        pub fn reserve(self: *Self, count: usize) Allocator.Error!void {
            try self.validity.ensureTotalCapacity(self.arena, padded(u8, array.bitmapSize(count)));
            const slots = if (kind == .boolean) array.bitmapSize(count) else count;
            try self.data.ensureTotalCapacity(self.arena, padded(Slot, slots));
        }

        pub fn append(self: *Self, value: array.Scalar(kind)) AppendError!void {
            const slot = if (is_view) try self.blocks.store(self.arena, value) else value;
            try self.push(slot, true);
        }

        pub fn appendNull(self: *Self) Allocator.Error!void {
            try self.push(if (kind == .boolean) false else std.mem.zeroes(Slot), false);
            self.null_count += 1;
        }

        fn push(self: *Self, slot: if (kind == .boolean) bool else Slot, valid: bool) Allocator.Error!void {
            if (self.length % 8 == 0) {
                try self.validity.ensureUnusedCapacity(self.arena, 1);
                if (kind == .boolean) try self.data.ensureUnusedCapacity(self.arena, 1);
            }
            if (kind != .boolean) try self.data.append(self.arena, slot);
            // Nothing fails from here on, so the buffers stay in step
            pushBit(&self.validity, self.length, valid);
            if (kind == .boolean) pushBit(&self.data, self.length, slot);
            self.length += 1;
        }

        /// The finished column. The builder must not be used afterwards.
        pub fn finish(self: *Self) Allocator.Error!Array {
            try pad(u8, self.arena, &self.validity);
            try pad(Slot, self.arena, &self.data);
            return .{
                .type = self.type,
                .length = self.length,
                .null_count = self.null_count,
                .validity = if (self.null_count == 0) null else self.validity.items.ptr,
                .data = @ptrCast(self.data.items.ptr),
                .blocks = if (is_view) try self.blocks.finish(self.arena) else &.{},
            };
        }
    };
}

fn Buffer(comptime T: type) type {
    return std.array_list.Aligned(T, array.alignment);
}

fn pushBit(bitmap: *Buffer(u8), index: usize, bit: bool) void {
    if (index % 8 == 0) bitmap.appendAssumeCapacity(0);
    bitmap.items[index / 8] |= @as(u8, @intFromBool(bit)) << @intCast(index % 8);
}

fn padded(comptime T: type, count: usize) usize {
    return array.alignment.forward(@max(1, count * @sizeOf(T))) / @sizeOf(T);
}

/// Zeroes the space up to the next alignment boundary, so readers may load
/// whole vectors and the bytes are the same on every run.
fn pad(comptime T: type, arena: Allocator, buffer: *Buffer(T)) Allocator.Error!void {
    const used = buffer.items.len;
    const total = padded(T, used);
    try buffer.ensureTotalCapacity(arena, total);
    @memset(std.mem.sliceAsBytes(buffer.allocatedSlice()[used..total]), 0);
}

/// Bytes of the values that do not fit in a view.
pub const Blocks = struct {
    done: std.ArrayList([]const u8) = .empty,
    current: std.ArrayList(u8) = .empty,

    const first_size = 4 * 1024;
    const largest_size = 1024 * 1024;

    pub fn store(self: *Blocks, arena: Allocator, value: []const u8) (Allocator.Error || error{ValueTooLong})!View {
        const len = std.math.cast(i32, value.len) orelse return error.ValueTooLong;
        if (value.len <= View.inline_max) {
            var view: View = .empty;
            view.len = len;
            @memcpy(view.data.inlined[0..value.len], value);
            return view;
        }
        // A block is never moved once values point into it, so a full one is
        // set aside and a larger one is opened.
        if (self.current.capacity - self.current.items.len < value.len) {
            const size = std.math.clamp(self.current.capacity * 2, first_size, largest_size);
            const next: std.ArrayList(u8) = try .initCapacity(arena, @max(size, value.len));
            if (self.current.items.len > 0) try self.done.append(arena, self.current.items);
            self.current = next;
        }
        const offset = self.current.items.len;
        self.current.appendSliceAssumeCapacity(value);
        return .{ .len = len, .data = .{ .ref = .{
            .prefix = value[0..4].*,
            .block = @intCast(self.done.items.len),
            .offset = @intCast(offset),
        } } };
    }

    pub fn finish(self: *Blocks, arena: Allocator) Allocator.Error![]const []const u8 {
        if (self.current.items.len > 0) try self.done.append(arena, self.current.items);
        self.current = .empty;
        return self.done.items;
    }
};

/// Builds a column of any type from single values, nested ones included. Slower
/// than `Builder`: the type is looked at for every value.
pub const ValueBuilder = struct {
    arena: Allocator,
    type: DataType,
    length: usize = 0,
    null_count: usize = 0,
    validity: Buffer(u8) = .empty,
    data: Buffer(u8) = .empty,
    blocks: Blocks = .{},
    children: []ValueBuilder = &.{},

    pub const AppendError = Allocator.Error || error{
        ValueTooLong,
        /// The value is not of the column's type
        TypeMismatch,
        /// A null where the nested type allows none
        UnexpectedNull,
    };

    /// `t` must outlive the column. A batch's `allocator()` and `DataType.dupe`
    /// see to that.
    pub fn init(arena: Allocator, t: DataType) Allocator.Error!ValueBuilder {
        var self: ValueBuilder = .{ .arena = arena, .type = t };
        switch (t) {
            .list => |list| {
                self.children = try arena.alloc(ValueBuilder, 1);
                self.children[0] = try .init(arena, list.element);
            },
            .@"struct" => |fields| {
                self.children = try arena.alloc(ValueBuilder, fields.len);
                for (self.children, fields) |*child, field| child.* = try .init(arena, field.type);
            },
            .map => {
                self.children = try arena.alloc(ValueBuilder, 1);
                self.children[0] = try .init(arena, try entriesType(arena, t));
            },
            else => {},
        }
        if (Layout.of(t) == .offsets) try self.pushSlot(@as(i32, 0));
        return self;
    }

    /// After an error the builder is out of step and must be dropped.
    pub fn append(self: *ValueBuilder, value: Value) AppendError!void {
        switch (value) {
            .null => return self.pushFiller(false),
            .boolean => |v| {
                if (self.type != .boolean) return error.TypeMismatch;
                try self.data.ensureUnusedCapacity(self.arena, 1);
                pushBit(&self.data, self.length, v);
            },
            .int => |v| switch (self.type) {
                inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal => |_, k| {
                    try self.pushSlot(std.math.cast(array.Scalar(k), v) orelse return error.TypeMismatch);
                },
                else => return error.TypeMismatch,
            },
            .float => |v| switch (self.type) {
                .float32 => try self.pushSlot(@as(f32, @floatCast(v))),
                .float64 => try self.pushSlot(v),
                else => return error.TypeMismatch,
            },
            .bytes => |v| {
                if (Layout.of(self.type) != .views) return error.TypeMismatch;
                try self.pushSlot(try self.blocks.store(self.arena, v));
            },
            .date => |v| if (self.type == .date) try self.pushSlot(v) else return error.TypeMismatch,
            .micros => |v| switch (self.type) {
                .time, .timestamp, .timestamp_tz => try self.pushSlot(v),
                else => return error.TypeMismatch,
            },
            .interval => |v| if (self.type == .interval) try self.pushSlot(v) else return error.TypeMismatch,
            .items => |items| switch (self.type) {
                .list => |list| {
                    for (items) |item| {
                        if (item == .null and !list.nullable) return error.UnexpectedNull;
                        try self.children[0].append(item);
                    }
                    try self.pushOffset();
                },
                .@"struct" => |fields| {
                    if (items.len != fields.len) return error.TypeMismatch;
                    for (self.children, fields, items) |*child, field, item| {
                        if (item == .null and !field.nullable) return error.UnexpectedNull;
                        try child.append(item);
                    }
                },
                else => return error.TypeMismatch,
            },
            .entries => |entries| {
                if (self.type != .map) return error.TypeMismatch;
                for (entries) |entry| try self.children[0].append(.{ .items = &.{ entry.key, entry.value } });
                try self.pushOffset();
            },
        }
        try self.pushValid(true);
    }

    /// A row that holds nothing: a null, or a zero under a null parent where the
    /// column itself allows no nulls.
    fn pushFiller(self: *ValueBuilder, valid: bool) AppendError!void {
        switch (Layout.of(self.type)) {
            .bits => {
                try self.data.ensureUnusedCapacity(self.arena, 1);
                pushBit(&self.data, self.length, false);
            },
            .fixed, .views => try self.data.appendNTimes(self.arena, 0, array.slotSize(self.type)),
            .offsets => try self.pushOffset(),
            .none => for (self.children, self.type.@"struct") |*child, field| try child.pushFiller(!field.nullable),
        }
        if (!valid) self.null_count += 1;
        try self.pushValid(valid);
    }

    fn pushSlot(self: *ValueBuilder, slot: anytype) Allocator.Error!void {
        try self.data.appendSlice(self.arena, std.mem.asBytes(&slot));
    }

    fn pushOffset(self: *ValueBuilder) AppendError!void {
        const end = std.math.cast(i32, self.children[0].length) orelse return error.ValueTooLong;
        try self.pushSlot(end);
    }

    fn pushValid(self: *ValueBuilder, valid: bool) Allocator.Error!void {
        try self.validity.ensureUnusedCapacity(self.arena, 1);
        pushBit(&self.validity, self.length, valid);
        self.length += 1;
    }

    /// The finished column. The builder must not be used afterwards.
    pub fn finish(self: *ValueBuilder) Allocator.Error!Array {
        try pad(u8, self.arena, &self.validity);
        try pad(u8, self.arena, &self.data);
        const children = try self.arena.alloc(Array, self.children.len);
        for (children, self.children) |*child, *builder| child.* = try builder.finish();
        return .{
            .type = self.type,
            .length = self.length,
            .null_count = self.null_count,
            .validity = if (self.null_count == 0) null else self.validity.items.ptr,
            .data = self.data.items.ptr,
            .blocks = try self.blocks.finish(self.arena),
            .children = children,
        };
    }
};

/// The type of a map column's child.
pub fn entriesType(arena: Allocator, map: DataType) Allocator.Error!DataType {
    const fields = try arena.dupe(DataType.Field, &.{
        .{ .name = "key", .type = map.map.key, .nullable = false },
        .{ .name = "value", .type = map.map.value, .nullable = map.map.nullable },
    });
    return .{ .@"struct" = fields };
}

const testing = std.testing;

test "nested values read back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const point: DataType = .{ .@"struct" = &.{
        .{ .name = "x", .type = .int32, .nullable = false },
        .{ .name = "tags", .type = .{ .list = &.{ .element = .string } } },
    } };
    const map: DataType = .{ .map = &.{ .key = .string, .value = point } };
    const rows = [_]Value{
        .{ .entries = &.{
            .{ .key = .{ .bytes = "a" }, .value = .{ .items = &.{ .{ .int = 1 }, .{ .items = &.{ .{ .bytes = "one" }, .null } } } } },
            .{ .key = .{ .bytes = "b" }, .value = .null },
        } },
        .null,
        .{ .entries = &.{} },
        .{ .entries = &.{.{ .key = .{ .bytes = "c" }, .value = .{ .items = &.{ .{ .int = 2 }, .null } } }} },
    };
    var builder: ValueBuilder = try .init(arena, map);
    for (rows) |row| try builder.append(row);
    const column = try builder.finish();
    try testing.expectEqual(1, column.null_count);
    for (rows, 0..) |row, i| try testing.expect(row.eql(try column.get(arena, i)));
    const tail = column.slice(2, 2);
    for (rows[2..], 0..) |row, i| try testing.expect(row.eql(try tail.get(arena, i)));
    try testing.expect(!tail.eql(column.slice(0, 2)));

    try testing.expectError(error.TypeMismatch, builder.append(.{ .int = 1 }));
    var strict: ValueBuilder = try .init(arena, point);
    try testing.expectError(error.UnexpectedNull, strict.append(.{ .items = &.{ .null, .null } }));
}

test "values and nulls read back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var ints: Builder(.int32) = .init(arena.allocator());
    var bools: Builder(.boolean) = .init(arena.allocator());
    for (0..100) |i| {
        if (i % 7 == 0) try ints.appendNull() else try ints.append(@intCast(i));
        if (i % 5 == 0) try bools.appendNull() else try bools.append(i % 3 == 0);
    }
    const a = try ints.finish();
    const b = try bools.finish();
    try testing.expectEqual(15, a.null_count);
    try testing.expectEqual(20, b.null_count);
    for (0..100) |i| {
        try testing.expectEqual(i % 7 == 0, a.isNull(i));
        if (i % 7 != 0) try testing.expectEqual(@as(i32, @intCast(i)), a.value(.int32, i));
        if (i % 5 != 0) try testing.expectEqual(i % 3 == 0, b.value(.boolean, i));
    }
    const part = a.slice(6, 9);
    try testing.expectEqual(2, part.null_count);
    try testing.expectEqual(8, part.value(.int32, 2));
}

test "strings around the inline limit and larger than a block" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const long = try arena.allocator().alloc(u8, Blocks.largest_size + 1);
    @memset(long, 'x');

    const inputs = [_][]const u8{ "", "twelve bytes", "thirteen byte", long, "another value past the limit" };
    var strings: Builder(.string) = .init(arena.allocator());
    for (0..1000) |i| try strings.append(inputs[i % 3]);
    for (inputs) |value| try strings.append(value);
    const column = try strings.finish();
    for (0..1000) |i| try testing.expectEqualStrings(inputs[i % 3], column.value(.string, i));
    for (inputs, 1000..) |value, i| try testing.expectEqualStrings(value, column.value(.string, i));
}

test "buffers are aligned and padded with zeros" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var builder: Builder(.int64) = .init(arena.allocator());
    try builder.append(-1);
    const column = try builder.finish();
    try testing.expect(array.alignment.check(@intFromPtr(column.data)));
    try testing.expectEqualSlices(u8, &@as([56]u8, @splat(0)), column.data[8..64]);
}
