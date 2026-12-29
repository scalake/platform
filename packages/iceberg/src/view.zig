//! Iceberg views: a query under a name, with the columns that it gives.

const std = @import("std");
const storage = @import("storage");
const types = @import("types");
const table_mod = @import("table.zig");
const write = @import("write.zig");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;
const Value = std.json.Value;

pub const Error = error{
    /// There is a view already
    Exists,
    /// It is a table
    IsTable,
    /// Somebody else changed the view in the meantime
    Changed,
    /// No text of the view is in our SQL
    NoDialect,
} || table_mod.Error || std.Io.Writer.Error;

pub const dialect = "scalake";

/// Of the newest version
pub const View = struct {
    sql: []const u8,
    /// The names of its columns, in order
    columns: []const []const u8,
};

const Opened = struct { root: std.json.ObjectMap, hint: ?storage.ETag };

/// Null if nothing is there
fn openRoot(arena: Allocator, store: storage.Storage, prefix: []const u8) Error!?Opened {
    // Before the metadata, so that a change in between is noticed
    const hint: ?storage.ETag = if (store.open(try hintKey(arena, prefix))) |object| blk: {
        defer object.close();
        break :blk object.etag;
    } else |err| switch (err) {
        error.NotFound => null,
        else => |e| return e,
    };
    const root = table_mod.readMetadata(arena, store, prefix) catch |err| switch (err) {
        error.NotIceberg => return null,
        else => |e| return e,
    };
    return .{ .root = root, .hint = hint };
}

pub fn open(arena: Allocator, store: storage.Storage, prefix: []const u8) Error!View {
    const opened = try openRoot(arena, store, prefix) orelse return error.NotIceberg;
    const root = opened.root;
    if (!table_mod.isView(root)) return error.IsTable;
    if ((table_mod.intField(root, "format-version") orelse return error.Corrupt) != 1) return error.UnsupportedVersion;
    const current = table_mod.intField(root, "current-version-id") orelse return error.Corrupt;
    const version = for (try listOf(root, "versions")) |item| {
        if (item != .object) return error.Corrupt;
        if (table_mod.intField(item.object, "version-id") == current) break item.object;
    } else return error.Corrupt;
    const sql = for (try listOf(version, "representations")) |item| {
        if (item != .object) return error.Corrupt;
        const name = table_mod.stringField(item.object, "dialect") orelse continue;
        if (std.ascii.eqlIgnoreCase(name, dialect)) break table_mod.stringField(item.object, "sql") orelse return error.Corrupt;
    } else return error.NoDialect;
    const schema_id = table_mod.intField(version, "schema-id") orelse return error.Corrupt;
    const schema = for (try listOf(root, "schemas")) |item| {
        if (item != .object) return error.Corrupt;
        if (table_mod.intField(item.object, "schema-id") == schema_id) break item.object;
    } else return error.Corrupt;
    const fields = try listOf(schema, "fields");
    const columns = try arena.alloc([]const u8, fields.len);
    for (columns, fields) |*column, item| {
        if (item != .object) return error.Corrupt;
        column.* = table_mod.stringField(item.object, "name") orelse return error.Corrupt;
    }
    return .{ .sql = sql, .columns = columns };
}

/// With `replaces` a view that is there gets a new version. A table never does.
pub fn create(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, columns: []const DataType.Field, sql: []const u8, replaces: bool, now_ms: i64) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const old = try openRoot(arena, store, prefix);
    var uuid: []const u8 = undefined;
    var id: i64 = 1;
    if (old) |o| {
        if (!table_mod.isView(o.root)) return error.IsTable;
        if (!replaces) return error.Exists;
        uuid = table_mod.stringField(o.root, "view-uuid") orelse return error.Corrupt;
        for (try listOf(o.root, "versions")) |item| {
            if (item != .object) return error.Corrupt;
            id = @max(id, 1 + (table_mod.intField(item.object, "version-id") orelse return error.Corrupt));
        }
        for (try listOf(o.root, "schemas")) |item| {
            if (item != .object) return error.Corrupt;
            id = @max(id, 1 + (table_mod.intField(item.object, "schema-id") orelse return error.Corrupt));
        }
    } else {
        var bytes: [16]u8 = undefined;
        io.random(&bytes);
        uuid = try std.fmt.allocPrint(arena, "{x}-{x}-{x}-{x}-{x}", .{ bytes[0..4], bytes[4..6], bytes[6..8], bytes[8..10], bytes[10..16] });
    }

    var out: std.Io.Writer.Allocating = .init(arena);
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try field(&json, "view-uuid", uuid);
    try field(&json, "format-version", 1);
    try field(&json, "location", location);
    try json.objectField("schemas");
    try json.beginArray();
    if (old) |o| for (try listOf(o.root, "schemas")) |item| try json.write(item);
    try json.beginObject();
    try field(&json, "type", "struct");
    try field(&json, "schema-id", id);
    try json.objectField("fields");
    var next: usize = 0;
    try writeFields(&json, columns, &next);
    try json.endObject();
    try json.endArray();
    try field(&json, "current-version-id", id);
    try json.objectField("versions");
    try json.beginArray();
    if (old) |o| for (try listOf(o.root, "versions")) |item| try json.write(item);
    try json.write(.{
        .@"version-id" = id,
        .@"timestamp-ms" = now_ms,
        .@"schema-id" = id,
        .summary = .{ .@"engine-name" = dialect },
        .representations = .{.{ .type = "sql", .sql = sql, .dialect = dialect }},
        .@"default-namespace" = .{"main"},
    });
    try json.endArray();
    try json.objectField("version-log");
    try json.beginArray();
    if (old) |o| for (try listOf(o.root, "version-log")) |item| try json.write(item);
    try json.write(.{ .@"timestamp-ms" = now_ms, .@"version-id" = id });
    try json.endArray();
    try json.endObject();

    var file_id: [16]u8 = undefined;
    io.random(&file_id);
    const name = try std.fmt.allocPrint(arena, "{x}", .{&file_id});
    const key = try table_mod.join(arena, prefix, try std.fmt.allocPrint(arena, "metadata/{s}.metadata.json", .{name}));
    _ = try store.put(key, out.written(), .if_absent);
    const condition: storage.storage.Condition = if (old) |o| if (o.hint) |etag| .{ .if_match = etag } else .if_absent else .if_absent;
    _ = store.put(try hintKey(arena, prefix), name, condition) catch |err| {
        // Nothing leads to the file yet, unless it is not known whether the hint does
        if (err != error.OutcomeUnknown) store.delete(key) catch {};
        return if (err == error.PreconditionFailed) error.Changed else err;
    };
}

/// Removes the view, never a table.
pub fn drop(gpa: Allocator, store: storage.Storage, prefix: []const u8) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opened = try openRoot(arena, store, prefix) orelse return error.NotIceberg;
    if (!table_mod.isView(opened.root)) return error.IsTable;
    // If this stops halfway, what is left is still a view that can be dropped
    try store.delete(try hintKey(arena, prefix));
    const folder = try table_mod.join(arena, prefix, "metadata/");
    while (true) {
        const page = try store.list(arena, .{ .prefix = folder });
        for (page.entries) |entry| try store.delete(entry.key);
        if (!page.truncated) break;
    }
}

fn hintKey(arena: Allocator, prefix: []const u8) Allocator.Error![]const u8 {
    return table_mod.join(arena, prefix, "metadata/version-hint.text");
}

fn listOf(object: std.json.ObjectMap, name: []const u8) error{Corrupt}![]const Value {
    const value = object.get(name) orelse return error.Corrupt;
    return if (value == .array) value.array.items else error.Corrupt;
}

fn field(json: *std.json.Stringify, name: []const u8, value: anytype) Error!void {
    try json.objectField(name);
    try json.write(value);
}

/// `next` is the last number that a field got.
fn writeFields(json: *std.json.Stringify, columns: []const DataType.Field, next: *usize) Error!void {
    const first = next.* + 1;
    next.* += columns.len;
    try json.beginArray();
    for (columns, first..) |column, id| {
        try json.beginObject();
        try field(json, "id", id);
        try field(json, "name", column.name);
        try field(json, "required", !column.nullable);
        try json.objectField("type");
        try writeType(json, column.type, next);
        try json.endObject();
    }
    try json.endArray();
}

/// The type of Iceberg that holds all values of ours
fn writeType(json: *std.json.Stringify, t: DataType, next: *usize) Error!void {
    switch (t) {
        .uint8, .uint16 => try json.write("int"),
        .uint32 => try json.write("long"),
        .uint64 => try json.write("decimal(20, 0)"),
        .list => |list| {
            next.* += 1;
            try json.beginObject();
            try field(json, "type", "list");
            try field(json, "element-id", next.*);
            try field(json, "element-required", !list.nullable);
            try json.objectField("element");
            try writeType(json, list.element, next);
            try json.endObject();
        },
        .@"struct" => |fields| {
            try json.beginObject();
            try field(json, "type", "struct");
            try json.objectField("fields");
            try writeFields(json, fields, next);
            try json.endObject();
        },
        .map => |map| {
            const key = next.* + 1;
            next.* += 2;
            try json.beginObject();
            try field(json, "type", "map");
            try field(json, "key-id", key);
            try json.objectField("key");
            try writeType(json, map.key, next);
            try field(json, "value-id", key + 1);
            try field(json, "value-required", !map.nullable);
            try json.objectField("value");
            try writeType(json, map.value, next);
            try json.endObject();
        },
        else => {
            try json.beginWriteRaw();
            try write.writeIcebergType(json.writer, t);
            json.endWriteRaw();
        },
    }
}

test "a view is made, replaced and dropped" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var local: storage.Local = try .init(testing.allocator, testing.io, tmp.dir, .{});
    defer local.deinit();
    const store = local.storage();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const inner = [_]DataType.Field{ .{ .name = "x", .type = .uint64 }, .{ .name = "y", .type = .date } };
    const columns = [_]DataType.Field{
        .{ .name = "a \"quoted\" name", .type = .int64, .nullable = false },
        .{ .name = "l", .type = .{ .list = &.{ .element = .{ .@"struct" = &inner } } } },
        .{ .name = "m", .type = .{ .map = &.{ .key = .string, .value = .int32 } } },
    };
    try testing.expectError(error.NotIceberg, open(arena, store, "v"));
    try create(testing.allocator, testing.io, store, "v", "file:///v", &columns, "SELECT '\"\n'", false, 1);
    try testing.expectError(error.Exists, create(testing.allocator, testing.io, store, "v", "file:///v", &columns, "SELECT 1", false, 1));
    const first = try open(arena, store, "v");
    try testing.expectEqualStrings("SELECT '\"\n'", first.sql);
    try testing.expectEqual(3, first.columns.len);
    try testing.expectEqualStrings(columns[0].name, first.columns[0]);
    const uuid = table_mod.stringField((try openRoot(arena, store, "v")).?.root, "view-uuid").?;

    try create(testing.allocator, testing.io, store, "v", "file:///v", columns[0..1], "SELECT 2", true, 2);
    const second = try open(arena, store, "v");
    try testing.expectEqualStrings("SELECT 2", second.sql);
    try testing.expectEqual(1, second.columns.len);
    const root = (try openRoot(arena, store, "v")).?.root;
    try testing.expectEqualStrings(uuid, table_mod.stringField(root, "view-uuid").?);
    try testing.expectEqual(2, root.get("versions").?.array.items.len);

    // Neither takes the other for its own
    try testing.expectError(error.IsView, table_mod.Table.open(testing.allocator, store, "v"));
    try testing.expectError(error.IsView, write.create(testing.allocator, testing.io, store, "v", "file:///v", columns[0..1], 1));
    try write.create(testing.allocator, testing.io, store, "t", "file:///t", columns[2..2], 1);
    try testing.expectError(error.IsTable, create(testing.allocator, testing.io, store, "t", "file:///t", &columns, "SELECT 1", true, 1));
    try testing.expectError(error.IsTable, open(arena, store, "t"));
    try testing.expectError(error.IsTable, drop(testing.allocator, store, "t"));

    try testing.expectError(error.UnsupportedType, create(testing.allocator, testing.io, store, "i", "file:///i", &.{.{ .name = "i", .type = .interval }}, "SELECT 1", true, 1));
    try drop(testing.allocator, store, "v");
    try testing.expectError(error.NotIceberg, open(arena, store, "v"));
    try testing.expectError(error.NotIceberg, drop(testing.allocator, store, "v"));
}
