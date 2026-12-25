//! One HTTP request with a time limit. Repeating it is up to the caller.

const std = @import("std");
const Pair = @import("sigv4.zig").Pair;
const Allocator = std.mem.Allocator;
const Client = std.http.Client;
const Io = std.Io;

pub const Request = struct {
    method: std.http.Method,
    /// `https://host:port`
    base: []const u8,
    host: []const u8,
    /// Encoded path and query
    target: []const u8,
    headers: []const Pair = &.{},
    authorization: ?[]const u8 = null,
    body: []const u8 = "",
    /// Where a successful body goes, which must have exactly this length.
    /// Without it the body is in `Response.body`.
    into: ?[]u8 = null,
    timeout: Io.Duration,
};

pub const Response = struct {
    status: u10,
    etag: ?[]const u8 = null,
    /// `x-amz-meta-scalake-put`
    put_id: ?[]const u8 = null,
    content_length: ?u64 = null,
    body: []const u8 = "",
};

pub const Error = error{
    /// The connection could not be made, broke, or stayed silent.
    Failed,
    TimedOut,
} || Allocator.Error || Io.Cancelable;

const max_body = 16 << 20;

/// Results live in `arena`, which no other thread may use meanwhile.
pub fn send(client: *Client, arena: Allocator, request: Request) Error!Response {
    const io = client.io;
    var done: Io.Event = .unset;
    var future = io.concurrent(sendAndSignal, .{ client, arena, request, &done }) catch
        return perform(client, arena, request); // no thread to spare for a limit
    const deadline = (Io.Timeout{ .duration = .{ .raw = request.timeout, .clock = .awake } }).toDeadline(io);
    while (!done.isSet()) {
        done.waitTimeout(io, deadline) catch |err| switch (err) {
            error.Timeout => {
                if (deadline.toDurationFromNow(io).?.raw.nanoseconds > 0) continue; // woken early
                // It may have finished just now
                return future.cancel(io) catch |e| if (e == error.Canceled) error.TimedOut else e;
            },
            error.Canceled => {
                _ = future.cancel(io) catch {};
                return error.Canceled;
            },
        };
    }
    return future.await(io);
}

fn sendAndSignal(client: *Client, arena: Allocator, request: Request, done: *Io.Event) Error!Response {
    defer done.set(client.io);
    return perform(client, arena, request);
}

fn perform(client: *Client, arena: Allocator, request: Request) Error!Response {
    return exchange(client, arena, request) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => {
            // A cancelation inside the connection's streams arrives as a plain
            // failure, so ask again before calling it one
            client.io.checkCancel() catch return error.Canceled;
            return error.Failed;
        },
    };
}

fn exchange(client: *Client, arena: Allocator, request: Request) !Response {
    const headers = try arena.alloc(std.http.Header, request.headers.len);
    for (request.headers, headers) |in, *out| out.* = .{ .name = in.name, .value = in.value };
    const uri = try std.Uri.parse(try std.mem.concat(arena, u8, &.{ request.base, request.target }));
    var sent = try client.request(request.method, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{
            .host = .{ .override = request.host },
            .user_agent = .{ .override = "scalake" },
            .accept_encoding = .omit,
            .authorization = if (request.authorization) |a| .{ .override = a } else .omit,
        },
        .extra_headers = headers,
    });
    defer sent.deinit();
    if (request.method.requestHasBody()) {
        sent.transfer_encoding = .{ .content_length = request.body.len };
        var body = try sent.sendBodyUnflushed(&.{});
        try body.writer.writeAll(request.body);
        try body.end();
        try sent.connection.?.flush();
    } else try sent.sendBodiless();

    var received = try sent.receiveHead(&.{});
    if (received.head.status == .no_content) {
        // Has no body and says so by its status alone. Without a length the client
        // would read until the server closes the connection.
        received.head.content_length = 0;
        sent.response_content_length = 0;
    }
    var response: Response = .{
        .status = @intFromEnum(received.head.status),
        .content_length = received.head.content_length,
    };
    var iterator = received.head.iterateHeaders();
    while (iterator.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "etag")) response.etag = try arena.dupe(u8, header.value);
        if (std.ascii.eqlIgnoreCase(header.name, "x-amz-meta-scalake-put")) response.put_id = try arena.dupe(u8, header.value);
    }
    if (request.method == .HEAD) return response;
    var buffer: [4096]u8 = undefined;
    const reader = received.reader(&buffer);
    if (request.into != null and received.head.status.class() == .success) {
        if (response.content_length != request.into.?.len) return error.WrongLength;
        try reader.readSliceAll(request.into.?);
    } else {
        response.body = try reader.allocRemaining(arena, .limited(max_body));
        if (response.content_length) |length| if (response.body.len != length) return error.WrongLength;
    }
    // Reading to the end lets the connection be used again
    _ = try reader.discardRemaining();
    return response;
}
