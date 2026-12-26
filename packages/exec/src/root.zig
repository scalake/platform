//! Computes what plans say, on columns.

pub const eval = @import("eval.zig");
pub const Evaluator = eval.Evaluator;
pub const Input = eval.Input;

test {
    _ = @import("kernels.zig");
    _ = @import("like.zig");
    _ = @import("tests.zig");
}
