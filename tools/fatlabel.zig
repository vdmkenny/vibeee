//! Writes a FAT volume's label: the eleven bytes in the boot sector and a
//! volume-ID entry at the start of the root directory.
//!
//! A host tool because the label is the one thing mtools gets wrong: the
//! mformat and mlabel builds in use put a long-name record in front of the
//! label entry, which fsck_msdos and dosfsck report as an invalid long name
//! and offer to remove. A label is eleven bytes in the 8.3 field with the
//! volume-ID attribute and nothing before it (Microsoft FAT specification
//! 1.03, "BS_VolLab" and "DIR_Attr", ATTR_VOLUME_ID).
//!
//! Run on a freshly formatted volume, before anything is copied in: the
//! label takes the root directory's first entry, and a root that already
//! holds something is refused rather than rearranged.
//!
//!   fatlabel IMAGE BYTE_OFFSET LABEL

const std = @import("std");

const SECTOR = 512;
const ENTRY = 32;

/// The fields of a boot sector this tool reads, up to the end of the FAT32
/// parameter block.
const Bpb = extern struct {
    jump: [3]u8,
    oem: [8]u8,
    bytes_per_sector: u16 align(1),
    sectors_per_cluster: u8,
    reserved_sectors: u16 align(1),
    fat_count: u8,
    root_entries: u16 align(1),
    total_sectors_16: u16 align(1),
    media: u8,
    sectors_per_fat_16: u16 align(1),
    sectors_per_track: u16 align(1),
    heads: u16 align(1),
    hidden_sectors: u32 align(1),
    total_sectors_32: u32 align(1),
};

/// What follows the common block on FAT12 and FAT16.
const Tail16 = extern struct {
    common: Bpb,
    drive: u8,
    reserved: u8,
    boot_signature: u8,
    volume_id: u32 align(1),
    label: [11]u8,
};

/// What follows it on FAT32.
const Tail32 = extern struct {
    common: Bpb,
    sectors_per_fat_32: u32 align(1),
    ext_flags: u16 align(1),
    version: u16 align(1),
    root_cluster: u32 align(1),
    fs_info: u16 align(1),
    backup_boot: u16 align(1),
    reserved: [12]u8,
    drive: u8,
    reserved_1: u8,
    boot_signature: u8,
    volume_id: u32 align(1),
    label: [11]u8,
};

/// BS_BootSig: the three fields after it, the label among them, are there.
const EXTENDED_SIGNATURE = 0x29;

const Attributes = packed struct(u8) {
    read_only: bool = false,
    hidden: bool = false,
    system: bool = false,
    volume_id: bool = false,
    directory: bool = false,
    archive: bool = false,
    _6: u2 = 0,
};

const DirEntry = extern struct {
    name: [11]u8,
    attr: Attributes,
    rest: [20]u8 = @splat(0),
};

comptime {
    if (@offsetOf(Tail16, "label") != 43 or @offsetOf(Tail32, "label") != 71) {
        @compileError("the label is where the specification puts it");
    }
    if (@sizeOf(DirEntry) != ENTRY) @compileError("a directory entry is 32 bytes");
}

/// The label as the field holds it: upper case, padded with spaces, and
/// only characters a short name may carry.
fn field(label: []const u8) ?[11]u8 {
    if (label.len == 0 or label.len > 11) return null;
    var out: [11]u8 = @splat(' ');
    for (label, 0..) |c, i| {
        const upper = std.ascii.toUpper(c);
        const allowed = std.ascii.isAlphanumeric(upper) or upper == ' ' or upper == '_' or upper == '-';
        if (!allowed) return null;
        out[i] = upper;
    }
    return out;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 4) return fail("usage: fatlabel IMAGE BYTE_OFFSET LABEL", .{});

    const offset = std.fmt.parseInt(u64, args[2], 10) catch return fail("not an offset: {s}", .{args[2]});
    const label = field(args[3]) orelse return fail("not a label: {s}", .{args[3]});

    const io = init.io;
    const file = std.Io.Dir.cwd().openFile(io, args[1], .{ .mode = .read_write }) catch |err|
        return fail("cannot open {s}: {s}", .{ args[1], @errorName(err) });
    defer file.close(io);

    var boot: [SECTOR]u8 = undefined;
    try readAt(io, file, offset, &boot);
    const common: *align(1) const Bpb = @ptrCast(&boot);
    if (common.bytes_per_sector != SECTOR) return fail("not a FAT volume of 512-byte sectors", .{});

    // FAT32 is told apart by its two relocated fields, as the kernel does.
    const wide = common.sectors_per_fat_16 == 0 and common.root_entries == 0;
    const root_sector: u64 = if (wide) blk: {
        const tail: *align(1) Tail32 = @ptrCast(&boot);
        if (tail.boot_signature != EXTENDED_SIGNATURE) return fail("the boot sector has no label field", .{});
        tail.label = label;
        const data = @as(u64, common.reserved_sectors) + @as(u64, common.fat_count) * tail.sectors_per_fat_32;
        break :blk data + @as(u64, tail.root_cluster - 2) * common.sectors_per_cluster;
    } else blk: {
        const tail: *align(1) Tail16 = @ptrCast(&boot);
        if (tail.boot_signature != EXTENDED_SIGNATURE) return fail("the boot sector has no label field", .{});
        tail.label = label;
        break :blk @as(u64, common.reserved_sectors) + @as(u64, common.fat_count) * common.sectors_per_fat_16;
    };

    var root: [SECTOR]u8 = undefined;
    const root_at = offset + root_sector * SECTOR;
    try readAt(io, file, root_at, &root);
    if (root[0] != 0) return fail("the root directory is not empty; label a volume before filling it", .{});
    const entry: *align(1) DirEntry = @ptrCast(root[0..ENTRY]);
    entry.* = .{ .name = label, .attr = .{ .volume_id = true } };

    try writeAt(io, file, offset, &boot);
    try writeAt(io, file, root_at, &root);
}

fn readAt(io: std.Io, file: std.Io.File, at: u64, into: []u8) !void {
    const got = file.readPositionalAll(io, into, at) catch |err| return fail("cannot read: {s}", .{@errorName(err)});
    if (got != into.len) return fail("the image ends before the volume does", .{});
}

fn writeAt(io: std.Io, file: std.Io.File, at: u64, from: []const u8) !void {
    file.writePositionalAll(io, from, at) catch |err| return fail("cannot write: {s}", .{@errorName(err)});
}

fn fail(comptime format: []const u8, args: anytype) error{Failed} {
    std.debug.print("fatlabel: " ++ format ++ "\n", args);
    return error.Failed;
}

test "a label is held upper case and padded, and a name a short entry cannot carry is refused" {
    try std.testing.expectEqualStrings("VIBEEEHOME ", &field("vibeeehome").?);
    try std.testing.expectEqualStrings("A          ", &field("A").?);
    try std.testing.expectEqual(@as(?[11]u8, null), field(""));
    try std.testing.expectEqual(@as(?[11]u8, null), field("TWELVE CHARS"));
    try std.testing.expectEqual(@as(?[11]u8, null), field("A.B"));
}
