//! Telling several listeners of one thing, each on its own event.
//!
//! An event is a count, and a signal releases whichever waiter reaches it
//! first: two programs waiting on one event would see one change between
//! them. So each listener is given an event of its own, and a signal goes
//! to every one. A listener that has closed its event leaves only the set's
//! own hold on it, which is how it is recognised as gone and let go of; a
//! service restarted by its supervisor takes a slot again without the old
//! one filling the set.
//!
//! What the machine's wake uses (`sleep.zig`), and what a program reaches
//! through a broadcast handle (`broadcast.zig`): the settings store telling
//! each watcher of a domain, the network service each watcher of its
//! addresses.
//!
//! Generic over the event, so it is tested on the host with a stand-in.

pub const MAX = @import("lib").limits.BROADCAST_LISTENERS;

/// `Ops` names how an event is made, held, let go of, signalled and asked
/// whether anybody else holds it: `create() ?*E`, `retain(*E)`,
/// `release(*E)`, `signal(*E)` and `shared(*E) bool`.
pub fn Listeners(comptime E: type, comptime Ops: type) type {
    return struct {
        events: [MAX]*E = undefined,
        count: usize = 0,

        const Self = @This();

        /// A new listener's event, with a hold for the caller to hand on
        /// and one the set keeps. Null when the set is full of listeners
        /// still listening, or there is no memory.
        pub fn listen(self: *Self) ?*E {
            self.forgetTheGone();
            if (self.count == MAX) return null;
            const event = Ops.create() orelse return null;
            Ops.retain(event);
            self.events[self.count] = event;
            self.count += 1;
            return event;
        }

        /// Tell every listener still listening.
        pub fn signal(self: *Self) void {
            self.forgetTheGone();
            for (self.events[0..self.count]) |event| Ops.signal(event);
        }

        /// Let every event go, as the set itself goes.
        pub fn deinit(self: *Self) void {
            for (self.events[0..self.count]) |event| Ops.release(event);
            self.count = 0;
        }

        fn forgetTheGone(self: *Self) void {
            var i: usize = 0;
            while (i < self.count) {
                if (Ops.shared(self.events[i])) {
                    i += 1;
                    continue;
                }
                Ops.release(self.events[i]);
                self.count -= 1;
                self.events[i] = self.events[self.count];
            }
        }
    };
}

const std = @import("std");
const testing = std.testing;

const Fake = struct {
    holds: u32 = 1,
    signals: u32 = 0,
    freed: bool = false,
};

var pool: [MAX + 4]Fake = undefined;
var made: usize = 0;

const FakeOps = struct {
    fn create() ?*Fake {
        if (made == pool.len) return null;
        pool[made] = .{};
        made += 1;
        return &pool[made - 1];
    }
    fn retain(e: *Fake) void {
        e.holds += 1;
    }
    fn release(e: *Fake) void {
        e.holds -= 1;
        if (e.holds == 0) e.freed = true;
    }
    fn signal(e: *Fake) void {
        e.signals += 1;
    }
    fn shared(e: *Fake) bool {
        return e.holds > 1;
    }
};

test "every listener hears every signal" {
    made = 0;
    var set: Listeners(Fake, FakeOps) = .{};
    const a = set.listen().?;
    const b = set.listen().?;
    set.signal();
    set.signal();
    try testing.expectEqual(@as(u32, 2), a.signals);
    try testing.expectEqual(@as(u32, 2), b.signals);
}

test "a listener that let go is forgotten, and its slot taken again" {
    made = 0;
    var set: Listeners(Fake, FakeOps) = .{};
    for (0..MAX) |_| _ = set.listen().?;
    try testing.expect(set.listen() == null);

    // One listener closes its event: only the set's hold is left.
    FakeOps.release(&pool[3]);
    const again = set.listen().?;
    try testing.expect(pool[3].freed);
    set.signal();
    try testing.expectEqual(@as(u32, 1), again.signals);
    try testing.expectEqual(@as(u32, 0), pool[3].signals);
}

test "the set going lets go of every event it holds" {
    made = 0;
    var set: Listeners(Fake, FakeOps) = .{};
    const a = set.listen().?;
    FakeOps.release(a);
    _ = set.listen();
    set.deinit();
    try testing.expect(pool[0].freed);
    try testing.expectEqual(@as(u32, 1), pool[1].holds);
}
