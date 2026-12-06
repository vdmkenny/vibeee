//! Ending the session: the machine powers off or restarts once every
//! window has gone.
//!
//! Every window is asked to close first, so a program with unsaved work asks
//! about it the way it does when its own window is closed. The ending waits
//! for the last window. A person can cancel it at any point. After
//! `ANYWAY_AFTER_US` they are also offered to go on regardless, for a
//! program that neither closes nor asks. An ending nobody started, the
//! battery running out, cannot wait for anybody: it goes on by itself after
//! `UNATTENDED_US`.

const std = @import("std");

pub const ANYWAY_AFTER_US: u64 = 10_000_000;
pub const UNATTENDED_US: u64 = 30_000_000;

pub const Way = enum { off, restart };

pub const Who = enum {
    /// Somebody chose it, and is there to answer.
    person,
    /// The machine started it, and maybe nobody is there.
    unattended,
};

pub const Step = enum { wait, go };

pub const Ending = struct {
    way: Way,
    who: Who,
    since_us: u64,

    pub fn step(self: Ending, windows_left: usize, now: u64) Step {
        if (windows_left == 0) return .go;
        if (self.who == .unattended and now >= self.since_us + UNATTENDED_US) return .go;
        return .wait;
    }

    /// Whether the person is offered to go on with windows still open.
    pub fn offersAnyway(self: Ending, now: u64) bool {
        return self.who == .person and now >= self.since_us + ANYWAY_AFTER_US;
    }

    /// The next moment the ending changes by itself, null when it does not.
    pub fn nextMoment(self: Ending, now: u64) ?u64 {
        const at = self.since_us + switch (self.who) {
            .person => ANYWAY_AFTER_US,
            .unattended => UNATTENDED_US,
        };
        return if (at > now) at else null;
    }

    /// What it is doing, for the notice: "Shutting down".
    pub fn doing(self: Ending) []const u8 {
        return switch (self.way) {
            .off => "Shutting down",
            .restart => "Restarting",
        };
    }

    /// The choice that goes on regardless: "Shut down anyway".
    pub fn anyway(self: Ending) []const u8 {
        return switch (self.way) {
            .off => "Shut down anyway",
            .restart => "Restart anyway",
        };
    }
};

const testing = std.testing;
const SECOND: u64 = 1_000_000;

test "an ending goes once the last window has gone, and not before" {
    const ending = Ending{ .way = .off, .who = .person, .since_us = 100 * SECOND };
    try testing.expectEqual(Step.wait, ending.step(2, 101 * SECOND));
    try testing.expectEqual(Step.wait, ending.step(1, 1000 * SECOND));
    try testing.expectEqual(Step.go, ending.step(0, 101 * SECOND));
}

test "a person is offered to go on after ten seconds, and is never overruled" {
    const ending = Ending{ .way = .restart, .who = .person, .since_us = 0 };
    try testing.expect(!ending.offersAnyway(ANYWAY_AFTER_US - 1));
    try testing.expect(ending.offersAnyway(ANYWAY_AFTER_US));
    try testing.expectEqual(@as(?u64, ANYWAY_AFTER_US), ending.nextMoment(0));
    try testing.expectEqual(@as(?u64, null), ending.nextMoment(ANYWAY_AFTER_US));
    try testing.expectEqualStrings("Restart anyway", ending.anyway());
}

test "an unattended ending goes on by itself after thirty seconds" {
    const ending = Ending{ .way = .off, .who = .unattended, .since_us = 0 };
    try testing.expectEqual(Step.wait, ending.step(1, UNATTENDED_US - 1));
    try testing.expectEqual(Step.go, ending.step(1, UNATTENDED_US));
    try testing.expect(!ending.offersAnyway(UNATTENDED_US));
    try testing.expectEqual(@as(?u64, UNATTENDED_US), ending.nextMoment(0));
}
