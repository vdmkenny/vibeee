//! The fixed places in a master boot record, and in every boot sector that
//! carries its signature.
//!
//! The IBM PC layout, as Linux's block/partitions/msdos.c reads it: a
//! four-byte disk signature at 0x1B8, four sixteen-byte partition entries
//! from 0x1BE, and 0x55 0xAA in the sector's last two bytes. A FAT boot
//! sector ends with the same two bytes.

const std = @import("std");

pub const SECTOR = 512;
pub const DISK_SIGNATURE_AT = 0x1B8;
pub const TABLE_AT = 0x1BE;
pub const ENTRY_BYTES = 16;
pub const ENTRIES = 4;
pub const SIGNATURE: u16 = 0xAA55;
pub const SIGNATURE_AT = 510;

/// Whether the sector ends with the boot signature.
pub fn signed(sector: *const [SECTOR]u8) bool {
    return std.mem.readInt(u16, sector[SIGNATURE_AT..][0..2], .little) == SIGNATURE;
}

/// End the sector with the boot signature.
pub fn sign(sector: *[SECTOR]u8) void {
    std.mem.writeInt(u16, sector[SIGNATURE_AT..][0..2], SIGNATURE, .little);
}

/// The disk signature an operating system writes to tell disks apart.
pub fn diskSignature(sector: *const [SECTOR]u8) u32 {
    return std.mem.readInt(u32, sector[DISK_SIGNATURE_AT..][0..4], .little);
}

/// The `index`th partition entry's bytes.
pub fn entry(sector: *const [SECTOR]u8, index: usize) *const [ENTRY_BYTES]u8 {
    return sector[TABLE_AT + index * ENTRY_BYTES ..][0..ENTRY_BYTES];
}

comptime {
    if (TABLE_AT + ENTRIES * ENTRY_BYTES != SIGNATURE_AT) @compileError("the table ends where the signature starts");
}

test "a signed sector ends 0x55 0xAA" {
    var sector: [SECTOR]u8 = @splat(0);
    try std.testing.expect(!signed(&sector));
    sign(&sector);
    try std.testing.expectEqual(@as(u8, 0x55), sector[510]);
    try std.testing.expectEqual(@as(u8, 0xAA), sector[511]);
    try std.testing.expect(signed(&sector));
}

test "the entries and the disk signature sit where the PC put them" {
    var sector: [SECTOR]u8 = @splat(0);
    sector[0x1B8] = 0x78;
    sector[0x1BB] = 0x12;
    sector[0x1EE] = 0xAB;
    try std.testing.expectEqual(@as(u32, 0x1200_0078), diskSignature(&sector));
    try std.testing.expectEqual(@as(u8, 0xAB), entry(&sector, 3)[0]);
}
