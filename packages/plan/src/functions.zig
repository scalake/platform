//! The functions there are, and which one a call means.

const std = @import("std");
const types = @import("types");
const coerce = @import("coerce.zig");
const logical = @import("logical.zig");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;
const Expr = logical.Expr;

pub const Param = enum {
    /// As it is
    any,
    /// All of these become their common type
    same,
    number,
    /// BIGINT
    integer,
    /// DOUBLE
    float,
    string,
    binary,
    boolean,
    date,
    time,
    timestamp,
    timestamp_tz,
    interval,
    /// Any list. An `element` argument is one of its values.
    list,
    element,
    map,
};

pub const Result = union(enum) {
    type: DataType,
    /// Of the first argument
    first,
    /// The common type
    same,
    /// Without digits after the point
    whole,
    /// With as many digits as the second argument says
    rounded,
    sum,
    /// A list of the first argument
    list,
    element,
    keys,
    values,
    /// Said by whoever binds it
    special,
};

pub const Function = struct {
    name: []const u8,
    kind: enum { scalar, aggregate, window } = .scalar,
    params: []const Param,
    /// So many of the last ones may be missing
    optional: usize = 0,
    /// The last one may come again
    variadic: bool = false,
    result: Result,
    /// Gives no null, whatever the arguments are
    never_null: bool = false,
};

const boolean: Result = .{ .type = .boolean };
const bigint: Result = .{ .type = .int64 };
const integer: Result = .{ .type = .int32 };
const double: Result = .{ .type = .float64 };
const string: Result = .{ .type = .string };

fn math(name: []const u8) Function {
    return .{ .name = name, .params = &.{.float}, .result = double };
}

fn compare(name: []const u8) Function {
    return .{ .name = name, .params = &.{ .same, .same }, .result = boolean };
}

fn operator(name: []const u8) Function {
    return .{ .name = name, .params = &.{ .any, .any }, .result = .special };
}

fn text(name: []const u8) Function {
    return .{ .name = name, .params = &.{.string}, .result = string };
}

fn datePart(name: []const u8, comptime of_time: bool) []const Function {
    const from_date: Function = .{ .name = name, .params = &.{if (of_time) .time else .date}, .result = bigint };
    const from_timestamp: Function = .{ .name = name, .params = &.{.timestamp}, .result = bigint };
    const from_tz: Function = .{ .name = name, .params = &.{.timestamp_tz}, .result = bigint };
    const from_interval: Function = .{ .name = name, .params = &.{.interval}, .result = bigint };
    return &.{ from_date, from_timestamp, from_tz, from_interval };
}

fn aggregate(name: []const u8, params: []const Param, result: Result) Function {
    return .{ .name = name, .kind = .aggregate, .params = params, .result = result };
}

fn window(name: []const u8, params: []const Param, result: Result) Function {
    return .{ .name = name, .kind = .window, .params = params, .result = result, .never_null = params.len == 0 };
}

/// Overloads of a name follow each other. On equal terms the first one wins.
pub const all: []const Function = blk: {
    @setEvalBranchQuota(10_000);
    break :blk &[_]Function{
        compare("="),                                                                                                        compare("<>"),                                                                                                     compare("<"),                                                                          compare("<="),                                                                                              compare(">"),                                                                                                  compare(">="),
        operator("+"),                                                                                                       operator("-"),                                                                                                     operator("*"),                                                                         operator("/"),                                                                                              operator("//"),                                                                                                operator("%"),
        operator("^"),                                                                                                       .{ .name = "negate", .params = &.{.any}, .result = .special },                                                     .{ .name = "||", .params = &.{ .string, .string }, .result = string },                 .{ .name = "||", .params = &.{ .same, .same }, .result = .same },                                           .{ .name = "&", .params = &.{ .integer, .integer }, .result = bigint },                                        .{ .name = "|", .params = &.{ .integer, .integer }, .result = bigint },
        .{ .name = "<<", .params = &.{ .integer, .integer }, .result = bigint },                                             .{ .name = ">>", .params = &.{ .integer, .integer }, .result = bigint },                                           .{ .name = "xor", .params = &.{ .integer, .integer }, .result = bigint },              .{ .name = "bit_not", .params = &.{.integer}, .result = bigint },                                           .{ .name = "like", .params = &.{ .string, .string, .string }, .optional = 1, .result = boolean },              .{ .name = "glob", .params = &.{ .string, .string }, .result = boolean },
        .{ .name = "ilike", .params = &.{ .string, .string, .string }, .optional = 1, .result = boolean },                   .{ .name = "similar_to", .params = &.{ .string, .string }, .result = boolean },
        // Numbers
                                           .{ .name = "abs", .params = &.{.number}, .result = .first },                           .{ .name = "sign", .params = &.{.number}, .result = .{ .type = .int8 } },                                   .{ .name = "ceil", .params = &.{.number}, .result = .whole },                                                  .{ .name = "floor", .params = &.{.number}, .result = .whole },
        .{ .name = "trunc", .params = &.{.number}, .result = .whole },                                                       .{ .name = "round", .params = &.{.number}, .result = .whole },                                                     .{ .name = "round", .params = &.{ .number, .integer }, .result = .rounded },           math("sqrt"),                                                                                               math("cbrt"),                                                                                                  math("exp"),
        math("ln"),                                                                                                          math("log10"),                                                                                                     math("log2"),                                                                          math("sin"),                                                                                                math("cos"),                                                                                                   math("tan"),
        math("asin"),                                                                                                        math("acos"),                                                                                                      math("atan"),                                                                          math("degrees"),                                                                                            math("radians"),                                                                                               .{ .name = "atan2", .params = &.{ .float, .float }, .result = double },
        .{ .name = "pi", .params = &.{}, .result = double },                                                                 .{ .name = "isnan", .params = &.{.float}, .result = boolean },                                                     .{ .name = "isinf", .params = &.{.float}, .result = boolean },                         .{ .name = "greatest", .params = &.{.same}, .variadic = true, .result = .same },                            .{ .name = "least", .params = &.{.same}, .variadic = true, .result = .same },
        // Text
                                         .{ .name = "length", .params = &.{.string}, .result = bigint },
        .{ .name = "length", .params = &.{.list}, .result = bigint },                                                        .{ .name = "octet_length", .params = &.{.binary}, .result = bigint },                                              .{ .name = "strlen", .params = &.{.string}, .result = bigint },                        text("lower"),                                                                                              text("upper"),                                                                                                 text("reverse"),
        .{ .name = "substring", .params = &.{ .string, .integer, .integer }, .optional = 1, .result = string },              .{ .name = "left", .params = &.{ .string, .integer }, .result = string },                                          .{ .name = "right", .params = &.{ .string, .integer }, .result = string },             .{ .name = "trim", .params = &.{ .string, .string }, .optional = 1, .result = string },                     .{ .name = "ltrim", .params = &.{ .string, .string }, .optional = 1, .result = string },                       .{ .name = "rtrim", .params = &.{ .string, .string }, .optional = 1, .result = string },
        .{ .name = "lpad", .params = &.{ .string, .integer, .string }, .result = string },                                   .{ .name = "rpad", .params = &.{ .string, .integer, .string }, .result = string },                                 .{ .name = "repeat", .params = &.{ .string, .integer }, .result = string },            .{ .name = "replace", .params = &.{ .string, .string, .string }, .result = string },                        .{ .name = "position", .params = &.{ .string, .string }, .result = bigint },                                   .{ .name = "starts_with", .params = &.{ .string, .string }, .result = boolean },
        .{ .name = "ends_with", .params = &.{ .string, .string }, .result = boolean },                                       .{ .name = "contains", .params = &.{ .string, .string }, .result = boolean },                                      .{ .name = "contains", .params = &.{ .list, .element }, .result = boolean },           .{ .name = "split_part", .params = &.{ .string, .string, .integer }, .result = string },                    .{ .name = "split", .params = &.{ .string, .string }, .result = .list },                                       .{ .name = "concat", .params = &.{.any}, .variadic = true, .result = string, .never_null = true },
        .{ .name = "concat_ws", .params = &.{ .string, .any }, .variadic = true, .result = string },                         .{ .name = "ascii", .params = &.{.string}, .result = integer },                                                    .{ .name = "chr", .params = &.{.integer}, .result = string },                          .{ .name = "regexp_matches", .params = &.{ .string, .string, .string }, .optional = 1, .result = boolean }, .{ .name = "regexp_full_match", .params = &.{ .string, .string, .string }, .optional = 1, .result = boolean }, .{ .name = "regexp_replace", .params = &.{ .string, .string, .string, .string }, .optional = 1, .result = string },
        .{ .name = "regexp_extract", .params = &.{ .string, .string, .integer, .string }, .optional = 2, .result = string }, text("md5"),                                                                                                       math("sinh"),                                                                          math("cosh"),                                                                                               math("tanh"),                                                                                                  math("asinh"),
        math("acosh"),                                                                                                       math("atanh"),                                                                                                     math("cot"),                                                                           math("even"),                                                                                               math("gamma"),                                                                                                 math("lgamma"),
        .{ .name = "isfinite", .params = &.{.float}, .result = boolean },                                                    .{ .name = "signbit", .params = &.{.float}, .result = boolean },                                                   .{ .name = "nextafter", .params = &.{ .float, .float }, .result = double },            .{ .name = "fdiv", .params = &.{ .float, .float }, .result = double },                                      .{ .name = "fmod", .params = &.{ .float, .float }, .result = double },                                         .{ .name = "factorial", .params = &.{.integer}, .result = .{ .type = .{ .decimal = .{ .precision = 38, .scale = 0 } } } },
        .{ .name = "gcd", .params = &.{ .integer, .integer }, .result = bigint },                                            .{ .name = "lcm", .params = &.{ .integer, .integer }, .result = bigint },                                          .{ .name = "levenshtein", .params = &.{ .string, .string }, .result = bigint },        .{ .name = "damerau_levenshtein", .params = &.{ .string, .string }, .result = bigint },                     .{ .name = "hamming", .params = &.{ .string, .string }, .result = bigint },                                    .{ .name = "jaccard", .params = &.{ .string, .string }, .result = double },
        .{ .name = "jaro_similarity", .params = &.{ .string, .string, .float }, .result = double, .optional = 1 },           .{ .name = "jaro_winkler_similarity", .params = &.{ .string, .string, .float }, .result = double, .optional = 1 }, .{ .name = "sha1", .params = &.{.string}, .result = string },                          .{ .name = "sha1", .params = &.{.binary}, .result = string },                                               .{ .name = "sha256", .params = &.{.string}, .result = string },                                                .{ .name = "sha256", .params = &.{.binary}, .result = string },
        .{ .name = "hex", .params = &.{.string}, .result = string },                                                         .{ .name = "hex", .params = &.{.binary}, .result = string },                                                       .{ .name = "hex", .params = &.{.integer}, .result = string },                          .{ .name = "bin", .params = &.{.string}, .result = string },                                                .{ .name = "bin", .params = &.{.integer}, .result = string },                                                  .{ .name = "unhex", .params = &.{.string}, .result = .{ .type = .binary } },
        .{ .name = "to_base64", .params = &.{.binary}, .result = string },                                                   .{ .name = "from_base64", .params = &.{.string}, .result = .{ .type = .binary } },                                 .{ .name = "encode", .params = &.{.string}, .result = .{ .type = .binary } },          .{ .name = "decode", .params = &.{.binary}, .result = string },                                             .{ .name = "url_encode", .params = &.{.string}, .result = string },                                            .{ .name = "url_decode", .params = &.{.string}, .result = string },
        .{ .name = "bit_length", .params = &.{.string}, .result = bigint },                                                  .{ .name = "unicode", .params = &.{.string}, .result = integer },                                                  .{ .name = "translate", .params = &.{ .string, .string, .string }, .result = string }, .{ .name = "regexp_escape", .params = &.{.string}, .result = string },                                      .{ .name = "format_bytes", .params = &.{.integer}, .result = string },                                         .{ .name = "formatreadabledecimalsize", .params = &.{.integer}, .result = string },
        .{ .name = "parse_filename", .params = &.{ .string, .boolean }, .result = string, .optional = 1 },
    } ++ datePart("year", false) ++ datePart("quarter", false) ++ datePart("month", false) ++ datePart("day", false) ++
        datePart("week", false)[0..3] ++ datePart("dayofweek", false)[0..3] ++ datePart("isodow", false)[0..3] ++ datePart("dayofyear", false)[0..3] ++
        datePart("hour", true) ++ datePart("minute", true) ++ datePart("second", true) ++ datePart("millisecond", true) ++ datePart("microsecond", true) ++
        datePart("century", false) ++ datePart("decade", false) ++ datePart("millennium", false) ++ datePart("era", false)[0..3] ++ datePart("isoyear", false)[0..3] ++ datePart("yearweek", false)[0..3] ++ [_]Function{
        .{ .name = "epoch_us", .params = &.{.timestamp}, .result = bigint },
        .{ .name = "epoch_us", .params = &.{.timestamp_tz}, .result = bigint },
        .{ .name = "epoch_ns", .params = &.{.timestamp}, .result = bigint },
        .{ .name = "epoch_ns", .params = &.{.timestamp_tz}, .result = bigint },
        .{ .name = "to_timestamp", .params = &.{.float}, .result = .{ .type = .timestamp_tz } },
        .{ .name = "dayname", .params = &.{.timestamp}, .result = string },
        .{ .name = "dayname", .params = &.{.timestamp_tz}, .result = string },
        .{ .name = "monthname", .params = &.{.timestamp}, .result = string },
        .{ .name = "monthname", .params = &.{.timestamp_tz}, .result = string },
        .{ .name = "julian", .params = &.{.timestamp}, .result = double },
        .{ .name = "julian", .params = &.{.timestamp_tz}, .result = double },
        .{ .name = "days_in_month", .params = &.{.timestamp}, .result = bigint },
        .{ .name = "days_in_month", .params = &.{.timestamp_tz}, .result = bigint },
        .{ .name = "make_time", .params = &.{ .integer, .integer, .float }, .result = .{ .type = .time } },
        .{ .name = "make_timestamp", .params = &.{.integer}, .result = .{ .type = .timestamp } },
        .{ .name = "make_timestamp", .params = &.{ .integer, .integer, .integer, .integer, .integer, .float }, .result = .{ .type = .timestamp } },
        .{ .name = "to_microseconds", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_milliseconds", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_seconds", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_minutes", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_hours", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_days", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_weeks", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_months", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_quarters", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_years", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_decades", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_centuries", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "to_millennia", .params = &.{.integer}, .result = .{ .type = .interval } },
        .{ .name = "epoch", .params = &.{.timestamp}, .result = double },
        .{ .name = "epoch", .params = &.{.timestamp_tz}, .result = double },
        .{ .name = "epoch", .params = &.{.interval}, .result = double },
        .{ .name = "date_trunc", .params = &.{ .string, .timestamp }, .result = .{ .type = .timestamp } },
        .{ .name = "date_trunc", .params = &.{ .string, .timestamp_tz }, .result = .{ .type = .timestamp_tz } },
        .{ .name = "date_diff", .params = &.{ .string, .timestamp, .timestamp }, .result = bigint },
        .{ .name = "date_diff", .params = &.{ .string, .timestamp_tz, .timestamp_tz }, .result = bigint },
        .{ .name = "make_date", .params = &.{.integer}, .result = .{ .type = .date } },
        .{ .name = "make_date", .params = &.{ .integer, .integer, .integer }, .result = .{ .type = .date } },
        .{ .name = "epoch_ms", .params = &.{.integer}, .result = .{ .type = .timestamp } },
        .{ .name = "epoch_ms", .params = &.{.timestamp}, .result = bigint },
        .{ .name = "epoch_ms", .params = &.{.timestamp_tz}, .result = bigint },
        .{ .name = "last_day", .params = &.{.timestamp}, .result = .{ .type = .date } },
        .{ .name = "last_day", .params = &.{.timestamp_tz}, .result = .{ .type = .date } },
        .{ .name = "strftime", .params = &.{ .timestamp, .string }, .result = string },
        .{ .name = "strftime", .params = &.{ .timestamp_tz, .string }, .result = string },
        .{ .name = "strptime", .params = &.{ .string, .string }, .result = .{ .type = .timestamp } },
        .{ .name = "timezone", .params = &.{ .string, .timestamp }, .result = .{ .type = .timestamp_tz } },
        .{ .name = "timezone", .params = &.{ .string, .timestamp_tz }, .result = .{ .type = .timestamp } },
        .{ .name = "current_date", .params = &.{}, .result = .{ .type = .date }, .never_null = true },
        .{ .name = "now", .params = &.{}, .result = .{ .type = .timestamp_tz }, .never_null = true },
        .{ .name = "to_interval", .params = &.{ .string, .float }, .result = .{ .type = .interval } },
        // Choices. NULLIF, IF and IFNULL become one of these or CASE.
        .{ .name = "coalesce", .params = &.{.same}, .variadic = true, .result = .same },
        // Lists and maps
        .{ .name = "element_at", .params = &.{ .list, .integer }, .result = .element },
        .{ .name = "slice", .params = &.{ .list, .integer, .integer }, .result = .first },
        .{ .name = "slice", .params = &.{ .string, .integer, .integer }, .result = string },
        // How: 1 for DESC, 2 for NULLS FIRST, 3 for both
        .{ .name = "list_sort", .params = &.{ .list, .integer }, .optional = 1, .result = .first },
        .{ .name = "list_grade_up", .params = &.{ .list, .integer }, .optional = 1, .result = .{ .type = .{ .list = &.{ .element = .int64 } } } },
        .{ .name = "list_reverse", .params = &.{.list}, .result = .first },
        .{ .name = "list_position", .params = &.{ .list, .element }, .result = .{ .type = .int32 } },
        .{ .name = "list_resize", .params = &.{ .list, .integer, .element }, .optional = 1, .result = .first },
        .{ .name = "list_where", .params = &.{ .list, .list }, .result = .first },
        .{ .name = "list_select", .params = &.{ .list, .list }, .result = .first },
        .{ .name = "flatten", .params = &.{.list}, .result = .element },
        .{ .name = "list_inner_product", .params = &.{ .list, .list }, .result = .element },
        .{ .name = "list_cosine_similarity", .params = &.{ .list, .list }, .result = .element },
        .{ .name = "list_distance", .params = &.{ .list, .list }, .result = .element },
        .{ .name = "range", .params = &.{ .integer, .integer, .integer }, .result = .{ .type = .{ .list = &.{ .element = .int64 } } } },
        .{ .name = "range", .params = &.{ .timestamp, .timestamp, .interval }, .result = .{ .type = .{ .list = &.{ .element = .timestamp } } } },
        .{ .name = "generate_series", .params = &.{ .integer, .integer, .integer }, .result = .{ .type = .{ .list = &.{ .element = .int64 } } } },
        .{ .name = "generate_series", .params = &.{ .timestamp, .timestamp, .interval }, .result = .{ .type = .{ .list = &.{ .element = .timestamp } } } },
        .{ .name = "map_entries", .params = &.{.map}, .result = .special },
        .{ .name = "map_from_entries", .params = &.{.list}, .result = .special },
        .{ .name = "list_distinct", .params = &.{.list}, .result = .first },
        .{ .name = "map_at", .params = &.{ .map, .any }, .result = .special },
        .{ .name = "map_keys", .params = &.{.map}, .result = .keys },
        .{ .name = "map_values", .params = &.{.map}, .result = .values },
        // The argument tells the calls in a query apart: `random() = random()`
        .{ .name = "random", .params = &.{.integer}, .result = double, .never_null = true },
        // NULL where the argument cannot be computed
        .{ .name = "try", .params = &.{.any}, .result = .first },
        .{ .name = "typeof", .params = &.{.any}, .result = string, .never_null = true },
        // Aggregates
        aggregateNeverNull("count_star", &.{}),
        aggregateNeverNull("count", &.{.any}),
        aggregateNeverNull("count_if", &.{.boolean}),
        aggregateNeverNull("approx_count_distinct", &.{.any}),
        aggregate("sum", &.{.number}, .sum),
        aggregate("sum", &.{.interval}, .first),
        aggregate("avg", &.{.float}, double),
        aggregate("avg", &.{.interval}, .first),
        aggregate("min", &.{.any}, .first),
        aggregate("max", &.{.any}, .first),
        aggregate("arg_min", &.{ .any, .any }, .first),
        aggregate("arg_max", &.{ .any, .any }, .first),
        aggregate("any_value", &.{.any}, .first),
        aggregate("first", &.{.any}, .first),
        aggregate("last", &.{.any}, .first),
        aggregate("bool_and", &.{.boolean}, boolean),
        aggregate("bool_or", &.{.boolean}, boolean),
        aggregate("stddev_samp", &.{.float}, double),
        aggregate("stddev_pop", &.{.float}, double),
        aggregate("var_samp", &.{.float}, double),
        aggregate("var_pop", &.{.float}, double),
        aggregate("corr", &.{ .float, .float }, double),
        aggregate("covar_samp", &.{ .float, .float }, double),
        aggregate("covar_pop", &.{ .float, .float }, double),
        aggregate("median", &.{.float}, double),
        aggregate("bit_and", &.{.integer}, bigint),
        aggregate("bit_or", &.{.integer}, bigint),
        aggregate("bit_xor", &.{.integer}, bigint),
        aggregate("product", &.{.float}, double),
        aggregate("geomean", &.{.float}, double),
        aggregate("sum_exact", &.{.float}, double),
        aggregate("avg_exact", &.{.float}, double),
        aggregate("sem", &.{.float}, double),
        aggregate("skewness", &.{.float}, double),
        aggregate("kurtosis", &.{.float}, double),
        aggregate("kurtosis_pop", &.{.float}, double),
        aggregate("mad", &.{.float}, double),
        aggregate("wavg", &.{ .float, .float }, double),
        aggregate("regr_avgx", &.{ .float, .float }, double),
        aggregate("regr_avgy", &.{ .float, .float }, double),
        aggregate("regr_intercept", &.{ .float, .float }, double),
        aggregate("regr_r2", &.{ .float, .float }, double),
        aggregate("regr_slope", &.{ .float, .float }, double),
        aggregate("regr_sxx", &.{ .float, .float }, double),
        aggregate("regr_sxy", &.{ .float, .float }, double),
        aggregate("regr_syy", &.{ .float, .float }, double),
        aggregateNeverNull("regr_count", &.{ .float, .float }),
        aggregate("mode", &.{.any}, .first),
        .{ .name = "entropy", .kind = .aggregate, .params = &.{.any}, .result = double, .never_null = true },
        aggregate("quantile_cont", &.{ .float, .float }, double),
        aggregate("quantile_disc", &.{ .any, .float }, .first),
        aggregate("approx_quantile", &.{ .float, .float }, double),
        aggregate("string_agg", &.{ .string, .string }, string),
        aggregate("list", &.{.any}, .list),
        aggregateNeverNull("grouping", &.{.any}),
        // Windows. An aggregate can be one too.
        window("row_number", &.{}, bigint),
        window("rank", &.{}, bigint),
        window("dense_rank", &.{}, bigint),
        window("percent_rank", &.{}, double),
        window("cume_dist", &.{}, double),
        window("ntile", &.{.integer}, bigint),
        lagLike("lag"),
        lagLike("lead"),
        window("first_value", &.{.any}, .first),
        window("last_value", &.{.any}, .first),
        window("nth_value", &.{ .any, .integer }, .first),
    };
};

fn aggregateNeverNull(name: []const u8, params: []const Param) Function {
    return .{ .name = name, .kind = .aggregate, .params = params, .result = bigint, .never_null = true };
}

fn lagLike(name: []const u8) Function {
    return .{ .name = name, .kind = .window, .params = &.{ .same, .integer, .same }, .optional = 2, .result = .same };
}

/// Other names for the same
const aliases: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "ceiling", "ceil" },                        .{ "power", "^" },                       .{ "pow", "^" },
    .{ "log", "log10" },                           .{ "mod", "%" },                         .{ "divide", "//" },
    .{ "len", "length" },                          .{ "char_length", "length" },            .{ "character_length", "length" },
    .{ "array_length", "length" },                 .{ "cardinality", "length" },            .{ "lcase", "lower" },
    .{ "ucase", "upper" },                         .{ "substr", "substring" },              .{ "list_contains", "contains" },
    .{ "array_contains", "contains" },             .{ "prefix", "starts_with" },            .{ "startswith", "starts_with" },
    .{ "suffix", "ends_with" },                    .{ "string_split", "split" },            .{ "str_split", "split" },
    .{ "strpos", "position" },                     .{ "instr", "position" },                .{ "dow", "dayofweek" },
    .{ "weekday", "dayofweek" },                   .{ "doy", "dayofyear" },                 .{ "weekofyear", "week" },
    .{ "dayofmonth", "day" },                      .{ "datetrunc", "date_trunc" },          .{ "datediff", "date_diff" },
    .{ "get_current_timestamp", "now" },           .{ "nvl", "coalesce" },                  .{ "ifnull", "coalesce" },
    .{ "list_extract", "element_at" },             .{ "array_extract", "element_at" },      .{ "list_slice", "slice" },
    .{ "array_slice", "slice" },                   .{ "array_sort", "list_sort" },          .{ "array_distinct", "list_distinct" },
    .{ "mean", "avg" },                            .{ "argmin", "arg_min" },                .{ "argmax", "arg_max" },
    .{ "min_by", "arg_min" },                      .{ "max_by", "arg_max" },                .{ "arbitrary", "any_value" },
    .{ "stddev", "stddev_samp" },                  .{ "variance", "var_samp" },             .{ "countif", "count_if" },
    .{ "percentile_cont", "quantile_cont" },       .{ "percentile_disc", "quantile_disc" }, .{ "listagg", "string_agg" },
    .{ "group_concat", "string_agg" },             .{ "array_agg", "list" },                .{ "collect_list", "list" },
    .{ "editdist3", "levenshtein" },               .{ "mismatches", "hamming" },            .{ "to_hex", "hex" },
    .{ "from_hex", "unhex" },                      .{ "base64", "to_base64" },              .{ "to_binary", "bin" },
    .{ "ord", "unicode" },                         .{ "greatest_common_divisor", "gcd" },   .{ "least_common_multiple", "lcm" },
    .{ "formatreadablesize", "format_bytes" },     .{ "today", "current_date" },            .{ "transaction_timestamp", "now" },
    .{ "fsum", "sum_exact" },                      .{ "kahan_sum", "sum_exact" },           .{ "sumkahan", "sum_exact" },
    .{ "favg", "avg_exact" },                      .{ "geometric_mean", "geomean" },        .{ "weighted_avg", "wavg" },
    .{ "array_has", "contains" },                  .{ "list_has", "contains" },             .{ "list_element", "element_at" },
    .{ "array_reverse", "list_reverse" },          .{ "list_indexof", "list_position" },    .{ "array_position", "list_position" },
    .{ "array_indexof", "list_position" },         .{ "array_resize", "list_resize" },      .{ "array_where", "list_where" },
    .{ "array_select", "list_select" },            .{ "grade_up", "list_grade_up" },        .{ "array_grade_up", "list_grade_up" },
    .{ "list_dot_product", "list_inner_product" }, .{ "string_to_array", "split" },         .{ "quantile", "quantile_disc" },
    .{ "every", "bool_and" },                      .{ "grouping_id", "grouping" },
});

/// All overloads, none for an unknown name. Operators have no name to call.
pub fn overloads(name: []const u8) []const Function {
    var buffer: [32]u8 = undefined;
    if (name.len > buffer.len) return &.{};
    const lower = std.ascii.lowerString(&buffer, name);
    const wanted = aliases.get(lower) orelse lower;
    const start = for (all, 0..) |f, i| {
        if (std.mem.eql(u8, f.name, wanted)) break i;
    } else return &.{};
    var end = start + 1;
    while (end < all.len and std.mem.eql(u8, all[end].name, wanted)) end += 1;
    return all[start..end];
}

/// The one of that name, for those without overloads
pub fn get(comptime name: []const u8) *const Function {
    return comptime for (all) |*f| {
        @setEvalBranchQuota(100_000);
        if (std.mem.eql(u8, f.name, name)) break f;
    } else @compileError("no function " ++ name);
}

pub const Match = struct {
    function: *const Function,
    /// What each argument is cast to
    types: []const DataType,
    result: DataType,
    nullable: bool,
};

/// The overload that takes the arguments with the least change.
pub fn resolve(arena: Allocator, candidates: []const Function, arguments: []const Expr) Allocator.Error!?Match {
    var best: ?Match = null;
    var least: u32 = std.math.maxInt(u32);
    for (candidates) |*f| {
        const m = try fit(arena, f, arguments) orelse continue;
        if (m[1] >= least) continue;
        least = m[1];
        best = m[0];
    }
    return best;
}

fn fit(arena: Allocator, f: *const Function, arguments: []const Expr) Allocator.Error!?struct { Match, u32 } {
    if (arguments.len + f.optional < f.params.len) return null;
    if (arguments.len > f.params.len and !f.variadic) return null;
    const out = try arena.alloc(DataType, arguments.len);
    var total: u32 = 0;
    var alike: std.ArrayList(Expr) = .empty;
    for (arguments, 0..) |a, i| {
        const p = f.params[@min(i, f.params.len - 1)];
        out[i] = switch (p) {
            .any => a.type,
            .same => {
                try alike.append(arena, a);
                continue;
            },
            .number => if (coerce.isNumber(a.type)) a.type else if (a.is_literal and (a.isNull() or a.type == .string)) .float64 else return null,
            .list => if (a.type == .list) a.type else return null,
            .map => if (a.type == .map) a.type else return null,
            .element => (try coerce.commonType(arena, out[0].list.element, if (a.is_literal and a.isNull()) out[0].list.element else a.type)) orelse return null,
            .integer => .int64,
            .float => .float64,
            inline .string, .binary, .boolean, .date, .time, .timestamp, .timestamp_tz, .interval => |t| @unionInit(DataType, @tagName(t), {}),
        };
        if (p == .element) {
            if (!out[i].eql(out[0].list.element)) {
                const list = try arena.create(DataType.List);
                list.* = .{ .element = out[i], .nullable = out[0].list.nullable };
                out[0] = .{ .list = list };
            }
            continue;
        }
        total += if (p == .float and coerce.isNumber(a.type) and !(a.is_literal and a.isNull())) 60 else coerce.cost(a, out[i]) orelse return null;
    }
    const same: ?Expr = if (alike.items.len == 0) null else switch (try coerce.unify(arena, alike.items)) {
        .all => |e| e,
        .conflict => return null,
    };
    if (same) |s| for (arguments, 0..) |a, i| {
        if (f.params[@min(i, f.params.len - 1)] != .same) continue;
        out[i] = s.type;
        total += if (a.type.eql(s.type)) 0 else 2;
    };
    // `||` and the comparisons take what can be compared at all
    if (std.mem.eql(u8, f.name, "||") and f.params[0] == .same and same.?.type != .list and same.?.type != .binary) return null;
    var nullable = !f.never_null and (f.kind != .scalar or arguments.len == 0);
    if (!f.never_null) for (arguments) |a| {
        nullable = nullable or a.nullable;
    };
    if (std.mem.eql(u8, f.name, "coalesce")) nullable = for (arguments) |a| {
        if (!a.nullable) break false;
    } else true;
    switch (f.result) {
        .element => nullable = true,
        else => {},
    }
    return .{ .{ .function = f, .types = out, .result = try resultType(arena, f, out, arguments, same), .nullable = nullable }, total };
}

fn resultType(arena: Allocator, f: *const Function, out: []const DataType, arguments: []const Expr, same: ?Expr) Allocator.Error!DataType {
    switch (f.result) {
        .type => |t| return t,
        .first => return out[0],
        .same => return same.?.type,
        .whole => return switch (out[0]) {
            // 9.9 becomes 10
            .decimal => |d| if (d.scale == 0) out[0] else .{ .decimal = .{ .precision = @min(coerce.max_precision, d.precision - d.scale + 1), .scale = 0 } },
            else => out[0],
        },
        .rounded => {
            if (out[0] != .decimal) return out[0];
            const d = out[0].decimal;
            const digits: i128 = if (arguments[1].kind == .constant and arguments[1].kind.constant == .int) arguments[1].kind.constant.int else d.scale;
            if (digits >= d.scale) return out[0];
            const scale: u8 = @intCast(@max(0, digits));
            return .{ .decimal = .{ .precision = @min(coerce.max_precision, d.precision - d.scale + scale + 1), .scale = scale } };
        },
        .sum => return if (coerce.asDecimal(out[0])) |d| .{ .decimal = .{ .precision = coerce.max_precision, .scale = d.scale } } else .float64,
        .list => return listOf(arena, out[0]),
        .element => return out[0].list.element,
        .keys => return listOf(arena, out[0].map.key),
        .values => return listOf(arena, out[0].map.value),
        .special => unreachable,
    }
}

pub fn listOf(arena: Allocator, element: DataType) Allocator.Error!DataType {
    const list = try arena.create(DataType.List);
    list.* = .{ .element = element };
    return .{ .list = list };
}
