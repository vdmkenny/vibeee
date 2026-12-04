//! Whether the firmware's events are delivered this boot.
//!
//! The decision half: the machine's quirk and the boot line in, a yes or
//! no out. On by default, as ACPI expects of a running system; held off
//! where a quirk says delivering them is unsafe; and `acpi.events=on` or
//! `acpi.events=off` on the boot line overrides either, so a held machine
//! can be tried without a rebuild and any other can be kept quiet.

const cmdline = @import("lib").cmdline;

pub const BOOT_KEY = "acpi.events";

pub fn wanted(held_by_quirk: bool, boot_line: []const u8) bool {
    if (cmdline.value(boot_line, BOOT_KEY)) |said| {
        if (std.mem.eql(u8, said, "on")) return true;
        if (std.mem.eql(u8, said, "off")) return false;
    }
    return !held_by_quirk;
}

const std = @import("std");

test "events are on unless a quirk holds them" {
    try std.testing.expect(wanted(false, ""));
    try std.testing.expect(!wanted(true, "verbose"));
}

test "the boot line overrides the quirk either way" {
    try std.testing.expect(wanted(true, "verbose acpi.events=on"));
    try std.testing.expect(!wanted(false, "acpi.events=off debug"));
}

test "a value that is neither on nor off leaves the default" {
    try std.testing.expect(!wanted(true, "acpi.events=maybe"));
    try std.testing.expect(wanted(false, "acpi.events="));
    try std.testing.expect(!wanted(true, "noacpi.events=on"));
}
