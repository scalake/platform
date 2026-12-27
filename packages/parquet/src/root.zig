//! Parquet files to columnar batches and back.
//!
//! Types that Scalake does not have become the nearest one that loses nothing:
//! FLOAT16 is read as float32, UUID as binary, JSON and ENUM as string, and an
//! INT96 is a timestamp. What cannot be read exactly is an error.

pub const file = @import("file.zig");
pub const writer = @import("writer.zig");

pub const File = file.File;
pub const RowGroup = file.RowGroup;
pub const Index = @import("index.zig").Index;
pub const Range = @import("index.zig").Range;
pub const Error = file.Error;
pub const Writer = writer.Writer;

test {
    _ = file;
    _ = writer;
    _ = @import("bloom.zig");
    _ = @import("bounds.zig");
    _ = @import("encoder.zig");
    _ = @import("fuzz.zig");
    _ = @import("index.zig");
}
