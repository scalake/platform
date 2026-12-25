const std = @import("std");
const array = @import("array.zig");
const Array = array.Array;
const Type = array.Type;
const View = array.View;
const Allocator = std.mem.Allocator;

/// Builds one column. All memory comes from `arena`, normally a batch's, and
/// the finished column points straight at it.
pub fn Builder(comptime t: Type) type {
    return struct {
        arena: Allocator,
        length: usize = 0,
        null_count: usize = 0,
        validity: Buffer(u8) = .empty,
        data: Buffer(Slot) = .empty,
        blocks: if (t.isView()) Blocks else void = if (t.isView()) .{} else {},

        const Self = @This();
        const is_view = t.isView();
        /// Booleans are packed, eight to a byte.
        const Slot = switch (t) {
            .boolean => u8,
            .string, .binary => View,
            else => t.Value(),
        };

        pub const AppendError = Allocator.Error || if (is_view) error{ValueTooLong} else error{};

        pub fn init(arena: Allocator) Self {
            return .{ .arena = arena };
        }

        /// Room for `count` values in total, so appends up to there do not move
        /// the buffers. Moved buffers stay in the arena until it is freed.
        pub fn reserve(self: *Self, count: usize) Allocator.Error!void {
            try self.validity.ensureTotalCapacity(self.arena, padded(u8, array.bitmapSize(count)));
            const slots = if (t == .boolean) array.bitmapSize(count) else count;
            try self.data.ensureTotalCapacity(self.arena, padded(Slot, slots));
        }

        pub fn append(self: *Self, value: t.Value()) AppendError!void {
            const slot = if (is_view) try self.blocks.store(self.arena, value) else value;
            try self.push(slot, true);
        }

        pub fn appendNull(self: *Self) Allocator.Error!void {
            try self.push(switch (t) {
                .boolean => false,
                .string, .binary => .empty,
                else => 0,
            }, false);
            self.null_count += 1;
        }

        fn push(self: *Self, slot: if (t == .boolean) bool else Slot, valid: bool) Allocator.Error!void {
            if (self.length % 8 == 0) {
                try self.validity.ensureUnusedCapacity(self.arena, 1);
                if (t == .boolean) try self.data.ensureUnusedCapacity(self.arena, 1);
            }
            if (t != .boolean) try self.data.append(self.arena, slot);
            // Nothing fails from here on, so the buffers stay in step
            pushBit(&self.validity, self.length, valid);
            if (t == .boolean) pushBit(&self.data, self.length, slot);
            self.length += 1;
        }

        /// The finished column. The builder must not be used afterwards.
        pub fn finish(self: *Self) Allocator.Error!Array {
            try pad(u8, self.arena, &self.validity);
            try pad(Slot, self.arena, &self.data);
            return .{
                .type = t,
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
const Blocks = struct {
    done: std.ArrayList([]const u8) = .empty,
    current: std.ArrayList(u8) = .empty,

    const first_size = 4 * 1024;
    const largest_size = 1024 * 1024;

    fn store(self: *Blocks, arena: Allocator, value: []const u8) (Allocator.Error || error{ValueTooLong})!View {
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

    fn finish(self: *Blocks, arena: Allocator) Allocator.Error![]const []const u8 {
        if (self.current.items.len > 0) try self.done.append(arena, self.current.items);
        self.current = .empty;
        return self.done.items;
    }
};

const testing = std.testing;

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
