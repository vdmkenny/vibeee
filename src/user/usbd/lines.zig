//! A transfer's wait on an interrupt line that other controllers share.
//!
//! On a level-triggered line the kernel completes a delivery only when
//! every owner has acknowledged it, and the line stays asserted while any
//! controller on it has a cause latched. A wait step that took and
//! acknowledged only its own controller's causes would leave the line held
//! for every step that follows, each then running to its timeout.
//!
//! So a wait step serves the whole line, as Linux runs every handler
//! registered on a shared line (request_irq with IRQF_SHARED; each host
//! controller's is usb_hcd_irq in drivers/usb/core/hcd.c): every controller
//! on the line has its transfer causes taken and its share acknowledged.
//! What a neighbour's causes amounted to is left for after the transfer: it
//! is marked lent, and the service releases and services it then.
//!
//! Generic over the controllers and the system calls, so it runs in host
//! tests.

const std = @import("std");

/// Outcome of one wait step during a transfer.
///
/// A wait acknowledges transfer and failure causes only. A root port change
/// stays latched and a rebuild is recorded, and `serviceIrq` reports both:
/// after the transfer the controller interrupts again, or, on a controller
/// with no interrupt for them, `serviceDue` says so.
pub const Rest = enum {
    waited,
    /// Causes were acknowledged. On a shared edge line, saying so at the
    /// acknowledgement wakes the line's other owners.
    worked,
    /// The controller failed and was rebuilt or closed. The transfer's
    /// schedule no longer exists.
    reborn,
};

/// The longest one wait step lasts, when nothing interrupts it. Deadlines
/// are kept on the clock, since an interrupt ends a step early.
pub const REST_US: u32 = 50_000;

/// One wait step for the controller listening on `irq`.
///
/// `io` has `eventWait`, `irqAck` and `sleepMicros`. A controller has
/// `irq`, `irq_gsi`, `lent`, and `takeCauses()`, which answers a `Rest`.
/// Before its line is routed (`irq` zero) the step is on the clock.
pub fn rest(comptime io: type, controllers: anytype, irq: u32) Rest {
    if (irq == 0) {
        io.sleepMicros(REST_US);
        return .waited;
    }

    io.eventWait(irq, REST_US) catch {};
    const own = for (controllers) |*controller| {
        if (controller.irq == irq) break controller;
    } else {
        // Not tracked yet: nothing is known to take causes from.
        io.irqAck(irq, false);
        return .waited;
    };

    var outcome: Rest = .waited;
    for (controllers) |*controller| {
        if (controller != own and !sameLine(controller, own)) continue;
        const taken = controller.takeCauses();
        io.irqAck(controller.irq, taken != .waited);
        if (controller == own) {
            outcome = taken;
        } else if (taken != .waited) {
            controller.lent = true;
        }
    }
    return outcome;
}

/// Whether two controllers share a routed line.
fn sameLine(a: anytype, b: anytype) bool {
    const line = a.irq_gsi orelse return false;
    return a.irq != 0 and b.irq_gsi == line;
}

const testing = std.testing;

const Fake = struct {
    irq: u32,
    irq_gsi: ?u32,
    lent: bool = false,
    /// What taking its causes answers.
    answer: Rest = .waited,
    taken: usize = 0,

    pub fn takeCauses(self: *Fake) Rest {
        self.taken += 1;
        return self.answer;
    }
};

const System = struct {
    var waited_on: u32 = 0;
    var slept: u32 = 0;
    var acks: [8]struct { irq: u32, found: bool } = undefined;
    var ack_count: usize = 0;

    fn reset() void {
        waited_on = 0;
        slept = 0;
        ack_count = 0;
    }

    pub fn eventWait(irq: u32, timeout: u32) error{TimedOut}!void {
        std.debug.assert(timeout == REST_US);
        waited_on = irq;
    }

    pub fn irqAck(irq: u32, found: bool) void {
        acks[ack_count] = .{ .irq = irq, .found = found };
        ack_count += 1;
    }

    pub fn sleepMicros(micros: u32) void {
        slept += micros;
    }

    fn acked(irq: u32) ?bool {
        for (acks[0..ack_count]) |ack| {
            if (ack.irq == irq) return ack.found;
        }
        return null;
    }
};

test "a wait on a shared line takes and acknowledges every controller on it" {
    System.reset();
    var controllers = [_]Fake{
        .{ .irq = 5, .irq_gsi = 11, .answer = .worked },
        .{ .irq = 6, .irq_gsi = 11, .answer = .worked },
        .{ .irq = 7, .irq_gsi = 11 },
        .{ .irq = 8, .irq_gsi = 10, .answer = .worked },
    };
    try testing.expectEqual(Rest.worked, rest(System, &controllers, 6));
    try testing.expectEqual(@as(u32, 6), System.waited_on);

    // Every owner of line 11 has spoken, so the kernel completes it.
    try testing.expectEqual(@as(?bool, true), System.acked(5));
    try testing.expectEqual(@as(?bool, true), System.acked(6));
    try testing.expectEqual(@as(?bool, false), System.acked(7));
    try testing.expectEqual(@as(usize, 3), System.ack_count);

    // A neighbour that had causes is lent; the waiter and a quiet neighbour
    // are not. Another line is left alone.
    try testing.expect(controllers[0].lent);
    try testing.expect(!controllers[1].lent);
    try testing.expect(!controllers[2].lent);
    try testing.expectEqual(@as(usize, 0), controllers[3].taken);
    try testing.expect(!controllers[3].lent);
}

test "a wait on a line of its own acknowledges only itself" {
    System.reset();
    var controllers = [_]Fake{
        .{ .irq = 5, .irq_gsi = 11, .answer = .reborn },
        .{ .irq = 6, .irq_gsi = 10, .answer = .worked },
    };
    try testing.expectEqual(Rest.reborn, rest(System, &controllers, 5));
    try testing.expectEqual(@as(usize, 1), System.ack_count);
    try testing.expectEqual(@as(?bool, true), System.acked(5));
    try testing.expectEqual(@as(usize, 0), controllers[1].taken);
}

test "a wait before the line is routed is on the clock" {
    System.reset();
    var controllers = [_]Fake{.{ .irq = 5, .irq_gsi = 11, .answer = .worked }};
    try testing.expectEqual(Rest.waited, rest(System, &controllers, 0));
    try testing.expectEqual(REST_US, System.slept);
    try testing.expectEqual(@as(usize, 0), System.ack_count);
    try testing.expectEqual(@as(usize, 0), controllers[0].taken);
}

test "a controller not tracked yet acknowledges its own line and takes nothing" {
    System.reset();
    var controllers = [_]Fake{.{ .irq = 5, .irq_gsi = 11, .answer = .worked }};
    try testing.expectEqual(Rest.waited, rest(System, &controllers, 9));
    try testing.expectEqual(@as(?bool, false), System.acked(9));
    try testing.expectEqual(@as(usize, 0), controllers[0].taken);
}
