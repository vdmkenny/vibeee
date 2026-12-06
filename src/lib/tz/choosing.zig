//! Choosing a zone as a person does: a country, then one of its zones where
//! it has more than one.
//!
//! A zone may be kept for several countries (`Europe/Brussels` for Belgium,
//! Luxembourg and the Netherlands), so a country is found from a zone by the
//! first one the table lists for it.
//!
//! Pure and host-tested; Settings and the first boot both draw from it.

const std = @import("std");
const zones = @import("zones.zig");

/// The most zones one country has.
pub const ZONES_MAX = zones.ZONES_PER_COUNTRY_MAX;

/// The country a zone is offered under, as an index into `zones.countries`,
/// or null for a name with no country, as `UTC` has none.
pub fn countryOf(name: []const u8) ?usize {
    for (zones.zones) |zone| {
        if (!std.mem.eql(u8, zone.name, name)) continue;
        const first = zone.countries[0 .. std.mem.findScalar(u8, zone.countries, ',') orelse zone.countries.len];
        for (zones.countries, 0..) |country, index| {
            if (std.mem.eql(u8, country.code, first)) return index;
        }
    }
    return null;
}

/// The zones kept for a country, as indices into `zones.zones`, in the
/// table's order, which puts the most populous first.
pub fn zonesIn(country: usize, into: *[ZONES_MAX]u16) []const u16 {
    var count: usize = 0;
    for (zones.zones, 0..) |zone, index| {
        if (!lists(zone.countries, zones.countries[country].code)) continue;
        into[count] = @intCast(index);
        count += 1;
    }
    return into[0..count];
}

/// How a zone is told apart from the others of its country: the table's
/// note on it where it has one, and otherwise its city, with spaces.
pub fn label(into: []u8, zone: zones.Zone) []const u8 {
    if (zone.comment.len > 0) return zone.comment;
    const city = zone.name[(std.mem.findScalarLast(u8, zone.name, '/') orelse return zone.name) + 1 ..];
    const length = @min(city.len, into.len);
    for (city[0..length], into[0..length]) |c, *o| o.* = if (c == '_') ' ' else c;
    return into[0..length];
}

fn lists(codes: []const u8, code: []const u8) bool {
    var each = std.mem.splitScalar(u8, codes, ',');
    while (each.next()) |one| {
        if (std.mem.eql(u8, one, code)) return true;
    }
    return false;
}

const testing = std.testing;

fn countryNamed(name: []const u8) usize {
    for (zones.countries, 0..) |country, index| {
        if (std.mem.eql(u8, country.name, name)) return index;
    }
    unreachable;
}

test "a zone is offered under the first country it is kept for" {
    try testing.expectEqualStrings("Belgium", zones.countries[countryOf("Europe/Brussels").?].name);
    try testing.expect(countryOf("UTC") == null);
    try testing.expect(countryOf("Nowhere/Atlantis") == null);
}

test "a country's zones are every zone kept for it, the shared ones too" {
    var room: [ZONES_MAX]u16 = undefined;
    const luxembourg = zonesIn(countryNamed("Luxembourg"), &room);
    try testing.expectEqual(@as(usize, 1), luxembourg.len);
    try testing.expectEqualStrings("Europe/Brussels", zones.zones[luxembourg[0]].name);

    const states = zonesIn(countryNamed("United States"), &room);
    try testing.expect(states.len > 20);
    try testing.expectEqualStrings("America/New_York", zones.zones[states[0]].name);
}

test "a zone is labelled by the table's note, or by its city" {
    var room: [32]u8 = undefined;
    var found: [ZONES_MAX]u16 = undefined;
    const new_york = zones.zones[zonesIn(countryNamed("United States"), &found)[0]];
    try testing.expectEqualStrings("Eastern (most areas)", label(&room, new_york));
    try testing.expectEqualStrings("Buenos Aires", label(&room, .{ .name = "America/Argentina/Buenos_Aires", .rule = "", .countries = "AR", .comment = "" }));
}

test "every country listed has a zone to choose" {
    var room: [ZONES_MAX]u16 = undefined;
    for (0..zones.countries.len) |country| try testing.expect(zonesIn(country, &room).len > 0);
}
