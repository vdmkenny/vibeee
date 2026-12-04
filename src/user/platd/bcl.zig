//! The brightness levels a panel's `_BCL` lists, and steps through them.
//!
//! `_BCL` is a package of percentages: the level the firmware uses on mains,
//! the level it uses on battery, then every level the panel supports, in no
//! promised order. `_BCM` takes only one of those values and `_BQC` answers
//! one (ACPI 6.5, Appendix B.6.2 to B.6.4). A caller sees a step index into
//! the levels sorted ascending, as Linux does (acpi_video_init_brightness in
//! drivers/acpi/acpi_video.c sorts the list and folds the mains and battery
//! levels into it when they are missing).

const std = @import("std");

/// Levels are percentages, so a panel lists at most this many distinct ones.
pub const MOST = 101;

pub const Levels = struct {
    values: [MOST]u8 = undefined,
    count: usize = 0,

    /// The distinct percentages in `entries`, ascending. Every entry counts,
    /// the mains and battery levels included; one above 100 is not a
    /// percentage and is left out. Null when nothing is left.
    pub fn of(entries: []const u64) ?Levels {
        var present: [MOST]bool = @splat(false);
        for (entries) |entry| {
            if (entry < MOST) present[@intCast(entry)] = true;
        }
        var self: Levels = .{};
        for (present, 0..) |listed, percent| {
            if (!listed) continue;
            self.values[self.count] = @intCast(percent);
            self.count += 1;
        }
        return if (self.count == 0) null else self;
    }

    /// The highest step.
    pub fn top(self: *const Levels) u32 {
        return @intCast(self.count - 1);
    }

    /// The percentage for step `at`, the top one for a step past it.
    pub fn value(self: *const Levels, at: u32) u8 {
        return self.values[@min(at, self.top())];
    }

    /// The step whose percentage is nearest `percent`, the lower on a tie.
    /// `_BQC` should answer a listed value; a firmware that answers another
    /// is read as the level closest to it.
    pub fn step(self: *const Levels, percent: u64) u32 {
        var best: usize = 0;
        for (self.values[0..self.count], 0..) |listed, i| {
            if (distance(listed, percent) < distance(self.values[best], percent)) best = i;
        }
        return @intCast(best);
    }

    fn distance(listed: u8, percent: u64) u64 {
        return if (listed > percent) listed - percent else percent - listed;
    }
};

const testing = std.testing;

test "the levels are the listed percentages, ascending and once each" {
    // Mains 100, battery 40, then a list out of order with a repeat.
    const levels = Levels.of(&.{ 100, 40, 10, 70, 40, 100, 25 }).?;
    try testing.expectEqualSlices(u8, &.{ 10, 25, 40, 70, 100 }, levels.values[0..levels.count]);
    try testing.expectEqual(@as(u32, 4), levels.top());
}

test "a mains or battery level missing from the list is still a step" {
    const levels = Levels.of(&.{ 90, 30, 20, 60, 100 }).?;
    try testing.expectEqualSlices(u8, &.{ 20, 30, 60, 90, 100 }, levels.values[0..levels.count]);
}

test "a value above 100 is no level, and a list of none is no panel" {
    const levels = Levels.of(&.{ 100, 50, 0, 255, 100 }).?;
    try testing.expectEqualSlices(u8, &.{ 0, 50, 100 }, levels.values[0..levels.count]);
    try testing.expectEqual(@as(?Levels, null), Levels.of(&.{ 200, 300 }));
    try testing.expectEqual(@as(?Levels, null), Levels.of(&.{}));
}

test "a step is a listed value and a listed value is its step" {
    const levels = Levels.of(&.{ 100, 40, 10, 25, 40, 70, 100 }).?;
    for (0..levels.count) |i| {
        const at: u32 = @intCast(i);
        try testing.expectEqual(at, levels.step(levels.value(at)));
    }
    // One step up from 25 is 40, not 26.
    try testing.expectEqual(@as(u8, 40), levels.value(levels.step(25) + 1));
    try testing.expectEqual(@as(u8, 100), levels.value(99));
}

test "an unlisted answer reads as the nearest level, the lower on a tie" {
    const levels = Levels.of(&.{ 100, 40, 10, 40, 70, 100 }).?;
    try testing.expectEqual(@as(u32, 1), levels.step(45));
    try testing.expectEqual(@as(u32, 1), levels.step(55));
    try testing.expectEqual(@as(u32, 2), levels.step(56));
    try testing.expectEqual(@as(u32, 0), levels.step(0));
    try testing.expectEqual(@as(u32, 3), levels.step(1000));
}
