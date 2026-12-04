//! The mass storage class driver: a disk behind two bulk pipes.
//!
//! Everything about the protocol itself, the wrappers and the commands
//! and what their answers mean, is in `lib.scsi` where it can be tested.
//! What is here is the conversation: write a wrapper, move the data, read
//! the status back, and recover an endpoint that stalled instead of
//! answering.
//!
//! Only the transparent-SCSI, bulk-only variant is driven, which is every
//! stick and card reader worth the name. A device claiming a different
//! transport is left listed and undriven rather than guessed at.

const class = @import("class.zig");
const std = @import("std");
const hc = @import("hc.zig");
const log = @import("ulib").log;
const out = @import("ulib").out;
const scsi = @import("lib").scsi;
const str = @import("ulib").str;
const sys = @import("sys");
const table = @import("ulib").table;
const usb = @import("lib").usb;

pub const name = "umass";

/// Every high speed device's control endpoint takes sixty-four byte
/// packets, and the requests sent here carry no data anyway.
const PACKET_ZERO: u16 = 64;

/// The class this driver is for, which is also what its manifest says.
pub const CLASS = usb.Class.mass_storage;
pub const SUBCLASS: u8 = 0x06;
pub const PROTOCOL: u8 = 0x50;

/// Class control requests, which the specification numbers rather than
/// naming.
const RESET: u8 = 0xFF;
const GET_MAX_UNIT: u8 = 0xFE;

/// How many disks one machine of this class plausibly carries: a card
/// reader with four slots, and something in a socket.
pub const MAX_DISKS = 4;

/// Where a disk sits and how big it is, which is what says it is the same
/// disk after the bus has been put down and brought back.
///
/// The address is deliberately not part of it. An address is handed out by
/// the walk, in the order the walk finds things, so a disk that came back
/// after one in front of it was taken away comes back with a different
/// one. Where it is plugged in does not move, and a disk of another size
/// in the same socket is a different disk whatever else is true of it.
pub const Place = struct {
    controller: u8 = 0,
    hub: u7 = 0,
    port: u8 = 0,
    interface: u8 = 0,
    unit: u8 = 0,
    blocks: u64 = 0,

    pub fn same(self: Place, other: Place) bool {
        return self.controller == other.controller and self.hub == other.hub and
            self.port == other.port and self.interface == other.interface and
            self.unit == other.unit and self.blocks == other.blocks;
    }
};

pub const Disk = struct {
    live: bool = false,
    address: u7 = 0,
    controller: u8 = 0,
    /// Which hub carries it, zero for a root port. Part of where it sits,
    /// so two hubs' first ports are told apart.
    hub: u7 = 0,
    port: u8 = 0,
    interface: u8 = 0,
    unit: u8 = 0,
    reading: usb.Pipe = .{},
    writing: usb.Pipe = .{},
    ops: hc.HcOps = undefined,
    capacity: scsi.Capacity = .{},
    inquiry: scsi.Inquiry = .{},
    /// A number that walks, so a status wrapper can be matched to the
    /// command it answers.
    tag: u32 = 1,
    /// What the device last complained about, kept for the listing.
    sense: scsi.SenseData = .{},
    /// Whether the unit holds a medium that answered. A card reader with
    /// no card in it is a live disk without one: it is kept, and looked
    /// at on a timer until a card goes in.
    medium: bool = false,
    /// Whether the residues in its status wrappers are believed. A device
    /// that claims a residue on a transfer it plainly completed loses it.
    trusts_residue: bool = true,

    /// Where this disk sits and how big it is.
    pub fn place(self: *const Disk) Place {
        return .{
            .controller = self.controller,
            .hub = self.hub,
            .port = self.port,
            .interface = self.interface,
            .unit = self.unit,
            .blocks = self.capacity.blocks,
        };
    }

    /// The device's control endpoint, which the class's own requests and
    /// every halt cleared here go to.
    pub fn zero(self: *const Disk) usb.Pipe {
        return .{
            .address = self.address,
            .speed = self.reading.speed,
            .max_packet = PACKET_ZERO,
            .route = self.reading.route,
        };
    }

    pub fn sectors(self: *const Disk) u64 {
        return self.capacity.blocks;
    }

    pub fn sectorBytes(self: *const Disk) u32 {
        return self.capacity.block_bytes;
    }
};

var disks: [MAX_DISKS]Disk = @splat(.{});

pub fn all() []const Disk {
    return &disks;
}

pub fn at(index: usize) ?*Disk {
    if (index >= disks.len or !disks[index].live) return null;
    return &disks[index];
}

/// The disk on a given device address, which is how the bus finds the one
/// that was unplugged.
pub fn forAddress(address: u7) ?*Disk {
    return table.by(&disks, "address", address);
}

pub const ops = class.ClassOps{ .attach = attach, .detach = detach };
pub const driver = class.ClassDriver{ .name = name, .ops = ops };

// ---------------------------------------------------------------------------
// Coming and going
// ---------------------------------------------------------------------------

fn attach(target: class.Target) bool {
    const view = usb.interfaceFor(target.configuration, CLASS, SUBCLASS, PROTOCOL) orelse {
        log.warn(name, "the device carries no bulk-only transparent interface");
        return false;
    };
    const reading = view.find(.bulk, .in) orelse return complain("no pipe to read from");
    const writing = view.find(.bulk, .out) orelse return complain("no pipe to write to");

    const slot = table.free(&disks) orelse return complain("no room for another disk");
    slot.* = .{
        .live = true,
        .address = target.address,
        .controller = target.controller,
        .hub = target.route.hub,
        .port = target.port,
        .interface = view.interface.number,
        .reading = target.pipe(reading),
        .writing = target.pipe(writing),
        .ops = target.ops,
    };

    // Asked because some readers expect the question before their first
    // command. The answer is the highest unit number, not a unit to drive
    // (BOT 1.0 3.2): units run from zero to it, and a reader with several
    // slots answers with the last. Unit zero is the one driven; a stick
    // that will not say has only that one, and answers by stalling.
    var units: [1]u8 = .{0};
    _ = target.control(usb.Setup.classRequest(.in, GET_MAX_UNIT, 0, slot.interface, 1), &units) catch 0;
    slot.unit = 0;

    ready(slot) catch |err| switch (err) {
        error.Empty => {
            log.note(name, "no medium in the unit; watching for one");
            return true;
        },
        error.Failed => {
            slot.* = .{};
            return false;
        },
    };

    say(slot);
    return true;
}

fn detach(address: u7) void {
    const disk = forAddress(address) orelse return;
    disk.* = .{};
}

fn complain(what: []const u8) bool {
    log.warn(name, what);
    return false;
}

const Unready = error{
    /// The unit answers and holds no medium: a card reader with no card.
    /// Said nothing about, because the timed look asks it again and again.
    Empty,
    /// The unit will not come ready, or will not say how big it is.
    /// Logged here.
    Failed,
};

/// Wake the unit and learn how big it is, and whether it holds a medium.
/// A stick answers at once; a spinning disk answers `not ready` for a
/// while first, so the question is asked again while it starts.
fn ready(disk: *Disk) Unready!void {
    disk.medium = false;
    var attempts: u8 = 0;
    while (attempts < 10) : (attempts += 1) {
        if (command(disk, scsi.testUnitReady(), .out, &.{}, null)) |done| {
            if (done.verdict == .passed) break;
            const why = sense(disk);
            if (why.mediumGone()) return error.Empty;
            if (!why.starting() and attempts >= 2) return fail("the unit will not come ready");
        } else |_| {
            if (attempts >= 2) return fail("the unit does not answer");
        }
        sys.sleepMicros(100_000);
    } else return fail("the unit will not come ready");

    var told: [scsi.Inquiry.BYTES]u8 = @splat(0);
    if (command(disk, scsi.inquiry(told.len), .in, &told, null)) |done| {
        if (done.verdict == .passed) {
            if (scsi.Inquiry.parse(told[0..done.carried])) |answer| disk.inquiry = answer;
        }
    } else |_| {}

    var size: [scsi.Capacity.BYTES]u8 = @splat(0);
    const done = command(disk, scsi.readCapacity(), .in, &size, null) catch
        return fail("the unit will not say how big it is");
    if (done.verdict != .passed) {
        _ = sense(disk);
        return fail("the unit refused to say how big it is");
    }
    disk.capacity = scsi.Capacity.parse(size[0..done.carried]) orelse
        return fail("the unit reported a size that cannot be");
    disk.medium = true;
}

fn fail(what: []const u8) Unready {
    log.warn(name, what);
    return error.Failed;
}

fn sense(disk: *Disk) scsi.SenseData {
    var told: [scsi.SenseData.BYTES]u8 = @splat(0);
    if (command(disk, scsi.requestSense(told.len), .in, &told, null)) |done| {
        if (done.verdict == .passed) {
            if (scsi.SenseData.parse(told[0..done.carried])) |answer| {
                disk.sense = answer;
                return answer;
            }
        }
    } else |_| {}
    return .{};
}

// ---------------------------------------------------------------------------
// Reading and writing
// ---------------------------------------------------------------------------

pub const Error = error{
    /// The transport lost its place: the device answered something that
    /// is not a status wrapper, or answers a different command.
    Confused,
    /// The command reached the device and the device refused it.
    Refused,
    /// The device did not answer at all, or has no medium.
    Gone,
    /// The medium is not the one the request was made of.
    Changed,
    /// The device passed the command and moved less than it was asked
    /// for.
    Short,
};

/// How many sectors one command carries: what the controller takes in a
/// single bulk transfer.
fn sectorsPerCommand(disk: *const Disk) u32 {
    const size = @max(disk.sectorBytes(), 1);
    const limit: u32 = @intCast(disk.ops.bulkLimit());
    return @max(limit / size, 1);
}

/// `phys` is where the buffer is in physical memory when a controller can
/// be pointed at it, and null for a buffer the controller has to be handed
/// through its own.
pub fn read(disk: *Disk, lba: u64, into: []u8, phys: ?u32) Error!void {
    try move(disk, lba, into, phys, false);
}

pub fn write(disk: *Disk, lba: u64, from: []u8, phys: ?u32) Error!void {
    try move(disk, lba, from, phys, true);
}

/// Commit whatever the device is holding. A device that refuses is a
/// device that was holding nothing, which is the documented behaviour of
/// the cheap readers and not an error to report.
pub fn flush(disk: *Disk) void {
    _ = command(disk, scsi.synchronizeCache(), .out, &.{}, null) catch {};
}

/// Whole sectors, one command for each bulk transfer's worth.
fn move(disk: *Disk, lba: u64, buffer: []u8, phys: ?u32, writing: bool) Error!void {
    const size = @max(disk.sectorBytes(), 1);
    if (buffer.len % size != 0) return Error.Refused;
    if (lba + buffer.len / size > disk.sectors()) return Error.Refused;

    const most: usize = sectorsPerCommand(disk) * size;
    var done: usize = 0;
    while (done < buffer.len) {
        const length: usize = @min(most, buffer.len - done);
        const piece = buffer[done..][0..length];
        const piece_phys: ?u32 = if (phys) |base| base + @as(u32, @intCast(done)) else null;
        try moveOnce(disk, lba + done / size, @intCast(length / size), piece, piece_phys, writing);
        done += length;
    }
}

/// One read or write command, no longer than one bulk transfer.
fn moveOnce(disk: *Disk, lba: u64, sectors: u16, piece: []u8, piece_phys: ?u32, writing: bool) Error!void {
    const at_lba: u32 = @intCast(lba);
    const block = if (writing) scsi.write10(at_lba, sectors) else scsi.read10(at_lba, sectors);

    const done = command(
        disk,
        block,
        if (writing) .out else .in,
        piece,
        piece_phys,
    ) catch |err| return switch (err) {
        hc.Error.Timeout => Error.Gone,
        else => Error.Confused,
    };

    // A passed command that carried less is a partial transfer: the rest
    // of the buffer holds nothing from the medium, or never reached it.
    if (done.verdict == .passed and done.carried < piece.len) return Error.Short;
    if (done.verdict != .passed) return switch (sense(disk).failure()) {
        .medium_gone => {
            forget(disk);
            return Error.Gone;
        },
        .medium_changed => Error.Changed,
        .refused => Error.Refused,
    };
}

/// Learn the unit's medium afresh: after it said the medium changed, or
/// on the timed look at a unit that had none. The service matches the
/// volumes to the media afterwards.
pub fn refresh(disk: *Disk) void {
    const had = disk.medium;
    ready(disk) catch {};
    if (disk.medium) say(disk);
    if (disk.medium or had) media_moved = true;
}

/// Whether a medium came or went since last asked.
pub fn mediaMoved() bool {
    const answer = media_moved;
    media_moved = false;
    return answer;
}

var media_moved = false;

/// The medium the unit held is not there any more; the service withdraws
/// its volume.
fn forget(disk: *Disk) void {
    disk.medium = false;
    media_moved = true;
}

/// Whether the timed look has anything to ask: a unit waiting for a
/// medium, or a removable one whose medium can be swapped between reads.
fn watched(disk: *const Disk) bool {
    return disk.live and (!disk.medium or disk.inquiry.removable);
}

pub fn anyWatched() bool {
    for (&disks) |*disk| {
        if (watched(disk)) return true;
    }
    return false;
}

/// The timed look: TEST UNIT READY for every watched unit, which tells no
/// medium (NOT READY), a changed one (UNIT ATTENTION) and the same one
/// (GOOD) apart (Linux sd_check_events in drivers/scsi/sd.c, on the block
/// layer's two second media poll). A unit with no medium is learned
/// afresh. One whose medium went or changed has it forgotten, so its
/// volume is withdrawn, and the next look learns what is there now.
pub fn lookForMedia() void {
    for (&disks) |*disk| {
        if (!watched(disk)) continue;
        if (!disk.medium) {
            refresh(disk);
            continue;
        }
        const done = command(disk, scsi.testUnitReady(), .out, &.{}, null) catch continue;
        if (done.verdict == .passed) continue;
        switch (sense(disk).failure()) {
            .medium_gone, .medium_changed => forget(disk),
            .refused => {},
        }
    }
}

// ---------------------------------------------------------------------------
// The transport
// ---------------------------------------------------------------------------

/// One command, all the way through: the wrapper out, the data either
/// way, the status back. The only error returned is the transport's; what
/// the device made of the command is the verdict.
fn command(
    disk: *Disk,
    block: scsi.Block,
    direction: scsi.Direction,
    data: []u8,
    data_phys: ?u32,
) hc.Error!scsi.Outcome {
    disk.tag +%= 1;
    const tag = disk.tag;

    var wrapper = scsi.Command.wrap(tag, disk.unit, direction, @intCast(data.len), block.slice());
    var wire: [scsi.Command.BYTES]u8 = @splat(0);
    @memcpy(&wire, std.mem.asBytes(&wrapper)[0..scsi.Command.BYTES]);
    // A wrapper the device did not take, or a data stage cut short by
    // anything but a stall, leaves the device somewhere in a command the
    // host has given up on, and every later wrapper would land in the
    // middle of it. Reset recovery is what puts both back at the start
    // (BOT 1.0 5.3.1 and 6.6.1).
    _ = disk.ops.bulk(&disk.writing, &wire, null) catch |err| {
        recover(disk);
        return err;
    };

    // What moved on the bus. A stalled data stage counts as nothing: the
    // status wrapper says how much the device processed before it.
    var moved: usize = 0;
    if (data.len != 0) {
        const pipe = if (direction == .in) &disk.reading else &disk.writing;
        moved = disk.ops.bulk(pipe, data, data_phys) catch |err| blk: {
            // A stalled data pipe is the device saying no to this
            // command, not the end of the conversation: clear the halt
            // and the status wrapper still explains itself.
            if (err != hc.Error.Stalled) {
                recover(disk);
                return err;
            }
            clearHalt(disk, pipe);
            break :blk 0;
        };
    }

    const answer = try status(disk, tag);
    const asked: u32 = @intCast(data.len);
    const counted: u32 = @intCast(moved);
    if (disk.trusts_residue and answer.residueBogus(block.opcode(), asked, counted)) {
        disk.trusts_residue = false;
        log.note(name, "the unit reports residues it does not have; ignoring them");
    }
    return .{
        .verdict = answer.verdict,
        .carried = if (disk.trusts_residue) answer.carried(asked, counted) else counted,
    };
}

/// Read the status wrapper, clearing a halted pipe once if that is what
/// the device answered with. A device that will not produce a wrapper
/// even then has lost its place, and only a reset recovers it.
fn status(disk: *Disk, tag: u32) hc.Error!scsi.Status {
    var wire: [scsi.Status.BYTES]u8 = @splat(0);

    var attempt: u8 = 0;
    while (attempt < 2) : (attempt += 1) {
        if (disk.ops.bulk(&disk.reading, &wire, null)) |moved| {
            if (moved < scsi.Status.BYTES) continue;
            const answer = scsi.Status.parse(&wire) orelse break;
            if (!answer.answers(tag)) break;
            if (answer.verdict == .confused) break;
            return answer;
        } else |err| {
            if (err != hc.Error.Stalled) return err;
            clearHalt(disk, &disk.reading);
        }
    }

    // Whatever came back was not this command's answer. The device and
    // the host disagree about what should happen next, which is what a
    // reset is for.
    recover(disk);
    return hc.Error.Stalled;
}

/// Take a pipe out of its halt, and put the toggle back where the device
/// has just put its own.
fn clearHalt(disk: *Disk, pipe: *usb.Pipe) void {
    hc.command(disk.ops, disk.zero(), usb.Setup.clearHalt(pipe.address_on_wire().byte())) catch {};
    pipe.resetToggle();
}

/// The class's own reset, which puts both pipes and the device back to
/// where a command can be sent again.
fn recover(disk: *Disk) void {
    hc.command(
        disk.ops,
        disk.zero(),
        usb.Setup.classRequest(.out, RESET, 0, disk.interface, 0),
    ) catch {};
    clearHalt(disk, &disk.reading);
    clearHalt(disk, &disk.writing);
}

fn say(disk: *const Disk) void {
    log.begin(name, .key);
    const megabytes = disk.capacity.bytes_() / (1024 * 1024);
    var buf: [24]u8 = @splat(0);
    var text = str.Builder{ .buf = &buf };
    text.quantity(@intCast(megabytes), "MiB");
    out.text(text.done());
    if (disk.inquiry.productSlice().len != 0) {
        out.text(", ");
        out.text(disk.inquiry.productSlice());
    }
    if (disk.inquiry.removable) out.text(" (removable)");
    log.end();
}
