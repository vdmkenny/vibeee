//! The 16550 UART's control and status registers, as the PC16550D
//! datasheet lays them out, and the loopback check that tells a UART from
//! a floating bus.

/// Modem control (MCR).
pub const ModemControl = packed struct(u8) {
    dtr: bool = false,
    rts: bool = false,
    out1: bool = false,
    /// Gates the UART's interrupt onto the bus on PC wiring.
    out2: bool = false,
    loopback: bool = false,
    _5: u3 = 0,
};

/// Modem status (MSR): four change bits, then the lines themselves.
pub const ModemStatus = packed struct(u8) {
    cts_changed: bool = false,
    dsr_changed: bool = false,
    ri_trailing: bool = false,
    dcd_changed: bool = false,
    cts: bool = false,
    dsr: bool = false,
    ri: bool = false,
    dcd: bool = false,
};

/// Line control (LCR).
pub const LineControl = packed struct(u8) {
    /// Data bits minus five.
    word: u2 = 0,
    two_stop: bool = false,
    parity: bool = false,
    even: bool = false,
    stick: bool = false,
    break_on: bool = false,
    /// The two data registers hold the baud divisor while set.
    divisor_latch: bool = false,
};

/// FIFO control (FCR).
pub const FifoControl = packed struct(u8) {
    enable: bool = false,
    clear_receive: bool = false,
    clear_transmit: bool = false,
    dma_mode: bool = false,
    _4: u2 = 0,
    /// Receive trigger: 1, 4, 8 or 14 bytes.
    trigger: enum(u2) { one, four, eight, fourteen } = .one,
};

/// Whether, in loopback, the modem status mirrors what modem control set:
/// RTS to CTS, DTR to DSR, OUT1 to RI and OUT2 to DCD (PC16550D, loopback
/// mode). Nothing has to travel for this, so it holds the moment it is
/// read; Linux's 8250 autoconfig checks the same mirror for RTS and OUT2.
pub fn loopedBack(set: ModemControl, read: ModemStatus) bool {
    return read.cts == set.rts and read.dsr == set.dtr and read.ri == set.out1 and read.dcd == set.out2;
}

const std = @import("std");

test "a UART mirrors its modem control in loopback" {
    const set = ModemControl{ .rts = true, .out2 = true, .loopback = true };
    try std.testing.expect(loopedBack(set, .{ .cts = true, .dcd = true }));
}

test "a floating bus or a missing line is not a UART" {
    const set = ModemControl{ .rts = true, .out2 = true, .loopback = true };
    try std.testing.expect(!loopedBack(set, @bitCast(@as(u8, 0xFF))));
    try std.testing.expect(!loopedBack(set, .{ .cts = true }));
    try std.testing.expect(!loopedBack(set, .{ .dcd = true }));
    try std.testing.expect(!loopedBack(set, .{ .cts = true, .dcd = true, .dsr = true }));
    try std.testing.expect(!loopedBack(set, .{ .cts = true, .dcd = true, .ri = true }));
    try std.testing.expect(!loopedBack(set, .{}));
}

test "the registers sit where the datasheet puts them" {
    try std.testing.expectEqual(@as(u8, 0x0B), @as(u8, @bitCast(ModemControl{ .dtr = true, .rts = true, .out2 = true })));
    try std.testing.expectEqual(@as(u8, 0x03), @as(u8, @bitCast(LineControl{ .word = 3 })));
    try std.testing.expectEqual(@as(u8, 0x80), @as(u8, @bitCast(LineControl{ .divisor_latch = true })));
    try std.testing.expectEqual(@as(u8, 0xC7), @as(u8, @bitCast(FifoControl{ .enable = true, .clear_receive = true, .clear_transmit = true, .trigger = .fourteen })));
}
