//! Whether the boot medium's own volumes are all in their places.
//!
//! A machine whose boot medium is behind a bus that starts late, as the
//! 701's card reader is behind USB, runs its first programs before the
//! settings volume is mounted. What reads that volume once at start, as
//! init reads the services held down, has to know whether it is still to
//! come. Pure, so the decision is host-tested; `vfs.zig` holds the table.

const std = @import("std");

/// Whether a place the boot medium spoke for has nothing mounted on it.
/// `mounted` is every path mounted now.
pub fn awaited(places: []const []const u8, mounted: []const []const u8) bool {
    for (places) |place| {
        if (!contains(mounted, place)) return true;
    }
    return false;
}

fn contains(paths: []const []const u8, wanted: []const u8) bool {
    for (paths) |path| {
        if (std.mem.eql(u8, path, wanted)) return true;
    }
    return false;
}

const testing = std.testing;

test "a place with nothing on it is awaited until something is" {
    const places = [_][]const u8{ "/cfg", "/home" };
    try testing.expect(awaited(&places, &.{"/"}));
    try testing.expect(awaited(&places, &.{ "/", "/cfg" }));
    try testing.expect(!awaited(&places, &.{ "/", "/home", "/cfg" }));
}

test "a medium that spoke for no place awaits nothing" {
    try testing.expect(!awaited(&.{}, &.{"/"}));
}

test "a volume elsewhere is not the one awaited" {
    const places = [_][]const u8{"/cfg"};
    try testing.expect(awaited(&places, &.{ "/", "/media/usb0p2" }));
}
