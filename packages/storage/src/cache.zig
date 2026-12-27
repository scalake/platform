//! Keeps what was read of objects, in memory and in a folder, so that it is not
//! fetched again. Opening an object still asks the store which version is there,
//! and what is kept belongs to one version, so nothing old is ever returned.
//!
//! It keeps the ranges that were read and nothing around them. What fails here is
//! a miss: a cache must not make a query fail.

const std = @import("std");
const interface = @import("storage.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Range = interface.Range;
const Error = interface.Error;
const Hash = std.crypto.hash.sha2.Sha256;

/// Of a store, a key, a version and a size
const Id = [Hash.digest_length]u8;

pub const Cache = struct {
    gpa: Allocator,
    io: Io,
    options: Options,
    mutex: Io.Mutex = .init,
    entries: std.AutoHashMapUnmanaged(Id, *Entry) = .empty,
    /// Packs in memory. The first was not used for the longest time.
    recent: std.DoublyLinkedList = .{},
    memory_used: u64 = 0,
    disk: ?Disk = null,

    pub const Options = struct {
        /// Bytes to keep in memory
        memory: u64 = 256 << 20,
        /// Null keeps nothing on disk
        dir: ?[]const u8 = null,
        /// Bytes to keep there
        disk: u64 = 10 << 30,
    };

    /// `error.IoFailed` if the folder cannot be used
    pub fn init(gpa: Allocator, io: Io, options: Options) error{ IoFailed, Canceled }!Cache {
        var cache: Cache = .{ .gpa = gpa, .io = io, .options = options };
        if (options.dir) |path| cache.disk = try .open(io, path);
        return cache;
    }

    /// All its objects must be closed.
    pub fn deinit(c: *Cache) void {
        while (c.recent.first) |node| c.forget(@fieldParentPtr("node", node));
        var entries = c.entries.valueIterator();
        while (entries.next()) |entry| {
            std.debug.assert(entry.*.opens == 0);
            c.destroyEntry(entry.*);
        }
        c.entries.deinit(c.gpa);
        if (c.disk) |*disk| disk.dir.close(c.io);
    }

    /// Bytes in memory now
    pub fn used(c: *Cache) u64 {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.memory_used;
    }

    fn destroyEntry(c: *Cache, entry: *Entry) void {
        for (entry.files.items) |file| c.release(file);
        entry.files.deinit(c.gpa);
        entry.memory.items.deinit(c.gpa);
        entry.disk.items.deinit(c.gpa);
        c.gpa.destroy(entry);
    }

    /// With the mutex. Those that use the pack now keep it until they are done.
    fn forget(c: *Cache, pack: *Pack) void {
        const entry = pack.entry;
        switch (pack.where) {
            .memory => {
                c.recent.remove(&pack.node);
                c.memory_used -= pack.size;
                entry.memory.drop(pack);
            },
            .disk => {
                entry.disk.drop(pack);
                const i = std.mem.indexOfScalar(*Pack, entry.files.items, pack).?;
                _ = entry.files.swapRemove(i);
            },
        }
        c.release(pack);
        c.maybeDrop(entry);
    }

    fn maybeDrop(c: *Cache, entry: *Entry) void {
        if (entry.opens > 0 or entry.memory.items.items.len > 0) return;
        _ = c.entries.remove(entry.id);
        c.destroyEntry(entry);
    }

    /// With the mutex
    fn release(c: *Cache, pack: *Pack) void {
        pack.refs -= 1;
        if (pack.refs > 0) return;
        switch (pack.where) {
            .memory => |bytes| c.gpa.free(bytes),
            .disk => |file| c.gpa.free(file.hashes),
        }
        c.gpa.destroy(pack);
    }

    /// Takes what is there. The rest goes to `missing`.
    fn fromMemory(c: *Cache, arena: Allocator, entry: *Entry, ranges: []const Range, missing: *std.ArrayList(Range)) Allocator.Error!u64 {
        var parts: std.ArrayList(Part) = .empty;
        {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            errdefer for (parts.items) |part| c.release(part.pack);
            for (ranges) |range| try entry.memory.find(arena, range, &parts, missing);
            for (parts.items) |part| {
                c.recent.remove(&part.pack.node);
                c.recent.append(&part.pack.node);
            }
        }
        var bytes: u64 = 0;
        for (parts.items) |part| {
            @memcpy(part.buffer, part.pack.where.memory[@intCast(part.at)..][0..part.buffer.len]);
            bytes += part.buffer.len;
        }
        c.releaseAll(parts.items);
        return bytes;
    }

    fn fromDisk(c: *Cache, arena: Allocator, entry: *Entry, ranges: []const Range, missing: *std.ArrayList(Range)) (Allocator.Error || Io.Cancelable)!u64 {
        const disk = if (c.disk) |*d| d else {
            try missing.appendSlice(arena, ranges);
            return 0;
        };
        var parts: std.ArrayList(Part) = .empty;
        {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            errdefer for (parts.items) |part| c.release(part.pack);
            for (ranges) |range| try entry.disk.find(arena, range, &parts, missing);
        }
        defer c.releaseAll(parts.items);
        // Those of one file together
        std.mem.sortUnstable(Part, parts.items, {}, Part.before);
        var bytes: u64 = 0;
        var i: usize = 0;
        while (i < parts.items.len) {
            const pack = parts.items[i].pack;
            var end = i + 1;
            while (end < parts.items.len and parts.items[end].pack == pack) end += 1;
            const same = parts.items[i..end];
            i = end;
            if (disk.read(c.io, arena, entry.id, pack, same)) |_| {
                for (same) |part| bytes += part.buffer.len;
            } else |err| {
                if (err == error.Canceled) return error.Canceled;
                // Damaged, or removed by another process
                for (same) |part| try missing.append(arena, .{ .offset = part.offset, .buffer = part.buffer });
                if (err == error.Damaged) disk.remove(c.io, entry.id, pack.where.disk.name);
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                if (std.mem.indexOfScalar(*Pack, entry.files.items, pack) != null) c.forget(pack);
            }
        }
        return bytes;
    }

    fn releaseAll(c: *Cache, parts: []const Part) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (parts) |part| c.release(part.pack);
    }

    /// Keeps what was fetched, in packs that can go one by one
    fn keep(c: *Cache, arena: Allocator, entry: *Entry, ranges: []const Range) (Allocator.Error || Io.Cancelable)!void {
        var first: usize = 0;
        var done: usize = 0;
        while (first < ranges.len) {
            var spans: std.ArrayList(Range) = .empty;
            var size: usize = 0;
            while (first < ranges.len and size < pack_size and spans.items.len < max_spans) {
                const rest = ranges[first].buffer[done..];
                const n = @min(rest.len, pack_size - size);
                if (n > 0) try spans.append(arena, .{ .offset = ranges[first].offset + done, .buffer = rest[0..n] });
                size += n;
                done += n;
                if (done == ranges[first].buffer.len) {
                    first += 1;
                    done = 0;
                }
            }
            if (spans.items.len == 0) return;
            if (weigh(size, spans.items.len) <= c.options.memory) try c.keepInMemory(entry, spans.items, size);
            if (c.disk) |*disk| if (size <= c.options.disk / 4) {
                const file = try disk.write(c.io, c.gpa, arena, entry.id, spans.items, size, c.options.disk) orelse continue;
                try c.addFile(entry, file);
            };
        }
    }

    fn weigh(bytes: usize, spans: usize) u64 {
        return bytes + spans * @sizeOf(Span) + @sizeOf(Pack);
    }

    fn keepInMemory(c: *Cache, entry: *Entry, spans: []const Range, size: usize) Allocator.Error!void {
        const bytes = try c.gpa.alloc(u8, size);
        errdefer c.gpa.free(bytes);
        var at: usize = 0;
        for (spans) |span| {
            @memcpy(bytes[at..][0..span.buffer.len], span.buffer);
            at += span.buffer.len;
        }
        const pack = try c.gpa.create(Pack);
        errdefer c.gpa.destroy(pack);
        pack.* = .{ .entry = entry, .size = weigh(size, spans.len), .where = .{ .memory = bytes } };

        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        errdefer entry.memory.drop(pack);
        at = 0;
        var added = false;
        for (spans) |span| {
            added = try entry.memory.add(c.gpa, .{ .from = span.offset, .to = span.offset + span.buffer.len, .pack = pack, .at = at }) or added;
            at += span.buffer.len;
        }
        // Another thread fetched the same
        if (!added) return c.release(pack);
        c.recent.append(&pack.node);
        c.memory_used += pack.size;
        while (c.memory_used > c.options.memory) c.forget(@fieldParentPtr("node", c.recent.first.?));
    }

    fn addFile(c: *Cache, entry: *Entry, file: Disk.File) Allocator.Error!void {
        const pack = c.gpa.create(Pack) catch |err| {
            c.gpa.free(file.hashes);
            return err;
        };
        pack.* = .{ .entry = entry, .size = file.size, .where = .{ .disk = .{ .name = file.name, .hashes = file.hashes, .payload = file.payload, .size = file.size, .used = file.used } } };
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        errdefer {
            entry.disk.drop(pack);
            c.release(pack);
        }
        try entry.files.ensureUnusedCapacity(c.gpa, 1);
        var at: u64 = 0;
        for (file.spans) |span| {
            _ = try entry.disk.add(c.gpa, .{ .from = span.from, .to = span.from + span.len, .pack = pack, .at = at });
            at += span.len;
        }
        entry.files.appendAssumeCapacity(pack);
    }

    /// Holds the entry until `leave`
    fn enter(c: *Cache, id: Id) (Allocator.Error || Io.Cancelable)!*Entry {
        const entry, const is_new = found: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            const slot = try c.entries.getOrPut(c.gpa, id);
            if (!slot.found_existing) {
                errdefer _ = c.entries.remove(id);
                slot.value_ptr.* = try c.gpa.create(Entry);
                slot.value_ptr.*.* = .{ .id = id };
            }
            slot.value_ptr.*.opens += 1;
            break :found .{ slot.value_ptr.*, !slot.found_existing };
        };
        errdefer c.leave(entry);
        if (is_new) if (c.disk) |*disk| {
            var arena: std.heap.ArenaAllocator = .init(c.gpa);
            defer arena.deinit();
            for (try disk.find(c.io, c.gpa, arena.allocator(), id)) |file| c.addFile(entry, file) catch {};
        };
        return entry;
    }

    fn leave(c: *Cache, entry: *Entry) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        entry.opens -= 1;
        c.maybeDrop(entry);
    }
};

/// Small enough that a few can go, large enough that they are few
const pack_size = 16 << 20;
const max_spans = 1 << 16;

/// One version of an object
const Entry = struct {
    id: Id,
    opens: usize = 0,
    memory: Spans = .{},
    disk: Spans = .{},
    files: std.ArrayList(*Pack) = .empty,
};

/// What one read brought
const Pack = struct {
    entry: *Entry,
    node: std.DoublyLinkedList.Node = .{},
    refs: usize = 1,
    size: u64,
    where: union(enum) {
        memory: []u8,
        disk: struct {
            name: Disk.Name,
            /// Of each block
            hashes: []const u64,
            /// Where the bytes start in the file, and how many there are
            payload: u64,
            size: u64,
            used: std.atomic.Value(i64),
        },
    },
};

/// Bytes of an object that a pack has from `at` on
const Span = struct { from: u64, to: u64, pack: *Pack, at: u64 };

/// A piece of a pack that somebody wants
const Part = struct {
    pack: *Pack,
    at: u64,
    offset: u64,
    buffer: []u8,

    fn before(_: void, a: Part, b: Part) bool {
        return if (a.pack != b.pack) @intFromPtr(a.pack) < @intFromPtr(b.pack) else a.at < b.at;
    }
};

/// In order, and no byte twice
const Spans = struct {
    items: std.ArrayList(Span) = .empty,

    /// The first that ends after `offset`
    fn after(s: *const Spans, offset: u64) usize {
        return std.sort.partitionPoint(Span, s.items.items, offset, struct {
            fn ends(at: u64, span: Span) bool {
                return span.to <= at;
            }
        }.ends);
    }

    /// Holds the packs of `parts`.
    fn find(s: *const Spans, arena: Allocator, range: Range, parts: *std.ArrayList(Part), missing: *std.ArrayList(Range)) Allocator.Error!void {
        const end = range.offset + range.buffer.len;
        var at = range.offset;
        var i = s.after(at);
        while (at < end) {
            const span: ?Span = if (i < s.items.items.len and s.items.items[i].from < end) s.items.items[i] else null;
            const from = if (span) |x| @max(at, x.from) else end;
            const buffer = range.buffer[@intCast(at - range.offset)..];
            if (from > at) try missing.append(arena, .{ .offset = at, .buffer = buffer[0..@intCast(from - at)] });
            const x = span orelse return;
            const to = @min(end, x.to);
            try parts.append(arena, .{ .pack = x.pack, .at = x.at + (from - x.from), .offset = from, .buffer = range.buffer[@intCast(from - range.offset)..@intCast(to - range.offset)] });
            x.pack.refs += 1;
            at = to;
            i += 1;
        }
    }

    /// Adds what is not there yet, and says whether there was any
    fn add(s: *Spans, gpa: Allocator, span: Span) Allocator.Error!bool {
        var at = span.from;
        var i = s.after(at);
        var added = false;
        while (at < span.to) : (i += 1) {
            const next: ?Span = if (i < s.items.items.len and s.items.items[i].from < span.to) s.items.items[i] else null;
            const to = if (next) |n| n.from else span.to;
            if (to > at) {
                try s.items.insert(gpa, i, .{ .from = at, .to = to, .pack = span.pack, .at = span.at + (at - span.from) });
                added = true;
                i += 1;
            }
            at = if (next) |n| n.to else span.to;
        }
        return added;
    }

    fn drop(s: *Spans, pack: *const Pack) void {
        var kept: usize = 0;
        for (s.items.items) |span| {
            if (span.pack == pack) continue;
            s.items.items[kept] = span;
            kept += 1;
        }
        s.items.shrinkRetainingCapacity(kept);
    }
};

/// `v1/<id>/<name>` has a header, the spans, a hash of each block and the bytes.
/// Other processes may add and remove files at any time. A file never changes.
const Disk = struct {
    dir: Io.Dir,
    mutex: Io.Mutex = .init,
    /// Bytes in the folder when it was last looked at, with what was written since then
    total: ?u64 = null,
    /// Written since then
    unseen: u64 = 0,

    const Name = [16]u8;
    const folder = "v1";
    /// These are the bytes of a user's objects
    const only_mine: Io.Dir.Permissions = .fromMode(0o700);
    const block = 64 << 10;
    /// Rarely enough not to matter
    const touch_after = 60 * std.time.ns_per_s;

    const Header = extern struct {
        magic: [8]u8 = "scalakeC".*,
        id: Id,
        spans: u64,
        size: u64,
        /// Of the header without this, the spans and the hashes
        hash: u64 = 0,
    };
    const Stored = extern struct { from: u64, len: u64 };

    const File = struct {
        name: Name,
        spans: []const Stored,
        /// Belongs to whoever gets the file
        hashes: []const u64,
        payload: u64,
        size: u64,
        used: std.atomic.Value(i64),
    };

    fn open(io: Io, path: []const u8) error{ IoFailed, Canceled }!Disk {
        const parent = Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = only_mine }) catch |err| return failed(err);
        defer parent.close(io);
        return .{ .dir = parent.createDirPathOpen(io, folder, .{ .permissions = only_mine, .open_options = .{ .iterate = true } }) catch |err| return failed(err) };
    }

    fn failed(err: anyerror) error{ IoFailed, Canceled } {
        return if (err == error.Canceled) error.Canceled else error.IoFailed;
    }

    const Path = [2 * @sizeOf(Id) + 1 + @sizeOf(Name)]u8;

    fn pathOf(id: Id, name: Name) Path {
        return std.fmt.bytesToHex(id, .lower) ++ "/".* ++ name;
    }

    fn now(io: Io) i64 {
        return @truncate(Io.Timestamp.now(io, .real).nanoseconds);
    }

    fn remove(d: *Disk, io: Io, id: Id, name: Name) void {
        d.dir.deleteFile(io, &pathOf(id, name)) catch {};
    }

    fn hashOf(header: Header, spans: []const Stored, hashes: []const u64) u64 {
        var h: std.hash.XxHash3 = .init(0);
        var blank = header;
        blank.hash = 0;
        h.update(std.mem.asBytes(&blank));
        h.update(std.mem.sliceAsBytes(spans));
        h.update(std.mem.sliceAsBytes(hashes));
        return h.final();
    }

    /// Fills the buffers, all of one pack and in order of their place in it
    fn read(d: *Disk, io: Io, arena: Allocator, id: Id, pack: *Pack, parts: []const Part) (error{ Damaged, Gone, Canceled } || Allocator.Error)!void {
        const known = &pack.where.disk;
        const path = pathOf(id, known.name);
        const file = d.dir.openFile(io, &path, .{}) catch |err| return if (err == error.Canceled) error.Canceled else error.Gone;
        defer file.close(io);
        const buffer = try arena.alloc(u8, 16 * block);
        defer arena.free(buffer);
        var have_from: u64 = 0;
        var have_to: u64 = 0;
        for (parts) |part| {
            var done: usize = 0;
            while (done < part.buffer.len) {
                const at = part.at + done;
                if (at < have_from or at >= have_to) {
                    const from = at - at % block;
                    const wanted = std.mem.alignForward(u64, part.at + part.buffer.len, block);
                    const to = @min(from + buffer.len, wanted, known.size);
                    const bytes = buffer[0..@intCast(to - from)];
                    const got = file.readPositionalAll(io, bytes, known.payload + from) catch |err| return if (err == error.Canceled) error.Canceled else error.Damaged;
                    if (got != bytes.len) return error.Damaged;
                    var i: usize = 0;
                    while (i * block < bytes.len) : (i += 1) {
                        const one = bytes[i * block .. @min(bytes.len, (i + 1) * block)];
                        if (std.hash.XxHash3.hash(0, one) != known.hashes[@intCast(from / block + i)]) return error.Damaged;
                    }
                    have_from = from;
                    have_to = to;
                }
                const n = @min(part.buffer.len - done, @as(usize, @intCast(have_to - at)));
                @memcpy(part.buffer[done..][0..n], buffer[@intCast(at - have_from)..][0..n]);
                done += n;
            }
        }
        // The time says what to remove first
        const time = now(io);
        if (time -| known.used.load(.monotonic) > touch_after) {
            known.used.store(time, .monotonic);
            d.dir.setTimestamps(io, &path, .{ .access_timestamp = .now, .modify_timestamp = .now }) catch {};
        }
    }

    /// Null if it could not be written
    fn write(d: *Disk, io: Io, gpa: Allocator, arena: Allocator, id: Id, spans: []const Range, size: usize, limit: u64) (Allocator.Error || Io.Cancelable)!?File {
        const stored = try arena.alloc(Stored, spans.len);
        const bytes = try arena.alloc(u8, size);
        defer arena.free(bytes);
        var at: usize = 0;
        for (spans, stored) |span, *s| {
            s.* = .{ .from = span.offset, .len = span.buffer.len };
            @memcpy(bytes[at..][0..span.buffer.len], span.buffer);
            at += span.buffer.len;
        }
        const hashes = try gpa.alloc(u64, std.math.divCeil(usize, size, block) catch unreachable);
        var is_kept = false;
        defer if (!is_kept) gpa.free(hashes);
        for (hashes, 0..) |*h, i| h.* = std.hash.XxHash3.hash(0, bytes[i * block .. @min(size, (i + 1) * block)]);
        var header: Header = .{ .id = id, .spans = spans.len, .size = size };
        header.hash = hashOf(header, stored, hashes);
        const payload = @sizeOf(Header) + std.mem.sliceAsBytes(stored).len + std.mem.sliceAsBytes(hashes).len;
        if (!try d.makeRoom(io, arena, payload + size, limit)) return null;

        var random: [8]u8 = undefined;
        io.random(&random);
        const name: Name = std.fmt.bytesToHex(random, .lower);
        const path = pathOf(id, name);
        const temporary = path ++ ".tmp".*;
        d.writeFile(io, id, &temporary, &path, &.{ std.mem.asBytes(&header), std.mem.sliceAsBytes(stored), std.mem.sliceAsBytes(hashes), bytes }) catch |err| {
            d.dir.deleteFile(io, &temporary) catch {};
            return if (err == error.Canceled) error.Canceled else null;
        };
        is_kept = true;
        return .{ .name = name, .spans = stored, .hashes = hashes, .payload = payload, .size = size, .used = .init(now(io)) };
    }

    fn writeFile(d: *Disk, io: Io, id: Id, temporary: []const u8, path: []const u8, parts: []const []const u8) !void {
        d.dir.createDir(io, &std.fmt.bytesToHex(id, .lower), only_mine) catch |err| if (err != error.PathAlreadyExists) return err;
        const file = try d.dir.createFile(io, temporary, .{ .exclusive = true, .permissions = .fromMode(0o600) });
        {
            defer file.close(io);
            var at: u64 = 0;
            for (parts) |part| {
                try file.writePositionalAll(io, part, at);
                at += part.len;
            }
        }
        // Not synced: after a crash the hashes say what is damaged
        try d.dir.rename(temporary, d.dir, path, io);
    }

    /// The files of a version that are whole
    fn find(d: *Disk, io: Io, gpa: Allocator, arena: Allocator, id: Id) (Allocator.Error || Io.Cancelable)![]const File {
        var files: std.ArrayList(File) = .empty;
        errdefer for (files.items) |f| gpa.free(f.hashes);
        var dir = d.dir.openDir(io, &std.fmt.bytesToHex(id, .lower), .{ .iterate = true }) catch |err| return if (err == error.Canceled) error.Canceled else &.{};
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch |err| return if (err == error.Canceled) error.Canceled else files.items) |found| {
            const name = nameOf(found.name) orelse continue;
            try files.ensureUnusedCapacity(arena, 1);
            const file = readHeader(io, gpa, arena, dir, id, name) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return error.Canceled,
                error.Damaged => {
                    d.remove(io, id, name);
                    continue;
                },
                else => continue,
            };
            files.appendAssumeCapacity(file);
        }
        return files.items;
    }

    fn nameOf(text: []const u8) ?Name {
        if (text.len != @sizeOf(Name)) return null;
        for (text) |c| if (!std.ascii.isHex(c)) return null;
        return text[0..@sizeOf(Name)].*;
    }

    fn readHeader(io: Io, gpa: Allocator, arena: Allocator, dir: Io.Dir, id: Id, name: Name) !File {
        const file = try dir.openFile(io, &name, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        var header: Header = undefined;
        if (try file.readPositionalAll(io, std.mem.asBytes(&header), 0) != @sizeOf(Header)) return error.Damaged;
        if (!std.mem.eql(u8, &header.magic, "scalakeC") or !std.mem.eql(u8, &header.id, &id)) return error.Damaged;
        if (header.spans == 0 or header.spans > max_spans or header.size == 0 or header.size > pack_size) return error.Damaged;
        const spans = try arena.alloc(Stored, @intCast(header.spans));
        const hashes = try gpa.alloc(u64, @intCast(std.math.divCeil(u64, header.size, block) catch unreachable));
        errdefer gpa.free(hashes);
        const first = std.mem.sliceAsBytes(spans);
        const second = std.mem.sliceAsBytes(hashes);
        const payload = @sizeOf(Header) + first.len + second.len;
        if (stat.size != payload + header.size) return error.Damaged;
        if (try file.readPositionalAll(io, first, @sizeOf(Header)) != first.len) return error.Damaged;
        if (try file.readPositionalAll(io, second, @sizeOf(Header) + first.len) != second.len) return error.Damaged;
        if (hashOf(header, spans, hashes) != header.hash) return error.Damaged;
        var sum: u64 = 0;
        for (spans) |span| {
            sum = std.math.add(u64, sum, span.len) catch return error.Damaged;
            _ = std.math.add(u64, span.from, span.len) catch return error.Damaged;
        }
        if (sum != header.size) return error.Damaged;
        return .{ .name = name, .spans = spans, .hashes = hashes, .payload = payload, .size = header.size, .used = .init(@truncate(stat.mtime.nanoseconds)) };
    }

    /// Removes what was not used for the longest time until `size` more fit. Other
    /// processes that write at the same time can go over the limit until one of
    /// them looks again, which all do after a part of it.
    fn makeRoom(d: *Disk, io: Io, arena: Allocator, size: u64, limit: u64) (Allocator.Error || Io.Cancelable)!bool {
        d.mutex.lockUncancelable(io);
        defer d.mutex.unlock(io);
        if (d.total) |*total| if (total.* + size <= limit and d.unseen + size <= limit / 16) {
            total.* += size;
            d.unseen += size;
            return true;
        };
        d.total = null;
        const Found = struct {
            path: []const u8,
            size: u64,
            used: i96,
            fn older(_: void, a: @This(), b: @This()) bool {
                return a.used < b.used;
            }
        };
        var all: std.ArrayList(Found) = .empty;
        var total: u64 = 0;
        const time = Io.Timestamp.now(io, .real).nanoseconds;
        var ids = d.dir.iterate();
        while (ids.next(io) catch |err| return if (err == error.Canceled) error.Canceled else false) |id| {
            // Nothing but what this wrote is ever removed
            if (id.kind != .directory or id.name.len != 2 * @sizeOf(Id)) continue;
            var dir = d.dir.openDir(io, id.name, .{ .iterate = true }) catch |err| if (err == error.Canceled) return error.Canceled else continue;
            defer dir.close(io);
            var files = dir.iterate();
            while (files.next(io) catch |err| if (err == error.Canceled) return error.Canceled else null) |file| {
                const is_temporary = std.mem.endsWith(u8, file.name, ".tmp");
                if (nameOf(if (is_temporary) file.name[0 .. file.name.len - 4] else file.name) == null) continue;
                const stat = dir.statFile(io, file.name, .{}) catch |err| if (err == error.Canceled) return error.Canceled else continue;
                total += stat.size;
                // One of a process that is writing it now stays
                const used = stat.mtime.nanoseconds;
                if (is_temporary and time - used < std.time.ns_per_hour) continue;
                try all.append(arena, .{ .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ id.name, file.name }), .size = stat.size, .used = if (is_temporary) 0 else used });
            }
        }
        if (total + size > limit) {
            std.mem.sortUnstable(Found, all.items, {}, Found.older);
            for (all.items) |file| {
                if (total + size <= limit - limit / 10) break;
                d.dir.deleteFile(io, file.path) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    error.FileNotFound => {},
                    else => continue,
                };
                total -= file.size;
                // Fails if there are others
                d.dir.deleteDir(io, file.path[0 .. 2 * @sizeOf(Id)]) catch {};
            }
        }
        if (total + size > limit) return false;
        d.total = total + size;
        d.unseen = size;
        return true;
    }
};

/// A store whose objects are read through a cache
pub const Cached = struct {
    cache: *Cache,
    inner: interface.Storage,
    /// Tells it from the other stores of the cache, also in another process
    name: []const u8,

    pub fn storage(self: *Cached) interface.Storage {
        return .{ .context = self, .vtable = &.{ .open = open, .put = put, .list = list, .delete = delete } };
    }

    fn open(context: *anyopaque, key: []const u8) Error!interface.Object {
        const self: *Cached = @ptrCast(@alignCast(context));
        const inner = try self.inner.open(key);
        errdefer inner.close();
        const etag = inner.etag.slice();
        // A weak one does not say that the bytes are the same
        if (etag.len == 0 or std.mem.startsWith(u8, etag, "W/")) return inner;
        const entry = try self.cache.enter(idOf(self.name, key, etag, inner.size));
        errdefer self.cache.leave(entry);
        const opened = try self.cache.gpa.create(Opened);
        opened.* = .{ .cache = self.cache, .inner = inner, .entry = entry };
        return .{ .context = opened, .vtable = &.{ .read = Opened.read, .close = Opened.close, .cached = Opened.cached }, .size = inner.size, .etag = inner.etag };
    }

    fn put(context: *anyopaque, key: []const u8, bytes: []const u8, condition: interface.Condition) Error!interface.ETag {
        const self: *Cached = @ptrCast(@alignCast(context));
        return self.inner.put(key, bytes, condition);
    }

    fn list(context: *anyopaque, arena: Allocator, options: interface.ListOptions) Error!interface.Page {
        const self: *Cached = @ptrCast(@alignCast(context));
        return self.inner.list(arena, options);
    }

    fn delete(context: *anyopaque, key: []const u8) Error!void {
        const self: *Cached = @ptrCast(@alignCast(context));
        return self.inner.delete(key);
    }
};

fn idOf(name: []const u8, key: []const u8, etag: []const u8, size: u64) Id {
    var h: Hash = .init(.{});
    for ([_][]const u8{ name, key, etag }) |text| {
        h.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, text.len)));
        h.update(text);
    }
    h.update(&std.mem.toBytes(std.mem.nativeToLittle(u64, size)));
    return h.finalResult();
}

const Opened = struct {
    cache: *Cache,
    inner: interface.Object,
    entry: *Entry,
    from_cache: std.atomic.Value(u64) = .init(0),

    fn read(context: *anyopaque, ranges: []const Range) Error!void {
        const self: *Opened = @ptrCast(@alignCast(context));
        var arena_state: std.heap.ArenaAllocator = .init(self.cache.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var not_in_memory: std.ArrayList(Range) = .empty;
        var bytes = try self.cache.fromMemory(arena, self.entry, ranges, &not_in_memory);
        var missing: std.ArrayList(Range) = .empty;
        if (not_in_memory.items.len > 0) bytes += try self.cache.fromDisk(arena, self.entry, not_in_memory.items, &missing);
        _ = self.from_cache.fetchAdd(bytes, .monotonic);
        if (missing.items.len == 0) return;
        try self.inner.read(missing.items);
        self.cache.keep(arena, self.entry, missing.items) catch |err| switch (err) {
            error.OutOfMemory => {},
            error.Canceled => return error.Canceled,
        };
    }

    fn cached(context: *anyopaque) u64 {
        const self: *Opened = @ptrCast(@alignCast(context));
        return self.from_cache.load(.monotonic);
    }

    fn close(context: *anyopaque) void {
        const self: *Opened = @ptrCast(@alignCast(context));
        self.inner.close();
        self.cache.leave(self.entry);
        self.cache.gpa.destroy(self);
    }
};
