//! Runs plans on columns.

pub const eval = @import("eval.zig");
pub const operators = @import("operators.zig");
pub const Evaluator = eval.Evaluator;
pub const Input = eval.Input;
pub const Context = operators.Context;
pub const Query = operators.Query;
pub const Source = operators.Source;
pub const Reader = operators.Reader;
pub const Error = operators.Error;

test {
    _ = operators;
    _ = @import("kernels.zig");
    _ = @import("like.zig");
    _ = @import("tests.zig");
}
