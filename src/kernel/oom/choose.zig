//! Which program ends when memory runs out.
//!
//! The decision half of `oom.zig`. The largest program that is not part of
//! the system: a service `init` started, `init` itself and the kernel's own
//! threads are never chosen, because each of them is something every other
//! program depends on and nothing restarts the machine's own parts as well
//! as their supervisor does. Size is the address space a process holds, the
//! figure `ps` shows. Linux's OOM killer picks by a score of the same kind,
//! out_of_memory in mm/oom_kill.c, with its own exemptions.

/// What the choice needs to know about one thread.
pub const Candidate = struct {
    id: u32,
    /// Bytes its address space holds. Threads of one process share a space
    /// and report the same figure.
    bytes: usize,
    /// Part of the system: `init`, a service it started, or a kernel thread.
    system: bool,
    /// Already ending, so ending it again frees nothing more.
    ending: bool,
};

/// The program to end, or null when there is nothing that may be ended.
/// The first of equals is kept, so the answer does not depend on how the
/// list happened to be ordered past that.
pub fn victim(candidates: []const Candidate) ?u32 {
    var best: ?Candidate = null;
    for (candidates) |c| {
        if (c.system or c.ending or c.bytes == 0) continue;
        if (best == null or c.bytes > best.?.bytes) best = c;
    }
    return if (best) |b| b.id else null;
}

/// Whether to look for a victim at all. A program already chosen and still
/// on its way out holds memory that is about to come back, and choosing a
/// second one in the meantime would end two programs for one shortage.
pub fn shouldChoose(candidates: []const Candidate) bool {
    for (candidates) |c| {
        if (c.ending and !c.system and c.bytes > 0) return false;
    }
    return true;
}

const std = @import("std");

fn app(id: u32, bytes: usize) Candidate {
    return .{ .id = id, .bytes = bytes, .system = false, .ending = false };
}

test "the largest program is chosen" {
    const all = [_]Candidate{ app(5, 100), app(6, 900), app(7, 300) };
    try std.testing.expectEqual(@as(?u32, 6), victim(&all));
}

test "the system's own parts are never chosen, however large" {
    var service = app(2, 9000);
    service.system = true;
    const all = [_]Candidate{ service, app(8, 10) };
    try std.testing.expectEqual(@as(?u32, 8), victim(&all));
    try std.testing.expectEqual(@as(?u32, null), victim(&.{service}));
}

test "a program already ending is not chosen, and holds the next choice back" {
    var going = app(4, 5000);
    going.ending = true;
    const all = [_]Candidate{ going, app(9, 200) };
    try std.testing.expectEqual(@as(?u32, 9), victim(&all));
    try std.testing.expect(!shouldChoose(&all));
    try std.testing.expect(shouldChoose(&.{app(9, 200)}));
}

test "the first of equals is kept" {
    const all = [_]Candidate{ app(3, 400), app(1, 400) };
    try std.testing.expectEqual(@as(?u32, 3), victim(&all));
}
