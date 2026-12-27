//! Files as tables: `read_parquet`, `read_csv`, `read_json`, `markdown`,
//! `iceberg_scan` and `FROM 'a.parquet'`, in local folders and in S3.

pub const Files = @import("files.zig").Files;
pub const function_names = @import("files.zig").function_names;

test {
    _ = @import("tests.zig");
    _ = @import("folders.zig");
}
