//! Columns in memory, in the Arrow layout.
//!
//! An `Array` is a borrowed view of one column. A `Batch` owns the memory of
//! all its columns and is reference counted. `c_data` exchanges batches with
//! other Arrow libraries in the same process without copying.

pub const array = @import("array.zig");
pub const batch = @import("batch.zig");
pub const builder = @import("builder.zig");
pub const c_data = @import("c_data.zig");

pub const gather = @import("gather.zig").gather;
pub const copy = @import("gather.zig").copy;
pub const Pick = @import("gather.zig").Pick;
pub const allocBuffer = @import("gather.zig").allocBuffer;
pub const allocUnfilled = @import("gather.zig").allocUnfilled;
pub const freeUnfilled = @import("gather.zig").freeUnfilled;
pub const take = @import("gather.zig").take;
pub const setBit = @import("gather.zig").setBit;
pub const Array = array.Array;
pub const DataType = @import("types").DataType;
pub const View = array.View;
pub const Batch = batch.Batch;
pub const Field = batch.Field;
pub const Blocks = builder.Blocks;
pub const Builder = builder.Builder;
pub const ValueBuilder = builder.ValueBuilder;

test {
    _ = array;
    _ = batch;
    _ = builder;
    _ = c_data;
    _ = @import("gather.zig");
}
