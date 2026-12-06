//! A name label in Unicode written as the ASCII a host name carries
//! (RFC 3492, with the `xn--` prefix of RFC 5890 2.3.2.1).
//!
//! The encoder only, as RFC 3492 6.3 gives it: for a host the browser is
//! asked for in Unicode (`url.zig`), and for the build, which writes the
//! public suffix list's Unicode rules the way a host carries them. lexbor's
//! own punycode module needs its encoding module, which is not vendored
//! (third_party/README.md).
//!
//! Pure and host-tested.

const std = @import("std");

const BASE = 36;
const T_MIN = 1;
const T_MAX = 26;
const SKEW = 38;
const DAMP = 700;
const INITIAL_BIAS = 72;
const INITIAL_N = 0x80;

pub const Error = error{ InvalidUtf8, Overflow, NoSpaceLeft };

/// `label` as a host name carries it: unchanged when it is ASCII, and
/// otherwise `xn--` and its punycode.
pub fn label(into: []u8, text: []const u8) Error![]const u8 {
    for (text) |c| {
        if (c >= 0x80) break;
    } else {
        if (text.len > into.len) return error.NoSpaceLeft;
        @memcpy(into[0..text.len], text);
        return into[0..text.len];
    }
    if (into.len < 4) return error.NoSpaceLeft;
    @memcpy(into[0..4], "xn--");
    const rest = try encode(into[4..], text);
    return into[0 .. 4 + rest.len];
}

/// RFC 3492 6.3.
pub fn encode(into: []u8, text: []const u8) Error![]const u8 {
    var points: [64]u21 = undefined;
    var count: usize = 0;
    var view = (std.unicode.Utf8View.init(text) catch return error.InvalidUtf8).iterator();
    while (view.nextCodepoint()) |point| {
        if (count == points.len) return error.Overflow;
        points[count] = point;
        count += 1;
    }
    const input = points[0..count];

    var out: usize = 0;
    for (input) |point| {
        if (point < 0x80) try put(into, &out, @intCast(point));
    }
    const basic = out;
    var handled = basic;
    if (basic > 0) try put(into, &out, '-');

    var n: u32 = INITIAL_N;
    var delta: u32 = 0;
    var bias: u32 = INITIAL_BIAS;
    while (handled < input.len) {
        var m: u32 = std.math.maxInt(u32);
        for (input) |point| {
            if (point >= n and point < m) m = point;
        }
        delta = std.math.add(u32, delta, std.math.mul(u32, m - n, @intCast(handled + 1)) catch return error.Overflow) catch return error.Overflow;
        n = m;
        for (input) |point| {
            if (point < n) delta = std.math.add(u32, delta, 1) catch return error.Overflow;
            if (point != n) continue;
            var q = delta;
            var k: u32 = BASE;
            while (true) : (k += BASE) {
                const t = if (k <= bias) T_MIN else if (k >= bias + T_MAX) T_MAX else k - bias;
                if (q < t) break;
                try put(into, &out, digit(t + (q - t) % (BASE - t)));
                q = (q - t) / (BASE - t);
            }
            try put(into, &out, digit(q));
            bias = adapt(delta, @intCast(handled + 1), handled == basic);
            delta = 0;
            handled += 1;
        }
        delta += 1;
        n += 1;
    }
    return into[0..out];
}

fn put(into: []u8, at: *usize, c: u8) Error!void {
    if (at.* == into.len) return error.NoSpaceLeft;
    into[at.*] = c;
    at.* += 1;
}

fn digit(d: u32) u8 {
    return @intCast(if (d < 26) 'a' + d else '0' + d - 26);
}

/// RFC 3492 6.1.
fn adapt(delta_in: u32, points: u32, first: bool) u32 {
    var delta = if (first) delta_in / DAMP else delta_in / 2;
    delta += delta / points;
    var k: u32 = 0;
    while (delta > ((BASE - T_MIN) * T_MAX) / 2) : (k += BASE) delta /= BASE - T_MIN;
    return k + (BASE - T_MIN + 1) * delta / (delta + SKEW);
}

const testing = std.testing;

test "the samples of RFC 3492 7.1 encode as given" {
    var buf: [64]u8 = undefined;
    // (A) Arabic (Egyptian).
    try testing.expectEqualStrings("egbpdaj6bu4bxfgehfvwxn", try encode(&buf, "\u{644}\u{64A}\u{647}\u{645}\u{627}\u{628}\u{62A}\u{643}\u{644}\u{645}\u{648}\u{634}\u{639}\u{631}\u{628}\u{64A}\u{61F}"));
    // (B) Chinese (simplified).
    try testing.expectEqualStrings("ihqwcrb4cv8a8dqg056pqjye", try encode(&buf, "\u{4ED6}\u{4EEC}\u{4E3A}\u{4EC0}\u{4E48}\u{4E0D}\u{8BF4}\u{4E2D}\u{6587}"));
    // (L) Mixed with ASCII.
    try testing.expectEqualStrings("3B-ww4c5e180e575a65lsy2b", try encode(&buf, "3\u{5E74}B\u{7D44}\u{91D1}\u{516B}\u{5148}\u{751F}"));
}

test "a label is written with xn-- only where it is not ASCII" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("com", try label(&buf, "com"));
    // The public suffix list's rule for China's own top-level name.
    try testing.expectEqualStrings("xn--fiqs8s", try label(&buf, "\u{4E2D}\u{56FD}"));
}
