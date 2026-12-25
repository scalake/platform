//! Reads Parquet files into columnar batches.
//!
//! Types that Scalake does not have become the nearest one that loses nothing:
//! FLOAT16 is read as float32, UUID as binary, JSON and ENUM as string, and an
//! INT96 is a timestamp. What cannot be read exactly is an error.

pub const file = @import("file.zig");

pub const File = file.File;
pub const RowGroup = file.RowGroup;
pub const Error = file.Error;

test {
    _ = file;
    _ = @import("fuzz.zig");
}
