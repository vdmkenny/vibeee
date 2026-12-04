//! What the firmware tables on this machine agree on.
//!
//! ACPI, SMBIOS and the pointer a bootloader hands over are separate standards
//! written by separate committees, and they say the same thing about whether a
//! table is intact: its bytes add up, in eight bits, to zero. Three places
//! here ask that question, and one of them is scanning memory for a table that
//! may not be there at all, where the sum is the only thing telling a real
//! table from a run of bytes that happens to start with the right letters.

const std = @import("std");

/// The header every ACPI system description table opens with (ACPI 6.5
/// section 5.2.6). A table sits wherever the firmware put it, so the wider
/// fields are read unaligned.
pub const AcpiHeader = extern struct {
    signature: [4]u8,
    length: u32 align(1),
    revision: u8,
    checksum: u8,
    oem_id: [6]u8,
    oem_table_id: [8]u8,
    oem_revision: u32 align(1),
    creator_id: u32 align(1),
    creator_revision: u32 align(1),
};

comptime {
    if (@sizeOf(AcpiHeader) != 36) @compileError("the ACPI table header is 36 bytes");
}

/// The ACPI 1.0 Root System Description Pointer (ACPI 6.5 section 5.2.5.3):
/// the first 20 bytes, which is all a version 1 pointer has and all its
/// checksum covers.
pub const Rsdp = extern struct {
    signature: [8]u8,
    checksum: u8,
    oem_id: [6]u8,
    revision: u8,
    rsdt_address: u32 align(1),

    pub const SIGNATURE = "RSD PTR ";
    /// Found on a 16-byte boundary, in the EBDA's first kilobyte or the
    /// BIOS area at 0xE0000 (section 5.2.5.1).
    pub fn lengthAt(_: []const u8) ?usize {
        return @sizeOf(Rsdp);
    }
};

comptime {
    if (@sizeOf(Rsdp) != 20) @compileError("the ACPI 1.0 RSDP is 20 bytes");
}

/// The first place at or past `from` in `region` where a table that starts
/// with `anchor` sits on a 16-byte boundary and adds up. How the RSDP and
/// the SMBIOS entry point are both found in the BIOS area. `lengthAt` says
/// how long the table at a candidate claims to be, or null to pass over it.
/// The answer is an offset into `region`.
pub fn scan(region: []const u8, from: usize, anchor: []const u8, comptime lengthAt: fn ([]const u8) ?usize) ?usize {
    var at = std.mem.alignForward(usize, from, 16);
    while (at + anchor.len <= region.len) : (at += 16) {
        const candidate = region[at..];
        if (!std.mem.startsWith(u8, candidate, anchor)) continue;
        const length = lengthAt(candidate) orelse continue;
        if (length > candidate.len) continue;
        if (checksumOk(candidate[0..length])) return at;
    }
    return null;
}

/// Whether these bytes carry a firmware table's own checksum: their eight-bit
/// sum is zero, one of the bytes being the checksum that makes it so.
pub fn checksumOk(bytes: []const u8) bool {
    var sum: u8 = 0;
    for (bytes) |b| sum +%= b;
    return sum == 0;
}

test "a table sums to zero, and one byte out of place does not" {
    // A header and the byte chosen to make the rest add up.
    var table = [_]u8{ 'R', 'S', 'D', 'T', 0x24, 0x00, 0x00, 0x00, 0x00 };
    var sum: u8 = 0;
    for (table[0 .. table.len - 1]) |b| sum +%= b;
    table[table.len - 1] = 0 -% sum;

    try std.testing.expect(checksumOk(&table));

    table[2] +%= 1;
    try std.testing.expect(!checksumOk(&table));
}

test "nothing at all sums to zero, which is what an empty read looks like" {
    // The caller's business, not this function's: a zero-length slice has a
    // zero sum, so a caller must know how long the table claims to be before
    // it asks.
    try std.testing.expect(checksumOk(&.{}));
}

fn withChecksum(bytes: []u8, at: usize) void {
    bytes[at] = 0;
    var sum: u8 = 0;
    for (bytes) |b| sum +%= b;
    bytes[at] = 0 -% sum;
}

test "the scan finds an anchored table on a paragraph and only one that adds up" {
    var region: [96]u8 = @splat(0);
    // A signature off the boundary, one that does not add up, then the real one.
    @memcpy(region[3..][0..8], Rsdp.SIGNATURE);
    @memcpy(region[16..][0..8], Rsdp.SIGNATURE);
    region[16 + 8] = 1;
    region[16 + 9] = 1;
    @memcpy(region[48..][0..8], Rsdp.SIGNATURE);
    withChecksum(region[48..][0..20], 8);

    try std.testing.expectEqual(@as(?usize, 48), scan(&region, 0, Rsdp.SIGNATURE, Rsdp.lengthAt));
    try std.testing.expectEqual(@as(?usize, null), scan(&region, 49, Rsdp.SIGNATURE, Rsdp.lengthAt));
}

test "a table that claims to run past the region is passed over" {
    var region: [32]u8 = @splat(0);
    @memcpy(region[16..][0..8], Rsdp.SIGNATURE);
    try std.testing.expectEqual(@as(?usize, null), scan(&region, 0, Rsdp.SIGNATURE, Rsdp.lengthAt));
}
