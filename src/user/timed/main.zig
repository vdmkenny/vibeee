//! timed: what time it is, learned from the network.
//!
//! A netbook of this age has usually lost the battery that kept its clock, so
//! it wakes not knowing the date. Everything dated waits on this: a file's
//! timestamp, a lease's lifetime, and a certificate's validity, which cannot
//! be judged at all by a machine that thinks it is 1970.
//!
//! One question, asked of one server at a time until one answers, then again
//! an hour later. Nothing here polls: the wait is the socket's own event with
//! a deadline, so a machine that has the time costs nothing until the next
//! ask falls due.
//!
//! Nothing is asked before there is an address to ask from. A name looked up
//! over a network that has not arrived is a question nobody will ever answer,
//! so this waits on the stack's own event and asks the moment a lease lands.

const std = @import("std");
const lib = @import("lib");
const proto = @import("proto");
const sys = @import("sys");
const quit = @import("ulib").quit;
const log = @import("ulib").log;
const out = @import("ulib").out;
const sock = @import("ulib").sock;
const time = @import("ulib").time;

const net = proto.net;
const ntp = lib.ntp;
const store = proto.settings;

/// How long to wait for one server before trying the next. A public pool
/// answers in well under a second or is not going to.
const REPLY_TIMEOUT_US: usize = 3_000_000;

/// How long to wait before trying again when nobody answered. Shorter than
/// the settled interval, because a machine that does not know the time yet
/// wants it as soon as the network is up.
const RETRY_US: usize = 60_000_000;

/// How long to wait with no address. The stack's event is what actually wakes
/// this; the deadline only covers the case where netd came up second and
/// there was no event to hold on to yet.
const NO_ADDRESS_US: usize = 15_000_000;

var settings: store.Time = .{};

export fn _start() callconv(.c) noreturn {
    timedMain();
}

fn timedMain() noreturn {
    settings = store.load("time");

    // The settings service signals a change, so a server list edited with
    // `cfg` takes effect without a restart.
    const watch = store.watch("time") catch 0;

    // The stack signals this when an interface gains or loses an address.
    // Taken again while it is missing, because netd may still have been
    // starting when this asked the first time.
    var link: u32 = net.watch() catch 0;

    while (true) {
        settings = store.load("time");
        if (link == 0) link = net.watch() catch 0;

        const slept = if (!settings.ntp)
            RETRY_US
        else if (net.haveAddress())
            round()
        else
            NO_ADDRESS_US;

        waitAWhile(&.{ watch, link }, slept);
    }
}

/// Ask each server in turn until one answers. Returns how long to wait before
/// asking again.
fn round() usize {
    const minutes: usize = @max(settings.every_minutes, 1);
    for ([_]store.Host{ settings.server1, settings.server2, settings.server3 }, 0..) |server, i| {
        if (server.isEmpty() or denied[i]) continue;
        switch (ask(server.slice())) {
            .set => return minutes * 60 * 1_000_000,
            .failed => {},
            // Never asked again until the service starts afresh.
            .denied => denied[i] = true,
            // Not asked again before the next full round.
            .slow_down => return minutes * 60 * 1_000_000,
        }
    }

    log.warn("timed", "no time server answered");
    return RETRY_US;
}

/// The servers that answered with a kiss of death saying not to ask again,
/// by their place in the settings. Forgotten when the service restarts.
var denied: [3]bool = @splat(false);

const Asked = enum { set, failed, denied, slow_down };

/// One exchange with one server.
fn ask(name: []const u8) Asked {
    const address = sock.resolve(name) catch return .failed;

    const s = sock.Sock.udp(address.addr, ntp.PORT, 0) catch {
        log.warn("timed", "no socket");
        return .failed;
    };
    defer s.close();

    var nonce: [8]u8 = undefined;
    if (!sys.random(&nonce)) return .failed;
    const asked = std.mem.bytesToValue(ntp.Timestamp, &nonce);
    const question = ntp.Packet.request(asked);
    if (!s.sendDatagram(address.addr, ntp.PORT, question.bytes())) {
        log.warn("timed", "send refused");
        return .failed;
    }

    // The socket's event carries every piece of news about it, the question
    // leaving among them, so waking is not the same as being answered. Wait
    // until the answer is actually there or the deadline passes.
    var buf: [128]u8 = @splat(0);
    const answer = waitForReply(s, address.addr, &buf) orelse return .failed;

    const epoch_us = ntp.timeFrom(buf[0..@min(answer.len, buf.len)], asked) catch |refusal| {
        log.begin("timed", .warn);
        out.text(name);
        out.text(": ");
        out.text(ntp.why(refusal));
        log.end();
        return switch (refusal) {
            error.Denied => .denied,
            error.SlowDown => .slow_down,
            else => .failed,
        };
    };

    if (!sys.setRealtimeMicros(epoch_us, "ntp")) {
        log.warn("timed", "the kernel would not take the time");
        return .failed;
    }

    say(name, epoch_us);
    return .set;
}

/// The server's answer, or nothing by the deadline.
///
/// A datagram from anywhere else is somebody else's or somebody guessing, so
/// it is dropped and the wait goes on rather than counting as the answer.
fn waitForReply(s: sock.Sock, from: u32, buf: []u8) ?sock.Sock.Datagram {
    var one: [1]u32 = .{s.waitHandle()};
    const deadline = sys.clockMicros() + REPLY_TIMEOUT_US;

    while (true) {
        while (s.recvDatagram(buf)) |answer| {
            if (answer.addr == from and answer.port == ntp.PORT) return answer;
        }

        const now = sys.clockMicros();
        if (now >= deadline) {
            log.warn("timed", "no reply in time");
            return null;
        }
        _ = sys.waitMany(&one, @intCast(deadline - now)) catch {};
    }
}

fn say(name: []const u8, epoch_us: i64) void {
    var when: [32]u8 = undefined;
    log.begin("timed", .key);
    out.text(time.stampNamed(&when, @divFloor(epoch_us, 1_000_000)));
    out.text(" from ");
    out.text(name);
    log.end();
}

/// Sleep until the next ask falls due, or until something worth waking for
/// happens: the settings changed, or an address arrived.
fn waitAWhile(events: []const u32, micros: usize) void {
    var sources: [3]u32 = undefined;
    var count: usize = 0;
    for (events) |handle| {
        if (handle == 0) continue;
        sources[count] = handle;
        count += 1;
    }
    // And the supervisor's request to go, which a clock has nothing to
    // finish before answering.
    const asked = quit_event orelse blk: {
        const handle = quit.event();
        quit_event = handle;
        break :blk handle;
    };
    if (asked != 0) {
        sources[count] = asked;
        count += 1;
    }

    if (count == 0) {
        sys.sleepMicros(@intCast(micros));
        return;
    }
    const woke = sys.waitMany(sources[0..count], micros) catch return;
    if (asked != 0 and sources[woke] == asked) sys.exit(0);
}

/// The request to go, taken once: null until asked for, zero when refused.
var quit_event: ?u32 = null;
