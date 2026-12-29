//! Creates Iceberg tables and appends Parquet data files.

const std = @import("std");
const columnar = @import("columnar");
const parquet = @import("parquet");
const storage = @import("storage");
const types = @import("types");
const avro_write = @import("avro_write.zig");
const table_mod = @import("table.zig");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;

pub const Error = error{
    Exists,
    NotIceberg,
    UnsupportedType,
    SchemaMismatch,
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
    var uuid: [16]u8 = undefined;
    io.random(&uuid);
    try writeMetadata(gpa, io, store, prefix, location, columns, .{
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
        var writer = try parquet.Writer.init(gpa, &parquet_bytes.writer, fields, .{});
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

    var manifest_writer = try avro_write.Writer.initMeta(gpa, manifest_schema, &.{
        .{ "schema-id", "0" },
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
    try writeMetadata(gpa, io, store, prefix, location, table.columns, .{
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

const Meta = struct {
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

fn writeMetadata(gpa: Allocator, io: std.Io, store: storage.Storage, prefix: []const u8, location: []const u8, columns: []const DataType.Field, meta: Meta) Error!void {
    var file_id: [16]u8 = undefined;
    io.random(&file_id);
    const uuid = meta.uuid;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.print("{{\"format-version\":2,\"table-uuid\":\"{x:0>2}{x:0>2}{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}-{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}{x:0>2}\",\"location\":\"{s}\",\"last-sequence-number\":{d},\"last-updated-ms\":{d},\"last-column-id\":{d},\"schemas\":[{{\"type\":\"struct\",\"fields\":[", .{
        uuid[0],  uuid[1],       uuid[2],     uuid[3],     uuid[4],  uuid[5],  uuid[6],  uuid[7],
        uuid[8],  uuid[9],       uuid[10],    uuid[11],    uuid[12], uuid[13], uuid[14], uuid[15],
        location, meta.sequence, meta.now_ms, columns.len,
    });
    for (columns, 0..) |column, i| {
        if (i > 0) try w.writeByte(',');
        try w.print("{{\"name\":\"{s}\",\"id\":{d},\"required\":{s},\"type\":", .{
            column.name,
            i + 1,
            if (column.nullable) "false" else "true",
        });
        try writeIcebergType(w, column.type);
        try w.writeByte('}');
    }
    try w.writeAll("],\"schema-id\":0}],\"current-schema-id\":0,\"partition-specs\":[{\"spec-id\":0,\"fields\":[]}],\"default-spec-id\":0,\"last-partition-id\":0,\"properties\":{},");
    if (meta.snapshot_id) |snapshot_id| {
        try w.print("\"current-snapshot-id\":{d},\"snapshots\":[", .{snapshot_id});
        for (meta.previous_json, 0..) |snapshot, i| {
            if (i > 0) try w.writeByte(',');
            try std.json.Stringify.value(snapshot, .{}, w);
        }
        if (meta.previous_json.len > 0) try w.writeByte(',');
        try w.print("{{\"snapshot-id\":{d},", .{snapshot_id});
        if (meta.parent_id) |parent| try w.print("\"parent-snapshot-id\":{d},", .{parent});
        try w.print("\"timestamp-ms\":{d},\"summary\":{{\"operation\":\"{s}\",\"added-data-files\":\"{d}\",\"added-records\":\"{d}\",\"deleted-data-files\":\"{d}\",\"total-data-files\":\"{d}\",\"total-records\":\"{d}\"}},\"sequence-number\":{d},\"manifest-list\":\"{s}\",\"schema-id\":0}}],\"snapshot-log\":[", .{
            meta.now_ms, meta.operation, meta.added_files, meta.added_rows, meta.deleted_files, meta.total_files, meta.total_rows, meta.sequence, meta.manifest_list.?,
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
