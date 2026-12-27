//! SQL types, single values, the casts between them, and time zones.
//!
//! This is the scalar path: it folds constants, and it is what the vectorized
//! kernels are tested against.

pub const calendar = @import("calendar.zig");
pub const decimal = @import("decimal.zig");
pub const like = @import("like.zig");
pub const regex = @import("regex.zig");
pub const text = @import("text.zig");
pub const value = @import("value.zig");
pub const zone = @import("zone.zig");

pub const DataType = value.DataType;
pub const Value = value.Value;
pub const Interval = value.Interval;
pub const Zone = zone.Zone;

const casts = @import("cast.zig");
pub const cast = casts.cast;
pub const castable = casts.castable;
pub const CastError = casts.Error;

test {
    _ = calendar;
    _ = casts;
    _ = decimal;
    _ = like;
    _ = regex;
    _ = text;
    _ = value;
    _ = zone;
}
