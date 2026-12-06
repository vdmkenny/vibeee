//! When a service that went down is started again, and when it is given up
//! on (design/11-userspace.md §4.3).
//!
//! The decision half of init's supervision, apart from the process calls.
//! A failure, a non-zero exit or a name never registered, waits a backoff
//! that starts at `FIRST_US` and doubles with each failure in a row up to
//! `CAP_US`; a run that lasts `STABLE_US` ends the row. More than
//! `LOOP_LIMIT` failures inside `LOOP_WINDOW_US` trips the breaker, and the
//! service stays down until somebody asks for it. A clean exit under
//! `restart = always` is no failure: it waits `FIRST_US`, so one that exits
//! at once does not spin, and counts against nothing.

const std = @import("std");

pub const FIRST_US: u64 = 250_000;
pub const CAP_US: u64 = 30_000_000;
pub const LOOP_WINDOW_US: u64 = 60_000_000;
pub const LOOP_LIMIT = 5;
/// A run this long was real work: the next failure starts the row afresh.
pub const STABLE_US: u64 = LOOP_WINDOW_US;

pub const Death = enum {
    /// Exited with status zero.
    clean,
    /// Exited with another status, or never registered the name it promised.
    failed,
};

pub const Verdict = union(enum) {
    /// Start it again this many microseconds from now.
    after_us: u64,
    /// Tripped the breaker: leave it down.
    give_up,
};

/// One service's recent failures.
pub const Record = struct {
    /// Failures since its last stable run.
    in_a_row: u32 = 0,
    /// When the latest failures happened, oldest overwritten first.
    times: [LOOP_LIMIT + 1]u64 = @splat(0),
    kept: usize = 0,
    next: usize = 0,

    /// Judge a death `lifetime` after the start, at `now`.
    pub fn judge(self: *Record, death: Death, lifetime: u64, now: u64) Verdict {
        if (lifetime >= STABLE_US) self.in_a_row = 0;
        if (death == .clean) return .{ .after_us = FIRST_US };

        self.times[self.next] = now;
        self.next = (self.next + 1) % self.times.len;
        self.kept = @min(self.kept + 1, self.times.len);
        if (self.recent(now) > LOOP_LIMIT) return .give_up;

        const delay = backoff(self.in_a_row);
        self.in_a_row +|= 1;
        return .{ .after_us = delay };
    }

    /// Somebody asked for it: the row and the breaker start afresh.
    pub fn rearm(self: *Record) void {
        self.* = .{};
    }

    /// Failures inside the window that ends at `now`.
    fn recent(self: *const Record, now: u64) usize {
        var n: usize = 0;
        for (self.times[0..self.kept]) |at| {
            if (now -| at < LOOP_WINDOW_US) n += 1;
        }
        return n;
    }
};

/// The wait before the restart that follows `in_a_row` earlier failures.
fn backoff(in_a_row: u32) u64 {
    var delay = FIRST_US;
    for (0..in_a_row) |_| {
        delay *= 2;
        if (delay >= CAP_US) return CAP_US;
    }
    return delay;
}

const testing = std.testing;
const SECOND: u64 = 1_000_000;

test "each failure in a row doubles the wait, up to the cap" {
    var record = Record{};
    const expected = [_]u64{ 250_000, 500_000, 1_000_000, 2_000_000, 4_000_000 };
    var now: u64 = 0;
    for (expected) |wait| {
        // Spaced past the window, so the breaker stays out of it.
        now += LOOP_WINDOW_US;
        try testing.expectEqual(Verdict{ .after_us = wait }, record.judge(.failed, SECOND, now));
    }
    for (0..10) |_| {
        now += LOOP_WINDOW_US;
        _ = record.judge(.failed, SECOND, now);
    }
    try testing.expectEqual(Verdict{ .after_us = CAP_US }, record.judge(.failed, SECOND, now + LOOP_WINDOW_US));
}

test "a stable run starts the row afresh" {
    var record = Record{};
    _ = record.judge(.failed, SECOND, 0);
    _ = record.judge(.failed, SECOND, LOOP_WINDOW_US);
    try testing.expectEqual(Verdict{ .after_us = FIRST_US }, record.judge(.failed, STABLE_US, 3 * LOOP_WINDOW_US));
}

test "a sixth failure inside the window trips the breaker" {
    var record = Record{};
    for (0..LOOP_LIMIT) |i| {
        const verdict = record.judge(.failed, SECOND, i * SECOND);
        try testing.expect(verdict == .after_us);
    }
    try testing.expectEqual(Verdict.give_up, record.judge(.failed, SECOND, LOOP_LIMIT * SECOND));
}

test "failures spread past the window never trip it" {
    var record = Record{};
    for (0..20) |i| {
        const verdict = record.judge(.failed, SECOND, i * (LOOP_WINDOW_US / LOOP_LIMIT + SECOND));
        try testing.expect(verdict == .after_us);
    }
}

test "a clean exit waits the first backoff and counts against nothing" {
    var record = Record{};
    for (0..20) |i| {
        try testing.expectEqual(Verdict{ .after_us = FIRST_US }, record.judge(.clean, 0, i));
    }
    try testing.expectEqual(Verdict{ .after_us = FIRST_US }, record.judge(.failed, 0, 20));
}

test "asking for it re-arms the breaker" {
    var record = Record{};
    for (0..LOOP_LIMIT + 1) |i| _ = record.judge(.failed, SECOND, i);
    record.rearm();
    try testing.expectEqual(Verdict{ .after_us = FIRST_US }, record.judge(.failed, SECOND, LOOP_LIMIT + 2));
}
