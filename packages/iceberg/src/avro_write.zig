//! Writes Avro object container files with the null codec.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{Corrupt} || Allocator.Error;

pub const Writer = struct {
    gpa: Allocator,
    bytes: std.ArrayList(u8) = .empty,
    block: std.ArrayList(u8) = .empty,
    records: i64 = 0,
    sync: [16]u8,

    pub fn init(gpa: Allocator, schema_json: []const u8) Error!Writer {
        return initMeta(gpa, schema_json, &.{});
    }

    pub fn initMeta(gpa: Allocator, schema_json: []const u8, extra: []const [2][]const u8) Error!Writer {
        var writer: Writer = .{ .gpa = gpa, .sync = undefined };
        var prng: std.Random.DefaultPrng = .init(0x9e3779b97f4a7c15);
        prng.random().bytes(&writer.sync);
        try writer.bytes.appendSlice(gpa, "Obj\x01");
        try writeLong(&writer.bytes, gpa, @intCast(2 + extra.len));
        try writeString(&writer.bytes, gpa, "avro.schema");
        try writeString(&writer.bytes, gpa, schema_json);
        try writeString(&writer.bytes, gpa, "avro.codec");
        try writeString(&writer.bytes, gpa, "null");
        for (extra) |pair| {
            try writeString(&writer.bytes, gpa, pair[0]);
            try writeString(&writer.bytes, gpa, pair[1]);
        }
        try writeLong(&writer.bytes, gpa, 0);
        try writer.bytes.appendSlice(gpa, &writer.sync);
        return writer;
    }

    pub fn deinit(writer: *Writer) void {
        writer.bytes.deinit(writer.gpa);
        writer.block.deinit(writer.gpa);
    }

    pub fn finish(writer: *Writer) Error![]u8 {
        if (writer.records > 0) try writer.flush();
        return writer.bytes.toOwnedSlice(writer.gpa);
    }

    pub fn startRecord(writer: *Writer) void {
        writer.records += 1;
    }

    pub fn endRecord(writer: *Writer) Error!void {
        if (writer.records >= 64) try writer.flush();
    }

    fn flush(writer: *Writer) Error!void {
        if (writer.records == 0) return;
        try writeLong(&writer.bytes, writer.gpa, writer.records);
        try writeLong(&writer.bytes, writer.gpa, @intCast(writer.block.items.len));
        try writer.bytes.appendSlice(writer.gpa, writer.block.items);
        try writer.bytes.appendSlice(writer.gpa, &writer.sync);
        writer.block.clearRetainingCapacity();
        writer.records = 0;
    }

    pub fn writeNull(writer: *Writer) void {
        _ = writer;
    }

    pub fn writeBoolean(writer: *Writer, value: bool) Error!void {
        try writer.block.append(writer.gpa, if (value) 1 else 0);
    }

    pub fn writeInt(writer: *Writer, value: i32) Error!void {
        try writeLong(&writer.block, writer.gpa, value);
    }

    pub fn writeLongValue(writer: *Writer, value: i64) Error!void {
        try writeLong(&writer.block, writer.gpa, value);
    }

    pub fn writeStringValue(writer: *Writer, value: []const u8) Error!void {
        try writeString(&writer.block, writer.gpa, value);
    }

    pub fn writeBytesValue(writer: *Writer, value: []const u8) Error!void {
        try writeString(&writer.block, writer.gpa, value);
    }

    /// Union branch 0 is null, branch 1 is the value.
    pub fn writeOptionalLong(writer: *Writer, value: ?i64) Error!void {
        if (value) |n| {
            try writeLong(&writer.block, writer.gpa, 1);
            try writeLong(&writer.block, writer.gpa, n);
        } else try writeLong(&writer.block, writer.gpa, 0);
    }

    pub fn writeOptionalString(writer: *Writer, value: ?[]const u8) Error!void {
        if (value) |text| {
            try writeLong(&writer.block, writer.gpa, 1);
            try writeString(&writer.block, writer.gpa, text);
        } else try writeLong(&writer.block, writer.gpa, 0);
    }

    pub fn writeEmptyArray(writer: *Writer) Error!void {
        try writeLong(&writer.block, writer.gpa, 0);
    }

    pub fn writeLongMap(writer: *Writer, entries: []const struct { key: i64, value: i64 }) Error!void {
        if (entries.len == 0) {
            try writeLong(&writer.block, writer.gpa, 0);
            return;
        }
        try writeLong(&writer.block, writer.gpa, @intCast(entries.len));
        for (entries) |entry| {
            var key_buf: [32]u8 = undefined;
            const key = std.fmt.bufPrint(&key_buf, "{d}", .{entry.key}) catch return error.Corrupt;
            try writeString(&writer.block, writer.gpa, key);
            try writeLong(&writer.block, writer.gpa, entry.value);
        }
        try writeLong(&writer.block, writer.gpa, 0);
    }
};

fn writeLong(out: *std.ArrayList(u8), gpa: Allocator, value: i64) Error!void {
    var n = (@as(u64, @bitCast(value)) << 1) ^ @as(u64, @bitCast(value >> 63));
    while (n >= 0x80) {
        try out.append(gpa, @intCast((n & 0x7f) | 0x80));
        n >>= 7;
    }
    try out.append(gpa, @intCast(n));
}

fn writeString(out: *std.ArrayList(u8), gpa: Allocator, value: []const u8) Error!void {
    try writeLong(out, gpa, @intCast(value.len));
    try out.appendSlice(gpa, value);
}
