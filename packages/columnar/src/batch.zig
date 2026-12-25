const std = @import("std");
const c_data = @import("c_data.zig");
const Array = @import("array.zig").Array;
const DataType = @import("types").DataType;
const Allocator = std.mem.Allocator;

pub const Field = struct {
    name: []const u8,
    type: DataType,
    nullable: bool = true,
    /// Arrow's encoded key-value metadata, carried as is.
    metadata: ?[]const u8 = null,
};

/// Columns of equal length and the memory behind them. The memory is freed when
/// the last reference is released. After `finish` a batch never changes, so
/// threads may share it if `gpa` is thread-safe.
pub const Batch = struct {
    references: std.atomic.Value(usize),
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    fields: []const Field,
    columns: []const Array,
    length: usize,
    metadata: ?[]const u8,
    /// The foreign memory the columns point into, for an imported batch.
    imported: ?c_data.ArrowArray,

    pub const FinishError = error{ ColumnCountMismatch, TypeMismatch, LengthMismatch, UnexpectedNull } || Allocator.Error;

    /// An empty batch with one reference. Build columns with `allocator()`,
    /// then call `finish`.
    pub fn create(gpa: Allocator) Allocator.Error!*Batch {
        const self = try gpa.create(Batch);
        self.* = .{
            .references = .init(1),
            .gpa = gpa,
            .arena = .init(gpa),
            .fields = &.{},
            .columns = &.{},
            .length = 0,
            .metadata = null,
            .imported = null,
        };
        return self;
    }

    /// Memory that lives as long as the batch.
    pub fn allocator(self: *Batch) Allocator {
        return self.arena.allocator();
    }

    /// Sets the columns. Their buffers must come from `allocator()` or outlive
    /// the batch. Field names and metadata are copied. `length` is needed
    /// because a batch may have rows and no columns.
    pub fn finish(self: *Batch, fields: []const Field, columns: []const Array, length: usize) FinishError!void {
        if (fields.len != columns.len) return error.ColumnCountMismatch;
        for (fields, columns) |field, column| {
            if (!field.type.eql(column.type)) return error.TypeMismatch;
            if (column.length != length) return error.LengthMismatch;
            if (!field.nullable and column.null_count != 0) return error.UnexpectedNull;
        }
        const arena = self.allocator();
        const own_fields = try arena.dupe(Field, fields);
        for (own_fields) |*field| {
            field.name = try arena.dupe(u8, field.name);
            field.type = try field.type.dupe(arena);
            if (field.metadata) |m| field.metadata = try arena.dupe(u8, m);
        }
        self.columns = try arena.dupe(Array, columns);
        self.fields = own_fields;
        self.length = length;
    }

    pub fn retain(self: *Batch) *Batch {
        _ = self.references.fetchAdd(1, .monotonic);
        return self;
    }

    pub fn release(self: *Batch) void {
        // acq_rel: the thread that frees sees what every other holder did
        if (self.references.fetchSub(1, .acq_rel) != 1) return;
        if (self.imported) |*foreign| if (foreign.release) |free| free(foreign);
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self);
    }
};
