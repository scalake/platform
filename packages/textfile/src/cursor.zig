//! Where a reader is in its file. Shared by CSV and JSON.

const std = @import("std");
const input = @import("input.zig");
const Reason = @import("reject.zig").Reason;
const Reject = @import("reject.zig").Reject;

/// Longest record that can be allowed: positions in it have 32 bits.
pub const longest = 1 << 30;

pub const Cursor = struct {
    input: input.Input,
    /// In the window
    pos: usize = 0,
    line: u64 = 1,
    /// Longest record that is read, in bytes
    max_record: usize,
    /// While a sample is read nothing leaves the window, to go back later
    sampling: bool = true,

    /// Files with a longer sample are judged by what is in it.
    const sample_bytes = 8 << 20;

    /// A record, or a line that is none.
    pub const Found = struct {
        /// In the window, until the next call
        bytes: []const u8,
        offset: u64,
        line: u64,
        length: u64,
        fault: ?Reason,

        pub fn reject(self: Found, reason: Reason, column: ?usize) Reject {
            return .{ .line = self.line, .offset = self.offset, .length = self.length, .column = column, .reason = reason, .text = self.bytes };
        }
    };

    pub fn window(self: *const Cursor) []const u8 {
        return self.input.window.items;
    }

    /// Reads more and moves the window up to `keep`, a position at or after
    /// `pos` if the record is given up. False if the sample is long enough.
    pub fn more(self: *Cursor, keep: usize) input.Error!bool {
        if (self.sampling) {
            if (self.window().len >= sample_bytes) return false;
            try self.input.more(0);
        } else {
            try self.input.more(keep);
            self.pos = 0;
        }
        return true;
    }

    pub fn skipMark(self: *Cursor) input.Error!void {
        while (self.window().len < 3 and !self.input.atEnd()) try self.input.more(0);
        if (std.mem.startsWith(u8, self.window(), "\xef\xbb\xbf")) self.pos = 3;
    }

    /// Goes past a record of `length` bytes with `lines` ends of lines.
    pub fn take(self: *Cursor, length: usize, lines: u64) Found {
        const start = self.pos;
        defer {
            self.pos += length;
            self.line += lines;
        }
        return .{
            .bytes = self.window()[start..][0..length],
            .offset = self.input.offset + start,
            .line = self.line,
            .length = length,
            .fault = null,
        };
    }

    /// Goes past one line, whatever is in it. Null if the sample ends first.
    pub fn skipLine(self: *Cursor, fault: Reason, text: *[Reject.longest_text]u8, lone_return: bool) input.Error!?Found {
        var found: Found = .{ .bytes = undefined, .offset = self.input.offset + self.pos, .line = self.line, .length = undefined, .fault = fault };
        var kept: usize = 0;
        var at = self.pos;
        const end = while (true) {
            const bytes = self.window();
            const stop = if (lone_return) std.mem.indexOfAnyPos(u8, bytes, at, "\r\n") else std.mem.indexOfScalarPos(u8, bytes, at, '\n');
            const until = stop orelse bytes.len;
            const n = @min(until - at, text.len - kept);
            @memcpy(text[kept..][0..n], bytes[at..][0..n]);
            kept += n;
            if (stop) |i| {
                if (bytes[i] == '\n') break i + 1;
                if (i + 1 < bytes.len) break if (bytes[i + 1] == '\n') i + 2 else i + 1;
            }
            if (self.input.atEnd()) break bytes.len;
            // The line itself is of no use any more
            const before = self.input.offset;
            if (!try self.more(until)) return null;
            at = until - @as(usize, @intCast(self.input.offset - before));
        };
        found.length = self.input.offset + end - found.offset;
        found.bytes = text[0..kept];
        self.pos = end;
        self.line += 1;
        return found;
    }
};
