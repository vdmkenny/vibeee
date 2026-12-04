//! One page, or one picture on a page, coming over the network: reaching the
//! site, asking for it, and taking the answer as it arrives.
//!
//! Driven from outside rather than running on its own: `advance` takes the
//! next step and says what to wait on before the one after, and a window and
//! a shell each wait in their own way. Reaching a site blocks, because a TLS
//! handshake is several round trips and there is no half of one to come
//! back to; every step after it takes what has arrived and returns. So a
//! window paints "connecting" before it takes the step that blocks, and
//! stays drawn while a page arrives a piece at a time.
//!
//! The connection an answer came on is kept where the site keeps it, and the
//! next request to the same site is sent on it: reaching the site and sealing
//! the connection is the step that blocks, and a page's stylesheets and its
//! pictures need it once rather than once each.
//!
//! A site on the blocklist a fetch is given is not reached at all: the
//! request to one, a redirect to one included, fails before anything is
//! sent.
//!
//! The cookie jar a fetch is given goes with it: what the jar holds for a
//! site goes out with each request, and what the site sets comes back into
//! the jar as each answer arrives, before a redirect is followed, so the
//! next request has what the last answer set.

const std = @import("std");
const proto = @import("proto");
const sys = @import("sys");
const ulib = @import("ulib");
const Bounded = @import("lib").bounded.Bounded;

const blocklist_mod = @import("blocklist.zig");
const cookie = @import("cookie.zig");
const http = @import("http.zig");
const url = @import("url.zig");

const Wire = ulib.wire.Wire;

/// The most a page may be.
///
/// Four megabytes covers an article with its scripts and stylesheets written
/// into it, which is most of what an ordinary page weighs now. Past it the
/// page is refused rather than cut: half a document parses into a tree that
/// is wrong in ways nothing downstream can see.
pub const PAGE_MAX = 4 * 1024 * 1024;

/// The most a picture's file may be. A picture made for a page is a few
/// hundred kilobytes; one past this was made for printing rather than for
/// reading beside words.
pub const PICTURE_MAX = 1024 * 1024;

/// The most one stylesheet may be. A site's whole look is a few hundred
/// kilobytes; a bundle past a megabyte is left out rather than read.
pub const SHEET_MAX = 1024 * 1024;

/// The most one script may be. A page's own script is a few kilobytes and a
/// framework a few hundred, and a mainstream site's main bundle a megabyte
/// and a half; one past this is left out rather than read.
pub const SCRIPT_MAX = 4 * 1024 * 1024;

/// The most an answer may be, for what was asked.
fn limitOf(wanted: http.Wanted) usize {
    return switch (wanted) {
        .page => PAGE_MAX,
        .style => SHEET_MAX,
        .script => SCRIPT_MAX,
        .picture => PICTURE_MAX,
    };
}

/// A connection kept after an answer, and where it goes.
const Kept = struct {
    wire: Wire,
    scheme: url.Scheme,
    host: Bounded(u8, HOST_MAX) = .{},
    port: u16,

    fn goesTo(self: *const Kept, where: url.Url) bool {
        return self.scheme == where.scheme and self.port == where.port and
            std.ascii.eqlIgnoreCase(self.host.slice(), where.host);
    }
};

/// The longest a host's name can be.
const HOST_MAX = 255;

/// How many connections the fetches may hold between them at once, open or
/// kept: the network service's share for one process. A kept connection
/// gives way to one that is needed now.
const HELD_MAX = proto.net.SOCKETS_PER_PROCESS;

/// The connections kept after answers, for the next request to the same
/// site from any fetch: reaching a site and sealing the connection is the
/// step that blocks, and a site is reached once for a page rather than once
/// for each thing on it.
///
/// As many to a site as there is room for, the oldest giving way: a page's
/// stylesheets, scripts and pictures are asked for several at a time and
/// mostly come from where the page came, so keeping one connection a site
/// would have every ask but the first reach the site again.
var pool: Bounded(Kept, HELD_MAX) = .{};

/// How many connections the fetches hold between them, open or kept.
var held: usize = 0;

/// Reach `where` on a new connection. Where the service would grant no
/// socket for it, the oldest kept connection is let go first: what is
/// needed now comes before what might be needed next.
fn openWire(where: url.Url, kind: ulib.wire.Kind) ulib.wire.Error!Wire {
    while (held >= HELD_MAX and !pool.isEmpty()) dropKept(0);
    const wire = try ulib.wire.open(where.host, where.port, kind);
    held += 1;
    return wire;
}

/// Close a connection, which gives its socket back.
fn drop(wire: Wire) void {
    wire.close();
    held -= 1;
}

/// Close the kept connection at `index` and forget it.
fn dropKept(index: usize) void {
    drop(pool.slice()[index].wire);
    pool.remove(index);
}

/// The kept connection that goes to `where`, taken out of the pool.
fn takeFromPool(where: url.Url) ?Kept {
    for (pool.slice(), 0..) |kept, index| {
        if (!kept.goesTo(where)) continue;
        const taken = kept;
        pool.remove(index);
        return taken;
    }
    return null;
}

/// Keep a connection, in place of the oldest where there is no more room.
fn putInPool(kept: Kept) void {
    if (pool.isFull()) dropKept(0);
    pool.append(kept) catch drop(kept.wire);
}

/// How many times one request may be sent on to somewhere else.
const REDIRECTS_MAX = 5;

/// How long a site may say nothing before the fetch gives up on it.
pub const STALL_US: u64 = 30 * std.time.us_per_s;

/// Every way a page can fail to arrive: the connection's own, the
/// protocol's, and these.
pub const Failure = ulib.wire.Error || http.Error || error{
    /// Not an address this browser can ask a site for.
    BadAddress,
    /// Sent on somewhere else more times than a page should need.
    RedirectLoop,
    /// The site said nothing for too long.
    Stalled,
    /// The site is on the blocklist, and so was not reached.
    Blocked,
};

pub const State = union(enum) {
    idle,
    /// The site is to be reached at the next step, which blocks.
    connecting,
    /// Asked, and taking what arrives.
    receiving,
    done,
    failed: Failure,
};

/// What a fetch waits on before its next step.
pub const Wait = union(enum) {
    /// Nothing: the next step can be taken now, and it is the one that
    /// blocks.
    none,
    /// The site, by this handle: a piece arriving, or the connection ending.
    site: u32,
    /// Nothing ever again: the fetch is over, done or failed.
    over,
};

pub const Fetch = struct {
    /// What is asked of the site: a page, a stylesheet or a picture, which
    /// says what the site is told the browser takes and how large its answer
    /// may be, and what the request says of the browser besides.
    asking: http.Asking = .{},
    /// The sites not to be reached, where there are any.
    blocklist: ?blocklist_mod.Blocklist = null,
    /// The cookies that go with each request and come back with each
    /// answer, where the browser keeps any.
    jar: ?*cookie.Jar = null,
    state: State = .idle,
    /// Where the page is: the address asked for, or after a redirect the one
    /// it was sent on to.
    target: url.Address = .{},

    wire: ?Wire = null,
    /// Whether the connection in use is one kept from an earlier answer.
    reused: bool = false,
    response: http.Response = .{},
    body: http.Body = .{ .limit = PAGE_MAX },
    redirects: u8 = 0,
    /// What the request carries, taken from `asking` when the fetch begins
    /// and kept until it ends: a 307 or 308 sends it on to the new address.
    carrying: ?http.Payload = null,

    /// When the fetch began, and when the site last said anything.
    started_us: u64 = 0,
    /// When the site was reached: the connection open and sealed, or a
    /// kept one taken up; and how long each step of reaching it took where
    /// a connection was opened.
    reached_us: u64 = 0,
    reach: ulib.wire.Reach = .{},
    heard_us: u64 = 0,

    pub fn address(self: *const Fetch) []const u8 {
        return self.target.slice();
    }

    /// The host being reached, for saying so.
    pub fn host(self: *const Fetch) []const u8 {
        const where = url.parse(self.address()) orelse return self.address();
        return where.host;
    }

    /// Whether a page is on its way.
    pub fn busy(self: *const Fetch) bool {
        return self.state == .connecting or self.state == .receiving;
    }

    /// What to sleep on while a page is arriving: the site's news, by this
    /// handle. Nothing while there is nothing to wait for that way.
    pub fn handle(self: *const Fetch) ?u32 {
        if (self.state != .receiving) return null;
        return (self.wire orelse return null).waitHandle();
    }

    /// Whether the site at `where` is on the blocklist.
    pub fn refuses(self: *const Fetch, where: url.Url) bool {
        const list = self.blocklist orelse return false;
        return list.blocks(where.host);
    }

    /// Begin fetching `target`. Nothing is sent until the first step.
    pub fn begin(self: *Fetch, gpa: std.mem.Allocator, target: []const u8) void {
        self.redirects = 0;
        self.started_us = sys.clockMicros();
        // What was carried is the caller's for this fetch only. A fetch
        // begun again without being given it again asks by GET.
        self.carrying = self.asking.sent;
        self.asking.sent = null;
        self.aim(gpa, target);
    }

    /// Take the next step, and say what to wait on before the one after.
    pub fn advance(self: *Fetch, gpa: std.mem.Allocator) Wait {
        switch (self.state) {
            .connecting => self.connect(gpa),
            .receiving => {
                self.pump(gpa);
                self.stall(sys.clockMicros());
            },
            .idle, .done, .failed => {},
        }
        return switch (self.state) {
            .connecting => .none,
            .receiving => .{ .site = self.wire.?.waitHandle() },
            .idle, .done, .failed => .over,
        };
    }

    /// Let go of the answer and of the connection it came on, but not of a
    /// connection kept for the next request: what is done with a fetch that
    /// another is to follow.
    pub fn release(self: *Fetch, gpa: std.mem.Allocator) void {
        self.carrying = null;
        self.reset(gpa);
        self.state = .idle;
    }

    /// Stop, and give back everything held.
    pub fn cancel(self: *Fetch, gpa: std.mem.Allocator) void {
        self.release(gpa);
    }

    /// How much of the body has arrived, and how much there will be where
    /// the site said.
    pub fn received(self: *const Fetch) usize {
        return self.body.bytes.items.len;
    }

    pub fn expected(self: *const Fetch) ?u64 {
        return self.response.total;
    }

    /// Point at `target`, keeping the count of redirects that led here.
    fn aim(self: *Fetch, gpa: std.mem.Allocator, target: []const u8) void {
        self.reset(gpa);
        self.state = if (self.target.set(target)) .connecting else .{ .failed = error.BadAddress };
    }

    /// Let go of the connection and of whatever arrived on it.
    fn reset(self: *Fetch, gpa: std.mem.Allocator) void {
        self.closeWire();
        self.body.deinit(gpa);
        self.body = .{ .limit = limitOf(self.asking.wanted) };
        self.response = .{};
    }

    /// Reach the site and ask for the page. Blocks for as long as reaching
    /// it takes, which on a connection kept from the last answer is no time.
    fn connect(self: *Fetch, gpa: std.mem.Allocator) void {
        const where = url.parse(self.address()) orelse return self.fail(error.BadAddress);
        const kind: ulib.wire.Kind = switch (where.scheme) {
            .http => .plain,
            .https => .secure,
            .file => return self.fail(error.BadAddress),
        };
        if (self.refuses(where)) return self.fail(error.Blocked);
        self.reused = false;
        self.reach = .{};
        // A POST goes on a connection of its own. A kept one the site has
        // closed is found out only by sending, and a request that is not
        // idempotent must not be sent again without asking (RFC 9112 9.3.1).
        const kept = if (self.carrying == null) self.takeKept(where) else null;
        const wire = if (kept) |taken| taken else opened: {
            const opened = openWire(where, kind) catch |err| return self.fail(err);
            self.reach = ulib.wire.last_reach;
            break :opened opened;
        };
        self.wire = wire;
        self.reached_us = sys.clockMicros();

        var stack: [http.REQUEST_MAX]u8 = undefined;
        // A POST carries its body behind its head, which is more than a
        // request has room for here, so one that sends any is put together
        // in the heap and let go as soon as it is on the wire.
        const heap = if (self.carrying) |sent| gpa.alloc(u8, stack.len + sent.bytes.len) catch return self.fail(error.OutOfMemory) else null;
        defer if (heap) |room| gpa.free(room);
        var asking = self.asking;
        asking.jar = self.jar;
        asking.sent = self.carrying;
        const request = http.request(heap orelse &stack, where, asking) orelse return self.fail(error.BadAddress);
        if (wire.send(request) != request.len) return self.failOrRetry(error.Unreachable);

        self.state = .receiving;
        self.heard_us = sys.clockMicros();
    }

    /// The connection kept from the last answer, where it goes to `where`
    /// and the site has not closed it since. One that does not is closed.
    fn takeKept(self: *Fetch, where: url.Url) ?Wire {
        const kept = takeFromPool(where) orelse return null;
        if (kept.wire.finished()) {
            drop(kept.wire);
            return null;
        }
        self.reused = true;
        return kept.wire;
    }

    /// Take whatever has arrived.
    fn pump(self: *Fetch, gpa: std.mem.Allocator) void {
        const wire = self.wire orelse return;
        var chunk: [4096]u8 = undefined;
        while (self.state == .receiving) {
            switch (wire.recv(&chunk)) {
                .got => |n| {
                    self.heard_us = sys.clockMicros();
                    self.response.feed(gpa, chunk[0..n], &self.body) catch |err| return self.fail(err);
                    if (self.response.phase == .done) self.arrived(gpa);
                },
                .quiet => return,
                .done => {
                    self.response.finish() catch |err| return self.failOrRetry(err);
                    self.arrived(gpa);
                },
            }
        }
    }

    /// Give up on a site that has gone quiet.
    /// How long until this fetch counts the site as gone quiet, for a window
    /// that would otherwise sleep past the moment it does. Nothing where
    /// nothing is on its way.
    pub fn quietIn(self: *const Fetch) ?u64 {
        if (self.state != .receiving) return null;
        return STALL_US -| (sys.clockMicros() -| self.heard_us);
    }

    fn stall(self: *Fetch, now_us: u64) void {
        if (self.state == .receiving and now_us -| self.heard_us >= STALL_US) self.fail(error.Stalled);
    }

    /// The answer is complete: the page, or somewhere else to ask. What the
    /// site set goes into the jar first, so a redirect is followed with it.
    fn arrived(self: *Fetch, gpa: std.mem.Allocator) void {
        const base = url.parse(self.address()) orelse return self.fail(error.BadAddress);
        if (self.jar) |jar| jar.takeHead(gpa, base, self.response.head.slice());
        if (!self.response.redirects()) {
            self.keep();
            self.carrying = null;
            self.state = .done;
            return;
        }
        if (self.redirects == REDIRECTS_MAX) return self.fail(error.RedirectLoop);

        var next: [url.ADDRESS_MAX]u8 = undefined;
        const target = url.resolve(base, self.response.location().?, &next) orelse return self.fail(error.BadAddress);
        self.redirects += 1;
        if (!self.response.keepsRequest()) self.carrying = null;
        self.aim(gpa, target);
    }

    /// A kept connection the site closed while it waited fails before any of
    /// the answer comes back. The request is sent again on a new connection,
    /// once; anything else is the fetch failing.
    fn failOrRetry(self: *Fetch, why: Failure) void {
        if (!self.reused or !self.response.head.isEmpty()) return self.fail(why);
        self.closeWire();
        self.reused = false;
        self.state = .connecting;
    }

    /// Keep the connection the answer came on for the next request, where
    /// the answer said it would be kept, and close it otherwise.
    fn keep(self: *Fetch) void {
        const wire = self.wire orelse return;
        self.wire = null;
        const where = url.parse(self.address()) orelse return drop(wire);
        if (!self.response.reusable() or wire.finished()) return drop(wire);
        var kept = Kept{ .wire = wire, .scheme = where.scheme, .port = where.port };
        if (!kept.host.set(where.host)) return drop(wire);
        putInPool(kept);
    }

    fn fail(self: *Fetch, why: Failure) void {
        self.carrying = null;
        self.closeWire();
        self.state = .{ .failed = why };
    }

    fn closeWire(self: *Fetch) void {
        if (self.wire) |wire| drop(wire);
        self.wire = null;
    }
};
