//! Whether a name is a public suffix: one under which anybody may register
//! a name of their own, such as `com`, `co.uk` or `github.io`.
//!
//! A cookie whose Domain is a public suffix would go to every site under it,
//! so the jar refuses one (RFC 6265 5.3 step 5). The answer comes from the
//! Public Suffix List (publicsuffix.org), vendored under
//! `third_party/publicsuffix` and read by the build, whose rules are of
//! three kinds: a name, a wildcard `*.name` for every name one label under
//! it, and an exception `!name` that a wildcard does not cover. A name with
//! no rule and one label is a suffix too, the list's default rule `*`.
//!
//! Kept as the blocklist keeps its names (`blocklist.zig`): the 32-bit hash
//! of each, in order, one table per kind. A name that hashes alike to a
//! rule is taken for a suffix though it is not, about one name in 400,000,
//! and a cookie for it is then kept to its own host. A rule is never missed.
//!
//! Pure and host-tested.

const std = @import("std");
const blocklist = @import("blocklist.zig");

pub const Kind = enum { name, wildcard, exception };

pub const Rule = struct { kind: Kind, name: []const u8 };

/// The rule a line of the list states, or none for a comment or a blank
/// line. Only the line's first word counts (publicsuffix.org/list, Format).
pub fn ruleOf(line: []const u8) ?Rule {
    const trimmed = std.mem.trim(u8, line, &std.ascii.whitespace);
    if (trimmed.len == 0 or std.mem.startsWith(u8, trimmed, "//")) return null;
    const word = trimmed[0 .. std.mem.findAny(u8, trimmed, &std.ascii.whitespace) orelse trimmed.len];
    if (std.mem.startsWith(u8, word, "*.")) return .{ .kind = .wildcard, .name = word[2..] };
    if (std.mem.startsWith(u8, word, "!")) return .{ .kind = .exception, .name = word[1..] };
    return .{ .kind = .name, .name = word };
}

pub const hashOf = blocklist.hashOf;

/// The list as the build keeps it: each kind's hashes in ascending order.
pub const Suffixes = struct {
    names: []const u32 = &.{},
    wildcards: []const u32 = &.{},
    exceptions: []const u32 = &.{},

    /// Whether `domain`, in lower case and without a trailing dot, is a
    /// public suffix. An exception is not; a name the rules state is; one
    /// label under a wildcard is; and so is a name of one label.
    pub fn isPublic(self: Suffixes, domain: []const u8) bool {
        if (domain.len == 0) return true;
        if (holds(self.exceptions, domain)) return false;
        if (holds(self.names, domain)) return true;
        const dot = std.mem.findScalar(u8, domain, '.') orelse return true;
        return holds(self.wildcards, domain[dot + 1 ..]);
    }
};

fn holds(hashes: []const u32, name: []const u8) bool {
    const wanted = hashOf(name);
    return std.sort.binarySearch(u32, hashes, wanted, order) != null;
}

fn order(wanted: u32, item: u32) std.math.Order {
    return std.math.order(wanted, item);
}

const testing = std.testing;

/// A few rules of the real list, with the shapes of each kind.
fn sample(names: []u32, wildcards: []u32, exceptions: []u32) Suffixes {
    const lines = [_][]const u8{ "com", "uk", "co.uk", "github.io", "*.ck", "!www.ck", "xn--fiqs8s" };
    var counts = [_]usize{ 0, 0, 0 };
    for (lines) |line| {
        const rule = ruleOf(line).?;
        const table = switch (rule.kind) {
            .name => names,
            .wildcard => wildcards,
            .exception => exceptions,
        };
        table[counts[@backingInt(rule.kind)]] = hashOf(rule.name);
        counts[@backingInt(rule.kind)] += 1;
    }
    std.mem.sort(u32, names[0..counts[0]], {}, std.sort.asc(u32));
    return .{ .names = names[0..counts[0]], .wildcards = wildcards[0..counts[1]], .exceptions = exceptions[0..counts[2]] };
}

test "a line of the list is a rule of its kind, or nothing" {
    try testing.expectEqual(@as(?Rule, null), ruleOf("// ===BEGIN ICANN DOMAINS==="));
    try testing.expectEqual(@as(?Rule, null), ruleOf("   "));
    try testing.expectEqualStrings("ck", ruleOf("*.ck").?.name);
    try testing.expectEqual(Kind.wildcard, ruleOf("*.ck").?.kind);
    try testing.expectEqual(Kind.exception, ruleOf("!www.ck").?.kind);
    try testing.expectEqualStrings("co.uk", ruleOf("co.uk  trailing words").?.name);
}

test "names, wildcards, exceptions and single labels are judged as the list says" {
    var names: [8]u32 = undefined;
    var wildcards: [8]u32 = undefined;
    var exceptions: [8]u32 = undefined;
    const list = sample(&names, &wildcards, &exceptions);

    try testing.expect(list.isPublic("com"));
    try testing.expect(list.isPublic("co.uk"));
    try testing.expect(list.isPublic("github.io"));
    try testing.expect(list.isPublic("xn--fiqs8s"));
    // One label under a wildcard is a suffix; the exception is not.
    try testing.expect(list.isPublic("gov.ck"));
    try testing.expect(!list.isPublic("www.ck"));
    // The default rule: any single label.
    try testing.expect(list.isPublic("localhost"));

    try testing.expect(!list.isPublic("example.com"));
    try testing.expect(!list.isPublic("bbc.co.uk"));
    try testing.expect(!list.isPublic("someone.github.io"));
    try testing.expect(!list.isPublic("a.gov.ck"));
}
