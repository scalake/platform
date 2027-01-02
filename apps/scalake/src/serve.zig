//! `scalake serve`: answers SQL on localhost.

const std = @import("std");
const authdog = @import("authdog");
const config_file = @import("config.zig");
const identity_mod = @import("identity.zig");
const plan = @import("plan");
const sql_text = @import("sql");
const storage = @import("storage");
const types = @import("types");
const dml = @import("dml.zig");
const postgres = @import("postgres.zig");
const Files = @import("files").Files;
const Settings = @import("caching.zig").Settings;
const Session = @import("session.zig").Session;
const Exit = @import("cli.zig").Exit;
const Engine = @import("scaup.zig").Choice;
const Io = std.Io;
const Writer = Io.Writer;

/// The last one is left out if no page may read the answer
const answer_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json" },
    .{ .name = "vary", .value = "origin" },
    .{ .name = "access-control-allow-headers", .value = "content-type, authorization" },
    .{ .name = "access-control-allow-methods", .value = "GET, POST, OPTIONS" },
    .{ .name = "access-control-allow-origin", .value = "*" },
};

pub const usage =
    \\Usage: scalake serve [options]
    \\
    \\Answers SQL on localhost. Shared binds wait for Authdog.
    \\
    \\Options:
    \\  --bind ADDRESS   Address to listen on. Otherwise 127.0.0.1
    \\  --port PORT      Port to listen on. Otherwise 8080
    \\  --pg-port PORT   PostgreSQL wire port. Also spoken on --port
    \\  --config FILE    Read bind, data directory, memory and storage keys
    \\  -h, --help       Print this text
    \\
    \\What is read from S3 stays in memory, as SCALAKE_CACHE_MEMORY says, and in
    \\the folder SCALAKE_CACHE_DIR up to SCALAKE_CACHE_SIZE. See scalake sql --help
    \\
    \\Without Authdog only pages from this computer may ask. SCALAKE_ORIGINS names
    \\others, with commas, such as https://console.example.com
    \\
;

pub fn run(init: std.process.Init, args: []const []const u8, stdout: *Writer, stderr: *Writer) Writer.Error!Exit {
    var bind: []const u8 = "127.0.0.1";
    var port: u16 = 8080;
    var pg_port: ?u16 = null;
    var config_path: ?[]const u8 = null;
    var bind_set = false;
    var port_set = false;
    var pg_port_set = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try stdout.writeAll(usage);
            return .ok;
        }
        if (std.mem.eql(u8, arg, "--bind")) {
            i += 1;
            if (i == args.len) return refuse(stderr, "--bind needs an address");
            bind = args[i];
            bind_set = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--port")) {
            i += 1;
            if (i == args.len) return refuse(stderr, "--port needs a number");
            port = std.fmt.parseInt(u16, args[i], 10) catch return refuse(stderr, "--port is not a number");
            port_set = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--pg-port")) {
            i += 1;
            if (i == args.len) return refuse(stderr, "--pg-port needs a number");
            pg_port = std.fmt.parseInt(u16, args[i], 10) catch return refuse(stderr, "--pg-port is not a number");
            pg_port_set = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "--config")) {
            i += 1;
            if (i == args.len) return refuse(stderr, "--config needs a file");
            config_path = args[i];
            continue;
        }
        try stderr.print("scalake serve: unexpected argument '{s}'\n", .{arg});
        return .usage;
    }
    if (config_path) |path| {
        const loaded = config_file.load(init.gpa, init.io, path) catch {
            try stderr.print("scalake serve: cannot read config '{s}'\n", .{path});
            return .failure;
        };
        if (!bind_set) if (loaded.bind) |value| {
            bind = value;
        };
        if (!port_set) if (loaded.port) |value| {
            port = value;
        };
        if (!pg_port_set) if (loaded.pg_port) |value| {
            pg_port = value;
        };
        if (loaded.data_dir) |value| init.environ_map.put("SCALAKE_WAREHOUSE", value) catch return refuse(stderr, "out of memory");
        if (loaded.aws_access_key_id) |value| init.environ_map.put("AWS_ACCESS_KEY_ID", value) catch return refuse(stderr, "out of memory");
        if (loaded.aws_secret_access_key) |value| init.environ_map.put("AWS_SECRET_ACCESS_KEY", value) catch return refuse(stderr, "out of memory");
        if (loaded.aws_region) |value| init.environ_map.put("AWS_REGION", value) catch return refuse(stderr, "out of memory");
        if (loaded.memory_limit) |value| {
            if (sizeOf(value) == null) {
                try stderr.writeAll("scalake serve: memory_limit is not a size such as 16GB\n");
                return .usage;
            }
            init.environ_map.put("SCALAKE_MEMORY_LIMIT", value) catch return refuse(stderr, "out of memory");
        }
    }
    if (!isLocal(bind) and init.environ_map.get("SCALAKE_DOCKER") == null and init.environ_map.get("AUTHDOG_URL") == null) {
        try stderr.writeAll("scalake serve: binding off localhost needs Authdog\n");
        return .failure;
    }
    if (init.environ_map.get("SCALAKE_USER_COUNT")) |count| {
        const n = std.fmt.parseInt(u32, count, 10) catch 1;
        if (n > 1 and init.environ_map.get("AUTHDOG_URL") == null) {
            try stderr.writeAll("scalake serve: a second user needs Authdog\n");
            return .failure;
        }
    }

    var address = Io.net.IpAddress.parse(bind, port) catch {
        try stderr.print("scalake serve: cannot read {s}:{d}\n", .{ bind, port });
        return .usage;
    };
    var listener = address.listen(init.io, .{}) catch {
        try stderr.print("scalake serve: cannot listen on {s}:{d}\n", .{ bind, port });
        return .failure;
    };
    defer listener.deinit(init.io);

    var pg_listener: ?Io.net.Server = null;
    if (pg_port) |p| {
        var pg_address = Io.net.IpAddress.parse(bind, p) catch {
            try stderr.print("scalake serve: cannot read {s}:{d}\n", .{ bind, p });
            return .usage;
        };
        pg_listener = pg_address.listen(init.io, .{}) catch {
            try stderr.print("scalake serve: cannot listen on {s}:{d}\n", .{ bind, p });
            return .failure;
        };
    }
    defer if (pg_listener) |*l| l.deinit(init.io);
    if (init.environ_map.get("SCALAKE_ENGINE")) |value| if (value.len > 0 and std.meta.stringToEnum(Engine, value) == null) {
        return refuse(stderr, "SCALAKE_ENGINE can be scalake, auto or scaupdb");
    };
    var keep: Settings = .{};
    if (keep.read(init.environ_map)) |name| {
        try stderr.print("scalake serve: {s} is not a size such as 16GB, or 0\n", .{name});
        return .usage;
    }
    var memory_limit: ?u64 = null;
    if (init.environ_map.get("SCALAKE_MEMORY_LIMIT")) |value| if (value.len > 0) {
        memory_limit = sizeOf(value) orelse return refuse(stderr, "SCALAKE_MEMORY_LIMIT is not a size such as 16GB");
    };
    var cache = keep.open(init.gpa, init.io, memory_limit) catch {
        return refuse(stderr, "the cache cannot use the folder SCALAKE_CACHE_DIR");
    };
    defer cache.deinit();
    const identity = identity_mod.load(init.gpa, init.io, init.environ_map) catch {
        try stderr.writeAll("scalake serve: cannot keep the local identity\n");
        return .failure;
    };
    var authdog_client: ?authdog.AuthdogClient = null;
    defer if (authdog_client) |*client| client.deinit();
    if (init.environ_map.get("AUTHDOG_URL")) |url| {
        authdog_client = authdog.AuthdogClient.init(init.gpa, .{ .base_url = url, .io = init.io }) catch {
            try stderr.writeAll("scalake serve: cannot start the Authdog client\n");
            return .failure;
        };
    }
    if (pg_listener) |*l| {
        try stdout.print("scalake serve on http://{s}:{d} and postgres://{s}:{d} as {s}\n", .{ bind, listener.socket.address.getPort(), bind, l.socket.address.getPort(), identity.user });
    } else {
        try stdout.print("scalake serve on http://{s}:{d} as {s}\n", .{ bind, listener.socket.address.getPort(), identity.user });
    }
    try stdout.flush();

    var state: ServerState = .{
        .init = init,
        .cache = &cache,
        .memory_limit = memory_limit,
        .identity = identity,
        .authdog_client = if (authdog_client) |*client| client else null,
        .is_local = isLocal(bind),
        .engine = std.meta.stringToEnum(Engine, init.environ_map.get("SCALAKE_ENGINE") orelse "") orelse .scalake,
    };

    var pg_thread: ?std.Thread = null;
    if (pg_listener) |*l| {
        pg_thread = std.Thread.spawn(.{ .stack_size = 512 << 10 }, acceptLoop, .{ &state, l, true }) catch {
            try stderr.writeAll("scalake serve: cannot start the PostgreSQL listener thread\n");
            return .failure;
        };
    }
    defer {
        if (pg_listener) |*l| {
            l.deinit(init.io);
            pg_listener = null;
        }
        if (pg_thread) |t| t.join();
        for (0..max_connections) |_| state.slots.waitUncancelable(init.io);
    }

    acceptLoop(&state, &listener, false);
    return .failure;
}

const max_connections: usize = 64;

const ServerState = struct {
    init: std.process.Init,
    cache: *storage.Cache,
    memory_limit: ?u64,
    identity: identity_mod.Identity,
    authdog_client: ?*authdog.AuthdogClient,
    is_local: bool,
    engine: Engine,
    engine_mutex: Io.Mutex = .init,
    auth_mutex: Io.Mutex = .init,
    slots: Io.Semaphore = .{ .permits = max_connections },

    fn authorizeToken(ctx: *anyopaque, token: []const u8) bool {
        const self: *ServerState = @ptrCast(@alignCast(ctx));
        if (self.authdog_client) |client| {
            self.auth_mutex.lockUncancelable(self.init.io);
            defer self.auth_mutex.unlock(self.init.io);
            const info = client.getUserInfo(token) catch return false;
            info.deinit();
            return true;
        }
        return identity_mod.validToken(self.identity, token);
    }

    fn pgBackend(self: *ServerState) postgres.Backend {
        return .{
            .gpa = self.init.gpa,
            .io = self.init.io,
            .environ = self.init.environ_map,
            .cache = self.cache,
            .memory_limit = self.memory_limit,
            .engine = self.engine,
            .mutex = &self.engine_mutex,
            .auth_ctx = self,
            .authorize = authorizeToken,
        };
    }
};

fn acceptLoop(state: *ServerState, server: *Io.net.Server, pg_only: bool) void {
    while (true) {
        const stream = server.accept(state.init.io) catch return;
        state.slots.waitUncancelable(state.init.io);
        if (std.Thread.spawn(.{ .stack_size = 1 << 20 }, connectionWorker, .{ state, stream, pg_only })) |worker| {
            worker.detach();
        } else |_| {
            connectionWorker(state, stream, pg_only);
        }
    }
}

fn connectionWorker(state: *ServerState, stream: Io.net.Stream, pg_only: bool) void {
    defer state.slots.post(state.init.io);
    defer stream.close(state.init.io);
    handle(state, stream, pg_only) catch {};
}

fn handle(state: *ServerState, stream: Io.net.Stream, pg_only: bool) !void {
    const init = state.init;
    var in_buffer: [16 << 10]u8 = undefined;
    var out_buffer: [16 << 10]u8 = undefined;
    var reader = stream.reader(init.io, &in_buffer);
    var writer = stream.writer(init.io, &out_buffer);
    if (pg_only) {
        const backend = state.pgBackend();
        postgres.serveStream(&backend, &reader.interface, &writer.interface);
        return;
    }
    const first = reader.interface.peekByte() catch return;
    if (first == 0) {
        const backend = state.pgBackend();
        postgres.serveStream(&backend, &reader.interface, &writer.interface);
        return;
    }
    var server: std.http.Server = .init(&reader.interface, &writer.interface);
    // Until one side wants to close. Waiting then would keep out everybody else.
    var keep_alive = true;
    while (keep_alive and server.reader.state == .ready) {
        var request = server.receiveHead() catch return;
        keep_alive = request.head.keep_alive;
        const target = request.head.target;
        // The library takes it for granted that a body says how long it is
        if (request.head.method.requestHasBody() and request.head.content_length == null and request.head.transfer_encoding == .none) {
            // Or the answer looks for the body as well
            request.head.method = .GET;
            try request.respond("{\"error\":\"the length of the body is missing\"}\n", .{ .status = .length_required, .keep_alive = false, .extra_headers = answer_headers[0..2] });
            return;
        }
        var headers_buffer = answer_headers;
        var headers: []const std.http.Header = &headers_buffer;
        // Reading a body overwrites the head
        var origin_buffer: [256]u8 = undefined;
        if (state.authdog_client == null) {
            // The token is for whoever can ask, so a page from elsewhere must not
            const others = init.environ_map.get("SCALAKE_ORIGINS") orelse "";
            const origin = headerOf(&request, "origin");
            const wants_token = std.mem.eql(u8, target, "/v1/local-session");
            const is_known_host = isLoopback(headerOf(&request, "host") orelse "");
            if ((origin != null and !mayAsk(origin.?, others)) or ((state.is_local or wants_token) and !is_known_host)) {
                try request.respond("{\"error\":\"this page may not ask\"}\n", .{ .status = .forbidden, .extra_headers = headers[0..2] });
                continue;
            }
            if (origin) |text| {
                if (text.len > origin_buffer.len) return;
                @memcpy(origin_buffer[0..text.len], text);
                headers_buffer[headers_buffer.len - 1].value = origin_buffer[0..text.len];
            } else headers = headers[0 .. headers.len - 1];
        }
        if (request.head.method == .OPTIONS) {
            try request.respond("", .{ .extra_headers = headers });
            continue;
        }
        if (request.head.method == .GET and std.mem.eql(u8, target, "/health")) {
            try request.respond("{\"ok\":true}\n", .{ .extra_headers = headers });
            continue;
        }
        if (state.authdog_client) |client| {
            const header = headerOf(&request, "authorization") orelse {
                try request.respond("{\"error\":\"anonymous access is denied\"}\n", .{ .status = .unauthorized, .extra_headers = headers });
                continue;
            };
            const prefix = "Bearer ";
            if (header.len <= prefix.len or !std.ascii.startsWithIgnoreCase(header, prefix)) {
                try request.respond("{\"error\":\"anonymous access is denied\"}\n", .{ .status = .unauthorized, .extra_headers = headers });
                continue;
            }
            const maybe_user: ?[]u8 = blk: {
                state.auth_mutex.lockUncancelable(init.io);
                defer state.auth_mutex.unlock(init.io);
                const info = client.getUserInfo(header[prefix.len..]) catch break :blk null;
                defer info.deinit();
                break :blk try init.gpa.dupe(u8, info.user.user_name);
            };
            const user_name = maybe_user orelse {
                try request.respond("{\"error\":\"anonymous access is denied\"}\n", .{ .status = .unauthorized, .extra_headers = headers });
                continue;
            };
            defer init.gpa.free(user_name);
            if (request.head.method == .GET and std.mem.eql(u8, target, "/v1/whoami")) {
                var body: Writer.Allocating = .init(init.gpa);
                defer body.deinit();
                try body.writer.writeAll("{\"user\":");
                try jsonString(&body.writer, user_name);
                try body.writer.writeAll("}\n");
                try request.respond(body.written(), .{ .extra_headers = headers });
                continue;
            }
        } else {
            if (request.head.method == .GET and std.mem.eql(u8, target, "/v1/local-session")) {
                var body: Writer.Allocating = .init(init.gpa);
                defer body.deinit();
                try body.writer.writeAll("{\"user\":");
                try jsonString(&body.writer, state.identity.user);
                try body.writer.writeAll(",\"token\":");
                try jsonString(&body.writer, state.identity.token);
                try body.writer.writeAll("}\n");
                try request.respond(body.written(), .{ .extra_headers = headers });
                continue;
            }
            if (!identity_mod.authorized(state.identity, headerOf(&request, "authorization"))) {
                try request.respond("{\"error\":\"anonymous access is denied\"}\n", .{ .status = .unauthorized, .extra_headers = headers });
                continue;
            }
            if (request.head.method == .GET and std.mem.eql(u8, target, "/v1/whoami")) {
                var body: Writer.Allocating = .init(init.gpa);
                defer body.deinit();
                try body.writer.writeAll("{\"user\":");
                try jsonString(&body.writer, state.identity.user);
                try body.writer.writeAll("}\n");
                try request.respond(body.written(), .{ .extra_headers = headers });
                continue;
            }
        }
        if (request.head.method == .GET and (std.mem.eql(u8, target, "/v1/catalogs") or std.mem.eql(u8, target, "/v1/tables"))) {
            const body = blk: {
                state.engine_mutex.lockUncancelable(init.io);
                defer state.engine_mutex.unlock(init.io);
                break :blk try catalogJson(init, std.mem.eql(u8, target, "/v1/tables"));
            };
            defer init.gpa.free(body);
            try request.respond(body, .{ .extra_headers = headers });
            continue;
        }
        if (request.head.method == .GET and std.mem.startsWith(u8, target, "/v1/tables/")) {
            const name = target["/v1/tables/".len..];
            const maybe_body: ?[]u8 = blk: {
                state.engine_mutex.lockUncancelable(init.io);
                defer state.engine_mutex.unlock(init.io);
                break :blk tableJson(init, name) catch null;
            };
            const body = maybe_body orelse {
                try request.respond("{\"error\":\"no such table\"}\n", .{ .status = .not_found, .extra_headers = headers });
                continue;
            };
            defer init.gpa.free(body);
            try request.respond(body, .{ .extra_headers = headers });
            continue;
        }
        if (request.head.method == .POST and (std.mem.eql(u8, target, "/v1/sql") or std.mem.eql(u8, target, "/sql"))) {
            var body_buffer: [64 << 10]u8 = undefined;
            const body_reader = try request.readerExpectContinue(&body_buffer);
            const sql = body_reader.allocRemaining(init.gpa, .limited(1 << 20)) catch {
                try request.respond("{\"error\":\"the query is too long\"}\n", .{ .status = .payload_too_large, .extra_headers = headers });
                continue;
            };
            defer init.gpa.free(sql);
            var out: Writer.Allocating = .init(init.gpa);
            defer out.deinit();
            var err: Writer.Allocating = .init(init.gpa);
            defer err.deinit();
            const outcome = blk: {
                state.engine_mutex.lockUncancelable(init.io);
                defer state.engine_mutex.unlock(init.io);
                var session: Session = .{
                    .gpa = init.gpa,
                    .io = init.io,
                    .environ = init.environ_map,
                    .out = &out.writer,
                    .err = &err.writer,
                    .out_is_terminal = false,
                    .err_is_terminal = false,
                    .interactive = false,
                    .format = .json,
                    .max_rows = 0,
                    .threads = 1,
                    .engine = state.engine,
                    .cache = state.cache,
                    .memory_limit = state.memory_limit,
                };
                break :blk try session.run(sql);
            };
            if (outcome != .done) {
                var message: Writer.Allocating = .init(init.gpa);
                defer message.deinit();
                try message.writer.writeAll("{\"error\":");
                try jsonString(&message.writer, std.mem.trim(u8, err.written(), " \n"));
                try message.writer.writeAll("}\n");
                try request.respond(message.written(), .{ .status = .bad_request, .extra_headers = headers });
                continue;
            }
            const result = try resultJson(init.gpa, out.written());
            defer init.gpa.free(result);
            try request.respond(result, .{ .extra_headers = headers });
            continue;
        }
        try request.respond("{\"error\":\"no such path\"}\n", .{ .status = .not_found, .extra_headers = headers });
    }
}

fn catalogJson(init: std.process.Init, tables_only: bool) ![]u8 {
    var files: Files = .init(init.gpa, init.io, init.environ_map);
    defer files.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const names = try files.catalog().names(arena_state.allocator());
    var out: Writer.Allocating = .init(init.gpa);
    errdefer out.deinit();
    if (tables_only) {
        try out.writer.writeByte('[');
        for (names, 0..) |name, i| {
            if (i > 0) try out.writer.writeByte(',');
            try out.writer.writeAll("{\"catalog\":\"scalake\",\"schema\":\"main\",\"table\":");
            try jsonString(&out.writer, name);
            try out.writer.writeAll(",\"comment\":\"\",\"rows\":0,\"columns\":0,\"reads\":0}");
        }
        try out.writer.writeAll("]\n");
    } else {
        try out.writer.writeAll("[{\"name\":\"scalake\",\"schemas\":[{\"name\":\"main\",\"tables\":[");
        for (names, 0..) |name, i| {
            if (i > 0) try out.writer.writeByte(',');
            try jsonString(&out.writer, name);
        }
        try out.writer.writeAll("]}]}]\n");
    }
    return out.toOwnedSlice();
}

fn tableJson(init: std.process.Init, name: []const u8) ![]u8 {
    var files: Files = .init(init.gpa, init.io, init.environ_map);
    defer files.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const table = try files.catalog().table(arena, &.{name}) orelse return error.NoSuchTable;
    const columns = if (table.view == null) table.columns else try viewColumns(arena, &files, name);
    var out: Writer.Allocating = .init(init.gpa);
    errdefer out.deinit();
    try out.writer.writeAll("{\"catalog\":\"scalake\",\"schema\":\"main\",\"table\":");
    try jsonString(&out.writer, name);
    try out.writer.writeAll(",\"comment\":\"\",\"columns\":[");
    for (columns, 0..) |column, i| {
        if (i > 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"name\":");
        try jsonString(&out.writer, column.name);
        try out.writer.writeAll(",\"type\":");
        var type_text: Writer.Allocating = .init(init.gpa);
        defer type_text.deinit();
        try plan.coerce.write(&type_text.writer, column.type);
        try jsonString(&out.writer, type_text.written());
        try out.writer.writeByte('}');
    }
    try out.writer.writeAll("],\"sample\":{\"columns\":[],\"rows\":[]}}\n");
    return out.toOwnedSlice();
}

/// A view has the columns that its query gives now.
fn viewColumns(arena: std.mem.Allocator, files: *Files, name: []const u8) ![]const types.DataType.Field {
    var text: Writer.Allocating = .init(arena);
    try text.writer.writeAll("SELECT * FROM ");
    try dml.ident(&text.writer, name);
    const parsed = try sql_text.parse(arena, text.written());
    if (parsed.errors.len > 0) return error.NoSuchTable;
    const p = switch (try plan.bind(arena, files.catalog(), parsed.statements[0].kind.query, .{})) {
        .plan => |p| p,
        .fault => return error.NoSuchTable,
    };
    const columns = try arena.alloc(types.DataType.Field, p.columns.len);
    for (columns, p.columns) |*column, from| column.* = .{ .name = from.name, .type = from.type, .nullable = from.nullable };
    return columns;
}

fn resultJson(gpa: std.mem.Allocator, lines: []const u8) ![]u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var columns: std.ArrayList([]const u8) = .empty;
    var rows: std.ArrayList(std.json.Value) = .empty;
    var it = std.mem.splitScalar(u8, lines, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const parsed = try std.json.parseFromSlice(std.json.Value, arena, line, .{});
        if (parsed.value != .object) continue;
        if (columns.items.len == 0) {
            var keys = parsed.value.object.iterator();
            while (keys.next()) |entry| try columns.append(arena, entry.key_ptr.*);
        }
        try rows.append(arena, parsed.value);
    }
    var out: Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try out.writer.writeAll("{\"columns\":[");
    for (columns.items, 0..) |name, i| {
        if (i > 0) try out.writer.writeByte(',');
        try out.writer.writeAll("{\"name\":");
        try jsonString(&out.writer, name);
        try out.writer.writeAll(",\"type\":\"VARCHAR\"}");
    }
    try out.writer.writeAll("],\"rows\":[");
    for (rows.items, 0..) |row, i| {
        if (i > 0) try out.writer.writeByte(',');
        try out.writer.writeByte('[');
        for (columns.items, 0..) |name, j| {
            if (j > 0) try out.writer.writeByte(',');
            const value = row.object.get(name) orelse std.json.Value{ .null = {} };
            try std.json.Stringify.value(value, .{}, &out.writer);
        }
        try out.writer.writeByte(']');
    }
    try out.writer.writeAll("]}\n");
    return out.toOwnedSlice();
}

fn headerOf(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    var it = request.iterateHeaders();
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

/// Whether a page may use the server: one from this computer, or one of `others`
fn mayAsk(origin: []const u8, others: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, others, ", ");
    while (it.next()) |other| if (std.ascii.eqlIgnoreCase(origin, std.mem.trimEnd(u8, other, "/"))) return true;
    for ([_][]const u8{ "http://", "https://" }) |scheme| {
        if (std.ascii.startsWithIgnoreCase(origin, scheme)) return isLoopback(origin[scheme.len..]);
    }
    return false;
}

/// Whether a host, perhaps with a port, is this computer. A name that only leads
/// here is not enough: anybody can make one.
fn isLoopback(host: []const u8) bool {
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]" }) |name| {
        if (!std.ascii.startsWithIgnoreCase(host, name)) continue;
        const rest = host[name.len..];
        if (rest.len == 0) return true;
        if (rest[0] != ':') return false;
        for (rest[1..]) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }
    return false;
}

test mayAsk {
    for ([_][]const u8{ "http://localhost:5174", "http://127.0.0.1", "https://[::1]:8443", "https://console.example.com" }) |origin| {
        try std.testing.expect(mayAsk(origin, "https://a.example, https://console.example.com/"));
    }
    for ([_][]const u8{ "null", "", "https://example.com", "http://localhost.example.com", "http://127.0.0.1.example.com", "http://localhost:80@example.com", "http://example.com:5174", "file://localhost" }) |origin| {
        try std.testing.expect(!mayAsk(origin, "https://console.example.com"));
    }
}

fn jsonString(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| {
        switch (c) {
            '"' => try w.writeAll("\\\""),
            '\\' => try w.writeAll("\\\\"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            else => try w.writeByte(c),
        }
    }
    try w.writeByte('"');
}

fn isLocal(bind: []const u8) bool {
    return std.mem.eql(u8, bind, "127.0.0.1") or std.mem.eql(u8, bind, "localhost") or std.mem.eql(u8, bind, "::1");
}

fn refuse(stderr: *Writer, message: []const u8) Writer.Error!Exit {
    try stderr.print("scalake serve: {s}\n", .{message});
    return .usage;
}

/// As in the shell, or with one letter as in 16G, or a number of bytes
fn sizeOf(text: []const u8) ?u64 {
    if (@import("shell.zig").sizeOf(text)) |bytes| return bytes;
    if (text.len == 0) return null;
    const unit = text[text.len - 1];
    const digits = if (std.ascii.isDigit(unit)) text else text[0 .. text.len - 1];
    const n = std.fmt.parseInt(u64, digits, 10) catch return null;
    const scale: u64 = switch (std.ascii.toUpper(unit)) {
        'K' => 1 << 10,
        'M' => 1 << 20,
        'G' => 1 << 30,
        else => if (std.ascii.isDigit(unit)) 1 else return null,
    };
    return std.math.mul(u64, n, scale) catch null;
}

test sizeOf {
    for ([_]struct { []const u8, ?u64 }{
        .{ "16GB", 16_000_000_000 }, .{ "2GiB", 2 << 30 }, .{ "16G", 16 << 30 }, .{ "1000", 1000 },
        .{ "", null },               .{ "x", null },       .{ "GB", null },      .{ "99999999999999G", null },
    }) |case| try std.testing.expectEqual(case[1], sizeOf(case[0]));
}
