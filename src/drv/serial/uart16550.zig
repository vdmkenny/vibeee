//! 16550 UART.
//!
//! The target machine has no serial port. This driver exists anyway, for two
//! reasons that both pay for its eighty lines many times over:
//!
//!   * **QEMU has one.** Mirroring the console to it turns kernel output
//!     from screenshot archaeology into readable, greppable, scrollable text.
//!   * **Other machines have one.** A generic netbook or development board is
//!     far easier to bring up when the very first boot can talk.
//!
//! Probed rather than assumed: a port that is not there reads back 0xFF, and
//! the loopback self-test below distinguishes a real UART from a floating bus.

const std = @import("std");
const hal = @import("../../kernel/hal.zig");

/// Standard PC port assignments. COM1 first because that is where everything
/// looks by default.
const CANDIDATES = [_]u16{ 0x3F8, 0x2F8, 0x3E8, 0x2E8 };

const REG_DATA = 0;
const REG_INT_ENABLE = 1;
const REG_DIVISOR_LOW = 0;
const REG_DIVISOR_HIGH = 1;
const REG_FIFO_CTRL = 2;
const REG_LINE_CTRL = 3;
const REG_MODEM_CTRL = 4;
const REG_LINE_STATUS = 5;
const REG_MODEM_STATUS = 6;

/// Line status: the transmit-empty bit is the only one read.
const LineStatus = packed struct(u8) {
    _low: u5 = 0,
    tx_empty: bool = false,
    _high: u2 = 0,
};

const uart = @import("lib").uart;

/// 8N1, the only framing the console uses.
const EIGHT_N_ONE = uart.LineControl{ .word = 3 };
/// Running: DTR and RTS up, and OUT2, which gates the interrupt on PC wiring.
const RUNNING = uart.ModemControl{ .dtr = true, .rts = true, .out2 = true };
/// The loopback check's pattern: RTS and OUT2, the pair Linux's 8250
/// autoconfig sets, with DTR and OUT1 left low so a stuck line shows.
const LOOPBACK = uart.ModemControl{ .rts = true, .out2 = true, .loopback = true };

var base: ?u16 = null;

/// 115200 baud: divisor 1 from the 115200 Hz base clock.
const DIVISOR: u16 = 1;

fn configure(io: u16) void {
    hal.outb(io + REG_INT_ENABLE, 0x00); // polled output only
    hal.outb(io + REG_LINE_CTRL, @bitCast(uart.LineControl{ .divisor_latch = true }));
    const divisor: [2]u8 = @bitCast(std.mem.nativeToLittle(u16, DIVISOR));
    hal.outb(io + REG_DIVISOR_LOW, divisor[0]);
    hal.outb(io + REG_DIVISOR_HIGH, divisor[1]);
    hal.outb(io + REG_LINE_CTRL, @bitCast(EIGHT_N_ONE));
    hal.outb(io + REG_FIFO_CTRL, @bitCast(uart.FifoControl{
        .enable = true,
        .clear_receive = true,
        .clear_transmit = true,
        .trigger = .fourteen,
    }));
    hal.outb(io + REG_MODEM_CTRL, @bitCast(RUNNING));
}

/// Put the UART in loopback and check its modem status mirrors what was set.
///
/// Reading a register is not enough to prove a UART is present: an absent port
/// reads 0xFF, and some chipsets float. The mirror needs nothing to travel,
/// where a looped data byte takes a character time to arrive.
fn probe(io: u16) bool {
    configure(io);

    hal.outb(io + REG_MODEM_CTRL, @bitCast(LOOPBACK));
    const read: uart.ModemStatus = @bitCast(hal.inb(io + REG_MODEM_STATUS));
    hal.outb(io + REG_MODEM_CTRL, @bitCast(RUNNING));

    return uart.loopedBack(LOOPBACK, read);
}

pub fn init() ?u16 {
    for (CANDIDATES) |io| {
        if (probe(io)) {
            base = io;
            configure(io);
            return io;
        }
    }
    return null;
}

pub fn present() bool {
    return base != null;
}

fn putByte(io: u16, byte: u8) void {
    // Bounded wait: a UART with no reader attached still drains, but a
    // misconfigured one must not hang the machine that is trying to report why.
    var spins: u32 = 0;
    while (spins < 100_000) : (spins += 1) {
        const line: LineStatus = @bitCast(hal.inb(io + REG_LINE_STATUS));
        if (line.tx_empty) break;
    }
    hal.outb(io + REG_DATA, byte);
}

/// Write bytes, translating bare newlines for terminals that expect CRLF.
pub fn write(bytes: []const u8) void {
    const io = base orelse return;
    for (bytes) |b| {
        if (b == '\n') putByte(io, '\r');
        putByte(io, b);
    }
}
