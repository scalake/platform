//! Small files with everything they should give, bad rows included.

const std = @import("std");
const columnar = @import("columnar");
const csv = @import("csv.zig");
const json = @import("json.zig");
const write = @import("write.zig");
const Reason = @import("reject.zig").Reason;
const memory = @import("storage").memory;
const gpa = std.testing.allocator;

const Bad = struct { u64, Reason, ?usize };

/// `rows` is what the JSON writer makes of the batches.
fn expect(reader: anytype, column_types: []const u8, rows: []const u8, bad: []const Bad) !void {
    defer reader.deinit();
    var seen: std.Io.Writer.Allocating = .init(gpa);
    defer seen.deinit();
    for (reader.columns, 0..) |column, i| try seen.writer.print("{s}{s} {t}", .{ if (i > 0) ", " else "", column.name, column.type });
    try std.testing.expectEqualStrings(column_types, seen.written());
    seen.clearRetainingCapacity();
    var count: usize = 0;
    while (try reader.next(2)) |batch| {
        defer batch.release();
        var writer: write.Json = .{ .gpa = gpa, .out = &seen.writer };
        try writer.write(batch);
        for (reader.rejects.list.items) |r| {
            if (count == bad.len) return error.TooManyRejects;
            try std.testing.expectEqualDeep(bad[count], Bad{ r.line, r.reason, r.column });
            count += 1;
        }
    }
    try std.testing.expectEqualStrings(rows, seen.written());
    try std.testing.expectEqual(bad.len, count);
}

fn expectCsv(source: []const u8, options: csv.Options, column_types: []const u8, rows: []const u8, bad: []const Bad) !void {
    var o = options;
    o.max_rejects = 100;
    var reader: csv.Reader = try .open(gpa, memory.object(&source), o);
    try expect(&reader, column_types, rows, bad);
}

fn expectJson(source: []const u8, options: json.Options, column_types: []const u8, rows: []const u8, bad: []const Bad) !void {
    var o = options;
    o.max_rejects = 100;
    var reader: json.Reader = try .open(gpa, memory.object(&source), o);
    try expect(&reader, column_types, rows, bad);
}

test "CSV in all shapes" {
    try expectCsv("\xef\xbb\xbfid,name,name,\r\n1,a,\"b,\"\"c\"\"\",x\r\n\r\n2,\"\",,\"y\nz\"", .{}, "id int64, name string, name_1 string, column3 string",
        \\{"id":1,"name":"a","name_1":"b,\"c\"","column3":"x"}
        \\{"id":2,"name":"","name_1":null,"column3":"y\nz"}
        \\
    , &.{});
    try expectCsv("1;'a\\'b'\r2;NA\r", .{ .delimiter = ';', .quote = '\'', .escape = '\\', .header = false, .null_text = "NA" }, "column0 int64, column1 string",
        \\{"column0":1,"column1":"a'b"}
        \\{"column0":2,"column1":null}
        \\
    , &.{});
    // With one column an empty line is a null
    try expectCsv("n\n1\n\n\"\"\n4", .{}, "n int64", "{\"n\":1}\n{\"n\":null}\n{\"n\":null}\n{\"n\":4}\n", &.{});
    try expectCsv("a,b\n", .{}, "a string, b string", "", &.{});
}

test "bad CSV rows" {
    // An open quote costs one line only, even if a later quote closes it
    try expectCsv("a,b\n1,\"x\n2,y\n3,\"z\"\n4\n5,6,7\n6,\"w\"w\n7,\xff\n8,\"open\n9,v\n", .{}, "a int64, b string",
        \\{"a":2,"b":"y"}
        \\{"a":3,"b":"z"}
        \\{"a":9,"b":"v"}
        \\
    , &.{
        .{ 2, .text_after_quote, null }, .{ 5, .too_few_fields, null },  .{ 6, .too_many_fields, null },
        .{ 7, .text_after_quote, null }, .{ 8, .invalid_unicode, null }, .{ 9, .unterminated_quote, null },
    });
    const columns = [_]columnar.Field{ .{ .name = "a", .type = .int8, .nullable = false }, .{ .name = "b", .type = .date } };
    try expectCsv("a,b\n1,2024-02-30\n,2024-01-01\n200,\n\"x\n\",\n5,2024-02-29\n", .{ .columns = &columns }, "a int8, b date", "{\"a\":5,\"b\":\"2024-02-29\"}\n", &.{
        .{ 2, .out_of_range, 1 }, .{ 3, .unexpected_null, 0 }, .{ 4, .out_of_range, 0 }, .{ 5, .invalid_value, 0 },
    });
    try expectCsv("a,b\n1,23456789\n2,3\n\"4\n\n\n\n\n\n\",5\n", .{ .max_record = 8 }, "a int64, b int64", "{\"a\":2,\"b\":3}\n", &.{
        .{ 2, .too_long, null }, .{ 4, .too_long, null }, .{ 10, .unterminated_quote, null },
    });
}

test "errors when opening a CSV file" {
    const columns = [_]columnar.Field{.{ .name = "b", .type = .int8 }};
    const cases = [_]struct { []const u8, csv.Options, anyerror }{
        .{ "", .{}, error.NoColumns },
        .{ "\"a\n1\n", .{}, error.InvalidHeader },
        .{ "a\n1\n", .{ .columns = &columns }, error.HeaderMismatch },
        .{ "a\n1\n", .{ .delimiter = '"' }, error.InvalidOptions },
    };
    for (cases) |case| try std.testing.expectError(case[2], csv.Reader.open(gpa, memory.object(&case[0]), case[1]));
    // By default one bad row is too many
    const source: []const u8 = "a,b\n1,2\n3\n";
    var reader: csv.Reader = try .open(gpa, memory.object(&source), .{});
    defer reader.deinit();
    try std.testing.expectError(error.TooManyRejects, reader.next(10));
    try std.testing.expectEqual(3, reader.rejects.list.items[0].line);
}

test "JSON in all shapes" {
    try expectJson(
        \\{"a": 1, "b": {"x": [1, 2.5], "y": null}, "c": "2024-01-01"}
        \\
        \\ {"c": null, "b": {"z": "\u00e9\n"}, "d": 12345678901234567890, "e": {}}
        \\{"a": -3, "d": [1,  "x"], "e": {}}
    , .{}, "a int64, b struct, c date, d string, e string",
        \\{"a":1,"b":{"x":[1.0,2.5],"y":null,"z":null},"c":"2024-01-01","d":null,"e":null}
        \\{"a":null,"b":{"x":null,"y":null,"z":"é\n"},"c":null,"d":"12345678901234567890","e":"{}"}
        \\{"a":-3,"b":null,"c":null,"d":"[1,  \"x\"]","e":"{}"}
        \\
    , &.{});
    const columns = [_]columnar.Field{
        .{ .name = "m", .type = .{ .map = &.{ .key = .int32, .value = .{ .decimal = .{ .precision = 5, .scale = 2 } } } } },
        .{ .name = "f", .type = .float64 },
    };
    try expectJson("{\"m\": {\"1\": 1.25, \"2\": null}, \"f\": \"nan\"}\n{\"m\": {\"1\": 1, \"01\": 2}}\n{\"f\": true}\n{\"g\": 1}", .{ .columns = &columns }, "m map, f float64", "{\"m\":{\"1\":1.25,\"2\":null},\"f\":\"nan\"}\n", &.{
        .{ 2, .duplicate_key, 0 }, .{ 3, .invalid_value, 1 }, .{ 4, .unknown_key, null },
    });
    try expectJson("{\"g\": 1, \"f\": 2}", .{ .columns = columns[1..], .unknown_keys = .ignore }, "f float64", "{\"f\":2.0}\n", &.{});
}

test "bad JSON rows" {
    try expectJson("{\"a\":1}\n{\"a\":}\n[1]\n{\"a\":1,\"a\":2}\n{\"a\":\"\\ud800\"}\n{\"a\":\"\xff\"}\n{\"a\":" ++ "[" ** 200 ++ "\n{\"a\":2}", .{}, "a int64", "{\"a\":1}\n{\"a\":2}\n", &.{
        .{ 2, .invalid_json, null },    .{ 3, .not_an_object, null },   .{ 4, .duplicate_key, null },
        .{ 5, .invalid_unicode, null }, .{ 6, .invalid_unicode, null }, .{ 7, .too_deep, null },
    });
}

test "CSV comes back as it was" {
    const source: []const u8 = "{\"a\":\"\",\"b\":\" x\",\"c\":[1]}\n{\"a\":null,\"b\":\"q\\\"\\r\\n,\",\"c\":null}\n";
    var reader: json.Reader = try .open(gpa, memory.object(&source), .{});
    defer reader.deinit();
    const batch = (try reader.next(10)).?;
    defer batch.release();
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var writer: write.Csv = .{ .gpa = gpa, .out = &out.writer, .options = .{} };
    try writer.write(batch);
    try std.testing.expectEqualStrings("a,b,c\n\"\",\" x\",[1]\n,\"q\"\"\r\n,\",\n", out.written());
}
