//! How the CMOS clock writes the time into its registers, and back.
//!
//! The decisions half of `cmos.zig`: the chip's two encodings (binary or
//! BCD) and two hour formats (24-hour, or 12-hour with a PM flag), chosen by
//! status register B (MC146818A datasheet, "Register B"; Intel ICH6 datasheet
//! section 23.4, RTC registers). Pure, so every encoding is a table entry in
//! a host test.

const std = @import("std");
const civil = @import("lib").civil;

/// Register A: the update in progress flag and the divider chain.
pub const StatusA = packed struct(u8) {
    rate: u4 = 0,
    divider: Divider = .normal,
    /// The registers are about to change; a read now may catch a carry.
    updating: bool = false,

    pub const Divider = enum(u3) {
        /// 32.768 kHz time base, counting.
        normal = 0b010,
        /// Held in reset: the next second starts a full second after
        /// release, which is what a fresh time is written under.
        reset = 0b110,
        _,
    };
};

/// Register B: how the clock encodes what it reports, and the SET bit that
/// holds its updates while the time is written.
pub const StatusB = packed struct(u8) {
    daylight_saving: bool = false,
    hours_24: bool = false,
    binary: bool = false,
    square_wave: bool = false,
    update_interrupt: bool = false,
    alarm_interrupt: bool = false,
    periodic_interrupt: bool = false,
    /// Updates held: the registers stand still until it clears.
    set: bool = false,
};

/// The six registers that hold the time, as the chip encodes them.
pub const Registers = struct {
    second: u8,
    minute: u8,
    hour: u8,
    day: u8,
    month: u8,
    year: u8,
};

pub const DateTime = civil.Civil;

/// One BCD byte: two decimal digits.
const Bcd = packed struct(u8) {
    ones: u4,
    tens: u4,
};

/// The hours register in 12-hour format: the hour, 1 to 12, and PM.
const Hours12 = packed struct(u8) {
    hour: u7,
    pm: bool,
};

/// The two year digits run from 1970 to 2069. There is no century register
/// worth trusting across chipsets, so the window is pinned: this machine
/// cannot predate its own manufacture, and a dead battery reads back as 2000.
const WINDOW_START = 1970;

fn fromDigits(value: u8, binary: bool) u8 {
    if (binary) return value;
    const digits: Bcd = @bitCast(value);
    return @as(u8, digits.tens) * 10 + digits.ones;
}

fn toDigits(value: u8, binary: bool) u8 {
    if (binary) return value;
    return @bitCast(Bcd{ .ones = @intCast(value % 10), .tens = @intCast(value / 10) });
}

pub fn decode(raw: Registers, format: StatusB) DateTime {
    const b = format.binary;
    const hour = if (format.hours_24) fromDigits(raw.hour, b) else blk: {
        const twelve: Hours12 = @bitCast(raw.hour);
        const h = fromDigits(twelve.hour, b) % 12;
        break :blk if (twelve.pm) h + 12 else h;
    };
    const year = fromDigits(raw.year, b);
    return .{
        .year = if (year >= WINDOW_START % 100) 1900 + @as(u16, year) else 2000 + @as(u16, year),
        .month = fromDigits(raw.month, b),
        .day = fromDigits(raw.day, b),
        .hour = hour,
        .minute = fromDigits(raw.minute, b),
        .second = fromDigits(raw.second, b),
    };
}

/// The registers for `t` in the chip's format, or null for a time the two
/// year digits cannot hold.
pub fn encode(t: DateTime, format: StatusB) ?Registers {
    if (t.year < WINDOW_START or t.year >= WINDOW_START + 100) return null;
    const b = format.binary;
    const hour = if (format.hours_24) toDigits(t.hour, b) else blk: {
        const h = t.hour % 12;
        break :blk @as(u8, @bitCast(Hours12{
            .hour = @intCast(toDigits(if (h == 0) 12 else h, b)),
            .pm = t.hour >= 12,
        }));
    };
    return .{
        .second = toDigits(t.second, b),
        .minute = toDigits(t.minute, b),
        .hour = hour,
        .day = toDigits(t.day, b),
        .month = toDigits(t.month, b),
        .year = toDigits(@intCast(t.year % 100), b),
    };
}

/// True when the clock is obviously not set: a flat coin cell reads as an
/// impossible or epoch date, and anything depending on time should know.
pub fn looksUnset(dt: DateTime) bool {
    return dt.year < 2000 or dt.month == 0 or dt.month > 12 or dt.day == 0 or dt.day > 31;
}

test "the time reads from every register format the chip has" {
    const Case = struct { format: StatusB, raw: Registers, time: DateTime };
    const bcd24 = StatusB{ .hours_24 = true };
    const bin24 = StatusB{ .hours_24 = true, .binary = true };
    const bcd12 = StatusB{};
    const bin12 = StatusB{ .binary = true };
    const cases = [_]Case{
        .{ .format = bcd24, .raw = .{ .second = 0x58, .minute = 0x59, .hour = 0x23, .day = 0x31, .month = 0x12, .year = 0x26 }, .time = .{ .year = 2026, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 58 } },
        .{ .format = bin24, .raw = .{ .second = 58, .minute = 59, .hour = 23, .day = 31, .month = 12, .year = 26 }, .time = .{ .year = 2026, .month = 12, .day = 31, .hour = 23, .minute = 59, .second = 58 } },
        // Twelve-hour: 12 AM is midnight, 12 PM is noon, PM is bit 7.
        .{ .format = bcd12, .raw = .{ .second = 0, .minute = 0x30, .hour = 0x12, .day = 1, .month = 1, .year = 0x07 }, .time = .{ .year = 2007, .month = 1, .day = 1, .hour = 0, .minute = 30, .second = 0 } },
        .{ .format = bcd12, .raw = .{ .second = 0, .minute = 0, .hour = 0x92, .day = 1, .month = 1, .year = 0x07 }, .time = .{ .year = 2007, .month = 1, .day = 1, .hour = 12, .minute = 0, .second = 0 } },
        .{ .format = bin12, .raw = .{ .second = 0, .minute = 0, .hour = 0x81, .day = 1, .month = 1, .year = 7 }, .time = .{ .year = 2007, .month = 1, .day = 1, .hour = 13, .minute = 0, .second = 0 } },
        // The window: 70 is 1970, 69 is 2069.
        .{ .format = bin24, .raw = .{ .second = 0, .minute = 0, .hour = 0, .day = 1, .month = 1, .year = 70 }, .time = .{ .year = 1970, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 } },
        .{ .format = bin24, .raw = .{ .second = 0, .minute = 0, .hour = 0, .day = 1, .month = 1, .year = 69 }, .time = .{ .year = 2069, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.time, decode(case.raw, case.format));
        // And written back, the same registers.
        try std.testing.expectEqual(case.raw, encode(case.time, case.format).?);
    }
}

test "a time outside the two year digits is not written" {
    const at = DateTime{ .year = 2070, .month = 1, .day = 1, .hour = 0, .minute = 0, .second = 0 };
    try std.testing.expectEqual(@as(?Registers, null), encode(at, .{ .hours_24 = true }));
    var before = at;
    before.year = 1969;
    try std.testing.expectEqual(@as(?Registers, null), encode(before, .{ .hours_24 = true }));
}

test "the status registers' bits are where the datasheet puts them" {
    try std.testing.expectEqual(@as(u8, 0xA6), @as(u8, @bitCast(StatusA{ .rate = 6, .updating = true })));
    try std.testing.expectEqual(@as(u8, 0x60), @as(u8, @bitCast(StatusA{ .divider = .reset })));
    try std.testing.expectEqual(@as(u8, 0x26), @as(u8, @bitCast(StatusA{ .rate = 6 })));
    try std.testing.expectEqual(@as(u8, 0x80), @as(u8, @bitCast(StatusB{ .set = true })));
    try std.testing.expectEqual(@as(u8, 0x04), @as(u8, @bitCast(StatusB{ .binary = true })));
    try std.testing.expectEqual(@as(u8, 0x02), @as(u8, @bitCast(StatusB{ .hours_24 = true })));
}
