//! Avro object container files, as Iceberg writes manifests.
//! https://avro.apache.org/docs/1.11.1/specification/

const std = @import("std");
const compress = @import("compress");
const Allocator = std.mem.Allocator;

pub const Error = error{
    Corrupt,
    Unsupported,
    TooLong,
} || Allocator.Error;

const max_block = 64 * 1024 * 1024;
const max_schema = 1024 * 1024;
const max_depth = 32;

pub const Value = union(enum) {
    null,
    boolean: bool,
    int: i32,
    long: i64,
    float: f32,
    double: f64,
    bytes: []const u8,
    string: []const u8,
    fixed: []const u8,
    @"enum": i32,
    array: []const Value,
    map: []const MapEntry,
    record: []const Field,
    @"union": Union,

    pub const MapEntry = struct { key: []const u8, value: Value };
    pub const Field = struct { name: []const u8, value: Value };
    pub const Union = struct { index: usize, value: *const Value };

    pub fn field(self: Value, name: []const u8) ?Value {
        const record = switch (self) {
            .record => |fields| fields,
            else => return null,
        };
        for (record) |f| if (std.mem.eql(u8, f.name, name)) return f.value;
        return null;
    }

    pub fn asLong(self: Value) ?i64 {
        return switch (self) {
            .int => |n| n,
            .long => |n| n,
            .@"union" => |u| u.value.asLong(),
            else => null,
        };
    }

    pub fn asString(self: Value) ?[]const u8 {
        return switch (self) {
            .string => |s| s,
            .@"union" => |u| u.value.asString(),
            else => null,
        };
    }
};

const Schema = union(enum) {
    null,
    boolean,
    int,
    long,
    float,
    double,
    bytes,
    string,
    fixed: usize,
    @"enum": usize,
    array: *const Schema,
    map: *const Schema,
    record: []const Schema.Field,
    @"union": []const Schema,

    const Field = struct { name: []const u8, schema: Schema };
};

pub const File = struct {
    arena: std.heap.ArenaAllocator,
    schema: Schema,
    codec: Codec,
    rest: []const u8,
    sync: [16]u8,
    block: []const u8 = &.{},
    block_left: usize = 0,
    gpa: Allocator,

    const Codec = enum { null, deflate, snappy };

    pub fn open(gpa: Allocator, bytes: []const u8) Error!File {
        if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "Obj\x01")) return error.Corrupt;
        var file: File = .{
            .arena = .init(gpa),
            .schema = .null,
            .codec = .null,
            .rest = bytes[4..],
            .sync = undefined,
            .gpa = gpa,
        };
        errdefer file.arena.deinit();
        const arena = file.arena.allocator();
        var schema_json: []const u8 = "";
        var codec_name: []const u8 = "null";
        while (true) {
            const count = try readLong(&file.rest);
            if (count == 0) break;
            var n = count;
            if (n < 0) {
                n = try readLong(&file.rest);
                _ = try readLong(&file.rest);
                n = -n;
            }
            if (n < 0 or n > 1024) return error.Corrupt;
            var i: i64 = 0;
            while (i < n) : (i += 1) {
                const key = try readBytes(&file.rest, arena);
                const value = try readBytes(&file.rest, arena);
                if (std.mem.eql(u8, key, "avro.schema")) schema_json = value;
                if (std.mem.eql(u8, key, "avro.codec")) codec_name = value;
            }
        }
        if (schema_json.len == 0 or schema_json.len > max_schema) return error.Corrupt;
        if (file.rest.len < 16) return error.Corrupt;
        @memcpy(&file.sync, file.rest[0..16]);
        file.rest = file.rest[16..];
        file.codec = std.meta.stringToEnum(Codec, codec_name) orelse return error.Unsupported;
        const parsed = std.json.parseFromSlice(std.json.Value, arena, schema_json, .{}) catch return error.Corrupt;
        file.schema = try parseSchema(arena, parsed.value, 0);
        return file;
    }

    pub fn deinit(file: *File) void {
        file.arena.deinit();
    }

    pub fn next(file: *File) Error!?Value {
        if (file.block_left == 0) {
            if (file.rest.len == 0) return null;
            const count = try readLong(&file.rest);
            if (count <= 0) return error.Corrupt;
            const size = try readLong(&file.rest);
            if (size < 0 or size > max_block) return error.TooLong;
            const packed_bytes = try take(&file.rest, @intCast(size));
            const sync = try take(&file.rest, 16);
            if (!std.mem.eql(u8, sync, &file.sync)) return error.Corrupt;
            file.block = try decodeBlock(file, packed_bytes);
            file.block_left = @intCast(count);
        }
        const value = try readValue(file.arena.allocator(), &file.block, file.schema, 0);
        file.block_left -= 1;
        if (file.block_left == 0 and file.block.len != 0) return error.Corrupt;
        return value;
    }
};

fn decodeBlock(file: *File, packed_bytes: []const u8) Error![]const u8 {
    const arena = file.arena.allocator();
    switch (file.codec) {
        .null => return packed_bytes,
        .deflate => {
            var input: std.Io.Reader = .fixed(packed_bytes);
            var window: [std.compress.flate.max_window_len]u8 = undefined;
            var dec = std.compress.flate.Decompress.init(&input, .raw, &window);
            var out: std.Io.Writer.Allocating = .init(arena);
            _ = dec.reader.streamRemaining(&out.writer) catch return error.Corrupt;
            if (out.written().len > max_block) return error.TooLong;
            return out.written();
        },
        .snappy => {
            if (packed_bytes.len < 4) return error.Corrupt;
            const body = packed_bytes[0 .. packed_bytes.len - 4];
            var output = compress.Output.growing(file.gpa, max_block);
            defer output.deinit();
            compress.snappy.decompress(body, &output) catch return error.Corrupt;
            const crc = std.mem.readInt(u32, packed_bytes[packed_bytes.len - 4 ..][0..4], .big);
            if (crc != std.hash.Crc32.hash(output.bytes[0..output.len])) return error.Corrupt;
            return try arena.dupe(u8, output.bytes[0..output.len]);
        },
    }
}

fn parseSchema(arena: Allocator, value: std.json.Value, depth: usize) Error!Schema {
    if (depth > max_depth) return error.Corrupt;
    switch (value) {
        .string => |name| return named(name),
        .array => |items| {
            const branches = try arena.alloc(Schema, items.items.len);
            for (items.items, branches) |item, *out| out.* = try parseSchema(arena, item, depth + 1);
            return .{ .@"union" = branches };
        },
        .object => |object| {
            const kind = stringField(object, "type") orelse return error.Corrupt;
            if (std.mem.eql(u8, kind, "array")) {
                const items = object.get("items") orelse return error.Corrupt;
                const child = try arena.create(Schema);
                child.* = try parseSchema(arena, items, depth + 1);
                return .{ .array = child };
            }
            if (std.mem.eql(u8, kind, "map")) {
                const values = object.get("values") orelse return error.Corrupt;
                const child = try arena.create(Schema);
                child.* = try parseSchema(arena, values, depth + 1);
                return .{ .map = child };
            }
            if (std.mem.eql(u8, kind, "fixed")) {
                const size = intField(object, "size") orelse return error.Corrupt;
                if (size < 0 or size > 1024 * 1024) return error.Corrupt;
                return .{ .fixed = @intCast(size) };
            }
            if (std.mem.eql(u8, kind, "enum")) {
                const symbols = object.get("symbols") orelse return error.Corrupt;
                if (symbols != .array) return error.Corrupt;
                return .{ .@"enum" = symbols.array.items.len };
            }
            if (std.mem.eql(u8, kind, "record")) {
                const fields_json = object.get("fields") orelse return error.Corrupt;
                if (fields_json != .array) return error.Corrupt;
                const fields = try arena.alloc(Schema.Field, fields_json.array.items.len);
                for (fields_json.array.items, fields) |item, *field| {
                    if (item != .object) return error.Corrupt;
                    const name = stringField(item.object, "name") orelse return error.Corrupt;
                    const typ = item.object.get("type") orelse return error.Corrupt;
                    field.* = .{ .name = try arena.dupe(u8, name), .schema = try parseSchema(arena, typ, depth + 1) };
                }
                return .{ .record = fields };
            }
            return named(kind);
        },
        else => return error.Corrupt,
    }
}

fn named(name: []const u8) Error!Schema {
    if (std.mem.eql(u8, name, "null")) return .null;
    if (std.mem.eql(u8, name, "boolean")) return .boolean;
    if (std.mem.eql(u8, name, "int")) return .int;
    if (std.mem.eql(u8, name, "long")) return .long;
    if (std.mem.eql(u8, name, "float")) return .float;
    if (std.mem.eql(u8, name, "double")) return .double;
    if (std.mem.eql(u8, name, "bytes")) return .bytes;
    if (std.mem.eql(u8, name, "string")) return .string;
    return error.Unsupported;
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

fn intField(object: std.json.ObjectMap, name: []const u8) ?i64 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .integer => |n| n,
        else => null,
    };
}

fn readValue(arena: Allocator, rest: *[]const u8, schema: Schema, depth: usize) Error!Value {
    if (depth > max_depth) return error.Corrupt;
    switch (schema) {
        .null => return .null,
        .boolean => {
            const b = try take(rest, 1);
            if (b[0] > 1) return error.Corrupt;
            return .{ .boolean = b[0] == 1 };
        },
        .int => return .{ .int = std.math.cast(i32, try readLong(rest)) orelse return error.Corrupt },
        .long => return .{ .long = try readLong(rest) },
        .float => {
            const bytes = try take(rest, 4);
            return .{ .float = @bitCast(std.mem.readInt(u32, bytes[0..4], .little)) };
        },
        .double => {
            const bytes = try take(rest, 8);
            return .{ .double = @bitCast(std.mem.readInt(u64, bytes[0..8], .little)) };
        },
        .bytes => return .{ .bytes = try readBytes(rest, arena) },
        .string => return .{ .string = try readBytes(rest, arena) },
        .fixed => |n| return .{ .fixed = try arena.dupe(u8, try take(rest, n)) },
        .@"enum" => |n| {
            const i = try readLong(rest);
            if (i < 0 or i >= n) return error.Corrupt;
            return .{ .@"enum" = @intCast(i) };
        },
        .array => |child| {
            var items: std.ArrayList(Value) = .empty;
            while (true) {
                var count = try readLong(rest);
                if (count == 0) break;
                if (count < 0) {
                    count = try readLong(rest);
                    count = -count;
                }
                if (count < 0 or count > 1_000_000) return error.Corrupt;
                var i: i64 = 0;
                while (i < count) : (i += 1) try items.append(arena, try readValue(arena, rest, child.*, depth + 1));
            }
            return .{ .array = try items.toOwnedSlice(arena) };
        },
        .map => |child| {
            var items: std.ArrayList(Value.MapEntry) = .empty;
            while (true) {
                var count = try readLong(rest);
                if (count == 0) break;
                if (count < 0) {
                    count = try readLong(rest);
                    count = -count;
                }
                if (count < 0 or count > 1_000_000) return error.Corrupt;
                var i: i64 = 0;
                while (i < count) : (i += 1) {
                    const key = try readBytes(rest, arena);
                    try items.append(arena, .{ .key = key, .value = try readValue(arena, rest, child.*, depth + 1) });
                }
            }
            return .{ .map = try items.toOwnedSlice(arena) };
        },
        .record => |fields| {
            const out = try arena.alloc(Value.Field, fields.len);
            for (fields, out) |field, *slot| {
                slot.* = .{ .name = field.name, .value = try readValue(arena, rest, field.schema, depth + 1) };
            }
            return .{ .record = out };
        },
        .@"union" => |branches| {
            const index = try readLong(rest);
            if (index < 0 or index >= branches.len) return error.Corrupt;
            const inner = try arena.create(Value);
            inner.* = try readValue(arena, rest, branches[@intCast(index)], depth + 1);
            return .{ .@"union" = .{ .index = @intCast(index), .value = inner } };
        },
    }
}

fn readLong(rest: *[]const u8) Error!i64 {
    var n: u64 = 0;
    var shift: u6 = 0;
    while (true) {
        if (rest.len == 0) return error.Corrupt;
        const b = rest.*[0];
        rest.* = rest.*[1..];
        n |= @as(u64, b & 0x7f) << shift;
        if (b & 0x80 == 0) break;
        if (shift >= 63) return error.Corrupt;
        shift += 7;
    }
    const bits: i64 = @bitCast(n);
    return (bits >> 1) ^ -(bits & 1);
}

fn readBytes(rest: *[]const u8, arena: Allocator) Error![]const u8 {
    const n = try readLong(rest);
    if (n < 0 or n > max_block) return error.Corrupt;
    return arena.dupe(u8, try take(rest, @intCast(n)));
}

fn take(rest: *[]const u8, n: usize) Error![]const u8 {
    if (rest.len < n) return error.Corrupt;
    const out = rest.*[0..n];
    rest.* = rest.*[n..];
    return out;
}

fn writeLong(out: *std.ArrayList(u8), gpa: Allocator, value: i64) !void {
    var n = (@as(u64, @bitCast(value)) << 1) ^ @as(u64, @bitCast(value >> 63));
    while (n >= 0x80) {
        try out.append(gpa, @intCast((n & 0x7f) | 0x80));
        n >>= 7;
    }
    try out.append(gpa, @intCast(n));
}

test "uncompressed records" {
    const gpa = std.testing.allocator;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(gpa);
    try bytes.appendSlice(gpa, "Obj\x01");
    // two metadata entries
    try writeLong(&bytes, gpa, 2);
    const schema = "{\"type\":\"record\",\"name\":\"r\",\"fields\":[{\"name\":\"n\",\"type\":\"long\"},{\"name\":\"s\",\"type\":\"string\"}]}";
    try writeLong(&bytes, gpa, "avro.schema".len);
    try bytes.appendSlice(gpa, "avro.schema");
    try writeLong(&bytes, gpa, schema.len);
    try bytes.appendSlice(gpa, schema);
    try writeLong(&bytes, gpa, "avro.codec".len);
    try bytes.appendSlice(gpa, "avro.codec");
    try writeLong(&bytes, gpa, "null".len);
    try bytes.appendSlice(gpa, "null");
    try writeLong(&bytes, gpa, 0);
    const sync = [_]u8{1} ** 16;
    try bytes.appendSlice(gpa, &sync);
    var block: std.ArrayList(u8) = .empty;
    defer block.deinit(gpa);
    try writeLong(&block, gpa, 7);
    try writeLong(&block, gpa, 3);
    try block.appendSlice(gpa, "Eva");
    try writeLong(&bytes, gpa, 1);
    try writeLong(&bytes, gpa, @intCast(block.items.len));
    try bytes.appendSlice(gpa, block.items);
    try bytes.appendSlice(gpa, &sync);

    var file = try File.open(gpa, bytes.items);
    defer file.deinit();
    const row = (try file.next()).?;
    try std.testing.expectEqual(@as(i64, 7), row.field("n").?.asLong().?);
    try std.testing.expectEqualStrings("Eva", row.field("s").?.asString().?);
    try std.testing.expect((try file.next()) == null);
}
