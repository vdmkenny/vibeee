//! init, process 1, the service supervisor.
//!
//! Starts what `/etc/services` declares, in dependency order, and keeps it
//! running. Everything else in userspace is a descendant of this process.
//!
//! **Not s6, and not for lack of respect.** Daemontools-style supervision
//! assumes fork, signals and Unix sockets, and this system deliberately has
//! none of the three (design/00-vibeee.md §12). What it does have is native
//! `spawn` and `wait`, which is all a supervisor actually needs, and building
//! against them directly gets dependency-aware restart in a few hundred lines
//! rather than bolting it onto a model that fights us.
//!
//! **Reaping is the other half of the job.** When any process dies its
//! children are re-parented onto this one, and a corpse holds its stack and
//! its exit status until someone collects it. init's wait loop is what
//! collects them, so a crashing service cannot leak the memory of everything
//! it started. That is why the loop waits for *any* child rather than for the
//! services it knows about: most of what it reaps, it never started.

const std = @import("std");
const lib = @import("lib");
const sys = @import("sys");
const log = @import("ulib").log;
const out = @import("ulib").out;
const command = @import("ulib").command;
const config = @import("ulib").config;
const info = @import("ulib").info;
const str = @import("ulib").str;

const CONFIG_PATH = "/etc/services";

/// Enough for the whole service table. Read once and kept, so every string in
/// a `Service` is a slice into it rather than a copy, which is what makes the
/// parser allocation-free.
/// The whole service table, read in one go. The size is `lib.limits`', so
/// the build can measure the shipped file against the same number.
var config_buf: [lib.limits.SERVICES_FILE_MAX]u8 = @splat(0);

pub const Restart = enum {
    /// Run once; leave it alone when it exits.
    never,
    /// Restart only if it exited non-zero. The default: a service that exits
    /// cleanly has usually decided it was not needed.
    on_failure,
    /// Restart whatever the status. What a shell wants.
    always,
};

/// One service, and the schema the parser is generated from.
///
/// The field names *are* the manifest keys and the field types *are* the value
/// grammar: `parseInto` walks this with `std.meta.fields`, so adding an option
/// means adding a field here and nothing else. A hand-written key table would
/// be a second place to forget.
pub const Service = struct {
    name: []const u8 = "",
    binary: []const u8 = "",
    /// Comma-separated service names, or targets, that must be up first.
    needs: []const u8 = "",
    /// The `/svc` name this service registers, if any. Declaring it lets init
    /// wait for the service to be genuinely ready rather than merely started.
    provides: []const u8 = "",
    /// The target this service belongs to, if any: the named group the boot
    /// itself is made of. A target is reached once everything belonging to
    /// it is running, and services name it in `needs` to order themselves
    /// behind it. A service in no target starts only once the boot's targets
    /// are reached, from init's supervising loop, because its first hardware
    /// touch belongs after the boot's own.
    target: []const u8 = "",
    restart: Restart = .on_failure,
    /// Comma-separated capability names, from `Caps` in the syscall ABI. Empty
    /// leaves the service with everything init has, which is what a service
    /// that predates anyone thinking about this gets.
    caps: []const u8 = "",
};

/// Room for the shipped set and a few more: the file is the source of truth
/// and running out of slots silently is the one way it could lie.
const MAX_SERVICES = lib.limits.MAX_SERVICES;

const State = struct {
    service: Service = .{},
    pid: u32 = 0,
    started_us: u64 = 0,
    /// Consecutive failures that happened too fast to be real work.
    flapping: u32 = 0,
    phase: Phase = .down,
    /// When one that was asked to stop is ended if it has not gone. Zero
    /// while nothing has been asked of it.
    stop_deadline_us: u64 = 0,
    /// Whether it should start at all. `stopped` is for this boot; this is
    /// for every one after it, and is what `/etc/disabled` records.
    enabled: bool = true,
};

/// Where a service is in its life. One value, because the states are
/// exclusive: a service asked to stop is not also one being given up on, and
/// a death arriving through the supervising loop is read against exactly one
/// of these.
const Phase = enum {
    /// Not running, and expected to start once its dependencies are up.
    down,
    /// Spawned, and yet to register the name it promised.
    starting,
    /// Running, and registered if it said it would.
    up,
    /// Never registered, and put down for it. Started again once its death
    /// is collected, with the miss counted against it.
    unready,
    /// Somebody asked for it to stop and it has not died yet.
    stopping,
    /// Somebody asked for it to stop. A decision, not reconsidered on its own.
    stopped,
    /// Somebody asked for it to be stopped and started again. The death
    /// arrives through the same loop as any other, so the wish is held here
    /// and read when it does: the alternative is starting a second copy
    /// beside a process that has not gone yet.
    restarting,
    /// Given up on. Reported once, when it happens.
    failed,

    /// Whether a process exists for it.
    fn alive(self: Phase) bool {
        return switch (self) {
            .starting, .up, .unready, .stopping, .restarting => true,
            .down, .stopped, .failed => false,
        };
    }

    /// Whether it has run its course for this boot: up, given up on, or held
    /// down. What a target waits on before it counts as reached.
    fn settled(self: Phase) bool {
        return switch (self) {
            .up, .failed, .stopping, .stopped => true,
            .down, .starting, .unready, .restarting => false,
        };
    }
};

/// Why a service is being judged for a restart: it exited, with a status, or
/// it never registered the name it promised and was put down for it.
const Death = union(enum) {
    exited: i32,
    unready,
};

var services: [MAX_SERVICES]State = @splat(.{});
var service_count: usize = 0;

/// A service that dies sooner than this after starting is treated as failing to
/// start rather than as having done its job and stopped.
const FLAP_WINDOW_US: u64 = 1_000_000;
const MAX_FLAPS: u32 = 5;

/// How long a service asked to stop has to go before it is ended.
const STOP_WINDOW_US: u64 = 3_000_000;

/// The registry's own event, raised when a name comes or goes: what a wait
/// for a name is a wait on. Null when the kernel gave none.
var registry_event: ?u32 = null;

export fn _start() callconv(.c) noreturn {
    initMain();
}

fn initMain() noreturn {
    loadConfig();
    // Read before anything starts, because it decides what does.
    readDisabled();
    holdFromCmdline();
    listenForNames();
    startAll();
    // The boot is reported once the after-boot round has run its course,
    // from the supervising loop below: a machine that dies at a driver's
    // doorstep does so inside the watchdog's window, not after it.
    supervise();
}

/// A service held for a late start: the experiment that brings a suspect up
/// once the shell is there, so its last words are on a screen that was
/// already known to work.
var late: ?*State = null;
var late_start_at: u64 = 0;
var late_grace_at: u64 = 0;

/// Whether the after-boot round has run its course and the boot may be
/// reported done.
var after_boot_done = false;

/// The boot line can hold a service down for one boot, which is how a
/// misbehaving driver is kept off the machine from outside, where only the
/// boot line can reach. `no.<name>` keeps a service down, `late.<name>`
/// starts it once the shell is up, so a hang at its doorstep is seen coming
/// and lands inside the boot watchdog's window. `nonet`, `nohw` and
/// `netlate` stay as short names for the services they were coined for.
fn holdFromCmdline() void {
    var buf: [256]u8 = @splat(0);
    const n = sys.sysinfo("cmdline", &buf) catch return;
    const line = buf[0..n];

    // Generic forms, so any service, today's and the next driver stack's,
    // can be held without init growing a token per service: `no.<name>` keeps
    // it down for one boot, `late.<name>` starts it once the shell is up,
    // under the boot watchdog. `nonet`/`nohw`/`netlate` stay as the short
    // names for the services they were coined for.
    const aliases = [_]struct { token: []const u8, service: []const u8 }{
        .{ .token = "nonet", .service = "netd" },
        .{ .token = "nohw", .service = "devmgd" },
        .{ .token = "netlate", .service = "netd" },
    };

    applyHolds(line, "no.", false);
    applyHolds(line, "late.", true);

    for (aliases) |alias| {
        if (!(std.mem.find(u8, line, alias.token) != null)) continue;
        if (byName(alias.service)) |state| holdOne(state, std.mem.startsWith(u8, alias.token, "netlate"));
    }
}

/// Hold every service named by `prefix` tokens on the line: `no.` or `late.`.
fn applyHolds(line: []const u8, prefix: []const u8, late_start: bool) void {
    var at: usize = 0;
    while (std.mem.findPos(u8, line, at, prefix)) |found| {
        at = found + prefix.len;
        if (at >= line.len) return;

        var end = at;
        while (end < line.len and !str.isSpace(line[end])) end += 1;
        if (end == at) continue;

        if (byName(line[at..end])) |state| holdOne(state, late_start);
        at = end;
    }
}

fn holdOne(state: *State, late_start: bool) void {
    state.enabled = false;
    state.phase = .stopped;
    if (late_start) {
        late = state;
        late_start_at = sys.clockMicros() + LATE_START_US;
        report(state.service.name, "held for a late start");
    } else {
        report(state.service.name, "held down by the kernel command line");
    }
}

/// How long the shell has before a late service is brought up.
const LATE_START_US: u64 = 5_000_000;
/// How long after it starts the boot still reports ready, so a death at its
/// doorstep lands inside the watchdog's window.
const LATE_GRACE_US: u64 = 30_000_000;

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

/// Read the service table, falling back to a built-in one.
///
/// The fallback is not a convenience. A machine whose `/etc/services` is
/// missing or corrupt would otherwise boot to a supervisor with nothing to
/// supervise and no way to tell anyone about it; a shell is what makes it
/// repairable from the machine itself.
fn loadConfig() void {
    const handle = sys.open(CONFIG_PATH, .{}) catch {
        useFallback("no /etc/services");
        return;
    };
    defer sys.close(handle);

    // Read in a loop: a short read is normal, and treating one as the whole
    // file is how a table loses its tail.
    var held: usize = 0;
    while (held < config_buf.len) {
        const n = sys.read(handle, config_buf[held..]) catch break;
        if (n == 0) break;
        held += n;
    }

    if (held == 0) {
        useFallback("/etc/services is empty");
        return;
    }
    if (held == config_buf.len) {
        // Whatever is past the buffer is a service nobody would ever see
        // fail, so it is said plainly rather than parsed and forgotten.
        report("init", "/etc/services is larger than init can hold; the tail is ignored");
    }

    parse(config_buf[0..held]);
    if (service_count == 0) useFallback("/etc/services declares no services");
}

fn useFallback(why: []const u8) void {
    report("init", why);
    services[0] = .{ .service = .{
        .name = "vsh",
        .binary = "/bin/vsh",
        .restart = .always,
        .target = "boot",
    } };
    service_count = 1;
}

/// Parse the service table.
///
/// Stanzas separated by blank lines, `key = value` within one. Comments start
/// with `#` and are ignored wherever they appear, including between the keys
/// of a stanza: a comment explaining the line below it must not be the thing
/// that ends the stanza above it. Deliberately not INI section headers: a
/// stanza's identity is its `name` key, and a `[name]` header would state the
/// same thing twice and let the two disagree.
fn parse(text: []const u8) void {
    var current: Service = .{};
    var dirty = false;

    var lines = str.lines(text);
    while (lines.next()) |raw| {
        const line = str.trim(raw);

        if (line.len > 0 and line[0] == '#') continue;

        if (line.len == 0) {
            if (dirty) {
                commit(current);
                current = .{};
                dirty = false;
            }
            continue;
        }

        const kv = config.pair(line) orelse continue;
        if (config.assign(&current, kv.key, kv.value) == .assigned) dirty = true;
    }

    if (dirty) commit(current);
}

fn commit(service: Service) void {
    if (service.name.len == 0 or service.binary.len == 0) return;
    if (service_count >= MAX_SERVICES) {
        report(service.name, "service table full, ignoring");
        return;
    }
    services[service_count] = .{ .service = service };
    service_count += 1;
}

// ---------------------------------------------------------------------------
// Starting
// ---------------------------------------------------------------------------

/// Start the boot itself: every service that belongs to a target, in
/// dependency order.
///
/// Repeated passes rather than a topological sort: with at most eight
/// services the passes are cheaper than the sort, and what is left
/// unstarted at the end *is* the cycle, which makes the error message fall
/// out for free.
fn startAll() void {
    startRound(true);
}

/// Start every service of one round: the target members now, the untargeted
/// remainder later, from the supervising loop where the machine is quiet.
fn startRound(targeted: bool) void {
    var progress = true;
    while (progress) {
        progress = false;
        for (services[0..service_count]) |*state| {
            if ((state.service.target.len > 0) != targeted) continue;
            if (state.phase != .down or !state.enabled) continue;
            if (!dependenciesMet(state.service)) continue;
            start(state);
            progress = true;
        }
    }

    for (services[0..service_count]) |*state| {
        if ((state.service.target.len > 0) != targeted) continue;
        if (state.phase == .down and state.enabled) {
            report(state.service.name, "needs a service that never came up");
            state.phase = .failed;
        }
    }
}

fn dependenciesMet(service: Service) bool {
    var needs = str.split(service.needs, ',');
    while (needs.next()) |raw| {
        const name = str.trim(raw);
        if (name.len == 0) continue;

        const dep = lookup(name) orelse {
            // Not a service's name? Then a target's: satisfied once every
            // service belonging to it has run its course, up or given up on.
            if (targetSettled(name)) |settled| {
                if (!settled) return false;
                continue;
            }
            report(service.name, "needs a service that is not declared");
            return false;
        };
        if (dep.phase != .up) return false;
    }
    return true;
}

/// Whether the target called `name` exists, and whether it has settled:
/// every service belonging to it is running, abandoned, or held down for
/// this boot. Null when no target has that name.
fn targetSettled(name: []const u8) ?bool {
    var known = false;
    for (services[0..service_count]) |*state| {
        if (!std.mem.eql(u8, state.service.target, name)) continue;
        known = true;
        if (state.enabled and !state.phase.settled()) return false;
    }
    return if (known) true else null;
}

fn lookup(name: []const u8) ?*State {
    for (services[0..service_count]) |*state| {
        if (std.mem.eql(u8, state.service.name, name)) return state;
    }
    return null;
}

/// Turn a manifest's capability list into the set the child gets.
///
/// By name, resolved against the ABI's own field names, so adding a capability
/// needs no change here. An empty list means the service keeps whatever init
/// has: capabilities are intersected at every spawn, so all bits set asks for
/// no reduction rather than for everything.
fn capsFrom(list: []const u8) u32 {
    if (str.trim(list).len == 0) return @bitCast(sys.Caps.all);
    return @bitCast(config.flags(sys.Caps, list));
}

/// What every program on this machine is told about where it is.
///
/// Set here because init is the first thing that can say: the kernel
/// starts it with nothing, and everything else is started by something
/// that was started by init. A program is free to ignore all of it and
/// use its own defaults, which is what one written before there was an
/// environment does.
const ENVIRONMENT = [_][]const u8{
    "HOME=" ++ @import("lib").mounts.HOME,
    // Extra applications live under home and come first, so a machine's
    // own copy of a program wins over the one it shipped with.
    "PATH=" ++ command.DEFAULT_PATH,
};

fn start(state: *State) void {
    const pid = sys.spawnEnv(state.service.binary, &.{state.service.name}, &ENVIRONMENT, .{
        .flags = @bitCast(sys.SpawnFlags{ .detached = true }),
        .caps = capsFrom(state.service.caps),
    }) catch {
        report(state.service.name, "cannot start");
        state.phase = .failed;
        return;
    };

    state.pid = pid;
    state.started_us = sys.clockMicros();

    // A service that says what it registers is only up once the name is there.
    // Starting a dependant before that would let it connect to a service that
    // exists but has not published itself yet.
    if (state.service.provides.len == 0) {
        state.phase = .up;
        return;
    }
    state.phase = .starting;
    awaitReady(state);
}

/// How long a service has to register the name it promised.
///
/// Long enough for a first job, not just for a process to start: a bus
/// service publishes its name once it has walked its ports, and a machine
/// with a hub and a handful of devices spends real time on the resets that
/// takes. The window is here to notice a service that is never going to
/// answer, so erring long costs a slower verdict on a broken boot and
/// nothing on a working one.
const READY_WINDOW_US: u64 = 5_000_000;

fn listenForNames() void {
    registry_event = sys.watch(.registry) catch null;
}

/// Wait for the name a service promised to appear in `/svc`, and judge it
/// when it does not.
///
/// The registry says when a name comes or goes, so the name is looked for
/// once, and again only when the answer may have changed. A service that
/// lets the window pass is not up, whatever its process is doing: it is put
/// down, and whether it comes back is the restart policy's call, with the
/// miss counted against it like any other failure to start.
fn awaitReady(state: *State) void {
    var buf: [512]u8 = @splat(0);
    const started = sys.clockMicros();

    while (true) {
        if (info.listContains("svc", state.service.provides, &buf)) {
            state.phase = .up;
            return;
        }
        const elapsed = sys.clockMicros() -| started;
        if (elapsed >= READY_WINDOW_US) break;
        const remaining: usize = @intCast(READY_WINDOW_US - elapsed);
        if (registry_event) |event| {
            _ = sys.waitMany(&.{event}, remaining) catch {};
        } else {
            sys.sleepMicros(@min(remaining, 20_000));
        }
    }

    report(state.service.name, "did not register within two seconds");
    state.phase = if (shouldRestart(state, .unready)) .unready else .failed;
    _ = putDown(state);
}

/// Ask a running service to go, and end it outright when it cannot be asked.
/// One that was asked has until its deadline; `enforceStops` ends it then.
/// The caller sets the phase, which says why it is going.
fn putDown(state: *State) bool {
    sys.kill(state.pid, .ask) catch |why| {
        // Watching nothing, so it cannot be asked: ended, as one that does
        // not answer would be at its deadline. Said, because a service that
        // cannot be asked is a service to fix.
        if (why != error.NotConnected) return false;
        report(state.service.name, "cannot be asked to stop; ended");
        sys.kill(state.pid, .now) catch return false;
        return true;
    };

    state.stop_deadline_us = sys.clockMicros() + STOP_WINDOW_US;
    return true;
}

/// End what was asked to stop and has not gone by its deadline.
fn enforceStops() void {
    const now = sys.clockMicros();
    for (services[0..service_count]) |*state| {
        if (state.stop_deadline_us == 0 or now < state.stop_deadline_us) continue;
        state.stop_deadline_us = 0;
        if (!state.phase.alive()) continue;
        report(state.service.name, "did not stop when asked; ended");
        sys.kill(state.pid, .now) catch {};
    }
}

// ---------------------------------------------------------------------------
// Supervision
// ---------------------------------------------------------------------------

/// Collect dead children forever, restarting the ones that should come back.
///
/// Most of what this reaps is not a service: any process whose parent died is
/// re-parented here, and collecting it is what returns its memory. So the wait
/// is for *any* child, and a pid that matches no service is simply reaped.
fn supervise() noreturn {
    // Two things to listen to and one call that listens to both. A child
    // exiting and somebody asking about the table are unrelated, arrive
    // whenever they arrive, and neither is worth waking up to check for.
    const channel = sys.svcRegister(proto.SERVICE) catch null;

    var sources: [2]u32 = undefined;
    var count: usize = 0;
    for ([_]?u32{ sys.watch(.children) catch null, channel }) |asked| {
        if (asked) |handle| {
            sources[count] = handle;
            count += 1;
        }
    }

    while (true) {
        collect();
        enforceStops();
        if (channel) |handle| answerAll(handle);
        serviceAfterBoot();
        serviceLate();
        maybeReportBoot();

        if (count == 0) {
            report("init", "nothing left to supervise");
            idle();
        }

        // Bounded by the next moment something is due: the held-late
        // service's start or grace, or a stop deadline. Unbounded once
        // nothing is pending.
        _ = sys.waitMany(sources[0..count], nextDeadline()) catch {};
    }
}

/// The boot's one report: once the after-boot round has run its course and
/// no late service still owes its grace.
fn maybeReportBoot() void {
    if (!after_boot_done) return;
    if (late != null) return;
    reportBoot();
}

/// Say the boot is done, on the console rather than into the ring: on a
/// machine with no serial port, the milestone itself is the marker of where
/// a boot that stops has stopped.
fn reportBoot() void {
    sys.bootOk() catch {
        report("init", "boot_ok refused; the boot watchdog stays armed");
        return;
    };
    report("init", "boot reported done");
}

/// Start the late service when its moment comes, and end its grace once it
/// has run its course. A service that dies at its doorstep does so inside
/// the watchdog's window, with the boot log telling why.
fn serviceLate() void {
    const l = late orelse return;
    const now = sys.clockMicros();

    if (late_grace_at == 0) {
        if (now < late_start_at) return;
        late_grace_at = now + LATE_GRACE_US;
        late_start_at = 0;
        l.phase = .down;
        l.enabled = true;
        start(l);
        return;
    }

    if (now >= late_grace_at) {
        late = null;
        late_grace_at = 0;
    }
}

/// Start the untargeted services once the boot's own targets have run their
/// course, from this quiet loop rather than from inside the boot. One pass:
/// a dependency the boot did not bring up will not arrive on its own, and a
/// service whose dependencies are up starts here and now.
fn serviceAfterBoot() void {
    if (after_boot_done) return;

    for (services[0..service_count]) |*state| {
        if (state.service.target.len > 0) continue;
        if (!state.enabled or state.phase != .down) continue;

        if (!dependenciesMet(state.service)) {
            report(state.service.name, "needs a service that never came up");
            state.phase = .failed;
            continue;
        }
        // Said on the console rather than into the ring: these lines are how
        // a machine that stops at a driver's doorstep names the door.
        start(state);
    }

    after_boot_done = true;
}

/// How long the supervising wait may sleep until the next moment that
/// matters: a late service's start and its grace. Forever once nothing is
/// pending.
fn nextDeadline() usize {
    const now = sys.clockMicros();
    var earliest: u64 = 0; // 0: nothing pending

    if (late) |_| {
        const moment = if (late_grace_at == 0) late_start_at else late_grace_at;
        if (earliest == 0 or moment < earliest) earliest = moment;
    }
    for (services[0..service_count]) |*state| {
        const moment = state.stop_deadline_us;
        if (moment == 0) continue;
        if (earliest == 0 or moment < earliest) earliest = moment;
    }

    if (earliest == 0) return sys.FOREVER;
    if (earliest <= now) return 0;
    return @intCast(@min(earliest - now, @as(u64, sys.FOREVER) - 1));
}

/// Reap whatever has died, restarting what should come back.
///
/// Most of what this reaps is not a service: any process whose parent died is
/// re-parented here, and collecting it is what returns its memory. So the wait
/// is for *any* child, and a pid matching no service is simply reaped.
fn collect() void {
    while (sys.wait(0, sys.POLL)) |exited| {
        const state = byPid(exited.pid) orelse continue;
        state.pid = 0;
        state.stop_deadline_us = 0;

        state.phase = switch (state.phase) {
            // Asked for, so the policy does not get a say: a service with
            // `restart = never` is exactly the one somebody restarts by hand.
            .restarting => asked: {
                state.flapping = 0;
                break :asked .down;
            },
            // Put down for never registering, and judged then.
            .unready => .down,
            .stopping => .stopped,
            .starting, .up => if (shouldRestart(state, .{ .exited = exited.status })) .down else .failed,
            .down, .stopped, .failed => state.phase,
        };
        if (state.phase == .down) start(state);
    }
}

fn answerAll(channel: u32) void {
    while (true) {
        var message = sys.Message{};
        const request = sys.recv(channel, &message, sys.POLL) orelse return;

        var reply = proto.Rep{};
        answer(&message, &reply);
        sys.reply(channel, request.token, std.mem.asBytes(&reply)) catch {};
    }
}

fn answer(message: *const sys.Message, reply: *proto.Rep) void {
    const request = proto.requestIn(message) orelse {
        reply.status = .failed;
        return;
    };
    // A tag is a byte a client chose; one this protocol does not define is
    // refused, because init is what restarts everything else.
    if (!proto.known(request.tag)) {
        reply.status = .failed;
        return;
    }

    switch (request.tag) {
        .list => describe(request.index, reply),
        .start => reply.status = resume_(request.named()),
        .stop => reply.status = halt(request.named()),
        .restart => reply.status = restartOne(request.named()),
        .enable => reply.status = setEnabled(request.named(), true),
        .disable => reply.status = setEnabled(request.named(), false),
    }
}

/// One service, by position. `ok` goes to zero past the end, which is how a
/// caller walking the table learns where it stops.
fn describe(index: u8, reply: *proto.Rep) void {
    if (index >= service_count) {
        reply.status = .end;
        return;
    }

    const state = &services[index];
    const name = state.service.name;

    reply.entry = .{
        .state = switch (state.phase) {
            .up => .up,
            .starting, .unready, .restarting => .starting,
            .down => if (state.enabled) .down else .disabled,
            .stopping => if (state.enabled) .stopping else .disabled,
            .stopped => if (state.enabled) .stopped else .disabled,
            .failed => if (state.enabled) .failed else .disabled,
        },
        .pid = state.pid,
        .name_len = @intCast(@min(name.len, proto.NAME_MAX)),
    };
    @memcpy(reply.entry.name[0..reply.entry.name_len], name[0..reply.entry.name_len]);
}

fn resume_(name: []const u8) proto.Status {
    const state = byName(name) orelse return .unknown;
    if (state.phase.alive()) return .ok;

    // Asking for it clears both the hold and the giving-up: somebody has
    // decided it is worth another try, which is more than init knows.
    state.phase = .down;
    state.flapping = 0;

    start(state);
    return if (state.phase == .up) .ok else .failed;
}

/// Stop it and start it again, which is what a person means by restarting.
///
/// A service that is not running is simply started: somebody asking for a
/// restart wants it running afterwards either way.
fn restartOne(name: []const u8) proto.Status {
    const state = byName(name) orelse return .unknown;
    if (!state.phase.alive()) return resume_(name);

    const before = state.phase;
    state.phase = .restarting;
    if (putDown(state)) return .ok;

    state.phase = before;
    return .failed;
}

fn halt(name: []const u8) proto.Status {
    const state = byName(name) orelse return .unknown;

    // Marked first. The child's death arrives through the same loop, and a
    // hold set afterwards would race with the restart it is meant to prevent.
    if (!state.phase.alive()) {
        state.phase = .stopped;
        return .ok;
    }

    state.phase = .stopping;
    return if (putDown(state)) .ok else .failed;
}

/// Names not to start at the next boot, one per line.
///
/// A file of its own rather than a field in the manifest, because the manifest
/// says what exists and who wrote it wrote comments in it: rewriting it to
/// record a decision would mean re-rendering it and losing them. This is the
/// decision, and it is a list of names.
const DISABLED = "/etc/disabled";

/// The same list as decided on this machine, kept on the settings volume so
/// that it outlasts a reboot. Read in place of the image's own list when it
/// exists; written beside itself and renamed over, so a power cut leaves
/// the old list or the new one and never half of either.
const KEPT = "/cfg/disabled";
const KEPT_NEXT = "/cfg/disabled.new";

/// Remember, or forget, that a service should not start.
///
/// Says so when the decision will not outlive the boot. The root is memory
/// until there is somewhere persistent to mount over it, so writing here works
/// and is forgotten, and a caller told it worked would be told something
/// misleading.
fn setEnabled(name: []const u8, enabled: bool) proto.Status {
    const state = byName(name) orelse return .unknown;

    state.enabled = enabled;
    if (!enabled) {
        if (state.phase.alive()) {
            state.phase = .stopping;
            _ = putDown(state);
        } else {
            state.phase = .stopped;
        }
    } else {
        // One on its way down comes back up; one already down waits its turn.
        state.phase = switch (state.phase) {
            .stopping => .restarting,
            .stopped, .failed => .down,
            else => state.phase,
        };
        state.flapping = 0;
    }

    if (keepDisabled()) return .ok;
    if (!writeDisabled(DISABLED)) return .failed;
    return if (volatileRoot()) .not_kept else .ok;
}

/// Write the list to the settings volume. False when there is none to write
/// to, which leaves the decision to the root and to this boot.
fn keepDisabled() bool {
    if (!writeDisabled(KEPT_NEXT)) return false;
    sys.rename(KEPT_NEXT, KEPT) catch return false;
    _ = sys.sync();
    return true;
}

/// Write the list out whole, which at this size is simpler than editing it and
/// leaves no half-written state to read back.
fn writeDisabled(path: []const u8) bool {
    var text: [512]u8 = @splat(0);
    var body = str.Builder{ .buf = &text };

    for (services[0..service_count]) |*s| {
        if (s.enabled) continue;
        body.text(s.service.name);
        body.byte('\n');
    }

    const handle = sys.open(path, .{ .write = true, .create = true, .truncate = true }) catch return false;
    defer sys.close(handle);

    const written = body.done();
    return (sys.write(handle, written) catch 0) == written.len;
}

/// Read it back at start-up, before anything is started: the list kept on
/// this machine if there is one, the image's own otherwise.
fn readDisabled() void {
    var text: [512]u8 = @splat(0);

    const handle = sys.open(KEPT, .{}) catch sys.open(DISABLED, .{}) catch return;
    defer sys.close(handle);

    const n = sys.read(handle, &text) catch return;
    if (n == 0) return;

    var lines = str.lines(text[0..n]);
    while (lines.next()) |line| {
        const name = str.trim(line);
        if (name.len == 0) continue;

        if (byName(name)) |state| {
            state.enabled = false;
            state.phase = .stopped;
        }
    }
}

/// Whether what is written to the root is gone at the next boot.
///
/// Asked of the mount table rather than assumed, so that the day there is a
/// persistent volume under `/etc` this starts telling the truth without being
/// edited.
fn volatileRoot() bool {
    var buf: [512]u8 = @splat(0);
    const n = sys.sysinfo("mounts", &buf) catch return true;

    var lines = str.lines(buf[0..n]);
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "/ on ")) continue;
        return (std.mem.find(u8, line, "volatile") != null);
    }
    return true;
}

fn byName(name: []const u8) ?*State {
    for (services[0..service_count]) |*s| {
        if (std.mem.eql(u8, s.service.name, name)) return s;
    }
    return null;
}

const proto = @import("proto").service;

fn shouldRestart(state: *State, death: Death) bool {
    const wanted = switch (state.service.restart) {
        .never => false,
        .on_failure => switch (death) {
            .exited => |status| status != 0,
            .unready => true,
        },
        .always => true,
    };
    if (!wanted) return false;

    // Something that dies immediately, repeatedly, is not going to start no
    // matter how many times it is asked. Restarting it forever would fill the
    // screen and starve everything else of CPU. Never registering is the
    // same failure to start, however long the process took not to.
    const lifetime = sys.clockMicros() -| state.started_us;
    const fast = switch (death) {
        .exited => lifetime < FLAP_WINDOW_US,
        .unready => true,
    };
    if (fast) {
        state.flapping += 1;
        if (state.flapping >= MAX_FLAPS) {
            report(state.service.name, "keeps failing to start; giving up");
            return false;
        }
        // Back off a little so a persistent failure does not spin.
        sys.sleepMicros(state.flapping * 200_000);
    } else {
        state.flapping = 0;
    }

    return true;
}

fn byPid(pid: u32) ?*State {
    for (services[0..service_count]) |*state| {
        if (state.phase.alive() and state.pid == pid) return state;
    }
    return null;
}

/// Nothing left to do, and process 1 must not exit. Sleeping rather than
/// spinning: the scheduler takes this thread off the run queues entirely.
fn idle() noreturn {
    while (true) sys.sleepMicros(1_000_000);
}

// ---------------------------------------------------------------------------

fn report(who: []const u8, what: []const u8) void {
    log.begin("init", .warn);
    out.text(who);
    out.text(": ");
    out.text(what);
    log.end();
}
