//! UNION, INTERSECT and EXCEPT.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const keys = @import("keys.zig");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Array = columnar.Array;
const Base = operators.Base;
const Chunk = operators.Chunk;
const Context = operators.Context;
const DataType = types.DataType;
const Error = operators.Error;
const Operator = operators.Operator;

/// An input, and where the columns of the result are in it
pub const Input = struct {
    operator: Operator,
    at: []const usize,

    pub fn next(i: Input, arena: Allocator) Error!?Chunk {
        const chunk = try i.operator.next() orelse return null;
        const columns = try arena.alloc(Array, i.at.len);
        for (columns, i.at) |*c, at| c.* = chunk.columns[at];
        return .{ .columns = columns, .rows = chunk.rows, .length = chunk.length, .order = chunk.order };
    }
};

fn closeAll(inputs: []const Input) void {
    for (inputs) |i| i.operator.close();
}

/// UNION ALL: one input after the other
pub const Union = struct {
    base: Base,
    inputs: []const Input,
    /// On one of several threads: the orders of what comes before each input, and
    /// their contexts
    parts: ?struct { before: []const []const *const u64, contexts: []const *const Context } = null,
    at: usize = 0,

    pub fn next(op: *Union) Error!?Chunk {
        while (op.at < op.inputs.len) : (op.at += 1) {
            var before: u64 = 0;
            if (op.parts) |parts| for (parts.before[op.at]) |orders| {
                before += orders.*;
            };
            var chunk = op.inputs[op.at].next(op.base.arena.allocator()) catch |err| {
                const parts = op.parts orelse return err;
                op.base.ctx.order = before + parts.contexts[op.at].order;
                return op.base.ctx.adopt(parts.contexts[op.at], err);
            } orelse continue;
            chunk.order += before;
            return chunk;
        }
        return null;
    }
    pub fn close(op: *Union) void {
        closeAll(op.inputs);
    }
};

/// INTERSECT and EXCEPT: rows of the first input, by what the others have
pub const Compare = struct {
    base: Base,
    inputs: []const Input,
    types: []const DataType,
    is_except: bool,
    all: bool,
    ready: bool = false,
    table: keys.Table,
    /// For each key how many rows of the first input still find a partner
    left: std.ArrayList(u64) = .empty,

    pub fn close(op: *Compare) void {
        op.table.deinit();
        op.left.deinit(op.base.ctx.allocator());
        closeAll(op.inputs);
    }

    pub fn next(op: *Compare) Error!?Chunk {
        const ctx = op.base.ctx;
        if (!op.ready) {
            try op.count();
            op.ready = true;
        }
        while (true) {
            try ctx.check();
            _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
            const arena = op.base.arena.allocator();
            const chunk = try op.inputs[0].next(arena) orelse return null;
            const numbers = try arena.alloc(u32, chunk.length);
            const encoded = try op.encode(arena, chunk);
            // Without ALL a row that EXCEPT gives is one more that it must not give again
            const known = op.table.count;
            if (op.is_except and !op.all) try op.find(encoded, numbers) else op.table.lookup(encoded, numbers);
            var given = known;
            var rows: std.ArrayList(u32) = .empty;
            for (numbers, 0..) |number, i| {
                const gives = if (op.is_except and !op.all) new: {
                    if (number != given) break :new false;
                    given += 1;
                    break :new true;
                } else found: {
                    if (number == keys.Table.missing or op.left.items[number] == 0) break :found op.is_except;
                    if (op.all) op.left.items[number] -= 1 else op.left.items[number] = 0;
                    break :found !op.is_except;
                };
                if (gives) try rows.append(arena, if (chunk.rows) |r| r[i] else @intCast(i));
            }
            if (rows.items.len > 0) return .{ .columns = chunk.columns, .rows = rows.items, .length = rows.items.len };
        }
    }

    /// Reads all inputs but the first.
    fn count(op: *Compare) Error!void {
        const gpa = op.base.ctx.allocator();
        var here: std.ArrayList(u64) = .empty;
        defer here.deinit(gpa);
        for (op.inputs[1..], 0..) |input, n| {
            here.clearRetainingCapacity();
            try here.appendNTimes(gpa, 0, op.table.count);
            while (true) {
                try op.base.ctx.check();
                _ = op.base.arena.reset(.{ .retain_with_limit = 16 << 20 });
                const arena = op.base.arena.allocator();
                const chunk = try input.next(arena) orelse break;
                const numbers = try arena.alloc(u32, chunk.length);
                try op.find(try op.encode(arena, chunk), numbers);
                try here.appendNTimes(gpa, 0, op.table.count - here.items.len);
                for (numbers) |number| here.items[number] += 1;
            }
            try op.left.appendNTimes(gpa, 0, op.table.count - op.left.items.len);
            for (op.left.items, here.items) |*l, h| l.* = if (op.is_except or n == 0) l.* + h else @min(l.*, h);
        }
    }

    fn encode(op: *Compare, arena: Allocator, chunk: Chunk) Error!keys.Encoded {
        var ev = op.base.evaluator();
        const columns = try arena.alloc(?Array, op.types.len);
        const picks = if (chunk.rows) |rows| picks: {
            const picks = try arena.alloc(columnar.Pick, chunk.length);
            for (picks, rows) |*pick, row| pick.* = .{ .row = row };
            break :picks picks;
        } else null;
        for (columns, chunk.columns, op.types) |*c, from, t| {
            c.* = if (picks) |p| ev.gather(t, &.{from}, p) catch |err| return op.base.failed(&ev, err) else from;
        }
        return keys.encodeAll(arena, null, columns, op.types, chunk.length);
    }

    fn find(op: *Compare, encoded: keys.Encoded, numbers: []u32) Error!void {
        op.table.findAll(encoded, numbers) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyGroups => return op.base.ctx.fail(.{ .start = 0, .end = 0 }, "there are more than 4 billion different rows", .{}),
        };
    }
};
