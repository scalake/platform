//! Reads and writes SQL.

pub const ast = @import("ast.zig");
pub const print = @import("print.zig");
pub const token = @import("token.zig");
const parser = @import("parser.zig");
pub const parse = parser.parse;
pub const Result = parser.Result;
pub const Error = parser.Error;
pub const Span = @import("token.zig").Span;

test {
    _ = @import("token.zig");
    _ = @import("tests.zig");
    _ = @import("fuzz.zig");
}
