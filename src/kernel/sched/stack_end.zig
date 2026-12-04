//! The far end of a kernel stack, marked so an overrun is caught.
//!
//! Kernel stacks come from the heap with nothing unmapped below them, so a
//! thread that runs past the end of its stack writes into whatever the
//! allocator placed there, often another thread's stack, and the fault
//! surfaces later in that other thread. A band of known words at the lowest
//! addresses of every stack, checked each time its thread is switched away
//! from, turns that into a stop that names the thread that overran. A band
//! rather than one word, because a deep frame reserves space it does not
//! write and can step over a single word. Linux does the same with one
//! word, STACK_END_MAGIC, checked in schedule_debug (kernel/sched/core.c,
//! task_stack_end_corrupted).

const std = @import("std");

pub const MAGIC: u32 = 0x57AC_E2D0;

/// Words in the band. A thread can use this much less of its stack than it
/// was given.
pub const WORDS = 64;

const Band = [WORDS]u32;

fn band(stack: []u8) ?*align(1) Band {
    if (stack.len < @sizeOf(Band)) return null;
    return std.mem.bytesAsValue(Band, stack[0..@sizeOf(Band)]);
}

/// Write the band. A stack too small to hold it is left alone and always
/// reads as intact.
pub fn mark(stack: []u8) void {
    const words = band(stack) orelse return;
    words.* = @splat(MAGIC);
}

/// Whether the band is still whole.
pub fn intact(stack: []u8) bool {
    const words = band(stack) orelse return true;
    for (words) |word| if (word != MAGIC) return false;
    return true;
}

test "a marked stack is intact until its far end is written" {
    var stack: [1024]u8 = @splat(0);
    try std.testing.expect(!intact(&stack));
    mark(&stack);
    try std.testing.expect(intact(&stack));
    // Writing near the top, where a stack is used, leaves the band alone.
    stack[1023] = 0xFF;
    stack[@sizeOf(Band)] = 0xFF;
    try std.testing.expect(intact(&stack));
    // An overrun anywhere in the band is seen, not only at its last word.
    stack[@sizeOf(Band) - 1] = 0x11;
    try std.testing.expect(!intact(&stack));
    mark(&stack);
    stack[1] = 0x11;
    try std.testing.expect(!intact(&stack));
}

test "a stack with no room for the band reads as intact" {
    var tiny: [8]u8 = @splat(0);
    mark(&tiny);
    try std.testing.expectEqual(@as(u8, 0), tiny[0]);
    try std.testing.expect(intact(&tiny));
    try std.testing.expect(intact(&.{}));
}
