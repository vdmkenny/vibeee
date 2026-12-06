//! platd: the firmware's own account of this machine.
//!
//! Everything the BIOS and the embedded controller still own after boot is
//! described in tables the firmware left behind, and most of that description
//! is bytecode rather than data: which pin turns the radio off, what the
//! battery registers mean, what has to happen before the machine may sleep.
//! None of it can be worked out from outside, and a table of offsets copied
//! from a forum post is a way to turn off a power rail that should have stayed
//! on. So it is interpreted, by [uACPI](../../../third_party/uacpi/).
//!
//! In a process rather than in the kernel, holding the driver capability and
//! nothing else. This is bytecode from a 2007 AMI BIOS whose job is to poke
//! hardware; if it goes wrong it should take a restartable server with it and
//! not the machine.

const glue = @import("glue.zig");
const log = @import("ulib").log;
const out = @import("ulib").out;
const sys = @import("sys");

comptime {
    // Nothing calls into `glue` from Zig: uACPI links against it. Naming it
    // here is what puts it in the program.
    _ = glue;
}

export fn _start() callconv(.c) noreturn {
    platdMain();
}

fn platdMain() noreturn {
    // The firmware first, the name after. init holds the rest of the boot
    // until this name appears, which is what keeps every line of bring-up
    // above the shell rather than bleeding into it; a bring-up that wedges is
    // bounded by init's own patience, so the shell arrives either way.
    //
    // A machine whose firmware will not come up is still a machine. Whatever
    // failed here is answered with a refusal rather than with an absent
    // service: the shell, the disk and everything that does not go through the
    // BIOS are unaffected by it.
    events_on = eventsWanted();
    ready = bringUp();
    if (!ready) log.warn("platd", "carrying on without the firmware");

    // Ownership precedes activation. uACPI installed the handler while loading
    // the namespace, but the kernel line is claimed only after the service can
    // accept work. Entering ACPI mode is the final transition, made only when
    // events are delivered this boot.
    const sci_ready = ready and glue.sci.arm();
    if (sci_ready) {
        log.begin("platd", .key);
        out.text("system control interrupt ready, line ");
        out.decimal(glue.sci.line);
        log.end();
    } else if (ready) {
        log.warn("platd", "no system control interrupt; the global lock cannot be waited on");
    }

    if (ready and events_on and sci_ready) {
        ready = step("ACPI mode", uacpi.uacpi_enter_acpi_mode());
    } else if (ready and events_on) {
        ready = false;
        log.warn("platd", "ACPI mode stays off without an SCI owner");
    } else if (ready) {
        log.warn("platd", "events stay off; ac, hotkeys and panel notices wait (acpi.events=on turns them on)");
    }

    // The name appears only now, with the firmware fully settled. A
    // dependent that starts the moment the name appears asks its questions
    // of a service already in its serve loop, never of one mid-transition:
    // on this firmware the transition is exactly when an outside touch of
    // the buses wedges the machine.
    const channel = sys.svcRegister(proto.SERVICE) catch |why| {
        log.refused("platd", "cannot register", why);
        sys.exit(1);
    };

    serve(@intCast(channel));
}

/// Whether the firmware answered at all.
///
/// Everything below goes through an interpreter that may not have started, and
/// calling into one that did not is a fault rather than a refusal.
var ready = false;

/// Two things to listen to: somebody asking, and the firmware saying.
///
/// The system control interrupt is a line the kernel turns into an event, and
/// the handler uACPI installed runs here rather than in interrupt context: an
/// AML method can take milliseconds and there is one thread to run it on.
fn serve(channel: u32) noreturn {
    var sources: [4]u32 = undefined;
    const quit_event = quit.event();

    while (true) {
        if (glue.sci.attached()) _ = glue.sci.servicePending();
        drain(channel);

        // What the interrupt queued, and then what the firmware said. Both
        // run here and not in the handler: they are AML, and the handler runs
        // inside the interpreter that would have to be entered.
        work.drain();
        hotkey.apply();

        // SCI first: completion is deliberately held at the LAPIC until the
        // firmware source has been cleared, so it outranks ordinary requests
        // when several events are already pending.
        var count: usize = 0;
        var sci_index: ?usize = null;
        if (glue.sci.attached()) {
            sci_index = count;
            sources[count] = glue.sci.event;
            count += 1;
        }
        sources[count] = channel;
        count += 1;
        if (work.event != 0) {
            sources[count] = work.event;
            count += 1;
        }
        // The supervisor's request to go: last, so the firmware's own
        // source outranks it while both are pending.
        var quit_index: ?usize = null;
        if (quit_event != 0) {
            quit_index = count;
            sources[count] = quit_event;
            count += 1;
        }
        const woke = sys.waitMany(sources[0..count], sys.FOREVER) catch continue;
        if (sci_index) |index| {
            if (woke == @as(isize, @intCast(index))) glue.sci.service();
        }
        if (quit_index) |index| {
            if (woke == @as(isize, @intCast(index))) sys.exit(0);
        }
    }
}

fn drain(channel: u32) void {
    while (true) {
        if (glue.sci.attached()) _ = glue.sci.servicePending();
        var message = sys.Message{};
        const request = sys.recv(channel, &message, sys.POLL) orelse return;

        // A few of these answer with a handle and the rest with nothing, so
        // the handle comes back beside the status rather than as a second
        // way out of here.
        var granted: grant.Grant = .none;
        var body = proto.Rep{};
        body.status = answer(&message, &body, &granted);

        switch (granted) {
            .none => proto.answer(channel, request.token, &body),
            .kept => |handle| proto.answerWith(channel, request.token, &body, &.{handle}),
            // Sending retains, so a handle made for this one caller is
            // closed here once it is on its way.
            .handed => |handle| {
                proto.answerWith(channel, request.token, &body, &.{handle});
                sys.close(handle);
            },
        }
    }
}

fn answer(message: *const sys.Message, body: *proto.Rep, granted: *grant.Grant) proto.Status {
    const request = proto.requestIn(message) orelse return .unknown;

    // Everything here is the firmware's to answer, so with no firmware there
    // is nothing to say but no.
    if (!ready) return .refused;

    // A tag is a byte a client chose; one this protocol does not define is
    // unknown rather than something to switch on.
    if (!proto.known(request.tag)) return .unknown;

    // A segment made for this reply, if the request makes one.
    var made: ?u32 = null;
    return switch (request.tag) {
        .power_off => powerOff(),
        .reboot => restart(),
        .battery => battery.read(&body.body.battery),
        .thermal => thermal.read(request.index, &body.body.thermal),
        .device => namespace.describe(request.index, &body.body.device),
        .child => namespace.describeChild(&request.name, request.index, &body.body.device),
        .backlight => backlight.read(&body.body.backlight),
        .backlight_set => backlight.write(request.param, &body.body.backlight),
        .pci_route => route.answer(@bitCast(request.param), &body.body.route),
        .hotkey => hotkey.take(&body.body.press),
        .hotkey_watch => if (grant.keep(hotkey.watched(), granted)) .ok else .refused,
        .feature => featureRead(request.param, &body.body.feature),
        .feature_set => featureWrite(request.param, &body.body.feature),
        .suspend_to_memory => suspendToMemory(),
        .table => table: {
            const status = tables.give(request.index, &body.body.table, &made);
            grant.hand(made, granted);
            break :table status;
        },
    };
}

/// Unpack one of the two feature requests. The place is optional in the
/// question and optional here, because a caller that has never seen the
/// device has none to give.
fn placeIn(question: proto.FeatureAsk) ?lib.pci.Location {
    return if (question.located) @bitCast(question.location) else null;
}

fn featureRead(param: u32, into: *proto.FeatureState) proto.Status {
    const question: proto.FeatureAsk = @bitCast(param);
    return feature.read(question.which, placeIn(question), into);
}

fn featureWrite(param: u32, into: *proto.FeatureState) proto.Status {
    const question: proto.FeatureAsk = @bitCast(param);
    return feature.write(question.which, placeIn(question), question.on, into);
}

/// Off, through the firmware's own account of what that means.
///
/// `_PTS` first, which is the BIOS doing its own bookkeeping and the step a
/// hand-written sequence has no way to perform: without it an AMI machine of
/// this age takes the sleep request and ignores it. Then the `_S5_` package,
/// evaluated rather than pattern-matched out of the raw table.
///
/// The kernel is asked to quiesce first, because flushing is the half only it
/// can do and there is no coming back from the half after. Each step after is
/// said before it happens: the screen is the only record on this machine, and
/// once the sleep write is made it is the write that will have been the last
/// thing said.
fn powerOff() proto.Status {
    log.note("platd", "power off: stopping the services");
    if (!stopEverything()) return .refused;

    log.note("platd", "power off: flushing done by the kernel");
    sys.quiesce() catch return offByKernel();

    log.note("platd", "power off: asking the firmware to prepare");
    if (!step("_PTS", uacpi.uacpi_prepare_for_sleep_state(.soft_off))) return offByKernel();

    log.note("platd", "power off: writing the sleep state");
    if (uacpi.uacpi_enter_sleep_state(.soft_off) != .ok) return offByKernel();

    // Reached only if the firmware took the request and did nothing, which is
    // news: it is what the pattern-matched path did every time.
    log.warn("platd", "the sleep write was made and the machine is still here");
    return offByKernel();
}

/// The end of a power off the firmware did not carry out. Every other
/// process is stopped by then, so nobody is left to read a refusal: the
/// kernel flushes, tries its own way off, and otherwise halts with "safe to
/// power off" on the console.
fn offByKernel() noreturn {
    sys.shutdown(sys.POWER_OFF);
}

/// Sleep with the memory alive, and answer once the machine is back.
///
/// Three parties, each doing the part only it can. The firmware's own methods
/// are evaluated here, because that needs the interpreter: `_PTS` on the way
/// down and `_WAK` on the way up, with the arming of whatever will wake the
/// machine in between. The processor's state and the trampoline the firmware
/// jumps to are the kernel's, and the call in the middle is where the machine
/// actually stops: it returns having slept for as long as somebody left it
/// shut, or straight away if nothing would sleep.
///
/// Nothing is stopped. Every program stays where it was, which is what this
/// state is for.
fn suspendToMemory() proto.Status {
    const state = uacpi.SleepState.suspend_to_memory;

    log.note("platd", "suspend: asking the firmware to prepare");
    wake.enableDevices();
    if (!step("_PTS", uacpi.uacpi_prepare_for_sleep_state(state))) {
        wake.disableDevices();
        return .refused;
    }
    if (!wake.beforeSleep()) log.warn("platd", "suspend: the wake events could not be set; sleeping anyway");

    log.note("platd", "suspend: sleeping");
    const slept = sys.suspendToMemory() catch |err| {
        log.warn("platd", if (err == error.NoDevice)
            "this machine names no state to suspend to"
        else
            "the kernel refused to suspend");
        return .refused;
    };

    // `_WAK` either way. The firmware was told to prepare and is owed the
    // other half of that whether or not the machine ever stopped. The S0
    // sleep type goes back into PM1 control first, as ACPICA's
    // acpi_leave_sleep_state_prep does before acpi_leave_sleep_state.
    _ = step("wake prep", uacpi.uacpi_prepare_for_wake_from_sleep_state(state));
    _ = step("_WAK", uacpi.uacpi_wake_from_sleep_state(state));
    wake.disableDevices();

    if (!slept) {
        log.warn("platd", "the sleep write was made and the machine never stopped");
        return .refused;
    }

    vendor.woke();

    log.note("platd", "suspend: awake");
    return .ok;
}

fn restart() proto.Status {
    log.note("platd", "reboot: stopping the services");
    if (!stopEverything()) return .refused;

    log.note("platd", "reboot: flushing done by the kernel");
    sys.quiesce() catch return .refused;
    // The firmware's reset register first, where the FADT offers one. The
    // 701's does not (BIOS 1302: reset register supported 0), and a write
    // can take a moment or nothing at all, so the kernel's own reset
    // follows either way: the keyboard controller's reset line, then a
    // triple fault, as Linux native_machine_emergency_restart in
    // arch/x86/kernel/reboot.c falls back from ACPI to the keyboard
    // controller and on to a triple fault.
    if (uacpi.uacpi_reboot() != .ok) log.note("platd", "reboot: the firmware offers no reset; the kernel resets");
    sys.shutdown(sys.REBOOT);
}

/// Ask the kernel to end every other process and see them out. This process
/// is what asks the firmware to leave, so it goes last; everything else,
/// the drivers, the shell, the supervisor, leaves first, releasing what
/// only its exit releases.
fn stopEverything() bool {
    const left = sys.stopAll() catch |why| {
        log.refused("platd", "the kernel refused to stop the services", why);
        return false;
    };
    if (left > 0) {
        var text: [64]u8 = undefined;
        const message = std.mem.print(&text, "{d} thread(s) would not exit; carrying on", .{left}) catch
            "threads would not exit; carrying on";
        log.warn("platd", message);
    }
    return true;
}

const vendor = @import("vendor.zig");
const backlight = @import("backlight.zig");
const feature = @import("feature.zig");
const battery = @import("battery.zig");
const thermal = @import("thermal.zig");
const ec = @import("ec.zig");
const hotkey = @import("hotkey.zig");
const namespace = @import("namespace.zig");
const events = @import("events.zig");
const grant = @import("grant.zig");
const route = @import("route.zig");
const tables = @import("tables.zig");
const uacpi = @import("uacpi.zig");
const wake = @import("wake.zig");
const work = @import("work.zig");
const proto = @import("proto").platform;
const std = @import("std");
const lib = @import("lib");
const quit = @import("ulib").quit;

/// Read the tables and make the namespace usable.
///
/// Three steps in the order uACPI asks for them: the tables themselves, the
/// namespace built from them, and then the `_INI` methods that let the
/// firmware set itself up now that somebody is listening.
fn bringUp() bool {
    work.init();

    // A While loop in AML is firmware code with no supervisor. The interpreter
    // aborts one that outlives this bound, so a controller that stops
    // answering costs a refused method rather than the machine.
    uacpi.uacpi_context_set_loop_timeout(LOOP_TIMEOUT_S);

    // Loading tables and methods must not expose the SCI. The automatic mode
    // transition in uACPI otherwise sets SCI_EN before an owner can wait on
    // the line, coupling interpreter startup to interrupt-controller liveness.
    const init_flags = uacpi.InitFlags{ .no_acpi_mode = true };
    if (!step("tables", uacpi.uacpi_initialize(@bitCast(init_flags)))) return false;
    if (!events_on and !step("legacy mode", uacpi.uacpi_leave_acpi_mode())) return false;
    reportGlobalLock();
    if (!step("namespace", uacpi.uacpi_namespace_load())) return false;

    // Before the namespace is initialised, so `_INI` methods already run with
    // a driven controller. Half of this machine is behind it.
    ec.bind();

    if (!step("devices", uacpi.uacpi_namespace_initialize())) return false;

    // The interrupt model first: the routing tables answer for the mode the
    // operating system announces, and this system runs the one the firmware
    // does not assume.
    _ = step("interrupt model", uacpi.uacpi_set_interrupt_model(.ioapic));

    // The bytecode learns its controller regions are answered, then the
    // vendor is told a driver is present. Both switch firmware off the
    // fallback paths it keeps for a machine with no operating system, and
    // both must come before any of its methods are called.
    ec.connect();
    vendor.greet();

    // The panel is asked once now and once after each enablement below. The
    // firmware's trap handler answers this exact question in this machine
    // state and stops answering in a later one; the stage named by the last
    // line printed is the one that killed it.
    backlight.check("before events");

    // The general-purpose events, which is what the system control interrupt
    // carries. Finalised before the line is made live, because a handler that
    // has not been told about a GPE cannot clear the one that fired and the
    // interrupt simply arrives again.
    //
    // Left off entirely when there is a controller nobody drives: its event
    // fires with nobody able to drain the query queue behind it, and a line
    // that cannot be quieted is a machine that does nothing else.
    if (!events_on) {
        log.note("platd", "firmware event sources remain disabled");
    } else if (ec.present() and !ec.driven()) {
        log.warn("platd", "events stay off; the embedded controller is not driven");
    } else {
        wake.arm();
        _ = step("events", uacpi.uacpi_finalize_gpe_initialization());
        backlight.check("with events enabled");

        ec.listen();
        backlight.check("with the controller listening");
    }

    // Only now, because all of these call methods.
    backlight.report();
    feature.report();
    if (events_on) hotkey.listen();

    log.note("platd", "firmware ready");
    return true;
}

/// Seconds an AML loop may run before the interpreter gives up on it.
const LOOP_TIMEOUT_S = 5;

/// Whether the firmware's events are delivered this boot: on, unless this
/// machine's quirk holds them, with the boot line able to say otherwise.
/// Everything on-demand works either way.
var events_on = false;

fn eventsWanted() bool {
    var quirk: [8]u8 = undefined;
    const held = (sys.sysinfo("quirks.events", &quirk) catch 0) > 0;
    var line: [256]u8 = undefined;
    const n = sys.sysinfo("cmdline", &line) catch 0;
    return events.wanted(held, line[0..n]);
}

/// Say so when the global lock is held at start-up.
///
/// Every method that takes it waits for a release the firmware signals through
/// the system control interrupt, so a lock that is already owned is the reason
/// those methods fail and is not visible from anywhere else.
fn reportGlobalLock() void {
    const value = uacpi.globalLock() orelse {
        log.note("platd", "no global lock; nothing has to wait for one");
        return;
    };

    // A held lock is a warning, because every locked method is behind it.
    // A free one is only detail.
    log.begin("platd", if (value.word.owned) .warn else .dim);
    out.text("FACS 0x");
    out.hex(value.facs, 8);
    out.text(" global lock 0x");
    out.hex(@as(u32, @bitCast(value.word)), 8);
    out.text(if (value.word.owned) ", held by the firmware" else ", free");
    log.end();
}

fn step(what: []const u8, status: uacpi.Status) bool {
    if (status == .ok) return true;

    log.begin("platd", .bad);
    out.text(what);
    out.text(": ");
    out.text(std.mem.span(uacpi.uacpi_status_to_string(status)));
    log.end();
    return false;
}
