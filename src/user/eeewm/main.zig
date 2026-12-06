//! eeewm: display server, compositor and tiling window manager.
//!
//! Owns the screen, arranges windows, draws the bar, and turns input into
//! either a window-manager action or an event for the focused window. One
//! process, because on this machine the alternative is IPC round trips on
//! every frame for no isolation worth having: everything here is already
//! unprivileged. design/10-gui.md §3.1.
//!
//! **Tiling, with tags.** Four tags, one on screen at a time. Windows on the
//! viewed tag tile without overlapping; floating windows sit above them, and
//! are the exception rather than a mode. Layout is per tag, so a tag can be a
//! terminal over a document while another is one thing full-screen.
//!
//! **One buffer, no vblank.** The VESA framebuffer offers neither page flipping
//! nor a vertical blank, and says so through `DisplayInfo.caps`, so drawing
//! goes straight into the scanout buffer. Painting is damage-driven: a pass
//! where nothing changed writes nothing, which is what keeps an idle desktop
//! free on a machine where a full repaint is 1.5 MB.
//!
//! The same field says whether the adapter carries the pointer. Where it does,
//! moving the pointer is one call and no drawing at all; where it does not,
//! `cursor.zig` draws it and puts back what it covered.

const std = @import("std");
const eui = @import("eui").draw;
const theme = @import("eui").theme;
const clients = @import("clients.zig");
const layout = @import("layout.zig");
const bar = @import("bar.zig");
const cursor = @import("cursor.zig");
const config = @import("config.zig");
const rest = @import("idle.zig");
const ending_mod = @import("ending.zig");
const platform = @import("proto").platform;
const proto = @import("proto");
const region = @import("eui").region;
const ui = @import("eui").widget;
const sys = @import("sys");
const bindings = @import("ulib").bindings;
const display = @import("ulib").display;
const file = @import("ulib").file;
const out = @import("ulib").out;
const log = @import("ulib").log;
const zone = @import("ulib").zone;

const Rect = eui.Rect;
const KeyCode = sys.KeyCode;

var screen: eui.Surface = undefined;
var info: sys.DisplayInfo = .{};
var desktop: layout.Desktop = .{};

/// Toolkit state for the focused window's content.
///
/// One context, not one per window: only the focused window takes input, and a
/// context per window would keep hover and focus state for controls nobody can
/// reach. Real clients will each own their own, in their own process.
var ctx: ui.Context = undefined;

/// Connected clients and the surfaces they have given us.
var table: clients.Table = .{};
/// The channel clients call in on.
var service: u32 = 0;

var pointer_x: i32 = 0;
var pointer_y: i32 = 0;
var buttons: sys.Buttons = .{};

/// The display, held so the session can give it back before it says goodbye.
/// Null until it is taken, which is before anything is drawn.
var held: ?display.Screen = null;

/// Everything needs redrawing. Set by anything that changes the arrangement,
/// because working out what survived a retile costs more than repainting.
var dirty = true;

/// The open menu changed and nothing underneath it did.
///
/// A highlight moving one row, a slider dragged, a panel appearing over
/// pixels that are still good: none of that is a reason to redraw the
/// desktop, every window and the bar. Doing so is what a person sees as the
/// whole screen flashing, and on a display with one buffer they see it every
/// time the pointer crosses a row.
var overlay_dirty = false;

export fn _start(frame: [*]const u32) callconv(.c) noreturn {
    @import("ulib").env.adopt(frame);
    wmMain();
}

/// How long the desktop waits for any service to answer it.
const call_patience_us = 3 * std.time.us_per_s;

fn wmMain() noreturn {
    // A service that stops answering fails the desktop's call after this
    // long, so the screen and the keys keep working without it.
    sys.setCallPatience(call_patience_us);

    // The one thing a session cannot do comes first: publishing the system's
    // own gui name takes a capability init has and a shell does not. Asked
    // before the display is taken, a refusal is said on the console the
    // program was started from, rather than on a screen that has just gone.
    service = sys.svcRegister(proto.wm.SERVICE) catch |why| {
        out.text(switch (why) {
            error.NotPermitted => "eeewm: the gui service is not this program's to publish.\n" ++
                "       start the desktop with: svc start eeewm\n",
            error.Exists => "eeewm: a desktop is already running.\n",
            error.NoMemory => "eeewm: the service registry is full.\n",
            else => "eeewm: cannot publish the gui service.\n",
        });
        out.flush();
        sys.exit(1);
    };

    // The faces every window draws with, read once into one segment that each
    // client maps. Before the display, because a desktop that cannot draw
    // text should say so on the console it was started from.
    openFonts() catch {
        out.text("eeewm: cannot read " ++ FONTS ++ ", which every window draws with.\n");
        out.flush();
        sys.exit(1);
    };

    const taken = display.take() catch |err| {
        out.text("eeewm: ");
        out.text(display.reasonFor(err));
        out.text("\n");
        out.flush();
        sys.exit(1);
    };
    held = taken;
    info = taken.info;

    screen = eui.Surface.init(@ptrCast(taken.pixels), info.width, info.height, info.stride_px);

    // Whether the display carries the pointer or the manager draws it, decided
    // from what taking the screen said the adapter has.
    cursor.adopt(info);

    openClipboard();

    const wanted = config.load();
    desktop.bounds = bar.contentArea(info.width, info.height);
    desktop.display = .{ .x = 0, .y = 0, .w = info.width, .h = info.height };
    desktop.mfact = @splat(wanted.masterFraction());

    // Signalled by cfgd when anything in the wm domain changes, so a theme
    // chosen from a shell reaches the desktop without a restart. Zero when the
    // service is not up, which the poll below reads as nothing to hear.
    power_settings = proto.settings.load("power");
    last_input_us = sys.clockMicros();

    settings_event = proto.settings.watch("wm") catch 0;
    power_event = proto.settings.watch("power") catch 0;
    keyboard_event = proto.settings.watch("input") catch 0;
    time_event = proto.settings.watch("time") catch 0;
    network_event = proto.net.watch() catch 0;
    // The four the kernel answers for directly, each landing in the slot it
    // is named after.
    for ([_]struct { which: Source, what: sys.Watchable }{
        .{ .which = .keys, .what = .keys },
        .{ .which = .pointer, .what = .pointer },
        .{ .which = .children, .what = .children },
        .{ .which = .quit, .what = .quit },
    }) |source| {
        listenTo(source.which, sys.watch(source.what) catch continue);
    }
    listenTo(.wm_settings, @intCast(settings_event));
    listenTo(.keyboard_settings, @intCast(keyboard_event));
    listenTo(.time_settings, @intCast(time_event));
    listenTo(.power_settings, @intCast(power_event));
    listenTo(.network, @intCast(network_event));
    wake_event = sys.watchWake() catch 0;
    listenTo(.woken, wake_event);

    // The desktop paints its own ground, and only the parts of it that show:
    // filling the screen and then covering most of it again is the flash this
    // whole path exists to avoid.
    ctx = ui.Context.initOn(screen, .none);
    bar.refresh();
    bar.begin();

    pointer_x = @divTrunc(info.width, 2);
    pointer_y = @divTrunc(info.height, 2);

    listenTo(.channel, service);

    if (wanted.setup) openSetup();

    run();
}

/// The first-boot window, while `wm.setup` asks for it. Its Get started
/// button clears the setting.
fn openSetup() void {
    _ = sys.spawnDetached("/bin/settings", &.{ "settings", "setup" }) catch |why| {
        log.refused("eeewm", "cannot open setup", why);
        return;
    };
    log.note("eeewm", "first-boot setup opened");
}

// ---------------------------------------------------------------------------
// Painting
// ---------------------------------------------------------------------------

/// What the desktop is painted with: the wallpaper somebody chose, or the
/// theme's own when nobody has. One question, asked wherever the ground
/// behind the windows is drawn.
fn wallpaper() eui.Color {
    return config.current().wallpaper orelse theme.current().desktop;
}

/// Repaint everything.
fn paint() void {
    // Whatever the cursor was covering is about to be drawn over, so the saved
    // pixels are stale and putting them back later would paint a hole.
    cursor.invalidate();

    repaintArea(.{ .x = 0, .y = 0, .w = info.width, .h = info.height });

    // After the windows: a dropdown reaches over them. Nothing of the old
    // panel survived the pass above, so there is nothing to put back.
    panel_shown = .{};
    paintPanel();

    for (&desktop.windows) |*w| w.damage.clear();
    cursor.show(screen, pointer_x, pointer_y);
}

/// The desktop, the bar and the windows, inside `area` and nowhere else.
///
/// The clip is narrowed for the pass rather than handed down, because every
/// painter here already draws through `screen` and honours it.
fn repaintArea(area: Rect) void {
    if (area.isEmpty()) return;
    const whole = screen;
    screen = screen.clipped(area);
    defer screen = whole;

    var buf: [layout.MAX_WINDOWS]usize = undefined;
    const visible = desktop.visible(&buf);

    // The desktop, only where it is still visible once everything else has
    // been drawn. Filling the area and then covering most of it again is a
    // flash of the desktop colour, every repaint, on a display with one
    // buffer. What the windows do not cover is arithmetic, so it is done
    // before anything is painted rather than paid for in pixels.
    var bare = region.Region.of(area);
    bare.subtract(bar.band(info.width, info.height));
    for (visible) |index| bare.subtract(desktop.windows[index].area);
    const wall = wallpaper();
    for (bare.items()) |piece| screen.fill(piece, wall);

    bar.paint(screen, info.width, info.height, &desktop);

    // Only what will still be visible when the last one is drawn. A window
    // that something later covers completely is a whole surface blitted
    // and then blitted over: with a fullscreen window on a tag that also
    // holds tiles, that is the tiles' pixels written for nothing.
    for (visible, 0..) |index, order| {
        if (coveredBy(visible[order + 1 ..], desktop.windows[index].area)) continue;
        if (desktop.windows[index].area.intersect(area).isEmpty()) continue;
        paintWindow(index, desktop.focused == index);
    }
}

/// Repaint only the windows that committed.
///
/// The common case by far: a terminal printing a line changes one tile, and
/// repainting the desktop, the bar and every other window for it is both slow
/// and visible as a flicker on a display with one buffer.
fn paintCommitted() void {
    var buf: [layout.MAX_WINDOWS]usize = undefined;
    const visible = desktop.visible(&buf);

    var lifted = false;
    // What a window above has to have put back: the part of it something
    // below just drew over, and no more. Taken from the pixels that were
    // actually painted rather than from the two windows' whole areas: a
    // fullscreen window overlaps every tile, so a terminal under it
    // committing one line had the whole fullscreen surface blitted again.
    var restore: [layout.MAX_WINDOWS]Rect = @splat(.{});
    // Everything this pass drew, so what floats above it can be asked
    // whether any of it was underneath.
    var touched = Rect{};

    for (visible, 0..) |index, order| {
        const damage = &desktop.windows[index].damage;
        if (damage.isEmpty()) continue;

        if (!lifted and cursor.covers(desktop.windows[index].area)) {
            cursor.hide(screen);
            lifted = true;
        }

        const painted = if (damage.all) blk: {
            paintWindow(index, desktop.focused == index);
            break :blk desktop.windows[index].area;
        } else refreshWindow(index, damage.rects[0..damage.count]);
        damage.clear();
        if (painted.isEmpty()) continue;
        touched = touched.unite(painted);

        // `visible` is in drawing order, so anything after this one is above
        // it. A dialog floating over a window that redrew part of itself has
        // just been painted over.
        for (visible[order + 1 ..]) |above| {
            const overlap = desktop.windows[above].area.intersect(painted);
            if (!overlap.isEmpty()) restore[above] = restore[above].unite(overlap);
        }
    }

    for (visible) |index| {
        if (restore[index].isEmpty()) continue;
        restorePart(index, restore[index]);
        touched = touched.unite(restore[index]);
    }

    // A menu floats over the tiles, so anything repainted underneath one
    // has to be covered again. Only when something was: a window printing
    // lines somewhere else on the screen has not touched the panel, and
    // rebuilding and redrawing it for each of them is work nobody sees.
    if (bar.menuOpen()) {
        const panel = bar.panelArea(info.width, info.height, &desktop);
        if (!panel.intersect(touched).isEmpty()) {
            bar.paintOverlay(screen, info.width, info.height, &desktop);
        }
    }
    if (lifted) cursor.show(screen, pointer_x, pointer_y);
}

/// Whether any one of `above` covers the whole of `area`.
///
/// One window, not several between them: two windows that together hide a
/// third is a shape this does not have to reason about, and a tiling
/// desktop does not make one.
fn coveredBy(above: []const usize, area: Rect) bool {
    for (above) |index| {
        const w = &desktop.windows[index];
        if (!w.mapped or !w.surface.valid()) continue;
        if (std.meta.eql(w.area.intersect(area), area)) return true;
    }
    return false;
}

/// Bring the parts of a window that changed up to date, and nothing else.
fn refreshWindow(index: usize, damage: []const Rect) Rect {
    const w = &desktop.windows[index];
    if (!w.mapped or !desktop.windows[index].surface.valid()) return .{};

    const content = w.area.inset(borderWidth());
    var painted = Rect{};

    for (damage) |r| {
        // The client counts from its own top left, which sits at the content
        // origin.
        const on_screen = (Rect{
            .x = content.x + r.x,
            .y = content.y + r.y,
            .w = r.w,
            .h = r.h,
        }).intersect(content);
        if (on_screen.isEmpty()) continue;

        clients.blit(screen, desktop.windows[index].surface, content, on_screen);
        painted = painted.unite(on_screen);
    }
    return painted;
}

/// Put one rectangle of a window back, for a window something below it
/// drew over. Its border comes with it where the rectangle reaches one:
/// the frame is part of the window and is drawn over like the rest of it.
fn restorePart(index: usize, area: Rect) void {
    const w = &desktop.windows[index];
    if (!w.mapped or !w.surface.valid()) {
        paintWindow(index, desktop.focused == index);
        return;
    }

    const content = w.area.inset(borderWidth());
    const inside = area.intersect(content);
    if (!inside.isEmpty()) clients.blit(screen, w.surface, content, inside);

    // The frame only when the part reaches outside the content, which is
    // the only way it could have been drawn over.
    if (!std.meta.eql(area.intersect(content), area)) {
        const focused = desktop.focused == index;
        const alone = desktop.aloneOnTag();
        const width = if (focused and !alone) theme.current().border_width_focused else theme.current().border_width;
        screen.borderInset(w.area, width, borderColour(focused, alone));
    }
}

fn paintWindow(index: usize, focused: bool) void {
    const t = theme.current();
    const w = &desktop.windows[index];
    const area = w.area;
    if (area.isEmpty()) return;

    // A border is a comparison, and one window has nothing to be compared
    // with. Alone on its tag it is drawn in the colour of what would be
    // behind it, so there is nothing to see: a ring around the whole screen
    // says only that the desktop is doing what it always does.
    //
    // The focused ring is thicker and is drawn over the client's outermost
    // row rather than pushing it in. What the client was told its size was
    // cannot depend on whether it has focus or on how many windows share the
    // desktop, or the pixels it hands over stop lining up with the hole they
    // go in.
    const alone = desktop.aloneOnTag();
    const width = if (focused and !alone) t.border_width_focused else t.border_width;
    const content = area.inset(borderWidth());

    // A client that has given us a surface gets composited from it. One that
    // has not draws the manager's own placeholder, which is what the desktop
    // looks like before anything has connected.
    if (w.mapped and desktop.windows[index].surface.valid()) {
        // What the surface does not reach is filled first: a window that
        // grew is told its new size and draws for it in its own time, and
        // the strip its old surface does not cover would otherwise go on
        // showing whatever was there, for as long as the client took to
        // answer, or for ever if it never does.
        const reaches = Rect{
            .x = content.x,
            .y = content.y,
            .w = @min(content.w, @as(i32, w.surface.width)),
            .h = @min(content.h, @as(i32, w.surface.height)),
        };
        if (!std.meta.eql(reaches, content)) screen.fill(content, t.surface);

        clients.blit(screen, desktop.windows[index].surface, content, content);
        screen.borderInset(area, width, borderColour(focused, alone));
        return;
    }

    screen.borderInset(area, width, borderColour(focused, alone));
    screen.fill(content, t.surface);

    const inner = content.inset(t.padding);
    screen.text(inner.x, inner.y, w.name(), t.text);

    var size: [24]u8 = @splat(0);
    screen.text(inner.x, inner.y + 16, describe(&size, area), t.text_dim);

    if (focused) paintContent(inner);
}

/// The focused window's contents, drawn with libeui.
fn paintContent(area: Rect) void {
    const t = theme.current();
    if (area.h < 120) return;

    const row = Rect{
        .x = area.x,
        .y = area.y + 40,
        .w = @min(area.w, 200),
        .h = t.control_height,
    };

    // Every pass repaints: the window frame was just drawn underneath, so the
    // toolkit's own damage tracking has nothing to go on.
    ctx.damageNow();
    ctx.begin(pointer_x, pointer_y, buttons);

    if (ctx.button(row, "Do something")) clicks +%= 1;

    checked = ctx.checkbox(
        .{ .x = row.x, .y = row.bottom() + t.padding, .w = row.w, .h = t.control_height },
        "An option",
        checked,
    );

    ctx.progress(
        .{ .x = row.x, .y = row.bottom() + t.control_height + t.padding * 2, .w = row.w, .h = 10 },
        @intCast(@min(clicks * 20, 100)),
        .{},
    );

    ctx.end();
}

var clicks: u32 = 0;
var checked = true;

/// "800x458", so the tiling is legible without a ruler.
fn describe(buf: []u8, area: Rect) []const u8 {
    const str = @import("ulib").str;
    var built = str.Builder{ .buf = buf };
    built.number(@intCast(@max(area.w, 0)));
    built.byte('x');
    built.number(@intCast(@max(area.h, 0)));
    return built.done();
}

// ---------------------------------------------------------------------------
// Input
// ---------------------------------------------------------------------------

fn run() noreturn {
    var pointer_events: [16]sys.PointerEvent = undefined;
    var key_events: [16]sys.KeyEvent = undefined;

    paint();

    while (true) {
        var acted = serve();

        if (askedToQuit()) quit();
        if (settingsChanged()) acted = true;
        if (networkChanged()) acted = true;
        if (wokeFromSleep()) acted = true;

        // Applications are this process's children, so their exits arrive
        // here. Collecting them is both how a window closed from inside an
        // application disappears and how the process table stays clean.
        while (sys.wait(0, sys.POLL)) |exited| {
            forgetClient(exited.pid);
            acted = true;
        }
        checkEnding();

        // Empty until a key is pressed; null only if something else has taken
        // the keyboard, which the desktop claimed before it started anything.
        const keys = sys.keyRead(&key_events, sys.POLL) orelse &.{};
        for (keys) |event| {
            // The number chips in the bar follow the modifier itself, both
            // edges: they appear when Super goes down and leave with it.
            super_held = event.mods.super;
            if (bar.setSuperHeld(event.mods.super)) paintBar();

            // While the bar holds focus it takes everything, so plain arrows
            // walk tabs instead of reaching a window. Otherwise a chord with
            // the manager's modifier belongs to the manager and the rest
            // belongs to whoever has focus: without that split a client would
            // swallow Mod+q and the desktop would be unnavigable from inside a
            // full-screen application.
            stirred();

            if (bar.hasFocus()) {
                if (event.pressed) handleKey(event);
            } else if (event.mods.super) {
                if (event.pressed) handleKey(event);
            } else if (event.code == .f1 and desktop.focused == null) {
                // Help, where every desktop has put it. Only with nothing
                // focused: a window on screen owns the key, and a program
                // with its own help would never see it otherwise.
                if (event.pressed) {
                    _ = sys.spawnDetached("/bin/settings", &.{ "settings", "help" }) catch {};
                }
            } else {
                postToFocused(.{ .tag = .key, .body = .{ .key = event } });
            }
            acted = true;
        }

        const moves = sys.pointerRead(&pointer_events, sys.POLL);
        // Only a pointer that actually went somewhere: erasing and redrawing
        // the cursor is a read of the framebuffer and up to two writes per
        // pixel of it, and a button press or a wheel notch moves nothing.
        var moved = false;
        for (moves) |event| {
            const was_x = pointer_x;
            const was_y = pointer_y;
            handlePointer(event);
            if (pointer_x != was_x or pointer_y != was_y) moved = true;
        }

        if (dirty) {
            // A layout change moves every tile, so each client is told its new
            // size before anything is drawn from its surface.
            for (0..layout.MAX_WINDOWS) |i| {
                if (desktop.windows[i].used) tellSize(i);
            }
            paint();
            dirty = false;
            continue;
        }

        if (overlay_dirty) {
            // The panel and the pointer, and nothing else on the screen.
            cursor.hide(screen);
            paintPanel();
            cursor.show(screen, pointer_x, pointer_y);
            overlay_dirty = false;
            moved = false;
        }

        if (acted) paintCommitted();

        // Moving the pointer redraws the pointer, and nothing else. Everything
        // it could have changed set `dirty` above.
        if (moved) {
            cursor.hide(screen);
            cursor.show(screen, pointer_x, pointer_y);
        }

        // Nothing left to do, so sleep until something happens rather than
        // asking again in a moment. Every source above has an event, so there
        // is nothing a timer would catch that this does not.
        if (!acted and !moved) idle();
    }
}

// ---------------------------------------------------------------------------
// Waiting
// ---------------------------------------------------------------------------

/// What the manager listens to. Each is a counting event, so a thing that
/// happens while the loop is busy is still there when it comes back round.
const Source = enum {
    keys,
    pointer,
    children,
    channel,
    wm_settings,
    keyboard_settings,
    /// The time zone: the clock is drawn again in the new one.
    time_settings,
    power_settings,
    /// The network service: an address arriving or going, a link changing,
    /// a network the radio has heard. The bar's icon and its menu are what
    /// change, so the bar is told rather than asking on the clock's timer.
    network,
    /// The machine coming back from a sleep. The adapter was set its mode
    /// again on the way up and clears the pixels as it takes one, so
    /// everything on the screen has to be drawn afresh.
    woken,
    /// The supervisor asking the desktop to go, answered the way its own
    /// menu's leaving is: every window asked to close, the display given back.
    quit,
};

var sources: [@typeInfo(Source).@"enum".field_names.len]u32 = @splat(0);
var listening: usize = 0;

/// Remember a source's event, if the kernel gave us one. A source that failed
/// is left out of the wait rather than waited on as handle zero.
fn listenTo(which: Source, handle: u32) void {
    sources[@backingInt(which)] = handle;
    listening += 1;
}

/// Block until one of the sources has something, or until the clock in the bar
/// is due to change.
///
/// The whole loop above runs on polls, and this is what makes that correct: it
/// drains everything, finds nothing, and then sleeps here until there is
/// something to drain.
///
/// The timeout is not a poll. A poll is asking again in case something
/// happened; this is waiting for something that happens at a time already
/// known, and it is the difference between waking five times a second and
/// waking once a minute.
fn idle() void {
    var waiting: [sources.len]u32 = undefined;
    var count: usize = 0;
    for (sources) |handle| {
        if (handle == 0) continue;
        waiting[count] = handle;
        count += 1;
    }
    if (count == 0) return;

    // A timeout rather than a signal means nothing happened and the minute
    // turned, so the clock is wrong. The indicators beside it are asked at
    // the same time: they change on their own rather than in answer to
    // anything the manager did, and once a minute is often enough to notice
    // a cable pulled out.
    //
    // Only the bar is repainted for it. Setting `dirty` here redrew the
    // desktop and every window to move a five character clock, which on the
    // panel was a visible full-screen wipe once a minute.
    woken_by = null;
    const which = sys.waitMany(waiting[0..count], untilSomethingIsDue()) catch {
        // A timeout means nothing happened: the clock turned, or the machine
        // has now been alone long enough for something to be done about it.
        settleIdle();
        checkPack();
        forgetTheGone();
        bar.refresh();
        paintBar();
        return;
    };

    // The wait takes the signal it woke for, so the source that won is asked
    // about again a moment later and answers no. Keeping it is what makes the
    // polls above correct: a settings change is signalled once and is the
    // whole of the notice, so a signal lost is a change nobody takes up.
    if (which < count) woken_by = waiting[which];
}

/// Which source the last wait woke for, until something asks about it.
var woken_by: ?u32 = null;

/// How long the one wait may last: whichever of the clock and the idle
/// timers falls first.
fn untilSomethingIsDue() usize {
    var wait = untilTheClockTurns();
    const step = rest.stepFor(power_settings, idleFor());
    if (step.due_us) |due| wait = @min(wait, @as(usize, @intCast(due)));
    if (ending) |e| {
        const now = sys.clockMicros();
        if (e.nextMoment(now)) |at| wait = @min(wait, @as(usize, @intCast(at - now)));
    }
    return wait;
}

/// How long since anybody did anything.
fn idleFor() u64 {
    return sys.clockMicros() -| last_input_us;
}

/// Somebody is here: whatever was turned down comes back.
fn stirred() void {
    last_input_us = sys.clockMicros();
    if (screen_state != .awake) settleIdle();
}

/// Put the screen into whatever being left alone this long calls for.
///
/// The level chosen by hand is remembered rather than read back, because what
/// is read back while it is dimmed is the dimmed level: a machine that woke
/// twice would end up as dark as it could go.
fn settleIdle() void {
    const step = rest.stepFor(power_settings, idleFor());
    if (step.want == screen_state) return;

    const lamp = platform.backlight() orelse {
        screen_state = step.want;
        return;
    };

    if (screen_state == .awake) chosen_level = lamp.level;
    screen_state = step.want;

    _ = platform.setBacklight(@intCast(rest.levelFor(
        step.want,
        chosen_level,
        power_settings.dim_to,
        1,
    )));
}

/// What the pack says, and what was chosen to happen when it says it.
///
/// Read on the same wake as the clock, which is once a minute: a pack does
/// not fall five per cent between two of those, and asking oftener would be
/// asking the embedded controller for an answer nobody is waiting for.
fn checkPack() void {
    const cell = platform.battery() orelse return;
    const percent = platform.charge(cell) orelse return;
    const reached = rest.packStep(
        percent,
        cell.state() == .discharging,
        power_settings.warn_at,
        power_settings.low_at,
        pack_step,
    );
    if (reached == pack_step) return;
    pack_step = reached;
    if (reached == .fine) return;

    // Both steps are said; the second is then acted on.
    bar.warnBattery();
    paintBar();
    if (reached != .acted) return;

    switch (power_settings.low_action) {
        .warn => {},
        .sleep => sleepOrPowerOff(),
        .screen_off => {
            if (platform.backlight()) |lamp| {
                if (screen_state == .awake) chosen_level = lamp.level;
                screen_state = .off;
                _ = platform.setBacklight(0);
            }
        },
        .shut_down => beginEnding(.off, .unattended),
    }
}

/// Repaint the bar and nothing else. It fills its own band, so nothing has
/// to be cleared first; only the cursor has to be lifted if it is in the way.
fn paintBar() void {
    // A panel reaches well outside the strip, so with one open the pointer
    // is lifted whatever it is over. Tested against the strip alone, a
    // clock menu redrawn once a second painted over the pointer where it
    // stood, and the next motion stamped the stale pixels under it back
    // into the menu.
    const covered = bar.menuOpen() or cursor.covers(bar.band(info.width, info.height));
    if (covered) cursor.hide(screen);
    bar.paint(screen, info.width, info.height, &desktop);
    paintPanel();
    if (covered) cursor.show(screen, pointer_x, pointer_y);
}

/// Where the bar's panel was left on screen, so that a smaller one drawn in
/// its place knows what it has to put back. Empty with no panel open.
var panel_shown: Rect = .{};

/// The bar's panel, with whatever it no longer covers put back first.
///
/// A panel is not a window and leaves no damage behind it, so shrinking one
/// would otherwise keep showing what the larger one drew: the launcher
/// narrows on every character that shortens its list.
fn paintPanel() void {
    const wanted = bar.panelArea(info.width, info.height, &desktop);
    var vacated = region.Region.of(panel_shown);
    vacated.subtract(wanted);
    for (vacated.items()) |piece| repaintArea(piece);

    bar.paintOverlay(screen, info.width, info.height, &desktop);
    panel_shown = wanted;
}

/// Microseconds until the clock on show reads differently.
///
/// The bar says minutes and its menu says seconds, so what the machine has to
/// wake for depends on which of them somebody is looking at. Nothing polls
/// either way: this is the deadline on the one wait.
/// When anybody last did anything, and what the screen is in because of it.
var last_input_us: u64 = 0;
var screen_state: rest.State = .awake;
/// The level somebody chose, kept while it is turned down: what is read back
/// from a dimmed panel is the dimmed level.
var chosen_level: u32 = 0;
/// How far the current discharge has gone (`rest.packStep`).
var pack_step: rest.PackStep = .fine;

/// The low battery's sleep: to memory, or a clean power off on a machine
/// where waking is not verified, or where the sleep is refused. Sleeping
/// waits for the wake, however long, so the call waits without the
/// desktop's limit.
fn sleepOrPowerOff() void {
    var buf: [16]u8 = undefined;
    const unverified = if (sys.sysinfo("quirks.sleep", &buf)) |_| true else |_| false;
    if (!unverified) {
        const patience = sys.callPatience();
        sys.setCallPatience(0);
        defer sys.setCallPatience(patience);
        if (proto.platform.ask(.suspend_to_memory)) |_| return else |_| {}
    }
    beginEnding(.off, .unattended);
}

/// What the machine does when it is left alone and when the pack runs out.
var power_settings: proto.settings.Power = .{};

fn untilTheClockTurns() usize {
    const step: i64 = if (bar.clockOpen()) 1_000_000 else 60 * 1_000_000;
    const now = sys.realtimeMicros() orelse return @intCast(step);
    return @intCast(step - @mod(now, step));
}

/// Bindings are by keycode, not by symbol: a shortcut lives at a place on the
/// keyboard, and binding by symbol would move every one of them when the
/// layout changes between US and AZERTY. design/10-gui.md §4.5.
fn handleKey(event: sys.KeyEvent) void {
    const mods = event.mods;
    const code = event.code;

    // The bar takes every key while it has focus, so arrows walk tabs rather
    // than reaching a window. Everything it can be told by pointer it can be
    // told by keyboard, which is the point of it holding focus at all.
    if (bar.hasFocus()) {
        switch (bar.key(code, event.codepoint, mods, &desktop)) {
            // Still in the bar: the panel and the pointer, as a menu
            // following the pointer already does. A character typed into
            // the launcher or a highlight moved one row repainted the
            // desktop, every window on it, the bar and the overlay.
            .handled => {
                apply(bar.takePending());
                // The bar and its panel, which is all a key it handled can
                // have changed: a character typed into the launcher or a
                // highlight moved one row repainted the desktop, every
                // window on it, the bar and the overlay.
                paintBar();
                return;
            },
            // Done with: what it was in front of has to come back.
            .released => {
                apply(bar.takePending());
                dirty = true;
                return;
            },
            .ignored => {},
        }
    }

    if (!mods.super) return;

    // The numbers are a family rather than nine bindings: which desktop, and
    // whether to take the window along.
    if (@backingInt(code) >= @backingInt(KeyCode.n1) and @backingInt(code) <= @backingInt(KeyCode.n9)) {
        const tag: u8 = @intCast(@backingInt(code) - @backingInt(KeyCode.n1));
        if (mods.shift) desktop.moveToTag(tag) else desktop.view(tag);
        dirty = true;
        return;
    }

    // Everything else comes from the table the help pane reads, so a chord
    // that is listed is a chord that works and the other way round. The
    // switch is exhaustive: a binding added there without a handler here does
    // not build.
    const action = bindings.lookup(code, mods.shift) orelse return;
    perform(action);
}

/// Do one of the things the manager can do.
///
/// Reached from a chord and from the launcher, which finds these by name: a
/// list of what the keys do and a list of what can be asked for are the same
/// list, and two of them would drift the first time one grew a row.
fn perform(action: bindings.Action) void {
    switch (action) {
        .terminal => _ = sys.spawnDetached("/bin/eterm", &.{"eterm"}) catch {},

        // The command, rather than a second way of doing it: the picture is a
        // blit here and an encoding there, and the manager is the process
        // that must not stop to encode anything.
        .snapshot_screen => _ = sys.spawnDetached("/bin/screenshot", &.{ "screenshot", "screen" }) catch {},
        .snapshot_window => _ = sys.spawnDetached("/bin/screenshot", &.{ "screenshot", "window" }) catch {},
        .launcher => bar.openLauncher(&desktop),
        .focus_bar => bar.focus(&desktop),

        .focus_next => desktop.focusNext(1),
        .focus_previous => desktop.focusNext(-1),
        .zoom => desktop.zoom(),
        .maximise => _ = desktop.toggleMaximised(),
        .fill_display => if (desktop.toggleFullscreen()) ctx.damage(),
        .floating => desktop.toggleFloating(),
        // A step rather than a pixel: a window is put where it is wanted by
        // pressing a key a few times, not by holding one down.
        .move_left => moveFocused(-MOVE_STEP, 0),
        .move_right => moveFocused(MOVE_STEP, 0),
        .move_up => moveFocused(0, -MOVE_STEP),
        .move_down => moveFocused(0, MOVE_STEP),
        .master_smaller => desktop.nudgeMaster(-0.05),
        .master_larger => desktop.nudgeMaster(0.05),

        .view_left => desktop.viewRelative(-1),
        .view_right => desktop.viewRelative(1),
        .send_left => desktop.sendRelative(-1),
        .send_right => desktop.sendRelative(1),
        .view_previous => desktop.viewPrevious(),
        .new_desktop => _ = desktop.addDesktop(),

        .close_window => if (desktop.focused) |index| requestClose(index),
        // The escape hatch for a window that will not go when asked.
        .kill_window => if (desktop.focused) |index| dropWindow(index),
        .close_desktop => closeDesktop(desktop.tag),

        .previous_keymap => previousKeymap(),
        // A theme that cannot be changed on the machine it runs on is not
        // themable in any useful sense. The file decides the default; this
        // tries the others without editing it.
        .cycle_theme => {
            _ = theme.cycle();
            broadcastTheme();
        },
    }

    dirty = true;
}

/// The floating window being dragged. Super and the left button together: a
/// bare drag belongs to whatever is inside the window, which would otherwise
/// never see one.
/// Whether Super is down, which is what turns a drag into a window being
/// moved rather than a click inside one.
var super_held = false;

var dragging: ?usize = null;

fn handlePointer(event: sys.PointerEvent) void {
    stirred();
    const moved_x = event.x - pointer_x;
    const moved_y = event.y - pointer_y;
    pointer_x = event.x;
    pointer_y = event.y;

    // A drag in progress is the whole of what the pointer means until the
    // button comes up.
    if (dragging) |index| {
        if (!event.buttons.left) {
            dragging = null;
        } else if (moved_x != 0 or moved_y != 0) {
            desktop.moveFloating(index, moved_x, moved_y);
            dirty = true;
        }
        buttons = event.buttons;
        return;
    }

    if (super_held and !buttons.left and event.buttons.left) {
        if (windowAt(event.x, event.y)) |index| {
            if (desktop.windows[index].layer != .tiled) {
                dragging = index;
                desktop.focused = index;
                buttons = event.buttons;
                dirty = true;
                return;
            }
        }
    }

    // An open menu tracks the pointer. Nothing else does: motion is otherwise
    // just the cursor moving, and repainting for it is what made the display
    // flicker.
    if (bar.hover(event.x, event.y, info.width, info.height, &desktop)) overlay_dirty = true;
    const was_down = buttons.left;
    const was_right = buttons.right;
    buttons = event.buttons;

    // Focus follows click, not hover: at this size and with a touchpad this
    // small, hovering over the wrong tile is something that happens by
    // accident several times a minute.
    const pressed_left = !was_down and buttons.left;
    const pressed_right = !was_right and buttons.right;

    if (pressed_left or pressed_right) {
        // The bar gets first refusal: a menu it has open is modal, and it
        // reaches below its own strip.
        const was_focused = desktop.focused;
        const menu_before = bar.menuOpen();
        const action = bar.click(event.x, event.y, info.width, info.height, pressed_right, &desktop);
        if (action == .none and pressed_left) desktop.focusAt(event.x, event.y);
        apply(action);

        // Only when the desktop actually looks different. A click inside a
        // window belongs to the window, and repainting the screen for it is
        // what a person sees as the whole display flashing.
        //
        // A menu that is still open after the press changed only itself: the
        // volume was dragged, a row was chosen, a panel appeared over pixels
        // that are still good. A menu that has just closed is the one case
        // that needs the screen back, because what it covered is gone.
        const menu_after = bar.menuOpen();
        if (action != .none or desktop.focused != was_focused or (menu_before and !menu_after)) {
            dirty = true;
        } else if (menu_before or menu_after) {
            overlay_dirty = true;
        }
    }

    // Whatever the bar did not take goes to the window under the pointer. A
    // click that focused a window is passed through as well, so a control
    // under it responds to the same press that gave it focus rather than
    // needing a second one.
    if (!bar.contains(event.y, info.height) and !bar.modal()) {
        postPointer(event, buttons.left);
    }
}

// ---------------------------------------------------------------------------
// Serving clients
//
// The other half of the loop. Requests arrive on one channel from every
// client; the kernel attests who sent each one, so a client cannot act for
// another and no per-client channel is needed to tell them apart.
// ---------------------------------------------------------------------------

const wire = proto.wm;

/// Handle every request waiting, without blocking.
fn serve() bool {
    var handled = false;

    while (true) {
        var message: sys.Message = .{};
        const request = sys.recv(service, &message, sys.POLL) orelse break;
        handled = true;

        // A client sends bytes, and both of these are answers a client can
        // provoke rather than things a client can be trusted not to do. The
        // manager is the desktop: a request it cannot understand is refused,
        // because the alternative to refusing is the desktop ending.
        var reply: Answer = .{ .rep = .{ .status = .bad_request, .gen = table.generation } };
        if (message.len >= @sizeOf(wire.Req)) {
            const req: *const wire.Req = @ptrCast(@alignCast(&message.data));
            if (wire.known(req.tag)) reply = dispatch(message.sender, req, &message);
        }

        var answer = sys.Message.init(std.mem.asBytes(&reply.rep), reply.handles);
        sys.replyMsg(service, request.token, &answer) catch {};

        const carried = message.handles[0..@min(message.handle_count, message.handles.len)];
        for (carried, 0..) |handle, i| {
            if (i == 0 and reply.kept_first) continue;
            sys.close(handle);
        }
    }

    return handled;
}

const Answer = struct {
    rep: wire.Rep,
    handles: []const u32 = &.{},
    /// Whether the handler kept the first handle the request carried. Every
    /// other one is closed once the request is answered: the kernel put
    /// them in this process's table, and a handle nobody closes pins its
    /// object and one of the table's slots.
    kept_first: bool = false,
};

fn dispatch(pid: u32, req: *const wire.Req, message: *const sys.Message) Answer {
    return switch (req.tag) {
        .hello => onHello(pid, req),
        .create_win => onCreate(pid, req),
        .attach => onAttach(pid, req, message),
        .commit => onCommit(pid, req),
        .set_title => onTitle(pid, req),
        .clipboard => onClipboard(),
        .snapshot => onSnapshot(req, message),
        .clipboard_put => onClipboardPut(req),
        .map => onMap(pid, req),
        .resize_win => onResize(pid, req),
        .unmap, .destroy_win => onDestroy(pid, req),
        .bye => blk: {
            forgetClient(pid);
            break :blk .{ .rep = .{ .gen = table.generation } };
        },
    };
}

// ---------------------------------------------------------------------------
// The clipboard
//
// One buffer for the whole session, held here because the manager is the one
// process every window already talks to and the only one that outlives them
// all. Copying is a request, so the length written here is the manager's word
// rather than a client's; pasting is a read of mapped memory and costs
// nothing at all.
// ---------------------------------------------------------------------------

var clipboard_handle: u32 = 0;
var clipboard: []u8 = &.{};
var clipboard_out: [1]u32 = @splat(0);

fn clipboardHead() ?*wire.ClipHead {
    if (clipboard.len < @sizeOf(wire.ClipHead)) return null;
    return @ptrCast(@alignCast(clipboard.ptr));
}

fn openClipboard() void {
    const handle = sys.shmCreate(wire.CLIPBOARD_BYTES) catch return;
    const mapped = sys.shmMap(@intCast(handle), .{ .writable = true }) orelse return;

    clipboard_handle = @intCast(handle);
    clipboard = @as([*]u8, @ptrCast(mapped))[0..wire.CLIPBOARD_BYTES];
    if (clipboardHead()) |head| head.* = .{};
}

/// Copy what is on the display into the segment the client handed over.
///
/// The pixels rather than a file: encoding a picture and writing it takes as
/// long on this machine as a person would notice, and the manager is the one
/// process that must not stop. What it does here is a blit, which is the
/// thing it is already fastest at.
fn onSnapshot(req: *const wire.Req, message: *const sys.Message) Answer {
    const handle = if (message.handle_count > 0) message.handles[0] else return .{ .rep = .{ .status = .no_room, .gen = table.generation } };

    const whole = Rect{ .x = 0, .y = 0, .w = info.width, .h = info.height };
    const area = switch (req.body.snapshot.of) {
        // Nothing focused is not a refusal: a desktop with no window on it is
        // a picture of an empty desktop.
        .focused => if (desktop.focused) |which| desktop.windows[which].area else whole,
        else => whole,
    };
    if (area.isEmpty()) return .{ .rep = .{ .status = .no_room, .gen = table.generation } };

    const w: usize = @intCast(area.w);
    const h: usize = @intCast(area.h);
    const room = sys.shmSize(handle) orelse 0;
    if (room < w * h * @sizeOf(eui.Color)) {
        return .{ .rep = .{ .status = .no_room, .gen = table.generation } };
    }

    const into = sys.shmMap(handle, .{ .writable = true }) orelse
        return .{ .rep = .{ .status = .no_room, .gen = table.generation } };
    defer sys.shmUnmap(into);

    // The pointer is part of what is on the screen, so it is put down before
    // the copy and taken up again after: a picture without it would be a
    // picture of something nobody was looking at.
    const shown = cursor.covers(area);
    if (shown) cursor.hide(screen);

    const target = eui.Surface.init(@ptrCast(@alignCast(into)), @intCast(w), @intCast(h), @intCast(w));
    target.copyFrom(screen.clipped(area), -area.x, -area.y, .{ .x = 0, .y = 0, .w = area.w, .h = area.h });

    if (shown) cursor.show(screen, pointer_x, pointer_y);

    return .{ .rep = .{
        .gen = table.generation,
        .body = .{ .snapshot = .{ .w = @intCast(w), .h = @intCast(h), .stride_px = @intCast(w) } },
    } };
}

fn onClipboard() Answer {
    if (clipboard_handle == 0) {
        return .{ .rep = .{ .status = .no_room, .gen = table.generation } };
    }

    const head = clipboardHead() orelse
        return .{ .rep = .{ .status = .no_room, .gen = table.generation } };

    clipboard_out = .{clipboard_handle};
    return .{
        .rep = .{
            .gen = table.generation,
            .body = .{ .clip = .{
                .len = @intCast(head.len),
                .capacity = @intCast(clipboard.len - @sizeOf(wire.ClipHead)),
            } },
        },
        .handles = &clipboard_out,
    };
}

/// A client says how much it wrote. Clamped here, because every other window
/// reads this length to decide how far into the segment to look.
fn onClipboardPut(req: *const wire.Req) Answer {
    const head = clipboardHead() orelse
        return .{ .rep = .{ .status = .no_room, .gen = table.generation } };

    const room = clipboard.len - @sizeOf(wire.ClipHead);
    head.len = @min(req.body.clip.len, room);
    head.generation +%= 1;

    return .{ .rep = .{
        .gen = table.generation,
        .body = .{ .clip = .{ .len = @intCast(head.len), .capacity = @intCast(room) } },
    } };
}

var hello_handles: [3]u32 = @splat(0);

/// Where the faces live in the image, and the most a pack may come to.
const FONTS = "/share/fonts.pack";
const FONTS_MAX = 4 << 20;

/// The segment holding them, kept for the life of the desktop: every client
/// maps this one, so the glyphs are in memory once however many windows are
/// open.
var fonts_handle: u32 = 0;

fn openFonts() !void {
    // What the file is before it is read, so a segment is asked for once and
    // at the right size.
    var record: [512]u8 = undefined;
    const told = sys.stat(FONTS, &record) catch return error.NoFile;
    const entry = sys.Dirent.decode(&record, told) orelse return error.NoFile;
    if (entry.size == 0 or entry.size > FONTS_MAX) return error.BadFile;

    const created = sys.shmCreate(entry.size) catch return error.NoMemory;
    fonts_handle = @intCast(created);

    const at = sys.shmMap(fonts_handle, .{ .writable = true }) orelse return error.NoMemory;
    const bytes = at[0..entry.size];
    const read = file.readWhole(FONTS, bytes) orelse return error.NoFile;
    if (read != entry.size) return error.BadFile;
    if (!eui.use(bytes)) return error.BadFile;
}

fn onHello(pid: u32, req: *const wire.Req) Answer {
    if (req.body.hello.proto != wire.VERSION) {
        return .{ .rep = .{ .status = .bad_version, .gen = table.generation } };
    }

    forgetTheGone();
    const client = table.admit(pid, &req.body.hello.app_name) orelse {
        return .{ .rep = .{ .status = .no_room, .gen = table.generation } };
    };

    hello_handles = .{ client.events_handle, client.signal, fonts_handle };

    return .{
        .rep = .{
            .gen = table.generation,
            .body = .{ .hello = .{
                .screen_w = @intCast(info.width),
                .screen_h = @intCast(info.height),
                .caps = 0,
                .look = appearance(),
            } },
        },
        .handles = &hello_handles,
    };
}

/// Where a client's asked-for placement puts its window.
///
/// A dialog floats: it centres over whatever raised it, which the tiling has
/// nowhere to put, and a dialog that got tiled would split the window it was
/// asked from in half.
fn layerFor(placement: wire.Placement) layout.Layer {
    return switch (placement) {
        .floating, .dialog => .floating,
        // Anything this build does not know about is a window like any other.
        // Filling the display is among those: it is a person's choice about a
        // window in front of them, made here, and a program that could ask
        // for it would be making that choice for whoever was using something
        // else at the time.
        .tiled, _ => .tiled,
    };
}

fn onCreate(pid: u32, req: *const wire.Req) Answer {
    if (table.find(pid) == null) return refuse(.bad_request);

    const index = desktop.open(
        "",
        layerFor(req.body.create.placement),
        req.body.create.min_w,
        req.body.create.min_h,
    ) orelse return refuse(.no_room);

    const w = &desktop.windows[index];
    if (w.layer == .fullscreen) desktop.arrange();
    w.client_pid = pid;
    // The client's id for the window, which is per client rather than global:
    // the slot index is ours and would collide across clients.
    w.client_win = @intCast(index);
    dirty = true;

    // The size is the server's decision in a tiling manager, so the client is
    // told rather than asked. It finds out through `configure`.
    tellSize(index);

    return .{ .rep = .{
        .gen = table.generation,
        .body = .{ .create = .{ .win = w.client_win } },
    } };
}

/// A program asking for a size. Only a window outside the tiling has one of
/// its own, and the frame is the drawable size with the border around it.
fn onResize(pid: u32, req: *const wire.Req) Answer {
    const index = desktop.byClient(pid, req.win) orelse return refuse(.no_window);

    const border = borderWidth() * 2;
    desktop.resizeFloating(index, req.body.resize.w + border, req.body.resize.h + border);
    dirty = true;
    tellSize(index);

    return .{ .rep = .{ .gen = table.generation } };
}

fn onAttach(pid: u32, req: *const wire.Req, message: *const sys.Message) Answer {
    const index = desktop.byClient(pid, req.win) orelse return refuse(.no_window);
    if (message.handle_count < 1) return refuse(.bad_request);

    const handle = message.handles[0];
    const surface = clients.adoptSurface(
        handle,
        req.body.attach.w,
        req.body.attach.h,
        req.body.attach.stride_px,
    ) orelse return refuse(.no_room);

    // The previous surface is released only now, so there is never a moment
    // with nothing to composite from.
    desktop.windows[index].surface.release();
    desktop.windows[index].surface = surface;
    dirty = true;

    return .{ .rep = .{ .gen = table.generation }, .kept_first = true };
}

fn onCommit(pid: u32, req: *const wire.Req) Answer {
    const index = desktop.byClient(pid, req.win) orelse return refuse(.no_window);
    const commit = req.body.commit;

    // What the client says changed, not the whole window. A window redraws
    // whenever the pointer crosses it, and repainting all of it for that is
    // what a person sees as flicker.
    //
    // No rectangles means nothing changed, which is the common answer from a
    // toolkit whose controls all decided they looked the same as last pass.
    // A client that wants everything says so by naming everything.
    for (commit.rects[0..@min(commit.n, commit.rects.len)]) |r| {
        desktop.windows[index].damage.add(.{ .x = r.x, .y = r.y, .w = r.w, .h = r.h });
    }
    return .{ .rep = .{ .gen = table.generation } };
}

fn onTitle(pid: u32, req: *const wire.Req) Answer {
    const index = desktop.byClient(pid, req.win) orelse return refuse(.no_window);
    const n = @min(req.body.title.len, req.body.title.text.len);
    desktop.windows[index].setTitle(req.body.title.text[0..n]);
    dirty = true;
    return .{ .rep = .{ .gen = table.generation } };
}

fn onMap(pid: u32, req: *const wire.Req) Answer {
    const index = desktop.byClient(pid, req.win) orelse return refuse(.no_window);
    desktop.windows[index].mapped = true;
    dirty = true;
    return .{ .rep = .{ .gen = table.generation } };
}

fn onDestroy(pid: u32, req: *const wire.Req) Answer {
    const index = desktop.byClient(pid, req.win) orelse return refuse(.no_window);

    desktop.windows[index].surface.release();
    desktop.close(index);
    dirty = true;

    return .{ .rep = .{ .gen = table.generation } };
}

/// Switch to the keyboard layout used before this one.
///
/// Through the settings rather than straight at the kernel, because a layout
/// chosen with a chord and one chosen in a settings file should be the same
/// choice: `cfgd` applies it and writes it down, so it is still the layout
/// next time, and keeps the one given up as the one to switch back to.
fn previousKeymap() void {
    const input = proto.settings.load("input");
    proto.settings.set("input.keymap", @tagName(input.previous)) catch return;

    dirty = true;
}

var settings_event: u32 = 0;
var power_event: u32 = 0;
var keyboard_event: u32 = 0;
var time_event: u32 = 0;
var network_event: u32 = 0;
/// The machine waking from a sleep, or zero where nothing offers one.
var wake_event: u32 = 0;

/// The network service said something changed. Only the bar has anything to
/// show for it, so only the bar is repainted: setting the whole desktop dirty
/// to move one icon is the full-screen wipe this path exists to avoid.
/// Whether `event` has been signalled since it was last asked. A poll that
/// finds nothing refuses, which is what "not since last time" is.
/// Whether `event` has something, counting the signal the last wait took.
///
/// Spent on the first ask, so one signal is one answer however many places
/// ask about it.
fn woke(event: u32) bool {
    if (woken_by == event) {
        woken_by = null;
        return true;
    }
    _ = sys.waitMany(&.{event}, sys.POLL) catch return false;
    return true;
}

/// Stop the machine with the session where it is.
///
/// Asked of the platform service, which is the only thing that can evaluate
/// the firmware's own methods, and which does not answer until the machine is
/// awake again. The redraw is not done here: waking signals the same event
/// every other service watches, and the loop below answers it.
fn goToSleep() void {
    // Nothing is said when it refuses. The service says why in the record,
    // which is where an answer of that kind belongs; the session is exactly
    // where it was and the menu has already closed over it.
    // The answer comes only after the machine has slept and woken, however
    // long that is, so this one call waits without the desktop's limit.
    const patience = sys.callPatience();
    sys.setCallPatience(0);
    defer sys.setCallPatience(patience);
    proto.platform.ask(.suspend_to_memory) catch {};
}

/// Draw everything again, the machine having been asleep.
///
/// Nothing about the session changed while it slept: the same windows are
/// open at the same places. What changed is the screen itself, which was set
/// its mode again by a part that clears its pixels as it takes one, so what
/// is on it is nothing.
fn wokeFromSleep() bool {
    if (wake_event == 0) return false;
    if (!woke(wake_event)) return false;
    cursor.invalidate();
    dirty = true;
    return true;
}

fn networkChanged() bool {
    if (network_event == 0) return false;
    if (!woke(network_event)) return false;
    bar.networkChanged();
    paintBar();
    return true;
}

/// Take up a settings change somebody else made.
///
/// Checked without blocking, because the loop blocks once at the bottom on
/// every source at once, including this one.
fn settingsChanged() bool {
    // The keyboard is somebody else's to apply; all this has to do is redraw
    // the two letters in the bar that say which one it is.
    if (keyboard_event != 0 and woke(keyboard_event)) {
        if (config.reloadKeyboard()) dirty = true;
    }

    // The zone the clock is shown in. The bar reads it on every paint.
    if (time_event != 0 and woke(time_event)) {
        _ = zone.refresh();
        dirty = true;
    }

    // What to do when the machine is left alone. Taken up as soon as it is
    // chosen, so somebody setting it to never does not have to wait out the
    // old interval to find out whether it worked.
    if (power_event != 0 and woke(power_event)) {
        power_settings = proto.settings.load("power");
        stirred();
    }

    if (settings_event == 0) return false;
    if (!woke(settings_event)) return false;
    if (!config.reload()) return false;

    const wanted = config.current();
    desktop.mfact = @splat(wanted.masterFraction());
    desktop.setBounds(
        bar.contentArea(info.width, info.height),
        .{ .x = 0, .y = 0, .w = info.width, .h = info.height },
    );

    // The theme is the desktop's, not this process's: a client draws its own
    // window and has to be told what changed under it.
    broadcastTheme();
    ctx.damage();
    dirty = true;
    return true;
}

/// The active theme's name, padded for the wire.
fn themeName() [16]u8 {
    var padded: [16]u8 = @splat(0);
    const name = theme.current().name;
    const n = @min(name.len, padded.len);
    @memcpy(padded[0..n], name[0..n]);
    return padded;
}

/// Tell every client the appearance changed, so the desktop stays one desktop.
///
/// Two events, because a record's body is sixteen bytes and the theme's name
/// alone fills it: the name, then the highlight and size, and a client acts on
/// the pair.
fn broadcastTheme() void {
    const look = appearance();
    for (&table.clients) |*client| {
        if (client.pid == 0) continue;
        client.post(.{
            .tag = .theme,
            .t_us = @truncate(sys.clockMicros()),
            .body = .{ .theme = .{ .name = look.theme } },
        });
        client.post(.{
            .tag = .look,
            .t_us = @truncate(sys.clockMicros()),
            .body = .{ .look = .{ .accent = look.accent, .scale = look.scale } },
        });
    }
}

/// How the desktop looks right now, as a client is told it.
fn appearance() proto.wm.Appearance {
    const chosen = config.current();
    return .{
        .theme = themeName(),
        .accent = chosen.accent.rgb(),
        .scale = chosen.scale,
    };
}

/// Carry out whatever the bar decided.
///
/// Session actions come back here rather than being done in the bar, because
/// ending a session means handing the display back and letting the console
/// have it again, which is the manager's business and not the menu's.
fn apply(action: bar.Action) void {
    switch (action) {
        .none, .consumed => {},
        .close_window => |index| requestClose(index),
        .close_desktop => |tag| closeDesktop(tag),
        .quit => quit(),
        .sleep => goToSleep(),
        .reboot => beginEnding(.restart, .person),
        .power_off => beginEnding(.off, .person),
        .ending => |choice| switch (choice) {
            .show => if (windowsLeft().first) |index| {
                desktop.viewWindow(index);
                dirty = true;
            },
            .cancel => cancelEnding(),
            .anyway => finishEnding(),
        },
        // Wherever it is: the launcher finds a window by name, and a window
        // found on another desktop is no use until that desktop is in view.
        .focus_window => |index| desktop.viewWindow(index),
        .verb => |what| perform(what),
    }
}

/// Whether the supervisor asked the desktop to go.
fn askedToQuit() bool {
    const handle = sources[@backingInt(Source.quit)];
    return handle != 0 and woke(handle);
}

/// End the session: ask every client to go, give the display back, and exit.
///
/// The console gets the framebuffer again when the display handle closes, so
/// whatever started the manager finds a working terminal rather than a screen
/// still showing a desktop nobody is driving.
fn quit() noreturn {
    for (0..layout.MAX_WINDOWS) |i| {
        if (desktop.windows[i].used) requestClose(i);
    }

    // The display goes back before anything is said, because the console
    // throws away whatever is written while it is suspended: a farewell
    // printed with the desktop still up is a farewell nobody reads.
    if (held) |*screen_held| screen_held.release();
    out.text("eeewm: the desktop has exited. Start it again with: svc start eeewm\n");
    out.flush();
    sys.exit(0);
}

/// Ask a window to close, or close it if nothing owns it.
///
/// A client is asked rather than dropped: it may have something to save, and
/// taking its surface away gives it no chance to. One that ignores the request
/// is dealt with by `Mod+Shift+k`, which is the escape hatch for a program
/// that will not go.
fn requestClose(index: usize) void {
    const w = &desktop.windows[index];
    if (!w.used) return;

    if (w.client_pid == 0) {
        desktop.close(index);
        dirty = true;
        return;
    }

    const client = table.find(w.client_pid) orelse {
        dropWindow(index);
        return;
    };
    client.post(.{
        .tag = .close_req,
        .win = w.client_win,
        .t_us = @truncate(sys.clockMicros()),
    });
}

/// Let go of everything a client had.
///
/// Both for a client that says goodbye and for one that simply exits. The
/// second is the ordinary case rather than the exception: a program closed
/// from its own menu, or one that crashed, never gets to say anything, and a
/// window left behind by a process that no longer exists is a window nothing
/// can ever remove.
/// Let go of every client whose process has ended. A program started from a
/// terminal is the shell's child, so its exit reaches nobody here; without
/// this its windows stay on screen and its slot stays taken until the table
/// refuses everyone.
fn forgetTheGone() void {
    for (table.clients) |c| {
        if (c.pid != 0 and !sys.alive(c.pid)) forgetClient(c.pid);
    }
}

fn forgetClient(pid: u32) void {
    for (0..layout.MAX_WINDOWS) |i| {
        const w = &desktop.windows[i];
        if (w.used and w.client_pid == pid) dropWindow(i);
    }
    table.evict(pid);
}

/// Take a window away without asking. For a client that has gone, or one that
/// refused to.
fn dropWindow(index: usize) void {
    desktop.windows[index].surface.release();
    desktop.close(index);
    dirty = true;
}

/// Close everything on a desktop, then the desktop itself.
pub fn closeDesktop(tag: u8) void {
    var buf: [layout.MAX_WINDOWS]usize = undefined;
    const list = desktop.windowsToClose(tag, &buf);
    for (list) |index| requestClose(index);

    // Nothing removes the desktop: it stops existing when its windows have
    // gone and nobody is looking at it. If we are looking at it, look at the
    // lowest desktop that still has something, or home.
    if (tag == desktop.tag) {
        const occupied_tags = desktop.occupied();
        for (0..layout.MAX_DESKTOPS) |t| {
            if (t != tag and occupied_tags[t]) {
                desktop.view(@intCast(t));
                dirty = true;
                return;
            }
        }
        desktop.view(0);
    }
    dirty = true;
}

fn refuse(status: wire.Status) Answer {
    return .{ .rep = .{ .status = status, .gen = table.generation } };
}

/// Tell a window's client what size it is, if that has changed.
fn tellSize(index: usize) void {
    const w = &desktop.windows[index];
    if (w.client_pid == 0) return;

    const inner = contentRect(index);
    const width: u16 = @intCast(@max(inner.w, 0));
    const height: u16 = @intCast(@max(inner.h, 0));
    if (width == w.told_w and height == w.told_h) return;

    w.told_w = width;
    w.told_h = height;

    const client = table.find(w.client_pid) orelse return;
    client.post(.{
        .tag = .configure,
        .win = w.client_win,
        .t_us = @truncate(sys.clockMicros()),
        .body = .{ .configure = .{ .w = width, .h = height } },
    });
}

/// How far a window's content sits inside its tile.
///
/// One number for every window, whatever its state. The compositor, the size
/// the client was told, and the coordinates a pointer event arrives in all
/// measure from this edge, and an edge that moved when a window took focus
/// would move it under three things that had not been told.
fn borderWidth() i32 {
    return theme.current().border_width;
}

/// What the ring around a window is drawn in.
fn borderColour(focused: bool, alone: bool) eui.Color {
    const t = theme.current();
    if (alone) return wallpaper();
    return if (focused) t.border_focused else t.border;
}

/// Where a window's client content goes: the tile, less its border.
fn contentRect(index: usize) Rect {
    return desktop.windows[index].area.inset(borderWidth());
}

/// Send pointer input to whichever window is under the pointer.
///
/// Coordinates are made window-local before they go: a client knows how large
/// it is and nothing about where it sits, which is what lets the manager move
/// a tile without telling anyone.
fn postPointer(event: sys.PointerEvent, pressed: bool) void {
    const index = windowAt(event.x, event.y) orelse return;
    const w = &desktop.windows[index];
    if (w.client_pid == 0) return;

    const client = table.find(w.client_pid) orelse return;
    const inner = contentRect(index);

    const local_x: i16 = @intCast(event.x - inner.x);
    const local_y: i16 = @intCast(event.y - inner.y);
    const now: u32 = @truncate(sys.clockMicros());

    if (event.buttons_changed) {
        client.post(.{
            .tag = .ptr_button,
            .win = w.client_win,
            .t_us = now,
            .body = .{ .button = .{
                .btn = 0,
                .down = @intFromBool(pressed),
                .x = local_x,
                .y = local_y,
            } },
        });
        return;
    }

    if (event.wheel != 0) {
        client.post(.{
            .tag = .scroll,
            .win = w.client_win,
            .t_us = now,
            .body = .{ .scroll = .{ .dy = event.wheel, .dx = 0 } },
        });
        return;
    }

    client.post(.{
        .tag = .ptr_motion,
        .win = w.client_win,
        .t_us = now,
        .body = .{ .motion = .{ .x = local_x, .y = local_y } },
    });
}

/// How far a floating window goes for one press. Large enough to cross the
/// screen in a few, small enough to place a window against something.
const MOVE_STEP: i32 = 32;

fn moveFocused(dx: i32, dy: i32) void {
    const index = desktop.focused orelse return;
    desktop.moveFloating(index, dx, dy);
    dirty = true;
}

/// The topmost window containing a point, floating windows first.
fn windowAt(x: i32, y: i32) ?usize {
    var buf: [layout.MAX_WINDOWS]usize = undefined;
    const list = desktop.visible(&buf);

    var k = list.len;
    while (k > 0) {
        k -= 1;
        if (desktop.windows[list[k]].area.contains(x, y)) return list[k];
    }
    return null;
}

/// Send input to whichever client owns the focused window.
fn postToFocused(event: wire.Ev) void {
    const index = desktop.focused orelse return;
    const w = &desktop.windows[index];
    if (w.client_pid == 0) return;

    const client = table.find(w.client_pid) orelse return;
    var copy = event;
    copy.win = w.client_win;
    copy.t_us = @truncate(sys.clockMicros());
    client.post(copy);
}

// ---------------------------------------------------------------------------
// Ending the session
// ---------------------------------------------------------------------------

/// The session ending, while it waits for the windows to close.
var ending: ?ending_mod.Ending = null;
/// What the panel last said: how many windows, and whether it offers to go
/// on regardless. Said again only when one of them changes.
var ending_count: usize = 0;
var ending_offered = false;

/// Power off or restart once every window has gone, asking each to close
/// first so a program with unsaved work can ask about it (`ending.zig`).
fn beginEnding(way: ending_mod.Way, who: ending_mod.Who) void {
    if (ending != null) return;
    ending = .{ .way = way, .who = who, .since_us = sys.clockMicros() };
    for (0..layout.MAX_WINDOWS) |index| requestClose(index);
    sayEnding();
    dirty = true;
}

/// The window the ending waits on first, and how many it waits on.
fn windowsLeft() struct { first: ?usize, count: usize } {
    var first: ?usize = null;
    var count: usize = 0;
    for (desktop.windows, 0..) |w, index| {
        if (!w.used) continue;
        if (first == null) first = index;
        count += 1;
    }
    return .{ .first = first, .count = count };
}

/// Go once the last window has gone, and keep the panel saying what is left.
fn checkEnding() void {
    const e = ending orelse return;
    const now = sys.clockMicros();
    const left = windowsLeft();
    switch (e.step(left.count, now)) {
        .go => finishEnding(),
        .wait => if (left.count != ending_count or e.offersAnyway(now) != ending_offered) {
            sayEnding();
            overlay_dirty = true;
        },
    }
}

fn sayEnding() void {
    const e = ending orelse return;
    const left = windowsLeft();
    const first = left.first orelse return;
    ending_count = left.count;
    ending_offered = e.offersAnyway(sys.clockMicros());
    bar.showEnding(.{
        .doing = e.doing(),
        .waiting_for = desktop.windows[first].name(),
        .more = left.count - 1,
        .anyway = if (ending_offered) e.anyway() else null,
    });
}

fn cancelEnding() void {
    ending = null;
    bar.endEnding();
    dirty = true;
}

/// Hand the machine to the platform service. Returns only when it refused,
/// and then the session carries on with whatever is still open; the service
/// says why in the record.
fn finishEnding() void {
    const e = ending orelse return;
    cancelEnding();
    proto.platform.power(switch (e.way) {
        .off => .off,
        .restart => .restart,
    }) catch {};
}
