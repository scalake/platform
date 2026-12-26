//! Writes one leaf column of a row group: levels, dictionary, pages, bounds.

const std = @import("std");
const columnar = @import("columnar");
const compress = @import("compress");
const bloom = @import("bloom.zig");
const bounds = @import("bounds.zig");
const encoder = @import("encoder.zig");
const format = @import("format.zig");
const thrift = @import("thrift.zig");
const Leaf = @import("schema.zig").Leaf;
const Array = columnar.Array;
const Scalar = columnar.array.Scalar;
const Kind = columnar.DataType.Kind;
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// Parquet has intervals of whole milliseconds, without negative parts.
    UnsupportedInterval,
    /// A decimal with more digits than its type.
    ValueOutOfRange,
    /// A page over 2 GB: a few rows with enormous values.
    TooLarge,
} || Allocator.Error;

pub const Options = struct {
    codec: Codec = .zstd,
    /// A page ends when it has this many bytes or rows.
    page_bytes: usize = 1 << 20,
    page_rows: usize = 20_000,
    dictionary: bool = true,
    /// A larger dictionary is closed, and values are written as they are.
    dictionary_bytes: usize = 1 << 20,
};

pub const Codec = enum { uncompressed, snappy, gzip, zstd, lz4 };

pub const Page = struct {
    /// From the first data page on
    offset: usize,
    size: usize,
    first_row: usize,
    bounds: ?bounds.Bounds.Encoded,
    has_values: bool,
    nulls: u64,
    nans: u64,
};

/// Every distinct value once, found by its bytes.
const Dictionary = struct {
    /// As in the dictionary page
    page: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    /// Positions in `entries` plus one, or 0
    slots: []u32 = &.{},

    const Entry = struct { hash: u64, start: usize, len: usize };

    fn deinit(self: *Dictionary, gpa: Allocator) void {
        self.page.deinit(gpa);
        self.entries.deinit(gpa);
        gpa.free(self.slots);
    }

    fn reset(self: *Dictionary) void {
        self.page.clearRetainingCapacity();
        self.entries.clearRetainingCapacity();
        @memset(self.slots, 0);
    }

    fn value(self: *const Dictionary, i: usize) []const u8 {
        const entry = self.entries.items[i];
        return self.page.items[entry.start..][0..entry.len];
    }

    fn add(self: *Dictionary, gpa: Allocator, bytes: []const u8, has_length: bool) Allocator.Error!u32 {
        if (self.entries.items.len * 2 >= self.slots.len) try self.enlarge(gpa);
        const h = std.hash.Wyhash.hash(0, bytes);
        var at: usize = @intCast(h & (self.slots.len - 1));
        while (self.slots[at] != 0) : (at = (at + 1) & (self.slots.len - 1)) {
            const i = self.slots[at] - 1;
            if (self.entries.items[i].hash == h and std.mem.eql(u8, self.value(i), bytes)) return i;
        }
        const i: u32 = @intCast(self.entries.items.len);
        try self.entries.ensureUnusedCapacity(gpa, 1);
        try appendPlain(gpa, &self.page, bytes, has_length);
        self.entries.appendAssumeCapacity(.{ .hash = h, .start = self.page.items.len - bytes.len, .len = bytes.len });
        self.slots[at] = i + 1;
        return i;
    }

    fn enlarge(self: *Dictionary, gpa: Allocator) Allocator.Error!void {
        const slots = try gpa.alloc(u32, @max(1024, self.slots.len * 4));
        @memset(slots, 0);
        for (self.entries.items, 1..) |entry, i| {
            var at: usize = @intCast(entry.hash & (slots.len - 1));
            while (slots[at] != 0) at = (at + 1) & (slots.len - 1);
            slots[at] = @intCast(i);
        }
        gpa.free(self.slots);
        self.slots = slots;
    }
};

fn appendPlain(gpa: Allocator, out: *std.ArrayList(u8), bytes: []const u8, has_length: bool) Allocator.Error!void {
    if (has_length) {
        var length: [4]u8 = undefined;
        std.mem.writeInt(u32, &length, @intCast(bytes.len), .little); // a view has at most 2^31
        try out.appendSlice(gpa, &length);
    }
    try out.appendSlice(gpa, bytes);
}

pub const Writer = struct {
    gpa: Allocator,
    leaf: Leaf,
    options: Options,
    has_bloom: bool,

    // The page being filled
    reps: std.ArrayList(u8) = .empty,
    defs: std.ArrayList(u8) = .empty,
    places: usize = 0,
    rows: usize = 0,
    indices: std.ArrayList(u32) = .empty,
    /// Values as they are. Booleans take a byte each until the page ends.
    plain: std.ArrayList(u8) = .empty,
    page_bounds: bounds.Bounds = .{},

    // The row group so far
    /// Whether new values go into the dictionary
    use_dictionary: bool,
    dictionary: Dictionary = .{},
    has_dictionary_page: bool = false,
    has_plain_page: bool = false,
    data: std.ArrayList(u8) = .empty,
    pages: std.ArrayList(Page) = .empty,
    /// For the bounds of pages
    arena: std.heap.ArenaAllocator,
    group_rows: usize = 0,
    group_places: usize = 0,
    uncompressed: usize = 0,
    group_bounds: bounds.Bounds = .{},
    /// Of values that are not in the dictionary
    hashes: std.ArrayList(u64) = .empty,

    // Memory that is used again
    /// Rows of the values to add, set by the caller of `add`
    picked: std.ArrayList(usize) = .empty,
    raw: std.ArrayList(u8) = .empty,
    compressed: std.ArrayList(u8) = .empty,

    pub fn init(gpa: Allocator, leaf: Leaf, options: Options, has_bloom: bool) Writer {
        return .{
            .gpa = gpa,
            .leaf = leaf,
            .options = options,
            .has_bloom = has_bloom and leaf.physical != .boolean,
            .use_dictionary = options.dictionary and leaf.physical != .boolean,
            .arena = .init(gpa),
        };
    }

    pub fn deinit(self: *Writer) void {
        const gpa = self.gpa;
        inline for (.{ "reps", "defs", "indices", "plain", "dictionary", "data", "pages", "hashes", "picked", "raw", "compressed", "page_bounds", "group_bounds" }) |name| {
            @field(self, name).deinit(gpa);
        }
        self.arena.deinit();
    }

    /// Starts the next row group.
    pub fn reset(self: *Writer) void {
        self.use_dictionary = self.options.dictionary and self.leaf.physical != .boolean;
        self.dictionary.reset();
        self.has_dictionary_page = false;
        self.has_plain_page = false;
        self.data.clearRetainingCapacity();
        self.pages.clearRetainingCapacity();
        _ = self.arena.reset(.retain_capacity);
        self.group_rows = 0;
        self.group_places = 0;
        self.uncompressed = 0;
        self.group_bounds.reset();
        self.hashes.clearRetainingCapacity();
    }

    pub fn addNull(self: *Writer, rep: u8, def: u8) Allocator.Error!void {
        try self.addLevels(rep, def);
        self.page_bounds.nulls += 1;
    }

    pub fn addValue(self: *Writer, rep: u8, row: usize) Allocator.Error!void {
        try self.addLevels(rep, self.leaf.max_def);
        try self.picked.append(self.gpa, row);
    }

    /// Adds `n` rows of a column that is not nested.
    pub fn addFlat(self: *Writer, array: Array, start: usize, n: usize) Allocator.Error!void {
        try self.picked.ensureUnusedCapacity(self.gpa, n);
        if (self.leaf.max_def > 0) try self.defs.ensureUnusedCapacity(self.gpa, n);
        self.places += n;
        for (start..start + n) |row| {
            const is_null = array.isNull(row);
            if (self.leaf.max_def > 0) self.defs.appendAssumeCapacity(@intFromBool(!is_null));
            if (is_null) self.page_bounds.nulls += 1 else self.picked.appendAssumeCapacity(row);
        }
    }

    fn addLevels(self: *Writer, rep: u8, def: u8) Allocator.Error!void {
        if (self.leaf.max_rep > 0) try self.reps.append(self.gpa, rep);
        if (self.leaf.max_def > 0) try self.defs.append(self.gpa, def);
        self.places += 1;
    }

    /// Takes the picked values of `array`. Their levels are `rows` whole rows.
    pub fn finishRows(self: *Writer, context: *compress.Context, array: Array, rows: usize) Error!void {
        switch (self.leaf.type) {
            .list, .@"struct", .map => unreachable,
            inline else => |_, kind| try self.addValues(kind, array),
        }
        self.picked.clearRetainingCapacity();
        self.rows += rows;
        const full_dictionary = self.use_dictionary and self.dictionary.page.items.len > self.options.dictionary_bytes;
        const size = self.reps.items.len / 8 + self.defs.items.len / 8 + self.plain.items.len + self.indices.items.len * 2;
        if (full_dictionary or size >= self.options.page_bytes or self.rows >= self.options.page_rows) try self.finishPage(context);
        if (full_dictionary) self.use_dictionary = false;
    }

    fn addValues(self: *Writer, comptime kind: Kind, array: Array) Error!void {
        const gpa = self.gpa;
        const rows = self.picked.items;
        if (rows.len == 0) return;
        const has_length = self.leaf.physical == .byte_array;
        // Reserved at once, which is much faster than a look at each value
        const is_bytes = kind == .string or kind == .binary;
        if (self.use_dictionary) {
            try self.indices.ensureUnusedCapacity(gpa, rows.len);
        } else {
            if (self.has_bloom) try self.hashes.ensureUnusedCapacity(gpa, rows.len);
            if (!is_bytes) try self.plain.ensureUnusedCapacity(gpa, rows.len * 16);
        }

        var low = array.value(kind, rows[0]);
        var high = low;
        for (rows) |row| {
            const v = array.value(kind, row);
            switch (kind) {
                .boolean => {
                    low = low and v;
                    high = high or v;
                    self.plain.appendAssumeCapacity(@intFromBool(v));
                    continue;
                },
                .float32, .float64 => self.page_bounds.addFloat(v),
                .string, .binary => {
                    if (std.mem.lessThan(u8, v, low)) low = v;
                    if (std.mem.lessThan(u8, high, v)) high = v;
                },
                .interval => {},
                else => {
                    low = @min(low, v);
                    high = @max(high, v);
                },
            }
            var buffer: [16]u8 = undefined;
            const bytes = try self.encode(kind, v, &buffer);
            if (self.use_dictionary) {
                self.indices.appendAssumeCapacity(try self.dictionary.add(gpa, bytes, has_length));
                continue;
            }
            if (self.has_bloom) self.hashes.appendAssumeCapacity(bloom.hash(bytes));
            if (is_bytes) try appendPlain(gpa, &self.plain, bytes, has_length) else self.plain.appendSliceAssumeCapacity(bytes);
        }
        switch (kind) {
            .boolean => self.page_bounds.addInt(@intFromBool(low), @intFromBool(high)),
            .float32, .float64, .interval => {},
            .string, .binary => for ([_][]const u8{ low, high }) |v| try self.page_bounds.addBytes(gpa, v),
            else => self.page_bounds.addInt(low, high),
        }
    }

    /// The value as the format stores it, without a length.
    fn encode(self: *const Writer, comptime kind: Kind, v: Scalar(kind), buffer: *[16]u8) Error![]const u8 {
        switch (kind) {
            .string, .binary => return v,
            .interval => {
                if (v.months < 0 or v.days < 0 or v.micros < 0 or @mod(v.micros, 1000) != 0) return error.UnsupportedInterval;
                std.mem.writeInt(i32, buffer[0..4], v.months, .little);
                std.mem.writeInt(i32, buffer[4..8], v.days, .little);
                const millis = std.math.cast(u32, @divExact(v.micros, 1000)) orelse return error.UnsupportedInterval;
                std.mem.writeInt(u32, buffer[8..12], millis, .little);
                return buffer[0..12];
            },
            .decimal => {
                const bits: u7 = switch (self.leaf.physical) {
                    .int32 => 32,
                    .int64 => 64,
                    else => return if (@import("types").decimal.fit(v, self.leaf.type.decimal.precision) == null)
                        error.ValueOutOfRange
                    else
                        bounds.bigEndian(buffer, v, self.leaf.length),
                };
                if (@import("types").decimal.fit(v, self.leaf.type.decimal.precision) == null) return error.ValueOutOfRange;
                std.mem.writeInt(i128, buffer, v, .little);
                return buffer[0 .. bits / 8];
            },
            .int8, .int16, .uint8, .uint16 => {
                std.mem.writeInt(i32, buffer[0..4], v, .little);
                return buffer[0..4];
            },
            else => {
                const size = @sizeOf(Scalar(kind));
                buffer[0..size].* = std.mem.toBytes(v); // little-endian, like every platform we build for
                return buffer[0..size];
            },
        }
    }

    pub fn finishPage(self: *Writer, context: *compress.Context) Error!void {
        if (self.places == 0) return;
        const gpa = self.gpa;
        const raw = &self.raw;
        raw.clearRetainingCapacity();
        if (self.leaf.max_rep > 0) try appendLevels(gpa, raw, self.reps.items, self.leaf.max_rep);
        if (self.leaf.max_def > 0) try appendLevels(gpa, raw, self.defs.items, self.leaf.max_def);
        const values_start = raw.items.len;

        const encoding: format.Encoding = if (self.use_dictionary) .rle_dictionary else .plain;
        if (self.use_dictionary) {
            const count = self.dictionary.entries.items.len;
            const width: u6 = if (count < 2) 0 else std.math.log2_int(usize, count - 1) + 1;
            try raw.append(gpa, width);
            try encoder.hybrid(u32, gpa, raw, self.indices.items, width);
        } else if (self.leaf.physical == .boolean) {
            const bytes = try raw.addManyAsSlice(gpa, (self.plain.items.len + 7) / 8);
            @memset(bytes, 0);
            for (self.plain.items, 0..) |v, i| bytes[i / 8] |= v << @intCast(i % 8);
        } else try raw.appendSlice(gpa, self.plain.items);

        // If the first page shows that values hardly repeat, start over without
        if (self.use_dictionary and self.pages.items.len == 0) {
            if (self.dictionary.page.items.len + raw.items.len - values_start >= self.plainSize()) {
                try self.leaveDictionary();
                return self.finishPage(context);
            }
        }

        if (self.use_dictionary) self.has_dictionary_page = true else self.has_plain_page = true;
        const start = self.data.items.len;
        const header: format.DataPageHeader = .{
            .num_values = std.math.cast(i32, self.places) orelse return error.TooLarge,
            .encoding = encoding,
            .definition_level_encoding = .rle,
            .repetition_level_encoding = .rle,
        };
        self.uncompressed += try self.appendPage(context, &self.data, raw.items, .{ .data_page_header = header });
        const b = &self.page_bounds;
        try self.pages.append(gpa, .{
            .offset = start,
            .size = self.data.items.len - start,
            .first_row = self.group_rows,
            .bounds = try b.encode(self.arena.allocator(), self.leaf),
            .has_values = b.nulls < self.places,
            .nulls = b.nulls,
            .nans = b.nans,
        });
        try self.group_bounds.merge(gpa, self.leaf, b);
        self.group_rows += self.rows;
        self.group_places += self.places;
        b.reset();
        self.rows = 0;
        self.places = 0;
        inline for (.{ "reps", "defs", "indices", "plain" }) |name| @field(self, name).clearRetainingCapacity();
    }

    fn plainSize(self: *const Writer) usize {
        const length: usize = if (self.leaf.physical == .byte_array) 4 else 0;
        var size: usize = 0;
        for (self.indices.items) |i| size += self.dictionary.entries.items[i].len + length;
        return size;
    }

    fn leaveDictionary(self: *Writer) Allocator.Error!void {
        for (self.indices.items) |i| try appendPlain(self.gpa, &self.plain, self.dictionary.value(i), self.leaf.physical == .byte_array);
        if (self.has_bloom) for (0..self.dictionary.entries.items.len) |i| try self.hashes.append(self.gpa, bloom.hash(self.dictionary.value(i)));
        self.indices.clearRetainingCapacity();
        self.dictionary.reset();
        self.use_dictionary = false;
    }

    fn appendLevels(gpa: Allocator, out: *std.ArrayList(u8), levels: []const u8, max: u8) Allocator.Error!void {
        const start = out.items.len;
        try out.appendNTimes(gpa, 0, 4);
        try encoder.hybrid(u8, gpa, out, levels, @bitSizeOf(u8) - @clz(max));
        std.mem.writeInt(u32, out.items[start..][0..4], @intCast(out.items.len - start - 4), .little);
    }

    const Kinds = struct {
        data_page_header: ?format.DataPageHeader = null,
        dictionary_page_header: ?format.DictionaryPageHeader = null,
    };

    /// Compresses and appends a page. Returns its size with the header but
    /// without compression.
    fn appendPage(self: *Writer, context: *compress.Context, out: *std.ArrayList(u8), raw: []const u8, kinds: Kinds) Error!usize {
        const codec: ?compress.Codec = switch (self.options.codec) {
            .uncompressed => null,
            .snappy => .snappy,
            .gzip => .gzip,
            .zstd => .zstd,
            .lz4 => .lz4_block,
        };
        var bytes = raw;
        if (codec) |c| {
            self.compressed.clearRetainingCapacity();
            context.compress(self.gpa, c, raw, &self.compressed) catch |err| return switch (err) {
                error.InputTooLong => error.TooLarge,
                error.OutOfMemory => error.OutOfMemory,
            };
            bytes = self.compressed.items;
        }
        const start = out.items.len;
        try thrift.write(self.gpa, out, format.PageHeader{
            .type = if (kinds.data_page_header != null) .data_page else .dictionary_page,
            .uncompressed_page_size = std.math.cast(i32, raw.len) orelse return error.TooLarge,
            .compressed_page_size = std.math.cast(i32, bytes.len) orelse return error.TooLarge,
            .crc = @bitCast(std.hash.Crc32.hash(bytes)),
            .data_page_header = kinds.data_page_header,
            .dictionary_page_header = kinds.dictionary_page_header,
        });
        const header = out.items.len - start;
        try out.appendSlice(self.gpa, bytes);
        return header + raw.len;
    }

    /// Appends the dictionary page to `out`, if there is one.
    pub fn dictionaryPage(self: *Writer, context: *compress.Context, out: *std.ArrayList(u8)) Error!void {
        if (!self.has_dictionary_page) return;
        self.uncompressed += try self.appendPage(context, out, self.dictionary.page.items, .{ .dictionary_page_header = .{
            .num_values = @intCast(self.dictionary.entries.items.len),
            .encoding = .plain,
        } });
    }

    /// Appends the bloom filter to `out`. A column without values gets one too:
    /// it says that nothing is there.
    pub fn bloomFilter(self: *Writer, out: *std.ArrayList(u8)) Allocator.Error!void {
        const entries = if (self.has_dictionary_page) self.dictionary.entries.items.len else 0;
        const size = bloom.size(entries + self.hashes.items.len);
        const filter = try self.gpa.alignedAlloc(u8, .@"4", size);
        defer self.gpa.free(filter);
        @memset(filter, 0);
        for (0..entries) |i| bloom.insert(filter, bloom.hash(self.dictionary.value(i)));
        for (self.hashes.items) |h| bloom.insert(filter, h);
        try thrift.write(self.gpa, out, format.BloomFilterHeader{ .num_bytes = @intCast(size) });
        try out.appendSlice(self.gpa, filter);
    }

    /// What is held in memory for the row group.
    pub fn held(self: *const Writer) usize {
        return self.data.items.len + self.dictionary.page.items.len + self.plain.items.len + self.indices.items.len * 4;
    }
};
