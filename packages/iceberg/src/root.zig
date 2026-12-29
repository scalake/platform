//! Iceberg tables: metadata, manifests, and the Parquet files of a snapshot.

pub const Table = @import("table.zig").Table;
pub const Error = @import("table.zig").Error;
pub const avro = @import("avro.zig");
pub const view = @import("view.zig");
pub const write = @import("write.zig");

test {
    _ = @import("avro.zig");
    _ = @import("avro_write.zig");
    _ = @import("table.zig");
    _ = @import("view.zig");
    _ = @import("write.zig");
}
