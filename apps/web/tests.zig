//! The browser's host side: addresses, the protocol, encodings, what a page
//! reads as, and where its words go. Everything here is arithmetic over text,
//! so none of it needs the machine, the parser or a window to be tested.

test {
    _ = @import("url.zig");
    _ = @import("http.zig");
    _ = @import("charset.zig");
    _ = @import("cookie.zig");
    _ = @import("cookie_date.zig");
    _ = @import("base64.zig");
    _ = @import("form.zig");
    _ = @import("page.zig");
    _ = @import("layout.zig");
    _ = @import("media.zig");
    _ = @import("css.zig");
    _ = @import("blocklist.zig");
    _ = @import("punycode.zig");
    _ = @import("suffix.zig");
    _ = @import("suffix_list_test.zig");
    _ = @import("links.zig");
    _ = @import("storage.zig");
}
