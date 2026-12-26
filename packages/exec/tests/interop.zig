//! What tests/interop.py calls: runs queries that need no more than
//! expressions, row by row where the engine will do better.

const std = @import("std");
const columnar = @import("columnar");
const exec = @import("exec");
const plan = @import("plan");
const sql = @import("sql");
const types = @import("types");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Node = plan.logical.Node;
const c = columnar.c_data;
const gpa = std.heap.smp_allocator;

const Session = struct {
    memory: plan.Memory,
    tables: std.StringHashMapUnmanaged(*columnar.Batch) = .empty,
    zone: types.Zone,
    /// Of the last query
    arena: std.heap.ArenaAllocator = .init(gpa),
};

/// Tables made by a script of CREATE TABLE. Null if it has a mistake.
export fn open(script: [*:0]const u8, zone: [*:0]const u8) ?*Session {
    const s = gpa.create(Session) catch @panic("OOM");
    s.* = .{ .memory = .init(gpa), .zone = types.Zone.find(std.mem.span(zone)) orelse return null };
    s.memory.run(std.mem.span(script)) catch return null;
    return s;
}

/// The rows of a table. All of its columns, in order.
export fn load(s: *Session, name: [*:0]const u8, schema: *c.ArrowSchema, array: *c.ArrowArray) bool {
    const batch = c.importBatch(gpa, schema, array) catch return false;
    s.tables.put(gpa, gpa.dupe(u8, std.mem.span(name)) catch @panic("OOM"), batch) catch @panic("OOM");
    return true;
}

/// Null, or why there is no result. The text lives until the next call.
export fn run(s: *Session, source: [*:0]const u8, schema: *c.ArrowSchema, array: *c.ArrowArray) ?[*:0]const u8 {
    _ = s.arena.reset(.retain_capacity);
    var ev: exec.Evaluator = .{ .arena = s.arena.allocator(), .zone = s.zone };
    runInner(s, &ev, std.mem.span(source), schema, array) catch |err| switch (err) {
        error.OutOfMemory => @panic("OOM"),
        error.Failed => return (std.fmt.allocPrintSentinel(ev.arena, "run: {s}", .{ev.fault.?.message}, 0) catch @panic("OOM")).ptr,
        error.Refused => return (std.fmt.allocPrintSentinel(ev.arena, "refused: {s}", .{ev.fault.?.message}, 0) catch @panic("OOM")).ptr,
        error.NotYet => return "not yet",
        else => return @errorName(err),
    };
    return null;
}

const Rows = struct { ids: []const plan.logical.Id, columns: []const Array, length: usize };

fn runInner(s: *Session, ev: *exec.Evaluator, source: []const u8, schema: *c.ArrowSchema, array: *c.ArrowArray) !void {
    const parsed = try sql.parse(ev.arena, source);
    if (parsed.errors.len > 0) {
        ev.fault = parsed.errors[0];
        return error.Refused;
    }
    const p = switch (try plan.bind(ev.arena, s.memory.catalog(), parsed.statements[0].kind.query, .{ .zone = s.zone })) {
        .plan => |p| p,
        .fault => |f| {
            ev.fault = f;
            return error.Refused;
        },
    };
    const rows = try execute(s, ev, p.root);
    const batch = try columnar.Batch.create(gpa);
    defer batch.release();
    const fields = try ev.arena.alloc(columnar.Field, p.columns.len);
    const columns = try ev.arena.alloc(Array, p.columns.len);
    for (fields, columns, p.columns) |*field, *column, out| {
        field.* = .{ .name = out.name, .type = out.type, .nullable = out.nullable };
        const from = rows.columns[std.mem.indexOfScalar(plan.logical.Id, rows.ids, out.id).?];
        // A copy, as the memory of the evaluator is used again
        const picks = try ev.arena.alloc(columnar.Pick, from.length);
        for (picks, 0..) |*pick, i| pick.* = .{ .row = @intCast(i) };
        column.* = try columnar.gather(batch.allocator(), from.type, &.{from}, picks);
    }
    try batch.finish(fields, columns, rows.length);
    try c.exportBatch(batch, schema, array);
}

fn take(ev: *exec.Evaluator, from: Rows, picks: []const columnar.Pick) !Rows {
    const columns = try ev.arena.alloc(Array, from.columns.len);
    for (columns, from.columns) |*out, column| out.* = try ev.gather(column.type, &.{column}, picks);
    return .{ .ids = from.ids, .columns = columns, .length = picks.len };
}

fn idsOf(arena: Allocator, columns: []const plan.logical.Column) ![]plan.logical.Id {
    const ids = try arena.alloc(plan.logical.Id, columns.len);
    for (ids, columns) |*id, column| id.* = column.id;
    return ids;
}

fn execute(s: *Session, ev: *exec.Evaluator, node: *const Node) !Rows {
    const arena = ev.arena;
    switch (node.*) {
        .one => return .{ .ids = &.{}, .columns = &.{}, .length = 1 },
        .scan => |scan| {
            const batch = s.tables.get(scan.table).?;
            const columns = try arena.alloc(Array, scan.columns.len);
            for (columns, scan.columns) |*out, column| {
                out.* = for (batch.fields, batch.columns) |f, data| {
                    if (std.mem.eql(u8, f.name, column.name)) break data;
                } else unreachable;
            }
            return .{ .ids = try idsOf(arena, scan.columns), .columns = columns, .length = batch.length };
        },
        .values => |v| {
            const columns = try arena.alloc(Array, v.columns.len);
            for (columns, v.columns, 0..) |*out, column, k| {
                const parts = try arena.alloc(Array, v.rows.len);
                const picks = try arena.alloc(columnar.Pick, v.rows.len);
                for (v.rows, parts, picks, 0..) |row, *part, *pick, i| {
                    var input: exec.Input = .{ .ids = &.{}, .columns = &.{}, .length = 1 };
                    part.* = try ev.evaluate(row[k], &input);
                    pick.* = .{ .part = @intCast(i), .row = 0 };
                }
                out.* = try ev.gather(column.type, parts, picks);
            }
            return .{ .ids = try idsOf(arena, v.columns), .columns = columns, .length = v.rows.len };
        },
        .filter => |f| {
            const from = try execute(s, ev, f.input);
            var input: exec.Input = .{ .ids = from.ids, .columns = from.columns, .length = from.length };
            const rows = try ev.select(f.predicate, &input);
            const picks = try arena.alloc(columnar.Pick, rows.len);
            for (picks, rows) |*pick, row| pick.* = .{ .row = row };
            return take(ev, from, picks);
        },
        .project => |p| {
            const from = try execute(s, ev, p.input);
            var input: exec.Input = .{ .ids = from.ids, .columns = from.columns, .length = from.length };
            const ids = try arena.alloc(plan.logical.Id, p.items.len);
            const columns = try arena.alloc(Array, p.items.len);
            for (ids, columns, p.items) |*id, *column, item| {
                id.* = item.column.id;
                column.* = try ev.evaluate(item.expr, &input);
            }
            return .{ .ids = ids, .columns = columns, .length = from.length };
        },
        .join => |j| {
            if (j.kind != .cross) return error.NotYet;
            const left = try execute(s, ev, j.left);
            const right = try execute(s, ev, j.right);
            const a = try arena.alloc(columnar.Pick, left.length * right.length);
            const b = try arena.alloc(columnar.Pick, a.len);
            for (a, b, 0..) |*x, *y, i| {
                x.* = .{ .row = @intCast(i / right.length) };
                y.* = .{ .row = @intCast(i % right.length) };
            }
            return .{
                .ids = try std.mem.concat(arena, plan.logical.Id, &.{ left.ids, right.ids }),
                .columns = try std.mem.concat(arena, Array, &.{ (try take(ev, left, a)).columns, (try take(ev, right, b)).columns }),
                .length = a.len,
            };
        },
        .distinct => |d| {
            if (d.on.len > 0) return error.NotYet;
            const from = try execute(s, ev, d.input);
            var picks: std.ArrayList(columnar.Pick) = .empty;
            for (0..from.length) |i| {
                const seen = for (picks.items) |pick| {
                    const same = for (d.columns) |column| {
                        const data = from.columns[std.mem.indexOfScalar(plan.logical.Id, from.ids, column.id).?];
                        if (exec.eval.orderNullable(data, i, data, pick.row) != .eq) break false;
                    } else true;
                    if (same) break true;
                } else false;
                if (!seen) try picks.append(arena, .{ .row = @intCast(i) });
            }
            return take(ev, from, picks.items);
        },
        else => return error.NotYet,
    }
}
