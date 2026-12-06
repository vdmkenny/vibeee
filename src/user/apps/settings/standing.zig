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
};

/// What was being changed.
pub const Change = enum { settings, layout };

pub const Standing = union(enum) {
    saved,
    unsaved,
    failed: struct { change: Change, reason: Reason },

    pub fn line(self: Standing) []const u8 {
        return switch (self) {
            .saved => "Saved settings apply at once.",
            .unsaved => "Unsaved changes.",
            .failed => |f| switch (f.change) {
                .settings => switch (f.reason) {
                    .no_service => "Not saved: the settings service is not running.",
                    .refused => "Not saved: the settings service refused a value.",
                    .not_written => "Not saved: the settings could not be written.",
                },
                .layout => switch (f.reason) {
                    .no_service => "Layout not changed: the settings service is not running.",
                    .refused => "Layout not changed: the settings service refused it.",
                    .not_written => "Layout not changed: the settings could not be written.",
                },
            },
        };
    }
};

const testing = std.testing;

test "a refused change is said, with what and why" {
    const failed = Standing{ .failed = .{ .change = .settings, .reason = .no_service } };
    try testing.expectEqualStrings("Not saved: the settings service is not running.", failed.line());

    const layout = Standing{ .failed = .{ .change = .layout, .reason = .refused } };
    try testing.expectEqualStrings("Layout not changed: the settings service refused it.", layout.line());
}

test "saved and unsaved say so" {
    try testing.expectEqualStrings("Saved settings apply at once.", (Standing{ .saved = {} }).line());
    try testing.expectEqualStrings("Unsaved changes.", (Standing{ .unsaved = {} }).line());
}
