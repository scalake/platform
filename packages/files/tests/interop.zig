//! What tests/interop.py calls: runs queries on files.

const std = @import("std");
const columnar = @import("columnar");
const exec = @import("exec");
const Files = @import("files").Files;
const plan = @import("plan");
const sql = @import("sql");
const c = columnar.c_data;
const gpa = std.heap.smp_allocator;

const Session = struct {
    threaded: std.Io.Threaded,
    environ: std.process.Environ.Map,
    files: Files,
    cancel: std.atomic.Value(bool) = .init(false),
    /// Of the last query
    arena: std.heap.ArenaAllocator = .init(gpa),
    context: exec.Context = undefined,
    columns: []const plan.logical.Column = &.{},
    query: ?exec.Query = null,
    pruned: plan.logical.Counts = .{},
    optimize: bool = true,
};

/// `settings` has lines of NAME=value.
export fn open(settings: [*:0]const u8) *Session {
    const s = gpa.create(Session) catch @panic("OOM");
    s.* = .{ .threaded = .init(gpa, .{}), .environ = .init(gpa), .files = undefined };
    var lines = std.mem.tokenizeScalar(u8, std.mem.span(settings), '\n');
    while (lines.next()) |line| {
        const name, const value = std.mem.cutScalar(u8, line, '=').?;
        s.environ.put(name, value) catch @panic("OOM");
    }
    s.files = .init(gpa, s.threaded.io(), &s.environ);
    return s;
}

/// Null, or why the query cannot run. The text lives until the next call.
export fn start(s: *Session, text: [*:0]const u8, batch_rows: usize, memory_limit: usize, threads: usize) ?[*:0]const u8 {
    finish(s);
    _ = s.arena.reset(.retain_capacity);
    s.cancel.store(false, .monotonic);
    s.context = .init(gpa);
    s.context.batch_rows = batch_rows;
    s.context.cancel = &s.cancel;
    s.pruned = .{};
    s.context.pruned = &s.pruned;
    s.context.optimize = s.optimize;
    s.context.threads = threads;
    s.context.io = s.threaded.io();
    if (memory_limit > 0) s.context.memory_limit = memory_limit;
    // The plan points into the text, and the caller frees it
    const own = s.arena.allocator().dupe(u8, std.mem.span(text)) catch @panic("OOM");
    startInner(s, own) catch |err| {
        defer s.context.deinit();
        return message(s, err);
    };
    return null;
}

fn startInner(s: *Session, text: []const u8) !void {
    const arena = s.arena.allocator();
    const parsed = try sql.parse(arena, text);
    if (parsed.errors.len > 0) {
        s.context.fault = parsed.errors[0];
        return error.Failed;
    }
    const p = switch (try plan.bind(arena, s.files.catalog(), parsed.statements[0].kind.query, .{})) {
        .plan => |p| p,
        .fault => |f| {
            s.context.fault = f;
            return error.Failed;
        },
    };
    s.columns = p.columns;
    s.query = try .open(&s.context, p);
}

fn message(s: *Session, err: anyerror) [*:0]const u8 {
    const text = if (err == error.Failed) s.context.fault.?.message else @errorName(err);
    return (s.arena.allocator().dupeZ(u8, text) catch @panic("OOM")).ptr;
}

/// The next batch. "" after the last, otherwise what went wrong.
export fn next(s: *Session, schema: *c.ArrowSchema, array: *c.ArrowArray) ?[*:0]const u8 {
    const found = s.query.?.nextBatch(s.columns) catch |err| return message(s, err);
    const batch = found orelse return "";
    defer batch.release();
    c.exportBatch(batch, schema, array) catch |err| return message(s, err);
    return null;
}

/// Whether the next queries are rewritten. Without it scans read everything.
export fn optimize(s: *Session, on: bool) void {
    s.optimize = on;
}

/// Row groups that the last query came to, and those of them it skipped,
/// and rows and skipped rows of the others by their pages, and bytes fetched
export fn pruned(s: *Session, out: *[6]u64) void {
    const p = &s.pruned;
    for (out, [6]*std.atomic.Value(u64){ &p.groups, &p.groups_skipped, &p.rows, &p.rows_skipped, &p.bytes, &p.groups_filtered }) |*n, from| n.* = from.load(.monotonic);
}

/// By their folders alone
export fn files_skipped(s: *Session) u64 {
    return s.pruned.files_skipped.load(.monotonic);
}

/// From any thread
export fn cancel(s: *Session) void {
    s.cancel.store(true, .monotonic);
}

export fn finish(s: *Session) void {
    if (s.query) |*query| {
        query.close();
        s.context.deinit();
    }
    s.query = null;
}
