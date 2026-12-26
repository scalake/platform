//! The modes, signals and size of the terminal on stdin.

const std = @import("std");
const posix = std.posix;
const Size = @import("editor.zig").Size;

/// Set by Ctrl+C while a query runs
pub var cancel: std.atomic.Value(bool) = .init(false);
var is_running: std.atomic.Value(bool) = .init(false);
var cancelled_at: std.atomic.Value(i64) = .init(0);
/// As it was before, to be put back
var saved: ?posix.termios = null;

const input = posix.STDIN_FILENO;

/// Needed once, before a query runs
pub fn catchSignals() void {
    const action: posix.Sigaction = .{ .handler = .{ .handler = onSignal }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART };
    for ([_]posix.SIG{ .INT, .TERM, .HUP }) |signal| posix.sigaction(signal, &action, null);
}

fn onSignal(signal: posix.SIG) callconv(.c) void {
    if (signal == .INT and is_running.load(.monotonic)) {
        if (!cancel.swap(true, .monotonic)) return cancelled_at.store(seconds(), .monotonic);
        // The query does not listen: a storage that does not answer, say
        if (seconds() - cancelled_at.load(.monotonic) < 3) return;
    }
    leave();
    posix.sigaction(signal, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
    posix.raise(signal) catch {};
}

fn seconds() i64 {
    var t: posix.timespec = undefined;
    _ = posix.system.clock_gettime(.MONOTONIC, &t);
    return t.sec;
}

pub fn start() void {
    cancel.store(false, .monotonic);
    is_running.store(true, .monotonic);
}
pub fn stop() void {
    is_running.store(false, .monotonic);
}

/// Every key comes to us, and nothing is echoed.
pub fn edit() !void {
    var t = saved orelse try posix.tcgetattr(input);
    saved = t;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.lflag.ISIG = false;
    t.lflag.IEXTEN = false;
    t.iflag.IXON = false;
    t.iflag.ICRNL = false;
    t.oflag.OPOST = false;
    try set(&t);
}

/// Only Ctrl+C means something. What is typed waits for the next prompt.
pub fn run() !void {
    var t = saved.?;
    t.lflag.ICANON = false;
    t.lflag.ECHO = false;
    t.cc[@intFromEnum(posix.V.SUSP)] = 0;
    t.cc[@intFromEnum(posix.V.QUIT)] = 0;
    try set(&t);
}

fn set(t: *posix.termios) !void {
    t.cc[@intFromEnum(posix.V.MIN)] = 1;
    t.cc[@intFromEnum(posix.V.TIME)] = 0;
    try posix.tcsetattr(input, .NOW, t.*);
}

pub fn leave() void {
    if (saved) |t| posix.tcsetattr(input, .NOW, t) catch {};
}

/// 0 at the end, null if nothing came in time
pub fn read(buffer: []u8, milliseconds: i32) !?usize {
    var fds = [_]posix.pollfd{.{ .fd = input, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, milliseconds) == 0) return null;
    return try posix.read(input, buffer);
}

pub fn size() Size {
    var found: posix.winsize = undefined;
    const result = posix.system.ioctl(posix.STDOUT_FILENO, posix.T.IOCGWINSZ, @intFromPtr(&found));
    if (posix.errno(result) != .SUCCESS or found.col == 0 or found.row == 0) return .{};
    return .{ .columns = found.col, .rows = found.row };
}
