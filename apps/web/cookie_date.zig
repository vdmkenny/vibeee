//! The date in a cookie's Expires attribute, read the way RFC 6265 5.1.1
//! says to: not a grammar but a scan for a time, a day of the month, a month
//! and a year among tokens, whatever order and dressing a site wrote them in.

const std = @import("std");
const civil = @import("lib").civil;

/// Seconds since 1970-01-01 UTC, or null for text that names no date.
pub fn parse(text: []const u8) ?i64 {
    var time: ?[3]u8 = null;
    var day: ?u8 = null;
    var month: ?u8 = null;
    var year: ?u16 = null;

    var at: usize = 0;
    while (at < text.len) {
        while (at < text.len and delimiter(text[at])) at += 1;
        const start = at;
        while (at < text.len and !delimiter(text[at])) at += 1;
        const token = text[start..at];
        if (token.len == 0) continue;

        // Each found once, the first token that fits, in this order (5.1.1
        // step 2).
        if (time == null) {
            if (timeOf(token)) |found| {
                time = found;
                continue;
            }
        }
        if (day == null) {
            if (digitsOf(token, 1, 2)) |found| {
                day = @intCast(found);
                continue;
            }
        }
        if (month == null) {
            if (monthOf(token)) |found| {
                month = found;
                continue;
            }
        }
        if (year == null) {
            if (digitsOf(token, 2, 4)) |found| {
                year = @intCast(found);
                continue;
            }
        }
    }

    // Two-digit years (steps 3 and 4).
    var full = year orelse return null;
    if (full >= 70 and full <= 99) full += 1900;
    if (full <= 69) full += 2000;

    // Step 5.
    const hms = time orelse return null;
    const d = day orelse return null;
    const m = month orelse return null;
    if (d < 1 or d > 31 or full < 1601 or hms[0] > 23 or hms[1] > 59 or hms[2] > 59) return null;
    // Step 6: a day the month does not have names no date.
    if (d > daysIn(full, m)) return null;

    return civil.toEpoch(.{ .year = full, .month = m, .day = d, .hour = hms[0], .minute = hms[1], .second = hms[2] });
}

/// %x09 / %x20-2F / %x3B-40 / %x5B-60 / %x7B-7E.
fn delimiter(c: u8) bool {
    return c == 0x09 or (c >= 0x20 and c <= 0x2F) or (c >= 0x3B and c <= 0x40) or
        (c >= 0x5B and c <= 0x60) or (c >= 0x7B and c <= 0x7E);
}

/// `fewest` to `most` digits, then anything that is not a digit.
fn digitsOf(token: []const u8, fewest: usize, most: usize) ?u32 {
    var n: usize = 0;
    while (n < token.len and std.ascii.isDigit(token[n])) n += 1;
    if (n < fewest or n > most) return null;
    return std.fmt.parseInt(u32, token[0..n], 10) catch null;
}

/// hms-time: one or two digits each, colon apart, then anything that is not
/// a digit.
fn timeOf(token: []const u8) ?[3]u8 {
    var fields: [3]u8 = undefined;
    var rest = token;
    for (&fields, 0..) |*field, i| {
        var n: usize = 0;
        while (n < rest.len and n < 3 and std.ascii.isDigit(rest[n])) n += 1;
        if (n < 1 or n > 2) return null;
        field.* = std.fmt.parseInt(u8, rest[0..n], 10) catch return null;
        rest = rest[n..];
        if (i < 2) {
            if (rest.len == 0 or rest[0] != ':') return null;
            rest = rest[1..];
        } else if (rest.len > 0 and std.ascii.isDigit(rest[0])) return null;
    }
    return fields;
}

fn monthOf(token: []const u8) ?u8 {
    if (token.len < 3) return null;
    for (civil.MONTH_NAMES, 1..) |name, number| {
        if (std.ascii.eqlIgnoreCase(token[0..3], name[0..3])) return @intCast(number);
    }
    return null;
}

fn daysIn(year: u16, month: u8) u8 {
    const leap = (year % 4 == 0 and year % 100 != 0) or year % 400 == 0;
    return switch (month) {
        2 => if (leap) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

const testing = std.testing;

test "the forms sites write" {
    try testing.expectEqual(@as(?i64, 0), parse("Thu, 01 Jan 1970 00:00:00 GMT"));
    try testing.expectEqual(@as(?i64, 1_445_412_480), parse("Wed, 21 Oct 2015 07:28:00 GMT"));
    // RFC 850 with a two-digit year, and asctime.
    try testing.expectEqual(@as(?i64, 1_445_412_480), parse("Wednesday, 21-Oct-15 07:28:00 GMT"));
    try testing.expectEqual(@as(?i64, 1_445_412_480), parse("Wed Oct 21 07:28:00 2015"));
}

test "a date that is not one is no date" {
    try testing.expectEqual(@as(?i64, null), parse("tomorrow"));
    try testing.expectEqual(@as(?i64, null), parse("Wed, 21 Oct 2015 GMT"));
    try testing.expectEqual(@as(?i64, null), parse("Fri, 30 Feb 2015 07:28:00 GMT"));
    try testing.expectEqual(@as(?i64, null), parse("Wed, 21 Oct 2015 24:00:00 GMT"));
    try testing.expectEqual(@as(?i64, null), parse("Wed, 21 Oct 1600 07:28:00 GMT"));
}

test "two-digit years fold to 1970 through 2069" {
    try testing.expectEqual(parse("01 Jan 2069 00:00:00"), parse("01 Jan 69 00:00:00"));
    try testing.expectEqual(parse("01 Jan 1970 00:00:00"), parse("01 Jan 70 00:00:00"));
}
