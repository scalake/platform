//! Memory for one query. Large blocks are kept when they are given back, and used
//! again: to get them from the system and to return them makes all threads of the
//! process wait for each other.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Blocks = struct {
    child: Allocator,
    shards: [16]Shard = @splat(.{}),
    /// Bytes that wait to be used again
    kept: std.atomic.Value(usize) = .init(0),
    most_kept: usize = 256 << 20,

    /// Smaller ones are quick anyway.
    const smallest = 32 << 10;
    const largest = 1 << 30;
    /// Four sizes from each power of two to the next
    const class_count = (std.math.log2_int(usize, largest) - std.math.log2_int(usize, smallest)) * 4 + 1;
    const alignment: Alignment = .fromByteUnits(std.heap.page_size_min);

    const Free = struct { next: ?*Free };
    const Shard = struct {
        lock: std.atomic.Value(bool) = .init(false),
        first: [class_count]?*Free = @splat(null),
        _: void align(std.atomic.cache_line) = {},

        /// It is held for a few instructions, and seldom by another thread.
        fn acquire(s: *Shard) void {
            while (s.lock.swap(true, .acquire)) std.atomic.spinLoopHint();
        }
        fn release(s: *Shard) void {
            s.lock.store(false, .release);
        }
    };

    pub fn deinit(b: *Blocks) void {
        for (&b.shards) |*s| for (&s.first, 0..) |*first, class| {
            while (first.*) |f| {
                first.* = f.next;
                b.child.rawFree(bytesOf(f, class), alignment, @returnAddress());
            }
        };
    }

    pub fn allocator(b: *Blocks) Allocator {
        return .{ .ptr = b, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }

    fn classOf(length: usize, a: Alignment) ?usize {
        if (length <= smallest / 2 or length > largest or a.compare(.gt, alignment)) return null;
        if (length <= smallest) return 0;
        const below = std.math.log2_int(usize, length - 1);
        const quarter = @as(usize, 1) << (below - 2);
        const steps = (length - (@as(usize, 1) << below) + quarter - 1) / quarter;
        return (below - std.math.log2_int(usize, smallest)) * 4 + steps;
    }
    fn sizeOf(class: usize) usize {
        const base = @as(usize, smallest) << @intCast(class / 4);
        return base + base / 4 * (class % 4);
    }
    fn bytesOf(f: *Free, class: usize) []u8 {
        return @as([*]u8, @ptrCast(f))[0..sizeOf(class)];
    }
    fn shard(b: *Blocks) *Shard {
        return &b.shards[std.Thread.getCurrentId() % b.shards.len];
    }

    fn alloc(context: *anyopaque, length: usize, a: Alignment, ra: usize) ?[*]u8 {
        const b: *Blocks = @ptrCast(@alignCast(context));
        const class = classOf(length, a) orelse return b.child.rawAlloc(length, a, ra);
        const s = b.shard();
        s.acquire();
        const found = s.first[class];
        if (found) |f| s.first[class] = f.next;
        s.release();
        if (found) |f| {
            _ = b.kept.fetchSub(sizeOf(class), .monotonic);
            return @ptrCast(f);
        }
        return b.child.rawAlloc(sizeOf(class), alignment, ra);
    }

    fn free(context: *anyopaque, memory: []u8, a: Alignment, ra: usize) void {
        const b: *Blocks = @ptrCast(@alignCast(context));
        const class = classOf(memory.len, a) orelse return b.child.rawFree(memory, a, ra);
        const size = sizeOf(class);
        if (b.kept.fetchAdd(size, .monotonic) + size > b.most_kept) {
            _ = b.kept.fetchSub(size, .monotonic);
            return b.child.rawFree(memory.ptr[0..size], alignment, ra);
        }
        const f: *Free = @ptrCast(@alignCast(memory.ptr));
        const s = b.shard();
        s.acquire();
        f.next = s.first[class];
        s.first[class] = f;
        s.release();
    }

    fn resize(context: *anyopaque, memory: []u8, a: Alignment, length: usize, ra: usize) bool {
        const b: *Blocks = @ptrCast(@alignCast(context));
        const before = classOf(memory.len, a);
        if (before != classOf(length, a)) return false;
        return before != null or b.child.rawResize(memory, a, length, ra);
    }

    fn remap(context: *anyopaque, memory: []u8, a: Alignment, length: usize, ra: usize) ?[*]u8 {
        const b: *Blocks = @ptrCast(@alignCast(context));
        const before = classOf(memory.len, a) orelse {
            if (classOf(length, a) != null) return null;
            return b.child.rawRemap(memory, a, length, ra);
        };
        const after = classOf(length, a) orelse return null;
        if (before == after) return memory.ptr;
        // The system moves large blocks without copying them, which matters for
        // lists that grow
        return b.child.rawRemap(memory.ptr[0..sizeOf(before)], alignment, sizeOf(after), ra);
    }
};

test "blocks are used again, and none is too small" {
    var blocks: Blocks = .{ .child = std.testing.allocator };
    defer blocks.deinit();
    const a = blocks.allocator();
    var random: std.Random.DefaultPrng = .init(1);
    const r = random.random();
    var live: [40][]u8 = @splat(&.{});
    defer for (live) |l| a.free(l);
    for (0..4000) |i| {
        const slot = &live[r.uintLessThan(usize, live.len)];
        for (slot.*) |x| if (x != @as(u8, @truncate(slot.len))) return error.TestUnexpectedResult;
        const length = r.uintLessThan(usize, @as(usize, 1) << @intCast(r.uintLessThan(u6, 19)));
        if (i % 3 == 0) slot.* = try a.realloc(slot.*, length) else {
            a.free(slot.*);
            slot.* = try a.alloc(u8, length);
        }
        @memset(slot.*, @truncate(length));
    }
    for (Blocks.smallest / 2 + 1..300_000) |length| {
        const class = Blocks.classOf(length, .@"1").?;
        try std.testing.expect(Blocks.sizeOf(class) >= length);
        if (class > 0) try std.testing.expect(Blocks.sizeOf(class - 1) < length);
    }
    try std.testing.expectEqual(Blocks.class_count - 1, Blocks.classOf(Blocks.largest, .@"1").?);
    try std.testing.expectEqual(Blocks.largest, Blocks.sizeOf(Blocks.class_count - 1));
}
