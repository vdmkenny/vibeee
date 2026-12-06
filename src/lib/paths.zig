//! Paths, as text.
//!
//! Joining and taking apart, which every tool that walks a tree or moves a
//! file needs and each was writing again slightly differently. Nothing here
//! touches the filesystem: whether a path names anything is a question for
//! whoever opens it.

const std = @import("std");
const str = @import("str.zig");

pub const SEPARATOR = '/';

/// The longest path anything here builds.
///
/// A budget rather than a rule the filesystem enforces: a program walking a
/// tree, copying a file or naming a destination puts a path on its own
/// storage, and every one of them was picking a number. Long enough for a
/// card's own nesting under a mount point with room to spare, short enough
/// that a few of them fit on the thirty-two kilobyte user stack.
pub const MAX = 256;

/// Where something is: the path without its last component, and the root
/// for what is directly under it. A trailing slash is ignored, as `base`
/// ignores it, so `parent("/home/pictures/")` is `/home`.
pub fn parent(path: []const u8) []const u8 {
    return std.Io.Dir.path.dirnamePosix(path) orelse "/";
}

/// The last component: what something is called, without where it is.
///
/// A trailing slash is ignored, so `base("/etc/")` is `etc` rather than
/// nothing, which is what somebody writing `mv x /etc/` means by it.
pub fn base(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 0 and path[end - 1] == SEPARATOR) end -= 1;

    var start = end;
    while (start > 0 and path[start - 1] != SEPARATOR) start -= 1;
    return path[start..end];
}

/// `dir` and `name` with exactly one separator between them, however many
/// either of them arrived with.
/// The two, joined into `buf`, or null when they do not fit.
///
/// A path cut short names something else, and a caller acting on one moves
/// or removes whatever that turns out to be. Refused rather than
/// truncated; a caller only showing a path can use `join` and settle for
/// what came back.
pub fn joined(dir: []const u8, name: []const u8, buf: []u8) ?[]const u8 {
    var built = str.Builder{ .buf = buf };
    write(&built, dir, name);
    return if (built.whole()) built.done() else null;
}

/// The same, cut short where it does not fit. For showing a path rather
/// than acting on one.
pub fn join(dir: []const u8, name: []const u8, buf: []u8) []const u8 {
    var built = str.Builder{ .buf = buf };
    write(&built, dir, name);
    return built.done();
}

/// Whether `path` is `root` or lies under it, by whole components:
/// `/home/notes` is within `/home`, and `/homework` is not.
pub fn within(path: []const u8, root: []const u8) bool {
    var end = root.len;
    while (end > 1 and root[end - 1] == SEPARATOR) end -= 1;
    const trimmed = root[0..end];
    if (!std.mem.startsWith(u8, path, trimmed)) return false;
    if (path.len == trimmed.len) return true;
    return trimmed[trimmed.len - 1] == SEPARATOR or path[trimmed.len] == SEPARATOR;
}

/// `path`, which lies within `from`, at the same place within `to`, built
/// into `buf`. Null when it is not within `from` or does not fit.
pub fn rebased(path: []const u8, from: []const u8, to: []const u8, buf: []u8) ?[]const u8 {
    if (!within(path, from)) return null;
    var end = from.len;
    while (end > 1 and from[end - 1] == SEPARATOR) end -= 1;
    const rest = if (end == 1) path[1..] else path[end..];
    if (rest.len == 0) {
        if (to.len > buf.len) return null;
        @memcpy(buf[0..to.len], to);
        return buf[0..to.len];
    }
    return joined(to, rest, buf);
}

fn write(built: *str.Builder, dir: []const u8, name: []const u8) void {
    var end = dir.len;
    while (end > 1 and dir[end - 1] == SEPARATOR) end -= 1;
    built.text(dir[0..end]);

    if (end > 0 and dir[end - 1] != SEPARATOR) built.byte(SEPARATOR);

    var from: usize = 0;
    while (from < name.len and name[from] == SEPARATOR) from += 1;
    built.text(name[from..]);
}

test "the parent is the path without its last component, and the root has itself" {
    const testing = std.testing;
    try testing.expectEqualStrings("/home", parent("/home/pictures"));
    try testing.expectEqualStrings("/home", parent("/home/pictures/"));
    try testing.expectEqualStrings("/", parent("/home"));
    try testing.expectEqualStrings("/", parent("/"));
}

test "a joined path that does not fit is refused rather than cut short" {
    var room: [16]u8 = undefined;
    try std.testing.expectEqualStrings("/home/notes", joined("/home", "notes", &room).?);

    // One byte short is a different path, and naming it would move or
    // remove whatever it turns out to be.
    var tight: [8]u8 = undefined;
    try std.testing.expectEqual(@as(?[]const u8, null), joined("/home", "notes", &tight));
    // Shown rather than acted on, the same call cuts it.
    try std.testing.expectEqualStrings("/home/no", join("/home", "notes", &tight));

    // Exactly the room it needs is not too little.
    var exact: [11]u8 = undefined;
    try std.testing.expectEqualStrings("/home/notes", joined("/home", "notes", &exact).?);
}

test "a path is within a root by whole components" {
    const testing = std.testing;
    try testing.expect(within("/home/notes", "/home"));
    try testing.expect(within("/home", "/home"));
    try testing.expect(within("/home/notes", "/home/"));
    try testing.expect(within("/home", "/"));
    try testing.expect(!within("/homework", "/home"));
    try testing.expect(!within("/home", "/home/notes"));
}

test "a path is carried from one root to the same place under another" {
    const testing = std.testing;
    var room: [64]u8 = undefined;
    try testing.expectEqualStrings("/media/usb0/a/b.txt", rebased("/home/a/b.txt", "/home", "/media/usb0", &room).?);
    try testing.expectEqualStrings("/media/usb0", rebased("/home", "/home/", "/media/usb0", &room).?);
    try testing.expectEqualStrings("/x/etc/hosts", rebased("/etc/hosts", "/", "/x", &room).?);
    try testing.expectEqual(@as(?[]const u8, null), rebased("/homework/a", "/home", "/x", &room));
    var tight: [8]u8 = undefined;
    try testing.expectEqual(@as(?[]const u8, null), rebased("/home/a/b.txt", "/home", "/media/usb0", &tight));
}
