//! The one blocking primitive uACPI asks its host for.
//!
//! A counting semaphore serves it as a lock, created with one unit, and as an
//! event, created with none. `platd` has one thread, so nothing but that
//! thread ever gives a unit: the count is a plain number, and what `glue.zig`
//! adds is how long to wait for the system control interrupt, the one source
//! that can give a unit while the thread is waiting.

const std = @import("std");

pub const Semaphore = struct {
    units: u32,

    /// Take one unit if there is one.
    pub fn take(self: *Semaphore) bool {
        if (self.units == 0) return false;
        self.units -= 1;
        return true;
    }

    /// Give one unit back. Saturates rather than wrapping: four billion
    /// unanswered signals is a fault in the signaller, and wrapping to zero
    /// would turn it into a hang elsewhere.
    pub fn give(self: *Semaphore) void {
        self.units +|= 1;
    }
};

const testing = std.testing;

test "a lock has one unit to take" {
    var lock = Semaphore{ .units = 1 };
    try testing.expect(lock.take());
    try testing.expect(!lock.take());
    lock.give();
    try testing.expect(lock.take());
}

test "an event counts every signal and a wait takes one" {
    var event = Semaphore{ .units = 0 };
    try testing.expect(!event.take());
    event.give();
    event.give();
    event.give();
    try testing.expect(event.take());
    try testing.expectEqual(@as(u32, 2), event.units);
    try testing.expect(event.take());
    try testing.expect(event.take());
    try testing.expect(!event.take());
}

test "a signal past the top saturates" {
    var event = Semaphore{ .units = std.math.maxInt(u32) };
    event.give();
    try testing.expectEqual(std.math.maxInt(u32), event.units);
}
