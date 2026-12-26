//! range(stop), range(start, stop, step) and generate_series, which has `stop`
//! as well.

const std = @import("std");
const columnar = @import("columnar");
const plan = @import("plan");
const operators = @import("operators.zig");
const Allocator = std.mem.Allocator;
const Answer = plan.catalog.Answer;
const Context = operators.Context;
const Error = operators.Error;

const Range = struct {
    start: i64,
    step: i64,
    count: u64,
    source: operators.Source = undefined,

    fn open(context: *const anyopaque, ctx: *Context, positions: []const usize) Error!operators.Reader {
        const self = try ctx.allocator().create(Numbers);
        self.* = .{ .range = @as(*const Range, @ptrCast(@alignCast(context))).*, .arena = .init(ctx.allocator()), .width = positions.len };
        return .{ .context = self, .vtable = &.{ .next = Numbers.next, .close = Numbers.close } };
    }
};

const Numbers = struct {
    range: Range,
    arena: std.heap.ArenaAllocator,
    /// 0 if only the number of rows is wanted
    width: usize,
    at: u64 = 0,
    column: [1]columnar.Array = undefined,

    fn next(context: *anyopaque, _: *Context, max_rows: usize) Error!?operators.Reader.Rows {
        const self: *Numbers = @ptrCast(@alignCast(context));
        const n: usize = @intCast(@min(max_rows, self.range.count - self.at));
        if (n == 0) return null;
        if (self.width > 0) {
            _ = self.arena.reset(.retain_capacity);
            const data = try columnar.allocBuffer(self.arena.allocator(), n * 8);
            for (std.mem.bytesAsSlice(i64, data[0 .. n * 8]), self.at..) |*slot, i| {
                slot.* = @intCast(@as(i128, self.range.start) + @as(i128, self.range.step) * i);
            }
            self.column = .{.{ .type = .int64, .length = n, .data = data.ptr }};
        }
        self.at += n;
        return .{ .columns = self.column[0..self.width], .length = n };
    }

    fn close(context: *anyopaque) void {
        const self: *Numbers = @ptrCast(@alignCast(context));
        const gpa = self.arena.child_allocator;
        self.arena.deinit();
        gpa.destroy(self);
    }
};

/// `unknown` if the function is another one
pub fn table(arena: Allocator, request: plan.catalog.Request) Allocator.Error!Answer {
    const name = request.name orelse return .unknown;
    const is_series = std.ascii.eqlIgnoreCase(name, "generate_series");
    if (!is_series and !std.ascii.eqlIgnoreCase(name, "range")) return .unknown;
    const shown = if (is_series) "generate_series" else "range";
    var given: [3]i64 = undefined;
    const count = request.arguments.len;
    const refused: Answer = .{ .refused = try std.fmt.allocPrint(arena, "{s} takes one to three whole numbers: start, stop and step", .{shown}) };
    if (count == 0 or count > 3) return refused;
    for (request.arguments, given[0..count]) |a, *g| {
        if (a.name != null or a.value != .int) return refused;
        g.* = std.math.cast(i64, a.value.int) orelse return refused;
    }
    const start: i128 = if (count == 1) 0 else given[0];
    const stop: i128 = if (count == 1) given[0] else given[1];
    const step: i128 = if (count == 3) given[2] else 1;
    if (step == 0) return .{ .refused = try std.fmt.allocPrint(arena, "the step of {s} cannot be 0", .{shown}) };
    const distance = if (step > 0) stop - start else start - stop;
    const steps: i128 = @intCast(@abs(step));
    const rows = if (distance < 0) 0 else if (is_series) @divFloor(distance, steps) + 1 else @divFloor(distance + steps - 1, steps);
    const range = try arena.create(Range);
    range.* = .{ .start = @intCast(start), .step = @intCast(step), .count = @intCast(rows) };
    range.source = .{ .context = range, .open = Range.open };
    return .{ .table = .{
        .name = shown,
        .columns = try arena.dupe(@import("types").DataType.Field, &.{.{ .name = shown, .type = .int64, .nullable = false }}),
        .source = &range.source,
    } };
}
