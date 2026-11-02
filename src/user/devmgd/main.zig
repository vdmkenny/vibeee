//! devmgd: the one authority on which driver drives which device.
//!
//! The kernel binds its own built-ins as it enumerates the bus; this
//! owns the other kind. A manifest in `/lib/drivers` names the hardware
//! it fits and one of two homes for its driver: a standalone binary the
//! manager starts and stops, or a service that will come and ask what it
//! has been assigned. Either way the vendor and device numbers live in
//! the manifest files and nowhere else: no service compiles in a PCI id.
//!
//! Resident, because matching is not a moment: drivers can be stopped and
//! started, the manifest directory can be read again for something newly
//! installed, and services ask their questions whenever they start. The
//! serve loop is the whole of the runtime cost; between questions this
//! process waits and costs nothing.
//!
//! `design/00-vibeee.md` §4.

const book = @import("book.zig");
const sys = @import("sys");
const config = @import("ulib").config;
const dir = @import("ulib").dir;
const lib = @import("lib");
const log = @import("ulib").log;
const out = @import("ulib").out;
const pciscan = @import("ulib").pciscan;
const proto = @import("proto").devices;
const std = @import("std");
const quit = @import("ulib").quit;
const str = @import("ulib").str;
const usb = @import("lib").usb;

/// Where drivers live: each one's manifest, and the program beside it when
/// the driver is a standalone process. Not in /bin because nothing here is
/// ever run by name from a shell.
const DRIVER_DIR = "/lib/drivers";

/// What marks a manifest. Dropped in rather than listed anywhere: adding a
/// driver is adding files and telling nobody.
const MANIFEST_SUFFIX = ".man";

/// Every manifest this system ships, and a few more dropped in.
const MAX_DRIVERS = 24;
const MAX_BOUND = 12;

/// What a manifest says. Field names are the keys in the file, so the two
/// cannot drift.
const Manifest = struct {
    name: []const u8 = "",
    /// The program to start, for a standalone driver.
    binary: []const u8 = "",
    /// The service that will claim the assignment, for a compiled-in one.
    /// A manifest names exactly one of `binary` and `service`.
    service: []const u8 = "",
    /// `pci:vendor:device`, in hex, or `pci-class:class:subclass` for a
    /// driver that handles a whole family.
    match: []const u8 = "",
    /// Comma-separated capability names for a standalone driver. One that
    /// does not say gets the driver capability and nothing else, which is
    /// the whole point of it being a separate program.
    caps: []const u8 = "driver",
};

var manifests: [MAX_DRIVERS]Manifest = @splat(.{});
var manifest_count: usize = 0;

/// One manifest's file, while it is being read. Whatever the parse
/// finds points into this, so what is worth keeping is copied out before
/// the next file is read over it.
var reading: [1024]u8 = @splat(0);

/// The text the kept manifests' fields point into, so it has to outlive
/// the buffer they were read from.
///
/// The values only, never the files. A manifest is mostly the prose
/// saying what its driver is for and why, which is worth having in the
/// file and worth nothing at all in memory: keeping the files instead
/// made the room this holds a budget for how much anybody had written
/// rather than for how many drivers there are: about sixty-four bytes each.
var manifest_text: [MAX_DRIVERS * 64]u8 = @splat(0);
var manifest_used: usize = 0;

/// One device bound to one manifest: either a process the manager runs, or
/// an assignment a service claims.
const Bound = struct {
    live: bool = false,
    manifest: usize = 0,
    location: lib.pci.Location = .{ .bus = 0, .device = 0, .function = 0 },
    state: proto.DriverState = .assigned,
    pid: u32 = 0,
};

var bound: [MAX_BOUND]Bound = @splat(.{});
var service: u32 = 0;

export fn _start() callconv(.c) noreturn {
    devmgdMain();
}

fn devmgdMain() noreturn {
    // The bus is walked before the service exists, so the moment anything can
    // ask what it has been assigned, there is an answer. A manager that
    // registered first would answer "nothing" to every service that started
    // while it was still looking, and those services only ask once.
    readManifests();
    bindDevices();

    const channel = sys.svcRegister(proto.SERVICE) catch {
        log.note("devmgd", "already serving; letting this instance stand down");
        sys.exit(0);
    };
    service = @intCast(channel);

    // Driver processes start after registration, because a driver's first act
    // is to ask this service what it is driving.
    startAssigned();
    out.flush();

    serve();
}

/// Start a process for every binding that wants one. Separate from binding
/// so the walk can happen before the service is registered and the spawning
/// after it.
fn startAssigned() void {
    for (&bound) |*slot| {
        if (!slot.live or slot.pid != 0) continue;
        const manifest = &manifests[slot.manifest];
        if (manifest.binary.len == 0) continue;
        if (startProcess(slot)) sayBinding(manifest.name, slot.location, "");
    }
}

// ---------------------------------------------------------------------------
// Manifests
// ---------------------------------------------------------------------------

/// The driver manifests' names, here rather than on the stack: room for
/// every entry a listing holds is more than a user stack should carry in
/// one frame.
var manifest_names: [dir.NAMES]u8 = undefined;

fn readManifests() void {
    var listing: dir.Listing = .{};

    dir.read(DRIVER_DIR, &manifest_names, &listing) catch {
        // No directory at all is the ordinary case on a machine with no
        // userspace drivers yet, and is not worth a line.
        return;
    };
    if (listing.truncated) log.warn("devmgd", "the driver directory did not fit; some manifests are not read");

    for (listing.items()) |entry| {
        if (entry.is_dir) continue;
        if (!std.mem.endsWith(u8, entry.name, MANIFEST_SUFFIX)) continue;
        readOne(entry.name);
    }
}

var path_buf: [96]u8 = @splat(0);

/// Copy everything a manifest's fields point at into storage that
/// outlives the buffer it was read from, and point them at the copies.
///
/// All or nothing: a manifest taken in part would name a driver by half
/// a name, and a device would then be given to something that is not
/// there. Every field of text, found by walking the shape rather than
/// listed here, so a manifest gaining a field does not quietly gain a
/// field that points into the next file read.
fn keep(one: *Manifest) bool {
    const room = manifest_text[manifest_used..];
    var used: usize = 0;

    inline for (@typeInfo(Manifest).@"struct".field_names, @typeInfo(Manifest).@"struct".field_types) |field_name, FieldType| {
        if (FieldType == []const u8) {
            const value = @field(one, field_name);
            if (value.len > room.len - used) return false;
            @memcpy(room[used..][0..value.len], value);
            @field(one, field_name) = room[used..][0..value.len];
            used += value.len;
        }
    }
    manifest_used += used;
    return true;
}

/// Why a manifest was not taken. Said rather than passed over: a driver
/// missing because of a limit looks exactly like a driver nobody wrote,
/// and the two want opposite fixes.
fn say(name: []const u8, why: []const u8) void {
    log.begin("devmgd", .warn);
    out.text(name);
    out.text(": ");
    out.text(why);
    log.end();
}

fn readOne(name: []const u8) void {
    var path = str.Builder{ .buf = &path_buf };
    path.text(DRIVER_DIR);
    path.byte('/');
    path.text(name);

    const file = sys.open(path.done(), .{}) catch return;
    defer sys.close(file);

    const n = sys.read(file, &reading) catch return;
    if (n == 0) return;
    const text = reading[0..@intCast(n)];
    // A file longer than the buffer is one whose last lines were not
    // read, and the fields in them are the ones that would be missed.
    if (text.len == reading.len) return say(name, "the file did not fit and was not read whole");

    var current = Manifest{};
    var dirty = false;

    var lines = str.lines(text);
    while (lines.next()) |raw| {
        const line = str.trim(raw);
        if (line.len == 0 or line[0] == '#') continue;

        const kv = config.pair(line) orelse continue;
        if (config.assign(&current, kv.key, kv.value) == .assigned) dirty = true;
    }

    // A manifest names its driver and exactly one home for it.
    if (!dirty or current.name.len == 0) return;
    if ((current.binary.len == 0) == (current.service.len == 0)) return;
    if (current.name.len > proto.NAME_MAX or current.service.len > proto.NAME_MAX) return;

    switch (book.admit(manifests[0..manifest_count], current.name, MAX_DRIVERS)) {
        .known => return,
        .full => return say(name, "there is no room for another driver"),
        .keep => {},
    }
    if (!keep(&current)) return say(name, "there is no room left for what it says");
    manifests[manifest_count] = current;
    manifest_count += 1;
}

// ---------------------------------------------------------------------------
// Matching
// ---------------------------------------------------------------------------

/// The bus listing, here rather than on the stack: it is room for every
/// device the kernel's table can hold, which is more than a user stack
/// should carry in one frame.
var scan: pciscan.Scan = .{};

fn bindDevices() void {
    if (!scan.start()) return;
    if (scan.truncated) log.warn("devmgd", "the bus listing did not fit; some devices are not seen");

    var matched: usize = 0;
    while (scan.next()) |entry| {
        // Something in the kernel already drives it. Two drivers on one
        // device is worse than the wrong one of them.
        if (entry.driven) continue;
        if (alreadyBound(entry.location)) {
            matched += 1;
            continue;
        }

        const found = matchFor(entry) orelse continue;
        matched += 1;
        bind(found, entry.location);
    }

    if (manifest_count > 0 and matched == 0) {
        log.warn("devmgd", "no device matched a manifest");
    }
}

fn alreadyBound(location: lib.pci.Location) bool {
    for (bound) |b| {
        if (b.live and b.location.eql(location)) return true;
    }
    return false;
}

/// The manifest that fits a device best: an exact vendor and device beats
/// a class, the same ranking the kernel's own probe uses.
fn matchFor(entry: pciscan.Entry) ?usize {
    for (manifests[0..manifest_count], 0..) |m, i| {
        if (fits(m.match, entry) == true) return i;
    }
    for (manifests[0..manifest_count], 0..) |m, i| {
        if (fits(m.match, entry) == false) return i;
    }
    return null;
}

/// Whether a match string covers a device, and whether it does so exactly.
/// Null means it does not cover it at all.
/// Whether a manifest fits a device on the PCI bus, and whether it does
/// so exactly. Null for one it does not fit at all, which is what lets an
/// exact part win over the driver written for its whole family.
fn fits(match: []const u8, entry: pciscan.Entry) ?bool {
    const signature = entry.signature();
    if (signature.matchesPart(match)) return true;
    if (signature.matchesClass(match)) return false;
    return null;
}

fn bind(manifest_index: usize, location: lib.pci.Location) void {
    const slot = freeSlot() orelse return;
    const manifest = &manifests[manifest_index];

    slot.* = .{
        .live = true,
        .manifest = manifest_index,
        .location = location,
    };

    // Recorded either way. A service's assignment is claimed later, and a
    // standalone driver's process is started once this manager can answer
    // the questions it will ask.
    slot.state = .assigned;
    if (manifest.service.len != 0) sayBinding(manifest.name, location, manifest.service);
}

fn freeSlot() ?*Bound {
    for (&bound) |*b| {
        if (!b.live) return b;
    }
    return null;
}

fn startProcess(slot: *Bound) bool {
    const manifest = &manifests[slot.manifest];
    const pid = sys.spawnStreams(manifest.binary, &.{manifest.name}, .{
        .flags = @bitCast(sys.SpawnFlags{ .detached = true }),
        .caps = capsFrom(manifest.caps),
    }) catch {
        log.begin("devmgd", .bad);
        out.text(manifest.name);
        out.text(": cannot start");
        log.end();
        slot.state = .stopped;
        return false;
    };
    slot.pid = pid;
    slot.state = .running;
    return true;
}

fn sayBinding(name: []const u8, location: lib.pci.Location, claimer: []const u8) void {
    log.begin("devmgd", .key);
    out.text(name);
    out.text(" at ");
    var place: [8]u8 = undefined;
    out.text(lib.pci.spell(location, &place));
    if (claimer.len != 0) {
        out.text(" for ");
        out.text(claimer);
    }
    log.end();
}

/// A manifest's capability list, resolved against the ABI's own field
/// names so adding a capability needs no change here.
fn capsFrom(granted_list: []const u8) u32 {
    var granted = sys.Caps{};
    var it = str.split(granted_list, ',');
    while (it.next()) |raw| {
        const wanted = str.trim(raw);
        inline for (@typeInfo(sys.Caps).@"struct".field_names, @typeInfo(sys.Caps).@"struct".field_types) |field_name, FieldType| {
            if (FieldType == bool and std.mem.eql(u8, wanted, field_name)) {
                @field(granted, field_name) = true;
            }
        }
    }
    return @bitCast(granted);
}

// ---------------------------------------------------------------------------
// The channel: claims and control
// ---------------------------------------------------------------------------

/// What can wake the loop.
const Source = enum { request, quit, child };

fn serve() noreturn {
    // A request, the request to go, or a driver of ours ending. The drivers
    // are their own processes and stay up when this one goes: what goes is
    // the matching, not the hardware. But one that dies is noted, so its
    // binding says stopped rather than running, a rescan may bind the
    // device again, and a start is not refused for a process that is gone.
    var sources: [3]u32 = undefined;
    var kinds: [3]Source = undefined;
    var count: usize = 0;
    sources[count] = service;
    kinds[count] = .request;
    count += 1;
    const quit_event = quit.event();
    if (quit_event != 0) {
        sources[count] = quit_event;
        kinds[count] = .quit;
        count += 1;
    }
    if (sys.watch(.children) catch null) |children| {
        sources[count] = children;
        kinds[count] = .child;
        count += 1;
    }

    while (true) {
        const woke = sys.waitMany(sources[0..count], sys.FOREVER) catch continue;
        switch (kinds[@intCast(woke)]) {
            .quit => sys.exit(0),
            .child => while (sys.wait(0, sys.POLL)) |exited| noteEnded(exited.pid),
            .request => {
                var message = sys.Message{};
                const request = sys.recv(service, &message, sys.POLL) orelse continue;
                handle(&message, request.token);
                out.flush();
            },
        }
    }
}

/// A driver of ours has ended: its binding is free to be started again, or
/// bound again by a rescan.
fn noteEnded(pid: u32) void {
    for (&bound) |*b| {
        if (!b.live or b.state != .running or b.pid != pid) continue;
        b.pid = 0;
        b.state = .stopped;
        log.begin("devmgd", .bad);
        out.text(manifests[b.manifest].name);
        out.text(": ended");
        log.end();
        out.flush();
    }
}

fn handle(message: *const sys.Message, token: u32) void {
    const req = proto.requestIn(message) orelse return refuse(token);
    if (!proto.known(req.tag)) return refuse(token);

    switch (req.tag) {
        .claim => claim(req, token),
        .list => list(req, token),
        .start => control(req, token, .running),
        .stop => control(req, token, .stopped),
        .rescan => rescan(token),
        .lookup => lookup(req, token),
    }
}

/// The driver for a device on a bus of its own. The manifests are the
/// same ones the PCI walk reads, and the match grammar simply gains two
/// more kinds, so a USB class driver is declared exactly like a PCI one
/// and nothing in the asking service knows a vendor number.
fn lookup(req: *const proto.Req, token: u32) void {
    const signature = usb.Signature.unpack(.{ .kind = req.index, .part = req.a });

    // The exact part first, so a quirk written for one device wins over
    // the driver written for its whole class.
    for (manifests[0..manifest_count]) |m| {
        if (signature.matchesPart(m.match)) return replyDriver(token, m.name);
    }
    for (manifests[0..manifest_count]) |m| {
        if (signature.matchesClass(m.match)) return replyDriver(token, m.name);
    }
    replyEnd(token);
}

fn replyDriver(token: u32, driver_name: []const u8) void {
    var assignment = proto.Assignment{ .driver_len = @intCast(driver_name.len) };
    @memcpy(assignment.driver[0..driver_name.len], driver_name);
    replyBody(token, .{ .assignment = assignment });
}

/// The `index`th assignment recorded for the asking service.
fn claim(req: *const proto.Req, token: u32) void {
    const wanted = req.nameSlice();
    var seen: u32 = 0;

    for (bound) |b| {
        if (!b.live) continue;
        const manifest = &manifests[b.manifest];
        if (manifest.service.len == 0 or !std.mem.eql(u8, manifest.service, wanted)) continue;

        if (seen == req.index) {
            var assignment = proto.Assignment{
                .location = @bitCast(b.location),
                .driver_len = @intCast(manifest.name.len),
            };
            @memcpy(assignment.driver[0..manifest.name.len], manifest.name);
            replyBody(token, .{ .assignment = assignment });
            return;
        }
        seen += 1;
    }
    replyEnd(token);
}

fn list(req: *const proto.Req, token: u32) void {
    var seen: u32 = 0;
    for (bound) |b| {
        if (!b.live) continue;
        if (seen == req.index) {
            const manifest = &manifests[b.manifest];
            var info = proto.DriverInfo{
                .name_len = @intCast(manifest.name.len),
                .state = b.state,
                .location = @bitCast(b.location),
                .service_len = @intCast(manifest.service.len),
            };
            @memcpy(info.name[0..manifest.name.len], manifest.name);
            @memcpy(info.service[0..manifest.service.len], manifest.service);
            replyBody(token, .{ .driver = info });
            return;
        }
        seen += 1;
    }
    replyEnd(token);
}

/// Start or stop a standalone driver process by its manifest name. A
/// service's compiled-in driver has no process to control here; its
/// service owns its lifetime.
fn control(req: *const proto.Req, token: u32, wanted: proto.DriverState) void {
    const name = req.nameSlice();
    for (&bound) |*b| {
        if (!b.live) continue;
        const manifest = &manifests[b.manifest];
        if (!std.mem.eql(u8, manifest.name, name)) continue;
        if (manifest.service.len != 0) return refuse(token);

        switch (wanted) {
            .running => {
                if (b.state == .running) return refuse(token);
                if (!startProcess(b)) return refuse(token);
            },
            .stopped => {
                if (b.state != .running) return refuse(token);
                sys.kill(b.pid, .now) catch {};
                b.pid = 0;
                b.state = .stopped;
            },
            .assigned => return refuse(token),
        }
        replyBody(token, .{ .none = 0 });
        return;
    }
    refuse(token);
}

/// Read the manifests again and bind anything newly matched: how a driver
/// dropped into `/lib/drivers` on a running machine comes alive.
fn rescan(token: u32) void {
    // The bus first, then what may drive it. Which devices exist is the
    // kernel's to say and it only finds out by looking, so a rescan that
    // read the manifests alone would rebind faithfully against a table
    // still describing the machine as it was at boot.
    sys.pciRescan() catch {};
    readManifests();
    bindDevices();
    replyBody(token, .{ .none = 0 });
}

fn refuse(token: u32) void {
    var reply = proto.Rep{ .status = .refused };
    replyWith(token, &reply);
}

fn replyEnd(token: u32) void {
    var reply = proto.Rep{ .status = .end };
    replyWith(token, &reply);
}

fn replyBody(token: u32, body: proto.Body) void {
    var reply = proto.Rep{ .body = body };
    replyWith(token, &reply);
}

fn replyWith(token: u32, reply: *const proto.Rep) void {
    proto.answer(service, token, reply);
}
