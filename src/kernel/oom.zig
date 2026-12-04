//! What happens when physical memory runs out.
//!
//! The page allocator says so the moment a frame is asked for and none is
//! left, and does nothing else: it may be inside any part of the kernel
//! with interrupts off. A thread of this module's own wakes on that, picks
//! the program to end with `oom/choose.zig`, ends it and says which, so the
//! memory it held comes back and the rest of the machine keeps going. The
//! request that found nothing has already failed by then, which its caller
//! reports the way it reports any shortage.

const console = @import("console.zig");
const event = @import("event.zig");
const hal = @import("hal.zig");
const sched = @import("sched.zig");
const thread_mod = @import("sched/thread.zig");
const choose = @import("oom/choose.zig");

var short: event.Event = .{};

/// For the page allocator, when a frame is wanted and none is left. Safe
/// with interrupts off: it only signals.
pub fn noticed() void {
    short.signal();
}

/// Start the thread that answers a shortage.
pub fn start() void {
    _ = sched.spawn("oom", .interactive, answer, 0, 8192) catch {
        console.warn("memory: nothing will end a program when memory runs out", .{});
    };
}

fn answer(_: usize) callconv(.c) void {
    while (true) {
        short.waitOne(null) catch continue;
        // A burst of failed requests is one shortage.
        {
            const flags = hal.saveAndDisableInterrupts();
            defer hal.restoreInterrupts(flags);
            short.count = 0;
        }
        endOne();
    }
}

/// More threads than this machine runs; any past it are not considered.
const MAX_CANDIDATES = 96;

fn endOne() void {
    var list: [MAX_CANDIDATES]choose.Candidate = undefined;
    var count: usize = 0;
    {
        const flags = hal.saveAndDisableInterrupts();
        defer hal.restoreInterrupts(flags);
        var node = thread_mod.first();
        while (node) |t| : (node = t.all_next) {
            if (count == list.len) break;
            if (t.state == .dead) continue;
            list[count] = .{
                .id = t.id,
                .bytes = t.space.mappedBytes(),
                .system = t.space.pd_phys == 0 or t.system or t.id == sched.initId(),
                .ending = t.killed or t.exiting,
            };
            count += 1;
        }
    }

    if (!choose.shouldChoose(list[0..count])) return;
    const id = choose.victim(list[0..count]) orelse {
        console.warn("memory: none left, and no program that may be ended", .{});
        return;
    };
    const chosen = for (list[0..count]) |c| {
        if (c.id == id) break c;
    } else return;

    var name_buf: [32]u8 = undefined;
    const name = nameOf(id, &name_buf);
    sched.kill(id) catch return;
    console.warn("memory: none left; ended {s} ({d} KiB)", .{ name, chosen.bytes / 1024 });
}

fn nameOf(id: u32, buf: []u8) []const u8 {
    const flags = hal.saveAndDisableInterrupts();
    defer hal.restoreInterrupts(flags);
    const t = thread_mod.find(id) orelse return "?";
    const n = t.name();
    const len = @min(n.len, buf.len);
    @memcpy(buf[0..len], n[0..len]);
    return buf[0..len];
}
