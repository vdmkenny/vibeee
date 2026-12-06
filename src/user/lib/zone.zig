//! This process's time zone: read from the settings the first time a time is
//! shown, and again when the caller is told the setting changed.
//!
//! The I/O half of wall-clock time; `time.zig` holds the pure half, which
//! takes the rule as a parameter.

const tz = @import("lib").tz;
const settings = @import("proto").settings;

var current: ?tz.Place = null;

/// The zone's name and rule, read once.
pub fn here() tz.Place {
    return current orelse refresh();
}

/// Read the setting again. For a program that watches the `time` domain.
pub fn refresh() tz.Place {
    const place = settings.load("time").zone.place();
    current = place;
    return place;
}
