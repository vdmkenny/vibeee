//! What `net` and `netd` say to each other.
//!
//! Wire types only, so a tool and the service compile the same shapes and
//! neither can drift. One interface at a time, asked for by index, which is
//! how a caller walks a list of unknown length: ask until `end`.

const lib = @import("lib");
const socket = @import("socket.zig");
const sys = @import("sys");
const endpoint = @import("endpoint.zig");
const apart = @import("apart.zig");
const Endpoint = endpoint.Endpoint;

pub const SERVICE = "net";

pub const Tag = enum(u8) {
    /// How many interfaces there are, in `count`.
    count,
    /// One interface, at `index`.
    status,
    /// Send one ARP request from the interface at `index`: a diagnostic
    /// beneath the stack, whose reply proves the ring and the line carry
    /// the real thing.
    arp_probe,
    /// One ICMP echo to the address in `param`, with `param2` milliseconds
    /// of patience. The reply is deferred until the answer or the deadline:
    /// the caller's call blocks exactly as long as the ping does.
    ping,
    /// The stack's address story for the interface at `index`.
    address,
    /// An event that fires whenever an interface gains or loses an address,
    /// or a radio hears a network it had not. What a service waiting for the
    /// network waits on, and what a listing sleeps on, rather than asking
    /// every few seconds.
    watch,
    /// What the service has been woken for since it started, in `body.load`.
    /// A wake that no interface claimed is a line shared with another device,
    /// which is work this service is doing for somebody else's hardware.
    load,
    /// Open a stream to `param`:`param2`. The reply waits for the handshake
    /// and grants the socket: `body.sock` and the three handles.
    tcp_connect,
    /// Listen on port `param` with backlog `param2`; `body.listener` names
    /// the listener for `tcp_accept`.
    tcp_listen,
    /// The next connection on listener `index`. Deferred until one arrives;
    /// grants a socket like `tcp_connect`.
    tcp_accept,
    /// A datagram socket: `param` the remote address or zero, `param2` the
    /// two ports as `UdpPorts`. Granted at once.
    udp_open,
    /// Finish socket `index`: FIN for a stream, teardown for the rest.
    sock_close,
    /// A name to an address, `ResolveReq` shaped: the hosts table first,
    /// then DNS. Deferred while a server is asked.
    resolve,
    /// One network a radio has heard, at `index`, in `body.network`; `end`
    /// past the last. What a scan listing and a chooser walk.
    wifi_scan,
};

/// The two ports of `udp_open`, packed into its second parameter.
pub const UdpPorts = packed struct(u32) {
    /// Who to talk to; zero with a zero remote address listens only.
    remote: u16 = 0,
    /// Local binding; zero lets the stack pick.
    local: u16 = 0,
};

pub const Req = extern struct {
    tag: Tag,
    _reserved: [3]u8 = @splat(0),
    /// Which interface or socket, for the requests that address one.
    index: u32 = 0,
    /// The request's number: the address to ask about, for `arp_probe`,
    /// `ping`, `tcp_connect` and `udp_open`; the port for `tcp_listen`.
    param: u32 = 0,
    /// The request's second number: the deadline in milliseconds for
    /// `ping`, the port for `tcp_connect`, the backlog for `tcp_listen`,
    /// the `UdpPorts` for `udp_open`.
    param2: u32 = 0,
};

/// `resolve` carries a name instead of numbers; the tag stays first, which
/// is how the service tells the two request shapes apart.
pub const ResolveReq = extern struct {
    tag: Tag = .resolve,
    len: u8 = 0,
    _reserved: [2]u8 = @splat(0),
    name: [NAME_MAX]u8 = @splat(0),

    /// What is left of one payload. A longer name, up to the 253 characters
    /// DNS allows (RFC 1035 2.3.4), travels in a shared segment that the
    /// request carries as its one handle; `len` still says how long it is.
    pub const NAME_MAX = sys.MAX_PAYLOAD - 4;
    pub const LONGEST = 253;

    /// The request for `name`. One longer than `NAME_MAX` is left for the
    /// caller to put in a segment of its own.
    pub fn of(name: []const u8) ?ResolveReq {
        if (name.len == 0 or name.len > LONGEST) return null;
        var req = ResolveReq{ .len = @intCast(name.len) };
        if (req.carried()) @memcpy(req.name[0..name.len], name);
        return req;
    }

    const field: apart.Field = .{ .room = NAME_MAX, .longest = LONGEST };

    /// Whether the name is in the request itself.
    pub fn carried(self: *const ResolveReq) bool {
        return field.carried(self.len);
    }

    /// The name: in the request, or at the front of `segment` when it
    /// travels apart.
    pub fn nameIn(self: *const ResolveReq, segment: ?[]const u8) ?[]const u8 {
        return field.of(self.len, &self.name, segment);
    }
};

pub const Status = enum(u8) {
    ok,
    /// The service is up but no driver there.
    refused,
    /// Nothing at that index: how a caller walking a list finds the end.
    end,
    /// The deadline passed before an answer did.
    timed_out,

    pub fn check(self: Status) Error!void {
        return switch (self) {
            .ok => {},
            .refused => error.Refused,
            .end => error.End,
            .timed_out => error.TimedOut,
        };
    }
};

pub const Duplex = enum(u8) {
    unknown = 0,
    half = 1,
    full = 2,
};

pub const Iface = extern struct {
    /// What the interface answers to: driver name plus ordinal, as
    /// configuration matches it.
    driver: [12]u8 = @splat(0),
    /// Where it sits on the bus, packed as `lib.pci.Location`.
    location: u16 = 0,
    mac: [6]u8 = @splat(0),
    /// Link up and carrying.
    up: u8 = 0,
    duplex: Duplex = .unknown,
    mbps: u16 = 0,

    rx_pkts: u32 = 0,
    rx_bytes: u32 = 0,
    tx_pkts: u32 = 0,
    tx_bytes: u32 = 0,

    /// What the interface lost rather than carried.
    ///
    /// Frames the adapter took in and could not hand on, and deliveries that
    /// ended with a cause still latched. Both are counted where they happen
    /// and neither is visible anywhere else, so a machine dropping every
    /// third frame reads exactly like a quiet network: the first question
    /// anyone asks of a slow link is whether it is losing anything, and
    /// without these the only way to answer it is a packet capture.
    rx_dropped: u32 = 0,
    irq_late: u32 = 0,

    /// Replies the ring has carried, and the last peer that answered: the
    /// traffic proof beneath the stack.
    arp_replies: u32 = 0,
    peer_ip: u32 = 0,
    peer_mac: [6]u8 = @splat(0),
    /// A wire or a radio, which decides what a listing says of it.
    kind: Kind = .wire,
    /// The channel a radio is tuned to; zero for a wire.
    channel: u8 = 0,
    /// How a radio is getting on with the network it was told to join, and
    /// why it stopped where it did. Carried on the interface rather than
    /// asked for separately, so everything that lists interfaces can say
    /// what is happening without a second call.
    joining: Joining = .idle,
    stopped: Stopped = .none,
    /// Whether the slot speaking for it is switched on. Not the same as
    /// the link: an interface with a cable in it and no address may be
    /// one nobody has plugged anything into at the other end, or one
    /// somebody switched off, and a listing that cannot tell them apart
    /// leaves the person who switched it off with nothing to look at.
    enabled: u8 = 1,
    _pad: [1]u8 = @splat(0),
};

/// What the service's loop has been woken for since it started.
///
/// A loop that waits on events costs nothing between them, so what it costs is
/// how often it is woken and how much of that was worth waking for. `unclaimed`
/// is the number that says whether an interrupt line is shared with a device
/// this service knows nothing about: those wakes read a register, find nothing,
/// and go back to sleep.
pub const Load = extern struct {
    /// Times the wait returned, whether for an event or a deadline.
    wakes: u32 = 0,
    /// Of those, interrupt lines this service is attached to.
    irqs: u32 = 0,
    /// Of those interrupts, the ones no interface had work for.
    unclaimed: u32 = 0,
};

/// What an interface is, as the record carries it.
pub const Kind = enum(u8) {
    wire = 0,
    radio = 1,
};

/// How far a radio has got with the network it was told to join.
pub const Joining = enum(u8) {
    /// Told to join nothing.
    idle = 0,
    /// Listening for the network it was told to join.
    looking = 1,
    /// Talking to it.
    connecting = 2,
    /// On it.
    connected = 3,
    /// It gave up. `Stopped` says why.
    stopped = 4,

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

/// One network a radio has heard, for `wifi_scan`: the station's account of
/// it, in a fixed shape.
pub const Network = extern struct {
    ssid: [lib.wifi.Ssid.MAX]u8 = @splat(0),
    ssid_len: u8 = 0,
    bssid: [6]u8 = @splat(0),
    channel: u8 = 0,
    security: lib.wifi.Security = .open,
    dbm: i8 = 0,
    snr_db: u8 = 0,
    /// Zero to three, the way an indicator draws it.
    bars: u8 = 0,
    _pad: [4]u8 = @splat(0),

    pub fn of(bss: lib.mlme.Bss) Network {
        var out = Network{
            .ssid_len = bss.ssid.len,
            .bssid = bss.bssid,
            .channel = bss.channel,
            .security = bss.security,
            .dbm = bss.signal.dbm,
            .snr_db = bss.signal.snr_db,
            .bars = bss.signal.bars(),
        };
        @memcpy(out.ssid[0..bss.ssid.len], bss.ssid.slice());
        return out;
    }

    pub fn name(self: *const Network) []const u8 {
        return self.ssid[0..@min(self.ssid_len, lib.wifi.Ssid.MAX)];
    }

    /// The signal in a word, the same word on every surface.
    pub fn strength(self: *const Network) []const u8 {
        return switch (self.bars) {
            0 => "weak",
            1 => "fair",
            2 => "good",
            else => "strong",
        };
    }
};

/// The stack's address story for one interface: what is held, where it came
/// from, and the lease's remaining seconds when DHCP granted it.
pub const AddressInfo = extern struct {
    addr: u32 = 0,
    gateway: u32 = 0,
    lease_remaining_s: u32 = 0,
    prefix: u8 = 0,
    source: AddrSource = .none,
    _pad: u16 = 0,
};

/// Where an interface's address came from.
pub const AddrSource = enum(u8) {
    none = 0,
    static_claim = 1,
    dhcp = 2,
};

pub const Rep = extern struct {
    status: Status = .ok,
    _reserved: [3]u8 = @splat(0),
    /// One request, one answer, one shape at a time: what a union is for,
    /// and what keeps every reply inside a single channel payload.
    body: Body = .{ .count = 0 },
};

pub const Body = extern union {
    /// For `count`: how many interfaces there are.
    count: u32,
    /// For `ping`: the round trip in microseconds.
    rtt_us: u32,
    /// For `load`: what the loop has been woken for.
    load: Load,
    /// For `status`: the interface.
    iface: Iface,
    /// For `address`: the stack's address story.
    address: AddressInfo,
    /// For `tcp_listen`: which listener to accept on.
    listener: u32,
    /// For the granting ops: which socket the handles belong to.
    sock: SockGrant,
    /// For `resolve`: the answer and where it came from.
    resolved: Resolved,
    /// For `wifi_scan`: one network heard.
    network: Network,
};

/// A granted socket. The reply's handles are, in order, the shared
/// segment, the socket's own event, and the service's shared doorbell.
pub const SockGrant = extern struct {
    sock: u32 = 0,
    peer_addr: u32 = 0,
    peer_port: u16 = 0,
    kind: socket.Kind = .tcp,
    _pad: u8 = 0,
};

pub const GRANT_HANDLES = 3;

/// How many sockets one process may hold at once, open or idle: half the
/// service's table, so that one program cannot take every socket on the
/// machine. A program that keeps connections for later keeps them within
/// this, and lets one go when it needs another.
///
/// Eight is what a page wants of the network at once: its own address, the
/// stylesheets that hold the first drawing back, the scripts it names and
/// the pictures it shows, several of each from the site it came from and a
/// site or two beside it. It is also what the machine has room for. Every
/// socket costs three of a process's sixty-four handles, so eight leaves
/// the browser two thirds of them for its window, its settings and its
/// fonts; and the service's table is the connections the network stack is
/// built for, which is sixteen.
pub const SOCKETS_PER_PROCESS = 8;

pub const Resolved = extern struct {
    addr: u32 = 0,
    source: ResolveSource = .dns,
    _pad: [3]u8 = @splat(0),
};

/// Who answered a name.
pub const ResolveSource = enum(u8) {
    /// The hosts table, before any server was asked.
    hosts,
    dns,
};

comptime {
    if (@sizeOf(Rep) > sys.MAX_PAYLOAD) {
        @compileError("a network reply must fit in one channel payload");
    }
    if (@sizeOf(Req) != 16) @compileError("a network request is sixteen bytes");
    if (@sizeOf(ResolveReq) != sys.MAX_PAYLOAD) @compileError("a resolve request fills one payload");
    if (@sizeOf(Iface) != 68) @compileError("an interface record is 68 bytes");
    if (@sizeOf(Network) != 48) @compileError("a network record is 48 bytes");
    if (@sizeOf(AddressInfo) != 16) @compileError("an address record is sixteen bytes");
    if (@sizeOf(SockGrant) != 12) @compileError("a socket grant is twelve bytes");
    if (@sizeOf(Load) != 12) @compileError("a load reading is twelve bytes");
}

pub const Error = error{ NoService, Refused, End, TimedOut };

pub const link = Endpoint(SERVICE, Req, Rep, Error);
pub const call = link.call;
pub const callOn = link.callOn;
pub const callTaking = link.callTaking;
pub const requestIn = link.requestIn;

/// Whether a request tag is one this protocol defines. See `endpoint.known`.
pub const known = endpoint.known;
pub const answer = link.answer;

/// The resolver's end of the same service. One question there carries a name
/// rather than numbers, so it has its own request shape; the reply and the
/// statuses are the service's own.
pub const resolver = Endpoint(SERVICE, ResolveReq, Rep, Error);

// ---------------------------------------------------------------------------
// What a caller asks about the interfaces
//
// Spelled out once, like the sound graph's. Anything that shows what the
// machine is connected to needs the same three questions answered.
// ---------------------------------------------------------------------------

/// How many interfaces a machine of this class has behind one service. What
/// a caller sizes its listing by, so the service's limit and the buffers its
/// callers hand it are the same number.
pub const MAX_IFACES = 4;

/// How many interfaces the service has, or null when the service did not
/// answer. The two are different things: a machine whose radio is switched
/// off at the firmware has a service that answers, with nothing in it.
pub fn interfaceCount() ?usize {
    var reply = Rep{};
    call(.{ .tag = .count }, &reply) catch return null;
    return reply.body.count;
}

/// What the service's loop has been woken for since it started.
pub fn serviceLoad() ?Load {
    var reply = Rep{};
    call(.{ .tag = .load }, &reply) catch return null;
    return reply.body.load;
}

/// One interface, by index.
pub fn interfaceAt(index: usize) ?Iface {
    var reply = Rep{};
    call(.{ .tag = .status, .index = @intCast(index) }, &reply) catch return null;
    return reply.body.iface;
}

/// An event handle that fires when any interface's address changes.
///
/// Held by the service rather than made per caller, so every waiter ends up
/// on the same event and a lease arriving wakes all of them at once.
pub fn watch() Error!u32 {
    const channel = sys.svcConnect(SERVICE) catch return error.NoService;
    defer sys.close(channel);

    var reply = Rep{};
    var handles: [1]u32 = undefined;
    try link.callTaking(channel, .{ .tag = .watch }, &reply, &handles);
    return handles[0];
}

/// Whether any interface has an address: whether there is a network to use.
pub fn haveAddress() bool {
    var listed: [MAX_IFACES]Listed = undefined;
    for (interfaces(&listed) orelse return false) |one| {
        if (one.address.addr != 0) return true;
    }
    return false;
}

/// One interface as a caller listing them wants it: what it is and what the
/// stack has made of its addressing.
pub const Listed = struct {
    iface: Iface = .{},
    address: AddressInfo = .{},
};

/// Every interface the service names, read over one connection.
///
/// One walk rather than one per caller. Three places wanted the whole list
/// and each wrote the loop; two of them opened a connection, made a call and
/// closed it once per interface, and once again for each of their addresses,
/// which is four times the syscalls for the same answer.
///
/// Answers with what fits in `into`, or null when nothing is serving, which
/// is not the same as a service that named no interfaces: a machine whose
/// radio is switched off at the firmware answers with an empty slice.
pub fn interfaces(into: []Listed) ?[]Listed {
    const channel = sys.svcConnect(SERVICE) catch return null;
    defer sys.close(channel);

    var counted = Rep{};
    callOn(channel, .{ .tag = .count }, &counted) catch return null;

    const shown = @min(counted.body.count, into.len);
    for (into[0..shown], 0..) |*one, index| {
        one.* = .{};

        var status = Rep{};
        if (callOn(channel, .{ .tag = .status, .index = @intCast(index) }, &status)) |_| {
            one.iface = status.body.iface;
        } else |_| {}

        var addressed = Rep{};
        if (callOn(channel, .{ .tag = .address, .index = @intCast(index) }, &addressed)) |_| {
            one.address = addressed.body.address;
        } else |_| {}
    }
    return into[0..shown];
}

/// One network the radio has heard, by index, or null past the last or
/// when nothing is serving.
pub fn networkAt(index: usize) ?Network {
    var reply = Rep{};
    call(.{ .tag = .wifi_scan, .index = @intCast(index) }, &reply) catch return null;
    return reply.body.network;
}

/// An interface's name, which the protocol carries padded with zeroes.
pub fn nameOf(iface: *const Iface) []const u8 {
    for (iface.driver, 0..) |c, i| {
        if (c == 0) return iface.driver[0..i];
    }
    return &iface.driver;
}
