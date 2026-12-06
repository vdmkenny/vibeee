//! Whether a running service still answers (design/11-userspace.md §4.3).
//!
//! The decision half of init's liveness check, apart from the calls. Every
//! `EVERY_US` init sends each service that registered a name an empty
//! request. Every server built on proto/endpoint.zig, and every other one on
//! this system, answers a request too short to read with a refusal, so any
//! reply at all is an answer. A call that fails, or is still unanswered
//! after `PATIENCE_US`, is a miss. `MISSES_LIMIT` misses in a row put the
//! service down, and its death is judged as a failure.
//!
//! The question costs a service nothing it does not already do: it needs no
//! timer of its own, only to keep reading its channel.

const std = @import("std");

pub const EVERY_US: u64 = 10_000_000;
/// How long one question waits. Generous: a service in the middle of a long
/// piece of work, such as usbd during a transfer, reads its channel only
/// between steps.
pub const PATIENCE_US: u64 = 5_000_000;
pub const MISSES_LIMIT = 2;

pub const Verdict = enum {
    /// Answered, or missed fewer than the limit.
    fine,
    /// Missed `MISSES_LIMIT` in a row.
    silent,
};

/// One service's liveness record.
pub const Watch = struct {
    /// When it is next asked. Zero while it is not watched.
    due_us: u64 = 0,
    missed: u8 = 0,

    /// Start watching a service that has just come up.
    pub fn arm(self: *Watch, now: u64) void {
        self.* = .{ .due_us = now + EVERY_US };
    }

    /// Stop watching: it is going, or gone.
    pub fn disarm(self: *Watch) void {
        self.* = .{};
    }

    pub fn due(self: *const Watch, now: u64) bool {
        return self.due_us != 0 and now >= self.due_us;
    }

    /// Record the outcome of the question asked at `now`.
    pub fn heard(self: *Watch, answered: bool, now: u64) Verdict {
        self.due_us = now + EVERY_US;
        if (answered) {
            self.missed = 0;
            return .fine;
        }
        self.missed += 1;
        if (self.missed < MISSES_LIMIT) return .fine;
        self.disarm();
        return .silent;
    }
};

const testing = std.testing;

test "a service is first asked one period after it comes up" {
    var watch = Watch{};
    try testing.expect(!watch.due(0));
    watch.arm(100);
    try testing.expect(!watch.due(100 + EVERY_US - 1));
    try testing.expect(watch.due(100 + EVERY_US));
}

test "two misses in a row put it down, an answer between them does not" {
    var watch = Watch{};
    watch.arm(0);
    try testing.expectEqual(Verdict.fine, watch.heard(false, EVERY_US));
    try testing.expectEqual(Verdict.fine, watch.heard(true, 2 * EVERY_US));
    try testing.expectEqual(Verdict.fine, watch.heard(false, 3 * EVERY_US));
    try testing.expectEqual(@as(u64, 4 * EVERY_US), watch.due_us);
    try testing.expectEqual(Verdict.silent, watch.heard(false, 4 * EVERY_US));
    // Put down: no longer asked.
    try testing.expect(!watch.due(10 * EVERY_US));
}

test "a service that always answers is never put down" {
    var watch = Watch{};
    watch.arm(0);
    for (1..100) |i| {
        try testing.expectEqual(Verdict.fine, watch.heard(true, i * EVERY_US));
    }
}
