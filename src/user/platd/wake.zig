//! What may wake the machine from suspend, and the general-purpose events
//! that carry it.
//!
//! The buttons and the lid are the devices a person wakes a machine with.
//! Each names its wake event in `_PRW` (ACPI 6.5 §7.3.13); the ones that can
//! wake from suspend to memory are marked with uACPI before the GPEs are
//! finalised, which keeps them off while the machine runs and lets
//! `beforeSleep` turn them on alone. Linux's button driver marks the same
//! three devices as wake sources.

const log = @import("ulib").log;
const out = @import("ulib").out;
const prw = @import("prw.zig");
const uacpi = @import("uacpi.zig");

const WAKERS = [_][*:0]const u8{ "PNP0C0C", "PNP0C0E", "PNP0C0D" };

/// Mark each present waker's event for wake. Must run before
/// `uacpi_finalize_gpe_initialization`, which enables every GPE not so
/// marked.
pub fn arm() void {
    var present: usize = 0;
    var armed: usize = 0;
    for (WAKERS) |hid| {
        const device = uacpi.firstWithHid(hid) orelse continue;
        present += 1;
        if (armOne(device)) armed += 1;
    }
    if (present == 0) return;
    log.begin("platd", if (armed == present) .key else .warn);
    out.text("wake from ");
    out.decimal(armed);
    out.text(" of ");
    out.decimal(present);
    out.text(" buttons and lids");
    log.end();
}

fn armOne(device: *uacpi.Node) bool {
    var answer: ?*uacpi.Object = null;
    if (uacpi.uacpi_eval_simple_package(device, "_PRW", &answer) != .ok) return false;
    defer uacpi.uacpi_object_unref(answer);

    var elements: uacpi.ObjectArray = undefined;
    if (uacpi.uacpi_object_get_package(answer, &elements) != .ok) return false;
    if (elements.count < 2) return false;

    var deepest: u64 = 0;
    if (uacpi.uacpi_object_get_integer(elements.objects[1], &deepest) != .ok) return false;

    var block: ?*uacpi.Node = null;
    const event = read(device, elements.objects[0], &block);
    const gpe = prw.gpeFor(event, deepest, @backingInt(uacpi.SleepState.suspend_to_memory)) orelse
        return false;
    return uacpi.uacpi_setup_gpe_for_wake(block, gpe, device) == .ok;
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

/// The events a sleeping machine listens to: every GPE off, every pending
/// status cleared, and only the ones marked for wake back on, the sequence
/// of ACPI 6.5 §16.1.6 and of uACPI's own enter_sleep_state_hw_full. A
/// status left pending wakes the machine the moment it sleeps.
pub fn beforeSleep() bool {
    if (uacpi.uacpi_disable_all_gpes() != .ok) return false;
    if (uacpi.uacpi_clear_all_events() != .ok) return false;
    return uacpi.uacpi_enable_all_wake_gpes() == .ok;
}
