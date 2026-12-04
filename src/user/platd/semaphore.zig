//! The one blocking primitive uACPI asks its host for.
//!
//! A counting semaphore serves it as a lock, created with one unit, and as an
//! event, created with none. `platd` has one thread, so nothing but that
//! thread ever gives a unit: the count is a plain number. While the thread
//! waits, the one source that can give a unit is the system control
//! interrupt, which `glue.zig` services inside the wait. Here is how long a
//! wait lasts; there is what it does in the meantime.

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

/// uACPI's timeout for a wait with no end.
pub const FOREVER: u16 = 0xFFFF;

/// How long one wait may last, in microseconds since boot.
pub const Bound = union(enum) {
    /// Look once and do not wait.
    at_once,
    /// Until the time the caller asked for, which AML `Wait` and `Acquire`
    /// are owed in full.
    until: u64,
    /// A wait asked to last forever, cut to the budget.
    budget: u64,
};

/// What a wait does next.
pub const Step = union(enum) {
    taken,
    timed_out,
    /// Wait up to this many microseconds for a unit, then look again.
    wait: u64,
};

/// How long a wait with no end may wait before it gives up.
///
/// uACPI waits forever for the firmware to release the global lock, and asks
/// sixty-five thousand times. A firmware that has not released it in a tenth
/// of a second is not about to, so a wait without end that runs out marks the
/// budget spent, and every one after it answers at once until some wait takes
/// a unit: the retry loop then runs itself out, and the next acquisition
/// starts with the full budget. Waits with a time of their own are not
/// touched by it.
pub const Waits = struct {
    spent: bool = false,

    pub const BUDGET_US: u64 = 100_000;

    pub fn bound(self: *const Waits, millis: u16, now_us: u64) Bound {
        return switch (millis) {
            0 => .at_once,
            FOREVER => if (self.spent) .at_once else .{ .budget = now_us + BUDGET_US },
            else => .{ .until = now_us + @as(u64, millis) * std.time.us_per_ms },
        };
    }

    pub fn step(self: *Waits, units: *Semaphore, limit: Bound, now_us: u64) Step {
        if (units.take()) {
            self.spent = false;
            return .taken;
        }
        const deadline = switch (limit) {
            .at_once => return .timed_out,
            .until, .budget => |at| at,
        };
        if (now_us < deadline) return .{ .wait = deadline - now_us };
        if (limit == .budget) self.spent = true;
        return .timed_out;
    }
};

const testing = std.testing;

test "every step a wait can take is reachable" {
    var seen = std.EnumSet(std.meta.Tag(Step)).empty;
    var waits = Waits{};
    var full = Semaphore{ .units = 1 };
    var empty = Semaphore{ .units = 0 };

    seen.insert(waits.step(&full, .at_once, 0));
    seen.insert(waits.step(&empty, .at_once, 0));
    seen.insert(waits.step(&empty, .{ .until = 10 }, 0));
    try testing.expect(seen.eql(.full));
}

test "a wait with a time of its own lasts that long" {
    var waits = Waits{};
    var event = Semaphore{ .units = 0 };

    // AML `Wait (EVT, 500)`, half a second from one millisecond after boot.
    const limit = waits.bound(500, 1000);
    try testing.expectEqual(Bound{ .until = 501_000 }, limit);
    try testing.expectEqual(Step{ .wait = 500_000 }, waits.step(&event, limit, 1000));
    try testing.expectEqual(Step{ .wait = 1 }, waits.step(&event, limit, 500_999));
    try testing.expectEqual(Step.timed_out, waits.step(&event, limit, 501_000));

    // A signal partway through ends it.
    event.give();
    try testing.expectEqual(Step.taken, waits.step(&event, limit, 250_000));
}

test "a wait of no time looks once" {
    var waits = Waits{};
    var event = Semaphore{ .units = 0 };

    try testing.expectEqual(Bound.at_once, waits.bound(0, 77));
    try testing.expectEqual(Step.timed_out, waits.step(&event, .at_once, 77));
    event.give();
    try testing.expectEqual(Step.taken, waits.step(&event, .at_once, 77));
}

test "waits without end share one budget until a unit is taken" {
    var waits = Waits{};
    var lock_event = Semaphore{ .units = 0 };

    const first = waits.bound(FOREVER, 0);
    try testing.expectEqual(Bound{ .budget = Waits.BUDGET_US }, first);
    try testing.expectEqual(Step{ .wait = Waits.BUDGET_US }, waits.step(&lock_event, first, 0));
    try testing.expectEqual(Step.timed_out, waits.step(&lock_event, first, Waits.BUDGET_US));

    // Spent: the retries answer at once.
    try testing.expectEqual(Bound.at_once, waits.bound(FOREVER, Waits.BUDGET_US + 5));

    // A wait with its own time still gets all of it.
    try testing.expectEqual(Bound{ .until = 1_000 + 20_000 }, waits.bound(20, 1_000));

    // A unit taken anywhere refills it.
    var lock = Semaphore{ .units = 1 };
    try testing.expectEqual(Step.taken, waits.step(&lock, .at_once, 0));
    try testing.expectEqual(Bound{ .budget = 9 + Waits.BUDGET_US }, waits.bound(FOREVER, 9));
}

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
