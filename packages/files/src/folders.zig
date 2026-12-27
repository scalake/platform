//! Columns that folders give: all files in `year=2024/month=5/` have these two.

const std = @import("std");
const types = @import("types");
const Allocator = std.mem.Allocator;
const DataType = types.DataType;
const Value = types.Value;

pub const Folder = struct {
    name: []const u8,
    /// Null for the name that Hive gives to rows without a value
    text: ?[]const u8,
};

const no_value = "__HIVE_DEFAULT_PARTITION__";

/// The folders of a path that have a key and a value. The first counts if a key
/// is there twice. Sorted by key, so that the order of the columns does not depend
/// on which file is the first.
pub fn of(arena: Allocator, path: []const u8) (Allocator.Error || error{InvalidUtf8})![]const Folder {
    var out: std.ArrayList(Folder) = .empty;
    var parts = std.mem.splitScalar(u8, path[0 .. std.mem.lastIndexOfScalar(u8, path, '/') orelse 0], '/');
    next: while (parts.next()) |part| {
        const name, const text = std.mem.cutScalar(u8, part, '=') orelse continue;
        if (name.len == 0 or std.mem.indexOfScalar(u8, text, '=') != null) continue;
        for (out.items) |f| if (std.mem.eql(u8, f.name, name)) continue :next;
        if (!std.unicode.utf8ValidateSlice(part)) return error.InvalidUtf8;
        const decoded = std.Uri.percentDecodeInPlace(try arena.dupe(u8, text));
        try out.append(arena, .{
            .name = try arena.dupe(u8, name),
            .text = if (std.mem.eql(u8, text, no_value)) null else if (std.unicode.utf8ValidateSlice(decoded)) decoded else text,
        });
    }
    std.mem.sort(Folder, out.items, {}, struct {
        fn less(_: void, a: Folder, b: Folder) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    return out.items;
}

pub fn find(folders: []const Folder, name: []const u8) ?Folder {
    return for (folders) |f| {
        if (std.mem.eql(u8, f.name, name)) break f;
    } else null;
}

/// The first type that all values have
pub fn typeOf(texts: []const ?[]const u8) DataType {
    const has_values = for (texts) |t| {
        if (t != null) break true;
    } else false;
    if (has_values) for ([_]DataType{ .int64, .date, .timestamp }) |t| {
        for (texts) |text| {
            if (text) |x| _ = valueOf(x, t) orelse break;
        } else return t;
    };
    return .string;
}

/// Null if the text is no such value
pub fn valueOf(text: []const u8, t: DataType) ?Value {
    if (t == .string) return .{ .bytes = text };
    if (text.len == 0) return null;
    if (t == .int64) {
        // 007 may be the name of something
        const digits = if (text[0] == '-') text[1..] else text;
        if (digits.len == 0 or (digits[0] == '0' and text.len > 1)) return null;
        for (digits) |c| if (!std.ascii.isDigit(c)) return null;
        return .{ .int = std.fmt.parseInt(i64, text, 10) catch return null };
    }
    if (!std.ascii.isDigit(text[0]) or (t == .date and text.len > "2024-01-02".len)) return null;
    // Times need no memory
    var none: std.heap.FixedBufferAllocator = .init(&.{});
    return types.cast(none.allocator(), .{ .bytes = text }, .string, t, .utc) catch null;
}

test of {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const found = try of(arena.allocator(), "s3://b/year=2024/x/a%20b=1%2F2/year=7/n=" ++ no_value ++ "/=1/p=q=r/z=a%2/k=v.parquet");
    const expected = [_]Folder{ .{ .name = "a%20b", .text = "1/2" }, .{ .name = "n", .text = null }, .{ .name = "year", .text = "2024" }, .{ .name = "z", .text = "a%2" } };
    try std.testing.expectEqualDeep(@as([]const Folder, &expected), found);
    try std.testing.expectEqual(0, (try of(arena.allocator(), "a=1")).len);
}

test typeOf {
    const eq = std.testing.expectEqual;
    for ([_][]const ?[]const u8{ &.{ "5", "-12", "0" }, &.{ null, "7" } }) |t| try eq(DataType.int64, typeOf(t));
    for ([_][]const ?[]const u8{ &.{"2024-01-02"}, &.{ null, "1999-12-31" } }) |t| try eq(DataType.date, typeOf(t));
    try std.testing.expect(typeOf(&.{"2024-01-02 03:04:05"}) == .timestamp);
    for ([_][]const ?[]const u8{ &.{null}, &.{""}, &.{ "5", "05" }, &.{ "5", "2024-01-02" }, &.{"-0"}, &.{"+3"}, &.{"1.5"}, &.{"99999999999999999999"}, &.{"2024-02-30"}, &.{"infinity"} }) |t| try eq(DataType.string, typeOf(t));
}
