//! A TLS connection, over a socket the network service granted.
//!
//! One implementation for every program that needs one. The protocol itself
//! is `std.crypto.tls`, which ships with the compiler and is the only part of
//! this that must be exactly right; what is here is the two ends of it: bytes
//! to and from a socket underneath, and the authorities to check the server
//! against above.
//!
//! The authorities are read from `/share/ca.store`, decoded at image build
//! from the vendored bundle. A program opens them once and connects as often
//! as it likes.
//!
//! Connecting blocks: the handshake is several round trips and there is no
//! way to have half of one. A program that must stay answering while it
//! connects does so on its own account. Reading does not block: a read
//! answers with what has arrived, and the socket's own event says when to
//! come back for more.

const std = @import("std");
const sys = @import("sys");
const lib = @import("lib");

const castore = lib.castore;
const file = @import("file.zig");
const sock = @import("sock.zig");

const Certificate = std.crypto.Certificate;
const tls = std.crypto.tls;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;

/// Where the authorities live in the image.
/// How long a connection may take nothing of what is written to it, or send
/// nothing of what is expected of it, before it is counted gone. A peer that
/// has stopped answering must not hold the program talking to it: the read
/// or the write fails, the connection ends, and the caller gets its turn
/// back to say so and to try elsewhere.
pub const QUIET_MAX_US: u64 = 15 * std.time.us_per_s;

pub const STORE = "/share/ca.store";

/// The most a store may come to. Well past the vendored one, and a bound on
/// what a file is allowed to make this program read.
pub const STORE_MAX = 1 << 20;

/// What one connection holds either side of the cipher.
///
/// Twice the largest record rather than exactly one. The protocol asks its
/// reader to hold a whole record contiguously at any moment, and a buffer of
/// exactly one record cannot do that while it still has the tail of the last
/// one in it: what a server sends in one go is several records, and they do
/// not arrive aligned to anything.
const BUFFER = 2 * tls.max_ciphertext_record_len;

/// How many random bytes a handshake is seeded with, which the caller draws:
/// a connection cannot draw its own and stay a value.
pub const SEED = tls.Client.Options.entropy_len;

pub const Error = error{
    /// The authorities could not be read.
    NoAuthorities,
    /// The server could not be reached at all.
    Unreachable,
    /// The server was reached and the handshake failed: a certificate that
    /// does not check out, a name it was not issued for, a version neither
    /// side speaks.
    Refused,
    /// The clock is not set, so a certificate's dates mean nothing.
    NoClock,
    /// The machine could not offer unpredictable bytes to seal with.
    NoRandomness,
    OutOfMemory,
};

/// The authorities every connection is checked against.
///
/// Read once per program: parsing a hundred and twenty certificates is real
/// work on this machine, and it is the same answer every time.
pub const Roots = struct {
    bundle: Certificate.Bundle = .empty,
    /// Held while a handshake checks a server against the bundle. The
    /// protocol takes it on every connection, so it has to be a real lock.
    lock: std.Io.RwLock = .init,
    /// Authorities the store held that this build could not make sense of.
    /// Worth knowing: a host refused for want of a root is otherwise
    /// indistinguishable from one refused on its own merits.
    skipped: usize = 0,

    /// Read the store and index it. `now` is seconds since the epoch, which
    /// decides which authorities have expired.
    pub fn open(gpa: std.mem.Allocator, now: i64) Error!Roots {
        const bytes = file.readAlloc(gpa, STORE, STORE_MAX) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoFile, error.TooBig, error.Unreadable => error.NoAuthorities,
        };
        defer gpa.free(bytes);
        if (bytes.len == 0) return error.NoAuthorities;

        const store = castore.read(bytes) catch return error.NoAuthorities;

        var roots: Roots = .{};
        errdefer roots.deinit(gpa);

        // Room for every certificate before the first is parsed. Each parsed
        // one leaves the map holding a key that describes where in `bytes` it
        // sits, and the map reads those bytes again whenever it grows: a
        // buffer that moved under them is a lookup into memory that was
        // handed back. The standard library's own reader reserves for the
        // whole file first for the same reason.
        var total: usize = 0;
        for (0..store.count()) |index| total += store.at(index).len;
        roots.bundle.bytes.ensureTotalCapacity(gpa, total) catch return error.OutOfMemory;

        for (0..store.count()) |index| {
            const der = store.at(index);
            const at: u32 = @intCast(roots.bundle.bytes.items.len);
            roots.bundle.bytes.appendSliceAssumeCapacity(der);
            // An authority this build cannot make sense of is one it will not
            // vouch for, and one such certificate is not a reason to trust
            // nothing. Running out of memory is not that: a store half read
            // because the heap was tight would refuse hosts it should accept,
            // and say nothing about why.
            roots.bundle.parseCert(gpa, at, now) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    roots.bundle.bytes.items.len = at;
                    roots.skipped += 1;
                },
            };
        }
        if (roots.bundle.map.count() == 0) return error.NoAuthorities;
        return roots;
    }

    pub fn deinit(self: *Roots, gpa: std.mem.Allocator) void {
        self.bundle.deinit(gpa);
        self.* = .{};
    }

    pub fn count(self: *const Roots) usize {
        return self.bundle.map.count();
    }
};

/// What the protocol called the last handshake that failed. A connection that
/// did not happen has nowhere of its own to say why.
pub var last_failure: []const u8 = "";

/// A connection. Held by pointer for its whole life: the protocol's own
/// reader and writer point back into it.
pub const Stream = struct {
    socket: sock.Sock,
    client: tls.Client,

    /// The ciphertext either way, and the plaintext the protocol hands over.
    from_socket: SocketReader,
    to_socket: SocketWriter,
    input: [BUFFER]u8,
    output: [BUFFER]u8,
    plain_in: [BUFFER]u8,
    plain_out: [BUFFER]u8,

    /// Whether this stream is finished, and why. Set the first time a read or
    /// a write said so, and kept: a finished stream stays finished.
    ending: ?Ending = null,

    /// Open a connection to `host` at `addr`. The name is what the
    /// certificate is checked against, so it is the name that was asked for
    /// rather than the address it resolved to.
    pub fn connect(
        gpa: std.mem.Allocator,
        roots: *Roots,
        addr: u32,
        port: u16,
        host: []const u8,
        now: i64,
    ) Error!*Stream {
        if (now <= 0) return error.NoClock;

        // Drawn from the machine's own pool rather than made up here: a
        // handshake seeded from a clock every program can read is a handshake
        // somebody else can follow. Refuse outright when the pool says it has
        // heard too little, because that is exactly the secret this protects.
        var seed: [SEED]u8 = undefined;
        if (!sys.random(&seed)) return error.NoRandomness;

        const self = gpa.create(Stream) catch return error.OutOfMemory;
        errdefer gpa.destroy(self);

        self.ending = null;
        self.socket = sock.Sock.connect(addr, port) catch return error.Unreachable;
        errdefer self.socket.close();

        self.from_socket = .{
            .socket = &self.socket,
            .interface = .{
                .vtable = &SocketReader.vtable,
                .buffer = &self.input,
                .seek = 0,
                .end = 0,
            },
        };
        self.to_socket = .{
            .socket = &self.socket,
            .interface = .{
                .vtable = &SocketWriter.vtable,
                .buffer = &self.output,
                .end = 0,
            },
        };

        self.client = tls.Client.init(&self.from_socket.interface, &self.to_socket.interface, .{
            .host = .{ .explicit = serverName(host) },
            // The lock only asks `io` for anything when another thread holds
            // it, and nothing else in the program does. `failing` is the Io
            // that offers nothing, so a wait that cannot happen is still
            // defined.
            .ca = .{ .bundle = .{
                .gpa = gpa,
                .io = std.Io.failing,
                .lock = &roots.lock,
                .bundle = &roots.bundle,
            } },
            .read_buffer = &self.plain_in,
            .write_buffer = &self.plain_out,
            .entropy = &seed,
            .realtime_now = .{ .nanoseconds = now * std.time.ns_per_s },
        }) catch |err| {
            last_failure = @errorName(err);
            return error.Refused;
        };

        return self;
    }

    /// What a read came to.
    ///
    /// Three answers rather than one number, because a caller has to tell
    /// them apart: nothing yet is a connection to come back to, and the
    /// other two are not. A stream that folded every failure into zero bytes
    /// would leave a window drawing a conversation that had already ended.
    pub const Read = union(enum) {
        /// This much arrived.
        got: usize,
        /// Nothing right now. The connection stands.
        quiet,
        /// Over, for this reason. Nothing more will arrive.
        done: Ending,
    };

    pub const Ending = enum {
        /// The peer said goodbye the way the protocol asks.
        closed,
        /// It stopped without saying so.
        cut,
        /// The protocol refused what arrived: a record that would not
        /// decrypt, an alert, a peer breaking its own rules.
        broken,

        pub fn spell(self: Ending) []const u8 {
            return switch (self) {
                .closed => "the connection closed",
                .cut => "the connection was cut",
                .broken => "the sealed connection failed",
            };
        }
    };

    /// As much as `into` holds, without waiting.
    ///
    /// The protocol takes a record at a time, and for one it has only part
    /// of it asks the socket for the rest, which waits. So it is only asked
    /// once a whole record is here: what the socket holds is taken into the
    /// record buffer first, and a record still short of its length is left
    /// there for the next call. A record that decrypts to no text, a key
    /// update or a session ticket, is taken and the next one looked at.
    pub fn recv(self: *Stream, into: []u8) Read {
        if (self.ending) |why| return .{ .done = why };

        while (true) {
            // What has been decrypted goes first.
            const held = self.client.reader.buffered();
            if (held.len != 0) {
                const n = @min(held.len, into.len);
                @memcpy(into[0..n], held[0..n]);
                self.client.reader.toss(n);
                return .{ .got = n };
            }
            if (self.client.eof()) return .{ .done = self.finish(.closed) };

            self.from_socket.gather();
            if (!self.from_socket.holdsRecord()) {
                if (self.socket.state() == .closed) return .{ .done = self.finish(.cut) };
                return .quiet;
            }

            // One record, decrypted into the reader's buffer. Every way this
            // can fail is the protocol refusing what arrived: a record that
            // will not decrypt, an alert, a peer breaking its own rules. The
            // socket is not asked, since the whole record is already here.
            self.client.reader.fillMore() catch |err| switch (err) {
                error.EndOfStream => return .{ .done = self.finish(.closed) },
                error.ReadFailed => return .{ .done = self.finish(.broken) },
            };
        }
    }

    /// All of `bytes`, or none: a record half sent is a connection ended.
    pub fn send(self: *Stream, bytes: []const u8) bool {
        if (self.ending != null) return false;
        self.put(bytes) catch {
            _ = self.finish(.cut);
            return false;
        };
        return true;
    }

    /// Seal `bytes` into records and send them. Two flushes, because there
    /// are two buffers: the protocol's flush seals what it holds into the
    /// socket writer's buffer, and only that writer's own flush sends it.
    fn put(self: *Stream, bytes: []const u8) Writer.Error!void {
        try self.client.writer.writeAll(bytes);
        try self.client.writer.flush();
        try self.to_socket.interface.flush();
    }

    fn finish(self: *Stream, why: Ending) Ending {
        if (self.ending == null) self.ending = why;
        return self.ending.?;
    }

    /// The handle a wait set listens on for this connection's news.
    pub fn waitHandle(self: *const Stream) u32 {
        return self.socket.waitHandle();
    }

    pub fn close(self: *Stream, gpa: std.mem.Allocator) void {
        // The goodbye the protocol asks for. Sealing it leaves it in the
        // socket writer, as `put` explains, so that is flushed after.
        self.client.end() catch {};
        self.to_socket.interface.flush() catch {};
        self.socket.close();
        gpa.destroy(self);
    }
};

/// The five bytes in front of every record: what it carries, the version it
/// claims, and how long the rest is, big endian.
const RecordHeader = extern struct {
    content: u8,
    version: [2]u8,
    length: [2]u8,

    fn bodyLength(self: RecordHeader) u16 {
        return std.mem.readInt(u16, &self.length, .big);
    }
};

comptime {
    std.debug.assert(@sizeOf(RecordHeader) == tls.record_header_len);
}

/// Whether `held`, the unread ciphertext, starts with a whole record, so the
/// protocol can be handed one without asking the socket for the rest.
///
/// A record longer than the protocol allows counts as whole: the protocol
/// refuses it from the header alone, and a wait for the rest of it would
/// never end.
pub fn startsWithRecord(held: []const u8) bool {
    if (held.len < tls.record_header_len) return false;
    const header = std.mem.bytesToValue(RecordHeader, held[0..tls.record_header_len]);
    const length = header.bodyLength();
    if (length > tls.max_ciphertext_len) return true;
    return held.len >= tls.record_header_len + length;
}

/// The name sent in the handshake and checked against the certificate. A
/// fully qualified name written with its trailing dot is the same name, and
/// the server name is sent without it (RFC 6066 3); a certificate names it
/// without one too.
fn serverName(host: []const u8) []const u8 {
    return if (host.len > 1 and host[host.len - 1] == '.') host[0 .. host.len - 1] else host;
}

test "the server name goes without a trailing dot" {
    try std.testing.expectEqualStrings("example.com", serverName("example.com."));
    try std.testing.expectEqualStrings("example.com", serverName("example.com"));
    try std.testing.expectEqualStrings(".", serverName("."));
}

test "a record is whole once its header's length has arrived behind it" {
    const expect = std.testing.expect;
    // Application data, TLS 1.2 on the wire, three bytes long.
    const header = [_]u8{ 0x17, 0x03, 0x03, 0x00, 0x03 };

    try expect(!startsWithRecord(""));
    try expect(!startsWithRecord(header[0..4]));
    try expect(!startsWithRecord(&header));
    try expect(!startsWithRecord(&(header ++ [_]u8{ 1, 2 })));
    try expect(startsWithRecord(&(header ++ [_]u8{ 1, 2, 3 })));
    // What follows a whole record does not change the answer.
    try expect(startsWithRecord(&(header ++ [_]u8{ 1, 2, 3, 4, 5 })));

    // A length the protocol will not accept is handed over as it stands,
    // with nothing to wait for.
    const oversized = [_]u8{ 0x17, 0x03, 0x03, 0xff, 0xff };
    try expect(startsWithRecord(&oversized));
    const largest = [_]u8{ 0x17, 0x03, 0x03 } ++ std.mem.toBytes(std.mem.nativeToBig(u16, tls.max_ciphertext_len));
    try expect(!startsWithRecord(&largest));
}

/// The ciphertext arriving, as something the protocol can read.
///
/// Two ways in. The handshake reads through the interface, which waits for
/// the socket: several round trips with nothing to do between them. After
/// that a connection is read with `Stream.recv`, which takes what the socket
/// holds through `gather` without waiting and only hands the protocol a
/// record that is here whole.
const SocketReader = struct {
    socket: *const sock.Sock,
    interface: Reader,

    const vtable: Reader.VTable = .{ .stream = stream };

    /// Take what the socket holds into the buffer, without waiting.
    fn gather(self: *SocketReader) void {
        const r = &self.interface;
        // Room for a whole record from where the unread bytes start: a
        // record is the unit the protocol takes, and one that could not fit
        // there would never be whole. The default rebase makes the room by
        // moving the unread bytes down, and cannot fail.
        r.rebase(tls.max_ciphertext_record_len) catch unreachable;
        r.end += self.socket.recv(r.buffer[r.end..]);
    }

    /// Whether the unread bytes start with a whole record.
    fn holdsRecord(self: *const SocketReader) bool {
        const r = &self.interface;
        return startsWithRecord(r.buffer[r.seek..r.end]);
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *SocketReader = @fieldParentPtr("interface", r);
        const room = limit.slice(try w.writableSliceGreedy(1));

        // The socket says when there is something; until then this waits,
        // which is what a handshake is: several round trips with nothing to
        // do between them.
        //
        // Once something has arrived, everything else waiting is taken with
        // it. A record can be larger than what one segment carries, and the
        // rest of it is usually already in the ring: handing over a segment
        // at a time would make the reader ask again for what it could have
        // had at once.
        var got: usize = 0;
        const since = sys.clockMicros();
        while (true) {
            const n = self.socket.recv(room[got..]);
            if (n != 0) {
                got += n;
                if (got < room.len) continue;
            }
            if (got != 0) {
                w.advance(got);
                return got;
            }
            if (self.socket.state() == .closed) return error.EndOfStream;
            const quiet = sys.clockMicros() -| since;
            if (quiet >= QUIET_MAX_US) return error.ReadFailed;
            sys.eventWait(self.socket.waitHandle(), @intCast(QUIET_MAX_US - quiet)) catch return error.ReadFailed;
        }
    }
};

/// The ciphertext leaving.
const SocketWriter = struct {
    socket: *const sock.Sock,
    interface: Writer,

    const vtable: Writer.VTable = .{ .drain = drain };

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *SocketWriter = @fieldParentPtr("interface", w);

        // What the interface has buffered goes first, then the caller's own
        // pieces in the order given, then the last of them as many times as
        // asked for. A writer that sent them in any other order would
        // reorder the stream.
        var written = try self.push(w.buffered());
        const pieces = data[0 .. data.len - 1];
        for (pieces) |piece| written += try self.push(piece);
        const pattern = data[data.len - 1];
        for (0..splat) |_| written += try self.push(pattern);

        // The count this returns is what came from `data`; `consume` takes
        // the buffer's own share out of it.
        return w.consume(written);
    }

    /// All of `bytes` into the socket, waiting for room as often as it
    /// takes, and giving up on a peer that stops taking any.
    fn push(self: *SocketWriter, bytes: []const u8) Writer.Error!usize {
        var at: usize = 0;
        var since = sys.clockMicros();
        while (at < bytes.len) {
            const n = self.socket.send(bytes[at..]);
            if (n != 0) {
                at += n;
                since = sys.clockMicros();
                continue;
            }
            if (self.socket.state() == .closed) return error.WriteFailed;
            const quiet = sys.clockMicros() -| since;
            if (quiet >= QUIET_MAX_US) return error.WriteFailed;
            sys.eventWait(self.socket.waitHandle(), @intCast(QUIET_MAX_US - quiet)) catch return error.WriteFailed;
        }
        return at;
    }
};
