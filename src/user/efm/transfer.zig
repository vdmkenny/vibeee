//! What a copy or a move between the panes does, decided before any file
//! is touched.

const std = @import("std");

/// What is at the destination's name already.
pub const Taken = enum { free, file, folder };

pub const Plan = enum {
    /// The same file on both sides. Copying one onto itself opens the
    /// destination for writing, which empties it before a byte is read.
    itself,
    /// A folder has the name; a file does not replace one.
    blocked,
    /// A file has the name: replaced only once the person says so.
    ask_replace,
    go,
};

pub fn plan(from: []const u8, to: []const u8, taken: Taken) Plan {
    if (std.mem.eql(u8, from, to)) return .itself;
    return switch (taken) {
        .free => .go,
        .file => .ask_replace,
        .folder => .blocked,
    };
}

test "a file already at the destination is replaced only when asked" {
    const t = std.testing;
    try t.expectEqual(Plan.go, plan("/home/a.txt", "/media/usb0/a.txt", .free));
    try t.expectEqual(Plan.ask_replace, plan("/home/a.txt", "/media/usb0/a.txt", .file));
    try t.expectEqual(Plan.blocked, plan("/home/a.txt", "/media/usb0/a.txt", .folder));
    try t.expectEqual(Plan.itself, plan("/home/a.txt", "/home/a.txt", .file));
}
