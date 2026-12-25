//! Columns in memory, in the Arrow layout.
//!
//! An `Array` is a borrowed view of one column. A `Batch` owns the memory of
//! all its columns and is reference counted. `c_data` exchanges batches with
//! other Arrow libraries in the same process without copying.

pub const array = @import("array.zig");
pub const batch = @import("batch.zig");
pub const builder = @import("builder.zig");
pub const c_data = @import("c_data.zig");

pub const Array = array.Array;
pub const Type = array.Type;
pub const View = array.View;
pub const Batch = batch.Batch;
pub const Field = batch.Field;
pub const Builder = builder.Builder;

test {
    _ = array;
    _ = batch;
    _ = builder;
    _ = c_data;
}
