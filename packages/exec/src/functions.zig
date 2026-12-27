//! The functions of the registry in `plan`. Most are plain functions on single
//! values; `rows` makes them work on columns.

const std = @import("std");
const types = @import("types");
const columnar = @import("columnar");
const plan = @import("plan");
const casts = @import("casts.zig");
const dates = @import("dates.zig");
const eval = @import("eval.zig");
const kernels = @import("kernels.zig");
const more = @import("more.zig");
const text = types.like;
const regex = types.regex;
const Array = columnar.Array;
const DataType = types.DataType;
const Datum = eval.Datum;
const Error = eval.Error;
const Evaluator = eval.Evaluator;
const Expr = plan.logical.Expr;
const Interval = types.Interval;
const Pick = columnar.Pick;
const Scalar = columnar.array.Scalar;
const decimal = types.decimal;

/// Longest text or list that a function makes out of less
const longest = 256 * 1024 * 1024;

const Handler = *const fn (*Evaluator, Expr, []const Datum, usize) Error!Datum;

/// What a function on single values may say. For `Wrong` it leaves a message in
/// `Evaluator.text`.
pub const RowError = error{ Wrong, OutOfRange, TooLong, OutOfMemory };

pub fn wrong(ev: *Evaluator, comptime format: []const u8, args: anytype) RowError {
    // The arguments may be in there
    const message = try std.fmt.allocPrint(ev.arena, format, args);
    ev.text.clearRetainingCapacity();
    try ev.text.appendSlice(ev.arena, message);
    return error.Wrong;
}

pub fn call(ev: *Evaluator, e: Expr, arguments: []const Datum, length: usize) Error!Datum {
    const name = e.kind.call.function.name;
    const handler = handlers.get(name) orelse return ev.fail(e.span, "{s} is not supported yet", .{name});
    return handler(ev, e, arguments, length);
}

const safe_names: std.StaticStringMap(void) = .initComptime(.{
    .{ "=", {} },         .{ "<>", {} },         .{ "<", {} },           .{ "<=", {} },
    .{ ">", {} },         .{ ">=", {} },         .{ "starts_with", {} }, .{ "ends_with", {} },
    .{ "contains", {} },  .{ "length", {} },     .{ "lower", {} },       .{ "upper", {} },
    .{ "substring", {} }, .{ "left", {} },       .{ "right", {} },       .{ "trim", {} },
    .{ "position", {} },  .{ "element_at", {} }, .{ "coalesce", {} },    .{ "greatest", {} },
    .{ "least", {} },     .{ "year", {} },       .{ "month", {} },       .{ "day", {} },
});

/// Whether it has a value for all arguments
pub fn isSafe(name: []const u8, result: DataType) bool {
    if (result == .float64 or result == .float32) return name.len == 1 and std.mem.indexOfScalar(u8, "+-*/", name[0]) != null;
    return safe_names.has(name);
}

/// Only an ESCAPE can be wrong.
pub fn isLikeWithoutEscape(name: []const u8, arguments: usize) bool {
    return arguments == 2 and (std.mem.eql(u8, name, "like") or std.mem.eql(u8, name, "ilike"));
}

const handlers: std.StaticStringMap(Handler) = .initComptime(.{
    .{ "=", comparison(.eq) },
    .{ "<>", comparison(.ne) },
    .{ "<", comparison(.lt) },
    .{ "<=", comparison(.le) },
    .{ ">", comparison(.gt) },
    .{ ">=", comparison(.ge) },
    .{ "+", arithmetic(.add) },
    .{ "-", arithmetic(.sub) },
    .{ "*", arithmetic(.mul) },
    .{ "/", arithmetic(.div) },
    .{ "//", wholeDivision(false) },
    .{ "%", wholeDivision(true) },
    .{ "^", rows(power) },
    .{ "negate", negate },
    .{ "||", &concatenate },
    .{ "&", rows(bitAnd) },
    .{ "|", rows(bitOr) },
    .{ "xor", rows(bitXor) },
    .{ "<<", rows(shiftLeft) },
    .{ ">>", rows(shiftRight) },
    .{ "bit_not", rows(bitNot) },
    .{ "like", likeAll },
    .{ "ilike", rows(ilike) },
    .{ "glob", rows(glob) },
    .{ "abs", &absolute },
    .{ "sign", &sign },
    .{ "ceil", rounding(.up) },
    .{ "floor", rounding(.down) },
    .{ "trunc", rounding(.zero) },
    .{ "round", rounding(.half) },
    .{ "sqrt", float(squareRoot) },
    .{ "cbrt", float(std.math.cbrt) },
    .{ "exp", float(exponential) },
    .{ "ln", float(naturalLog) },
    .{ "log10", float(commonLog) },
    .{ "log2", float(binaryLog) },
    .{ "sin", float(sine) },
    .{ "cos", float(cosine) },
    .{ "tan", float(tangent) },
    .{ "asin", float(std.math.asin) },
    .{ "acos", float(std.math.acos) },
    .{ "atan", float(std.math.atan) },
    .{ "degrees", float(degrees) },
    .{ "radians", float(radians) },
    .{ "atan2", rows(arcTangent) },
    .{ "pi", rows(pi) },
    .{ "isnan", rows(isNan) },
    .{ "isinf", rows(isInf) },
    .{ "greatest", extreme(.gt) },
    .{ "least", extreme(.lt) },
    .{ "length", &length_ },
    .{ "octet_length", rows(byteLength) },
    .{ "strlen", rows(byteLength) },
    .{ "lower", rows(lower) },
    .{ "upper", rows(upper) },
    .{ "reverse", rows(reverse) },
    .{ "substring", rows(substring) },
    .{ "left", rows(left) },
    .{ "right", rows(right) },
    .{ "trim", rows(trimBoth) },
    .{ "ltrim", rows(trimLeft) },
    .{ "rtrim", rows(trimRight) },
    .{ "lpad", rows(padLeft) },
    .{ "rpad", rows(padRight) },
    .{ "repeat", rows(repeat) },
    .{ "replace", rows(replace) },
    .{ "position", rows(position) },
    .{ "starts_with", rows(startsWith) },
    .{ "ends_with", rows(endsWith) },
    .{ "contains", &contains },
    .{ "split_part", rows(splitPart) },
    .{ "split", &split },
    .{ "concat", &concat },
    .{ "concat_ws", &concat },
    .{ "ascii", rows(ascii) },
    .{ "chr", rows(character) },
    .{ "md5", rows(md5) },
    .{ "regexp_matches", rows(regexMatches) },
    .{ "regexp_full_match", rows(regexFullMatch) },
    .{ "similar_to", rows(similarTo) },
    .{ "regexp_extract", rows(regexExtract) },
    .{ "regexp_replace", rows(regexReplace) },
    .{ "year", dates.part(.year) },
    .{ "quarter", dates.part(.quarter) },
    .{ "month", dates.part(.month) },
    .{ "day", dates.part(.day) },
    .{ "week", dates.part(.week) },
    .{ "dayofweek", dates.part(.dayofweek) },
    .{ "isodow", dates.part(.isodow) },
    .{ "dayofyear", dates.part(.dayofyear) },
    .{ "hour", dates.part(.hour) },
    .{ "minute", dates.part(.minute) },
    .{ "second", dates.part(.second) },
    .{ "millisecond", dates.part(.millisecond) },
    .{ "microsecond", dates.part(.microsecond) },
    .{ "epoch", &dates.epoch },
    .{ "date_trunc", rows(dates.truncate) },
    .{ "date_diff", rows(dates.difference) },
    .{ "make_date", rows(dates.make) },
    .{ "epoch_ms", rows(dates.epochMilliseconds) },
    .{ "last_day", rows(dates.lastDay) },
    .{ "strftime", rows(dates.format) },
    .{ "strptime", rows(dates.parse) },
    .{ "timezone", rows(dates.changeZone) },
    .{ "current_date", rows(dates.today) },
    .{ "now", rows(dates.now) },
    .{ "to_interval", rows(dates.toInterval) },
    .{ "element_at", &elementAt },
    .{ "slice", &slice },
    .{ "list_sort", &listSort },
    .{ "list_distinct", &listDistinct },
    .{ "list_grade_up", &gradeUp },
    .{ "list_reverse", &listReverse },
    .{ "list_position", &listPosition },
    .{ "list_resize", &listResize },
    .{ "list_where", &listWhere },
    .{ "list_select", &listSelect },
    .{ "flatten", &flatten },
    .{ "list_inner_product", vectors(.product) },
    .{ "list_cosine_similarity", vectors(.cosine) },
    .{ "list_distance", vectors(.distance) },
    .{ "range", series(false) },
    .{ "generate_series", series(true) },
    .{ "map_entries", &mapEntries },
    .{ "random", &random },
    .{ "map_from_entries", &mapFromEntries },
    .{ "map_at", &mapAt },
    .{ "map_keys", entries(0) },
    .{ "map_values", entries(1) },
    .{ "typeof", &typeOf },
    .{ "sinh", float(std.math.sinh) },
    .{ "cosh", float(std.math.cosh) },
    .{ "tanh", float(std.math.tanh) },
    .{ "asinh", float(std.math.asinh) },
    .{ "acosh", float(std.math.acosh) },
    .{ "atanh", float(more.atanh) },
    .{ "cot", float(more.cotangent) },
    .{ "even", float(more.even) },
    .{ "gamma", float(more.gamma) },
    .{ "lgamma", float(more.logGamma) },
    .{ "isfinite", rows(more.isFinite) },
    .{ "signbit", rows(more.signBit) },
    .{ "nextafter", rows(more.nextAfter) },
    .{ "fdiv", rows(more.divide) },
    .{ "fmod", rows(more.floorMod) },
    .{ "factorial", rows(more.factorial) },
    .{ "gcd", rows(more.greatestDivisor) },
    .{ "lcm", rows(more.leastMultiple) },
    .{ "levenshtein", rows(more.levenshtein) },
    .{ "damerau_levenshtein", rows(more.damerauLevenshtein) },
    .{ "hamming", rows(more.hamming) },
    .{ "jaccard", rows(more.jaccard) },
    .{ "jaro_similarity", rows(more.jaroSimilarity) },
    .{ "jaro_winkler_similarity", rows(more.jaroWinkler) },
    .{ "sha1", rows(more.sha1) },
    .{ "sha256", rows(more.sha256) },
    .{ "hex", byKind(more.hexText, more.hexNumber) },
    .{ "unhex", rows(more.unhex) },
    .{ "bin", byKind(more.binaryText, more.binaryNumber) },
    .{ "to_base64", rows(more.toBase64) },
    .{ "from_base64", rows(more.fromBase64) },
    .{ "encode", rows(more.encode) },
    .{ "decode", rows(more.decode) },
    .{ "url_encode", rows(more.urlEncode) },
    .{ "url_decode", rows(more.urlDecode) },
    .{ "bit_length", rows(more.bitLength) },
    .{ "unicode", rows(more.unicode) },
    .{ "translate", rows(more.translate) },
    .{ "regexp_escape", rows(more.escapePattern) },
    .{ "format_bytes", rows(more.formatBytes) },
    .{ "formatreadabledecimalsize", rows(more.formatDecimalBytes) },
    .{ "parse_filename", rows(more.fileName) },
    .{ "century", dates.part(.century) },
    .{ "decade", dates.part(.decade) },
    .{ "millennium", dates.part(.millennium) },
    .{ "era", dates.part(.era) },
    .{ "isoyear", dates.part(.isoyear) },
    .{ "yearweek", dates.part(.yearweek) },
    .{ "epoch_us", rows(dates.epochMicroseconds) },
    .{ "epoch_ns", rows(dates.epochNanoseconds) },
    .{ "to_timestamp", rows(dates.fromEpoch) },
    .{ "dayname", rows(dates.dayName) },
    .{ "monthname", rows(dates.monthName) },
    .{ "julian", rows(dates.julian) },
    .{ "days_in_month", rows(dates.daysInMonth) },
    .{ "make_time", rows(dates.makeTime) },
    .{ "make_timestamp", &makeTimestamp },
    .{ "to_microseconds", dates.intervalOf(.microsecond) },
    .{ "to_milliseconds", dates.intervalOf(.millisecond) },
    .{ "to_seconds", dates.intervalOf(.second) },
    .{ "to_minutes", dates.intervalOf(.minute) },
    .{ "to_hours", dates.intervalOf(.hour) },
    .{ "to_days", dates.intervalOf(.day) },
    .{ "to_weeks", dates.intervalOf(.week) },
    .{ "to_months", dates.intervalOf(.month) },
    .{ "to_quarters", dates.intervalOf(.quarter) },
    .{ "to_years", dates.intervalOf(.year) },
    .{ "to_decades", dates.intervalOf(.decade) },
    .{ "to_centuries", dates.intervalOf(.century) },
    .{ "to_millennia", dates.intervalOf(.millennium) },
});

// The generic loop

/// Sets which rows of `out` are null: those where one of `from` is.
pub fn setValidity(ev: *Evaluator, out: *Array, from: []const Datum) Error!void {
    const any = for (from) |d| {
        if (d.array.null_count > 0) break true;
    } else false;
    if (!any or out.length == 0) return;
    const validity = try columnar.allocBuffer(ev.arena, (out.length + 7) / 8);
    @memset(validity[0 .. out.length / 8], 0xff);
    if (out.length % 8 != 0) validity[out.length / 8] = (@as(u8, 1) << @intCast(out.length % 8)) - 1;
    for (from) |d| if (d.array.null_count > 0) for (0..out.length) |i| if (d.isNull(i)) {
        validity[i / 8] &= ~(@as(u8, 1) << @intCast(i % 8));
    };
    out.validity = validity.ptr;
    out.null_count = columnar.array.countUnset(validity.ptr, 0, out.length);
}

/// The values of a fixed column, whatever they mean
fn raw(comptime T: type, a: Array) []const T {
    std.debug.assert(columnar.array.slotSize(a.type) == @sizeOf(T));
    const all: [*]const T = @ptrCast(a.data);
    return all[a.offset..][0..a.length];
}

fn Fixed(comptime T: type) type {
    return struct {
        array: Array,
        values: []T,

        fn init(ev: *Evaluator, t: DataType, length: usize) Error!@This() {
            const data = try columnar.allocBuffer(ev.arena, length * @sizeOf(T));
            const values: [*]T = @ptrCast(data.ptr);
            return .{ .array = .{ .type = t, .length = length, .data = data.ptr }, .values = values[0..length] };
        }
    };
}

/// Collects values that are not all known to be there
fn Out(comptime T: type) type {
    return struct {
        ev: *Evaluator,
        builder: if (T == bool) eval.Bits else if (is_text) Fixed(columnar.View) else Fixed(T),
        blocks: columnar.Blocks = .{},
        validity: ?[*]align(64) u8 = null,
        nulls: usize = 0,

        const is_text = T == []const u8;
        const Self = @This();

        fn init(ev: *Evaluator, t: DataType, length: usize) Error!Self {
            return .{ .ev = ev, .builder = if (T == bool) try ev.bits(length, false) else try .init(ev, t, length) };
        }

        fn put(o: *Self, i: usize, value: ?T) (Error || error{ValueTooLong})!void {
            if (T == bool) return o.builder.put(i, value);
            if (value) |v| {
                o.builder.values[i] = if (is_text) try o.blocks.store(o.ev.arena, v) else v;
                return;
            }
            if (is_text) o.builder.values[i] = .empty;
            if (o.validity == null) {
                o.validity = (try columnar.allocBuffer(o.ev.arena, (o.builder.array.length + 7) / 8)).ptr;
                for (0..o.builder.array.length) |k| columnar.setBit(o.validity.?, k);
            }
            o.validity.?[i / 8] &= ~(@as(u8, 1) << @intCast(i % 8));
            o.nulls += 1;
        }

        fn finish(o: *Self, is_constant: bool) Error!Datum {
            if (T == bool) {
                o.builder.constant = is_constant;
                return o.builder.finish();
            }
            var array = o.builder.array;
            array.validity = o.validity;
            array.null_count = o.nulls;
            if (is_text) array.blocks = try o.blocks.finish(o.ev.arena);
            return .{ .array = array, .constant = is_constant };
        }
    };
}

fn argument(comptime P: type, d: Datum, i: usize) P {
    const row = d.row(i);
    return switch (P) {
        []const u8 => if (d.array.type == .string) d.array.value(.string, row) else d.array.value(.binary, row),
        bool => d.array.value(.boolean, row),
        Array => d.array.elements(row),
        else => raw(P, d.array)[row],
    };
}

/// Makes a function on columns of one on values: `fn (*Evaluator, A, B) R`,
/// where R may have an error or be optional. It is only called without nulls.
/// Trailing optional parameters may have no argument.
pub fn rows(comptime f: anytype) Handler {
    const info = @typeInfo(@TypeOf(f)).@"fn";
    const Returned = info.return_type.?;
    const Value = if (@typeInfo(Returned) == .error_union) @typeInfo(Returned).error_union.payload else Returned;
    const T = if (@typeInfo(Value) == .optional) @typeInfo(Value).optional.child else Value;
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
            const is_constant = eval.allConstant(data);
            const count = if (is_constant) 1 else length;
            var out: Out(T) = try .init(ev, e.type, count);
            for (0..count) |i| {
                const missing = for (data) |d| {
                    if (d.isNull(i)) break true;
                } else false;
                if (missing) {
                    out.put(i, null) catch return error.OutOfMemory;
                    continue;
                }
                var parameters: std.meta.ArgsTuple(@TypeOf(f)) = undefined;
                parameters[0] = ev;
                inline for (info.params[1..], 0..) |p, k| {
                    const P = p.type.?;
                    if (@typeInfo(P) == .optional) {
                        parameters[k + 1] = if (k < data.len) argument(@typeInfo(P).optional.child, data[k], i) else null;
                    } else parameters[k + 1] = argument(P, data[k], i);
                }
                ev.types = .{
                    .first = if (data.len > 0) data[0].array.type else e.type,
                    .last = if (data.len > 0) data[data.len - 1].array.type else e.type,
                    .result = e.type,
                };
                ev.text.clearRetainingCapacity();
                const value: Value = if (@typeInfo(Returned) != .error_union) @call(.auto, f, parameters) else @call(.auto, f, parameters) catch |err| return failed(ev, e, err);
                out.put(i, value) catch |err| return failed(ev, e, switch (err) {
                    error.ValueTooLong => error.TooLong,
                    else => error.OutOfMemory,
                });
            }
            return out.finish(is_constant);
        }
    }.run;
}

pub fn failed(ev: *Evaluator, e: Expr, err: RowError) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Wrong => ev.fail(e.span, "{s}", .{ev.text.items}),
        error.OutOfRange => ev.fail(e.span, "the result is too large for {s}", .{try ev.typeName(e.type)}),
        error.TooLong => ev.fail(e.span, "the result is too long", .{}),
    };
}

// Comparison

fn side(comptime T: type, d: Datum) kernels.Side(T) {
    const values = raw(T, d.array);
    return if (d.constant) .{ .one = values[0] } else .{ .many = values };
}

fn comparison(comptime op: kernels.Comparison) Handler {
    return &struct {
        fn run(ev: *Evaluator, _: Expr, data: []const Datum, length: usize) Error!Datum {
            return compare(ev, op, data[0], data[1], length);
        }
    }.run;
}

pub fn compare(ev: *Evaluator, comptime op: kernels.Comparison, a: Datum, b: Datum, length: usize) Error!Datum {
    if (a.isNothing() or b.isNothing()) return ev.nothing(.boolean);
    const data = [_]Datum{ a, b };
    var out = try ev.bitsFor(&data, length);
    if (op == .eq or op == .ne) switch (a.array.type) {
        .string, .binary => {
            const many, const one = if (b.constant) .{ a, b } else .{ b, a };
            if (one.constant and !many.constant) {
                const wanted: Text = .of(textOf(one.array, 0));
                findTexts(many.array, (&wanted)[0..1], out.values, op == .ne);
                var d = out.finish();
                try setValidity(ev, &d.array, &data);
                return d;
            }
        },
        else => {},
    };
    switch (a.array.type) {
        .boolean, .string, .binary, .interval, .list, .@"struct", .map => {
            for (0..out.length) |i| {
                out.put(i, if (a.isNull(i) or b.isNull(i)) null else op.holds(eval.order(a.array, a.row(i), b.array, b.row(i))));
            }
            return out.finish();
        },
        inline else => |_, k| {
            const T = Scalar(k);
            kernels.compare(op, T, true, side(T, a), side(T, b), out.values, out.length);
            var d = out.finish();
            try setValidity(ev, &d.array, &data);
            return d;
        },
    }
}

fn textOf(a: Array, row: usize) []const u8 {
    return if (a.type == .string) a.value(.string, row) else a.value(.binary, row);
}

/// A text to compare many with
const Text = struct {
    /// Its length, and as many of its first bytes as a view has of it
    bits: u128,
    mask: u128,
    /// If the view has only some
    whole: ?[]const u8,

    const View = columnar.array.View;

    fn of(bytes: []const u8) Text {
        var view: [16]u8 = @splat(0);
        var mask: [16]u8 = @splat(0);
        const is_short = bytes.len <= View.inline_max;
        const count = if (is_short) bytes.len else 4;
        view[0..4].* = std.mem.toBytes(@as(u32, @intCast(bytes.len)));
        @memcpy(view[4..][0..count], bytes[0..count]);
        // What follows a short text may be anything
        @memset(mask[0 .. 4 + count], 0xff);
        return .{ .bits = @bitCast(view), .mask = @bitCast(mask), .whole = if (is_short) null else bytes };
    }

    inline fn is(t: *const Text, a: Array, view: u128, row: usize) bool {
        if (view & t.mask != t.bits) return false;
        const bytes = t.whole orelse return true;
        return !a.isNull(row) and std.mem.eql(u8, textOf(a, row), bytes);
    }
};

/// Sets the bits of the rows with one of the texts, or of the others. Those of nulls
/// may be anything.
fn findTexts(a: Array, wanted: []const Text, out: [*]u8, negated: bool) void {
    const views: []const [16]u8 = @ptrCast(a.views());
    var i: usize = 0;
    while (i < views.len) : (i += 8) {
        var bits: u8 = 0;
        for (views[i..@min(views.len, i + 8)], 0..) |*view, k| {
            const v: u128 = @bitCast(view.*);
            var found = false;
            for (wanted) |*w| found = found or w.is(a, v, i + k);
            bits |= @as(u8, @intFromBool(found)) << @intCast(k);
        }
        out[i / 8] = if (negated) ~bits else bits;
    }
}

/// IN with texts that are known. Null for anything else.
pub fn isOneOf(ev: *Evaluator, operand: Datum, items: []const Expr, length: usize) Error!?Datum {
    if (operand.constant or (operand.array.type != .string and operand.array.type != .binary)) return null;
    const wanted = try ev.arena.alloc(Text, items.len);
    for (wanted, items) |*w, item| {
        if (item.kind != .constant or item.kind.constant != .bytes) return null;
        w.* = .of(item.kind.constant.bytes);
    }
    var out = try ev.bits(length, false);
    findTexts(operand.array, wanted, out.values, false);
    var d = out.finish();
    try setValidity(ev, &d.array, &.{operand});
    return d;
}

/// LIKE, faster if the pattern is known
fn likeAll(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    const a = data[0];
    if (data.len == 2 and data[1].constant and !data[1].isNothing() and !a.constant and a.array.type == .string and data[1].array.type == .string) {
        if (try text.Pattern.of(ev.arena, data[1].array.value(.string, 0))) |pattern| {
            var out = try ev.bits(length, false);
            for (0..length) |i| {
                if (!a.array.isNull(i) and pattern.fits(a.array.value(.string, i))) columnar.setBit(out.values, i);
            }
            var d = out.finish();
            try setValidity(ev, &d.array, data[0..1]);
            return d;
        }
    }
    return rows(like)(ev, e, data, length);
}

// Arithmetic

fn arithmetic(comptime op: kernels.Arithmetic) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
            switch (e.type) {
                inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .float32, .float64, .decimal => |_, k| {
                    const T = Scalar(k);
                    const is_float = k == .float32 or k == .float64;
                    // A date less a date
                    if (data[0].array.type == .date) return if (op == .sub) dates.subtract_dates(ev, e, data, length) else unreachable;
                    if (op == .div and !is_float) unreachable;
                    const is_constant = eval.allConstant(data);
                    var out: Fixed(T) = try .init(ev, e.type, if (is_constant) 1 else length);
                    try setValidity(ev, &out.array, data);
                    const a = side(T, data[0]);
                    const b = side(T, data[1]);
                    if (op == .div and !is_float) unreachable else {
                        const overflow = kernels.calculate(op, T, true, a, b, out.values);
                        const limit: u128 = if (k == .decimal) @abs(decimal.pow10(e.type.decimal.precision)) else 0;
                        // Shorter decimals have room for every result
                        const check = k == .decimal and e.type.decimal.precision == decimal.max_precision;
                        if (overflow or check) for (out.values, 0..) |v, i| {
                            if (out.array.isNull(i)) continue;
                            const x = raw(T, data[0].array)[data[0].row(i)];
                            const y = raw(T, data[1].array)[data[1].row(i)];
                            if (kernels.calculateOne(op, T, x, y) != null and (!check or @abs(@as(i128, if (is_float) 0 else v)) < limit)) continue;
                            return ev.fail(e.span, "{s} {s} {s} is too large for {s}", .{
                                try written(ev, data[0], i), e.kind.call.function.name, try written(ev, data[1], i), try ev.typeName(e.type),
                            });
                        };
                    }
                    return .{ .array = out.array, .constant = is_constant };
                },
                else => return dates.calculate(ev, e, data, length, op),
            }
        }
    }.run;
}

fn written(ev: *Evaluator, d: Datum, i: usize) Error![]const u8 {
    const value = try d.array.get(ev.arena, d.row(i));
    const out = types.cast(ev.arena, value, d.array.type, .string, ev.zone) catch return "?";
    return out.bytes;
}

/// `//` rounds towards zero, `%` is what it leaves.
fn wholeDivision(comptime is_rest: bool) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            switch (e.type) {
                inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal, .float32, .float64 => |_, k| {
                    return rows(struct {
                        fn f(ev_: *Evaluator, a: Scalar(k), b: Scalar(k)) RowError!Scalar(k) {
                            const is_float = k == .float32 or k == .float64;
                            if (b == 0 and !(is_float and is_rest)) return wrong(ev_, "division by zero. NULLIF(x, 0) gives NULL instead", .{});
                            if (is_float) return if (is_rest) (if (b == 0 or std.math.isInf(a) or std.math.isNan(a) or std.math.isNan(b)) std.math.nan(Scalar(k)) else if (std.math.isInf(b)) a else @rem(a, @abs(b))) else @trunc(a / b);
                            if (@typeInfo(Scalar(k)).int.signedness == .signed and b == -1) {
                                return if (is_rest) 0 else std.math.negate(a) catch error.OutOfRange;
                            }
                            return if (is_rest) @rem(a, b) else @divTrunc(a, b);
                        }
                    }.f)(ev, e, data, length);
                },
                else => unreachable,
            }
        }
    }.run;
}

const negate: Handler = &struct {
    fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
        switch (e.type) {
            .interval => return rows(dates.negate)(ev, e, data, length),
            inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal, .float32, .float64 => |_, k| {
                return rows(struct {
                    fn f(_: *Evaluator, a: Scalar(k)) RowError!Scalar(k) {
                        if (k == .float32 or k == .float64) return -a;
                        return std.math.sub(Scalar(k), 0, a) catch error.OutOfRange;
                    }
                }.f)(ev, e, data, length);
            },
            else => unreachable,
        }
    }
}.run;

fn absolute(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    switch (e.type) {
        inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal, .float32, .float64 => |_, k| {
            return rows(struct {
                fn f(_: *Evaluator, a: Scalar(k)) RowError!Scalar(k) {
                    if (k == .float32 or k == .float64) return @abs(a);
                    return std.math.cast(Scalar(k), @abs(a)) orelse error.OutOfRange;
                }
            }.f)(ev, e, data, length);
        },
        else => unreachable,
    }
}

fn sign(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    switch (data[0].array.type) {
        inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64, .decimal, .float32, .float64 => |_, k| {
            return rows(struct {
                fn f(_: *Evaluator, a: Scalar(k)) i8 {
                    return if (a > 0) 1 else if (a < 0) -1 else 0;
                }
            }.f)(ev, e, data, length);
        },
        else => unreachable,
    }
}

const Rounding = enum { up, down, zero, half };

fn rounding(comptime how: Rounding) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            switch (data[0].array.type) {
                .decimal => return rows(roundDecimal)(ev, e, data, length),
                inline .float32, .float64 => |_, k| return rows(struct {
                    fn f(_: *Evaluator, a: Scalar(k), digits: ?i64) Scalar(k) {
                        return roundFloat(Scalar(k), a, digits orelse 0);
                    }
                }.f)(ev, e, data, length),
                inline .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64 => |_, k| {
                    if (data.len == 1) return data[0];
                    return rows(struct {
                        fn f(_: *Evaluator, a: Scalar(k), digits: ?i64) RowError!Scalar(k) {
                            return std.math.cast(Scalar(k), roundWhole(a, digits.?)) orelse error.OutOfRange;
                        }
                    }.f)(ev, e, data, length);
                },
                else => unreachable,
            }
        }

        fn roundFloat(comptime T: type, a: T, digits: i64) T {
            if (digits == 0) return switch (how) {
                .up => @ceil(a),
                .down => @floor(a),
                .zero => @trunc(a),
                .half => @round(a),
            };
            const unit = std.math.pow(f64, 10, @floatFromInt(@min(400, @abs(std.math.clamp(digits, -400, 400)))));
            const result = if (digits > 0) roundHalf(@as(f64, a) * unit, a, unit, false) / unit else roundHalf(@as(f64, a) / unit, a, unit, true) * unit;
            if (!std.math.isFinite(a)) return a;
            // Too many digits to change anything
            if (!std.math.isFinite(result)) return if (digits < 0) 0 else a;
            return @floatCast(result);
        }

        /// Rounds `scaled`, which is `a` times or over `unit`. If it only became a
        /// half by rounding, `a` decides: 0.15 is a bit less than it seems.
        fn roundHalf(scaled: f64, a: f64, unit: f64, is_quotient: bool) f64 {
            const rounded = @round(scaled);
            if (@abs(rounded - scaled) != 0.5) return rounded;
            // How much the exact value is above `scaled`
            const missing = if (is_quotient) -@mulAdd(f64, scaled, unit, -a) else @mulAdd(f64, a, unit, -scaled);
            return if (missing * scaled < 0) @trunc(scaled) else rounded;
        }

        fn roundWhole(a: i128, digits: i64) i128 {
            if (digits >= 0) return a;
            if (digits < -38) return 0;
            const places: u8 = @intCast(-digits);
            return decimal.toInteger(a, places) * decimal.pow10(places);
        }

        fn roundDecimal(ev: *Evaluator, a: i128, digits: ?i64) RowError!i128 {
            const from = ev.types.first.decimal;
            const to = ev.types.result.decimal;
            const lost: usize = from.scale - to.scale;
            const unit = decimal.pow10(lost);
            var out = switch (how) {
                .up => -@divFloor(-a, unit),
                .down => @divFloor(a, unit),
                .zero => @divTrunc(a, unit),
                .half => decimal.toInteger(a, @intCast(lost)),
            };
            // Fewer digits than the type has, or none before the point
            if (digits) |d| if (d < to.scale) {
                const places = to.scale - @max(d, -60);
                if (places > decimal.max_precision) return 0;
                out = decimal.toInteger(a, @intCast(@min(38, places + @as(i64, @intCast(lost)))));
                if (places + @as(i64, @intCast(lost)) > 38) return 0;
                out = std.math.mul(i128, out, decimal.pow10(@intCast(places))) catch return error.OutOfRange;
            };
            return decimal.fit(out, to.precision) orelse error.OutOfRange;
        }
    }.run;
}

fn extreme(comptime wanted: std.math.Order) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            const is_constant = eval.allConstant(data);
            const picks = try ev.arena.alloc(Pick, if (is_constant) 1 else length);
            for (picks, 0..) |*p, i| {
                p.* = .none;
                for (data, 0..) |d, k| {
                    if (d.isNull(i)) continue;
                    if (p.part == Pick.none.part or eval.order(d.array, d.row(i), data[p.part].array, p.row) == wanted) p.* = .{ .part = @intCast(k), .row = @intCast(d.row(i)) };
                }
            }
            return .{ .array = try ev.gather(e.type, try ev.arrays(data), picks), .constant = is_constant };
        }
    }.run;
}

// Floats

fn float(comptime f: anytype) Handler {
    return rows(struct {
        fn run(_: *Evaluator, x: f64) f64 {
            return f(x);
        }
    }.run);
}
/// For text and bytes, or for a number
fn byKind(comptime of_text: anytype, comptime of_number: anytype) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            return (if (data[0].array.type == .int64) rows(of_number) else rows(of_text))(ev, e, data, length);
        }
    }.run;
}
fn makeTimestamp(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return (if (data.len == 1) rows(dates.fromMicroseconds) else rows(dates.makeTimestamp))(ev, e, data, length);
}
fn squareRoot(x: f64) f64 {
    return @sqrt(x);
}
fn exponential(x: f64) f64 {
    return @exp(x);
}
fn naturalLog(x: f64) f64 {
    return @log(x);
}
fn commonLog(x: f64) f64 {
    return @log10(x);
}
fn binaryLog(x: f64) f64 {
    return @log2(x);
}
fn sine(x: f64) f64 {
    return @sin(x);
}
fn cosine(x: f64) f64 {
    return @cos(x);
}
fn tangent(x: f64) f64 {
    return @tan(x);
}
fn degrees(x: f64) f64 {
    return x * (180.0 / std.math.pi);
}
fn radians(x: f64) f64 {
    return x * (std.math.pi / 180.0);
}
fn power(_: *Evaluator, x: f64, y: f64) f64 {
    return std.math.pow(f64, x, y);
}
fn arcTangent(_: *Evaluator, y: f64, x: f64) f64 {
    return std.math.atan2(y, x);
}
fn pi(_: *Evaluator) f64 {
    return std.math.pi;
}
fn isNan(_: *Evaluator, x: f64) bool {
    return std.math.isNan(x);
}
fn isInf(_: *Evaluator, x: f64) bool {
    return std.math.isInf(x);
}

// Bits

fn bitAnd(_: *Evaluator, a: i64, b: i64) i64 {
    return a & b;
}
fn bitOr(_: *Evaluator, a: i64, b: i64) i64 {
    return a | b;
}
fn bitXor(_: *Evaluator, a: i64, b: i64) i64 {
    return a ^ b;
}
fn bitNot(_: *Evaluator, a: i64) i64 {
    return ~a;
}
fn shiftLeft(ev: *Evaluator, a: i64, n: i64) RowError!i64 {
    if (n < 0 or a < 0) return wrong(ev, "<< takes no negative numbers", .{});
    if (a == 0) return 0;
    if (n > 62) return error.OutOfRange;
    return std.math.shlExact(i64, a, @intCast(n)) catch error.OutOfRange;
}
fn shiftRight(ev: *Evaluator, a: i64, n: i64) RowError!i64 {
    if (n < 0) return wrong(ev, ">> takes no negative distance", .{});
    return a >> @intCast(@min(63, n));
}

// Text

fn like(ev: *Evaluator, value: []const u8, pattern: []const u8, escape: ?[]const u8) RowError!bool {
    try checkEscape(ev, pattern, escape orelse "");
    return text.like(value, pattern, escape orelse "");
}

fn glob(_: *Evaluator, value: []const u8, pattern: []const u8) bool {
    return text.glob(value, pattern);
}

fn ilike(ev: *Evaluator, value: []const u8, pattern: []const u8, escape: ?[]const u8) RowError!bool {
    try checkEscape(ev, pattern, escape orelse "");
    ev.more_text.clearRetainingCapacity();
    try text.changeCase(ev.arena, &ev.text, value, .lower);
    try text.changeCase(ev.arena, &ev.more_text, pattern, .lower);
    const end = ev.more_text.items.len;
    try text.changeCase(ev.arena, &ev.more_text, escape orelse "", .lower);
    return text.like(ev.text.items, ev.more_text.items[0..end], ev.more_text.items[end..]);
}

pub const Pattern = struct {
    text: []const u8 = "",
    options: []const u8 = "",
    compiled: ?regex.Regex = null,
    global: bool = false,
    matcher: ?regex.Matcher = null,
};

/// Gets `Evaluator.regex` ready for a pattern
fn usePattern(ev: *Evaluator, pattern: []const u8, options: ?[]const u8, can_be_global: bool) RowError!*Pattern {
    const p = &ev.regex;
    const letters = options orelse "";
    if (p.matcher == null) p.matcher = .{ .gpa = ev.arena };
    if (p.compiled != null and std.mem.eql(u8, p.text, pattern) and std.mem.eql(u8, p.options, letters)) return p;
    p.compiled = null;
    p.global = false;
    var o: regex.Options = .{};
    var is_literal = false;
    for (letters) |c| switch (c) {
        'c' => o.ignore_case = false,
        'i' => o.ignore_case = true,
        'l' => is_literal = true,
        'm', 'n', 'p' => o.dot_newline = false,
        's' => o.dot_newline = true,
        ' ', '\t', '\n' => {},
        'g' => if (can_be_global) {
            p.global = true;
        } else return wrong(ev, "the option g is only for regexp_replace", .{}),
        else => return wrong(ev, "there is no option {c} for a regular expression", .{c}),
    };
    p.text = try ev.arena.dupe(u8, pattern);
    p.options = try ev.arena.dupe(u8, letters);
    var source = p.text;
    if (is_literal) {
        // Every character that could mean something is escaped
        var out: std.ArrayList(u8) = .empty;
        for (pattern) |c| {
            if (c < 128 and !std.ascii.isAlphanumeric(c) and c != '_') try out.append(ev.arena, '\\');
            try out.append(ev.arena, c);
        }
        source = out.items;
    }
    var message: []const u8 = "";
    p.compiled = regex.Regex.compile(ev.arena, source, o, &message) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return wrong(ev, "the regular expression '{s}' cannot be used: {s}", .{ pattern, message }),
    };
    return p;
}

fn findPattern(ev: *Evaluator, p: *Pattern, value: []const u8, from: usize, whole: bool, slots: []regex.Slot) RowError!bool {
    return p.matcher.?.match(&p.compiled.?, value, from, whole, slots) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLong => wrong(ev, "a text of {d} bytes is too long for this regular expression", .{value.len}),
    };
}

fn regexMatches(ev: *Evaluator, value: []const u8, pattern: []const u8, options: ?[]const u8) RowError!bool {
    return findPattern(ev, try usePattern(ev, pattern, options, false), value, 0, false, &.{});
}
fn regexFullMatch(ev: *Evaluator, value: []const u8, pattern: []const u8, options: ?[]const u8) RowError!bool {
    return findPattern(ev, try usePattern(ev, pattern, options, false), value, 0, true, &.{});
}
fn similarTo(ev: *Evaluator, value: []const u8, pattern: []const u8) RowError!bool {
    return regexFullMatch(ev, value, pattern, null);
}

/// Empty without a match
fn regexExtract(ev: *Evaluator, value: []const u8, pattern: []const u8, group: ?i64, options: ?[]const u8) RowError![]const u8 {
    const p = try usePattern(ev, pattern, options, false);
    const g = group orelse 0;
    if (g < 0 or g > 9) return wrong(ev, "the group must be from 0 to 9", .{});
    if (g >= p.compiled.?.groups) return "";
    var slots: [20]regex.Slot = undefined;
    const at: usize = @intCast(2 * g);
    if (!try findPattern(ev, p, value, 0, false, slots[0 .. at + 2]) or slots[at] == regex.unset) return "";
    return value[slots[at]..slots[at + 1]];
}

/// The first match, or all with the option g. In `with`, \\1 is a group.
fn regexReplace(ev: *Evaluator, value: []const u8, pattern: []const u8, with: []const u8, options: ?[]const u8) RowError![]const u8 {
    const p = try usePattern(ev, pattern, options, true);
    var highest: usize = 0;
    var i: usize = 0;
    while (i < with.len) : (i += 1) if (with[i] == '\\') {
        i += 1;
        if (i < with.len and with[i] == '\\') continue;
        if (i == with.len or !std.ascii.isDigit(with[i])) return wrong(ev, "in '{s}' a \\ needs a digit or a second \\ behind it", .{with});
        highest = @max(highest, with[i] - '0');
    };
    if (highest >= p.compiled.?.groups) return wrong(ev, "'{s}' asks for group {d}, and the regular expression has {d}", .{ with, highest, p.compiled.?.groups - 1 });

    var slots: [20]regex.Slot = undefined;
    var at: usize = 0;
    var end_before: ?usize = null;
    while (at <= value.len and try findPattern(ev, p, value, at, false, slots[0 .. 2 * highest + 2])) {
        try ev.text.appendSlice(ev.arena, value[at..slots[0]]);
        if (slots[0] == slots[1] and end_before != null and end_before.? == slots[0]) {
            // Not a second time at the end of the last match
            at = slots[0];
            if (at == value.len) break;
            const n = text.step(value[at..]);
            try ev.text.appendSlice(ev.arena, value[at..][0..n]);
            at += n;
            continue;
        }
        i = 0;
        while (i < with.len) : (i += 1) {
            if (with[i] == '\\') {
                i += 1;
                if (with[i] != '\\') {
                    const g = 2 * @as(usize, with[i] - '0');
                    if (slots[g] != regex.unset) try ev.text.appendSlice(ev.arena, value[slots[g]..slots[g + 1]]);
                    continue;
                }
            }
            try ev.text.append(ev.arena, with[i]);
        }
        at = slots[1];
        end_before = at;
        if (!p.global) break;
    }
    if (at < value.len) try ev.text.appendSlice(ev.arena, value[at..]);
    return ev.text.items;
}

fn checkEscape(ev: *Evaluator, pattern: []const u8, escape: []const u8) RowError!void {
    if (escape.len == 0) return;
    if (text.countCharacters(escape) != 1) return wrong(ev, "ESCAPE takes one character", .{});
    if (text.endsWithEscape(pattern, escape)) return wrong(ev, "the pattern ends with its escape character", .{});
}

fn length_(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return (if (data[0].array.type == .list) rows(countElements) else rows(countCharacters))(ev, e, data, length);
}
fn countElements(_: *Evaluator, list: Array) i64 {
    return @intCast(list.length);
}
fn countCharacters(_: *Evaluator, value: []const u8) i64 {
    return @intCast(text.countCharacters(value));
}
fn byteLength(_: *Evaluator, value: []const u8) i64 {
    return @intCast(value.len);
}
fn lower(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    try text.changeCase(ev.arena, &ev.text, value, .lower);
    return ev.text.items;
}
fn upper(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    try text.changeCase(ev.arena, &ev.text, value, .upper);
    return ev.text.items;
}
fn reverse(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    const out = try ev.text.addManyAsSlice(ev.arena, value.len);
    var i: usize = 0;
    while (i < value.len) {
        const n = text.step(value[i..]);
        @memcpy(out[value.len - i - n ..][0..n], value[i..][0..n]);
        i += n;
    }
    return out;
}

/// Characters from `start` up to `end`, both may be out of the text
fn characters(value: []const u8, start: i128, end: i128) []const u8 {
    if (end <= start or end <= 0) return "";
    const from = text.skip(value, @intCast(std.math.clamp(start, 0, std.math.maxInt(i64))));
    const count = end - @max(0, start);
    return value[from..][0..text.skip(value[from..], @intCast(@min(count, std.math.maxInt(i64))))];
}

/// Positions count from 1, negative ones from the end. A negative length takes
/// what is before.
fn substring(_: *Evaluator, value: []const u8, from: i64, count: ?i64) []const u8 {
    const start: i128 = if (from > 0) @as(i128, from) - 1 else if (from < 0) @as(i128, @intCast(text.countCharacters(value))) + from else -1;
    const end = if (count) |c| start + c else std.math.maxInt(i64);
    return characters(value, @min(start, end), @max(start, end));
}
fn left(_: *Evaluator, value: []const u8, count: i64) []const u8 {
    return characters(value, 0, if (count >= 0) count else @as(i128, @intCast(text.countCharacters(value))) + count);
}
fn right(_: *Evaluator, value: []const u8, count: i64) []const u8 {
    const total: i128 = @intCast(text.countCharacters(value));
    return characters(value, if (count >= 0) total - count else -@as(i128, count), total);
}

fn has(set: []const u8, letter: []const u8) bool {
    var i: usize = 0;
    while (i < set.len) {
        const n = text.step(set[i..]);
        if (std.mem.eql(u8, set[i..][0..n], letter)) return true;
        i += n;
    }
    return false;
}
fn trimLeft(_: *Evaluator, value: []const u8, set: ?[]const u8) []const u8 {
    var i: usize = 0;
    while (i < value.len) {
        const n = text.step(value[i..]);
        if (!has(set orelse " ", value[i..][0..n])) break;
        i += n;
    }
    return value[i..];
}
fn trimRight(_: *Evaluator, value: []const u8, set: ?[]const u8) []const u8 {
    var end = value.len;
    while (end > 0) {
        var start = end - 1;
        while (start > 0 and value[start] & 0xc0 == 0x80) start -= 1;
        if (!has(set orelse " ", value[start..end])) break;
        end = start;
    }
    return value[0..end];
}
fn trimBoth(ev: *Evaluator, value: []const u8, set: ?[]const u8) []const u8 {
    return trimLeft(ev, trimRight(ev, value, set), set);
}

fn pad(ev: *Evaluator, value: []const u8, width: i64, filler: []const u8, comptime at_left: bool) RowError![]const u8 {
    const wanted: usize = @intCast(std.math.clamp(width, 0, longest));
    if (width > longest) return error.TooLong;
    const have = text.countCharacters(value);
    if (have >= wanted) return value[0..text.skip(value, wanted)];
    if (filler.len == 0) return wrong(ev, "there is nothing to fill up with", .{});
    if (!at_left) try ev.text.appendSlice(ev.arena, value);
    var i: usize = 0;
    for (0..wanted - have) |_| {
        const n = text.step(filler[i..]);
        try ev.text.appendSlice(ev.arena, filler[i..][0..n]);
        i = if (i + n == filler.len) 0 else i + n;
    }
    if (at_left) try ev.text.appendSlice(ev.arena, value);
    return ev.text.items;
}
fn padLeft(ev: *Evaluator, value: []const u8, width: i64, filler: []const u8) RowError![]const u8 {
    return pad(ev, value, width, filler, true);
}
fn padRight(ev: *Evaluator, value: []const u8, width: i64, filler: []const u8) RowError![]const u8 {
    return pad(ev, value, width, filler, false);
}
fn repeat(ev: *Evaluator, value: []const u8, count: i64) RowError![]const u8 {
    if (count <= 0 or value.len == 0) return "";
    if (@as(u128, value.len) * @abs(count) > longest) return error.TooLong;
    for (0..@intCast(count)) |_| try ev.text.appendSlice(ev.arena, value);
    return ev.text.items;
}
fn replace(ev: *Evaluator, value: []const u8, old: []const u8, new: []const u8) RowError![]const u8 {
    if (old.len == 0) return value;
    var rest = value;
    while (std.mem.indexOf(u8, rest, old)) |at| {
        if (ev.text.items.len + at + new.len > longest) return error.TooLong;
        try ev.text.appendSlice(ev.arena, rest[0..at]);
        try ev.text.appendSlice(ev.arena, new);
        rest = rest[at + old.len ..];
    }
    try ev.text.appendSlice(ev.arena, rest);
    return ev.text.items;
}
fn position(_: *Evaluator, value: []const u8, part: []const u8) i64 {
    const at = std.mem.indexOf(u8, value, part) orelse return 0;
    return @intCast(text.countCharacters(value[0..at]) + 1);
}
fn startsWith(_: *Evaluator, value: []const u8, part: []const u8) bool {
    return std.mem.startsWith(u8, value, part);
}
fn endsWith(_: *Evaluator, value: []const u8, part: []const u8) bool {
    return std.mem.endsWith(u8, value, part);
}
fn containsText(_: *Evaluator, value: []const u8, part: []const u8) bool {
    return std.mem.indexOf(u8, value, part) != null;
}

/// Goes through the parts between separators. An empty one splits into
/// characters.
const Parts = struct {
    rest: ?[]const u8,
    separator: []const u8,

    fn init(value: []const u8, separator: []const u8) Parts {
        return .{ .rest = if (value.len == 0 and separator.len == 0) null else value, .separator = separator };
    }
    fn next(p: *Parts) ?[]const u8 {
        const rest = p.rest orelse return null;
        if (p.separator.len == 0) {
            const n = text.step(rest);
            p.rest = if (n == rest.len) null else rest[n..];
            return rest[0..n];
        }
        const at = std.mem.indexOf(u8, rest, p.separator) orelse {
            p.rest = null;
            return rest;
        };
        p.rest = rest[at + p.separator.len ..];
        return rest[0..at];
    }
};
fn splitPart(_: *Evaluator, value: []const u8, separator: []const u8, index: i64) []const u8 {
    var wanted: i128 = index;
    if (index < 0) {
        var total: i128 = 0;
        var parts: Parts = .init(value, separator);
        while (parts.next() != null) total += 1;
        wanted = total + index + 1;
    }
    if (wanted <= 0) return "";
    var parts: Parts = .init(value, separator);
    var i: i128 = 1;
    while (parts.next()) |part| : (i += 1) if (i == wanted) return part;
    return "";
}
fn split(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    var out: Lists = try .init(ev, data, length);
    var parts_: columnar.Builder(.string) = .init(ev.arena);
    for (0..out.length) |i| {
        if (!out.isNull(i)) {
            var parts: Parts = .init(argument([]const u8, data[0], i), argument([]const u8, data[1], i));
            while (parts.next()) |part| parts_.append(part) catch |err| return failed(ev, e, if (err == error.OutOfMemory) error.OutOfMemory else error.TooLong);
        }
        out.offsets[i + 1] = std.math.cast(i32, parts_.length) orelse return failed(ev, e, error.TooLong);
    }
    return out.finish(ev, e.type, try parts_.finish());
}

fn ascii(_: *Evaluator, value: []const u8) i32 {
    if (value.len == 0) return 0;
    return std.unicode.utf8Decode(value[0..text.step(value)]) catch 0;
}
fn character(ev: *Evaluator, code: i64) RowError![]const u8 {
    const out = try ev.text.addManyAsArray(ev.arena, 4);
    const n = std.unicode.utf8Encode(std.math.cast(u21, code) orelse std.math.maxInt(u21), out) catch return wrong(ev, "there is no character {d}", .{code});
    return out[0..n];
}
fn md5(ev: *Evaluator, value: []const u8) RowError![]const u8 {
    var digest: [16]u8 = undefined;
    std.crypto.hash.Md5.hash(value, &digest, .{});
    try ev.text.appendSlice(ev.arena, &std.fmt.bytesToHex(digest, .lower));
    return ev.text.items;
}

fn concatenate(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    if (e.type != .list) return rows(struct {
        fn f(ev_: *Evaluator, a: []const u8, b: []const u8) RowError![]const u8 {
            try ev_.text.appendSlice(ev_.arena, a);
            try ev_.text.appendSlice(ev_.arena, b);
            return ev_.text.items;
        }
    }.f)(ev, e, data, length);
    return pickElements(ev, e, data, length, struct {
        fn f(_: *Evaluator, d: []const Datum, i: usize, picks: *Picker) Error!void {
            for (d, 0..) |list, part| for (0..list.array.elements(list.row(i)).length) |k| try picks.add(part, list, i, k);
        }
    }.f);
}

/// CONCAT leaves out nulls, and so does CONCAT_WS but for the separator.
fn concat(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    const with_separator = std.mem.eql(u8, e.kind.call.function.name, "concat_ws");
    const parts = try ev.arena.alloc(Datum, data.len);
    for (parts, data) |*p, d| p.* = if (types.castable(d.array.type, .string)) try casts.cast(ev, .{ .type = .string, .span = e.span, .kind = e.kind }, d, false) else return ev.fail(e.span, "{s} cannot become text", .{try ev.typeName(d.array.type)});
    const is_constant = eval.allConstant(data);
    var out: Out([]const u8) = try .init(ev, .string, if (is_constant) 1 else length);
    for (0..if (is_constant) 1 else length) |i| {
        ev.text.clearRetainingCapacity();
        const none = with_separator and parts[0].isNull(i);
        var first = true;
        if (!none) for (parts[@intFromBool(with_separator)..]) |p| {
            if (p.isNull(i)) continue;
            if (with_separator and !first) try ev.text.appendSlice(ev.arena, argument([]const u8, parts[0], i));
            first = false;
            try ev.text.appendSlice(ev.arena, argument([]const u8, p, i));
        };
        out.put(i, if (none) null else ev.text.items) catch |err| return failed(ev, e, if (err == error.OutOfMemory) error.OutOfMemory else error.TooLong);
    }
    return out.finish(is_constant);
}

// Lists

/// The outer part of a new column of lists
const Lists = struct {
    offsets: [*]i32,
    data: [*]align(64) u8,
    outer: Array,
    length: usize,
    constant: bool,

    fn init(ev: *Evaluator, from: []const Datum, length: usize) Error!Lists {
        const is_constant = eval.allConstant(from);
        const count = if (is_constant) 1 else length;
        const data = try columnar.allocBuffer(ev.arena, (count + 1) * 4);
        var outer: Array = .{ .type = .boolean, .length = count, .data = data.ptr };
        try setValidity(ev, &outer, from);
        return .{ .offsets = @ptrCast(data.ptr), .data = data.ptr, .outer = outer, .length = count, .constant = is_constant };
    }
    fn isNull(l: Lists, i: usize) bool {
        return l.outer.isNull(i);
    }
    fn finish(l: Lists, ev: *Evaluator, t: DataType, child: Array) Error!Datum {
        var out = l.outer;
        out.type = t;
        out.children = try ev.arena.dupe(Array, &.{child});
        return .{ .array = out, .constant = l.constant };
    }
};

const Picker = struct {
    ev: *Evaluator,
    picks: std.ArrayList(Pick) = .empty,

    /// Element `k` of the list in row `i`
    fn add(p: *Picker, part: usize, list: Datum, i: usize, k: usize) Error!void {
        const start: usize = @intCast(list.array.offsets()[list.row(i)]);
        try p.picks.append(p.ev.arena, .{ .part = @intCast(part), .row = @intCast(start + k) });
    }
};

/// Lists made of elements of lists. `f` picks those of one row.
fn pickElements(ev: *Evaluator, e: Expr, data: []const Datum, length: usize, comptime f: fn (*Evaluator, []const Datum, usize, *Picker) Error!void) Error!Datum {
    for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
    var out: Lists = try .init(ev, data, length);
    var picker: Picker = .{ .ev = ev };
    for (0..out.length) |i| {
        if (!out.isNull(i)) try f(ev, data, i, &picker);
        out.offsets[i + 1] = std.math.cast(i32, picker.picks.items.len) orelse return failed(ev, e, error.TooLong);
    }
    var children: std.ArrayList(Array) = .empty;
    for (data) |d| if (d.array.type == .list) try children.append(ev.arena, d.array.children[0]);
    return out.finish(ev, e.type, try ev.gather(e.type.list.element, children.items, picker.picks.items));
}

/// Position in a list or text of `total`, counted from 0
fn place(index: i64, total: usize) ?usize {
    const at: i128 = if (index > 0) @as(i128, index) - 1 else if (index < 0) @as(i128, @intCast(total)) + index else return null;
    return if (at < 0 or at >= total) null else @intCast(at);
}

fn elementAt(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
    const is_constant = eval.allConstant(data);
    const picks = try ev.arena.alloc(Pick, if (is_constant) 1 else length);
    for (picks, 0..) |*p, i| {
        p.* = .none;
        if (data[0].isNull(i) or data[1].isNull(i)) continue;
        const range = data[0].array.offsets()[data[0].row(i)..][0..2];
        const at = place(argument(i64, data[1], i), @intCast(range[1] - range[0])) orelse continue;
        p.* = .{ .row = @intCast(@as(usize, @intCast(range[0])) + at) };
    }
    return .{ .array = try ev.gather(e.type, data[0].array.children[0..1], picks), .constant = is_constant };
}

/// Both ends belong to it. Negative ones count from the end.
fn bounds(from: i64, to: i64, total: usize) [2]usize {
    const n: i128 = @intCast(total);
    const start = if (from < 0) n + from else @max(0, @as(i128, from) - 1);
    const end = if (to < 0) n + to + 1 else to;
    const low: usize = @intCast(std.math.clamp(start, 0, n));
    return .{ low, @max(low, @as(usize, @intCast(std.math.clamp(end, 0, n)))) };
}

fn slice(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    if (e.type == .string) return rows(struct {
        fn f(_: *Evaluator, value: []const u8, from: i64, to: i64) []const u8 {
            const range = bounds(from, to, text.countCharacters(value));
            return characters(value, range[0], range[1]);
        }
    }.f)(ev, e, data, length);
    return pickElements(ev, e, data, length, struct {
        fn f(_: *Evaluator, d: []const Datum, i: usize, picks: *Picker) Error!void {
            const range = bounds(argument(i64, d[1], i), argument(i64, d[2], i), argument(Array, d[0], i).length);
            for (range[0]..range[1]) |k| try picks.add(0, d[0], i, k);
        }
    }.f);
}

const ListOrder = struct {
    list: Array,
    descending: bool,
    nulls_first: bool,
    fn before(s: ListOrder, a: usize, b: usize) bool {
        const x, const y = .{ s.list.isNull(a), s.list.isNull(b) };
        if (x or y) return x != y and x == s.nulls_first;
        return eval.order(s.list, a, s.list, b) == @as(std.math.Order, if (s.descending) .gt else .lt);
    }
};

/// `how` as LIST_SORT takes it
fn sorted(ev: *Evaluator, list: Array, how: i64) Error![]usize {
    const out = try ev.arena.alloc(usize, list.length);
    for (out, 0..) |*o, i| o.* = i;
    std.mem.sort(usize, out, ListOrder{ .list = list, .descending = how & 1 != 0, .nulls_first = how & 2 != 0 }, ListOrder.before);
    return out;
}

fn listSort(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return pickElements(ev, e, data, length, struct {
        fn f(ev_: *Evaluator, d: []const Datum, i: usize, picks: *Picker) Error!void {
            for (try sorted(ev_, argument(Array, d[0], i), if (d.len > 1) argument(i64, d[1], i) else 0)) |k| try picks.add(0, d[0], i, k);
        }
    }.f);
}

/// Where the elements of the sorted list were
fn gradeUp(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
    var out: Lists = try .init(ev, data, length);
    var numbers: std.ArrayListAligned(i64, .@"64") = .empty;
    for (0..out.length) |i| {
        if (!out.isNull(i)) for (try sorted(ev, argument(Array, data[0], i), if (data.len > 1) argument(i64, data[1], i) else 0)) |k| try numbers.append(ev.arena, @intCast(k + 1));
        out.offsets[i + 1] = std.math.cast(i32, numbers.items.len) orelse return failed(ev, e, error.TooLong);
    }
    return out.finish(ev, e.type, wholeNumbers(.int64, numbers.items));
}

fn wholeNumbers(t: DataType, values: []align(64) const i64) Array {
    return .{ .type = t, .length = values.len, .data = @ptrCast(values.ptr) };
}

fn listReverse(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return pickElements(ev, e, data, length, struct {
        fn f(_: *Evaluator, d: []const Datum, i: usize, picks: *Picker) Error!void {
            var k = argument(Array, d[0], i).length;
            while (k > 0) : (k -= 1) try picks.add(0, d[0], i, k - 1);
        }
    }.f);
}

/// Nulls can be found too
fn listPosition(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    if (data[0].isNothing()) return ev.nothing(e.type);
    const is_constant = eval.allConstant(data);
    var out: columnar.ValueBuilder = try .init(ev.arena, e.type);
    for (0..if (is_constant) 1 else length) |i| {
        const at: ?usize = if (data[0].isNull(i)) null else blk: {
            const list = argument(Array, data[0], i);
            for (0..list.length) |k| if (eval.orderNullable(list, k, data[1].array, data[1].row(i)) == .eq) break :blk k + 1;
            break :blk null;
        };
        out.append(if (at) |n| .{ .int = n } else .null) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => unreachable,
        };
    }
    return .{ .array = try out.finish(), .constant = is_constant };
}

fn listResize(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    if (data[0].isNothing()) return ev.nothing(e.type);
    // Only a list that is null gives null
    const is_constant = eval.allConstant(data);
    const count = if (is_constant) 1 else length;
    const offsets = try columnar.allocUnfilled(ev.arena, i32, .@"64", count + 1);
    offsets[0] = 0;
    var outer: Array = .{ .type = .boolean, .length = count, .data = @ptrCast(offsets.ptr) };
    try setValidity(ev, &outer, data[0..1]);
    var picks: std.ArrayList(Pick) = .empty;
    for (0..count) |i| {
        if (!data[0].isNull(i)) {
            const range = data[0].array.offsets()[data[0].row(i)..][0..2];
            const have: usize = @intCast(range[1] - range[0]);
            const wanted = if (data[1].isNull(i)) 0 else argument(i64, data[1], i);
            const n = std.math.cast(u31, wanted) orelse return ev.fail(e.span, "a list cannot have {d} elements", .{wanted});
            for (0..n) |k| try picks.append(ev.arena, if (k < have) .{ .row = @intCast(@as(usize, @intCast(range[0])) + k) } else if (data.len > 2) .{ .part = 1, .row = @intCast(data[2].row(i)) } else .none);
        }
        offsets[i + 1] = std.math.cast(i32, picks.items.len) orelse return failed(ev, e, error.TooLong);
    }
    const parts = [_]Array{ data[0].array.children[0], if (data.len > 2) data[2].array else undefined };
    outer.type = e.type;
    outer.children = try ev.arena.dupe(Array, &.{try ev.gather(e.type.list.element, parts[0..if (data.len > 2) 2 else 1], picks.items)});
    return .{ .array = outer, .constant = is_constant };
}

/// The elements where the other list is true
fn listWhere(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return choose(ev, e, data, length, struct {
        fn f(mask: Array, k: usize) ?i64 {
            return if (mask.value(.boolean, k)) @intCast(k + 1) else null;
        }
    }.f);
}

/// The elements at the numbers of the other list
fn listSelect(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return choose(ev, e, data, length, struct {
        fn f(numbers: Array, k: usize) ?i64 {
            return numbers.value(.int64, k);
        }
    }.f);
}

fn choose(ev: *Evaluator, e: Expr, data: []const Datum, length: usize, comptime which: fn (Array, usize) ?i64) Error!Datum {
    for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
    var out: Lists = try .init(ev, data, length);
    var picks: std.ArrayList(Pick) = .empty;
    for (0..out.length) |i| {
        if (!out.isNull(i)) {
            const range = data[0].array.offsets()[data[0].row(i)..][0..2];
            const by = argument(Array, data[1], i);
            for (0..by.length) |k| {
                if (by.isNull(k)) return ev.fail(e.span, "the second list has a NULL in it, which chooses nothing", .{});
                const number = which(by, k) orelse continue;
                const at = if (number > 0) place(number, @intCast(range[1] - range[0])) else null;
                try picks.append(ev.arena, if (at) |n| .{ .row = @intCast(@as(usize, @intCast(range[0])) + n) } else .none);
            }
        }
        out.offsets[i + 1] = std.math.cast(i32, picks.items.len) orelse return failed(ev, e, error.TooLong);
    }
    return out.finish(ev, e.type, try ev.gather(e.type.list.element, data[0].array.children[0..1], picks.items));
}

/// A list of lists as one list
fn flatten(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    if (data[0].isNothing()) return ev.nothing(e.type);
    var out: Lists = try .init(ev, data, length);
    const inner = data[0].array.children[0];
    var picks: std.ArrayList(u32) = .empty;
    for (0..out.length) |i| {
        if (!out.isNull(i)) {
            const range = data[0].array.offsets()[data[0].row(i)..][0..2];
            for (@intCast(range[0])..@intCast(range[1])) |l| {
                if (inner.isNull(l)) continue;
                const own = inner.offsets()[l..][0..2];
                for (@intCast(own[0])..@intCast(own[1])) |k| try picks.append(ev.arena, @intCast(k));
            }
        }
        out.offsets[i + 1] = std.math.cast(i32, picks.items.len) orelse return failed(ev, e, error.TooLong);
    }
    return out.finish(ev, e.type, try ev.take(inner.children[0], picks.items));
}

/// Two lists of numbers of one length
fn vectors(comptime what: enum { product, cosine, distance }) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            return if (e.type == .float32) of(f32, .float32, ev, e, data, length) else of(f64, .float64, ev, e, data, length);
        }

        fn of(comptime T: type, comptime k: std.meta.Tag(DataType), ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
            const is_constant = eval.allConstant(data);
            const values = try columnar.allocUnfilled(ev.arena, T, .@"64", if (is_constant) 1 else length);
            var out: Array = .{ .type = e.type, .length = values.len, .data = @ptrCast(values.ptr) };
            try setValidity(ev, &out, data);
            for (values, 0..) |*v, i| {
                v.* = 0;
                if (out.isNull(i)) continue;
                const a = argument(Array, data[0], i);
                const b = argument(Array, data[1], i);
                if (a.length != b.length) return ev.fail(e.span, "the lists have {d} and {d} elements, but need the same number", .{ a.length, b.length });
                if (a.null_count > 0 or b.null_count > 0) for (0..a.length) |n| if (a.isNull(n) or b.isNull(n)) return ev.fail(e.span, "a list with a NULL in it is no vector", .{});
                v.* = compute(T, a.values(k), b.values(k));
            }
            return .{ .array = out, .constant = is_constant };
        }

        /// Eight sums at once
        fn compute(comptime T: type, a: []const T, b: []const T) T {
            const V = @Vector(8, T);
            var sums: [3]V = @splat(@splat(0));
            var i: usize = 0;
            while (i < a.len) : (i += 8) {
                var x: [8]T = @splat(0);
                var y: [8]T = @splat(0);
                const n = @min(8, a.len - i);
                @memcpy(x[0..n], a[i..][0..n]);
                @memcpy(y[0..n], b[i..][0..n]);
                const p: V = x;
                const q: V = y;
                switch (what) {
                    .product => sums[0] += p * q,
                    .distance => sums[0] += (p - q) * (p - q),
                    .cosine => {
                        sums[0] += p * q;
                        sums[1] += p * p;
                        sums[2] += q * q;
                    },
                }
            }
            const total = @reduce(.Add, sums[0]);
            return switch (what) {
                .product => total,
                .distance => @sqrt(total),
                .cosine => std.math.clamp(total / @sqrt(@reduce(.Add, sums[1]) * @reduce(.Add, sums[2])), -1, 1),
            };
        }
    }.run;
}

/// A list from the first value to the second. `inclusive`: with the second.
fn series(comptime inclusive: bool) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
            for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
            var out: Lists = try .init(ev, data, length);
            var values: std.ArrayListAligned(i64, .@"64") = .empty;
            const is_time = e.type.list.element != .int64;
            for (0..out.length) |i| {
                if (!out.isNull(i)) {
                    const start = argument(i64, data[0], i);
                    const end = argument(i64, data[1], i);
                    if (is_time) {
                        const step = argument(types.Interval, data[2], i);
                        const up = step.months >= 0 and step.days >= 0 and step.micros >= 0;
                        const down = step.months <= 0 and step.days <= 0 and step.micros <= 0;
                        if (!up and !down) return ev.fail(e.span, "the step goes up and down at once", .{});
                        if (!(up and down)) {
                            var at = start;
                            while (if (up) at < end or inclusive and at == end else at > end or inclusive and at == end) {
                                try values.append(ev.arena, at);
                                at = dates.addLocal(at, step) catch |err| return failed(ev, e, err);
                            }
                        }
                    } else {
                        const step = argument(i64, data[2], i);
                        var at: i128 = start;
                        if (step != 0) while (if (step > 0) at < end or inclusive and at == end else at > end or inclusive and at == end) : (at += step) try values.append(ev.arena, @intCast(at));
                    }
                }
                out.offsets[i + 1] = std.math.cast(i32, values.items.len) orelse return failed(ev, e, error.TooLong);
            }
            return out.finish(ev, e.type, wholeNumbers(e.type.list.element, values.items));
        }
    }.run;
}

/// From 0 to less than 1, new for each row
fn random(ev: *Evaluator, e: Expr, _: []const Datum, length: usize) Error!Datum {
    const ctx = ev.ctx orelse return ev.fail(e.span, "RANDOM cannot be computed here", .{});
    if (ctx.random == null) {
        var seed: u64 = @truncate(@as(u64, @bitCast(ctx.now)) ^ @intFromPtr(ctx));
        if (ctx.io) |io| io.random(std.mem.asBytes(&seed));
        ctx.random = .init(seed);
    }
    const values = try columnar.allocUnfilled(ev.arena, f64, .@"64", length);
    const r = ctx.random.?.random();
    for (values) |*v| v.* = r.float(f64);
    return .{ .array = .{ .type = .float64, .length = length, .data = @ptrCast(values.ptr) } };
}

fn mapEntries(ev: *Evaluator, e: Expr, data: []const Datum, _: usize) Error!Datum {
    var out = data[0].array;
    out.type = e.type;
    var pairs = out.children[0];
    pairs.type = e.type.list.element;
    out.children = try ev.arena.dupe(Array, &.{pairs});
    return .{ .array = out, .constant = data[0].constant };
}

fn mapFromEntries(ev: *Evaluator, e: Expr, data: []const Datum, _: usize) Error!Datum {
    var out = data[0].array;
    var pairs = out.children[0];
    const keys = pairs.field(0);
    for (0..out.length) |i| {
        if (out.isNull(i)) continue;
        const range = out.offsets()[i..][0..2];
        for (@intCast(range[0])..@intCast(range[1])) |k| {
            if (pairs.isNull(k) or keys.isNull(k)) return ev.fail(e.span, "a key of a map cannot be NULL", .{});
            for (@intCast(range[0])..k) |before| if (eval.order(keys, before, keys, k) == .eq) return ev.fail(e.span, "a map has the same key twice", .{});
        }
    }
    out.type = e.type;
    pairs.type = try columnar.builder.entriesType(ev.arena, e.type);
    out.children = try ev.arena.dupe(Array, &.{pairs});
    return .{ .array = out, .constant = data[0].constant };
}

/// The first of equal ones stays, and nulls go
fn listDistinct(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    return pickElements(ev, e, data, length, struct {
        fn f(ev_: *Evaluator, d: []const Datum, i: usize, picks: *Picker) Error!void {
            const list = argument(Array, d[0], i);
            const by_value = try sorted(ev_, list, 0);
            const keep = try ev_.arena.alloc(bool, list.length);
            for (by_value, 0..) |k, n| {
                // The sort is stable: the first of equal ones comes first
                keep[k] = !list.isNull(k) and (n == 0 or eval.orderNullable(list, by_value[n - 1], list, k) != .eq);
            }
            for (keep, 0..) |yes, k| if (yes) try picks.add(0, d[0], i, k);
        }
    }.f);
}

fn contains(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    if (data[0].array.type == .string) return rows(containsText)(ev, e, data, length);
    if (data[0].isNothing()) return ev.nothing(.boolean);
    var out = try ev.bitsFor(data, length);
    for (0..out.length) |i| {
        if (data[0].isNull(i)) {
            out.put(i, null);
            continue;
        }
        const list = argument(Array, data[0], i);
        // What is in there we know if there is nothing
        if (data[1].isNull(i) and list.length > 0) {
            out.put(i, null);
            continue;
        }
        out.put(i, for (0..list.length) |k| {
            if (!list.isNull(k) and eval.order(list, k, data[1].array, data[1].row(i)) == .eq) break true;
        } else false);
    }
    return out.finish();
}

fn entries(comptime which: usize) Handler {
    return &struct {
        fn run(ev: *Evaluator, e: Expr, data: []const Datum, _: usize) Error!Datum {
            var out = data[0].array;
            const pairs = out.children[0];
            out.type = e.type;
            out.children = try ev.arena.dupe(Array, &.{pairs.field(which)});
            return .{ .array = out, .constant = data[0].constant };
        }
    }.run;
}

fn mapAt(ev: *Evaluator, e: Expr, data: []const Datum, length: usize) Error!Datum {
    for (data) |d| if (d.isNothing()) return ev.nothing(e.type);
    const is_constant = eval.allConstant(data);
    const picks = try ev.arena.alloc(Pick, if (is_constant) 1 else length);
    const pairs = data[0].array.children[0];
    const keys = pairs.field(0);
    for (picks, 0..) |*p, i| {
        p.* = .none;
        if (data[0].isNull(i) or data[1].isNull(i)) continue;
        const range = data[0].array.offsets()[data[0].row(i)..][0..2];
        for (@intCast(range[0])..@intCast(range[1])) |k| if (eval.order(keys, k, data[1].array, data[1].row(i)) == .eq) {
            p.* = .{ .row = @intCast(k) };
        };
    }
    return .{ .array = try ev.gather(e.type, &.{pairs.field(1)}, picks), .constant = is_constant };
}

fn typeOf(ev: *Evaluator, _: Expr, data: []const Datum, _: usize) Error!Datum {
    return ev.constant(.string, .{ .bytes = try ev.typeName(data[0].array.type) });
}
