//! The shapes the UHCI controller reads from memory: link words, transfer
//! descriptors and queue heads (UHCI 1.1 §3), and what a finished
//! descriptor says about its transfer.
//!
//! The pure half of `uhci.zig`: nothing here touches the controller.

const std = @import("std");

/// What a link word points at, and whether the controller should follow
/// it before moving sideways.
pub const Link = packed struct(u32) {
    terminate: bool = true,
    /// The target is a queue head rather than a descriptor.
    queue: bool = false,
    /// Follow this link before the horizontal one.
    depth_first: bool = false,
    _3: u1 = 0,
    address: u28 = 0,

    pub fn toTransfer(physical: u32, depth: bool) Link {
        return .{ .terminate = false, .queue = false, .depth_first = depth, .address = @intCast(physical >> 4) };
    }

    pub fn toQueue(physical: u32) Link {
        return .{ .terminate = false, .queue = true, .address = @intCast(physical >> 4) };
    }

    pub const none = Link{};
};

pub const Pid = enum(u8) {
    setup = 0x2D,
    in = 0x69,
    out = 0xE1,
};

/// The second word of a descriptor: what became of the transfer, and what
/// the controller should do about it.
pub const Control = packed struct(u32) {
    /// How many bytes actually moved, less one. Reads as 0x7FF when
    /// nothing did.
    moved: u11 = 0,
    _11: u6 = 0,
    bitstuff_error: bool = false,
    /// A timeout or a bad checksum: the device did not answer properly.
    crc_timeout: bool = false,
    /// The device is not ready and the transfer should be tried again.
    /// Not a failure: an interrupt endpoint answers this until it has
    /// something to say.
    nak: bool = false,
    babble: bool = false,
    buffer_error: bool = false,
    /// The device said no.
    stalled: bool = false,
    active: bool = false,
    /// Interrupt when this descriptor finishes.
    interrupt_on_complete: bool = false,
    isochronous: bool = false,
    low_speed: bool = false,
    /// How many times to retry before giving up. Zero means forever,
    /// which is what an endpoint being polled wants.
    error_limit: u2 = 0,
    short_packet_detect: bool = false,
    _30: u2 = 0,

    /// Nothing moved at all, which the controller writes as every bit of
    /// the length field set rather than as zero.
    pub const NOTHING: u11 = 0x7FF;

    /// Whether the descriptor ended in failure. An error bit on a
    /// descriptor that is still active is a transaction the controller is
    /// retrying: it clears active and sets stalled only when the error
    /// counter runs out (UHCI 1.1 3.2.2).
    pub fn failed(self: Control) bool {
        if (self.active) return false;
        return self.stalled or self.crc_timeout or self.babble or
            self.buffer_error or self.bitstuff_error;
    }

    /// How many bytes this descriptor carried.
    pub fn bytes(self: Control) usize {
        if (self.moved == NOTHING) return 0;
        return @as(usize, self.moved) + 1;
    }
};

/// The third word: who the transfer is for and how big it may be.
pub const Token = packed struct(u32) {
    pid: Pid = .in,
    address: u7 = 0,
    endpoint: u4 = 0,
    toggle: bool = false,
    _20: u1 = 0,
    /// The largest packet, less one. A transfer of nothing is written as
    /// every bit set, the same convention the length field uses.
    length: u11 = 0,

    pub const NOTHING: u11 = 0x7FF;

    pub fn sized(bytes: usize) u11 {
        return if (bytes == 0) NOTHING else @intCast(bytes - 1);
    }

    /// How many bytes the descriptor asked for.
    pub fn wanted(self: Token) usize {
        if (self.length == NOTHING) return 0;
        return @as(usize, self.length) + 1;
    }
};

/// One transfer descriptor: sixteen bytes, aligned to sixteen, which is
/// what the link word's shape requires.
pub const Transfer = extern struct {
    link: Link = Link.none,
    control: Control = .{},
    token: Token = .{},
    buffer: u32 = 0,
};

/// A queue head: two words, a list to walk sideways and a chain of
/// descriptors to walk down.
pub const QueueHead = extern struct {
    link: Link = Link.none,
    element: Link = Link.none,
    /// To sixteen bytes, because everything in the schedule is aligned
    /// that way and the pool is an array of these.
    _pad: [2]u32 = @splat(0),
};

comptime {
    if (@sizeOf(Transfer) != 16) @compileError("a transfer descriptor is sixteen bytes");
    if (@sizeOf(QueueHead) != 16) @compileError("a queue head is sixteen bytes");
    if (@as(u32, @bitCast(Control{ .active = true })) != 0x0080_0000) {
        @compileError("the active bit drifted");
    }
    if (@as(u32, @bitCast(Control{ .stalled = true })) != 0x0040_0000) {
        @compileError("the stalled bit drifted");
    }
    if (@as(u32, @bitCast(Control{ .nak = true })) != 0x0008_0000) {
        @compileError("the negative acknowledgement bit drifted");
    }
    if (@as(u32, @bitCast(Token{ .pid = .setup })) != 0x2D or
        @as(u32, @bitCast(Token{ .pid = .out })) != 0xE1 or
        @as(u32, @bitCast(Token{ .pid = .in, .address = 1 })) != 0x169 or
        @as(u32, @bitCast(Token{ .pid = .in, .endpoint = 1 })) != 0x8069 or
        @as(u32, @bitCast(Token{ .pid = .in, .toggle = true })) != 0x8_0069 or
        @as(u32, @bitCast(Token{ .pid = .in, .length = 7 })) != 0xE0_0069)
    {
        @compileError("the token's fields drifted");
    }
    if (@as(u32, @bitCast(Link{ .queue = true, .terminate = false })) != 0x02) {
        @compileError("the link word's bits drifted");
    }
}

/// What a chain of descriptors says, read down it in the order the
/// controller runs it.
pub const Outcome = union(enum) {
    /// A descriptor is still the controller's.
    running,
    /// The descriptor at this index failed, and the queue stopped there.
    failed: usize,
    /// The IN descriptor at this index came back with less than it asked
    /// for, and short packet detect stopped the queue there: the device has
    /// no more to send in this transfer.
    short: usize,
    /// Every descriptor finished in full.
    complete,
};

/// Read a chain the controller has been running. A short packet stops the
/// queue only where short packet detect was asked for (UHCI 1.1 §3.2.2),
/// which is how Linux's uhci-q.c builds IN stages and reads them in
/// uhci_result_common.
/// Volatile, because the controller writes the descriptors while this reads
/// them.
pub fn outcome(chain: []const volatile Transfer) Outcome {
    for (chain, 0..) |td, i| {
        if (td.control.failed()) return .{ .failed = i };
        if (td.control.active) return .running;
        if (endedShort(td)) return .{ .short = i };
    }
    return .complete;
}

fn endedShort(td: Transfer) bool {
    if (!td.control.short_packet_detect or td.token.pid != .in) return false;
    return td.control.bytes() < td.token.wanted();
}

fn in(asked: usize, moved: ?usize, active: bool) Transfer {
    return .{
        .control = .{
            .active = active,
            .short_packet_detect = true,
            .moved = if (moved) |m| Token.sized(m) else Control.NOTHING,
        },
        .token = .{ .pid = .in, .length = Token.sized(asked) },
    };
}

test "a chain whose packets all came back full is complete" {
    const chain = [_]Transfer{ in(8, 8, false), in(8, 8, false) };
    try std.testing.expectEqual(Outcome.complete, outcome(&chain));
}

test "a short packet stops the chain where it arrived" {
    const chain = [_]Transfer{ in(8, 8, false), in(8, 3, false), in(8, null, true) };
    try std.testing.expectEqual(Outcome{ .short = 1 }, outcome(&chain));
    // Nothing at all is short too: a zero-length packet ends the transfer.
    const empty = [_]Transfer{ in(8, 0, false), in(8, null, true) };
    try std.testing.expectEqual(Outcome{ .short = 0 }, outcome(&empty));
}

test "a short packet without detect asked for does not stop the chain" {
    var quiet = in(8, 3, false);
    quiet.control.short_packet_detect = false;
    const chain = [_]Transfer{ quiet, in(8, null, true) };
    try std.testing.expectEqual(Outcome.running, outcome(&chain));
}

test "a failure is read before anything after it" {
    var bad = in(8, null, false);
    bad.control.stalled = true;
    const chain = [_]Transfer{ in(8, 8, false), bad, in(8, null, true) };
    try std.testing.expectEqual(Outcome{ .failed = 1 }, outcome(&chain));
}
