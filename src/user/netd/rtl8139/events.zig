//! What the RTL8139's interrupt status register says fired.
//!
//! The decisions half of the driver's interrupt path, kept apart from the
//! port I/O so every reading is a table entry. The register is ISR at 0x3E
//! and IMR at 0x3C (RTL8139 datasheet, "Interrupt Status Register"); how a
//! cause is acted on follows Linux rtl8139_interrupt in
//! drivers/net/ethernet/realtek/8139too.c.

const std = @import("std");

/// ISR and IMR share a shape: what fired, and what is let through. Writing
/// a bit back to ISR clears it.
pub const Events = packed struct(u16) {
    rx_ok: bool = false,
    rx_error: bool = false,
    tx_ok: bool = false,
    tx_error: bool = false,
    rx_overflow: bool = false,
    /// PUN/LinkChg: CAPR was written with the ring empty, or the link
    /// changed (datasheet, "Interrupt Status Register" bit 5). The two
    /// share the bit; Linux 8139too tells them apart through CSCR before
    /// rtl_check_media, and reading the link again costs the same.
    link_change: bool = false,
    rx_fifo_overflow: bool = false,
    _7: u1 = 0,
    _8: u6 = 0,
    pci_timeout: bool = false,
    pci_error: bool = false,

    /// Every cause the driver acts on, as IMR lets them through.
    pub const up = Events{
        .rx_ok = true,
        .rx_error = true,
        .tx_ok = true,
        .tx_error = true,
        .rx_overflow = true,
        .link_change = true,
        .rx_fifo_overflow = true,
        .pci_timeout = true,
        .pci_error = true,
    };

    pub fn hasWork(self: Events) bool {
        return self.rx_ok or self.rx_error or self.tx_ok or self.tx_error or
            self.rx_overflow or self.link_change or self.rx_fifo_overflow or
            self.pci_timeout or self.pci_error;
    }

    pub fn hasRx(self: Events) bool {
        return self.rx_ok or self.rx_error or self.rx_overflow;
    }

    /// A receive FIFO overflow is not traffic to drain. The receiver has
    /// lost count of how much of the frame in flight it wrote, so the
    /// boundary between records is gone and every length read from here
    /// on is a guess: it takes the reset path, not the drain.
    pub fn losesSync(self: Events) bool {
        return self.rx_fifo_overflow;
    }

    pub fn hasTx(self: Events) bool {
        return self.tx_ok or self.tx_error;
    }
};

test "the causes are where the datasheet puts them" {
    const Case = struct { events: Events, bits: u16 };
    const cases = [_]Case{
        .{ .events = .{ .rx_ok = true }, .bits = 0x0001 },
        .{ .events = .{ .rx_error = true }, .bits = 0x0002 },
        .{ .events = .{ .tx_ok = true }, .bits = 0x0004 },
        .{ .events = .{ .tx_error = true }, .bits = 0x0008 },
        .{ .events = .{ .rx_overflow = true }, .bits = 0x0010 },
        .{ .events = .{ .link_change = true }, .bits = 0x0020 },
        .{ .events = .{ .rx_fifo_overflow = true }, .bits = 0x0040 },
        .{ .events = .{ .pci_timeout = true }, .bits = 0x4000 },
        .{ .events = .{ .pci_error = true }, .bits = 0x8000 },
    };
    for (cases) |case| try std.testing.expectEqual(case.bits, @as(u16, @bitCast(case.events)));
}

test "every cause let through is work, and a link change among them" {
    try std.testing.expect(Events.up.link_change);
    try std.testing.expect((Events{ .link_change = true }).hasWork());
    try std.testing.expect(!(Events{}).hasWork());
    const info = @typeInfo(Events).@"struct";
    inline for (info.field_names, info.field_types) |field_name, field_type| {
        if (field_type != bool) continue;
        var one = Events{};
        @field(one, field_name) = true;
        try std.testing.expectEqual(@field(Events.up, field_name), one.hasWork());
    }
}
