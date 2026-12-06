//! The Time pane: the zone the machine's clock is shown in, chosen as a
//! country and, where the country has more than one, a zone in it.
//!
//! The same setting `cfg set time.zone` writes; the choice applies at once,
//! as the keyboard layout does. What may be chosen and how a zone is named
//! is `lib.tz.choosing`'s, shared with the first boot.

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

pub fn draw(pane: eui.Rect) i32 {
    const t = theme.current();
    const row = t.control_height;
    const here = place orelse load();
    var y = pane.y;
    const full = eui.Rect{ .x = pane.x, .y = y, .w = pane.w, .h = row };

    y = app.group(&y, full, "Country");
    const width = @min(pane.w, eui.dropdown.widthFor(&country_labels));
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
            const area = eui.Rect{ .x = pane.x, .y = y, .w = @min(pane.w, eui.dropdown.widthFor(zone_labels[0..kept.len])), .h = row };
            const now = eui.dropdown.run(ctx, area, zone_labels[0..kept.len], at);
            if (now != at) choose(index, tz.zones.zones[kept[now]].name);
            y += row + t.padding;
        }
    }

    var line_buf: [64]u8 = undefined;
    ctx.labelDim(.{ .x = pane.x, .y = y, .w = pane.w, .h = 16 }, describe(&line_buf, here));
    y += 18;
    ctx.labelDim(
        .{ .x = pane.x, .y = y, .w = pane.w, .h = 16 },
        "Applies at once, everywhere a time is shown.",
    );
    return y + t.control_height;
}

fn load() tz.Place {
    const read = ulib.zone.refresh();
    place = read;
    country = choosing.countryOf(read.name);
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

/// `Europe/Brussels, now CET (UTC+01:00)`.
fn describe(buf: []u8, here: tz.Place) []const u8 {
    const shift = here.rule.at(ulib.time.now());
    var line = str.Builder{ .buf = buf };
    line.text(here.name);
    line.text(", now ");
    line.text(shift.name);
    line.text(" (");
    tz.writeOffset(&line, shift.east);
    line.text(")");
    return line.done();
}
