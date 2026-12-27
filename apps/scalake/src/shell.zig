//! `scalake sql`: runs a query from the arguments or stdin, or asks for queries.

const std = @import("std");
const complete = @import("complete.zig");
const editor = @import("editor.zig");
const keys = @import("keys.zig");
const output = @import("output.zig");
const terminal = @import("terminal.zig");
const width = @import("width.zig");
const Settings = @import("caching.zig").Settings;
const Exit = @import("cli.zig").Exit;
const History = @import("history.zig").History;
const Session = @import("session.zig").Session;
const Io = std.Io;
const Writer = Io.Writer;

pub const usage =
    \\Usage: scalake sql [options] [query]
    \\
    \\Runs the query. Without one, reads queries from stdin, or asks for them in
    \\a terminal.
    \\
    \\Options:
    \\  -o, --output FILE    Write the rows to a .parquet, .csv or .json file
    \\  --format FORMAT      table, csv or json. In a terminal table, otherwise csv
    \\  --rows N             Show at most N rows in a table, 0 for all. Otherwise 100
    \\  --threads N          Use at most N threads. Otherwise SCALAKE_THREADS, or all cores
    \\  --engine ENGINE      auto runs what it can in scaupdb, which is faster and keeps
    \\                       all it reads in memory. scaupdb fails for other queries.
    \\                       Otherwise SCALAKE_ENGINE, or scalake
    \\  --memory-limit SIZE  Memory that a query may use, such as 16GB. Rows that do
    \\                       not fit go to disk. Otherwise SCALAKE_MEMORY_LIMIT, or no
    \\                       limit
    \\  --spill-dir DIR      The folder for these rows. Otherwise SCALAKE_SPILL_DIR,
    \\                       TMPDIR or /var/tmp
    \\  --spill-quota SIZE   What a query may have there at a time. Otherwise
    \\                       SCALAKE_SPILL_QUOTA, or no limit
    \\  --cache-memory SIZE  What to keep in memory of objects on S3, beside the memory
    \\                       limit, or 0. Otherwise SCALAKE_CACHE_MEMORY, or 256MiB and
    \\                       at most an eighth of the limit
    \\  --cache-dir DIR      Also keep them in this folder, for later runs. Otherwise
    \\                       SCALAKE_CACHE_DIR, or nowhere
    \\  --cache-size SIZE    What to keep there. Otherwise SCALAKE_CACHE_SIZE, or 10GiB
    \\  -h, --help           Print this text
    \\
    \\Exit codes: 0 done, 1 the query failed, 2 wrong arguments, 130 cancelled
    \\
;

const help =
    \\End a query with ; and press Enter. It can have several lines.
    \\
    \\  select * from 'folder/*.parquet';   Files can be queried by name
    \\  explain select ...;                 Shows how a query would run
    \\
    \\  .export FILE    Write the rows of the next query to a .parquet, .csv or .json file
    \\  .format FORMAT  Show rows as table, csv or json
    \\  .rows N         Show at most N rows in a table, 0 for all
    \\  .help           Print this text
    \\  .quit           Leave, as Ctrl+D does
    \\
    \\Up and Down go through earlier queries, Tab completes, and Ctrl+C cancels.
    \\A query that starts with a space is not kept. SCALAKE_HISTORY names the file
    \\that keeps them. If it is empty, none are kept.
    \\
;

const commands = [_][]const u8{ ".export ", ".format ", ".help", ".quit", ".rows " };

pub fn run(init: std.process.Init, args: []const []const u8, stdout: *Writer, stderr: *Writer) Writer.Error!Exit {
    const out_is_terminal = Io.File.stdout().isTty(init.io) catch false;
    var s: Session = .{
        .gpa = init.gpa,
        .io = init.io,
        .environ = init.environ_map,
        .out = stdout,
        .err = stderr,
        .out_is_terminal = out_is_terminal,
        .err_is_terminal = Io.File.stderr().isTty(init.io) catch false,
        .interactive = false,
        .format = if (out_is_terminal) .table else .csv,
        .threads = std.Thread.getCpuCount() catch 1,
    };
    if (init.environ_map.get("SCALAKE_THREADS")) |value| if (value.len > 0) {
        s.threads = threadsOf(value) orelse return refuse(stderr, "SCALAKE_THREADS is not a number of threads:", value);
    };
    if (init.environ_map.get("SCALAKE_ENGINE")) |value| if (value.len > 0) {
        s.engine = std.meta.stringToEnum(@TypeOf(s.engine), value) orelse return refuse(stderr, "SCALAKE_ENGINE can be scalake, auto or scaupdb, not", value);
    };
    for ([_][]const u8{ "SCALAKE_MEMORY_LIMIT", "SCALAKE_SPILL_QUOTA" }, [_]*?u64{ &s.memory_limit, &s.spill_quota }) |name, size| {
        const value = init.environ_map.get(name) orelse continue;
        if (value.len == 0) continue;
        size.* = sizeOf(value) orelse {
            try stderr.print("scalake sql: {s} is not a size such as 16GB\n", .{name});
            return .usage;
        };
    }
    // Not /tmp, which is often in memory
    for ([_][]const u8{ "TMPDIR", "SCALAKE_SPILL_DIR" }) |name| if (init.environ_map.get(name)) |value| if (value.len > 0) {
        s.spill_dir = value;
    };
    var keep: Settings = .{};
    if (keep.read(init.environ_map)) |name| {
        try stderr.print("scalake sql: {s} is not a size such as 16GB, or 0\n", .{name});
        return .usage;
    }
    var query: ?[]const u8 = null;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const option = std.meta.stringToEnum(enum { @"-h", @"--help", @"-o", @"--output", @"--format", @"--rows", @"--threads", @"--engine", @"--memory-limit", @"--spill-dir", @"--spill-quota", @"--cache-memory", @"--cache-dir", @"--cache-size" }, arg) orelse {
            if (arg.len > 1 and arg[0] == '-' and arg[1] != '-') return refuse(stderr, "unknown option", arg);
            if (std.mem.startsWith(u8, arg, "--") and std.mem.indexOfAny(u8, arg, " \n") == null) return refuse(stderr, "unknown option", arg);
            if (query != null) return refuse(stderr, "a second query, or one without quotes around it:", arg);
            query = arg;
            continue;
        };
        if (option == .@"-h" or option == .@"--help") {
            try stdout.writeAll(usage);
            return .ok;
        }
        i += 1;
        if (i == args.len) return refuse(stderr, "nothing follows", arg);
        const value = args[i];
        switch (option) {
            .@"-o", .@"--output" => {
                if (whyNot(value)) |why| return refuse(stderr, why, value);
                s.export_to = value;
            },
            .@"--format" => s.format = formatOf(value) orelse return refuse(stderr, "the format can be table, csv or json, not", value),
            .@"--threads" => s.threads = threadsOf(value) orelse return refuse(stderr, "not a number of threads:", value),
            .@"--engine" => s.engine = std.meta.stringToEnum(@TypeOf(s.engine), value) orelse return refuse(stderr, "the engine can be scalake, auto or scaupdb, not", value),
            .@"--memory-limit" => s.memory_limit = sizeOf(value) orelse return refuse(stderr, no_size, value),
            .@"--spill-quota" => s.spill_quota = sizeOf(value) orelse return refuse(stderr, no_size, value),
            .@"--spill-dir" => s.spill_dir = if (value.len > 0) value else return refuse(stderr, "not a folder:", value),
            .@"--cache-memory" => keep.memory = Settings.parse(value) orelse return refuse(stderr, no_size, value),
            .@"--cache-size" => keep.disk = Settings.parse(value) orelse return refuse(stderr, no_size, value),
            .@"--cache-dir" => keep.dir = if (value.len > 0) value else return refuse(stderr, "not a folder:", value),
            .@"--rows" => s.max_rows = std.fmt.parseInt(usize, value, 10) catch return refuse(stderr, "not a number:", value),
            else => unreachable,
        }
    }
    var cache = keep.open(init.gpa, init.io, s.memory_limit) catch return refuse(stderr, "the cache cannot use this folder:", keep.dir orelse "");
    defer cache.deinit();
    s.cache = &cache;
    terminal.catchSignals();
    if (query == null and s.out_is_terminal and Io.File.stdin().isTty(init.io) catch false) {
        s.interactive = true;
        return interact(init, &s) catch |err| switch (err) {
            error.WriteFailed => error.WriteFailed,
            else => {
                _ = try s.fail("the terminal does not work: {t}", .{err});
                return .failure;
            },
        };
    }
    const text = query orelse text: {
        var buffer: [4096]u8 = undefined;
        var in = Io.File.stdin().readerStreaming(init.io, &buffer);
        break :text in.interface.allocRemaining(init.arena.allocator(), .limited(64 << 20)) catch |err| {
            _ = try s.fail("cannot read stdin: {t}", .{err});
            return .failure;
        };
    };
    return switch (try s.run(text)) {
        .done => .ok,
        .failed => .failure,
        .cancelled => .cancelled,
    };
}

fn refuse(stderr: *Writer, problem: []const u8, word: []const u8) Writer.Error!Exit {
    try stderr.print("scalake sql: {s} '", .{problem});
    try width.writeSafe(stderr, word, .nothing);
    try stderr.writeAll("'\nRun 'scalake sql --help' for usage.\n");
    return .usage;
}

fn threadsOf(word: []const u8) ?usize {
    const n = std.fmt.parseInt(usize, word, 10) catch return null;
    return if (n >= 1 and n <= 1024) n else null;
}

const no_size = "not a size such as 16GB:";

/// Bytes. A number without a unit is none, as it may be meant as anything.
pub fn sizeOf(word: []const u8) ?u64 {
    const units = [_]struct { []const u8, f64 }{
        .{ "KiB", 1 << 10 }, .{ "MiB", 1 << 20 }, .{ "GiB", 1 << 30 }, .{ "TiB", 1 << 40 },
        .{ "KB", 1e3 },      .{ "MB", 1e6 },      .{ "GB", 1e9 },      .{ "TB", 1e12 },
    };
    for (units) |unit| {
        if (!std.ascii.endsWithIgnoreCase(word, unit[0])) continue;
        const number = std.mem.trimEnd(u8, word[0 .. word.len - unit[0].len], " ");
        for (number) |c| if (!std.ascii.isDigit(c) and c != '.') return null;
        const bytes = (std.fmt.parseFloat(f64, number) catch return null) * unit[1];
        return if (bytes >= 1 and bytes < 1 << 63) @intFromFloat(bytes) else null;
    }
    return null;
}

test "sizes" {
    for ([_]struct { []const u8, ?u64 }{
        .{ "16GB", 16_000_000_000 }, .{ "1.5 GiB", 3 << 29 },    .{ "4mib", 4 << 20 }, .{ "1KB", 1000 },
        .{ "16", null },             .{ "GB", null },            .{ "-1GB", null },    .{ "0MB", null },
        .{ "1e3MB", null },          .{ "99999999999TB", null }, .{ "", null },
    }) |case| try std.testing.expectEqual(case[1], sizeOf(case[0]));
}

fn formatOf(word: []const u8) ?output.Format {
    const format = std.meta.stringToEnum(output.Format, word) orelse return null;
    return if (format == .parquet) null else format;
}

/// Why rows cannot go there, or null
fn whyNot(path: []const u8) ?[]const u8 {
    if (std.ascii.startsWithIgnoreCase(path, "s3://")) return "only local files can be written yet, not";
    if (output.Format.ofPath(path) == null) return "the file must end in .parquet, .csv or .json:";
    return null;
}

fn historyPath(init: std.process.Init) !?[]const u8 {
    const environ = init.environ_map;
    if (environ.get("SCALAKE_HISTORY")) |path| return if (path.len == 0) null else path;
    const arena = init.arena.allocator();
    if (environ.get("XDG_STATE_HOME")) |state| if (std.fs.path.isAbsolute(state)) {
        return try std.fs.path.join(arena, &.{ state, "scalake", "history" });
    };
    const home = environ.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(arena, &.{ home, ".local", "state", "scalake", "history" });
}

fn interact(init: std.process.Init, s: *Session) !Exit {
    var history: History = try .open(s.gpa, s.io, try historyPath(init));
    defer history.deinit();
    var e: editor.Editor = .{ .gpa = s.gpa };
    defer e.deinit();
    // Bytes that came and were not used yet
    var typed: std.ArrayList(u8) = .empty;
    defer typed.deinit(s.gpa);
    var can_keep = true;

    try s.out.writeAll("Scalake. .help says what you can do, Ctrl+D leaves.\n");
    try s.out.flush();
    try terminal.edit();
    defer terminal.leave();
    while (try ask(s, &e, &typed, history.entries.items)) {
        const text = try s.gpa.dupe(u8, e.text.items);
        defer s.gpa.free(text);
        history.add(text) catch |err| {
            // Once is enough
            if (can_keep) try s.out.print("Queries are not kept: {t}\r\n", .{err});
            can_keep = false;
        };
        try s.out.flush();
        try terminal.run();
        const goes_on = if (std.mem.startsWith(u8, std.mem.trimStart(u8, text, " \t\n"), "."))
            try command(init, s, std.mem.trim(u8, text, " \t\n"))
        else if (isGoodbye(text)) false else goes_on: {
            _ = try s.run(text);
            break :goes_on true;
        };
        try s.out.flush();
        try s.err.flush();
        if (!goes_on) break;
        try terminal.edit();
    }
    return .ok;
}

fn isGoodbye(text: []const u8) bool {
    const word = std.mem.trim(u8, text, " \t\n;");
    return std.ascii.eqlIgnoreCase(word, "quit") or std.ascii.eqlIgnoreCase(word, "exit");
}

/// Fills the editor with an input. False if there will be none.
fn ask(s: *Session, e: *editor.Editor, typed: *std.ArrayList(u8), entries: []const []const u8) !bool {
    e.start(entries);
    // Pasted text comes marked
    try s.out.writeAll("\x1b[?2004h");
    try e.draw(s.out, terminal.size(), .editing);
    try s.out.flush();
    while (true) {
        const action: editor.Editor.Action = if (keys.first(typed.items)) |found| action: {
            typed.replaceRangeAssumeCapacity(0, found.length, "");
            break :action try e.feed(found.key);
        } else {
            var buffer: [4096]u8 = undefined;
            // The rest of a key comes at once. An Escape alone is dropped.
            const count = try terminal.read(&buffer, if (typed.items.len > 0) 100 else -1) orelse {
                typed.clearRetainingCapacity();
                continue;
            };
            if (count == 0) return false;
            try typed.appendSlice(s.gpa, buffer[0..count]);
            continue;
        };
        const size = terminal.size();
        switch (action) {
            .none => continue,
            .draw => {},
            .clear_screen => {
                try s.out.writeAll("\x1b[H\x1b[2J");
                e.drawn_row = 0;
            },
            .complete => try addWord(s, e, size),
            .submit => if (complete.isWhole(e.text.items) or isGoodbye(e.text.items)) {
                try e.draw(s.out, size, .finally);
                try s.out.writeAll("\x1b[?2004l");
                return true;
            } else try e.insert("\n"),
            .cancel => {
                try e.draw(s.out, size, .finally);
                e.start(entries);
            },
            .end => {
                try s.out.writeAll("\x1b[?2004l\r\n");
                return false;
            },
        }
        // Not between the keys of a paste
        if (keys.first(typed.items) != null and action == .draw) continue;
        try e.draw(s.out, size, .editing);
        try s.out.flush();
    }
}

/// Puts in what all candidates share, or lists them
fn addWord(s: *Session, e: *editor.Editor, size: editor.Size) !void {
    var arena_state: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena_state.deinit();
    const found = try complete.find(arena_state.allocator(), s.io, &commands, e.text.items, e.cursor);
    if (found.words.len == 0) return;
    const word = complete.common(found.words);
    if (word.len > e.cursor - found.from or found.words.len == 1) {
        e.remove(found.from, e.cursor);
        return e.insert(word);
    }
    const cursor = e.cursor;
    try e.draw(s.out, size, .finally);
    e.cursor = cursor;
    const most = 60;
    var column: usize = 0;
    for (found.words[0..@min(found.words.len, most)]) |candidate| {
        // Its bytes are at least its cells
        if (column > 0 and column + candidate.len > size.columns) {
            try s.out.writeAll("\r\n");
            column = 0;
        }
        try s.out.print("{s}  ", .{candidate});
        column += candidate.len + 2;
    }
    if (found.words.len > most) try s.out.print("and {d} more", .{found.words.len - most});
    try s.out.writeAll("\r\n");
}

/// False if it ends the shell
fn command(init: std.process.Init, s: *Session, text: []const u8) !bool {
    const name, const rest = std.mem.cutScalar(u8, text, ' ') orelse .{ text, "" };
    const argument = std.mem.trim(u8, rest, " ;");
    switch (std.meta.stringToEnum(enum { @".help", @".quit", @".exit", @".format", @".rows", @".export" }, name) orelse {
        _ = try s.fail("there is no command {s}: .help lists them", .{name});
        return true;
    }) {
        .@".help" => try s.out.writeAll(help),
        .@".quit", .@".exit" => return false,
        .@".format" => s.format = formatOf(argument) orelse {
            _ = try s.fail(".format can be table, csv or json", .{});
            return true;
        },
        .@".rows" => s.max_rows = std.fmt.parseInt(usize, argument, 10) catch {
            _ = try s.fail(".rows needs a number, 0 for all", .{});
            return true;
        },
        .@".export" => {
            const path = std.mem.trim(u8, argument, "'\"");
            if (path.len == 0) {
                s.export_to = null;
                try s.out.writeAll("The next query shows its rows. .export FILE would write them to a file.\n");
            } else if (whyNot(path)) |why| {
                _ = try s.fail("{s} '{s}'", .{ why, path });
            } else {
                s.export_to = try init.arena.allocator().dupe(u8, path);
                try s.out.writeAll("The rows of the next query go to ");
                try width.writeSafe(s.out, path, .nothing);
                try s.out.writeByte('\n');
            }
        },
    }
    return true;
}
