const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    NotFound,
    /// The object is not in the state the condition asks for.
    PreconditionFailed,
    /// Not a usable key. See `validateKey`.
    InvalidKey,
    /// One key is used as a folder by another. Local files cannot store both.
    KeyConflict,
    /// A link to a folder, a socket or a device.
    UnsupportedFile,
    RangeOutOfBounds,
    /// The object got shorter while it was being read.
    ObjectChanged,
    AccessDenied,
    NoSpace,
    /// The device or the service failed.
    IoFailed,
    /// The change may have happened or not: the answer was lost. Read the object
    /// before trying again.
    OutcomeUnknown,
    SystemResources,
} || Allocator.Error || std.Io.Cancelable;

/// Identifies one version of an object. Only equality has a meaning.
pub const ETag = struct {
    buffer: [max]u8 = undefined,
    len: u8 = 0,

    pub const max = 127;

    pub fn init(text: []const u8) ?ETag {
        if (text.len > max) return null;
        var tag: ETag = .{ .len = @intCast(text.len) };
        @memcpy(tag.buffer[0..text.len], text);
        return tag;
    }

    pub fn slice(tag: *const ETag) []const u8 {
        return tag.buffer[0..tag.len];
    }

    pub fn eql(a: ETag, b: ETag) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

/// A part of an object to read. All of `buffer` is filled.
pub const Range = struct { offset: u64, buffer: []u8 };

pub const Condition = union(enum) {
    always,
    if_absent,
    /// Only if the object still is this version.
    if_match: ETag,
};

pub const Entry = struct { key: []const u8, size: u64, etag: ETag };

pub const ListOptions = struct {
    /// Keys that start with this text. It need not end at a `/`.
    prefix: []const u8 = "",
    /// Only keys after this one, to get the next page.
    after: ?[]const u8 = null,
    limit: usize = 1000,
};

pub const Page = struct {
    /// In byte order of the key
    entries: []const Entry,
    /// More keys follow the last entry.
    truncated: bool,
};

/// One version of an object, open for reading. A replaced or deleted object can
/// still be read, or fails with `ObjectChanged`; versions never mix.
pub const Object = struct {
    context: *anyopaque,
    vtable: *const VTable,
    size: u64,
    etag: ETag,

    pub const VTable = struct {
        read: *const fn (*anyopaque, []const Range) Error!void,
        close: *const fn (*anyopaque) void,
        cached: ?*const fn (*anyopaque) u64 = null,
    };

    /// Reads all ranges, several at a time, and returns when no buffer is in use
    /// any more. After an error the contents of the buffers are undefined.
    /// Threads may share an object.
    pub fn read(self: Object, ranges: []const Range) Error!void {
        for (ranges) |range| {
            const end = std.math.add(u64, range.offset, range.buffer.len) catch return error.RangeOutOfBounds;
            if (end > self.size) return error.RangeOutOfBounds;
        }
        return self.vtable.read(self.context, ranges);
    }

    /// Bytes of all reads until now that a cache had
    pub fn cached(self: Object) u64 {
        return if (self.vtable.cached) |of| of(self.context) else 0;
    }

    pub fn close(self: Object) void {
        self.vtable.close(self.context);
    }
};

/// Threads may share a storage.
pub const Storage = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        open: *const fn (*anyopaque, []const u8) Error!Object,
        put: *const fn (*anyopaque, []const u8, []const u8, Condition) Error!ETag,
        list: *const fn (*anyopaque, Allocator, ListOptions) Error!Page,
        delete: *const fn (*anyopaque, []const u8) Error!void,
    };

    pub fn open(self: Storage, key: []const u8) Error!Object {
        try validateKey(key);
        return self.vtable.open(self.context, key);
    }

    /// Stores a whole object. Readers see the old version or the new one. If this
    /// returns, the object survives a crash.
    pub fn put(self: Storage, key: []const u8, bytes: []const u8, condition: Condition) Error!ETag {
        try validateKey(key);
        return self.vtable.put(self.context, key, bytes, condition);
    }

    /// The page lives in `arena`.
    pub fn list(self: Storage, arena: Allocator, options: ListOptions) Error!Page {
        std.debug.assert(options.limit > 0);
        return self.vtable.list(self.context, arena, options);
    }

    /// Deleting an object that does not exist succeeds.
    pub fn delete(self: Storage, key: []const u8) Error!void {
        try validateKey(key);
        return self.vtable.delete(self.context, key);
    }
};

/// Scalake's own files, such as locks, live under this name.
pub const reserved = ".scalake";

/// Keys are UTF-8 names separated by `/`. The rules make a key safe to use as a
/// path below a folder, on every backend, so data can move between them.
pub fn validateKey(key: []const u8) error{InvalidKey}!void {
    if (key.len == 0 or key.len > 1024 or !std.unicode.utf8ValidateSlice(key)) return error.InvalidKey;
    if (std.mem.indexOfScalar(u8, key, 0) != null) return error.InvalidKey;
    var segments = std.mem.splitScalar(u8, key, '/');
    if (std.mem.eql(u8, segments.first(), reserved)) return error.InvalidKey;
    segments.reset();
    while (segments.next()) |segment| {
        if (segment.len == 0 or segment.len > 255) return error.InvalidKey;
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.InvalidKey;
    }
}

test "keys" {
    for ([_][]const u8{ "a", "a/b.parquet", "..a/...", "é/ü", "a/.scalake" }) |good| try validateKey(good);
    for ([_][]const u8{
        "",       "/a",    "a/",       "a//b",             ".",        "..",
        "a/../b", "a/./b", "a\x00b",   "\xff",             ".scalake", ".scalake/lock",
        "a/..",   "../a",  "x" ** 256, "a/" ** 600 ++ "a",
    }) |bad| try std.testing.expectError(error.InvalidKey, validateKey(bad));
}
