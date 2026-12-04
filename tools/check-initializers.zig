//! Fails the build on an early exit inside an initializer written through a
//! pointer.
//!
//! `slot.* = .{ .name = found orelse return null };` writes through the
//! result location: the destination is filled in as the initializer is
//! evaluated, so the return leaves it half written, a union with its tag set
//! and its payload undefined. The value has to be unwrapped into a local
//! first. The compiler accepts both forms.
//!
//! Textual, one line at a time, like `check-imports.zig`: an initializer
//! spread over several lines is not seen.

const std = @import("std");

/// Whether `line` assigns an initializer through a pointer and leaves it
/// early with `orelse return`, `catch return` or `try`.
pub fn escapes(line: []const u8) bool {
    const code = if (std.mem.find(u8, line, "//")) |comment| line[0..comment] else line;
    const assign = std.mem.find(u8, code, ".* = ") orelse return false;
    const value = std.mem.trimStart(u8, code[assign + ".* = ".len ..], " ");
    const brace = std.mem.findScalar(u8, value, '{') orelse return false;
    // `.{` or a type name directly before the brace: an initializer, not a
    // block or a call that takes one.
    for (value[0..brace]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.')) return false;
    }
    const inside = value[brace..];
    return std.mem.find(u8, inside, "orelse return") != null or
        std.mem.find(u8, inside, "catch return") != null or
        hasWord(inside, "try");
}

/// `word` standing alone, not inside a name such as `.entry`.
fn hasWord(text: []const u8, word: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, text, at, word)) |found| {
        at = found + word.len;
        const before_ok = found == 0 or !isNameByte(text[found - 1]);
        const after_ok = at < text.len and text[at] == ' ';
        if (before_ok and after_ok) return true;
    }
    return false;
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.';
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var found: usize = 0;
    for ([_][]const u8{ "src", "apps" }) |top| {
        var root = try std.Io.Dir.cwd().openDir(io, top, .{ .iterate = true });
        defer root.close(io);

        var walker = try root.walk(gpa);
        defer walker.deinit();

        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.basename, ".zig")) continue;

            const source = root.readFileAlloc(io, entry.path, gpa, .limited(4 << 20)) catch continue;
            defer gpa.free(source);

            var line_no: usize = 0;
            var lines = std.mem.splitScalar(u8, source, '\n');
            while (lines.next()) |line| {
                line_no += 1;
                if (!escapes(line)) continue;
                found += 1;
                std.debug.print("{s}/{s}:{d}: an early exit inside an initializer written through a pointer; unwrap into a local first\n", .{ top, entry.path, line_no });
            }
        }
    }

    if (found > 0) return error.EarlyExitInInitializer;
}

test "an early exit inside an initializer through a pointer is caught" {
    try std.testing.expect(escapes("    granted.* = .{ .kept = handle orelse return .refused };"));
    try std.testing.expect(escapes("slot.* = .{ .match = .{ .driver = Name.of(x) orelse return null } };"));
    try std.testing.expect(escapes("into.* = Thing{ .a = try read() };"));
    try std.testing.expect(escapes("out.* = .{ .b = parse(s) catch return false };"));
}

test "the same value unwrapped first, or no pointer, is not" {
    try std.testing.expect(!escapes("    const held = handle orelse return false;"));
    try std.testing.expect(!escapes("    granted.* = .{ .kept = held };"));
    try std.testing.expect(!escapes("    var x: T = .{ .a = y orelse return null };"));
    try std.testing.expect(!escapes("    into.* = try read();"));
    try std.testing.expect(!escapes("    p.* = .{ .a = 1 }; // try this orelse return"));
    try std.testing.expect(!escapes("    request.* = .{ .entry = loaded.entry, .country = 1 };"));
}
