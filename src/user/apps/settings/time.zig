//! The Time pane: the zone (`time.zone`, by country, then zone), and
//! whether the time comes from the network (`time.ntp`) or is set by hand
//! through the clock service, as `date set` does.

const std = @import("std");
const eui = @import("eui");
const lib = @import("lib");
const proto = @import("proto");
const ulib = @import("ulib");

const app = @import("../settings.zig");
const tz = lib.tz;
const choosing = tz.choosing;
const str = lib.str;
const theme = eui.theme;

const ctx = &proto.app.ctx;

/// UTC first, as the entry for a machine kept in no country's time, then
/// every country by name.
const country_labels = labels: {
    var names: [1 + tz.zones.countries.len][]const u8 = undefined;
    names[0] = "None (UTC)";
    for (tz.zones.countries, 1..) |each, i| names[i] = each.name;
    const frozen = names;
    break :labels frozen;
};

/// The zone in force, read when the pane is first drawn and after each
/// change it makes.
var place: ?tz.Place = null;
/// The country chosen, which a zone kept for several countries cannot say
/// alone: Luxembourg chosen stays Luxembourg, though its zone is Brussels.
var country: ?usize = null;

const Source = enum(u1) { network, manual };
var source: Source = .network;

const Line = eui.text.Field(16);
var date_line: Line = .{};
var clock_line: Line = .{};
/// Why the last Set failed, or empty.
var note: []const u8 = "";

pub fn draw(pane: eui.Rect) i32 {
    const t = theme.current();
    const row = t.control_height;
    var y = drawZone(pane, pane.y, .fit);

    y = app.group(&y, .{ .x = pane.x, .y = y, .w = pane.w, .h = row }, "Date and time");
    const sw = eui.widget.switchWidth();
    ctx.rowText(.{ .x = pane.x, .y = y, .w = pane.w - sw, .h = row }, "Automatic", t.text);
    const automatic = source == .network;
    if (ctx.onOff(.{ .x = pane.right() - sw, .y = y, .w = sw, .h = row }, automatic) != automatic) {
        chooseSource(if (automatic) .manual else .network);
    }
    y += row + t.padding;

    if (source == .manual) y = drawManual(pane, y);
    return y + t.control_height;
}

/// The country and zone choosers and the zone in force, from `from`; also
/// the first-boot setup's. Returns where the next row goes.
pub fn drawZone(pane: eui.Rect, from: i32, span: eui.dropdown.Span) i32 {
    const t = theme.current();
    const row = t.control_height;
    const here = place orelse load();
    var y = from;
    const full = eui.Rect{ .x = pane.x, .y = y, .w = pane.w, .h = row };

    y = app.group(&y, full, "Country");
    const width = eui.dropdown.widthIn(pane.w, span, &country_labels, .{});
    const shown: usize = if (country) |index| index + 1 else 0;
    const picked = eui.dropdown.run(ctx, .{ .x = pane.x, .y = y, .w = width, .h = row }, &country_labels, shown);
    if (picked != shown) {
        if (picked == 0) {
            choose(null, tz.UTC);
        } else {
            var room: [choosing.ZONES_MAX]u16 = undefined;
            // The country's most populous zone, which the table lists first.
            choose(picked - 1, tz.zones.zones[choosing.zonesIn(picked - 1, &room)[0]].name);
        }
    }
    y += row + t.padding;

    if (country) |index| {
        var room: [choosing.ZONES_MAX]u16 = undefined;
        const kept = choosing.zonesIn(index, &room);
        if (kept.len > 1) {
            y = app.group(&y, .{ .x = pane.x, .y = y, .w = pane.w, .h = row }, "Time zone");
            var names: [choosing.ZONES_MAX][40]u8 = undefined;
            var zone_labels: [choosing.ZONES_MAX][]const u8 = undefined;
            var at: usize = 0;
            for (kept, 0..) |zone, i| {
                zone_labels[i] = choosing.label(&names[i], tz.zones.zones[zone]);
                if (std.mem.eql(u8, tz.zones.zones[zone].name, here.name)) at = i;
            }
            const area = eui.Rect{ .x = pane.x, .y = y, .w = eui.dropdown.widthIn(pane.w, span, zone_labels[0..kept.len], .{}), .h = row };
            const now = eui.dropdown.run(ctx, area, zone_labels[0..kept.len], at);
            if (now != at) choose(index, tz.zones.zones[kept[now]].name);
            y += row + t.padding;
        }
    }

    var line_buf: [64]u8 = undefined;
    ctx.labelDim(.{ .x = pane.x, .y = y, .w = pane.w, .h = 16 }, describe(&line_buf, here));
    return y + 18 + t.padding;
}

fn drawManual(pane: eui.Rect, from: i32) i32 {
    const t = theme.current();
    var y = from;
    var set = ctx.fieldRow(.{ .x = pane.x, .y = y, .w = pane.w, .h = t.control_height }, "Date", &date_line);
    y += t.control_height + t.gap;
    if (ctx.fieldRow(.{ .x = pane.x, .y = y, .w = pane.w, .h = t.control_height }, "Time", &clock_line)) set = true;
    y += t.control_height + t.gap;
    const button_w = t.control_height * 3;
    if (ctx.buttonAs(.{ .x = pane.right() - button_w, .y = y, .w = button_w, .h = t.control_height }, "Set", .strong)) set = true;
    if (set) setClock();
    y += t.control_height + t.padding;
    if (note.len > 0) {
        ctx.labelDim(.{ .x = pane.x, .y = y, .w = pane.w, .h = 16 }, note);
        y += 18;
    }
    return y;
}

fn chooseSource(wanted: Source) void {
    proto.settings.set("time.ntp", if (wanted == .network) "true" else "false") catch |why| {
        app.refused(.source, why);
        ctx.damage();
        return;
    };
    source = wanted;
    note = "";
    if (wanted == .manual) fillNow();
    ctx.damage();
}

/// The fields at the current local date and time.
fn fillNow() void {
    const reading = ulib.time.wall(ulib.time.now());
    var buf: [16]u8 = undefined;
    date_line.set(ulib.time.dateOf(&buf, reading));
    clock_line.set(ulib.time.clockOf(&buf, reading));
}

fn setClock() void {
    const local = lib.civil.parse(date_line.slice(), clock_line.slice()) orelse {
        note = "Invalid date or time.";
        ctx.damage();
        return;
    };
    note = if (proto.clock.set(ulib.time.fromWall(local) * 1_000_000)) |_| "" else |why| switch (why) {
        error.NoService => "Time service unavailable.",
        error.Automatic => "Automatic time is on.",
        error.Refused, error.Manual, error.Unanswered => "Rejected.",
    };
    ctx.damage();
}

fn load() tz.Place {
    const read = ulib.zone.refresh();
    place = read;
    country = choosing.countryOf(read.name);
    source = if (proto.settings.load("time").ntp) .network else .manual;
    if (source == .manual) fillNow();
    return read;
}

/// Store a zone, and show it chosen only once the store took it.
fn choose(chosen_country: ?usize, name: []const u8) void {
    proto.settings.set("time.zone", name) catch |why| {
        app.refused(.zone, why);
        ctx.damage();
        return;
    };
    place = ulib.zone.refresh();
    country = chosen_country;
    ctx.damage();
}

/// `Europe/Brussels, CET (UTC+01:00)`.
fn describe(buf: []u8, here: tz.Place) []const u8 {
    var line = str.Builder{ .buf = buf };
    tz.writePlace(&line, here, ulib.time.now());
    return line.done();
}
