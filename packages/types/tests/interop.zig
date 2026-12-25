//! What tests/interop.py calls to compare time zones.

const types = @import("types");

/// Fills `offsets` with the offset at each instant, and `utc` with the instant
/// of each value read as local time. False if the zone is unknown.
export fn zone_table(name: [*]const u8, name_len: usize, seconds: [*]const i64, count: usize, offsets: [*]i32, utc: [*]i64) bool {
    const zone = types.Zone.find(name[0..name_len]) orelse return false;
    for (seconds[0..count], offsets, utc) |s, *offset, *instant| {
        offset.* = zone.offsetAt(s);
        instant.* = zone.toUtc(s);
    }
    return true;
}
