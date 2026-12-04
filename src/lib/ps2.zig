//! The PS/2 controller's and devices' decisions, apart from the ports.

/// Reads of the controller's configuration byte before giving up on two in
/// a row agreeing, and the pause between them: Linux's
/// i8042_controller_init, which found controllers that answer the first
/// read with a stale byte.
pub const CONFIG_READS = 10;
pub const CONFIG_PAUSE_US = 50;

/// Read until two reads in a row agree, and return that byte; null when the
/// controller stops answering or never settles. `port` has `read() ?u8`
/// and `pause()`.
pub fn settledConfig(port: anytype) ?u8 {
    var last: ?u8 = null;
    for (0..CONFIG_READS) |n| {
        if (n != 0) port.pause();
        const byte = port.read() orelse return null;
        if (last == byte) return byte;
        last = byte;
    }
    return null;
}

const std = @import("std");

const FakePort = struct {
    answers: []const ?u8,
    at: usize = 0,
    pauses: usize = 0,

    fn read(self: *FakePort) ?u8 {
        defer self.at += 1;
        return if (self.at < self.answers.len) self.answers[self.at] else null;
    }

    fn pause(self: *FakePort) void {
        self.pauses += 1;
    }
};

test "the configuration byte is the first one read twice in a row" {
    var port = FakePort{ .answers = &.{ 0x00, 0x47, 0x47 } };
    try std.testing.expectEqual(@as(?u8, 0x47), settledConfig(&port));
    try std.testing.expectEqual(@as(usize, 2), port.pauses);
}

test "a controller that never settles or stops answering gives nothing" {
    var flipping = FakePort{ .answers = &.{ 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2 } };
    try std.testing.expectEqual(@as(?u8, null), settledConfig(&flipping));
    try std.testing.expectEqual(@as(usize, CONFIG_READS), flipping.at);

    var silent = FakePort{ .answers = &.{ 0x47, null } };
    try std.testing.expectEqual(@as(?u8, null), settledConfig(&silent));
}
