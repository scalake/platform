//! Runs SQL and writes what comes of it.

const std = @import("std");
const exec = @import("exec");
const plan = @import("plan");
const sql = @import("sql");
const columnar = @import("columnar");
const types = @import("types");
const storage = @import("storage");
const Files = @import("files").Files;
const dml = @import("dml.zig");
const output = @import("output.zig");
const terminal = @import("terminal.zig");
const scaup = @import("scaup.zig");
const width = @import("width.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;

pub const Outcome = enum { done, failed, cancelled };

pub const Session = struct {
    gpa: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    out: *Writer,
    err: *Writer,
    out_is_terminal: bool,
    err_is_terminal: bool,
    interactive: bool,
    format: output.Format,
    max_rows: usize = 100,
    /// The file for the rows of the next query
    export_to: ?[]const u8 = null,
    /// How many threads a query may use
    threads: usize = 1,
    /// What runs queries
    engine: scaup.Choice = .scalake,
    /// Bytes of memory that a query may use
    memory_limit: ?u64 = null,
    /// Where rows go that do not fit, and how many bytes at a time
    spill_dir: []const u8 = "/var/tmp",
    spill_quota: ?u64 = null,
    /// Of objects on S3
    cache: ?*storage.Cache = null,

    /// Runs all statements up to the first that fails.
    pub fn run(s: *Session, source: []const u8) Writer.Error!Outcome {
        var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena_state.deinit();
        const parsed = sql.parse(arena_state.allocator(), source) catch return s.fail("out of memory", .{});
        for (parsed.errors) |e| try s.explain(source, e);
        if (parsed.errors.len > 0) return .failed;
        if (s.export_to != null and !s.interactive and parsed.statements.len != 1) return s.fail("-o needs one query, and these are {d}", .{parsed.statements.len});
        for (parsed.statements) |statement| {
            const outcome = try s.one(arena_state.allocator(), source, statement);
            try s.out.flush();
            try s.err.flush();
            if (outcome != .done) return outcome;
        }
        return .done;
    }

    fn one(s: *Session, arena: Allocator, source: []const u8, statement: sql.ast.Statement) Writer.Error!Outcome {
        const started: Io.Timestamp = .now(s.io, .awake);
        var ctx: exec.Context = .init(s.gpa);
        defer ctx.deinit();
        ctx.cancel = &terminal.cancel;
        ctx.threads = s.threads;
        var spill: exec.Spill = .{ .io = s.io, .path = s.spill_dir };
        if (s.spill_quota) |bytes| spill.quota = bytes;
        if (s.memory_limit) |bytes| {
            ctx.memory_limit = std.math.cast(usize, bytes) orelse std.math.maxInt(usize);
            ctx.spill = &spill;
        }
        ctx.io = s.io;
        ctx.now = @intCast(@divFloor(Io.Timestamp.now(s.io, .real).toNanoseconds(), 1000));
        terminal.start();
        defer terminal.stop();
        var progress: Progress = .{ .session = s, .rows = &ctx.rows_read, .started = started };
        progress.start();
        defer progress.stop();

        s.rows(arena, source, statement, &ctx, &progress, started) catch |err| {
            progress.stop();
            switch (err) {
                error.WriteFailed => return error.WriteFailed,
                error.Canceled => {
                    try s.err.print("Cancelled after {f}\n", .{Seconds.since(started, s.io)});
                    return .cancelled;
                },
                error.Failed => try s.explain(source, ctx.fault.?),
                error.Reported => {},
                error.OutOfMemory => return s.fail("out of memory", .{}),
                error.SameNames => return s.fail("two columns have the same name, which this format does not allow: rename one with AS", .{}),
                error.UnsupportedType => return s.fail("Parquet has no type for a column of this query", .{}),
                else => return s.fail("cannot write the rows: {t}", .{err}),
            }
            return .failed;
        };
        return .done;
    }

    pub const WireTag = union(enum) {
        select: u64,
        insert: u64,
        explain: u64,
        create_table,
        update,
        delete,
        merge,
        create_view,
        drop_view,
        alter_table,
        optimize,
    };

    pub const WireSink = struct {
        ctx: *anyopaque,
        onColumns: *const fn (ctx: *anyopaque, columns: []const plan.logical.Column) error{SinkFailed}!void,
        onBatch: *const fn (ctx: *anyopaque, columns: []const plan.logical.Column, batch: *const columnar.Batch) error{SinkFailed}!void,
        onExplainLine: *const fn (ctx: *anyopaque, line: []const u8) error{SinkFailed}!void,
    };

    const RunError = exec.Error || output.Error || error{Reported};
    const WireRunError = RunError || error{SinkFailed};

    fn isWriteKind(kind: sql.ast.Statement.Kind) bool {
        return switch (kind) {
            .create_table, .insert, .update, .delete, .merge, .create_view, .drop, .alter_table, .optimize => true,
            else => false,
        };
    }

    pub fn describeStatement(s: *Session, arena: Allocator, source: []const u8, statement: sql.ast.Statement) Writer.Error!?[]const plan.logical.Column {
        const explains = statement.kind == .explain;
        const inner = if (explains) statement.kind.explain.statement.* else statement;
        if (isWriteKind(inner.kind)) {
            if (explains) {
                _ = try s.fail("EXPLAIN is for queries", .{});
                return null;
            }
            return &.{};
        }
        if (inner.kind != .query) {
            _ = try s.fail("only queries, CREATE TABLE, ALTER TABLE, INSERT, UPDATE, DELETE, MERGE, CREATE VIEW, DROP VIEW, OPTIMIZE and EXPLAIN can run yet", .{});
            return null;
        }
        var files: Files = .init(s.gpa, s.io, s.environ);
        defer files.deinit();
        files.places.cache = s.cache;
        const bound = plan.bind(arena, files.catalog(), inner.kind.query, .{}) catch |err| {
            _ = switch (err) {
                error.OutOfMemory => try s.fail("out of memory", .{}),
                error.CatalogFailed => try s.fail("the catalog does not answer", .{}),
            };
            return null;
        };
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                try s.explain(source, fault);
                return null;
            },
        };
        if (explains) {
            const cols = arena.alloc(plan.logical.Column, 1) catch {
                _ = try s.fail("out of memory", .{});
                return null;
            };
            cols[0] = .{ .id = 0, .name = "explain", .type = .string, .nullable = false };
            return cols;
        }
        return p.columns;
    }

    pub fn executeWire(s: *Session, arena: Allocator, source: []const u8, statement: sql.ast.Statement, sink: WireSink) (Writer.Error || error{SinkFailed})!?WireTag {
        const started: Io.Timestamp = .now(s.io, .awake);
        var ctx: exec.Context = .init(s.gpa);
        defer ctx.deinit();
        ctx.cancel = &terminal.cancel;
        ctx.threads = s.threads;
        var spill: exec.Spill = .{ .io = s.io, .path = s.spill_dir };
        if (s.spill_quota) |bytes| spill.quota = bytes;
        if (s.memory_limit) |bytes| {
            ctx.memory_limit = std.math.cast(usize, bytes) orelse std.math.maxInt(usize);
            ctx.spill = &spill;
        }
        ctx.io = s.io;
        ctx.now = @intCast(@divFloor(Io.Timestamp.now(s.io, .real).toNanoseconds(), 1000));
        terminal.start();
        defer terminal.stop();

        return s.wireRows(arena, source, statement, &ctx, started, sink) catch |err| {
            switch (err) {
                error.SinkFailed => return error.SinkFailed,
                error.WriteFailed => return error.WriteFailed,
                error.Canceled => try s.err.print("Cancelled after {f}\n", .{Seconds.since(started, s.io)}),
                error.Failed => try s.explain(source, ctx.fault.?),
                error.Reported => {},
                error.OutOfMemory => _ = try s.fail("out of memory", .{}),
                error.SameNames => _ = try s.fail("two columns have the same name, which this format does not allow: rename one with AS", .{}),
                error.UnsupportedType => _ = try s.fail("Parquet has no type for a column of this query", .{}),
                else => _ = try s.fail("cannot write the rows: {t}", .{err}),
            }
            return null;
        };
    }

    fn wireRows(s: *Session, arena: Allocator, source: []const u8, statement: sql.ast.Statement, ctx: *exec.Context, started: Io.Timestamp, sink: WireSink) WireRunError!WireTag {
        const explains = statement.kind == .explain;
        const inner = if (explains) statement.kind.explain.statement.* else statement;
        if (isWriteKind(inner.kind)) {
            if (explains) return ctx.fail(statement.span, "EXPLAIN is for queries", .{});
            const affected = try s.writeTable(arena, source, inner, ctx);
            return switch (inner.kind) {
                .create_table => .create_table,
                .insert => .{ .insert = affected },
                .update => .update,
                .delete => .delete,
                .merge => .merge,
                .create_view => .create_view,
                .drop => .drop_view,
                .alter_table => .alter_table,
                .optimize => .optimize,
                else => unreachable,
            };
        }
        if (inner.kind != .query) {
            return ctx.fail(statement.span, "only queries, CREATE TABLE, ALTER TABLE, INSERT, UPDATE, DELETE, MERGE, CREATE VIEW, DROP VIEW, OPTIMIZE and EXPLAIN can run yet", .{});
        }
        var files: Files = .init(s.gpa, s.io, s.environ);
        defer files.deinit();
        files.places.cache = s.cache;
        const bound = plan.bind(arena, files.catalog(), inner.kind.query, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.CatalogFailed => ctx.fail(statement.span, "the catalog does not answer", .{}),
        };
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                ctx.fault = fault;
                return error.Failed;
            },
        };
        if (explains) {
            var text: Writer.Allocating = .init(arena);
            if (statement.kind.explain.analyze) {
                ctx.analyze = true;
                var query: exec.Query = try .open(ctx, p);
                defer query.close();
                var count: u64 = 0;
                while (try query.next()) |chunk| count += chunk.length;
                plan.explain(&text.writer, query.plan) catch return error.OutOfMemory;
                text.writer.print("{f} in {f}\n", .{ Rows{ .n = count }, Seconds.since(started, s.io) }) catch return error.OutOfMemory;
            } else plan.explain(&text.writer, try exec.optimize(ctx, arena, p)) catch return error.OutOfMemory;
            const explain_cols = [_]plan.logical.Column{.{ .id = 0, .name = "explain", .type = .string, .nullable = false }};
            try sink.onColumns(sink.ctx, &explain_cols);
            const trimmed = std.mem.trimEnd(u8, text.written(), "\n");
            var line_count: u64 = 0;
            if (trimmed.len > 0) {
                var it = std.mem.splitScalar(u8, trimmed, '\n');
                while (it.next()) |line| {
                    try sink.onExplainLine(sink.ctx, line);
                    line_count += 1;
                }
            }
            return .{ .explain = line_count };
        }

        var query: Running = try s.start(arena, source[statement.span.start..statement.span.end], &files, ctx, p, statement.span);
        defer query.close();
        try sink.onColumns(sink.ctx, p.columns);
        var total: u64 = 0;
        while (try query.nextBatch(p.columns)) |batch| {
            defer batch.release();
            total += batch.length;
            try sink.onBatch(sink.ctx, p.columns, batch);
        }
        return .{ .select = total };
    }

    fn rows(s: *Session, arena: Allocator, source: []const u8, statement: sql.ast.Statement, ctx: *exec.Context, progress: *Progress, started: Io.Timestamp) RunError!void {
        const explains = statement.kind == .explain;
        const inner = if (explains) statement.kind.explain.statement.* else statement;
        if (isWriteKind(inner.kind)) {
            if (explains) return ctx.fail(statement.span, "EXPLAIN is for queries", .{});
            _ = try s.writeTable(arena, source, inner, ctx);
            return;
        }
        if (inner.kind != .query) {
            return ctx.fail(statement.span, "only queries, CREATE TABLE, ALTER TABLE, INSERT, UPDATE, DELETE, MERGE, CREATE VIEW, DROP VIEW, OPTIMIZE and EXPLAIN can run yet", .{});
        }
        var files: Files = .init(s.gpa, s.io, s.environ);
        defer files.deinit();
        files.places.cache = s.cache;
        const bound = plan.bind(arena, files.catalog(), inner.kind.query, .{}) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // Not from files, which say why
            error.CatalogFailed => ctx.fail(statement.span, "the catalog does not answer", .{}),
        };
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                ctx.fault = fault;
                return error.Failed;
            },
        };
        if (explains) {
            var text: Writer.Allocating = .init(arena);
            if (statement.kind.explain.analyze) {
                ctx.analyze = true;
                var query: exec.Query = try .open(ctx, p);
                defer query.close();
                var count: u64 = 0;
                while (try query.next()) |chunk| count += chunk.length;
                plan.explain(&text.writer, query.plan) catch return error.OutOfMemory;
                text.writer.print("{f} in {f}\n", .{ Rows{ .n = count }, Seconds.since(started, s.io) }) catch return error.OutOfMemory;
            } else plan.explain(&text.writer, try exec.optimize(ctx, arena, p)) catch return error.OutOfMemory;
            progress.stop();
            return width.writeSafe(s.out, text.written(), .lines);
        }

        const path = s.export_to;
        s.export_to = null;
        var query: Running = try s.start(arena, source[statement.span.start..statement.span.end], &files, ctx, p, statement.span);
        defer query.close();
        if (path) |to| return s.toFile(arena, &query, p.columns, to, progress, started);

        // Data must not steer the terminal. Table and JSON have no such characters.
        var text: Writer.Allocating = .init(s.gpa);
        defer text.deinit();
        const is_guarded = s.out_is_terminal and s.format == .csv;
        const to = if (is_guarded) &text.writer else s.out;
        var sink = try s.sinkOf(arena, s.format, to, p.columns);
        defer sink.deinit();
        while (!sink.isFull()) {
            const batch = try query.nextBatch(p.columns) orelse break;
            defer batch.release();
            if (s.out_is_terminal and sink != .table) progress.stop();
            try sink.write(batch);
            if (is_guarded) try guard(s.out, &text);
        }
        progress.stop();
        if (is_guarded) try guard(s.out, &text);
        const table = if (sink == .table) &sink.table else return;
        try table.draw(s.out, if (s.out_is_terminal) terminal.size().columns else null);
        if (table.more) try s.out.print("(first {f}", .{Rows{ .n = table.rows }}) else try s.out.print("({f}", .{Rows{ .n = table.rows }});
        if (s.interactive) try s.out.print(", {f}", .{Seconds.since(started, s.io)});
        try s.out.writeAll(")\n");
        if (table.more) try s.out.print("More rows exist. {s} 0 shows all.\n", .{if (s.interactive) ".rows" else "--rows"});
    }

    /// A query in one of the engines
    const Running = union(enum) {
        scalake: exec.Query,
        scaupdb: *scaup.Rows,

        fn nextBatch(r: *Running, columns: []const plan.logical.Column) exec.Error!?*columnar.Batch {
            return switch (r.*) {
                .scalake => |*q| q.nextBatch(columns),
                .scaupdb => |rows_| rows_.nextBatch(columns),
            };
        }
        fn close(r: *Running) void {
            switch (r.*) {
                .scalake => |*q| q.close(),
                .scaupdb => |rows_| rows_.close(),
            }
        }
    };

    fn start(s: *Session, arena: Allocator, text: []const u8, files: *const Files, ctx: *exec.Context, p: plan.Plan, span: sql.Span) RunError!Running {
        if (s.engine != .scalake) {
            const answer: scaup.Answer = if (files.only_here) |why| .{ .refused = why } else try scaup.run(ctx, arena, text, p);
            switch (answer) {
                .rows => |found| return .{ .scaupdb = found },
                .refused => |why| if (s.engine == .scaupdb) return ctx.fail(span, "scaupdb cannot run this query: {s}", .{why}),
            }
        }
        return .{ .scalake = try .open(ctx, p) };
    }

    fn writeTable(s: *Session, arena: Allocator, source: []const u8, statement: sql.ast.Statement, ctx: *exec.Context) RunError!u64 {
        var files: Files = .init(s.gpa, s.io, s.environ);
        defer files.deinit();
        files.places.cache = s.cache;
        const now_ms: i64 = @intCast(@divFloor(Io.Timestamp.now(s.io, .real).toNanoseconds(), 1_000_000));
        switch (statement.kind) {
            .create_table => |create| {
                if (create.name.len != 1) return ctx.fail(statement.span, "a table name of more than one part is not supported yet", .{});
                if (create.partitioned_by.len > 0) return ctx.fail(statement.span, "PARTITIONED BY is not supported yet", .{});
                if (create.temporary) return ctx.fail(statement.span, "TEMPORARY is not supported yet", .{});
                if (create.format) |format| if (!std.ascii.eqlIgnoreCase(format.text, "iceberg")) return ctx.fail(format.span, "only tables of Iceberg can be written yet", .{});
                if (create.constraints.len > 0) return ctx.fail(statement.span, "constraints are not supported yet", .{});
                if (create.query != null and create.columns.len > 0) return ctx.fail(statement.span, "columns and a query together are not supported yet", .{});
                var columns: std.ArrayList(types.DataType.Field) = .empty;
                if (create.query) |query| {
                    const bound = plan.bind(arena, files.catalog(), query, .{}) catch return error.OutOfMemory;
                    const p = switch (bound) {
                        .plan => |p| p,
                        .fault => |fault| {
                            ctx.fault = fault;
                            return error.Failed;
                        },
                    };
                    for (p.columns) |column| try columns.append(arena, .{ .name = column.name, .type = column.type, .nullable = column.nullable });
                    files.createTable(create.name[0].text, columns.items, now_ms) catch |err| {
                        if (err == error.TableExists and create.if_not_exists) return 0;
                        return failWrite(ctx, statement.span, err);
                    };
                    return s.insertQuery(arena, &files, create.name[0].text, query, false, ctx);
                }
                if (create.columns.len == 0) return ctx.fail(statement.span, "CREATE TABLE needs columns or a query", .{});
                for (create.columns) |column| {
                    if (column.default != null) return ctx.fail(column.name.span, "DEFAULT is not supported yet", .{});
                    if (column.generated != null) return ctx.fail(column.name.span, "GENERATED is not supported yet", .{});
                    if (column.constraints.len > 0) return ctx.fail(column.name.span, "constraints are not supported yet", .{});
                    const t = switch (plan.coerce.fromSql(arena, column.type) catch return error.OutOfMemory) {
                        .type => |t| t,
                        .unknown => |name| return ctx.fail(column.type.span, "{s} is not supported yet", .{name}),
                    };
                    switch (t) {
                        .list, .@"struct", .map => return ctx.fail(column.type.span, "a nested column is not supported yet", .{}),
                        else => {},
                    }
                    try columns.append(arena, .{ .name = column.name.text, .type = t, .nullable = !column.not_null });
                }
                files.createTable(create.name[0].text, columns.items, now_ms) catch |err| {
                    if (err == error.TableExists and create.if_not_exists) return 0;
                    return failWrite(ctx, statement.span, err);
                };
            },
            .insert => |insert| {
                if (insert.table.len != 1) return ctx.fail(statement.span, "a table name of more than one part is not supported yet", .{});
                try checkTable(arena, &files, insert.table[0], ctx);
                const query = insert.source orelse return ctx.fail(statement.span, "INSERT needs rows", .{});
                if (insert.columns.len == 0) return s.insertQuery(arena, &files, insert.table[0].text, query, insert.overwrite, ctx);
                const columns = try tableColumns(arena, &files, insert.table[0].text, ctx, statement.span);
                try checkNames(columns, insert.columns, ctx);
                const text = dml.insertSql(arena, columns, insert.columns, query) catch return ctx.fail(statement.span, "this INSERT is not supported yet", .{});
                errdefer pointAt(ctx, statement.span);
                const parsed = sql.parse(arena, text) catch return error.OutOfMemory;
                if (parsed.errors.len > 0 or parsed.statements.len != 1 or parsed.statements[0].kind != .query) return ctx.fail(statement.span, "this INSERT is not supported yet", .{});
                return s.insertQuery(arena, &files, insert.table[0].text, parsed.statements[0].kind.query, insert.overwrite, ctx);
            },
            .update => |update| {
                if (update.table.len != 1) return ctx.fail(statement.span, "a table name of more than one part is not supported yet", .{});
                if (update.from.len > 0) return ctx.fail(statement.span, "UPDATE FROM is not supported yet", .{});
                try checkTable(arena, &files, update.table[0], ctx);
                const columns = try tableColumns(arena, &files, update.table[0].text, ctx, statement.span);
                try checkSet(columns, update.set, ctx);
                const text = dml.updateSql(arena, update.table[0].text, update.alias, columns, update.set, update.where) catch return ctx.fail(statement.span, "this UPDATE is not supported yet", .{});
                try s.replaceFromSql(arena, &files, update.table[0].text, text, ctx, statement.span);
            },
            .delete => |delete| {
                if (delete.table.len != 1) return ctx.fail(statement.span, "a table name of more than one part is not supported yet", .{});
                if (delete.using.len > 0) return ctx.fail(statement.span, "DELETE USING is not supported yet", .{});
                try checkTable(arena, &files, delete.table[0], ctx);
                const text = dml.deleteSql(arena, delete.table[0].text, delete.alias, delete.where) catch return ctx.fail(statement.span, "this DELETE is not supported yet", .{});
                try s.replaceFromSql(arena, &files, delete.table[0].text, text, ctx, statement.span);
            },
            .merge => |merge| {
                if (merge.table.len != 1) return ctx.fail(statement.span, "a table name of more than one part is not supported yet", .{});
                try checkTable(arena, &files, merge.table[0], ctx);
                const columns = try tableColumns(arena, &files, merge.table[0].text, ctx, statement.span);
                for (merge.clauses) |clause| switch (clause.action) {
                    .update => |set| try checkSet(columns, set, ctx),
                    .insert => |new| try checkNames(columns, new.columns, ctx),
                    .nothing, .delete => {},
                };
                const check = dml.mergeCheckSql(arena, merge, columns) catch return ctx.fail(statement.span, "this MERGE is not supported yet", .{});
                if (try s.queryHasRows(arena, &files, check, ctx, statement.span)) return ctx.fail(statement.span, "MERGE matched more than one source row", .{});
                const text = dml.mergeSql(arena, merge, columns) catch return ctx.fail(statement.span, "this MERGE is not supported yet", .{});
                try s.replaceFromSql(arena, &files, merge.table[0].text, text, ctx, statement.span);
            },
            .create_view => {
                try createView(arena, &files, source, statement, now_ms, ctx);
            },
            .alter_table => {
                try s.alterTable(arena, &files, statement, now_ms, ctx);
            },
            .optimize => |opt| {
                if (opt.table.len != 1) return ctx.fail(opt.table[0].span, "a table name of more than one part is not supported yet", .{});
                if (opt.where != null) return ctx.fail(statement.span, "OPTIMIZE ... WHERE is not supported yet", .{});
                const name = opt.table[0];
                _ = files.compactTable(name.text, .{}, now_ms) catch |err| return switch (err) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.NoSuchTable => ctx.fail(name.span, "there is no table {s}", .{name.text}),
                    error.IsView => ctx.fail(name.span, "{s} is a view, and only tables can be optimized", .{name.text}),
                    error.Changed => ctx.fail(name.span, "the table {s} was changed by somebody else in the meantime", .{name.text}),
                    error.UnsupportedPartition => ctx.fail(statement.span, "partitioned tables cannot be compacted yet", .{}),
                    error.UnsupportedDeletes => ctx.fail(statement.span, "tables with delete files cannot be compacted yet", .{}),
                    error.UnsupportedVersion => ctx.fail(statement.span, "only Iceberg v2 tables can be compacted yet", .{}),
                    error.UnsupportedFormat => ctx.fail(statement.span, "only Parquet data files can be compacted yet", .{}),
                    error.UnsupportedType => ctx.fail(statement.span, "this column type is not supported yet", .{}),
                    error.SchemaMismatch => ctx.fail(statement.span, "the files do not match the table schema", .{}),
                    else => ctx.fail(statement.span, "cannot compact the table", .{}),
                };
            },
            .drop => |drop| {
                if (drop.what != .view) return ctx.fail(statement.span, "only DROP VIEW can run yet", .{});
                if (drop.cascade orelse false) return ctx.fail(statement.span, "CASCADE is not supported yet", .{});
                // Before the first is dropped
                for (drop.names) |path| {
                    try checkViewName(path, ctx);
                    const name = path[0];
                    const found = files.catalog().table(arena, &.{name.text}) catch return error.OutOfMemory;
                    if (found) |table| {
                        if (table.view == null) return ctx.fail(name.span, "{s} is a table", .{name.text});
                    } else if (!drop.if_exists) return ctx.fail(name.span, "there is no view {s}", .{name.text});
                }
                for (drop.names) |path| files.dropView(path[0].text) catch |err| switch (err) {
                    error.NoSuchView => if (!drop.if_exists) return ctx.fail(path[0].span, "there is no view {s}", .{path[0].text}),
                    error.IsTable => return ctx.fail(path[0].span, "{s} is a table", .{path[0].text}),
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return ctx.fail(path[0].span, "the view {s} cannot be dropped", .{path[0].text}),
                };
            },
            else => unreachable,
        }
        return 0;
    }

    fn createView(arena: Allocator, files: *Files, source: []const u8, statement: sql.ast.Statement, now_ms: i64, ctx: *exec.Context) RunError!void {
        const create = statement.kind.create_view;
        try checkViewName(create.name, ctx);
        const name = create.name[0];
        if (create.temporary) return ctx.fail(statement.span, "TEMPORARY is not supported yet", .{});
        if (create.replace and create.if_not_exists) return ctx.fail(statement.span, "OR REPLACE and IF NOT EXISTS do not go together", .{});
        const found = files.catalog().table(arena, &.{name.text}) catch return error.OutOfMemory;
        if (found) |table| {
            if (table.view == null) return ctx.fail(name.span, "a table has this name", .{});
            if (create.if_not_exists) return;
            if (!create.replace) return ctx.fail(name.span, "the view {s} already exists", .{name.text});
        }
        const bound = plan.bind(arena, files.catalog(), create.query, .{ .view = name.text }) catch return error.OutOfMemory;
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                ctx.fault = fault;
                return error.Failed;
            },
        };
        if (create.columns.len > p.columns.len) return ctx.fail(create.columns[p.columns.len].span, "there are {d} names for {d} column{s}", .{ create.columns.len, p.columns.len, if (p.columns.len == 1) "" else "s" });
        const columns = try arena.alloc(types.DataType.Field, p.columns.len);
        for (columns, p.columns, 0..) |*column, from, i| {
            column.* = .{ .name = if (i < create.columns.len) create.columns[i].text else from.name, .type = from.type, .nullable = from.nullable };
            for (columns[0..i]) |other| if (std.ascii.eqlIgnoreCase(other.name, column.name)) {
                return ctx.fail(create.query.span, "two columns are called {s}: rename one with AS", .{column.name});
            };
        }
        var text = source[create.query.span.start..create.query.span.end];
        if (create.columns.len > 0) {
            var renamed: Writer.Allocating = .init(arena);
            const w = &renamed.writer;
            w.print("SELECT * FROM ({s}) AS v (", .{text}) catch return error.OutOfMemory;
            for (create.columns, 0..) |column, i| {
                if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
                dml.ident(w, column.text) catch return error.OutOfMemory;
            }
            w.writeByte(')') catch return error.OutOfMemory;
            text = renamed.written();
        }
        files.createView(name.text, columns, text, create.replace, now_ms) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // Somebody was faster
            error.ViewExists => if (create.if_not_exists) {} else ctx.fail(name.span, "the view {s} already exists", .{name.text}),
            error.IsTable => ctx.fail(name.span, "a table has this name", .{}),
            error.Changed => ctx.fail(name.span, "the view {s} was changed by somebody else in the meantime", .{name.text}),
            error.UnsupportedType => ctx.fail(create.query.span, "a view cannot have a column of this type yet", .{}),
            else => ctx.fail(statement.span, "cannot write the view", .{}),
        };
    }

    fn alterTable(s: *Session, arena: Allocator, files: *Files, statement: sql.ast.Statement, now_ms: i64, ctx: *exec.Context) RunError!void {
        const alter = statement.kind.alter_table;
        if (alter.name.len != 1) return ctx.fail(alter.name[0].span, "a table name of more than one part is not supported yet", .{});
        const name = alter.name[0];
        if (alter.change == .expire_snapshots) {
            const exp = alter.change.expire_snapshots;
            var retain_last: usize = 1;
            if (exp.retain_last) |retain_expr| {
                const got = try s.evalScalar(arena, retain_expr, ctx);
                if (got.type.integerRange() == null or got.value != .int or got.value.int < 1) {
                    return ctx.fail(retain_expr.span, "RETAIN LAST needs a whole number of at least 1", .{});
                }
                retain_last = std.math.cast(usize, got.value.int) orelse return ctx.fail(retain_expr.span, "RETAIN LAST needs a whole number of at least 1", .{});
            }
            var older_than_ms: ?i64 = if (exp.retain_last == null) now_ms else null;
            if (exp.older_than) |older_expr| {
                const got = try s.evalScalar(arena, older_expr, ctx);
                if (got.value == .null) return ctx.fail(older_expr.span, "OLDER THAN needs a timestamp", .{});
                switch (got.type) {
                    .timestamp_tz, .timestamp, .date, .string => {},
                    else => return ctx.fail(older_expr.span, "OLDER THAN needs a timestamp", .{}),
                }
                const instant = types.cast(arena, got.value, got.type, .timestamp_tz, ctx.zone) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return if (got.type == .string)
                        ctx.fail(older_expr.span, "'{s}' is no timestamp", .{got.value.bytes})
                    else
                        ctx.fail(older_expr.span, "OLDER THAN needs a timestamp", .{}),
                };
                older_than_ms = @divFloor(instant.micros, 1000);
            }
            const found = files.catalog().table(arena, &.{name.text}) catch return error.OutOfMemory;
            if (found) |table| {
                if (table.view != null) return ctx.fail(name.span, "{s} is a view, and only tables can be altered", .{name.text});
            } else {
                if (alter.if_exists) return;
                return ctx.fail(name.span, "there is no table {s}", .{name.text});
            }
            _ = files.expireSnapshots(name.text, .{ .older_than_ms = older_than_ms, .retain_last = retain_last }, now_ms) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.NoSuchTable => if (alter.if_exists) {} else ctx.fail(name.span, "there is no table {s}", .{name.text}),
                error.IsView => ctx.fail(name.span, "{s} is a view, and only tables can be altered", .{name.text}),
                error.Changed => ctx.fail(name.span, "the table {s} was changed by somebody else in the meantime", .{name.text}),
                error.InvalidRetainCount => ctx.fail(statement.span, "RETAIN LAST needs a whole number of at least 1", .{}),
                error.UnsupportedRefs => ctx.fail(statement.span, "tables with branches or tags cannot expire snapshots yet", .{}),
                error.UnsupportedVersion => ctx.fail(statement.span, "only Iceberg v2 tables can expire snapshots yet", .{}),
                error.UnsupportedDeletes => ctx.fail(statement.span, "tables with delete files cannot expire snapshots yet", .{}),
                else => ctx.fail(statement.span, "cannot expire snapshots of the table", .{}),
            };
            return;
        }
        const change: Files.Change = switch (alter.change) {
            .add_column => |add| blk: {
                if (add.column.default != null) return ctx.fail(add.column.name.span, "DEFAULT is not supported yet", .{});
                if (add.column.generated != null) return ctx.fail(add.column.name.span, "GENERATED is not supported yet", .{});
                if (add.column.not_null) return ctx.fail(add.column.name.span, "a new column cannot be NOT NULL", .{});
                if (add.column.constraints.len > 0) return ctx.fail(add.column.name.span, "constraints are not supported yet", .{});
                const t = switch (plan.coerce.fromSql(arena, add.column.type) catch return error.OutOfMemory) {
                    .type => |t| t,
                    .unknown => |unknown| return ctx.fail(add.column.type.span, "{s} is not supported yet", .{unknown}),
                };
                switch (t) {
                    .list, .@"struct", .map => return ctx.fail(add.column.type.span, "a nested column is not supported yet", .{}),
                    else => {},
                }
                break :blk .{ .add = .{ .name = add.column.name.text, .type = t, .nullable = true } };
            },
            .drop_column => |drop| .{ .drop = drop.name.text },
            .rename_column => |ren| .{ .rename = .{ .from = ren.from.text, .to = ren.to.text } },
            else => return ctx.fail(statement.span, "only ADD, DROP and RENAME COLUMN and EXPIRE SNAPSHOTS can run yet", .{}),
        };
        const found = files.catalog().table(arena, &.{name.text}) catch return error.OutOfMemory;
        if (found) |table| {
            if (table.view != null) return ctx.fail(name.span, "{s} is a view, and only tables can be altered", .{name.text});
            switch (alter.change) {
                .add_column => |add| if (findColumn(table.columns, add.column.name.text)) |existing| {
                    if (add.if_not_exists) return;
                    return ctx.fail(add.column.name.span, "the table already has a column {s}", .{existing.name});
                },
                .drop_column => |drop| {
                    if (findColumn(table.columns, drop.name.text) == null) {
                        if (drop.if_exists) return;
                        return ctx.fail(drop.name.span, "the table has no column {s}", .{drop.name.text});
                    }
                    if (table.columns.len == 1) return ctx.fail(drop.name.span, "cannot drop {s}: it is the only column", .{drop.name.text});
                },
                .rename_column => |ren| {
                    const from_col = findColumn(table.columns, ren.from.text) orelse return ctx.fail(ren.from.span, "the table has no column {s}", .{ren.from.text});
                    if (findColumn(table.columns, ren.to.text)) |existing| {
                        if (!std.ascii.eqlIgnoreCase(from_col.name, existing.name)) return ctx.fail(ren.to.span, "the table already has a column {s}", .{existing.name});
                    }
                },
                else => unreachable,
            }
        } else {
            if (alter.if_exists) return;
            return ctx.fail(name.span, "there is no table {s}", .{name.text});
        }
        files.alterTable(name.text, change, now_ms) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoSuchTable => if (alter.if_exists) {} else ctx.fail(name.span, "there is no table {s}", .{name.text}),
            error.IsView => ctx.fail(name.span, "{s} is a view, and only tables can be altered", .{name.text}),
            error.Changed => ctx.fail(name.span, "the table {s} was changed by somebody else in the meantime", .{name.text}),
            error.ColumnExists => switch (alter.change) {
                .add_column => |add| if (add.if_not_exists) {} else ctx.fail(add.column.name.span, "the table already has a column {s}", .{add.column.name.text}),
                .rename_column => |ren| ctx.fail(ren.to.span, "the table already has a column {s}", .{ren.to.text}),
                else => unreachable,
            },
            error.NoColumn => switch (alter.change) {
                .drop_column => |drop| if (drop.if_exists) {} else ctx.fail(drop.name.span, "the table has no column {s}", .{drop.name.text}),
                .rename_column => |ren| ctx.fail(ren.from.span, "the table has no column {s}", .{ren.from.text}),
                else => unreachable,
            },
            error.ColumnUsed => ctx.fail(statement.span, "cannot drop the column: it is the only column or used by the table", .{}),
            error.UnsupportedType => ctx.fail(statement.span, "this column type is not supported yet", .{}),
            else => ctx.fail(statement.span, "cannot alter the table", .{}),
        };
    }

    fn findColumn(columns: []const types.DataType.Field, name: []const u8) ?types.DataType.Field {
        for (columns) |column| if (std.ascii.eqlIgnoreCase(column.name, name)) return column;
        return null;
    }

    const Scalar = struct {
        value: types.Value,
        type: types.DataType,
    };

    fn evalScalar(s: *Session, arena: Allocator, expr: *const sql.ast.Expr, ctx: *exec.Context) RunError!Scalar {
        var empty: plan.catalog.Memory = .init(s.gpa);
        defer empty.deinit();
        const select_node: sql.ast.Select = .{
            .items = &.{.{ .expr = expr.* }},
        };
        const query: sql.ast.Query = .{
            .span = expr.span,
            .body = .{ .select = &select_node },
        };
        const bound = plan.bind(arena, empty.catalog(), &query, .{ .zone = ctx.zone }) catch return error.OutOfMemory;
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                ctx.fault = fault;
                return error.Failed;
            },
        };
        if (p.columns.len != 1) return ctx.fail(expr.span, "expected a single scalar value", .{});
        var q: exec.Query = try .open(ctx, p);
        defer q.close();
        const batch = (try q.nextBatch(p.columns)) orelse return .{ .value = .null, .type = p.columns[0].type };
        defer batch.release();
        var val = try batch.columns[0].get(arena, 0);
        if (val == .bytes) val = .{ .bytes = try arena.dupe(u8, val.bytes) };
        return .{ .value = val, .type = p.columns[0].type };
    }

    /// It becomes the name of a folder.
    fn checkViewName(path: sql.ast.Path, ctx: *exec.Context) RunError!void {
        if (path.len != 1) return ctx.fail(path[0].span, "a view name of more than one part is not supported yet", .{});
        const name = path[0].text;
        if (name.len == 0 or name[0] == '.' or std.mem.indexOfAny(u8, name, "/\\\x00") != null) return ctx.fail(path[0].span, "a view cannot have this name", .{});
    }

    /// If there is nothing, what comes after says so.
    fn checkTable(arena: Allocator, files: *Files, name: sql.ast.Name, ctx: *exec.Context) RunError!void {
        const found = files.catalog().table(arena, &.{name.text}) catch return error.OutOfMemory;
        const table = found orelse return;
        if (table.view != null) return ctx.fail(name.span, "{s} is a view, and only tables can be written", .{name.text});
    }

    fn tableColumns(arena: Allocator, files: *Files, name: []const u8, ctx: *exec.Context, span: sql.Span) RunError![]const types.DataType.Field {
        const table = files.catalog().table(arena, &.{name}) catch return error.OutOfMemory;
        return (table orelse return ctx.fail(span, "no such table", .{})).columns;
    }

    fn checkSet(columns: []const types.DataType.Field, set: []const sql.ast.Assignment, ctx: *exec.Context) RunError!void {
        for (set, 0..) |item, i| {
            if (item.column.len != 1) return ctx.fail(item.column[0].span, "SET takes the name of a column alone", .{});
            try checkName(columns, item.column[0], ctx);
            for (set[0..i]) |other| if (std.ascii.eqlIgnoreCase(other.column[0].text, item.column[0].text)) return namedTwice(item.column[0], ctx);
        }
    }

    fn checkNames(columns: []const types.DataType.Field, names: []const sql.ast.Name, ctx: *exec.Context) RunError!void {
        for (names, 0..) |name, i| {
            try checkName(columns, name, ctx);
            for (names[0..i]) |other| if (std.ascii.eqlIgnoreCase(other.text, name.text)) return namedTwice(name, ctx);
        }
    }

    fn checkName(columns: []const types.DataType.Field, name: sql.ast.Name, ctx: *exec.Context) RunError!void {
        for (columns) |column| if (std.ascii.eqlIgnoreCase(column.name, name.text)) return;
        return ctx.fail(name.span, "the table has no column {s}", .{name.text});
    }

    fn namedTwice(name: sql.ast.Name, ctx: *exec.Context) RunError {
        return ctx.fail(name.span, "column {s} is named twice", .{name.text});
    }

    /// A fault in a rewritten query has a place that the user never wrote.
    fn pointAt(ctx: *exec.Context, span: sql.Span) void {
        if (ctx.fault) |*fault| fault.span = span;
    }

    fn queryHasRows(s: *Session, arena: Allocator, files: *Files, source: []const u8, ctx: *exec.Context, span: sql.Span) RunError!bool {
        errdefer pointAt(ctx, span);
        const parsed = sql.parse(arena, source) catch return error.OutOfMemory;
        if (parsed.errors.len > 0 or parsed.statements.len != 1 or parsed.statements[0].kind != .query) return ctx.fail(span, "this MERGE is not supported yet", .{});
        const bound = plan.bind(arena, files.catalog(), parsed.statements[0].kind.query, .{}) catch return error.OutOfMemory;
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                ctx.fault = fault;
                return error.Failed;
            },
        };
        var q: exec.Query = try .open(ctx, p);
        defer q.close();
        const batch = try q.nextBatch(p.columns);
        if (batch) |b| {
            b.release();
            return true;
        }
        _ = s;
        return false;
    }

    fn replaceFromSql(s: *Session, arena: Allocator, files: *Files, name: []const u8, source: []const u8, ctx: *exec.Context, span: sql.Span) RunError!void {
        errdefer pointAt(ctx, span);
        const parsed = sql.parse(arena, source) catch return error.OutOfMemory;
        if (parsed.errors.len > 0 or parsed.statements.len != 1 or parsed.statements[0].kind != .query) return ctx.fail(span, "cannot write the table", .{});
        const bound = plan.bind(arena, files.catalog(), parsed.statements[0].kind.query, .{}) catch return error.OutOfMemory;
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                ctx.fault = fault;
                return error.Failed;
            },
        };
        var q: exec.Query = try .open(ctx, p);
        defer q.close();
        var batches: std.ArrayList(*columnar.Batch) = .empty;
        defer {
            for (batches.items) |batch| batch.release();
            batches.deinit(s.gpa);
        }
        while (try q.nextBatch(p.columns)) |batch| try batches.append(s.gpa, batch);
        const now_ms: i64 = @intCast(@divFloor(Io.Timestamp.now(s.io, .real).toNanoseconds(), 1_000_000));
        files.replaceTable(name, batches.items, now_ms) catch |err| return failWrite(ctx, span, err);
    }

    fn insertQuery(s: *Session, arena: Allocator, files: *Files, name: []const u8, query: *const sql.ast.Query, overwrite: bool, ctx: *exec.Context) RunError!u64 {
        const bound = plan.bind(arena, files.catalog(), query, .{}) catch return error.OutOfMemory;
        const p = switch (bound) {
            .plan => |p| p,
            .fault => |fault| {
                ctx.fault = fault;
                return error.Failed;
            },
        };
        var q: exec.Query = try .open(ctx, p);
        defer q.close();
        var batches: std.ArrayList(*columnar.Batch) = .empty;
        defer {
            for (batches.items) |batch| batch.release();
            batches.deinit(s.gpa);
        }
        var total: u64 = 0;
        while (try q.nextBatch(p.columns)) |batch| {
            total += batch.length;
            try batches.append(s.gpa, batch);
        }
        const now_ms: i64 = @intCast(@divFloor(Io.Timestamp.now(s.io, .real).toNanoseconds(), 1_000_000));
        (if (overwrite) files.replaceTable(name, batches.items, now_ms) else files.appendTable(name, batches.items, now_ms)) catch |err| return failWrite(ctx, query.span, err);
        return total;
    }

    fn failWrite(ctx: *exec.Context, span: sql.Span, err: anyerror) RunError {
        return switch (err) {
            error.TableExists => ctx.fail(span, "the table already exists", .{}),
            error.IsView => ctx.fail(span, "a view has this name", .{}),
            error.NoSuchTable => ctx.fail(span, "no such table", .{}),
            error.UnsupportedType => ctx.fail(span, "this column type is not supported yet", .{}),
            error.SchemaMismatch => ctx.fail(span, "the rows do not match the table", .{}),
            else => ctx.fail(span, "cannot write the table", .{}),
        };
    }

    fn guard(out: *Writer, text: *Writer.Allocating) Writer.Error!void {
        try width.writeSafe(out, text.written(), .lines);
        text.clearRetainingCapacity();
    }

    fn sinkOf(s: *Session, arena: Allocator, format: output.Format, out: *Writer, columns: []const plan.logical.Column) output.Error!output.Sink {
        const fields = try arena.alloc(columnar.Field, columns.len);
        for (fields, columns) |*field, column| field.* = .{ .name = column.name, .type = column.type, .nullable = column.nullable };
        return .init(s.gpa, format, out, fields, s.max_rows);
    }

    /// The file appears when all rows are in it. Until then an older one stays.
    fn toFile(s: *Session, arena: Allocator, query: *Running, columns: []const plan.logical.Column, path: []const u8, progress: *Progress, started: Io.Timestamp) RunError!void {
        const cwd = Io.Dir.cwd();
        // A link stays a link
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const target = if (cwd.realPathFile(s.io, path, &buffer)) |n| buffer[0..n] else |_| path;
        if (cwd.statFile(s.io, target, .{})) |stat| {
            if (stat.kind != .file) return s.cannotWrite(progress, path, "it exists and is not a file");
        } else |_| {}
        var file = cwd.createFileAtomic(s.io, target, .{ .replace = true }) catch |err| return s.cannotWrite(progress, path, @errorName(err));
        defer file.deinit(s.io);
        var bytes: [64 << 10]u8 = undefined;
        var w = file.file.writerStreaming(s.io, &bytes);
        const count = s.fill(arena, query, columns, output.Format.ofPath(path).?, &w.interface) catch |err| {
            if (err != error.WriteFailed) return err;
            return s.cannotWrite(progress, path, if (w.err) |e| @errorName(e) else "the disk refused it");
        };
        file.replace(s.io) catch |err| return s.cannotWrite(progress, path, @errorName(err));
        progress.stop();
        if (!s.interactive) return;
        try s.out.print("{f} to ", .{Rows{ .n = count }});
        try width.writeSafe(s.out, path, .nothing);
        try s.out.print(", {f}\n", .{Seconds.since(started, s.io)});
    }

    fn fill(s: *Session, arena: Allocator, query: *Running, columns: []const plan.logical.Column, format: output.Format, out: *Writer) RunError!u64 {
        var sink = try s.sinkOf(arena, format, out, columns);
        defer sink.deinit();
        var count: u64 = 0;
        while (try query.nextBatch(columns)) |batch| {
            defer batch.release();
            count += batch.length;
            try sink.write(batch);
        }
        if (sink == .parquet) try sink.parquet.finish();
        try out.flush();
        return count;
    }

    fn cannotWrite(s: *Session, progress: *Progress, path: []const u8, why: []const u8) RunError {
        progress.stop();
        _ = try s.fail("cannot write '{s}': {s}", .{ path, why });
        return error.Reported;
    }

    /// Says what went wrong
    pub fn fail(s: *Session, comptime format: []const u8, args: anytype) Writer.Error!Outcome {
        const text = std.fmt.allocPrint(s.gpa, format, args) catch "out of memory";
        defer if (text.ptr != "out of memory".ptr) s.gpa.free(text);
        try s.err.writeAll("Error: ");
        try width.writeSafe(s.err, text, .lines);
        try s.err.writeByte('\n');
        return .failed;
    }

    /// Messages can quote data
    fn explain(s: *Session, source: []const u8, e: sql.Error) Writer.Error!void {
        if (e.span.end == 0) {
            _ = try s.fail("{s}", .{e.message});
            return;
        }
        var text: Writer.Allocating = .init(s.gpa);
        defer text.deinit();
        e.write(source, &text.writer) catch {};
        try s.err.writeAll("Error at ");
        try width.writeSafe(s.err, text.written(), .lines);
    }
};

/// Shows on stderr how far a query is, from a thread of its own.
const Progress = struct {
    session: *Session,
    rows: *const std.atomic.Value(u64),
    started: Io.Timestamp,
    thread: ?std.Thread = null,
    ended: Io.Event = .unset,

    fn start(p: *Progress) void {
        if (!p.session.err_is_terminal) return;
        // Without a thread the query still runs
        p.thread = std.Thread.spawn(.{ .stack_size = 256 << 10 }, show, .{p}) catch null;
    }

    /// Leaves an empty line behind
    fn stop(p: *Progress) void {
        const thread = p.thread orelse return;
        p.ended.set(p.session.io);
        thread.join();
        p.thread = null;
    }

    fn show(p: *Progress) void {
        const io = p.session.io;
        const stderr: Io.File = .stderr();
        var wait: i64 = 400;
        var is_shown = false;
        while (true) : (wait = 150) {
            if (p.ended.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(wait), .clock = .awake } })) break else |err| if (err != error.Timeout) break;
            var buffer: [160]u8 = undefined;
            const text = std.fmt.bufPrint(&buffer, "\r\x1b[K{f} read, {f}. Ctrl+C cancels.", .{ Rows{ .n = p.rows.load(.monotonic) }, Seconds.since(p.started, io) }) catch continue;
            stderr.writeStreamingAll(io, text) catch break;
            is_shown = true;
        }
        if (is_shown) stderr.writeStreamingAll(io, "\r\x1b[K") catch {};
    }
};

const Seconds = struct {
    value: f64,

    fn since(started: Io.Timestamp, io: Io) Seconds {
        return .{ .value = @as(f64, @floatFromInt(started.untilNow(io, .awake).toNanoseconds())) / 1e9 };
    }
    pub fn format(s: Seconds, w: *Writer) Writer.Error!void {
        try w.print("{d:.2} s", .{s.value});
    }
};

/// 1,234 rows
const Rows = struct {
    n: u64,

    pub fn format(r: Rows, w: *Writer) Writer.Error!void {
        var buffer: [20]u8 = undefined;
        const digits = std.fmt.bufPrint(&buffer, "{d}", .{r.n}) catch unreachable;
        for (digits, 0..) |c, i| {
            if (i > 0 and (digits.len - i) % 3 == 0) try w.writeByte(',');
            try w.writeByte(c);
        }
        try w.writeAll(if (r.n == 1) " row" else " rows");
    }
};

test "counts" {
    for ([_]struct { u64, []const u8 }{ .{ 0, "0 rows" }, .{ 1, "1 row" }, .{ 999, "999 rows" }, .{ 1234567, "1,234,567 rows" } }) |case| {
        var buffer: [40]u8 = undefined;
        try std.testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buffer, "{f}", .{Rows{ .n = case[0] }}));
    }
}
