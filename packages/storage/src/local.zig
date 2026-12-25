const std = @import("std");
const interface = @import("storage.zig");
const reads = @import("reads.zig");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Io = std.Io;
const ETag = interface.ETag;
const Error = interface.Error;

/// Objects as files below one folder.
///
/// Every change takes a lock on `.scalake/lock`, so conditional puts are safe
/// between threads and between processes. Programs that write into the folder
/// without that lock can still race with them.
pub const Local = struct {
    gpa: Allocator,
    io: Io,
    root: Dir,
    reader: reads.Reader,
    options: Options,

    pub const Options = struct {
        /// How to read. Chosen by what the system allows when null.
        path: ?reads.Path = null,
        /// Wait until the disk has the data. Turning it off loses the promise
        /// that a finished put survives a power cut.
        sync: bool = true,
        faults: ?*Faults = null,
    };

    pub const Faults = struct {
        reads: reads.Faults = .{},
        /// The next put fails when its data is written but not yet visible.
        fail_put: bool = false,
    };

    /// `root` must be open for iterating and outlive the storage. The storage must
    /// not move once `storage()` was called.
    pub fn init(gpa: Allocator, io: Io, root: Dir, options: Options) error{ RingUnavailable, OutOfMemory }!Local {
        return .{
            .gpa = gpa,
            .io = io,
            .root = root,
            .reader = try .init(gpa, io, options.path, if (options.faults) |f| &f.reads else null),
            .options = options,
        };
    }

    pub fn deinit(self: *Local) void {
        self.reader.deinit();
    }

    pub fn storage(self: *Local) interface.Storage {
        return .{ .context = self, .vtable = &.{ .open = open, .put = put, .list = list, .delete = delete } };
    }

    const OpenFile = struct {
        local: *Local,
        file: File,

        fn read(context: *anyopaque, ranges: []const interface.Range) Error!void {
            const self: *OpenFile = @ptrCast(@alignCast(context));
            return self.local.reader.read(self.file, ranges);
        }

        fn close(context: *anyopaque) void {
            const self: *OpenFile = @ptrCast(@alignCast(context));
            self.file.close(self.local.io);
            self.local.gpa.destroy(self);
        }
    };

    fn open(context: *anyopaque, key: []const u8) Error!interface.Object {
        const self: *Local = @ptrCast(@alignCast(context));
        // Opening a pipe would block, so look first
        const before = try self.statObject(key) orelse return error.NotFound;
        if (before.kind == .directory) return error.NotFound;
        if (before.kind != .file) return error.UnsupportedFile;
        const file = self.root.openFile(self.io, key, .{}) catch |err| return named(err);
        errdefer file.close(self.io);
        const stat = file.stat(self.io) catch |err| return named(err);
        const opened = try self.gpa.create(OpenFile);
        opened.* = .{ .local = self, .file = file };
        return .{
            .context = opened,
            .vtable = &.{ .read = OpenFile.read, .close = OpenFile.close },
            .size = stat.size,
            .etag = etagOf(stat),
        };
    }

    fn put(context: *anyopaque, key: []const u8, bytes: []const u8, condition: interface.Condition) Error!ETag {
        const self: *Local = @ptrCast(@alignCast(context));
        const io = self.io;
        self.root.createDirPath(io, interface.reserved) catch |err| return named(err);

        var random: [16]u8 = undefined;
        io.random(&random);
        var name_buffer: [64]u8 = undefined;
        const temporary = std.fmt.bufPrint(&name_buffer, "{s}/{x}.tmp", .{ interface.reserved, &random }) catch unreachable;
        const file = self.root.createFile(io, temporary, .{ .exclusive = true }) catch |err| return named(err);
        defer file.close(io);
        errdefer self.root.deleteFile(io, temporary) catch {};
        file.writePositionalAll(io, bytes, 0) catch |err| return named(err);
        // The bulk of the data goes to disk before the lock is taken
        if (self.options.sync) file.sync(io) catch |err| return named(err);
        if (self.options.faults) |faults| if (faults.fail_put) {
            faults.fail_put = false;
            return error.IoFailed;
        };

        const lock = try self.lockChanges();
        defer lock.close(io);
        const current = try self.statObject(key);
        if (current) |stat| if (stat.kind == .directory) return error.KeyConflict;
        switch (condition) {
            .always => {},
            .if_absent => if (current != null) return error.PreconditionFailed,
            .if_match => |etag| if (current == null or !etagOf(current.?).eql(etag)) return error.PreconditionFailed,
        }

        // The file system stamps files with a coarse clock and reuses inodes, so
        // two versions could look the same. This one never repeats.
        var stamp = Io.Clock.real.now(io).nanoseconds;
        if (current) |stat| stamp = @max(stamp, stat.mtime.nanoseconds + 1);
        file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = stamp } } }) catch |err| return named(err);
        if (self.options.sync) file.sync(io) catch |err| return named(err);
        const etag = etagOf(file.stat(io) catch |err| return named(err));

        const parent = std.fs.path.dirnamePosix(key);
        const created = if (parent) |path|
            self.root.createDirPathStatus(io, path, .default_dir) catch |err| return named(err)
        else
            .existed;
        self.root.rename(temporary, self.root, key, io) catch |err| return named(err);
        if (self.options.sync) {
            // The new version can be seen from here on
            self.syncDir(parent) catch return error.OutcomeUnknown;
            // New folders are entries in their own parents
            if (created != .existed) {
                var path = parent;
                while (path) |p| {
                    path = std.fs.path.dirnamePosix(p);
                    self.syncDir(path) catch return error.OutcomeUnknown;
                }
            }
        }
        return etag;
    }

    fn delete(context: *anyopaque, key: []const u8) Error!void {
        const self: *Local = @ptrCast(@alignCast(context));
        const io = self.io;
        const stat = try self.statObject(key) orelse return;
        if (stat.kind == .directory) return;
        self.root.createDirPath(io, interface.reserved) catch |err| return named(err);
        const lock = try self.lockChanges();
        defer lock.close(io);
        self.root.deleteFile(io, key) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return,
            else => return named(err),
        };
        // Folders exist only for the objects in them
        var parent = std.fs.path.dirnamePosix(key);
        while (parent) |path| : (parent = std.fs.path.dirnamePosix(path)) {
            self.root.deleteDir(io, path) catch break;
        }
        if (self.options.sync) self.syncDir(parent) catch return error.OutcomeUnknown;
    }

    fn lockChanges(self: *Local) Error!File {
        return self.root.createFile(self.io, interface.reserved ++ "/lock", .{
            .truncate = false,
            .lock = .exclusive,
        }) catch |err| return named(err);
    }

    /// Null if nothing is there.
    fn statObject(self: *Local, key: []const u8) Error!?File.Stat {
        return self.root.statFile(self.io, key, .{}) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => named(err),
        };
    }

    fn syncDir(self: *Local, path: ?[]const u8) Error!void {
        const dir = if (path) |p|
            self.root.openDir(self.io, p, .{ .iterate = true }) catch |err| return named(err)
        else
            self.root;
        defer if (path != null) dir.close(self.io);
        const file: File = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } };
        file.sync(self.io) catch |err| return named(err);
    }

    fn list(context: *anyopaque, arena: Allocator, options: interface.ListOptions) Error!interface.Page {
        const self: *Local = @ptrCast(@alignCast(context));
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        var walk: Walk = .{ .local = self, .arena = arena, .scratch = scratch.allocator(), .options = options };
        const truncated = try walk.folder(self.root, "");
        return .{ .entries = walk.found.items, .truncated = truncated };
    }
};

const Walk = struct {
    local: *Local,
    arena: Allocator,
    scratch: Allocator,
    options: interface.ListOptions,
    found: std.ArrayList(interface.Entry) = .empty,

    /// Adds what is below `dir`, whose keys start with `base`. True when the page
    /// is full and more would follow.
    fn folder(walk: *Walk, dir: Dir, base: []const u8) Error!bool {
        const io = walk.local.io;
        const prefix = walk.options.prefix;
        // Folders sort with their slash, as they do inside the keys
        var paths: std.ArrayList([]const u8) = .empty;
        var iterator = dir.iterate();
        while (iterator.next(io) catch |err| return named(err)) |entry| {
            if (base.len == 0 and std.mem.eql(u8, entry.name, interface.reserved)) continue;
            // Nothing outside the prefix is looked at, so it cannot fail the listing
            const start = try std.mem.concat(walk.scratch, u8, &.{ base, entry.name });
            if (!std.mem.startsWith(u8, start, prefix) and !std.mem.startsWith(u8, prefix, start)) continue;
            const kind = if (entry.kind == .unknown or entry.kind == .sym_link) blk: {
                const stat = dir.statFile(io, entry.name, .{}) catch |err| switch (err) {
                    error.FileNotFound => continue, // deleted meanwhile, or a dead link
                    else => return named(err),
                };
                // Following links to folders could go round in circles
                if (entry.kind == .sym_link and stat.kind == .directory) return error.UnsupportedFile;
                break :blk stat.kind;
            } else entry.kind;
            const is_dir = kind == .directory;
            const path = if (is_dir) try std.mem.concat(walk.scratch, u8, &.{ start, "/" }) else start;
            const wanted = std.mem.startsWith(u8, path, prefix) or (is_dir and std.mem.startsWith(u8, prefix, path));
            if (!wanted) continue;
            if (!is_dir and kind != .file) return error.UnsupportedFile;
            if (walk.options.after) |after| {
                const inside = is_dir and std.mem.startsWith(u8, after, path);
                if (!inside and !std.mem.lessThan(u8, after, path)) continue;
            }
            try paths.append(walk.scratch, path);
        }
        std.mem.sortUnstable([]const u8, paths.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        for (paths.items) |path| {
            const name = path[base.len..];
            if (path[path.len - 1] == '/') {
                const child = dir.openDir(io, name[0 .. name.len - 1], .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    else => return named(err),
                };
                defer child.close(io);
                if (try walk.folder(child, path)) return true;
                continue;
            }
            const stat = dir.statFile(io, name, .{}) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return named(err),
            };
            if (walk.found.items.len == walk.options.limit) return true;
            try interface.validateKey(path);
            try walk.found.append(walk.arena, .{
                .key = try walk.arena.dupe(u8, path),
                .size = stat.size,
                .etag = etagOf(stat),
            });
        }
        return false;
    }
};

fn etagOf(stat: File.Stat) ETag {
    var tag: ETag = .{};
    const text = std.fmt.bufPrint(&tag.buffer, "{x}-{x}-{x}", .{ stat.inode, stat.mtime.nanoseconds, stat.size }) catch unreachable;
    tag.len = @intCast(text.len);
    return tag;
}

/// The many errors of the operating system, as the few of the interface.
fn named(err: anyerror) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.FileNotFound => error.NotFound,
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.AccessDenied,
        error.NoSpaceLeft, error.DiskQuota, error.FileTooBig => error.NoSpace,
        error.NotDir, error.IsDir, error.PathAlreadyExists => error.KeyConflict,
        error.NameTooLong, error.BadPathName => error.InvalidKey,
        error.SymLinkLoop => error.UnsupportedFile,
        error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.SystemResources,
        else => error.IoFailed,
    };
}

const testing = std.testing;
const conformance = @import("conformance.zig");

const read_paths = if (reads.has_ring) [_]reads.Path{ .ring, .threads } else [_]reads.Path{.threads};

test "the conformance suite passes on every read path, with short reads too" {
    for (read_paths) |path| for ([_]usize{ 1 << 30, 7 }) |max_read| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var faults: Local.Faults = .{ .reads = .{ .max_read = max_read } };
        var local: Local = try .init(testing.allocator, testing.io, tmp.dir, .{ .path = path, .faults = &faults });
        defer local.deinit();
        try testing.expectEqual(path, local.reader.path);
        try conformance.run(testing.allocator, testing.io, local.storage(), "suite/");
        try testing.expect(faults.reads.reads.load(.monotonic) > 0);
    };
}

test "a read that fails at any point is reported, and the next one works" {
    for (read_paths) |path| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var faults: Local.Faults = .{ .reads = .{ .max_read = 100 } };
        var local: Local = try .init(testing.allocator, testing.io, tmp.dir, .{ .path = path, .faults = &faults, .sync = false });
        defer local.deinit();
        const s = local.storage();
        _ = try s.put("a", "0123456789" ** 1000, .always);
        const object = try s.open("a");
        defer object.close();
        // 100 ranges of 100 bytes: 100 reads
        var bytes: [10_000]u8 = undefined;
        var ranges: [100]interface.Range = undefined;
        for (&ranges, 0..) |*r, i| r.* = .{ .offset = i * 100, .buffer = bytes[i * 100 ..][0..100] };
        for (0..100) |n| {
            faults.reads.reads.store(0, .monotonic);
            faults.reads.fail_after = n;
            try testing.expectError(error.IoFailed, object.read(&ranges));
        }
        faults.reads.fail_after = null;
        @memset(&bytes, 0);
        try object.read(&ranges);
        try testing.expectEqualStrings("0123456789" ** 1000, &bytes);
    }
}

test "a file cut short while it is open" {
    for (read_paths) |path| {
        var tmp = testing.tmpDir(.{ .iterate = true });
        defer tmp.cleanup();
        var local: Local = try .init(testing.allocator, testing.io, tmp.dir, .{ .path = path });
        defer local.deinit();
        _ = try local.storage().put("a", "0123456789", .always);
        const object = try local.storage().open("a");
        defer object.close();
        const file = try tmp.dir.openFile(testing.io, "a", .{ .mode = .read_write });
        defer file.close(testing.io);
        try file.setLength(testing.io, 5);
        var buffer: [10]u8 = undefined;
        try testing.expectError(error.ObjectChanged, object.read(&.{.{ .offset = 0, .buffer = &buffer }}));
    }
}

test "a failed put changes nothing and leaves nothing" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var faults: Local.Faults = .{};
    var local: Local = try .init(testing.allocator, testing.io, tmp.dir, .{ .faults = &faults });
    defer local.deinit();
    const s = local.storage();
    const etag = try s.put("a", "old", .always);
    faults.fail_put = true;
    try testing.expectError(error.IoFailed, s.put("a", "new", .always));
    try testing.expectError(error.PreconditionFailed, s.put("a", "new", .if_absent));
    const object = try s.open("a");
    defer object.close();
    try testing.expect(object.etag.eql(etag));

    var state = try tmp.dir.openDir(testing.io, interface.reserved, .{ .iterate = true });
    defer state.close(testing.io);
    var iterator = state.iterate();
    while (try iterator.next(testing.io)) |entry| try testing.expectEqualStrings("lock", entry.name);
}

test "keys against the folders they live in" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var local: Local = try .init(testing.allocator, testing.io, tmp.dir, .{});
    defer local.deinit();
    const s = local.storage();
    _ = try s.put("a/b/c", "", .always);
    try testing.expectError(error.KeyConflict, s.put("a/b", "", .always));
    try testing.expectError(error.KeyConflict, s.put("a/b/c/d", "", .always));
    try testing.expectError(error.NotFound, s.open("a/b"));
    try s.delete("a/b");
    try s.delete("a/b/c");
    _ = try s.put("a", "now a file", .always);

    try tmp.dir.createDir(testing.io, "real", .default_dir);
    try tmp.dir.symLink(testing.io, "real", "link", .{ .is_directory = true });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.UnsupportedFile, s.list(arena.allocator(), .{}));
    try testing.expectEqual(1, (try s.list(arena.allocator(), .{ .prefix = "a" })).entries.len);
}
