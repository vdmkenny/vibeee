//! The bytes an NTP exchange is made of.
//!
//! Kept apart from the service that sends them, because everything that can
//! be got wrong here can be got wrong without a network: the epoch, the
//! fixed-point fraction, and which fields a reply must have before it is
//! worth believing. A machine of this age has usually lost the battery that
//! kept its clock, so this is the only thing standing between it and a
//! filesystem full of files from 1970.
//!
//! SNTP, which is the client half of NTP and all a machine that asks once an
//! hour has ever needed (RFC 4330).

const std = @import("std");

/// NTP counts seconds from 1900; everything else here counts from 1970.
pub const EPOCH_DELTA: u64 = 2_208_988_800;

pub const PORT: u16 = 123;

/// The first byte: which mode this packet is, which version of the protocol
/// wrote it, and whether the server is warning of a leap second.
///
/// Named rather than a byte with three accessors reading it back out. The
/// fields are what the protocol defines; the byte is only how they travel.
pub const Flags = packed struct(u8) {
    mode: u3 = 0,
    version: u3 = 0,
    leap: u2 = 0,
};

/// The version this asks in and the highest it accepts an answer in.
pub const VERSION: u3 = 4;
/// A question from a client, and an answer from a server.
pub const CLIENT_MODE: u3 = 3;
pub const SERVER_MODE: u3 = 4;
/// The leap indicator a server sets when its own clock is not synchronised.
pub const ALARM: u2 = 3;

/// The packet, which is the same shape in both directions.
pub const Packet = extern struct {
    flags: Flags = .{},
    stratum: u8 = 0,
    poll: i8 = 0,
    precision: i8 = 0,

    root_delay: u32 = 0,
    root_dispersion: u32 = 0,
    reference_id: u32 = 0,

    reference: Timestamp = .{},
    originate: Timestamp = .{},
    receive: Timestamp = .{},
    transmit: Timestamp = .{},

    pub const BYTES = 48;

    /// A client's question. Its transmit timestamp is a number the client
    /// chose, which the server copies into its answer's originate field:
    /// a reply that does not carry it back answers some other question,
    /// or nobody's (RFC 4330 sections 5 and 6). Random rather than the
    /// clock, because the clock is the thing that is not known yet.
    pub fn request(asked: Timestamp) Packet {
        return .{ .flags = .{ .version = VERSION, .mode = CLIENT_MODE }, .transmit = asked };
    }

    pub fn bytes(self: *const Packet) []const u8 {
        return std.mem.asBytes(self)[0..BYTES];
    }

    pub fn parse(raw: []const u8) ?Packet {
        if (raw.len < BYTES) return null;
        var out: Packet = undefined;
        @memcpy(std.mem.asBytes(&out)[0..BYTES], raw[0..BYTES]);
        return out;
    }
};

/// Seconds since 1900 and a binary fraction of a second, both big-endian on
/// the wire.
pub const Timestamp = extern struct {
    seconds: u32 = 0,
    fraction: u32 = 0,

    pub fn micros(self: Timestamp) ?i64 {
        const raw = @byteSwap(self.seconds);
        if (raw == 0) return null;
        // The count wraps on 2036-02-07. A clear top bit is the next era,
        // 2036 to 2104 (RFC 4330 section 3); NTP was not in use before
        // 1968, where the set top bit would otherwise be read.
        const seconds: u64 = if (raw & 0x8000_0000 == 0) @as(u64, raw) + (1 << 32) else raw;
        if (seconds < EPOCH_DELTA) return null;

        const fraction = @byteSwap(self.fraction);
        // The fraction is a binary fraction of a second: multiply before
        // dividing, in 64 bits, or every reading lands on a whole second.
        const sub = (@as(u64, fraction) * 1_000_000) >> 32;
        const unix = seconds - EPOCH_DELTA;
        return @intCast(unix * 1_000_000 + sub);
    }

    pub fn same(self: Timestamp, other: Timestamp) bool {
        return self.seconds == other.seconds and self.fraction == other.fraction;
    }
};

/// Why a reply was not believed.
///
/// An error set rather than an optional, because "the server is
/// unsynchronised" and "that was not an answer to our question" call for
/// different next moves: one server is worth asking again later, the other is
/// answering somebody else's question.
pub const Refusal = error{
    TooShort,
    NotAServer,
    /// The originate field is not the number this client sent.
    NotOurQuestion,
    /// A kiss of death saying this server is not to be asked again.
    Denied,
    /// A kiss of death asking for fewer questions.
    SlowDown,
    WrongVersion,
    Unsynchronised,
    /// The leap indicator's alarm condition: the server's own clock is unset.
    Alarm,
    NoTimestamp,
};

pub fn why(refusal: Refusal) []const u8 {
    return switch (refusal) {
        error.TooShort => "the reply was too short to be one",
        error.NotAServer => "that was not a server's answer",
        error.NotOurQuestion => "the reply did not answer the question sent",
        error.Denied => "the server refuses to answer this machine",
        error.SlowDown => "the server asks to be asked less often",
        error.WrongVersion => "the server answered in a version we did not ask",
        error.Unsynchronised => "the server is not synchronised to anything",
        error.Alarm => "the server says its own clock is unset",
        error.NoTimestamp => "the reply carries no time",
    };
}

/// What a reply says the time is, or why it is not worth believing.
///
/// Every check here is one a wrong answer would otherwise pass: an
/// unsynchronised server answers with stratum 0 and a plausible-looking
/// timestamp, and a machine that took it would set its clock from a server
/// that does not know the time either.
pub fn timeFrom(datagram: []const u8, asked: Timestamp) Refusal!i64 {
    const packet = Packet.parse(datagram) orelse return error.TooShort;

    if (packet.flags.mode != SERVER_MODE) return error.NotAServer;
    if (packet.flags.version < 3 or packet.flags.version > VERSION) return error.WrongVersion;
    if (!packet.originate.same(asked)) return error.NotOurQuestion;
    // Stratum zero is a kiss of death, its code in the reference id as
    // four letters (RFC 4330 section 8). DENY and RSTR mean never ask this
    // server again; RATE means ask less often.
    if (packet.stratum == 0) {
        const code = std.mem.asBytes(&packet.reference_id);
        if (std.mem.eql(u8, code, "DENY") or std.mem.eql(u8, code, "RSTR")) return error.Denied;
        if (std.mem.eql(u8, code, "RATE")) return error.SlowDown;
        return error.Unsynchronised;
    }
    if (packet.flags.leap == ALARM) return error.Alarm;
    if (packet.stratum > 15) return error.Unsynchronised;

    return packet.transmit.micros() orelse error.NoTimestamp;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// The number the tests' questions carry.
const ASKED = Timestamp{ .seconds = 0x1234_5678, .fraction = 0x9ABC_DEF0 };

fn answer(stratum: u8, seconds: u32, fraction: u32, flags: Flags) [Packet.BYTES]u8 {
    var packet = Packet{ .flags = flags, .stratum = stratum, .originate = ASKED };
    packet.transmit = .{ .seconds = @byteSwap(seconds), .fraction = @byteSwap(fraction) };
    var raw: [Packet.BYTES]u8 = undefined;
    @memcpy(&raw, packet.bytes());
    return raw;
}

test "a question says what it is" {
    const asked = Packet.request(ASKED);
    try testing.expect(asked.transmit.same(ASKED));
    try testing.expectEqual(@as(u3, VERSION), asked.flags.version);
    try testing.expectEqual(@as(u3, CLIENT_MODE), asked.flags.mode);
    try testing.expectEqual(@as(usize, 48), asked.bytes().len);
}

test "an answer becomes microseconds since 1970" {
    // 2024-01-01 00:00:00 UTC is 1704067200 in Unix time.
    const raw = answer(2, @intCast(1_704_067_200 + EPOCH_DELTA), 0, .{ .version = VERSION, .mode = SERVER_MODE });
    const when = try timeFrom(&raw, ASKED);
    try testing.expectEqual(@as(i64, 1_704_067_200 * 1_000_000), when);
}

test "the fraction is a fraction of a second" {
    // Half a second is the top bit of the fraction.
    const raw = answer(2, @intCast(1_704_067_200 + EPOCH_DELTA), 1 << 31, .{ .version = VERSION, .mode = SERVER_MODE });
    const when = try timeFrom(&raw, ASKED);
    try testing.expectEqual(@as(i64, 1_704_067_200 * 1_000_000 + 500_000), when);
}

test "a server that does not know the time is not believed" {
    const good: u32 = @intCast(1_704_067_200 + EPOCH_DELTA);

    // Stratum zero: the server is telling us it is unsynchronised, however
    // plausible its timestamp looks.
    const server = Flags{ .version = VERSION, .mode = SERVER_MODE };
    try testing.expectError(error.Unsynchronised, timeFrom(&answer(0, good, 0, server), ASKED));

    // Leap indicator 3: the alarm condition, which means the same thing.
    try testing.expectError(error.Alarm, timeFrom(&answer(2, good, 0, .{
        .leap = ALARM,
        .version = VERSION,
        .mode = SERVER_MODE,
    }), ASKED));

    // Mode 3 is a question, not an answer: a reply that is somebody else's
    // request is not a reply.
    try testing.expectError(error.NotAServer, timeFrom(&answer(2, good, 0, .{
        .version = VERSION,
        .mode = CLIENT_MODE,
    }), ASKED));

    // A timestamp before the NTP epoch is not a time.
    try testing.expectError(error.NoTimestamp, timeFrom(&answer(2, 0, 0, server), ASKED));
}

test "a short datagram is refused rather than read past" {
    var stub: [16]u8 = @splat(0);
    try testing.expectError(error.TooShort, timeFrom(&stub, ASKED));
}

test "a reply that does not carry the question's number back is refused" {
    const good: u32 = @intCast(1_704_067_200 + EPOCH_DELTA);
    const raw = answer(2, good, 0, .{ .version = VERSION, .mode = SERVER_MODE });
    const other = Timestamp{ .seconds = 1, .fraction = 2 };
    try testing.expectError(error.NotOurQuestion, timeFrom(&raw, other));
}

test "after 2036 the count starts again and is read in the next era" {
    // 2040-01-01 00:00:00 UTC is 2208988800 in Unix time, which is
    // 4417977600 since 1900: past 2^32, so 123010304 on the wire.
    const raw = answer(2, 123_010_304, 0, .{ .version = VERSION, .mode = SERVER_MODE });
    try testing.expectEqual(@as(i64, 2_208_988_800 * 1_000_000), try timeFrom(&raw, ASKED));
}

test "a kiss of death says whether to stop or slow down" {
    const server = Flags{ .version = VERSION, .mode = SERVER_MODE };
    var raw = answer(0, 0, 0, server);
    @memcpy(raw[12..16], "DENY");
    try testing.expectError(error.Denied, timeFrom(&raw, ASKED));
    @memcpy(raw[12..16], "RSTR");
    try testing.expectError(error.Denied, timeFrom(&raw, ASKED));
    @memcpy(raw[12..16], "RATE");
    try testing.expectError(error.SlowDown, timeFrom(&raw, ASKED));
    @memcpy(raw[12..16], "INIT");
    try testing.expectError(error.Unsynchronised, timeFrom(&raw, ASKED));
}
