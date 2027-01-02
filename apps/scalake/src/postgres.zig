//! Speaks the PostgreSQL v3.0 wire protocol over a byte stream.

const std = @import("std");
const columnar = @import("columnar");
const plan = @import("plan");
const sql = @import("sql");
const storage = @import("storage");
const textfile = @import("textfile");
const types = @import("types");
const Session = @import("session.zig").Session;
const Engine = @import("scaup.zig").Choice;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;

const ssl_request_code: u32 = 80877103;
const gss_request_code: u32 = 80877104;
const cancel_request_code: u32 = 80877102;
const protocol_v3: u32 = 196608;

const max_startup_len: u32 = 64 << 10;
const max_password_len: u32 = 8 << 10;
const max_message_len: u32 = 16 << 20;
const max_negotiation_packets: usize = 4;
const max_prepared_statements: usize = 256;
const max_portals: usize = 256;

pub const Backend = struct {
    gpa: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    cache: ?*storage.Cache = null,
    memory_limit: ?u64 = null,
    engine: Engine = .scalake,
    mutex: *Io.Mutex,
    auth_ctx: *anyopaque,
    authorize: *const fn (ctx: *anyopaque, token: []const u8) bool,
};

pub const TypeInfo = struct {
    oid: u32,
    size: i16,
    mod: i32,
};

pub fn typeInfo(t: types.DataType) TypeInfo {
    return switch (t) {
        .boolean => .{ .oid = 16, .size = 1, .mod = -1 },
        .int8, .int16, .uint8 => .{ .oid = 21, .size = 2, .mod = -1 },
        .int32, .uint16 => .{ .oid = 23, .size = 4, .mod = -1 },
        .int64, .uint32 => .{ .oid = 20, .size = 8, .mod = -1 },
        .uint64 => .{ .oid = 1700, .size = -1, .mod = -1 },
        .float32 => .{ .oid = 700, .size = 4, .mod = -1 },
        .float64 => .{ .oid = 701, .size = 8, .mod = -1 },
        .decimal => |d| .{ .oid = 1700, .size = -1, .mod = ((@as(i32, d.precision) << 16) | @as(i32, d.scale)) + 4 },
        .string => .{ .oid = 25, .size = -1, .mod = -1 },
        .binary => .{ .oid = 17, .size = -1, .mod = -1 },
        .date => .{ .oid = 1082, .size = 4, .mod = -1 },
        .time => .{ .oid = 1083, .size = 8, .mod = -1 },
        .timestamp => .{ .oid = 1114, .size = 8, .mod = -1 },
        .timestamp_tz => .{ .oid = 1184, .size = 8, .mod = -1 },
        .interval => .{ .oid = 1186, .size = 16, .mod = -1 },
        .list, .@"struct", .map => .{ .oid = 114, .size = -1, .mod = -1 },
    };
}

pub fn encodeValueText(arena: Allocator, out: *Writer, value: types.Value, t: types.DataType) !void {
    switch (t) {
        .boolean => try out.writeByte(if (value.boolean) 't' else 'f'),
        .int8, .int16, .int32, .int64, .uint8, .uint16, .uint32, .uint64 => try out.print("{d}", .{value.int}),
        .float32 => {
            const f: f32 = @floatCast(value.float);
            if (std.math.isNan(f)) {
                try out.writeAll("NaN");
            } else if (std.math.isInf(f)) {
                try out.writeAll(if (f < 0) "-Infinity" else "Infinity");
            } else {
                try types.text.writeFloat(out, f32, f);
            }
        },
        .float64 => {
            const f = value.float;
            if (std.math.isNan(f)) {
                try out.writeAll("NaN");
            } else if (std.math.isInf(f)) {
                try out.writeAll(if (f < 0) "-Infinity" else "Infinity");
            } else {
                try types.text.writeFloat(out, f64, f);
            }
        },
        .decimal => |d| try types.decimal.write(out, value.int, d.scale),
        .string => try out.writeAll(value.bytes),
        .binary => {
            try out.writeAll("\\x");
            for (value.bytes) |b| try out.print("{x:0>2}", .{b});
        },
        .date => try types.text.writeDate(out, value.date),
        .time => try types.text.writeTime(out, @intCast(value.micros)),
        .timestamp => try types.text.writeTimestamp(out, value.micros),
        .timestamp_tz => try types.text.writeInstant(out, value.micros, 0),
        .interval => try types.text.writeInterval(out, value.interval),
        .list, .@"struct", .map => textfile.write.writeJson(arena, out, value, t, .utc) catch |err| switch (err) {
            error.WriteFailed => return error.WriteFailed,
            else => return error.OutOfMemory,
        },
    }
}

pub fn serveStream(backend: *const Backend, reader: *Reader, writer: *Writer) void {
    var conn: Connection = .{
        .backend = backend,
        .reader = reader,
        .writer = writer,
    };
    defer conn.deinit();
    conn.run() catch {};
}

const PreparedStatement = struct {
    query: []u8,
    is_empty: bool,

    fn deinit(self: *PreparedStatement, gpa: Allocator) void {
        gpa.free(self.query);
    }
};

const MaterializedRow = struct {
    cells: []?[]u8,

    fn deinit(self: *MaterializedRow, gpa: Allocator) void {
        for (self.cells) |cell| if (cell) |bytes| gpa.free(bytes);
        gpa.free(self.cells);
    }
};

const Portal = struct {
    query: []u8,
    is_empty: bool,
    rows: ?[]MaterializedRow = null,
    cursor: usize = 0,
    completed_tag: ?[]u8 = null,
    finished: bool = false,

    fn deinit(self: *Portal, gpa: Allocator) void {
        gpa.free(self.query);
        if (self.rows) |rows| {
            for (rows) |*r| r.deinit(gpa);
            gpa.free(rows);
        }
        if (self.completed_tag) |tag| gpa.free(tag);
    }
};

const ColumnSpec = struct {
    name: []const u8,
    info: TypeInfo,
};

const Connection = struct {
    backend: *const Backend,
    reader: *Reader,
    writer: *Writer,
    app_name: []u8 = &.{},
    statements: std.StringHashMapUnmanaged(PreparedStatement) = .empty,
    portals: std.StringHashMapUnmanaged(Portal) = .empty,
    ignore_until_sync: bool = false,

    fn deinit(c: *Connection) void {
        const alloc = c.backend.gpa;
        if (c.app_name.len > 0) alloc.free(c.app_name);
        c.clearStatements();
        c.statements.deinit(alloc);
        c.clearPortals();
        c.portals.deinit(alloc);
    }

    fn clearStatements(c: *Connection) void {
        const alloc = c.backend.gpa;
        var it = c.statements.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        c.statements.clearRetainingCapacity();
    }

    fn clearPortals(c: *Connection) void {
        const alloc = c.backend.gpa;
        var it = c.portals.iterator();
        while (it.next()) |entry| {
            alloc.free(entry.key_ptr.*);
            entry.value_ptr.deinit(alloc);
        }
        c.portals.clearRetainingCapacity();
    }

    fn removeStatement(c: *Connection, name: []const u8) void {
        const alloc = c.backend.gpa;
        if (c.statements.fetchRemove(name)) |kv| {
            alloc.free(kv.key);
            var val = kv.value;
            val.deinit(alloc);
        }
    }

    fn removePortal(c: *Connection, name: []const u8) void {
        const alloc = c.backend.gpa;
        if (c.portals.fetchRemove(name)) |kv| {
            alloc.free(kv.key);
            var val = kv.value;
            val.deinit(alloc);
        }
    }

    fn setAppName(c: *Connection, next: []const u8) Allocator.Error!void {
        const alloc = c.backend.gpa;
        const capped = next[0..@min(next.len, 256)];
        const copy: []u8 = if (capped.len == 0) &.{} else try alloc.dupe(u8, capped);
        if (c.app_name.len > 0) alloc.free(c.app_name);
        c.app_name = copy;
    }

    fn run(c: *Connection) !void {
        if (!try c.startupAndAuthenticate()) return;

        while (true) {
            const tag = c.reader.takeByte() catch return;
            const len = c.readU32() catch return;
            if (len < 4 or len > max_message_len) {
                try writeError(c.gpa(), c.writer, "FATAL", "08P01", "invalid wire message length", null);
                try c.writer.flush();
                return;
            }
            const payload_len: usize = len - 4;
            if (tag == 'X') {
                c.discardBytes(payload_len) catch {};
                return;
            }
            if (c.ignore_until_sync and tag != 'S') {
                switch (tag) {
                    'P', 'B', 'D', 'E', 'C', 'H' => {
                        try c.discardBytes(payload_len);
                        continue;
                    },
                    else => {
                        try writeError(c.gpa(), c.writer, "FATAL", "08P01", "unexpected message during extended query recovery", null);
                        try c.writer.flush();
                        return;
                    },
                }
            }

            const payload = c.readPayload(payload_len) catch |err| switch (err) {
                error.StreamClosed => return,
                error.OutOfMemory => {
                    try writeError(c.gpa(), c.writer, "ERROR", "53200", "out of memory", null);
                    if (tag == 'Q' or tag == 'S') {
                        c.ignore_until_sync = false;
                        try writeReady(c.writer);
                        try c.writer.flush();
                    } else {
                        c.ignore_until_sync = true;
                    }
                    continue;
                },
            };
            defer c.gpa().free(payload);

            switch (tag) {
                'Q' => {
                    c.handleSimpleQuery(payload) catch |err| switch (err) {
                        error.BadPacket => return c.protocolViolation("malformed Query message"),
                        error.WriteFailed => return,
                        error.OutOfMemory => {
                            try writeError(c.gpa(), c.writer, "ERROR", "53200", "out of memory", null);
                            try writeReady(c.writer);
                            try c.writer.flush();
                        },
                    };
                },
                'P' => c.handleParse(payload) catch |err| switch (err) {
                    error.BadPacket => return c.protocolViolation("malformed Parse message"),
                    error.WriteFailed => return,
                    error.OutOfMemory => try c.failExtended("53200", "out of memory", null),
                },
                'B' => c.handleBind(payload) catch |err| switch (err) {
                    error.BadPacket => return c.protocolViolation("malformed Bind message"),
                    error.WriteFailed => return,
                    error.OutOfMemory => try c.failExtended("53200", "out of memory", null),
                },
                'D' => c.handleDescribe(payload) catch |err| switch (err) {
                    error.BadPacket => return c.protocolViolation("malformed Describe message"),
                    error.WriteFailed => return,
                    error.OutOfMemory => try c.failExtended("53200", "out of memory", null),
                },
                'E' => c.handleExecute(payload) catch |err| switch (err) {
                    error.BadPacket => return c.protocolViolation("malformed Execute message"),
                    error.WriteFailed => return,
                    error.OutOfMemory => try c.failExtended("53200", "out of memory", null),
                },
                'C' => c.handleClose(payload) catch |err| switch (err) {
                    error.BadPacket => return c.protocolViolation("malformed Close message"),
                    error.WriteFailed => return,
                },
                'H' => {
                    if (payload.len != 0) return c.protocolViolation("malformed Flush message");
                    try c.writer.flush();
                },
                'S' => {
                    if (payload.len != 0) return c.protocolViolation("malformed Sync message");
                    c.ignore_until_sync = false;
                    c.removePortal("");
                    try writeReady(c.writer);
                    try c.writer.flush();
                },
                else => return c.protocolViolation("unsupported wire message type"),
            }
        }
    }

    fn gpa(c: *const Connection) Allocator {
        return c.backend.gpa;
    }

    fn protocolViolation(c: *Connection, msg: []const u8) Writer.Error!void {
        try writeError(c.gpa(), c.writer, "FATAL", "08P01", msg, null);
        try c.writer.flush();
    }

    fn failExtended(c: *Connection, code: []const u8, msg: []const u8, detail: ?[]const u8) Writer.Error!void {
        c.ignore_until_sync = true;
        try writeError(c.gpa(), c.writer, "ERROR", code, msg, detail);
    }

    fn readU32(c: *Connection) !u32 {
        var buf: [4]u8 = undefined;
        try c.reader.readSliceAll(&buf);
        return std.mem.readInt(u32, &buf, .big);
    }

    fn discardBytes(c: *Connection, count: usize) !void {
        var rem = count;
        var scratch: [1024]u8 = undefined;
        while (rem > 0) {
            const chunk = @min(rem, scratch.len);
            try c.reader.readSliceAll(scratch[0..chunk]);
            rem -= chunk;
        }
    }

    fn readPayload(c: *Connection, payload_len: usize) error{ OutOfMemory, StreamClosed }![]u8 {
        if (payload_len <= (64 << 10)) {
            const buf = c.gpa().alloc(u8, payload_len) catch {
                c.discardBytes(payload_len) catch return error.StreamClosed;
                return error.OutOfMemory;
            };
            errdefer c.gpa().free(buf);
            c.reader.readSliceAll(buf) catch return error.StreamClosed;
            return buf;
        }
        var list: std.ArrayList(u8) = .empty;
        errdefer list.deinit(c.gpa());
        var rem = payload_len;
        var chunk: [64 << 10]u8 = undefined;
        while (rem > 0) {
            const take = @min(rem, chunk.len);
            c.reader.readSliceAll(chunk[0..take]) catch return error.StreamClosed;
            rem -= take;
            list.appendSlice(c.gpa(), chunk[0..take]) catch {
                c.discardBytes(rem) catch return error.StreamClosed;
                return error.OutOfMemory;
            };
        }
        return list.toOwnedSlice(c.gpa());
    }

    fn startupAndAuthenticate(c: *Connection) !bool {
        var started = false;
        for (0..max_negotiation_packets) |_| {
            const len = c.readU32() catch return false;
            if (len < 8 or len > max_startup_len) return false;
            const code = c.readU32() catch return false;
            if (code == ssl_request_code or code == gss_request_code) {
                if (len != 8) return false;
                try c.writer.writeByte('N');
                try c.writer.flush();
                continue;
            }
            if (code == cancel_request_code) {
                if (len != 16) return false;
                c.discardBytes(8) catch {};
                return false;
            }
            if (code != protocol_v3) {
                c.discardBytes(len - 8) catch {};
                try writeError(c.gpa(), c.writer, "FATAL", "0A000", "unsupported PostgreSQL wire protocol version", null);
                try c.writer.flush();
                return false;
            }
            const body = c.gpa().alloc(u8, len - 8) catch return false;
            defer c.gpa().free(body);
            c.reader.readSliceAll(body) catch return false;

            var cur: Cursor = .{ .bytes = body };
            while (cur.pos < cur.bytes.len) {
                const key = cur.takeCString() catch return false;
                if (key.len == 0) break;
                const val = cur.takeCString() catch return false;
                if (!std.unicode.utf8ValidateSlice(key) or !std.unicode.utf8ValidateSlice(val)) {
                    try writeError(c.gpa(), c.writer, "FATAL", "22021", "invalid byte sequence for encoding \"UTF8\"", null);
                    try c.writer.flush();
                    return false;
                }
                if (std.ascii.eqlIgnoreCase(key, "client_encoding")) {
                    if (!isSupportedEncoding(val)) {
                        try writeError(c.gpa(), c.writer, "FATAL", "0A000", "only UTF8 client_encoding is supported", null);
                        try c.writer.flush();
                        return false;
                    }
                } else if (std.ascii.eqlIgnoreCase(key, "timezone")) {
                    if (!isSupportedTimezone(val)) {
                        try writeError(c.gpa(), c.writer, "FATAL", "0A000", "only UTC TimeZone is supported yet", null);
                        try c.writer.flush();
                        return false;
                    }
                } else if (std.ascii.eqlIgnoreCase(key, "application_name")) {
                    c.setAppName(val) catch {};
                }
            }
            started = true;
            break;
        }
        if (!started) return false;

        // Challenge with AuthenticationCleartextPassword (3)
        var auth_req: [4]u8 = undefined;
        std.mem.writeInt(u32, &auth_req, 3, .big);
        try writeFrame(c.writer, 'R', &auth_req);
        try c.writer.flush();

        const pw_tag = c.reader.takeByte() catch return false;
        const pw_len = c.readU32() catch return false;
        if (pw_tag != 'p' or pw_len < 5 or pw_len > max_password_len) {
            try writeError(c.gpa(), c.writer, "FATAL", "28P01", "anonymous access is denied", null);
            try c.writer.flush();
            return false;
        }
        const pw_buf = c.gpa().alloc(u8, pw_len - 4) catch return false;
        defer {
            @memset(pw_buf, 0);
            c.gpa().free(pw_buf);
        }
        c.reader.readSliceAll(pw_buf) catch return false;
        const token = std.mem.sliceTo(pw_buf, 0);
        if (token.len == 0 or !c.backend.authorize(c.backend.auth_ctx, token)) {
            try writeError(c.gpa(), c.writer, "FATAL", "28P01", "anonymous access is denied", null);
            try c.writer.flush();
            return false;
        }

        // AuthenticationOk (0) + standard ParameterStatus + BackendKeyData + ReadyForQuery
        var auth_ok: [4]u8 = undefined;
        std.mem.writeInt(u32, &auth_ok, 0, .big);
        try writeFrame(c.writer, 'R', &auth_ok);
        try writeParameterStatus(c.gpa(), c.writer, "server_version", "16.0");
        try writeParameterStatus(c.gpa(), c.writer, "server_encoding", "UTF8");
        try writeParameterStatus(c.gpa(), c.writer, "client_encoding", "UTF8");
        try writeParameterStatus(c.gpa(), c.writer, "DateStyle", "ISO, MDY");
        try writeParameterStatus(c.gpa(), c.writer, "integer_datetimes", "on");
        try writeParameterStatus(c.gpa(), c.writer, "TimeZone", "UTC");
        try writeParameterStatus(c.gpa(), c.writer, "standard_conforming_strings", "on");
        try writeParameterStatus(c.gpa(), c.writer, "application_name", c.app_name);

        var key_data: [8]u8 = undefined;
        std.mem.writeInt(u32, key_data[0..4], 1, .big);
        std.mem.writeInt(u32, key_data[4..8], 0, .big);
        try writeFrame(c.writer, 'K', &key_data);
        try writeReady(c.writer);
        try c.writer.flush();
        return true;
    }

    fn handleSimpleQuery(c: *Connection, payload: []const u8) (Allocator.Error || Writer.Error || error{BadPacket})!void {
        var cur: Cursor = .{ .bytes = payload };
        const query = try cur.takeCString();
        if (cur.pos != cur.bytes.len) return error.BadPacket;
        if (!std.unicode.utf8ValidateSlice(query)) {
            try writeError(c.gpa(), c.writer, "ERROR", "22021", "invalid byte sequence for encoding \"UTF8\"", null);
            try writeReady(c.writer);
            try c.writer.flush();
            return;
        }

        var arena_state: std.heap.ArenaAllocator = .init(c.gpa());
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const parts = try splitStatements(arena, query);
        if (parts.len == 0) {
            try writeEmptyFrame(c.writer, 'I');
            try writeReady(c.writer);
            try c.writer.flush();
            return;
        }

        for (parts) |part| {
            const ok = try c.runSingleSimple(arena, part);
            if (!ok) break;
        }
        try writeReady(c.writer);
        try c.writer.flush();
    }

    fn runSingleSimple(c: *Connection, arena: Allocator, source: []const u8) (Allocator.Error || Writer.Error)!bool {
        switch (try c.classify(arena, source)) {
            .refused => |r| {
                try writeError(c.gpa(), c.writer, "ERROR", r.code, r.message, null);
                return false;
            },
            .set_noop => |tag| {
                try writeCommandComplete(c.gpa(), c.writer, tag);
                return true;
            },
            .set_app_name => |val| {
                try c.setAppName(val);
                try writeParameterStatus(c.gpa(), c.writer, "application_name", c.app_name);
                try writeCommandComplete(c.gpa(), c.writer, "SET");
                return true;
            },
            .reset => |reset_app| {
                if (reset_app) {
                    try c.setAppName("");
                    try writeParameterStatus(c.gpa(), c.writer, "application_name", "");
                }
                try writeCommandComplete(c.gpa(), c.writer, "RESET");
                return true;
            },
            .discard => |tag| {
                c.clearPortals();
                c.clearStatements();
                try writeCommandComplete(c.gpa(), c.writer, tag);
                return true;
            },
            .deallocate => |target| {
                if (target) |name| c.removeStatement(name) else c.clearStatements();
                try writeCommandComplete(c.gpa(), c.writer, "DEALLOCATE");
                return true;
            },
            .show_param => |sp| {
                const cols = [_]ColumnSpec{.{ .name = sp.name, .info = .{ .oid = 25, .size = -1, .mod = -1 } }};
                try writeRowDescription(c.gpa(), c.writer, &cols);
                const cells = [_]?[]const u8{sp.value};
                try writeDataRow(c.gpa(), c.writer, &cells);
                try writeCommandComplete(c.gpa(), c.writer, "SHOW");
                return true;
            },
            .engine_sql => return c.executeEngineStream(arena, source, true),
        }
    }

    fn handleParse(c: *Connection, payload: []const u8) (Allocator.Error || Writer.Error || error{BadPacket})!void {
        var cur: Cursor = .{ .bytes = payload };
        const stmt_name = try cur.takeCString();
        const query = try cur.takeCString();
        const num_params = try cur.takeI16();
        if (num_params < 0) return error.BadPacket;
        for (0..@intCast(num_params)) |_| _ = try cur.takeU32();
        if (cur.pos != cur.bytes.len) return error.BadPacket;

        if (!std.unicode.utf8ValidateSlice(stmt_name) or !std.unicode.utf8ValidateSlice(query)) {
            return c.failExtended("22021", "invalid byte sequence for encoding \"UTF8\"", null);
        }
        if (num_params > 0) {
            return c.failExtended("0A000", "parameters are not supported yet", null);
        }

        var arena_state: std.heap.ArenaAllocator = .init(c.gpa());
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const parts = try splitStatements(arena, query);
        if (parts.len > 1) {
            // Even in multi-statement strings, check parameter refusal first if present
            if (hasParameterToken(query)) {
                return c.failExtended("0A000", "parameters are not supported yet", null);
            }
            return c.failExtended("42601", "cannot insert multiple commands into a prepared statement", null);
        }

        var is_empty = true;
        var single_text: []const u8 = "";
        if (parts.len == 1) {
            is_empty = false;
            single_text = parts[0];
            switch (try c.classify(arena, single_text)) {
                .refused => |r| return c.failExtended(r.code, r.message, null),
                .engine_sql => {
                    const parsed = try sql.parse(arena, single_text);
                    if (parsed.errors.len > 0) {
                        var err_out: Writer.Allocating = .init(c.gpa());
                        defer err_out.deinit();
                        try formatSqlError(c.gpa(), single_text, parsed.errors[0], &err_out.writer);
                        const diag = splitDiagnostic(err_out.written());
                        return c.failExtended(diag.code, diag.message, diag.detail);
                    }
                },
                else => {},
            }
        }

        if (stmt_name.len > 0 and !c.statements.contains(stmt_name) and c.statements.count() >= max_prepared_statements) {
            return c.failExtended("53200", "too many prepared statements in this session", null);
        }

        const owned_query = try c.gpa().dupe(u8, single_text);
        errdefer c.gpa().free(owned_query);

        if (c.statements.getPtr(stmt_name)) |existing| {
            existing.deinit(c.gpa());
            existing.* = .{ .query = owned_query, .is_empty = is_empty };
        } else {
            const owned_name = try c.gpa().dupe(u8, stmt_name);
            errdefer c.gpa().free(owned_name);
            try c.statements.put(c.gpa(), owned_name, .{ .query = owned_query, .is_empty = is_empty });
        }
        try writeEmptyFrame(c.writer, '1');
    }

    fn handleBind(c: *Connection, payload: []const u8) (Allocator.Error || Writer.Error || error{BadPacket})!void {
        var cur: Cursor = .{ .bytes = payload };
        const portal_name = try cur.takeCString();
        const stmt_name = try cur.takeCString();
        const num_param_formats = try cur.takeI16();
        if (num_param_formats < 0) return error.BadPacket;
        for (0..@intCast(num_param_formats)) |_| _ = try cur.takeI16();

        const num_params = try cur.takeI16();
        if (num_params < 0) return error.BadPacket;
        for (0..@intCast(num_params)) |_| {
            const plen = try cur.takeI32();
            if (plen < -1) return error.BadPacket;
            if (plen > 0) try cur.skip(@intCast(plen));
        }

        const num_result_formats = try cur.takeI16();
        if (num_result_formats < 0) return error.BadPacket;
        var wants_binary = false;
        for (0..@intCast(num_result_formats)) |_| {
            const fmt = try cur.takeI16();
            if (fmt != 0) wants_binary = true;
        }
        if (cur.pos != cur.bytes.len) return error.BadPacket;

        if (!std.unicode.utf8ValidateSlice(portal_name) or !std.unicode.utf8ValidateSlice(stmt_name)) {
            return c.failExtended("22021", "invalid byte sequence for encoding \"UTF8\"", null);
        }
        if (num_params > 0) {
            return c.failExtended("0A000", "parameters are not supported yet", null);
        }
        if (wants_binary) {
            return c.failExtended("0A000", "binary wire format is not supported yet", null);
        }

        const stmt = c.statements.get(stmt_name) orelse {
            return c.failExtended("26000", "prepared statement does not exist", null);
        };
        if (portal_name.len > 0 and !c.portals.contains(portal_name) and c.portals.count() >= max_portals) {
            return c.failExtended("53200", "too many open portals in this session", null);
        }

        const owned_query = try c.gpa().dupe(u8, stmt.query);
        errdefer c.gpa().free(owned_query);

        if (c.portals.getPtr(portal_name)) |existing| {
            existing.deinit(c.gpa());
            existing.* = .{ .query = owned_query, .is_empty = stmt.is_empty };
        } else {
            const owned_name = try c.gpa().dupe(u8, portal_name);
            errdefer c.gpa().free(owned_name);
            try c.portals.put(c.gpa(), owned_name, .{ .query = owned_query, .is_empty = stmt.is_empty });
        }
        try writeEmptyFrame(c.writer, '2');
    }

    fn handleDescribe(c: *Connection, payload: []const u8) (Allocator.Error || Writer.Error || error{BadPacket})!void {
        var cur: Cursor = .{ .bytes = payload };
        const kind = try cur.takeByte();
        const name = try cur.takeCString();
        if (cur.pos != cur.bytes.len or (kind != 'S' and kind != 'P')) return error.BadPacket;

        var query: []const u8 = "";
        var is_empty = false;
        if (kind == 'S') {
            const stmt = c.statements.get(name) orelse return c.failExtended("26000", "prepared statement does not exist", null);
            query = stmt.query;
            is_empty = stmt.is_empty;
            var zero_params: [2]u8 = undefined;
            std.mem.writeInt(u16, &zero_params, 0, .big);
            try writeFrame(c.writer, 't', &zero_params);
        } else {
            const portal = c.portals.get(name) orelse return c.failExtended("34000", "portal does not exist", null);
            query = portal.query;
            is_empty = portal.is_empty;
        }

        if (is_empty) {
            try writeEmptyFrame(c.writer, 'n');
            return;
        }

        var arena_state: std.heap.ArenaAllocator = .init(c.gpa());
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        switch (try c.classify(arena, query)) {
            .refused => |r| return c.failExtended(r.code, r.message, null),
            .show_param => |sp| {
                const cols = [_]ColumnSpec{.{ .name = sp.name, .info = .{ .oid = 25, .size = -1, .mod = -1 } }};
                try writeRowDescription(c.gpa(), c.writer, &cols);
            },
            .set_noop, .set_app_name, .reset, .discard, .deallocate => {
                try writeEmptyFrame(c.writer, 'n');
            },
            .engine_sql => {
                const parsed = try sql.parse(arena, query);
                if (parsed.errors.len > 0 or parsed.statements.len == 0) {
                    return c.failExtended("42601", "syntax error in prepared statement", null);
                }
                var out_sink: Writer.Allocating = .init(c.gpa());
                defer out_sink.deinit();
                var err_sink: Writer.Allocating = .init(c.gpa());
                defer err_sink.deinit();

                c.backend.mutex.lockUncancelable(c.backend.io);
                const maybe_cols = blk: {
                    defer c.backend.mutex.unlock(c.backend.io);
                    var session = c.newSession(&out_sink.writer, &err_sink.writer);
                    break :blk try session.describeStatement(arena, query, parsed.statements[0]);
                };
                const cols = maybe_cols orelse {
                    const diag = splitDiagnostic(err_sink.written());
                    return c.failExtended(diag.code, diag.message, diag.detail);
                };
                if (cols.len == 0) {
                    try writeEmptyFrame(c.writer, 'n');
                } else {
                    const specs = try arena.alloc(ColumnSpec, cols.len);
                    for (specs, cols) |*spec, col| spec.* = .{ .name = col.name, .info = typeInfo(col.type) };
                    try writeRowDescription(c.gpa(), c.writer, specs);
                }
            },
        }
    }

    fn handleExecute(c: *Connection, payload: []const u8) (Allocator.Error || Writer.Error || error{BadPacket})!void {
        var cur: Cursor = .{ .bytes = payload };
        const portal_name = try cur.takeCString();
        const max_rows = try cur.takeI32();
        if (cur.pos != cur.bytes.len) return error.BadPacket;

        const portal = c.portals.getPtr(portal_name) orelse {
            return c.failExtended("34000", "portal does not exist", null);
        };
        if (portal.is_empty) {
            portal.finished = true;
            try writeEmptyFrame(c.writer, 'I');
            return;
        }
        if (portal.finished) {
            try writeCommandComplete(c.gpa(), c.writer, portal.completed_tag orelse "");
            return;
        }

        // Duplicate query slice so commands like DISCARD ALL can clear `c.portals` safely
        var arena_state: std.heap.ArenaAllocator = .init(c.gpa());
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const query = try arena.dupe(u8, portal.query);

        switch (try c.classify(arena, query)) {
            .refused => |r| return c.failExtended(r.code, r.message, null),
            .set_noop => |tag| {
                portal.finished = true;
                try writeCommandComplete(c.gpa(), c.writer, tag);
            },
            .set_app_name => |val| {
                portal.finished = true;
                try c.setAppName(val);
                try writeParameterStatus(c.gpa(), c.writer, "application_name", c.app_name);
                try writeCommandComplete(c.gpa(), c.writer, "SET");
            },
            .reset => |reset_app| {
                portal.finished = true;
                if (reset_app) {
                    try c.setAppName("");
                    try writeParameterStatus(c.gpa(), c.writer, "application_name", "");
                }
                try writeCommandComplete(c.gpa(), c.writer, "RESET");
            },
            .discard => |tag| {
                c.clearPortals();
                c.clearStatements();
                try writeCommandComplete(c.gpa(), c.writer, tag);
            },
            .deallocate => |target| {
                portal.finished = true;
                if (target) |name| c.removeStatement(name) else c.clearStatements();
                try writeCommandComplete(c.gpa(), c.writer, "DEALLOCATE");
            },
            .show_param => |sp| {
                portal.finished = true;
                const cells = [_]?[]const u8{sp.value};
                try writeDataRow(c.gpa(), c.writer, &cells);
                try writeCommandComplete(c.gpa(), c.writer, "SHOW");
            },
            .engine_sql => {
                if (max_rows <= 0 and portal.rows == null) {
                    const ok = try c.executeEngineStream(arena, query, false);
                    if (!ok) {
                        c.ignore_until_sync = true;
                        return;
                    }
                    portal.finished = true;
                    return;
                }
                if (portal.rows == null) {
                    const ok = try c.materializePortal(arena, portal, query);
                    if (!ok) {
                        c.ignore_until_sync = true;
                        return;
                    }
                }
                const rows = portal.rows.?;
                const remaining = rows.len - portal.cursor;
                const take = if (max_rows <= 0) remaining else @min(remaining, @as(usize, @intCast(max_rows)));
                for (rows[portal.cursor .. portal.cursor + take]) |row| {
                    const view = try arena.alloc(?[]const u8, row.cells.len);
                    for (view, row.cells) |*dst, src| dst.* = src;
                    try writeDataRow(c.gpa(), c.writer, view);
                }
                portal.cursor += take;
                if (portal.cursor < rows.len) {
                    try writeEmptyFrame(c.writer, 's');
                } else {
                    portal.finished = true;
                    try writeCommandComplete(c.gpa(), c.writer, portal.completed_tag orelse "SELECT 0");
                }
            },
        }
    }

    fn handleClose(c: *Connection, payload: []const u8) (Writer.Error || error{BadPacket})!void {
        var cur: Cursor = .{ .bytes = payload };
        const kind = try cur.takeByte();
        const name = try cur.takeCString();
        if (cur.pos != cur.bytes.len or (kind != 'S' and kind != 'P')) return error.BadPacket;

        if (kind == 'S') c.removeStatement(name) else c.removePortal(name);
        try writeEmptyFrame(c.writer, '3');
    }

    fn newSession(c: *const Connection, out: *Writer, err: *Writer) Session {
        return .{
            .gpa = c.gpa(),
            .io = c.backend.io,
            .environ = c.backend.environ,
            .out = out,
            .err = err,
            .out_is_terminal = false,
            .err_is_terminal = false,
            .interactive = false,
            .format = .json,
            .max_rows = 0,
            .threads = 1,
            .engine = c.backend.engine,
            .cache = c.backend.cache,
            .memory_limit = c.backend.memory_limit,
        };
    }

    fn executeEngineStream(c: *Connection, arena: Allocator, source: []const u8, emit_row_desc: bool) (Allocator.Error || Writer.Error)!bool {
        const parsed = try sql.parse(arena, source);
        if (parsed.errors.len > 0) {
            var err_out: Writer.Allocating = .init(c.gpa());
            defer err_out.deinit();
            try formatSqlError(c.gpa(), source, parsed.errors[0], &err_out.writer);
            const diag = splitDiagnostic(err_out.written());
            try writeError(c.gpa(), c.writer, "ERROR", diag.code, diag.message, diag.detail);
            return false;
        }
        if (parsed.statements.len == 0) {
            try writeEmptyFrame(c.writer, 'I');
            return true;
        }

        var out_sink: Writer.Allocating = .init(c.gpa());
        defer out_sink.deinit();
        var err_sink: Writer.Allocating = .init(c.gpa());
        defer err_sink.deinit();

        var stream_ctx: StreamSink = .{
            .gpa = c.gpa(),
            .writer = c.writer,
            .emit_row_desc = emit_row_desc,
        };

        c.backend.mutex.lockUncancelable(c.backend.io);
        const result = blk: {
            defer c.backend.mutex.unlock(c.backend.io);
            var session = c.newSession(&out_sink.writer, &err_sink.writer);
            break :blk session.executeWire(arena, source, parsed.statements[0], stream_ctx.sink());
        };
        const maybe_tag = result catch |err| switch (err) {
            error.SinkFailed => return if (stream_ctx.oom) error.OutOfMemory else error.WriteFailed,
            error.WriteFailed => return error.OutOfMemory,
        };
        const wire_tag = maybe_tag orelse {
            const diag = splitDiagnostic(err_sink.written());
            try writeError(c.gpa(), c.writer, "ERROR", diag.code, diag.message, diag.detail);
            return false;
        };

        var tag_buf: [64]u8 = undefined;
        try writeCommandComplete(c.gpa(), c.writer, commandTagText(&tag_buf, wire_tag));
        return true;
    }

    fn materializePortal(c: *Connection, arena: Allocator, portal: *Portal, source: []const u8) (Allocator.Error || Writer.Error)!bool {
        const parsed = try sql.parse(arena, source);
        if (parsed.errors.len > 0 or parsed.statements.len == 0) {
            try writeError(c.gpa(), c.writer, "ERROR", "42601", "syntax error in portal query", null);
            return false;
        }

        var out_sink: Writer.Allocating = .init(c.gpa());
        defer out_sink.deinit();
        var err_sink: Writer.Allocating = .init(c.gpa());
        defer err_sink.deinit();

        var collector: CollectSink = .{ .gpa = c.gpa() };
        errdefer collector.deinit();

        c.backend.mutex.lockUncancelable(c.backend.io);
        const result = blk: {
            defer c.backend.mutex.unlock(c.backend.io);
            var session = c.newSession(&out_sink.writer, &err_sink.writer);
            break :blk session.executeWire(arena, source, parsed.statements[0], collector.sink());
        };
        const maybe_tag = result catch |err| switch (err) {
            error.SinkFailed, error.WriteFailed => {
                collector.deinit();
                return error.OutOfMemory;
            },
        };
        const wire_tag = maybe_tag orelse {
            collector.deinit();
            const diag = splitDiagnostic(err_sink.written());
            try writeError(c.gpa(), c.writer, "ERROR", diag.code, diag.message, diag.detail);
            return false;
        };

        var tag_buf: [64]u8 = undefined;
        const tag_copy = try c.gpa().dupe(u8, commandTagText(&tag_buf, wire_tag));
        errdefer c.gpa().free(tag_copy);
        portal.rows = try collector.rows.toOwnedSlice(c.gpa());
        portal.completed_tag = tag_copy;
        portal.cursor = 0;
        return true;
    }

    const Classification = union(enum) {
        refused: struct { code: []const u8, message: []const u8 },
        set_noop: []const u8,
        set_app_name: []const u8,
        reset: bool,
        discard: []const u8,
        deallocate: ?[]const u8,
        show_param: struct { name: []const u8, value: []const u8 },
        engine_sql,
    };

    fn classify(c: *const Connection, arena: Allocator, source: []const u8) Allocator.Error!Classification {
        if (hasParameterToken(source)) {
            return .{ .refused = .{ .code = "0A000", .message = "parameters are not supported yet" } };
        }
        var lex: sql.token.Lexer = .{ .s = source };
        const t0 = lex.next() catch return .engine_sql;
        if (t0.kind != .word) return .engine_sql;
        const w0 = t0.text(source);

        for ([_][]const u8{ "begin", "start", "commit", "end", "rollback", "savepoint", "release" }) |kw| {
            if (std.ascii.eqlIgnoreCase(w0, kw)) {
                return .{ .refused = .{ .code = "0A000", .message = "transactions are not supported yet" } };
            }
        }
        if (std.ascii.eqlIgnoreCase(w0, "copy")) {
            return .{ .refused = .{ .code = "0A000", .message = "COPY is not supported yet" } };
        }
        if (std.ascii.eqlIgnoreCase(w0, "prepare")) {
            return .{ .refused = .{ .code = "0A000", .message = "SQL PREPARE is not supported yet" } };
        }
        if (std.ascii.eqlIgnoreCase(w0, "set")) {
            return classifySet(arena, source, &lex);
        }
        if (std.ascii.eqlIgnoreCase(w0, "reset")) {
            const t1 = lex.next() catch return .{ .reset = false };
            const name = tokenName(t1, source) orelse return .{ .reset = false };
            const reset_app = std.ascii.eqlIgnoreCase(name, "all") or std.ascii.eqlIgnoreCase(name, "application_name");
            return .{ .reset = reset_app };
        }
        if (std.ascii.eqlIgnoreCase(w0, "discard")) {
            const t1 = lex.next() catch return .{ .discard = "DISCARD" };
            const sub = tokenName(t1, source) orelse return .{ .discard = "DISCARD" };
            if (std.ascii.eqlIgnoreCase(sub, "all")) return .{ .discard = "DISCARD ALL" };
            if (std.ascii.eqlIgnoreCase(sub, "plans")) return .{ .discard = "DISCARD PLANS" };
            return .{ .discard = "DISCARD" };
        }
        if (std.ascii.eqlIgnoreCase(w0, "deallocate")) {
            var tok = lex.next() catch return .{ .deallocate = null };
            if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text(source), "prepare")) {
                tok = lex.next() catch return .{ .deallocate = null };
            }
            const name = tokenName(tok, source) orelse return .{ .deallocate = null };
            if (std.ascii.eqlIgnoreCase(name, "all")) return .{ .deallocate = null };
            return .{ .deallocate = try unquoteIdent(arena, tok, source) };
        }
        if (std.ascii.eqlIgnoreCase(w0, "show")) {
            const t1 = lex.next() catch return .engine_sql;
            if (t1.kind == .word and std.ascii.eqlIgnoreCase(t1.text(source), "tables")) {
                return .engine_sql;
            }
            return c.classifyShow(arena, source, t1, &lex);
        }
        return .engine_sql;
    }

    fn classifyShow(c: *const Connection, arena: Allocator, source: []const u8, first: sql.token.Token, lex: *sql.token.Lexer) Allocator.Error!Classification {
        var raw_name = tokenName(first, source) orelse return .{ .refused = .{ .code = "0A000", .message = "this SHOW command is not supported yet" } };
        if (std.ascii.eqlIgnoreCase(raw_name, "time")) {
            const t2 = lex.next() catch return .{ .refused = .{ .code = "0A000", .message = "SHOW TIME is not supported yet" } };
            if (t2.kind == .word and std.ascii.eqlIgnoreCase(t2.text(source), "zone")) {
                return .{ .show_param = .{ .name = "TimeZone", .value = "UTC" } };
            }
        }
        raw_name = try unquoteIdent(arena, first, source);
        const table = [_]struct { key: []const u8, col: []const u8, val: []const u8 }{
            .{ .key = "server_version", .col = "server_version", .val = "16.0" },
            .{ .key = "server_version_num", .col = "server_version_num", .val = "160000" },
            .{ .key = "server_encoding", .col = "server_encoding", .val = "UTF8" },
            .{ .key = "client_encoding", .col = "client_encoding", .val = "UTF8" },
            .{ .key = "timezone", .col = "TimeZone", .val = "UTC" },
            .{ .key = "datestyle", .col = "DateStyle", .val = "ISO, MDY" },
            .{ .key = "standard_conforming_strings", .col = "standard_conforming_strings", .val = "on" },
            .{ .key = "integer_datetimes", .col = "integer_datetimes", .val = "on" },
            .{ .key = "transaction_isolation", .col = "transaction_isolation", .val = "read committed" },
            .{ .key = "default_transaction_isolation", .col = "default_transaction_isolation", .val = "read committed" },
            .{ .key = "transaction_read_only", .col = "transaction_read_only", .val = "off" },
            .{ .key = "default_transaction_read_only", .col = "default_transaction_read_only", .val = "off" },
            .{ .key = "is_superuser", .col = "is_superuser", .val = "on" },
            .{ .key = "session_authorization", .col = "session_authorization", .val = "scalake" },
            .{ .key = "max_identifier_length", .col = "max_identifier_length", .val = "63" },
            .{ .key = "search_path", .col = "search_path", .val = "main" },
            .{ .key = "bytea_output", .col = "bytea_output", .val = "hex" },
        };
        for (table) |entry| {
            if (std.ascii.eqlIgnoreCase(raw_name, entry.key)) {
                return .{ .show_param = .{ .name = entry.col, .value = entry.val } };
            }
        }
        if (std.ascii.eqlIgnoreCase(raw_name, "application_name")) {
            return .{ .show_param = .{ .name = "application_name", .value = c.app_name } };
        }
        return .{ .refused = .{
            .code = "0A000",
            .message = try std.fmt.allocPrint(arena, "SHOW {s} is not supported yet", .{raw_name}),
        } };
    }
};

fn classifySet(arena: Allocator, source: []const u8, lex: *sql.token.Lexer) Allocator.Error!Connection.Classification {
    var tok = lex.next() catch return .{ .refused = .{ .code = "42601", .message = "SET needs a parameter name" } };
    if (tok.kind == .word and (std.ascii.eqlIgnoreCase(tok.text(source), "session") or std.ascii.eqlIgnoreCase(tok.text(source), "local"))) {
        tok = lex.next() catch return .{ .refused = .{ .code = "42601", .message = "SET needs a parameter name" } };
    }
    if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text(source), "transaction")) {
        return .{ .refused = .{ .code = "0A000", .message = "transactions are not supported yet" } };
    }

    var param_name: []const u8 = undefined;
    var next_tok: sql.token.Token = undefined;
    if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text(source), "time")) {
        const z = lex.next() catch return .{ .refused = .{ .code = "42601", .message = "expected ZONE after SET TIME" } };
        if (z.kind != .word or !std.ascii.eqlIgnoreCase(z.text(source), "zone")) {
            return .{ .refused = .{ .code = "42601", .message = "expected ZONE after SET TIME" } };
        }
        param_name = "timezone";
        next_tok = lex.next() catch return .{ .refused = .{ .code = "42601", .message = "SET TIME ZONE needs a value" } };
    } else if (tok.kind == .word and std.ascii.eqlIgnoreCase(tok.text(source), "names")) {
        param_name = "client_encoding";
        next_tok = lex.next() catch return .{ .set_noop = "SET" };
    } else {
        if (tokenName(tok, source) == null) return .{ .refused = .{ .code = "42601", .message = "SET needs a parameter name" } };
        param_name = try unquoteIdent(arena, tok, source);
        const sep = lex.next() catch return .{ .refused = .{ .code = "42601", .message = "SET needs a value" } };
        if (sep.kind == .@"=" or (sep.kind == .word and std.ascii.eqlIgnoreCase(sep.text(source), "to"))) {
            next_tok = lex.next() catch return .{ .refused = .{ .code = "42601", .message = "SET needs a value" } };
        } else {
            next_tok = sep;
        }
    }

    if (next_tok.kind == .end) return .{ .refused = .{ .code = "42601", .message = "SET needs a value" } };
    const raw_tail = std.mem.trim(u8, source[next_tok.span.start..], " \t\r\n");
    const val = try parseSetValue(arena, next_tok, raw_tail);

    if (std.ascii.eqlIgnoreCase(param_name, "client_encoding")) {
        if (std.ascii.eqlIgnoreCase(val, "default") or isSupportedEncoding(val)) return .{ .set_noop = "SET" };
        return .{ .refused = .{ .code = "0A000", .message = "only UTF8 client_encoding is supported" } };
    }
    if (std.ascii.eqlIgnoreCase(param_name, "timezone")) {
        if (std.ascii.eqlIgnoreCase(val, "default") or isSupportedTimezone(val)) return .{ .set_noop = "SET" };
        return .{ .refused = .{ .code = "0A000", .message = "only UTC TimeZone is supported yet" } };
    }
    if (std.ascii.eqlIgnoreCase(param_name, "bytea_output")) {
        if (std.ascii.eqlIgnoreCase(val, "default") or std.ascii.eqlIgnoreCase(val, "hex")) return .{ .set_noop = "SET" };
        return .{ .refused = .{ .code = "0A000", .message = "only hex bytea_output is supported yet" } };
    }
    if (std.ascii.eqlIgnoreCase(param_name, "application_name")) {
        return .{ .set_app_name = if (std.ascii.eqlIgnoreCase(val, "default")) "" else val };
    }

    const allowed = [_][]const u8{
        "extra_float_digits",
        "datestyle",
        "standard_conforming_strings",
        "search_path",
        "intervalstyle",
        "lock_timeout",
        "statement_timeout",
        "idle_in_transaction_session_timeout",
        "idle_session_timeout",
        "check_function_bodies",
        "client_min_messages",
        "row_security",
        "default_transaction_read_only",
        "default_transaction_isolation",
        "synchronize_seqscans",
        "lc_monetary",
        "lc_numeric",
        "lc_time",
        "xmloption",
    };
    for (allowed) |ok_name| {
        if (std.ascii.eqlIgnoreCase(param_name, ok_name)) return .{ .set_noop = "SET" };
    }
    return .{ .refused = .{
        .code = "0A000",
        .message = try std.fmt.allocPrint(arena, "SET {s} is not supported yet", .{param_name}),
    } };
}

fn parseSetValue(arena: Allocator, first: sql.token.Token, raw_tail: []const u8) Allocator.Error![]const u8 {
    if (first.kind == .string and first.span.end - first.span.start == raw_tail.len and raw_tail.len >= 2) {
        const inner = raw_tail[1 .. raw_tail.len - 1];
        if (std.mem.indexOf(u8, inner, "''") == null) return inner;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < inner.len) : (i += 1) {
            try out.append(arena, inner[i]);
            if (inner[i] == '\'' and i + 1 < inner.len and inner[i + 1] == '\'') i += 1;
        }
        return out.items;
    }
    return raw_tail;
}

fn tokenName(tok: sql.token.Token, source: []const u8) ?[]const u8 {
    return switch (tok.kind) {
        .word, .quoted_name => tok.text(source),
        else => null,
    };
}

fn unquoteIdent(arena: Allocator, tok: sql.token.Token, source: []const u8) Allocator.Error![]const u8 {
    const raw = tok.text(source);
    if (tok.kind != .quoted_name or raw.len < 2) return raw;
    const quote = raw[0];
    const inner = raw[1 .. raw.len - 1];
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < inner.len) : (i += 1) {
        try out.append(arena, inner[i]);
        if (inner[i] == quote and i + 1 < inner.len and inner[i + 1] == quote) i += 1;
    }
    return out.items;
}

fn isSupportedEncoding(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n'\"");
    for ([_][]const u8{ "UTF8", "UTF-8", "UNICODE" }) |ok| {
        if (std.ascii.eqlIgnoreCase(trimmed, ok)) return true;
    }
    return false;
}

fn isSupportedTimezone(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n'\"");
    for ([_][]const u8{ "UTC", "Etc/UTC", "Etc/UCT", "Etc/GMT", "GMT", "UCT", "Z", "+00", "+00:00", "-00:00", "00:00" }) |ok| {
        if (std.ascii.eqlIgnoreCase(trimmed, ok)) return true;
    }
    return false;
}

fn hasParameterToken(source: []const u8) bool {
    var lex: sql.token.Lexer = .{ .s = source };
    while (true) {
        const tok = lex.next() catch return false;
        if (tok.kind == .parameter) return true;
        if (tok.kind == .end) return false;
    }
}

fn splitStatements(arena: Allocator, source: []const u8) Allocator.Error![][]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var lex: sql.token.Lexer = .{ .s = source };
    var seg_start: usize = 0;
    var has_tokens = false;
    while (true) {
        const tok = lex.next() catch {
            try list.append(arena, source[seg_start..]);
            break;
        };
        if (tok.kind == .@";") {
            if (has_tokens) {
                try list.append(arena, source[seg_start..tok.span.start]);
                has_tokens = false;
            }
            seg_start = tok.span.end;
        } else if (tok.kind == .end) {
            if (has_tokens) try list.append(arena, source[seg_start..]);
            break;
        } else {
            has_tokens = true;
        }
    }
    return list.toOwnedSlice(arena);
}

fn commandTagText(buf: *[64]u8, tag: Session.WireTag) []const u8 {
    return switch (tag) {
        .select => |n| std.fmt.bufPrint(buf, "SELECT {d}", .{n}) catch "SELECT 0",
        .explain => |n| std.fmt.bufPrint(buf, "SELECT {d}", .{n}) catch "SELECT 0",
        .insert => |n| std.fmt.bufPrint(buf, "INSERT 0 {d}", .{n}) catch "INSERT 0 0",
        .create_table => "CREATE TABLE",
        .update => "UPDATE 0",
        .delete => "DELETE 0",
        .merge => "MERGE 0",
        .create_view => "CREATE VIEW",
        .drop_view => "DROP VIEW",
        .alter_table => "ALTER TABLE",
        .optimize => "OPTIMIZE",
    };
}

const StreamSink = struct {
    gpa: Allocator,
    writer: *Writer,
    emit_row_desc: bool,
    oom: bool = false,

    fn sink(self: *StreamSink) Session.WireSink {
        return .{
            .ctx = self,
            .onColumns = onColumns,
            .onBatch = onBatch,
            .onExplainLine = onExplainLine,
        };
    }

    fn onColumns(ctx: *anyopaque, columns: []const plan.logical.Column) error{SinkFailed}!void {
        const self: *StreamSink = @ptrCast(@alignCast(ctx));
        if (!self.emit_row_desc) return;
        const specs = self.gpa.alloc(ColumnSpec, columns.len) catch {
            self.oom = true;
            return error.SinkFailed;
        };
        defer self.gpa.free(specs);
        for (specs, columns) |*spec, col| spec.* = .{ .name = col.name, .info = typeInfo(col.type) };
        writeRowDescription(self.gpa, self.writer, specs) catch |err| switch (err) {
            error.OutOfMemory => {
                self.oom = true;
                return error.SinkFailed;
            },
            error.WriteFailed => return error.SinkFailed,
        };
    }

    fn onBatch(ctx: *anyopaque, columns: []const plan.logical.Column, batch: *const columnar.Batch) error{SinkFailed}!void {
        const self: *StreamSink = @ptrCast(@alignCast(ctx));
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const cells = self.gpa.alloc(?[]const u8, columns.len) catch {
            self.oom = true;
            return error.SinkFailed;
        };
        defer self.gpa.free(cells);

        for (0..batch.length) |row| {
            for (batch.columns, columns, cells) |array, col, *cell| {
                const value = array.get(arena, row) catch {
                    self.oom = true;
                    return error.SinkFailed;
                };
                if (value == .null) {
                    cell.* = null;
                } else {
                    var val_out: Writer.Allocating = .init(arena);
                    encodeValueText(arena, &val_out.writer, value, col.type) catch {
                        self.oom = true;
                        return error.SinkFailed;
                    };
                    cell.* = val_out.written();
                }
            }
            writeDataRow(self.gpa, self.writer, cells) catch |err| switch (err) {
                error.OutOfMemory => {
                    self.oom = true;
                    return error.SinkFailed;
                },
                error.WriteFailed => return error.SinkFailed,
            };
            _ = scratch.reset(.retain_capacity);
        }
    }

    fn onExplainLine(ctx: *anyopaque, line: []const u8) error{SinkFailed}!void {
        const self: *StreamSink = @ptrCast(@alignCast(ctx));
        const cells = [_]?[]const u8{line};
        writeDataRow(self.gpa, self.writer, &cells) catch |err| switch (err) {
            error.OutOfMemory => {
                self.oom = true;
                return error.SinkFailed;
            },
            error.WriteFailed => return error.SinkFailed,
        };
    }
};

const CollectSink = struct {
    gpa: Allocator,
    rows: std.ArrayList(MaterializedRow) = .empty,

    fn deinit(self: *CollectSink) void {
        for (self.rows.items) |*r| r.deinit(self.gpa);
        self.rows.deinit(self.gpa);
    }

    fn sink(self: *CollectSink) Session.WireSink {
        return .{
            .ctx = self,
            .onColumns = onColumns,
            .onBatch = onBatch,
            .onExplainLine = onExplainLine,
        };
    }

    fn onColumns(_: *anyopaque, _: []const plan.logical.Column) error{SinkFailed}!void {}

    fn onBatch(ctx: *anyopaque, columns: []const plan.logical.Column, batch: *const columnar.Batch) error{SinkFailed}!void {
        const self: *CollectSink = @ptrCast(@alignCast(ctx));
        var scratch: std.heap.ArenaAllocator = .init(self.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();

        for (0..batch.length) |row| {
            const cells = self.gpa.alloc(?[]u8, columns.len) catch return error.SinkFailed;
            var filled: usize = 0;
            errdefer {
                for (cells[0..filled]) |cell| if (cell) |b| self.gpa.free(b);
                self.gpa.free(cells);
            }
            for (batch.columns, columns, cells) |array, col, *cell| {
                const value = array.get(arena, row) catch return error.SinkFailed;
                if (value == .null) {
                    cell.* = null;
                } else {
                    var val_out: Writer.Allocating = .init(self.gpa);
                    errdefer val_out.deinit();
                    encodeValueText(arena, &val_out.writer, value, col.type) catch return error.SinkFailed;
                    cell.* = val_out.toOwnedSlice() catch return error.SinkFailed;
                }
                filled += 1;
            }
            self.rows.append(self.gpa, .{ .cells = cells }) catch return error.SinkFailed;
            _ = scratch.reset(.retain_capacity);
        }
    }

    fn onExplainLine(ctx: *anyopaque, line: []const u8) error{SinkFailed}!void {
        const self: *CollectSink = @ptrCast(@alignCast(ctx));
        const cells = self.gpa.alloc(?[]u8, 1) catch return error.SinkFailed;
        errdefer self.gpa.free(cells);
        cells[0] = self.gpa.dupe(u8, line) catch return error.SinkFailed;
        errdefer self.gpa.free(cells[0].?);
        self.rows.append(self.gpa, .{ .cells = cells }) catch return error.SinkFailed;
    }
};

const Diagnostic = struct {
    code: []const u8,
    message: []const u8,
    detail: ?[]const u8,
};

fn formatSqlError(gpa: Allocator, source: []const u8, e: sql.Error, out: *Writer) Writer.Error!void {
    if (e.span.end == 0) {
        try out.print("Error: {s}", .{e.message});
        return;
    }
    var text: Writer.Allocating = .init(gpa);
    defer text.deinit();
    e.write(source, &text.writer) catch {};
    try out.print("Error at {s}", .{text.written()});
}

fn splitDiagnostic(raw: []const u8) Diagnostic {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .{ .code = "42000", .message = "query failed", .detail = null };

    const code = sqlStateOf(trimmed);
    const nl = std.mem.indexOfScalar(u8, trimmed, '\n');
    var first = if (nl) |idx| trimmed[0..idx] else trimmed;
    if (std.mem.startsWith(u8, first, "Error: ")) {
        first = first["Error: ".len..];
    } else if (std.mem.startsWith(u8, first, "Error ")) {
        first = first["Error ".len..];
    }
    const detail: ?[]const u8 = if (nl) |idx| blk: {
        const rest = std.mem.trimEnd(u8, trimmed[idx + 1 ..], " \t\r\n");
        break :blk if (rest.len > 0) rest else null;
    } else null;
    return .{ .code = code, .message = first, .detail = detail };
}

fn sqlStateOf(msg: []const u8) []const u8 {
    if (std.mem.indexOf(u8, msg, "out of memory") != null) return "53200";
    if (std.mem.indexOf(u8, msg, "Cancelled after") != null) return "57014";
    for ([_][]const u8{ "not supported yet", "can run yet", "cannot be compacted yet", "cannot run this query" }) |needle| {
        if (std.mem.indexOf(u8, msg, needle) != null) return "0A000";
    }
    for ([_][]const u8{ "there is no table", "there is no view", "no such table" }) |needle| {
        if (std.mem.indexOf(u8, msg, needle) != null) return "42P01";
    }
    for ([_][]const u8{ "already exists", "has this name" }) |needle| {
        if (std.mem.indexOf(u8, msg, needle) != null) return "42P07";
    }
    for ([_][]const u8{ "there is no column", "no column" }) |needle| {
        if (std.mem.indexOf(u8, msg, needle) != null) return "42703";
    }
    for ([_][]const u8{ "expected ", "unexpected", "never closed", "has no meaning in SQL" }) |needle| {
        if (std.mem.indexOf(u8, msg, needle) != null) return "42601";
    }
    return "42000";
}

fn writeFrame(w: *Writer, tag: u8, payload: []const u8) Writer.Error!void {
    var header: [5]u8 = undefined;
    header[0] = tag;
    std.mem.writeInt(u32, header[1..5], @intCast(4 + payload.len), .big);
    try w.writeAll(&header);
    try w.writeAll(payload);
}

fn writeEmptyFrame(w: *Writer, tag: u8) Writer.Error!void {
    try writeFrame(w, tag, &.{});
}

fn writeCStringSanitized(w: *Writer, text: []const u8) Writer.Error!void {
    for (text) |b| try w.writeByte(if (b == 0) '?' else b);
    try w.writeByte(0);
}

fn writeError(gpa: Allocator, w: *Writer, severity: []const u8, code: []const u8, message: []const u8, detail: ?[]const u8) Writer.Error!void {
    var buf: Writer.Allocating = .init(gpa);
    defer buf.deinit();
    const bw = &buf.writer;
    bw.writeByte('S') catch return error.WriteFailed;
    writeCStringSanitized(bw, severity) catch return error.WriteFailed;
    bw.writeByte('V') catch return error.WriteFailed;
    writeCStringSanitized(bw, severity) catch return error.WriteFailed;
    bw.writeByte('C') catch return error.WriteFailed;
    writeCStringSanitized(bw, code) catch return error.WriteFailed;
    bw.writeByte('M') catch return error.WriteFailed;
    writeCStringSanitized(bw, message) catch return error.WriteFailed;
    if (detail) |d| {
        bw.writeByte('D') catch return error.WriteFailed;
        writeCStringSanitized(bw, d) catch return error.WriteFailed;
    }
    bw.writeByte(0) catch return error.WriteFailed;
    try writeFrame(w, 'E', buf.written());
}

fn writeParameterStatus(gpa: Allocator, w: *Writer, name: []const u8, value: []const u8) Writer.Error!void {
    var buf: Writer.Allocating = .init(gpa);
    defer buf.deinit();
    writeCStringSanitized(&buf.writer, name) catch return error.WriteFailed;
    writeCStringSanitized(&buf.writer, value) catch return error.WriteFailed;
    try writeFrame(w, 'S', buf.written());
}

fn writeReady(w: *Writer) Writer.Error!void {
    try writeFrame(w, 'Z', "I");
}

fn writeCommandComplete(gpa: Allocator, w: *Writer, tag: []const u8) Writer.Error!void {
    var buf: Writer.Allocating = .init(gpa);
    defer buf.deinit();
    writeCStringSanitized(&buf.writer, tag) catch return error.WriteFailed;
    try writeFrame(w, 'C', buf.written());
}

fn writeRowDescription(gpa: Allocator, w: *Writer, columns: []const ColumnSpec) (Allocator.Error || Writer.Error)!void {
    var buf: Writer.Allocating = .init(gpa);
    defer buf.deinit();
    const bw = &buf.writer;
    var count_bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &count_bytes, @intCast(@min(columns.len, std.math.maxInt(i16))), .big);
    bw.writeAll(&count_bytes) catch return error.OutOfMemory;
    for (columns[0..@min(columns.len, std.math.maxInt(i16))]) |col| {
        writeCStringSanitized(bw, col.name) catch return error.OutOfMemory;
        var meta: [18]u8 = undefined;
        std.mem.writeInt(u32, meta[0..4], 0, .big); // table OID
        std.mem.writeInt(i16, meta[4..6], 0, .big); // column attr number
        std.mem.writeInt(u32, meta[6..10], col.info.oid, .big);
        std.mem.writeInt(i16, meta[10..12], col.info.size, .big);
        std.mem.writeInt(i32, meta[12..16], col.info.mod, .big);
        std.mem.writeInt(i16, meta[16..18], 0, .big); // text format
        bw.writeAll(&meta) catch return error.OutOfMemory;
    }
    try writeFrame(w, 'T', buf.written());
}

fn writeDataRow(gpa: Allocator, w: *Writer, cells: []const ?[]const u8) (Allocator.Error || Writer.Error)!void {
    var buf: Writer.Allocating = .init(gpa);
    defer buf.deinit();
    const bw = &buf.writer;
    var count_bytes: [2]u8 = undefined;
    std.mem.writeInt(i16, &count_bytes, @intCast(@min(cells.len, std.math.maxInt(i16))), .big);
    bw.writeAll(&count_bytes) catch return error.OutOfMemory;
    for (cells[0..@min(cells.len, std.math.maxInt(i16))]) |cell| {
        var len_bytes: [4]u8 = undefined;
        if (cell) |bytes| {
            std.mem.writeInt(i32, &len_bytes, @intCast(bytes.len), .big);
            bw.writeAll(&len_bytes) catch return error.OutOfMemory;
            bw.writeAll(bytes) catch return error.OutOfMemory;
        } else {
            std.mem.writeInt(i32, &len_bytes, -1, .big);
            bw.writeAll(&len_bytes) catch return error.OutOfMemory;
        }
    }
    try writeFrame(w, 'D', buf.written());
}

const Cursor = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn takeByte(c: *Cursor) error{BadPacket}!u8 {
        if (c.pos >= c.bytes.len) return error.BadPacket;
        const b = c.bytes[c.pos];
        c.pos += 1;
        return b;
    }

    fn takeI16(c: *Cursor) error{BadPacket}!i16 {
        if (c.pos + 2 > c.bytes.len) return error.BadPacket;
        const v = std.mem.readInt(i16, c.bytes[c.pos..][0..2], .big);
        c.pos += 2;
        return v;
    }

    fn takeI32(c: *Cursor) error{BadPacket}!i32 {
        if (c.pos + 4 > c.bytes.len) return error.BadPacket;
        const v = std.mem.readInt(i32, c.bytes[c.pos..][0..4], .big);
        c.pos += 4;
        return v;
    }

    fn takeU32(c: *Cursor) error{BadPacket}!u32 {
        if (c.pos + 4 > c.bytes.len) return error.BadPacket;
        const v = std.mem.readInt(u32, c.bytes[c.pos..][0..4], .big);
        c.pos += 4;
        return v;
    }

    fn takeCString(c: *Cursor) error{BadPacket}![]const u8 {
        const end = std.mem.indexOfScalarPos(u8, c.bytes, c.pos, 0) orelse return error.BadPacket;
        const s = c.bytes[c.pos..end];
        c.pos = end + 1;
        return s;
    }

    fn skip(c: *Cursor, n: usize) error{BadPacket}!void {
        if (n > c.bytes.len - c.pos) return error.BadPacket;
        c.pos += n;
    }
};

// Tests

fn testAuthorize(ctx: *anyopaque, token: []const u8) bool {
    const expected: *const []const u8 = @ptrCast(@alignCast(ctx));
    return std.mem.eql(u8, token, expected.*);
}

fn appendTestU32(list: *std.ArrayList(u8), gpa: Allocator, v: u32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, v, .big);
    try list.appendSlice(gpa, &b);
}

fn appendTestI16(list: *std.ArrayList(u8), gpa: Allocator, v: i16) !void {
    var b: [2]u8 = undefined;
    std.mem.writeInt(i16, &b, v, .big);
    try list.appendSlice(gpa, &b);
}

fn appendTestI32(list: *std.ArrayList(u8), gpa: Allocator, v: i32) !void {
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, v, .big);
    try list.appendSlice(gpa, &b);
}

fn appendTestFrame(list: *std.ArrayList(u8), gpa: Allocator, tag: u8, body: []const u8) !void {
    try list.append(gpa, tag);
    try appendTestU32(list, gpa, @intCast(4 + body.len));
    try list.appendSlice(gpa, body);
}

fn appendTestStartup(list: *std.ArrayList(u8), gpa: Allocator, params: []const u8) !void {
    try appendTestU32(list, gpa, @intCast(8 + params.len));
    try appendTestU32(list, gpa, protocol_v3);
    try list.appendSlice(gpa, params);
}

test "type OIDs and text encoding preserve NULL vs empty string, bytea, NaN and JSON" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqual(@as(u32, 16), typeInfo(.boolean).oid);
    try std.testing.expectEqual(@as(u32, 23), typeInfo(.int32).oid);
    try std.testing.expectEqual(@as(u32, 20), typeInfo(.int64).oid);
    try std.testing.expectEqual(@as(u32, 1700), typeInfo(.uint64).oid);
    try std.testing.expectEqual(@as(u32, 17), typeInfo(.binary).oid);
    try std.testing.expectEqual(@as(u32, 114), typeInfo(.{ .list = &.{ .element = .int32 } }).oid);

    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();

    try encodeValueText(arena, &out.writer, .{ .boolean = true }, .boolean);
    try std.testing.expectEqualStrings("t", out.written());
    out.clearRetainingCapacity();

    try encodeValueText(arena, &out.writer, .{ .bytes = &.{ 0x00, 0xab, 0xff } }, .binary);
    try std.testing.expectEqualStrings("\\x00abff", out.written());
    out.clearRetainingCapacity();

    try encodeValueText(arena, &out.writer, .{ .float = std.math.nan(f64) }, .float64);
    try std.testing.expectEqualStrings("NaN", out.written());
    out.clearRetainingCapacity();

    try encodeValueText(arena, &out.writer, .{ .float = -std.math.inf(f64) }, .float64);
    try std.testing.expectEqualStrings("-Infinity", out.written());
    out.clearRetainingCapacity();

    try encodeValueText(arena, &out.writer, .{ .items = &.{ .{ .int = 1 }, .{ .int = 2 } } }, .{ .list = &.{ .element = .int32 } });
    try std.testing.expectEqualStrings("[1,2]", out.written());
    out.clearRetainingCapacity();

    // Row framing differentiates SQL NULL (-1) from empty string (0)
    var row_buf: Writer.Allocating = .init(gpa);
    defer row_buf.deinit();
    try writeDataRow(gpa, &row_buf.writer, &.{ null, "" });
    const raw = row_buf.written();
    try std.testing.expectEqual(@as(u8, 'D'), raw[0]);
    try std.testing.expectEqual(@as(i16, 2), std.mem.readInt(i16, raw[5..7], .big));
    try std.testing.expectEqual(@as(i32, -1), std.mem.readInt(i32, raw[7..11], .big));
    try std.testing.expectEqual(@as(i32, 0), std.mem.readInt(i32, raw[11..15], .big));
}

test "extended query portal suspension, recovery on Sync, and named refusals" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var mutex: Io.Mutex = .init;
    var secret: []const u8 = "valid-session-secret";
    const backend: Backend = .{
        .gpa = gpa,
        .io = std.testing.io,
        .environ = &env,
        .mutex = &mutex,
        .auth_ctx = @ptrCast(&secret),
        .authorize = testAuthorize,
    };

    var input_bytes: std.ArrayList(u8) = .empty;
    defer input_bytes.deinit(gpa);

    // Startup + cleartext password
    try appendTestStartup(&input_bytes, gpa, "user\x00eva\x00database\x00scalake\x00\x00");
    try appendTestFrame(&input_bytes, gpa, 'p', "valid-session-secret\x00");

    // Simple Query: BEGIN refused with 0A000
    try appendTestFrame(&input_bytes, gpa, 'Q', "BEGIN\x00");

    // Extended Query pipeline: Parse/Bind/Describe/Execute(max_rows=1)/Execute(max_rows=5)/Sync
    {
        var parse_body: std.ArrayList(u8) = .empty;
        defer parse_body.deinit(gpa);
        try parse_body.appendSlice(gpa, "s1\x00SELECT x FROM (VALUES (10), (20)) AS t(x) ORDER BY x\x00");
        try appendTestI16(&parse_body, gpa, 0);
        try appendTestFrame(&input_bytes, gpa, 'P', parse_body.items);

        var bind_body: std.ArrayList(u8) = .empty;
        defer bind_body.deinit(gpa);
        try bind_body.appendSlice(gpa, "p1\x00s1\x00");
        try appendTestI16(&bind_body, gpa, 0);
        try appendTestI16(&bind_body, gpa, 0);
        try appendTestI16(&bind_body, gpa, 0);
        try appendTestFrame(&input_bytes, gpa, 'B', bind_body.items);

        try appendTestFrame(&input_bytes, gpa, 'D', "P" ++ "p1\x00");

        var exec1: std.ArrayList(u8) = .empty;
        defer exec1.deinit(gpa);
        try exec1.appendSlice(gpa, "p1\x00");
        try appendTestI32(&exec1, gpa, 1);
        try appendTestFrame(&input_bytes, gpa, 'E', exec1.items);

        var exec2: std.ArrayList(u8) = .empty;
        defer exec2.deinit(gpa);
        try exec2.appendSlice(gpa, "p1\x00");
        try appendTestI32(&exec2, gpa, 5);
        try appendTestFrame(&input_bytes, gpa, 'E', exec2.items);

        try appendTestFrame(&input_bytes, gpa, 'S', "");
    }

    // Extended Query error recovery: Parse($1) fails -> Bind & Execute ignored until Sync
    {
        var bad_parse: std.ArrayList(u8) = .empty;
        defer bad_parse.deinit(gpa);
        try bad_parse.appendSlice(gpa, "\x00SELECT $1\x00");
        try appendTestI16(&bad_parse, gpa, 0);
        try appendTestFrame(&input_bytes, gpa, 'P', bad_parse.items);

        var bind_after: std.ArrayList(u8) = .empty;
        defer bind_after.deinit(gpa);
        try bind_after.appendSlice(gpa, "\x00\x00\x00\x00\x00\x00\x00\x00");
        try appendTestFrame(&input_bytes, gpa, 'B', bind_after.items);

        try appendTestFrame(&input_bytes, gpa, 'S', "");
    }

    try appendTestFrame(&input_bytes, gpa, 'X', "");

    var reader: Reader = .fixed(input_bytes.items);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    serveStream(&backend, &reader, &out.writer);

    // Inspect emitted frame tags
    var tags: std.ArrayList(u8) = .empty;
    defer tags.deinit(gpa);
    var pos: usize = 0;
    const resp = out.written();
    while (pos < resp.len) {
        const tag = resp[pos];
        const flen = std.mem.readInt(u32, resp[pos + 1 ..][0..4], .big);
        try tags.append(gpa, tag);
        pos += 1 + flen;
    }
    try std.testing.expectEqual(resp.len, pos);
    // Contains PortalSuspended ('s'), CommandComplete ('C'), and final ReadyForQuery ('Z')
    try std.testing.expect(std.mem.indexOfScalar(u8, tags.items, 's') != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "transactions are not supported yet") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp, "parameters are not supported yet") != null);
    try std.testing.expectEqual(@as(u8, 'Z'), tags.items[tags.items.len - 1]);
}

test "fuzz startup and authenticated wire streams without crashes or leaks" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var mutex: Io.Mutex = .init;
    var secret: []const u8 = "fuzz-token";
    const backend: Backend = .{
        .gpa = gpa,
        .io = std.testing.io,
        .environ = &env,
        .mutex = &mutex,
        .auth_ctx = @ptrCast(&secret),
        .authorize = testAuthorize,
    };

    var prng: std.Random.DefaultPrng = .init(0x29_2026);
    const rng = prng.random();

    // 1. Random / mutated startup packets
    var raw_buf: [128]u8 = undefined;
    for (0..500) |_| {
        const n = rng.uintAtMost(usize, raw_buf.len);
        rng.bytes(raw_buf[0..n]);
        var reader: Reader = .fixed(raw_buf[0..n]);
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        serveStream(&backend, &reader, &out.writer);
    }

    // 2. Authenticated streams followed by mutated message frames
    var auth_prefix: std.ArrayList(u8) = .empty;
    defer auth_prefix.deinit(gpa);
    try appendTestStartup(&auth_prefix, gpa, "user\x00eva\x00\x00");
    try appendTestFrame(&auth_prefix, gpa, 'p', "fuzz-token\x00");

    const msg_tags = "QPBDESC HXZ\x00\xff";
    for (0..300) |_| {
        var stream_buf: std.ArrayList(u8) = .empty;
        defer stream_buf.deinit(gpa);
        try stream_buf.appendSlice(gpa, auth_prefix.items);

        const frames = rng.uintAtMost(usize, 5);
        for (0..frames) |_| {
            const tag = msg_tags[rng.uintLessThan(usize, msg_tags.len)];
            const body_len = rng.uintAtMost(usize, 48);
            var body: [48]u8 = undefined;
            rng.bytes(body[0..body_len]);
            if (rng.boolean()) {
                try appendTestFrame(&stream_buf, gpa, tag, body[0..body_len]);
            } else {
                try stream_buf.appendSlice(gpa, body[0..body_len]);
            }
        }
        var reader: Reader = .fixed(stream_buf.items);
        var out: Writer.Allocating = .init(gpa);
        defer out.deinit();
        serveStream(&backend, &reader, &out.writer);
    }
}
