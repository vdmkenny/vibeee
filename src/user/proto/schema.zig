//! The settings schema: every domain there is, and every key in each.
//!
//! Held apart from the service that reads and writes them because a schema
//! is a description and a service is a machine. Nothing here talks to the
//! kernel, which is what lets the documentation generator import it on the
//! host and project it into `docs/settings.md` and the manual: a key
//! cannot be documented as something the system does not have, because
//! both readings come from this file.

const std = @import("std");
const hostname = @import("lib").hostname;
const palette = @import("lib").palette;
const str = @import("lib").str;
const tz = @import("lib").tz;
const ifmatch = @import("lib").ifmatch;
const ipv4 = @import("lib").ipv4;
const keymaps = @import("keymaps");
const rgb = @import("lib").rgb;
const wifi = @import("lib").wifi;

// ---------------------------------------------------------------------------
// The schema
// ---------------------------------------------------------------------------

/// The desktop's look, which `eui` owns the definitions of. Named here as an
/// enum so the set is closed: a completer can offer it and a dropdown can hold
/// it, neither of which works against an open string.
pub const Theme = enum { slate, classic, paper, dusk };

pub const Bar = enum { top, bottom };

/// How long the machine waits before it acts on being left alone.
///
/// A closed set of intervals rather than a number of seconds: what somebody
/// chooses here is "soon" or "not for a while", and offering a free number
/// invites a value nobody meant and a machine that sleeps mid-sentence.
pub const Idle = enum {
    never,
    @"30s",
    @"1m",
    @"5m",
    @"10m",
    @"30m",

    /// The interval in seconds, or null for never.
    pub fn seconds(self: Idle) ?u32 {
        return switch (self) {
            .never => null,
            .@"30s" => 30,
            .@"1m" => 60,
            .@"5m" => 5 * 60,
            .@"10m" => 10 * 60,
            .@"30m" => 30 * 60,
        };
    }
};

/// What to do when the pack is nearly empty, after the warning.
///
/// A choice made before it happens, which is the only time it can be made:
/// a machine at three per cent has no time to ask. `sleep` suspends to
/// memory, and powers off cleanly instead where sleep is not verified on the
/// machine (the `sleep_unverified` quirk) or where it is refused.
pub const LowAction = enum { warn, screen_off, sleep, shut_down };

/// What keeps the machine going, and what it does when that runs out.
pub const Power = struct {
    /// How long before the panel dims, and how long before the screen goes
    /// off. The two things that decide how long a charge lasts on a machine
    /// whose backlight is most of its draw.
    dim_after: Idle = .@"1m",
    blank_after: Idle = .@"10m",
    /// How dim "dim" is, as a share of the level in use.
    dim_to: u8 = 30,
    /// The battery level that is warned of, once per discharge.
    warn_at: u8 = 10,
    /// What to do when the battery reaches `low_at`, after warning again.
    low_action: LowAction = .sleep,
    low_at: u8 = 5,
};

pub const Wm = struct {
    theme: Theme = .slate,
    bar: Bar = .top,
    /// The desktop behind everything. Unset takes the theme's own, which is
    /// what makes changing the theme change the wall as well until somebody
    /// says otherwise.
    wallpaper: ?rgb.Colour = null,
    /// How large the interface is drawn, as a percentage. The panel is dense
    /// enough that what is comfortable is a matter of eyes rather than of
    /// arithmetic, so it is a setting and the only way to choose it is to
    /// look at the machine.
    scale: u8 = 100,
    /// Master's share of the screen as a percentage, so the file holds a whole
    /// number rather than a decimal nobody types consistently.
    master: u7 = 58,
    /// What the interface highlights with. Named colours rather than three
    /// channels: every one of them is pitched to carry white text, which a
    /// hand-mixed colour would not be.
    accent: palette.Accent = .blue,
    /// What the pointer is drawn in, for a screen where the default is hard
    /// to follow.
    pointer: palette.Pointer = .white,
    /// Open the setup window (keyboard layout, time zone, name) when the
    /// desktop starts. Its Get started button turns this off.
    setup: bool = true,

    /// Master's share as the fraction a layout wants, held inside the range
    /// that leaves both sides of the screen usable.
    pub fn masterFraction(self: Wm) f32 {
        const percent: f32 = @floatFromInt(@max(@min(self.master, MASTER_MAX), MASTER_MIN));
        return percent / 100.0;
    }

    pub const MASTER_MIN = 20;
    pub const MASTER_MAX = 80;
};

/// Every domain there is. The field name is the domain's name, which is also
/// its file's name, so neither is written twice.
/// Which keyboard layout the keys mean. The registry's own names, so a value
/// accepted here is one the kernel can be given.
pub const Keymap = keymaps.Name;

pub const Input = struct {
    keymap: Keymap = keymaps.default,
    /// The layout before this one, which Super+Space switches back to.
    previous: Keymap = keymaps.default,

    /// After a change: the layout given up becomes the one to switch back
    /// to, whoever changed it.
    pub fn settle(self: *Input, before: Input) void {
        if (self.keymap != before.keymap) self.previous = before.keymap;
    }
};

/// Where the machine learns what time it is.
///
/// A netbook of this age has usually lost the battery that kept its clock, so
/// it wakes not knowing the date at all. Everything dated depends on this:
/// a file's timestamp, a lease, and a certificate's validity, which cannot be
/// judged by a machine that thinks it is 1970.
pub const Time = struct {
    /// Whether to ask the network at all. On, because a machine with no
    /// clock and a network is better served by asking than by guessing.
    ntp: bool = true,
    /// Who to ask, in order, until one answers. Names rather than addresses:
    /// the pools move, and a machine that hard-coded an address would ask a
    /// server that has since become somebody's laptop.
    server1: Host = Host.of("0.pool.ntp.org"),
    server2: Host = Host.of("1.pool.ntp.org"),
    server3: Host = Host.of("time.cloudflare.com"),
    /// How often to ask again, in minutes. The clock here is a crystal
    /// counted by software, so it drifts; an hour is often enough to stay
    /// close and rare enough to be no burden on a public pool.
    every_minutes: u16 = 60,
    /// Where the machine is, for the time it shows. The clock itself stays
    /// UTC; this is applied only where a time is put on a screen.
    zone: Zone = .{},
};

/// A time zone by its tzdb name, such as `Europe/Brussels`, or `UTC`. Only
/// a name the zone table has is taken.
pub const Zone = struct {
    name: Name = Name.of(tz.UTC),

    const Name = Text(32, "a time zone, such as Europe/Brussels, or UTC");
    pub const LONGEST = Name.LONGEST;
    pub const accepts = Name.accepts;

    pub fn parse(text: []const u8) ?Zone {
        const name = Name.parse(text) orelse return null;
        if (tz.placeOf(name.slice()) == null) return null;
        return .{ .name = name };
    }

    pub fn spell(self: Zone, into: *str.Builder) void {
        self.name.spell(into);
    }

    pub fn eql(self: Zone, other: Zone) bool {
        return self.name.eql(other.name);
    }

    pub fn slice(self: *const Zone) []const u8 {
        return self.name.slice();
    }

    /// The zone's name and rule, for turning the clock's UTC into what a
    /// wall shows.
    pub fn place(self: Zone) tz.Place {
        return tz.placeFor(self.name.slice());
    }
};

/// Words a setting holds as they were written: a server's name, a program's,
/// an address. Kept in the value rather than pointed at, because a domain is
/// read into a value that outlives the file it came from, and bounded,
/// because a setting travels to the store whole in one message.
pub fn Text(comptime capacity: u8, comptime what: []const u8) type {
    return struct {
        bytes: [capacity]u8 = @splat(0),
        len: u8 = 0,

        const Self = @This();

        /// The longest value it takes, which the store's message has to
        /// carry beside its key.
        pub const LONGEST = capacity;
        pub const accepts = what;

        pub fn of(comptime text: []const u8) Self {
            if (text.len > capacity) @compileError("`" ++ text ++ "` is longer than the setting holds");
            var out = Self{ .len = text.len };
            @memcpy(out.bytes[0..text.len], text);
            return out;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..@min(self.len, capacity)];
        }

        pub fn isEmpty(self: Self) bool {
            return self.len == 0;
        }

        pub fn parse(text: []const u8) ?Self {
            const trimmed = str.trim(text);
            if (trimmed.len > capacity) return null;
            var out = Self{ .len = @intCast(trimmed.len) };
            @memcpy(out.bytes[0..trimmed.len], trimmed);
            return out;
        }

        pub fn spell(self: Self, into: *str.Builder) void {
            into.text(self.slice());
        }

        pub fn eql(self: Self, other: Self) bool {
            return std.mem.eql(u8, self.slice(), other.slice());
        }
    };
}

/// A server's name, as the file spells it.
pub const Host = Text(48, "a host name, or empty for none");

/// The name of a program, as the openers table and the shell know it.
/// Empty means nobody has chosen, and the first program willing to take the
/// family opens it.
pub const Program = Text(16, "a program's name, or empty for whichever will take it");

/// A page's address, written as it would be typed.
pub const Address = Text(80, "an address, or empty for none");

/// The browser's choices.
pub const Web = struct {
    /// The page the browser opens when it is started without an address, and
    /// the one its home key goes to. Empty opens nothing, and the browser
    /// waits for an address.
    homepage: Address = Address.of("https://lite.duckduckgo.com/lite/"),
    /// Whether a page's pictures are fetched and shown in it. Off, a page is
    /// its words, with a picture's description where the picture would be,
    /// which is quicker over a slow connection and lighter on memory.
    images: bool = true,
    /// Whether the browser asks sites for the version of a page made for
    /// small screens and slow connections. It says so with every request,
    /// and goes on to the version a page names as its alternate for a window
    /// as wide as the column it sets words in, which is how a page names its
    /// version for small screens. A site whose version sends the browser on to
    /// another site is not gone on to again while the browser runs. Off, it
    /// asks for pages without saying either.
    mobile: bool = true,
    /// Whether a page is drawn as its stylesheets ask, as far as a column of
    /// text can be: what they hide is left out, and its words and grounds are
    /// in its own colours, brought onto the theme. Off, a page is its words
    /// in the theme's colours, which is quicker, since its stylesheets are
    /// not fetched.
    styles: bool = true,
    /// Whether pages are drawn light or dark: as the interface is, or light
    /// or dark whatever it is. Sites are told which, and so are a page's
    /// stylesheets, and a page that comes in the other shade all the same
    /// has its own colours turned over to sit in this one.
    theme: Shade = .auto,
    /// Whether the browser keeps away from the sites on its blocklist: those
    /// that serve ads, and those that count and follow the people reading.
    /// On, a page's pictures and stylesheets from them are not fetched, and
    /// a page on one is not gone to. The list is fetched when the browser is
    /// built.
    ad_protection: bool = true,
    /// Whether a page's scripts are run. Off, a page reads as it was
    /// written, which is what a site that can do without them sends for a
    /// browser that does not run any, and a page comes sooner for it. On,
    /// what a script makes of a page is what is drawn, under bounds on how
    /// much it may hold and how long it may run.
    scripts: bool = true,
};

/// Light or dark, or as the interface is.
pub const Shade = enum { auto, light, dark };

/// Which program opens what. One key per family a program can be chosen
/// for; unset means the first that will take it, which is what a machine
/// carrying one viewer wants without being told.
pub const Open = struct {
    picture: Program = .{},
    text: Program = .{},
    audio: Program = .{},
    video: Program = .{},
    archive: Program = .{},
    document: Program = .{},
    font: Program = .{},
};

/// Network interface configuration, as four slots rather than fixed roles:
/// a machine may carry several wired ports, so each slot names which
/// interface it binds through a matcher, and the most specific claim wins.
/// `if0` matching any ethernet with DHCP is the zero-configuration story;
/// `if1` matches the radio and starts enabled, which with no network
/// configured to join means scanning and nothing more. Keys are flat
/// because the store's grammar is `domain.key`; the slot view below
/// rebuilds the grouping.
pub const NET_SLOTS = 4;

/// What the machine is, rather than what one interface is. These keys
/// have no slot prefix because there is one of each per machine.
pub const NetMachine = struct {
    /// The name the machine answers to wherever it has to give one. Unset
    /// takes the name derived from the first interface's own address,
    /// which is stable across boots and different on every machine.
    hostname: hostname.Hostname = .{},
};

pub const NetSlot = struct {
    /// Which interface: "ether", "wifi", a driver name as `net` prints it,
    /// or a bus location like "03:00.0". Empty leaves the slot unused.
    match: ifmatch.Match = .none,
    enabled: bool = false,
    /// Whether traffic with no route of its own should leave by this
    /// interface. A wish rather than a rule: an interface that is down or
    /// has no address cannot carry it, and one that can takes it instead
    /// until this one is able again. Unset on every slot leaves the
    /// machine to choose, which it does in slot order.
    default: bool = false,
    /// Unset asks DHCP; "a.b.c.d/nn" claims the address statically.
    address: ?ipv4.Cidr = null,
    gateway: ?ipv4.Address = null,
    /// Up to two, comma separated. Unset defers to the DHCP offer.
    dns: ipv4.Pair = .{},
    /// The network a radio joins. Unset leaves it idle, which is what a
    /// wired slot always is.
    ssid: wifi.Ssid = .{},
    /// What it joins with: nothing, a passphrase, or the derived key,
    /// which is the one to write into an image somebody may read.
    psk: wifi.Psk = .none,
    /// Hold the radio on one channel instead of sweeping the band.
    ///
    /// Zero sweeps, which is what finding out what is in earshot needs. A
    /// number holds it there, which is for a person who knows where their
    /// network is: a sweep gives each channel a fifth of a second, so a
    /// beacon every tenth of a second is heard once or twice a pass, and
    /// holding still hears them all.
    channel: u8 = 0,
    /// Which channel plan the radio obeys.
    regdomain: wifi.Regulatory = .conservative,
    /// What it transmits at, when the plan's own ceiling does not reach.
    txpower: wifi.TxPower = .regulatory,

    // The changes a person makes to a slot, here once so the command, the
    // Settings pane and the bar's menu give a verb one meaning.

    /// Clear any static claim: DHCP asks.
    pub fn askDhcp(self: *NetSlot) void {
        self.enabled = true;
        self.address = null;
        self.gateway = null;
    }

    /// Claim an address; the gateway and the servers may be unset.
    pub fn claimStatic(self: *NetSlot, address: ipv4.Cidr, gateway: ?ipv4.Address, dns: ipv4.Pair) void {
        self.enabled = true;
        self.address = address;
        self.gateway = gateway;
        self.dns = dns;
    }

    /// Join a network: its name, and the secret, which is none for an open
    /// network. The interface is enabled with it.
    pub fn join(self: *NetSlot, ssid: wifi.Ssid, psk: wifi.Psk) void {
        self.enabled = true;
        self.ssid = ssid;
        self.psk = psk;
    }

    /// Forget the network a radio was told to join; the rest stays.
    pub fn forget(self: *NetSlot) void {
        self.ssid = .{};
        self.psk = .none;
    }
};

pub const Net = NetSchema();

/// The flat field set, generated from the slot shape so the two cannot
/// drift: `if0_match`, `if0_enabled` and so on, one group per slot.
fn NetSchema() type {
    // Every field's name is built at compile time, and there are enough of
    // them now that the default allowance runs out partway through.
    @setEvalBranchQuota(40_000);
    const machine = @typeInfo(NetMachine).@"struct";
    const per_slot = @typeInfo(NetSlot).@"struct";
    const total = machine.field_names.len + NET_SLOTS * per_slot.field_names.len;
    var names: [total][:0]const u8 = undefined;
    var types: [total]type = undefined;
    var attrs: [total]std.lang.Type.Struct.FieldAttributes = undefined;

    for (machine.field_names, machine.field_types, 0..) |name, FieldType, i| {
        const default: FieldType = .{};
        names[i] = name;
        types[i] = FieldType;
        attrs[i] = .{ .default_value_ptr = &default };
    }

    for (0..NET_SLOTS) |slot| {
        for (per_slot.field_names, per_slot.field_types, 0..) |name, FieldType, i| {
            const default: FieldType = switch (@as(std.meta.FieldEnum(NetSlot), @fromBackingInt(@intCast(i)))) {
                .match => switch (slot) {
                    0 => .{ .class = .ether },
                    1 => .{ .class = .wifi },
                    else => .none,
                },
                // Slot 0 is the wired zero-configuration story; slot 1 is
                // the radio, and starts enabled too now that a driver
                // exists to raise it, scanning being all it does with
                // nothing configured to join. The spares stay off until a
                // machine claims one.
                .enabled => switch (slot) {
                    0, 1 => true,
                    else => false,
                },
                // Sweeping, because a machine that has not been told where
                // its network is has to look for it.
                .channel => 0,
                // Nothing is preferred out of the box: the machine picks,
                // and it picks by slot order, which puts the wired slot
                // first without anyone having to say so.
                .default => false,
                // A union has no empty literal, so the cases that are one
                // name the state they start in.
                .psk => .none,
                .regdomain => .conservative,
                .txpower => .regulatory,
                // Nothing chosen, for a field that may be left so, and the
                // type's own empty value for the rest.
                else => if (@typeInfo(FieldType) == .optional) null else .{},
            };
            const at = machine.field_names.len + slot * per_slot.field_names.len + i;
            names[at] = std.fmt.comptimePrint("if{d}_{s}", .{ slot, name });
            types[at] = FieldType;
            attrs[at] = .{ .default_value_ptr = &default };
        }
    }

    const frozen_names = names;
    const frozen_types = types;
    const frozen_attrs = attrs;
    return @Struct(.auto, null, &frozen_names, &frozen_types, &frozen_attrs);
}

/// One slot's fields as one value, so a reader handles every slot with the
/// same code and the flat schema stays a storage detail.
pub fn netSlot(cfg: Net, comptime slot: usize) NetSlot {
    @setEvalBranchQuota(40_000);
    const prefix = std.fmt.comptimePrint("if{d}_", .{slot});
    var out: NetSlot = undefined;
    inline for (@typeInfo(NetSlot).@"struct".field_names) |field_name| {
        @field(out, field_name) = @field(cfg, prefix ++ field_name);
    }
    return out;
}

/// The machine's own keys, which belong to no slot.
pub fn netMachine(cfg: Net) NetMachine {
    var out: NetMachine = undefined;
    inline for (@typeInfo(NetMachine).@"struct".field_names) |field_name| {
        @field(out, field_name) = @field(cfg, field_name);
    }
    return out;
}

/// Write one slot's fields back into the flat schema.
pub fn setNetSlot(cfg: *Net, comptime slot: usize, value: NetSlot) void {
    @setEvalBranchQuota(40_000);
    const prefix = std.fmt.comptimePrint("if{d}_", .{slot});
    inline for (@typeInfo(NetSlot).@"struct".field_names) |field_name| {
        @field(cfg, prefix ++ field_name) = @field(value, field_name);
    }
}

/// The person using the machine. Not a login: a name for the interface to
/// show and for files to carry as their author.
pub const User = struct {
    name: PersonName = .{},
};

pub const PersonName = Text(32, "a name of up to 32 characters");

/// Where the machine's own account of itself goes.
///
/// This machine has no serial port of its own, which is the single
/// constraint that most shapes how it is debugged: what it says is read
/// off a photograph of the screen, or out of the record afterwards.
/// A USB serial adapter gives it one, and naming the port here is what
/// sends the record down it from the moment the bus finds the adapter.
pub const Log = struct {
    /// Which serial port the record goes out of, by the name `ser` lists
    /// it under. Empty sends it nowhere, which is the default: a machine
    /// with nothing plugged in should not be hunting for a port.
    console: Port = Port.of(""),
};

/// A serial port's name, which is the kind and a number.
pub const Port = Text(8, "a serial port's name, as `ser` lists it");

pub const Domains = struct {
    input: Input = .{},
    log: Log = .{},
    wm: Wm = .{},
    net: Net = .{},
    power: Power = .{},
    time: Time = .{},
    user: User = .{},
    open: Open = .{},
    web: Web = .{},
};

/// The most a settings file may hold.
///
/// Read in one go into a buffer of this size, because a settings service on a
/// machine with this much memory should not stream a file it can hold. What
/// matters is that a file past it loses its tail without saying so, which is
/// a setting that reads as its default and cannot be told from one nobody
/// chose. The build measures the shipped files against this, so a file that
/// grew past it is a build that stops rather than a machine that quietly
/// forgets the end of its own configuration.
pub const FILE_MAX = 4096;

/// The longest one setting is: of every key, the key and the longest value
/// its own field accepts.
///
/// What it is for is the store's own message, which carries a key and its
/// value together. A message too small for this is a setting nobody can
/// write, which on a screen reads exactly like one that did not take.
pub const LONGEST_SETTING = blk: {
    var longest: usize = 0;
    for (@typeInfo(Domains).@"struct".field_names, @typeInfo(Domains).@"struct".field_types) |domain_name, DomainType| {
        for (@typeInfo(DomainType).@"struct".field_names, @typeInfo(DomainType).@"struct".field_types) |field_name, FieldType| {
            longest = @max(longest, domain_name.len + 1 + field_name.len + longestValue(FieldType));
        }
    }
    break :blk longest;
};

/// The longest value a field of type `T` takes. A type that says states its
/// own, as words do; every other is taken to be as long as a network key
/// written out, which is the longest spelling any of them has and the form
/// this system tells people to prefer over a passphrase.
fn longestValue(comptime T: type) usize {
    if (@typeInfo(T) == .@"struct" and @hasDecl(T, "LONGEST")) return T.LONGEST;
    return wifi.Psk.KEY_BYTES * 2;
}

/// Every domain's name, in declaration order. Derived rather than listed,
/// so a domain added above is one this knows about.
pub const DOMAIN_NAMES = names: {
    const names = @typeInfo(Domains).@"struct".field_names;
    var out: [names.len][]const u8 = undefined;
    for (names, 0..) |name, i| out[i] = name;
    const frozen = out;
    break :names frozen;
};

test "a time zone is taken only by a name the zone table has" {
    const testing = std.testing;
    try testing.expectEqualStrings("Europe/Brussels", Zone.parse(" Europe/Brussels ").?.slice());
    try testing.expectEqualStrings("UTC", Zone.parse("UTC").?.slice());
    try testing.expect(Zone.parse("Europe/Atlantis") == null);
    try testing.expect(Zone.parse("") == null);
    try testing.expectEqualStrings("UTC", (Zone{}).slice());
    try testing.expectEqual(@as(i32, 3600), Zone.parse("Europe/Brussels").?.place().rule.at(0).east);
}

test "a layout given up becomes the one Super+Space switches back to" {
    var input = Input{ .keymap = .us_intl, .previous = .us_intl };
    const before = input;
    input.keymap = .de;
    input.settle(before);
    try std.testing.expectEqual(Keymap.us_intl, input.previous);

    // A change elsewhere in the domain leaves it.
    const again = input;
    input.settle(again);
    try std.testing.expectEqual(Keymap.us_intl, input.previous);
}

test "a name is taken up to 32 characters, and refused past them" {
    const testing = std.testing;
    try testing.expectEqualStrings("Alex", PersonName.parse(" Alex ").?.slice());
    const full: [32]u8 = @splat('x');
    const over: [33]u8 = @splat('x');
    try testing.expect(PersonName.parse(&full) != null);
    try testing.expect(PersonName.parse(&over) == null);
    try testing.expect((Domains{}).user.name.isEmpty());
    try testing.expect((Domains{}).wm.setup);
}
