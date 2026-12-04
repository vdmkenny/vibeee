//! A block device whose driver is a process.
//!
//! The disk on a USB bus is driven from userspace, and the filesystem that
//! reads it lives here. This is the seam between them: a volume registered
//! with the block layer whose reads and writes are handed to a server
//! process and waited on, rather than issued to hardware.
//!
//! The shape is deliberately small. A shared data area carries the bytes,
//! so nothing is copied twice and the server's own DMA can land straight
//! in it. Everything else is a request, taken one at a time through the
//! ordinary syscall path: a queue this shallow does not earn a lock-free
//! ring, and a request that costs two syscalls is a rounding error beside
//! the transfer it describes.
//!
//! The caller blocks, with a deadline. A server that dies mid-request
//! leaves its callers failing rather than waiting: a filesystem told
//! nothing forever is worse than one told the disk is gone.

const std = @import("std");
const abi = @import("lib").volume;
const bcache = @import("bcache.zig");
const block = @import("block.zig");
const event = @import("event.zig");
const hal = @import("hal.zig");
const sched = @import("sched.zig");
const shm = @import("shm.zig");
const vfs = @import("vfs.zig");
const wait = @import("wait.zig");

/// How many volumes one machine plausibly carries: a card reader with a
/// few slots, and something in a socket.
pub const MAX_VOLUMES = abi.MAX_VOLUMES;

/// How many requests may be outstanding on one volume. Deep enough that
/// several readers do not serialise on each other, shallow enough that
/// the data area stays small.
pub const DEPTH = abi.DEPTH;

/// The largest transfer one request carries. A server that cannot manage
/// this much in one go says so when it attaches, and longer reads are
/// split here rather than in whatever asked for them.
pub const SLOT_BYTES = abi.SLOT_BYTES;

pub const Error = error{
    TooMany,
    OutOfMemory,
    BadGeometry,
};

/// The shape both sides agree about lives in `lib.volume`, so a server and
/// this file cannot come to hold different ideas of the same bytes.
pub const Op = abi.Op;
pub const Status = abi.Status;
pub const Flags = abi.Flags;
pub const Request = abi.Request;
pub const Attach = abi.Attach;

fn errorFor(status: Status) block.Error!void {
    return switch (status) {
        .ok => {},
        .timeout => block.Error.Timeout,
        .write_protected => block.Error.NotSupported,
        else => block.Error.IoError,
    };
}

const Slot = struct {
    /// How far along the one request a slot ever holds has got.
    ///
    /// One value rather than four flags. The four had sixteen spellings for
    /// five states, every question about a slot was two or three of them read
    /// together, and freeing one meant remembering to clear three: `offered`
    /// without `busy` and `done` without `taken` were both writable and
    /// neither meant anything.
    pub const State = enum {
        /// Nobody's.
        free,
        /// Spoken for, and not yet something the server may take: the request
        /// in it is still being written.
        claimed,
        /// Written, and the server may have it.
        offered,
        /// The server has it and has not answered.
        taken,
        /// Answered. The caller is woken and frees it on its way out.
        done,
        /// The caller gave up waiting, but the server still has it: a card
        /// reader's own housekeeping can stall for seconds, well past a
        /// caller's patience, and the server does not know its answer will
        /// go nowhere. The slot's memory stays spoken for until that answer
        /// arrives, or nothing stops a request that reuses it from having
        /// its data overwritten mid-transfer by whatever the abandoned one
        /// was still doing.
        abandoned,
    };

    state: State = .free,
    /// Which claim of this slot is current. Bumped on every claim, and
    /// folded into the tag `next` hands out, so an answer that arrives late
    /// for a claim this slot has since moved on from is recognised as
    /// stale rather than mistaken for the one now using it. The same width
    /// as `Tag.generation`, which is the only place it travels to.
    generation: u14 = 0,
    request: Request = .{},
    status: Status = .ok,
    moved: u32 = 0,
    /// Where the caller waits for its own request and no other.
    queue: wait.Queue = .{},
};

/// A slot index and which of its claims this is, packed into the tag the
/// wire protocol already carries: the server treats a tag as an opaque
/// number to hand back, so nothing about its shape is a protocol change.
///
/// Two bits of slot: `DEPTH` is 4, one occupancy of a slot is telling four
/// apart, not addressing them, so the comptime check below is what keeps
/// this honest if `DEPTH` ever grows past what two bits name.
const Tag = packed struct(u16) {
    slot: u2,
    generation: u14 = 0,
};

comptime {
    if (DEPTH > 1 << @bitSizeOf(@FieldType(Tag, "slot"))) {
        @compileError("Tag.slot no longer has enough bits to name every slot DEPTH allows");
    }
}

const Volume = struct {
    live: bool = false,
    /// The server this volume belongs to.
    ///
    /// A volume is one server's to serve: taking its requests, answering them
    /// and tearing it down are all things only that server may do. The `driver`
    /// capability cannot be what separates them, because every driver server
    /// holds it. Without an owner recorded here the network service could
    /// answer a disk's reads with bytes of its own choosing, and the
    /// filesystem above would believe them.
    server: u32 = 0,
    name: [16]u8 = @splat(0),
    name_len: u8 = 0,
    data: ?*shm.Segment = null,
    doorbell: ?*event.Event = null,
    slots: [DEPTH]Slot = @splat(.{}),
    sectors: u64 = 0,
    sector_bytes: u32 = 0,
    flags: Flags = .{},
    /// The device as the block layer holds it, cached, so the partition
    /// scan and everything after it go through one copy of it.
    ///
    /// Optional because a volume exists before it is published: an attach
    /// that fails between the two is torn down, and a device that was never
    /// registered is not one to retire.
    published: ?block.Device = null,
    /// Where waiters queue when every slot is busy. One place rather than
    /// a spin: the depth is small and a burst of readers is normal.
    room: wait.Queue = .{},
    /// Callers inside a transfer. The server tears a volume down, and the
    /// last caller out lets its resources go: what a transfer reads out of
    /// the shared area has to be there until it has been read, and the
    /// index is not given to another volume while anyone is on this one.
    users: u32 = 0,

    fn nameSlice(self: *const Volume) []const u8 {
        return self.name[0..@min(self.name_len, self.name.len)];
    }

    /// The server's data area as bytes this side can read and write.
    /// Contiguous by construction: the segment is allocated for DMA.
    fn area(self: *const Volume) []u8 {
        const seg = self.data orelse return &.{};
        const at: [*]u8 = @ptrFromInt(hal.physToVirt(shm.physBase(seg)));
        return at[0..seg.size];
    }

    fn slotArea(self: *const Volume, index: usize) []u8 {
        const all = self.area();
        const at = index * SLOT_BYTES;
        if (at + SLOT_BYTES > all.len) return &.{};
        return all[at..][0..SLOT_BYTES];
    }
};

var volumes: [MAX_VOLUMES]Volume = @splat(.{});

/// How long a caller waits before deciding the server is not coming back.
/// Generous: a card reader's own housekeeping stalls for seconds, and a
/// filesystem told the disk is gone cannot take it back.
///
/// Written as durations and turned into deadlines at the point of use,
/// because the blocking calls take a time and not an interval.
const READ_PATIENCE_US: u64 = 5_000_000;
const WRITE_PATIENCE_US: u64 = 15_000_000;

// ---------------------------------------------------------------------------
// The server's side
// ---------------------------------------------------------------------------

/// Whether a volume's geometry is one the block layer can carry. Every
/// reader above it, the partition table, the filesystem and the cache,
/// counts in sectors of `block.SECTOR_SIZE`, and a request's block address
/// goes to the server as it is. A disk with larger logical blocks would be
/// read and written at the wrong places, so it is refused rather than
/// served (SBC-3 section 5.16, READ CAPACITY (10)'s logical block length;
/// Linux scales between the two in sd.c, sectors_to_logical).
fn geometryFits(sector_bytes: u32, sectors: u64) bool {
    return sector_bytes == block.SECTOR_SIZE and sectors != 0;
}

/// Register a volume, and hand back what the server needs to serve it.
pub fn attach(server: u32, name: []const u8, info: *Attach) Error!usize {
    if (!geometryFits(info.sector_bytes, info.sectors)) return Error.BadGeometry;

    const index = freeVolume() orelse return Error.TooMany;
    const volume = &volumes[index];

    const data = shm.createDma(DEPTH * SLOT_BYTES) catch return Error.OutOfMemory;
    errdefer shm.release(data);

    const doorbell = event.create() catch return Error.OutOfMemory;
    errdefer event.release(doorbell);

    volume.* = .{
        .live = true,
        .server = server,
        .name_len = @intCast(@min(name.len, volume.name.len)),
        .data = data,
        .doorbell = doorbell,
        .sectors = info.sectors,
        .sector_bytes = info.sector_bytes,
        .flags = info.flags,
    };
    @memcpy(volume.name[0..volume.name_len], name[0..volume.name_len]);

    info.slots = DEPTH;
    info.slot_bytes = SLOT_BYTES;
    // Contiguous by construction, so the first frame places every slot.
    info.data_phys = @intCast(data.frames[0]);
    return index;
}

/// The handles the server holds. Kept apart from `attach` so the syscall
/// layer owns handle installation and this file owns the volume.
/// Tear down every volume a server was still serving.
///
/// A server that exits without detaching would otherwise leave a volume
/// live with nobody able to answer it and nobody entitled to take it down:
/// the mounts above it would sit there failing every read until the machine
/// stopped. Called from the scheduler with the rest of a thread's claims.
/// Whether a thread serves any volume still attached.
pub fn serves(server: u32) bool {
    for (&volumes) |*volume| {
        if (volume.live and volume.server == server) return true;
    }
    return false;
}

pub fn dropVolumes(server: u32) void {
    for (0..volumes.len) |index| {
        if (volumes[index].live and volumes[index].server == server) detach(index, server);
    }
}

/// The slot a server's answer names, if there is an answer to give.
///
/// Separate from `done`, which is otherwise a wake: this is the whole of the
/// judgement, and a tag is a number the server chose like any other.
fn slotToAnswer(volume: *Volume, raw_tag: u16) ?*Slot {
    const tag: Tag = @bitCast(raw_tag);
    if (tag.slot >= volume.slots.len) return null;
    const slot = &volume.slots[tag.slot];
    if (slot.generation != tag.generation) return null;
    if (slot.state != .taken and slot.state != .abandoned) return null;
    return slot;
}

/// The volume at `index`, if it is `server`'s to act on.
///
/// Every entry point below goes through this rather than checking the index
/// alone: a number in range is not an entitlement, and a server naming
/// another server's volume is asking for something that is not its own.
fn ownedBy(index: usize, server: u32) ?*Volume {
    if (index >= volumes.len) return null;
    const volume = &volumes[index];
    if (!volume.live or volume.server != server) return null;
    return volume;
}

/// The two halves of a volume: the memory the requests travel in, and the
/// event that says there is one.
pub const Parts = struct { data: *shm.Segment, doorbell: *event.Event };

pub fn parts(index: usize, server: u32) ?Parts {
    const volume = ownedBy(index, server) orelse return null;
    return .{ .data = volume.data.?, .doorbell = volume.doorbell.? };
}

/// Publish the volume to the block layer, once the server has its
/// handles. Separate from `attach` so a server that fails halfway leaves
/// nothing mountable behind.
///
/// Reading the partition table has to wait: the server is still inside
/// the call that got here, so the first read would be one it cannot
/// answer. A thread of its own does it, and blocks the way any other
/// reader would until the server reaches its loop.
pub fn publish(index: usize, server: u32) void {
    const volume = ownedBy(index, server) orelse return;

    const raw = block.Device{
        .name = volume.nameSlice(),
        .ctx = volume,
        .ops = &OPS,
        .sectors = volume.sectors,
        .read_only = volume.flags.read_only,
        .is_volatile = false,
    };

    // Cached, for the same reason the internal disk is: a filesystem
    // reads its own metadata over and over, and every miss here is a
    // round trip through another process.
    volume.published = bcache.wrap(raw) orelse raw;
    block.register(volume.published.?);

    // The scan is on the volume until it ends, so the index is not given
    // to another volume while the scan still names it.
    enter(volume) catch return;
    // The scan reads the partition table and then mounts what it found,
    // so it needs the stack a process making the same calls has.
    _ = sched.spawn("volume-scan", .normal, survey, index, sched.FILESYSTEM_STACK_BYTES) catch {
        // Without the scan the volume is still there and still readable,
        // it just has no partitions listed. A medium with a filesystem
        // written straight onto it is unaffected.
        block.markWholeDiskUsable(&volume.published.?);
        leave(volume);
    };
}

/// Read the partition table, now that the server can answer.
fn survey(index: usize) callconv(.c) void {
    const volume = &volumes[index];
    defer sched.exit();
    defer leave(volume);
    // Detached before this thread first ran: nothing to scan.
    if (volume.live) if (volume.published) |dev| {
        // A medium with no partition table is a filesystem in its own
        // right, which is how most sticks and cards arrive.
        const found = block.scanPartitions(&dev);

        // `scanPartitions` reads the medium, which for this volume means
        // asking the server and waiting for its answer: this thread was off
        // the CPU for that, and the server is free to have detached the
        // volume in the meantime. `volume.published` is what detach clears,
        // so it, not the snapshot taken above, is what says whether what
        // follows still has anywhere to go.
        if (volume.published == null) return;

        if (found == 0) block.markWholeDiskUsable(&dev);

        // Then put it where media go. A disk plugged in should arrive in
        // the same place as one that was there at boot.
        for (block.list(), 0..) |*d, i| {
            if (d.ctx != dev.ctx or !block.isMountCandidate(i)) continue;
            vfs.mountMedia(d);
        }
    };
}

/// Take the next request, if there is one. The server waits on the
/// doorbell rather than asking repeatedly.
pub fn next(index: usize, server: u32) ?Request {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    // Inside the quiet, not before it: a volume checked and then acted on is
    // a volume that can be detached in between.
    const volume = ownedBy(index, server) orelse return null;

    for (&volume.slots, 0..) |*slot, i| {
        if (slot.state != .offered) continue;
        slot.state = .taken;
        var taken = slot.request;
        taken.tag = @bitCast(Tag{ .slot = @intCast(i), .generation = slot.generation });
        return taken;
    }
    return null;
}

/// Answer one request, and wake whoever is waiting for it.
pub fn done(index: usize, server: u32, tag: u16, status: Status, moved: u32) void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    const volume = ownedBy(index, server) orelse return;
    const slot = slotToAnswer(volume, tag) orelse return;

    if (slot.state == .abandoned) {
        // Whoever asked has long since stopped waiting; only the slot's
        // memory was still spoken for, and now it is not.
        slot.state = .free;
        _ = volume.room.wakeOne();
        return;
    }

    slot.status = status;
    slot.moved = moved;
    slot.state = .done;
    _ = slot.queue.wakeOne();
}

/// The server is going away. Every waiter is told so rather than left
/// waiting out its deadline.
pub fn detach(index: usize, server: u32) void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    const volume = ownedBy(index, server) orelse return;

    for (&volume.slots) |*slot| {
        if (slot.state == .free or slot.state == .done) continue;
        slot.status = .no_medium;
        slot.state = .done;
        _ = slot.queue.wakeOne();
    }
    volume.live = false;
    _ = volume.room.wakeAll();

    // The mounts go before the rows do: a mount pointing at a device that
    // answers nothing is worse than no mount at all. A volume torn down
    // before it was published has neither.
    if (volume.published) |device| {
        _ = vfs.abandon(device.ctx);
        block.retire(device.ctx);
        bcache.release(device.ctx);
        volume.published = null;
    }

    // Let go now if nobody is on the volume; otherwise the last caller
    // out does, once it has read what it came for.
    if (volume.users == 0) letGo(volume);
}

// ---------------------------------------------------------------------------
// The filesystem's side
// ---------------------------------------------------------------------------

const OPS = block.Ops{ .read = readBlocks, .write = writeBlocks, .flush = flushVolume };

fn readBlocks(ctx: *anyopaque, lba: u64, buf: []u8) block.Error!void {
    const volume: *Volume = @ptrCast(@alignCast(ctx));
    try each(volume, lba, buf.len, .read, buf, &.{});
}

fn writeBlocks(ctx: *anyopaque, lba: u64, buf: []const u8) block.Error!void {
    const volume: *Volume = @ptrCast(@alignCast(ctx));
    if (volume.flags.read_only) return block.Error.NotSupported;
    try each(volume, lba, buf.len, .write, &.{}, buf);
}

fn flushVolume(ctx: *anyopaque) block.Error!void {
    const volume: *Volume = @ptrCast(@alignCast(ctx));
    try enter(volume);
    defer leave(volume);
    const slot_index = try claim(volume);
    defer freeSlot(volume, slot_index);
    volume.slots[slot_index].request = .{ .op = .flush, .offset = @intCast(slot_index * SLOT_BYTES) };
    try run(volume, slot_index, WRITE_PATIENCE_US);
}

/// Split a transfer into what one slot carries, and do each piece. The
/// pieces are sequential: a filesystem read is one caller's, and running
/// its halves at once would need its buffer split too.
fn each(
    volume: *Volume,
    lba: u64,
    bytes: usize,
    op: Op,
    into: []u8,
    from: []const u8,
) block.Error!void {
    const sector = volume.sector_bytes;
    if (sector == 0 or bytes % sector != 0) return block.Error.NotSupported;

    try enter(volume);
    defer leave(volume);

    const per_slot = SLOT_BYTES / sector;
    var at: usize = 0;
    var where = lba;

    while (at < bytes) {
        const sectors = @min((bytes - at) / sector, per_slot);
        const chunk = sectors * sector;

        const slot_index = try claim(volume);
        defer freeSlot(volume, slot_index);

        const area = volume.slotArea(slot_index);
        if (area.len < chunk) return block.Error.IoError;

        if (op == .write) @memcpy(area[0..chunk], from[at..][0..chunk]);
        volume.slots[slot_index].request = .{
            .op = op,
            .sectors = @intCast(sectors),
            .lba = where,
            .offset = @intCast(slot_index * SLOT_BYTES),
        };

        try run(volume, slot_index, if (op == .write) WRITE_PATIENCE_US else READ_PATIENCE_US);
        if (op == .read) @memcpy(into[at..][0..chunk], area[0..chunk]);

        at += chunk;
        where += sectors;
    }
}

/// Take a slot, waiting for one if every slot is busy.
fn claim(volume: *Volume) block.Error!usize {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    while (volume.live) {
        for (&volume.slots, 0..) |*slot, i| {
            if (slot.state != .free) continue;
            slot.* = .{
                .state = .claimed,
                .queue = slot.queue,
                // A fresh claim, whatever the last one was tagged: it is
                // this generation the server's answer must now name.
                .generation = slot.generation +% 1,
            };
            return i;
        }
        _ = wait.blockOn(&.{&volume.room}, sched.deadlineIn(READ_PATIENCE_US)) catch
            return block.Error.Timeout;
    }
    return block.Error.IoError;
}

/// Give a slot back. One a caller stopped waiting on before the server
/// answered is not free to hand out again: the server still has it, and
/// its answer, whenever it comes, must find `abandoned` waiting rather than
/// somebody else's request half a transfer along.
fn freeSlot(volume: *Volume, index: usize) void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    const slot = &volume.slots[index];
    if (slot.state == .taken) {
        slot.state = .abandoned;
        return;
    }
    slot.state = .free;
    _ = volume.room.wakeOne();
}

/// Ring the doorbell and wait for this slot's answer.
fn run(volume: *Volume, index: usize, patience_us: u64) block.Error!void {
    const doorbell = volume.doorbell orelse return block.Error.IoError;
    const deadline = sched.deadlineIn(patience_us);

    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    // The request is only offered once it is written, and the doorbell only
    // rings once it is offered: a slot claimed but not yet filled must never
    // be something the server can take.
    const slot = &volume.slots[index];
    slot.state = .offered;
    doorbell.signal();
    while (slot.state != .done) {
        if (!volume.live) return block.Error.IoError;
        _ = wait.blockOn(&.{&slot.queue}, deadline) catch return block.Error.Timeout;
    }
    return errorFor(slot.status);
}

/// Come onto a volume for a transfer, or be told it has gone.
fn enter(volume: *Volume) block.Error!void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);
    if (!volume.live) return block.Error.IoError;
    volume.users += 1;
}

/// Leave a volume. The last one off a volume its server has torn down is
/// who lets its resources go.
fn leave(volume: *Volume) void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);
    volume.users -= 1;
    if (!volume.live and volume.users == 0) letGo(volume);
}

/// Give back what a volume held, once nobody is on it. Interrupts are off.
fn letGo(volume: *Volume) void {
    if (volume.doorbell) |bell| event.release(bell);
    if (volume.data) |seg| shm.release(seg);
    volume.doorbell = null;
    volume.data = null;
}

/// An index for a new volume: one nothing is on. A dead volume with a
/// caller still reading out of it keeps its index until the caller leaves.
fn freeVolume() ?usize {
    for (&volumes, 0..) |*volume, i| {
        if (!volume.live and volume.users == 0) return i;
    }
    return null;
}

comptime {
    if (SLOT_BYTES % block.SECTOR_SIZE != 0) @compileError("a slot holds whole sectors");
}

test "only volumes counted in the block layer's sectors are taken" {
    try std.testing.expect(geometryFits(512, 1));
    try std.testing.expect(!geometryFits(512, 0));
    try std.testing.expect(!geometryFits(0, 100));
    try std.testing.expect(!geometryFits(2048, 100));
    try std.testing.expect(!geometryFits(4096, 100));
    try std.testing.expect(!geometryFits(256, 100));
}

test "a status becomes the block error a filesystem can act on" {
    try errorFor(.ok);
    try std.testing.expectError(block.Error.Timeout, errorFor(.timeout));
    try std.testing.expectError(block.Error.NotSupported, errorFor(.write_protected));
    try std.testing.expectError(block.Error.IoError, errorFor(.no_medium));
    try std.testing.expectError(block.Error.IoError, errorFor(.aborted));
}
