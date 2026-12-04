//! What a device's `_PRW` says about waking the machine.
//!
//! The decision half. `_PRW` is a package whose first element names the
//! general-purpose event that wakes the device and whose second is the
//! deepest sleep state it can wake from (ACPI 6.5 §7.3.13). The event is
//! either an index into the FADT's own GPE blocks or a two-element package
//! of a GPE block device and an index into its blocks; the caller resolves
//! the device and hands the index here. Linux reads the same package in
//! acpi_bus_extract_wakeup_device_power_package.

/// The first element of `_PRW`, as the caller found it.
pub const Event = union(enum) {
    /// An index into the GPE blocks the FADT describes.
    fadt: u64,
    /// An index into the blocks of a GPE block device.
    block: u64,
    /// Anything else: a malformed package, which wakes nothing.
    unreadable,
};

/// The GPE index to arm for waking from `state`, or null when this `_PRW`
/// cannot wake the machine from it: the event is unreadable, the index does
/// not fit the sixteen bits a GPE number has, or the device can only wake
/// from shallower states than `state`.
pub fn gpeFor(event: Event, deepest: u64, state: u64) ?u16 {
    const index = switch (event) {
        .fadt, .block => |at| at,
        .unreadable => return null,
    };
    if (index > std.math.maxInt(u16)) return null;
    if (deepest < state) return null;
    return @intCast(index);
}

/// How a device is told it may wake the machine, or may no longer.
pub const Switch = union(enum) {
    /// `_DSW(enable, target sleep state, target device state)`, ACPI 6.5
    /// §7.3.1.
    dsw: [3]u64,
    /// `_PSW(enable)`, the ACPI 1.0 method `_DSW` replaced, §7.3.2.
    psw: u64,
    /// Neither: the GPE alone decides.
    none,
};

/// The device state a waking device is left in. Linux's
/// acpi_enable_wakeup_device_power passes D3 to `_DSW` for system sleep,
/// and 0 for all three when it disables.
const D3 = 3;

/// The call that enables or disables `device` waking from `state`, `_DSW`
/// preferred over `_PSW` as the specification asks.
pub fn switchFor(has_dsw: bool, has_psw: bool, enable: bool, state: u64) Switch {
    if (has_dsw) return .{ .dsw = if (enable) .{ 1, state, D3 } else .{ 0, 0, 0 } };
    if (has_psw) return .{ .psw = @intFromBool(enable) };
    return .none;
}

const std = @import("std");

test "an event in either kind of block wakes from a state it reaches" {
    try std.testing.expectEqual(@as(?u16, 0x1D), gpeFor(.{ .fadt = 0x1D }, 4, 3));
    try std.testing.expectEqual(@as(?u16, 2), gpeFor(.{ .block = 2 }, 3, 3));
}

test "a device that wakes only from shallower states is not armed" {
    try std.testing.expectEqual(@as(?u16, null), gpeFor(.{ .fadt = 0x0B }, 1, 3));
}

test "an index past sixteen bits or an unreadable event arms nothing" {
    try std.testing.expectEqual(@as(?u16, null), gpeFor(.{ .fadt = 0x1_0000 }, 5, 3));
    try std.testing.expectEqual(@as(?u16, null), gpeFor(.unreadable, 5, 3));
}

test "_DSW is preferred and names the state and D3 when enabling" {
    try std.testing.expectEqual(Switch{ .dsw = .{ 1, 3, 3 } }, switchFor(true, true, true, 3));
    try std.testing.expectEqual(Switch{ .dsw = .{ 0, 0, 0 } }, switchFor(true, false, false, 3));
}

test "_PSW stands in for a missing _DSW, and neither means nothing to call" {
    try std.testing.expectEqual(Switch{ .psw = 1 }, switchFor(false, true, true, 3));
    try std.testing.expectEqual(Switch{ .psw = 0 }, switchFor(false, true, false, 3));
    try std.testing.expectEqual(Switch.none, switchFor(false, false, true, 3));
}
