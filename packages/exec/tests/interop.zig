//! What tests/interop.py calls: runs queries on tables in memory.

const std = @import("std");
const columnar = @import("columnar");
const exec = @import("exec");
const plan = @import("plan");
const sql = @import("sql");
const types = @import("types");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const c = columnar.c_data;
const gpa = std.heap.smp_allocator;

const Session = struct {
    memory: plan.Memory,
    tables: std.StringHashMapUnmanaged(*columnar.Batch) = .empty,
    zone: types.Zone,
    threaded: std.Io.Threaded,
    /// What the last query wrote to disk
    spilled: u64 = 0,
    /// Of the last query
    arena: std.heap.ArenaAllocator = .init(gpa),
};

/// Tables made by a script of CREATE TABLE. Null if it has a mistake.
export fn open(script: [*:0]const u8, zone: [*:0]const u8) ?*Session {
    const s = gpa.create(Session) catch @panic("OOM");
    s.* = .{ .memory = .init(gpa), .zone = types.Zone.find(std.mem.span(zone)) orelse return null, .threaded = .init(gpa, .{}) };
    s.memory.run(std.mem.span(script)) catch return null;
    return s;
}

/// The rows of a table. All of its columns, in order.
export fn load(s: *Session, name: [*:0]const u8, schema: *c.ArrowSchema, array: *c.ArrowArray) bool {
    const batch = c.importBatch(gpa, schema, array) catch return false;
    s.tables.put(gpa, gpa.dupe(u8, std.mem.span(name)) catch @panic("OOM"), batch) catch @panic("OOM");
    return true;
}

/// Null, or why there is no result. The text lives until the next call. A limit
/// of 0 is none; what does not fit goes to files in `folder`.
export fn run(s: *Session, source: [*:0]const u8, batch_rows: usize, optimize: bool, threads: usize, limit: usize, folder: [*:0]const u8, schema: *c.ArrowSchema, array: *c.ArrowArray) ?[*:0]const u8 {
    _ = s.arena.reset(.retain_capacity);
    const arena = s.arena.allocator();
    var ctx: exec.Context = .init(gpa);
    defer ctx.deinit();
    ctx.zone = s.zone;
    ctx.batch_rows = batch_rows;
    ctx.optimize = optimize;
    ctx.threads = threads;
    ctx.io = s.threaded.io();
    var spill: exec.Spill = .{ .io = s.threaded.io(), .path = std.mem.span(folder) };
    if (limit > 0) {
        ctx.memory_limit = limit;
        ctx.spill = &spill;
    }
    defer s.spilled = spill.written.load(.monotonic);
    runInner(s, arena, &ctx, std.mem.span(source), schema, array) catch |err| {
        const why = if (err == error.Failed or err == error.Refused) ctx.fault.?.message else @errorName(err);
        if (err == error.Failed and std.mem.endsWith(u8, why, "is not supported yet")) return "not yet";
        return (switch (err) {
            error.OutOfMemory => @panic("OOM"),
            error.Failed => std.fmt.allocPrintSentinel(arena, "run: {s}", .{why}, 0),
            error.Refused => std.fmt.allocPrintSentinel(arena, "refused: {s}", .{why}, 0),
            else => arena.dupeZ(u8, why),
        } catch @panic("OOM")).ptr;
    };
    // All has been given back
    std.debug.assert(ctx.memory_used.load(.monotonic) == 0);
    std.debug.assert(spill.used.load(.monotonic) == 0);
    return null;
}

/// Bytes that the last query wrote to disk
export fn spilled(s: *const Session) u64 {
    return s.spilled;
}

const Catalog = struct {
    session: *Session,

    fn table(context: *const anyopaque, arena: Allocator, path: []const []const u8, _: ?i64) plan.catalog.Error!?plan.Table {
        const s: *Session = @ptrCast(@alignCast(@constCast(context)));
        var found = try s.memory.catalog().table(arena, path) orelse return null;
        const kept = try arena.create(Kept);
        kept.* = .{ .batch = s.tables.get(found.name) orelse return null };
        kept.source = .{ .context = kept, .open = Kept.open, .split = Kept.split };
        found.source = &kept.source;
        return found;
    }
    fn names(context: *const anyopaque, arena: Allocator) plan.catalog.Error![]const []const u8 {
        const s: *Session = @ptrCast(@alignCast(@constCast(context)));
        return s.memory.catalog().names(arena);
    }
    fn function(_: *const anyopaque, arena: Allocator, request: plan.catalog.Request) plan.catalog.Error!plan.catalog.Answer {
        return exec.range.table(arena, request);
    }
};

const Kept = struct {
    batch: *columnar.Batch,
    source: exec.Source = undefined,

    const Reading = struct { batch: *columnar.Batch, positions: []const usize, columns: []Array, at: usize = 0, end: usize, order: u64 = 0, pieces: ?*exec.Pieces = null, gpa: Allocator };
    const Parts = struct { batch: *columnar.Batch, positions: []const usize, pieces: exec.Pieces };

    fn split(context: *const anyopaque, ctx: *exec.Context, request: exec.Source.Request) exec.Error!exec.Split {
        const positions = request.positions;
        const self: *const Kept = @ptrCast(@alignCast(context));
        const parts = try gpa.create(Parts);
        parts.* = .{ .batch = self.batch, .positions = positions, .pieces = .{ .rows = self.batch.length, .size = ctx.batch_rows } };
        return .{ .context = parts, .vtable = &.{ .reader = reader, .close = closeParts }, .orders = parts.pieces.count() };
    }
    fn reader(context: *anyopaque, ctx: *exec.Context) exec.Error!exec.Reader {
        const parts: *Parts = @ptrCast(@alignCast(context));
        const r = try gpa.create(Reading);
        errdefer gpa.destroy(r);
        r.* = .{ .batch = parts.batch, .positions = parts.positions, .columns = try ctx.allocator().alloc(Array, parts.positions.len), .end = 0, .pieces = &parts.pieces, .gpa = ctx.allocator() };
        return .{ .context = r, .vtable = &.{ .next = next, .close = close } };
    }
    fn closeParts(context: *anyopaque) void {
        gpa.destroy(@as(*Parts, @ptrCast(@alignCast(context))));
    }

    fn open(context: *const anyopaque, ctx: *exec.Context, request: exec.Source.Request) exec.Error!exec.Reader {
        const positions = request.positions;
        const self: *const Kept = @ptrCast(@alignCast(context));
        const r = try gpa.create(Reading);
        errdefer gpa.destroy(r);
        r.* = .{ .batch = self.batch, .positions = positions, .columns = try ctx.allocator().alloc(Array, positions.len), .end = self.batch.length, .gpa = ctx.allocator() };
        return .{ .context = r, .vtable = &.{ .next = next, .close = close } };
    }
    fn next(context: *anyopaque, _: *exec.Context, max_rows: usize) exec.Error!?exec.Reader.Rows {
        const r: *Reading = @ptrCast(@alignCast(context));
        if (r.at == r.end) if (r.pieces) |pieces| if (pieces.take()) |piece| {
            r.at = @intCast(piece.from);
            r.end = @intCast(piece.to);
            r.order = piece.order;
        };
        const n = @min(max_rows, r.end - r.at);
        if (n == 0) return null;
        for (r.columns, r.positions) |*column, p| column.* = r.batch.columns[p].slice(r.at, n);
        r.at += n;
        return .{ .columns = r.columns, .length = n, .order = r.order };
    }
    fn close(context: *anyopaque) void {
        const r: *Reading = @ptrCast(@alignCast(context));
        r.gpa.free(r.columns);
        gpa.destroy(r);
    }
};

fn runInner(s: *Session, arena: Allocator, ctx: *exec.Context, source: []const u8, schema: *c.ArrowSchema, array: *c.ArrowArray) !void {
    const parsed = try sql.parse(arena, source);
    if (parsed.errors.len > 0) {
        ctx.fault = parsed.errors[0];
        return error.Refused;
    }
    const tables: plan.Catalog = .{ .context = s, .vtable = &.{ .table = Catalog.table, .names = Catalog.names, .function = Catalog.function } };
    const p = switch (try plan.bind(arena, tables, parsed.statements[0].kind.query, .{ .zone = s.zone })) {
        .plan => |p| p,
        .fault => |f| {
            ctx.fault = f;
            return error.Refused;
        },
    };
    var query: exec.Query = try .open(ctx, p);
    defer query.close();
    var batches: std.ArrayList(*columnar.Batch) = .empty;
    defer for (batches.items) |b| b.release();
    while (try query.nextBatch(p.columns)) |b| try batches.append(arena, b);

    // One batch of all of them
    const batch = try columnar.Batch.create(gpa);
    defer batch.release();
    const fields = try arena.alloc(columnar.Field, p.columns.len);
    const columns = try arena.alloc(Array, p.columns.len);
    var picks: std.ArrayList(columnar.Pick) = .empty;
    for (batches.items, 0..) |b, part| for (0..b.length) |i| try picks.append(arena, .{ .part = @intCast(part), .row = @intCast(i) });
    for (fields, columns, p.columns, 0..) |*field, *column, out, k| {
        field.* = .{ .name = out.name, .type = out.type, .nullable = out.nullable };
        const parts = try arena.alloc(Array, batches.items.len);
        for (parts, batches.items) |*part, b| part.* = b.columns[k];
        column.* = try columnar.copy(batch.allocator(), out.type, parts, picks.items);
    }
    try batch.finish(fields, columns, picks.items.len);
    try c.exportBatch(batch, schema, array);
}
