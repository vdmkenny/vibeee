//! Time, in the two shapes C asks for it.
//!
//! No timezone database and no `localtime`: this machine has one clock, kept
//! in UTC, and a table of the world's daylight-saving rules is megabytes to
//! answer a question the settings can answer in a line. `gmtime` is here
//! because breaking a timestamp into fields is arithmetic, and that much is
//! worth having.

const std = @import("std");
const civil = @import("lib").civil;
const errno = @import("errno.zig");
const sys = @import("sys");
const ulib = @import("ulib");

pub const CLOCK_REALTIME = 0;
pub const CLOCK_MONOTONIC = 1;

pub const Timespec = extern struct {
    tv_sec: c_long,
    tv_nsec: c_long,
};

pub const Timeval = extern struct {
    tv_sec: c_long,
    tv_usec: c_long,
};

pub const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    /// Seconds east of UTC: none, since there is no local time to be
    /// different from. A port reads it, so it is here and it is nought.
    tm_gmtoff: c_long,
    /// The name of the zone, such as it is.
    tm_zone: ?[*:0]const u8,
};

export fn clock_gettime(which: c_int, out: *Timespec) callconv(.c) c_int {
    const micros: i64 = switch (which) {
        CLOCK_MONOTONIC => @intCast(sys.clockMicros()),
        CLOCK_REALTIME => sys.realtimeMicros() orelse 0,
        else => return @intCast(errno.fail(errno.EINVAL)),
    };

    out.tv_sec = @intCast(@divFloor(micros, 1_000_000));
    out.tv_nsec = @intCast(@mod(micros, 1_000_000) * 1000);
    return 0;
}

export fn gettimeofday(out: *Timeval, timezone: ?*anyopaque) callconv(.c) c_int {
    _ = timezone; // Obsolete in POSIX, and there is nothing to put in it.

    const micros = sys.realtimeMicros() orelse 0;
    out.tv_sec = @intCast(@divFloor(micros, 1_000_000));
    out.tv_usec = @intCast(@mod(micros, 1_000_000));
    return 0;
}

export fn time(out: ?*c_long) callconv(.c) c_long {
    const seconds: c_long = @intCast(ulib.time.now());
    if (out) |slot| slot.* = seconds;
    return seconds;
}

export fn nanosleep(wanted: *const Timespec, left: ?*Timespec) callconv(.c) c_int {
    // Worked out in sixty-four bits: a `time_t` here is thirty-two, and
    // any sleep from about half an hour up wrapped to a negative count of
    // microseconds. Whatever the kernel can be asked to wait for is the
    // ceiling, since a sleep longer than that is one nobody comes back
    // from anyway.
    const micros = @as(i64, wanted.tv_sec) * 1_000_000 + @divTrunc(wanted.tv_nsec, 1000);
    if (micros > 0) sys.sleepMicros(@intCast(@min(micros, std.math.maxInt(usize))));
    // Nothing interrupts a sleep here, so none of it is ever left.
    if (left) |slot| slot.* = .{ .tv_sec = 0, .tv_nsec = 0 };
    return 0;
}

var broken: Tm = undefined;
var zone_name: [16:0]u8 = @splat(0);

/// In the zone the settings name, as `ulib.time` reads every other clock.
export fn localtime_r(seconds: *const c_long, out: *Tm) callconv(.c) *Tm {
    out.* = brokenOf(ulib.time.wall(seconds.*));
    return out;
}

export fn gmtime(seconds: *const c_long) callconv(.c) *Tm {
    broken = brokenOf(ulib.time.readingIn(@import("lib").tz.universal, seconds.*));
    return &broken;
}

export fn localtime(seconds: *const c_long) callconv(.c) *Tm {
    broken = brokenOf(ulib.time.wall(seconds.*));
    return &broken;
}

fn brokenOf(r: ulib.time.Reading) Tm {
    const name = r.shift.name[0..@min(r.shift.name.len, zone_name.len)];
    @memcpy(zone_name[0..name.len], name);
    zone_name[name.len] = 0;
    return .{
        .tm_sec = @intCast(r.civil.second),
        .tm_min = @intCast(r.civil.minute),
        .tm_hour = @intCast(r.civil.hour),
        .tm_mday = @intCast(r.civil.day),
        .tm_mon = @as(c_int, @intCast(r.civil.month)) - 1,
        .tm_year = @as(c_int, @intCast(r.civil.year)) - 1900,
        .tm_wday = @intCast(r.weekday),
        .tm_yday = @intCast(civil.daysFromCivil(r.civil.year, r.civil.month, r.civil.day) - civil.daysFromCivil(r.civil.year, 1, 1)),
        .tm_isdst = @intFromBool(r.daylight),
        .tm_gmtoff = r.shift.east,
        .tm_zone = &zone_name,
    };
}
