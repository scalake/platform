const std = @import("std");
const builtin = @import("builtin");
const array = @import("array.zig");
const types = @import("types");
const Array = array.Array;
const View = array.View;
const Allocator = std.mem.Allocator;

/// Row `row` of part `part`. `Pick.none` is a null.
pub const Pick = struct {
    part: u32 = 0,
    row: u32,
    pub const none: Pick = .{ .part = std.math.maxInt(u32), .row = 0 };
};

/// Zeroed memory of whole vectors.
pub fn allocBuffer(arena: Allocator, bytes: usize) Allocator.Error![]align(64) u8 {
    const out = try allocUnfilled(arena, u8, array.alignment, array.alignment.forward(@max(1, bytes)));
    @memset(out, 0);
    return out;
}

/// Memory that is about to be written as a whole. A safe build fills what
/// `Allocator.alloc` gives, which for the buffers of every batch takes longer
/// than some of the work on them. A debug build, and so the tests, still does.
pub fn allocUnfilled(gpa: Allocator, comptime T: type, comptime alignment: ?std.mem.Alignment, n: usize) Allocator.Error![]align(if (alignment) |a| a.toByteUnits() else @alignOf(T)) T {
    if (builtin.mode == .Debug or n == 0) return gpa.alignedAlloc(T, alignment, n);
    const size = std.math.mul(usize, n, @sizeOf(T)) catch return error.OutOfMemory;
    const bytes = gpa.rawAlloc(size, alignment orelse .of(T), @returnAddress()) orelse return error.OutOfMemory;
    return @as([*]align(if (alignment) |a| a.toByteUnits() else @alignOf(T)) T, @ptrCast(@alignCast(bytes)))[0..n];
}

/// For memory of `alloc` or `allocUnfilled`
pub fn freeUnfilled(gpa: Allocator, memory: anytype) void {
    const slice = @typeInfo(@TypeOf(memory)).pointer;
    if (builtin.mode == .Debug or memory.len == 0) return gpa.free(memory);
    gpa.rawFree(@ptrCast(@constCast(memory)), .fromByteUnits(slice.alignment orelse @alignOf(slice.child)), @returnAddress());
}

/// A new column made of these rows of one
pub fn take(arena: Allocator, from: Array, rows: []const u32) (Allocator.Error || error{ValueTooLong})!Array {
    if (from.null_count == 0 and array.Layout.of(from.type) == .fixed) switch (array.slotSize(from.type)) {
        inline 1, 2, 4, 8, 16 => |size| {
            const T = std.meta.Int(.unsigned, size * 8);
            const data = try allocUnfilled(arena, u8, array.alignment, array.alignment.forward(@max(1, rows.len * size)));
            @memset(data[rows.len * size ..], 0);
            const to: [*]T = @ptrCast(data.ptr);
            const values: []const T = @as([*]const T, @ptrCast(@alignCast(from.data)))[from.offset..][0..from.length];
            for (rows, to) |row, *slot| slot.* = values[row];
            return .{ .type = from.type, .length = rows.len, .data = data.ptr };
        },
        else => unreachable,
    };
    const picks = try allocUnfilled(arena, Pick, null, rows.len);
    for (picks, rows) |*p, row| p.* = .{ .row = row };
    return gather(arena, from.type, &.{from}, picks);
}

/// A new column made of the picked rows. All parts have the type `t`. Long
/// strings are not copied: they stay where the parts keep them.
pub fn gather(arena: Allocator, t: types.DataType, parts: []const Array, picks: []const Pick) (Allocator.Error || error{ValueTooLong})!Array {
    var out: Array = .{ .type = t, .length = picks.len, .data = (try allocBuffer(arena, 0)).ptr };
    const may_be_null = for (picks) |p| {
        if (p.part == Pick.none.part) break true;
    } else for (parts) |p| {
        if (p.null_count > 0) break true;
    } else false;
    if (may_be_null) {
        const validity = try allocBuffer(arena, array.bitmapSize(picks.len));
        for (picks, 0..) |p, i| {
            if (p.part == Pick.none.part or parts[p.part].isNull(p.row)) {
                out.null_count += 1;
            } else setBit(validity.ptr, i);
        }
        if (out.null_count > 0) out.validity = validity.ptr;
    }
    switch (array.Layout.of(t)) {
        .bits => {
            const data = try allocBuffer(arena, array.bitmapSize(picks.len));
            for (picks, 0..) |p, i| {
                if (p.part != Pick.none.part and array.getBit(parts[p.part].data, parts[p.part].offset + p.row)) setBit(data.ptr, i);
            }
            out.data = data.ptr;
        },
        .fixed => switch (array.slotSize(t)) {
            inline 1, 2, 4, 8, 16 => |size| {
                const T = std.meta.Int(.unsigned, size * 8);
                const data = try allocBuffer(arena, picks.len * size);
                const to: [*]T = @ptrCast(data.ptr);
                if (parts.len == 1 and out.null_count == 0) {
                    const from: [*]const T = @ptrCast(parts[0].data);
                    for (picks, to) |p, *slot| slot.* = from[parts[0].offset + p.row];
                } else for (picks, to) |p, *slot| {
                    if (p.part == Pick.none.part) continue;
                    const from: [*]const T = @ptrCast(parts[p.part].data);
                    slot.* = from[parts[p.part].offset + p.row];
                }
                out.data = data.ptr;
            },
            else => unreachable,
        },
        .views => {
            var blocks: std.ArrayList([]const u8) = .empty;
            const first = try arena.alloc(i32, parts.len);
            for (parts, first) |p, *f| {
                f.* = std.math.cast(i32, blocks.items.len) orelse return error.ValueTooLong;
                try blocks.appendSlice(arena, p.blocks);
            }
            const data = try allocBuffer(arena, picks.len * @sizeOf(View));
            const to: [*]View = @ptrCast(data.ptr);
            for (picks, to) |p, *slot| {
                slot.* = .empty;
                if (p.part == Pick.none.part or parts[p.part].isNull(p.row)) continue;
                slot.* = parts[p.part].views()[p.row];
                if (!slot.isInline()) slot.data.ref.block += first[p.part];
            }
            out.data = data.ptr;
            out.blocks = blocks.items;
        },
        .offsets => {
            const data = try allocBuffer(arena, (picks.len + 1) * 4);
            const to: [*]i32 = @ptrCast(data.ptr);
            const children = try arena.alloc(Array, parts.len);
            for (children, parts) |*c, p| c.* = p.children[0];
            var inner: std.ArrayList(Pick) = .empty;
            for (picks, 1..) |p, i| {
                if (p.part != Pick.none.part and !parts[p.part].isNull(p.row)) {
                    const range = parts[p.part].offsets()[p.row..][0..2];
                    for (@intCast(range[0])..@intCast(range[1])) |row| try inner.append(arena, .{ .part = p.part, .row = @intCast(row) });
                }
                to[i] = std.math.cast(i32, inner.items.len) orelse return error.ValueTooLong;
            }
            const child_type = if (parts.len > 0) children[0].type else switch (t) {
                .list => |l| l.element,
                else => try @import("builder.zig").entriesType(arena, t),
            };
            out.data = data.ptr;
            out.children = try arena.dupe(Array, &.{try gather(arena, child_type, children, inner.items)});
        },
        .none => {
            const fields = t.@"struct";
            const out_children = try arena.alloc(Array, fields.len);
            const columns = try arena.alloc(Array, parts.len);
            for (out_children, fields, 0..) |*o, f, k| {
                for (columns, parts) |*c, p| c.* = p.children[k].slice(p.offset, p.length);
                o.* = try gather(arena, f.type, columns, picks);
            }
            out.children = out_children;
        },
    }
    return out;
}

/// Like `gather`, but nothing points into the parts afterwards.
pub fn copy(arena: Allocator, t: types.DataType, parts: []const Array, picks: []const Pick) (Allocator.Error || error{ValueTooLong})!Array {
    var out = try gather(arena, t, parts, picks);
    try own(arena, &out);
    return out;
}

fn own(arena: Allocator, a: *Array) (Allocator.Error || error{ValueTooLong})!void {
    if (a.blocks.len > 0) {
        var blocks: @import("builder.zig").Blocks = .{};
        // Fresh from `gather`, so nobody else has them
        for (@constCast(a.views())) |*view| if (!view.isInline()) {
            const ref = view.data.ref;
            view.* = try blocks.store(arena, a.blocks[@intCast(ref.block)][@intCast(ref.offset)..][0..@intCast(view.len)]);
        };
        a.blocks = try blocks.finish(arena);
    }
    for (@constCast(a.children)) |*child| try own(arena, child);
}

pub fn setBit(bitmap: [*]u8, index: usize) void {
    bitmap[index / 8] |= @as(u8, 1) << @intCast(index % 8);
}

test "gather agrees with taking values one by one" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Value = types.Value;
    const text = "longer than twelve bytes";
    const list: types.DataType = .{ .list = &.{ .element = .string } };
    const record: types.DataType = .{ .@"struct" = &.{ .{ .name = "a", .type = .boolean }, .{ .name = "b", .type = list } } };
    const map: types.DataType = .{ .map = &.{ .key = .int32, .value = .string } };
    const cases = [_]struct { types.DataType, [2]Value }{
        .{ .boolean, .{ .{ .boolean = true }, .{ .boolean = false } } },
        .{ .int8, .{ .{ .int = -3 }, .{ .int = 7 } } },
        .{ .{ .decimal = .{ .precision = 38, .scale = 2 } }, .{ .{ .int = -3 }, .{ .int = 1 << 90 } } },
        .{ .string, .{ .{ .bytes = text }, .{ .bytes = "ab" } } },
        .{ list, .{ .{ .items = &.{ .{ .bytes = text }, .null } }, .{ .items = &.{} } } },
        .{ record, .{ .{ .items = &.{ .{ .boolean = true }, .null } }, .{ .items = &.{ .null, .{ .items = &.{.{ .bytes = text }} } } } } },
        .{ map, .{ .{ .entries = &.{.{ .key = .{ .int = 1 }, .value = .{ .bytes = text } }} }, .{ .entries = &.{} } } },
    };
    var prng: std.Random.DefaultPrng = .init(5);
    const r = prng.random();
    for (cases) |c| for (0..50) |_| {
        var parts: [3]Array = undefined;
        for (&parts) |*p| {
            var b: @import("builder.zig").ValueBuilder = try .init(arena, c[0]);
            for (0..20) |_| try b.append(if (r.uintLessThan(u8, 4) == 0) .null else c[1][r.uintLessThan(usize, 2)]);
            const start = r.uintLessThan(usize, 10);
            p.* = (try b.finish()).slice(start, 10);
        }
        var picks: [70]Pick = undefined;
        var expected: @import("builder.zig").ValueBuilder = try .init(arena, c[0]);
        for (&picks) |*p| {
            p.* = if (r.uintLessThan(u8, 8) == 0) .none else .{ .part = r.uintLessThan(u32, 3), .row = r.uintLessThan(u32, 10) };
            try expected.append(if (p.part > 2) .null else try parts[p.part].get(arena, p.row));
        }
        try std.testing.expect((try expected.finish()).eql(try gather(arena, c[0], &parts, &picks)));
        try std.testing.expectEqual(0, (try gather(arena, c[0], &.{}, &.{})).length);
    };
}
