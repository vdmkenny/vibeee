//! The PS/2 controller's and devices' decisions, apart from the ports: the
//! configuration read and the standard packet stream.

/// Reads of the controller's configuration byte before giving up on two in
/// a row agreeing, and the pause between them: Linux's
/// i8042_controller_init, which found controllers that answer the first
/// read with a stale byte.
pub const CONFIG_READS = 10;
pub const CONFIG_PAUSE_US = 50;

/// Read until two reads in a row agree, and return that byte; null when the
/// controller stops answering or never settles. `port` has `read() ?u8`
/// and `pause()`.
pub fn settledConfig(port: anytype) ?u8 {
    var last: ?u8 = null;
    for (0..CONFIG_READS) |n| {
        if (n != 0) port.pause();
        const byte = port.read() orelse return null;
        if (last == byte) return byte;
        last = byte;
    }
    return null;
}

/// A touchpad register address, carried by four set-resolution commands two
/// bits at a time, highest first: the knock Synaptics defined and Elantech
/// reuses for its firmware queries (Linux synaptics_send_cmd,
/// ps2_sliced_command).
const Address = packed struct(u8) {
    fourth: u2,
    third: u2,
    second: u2,
    first: u2,
};

/// The four resolution values that carry `address`, in the order sent.
pub fn knockFor(address: u8) [4]u2 {
    const a: Address = @bitCast(address);
    return .{ a.first, a.second, a.third, a.fourth };
}

/// The identify register a touchpad answers at address 0.
pub const IDENTIFY = 0x00;
/// Elantech's firmware version register.
pub const ELANTECH_FIRMWARE = 0x01;

/// Whether a reply to the identify knock is a Synaptics pad's: its signature
/// in the middle byte (Linux synaptics_detect).
pub fn isSynaptics(reply: [3]u8) bool {
    return reply[1] == 0x47;
}

/// Whether a reply to Elantech's own knock, three set-scaling-1:1 commands
/// and a status request, is an Elantech pad's (Linux elantech_detect).
pub fn isElantechKnock(reply: [3]u8) bool {
    return reply[0] == 0x3C and reply[1] == 0x03 and (reply[2] == 0xC8 or reply[2] == 0x00);
}

/// Whether Elantech firmware version bytes look like a pad's rather than a
/// mouse that happens to answer the knock with a sample rate (Linux
/// elantech_is_signature_valid).
pub fn isElantechFirmware(version: [3]u8) bool {
    if (version[0] == 0) return false;
    if (version[1] == 0) return true;
    // Hardware version 4 and later can report a revision of 10 or 20; Linux
    // tells them by these bits, with bits 4 and 6 of the second byte free.
    const first: FirmwareFirst = @bitCast(version[0]);
    const second: FirmwareSecond = @bitCast(version[1]);
    const later = first.low >= 6 and second.low == 0xF and !second.bit5 and !second.bit7;
    if (later and version[2] < 40) return true;
    const rates = [_]u8{ 200, 100, 80, 60, 40, 20, 10 };
    return std.mem.findScalar(u8, &rates, version[2]) == null;
}

const FirmwareFirst = packed struct(u8) { low: u4, high: u4 };
const FirmwareSecond = packed struct(u8) {
    low: u4,
    _4: u1,
    bit5: bool,
    _6: u1,
    bit7: bool,
};

/// The first byte of every standard packet. `sync` is always set, and is
/// the only synchronisation the protocol offers.
pub const Flags = packed struct(u8) {
    left: bool = false,
    right: bool = false,
    middle: bool = false,
    sync: bool = false,
    x_negative: bool = false,
    y_negative: bool = false,
    x_overflow: bool = false,
    y_overflow: bool = false,

    pub fn buttons(self: Flags) Buttons {
        return .{ .left = self.left, .right = self.right, .middle = self.middle };
    }
};

/// The fourth byte of an IntelliMouse packet: a four-bit wheel count, two's
/// complement, positive towards the user.
const WheelByte = packed struct(u8) {
    z: i4,
    _rest: u4,
};

/// One packet, decoded. Screen directions: `dy` grows downwards and a
/// positive `wheel` is a turn away from the user.
pub const Motion = struct {
    buttons: Buttons,
    dx: i16,
    dy: i16,
    wheel: i8,
};

/// Collects bytes into packets, three or four long.
pub const Assembler = struct {
    bytes: [4]u8 = @splat(0),
    at: usize = 0,
    len: usize = 3,

    /// Start over, dropping any partial packet. A device set up again, after
    /// a wake or a probe, starts its stream afresh, and a half packet kept
    /// from before would be completed with the wrong bytes; Linux's
    /// __psmouse_set_state clears its packet count on every state change.
    pub fn restart(self: *Assembler, len: usize) void {
        self.* = .{ .len = len };
    }

    /// Take one byte; a whole packet, once there is one.
    pub fn feed(self: *Assembler, byte: u8) ?Motion {
        // A first byte without the sync bit means a byte was lost somewhere,
        // and continuing would offset every packet from here on.
        const first: Flags = @bitCast(byte);
        if (self.at == 0 and !first.sync) return null;

        self.bytes[self.at] = byte;
        self.at += 1;
        if (self.at < self.len) return null;
        self.at = 0;
        return decode(self.bytes, self.len);
    }
};

fn decode(bytes: [4]u8, len: usize) Motion {
    const flags: Flags = @bitCast(bytes[0]);

    // An overflowed axis carries no usable magnitude. Dropping the movement
    // but keeping the buttons means a click during a fast swipe still
    // registers.
    const overflowed = flags.x_overflow or flags.y_overflow;
    const dx: i16 = if (overflowed) 0 else signed(bytes[1], flags.x_negative);
    // PS/2 counts Y upwards and screens count it downwards.
    const dy: i16 = if (overflowed) 0 else -signed(bytes[2], flags.y_negative);

    // Clamped to ±7 so the negation fits whichever way it turned.
    const wheel: i8 = if (len == 4) blk: {
        const z: i8 = @as(WheelByte, @bitCast(bytes[3])).z;
        break :blk -std.math.clamp(z, -7, 7);
    } else 0;

    return .{ .buttons = flags.buttons(), .dx = dx, .dy = dy, .wheel = wheel };
}

/// Movement as a magnitude plus a sign bit in the flags byte: a nine-bit
/// two's complement value split across two places.
fn signed(magnitude: u8, negative: bool) i16 {
    const value: i16 = magnitude;
    return if (negative) value - 256 else value;
}

const Buttons = @import("syscalls.zig").Buttons;
const std = @import("std");

const FakePort = struct {
    answers: []const ?u8,
    at: usize = 0,
    pauses: usize = 0,

    fn read(self: *FakePort) ?u8 {
        defer self.at += 1;
        return if (self.at < self.answers.len) self.answers[self.at] else null;
    }

    fn pause(self: *FakePort) void {
        self.pauses += 1;
    }
};

test "the configuration byte is the first one read twice in a row" {
    var port = FakePort{ .answers = &.{ 0x00, 0x47, 0x47 } };
    try std.testing.expectEqual(@as(?u8, 0x47), settledConfig(&port));
    try std.testing.expectEqual(@as(usize, 2), port.pauses);
}

test "a controller that never settles or stops answering gives nothing" {
    var flipping = FakePort{ .answers = &.{ 1, 2, 1, 2, 1, 2, 1, 2, 1, 2, 1, 2 } };
    try std.testing.expectEqual(@as(?u8, null), settledConfig(&flipping));
    try std.testing.expectEqual(@as(usize, CONFIG_READS), flipping.at);

    var silent = FakePort{ .answers = &.{ 0x47, null } };
    try std.testing.expectEqual(@as(?u8, null), settledConfig(&silent));
}

test "a three-byte packet decodes to screen directions" {
    var stream = Assembler{};
    try std.testing.expectEqual(@as(?Motion, null), stream.feed(0x09));
    try std.testing.expectEqual(@as(?Motion, null), stream.feed(5));
    const m = stream.feed(3).?;
    try std.testing.expect(m.buttons.left);
    try std.testing.expectEqual(@as(i16, 5), m.dx);
    try std.testing.expectEqual(@as(i16, -3), m.dy);
}

test "a byte without sync never starts a packet" {
    var stream = Assembler{};
    try std.testing.expectEqual(@as(?Motion, null), stream.feed(0x00));
    try std.testing.expectEqual(@as(usize, 0), stream.at);
}

test "the wheel nibble is signed and turned to point away from the user" {
    var stream = Assembler{ .len = 4 };
    _ = stream.feed(0x08);
    _ = stream.feed(0);
    _ = stream.feed(0);
    try std.testing.expectEqual(@as(i8, 1), stream.feed(0x0F).?.wheel);
    _ = stream.feed(0x08);
    _ = stream.feed(0);
    _ = stream.feed(0);
    try std.testing.expectEqual(@as(i8, 7), stream.feed(0x08).?.wheel);
}

test "a restart drops the half packet left from before" {
    var stream = Assembler{};
    _ = stream.feed(0x08);
    _ = stream.feed(0x40);
    stream.restart(3);
    // Without the restart this byte would complete the old packet.
    try std.testing.expectEqual(@as(?Motion, null), stream.feed(0x09));
    try std.testing.expectEqual(@as(usize, 1), stream.at);
}

test "an address rides four resolution writes, highest bits first" {
    try std.testing.expectEqual([4]u2{ 0, 0, 0, 0 }, knockFor(IDENTIFY));
    try std.testing.expectEqual([4]u2{ 0, 0, 0, 1 }, knockFor(ELANTECH_FIRMWARE));
    try std.testing.expectEqual([4]u2{ 3, 2, 1, 0 }, knockFor(0xE4));
}

test "each pad is told by its own answer" {
    try std.testing.expect(isSynaptics(.{ 0x01, 0x47, 0x18 }));
    try std.testing.expect(!isSynaptics(.{ 0x3C, 0x03, 0xC8 }));
    try std.testing.expect(isElantechKnock(.{ 0x3C, 0x03, 0xC8 }));
    try std.testing.expect(isElantechKnock(.{ 0x3C, 0x03, 0x00 }));
    try std.testing.expect(!isElantechKnock(.{ 0x3C, 0x03, 0x64 }));
}

test "a sample rate where the firmware revision belongs is a mouse" {
    try std.testing.expect(isElantechFirmware(.{ 0x02, 0x00, 0x22 }));
    try std.testing.expect(isElantechFirmware(.{ 0x04, 0x05, 0x01 }));
    try std.testing.expect(!isElantechFirmware(.{ 0x04, 0x05, 100 }));
    try std.testing.expect(!isElantechFirmware(.{ 0x00, 0x05, 0x01 }));
    try std.testing.expect(isElantechFirmware(.{ 0x46, 0x0F, 20 }));
}
