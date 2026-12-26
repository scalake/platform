//! Reads CSV files into batches.

const std = @import("std");
const columnar = @import("columnar");
const storage = @import("storage");
const types = @import("types");
const infer = @import("infer.zig");
const Cursor = @import("cursor.zig").Cursor;
const longest = @import("cursor.zig").longest;
const Reason = @import("reject.zig").Reason;
const Reject = @import("reject.zig").Reject;
const Rejects = @import("reject.zig").Rejects;
const Rows = @import("rows.zig").Rows;
const Batch = columnar.Batch;
const Field = columnar.Field;
const Value = types.Value;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The first line should have the names of the columns, but is no record.
    InvalidHeader,
    /// The names in the file are not those that were asked for.
    HeaderMismatch,
    /// Neither a line in the file nor given columns.
    NoColumns,
    /// Lists, structs and maps have no text to read them from.
    UnsupportedType,
    /// Delimiter, quote and end of line must differ.
    InvalidOptions,
    /// More bad rows than allowed. The last one says where.
    TooManyRejects,
} || storage.Error || columnar.Batch.FinishError || columnar.ValueBuilder.AppendError;

pub const Options = struct {
    delimiter: u8 = ',',
    /// Null if quotes have no meaning
    quote: ?u8 = '"',
    /// In a quoted field, makes the next byte an ordinary one. If it is the
    /// quote itself, only a quote can follow.
    escape: u8 = '"',
    /// Whether the first line has the names
    header: bool = true,
    /// What stands for null, if not quoted. In quotes, only an empty field that
    /// is neither text nor binary does.
    null_text: []const u8 = "",
    /// Null to find them in a sample
    columns: ?[]const Field = null,
    /// Records in the sample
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
    cursor: Cursor,
    /// Bad rows since the last call of `next` began
    rejects: Rejects,

    scan: Scan = .{},
    cells: std.ArrayList(Cell) = .empty,
    text: [Reject.longest_text]u8 = undefined,

    /// A field of a record, by its place in the record
    const Cell = struct {
        start: usize,
        end: usize,
        quoted: bool = false,
        escaped: bool = false,
    };

    /// `object` must stay open as long as the reader is used.
    pub fn open(gpa: Allocator, object: storage.Object, options: Options) Error!Reader {
        for ([_]?u8{ options.delimiter, options.quote, options.escape }) |byte| {
            if (byte) |c| if (c == '\n' or c == '\r' or c >= 0x80) return error.InvalidOptions;
        }
        if (options.delimiter == options.quote or options.delimiter == options.escape) return error.InvalidOptions;
        if (options.max_record == 0 or options.max_record > longest or options.chunk == 0) return error.InvalidOptions;
        for (options.columns orelse &.{}) |field| switch (field.type) {
            .list, .@"struct", .map => return error.UnsupportedType,
            else => {},
        };
        var self: Reader = .{
            .gpa = gpa,
            .arena = .init(gpa),
            .options = options,
            .columns = undefined,
            .cursor = .{ .input = .{ .gpa = gpa, .object = object, .chunk = options.chunk }, .max_record = options.max_record },
            .rejects = .{ .arena = .init(gpa), .max = options.max_rejects },
        };
        errdefer self.deinit();
        try self.findColumns();
        self.cursor.sampling = false;
        return self;
    }

    pub fn deinit(self: *Reader) void {
        self.cells.deinit(self.gpa);
        self.cursor.input.deinit();
        self.rejects.arena.deinit();
        self.arena.deinit();
    }

    fn findColumns(self: *Reader) Error!void {
        const arena = self.arena.allocator();
        try self.cursor.skipMark();
        var names: ?[]const []const u8 = null;
        if (self.options.header) if (try self.record()) |found| {
            if (found.fault != null or !std.unicode.utf8ValidateSlice(found.bytes)) return error.InvalidHeader;
            const list = try arena.alloc([]const u8, self.cells.items.len);
            for (list, self.cells.items) |*name, cell| name.* = try arena.dupe(u8, try self.content(arena, found.bytes, cell));
            names = list;
        };
        if (self.options.columns) |given| {
            if (names) |list| {
                if (list.len != given.len) return error.HeaderMismatch;
                for (list, given) |a, b| if (!std.mem.eql(u8, a, b.name)) return error.HeaderMismatch;
            }
            const own = try arena.dupe(Field, given);
            for (own) |*field| field.* = .{ .name = try arena.dupe(u8, field.name), .type = field.type, .nullable = field.nullable };
            self.columns = own;
            return;
        }

        const start = self.cursor;
        var guesses: []infer.Guess = &.{};
        if (names) |list| {
            guesses = try arena.alloc(infer.Guess, list.len);
            @memset(guesses, .{});
        }
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        for (0..self.options.sample_rows) |_| {
            const found = try self.record() orelse break;
            if (found.fault != null) continue;
            if (names == null and guesses.len == 0) {
                guesses = try arena.alloc(infer.Guess, self.cells.items.len);
                @memset(guesses, .{});
            }
            if (self.cells.items.len != guesses.len) continue;
            for (guesses, self.cells.items) |*guess, cell| {
                const s = try self.content(scratch.allocator(), found.bytes, cell);
                if (self.isNull(cell, s) or (cell.quoted and s.len == 0)) continue;
                const kind, const wide = infer.ofText(s);
                guess.add(kind, wide);
            }
            _ = scratch.reset(.retain_capacity);
        }
        if (guesses.len == 0) return error.NoColumns;
        // Back to the first row. The sample is still in the window.
        self.cursor.pos = start.pos;
        self.cursor.line = start.line;
        self.scan = .{};

        const columns = try arena.alloc(Field, guesses.len);
        for (columns, guesses, 0..) |*column, guess, i| {
            const name = if (names) |list| list[i] else "";
            column.* = .{ .name = try unique(arena, columns[0..i], name, i), .type = try guess.toType(arena) };
        }
        self.columns = columns;
    }

    fn unique(arena: Allocator, before: []const Field, wanted: []const u8, index: usize) Allocator.Error![]const u8 {
        const base = if (wanted.len > 0) wanted else try std.fmt.allocPrint(arena, "column{d}", .{index});
        var name = base;
        var n: usize = 0;
        while (for (before) |field| {
            if (std.mem.eql(u8, field.name, name)) break true;
        } else false) {
            n += 1;
            name = try std.fmt.allocPrint(arena, "{s}_{d}", .{ base, n });
        }
        return name;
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
            if (found.fault) |fault| {
                try self.rejects.add(found.reject(fault, null));
                continue;
            }
            const cells = self.cells.items;
            if (cells.len != self.columns.len) {
                const reason: Reason = if (cells.len < self.columns.len) .too_few_fields else .too_many_fields;
                try self.rejects.add(found.reject(reason, null));
                continue;
            }
            if (!std.unicode.utf8ValidateSlice(found.bytes)) {
                try self.rejects.add(found.reject(.invalid_unicode, null));
                continue;
            }
            for (rows.values, self.columns, cells, 0..) |*value, column, cell, i| {
                const s = try self.content(rows.scratch.allocator(), found.bytes, cell);
                value.* = self.convert(rows.scratch.allocator(), s, cell, column) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try self.rejects.add(found.reject(@import("rows.zig").reasonOf(err), i));
                    break;
                };
            } else try rows.push();
        }
        return rows.finish(self.rejects.list.items.len > 0);
    }

    fn isNull(self: *const Reader, cell: Cell, s: []const u8) bool {
        return !cell.quoted and std.mem.eql(u8, s, self.options.null_text);
    }

    fn convert(self: *const Reader, scratch: Allocator, s: []const u8, cell: Cell, column: Field) types.CastError!Value {
        if (self.isNull(cell, s) or (cell.quoted and s.len == 0 and column.type != .string and column.type != .binary)) {
            return if (column.nullable) .null else error.UnexpectedNull;
        }
        if (column.type == .string) return .{ .bytes = s };
        return types.cast(scratch, .{ .bytes = s }, .string, column.type, self.options.zone);
    }

    fn content(self: *const Reader, arena: Allocator, bytes: []const u8, cell: Cell) Allocator.Error![]const u8 {
        const s = bytes[cell.start..cell.end];
        if (!cell.escaped) return s;
        const out = try arena.alloc(u8, s.len);
        var n: usize = 0;
        var i: usize = 0;
        while (i < s.len) : (i += 1) {
            if (s[i] == self.options.escape) i += 1; // the split has made sure that something follows
            out[n] = s[i];
            n += 1;
        }
        return out[0..n];
    }

    /// The next record or bad line. Empty lines count only if there is a single
    /// column, where they are a null. Null at the end.
    fn record(self: *Reader) Error!?Cursor.Found {
        const cursor = &self.cursor;
        while (true) {
            if (cursor.pos == cursor.window().len and cursor.input.atEnd()) return null;
            const outcome = try self.split(cursor.window(), cursor.pos, cursor.input.atEnd());
            const fault: Reason = switch (outcome) {
                .more => if (cursor.window().len - cursor.pos > cursor.max_record) .too_long else {
                    self.scan = .{};
                    if (!try cursor.more(cursor.pos)) return null;
                    continue;
                },
                .record => |r| if (r.length > cursor.max_record) .too_long else {
                    const found = cursor.take(r.length, r.lines);
                    const cells = self.cells.items;
                    const is_blank = cells.len == 1 and cells[0].end == 0 and !cells[0].quoted;
                    if (is_blank and !self.hasOneColumn()) continue;
                    return found;
                },
                .fault => |f| if (f.length > cursor.max_record) .too_long else f.reason,
            };
            // Only the first line is given up. If a quote was the mistake, the
            // lines after it are fine.
            self.scan = .{};
            return try cursor.skipLine(fault, &self.text, true);
        }
    }

    fn hasOneColumn(self: *const Reader) bool {
        // While sampling without names nothing is known yet
        return !self.cursor.sampling and self.columns.len == 1;
    }

    const Outcome = union(enum) {
        record: struct { length: usize, lines: u64 },
        /// `length` is where it was certain
        fault: struct { reason: Reason, length: usize },
        /// It depends on what comes after the window
        more,
    };

    /// Finds the fields of the record at `start`.
    fn split(self: *Reader, bytes: []const u8, start: usize, at_end: bool) Allocator.Error!Outcome {
        const o = &self.options;
        const set: Set = .{ .delimiter = o.delimiter, .quote = o.quote orelse '\n', .escape = if (o.quote == null) '\n' else o.escape };
        self.cells.clearRetainingCapacity();
        var lines: u64 = 1;
        var i = start;
        while (true) {
            var cell: Cell = .{ .start = i - start, .end = undefined };
            var stop: usize = undefined;
            if (i == bytes.len and !at_end) return .more;
            if (i < bytes.len and bytes[i] == o.quote) {
                cell.quoted = true;
                cell.start += 1;
                i += 1;
                while (true) {
                    i = self.scan.find(bytes, i, set);
                    if (i == bytes.len) return if (at_end) .{ .fault = .{ .reason = .unterminated_quote, .length = i - start } } else .more;
                    const c = bytes[i];
                    if (c == o.escape and o.escape != o.quote) {
                        if (i + 1 == bytes.len) return if (at_end) .{ .fault = .{ .reason = .unterminated_quote, .length = i + 1 - start } } else .more;
                        cell.escaped = true;
                        // An escaped end of line is still one
                        if (bytes[i + 1] == '\n' or bytes[i + 1] == '\r') i += 1 else {
                            i += 2;
                            continue;
                        }
                    }
                    if (bytes[i] == o.quote) {
                        if (i + 1 == bytes.len and !at_end) return .more;
                        if (i + 1 == bytes.len or bytes[i + 1] != o.quote or o.escape != o.quote) break;
                        cell.escaped = true;
                        i += 2;
                        continue;
                    }
                    if (bytes[i] == '\r') {
                        if (i + 1 == bytes.len and !at_end) return .more;
                        lines += 1;
                        if (i + 1 < bytes.len and bytes[i + 1] == '\n') i += 1;
                    } else if (bytes[i] == '\n') lines += 1;
                    i += 1;
                }
                cell.end = i - start;
                stop = i + 1;
                if (stop < bytes.len and bytes[stop] != o.delimiter and bytes[stop] != '\n' and bytes[stop] != '\r') {
                    return .{ .fault = .{ .reason = .text_after_quote, .length = stop + 1 - start } };
                }
            } else {
                stop = self.scan.find(bytes, i, set);
                // Inside of an unquoted field a quote is nothing special
                while (stop < bytes.len and bytes[stop] != o.delimiter and bytes[stop] != '\n' and bytes[stop] != '\r') {
                    stop = self.scan.find(bytes, stop + 1, set);
                }
                if (stop == bytes.len and !at_end) return .more;
                cell.end = stop - start;
            }
            try self.cells.append(self.gpa, cell);
            i = stop + 1;
            if (stop == bytes.len) return .{ .record = .{ .length = stop - start, .lines = lines } };
            if (bytes[stop] == o.delimiter) continue;
            if (bytes[stop] == '\r') {
                if (i == bytes.len and !at_end) return .more;
                if (i < bytes.len and bytes[i] == '\n') i += 1;
            }
            return .{ .record = .{ .length = i - start, .lines = lines } };
        }
    }
};

const Set = struct { delimiter: u8, quote: u8, escape: u8 };

/// Finds bytes that end or shape a field, 64 at a time. The positions asked for
/// must not go back, and the bytes must stay the same.
const Scan = struct {
    base: usize = std.math.maxInt(usize),
    mask: u64 = 0,

    fn find(self: *Scan, bytes: []const u8, from: usize, set: Set) usize {
        if (from >= bytes.len) return bytes.len;
        const base = from & ~@as(usize, 63);
        if (base != self.base) self.load(bytes, base, set);
        var mask = self.mask & (~@as(u64, 0) << @intCast(from - base));
        while (mask == 0) {
            if (self.base + 64 >= bytes.len) return bytes.len;
            self.load(bytes, self.base + 64, set);
            mask = self.mask;
        }
        return self.base + @ctz(mask);
    }

    fn load(self: *Scan, bytes: []const u8, base: usize, set: Set) void {
        const V = @Vector(64, u8);
        var tail: [64]u8 = @splat(0);
        const n = @min(64, bytes.len - base);
        const v: V = if (n == 64) bytes[base..][0..64].* else short: {
            @memcpy(tail[0..n], bytes[base..][0..n]);
            break :short tail;
        };
        var mask: u64 = 0;
        for ([_]u8{ set.delimiter, set.quote, set.escape, '\n', '\r' }) |c| mask |= @bitCast(v == @as(V, @splat(c)));
        self.base = base;
        self.mask = if (n == 64) mask else mask & ((@as(u64, 1) << @intCast(n)) - 1);
    }
};
