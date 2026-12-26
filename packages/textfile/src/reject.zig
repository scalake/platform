const std = @import("std");

pub const Reason = enum {
    /// A quote that is never closed
    unterminated_quote,
    /// Something between a closing quote and the end of the field
    text_after_quote,
    too_few_fields,
    too_many_fields,
    /// Longer than the limit
    too_long,
    /// Not JSON
    invalid_json,
    /// JSON, but no object
    not_an_object,
    /// JSON with more levels than are read
    too_deep,
    duplicate_key,
    /// A key that is no column or field
    unknown_key,
    /// Not UTF-8, or half of a surrogate pair
    invalid_unicode,
    /// The text does not spell a value of the type
    invalid_value,
    out_of_range,
    unexpected_null,
};

/// A row that was left out, and why.
pub const Reject = struct {
    /// From 1
    line: u64,
    /// In bytes. The length includes the end of the line.
    offset: u64,
    length: u64,
    /// The column with the value at fault, if it is one
    column: ?usize,
    reason: Reason,
    /// How the row begins, for people to read. Any bytes, at most 1 KiB.
    text: []const u8,

    pub const longest_text = 1024;
};

/// The rejects of one batch.
pub const Rejects = struct {
    arena: std.heap.ArenaAllocator,
    list: std.ArrayList(Reject) = .empty,
    /// Since the file was opened
    total: u64 = 0,
    max: u64,

    pub fn clear(self: *Rejects) void {
        self.list = .empty;
        _ = self.arena.reset(.retain_capacity);
    }

    pub fn add(self: *Rejects, reject: Reject) error{ OutOfMemory, TooManyRejects }!void {
        const arena = self.arena.allocator();
        var own = reject;
        own.text = try arena.dupe(u8, reject.text[0..@min(reject.text.len, Reject.longest_text)]);
        try self.list.append(arena, own);
        self.total += 1;
        if (self.total > self.max) return error.TooManyRejects;
    }
};
