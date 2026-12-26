//! `markdown('path/**')`: a row for each Markdown file.

const std = @import("std");
const columnar = @import("columnar");
const storage = @import("storage");
const textfile = @import("textfile");
const types = @import("types");
const block = @import("block.zig");
const glob = @import("glob.zig");
const yaml = @import("yaml.zig");
const Batch = columnar.Batch;
const DataType = types.DataType;
const Field = columnar.Field;
const Value = types.Value;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The files have too many different keys in their front matter.
    TooManyColumns,
} || storage.Error || Batch.FinishError || columnar.ValueBuilder.AppendError;

pub const Options = struct {
    /// Files whose front matter decides about the types. All by default, which
    /// costs a second look at each. A key or value that first shows up later
    /// is reported in `error`.
    sample_files: usize = std.math.maxInt(usize),
    /// A batch ends after so many files or bytes.
    batch_files: usize = 1024,
    batch_bytes: usize = 16 << 20,
    /// Larger files are only named, with an error
    max_file: usize = 16 << 20,
    max_columns: usize = 1000,
    zone: types.Zone = .utc,
};

const heading: DataType = .{ .@"struct" = &.{
    .{ .name = "level", .type = .int32, .nullable = false },
    .{ .name = "text", .type = .string, .nullable = false },
    .{ .name = "line", .type = .int64, .nullable = false },
} };
const link: DataType = .{ .@"struct" = &.{
    .{ .name = "url", .type = .string, .nullable = false },
    .{ .name = "title", .type = .string, .nullable = false },
    .{ .name = "text", .type = .string, .nullable = false },
    .{ .name = "is_image", .type = .boolean, .nullable = false },
    .{ .name = "line", .type = .int64, .nullable = false },
} };
const code: DataType = .{ .@"struct" = &.{
    .{ .name = "language", .type = .string, .nullable = false },
    .{ .name = "info", .type = .string, .nullable = false },
    .{ .name = "code", .type = .string, .nullable = false },
    .{ .name = "line", .type = .int64, .nullable = false },
} };

/// After the columns of the front matter. All but `error` are null if the file
/// could not be read as text.
const last_columns = [_]Field{
    .{ .name = "headings", .type = .{ .list = &.{ .element = heading, .nullable = false } } },
    .{ .name = "links", .type = .{ .list = &.{ .element = link, .nullable = false } } },
    .{ .name = "code_blocks", .type = .{ .list = &.{ .element = code, .nullable = false } } },
    .{ .name = "body", .type = .string },
    .{ .name = "error", .type = .string },
};

/// Front matter and the text below it.
const Parts = struct { front: ?[]const u8, body: []const u8, body_line: usize };

/// Null if the front matter does not end in `s`.
fn split(source: []const u8) ?Parts {
    const s = withoutMark(source);
    // Most files are decided by their first bytes
    if (s.len >= 3 and !std.mem.startsWith(u8, s, "---")) return .{ .front = null, .body = s, .body_line = 1 };
    const first = std.mem.indexOfScalar(u8, s, '\n') orelse return null;
    if (!isMark(s[0..first], "---")) return .{ .front = null, .body = s, .body_line = 1 };
    var line: usize = 2;
    var i = first + 1;
    while (i < s.len) : (line += 1) {
        const end = std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len;
        if (isMark(s[i..end], "---") or isMark(s[i..end], "...")) {
            return .{ .front = s[first + 1 .. i], .body = s[@min(s.len, end + 1)..], .body_line = line + 1 };
        }
        i = end + 1;
    }
    return null;
}

fn withoutMark(s: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, s, "\xef\xbb\xbf")) s[3..] else s;
}

fn isMark(line: []const u8, mark: []const u8) bool {
    return std.mem.eql(u8, std.mem.trimEnd(u8, line, " \t\r"), mark);
}

pub const Source = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    files: Files,
    options: Options,
    columns: []const Field,
    /// The front matter as one struct
    front: DataType,
    conversion: textfile.json.Options,

    /// `pattern` is copied. If it ends in `**`, only files that end in `.md` or
    /// `.markdown` count.
    pub fn open(gpa: Allocator, store: storage.Storage, pattern: []const u8, options: Options) Error!Source {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        const own = try arena.dupe(u8, pattern);

        var files: Files = .init(gpa, store, own);
        defer files.deinit();
        var guess: textfile.infer.Guess = .{ .kind = .object };
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var nodes: std.ArrayList(textfile.parse.Node) = .empty;
        defer nodes.deinit(gpa);
        for (0..options.sample_files) |_| {
            const file = try files.next() orelse break;
            _ = scratch.reset(.{ .retain_with_limit = 1 << 20 });
            const front = try head(scratch.allocator(), store, file, options.max_file) orelse continue;
            switch (try frontNodes(gpa, scratch.allocator(), &nodes, front)) {
                .json => |json| try textfile.json.guessNode(arena, &guess, nodes.items, 0, json),
                .fault => {},
            }
            if (guess.fields.count() > options.max_columns) return error.TooManyColumns;
        }

        const front: DataType = if (guess.fields.count() == 0) .{ .@"struct" = &.{} } else try guess.toType(arena);
        const keys = front.@"struct";
        const columns = try arena.alloc(Field, keys.len + 1 + last_columns.len);
        columns[0] = .{ .name = "path", .type = .string, .nullable = false };
        @memcpy(columns[columns.len - last_columns.len ..], &last_columns);
        // A key that is called like a column of ours, or like a renamed one, gets a number
        for (columns[1..][0..keys.len], keys) |*column, key| {
            var name = key.name;
            var n: usize = 0;
            while (isTaken(name, key.name, keys)) {
                n += 1;
                name = try std.fmt.allocPrint(arena, "{s}_{d}", .{ key.name, n });
            }
            column.* = .{ .name = name, .type = key.type };
        }
        return .{
            .gpa = gpa,
            .arena = arena_state,
            .files = .init(gpa, store, own),
            .options = options,
            .columns = columns,
            .front = front,
            .conversion = .{ .zone = options.zone },
        };
    }

    fn isTaken(name: []const u8, original: []const u8, keys: []const DataType.Field) bool {
        if (std.mem.eql(u8, name, "path")) return true;
        for (last_columns) |c| if (std.mem.eql(u8, name, c.name)) return true;
        if (name.ptr != original.ptr) for (keys) |key| if (std.mem.eql(u8, name, key.name)) return true;
        return false;
    }

    pub fn deinit(self: *Source) void {
        self.files.deinit();
        self.arena.deinit();
    }

    /// The next files, in the order of their paths. Null at the end.
    pub fn next(self: *Source) Error!?*Batch {
        var rows: textfile.Rows = try .init(self.gpa, self.columns);
        defer rows.deinit();
        var nodes: std.ArrayList(textfile.parse.Node) = .empty;
        defer nodes.deinit(self.gpa);
        var bytes: u64 = 0;
        while (rows.count < self.options.batch_files and bytes < self.options.batch_bytes) {
            const file = try self.files.next() orelse break;
            bytes += file.size;
            try self.row(rows.scratch.allocator(), rows.values, file, &nodes);
            try rows.push();
        }
        return rows.finish(false);
    }

    fn row(self: *Source, scratch: Allocator, values: []Value, file: storage.storage.Entry, nodes: *std.ArrayList(textfile.parse.Node)) Error!void {
        @memset(values, .null);
        values[0] = .{ .bytes = file.key };
        const last = values[values.len - last_columns.len ..];
        const source = switch (try whole(scratch, self.files.store, file, self.options.max_file)) {
            .text => |s| s,
            .fault => |reason| {
                last[4] = .{ .bytes = reason };
                return;
            },
        };
        // Without an end the mark is a line of the text
        const parts = split(source) orelse Parts{ .front = null, .body = withoutMark(source), .body_line = 1 };
        if (parts.front) |front| switch (try frontNodes(self.gpa, scratch, nodes, front)) {
            .fault => |f| last[4] = .{ .bytes = try std.fmt.allocPrint(scratch, "front matter, line {d}: {s}", .{ f.line + 1, f.reason }) },
            .json => |json| {
                const converter: textfile.json.Converter = .{ .arena = scratch, .nodes = nodes.items, .source = json, .options = &self.conversion };
                if (converter.value(0, self.front)) |value| @memcpy(values[1..][0..value.items.len], value.items) else |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    last[4] = .{ .bytes = if (err == error.UnknownKey) "front matter: a key that is in no file of the sample" else "front matter: a value of another type than in the sample" };
                }
            },
        };
        const document = try block.parse(scratch, parts.body, parts.body_line);
        const headings = try scratch.alloc(Value, document.headings.len);
        for (headings, document.headings) |*value, h| value.* = try items(scratch, .{ @as(i128, h.level), h.text, @as(i128, h.line) });
        const links = try scratch.alloc(Value, document.links.len);
        for (links, document.links) |*value, l| value.* = try items(scratch, .{ l.url, l.title, l.text, l.is_image, @as(i128, l.line) });
        const blocks = try scratch.alloc(Value, document.code.len);
        for (blocks, document.code) |*value, c| value.* = try items(scratch, .{ c.language, c.info, c.code, @as(i128, c.line) });
        last[0] = .{ .items = headings };
        last[1] = .{ .items = links };
        last[2] = .{ .items = blocks };
        last[3] = .{ .bytes = parts.body };
    }
};

fn items(arena: Allocator, fields: anytype) Allocator.Error!Value {
    const values = try arena.alloc(Value, fields.len);
    inline for (fields, values) |field, *value| value.* = switch (@TypeOf(field)) {
        i128 => .{ .int = field },
        bool => .{ .boolean = field },
        else => .{ .bytes = field },
    };
    return .{ .items = values };
}

/// Fills `nodes` with the front matter, which is always an object then.
fn frontNodes(gpa: Allocator, scratch: Allocator, nodes: *std.ArrayList(textfile.parse.Node), front: []const u8) Allocator.Error!yaml.Result {
    if (!std.unicode.utf8ValidateSlice(front)) return .{ .fault = .{ .line = 1, .reason = "not UTF-8" } };
    const result = try yaml.toJson(scratch, front);
    if (result == .json) textfile.parse.parse(gpa, scratch, nodes, result.json) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.DuplicateKey => .{ .fault = .{ .line = 1, .reason = "the same key twice" } },
        error.InvalidJson, error.TooDeep, error.InvalidUnicode => unreachable,
    };
    return result;
}

const Text = union(enum) { text: []const u8, fault: []const u8 };

fn whole(arena: Allocator, store: storage.Storage, file: storage.storage.Entry, max: usize) Error!Text {
    if (file.size > max) return .{ .fault = "larger than the limit" };
    const object = store.open(file.key) catch |err| return if (err == error.NotFound) .{ .fault = "deleted during the scan" } else err;
    defer object.close();
    if (object.size > max) return .{ .fault = "larger than the limit" };
    const bytes = try arena.alloc(u8, @intCast(object.size));
    try object.read(&.{.{ .offset = 0, .buffer = bytes }});
    if (!std.unicode.utf8ValidateSlice(bytes)) return .{ .fault = "not UTF-8" };
    return .{ .text = bytes };
}

/// Only the front matter, without reading the rest of a long file.
fn head(arena: Allocator, store: storage.Storage, file: storage.storage.Entry, max: usize) Error!?[]const u8 {
    if (file.size > max) return null;
    const object = store.open(file.key) catch |err| return if (err == error.NotFound) null else err;
    defer object.close();
    if (object.size > max) return null;
    const size: usize = @intCast(object.size);
    var bytes: std.ArrayList(u8) = .empty;
    while (bytes.items.len < size) {
        const start = bytes.items.len;
        const n = @min(size - start, @max(4096, start * 3));
        try object.read(&.{.{ .offset = start, .buffer = try bytes.addManyAsSlice(arena, n) }});
        if (split(bytes.items)) |parts| {
            // The mark at the end must be all of its line
            if (parts.front != null and parts.body.len == 0 and bytes.items.len < size) continue;
            return parts.front;
        }
    }
    return null;
}

/// The files that a pattern names, a page of the listing at a time.
const Files = struct {
    store: storage.Storage,
    pattern: []const u8,
    page: std.heap.ArenaAllocator,
    entries: []const storage.storage.Entry = &.{},
    index: usize = 0,
    more: bool = true,

    fn init(gpa: Allocator, store: storage.Storage, pattern: []const u8) Files {
        return .{ .store = store, .pattern = pattern, .page = .init(gpa) };
    }

    fn deinit(self: *Files) void {
        self.page.deinit();
    }

    /// The entry is valid until the next call.
    fn next(self: *Files) Error!?storage.storage.Entry {
        while (true) {
            if (self.index < self.entries.len) {
                defer self.index += 1;
                const entry = self.entries[self.index];
                if (self.isWanted(entry.key)) return entry;
                continue;
            }
            if (!self.more) return null;
            var buffer: [1024]u8 = undefined;
            const last: ?[]const u8 = if (self.entries.len == 0) null else blk: {
                const key = self.entries[self.entries.len - 1].key;
                @memcpy(buffer[0..key.len], key); // keys are not longer
                break :blk buffer[0..key.len];
            };
            _ = self.page.reset(.retain_capacity);
            const page = try self.store.list(self.page.allocator(), .{ .prefix = glob.prefix(self.pattern), .after = last });
            self.entries = page.entries;
            self.index = 0;
            self.more = page.truncated;
        }
    }

    fn isWanted(self: *const Files, key: []const u8) bool {
        if (!glob.matches(self.pattern, key)) return false;
        if (!std.mem.endsWith(u8, self.pattern, "**")) return true;
        return std.ascii.endsWithIgnoreCase(key, ".md") or std.ascii.endsWithIgnoreCase(key, ".markdown");
    }
};

test split {
    try std.testing.expectEqualDeep(Parts{ .front = "a: 1\n", .body = "x", .body_line = 4 }, split("\xef\xbb\xbf---\na: 1\n--- \r\nx"));
    try std.testing.expectEqualDeep(Parts{ .front = "", .body = "", .body_line = 3 }, split("---\n---"));
    try std.testing.expectEqual(null, split("---\na: 1\n"));
    try std.testing.expectEqual(null, split("---\na\n----\n"));
    try std.testing.expectEqual(null, split("x\n---\n").?.front);
}

test "a folder of files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var local: storage.Local = try .init(gpa, io, tmp.dir, .{ .sync = false });
    defer local.deinit();
    const store = local.storage();
    for ([_][2][]const u8{
        .{ "docs/a.md", "---\ntitle: One\ntags: [x, y]\ndate: 2024-02-29\npath: here\n---\n# Hi *you*\n" },
        .{ "docs/b/c.markdown", "[l](u)\n" },
        .{ "docs/d.md", "---\ntitle: 5\ntitle: 6\n---\n~~~zig\nx\n" },
        .{ "docs/e.md", "\xff" },
        .{ "docs/f.txt", "# no\n" },
        .{ "other.md", "---\nx: 1\n---\n" },
    }) |file| _ = try store.put(file[0], file[1], .always);

    var source: Source = try .open(gpa, store, "docs/**", .{ .batch_files = 3 });
    defer source.deinit();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var writer: textfile.write.Json = .{ .gpa = gpa, .out = &out.writer };
    while (try source.next()) |batch| {
        defer batch.release();
        try writer.write(batch);
    }
    try std.testing.expectEqualStrings(
        \\{"path":"docs/a.md","title":"One","tags":["x","y"],"date":"2024-02-29","path_1":"here","headings":[{"level":1,"text":"Hi you","line":7}],"links":[],"code_blocks":[],"body":"# Hi *you*\n","error":null}
        \\{"path":"docs/b/c.markdown","title":null,"tags":null,"date":null,"path_1":null,"headings":[],"links":[{"url":"u","title":"","text":"l","is_image":false,"line":1}],"code_blocks":[],"body":"[l](u)\n","error":null}
        \\{"path":"docs/d.md","title":null,"tags":null,"date":null,"path_1":null,"headings":[],"links":[],"code_blocks":[{"language":"zig","info":"zig","code":"x\n","line":5}],"body":"~~~zig\nx\n","error":"front matter, line 2: the same key twice"}
        \\{"path":"docs/e.md","title":null,"tags":null,"date":null,"path_1":null,"headings":null,"links":null,"code_blocks":null,"body":null,"error":"not UTF-8"}
        \\
    , out.written());
}
