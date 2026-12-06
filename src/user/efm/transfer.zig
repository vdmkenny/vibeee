//! What a copy or a move between the panes does, decided before any file
//! is touched.

const std = @import("std");
const paths = @import("lib").paths;

/// What is at the destination's name already.
pub const Taken = enum { free, file, folder };

/// What is being carried.
pub const Kind = enum { file, folder };

pub const Plan = enum {
    /// The same file on both sides. Copying one onto itself opens the
    /// destination for writing, which empties it before a byte is read.
    itself,
    /// A folder carried into itself, which would walk into its own copy.
    inside,
    /// A folder has the name, or a folder is carried onto anything: neither
    /// is replaced.
    blocked,
    /// A file has the name: replaced only once the person says so.
    ask_replace,
    go,
};

pub fn plan(from: []const u8, to: []const u8, kind: Kind, taken: Taken) Plan {
    if (std.mem.eql(u8, from, to)) return .itself;
    if (kind == .folder and paths.within(to, from)) return .inside;
    return switch (taken) {
        .free => .go,
        .file => if (kind == .folder) .blocked else .ask_replace,
        .folder => .blocked,
    };
}

test "a file already at the destination is replaced only when asked" {
    const t = std.testing;
    try t.expectEqual(Plan.go, plan("/home/a.txt", "/media/usb0/a.txt", .file, .free));
    try t.expectEqual(Plan.ask_replace, plan("/home/a.txt", "/media/usb0/a.txt", .file, .file));
    try t.expectEqual(Plan.blocked, plan("/home/a.txt", "/media/usb0/a.txt", .file, .folder));
    try t.expectEqual(Plan.itself, plan("/home/a.txt", "/home/a.txt", .file, .file));
}

test "a folder goes only where nothing has its name, and never into itself" {
    const t = std.testing;
    try t.expectEqual(Plan.go, plan("/home/photos", "/media/usb0/photos", .folder, .free));
    try t.expectEqual(Plan.blocked, plan("/home/photos", "/media/usb0/photos", .folder, .file));
    try t.expectEqual(Plan.blocked, plan("/home/photos", "/media/usb0/photos", .folder, .folder));
    try t.expectEqual(Plan.inside, plan("/home/photos", "/home/photos/photos", .folder, .free));
    try t.expectEqual(Plan.go, plan("/home/photos", "/home/photos2", .folder, .free));
}
