//! Deferred work, as a queue of items the caller owns.
//!
//! uACPI creates a work item ahead of the moment it needs one and later hands
//! it back with a handler and a context to run. The item is the storage, so
//! queueing allocates nothing and cannot fail: the queue links items, it does
//! not hold them.
//!
//! No I/O here, so every rule of the contract is a host test. `work.zig` holds
//! the one queue `platd` runs and wakes the serve loop.

const std = @import("std");

pub const Handler = *const fn (?*anyopaque) callconv(.c) void;

/// What an item runs once it is reached.
pub const Job = struct {
    run: Handler,
    context: ?*anyopaque,
};

/// One piece of work, owned by whoever created it.
pub const Item = struct {
    /// Set while the item is queued, cleared just before it runs.
    job: ?Job = null,
    node: std.DoublyLinkedList.Node = .{},

    pub fn pending(self: *const Item) bool {
        return self.job != null;
    }
};

pub const Queue = struct {
    waiting: std.DoublyLinkedList = .{},
    draining: bool = false,

    /// Queue `item` to run `job`. False when the item is already queued: it
    /// runs once for however many times it was submitted before running,
    /// and keeps the job it was first given.
    pub fn submit(self: *Queue, item: *Item, job: Job) bool {
        if (item.pending()) return false;
        item.job = job;
        self.waiting.append(&item.node);
        return true;
    }

    /// Take `item` off the queue if it is on it, so it can be freed.
    pub fn cancel(self: *Queue, item: *Item) void {
        if (!item.pending()) return;
        self.waiting.remove(&item.node);
        item.job = null;
    }

    /// Run everything queued, including whatever the work queues as it runs.
    ///
    /// The job is taken out of the item before it runs, because a handler may
    /// queue its own item again or free it: nothing reads the item after the
    /// call. A drain that finds one already running leaves the work to it.
    pub fn drain(self: *Queue) void {
        if (self.draining) return;
        self.draining = true;
        defer self.draining = false;

        while (self.waiting.popFirst()) |node| {
            const item: *Item = @fieldParentPtr("node", node);
            const job = item.job.?;
            item.job = null;
            job.run(job.context);
        }
    }

    pub fn empty(self: *const Queue) bool {
        return self.waiting.first == null;
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// What the handlers below record and act on.
const Trace = struct {
    ran: [8]u8 = undefined,
    count: usize = 0,
    queue: *Queue,
    again: ?*Item = null,
    freed: ?*Item = null,
    nested_drain: bool = false,

    fn note(self: *Trace, tag: u8) void {
        self.ran[self.count] = tag;
        self.count += 1;
    }

    fn seen(self: *const Trace) []const u8 {
        return self.ran[0..self.count];
    }
};

const Tagged = struct {
    trace: *Trace,
    tag: u8,
};

fn record(context: ?*anyopaque) callconv(.c) void {
    const tagged: *Tagged = @ptrCast(@alignCast(context.?));
    tagged.trace.note(tagged.tag);
}

/// Queues its own item again the first time it runs.
fn requeue(context: ?*anyopaque) callconv(.c) void {
    const tagged: *Tagged = @ptrCast(@alignCast(context.?));
    tagged.trace.note(tagged.tag);
    if (tagged.trace.again) |item| {
        tagged.trace.again = null;
        _ = tagged.trace.queue.submit(item, .{ .run = record, .context = context });
    }
}

/// Overwrites its own item, which is what freeing it amounts to here.
fn release(context: ?*anyopaque) callconv(.c) void {
    const tagged: *Tagged = @ptrCast(@alignCast(context.?));
    tagged.trace.note(tagged.tag);
    if (tagged.trace.freed) |item| item.* = undefined;
}

fn drainInside(context: ?*anyopaque) callconv(.c) void {
    const tagged: *Tagged = @ptrCast(@alignCast(context.?));
    tagged.trace.note(tagged.tag);
    tagged.trace.queue.drain();
    tagged.trace.nested_drain = true;
}

test "work runs in the order it was queued" {
    var queue = Queue{};
    var trace = Trace{ .queue = &queue };
    var items = [_]Item{ .{}, .{}, .{} };
    var tags = [_]Tagged{ .{ .trace = &trace, .tag = 'a' }, .{ .trace = &trace, .tag = 'b' }, .{ .trace = &trace, .tag = 'c' } };

    for (&items, &tags) |*item, *tag| try testing.expect(queue.submit(item, .{ .run = record, .context = tag }));
    queue.drain();

    try testing.expectEqualStrings("abc", trace.seen());
    try testing.expect(queue.empty());
    for (&items) |*item| try testing.expect(!item.pending());
}

test "an item already queued runs once with its first job" {
    var queue = Queue{};
    var trace = Trace{ .queue = &queue };
    var item = Item{};
    var first = Tagged{ .trace = &trace, .tag = '1' };
    var second = Tagged{ .trace = &trace, .tag = '2' };

    try testing.expect(queue.submit(&item, .{ .run = record, .context = &first }));
    try testing.expect(!queue.submit(&item, .{ .run = record, .context = &second }));
    queue.drain();

    try testing.expectEqualStrings("1", trace.seen());
}

test "a handler may queue its own item again and it runs in the same drain" {
    var queue = Queue{};
    var item = Item{};
    var trace = Trace{ .queue = &queue, .again = &item };
    var tag = Tagged{ .trace = &trace, .tag = 'r' };

    try testing.expect(queue.submit(&item, .{ .run = requeue, .context = &tag }));
    queue.drain();

    try testing.expectEqualStrings("rr", trace.seen());
    try testing.expect(queue.empty());
}

test "a handler may free its own item" {
    var queue = Queue{};
    var item = Item{};
    var later = Item{};
    var trace = Trace{ .queue = &queue, .freed = &item };
    var gone = Tagged{ .trace = &trace, .tag = 'f' };
    var next = Tagged{ .trace = &trace, .tag = 'n' };

    try testing.expect(queue.submit(&item, .{ .run = release, .context = &gone }));
    try testing.expect(queue.submit(&later, .{ .run = record, .context = &next }));
    queue.drain();

    try testing.expectEqualStrings("fn", trace.seen());
}

test "a cancelled item does not run and can be queued again" {
    var queue = Queue{};
    var trace = Trace{ .queue = &queue };
    var kept = Item{};
    var dropped = Item{};
    var a = Tagged{ .trace = &trace, .tag = 'k' };
    var b = Tagged{ .trace = &trace, .tag = 'd' };

    try testing.expect(queue.submit(&dropped, .{ .run = record, .context = &b }));
    try testing.expect(queue.submit(&kept, .{ .run = record, .context = &a }));
    queue.cancel(&dropped);
    try testing.expect(!dropped.pending());
    queue.cancel(&dropped);
    queue.drain();
    try testing.expectEqualStrings("k", trace.seen());

    try testing.expect(queue.submit(&dropped, .{ .run = record, .context = &b }));
    queue.drain();
    try testing.expectEqualStrings("kd", trace.seen());
}

test "a drain from inside a handler leaves the rest to the outer one" {
    var queue = Queue{};
    var trace = Trace{ .queue = &queue };
    var first = Item{};
    var second = Item{};
    var inner = Tagged{ .trace = &trace, .tag = 'i' };
    var after = Tagged{ .trace = &trace, .tag = 'a' };

    try testing.expect(queue.submit(&first, .{ .run = drainInside, .context = &inner }));
    try testing.expect(queue.submit(&second, .{ .run = record, .context = &after }));
    queue.drain();

    try testing.expect(trace.nested_drain);
    try testing.expectEqualStrings("ia", trace.seen());
}
