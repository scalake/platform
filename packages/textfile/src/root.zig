//! CSV and JSON files to columnar batches and back.

pub const csv = @import("csv.zig");
pub const json = @import("json.zig");
pub const write = @import("write.zig");
pub const infer = @import("infer.zig");
pub const parse = @import("parse.zig");
pub const Rows = @import("rows.zig").Rows;
pub const Reject = @import("reject.zig").Reject;
pub const Reason = @import("reject.zig").Reason;

test {
    _ = csv;
    _ = json;
    _ = write;
    _ = @import("infer.zig");
    _ = @import("parse.zig");
    _ = @import("fuzz.zig");
    _ = @import("tests.zig");
}
