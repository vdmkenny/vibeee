//! What the interrupt handler may not do itself.
//!
//! uACPI dispatches a general-purpose event or a notification by handing a
//! closure to `uacpi_kernel_schedule_work`, and that closure runs AML. The
//! handler that schedules it is itself running inside the interpreter's
//! dispatch, and the interpreter does not survive being entered from inside
//! itself: the closure has to run later, on the one thread, from the top of
//! the loop.
//!
//! So scheduling queues here, and the serve loop drains. The queue wakes the
//! same `wait_many` the loop already sleeps in. Each item is storage its
//! owner made in advance, so queueing never allocates and never drops work.

const deferred = @import("deferred.zig");
const sys = @import("sys");

pub const Item = deferred.Item;
pub const Handler = deferred.Handler;

var queue = deferred.Queue{};

/// Signalled on submit, waited on by the serve loop.
pub var event: u32 = 0;

pub fn init() void {
    if (sys.eventCreate()) |handle| event = handle else |_| {}
}

/// Queue `item` to run `run(context)` from the top of the loop. Called from
/// inside uACPI's dispatch, so it queues and wakes and nothing more. An item
/// already queued stays queued once.
pub fn submit(item: *Item, run: Handler, context: ?*anyopaque) void {
    if (!queue.submit(item, .{ .run = run, .context = context })) return;
    if (event != 0) sys.eventSignal(event);
}

/// Take an item off the queue before it is freed.
pub fn cancel(item: *Item) void {
    queue.cancel(item);
}

/// Run everything waiting. Top of the loop only: the items are AML.
pub fn drain() void {
    queue.drain();
}
