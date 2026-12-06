//! The services held down at boot, as a list of names.
//!
//! The decision half of init's `/etc/disabled` and `/cfg/disabled`: which
//! names a list holds, and what a service's state becomes once a list is
//! read. Apart from the files, so every case is a table entry here.
//!
//! The list is read twice on a machine whose settings volume arrives late:
//! once at start, from whichever list there is, and again when the volume
//! is mounted, from the one kept on it. The second reading decides, except
//! for what the boot line held down, which holds for the boot whatever a
//! list says.

const std = @import("std");

/// Whether `text`, one name per line with `#` comments, names `service`.
pub fn lists(text: []const u8, service: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, " \t\r");
        if (name.len == 0 or name[0] == '#') continue;
        if (std.mem.eql(u8, name, service)) return true;
    }
    return false;
}

/// What a list asks of one service.
pub const Change = enum {
    /// It is as the list wants.
    keep,
    /// It should start: enabled, and started when its turn comes.
    enable,
    /// It should not start, and goes down if it is running.
    disable,
};

/// What reading a list does to a service that is enabled or not, and held
/// by the boot line or not.
pub fn change(listed: bool, enabled: bool, held_by_boot_line: bool) Change {
    if (held_by_boot_line) return .keep;
    if (listed == !enabled) return .keep;
    return if (listed) .disable else .enable;
}

const testing = std.testing;

test "a list names whole names, and skips comments and blank lines" {
    const text = "# Held down.\n\neeewm\n  logd \r\n";
    try testing.expect(lists(text, "eeewm"));
    try testing.expect(lists(text, "logd"));
    try testing.expect(!lists(text, "eee"));
    try testing.expect(!lists(text, "Held"));
    try testing.expect(!lists("", "eeewm"));
}

test "a list read again enables and disables, but never what the boot line held" {
    try testing.expectEqual(Change.disable, change(true, true, false));
    try testing.expectEqual(Change.enable, change(false, false, false));
    try testing.expectEqual(Change.keep, change(true, false, false));
    try testing.expectEqual(Change.keep, change(false, true, false));
    try testing.expectEqual(Change.keep, change(false, false, true));
    try testing.expectEqual(Change.keep, change(true, true, true));
}
