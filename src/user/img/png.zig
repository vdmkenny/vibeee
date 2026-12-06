//! Whether a PNG's critical chunks arrived as they were written.
//!
//! The vendored decoder reads past every chunk's CRC without checking it.
//! libpng, the reference decoder, refuses a picture whose critical chunk
//! fails its CRC and drops an ancillary chunk that does (libpng manual,
//! `png_set_crc_action`, defaults). This is the first half of that: a
//! picture with a damaged critical chunk is refused before it is decoded.
//!
//! Chunk layout and CRC: PNG (Third Edition) 5.3; critical and ancillary:
//! 5.4. Pure and host-tested.

const std = @import("std");

pub const SIGNATURE = "\x89PNG\r\n\x1a\n";

/// A chunk type byte: an ASCII letter whose case bit says something about
/// the chunk (PNG 5.4). In the first byte it is the ancillary bit.
const TypeByte = packed struct(u8) {
    letter: u5,
    lower_case: bool,
    rest: u2,
};

const Header = extern struct {
    length: [4]u8,
    kind: [4]u8,

    fn size(self: Header) u32 {
        return std.mem.readInt(u32, &self.length, .big);
    }

    fn critical(self: Header) bool {
        const first: TypeByte = @bitCast(self.kind[0]);
        return !first.lower_case;
    }
};

/// The verdict on a picture's bytes.
pub const Verdict = enum {
    /// Every critical chunk present in whole matches its CRC, or the bytes
    /// are not a PNG and so not this file's to judge.
    intact,
    /// A critical chunk does not match its CRC.
    damaged,
};

pub fn judge(bytes: []const u8) Verdict {
    if (!std.mem.startsWith(u8, bytes, SIGNATURE)) return .intact;
    var at: usize = SIGNATURE.len;
    while (bytes.len - at >= @sizeOf(Header)) {
        const header = std.mem.bytesToValue(Header, bytes[at..][0..@sizeOf(Header)]);
        // A chunk cut short is the decoder's to refuse or to read as far as
        // it goes; there is no CRC here to judge.
        const covered = std.math.add(usize, 4, header.size()) catch return .intact;
        const whole = std.math.add(usize, covered, 8) catch return .intact;
        if (bytes.len - at < whole) return .intact;
        const span = bytes[at + 4 ..][0..covered];
        const said = std.mem.readInt(u32, bytes[at + 4 + covered ..][0..4], .big);
        if (header.critical() and std.hash.Crc32.hash(span) != said) return .damaged;
        if (std.mem.eql(u8, &header.kind, "IEND")) return .intact;
        at += whole;
    }
    return .intact;
}

const testing = std.testing;

/// A one-pixel grey PNG: IHDR, IDAT, an ancillary tEXt, IEND.
fn sample(into: []u8) []u8 {
    var at: usize = 0;
    @memcpy(into[0..8], SIGNATURE);
    at = 8;
    at += chunk(into[at..], "IHDR", &.{ 0, 0, 0, 1, 0, 0, 0, 1, 8, 0, 0, 0, 0 });
    at += chunk(into[at..], "tEXt", "a\x00b");
    at += chunk(into[at..], "IDAT", &.{ 0x78, 0x01, 0x63, 0x60, 0x00, 0x00, 0x00, 0x02, 0x00, 0x01 });
    at += chunk(into[at..], "IEND", "");
    return into[0..at];
}

fn chunk(into: []u8, kind: *const [4]u8, data: []const u8) usize {
    std.mem.writeInt(u32, into[0..4], @intCast(data.len), .big);
    @memcpy(into[4..8], kind);
    @memcpy(into[8..][0..data.len], data);
    std.mem.writeInt(u32, into[8 + data.len ..][0..4], std.hash.Crc32.hash(into[4 .. 8 + data.len]), .big);
    return 12 + data.len;
}

test "a PNG whose chunks match their CRCs is intact" {
    var buf: [128]u8 = undefined;
    try testing.expectEqual(Verdict.intact, judge(sample(&buf)));
}

test "a damaged critical chunk is refused, a damaged ancillary one is not" {
    var buf: [128]u8 = undefined;
    const png = sample(&buf);
    // One bit of IHDR's width.
    png[8 + 8 + 3] ^= 0x02;
    try testing.expectEqual(Verdict.damaged, judge(png));

    const other = sample(&buf);
    // The tEXt chunk's text, after IHDR's 25 bytes.
    other[8 + 25 + 8] ^= 0x01;
    try testing.expectEqual(Verdict.intact, judge(other));
}

test "a damaged IDAT after the header is found" {
    var buf: [128]u8 = undefined;
    const png = sample(&buf);
    // IDAT data begins after IHDR (25) and tEXt (15).
    png[8 + 25 + 15 + 8 + 4] ^= 0x10;
    try testing.expectEqual(Verdict.damaged, judge(png));
}

test "bytes that are not a PNG, or a chunk cut short, are not judged" {
    try testing.expectEqual(Verdict.intact, judge("\xFF\xD8\xFF\xE0 a JPEG"));
    var buf: [128]u8 = undefined;
    const png = sample(&buf);
    try testing.expectEqual(Verdict.intact, judge(png[0 .. 8 + 20]));
    // A length that runs past the end is not read past it.
    var long = buf;
    std.mem.writeInt(u32, long[8..12], 0xFFFF_FFFF, .big);
    try testing.expectEqual(Verdict.intact, judge(long[0..png.len]));
}
