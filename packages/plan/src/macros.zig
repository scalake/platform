//! Functions that are short for an expression of others. The parameters are `a`,
//! `b` and `c`; an argument that is used twice is computed once.

const std = @import("std");

pub const Macro = struct { []const u8, usize, []const u8 };

/// Name, number of arguments, and what it stands for
pub const all = [_]Macro{
    .{ "list_append", 2, "list_concat(a, [b])" },
    .{ "array_append", 2, "list_concat(a, [b])" },
    .{ "array_push_back", 2, "list_concat(a, [b])" },
    .{ "list_prepend", 2, "list_concat([a], b)" },
    .{ "array_prepend", 2, "list_concat([a], b)" },
    .{ "array_push_front", 2, "list_concat([b], a)" },
    .{ "array_pop_back", 1, "a[1:length(a) - 1]" },
    .{ "array_pop_front", 1, "a[2:]" },
    .{ "list_has_any", 2, "CASE WHEN b IS NOT NULL THEN length(list_filter(a, LAMBDA x: contains(b, x))) > 0 END" },
    .{ "array_has_any", 2, "list_has_any(a, b)" },
    .{ "list_has_all", 2, "CASE WHEN a IS NOT NULL THEN length(list_filter(b, LAMBDA x: x IS NOT NULL AND NOT contains(a, x))) = 0 END" },
    .{ "array_has_all", 2, "list_has_all(a, b)" },
    .{ "list_intersect", 2, "CASE WHEN a IS NOT NULL THEN coalesce(list_distinct(list_filter(b, LAMBDA x: contains(a, x))), []) END" },
    .{ "array_intersect", 2, "list_intersect(a, b)" },
    .{ "list_unique", 1, "length(list_distinct(a))" },
    .{ "array_unique", 1, "length(list_distinct(a))" },
    .{ "array_to_string", 2, "CASE length(a) WHEN 0 THEN '' ELSE list_aggregate(list_transform(a, LAMBDA x: x::VARCHAR), 'string_agg', b) END" },
    .{ "list_negative_inner_product", 2, "-list_inner_product(a, b)" },
    .{ "list_negative_dot_product", 2, "-list_inner_product(a, b)" },
    .{ "list_cosine_distance", 2, "1 - list_cosine_similarity(a, b)" },
    .{ "map_contains", 2, "contains(map_keys(a), b)" },
    .{ "map_contains_value", 2, "contains(map_values(a), b)" },
    .{ "map_contains_entry", 3, "CASE WHEN a IS NOT NULL THEN coalesce(a[b] = c, false) END" },
    .{ "map_extract_value", 2, "a[b]" },
    .{ "map_extract", 2, "CASE WHEN contains(map_keys(a), b) THEN [a[b]] ELSE [][1:0] END" },
    .{ "add", 2, "a + b" },
    .{ "subtract", 2, "a - b" },
    .{ "multiply", 2, "a * b" },
    .{ "date_add", 2, "a + b" },
    .{ "ago", 1, "now() - a" },
    .{ "constant_or_null", 2, "CASE WHEN b IS NOT NULL THEN a END" },
};

pub fn find(name: []const u8, arguments: usize) ?Macro {
    for (all) |m| if (m[1] == arguments and std.ascii.eqlIgnoreCase(m[0], name)) return m;
    return null;
}
