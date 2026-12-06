//! What the settings footer says about the changes: saved, waiting to be
//! saved, or refused, and why.
//!
//! A save or a layout change that fails is said in the footer until the
//! next change or the next save that works. Saying nothing leaves the
//! person believing a change took that did not.

const std = @import("std");

/// Why the settings service did not take a change.
pub const Reason = enum {
    /// The service is not running.
    no_service,
    /// It refused the key or the value.
    refused,
    /// It took the change and could not write the store.
    not_written,

    fn says(self: Reason) []const u8 {
        return switch (self) {
            .no_service => "settings service not running",
            .refused => "value refused",
            .not_written => "could not write settings",
        };
    }
};

/// What was being changed.
pub const Change = enum {
    settings,
    layout,
    zone,
    source,
    name,

    fn lead(self: Change) []const u8 {
        return switch (self) {
            .settings => "Not saved",
            .layout => "Layout not changed",
            .zone => "Time zone not changed",
            .source => "Automatic time not changed",
            .name => "Name not changed",
        };
    }
};

pub const Standing = union(enum) {
    saved,
    unsaved,
    failed: struct { change: Change, reason: Reason },

    pub fn line(self: Standing) []const u8 {
        return switch (self) {
            .saved => "Saved.",
            .unsaved => "Unsaved changes.",
            .failed => |f| failed_lines[@backingInt(f.change)][@backingInt(f.reason)],
        };
    }
};

/// Every failure's line, put together once from its two halves.
const failed_lines = lines: {
    const changes = std.enums.values(Change);
    const reasons = std.enums.values(Reason);
    var table: [changes.len][reasons.len][]const u8 = undefined;
    for (changes) |change| {
        for (reasons) |reason| {
            table[@backingInt(change)][@backingInt(reason)] = change.lead() ++ ": " ++ reason.says() ++ ".";
        }
    }
    const frozen = table;
    break :lines frozen;
};

const testing = std.testing;

test "a refused change is said, with what and why" {
    const failed = Standing{ .failed = .{ .change = .settings, .reason = .no_service } };
    try testing.expectEqualStrings("Not saved: settings service not running.", failed.line());

    const layout = Standing{ .failed = .{ .change = .layout, .reason = .refused } };
    try testing.expectEqualStrings("Layout not changed: value refused.", layout.line());

    const zone = Standing{ .failed = .{ .change = .zone, .reason = .not_written } };
    try testing.expectEqualStrings("Time zone not changed: could not write settings.", zone.line());

    const name = Standing{ .failed = .{ .change = .name, .reason = .refused } };
    try testing.expectEqualStrings("Name not changed: value refused.", name.line());
}

test "saved and unsaved say so" {
    try testing.expectEqualStrings("Saved.", (Standing{ .saved = {} }).line());
    try testing.expectEqualStrings("Unsaved changes.", (Standing{ .unsaved = {} }).line());
}
