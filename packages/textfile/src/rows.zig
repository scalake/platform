//! Collects whole rows for a batch.

const std = @import("std");
const columnar = @import("columnar");
const types = @import("types");
const Reason = @import("reject.zig").Reason;
const Batch = columnar.Batch;
const Field = columnar.Field;
const Allocator = std.mem.Allocator;

pub fn reasonOf(err: anyerror) Reason {
    return switch (err) {
        error.OutOfRange => .out_of_range,
        error.UnexpectedNull => .unexpected_null,
        error.DuplicateKey => .duplicate_key,
        error.UnknownKey => .unknown_key,
        else => .invalid_value,
    };
}

pub const Rows = struct {
    /// Null once it was given away
    batch: ?*Batch,
    fields: []Field,
    builders: []columnar.ValueBuilder,
    /// The row to push. Every value is converted before the first is stored, so
    /// a bad row leaves nothing behind.
    values: []types.Value,
    /// Holds what `values` point to, until the next row
    scratch: std.heap.ArenaAllocator,
    count: usize = 0,

    pub fn init(gpa: Allocator, columns: []const Field) Allocator.Error!Rows {
        const batch: *Batch = try .create(gpa);
        errdefer batch.release();
        const arena = batch.allocator();
        const fields = try arena.dupe(Field, columns);
        const builders = try arena.alloc(columnar.ValueBuilder, columns.len);
        for (fields, builders) |*field, *builder| {
            field.type = try field.type.dupe(arena);
            field.name = try arena.dupe(u8, field.name);
            builder.* = try .init(arena, field.type);
        }
        return .{
            .batch = batch,
            .fields = fields,
            .builders = builders,
            .values = try arena.alloc(types.Value, columns.len),
            .scratch = .init(gpa),
        };
    }

    pub fn deinit(self: *Rows) void {
        self.scratch.deinit();
        if (self.batch) |batch| batch.release();
    }

    pub fn push(self: *Rows) columnar.ValueBuilder.AppendError!void {
        for (self.builders, self.values) |*builder, value| try builder.append(value);
        self.count += 1;
        _ = self.scratch.reset(.{ .retain_with_limit = 1 << 20 });
    }

    pub fn finish(self: *Rows, even_if_empty: bool) (Batch.FinishError || Allocator.Error)!?*Batch {
        if (self.count == 0 and !even_if_empty) return null;
        const batch = self.batch.?;
        const arrays = try batch.allocator().alloc(columnar.Array, self.builders.len);
        for (arrays, self.builders) |*array, *builder| array.* = try builder.finish();
        try batch.finish(self.fields, arrays, self.count);
        self.batch = null;
        return batch;
    }
};
