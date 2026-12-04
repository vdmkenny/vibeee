//! One host controller, whichever kind it is.
//!
//! The shape every controller driver compiles against, so the bus above
//! sees an EHCI and a UHCI as one thing: ports that report what is
//! plugged into them, and a way to ask a device a question. Enumeration,
//! addressing and driver matching all live above this line and know
//! nothing about schedules or frame lists.

const lines = @import("lines.zig");
const pci = @import("ulib").pci;
const sys = @import("sys");
const usb = @import("lib").usb;

/// What a port currently is.
pub const PortState = struct {
    connected: bool = false,
    /// Set once the port has been reset and the device may be addressed.
    enabled: bool = false,
    /// Meaningless until enabled.
    speed: usb.Speed = .high,
    /// Whether the connection changed since last asked, which is what
    /// makes a port worth looking at again.
    changed: bool = false,
    /// The port belongs to another controller: a full or low speed
    /// device on a high speed controller's port is handed to its
    /// companion rather than driven here.
    released: bool = false,
};

pub const Error = error{
    /// The device did not answer in time.
    Timeout,
    /// The device answered, and the answer was a failure.
    Stalled,
    /// The controller could not carry the request at all.
    Refused,
};

/// What one pass over a controller's interrupt amounted to.
pub const Service = enum {
    quiet,
    /// Causes were acknowledged, and nothing above the controller has to
    /// act on them. On a shared edge line, saying so at the
    /// acknowledgement wakes the line's other owners.
    serviced,
    ports_changed,
    /// The controller was reset and rebuilt, or closed for good: every
    /// device the bus knew on it describes a conversation that no longer
    /// exists.
    reborn,
};

pub const Rest = lines.Rest;

/// What a controller must provide.
pub const HcOps = struct {
    /// Map registers, take the controller from the firmware, and start
    /// its schedules. No ports touched yet.
    open: *const fn (loc: pci.Location) bool,
    /// How many ports this controller has.
    ports: *const fn () u8,
    /// One port's state, from the controller's own registers.
    port: *const fn (index: u8) PortState,
    /// Reset a port and leave it enabled, or released to a companion.
    /// Returns the state it settled in.
    resetPort: *const fn (index: u8) PortState,
    /// Stop a port carrying traffic, for a device that failed to arrive:
    /// it may still answer to the address it was given, which goes back
    /// to be handed out again. Only a reset enables the port again, and a
    /// reset returns the device to address zero.
    disablePort: *const fn (index: u8) void,
    /// Acknowledge whatever the controller interrupted about, and say
    /// what it amounted to: nothing, a port changing, or the controller
    /// having been rebuilt underneath everything the bus knew about it.
    serviceIrq: *const fn () Service,
    /// A wait step's share of the interrupt: acknowledge transfer and
    /// failure causes only, as `Rest` describes. Run for the controller
    /// whose transfer waits, and for every other controller on its line.
    takeCauses: *const fn () Rest,
    /// Let through what `takeCauses` left held, or mark `serviceDue` for
    /// it. Run after a transfer, and after another controller's wait took
    /// this one's causes.
    release: *const fn () void,
    /// One control transfer on a device's endpoint zero. The pipe says
    /// who, how fast, how big a packet, and by what route; `data` is the
    /// buffer for the data stage, empty for none. Returns how many bytes
    /// moved.
    control: *const fn (pipe: usb.Pipe, setup: usb.Setup, data: []u8) Error!usize,
    /// One bulk transfer on an open pipe, in whichever direction the pipe
    /// runs. The pipe's toggle is advanced by what actually moved, so a
    /// short answer leaves it where the device thinks it is.
    /// `phys` is the data's physical address when the controller can be
    /// pointed at it, and null for data it has to be handed through a
    /// buffer of its own, which carries less.
    bulk: *const fn (pipe: *usb.Pipe, data: []u8, phys: ?u32) Error!usize,
    /// The largest bulk transfer this controller will carry in one go.
    /// A driver moving more than this splits it and keeps its own place.
    bulkLimit: *const fn () usize,
    /// Leave a read standing on an endpoint that reads. The controller
    /// visits it in hardware and interrupts only when the device answers
    /// with something, so a keyboard nobody is typing on and a serial
    /// port nobody is sending to both cost nothing.
    ///
    /// For an interrupt endpoint that is the endpoint's own polling; for
    /// a bulk one it is the same standing question, asked once a frame.
    /// Either way `wanted` is how much is asked for each time, which must
    /// be at least one of the endpoint's packets: a device answering with
    /// more than was asked for is a failed transfer, not a truncated one.
    watch: *const fn (pipe: usb.Pipe, wanted: u16) Error!u8,
    /// Whatever arrived on a watched endpoint since last asked. The watch
    /// is re-armed by the asking, so a caller that stops asking stops
    /// receiving.
    collect: *const fn (watch: u8, into: []u8) ?usize,
    /// The most one watch will take in at a time, which bounds how much
    /// a device may send between two visits without losing any.
    watchLimit: *const fn () usize,
    /// Stop watching, because the device is gone.
    unwatch: *const fn (watch: u8) void,
    /// Stop the schedules and leave the controller doing nothing, for a
    /// machine about to take the power away from it.
    ///
    /// Everything the bus knew about the devices on it describes a
    /// conversation that will not survive: nothing may be asked of the
    /// controller again until `rebuild`.
    quiesce: *const fn () void,
    /// Build it again after it has lost its state: schedules running, and
    /// its ports the caller's to walk afresh, as at the first open.
    /// Answering false leaves the controller closed.
    rebuild: *const fn () bool,
    /// Whether a transfer's wait left a port change or a rebuild for
    /// `serviceIrq` that raises no interrupt. Null for a controller whose
    /// waits disable such an interrupt and enable it again after the
    /// transfer.
    serviceDue: ?*const fn () bool = null,
    /// For a controller that raises no interrupt when a root port
    /// changes: look at the ports and leave `serviceDue` true when one
    /// did. The service calls it on a timer. Null for a controller that
    /// interrupts on a port change.
    pollPorts: ?*const fn () void = null,
};

/// A control transfer that carries no data: a request goes out and only
/// its status comes back. Most of what a class driver sends is this, so
/// it is written once rather than once per driver.
pub fn command(ops: HcOps, pipe: usb.Pipe, setup: usb.Setup) Error!void {
    var nothing: [0]u8 = .{};
    _ = try ops.control(pipe, setup, &nothing);
}

/// One driver body bound to one of its units at compile time: the ops table
/// stays instance-blind and the binding costs nothing at run time.
///
/// For a chipset that carries several controllers of one kind as separate
/// functions. `Driver` keeps them in `units` and takes one first in each of
/// `open`, `portCount`, `portState`, `resetPort`, `disablePort`,
/// `serviceIrq`, `takeCauses`, `release`, `control`,
/// `bulk`, `bulkLimit`, `watch`, `collect`, `watchLimit`, `unwatch`,
/// `quiesce`, `rebuild` and `listen`, and in `serviceDue` and `pollPorts` if
/// it declares them.
pub fn unitOps(comptime Driver: type, comptime unit: usize) HcOps {
    const bound = Bound(Driver, unit);
    return .{
        .open = bound.open,
        .ports = bound.ports,
        .port = bound.port,
        .resetPort = bound.resetPort,
        .disablePort = bound.disablePort,
        .serviceIrq = bound.serviceIrq,
        .takeCauses = bound.takeCauses,
        .release = bound.release,
        .control = bound.control,
        .bulk = bound.bulk,
        .bulkLimit = bound.bulkLimit,
        .watch = bound.watch,
        .collect = bound.collect,
        .watchLimit = bound.watchLimit,
        .unwatch = bound.unwatch,
        .quiesce = bound.quiesce,
        .rebuild = bound.rebuild,
        .serviceDue = if (@hasDecl(Driver, "serviceDue")) bound.serviceDue else null,
        .pollPorts = if (@hasDecl(Driver, "pollPorts")) bound.pollPorts else null,
    };
}

/// Where a bound unit is told its interrupt line.
pub fn unitListen(comptime Driver: type, comptime unit: usize) *const fn (u32) void {
    return Bound(Driver, unit).listen;
}

fn Bound(comptime Driver: type, comptime unit: usize) type {
    return struct {
        const self = &Driver.units[unit];

        fn open(loc: pci.Location) bool {
            return Driver.open(self, loc);
        }
        fn ports() u8 {
            return Driver.portCount(self);
        }
        fn port(index: u8) PortState {
            return Driver.portState(self, index);
        }
        fn resetPort(index: u8) PortState {
            return Driver.resetPort(self, index);
        }
        fn disablePort(index: u8) void {
            Driver.disablePort(self, index);
        }
        fn serviceIrq() Service {
            return Driver.serviceIrq(self);
        }
        fn takeCauses() Rest {
            return Driver.takeCauses(self);
        }
        fn release() void {
            Driver.release(self);
        }
        fn control(pipe: usb.Pipe, setup: usb.Setup, data: []u8) Error!usize {
            return Driver.control(self, pipe, setup, data);
        }
        fn bulk(pipe: *usb.Pipe, data: []u8, phys: ?u32) Error!usize {
            return Driver.bulk(self, pipe, data, phys);
        }
        fn bulkLimit() usize {
            return Driver.bulkLimit(self);
        }
        fn watch(pipe: usb.Pipe, wanted: u16) Error!u8 {
            return Driver.watch(self, pipe, wanted);
        }
        fn collect(index: u8, into: []u8) ?usize {
            return Driver.collect(self, index, into);
        }
        fn watchLimit() usize {
            return Driver.watchLimit(self);
        }
        fn unwatch(index: u8) void {
            Driver.unwatch(self, index);
        }
        fn quiesce() void {
            Driver.quiesce(self);
        }
        fn rebuild() bool {
            return Driver.rebuild(self);
        }
        fn serviceDue() bool {
            return Driver.serviceDue(self);
        }
        fn pollPorts() void {
            Driver.pollPorts(self);
        }
        fn listen(irq: u32) void {
            Driver.listen(self, irq);
        }
    };
}

/// One driven controller and what the bus knows about it.
pub const Controller = struct {
    name: []const u8,
    ops: HcOps,
    location: pci.Location,
    irq: u32 = 0,
    irq_gsi: ?u32 = null,
    /// Another controller's wait took this one's causes: it is released
    /// and serviced once that transfer is over.
    lent: bool = false,

    pub fn takeCauses(self: *Controller) Rest {
        return self.ops.takeCauses();
    }
};

/// Every controller the service drives, for the waits that serve a whole
/// line. The service's to keep current.
var tracked: []Controller = &.{};

pub fn track(controllers: []Controller) void {
    tracked = controllers;
}

/// One wait step during a transfer on the controller listening on `irq`:
/// on its interrupt, or on the clock before the line is routed. Every
/// controller sharing the line has its causes taken and its share
/// acknowledged (`lines.rest`).
pub fn rest(irq: u32) Rest {
    return lines.rest(System, tracked, irq);
}

const System = struct {
    pub fn eventWait(irq: u32, timeout: u32) error{TimedOut}!void {
        sys.eventWait(irq, timeout) catch return error.TimedOut;
    }
    pub const irqAck = sys.irqAck;
    pub const sleepMicros = sys.sleepMicros;
};
