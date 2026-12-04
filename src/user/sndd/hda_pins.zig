//! Which of a codec's pins are the speaker, the headphone jack and the
//! microphones, decided from what the machine's maker wrote into each pin.
//!
//! Every pin carries a Configuration Default word (HDA 1.0a 7.3.3.31) that
//! the board's firmware sets: what is wired to it and whether it is a jack
//! or fixed in the case. Linux's hda_auto_parser.c,
//! snd_hda_parse_pin_defcfg, chooses its outputs and inputs from the same
//! word. No I/O here; `hda.zig` asks the codec and acts on the plan.

const std = @import("std");

/// What the pin is wired to (Table 110 in HDA 1.0a).
pub const Wired = enum(u4) {
    line_out = 0x0,
    speaker = 0x1,
    headphone = 0x2,
    cd = 0x3,
    spdif_out = 0x4,
    digital_out = 0x5,
    modem_line = 0x6,
    modem_handset = 0x7,
    line_in = 0x8,
    aux = 0x9,
    mic = 0xA,
    telephony = 0xB,
    spdif_in = 0xC,
    digital_in = 0xD,
    reserved = 0xE,
    other = 0xF,
};

/// Whether something is plugged in at the pin's place (Table 109).
pub const Connectivity = enum(u2) {
    jack = 0,
    none = 1,
    fixed = 2,
    both = 3,
};

pub const Misc = packed struct(u4) {
    /// Set when the jack cannot say whether anything is in it.
    no_presence_detect: bool = false,
    _1: u3 = 0,
};

/// The Configuration Default word.
pub const Config = packed struct(u32) {
    sequence: u4 = 0,
    association: u4 = 0,
    misc: Misc = .{},
    color: u4 = 0,
    connection_type: u4 = 0,
    wired: Wired = .line_out,
    location: u6 = 0,
    connectivity: Connectivity = .jack,
};

/// A pin as the codec describes it.
pub const Pin = struct {
    node: u8,
    config: Config,
    output: bool,
    input: bool,
    /// The pin can sense whether something is plugged in.
    presence_detect: bool,

    /// Whether this pin's jack can be asked if something is in it.
    pub fn senses(self: Pin) bool {
        return self.presence_detect and !self.config.misc.no_presence_detect and
            self.config.connectivity == .jack;
    }
};

pub const Plan = struct {
    speaker: ?u8 = null,
    headphone: ?u8 = null,
    internal_mic: ?u8 = null,
    external_mic: ?u8 = null,
    /// The first pin that can play and the first that can listen, for a
    /// codec whose firmware described nothing useful.
    any_output: ?u8 = null,
    any_input: ?u8 = null,

    /// The pin a stream is first routed to.
    pub fn mainOutput(self: Plan) ?u8 {
        return self.speaker orelse self.headphone orelse self.any_output;
    }

    /// The microphone to record from: the plugged-in one, else the one in
    /// the case.
    pub fn microphone(self: Plan, external_present: bool) ?u8 {
        if (external_present) {
            if (self.external_mic) |pin| return pin;
        }
        return self.internal_mic orelse self.external_mic orelse self.any_input;
    }
};

pub fn plan(pins: []const Pin) Plan {
    var chosen = Plan{};
    for (pins) |pin| {
        if (pin.output and chosen.any_output == null) chosen.any_output = pin.node;
        if (pin.input and chosen.any_input == null) chosen.any_input = pin.node;
        if (pin.config.connectivity == .none) continue;

        const fixed = pin.config.connectivity == .fixed;
        switch (pin.config.wired) {
            .speaker => if (pin.output and chosen.speaker == null) {
                chosen.speaker = pin.node;
            },
            // A line output built into the case is a speaker by another name.
            .line_out => if (pin.output and fixed and chosen.speaker == null) {
                chosen.speaker = pin.node;
            },
            .headphone => if (pin.output and chosen.headphone == null) {
                chosen.headphone = pin.node;
            },
            .mic => if (pin.input) {
                if (fixed) {
                    if (chosen.internal_mic == null) chosen.internal_mic = pin.node;
                } else if (chosen.external_mic == null) {
                    chosen.external_mic = pin.node;
                }
            },
            else => {},
        }
    }
    return chosen;
}

const testing = std.testing;

/// The Eee PC 701's ALC662 as its firmware describes it: speaker 0x14,
/// headphone jack 0x1b, external microphone jack 0x18, internal microphone
/// 0x19, and the rest marked as not connected.
fn eee701() [6]Pin {
    return .{
        .{ .node = 0x14, .config = .{ .wired = .speaker, .connectivity = .fixed }, .output = true, .input = true, .presence_detect = true },
        .{ .node = 0x15, .config = .{ .connectivity = .none }, .output = true, .input = true, .presence_detect = true },
        .{ .node = 0x18, .config = .{ .wired = .mic, .connectivity = .jack }, .output = true, .input = true, .presence_detect = true },
        .{ .node = 0x19, .config = .{ .wired = .mic, .connectivity = .fixed }, .output = true, .input = true, .presence_detect = true },
        .{ .node = 0x1a, .config = .{ .connectivity = .none }, .output = true, .input = true, .presence_detect = true },
        .{ .node = 0x1b, .config = .{ .wired = .headphone, .connectivity = .jack }, .output = true, .input = true, .presence_detect = true },
    };
}

test "the speaker, the headphone jack and both microphones are found" {
    const pins = eee701();
    const chosen = plan(&pins);
    try testing.expectEqual(@as(?u8, 0x14), chosen.speaker);
    try testing.expectEqual(@as(?u8, 0x1b), chosen.headphone);
    try testing.expectEqual(@as(?u8, 0x19), chosen.internal_mic);
    try testing.expectEqual(@as(?u8, 0x18), chosen.external_mic);
    try testing.expectEqual(@as(?u8, 0x14), chosen.mainOutput());
    try testing.expectEqual(@as(?u8, 0x18), chosen.microphone(true));
    try testing.expectEqual(@as(?u8, 0x19), chosen.microphone(false));
    try testing.expect(pins[5].senses());
    try testing.expect(!pins[0].senses());
}

test "a codec that describes nothing falls back to the first pins" {
    const pins = [_]Pin{
        .{ .node = 3, .config = .{ .connectivity = .none }, .output = true, .input = false, .presence_detect = false },
        .{ .node = 4, .config = .{ .connectivity = .none }, .output = false, .input = true, .presence_detect = false },
    };
    const chosen = plan(&pins);
    try testing.expectEqual(@as(?u8, 3), chosen.mainOutput());
    try testing.expectEqual(@as(?u8, 4), chosen.microphone(false));
}

test "a jack that says it cannot sense is not asked" {
    var pins = eee701();
    pins[5].config.misc.no_presence_detect = true;
    try testing.expect(!pins[5].senses());
}
