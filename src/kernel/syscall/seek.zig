//! Where a seek lands.
//!
//! The decision half of `sys_seek`. The position a handle keeps is 64 bits,
//! but the call returns it as a signed word, so on a 32-bit machine a
//! position at 2 GiB or past it cannot be returned. Such a seek is refused,
//! as is one before the start; the handle keeps its position. POSIX lseek
//! refuses the first with EOVERFLOW and the second with EINVAL; this ABI
//! has only EINVAL for both.

const Whence = @import("lib").syscalls.Whence;

/// The position `displacement` from `whence`, or null when it is before the
/// start or does not fit a non-negative `isize`.
pub fn target(whence: Whence, current: u64, size: u64, displacement: isize) ?u64 {
    const base: u64 = switch (whence) {
        .start => 0,
        .current => current,
        .end => size,
    };
    const moved: i128 = @as(i128, base) + displacement;
    if (moved < 0 or moved > std.math.maxInt(isize)) return null;
    return @intCast(moved);
}

const std = @import("std");

test "each whence counts from its own base" {
    try std.testing.expectEqual(@as(?u64, 5), target(.start, 100, 200, 5));
    try std.testing.expectEqual(@as(?u64, 95), target(.current, 100, 200, -5));
    try std.testing.expectEqual(@as(?u64, 210), target(.end, 100, 200, 10));
}

test "a position before the start is refused" {
    try std.testing.expectEqual(@as(?u64, null), target(.current, 3, 200, -4));
    try std.testing.expectEqual(@as(?u64, 0), target(.current, 3, 200, -3));
}

test "a position the result cannot carry is refused" {
    const top: u64 = std.math.maxInt(isize);
    try std.testing.expectEqual(@as(?u64, top), target(.start, 0, 0, std.math.maxInt(isize)));
    try std.testing.expectEqual(@as(?u64, null), target(.current, top, 0, 1));
    try std.testing.expectEqual(@as(?u64, null), target(.end, 0, top + 1, 0));
}
