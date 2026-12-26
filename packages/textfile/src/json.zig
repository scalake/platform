//! Reads files with a JSON object on each line into batches.

const std = @import("std");
const columnar = @import("columnar");
const storage = @import("storage");
const types = @import("types");
const infer = @import("infer.zig");
const parse = @import("parse.zig");
const Cursor = @import("cursor.zig").Cursor;
const longest = @import("cursor.zig").longest;
const Reason = @import("reject.zig").Reason;
const Reject = @import("reject.zig").Reject;
const Rejects = @import("reject.zig").Rejects;
const Rows = @import("rows.zig").Rows;
const reasonOf = @import("rows.zig").reasonOf;
const Batch = columnar.Batch;
const DataType = types.DataType;
const Field = columnar.Field;
const Node = parse.Node;
const Value = types.Value;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// No keys in the sample, and no given columns.
    NoColumns,
    InvalidOptions,
    /// Two columns or fields with one name.
    DuplicateName,
    /// More bad rows than allowed. The last one says where.
    TooManyRejects,
} || storage.Error || columnar.Batch.FinishError || columnar.ValueBuilder.AppendError;

pub const Options = struct {
    /// Null to find them in a sample
    columns: ?[]const Field = null,
    /// What to do with a key that is no column, or no field of a struct
    unknown_keys: enum { reject, ignore } = .reject,
    sample_rows: usize = 10_000,
    /// Rows that may be bad before reading fails
    max_rejects: u64 = 0,
    max_record: usize = 16 << 20,
    /// Where times without an offset are, for timestamp_tz
    zone: types.Zone = .utc,
    /// Bytes to read at once, at least
    chunk: usize = 1 << 20,
};

pub const Reader = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    options: Options,
    columns: []const Field,
    by_name: std.StringHashMapUnmanaged(usize) = .empty,
    cursor: Cursor,
    /// Bad rows since the last call of `next` began
    rejects: Rejects,
    nodes: std.ArrayList(Node) = .empty,
    text: [Reject.longest_text]u8 = undefined,

    /// `object` must stay open as long as the reader is used.
    pub fn open(gpa: Allocator, object: storage.Object, options: Options) Error!Reader {
        if (options.max_record == 0 or options.max_record > longest or options.chunk == 0) return error.InvalidOptions;
        var self: Reader = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .options = options,
            .columns = undefined,
            .cursor = .{ .input = .{ .gpa = gpa, .object = object, .chunk = options.chunk }, .max_record = options.max_record },
            .rejects = .{ .arena = .init(gpa), .max = options.max_rejects },
        };
        errdefer self.deinit();
        const arena = self.arena.allocator();
        try self.cursor.skipMark();
        if (options.columns) |given| {
            const own = try arena.alloc(Field, given.len);
            for (own, given) |*field, from| {
                try checkNames(gpa, from.type);
                field.* = .{ .name = try arena.dupe(u8, from.name), .type = try from.type.dupe(arena), .nullable = from.nullable };
            }
            self.columns = own;
        } else self.columns = try self.findColumns();
        for (self.columns, 0..) |column, i| {
            if ((try self.by_name.getOrPut(arena, column.name)).found_existing) return error.DuplicateName;
            self.by_name.getPtr(column.name).?.* = i;
        }
        self.cursor.sampling = false;
        return self;
    }

    pub fn deinit(self: *Reader) void {
        self.nodes.deinit(self.gpa);
        self.cursor.input.deinit();
        self.rejects.arena.deinit();
        self.arena.deinit();
    }

    fn findColumns(self: *Reader) Error![]const Field {
        const arena = self.arena.allocator();
        const start = self.cursor;
        var whole: infer.Guess = .{ .kind = .object };
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        for (0..self.options.sample_rows) |_| {
            const found = try self.record() orelse break;
            if (try self.parseLine(scratch.allocator(), found) == null) try guessNode(arena, &whole, self.nodes.items, 0, found.bytes);
            _ = scratch.reset(.retain_capacity);
        }
        self.cursor.pos = start.pos;
        self.cursor.line = start.line;
        if (whole.fields.count() == 0) return error.NoColumns;
        const found = (try whole.toType(arena)).@"struct";
        const columns = try arena.alloc(Field, found.len);
        for (columns, found) |*column, field| column.* = .{ .name = field.name, .type = field.type };
        return columns;
    }

    /// The next rows, at most `max_rows`, and as many rejects at most. A batch
    /// may be empty if there are rejects. Null at the end.
    pub fn next(self: *Reader, max_rows: usize) Error!?*Batch {
        std.debug.assert(max_rows > 0);
        self.rejects.clear();
        var rows: Rows = try .init(self.gpa, self.columns);
        defer rows.deinit();
        while (rows.count < max_rows and self.rejects.list.items.len < max_rows) {
            const found = try self.record() orelse break;
            if (try self.parseLine(rows.scratch.allocator(), found)) |reason| {
                try self.rejects.add(found.reject(reason, null));
                continue;
            }
            var column: ?usize = null;
            self.fill(&rows, found.bytes, &column) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                try self.rejects.add(found.reject(reasonOf(err), column));
                continue;
            };
            try rows.push();
        }
        return rows.finish(self.rejects.list.items.len > 0);
    }

    fn fill(self: *Reader, rows: *Rows, source: []const u8, column: *?usize) ConvertError!void {
        const c: Converter = .{ .arena = rows.scratch.allocator(), .nodes = self.nodes.items, .source = source, .options = &self.options };
        @memset(rows.values, .null);
        var i: usize = 1;
        while (i < c.nodes.len) : (i = c.nodes[i + 1].next) {
            const key = try parse.unescape(c.arena, source, c.nodes[i]);
            column.* = self.by_name.get(key);
            const at = column.* orelse if (self.options.unknown_keys == .ignore) continue else return error.UnknownKey;
            rows.values[at] = try c.value(i + 1, self.columns[at].type);
        }
        for (rows.values, self.columns, 0..) |value, field, at| if (value == .null and !field.nullable) {
            column.* = at;
            return error.UnexpectedNull;
        };
    }

    /// The next line that is not blank. Null at the end.
    fn record(self: *Reader) Error!?Cursor.Found {
        const cursor = &self.cursor;
        while (true) {
            const bytes = cursor.window()[cursor.pos..];
            const stop = std.mem.indexOfScalar(u8, bytes, '\n');
            const length = if (stop) |i| i + 1 else bytes.len;
            if (length > cursor.max_record) return try cursor.skipLine(.too_long, &self.text, false);
            if (stop == null) {
                if (!cursor.input.atEnd()) {
                    if (!try cursor.more(cursor.pos)) return null;
                    continue;
                }
                if (length == 0) return null;
            }
            const found = cursor.take(length, 1);
            if (std.mem.indexOfNone(u8, found.bytes, " \t\r\n") != null) return found;
        }
    }

    /// Fills `nodes`, or says what is wrong with the line.
    fn parseLine(self: *Reader, scratch: Allocator, found: Cursor.Found) Allocator.Error!?Reason {
        if (found.fault) |fault| return fault;
        if (!std.unicode.utf8ValidateSlice(found.bytes)) return .invalid_unicode;
        parse.parse(self.gpa, scratch, &self.nodes, found.bytes) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidJson => .invalid_json,
            error.TooDeep => .too_deep,
            error.DuplicateKey => .duplicate_key,
            error.InvalidUnicode => .invalid_unicode,
        };
        return if (self.nodes.items[0].kind == .object) null else .not_an_object;
    }
};

/// Widens `guess` so that it holds the node at `at`.
pub fn guessNode(arena: Allocator, guess: *infer.Guess, nodes: []const Node, at: usize, source: []const u8) Allocator.Error!void {
    const node = nodes[at];
    const s = source[node.start..node.end];
    switch (node.kind) {
        .null => {},
        .true, .false => guess.add(.boolean, false),
        .number => {
            const kind, const wide = infer.ofNumber(s);
            guess.add(kind, wide);
        },
        // Numbers in quotes stay text
        .string => guess.add(infer.ofTime(s), false),
        .array => {
            guess.add(.list, false);
            if (guess.kind != .list) return;
            const element = guess.element orelse try arena.create(infer.Guess);
            if (guess.element == null) element.* = .{};
            guess.element = element;
            var i = at + 1;
            while (i < node.next) : (i = nodes[i].next) try guessNode(arena, element, nodes, i, source);
        },
        .object => {
            guess.add(.object, false);
            if (guess.kind != .object) return;
            var i = at + 1;
            while (i < node.next) : (i = nodes[i + 1].next) {
                const key = try parse.unescape(arena, source, nodes[i]);
                const entry = try guess.fields.getOrPut(arena, key);
                if (!entry.found_existing) entry.key_ptr.* = try arena.dupe(u8, key);
                if (!entry.found_existing) entry.value_ptr.* = .{};
                try guessNode(arena, entry.value_ptr, nodes, i + 1, source);
            }
        },
    }
}

fn checkNames(gpa: Allocator, t: DataType) error{ DuplicateName, OutOfMemory }!void {
    switch (t) {
        .list => |list| try checkNames(gpa, list.element),
        .map => |map| {
            try checkNames(gpa, map.key);
            try checkNames(gpa, map.value);
        },
        .@"struct" => |fields| {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(gpa);
            for (fields) |field| {
                if ((try seen.getOrPut(gpa, field.name)).found_existing) return error.DuplicateName;
                try checkNames(gpa, field.type);
            }
        },
        else => {},
    }
}

pub const ConvertError = error{UnknownKey} || types.CastError;

/// Turns nodes into values of a type. The values may point into `source`.
pub const Converter = struct {
    arena: Allocator,
    nodes: []const Node,
    source: []const u8,
    options: *const Options,

    pub fn value(c: Converter, at: usize, t: DataType) ConvertError!Value {
        const node = c.nodes[at];
        const raw = c.source[node.start..node.end];
        if (node.kind == .null) return .null;
        if (node.kind == .string) {
            const s = try parse.unescape(c.arena, c.source, node);
            if (t == .string) return .{ .bytes = s };
            return types.cast(c.arena, .{ .bytes = s }, .string, t, c.options.zone);
        }
        // Text takes everything, as it is written in the file
        if (t == .string) return .{ .bytes = raw };
        switch (node.kind) {
            .true, .false => if (t == .boolean) return .{ .boolean = node.kind == .true },
            .number => switch (t) {
                .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .decimal => {
                    return types.cast(c.arena, .{ .bytes = raw }, .string, t, c.options.zone);
                },
                else => {},
            },
            .array => if (t == .list) {
                var items: std.ArrayList(Value) = .empty;
                var i = at + 1;
                while (i < node.next) : (i = c.nodes[i].next) try items.append(c.arena, try c.nested(i, t.list.element, t.list.nullable));
                return .{ .items = items.items };
            },
            .object => switch (t) {
                .@"struct" => |fields| return c.structure(at, fields),
                .map => |map| return c.mapping(at, map),
                else => {},
            },
            .null, .string => unreachable,
        }
        return error.InvalidText;
    }

    fn nested(c: Converter, at: usize, t: DataType, nullable: bool) ConvertError!Value {
        const v = try c.value(at, t);
        return if (v == .null and !nullable) error.UnexpectedNull else v;
    }

    fn structure(c: Converter, at: usize, fields: []const DataType.Field) ConvertError!Value {
        const items = try c.arena.alloc(Value, fields.len);
        @memset(items, .null);
        var i = at + 1;
        var expected: usize = 0; // keys mostly come in the same order
        while (i < c.nodes[at].next) : (i = c.nodes[i + 1].next) {
            const key = try parse.unescape(c.arena, c.source, c.nodes[i]);
            const index = for (0..fields.len) |n| {
                const candidate = (expected + n) % fields.len;
                if (std.mem.eql(u8, fields[candidate].name, key)) break candidate;
            } else if (c.options.unknown_keys == .ignore) continue else return error.UnknownKey;
            expected = index + 1;
            items[index] = try c.value(i + 1, fields[index].type);
        }
        for (items, fields) |item, field| if (item == .null and !field.nullable) return error.UnexpectedNull;
        return .{ .items = items };
    }

    fn mapping(c: Converter, at: usize, map: *const DataType.Map) ConvertError!Value {
        var entries: std.ArrayList(Value.Entry) = .empty;
        // `1` and `01` differ as text but not as numbers
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        var i = at + 1;
        while (i < c.nodes[at].next) : (i = c.nodes[i + 1].next) {
            const text = try parse.unescape(c.arena, c.source, c.nodes[i]);
            var key: Value = .{ .bytes = text };
            if (map.key != .string) {
                key = try types.cast(c.arena, key, .string, map.key, c.options.zone);
                const spelled = try types.cast(c.arena, key, map.key, .string, .utc);
                if ((try seen.getOrPut(c.arena, spelled.bytes)).found_existing) return error.DuplicateKey;
            }
            try entries.append(c.arena, .{ .key = key, .value = try c.nested(i + 1, map.value, map.nullable) });
        }
        return .{ .entries = entries.items };
    }
};
