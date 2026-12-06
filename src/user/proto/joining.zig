//! How far a radio has got with the network it was told to join, and why it
//! stopped, as the interface record carries them and every screen says them.
//!
//! Pure and host-tested; `net.zig` carries these on the wire.

/// How far a radio has got with the network it was told to join.
pub const Joining = enum(u8) {
    /// Told to join nothing.
    idle = 0,
    /// Listening for the network it was told to join.
    looking = 1,
    /// Talking to it.
    connecting = 2,
    /// On it, with an address to send from.
    connected = 3,
    /// It gave up. `Stopped` says why.
    stopped = 4,
    /// On it, with no address yet: nothing can be sent until one is given.
    addressing = 5,

    /// How far the interface has got, given whether it holds an address.
    /// A radio that has joined carries nothing until it has one, so
    /// "connected" waits for the address as well.
    pub fn withAddress(self: Joining, has_address: bool) Joining {
        return if (self == .connected and !has_address) .addressing else self;
    }

    /// What to put on a screen on its own, for a caller that has no name
    /// to hand. Held here so the settings pane, the menu bar and `net`
    /// cannot describe the same state three different ways.
    pub fn spell(self: Joining) []const u8 {
        return switch (self) {
            .idle => "Not connected",
            .looking => "Looking for the network",
            .connecting => "Connecting",
            .connected => "Connected",
            .stopped => "Could not connect",
            .addressing => "Getting an address",
        };
    }

    /// The same, ready for the network's name to follow it.
    pub fn spellNaming(self: Joining) []const u8 {
        return switch (self) {
            .idle => "Not connected",
            .looking => "Looking for ",
            .connecting => "Connecting to ",
            .connected => "Connected to ",
            .stopped => "Could not connect to ",
            .addressing => "Getting an address from ",
        };
    }

    /// Whether a name follows what `spellNaming` says.
    pub fn named(self: Joining) bool {
        return self != .idle;
    }
};

/// Why a radio stopped trying, in the words somebody reading a screen needs
/// rather than the ones the exchange uses.
pub const Stopped = enum(u8) {
    none = 0,
    /// The network was not found.
    not_found = 1,
    /// The network refused this station.
    refused = 2,
    /// The password was not accepted.
    wrong_password = 3,
    /// It stopped answering partway through.
    no_answer = 4,
    /// This system cannot join a network protected that way.
    unsupported = 5,
    /// A password is needed and none was given.
    needs_password = 6,
    /// This computer could not put the request together, which is a fault
    /// here rather than anything the network did.
    unsent = 7,
    /// A password is set for that name and the network answering to it has
    /// no protection at all.
    unprotected = 8,
    /// The radio could not be tuned to the channel it was heard on.
    untuned = 9,
    /// It was joined and the network ended it, or stopped answering.
    disconnected = 10,
    /// The network answered the key exchange and this computer could not
    /// check its answer, which is a fault here rather than a password.
    unverified = 11,

    /// What to put on a screen.
    pub fn spell(self: Stopped) []const u8 {
        return switch (self) {
            .none => "",
            .not_found => "Network not found",
            .refused => "The network refused this computer",
            .wrong_password => "Wrong password",
            .no_answer => "The network stopped responding",
            .unsupported => "This system cannot join that kind of network",
            .needs_password => "That network needs a password",
            .unsent => "This computer could not build the request",
            .unprotected => "That network is open and a password is set for it",
            .untuned => "The radio could not tune to that network's channel",
            .disconnected => "The network disconnected this computer",
            .unverified => "This computer could not check the network's answer",
        };
    }
};

test "a radio that has joined is connected only once it holds an address" {
    const testing = @import("std").testing;
    try testing.expectEqual(Joining.addressing, Joining.connected.withAddress(false));
    try testing.expectEqual(Joining.connected, Joining.connected.withAddress(true));
    // The steps before joining are what they were, address or not.
    try testing.expectEqual(Joining.connecting, Joining.connecting.withAddress(false));
    try testing.expectEqual(Joining.stopped, Joining.stopped.withAddress(true));
    try testing.expectEqualStrings("Getting an address from ", Joining.addressing.spellNaming());
}
