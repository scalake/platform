//! Finds AWS credentials the way AWS's own tools do.

const std = @import("std");
const types = @import("types");
const http = @import("http.zig");
const sigv4 = @import("sigv4.zig");
const xml = @import("xml.zig");
const Credentials = sigv4.Credentials;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ.Map;
const log = std.log.scoped(.s3);

pub const Source = union(enum) {
    /// Requests are not signed. For public buckets.
    anonymous,
    static: Credentials,
    /// Environment, shared files, web identity, container, instance metadata.
    chain: *const Environ,
};

pub const Error = error{ AccessDenied, IoFailed } || Allocator.Error || Io.Cancelable;

pub const Provider = struct {
    source: Source,
    region: []const u8,
    client: *std.http.Client,
    mutex: Io.Mutex = .init,
    /// Holds `current`
    arena: std.heap.ArenaAllocator,
    current: ?Found = null,

    const Found = struct {
        credentials: Credentials,
        /// Seconds since 1970. Null if they do not expire.
        expires: ?i64 = null,
    };

    /// Renewed this long before they expire.
    const margin = 5 * 60;

    pub fn init(client: *std.http.Client, source: Source, region: []const u8) Provider {
        return .{ .source = source, .region = region, .client = client, .arena = .init(client.allocator) };
    }

    pub fn deinit(self: *Provider) void {
        self.arena.deinit();
    }

    /// Copied into `arena`. Null means anonymous.
    pub fn get(self: *Provider, arena: Allocator) Error!?Credentials {
        const io = self.client.io;
        const environ = switch (self.source) {
            .anonymous => return null,
            .static => |credentials| return credentials,
            .chain => |environ| environ,
        };
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const now = Io.Clock.real.now(io).toSeconds();
        const fresh = if (self.current) |c| c.expires == null or c.expires.? - margin > now else false;
        if (!fresh) {
            var next: std.heap.ArenaAllocator = .init(self.client.allocator);
            errdefer next.deinit();
            if (self.find(next.allocator(), environ)) |found| {
                self.arena.deinit();
                self.arena = next;
                self.current = found;
            } else |err| {
                // The old ones still work for a while if renewing fails
                const usable = if (self.current) |c| c.expires.? > now else false;
                if (!usable or err == error.Canceled) return err;
                next.deinit();
            }
        }
        const found = self.current.?.credentials;
        return .{
            .access_key = try arena.dupe(u8, found.access_key),
            .secret_key = try arena.dupe(u8, found.secret_key),
            .session_token = if (found.session_token) |t| try arena.dupe(u8, t) else null,
        };
    }

    /// Looks the credentials up again. False if that cannot change anything.
    pub fn renew(self: *Provider, rejected_key: []const u8) Io.Cancelable!bool {
        if (self.source != .chain) return false;
        const io = self.client.io;
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        // Another thread may have done it already
        if (self.current) |c| if (std.mem.eql(u8, c.credentials.access_key, rejected_key)) {
            self.current = null;
        };
        return true;
    }

    fn find(self: *Provider, arena: Allocator, environ: *const Environ) Error!Found {
        if (environ.get("AWS_ACCESS_KEY_ID")) |access_key| if (environ.get("AWS_SECRET_ACCESS_KEY")) |secret_key| {
            return copy(arena, access_key, secret_key, environ.get("AWS_SESSION_TOKEN"), null);
        };
        if (try self.fromFiles(arena, environ)) |found| return found;
        if (try self.fromWebIdentity(arena, environ)) |found| return found;
        if (try self.fromContainer(arena, environ)) |found| return found;
        if (try self.fromInstance(arena, environ)) |found| return found;
        log.warn("no AWS credentials found in the environment, shared files, container or instance", .{});
        return error.AccessDenied;
    }

    fn copy(arena: Allocator, access_key: []const u8, secret_key: []const u8, token: ?[]const u8, expires: ?i64) Allocator.Error!Found {
        return .{ .credentials = .{
            .access_key = try arena.dupe(u8, access_key),
            .secret_key = try arena.dupe(u8, secret_key),
            .session_token = if (token) |t| if (t.len > 0) try arena.dupe(u8, t) else null else null,
        }, .expires = expires };
    }

    fn fromFiles(self: *Provider, arena: Allocator, environ: *const Environ) Error!?Found {
        const profile = environ.get("AWS_PROFILE") orelse "default";
        const files = [_]struct { variable: []const u8, name: []const u8, section: []const u8 }{
            .{ .variable = "AWS_SHARED_CREDENTIALS_FILE", .name = "credentials", .section = profile },
            .{
                .variable = "AWS_CONFIG_FILE",
                .name = "config",
                .section = if (std.mem.eql(u8, profile, "default")) profile else try std.fmt.allocPrint(arena, "profile {s}", .{profile}),
            },
        };
        for (files) |file| {
            const path = environ.get(file.variable) orelse blk: {
                const home = environ.get("HOME") orelse continue;
                break :blk try std.fs.path.join(arena, &.{ home, ".aws", file.name });
            };
            const text = try self.readFile(arena, path) orelse continue;
            var access_key: ?[]const u8 = null;
            var secret_key: ?[]const u8 = null;
            var token: ?[]const u8 = null;
            var other: ?[]const u8 = null;
            var lines: Section = .init(text, file.section);
            while (lines.next()) |setting| {
                if (std.mem.eql(u8, setting.name, "aws_access_key_id")) access_key = setting.value;
                if (std.mem.eql(u8, setting.name, "aws_secret_access_key")) secret_key = setting.value;
                if (std.mem.eql(u8, setting.name, "aws_session_token")) token = setting.value;
                for ([_][]const u8{ "role_arn", "sso_session", "sso_start_url", "credential_process" }) |name| {
                    if (std.mem.eql(u8, setting.name, name)) other = name;
                }
            }
            // A role in a profile wins over keys in it, as with AWS's tools
            if (other) |name| {
                log.warn("AWS profile '{s}' uses {s}, which is not supported", .{ profile, name });
                return error.AccessDenied;
            }
            if (access_key != null and secret_key != null) return try copy(arena, access_key.?, secret_key.?, token, null);
        }
        return null;
    }

    fn readFile(self: *Provider, arena: Allocator, path: []const u8) Error!?[]const u8 {
        return Io.Dir.cwd().readFileAlloc(self.client.io, path, arena, .limited(1 << 20)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.FileNotFound, error.NotDir => null,
            else => {
                log.warn("cannot read {s}: {t}", .{ path, err });
                return error.AccessDenied;
            },
        };
    }

    /// Kubernetes service accounts.
    fn fromWebIdentity(self: *Provider, arena: Allocator, environ: *const Environ) Error!?Found {
        const path = environ.get("AWS_WEB_IDENTITY_TOKEN_FILE") orelse return null;
        const role = environ.get("AWS_ROLE_ARN") orelse return null;
        const token = try self.readFile(arena, path) orelse {
            log.warn("AWS_WEB_IDENTITY_TOKEN_FILE names a missing file", .{});
            return error.AccessDenied;
        };
        const suffix = if (std.mem.startsWith(u8, self.region, "cn-")) ".cn" else "";
        const base = environ.get("AWS_ENDPOINT_URL_STS") orelse
            try std.fmt.allocPrint(arena, "https://sts.{s}.amazonaws.com{s}", .{ self.region, suffix });
        const form = try sigv4.encodeQuery(arena, &.{
            .{ .name = "Action", .value = "AssumeRoleWithWebIdentity" },
            .{ .name = "Version", .value = "2011-06-15" },
            .{ .name = "RoleArn", .value = role },
            .{ .name = "RoleSessionName", .value = environ.get("AWS_ROLE_SESSION_NAME") orelse "scalake" },
            .{ .name = "WebIdentityToken", .value = std.mem.trim(u8, token, &std.ascii.whitespace) },
        });
        const response = try self.fetch(arena, .POST, base, "/", &.{
            .{ .name = "content-type", .value = "application/x-www-form-urlencoded" },
        }, form, 10) orelse return error.IoFailed;
        if (response.status != 200) return refused("the token service", response.status);
        const access_key = try xml.text(arena, response.body, "AccessKeyId") orelse return error.IoFailed;
        const secret_key = try xml.text(arena, response.body, "SecretAccessKey") orelse return error.IoFailed;
        const session_token = try xml.text(arena, response.body, "SessionToken");
        const expires = parseTime(try xml.text(arena, response.body, "Expiration") orelse return error.IoFailed);
        return try copy(arena, access_key, secret_key, session_token, expires);
    }

    /// ECS tasks and EKS pod identity.
    fn fromContainer(self: *Provider, arena: Allocator, environ: *const Environ) Error!?Found {
        const url = if (environ.get("AWS_CONTAINER_CREDENTIALS_RELATIVE_URI")) |path|
            try std.mem.concat(arena, u8, &.{ "http://169.254.170.2", path })
        else
            environ.get("AWS_CONTAINER_CREDENTIALS_FULL_URI") orelse return null;
        const uri = std.Uri.parse(url) catch return refused("the container endpoint: bad address", 0);
        const host = if (uri.host) |h| try h.toRawMaybeAlloc(arena) else "";
        const local = [_][]const u8{ "169.254.170.2", "169.254.170.23", "[fd00:ec2::23]", "127.0.0.1", "[::1]", "localhost" };
        const trusted = std.mem.eql(u8, uri.scheme, "https") or for (local) |name| {
            if (std.mem.eql(u8, host, name)) break true;
        } else false;
        // The answer is a secret, and so is the token that goes there
        if (!trusted) return refused("the container endpoint: plain http to another machine", 0);

        const authorization = if (environ.get("AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE")) |path|
            std.mem.trim(u8, try self.readFile(arena, path) orelse return error.AccessDenied, &std.ascii.whitespace)
        else
            environ.get("AWS_CONTAINER_AUTHORIZATION_TOKEN");
        const split = std.mem.indexOfScalarPos(u8, url, uri.scheme.len + 3, '/') orelse url.len;
        const response = try self.fetch(arena, .GET, url[0..split], if (split == url.len) "/" else url[split..], if (authorization) |a|
            &.{.{ .name = "authorization", .value = a }}
        else
            &.{}, "", 5) orelse return error.IoFailed;
        if (response.status != 200) return refused("the container endpoint", response.status);
        return try fromJson(arena, response.body);
    }

    /// EC2 instance metadata, version 2.
    fn fromInstance(self: *Provider, arena: Allocator, environ: *const Environ) Error!?Found {
        if (environ.get("AWS_EC2_METADATA_DISABLED")) |v| if (std.ascii.eqlIgnoreCase(v, "true")) return null;
        const base = std.mem.trimEnd(u8, environ.get("AWS_EC2_METADATA_SERVICE_ENDPOINT") orelse "http://169.254.169.254", "/");
        // Elsewhere than on EC2 nothing answers, so do not wait long
        const session = try self.fetch(arena, .PUT, base, "/latest/api/token", &.{
            .{ .name = "x-aws-ec2-metadata-token-ttl-seconds", .value = "21600" },
        }, "", 1) orelse return null;
        if (session.status != 200) return null;
        const headers: []const sigv4.Pair = &.{.{ .name = "x-aws-ec2-metadata-token", .value = session.body }};
        const path = "/latest/meta-data/iam/security-credentials/";
        const roles = try self.fetch(arena, .GET, base, path, headers, "", 5) orelse return error.IoFailed;
        if (roles.status == 404) return null; // an instance without a role
        if (roles.status != 200) return refused("instance metadata", roles.status);
        const role = std.mem.trim(u8, roles.body, &std.ascii.whitespace);
        for (role) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "+=,.@-_", c) == null) return error.IoFailed;
        const response = try self.fetch(arena, .GET, base, try std.mem.concat(arena, u8, &.{ path, role }), headers, "", 5) orelse return error.IoFailed;
        if (response.status != 200) return refused("instance metadata", response.status);
        return try fromJson(arena, response.body);
    }

    /// Null if nothing answered.
    fn fetch(
        self: *Provider,
        arena: Allocator,
        method: std.http.Method,
        base: []const u8,
        target: []const u8,
        headers: []const sigv4.Pair,
        body: []const u8,
        seconds: i64,
    ) Error!?http.Response {
        for (headers) |header| if (std.mem.indexOfAny(u8, header.value, "\r\n") != null) return error.AccessDenied;
        const start = if (std.mem.indexOf(u8, base, "://")) |i| i + 3 else return error.AccessDenied;
        return http.send(self.client, arena, .{
            .method = method,
            .base = base,
            .host = base[start..],
            .target = target,
            .headers = headers,
            .body = body,
            .timeout = .fromSeconds(seconds),
        }) catch |err| switch (err) {
            error.Failed, error.TimedOut => null,
            else => |e| e,
        };
    }

    fn fromJson(arena: Allocator, body: []const u8) Error!Found {
        const Answer = struct {
            AccessKeyId: []const u8,
            SecretAccessKey: []const u8,
            Token: ?[]const u8 = null,
            Expiration: ?[]const u8 = null,
        };
        const answer = std.json.parseFromSliceLeaky(Answer, arena, body, .{ .ignore_unknown_fields = true }) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return refused("credentials that could not be read", 0);
        };
        const expires = if (answer.Expiration) |e| parseTime(e) else null;
        return copy(arena, answer.AccessKeyId, answer.SecretAccessKey, answer.Token, expires);
    }

    /// An unreadable time counts as already over, so nothing stale is kept.
    fn parseTime(text: []const u8) i64 {
        const micros = types.text.parseInstant(text, .utc) catch return 0;
        return @divFloor(micros, std.time.us_per_s);
    }

    fn refused(what: []const u8, status: u10) error{AccessDenied} {
        log.warn("cannot get AWS credentials from {s} (status {d})", .{ what, status });
        return error.AccessDenied;
    }
};

/// The settings of one section of an INI file.
const Section = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    name: []const u8,
    inside: bool = false,

    fn init(text: []const u8, name: []const u8) Section {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n'), .name = name };
    }

    fn next(self: *Section) ?sigv4.Pair {
        while (self.lines.next()) |raw| {
            // An indented line belongs to a nested setting, such as `s3 =`
            if (raw.len > 0 and (raw[0] == ' ' or raw[0] == '\t')) continue;
            const line = std.mem.trim(u8, raw, &std.ascii.whitespace);
            if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
            if (line[0] == '[') {
                const end = std.mem.indexOfScalar(u8, line, ']') orelse line.len;
                self.inside = std.mem.eql(u8, std.mem.trim(u8, line[1..end], " \t"), self.name);
                continue;
            }
            if (!self.inside) continue;
            const equals = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            return .{
                .name = std.mem.trim(u8, line[0..equals], " \t"),
                .value = std.mem.trim(u8, line[equals + 1 ..], " \t"),
            };
        }
        return null;
    }
};

test "sections of a shared file" {
    const text =
        \\[default]
        \\aws_access_key_id = wrong
        \\ [indented]
        \\[ work ]
        \\# comment
        \\aws_access_key_id=AK=1
        \\s3 =
        \\  aws_access_key_id = nested
        \\[other]
        \\aws_access_key_id = wrong
    ;
    var section: Section = .init(text, "work");
    try std.testing.expectEqualStrings("AK=1", section.next().?.value);
    try std.testing.expectEqualStrings("s3", section.next().?.name);
    try std.testing.expectEqual(null, section.next());
}
