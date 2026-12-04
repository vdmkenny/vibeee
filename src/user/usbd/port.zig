//! What a port's status says about the device the bus knows on it. Root
//! ports and hub ports read the same two facts and come to the same
//! answer, so both ask here.
//!
//! A connect change on a port that is connected means the device went and
//! something came back between two looks, or the controller was rebuilt
//! underneath it: whatever was known about the port describes a device
//! that is no longer there (USB 2.0 section 11.24.2.7.2.1, C_PORT_CONNECTION;
//! Linux hub_port_connect_change in drivers/usb/core/hub.c disconnects the
//! old device before it enumerates the port again).

pub const Seen = struct {
    connected: bool,
    connection_changed: bool,
};

pub const Verdict = enum {
    /// Nothing on the port: forget what was there.
    gone,
    /// Something on the port that may not be what was there: forget it,
    /// then enumerate the port again.
    replaced,
    /// The same connection as last time: keep what is known.
    same,
};

pub fn read(seen: Seen) Verdict {
    if (!seen.connected) return .gone;
    if (seen.connection_changed) return .replaced;
    return .same;
}

const std = @import("std");

test "a port reads to what became of its device" {
    const Case = struct { seen: Seen, verdict: Verdict };
    const cases = [_]Case{
        .{ .seen = .{ .connected = false, .connection_changed = false }, .verdict = .gone },
        .{ .seen = .{ .connected = false, .connection_changed = true }, .verdict = .gone },
        .{ .seen = .{ .connected = true, .connection_changed = true }, .verdict = .replaced },
        .{ .seen = .{ .connected = true, .connection_changed = false }, .verdict = .same },
    };
    for (cases) |case| try std.testing.expectEqual(case.verdict, read(case.seen));
}
