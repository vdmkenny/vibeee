//! The cookies a browser keeps while it is open.
//!
//! A cookie belongs to a site, not the document that happened to write it.
//! A document goes when the browser follows a link or a redirect; the cookie
//! must still go with the request for the page on the other side. The jar is
//! deliberately a session jar: there is no disk persistence yet, but a page
//! can set a cookie, redirect, fetch again, and receive the one it set.

const std = @import("std");
const cookie_date = @import("cookie_date.zig");
const url = @import("url.zig");

const Writer = std.Io.Writer;

pub const Jar = struct {
    const Cookie = struct {
        name: []const u8,
        value: []const u8,
        domain: []const u8,
        path: []const u8,
        host_only: bool,
        secure: bool,
        http_only: bool,
        /// When it stops being sent, in seconds since 1970; null for one that
        /// lasts as long as the browser is open.
        expires: ?i64 = null,
        /// When it was last set or sent, as a count of the jar's uses rather
        /// than a time: eviction needs only the order (RFC 6265 5.3), and the
        /// clock may not be known.
        used: u64 = 0,
    };

    /// The fewest a user agent should keep (RFC 6265 6.1). Past them the
    /// least recently used go first (5.3, the last paragraph).
    pub const PER_DOMAIN = 50;
    pub const TOTAL = 3000;
    /// The longest name and value together that is kept (RFC 6265 6.1;
    /// RFC 6265bis 5.7 ignores a longer cookie).
    pub const NAME_VALUE_MAX = 4096;

    cookies: std.ArrayList(Cookie) = .empty,
    uses: u64 = 0,
    /// Seconds since 1970, or null while the time is not known. Without it
    /// only a Max-Age of zero or less, which needs no clock, removes one.
    clock: *const fn () ?i64 = noClock,
    /// Whether a name, in lower case, is a public suffix (`suffix.zig`).
    /// None is without the list.
    public: *const fn ([]const u8) bool = noneArePublic,

    pub fn count(self: *const Jar) usize {
        return self.cookies.items.len;
    }

    pub fn deinit(self: *Jar, gpa: std.mem.Allocator) void {
        for (self.cookies.items) |cookie| free(gpa, cookie);
        self.cookies.deinit(gpa);
        self.* = .{};
    }

    /// Take one `Set-Cookie` field or `document.cookie` assignment. A script
    /// cannot make an HttpOnly cookie, nor replace or remove one: what it
    /// writes is then ignored (RFC 6265 5.3 steps 10 and 11.2). An expiry
    /// already past removes the cookie (step 11), which is how sites delete
    /// one; Max-Age wins over Expires (5.3 step 3).
    pub fn take(self: *Jar, gpa: std.mem.Allocator, from: url.Url, field: []const u8, from_http: bool) void {
        var parts = std.mem.splitScalar(u8, field, ';');
        const first = trim(parts.next() orelse return);
        const equal = std.mem.findScalar(u8, first, '=') orelse return;
        const name = trim(first[0..equal]);
        const value = trim(first[equal + 1 ..]);
        if (name.len == 0) return;
        // A control character other than a tab has no place in either, and
        // a CR or LF would go into every later request's Cookie header as
        // a header of its own (RFC 6265 4.1.1; RFC 6265bis 5.7 ignores
        // such a cookie).
        if (hasControl(name) or hasControl(value)) return;
        if (name.len + value.len > NAME_VALUE_MAX) return;

        var domain = from.host;
        var path = defaultPath(from.file());
        var host_only = true;
        var secure = false;
        var http_only = false;
        const now = self.clock();
        var max_age: ?i64 = null;
        var expires: ?i64 = null;

        while (parts.next()) |part| {
            const attribute = trim(part);
            const at = std.mem.findScalar(u8, attribute, '=');
            const key = trim(attribute[0 .. at orelse attribute.len]);
            const setting = if (at) |equal_at| trim(attribute[equal_at + 1 ..]) else "";
            if (std.ascii.eqlIgnoreCase(key, "domain")) {
                const named = std.mem.trimStart(u8, setting, ".");
                if (named.len == 0 or !domainContains(from.host, named)) return;
                // A public suffix names every site under it. The site that
                // is the suffix keeps the cookie to itself; any other site
                // has it ignored (RFC 6265 5.3 step 5).
                var lower: [256]u8 = undefined;
                if (named.len > lower.len) return;
                if (self.public(std.ascii.lowerString(&lower, named))) {
                    if (!std.ascii.eqlIgnoreCase(named, from.host)) return;
                    domain = from.host;
                    host_only = true;
                    continue;
                }
                domain = named;
                host_only = false;
            } else if (std.ascii.eqlIgnoreCase(key, "path")) {
                if (setting.len > 0 and setting[0] == '/') path = setting;
            } else if (std.ascii.eqlIgnoreCase(key, "secure")) {
                secure = true;
            } else if (std.ascii.eqlIgnoreCase(key, "httponly")) {
                if (!from_http) return;
                http_only = true;
            } else if (std.ascii.eqlIgnoreCase(key, "max-age")) {
                // A digit or a minus sign first, then digits (5.2.2).
                if (setting.len == 0 or setting[0] == '+') continue;
                max_age = std.fmt.parseInt(i64, setting, 10) catch continue;
            } else if (std.ascii.eqlIgnoreCase(key, "expires")) {
                expires = cookie_date.parse(setting) orelse continue;
            }
        }

        const until: ?i64 = if (max_age) |seconds|
            (if (seconds <= 0) std.math.minInt(i64) else if (now) |at| at +| seconds else null)
        else
            expires;
        const remove = if (until) |at| at == std.math.minInt(i64) or (if (now) |t| at <= t else false) else false;

        self.uses += 1;
        for (self.cookies.items, 0..) |*cookie, at| {
            if (!std.mem.eql(u8, cookie.name, name) or !std.ascii.eqlIgnoreCase(cookie.domain, domain) or !std.mem.eql(u8, cookie.path, path)) continue;
            if (cookie.http_only and !from_http) return;
            if (remove) {
                self.removeAt(gpa, at);
                return;
            }
            gpa.free(cookie.value);
            cookie.value = dupe(gpa, value) orelse return;
            cookie.secure = secure;
            cookie.expires = until;
            cookie.http_only = http_only;
            cookie.used = self.uses;
            return;
        }
        if (remove) return;
        self.cookies.append(gpa, .{
            .name = dupe(gpa, name) orelse return,
            .value = dupe(gpa, value) orelse return,
            .domain = dupe(gpa, domain) orelse return,
            .path = dupe(gpa, path) orelse return,
            .host_only = host_only,
            .secure = secure,
            .http_only = http_only,
            .expires = until,
            .used = self.uses,
        }) catch return;
        self.evict(gpa, domain, now);
    }

    /// Keep within the limits: the expired first, then the least recently
    /// used of the domain just written to, then of the whole jar (RFC 6265
    /// 5.3, the last paragraph).
    fn evict(self: *Jar, gpa: std.mem.Allocator, domain: []const u8, now: ?i64) void {
        if (now) |t| {
            var at: usize = 0;
            while (at < self.cookies.items.len) {
                const cookie = self.cookies.items[at];
                if (cookie.expires != null and cookie.expires.? <= t) {
                    self.removeAt(gpa, at);
                } else at += 1;
            }
        }
        while (self.countIn(domain) > PER_DOMAIN) self.removeAt(gpa, self.oldest(domain).?);
        while (self.cookies.items.len > TOTAL) self.removeAt(gpa, self.oldest(null).?);
    }

    fn countIn(self: *const Jar, domain: []const u8) usize {
        var n: usize = 0;
        for (self.cookies.items) |cookie| {
            if (std.ascii.eqlIgnoreCase(cookie.domain, domain)) n += 1;
        }
        return n;
    }

    /// The least recently used cookie, of `domain` or of any.
    fn oldest(self: *const Jar, domain: ?[]const u8) ?usize {
        var found: ?usize = null;
        for (self.cookies.items, 0..) |cookie, at| {
            if (domain) |d| if (!std.ascii.eqlIgnoreCase(cookie.domain, d)) continue;
            if (found == null or cookie.used < self.cookies.items[found.?].used) found = at;
        }
        return found;
    }

    fn removeAt(self: *Jar, gpa: std.mem.Allocator, at: usize) void {
        free(gpa, self.cookies.items[at]);
        _ = self.cookies.orderedRemove(at);
    }

    /// Whether any cookie goes to `from`.
    pub fn has(self: *const Jar, from: url.Url, include_http_only: bool) bool {
        for (self.cookies.items) |cookie| {
            if (matches(cookie, from, include_http_only, self.clock())) return true;
        }
        return false;
    }

    /// The request's `Cookie` value, or the text `document.cookie` exposes,
    /// written to `w`: `name=value` pairs apart by `; `. HttpOnly cookies go
    /// to a site but never to its script. Each one written counts as used
    /// (RFC 6265 5.4 step 3).
    pub fn writeInto(self: *Jar, w: *Writer, from: url.Url, include_http_only: bool) Writer.Error!void {
        var written: usize = 0;
        const now = self.clock();
        self.uses += 1;
        for (self.cookies.items) |*cookie| {
            if (!matches(cookie.*, from, include_http_only, now)) continue;
            cookie.used = self.uses;
            if (written > 0) try w.writeAll("; ");
            try w.writeAll(cookie.name);
            try w.writeByte('=');
            try w.writeAll(cookie.value);
            written += 1;
        }
    }

    /// The same, into `into`, for a caller with a buffer rather than a
    /// writer.
    pub fn write(self: *Jar, from: url.Url, include_http_only: bool, into: []u8) []const u8 {
        var out: Writer = .fixed(into);
        self.writeInto(&out, from, include_http_only) catch return "";
        return out.buffered();
    }

    /// Every Set-Cookie field in one response head. Redirect responses pass
    /// through this too, before the fetch turns to their Location.
    pub fn takeHead(self: *Jar, gpa: std.mem.Allocator, from: url.Url, head: []const u8) void {
        var lines = std.mem.splitSequence(u8, head, "\r\n");
        _ = lines.next();
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            if (!std.ascii.eqlIgnoreCase(trim(line[0..colon]), "set-cookie")) continue;
            self.take(gpa, from, trim(line[colon + 1 ..]), true);
        }
    }
};

fn trim(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, &std.ascii.whitespace);
}

fn dupe(gpa: std.mem.Allocator, text: []const u8) ?[]const u8 {
    return gpa.dupe(u8, text) catch null;
}

fn free(gpa: std.mem.Allocator, cookie: Jar.Cookie) void {
    gpa.free(cookie.name);
    gpa.free(cookie.value);
    gpa.free(cookie.domain);
    gpa.free(cookie.path);
}

fn domainContains(host: []const u8, domain: []const u8) bool {
    return std.ascii.eqlIgnoreCase(host, domain) or (host.len > domain.len and host[host.len - domain.len - 1] == '.' and std.ascii.eqlIgnoreCase(host[host.len - domain.len ..], domain));
}

fn defaultPath(path: []const u8) []const u8 {
    if (path.len == 0 or path[0] != '/') return "/";
    const slash = std.mem.findScalarLast(u8, path, '/') orelse return "/";
    return if (slash == 0) "/" else path[0..slash];
}

fn noClock() ?i64 {
    return null;
}

fn noneArePublic(_: []const u8) bool {
    return false;
}

fn matches(cookie: Jar.Cookie, from: url.Url, include_http_only: bool, now: ?i64) bool {
    if (cookie.expires) |at| {
        if (now) |t| if (at <= t) return false;
    }
    if (cookie.secure and from.scheme != .https) return false;
    if (cookie.http_only and !include_http_only) return false;
    if (cookie.host_only) {
        if (!std.ascii.eqlIgnoreCase(from.host, cookie.domain)) return false;
    } else if (!domainContains(from.host, cookie.domain)) return false;
    const path = from.file();
    if (!std.mem.startsWith(u8, path, cookie.path)) return false;
    // Path-match (RFC 6265 5.1.4): the same path, or the cookie's ends in a
    // slash, or the request's goes on with one.
    return path.len == cookie.path.len or cookie.path[cookie.path.len - 1] == '/' or path[cookie.path.len] == '/';
}

fn hasControl(text: []const u8) bool {
    for (text) |c| {
        if ((c < 0x20 and c != '\t') or c == 0x7F) return true;
    }
    return false;
}

test "a cookie carrying a line break is ignored, not sent as a header" {
    const gpa = std.testing.allocator;
    var jar: Jar = .{};
    defer jar.deinit(gpa);
    const page = url.parse("https://example.com/").?;
    jar.take(gpa, page, "a=b\r\nX-Injected: 1", false);
    jar.take(gpa, page, "c\x00=d", false);
    try std.testing.expectEqual(@as(usize, 0), jar.cookies.items.len);
    jar.take(gpa, page, "a=b", false);
    try std.testing.expectEqual(@as(usize, 1), jar.cookies.items.len);
}

test "a session cookie survives another document" {
    const testing = std.testing;
    var jar: Jar = .{};
    defer jar.deinit(testing.allocator);
    const one = url.parse("https://example.test/one/two").?;
    const two = url.parse("https://example.test/one/three").?;
    jar.take(testing.allocator, one, "a=b; Path=/one", false);
    var line: [64]u8 = undefined;
    try testing.expectEqualStrings("a=b", jar.write(two, true, &line));
}

test "a response cookie is hidden from its script" {
    const testing = std.testing;
    var jar: Jar = .{};
    defer jar.deinit(testing.allocator);
    const where = url.parse("https://example.test/").?;
    jar.take(testing.allocator, where, "sid=secret; HttpOnly", true);
    var line: [64]u8 = undefined;
    try testing.expectEqualStrings("sid=secret", jar.write(where, true, &line));
    try testing.expectEqualStrings("", jar.write(where, false, &line));
}

test "a cookie path ending in a slash matches the paths beneath it" {
    const testing = std.testing;
    var jar: Jar = .{};
    defer jar.deinit(testing.allocator);
    jar.take(testing.allocator, url.parse("https://example.test/").?, "a=b; Path=/docs/", false);
    var line: [64]u8 = undefined;
    try testing.expectEqualStrings("a=b", jar.write(url.parse("https://example.test/docs/web").?, true, &line));
    try testing.expectEqualStrings("", jar.write(url.parse("https://example.test/docsweb").?, true, &line));
}

fn atTheMillennium() ?i64 {
    return 946_684_800;
}

test "an Expires already past deletes the cookie, and one to come keeps it until then" {
    const testing = std.testing;
    var jar: Jar = .{ .clock = atTheMillennium };
    defer jar.deinit(testing.allocator);
    const where = url.parse("https://example.test/").?;
    jar.take(testing.allocator, where, "a=b", false);
    jar.take(testing.allocator, where, "c=d; Expires=Sat, 01 Jan 2050 00:00:00 GMT", false);
    jar.take(testing.allocator, where, "e=f; Expires=Fri, 31 Dec 1999 23:59:59 GMT", false);
    try testing.expectEqual(@as(usize, 2), jar.count());
    jar.take(testing.allocator, where, "a=gone; Expires=Thu, 01 Jan 1970 00:00:00 GMT", false);
    var line: [64]u8 = undefined;
    try testing.expectEqualStrings("c=d", jar.write(where, true, &line));
}

test "Max-Age wins over Expires" {
    const testing = std.testing;
    var jar: Jar = .{ .clock = atTheMillennium };
    defer jar.deinit(testing.allocator);
    const where = url.parse("https://example.test/").?;
    jar.take(testing.allocator, where, "a=b; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=60", false);
    try testing.expectEqual(@as(usize, 1), jar.count());
    jar.take(testing.allocator, where, "a=b; Max-Age=0", false);
    try testing.expectEqual(@as(usize, 0), jar.count());
}

test "a script cannot make, replace or remove an HttpOnly cookie" {
    const testing = std.testing;
    var jar: Jar = .{};
    defer jar.deinit(testing.allocator);
    const where = url.parse("https://example.test/").?;
    jar.take(testing.allocator, where, "sid=secret; HttpOnly", true);
    jar.take(testing.allocator, where, "sid=forged", false);
    jar.take(testing.allocator, where, "sid=; Max-Age=0", false);
    jar.take(testing.allocator, where, "made=byscript; HttpOnly", false);
    var line: [64]u8 = undefined;
    try testing.expectEqualStrings("sid=secret", jar.write(where, true, &line));
    // The response that set it may still change it.
    jar.take(testing.allocator, where, "sid=next; HttpOnly", true);
    try testing.expectEqualStrings("sid=next", jar.write(where, true, &line));
}

test "a domain keeps its most recently used cookies, and the jar its total" {
    const testing = std.testing;
    var jar: Jar = .{};
    defer jar.deinit(testing.allocator);
    const where = url.parse("https://example.test/").?;
    var field: [32]u8 = undefined;
    for (0..Jar.PER_DOMAIN) |i| {
        jar.take(testing.allocator, where, std.fmt.bufPrint(&field, "c{d}=v", .{i}) catch unreachable, true);
    }
    // Setting c0 again makes c1 the least recently used.
    jar.take(testing.allocator, where, "c0=again", true);
    jar.take(testing.allocator, where, "extra=v", true);
    try testing.expectEqual(@as(usize, Jar.PER_DOMAIN), jar.count());
    for (jar.cookies.items) |cookie| try testing.expect(!std.mem.eql(u8, cookie.name, "c1"));

    var host: [48]u8 = undefined;
    var n: usize = 0;
    while (jar.count() < Jar.TOTAL) : (n += 1) {
        const site = url.parse(std.fmt.bufPrint(&host, "https://s{d}.test/", .{n}) catch unreachable).?;
        jar.take(testing.allocator, site, "a=b", true);
    }
    jar.take(testing.allocator, url.parse("https://last.test/").?, "a=b", true);
    try testing.expectEqual(@as(usize, Jar.TOTAL), jar.count());
}

test "a name and value longer than 4096 bytes together is not kept" {
    const testing = std.testing;
    var jar: Jar = .{};
    defer jar.deinit(testing.allocator);
    const where = url.parse("https://example.test/").?;
    var field: [Jar.NAME_VALUE_MAX + 8]u8 = @splat('v');
    @memcpy(field[0..2], "a=");
    jar.take(testing.allocator, where, field[0 .. Jar.NAME_VALUE_MAX + 2], true);
    try testing.expectEqual(@as(usize, 0), jar.count());
    jar.take(testing.allocator, where, field[0 .. Jar.NAME_VALUE_MAX + 1], true);
    try testing.expectEqual(@as(usize, 1), jar.count());
}

fn sampleSuffixes(domain: []const u8) bool {
    for ([_][]const u8{ "com", "co.uk", "github.io" }) |rule| {
        if (std.mem.eql(u8, domain, rule)) return true;
    }
    return false;
}

test "a Domain that is a public suffix is refused, or kept to the host that is it" {
    const testing = std.testing;
    var jar: Jar = .{ .public = sampleSuffixes };
    defer jar.deinit(testing.allocator);
    const site = url.parse("https://someone.github.io/").?;
    jar.take(testing.allocator, site, "a=b; Domain=github.io", true);
    jar.take(testing.allocator, url.parse("https://shop.co.uk/").?, "c=d; Domain=CO.UK", true);
    try testing.expectEqual(@as(usize, 0), jar.count());

    var line: [64]u8 = undefined;
    jar.take(testing.allocator, site, "e=f; Domain=someone.github.io", true);
    try testing.expectEqualStrings("e=f", jar.write(url.parse("https://deep.someone.github.io/").?, true, &line));
    try testing.expectEqualStrings("", jar.write(url.parse("https://other.github.io/").?, true, &line));

    // The suffix's own site keeps the cookie, to itself.
    jar.take(testing.allocator, url.parse("https://github.io/").?, "g=h; Domain=github.io", true);
    try testing.expectEqualStrings("g=h", jar.write(url.parse("https://github.io/").?, true, &line));
    try testing.expectEqualStrings("e=f", jar.write(site, true, &line));
}
