//! Timed looks at what the hardware gives no event for.
//!
//! The service waits on events, and almost everything it serves raises one.
//! Two things do not: a card reader says nothing when a card goes in, and a
//! UHCI controller raises no interrupt when a root port changes. Each is a
//! poll here, taken only while it is wanted, so a machine with no empty
//! reader and no UHCI controller still waits indefinitely.
//!
//! The decisions half: when a poll is due and how long to wait for the next.
//! What a poll does is the caller's.

pub const Poll = struct {
    every_us: u64,
    /// When it is next due, on the monotonic clock. Zero, the start, makes
    /// a poll due the first time it is wanted.
    due_us: u64 = 0,

    pub fn isDue(self: Poll, now_us: u64) bool {
        return now_us >= self.due_us;
    }

    /// Taken at `now_us`: due again a period later.
    pub fn ran(self: *Poll, now_us: u64) void {
        self.due_us = now_us + self.every_us;
    }
};

/// How long to wait from `now_us` for the earliest wanted poll: zero for
/// one already due, null for none wanted.
pub fn wait(polls: []const Poll, wanted: []const bool, now_us: u64) ?u64 {
    var soonest: ?u64 = null;
    for (polls, wanted) |poll, is_wanted| {
        if (!is_wanted) continue;
        const left = poll.due_us -| now_us;
        if (soonest == null or left < soonest.?) soonest = left;
    }
    return soonest;
}

const std = @import("std");

test "the wait is to the soonest wanted poll, and none when none is wanted" {
    const polls = [_]Poll{
        .{ .every_us = 2_000_000, .due_us = 5_000_000 },
        .{ .every_us = 500_000, .due_us = 1_200_000 },
    };
    const Case = struct { wanted: [2]bool, now: u64, wait: ?u64 };
    const cases = [_]Case{
        .{ .wanted = .{ true, true }, .now = 1_000_000, .wait = 200_000 },
        .{ .wanted = .{ true, false }, .now = 1_000_000, .wait = 4_000_000 },
        .{ .wanted = .{ false, true }, .now = 1_000_000, .wait = 200_000 },
        .{ .wanted = .{ false, false }, .now = 1_000_000, .wait = null },
        // One overdue is due now, not a wait wrapped round to forever.
        .{ .wanted = .{ false, true }, .now = 9_000_000, .wait = 0 },
    };
    for (cases) |case| try std.testing.expectEqual(case.wait, wait(&polls, &case.wanted, case.now));
}

test "a poll taken is due a period later, and a fresh one at once" {
    var poll = Poll{ .every_us = 500_000 };
    try std.testing.expect(poll.isDue(0));
    poll.ran(1_000_000);
    try std.testing.expect(!poll.isDue(1_499_999));
    try std.testing.expect(poll.isDue(1_500_000));
}
