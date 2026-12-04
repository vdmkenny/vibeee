//! The Atheros AR5212 family: the AR2425 in the Eee PC 701, and the AR2417
//! beside it. Transcribed from the reference, FreeBSD's Atheros hardware
//! layer pinned under `third_party/ath_hal`; the reverse-engineered tables
//! come from it by a generator, never by hand.
//!
//! An 802.11 radio is a soft MAC. The silicon transmits, receives,
//! acknowledges and decrypts; everything that decides what to say, and to
//! whom, is software above this file. What this file does is bring the
//! chip up, read its calibration store, run the reset and channel-set
//! pipeline in `ar5212/reset.zig`, keep the receive chain fed, and hand
//! every intact frame up with the signal it arrived at. Transmission stays
//! blocked until calibration and all board/regulatory power limits are proven.
//!
//! Nothing in this file allocates on a packet path, and no wait is
//! unbounded: this runs in a service whose event loop must stay
//! answerable, and a radio that has gone away, which the kill switch
//! makes the normal case, must cost a bounded spin and a refusal, never
//! the machine.

const dev_mod = @import("dev.zig");
const dma = @import("dma.zig");
const eeprom = @import("ar5212/eeprom.zig");
const lib = @import("lib");
const family = @import("ar5212/family.zig");
const log = @import("ulib").log;
const out = @import("ulib").out;
const pace = @import("ar5212/pace.zig");
const pci = @import("ulib").pci;
const regs_mod = @import("ar5212/regs.zig");
const reset = @import("ar5212/reset.zig");
const cursor = @import("cursor.zig");
const std = @import("std");
const sys = @import("sys");

const NicDev = dev_mod.NicDev;
const Regs = regs_mod.Regs;
const Desc = family.Desc;
const wifi = lib.wifi;

pub const name = "ar5212";

/// What kind of interface this driver produces, for configuration slots.
pub const class = lib.ifmatch.Class.wifi;

/// The register aperture is sixty-four kilobytes.
const MMIO_BYTES: u32 = 64 * 1024;

/// The radio revision the reference assumes when the analog part reports
/// none, which it does when the kill switch was thrown at boot.
const RADIO_REVISION_ASSUMED: u8 = 0xA2;
/// The reference's own literals for reading the radio's revision.
const RADIO_REVISION_SELECT: u32 = 0x0000_1C16;
const RADIO_REVISION_STROBE: u32 = 0x0001_0000;
const RADIO_REVISION_STROBES = 8;

// ---------------------------------------------------------------------------
// The chains
// ---------------------------------------------------------------------------

/// How many descriptors each chain holds, and how much one frame may be.
///
/// A radio hears more than it is spoken to, so the receive chain is the
/// one that has to be long enough to survive a burst the service has not
/// drained yet. Both are powers of two, which is what makes the wrap a
/// mask.
const RING_SLOTS = 32;
const SLAB = 2048;
const FCS_BYTES = 4;
const Chain = family.Chain(RING_SLOTS);

/// The one queue this station sends from. The family has ten, which are
/// there to hold traffic of different urgencies apart; a station with no
/// such classes has one kind of traffic and needs one queue.
const QUEUE: u4 = 0;

/// How much of a reception is worth stirring into the pool. A frame that
/// failed to decode is noise all the way through, so the beginning of one
/// says as much as the whole of it.
const NOISE_BYTES = 64;

/// How long a finished descriptor is given for the transmit engine to go
/// idle behind it. DONE can precede TXE clearing, and the slot must not be
/// recycled until it has.
const TX_SETTLE_MICROS: u32 = 1000;

/// How long a transmit reap that found the queue still busy waits before
/// trying again.
const TX_RETRY_US: u64 = 25_000;

/// How a station waits its turn: the window it backs off within, in
/// slots, and the fixed space it leaves ahead of that. The distributed
/// access defaults, which every station in a cell shares.
const CONTENTION_MIN = 15;
const CONTENTION_MAX = 1023;
const ARBITRATION_SPACE = 2;

/// How many times the hardware tries a frame before it gives up, and how
/// many times it tries the exchange that reserves the air for one.
const FRAME_TRIES = 10;
const STATION_TRIES = 32;

comptime {
    if (QUEUE >= regs_mod.QUEUES) @compileError("the queue is not one the family has");
    // A frame that fits the buffer must be one the descriptor can state,
    // which is what lets the transmit path measure against the buffer
    // alone.
    if (SLAB > family.MAX_FRAME) @compileError("a full buffer states a length the descriptor cannot hold");
}

/// The descriptors and the buffers they name, in one physically
/// contiguous run so every address in it is one the radio can reach.
const Rings = struct {
    rx_desc: [RING_SLOTS]Desc align(64) = @splat(.{}),
    tx_desc: [RING_SLOTS]Desc align(64) = @splat(.{}),
    rx_buffer: [RING_SLOTS][SLAB]u8 = @splat(@splat(0)),
    tx_buffer: [RING_SLOTS][SLAB]u8 = @splat(@splat(0)),
};

comptime {
    if (@alignOf(Rings) < 4 or @offsetOf(Rings, "rx_desc") % 4 != 0 or
        @offsetOf(Rings, "tx_desc") % 4 != 0)
    {
        @compileError("the radio reads descriptors word-aligned");
    }
    if (SLAB > std.math.maxInt(u12)) @compileError("a receive buffer is at most what the descriptor can count");
}

/// One radio, one static instance. Nothing on a frame's path allocates:
/// the chains are as long as they will ever be from the moment they are
/// made.
const Device = struct {
    location: pci.Location = .{ .bus = 0, .device = 0, .function = 0 },
    /// The interface record the service keeps for this radio.
    nic: ?*NicDev = null,
    /// The register window, and the only record of the mapping behind it.
    /// Kept here rather than only inside the chip because giving it back
    /// is this driver's business, and a window nobody remembers is a piece
    /// of this process's address space that never comes back.
    aperture: ?[*]volatile u8 = null,
    chip: ?reset.Chip = null,
    opened: bool = false,
    started: bool = false,
    /// The card answered all ones: it has gone, and nothing is asked of
    /// it again.
    gone: bool = false,
    bus_error_said: bool = false,

    /// The one run of device memory this radio is ever given: both
    /// descriptor chains and the buffers they name. Held as an arena --
    /// mapping and handle together -- because a handle closed under a live
    /// mapping frees nothing, and a mapping nobody remembers is a leak in a
    /// band handed out by a linear scan.
    arena: dma.Arena(Rings) = .{},
    /// A failed stop never transfers descriptor ownership back to software.
    dma_unsafe: bool = false,
    /// The next descriptor the service expects to find finished. A cursor
    /// rather than a number: it is a position in a ring the radio walks
    /// too, and the wrap is arithmetic this driver should not write twice.
    rx_next: cursor.Cursor(RING_SLOTS) = .{},
    /// Whether the descriptor before it said the frame carried on into
    /// the next one. A frame spread over several descriptors is dropped
    /// whole, and this is what remembers that the piece in hand is part
    /// of one.
    rx_spanning: bool = false,
    /// The next transmit descriptor the service will fill, and the next it
    /// expects to find finished. How many lie between them is not kept: it
    /// is the distance from one cursor to the other, measured the way a lap
    /// measures it, and a count held beside two things that already say it
    /// is a count waiting to disagree with them after a stop that failed.
    tx_next: cursor.Cursor(RING_SLOTS) = .{},
    tx_reap: cursor.Cursor(RING_SLOTS) = .{},
    /// One hardware-owned TX descriptor; all others are software queued.
    tx_active: ?usize = null,
    /// When a transmit reap that found the queue still busy is tried again.
    tx_retry_at: ?u64 = null,
    /// Whether the receive engine ran off the end of its run and is owed
    /// being pointed back at it. Named on the line, done between passes:
    /// what putting it back costs is a stop, a drain and a bounded wait on
    /// the part, which is not work a shared line's neighbours should be
    /// held behind.
    rx_rearm: bool = false,
    /// The channel the radio is on and hearing, or none while it is on
    /// none.
    channel: ?wifi.Channel = null,
    /// The channel the service asked for, which outlives a tune that did
    /// not take. A radio puts its own receiver right by tuning again, and
    /// one that forgot what it was asked for has nowhere to tune to.
    asked: ?wifi.Channel = null,
    /// Consecutive looks that found the receive engine stopped with no
    /// finished descriptor to account for it. One is a read that caught
    /// the hardware mid-step; two is an engine that is not coming back.
    rx_stopped_for: u8 = 0,
    /// When the receiver may be reset over again.
    repair_after: u64 = 0,
    /// The cell this station answers for, or none while it belongs to
    /// nothing.
    cell: ?dev_mod.Cell = null,
};

var device: Device = .{};

pub const ops = dev_mod.NicOps{
    .open = open,
    .start = start,
    .stop = stop,
    .irq = irq,
    .poll = poll,
    // What the line cannot wait for, given to the loop instead: a receiver
    // run off the end of its chain, put back between passes, and a
    // transmit reap tried again.
    .service = maintain,
    .due = maintainDue,
    .transmit = transmit,
    .link = link,
    .radio = .{
        .tune = tune,
        .tuned = tuned,
        .setPower = setPower,
        .calibrate = calibrate,
        .adapt = adapt,
        .answerFor = answerFor,
        .transmitAt = transmitAt,
        .draw = draw,
        .sayUnanswered = sayUnanswered,
        .watchAgain = watchAgain,
        .sayIfUnheard = sayIfUnheard,
        .sayReceiver = sayReceiver,
    },
};

// ---------------------------------------------------------------------------
// Bring-up
// ---------------------------------------------------------------------------

/// Bring the card out of whatever state the firmware left it in, prove
/// which silicon it is, and read its store.
pub fn open(loc: pci.Location, nic: *NicDev) bool {
    if (device.opened or device.arena.at != null) {
        stop(nic);
        if (device.dma_unsafe) {
            log.fail(name, "the radio still holds descriptor memory from before; it will not be started again until the machine is");
            return false;
        }
    }
    device = .{ .location = loc, .nic = nic };

    const aperture = pci.openAperture(loc, 0, MMIO_BYTES, name, "radio") orelse return false;
    device.aperture = @ptrCast(aperture);
    var keep_enabled = false;
    defer if (!keep_enabled) {
        // The window goes back on every way out of here but the last. A
        // radio that failed to open is asked again each time the service
        // restarts, and an aperture left mapped each time is a hole in this
        // process's address space that never comes back.
        closeAperture();
        pci.disableInterruptAndMaster(loc);
    };

    const regs = Regs{ .window = .{ .base = device.aperture.? } };

    if (!reset.wake(regs)) {
        log.fail(name, "the radio stayed powered down");
        return false;
    }

    // A generation this driver does not know is refused rather than
    // guessed at: the sequences are not portable across generations, and
    // a wrong guess programs a radio blind.
    const silicon = regs.get(.silicon_revision, regs_mod.SiliconRevision);
    if (!silicon.version.known()) {
        log.begin(name, .bad);
        out.text("unfamiliar silicon, version ");
        out.decimal(@backingInt(silicon.version));
        out.text("; only the AR2425 and AR2417 are transcribed");
        log.end();
        return false;
    }

    var chip = reset.Chip{
        .regs = regs,
        .store = undefined,
        .version = silicon.version,
        .revision = silicon.revision,
        .phy_revision = 0,
        .radio_revision = 0,
        .part = if (silicon.version == .ar2417) .ar2417 else .ar2425,
        .mac = @splat(0),
    };

    if (!reset.chipReset(&chip, null)) {
        log.fail(name, "the radio did not come back from reset");
        return false;
    }
    chip.phy_revision = @truncate(regs.read(.phy_chip_id));
    if (chip.isPcie()) reset.configurePcie(regs);
    regs.set(.pci_config, regs_mod.PciConfig, "retry_fix_enable", true);

    regs.put(.phy_test, regs_mod.PhyTest.analog_access);
    chip.radio_revision = readRadioRevision(regs);
    chip.radio_revision_assumed = chip.radio_revision == 0;
    if (chip.radio_revision_assumed) chip.radio_revision = RADIO_REVISION_ASSUMED;

    // The store's size, as the bus block reports it. A part attached by
    // PCI Express reports none and is trusted; anything but sixteen
    // kilobits otherwise is a store this driver has no layout for.
    switch (regs.get(.pci_config, regs_mod.PciConfig).eeprom_size) {
        .kbit16 => {},
        .kbit4 => if (!chip.isPcie()) {
            log.fail(name, "the calibration store's size is not one this driver reads");
            return false;
        },
        .kbit8, .failed => {
            log.fail(name, "the calibration store's size is not one this driver reads");
            return false;
        },
    }

    chip.store = eeprom.read(regs) catch |err| {
        log.begin(name, .bad);
        out.text("the calibration store ");
        out.text(switch (err) {
            error.Unreadable => "does not answer",
            error.Version => "is older than this driver reads",
            error.Checksum => "does not add up",
            error.Address => "holds no station address",
        });
        log.end();
        return false;
    };
    // What the reference sets for these parts whatever the store says:
    // 11b on, turbo off.
    chip.store.b_mode = true;
    chip.store.turbo2_disable = true;
    chip.store.turbo5_disable = true;

    chip.mac = chip.store.mac;
    nic.mac = chip.mac;

    device.chip = chip;
    device.opened = true;
    keep_enabled = true;
    sayIdentity(&device.chip.?);
    return true;
}

/// The radio's revision byte, read through the baseband the way the
/// reference does: a select, eight strobes, then the byte it hands back.
fn readRadioRevision(regs: Regs) u8 {
    regs.write(.phy_bank2, RADIO_REVISION_SELECT);
    for (0..RADIO_REVISION_STROBES) |_| regs.write(.phy_radio_revision_strobe, RADIO_REVISION_STROBE);
    return family.radioRevision(regs.get(.phy_radio_revision, regs_mod.PhyRadioRevision).value);
}

fn sayIdentity(chip: *const reset.Chip) void {
    log.begin(name, .key);
    out.text(chip.version.spell());
    out.text(" rev ");
    out.decimal(chip.revision);
    out.text(", radio 0x");
    out.hex(chip.radio_revision, 2);
    if (chip.radio_revision_assumed) out.text(" assumed, the analog part reported none");
    out.text(", store ");
    out.decimal(chip.store.version.major());
    out.text(".");
    out.decimal(chip.store.version.minor());
    out.text(", mac ");
    const spelled = lib.mac.text(chip.mac);
    out.text(&spelled);
    out.text(", domain 0x");
    out.hex(chip.store.regulatory_domain, 4);
    if (chip.store.capabilities.aes_disabled) out.text(", software cipher only");
    if (chip.store.rf_kill) out.text(", kill switch wired");
    log.end();
    log.begin(name, .key);
    out.text("EEPROM map=");
    out.decimal(chip.store.map);
    out.text(" calibration a/b/g=");
    for (chip.store.calibration_modes) |present| out.decimal(@intFromBool(present));
    out.text(" curves=0x");
    out.hex(chip.store.power_cal_start, 3);
    out.text(" checked-end=0x");
    out.hex(chip.store.checked_end, 3);
    log.end();
}

/// Give the radio its chains, tune it to the first channel, and let it
/// listen. The station above hops from here.
pub fn start(nic: *NicDev) bool {
    if (!device.opened or device.started or device.dma_unsafe or device.gone) return false;

    if (!buildRings()) {
        log.fail(name, "cannot lay out the descriptor chains");
        return false;
    }
    device.started = true;
    if (!tune(nic, .{ .number = 1 })) {
        device.started = false;
        return false;
    }
    // Before the line is armed: a device left delivering messages asserts
    // no pin, and this system routes pins.
    if (pci.useIntx(nic.location)) {
        log.note(name, "the card was set to message interrupts; turned back to its pin");
    }
    pci.enableInterrupt(nic.location);
    sayListening();

    // Reported exactly once, so a hook nobody has taken yet is a report
    // made to nobody and a radio that never hops off the channel it was
    // first tuned to. Silence would look like a quiet band.
    if (dev_mod.radio_up) |up| {
        up(nic);
    } else {
        log.warn(name, "nothing was listening for the radio coming up; it will not scan");
    }
    return true;
}

/// What the radio is doing once it is listening.
///
/// The kill switch is the thing worth saying: a silenced radio hears
/// nothing and says nothing, which is exactly what a radio somewhere with
/// no network in earshot does, and without this the two cannot be told
/// apart from a log. Said here rather than with the identity because the
/// pin is not an input until the first full reset has wired it.
fn sayListening() void {
    const chip = if (device.chip) |*c| c else return;
    if (!chip.store.rf_kill) return;

    const silenced = reset.killed(chip);
    log.begin(name, if (silenced) .warn else .dim);
    out.text(if (silenced)
        "the kill switch is silencing the radio; it will hear nothing"
    else
        "the kill switch is clear");
    log.end();
}

pub fn stop(_: *NicDev) void {
    if (!device.opened) return;
    if (device.started or device.dma_unsafe or device.arena.at != null) {
        if (txUsed() != 0) sayTxDescriptor(device.tx_reap.at);
        device.started = false;
        // All-ones MMIO can mean an inaccessible bus, not proven DMA shutdown.
        var quiescent = false;
        if (device.chip) |*chip| {
            if (!device.gone) {
                quiescent = quiet(chip.regs);
                if (quiescent) reset.sleep(chip.regs);
            }
        }
        device.dma_unsafe = !quiescent;
        if (quiescent) {
            device.arena.release();
            device.channel = null;
            device.asked = null;
        } else {
            // The memory is the radio's until the radio says otherwise. Handed
            // back while an engine is still walking it, it becomes somebody
            // else's memory with a bus master writing into it. Left held, it
            // is one run of device memory for the rest of the machine's life,
            // which is the cheaper of the two and the one that cannot corrupt
            // whatever is given it next.
            log.warn(name, "the radio would not stop; its descriptor memory is kept rather than handed back");
        }
    }

    // The window goes back whatever became of the engines. It is not memory
    // a bus master writes into -- that is the run above, and the only reason
    // anything is kept -- so a radio left running is no reason to hold a
    // mapping: it is this process's view of the card's registers and
    // nothing else's, and a mapping no driver remembers is lost for the
    // whole of the run.
    closeAperture();
}

/// Give the register window back, and the chip's own copy of it with it.
fn closeAperture() void {
    const base = device.aperture orelse return;
    sys.shmUnmap(@volatileCast(base));
    device.aperture = null;
    // The chip holds a copy of the same window, and a register written
    // through a mapping nobody holds is a fault rather than a setting.
    // Everything a caller asks of a chip it no longer has is answered by
    // the absence of one.
    device.chip = null;
}

/// Silence the radio and let go of every address it holds, answering
/// whether the engines actually stopped.
///
/// Ordered so no register still names memory that is about to be handed
/// back: the causes are masked, the engines stopped, and only then is the
/// chain pointer cleared.
fn quiet(regs: Regs) bool {
    // Interrupt masks do not stop PCU-generated responses.
    regs.set(.diagnostics, regs_mod.Diagnostics, "ack_disable", true);
    regs.set(.diagnostics, regs_mod.Diagnostics, "cts_disable", true);
    listenFor(regs, .{});
    regs.flush(.interrupt_status_clearing);
    const sending = stopTransmit(regs);
    const listening = stopReceive(regs);
    if (listening) {
        regs.write(.rx_pointer, 0);
        regs.flush(.rx_pointer);
    }
    const policy = regs.get(.diagnostics, regs_mod.Diagnostics);
    return sending and listening and policy.ack_disable and policy.cts_disable;
}

// ---------------------------------------------------------------------------
// Tuning and receiving
// ---------------------------------------------------------------------------

/// Tune to a channel: the whole reset, with the protocol unit's timers
/// kept after the first, then receive again.
/// A retune that could not be made: the radio is where it was, and the
/// memory it may still be walking stays its own.
///
/// Not the end of the interface. A hop happens five times a second, and a
/// wait that ran out on one of them says nothing about the next; retiring
/// the radio on the first would leave a machine that heard everything a
/// moment ago hearing nothing for the rest of the boot, with one line to
/// explain it. Transmission is held off until a later attempt gets both
/// engines stopped, which is what makes the memory safe again.
var said_unmoved = false;

fn unmoved(why: []const u8) bool {
    device.dma_unsafe = true;
    if (!said_unmoved) {
        said_unmoved = true;
        log.begin(name, .warn);
        out.text(why);
        out.text(", so the radio stays on the channel it is on and keeps the memory it was given. It will be asked again");
        log.end();
    }
    return false;
}

/// The longest a retune has taken, in microseconds. A dwell is time spent
/// listening and a retune is not part of it, so a retune that grew to a
/// large part of one is a sweep hearing every other beacon.
var slowest_tune: u32 = 0;

pub fn tune(nic: *NicDev, channel: wifi.Channel) bool {
    const began = sys.clockMicros();
    defer {
        const took = sys.clockMicros() - began;
        if (took > slowest_tune) slowest_tune = @intCast(@min(took, std.math.maxInt(u32)));
    }
    return tuneTo(nic, channel);
}

fn tuneTo(_: *NicDev, channel: wifi.Channel) bool {
    if (!device.started or device.gone) return false;
    const chip: *reset.Chip = if (device.chip) |*c| c else return false;
    const megahertz = channel.megahertz() orelse return false;
    // Before anything that can fail: what a later repair tunes back to.
    device.asked = channel;
    if (!reset.wake(chip.regs)) return unmoved("the radio would not wake");

    const abandoned = txUsed();
    if (!quiet(chip.regs)) {
        // Once, beside the warning it belongs to. A radio the repair keeps
        // failing to put right is asked again five times a second, and a
        // queue dump on each of those is the whole log.
        if (!said_unmoved) {
            if (device.nic) |nic| sayUnanswered(nic);
        }
        return unmoved("the engines would not stop");
    }
    // Both stopped, so whatever a earlier attempt left running has since
    // been brought to a halt and the memory is the service's again.
    device.dma_unsafe = false;
    said_unmoved = false;
    if (device.nic) |nic| nic.stats.tx_failed += abandoned;
    reset.forgetChannel(chip);
    const kind: reset.Kind = if (device.channel == null) .power_on else .channel_change;
    reset.reset(chip, megahertz, kind) catch |err| {
        device.dma_unsafe = !quiet(chip.regs);
        device.channel = null;
        log.begin(name, .bad);
        out.text("channel ");
        out.decimal(channel.number);
        out.text(": ");
        out.text(switch (err) {
            error.Asleep => "the radio would not wake",
            error.ChipReset => "the reset did not complete",
            error.Synth => "the synthesizer refused the frequency",
            error.RadioPolicy => "crypto bypass/TX inhibit did not hold; receiver not started",
        });
        log.end();
        return false;
    };
    device.channel = channel;
    device.rx_stopped_for = 0;
    if (device.nic) |nic| nic.radio_channel = channel.number;

    rebuildReceive();
    if (!startReceive(chip.regs)) {
        device.dma_unsafe = !quiet(chip.regs);
        device.channel = null;
        return false;
    }
    startTransmit(chip.regs);
    listenFor(chip.regs, WANTED);
    return true;
}

/// The causes this driver acts on, and so the only ones it asks to be woken
/// for. Every one of them is answered in `irq`.
const WANTED = regs_mod.Interrupts{
    .rx_ok = true,
    .rx_descriptor = true,
    .rx_error = true,
    .rx_overrun = true,
    .rx_end_of_list = true,
    .bus_error = true,
    // Frames the baseband heard and could not make sense of. Not asked
    // for by a driver that only wants traffic, and asked for here because
    // it is the one thing that separates a receiver hearing nothing at
    // all from one hearing a band it cannot decode: a radio counting
    // these is a radio whose analog path reaches its demodulator.
    .rx_phy_error = true,
    .tx_ok = true,
    .tx_error = true,
    // A queue that reached the end of the chain it was walking, and a
    // frame the hardware started putting on the air before enough of it
    // had arrived. Both are things the service can put right, and neither
    // is visible any other way: a stalled queue looks like a cell that
    // stopped answering, and an underrun looks like a frame the air ate.
    .tx_end_of_list = true,
    .tx_underrun = true,
};

/// How much of a frame the hardware waits for before asking for the air,
/// in units of sixty-four bytes.
///
/// Raised a rung whenever it starts one it cannot finish. Every rung costs
/// latency, so it starts at the lowest and climbs only as far as it has
/// to, which is the reference's own ladder. The ceiling is the longest
/// frame this radio sends, past which there is nothing left to wait for,
/// or the widest the field holds, whichever comes first.
const TRIGGER_CEILING: u6 = @min(SLAB / 64 + 1, std.math.maxInt(u6));

/// Ask the radio to raise its line for exactly `causes`, and for nothing if
/// there are none.
///
/// Two registers, and both of them matter. The mask says which causes may
/// raise the line at all; the enable is a gate in front of it, and a gate in
/// front of nothing stays shut for ever. A card whose mask is clear receives
/// perfectly well and says nothing about it: frames land in the chain by
/// themselves, the chain fills, and nothing ever comes to read it, because
/// being told is what the line is for.
///
/// Shut before either is written and opened after, which is the order the
/// vendor's own driver uses: a cause arriving between the two writes would
/// be raised against a mask half rewritten.
fn listenFor(regs: Regs, causes: regs_mod.Interrupts) void {
    regs.put(.interrupt_enable, regs_mod.InterruptEnable{});
    regs.flush(.interrupt_enable);
    // A transmit cause asked for here is still silent until the queue it
    // belongs to is named in the secondary mask. The primary word says
    // what kind of news is wanted; these say whose.
    const ours: u10 = @as(u10, 1) << QUEUE;
    regs.put(.interrupt_mask_0, regs_mod.InterruptsS0{ .tx_ok = if (causes.tx_ok) ours else 0 });
    regs.put(.interrupt_mask_1, regs_mod.InterruptsS1{
        .tx_error = if (causes.tx_error) ours else 0,
        .tx_end_of_list = if (causes.tx_end_of_list) ours else 0,
    });
    var secondary = regs.get(.interrupt_mask_2, regs_mod.InterruptsS2);
    secondary.queue_underrun = if (causes.tx_underrun) ours else 0;
    regs.put(.interrupt_mask_2, secondary);

    regs.put(.interrupt_mask, causes);
    if (!causes.any()) return;
    regs.put(.interrupt_enable, regs_mod.InterruptEnable{ .enabled = true });
    regs.flush(.interrupt_enable);
}

/// Say, once, when the radio has been listening and its line has never
/// delivered anything.
///
/// Three faults look identical from outside, and this is everything needed
/// to tell them apart. A mask that reads back empty is a write the chip did
/// not take, and nothing will ever raise the line. A mask that took, with
/// causes standing in the status register, is a radio raising an interrupt
/// that does not arrive here, which is a question about how the line is
/// routed rather than about the radio. A mask that took with nothing
/// standing is a radio that genuinely has nothing to say, and then the fault
/// is in front of the baseband rather than behind it.
///
/// The pin and the decode are said beside them because a card that asserts
/// correctly and is told not to, or is routed to a line nobody waits on,
/// answers the second case and is not the radio's doing either.
pub fn sayIfUnheard(nic: *NicDev) void {
    if (said_unheard or !device.started or device.gone) return;
    said_unheard = true;
    const woken = nic.irq_count -| since.woken;

    const chip: *reset.Chip = if (device.chip) |*c| c else return;

    // What a sweep of the band came to, whether or not anything woke this
    // service. A radio that is woken thousands of times and hands up no
    // frame is as much a fault as one that is never woken at all, and it
    // is a different one: the first is hearing a band it cannot make sense
    // of, the second is hearing nothing.
    log.begin(name, if (woken == 0) .warn else .dim);
    out.text("a sweep of the band: woken ");
    out.decimal(@intCast(nic.irq_count -| since.woken));
    out.text(" times, ");
    out.decimal(phy_errors);
    out.text(" of them frames it could not decode, ");
    out.decimal(@intCast(nic.stats.rx_pkts -| since.handed_up));
    out.text(" handed up, ");
    out.decimal(@intCast(nic.stats.rx_dropped -| since.dropped));
    out.text(" dropped");
    const split = givenUpByModulation();
    out.text(" (");
    out.decimal(split.ofdm);
    out.text(" on ofdm, ");
    out.decimal(split.cck);
    out.text(" on cck)");
    if (commonestGivingUp()) |common| {
        out.text("; it gave up most often for ");
        // The silicon has codes this build does not name, and one of those
        // is still worth reporting by its number rather than not at all.
        if (std.enums.tagName(family.PhyError, common.why)) |named| {
            out.text(named);
        } else {
            out.text("reason 0x");
            out.hex(@backingInt(common.why), 2);
        }
        out.text(", ");
        out.decimal(common.times);
        out.text(" times");
    }
    log.end();

    sayReceivePath(chip, .dim);
    if (woken != 0) return;

    const regs = chip.regs;
    const command = pci.readCommand(nic.location);

    log.begin(name, .warn);
    out.text("listening and never woken: mask 0x");
    out.hex(@as(u32, @bitCast(regs.get(.interrupt_mask, regs_mod.Interrupts))), 8);
    out.text(", enabled ");
    out.text(if (regs.get(.interrupt_enable, regs_mod.InterruptEnable).enabled) "yes" else "no");
    out.text(", standing 0x");
    // The status that does not clear on reading, so this cannot take a
    // cause the handler is owed.
    out.hex(@as(u32, @bitCast(regs.get(.interrupt_status, regs_mod.Interrupts))), 8);
    out.text(", pin ");
    out.text(@tagName(pci.interruptPin(nic.location)));
    if (command.interrupt_disable) out.text(" told not to assert");
    out.text(", line ");
    if (nic.irq_gsi) |gsi| {
        out.decimal(gsi);
    } else {
        out.text("none");
    }
    log.end();
}

/// What the receive path is doing, said beside the interrupt plumbing when
/// nothing has woken this service.
///
/// The noise floor is the measurement that matters: it is taken through the
/// analog receive chain itself, so a plausible one is that chain working and
/// the fault being somewhere between a frame arriving and this service
/// hearing of it. One that never settled, or settled somewhere impossible,
/// is a receive chain that is not listening at all, and no descriptor will
/// ever complete however well the engine is set up.
///
/// The engine and where it is pointed are said next to it because those are
/// the other way a chain completes nothing: an engine that is not running,
/// or one walking descriptors that are not the ones this service reads.
fn sayReceivePath(chip: *reset.Chip, level: lib.style.Role) void {
    const regs = chip.regs;

    log.begin(name, level);
    out.text("the room it is in: noise floor ");
    out.signed(chip.noise.current);
    out.text(" dBm");
    if (chip.noise.settling) out.text(" (not settled)");

    // The reading itself, beside what is done with it. A floor settles
    // only out of readings inside the plausible band, and one outside it
    // starts the window over, so a floor that never settles is a reading
    // that keeps arriving impossible: the value is the whole question and
    // the settled figure never shows it.
    out.text(", last read ");
    out.signed(reset.readNoiseFloor(regs));
    out.text(" against a ceiling of ");
    out.signed(chip.store.section(.g).noise_floor_threshold);
    out.text(", heard and not understood ");
    out.decimal(phy_errors);
    // Each of these is a wait that spent its whole patience looking at a
    // register that never changed, which is fifty milliseconds of this
    // machine doing nothing else.
    if (pace.exhausted > 0) {
        out.text(", waits that ran out ");
        out.decimal(pace.exhausted);
    }
    log.end();

    // Read back rather than assumed. Everything above says what the radio
    // was told; these say what it is holding, and a setting that did not
    // survive whatever came after it looks exactly like one that was never
    // written.
    log.begin(name, level);
    out.text("the receive path: baseband ");
    out.text(if (regs.get(.phy_active, regs_mod.PhyActive).enable) "active" else "idle");
    out.text(", accepting 0x");
    out.hex(@as(u32, @bitCast(regs.get(.rx_filter, regs_mod.RxFilter))), 4);
    out.text(", slowest retune ");
    out.decimal(slowest_tune);
    out.text(" us, started again ");
    out.decimal(rx_restarts);
    out.text(" times and reset over ");
    out.decimal(rx_repairs);
    out.text(" times, engine ");
    out.text(if (regs.get(.control, regs_mod.Control).rx_enable) "running" else "stopped");
    out.text(", walking 0x");
    out.hex(regs.read(.rx_pointer), 8);
    out.text(" of 0x");
    out.hex(Chain.addressOf(chainBase("rx_desc") orelse return, 0), 8);
    log.end();
}

/// What the receiver is doing, said because something went wrong.
///
/// The same account the sweep report carries, at the level a fault is
/// read at: a join that ended without a word from the cell is answered
/// either by a receiver that stopped or by one that is running and
/// hearing nothing, and those are not the same fault.
pub fn sayReceiver(_: *NicDev) void {
    if (!device.started or device.gone) return;
    const chip: *reset.Chip = if (device.chip) |*c| c else return;
    sayReceivePath(chip, .warn);
}

var said_unheard = false;

/// What a sweep is measured against: the counters as they stood when the
/// radio was last told something new. A report covering the whole life of
/// the interface would be mostly about whatever it was doing before the
/// change that prompted a fresh look, which is the opposite of the
/// question being asked.
const Since = struct { woken: u64 = 0, handed_up: u64 = 0, dropped: u64 = 0 };
var since = Since{};

/// Look again, and measure from here.
///
/// Called when the radio is told something new, because everything
/// counted until then was about the radio it used to be: a channel it was
/// not listening on is not evidence about the one it is.
pub fn watchAgain(nic: *NicDev) void {
    said_unheard = false;
    phy_errors = 0;
    rx_restarts = 0;
    rx_repairs = 0;
    slowest_tune = 0;
    given_up = @splat(0);
    since_judged = .{};
    since = .{
        .woken = nic.irq_count,
        .handed_up = nic.stats.rx_pkts,
        .dropped = nic.stats.rx_dropped,
    };
}

/// Frames the baseband heard and could not decode. Counted rather than
/// acted on: nothing can be done with one, and the count is the proof that
/// the analog path reaches the demodulator at all.
var phy_errors: usize = 0;

/// How often the baseband gave up for each reason, by the code it gives.
///
/// Which reason dominates is what a radio failing every frame has to say
/// for itself: the codes come in an OFDM family and a CCK one, so a radio
/// failing all of one and none of the other is misconfigured for that
/// modulation, and one failing both the same way is not listening to the
/// right thing at all.
var given_up: [GIVEN_UP_CODES]u32 = @splat(0);

/// What the two demodulators have given up on since the last judgement.
///
/// Kept apart from the tally above, which is a running total for the
/// report and saturates in the end. What the adaptation asks is what a
/// dwell came to, and a total that has stopped counting answers that with
/// nothing however loud the room is: a radio in sustained interference
/// would read as quiet and be made more willing to hear it, not less.
var since_judged: Modulations = .{};

/// When the counts above were last judged, which is what turns them into
/// rates.
var last_judged_us: u64 = 0;

/// The codes the silicon uses fit in six bits; anything wider than the
/// list this build names is still counted under its own number.
const GIVEN_UP_CODES = 64;

/// What a period of listening came to, and what to do about it.
///
/// The baseband decides for itself when a signal has begun, and one too
/// willing to decide finds signals in noise: it starts, fails on the
/// timing, and says so, often enough that a real frame arriving in the
/// middle has nothing listening for it. So how hard it is to convince is
/// raised while it is giving up too often and lowered when it is not,
/// and the counts it is judged on are the ones it reported itself.
pub fn adapt(nic: *NicDev) void {
    const chip: *reset.Chip = if (device.chip) |*c| c else return;
    if (!device.started or device.gone) return;

    keepReceiving(nic, chip);

    const dwell = since_judged;
    since_judged = .{};
    const now = sys.clockMicros();
    // The first judgement has nothing to measure from.
    const elapsed = if (last_judged_us == 0) 0 else (now -% last_judged_us) / 1000;
    const ms: u32 = @intCast(@min(elapsed, std.math.maxInt(u32)));
    last_judged_us = now;
    if (chip.immunity.heard(chip.regs, ms, dwell.ofdm, dwell.cck)) sayImmunity(chip);
}

/// How many looks in a row have to find the engine stopped before the
/// radio resets itself over it. One can catch the hardware between a
/// frame and the descriptor that records it; two, a fifth of a second
/// apart, cannot.
const STOPPED_LOOKS = 2;

/// Keep the radio hearing, which is the radio's own business and nobody
/// else's.
///
/// The line this radio is on is shared and edge triggered, and an edge
/// raised while the line is already asserted is an edge nobody sees. A
/// lost one used to cost nothing: the chain was a circle, so the hardware
/// carried on and the reaping merely ran late. With a run that ends where
/// the service's descriptors begin it costs everything, because the
/// hardware stops at the end and only the reaping puts it back to work.
///
/// Three things can be wrong, and each has one repair:
///
/// The run ended and nobody reaped it. A finished descriptor nobody has
/// taken says so and can say nothing else, because an interrupt that
/// arrived would have taken it. The reaping puts it right, engine and
/// all.
///
/// The engine stopped without finishing anything: an overrun it gave up
/// on, or a stop that did not take. Where it stopped is written down
/// nowhere, so there is no walk to resume and no descriptor to point it
/// at, and pointing it at one anyway is how a healthy engine gets dragged
/// back to the beginning. The only honest repair is the whole one.
///
/// The descriptor memory is not the service's to read. Nothing short of
/// the whole reset makes it so.
///
/// The whole repair is a tune to the channel the radio was asked for, and
/// it is here rather than in the station because a receiver's health is
/// not a thing a sweep should be quietly providing: a station that joins
/// a network stops sweeping and would otherwise stay deaf for good the
/// first time one of these went wrong.
fn keepReceiving(nic: *NicDev, chip: *reset.Chip) void {
    if (device.dma_unsafe or device.channel == null) return repair(nic);

    const rings = chains() orelse return;
    if (rings.rx_desc[device.rx_next.at].receiveFinished()) {
        device.rx_stopped_for = 0;
        reapRx(nic, chip);
        return;
    }

    if (chip.regs.get(.control, regs_mod.Control).rx_enable) {
        device.rx_stopped_for = 0;
        return;
    }
    device.rx_stopped_for +|= 1;
    if (device.rx_stopped_for >= STOPPED_LOOKS) repair(nic);
}

/// The least time between two repairs. A repair is a reset, and a reset
/// spends its patience waiting on engines to stop: a radio that is really
/// broken would otherwise spend half of every dwell on one, and so would
/// a healthy radio this ever reads wrongly. Well inside how long a
/// station waits before it decides its cell has gone quiet.
const REPAIR_INTERVAL_MICROS: u64 = 1_000_000;

/// How long the radio rests afterwards, as a multiple of what the repair
/// itself cost. A reset whose waits run out takes hundreds of milliseconds,
/// and one dated from before it began would come round again while the
/// machine was still paying for the last. With this, repairing can never
/// take more than a fifth of the machine, however slowly a reset goes.
const REPAIR_REST: u64 = 4;

/// Put the radio back on the channel it was asked for, from a reset.
fn repair(nic: *NicDev) void {
    const on = device.asked orelse return;
    const began = sys.clockMicros();
    if (began < device.repair_after) return;
    device.rx_stopped_for = 0;
    if (tune(nic, on)) rx_repairs +|= 1;
    const ended = sys.clockMicros();
    device.repair_after = ended + @max(REPAIR_INTERVAL_MICROS, (ended - began) * REPAIR_REST);
}

/// Failures split by which demodulator gave up. The two fail separately
/// and are made harder to convince separately, and a radio failing all of
/// one and none of the other is not configured for that modulation at
/// all.
const Modulations = struct { ofdm: u32 = 0, cck: u32 = 0 };

/// The tally split that way, for the report.
fn givenUpByModulation() Modulations {
    var totals = Modulations{};
    for (given_up, 0..) |times, code| {
        if (times == 0) continue;
        switch (family.modulationOf(@fromBackingInt(@intCast(@as(u8, @intCast(code)))))) {
            .ofdm => totals.ofdm +|= times,
            .cck => totals.cck +|= times,
            .either => {},
        }
    }
    return totals;
}

fn sayImmunity(chip: *const reset.Chip) void {
    // Kept rather than gated behind asking for debug: a radio that had to
    // be made harder to convince is a room worth knowing about.
    log.begin(name, .value);
    const at = chip.immunity.rungs();
    out.text("harder to convince: noise ");
    out.decimal(at.noise);
    out.text(", spur ");
    out.decimal(at.spur);
    out.text(", first step ");
    out.decimal(at.firstep);
    log.end();
}

/// Frames heard and thrown away for a reason other than the baseband
/// failing to read them, split by what was wrong with each. The four
/// kinds are four different faults: a frame the air damaged, one the
/// cipher could not open, one whose integrity code did not check out, and
/// one naming a key this station does not hold. A count of "dropped"
/// alone cannot tell a noisy room from a wrong key.
var rx_crc: u32 = 0;
var rx_decrypt: u32 = 0;
var rx_mic: u32 = 0;
var rx_key_miss: u32 = 0;
/// And frames that were intact and still not worth handing up: the wrong
/// length, or a piece of one this system does not put back together.
var dropped_shape: u32 = 0;

/// Unpredictable bytes, gathered from what the radio hears. The band is
/// full of things this machine did not arrange, and a frame the baseband
/// could not decode is nothing but those.
var noise = lib.entropy.Pool{};

/// Stir one reception in: how it measured, when it landed, and what it
/// amounted to. Only until the pool has had enough, because past that
/// point the hashing is work with nothing to show for it.
fn stirFrom(report: anytype, heard: []const u8) void {
    if (noise.ready()) return;
    var words: [8]u8 = undefined;
    std.mem.writeInt(u32, words[0..4], @bitCast(report.status0), .little);
    std.mem.writeInt(u32, words[4..8], @bitCast(report.status1), .little);
    noise.stir(&words);
    noise.stir(heard);
}

/// Bytes nothing here can predict, or false while too little has been
/// heard to say that honestly.
pub fn draw(_: *NicDev, into: []u8) bool {
    return noise.draw(into);
}

/// What became of everything this radio tried to send. Asked where
/// something sent went unanswered, because the first question then is
/// whether it was sent at all, and the account and the registers answer
/// that between them.
pub fn sayUnanswered(nic: *NicDev) void {
    if (!device.started or device.gone) return;
    const chip: *reset.Chip = if (device.chip) |*c| c else return;
    const regs = chip.regs;

    const enabled = regs.get(.queue_enable, regs_mod.QueueMask).queues;
    const held = regs.get(.queue_disable, regs_mod.QueueMask).queues;
    const status: regs_mod.QueueStatus = @bitCast(regs.readAt(regs_mod.queueStatus(QUEUE)));

    // Always said, never dimmed: this is asked for where something has
    // already gone wrong, and a line that reports the fault only when the
    // fault is of one particular kind is a line that is missing exactly
    // when it is wanted.
    log.begin(name, .warn);
    out.text("what it sent: ");
    out.decimal(@intCast(nic.stats.tx_pkts));
    out.text(" went, ");
    out.decimal(@intCast(nic.stats.tx_failed));
    out.text(" did not, ");
    out.decimal(txUsed());
    out.text(" still in the queue");
    if (commonestUnsent()) |common| {
        out.text("; most often ");
        out.text(std.enums.tagName(family.Failure, common.why) orelse "of no stated kind");
        out.text(", ");
        out.decimal(common.times);
        out.text(" times");
    }

    // The registers, because a queue that is held still or was never
    // pointed anywhere is a different fault from one that sent and was
    // not answered.
    out.text(". The queue is ");
    out.text(if (enabled & (@as(u10, 1) << QUEUE) != 0) "running" else "idle");
    if (held & (@as(u10, 1) << QUEUE) != 0) out.text(", and held still");
    out.text(", pointed at ");
    out.hex(regs.readAt(regs_mod.txPointer(QUEUE)), 8);
    out.text(", with ");
    out.decimal(status.pending_frames);
    out.text(" frames pending");
    log.end();

    // Snapshot before reaping: a descriptor the hardware has finished with
    // and nobody has taken is a different fault from one it never
    // started. Never the frame's own bytes, and never a key.
    if (txUsed() != 0) sayTxDescriptor(device.tx_reap.at);

    log.begin(name, .warn);
    out.text("what it heard: ");
    out.decimal(@intCast(nic.stats.rx_pkts));
    out.text(" frames taken and ");
    out.decimal(@intCast(nic.stats.rx_dropped));
    out.text(" dropped, ");
    // A frame the baseband could not decode was never a frame; one dropped
    // for any other reason was, and each kind is a different thing to be
    // losing.
    out.decimal(phy_errors);
    out.text(" of the drops being frames it could not decode, ");
    out.decimal(rx_crc);
    out.text(" damaged in the air");
    log.end();

    // Its own line, because the ring keeps a line and cuts what runs over,
    // and these four are the ones a key exchange that went wrong shows up
    // in: an account cut before them says nothing about the fault it was
    // written for.
    log.begin(name, .warn);
    out.text("what it could not open: ");
    out.decimal(rx_decrypt);
    out.text(" deciphered wrongly, ");
    out.decimal(rx_mic);
    out.text(" whose integrity code did not check out, ");
    out.decimal(rx_key_miss);
    out.text(" naming a key it does not hold and ");
    out.decimal(dropped_shape);
    out.text(" the wrong shape");
    log.end();
}

/// The oldest frame the service is still waiting on, as the hardware and
/// the ring have it.
///
/// Three things separate the ways a queue stops. A descriptor the hardware
/// has finished with is one nobody reaped; one it has not finished with,
/// on a queue that is idle, is one it never started; and a descriptor
/// whose link names nothing is the end of a chain the queue may have
/// walked off. The frame's own bytes are never said, and neither is a key.
fn sayTxDescriptor(slot: usize) void {
    const rings = chains() orelse return;
    const desc: *const volatile Desc = &rings.tx_desc[slot];
    const done = desc.sendFinished();
    dma.consume();

    log.begin(name, .warn);
    out.text("the frame it is waiting on is in slot ");
    out.decimal(slot);
    out.text(if (device.tx_active == slot) ", which the queue was pointed at" else ", which is not where the queue was pointed");
    out.text(if (done) ", and the hardware has finished with it" else ", and the hardware has not finished with it");
    out.text(". It names ");
    if (desc.link == 0) out.text("nothing after it") else {
        out.text("0x");
        out.hex(desc.link, 8);
        out.text(" after it");
    }
    out.text(", and reports 0x");
    out.hex(desc.body.tx.status0, 8);
    out.byte(' ');
    out.hex(desc.body.tx.status1, 8);

    // What the frame was asked to be, which says whether the fault is in
    // what was written or in what became of it.
    const control: family.TxControl1 = @bitCast(desc.body.tx.control1);
    const frame = rings.tx_buffer[slot][0..@min(control.buffer_length, SLAB)];
    if (lib.ieee80211.Header.parse(frame)) |head| {
        out.text(". It is a ");
        out.text(@tagName(head.control.kind));
        out.text(" frame, number ");
        out.decimal(head.sequence.sequence);
        out.text(", addressed to ");
        out.text(&lib.mac.text(head.addr1));
    }
    log.end();
}

/// How frames failed to leave, by kind. A station that cannot get a word
/// in says which way it is failing rather than only that it is.
var unsent = std.enums.EnumArray(family.Failure, u32).initFill(0);

fn noteUnsent(why: family.Failure) void {
    unsent.getPtr(why).* +|= 1;
}

/// A kind of failure and how often it has been met.
const Unsent = struct { why: family.Failure, times: u32 };

/// The kind of failure the radio meets most often, if it has met any.
fn commonestUnsent() ?Unsent {
    var worst: ?Unsent = null;
    for (std.enums.values(family.Failure)) |why| {
        const times = unsent.get(why);
        if (times == 0) continue;
        if (worst == null or times > worst.?.times) worst = .{ .why = why, .times = times };
    }
    return worst;
}

fn noteGivenUp(why: family.PhyError) void {
    const code = @backingInt(why);
    if (code < GIVEN_UP_CODES) given_up[code] +|= 1;
    switch (family.modulationOf(why)) {
        .ofdm => since_judged.ofdm +|= 1,
        .cck => since_judged.cck +|= 1,
        .either => {},
    }
}

/// The reason the baseband gave most often, and how many times.
fn commonestGivingUp() ?struct { why: family.PhyError, times: u32 } {
    var best: usize = 0;
    var most: u32 = 0;
    for (given_up, 0..) |times, code| {
        if (times <= most) continue;
        most = times;
        best = code;
    }
    if (most == 0) return null;
    return .{ .why = @fromBackingInt(@intCast(@as(u8, @intCast(best)))), .times = most };
}

/// The channel the radio is on.
pub fn tuned(_: *NicDev) ?wifi.Channel {
    return device.channel;
}

/// The periodic calibration: I/Q on a short call, the noise floor too on
/// a long one.
pub fn calibrate(nic: *NicDev, long: bool) void {
    if (!device.started or device.gone) return;
    const chip: *reset.Chip = if (device.chip) |*c| c else return;
    // A completion interrupt may precede TXE becoming idle. The existing
    // maintenance tick retries that handoff without recycling a live slot.
    reapTx(nic);
    resumeTransmit(chip);
    reset.calibrate(chip, long);
}

/// The ceiling on everything this radio transmits, from the regulatory
/// plan. Applied now, so a plan changed while the radio is running is a
/// plan the next frame goes out under.
pub fn setPower(nic: *NicDev, half_dbm: u6) void {
    const chip: *reset.Chip = if (device.chip) |*c| c else return;
    if (chip.self_power == half_dbm) return;
    chip.self_power = half_dbm;
    // Reprogram only after quiescence, never beneath an in-flight retry.
    if (device.started and !device.gone) {
        if (device.channel) |channel| _ = tune(nic, channel);
    }
}

/// Give the whole receive run back to the radio, from the start.
///
/// A reset stops the engine wherever it was, and the descriptors it had
/// already filled hold frames from a channel this radio has left. Started
/// again at the old cursor the hardware would write over those before
/// anybody read them, and a frame that spanned two of them would have its
/// tail read as a whole frame of its own. So the run is built again from
/// nothing: what was heard on the channel just left is not what anybody
/// asked for.
fn rebuildReceive() void {
    const rings = chains() orelse return;
    device.rx_next = .{};
    device.rx_spanning = false;
    for (0..RING_SLOTS) |slot| armReceive(rings, slot);
    dma.publish();
}

/// Point the radio at the chain and let the protocol unit pass frames:
/// beacons and probe responses for the scan, and everything addressed
/// here or to everyone.
fn startReceive(regs: Regs) bool {
    if (chains() == null) return false;
    const permitted = if (device.chip) |*chip| chip.txPermitted() else false;
    regs.set(.diagnostics, regs_mod.Diagnostics, "ack_disable", !permitted);
    regs.set(.diagnostics, regs_mod.Diagnostics, "cts_disable", !permitted);
    const policy = regs.get(.diagnostics, regs_mod.Diagnostics);
    if (policy.ack_disable != !permitted or policy.cts_disable != !permitted or
        !policy.decrypt_disable or !policy.encrypt_disable)
    {
        regs.set(.diagnostics, regs_mod.Diagnostics, "ack_disable", true);
        regs.set(.diagnostics, regs_mod.Diagnostics, "cts_disable", true);
        log.fail(name, "the receiver was not set to answer and to leave the deciphering to this system; it stays off");
        return false;
    }
    regs.write(.rx_pointer, Chain.addressOf(chainBase("rx_desc") orelse return false, device.rx_next.at));
    dma.publish();
    regs.put(.control, regs_mod.Control{ .rx_enable = true });
    regs.set(.diagnostics, regs_mod.Diagnostics, "rx_disable", false);
    regs.put(.mib_control, regs_mod.MibControl{});
    regs.put(.rx_filter, receiveFilter());
    // Undecodable frames are asked for here and not in the filter above:
    // the protocol unit takes no bit for them, which is why one written
    // there is dropped. Both modulations this radio speaks, because either
    // failing is the same news, and a receiver hearing a band it cannot
    // make sense of is what tells it apart from a band with nothing on it.
    const errors = regs_mod.PhyErrorFilter{ .ofdm = true, .cck = true };
    regs.put(.phy_error_filter, errors);

    // One of these arrives with no frame behind it, so the engine has to be
    // willing to write nothing at all. Asking for them without this is
    // asking for a report that cannot be delivered.
    regs.set(.rx_config, regs_mod.RxConfig, "zero_length_dma", @as(u32, @bitCast(errors)) != 0);
    return true;
}

/// Set the queue up to send: one scheduler feeding one arbiter, waiting
/// its turn the way every station in a cell agrees to.
fn startTransmit(regs: Regs) void {
    if (chains() == null) return;

    // Which scheduler feeds this arbiter. One each, so a frame queued is
    // a frame this arbiter contends for.
    regs.putAt(regs_mod.dcuQueueMask(QUEUE), regs_mod.QueueMask{ .queues = @as(u10, 1) << QUEUE });
    regs.putAt(regs_mod.dcuLocalIfs(QUEUE), regs_mod.LocalIfs{
        .contention_min = CONTENTION_MIN,
        .contention_max = CONTENTION_MAX,
        .arbitration_space = ARBITRATION_SPACE,
    });
    regs.putAt(regs_mod.dcuRetryLimit(QUEUE), regs_mod.RetryLimit{
        .frame_short = FRAME_TRIES,
        .frame_long = FRAME_TRIES,
        .station_short = STATION_TRIES,
        .station_long = STATION_TRIES,
    });
    // Nothing holds the medium for a stretch: a frame at a time, released
    // between them.
    regs.putAt(regs_mod.dcuChannelTime(QUEUE), regs_mod.ChannelTime{});
    regs.putAt(regs_mod.queueMisc(QUEUE), regs_mod.QueueMisc{
        .scheduling = .as_soon_as_possible,
        .early_termination = true,
    });
    regs.putAt(regs_mod.dcuMisc(QUEUE), regs_mod.DcuMisc{ .wait_for_fragment = true });
}

/// Stop the queue and let go of whatever the service was still holding
/// room for, answering whether it stopped.
fn stopTransmit(regs: Regs) bool {
    regs.holdQueues(@as(u10, 1) << QUEUE);
    // Keep TXD asserted and the software ownership ledger on failure.
    if (!pace.looking(regs, txIdle, TX_STOP_MICROS) and !endInFlight(regs)) return false;
    regs.writeAt(regs_mod.txPointer(QUEUE), 0);
    regs.flush(.queue_enable);
    regs.releaseQueues();
    device.tx_next = .{};
    device.tx_reap = .{};
    device.tx_active = null;
    device.tx_retry_at = null;
    return true;
}

/// How long a held queue has to drain: HAL ar5212StopTxDma's thousand
/// looks a hundred microseconds apart.
const TX_STOP_MICROS = 100_000;

/// End the frame the protocol unit is still sending, on the parts that
/// can: a quiet period armed for the current time unit, the channel
/// forced idle while it runs, and a millisecond for the queue to drain
/// (HAL ar5212StopTxDma; ath5k_hw_stop_tx_dma). True when it drained.
fn endInFlight(regs: Regs) bool {
    const silicon = regs.get(.silicon_revision, regs_mod.SiliconRevision);
    if (!silicon.version.quietEndsTransmit()) return false;

    // Armed for the unit the TSF is in, and armed again once if the TSF
    // crossed into the next while the two words were written.
    for (0..2) |_| {
        const now = regs_mod.QuietControl.unitOf(regs.read(.tsf_low));
        regs.put(.quiet_period, regs_mod.QuietPeriod{ .period = 100, .duration = 10 });
        regs.put(.quiet_control, regs_mod.QuietControl{ .next = now, .enable = true });
        if (regs_mod.QuietControl.unitOf(regs.read(.tsf_low)) == now) break;
    }
    regs.set(.diagnostics, regs_mod.Diagnostics, "channel_idle", true);
    pace.delay(200);
    regs.set(.quiet_control, regs_mod.QuietControl, "enable", false);
    const drained = pace.looking(regs, txIdle, 1_000);
    regs.set(.diagnostics, regs_mod.Diagnostics, "channel_idle", false);
    return drained;
}

fn txIdle(regs: Regs) bool {
    const status: regs_mod.QueueStatus = @bitCast(regs.readAt(regs_mod.queueStatus(QUEUE)));
    return family.txIdle(regs.get(.queue_enable, regs_mod.QueueMask).queues & (@as(u10, 1) << QUEUE) != 0, status.pending_frames);
}

/// What the receiver accepts. A station with no cell of its own has
/// nothing to be selective about: it is listening to a band to find out
/// what is on it, and a frame addressed elsewhere is exactly what it is
/// looking for. Once it belongs to a cell, it takes what is meant for it.
fn receiveFilter() regs_mod.RxFilter {
    // A station the cell has not yet given a number to is still finding
    // its way in, and hears everything while it does: the address is set
    // early so the hardware answers for the cell, and narrowing what it
    // listens to that early would only hide the replies it is waiting on.
    const inside = if (device.cell) |cell| cell.association != 0 else false;
    return .{
        .unicast = true,
        .multicast = true,
        .broadcast = true,
        .beacon = true,
        .promiscuous = !inside,
    };
}

/// Answer for a cell: take its traffic and acknowledge what it addresses
/// here. None to answer for nothing, which is where a station starts and
/// where it returns when it leaves.
pub fn answerFor(_: *NicDev, cell: ?dev_mod.Cell) void {
    device.cell = cell;
    const chip: *reset.Chip = if (device.chip) |*c| c else return;

    // Kept on the chip, not only in its registers: a reset writes them
    // back from here, so a retune does not drop the cell.
    chip.bssid = if (cell) |c| c.bssid else @splat(0);
    chip.association_id = if (cell) |c| c.association else 0;
    if (device.gone) return;

    chip.regs.write(.bss_id_low, std.mem.readInt(u32, chip.bssid[0..4], .little));
    chip.regs.put(.bss_id_high, regs_mod.BssIdHigh{
        .address_high = std.mem.readInt(u16, chip.bssid[4..6], .little),
        .association_id = chip.association_id,
    });
    chip.regs.put(.rx_filter, receiveFilter());
}

/// Stop the protocol unit passing frames and the engine fetching them,
/// and wait long enough for the frame in flight to land.
fn stopReceive(regs: Regs) bool {
    regs.set(.diagnostics, regs_mod.Diagnostics, "ack_disable", true);
    regs.set(.diagnostics, regs_mod.Diagnostics, "cts_disable", true);
    // Preserve spanning state while draining RXEOL; only a rebuilt chain
    // discards the previous channel's fragment history.
    regs.set(.diagnostics, regs_mod.Diagnostics, "rx_disable", true);
    regs.put(.mib_control, regs_mod.MibControl{ .freeze = true, .clear = true });
    regs.put(.rx_filter, regs_mod.RxFilter{});
    regs.put(.control, regs_mod.Control{ .rx_disable = true });
    const stopped = pace.until(regs, .control, regs_mod.Control, "rx_enable", false, pace.DEFAULT_MICROS);
    pace.delay(3000);
    const policy = regs.get(.diagnostics, regs_mod.Diagnostics);
    return stopped and policy.ack_disable and policy.cts_disable;
}

/// One interrupt delivery.
///
/// The shape of the pass is `dev.serveIrq`'s: read a cause, hold the line
/// over the work, release it, and look again. The looking again is what a
/// driver gets wrong, and on this radio more than most: the line rides the
/// falling edge, so a cause that latches while the pass is working raises
/// no second edge and is news nobody will ever be given again.
pub fn irq(nic: *NicDev) dev_mod.Pass {
    if (!device.started or device.gone) return .idle;
    return dev_mod.serveIrq(@This(), nic);
}

/// The word a card that has gone answers to every read. Not a cause, and
/// not one this driver asks for, so `cause` can say it and `service` can
/// tell it from one: an absent card has to be noticed here or it is never
/// noticed at all, because a vanished part reads as a cause nobody owns.
const ABSENT: u32 = std.math.maxInt(u32);

/// What the radio has latched, or null for nothing to service, and
/// `ABSENT` for a card that is no longer there.
///
/// Read from the status register that clears as it is read, so a cause
/// handed to `service` is one nothing else will be given -- which is why
/// the card's absence is settled first, against two words that do not
/// clear.
pub fn cause() ?regs_mod.Interrupts {
    if (!device.started or device.gone) return null;
    const chip: *reset.Chip = if (device.chip) |*c| c else return null;
    const regs = chip.regs;

    // All ones before anything else. A card that has gone answers that to
    // every read, and it is not the pending bit alone, so a test for the
    // pending bit sends it away as an interrupt that was not ours: the
    // card is then never noticed to have gone, however many times it is
    // asked. Absence is read from the raw word rather than from a
    // bitfield, because a bitfield is an interpretation and this is the
    // value that means there was nothing to interpret.
    const pending = regs.read(.interrupt_pending);
    if (pending == ABSENT) return @bitCast(ABSENT);
    if (pending != @as(u32, @bitCast(regs_mod.InterruptPending{ .pending = true }))) return null;

    const latched = regs.get(.interrupt_status_clearing, regs_mod.Interrupts);
    return if (latched.any()) latched else null;
}

/// Hold the line over the work, or release it afterwards.
///
/// The status register cleared itself on being read, so there is no cause
/// to write back: acknowledging is a matter of the gate. Held shut over
/// the pass and opened after it, which is the order the vendor's own
/// driver uses -- a cause arriving while the mask is half rewritten is
/// raised against a mask nobody meant. Opening it on the way out also
/// re-arms the masks, so a pass that changed nothing leaves the radio
/// listening for exactly what it was listening for before.
pub fn acknowledge(_: regs_mod.Interrupts, ack: dev_mod.Ack) void {
    // A card that has gone has no gate to hold: everything written to it
    // is dropped, and saying so again on the way out would re-arm a
    // receiver that is not there.
    if (device.gone) return;
    const chip: *reset.Chip = if (device.chip) |*c| c else return;
    listenFor(chip.regs, switch (ack) {
        .hold => .{},
        .release => WANTED,
    });
}

/// One pass of the radio's work, on the line.
///
/// Nothing here may wait on the part or reset anything: the line is held
/// while it runs, and on a shared line so is every neighbour's. A receiver
/// that ran off the end of its run is *named* here and put back between
/// passes, by `maintain`.
pub fn service(latched: regs_mod.Interrupts, nic: *NicDev) dev_mod.Work {
    // The word a card that has gone answers every read with. Not one of
    // the causes this driver asks for, but the only shape in which an
    // absent card says anything at all.
    if (latched.isAbsent()) {
        goneAway(nic);
        return .done;
    }
    const chip: *reset.Chip = if (device.chip) |*c| c else return .done;

    if (latched.rx_ok or latched.rx_descriptor or latched.rx_error) reapRx(nic, chip);
    if (latched.tx_ok or latched.tx_error or latched.tx_end_of_list or latched.tx_underrun) {
        reapTx(nic);
        resumeTransmit(chip);
    }
    // A frame started before enough of it had arrived. The one that
    // failed is already accounted for by its own descriptor; what this
    // asks for is that the next one waits longer.
    if (latched.tx_underrun) waitLonger(chip.regs);
    if (latched.rx_overrun) nic.stats.rx_dropped += 1;
    if (latched.rx_phy_error) phy_errors +%= 1;

    // RXEOL need not arrive with RXOK, and putting the run right means
    // stopping the engine, draining it and starting it again: a bounded
    // wait on the part and three milliseconds of sleep besides. Owed work
    // rather than work done, then -- the receiver is late by one pass of
    // the loop instead of every line behind this one being held for it.
    if (latched.rx_end_of_list) device.rx_rearm = true;

    if (latched.bus_error and !device.bus_error_said) {
        log.warn(name, "the card reported a bus error");
        device.bus_error_said = true;
    }
    // Receive takes the whole run; transmit left unreaped is owed to
    // `maintain` at `tx_retry_at`.
    return .done;
}

/// Work owed off the line: a transmit reap tried again once the queue has
/// had time to settle, and the receiver put back where it belongs.
///
/// The receiver is what `service` names as owed. Stop, drain, and only
/// restart on an armed descriptor, never over a completed frame awaiting
/// delivery. Where it cannot be done, the radio keeps the memory it was
/// given and the next hop resets the whole of it: this is a pass without a
/// receiver rather than the end of one, and retiring the interface here
/// would make one crowded moment on one channel the last thing it ever
/// heard.
pub fn maintain(nic: *NicDev, now: u64) void {
    if (!device.started or device.gone) return;
    if (device.tx_retry_at) |at| {
        if (now >= at) {
            reapTx(nic);
            if (device.chip) |*chip| resumeTransmit(chip);
        }
    }
    if (!device.rx_rearm) return;
    device.rx_rearm = false;

    const chip: *reset.Chip = if (device.chip) |*c| c else return;
    const rings = chains() orelse return;

    const stopped = stopReceive(chip.regs);
    if (stopped) reapRx(nic, chip);
    const desc: *const volatile Desc = &rings.rx_desc[device.rx_next.at];
    dma.publish();
    if (!family.rxRestartable(stopped, desc.receiveFinished()) or !startReceive(chip.regs)) {
        device.dma_unsafe = true;
        _ = unmoved("the receiver ran off the end of its run and could not be pointed back at it");
    }
}

/// How long until `maintain` tries a transmit reap again.
fn maintainDue(_: *NicDev, now: u64) ?u64 {
    if (!device.started or device.gone) return null;
    const at = device.tx_retry_at orelse return null;
    return at -| now;
}

/// The kill switch power-gates the slot: the card vanishes mid-word, and
/// everything after reads as ones. Said once, and the carrier is down.
fn goneAway(nic: *NicDev) void {
    device.gone = true;
    log.warn(name, "the radio has gone away; the kill switch, or the slot");
    dev_mod.deliverLink(nic, .{});
}

/// Service the radio with no interrupt behind it. Only the receive walk,
/// which is the one thing a missed edge would leave undone: what arrived
/// is sitting in descriptors the radio has finished with, and nothing
/// else about a delivery is needed to hand it over.
pub fn poll(nic: *NicDev) dev_mod.Work {
    if (!device.started or device.gone) return .done;
    const chip: *reset.Chip = if (device.chip) |*c| c else return .done;
    reapRx(nic, chip);
    // Transmit as well as receive: a queue stopped by a completion the
    // interrupt never reported is one this pass is the only thing that can
    // restart, and a radio that only ever reaps half its work stalls the
    // first time an edge is missed. Resuming is part of that, not a
    // separate favour the line does: a reap that frees room nobody points
    // the queue at leaves the frames standing in it.
    reapTx(nic);
    resumeTransmit(chip);
    return .done;
}

/// Take every finished receive descriptor, in the order the radio filled
/// them, and give each one back as soon as its frame has been handed
/// over. Safe to ask with nothing finished: the walk stops at the first
/// descriptor the radio still owns.
fn reapRx(nic: *NicDev, chip: *reset.Chip) void {
    const rings = chains() orelse return;

    // Bounded by the length of the run: one pass takes what the radio has
    // finished and no more, and a radio that filled the whole of it is met
    // again on the next pass rather than here.
    var reaped: usize = 0;
    for (0..RING_SLOTS) |_| {
        const slot = device.rx_next.at;
        const desc: *const volatile Desc = &rings.rx_desc[slot];
        // The ownership bit first and on its own; everything else the
        // descriptor says is read after the barrier, so no word of it can
        // be one left over from the descriptor's last use.
        if (!desc.receiveFinished()) break;
        // The end of the run, still under a running radio, is written
        // over with the next frame; it is read once the radio has moved on.
        const running = chip.regs.get(.control, regs_mod.Control).rx_enable;
        const here = Chain.addressOf(chainBase("rx_desc") orelse return, slot);
        if (!family.rxReapable(running, chip.regs.read(.rx_pointer), here)) break;
        dma.consume();
        const report = desc.received();
        if (report.status1.key_cache_miss) rx_key_miss +|= 1;
        // HAL suppresses spurious MIC errors when CRC/decrypt already failed.
        if (report.status1.check_sequence_error) {
            rx_crc +|= 1;
        } else if (report.status1.decrypt_check_error) {
            rx_decrypt +|= 1;
        } else if (report.status1.michael_error) {
            rx_mic +|= 1;
        }

        // A frame longer than one buffer is spread over several
        // descriptors, each but the last saying so. Nothing here puts one
        // back together, so the whole of it goes: the last piece of a
        // frame is not a frame, however whole it looks on its own.
        const continued = device.rx_spanning;
        device.rx_spanning = report.status0.more;

        // A length is the radio's word until it has been measured against
        // the buffer that holds it; the check sequence at the end is the
        // hardware's and not the frame's.
        const length: usize = report.status0.data_length;
        stirFrom(report, rings.rx_buffer[slot][0..@min(length, NOISE_BYTES)]);
        const whole = !continued and !report.status0.more;
        if (report.status1.softwareIntact() and whole and length > FCS_BYTES and length <= SLAB) {
            const frame = rings.rx_buffer[slot][0 .. length - FCS_BYTES];
            dev_mod.deliverRadio(nic, frame, signalOf(chip, report.status0.margin()), report.status0.rate.rate());
        } else {
            nic.stats.rx_dropped += 1;
            if (report.status1.phyError()) |why| {
                noteGivenUp(why);
            } else if (report.status1.softwareIntact()) {
                dropped_shape +%= 1;
            }
        }

        armReceive(rings, slot);
        device.rx_next.next();
        reaped += 1;
    }

    // The run ends where the service's own descriptors begin, so a radio
    // that filled it stops at the end and stays stopped: writing a link
    // into the descriptor after it does not start an engine that has
    // already finished with the one before. Freeing descriptors is the
    // moment there is somewhere to send it again, and this is where that
    // happens, so it is pointed at the oldest of them and started here.
    //
    // The end-of-list report says the same thing, and is a notification
    // rather than the only thing that knows: a receiver whose life
    // depends on one interrupt arriving is a receiver that goes deaf for
    // good when it does not.
    if (reaped != 0 and !chip.regs.get(.control, regs_mod.Control).rx_enable) {
        // The oldest is armed, because the walk above just armed it, so
        // this can never point the hardware at a frame nobody has read.
        chip.regs.write(.rx_pointer, Chain.addressOf(chainBase("rx_desc") orelse return, device.rx_next.at));
        dma.publish();
        chip.regs.put(.control, regs_mod.Control{ .rx_enable = true });
        rx_restarts +|= 1;
    }
}

/// How often the receiver had reached the end of its run and had to be
/// pointed back at the start of it. A radio in a busy room does this
/// often; one that never does either hears nothing or is keeping up.
var rx_restarts: u32 = 0;

/// How often the receiver had stopped in a way no walk could be resumed
/// from and the radio reset itself over it. A healthy one never does.
var rx_repairs: u32 = 0;

/// The signal a frame arrived at: the baseband's margin over its noise
/// floor, and the absolute figure that margin and the calibrated floor
/// add up to.
///
/// The margin is signed and a frame below the floor is weaker than it, not
/// stronger (ath5k_receive_frame adds the two signed). The sum stops short
/// of zero, which a Signal reads as no figure at all.
fn signalOf(chip: *const reset.Chip, margin: i8) wifi.Signal {
    const dbm = std.math.clamp(@as(i32, chip.noise.current) + margin, std.math.minInt(i8), -1);
    return .{ .snr_db = @intCast(@max(margin, 0)), .dbm = @intCast(dbm) };
}

/// Count a frame that never left, and say so to the caller.
fn refused(nic: *NicDev) bool {
    nic.stats.tx_failed += 1;
    return false;
}

/// Put one frame on the air. The bytes are already a whole radio frame:
/// what goes where in it is the station's business, and how fast and how
/// hard it goes is this one's.
pub fn transmit(nic: *NicDev, frame: []const u8) bool {
    const channel = device.channel orelse return refused(nic);
    // Nothing has been agreed about this frame, so it goes at the rate
    // the band obliges every station to understand.
    return transmitAt(nic, frame, lib.rates.only(channel.band.slowest(), FRAME_TRIES));
}

/// The same, at a chosen series: try the first, and work down to the one
/// that has to arrive.
pub fn transmitAt(nic: *NicDev, frame: []const u8, series: lib.rates.Series) bool {
    if (!device.started or device.gone) return refused(nic);
    const chip: *reset.Chip = if (device.chip) |*c| c else return refused(nic);
    if (device.dma_unsafe or !chip.txPermitted()) return refused(nic);
    const rings = chains() orelse return refused(nic);
    if (series.slice().len == 0) return refused(nic);
    if (frame.len == 0 or frame.len > SLAB) return refused(nic);

    // Finished descriptors first: the ring is short, and a frame offered
    // just after one completes should find the room it freed.
    reapTx(nic);
    // Room, keeping one descriptor back: a ring whose head has caught its
    // tail is how most hardware says empty, and a driver that fills one to
    // the brim has no way left to tell the two apart.
    if (device.tx_next.room(device.tx_reap.at) == 0) return refused(nic);

    const slot = device.tx_next.at;
    @memcpy(rings.tx_buffer[slot][0..frame.len], frame);

    // Only a frame sent to one station is answered, and only an answered
    // frame is worth retrying. A group address is spoken to the room.
    const head = lib.ieee80211.Header.parse(frame);
    const answered = if (head) |h| !lib.mac.isGroup(h.addr1) else false;
    const duration_update = family.setDuration(rings.tx_buffer[slot][0..frame.len], series.slice()[0].rate);

    const desc: *volatile Desc = &rings.tx_desc[slot];
    desc.armTransmit((chainBase("tx_buffer") orelse return refused(nic)) + @as(u32, @intCast(slot * SLAB)), 0, .{
        .frame_bytes = @intCast(frame.len),
        .series = series,
        .power = 0, // Descriptor TPC is off; the rate table controls every retry.
        .acknowledged = answered,
        .duration_update = duration_update,
    });
    dma.publish();

    device.tx_next.next();
    resumeTransmit(chip);
    return true;
}

/// Ask the hardware to wait for one more sixty-fourth of a frame before
/// it starts putting one on the air.
fn waitLonger(regs: Regs) void {
    var config = regs.get(.tx_config, regs_mod.TxConfig);
    if (config.frame_trigger >= TRIGGER_CEILING) return;
    config.frame_trigger += 1;
    regs.put(.tx_config, config);
}

/// Point the queue at whatever the service still has outstanding.
fn resumeTransmit(chip: *reset.Chip) void {
    if (!device.started or device.gone or device.dma_unsafe or !chip.txPermitted()) return;
    const oldest = device.tx_reap.at;
    const mask: u10 = @as(u10, 1) << QUEUE;
    const status: regs_mod.QueueStatus = @bitCast(chip.regs.readAt(regs_mod.queueStatus(QUEUE)));
    if (!family.txStartable(txUsed(), device.tx_active != null, chip.regs.get(.queue_enable, regs_mod.QueueMask).queues & mask != 0, status.pending_frames, chip.regs.get(.queue_disable, regs_mod.QueueMask).queues & mask != 0)) return;
    // No live link updates: one descriptor per hardware chain eliminates the
    // enqueue/EOL fetch race. TXDP is legal only after both idle indicators.
    dma.publish();
    chip.regs.writeAt(regs_mod.txPointer(QUEUE), Chain.addressOf(chainBase("tx_desc") orelse return, oldest));
    device.tx_active = oldest;
    chip.regs.put(.queue_enable, regs_mod.QueueMask{ .queues = @as(u10, 1) << QUEUE });
}

/// Take every finished transmit descriptor, in the order the radio
/// worked through them, and account for what became of each frame.
fn reapTx(nic: *NicDev) void {
    device.tx_retry_at = null;
    const rings = chains() orelse return;
    const chip = if (device.chip) |*c| c else return;
    if (txUsed() == 0) return;
    const first: *const volatile Desc = &rings.tx_desc[device.tx_reap.at];
    if (!first.sendFinished()) return;
    // DONE can precede TXE clearing. Do not recycle the DMA slot yet.
    // Give EOL time to settle even when its interrupt preceded TXE clearing.
    // No interrupt says when it has, so `maintain` tries again later.
    if (!pace.looking(chip.regs, txIdle, TX_SETTLE_MICROS)) {
        device.tx_retry_at = dev_mod.clock() + TX_RETRY_US;
        return;
    }

    while (txUsed() != 0) {
        const slot = device.tx_reap.at;
        const desc: *const volatile Desc = &rings.tx_desc[slot];
        if (!desc.sendFinished()) break;
        dma.consume();
        const report = desc.sent();

        // Which rates to credit and which to blame. The control words are
        // as they were written, so the frame says this about itself.
        //
        // Every step the hardware worked past is a step that did not get
        // through, and it is said so: a rate blamed only when it is the
        // last one tried is a rate whose failures are always paid for by
        // the step behind it, and the account would go on choosing it.
        const speeds: family.TxControl3 = @bitCast(desc.body.tx.control3);
        const given: family.TxControl2 = @bitCast(desc.body.tx.control2);
        const final = report.status1.final_series;

        // How many goes each step had. The count the hardware reports is
        // the unanswered tries of the final series alone, so that step had
        // those and the one that ended it; a step the hardware worked past
        // spent everything it was given, which its own control word says.
        // Without this a step tried four times counts as one attempt, and
        // the account rates it as though the air it spent were a quarter
        // of what it was.
        for (0..@as(usize, final) + 1) |step| {
            const carried = family.rateOfStep(speeds, @intCast(step)).rate() orelse continue;
            const goes: u16 = if (step == final)
                @as(u16, report.status0.data_failures) + 1
            else
                family.triesOfStep(given, @intCast(step));
            dev_mod.deliverTxDone(nic, .{
                .rate = carried,
                .tries = @intCast(@min(goes, std.math.maxInt(u8))),
                .sent = step == final and report.status0.sent,
            });
        }

        if (report.failure()) |why| {
            sayTxDescriptor(slot);
            nic.stats.tx_failed += 1;
            noteUnsent(why);
        } else {
            nic.stats.tx_pkts += 1;
            // The hardware leaves the control words as they were written,
            // so the frame measures itself and needs no record kept
            // alongside the ring.
            const filled: family.TxControl1 = @bitCast(desc.body.tx.control1);
            nic.stats.tx_bytes += filled.buffer_length;
        }

        device.tx_reap.next();
        // Only this descriptor was handed to hardware; the next is still
        // software queued and can be started by resumeTransmit.
        device.tx_active = null;
    }
}

/// The carrier of a radio is the cell it belongs to. Nothing has agreed
/// on a faster rate than the one the band obliges every station to
/// understand, so that is what it runs at.
pub fn link(_: *NicDev) dev_mod.Link {
    if (!device.started or device.gone or device.dma_unsafe or device.cell == null) return .{};
    const channel = device.channel orelse return .{};
    return .{
        .up = true,
        .mbps = @intCast(channel.band.slowest().kbps() / 1000),
        .duplex = .half,
    };
}

// ---------------------------------------------------------------------------
// The chains
// ---------------------------------------------------------------------------

/// The chains, when the arena is holding them: the one question every
/// path that touches a descriptor asks first.
fn chains() ?*Rings {
    return device.arena.at;
}

/// How many transmit descriptors the service has filled and not yet
/// accounted for: the distance from the one it will fill next to the one
/// it expects to finish next, measured the way a lap measures it, because
/// for the whole of every lap but the first the one behind is the one
/// ahead.
///
/// Not kept beside the two cursors: a count that can drift from the two
/// things that already say it is a count waiting to be wrong after a stop
/// that only half took.
fn txUsed() usize {
    return device.tx_next.used(device.tx_reap.at);
}

/// Where one chain begins, as the radio addresses it.
///
/// Asked of the arena rather than added to its base by hand: the run the
/// radio is given is the one the arena is holding, and an offset inside it
/// answered any other way is how a device comes to be handed a page this
/// driver does not own. None before the arena has a run, which is the
/// same question as whether there are chains at all.
fn chainBase(comptime field: []const u8) ?u32 {
    const at = device.arena.physOf(@offsetOf(Rings, field)) orelse return null;
    return at.addr();
}

/// Hand one receive descriptor back to the radio, at the end of the run
/// it is walking.
///
/// The run ends where the service's own descriptors begin, so the radio
/// is given one more place to put a frame each time a place is freed and
/// can never wrap into a buffer whose frame has not been read. The
/// descriptor is made ready before anything points at it.
fn armReceive(rings: *Rings, slot: usize) void {
    const buffers = chainBase("rx_buffer") orelse return;
    const here = Chain.addressOf(chainBase("rx_desc") orelse return, slot);
    rings.rx_desc[slot].armReceive(here, buffers + @as(u32, @intCast(slot * SLAB)), SLAB);
    dma.publish();
    // Pointed at from the one before it, which is where the radio is
    // standing: the run is a line, and giving it somewhere else to go is
    // a matter of filling in that one's link. The predecessor's index is
    // the shared wrap's answer rather than arithmetic kept here.
    const previous: *volatile Desc = &rings.rx_desc[Chain.previous(slot)];
    previous.link = here;
    dma.publish();
}

/// One run of device memory for both chains and their buffers, taken and
/// mapped as one thing and handed to the radio.
///
/// The arena zeroes it, because a descriptor left holding last boot's
/// address is a device that fetches from wherever it points, and it
/// refuses a run that is not aligned for this body or does not lie wholly
/// below the four gigabytes the radio addresses within -- which is a
/// stricter answer than asking whether the descriptors alone fit, since
/// the buffers behind them are the larger part.
fn buildRings() bool {
    if (chains() != null) return true;

    device.arena = dma.Arena(Rings).acquire() catch |why| {
        // The arena's three answers, said in this driver's words: a
        // refusal of its own carries no errno to name, and "cannot
        // allocate" would lose the one thing worth knowing, which is why
        // not.
        log.fail(name, switch (why) {
            error.NoMemory => "no device memory left for the descriptor chains",
            error.Misaligned => "device memory is not aligned for the radio",
            error.Unmappable => "cannot map the descriptor chains",
        });
        return false;
    };
    const rings = device.arena.body();
    device.rx_next = .{};

    // Receive descriptors are the radio's from the start, each handed
    // over at the end of the run before it. Transmit ones are the
    // service's until it has something to put in them, and name their
    // successor when it does.
    for (0..RING_SLOTS) |slot| armReceive(rings, slot);
    dma.publish();
    return true;
}
