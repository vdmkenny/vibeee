//! 802.11 management: the frames a station exchanges to find, authenticate
//! with and join an access point, and the account of a network a scan keeps.
//!
//! Pure and host-tested. The state machine that decides when each of these
//! is sent runs in the driver, over a radio; what is here is only the bytes,
//! so a test builds a frame, reads it back, and checks the two agree. The
//! addresses are the header's, which `ieee80211` already writes and parses;
//! this file is the body after it, and the elements after that.
//!
//! The frames are the standard's, and small: a station that only ever joins
//! one infrastructure network with a pre-shared key needs open-system
//! authentication, an association request that offers its rates and its
//! security element, and the deauthentication that ends it. The rest of the
//! management repertoire, a station never sends.

const std = @import("std");
const ieee80211 = @import("ieee80211.zig");
const wifi = @import("wifi.zig");
const mac = @import("mac.zig");

const Header = ieee80211.Header;
const FrameControl = ieee80211.FrameControl;
const Capability = ieee80211.Beacon.Capability;

// ---------------------------------------------------------------------------
// The words the standard fixes: how a station proves itself, and why a
// request or an association ended
// ---------------------------------------------------------------------------

/// How a station proves itself. Only open system is used here: on a WPA2
/// network the real proof is the four-way handshake above, and the
/// authentication frame is a formality that says "open" and succeeds.
pub const AuthAlgorithm = enum(u16) {
    open_system = 0,
    shared_key = 1,
    /// The authentication of WPA3, which this station reads the name of but
    /// does not speak.
    sae = 3,
    _,
};

/// Why an authentication or association request succeeded or failed. Only
/// the outcomes this station tells apart are named; any other is a failure
/// it reports by its number.
pub const Status = enum(u16) {
    success = 0,
    unspecified = 1,
    capability_mismatch = 10,
    denied_association = 12,
    denied_auth_algorithm = 13,
    denied_auth_sequence = 14,
    challenge_failure = 15,
    timeout = 16,
    denied_rates = 18,
    _,

    pub fn ok(self: Status) bool {
        return self == .success;
    }
};

/// Why an association ended, in a deauthentication or disassociation frame:
/// the reason a scan-and-join retries, asks for the passphrase again, or
/// gives up.
pub const Reason = enum(u16) {
    unspecified = 1,
    prior_authentication_invalid = 2,
    leaving = 3,
    inactivity = 4,
    overload = 5,
    class2_from_unauthenticated = 6,
    class3_from_unassociated = 7,
    disassociation_leaving = 8,
    association_without_authentication = 9,
    invalid_information_element = 13,
    michael_failure = 14,
    four_way_handshake_timeout = 15,
    group_key_handshake_timeout = 16,
    information_element_mismatch = 17,
    invalid_pairwise_cipher = 19,
    invalid_akmp = 20,
    /// The four-way handshake found the wrong key: how a mistyped
    /// passphrase reaches the person who typed it.
    ieee8021x_auth_failed = 23,
    _,
};

// ---------------------------------------------------------------------------
// The rates a b/g station offers, in the two elements that carry them
// ---------------------------------------------------------------------------

comptime {
    if (wifi.b_rates.len != 4 or wifi.g_rates.len != 8) {
        @compileError("the supported-rates split assumes four b rates and eight g rates");
    }
}

/// The mark on a rate the network requires rather than merely allows.
const RATE_BASIC: u8 = 0x80;

/// The supported-rates and extended-rates elements a b/g station offers:
/// the four 802.11b rates marked basic, then the eight OFDM rates, split
/// because the first element holds at most eight rates and the rest go in
/// the second.
pub fn writeRates(into: []u8) ?usize {
    var supported: [8]u8 = undefined;
    for (wifi.b_rates, 0..) |rate, i| supported[i] = @backingInt(rate) | RATE_BASIC;
    for (wifi.g_rates[0..4], 0..) |rate, i| supported[4 + i] = @backingInt(rate);

    var extended: [wifi.g_rates.len - 4]u8 = undefined;
    for (wifi.g_rates[4..], 0..) |rate, i| extended[i] = @backingInt(rate);

    var at: usize = 0;
    at += ieee80211.writeElement(into[at..], .supported_rates, &supported) orelse return null;
    at += ieee80211.writeElement(into[at..], .extended_rates, &extended) orelse return null;
    return at;
}

// ---------------------------------------------------------------------------
// The frames, each built onto a header the caller has addressed
// ---------------------------------------------------------------------------

/// Set the frame's kind and clear the distribution-system bits, which a
/// management frame does not use, leaving the addresses the caller gave.
fn managementHeader(header: Header, subtype: ieee80211.ManagementSubtype) Header {
    var head = header;
    head.control = FrameControl.management(subtype);
    return head;
}

/// The authentication frame: open system, sequence one for the request and
/// two for the answer, and a status the answer carries.
pub const Auth = struct {
    pub const FIXED = 6;

    algorithm: AuthAlgorithm = .open_system,
    sequence: u16 = 1,
    status: Status = .success,

    pub fn write(header: Header, self: Auth, into: []u8) ?usize {
        const head = managementHeader(header, .authentication);
        const wrote = head.write(into) orelse return null;
        if (into.len < wrote + FIXED) return null;
        std.mem.writeInt(u16, into[wrote..][0..2], @backingInt(self.algorithm), .little);
        std.mem.writeInt(u16, into[wrote + 2 ..][0..2], self.sequence, .little);
        std.mem.writeInt(u16, into[wrote + 4 ..][0..2], @backingInt(self.status), .little);
        return wrote + FIXED;
    }

    pub fn parse(frame: []const u8) ?Auth {
        const head = Header.parse(frame) orelse return null;
        if (head.control.kind != .management or head.control.managementSubtype() != .authentication) return null;
        const body = frame[head.len..];
        if (body.len < FIXED) return null;
        return .{
            .algorithm = @fromBackingInt(@intCast(std.mem.readInt(u16, body[0..2], .little))),
            .sequence = std.mem.readInt(u16, body[2..4], .little),
            .status = @fromBackingInt(@intCast(std.mem.readInt(u16, body[4..6], .little))),
        };
    }
};

/// The association request: what the station can do, how often it will wake
/// to listen, the network's name, the rates it offers, and, for a protected
/// network, the security element the four-way handshake is bound to.
pub const AssocRequest = struct {
    pub const FIXED = 4;

    capability: Capability = .{ .ess = true },
    listen_interval: u16 = 1,

    /// Write the request. `rsn` is the security element's payload, or empty
    /// for an open network.
    pub fn write(header: Header, self: AssocRequest, ssid: wifi.Ssid, rsn: []const u8, into: []u8) ?usize {
        const head = managementHeader(header, .association_request);
        var at = head.write(into) orelse return null;
        if (into.len < at + FIXED) return null;
        // A request that offers a security element is a request to protect
        // the association, and the capability word says the same thing.
        // An access point that reads the two and finds them disagreeing is
        // within its rights to refuse.
        var capability = self.capability;
        if (rsn.len > 0) capability.privacy = true;
        std.mem.writeInt(u16, into[at..][0..2], @bitCast(capability), .little);
        std.mem.writeInt(u16, into[at + 2 ..][0..2], self.listen_interval, .little);
        at += FIXED;

        at += ieee80211.writeElement(into[at..], .ssid, ssid.slice()) orelse return null;
        at += writeRates(into[at..]) orelse return null;
        if (rsn.len > 0) at += ieee80211.writeElement(into[at..], .rsn, rsn) orelse return null;
        return at;
    }

    pub const Parsed = struct {
        capability: Capability,
        listen_interval: u16,
        elements: []const u8,
    };

    pub fn parse(frame: []const u8) ?Parsed {
        const head = Header.parse(frame) orelse return null;
        if (head.control.kind != .management or head.control.managementSubtype() != .association_request) return null;
        const body = frame[head.len..];
        if (body.len < FIXED) return null;
        return .{
            .capability = @bitCast(std.mem.readInt(u16, body[0..2], .little)),
            .listen_interval = std.mem.readInt(u16, body[2..4], .little),
            .elements = body[FIXED..],
        };
    }
};

/// The association response: whether the join was granted, and the
/// association identifier the access point assigns when it is.
pub const AssocResponse = struct {
    pub const FIXED = 6;
    /// The two high bits an access point sets in the identifier on the wire,
    /// above the fourteen that are the number itself.
    const AID_FIXED: u16 = 0xC000;

    capability: Capability = .{ .ess = true },
    status: Status = .success,
    /// The association identifier, the fourteen-bit number itself.
    aid: u16 = 0,

    pub fn write(header: Header, self: AssocResponse, into: []u8) ?usize {
        const head = managementHeader(header, .association_response);
        var at = head.write(into) orelse return null;
        if (into.len < at + FIXED) return null;
        std.mem.writeInt(u16, into[at..][0..2], @bitCast(self.capability), .little);
        std.mem.writeInt(u16, into[at + 2 ..][0..2], @backingInt(self.status), .little);
        std.mem.writeInt(u16, into[at + 4 ..][0..2], self.aid | AID_FIXED, .little);
        at += FIXED;
        // A granted station is offered the rates the cell runs at.
        at += writeRates(into[at..]) orelse return null;
        return at;
    }

    pub fn parse(frame: []const u8) ?AssocResponse {
        const head = Header.parse(frame) orelse return null;
        if (head.control.kind != .management or head.control.managementSubtype() != .association_response) return null;
        const body = frame[head.len..];
        if (body.len < FIXED) return null;
        return .{
            .capability = @bitCast(std.mem.readInt(u16, body[0..2], .little)),
            .status = @fromBackingInt(@intCast(std.mem.readInt(u16, body[2..4], .little))),
            .aid = std.mem.readInt(u16, body[4..6], .little) & ~AID_FIXED,
        };
    }
};

/// The probe request a scan sends to make hidden and quiet networks answer:
/// a name, or none for every network at once, and the rates the asker has.
pub const ProbeRequest = struct {
    pub fn write(header: Header, ssid: wifi.Ssid, into: []u8) ?usize {
        const head = managementHeader(header, .probe_request);
        var at = head.write(into) orelse return null;
        at += ieee80211.writeElement(into[at..], .ssid, ssid.slice()) orelse return null;
        at += writeRates(into[at..]) orelse return null;
        return at;
    }
};

/// A deauthentication or disassociation frame: the end of an association,
/// and why. One shape for both, because they differ only in their subtype
/// and in that deauthentication also undoes the authentication beneath.
pub const Farewell = struct {
    pub const FIXED = 2;

    subtype: ieee80211.ManagementSubtype,
    reason: Reason,

    pub fn deauthentication(reason: Reason) Farewell {
        return .{ .subtype = .deauthentication, .reason = reason };
    }

    pub fn disassociation(reason: Reason) Farewell {
        return .{ .subtype = .disassociation, .reason = reason };
    }

    pub fn write(header: Header, self: Farewell, into: []u8) ?usize {
        const head = managementHeader(header, self.subtype);
        const wrote = head.write(into) orelse return null;
        if (into.len < wrote + FIXED) return null;
        std.mem.writeInt(u16, into[wrote..][0..2], @backingInt(self.reason), .little);
        return wrote + FIXED;
    }

    pub fn parse(frame: []const u8) ?Farewell {
        const head = Header.parse(frame) orelse return null;
        if (head.control.kind != .management) return null;
        const subtype = head.control.managementSubtype();
        if (subtype != .deauthentication and subtype != .disassociation) return null;
        const body = frame[head.len..];
        if (body.len < FIXED) return null;
        return .{
            .subtype = subtype,
            .reason = @fromBackingInt(@intCast(std.mem.readInt(u16, body[0..2], .little))),
        };
    }

    /// Whether one of these is addressed to this station by name.
    ///
    /// A farewell is unauthenticated here: this station offers no
    /// protection of management frames, so what says the access point
    /// sent it is the address in it, and an address is a claim anybody in
    /// earshot can make. All that is left to go on is that a frame meant
    /// for this station names it. One addressed to the room is a single
    /// frame anybody can send to end every association on the channel,
    /// and there is nothing in it to tell apart from the real one.
    pub fn toUs(frame: []const u8, station: mac.Address) bool {
        const head = Header.parse(frame) orelse return false;
        return mac.eql(head.addr1, station) and !mac.isGroup(head.addr1);
    }
};

// ---------------------------------------------------------------------------
// What a scan makes of a beacon: the account a chooser shows and a join uses
// ---------------------------------------------------------------------------

/// One network as a scan found it: enough to show it in a list, to decide
/// whether it can be joined, and to join it. Everything here is read from a
/// beacon or a probe response, save the signal, which the radio measures.
pub const Bss = struct {
    bssid: mac.Address,
    ssid: wifi.Ssid,
    /// The channel it announced, or zero when the beacon named none.
    channel: u8 = 0,
    security: wifi.Security,
    capability: Capability,
    signal: wifi.Signal = .{},
    /// What the cell says it can speak. A frame sent faster than this
    /// goes to a station that cannot hear it.
    rates: wifi.Rates = .{},

    /// Read a beacon or probe response. The signal is the radio's, passed
    /// in because the frame does not carry it.
    /// Which of two networks to offer first: the stronger one.
    ///
    /// Equal signals keep the order they were heard in, which a stable sort
    /// preserves, so a list does not shuffle while two cells trade a
    /// decibel. Held here rather than at each of the three places that show
    /// a list, so all three offer the same network first.
    pub fn strongerFirst(_: void, a: Bss, b: Bss) bool {
        return a.signal.dbm > b.signal.dbm;
    }

    /// Read a beacon or probe response.
    ///
    /// `keep_rsn`, where one is given, takes the security element exactly
    /// as it was advertised, which is what the key exchange's third
    /// message is compared against. It is asked for rather than kept in
    /// every heard network, because only the one being joined is ever
    /// compared and a scan holds dozens.
    pub fn fromBeacon(frame: []const u8, signal: wifi.Signal, keep_rsn: ?*ieee80211.Rsn.Transcript) ?Bss {
        const head = Header.parse(frame) orelse return null;
        if (head.control.kind != .management) return null;
        const subtype = head.control.managementSubtype();
        if (subtype != .beacon and subtype != .probe_response) return null;

        const beacon = ieee80211.Beacon.parse(frame[head.len..]) orelse return null;
        const name = ieee80211.element(beacon.elements, .ssid) orelse &.{};
        const ssid = wifi.Ssid.of(name) orelse return null;
        // What the network says about its own protection, kept exactly as
        // it said it, for the key exchange to be held to later.
        //
        // The walk ends at an element that does not fit rather than
        // throwing the beacon away. A beacon is written by somebody else
        // and carries whatever that access point puts in it; a station
        // that refused the whole frame for a tail it does not understand
        // would not see the network at all, which is a worse answer than
        // not reading one element of it. What is read is read exactly, and
        // what is not read is not acted on.
        var rsn = ieee80211.Rsn.Transcript{};
        var seen_rsn = false;
        var it = ieee80211.elements(beacon.elements);
        while (it.next()) |found| {
            if (found.id != .rsn) continue;
            // Twice is a beacon that says two different things about its
            // own protection, and neither of them can be relied on.
            if (seen_rsn or found.payload.len == 0) return null;
            seen_rsn = true;
            rsn = ieee80211.Rsn.Transcript.of(found.payload) orelse return null;
        }

        if (keep_rsn) |into| into.* = rsn;

        var channel: u8 = 0;
        if (ieee80211.element(beacon.elements, .ds_parameter)) |ds| {
            if (ds.len >= 1) channel = ds[0];
        }

        return .{
            .bssid = head.bssid(),
            .ssid = ssid,
            .channel = channel,
            .security = securityOf(beacon.capability, beacon.elements),
            .capability = beacon.capability,
            .signal = signal,
            .rates = ratesOf(beacon.elements),
        };
    }
};

/// What protection a network advertises, named so a scan can show it whether
/// or not this system will join it. The robust-security element decides
/// between the WPA generations; the privacy bit alone, without one, is the
/// old wired-equivalent cipher.
/// What a cell says it can speak, from the two elements that carry it.
/// Whether a rate is one every station must support is marked in the top
/// bit and does not change what the rate is.
fn ratesOf(elements: []const u8) wifi.Rates {
    var rates = wifi.Rates{};
    inline for (.{ .supported_rates, .extended_rates }) |which| {
        if (ieee80211.element(elements, which)) |listed| {
            for (listed) |byte| {
                if (wifi.Legacy.ofElement(byte)) |rate| rates.add(rate);
            }
        }
    }
    return rates;
}

fn securityOf(capability: Capability, elements: []const u8) wifi.Security {
    if (ieee80211.element(elements, .rsn)) |payload| {
        const rsn = ieee80211.Rsn.parse(payload) orelse return .unsupported;
        // Everything this station needs, in the order that decides what
        // to call the network: a pre-shared key it can hold, the cipher
        // it speaks for its own frames and for the room's, and no demand
        // for protection of management frames, which it does not offer.
        //
        // A network offering both a pre-shared key and the newer key
        // agreement is one of the transition networks that are now
        // ordinary, and it is joined by the half this station speaks.
        const usable = rsn.psk and rsn.pairwise_ccmp and
            rsn.group == .ccmp and !rsn.protected_management;
        if (usable) return .wpa2_psk;
        if (rsn.sae) return .wpa3_sae;
        return .unsupported;
    }
    // A first-generation WPA network carries its parameters in a vendor
    // element instead; this system names it but does not join one. Every
    // vendor element is looked at: WMM and WPS are vendor elements too, and
    // access points commonly put them first.
    var each = ieee80211.elements(elements);
    while (each.next()) |found| {
        const WPA1 = [_]u8{ 0x00, 0x50, 0xF2, 0x01 };
        if (found.id == .vendor and std.mem.startsWith(u8, found.payload, &WPA1)) return .wpa;
    }
    if (capability.privacy) return .wep;
    return .open;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const AP = mac.Address{ 0x00, 0x11, 0x22, 0x33, 0x44, 0x55 };
const US = mac.Address{ 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B };

/// A management header addressed from this station to its access point, the
/// three-address form every frame here uses.
fn toAp() Header {
    return .{ .addr1 = AP, .addr2 = US, .addr3 = AP };
}

test "an open-system authentication is asked and answered" {
    var frame: [64]u8 = @splat(0);
    const len = Auth.write(toAp(), .{ .sequence = 1 }, &frame).?;

    const seen = Auth.parse(frame[0..len]).?;
    try testing.expectEqual(AuthAlgorithm.open_system, seen.algorithm);
    try testing.expectEqual(@as(u16, 1), seen.sequence);
    try testing.expect(seen.status.ok());

    // The access point's answer: sequence two, and a status.
    const answer = Auth.write(.{ .addr1 = US, .addr2 = AP, .addr3 = AP }, .{ .sequence = 2, .status = .denied_rates }, &frame).?;
    const back = Auth.parse(frame[0..answer]).?;
    try testing.expectEqual(@as(u16, 2), back.sequence);
    try testing.expect(!back.status.ok());
    try testing.expectEqual(Status.denied_rates, back.status);
}

test "an association request carries the name, the rates and the security element" {
    const ssid = wifi.Ssid.of("home network").?;
    const rsn = ieee80211.Rsn.psk_ccmp;

    var frame: [128]u8 = @splat(0);
    const len = AssocRequest.write(toAp(), .{}, ssid, &rsn, &frame).?;

    const parsed = AssocRequest.parse(frame[0..len]).?;
    try testing.expect(parsed.capability.ess);
    try testing.expectEqual(@as(u16, 1), parsed.listen_interval);

    // The name is there, the rates parse, and the security element is the
    // one offered.
    const carried_name = ieee80211.element(parsed.elements, .ssid).?;
    try testing.expectEqualStrings("home network", carried_name);
    const carried_rates = ieee80211.element(parsed.elements, .supported_rates).?;
    try testing.expectEqual(@as(usize, 8), carried_rates.len);
    // The 1 Mbit rate is basic, marked with the high bit.
    try testing.expectEqual(@as(u8, @backingInt(wifi.Legacy.m1) | RATE_BASIC), carried_rates[0]);
    const carried_rsn = ieee80211.element(parsed.elements, .rsn).?;
    try testing.expect(ieee80211.Rsn.parse(carried_rsn).?.psk);
}

test "an association response grants an identifier, its two high bits stripped" {
    var frame: [64]u8 = @splat(0);
    const len = AssocResponse.write(.{ .addr1 = US, .addr2 = AP, .addr3 = AP }, .{ .status = .success, .aid = 7 }, &frame).?;

    const seen = AssocResponse.parse(frame[0..len]).?;
    try testing.expect(seen.status.ok());
    // The number comes back as itself, without the bits the wire sets above it.
    try testing.expectEqual(@as(u16, 7), seen.aid);

    // A refusal carries no useful identifier, and says why.
    const denied = AssocResponse.write(.{ .addr1 = US, .addr2 = AP, .addr3 = AP }, .{ .status = .denied_rates, .aid = 0 }, &frame).?;
    try testing.expectEqual(Status.denied_rates, AssocResponse.parse(frame[0..denied]).?.status);
}

test "a probe request asks for one network or for all of them" {
    var frame: [64]u8 = @splat(0);

    // A wildcard probe: an empty name, which every access point answers.
    const wild = ProbeRequest.write(toAp(), wifi.Ssid{}, &frame).?;
    const wild_head = Header.parse(frame[0..wild]).?;
    try testing.expectEqual(ieee80211.ManagementSubtype.probe_request, wild_head.control.managementSubtype());
    try testing.expectEqual(@as(usize, 0), ieee80211.element(frame[wild_head.len..wild], .ssid).?.len);

    // A directed probe names the network it is looking for.
    const named = ProbeRequest.write(toAp(), wifi.Ssid.of("cinaed").?, &frame).?;
    const named_head = Header.parse(frame[0..named]).?;
    try testing.expectEqualStrings("cinaed", ieee80211.element(frame[named_head.len..named], .ssid).?);
}

test "a farewell says which kind it is and why" {
    var frame: [64]u8 = @splat(0);
    const len = Farewell.write(toAp(), Farewell.deauthentication(.leaving), &frame).?;

    const seen = Farewell.parse(frame[0..len]).?;
    try testing.expectEqual(ieee80211.ManagementSubtype.deauthentication, seen.subtype);
    try testing.expectEqual(Reason.leaving, seen.reason);

    // A wrong key ends the association with the reason that names it, which a
    // disassociation carries just as well.
    const bad_key = Farewell.write(toAp(), Farewell.disassociation(.ieee8021x_auth_failed), &frame).?;
    const parsed = Farewell.parse(frame[0..bad_key]).?;
    try testing.expectEqual(ieee80211.ManagementSubtype.disassociation, parsed.subtype);
    try testing.expectEqual(Reason.ieee8021x_auth_failed, parsed.reason);
}

/// Assemble a beacon frame for the scan tests: a header from the cell, then
/// the fixed fields and the elements a real beacon carries.
fn beaconFrame(into: []u8, capability: Capability, elements: []const u8) usize {
    var head = Header{ .control = FrameControl.management(.beacon), .addr1 = mac.broadcast, .addr2 = AP, .addr3 = AP };
    const wrote = head.write(into).?;
    std.mem.writeInt(u64, into[wrote..][0..8], 0x0102_0304_0506_0708, .little);
    std.mem.writeInt(u16, into[wrote + 8 ..][0..2], 100, .little);
    std.mem.writeInt(u16, into[wrote + 10 ..][0..2], @bitCast(capability), .little);
    @memcpy(into[wrote + 12 ..][0..elements.len], elements);
    return wrote + 12 + elements.len;
}

test "networks are offered strongest first, and equal ones keep the order they were heard in" {
    const of = struct {
        fn make(name: []const u8, dbm: i8) Bss {
            return .{
                .bssid = @splat(0),
                .ssid = wifi.Ssid.of(name).?,
                .security = .open,
                .capability = .{},
                .signal = .{ .dbm = dbm },
            };
        }
    };

    var list = [_]Bss{
        of.make("far", -84),
        of.make("near", -42),
        of.make("tied-first", -60),
        of.make("middling", -58),
        of.make("tied-second", -60),
    };
    std.sort.insertion(Bss, &list, {}, Bss.strongerFirst);

    try testing.expectEqualStrings("near", list[0].ssid.slice());
    try testing.expectEqualStrings("middling", list[1].ssid.slice());
    try testing.expectEqualStrings("far", list[4].ssid.slice());

    // The two at sixty keep the order they arrived in, so a list does not
    // reorder itself under the pointer while nothing has really changed.
    try testing.expectEqualStrings("tied-first", list[2].ssid.slice());
    try testing.expectEqualStrings("tied-second", list[3].ssid.slice());
}

test "a scan reads a protected network's name, channel, cell and security" {
    var elements: [64]u8 = @splat(0);
    var at: usize = 0;
    at += ieee80211.writeElement(elements[at..], .ssid, "cinaed's network").?;
    at += ieee80211.writeElement(elements[at..], .ds_parameter, &.{6}).?;
    at += ieee80211.writeElement(elements[at..], .rsn, &ieee80211.Rsn.psk_ccmp).?;
    // Two of the four b rates, marked as ones every station must speak,
    // and two OFDM rates in the element that holds the overflow.
    at += ieee80211.writeElement(elements[at..], .supported_rates, &.{ 0x82, 0x84 }).?;
    at += ieee80211.writeElement(elements[at..], .extended_rates, &.{ 0x0C, 0x18 }).?;

    var frame: [128]u8 = @splat(0);
    const len = beaconFrame(&frame, .{ .ess = true, .privacy = true }, elements[0..at]);

    const bss = Bss.fromBeacon(frame[0..len], .{ .dbm = -60 }, null).?;
    try testing.expectEqualStrings("cinaed's network", bss.ssid.slice());
    try testing.expectEqual(@as(u8, 6), bss.channel);
    try testing.expectEqualSlices(u8, &AP, &bss.bssid);
    try testing.expectEqual(wifi.Security.wpa2_psk, bss.security);
    try testing.expect(bss.security.joinable());
    try testing.expectEqual(@as(i8, -60), bss.signal.dbm);

    // Both elements read, the basic-rate mark stripped, and the slowest
    // of them the one a frame falls back to.
    try testing.expectEqual(@as(usize, 4), bss.rates.slice().len);
    try testing.expect(bss.rates.has(.m1));
    try testing.expect(bss.rates.has(.m2));
    try testing.expect(bss.rates.has(.m6));
    try testing.expect(bss.rates.has(.m12));
    try testing.expect(!bss.rates.has(.m54));
    try testing.expectEqual(wifi.Legacy.m1, bss.rates.slowest().?);
}

test "a scan names every protection, and joins only the two it can" {
    var frame: [128]u8 = @splat(0);

    // An open network: no privacy bit, no security element.
    var open_els: [16]u8 = @splat(0);
    const open_len = beaconFrame(&frame, .{ .ess = true }, open_els[0..ieee80211.writeElement(&open_els, .ssid, "cafe").?]);
    try testing.expectEqual(wifi.Security.open, Bss.fromBeacon(frame[0..open_len], .{}, null).?.security);

    // Privacy set but no robust-security element: the old cipher, named and
    // refused.
    var wep_els: [16]u8 = @splat(0);
    const wep_len = beaconFrame(&frame, .{ .ess = true, .privacy = true }, wep_els[0..ieee80211.writeElement(&wep_els, .ssid, "old").?]);
    const wep = Bss.fromBeacon(frame[0..wep_len], .{}, null).?;
    try testing.expectEqual(wifi.Security.wep, wep.security);
    try testing.expect(!wep.security.joinable());

    // A first-generation WPA network behind a WMM element: named as WPA,
    // not as the old cipher its privacy bit would otherwise suggest.
    const wmm = [_]u8{ 0x00, 0x50, 0xF2, 0x02, 0x00, 0x01, 0x00 };
    const wpa1 = [_]u8{ 0x00, 0x50, 0xF2, 0x01, 0x01, 0x00 };
    var wpa_els: [48]u8 = @splat(0);
    var wpa_at: usize = 0;
    wpa_at += ieee80211.writeElement(wpa_els[wpa_at..], .ssid, "mid").?;
    wpa_at += ieee80211.writeElement(wpa_els[wpa_at..], .vendor, &wmm).?;
    wpa_at += ieee80211.writeElement(wpa_els[wpa_at..], .vendor, &wpa1).?;
    const wpa_len = beaconFrame(&frame, .{ .ess = true, .privacy = true }, wpa_els[0..wpa_at]);
    const wpa = Bss.fromBeacon(frame[0..wpa_len], .{}, null).?;
    try testing.expectEqual(wifi.Security.wpa, wpa.security);
    try testing.expect(!wpa.security.joinable());

    // A WPA3 network: read, named, and not joined.
    var sae_payload = ieee80211.Rsn.psk_ccmp;
    sae_payload[17] = @backingInt(ieee80211.Rsn.Akm.sae);
    var sae_els: [48]u8 = @splat(0);
    var sae_at: usize = 0;
    sae_at += ieee80211.writeElement(sae_els[sae_at..], .ssid, "new").?;
    sae_at += ieee80211.writeElement(sae_els[sae_at..], .rsn, &sae_payload).?;
    const sae_len = beaconFrame(&frame, .{ .ess = true, .privacy = true }, sae_els[0..sae_at]);
    const sae = Bss.fromBeacon(frame[0..sae_len], .{}, null).?;
    try testing.expectEqual(wifi.Security.wpa3_sae, sae.security);
    try testing.expect(!sae.security.joinable());
}

test "a beacon whose tail is torn is still a network that was heard" {
    var elements: [96]u8 = @splat(0);
    var at = ieee80211.writeElement(&elements, .ssid, "home").?;
    at += ieee80211.writeElement(elements[at..], .ds_parameter, &.{6}).?;
    at += ieee80211.writeElement(elements[at..], .rsn, &ieee80211.Rsn.psk_ccmp).?;

    // A beacon is written by somebody else. Past the elements this station
    // reads there is whatever that access point puts there, and the last of
    // it can be cut short by a length the radio reported or by the access
    // point itself. A station that threw the whole beacon away for it would
    // not see the network at all, which is worse than not understanding one
    // element of it.
    elements[at] = @backingInt(ieee80211.ElementId.vendor);
    elements[at + 1] = 40;
    at += 4;

    var frame: [160]u8 = @splat(0);
    const len = beaconFrame(&frame, .{ .ess = true, .privacy = true }, elements[0..at]);

    var advertised = ieee80211.Rsn.Transcript{};
    const bss = Bss.fromBeacon(frame[0..len], .{ .dbm = -50 }, &advertised) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("home", bss.ssid.slice());
    try testing.expectEqual(@as(u8, 6), bss.channel);
    try testing.expectEqual(wifi.Security.wpa2_psk, bss.security);
    // And what it did say about its protection is kept exactly.
    try testing.expectEqualSlices(u8, &ieee80211.Rsn.psk_ccmp, advertised.slice());
}

test "what a network said about its protection is kept, not pointed at" {
    var elements: [64]u8 = undefined;
    var at = ieee80211.writeElement(&elements, .ssid, "home").?;
    at += ieee80211.writeElement(elements[at..], .rsn, &ieee80211.Rsn.psk_ccmp).?;
    var frame: [128]u8 = undefined;
    const len = beaconFrame(&frame, .{ .ess = true, .privacy = true }, elements[0..at]);

    var advertised = ieee80211.Rsn.Transcript{};
    _ = Bss.fromBeacon(frame[0..len], .{}, &advertised).?;
    // The receive buffer it came out of is the radio's to fill again, so
    // what is compared later has to be a copy and not a view.
    @memset(&frame, 0xFF);
    try testing.expectEqualSlices(u8, &ieee80211.Rsn.psk_ccmp, advertised.slice());

    // A beacon saying two different things about its own protection is
    // one where neither can be relied on.
    at += ieee80211.writeElement(elements[at..], .rsn, &ieee80211.Rsn.psk_ccmp).?;
    const twice = beaconFrame(&frame, .{ .ess = true, .privacy = true }, elements[0..at]);
    try testing.expectEqual(@as(?Bss, null), Bss.fromBeacon(frame[0..twice], .{}, null));
}

// ---------------------------------------------------------------------------
// Fuzzing
//
// Run with `make fuzz`. Nothing authenticates a beacon, and its elements are
// a run of lengths the sender chose, so this is the most exposed parsing here.
//
// A frame of random bytes fails the version check in its first two bytes. The
// frame is built with a real one's shape and the search chooses what is wrong.
//
// Two properties. Total: for any bytes a parser answers or declines, never
// traps, never reads past the frame. Deterministic: a parser whose answer
// changes on the second call is reading memory outside the frame.

const fuzzing = @import("fuzzing.zig");
const Choices = fuzzing.Choices;

/// Room for a header, the fixed fields behind it, and a few elements.
const FRAME_BYTES = 320;

/// One information element, as a sender lays it out: an identity, a length,
/// and that many bytes. The length is the sender's claim and nothing else,
/// which is the whole difficulty.
fn writeTlv(into: []u8, at: usize, id: u8, claimed: u8, actual: usize) usize {
    if (at + 2 > into.len) return at;
    into[at] = id;
    into[at + 1] = claimed;
    const room = @min(actual, into.len - at - 2);
    return at + 2 + room;
}

/// The element identities this system actually reads. A run of elements
/// nothing looks at exercises the walk and nothing beyond it, so most are
/// drawn from here and the rest from anywhere.
const READ_IDS = [_]u8{ 0, 1, 3, 5, 7, 42, 45, 48, 50, 61, 221 };

/// A frame with a management header, fixed fields, and a run of elements.
///
/// Built as a sender would build one and then interfered with, rather than
/// assembled from arbitrary numbers: a frame that fails the version check in
/// its first two bytes reaches none of the walking underneath, and that is
/// what almost every arbitrary frame does.
fn plausibleFrame(from: Choices, buf: []u8) []u8 {
    @memset(buf, 0);

    // Management, version zero, which is what gets past the first check.
    // Mostly a beacon or a probe response, since those are the two that
    // reach the element walk at all.
    // One of the subtypes something here reads, mostly: a frame of a kind
    // nothing parses reaches no parser.
    const subtype: u16 = switch (from.one(enum {
        beacon,
        probe_response,
        association_request,
        association_response,
        disassociation,
        authentication,
        deauthentication,
        any,
    })) {
        .beacon => 8,
        .probe_response => 5,
        .association_request => 0,
        .association_response => 1,
        .disassociation => 10,
        .authentication => 11,
        .deauthentication => 12,
        .any => @intCast(from.below(16)),
    };
    std.mem.writeInt(u16, buf[0..2], subtype << 4, .little);
    for (buf[2..24]) |*b| b.* = from.int(u8);

    // The fixed fields a beacon carries before its elements. Occasionally
    // short, which is the case where the body ends before they do.
    var at: usize = 24 + (if (from.odds(8)) from.below(12) else 12);
    at = @min(at, buf.len);

    // A name first, most of the time, because a beacon without one is not a
    // network and is dropped before its other elements are looked at.
    if (!from.odds(4) and at + 2 < buf.len) {
        const name_len = 1 + from.below(32);
        const body_at = at + 2;
        at = writeTlv(buf, at, 0, @intCast(name_len), name_len);
        for (buf[body_at..@min(at, buf.len)]) |*b| b.* = 'a' + @as(u8, @intCast(from.below(26)));
    }

    // And a protection element behind it, as a protected network's beacon
    // carries. Written here as well as among the elements below, because the
    // transcript it produces is what a key exchange is later held to and is
    // worth reaching often.
    if (!from.odds(3) and at + 2 < buf.len) {
        const payload = 2 + from.below(24);
        const body_at = at + 2;
        at = writeTlv(buf, at, 48, @intCast(payload), payload);
        const wrote = @min(at, buf.len);
        for (buf[body_at..wrote]) |*b| b.* = from.int(u8);
        if (body_at + 2 <= wrote) std.mem.writeInt(u16, buf[body_at..][0..2], 1, .little);
    }

    for (0..from.upTo(8)) |_| {
        if (at + 2 >= buf.len) break;
        const id: u8 = if (from.odds(4))
            from.int(u8)
        else
            READ_IDS[from.below(READ_IDS.len)];
        // A length that is what follows it, and a length that is a lie:
        // longer than what is left, the largest there is, or nothing.
        // Mostly a length a name or a key description could really be,
        // since a payload longer than the field allows is refused before
        // anything is read out of it.
        const actual = if (from.odds(4)) from.below(48) else from.below(33);
        const claimed: u8 = switch (from.one(enum { honest, honest_again, longer, huge, zero })) {
            .honest, .honest_again => @intCast(actual),
            .longer => @intCast(@min(255, actual + 1 + from.below(64))),
            .huge => 255,
            .zero => 0,
        };
        const body_at = at + 2;
        at = writeTlv(buf, at, id, claimed, actual);
        // Something for a parser to find, rather than the zeros the buffer
        // started as: an all-zero payload is one shape out of many.
        for (buf[body_at..@min(at, buf.len)]) |*b| b.* = from.int(u8);

        // A protection element says its version first, and is refused
        // outright if that is not the one version there is. Written most of
        // the time, or the transcript behind it is never reached.
        if (id == 48 and !from.odds(4) and body_at + 2 <= @min(at, buf.len)) {
            std.mem.writeInt(u16, buf[body_at..][0..2], 1, .little);
        }
    }

    // Mostly whole. A frame is cut when the air cut it, which is worth
    // reaching and is not the common case.
    if (!from.odds(4)) return buf[0..at];
    return buf[0..switch (from.one(enum { cut, header_only, tiny })) {
        .cut => from.below(at + 1),
        .header_only => @min(24, at),
        .tiny => from.below(24),
    }];
}

/// Every parser over one frame, twice, saying the same thing both times.
fn parseOneFrame(from: Choices) anyerror!void {
    var buf: [FRAME_BYTES]u8 = undefined;
    const frame = plausibleFrame(from, &buf);

    // Each of these either answers or declines. Reaching the end of this
    // function at all is most of what is being asserted: a parser that
    // walked past the frame would have trapped on the way.
    const auth = Auth.parse(frame);
    const request = AssocRequest.parse(frame);
    const response = AssocResponse.parse(frame);
    const farewell = Farewell.parse(frame);

    var transcript = ieee80211.Rsn.Transcript{};
    const bss = Bss.fromBeacon(frame, .{}, &transcript);

    // Nothing a parser reports may be longer than the frame it came from.
    if (bss) |found| {
        try std.testing.expect(found.ssid.len <= frame.len);
        try std.testing.expect(transcript.len <= frame.len);
    }

    // And asking again gives the same answer. A parser whose answer moves is
    // reading memory the frame does not own.
    var again = ieee80211.Rsn.Transcript{};
    try std.testing.expectEqual(auth != null, Auth.parse(frame) != null);
    try std.testing.expectEqual(request != null, AssocRequest.parse(frame) != null);
    try std.testing.expectEqual(response != null, AssocResponse.parse(frame) != null);
    try std.testing.expectEqual(farewell != null, Farewell.parse(frame) != null);

    const bss_again = Bss.fromBeacon(frame, .{}, &again);
    try std.testing.expectEqual(bss == null, bss_again == null);
    if (bss) |found| {
        try std.testing.expectEqualSlices(u8, found.ssid.slice(), bss_again.?.ssid.slice());
        try std.testing.expectEqualSlices(u8, transcript.slice(), again.slice());
    }
}

test "fuzz: a frame off the air is parsed or declined, never trusted" {
    const Target = struct {
        fn one(_: void, smith: *std.testing.Smith) anyerror!void {
            return parseOneFrame(.{ .fuzzer = smith });
        }
    };
    try std.testing.fuzz({}, Target.one, .{});
}

test "a management frame built at random is parsed or declined, the same way twice" {
    try fuzzing.seeded(parseOneFrame, 0x802_11, 3000);
}
