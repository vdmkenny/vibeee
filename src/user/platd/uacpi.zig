//! uACPI, as Zig sees it.
//!
//! The declarations of what it provides, in one place rather than repeated at
//! each caller. `glue.zig` is the other direction: what it asks of us.

const firmware = @import("lib").firmware;

pub const Object = opaque {};
pub const Node = opaque {};

pub const ObjectArray = extern struct {
    objects: [*]?*Object,
    count: usize,
};

/// A namespace name is four characters and never more: the format has no room
/// for a fifth, which is why every ACPI method is called something cryptic.
pub const Name = extern union {
    text: [4]u8,
    id: u32,
};

/// What a call came to. Non-exhaustive: uACPI has more codes than this system
/// acts on, and an unlisted one is still an error.
pub const Status = enum(c_uint) {
    ok = 0,
    not_found = 6,
    invalid_argument = 7,
    not_implemented = 8,
    hardware_timeout = 17,
    timeout = 18,
    denied = 20,
    _,

    /// For the glue exports, whose ABI is the bare number.
    pub fn value(self: Status) c_uint {
        return @backingInt(self);
    }
};

// ---------------------------------------------------------------------------
// Tables
// ---------------------------------------------------------------------------

/// uACPI's handle on one table: where it is mapped and its place in the list.
pub const Table = extern struct {
    header: *align(1) const firmware.AcpiHeader,
    index: usize,
};

pub extern fn uacpi_table_count() usize;
pub extern fn uacpi_table_get_by_index(index: usize, out: *Table) Status;
pub extern fn uacpi_table_unref(table: *Table) Status;

/// What a walk does next.
pub const Walk = enum(u32) { proceed = 0, stop = 1 };

// ---------------------------------------------------------------------------
// Bring-up and power
// ---------------------------------------------------------------------------

/// Initialization policy is a typed image of uACPI's public flag word.
pub const InitFlags = packed struct(u64) {
    bad_checksum_fatal: bool = false,
    bad_signature_fatal: bool = false,
    force_rsdt: bool = false,
    no_acpi_mode: bool = false,
    no_osi: bool = false,
    proactive_checksum: bool = false,
    _reserved: u58 = 0,
};

comptime {
    if (@sizeOf(InitFlags) != @sizeOf(u64) or @bitOffsetOf(InitFlags, "no_acpi_mode") != 3) {
        @compileError("uACPI initialization flags do not match the C ABI");
    }
}

pub extern fn uacpi_initialize(flags: u64) Status;
pub extern fn uacpi_enter_acpi_mode() Status;
pub extern fn uacpi_leave_acpi_mode() Status;
pub extern fn uacpi_namespace_load() Status;
pub extern fn uacpi_namespace_initialize() Status;
pub extern fn uacpi_finalize_gpe_initialization() Status;
pub extern fn uacpi_context_set_loop_timeout(seconds: u32) void;
pub extern fn uacpi_status_to_string(status: Status) [*:0]const u8;

/// The sleep states, S0 through S5. Two of the six are named, being the two
/// this machine has a way back from: one wakes, and the other is off.
pub const SleepState = enum(c_uint) {
    suspend_to_memory = 3,
    soft_off = 5,
};

pub extern fn uacpi_prepare_for_sleep_state(state: SleepState) Status;
pub extern fn uacpi_enter_sleep_state(state: SleepState) Status;
/// The two halves of coming back, which only a state that wakes ever uses.
/// Both run after waking: the first writes the S0 sleep type back into PM1
/// control, and the second puts the runtime GPEs back and calls `_WAK`.
pub extern fn uacpi_prepare_for_wake_from_sleep_state(state: SleepState) Status;
pub extern fn uacpi_wake_from_sleep_state(state: SleepState) Status;
pub extern fn uacpi_reboot() Status;

// ---------------------------------------------------------------------------
// Interrupt routing
// ---------------------------------------------------------------------------
//
// The firmware keeps two answers for where a PCI interrupt goes: the 8259
// number in a device's configuration space, and the routing table naming the
// controller input. Which answer the tables give depends on the model the
// operating system announces, which is what `_PIC` is for, and announcing is
// part of setting it.

pub const InterruptModel = enum(c_uint) {
    pic = 0,
    ioapic = 1,
};

pub extern fn uacpi_set_interrupt_model(model: InterruptModel) Status;

/// One routing table entry: which device and pin, and where it goes. With
/// the controller model announced, `source` is null and `index` is the
/// global line itself; a link node in `source` is the legacy indirection.
pub const RouteEntry = extern struct {
    address: u32,
    index: u32,
    source: ?*Node,
    pin: u8,
};

pub const RouteTable = extern struct {
    num_entries: usize,

    pub fn entries(self: *const RouteTable) []const RouteEntry {
        const base: [*]const RouteEntry = @ptrCast(@alignCast(@as([*]const u8, @ptrCast(self)) + @sizeOf(RouteTable)));
        return base[0..self.num_entries];
    }
};

pub extern fn uacpi_get_pci_routing_table(parent: ?*Node, out: *?*RouteTable) Status;
pub extern fn uacpi_free_pci_routing_table(table: ?*RouteTable) void;

pub extern fn uacpi_namespace_root() ?*Node;
pub extern fn uacpi_namespace_node_name(node: ?*Node) Name;
/// The kinds of namespace object. Non-exhaustive: only the device matters to
/// a walk, because the rest are the methods and values that belong to one,
/// and a walk that reported them would report `_HID` as a device.
pub const ObjectType = enum(u32) {
    device = 6,
    /// A thermal zone: not a device, which is why a walk looking only for
    /// devices never finds one.
    thermal_zone = 13,
    _,
};

pub extern fn uacpi_namespace_node_type(node: ?*Node, out: *ObjectType) Status;
pub extern fn uacpi_namespace_node_find(
    parent: ?*Node,
    path: [*:0]const u8,
    out: *?*Node,
) Status;
pub extern fn uacpi_namespace_for_each_child_simple(
    parent: ?*Node,
    callback: *const fn (?*anyopaque, ?*Node, u32) callconv(.c) Walk,
    user: ?*anyopaque,
) Status;

pub extern fn uacpi_find_devices(
    hid: [*:0]const u8,
    callback: *const fn (?*anyopaque, ?*Node, u32) callconv(.c) Walk,
    user: ?*anyopaque,
) Status;

pub extern fn uacpi_eval_simple_package(parent: ?*Node, path: [*:0]const u8, ret: *?*Object) Status;
pub extern fn uacpi_eval_simple_integer(parent: ?*Node, path: [*:0]const u8, ret: *u64) Status;
pub extern fn uacpi_object_get_package(object: ?*Object, out: *ObjectArray) Status;
pub extern fn uacpi_object_get_integer(object: ?*Object, out: *u64) Status;
pub extern fn uacpi_object_is_aml_namepath(object: ?*Object) bool;
pub extern fn uacpi_object_resolve_as_aml_namepath(object: ?*Object, scope: ?*Node, out: *?*Node) Status;
pub extern fn uacpi_object_unref(object: ?*Object) void;
pub extern fn uacpi_object_create_integer(value: u64) ?*Object;
pub extern fn uacpi_eval(
    parent: ?*Node,
    path: [*:0]const u8,
    args: ?*const ObjectArray,
    ret: ?*?*Object,
) Status;

/// Call a method with one integer, which is most setters this system uses:
/// the firmware's own convention is a name ending in S taking a value.
pub fn callWith(node: ?*Node, path: [*:0]const u8, value: u64) bool {
    return callWithAll(node, path, &.{value});
}

/// The most arguments an AML method takes (ACPI 6.5 §19.6.83, Method).
const MAX_ARGUMENTS = 7;

/// Call a method with up to seven integers.
pub fn callWithAll(node: ?*Node, path: [*:0]const u8, values: []const u64) bool {
    if (values.len > MAX_ARGUMENTS) return false;
    var objects: [MAX_ARGUMENTS]?*Object = @splat(null);
    defer for (objects[0..values.len]) |object| uacpi_object_unref(object);

    for (values, objects[0..values.len]) |value, *object| {
        object.* = uacpi_object_create_integer(value) orelse return false;
    }
    const args = ObjectArray{ .objects = &objects, .count = values.len };
    return uacpi_eval(node, path, &args, null) == .ok;
}

/// Call a method with one integer and read the integer it returns.
pub fn askWith(node: ?*Node, path: [*:0]const u8, value: u64) ?u64 {
    const argument = uacpi_object_create_integer(value) orelse return null;
    defer uacpi_object_unref(argument);

    var one = [_]?*Object{argument};
    const args = ObjectArray{ .objects = &one, .count = 1 };

    var answer: ?*Object = null;
    if (uacpi_eval(node, path, &args, &answer) != .ok) return null;
    defer uacpi_object_unref(answer);
    var number: u64 = 0;
    if (uacpi_object_get_integer(answer, &number) != .ok) return null;
    return number;
}

// Shorter names for the ones used often enough that the prefix is noise.
pub const namespace_root = uacpi_namespace_root;
pub const namespace_node_name = uacpi_namespace_node_name;
pub const namespace_for_each_child_simple = uacpi_namespace_for_each_child_simple;

// ---------------------------------------------------------------------------
// Notifications
// ---------------------------------------------------------------------------

/// What the firmware raises when something happened that it cannot describe by
/// a value changing: a lid closing, a key the keyboard controller never sees.
///
/// A handler on the root receives every one of them, whichever device sent it.
pub extern fn uacpi_install_notify_handler(
    node: ?*Node,
    handler: *const fn (?*anyopaque, ?*Node, u64) callconv(.c) Status,
    context: ?*anyopaque,
) Status;

/// The buttons wired to the chipset rather than to a device.
///
/// A power button is usually not in the namespace at all: it sets a bit in the
/// power management block, and the firmware never mentions it. So it is asked
/// for by name from a fixed list instead of found.
pub const FixedEvent = enum(c_uint) {
    timer = 1,
    power_button,
    sleep_button,
    rtc,
};

/// Installing one enables it, which is why nothing here enables it.
pub extern fn uacpi_install_fixed_event_handler(
    event: FixedEvent,
    handler: *const fn (?*anyopaque) callconv(.c) u32,
    user: ?*anyopaque,
) Status;

pub const INTERRUPT_HANDLED: u32 = 1;
pub const GPE_REENABLE: u32 = 1 << 7;

/// How a general-purpose event announces itself.
pub const Triggering = enum(c_uint) { level = 0, edge = 1 };

pub extern fn uacpi_install_gpe_handler(
    device: ?*Node,
    idx: u16,
    triggering: Triggering,
    handler: *const fn (?*anyopaque, ?*Node, u16) callconv(.c) u32,
    context: ?*anyopaque,
) Status;
pub extern fn uacpi_enable_gpe(device: ?*Node, idx: u16) Status;
pub extern fn uacpi_setup_gpe_for_wake(gpe_device: ?*Node, idx: u16, wake_device: ?*Node) Status;
pub extern fn uacpi_disable_all_gpes() Status;
pub extern fn uacpi_enable_all_wake_gpes() Status;
/// Clears every PM1 and GPE status bit. Declared in uACPI's internal header
/// only; its sleep path calls it between the two above.
pub extern fn uacpi_clear_all_events() Status;

// ---------------------------------------------------------------------------
// Operation regions
// ---------------------------------------------------------------------------
//
// An operation region is a promise: AML declares that a field lives in some
// address space, and the host moves the actual bytes. Installing a handler is
// how the promise is kept, and uACPI evaluates `_REG` on installation so the
// DSDT knows it is being kept.

/// The address spaces a region can live in. Non-exhaustive: only the one this
/// system installs a handler for is named.
pub const AddressSpace = enum(c_uint) {
    embedded_controller = 3,
    _,
};

/// What uACPI is asking a region handler to do. Non-exhaustive: the serial
/// and vendor spaces have their own operations, and an unhandled one is
/// answered `not_implemented` rather than being a missing case.
pub const RegionOp = enum(u32) {
    attach = 0,
    detach = 1,
    read = 2,
    write = 3,
    _,
};

pub const RegionRw = extern struct {
    handler_context: ?*anyopaque,
    region_context: ?*anyopaque,
    offset: u64 align(4),
    value: u64 align(4),
    byte_width: u8,
};

pub extern fn uacpi_install_address_space_handler(
    device: ?*Node,
    space: AddressSpace,
    handler: *const fn (op: RegionOp, data: ?*anyopaque) callconv(.c) Status,
    context: ?*anyopaque,
) Status;

/// Run `_REG(space, connected)` for every region of `space` under `device`.
///
/// The other half of installing a handler early: a handler installed before
/// the namespace is initialised cannot have these run at install time, and
/// `_REG` is how the bytecode learns its regions are answered. Firmware keeps
/// fallback paths for an operating system that never says so, and on this
/// machine one of them does not come back.
pub extern fn uacpi_reg_all_opregions(device: ?*Node, space: AddressSpace) Status;

// ---------------------------------------------------------------------------
// Resources
// ---------------------------------------------------------------------------

/// The kinds of resource a `_CRS` can carry. Non-exhaustive: only the ports
/// are read here, and the rest walk past.
pub const ResourceKind = enum(u32) {
    io = 4,
    fixed_io = 5,
    _,
};

pub const ResourceIo = extern struct {
    decode_type: u8,
    minimum: u16,
    maximum: u16,
    alignment: u8,
    length: u8,
};

pub const ResourceFixedIo = extern struct {
    address: u16,
    length: u8,
};

pub const Resource = extern struct {
    kind: ResourceKind,
    length: u32,
    body: extern union {
        io: ResourceIo,
        fixed_io: ResourceFixedIo,
    },
};

pub extern fn uacpi_for_each_device_resource(
    device: ?*Node,
    method: [*:0]const u8,
    callback: *const fn (?*anyopaque, *const Resource) callconv(.c) Walk,
    user: ?*anyopaque,
) Status;

/// The fixed description table, which says which of those buttons exist.
///
/// A fixed-layout table rather than bytecode, so unlike everything else here
/// it is a declared shape rather than an evaluation. Only the fields this
/// system reads are named; the rest are spans, and the offsets the
/// specification fixes are checked where the shape is declared.
pub extern fn uacpi_table_fadt(out: *?*const Fadt) Status;

pub const Fadt = extern struct {
    header: [36]u8,
    firmware_ctrl: u32,
    dsdt: u32,
    _int_model: u8,
    _profile: u8,
    sci_int: u16,
    _blocks: [63]u8,
    _reserved: u8,
    flags: Features,

    comptime {
        if (@offsetOf(Fadt, "firmware_ctrl") != 36) @compileError("the FADT names the FACS at 36");
        if (@offsetOf(Fadt, "sci_int") != 46) @compileError("the FADT names the SCI at 46");
        if (@offsetOf(Fadt, "flags") != 112) @compileError("the FADT keeps its flags at 112");
    }
};

/// The feature flags, stated the other way round for the buttons: a set bit
/// means the button is a device in the namespace rather than a fixed feature,
/// so asking for a fixed handler for it is asking for one that cannot exist.
pub const Features = packed struct(u32) {
    _low: u4 = 0,
    power_button_is_device: bool = false,
    sleep_button_is_device: bool = false,
    _rest: u26 = 0,
};

/// The global lock word inside the firmware control structure.
pub const FACS_GLOBAL_LOCK = 16;

/// The word both sides negotiate through: the owner holds, and a waiter sets
/// pending so the release is announced.
pub const LockWord = packed struct(u32) {
    pending: bool = false,
    owned: bool = false,
    _rest: u30 = 0,
};

/// The lock as it stands, or null when there is no firmware control structure.
///
/// Owned at start-up means every method that takes the lock waits for a
/// release, so this is the one word that says whether locked methods can work
/// at all.
pub fn globalLock() ?GlobalLock {
    var fadt: ?*const Fadt = null;
    if (uacpi_table_fadt(&fadt) != .ok) return null;
    const table = fadt orelse return null;
    if (table.firmware_ctrl == 0) return null;

    const facs = uacpi_kernel_map(table.firmware_ctrl, 64) orelse return null;
    defer uacpi_kernel_unmap(facs, 64);
    return .{
        .facs = table.firmware_ctrl,
        .word = @as(*align(1) const volatile LockWord, @ptrCast(facs + FACS_GLOBAL_LOCK)).*,
    };
}

pub const GlobalLock = struct {
    /// Where the firmware control structure is, so this can be checked against
    /// the address the table listing reports.
    facs: u32,
    word: LockWord,
};

/// uACPI's own mapping calls, which are answered by `glue`. Used here so a
/// table read goes through the one place that knows how firmware memory is
/// reached and given back.
pub extern fn uacpi_kernel_map(phys: u32, len: usize) ?[*]u8;
pub extern fn uacpi_kernel_unmap(at: ?[*]u8, len: usize) void;

fn fadtBytes() ?[*]const u8 {
    var fadt: ?*const anyopaque = null;
    if (uacpi_table_fadt(&fadt) != .ok) return null;
    return @ptrCast(fadt orelse return null);
}

pub fn fadtFlags() Features {
    var fadt: ?*const Fadt = null;
    if (uacpi_table_fadt(&fadt) != .ok) return .{};
    return (fadt orelse return .{}).flags;
}

// ---------------------------------------------------------------------------
// Looking
// ---------------------------------------------------------------------------
//
// uACPI hands nodes to a callback with a context pointer, so every search is
// the same three lines around a different test. Here once, because a search
// written again at each caller is a walk that stops at a different place each
// time it is written again.

/// The first device offering a named method, wherever it sits.
///
/// How a machine is asked whether it can do a thing at all. The display device
/// has no hardware id and is known only by offering `_BCM`.
pub fn firstWith(method: [*:0]const u8) ?*Node {
    var probe = Probe{ .method = method };
    _ = namespace_for_each_child_simple(namespace_root(), matchMethod, &probe);
    return probe.found;
}

const Probe = struct {
    method: [*:0]const u8,
    found: ?*Node = null,
};

fn matchMethod(user: ?*anyopaque, node: ?*Node, _: u32) callconv(.c) Walk {
    const probe: *Probe = @ptrCast(@alignCast(user.?));
    if (!isDevice(node)) return .proceed;
    if (!has(node, probe.method)) return .proceed;

    probe.found = node;
    return .stop;
}

/// The device the firmware identifies by a hardware id.
///
/// The reliable way to find a vendor's own: what a node is called is whatever
/// the vendor called it, and the id is what they had to register.
pub fn firstWithHid(hid: [*:0]const u8) ?*Node {
    var found: ?*Node = null;
    _ = uacpi_find_devices(hid, keepFirst, @ptrCast(&found));
    return found;
}

fn keepFirst(user: ?*anyopaque, node: ?*Node, _: u32) callconv(.c) Walk {
    const found: *?*Node = @ptrCast(@alignCast(user.?));
    found.* = node;
    return .stop;
}

/// The device the firmware places at `address` on its parent bus.
///
/// What ties a node to a device on a bus: `_ADR` is the address, and matching
/// it is the only way to reach the node belonging to a particular device. A
/// search by method or by name cannot do it, because nothing in the
/// specification marks a node as being any particular kind of device.
pub fn firstWithAddress(address: u64) ?*Node {
    var at = ByAddress{ .wanted = address };
    _ = namespace_for_each_child_simple(namespace_root(), matchAddress, &at);
    return at.found;
}

const ByAddress = struct {
    wanted: u64,
    found: ?*Node = null,
};

fn matchAddress(user: ?*anyopaque, node: ?*Node, _: u32) callconv(.c) Walk {
    const at: *ByAddress = @ptrCast(@alignCast(user.?));
    if (!isDevice(node)) return .proceed;

    var address: u64 = 0;
    if (uacpi_eval_simple_integer(node, "_ADR", &address) != .ok) return .proceed;
    if (address != at.wanted) return .proceed;

    at.found = node;
    return .stop;
}

/// Call a method that takes nothing, which is what the standard power methods
/// are: `_PS0` and `_PS3` are instructions rather than questions.
pub fn call(node: ?*Node, path: [*:0]const u8) bool {
    return uacpi_eval(node, path, null, null) == .ok;
}

/// What `_STA` answers about a device.
///
/// Absent means the firmware has nothing there at all, which is not the same
/// as a device that is present and switched off: the first cannot be switched
/// on and the second is exactly what asking is for.
pub const DeviceStatus = packed struct(u32) {
    present: bool = false,
    enabled: bool = false,
    shown: bool = false,
    working: bool = false,
    battery_present: bool = false,
    _rest: u27 = 0,
};

/// What the firmware says about a device, or its own default for a node that
/// offers no `_STA`: a device that is there and on.
pub fn status(node: ?*Node) DeviceStatus {
    var value: u64 = 0;
    if (uacpi_eval_simple_integer(node, "_STA", &value) != .ok) {
        return .{ .present = true, .enabled = true, .shown = true, .working = true };
    }
    return @bitCast(@as(u32, @truncate(value)));
}

/// The node called `name`, wherever it sits. Any node, not only a device: a
/// caller asking for one by name has usually read it off a listing.
pub fn named(name: []const u8) ?*Node {
    if (name.len == 0) return null;

    var by = ByName{ .wanted = name };
    _ = namespace_for_each_child_simple(namespace_root(), matchName, &by);
    return by.found;
}

const ByName = struct {
    wanted: []const u8,
    found: ?*Node = null,
};

fn matchName(user: ?*anyopaque, node: ?*Node, _: u32) callconv(.c) Walk {
    const by: *ByName = @ptrCast(@alignCast(user.?));

    const name = namespace_node_name(node).text;
    if (!sameName(&name, by.wanted)) return .proceed;

    by.found = node;
    return .stop;
}

// ---------------------------------------------------------------------------
// Names
// ---------------------------------------------------------------------------
//
// Four characters padded with underscores, which is all the format has room
// for. Both directions of that padding belong together.

/// Whether a node's name is the one asked for, so `LID_` and `LID` are the
/// same device asked for two ways.
pub fn sameName(name: *const [4]u8, wanted: []const u8) bool {
    for (name, 0..) |c, i| {
        const asked = if (i < wanted.len) wanted[i] else '_';
        if (c != asked and !(c == '_' and i >= wanted.len)) return false;
    }
    return true;
}

/// The padding off, for showing.
pub fn trimmed(name: []const u8) []const u8 {
    var end = name.len;
    while (end > 0 and (name[end - 1] == '_' or name[end - 1] == 0)) end -= 1;
    return name[0..end];
}

/// Whether this node is a device rather than something belonging to one.
pub fn isDevice(node: ?*Node) bool {
    return isKind(node, .device);
}

/// Whether this node is of a given kind.
pub fn isKind(node: ?*Node, wanted: ObjectType) bool {
    var kind: ObjectType = @fromBackingInt(@intCast(0));
    if (uacpi_namespace_node_type(node, &kind) != .ok) return false;
    return kind == wanted;
}

/// Whether `node` has a child called `name`.
///
/// The question "does this machine offer that method", which is the one worth
/// asking before writing a driver around one.
pub fn has(node: ?*Node, name: [*:0]const u8) bool {
    var found: ?*Node = null;
    return uacpi_namespace_node_find(node, name, &found) == .ok;
}
