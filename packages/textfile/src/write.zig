//! Writes batches as CSV, or as JSON with an object on each line.

const std = @import("std");
const columnar = @import("columnar");
const types = @import("types");
const Batch = columnar.Batch;
const DataType = types.DataType;
const Value = types.Value;
const Allocator = std.mem.Allocator;
const Out = std.Io.Writer;

pub const Error = error{InvalidOptions} || types.CastError || Out.Error;

pub const CsvOptions = struct {
    delimiter: u8 = ',',
    header: bool = true,
    zone: types.Zone = .utc,
};

/// A null is an empty field and an empty text or binary is `""`, so both come back.
/// Lists, structs and maps are written as JSON.
pub const Csv = struct {
    gpa: Allocator,
    out: *Out,
    options: CsvOptions,
    has_header: bool = false,

    pub fn write(self: *Csv, batch: *const Batch) Error!void {
        const o = self.options;
        if (o.delimiter == '"' or o.delimiter == '\n' or o.delimiter == '\r' or o.delimiter >= 0x80) return error.InvalidOptions;
        if (o.header and !self.has_header) {
            for (batch.fields, 0..) |field, i| {
                if (i > 0) try self.out.writeByte(o.delimiter);
                try self.cell(field.name);
            }
            try self.out.writeByte('\n');
        }
        self.has_header = true;
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        for (0..batch.length) |row| {
            for (batch.columns, 0..) |array, i| {
                if (i > 0) try self.out.writeByte(o.delimiter);
                const value = try array.get(arena, row);
                if (value == .null) continue;
                switch (array.type) {
                    .list, .@"struct", .map => {
                        var text: Out.Allocating = .init(arena);
                        writeJson(arena, &text.writer, value, array.type, o.zone) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
                        try self.cell(text.written());
                    },
                    else => try self.cell((try types.cast(arena, value, array.type, .string, o.zone)).bytes),
                }
            }
            try self.out.writeByte('\n');
            _ = scratch.reset(.retain_capacity);
        }
    }

    fn cell(self: *Csv, s: []const u8) Error!void {
        const special = [_]u8{ self.options.delimiter, '"', '\n', '\r' };
        // Spaces around a value and a byte order mark are what readers like to remove
        const is_plain = s.len > 0 and s[0] != ' ' and s[s.len - 1] != ' ' and s[0] != 0xef and std.mem.indexOfAny(u8, s, &special) == null;
        if (is_plain) return self.out.writeAll(s);
        try self.out.writeByte('"');
        var rest = s;
        while (std.mem.indexOfScalar(u8, rest, '"')) |i| {
            try self.out.writeAll(rest[0..i]);
            try self.out.writeAll("\"\"");
            rest = rest[i + 1 ..];
        }
        try self.out.writeAll(rest);
        try self.out.writeByte('"');
    }
};

/// JSON has no NaN and no infinity: they are written as text, which reads back.
pub const Json = struct {
    gpa: Allocator,
    out: *Out,
    zone: types.Zone = .utc,

    pub fn write(self: *Json, batch: *const Batch) Error!void {
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        for (0..batch.length) |row| {
            try self.out.writeByte('{');
            for (batch.fields, batch.columns, 0..) |field, array, i| {
                if (i > 0) try self.out.writeByte(',');
                try writeString(self.out, field.name);
                try self.out.writeByte(':');
                try writeJson(arena, self.out, try array.get(arena, row), array.type, self.zone);
            }
            try self.out.writeAll("}\n");
            _ = scratch.reset(.retain_capacity);
        }
    }
};

pub fn writeJson(arena: Allocator, out: *Out, value: Value, t: DataType, zone: types.Zone) Error!void {
    if (value == .null) return out.writeAll("null");
    switch (t) {
        .list => |list| {
            try out.writeByte('[');
            for (value.items, 0..) |item, i| {
                if (i > 0) try out.writeByte(',');
                try writeJson(arena, out, item, list.element, zone);
            }
            try out.writeByte(']');
        },
        .@"struct" => |fields| {
            // The fields of a row, `(1, 'a')`, have no names
            const is_row = fields.len > 0 and fields[0].name.len == 0;
            try out.writeByte(if (is_row) '[' else '{');
            for (value.items, fields, 0..) |item, field, i| {
                if (i > 0) try out.writeByte(',');
                if (!is_row) {
                    try writeString(out, field.name);
                    try out.writeByte(':');
                }
                try writeJson(arena, out, item, field.type, zone);
            }
            try out.writeByte(if (is_row) ']' else '}');
        },
        .map => |map| {
            try out.writeByte('{');
            for (value.entries, 0..) |entry, i| {
                if (i > 0) try out.writeByte(',');
                switch (map.key) {
                    .list, .@"struct", .map => {
                        var text: Out.Allocating = .init(arena);
                        writeJson(arena, &text.writer, entry.key, map.key, zone) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;
                        try writeString(out, text.written());
                    },
                    else => try writeString(out, (try types.cast(arena, entry.key, map.key, .string, zone)).bytes),
                }
                try out.writeByte(':');
                try writeJson(arena, out, entry.value, map.value, zone);
            }
            try out.writeByte('}');
        },
        else => {
            const s = (try types.cast(arena, value, t, .string, zone)).bytes;
            const is_bare = switch (t) {
                .boolean, .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal => true,
                .float32, .float64 => std.math.isFinite(value.float),
                else => false,
            };
            if (is_bare) try out.writeAll(s) else try writeString(out, s);
        },
    }
}

fn writeString(out: *Out, s: []const u8) Out.Error!void {
    try out.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        if (c >= 0x20 and c != '"' and c != '\\') continue;
        try out.writeAll(s[start..i]);
        start = i + 1;
        switch (c) {
            '"' => try out.writeAll("\\\""),
            '\\' => try out.writeAll("\\\\"),
            '\n' => try out.writeAll("\\n"),
            '\r' => try out.writeAll("\\r"),
            '\t' => try out.writeAll("\\t"),
            else => try out.print("\\u{x:0>4}", .{c}),
        }
    }
    try out.writeAll(s[start..]);
    try out.writeByte('"');
}

test "a row without names is an array" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var out: Out.Allocating = .init(arena_state.allocator());
    const row: DataType = .{ .@"struct" = &.{ .{ .name = "", .type = .int32 }, .{ .name = "", .type = .string } } };
    try writeJson(arena_state.allocator(), &out.writer, .{ .items = &.{ .{ .int = 1 }, .{ .bytes = "a" } } }, row, .utc);
    try std.testing.expectEqualStrings("[1,\"a\"]", out.written());
}
