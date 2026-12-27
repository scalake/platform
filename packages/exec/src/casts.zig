//! Casts of columns. Numbers have loops of their own, the rest goes value by
//! value through `types.cast`.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const eval = @import("eval.zig");
const DataType = types.DataType;
const Datum = eval.Datum;
const Error = eval.Error;
const Evaluator = eval.Evaluator;
const Scalar = columnar.array.Scalar;

/// Whether every value of `from` has one in `to`
pub fn isSafe(from: DataType, to: DataType) bool {
    if (from.eql(to)) return true;
    return switch (to) {
        .string => switch (from) {
            .timestamp_tz => false,
            else => true,
        },
        .float64 => from != .string,
        .timestamp => from == .date,
        .decimal => |d| switch (from) {
            .decimal => |f| d.scale >= f.scale and d.precision - d.scale >= f.precision - f.scale,
            .boolean => d.precision > d.scale,
            else => if (from.integerRange()) |r| types.decimal.rescale(r.max, 0, d) != null and types.decimal.rescale(r.min, 0, d) != null else false,
        },
        else => if (from.integerRange()) |r| if (to.integerRange()) |t| t.min <= r.min and t.max >= r.max else false else false,
    };
}

pub fn cast(ev: *Evaluator, e: plan.logical.Expr, d: Datum, is_try: bool) Error!Datum {
    const from = d.array.type;
    const to = e.type;
    if (from.eql(to)) return d;
    if (d.isNothing()) return ev.nothing(to);
    const n = d.array.length;
    if (try numbers(ev, to, d.array)) |array| return .{ .array = array, .constant = d.constant };

    var b: columnar.ValueBuilder = try .init(ev.arena, to);
    for (0..n) |i| {
        const value = try d.array.get(ev.arena, i);
        const out = types.cast(ev.arena, value, from, to, ev.zone) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => if (is_try) .null else return ev.fail(e.span, "{s} {s}", .{ try shown(ev, value, from), switch (err) {
                error.OutOfRange => try std.fmt.allocPrint(ev.arena, "is too large for {s}", .{try ev.typeName(to)}),
                error.DuplicateKey => "would have the same key twice",
                else => try std.fmt.allocPrint(ev.arena, "is no {s}. TRY_CAST gives NULL instead", .{try ev.typeName(to)}),
            } }),
        };
        b.append(out) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return ev.fail(e.span, "a value is too long", .{}),
        };
    }
    return .{ .array = try b.finish(), .constant = d.constant };
}

/// A value for a message
fn shown(ev: *Evaluator, value: types.Value, t: DataType) Error![]const u8 {
    const text = types.cast(ev.arena, value, t, .string, ev.zone) catch return "the value";
    const short = text.bytes[0..columnarSkip(text.bytes, 40)];
    return std.fmt.allocPrint(ev.arena, "'{s}{s}'", .{ short, if (short.len < text.bytes.len) "..." else "" });
}

const columnarSkip = @import("like.zig").skip;

/// Null if this is no cast between numbers, or some value does not fit: then
/// the slow way finds out which.
fn numbers(ev: *Evaluator, to: DataType, a: columnar.Array) Error!?columnar.Array {
    if (a.type == .date and to == .timestamp) {
        const out = try result(ev, i64, to, a);
        for (out[1], a.values(.date)) |*o, day| o.* = @as(i64, day) * types.calendar.micros_per_day;
        return out[0];
    }
    if (a.type == .float32 and to == .float64) {
        const out = try result(ev, f64, to, a);
        for (out[1], a.values(.float32)) |*o, v| o.* = v;
        return out[0];
    }
    switch (a.type) {
        inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal => |_, k| {
            const in = a.values(k);
            const from_scale = if (k == .decimal) a.type.decimal.scale else 0;
            switch (to) {
                .float64 => {
                    if (from_scale > 22) return null;
                    const out = try result(ev, f64, to, a);
                    const unit: f64 = @floatFromInt(types.decimal.pow10(from_scale));
                    for (out[1], in) |*o, v| {
                        // Both exact in a double, so the quotient is rounded once
                        if (k == .decimal and @abs(v) > 1 << 53) return null;
                        // The machine has no instruction for one of 128 bits
                        const small = if (k == .decimal) @as(i64, @truncate(v)) else v;
                        o.* = @as(f64, @floatFromInt(small)) / unit;
                    }
                    return out[0];
                },
                .decimal => |d| {
                    if (d.scale < from_scale) return null;
                    if (k == .decimal and d.scale == from_scale and d.precision >= a.type.decimal.precision) {
                        var same = a;
                        same.type = to;
                        return same;
                    }
                    const out = try result(ev, i128, to, a);
                    const factor = types.decimal.pow10(d.scale - from_scale);
                    const limit = @abs(types.decimal.pow10(d.precision));
                    var failed = false;
                    for (out[1], in) |*o, v| {
                        const product = @mulWithOverflow(@as(i128, v), factor);
                        o.* = product[0];
                        failed = failed or product[1] != 0 or @abs(product[0]) >= limit;
                    }
                    return if (failed) null else out[0];
                },
                inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64 => |_, l| {
                    if (k == .decimal) return null;
                    const out = try result(ev, Scalar(l), to, a);
                    var failed = false;
                    for (out[1], in) |*o, v| {
                        const fits = std.math.cast(Scalar(l), v);
                        o.* = fits orelse 0;
                        failed = failed or fits == null;
                    }
                    return if (failed) null else out[0];
                },
                else => return null,
            }
        },
        else => return null,
    }
}

fn result(ev: *Evaluator, comptime T: type, to: DataType, a: columnar.Array) Error!struct { columnar.Array, []T } {
    const data = try columnar.allocUnfilled(ev.arena, u8, .@"64", @max(1, a.length) * @sizeOf(T));
    const values: [*]T = @ptrCast(data.ptr);
    var out: columnar.Array = .{ .type = to, .length = a.length, .data = data.ptr };
    try functionsValidity(ev, &out, &.{.{ .array = a }});
    return .{ out, values[0..a.length] };
}

const functionsValidity = @import("functions.zig").setValidity;
