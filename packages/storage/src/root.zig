//! One interface over the places objects are stored.

pub const storage = @import("storage.zig");
pub const conformance = @import("conformance.zig");
pub const glob = @import("glob.zig");
pub const memory = @import("memory.zig");

pub const Storage = storage.Storage;
pub const Object = storage.Object;
pub const Range = storage.Range;
pub const ETag = storage.ETag;
pub const Error = storage.Error;
pub const Local = @import("local.zig").Local;
pub const S3 = @import("s3.zig").S3;

test {
    _ = storage;
    _ = conformance;
    _ = glob;
    _ = @import("local.zig");
    _ = @import("reads.zig");
    _ = @import("s3.zig");
    _ = @import("credentials.zig");
    _ = @import("sigv4.zig");
    _ = @import("xml.zig");
    _ = @import("s3_test.zig");
}
