//! Files as tables: `read_parquet`, `read_csv`, `read_json`, `markdown` and
//! `FROM 'a.parquet'`, in local folders and in S3.

pub const Files = @import("files.zig").Files;

test {
    _ = @import("tests.zig");
}
