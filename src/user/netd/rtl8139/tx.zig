//! What a transmit slot's status register says about the frame in it.
//!
//! The decisions half of the RTL8139's transmit side, kept apart from the
//! port I/O so every reading is a table entry. The register is TSD0-3
//! (RTL8139 datasheet, "Transmit Status of Descriptor"); how a reading is
//! acted on follows Linux rtl8139_tx_interrupt in
//! drivers/net/ethernet/realtek/8139too.c.

const std = @import("std");

/// TSD: writing a length hands a host-owned slot to the device.
pub const TxStatus = packed struct(u32) {
    size: u13 = 0,
    /// The frame has been copied into the transmit FIFO. Not the end of
    /// it: the transmission itself, and its outcome, follow.
    host_owns: bool = false,
    underrun: bool = false,
    ok: bool = false,
    early_threshold: u6 = 0,
    _22: u2 = 0,
    collisions: u4 = 0,
    carrier_heartbeat: bool = false,
    out_of_window: bool = false,
    aborted: bool = false,
    carrier_lost: bool = false,
};

/// What became of the frame in a slot.
pub const Settled = enum {
    /// Still being sent: the slot is the device's.
    pending,
    sent,
    /// Sent badly: an underrun, or a collision past the slot time.
    failed,
    /// Given up on after too many collisions. The transmitter stays in its
    /// abort state until CLRABT in TCR is written, which sends the frame
    /// again (datasheet, "Transmit Configuration Register" bit 0).
    aborted,
};

/// The slot is done once the frame was sent, underran or was aborted, the
/// three outcomes Linux waits for. OWN alone is the copy into the FIFO,
/// not the end of the transmission.
pub fn settled(status: TxStatus) Settled {
    if (status.aborted) return .aborted;
    if (status.underrun or (status.ok and status.out_of_window)) return .failed;
    if (status.ok) return .sent;
    return .pending;
}

test "a slot is settled by how its frame went, not by its copy into the FIFO" {
    const Case = struct { status: TxStatus, settled: Settled };
    const cases = [_]Case{
        .{ .status = .{}, .settled = .pending },
        .{ .status = .{ .host_owns = true }, .settled = .pending },
        .{ .status = .{ .host_owns = true, .ok = true }, .settled = .sent },
        .{ .status = .{ .host_owns = true, .ok = true, .collisions = 3 }, .settled = .sent },
        .{ .status = .{ .host_owns = true, .underrun = true }, .settled = .failed },
        .{ .status = .{ .host_owns = true, .ok = true, .out_of_window = true }, .settled = .failed },
        .{ .status = .{ .host_owns = true, .aborted = true }, .settled = .aborted },
        .{ .status = .{ .host_owns = true, .aborted = true, .out_of_window = true }, .settled = .aborted },
    };
    for (cases) |case| try std.testing.expectEqual(case.settled, settled(case.status));
}

test "the status bits are where the datasheet puts them" {
    try std.testing.expectEqual(@as(u32, 0x0000_2000), @as(u32, @bitCast(TxStatus{ .host_owns = true })));
    try std.testing.expectEqual(@as(u32, 0x0000_4000), @as(u32, @bitCast(TxStatus{ .underrun = true })));
    try std.testing.expectEqual(@as(u32, 0x0000_8000), @as(u32, @bitCast(TxStatus{ .ok = true })));
    try std.testing.expectEqual(@as(u32, 0x2000_0000), @as(u32, @bitCast(TxStatus{ .out_of_window = true })));
    try std.testing.expectEqual(@as(u32, 0x4000_0000), @as(u32, @bitCast(TxStatus{ .aborted = true })));
}
