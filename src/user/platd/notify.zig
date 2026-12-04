//! What a notification from one of the specification's own devices means.
//!
//! The decision half of `hotkey.zig`: a device kind and a value in, a meaning
//! out, with nothing evaluated, so every row is checked on the host. Values
//! are ACPI 6.5 section 5.6.6 (device object notifications) and the button
//! devices of section 4.8.2.2; the button rows match Linux's
//! drivers/acpi/button.c, acpi_button_notify.

/// Which kind of device sent it, which decides what the number is worth.
pub const Kind = enum { vendor, display, power_button, sleep_button, lid, battery, mains };

/// What the specification makes of it. `vendor` is handed to the maker's own
/// table, which is the only place those numbers mean anything.
pub const Meaning = enum {
    vendor,
    unknown,
    display_switch,
    brightness_cycle,
    brightness_up,
    brightness_down,
    brightness_off,
    power,
    sleep,
    lid_changed,
    battery_changed,
    mains_changed,
};

/// Notify 0x80 on a control method button: it was pressed (4.8.2.2.1.2,
/// 4.8.2.2.2.2).
const BUTTON_PRESSED = 0x80;

pub fn meaning(kind: Kind, value: u64) Meaning {
    return switch (kind) {
        .vendor => .vendor,
        // Appendix B.6, the display output device's notifications.
        .display => switch (value) {
            0x80, 0x81, 0x82, 0x83, 0x84 => .display_switch,
            0x85 => .brightness_cycle,
            0x86 => .brightness_up,
            0x87 => .brightness_down,
            0x88 => .brightness_off,
            else => .unknown,
        },
        // Only 0x80 is a press. 0x02 is Device Wake, sent to the button that
        // woke the machine; taken as a press it would put the machine back
        // to sleep, or ask to power off, the moment it woke.
        .power_button => if (value == BUTTON_PRESSED) .power else .unknown,
        .sleep_button => if (value == BUTTON_PRESSED) .sleep else .unknown,
        .lid => .lid_changed,
        .battery => .battery_changed,
        .mains => .mains_changed,
    };
}

const std = @import("std");

test "a button is pressed only by 0x80" {
    try std.testing.expectEqual(Meaning.power, meaning(.power_button, 0x80));
    try std.testing.expectEqual(Meaning.sleep, meaning(.sleep_button, 0x80));
    try std.testing.expectEqual(Meaning.unknown, meaning(.power_button, 0x02));
    try std.testing.expectEqual(Meaning.unknown, meaning(.sleep_button, 0x02));
}

test "display notifications follow appendix B" {
    try std.testing.expectEqual(Meaning.display_switch, meaning(.display, 0x80));
    try std.testing.expectEqual(Meaning.brightness_up, meaning(.display, 0x86));
    try std.testing.expectEqual(Meaning.brightness_off, meaning(.display, 0x88));
    try std.testing.expectEqual(Meaning.unknown, meaning(.display, 0x89));
}

test "status devices report a change whatever the value" {
    try std.testing.expectEqual(Meaning.battery_changed, meaning(.battery, 0x81));
    try std.testing.expectEqual(Meaning.mains_changed, meaning(.mains, 0x80));
    try std.testing.expectEqual(Meaning.lid_changed, meaning(.lid, 0x80));
    try std.testing.expectEqual(Meaning.vendor, meaning(.vendor, 0x10));
}
