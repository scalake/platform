//! Creates Iceberg tables and appends Parquet data files.

const std = @import("std");
const columnar = @import("columnar");
const parquet = @import("parquet");
const storage = @import("storage");
const types = @import("types");
const avro = @import("avro.zig");
const avro_write = @import("avro_write.zig");
const table_mod = @import("table.zig");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;

pub const Error = error{
    Exists,
    NotIceberg,
    UnsupportedType,
    UnsupportedPartition,
    SchemaMismatch,
    /// Somebody else changed the table in the meantime
    Changed,
    NoColumn,
    ColumnExists,
    /// Something of the table is made of the column, or there is no other
    ColumnUsed,
    InvalidRetainCount,
    UnsupportedRefs,
} || table_mod.Error || parquet.writer.Error || avro_write.Error || std.Io.Writer.Error;

const manifest_list_schema =
    \\{"type":"record","name":"manifest_file","fields":[{"name":"manifest_path","type":{"type":"string"},"field-id":500},{"name":"manifest_length","type":{"type":"long"},"field-id":501},{"name":"partition_spec_id","type":{"type":"int"},"field-id":502},{"name":"added_snapshot_id","type":{"type":"long"},"field-id":503},{"name":"added_files_count","type":{"type":"int"},"field-id":504},{"name":"existing_files_count","type":{"type":"int"},"field-id":505},{"name":"deleted_files_count","type":{"type":"int"},"field-id":506},{"name":"added_rows_count","type":{"type":"long"},"field-id":512},{"name":"existing_rows_count","type":{"type":"long"},"field-id":513},{"name":"deleted_rows_count","type":{"type":"long"},"field-id":514},{"name":"partitions","type":["null",{"type":"array","element-id":508,"items":{"type":"record","name":"r508","fields":[{"name":"contains_null","type":{"type":"boolean"},"field-id":509},{"name":"contains_nan","type":["null",{"type":"boolean"}],"field-id":518},{"name":"lower_bound","type":["null",{"type":"bytes"}],"field-id":510},{"name":"upper_bound","type":["null",{"type":"bytes"}],"field-id":511}]}}],"field-id":507},{"name":"content","type":{"type":"int"},"field-id":517},{"name":"sequence_number","type":{"type":"long"},"field-id":515},{"name":"min_sequence_number","type":{"type":"long"},"field-id":516}]}
;

const manifest_schema =
    \\{"type":"record","name":"manifest_entry","fields":[{"name":"status","type":{"type":"int"},"field-id":0},{"name":"snapshot_id","type":["null",{"type":"long"}],"field-id":1},{"name":"sequence_number","type":["null",{"type":"long"}],"field-id":3},{"name":"file_sequence_number","type":["null",{"type":"long"}],"field-id":4},{"name":"data_file","type":{"type":"record","name":"r2","fields":[{"name":"file_path","type":{"type":"string"},"field-id":100},{"name":"file_format","type":{"type":"string"},"field-id":101},{"name":"partition","type":{"type":"record","name":"r102","fields":[]},"field-id":102},{"name":"record_count","type":{"type":"long"},"field-id":103},{"name":"file_size_in_bytes","type":{"type":"long"},"field-id":104},{"name":"column_sizes","type":["null",{"type":"array","logicalType":"map","items":{"type":"record","name":"k117_v118","fields":[{"name":"key","type":{"type":"int"},"field-id":117},{"name":"value","type":{"type":"long"},"field-id":118}]}}],"field-id":108},{"name":"value_counts","type":["null",{"type":"array","logicalType":"map","items":{"type":"record","name":"k119_v120","fields":[{"name":"key","type":{"type":"int"},"field-id":119},{"name":"value","type":{"type":"long"},"field-id":120}]}}],"field-id":109},{"name":"null_value_counts","type":["null",{"type":"array","logicalType":"map","items":{"type":"record","name":"k121_v122","fields":[{"name":"key","type":{"type":"int"},"field-id":121},{"name":"value","type":{"type":"long"},"field-id":122}]}}],"field-id":110},{"name":"nan_value_counts","type":["null",{"type":"array","logicalType":"map","items":{"type":"record","name":"k138_v139","fields":[{"name":"key","type":{"type":"int"},"field-id":138},{"name":"value","type":{"type":"long"},"field-id":139}]}}],"field-id":137},{"name":"lower_bounds","type":["null",{"type":"array","logicalType":"map","items":{"type":"record","name":"k126_v127","fields":[{"name":"key","type":{"type":"int"},"field-id":126},{"name":"value","type":{"type":"bytes"},"field-id":127}]}}],"field-id":125},{"name":"upper_bounds","type":["null",{"type":"array","logicalType":"map","items":{"type":"record","name":"k129_v130","fields":[{"name":"key","type":{"type":"int"},"field-id":129},{"name":"value","type":{"type":"bytes"},"field-id":130}]}}],"field-id":128},{"name":"split_offsets","type":["null",{"type":"array","element-id":133,"items":{"type":"long"}}],"field-id":132},{"name":"equality_ids","type":["null",{"type":"array","element-id":136,"items":{"type":"int"}}],"field-id":135},{"name":"sort_order_id","type":["null",{"type":"int"}],"field-id":140},{"name":"content","type":{"type":"int"},"field-id":134},{"name":"referenced_data_file","type":["null",{"type":"string"}],"field-id":143}]},"field-id":2}]}
;

pub fn create(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, columns: []const DataType.Field, now_ms: i64) Error!void {
    if (table_mod.Table.open(gpa, store, prefix)) |opened| {
        var table = opened;
        table.deinit();
        return error.Exists;
    } else |err| switch (err) {
        error.NotIceberg, error.MissingFile => {},
        else => |e| return e,
    }
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fields: std.json.Array = .init(arena);
    for (columns, 1..) |column, id| try fields.append(try fieldValue(arena, column, @intCast(id)));
    var uuid: [16]u8 = undefined;
    io.random(&uuid);
    try writeMetadata(gpa, io, store, prefix, location, .{
        .schemas = &.{try schemaValue(arena, .empty, fields, 0)},
        .schema_id = 0,
        .last_id = @intCast(columns.len),
        .uuid = &uuid,
        .snapshot_id = null,
        .parent_id = null,
        .sequence = 0,
        .now_ms = now_ms,
        .manifest_list = null,
        .added_files = 0,
        .added_rows = 0,
        .total_files = 0,
        .total_rows = 0,
        .previous = &.{},
        .previous_json = &.{},
        .operation = "append",
        .deleted_files = 0,
    });
}

pub fn append(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, batches: []const *columnar.Batch, now_ms: i64) Error!void {
    return commit(gpa, io, store, prefix, location, batches, now_ms, true);
}

pub fn replace(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, batches: []const *columnar.Batch, now_ms: i64) Error!void {
    return commit(gpa, io, store, prefix, location, batches, now_ms, false);
}

fn commit(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, batches: []const *columnar.Batch, now_ms: i64, keep_old: bool) Error!void {
    var table = try table_mod.Table.open(gpa, store, prefix);
    defer table.deinit();
    if (keep_old and batches.len == 0) return;
    for (batches) |batch| {
        if (batch.fields.len != table.columns.len) return error.SchemaMismatch;
    }

    var rows: u64 = 0;
    for (batches) |batch| rows += batch.length;

    var files: std.ArrayList([]const u8) = .empty;
    defer files.deinit(gpa);
    if (keep_old) for (table.files) |file| try files.append(gpa, file);

    var data_key: ?[]u8 = null;
    defer if (data_key) |key| gpa.free(key);
    if (rows > 0) {
        var parquet_bytes: std.Io.Writer.Allocating = .init(gpa);
        defer parquet_bytes.deinit();
        const fields = try gpa.alloc(columnar.Field, table.columns.len);
        defer gpa.free(fields);
        for (fields, table.columns) |*field, column| field.* = .{ .name = column.name, .type = column.type, .nullable = column.nullable };
        var writer = try parquet.Writer.init(gpa, &parquet_bytes.writer, fields, .{ .field_ids = table.ids });
        defer writer.deinit();
        for (batches) |batch| {
            const renamed = try columnar.Batch.create(gpa);
            defer renamed.release();
            renamed.finish(fields, batch.columns, batch.length) catch return error.SchemaMismatch;
            try writer.write(renamed);
        }
        try writer.finish();
        try parquet_bytes.writer.flush();

        var uuid: [16]u8 = undefined;
        io.random(&uuid);
        const data_name = try std.fmt.allocPrint(gpa, "data/{x}.parquet", .{&uuid});
        defer gpa.free(data_name);
        data_key = try join(gpa, prefix, data_name);
        _ = try store.put(data_key.?, parquet_bytes.written(), .always);
        try files.append(gpa, data_key.?);
    }

    const snapshot_id = randomId(io);
    const seq = table.sequence + 1;
    var total_rows: u64 = rows;
    var uuid: [16]u8 = undefined;
    io.random(&uuid);

    var schema_buffer: [20]u8 = undefined;
    const schema_id = std.fmt.bufPrint(&schema_buffer, "{d}", .{table.schema_id}) catch unreachable;
    var manifest_writer = try avro_write.Writer.initMeta(gpa, manifest_schema, &.{
        .{ "schema-id", schema_id },
        .{ "partition-spec", "[]" },
        .{ "partition-spec-id", "0" },
        .{ "format-version", "2" },
        .{ "content", "data" },
    });
    defer manifest_writer.deinit();
    for (files.items, 0..) |file_key, i| {
        const object = try store.open(file_key);
        defer object.close();
        var count: i64 = if (data_key != null and i + 1 == files.items.len) @intCast(rows) else 0;
        if (data_key == null or i + 1 != files.items.len) {
            var parquet_file = parquet.File.open(gpa, object) catch return error.SchemaMismatch;
            count = @intCast(parquet_file.rows);
            parquet_file.deinit();
            if (keep_old) total_rows += @intCast(count);
        }
        manifest_writer.startRecord();
        try manifest_writer.writeInt(1);
        try manifest_writer.writeOptionalLong(snapshot_id);
        try manifest_writer.writeOptionalLong(seq);
        try manifest_writer.writeOptionalLong(seq);
        const data_uri = try uri(gpa, location, file_key);
        defer gpa.free(data_uri);
        try manifest_writer.writeStringValue(data_uri);
        try manifest_writer.writeStringValue("PARQUET");
        // empty partition record writes nothing
        try manifest_writer.writeLongValue(count);
        try manifest_writer.writeLongValue(@intCast(object.size));
        try manifest_writer.writeOptionalLong(null); // column_sizes
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeOptionalLong(null);
        try manifest_writer.writeInt(0);
        try manifest_writer.writeOptionalString(null);
        try manifest_writer.endRecord();
    }
    const manifest_bytes = try manifest_writer.finish();
    defer gpa.free(manifest_bytes);
    const manifest_name = try std.fmt.allocPrint(gpa, "metadata/{x}-m0.avro", .{&uuid});
    defer gpa.free(manifest_name);
    const manifest_key = try join(gpa, prefix, manifest_name);
    defer gpa.free(manifest_key);
    _ = try store.put(manifest_key, manifest_bytes, .always);

    var list_writer = try avro_write.Writer.initMeta(gpa, manifest_list_schema, &.{
        .{ "format-version", "2" },
    });
    defer list_writer.deinit();
    list_writer.startRecord();
    const manifest_uri = try uri(gpa, location, manifest_key);
    defer gpa.free(manifest_uri);
    try list_writer.writeStringValue(manifest_uri);
    try list_writer.writeLongValue(@intCast(manifest_bytes.len));
    try list_writer.writeInt(0);
    try list_writer.writeLongValue(snapshot_id);
    try list_writer.writeInt(@intCast(files.items.len));
    try list_writer.writeInt(0);
    try list_writer.writeInt(0);
    try list_writer.writeLongValue(@intCast(rows));
    try list_writer.writeLongValue(0);
    try list_writer.writeLongValue(0);
    try list_writer.writeOptionalLong(null); // partitions
    try list_writer.writeInt(0);
    try list_writer.writeLongValue(seq);
    try list_writer.writeLongValue(seq);
    try list_writer.endRecord();
    const list_bytes = try list_writer.finish();
    defer gpa.free(list_bytes);
    const list_name = try std.fmt.allocPrint(gpa, "metadata/snap-{d}-{x}.avro", .{ snapshot_id, &uuid });
    defer gpa.free(list_name);
    const list_key = try join(gpa, prefix, list_name);
    defer gpa.free(list_key);
    _ = try store.put(list_key, list_bytes, .always);
    const list_uri = try uri(gpa, location, list_key);
    defer gpa.free(list_uri);

    var table_uuid: [16]u8 = undefined;
    if (!parseUuid(table.uuid, &table_uuid)) io.random(&table_uuid);
    try writeMetadata(gpa, io, store, prefix, location, .{
        .schemas = table.schemas,
        .schema_id = table.schema_id,
        .last_id = table.last_id,
        .uuid = &table_uuid,
        .snapshot_id = snapshot_id,
        .parent_id = if (table.snapshot_id < 0) null else table.snapshot_id,
        .sequence = seq,
        .now_ms = now_ms,
        .manifest_list = list_uri,
        .added_files = if (data_key != null) 1 else 0,
        .added_rows = rows,
        .total_files = files.items.len,
        .total_rows = total_rows,
        .previous = table.snapshots,
        .previous_json = table.snapshot_values,
        .operation = if (keep_old) "append" else "overwrite",
        .deleted_files = if (keep_old) 0 else table.files.len,
    });
}

pub const CompactOptions = struct {
    target_file_bytes: u64 = 128 * 1024 * 1024,
};

pub const CompactResult = struct {
    compacted: bool,
    files_before: usize,
    files_after: usize,
    files_rewritten: usize,
    files_created: usize,
    snapshot_id: ?i64 = null,
};

const LiveEntry = struct {
    key: []const u8,
    file_path: []const u8,
    snapshot_id: ?i64,
    sequence_number: ?i64,
    file_sequence_number: ?i64,
    record_count: i64,
    size: u64,
};

const NewEntry = struct {
    key: []const u8,
    rows: u64,
    size: u64,
};

pub fn compact(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, options: CompactOptions, now_ms: i64) Error!CompactResult {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const opened = try table_mod.openRoot(arena, store, prefix) orelse return error.NotIceberg;
    var root = opened.object;
    if (table_mod.isView(root)) return error.IsView;
    const format_version = table_mod.intField(root, "format-version") orelse return error.Corrupt;
    if (format_version < 1) return error.Corrupt;
    if (format_version != 2) return error.UnsupportedVersion;
    if (isPartitioned(root)) return error.UnsupportedPartition;

    const schemas = try table_mod.schemasOf(arena, root);
    const schema_id = table_mod.intField(root, "current-schema-id") orelse 0;
    const columns, const ids = try table_mod.readSchema(arena, schemas, schema_id);

    const current_snapshot_id = table_mod.intField(root, "current-snapshot-id") orelse -1;
    if (current_snapshot_id < 0) {
        return .{ .compacted = false, .files_before = 0, .files_after = 0, .files_rewritten = 0, .files_created = 0, .snapshot_id = null };
    }
    const last_sequence = table_mod.intField(root, "last-sequence-number") orelse 0;
    const snapshots_val = root.get("snapshots") orelse return error.Corrupt;
    if (snapshots_val != .array) return error.Corrupt;

    var manifest_list_path: ?[]const u8 = null;
    for (snapshots_val.array.items) |item| {
        if (item != .object) return error.Corrupt;
        const id = table_mod.intField(item.object, "snapshot-id") orelse return error.Corrupt;
        if (id == current_snapshot_id) {
            manifest_list_path = table_mod.stringField(item.object, "manifest-list") orelse return error.Corrupt;
            break;
        }
    }
    const list_key = try table_mod.resolve(arena, prefix, manifest_list_path orelse return error.Corrupt);
    const live = try readLiveEntries(arena, store, prefix, list_key);
    if (live.len < 2) {
        return .{ .compacted = false, .files_before = live.len, .files_after = live.len, .files_rewritten = 0, .files_created = 0, .snapshot_id = null };
    }

    var small: std.ArrayList(usize) = .empty;
    var kept_flags = try arena.alloc(bool, live.len);
    @memset(kept_flags, false);

    for (live, 0..) |entry, i| {
        if (entry.size < options.target_file_bytes) {
            try small.append(arena, i);
        } else {
            kept_flags[i] = true;
        }
    }
    if (small.items.len < 2) {
        return .{ .compacted = false, .files_before = live.len, .files_after = live.len, .files_rewritten = 0, .files_created = 0, .snapshot_id = null };
    }

    // First-fit decreasing bin-packing on small files
    std.mem.sort(usize, small.items, live, struct {
        fn lessThan(entries: []const LiveEntry, a: usize, b: usize) bool {
            if (entries[a].size != entries[b].size) return entries[a].size > entries[b].size;
            return a < b;
        }
    }.lessThan);

    const Bin = struct {
        files: std.ArrayList(usize) = .empty,
        bytes: u64 = 0,
    };
    var bins: std.ArrayList(Bin) = .empty;
    for (small.items) |idx| {
        const size = live[idx].size;
        const target = for (bins.items) |*bin| {
            if (bin.bytes + size <= options.target_file_bytes) break bin;
        } else null;
        if (target) |bin| {
            try bin.files.append(arena, idx);
            bin.bytes += size;
        } else {
            var bin: Bin = .{ .bytes = size };
            try bin.files.append(arena, idx);
            try bins.append(arena, bin);
        }
    }

    var has_compact_bin = false;
    for (bins.items) |bin| {
        if (bin.files.items.len >= 2) {
            has_compact_bin = true;
        } else if (bin.files.items.len == 1) {
            kept_flags[bin.files.items[0]] = true;
        }
    }
    if (!has_compact_bin) {
        return .{ .compacted = false, .files_before = live.len, .files_after = live.len, .files_rewritten = 0, .files_created = 0, .snapshot_id = null };
    }

    var created_keys: std.ArrayList([]const u8) = .empty;
    var cleanup_on_err = true;
    errdefer if (cleanup_on_err) {
        for (created_keys.items) |key| store.delete(key) catch {};
    };

    const fields = try arena.alloc(columnar.Field, columns.len);
    for (fields, columns) |*field, col| field.* = .{ .name = col.name, .type = col.type, .nullable = col.nullable };

    var new_entries: std.ArrayList(NewEntry) = .empty;
    var files_rewritten: usize = 0;
    var deleted_rows: u64 = 0;
    var added_rows: u64 = 0;

    for (bins.items) |bin| {
        if (bin.files.items.len < 2) continue;
        files_rewritten += bin.files.items.len;
        const created = try rewriteBin(gpa, arena, io, store, prefix, columns, ids, fields, live, bin.files.items, &deleted_rows);
        if (created) |entry| {
            try created_keys.append(arena, entry.key);
            try new_entries.append(arena, entry);
            added_rows += entry.rows;
        }
    }

    var kept_entries: std.ArrayList(LiveEntry) = .empty;
    var kept_rows: u64 = 0;
    for (live, kept_flags) |entry, is_kept| {
        if (is_kept) {
            try kept_entries.append(arena, entry);
            kept_rows += std.math.cast(u64, entry.record_count) orelse return error.Corrupt;
        }
    }

    const snapshot_id = randomId(io);
    const seq = last_sequence + 1;
    var uuid: [16]u8 = undefined;
    io.random(&uuid);

    var schema_buffer: [20]u8 = undefined;
    const schema_id_str = std.fmt.bufPrint(&schema_buffer, "{d}", .{schema_id}) catch unreachable;
    var manifest_writer = try avro_write.Writer.initMeta(gpa, manifest_schema, &.{
        .{ "schema-id", schema_id_str },
        .{ "partition-spec", "[]" },
        .{ "partition-spec-id", "0" },
        .{ "format-version", "2" },
        .{ "content", "data" },
    });
    defer manifest_writer.deinit();

    for (new_entries.items) |entry| {
        const data_uri = try uri(arena, location, entry.key);
        try writeManifestEntry(&manifest_writer, 1, snapshot_id, seq, seq, data_uri, @intCast(entry.rows), @intCast(entry.size));
    }
    for (kept_entries.items) |entry| {
        try writeManifestEntry(
            &manifest_writer,
            0,
            entry.snapshot_id orelse current_snapshot_id,
            entry.sequence_number orelse last_sequence,
            entry.file_sequence_number orelse last_sequence,
            entry.file_path,
            entry.record_count,
            @intCast(entry.size),
        );
    }
    const manifest_bytes = try manifest_writer.finish();
    defer gpa.free(manifest_bytes);
    const manifest_key = try join(arena, prefix, try std.fmt.allocPrint(arena, "metadata/{x}-m0.avro", .{&uuid}));
    _ = try store.put(manifest_key, manifest_bytes, .if_absent);
    try created_keys.append(arena, manifest_key);

    var list_writer = try avro_write.Writer.initMeta(gpa, manifest_list_schema, &.{
        .{ "format-version", "2" },
    });
    defer list_writer.deinit();
    list_writer.startRecord();
    try list_writer.writeStringValue(try uri(arena, location, manifest_key));
    try list_writer.writeLongValue(@intCast(manifest_bytes.len));
    try list_writer.writeInt(0);
    try list_writer.writeLongValue(snapshot_id);
    try list_writer.writeInt(@intCast(new_entries.items.len));
    try list_writer.writeInt(@intCast(kept_entries.items.len));
    try list_writer.writeInt(0);
    try list_writer.writeLongValue(@intCast(added_rows));
    try list_writer.writeLongValue(@intCast(kept_rows));
    try list_writer.writeLongValue(0);
    try list_writer.writeOptionalLong(null);
    try list_writer.writeInt(0);
    try list_writer.writeLongValue(seq);
    try list_writer.writeLongValue(seq);
    try list_writer.endRecord();
    const list_bytes = try list_writer.finish();
    defer gpa.free(list_bytes);
    const new_list_key = try join(arena, prefix, try std.fmt.allocPrint(arena, "metadata/snap-{d}-{x}.avro", .{ snapshot_id, &uuid }));
    _ = try store.put(new_list_key, list_bytes, .if_absent);
    try created_keys.append(arena, new_list_key);

    const total_files = new_entries.items.len + kept_entries.items.len;
    const total_rows = added_rows + kept_rows;

    var summary: std.json.ObjectMap = .empty;
    try summary.put(arena, "operation", .{ .string = "replace" });
    try summary.put(arena, "added-data-files", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{new_entries.items.len}) });
    try summary.put(arena, "added-records", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{added_rows}) });
    try summary.put(arena, "deleted-data-files", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{files_rewritten}) });
    try summary.put(arena, "deleted-records", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{deleted_rows}) });
    try summary.put(arena, "total-data-files", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{total_files}) });
    try summary.put(arena, "total-records", .{ .string = try std.fmt.allocPrint(arena, "{d}", .{total_rows}) });

    var snap_obj: std.json.ObjectMap = .empty;
    try snap_obj.put(arena, "snapshot-id", .{ .integer = snapshot_id });
    try snap_obj.put(arena, "parent-snapshot-id", .{ .integer = current_snapshot_id });
    try snap_obj.put(arena, "timestamp-ms", .{ .integer = now_ms });
    try snap_obj.put(arena, "summary", .{ .object = summary });
    try snap_obj.put(arena, "sequence-number", .{ .integer = seq });
    try snap_obj.put(arena, "manifest-list", .{ .string = try uri(arena, location, new_list_key) });
    try snap_obj.put(arena, "schema-id", .{ .integer = schema_id });

    var new_snapshots = try snapshots_val.array.clone();
    try new_snapshots.append(.{ .object = snap_obj });

    var new_log: std.json.Array = if (root.get("snapshot-log")) |log| blk: {
        if (log != .array) return error.Corrupt;
        break :blk try log.array.clone();
    } else .init(arena);
    var log_entry: std.json.ObjectMap = .empty;
    try log_entry.put(arena, "snapshot-id", .{ .integer = snapshot_id });
    try log_entry.put(arena, "timestamp-ms", .{ .integer = now_ms });
    try new_log.append(.{ .object = log_entry });

    try root.put(arena, "last-sequence-number", .{ .integer = seq });
    try root.put(arena, "last-updated-ms", .{ .integer = @max(now_ms, table_mod.intField(root, "last-updated-ms") orelse 0) });
    try root.put(arena, "current-snapshot-id", .{ .integer = snapshot_id });
    try root.put(arena, "snapshots", .{ .array = new_snapshots });
    try root.put(arena, "snapshot-log", .{ .array = new_log });

    const meta_bytes = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = root }, .{});
    publish(arena, io, store, prefix, meta_bytes, opened.hint) catch |err| {
        if (err == error.OutcomeUnknown) cleanup_on_err = false;
        return err;
    };

    return .{
        .compacted = true,
        .files_before = live.len,
        .files_after = total_files,
        .files_rewritten = files_rewritten,
        .files_created = new_entries.items.len,
        .snapshot_id = snapshot_id,
    };
}

fn writeManifestEntry(
    w: *avro_write.Writer,
    status: i32,
    snapshot_id: ?i64,
    sequence_number: ?i64,
    file_sequence_number: ?i64,
    file_path: []const u8,
    record_count: i64,
    file_size_in_bytes: i64,
) Error!void {
    w.startRecord();
    try w.writeInt(status);
    try w.writeOptionalLong(snapshot_id);
    try w.writeOptionalLong(sequence_number);
    try w.writeOptionalLong(file_sequence_number);
    try w.writeStringValue(file_path);
    try w.writeStringValue("PARQUET");
    // empty partition record writes nothing
    try w.writeLongValue(record_count);
    try w.writeLongValue(file_size_in_bytes);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeOptionalLong(null);
    try w.writeInt(0);
    try w.writeOptionalString(null);
    try w.endRecord();
}

fn isPartitioned(root: std.json.ObjectMap) bool {
    if (root.get("partition-specs")) |specs| {
        if (specs == .array) for (specs.array.items) |spec| {
            if (spec != .object) continue;
            if (spec.object.get("fields")) |fields| {
                if (fields == .array and fields.array.items.len > 0) return true;
            }
        };
    }
    if (root.get("partition-spec")) |spec| {
        if (spec == .array and spec.array.items.len > 0) return true;
    }
    return false;
}

fn readLiveEntries(arena: Allocator, store: storage.Storage, prefix: []const u8, list_key: []const u8) Error![]const LiveEntry {
    const list_bytes = try readAllLimit(arena, store, list_key, 16 * 1024 * 1024);
    var list = try avro.File.open(arena, list_bytes);
    defer list.deinit();
    var out: std.ArrayList(LiveEntry) = .empty;
    var manifests: usize = 0;
    while (try list.next()) |record| {
        manifests += 1;
        if (manifests > 10_000) return error.TooLong;
        if (record.field("content")) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
        if (record.field("partition_spec_id")) |p| if (p.asLong()) |n| if (n != 0) return error.UnsupportedPartition;
        const path = (record.field("manifest_path") orelse return error.Corrupt).asString() orelse return error.Corrupt;
        const manifest_key = try table_mod.resolve(arena, prefix, path);
        const manifest_bytes = try readAllLimit(arena, store, manifest_key, 16 * 1024 * 1024);
        var manifest = try avro.File.open(arena, manifest_bytes);
        defer manifest.deinit();
        var entries: usize = 0;
        while (try manifest.next()) |entry| {
            entries += 1;
            if (entries > 10_000) return error.TooLong;
            const code = (entry.field("status") orelse return error.Corrupt).asLong() orelse return error.Corrupt;
            if (code == 2) continue;
            if (code != 0 and code != 1) return error.Corrupt;
            var data = entry.field("data_file") orelse return error.Corrupt;
            if (data == .@"union") data = data.@"union".value.*;
            if (data.field("content")) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
            const format_name = (data.field("file_format") orelse return error.Corrupt).asString() orelse return error.Corrupt;
            if (!std.ascii.eqlIgnoreCase(format_name, "parquet")) return error.UnsupportedFormat;
            const file_path = (data.field("file_path") orelse return error.Corrupt).asString() orelse return error.Corrupt;
            const key = try table_mod.resolve(arena, prefix, file_path);
            const obj = store.open(key) catch |err| return switch (err) {
                error.NotFound => error.MissingFile,
                else => |e| e,
            };
            const size = obj.size;
            obj.close();
            const rec_count = if (data.field("record_count")) |rc| rc.asLong() orelse 0 else 0;
            try out.append(arena, .{
                .key = key,
                .file_path = try arena.dupe(u8, file_path),
                .snapshot_id = if (entry.field("snapshot_id")) |v| v.asLong() else null,
                .sequence_number = if (entry.field("sequence_number")) |v| v.asLong() else null,
                .file_sequence_number = if (entry.field("file_sequence_number")) |v| v.asLong() else null,
                .record_count = rec_count,
                .size = size,
            });
            if (out.items.len > 10_000) return error.TooLong;
        }
    }
    return out.toOwnedSlice(arena);
}

fn readAllLimit(arena: Allocator, store: storage.Storage, key: []const u8, limit: usize) Error![]u8 {
    const object = store.open(key) catch |err| return switch (err) {
        error.NotFound => error.MissingFile,
        else => |e| e,
    };
    defer object.close();
    if (object.size > limit) return error.TooLong;
    const bytes = try arena.alloc(u8, @intCast(object.size));
    if (bytes.len > 0) try object.read(&.{.{ .offset = 0, .buffer = bytes }});
    return bytes;
}

fn rewriteBin(
    gpa: Allocator,
    arena: Allocator,
    io: std.Io,
    store: storage.Storage,
    prefix: []const u8,
    columns: []const DataType.Field,
    ids: []const i32,
    fields: []const columnar.Field,
    live: []const LiveEntry,
    indices: []const usize,
    deleted_rows: *u64,
) Error!?NewEntry {
    var parquet_bytes: std.Io.Writer.Allocating = .init(gpa);
    defer parquet_bytes.deinit();
    var writer: ?parquet.Writer = null;
    defer if (writer) |*w| w.deinit();

    var bin_rows: u64 = 0;
    const map = try arena.alloc(?usize, columns.len);
    var read_cols: std.ArrayList(usize) = .empty;
    defer read_cols.deinit(gpa);

    for (indices) |idx| {
        const entry = live[idx];
        const obj = store.open(entry.key) catch |err| return switch (err) {
            error.NotFound => error.MissingFile,
            else => |e| e,
        };
        defer obj.close();
        var pf = parquet.File.open(gpa, obj) catch return error.SchemaMismatch;
        defer pf.deinit();

        const has_ids = for (pf.columns) |col| {
            if (col.id != null) break true;
        } else false;

        read_cols.clearRetainingCapacity();
        for (columns, ids, 0..) |wanted, id, pos| {
            const at = for (pf.columns, 0..) |col, c_i| {
                if (if (has_ids) col.id == id else std.mem.eql(u8, col.name, wanted.name)) break c_i;
            } else {
                if (!has_ids or !wanted.nullable) return error.SchemaMismatch;
                map[pos] = null;
                continue;
            };
            const node = pf.columns[at].node catch return error.SchemaMismatch;
            if (!node.type.eql(wanted.type) or (node.nullable and !wanted.nullable)) return error.SchemaMismatch;
            map[pos] = read_cols.items.len;
            try read_cols.append(gpa, at);
        }

        for (0..pf.row_groups.len) |group_idx| {
            var rg = pf.rowGroup(gpa, group_idx, .{ .columns = read_cols.items }) catch return error.SchemaMismatch;
            defer rg.deinit();
            while (rg.next(65536) catch return error.SchemaMismatch) |batch| {
                defer batch.release();
                if (batch.length == 0) continue;
                if (writer == null) {
                    writer = try parquet.Writer.init(gpa, &parquet_bytes.writer, fields, .{ .field_ids = ids });
                }
                const out_batch = try columnar.Batch.create(gpa);
                defer out_batch.release();
                const ba = out_batch.allocator();
                const out_cols = try ba.alloc(columnar.Array, columns.len);
                for (columns, map, 0..) |wanted, src_idx, pos| {
                    out_cols[pos] = if (src_idx) |i| batch.columns[i] else try nullArray(ba, wanted.type, batch.length);
                }
                out_batch.finish(fields, out_cols, batch.length) catch return error.SchemaMismatch;
                try writer.?.write(out_batch);
                bin_rows += batch.length;
                deleted_rows.* += batch.length;
            }
        }
    }

    if (bin_rows == 0) return null;
    try writer.?.finish();
    writer.?.deinit();
    writer = null;
    try parquet_bytes.writer.flush();

    var uuid: [16]u8 = undefined;
    io.random(&uuid);
    const data_key = try join(arena, prefix, try std.fmt.allocPrint(arena, "data/{x}.parquet", .{&uuid}));
    _ = try store.put(data_key, parquet_bytes.written(), .if_absent);
    return .{ .key = data_key, .rows = bin_rows, .size = parquet_bytes.written().len };
}

fn nullArray(arena: Allocator, dt: DataType, len: usize) Error!columnar.Array {
    switch (dt) {
        .list, .@"struct", .map => return error.UnsupportedType,
        .decimal => |d| {
            var b = columnar.Builder(.decimal).initDecimal(arena, d);
            try b.reserve(len);
            for (0..len) |_| try b.appendNull();
            return b.finish();
        },
        inline else => |_, k| {
            var b = columnar.Builder(k).init(arena);
            try b.reserve(len);
            for (0..len) |_| try b.appendNull();
            return b.finish();
        },
    }
}

/// What can be done to the columns of a table. Its rows stay as they are.
pub const Change = union(enum) {
    /// Null in the rows that are there, so it has to be nullable
    add: DataType.Field,
    drop: []const u8,
    rename: struct { from: []const u8, to: []const u8 },
};

/// Gives the table a new schema and keeps the old ones for its old snapshots.
pub fn alter(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, change: Change, now_ms: i64) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const opened = try table_mod.openRoot(arena, store, prefix) orelse return error.NotIceberg;
    var root = opened.object;
    if (table_mod.isView(root)) return error.IsView;
    const version = table_mod.intField(root, "format-version") orelse return error.Corrupt;
    if (version < 1) return error.Corrupt;
    if (version > 2) return error.UnsupportedVersion;

    const schemas = try table_mod.schemasOf(arena, root);
    const old = try table_mod.findSchema(schemas, table_mod.intField(root, "current-schema-id") orelse 0);
    const old_fields = old.get("fields") orelse return error.Corrupt;
    if (old_fields != .array) return error.Corrupt;
    var schema_id: i64 = 0;
    for (schemas) |item| {
        if (item != .object) return error.Corrupt;
        schema_id = @max(schema_id, 1 + (table_mod.intField(item.object, "schema-id") orelse 0));
    }
    var last_id = table_mod.intField(root, "last-column-id") orelse 0;
    for (old_fields.array.items) |item| {
        if (item != .object) return error.Corrupt;
        last_id = @max(last_id, table_mod.intField(item.object, "id") orelse return error.Corrupt);
    }

    var fields = try old_fields.array.clone();
    switch (change) {
        .add => |field| {
            if (find(fields.items, field.name) != null) return error.ColumnExists;
            last_id = std.math.add(i64, last_id, 1) catch return error.Corrupt;
            try fields.append(try fieldValue(arena, field, last_id));
        },
        .drop => |name| {
            const at = find(fields.items, name) orelse return error.NoColumn;
            if (fields.items.len == 1 or isUsed(root, old, table_mod.intField(fields.items[at].object, "id").?)) return error.ColumnUsed;
            _ = fields.orderedRemove(at);
        },
        .rename => |names| {
            const at = find(fields.items, names.from) orelse return error.NoColumn;
            if (find(fields.items, names.to)) |other| if (other != at) return error.ColumnExists;
            var field = try fields.items[at].object.clone(arena);
            try field.put(arena, "name", .{ .string = names.to });
            fields.items[at] = .{ .object = field };
        },
    }

    const schema = try schemaValue(arena, old, fields, schema_id);
    var all: std.json.Array = .init(arena);
    try all.appendSlice(schemas);
    try all.append(schema);
    try root.put(arena, "schemas", .{ .array = all });
    try root.put(arena, "current-schema-id", .{ .integer = schema_id });
    // Format version 1 has the newest once more
    if (root.contains("schema")) try root.put(arena, "schema", schema);
    try root.put(arena, "last-column-id", .{ .integer = last_id });
    try root.put(arena, "last-updated-ms", .{ .integer = @max(now_ms, table_mod.intField(root, "last-updated-ms") orelse 0) });
    const bytes = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = root }, .{});
    try publish(arena, io, store, prefix, bytes, opened.hint);
}

pub const ExpireOptions = struct {
    older_than_ms: ?i64 = null,
    retain_last: usize = 1,
};

pub const ExpireResult = struct {
    snapshots_expired: usize = 0,
    snapshots_kept: usize = 0,
    data_files_deleted: usize = 0,
    manifests_deleted: usize = 0,
    manifest_lists_deleted: usize = 0,
};

/// Removes expired snapshots from table metadata and deletes unreferenced data and manifest files.
pub fn expireSnapshots(
    gpa: Allocator,
    io: std.Io,
    store: storage.Storage,
    prefix: []const u8,
    options: ExpireOptions,
    now_ms: i64,
) Error!ExpireResult {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const opened = try table_mod.openRoot(arena, store, prefix) orelse return error.NotIceberg;
    var root = opened.object;
    if (table_mod.isView(root)) return error.IsView;
    const format_version = table_mod.intField(root, "format-version") orelse return error.Corrupt;
    if (format_version < 1) return error.Corrupt;
    if (format_version != 2) return error.UnsupportedVersion;

    const current_snapshot_id = table_mod.intField(root, "current-snapshot-id") orelse -1;
    if (root.get("refs")) |refs| {
        if (refs != .object) return error.Corrupt;
        var it = refs.object.iterator();
        while (it.next()) |entry| {
            if (!std.mem.eql(u8, entry.key_ptr.*, "main")) return error.UnsupportedRefs;
            if (entry.value_ptr.* != .object) return error.Corrupt;
            if (table_mod.intField(entry.value_ptr.object, "snapshot-id")) |ref_snap| {
                if (ref_snap != current_snapshot_id) return error.UnsupportedRefs;
            }
        }
    }
    if (options.retain_last < 1) return error.InvalidRetainCount;

    const snapshots_val = root.get("snapshots") orelse return error.Corrupt;
    if (snapshots_val != .array) return error.Corrupt;
    const items = snapshots_val.array.items;
    if (current_snapshot_id < 0 or items.len == 0) return .{};

    const SnapInfo = struct {
        id: i64,
        parent_id: ?i64,
        timestamp_ms: i64,
        manifest_list: []const u8,
        keep: bool = false,
    };

    const snaps = try arena.alloc(SnapInfo, items.len);
    var by_id: std.AutoHashMapUnmanaged(i64, usize) = .empty;
    for (items, 0..) |item, i| {
        if (item != .object) return error.Corrupt;
        const id = table_mod.intField(item.object, "snapshot-id") orelse return error.Corrupt;
        const list_path = table_mod.stringField(item.object, "manifest-list") orelse return error.Corrupt;
        snaps[i] = .{
            .id = id,
            .parent_id = table_mod.intField(item.object, "parent-snapshot-id"),
            .timestamp_ms = table_mod.intField(item.object, "timestamp-ms") orelse 0,
            .manifest_list = list_path,
        };
        try by_id.put(arena, id, i);
    }

    const current_idx = by_id.get(current_snapshot_id) orelse return error.Corrupt;
    var kept_count: usize = 0;

    // Retain up to `retain_last` snapshots along the active lineage from current_snapshot_id.
    var walk: ?usize = current_idx;
    while (walk) |idx| {
        if (kept_count >= options.retain_last or snaps[idx].keep) break;
        snaps[idx].keep = true;
        kept_count += 1;
        walk = if (snaps[idx].parent_id) |pid| by_id.get(pid) else null;
    }

    // If lineage ended before `retain_last`, retain newest remaining snapshots by timestamp/order.
    const target_keep = @min(options.retain_last, snaps.len);
    while (kept_count < target_keep) {
        var best: ?usize = null;
        for (snaps, 0..) |s, i| {
            if (s.keep) continue;
            if (best == null or s.timestamp_ms >= snaps[best.?].timestamp_ms) best = i;
        }
        snaps[best.?].keep = true;
        kept_count += 1;
    }

    if (options.older_than_ms) |cutoff| {
        for (snaps) |*s| {
            if (!s.keep and s.timestamp_ms >= cutoff) {
                s.keep = true;
                kept_count += 1;
            }
        }
    }

    const expired_count = snaps.len - kept_count;
    if (expired_count == 0) return .{ .snapshots_expired = 0, .snapshots_kept = kept_count };

    var kept_lists: std.StringHashMapUnmanaged(void) = .empty;
    var kept_manifests: std.StringHashMapUnmanaged(void) = .empty;
    var kept_data_files: std.StringHashMapUnmanaged(void) = .empty;

    for (snaps) |s| {
        if (!s.keep) continue;
        const list_key = try table_mod.resolve(arena, prefix, s.manifest_list);
        try kept_lists.put(arena, list_key, {});
        const list_bytes = try readAllLimit(arena, store, list_key, 16 * 1024 * 1024);
        var list = try avro.File.open(arena, list_bytes);
        defer list.deinit();
        var manifests: usize = 0;
        while (try list.next()) |record| {
            manifests += 1;
            if (manifests > 10_000) return error.TooLong;
            if (record.field("content")) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
            const path = (record.field("manifest_path") orelse return error.Corrupt).asString() orelse return error.Corrupt;
            const manifest_key = try table_mod.resolve(arena, prefix, path);
            const gop = try kept_manifests.getOrPut(arena, manifest_key);
            if (gop.found_existing) continue;
            const manifest_bytes = try readAllLimit(arena, store, manifest_key, 16 * 1024 * 1024);
            var manifest = try avro.File.open(arena, manifest_bytes);
            defer manifest.deinit();
            var entries: usize = 0;
            while (try manifest.next()) |entry| {
                entries += 1;
                if (entries > 10_000) return error.TooLong;
                const code = (entry.field("status") orelse return error.Corrupt).asLong() orelse return error.Corrupt;
                if (code != 0 and code != 1 and code != 2) return error.Corrupt;
                var data = entry.field("data_file") orelse return error.Corrupt;
                if (data == .@"union") data = data.@"union".value.*;
                if (data.field("content")) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
                if (code == 2) continue;
                const file_path = (data.field("file_path") orelse return error.Corrupt).asString() orelse return error.Corrupt;
                const data_key = try table_mod.resolve(arena, prefix, file_path);
                try kept_data_files.put(arena, data_key, {});
            }
        }
    }

    var delete_lists: std.ArrayList([]const u8) = .empty;
    var seen_lists: std.StringHashMapUnmanaged(void) = .empty;
    var delete_manifests: std.ArrayList([]const u8) = .empty;
    var seen_manifests: std.StringHashMapUnmanaged(void) = .empty;
    var delete_data_files: std.ArrayList([]const u8) = .empty;
    var seen_data_files: std.StringHashMapUnmanaged(void) = .empty;

    for (snaps) |s| {
        if (s.keep) continue;
        const list_key = try table_mod.resolve(arena, prefix, s.manifest_list);
        if (!kept_lists.contains(list_key)) {
            const gop = try seen_lists.getOrPut(arena, list_key);
            if (!gop.found_existing) try delete_lists.append(arena, list_key);
        }
        const list_bytes = try readAllLimit(arena, store, list_key, 16 * 1024 * 1024);
        var list = try avro.File.open(arena, list_bytes);
        defer list.deinit();
        var manifests: usize = 0;
        while (try list.next()) |record| {
            manifests += 1;
            if (manifests > 10_000) return error.TooLong;
            if (record.field("content")) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
            const path = (record.field("manifest_path") orelse return error.Corrupt).asString() orelse return error.Corrupt;
            const manifest_key = try table_mod.resolve(arena, prefix, path);
            if (kept_manifests.contains(manifest_key)) continue;
            const mgop = try seen_manifests.getOrPut(arena, manifest_key);
            if (mgop.found_existing) continue;
            try delete_manifests.append(arena, manifest_key);
            const manifest_bytes = try readAllLimit(arena, store, manifest_key, 16 * 1024 * 1024);
            var manifest = try avro.File.open(arena, manifest_bytes);
            defer manifest.deinit();
            var entries: usize = 0;
            while (try manifest.next()) |entry| {
                entries += 1;
                if (entries > 10_000) return error.TooLong;
                const code = (entry.field("status") orelse return error.Corrupt).asLong() orelse return error.Corrupt;
                if (code != 0 and code != 1 and code != 2) return error.Corrupt;
                var data = entry.field("data_file") orelse return error.Corrupt;
                if (data == .@"union") data = data.@"union".value.*;
                if (data.field("content")) |c| if (c.asLong()) |n| if (n != 0) return error.UnsupportedDeletes;
                const file_path = (data.field("file_path") orelse return error.Corrupt).asString() orelse return error.Corrupt;
                const data_key = try table_mod.resolve(arena, prefix, file_path);
                if (!kept_data_files.contains(data_key)) {
                    const dgop = try seen_data_files.getOrPut(arena, data_key);
                    if (!dgop.found_existing) try delete_data_files.append(arena, data_key);
                }
            }
        }
    }

    var kept_ids: std.AutoHashMapUnmanaged(i64, void) = .empty;
    var new_snapshots: std.json.Array = .init(arena);
    for (items, snaps) |item, s| {
        if (!s.keep) continue;
        try kept_ids.put(arena, s.id, {});
        try new_snapshots.append(item);
    }

    if (root.get("snapshot-log")) |log_val| {
        if (log_val != .array) return error.Corrupt;
        var new_log: std.json.Array = .init(arena);
        for (log_val.array.items) |entry| {
            if (entry != .object) return error.Corrupt;
            const sid = table_mod.intField(entry.object, "snapshot-id") orelse return error.Corrupt;
            if (kept_ids.contains(sid)) try new_log.append(entry);
        }
        try root.put(arena, "snapshot-log", .{ .array = new_log });
    }

    try root.put(arena, "snapshots", .{ .array = new_snapshots });
    try root.put(arena, "last-updated-ms", .{ .integer = @max(now_ms, table_mod.intField(root, "last-updated-ms") orelse 0) });

    const meta_bytes = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = root }, .{});
    try publish(arena, io, store, prefix, meta_bytes, opened.hint);

    var data_deleted: usize = 0;
    for (delete_data_files.items) |key| {
        if (store.delete(key)) |_| {
            data_deleted += 1;
        } else |err| if (err != error.NotFound) return err;
    }
    var manifests_deleted: usize = 0;
    for (delete_manifests.items) |key| {
        if (store.delete(key)) |_| {
            manifests_deleted += 1;
        } else |err| if (err != error.NotFound) return err;
    }
    var lists_deleted: usize = 0;
    for (delete_lists.items) |key| {
        if (store.delete(key)) |_| {
            lists_deleted += 1;
        } else |err| if (err != error.NotFound) return err;
    }

    return .{
        .snapshots_expired = expired_count,
        .snapshots_kept = kept_count,
        .data_files_deleted = data_deleted,
        .manifests_deleted = manifests_deleted,
        .manifest_lists_deleted = lists_deleted,
    };
}

fn find(fields: []const std.json.Value, name: []const u8) ?usize {
    for (fields, 0..) |field, i| {
        if (std.ascii.eqlIgnoreCase(table_mod.stringField(field.object, "name") orelse continue, name)) return i;
    }
    return null;
}

/// Whether partitions, a sort order or the identity of the rows need the column
fn isUsed(root: std.json.ObjectMap, schema: std.json.ObjectMap, id: i64) bool {
    if (schema.get("identifier-field-ids")) |ids| if (ids == .array) for (ids.array.items) |item| {
        if (item == .integer and item.integer == id) return true;
    };
    for ([_][]const u8{ "partition-specs", "sort-orders" }) |name| {
        const list = root.get(name) orelse continue;
        if (list != .array) continue;
        for (list.array.items) |item| {
            if (item != .object) continue;
            if (usesSource(item.object.get("fields"), id)) return true;
        }
    }
    return usesSource(root.get("partition-spec"), id);
}

fn usesSource(fields: ?std.json.Value, id: i64) bool {
    const list = fields orelse return false;
    if (list != .array) return false;
    for (list.array.items) |item| {
        if (item == .object and table_mod.intField(item.object, "source-id") == id) return true;
    }
    return false;
}

/// What `old` has besides its fields stays.
fn schemaValue(arena: Allocator, old: std.json.ObjectMap, fields: std.json.Array, id: i64) Allocator.Error!std.json.Value {
    var schema = try old.clone(arena);
    try schema.put(arena, "type", .{ .string = "struct" });
    try schema.put(arena, "schema-id", .{ .integer = id });
    try schema.put(arena, "fields", .{ .array = fields });
    return .{ .object = schema };
}

fn fieldValue(arena: Allocator, column: DataType.Field, id: i64) Error!std.json.Value {
    var kind: std.Io.Writer.Allocating = .init(arena);
    try writeIcebergType(&kind.writer, column.type);
    var field: std.json.ObjectMap = .empty;
    try field.put(arena, "id", .{ .integer = id });
    try field.put(arena, "name", .{ .string = column.name });
    try field.put(arena, "required", .{ .bool = !column.nullable });
    try field.put(arena, "type", .{ .string = std.mem.trim(u8, kind.written(), "\"") });
    return .{ .object = field };
}

/// Makes `bytes` the newest metadata, unless the hint is not the one that was there
/// when the old metadata was read.
pub fn publish(arena: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, bytes: []const u8, hint: ?storage.ETag) (error{Changed} || storage.Error || Allocator.Error)!void {
    var file_id: [16]u8 = undefined;
    io.random(&file_id);
    const name = try std.fmt.allocPrint(arena, "{x}", .{&file_id});
    const key = try table_mod.join(arena, prefix, try std.fmt.allocPrint(arena, "metadata/{s}.metadata.json", .{name}));
    _ = try store.put(key, bytes, .if_absent);
    const condition: storage.storage.Condition = if (hint) |etag| .{ .if_match = etag } else .if_absent;
    _ = store.put(try table_mod.hintKey(arena, prefix), name, condition) catch |err| {
        // Nothing leads to the file yet, unless it is not known whether the hint does
        if (err != error.OutcomeUnknown) store.delete(key) catch {};
        return if (err == error.PreconditionFailed) error.Changed else err;
    };
}

const Meta = struct {
    schemas: []const std.json.Value,
    schema_id: i64,
    last_id: i32,
    uuid: *const [16]u8,
    snapshot_id: ?i64,
    parent_id: ?i64,
    sequence: i64,
    now_ms: i64,
    manifest_list: ?[]const u8,
    added_files: u64,
    added_rows: u64,
    total_files: usize,
    total_rows: u64,
    previous: []const table_mod.Snapshot,
    previous_json: []const std.json.Value,
    operation: []const u8,
    deleted_files: usize,
};

fn writeMetadata(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, meta: Meta) Error!void {
    var file_id: [16]u8 = undefined;
    io.random(&file_id);
    const uuid = meta.uuid;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"format-version\":2,\"table-uuid\":\"{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}\",\"location\":\"{s}\",\"last-sequence-number\":{d},\"last-updated-ms\":{d},\"last-column-id\":{d},\"schemas\":", .{
        uuid[0],  uuid[1],       uuid[2],     uuid[3],      uuid[4],  uuid[5],  uuid[6],  uuid[7],
        uuid[8],  uuid[9],       uuid[10],    uuid[11],     uuid[12], uuid[13], uuid[14], uuid[15],
        location, meta.sequence, meta.now_ms, meta.last_id,
    });
    try std.json.Stringify.value(meta.schemas, .{}, w);
    try w.print(",\"current-schema-id\":{d},", .{meta.schema_id});
    try w.writeAll("\"partition-specs\":[{\"spec-id\":0,\"fields\":[]}],\"default-spec-id\":0,\"last-partition-id\":0,\"properties\":{},");
    if (meta.snapshot_id) |snapshot_id| {
        try w.print("\"current-snapshot-id\":{d},\"snapshots\":[", .{snapshot_id});
        for (meta.previous_json, 0..) |snapshot, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.value(snapshot, .{}, w);
        }
        if (meta.previous_json.len > 0) try w.writeByte(',');
        try w.print("{{\"snapshot-id\":{d},", .{snapshot_id});
        if (meta.parent_id) |parent| try w.print("\"parent-snapshot-id\":{d},", .{parent});
        try w.print("\"timestamp-ms\":{d},\"summary\":{{\"operation\":\"{s}\",\"added-data-files\":\"{d}\",\"added-records\":\"{d}\",\"deleted-data-files\":\"{d}\",\"total-data-files\":\"{d}\",\"total-records\":\"{d}\"}},\"sequence-number\":{d},\"manifest-list\":\"{s}\",\"schema-id\":{d}}}],\"snapshot-log\":[", .{
            meta.now_ms, meta.operation, meta.added_files, meta.added_rows, meta.deleted_files, meta.total_files, meta.total_rows, meta.sequence, meta.manifest_list.?, meta.schema_id,
        });
        for (meta.previous, 0..) |snapshot, i| {
            if (i > 0) try w.writeByte(',');
            try w.print("{{\"snapshot-id\":{d},\"timestamp-ms\":{d}}}", .{ snapshot.id, snapshot.timestamp_ms });
        }
        if (meta.previous.len > 0) try w.writeByte(',');
        try w.print("{{\"snapshot-id\":{d},\"timestamp-ms\":{d}}}],", .{ snapshot_id, meta.now_ms });
    } else {
        try w.writeAll("\"current-snapshot-id\":-1,\"snapshots\":[],\"snapshot-log\":[],");
    }
    try w.writeAll("\"sort-orders\":[{\"order-id\":0,\"fields\":[]}],\"default-sort-order-id\":0}");
    try w.flush();

    const name = try std.fmt.allocPrint(gpa, "metadata/{x}.metadata.json", .{&file_id});
    defer gpa.free(name);
    const key = try join(gpa, prefix, name);
    defer gpa.free(key);
    _ = try store.put(key, out.written(), .always);
    const hint_key = try join(gpa, prefix, "metadata/version-hint.text");
    defer gpa.free(hint_key);
    var hint: [32]u8 = undefined;
    const hint_text = std.fmt.bufPrint(&hint, "{x}", .{&file_id}) catch unreachable;
    _ = try store.put(hint_key, hint_text, .always);
}

pub fn writeIcebergType(w: *std.Io.Writer, t: DataType) (error{UnsupportedType} || std.Io.Writer.Error)!void {
    switch (t) {
        .boolean => try w.writeAll("\"boolean\""),
        .int8, .int16, .int32 => try w.writeAll("\"int\""),
        .int64 => try w.writeAll("\"long\""),
        .float32 => try w.writeAll("\"float\""),
        .float64 => try w.writeAll("\"double\""),
        .string => try w.writeAll("\"string\""),
        .binary => try w.writeAll("\"binary\""),
        .date => try w.writeAll("\"date\""),
        .time => try w.writeAll("\"time\""),
        .timestamp => try w.writeAll("\"timestamp\""),
        .timestamp_tz => try w.writeAll("\"timestamptz\""),
        .decimal => |d| try w.print("\"decimal({d},{d})\"", .{ d.precision, d.scale }),
        else => return error.UnsupportedType,
    }
}

fn randomId(io: std.Io) i64 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    const n = std.mem.readInt(u64, &bytes, .little) & 0x7fff_ffff_ffff_ffff;
    return if (n == 0) 1 else @intCast(n);
}

fn parseUuid(text: []const u8, out: *[16]u8) bool {
    var hex: [32]u8 = undefined;
    var n: usize = 0;
    for (text) |c| {
        if (c == '-') continue;
        if (n == hex.len) return false;
        hex[n] = c;
        n += 1;
    }
    if (n != hex.len) return false;
    _ = std.fmt.hexToBytes(out, &hex) catch return false;
    return true;
}

fn join(gpa: Allocator, prefix: []const u8, name: []const u8) Allocator.Error![]u8 {
    if (prefix.len == 0) return gpa.dupe(u8, name);
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ prefix, name });
}

fn uri(gpa: Allocator, location: []const u8, key: []const u8) Allocator.Error![]u8 {
    if (std.mem.startsWith(u8, key, "file:") or std.mem.startsWith(u8, key, "s3:")) return gpa.dupe(u8, key);
    const base = if (std.mem.endsWith(u8, location, "/")) location[0 .. location.len - 1] else location;
    return std.fmt.allocPrint(gpa, "{s}/{s}", .{ base, key });
}

fn testBatch(gpa: Allocator, fields: []const DataType.Field, ids: []const ?i32, names: []const ?[]const u8) !*columnar.Batch {
    std.debug.assert(ids.len == names.len);
    const batch = try columnar.Batch.create(gpa);
    errdefer batch.release();
    const arena = batch.allocator();
    const batch_fields = try arena.alloc(columnar.Field, fields.len);
    for (batch_fields, fields) |*bf, f| bf.* = .{ .name = f.name, .type = f.type, .nullable = f.nullable };
    var id_builder = columnar.Builder(.int32).init(arena);
    var name_builder = columnar.Builder(.string).init(arena);
    for (ids, names) |id, name| {
        if (id) |v| try id_builder.append(v) else try id_builder.appendNull();
        if (name) |v| try name_builder.append(v) else try name_builder.appendNull();
    }
    const cols = try arena.dupe(columnar.Array, &.{ try id_builder.finish(), try name_builder.finish() });
    try batch.finish(batch_fields, cols, ids.len);
    return batch;
}

fn readIntStringRows(gpa: Allocator, store: storage.Storage, files: []const []const u8) !std.ArrayList(struct { ?i32, ?[]u8 }) {
    var rows: std.ArrayList(struct { ?i32, ?[]u8 }) = .empty;
    errdefer {
        for (rows.items) |row| if (row[1]) |s| gpa.free(s);
        rows.deinit(gpa);
    }
    for (files) |key| {
        const obj = try store.open(key);
        defer obj.close();
        var pf = try parquet.File.open(gpa, obj);
        defer pf.deinit();
        const cols = try gpa.alloc(usize, pf.columns.len);
        defer gpa.free(cols);
        for (cols, 0..) |*c, i| c.* = i;
        for (0..pf.row_groups.len) |gi| {
            var rg = try pf.rowGroup(gpa, gi, .{ .columns = cols });
            defer rg.deinit();
            while (try rg.next(1024)) |batch| {
                defer batch.release();
                for (0..batch.length) |r| {
                    const c0: ?i32 = if (batch.columns[0].isNull(r)) null else batch.columns[0].value(.int32, r);
                    const c1: ?[]u8 = if (batch.columns[1].isNull(r)) null else try gpa.dupe(u8, batch.columns[1].value(.string, r));
                    try rows.append(gpa, .{ c0, c1 });
                }
            }
        }
    }
    return rows;
}

test "compact packs small files, preserves time travel and schema evolution, and refuses conflicts" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var local: storage.Local = try .init(gpa, io, tmp.dir, .{});
    defer local.deinit();
    const store = local.storage();

    const cols = [_]DataType.Field{
        .{ .name = "id", .type = .int32, .nullable = true },
        .{ .name = "name", .type = .string, .nullable = true },
    };
    try create(gpa, io, store, "t", "file:///t", &cols, 1);

    // Empty table is a no-op
    const empty_res = try compact(gpa, io, store, "t", "file:///t", .{}, 2);
    try testing.expect(!empty_res.compacted);
    try testing.expectEqual(@as(usize, 0), empty_res.files_before);

    // Append 3 small batches
    const b1 = try testBatch(gpa, &cols, &.{ 1, 2 }, &.{ "a", "b" });
    defer b1.release();
    try append(gpa, io, store, "t", "file:///t", &.{b1}, 3);

    // Single file is a no-op
    const single_res = try compact(gpa, io, store, "t", "file:///t", .{}, 4);
    try testing.expect(!single_res.compacted);
    try testing.expectEqual(@as(usize, 1), single_res.files_before);

    const b2 = try testBatch(gpa, &cols, &.{3}, &.{"c"});
    defer b2.release();
    try append(gpa, io, store, "t", "file:///t", &.{b2}, 5);

    const b3 = try testBatch(gpa, &cols, &.{4}, &.{"d"});
    defer b3.release();
    try append(gpa, io, store, "t", "file:///t", &.{b3}, 6);

    var pre = try table_mod.Table.open(gpa, store, "t");
    const pre_snap = pre.snapshot_id;
    try testing.expectEqual(@as(usize, 3), pre.files.len);
    pre.deinit();

    // Compact all 3 small files into 1
    const res = try compact(gpa, io, store, "t", "file:///t", .{ .target_file_bytes = 1024 * 1024 }, 7);
    try testing.expect(res.compacted);
    try testing.expectEqual(@as(usize, 3), res.files_before);
    try testing.expectEqual(@as(usize, 1), res.files_after);
    try testing.expectEqual(@as(usize, 3), res.files_rewritten);
    try testing.expectEqual(@as(usize, 1), res.files_created);
    try testing.expect(res.snapshot_id != null);

    // Repeated compact is a no-op
    const again = try compact(gpa, io, store, "t", "file:///t", .{ .target_file_bytes = 1024 * 1024 }, 8);
    try testing.expect(!again.compacted);

    // Current snapshot has 1 file and all 4 rows
    var cur = try table_mod.Table.open(gpa, store, "t");
    defer cur.deinit();
    try testing.expectEqual(@as(usize, 1), cur.files.len);
    var cur_rows = try readIntStringRows(gpa, store, cur.files);
    defer {
        for (cur_rows.items) |row| if (row[1]) |s| gpa.free(s);
        cur_rows.deinit(gpa);
    }
    try testing.expectEqual(@as(usize, 4), cur_rows.items.len);

    // Pre-compact snapshot still has 3 files and 4 rows
    var old = try table_mod.Table.openAt(gpa, store, "t", pre_snap);
    defer old.deinit();
    try testing.expectEqual(@as(usize, 3), old.files.len);
    var old_rows = try readIntStringRows(gpa, store, old.files);
    defer {
        for (old_rows.items) |row| if (row[1]) |s| gpa.free(s);
        old_rows.deinit(gpa);
    }
    try testing.expectEqual(@as(usize, 4), old_rows.items.len);

    // Schema evolution + compact + mixed large/small files
    try alter(gpa, io, store, "t", .{ .rename = .{ .from = "name", .to = "label" } }, 9);
    try alter(gpa, io, store, "t", .{ .add = .{ .name = "extra", .type = .int32, .nullable = true } }, 10);
    try alter(gpa, io, store, "t", .{ .drop = "id" }, 11);
    // Append a small batch in the new schema (label, extra)
    const evolved_cols = [_]DataType.Field{
        .{ .name = "label", .type = .string, .nullable = true },
        .{ .name = "extra", .type = .int32, .nullable = true },
    };
    const b4_batch = try columnar.Batch.create(gpa);
    defer b4_batch.release();
    {
        const ba = b4_batch.allocator();
        const bf = try ba.alloc(columnar.Field, 2);
        bf[0] = .{ .name = "label", .type = .string, .nullable = true };
        bf[1] = .{ .name = "extra", .type = .int32, .nullable = true };
        var lb = columnar.Builder(.string).init(ba);
        try lb.append("e");
        var eb = columnar.Builder(.int32).init(ba);
        try eb.append(50);
        try b4_batch.finish(bf, try ba.dupe(columnar.Array, &.{ try lb.finish(), try eb.finish() }), 1);
    }
    try append(gpa, io, store, "t", "file:///t", &.{b4_batch}, 12);

    const evo_res = try compact(gpa, io, store, "t", "file:///t", .{ .target_file_bytes = 1024 * 1024 }, 13);
    try testing.expect(evo_res.compacted);
    try testing.expectEqual(@as(usize, 2), evo_res.files_before);
    try testing.expectEqual(@as(usize, 1), evo_res.files_after);

    var evo_cur = try table_mod.Table.open(gpa, store, "t");
    defer evo_cur.deinit();
    try testing.expectEqual(@as(usize, 1), evo_cur.files.len);
    try testing.expectEqualStrings("label", evo_cur.columns[0].name);
    try testing.expectEqualStrings("extra", evo_cur.columns[1].name);
    // Pre-compact snapshot still has original schema [id, name]
    var pre_evo = try table_mod.Table.openAt(gpa, store, "t", pre_snap);
    defer pre_evo.deinit();
    try testing.expectEqualStrings("id", pre_evo.columns[0].name);
    try testing.expectEqualStrings("name", pre_evo.columns[1].name);

    // View refusal
    const view = @import("view.zig");
    try view.create(gpa, io, store, "v", "file:///v", &cols, "SELECT 1", false, 14);
    try testing.expectError(error.IsView, compact(gpa, io, store, "v", "file:///v", .{}, 15));

    // Partitioned table refusal
    try create(gpa, io, store, "p", "file:///p", &cols, 16);
    {
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const opened = (try table_mod.openRoot(arena, store, "p")).?;
        var root = opened.object;
        var field_spec: std.json.ObjectMap = .empty;
        try field_spec.put(arena, "source-id", .{ .integer = 1 });
        try field_spec.put(arena, "field-id", .{ .integer = 1000 });
        try field_spec.put(arena, "name", .{ .string = "id" });
        try field_spec.put(arena, "transform", .{ .string = "identity" });
        var spec_fields: std.json.Array = .init(arena);
        try spec_fields.append(.{ .object = field_spec });
        var spec_obj: std.json.ObjectMap = .empty;
        try spec_obj.put(arena, "spec-id", .{ .integer = 0 });
        try spec_obj.put(arena, "fields", .{ .array = spec_fields });
        var specs: std.json.Array = .init(arena);
        try specs.append(.{ .object = spec_obj });
        try root.put(arena, "partition-specs", .{ .array = specs });
        const bytes = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = root }, .{});
        try publish(arena, io, store, "p", bytes, opened.hint);
    }
    try testing.expectError(error.UnsupportedPartition, compact(gpa, io, store, "p", "file:///p", .{}, 17));
    _ = evolved_cols;
}

test "compact detects concurrent writes and cleans up unlinked objects" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var local: storage.Local = try .init(gpa, io, tmp.dir, .{});
    defer local.deinit();
    const store = local.storage();

    const cols = [_]DataType.Field{
        .{ .name = "id", .type = .int32, .nullable = true },
        .{ .name = "name", .type = .string, .nullable = true },
    };
    try create(gpa, io, store, "r", "file:///r", &cols, 1);
    const b1 = try testBatch(gpa, &cols, &.{1}, &.{"a"});
    defer b1.release();
    try append(gpa, io, store, "r", "file:///r", &.{b1}, 2);
    const b2 = try testBatch(gpa, &cols, &.{2}, &.{"b"});
    defer b2.release();
    try append(gpa, io, store, "r", "file:///r", &.{b2}, 3);

    const Racer = struct {
        inner: storage.Storage,
        io: std.Io,
        gpa: Allocator,
        cols: []const DataType.Field,
        raced: bool = false,

        fn asStorage(self: *@This()) storage.Storage {
            return .{
                .context = self,
                .vtable = &.{
                    .open = openFn,
                    .put = putFn,
                    .list = listFn,
                    .delete = deleteFn,
                },
            };
        }
        fn openFn(ctx: *anyopaque, key: []const u8) storage.Error!storage.Object {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.open(key);
        }
        fn listFn(ctx: *anyopaque, arena: Allocator, options: storage.storage.ListOptions) storage.Error!storage.storage.Page {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.list(arena, options);
        }
        fn deleteFn(ctx: *anyopaque, key: []const u8) storage.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.delete(key);
        }
        fn putFn(ctx: *anyopaque, key: []const u8, bytes: []const u8, cond: storage.storage.Condition) storage.Error!storage.ETag {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.raced and std.mem.startsWith(u8, key, "r/data/")) {
                self.raced = true;
                // Concurrent metadata update bumps version-hint.text
                alter(self.gpa, self.io, self.inner, "r", .{ .add = .{ .name = "race_col", .type = .int32, .nullable = true } }, 10) catch return error.IoFailed;
            }
            return self.inner.put(key, bytes, cond);
        }
    };

    var racer: Racer = .{ .inner = store, .io = io, .gpa = gpa, .cols = &cols };
    var before_arena: std.heap.ArenaAllocator = .init(gpa);
    defer before_arena.deinit();

    try testing.expectError(error.Changed, compact(gpa, io, racer.asStorage(), "r", "file:///r", .{ .target_file_bytes = 1024 * 1024 }, 20));

    // Only the 2 original data files remain (no orphaned compacted parquet file)
    const data_page = try store.list(before_arena.allocator(), .{ .prefix = "r/data/" });
    try testing.expectEqual(@as(usize, 2), data_page.entries.len);
    // And the concurrent schema change survived
    var after = try table_mod.Table.open(gpa, store, "r");
    defer after.deinit();
    try testing.expectEqual(@as(usize, 3), after.columns.len);
}

test "expireSnapshots prunes old snapshots and unreferenced files while keeping retained snapshots and surviving races" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var local: storage.Local = try .init(gpa, io, tmp.dir, .{});
    defer local.deinit();
    const store = local.storage();

    const cols = [_]DataType.Field{
        .{ .name = "id", .type = .int32, .nullable = true },
        .{ .name = "name", .type = .string, .nullable = true },
    };
    try create(gpa, io, store, "e", "file:///e", &cols, 100);

    // Empty table is a no-op
    const empty_res = try expireSnapshots(gpa, io, store, "e", .{}, 105);
    try testing.expectEqual(@as(usize, 0), empty_res.snapshots_expired);
    try testing.expectEqual(@as(usize, 0), empty_res.snapshots_kept);
    try testing.expectError(error.InvalidRetainCount, expireSnapshots(gpa, io, store, "e", .{ .retain_last = 0 }, 105));

    // Snapshot 1 at t=1000 (replaced later)
    const b1 = try testBatch(gpa, &cols, &.{1}, &.{"one"});
    defer b1.release();
    try append(gpa, io, store, "e", "file:///e", &.{b1}, 1000);
    const snap1 = blk: {
        var t = try table_mod.Table.open(gpa, store, "e");
        defer t.deinit();
        break :blk t.snapshot_id;
    };

    // Single snapshot never expires even with future older_than_ms
    const single_res = try expireSnapshots(gpa, io, store, "e", .{ .older_than_ms = 999999 }, 1500);
    try testing.expectEqual(@as(usize, 0), single_res.snapshots_expired);
    try testing.expectEqual(@as(usize, 1), single_res.snapshots_kept);

    // Snapshot 2 at t=2000 replaces snapshot 1's file
    const b2 = try testBatch(gpa, &cols, &.{2}, &.{"two"});
    defer b2.release();
    try replace(gpa, io, store, "e", "file:///e", &.{b2}, 2000);
    const snap2 = blk: {
        var t = try table_mod.Table.open(gpa, store, "e");
        defer t.deinit();
        break :blk t.snapshot_id;
    };

    // Snapshot 3 at t=3000 appends to snapshot 2 (shares snapshot 2's file!)
    const b3 = try testBatch(gpa, &cols, &.{3}, &.{"three"});
    defer b3.release();
    try append(gpa, io, store, "e", "file:///e", &.{b3}, 3000);
    const snap3 = blk: {
        var t = try table_mod.Table.open(gpa, store, "e");
        defer t.deinit();
        break :blk t.snapshot_id;
    };

    // Snapshot 4 at t=4000 compacts snapshot 3's two files into one file
    const comp = try compact(gpa, io, store, "e", "file:///e", .{ .target_file_bytes = 1024 * 1024 }, 4000);
    try testing.expect(comp.compacted);
    const snap4 = comp.snapshot_id.?;

    // Concurrent race before publish must not delete any files
    const ExpireRacer = struct {
        inner: storage.Storage,
        io: std.Io,
        gpa: Allocator,
        raced: bool = false,
        deletes: usize = 0,

        fn asStorage(self: *@This()) storage.Storage {
            return .{
                .context = self,
                .vtable = &.{ .open = openFn, .put = putFn, .list = listFn, .delete = deleteFn },
            };
        }
        fn openFn(ctx: *anyopaque, key: []const u8) storage.Error!storage.Object {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.open(key);
        }
        fn listFn(ctx: *anyopaque, arena: Allocator, options: storage.storage.ListOptions) storage.Error!storage.storage.Page {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.inner.list(arena, options);
        }
        fn deleteFn(ctx: *anyopaque, key: []const u8) storage.Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!std.mem.endsWith(u8, key, ".metadata.json")) self.deletes += 1;
            return self.inner.delete(key);
        }
        fn putFn(ctx: *anyopaque, key: []const u8, bytes: []const u8, cond: storage.storage.Condition) storage.Error!storage.ETag {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.raced and std.mem.endsWith(u8, key, ".metadata.json")) {
                self.raced = true;
                alter(self.gpa, self.io, self.inner, "e", .{ .add = .{ .name = "extra", .type = .int32, .nullable = true } }, 4100) catch return error.IoFailed;
            }
            return self.inner.put(key, bytes, cond);
        }
    };
    var racer: ExpireRacer = .{ .inner = store, .io = io, .gpa = gpa };
    try testing.expectError(error.Changed, expireSnapshots(gpa, io, racer.asStorage(), "e", .{ .retain_last = 2 }, 4200));
    try testing.expectEqual(@as(usize, 0), racer.deletes);

    // Expire older than 3500 while retaining last 2 -> keeps snap3 and snap4, expires snap1 and snap2!
    // snap1's data file is unreferenced and deleted, while snap2's data file is still shared with snap3 and kept!
    const res1 = try expireSnapshots(gpa, io, store, "e", .{ .older_than_ms = 3500, .retain_last = 2 }, 4500);
    try testing.expectEqual(@as(usize, 2), res1.snapshots_expired);
    try testing.expectEqual(@as(usize, 2), res1.snapshots_kept);
    try testing.expectEqual(@as(usize, 1), res1.data_files_deleted);
    try testing.expectEqual(@as(usize, 2), res1.manifests_deleted);
    try testing.expectEqual(@as(usize, 2), res1.manifest_lists_deleted);

    try testing.expectError(error.NoSnapshot, table_mod.Table.openAt(gpa, store, "e", snap1));
    try testing.expectError(error.NoSnapshot, table_mod.Table.openAt(gpa, store, "e", snap2));
    {
        var kept3 = try table_mod.Table.openAt(gpa, store, "e", snap3);
        defer kept3.deinit();
        try testing.expectEqual(@as(usize, 2), kept3.files.len);
        for (kept3.files) |key| {
            const obj = try store.open(key);
            obj.close();
        }
    }

    // Now expire retaining only the last 1 snapshot -> expires snap3, deleting the 2 pre-compact files!
    const res2 = try expireSnapshots(gpa, io, store, "e", .{ .retain_last = 1 }, 5000);
    try testing.expectEqual(@as(usize, 1), res2.snapshots_expired);
    try testing.expectEqual(@as(usize, 1), res2.snapshots_kept);
    try testing.expectEqual(@as(usize, 2), res2.data_files_deleted);

    try testing.expectError(error.NoSnapshot, table_mod.Table.openAt(gpa, store, "e", snap3));
    {
        var kept4 = try table_mod.Table.openAt(gpa, store, "e", snap4);
        defer kept4.deinit();
        try testing.expectEqual(@as(usize, 1), kept4.files.len);
        try testing.expectEqual(@as(usize, 1), kept4.snapshots.len);
        const obj = try store.open(kept4.files[0]);
        obj.close();
    }

    var list_arena: std.heap.ArenaAllocator = .init(gpa);
    defer list_arena.deinit();
    const remaining_data = try store.list(list_arena.allocator(), .{ .prefix = "e/data/" });
    try testing.expectEqual(@as(usize, 1), remaining_data.entries.len);
}
