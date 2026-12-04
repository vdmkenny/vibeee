//! What may wake the machine from suspend, and the general-purpose events
//! that carry it.
//!
//! The buttons and the lid are the devices a person wakes a machine with.
//! Each names its wake event in `_PRW` (ACPI 6.5 §7.3.13); the ones that can
//! wake from suspend to memory are marked with uACPI before the GPEs are
//! finalised, which keeps them off while the machine runs and lets
//! `beforeSleep` turn them on alone. Around each sleep the devices are also
//! told they may wake the machine, through `_DSW` or `_PSW`, with the power
//! resources their `_PRW` lists switched on. Linux's button driver marks the
//! same three devices as wake sources.

const log = @import("ulib").log;
const out = @import("ulib").out;
const prw = @import("prw.zig");
const uacpi = @import("uacpi.zig");

const WAKERS = [_][*:0]const u8{ "PNP0C0C", "PNP0C0E", "PNP0C0D" };

/// Power resources one `_PRW` may list after its first two elements. More
/// than a button or a lid has ever been seen to need.
const MAX_RESOURCES = 4;

/// A device marked for wake, and the power resources it needs on to wake.
const Waker = struct {
    device: *uacpi.Node,
    resources: [MAX_RESOURCES]?*uacpi.Node = @splat(null),
    /// Which of `resources` this service turned on, and so turns off again.
    switched_on: [MAX_RESOURCES]bool = @splat(false),
};

var wakers: [WAKERS.len]Waker = undefined;
var waker_count: usize = 0;

const STATE = @backingInt(uacpi.SleepState.suspend_to_memory);

/// Mark each present waker's event for wake. Must run before
/// `uacpi_finalize_gpe_initialization`, which enables every GPE not so
/// marked.
pub fn arm() void {
    var present: usize = 0;
    for (WAKERS) |hid| {
        const device = uacpi.firstWithHid(hid) orelse continue;
        present += 1;
        if (armOne(device)) |waker| {
            wakers[waker_count] = waker;
            waker_count += 1;
        }
    }
    if (present == 0) return;
    log.begin("platd", if (waker_count == present) .key else .warn);
    out.text("wake from ");
    out.decimal(waker_count);
    out.text(" of ");
    out.decimal(present);
    out.text(" buttons and lids");
    log.end();
}

fn armOne(device: *uacpi.Node) ?Waker {
    var answer: ?*uacpi.Object = null;
    if (uacpi.uacpi_eval_simple_package(device, "_PRW", &answer) != .ok) return null;
    defer uacpi.uacpi_object_unref(answer);

    var elements: uacpi.ObjectArray = undefined;
    if (uacpi.uacpi_object_get_package(answer, &elements) != .ok) return null;
    if (elements.count < 2) return null;

    var deepest: u64 = 0;
    if (uacpi.uacpi_object_get_integer(elements.objects[1], &deepest) != .ok) return null;

    var block: ?*uacpi.Node = null;
    const event = read(device, elements.objects[0], &block);
    const gpe = prw.gpeFor(event, deepest, STATE) orelse return null;
    if (uacpi.uacpi_setup_gpe_for_wake(block, gpe, device) != .ok) return null;

    // The power resources follow, each a reference by name (§7.3.13).
    var waker = Waker{ .device = device };
    const listed = elements.objects[2..elements.count];
    for (listed[0..@min(listed.len, MAX_RESOURCES)], &waker.resources) |element, *resource| {
        if (!uacpi.uacpi_object_is_aml_namepath(element)) continue;
        var node: ?*uacpi.Node = null;
        if (uacpi.uacpi_object_resolve_as_aml_namepath(element, device, &node) == .ok) resource.* = node;
    }
    return waker;
}
/// The first element of `_PRW`: an integer, or a package of a GPE block
/// device's path and an index, whose device is stored in `block`.
fn read(scope: *uacpi.Node, first: ?*uacpi.Object, block: *?*uacpi.Node) prw.Event {
    var index: u64 = 0;
    if (uacpi.uacpi_object_get_integer(first, &index) == .ok) return .{ .fadt = index };

    var pair: uacpi.ObjectArray = undefined;
    if (uacpi.uacpi_object_get_package(first, &pair) != .ok or pair.count < 2) return .unreadable;
    if (!uacpi.uacpi_object_is_aml_namepath(pair.objects[0])) return .unreadable;
    if (uacpi.uacpi_object_resolve_as_aml_namepath(pair.objects[0], scope, block) != .ok) return .unreadable;
    if (uacpi.uacpi_object_get_integer(pair.objects[1], &index) != .ok) return .unreadable;
    return .{ .block = index };
}

/// Let each waker wake the machine: its power resources on, then `_DSW` or
/// `_PSW`. Before `_PTS`, the order of Linux's acpi_sleep_prepare.
pub fn enableDevices() void {
    for (wakers[0..waker_count]) |*waker| {
        for (waker.resources, &waker.switched_on) |resource, *switched| {
            const node = resource orelse continue;
            // A resource already on stays on afterwards: something else may
            // depend on it, and this service did not make it so (§7.2.4).
            var on: u64 = 0;
            if (uacpi.uacpi_eval_simple_integer(node, "_STA", &on) == .ok and on != 0) continue;
            switched.* = uacpi.call(node, "_ON");
        }
        tell(waker.device, true);
    }
}

/// Take back what `enableDevices` gave, after `_WAK`, the order of Linux's
/// acpi_pm_finish.
pub fn disableDevices() void {
    for (wakers[0..waker_count]) |*waker| {
        tell(waker.device, false);
        for (waker.resources, &waker.switched_on) |resource, *switched| {
            if (!switched.*) continue;
            switched.* = false;
            _ = uacpi.call(resource, "_OFF");
        }
    }
}

fn tell(device: *uacpi.Node, enable: bool) void {
    switch (prw.switchFor(uacpi.has(device, "_DSW"), uacpi.has(device, "_PSW"), enable, STATE)) {
        .dsw => |args| _ = uacpi.callWithAll(device, "_DSW", &args),
        .psw => |on| _ = uacpi.callWith(device, "_PSW", on),
        .none => {},
    }
}

/// The events a sleeping machine listens to: every GPE off, every pending
/// status cleared, and only the ones marked for wake back on, the sequence
/// of ACPI 6.5 §16.1.6 and of uACPI's own enter_sleep_state_hw_full. A
/// status left pending wakes the machine the moment it sleeps.
pub fn beforeSleep() bool {
    if (uacpi.uacpi_disable_all_gpes() != .ok) return false;
    if (uacpi.uacpi_clear_all_events() != .ok) return false;
    return uacpi.uacpi_enable_all_wake_gpes() == .ok;
}
