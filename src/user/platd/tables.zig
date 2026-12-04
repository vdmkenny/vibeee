//! The firmware's tables, byte for byte, for reading somewhere else.
//!
//! A table is handed over in a shared segment of its own length rather than
//! through the channel, whose payload holds a header and little more. The
//! DSDT alone runs to tens of kilobytes. What a machine's firmware says,
//! and what a vendor file may rely on, is settled by disassembling these.

const firmware = @import("lib").firmware;
const proto = @import("proto").platform;
const sys = @import("sys");
const uacpi = @import("uacpi.zig");

/// Copy the `index`th table into a new segment. `segment` receives the
/// handle, which the caller sends and then closes.
pub fn give(index: u8, into: *proto.Table, segment: *?u32) proto.Status {
    if (index >= uacpi.uacpi_table_count()) return .end;

    var table: uacpi.Table = undefined;
    if (uacpi.uacpi_table_get_by_index(index, &table) != .ok) return .refused;
    defer _ = uacpi.uacpi_table_unref(&table);

    const header = table.header;
    const length = header.length;
    if (length < @sizeOf(firmware.AcpiHeader)) return .refused;

    const handle = sys.shmCreate(length) catch return .refused;
    const base = sys.shmMap(handle, .{ .writable = true }) orelse {
        sys.close(handle);
        return .refused;
    };
    defer sys.shmUnmap(base);

    const bytes: [*]const u8 = @ptrCast(header);
    @memcpy(base[0..length], bytes[0..length]);

    into.* = .{
        .signature = header.signature,
        .length = length,
        .oem_table_id = header.oem_table_id,
        .oem_revision = header.oem_revision,
    };
    segment.* = handle;
    return .ok;
}
