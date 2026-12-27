const std = @import("std");
const columnar = @import("columnar");
const exec = @import("exec");
const iceberg = @import("iceberg");
const markdown = @import("markdown");
const parquet = @import("parquet");
const plan = @import("plan");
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
            error.Refused => return null,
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
};

/// All that is known of a table before it is read. It lives in the arena of the
/// plan.
const Table = struct {
    files: *Files,
    kind: Kind,
    list: []const File = &.{},
    columns: []const Field = &.{},
    parquet: parquet.File.OpenOptions = .{},
    csv: textfile.csv.Options = .{},
    json: textfile.json.Options = .{},
    /// Pattern and schema of the Markdown files
    pages: struct { place: places.Place, schema: markdown.source.Schema } = undefined,
    source: exec.Source = undefined,
};

/// Finds out what a table function means.
const Look = struct {
    files: *Files,
    arena: Allocator,
    message: []const u8 = "",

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
            t.kind = .parquet;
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
        if (whyOnlyHere(t, paths[0].bytes)) |why| look.files.only_here = why;
        t.source = .{ .context = t, .open = open, .split = if (t.kind == .parquet) Pieces.split else null };
        return .{ .name = if (request.name != null) shown else paths[0].bytes, .columns = t.columns, .source = &t.source };
    }

    /// Null if another engine finds the same table at this path
    fn whyOnlyHere(t: *const Table, path: []const u8) ?[]const u8 {
        if (t.kind != .parquet or t.list.len != 1 or !std.mem.eql(u8, t.list[0].path, path)) return "it reads a table from one Parquet file";
        if (std.mem.indexOf(u8, path, "://") != null) return "it reads local files only";
        for (t.columns) |c| switch (c.type) {
            .boolean, .int8, .int16, .int32, .int64, .float64, .date, .timestamp, .string => {},
            .decimal => |d| if (d.precision > 18) return "a file has decimals of more than 18 digits",
            else => return "a file has a column of a type that it reads differently, or not at all",
        };
        return null;
    }

    fn setOption(look: *Look, t: *Table, shown: []const u8, name: []const u8, value: Value) Error!void {
        if (t.kind == .parquet and std.ascii.eqlIgnoreCase(name, "binary_as_string")) {
            t.parquet.binary_as_string = if (value == .boolean) value.boolean else return look.refuse("binary_as_string is true or false", .{});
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
            return look.failed(path, err);
        };
        defer opened.deinit();
        const columns = try arena.alloc(Field, opened.columns.len);
        for (columns, opened.columns) |*out, column| {
            out.* = .{ .name = try arena.dupe(u8, column.name), .type = try column.type.dupe(arena), .nullable = column.nullable };
        }
        t.columns = columns;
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
        error.UnsupportedVersion => "this Iceberg format version is not supported yet",
        error.UnsupportedDeletes => "Iceberg delete files are not supported yet",
        error.UnsupportedFormat => "Iceberg data files other than Parquet are not supported yet",
        error.UnsupportedType => "this Iceberg column type is not supported yet",
        error.MissingFile => "an Iceberg metadata or data file is missing",
        error.TooLong => "the Iceberg metadata is too large",
        error.Corrupt => "the Iceberg metadata is damaged",
        error.Unsupported => "this Iceberg metadata is not supported yet",
        else => null,
    };
}

// Reading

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
        parquet: struct { file: parquet.File, columns: []usize, group: usize = 0, reader: ?parquet.RowGroup = null },
        csv: textfile.csv.Reader,
        json: textfile.json.Reader,
        markdown: markdown.Source,
    } = .none,
    batch: ?*columnar.Batch = null,
    columns: []Array,

    fn next(self: *TableReader, ctx: *exec.Context, max_rows: usize) exec.Error!?exec.Reader.Rows {
        self.release();
        while (true) {
            if (self.current == .none and !try self.openNext(ctx)) return null;
            const found = self.read(max_rows) catch |err| return self.failed(ctx, err);
            const batch = found orelse {
                self.closeFile();
                continue;
            };
            self.batch = batch;
            const all = self.current != .parquet;
            for (self.columns, self.positions, 0..) |*column, position, i| column.* = batch.columns[if (all) position else i];
            return .{ .columns = self.columns, .length = batch.length };
        }
    }

    fn read(self: *TableReader, max_rows: usize) !?*columnar.Batch {
        switch (self.current) {
            .none => unreachable,
            .parquet => |*p| while (true) {
                if (p.reader == null) {
                    p.group = nextGroup(self.counts, &p.file, p.columns, self.check, p.group);
                    if (p.group == p.file.row_groups.len) return null;
                    p.reader = try openGroup(self.counts, self.gpa, &p.file, p.columns, self.check, p.group);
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
        if (self.index == t.list.len) return false;
        const file = t.list[self.index];
        self.index += 1;
        self.object = openCounted(self.gpa, file, self.counts) catch |err| return self.failed(ctx, err);
        const object = self.object.?;
        switch (t.kind) {
            .iceberg => unreachable,
            .parquet => {
                const opened = try openParquet(self.gpa, ctx, t, file, object, self.positions);
                self.current = .{ .parquet = .{ .file = opened.file, .columns = opened.columns } };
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
                    if (reject.column) |c| self.table.columns[c].name else "",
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
                self.gpa.free(p.columns);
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

        fn read(context: *anyopaque, ranges: []const storage.Range) storage.Error!void {
            const self: *@This() = @ptrCast(@alignCast(context));
            for (ranges) |r| self.counts.add(.fetched, r.buffer.len);
            return self.object.read(ranges);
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

/// The rows of a group that may be wanted. Null if its bloom filters or the page
/// index say that there are none.
fn openGroup(counts: ?*Counts, gpa: Allocator, file: *const parquet.File, columns: []const usize, check: ?exec.prune.Check, group: usize) parquet.Error!?parquet.RowGroup {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var options: parquet.File.Options = .{ .columns = columns };
    var index: parquet.Index = undefined;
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
        const rows = try index.select(arena, Wanted{ .check = c });
        if (counts) |p| {
            _ = p.bytes.fetchAdd(index.bytes, .monotonic);
            _ = p.rows.fetchAdd(index.rows, .monotonic);
            var left = index.rows;
            for (rows) |r| left -= r.to - r.from;
            _ = p.rows_skipped.fetchAdd(left, .monotonic);
        }
        if (rows.len == 0) return null;
        if (rows.len > 1 or rows[0].from > 0 or rows[0].to < index.rows) options.some = .{ .index = &index, .rows = rows };
    };
    const out = try file.rowGroup(gpa, group, options);
    if (counts) |p| _ = p.bytes.fetchAdd(out.bytes, .monotonic);
    return out;
}

/// Where the columns at `positions` of the table are in a file
const OpenParquet = struct { file: parquet.File, columns: []usize };

fn openParquet(gpa: Allocator, ctx: *exec.Context, t: *const Table, file: File, object: storage.Object, positions: []const usize) exec.Error!OpenParquet {
    const columns = try gpa.alloc(usize, positions.len);
    errdefer gpa.free(columns);
    var opened = parquet.File.openAs(gpa, object, t.parquet) catch |err| return unreadable(ctx, file, null, err);
    errdefer opened.deinit();
    if (opened.columns.len != t.columns.len) return ctx.fail(nowhere, "{s} has {d} columns, but {s} has {d}", .{ file.path, opened.columns.len, t.list[0].path, t.columns.len });
    for (columns, positions) |*c, position| {
        const wanted = t.columns[position];
        c.* = for (opened.columns, 0..) |column, i| {
            if (std.mem.eql(u8, column.name, wanted.name)) break i;
        } else return ctx.fail(nowhere, "{s} has no column {s}, but {s} has", .{ file.path, wanted.name, t.list[0].path });
        const node = opened.columns[c.*].node catch |err| return unreadable(ctx, file, null, err);
        if (!node.type.eql(wanted.type) or (node.nullable and !wanted.nullable)) return ctx.fail(nowhere, "the column {s} has another type in {s} than in {s}", .{ wanted.name, file.path, t.list[0].path });
    }
    return .{ .file = opened, .columns = columns };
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
        users: std.atomic.Value(usize) = .init(1),

        fn release(o: *Opened) void {
            if (o.users.fetchSub(1, .acq_rel) > 1) return;
            o.file.deinit();
            o.object.close();
            o.gpa.free(o.columns);
            o.gpa.destroy(o);
        }
    };
    const Piece = struct { opened: *Opened, index: usize, group: usize };

    fn split(context: *const anyopaque, ctx: *exec.Context, request: exec.Source.Request) exec.Error!exec.Split {
        const t: *const Table = @ptrCast(@alignCast(context));
        const gpa = ctx.allocator();
        const self = try gpa.create(Pieces);
        self.* = .{ .gpa = gpa, .table = t, .positions = request.positions, .check = request.check, .counts = request.counts };
        errdefer close(self);
        // Only the number of files is known of more than one
        var orders: u64 = @as(u64, t.list.len) << 32;
        if (t.list.len == 1) {
            self.current = try self.open(ctx, 0);
            orders = self.current.?.file.row_groups.len;
        }
        return .{ .context = self, .vtable = &.{ .reader = reader, .close = close }, .orders = orders };
    }

    fn open(self: *Pieces, ctx: *exec.Context, index: usize) exec.Error!*Opened {
        const file = self.table.list[index];
        const object = openCounted(self.gpa, file, self.counts) catch |err| return unreadable(ctx, file, null, err);
        errdefer object.close();
        const o = try self.gpa.create(Opened);
        errdefer self.gpa.destroy(o);
        const opened = try openParquet(self.gpa, ctx, self.table, file, object, self.positions);
        o.* = .{ .gpa = self.gpa, .object = object, .file = opened.file, .columns = opened.columns };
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
                self.current = try self.open(ctx, self.index);
            }
            const o = self.current.?;
            self.group = nextGroup(self.counts, &o.file, o.columns, self.check, self.group);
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
        r.* = .{ .gpa = ctx.allocator(), .pieces = self };
        return .{ .context = r, .vtable = &.{ .next = PieceReader.next, .close = PieceReader.close } };
    }

    fn close(context: *anyopaque) void {
        const self: *Pieces = @ptrCast(@alignCast(context));
        if (self.current) |o| o.release();
        self.gpa.destroy(self);
    }
};

const PieceReader = struct {
    gpa: Allocator,
    pieces: *Pieces,
    piece: ?Pieces.Piece = null,
    rows: ?parquet.RowGroup = null,
    batch: ?*columnar.Batch = null,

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
                self.rows = openGroup(self.pieces.counts, self.gpa, &p.opened.file, p.opened.columns, self.pieces.check, p.group) catch |err| return unreadable(ctx, file, null, err);
                if (self.rows == null) {
                    self.done();
                    continue;
                }
            }
            self.batch = self.rows.?.next(max_rows) catch |err| return unreadable(ctx, file, self.rows.?.failed, err);
            if (self.batch) |batch| return .{ .columns = batch.columns, .length = batch.length, .order = order };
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
    const self = try ctx.allocator().create(TableReader);
    errdefer ctx.allocator().destroy(self);
    self.* = .{ .gpa = ctx.allocator(), .table = t, .positions = request.positions, .check = request.check, .counts = request.counts, .columns = try ctx.allocator().alloc(Array, request.positions.len) };
    return .{ .context = self, .vtable = &.{ .next = TableReader.nextRows, .close = TableReader.close } };
}
