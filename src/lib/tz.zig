//! Local time: which offset from UTC a place keeps at a given moment.
//!
//! The clock is UTC throughout (`civil.zig`); a time zone is applied only
//! where a time is shown. A zone is kept as its current rule, a POSIX TZ
//! string (POSIX.1-2017 XBD 8.3, with the extensions of RFC 8536 3.3.1),
//! which is what the IANA tzdb's TZif footer carries: `CET-1CEST,M3.5.0,
//! M10.5.0/3` is an hour east of UTC, two in summer, from the last Sunday of
//! March at 02:00 to the last Sunday of October at 03:00. The rules of every
//! zone are in `tz/zones.zig`, generated from the vendored tzdb. No history:
//! a moment before a zone's current rule is shown in that rule. A change the
//! tzdb schedules outside any rule, as Gaza's and Hebron's around Ramadan,
//! is not kept either.
//!
//! Pure and host-tested.

const std = @import("std");
const civil = @import("civil.zig");
const str = @import("str.zig");

pub const zones = @import("tz/zones.zig");
pub const choosing = @import("tz/choosing.zig");

/// The zone a machine keeps before anybody chooses one.
pub const UTC = "UTC";

/// A name and an offset kept together: `CET`, an hour east.
pub const Shift = struct {
    /// As the rule spells it, without the `<>` a numeric name is quoted in.
    name: []const u8,
    /// Seconds east of UTC: local time is UTC plus this.
    east: i32,
};

/// The day a change falls on, in one of the rule's three forms.
pub const Day = union(enum) {
    /// `Jn`: 1 to 365, February 29 never counted.
    julian: u16,
    /// `n`: 0 to 365, February 29 counted in a leap year.
    ordinal: u16,
    /// `Mm.w.d`: day `d` (0 is Sunday) of week `w` of month `m`, week 5
    /// being the last such day in the month.
    weekday: struct { month: u8, week: u8, day: u3 },
};

/// One change between standard and daylight time.
pub const Change = struct {
    day: Day,
    /// Local time of day of the change, in the time in force before it.
    /// Up to 167 hours either way (RFC 8536 3.3.1).
    at: i32 = 2 * 3600,
};

pub const Daylight = struct {
    shift: Shift,
    start: Change,
    end: Change,
};

pub const Rule = struct {
    standard: Shift,
    daylight: ?Daylight = null,

    /// The shift in force at `utc`, in seconds since the epoch.
    pub fn at(self: Rule, utc: i64) Shift {
        const daylight = self.daylight orelse return self.standard;
        const year = civil.fromEpoch(utc + self.standard.east).year;
        const start = changeAt(daylight.start, year) - self.standard.east;
        const end = changeAt(daylight.end, year) - daylight.shift.east;
        const summer = if (start < end)
            utc >= start and utc < end
        else
            !(utc >= end and utc < start);
        return if (summer) daylight.shift else self.standard;
    }

    /// Local time at `utc`, in seconds since the epoch as a clock on the
    /// wall reads it.
    pub fn local(self: Rule, utc: i64) i64 {
        return utc + self.at(utc).east;
    }

    /// The UTC moment a wall clock keeping this rule reads as `wall`. A
    /// repeated reading is the first; one skipped by a change takes the
    /// shift before it. RFC 5545 §3.3.5.
    pub fn utcOf(self: Rule, wall: i64) i64 {
        const daylight = self.daylight orelse return wall - self.standard.east;
        const summer = wall - daylight.shift.east;
        const winter = wall - self.standard.east;
        const first = @min(summer, winter);
        const second = @max(summer, winter);
        if (self.local(first) == wall) return first;
        if (self.local(second) == wall) return second;
        // In the gap: the shift in force just before it.
        return wall - self.at(first).east;
    }
};

pub const Error = error{Malformed};

/// The rule a POSIX TZ string states.
pub fn parse(text: []const u8) Error!Rule {
    var reader = Reader{ .text = text };
    const standard_name = try reader.name();
    const standard = Shift{ .name = standard_name, .east = -(try reader.offset(24)) };
    if (reader.done()) return .{ .standard = standard };

    const daylight_name = try reader.name();
    var daylight = Shift{ .name = daylight_name, .east = standard.east + 3600 };
    if (!reader.done() and reader.peek() != ',') daylight.east = -(try reader.offset(24));

    // A daylight name with no rule takes the rule tzcode falls back to.
    var start = Change{ .day = .{ .weekday = .{ .month = 3, .week = 2, .day = 0 } } };
    var end = Change{ .day = .{ .weekday = .{ .month = 11, .week = 1, .day = 0 } } };
    if (!reader.done()) {
        try reader.expect(',');
        start = try reader.change();
        try reader.expect(',');
        end = try reader.change();
    }
    if (!reader.done()) return error.Malformed;
    return .{ .standard = standard, .daylight = .{ .shift = daylight, .start = start, .end = end } };
}

/// A zone: its tzdb name, kept as the table spells it, and its rule.
pub const Place = struct {
    name: []const u8,
    rule: Rule,
};

pub const universal = Rule{ .standard = .{ .name = "UTC", .east = 0 } };
pub const utc_place = Place{ .name = UTC, .rule = universal };

/// The zone by its tzdb name, or null for a name the table does not have.
/// `UTC` is always known.
pub fn placeOf(name: []const u8) ?Place {
    if (std.mem.eql(u8, name, UTC)) return utc_place;
    for (zones.zones) |zone| {
        if (std.mem.eql(u8, zone.name, name)) return .{ .name = zone.name, .rule = parse(zone.rule) catch return null };
    }
    return null;
}

/// The zone by name, falling back to UTC for a name that is not one.
pub fn placeFor(name: []const u8) Place {
    return placeOf(name) orelse utc_place;
}

/// `UTC+01:00`, `UTC-03:30`, or `UTC` for no offset: how far east of UTC a
/// shift is, as a person reads it.
pub fn writeOffset(into: *str.Builder, east: i32) void {
    into.text("UTC");
    if (east == 0) return;
    into.byte(if (east > 0) '+' else '-');
    const minutes: u32 = @abs(east) / 60;
    twoDigits(into, minutes / 60);
    into.byte(':');
    twoDigits(into, minutes % 60);
}

/// `Europe/Brussels, CET (UTC+01:00)`: a zone, and the shift it keeps at
/// `utc`. A zone whose shift has its own name, as `UTC` does, is named once.
pub fn writePlace(into: *str.Builder, place: Place, utc: i64) void {
    const shift = place.rule.at(utc);
    into.text(place.name);
    if (std.mem.eql(u8, place.name, shift.name)) return;
    into.text(", ");
    into.text(shift.name);
    into.text(" (");
    writeOffset(into, shift.east);
    into.text(")");
}

fn twoDigits(into: *str.Builder, value: u32) void {
    into.byte('0' + @as(u8, @intCast(value / 10 % 10)));
    into.byte('0' + @as(u8, @intCast(value % 10)));
}

/// Seconds from the start of `year` (local) to a change, plus its time.
fn changeAt(change: Change, year: u16) i64 {
    const first = civil.daysFromCivil(year, 1, 1);
    const day: i64 = switch (change.day) {
        .julian => |n| blk: {
            // February 29 is not counted: from March on, a leap year is a
            // day later than the number says.
            const late = n >= 60 and isLeap(year);
            break :blk first + n - 1 + @intFromBool(late);
        },
        .ordinal => |n| first + n,
        .weekday => |w| blk: {
            const month_first = civil.daysFromCivil(year, w.month, 1);
            const first_weekday = civil.weekdayFromDays(@intCast(month_first));
            var day = month_first + @mod(@as(i64, w.day) - first_weekday, 7) + 7 * (@as(i64, w.week) - 1);
            const next_month = if (w.month == 12)
                civil.daysFromCivil(@as(i32, year) + 1, 1, 1)
            else
                civil.daysFromCivil(year, w.month + 1, 1);
            while (day >= next_month) day -= 7;
            break :blk day;
        },
    };
    return day * civil.SECONDS_PER_DAY + change.at;
}

fn isLeap(year: u16) bool {
    return (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
}

const Reader = struct {
    text: []const u8,
    at: usize = 0,

    fn done(self: *Reader) bool {
        return self.at == self.text.len;
    }

    fn peek(self: *Reader) u8 {
        return self.text[self.at];
    }

    fn expect(self: *Reader, c: u8) Error!void {
        if (self.done() or self.peek() != c) return error.Malformed;
        self.at += 1;
    }

    /// Three or more letters, or anything but `>` inside `<>`.
    fn name(self: *Reader) Error![]const u8 {
        if (!self.done() and self.peek() == '<') {
            const close = std.mem.findScalarPos(u8, self.text, self.at, '>') orelse return error.Malformed;
            const quoted = self.text[self.at + 1 .. close];
            self.at = close + 1;
            if (quoted.len < 3) return error.Malformed;
            return quoted;
        }
        const from = self.at;
        while (!self.done() and std.ascii.isAlphabetic(self.peek())) self.at += 1;
        if (self.at - from < 3) return error.Malformed;
        return self.text[from..self.at];
    }

    /// `[+-]hh[:mm[:ss]]`, in seconds, hours up to `hours`.
    fn offset(self: *Reader, hours: u8) Error!i32 {
        var sign: i32 = 1;
        if (!self.done() and (self.peek() == '+' or self.peek() == '-')) {
            if (self.peek() == '-') sign = -1;
            self.at += 1;
        }
        var total: i32 = @as(i32, try self.number(hours)) * 3600;
        if (!self.done() and self.peek() == ':') {
            self.at += 1;
            total += @as(i32, try self.number(59)) * 60;
            if (!self.done() and self.peek() == ':') {
                self.at += 1;
                total += try self.number(59);
            }
        }
        return sign * total;
    }

    fn number(self: *Reader, most: u16) Error!u16 {
        const from = self.at;
        var value: u16 = 0;
        while (!self.done() and std.ascii.isDigit(self.peek())) : (self.at += 1) {
            value = std.math.mul(u16, value, 10) catch return error.Malformed;
            value = std.math.add(u16, value, self.peek() - '0') catch return error.Malformed;
        }
        if (self.at == from or value > most) return error.Malformed;
        return value;
    }

    fn change(self: *Reader) Error!Change {
        var result = Change{ .day = undefined };
        if (self.done()) return error.Malformed;
        switch (self.peek()) {
            'J' => {
                self.at += 1;
                const n = try self.number(365);
                if (n == 0) return error.Malformed;
                result.day = .{ .julian = n };
            },
            'M' => {
                self.at += 1;
                const month = try self.number(12);
                try self.expect('.');
                const week = try self.number(5);
                try self.expect('.');
                const day = try self.number(6);
                if (month == 0 or week == 0) return error.Malformed;
                result.day = .{ .weekday = .{ .month = @intCast(month), .week = @intCast(week), .day = @intCast(day) } };
            },
            else => result.day = .{ .ordinal = try self.number(365) },
        }
        if (!self.done() and self.peek() == '/') {
            self.at += 1;
            result.at = try self.offset(167);
        }
        return result;
    }
};

const testing = std.testing;

fn moment(year: u16, month: u8, day: u8, hour: u8, minute: u8) i64 {
    return civil.toEpoch(.{ .year = year, .month = month, .day = day, .hour = hour, .minute = minute, .second = 0 });
}

test "Brussels changes at 01:00 UTC on the last Sundays of March and October" {
    const brussels = placeOf("Europe/Brussels").?.rule;
    // 2026: March 29 and October 25.
    try testing.expectEqual(@as(i32, 3600), brussels.at(moment(2026, 3, 29, 0, 59)).east);
    try testing.expectEqual(@as(i32, 7200), brussels.at(moment(2026, 3, 29, 1, 0)).east);
    try testing.expectEqualStrings("CEST", brussels.at(moment(2026, 7, 1, 12, 0)).name);
    try testing.expectEqual(@as(i32, 7200), brussels.at(moment(2026, 10, 25, 0, 59)).east);
    try testing.expectEqual(@as(i32, 3600), brussels.at(moment(2026, 10, 25, 1, 0)).east);
    try testing.expectEqualStrings("CET", brussels.at(moment(2026, 12, 6, 9, 0)).name);
}

test "a wall reading is the moment it names, the first where it repeats" {
    const brussels = placeOf("Europe/Brussels").?.rule;
    // An ordinary winter and summer reading.
    try testing.expectEqual(moment(2026, 12, 6, 13, 30), brussels.utcOf(moment(2026, 12, 6, 14, 30)));
    try testing.expectEqual(moment(2026, 7, 1, 10, 0), brussels.utcOf(moment(2026, 7, 1, 12, 0)));
    // 02:30 on 25 October happens in summer time and again in winter time.
    try testing.expectEqual(moment(2026, 10, 25, 0, 30), brussels.utcOf(moment(2026, 10, 25, 2, 30)));
    // 02:30 on 29 March never happens: read with winter's shift, 03:30.
    const gap = brussels.utcOf(moment(2026, 3, 29, 2, 30));
    try testing.expectEqual(moment(2026, 3, 29, 1, 30), gap);
    try testing.expectEqual(moment(2026, 3, 29, 3, 30), brussels.local(gap));
    // A zone with no daylight time takes its one shift.
    try testing.expectEqual(moment(2026, 12, 6, 14, 30), universal.utcOf(moment(2026, 12, 6, 14, 30)));
}

test "a southern zone's wall readings convert on both sides of the year" {
    const sydney = placeOf("Australia/Sydney").?.rule;
    try testing.expectEqual(moment(2026, 12, 31, 13, 0), sydney.utcOf(moment(2027, 1, 1, 0, 0)));
    try testing.expectEqual(moment(2026, 6, 30, 14, 0), sydney.utcOf(moment(2026, 7, 1, 0, 0)));
}

test "a southern zone keeps daylight time across the new year" {
    // Sydney: AEST-10AEDT,M10.1.0,M4.1.0/3. 2026: April 5 03:00 AEDT is
    // 16:00 UTC on April 4; October 4 02:00 AEST is 16:00 UTC on October 3.
    const sydney = placeOf("Australia/Sydney").?.rule;
    try testing.expectEqual(@as(i32, 11 * 3600), sydney.at(moment(2026, 1, 15, 0, 0)).east);
    try testing.expectEqual(@as(i32, 11 * 3600), sydney.at(moment(2026, 4, 4, 15, 59)).east);
    try testing.expectEqual(@as(i32, 10 * 3600), sydney.at(moment(2026, 4, 4, 16, 0)).east);
    try testing.expectEqual(@as(i32, 10 * 3600), sydney.at(moment(2026, 10, 3, 15, 59)).east);
    try testing.expectEqual(@as(i32, 11 * 3600), sydney.at(moment(2026, 10, 3, 16, 0)).east);
}

test "quoted names, minutes, and hours past a day are read" {
    const tehran = try parse("<+0330>-3:30");
    try testing.expectEqualStrings("+0330", tehran.standard.name);
    try testing.expectEqual(@as(i32, 3 * 3600 + 1800), tehran.standard.east);
    try testing.expect(tehran.daylight == null);

    // Santiago: changes at 24:00 on the first Saturday, the Sunday's 00:00.
    const santiago = try parse("<-04>4<-03>,M9.1.6/24,M4.1.6/24");
    try testing.expectEqual(@as(i32, -3 * 3600), santiago.daylight.?.shift.east);
    try testing.expectEqual(@as(i32, 24 * 3600), santiago.daylight.?.start.at);
    // 2026: Saturday September 5, 24:00 at -04 is 04:00 UTC September 6.
    try testing.expectEqual(@as(i32, -4 * 3600), santiago.at(moment(2026, 9, 6, 3, 59)).east);
    try testing.expectEqual(@as(i32, -3 * 3600), santiago.at(moment(2026, 9, 6, 4, 0)).east);

    // A negative change time, as Nuuk's rule has.
    const nuuk = try parse("<-02>2<-01>,M3.5.0/-1,M10.5.0/0");
    try testing.expectEqual(@as(i32, -3600), nuuk.daylight.?.start.at);
}

test "a zone in daylight time all year is in it all year" {
    // RFC 8536 3.3.1's example of permanent daylight time.
    const always = try parse("EST5EDT,0/0,J365/25");
    try testing.expectEqualStrings("EDT", always.at(moment(2026, 1, 1, 6, 0)).name);
    try testing.expectEqualStrings("EDT", always.at(moment(2026, 7, 1, 0, 0)).name);
    try testing.expectEqualStrings("EDT", always.at(moment(2026, 12, 31, 23, 0)).name);
}

test "the Julian form never counts February 29, the ordinal form does" {
    const leap: u16 = 2028;
    // J60 is March 1 in any year; 59 is February 29 in a leap year.
    try testing.expectEqual(civil.daysFromCivil(leap, 3, 1) * civil.SECONDS_PER_DAY, changeAt(.{ .day = .{ .julian = 60 }, .at = 0 }, leap));
    try testing.expectEqual(civil.daysFromCivil(leap, 2, 29) * civil.SECONDS_PER_DAY, changeAt(.{ .day = .{ .ordinal = 59 }, .at = 0 }, leap));
}

test "what is not a rule is refused, and an unknown zone is UTC" {
    try testing.expectError(error.Malformed, parse(""));
    try testing.expectError(error.Malformed, parse("AB1"));
    try testing.expectError(error.Malformed, parse("CET-1CEST,M3.5.0"));
    try testing.expectError(error.Malformed, parse("CET-1CEST,M13.5.0,M10.5.0"));
    try testing.expectError(error.Malformed, parse("CET-25"));
    try testing.expect(placeOf("Nowhere/Atlantis") == null);
    try testing.expectEqualStrings(UTC, placeFor("Nowhere/Atlantis").name);
    try testing.expectEqual(@as(i32, 0), placeFor(UTC).rule.at(0).east);
}

test {
    _ = choosing;
}

test "an offset is written as a person reads it" {
    var buf: [16]u8 = undefined;
    for ([_]struct { i32, []const u8 }{
        .{ 3600, "UTC+01:00" },
        .{ -(3 * 3600 + 1800), "UTC-03:30" },
        .{ 5 * 3600 + 2700, "UTC+05:45" },
        .{ 0, "UTC" },
    }) |case| {
        var line = str.Builder{ .buf = &buf };
        writeOffset(&line, case[0]);
        try testing.expectEqualStrings(case[1], line.done());
    }
}

test "a place is written with its shift, and named once where they agree" {
    var buf: [64]u8 = undefined;
    // 2026-01-15 and 2026-07-15, 12:00 UTC.
    for ([_]struct { []const u8, i64, []const u8 }{
        .{ "Europe/Brussels", 1768478400, "Europe/Brussels, CET (UTC+01:00)" },
        .{ "Europe/Brussels", 1784116800, "Europe/Brussels, CEST (UTC+02:00)" },
        .{ UTC, 1768478400, "UTC" },
    }) |case| {
        var line = str.Builder{ .buf = &buf };
        writePlace(&line, placeFor(case[0]), case[1]);
        try testing.expectEqualStrings(case[2], line.done());
    }
}

test "every zone the tzdb lists has a rule this reads" {
    for (zones.zones) |zone| {
        _ = parse(zone.rule) catch |err| {
            std.debug.print("{s}: {s}\n", .{ zone.name, zone.rule });
            return err;
        };
    }
}
