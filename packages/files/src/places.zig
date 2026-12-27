//! Where the files of a path are.

const std = @import("std");
const storage = @import("storage");
const Allocator = std.mem.Allocator;
const Io = std.Io;

/// `s3://bucket/a/*.csv` or `a/*.csv`, taken apart
pub const Place = struct {
    store: storage.Storage,
    /// What is before the pattern, as it was written
    base: []const u8,
    /// Within the store
    pattern: []const u8,

    pub fn isPattern(p: Place) bool {
        return storage.glob.prefix(p.pattern).len < p.pattern.len;
    }
};

pub const Error = error{
    /// `http://…` and others
    UnknownScheme,
    /// `s3://` without a bucket or key
    InvalidPath,
} || storage.Error;

/// The stores that were used, to be used again. Not for several threads.
pub const Places = struct {
    gpa: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    folders: std.StringHashMapUnmanaged(*Folder) = .empty,
    buckets: std.StringHashMapUnmanaged(*Bucket) = .empty,
    /// For what is not on this computer. It must outlive the places.
    cache: ?*storage.Cache = null,

    const Folder = struct { dir: Io.Dir, local: storage.Local };
    const Bucket = struct {
        s3: storage.S3,
        cached: ?storage.Cached,

        fn store(b: *Bucket) storage.Storage {
            return if (b.cached) |*c| c.storage() else b.s3.storage();
        }
    };

    pub fn init(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) Places {
        return .{ .gpa = gpa, .io = io, .environ = environ, .arena = .init(gpa) };
    }

    pub fn deinit(p: *Places) void {
        var folders = p.folders.valueIterator();
        while (folders.next()) |folder| {
            folder.*.local.deinit();
            folder.*.dir.close(p.io);
        }
        var buckets = p.buckets.valueIterator();
        while (buckets.next()) |bucket| bucket.*.s3.deinit();
        p.arena.deinit();
    }

    /// The folder of an Iceberg table. `path` must live as long as the result.
    pub fn table(p: *Places, path: []const u8) Error!Place {
        if (std.mem.indexOf(u8, path, "://")) |end| {
            const scheme = path[0..end];
            if (!std.mem.eql(u8, scheme, "s3")) return error.UnknownScheme;
            const rest = path[end + 3 ..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidPath;
            if (slash == 0 or slash + 1 == rest.len) return error.InvalidPath;
            const bucket = try p.bucketNamed(rest[0..slash]);
            var prefix = rest[slash + 1 ..];
            if (std.mem.endsWith(u8, prefix, "/")) prefix = prefix[0 .. prefix.len - 1];
            if (prefix.len == 0) return error.InvalidPath;
            return .{ .store = bucket.store(), .base = path[0 .. end + 3 + slash + 1], .pattern = prefix };
        }
        var folder_path = path;
        if (std.mem.endsWith(u8, folder_path, "/")) folder_path = folder_path[0 .. folder_path.len - 1];
        if (folder_path.len == 0) return error.InvalidPath;
        const folder = try p.folderNamed(folder_path);
        return .{ .store = folder.local.storage(), .base = folder_path, .pattern = "" };
    }

    /// `path` must live as long as the result.
    pub fn find(p: *Places, path: []const u8) Error!Place {
        if (std.mem.indexOf(u8, path, "://")) |end| {
            const scheme = path[0..end];
            if (!std.mem.eql(u8, scheme, "s3")) return error.UnknownScheme;
            const rest = path[end + 3 ..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return error.InvalidPath;
            if (slash == 0 or slash + 1 == rest.len) return error.InvalidPath;
            const bucket = try p.bucketNamed(rest[0..slash]);
            return .{ .store = bucket.store(), .base = path[0 .. end + 3 + slash + 1], .pattern = rest[slash + 1 ..] };
        }
        // The folder down to the first name with a pattern in it
        const plain = storage.glob.prefix(path);
        const base = path[0..if (std.mem.lastIndexOfScalar(u8, plain, '/')) |slash| slash + 1 else 0];
        if (base.len == path.len) return error.InvalidPath;
        const folder = try p.folderNamed(base);
        return .{ .store = folder.local.storage(), .base = base, .pattern = path[base.len..] };
    }

    fn folderNamed(p: *Places, path: []const u8) Error!*Folder {
        if (p.folders.get(path)) |found| return found;
        const arena = p.arena.allocator();
        const own = try arena.dupe(u8, path);
        const folder = try arena.create(Folder);
        folder.dir = Io.Dir.cwd().openDir(p.io, if (path.len == 0) "." else path, .{ .iterate = true }) catch |err| return switch (err) {
            error.FileNotFound, error.NotDir, error.BadPathName, error.NameTooLong => error.NotFound,
            error.AccessDenied, error.PermissionDenied => error.AccessDenied,
            error.Canceled => error.Canceled,
            else => error.IoFailed,
        };
        errdefer folder.dir.close(p.io);
        folder.local = storage.Local.init(p.gpa, p.io, folder.dir, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.RingUnavailable => error.SystemResources,
        };
        errdefer folder.local.deinit();
        try p.folders.put(arena, own, folder);
        return folder;
    }

    fn bucketNamed(p: *Places, name: []const u8) Error!*Bucket {
        if (p.buckets.get(name)) |found| return found;
        const arena = p.arena.allocator();
        const own = try arena.dupe(u8, name);
        const bucket = try arena.create(Bucket);
        const region = p.environ.get("AWS_REGION") orelse p.environ.get("AWS_DEFAULT_REGION") orelse "us-east-1";
        const endpoint = p.environ.get("AWS_ENDPOINT_URL_S3") orelse p.environ.get("AWS_ENDPOINT_URL");
        // Buckets of the same name can be in another cloud
        const full = try std.fmt.allocPrint(arena, "s3 {s} {s} {s}", .{ endpoint orelse "", region, own });
        bucket.* = .{ .cached = null, .s3 = storage.S3.init(p.gpa, p.io, .{
            .bucket = own,
            .region = region,
            .endpoint = endpoint,
            .credentials = .{ .chain = p.environ },
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidOptions => error.InvalidPath,
        } };
        errdefer bucket.s3.deinit();
        if (p.cache) |cache| bucket.cached = .{ .cache = cache, .inner = bucket.s3.storage(), .name = full };
        try p.buckets.put(arena, own, bucket);
        return bucket;
    }
};
