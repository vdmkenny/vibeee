//! The browser's failures: a heading and a detail line for the error page,
//! and a short word for a shell line.

const std = @import("std");
const ulib = @import("ulib");

const fetch_mod = @import("fetch.zig");
const form_mod = @import("form.zig");
const source_mod = @import("source.zig");

const file = ulib.file;

/// Why what arrived could not be read as a page.
pub const ReadError = source_mod.Error || error{
    /// It is something other than a page.
    NotAPage,
};

pub const Failure = fetch_mod.Failure || file.AllocError || ReadError || error{
    NotAnAddress,
    /// A form whose answers come to more than this browser sends.
    LongForm,
};

pub const Told = struct { heading: []const u8, detail: []const u8, word: []const u8 };

/// `subject` is what the failure is about: the site, the file, or what was
/// typed. The sentences that name it are written into `buf`.
pub fn told(why: Failure, subject: []const u8, buf: []u8) Told {
    return switch (why) {
        error.NotAnAddress, error.BadAddress => .{
            .heading = "Invalid address",
            .detail = "Enter a name like example.org, a URL starting with http:// or https://, or a file path.",
            .word = "invalid address",
        },
        error.NoName => .{
            .heading = "Server not found",
            .detail = sentence(buf, "{s} could not be resolved. Check the spelling and the network connection.", .{subject}),
            .word = "server not found",
        },
        error.Unreachable => .{
            .heading = "Unable to connect",
            .detail = sentence(buf, "{s} did not respond.", .{subject}),
            .word = "unable to connect",
        },
        error.Refused => .{
            .heading = "Secure connection failed",
            .detail = sentence(buf, "{s}: {s}.", .{ subject, ulib.wire.refusal() }),
            .word = "secure connection failed",
        },
        error.NoClock => .{
            .heading = "Clock not set",
            .detail = "Certificates cannot be checked until the date and time are set.",
            .word = "clock not set",
        },
        error.NoAuthorities => .{
            .heading = "Certificates unavailable",
            .detail = "Could not read " ++ ulib.wire.AUTHORITIES ++ ".",
            .word = "certificates unavailable",
        },
        error.NoRandomness => .{
            .heading = "Not ready",
            .detail = "Not enough entropy for a secure connection yet. Try again shortly.",
            .word = "not enough entropy",
        },
        error.HeadTooLong, error.Malformed => .{
            .heading = "Invalid response",
            .detail = sentence(buf, "{s} did not send a valid HTTP response.", .{subject}),
            .word = "invalid response",
        },
        error.TooLarge, error.TooBig => .{
            .heading = "Page too large",
            .detail = std.fmt.comptimePrint("The limit is {d} MB.", .{fetch_mod.PAGE_MAX / (1024 * 1024)}),
            .word = "too large",
        },
        error.Truncated => .{
            .heading = "Connection interrupted",
            .detail = "The page did not load completely.",
            .word = "interrupted",
        },
        error.Unanswered => .{
            .heading = "Empty response",
            .detail = sentence(buf, "{s} closed the connection without sending data.", .{subject}),
            .word = "empty response",
        },
        error.Blocked => .{
            .heading = "Blocked",
            .detail = sentence(buf, "{s} is on the ad and tracker blocklist. Turn off Ad protection in the menu to allow it.", .{subject}),
            .word = "blocked",
        },
        error.RedirectLoop => .{
            .heading = "Too many redirects",
            .detail = sentence(buf, "{s} redirected in a loop.", .{subject}),
            .word = "too many redirects",
        },
        error.Stalled => .{
            .heading = "Connection timed out",
            .detail = std.fmt.comptimePrint("No data for {d} seconds.", .{fetch_mod.STALL_US / std.time.us_per_s}),
            .word = "timed out",
        },
        error.OutOfMemory => .{
            .heading = "Out of memory",
            .detail = "Not enough free memory to load this page.",
            .word = "out of memory",
        },
        error.NoFile => .{ .heading = "File not found", .detail = subject, .word = "file not found" },
        error.Unreadable => .{ .heading = "Cannot read file", .detail = subject, .word = "cannot read file" },
        error.Unparsable => .{
            .heading = "Cannot display page",
            .detail = "The page could not be parsed.",
            .word = "cannot parse",
        },
        error.NotAPage => .{ .heading = "Not a web page", .detail = subject, .word = "not a web page" },
        error.LongForm => .{
            .heading = "Form too large",
            .detail = std.fmt.comptimePrint("The limit is {d} KB.", .{form_mod.ANSWERS_MAX / 1024}),
            .word = "form too large",
        },
    };
}

/// A sentence naming a subject, in `buf`; the subject alone where the
/// sentence would not fit.
fn sentence(buf: []u8, comptime fmt: []const u8, args: anytype) []const u8 {
    return std.mem.print(buf, fmt, args) catch args[0];
}
