//! AWS Signature Version 4, the form S3 uses.

const std = @import("std");
const calendar = @import("types").calendar;
const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;

pub const Credentials = struct {
    access_key: []const u8,
    secret_key: []const u8,
    session_token: ?[]const u8 = null,
};

pub const Pair = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    method: []const u8,
    host: []const u8,
    /// Not encoded
    path: []const u8,
    /// Not encoded, in any order
    query: []const Pair = &.{},
    /// Lower-case names. All of them are signed.
    headers: []const Pair = &.{},
    body: []const u8 = "",
    region: []const u8,
    /// Seconds since 1970
    time: i64,
};

pub const Signed = struct {
    /// Path and query, encoded as they were signed
    target: []const u8,
    /// The headers of the request and those that signing adds, without `host`
    /// and `authorization`
    headers: []const Pair,
    /// Null for an anonymous request
    authorization: ?[]const u8,
};

pub fn sign(arena: Allocator, request: Request, credentials: ?Credentials) Allocator.Error!Signed {
    const path = try encode(arena, request.path, true);
    const query = try encodeQuery(arena, request.query);
    const target = if (query.len == 0) path else try std.mem.concat(arena, u8, &.{ path, "?", query });

    var headers: std.ArrayList(Pair) = .empty;
    try headers.appendSlice(arena, request.headers);
    const signer = credentials orelse return .{ .target = target, .headers = headers.items, .authorization = null };

    const stamp = try timestamp(arena, request.time);
    const body_hash = try hexHash(arena, request.body);
    try headers.append(arena, .{ .name = "x-amz-content-sha256", .value = body_hash });
    try headers.append(arena, .{ .name = "x-amz-date", .value = stamp });
    if (signer.session_token) |token| try headers.append(arena, .{ .name = "x-amz-security-token", .value = token });

    const sorted = try std.mem.concat(arena, Pair, &.{ headers.items, &.{.{ .name = "host", .value = request.host }} });
    std.mem.sortUnstable(Pair, sorted, {}, lessThan);
    var canonical: std.ArrayList(u8) = .empty;
    try canonical.print(arena, "{s}\n{s}\n{s}\n", .{ request.method, path, query });
    var names: std.ArrayList(u8) = .empty;
    for (sorted, 0..) |header, i| {
        try canonical.print(arena, "{s}:{s}\n", .{ header.name, std.mem.trim(u8, header.value, " ") });
        try names.print(arena, "{s}{s}", .{ if (i == 0) "" else ";", header.name });
    }
    try canonical.print(arena, "\n{s}\n{s}", .{ names.items, body_hash });

    const scope = try std.fmt.allocPrint(arena, "{s}/{s}/s3/aws4_request", .{ stamp[0..8], request.region });
    const text = try std.fmt.allocPrint(arena, "AWS4-HMAC-SHA256\n{s}\n{s}\n{s}", .{ stamp, scope, try hexHash(arena, canonical.items) });

    const secret = try std.mem.concat(arena, u8, &.{ "AWS4", signer.secret_key });
    var key: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&key, stamp[0..8], secret);
    for ([_][]const u8{ request.region, "s3", "aws4_request", text }) |part| {
        const previous = key;
        Hmac.create(&key, part, &previous);
    }
    return .{
        .target = target,
        .headers = headers.items,
        .authorization = try std.fmt.allocPrint(
            arena,
            "AWS4-HMAC-SHA256 Credential={s}/{s}, SignedHeaders={s}, Signature={x}",
            .{ signer.access_key, scope, names.items, &key },
        ),
    };
}

fn lessThan(_: void, a: Pair, b: Pair) bool {
    return switch (std.mem.order(u8, a.name, b.name)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.lessThan(u8, a.value, b.value),
    };
}

fn hexHash(arena: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.allocPrint(arena, "{x}", .{&digest});
}

/// `20261226T101500Z`
fn timestamp(arena: Allocator, seconds: i64) Allocator.Error![]const u8 {
    const date = calendar.civilFromDays(@intCast(@divFloor(seconds, 86_400)));
    const time: u32 = @intCast(@mod(seconds, 86_400));
    return std.fmt.allocPrint(arena, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{
        @as(u32, @intCast(date.year)), date.month, date.day, time / 3600, time / 60 % 60, time % 60,
    });
}

/// Percent-encodes everything but letters, digits and `-._~`.
fn encode(arena: Allocator, text: []const u8, keep_slash: bool) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, text.len);
    for (text) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-', '.', '_', '~' => try out.append(arena, c),
        '/' => try out.appendSlice(arena, if (keep_slash) "/" else "%2F"),
        else => try out.print(arena, "%{X:0>2}", .{c}),
    };
    return out.items;
}

pub fn encodeQuery(arena: Allocator, query: []const Pair) Allocator.Error![]const u8 {
    const encoded = try arena.alloc(Pair, query.len);
    for (query, encoded) |in, *out| out.* = .{
        .name = try encode(arena, in.name, false),
        .value = try encode(arena, in.value, false),
    };
    std.mem.sortUnstable(Pair, encoded, {}, lessThan);
    var out: std.ArrayList(u8) = .empty;
    for (encoded, 0..) |pair, i| try out.print(arena, "{s}{s}={s}", .{ if (i == 0) "" else "&", pair.name, pair.value });
    return out.items;
}

test "signatures equal botocore's" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct {
        method: []const u8,
        host: []const u8,
        path: []const u8,
        query: []const Pair,
        headers: []const Pair,
        body: []const u8,
        region: []const u8,
        time: i64,
        access_key: []const u8,
        secret_key: []const u8,
        session_token: ?[]const u8,
        target: []const u8,
        authorization: []const u8,
    };
    const cases = try std.json.parseFromSliceLeaky([]const Case, arena, @embedFile("sigv4_cases.json"), .{});
    try std.testing.expect(cases.len >= 100);
    for (cases) |case| {
        const signed = try sign(arena, .{
            .method = case.method,
            .host = case.host,
            .path = case.path,
            .query = case.query,
            .headers = case.headers,
            .body = case.body,
            .region = case.region,
            .time = case.time,
        }, .{ .access_key = case.access_key, .secret_key = case.secret_key, .session_token = case.session_token });
        try std.testing.expectEqualStrings(case.target, signed.target);
        try std.testing.expectEqualStrings(case.authorization, signed.authorization.?);
    }
}
