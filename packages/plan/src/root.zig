//! Turns parsed SQL into a plan in which every name and type is known.

const std = @import("std");
const sql = @import("sql");
pub const logical = @import("logical.zig");
pub const Plan = logical.Plan;
pub const Catalog = @import("catalog.zig").Catalog;
pub const catalog = @import("catalog.zig");
pub const coerce = @import("coerce.zig");
pub const Table = @import("catalog.zig").Table;
pub const Memory = @import("catalog.zig").Memory;
pub const functions = @import("functions.zig");
pub const explain = @import("explain.zig").plan;
pub const writeType = @import("coerce.zig").write;
pub const Options = @import("binder.zig").Options;
pub const Result = @import("binder.zig").Result;
pub const sameExpr = @import("binder.zig").sameExpr;
pub const bind = @import("binder.zig").bind;

test {
    _ = @import("tests.zig");
}
