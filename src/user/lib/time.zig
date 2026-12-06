//! Formatting wall-clock times for display.
//!
//! The calendar arithmetic lives in `lib/civil.zig`, shared with the kernel.
//! This is the userspace half: turning a timestamp into the handful of shapes
//! tools actually print, in one place so `ls` and `date` cannot disagree about
//! what a date looks like.

const civil = @import("lib").civil;
const tz = @import("lib").tz;
const sys = @import("sys");
const str = @import("lib").str;
const out = @import("out.zig");
const zone = @import("zone.zig");

pub const Civil = civil.Civil;

/// The wall clock, in seconds since the epoch, or zero while it is not set.
///
/// Zero rather than an error because every caller does the same thing with
/// an unset clock: a certificate cannot be checked against it, and a message
/// stamped with it says so by reading 1970.
pub fn now() i64 {
    const micros = sys.realtimeMicros() orelse return 0;
    return @divFloor(micros, 1_000_000);
}

/// A moment as a wall in some zone shows it: the date and time there, the
/// day of the week, and the name and offset in force.
pub const Reading = struct {
    civil: Civil,
    weekday: u3,
    shift: tz.Shift,
    /// Whether the shift is the zone's daylight time.
    daylight: bool,
};

/// `seconds`, UTC, as a wall keeping `rule` reads it.
pub fn readingIn(rule: tz.Rule, seconds: i64) Reading {
    const shift = rule.at(seconds);
    const local = seconds + shift.east;
    return .{
        .civil = civil.fromEpoch(local),
        .weekday = civil.weekday(local),
        .shift = shift,
        .daylight = shift.east != rule.standard.east,
    };
}

/// `seconds`, UTC, as this machine's wall reads it, in the zone the
/// settings name.
pub fn wall(seconds: i64) Reading {
    return readingIn(zone.here().rule, seconds);
}

/// The UTC seconds a local date and time name, in the zone the settings name.
pub fn fromWall(local: Civil) i64 {
    return zone.here().rule.utcOf(civil.toEpoch(local));
}

/// `2026-08-26 14:33:07`, unambiguous, sorts as text, and the shape a log or
/// a status line wants.
///
/// Built into a buffer, because the two callers want it in two places: a tool
/// prints it and a window draws it, and a stamp spelled twice is two shapes
/// that drift.
pub fn stamp(buf: []u8, seconds: i64) []const u8 {
    return stampOf(buf, wall(seconds));
}

pub fn stampOf(buf: []u8, r: Reading) []const u8 {
    var line = str.Builder{ .buf = buf };
    writeDate(&line, r.civil);
    line.byte(' ');
    writeClock(&line, r.civil);
    line.byte(':');
    twoDigits(&line, r.civil.second);
    return line.done();
}

/// `2026-08-26`, the day alone.
pub fn date(buf: []u8, seconds: i64) []const u8 {
    return dateOf(buf, wall(seconds));
}

pub fn dateOf(buf: []u8, r: Reading) []const u8 {
    var line = str.Builder{ .buf = buf };
    writeDate(&line, r.civil);
    return line.done();
}

/// `Wednesday 26 August 2026`, the day as somebody says it.
pub fn dayOf(buf: []u8, r: Reading) []const u8 {
    var line = str.Builder{ .buf = buf };
    line.text(civil.DAY_NAMES_FULL[r.weekday]);
    line.byte(' ');
    line.number(r.civil.day);
    line.byte(' ');
    line.text(civil.monthNameFull(r.civil.month));
    line.byte(' ');
    line.number(@intCast(r.civil.year));
    return line.done();
}

fn writeDate(line: *str.Builder, c: Civil) void {
    line.number(@intCast(@max(c.year, 0)));
    line.byte('-');
    twoDigits(line, c.month);
    line.byte('-');
    twoDigits(line, c.day);
}

/// Two digits, zero-padded. Every field of a clock reading wants this.
fn twoDigits(into: *str.Builder, value: u8) void {
    into.byte('0' + @as(u8, @intCast(value / 10 % 10)));
    into.byte('0' + @as(u8, @intCast(value % 10)));
}

/// The hour and minute of a reading, which is where every clock shape here
/// starts.
fn writeClock(line: *str.Builder, c: Civil) void {
    twoDigits(line, c.hour);
    line.byte(':');
    twoDigits(line, c.minute);
}

/// `14:33`, the shape a clock is glanced at in: a panel, a message line.
pub fn clock(buf: []u8, seconds: i64) []const u8 {
    return clockOf(buf, wall(seconds));
}

pub fn clockOf(buf: []u8, r: Reading) []const u8 {
    var line = str.Builder{ .buf = buf };
    writeClock(&line, r.civil);
    return line.done();
}

/// `14:33:07`, for where the reading is being read rather than glanced at.
pub fn clockSeconds(buf: []u8, seconds: i64) []const u8 {
    return clockSecondsOf(buf, wall(seconds));
}

pub fn clockSecondsOf(buf: []u8, r: Reading) []const u8 {
    var line = str.Builder{ .buf = buf };
    writeClock(&line, r.civil);
    line.byte(':');
    twoDigits(&line, r.civil.second);
    return line.done();
}

/// `2026-08-26 14:33:07 CEST`: a stamp that says which zone it is in, for
/// a reading somebody may compare with another clock.
pub fn stampNamed(buf: []u8, seconds: i64) []const u8 {
    return stampNamedOf(buf, wall(seconds));
}

pub fn stampNamedOf(buf: []u8, r: Reading) []const u8 {
    const head = stampOf(buf, r).len;
    var line = str.Builder{ .buf = buf, .len = head };
    line.byte(' ');
    line.text(r.shift.name);
    return line.done();
}

pub fn writeStamp(seconds: i64) void {
    var buf: [32]u8 = @splat(0);
    out.text(stampNamed(&buf, seconds));
}

/// A fixed-width 12-character listing column: `Aug 26 14:33` for something
/// recent, `Aug 26  2019` for anything further away than about six months.
///
/// Swapping the time for the year past that point is what `ls` has always
/// done, and for the same reason: the clock time of a file from years ago
/// carries no information anyone reading a listing wants, but the year does.
///
/// "Further away" in either direction, rather than only into the past. FAT
/// records no timezone, so a volume written by a machine in another one, or
/// by a host tool writing local time, which is most of them, carries stamps
/// hours ahead of our UTC clock. Treating those as ancient and printing the
/// year would be a worse answer than simply showing the time.
pub fn writeListed(seconds: i64, current: i64) void {
    if (seconds == 0) {
        out.text("           -");
        return;
    }
    var buf: [12]u8 = undefined;
    out.text(listedOf(&buf, wall(seconds), seconds, current));
}

pub fn listedOf(buf: *[12]u8, r: Reading, seconds: i64, current: i64) []const u8 {
    var line = str.Builder{ .buf = buf };
    const c = r.civil;
    line.text(civil.monthName(c.month));
    line.byte(' ');
    line.byte(if (c.day < 10) ' ' else '0' + @as(u8, @intCast(c.day / 10)));
    line.byte('0' + @as(u8, @intCast(c.day % 10)));
    line.byte(' ');

    const six_months: i64 = 182 * 24 * 3600;
    const distance = if (seconds > current) seconds - current else current - seconds;
    const recent = current != 0 and distance < six_months;

    if (recent) {
        writeClock(&line, c);
    } else {
        line.byte(' ');
        line.number(c.year);
    }
    return line.done();
}

const testing = @import("std").testing;

fn utc(seconds: i64) Reading {
    return readingIn(tz.universal, seconds);
}

test "a clock reading is the same three fields wherever it is shown" {
    // 2026-09-11 04:37:21 UTC.
    const at = utc(1_789_101_441);

    var buf: [24]u8 = undefined;
    const full = stampOf(&buf, at);

    var short: [8]u8 = undefined;
    var with_seconds: [8]u8 = undefined;
    var day: [10]u8 = undefined;

    // Each shape is a part of the one above it, because they are one
    // reading written to different lengths rather than four conversions.
    try testing.expectEqualStrings(full[0..10], dateOf(&day, at));
    try testing.expectEqualStrings(full[11..16], clockOf(&short, at));
    try testing.expectEqualStrings(full[11..19], clockSecondsOf(&with_seconds, at));
}

test "every field is padded to two digits" {
    // 2001-02-03 04:05:06 UTC.
    const at = utc(981_173_106);
    var buf: [24]u8 = undefined;
    try testing.expectEqualStrings("2001-02-03 04:05:06", stampOf(&buf, at));

    var face: [8]u8 = undefined;
    try testing.expectEqualStrings("04:05", clockOf(&face, at));
    try testing.expectEqualStrings("04:05:06", clockSecondsOf(&face, at));
}

test "midnight is not blank and noon is not confused with it" {
    var face: [8]u8 = undefined;
    try testing.expectEqualStrings("00:00", clockOf(&face, utc(0)));
    try testing.expectEqualStrings("12:00", clockOf(&face, utc(12 * 3600)));
    try testing.expectEqualStrings("23:59:59", clockSecondsOf(&face, utc(24 * 3600 - 1)));
}

test "a reading is the wall's in its zone, the day included" {
    const brussels = tz.placeFor("Europe/Brussels").rule;
    // 2026-12-06 23:30 UTC is already Monday in Brussels.
    const late = readingIn(brussels, 1_796_599_800);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("2026-12-07 00:30:00", stampOf(&buf, late));
    try testing.expectEqualStrings("Monday 7 December 2026", dayOf(&buf, late));
    try testing.expectEqualStrings("CET", late.shift.name);
    try testing.expectEqualStrings("2026-12-07 00:30:00 CET", stampNamedOf(&buf, late));
}

test "a listing shows the time for what is recent and the year for what is not" {
    var buf: [12]u8 = undefined;
    const today: i64 = 1_789_101_441;
    try testing.expectEqualStrings("Sep 11 04:37", listedOf(&buf, utc(today), today, today));
    const old: i64 = 981_173_106;
    try testing.expectEqualStrings("Feb  3  2001", listedOf(&buf, utc(old), old, today));
}
