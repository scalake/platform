//! A window that moves over an object.

const std = @import("std");
const storage = @import("storage");
const Allocator = std.mem.Allocator;

pub const Error = storage.Error || Allocator.Error;

pub const Input = struct {
    gpa: Allocator,
    object: storage.Object,
    /// Bytes of one read, at least
    chunk: usize,
    /// Where the window begins in the object
    offset: u64 = 0,
    window: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Input) void {
        self.window.deinit(self.gpa);
    }

    /// Whether the window reaches the end of the object.
    pub fn atEnd(self: *const Input) bool {
        return self.offset + self.window.items.len == self.object.size;
    }

    /// Forgets the first `done` bytes and reads more behind the rest. A window
    /// that must grow doubles, so long records are not looked at too often.
    pub fn more(self: *Input, done: usize) Error!void {
        const rest = self.window.items.len - done;
        @memmove(self.window.items[0..rest], self.window.items[done..]);
        self.window.items.len = rest;
        self.offset += done;
        const n: usize = @intCast(@min(@max(self.chunk, rest), self.object.size - self.offset - rest));
        try self.window.ensureUnusedCapacity(self.gpa, n);
        try self.object.read(&.{.{ .offset = self.offset + rest, .buffer = self.window.unusedCapacitySlice()[0..n] }});
        self.window.items.len += n;
    }
};
