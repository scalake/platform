const std = @import("std");
const columnar = @import("columnar");
const exec = @import("exec");
const iceberg = @import("iceberg");
const markdown = @import("markdown");
const parquet = @import("parquet");
const plan = @import("plan");
const folders = @import("folders.zig");
const storage = @import("storage");
const textfile = @import("textfile");
const types = @import("types");
const places = @import("places.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const DataType = types.DataType;
const Field = DataType.Field;
const Io = std.Io;
const Counts = plan.logical.Counts;
const Request = plan.catalog.Request;
const Value = types.Value;

/// A catalog without tables whose functions read files. Not for several
/// threads. The environment has the settings for S3.
pub const Files = struct {
    gpa: Allocator,
    io: Io,
    places: places.Places,
    zone: types.Zone = .utc,
    warehouse: []const u8,
    /// Why another engine cannot read a table that was asked for, by its path
    only_here: ?[]const u8 = null,

    pub fn init(gpa: Allocator, io: Io, environ: *const std.process.Environ.Map) Files {
        return .{
            .gpa = gpa,
            .io = io,
            .places = .init(gpa, io, environ),
            .warehouse = environ.get("SCALAKE_WAREHOUSE") orelse "warehouse",
        };
    }

    pub fn deinit(f: *Files) void {
        f.places.deinit();
    }

    /// The files must not move from here on.
    pub fn catalog(f: *Files) plan.Catalog {
        return .{ .context = f, .vtable = &.{ .table = namedTable, .names = tableNames, .function = function } };
    }

    fn namedTable(context: *const anyopaque, arena: Allocator, path: []const []const u8, version: ?i64) plan.catalog.Error!?plan.Table {
        const f: *Files = @ptrCast(@alignCast(@constCast(context)));
        if (path.len != 1) return null;
        f.only_here = "it does not know the tables of the warehouse";
        const folder = std.fmt.allocPrint(arena, "{s}/{s}", .{ f.warehouse, path[0] }) catch return error.OutOfMemory;
        var look: Look = .{ .files = f, .arena = arena };
        const table = arena.create(Table) catch return error.OutOfMemory;
        table.* = .{ .files = f, .kind = .iceberg };
        look.loadIceberg(table, folder, version) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Refused => {
                if (!look.is_view) return null;
                return .{ .name = path[0], .columns = &.{}, .view = try f.viewAt(arena, folder) orelse return null };
            },
            error.Unknown => return null,
        };
        table.source = .{ .context = table, .open = open, .split = Pieces.split };
        return .{ .name = path[0], .columns = table.columns, .source = &table.source };
    }

    fn tableNames(context: *const anyopaque, arena: Allocator) plan.catalog.Error![]const []const u8 {
        const f: *Files = @ptrCast(@alignCast(@constCast(context)));
        var dir = Io.Dir.cwd().openDir(f.io, f.warehouse, .{ .iterate = true }) catch return &.{};
        defer dir.close(f.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(f.io) catch return error.CatalogFailed) |entry| {
            if (entry.kind != .directory) continue;
            // What was dropped leaves a folder without it
            const metadata = try std.fmt.allocPrint(arena, "{s}/metadata", .{entry.name});
            dir.access(f.io, metadata, .{}) catch continue;
            try names.append(arena, try arena.dupe(u8, entry.name));
        }
        return names.toOwnedSlice(arena);
    }

    pub fn createTable(f: *Files, name: []const u8, columns: []const Field, now_ms: i64) !void {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        Io.Dir.cwd().createDirPath(f.io, folder) catch return error.CatalogFailed;
        const place = f.places.table(folder) catch return error.CatalogFailed;
        const location = try absoluteLocation(f, folder);
        defer f.gpa.free(location);
        iceberg.write.create(f.gpa, f.io, place.store, place.pattern, location, columns, now_ms) catch |err| return switch (err) {
            error.Exists => error.TableExists,
            error.IsView => error.IsView,
            error.UnsupportedType => error.UnsupportedType,
            else => error.CatalogFailed,
        };
    }

    pub fn appendTable(f: *Files, name: []const u8, batches: []const *columnar.Batch, now_ms: i64) !void {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        const place = f.places.table(folder) catch |err| return switch (err) {
            error.NotFound => error.NoSuchTable,
            else => error.CatalogFailed,
        };
        const location = absoluteLocation(f, folder) catch return error.NoSuchTable;
        defer f.gpa.free(location);
        iceberg.write.append(f.gpa, f.io, place.store, place.pattern, location, batches, now_ms) catch |err| return switch (err) {
            error.NotIceberg, error.MissingFile => error.NoSuchTable,
            error.SchemaMismatch => error.SchemaMismatch,
            else => error.CatalogFailed,
        };
    }

    pub fn replaceTable(f: *Files, name: []const u8, batches: []const *columnar.Batch, now_ms: i64) !void {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        const place = f.places.table(folder) catch |err| return switch (err) {
            error.NotFound => error.NoSuchTable,
            else => error.CatalogFailed,
        };
        const location = absoluteLocation(f, folder) catch return error.NoSuchTable;
        defer f.gpa.free(location);
        iceberg.write.replace(f.gpa, f.io, place.store, place.pattern, location, batches, now_ms) catch |err| return switch (err) {
            error.NotIceberg, error.MissingFile => error.NoSuchTable,
            error.SchemaMismatch => error.SchemaMismatch,
            else => error.CatalogFailed,
        };
    }

    pub const Change = iceberg.write.Change;
    pub const CompactOptions = iceberg.write.CompactOptions;
    pub const CompactResult = iceberg.write.CompactResult;
    pub const ExpireOptions = iceberg.write.ExpireOptions;
    pub const ExpireResult = iceberg.write.ExpireResult;

    pub fn expireSnapshots(f: *Files, name: []const u8, options: ExpireOptions, now_ms: i64) !ExpireResult {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        const place = f.places.table(folder) catch |err| return switch (err) {
            error.NotFound => error.NoSuchTable,
            else => error.CatalogFailed,
        };
        return iceberg.write.expireSnapshots(f.gpa, f.io, place.store, place.pattern, options, now_ms) catch |err| return switch (err) {
            error.NotIceberg, error.MissingFile => error.NoSuchTable,
            error.IsView, error.Changed, error.InvalidRetainCount, error.UnsupportedRefs, error.UnsupportedVersion, error.UnsupportedDeletes, error.OutOfMemory => |e| e,
            else => error.CatalogFailed,
        };
    }

    pub fn compactTable(f: *Files, name: []const u8, options: CompactOptions, now_ms: i64) !CompactResult {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        const place = f.places.table(folder) catch |err| return switch (err) {
            error.NotFound => error.NoSuchTable,
            else => error.CatalogFailed,
        };
        const location = absoluteLocation(f, folder) catch return error.NoSuchTable;
        defer f.gpa.free(location);
        return iceberg.write.compact(f.gpa, f.io, place.store, place.pattern, location, options, now_ms) catch |err| return switch (err) {
            error.NotIceberg, error.MissingFile => error.NoSuchTable,
            error.IsView, error.Changed, error.UnsupportedVersion, error.UnsupportedPartition, error.UnsupportedDeletes, error.UnsupportedFormat, error.UnsupportedType, error.SchemaMismatch, error.OutOfMemory => |e| e,
            else => error.CatalogFailed,
        };
    }

    pub fn alterTable(f: *Files, name: []const u8, change: Change, now_ms: i64) !void {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        const place = f.places.table(folder) catch |err| return switch (err) {
            error.NotFound => error.NoSuchTable,
            else => error.CatalogFailed,
        };
        iceberg.write.alter(f.gpa, f.io, place.store, place.pattern, change, now_ms) catch |err| return switch (err) {
            error.NotIceberg, error.MissingFile => error.NoSuchTable,
            error.IsView, error.UnsupportedType, error.Changed, error.NoColumn, error.ColumnExists, error.ColumnUsed, error.OutOfMemory => |e| e,
            else => error.CatalogFailed,
        };
    }

    /// Null if it cannot be read
    fn viewAt(f: *Files, arena: Allocator, folder: []const u8) Allocator.Error!?plan.catalog.View {
        const place = f.places.table(folder) catch return null;
        const view = iceberg.view.open(arena, place.store, place.pattern) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoDialect => .{ .sql = null },
            else => null,
        };
        return .{ .sql = view.sql, .columns = view.columns };
    }

    /// With `replaces` a view that is there gets the new query. A table never does.
    pub fn createView(f: *Files, name: []const u8, columns: []const Field, text: []const u8, replaces: bool, now_ms: i64) !void {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        Io.Dir.cwd().createDirPath(f.io, folder) catch return error.CatalogFailed;
        const place = f.places.table(folder) catch return error.CatalogFailed;
        const location = try absoluteLocation(f, folder);
        defer f.gpa.free(location);
        iceberg.view.create(f.gpa, f.io, place.store, place.pattern, location, columns, text, replaces, now_ms) catch |err| return switch (err) {
            error.Exists => error.ViewExists,
            error.IsTable, error.UnsupportedType, error.Changed, error.OutOfMemory => |e| e,
            else => error.CatalogFailed,
        };
    }

    pub fn dropView(f: *Files, name: []const u8) !void {
        const folder = try std.fmt.allocPrint(f.gpa, "{s}/{s}", .{ f.warehouse, name });
        defer f.gpa.free(folder);
        const place = f.places.table(folder) catch |err| return switch (err) {
            error.NotFound => error.NoSuchView,
            else => error.CatalogFailed,
        };
        iceberg.view.drop(f.gpa, place.store, place.pattern) catch |err| return switch (err) {
            error.NotIceberg => error.NoSuchView,
            error.IsTable, error.OutOfMemory => |e| e,
            else => error.CatalogFailed,
        };
    }

    fn absoluteLocation(f: *Files, folder: []const u8) ![]u8 {
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().realPathFile(f.io, folder, &buffer) catch return error.CatalogFailed;
        return std.fmt.allocPrint(f.gpa, "file://{s}", .{buffer[0..n]});
    }

    fn function(context: *const anyopaque, arena: Allocator, request: Request) plan.catalog.Error!plan.catalog.Answer {
        const f: *Files = @ptrCast(@alignCast(@constCast(context)));
        var look: Look = .{ .files = f, .arena = arena };
        if (request.arguments.len != 1 or request.arguments[0].value != .bytes) f.only_here = "it reads a table from one file, without options";
        const table = look.table(request) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Unknown => {
                f.only_here = "it does not know this table function";
                return exec.range.table(arena, request);
            },
            error.Refused => .{ .refused = look.message },
        };
        return .{ .table = table };
    }
};

const Kind = enum { parquet, csv, json, markdown, iceberg };

const functions: std.StaticStringMap(Kind) = .initComptime(.{
    .{ "read_parquet", .parquet },   .{ "parquet_scan", .parquet }, .{ "read_csv", .csv },
    .{ "read_csv_auto", .csv },      .{ "read_json", .json },       .{ "read_json_auto", .json },
    .{ "read_ndjson", .json },       .{ "markdown", .markdown },    .{ "read_ndjson_auto", .json },
    .{ "read_markdown", .markdown }, .{ "iceberg_scan", .iceberg },
});

pub const function_names = functions.keys();

const endings: std.StaticStringMapWithEql(Kind, std.ascii.eqlIgnoreCase) = .initComptime(.{
    .{ ".parquet", .parquet }, .{ ".csv", .csv },     .{ ".tsv", .csv },     .{ ".json", .json },
    .{ ".jsonl", .json },      .{ ".ndjson", .json }, .{ ".md", .markdown }, .{ ".markdown", .markdown },
});

const File = struct {
    store: storage.Storage,
    key: []const u8,
    /// The path as it would be written
    path: []const u8,
    /// Of the folders that it is in, as `Table.places` numbers them
    values: []const Value = &.{},
};

/// Where a column of a table comes from
const Place = union(enum) {
    /// The number of the column in each file
    file: usize,
    folder: usize,
    /// The file is older than the column, which is null in all of its rows.
    absent,
};

/// All that is known of a table before it is read. It lives in the arena of the
/// plan.
const Table = struct {
    files: *Files,
    kind: Kind,
    list: []const File = &.{},
    columns: []const Field = &.{},
    /// What the files have
    file_columns: []const Field = &.{},
    /// The field ids of `file_columns` in a table of Iceberg. A file may lack some.
    ids: ?[]const i32 = null,
    /// For each column. Null if there are only those of the files.
    places: ?[]const Place = null,
    /// Whether folders are columns. Null: if all files have the same keys
    by_folder: ?bool = null,
    parquet: parquet.File.OpenOptions = .{},
    csv: textfile.csv.Options = .{},
    json: textfile.json.Options = .{},
    /// Pattern and schema of the Markdown files
    pages: struct { place: places.Place, schema: markdown.source.Schema } = undefined,
    source: exec.Source = undefined,
    /// Of `file_columns`, and then of `columns`
    file_statistics: ?exec.Statistics = null,
    statistics: exec.Statistics = undefined,

    /// Of the columns that the query sees. None are known of those from folders.
    fn known(t: *Table, arena: Allocator) Allocator.Error!?*const exec.Statistics {
        const own = t.file_statistics orelse return null;
        const ranges = try arena.alloc(exec.Statistics.Range, t.columns.len);
        for (ranges, 0..) |*range, i| range.* = if (t.places) |all| switch (all[i]) {
            .file => |at| own.columns[at],
            .folder, .absent => .{},
        } else own.columns[i];
        t.statistics = .{ .rows = own.rows, .columns = ranges };
        return &t.statistics;
    }
};

/// Finds out what a table function means.
const Look = struct {
    files: *Files,
    arena: Allocator,
    message: []const u8 = "",
    /// There is a view where a table was looked for
    is_view: bool = false,

    const Error = error{ Refused, Unknown } || Allocator.Error;

    fn refuse(look: *Look, comptime format: []const u8, args: anytype) Error {
        look.message = try std.fmt.allocPrint(look.arena, format, args);
        return error.Refused;
    }

    fn failed(look: *Look, path: []const u8, err: anyerror) Error {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return look.refuse("{s}: {s}", .{ path, describeIceberg(err) orelse describe(err) });
    }

    fn table(look: *Look, request: Request) Error!plan.Table {
        const arena = look.arena;
        const t = try arena.create(Table);
        var paths: []const Value = &.{};
        const shown = request.name orelse "";
        t.* = .{ .files = look.files, .kind = undefined };
        t.csv.zone = look.files.zone;
        t.json.zone = look.files.zone;
        if (request.name) |name| {
            var buffer: [32]u8 = undefined;
            if (name.len > buffer.len) return error.Unknown;
            t.kind = functions.get(std.ascii.lowerString(&buffer, name)) orelse return error.Unknown;
            var count: usize = 0;
            for (request.arguments) |a| {
                if (a.name) |option| {
                    try look.setOption(t, shown, option, a.value);
                    continue;
                }
                count += 1;
                paths = switch (a.value) {
                    .bytes => try arena.dupe(Value, &.{a.value}),
                    .items => |items| items,
                    else => &.{},
                };
            }
            if (count != 1 or paths.len == 0) return look.refuse("{s} takes a path or a list of paths, and options by name", .{shown});
        } else {
            paths = &.{request.arguments[0].value};
            const path = paths[0].bytes;
            t.kind = endings.get(std.fs.path.extension(path)) orelse .iceberg;
            if (std.ascii.endsWithIgnoreCase(path, ".tsv")) t.csv.delimiter = '\t';
        }

        if (t.kind == .iceberg) {
            if (paths.len != 1 or paths[0] != .bytes) return look.refuse("{s} takes one folder", .{if (shown.len == 0) "iceberg_scan" else shown});
            try look.loadIceberg(t, paths[0].bytes, null);
            t.source = .{ .context = t, .open = open, .split = Pieces.split };
            return .{ .name = if (request.name != null) shown else paths[0].bytes, .columns = t.columns, .source = &t.source };
        }

        var list: std.ArrayList(File) = .empty;
        for (paths) |value| {
            if (value != .bytes) return look.refuse("{s} takes a path or a list of paths, and options by name", .{shown});
            const path = value.bytes;
            const place = look.files.places.find(path) catch |err| return switch (err) {
                error.UnknownScheme => look.refuse("'{s}': files are read from folders and from s3://", .{path}),
                error.InvalidPath => look.refuse("'{s}' names no file", .{path}),
                else => look.failed(path, err),
            };
            if (t.kind == .markdown) {
                if (paths.len > 1) return look.refuse("{s} takes one path, which may be a pattern", .{shown});
                t.pages.place = place;
            } else if (!place.isPattern()) {
                try list.append(arena, .{ .store = place.store, .key = place.pattern, .path = path });
            } else {
                var found: storage.glob.Files = .init(look.files.gpa, place.store, place.pattern);
                defer found.deinit();
                const before = list.items.len;
                while (found.next() catch |err| return look.failed(path, err)) |entry| {
                    const key = try arena.dupe(u8, entry.key);
                    try list.append(arena, .{ .store = place.store, .key = key, .path = try std.mem.concat(arena, u8, &.{ place.base, key }) });
                }
                if (list.items.len == before) return look.refuse("no file is like '{s}'", .{path});
            }
        }
        t.list = list.items;
        try look.findColumns(t);
        for (t.columns, 0..) |a, i| for (t.columns[0..i]) |b| {
            if (std.mem.eql(u8, a.name, b.name)) return look.refuse("{s}: two columns are called {s}", .{ t.list[0].path, a.name });
        };
        t.file_columns = t.columns;
        if (t.kind != .markdown) try look.addFolders(t, shown);
        if (whyOnlyHere(t, paths[0].bytes)) |why| look.files.only_here = why;
        t.source = .{ .context = t, .open = open, .split = if (t.kind == .parquet) Pieces.split else null, .statistics = try t.known(arena) };
        return .{ .name = if (request.name != null) shown else paths[0].bytes, .columns = t.columns, .source = &t.source };
    }

    /// Null if another engine finds the same table at this path
    fn whyOnlyHere(t: *const Table, path: []const u8) ?[]const u8 {
        if (t.kind != .parquet or t.list.len != 1 or !std.mem.eql(u8, t.list[0].path, path)) return "it reads a table from one Parquet file";
        if (std.mem.indexOf(u8, path, "://") != null) return "it reads local files only";
        if (t.places != null) return "it takes no columns from folders";
        for (t.columns) |c| switch (c.type) {
            .boolean, .int8, .int16, .int32, .int64, .float64, .date, .timestamp, .string => {},
            .decimal => |d| if (d.precision > 18) return "a file has decimals of more than 18 digits",
            else => return "a file has a column of a type that it reads differently, or not at all",
        };
        return null;
    }

    /// Columns that a file has as well keep their place, and get the value of the
    /// folder.
    fn addFolders(look: *Look, t: *Table, shown: []const u8) Error!void {
        if (t.by_folder == false) return;
        const arena = look.arena;
        const found = try arena.alloc([]const folders.Folder, t.list.len);
        for (found, t.list) |*f, file| f.* = folders.of(arena, file.path) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return look.refuse("{s}: the name of a folder is not UTF-8", .{file.path}),
        };
        const keys = found[0];
        const is_same = same: for (found) |f| {
            if (f.len != keys.len) break false;
            for (keys) |key| if (folders.find(f, key.name) == null) break :same false;
        } else true;
        if (!is_same or keys.len == 0) {
            if (t.by_folder == null) return;
            return look.refuse("{s}: the files are not all in folders like key=value with the same keys", .{shown});
        }
        var columns: std.ArrayList(Field) = .empty;
        var at: std.ArrayList(Place) = .empty;
        for (t.columns, 0..) |c, i| {
            try columns.append(arena, c);
            try at.append(arena, .{ .file = i });
        }
        const list = try arena.dupe(File, t.list);
        const all = try arena.alloc(Value, list.len * keys.len);
        for (list, 0..) |*file, i| file.values = all[i * keys.len ..][0..keys.len];
        const texts = try arena.alloc(?[]const u8, list.len);
        for (keys, 0..) |key, k| {
            for (texts, found) |*text, f| text.* = folders.find(f, key.name).?.text;
            const kind = folders.typeOf(texts);
            for (texts, 0..) |text, i| all[i * keys.len + k] = if (text) |x| folders.valueOf(x, kind).? else .null;
            const own: Field = .{ .name = key.name, .type = kind, .nullable = true };
            for (columns.items, at.items) |*c, *place| {
                if (!std.ascii.eqlIgnoreCase(c.name, key.name)) continue;
                c.* = .{ .name = c.name, .type = kind, .nullable = true };
                place.* = .{ .folder = k };
                break;
            } else {
                try columns.append(arena, own);
                try at.append(arena, .{ .folder = k });
            }
        }
        t.list = list;
        t.columns = columns.items;
        t.places = at.items;
    }

    fn setOption(look: *Look, t: *Table, shown: []const u8, name: []const u8, value: Value) Error!void {
        if (t.kind == .parquet and std.ascii.eqlIgnoreCase(name, "binary_as_string")) {
            t.parquet.binary_as_string = if (value == .boolean) value.boolean else return look.refuse("binary_as_string is true or false", .{});
            return;
        }
        if (t.kind != .markdown and std.ascii.eqlIgnoreCase(name, "hive_partitioning")) {
            t.by_folder = if (value == .boolean) value.boolean else return look.refuse("hive_partitioning is true or false", .{});
            return;
        }
        const Option = enum { header, delim, sep, quote, escape, nullstr };
        var buffer: [16]u8 = undefined;
        const option = if (t.kind != .csv or name.len > buffer.len) null else std.meta.stringToEnum(Option, std.ascii.lowerString(&buffer, name));
        switch (option orelse return look.refuse("{s} has no option {s}", .{ shown, name })) {
            .header => t.csv.header = if (value == .boolean) value.boolean else return look.refuse("header is true or false", .{}),
            .nullstr => t.csv.null_text = if (value == .bytes) value.bytes else return look.refuse("nullstr is text", .{}),
            .delim, .sep, .quote, .escape => |o| {
                if (value != .bytes or value.bytes.len > 1 or (value.bytes.len == 0 and o != .quote)) return look.refuse("{s} is one character", .{name});
                switch (o) {
                    .quote => t.csv.quote = if (value.bytes.len == 0) null else value.bytes[0],
                    .escape => t.csv.escape = value.bytes[0],
                    else => t.csv.delimiter = value.bytes[0],
                }
            },
        }
    }

    fn loadIceberg(look: *Look, t: *Table, path: []const u8, version: ?i64) Error!void {
        const arena = look.arena;
        const place = look.files.places.table(path) catch |err| return switch (err) {
            error.UnknownScheme => look.refuse("'{s}': files are read from folders and from s3://", .{path}),
            error.InvalidPath => look.refuse("'{s}' names no table", .{path}),
            error.NotFound => look.refuse("'{s}': there is no such table", .{path}),
            else => look.failed(path, err),
        };
        var opened = iceberg.Table.openAt(look.files.gpa, place.store, place.pattern, version) catch |err| {
            if (err == error.NotIceberg) return look.refuse("'{s}' has no ending that says what it is. Use read_parquet, read_csv, read_json, markdown or iceberg_scan", .{path});
            look.is_view = err == error.IsView;
            return look.failed(path, err);
        };
        defer opened.deinit();
        const columns = try arena.alloc(Field, opened.columns.len);
        for (columns, opened.columns) |*out, column| {
            out.* = .{ .name = try arena.dupe(u8, column.name), .type = try column.type.dupe(arena), .nullable = column.nullable };
        }
        t.columns = columns;
        t.file_columns = columns;
        t.ids = try arena.dupe(i32, opened.ids);
        const list = try arena.alloc(File, opened.files.len);
        for (list, opened.files) |*file, key| {
            file.* = .{
                .store = place.store,
                .key = try arena.dupe(u8, key),
                .path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ std.mem.trimEnd(u8, place.base, "/"), key }),
            };
        }
        t.list = list;
        t.kind = .parquet;
    }

    /// From the first file. The others must have the same.
    fn findColumns(look: *Look, t: *Table) Error!void {
        const gpa = look.files.gpa;
        const arena = look.arena;
        if (t.kind == .markdown) {
            const place = t.pages.place;
            var source = markdown.Source.open(gpa, place.store, place.pattern, .{ .zone = look.files.zone }) catch |err| return look.failed(place.pattern, err);
            defer source.deinit();
            const columns = try arena.alloc(columnar.Field, source.columns.len);
            const fields = try arena.alloc(Field, columns.len);
            for (columns, fields, source.columns) |*c, *f, from| {
                c.* = .{ .name = try arena.dupe(u8, from.name), .type = try from.type.dupe(arena), .nullable = from.nullable };
                f.* = .{ .name = c.name, .type = c.type, .nullable = c.nullable };
            }
            t.pages.schema = .{ .columns = columns, .front = try source.front.dupe(arena) };
            t.columns = fields;
            return;
        }
        const file = t.list[0];
        const object = file.store.open(file.key) catch |err| return look.failed(file.path, err);
        defer object.close();
        switch (t.kind) {
            .iceberg => unreachable,
            .parquet => {
                var opened = parquet.File.openAs(gpa, object, t.parquet) catch |err| return look.failed(file.path, err);
                defer opened.deinit();
                const columns = try arena.alloc(Field, opened.columns.len);
                for (columns, opened.columns) |*out, column| {
                    const node = column.node catch |err| return look.refuse("{s}: the column {s}: {s}", .{ file.path, column.name, describe(err) });
                    out.* = .{ .name = try arena.dupe(u8, column.name), .type = try node.type.dupe(arena), .nullable = node.nullable };
                }
                t.columns = columns;
                t.file_statistics = try statisticsOf(arena, &opened, t.list.len);
            },
            inline .csv, .json => |kind| {
                const Text = @field(textfile, @tagName(kind)).Reader;
                var reader = Text.open(gpa, object, @field(t, @tagName(kind))) catch |err| return look.failed(file.path, err);
                defer reader.deinit();
                const columns = try arena.alloc(Field, reader.columns.len);
                const given = try arena.alloc(columnar.Field, columns.len);
                for (columns, given, reader.columns) |*out, *g, column| {
                    out.* = .{ .name = try arena.dupe(u8, column.name), .type = try column.type.dupe(arena), .nullable = column.nullable };
                    g.* = .{ .name = out.name, .type = out.type, .nullable = out.nullable };
                }
                t.columns = columns;
                @field(t, @tagName(kind)).columns = given;
            },
            .markdown => unreachable,
        }
    }
};

/// What the footer of the first file says. The others are taken to be like it.
fn statisticsOf(arena: Allocator, file: *const parquet.File, files: usize) Allocator.Error!exec.Statistics {
    const ranges = try arena.alloc(exec.Statistics.Range, file.columns.len);
    var rows: u64 = 0;
    for (0..file.row_groups.len) |group| rows += @intCast(@max(0, file.row_groups[group].num_rows));
    for (ranges, 0..) |*range, column| {
        range.* = .{ .distinct = distinctOf(file, column) };
        var low: ?Value = null;
        var high: ?Value = null;
        for (0..file.row_groups.len) |group| {
            const facts = file.facts(group, column);
            if (facts.nulls == facts.rows) continue;
            const bounds = facts.bounds orelse break;
            // Text lives as long as the file, and says little here
            if (bounds[0] == .bytes) break;
            if (low == null or less(bounds[0], low.?)) low = bounds[0];
            if (high == null or less(high.?, bounds[1])) high = bounds[1];
        } else {
            range.low = low;
            range.high = high;
        }
    }
    return .{ .rows = rows *| files, .columns = ranges };
}

/// How many different texts a column has, about. A column with a dictionary takes as
/// many bits for a row as it needs to tell them apart. If they take more than that,
/// nearly all are different.
fn distinctOf(file: *const parquet.File, column: usize) ?u64 {
    const from = file.columns[column];
    if (from.leaf_count != 1) return null;
    const node = from.node catch return null;
    if (node.type != .string) return null;
    var size: u64 = 0;
    var rows: u64 = 0;
    for (file.row_groups) |g| {
        const meta = g.columns[from.first_leaf].meta_data orelse return null;
        size += @intCast(@max(0, meta.total_uncompressed_size));
        rows += @intCast(@max(0, g.num_rows));
    }
    if (rows == 0) return null;
    const bits = std.math.divCeil(u64, size *| 8, rows) catch unreachable;
    return if (bits < 20) @min(rows, @as(u64, 1) << @intCast(bits)) else rows;
}

fn less(a: Value, b: Value) bool {
    return switch (a) {
        .boolean => |v| !v and b.boolean,
        inline .int, .float, .date, .micros => |v, tag| v < @field(b, @tagName(tag)),
        else => false,
    };
}

fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.NotFound => "there is no such file",
        error.AccessDenied => "access denied",
        error.InvalidKey => "this is no name for a file",
        error.KeyConflict => "a part of the path is a file and no folder",
        error.UnsupportedFile => "it is no file but a link to a folder, a socket or a device",
        error.ObjectChanged => "the file changed while it was read",
        error.IoFailed => "it could not be read",
        error.NotParquet => "this is no Parquet file, or it is cut off",
        error.Encrypted => "the file is encrypted, which is not supported",
        error.Corrupt => "the file is damaged",
        error.NoColumns => "there are no columns",
        error.InvalidHeader => "the first line has no names for the columns. header = false reads it as a row",
        error.HeaderMismatch => "it has other columns than the first file",
        error.DuplicateName => "two columns have the same name",
        error.TooManyColumns => "the front matter has too many different keys",
        error.InvalidOptions => "these options do not go together",
        else => @errorName(err),
    };
}

fn describeIceberg(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NotIceberg => "this is no Iceberg table",
        error.IsView => "this is a view, which is read by its name in the warehouse",
        error.UnsupportedVersion => "this Iceberg format version is not supported yet",
        error.UnsupportedDeletes => "Iceberg delete files are not supported yet",
        error.UnsupportedFormat => "Iceberg data files other than Parquet are not supported yet",
        error.UnsupportedType => "this Iceberg column type is not supported yet",
        error.MissingFile => "an Iceberg metadata or data file is missing",
        error.NoSnapshot => "the Iceberg table has no such snapshot",
        error.TooLong => "the Iceberg metadata is too large",
        error.Corrupt => "the Iceberg metadata is damaged",
        error.Unsupported => "this Iceberg metadata is not supported yet",
        else => null,
    };
}

// Reading

/// What a scan takes from the files, and what from their folders
const Shape = struct {
    /// For each column of the scan, `file` counting those that `positions` has
    places: ?[]const Place = null,
    /// Among the columns of the files
    positions: []const usize,

    /// `deinit` frees it. Without folders nothing is copied.
    fn init(gpa: Allocator, t: *const Table, wanted: []const usize) Allocator.Error!Shape {
        const all = t.places orelse return .{ .positions = wanted };
        const chosen = try gpa.alloc(Place, wanted.len);
        errdefer gpa.free(chosen);
        var positions: std.ArrayList(usize) = .empty;
        errdefer positions.deinit(gpa);
        for (chosen, wanted) |*place, w| {
            place.* = all[w];
            if (place.* != .file) continue;
            try positions.append(gpa, place.file);
            place.file = positions.items.len - 1;
        }
        return .{ .places = chosen, .positions = try positions.toOwnedSlice(gpa) };
    }

    fn deinit(self: Shape, gpa: Allocator) void {
        gpa.free(self.places orelse return);
        gpa.free(self.positions);
    }

    /// The same for a file that `openParquet` opened
    fn of(self: Shape, gpa: Allocator, opened: OpenParquet) Allocator.Error!Shape {
        const own = opened.places orelse return self;
        const base = self.places orelse return .{ .places = own, .positions = opened.columns };
        const combined = try gpa.alloc(Place, base.len);
        for (combined, base) |*out, place| out.* = switch (place) {
            .file => |k| own[k],
            .folder, .absent => place,
        };
        gpa.free(own);
        return .{ .places = combined, .positions = opened.columns };
    }

    /// The condition for the rows of one file. `.never` if it needs none.
    fn settle(self: Shape, arena: Allocator, check: ?exec.prune.Check, file: File) Allocator.Error!?exec.prune.Check {
        const Places = struct {
            places: []const Place,
            values: []const Value,

            pub fn of(p: @This(), column: usize) exec.prune.Place {
                return switch (p.places[column]) {
                    .file => |at| .{ .column = at },
                    .folder => |k| .{ .value = p.values[k] },
                    .absent => .{ .value = .null },
                };
            }
        };
        const all = self.places orelse return check;
        const own = try exec.prune.settle(arena, check orelse return null, Places{ .places = all, .values = file.values });
        return if (own == .unknown) null else own;
    }
};

/// Puts the columns of folders between those of a file.
const Filler = struct {
    arena: std.heap.ArenaAllocator,
    columns: []Array = &.{},
    /// The file and the number of rows that `columns` has values for
    file: ?usize = null,
    rows: usize = 0,

    /// Valid until the next call
    fn fill(self: *Filler, t: *const Table, shape: Shape, wanted: []const usize, file: usize, from: []const Array, length: usize) Allocator.Error![]const Array {
        const kinds = shape.places orelse return from;
        if (self.file != file or self.rows < length) {
            _ = self.arena.reset(.retain_capacity);
            self.file = null;
            const arena = self.arena.allocator();
            self.columns = try arena.alloc(Array, kinds.len * 2);
            const picks = try arena.alloc(columnar.Pick, length);
            @memset(picks, .{ .row = 0 });
            for (self.columns[kinds.len..], kinds, wanted) |*all, place, w| {
                if (place == .file) continue;
                const kind = t.columns[w].type;
                var one: columnar.ValueBuilder = try .init(arena, kind);
                one.append(if (place == .folder) t.list[file].values[place.folder] else .null) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable, // it was made for this type
                };
                all.* = columnar.gather(arena, kind, &.{try one.finish()}, picks) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => unreachable,
                };
            }
            self.file = file;
            self.rows = length;
        }
        for (self.columns[0..kinds.len], self.columns[kinds.len..], kinds) |*column, all, place| column.* = switch (place) {
            .file => |at| from[at],
            .folder, .absent => all.slice(0, length),
        };
        return self.columns[0..kinds.len];
    }
};

/// Two rows for a row group: the smallest and the largest value of each column, as
/// the footer has them.
const Ends = struct {
    arena: std.heap.ArenaAllocator,

    /// Valid until the next call. Null if the footer does not know them all.
    fn of(self: *Ends, file: *const parquet.File, columns: []const usize, group: usize, max_rows: usize) Allocator.Error!?[]const Array {
        if (max_rows < 2) return null;
        _ = self.arena.reset(.retain_capacity);
        const arena = self.arena.allocator();
        const out = try arena.alloc(Array, columns.len);
        for (out, columns) |*column, c| {
            const facts = file.facts(group, c);
            const node = file.columns[c].node catch return null;
            const ends: [2]Value = if (facts.nulls == facts.rows) .{ .null, .null } else if (facts.exact) facts.bounds.? else return null;
            var both: columnar.ValueBuilder = try .init(arena, node.type);
            for (ends) |end| both.append(end) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
            column.* = try both.finish();
        }
        return out;
    }
};

/// Reads the files of a table one after the other.
const TableReader = struct {
    gpa: Allocator,
    table: *const Table,
    positions: []const usize,
    check: ?exec.prune.Check,
    counts: ?*Counts,
    /// The next file
    index: usize = 0,
    object: ?storage.Object = null,
    current: union(enum) {
        none,
        parquet: struct { file: parquet.File, columns: []usize, shape: Shape, group: usize = 0, reader: ?parquet.RowGroup = null, late: Late.State = .init(true) },
        csv: textfile.csv.Reader,
        json: textfile.json.Reader,
        markdown: markdown.Source,
    } = .none,
    batch: ?*columnar.Batch = null,
    /// Of the files
    columns: []Array,
    shape: Shape,
    filler: Filler,
    /// What is left of `check` for the file that is read
    own_check: ?exec.prune.Check = null,
    check_arena: std.heap.ArenaAllocator,
    /// If only those are wanted
    ends: ?Ends,

    fn next(self: *TableReader, ctx: *exec.Context, max_rows: usize) exec.Error!?exec.Reader.Rows {
        self.release();
        while (true) {
            if (self.current == .none and !try self.openNext(ctx)) return null;
            if (self.ends) |*ends| if (self.current == .parquet and self.current.parquet.reader == null) {
                const p = &self.current.parquet;
                if (p.group < p.file.row_groups.len) if (try ends.of(&p.file, p.columns, p.group, max_rows)) |two| {
                    _ = nextGroup(self.counts, &p.file, p.columns, null, p.group);
                    p.group += 1;
                    return .{ .columns = try self.filler.fill(self.table, p.shape, self.positions, self.index - 1, two, 2), .length = 2 };
                };
            };
            const found = self.read(max_rows) catch |err| return self.failed(ctx, err);
            const batch = found orelse {
                self.closeFile();
                continue;
            };
            self.batch = batch;
            // Parquet files give only what is asked for
            const shape, const from = if (self.current == .parquet) .{ self.current.parquet.shape, batch.columns } else blk: {
                for (self.columns, self.shape.positions) |*column, position| column.* = batch.columns[position];
                break :blk .{ self.shape, self.columns };
            };
            const columns = try self.filler.fill(self.table, shape, self.positions, self.index - 1, from, batch.length);
            return .{ .columns = columns, .length = batch.length };
        }
    }

    fn read(self: *TableReader, max_rows: usize) !?*columnar.Batch {
        switch (self.current) {
            .none => unreachable,
            .parquet => |*p| while (true) {
                if (p.reader == null) {
                    p.group = nextGroup(self.counts, &p.file, p.columns, self.own_check, p.group);
                    if (p.group == p.file.row_groups.len) return null;
                    p.reader = try openGroup(self.counts, self.gpa, &p.file, p.columns, self.own_check, p.group, &p.late);
                    p.group += 1;
                    if (p.reader == null) continue;
                }
                if (try p.reader.?.next(max_rows)) |batch| return batch;
                p.reader.?.deinit();
                p.reader = null;
            },
            .markdown => |*m| return m.next(),
            inline .csv, .json => |*reader| return reader.next(max_rows),
        }
    }

    /// False after the last file
    fn openNext(self: *TableReader, ctx: *exec.Context) exec.Error!bool {
        const t = self.table;
        try ctx.check();
        if (t.kind == .markdown) {
            if (self.index > 0) return false;
            self.index = 1;
            const pages = t.pages;
            const source = markdown.Source.open(self.gpa, pages.place.store, pages.place.pattern, .{
                .zone = t.files.zone,
                .path_prefix = pages.place.base,
                .schema = pages.schema,
            }) catch |err| return self.failed(ctx, err);
            self.current = .{ .markdown = source };
            return true;
        }
        const file = while (self.index < t.list.len) {
            const file = t.list[self.index];
            self.index += 1;
            _ = self.check_arena.reset(.retain_capacity);
            self.own_check = try self.shape.settle(self.check_arena.allocator(), self.check, file);
            if (self.own_check == null or self.own_check.? != .never) break file;
            Counts.add(self.counts, .files_skipped, 1);
        } else return false;
        self.object = openCounted(self.gpa, file, self.counts) catch |err| return self.failed(ctx, err);
        const object = self.object.?;
        switch (t.kind) {
            .iceberg => unreachable,
            .parquet => {
                var opened = try openParquet(self.gpa, ctx, t, file, object, self.shape.positions);
                const shape = self.shape.of(self.gpa, opened) catch |err| {
                    if (opened.places) |all| self.gpa.free(all);
                    self.gpa.free(opened.columns);
                    opened.file.deinit();
                    return err;
                };
                self.current = .{ .parquet = .{ .file = opened.file, .columns = opened.columns, .shape = shape } };
                if (opened.places != null) self.own_check = try shape.settle(self.check_arena.allocator(), self.check, file);
            },
            .csv => {
                // Not in one step: a failure would leave the tag without a reader
                const reader = textfile.csv.Reader.open(self.gpa, object, t.csv) catch |err| return self.failed(ctx, err);
                self.current = .{ .csv = reader };
            },
            .json => {
                // Not in one step: a failure would leave the tag without a reader
                const reader = textfile.json.Reader.open(self.gpa, object, t.json) catch |err| return self.failed(ctx, err);
                self.current = .{ .json = reader };
            },
            .markdown => unreachable,
        }
        return true;
    }

    fn failed(self: *TableReader, ctx: *exec.Context, err: anyerror) exec.Error {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {},
        }
        const path = if (self.table.kind == .markdown) self.table.pages.place.pattern else self.table.list[self.index - 1].path;
        if (err == error.TooManyRejects) switch (self.current) {
            inline .csv, .json => |*reader| {
                const list = reader.rejects.list.items;
                const reject = list[list.len - 1];
                return ctx.fail(nowhere, "{s}, line {d}{s}{s}: {s}", .{
                    path,
                    reject.line,
                    if (reject.column != null) ", column " else "",
                    if (reject.column) |c| self.table.file_columns[c].name else "",
                    reasonText(reject.reason),
                });
            },
            else => {},
        };
        if (self.current == .parquet) if (self.current.parquet.reader) |r| if (r.failed) |column| {
            return ctx.fail(nowhere, "{s}, column {s}: {s}", .{ path, column, describe(err) });
        };
        return ctx.fail(nowhere, "{s}: {s}", .{ path, describe(err) });
    }

    fn release(self: *TableReader) void {
        if (self.batch) |batch| batch.release();
        self.batch = null;
    }

    fn closeFile(self: *TableReader) void {
        switch (self.current) {
            .none => {},
            .parquet => |*p| {
                if (p.reader) |*reader| reader.deinit();
                OpenParquet.free(self.gpa, p.columns, p.shape, self.shape);
                p.file.deinit();
            },
            inline else => |*reader| reader.deinit(),
        }
        self.current = .none;
        if (self.object) |object| object.close();
        self.object = null;
    }

    fn nextRows(context: *anyopaque, ctx: *exec.Context, max_rows: usize) exec.Error!?exec.Reader.Rows {
        const self: *TableReader = @ptrCast(@alignCast(context));
        return self.next(ctx, max_rows);
    }

    fn close(context: *anyopaque) void {
        const self: *TableReader = @ptrCast(@alignCast(context));
        self.release();
        self.closeFile();
        self.shape.deinit(self.gpa);
        self.filler.arena.deinit();
        self.check_arena.deinit();
        if (self.ends) |*ends| ends.arena.deinit();
        self.gpa.free(self.columns);
        self.gpa.destroy(self);
    }
};

/// Opens a file, and counts what is read of it
fn openCounted(gpa: Allocator, file: File, counts: ?*Counts) !storage.Object {
    const object = try file.store.open(file.key);
    const to = counts orelse return object;
    errdefer object.close();
    const Counted = struct {
        gpa: Allocator,
        object: storage.Object,
        counts: *Counts,
        /// Bytes of the cache that were counted
        cached: std.atomic.Value(u64) = .init(0),

        fn read(context: *anyopaque, ranges: []const storage.Range) storage.Error!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            for (ranges) |r| self.counts.add(.fetched, r.buffer.len);
            try self.object.read(ranges);
            const now = self.object.cached();
            self.counts.add(.cached, now -| self.cached.fetchMax(now, .monotonic));
        }
        fn close(context: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            self.object.close();
            self.gpa.destroy(self);
        }
    };
    const self = try gpa.create(Counted);
    self.* = .{ .gpa = gpa, .object = object, .counts = to };
    to.add(.files, 1);
    to.add(.size, object.size);
    return .{ .context = self, .vtable = &.{ .read = Counted.read, .close = Counted.close }, .size = object.size, .etag = object.etag };
}

/// The first row group from `first` on that may have a row that is wanted
fn nextGroup(counts: ?*Counts, file: *const parquet.File, columns: []const usize, check: ?exec.prune.Check, first: usize) usize {
    const Group = struct {
        file: *const parquet.File,
        columns: []const usize,
        index: usize,

        pub fn facts(g: @This(), column: usize) exec.prune.Facts {
            const f = g.file.facts(g.index, g.columns[column]);
            return .{ .rows = f.rows, .nulls = f.nulls, .bounds = f.bounds };
        }
    };
    var i = first;
    while (i < file.row_groups.len) : (i += 1) {
        const wanted = if (check) |c| exec.prune.mayBeTrue(c, Group{ .file = file, .columns = columns, .index = i }) else true;
        if (counts) |p| {
            _ = p.groups.fetchAdd(1, .monotonic);
            if (!wanted) _ = p.groups_skipped.fetchAdd(1, .monotonic);
        }
        if (wanted) break;
    }
    return i;
}

/// What bounds and bloom filters say about a row group. A filter is read when it is
/// asked for.
const Filters = struct {
    arena: Allocator,
    file: *const parquet.File,
    columns: []const usize,
    group: usize,
    /// For each column null until it was looked for
    found: []?(?parquet.File.Filter),
    bytes: u64 = 0,
    failed: ?parquet.Error = null,

    pub fn facts(f: *Filters, column: usize) exec.prune.Facts {
        const x = f.file.facts(f.group, f.columns[column]);
        return .{ .rows = x.rows, .nulls = x.nulls, .bounds = x.bounds };
    }

    pub fn mayHave(f: *Filters, column: usize, value: Value) bool {
        if (f.failed != null) return true;
        if (f.found[column] == null) {
            // One that is large beside the data does not pay
            var most: u64 = 0;
            for (f.columns) |c| for (f.file.row_groups[f.group].columns[f.file.columns[c].first_leaf..][0..f.file.columns[c].leaf_count]) |chunk| {
                if (chunk.meta_data) |m| most +|= std.math.cast(u64, m.total_compressed_size) orelse 0;
            };
            f.found[column] = f.file.filter(f.arena, f.group, f.columns[column], most / 2) catch |err| {
                f.failed = err;
                return true;
            };
            if (f.found[column].?) |filter| f.bytes += filter.blocks.len;
        }
        const filter = f.found[column].? orelse return true;
        return filter.mayHave(value);
    }
};

/// Reads the columns of the condition first. The pages of the others are fetched
/// only if they have a row that meets it.
const Late = struct {
    /// Of a file. Off after a row group in which it left out little.
    const State = std.atomic.Value(bool);
    /// Rows between two that are wanted. A jump over fewer costs more than they do.
    const least_gap = 1024;

    /// Those to read first, by their place in `columns`. Null if that cannot pay.
    fn columnsFor(arena: Allocator, file: *const parquet.File, columns: []const usize, check: exec.prune.Check, group: usize, state: *State) Allocator.Error!?[]const usize {
        if (!state.load(.monotonic)) return null;
        var which: std.ArrayList(usize) = .empty;
        try exec.prune.columnsOf(arena, check, &which);
        var first: u64 = 0;
        var others: u64 = 0;
        for (columns, 0..) |c, i| {
            const from = file.columns[c];
            const sum = if (std.mem.indexOfScalar(usize, which.items, i) != null) &first else &others;
            for (file.row_groups[group].columns[from.first_leaf..][0..from.leaf_count]) |chunk| {
                const meta = chunk.meta_data orelse return null;
                sum.* +|= std.math.cast(u64, meta.total_compressed_size) orelse return null;
            }
        }
        return if (first > 0 and others > first) which.items else null;
    }

    fn select(arena: Allocator, first: *parquet.RowGroup, count: usize, which: []const usize, check: exec.prune.Check, rows: []const parquet.Range, state: *State) Allocator.Error![]const parquet.Range {
        const arrays = try arena.alloc(Array, count);
        var out: std.ArrayList(parquet.Range) = .empty;
        var before: u64 = 0;
        var after: u64 = 0;
        for (rows) |range| {
            before += range.to - range.from;
            const start = out.items.len;
            var at = range.from;
            while (at < range.to) {
                // What is wrong is said when all columns are read
                const next = first.next(8192) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else rows;
                const batch = next orelse return rows;
                defer batch.release();
                for (which, batch.columns) |w, a| arrays[w] = a;
                for (at.., 0..batch.length) |row, i| {
                    if (!exec.prune.mayMeet(check, arrays, i)) continue;
                    if (out.items.len > start and row - out.items[out.items.len - 1].to < least_gap) {
                        out.items[out.items.len - 1].to = row + 1;
                    } else try out.append(arena, .{ .from = row, .to = row + 1 });
                }
                at += batch.length;
            }
            for (out.items[start..]) |r| after += r.to - r.from;
        }
        if (after > before / 2) state.store(false, .monotonic);
        return out.items;
    }
};

/// The rows of a group that may be wanted. Null if its bloom filters or the page
/// index say that there are none.
fn openGroup(counts: ?*Counts, gpa: Allocator, file: *const parquet.File, columns: []const usize, check: ?exec.prune.Check, group: usize, late: *Late.State) parquet.Error!?parquet.RowGroup {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var options: parquet.File.Options = .{ .columns = columns };
    // Both are used until the last pages are fetched, at the end
    var index: parquet.Index = undefined;
    var first: ?parquet.RowGroup = null;
    defer if (first) |*f| f.deinit();
    if (check) |c| {
        // Filters first, as they may do away with the whole group
        var filters: Filters = .{ .arena = arena, .file = file, .columns = columns, .group = group, .found = try arena.alloc(?(?parquet.File.Filter), columns.len) };
        @memset(filters.found, null);
        const wanted = exec.prune.mayBeTrue(c, &filters);
        if (counts) |p| {
            _ = p.bytes.fetchAdd(filters.bytes, .monotonic);
            if (!wanted) _ = p.groups_filtered.fetchAdd(1, .monotonic);
        }
        if (filters.failed) |err| return err;
        if (!wanted) return null;
    }
    if (check) |c| if (try parquet.Index.open(arena, file, group, columns)) |found| {
        index = found;
        const Wanted = struct {
            check: exec.prune.Check,

            const Page = struct {
                index: *const parquet.Index,
                row: u64,
                pub fn facts(p: @This(), column: usize) exec.prune.Facts {
                    const f = p.index.facts(column, p.row);
                    return .{ .rows = f.rows, .nulls = f.nulls, .bounds = f.bounds };
                }
            };
            pub fn may(w: @This(), i: *const parquet.Index, row: u64) bool {
                return exec.prune.mayBeTrue(w.check, Page{ .index = i, .row = row });
            }
        };
        var rows = try index.select(arena, Wanted{ .check = c });
        const before = rows;
        if (rows.len > 0) if (try Late.columnsFor(arena, file, columns, c, group, late)) |which| {
            const part = try index.part(arena, which);
            first = try file.rowGroup(gpa, group, .{ .columns = part.positions, .some = .{ .index = &part, .rows = rows } });
            if (counts) |p| _ = p.bytes.fetchAdd(first.?.bytes, .monotonic);
            rows = try Late.select(arena, &first.?, columns.len, which, c, before, late);
        };
        if (counts) |p| {
            _ = p.bytes.fetchAdd(index.bytes, .monotonic);
            _ = p.rows.fetchAdd(index.rows, .monotonic);
            var left = index.rows;
            for (rows) |r| left -= r.to - r.from;
            _ = p.rows_skipped.fetchAdd(left, .monotonic);
        }
        if (rows.len == 0) return null;
        if (first != null or rows.len > 1 or rows[0].from > 0 or rows[0].to < index.rows) options.some = .{ .index = &index, .rows = rows, .earlier = if (first) |*f| f else null };
    };
    const out = try file.rowGroup(gpa, group, options);
    if (counts) |p| _ = p.bytes.fetchAdd(out.bytes, .monotonic);
    return out;
}

/// Where the columns at `positions` of the table are in a file
const OpenParquet = struct {
    file: parquet.File,
    /// Of those that it has
    columns: []usize,
    /// For each position, if the file does not have them all
    places: ?[]const Place,

    fn free(gpa: Allocator, columns: []const usize, own: Shape, shape: Shape) void {
        if (own.places) |all| if (shape.places == null or all.ptr != shape.places.?.ptr) gpa.free(all);
        gpa.free(columns);
    }
};

fn openParquet(gpa: Allocator, ctx: *exec.Context, t: *const Table, file: File, object: storage.Object, positions: []const usize) exec.Error!OpenParquet {
    var columns: std.ArrayList(usize) = try .initCapacity(gpa, positions.len);
    defer columns.deinit(gpa);
    var opened = parquet.File.openAs(gpa, object, t.parquet) catch |err| return unreadable(ctx, file, null, err);
    errdefer opened.deinit();
    // One that was added to the table later may have none
    const ids = for (opened.columns) |column| {
        if (column.id != null) break t.ids;
    } else null;
    if (ids == null and opened.columns.len != t.file_columns.len) return ctx.fail(nowhere, "{s} has {d} columns, but {s} has {d}", .{ file.path, opened.columns.len, t.list[0].path, t.file_columns.len });
    const mapped = try gpa.alloc(Place, positions.len);
    defer gpa.free(mapped);
    for (mapped, positions) |*place, position| {
        const wanted = t.file_columns[position];
        const at = for (opened.columns, 0..) |column, i| {
            if (if (ids) |all| column.id == all[position] else std.mem.eql(u8, column.name, wanted.name)) break i;
        } else {
            if (ids == null) return ctx.fail(nowhere, "{s} has no column {s}, but {s} has", .{ file.path, wanted.name, t.list[0].path });
            if (!wanted.nullable) return ctx.fail(nowhere, "{s} has no values for the column {s}, which needs them", .{ file.path, wanted.name });
            place.* = .absent;
            continue;
        };
        const node = opened.columns[at].node catch |err| return unreadable(ctx, file, null, err);
        if (!node.type.eql(wanted.type) or (node.nullable and !wanted.nullable)) return ctx.fail(nowhere, "the column {s} has another type in {s} than in {s}", .{ wanted.name, file.path, t.list[0].path });
        place.* = .{ .file = columns.items.len };
        columns.appendAssumeCapacity(at);
    }
    const own: ?[]const Place = if (columns.items.len < positions.len) try gpa.dupe(Place, mapped) else null;
    errdefer if (own) |all| gpa.free(all);
    return .{ .file = opened, .columns = try columns.toOwnedSlice(gpa), .places = own };
}

fn unreadable(ctx: *exec.Context, file: File, column: ?[]const u8, err: anyerror) exec.Error {
    switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => {},
    }
    if (column) |c| return ctx.fail(nowhere, "{s}, column {s}: {s}", .{ file.path, c, describe(err) });
    return ctx.fail(nowhere, "{s}: {s}", .{ file.path, describe(err) });
}

/// The row groups of Parquet files for several threads. The files are opened one
/// after the other, each when a thread needs it.
const Pieces = struct {
    gpa: Allocator,
    table: *const Table,
    positions: []const usize,
    check: ?exec.prune.Check,
    counts: ?*Counts,
    only_ends: bool,
    shape: Shape,
    mutex: std.Io.Mutex = .init,
    /// The next row group, and its file
    group: usize = 0,
    index: usize = 0,
    current: ?*Opened = null,

    /// Closed by the last that uses it
    const Opened = struct {
        gpa: Allocator,
        object: storage.Object,
        file: parquet.File,
        columns: []usize,
        shape: Shape,
        /// Whether only this file has it
        has_shape: bool,
        check: ?exec.prune.Check,
        late: Late.State = .init(true),
        /// Has the condition
        arena: std.heap.ArenaAllocator,
        users: std.atomic.Value(usize) = .init(1),

        fn release(o: *Opened) void {
            if (o.users.fetchSub(1, .acq_rel) > 1) return;
            o.file.deinit();
            o.object.close();
            o.gpa.free(o.columns);
            if (o.has_shape) o.gpa.free(o.shape.places.?);
            o.arena.deinit();
            o.gpa.destroy(o);
        }
    };
    const Piece = struct { opened: *Opened, index: usize, group: usize };

    fn split(context: *const anyopaque, ctx: *exec.Context, request: exec.Source.Request) exec.Error!exec.Split {
        const t: *const Table = @ptrCast(@alignCast(context));
        const gpa = ctx.allocator();
        const shape: Shape = try .init(gpa, t, request.positions);
        const self = gpa.create(Pieces) catch |err| {
            shape.deinit(gpa);
            return err;
        };
        self.* = .{ .gpa = gpa, .table = t, .positions = request.positions, .check = request.check, .counts = request.counts, .only_ends = request.only_ends, .shape = shape };
        errdefer close(self);
        // Only the number of files is known of more than one
        var orders: u64 = @as(u64, t.list.len) << 32;
        if (t.list.len == 1) {
            self.current = try self.open(ctx, 0);
            orders = if (self.current) |o| o.file.row_groups.len else 0;
        }
        return .{ .context = self, .vtable = &.{ .reader = reader, .close = close }, .orders = orders };
    }

    /// Null if no row of the file is wanted
    fn open(self: *Pieces, ctx: *exec.Context, index: usize) exec.Error!?*Opened {
        const file = self.table.list[index];
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        errdefer arena.deinit();
        var check = try self.shape.settle(arena.allocator(), self.check, file);
        if (check != null and check.? == .never) {
            Counts.add(self.counts, .files_skipped, 1);
            arena.deinit();
            return null;
        }
        const object = openCounted(self.gpa, file, self.counts) catch |err| return unreadable(ctx, file, null, err);
        errdefer object.close();
        var opened = try openParquet(self.gpa, ctx, self.table, file, object, self.shape.positions);
        const shape = self.shape.of(self.gpa, opened) catch |err| {
            if (opened.places) |all| self.gpa.free(all);
            self.gpa.free(opened.columns);
            opened.file.deinit();
            return err;
        };
        errdefer {
            OpenParquet.free(self.gpa, opened.columns, shape, self.shape);
            opened.file.deinit();
        }
        if (opened.places != null) {
            check = try shape.settle(arena.allocator(), self.check, file);
            if (check != null and check.? == .never) {
                Counts.add(self.counts, .files_skipped, 1);
                OpenParquet.free(self.gpa, opened.columns, shape, self.shape);
                opened.file.deinit();
                object.close();
                arena.deinit();
                return null;
            }
        }
        const o = try self.gpa.create(Opened);
        o.* = .{ .gpa = self.gpa, .object = object, .file = opened.file, .columns = opened.columns, .shape = shape, .has_shape = opened.places != null, .check = check, .arena = arena };
        return o;
    }

    /// The caller releases the file.
    fn take(self: *Pieces, ctx: *exec.Context) exec.Error!?Piece {
        const io = ctx.io.?;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.index < self.table.list.len) {
            if (self.current == null) {
                ctx.order = @as(u64, self.index) << 32;
                self.current = try self.open(ctx, self.index) orelse {
                    self.index += 1;
                    continue;
                };
            }
            const o = self.current.?;
            self.group = nextGroup(self.counts, &o.file, o.columns, o.check, self.group);
            if (self.group < o.file.row_groups.len) {
                defer self.group += 1;
                _ = o.users.fetchAdd(1, .monotonic);
                return .{ .opened = o, .index = self.index, .group = self.group };
            }
            o.release();
            self.current = null;
            self.group = 0;
            self.index += 1;
        }
        return null;
    }

    fn reader(context: *anyopaque, ctx: *exec.Context) exec.Error!exec.Reader {
        const self: *Pieces = @ptrCast(@alignCast(context));
        const r = try ctx.allocator().create(PieceReader);
        r.* = .{ .gpa = ctx.allocator(), .pieces = self, .filler = .{ .arena = .init(ctx.allocator()) }, .ends = .{ .arena = .init(ctx.allocator()) } };
        return .{ .context = r, .vtable = &.{ .next = PieceReader.next, .close = PieceReader.close } };
    }

    fn close(context: *anyopaque) void {
        const self: *Pieces = @ptrCast(@alignCast(context));
        if (self.current) |o| o.release();
        self.shape.deinit(self.gpa);
        self.gpa.destroy(self);
    }
};

const PieceReader = struct {
    gpa: Allocator,
    pieces: *Pieces,
    piece: ?Pieces.Piece = null,
    rows: ?parquet.RowGroup = null,
    batch: ?*columnar.Batch = null,
    filler: Filler,
    ends: Ends,

    fn next(context: *anyopaque, ctx: *exec.Context, max_rows: usize) exec.Error!?exec.Reader.Rows {
        const self: *PieceReader = @ptrCast(@alignCast(context));
        if (self.batch) |batch| batch.release();
        self.batch = null;
        while (true) {
            if (self.piece == null) self.piece = try self.pieces.take(ctx) orelse return null;
            const p = self.piece.?;
            const file = self.pieces.table.list[p.index];
            const order = (@as(u64, p.index) << 32) + p.group;
            ctx.order = order;
            if (self.rows == null) {
                try ctx.check();
                if (self.pieces.only_ends) if (try self.ends.of(&p.opened.file, p.opened.columns, p.group, max_rows)) |two| {
                    const columns = try self.filler.fill(self.pieces.table, p.opened.shape, self.pieces.positions, p.index, two, 2);
                    // Its memory is not that of the file
                    self.done();
                    return .{ .columns = columns, .length = 2, .order = order };
                };
                self.rows = openGroup(self.pieces.counts, self.gpa, &p.opened.file, p.opened.columns, p.opened.check, p.group, &p.opened.late) catch |err| return unreadable(ctx, file, null, err);
                if (self.rows == null) {
                    self.done();
                    continue;
                }
            }
            self.batch = self.rows.?.next(max_rows) catch |err| return unreadable(ctx, file, self.rows.?.failed, err);
            if (self.batch) |batch| {
                const columns = try self.filler.fill(self.pieces.table, p.opened.shape, self.pieces.positions, p.index, batch.columns, batch.length);
                return .{ .columns = columns, .length = batch.length, .order = order };
            }
            self.done();
        }
    }

    fn done(self: *PieceReader) void {
        if (self.rows) |*rows| rows.deinit();
        self.rows = null;
        if (self.piece) |p| p.opened.release();
        self.piece = null;
    }

    fn close(context: *anyopaque) void {
        const self: *PieceReader = @ptrCast(@alignCast(context));
        if (self.batch) |batch| batch.release();
        self.done();
        self.filler.arena.deinit();
        self.ends.arena.deinit();
        self.gpa.destroy(self);
    }
};

const nowhere = @import("sql").Span{ .start = 0, .end = 0 };

fn reasonText(reason: textfile.Reason) []const u8 {
    return switch (reason) {
        .unterminated_quote => "a quote is never closed",
        .text_after_quote => "there is text after a closing quote",
        .too_few_fields => "there are too few fields",
        .too_many_fields => "there are too many fields",
        .too_long => "the row is too long",
        .invalid_json => "this is no JSON",
        .not_an_object => "this is JSON, but no object",
        .too_deep => "the JSON has too many levels",
        .duplicate_key => "a key is there twice",
        .unknown_key => "a key is no column",
        .invalid_unicode => "the text is not UTF-8",
        .invalid_value => "the value does not fit the type of its column",
        .out_of_range => "the value is too large for the type of its column",
        .unexpected_null => "a value is missing",
    };
}

fn open(context: *const anyopaque, ctx: *exec.Context, request: exec.Source.Request) exec.Error!exec.Reader {
    const t: *const Table = @ptrCast(@alignCast(context));
    const gpa = ctx.allocator();
    const self = try gpa.create(TableReader);
    errdefer gpa.destroy(self);
    const shape: Shape = try .init(gpa, t, request.positions);
    errdefer shape.deinit(gpa);
    self.* = .{ .gpa = gpa, .table = t, .positions = request.positions, .check = request.check, .counts = request.counts, .columns = try gpa.alloc(Array, shape.positions.len), .shape = shape, .filler = .{ .arena = .init(gpa) }, .check_arena = .init(gpa), .ends = if (request.only_ends) .{ .arena = .init(gpa) } else null };
    return .{ .context = self, .vtable = &.{ .next = TableReader.nextRows, .close = TableReader.close } };
}
