//! The build's side of the public suffix list: read the vendored list, write
//! each rule's name as a host carries it, and keep the hash of each, one
//! table per kind (`suffix.zig`).
//!
//! Usage: gen-suffixes <public_suffix_list.dat> <out.zig>

const std = @import("std");
const blocklist = @import("blocklist.zig");
const punycode = @import("punycode.zig");
const suffix = @import("suffix.zig");

const LIST_MAX = 4 * 1024 * 1024;
const NAME_MAX = 255;

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) {
        std.debug.print("usage: gen-suffixes <public_suffix_list.dat> <out.zig>\n", .{});
        std.process.exit(2);
    }
    const cwd = std.Io.Dir.cwd();
    const list = try cwd.readFileAlloc(io, args[1], gpa, .limited(LIST_MAX));
    defer gpa.free(list);

    var tables: [3]std.ArrayList(u32) = @splat(.empty);
    defer for (&tables) |*table| table.deinit(gpa);

    var lines = std.mem.splitScalar(u8, list, '\n');
    while (lines.next()) |line| {
        const rule = suffix.ruleOf(line) orelse continue;
        var buf: [NAME_MAX]u8 = undefined;
        const name = try ascii(&buf, rule.name);
        try tables[@backingInt(rule.kind)].append(gpa, suffix.hashOf(name));
    }
    for (&tables) |*table| table.shrinkRetainingCapacity(blocklist.ordered(table.items).len);

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    try w.writeAll(
        \\//! The public suffix list the browser is built with, from
        \\//! third_party/publicsuffix, each rule kept as the hash of its name.
        \\//! Written by `gen_suffixes.zig` at every build.
        \\
    );
    inline for (.{ "names", "wildcards", "exceptions" }, 0..) |label, kind| {
        try w.print("\npub const {s} = [_]u32{{\n", .{label});
        for (tables[kind].items) |hash| try w.print("    0x{x:0>8},\n", .{hash});
        try w.writeAll("};\n");
    }
    try cwd.writeFile(io, .{ .sub_path = args[2], .data = out.written() });
}

/// `name` as a host carries it: each label that is not ASCII in punycode.
fn ascii(into: []u8, name: []const u8) ![]const u8 {
    var at: usize = 0;
    var labels = std.mem.splitScalar(u8, name, '.');
    while (labels.next()) |label| {
        if (at > 0) {
            if (at == into.len) return error.NoSpaceLeft;
            into[at] = '.';
            at += 1;
        }
        const written = try punycode.label(into[at..], label);
        at += written.len;
    }
    return std.ascii.lowerString(into[0..at], into[0..at]);
}
