//! Earlier inputs, kept in a file that only its owner can read. Each is one
//! line, with `\n` and `\\` for a new line and a backslash.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const kept = 2000;
const longest_file = 16 << 20;

pub const History = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList([]const u8) = .empty,
    /// Null if none is kept
    path: ?[]const u8 = null,

    /// `path` must outlive the history. A file that cannot be read is an empty one.
    pub fn open(gpa: Allocator, io: Io, path: ?[]const u8) Allocator.Error!History {
        var h: History = .{ .gpa = gpa, .io = io, .arena = .init(gpa), .path = path };
        errdefer h.deinit();
        const text = Io.Dir.cwd().readFileAlloc(io, path orelse return h, h.arena.allocator(), .limited(longest_file)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return h,
        };
        var lines = std.mem.tokenizeScalar(u8, text, '\n');
        while (lines.next()) |line| try h.entries.append(gpa, try unescape(h.arena.allocator(), line));
        if (h.entries.items.len > 2 * kept) {
            h.entries.replaceRangeAssumeCapacity(0, h.entries.items.len - kept, &.{});
            h.rewrite() catch {};
        }
        return h;
    }

    pub fn deinit(h: *History) void {
        h.entries.deinit(h.gpa);
        h.arena.deinit();
    }

    /// Not if it starts with a space, or is the one before again
    pub fn add(h: *History, input: []const u8) !void {
        const text = std.mem.trimEnd(u8, input, " \t\n");
        if (text.len == 0 or text[0] == ' ') return;
        if (h.entries.getLastOrNull()) |last| if (std.mem.eql(u8, last, text)) return;
        try h.entries.append(h.gpa, try h.arena.allocator().dupe(u8, text));

        const path = h.path orelse return;
        var line: Io.Writer.Allocating = .init(h.gpa);
        defer line.deinit();
        try escape(&line.writer, text);
        if (std.fs.path.dirname(path)) |folder| {
            _ = try Io.Dir.cwd().createDirPathStatus(h.io, folder, .fromMode(0o700));
        }
        // One write to the end, so that two shells do not mix their lines
        const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer file.close(h.io);
        try file.writeStreamingAll(h.io, line.written());
    }

    fn rewrite(h: *History) !void {
        var file = try Io.Dir.cwd().createFileAtomic(h.io, h.path.?, .{ .permissions = .fromMode(0o600), .replace = true });
        defer file.deinit(h.io);
        var buffer: [4096]u8 = undefined;
        var w = file.file.writerStreaming(h.io, &buffer);
        for (h.entries.items) |entry| try escape(&w.interface, entry);
        try w.interface.flush();
        try file.replace(h.io);
    }
};

fn escape(w: *Io.Writer, text: []const u8) Io.Writer.Error!void {
    for (text) |c| switch (c) {
        '\n' => try w.writeAll("\\n"),
        '\\' => try w.writeAll("\\\\"),
        else => try w.writeByte(c),
    };
    try w.writeByte('\n');
}

fn unescape(arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
    const out = try arena.alloc(u8, line.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            i += 1;
            out[n] = if (line[i] == 'n') '\n' else line[i];
        } else out[n] = line[i];
        n += 1;
    }
    return out[0..n];
}

test "entries come back, and no others are kept" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const folder = buffer[0..try tmp.dir.realPath(testing.io, &buffer)];
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/a/b/history", .{folder});
    defer testing.allocator.free(path);
    {
        var h: History = try .open(testing.allocator, testing.io, path);
        defer h.deinit();
        for ([_][]const u8{ "select 1;", "select 1;", " secret", "", "a\n'\\n' \\\nb;\n" }) |text| try h.add(text);
    }
    var h: History = try .open(testing.allocator, testing.io, path);
    defer h.deinit();
    try testing.expectEqual(2, h.entries.items.len);
    try testing.expectEqualStrings("select 1;", h.entries.items[0]);
    try testing.expectEqualStrings("a\n'\\n' \\\nb;", h.entries.items[1]);
    const stat = try Io.Dir.cwd().statFile(testing.io, path, .{});
    try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
}
