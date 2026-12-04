//! The handle a reply carries, if any, and whose it stays.
//!
//! The decision half of platd's reply: what a request made in, what to send
//! and what to close out. No I/O, so a refusal that leaves a handle behind
//! is caught on the host. A grant whose handle is not a handle makes the
//! reply fail to send, and a caller waiting on that reply waits forever.

/// A handle sent with a reply: one platd goes on holding, or one made for
/// this reply alone, which is closed once sent.
pub const Grant = union(enum) {
    none,
    kept: u32,
    handed: u32,
};

/// Send `handle` and keep holding it. False, and nothing granted, when
/// there is none.
pub fn keep(handle: ?u32, granted: *Grant) bool {
    // Unwrapped before the union is written. Inside the initializer an
    // early return would leave the tag set and the handle undefined.
    const held = handle orelse return false;
    granted.* = .{ .kept = held };
    return true;
}

/// Send a handle made for this reply, whatever the answer, so that one made
/// before a later step failed is still closed.
pub fn hand(made: ?u32, granted: *Grant) void {
    if (made) |handle| granted.* = .{ .handed = handle };
}

const std = @import("std");

test "nothing to keep grants nothing" {
    var granted: Grant = .none;
    try std.testing.expect(!keep(null, &granted));
    try std.testing.expect(granted == .none);
}

test "a kept handle is sent and stays" {
    var granted: Grant = .none;
    try std.testing.expect(keep(7, &granted));
    try std.testing.expectEqual(Grant{ .kept = 7 }, granted);
}

test "a handed handle is sent and closed, and nothing made is nothing sent" {
    var granted: Grant = .none;
    hand(9, &granted);
    try std.testing.expectEqual(Grant{ .handed = 9 }, granted);

    granted = .none;
    hand(null, &granted);
    try std.testing.expect(granted == .none);
}
