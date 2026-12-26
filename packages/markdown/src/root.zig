//! Markdown files as a table.

pub const block = @import("block.zig");
pub const yaml = @import("yaml.zig");
pub const source = @import("source.zig");
pub const Source = source.Source;

test {
    _ = block;
    _ = yaml;
    _ = source;
    _ = @import("glob.zig");
    _ = @import("inline.zig");
    _ = @import("text.zig");
    _ = @import("fuzz.zig");
}
