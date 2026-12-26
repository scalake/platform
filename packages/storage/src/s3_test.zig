//! S3 against a server that misbehaves on cue.

const std = @import("std");
const interface = @import("storage.zig");
const S3 = @import("s3.zig").S3;
const Io = std.Io;
const testing = std.testing;
const io = testing.io;

const Step = struct {
    /// The raw answer. `{id}` becomes the id of the last put.
    answer: []const u8 = "",
    then: enum { keep, close, hang } = .keep,
};

/// Answers one request after the other from a script.
const Server = struct {
    listener: Io.net.Server,
    script: []const Step,
    step: usize = 0,
    connections: usize = 0,
    requests: std.ArrayList([]const u8) = .empty,
    arena: std.heap.ArenaAllocator,
    id: []const u8 = "",
    group: Io.Group = .init,
    endpoint: []const u8,

    fn start(script: []const Step) !*Server {
        const self = try testing.allocator.create(Server);
        var address = try Io.net.IpAddress.parse("127.0.0.1", 0);
        self.* = .{
            .listener = try address.listen(io, .{}),
            .script = script,
            .arena = .init(testing.allocator),
            .endpoint = undefined,
        };
        self.endpoint = try std.fmt.allocPrint(self.arena.allocator(), "http://127.0.0.1:{d}", .{self.listener.socket.address.getPort()});
        try self.group.concurrent(io, serve, .{self});
        return self;
    }

    fn stop(self: *Server) void {
        self.group.cancel(io);
        self.listener.deinit(io);
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    fn serve(self: *Server) void {
        while (self.step < self.script.len) {
            const stream = self.listener.accept(io) catch return;
            defer stream.close(io);
            self.connections += 1;
            self.converse(stream) catch |err| if (err == error.Canceled) return;
        }
    }

    fn converse(self: *Server, stream: Io.net.Stream) !void {
        var in_buffer: [16 << 10]u8 = undefined;
        var out_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        return self.converseOn(&reader, &writer) catch |err| {
            // The streams tell of a cancelation as a plain failure. It comes only
            // once, so `serve` would wait for a connection forever.
            if (reader.err) |e| if (e == error.Canceled) return error.Canceled;
            if (writer.err) |e| if (e == error.Canceled) return error.Canceled;
            return err;
        };
    }

    fn converseOn(self: *Server, reader: *Io.net.Stream.Reader, writer: *Io.net.Stream.Writer) !void {
        const arena = self.arena.allocator();
        while (self.step < self.script.len) {
            var request: std.ArrayList(u8) = .empty;
            var length: usize = 0;
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                try request.appendSlice(arena, line);
                if (std.ascii.startsWithIgnoreCase(line, "content-length: ")) length = try std.fmt.parseInt(usize, line[16 .. line.len - 2], 10);
                if (std.ascii.startsWithIgnoreCase(line, "x-amz-meta-scalake-put: ")) self.id = try arena.dupe(u8, line[24 .. line.len - 2]);
                if (line.len == 2) break;
            }
            try request.appendSlice(arena, try reader.interface.take(length));
            try self.requests.append(arena, request.items);
            const step = self.script[self.step];
            self.step += 1;
            if (step.then == .hang) try io.sleep(.fromSeconds(60), .awake);
            try writer.interface.writeAll(try std.mem.replaceOwned(u8, arena, step.answer, "{id}", self.id));
            try writer.interface.flush();
            if (step.then == .close) return;
        }
    }

    fn connect(self: *Server, options: struct {
        part_size: usize = 8 << 20,
        environ: ?*const std.process.Environ.Map = null,
    }) !S3 {
        return .init(testing.allocator, io, .{
            .bucket = "bucket",
            .region = "us-east-1",
            .endpoint = self.endpoint,
            .credentials = if (options.environ) |e| .{ .chain = e } else .{ .static = .{ .access_key = "a", .secret_key = "s" } },
            .part_size = options.part_size,
            .concurrency = 1,
            .attempts = 3,
            .backoff = .fromMilliseconds(1),
            .timeout = .fromMilliseconds(300),
        });
    }
};

fn answer(comptime status: []const u8, comptime headers: []const u8, comptime body: []const u8) []const u8 {
    return "HTTP/1.1 " ++ status ++ "\r\n" ++ headers ++ std.fmt.comptimePrint("content-length: {d}\r\n\r\n", .{body.len}) ++ body;
}

const head = "HTTP/1.1 200 OK\r\netag: \"v1\"\r\ncontent-length: 10\r\n\r\n";
const missed = answer("412 Precondition Failed", "", "<Error><Code>PreconditionFailed</Code></Error>");
const mine = "HTTP/1.1 200 OK\r\netag: \"new\"\r\nx-amz-meta-scalake-put: {id}\r\ncontent-length: 1\r\n\r\n";
const other = "HTTP/1.1 200 OK\r\netag: \"new\"\r\nx-amz-meta-scalake-put: 00\r\ncontent-length: 1\r\n\r\n";
const internal = answer("500 Internal Server Error", "", "<Error><Code>InternalError</Code></Error>");

test "reads survive a busy server, a cut-off body, a dropped connection and silence" {
    const server = try Server.start(&.{
        .{ .answer = answer("503 Slow Down", "", "") },
        .{ .answer = head },
        .{ .answer = "HTTP/1.1 206 Partial Content\r\ncontent-length: 10\r\n\r\n01234", .then = .close },
        .{ .then = .close },
        .{ .answer = answer("206 Partial Content", "", "0123456789") },
        .{ .then = .hang },
    });
    defer server.stop();
    var s3 = try server.connect(.{});
    defer s3.deinit();
    const object = try s3.storage().open("a b");
    defer object.close();
    try testing.expectEqual(10, object.size);
    var buffer: [10]u8 = undefined;
    try object.read(&.{.{ .offset = 0, .buffer = &buffer }});
    try testing.expectEqualStrings("0123456789", &buffer);
    const last = server.requests.items[4];
    try testing.expect(std.mem.startsWith(u8, last, "GET /bucket/a%20b HTTP/1.1\r\n"));
    try testing.expect(std.mem.indexOf(u8, last, "range: bytes=0-9\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, last, "if-match: \"v1\"\r\n") != null);
    // Silence, and then nobody there
    try testing.expectError(error.IoFailed, object.read(&.{.{ .offset = 0, .buffer = &buffer }}));
}

test "requests share a connection" {
    const server = try Server.start(&(@as([20]Step, @splat(.{ .answer = head }))));
    defer server.stop();
    var s3 = try server.connect(.{});
    defer s3.deinit();
    for (0..20) |_| (try s3.storage().open("a")).close();
    try testing.expectEqual(1, server.connections);
}

test "the server stops in the middle of a request" {
    const server = try Server.start(&.{.{ .answer = head }});
    const stream = try server.listener.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var writer = stream.writer(io, &.{});
    try writer.interface.writeAll("HEAD / HTTP/1.1\r\nhos");
    // Long enough for it to wait for the rest
    try io.sleep(.fromMilliseconds(50), .awake);
    server.stop();
}

test "giving up after the last attempt" {
    const server = try Server.start(&(@as([4]Step, @splat(.{ .answer = answer("503 Slow Down", "", "") }))));
    defer server.stop();
    var s3 = try server.connect(.{});
    defer s3.deinit();
    try testing.expectError(error.IoFailed, s3.storage().put("a", "x", .if_absent));
    try testing.expectEqual(3, server.step);
}

test "a conditional put whose answer was lost" {
    const Case = struct { script: []const Step, expected: anyerror![]const u8 };
    const cases = [_]Case{
        // It was carried out
        .{ .script = &.{ .{ .then = .close }, .{ .answer = missed }, .{ .answer = mine } }, .expected = "\"new\"" },
        .{ .script = &.{ .{ .answer = internal }, .{ .answer = missed }, .{ .answer = mine } }, .expected = "\"new\"" },
        // Somebody else's object: ours may have come before it
        .{ .script = &.{ .{ .then = .close }, .{ .answer = missed }, .{ .answer = other } }, .expected = error.OutcomeUnknown },
        .{ .script = &.{ .{ .then = .close }, .{ .then = .close }, .{ .then = .close }, .{ .answer = mine } }, .expected = "\"new\"" },
        // It surely was not
        .{ .script = &.{.{ .answer = missed }}, .expected = error.PreconditionFailed },
        .{ .script = &.{ .{ .answer = answer("503 Slow Down", "", "") }, .{ .answer = missed } }, .expected = error.PreconditionFailed },
        .{ .script = &.{.{ .answer = answer("404 Not Found", "", "<Error><Code>NoSuchKey</Code></Error>") }}, .expected = error.PreconditionFailed },
        .{
            .script = &.{ .{ .answer = answer("409 Conflict", "", "<Error><Code>ConditionalRequestConflict</Code></Error>") }, .{ .answer = answer("200 OK", "etag: \"new\"\r\n", "") } },
            .expected = "\"new\"",
        },
    };
    for (cases) |case| {
        const server = try Server.start(case.script);
        defer server.stop();
        var s3 = try server.connect(.{});
        defer s3.deinit();
        const result = s3.storage().put("a", "x", .{ .if_match = interface.ETag.init("\"old\"").? });
        if (case.expected) |etag| {
            try testing.expectEqualStrings(etag, (try result).slice());
        } else |err| try testing.expectError(err, result);
        try testing.expectEqual(case.script.len, server.step);
    }
}

test "an upload in parts, with a failure inside a 200" {
    const created = answer("200 OK", "", "<R><UploadId>u/1</UploadId></R>");
    const part = answer("200 OK", "etag: \"p\"\r\n", "");
    const completed = answer("200 OK", "", "<R><ETag>&quot;whole-3&quot;</ETag></R>");
    const failed = answer("200 OK", "", "<?xml?>\n<Error><Code>InternalError</Code></Error>");
    {
        const server = try Server.start(&.{
            .{ .answer = created }, .{ .answer = part },   .{ .answer = part },
            .{ .answer = part },    .{ .answer = failed }, .{ .answer = completed },
        });
        defer server.stop();
        var s3 = try server.connect(.{ .part_size = 4 });
        defer s3.deinit();
        const etag = try s3.storage().put("a", "0123456789", .if_absent);
        try testing.expectEqualStrings("\"whole-3\"", etag.slice());
        const requests = server.requests.items;
        try testing.expect(std.mem.startsWith(u8, requests[3], "PUT /bucket/a?partNumber=3&uploadId=u%2F1 "));
        try testing.expect(std.mem.endsWith(u8, requests[3], "\r\n\r\n89"));
        try testing.expect(std.mem.indexOf(u8, requests[5], "if-none-match: *\r\n") != null);
    }
    { // A lost race, or a refused part, removes what was sent
        // As servers send it: no length, because there never is a body
        const gone = "HTTP/1.1 204 No Content\r\n\r\n";
        const denied = answer("403 Forbidden", "", "<Error><Code>AccessDenied</Code></Error>");
        for ([_]Step{ .{ .answer = missed }, .{ .answer = denied } }, [_]anyerror{ error.PreconditionFailed, error.AccessDenied }) |step, err| {
            const server = try Server.start(&.{ .{ .answer = created }, .{ .answer = part }, .{ .answer = part }, step, .{ .answer = gone }, .{ .answer = gone } });
            defer server.stop();
            var s3 = try server.connect(.{ .part_size = 5 });
            defer s3.deinit();
            try testing.expectError(err, s3.storage().put("a", "0123456789", .if_absent));
            try testing.expect(std.mem.startsWith(u8, server.requests.items[4], "DELETE /bucket/a?uploadId=u%2F1 "));
            try testing.expectEqual(5, server.requests.items.len);
        }
    }
}

test "credentials come from instance metadata and are renewed when refused" {
    const first = "{\"Code\":\"Success\",\"AccessKeyId\":\"K1\",\"SecretAccessKey\":\"s\",\"Token\":\"t1\",\"Expiration\":\"2100-01-01T00:00:00Z\"}";
    const second = "{\"AccessKeyId\":\"K2\",\"SecretAccessKey\":\"s\",\"Token\":\"t2\",\"Expiration\":\"2100-01-01T00:00:00Z\"}";
    const server = try Server.start(&.{
        .{ .answer = answer("200 OK", "", "session") },
        .{ .answer = answer("200 OK", "", "my-role") },
        .{ .answer = answer("200 OK", "", first) },
        .{ .answer = head },
        .{ .answer = "HTTP/1.1 400 Bad Request\r\ncontent-length: 0\r\n\r\n" }, // expired early
        .{ .answer = answer("200 OK", "", "session") },
        .{ .answer = answer("200 OK", "", "my-role") },
        .{ .answer = answer("200 OK", "", second) },
        .{ .answer = head },
    });
    defer server.stop();
    var environ: std.process.Environ.Map = .init(testing.allocator);
    defer environ.deinit();
    try environ.put("AWS_EC2_METADATA_SERVICE_ENDPOINT", server.endpoint);
    var s3 = try server.connect(.{ .environ = &environ });
    defer s3.deinit();
    (try s3.storage().open("a")).close();
    (try s3.storage().open("a")).close();
    const requests = server.requests.items;
    try testing.expectEqual(9, requests.len);
    try testing.expect(std.mem.startsWith(u8, requests[2], "GET /latest/meta-data/iam/security-credentials/my-role "));
    try testing.expect(std.mem.indexOf(u8, requests[2], "x-aws-ec2-metadata-token: session\r\n") != null);
    try testing.expect(std.mem.indexOf(u8, requests[3], "Credential=K1/") != null);
    try testing.expect(std.mem.indexOf(u8, requests[8], "Credential=K2/") != null);
    try testing.expect(std.mem.indexOf(u8, requests[8], "x-amz-security-token: t2\r\n") != null);
}

test "credentials from a container, a web identity and a profile" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "token", .data = "web.token\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "credentials", .data = "[work]\naws_access_key_id = KF\naws_secret_access_key = s\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "config", .data = "[profile sso]\nsso_session = x\n" });
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buffer[0..try tmp.dir.realPath(io, &path_buffer)];
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const web = "<R><Credentials><AccessKeyId>KW</AccessKeyId><SecretAccessKey>s</SecretAccessKey><SessionToken>t</SessionToken><Expiration>2100-01-01T00:00:00Z</Expiration></Credentials></R>";
    const Case = struct { script: []const Step, variables: []const [2][]const u8, expected: anyerror![]const u8 };
    const no_files = [2][]const u8{ "HOME", "/nonexistent" };
    const cases = [_]Case{
        .{
            .script = &.{ .{ .answer = answer("200 OK", "", "{\"AccessKeyId\":\"KC\",\"SecretAccessKey\":\"s\"}") }, .{ .answer = head } },
            .variables = &.{ no_files, .{ "AWS_CONTAINER_CREDENTIALS_FULL_URI", "{endpoint}/v1/creds" }, .{ "AWS_CONTAINER_AUTHORIZATION_TOKEN", "secret" } },
            .expected = "Credential=KC/",
        },
        .{
            .script = &.{ .{ .answer = answer("200 OK", "", web) }, .{ .answer = head } },
            .variables = &.{ no_files, .{ "AWS_ENDPOINT_URL_STS", "{endpoint}" }, .{ "AWS_ROLE_ARN", "arn:aws:iam::1:role/r" }, .{ "AWS_WEB_IDENTITY_TOKEN_FILE", "{dir}/token" } },
            .expected = "Credential=KW/",
        },
        .{
            .script = &.{.{ .answer = head }},
            .variables = &.{ .{ "AWS_SHARED_CREDENTIALS_FILE", "{dir}/credentials" }, .{ "AWS_PROFILE", "work" } },
            .expected = "Credential=KF/",
        },
        .{
            .script = &.{},
            .variables = &.{ .{ "AWS_SHARED_CREDENTIALS_FILE", "{dir}/none" }, .{ "AWS_CONFIG_FILE", "{dir}/config" }, .{ "AWS_PROFILE", "sso" } },
            .expected = error.AccessDenied,
        },
        .{
            .script = &.{},
            .variables = &.{ no_files, .{ "AWS_CONTAINER_CREDENTIALS_FULL_URI", "http://192.0.2.1/creds" } },
            .expected = error.AccessDenied,
        },
        .{ .script = &.{}, .variables = &.{ no_files, .{ "AWS_EC2_METADATA_DISABLED", "true" } }, .expected = error.AccessDenied },
    };
    for (cases) |case| {
        const server = try Server.start(case.script);
        defer server.stop();
        var environ: std.process.Environ.Map = .init(testing.allocator);
        defer environ.deinit();
        for (case.variables) |v| {
            const value = try std.mem.replaceOwned(u8, arena, v[1], "{endpoint}", server.endpoint);
            try environ.put(v[0], try std.mem.replaceOwned(u8, arena, value, "{dir}", dir));
        }
        var s3 = try server.connect(.{ .environ = &environ });
        defer s3.deinit();
        const result = s3.storage().open("a");
        if (case.expected) |text| {
            (try result).close();
            const requests = server.requests.items;
            try testing.expect(std.mem.indexOf(u8, requests[requests.len - 1], text) != null);
        } else |err| try testing.expectError(err, result);
    }
}

test "listing skips folder markers and refuses a server that does not sort" {
    const page = struct {
        fn of(comptime truncated: []const u8, comptime keys: []const []const u8) []const u8 {
            comptime var body: []const u8 = "<R><IsTruncated>" ++ truncated ++ "</IsTruncated>";
            inline for (keys) |key| body = body ++ "<Contents><Key>" ++ key ++ "</Key><Size>0</Size><ETag>&#34;e&#34;</ETag></Contents>";
            return answer("200 OK", "", body ++ "</R>");
        }
    };
    const server = try Server.start(&.{
        .{ .answer = page.of("true", &.{"a/"}) },
        .{ .answer = page.of("true", &.{"a/b+c%2B"}) },
        .{ .answer = page.of("false", &.{ "b", "a" }) },
    });
    defer server.stop();
    var s3 = try server.connect(.{});
    defer s3.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const found = try s3.storage().list(arena.allocator(), .{ .limit = 1 });
    try testing.expect(found.truncated);
    try testing.expectEqualStrings("a/b c+", found.entries[0].key);
    try testing.expectEqualStrings("\"e\"", found.entries[0].etag.slice());
    try testing.expect(std.mem.indexOf(u8, server.requests.items[1], "start-after=a%2F ") != null);
    try testing.expectError(error.IoFailed, s3.storage().list(arena.allocator(), .{}));
}
