//! Builds columns, nested ones too, from what was read of their leaves.
//!
//! Every leaf describes all the lists and structs above it with its levels. An
//! entry belongs to a node if its repetition level is at most the node's and its
//! definition level reaches the place where the node is. Any leaf below a node
//! would do; the first is used, and the others must agree about the lengths.

const std = @import("std");
const columnar = @import("columnar");
const column = @import("column.zig");
const Node = @import("schema.zig").Node;
const Array = columnar.Array;
const Output = column.Output;
const Allocator = std.mem.Allocator;

pub const Error = error{
    Corrupt,
    NullMapKey,
    /// A list with more elements than 32-bit positions can count.
    TooLarge,
} || Allocator.Error;

/// `outputs` has the leaves of the whole table column, of which `first` is the
/// number of the first.
pub fn build(arena: Allocator, node: *const Node, outputs: []const Output, first: usize) Error!Array {
    const out = &outputs[node.leaf - first];
    switch (node.shape) {
        .leaf => return leafArray(arena, node, out),
        .fields => |fields| {
            var array = try places(arena, node, out);
            const children = try arena.alloc(Array, fields.len);
            for (children, fields) |*child, *field| {
                child.* = try build(arena, field, outputs, first);
                if (child.length != array.length) return error.Corrupt;
            }
            array.children = children;
            return array;
        },
        .elements => |element| {
            var array = try places(arena, node, out);
            const offsets = try buffer(arena, i32, array.length + 1);
            const count = try fillOffsets(node, element, out, offsets);
            const child = try build(arena, element, outputs, first);
            if (child.length != count) return error.Corrupt;
            if (node.type == .map) if (child.children[0].null_count > 0) return error.NullMapKey;
            array.data = @ptrCast(@alignCast(offsets.ptr));
            array.children = try arena.dupe(Array, &.{child});
            return array;
        },
    }
}

/// Memory for `n` slots, with zeros up to the next boundary.
fn buffer(arena: Allocator, comptime T: type, n: usize) Allocator.Error![]T {
    const alignment = columnar.array.alignment;
    const size = alignment.forward(@max(1, n * @sizeOf(T)));
    const bytes = try columnar.allocUnfilled(arena, u8, alignment, size);
    @memset(bytes[n * @sizeOf(T) ..], 0);
    return @as([*]T, @ptrCast(bytes.ptr))[0..n];
}

/// Goes over the entries that are a place of `node`.
const Places = struct {
    node: *const Node,
    defs: []const u8,
    reps: []const u8,
    i: usize = 0,

    fn of(node: *const Node, out: *const Output) Places {
        return .{ .node = node, .defs = out.defs.items, .reps = out.reps.items };
    }

    /// The definition level at the next place.
    inline fn next(self: *Places) ?u8 {
        while (self.i < self.defs.len) {
            const i = self.i;
            self.i += 1;
            if (self.reps.len > 0 and self.reps[i] > self.node.rep) continue;
            if (self.defs[i] >= self.node.slot_def) return self.defs[i];
        }
        return null;
    }
};

/// An array with length and nulls, but without values.
fn places(arena: Allocator, node: *const Node, out: *const Output) Error!Array {
    var array: Array = .{ .type = node.type, .length = 0, .data = undefined };
    array.data = (try buffer(arena, u8, 0)).ptr[0..0];
    if (out.defs.items.len == 0) {
        array.length = out.places;
        return array;
    }
    var it: Places = .of(node, out);
    while (it.next()) |def| {
        array.length += 1;
        array.null_count += @intFromBool(def < node.def);
    }
    // Under a null parent, what may not be null counts as a value
    if (!node.nullable) array.null_count = 0;
    if (array.null_count > 0) array.validity = try validity(arena, node, out, array.length);
    return array;
}

fn validity(arena: Allocator, node: *const Node, out: *const Output, length: usize) Allocator.Error![*]const u8 {
    const bits = try buffer(arena, u8, columnar.array.bitmapSize(length));
    @memset(bits, 0);
    var it: Places = .of(node, out);
    var i: usize = 0;
    while (it.next()) |def| : (i += 1) bits[i / 8] |= @as(u8, @intFromBool(def >= node.def)) << @intCast(i % 8);
    return bits.ptr;
}

/// Also checks that an entry only continues a list that has begun.
fn fillOffsets(node: *const Node, element: *const Node, out: *const Output, offsets: []i32) Error!usize {
    var count: usize = 0;
    var row: usize = 0;
    var open = false;
    for (out.defs.items, out.reps.items) |def, rep| {
        if (rep > element.rep) continue;
        const has_element = def >= element.slot_def;
        if (rep <= node.rep) {
            open = has_element;
            if (def < node.slot_def) continue;
            offsets[row] = std.math.cast(i32, count) orelse return error.TooLarge;
            row += 1;
        } else if (!open or !has_element) return error.Corrupt;
        count += @intFromBool(has_element);
    }
    offsets[row] = std.math.cast(i32, count) orelse return error.TooLarge;
    return count;
}

fn leafArray(arena: Allocator, node: *const Node, out: *const Output) Error!Array {
    var array = try places(arena, node, out);
    switch (column.slotSize(node.type)) {
        inline 1, 2, 4, 8, 16 => |size| {
            const T = std.meta.Int(.unsigned, size * 8);
            const values = out.slotsAs(T);
            var slots = try buffer(arena, T, array.length);
            if (values.len == array.length) {
                @memcpy(slots, values);
            } else {
                var it: Places = .of(node, out);
                var next: usize = 0;
                for (slots) |*slot| {
                    const has_value = it.next().? >= node.def;
                    slot.* = if (has_value) values[next] else 0;
                    next += @intFromBool(has_value);
                }
            }
            if (size == 1 and node.type == .boolean) {
                const bits = try buffer(arena, u8, columnar.array.bitmapSize(array.length));
                @memset(bits, 0);
                for (slots, 0..) |slot, i| bits[i / 8] |= @as(u8, @intCast(slot)) << @intCast(i % 8);
                slots = bits;
            }
            array.data = @ptrCast(@alignCast(slots.ptr));
        },
        else => unreachable,
    }
    if (columnar.array.Layout.of(node.type) == .views) {
        var blocks = out.blocks;
        array.blocks = try blocks.finish(arena);
    }
    return array;
}
