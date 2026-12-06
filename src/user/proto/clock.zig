//! The time service's requests: set the clock by hand, or ask the network
//! now. Wire types only.

const endpoint = @import("endpoint.zig");
const Endpoint = endpoint.Endpoint;

pub const SERVICE = "clock";

pub const Tag = enum(u8) {
    /// Set the clock to `epoch_us`, microseconds since 1970 UTC. Refused
    /// while `time.ntp` is on.
    set,
    /// Ask the time servers now, answering once one has answered or none
    /// has. Refused while `time.ntp` is off.
    sync,
};

pub const Status = enum(u8) {
    ok,
    /// Not a request this service takes, or the kernel would not take the
    /// time: one before this system existed.
    refused,
    /// The time comes from the network: `set` is refused.
    automatic,
    /// The time is set by hand: `sync` is refused.
    manual,
    /// No time server answered.
    unanswered,

    pub fn check(self: Status) Error!void {
        return switch (self) {
            .ok => {},
            .refused => error.Refused,
            .automatic => error.Automatic,
            .manual => error.Manual,
            .unanswered => error.Unanswered,
        };
    }
};

pub const Req = extern struct {
    tag: Tag,
    _pad: [3]u8 = @splat(0),
    epoch_us: i64 = 0,
};

pub const Rep = extern struct {
    status: Status = .ok,
    _pad: [3]u8 = @splat(0),
};

pub const Error = error{ NoService, Refused, Automatic, Manual, Unanswered };

pub const link = Endpoint(SERVICE, Req, Rep, Error);
pub const requestIn = link.requestIn;
pub const answer = link.answer;

/// Whether a request tag is one this protocol defines. See `endpoint.known`.
pub const known = endpoint.known;

/// Set the clock by hand.
pub fn set(epoch_us: i64) link.CallError!void {
    var rep = Rep{};
    return link.call(.{ .tag = .set, .epoch_us = epoch_us }, &rep);
}

/// Ask the time servers now.
pub fn sync() link.CallError!void {
    var rep = Rep{};
    return link.call(.{ .tag = .sync }, &rep);
}
