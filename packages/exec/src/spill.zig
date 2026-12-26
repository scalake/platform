//! Rows that do not fit into memory, on disk until they are needed again.
//!
//! The files have no name: they are deleted as soon as they are open, so that
//! nothing stays, however the process ends.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Context = operators.Context;
const DataType = types.DataType;
const Error = operators.Error;
const Io = std.Io;
const Layout = columnar.array.Layout;

/// Where a query may write, and how much. Several queries may share it.
pub const Spill = struct {
    io: Io,
    /// Made with the first file
    path: []const u8,
    /// Bytes on disk at a time
    quota: u64 = std.math.maxInt(u64),
    used: std.atomic.Value(u64) = .init(0),
    /// All that was ever written
    written: std.atomic.Value(u64) = .init(0),
    /// For tests: the number of the read or write that fails
    fail_at: ?usize = null,
    calls: std.atomic.Value(usize) = .init(0),

    fn fails(s: *Spill) error{InputOutput}!void {
        const call = s.calls.fetchAdd(1, .monotonic);
        if (s.fail_at) |at| if (call == at) return error.InputOutput;
    }

    fn take(s: *Spill, bytes: u64) bool {
        const before = s.used.fetchAdd(bytes, .monotonic);
        if (bytes <= s.quota and before <= s.quota - bytes) return true;
        _ = s.used.fetchSub(bytes, .monotonic);
        return false;
    }
};

/// Chunks in the order in which they were written. One thread writes at a time;
/// then any number may read.
pub const File = struct {
    spill: *Spill,
    file: Io.File,
    size: u64 = 0,
    rows: u64 = 0,
    chunks: std.ArrayList(Place) = .empty,

    const Place = struct {
        offset: u64,
        bytes: usize,
        /// How much of it are the numbers in front
        head: usize,
        length: usize,
        /// For whoever writes
        tag: u32,
    };

    pub fn create(ctx: *Context, spill: *Spill) Error!File {
        const io = spill.io;
        const dir = Io.Dir.cwd().createDirPathOpen(io, spill.path, .{}) catch |err| return failed(ctx, spill, "open", err);
        defer dir.close(io);
        var random: [16]u8 = undefined;
        io.random(&random);
        var buffer: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&buffer, "scalake-{x}.tmp", .{&random}) catch unreachable;
        const file = dir.createFile(io, name, .{
            .read = true,
            .exclusive = true,
            // The rows of a table that others may not read
            .permissions = if (@import("builtin").os.tag == .windows) .default_file else .fromMode(0o600),
        }) catch |err| return failed(ctx, spill, "open", err);
        errdefer file.close(io);
        dir.deleteFile(io, name) catch |err| return failed(ctx, spill, "open", err);
        return .{ .spill = spill, .file = file };
    }

    pub fn close(f: *File, gpa: Allocator) void {
        f.file.close(f.spill.io);
        _ = f.spill.used.fetchSub(f.size, .monotonic);
        f.chunks.deinit(gpa);
    }

    /// The columns must come fresh from `columnar.copy` or a builder: all of
    /// their buffers are written. `scratch` holds the bytes meanwhile.
    pub fn write(f: *File, ctx: *Context, scratch: Allocator, columns: []const Array, length: usize, tag: u32) Error!void {
        const s = f.spill;
        var out: Out = .{ .arena = scratch };
        for (columns) |a| try out.add(a);
        const head = columnar.array.alignment.forward(out.numbers.items.len * 8);
        const bytes = try scratch.alloc(u8, head + out.size);
        @memset(bytes, 0);
        @memcpy(bytes[0 .. out.numbers.items.len * 8], std.mem.sliceAsBytes(out.numbers.items));
        var at = head;
        for (out.buffers.items) |b| {
            @memcpy(bytes[at..][0..b.len], b);
            at += columnar.array.alignment.forward(b.len);
        }

        try f.chunks.ensureUnusedCapacity(ctx.allocator(), 1);
        if (!s.take(bytes.len)) {
            return ctx.fail(.{ .start = 0, .end = 0 }, "the query needs more than the {Bi:.1} that it may write to {s}", .{ s.quota, s.path });
        }
        errdefer _ = s.used.fetchSub(bytes.len, .monotonic);
        s.fails() catch |err| return failed(ctx, s, "write to", err);
        f.file.writePositionalAll(s.io, bytes, f.size) catch |err| return failed(ctx, s, "write to", err);
        f.chunks.appendAssumeCapacity(.{ .offset = f.size, .bytes = bytes.len, .head = head, .length = length, .tag = tag });
        f.size += bytes.len;
        f.rows += length;
        _ = s.written.fetchAdd(bytes.len, .monotonic);
    }

    /// The rows live as long as the arena.
    pub fn read(f: *const File, ctx: *Context, arena: Allocator, chunk: usize, column_types: []const DataType) Error!operators.Chunk {
        const s = f.spill;
        const place = f.chunks.items[chunk];
        const bytes = try arena.alignedAlloc(u8, columnar.array.alignment, place.bytes);
        s.fails() catch |err| return failed(ctx, s, "read", err);
        const got = f.file.readPositionalAll(s.io, bytes, place.offset) catch |err| return failed(ctx, s, "read", err);
        if (got != bytes.len) return ctx.fail(.{ .start = 0, .end = 0 }, "cannot read {s}: a file has become shorter", .{s.path});
        var in: In = .{ .arena = arena, .numbers = @ptrCast(bytes[0..place.head]), .rest = @alignCast(bytes[place.head..]) };
        const columns = try arena.alloc(Array, column_types.len);
        for (columns, column_types) |*a, t| a.* = try in.array(t);
        return .{ .columns = columns, .length = place.length };
    }
};

/// Rows divided by the hash of a key, each part in a file of its own
pub const Parts = struct {
    ctx: *Context,
    files: []File,
    /// For more than one thread
    locks: []Io.Mutex,

    pub fn init(ctx: *Context, count: usize) Error!Parts {
        const gpa = ctx.allocator();
        const files = try gpa.alloc(File, count);
        errdefer gpa.free(files);
        const locks = try gpa.alloc(Io.Mutex, count);
        errdefer gpa.free(locks);
        @memset(locks, .init);
        var made: usize = 0;
        errdefer for (files[0..made]) |*f| f.close(gpa);
        for (files) |*f| {
            f.* = try .create(ctx, ctx.spill.?);
            made += 1;
        }
        return .{ .ctx = ctx, .files = files, .locks = locks };
    }

    /// Files that were taken are gone from `files`.
    pub fn close(p: *Parts) void {
        const gpa = p.ctx.allocator();
        for (p.files) |*f| if (f.size != taken) f.close(gpa);
        p.free();
    }
    fn free(p: *Parts) void {
        p.ctx.allocator().free(p.files);
        p.ctx.allocator().free(p.locks);
    }

    const taken = std.math.maxInt(u64);

    /// Whoever takes it closes it.
    pub fn take(p: *Parts, i: usize) File {
        defer p.files[i].size = taken;
        return p.files[i];
    }

    /// Writes rows `rows` of the chunk, each to the file that `part_of` names.
    pub fn write(p: *Parts, ctx: *Context, scratch: Allocator, column_types: []const DataType, chunk: operators.Chunk, rows: []const u32, part_of: []const u8, tag: u32) Error!void {
        const own = try scratch.alloc(u32, rows.len);
        for (own, rows) |*to, row| to.* = if (chunk.rows) |r| r[row] else row;
        return p.writeAll(ctx, scratch, column_types, &.{.{ .columns = chunk.columns, .rows = own, .part_of = part_of }}, tag);
    }

    /// Some rows of a chunk, all without `rows`, and the file of each
    pub const Piece = struct { columns: []const Array, rows: ?[]const u32 = null, part_of: []const u8 };

    /// Writes all pieces at once, so that each file gets more than a few rows.
    pub fn writeAll(p: *Parts, ctx: *Context, scratch: Allocator, column_types: []const DataType, pieces: []const Piece, tag: u32) Error!void {
        const starts = try scratch.alloc(usize, p.files.len + 1);
        @memset(starts, 0);
        for (pieces) |piece| for (piece.part_of) |part| {
            starts[part + 1] += 1;
        };
        for (starts[1..], starts[0..p.files.len]) |*b, a| b.* += a;
        const at = try scratch.dupe(usize, starts[0..p.files.len]);
        const picks = try scratch.alloc(columnar.Pick, starts[p.files.len]);
        for (pieces, 0..) |piece, n| for (piece.part_of, 0..) |part, i| {
            picks[at[part]] = .{ .part = @intCast(n), .row = if (piece.rows) |rows| rows[i] else @intCast(i) };
            at[part] += 1;
        };
        // For each column those of all pieces
        const sources = try scratch.alloc([]Array, column_types.len);
        for (sources, 0..) |*source, c| {
            source.* = try scratch.alloc(Array, pieces.len);
            for (source.*, pieces) |*a, piece| a.* = piece.columns[c];
        }
        var copies: std.heap.ArenaAllocator = .init(ctx.allocator());
        defer copies.deinit();
        for (p.files, p.locks, starts[0..p.files.len], starts[1..]) |*file, *lock, first, last| {
            var from = first;
            while (from < last) {
                const to = @min(last, from + ctx.batch_rows);
                defer from = to;
                _ = copies.reset(ctx.retained());
                const columns = try copies.allocator().alloc(Array, column_types.len);
                for (columns, sources, column_types) |*out, source, t| {
                    out.* = columnar.copy(copies.allocator(), t, source, picks[from..to]) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.ValueTooLong => return ctx.fail(.{ .start = 0, .end = 0 }, "a column has more than 2 GB in one batch", .{}),
                    };
                }
                lock.lockUncancelable(file.spill.io);
                defer lock.unlock(file.spill.io);
                try file.write(ctx, copies.allocator(), columns, to - from, tag);
            }
        }
    }
};

/// Gives the rows of a file, a chunk at a time, and closes it at the end
pub const FileReader = struct {
    base: operators.Base,
    file: File,
    column_types: []const DataType,
    at: usize = 0,

    pub fn next(op: *FileReader) Error!?operators.Chunk {
        if (op.at == op.file.chunks.items.len) return null;
        op.at += 1;
        _ = op.base.arena.reset(op.base.ctx.retained());
        return try op.file.read(op.base.ctx, op.base.arena.allocator(), op.at - 1, op.column_types);
    }
    pub fn close(op: *FileReader) void {
        op.file.close(op.base.ctx.allocator());
    }
};

fn failed(ctx: *Context, s: *const Spill, what: []const u8, err: anyerror) Error {
    if (err == error.Canceled) return error.Canceled;
    return ctx.fail(.{ .start = 0, .end = 0 }, "cannot {s} {s}, where rows go that do not fit into memory: {s}", .{ what, s.path, switch (err) {
        error.NoSpaceLeft => "the disk is full",
        error.DiskQuota => "the quota of the disk is used up",
        error.AccessDenied, error.PermissionDenied => "no permission",
        error.ReadOnlyFileSystem => "it can only be read",
        error.NotDir => "it is not a directory",
        error.InputOutput => "the disk failed",
        else => @errorName(err),
    } });
}

/// For each array: its length, its nulls, whether it has a bitmap, the number of
/// blocks and the size of each. Then the same for its children.
const Out = struct {
    arena: Allocator,
    numbers: std.ArrayList(u64) = .empty,
    buffers: std.ArrayList([]const u8) = .empty,
    size: usize = 0,

    fn add(o: *Out, a: Array) Allocator.Error!void {
        std.debug.assert(a.offset == 0);
        const bitmap = columnar.array.bitmapSize(a.length);
        try o.numbers.appendSlice(o.arena, &.{ a.length, a.null_count, @intFromBool(a.validity != null), a.blocks.len });
        if (a.validity) |v| try o.buffer(v[0..bitmap]);
        const bytes = sizeOf(a.type, a.length);
        if (bytes > 0) try o.buffer(a.data[0..bytes]);
        for (a.blocks) |b| {
            try o.numbers.append(o.arena, b.len);
            try o.buffer(b);
        }
        for (a.children) |c| try o.add(c);
    }

    fn buffer(o: *Out, bytes: []const u8) Allocator.Error!void {
        try o.buffers.append(o.arena, bytes);
        o.size += columnar.array.alignment.forward(bytes.len);
    }
};

/// The size of the data buffer
fn sizeOf(t: DataType, length: usize) usize {
    return switch (Layout.of(t)) {
        .none => 0,
        .bits => columnar.array.bitmapSize(length),
        .offsets => (length + 1) * 4,
        .fixed, .views => length * columnar.array.slotSize(t),
    };
}

const In = struct {
    arena: Allocator,
    numbers: []const u64,
    rest: []align(64) const u8,

    fn number(in: *In) usize {
        defer in.numbers = in.numbers[1..];
        return @intCast(in.numbers[0]);
    }

    fn buffer(in: *In, bytes: usize) []align(64) const u8 {
        defer in.rest = @alignCast(in.rest[columnar.array.alignment.forward(bytes)..]);
        return in.rest[0..bytes];
    }

    fn array(in: *In, t: DataType) Allocator.Error!Array {
        var a: Array = .{ .type = t, .length = in.number(), .null_count = in.number(), .data = in.rest.ptr };
        const has_validity = in.number() == 1;
        const blocks = try in.arena.alloc([]const u8, in.number());
        if (has_validity) a.validity = in.buffer(columnar.array.bitmapSize(a.length)).ptr;
        a.data = in.buffer(sizeOf(t, a.length)).ptr;
        for (blocks) |*b| b.* = in.buffer(in.number());
        a.blocks = blocks;
        switch (t) {
            .list => |l| a.children = try in.arena.dupe(Array, &.{try in.array(l.element)}),
            .map => a.children = try in.arena.dupe(Array, &.{try in.array(try columnar.builder.entriesType(in.arena, t))}),
            .@"struct" => |fields| {
                const children = try in.arena.alloc(Array, fields.len);
                for (children, fields) |*c, f| c.* = try in.array(f.type);
                a.children = children;
            },
            else => {},
        }
        return a;
    }
};

test "what is written is what is read, and nothing stays" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}/spill", .{tmp.sub_path});
    var ctx: Context = .init(gpa);
    defer ctx.deinit();
    var spill: Spill = .{ .io = std.testing.io, .path = path };

    const Value = types.Value;
    const text = "longer than twelve bytes";
    const list: DataType = .{ .list = &.{ .element = .string } };
    const record: DataType = .{ .@"struct" = &.{ .{ .name = "a", .type = .boolean }, .{ .name = "b", .type = list } } };
    const map: DataType = .{ .map = &.{ .key = .int32, .value = .string } };
    const cases = [_]struct { DataType, [2]Value }{
        .{ .boolean, .{ .{ .boolean = true }, .{ .boolean = false } } },
        .{ .int8, .{ .{ .int = -3 }, .{ .int = 7 } } },
        .{ .{ .decimal = .{ .precision = 38, .scale = 2 } }, .{ .{ .int = -3 }, .{ .int = 1 << 90 } } },
        .{ .string, .{ .{ .bytes = text }, .{ .bytes = "ab" } } },
        .{ list, .{ .{ .items = &.{ .{ .bytes = text }, .null } }, .{ .items = &.{} } } },
        .{ record, .{ .{ .items = &.{ .{ .boolean = true }, .null } }, .{ .items = &.{ .null, .{ .items = &.{.{ .bytes = text }} } } } } },
        .{ map, .{ .{ .entries = &.{.{ .key = .{ .int = 1 }, .value = .{ .bytes = text } }} }, .{ .entries = &.{} } } },
    };
    var column_types: [cases.len]DataType = undefined;
    for (&column_types, cases) |*t, c| t.* = c[0];
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    {
        var file: File = try .create(&ctx, &spill);
        defer file.close(ctx.allocator());
        var written: [30][cases.len]Array = undefined;
        for (&written, 0..) |*columns, i| {
            for (columns, cases) |*a, c| {
                var b: columnar.ValueBuilder = try .init(arena, c[0]);
                // Also none, and never a null
                for (0..i * 3) |_| try b.append(if (i % 4 > 0 and r.uintLessThan(u8, 4) == 0) .null else c[1][r.uintLessThan(usize, 2)]);
                const built = try b.finish();
                const picks = try arena.alloc(columnar.Pick, built.length);
                for (picks, 0..) |*p, k| p.* = .{ .row = @intCast(k) };
                a.* = try columnar.copy(arena, c[0], &.{built}, picks);
            }
            try file.write(&ctx, arena, columns, i * 3, 0);
        }
        for (0..60) |_| {
            const i = r.uintLessThan(usize, written.len);
            const chunk = try file.read(&ctx, arena, i, &column_types);
            try std.testing.expectEqual(i * 3, chunk.length);
            for (written[i], chunk.columns) |a, b| try std.testing.expect(a.eql(b));
        }
        try std.testing.expectEqual(file.size, spill.used.load(.monotonic));
        const dir = try tmp.dir.openDir(std.testing.io, "spill", .{ .iterate = true });
        defer dir.close(std.testing.io);
        var entries = dir.iterate();
        try std.testing.expectEqual(null, try entries.next(std.testing.io));
    }
    try std.testing.expectEqual(0, spill.used.load(.monotonic));
    try std.testing.expectEqual(0, ctx.memory_used.load(.monotonic));

    spill.quota = 100;
    var file: File = try .create(&ctx, &spill);
    defer file.close(ctx.allocator());
    var b: columnar.ValueBuilder = try .init(arena, .int64);
    for (0..100) |i| try b.append(.{ .int = i });
    try std.testing.expectError(error.Failed, file.write(&ctx, arena, &.{try b.finish()}, 100, 0));
    try std.testing.expect(std.mem.startsWith(u8, ctx.fault.?.message, "the query needs more than the 100B that it may write to "));
    try std.testing.expectEqual(0, spill.used.load(.monotonic));
}
