//! Reads many ranges of one local file at a time, through io_uring where the
//! kernel offers it and through threads elsewhere.

const std = @import("std");
const builtin = @import("builtin");
const storage = @import("storage.zig");
const Range = storage.Range;
const Error = storage.Error;
const Io = std.Io;
const linux = std.os.linux;

pub const has_ring = builtin.os.tag == .linux;

/// One system call never reads more than this. Linux stops at 2 GiB anyway.
const max_chunk = 1 << 30;

/// Failures planted by tests, below the code that has to cope with them.
pub const Faults = struct {
    /// Every read returns at most this many bytes.
    max_read: usize = max_chunk,
    /// This many reads work, the next one fails.
    fail_after: ?usize = null,
    reads: std.atomic.Value(usize) = .init(0),

    fn next(faults: *Faults) error{IoFailed}!void {
        const n = faults.reads.fetchAdd(1, .monotonic);
        if (faults.fail_after) |limit| if (n == limit) return error.IoFailed;
    }
};

pub const Path = enum { ring, threads };

pub const Reader = struct {
    gpa: std.mem.Allocator,
    io: Io,
    path: Path,
    faults: ?*Faults,
    /// Rings that no batch is using. A batch has a ring to itself.
    mutex: Io.Mutex = .init,
    idle: std.ArrayList(*Ring) = .empty,

    const max_idle = 64;

    /// Without a `path`, takes io_uring if this process may use it. Containers
    /// often forbid it.
    pub fn init(gpa: std.mem.Allocator, io: Io, path: ?Path, faults: ?*Faults) error{ RingUnavailable, OutOfMemory }!Reader {
        var self: Reader = .{ .gpa = gpa, .io = io, .path = path orelse .ring, .faults = faults };
        if (self.path == .threads) return self;
        const ring = Ring.create(gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SystemResources, error.RingUnavailable => {
                if (path != null) return error.RingUnavailable;
                self.path = .threads;
                return self;
            },
        };
        errdefer ring.destroy(gpa);
        try self.idle.append(gpa, ring);
        return self;
    }

    pub fn deinit(self: *Reader) void {
        for (self.idle.items) |ring| ring.destroy(self.gpa);
        self.idle.deinit(self.gpa);
    }

    pub fn read(self: *Reader, file: Io.File, ranges: []const Range) Error!void {
        if (ranges.len == 0) return;
        if (self.path == .threads) return self.readThreads(file, ranges);
        const ring = try self.acquire() orelse return self.readThreads(file, ranges);
        defer self.release(ring);
        return ring.read(self.io, file, ranges, self.faults);
    }

    /// Null when the process has used up what it may have of rings.
    fn acquire(self: *Reader) Error!?*Ring {
        {
            try self.mutex.lock(self.io);
            defer self.mutex.unlock(self.io);
            if (self.idle.pop()) |ring| return ring;
        }
        return Ring.create(self.gpa) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.SystemResources, error.RingUnavailable => null,
        };
    }

    fn release(self: *Reader, ring: *Ring) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.idle.items.len < max_idle) {
                if (self.idle.append(self.gpa, ring)) |_| return else |_| {}
            }
        }
        ring.destroy(self.gpa);
    }

    const max_threads = 16;

    fn readThreads(self: *Reader, file: Io.File, ranges: []const Range) Error!void {
        var work: Work = .{ .io = self.io, .file = file, .ranges = ranges, .faults = self.faults };
        var group: Io.Group = .init;
        for (1..@max(1, @min(ranges.len, max_threads))) |_| {
            // With fewer threads than hoped for the work still gets done
            group.concurrent(self.io, Work.run, .{&work}) catch break;
        }
        work.run();
        group.await(self.io) catch |err| {
            group.cancel(self.io); // returns when the threads are done with the buffers
            return err;
        };
        if (work.failure) |err| return err;
    }
};

const Work = struct {
    io: Io,
    file: Io.File,
    ranges: []const Range,
    faults: ?*Faults,
    next: std.atomic.Value(usize) = .init(0),
    mutex: Io.Mutex = .init,
    failure: ?Error = null,

    fn run(work: *Work) void {
        while (true) {
            const i = work.next.fetchAdd(1, .monotonic);
            if (i >= work.ranges.len) return;
            work.readRange(work.ranges[i]) catch |err| {
                work.next.store(work.ranges.len, .monotonic); // the others stop early
                work.mutex.lockUncancelable(work.io);
                defer work.mutex.unlock(work.io);
                if (work.failure == null) work.failure = err;
                return;
            };
        }
    }

    fn readRange(work: *Work, range: Range) Error!void {
        var done: usize = 0;
        while (done < range.buffer.len) {
            if (work.faults) |faults| try faults.next();
            const rest = range.buffer[done..];
            const part = rest[0..@min(rest.len, if (work.faults) |f| f.max_read else max_chunk)];
            const n = work.file.readPositional(work.io, &.{part}, range.offset + done) catch |err| return switch (err) {
                error.Canceled => error.Canceled,
                error.SystemResources => error.SystemResources,
                else => error.IoFailed,
            };
            if (n == 0) return error.ObjectChanged;
            done += n;
        }
    }
};

const Ring = if (has_ring) LinuxRing else NoRing;

const NoRing = struct {
    fn create(_: std.mem.Allocator) error{ OutOfMemory, SystemResources, RingUnavailable }!*NoRing {
        return error.RingUnavailable;
    }
    fn destroy(_: *NoRing, _: std.mem.Allocator) void {}
    fn read(_: *NoRing, _: Io, _: Io.File, _: []const Range, _: ?*Faults) Error!void {
        unreachable;
    }
};

const LinuxRing = struct {
    ring: linux.IoUring,

    const depth = 64;

    fn create(gpa: std.mem.Allocator) error{ OutOfMemory, SystemResources, RingUnavailable }!*LinuxRing {
        const self = try gpa.create(LinuxRing);
        errdefer gpa.destroy(self);
        self.ring = linux.IoUring.init(depth, 0) catch |err| return switch (err) {
            error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
            else => error.RingUnavailable,
        };
        errdefer self.ring.deinit();
        // Kernels before 5.6 have rings that cannot do a plain read
        const probe = self.ring.get_probe() catch return error.RingUnavailable;
        if (!probe.is_supported(.READ)) return error.RingUnavailable;
        return self;
    }

    fn destroy(self: *LinuxRing, gpa: std.mem.Allocator) void {
        self.ring.deinit();
        gpa.destroy(self);
    }

    const Slot = struct { range: Range, done: usize = 0 };

    /// The kernel writes into the buffers until a read completes, so this never
    /// returns with one in flight, whatever fails.
    fn read(self: *LinuxRing, io: Io, file: Io.File, ranges: []const Range, faults: ?*Faults) Error!void {
        var slots: [depth]Slot = undefined;
        var free: [depth]u8 = undefined;
        for (&free, 0..) |*f, i| f.* = @intCast(i);
        var n_free: usize = depth;
        var next: usize = 0;
        var failure: ?Error = null;

        while (true) {
            while (failure == null and n_free > 0 and next < ranges.len) : (next += 1) {
                if (ranges[next].buffer.len == 0) continue;
                n_free -= 1;
                const slot = free[n_free];
                slots[slot] = .{ .range = ranges[next] };
                self.start(file, slot, &slots[slot], faults) catch |err| {
                    failure = err;
                    n_free += 1;
                };
            }
            if (n_free == depth) return failure orelse {};

            var completions: [depth]linux.io_uring_cqe = undefined;
            const count = self.wait(io, &completions);
            for (completions[0..count]) |completion| {
                const index: u8 = @intCast(completion.user_data);
                const slot = &slots[index];
                const again = finish(slot, completion) catch |err| blk: {
                    failure = failure orelse err;
                    break :blk false;
                };
                if (again and failure == null) {
                    if (self.start(file, index, slot, faults)) |_| continue else |err| failure = err;
                }
                free[n_free] = index;
                n_free += 1;
            }
        }
    }

    fn start(self: *LinuxRing, file: Io.File, index: u8, slot: *Slot, faults: ?*Faults) error{IoFailed}!void {
        if (faults) |f| try f.next();
        const rest = slot.range.buffer[slot.done..];
        const part = rest[0..@min(rest.len, if (faults) |f| f.max_read else max_chunk)];
        // There are as many entries as slots, and `wait` hands all of them over
        _ = self.ring.read(index, file.handle, .{ .buffer = part }, slot.range.offset + slot.done) catch unreachable;
    }

    /// Whether the slot needs another read.
    fn finish(slot: *Slot, completion: linux.io_uring_cqe) Error!bool {
        switch (completion.err()) {
            .SUCCESS => {
                if (completion.res == 0) return error.ObjectChanged;
                slot.done += @intCast(completion.res);
                return slot.done < slot.range.buffer.len;
            },
            .INTR, .AGAIN => return true,
            .NOMEM, .NOBUFS => return error.SystemResources,
            else => return error.IoFailed,
        }
    }

    fn wait(self: *LinuxRing, io: Io, completions: []linux.io_uring_cqe) usize {
        while (true) {
            _ = self.ring.submit_and_wait(1) catch |err| switch (err) {
                error.SignalInterrupt => {},
                // The kernel is short of memory: let reads in flight finish
                error.SystemResources, error.CompletionQueueOvercommitted => {
                    io.sleep(.fromMilliseconds(1), .awake) catch {};
                },
                // Returning would leave the kernel writing into freed buffers
                else => std.debug.panic("io_uring_enter failed: {t}", .{err}),
            };
            const count = self.ring.copy_cqes(completions, 0) catch 0;
            if (count > 0) return count;
        }
    }
};
