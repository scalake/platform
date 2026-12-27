//! Runs plans on columns.

pub const eval = @import("eval.zig");
pub const optimize = @import("optimize.zig").optimize;
pub const range = @import("range.zig");
pub const operators = @import("operators.zig");
pub const Evaluator = eval.Evaluator;
pub const Input = eval.Input;
pub const Context = operators.Context;
pub const Query = operators.Query;
pub const Source = operators.Source;
pub const Split = operators.Split;
pub const Pieces = operators.Pieces;
pub const Reader = operators.Reader;
pub const Error = operators.Error;
pub const prune = @import("prune.zig");
pub const Statistics = @import("estimate.zig").Statistics;
pub const Spill = @import("spill.zig").Spill;

test {
    _ = operators;
    _ = @import("aggregates.zig");
    _ = @import("blocks.zig");
    _ = @import("keys.zig");
    _ = @import("kernels.zig");
    _ = @import("like.zig");
    _ = @import("regex.zig");
    _ = @import("more.zig");
    _ = @import("spill.zig");
    _ = @import("optimize.zig");
    _ = @import("sieve.zig");
    _ = prune;
    _ = @import("tests.zig");
}
