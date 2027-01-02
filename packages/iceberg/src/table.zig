//! The current snapshot of an Iceberg table.

const std = @import("std");
const storage = @import("storage");
const types = @import("types");
const avro = @import("avro.zig");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;

pub const Error = error{
    NotIceberg,
    /// A view, which `view.zig` reads
    IsView,
    Corrupt,
    UnsupportedVersion,
    UnsupportedDeletes,
    UnsupportedFormat,
    UnsupportedType,
    MissingFile,
    NoSnapshot,
    TooLong,
} || storage.Error || avro.Error;

const max_metadata = 16 * 1024 * 1024;
const max_list = 10_000;

pub const Snapshot = struct {
    id: i64,
    timestamp_ms: i64,
    sequence: i64,
    manifest_list: []const u8,
};

pub const Table = struct {
    arena: std.heap.ArenaAllocator,
    columns: []const DataType.Field,
    /// The field ids of the columns. They stay when a column gets another name.
    ids: []const i32,
    schema_id: i64,
    /// All schemas that the table has or had
    schemas: []const std.json.Value,
    /// No column ever had a higher field id
    last_id: i32,
    files: []const []const u8,
    format_version: i64,
    uuid: []const u8,
    snapshot_id: i64,
    sequence: i64,
    snapshots: []const Snapshot,
    snapshot_values: []const std.json.Value,

    /// `prefix` is empty when `store` is the table folder, otherwise the folder
    /// key inside the store, without a trailing slash.
    pub fn open(gpa: Allocator, store: storage.Storage, prefix: []const u8) Error!Table {
        return openAt(gpa, store, prefix, null);
    }

    pub fn openAt(gpa: Allocator, store: storage.Storage, prefix: []const u8, version: ?i64) Error!Table {
        var table: Table = .{
            .arena = .init(gpa),
            .columns = &.{},
            .ids = &.{},
            .schema_id = 0,
            .schemas = &.{},
            .last_id = 0,
            .files = &.{},
            .format_version = 0,
            .uuid = "",
            .snapshot_id = -1,
            .sequence = 0,
            .snapshots = &.{},
            .snapshot_values = &.{},
        };
        errdefer table.arena.deinit();
        const arena = table.arena.allocator();
        const root: std.json.Value = .{ .object = try readMetadata(arena, store, prefix) };
        if (isView(root.object)) return error.IsView;
        const format_version = intField(root.object, "format-version") orelse return error.Corrupt;
        if (format_version < 1) return error.Corrupt;
        if (format_version > 2) return error.UnsupportedVersion;
        table.format_version = format_version;
        table.uuid = stringField(root.object, "table-uuid") orelse "";
        table.sequence = intField(root.object, "last-sequence-number") orelse 0;
        table.schemas = try schemasOf(arena, root.object);
        table.schema_id = intField(root.object, "current-schema-id") orelse 0;
        const current_id = intField(root.object, "current-snapshot-id") orelse -1;
        if (version) |v| if (v < 0) return error.NoSnapshot;
        const snapshot_id = version orelse current_id;
        table.snapshot_id = snapshot_id;
        const snapshots = root.object.get("snapshots") orelse return error.Corrupt;
        if (snapshots != .array) return error.Corrupt;
        const kept = try arena.alloc(Snapshot, snapshots.array.items.len);
        var n: usize = 0;
        var manifest_list: ?[]const u8 = null;
        for (snapshots.array.items) |item| {
            if (item != .object) return error.Corrupt;
            const id = intField(item.object, "snapshot-id") orelse return error.Corrupt;
            const list = stringField(item.object, "manifest-list") orelse return error.Corrupt;
            kept[n] = .{
                .id = id,
                .timestamp_ms = intField(item.object, "timestamp-ms") orelse 0,
                .sequence = intField(item.object, "sequence-number") orelse 0,
                .manifest_list = list,
            };
            n += 1;
            if (id != snapshot_id) continue;
            manifest_list = list;
            // Without a version the table has its newest columns, also if they are
            // newer than its rows
            if (version != null) table.schema_id = intField(item.object, "schema-id") orelse table.schema_id;
        }
        table.columns, table.ids = try readSchema(arena, table.schemas, table.schema_id);
        table.last_id = std.math.cast(i32, intField(root.object, "last-column-id") orelse 0) orelse return error.Corrupt;
        for (table.ids) |id| table.last_id = @max(table.last_id, id);
        table.snapshots = kept[0..n];
        table.snapshot_values = snapshots.array.items;
        if (snapshot_id < 0) return table;
        const list_path = manifest_list orelse return if (version != null) error.NoSnapshot else error.Corrupt;
        const list_key = try resolve(arena, prefix, list_path);
        table.files = try readDataFiles(arena, store, prefix, list_key);
        return table;
    }

    pub fn deinit(table: *Table) void {
        table.arena.deinit();
    }
};

/// The newest metadata of a table or view
pub fn readMetadata(arena: Allocator, store: storage.Storage, prefix: []const u8) Error!std.json.ObjectMap {
    const bytes = try readAll(arena, store, try findMetadata(arena, store, prefix), max_metadata);
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.Corrupt;
    return if (root == .object) root.object else error.Corrupt;
}

pub const Root = struct { object: std.json.ObjectMap, hint: ?storage.ETag };

/// The metadata of a table or view, to change it. Null if nothing is there.
pub fn openRoot(arena: Allocator, store: storage.Storage, prefix: []const u8) Error!?Root {
    // Before the metadata, so that a change in between is noticed
    const hint: ?storage.ETag = if (store.open(try hintKey(arena, prefix))) |object| blk: {
        defer object.close();
        break :blk object.etag;
    } else |err| switch (err) {
        error.NotFound => null,
        else => |e| return e,
    };
    const object = readMetadata(arena, store, prefix) catch |err| switch (err) {
        error.NotIceberg => return null,
        else => |e| return e,
    };
    return .{ .object = object, .hint = hint };
}

pub fn hintKey(arena: Allocator, prefix: []const u8) Allocator.Error![]const u8 {
    return join(arena, prefix, "metadata/version-hint.text");
}

pub fn isView(root: std.json.ObjectMap) bool {
    return root.contains("view-uuid");
}

fn findMetadata(arena: Allocator, store: storage.Storage, prefix: []const u8) Error![]const u8 {
    const folder = try join(arena, prefix, "metadata");
    const hint_key = try join(arena, folder, "version-hint.text");
    if (readAll(arena, store, hint_key, 1024)) |hint_bytes| {
        const hint = std.mem.trim(u8, hint_bytes, " \t\r\n");
        if (hint.len > 0) {
            const named = try std.fmt.allocPrint(arena, "{s}.metadata.json", .{hint});
            const key = try join(arena, folder, named);
            if (exists(store, key)) return key;
            if (std.fmt.parseInt(u64, hint, 10)) |version| {
                const vname = try std.fmt.allocPrint(arena, "v{d}.metadata.json", .{version});
                const vkey = try join(arena, folder, vname);
                if (exists(store, vkey)) return vkey;
            } else |_| {}
        }
    } else |err| switch (err) {
        error.MissingFile => {},
        else => |e| return e,
    }

    var best: ?[]const u8 = null;
    var after: ?[]const u8 = null;
    const list_prefix = try std.fmt.allocPrint(arena, "{s}/", .{folder});
    while (true) {
        const page = try store.list(arena, .{ .prefix = list_prefix, .after = after, .limit = 1000 });
        for (page.entries) |entry| {
            if (!std.mem.endsWith(u8, entry.key, ".metadata.json")) continue;
            if (best == null or std.mem.order(u8, entry.key, best.?) == .gt) best = entry.key;
        }
        if (!page.truncated) break;
        after = page.entries[page.entries.len - 1].key;
    }
    return best orelse error.NotIceberg;
}

fn readDataFiles(arena: Allocator, store: storage.Storage, prefix: []const u8, list_key: []const u8) Error![]const []const u8 {
    const bytes = try readAll(arena, store, list_key, max_metadata);
    var list = try avro.File.open(arena, bytes);
    defer list.deinit();
    var files: std.ArrayList([]const u8) = .empty;
    var manifests: usize = 0;
    while (try list.next()) |record| {
        manifests += 1;
        if (manifests > max_list) return error.TooLong;
        const content = record.field("content");
        if (content) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
        const path = record.field("manifest_path") orelse return error.Corrupt;
        const manifest_path = path.asString() orelse return error.Corrupt;
        const manifest_key = try resolve(arena, prefix, manifest_path);
        try readManifest(arena, store, prefix, manifest_key, &files);
    }
    return files.toOwnedSlice(arena);
}

fn readManifest(arena: Allocator, store: storage.Storage, prefix: []const u8, key: []const u8, files: *std.ArrayList([]const u8)) Error!void {
    const bytes = try readAll(arena, store, key, max_metadata);
    var manifest = try avro.File.open(arena, bytes);
    defer manifest.deinit();
    var entries: usize = 0;
    while (try manifest.next()) |record| {
        entries += 1;
        if (entries > max_list) return error.TooLong;
        const status = record.field("status") orelse return error.Corrupt;
        const code = status.asLong() orelse return error.Corrupt;
        if (code == 2) continue;
        if (code != 0 and code != 1) return error.Corrupt;
        var data = record.field("data_file") orelse return error.Corrupt;
        if (data == .@"union") data = data.@"union".value.*;
        const file_content = data.field("content");
        if (file_content) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
        const format = data.field("file_format") orelse return error.Corrupt;
        const format_name = format.asString() orelse return error.Corrupt;
        if (!std.ascii.eqlIgnoreCase(format_name, "parquet")) return error.UnsupportedFormat;
        const file_path = data.field("file_path") orelse return error.Corrupt;
        const path = file_path.asString() orelse return error.Corrupt;
        try files.append(arena, try resolve(arena, prefix, path));
        if (files.items.len > max_list) return error.TooLong;
    }
}

pub fn schemasOf(arena: Allocator, root: std.json.ObjectMap) Error![]const std.json.Value {
    const schemas = root.get("schemas") orelse {
        // Of format version 1
        const only = root.get("schema") orelse return error.Corrupt;
        return arena.dupe(std.json.Value, &.{only});
    };
    return if (schemas == .array) schemas.array.items else error.Corrupt;
}

pub fn findSchema(schemas: []const std.json.Value, schema_id: i64) error{Corrupt}!std.json.ObjectMap {
    for (schemas) |item| {
        if (item != .object) return error.Corrupt;
        if ((intField(item.object, "schema-id") orelse 0) == schema_id) return item.object;
    }
    return error.Corrupt;
}

pub fn readSchema(arena: Allocator, schemas: []const std.json.Value, schema_id: i64) Error!struct { []const DataType.Field, []const i32 } {
    const schema = try findSchema(schemas, schema_id);
    const fields_json = schema.get("fields") orelse return error.Corrupt;
    if (fields_json != .array) return error.Corrupt;
    const fields = try arena.alloc(DataType.Field, fields_json.array.items.len);
    const ids = try arena.alloc(i32, fields.len);
    for (fields_json.array.items, fields, ids) |item, *field, *id| {
        if (item != .object) return error.Corrupt;
        id.* = std.math.cast(i32, intField(item.object, "id") orelse return error.Corrupt) orelse return error.Corrupt;
        const name = stringField(item.object, "name") orelse return error.Corrupt;
        const required = switch (item.object.get("required") orelse std.json.Value{ .bool = false }) {
            .bool => |b| b,
            else => false,
        };
        field.* = .{
            .name = try arena.dupe(u8, name),
            .type = try icebergType(arena, item.object.get("type") orelse return error.Corrupt),
            .nullable = !required,
        };
    }
    return .{ fields, ids };
}

fn icebergType(arena: Allocator, value: std.json.Value) Error!DataType {
    if (value == .object) return error.UnsupportedType;
    if (value != .string) return error.Corrupt;
    const name = value.string;
    if (std.mem.eql(u8, name, "boolean")) return .boolean;
    if (std.mem.eql(u8, name, "int")) return .int32;
    if (std.mem.eql(u8, name, "long")) return .int64;
    if (std.mem.eql(u8, name, "float")) return .float32;
    if (std.mem.eql(u8, name, "double")) return .float64;
    if (std.mem.eql(u8, name, "string")) return .string;
    if (std.mem.eql(u8, name, "binary") or std.mem.eql(u8, name, "uuid")) return .binary;
    if (std.mem.startsWith(u8, name, "fixed")) return .binary;
    if (std.mem.eql(u8, name, "date")) return .date;
    if (std.mem.eql(u8, name, "time")) return .time;
    if (std.mem.eql(u8, name, "timestamp")) return .timestamp;
    if (std.mem.eql(u8, name, "timestamptz")) return .timestamp_tz;
    if (std.mem.startsWith(u8, name, "decimal")) {
        const open = std.mem.indexOfScalar(u8, name, '(') orelse return error.Corrupt;
        const comma = std.mem.indexOfScalar(u8, name, ',') orelse return error.Corrupt;
        const close = std.mem.indexOfScalar(u8, name, ')') orelse return error.Corrupt;
        const precision = std.fmt.parseInt(u8, std.mem.trim(u8, name[open + 1 .. comma], " "), 10) catch return error.Corrupt;
        const scale = std.fmt.parseInt(u8, std.mem.trim(u8, name[comma + 1 .. close], " "), 10) catch return error.Corrupt;
        return .{ .decimal = .{ .precision = precision, .scale = scale } };
    }
    _ = arena;
    return error.UnsupportedType;
}

pub fn resolve(arena: Allocator, prefix: []const u8, path: []const u8) Error![]const u8 {
    var rest = path;
    if (std.mem.startsWith(u8, rest, "file:")) {
        rest = rest[5..];
        while (std.mem.startsWith(u8, rest, "/")) rest = rest[1..];
        // Keep the last folders that sit under the table when the writer stored
        // an absolute path. The data and metadata folders are enough to open.
        if (std.mem.lastIndexOf(u8, rest, "/metadata/")) |at| {
            rest = rest[at + 1 ..];
        } else if (std.mem.lastIndexOf(u8, rest, "/data/")) |at| {
            rest = rest[at + 1 ..];
        } else if (std.fs.path.basename(rest).len > 0) {
            rest = std.fs.path.basename(rest);
        }
    }
    if (std.mem.startsWith(u8, rest, "s3://") or std.mem.startsWith(u8, rest, "s3a://")) {
        const skip: usize = if (std.mem.startsWith(u8, rest, "s3a://")) 6 else 5;
        const after = rest[skip..];
        const slash = std.mem.indexOfScalar(u8, after, '/') orelse return error.Corrupt;
        rest = after[slash + 1 ..];
        if (prefix.len > 0 and std.mem.startsWith(u8, rest, prefix)) {
            rest = rest[prefix.len..];
            if (std.mem.startsWith(u8, rest, "/")) rest = rest[1..];
        }
    }
    if (prefix.len == 0) return arena.dupe(u8, rest);
    if (std.mem.startsWith(u8, rest, prefix)) return arena.dupe(u8, rest);
    return join(arena, prefix, rest);
}

pub fn join(arena: Allocator, prefix: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0) return arena.dupe(u8, name);
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ prefix, name });
}

fn exists(store: storage.Storage, key: []const u8) bool {
    const object = store.open(key) catch return false;
    object.close();
    return true;
}

fn readAll(arena: Allocator, store: storage.Storage, key: []const u8, limit: usize) Error![]u8 {
    const object = store.open(key) catch |err| switch (err) {
        error.NotFound => return error.MissingFile,
        else => |e| return e,
    };
    defer object.close();
    if (object.size > limit) return error.TooLong;
    const bytes = try arena.alloc(u8, @intCast(object.size));
    if (bytes.len > 0) try object.read(&.{.{ .offset = 0, .buffer = bytes }});
    return bytes;
}

pub fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    return if (value == .string) value.string else null;
}

pub fn intField(object: std.json.ObjectMap, name: []const u8) ?i64 {
    const value = object.get(name) orelse return null;
    return switch (value) {
        .integer => |n| n,
        else => null,
    };
}
