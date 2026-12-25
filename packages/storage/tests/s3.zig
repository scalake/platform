//! The conformance suite against a real server, which tests/interop.py starts.

const std = @import("std");
const storage = @import("storage");
const testing = std.testing;

test "the conformance suite passes on S3" {
    var environ = try testing.environ.createMap(testing.allocator);
    defer environ.deinit();
    // Small parts, so that the suite covers uploads in parts too, down to what S3 allows
    for ([_]usize{ 8 << 20, 5 << 20 }) |part_size| {
        var s3: storage.S3 = try .init(testing.allocator, testing.io, .{
            .bucket = environ.get("SCALAKE_TEST_BUCKET") orelse return error.NoBucketGiven,
            .region = environ.get("AWS_REGION") orelse "us-east-1",
            .endpoint = environ.get("SCALAKE_TEST_ENDPOINT"),
            .credentials = .{ .chain = &environ },
            .part_size = part_size,
        });
        defer s3.deinit();
        try storage.conformance.run(testing.allocator, testing.io, s3.storage(), "scalake-test/");
        try largeObject(s3.storage(), "scalake-test/large");
    }
}

/// 11 MiB: more than one part, and a last part that is short.
fn largeObject(s: storage.Storage, key: []const u8) !void {
    const gpa = testing.allocator;
    const content = try gpa.alloc(u8, (11 << 20) + 17);
    defer gpa.free(content);
    var prng: std.Random.DefaultPrng = .init(11);
    prng.random().bytes(content);
    const etag = try s.put(key, content, .if_absent);
    defer s.delete(key) catch {};
    try testing.expectError(error.PreconditionFailed, s.put(key, content, .if_absent));
    const object = try s.open(key);
    defer object.close();
    try testing.expect(object.etag.eql(etag));
    const copy = try gpa.alloc(u8, content.len);
    defer gpa.free(copy);
    try object.read(&.{.{ .offset = 0, .buffer = copy }});
    try testing.expect(std.mem.eql(u8, content, copy));
    _ = try s.put(key, content, .{ .if_match = etag });
}
