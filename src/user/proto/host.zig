//! The protocol as the host tests of other programs see it: the settings
//! schema alone, which is plain types and needs no system calls. A program's
//! pure half that reads settings types is tested against this in place of
//! the whole protocol.

pub const settings = @import("schema.zig");

test {
    _ = @import("schema.zig");
}
