//! PS/2 pointing device on the i8042's second port.
//!
//! On the 701 this is the touchpad, wired to IRQ12 through the ENE KB3310
//! acting as the controller. The keyboard driver owns the controller itself;
//! this owns the device hanging off its auxiliary port.
//!
//! **Relative mode, whatever the device is.** Synaptics and Elantech pads both
//! speak plain three-byte PS/2 by default and only produce absolute finger
//! positions after being talked into a proprietary mode. The probe below
//! identifies which pad is present and says so, because that is what a port to
//! another machine needs to know, but the data path is the standard protocol
//! that works on all of them. Absolute mode buys tap zones and multi-finger
//! gestures, and costs a device-specific decoder that can only be tested on
//! the hardware it is for.
//!
//! Packets are three bytes, four if the device is talked into IntelliMouse
//! mode and reports a wheel. The first byte always has bit 3 set, which is the
//! only synchronisation the protocol offers: a controller that drops a byte
//! leaves the stream permanently offset otherwise.

const console = @import("../../kernel/console.zig");
const input = @import("../../kernel/input.zig");
// Named `kbc` rather than after the file: `i8042` is a valid Zig integer type.
const kbc = @import("i8042.zig");
const hal = @import("../../kernel/hal.zig");
const ps2 = @import("lib").ps2;

/// Controller commands that concern the second port.
/// The ISA line the auxiliary half of the controller is wired to.
const MOUSE_LINE = 12;

const ENABLE_AUX = 0xA8;
const DISABLE_AUX = 0xA7;
const WRITE_TO_AUX = 0xD4;

/// Configuration byte bits. The clock bit is inverted: setting it *disables*
/// the port, which is the kind of detail worth stating where it is used.
/// Device commands.
const SET_DEFAULTS = 0xF6;
const ENABLE_REPORTING = 0xF4;
const DISABLE_REPORTING = 0xF5;
const SET_SAMPLE_RATE = 0xF3;
const GET_DEVICE_ID = 0xF2;
const STATUS_REQUEST = 0xE9;
const SET_RESOLUTION = 0xE8;
const SET_SCALING_1_1 = 0xE6;

const ACK = 0xFA;

pub const Kind = enum {
    none,
    /// Plain three-button PS/2, which is what QEMU emulates.
    generic,
    /// Reports a scroll wheel and sends four-byte packets.
    intellimouse,
    synaptics,
    elantech,

    /// Bytes per packet in the standard protocol this driver speaks.
    pub fn packetLen(self: Kind) usize {
        return if (self == .intellimouse) 4 else 3;
    }

    pub fn name(self: Kind) []const u8 {
        return switch (self) {
            .none => "none",
            .generic => "ps/2",
            .intellimouse => "ps/2 wheel",
            .synaptics => "synaptics",
            .elantech => "elantech",
        };
    }
};

var kind: Kind = .none;
var stream: ps2.Assembler = .{};
var held: input.Buttons = .{};

// ---------------------------------------------------------------------------
// Talking to the device
// ---------------------------------------------------------------------------

/// Send one byte to the device and collect its acknowledgement.
fn send(byte: u8) bool {
    kbc.command(WRITE_TO_AUX);
    kbc.writeData(byte);
    return (kbc.readData() orelse 0) == ACK;
}

fn sendWith(byte: u8, argument: u8) bool {
    if (!send(byte)) return false;
    return send(argument);
}

/// Ask the device what it is.
fn deviceId() ?u8 {
    if (!send(GET_DEVICE_ID)) return null;
    return kbc.readData();
}

/// The magic knock that puts an IntelliMouse-compatible device into four-byte
/// mode: three sample rates in a fixed order, after which it reports id 3.
fn tryWheel() bool {
    _ = sendWith(SET_SAMPLE_RATE, 200);
    _ = sendWith(SET_SAMPLE_RATE, 100);
    _ = sendWith(SET_SAMPLE_RATE, 80);
    return (deviceId() orelse 0) == 3;
}

/// Ask a touchpad register: the address rides four resolution writes, then
/// a status request returns three bytes from it (lib.ps2.knockFor).
fn query(address: u8) ?[3]u8 {
    for (ps2.knockFor(address)) |step| {
        if (!sendWith(SET_RESOLUTION, step)) return null;
    }
    return statusReply();
}

fn statusReply() ?[3]u8 {
    if (!send(STATUS_REQUEST)) return null;
    var reply: [3]u8 = undefined;
    for (&reply) |*byte| byte.* = kbc.readData() orelse return null;
    return reply;
}

/// Elantech's own knock (Linux elantech_detect): reporting off, three
/// set-scaling-1:1 commands, a status request, and then the firmware version
/// to tell a pad from a mouse that answers the knock.
fn isElantech() bool {
    if (!send(DISABLE_REPORTING)) return false;
    for (0..3) |_| {
        if (!send(SET_SCALING_1_1)) return false;
    }
    const knock = statusReply() orelse return false;
    if (!ps2.isElantechKnock(knock)) return false;
    const version = query(ps2.ELANTECH_FIRMWARE) orelse return false;
    return ps2.isElantechFirmware(version);
}

fn isSynaptics() bool {
    const reply = query(ps2.IDENTIFY) orelse return false;
    return ps2.isSynaptics(reply);
}

/// One kind of device: what it is called and how it is recognised. A new
/// family is a row here and a recogniser beside the others.
const Recogniser = struct {
    kind: Kind,
    detect: *const fn () bool,
};

/// Tried in order; each knock leaves the device in a state the next can
/// start from. The pads come before the wheel because a Synaptics pad also
/// answers the wheel knock. Pads are detected but not decoded: they work in
/// standard mode, and reporting one is what a port to the machine needs.
const RECOGNISERS = [_]Recogniser{
    .{ .kind = .synaptics, .detect = isSynaptics },
    .{ .kind = .elantech, .detect = isElantech },
    .{ .kind = .intellimouse, .detect = tryWheel },
};

/// What answered, or plain PS/2 when nothing more specific did.
fn recognise() Kind {
    for (RECOGNISERS) |r| {
        if (r.detect()) return r.kind;
    }
    return .generic;
}

// ---------------------------------------------------------------------------
// Bring-up
// ---------------------------------------------------------------------------

/// Set the device up, returning what was found.
///
/// Every step is best-effort. A machine with no second port, or one whose pad
/// does not answer, must still boot with a working keyboard: a pointing device
/// is worth having and not worth hanging for.
pub fn init() Kind {
    // The whole sequence runs with interrupts off. Every step reads a reply
    // from the shared output buffer, and the keyboard's interrupt handler
    // reads from the same place: a handler that fires mid-sequence consumes an
    // acknowledgement or, worse, the configuration byte, and writing back what
    // was read instead would turn off the keyboard's own interrupt.
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);

    kbc.command(ENABLE_AUX);

    var cfg = kbc.config() orelse {
        console.warn("mouse: controller did not answer for its configuration; second port left off", .{});
        kbc.command(DISABLE_AUX);
        return .none;
    };
    cfg.mouse_interrupt = true;
    cfg.mouse_clock_off = false;
    kbc.setConfig(cfg);

    if (!send(SET_DEFAULTS)) {
        console.info("mouse", "no device on the second port", .{});
        // Undone, not abandoned: a port left enabled with its interrupt on
        // and nobody to take it lets a late byte park in the shared output
        // buffer, in front of every keystroke.
        cfg.mouse_interrupt = false;
        cfg.mouse_clock_off = true;
        kbc.setConfig(cfg);
        kbc.command(DISABLE_AUX);
        kbc.drain();
        return .none;
    }

    kind = recognise();

    stream.restart(kind.packetLen());
    letGo();

    // Defaults again: the probes changed the resolution and sample rate, and a
    // pad left at the identify settings reports far too slowly to track.
    _ = send(SET_DEFAULTS);
    _ = sendWith(SET_SAMPLE_RATE, 100);
    _ = send(ENABLE_REPORTING);

    hal.claimLegacyIrq(MOUSE_LINE, onIrq);

    console.info("mouse", "{s} on irq12, {d}-byte packets", .{ kind.name(), kind.packetLen() });
    return kind;
}

pub fn present() bool {
    return kind != .none;
}

// ---------------------------------------------------------------------------
// Packets
// ---------------------------------------------------------------------------

fn onIrq(_: *hal.InterruptFrame) void {
    // Drain: the controller may hold more than one byte, and a single read per
    // interrupt falls permanently behind a moving finger. Bounded by what the
    // controller can hold, like the keyboard's: a stuck flag costs one pass.
    var drained: u8 = 0;
    while (drained < kbc.BUFFERED_MAX) : (drained += 1) {
        const now = kbc.status();
        if (!now.output_full) break;
        if (!now.from_aux) return;
        feed(hal.inb(kbc.DATA));
    }
}

fn feed(byte: u8) void {
    const m = stream.feed(byte) orelse return;
    const changed = @as(u8, @bitCast(m.buttons)) != @as(u8, @bitCast(held));
    held = m.buttons;

    input.postPointer(.{
        .dx = m.dx,
        .dy = m.dy,
        .wheel = m.wheel,
        .buttons = m.buttons,
        // A packet that only changes buttons still moves nothing, and one that
        // only moves changes no buttons. Both are reported, and the flag says
        // which happened, so a consumer can tell a click from a drag without
        // comparing against the previous event itself.
        .buttons_changed = changed,
    });
}

/// Release whatever was held when the device was last heard from. A button
/// down when the machine slept has no packet coming to lift it.
fn letGo() void {
    if (!held.any()) return;
    held = .{};
    input.postPointer(.{ .dx = 0, .dy = 0, .wheel = 0, .buttons = .{}, .buttons_changed = true });
}
