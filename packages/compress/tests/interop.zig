//! What tests/interop.py calls to compare with the reference libraries.

const std = @import("std");
const compress = @import("compress");
const gpa = std.heap.smp_allocator;

/// Returns the length of the result, or -1.
export fn run(codec: u32, encode: bool, in: [*]const u8, len: usize, out: [*]u8, capacity: usize) i64 {
    const result = runInner(@enumFromInt(codec), encode, in[0..len], out[0..capacity]) catch |err| {
        std.debug.print("{t}\n", .{err});
        return -1;
    };
    return @intCast(result);
}

fn runInner(codec: compress.Codec, encode: bool, in: []const u8, out: []u8) !usize {
    var context: compress.Context = .init(gpa);
    defer context.deinit();
    if (!encode) {
        try context.decompressInto(codec, in, out);
        return out.len;
    }
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try context.compress(gpa, codec, in, &list);
    if (list.items.len > out.len) return error.NoRoom;
    @memcpy(out[0..list.items.len], list.items);
    return list.items.len;
}
