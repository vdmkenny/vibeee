//! A broadcast: one thing a program tells, and every program listening
//! hears, each on an event of its own (`listeners.zig`).
//!
//! What a service with many watchers holds: the settings store has one per
//! domain, the network service one for its addresses. The service keeps the
//! broadcast; each watcher is handed a listening event over its channel and
//! waits on it as on any other. The broadcast stays with the process that
//! made it and is not handed on, so only that process can signal it.

const event = @import("event.zig");
const hal = @import("hal.zig");
const heap = @import("heap.zig");

pub const Broadcast = struct {
    listeners: event.Listeners = .{},
};

pub fn create() ?*Broadcast {
    const made = heap.allocator.create(Broadcast) catch return null;
    made.* = .{};
    return made;
}

/// The broadcast's holder closed it: every listener's event is let go of,
/// and a listener still holding one keeps its own until it closes it.
pub fn release(b: *Broadcast) void {
    const flags = hal.saveAndDisableInterrupts();
    b.listeners.deinit();
    hal.restoreInterrupts(flags);
    heap.allocator.destroy(b);
}

/// A new listener's event, held once for the caller.
pub fn listen(b: *Broadcast) ?*event.Event {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);
    return b.listeners.listen();
}

pub fn signal(b: *Broadcast) void {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);
    b.listeners.signal();
}
