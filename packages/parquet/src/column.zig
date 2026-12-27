//! Reads one leaf column of a row group: its pages, levels and values.

const std = @import("std");
const columnar = @import("columnar");
const compress = @import("compress");
const types = @import("types");
const encodings = @import("encodings.zig");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const Leaf = @import("schema.zig").Leaf;
const DataType = columnar.DataType;
const Scalar = columnar.array.Scalar;
const View = columnar.View;
const Values = encodings.Values;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The file does not follow the format.
    Corrupt,
    ChecksumMismatch,
    UnsupportedCodec,
    UnsupportedEncoding,
    /// A timestamp or time is finer than a microsecond.
    InexactTimestamp,
    /// A value does not fit the column's type.
    ValueOutOfRange,
    /// Text that is not UTF-8.
    InvalidUtf8,
    /// The columns of a row group disagree about the number of rows.
    RowCountMismatch,
} || Allocator.Error;

/// What was read for one batch: a level for every place, and the values that are
/// not null, one after the other.
pub const Output = struct {
    /// Memory that lives as long as the batch
    arena: Allocator,
    gpa: Allocator,
    defs: std.ArrayList(u8) = .empty,
    reps: std.ArrayList(u8) = .empty,
    /// In the layout of the column, but a byte for a boolean
    slots: std.array_list.Aligned(u8, .@"16") = .empty,
    places: usize = 0,
    values: usize = 0,
    blocks: columnar.Blocks = .{},

    pub fn deinit(self: *Output) void {
        self.defs.deinit(self.gpa);
        self.reps.deinit(self.gpa);
        self.slots.deinit(self.gpa);
    }

    /// Starts a new batch and keeps the memory.
    pub fn reset(self: *Output, arena: Allocator) void {
        self.arena = arena;
        // `clearRetainingCapacity` would fill them
        self.defs.items.len = 0;
        self.reps.items.len = 0;
        self.slots.items.len = 0;
        self.places = 0;
        self.values = 0;
        self.blocks = .{};
    }

    pub fn slotsAs(self: *const Output, comptime T: type) []const T {
        return @as([*]const T, @ptrCast(self.slots.items.ptr))[0..self.values];
    }

    fn addSlots(self: *Output, comptime T: type, n: usize) Allocator.Error![]T {
        const bytes = try self.slots.addManyAsSlice(self.gpa, n * @sizeOf(T));
        return @alignCast(std.mem.bytesAsSlice(T, bytes));
    }
};

pub fn slotSize(t: DataType) usize {
    return if (t == .boolean) 1 else columnar.array.slotSize(t);
}

const Levels = union(enum) {
    none,
    runs: encodings.Hybrid,
    packed_bits: encodings.BitPacked,

    fn read(self: *Levels, out: []u8, max: u8) error{Corrupt}!void {
        switch (self.*) {
            .none => return error.Corrupt,
            .runs => |*runs| try runs.read(u8, out),
            .packed_bits => |*bits| try bits.read(out),
        }
        if (std.mem.max(u8, out) > max) return error.Corrupt;
    }
};

const Dictionary = struct {
    count: usize = 0,
    /// Finished slots, for all types but strings
    slots: std.array_list.Aligned(u8, .@"16") = .empty,
    /// Strings point into `page`
    strings: std.ArrayList([]const u8) = .empty,
    page: []const u8 = &.{},
    buffer: std.ArrayList(u8) = .empty,
    /// The strings that the current batch has copied already
    views: std.ArrayList(View) = .empty,
    copied: std.ArrayList(u32) = .empty,
};

pub fn usesDictionary(encoding: format.Encoding) bool {
    return encoding == .rle_dictionary or encoding == .plain_dictionary;
}

/// Whether one of the pages uses the dictionary, or cannot be read
pub fn needDictionary(pages: thrift.Reader) bool {
    var left = pages;
    while (left.rest.len > 0) {
        const header = left.read(std.testing.failing_allocator, format.PageHeader) catch return true;
        _ = left.take(std.math.cast(usize, header.compressed_page_size) orelse return true) catch return true;
        if (header.data_page_header) |h| if (usesDictionary(h.encoding)) return true;
        if (header.data_page_header_v2) |h| if (usesDictionary(h.encoding)) return true;
    }
    return false;
}

pub const Reader = struct {
    gpa: Allocator,
    context: *compress.Context,
    leaf: Leaf,
    codec: format.Codec,
    verify_checksums: bool,
    /// The pages that were not read yet
    pages: thrift.Reader,
    /// Places in those pages
    places_left: usize,
    /// Places in the current page
    page_left: usize = 0,
    buffer: std.ArrayList(u8) = .empty,
    reps: Levels = .none,
    defs: Levels = .none,
    values: Values = .none,
    /// Repetition levels read ahead, to find where a row ends
    ahead: [encodings.step]u8 = undefined,
    ahead_start: usize = 0,
    ahead_end: usize = 0,
    has_dictionary: bool = false,
    dictionary: Dictionary = .{},
    batch: u32 = 0,
    /// Rows of each page, if only some pages are there
    page_rows: ?[]const u64 = null,
    /// Pages with data that were begun, and rows of the last
    page: usize = 0,
    page_started: u64 = 0,
    scratch: encodings.Scratch,
    last: encodings.Scratch,

    pub fn init(gpa: Allocator, context: *compress.Context, leaf: Leaf, meta: format.ColumnMetaData, chunk: []const u8, verify_checksums: bool) error{Corrupt}!Reader {
        return .{
            .gpa = gpa,
            .context = context,
            .leaf = leaf,
            .codec = meta.codec,
            .verify_checksums = verify_checksums,
            .pages = .{ .rest = chunk },
            .places_left = std.math.cast(usize, meta.num_values) orelse return error.Corrupt,
            .scratch = .{ .gpa = gpa },
            .last = .{ .gpa = gpa },
        };
    }

    pub fn deinit(self: *Reader) void {
        const gpa = self.gpa;
        self.buffer.deinit(gpa);
        self.scratch.deinit();
        self.last.deinit();
        const d = &self.dictionary;
        d.slots.deinit(gpa);
        d.strings.deinit(gpa);
        d.buffer.deinit(gpa);
        d.views.deinit(gpa);
        d.copied.deinit(gpa);
    }

    /// Whether every place was read.
    pub fn done(self: *const Reader) bool {
        return self.places_left == 0 and self.page_left == 0;
    }

    /// Reads `rows` whole rows into `out`, which was reset.
    pub fn read(self: *Reader, rows: usize, out: *Output) Error!void {
        self.batch += 1;
        if (self.leaf.max_rep == 0) {
            var left = rows;
            while (left > 0) {
                if (self.page_left == 0) if (!try self.nextPage()) return error.RowCountMismatch;
                const n = @min(left, self.page_left);
                try self.readPlaces(n, out);
                left -= n;
            }
            return;
        }
        var started: usize = 0;
        while (true) {
            if (self.ahead_start == self.ahead_end) {
                if (self.page_left == 0) if (!try self.nextPage()) {
                    if (started != rows) return error.RowCountMismatch;
                    return;
                };
                self.ahead_start = 0;
                self.ahead_end = @min(self.page_left, self.ahead.len);
                try self.reps.read(self.ahead[0..self.ahead_end], self.leaf.max_rep);
            }
            const ahead = self.ahead[self.ahead_start..self.ahead_end];
            // A row starts wherever the level is 0
            const n = for (ahead, 0..) |rep, i| {
                if (rep != 0) continue;
                if (started == rows) break i;
                started += 1;
                self.page_started += 1;
            } else ahead.len;
            if (n > 0) {
                if (started == 0) return error.Corrupt;
                try out.reps.appendSlice(out.gpa, ahead[0..n]);
                try self.readPlaces(n, out);
                self.ahead_start += n;
            }
            if (n < ahead.len) return;
        }
    }

    /// Reads levels and values of `n` places of the current page.
    fn readPlaces(self: *Reader, n: usize, out: *Output) Error!void {
        var values = n;
        if (self.leaf.max_def > 0) {
            const defs = try out.defs.addManyAsSlice(out.gpa, n);
            try self.defs.read(defs, self.leaf.max_def);
            values = std.mem.countScalar(u8, defs, self.leaf.max_def);
        }
        out.places += n;
        self.page_left -= n;
        while (values > 0) {
            const part = @min(values, encodings.step);
            if (self.values == .dictionary) try self.lookUp(part, out) else try self.decode(&self.values, part, out);
            values -= part;
        }
    }

    fn decode(self: *Reader, values: *Values, n: usize, out: *Output) Error!void {
        switch (self.leaf.physical) {
            inline .boolean, .int32, .int64, .int96, .float, .double, .byte_array, .fixed_len_byte_array => |physical| {
                const P = Physical(physical);
                var buffer: [encodings.step]P = undefined;
                try values.read(P, buffer[0..n], self.leaf.length, &self.scratch, &self.last);
                try convert(P, self.leaf, buffer[0..n], out);
            },
            _ => return error.Corrupt,
        }
    }

    fn lookUp(self: *Reader, n: usize, out: *Output) Error!void {
        var buffer: [encodings.step]u32 = undefined;
        const indices = buffer[0..n];
        try self.values.dictionary.read(u32, indices);
        const d = &self.dictionary;
        if (std.mem.max(u32, indices) >= d.count) return error.Corrupt;
        if (columnar.array.Layout.of(self.leaf.type) == .views) {
            const slots = try out.addSlots(View, n);
            for (slots, indices) |*slot, i| {
                if (d.copied.items[i] != self.batch) {
                    d.views.items[i] = out.blocks.store(out.arena, d.strings.items[i]) catch |err| return stored(err);
                    d.copied.items[i] = self.batch;
                }
                slot.* = d.views.items[i];
            }
        } else switch (slotSize(self.leaf.type)) {
            inline 1, 2, 4, 8, 16 => |size| {
                const T = std.meta.Int(.unsigned, size * 8);
                const all: []const T = @alignCast(std.mem.bytesAsSlice(T, d.slots.items));
                for (try out.addSlots(T, n), indices) |*slot, i| slot.* = all[i];
            },
            else => unreachable,
        }
        out.values += n;
    }

    /// Goes to the next page with data. False at the end of the column.
    fn nextPage(self: *Reader) Error!bool {
        if (self.page_rows) |rows| {
            // The row numbers of the index must be those of the pages
            if (self.page > 0 and self.leaf.max_rep > 0 and self.page_started != rows[self.page - 1]) return error.RowCountMismatch;
            if (self.page == rows.len) return false;
        }
        while (self.places_left > 0) {
            // The structs of a page header have no lists
            const header = try self.pages.read(std.testing.failing_allocator, format.PageHeader);
            const size = std.math.cast(usize, header.compressed_page_size) orelse return error.Corrupt;
            const full_size = std.math.cast(usize, header.uncompressed_page_size) orelse return error.Corrupt;
            const page = try self.pages.take(size);
            if (self.verify_checksums) if (header.crc) |crc| {
                if (std.hash.Crc32.hash(page) != @as(u32, @bitCast(crc))) return error.ChecksumMismatch;
            };
            switch (header.type) {
                .dictionary_page => try self.readDictionary(header.dictionary_page_header orelse return error.Corrupt, page, full_size),
                .data_page => try self.startV1(header.data_page_header orelse return error.Corrupt, page, full_size),
                .data_page_v2 => try self.startV2(header.data_page_header_v2 orelse return error.Corrupt, page, full_size),
                .index_page, _ => {},
            }
            if (self.page_left > 0) return true;
        }
        return false;
    }

    fn startPage(self: *Reader, count: i32) error{Corrupt}!void {
        const n = std.math.cast(usize, count) orelse return error.Corrupt;
        if (n > self.places_left) return error.Corrupt;
        self.places_left -= n;
        self.page_left = n;
        if (self.page_rows) |rows| {
            if (self.page == rows.len or (self.leaf.max_rep == 0 and n != rows[self.page])) return error.Corrupt;
        }
        self.page += 1;
        self.page_started = 0;
        self.ahead_start = 0;
        self.ahead_end = 0;
    }

    fn startV1(self: *Reader, header: format.DataPageHeader, page: []const u8, full_size: usize) Error!void {
        try self.startPage(header.num_values);
        if (self.page_left == 0) return;
        var r: thrift.Reader = .{ .rest = try self.decompress(page, full_size, &self.buffer) };
        self.reps = try levelsV1(&r, header.repetition_level_encoding, self.leaf.max_rep, self.page_left);
        self.defs = try levelsV1(&r, header.definition_level_encoding, self.leaf.max_def, self.page_left);
        try self.startValues(header.encoding, r.rest);
    }

    fn levelsV1(r: *thrift.Reader, encoding: format.Encoding, max: u8, count: usize) Error!Levels {
        if (max == 0) return .none;
        const width: u6 = @bitSizeOf(u8) - @clz(max);
        switch (encoding) {
            .rle => {
                const size = std.mem.readInt(u32, (try r.take(4))[0..4], .little);
                return .{ .runs = .init(try r.take(size), width) };
            },
            .bit_packed => return .{ .packed_bits = .{ .in = try r.take((count * width + 7) / 8), .width = width } },
            else => return error.UnsupportedEncoding,
        }
    }

    fn startV2(self: *Reader, header: format.DataPageHeaderV2, page: []const u8, full_size: usize) Error!void {
        try self.startPage(header.num_values);
        if (self.page_left == 0) return;
        // The levels come first and are never compressed
        var r: thrift.Reader = .{ .rest = page };
        const reps = try r.take(std.math.cast(usize, header.repetition_levels_byte_length) orelse return error.Corrupt);
        const defs = try r.take(std.math.cast(usize, header.definition_levels_byte_length) orelse return error.Corrupt);
        if (reps.len + defs.len > full_size) return error.Corrupt;
        self.reps = .{ .runs = .init(reps, @bitSizeOf(u8) - @clz(self.leaf.max_rep)) };
        self.defs = .{ .runs = .init(defs, @bitSizeOf(u8) - @clz(self.leaf.max_def)) };
        const size = full_size - reps.len - defs.len;
        // Some writers leave out what would decompress to nothing
        const values = if (size == 0) "" else if (header.is_compressed) try self.decompress(r.rest, size, &self.buffer) else r.rest;
        try self.startValues(header.encoding, values);
    }

    fn startValues(self: *Reader, encoding: format.Encoding, in: []const u8) Error!void {
        const physical = self.leaf.physical;
        // Without values there may be nothing at all, not even a header
        self.values = if (in.len == 0) .none else switch (encoding) {
            .plain => if (physical == .boolean) .{ .bits = .{ .in = in } } else .{ .plain = .{ .rest = in } },
            .plain_dictionary, .rle_dictionary => dictionary: {
                if (!self.has_dictionary or in[0] > 32) return error.Corrupt;
                break :dictionary .{ .dictionary = .init(in[1..], @intCast(in[0])) };
            },
            .rle => runs: {
                if (physical != .boolean) return error.UnsupportedEncoding;
                var r: thrift.Reader = .{ .rest = in };
                const size = std.mem.readInt(u32, (try r.take(4))[0..4], .little);
                break :runs .{ .runs = .init(try r.take(size), 1) };
            },
            .delta_binary_packed => switch (physical) {
                .int32, .int64 => .{ .delta = try .init(in) },
                else => return error.UnsupportedEncoding,
            },
            .delta_length_byte_array => if (physical == .byte_array) try .deltaLength(in) else return error.UnsupportedEncoding,
            .delta_byte_array => switch (physical) {
                .byte_array, .fixed_len_byte_array => try .deltaBytes(in),
                else => return error.UnsupportedEncoding,
            },
            .byte_stream_split => try .splitStreams(in, switch (physical) {
                .int32, .float => 4,
                .int64, .double => 8,
                .fixed_len_byte_array => self.leaf.length,
                else => return error.UnsupportedEncoding,
            }),
            .bit_packed, .alp, _ => return error.UnsupportedEncoding,
        };
        self.last.bytes.clearRetainingCapacity();
    }

    fn readDictionary(self: *Reader, header: format.DictionaryPageHeader, page: []const u8, full_size: usize) Error!void {
        if (self.has_dictionary) return error.Corrupt;
        if (header.encoding != .plain and header.encoding != .plain_dictionary) return error.UnsupportedEncoding;
        if (self.leaf.physical == .boolean) return error.UnsupportedEncoding;
        const n = std.math.cast(usize, header.num_values) orelse return error.Corrupt;
        const d = &self.dictionary;
        d.page = try self.decompress(page, full_size, &d.buffer);
        // Even an empty string has a length of four bytes
        if (n > d.page.len) return error.Corrupt;
        var values: Values = .{ .plain = .{ .rest = d.page } };
        var out: Output = .{ .arena = undefined, .gpa = self.gpa };
        defer out.deinit();
        const is_text = columnar.array.Layout.of(self.leaf.type) == .views;
        if (is_text) try d.strings.resize(self.gpa, n);
        var i: usize = 0;
        while (i < n) {
            const part = @min(n - i, encodings.step);
            if (is_text) {
                const strings = d.strings.items[i..][0..part];
                try values.read([]const u8, strings, self.leaf.length, &self.scratch, &self.last);
                if (self.leaf.type == .string) for (strings) |s| if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8;
            } else try self.decode(&values, part, &out);
            i += part;
        }
        // Bytes left over mean that the values were not what the schema says. Byte
        // arrays have their own lengths, so there it does no harm.
        if (self.leaf.physical != .byte_array and values.plain.rest.len != 0) return error.Corrupt;
        if (is_text) {
            try d.views.resize(self.gpa, n);
            try d.copied.resize(self.gpa, n);
            @memset(d.copied.items, 0);
        } else std.mem.swap(@TypeOf(d.slots), &d.slots, &out.slots);
        d.count = n;
        self.has_dictionary = true;
    }

    fn decompress(self: *Reader, in: []const u8, size: usize, buffer: *std.ArrayList(u8)) Error![]const u8 {
        const codec: compress.Codec = switch (self.codec) {
            .uncompressed => return if (in.len == size) in else error.Corrupt,
            .snappy => .snappy,
            .gzip => .gzip,
            .zstd => .zstd,
            .lz4_raw, .lz4 => .lz4_block,
            .lzo, .brotli, _ => return error.UnsupportedCodec,
        };
        try buffer.resize(self.gpa, size);
        const out = buffer.items;
        if (self.codec == .lz4) {
            // The name has stood for three formats. Hadoop's comes first, then
            // frames, then plain blocks.
            if (try self.hadoopLz4(in, out)) return out;
            if (self.context.decompressInto(.lz4_frame, in, out)) return out else |err| if (err == error.OutOfMemory) return error.OutOfMemory;
        }
        self.context.decompressInto(codec, in, out) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.UnsupportedDictionary => error.UnsupportedCodec,
            error.Corrupt, error.TooLong => error.Corrupt,
        };
        return out;
    }

    /// Blocks that each follow their two sizes, highest byte first.
    fn hadoopLz4(self: *Reader, in: []const u8, out: []u8) Allocator.Error!bool {
        var r: thrift.Reader = .{ .rest = in };
        var at: usize = 0;
        while (r.rest.len > 0) {
            const sizes = r.take(8) catch return false;
            const size = std.mem.readInt(u32, sizes[0..4], .big);
            const block = r.take(std.mem.readInt(u32, sizes[4..8], .big)) catch return false;
            if (size > out.len - at) return false;
            self.context.decompressInto(.lz4_block, block, out[at..][0..size]) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else false;
            at += size;
        }
        return at == out.len;
    }
};

fn Physical(comptime physical: format.Type) type {
    return switch (physical) {
        .boolean => bool,
        .int32 => i32,
        .int64 => i64,
        .int96 => [12]u8,
        .float => f32,
        .double => f64,
        .byte_array, .fixed_len_byte_array => []const u8,
        _ => comptime unreachable,
    };
}

fn stored(err: error{ OutOfMemory, ValueTooLong }) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ValueTooLong => error.ValueOutOfRange,
    };
}

fn convert(comptime P: type, leaf: Leaf, in: []const P, out: *Output) Error!void {
    switch (leaf.type) {
        .list, .@"struct", .map => unreachable,
        inline else => |_, kind| {
            if (comptime !convertible(P, kind)) unreachable;
            if (comptime columnar.array.Layout.of(kind) == .views) {
                for (try out.addSlots(View, in.len), in) |*slot, v| {
                    if (kind == .string and !std.unicode.utf8ValidateSlice(v)) return error.InvalidUtf8;
                    slot.* = out.blocks.store(out.arena, v) catch |err| return stored(err);
                }
            } else {
                const slots = try out.addSlots(Scalar(kind), in.len);
                if (P == Scalar(kind) and kind != .timestamp and kind != .timestamp_tz and kind != .time) {
                    @memcpy(slots, in);
                } else for (slots, in) |*slot, v| slot.* = try convertOne(P, kind, leaf, v);
            }
        },
    }
    out.values += in.len;
}

/// The pairs that `leafType` in schema.zig makes.
fn convertible(comptime P: type, comptime kind: DataType.Kind) bool {
    return switch (P) {
        bool => kind == .boolean,
        i32 => switch (kind) {
            .int8, .int16, .int32, .uint8, .uint16, .uint32, .date, .time, .decimal => true,
            else => false,
        },
        i64 => switch (kind) {
            .int64, .uint64, .time, .timestamp, .timestamp_tz, .decimal => true,
            else => false,
        },
        [12]u8 => kind == .timestamp,
        f32 => kind == .float32,
        f64 => kind == .float64,
        []const u8 => switch (kind) {
            .string, .binary, .decimal, .float32, .interval, .timestamp, .timestamp_tz => true,
            else => false,
        },
        else => comptime unreachable,
    };
}

fn convertOne(comptime P: type, comptime kind: DataType.Kind, leaf: Leaf, v: P) Error!Scalar(kind) {
    const T = Scalar(kind);
    switch (kind) {
        .decimal => {
            const digits: i128 = if (P == []const u8) try bigEndian(v) else v;
            return types.decimal.fit(digits, leaf.type.decimal.precision) orelse error.ValueOutOfRange;
        },
        .time => {
            const micros = try toMicros(v, leaf.unit);
            const day = 24 * 60 * 60 * std.time.us_per_s;
            return if (micros >= 0 and micros < day) micros else error.ValueOutOfRange;
        },
        .timestamp, .timestamp_tz => {
            if (P == i64) return toMicros(v, leaf.unit);
            if (P == []const u8) return toMicros(std.mem.readInt(i96, v[0..12], .little), leaf.unit);
            // INT96: nanoseconds of the day, then the Julian day
            const nanos = std.mem.readInt(i64, v[0..8], .little);
            const day = std.mem.readInt(i32, v[8..12], .little);
            const total = (@as(i128, day) - 2440588) * std.time.ns_per_day + nanos;
            if (@rem(total, 1000) != 0) return error.InexactTimestamp;
            // Spark writes the last years of its range with an overflow, and
            // reads them back with another
            return @truncate(@divExact(total, 1000));
        },
        .float32 => {
            const half: f16 = @bitCast(std.mem.readInt(u16, v[0..2], .little));
            return half;
        },
        .interval => {
            const months = std.mem.readInt(u32, v[0..4], .little);
            const days = std.mem.readInt(u32, v[4..8], .little);
            return .{
                .months = std.math.cast(i32, months) orelse return error.ValueOutOfRange,
                .days = std.math.cast(i32, days) orelse return error.ValueOutOfRange,
                .micros = @as(i64, std.mem.readInt(u32, v[8..12], .little)) * std.time.us_per_ms,
            };
        },
        .uint32, .uint64 => return @bitCast(v),
        else => return std.math.cast(T, v) orelse error.ValueOutOfRange,
    }
}

fn toMicros(v: i128, unit: @import("schema.zig").Unit) Error!i64 {
    const micros = switch (unit) {
        .millis => v * 1000,
        .micros => v,
        .nanos => if (@rem(v, 1000) == 0) @divExact(v, 1000) else return error.InexactTimestamp,
    };
    return std.math.cast(i64, micros) orelse error.ValueOutOfRange;
}

/// A two's complement number of any length.
fn bigEndian(bytes: []const u8) error{ValueOutOfRange}!i128 {
    if (bytes.len == 0) return 0;
    const negative = bytes[0] >> 7 == 1;
    var value: i128 = if (negative) -1 else 0;
    for (bytes, 0..) |b, i| {
        // More than 16 bytes are fine if they only repeat the sign
        if (i + 16 < bytes.len and b != @as(u8, if (negative) 0xff else 0)) return error.ValueOutOfRange;
        value = value << 8 | b;
    }
    if ((value < 0) != negative) return error.ValueOutOfRange;
    return value;
}

test bigEndian {
    try std.testing.expectEqual(-2, try bigEndian(&.{0xfe}));
    try std.testing.expectEqual(254, try bigEndian(&.{ 0, 0xfe }));
    try std.testing.expectEqual(-256, try bigEndian(&(@as([20]u8, @splat(0xff)) ++ .{0})));
    try std.testing.expectError(error.ValueOutOfRange, bigEndian(&(.{1} ++ @as([16]u8, @splat(0)))));
    try std.testing.expectError(error.ValueOutOfRange, bigEndian(&(.{0} ++ @as([16]u8, @splat(0xff)))));
}
