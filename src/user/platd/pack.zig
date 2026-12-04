//! Whether the battery bay holds a pack, and whether what was read about the
//! pack still describes the one in it.
//!
//! The decision half. A control-method battery's device stays in the
//! namespace with the bay empty; bit 4 of its `_STA` says whether a pack is
//! in it (ACPI 6.5 §6.3.7), and `_BIF` and `_BST` describe nothing while it
//! is clear. A pack put back may be a different one, so its static
//! information is read again, as Linux's battery.c does when the bit
//! returns or notify 0x81 arrives.

/// What a read of the battery has to do.
pub const Read = enum {
    /// The bay is empty: report no pack and forget the last one.
    absent,
    /// Read `_BIF` before `_BST`: nothing is known about this pack yet.
    describe,
    /// `_BST` alone; the pack is the one `_BIF` already described.
    measure,
};

/// `pack_present` is `_STA`'s battery-present bit, or null for a battery
/// with no `_STA`, which the specification says is present.
pub fn next(pack_present: ?bool, described: bool) Read {
    if (pack_present == false) return .absent;
    return if (described) .measure else .describe;
}

/// Notify 0x81 on a battery: its static information changed, which is what
/// a pack being inserted or removed raises (ACPI 6.5 §5.6.6).
pub const INFORMATION_CHANGED = 0x81;

const std = @import("std");

test "an empty bay is absent whatever was read before" {
    try std.testing.expectEqual(Read.absent, next(false, true));
    try std.testing.expectEqual(Read.absent, next(false, false));
}

test "a pack is described once and measured after" {
    try std.testing.expectEqual(Read.describe, next(true, false));
    try std.testing.expectEqual(Read.measure, next(true, true));
}

test "a battery with no _STA counts as holding a pack" {
    try std.testing.expectEqual(Read.describe, next(null, false));
    try std.testing.expectEqual(Read.measure, next(null, true));
}
