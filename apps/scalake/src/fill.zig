//! Fills memory. In a safe build every allocation is filled when it begins and
//! when it ends, so that a use of what is not there shows. The routine that
//! comes with Zig writes one byte at a time, which was a third of all the
//! instructions of a query.

const std = @import("std");
const builtin = @import("builtin");

comptime {
    // The one of Zig is weak, so this one is taken
    if (builtin.cpu.arch == .x86_64 and builtin.mode != .Debug and !builtin.link_libc) @export(&fill, .{ .name = "memset" });
}

const Block = @Vector(16, u8);

fn fill(to: ?[*]u8, value: c_int, len: usize) callconv(.c) ?[*]u8 {
    @setRuntimeSafety(false);
    const out = to orelse return to;
    const byte: u8 = @truncate(@as(c_uint, @bitCast(value)));
    if (len < 16) {
        // Both ends, which may overlap
        const all = @as(u64, byte) * 0x0101010101010101;
        inline for (.{ u64, u32, u16, u8 }) |T| if (len >= @sizeOf(T)) {
            const part: T = @truncate(all);
            @as(*align(1) T, @ptrCast(out)).* = part;
            @as(*align(1) T, @ptrCast(out + len - @sizeOf(T))).* = part;
            return to;
        };
        return to;
    }
    if (len >= 4096) {
        // Processors have their own way for much
        var end: [*]u8 = undefined;
        var left: usize = undefined;
        asm volatile ("rep stosb"
            : [end] "={rdi}" (end),
              [left] "={rcx}" (left),
            : [to] "{rdi}" (out),
              [value] "{al}" (byte),
              [len] "{rcx}" (len),
            : .{ .memory = true });
        return to;
    }
    const block: Block = @splat(byte);
    var i: usize = 0;
    while (i + 32 <= len) : (i += 32) {
        @as(*align(1) Block, @ptrCast(out + i)).* = block;
        @as(*align(1) Block, @ptrCast(out + i + 16)).* = block;
    }
    if (i + 16 <= len) @as(*align(1) Block, @ptrCast(out + i)).* = block;
    @as(*align(1) Block, @ptrCast(out + len - 16)).* = block;
    return to;
}

test "fills no more and no less" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    var buffer: [9000]u8 = undefined;
    for (0..300) |i| for ([_]usize{ i, 4000 + i, 8000 + i }) |len| for ([_]usize{ 0, 1, 15 }) |from| {
        for (&buffer) |*b| b.* = 1;
        const got = fill(buffer[from..].ptr, 0x1aa, len);
        try std.testing.expectEqual(buffer[from..].ptr, got.?);
        for (buffer, 0..) |b, at| try std.testing.expectEqual(@as(u8, if (at >= from and at < from + len) 0xaa else 1), b);
    };
}
