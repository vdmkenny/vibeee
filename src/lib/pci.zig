//! PCI configuration addressing, pure.
//!
//! The half of reaching configuration space that is arithmetic rather than
//! hardware: where a device sits on the bus (bus, device, function), and the
//! mechanism-one address its registers answer at. Kept pure so it is testable
//! on the host and shareable by every driver server that will use it, while
//! the port dance itself lives in userspace where the grant is.
//!
//! A location is one u16 in exactly the lanes mechanism one puts them in,
//! which is what lets a location travel as a plain number through a manifest
//! or a channel and be reconstituted without string parsing at the far end.

const std = @import("std");
const devspec = @import("devspec.zig");

pub const Location = packed struct(u16) {
    /// 0..7. The PCI way of saying there are eight "functions" behind a device.
    function: u3,
    /// 0..31. A device is a slot behind a bus; both are in the name.
    device: u5,
    /// 0..255.
    bus: u8,

    /// The compact BDF form used by the userspace PCI syscalls.
    pub fn encode(self: Location) u16 {
        return @bitCast(self);
    }

    /// Whether two name the same place. A packed struct compares as the
    /// number it is, which is the whole of what a place is here.
    pub fn eql(self: Location, other: Location) bool {
        return self.encode() == other.encode();
    }

    pub fn fromComponents(bus: usize, device: usize, function: usize) ?Location {
        if (bus > std.math.maxInt(u8) or
            device > std.math.maxInt(u5) or
            function > std.math.maxInt(u3)) return null;
        return .{
            .bus = @intCast(bus),
            .device = @intCast(device),
            .function = @intCast(function),
        };
    }
};

/// Configuration dword 0: who made the part, and which part it is.
pub const Identity = packed struct(u32) {
    vendor: Vendor,
    device: u16,

    pub const OFFSET: u8 = 0x00;
};

/// The vendor ids named where something in this system acts on one.
pub const Vendor = enum(u16) {
    intel = 0x8086,
    _,
};

/// What a vendor id reads as where there is no device: nothing drives the
/// lines and the bus is pulled up.
pub const NO_DEVICE: Vendor = @fromBackingInt(@intCast(0xFFFF));

pub const COMMAND_OFFSET: u8 = 0x04;
pub const BAR0_OFFSET: u8 = 0x10;
pub const HEADER_TYPE_OFFSET: u8 = 0x0E;
pub const INTERRUPT_LINE_OFFSET: u8 = 0x3C;
pub const INTERRUPT_PIN_OFFSET: u8 = 0x3D;

pub const BarSpace = enum(u1) { memory, io };
/// The status half of the command dword: the device's own account of
/// trouble on the bus. The account bits are write-one-to-clear, so writing
/// back what was read clears them.
pub const Status = packed struct(u16) {
    _0: u3 = 0,
    interrupt: bool = false,
    capabilities: bool = false,
    capable_66mhz: bool = false,
    _6: u1 = 0,
    fast_back_to_back: bool = false,
    master_parity_error: bool = false,
    devsel: u2 = 0,
    signaled_target_abort: bool = false,
    received_target_abort: bool = false,
    received_master_abort: bool = false,
    signaled_system_error: bool = false,
    parity_error: bool = false,
};

/// The command dword whole: command below, status above.
pub const CommandStatus = packed struct(u32) {
    command: Command,
    status: Status,
};

pub const MemoryBarKind = enum(u2) {
    bits32 = 0,
    below_one_megabyte = 1,
    bits64 = 2,
    reserved = 3,
};

pub const MemoryBar = packed struct(u32) {
    space: BarSpace,
    kind: MemoryBarKind,
    prefetchable: bool,
    address: u28,

    pub fn base(self: MemoryBar) u32 {
        return @as(u32, self.address) << 4;
    }
};

/// The reachable physical base of a memory window: the BAR dword, and the
/// dword of the slot above it for a 64-bit pair. Addresses on this machine
/// are thirty-two bits, so a pair is reachable exactly when the firmware
/// placed it in the low four gigabytes and its upper half is zero, which is
/// the only place firmware on such a machine has to put it.
pub fn memoryWindowBase(window: MemoryBar, upper: u32) ?u32 {
    if (window.space != .memory) return null;
    switch (window.kind) {
        .bits32 => {},
        .bits64 => if (upper != 0) return null,
        .below_one_megabyte, .reserved => return null,
    }
    return if (window.base() == 0) null else window.base();
}

pub const IoBar = packed struct(u32) {
    io_space: bool,
    reserved: bool,
    address_dwords: u30,

    pub fn base(self: IoBar) u32 {
        return @as(u32, self.address_dwords) * @sizeOf(u32);
    }
};

/// The writable half of PCI configuration dword 1. The upper half is status
/// with write-one-to-clear bits, so command updates must write this word with
/// zeroes above it rather than echoing a dword read back.
pub const Command = packed struct(u16) {
    io_space: bool = false,
    memory_space: bool = false,
    bus_master: bool = false,
    special_cycles: bool = false,
    memory_write_invalidate: bool = false,
    vga_palette_snoop: bool = false,
    parity_response: bool = false,
    stepping: bool = false,
    serr_enable: bool = false,
    fast_back_to_back: bool = false,
    interrupt_disable: bool = false,
    _reserved: u5 = 0,

    /// What a driver asks of the register. Each is a change to what the
    /// register already holds, so whatever firmware enabled stays enabled;
    /// the kernel's drivers and the driver services both ask through here.
    pub const Change = enum {
        /// Decode the I/O window and master the bus.
        io_and_master,
        /// Decode the memory window and master the bus.
        memory_and_master,
        /// Allow legacy INTx, once the driver's handler path is ready.
        interrupt,
        /// Stop INTx and DMA before a driver lets go of its memory.
        silence,
        /// Stop decoding, DMA and INTx: what is done to a dead driver's
        /// device before its memory goes back to the allocator.
        stop,
    };

    pub fn with(self: Command, change: Change) Command {
        var next = self;
        switch (change) {
            .io_and_master => {
                next.io_space = true;
                next.bus_master = true;
            },
            .memory_and_master => {
                next.memory_space = true;
                next.bus_master = true;
            },
            .interrupt => next.interrupt_disable = false,
            .silence => {
                next.interrupt_disable = true;
                next.bus_master = false;
            },
            .stop => {
                next.io_space = false;
                next.memory_space = false;
                next.bus_master = false;
                next.interrupt_disable = true;
            },
        }
        return next;
    }
};

test "a command change keeps what firmware enabled" {
    const firmware = Command{ .memory_space = true, .serr_enable = true, .interrupt_disable = true };
    const started = firmware.with(.io_and_master);
    try std.testing.expect(started.memory_space and started.io_space and started.bus_master and started.serr_enable);
    try std.testing.expect(!started.with(.interrupt).interrupt_disable);

    const silenced = started.with(.interrupt).with(.silence);
    try std.testing.expect(silenced.interrupt_disable and !silenced.bus_master and silenced.io_space);

    const stopped = started.with(.stop);
    try std.testing.expect(!stopped.io_space and !stopped.memory_space and !stopped.bus_master);
    try std.testing.expect(stopped.interrupt_disable and stopped.serr_enable);
    try std.testing.expect(Command.with(.{}, .memory_and_master).memory_space);
}

/// PCI configuration byte 0x3d. ACPI _PRT numbers the same pins from zero,
/// while configuration space numbers them from one.
/// Where the capability list starts, in the register whose low byte is the
/// pointer.
pub const CAPABILITIES_OFFSET: u8 = 0x34;

pub const CapabilityPointer = packed struct(u32) {
    pointer: u8,
    _rest: u24,
};

/// One capability list entry, as configuration space lays it out: what it
/// is, where the next one starts, and the two bytes each capability defines
/// for itself.
pub const Capability = packed struct(u32) {
    id: CapabilityId,
    next: u8,
    control: u16,
};

pub const CapabilityId = enum(u8) {
    power_management = 0x01,
    msi = 0x05,
    pcie = 0x10,
    _,
};

/// What a device is, as configuration register 0x08 lays it out.
///
/// Named rather than shifted: the same dword was taken apart three
/// different ways, and "a PCI-to-PCI bridge" was spelled once as two byte
/// comparisons and once as a single magic halfword.
pub const ClassCode = packed struct(u32) {
    revision: u8,
    /// Which of a subclass's programming interfaces this one presents: how
    /// a USB controller says whether it is UHCI, EHCI or something else.
    interface: u8,
    subclass: u8,
    class: Class,

    /// Where it sits in configuration space.
    pub const OFFSET: u8 = 0x08;
};

/// The top byte of the class code, for the classes this system knows by
/// name. Anything else is still a number a person can look up.
pub const Class = enum(u8) {
    storage = 0x01,
    network = 0x02,
    display = 0x03,
    multimedia = 0x04,
    memory = 0x05,
    bridge = 0x06,
    communication = 0x07,
    peripheral = 0x08,
    input = 0x09,
    dock = 0x0A,
    processor = 0x0B,
    serial_bus = 0x0C,
    wireless = 0x0D,
    _,
};

/// The subclasses named where something in this system acts on one.
pub const Subclass = struct {
    pub const pci_bridge: u8 = 0x04;
    pub const isa_bridge: u8 = 0x01;
    pub const usb: u8 = 0x03;
};

/// The USB subclass's programming interfaces: the specification a host
/// controller's registers follow.
pub const UsbInterface = enum(u8) {
    uhci = 0x00,
    ohci = 0x10,
    ehci = 0x20,
    _,
};

/// How much configuration space a device has, in bytes.
pub const SPACE_BYTES: u16 = 256;

/// How much of it the standard header takes. Capabilities sit past it.
pub const HEADER_BYTES: u8 = 0x40;

/// The space is that many bytes and a capability takes four, so a list
/// longer than this is a list that points back into itself.
pub const MAX_CAPABILITIES = SPACE_BYTES / 4;

/// Where the capability of `id` sits, or null when the device has none.
///
/// The list is a chain the device itself lays out, so it is walked under a
/// bound: a chain that points at itself is silicon nobody should spin on,
/// and the kernel does this at boot across every function of the bus with
/// only its own panel to say what happened.
///
/// `read` is how this configuration space is reached, which differs
/// between the kernel and a driver: both walk the same chain.
pub fn capabilityAt(
    context: anytype,
    comptime read: fn (@TypeOf(context), u8) u32,
    id: CapabilityId,
) ?u8 {
    const head: CapabilityPointer = @bitCast(read(context, CAPABILITIES_OFFSET));

    var at = head.pointer;
    var hops: usize = 0;
    while (at != 0 and hops < MAX_CAPABILITIES) : (hops += 1) {
        const capability: Capability = @bitCast(read(context, at));
        if (capability.id == id) return at;
        at = capability.next;
    }
    return null;
}

/// The register a capability's own field sits in, or null when the
/// capability sits too near the end of the space to hold it.
///
/// Added wider than a register offset, because both are bytes: a
/// capability near the top of the space plus its field's offset wraps, and
/// the read then lands somewhere near the start of the device's own
/// registers.
pub fn fieldAt(capability: u8, offset: u8) ?u8 {
    const at = @as(u16, capability) + offset;
    return if (at + 4 <= SPACE_BYTES) @intCast(at) else null;
}

/// The message-signalled interrupt capability's control half.
///
/// Only the enable matters to a driver that waits on a pin: a device with
/// messages enabled does not assert its pin at all, by specification, so a
/// driver watching the line waits for ever while the device is perfectly
/// busy. Firmware that enabled them for its own use leaves them enabled.
pub const MsiControl = packed struct(u16) {
    enable: bool = false,
    multiple_capable: u3 = 0,
    multiple_enable: u3 = 0,
    address_64: bool = false,
    per_vector_masking: bool = false,
    _9: u7 = 0,
};

/// The PCI Express capability's Device Control and Device Status pair, for
/// the error-reporting enables a driver masks.
pub const PcieDeviceControl = packed struct(u32) {
    correctable_report: bool,
    non_fatal_report: bool,
    fatal_report: bool,
    unsupported_report: bool,
    relaxed_ordering: bool,
    /// The largest write the link carries in one go, as the root port and
    /// the device settled it. A device told to burst more than this puts
    /// packets on the link that the other end will not take.
    max_payload: Burst,
    extended_tag: bool,
    phantom_functions: bool,
    aux_power: bool,
    no_snoop: bool,
    /// The largest read the device may ask for in one go, settled the
    /// same way.
    max_read_request: Burst,
    _15: u1,
    _status: u16,

    /// How much a burst carries, as the link counts it.
    pub const Burst = enum(u3) {
        b128 = 0,
        b256 = 1,
        b512 = 2,
        b1024 = 3,
        b2048 = 4,
        b4096 = 5,
        _,

        pub fn bytes(self: Burst) u16 {
            return switch (self) {
                .b128 => 128,
                .b256 => 256,
                .b512 => 512,
                .b1024 => 1024,
                .b2048 => 2048,
                .b4096 => 4096,
                _ => 128,
            };
        }

        /// The smaller of two, which is the one a device may actually
        /// use: asking for more than the link settled on is a packet the
        /// other end refuses.
        pub fn atMost(self: Burst, ceiling: Burst) Burst {
            return if (@backingInt(self) < @backingInt(ceiling)) self else ceiling;
        }
    };

    /// Device Control's offset within the capability.
    pub const OFFSET: u8 = 0x08;
};

/// The PCI Express capability's Link Control and Link Status pair, for the
/// power-management states a driver refuses.
pub const PcieLinkControl = packed struct(u32) {
    /// Active-state link power management: L0s and L1 entry. Zero keeps the
    /// link in L0, awake, for silicon whose low-power states hang.
    aspm: u2,
    _control: u14,
    _status: u16,

    /// Link Control's offset within the capability.
    pub const OFFSET: u8 = 0x10;
};

pub const InterruptPin = enum(u8) {
    none = 0,
    inta = 1,
    intb = 2,
    intc = 3,
    intd = 4,
    _,

    pub fn acpiIndex(self: InterruptPin) ?u2 {
        return switch (self) {
            .inta => 0,
            .intb => 1,
            .intc => 2,
            .intd => 3,
            else => null,
        };
    }
};

/// "00:03.0" as a location, or null when the text is not that shape.
pub fn parse(text: []const u8) ?Location {
    if (text.len != 7) return null;
    if (text[2] != ':' or text[5] != '.') return null;
    if (!std.ascii.isHex(text[0]) or !std.ascii.isHex(text[1])) return null;
    if (!std.ascii.isHex(text[3]) or !std.ascii.isHex(text[4])) return null;
    if (!std.ascii.isDigit(text[6])) return null;

    const bus = std.fmt.parseInt(u8, text[0..2], 16) catch return null;
    const device = std.fmt.parseInt(u8, text[3..5], 16) catch return null;
    const function = std.fmt.parseInt(u8, text[6..7], 10) catch return null;
    return Location.fromComponents(bus, device, function);
}

/// The location, spelled the way `parse` reads it: "03:00.0".
pub fn spell(at: Location, into: *[8]u8) []const u8 {
    var w = std.Io.Writer.fixed(into);
    w.print("{x:0>2}:{x:0>2}.{d}", .{ at.bus, at.device, at.function }) catch return "";
    return into[0..w.end];
}

comptime {
    // A location is one word, so it can travel as a number.
    if (@sizeOf(Location) != 2) @compileError("a PCI location must be one word");
    if (@sizeOf(Command) != 2) @compileError("the PCI command register must be one word");
    if (@sizeOf(MemoryBar) != 4 or @sizeOf(IoBar) != 4) {
        @compileError("a PCI BAR must be one dword");
    }
    if (@bitOffsetOf(Command, "bus_master") != 2 or
        @bitOffsetOf(Command, "interrupt_disable") != 10)
    {
        @compileError("PCI command fields do not match configuration space");
    }
}

const testing = std.testing;

test "the status half's bits sit where the specification says" {
    try std.testing.expectEqual(@as(u16, 0x0800), @as(u16, @bitCast(Status{ .signaled_target_abort = true })));
    try std.testing.expectEqual(@as(u16, 0x1000), @as(u16, @bitCast(Status{ .received_target_abort = true })));
    try std.testing.expectEqual(@as(u16, 0x2000), @as(u16, @bitCast(Status{ .received_master_abort = true })));
    try std.testing.expectEqual(@as(u16, 0x8000), @as(u16, @bitCast(Status{ .parity_error = true })));

    const whole: CommandStatus = @bitCast(@as(u32, 0x2000_0006));
    try std.testing.expect(whole.status.received_master_abort);
    try std.testing.expect(whole.command.memory_space);
    try std.testing.expect(whole.command.bus_master);
}

test "a memory window is reachable by its width and its placement" {
    // A 64-bit pair placed low, the shape a southbridge gives its HDA
    // aperture; the same pair placed above four gigabytes is out of reach.
    const pair: MemoryBar = @bitCast(@as(u32, 0xFEBF_8004));
    try std.testing.expectEqual(@as(?u32, 0xFEBF_8000), memoryWindowBase(pair, 0));
    try std.testing.expectEqual(@as(?u32, null), memoryWindowBase(pair, 1));

    // A flat 32-bit window never consults the slot above it.
    const flat: MemoryBar = @bitCast(@as(u32, 0xFEBF_8000));
    try std.testing.expectEqual(@as(?u32, 0xFEBF_8000), memoryWindowBase(flat, 0xFFFF_FFFF));

    // An I/O window is not memory, and an unassigned pair has no base.
    try std.testing.expectEqual(@as(?u32, null), memoryWindowBase(@bitCast(@as(u32, 0x0000_E001)), 0));
    try std.testing.expectEqual(@as(?u32, null), memoryWindowBase(@bitCast(@as(u32, 0x0000_0004)), 0));
}

test "the identity dword has the vendor in its low half and the device in its high half" {
    const ehci: Identity = @bitCast(@as(u32, 0x265C_8086));
    try testing.expectEqual(Vendor.intel, ehci.vendor);
    try testing.expectEqual(@as(u16, 0x265C), ehci.device);

    const empty: Identity = @bitCast(@as(u32, 0xFFFF_FFFF));
    try testing.expectEqual(NO_DEVICE, empty.vendor);
}

test "a location is one word, laid out as the syscalls carry it" {
    const loc = Location{ .bus = 0x21, .device = 0x0F, .function = 5 };
    try testing.expectEqual(@as(u16, 0x217D), loc.encode());
}

test "location components are range checked" {
    try testing.expect(Location.fromComponents(255, 31, 7) != null);
    try testing.expect(Location.fromComponents(256, 0, 0) == null);
    try testing.expect(Location.fromComponents(0, 32, 0) == null);
    try testing.expect(Location.fromComponents(0, 0, 8) == null);
}

test "a location parses from its printed form" {
    const loc = parse("00:03.0");
    try testing.expect(loc != null);
    try testing.expectEqual(@as(u8, 0), loc.?.bus);
    try testing.expectEqual(@as(u8, 3), loc.?.device);
    try testing.expectEqual(@as(u8, 0), loc.?.function);

    try testing.expect(parse("1c:1f.7").?.function == 7);
    try testing.expectEqual(parse("00:03"), null);
    try testing.expectEqual(parse("zz:03.0"), null);
    try testing.expectEqual(parse("00:20.0"), null);
    try testing.expectEqual(parse("00:03.8"), null);
    try testing.expectEqual(parse("00:03.0extra"), null);
}

test "PCI interrupt pins translate to ACPI indices" {
    try std.testing.expectEqual(@as(?u2, 0), InterruptPin.inta.acpiIndex());
    try std.testing.expectEqual(@as(?u2, 3), InterruptPin.intd.acpiIndex());
    try std.testing.expectEqual(@as(?u2, null), InterruptPin.none.acpiIndex());
}

// ---------------------------------------------------------------------------
// Matching a device against what a manifest says it fits
// ---------------------------------------------------------------------------

/// What a device on this bus is, as a driver manifest names it.
///
/// The same shape the USB bus uses, and matched the same way, so a
/// manifest reads alike whichever bus its device is on: an exact part, or
/// a family with an optional third number narrowing it.
pub const Signature = struct {
    vendor: u16 = 0,
    device: u16 = 0,
    class: u8 = 0,
    subclass: u8 = 0,
    /// Which of a class's several interfaces this is. A USB controller's
    /// class and subclass say only "USB"; this is what separates the fast
    /// controller from its companions.
    interface: u8 = 0,

    /// Whether a match line names this exact part: `pci:vendor:device`,
    /// in hex. The line may list several, separated by commas.
    pub fn matchesPart(self: Signature, match: []const u8) bool {
        return devspec.any(match, self, part);
    }

    /// Whether it names this device's family: `pci-class:class:subclass`,
    /// with an optional interface. A line that names no interface fits
    /// every interface of that subclass.
    pub fn matchesClass(self: Signature, match: []const u8) bool {
        return devspec.any(match, self, class_);
    }

    fn part(self: Signature, spec: []const u8) bool {
        var fields = devspec.Spec.under(spec, "pci") orelse return false;
        return fields.is(self.vendor) and fields.is(self.device);
    }

    fn class_(self: Signature, spec: []const u8) bool {
        var fields = devspec.Spec.under(spec, "pci-class") orelse return false;
        return fields.is(self.class) and fields.is(self.subclass) and
            fields.isOrAbsent(self.interface);
    }
};

test "a class code names its parts where a dword had them shifted" {
    const bridge: ClassCode = @bitCast(@as(u32, 0x0604_00_01));
    try testing.expectEqual(Class.bridge, bridge.class);
    try testing.expectEqual(@as(u8, Subclass.pci_bridge), bridge.subclass);
    try testing.expectEqual(@as(u8, 0), bridge.interface);
    try testing.expectEqual(@as(u8, 1), bridge.revision);

    const ehci: ClassCode = @bitCast(@as(u32, 0x0C03_20_00));
    try testing.expectEqual(Class.serial_bus, ehci.class);
    try testing.expectEqual(@as(u8, Subclass.usb), ehci.subclass);
    try testing.expectEqual(@as(u8, 0x20), ehci.interface);
    try testing.expectEqual(UsbInterface.ehci, @as(UsbInterface, @fromBackingInt(@intCast(ehci.interface))));

    const ohci: ClassCode = @bitCast(@as(u32, 0x0C03_10_00));
    try testing.expectEqual(UsbInterface.ohci, @as(UsbInterface, @fromBackingInt(@intCast(ohci.interface))));
    const uhci: ClassCode = @bitCast(@as(u32, 0x0C03_00_01));
    try testing.expectEqual(UsbInterface.uhci, @as(UsbInterface, @fromBackingInt(@intCast(uhci.interface))));
}

test "a capability chain is walked under a bound, and a field near the top does not wrap" {
    // A device whose chain points back at itself: the walk ends rather than
    // spinning on it.
    const Loop = struct {
        fn read(_: void, offset: u8) u32 {
            if (offset == CAPABILITIES_OFFSET) return 0x40;
            return @as(u32, 0x40) << 8 | 0x05; // id 5, next 0x40: itself
        }
    };
    try testing.expectEqual(@as(?u8, 0x40), capabilityAt({}, Loop.read, .msi));
    try testing.expectEqual(@as(?u8, null), capabilityAt({}, Loop.read, .pcie));

    // A chain of two, the second of which is the one wanted.
    const Pair = struct {
        fn read(_: void, offset: u8) u32 {
            return switch (offset) {
                CAPABILITIES_OFFSET => 0x40,
                0x40 => @as(u32, 0x60) << 8 | 0x01,
                0x60 => @as(u32, 0) << 8 | 0x10,
                else => 0,
            };
        }
    };
    try testing.expectEqual(@as(?u8, 0x60), capabilityAt({}, Pair.read, .pcie));

    // A field is where it says, until the capability sits too near the end
    // to hold one.
    try testing.expectEqual(@as(?u8, 0x50), fieldAt(0x40, 0x10));
    try testing.expectEqual(@as(?u8, 0xFC), fieldAt(0xFC, 0x00));
    try testing.expectEqual(@as(?u8, null), fieldAt(0xF8, 0x10));
    try testing.expectEqual(@as(?u8, null), fieldAt(0xFF, 0x04));
}

test "a manifest names a pci part exactly, or a family" {
    const ehci = Signature{ .vendor = 0x8086, .device = 0x265C, .class = 0x0C, .subclass = 0x03, .interface = 0x20 };
    const uhci = Signature{ .vendor = 0x8086, .device = 0x2658, .class = 0x0C, .subclass = 0x03, .interface = 0x00 };

    try std.testing.expect(ehci.matchesPart("pci:8086:265c"));
    try std.testing.expect(!uhci.matchesPart("pci:8086:265c"));
    try std.testing.expect(!ehci.matchesPart("pci-class:0C:03"));

    // The interface is what separates the fast controller from its
    // companions: both are USB, and only one of them is either driver's.
    try std.testing.expect(ehci.matchesClass("pci-class:0C:03:20"));
    try std.testing.expect(!uhci.matchesClass("pci-class:0C:03:20"));
    try std.testing.expect(uhci.matchesClass("pci-class:0C:03:00"));
    try std.testing.expect(!ehci.matchesClass("pci-class:0C:03:00"));

    // A line naming no interface fits every one of them.
    try std.testing.expect(ehci.matchesClass("pci-class:0C:03"));
    try std.testing.expect(uhci.matchesClass("pci-class:0C:03"));
    try std.testing.expect(!ehci.matchesClass("pci-class:0C:04"));
    try std.testing.expect(!ehci.matchesClass("pci-class:02:00"));

    // And a line may name several.
    const either = "pci-class:0C:03:20, pci-class:0C:03:00";
    try std.testing.expect(ehci.matchesClass(either));
    try std.testing.expect(uhci.matchesClass(either));
    try std.testing.expect(!ehci.matchesClass(""));
}

test "the device control register says how big a burst the link settled on" {
    const Control = PcieDeviceControl;
    // Five hundred and twelve byte writes, a thousand and twenty four
    // byte reads: bits 5 to 7 and 12 to 14.
    const settled: Control = @bitCast(@as(u32, (2 << 5) | (3 << 12)));
    try std.testing.expectEqual(Control.Burst.b512, settled.max_payload);
    try std.testing.expectEqual(Control.Burst.b1024, settled.max_read_request);
    try std.testing.expectEqual(@as(u16, 512), settled.max_payload.bytes());
    try std.testing.expectEqual(@as(u16, 1024), settled.max_read_request.bytes());

    // A driver wanting more than the link carries gets what the link
    // carries, and one wanting less keeps its own figure.
    try std.testing.expectEqual(Control.Burst.b512, Control.Burst.b1024.atMost(.b512));
    try std.testing.expectEqual(Control.Burst.b128, Control.Burst.b128.atMost(.b1024));

    // An encoding no revision defines is taken as the smallest, which
    // every link carries.
    try std.testing.expectEqual(@as(u16, 128), (@as(Control.Burst, @fromBackingInt(@intCast(7)))).bytes());
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(Control));
}
