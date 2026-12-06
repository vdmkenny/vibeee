//! The public suffix list as the build writes it, read the way the browser
//! reads it: the generator, the punycode of the Unicode rules and the
//! lookup, together, on the real list.

const std = @import("std");
const suffix = @import("suffix.zig");
const data = @import("suffix_data");

const list: suffix.Suffixes = .{
    .names = &data.names,
    .wildcards = &data.wildcards,
    .exceptions = &data.exceptions,
};

test "the vendored list knows the suffixes everybody knows" {
    const t = std.testing;
    for ([_][]const u8{ "com", "co.uk", "github.io", "blogspot.com", "gov.ck", "anything.kawasaki.jp" }) |name| {
        t.expect(list.isPublic(name)) catch |err| {
            std.debug.print("not a suffix: {s}\n", .{name});
            return err;
        };
    }
    for ([_][]const u8{ "example.com", "bbc.co.uk", "someone.github.io", "www.ck", "city.kawasaki.jp", "kawasaki.jp.example" }) |name| {
        t.expect(!list.isPublic(name)) catch |err| {
            std.debug.print("a suffix: {s}\n", .{name});
            return err;
        };
    }
}

test "a rule written in Unicode is matched in the punycode a host carries" {
    // aéroport.ci, 公司.cn and 個人.香港, encoded by an independent
    // punycode (Python's codec), not by this one.
    const t = std.testing;
    try t.expect(list.isPublic("xn--aroport-bya.ci"));
    try t.expect(list.isPublic("xn--55qx5d.cn"));
    try t.expect(list.isPublic("xn--gmqw5a.xn--j6w193g"));
    try t.expect(!list.isPublic("shop.xn--55qx5d.cn"));
}
