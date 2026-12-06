//! cfgd, the one writer of the settings store.
//!
//! Reads do not come here. A domain's file is the store, and this writes it
//! before answering, so anything that wants a setting reads the file and gets
//! the current one. What has to be here is what a file cannot do:
//!
//!   * **one writer**, so two programs saving at the same moment cannot
//!     interleave into one file, which on a filesystem with no atomic anything
//!     is not a theoretical worry;
//!   * **notification**, so the desktop repaints when a shell changes the
//!     theme, which is the visible reason any of this exists;
//!   * **validation**, against a schema fixed at build time, so the store
//!     cannot accumulate a key nobody declared.
//!
//! design/11-userspace.md §8.

const std = @import("std");
const config = @import("ulib").config;
const log = @import("ulib").log;
const out = @import("ulib").out;
const settings = @import("proto").settings;
const str = @import("lib").str;
const sys = @import("sys");
const quit = @import("ulib").quit;

/// One broadcast per domain. Each watcher is handed an event of its own,
/// since an event releases one waiter per signal and every watcher has to
/// hear every change.
var broadcasts: [settings.DOMAIN_NAMES.len]u32 = @splat(0);

comptime {
    if (!@import("builtin").is_test) @export(&_start, .{ .name = "_start" });
}

fn _start() callconv(.c) noreturn {
    cfgdMain();
}

fn cfgdMain() noreturn {
    for (&broadcasts) |*broadcast| {
        if (sys.broadcastCreate()) |handle| broadcast.* = handle else |_| {}
    }

    // What is stored is what the machine should already be doing, and at
    // startup it is not yet: the kernel is on whichever layout it compiled in.
    applyInput();

    const channel = sys.svcRegister(settings.SERVICE) catch |why| {
        log.refused("cfgd", "cannot register", why);
        out.flush();
        sys.exit(1);
    };

    serve(@intCast(channel));
}

fn serve(channel: u32) noreturn {
    // A request, or the request to go. Going needs nothing written: every
    // change is on the medium before its caller is answered, so the store
    // is left exactly as the last answer said it was.
    var sources: [2]u32 = .{ channel, 0 };
    var count: usize = 1;
    const quit_event = quit.event();
    if (quit_event != 0) {
        sources[1] = quit_event;
        count = 2;
    }

    while (true) {
        const woke = sys.waitMany(sources[0..count], sys.FOREVER) catch continue;
        if (woke == 1) sys.exit(0);

        var message = sys.Message{};
        const request = sys.recv(channel, &message, sys.POLL) orelse continue;

        var reply = sys.Message{};
        const status = answer(&message, &reply);

        const body = settings.Rep{ .status = status };
        @memcpy(reply.data[0..@sizeOf(settings.Rep)], std.mem.asBytes(&body));
        reply.len = @sizeOf(settings.Rep);

        // A watcher's event is its own to keep; this side lets go of it.
        sys.replyGiving(channel, request.token, &reply) catch {};
    }
}

/// What one request asks for, and what it gets.
fn answer(message: *const sys.Message, reply: *sys.Message) settings.Status {
    const bytes = message.bytes();
    if (bytes.len < @sizeOf(settings.Req)) return .bad_value;

    const request: *const settings.Req = @ptrCast(@alignCast(bytes.ptr));
    // A tag is a byte a client chose. One this protocol does not define is
    // a bad value, not something to switch on: a cfgd that ends takes every
    // setting on the machine with it.
    if (!settings.known(request.tag)) return .bad_value;

    const asked = request.parts();

    return switch (request.tag) {
        .set => apply(asked.key, asked.value),
        .reset => apply(asked.key, null),
        .watch => subscribe(asked.key, reply),
    };
}

/// Hand back an event of the caller's own on the domain's broadcast, so it
/// learns of a change rather than having to ask whether there was one.
fn subscribe(domain: []const u8, reply: *sys.Message) settings.Status {
    const broadcast = broadcastFor(domain) orelse return .no_such_key;
    if (broadcast == 0) return .failed;
    const event = sys.broadcastListen(broadcast) catch return .failed;

    reply.handles[0] = event;
    reply.handle_count = 1;
    return .ok;
}

/// The broadcast standing for a domain, by the domain's position in the schema.
fn broadcastFor(domain: []const u8) ?u32 {
    inline for (settings.DOMAIN_NAMES, 0..) |name, i| {
        if (std.mem.eql(u8, domain, name)) return broadcasts[i];
    }
    return null;
}

/// Give a key a value, or with null put it back to its default.
///
/// The domain is resolved at compile time, which is what lets one body serve
/// every domain: `Domain(name)` is a type, so the load, the check, the write
/// and the default are all the schema's own doing.
fn apply(key: []const u8, value: ?[]const u8) settings.Status {
    const parts = settings.split(key) orelse return .no_such_key;
    const context = .{ .field = parts.field, .value = value };
    return settings.onDomain(settings.Status, parts.domain, context, applyTo) orelse .no_such_key;
}

fn applyTo(comptime domain: []const u8, asked: anytype) settings.Status {
    const field = asked.field;
    const value = asked.value;

    var current = settings.load(domain);
    const before = current;

    const outcome = if (value) |text|
        config.assign(&current, field, text)
    else
        reset(&current, field);

    switch (outcome) {
        .assigned => {},
        .no_such_key => return .no_such_key,
        .bad_value => return .bad_value,
    }

    // A domain whose fields follow one another says how, in its own type.
    if (comptime @hasDecl(@TypeOf(current), "settle")) current.settle(before);

    if (!write(settings.pathOf(domain), &current, sys)) return .failed;

    // The kernel holds the keyboard layout, so a change to it is not in effect
    // until somebody says so. Everything else is applied by whoever reads it.
    if (comptime std.mem.eql(u8, domain, "input")) applyInput();

    announce(domain);
    return .ok;
}

/// Put one field back to what the struct says it should be. The defaults live
/// in the type, so a fresh one of those is where to read them from.
fn reset(current: anytype, field: []const u8) config.Outcome {
    const T = @typeInfo(@TypeOf(current)).pointer.child;
    const fresh = T{};

    inline for (@typeInfo(T).@"struct".field_names) |declared_name| {
        if (std.mem.eql(u8, field, declared_name)) {
            @field(current, declared_name) = @field(fresh, declared_name);
            return .assigned;
        }
    }
    return .no_such_key;
}

/// Write the domain out whole: every key, not only what differs from its
/// default, because a file somebody can read and edit is worth more here than
/// a short one and the whole of it is a few hundred bytes.
///
/// Under a new name, then moved over the old one, per design/03-storage-fs.md
/// §6. FAT has no atomic anything, but a rename that replaces a file repoints
/// the record already there in one sector write, so a power cut leaves the
/// settings as they were or as they are meant to be and never half of each.
fn write(to: []const u8, current: anytype, comptime io: type) bool {
    var text: [settings.schema.FILE_MAX]u8 = undefined;
    var body = str.Builder{ .buf = &text };
    config.render(current, &body);
    if (body.cut) return false;

    var name: [64]u8 = undefined;
    var staged = str.Builder{ .buf = &name };
    staged.text(to);
    staged.text(".new");
    if (staged.cut) return false;

    if (!put(staged.done(), body.done(), io)) return false;
    io.rename(staged.done(), to) catch return false;
    // The rename has repointed the name; the drive may still be holding the
    // sector that says so. A setting is acknowledged only once it is on the
    // medium, which is the whole of what makes it a setting rather than a
    // suggestion the next power cut is free to take back.
    return io.sync();
}

fn put(where: []const u8, body: []const u8, comptime io: type) bool {
    const handle = io.open(where, .{ .write = true, .create = true, .truncate = true }) catch return false;
    defer io.close(handle);

    return (io.write(handle, body) catch 0) == body.len;
}

test "overflow refuses the write before opening or replacing the old file" {
    const Fake = struct {
        var calls: usize = 0;

        pub fn open(_: []const u8, _: anytype) error{Failed}!u32 {
            calls += 1;
            return error.Failed;
        }
        pub fn close(_: u32) void {
            calls += 1;
        }
        pub fn write(_: u32, _: []const u8) error{Failed}!usize {
            calls += 1;
            return error.Failed;
        }
        pub fn rename(_: []const u8, _: []const u8) error{Failed}!void {
            calls += 1;
            return error.Failed;
        }
        pub fn sync() bool {
            calls += 1;
            return false;
        }
    };
    const Schema = struct { value: []const u8 };
    const overflow = Schema{ .value = &str.repeat("x", settings.schema.FILE_MAX) };
    try std.testing.expect(!write("/cfg/net.cfg", &overflow, Fake));
    const escaped_overflow = Schema{ .value = &str.repeat("\n", settings.schema.FILE_MAX / 4) };
    try std.testing.expect(!write("/cfg/net.cfg", &escaped_overflow, Fake));
    const small = Schema{ .value = "safe" };
    try std.testing.expect(!write(&str.repeat("x", 64), &small, Fake));
    try std.testing.expectEqual(@as(usize, 0), Fake.calls);
}

/// Wake everyone watching this domain.
fn announce(domain: []const u8) void {
    if (broadcastFor(domain)) |broadcast| {
        if (broadcast != 0) sys.broadcastSignal(broadcast);
    }
}

/// Hand the keyboard layout to the kernel, and say so when it is refused:
/// the setting is stored either way, and the keys type the old layout.
fn applyInput() void {
    settings.applyInput() catch |why| log.refused("cfgd", "the kernel refused the keyboard layout", why);
}
