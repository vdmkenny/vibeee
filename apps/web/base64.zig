//! What `atob` and `btoa` do to their text, apart from the engine.
//!
//! Both work on binary strings: one code unit per byte, 0 to 255. The
//! engine hands text over and takes it back as UTF-8, so a byte of 0x80 or
//! more is two UTF-8 bytes on the script's side and one byte here. Decoding
//! is the forgiving-base64 decode of WHATWG Infra 4.6, which `atob` uses
//! (HTML 8.3, Base64 utility methods).

const std = @import("std");

/// The bytes `text` names in base64, into `into`, or null where `atob`
/// throws. `into` needs `text.len` bytes at most.
pub fn decode(text: []const u8, into: []u8) ?[]u8 {
    // Remove ASCII whitespace.
    var kept: usize = 0;
    for (text) |c| {
        if (c == ' ' or c == '\t' or c == '\n' or c == 0x0C or c == '\r') continue;
        if (kept == into.len) return null;
        into[kept] = c;
        kept += 1;
    }
    var data = into[0..kept];

    // One or two `=` at the end of a length that is a multiple of four.
    if (data.len % 4 == 0) {
        if (std.mem.endsWith(u8, data, "==")) {
            data = data[0 .. data.len - 2];
        } else if (std.mem.endsWith(u8, data, "=")) {
            data = data[0 .. data.len - 1];
        }
    }
    if (data.len % 4 == 1) return null;

    // Six bits a character, a byte out for every eight; what is left at the
    // end is dropped unread. std's decoder refuses bits left over, which
    // this decode is defined to forgive, so the loop is written here.
    var bits: u32 = 0;
    var held: u5 = 0;
    var out: usize = 0;
    for (data) |c| {
        bits = (bits << 6) | (valueOf(c) orelse return null);
        held += 6;
        if (held >= 8) {
            held -= 8;
            // Written behind the character just read, so in place is safe.
            into[out] = @truncate(bits >> held);
            out += 1;
        }
    }
    return into[0..out];
}

fn valueOf(c: u8) ?u32 {
    return switch (c) {
        'A'...'Z' => c - 'A',
        'a'...'z' => c - 'a' + 26,
        '0'...'9' => c - '0' + 52,
        '+' => 62,
        '/' => 63,
        else => null,
    };
}

/// Bytes as the binary string a script reads, in UTF-8: every byte one code
/// point. `into` needs twice `bytes.len`.
pub fn binaryToUtf8(bytes: []const u8, into: []u8) []u8 {
    var n: usize = 0;
    for (bytes) |b| {
        n += std.unicode.utf8Encode(b, into[n..]) catch unreachable;
    }
    return into[0..n];
}

/// A script's string, in UTF-8, as bytes, or null where a code point is
/// past 255, where `btoa` throws. `into` needs `text.len` bytes at most.
pub fn utf8ToBinary(text: []const u8, into: []u8) ?[]u8 {
    var view = std.unicode.Utf8View.init(text) catch return null;
    var each = view.iterator();
    var n: usize = 0;
    while (each.nextCodepoint()) |cp| {
        if (cp > 0xFF) return null;
        into[n] = @intCast(cp);
        n += 1;
    }
    return into[0..n];
}

const testing = std.testing;

test "decoding forgives whitespace and missing padding" {
    var room: [32]u8 = undefined;
    try testing.expectEqualStrings("hello", decode("aGVsbG8=", &room).?);
    try testing.expectEqualStrings("hello", decode("aGVsbG8", &room).?);
    try testing.expectEqualStrings("hello", decode(" aGVs\nbG8= ", &room).?);
    try testing.expectEqualStrings("", decode("", &room).?);
    // Bits past the last whole byte are dropped, not checked.
    try testing.expectEqualStrings("a", decode("YR", &room).?);
}

test "decoding refuses what atob throws on" {
    var room: [32]u8 = undefined;
    try testing.expect(decode("a", &room) == null);
    try testing.expect(decode("aGVsbG8===", &room) == null);
    try testing.expect(decode("aGV=sbG8", &room) == null);
    try testing.expect(decode("aGVs*G8=", &room) == null);
}

test "binary strings carry a byte per code point" {
    var room: [8]u8 = undefined;
    try testing.expectEqualSlices(u8, &.{0xE9}, utf8ToBinary("é", &room).?);
    try testing.expect(utf8ToBinary("€", &room) == null);
    try testing.expectEqualStrings("é", binaryToUtf8(&.{0xE9}, &room));
}
