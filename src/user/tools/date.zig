//! date: print, set or sync the wall-clock time, and say where it came
//! from.

const std = @import("std");
const civil = @import("lib").civil;
const clock = @import("proto").clock;
const sys = @import("sys");
const out = @import("ulib").out;
const info = @import("ulib").info;
const time = @import("ulib").time;
const zone = @import("ulib").zone;

pub fn run(args: []const []const u8) void {
    if (args.len > 0 and std.mem.eql(u8, args[0], "sync")) return sync();
    if (args.len > 0 and std.mem.eql(u8, args[0], "set")) return set(args[1..]);

    const seconds = blk: {
        const us = sys.realtimeMicros() orelse {
            out.text("date: the clock has not been set\n");
            out.text("      no working real-time clock was found at boot; file\n");
            out.text("      timestamps will be wrong until one is\n");
            out.flush();
            return;
        };
        break :blk @divFloor(us, 1_000_000);
    };

    if (args.len > 0 and (std.mem.eql(u8, args[0], "epoch") or std.mem.eql(u8, args[0], "-e"))) {
        // The raw number, for scripting and for checking the conversion.
        out.decimal(@intCast(seconds));
        out.byte('\n');
        out.flush();
        return;
    }

    time.writeStamp(seconds);
    out.byte('\n');
    out.text("zone    ");
    out.text(zone.here().name);
    out.byte('\n');

    var buf: [64]u8 = @splat(0);
    const source = info.ask("clock", &buf);
    if (source.len > 0) {
        out.text("source  ");
        out.text(source);
        out.byte('\n');
    }

    out.flush();
}

fn sync() void {
    clock.sync() catch |why| return refused(why);
    shown();
}

/// `date set 2026-12-06 14:30`, in local time.
fn set(args: []const []const u8) void {
    const local = if (args.len == 2) civil.parse(args[0], args[1]) else null;
    const when = local orelse {
        out.text("usage: date set YYYY-MM-DD HH:MM[:SS]\n");
        out.flush();
        return;
    };
    clock.set(time.fromWall(when) * 1_000_000) catch |why| return refused(why);
    shown();
}

fn shown() void {
    time.writeStamp(time.now());
    out.byte('\n');
    out.flush();
}

fn refused(why: clock.link.CallError) void {
    out.text(switch (why) {
        error.NoService => "date: timed is not running\n",
        error.Refused => "date: time not accepted\n",
        error.Automatic => "date: automatic time is on (cfg set time.ntp false)\n",
        error.Manual => "date: automatic time is off (cfg set time.ntp true)\n",
        error.Unanswered => "date: no time server answered (log timed)\n",
    });
    out.flush();
}
