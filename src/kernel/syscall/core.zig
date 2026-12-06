//! Process, thread and time calls: the ones every program uses and none of
//! which belong to a subsystem.

const std = @import("std");
const rgb = @import("lib").rgb;
const abi = @import("lib").syscalls;
const clock = @import("../clock.zig");
const console = @import("../console.zig");
const display = @import("../display.zig");
const event_mod = @import("../event.zig");
const file_calls = @import("file.zig");
const handles = @import("../handle.zig");
const vfs = @import("../vfs.zig");
const ctx = @import("context.zig");
const input = @import("../input.zig");
const keymap = @import("../keymap.zig");
const klog = @import("../klog.zig");
const lock_mod = @import("../lock.zig");
const probe = @import("../probe.zig");
const random = @import("../random.zig");
const sched = @import("../sched.zig");
const shutdown_mod = @import("../shutdown.zig");
const sleep_mod = @import("../sleep.zig");
const sysinfo = @import("../sysinfo.zig");
const tty = @import("../tty.zig");
const ublk = @import("../ublk.zig");
const watchdog = @import("../watchdog.zig");
const svc = @import("../svc.zig");

const Args = ctx.Args;
const Result = ctx.Result;
const Errno = ctx.Errno;
const userRead = ctx.userRead;
const userWrite = ctx.userWrite;
const currentHandles = ctx.currentHandles;

pub fn sys_exit(a: Args) Result {
    const status: i32 = @truncate(@as(isize, @bitCast(a.a0)));

    // Only a program that failed is worth a line. A verbose boot already says
    // plenty, and every `ls` reporting that it worked buries the one that did
    // not among the ones that did.
    if (status != 0) {
        if (sched.currentThread()) |t| {
            console.info("exit", "{s} (thread {d}) status {d}", .{ t.name(), t.id, status });
        }
    }
    // The one process whose death is the machine's: everything else restarts
    // under a supervisor, but the supervisor's own exit leaves nothing to
    // restart anything, and a machine that silently sits is worse than one
    // that says why. Userspace cannot draw the panic screen; dying as process
    // one is the one way to reach it.
    if (sched.currentThread()) |t| {
        if (t.id == 1) {
            @import("../panic.zig").kpanic("init exited", null);
        }
    }

    // Never returns: the thread is unlinked and the next one is switched in.
    // The abandoned interrupt frame goes with the dying thread's stack.
    sched.exitWith(status);
}

pub fn sys_write(a: Args) Result {
    const number: u32 = @truncate(a.a0);
    const buf = userRead(a, a.a1, a.a2) orelse return Errno.fault.value();

    // Before the scheduler starts there is no process and so no handle table,
    // but the boot self-test and early init still write to the console. Their
    // handle numbers mean what they always mean.
    const table = currentHandles() orelse {
        if (number == abi.STDOUT or number == abi.STDERR) return writeConsole(number, buf);
        return Errno.badf.value();
    };

    const h = table.get(number) orelse return Errno.badf.value();
    if (!h.rights.write) return Errno.perm.value();

    return switch (h.data) {
        .console => writeConsole(number, buf),
        .file => writeFile(&h.data.file, buf),
        .pipe => writePipe(h.data.pipe, buf),
        else => Errno.badf.value(),
    };
}

fn writePipe(end: handles.PipeEnd, buf: []const u8) Result {
    if (!end.writer) return Errno.badf.value();
    const n = end.pipe.write(buf) catch return Errno.pipe.value();
    return @intCast(n);
}

/// Set by console_claim: the process whose conversation the console is.
var console_owner: u32 = 0;

pub fn sys_console_claim(_: Args) Result {
    // A debug boot is a boot being watched: the whole point of the flag is
    // seeing everything, and a service that stops after the shell starts
    // must be able to say where. The console stays a broadcast there.
    if (console.isDebug()) return 0;

    // The console, the keyboard and the pointer are the person at the
    // machine. Taking any of them is for what draws the screen or is
    // started from it, which is what holds Caps.display.
    if (ctx.require(.{ .display = true })) |denied| return denied;
    const t = sched.currentThread() orelse return Errno.perm.value();
    console_owner = t.id;
    return 0;
}

/// Whose console write is being rendered. One at a time, waited for rather
/// than fought over: see `writeConsole`.
var console_lock: lock_mod.Lock = .{};

/// Kept but not shown: the screen belongs to somebody else, and the
/// transcript belongs to whoever reads the machine afterwards.
///
/// Under the same lock a rendered write takes, for the same reason: two
/// programs whose lines interleave in the record are two lines neither of
/// which can be read.
fn recorded(buf: []const u8) Result {
    console_lock.hold() catch return @intCast(buf.len);
    defer console_lock.release();
    console.transcribe(buf);
    return @intCast(buf.len);
}

fn writeConsole(number: u32, buf: []const u8) Result {
    // Once somebody owns the console, everyone else's lines stop rendering:
    // they are already in the kernel's ring by the log tee, which is where
    // the log tool reads them. Before anyone owns it, the boot narrates.
    //
    // They still go to the mirror. The screen is a conversation somebody
    // owns and the mirror is a record: a transcript missing every service
    // that narrated after the shell came up is one nobody can read a boot
    // off, and on a machine whose only other account of itself is a
    // photograph of the screen that is the whole of the evidence.
    //
    // A claim dies with its process, cleared lazily on the first write that
    // would have been suppressed: the exit path is the one place that must
    // not slow down, and after the shell is gone the console is a broadcast
    // again.
    if (console_owner != 0) {
        if (!sched.threadAlive(console_owner)) console_owner = 0;
        if (console_owner != 0) {
            const t = sched.currentThread() orelse return recorded(buf);
            // init's supervision lines always render: they are how a machine
            // says a service is crash-looping, and the moment they matter
            // most is exactly when the shell can no longer be asked to run
            // `log`.
            if (t.id != sched.initId() and !sched.descendsFrom(t.id, console_owner)) {
                return recorded(buf);
            }
        }
    }

    // One write comes out whole, and the machine keeps answering while it
    // does.
    //
    // Serialized with a lock rather than by holding the CPU: every process
    // shares this console, and a write preempted mid-render would leave half
    // a word from one program spliced into another's line -- but a write is
    // bounded only by what the caller hands it, and a program pouring a page
    // of text down a pipe is seconds of scrolling, each line a framebuffer
    // the width of the display. Non-preemptible, that is a machine that has
    // stopped: no clock, no keyboard, nothing but the scroll.
    //
    // Whoever holds it can be preempted, and a second writer waits its turn
    // instead of taking the console in the gap. A thread asked to end while
    // waiting gets nothing, which is the same answer every wait here gives.
    console_lock.hold() catch return @intCast(buf.len);
    defer console_lock.release();

    // Standard error is coloured so a failure stands out in a log that is
    // otherwise the only output this machine has.
    const is_err = number == abi.STDERR;
    if (is_err) console.setColor(.light_red, .black);
    console.writeString(buf);
    if (is_err) console.setColor(.light_grey, .black);
    return @intCast(buf.len);
}

fn writeFile(file: *handles.File, buf: []const u8) Result {
    const at = if (file.append) file.entry.size else file.offset;

    const written = vfs.writeAt(file.lease, &file.entry, at, buf) catch |err| {
        return file_calls.errnoFor(err);
    };

    file.offset = at + written;
    // The directory entry is written back when the handle closes, not here.
    file.dirty = true;
    return @intCast(written);
}

pub fn sys_read(a: Args) Result {
    const buf = userWrite(a, a.a1, a.a2) orelse return Errno.fault.value();
    if (buf.len == 0) return 0;

    const id: u32 = @truncate(a.a0);

    // Before the scheduler starts there is no table, and an early caller
    // reading standard input means the console.
    const table = currentHandles() orelse {
        if (id == abi.STDIN) return readConsole(buf);
        return Errno.badf.value();
    };

    const h = table.get(id) orelse return Errno.badf.value();
    if (!h.rights.read) return Errno.badf.value();

    // Dispatched on what the handle is, not on its number: a shell whose input
    // came from a terminal emulator has a pipe on handle 0, and reading the
    // keyboard instead would take input from whoever else was typing.
    return switch (h.data) {
        .console => readConsole(buf),
        .file => readFile(&h.data.file, buf),
        .pipe => readPipe(h.data.pipe, buf),
        else => Errno.badf.value(),
    };
}

fn readConsole(buf: []u8) Result {
    // Block until a line is available, woken by the key that completes it.
    // Blocking rather than polling matters: a shell waiting at a prompt must
    // not consume the CPU everything else needs, and on a single core it
    // would starve them.
    while (!tty.hasLine()) {
        tty.ready().waitOne(null) catch return Errno.timedout.value();
    }
    return @intCast(tty.read(buf));
}

fn readFile(f: *handles.File, buf: []u8) Result {
    const n = vfs.readAt(f.lease, &f.entry, f.offset, buf) catch |err| return file_calls.errnoFor(err);
    f.offset += n;
    return @intCast(n);
}

fn readPipe(end: handles.PipeEnd, buf: []u8) Result {
    if (end.writer) return Errno.badf.value();
    const n = end.pipe.read(buf) catch return Errno.pipe.value();
    return @intCast(n);
}

pub fn sys_tty_mode(a: Args) Result {
    const wanted: abi.TtyMode = switch (a.a0) {
        0 => .cooked,
        1 => .raw,
        else => return Errno.inval.value(),
    };
    return @intCast(@backingInt(tty.setMode(wanted)));
}

pub fn sys_yield(_: Args) Result {
    sched.yield();
    return 0;
}

pub fn sys_sleep_us(a: Args) Result {
    sched.sleepMicros(a.a0);
    return 0;
}

pub fn sys_clock_us(a: Args) Result {
    const out = userWrite(a, a.a0, @sizeOf(u64)) orelse return Errno.fault.value();
    std.mem.writeInt(u64, out[0..8], clock.monotonicMicros(), .little);
    return 0;
}

pub fn sys_realtime_us(a: Args) Result {
    const out = userWrite(a, a.a0, @sizeOf(i64)) orelse return Errno.fault.value();
    if (!clock.valid()) return Errno.inval.value();
    std.mem.writeInt(i64, out[0..8], clock.realtimeMicros(), .little);
    return 0;
}

/// Set the wall clock, for the service that learned the time from somewhere
/// worth believing.
///
/// A netbook of this age has usually lost its RTC battery, so the machine
/// wakes believing it is 1970 or nothing at all. Everything dated depends on
/// this being fixable from userspace: a file's timestamp, a lease's lifetime,
/// and eventually a certificate's validity, which cannot be judged at all by
/// a machine that does not know the date.
pub fn sys_realtime_set(a: Args) Result {
    if (ctx.require(.{ .time = true })) |denied| return denied;

    const value = userRead(a, a.a0, @sizeOf(i64)) orelse return Errno.fault.value();
    const epoch_us = std.mem.readInt(i64, value[0..8], .little);

    // A time before this system existed is not a correction, it is a bug in
    // whatever asked, and taking it would move every later stamp backwards.
    if (epoch_us < EARLIEST_SANE_US) return Errno.inval.value();

    var name: []const u8 = "userspace";
    if (a.a1 != 0 and a.a2 != 0) {
        const source = userRead(a, a.a1, @min(a.a2, 16)) orelse return Errno.fault.value();
        name = source;
    }

    clock.believe(epoch_us, name);
    return 0;
}

/// 2020-01-01, comfortably before anything that could run this and safely
/// after every value a confused source produces.
const EARLIEST_SANE_US: i64 = 1_577_836_800 * 1_000_000;

pub fn sys_getpid(_: Args) Result {
    const t = sched.currentThread() orelse return 0;
    return @intCast(t.id);
}

pub fn sys_log(a: Args) Result {
    const buf = userRead(a, a.a0, a.a1) orelse return Errno.fault.value();
    if (buf.len == 0 or buf.len > 256) return Errno.inval.value();

    // Recorded, never printed: display is write()'s business, and this is the
    // way a service's line reaches the ring even when the boot is quiet. What
    // is said here shows up in `log`, which is the point.
    klog.appendLine(buf);
    return 0;
}

pub fn sys_quiesce(_: Args) Result {
    if (ctx.require(.{ .power = true })) |denied| return denied;

    shutdown_mod.quiesce();
    return 0;
}

/// The boot's own report that it is done: from init, with the power to say
/// so, and it stands the kernel's watchdog down.
pub fn sys_boot_ok(_: Args) Result {
    if (ctx.require(.{ .power = true })) |denied| return denied;

    watchdog.disarm();
    return 0;
}

/// End every other process and wait for them to exit.
///
/// The orderly half of a shutdown: drivers and services release what only
/// their exit releases, so the kernel asks them to leave and sees them go
/// before anything is flushed or powered. The caller is left alone to
/// finish the ceremony.
/// Stop every program but the caller, in the order the disks need.
///
/// Everything that is not serving a volume goes first, closing its files
/// as it exits. The filesystems are then flushed and unmounted while the
/// servers behind them still answer: an SD card behind a USB reader is
/// served by a process, and one stopped first takes its volumes with it
/// unflushed and marked dirty (design/03-storage-fs.md 5.2). The servers
/// go last.
fn stopInOrder(self_id: u32) usize {
    sched.releaseInit();
    _ = sched.stopAllBut(self_id, ublk.serves);
    shutdown_mod.quiesce();
    return sched.stopAllBut(self_id, null);
}

pub fn sys_stop_all(_: Args) Result {
    if (ctx.require(.{ .power = true })) |denied| return denied;

    const self = sched.currentThread() orelse return 0;
    const left = stopInOrder(self.id);
    if (left > 0) sched.forEachLive(self.id, Leftover{ .quiet_devices = false }, Leftover.note);
    return @intCast(left);
}

/// What is said and done about a thread that would not stop: named in the
/// log, and in a shutdown parted from its devices, before anything is
/// flushed or powered.
const Leftover = struct {
    quiet_devices: bool,

    fn note(self: Leftover, t: *sched.Thread) void {
        console.info("shutdown", "still running after the stop: {s}", .{t.name()});
        if (self.quiet_devices) probe.dropClaims(t.id);
    }
};

/// An event signalled once the boot medium's own volumes are all mounted.
pub fn sys_medium_watch(_: Args) Result {
    if (!ctx.currentCaps().spawn) return Errno.perm.value();
    const waiting = vfs.watchMedium() catch |why| return switch (why) {
        error.NothingAwaited => Errno.noent.value(),
        error.OutOfMemory => Errno.nomem.value(),
    };
    const handle = ctx.installHandle(.{
        .rights = .{ .read = true, .write = true },
        .data = .{ .event = waiting },
    }) orelse return Errno.nomem.value();
    return @intCast(handle);
}

/// Sleep, and answer when the machine wakes.
///
/// Nothing else is stopped: every program stays where it was, which is the
/// whole point of this state and the whole difference from `shutdown`. The
/// services quiet their own devices before asking and wake them afterwards,
/// because what a device holds is the driver's business and not the kernel's.
/// An event signalled whenever the machine has woken from a suspend.
pub fn sys_wake_watch(_: Args) Result {
    // The table is a few entries, sized for the services that drive the
    // machine's hardware. Anybody else filling it would leave one of those
    // asleep with its devices dead after a wake.
    const caps = ctx.currentCaps();
    if (!caps.driver and !caps.display) return Errno.perm.value();

    // Already holding one for this caller, which is what the handle below
    // takes over and what the release gives back if there is no handle to
    // be had.
    const waiting = sleep_mod.watch() orelse return Errno.nomem.value();
    // A failed install has already let go of the handle's reference; the
    // watch list keeps its own.
    const handle = ctx.installHandle(.{
        .rights = .{ .read = true, .write = true },
        .data = .{ .event = waiting },
    }) orelse return Errno.nomem.value();
    return @intCast(handle);
}

pub fn sys_suspend_to_memory(_: Args) Result {
    if (ctx.require(.{ .power = true })) |denied| return denied;

    return switch (sleep_mod.toMemory()) {
        .woke => 1,
        .refused => 0,
        .unoffered => Errno.nodev.value(),
    };
}

pub fn sys_shutdown(a: Args) Result {
    if (ctx.require(.{ .power = true })) |denied| return denied;

    const action: shutdown_mod.Action = switch (a.a0) {
        0 => .power_off,
        1 => .reboot,
        2 => .halt,
        else => return Errno.inval.value(),
    };

    // Services and drivers leave first, the filesystems after them, and the
    // power switch last: what shutdown means, in one call. A thread that
    // refuses to exit is left behind and overrun, not waited for forever,
    // but a device it holds is quieted first: a driver still able to move
    // memory while the volumes are flushed is the one thing a shutdown must
    // not leave running.
    if (sched.currentThread()) |self| {
        const left = stopInOrder(self.id);
        if (left > 0) sched.forEachLive(self.id, Leftover{ .quiet_devices = true }, Leftover.note);
    }

    shutdown_mod.shutdown(action);
}

pub fn sys_set_mode(a: Args) Result {
    if (ctx.require(.{ .display = true })) |denied| return denied;

    display.requestMode(
        @truncate(a.a0),
        @truncate(a.a1),
        @truncate(a.a2),
    ) catch |err| return switch (err) {
        error.Busy => Errno.busy.value(),
        error.Unsupported => Errno.perm.value(),
        error.Invalid => Errno.inval.value(),
        error.Failed => Errno.io.value(),
    };
    return 0;
}

/// Give the display's own pointer its picture.
///
/// The owner's to do and nobody else's: what is drawn over the screen belongs
/// to whoever is drawing the screen. A machine whose adapter carries no plane
/// answers ENODEV, which is the answer a caller should already expect from
/// what `display_acquire` told it.
pub fn sys_cursor_image(a: Args) Result {
    if (ctx.require(.{ .display = true })) |denied| return denied;

    const bytes = userRead(a, a.a0, a.a1) orelse return Errno.fault.value();
    const picture = pixelsIn(bytes) orelse return Errno.inval.value();

    const wide = std.math.cast(u16, a.a2) orelse return Errno.inval.value();
    const hot = display.Pointer.Place{
        .x = std.math.cast(i32, a.a3) orelse return Errno.inval.value(),
        .y = std.math.cast(i32, a.a4) orelse return Errno.inval.value(),
    };

    display.pointerImage(picture, wide, hot) catch |err| return pointerRefusal(err);
    return 0;
}

/// Put the display's own pointer somewhere, or take it off the screen.
///
/// The whole cost of moving it, once a picture has been given: no pixels are
/// read and none are written.
pub fn sys_cursor_move(a: Args) Result {
    if (ctx.require(.{ .display = true })) |denied| return denied;

    const where: display.Pointer.Where = if (a.a2 != 0) .{ .at = .{
        .x = @bitCast(@as(u32, @truncate(a.a0))),
        .y = @bitCast(@as(u32, @truncate(a.a1))),
    } } else .off;

    display.pointerMove(where) catch |err| return pointerRefusal(err);
    return 0;
}

/// The caller's bytes as the pixels they are meant to be, or nothing where
/// they are not a whole number of them or do not start where one may.
///
/// The one place the call's bytes become a type. Checked rather than assumed:
/// a slice of pixels made from an address that is not a pixel's own would be
/// read wrongly on every machine that cares, and this one does.
fn pixelsIn(bytes: []const u8) ?[]const rgb.Blended {
    const Pixel = rgb.Blended;
    if (bytes.len == 0 or bytes.len % @sizeOf(Pixel) != 0) return null;
    if (!std.mem.isAligned(@intFromPtr(bytes.ptr), @alignOf(Pixel))) return null;
    return @alignCast(std.mem.bytesAsSlice(Pixel, bytes));
}

fn pointerRefusal(err: display.PointerError) Result {
    return switch (err) {
        error.Unsupported => Errno.nodev.value(),
        error.NotOwner => Errno.perm.value(),
        error.Refused => Errno.inval.value(),
    };
}

/// What the record has gained since this reader last looked.
///
/// Answers at once whether or not there is anything: a follower waits on
/// `log_watch` and drains here, so a call that found nothing is the end of
/// a pass rather than a reason to wait inside the kernel.
pub fn sys_log_read(a: Args) Result {
    const cursor_bytes = userWrite(a, a.a0, @sizeOf(abi.LogCursor)) orelse return Errno.fault.value();
    const out = userWrite(a, a.a1, a.a2) orelse return Errno.fault.value();
    if (out.len == 0) return Errno.inval.value();

    var cursor: abi.LogCursor = undefined;
    @memcpy(std.mem.asBytes(&cursor), cursor_bytes);

    const seen = klog.copyFrom(@intCast(cursor.at), out);
    cursor.at = seen.next;
    cursor.missed = seen.missed;
    @memcpy(cursor_bytes, std.mem.asBytes(&cursor));
    return @intCast(seen.bytes);
}

/// A handle to wait on, signalled when the record grows.
pub fn sys_log_watch(_: Args) Result {
    const waiting = klog.watch() orelse return Errno.nomem.value();
    event_mod.retain(waiting);
    // A failed install has already let go of the reference just taken; the
    // log keeps its own.
    const handle = ctx.installHandle(.{
        .rights = .{ .read = true, .write = true },
        .data = .{ .event = waiting },
    }) orelse return Errno.nomem.value();
    return @intCast(handle);
}

pub fn sys_sysinfo(a: Args) Result {
    const key = userRead(a, a.a0, a.a1) orelse return Errno.fault.value();
    const out = userWrite(a, a.a2, a.a3) orelse return Errno.fault.value();
    if (key.len == 0 or key.len > 64) return Errno.inval.value();

    const n = sysinfo.query(key, out) catch |err| return switch (err) {
        error.UnknownKey => Errno.inval.value(),
        error.NoSpace => Errno.nomem.value(),
    };
    return @intCast(n);
}
pub fn sys_pointer_read(a: Args) Result {
    // Reading takes the movement out of the queue: a program without the
    // screen reading it would be moving nothing and starving what draws the
    // pointer.
    if (ctx.require(.{ .display = true })) |denied| return denied;
    const out = userWrite(a, a.a0, a.a1) orelse return Errno.fault.value();

    const size = @sizeOf(abi.PointerEvent);
    const capacity = out.len / size;
    if (capacity == 0) return Errno.inval.value();

    const deadline = ctx.deadlineFrom(a.a2);

    // Block until there is something, rather than returning an empty read: a
    // caller that got zero would spin, and the whole point of the queue is
    // that a consumer can sleep between movements.
    while (!input.hasPointerEvents()) {
        input.pointerReady().waitOne(deadline) catch return Errno.timedout.value();
    }

    var written: usize = 0;
    while (written < capacity) : (written += 1) {
        const event = input.pollPointer() orelse break;
        @memcpy(out[written * size ..][0..size], std.mem.asBytes(&event));
    }

    return @intCast(written * size);
}

pub fn sys_set_keymap(a: Args) Result {
    if (a.a0 >= keymap.layoutCount()) return Errno.inval.value();
    keymap.setLayout(a.a0);
    return 0;
}

pub fn sys_watch(a: Args) Result {
    // The input core's two events outlive every process, so the reference
    // taken below is one they can spare. A thread's child event is made on
    // first asking and outlives the thread by the same counting.
    const source = switch (a.a0) {
        @backingInt(abi.Watchable.keys) => input.keyReady(),
        @backingInt(abi.Watchable.pointer) => input.pointerReady(),
        @backingInt(abi.Watchable.children) => childEvent() orelse return Errno.nomem.value(),
        @backingInt(abi.Watchable.stop) => blk: {
            // Presses from before anyone was listening are not this
            // command's to answer.
            const e = input.stopEvent();
            e.count = 0;
            break :blk e;
        },
        @backingInt(abi.Watchable.quit) => quitEvent() orelse return Errno.nomem.value(),
        @backingInt(abi.Watchable.registry) => svc.changeEvent(),
        else => return Errno.inval.value(),
    };

    event_mod.retain(source);
    const slot = ctx.installHandle(.{
        .rights = .{ .read = true },
        .data = .{ .event = source },
    }) orelse return Errno.nomem.value();
    return @intCast(slot);
}

/// This thread's quit event, made on the first request for it. Kept by the
/// thread, so what reaches it is its own supervisor's asking and nothing
/// else's.
fn quitEvent() ?*event_mod.Event {
    const t = sched.currentThread() orelse return null;
    if (t.quit_event == null) {
        t.quit_event = event_mod.create() catch return null;
    }
    return t.quit_event;
}

/// This thread's child-exit event, made on the first request for it.
fn childEvent() ?*event_mod.Event {
    const t = sched.currentThread() orelse return null;
    if (t.child_event == null) {
        t.child_event = event_mod.create() catch return null;
    }
    return t.child_event;
}

pub fn sys_key_read(a: Args) Result {
    // Keystrokes are what a person types, passwords included. A service
    // holding no part of the screen has no reason to read them.
    if (ctx.require(.{ .display = true })) |denied| return denied;
    const out = userWrite(a, a.a0, a.a1) orelse return Errno.fault.value();

    const size = @sizeOf(abi.KeyEvent);
    const capacity = out.len / size;
    if (capacity == 0) return Errno.inval.value();

    // Reading claims the keyboard. Doing it here rather than in a separate
    // call means a process cannot claim the keyboard and then fail to read it,
    // which would leave the shell with no input and no way to say so.
    //
    // A claim somebody else holds is refused rather than taken: reading is
    // how the keyboard is claimed, so it is also where a second claimant has
    // to be told, and told rather than quietly given a share of the other's
    // keystrokes.
    if (!input.claimKeys(ctx.currentId())) return Errno.busy.value();

    const deadline = ctx.deadlineFrom(a.a2);

    while (!input.hasKeyEvents()) {
        input.keyReady().waitOne(deadline) catch return Errno.timedout.value();
    }

    var written: usize = 0;
    while (written < capacity) : (written += 1) {
        const event = input.pollKey() orelse break;
        @memcpy(out[written * size ..][0..size], std.mem.asBytes(&event));
    }

    return @intCast(written * size);
}

/// Unpredictable bytes for anything that asks.
///
/// A program that needs a number nobody else will pick, or a secret nobody can
/// guess, asks here rather than making one out of a clock every other program
/// can read. The answer says which of the two it is worth.
pub fn sys_random(a: Args) Result {
    const into = userWrite(a, a.a0, a.a1) orelse return Errno.fault.value();
    return if (random.fill(into)) 1 else 0;
}

/// Add to the pool the kernel draws from.
///
/// Gated on `driver` because the pool is meant to hold what the machine's own
/// hardware heard. Mixing in known bytes cannot take away what is already in a
/// hash, so this is not how a caller would weaken the pool, but an unprivileged
/// program calling it in a loop would spend the kernel's time hashing, and the
/// one process with a source worth stirring is a driver anyway.
pub fn sys_random_stir(a: Args) Result {
    if (ctx.require(.{ .driver = true })) |denied| return denied;
    const bytes = userRead(a, a.a0, a.a1) orelse return Errno.fault.value();
    random.stir(bytes);
    return 0;
}
