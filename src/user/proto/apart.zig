//! A text field of a request that may not fit the request: carried in it
//! when it is short enough, and otherwise in a shared segment the request
//! carries as a handle, with its length still in the request.
//!
//! Pure and host-tested; `net.ResolveReq` places a name this way.

pub const Field = struct {
    /// How many bytes fit in the request itself.
    room: usize,
    /// The longest the field may be at all.
    longest: usize,

    pub fn carried(self: Field, len: usize) bool {
        return len <= self.room;
    }

    /// The field: `in_request`'s front, or `segment`'s when it travels
    /// apart. None for a length no field has, or a segment missing or short
    /// of it.
    pub fn of(self: Field, len: usize, in_request: []const u8, segment: ?[]const u8) ?[]const u8 {
        if (len == 0 or len > self.longest) return null;
        if (self.carried(len)) return if (in_request.len >= len) in_request[0..len] else null;
        const apart = segment orelse return null;
        if (apart.len < len) return null;
        return apart[0..len];
    }
};

const testing = @import("std").testing;

test "a field is read from the request, or from the segment beside it" {
    const name: Field = .{ .room = 4, .longest = 10 };
    try testing.expectEqualStrings("abc", name.of(3, "abcd", null).?);
    try testing.expectEqualStrings("abcdefgh", name.of(8, "abcd", "abcdefghXX").?);
    // Too long to carry, and no segment, or a segment short of it.
    try testing.expectEqual(@as(?[]const u8, null), name.of(8, "abcd", null));
    try testing.expectEqual(@as(?[]const u8, null), name.of(8, "abcd", "abcdefg"));
    // A length no field has.
    try testing.expectEqual(@as(?[]const u8, null), name.of(0, "abcd", null));
    try testing.expectEqual(@as(?[]const u8, null), name.of(11, "abcd", "abcdefghijkl"));
}
