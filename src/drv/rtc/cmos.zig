//! CMOS real-time clock.
//!
//! Generic across every PC, which is why it is worth having even though this
//! machine's coin cell is almost certainly flat after nearly two decades. A
//! wrong wall clock is not merely cosmetic: it breaks TLS certificate
//! validation, so the time has to come from somewhere, and SNTP needs a
//! starting point to correct.
//!
//! The clock holds UTC. Whatever the time is set from is written back, so
//! the next boot, and the next wake from a sleep, start from it. The
//! register formats are in `cmos/format.zig`.

const std = @import("std");
const hal = @import("../../kernel/hal.zig");
const format = @import("cmos/format.zig");

pub const DateTime = format.DateTime;
pub const looksUnset = format.looksUnset;

const ADDRESS = 0x70;
const DATA = 0x71;

const Register = enum(u8) {
    seconds = 0x00,
    minutes = 0x02,
    hours = 0x04,
    day = 0x07,
    month = 0x08,
    year = 0x09,
    status_a = 0x0A,
    status_b = 0x0B,
};

fn read(reg: Register) u8 {
    // Bit 7 of the address port is the NMI disable flag; preserving it as zero
    // keeps NMIs enabled, which is what the BIOS left them as.
    hal.outb(ADDRESS, @backingInt(reg));
    return hal.inb(DATA);
}

fn write(reg: Register, value: u8) void {
    hal.outb(ADDRESS, @backingInt(reg));
    hal.outb(DATA, value);
}

fn statusA() format.StatusA {
    return @bitCast(read(.status_a));
}

fn statusB() format.StatusB {
    return @bitCast(read(.status_b));
}

/// Read the current time.
///
/// The chip updates its registers roughly once a second and the read is not
/// atomic, so a naive read can catch it mid-carry and return 11:59:60. Reading
/// twice and accepting only a matching pair is the standard fix.
pub fn now() DateTime {
    var last = readRaw();
    var attempts: u8 = 0;
    while (attempts < 10) : (attempts += 1) {
        const current = readRaw();
        if (std.meta.eql(current, last)) return current;
        last = current;
    }
    return last;
}

fn readRaw() DateTime {
    var spins: u32 = 0;
    while (statusA().updating and spins < 1_000_000) : (spins += 1) {}

    const raw = format.Registers{
        .second = read(.seconds),
        .minute = read(.minutes),
        .hour = read(.hours),
        .day = read(.day),
        .month = read(.month),
        .year = read(.year),
    };
    return format.decode(raw, statusB());
}

/// Write `t` into the clock, in whichever format the firmware left it in.
/// False for a time the clock's two year digits cannot hold.
///
/// Updates are held with SET and the divider is held in reset while the
/// registers are written, then both are put back as they were, so the new
/// second starts whole (MC146818A datasheet, "Register B" SET bit and
/// "Register A" divider; Linux mc146818_set_time in
/// drivers/rtc/rtc-mc146818-lib.c).
pub fn store(t: DateTime) bool {
    const b = statusB();
    const registers = format.encode(t, b) orelse return false;
    const a = statusA();

    var holding = b;
    holding.set = true;
    write(.status_b, @bitCast(holding));
    var resetting = a;
    resetting.divider = .reset;
    write(.status_a, @bitCast(resetting));

    write(.year, registers.year);
    write(.month, registers.month);
    write(.day, registers.day);
    write(.hours, registers.hour);
    write(.minutes, registers.minute);
    write(.seconds, registers.second);

    var running = b;
    running.set = false;
    write(.status_b, @bitCast(running));
    write(.status_a, @bitCast(a));
    return true;
}
