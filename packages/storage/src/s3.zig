const std = @import("std");
const interface = @import("storage.zig");
const http = @import("http.zig");
const sigv4 = @import("sigv4.zig");
const xml = @import("xml.zig");
const credentials = @import("credentials.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ETag = interface.ETag;
const Error = interface.Error;
const Pair = sigv4.Pair;
const Range = interface.Range;
const log = std.log.scoped(.s3);

/// A bucket on S3, or on a server that speaks its protocol.
pub const S3 = struct {
    gpa: Allocator,
    io: Io,
    client: *std.http.Client,
    provider: credentials.Provider,
    options: Options,
    base: []const u8,
    host: []const u8,
    /// Comes before every key: the bucket where it is not in the host name
    path: []const u8,
    /// Holds the three above
    arena: std.heap.ArenaAllocator,

    pub const Options = struct {
        bucket: []const u8,
        region: []const u8,
        credentials: credentials.Source,
        /// `http://localhost:9000`, for other servers than AWS
        endpoint: ?[]const u8 = null,
        /// Requests one call may have under way
        concurrency: usize = 16,
        /// How much one request reads or writes. S3 takes no parts below 5 MiB.
        part_size: usize = 8 << 20,
        /// Ranges this close are read in one request
        max_gap: u64 = 512 << 10,
        attempts: usize = 8,
        /// The first pause before trying again. It doubles, up to 20 seconds.
        backoff: Io.Duration = .fromMilliseconds(100),
        /// How long a request may take, on top of a second for every 256 KiB
        timeout: Io.Duration = .fromSeconds(20),
    };

    pub fn init(gpa: Allocator, io: Io, options: Options) (error{InvalidOptions} || Allocator.Error)!S3 {
        for (options.region) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.InvalidOptions;
        if (options.region.len == 0 or options.bucket.len < 3 or options.bucket.len > 63) return error.InvalidOptions;
        for (options.bucket) |c| switch (c) {
            'a'...'z', '0'...'9', '-', '.' => {},
            else => return error.InvalidOptions,
        };
        if (options.concurrency == 0 or options.attempts == 0 or options.part_size == 0) return error.InvalidOptions;

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena_state.deinit();
        const arena = arena_state.allocator();
        // The certificate does not cover bucket names with dots
        const in_path = options.endpoint != null or std.mem.indexOfScalar(u8, options.bucket, '.') != null;
        const base = if (options.endpoint) |endpoint|
            try arena.dupe(u8, std.mem.trimEnd(u8, endpoint, "/"))
        else
            try std.fmt.allocPrint(arena, "https://{s}{s}s3.{s}.amazonaws.com{s}", .{
                if (in_path) "" else options.bucket,
                if (in_path) "" else ".",
                options.region,
                if (std.mem.startsWith(u8, options.region, "cn-")) ".cn" else "",
            });
        const host = for ([_][]const u8{ "https://", "http://" }) |scheme| {
            if (std.mem.startsWith(u8, base, scheme)) break base[scheme.len..];
        } else return error.InvalidOptions;
        if (host.len == 0 or std.mem.indexOfAny(u8, host, "/?#@ \r\n") != null) return error.InvalidOptions;
        const path = if (in_path) try std.fmt.allocPrint(arena, "/{s}/", .{options.bucket}) else "/";

        const client = try gpa.create(std.http.Client);
        client.* = .{ .allocator = gpa, .io = io };
        client.connection_pool.free_size = @max(32, options.concurrency * 2);
        return .{
            .gpa = gpa,
            .io = io,
            .client = client,
            .provider = .init(client, options.credentials, options.region),
            .options = options,
            .base = base,
            .host = host,
            .path = path,
            .arena = arena_state,
        };
    }

    pub fn deinit(self: *S3) void {
        self.provider.deinit();
        self.client.deinit();
        self.gpa.destroy(self.client);
        self.arena.deinit();
    }

    /// The S3 must not move from here on.
    pub fn storage(self: *S3) interface.Storage {
        return .{ .context = self, .vtable = &.{ .open = open, .put = put, .list = list, .delete = delete } };
    }

    // One operation, repeated until it has an answer

    const Operation = struct {
        method: std.http.Method,
        key: []const u8 = "",
        query: []const Pair = &.{},
        headers: []const Pair = &.{},
        body: []const u8 = "",
        into: ?[]u8 = null,
        /// Another request on the same key got in the way: try again.
        retry_conflict: bool = false,
    };

    const Reply = struct {
        response: http.Response,
        /// The error code of S3, empty for success
        code: []const u8,
        /// An earlier attempt may have been carried out although no answer came.
        uncertain: bool,

        fn ok(reply: Reply) bool {
            return reply.code.len == 0 and reply.response.status / 100 == 2;
        }
    };

    /// Any answer that trying again would not change. When there is none, fails
    /// with `IoFailed`, or with `OutcomeUnknown` if the operation may have happened.
    fn call(self: *S3, arena: Allocator, operation: Operation) Error!Reply {
        var uncertain = false;
        var renewed = false;
        var attempt: usize = 0;
        while (true) {
            const signer = self.provider.get(arena) catch |err| switch (err) {
                error.IoFailed => null,
                else => |e| return e,
            };
            if (signer != null or self.provider.source == .anonymous) {
                const outcome = try self.once(arena, operation, signer);
                if (outcome) |response| {
                    const code = try errorCode(arena, response);
                    if (!transient(response, code) and !(operation.retry_conflict and response.status == 409)) {
                        const rejected = response.status == 403 or response.status == 400 or response.status == 401;
                        if (rejected and !renewed and signer != null and try self.provider.renew(signer.?.access_key)) {
                            renewed = true;
                            continue;
                        }
                        return .{ .response = response, .code = code, .uncertain = uncertain };
                    }
                    // Busy servers and conflicts turn the request away. After
                    // other failures it may have been carried out.
                    if (response.status != 503 and response.status != 429 and response.status != 409) uncertain = true;
                } else uncertain = true;
            }
            attempt += 1;
            if (attempt >= self.options.attempts) {
                log.warn("{t} {s}{s} failed {d} times", .{ operation.method, self.path, operation.key, attempt });
                return if (uncertain) error.OutcomeUnknown else error.IoFailed;
            }
            try self.pause(attempt);
        }
    }

    /// Null when no complete answer came back.
    fn once(self: *S3, arena: Allocator, operation: Operation, signer: ?sigv4.Credentials) Error!?http.Response {
        const signed = try sigv4.sign(arena, .{
            .method = @tagName(operation.method),
            .host = self.host,
            .path = try std.mem.concat(arena, u8, &.{ self.path, operation.key }),
            .query = operation.query,
            .headers = operation.headers,
            .body = operation.body,
            .region = self.options.region,
            .time = Io.Clock.real.now(self.io).toSeconds(),
        }, signer);
        const size = operation.body.len + if (operation.into) |b| b.len else 0;
        return http.send(self.client, arena, .{
            .method = operation.method,
            .base = self.base,
            .host = self.host,
            .target = signed.target,
            .headers = signed.headers,
            .authorization = signed.authorization,
            .body = operation.body,
            .into = operation.into,
            .timeout = .fromNanoseconds(self.options.timeout.nanoseconds + size * (std.time.ns_per_s / (256 << 10))),
        }) catch |err| switch (err) {
            error.Failed, error.TimedOut => null,
            else => |e| e,
        };
    }

    /// A random time, so that clients that failed together do not return together.
    fn pause(self: *S3, attempt: usize) Io.Cancelable!void {
        const longest: u64 = 20 * std.time.ns_per_s;
        const limit = @min(longest, @as(u64, @intCast(self.options.backoff.nanoseconds)) << @intCast(@min(attempt - 1, 16)));
        var bytes: [8]u8 = undefined;
        self.io.random(&bytes);
        const wait = std.mem.readInt(u64, &bytes, .little) % (limit + 1);
        try self.io.sleep(.fromNanoseconds(wait), .awake);
    }

    fn errorCode(arena: Allocator, response: http.Response) Allocator.Error![]const u8 {
        // Completing an upload can fail with status 200
        const failed = response.status / 100 != 2;
        if (!failed and std.mem.indexOf(u8, response.body[0..@min(response.body.len, 200)], "<Error>") == null) return "";
        return try xml.text(arena, response.body, "Code") orelse "unnamed";
    }

    fn transient(response: http.Response, code: []const u8) bool {
        switch (response.status) {
            429, 500, 502, 503, 504 => return true,
            else => {},
        }
        for ([_][]const u8{ "RequestTimeout", "SlowDown", "InternalError", "ServiceUnavailable" }) |name| {
            if (std.mem.eql(u8, code, name)) return true;
        }
        return false;
    }

    fn failure(self: *S3, operation: []const u8, key: []const u8, reply: Reply) Error {
        const err: Error = switch (reply.response.status) {
            404 => error.NotFound,
            401, 403 => error.AccessDenied,
            412 => error.PreconditionFailed,
            507 => error.NoSpace,
            else => error.IoFailed,
        };
        // A missing bucket or a wrong region would be hard to guess from the name
        if (err == error.AccessDenied or err == error.IoFailed or std.mem.eql(u8, reply.code, "NoSuchBucket")) {
            log.warn("{s} {s}{s}: status {d} {s}", .{ operation, self.path, key, reply.response.status, reply.code });
        }
        return err;
    }

    // Reading

    const Opened = struct {
        s3: *S3,
        key: []const u8,
        etag: []const u8,

        fn close(context: *anyopaque) void {
            const self: *Opened = @ptrCast(@alignCast(context));
            const gpa = self.s3.gpa;
            gpa.free(self.key);
            gpa.free(self.etag);
            gpa.destroy(self);
        }
    };

    fn open(context: *anyopaque, key: []const u8) Error!interface.Object {
        const self: *S3 = @ptrCast(@alignCast(context));
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const reply = self.call(arena.allocator(), .{ .method = .HEAD, .key = key }) catch |err| return harmless(err);
        if (!reply.ok()) return self.failure("open", key, reply);
        const etag = ETag.init(reply.response.etag orelse return error.IoFailed) orelse return error.IoFailed;
        const opened = try self.gpa.create(Opened);
        errdefer self.gpa.destroy(opened);
        const key_copy = try self.gpa.dupe(u8, key);
        errdefer self.gpa.free(key_copy);
        opened.* = .{ .s3 = self, .key = key_copy, .etag = try self.gpa.dupe(u8, etag.slice()) };
        return .{
            .context = opened,
            .vtable = &.{ .read = read, .close = Opened.close },
            .size = reply.response.content_length orelse return error.IoFailed,
            .etag = etag,
        };
    }

    /// Reading again does no harm, so an unknown outcome is a plain failure.
    fn harmless(err: Error) Error {
        return if (err == error.OutcomeUnknown) error.IoFailed else err;
    }

    /// One request: bytes `[offset, offset + len)`, for one or more ranges.
    const Fetch = struct { offset: u64, len: u64, ranges: []const Range };

    fn read(context: *anyopaque, ranges: []const Range) Error!void {
        const opened: *Opened = @ptrCast(@alignCast(context));
        const self = opened.s3;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const fetches = try plan(arena.allocator(), ranges, self.options.part_size, self.options.max_gap);
        try self.parallel(fetches.len, ReadWork{ .opened = opened, .fetches = fetches });
    }

    const ReadWork = struct {
        opened: *Opened,
        fetches: []const Fetch,

        fn run(work: ReadWork, i: usize) Error!void {
            const self = work.opened.s3;
            const fetch = work.fetches[i];
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const direct = fetch.ranges.len == 1;
            const buffer = if (direct) fetch.ranges[0].buffer else try arena.alloc(u8, @intCast(fetch.len));
            const reply = self.call(arena, .{
                .method = .GET,
                .key = work.opened.key,
                .headers = &.{
                    .{ .name = "if-match", .value = work.opened.etag },
                    .{ .name = "range", .value = try std.fmt.allocPrint(arena, "bytes={d}-{d}", .{ fetch.offset, fetch.offset + fetch.len - 1 }) },
                },
                .into = buffer,
            }) catch |err| return harmless(err);
            switch (reply.response.status) {
                206 => {},
                // Gone, replaced, or shorter than it was
                404, 412, 416 => return error.ObjectChanged,
                else => return self.failure("read", work.opened.key, reply),
            }
            if (direct) return;
            for (fetch.ranges) |range| @memcpy(range.buffer, buffer[@intCast(range.offset - fetch.offset)..][0..range.buffer.len]);
        }
    };

    /// Joins ranges that are close and splits those that are long.
    fn plan(arena: Allocator, ranges: []const Range, part_size: usize, max_gap: u64) Allocator.Error![]const Fetch {
        var pieces: std.ArrayList(Range) = .empty;
        for (ranges) |range| {
            var done: usize = 0;
            while (done < range.buffer.len) {
                const n = @min(part_size, range.buffer.len - done);
                try pieces.append(arena, .{ .offset = range.offset + done, .buffer = range.buffer[done..][0..n] });
                done += n;
            }
        }
        std.mem.sortUnstable(Range, pieces.items, {}, struct {
            fn lessThan(_: void, a: Range, b: Range) bool {
                return a.offset < b.offset;
            }
        }.lessThan);
        var fetches: std.ArrayList(Fetch) = .empty;
        var first: usize = 0;
        while (first < pieces.items.len) {
            const start = pieces.items[first].offset;
            var end = start + pieces.items[first].buffer.len;
            var next = first + 1;
            while (next < pieces.items.len) : (next += 1) {
                const piece = pieces.items[next];
                const joined = @max(end, piece.offset + piece.buffer.len);
                if (piece.offset > end + max_gap or joined - start > part_size) break;
                end = joined;
            }
            try fetches.append(arena, .{ .offset = start, .len = end - start, .ranges = pieces.items[first..next] });
            first = next;
        }
        return fetches.items;
    }

    /// Runs `work.run(0..count)` several at a time. After a failure no more are
    /// started, and it returns when all have ended.
    fn parallel(self: *S3, count: usize, work: anytype) Error!void {
        const State = struct {
            work: @TypeOf(work),
            count: usize,
            io: Io,
            next: std.atomic.Value(usize) = .init(0),
            mutex: Io.Mutex = .init,
            failure: ?Error = null,

            fn run(state: *@This()) void {
                while (true) {
                    const i = state.next.fetchAdd(1, .monotonic);
                    if (i >= state.count) return;
                    state.work.run(i) catch |err| {
                        state.next.store(state.count, .monotonic);
                        state.mutex.lockUncancelable(state.io);
                        defer state.mutex.unlock(state.io);
                        if (state.failure == null) state.failure = err;
                        return;
                    };
                }
            }
        };
        var state: State = .{ .work = work, .count = count, .io = self.io };
        var group: Io.Group = .init;
        for (1..@max(1, @min(count, self.options.concurrency))) |_| {
            group.concurrent(self.io, State.run, .{&state}) catch break;
        }
        state.run();
        group.await(self.io) catch |err| {
            group.cancel(self.io);
            return err;
        };
        if (state.failure) |err| return err;
    }

    // Writing

    const id_header = "x-amz-meta-scalake-put";

    fn put(context: *anyopaque, key: []const u8, bytes: []const u8, condition: interface.Condition) Error!ETag {
        const self: *S3 = @ptrCast(@alignCast(context));
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // If an answer gets lost, this tells later whose object it is
        var random: [16]u8 = undefined;
        self.io.random(&random);
        const id = try std.fmt.allocPrint(arena, "{x}", .{&random});
        const conditions: []const Pair = switch (condition) {
            .always => &.{},
            .if_absent => &.{.{ .name = "if-none-match", .value = "*" }},
            .if_match => |etag| try arena.dupe(Pair, &.{.{ .name = "if-match", .value = try arena.dupe(u8, etag.slice()) }}),
        };
        if (bytes.len > self.options.part_size) {
            // S3 wants a new upload when another writer got in the way of the last step
            for (0..3) |_| {
                if (try self.upload(arena, key, bytes, conditions, id)) |etag| return etag;
            }
            return error.PreconditionFailed;
        }
        const headers = try std.mem.concat(arena, Pair, &.{ conditions, &.{.{ .name = id_header, .value = id }} });
        const reply = self.call(arena, .{
            .method = .PUT,
            .key = key,
            .headers = headers,
            .body = bytes,
            .retry_conflict = true,
        }) catch |err| return self.recover(arena, key, id, err);
        if (reply.ok()) return ETag.init(reply.response.etag orelse return error.IoFailed) orelse error.IoFailed;
        return self.putFailure(arena, key, id, condition != .always, reply);
    }

    fn putFailure(self: *S3, arena: Allocator, key: []const u8, id: []const u8, conditional: bool, reply: Reply) Error!ETag {
        const missed = reply.response.status == 412 or (conditional and std.mem.eql(u8, reply.code, "NoSuchKey"));
        if (reply.uncertain) return self.recover(arena, key, id, error.OutcomeUnknown);
        return if (missed) error.PreconditionFailed else self.failure("put", key, reply);
    }

    /// After a lost answer, looks whether the object is the one we sent. If it is
    /// not, ours may have been there and be replaced already.
    fn recover(self: *S3, arena: Allocator, key: []const u8, id: []const u8, err: Error) Error!ETag {
        if (err != error.OutcomeUnknown) return err;
        const reply = self.call(arena, .{ .method = .HEAD, .key = key }) catch return error.OutcomeUnknown;
        const found = reply.response.put_id orelse return error.OutcomeUnknown;
        if (!reply.ok() or !std.mem.eql(u8, found, id)) return error.OutcomeUnknown;
        return ETag.init(reply.response.etag orelse return error.OutcomeUnknown) orelse error.OutcomeUnknown;
    }

    /// Sends the object in parts. Null if it has to start over.
    fn upload(self: *S3, arena: Allocator, key: []const u8, bytes: []const u8, conditions: []const Pair, id: []const u8) Error!?ETag {
        const created = self.call(arena, .{
            .method = .POST,
            .key = key,
            .query = &.{.{ .name = "uploads", .value = "" }},
            .headers = &.{.{ .name = id_header, .value = id }},
        }) catch |err| return harmless(err);
        if (!created.ok()) return self.failure("put", key, created);
        const upload_id = try xml.text(arena, created.response.body, "UploadId") orelse return error.IoFailed;
        return self.sendParts(arena, key, bytes, conditions, id, upload_id) catch |err| {
            // Parts of an upload that never ends cost money
            _ = self.call(arena, .{
                .method = .DELETE,
                .key = key,
                .query = &.{.{ .name = "uploadId", .value = upload_id }},
            }) catch {};
            return err;
        };
    }

    const PartWork = struct {
        s3: *S3,
        key: []const u8,
        bytes: []const u8,
        part_size: usize,
        upload_id: []const u8,
        etags: []ETag,

        fn run(work: PartWork, i: usize) Error!void {
            var arena: std.heap.ArenaAllocator = .init(work.s3.gpa);
            defer arena.deinit();
            const start = i * work.part_size;
            const reply = work.s3.call(arena.allocator(), .{
                .method = .PUT,
                .key = work.key,
                .query = &.{
                    .{ .name = "partNumber", .value = try std.fmt.allocPrint(arena.allocator(), "{d}", .{i + 1}) },
                    .{ .name = "uploadId", .value = work.upload_id },
                },
                .body = work.bytes[start..@min(start + work.part_size, work.bytes.len)],
            }) catch |err| return harmless(err);
            if (!reply.ok()) return work.s3.failure("put", work.key, reply);
            work.etags[i] = ETag.init(reply.response.etag orelse return error.IoFailed) orelse return error.IoFailed;
        }
    };

    fn sendParts(self: *S3, arena: Allocator, key: []const u8, bytes: []const u8, conditions: []const Pair, id: []const u8, upload_id: []const u8) Error!?ETag {
        // S3 allows 10,000 parts
        const part_size = @max(self.options.part_size, std.math.divCeil(usize, bytes.len, 10_000) catch unreachable);
        const etags = try arena.alloc(ETag, std.math.divCeil(usize, bytes.len, part_size) catch unreachable);
        try self.parallel(etags.len, PartWork{
            .s3 = self,
            .key = key,
            .bytes = bytes,
            .part_size = part_size,
            .upload_id = upload_id,
            .etags = etags,
        });
        var body: std.ArrayList(u8) = .empty;
        try body.appendSlice(arena, "<CompleteMultipartUpload>");
        for (etags, 1..) |*etag, number| {
            const text = std.mem.trim(u8, etag.slice(), "\"");
            if (std.mem.indexOfAny(u8, text, "<>&") != null) return error.IoFailed;
            try body.print(arena, "<Part><PartNumber>{d}</PartNumber><ETag>\"{s}\"</ETag></Part>", .{ number, text });
        }
        try body.appendSlice(arena, "</CompleteMultipartUpload>");
        const reply = self.call(arena, .{
            .method = .POST,
            .key = key,
            .query = &.{.{ .name = "uploadId", .value = upload_id }},
            .headers = conditions,
            .body = body.items,
        }) catch |err| return try self.recover(arena, key, id, err);
        if (reply.ok()) {
            const etag = try xml.text(arena, reply.response.body, "ETag") orelse return error.IoFailed;
            return ETag.init(etag) orelse error.IoFailed;
        }
        if (reply.response.status == 409 and !reply.uncertain) {
            _ = self.call(arena, .{
                .method = .DELETE,
                .key = key,
                .query = &.{.{ .name = "uploadId", .value = upload_id }},
            }) catch {};
            return null;
        }
        return try self.putFailure(arena, key, id, conditions.len > 0, reply);
    }

    fn delete(context: *anyopaque, key: []const u8) Error!void {
        const self: *S3 = @ptrCast(@alignCast(context));
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const reply = try self.call(arena.allocator(), .{ .method = .DELETE, .key = key });
        if (!reply.ok() and !std.mem.eql(u8, reply.code, "NoSuchKey")) return self.failure("delete", key, reply);
    }

    fn list(context: *anyopaque, arena: Allocator, options: interface.ListOptions) Error!interface.Page {
        const self: *S3 = @ptrCast(@alignCast(context));
        var found: std.ArrayList(interface.Entry) = .empty;
        var after = options.after;
        while (true) {
            const wanted = @min(1000, options.limit - found.items.len);
            const reply = self.call(arena, .{
                .method = .GET,
                .query = &.{
                    .{ .name = "list-type", .value = "2" },
                    .{ .name = "encoding-type", .value = "url" },
                    .{ .name = "max-keys", .value = try std.fmt.allocPrint(arena, "{d}", .{wanted}) },
                    .{ .name = "prefix", .value = options.prefix },
                    .{ .name = "start-after", .value = after orelse "" },
                },
            }) catch |err| return harmless(err);
            if (!reply.ok()) return self.failure("list", options.prefix, reply);
            const body = reply.response.body;
            const more = std.mem.eql(u8, try xml.text(arena, body, "IsTruncated") orelse return error.IoFailed, "true");

            var contents = xml.elements(body, "Contents");
            var any = false;
            while (contents.next()) |item| {
                any = true;
                const key = try decodeKey(arena, try xml.text(arena, item, "Key") orelse return error.IoFailed);
                // Pages rely on the order, which some servers do not keep
                if (after) |previous| if (!std.mem.lessThan(u8, previous, key)) {
                    log.warn("{s} lists keys out of order", .{self.host});
                    return error.IoFailed;
                };
                after = key;
                const size_text = try xml.text(arena, item, "Size") orelse return error.IoFailed;
                const size = std.fmt.parseInt(u64, size_text, 10) catch return error.IoFailed;
                // Consoles make empty objects like this to show a folder
                if (size == 0 and std.mem.endsWith(u8, key, "/")) continue;
                try interface.validateKey(key);
                const etag = try xml.text(arena, item, "ETag") orelse return error.IoFailed;
                try found.append(arena, .{ .key = key, .size = size, .etag = ETag.init(etag) orelse return error.IoFailed });
            }
            if (!more) return .{ .entries = found.items, .truncated = false };
            if (found.items.len == options.limit) return .{ .entries = found.items, .truncated = true };
            if (!any) return error.IoFailed; // more, but nothing to go on from
        }
    }

    fn decodeKey(arena: Allocator, encoded: []const u8) Error![]const u8 {
        const spaced = try arena.dupe(u8, encoded);
        std.mem.replaceScalar(u8, spaced, '+', ' ');
        return std.Uri.percentDecodeInPlace(spaced);
    }
};

test "close ranges join and long ones split" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buffer: [1000]u8 = undefined;
    const fetches = try S3.plan(arena, &.{
        .{ .offset = 500, .buffer = buffer[0..250] }, // 100, 100, 50
        .{ .offset = 20, .buffer = buffer[0..10] },
        .{ .offset = 0, .buffer = buffer[0..10] },
        .{ .offset = 5, .buffer = buffer[0..50] },
        .{ .offset = 70, .buffer = buffer[0..0] },
        .{ .offset = 66, .buffer = buffer[0..10] }, // 11 after 55
    }, 100, 10);
    const expected = [_][3]u64{ .{ 0, 55, 3 }, .{ 66, 10, 1 }, .{ 500, 100, 1 }, .{ 600, 100, 1 }, .{ 700, 50, 1 } };
    try std.testing.expectEqual(expected.len, fetches.len);
    for (expected, fetches) |e, f| try std.testing.expectEqual(e, [3]u64{ f.offset, f.len, f.ranges.len });
}
