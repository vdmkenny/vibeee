//! Offering a disk to the kernel's filesystems.
//!
//! A disk found on this bus is driven from here, and the filesystem that
//! reads it is in the kernel. The kernel takes it as a volume: it posts
//! requests, this rings them through to the device, and the answers go
//! back. The bytes never leave the shared area the kernel handed over, so
//! a transfer is copied once.
//!
//! Nothing polls. The kernel signals a doorbell when it posts, the bus's
//! own event loop waits on that doorbell alongside everything else, and a
//! disk nobody is reading costs nothing.

const abi = @import("lib").volume;
const log = @import("ulib").log;
const out = @import("ulib").out;
const str = @import("ulib").str;
const sys = @import("sys");
const table = @import("ulib").table;
const umass = @import("umass.zig");

/// One offered disk: which volume the kernel calls it, and where its
/// shared area is mapped here.
pub const Offer = struct {
    live: bool = false,
    volume: usize = 0,
    /// The disk this serves, by the address the bus gave it. Followed
    /// rather than fixed: a bus put down and brought back hands out its
    /// addresses afresh, and the same disk can come back with another.
    address: u7 = 0,
    /// Which disk it is, which does not change when the address does.
    where: umass.Place = .{},
    doorbell: u32 = 0,
    /// The handle to the shared area, which holds a reference of its own
    /// besides the mapping's.
    data: u32 = 0,
    area: [*]u8 = undefined,
    area_len: usize = 0,
    /// Where the area is in physical memory, for a controller to be pointed
    /// at a slot.
    area_phys: u32 = 0,
    name: [8]u8 = @splat(0),
    name_len: u8 = 0,

    pub fn nameSlice(self: *const Offer) []const u8 {
        return self.name[0..@min(self.name_len, self.name.len)];
    }
};

var offers: [abi.MAX_VOLUMES]Offer = @splat(.{});

pub fn all() []Offer {
    return &offers;
}

/// Offer a disk. Answering false leaves it driven but unmounted, which is
/// a disk that can still be read by whatever asks this service directly.
pub fn offer(disk: *umass.Disk) bool {
    const slot = table.free(&offers) orelse return false;
    const which = table.indexOf(&offers, slot);

    slot.name_len = nameFor(&slot.name, which);

    var info = abi.Attach{
        .sectors = disk.sectors(),
        .sector_bytes = disk.sectorBytes(),
        .flags = .{ .removable = disk.inquiry.removable },
    };

    const volume = sys.volumeAttach(slot.nameSlice(), &info) catch {
        log.begin("usbd", .warn);
        out.text("the kernel would not take the volume, of ");
        out.decimal(info.sector_bytes);
        out.text("-byte sectors");
        log.end();
        return false;
    };

    const area = sys.shmMap(@intCast(info.data), .{ .writable = true }) orelse {
        sys.volumeDetach(volume);
        sys.close(@intCast(info.data));
        sys.close(@intCast(info.doorbell));
        log.warn("usbd", "the volume's shared area would not map");
        return false;
    };

    slot.* = .{
        .live = true,
        .volume = volume,
        .address = disk.address,
        .where = disk.place(),
        .doorbell = @intCast(info.doorbell),
        .data = @intCast(info.data),
        .area = area,
        .area_len = info.slots * info.slot_bytes,
        .area_phys = info.data_phys,
        .name = slot.name,
        .name_len = slot.name_len,
    };

    say(slot, disk);
    return true;
}

/// Withdraw an offer whose disk has gone. Whatever the kernel was waiting
/// for is failed rather than left to its deadline, and the shared area is
/// given back: the mapping and the handle each hold the memory.
///
/// By the offer rather than by address: after a rebuild a disk still
/// there can hold the address a departed one had, and withdrawing by it
/// would take that disk's volume as well.
pub fn withdraw(slot: *Offer) void {
    if (!slot.live) return;
    sys.volumeDetach(slot.volume);
    sys.shmUnmap(slot.area);
    sys.close(slot.data);
    sys.close(slot.doorbell);
    log.begin("usbd", .key);
    out.text(slot.nameSlice());
    out.text(" is gone");
    log.end();
    slot.* = .{};
}

/// The doorbells to wait on, gathered for the event loop.
pub fn doorbells(into: []u32) usize {
    var count: usize = 0;
    for (&offers) |*slot| {
        if (!slot.live or count >= into.len) continue;
        into[count] = slot.doorbell;
        count += 1;
    }
    return count;
}

/// The offer for a disk that is where this one is, whatever address it
/// has come back with.
pub fn forPlace(where: umass.Place) ?*Offer {
    for (&offers) |*slot| {
        if (slot.live and slot.where.same(where)) return slot;
    }
    return null;
}

/// The same disk, at the address the walk has just given it.
///
/// A volume is the kernel's and does not move: what changes is which
/// address the requests go to, and following it is what lets a disk that
/// never left keep its mount across the bus being rebuilt.
pub fn readdress(slot: *Offer, address: u7) void {
    slot.address = address;
}

/// The offer a woken doorbell belongs to.
pub fn forDoorbell(handle: u32) ?*Offer {
    return table.by(&offers, "doorbell", handle);
}

/// Do everything the kernel has posted on this volume, and answer each.
/// Called because the doorbell rang, and it drains rather than taking one:
/// several readers waking at once should cost one wake, not several.
pub fn serve(slot: *Offer) void {
    const disk = umass.forAddress(slot.address) orelse return refuseQueued(slot);
    // The medium went while requests were queued. Everything waiting is
    // told so, rather than waiting out a deadline for a medium that is not
    // coming back.
    if (!disk.medium) return refuseQueued(slot);

    var request = abi.Request{};
    while (sys.volumeNext(slot.volume, &request)) {
        const answer = carry(slot, disk, request);
        sys.volumeDone(slot.volume, request.tag, answer.status, answer.sectors);
        if (answer.changed) return replace(slot, disk);
    }
}

/// The unit holds another medium than the one this volume describes. The
/// volume goes, taking its mount and everything cached from the old
/// medium with it, and the new medium, if there is one, is offered as a
/// volume of its own (Linux sd_check_events in drivers/scsi/sd.c reports
/// the change, and the block layer drops what it knew).
fn replace(slot: *Offer, disk: *umass.Disk) void {
    // Whatever else was asked was asked of the old medium.
    refuseQueued(slot);
    withdraw(slot);
    // The service offers the new medium once it has been learned.
    umass.refresh(disk);
}

/// Answer everything queued on a volume with no medium.
fn refuseQueued(slot: *Offer) void {
    var request = abi.Request{};
    while (sys.volumeNext(slot.volume, &request)) {
        sys.volumeDone(slot.volume, request.tag, .no_medium, 0);
    }
}

const Answer = struct { status: abi.Status, sectors: u32, changed: bool = false };

fn carry(slot: *Offer, disk: *umass.Disk, request: abi.Request) Answer {
    if (request.op == .flush) {
        umass.flush(disk);
        return .{ .status = .ok, .sectors = 0 };
    }

    const size = disk.sectorBytes();
    const bytes = @as(usize, request.sectors) * size;
    const at = request.offset;
    if (at + bytes > slot.area_len) return .{ .status = .io_error, .sectors = 0 };

    const window = slot.area[at..][0..bytes];
    const window_phys = slot.area_phys + @as(u32, @intCast(at));
    const result = switch (request.op) {
        .read => umass.read(disk, request.lba, window, window_phys),
        .write => umass.write(disk, request.lba, window, window_phys),
        .flush => unreachable,
    };

    result catch |err| return .{
        .status = switch (err) {
            umass.Error.Gone, umass.Error.Changed => .no_medium,
            else => .io_error,
        },
        .sectors = 0,
        .changed = err == umass.Error.Changed,
    };
    return .{ .status = .ok, .sectors = request.sectors };
}

/// What a volume is called: the same shape as every other disk on the
/// machine, so `disk` and `mount` need nothing new to name it.
fn nameFor(into: *[8]u8, which: usize) u8 {
    var text = str.Builder{ .buf = into };
    text.text("usb");
    text.number(which);
    return @intCast(text.done().len);
}

fn say(slot: *const Offer, disk: *const umass.Disk) void {
    log.begin("usbd", .key);
    out.text(slot.nameSlice());
    out.text(": ");
    var buf: [24]u8 = @splat(0);
    var text = str.Builder{ .buf = &buf };
    text.quantity(@intCast(disk.capacity.bytes_() / (1024 * 1024)), "MiB");
    out.text(text.done());
    out.text(", ready to mount");
    log.end();
}
