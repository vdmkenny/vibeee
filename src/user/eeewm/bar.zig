//! The taskbar: what is open, where, and what the machine is doing.
//!
//! One tab per desktop, named after the window last used there rather than
//! numbered. A number tells you nothing about what is behind it; a name tells
//! you whether it is the thing you are looking for, which is the only question
//! anyone asks of a taskbar.
//!
//! A desktop holding more than one window shows a stack marker and opens a
//! menu of them. Choosing one switches desktop and focuses that window in a
//! single action, because those are never separately wanted.
//!
//! Server-drawn rather than a client: it is furniture, it must stay correct
//! while a client is wedged, and giving it a surface of its own would cost a
//! megabyte and a half to save nothing. design/10-gui.md §4.4.

const std = @import("std");
const bindings = @import("ulib").bindings;
const command = @import("ulib").command;
const notes = @import("ulib").notes;
const anchors = @import("proto").anchors;
const info = @import("ulib").info;
const dir = @import("ulib").dir;
const file = @import("ulib").file;
const time = @import("ulib").time;
const lib = @import("lib");
const opening = @import("proto").opening;
const paths = @import("ulib").paths;
const str = @import("lib").str;
const draw = @import("eui").draw;
const layout = @import("layout.zig");
const status = @import("status.zig");
const popover = @import("eui").popover;
const slider = @import("eui").slider;
const strip = @import("eui").strip;
const audio = @import("proto").audio;
const eui_icon = @import("eui").icon;
const eui_keys = @import("eui").keys;
const eui_text = @import("eui").text;
const graph = @import("lib").audiograph;
const ipv4 = @import("lib").ipv4;
const net = @import("proto").net;
const netconfig = @import("ulib").netconfig;
const panes = @import("proto").panes;
const platform = @import("proto").platform;
const sys = @import("sys");
const theme = @import("eui").theme;

const ui = @import("eui").widget;

const settings = @import("config.zig");

const Rect = draw.Rect;
const Surface = draw.Surface;

/// Where the band sits. One function answers it and everything else asks,
/// because the bar's position appears in painting, in hit testing, in where a
/// menu drops and in how much room the tiles get, and four copies of that
/// arithmetic is four chances to disagree.
pub fn band(screen_w: i32, screen_h: i32) Rect {
    const at = edge(screen_h);
    // As wide as the screen, because that is what it is: given no width, a
    // caller cutting the band out of the desktop cut nothing, and the strip
    // was filled with the wallpaper on every repaint and covered again a
    // moment later, which on a panel with one buffer is a flash of the
    // desktop colour across the bar.
    return .{ .x = 0, .y = at.y, .w = screen_w, .h = at.h };
}

/// How tall the strip is and where its top edge sits: the band without its
/// width, for the questions that are only about the vertical.
fn edge(screen_h: i32) struct { y: i32, h: i32 } {
    const height = theme.current().bar_height;
    return switch (settings.current().bar) {
        .top => .{ .y = 0, .h = height },
        .bottom => .{ .y = screen_h - height, .h = height },
    };
}

/// The area left for windows.
pub fn contentArea(screen_w: i32, screen_h: i32) Rect {
    const height = theme.current().bar_height;
    const top = settings.current().bar == .top;
    return .{
        .x = 0,
        .y = if (top) height else 0,
        .w = screen_w,
        .h = screen_h - height,
    };
}

/// Whether a point is on the bar. Vertical only: the strip spans the width.
pub fn contains(y: i32, screen_h: i32) bool {
    const at = edge(screen_h);
    return y >= at.y and y < at.y + at.h;
}

/// Widest a tab gets. Narrow enough that several fit, wide enough that a name
/// is usually legible rather than an ellipsis.
/// Chosen against a twelve pixel face, so they are asked for at whatever
/// size the interface is drawn: a tab that stayed a hundred and thirty-two
/// pixels wide while its label doubled would hold half a name.
fn tabMaxWidth() i32 {
    return theme.enlarged(132);
}
fn tabMinWidth() i32 {
    return theme.enlarged(56);
}
/// The stack marker's column, shown only on a tab holding more than one.
fn markerWidth() i32 {
    return theme.enlarged(12);
}
/// The button that adds a desktop, after the last tab.
fn addWidth() i32 {
    return theme.enlarged(18);
}

/// The V button: the applications menu, top left. A classic start button,
/// because a tiling manager still needs a way to start something without
/// knowing a command name.
pub fn launchWidth() i32 {
    return theme.enlarged(26);
}

/// What the V menu offers: applications first, then what to do with the
/// session. A start menu that could only start things would leave no way to
/// stop, and on a machine with one screen there is nowhere else to go.
/// What a thing in the launcher is for.
///
/// Listed as they gain something, like the settings sections: a category
/// with nothing under it is a heading the machine cannot fill. The list is
/// what makes a growing set of programs stay findable, because the answer to
/// "where is it" stops being "somewhere in this column".
pub const Category = enum {
    tools,
    system,
    session,

    pub fn parse(name: []const u8) ?Category {
        for (std.enums.values(Category)) |which| {
            if (std.mem.eql(u8, which.title(), name)) return which;
        }
        return null;
    }

    pub fn title(self: Category) []const u8 {
        return switch (self) {
            .tools => "Tools",
            .system => "System",
            .session => "Session",
        };
    }

    /// The picture beside the name. What the drawer holds rather than what
    /// one thing in it is: programs, the machine itself, and leaving.
    pub fn icon(self: Category) eui_icon.Icon {
        return switch (self) {
            .tools => .apps,
            .system => .sliders,
            .session => .power,
        };
    }
};

pub const Item = struct {
    label: []const u8,
    category: Category,
    /// The picture beside it, where it is not the icon the program carries.
    mark: ?eui_icon.Mark = null,
    action: Kind,

    pub const Kind = union(enum) {
        /// Spawn a program: path, then argv[0], then what to tell it. The
        /// argument is how one entry opens a program somewhere particular
        /// rather than wherever it opens by default.
        run: struct { path: []const u8, name: []const u8, arg: []const u8 = "" },
        /// A drawn rule, not selectable.
        separator,
        /// Give the display back and return to the shell that started us.
        quit,
        /// Stop with the memory alive, and come back to the same session.
        sleep,
        reboot,
        power_off,
    };
};

pub const items = [_]Item{
    .{ .label = "eTerm", .category = .tools, .action = .{ .run = .{ .path = "/bin/eterm", .name = "eterm" } } },
    .{ .label = "Pad", .category = .tools, .action = .{ .run = .{ .path = "/bin/pad", .name = "pad" } } },
    .{ .label = "Files", .category = .tools, .action = .{ .run = .{ .path = "/bin/efm", .name = "efm" } } },
    .{ .label = "Calc", .category = .tools, .action = .{ .run = .{ .path = "/bin/calc", .name = "calc" } } },
    .{ .label = "Viewer", .category = .tools, .action = .{ .run = .{ .path = "/bin/eimg", .name = "eimg" } } },
    .{ .label = "Mines", .category = .tools, .action = .{ .run = .{ .path = "/bin/mines", .name = "mines" } } },
    .{ .label = "Draw", .category = .tools, .action = .{ .run = .{ .path = "/bin/draw", .name = "draw" } } },
    .{ .label = "Monitor", .category = .system, .action = .{ .run = .{ .path = "/bin/monitor", .name = "monitor" } } },
    .{ .label = "Settings", .category = .system, .action = .{ .run = .{ .path = "/bin/settings", .name = "settings" } } },
    .{ .label = "About", .category = .system, .mark = .icon(.about), .action = .{ .run = .{ .path = "/bin/settings", .name = "settings", .arg = "about" } } },
    .{ .label = "Exit to shell", .category = .session, .mark = .icon(.exit), .action = .quit },
    .{ .label = "Sleep", .category = .session, .mark = .icon(.moon), .action = .sleep },
    .{ .label = "Restart", .category = .session, .mark = .icon(.reload), .action = .reboot },
    .{ .label = "Shut down", .category = .session, .mark = .icon(.power), .action = .power_off },
};

/// Whether a key produced a character somebody meant to type.
///
/// Anything that is not a control character. This machine's own keyboard is
/// Belgian AZERTY, where the accented letters are unshifted keys on the number
/// row: a field that took only ASCII could not be typed into with the keys the
/// machine has.
fn printable(codepoint: u32) bool {
    if (codepoint < ' ' or codepoint == 0x7F) return false;
    // The C1 block, which no key means as text.
    if (codepoint >= 0x80 and codepoint < 0xA0) return false;
    return codepoint <= 0x10FFFF;
}

/// What has been typed into the launcher's field.
///
/// Short on purpose: this is a name being narrowed down, not a sentence, and
/// a field that can hold more than a name invites one. The toolkit's buffer
/// rather than a second one written here, so a character is a character and
/// not a byte: on this keyboard one letter is often two of those.
const QUERY_BYTES = 32;
var query_storage: [QUERY_BYTES]u8 = @splat(0);
var launcher_query: eui_text.Buffer = .{ .bytes = &query_storage };

/// Append what a key produced, as UTF-8. False when it would not fit, which
/// the caller has to notice: dropping what somebody typed without saying so is
/// worse than refusing it.
fn queryPush(codepoint: u32) bool {
    const scalar = std.math.cast(u21, codepoint) orelse return false;
    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(scalar, &utf8) catch return false;
    return launcher_query.insert(launcher_query.len, utf8[0..n]);
}

/// Take back the last character, whole. Half of an accented letter is not a
/// letter.
fn queryBackspace() bool {
    if (launcher_query.len == 0) return false;
    launcher_query.remove(launcher_query.before(launcher_query.len), launcher_query.len);
    return true;
}

// ---------------------------------------------------------------------------
// Finding
//
// What somebody is looking for is as often a window they left open, or
// something the manager can already do, as it is a program. So typing looks
// in all three and ranks what comes back together, and each row says which
// source it came from. Browsing by category is what a growing list of
// programs is for; it is not what a search is for.
// ---------------------------------------------------------------------------

/// How many results are shown at once. The panel holds about this many rows,
/// and a ranked list whose tail nobody reads is a list that ranked for
/// nothing.
const MAX_FOUND = 12;

/// How many rows the panel ever holds: one category's worth, or a page of
/// results, whichever is more. One number, so every scratch array in here is
/// the same size and none of them can be the short one.
const MAX_LAUNCHER_ROWS = @max(MAX_FOUND, items.len);

const Found = struct {
    label: []const u8,
    /// Where the row came from, in the words that place it: the category, the
    /// desktop, or the chord that does the same thing.
    note: []const u8,
    hit: ui.MenuItem.Run,
    /// A picture of its own, for a row that has one. Everything else takes
    /// the one its sort carries.
    mark: ?eui_icon.Mark = null,
    score: i32,
    at: usize,
    what: What,

    /// What choosing the row does, and what sort of thing it is.
    ///
    /// One value for both: an enum saying which sort beside a union carrying
    /// what to do named the same five things twice, and a row could be
    /// labelled one sort while doing another.
    const What = union(enum) {
        /// The nth entry of `items`.
        entry: usize,
        /// A place inside a program: which program, and which of its places.
        /// Drawn with that program's own picture, because what a result is
        /// inside is as much of the answer as what it is called.
        place: struct { program: usize, anchor: usize },
        /// The nth window, which is focused and brought into view.
        window: usize,
        /// Something the manager can do, named by the same table the keys
        /// and the help pane read.
        verb: bindings.Action,
        /// The nth of the files gathered when the launcher opened, opened by
        /// whatever opens its sort of thing rather than by being named a
        /// program.
        file: usize,

        /// The picture for a row that has none of its own. A window is a
        /// window whatever is in it, and something the keys can do is a key.
        fn mark(self: What) eui_icon.Mark {
            return .icon(switch (self) {
                .entry, .place => .apps,
                .window => .maximised,
                .verb => .keyboard,
                // A file's picture comes from what it is, so a row that
                // reaches here is one whose sort was not recognised.
                .file => .document,
            });
        }
    };
};

var found: [MAX_FOUND]Found = undefined;
var found_count: usize = 0;
/// How many matched in all, which is not how many are shown: the footer says
/// both, so a list that stops at twelve says that it did.
var found_total: usize = 0;
/// How many things were looked at, so the footer can say what the search was
/// out of rather than just what it found.
var found_sources: usize = 0;

/// Offer one candidate to the list of results.
///
/// Insertion into a fixed row of the best so far, rather than a sort of
/// everything: the panel shows twelve, the sources hold a few dozen, and a
/// scratch array of every match would be the largest thing on this stack for
/// the sake of rows nobody sees.
fn offer(candidate: Found) void {
    found_total += 1;

    var at = found_count;
    while (at > 0) : (at -= 1) {
        const above = found[at - 1];
        if (!lessThan(candidate, above)) break;
        if (at < MAX_FOUND) found[at] = above;
    }

    if (at >= MAX_FOUND) return;
    found[at] = candidate;
    if (found_count < MAX_FOUND) found_count += 1;
}

fn lessThan(a: Found, b: Found) bool {
    if (a.score != b.score) return a.score > b.score;
    if (a.hit.at != b.hit.at) return a.hit.at < b.hit.at;
    if (a.label.len != b.label.len) return a.label.len < b.label.len;
    return a.at < b.at;
}

/// Look through everything for what has been typed.
///
/// Called when the query changes rather than when the panel is drawn: the
/// answer is the same until somebody types, and a search that runs every pass
/// is a search that runs sixty times a second for nothing.
fn refreshFound(desktop: *const layout.Desktop) void {
    found_count = 0;
    found_total = 0;
    found_sources = 0;

    const typed = launcher_query.slice();

    // Two columns is what a category of short names wants and what a ranked
    // list cannot have: a result carries where it came from as well as its
    // name, and half a panel is not wide enough for both.
    launcher.columns = if (typed.len == 0) LAUNCHER_COLUMNS else 1;

    if (typed.len == 0) return;

    var seq: usize = 0;

    for (items, 0..) |item, index| {
        if (item.action == .separator or !entry_present[index]) continue;
        found_sources += 1;
        seq += 1;
        const hit = lib.find.match(item.label, typed) orelse continue;
        offer(.{
            .label = item.label,
            .note = item.category.title(),
            .hit = runOf(hit),
            .mark = entryMark(index),
            .score = hit.score,
            .at = seq,
            .what = .{ .entry = index },
        });
    }

    // The places inside programs, which the programs themselves declare.
    // Somebody looking for the wallpaper is looking for a thing with a name,
    // not for the program that happens to contain it.
    for (anchors.all, 0..) |program, program_index| {
        if (!anchor_present[program_index]) continue;
        for (program.anchors, 0..) |anchor, anchor_index| {
            found_sources += 1;
            seq += 1;
            const hit = lib.find.match(anchor.says, typed) orelse continue;
            offer(.{
                .label = anchor.says,
                .note = program.name,
                .hit = runOf(hit),
                .mark = .icon(program.mark),
                .score = hit.score,
                .at = seq,
                .what = .{ .place = .{ .program = program_index, .anchor = anchor_index } },
            });
        }
    }

    // What is in /home, drawn with the picture its sort of file gets and
    // said with the words the recogniser uses for it.
    for (files[0..file_count], 0..) |*one, index| {
        found_sources += 1;
        seq += 1;
        const hit = lib.find.match(one.name(), typed) orelse continue;
        offer(.{
            .label = one.name(),
            .note = one.what.says(),
            .hit = runOf(hit),
            .mark = .firstOf(null, &one.icon, eui_icon.forFamily(one.what.family())),
            .score = hit.score,
            .at = seq,
            .what = .{ .file = index },
        });
    }

    for (desktop.windows, 0..) |window, index| {
        if (!window.used) continue;
        found_sources += 1;
        seq += 1;
        const name = desktop.windows[index].name();
        const hit = lib.find.match(name, typed) orelse continue;
        offer(.{
            .label = name,
            .note = desktopSaid(window.tag),
            .hit = runOf(hit),
            .score = hit.score,
            .at = seq,
            .what = .{ .window = index },
        });
    }

    // Everything the keyboard can do, findable by name. The chord comes with
    // it, so the launcher is also where somebody learns there was a key for
    // what they just went looking for.
    for (bindings.all) |binding| {
        found_sources += 1;
        seq += 1;
        const hit = lib.find.match(binding.says, typed) orelse continue;
        offer(.{
            .label = binding.says,
            .note = binding.chord,
            .hit = runOf(hit),
            .score = hit.score,
            .at = seq,
            .what = .{ .verb = binding.action },
        });
    }
}

fn runOf(hit: lib.find.Match) ui.MenuItem.Run {
    return .{ .at = @intCast(hit.at), .len = @intCast(hit.len) };
}

/// Which desktop a window is on, in the words and the numbers the tabs use.
fn desktopSaid(tag: u8) []const u8 {
    const names = comptime blk: {
        var out: [layout.MAX_DESKTOPS][]const u8 = undefined;
        for (&out, 0..) |*name, i| {
            name.* = std.fmt.comptimePrint("desktop {d}", .{layout.numberOf(@as(u8, @intCast(i)))});
        }
        break :blk out;
    };
    return names[@min(tag, names.len - 1)];
}

/// Which category the launcher is showing.
var launcher_category: Category = .tools;
/// The categories themselves are a list like any other, so they are one.
var launcher_rail: ui.Menu = .{ .ground = .sunken };

/// How many things are under a category, which is what makes the rail worth
/// reading rather than just worth clicking.
fn countIn(which: Category) usize {
    var n: usize = 0;
    var offered: Offered = .{ .category = which };
    while (offered.next()) |_| n += 1;
    return n;
}

/// The rail's rows: every category, with how much is behind it.
fn categoryItems(into: []ui.MenuItem) []ui.MenuItem {
    var n: usize = 0;
    for (std.enums.values(Category)) |which| {
        if (n == into.len or countIn(which) == 0) continue;
        // The name and its picture, and no count. A number beside a category
        // claims to say how much is in it, and what it would be counting is
        // this table rather than what is installed on the machine.
        into[n] = .{ .label = which.title(), .mark = .icon(which.icon()) };
        n += 1;
    }
    return into[0..n];
}

/// What the launcher's own indices mean: the nth row of the shown category
/// is which entry of `items`.
var launcher: ui.Menu = .{ .columns = LAUNCHER_COLUMNS };

/// What the bar has put over the screen, if anything.
///
/// One at a time. Opening any of these puts away whatever stood before it,
/// which is a thing this shape says and a flag per panel cannot: with a flag
/// each, every place that paints, hit tests, moves a highlight or puts a
/// panel away has to name all of them, and the one left out is the panel the
/// pointer stops following.
const Panel = union(enum) {
    none,
    /// The programs this machine can start.
    launcher,
    /// The windows on one tab, named by that tab.
    windows: u8,
    /// What one of the readings at the right end has to say.
    status: status.Indicator,
    /// The session ending, waiting for the windows to close. Not modal:
    /// the windows' own questions about unsaved work are answered with it
    /// open, so a click outside it reaches them, and nothing else opens
    /// over it.
    ending,

    /// Which reading is open, when one is. The four status panels are the
    /// same kind of thing to their callers: a reading that opens from its
    /// icon and closes on the next click.
    fn reading(self: Panel) ?status.Indicator {
        return switch (self) {
            .status => |which| which,
            else => null,
        };
    }
};

var showing: Panel = .none;
var window_menu: ui.Menu = .{};
/// The bar has keyboard focus, so arrows move between tabs rather than
/// reaching whatever window is focused.
var keyboard_focus = false;
var focus_tab: u8 = 0;
/// Which reading at the right end the keyboard is on, if it has walked past
/// the last tab. The bar is one traversal from the button at one end to the
/// clock at the other: a reading reachable only by pointer is a reading that
/// stops working when the touchpad does.
///
/// Named rather than numbered, and walked along the list that is drawn: a
/// machine with no pack and no lamp shows no battery, and a number counting
/// every reading there could be would stop on it anyway.
var focus_status: ?status.Indicator = null;

pub fn hasFocus() bool {
    return keyboard_focus;
}

/// Whether anything is open over the bar. Every panel it can put on the
/// screen counts: the caller uses this to decide whether the overlay has to
/// be drawn again, and one left out is one that disappears on the next
/// repaint.
pub fn menuOpen() bool {
    return showing != .none;
}

/// Whether what is open takes every click. All but the ending's panel: it
/// waits on the windows' own questions, and those are answered by clicking
/// them.
pub fn modal() bool {
    return showing != .none and showing != .ending;
}

/// The files a person might be looking for, gathered when the launcher
/// opens rather than while they type: a directory read per keystroke is a
/// seek per keystroke, and this machine's medium is behind a card reader.
///
/// Only under the person's home, and only two levels of it. Everything else
/// on this machine is the system's own, and somebody looking for the kernel
/// is not looking for it in a launcher.
const FILES_MAX = 64;
const FILE_PATH_MAX = 96;

const FoundFile = struct {
    path: [FILE_PATH_MAX]u8 = @splat(0),
    path_len: u8 = 0,
    /// Where the name starts within the path, so a row can say the name
    /// large and where it lives small without holding both.
    name_at: u8 = 0,
    what: lib.kind.Kind = .data,
    /// The icon a program carries.
    icon: ?[eui_icon.BYTES]u8 = null,

    fn pathSlice(self: *const FoundFile) []const u8 {
        return self.path[0..self.path_len];
    }

    fn name(self: *const FoundFile) []const u8 {
        return self.path[self.name_at..self.path_len];
    }
};

var files: [FILES_MAX]FoundFile = @splat(.{});
var file_count: usize = 0;

fn gatherFiles() void {
    file_count = 0;
    walk(@import("ulib").env.home(), 1);
}

/// One directory, and its own directories to `depth` more.
fn walk(where: []const u8, depth: u8) void {
    var names: [1024]u8 = undefined;
    var listing = dir.Listing{};
    dir.read(where, &names, &listing) catch return;

    for (listing.items()) |entry| {
        if (file_count == files.len) return;
        if (std.mem.eql(u8, entry.name, dir.PARENT)) continue;

        var joined: [FILE_PATH_MAX]u8 = undefined;
        const path = paths.join(where, entry.name, &joined);
        if (path.len > FILE_PATH_MAX) continue;

        if (entry.is_dir) {
            if (depth > 0) walk(path, depth - 1);
            continue;
        }

        // Known by name, without reading: this runs over every file under
        // /home. Programs are known by their directory, and only they are
        // read, for their icon.
        const program = command.onPath(command.DEFAULT_PATH, where);
        var one = FoundFile{
            .path_len = @intCast(path.len),
            .name_at = @intCast(path.len - entry.name.len),
            .what = if (program) .program else lib.kind.fromName(entry.name) orelse .data,
            .icon = if (program) notes.read(eui_icon.Note, path) else null,
        };
        @memcpy(one.path[0..path.len], path);
        files[file_count] = one;
        file_count += 1;
    }
}

/// Which entries' programs this image has, and the icons they carry, read
/// when the bar begins. `/bin` is part of the root image and does not change
/// while it runs; an image configured without a program leaves its entry out.
var entry_present: [items.len]bool = @splat(true);
var entry_icons: [items.len]?[eui_icon.BYTES]u8 = @splat(null);
var anchor_present: [anchors.all.len]bool = @splat(true);

fn readEntries() void {
    for (items, &entry_present, &entry_icons) |item, *present, *icon| switch (item.action) {
        .run => |program| {
            present.* = file.factsOf(program.path) != null;
            if (present.* and item.mark == null) icon.* = notes.read(eui_icon.Note, program.path);
        },
        else => {},
    };
    for (anchors.all, &anchor_present) |program, *present| present.* = file.factsOf(program.path) != null;
}

/// The indexes of the entries offered in a category.
const Offered = struct {
    category: Category,
    at: usize = 0,

    fn next(self: *Offered) ?usize {
        while (self.at < items.len) {
            const index = self.at;
            self.at += 1;
            if (items[index].category == self.category and entry_present[index]) return index;
        }
        return null;
    }
};

fn entryMark(index: usize) eui_icon.Mark {
    const item = items[index];
    return .firstOf(item.mark, &entry_icons[index], item.category.icon());
}

/// Open the applications menu, from the V button or a key.
pub fn openLauncher(desktop: *const layout.Desktop) void {
    if (showing == .ending) return;
    launcher_query.clear();
    gatherFiles();
    refreshFound(desktop);
    var rows: [MAX_LAUNCHER_ROWS]ui.MenuItem = undefined;
    launcher.selectFirst(menuItems(&rows));
    showing = .launcher;
    keyboard_focus = true;
}

/// The rows on show: everything in the chosen category, or everything the
/// query matches whatever category it is in.
///
/// Typing crosses categories on purpose. Somebody who types "set" is not
/// saying which drawer to look in, and a search that only looked in the
/// drawer already open would be a search that finds nothing most of the time.
fn menuItems(out: []ui.MenuItem) []ui.MenuItem {
    var n: usize = 0;

    if (launcher_query.len == 0) {
        var offered: Offered = .{ .category = launcher_category };
        while (offered.next()) |index| {
            if (n == out.len) break;
            out[n] = .{ .label = items[index].label, .mark = entryMark(index) };
            n += 1;
        }
        return out[0..n];
    }

    // Ranked across every source, each row saying which it came from and
    // what in it matched.
    for (found[0..found_count]) |one| {
        if (n == out.len) break;
        out[n] = .{
            .label = one.label,
            .mark = one.mark orelse one.what.mark(),
            .hit = one.hit,
            .detail = one.note,
        };
        n += 1;
    }

    if (n == 0 and out.len > 0) {
        out[0] = .{ .label = "Nothing matches", .kind = .disabled };
        n = 1;
    }
    return out[0..n];
}

/// What a row of the launcher does when it is chosen.
///
/// Two lists wear the same rows: one category in order, or what the query
/// found across every source. Which of them is on show decides what a row
/// number means, and nothing else in here has to know that.
fn launcherChoice(row: usize) ?Found.What {
    if (launcher_query.len != 0) {
        if (row >= found_count) return null;
        return found[row].what;
    }

    var n: usize = 0;
    var offered: Offered = .{ .category = launcher_category };
    while (offered.next()) |index| : (n += 1) {
        if (n == row) return .{ .entry = index };
    }
    return null;
}

/// The launcher, floating over the middle of the screen.
///
/// Not a menu hanging off the V button: it is the one panel a person opens
/// without pointing at anything, usually from the keyboard, and a panel that
/// appears where the eyes already are is a panel that is read faster than one
/// that appears in a corner. It floats over the desktop rather than replacing
/// it, so what you were doing is still there behind it.
const Launcher = struct {
    panel: Rect,
    /// Where a query is typed, and what it would find.
    field: Rect,
    rail: Rect,
    list: Rect,
    /// What is on show and what the keys do, along the bottom.
    footer: Rect,
};

/// The size the design fixes, at a hundred per cent. Small enough that the
/// desktop stays legible around it, wide enough for two columns of names.
/// The height is the most it may take rather than what it always takes: a
/// panel of empty grey under five apps is a panel that looks broken.
const LAUNCHER_WIDTH: i32 = 460;
const LAUNCHER_HEIGHT: i32 = 300;
const LAUNCHER_RAIL: i32 = 108;
const LAUNCHER_COLUMNS: u8 = 2;

/// How tall the panel wants to be: the field it is typed into, the rows it
/// has to show, and the strip along the bottom.
fn wantedHeight() i32 {
    const t = theme.current();
    const field_h = t.control_height + t.padding;
    const footer_h = Surface.textHeight() + t.padding * 2;

    const shown: i32 = if (launcher_query.len == 0)
        // Browsing, in columns: the rail is as long as the longest of them.
        @intCast(@max(perColumn(countIn(launcher_category)), std.enums.values(Category).len))
    else
        // Ranked, one column, and at least the line that says there is
        // nothing rather than a panel with no body at all.
        @intCast(@max(found_count, 1));

    return field_h + shown * ui.rowHeight() + 2 + footer_h;
}

/// How many rows a category takes when it is dealt into the launcher's
/// columns, which is what decides how tall the list is.
fn perColumn(count: usize) usize {
    const columns: usize = LAUNCHER_COLUMNS;
    return @divCeil(count, columns);
}

fn launcherPanel(width: i32, height: i32) Launcher {
    const t = theme.current();

    // The design's size, or the screen's if that is smaller: a panel wider
    // than the machine it is on is a panel with its right half missing.
    const margin = t.menu_padding * 2;
    const panel_w = @min(theme.enlarged(LAUNCHER_WIDTH), width - margin);
    const most = @min(theme.enlarged(LAUNCHER_HEIGHT), height - edge(height).h - margin);

    // As tall as what it is showing, and never taller than the design's own
    // size. The top stays where the tallest panel's top would be, so a list
    // that grows and shrinks as somebody types does not move the field they
    // are typing into.
    const panel_h = @min(most, wantedHeight());
    const panel = Rect{
        .x = @divTrunc(width - panel_w, 2),
        .y = @divTrunc(height - most, 2),
        .w = panel_w,
        .h = panel_h,
    };

    const field = Rect{ .x = panel.x, .y = panel.y, .w = panel.w, .h = t.control_height + t.padding };
    const rail_w = @min(theme.enlarged(LAUNCHER_RAIL), @divTrunc(panel.w, 3));
    const footer_h = Surface.textHeight() + t.padding * 2;
    const footer = Rect{
        .x = panel.x,
        .y = panel.bottom() - footer_h,
        .w = panel.w,
        .h = footer_h,
    };

    return .{
        .panel = panel,
        .field = field,
        .rail = .{ .x = panel.x, .y = field.bottom(), .w = rail_w, .h = footer.y - field.bottom() },
        .list = .{
            .x = panel.x + rail_w,
            .y = field.bottom(),
            .w = panel.w - rail_w,
            .h = footer.y - field.bottom(),
        },
        .footer = footer,
    };
}

/// Where the rows are drawn. A query takes the rail's room as well, because
/// what is on show is then everything that matches rather than one category.
fn launcherList(at: Launcher) Rect {
    if (launcher_query.len == 0) return at.list;
    return .{ .x = at.rail.x, .y = at.rail.y, .w = at.panel.w, .h = at.rail.h };
}

/// The strip along the bottom: what is on show, and what the keys do.
///
/// The count is the honest one. A ranked list that stops at twelve says so,
/// because a search that quietly dropped the thing being looked for is worse
/// than one that says there was more.
fn paintLauncherFooter(surface: Surface, area: Rect) void {
    var said: [40]u8 = @splat(0);
    var line = str.Builder{ .buf = &said };

    if (launcher_query.len == 0) {
        line.text(launcher_category.title());
        line.text(", ");
        line.number(countIn(launcher_category));
        line.text(" of ");
        line.number(items.len);
    } else {
        line.number(found_total);
        line.text(" of ");
        line.number(found_sources);
        line.text(" match");
    }

    // The same strip every window with keys along its bottom draws.
    eui_keys.bar(surface, area, launcherKeys(), line.done());
}

/// The keys the launcher's footer names, for what is on show.
fn launcherKeys() []const eui_keys.Key {
    if (launcher_query.len == 0) return &BROWSE_KEYS;
    if (highlightedIsFile()) return &FIND_FILE_KEYS;
    return &FIND_KEYS;
}

/// Whether the row under the cursor is a file, which is what decides
/// whether the keys along the bottom mention the second thing it can do.
fn highlightedIsFile() bool {
    if (launcher.selected >= found_count) return false;
    return found[launcher.selected].what == .file;
}

const BROWSE_KEYS = [_]eui_keys.Key{
    .{ .key = "tab", .label = "category", .press = .{ .key = .{ .code = .tab } } },
    .{ .key = "\u{21B5}", .label = "run", .press = .{ .key = .{ .code = .enter } } },
    .{ .key = "esc", .label = "close", .press = .{ .key = .{ .code = .escape } } },
};

const FIND_KEYS = [_]eui_keys.Key{
    .{ .key = "\u{21B5}", .label = "run", .press = .{ .key = .{ .code = .enter } } },
    .{ .key = "esc", .label = "close", .press = .{ .key = .{ .code = .escape } } },
};

/// What a file row can do, which is one thing more than anything else here.
const FIND_FILE_KEYS = [_]eui_keys.Key{
    .{ .key = "\u{21B5}", .label = "open", .press = .{ .key = .{ .code = .enter } } },
    .{ .key = "shift+\u{21B5}", .label = "folder", .press = .{ .key = .{ .code = .enter, .mods = .{ .shift = true } } } },
    .{ .key = "esc", .label = "close", .press = .{ .key = .{ .code = .escape } } },
};

/// The strip along the top: what typing would do, and what has been typed.
fn paintLauncherField(surface: Surface, area: Rect) void {
    const t = theme.current();
    surface.fill(area, t.surface_hot);
    surface.fill(.{ .x = area.x, .y = area.bottom() - 1, .w = area.w, .h = 1 }, t.line);

    const text_y = area.y + @divTrunc(area.h - Surface.textHeight(), 2);
    var x = area.x + t.menu_padding;

    surface.icon(x, Surface.iconTopFor(text_y), .search, t.text_dim);
    x += Surface.iconSize() + t.gap;

    const typed = launcher_query.slice();
    if (typed.len == 0) {
        surface.text(x, text_y, "type to find an app, a file, a window or a command", t.text_dim);
        return;
    }

    surface.text(x, text_y, typed, t.text);
    // The caret after what has been typed, so a query being edited looks like
    // a query being edited.
    surface.fill(.{
        .x = x + Surface.textWidth(typed) + 2,
        .y = text_y,
        .w = 2,
        .h = Surface.textHeight(),
    }, t.text);
}

/// The tag one step along the row of existing desktops, wrapping.
fn neighbourTab(desktop: *const layout.Desktop, tag: u8, step: i32) u8 {
    var buf: [layout.MAX_DESKTOPS]u8 = undefined;
    const list = desktop.activeList(&buf);
    if (list.len == 0) return tag;

    const at = desktop.positionOf(tag) orelse return list[0];
    const count: i32 = @intCast(list.len);
    return list[@intCast(@mod(@as(i32, @intCast(at)) + step + count, count))];
}

/// Take keyboard control of the bar, starting on the current desktop's tab.
pub fn focus(desktop: *const layout.Desktop) void {
    keyboard_focus = true;
    focus_tab = desktop.tag;
    focus_status = null;
    if (showing != .ending) showing = .none;
}

pub fn unfocus() void {
    keyboard_focus = false;
    focus_status = null;
    if (showing != .ending) showing = .none;
}

// ---------------------------------------------------------------------------
// Geometry
//
// One place computes where a tab is, and both painting and hit testing use it.
// Two copies of this arithmetic is how a taskbar ends up activating the tab
// next to the one that was clicked.
// ---------------------------------------------------------------------------

/// Where the tabs sit, worked out once.
///
/// Every answer runs the whole status layout, which measures the clock and
/// the battery reading: asked per tab, one repaint of a bar with nine
/// desktops laid the status strip out eleven times and measured the same
/// two strings twenty-two times.
const Tabs = struct {
    each: i32,
    y: i32,
    h: i32,

    fn measure(width: i32, height: i32, count: u8) Tabs {
        const t = theme.current();
        var buf: [status.MAX]status.Slot = undefined;
        const slots = statusSlots(width, height, &buf);
        const available = status.leftEdge(.{ .x = 0, .y = 0, .w = width, .h = 0 }, slots) -
            launchWidth() - addWidth();
        const each = @divTrunc(available, @as(i32, @max(count, 1)));
        return .{
            .each = @max(tabMinWidth(), @min(each, tabMaxWidth())),
            .y = edge(height).y,
            .h = t.bar_height - 1,
        };
    }

    fn at(self: Tabs, index: u8) Rect {
        return .{
            .x = launchWidth() + @as(i32, index) * self.each,
            .y = self.y,
            .w = self.each,
            .h = self.h,
        };
    }
};

fn launchRect(screen_h: i32) Rect {
    const t = theme.current();
    return .{ .x = 0, .y = edge(screen_h).y, .w = launchWidth(), .h = t.bar_height - 1 };
}

fn tabRect(width: i32, height: i32, count: u8, index: u8) Rect {
    return Tabs.measure(width, height, count).at(index);
}

// ---------------------------------------------------------------------------
// Painting
// ---------------------------------------------------------------------------

pub fn paint(surface: Surface, width: i32, height: i32, desktop: *const layout.Desktop) void {
    const t = theme.current();
    const at = edge(height);
    const area = Rect{ .x = 0, .y = at.y, .w = width, .h = at.h };
    const top = settings.current().bar == .top;

    surface.fill(.{ .x = 0, .y = area.y, .w = width, .h = t.bar_height }, t.bar);
    // A hairline on whichever edge faces the windows, so the separation reads
    // the same whichever end the bar is at.
    surface.fill(.{
        .x = 0,
        .y = if (top) area.y + t.bar_height - 1 else area.y,
        .w = width,
        .h = 1,
    }, t.bar_line);

    paintLaunch(surface, height);

    var tags: [layout.MAX_DESKTOPS]u8 = undefined;
    const shown = desktop.activeList(&tags);
    const tabs = Tabs.measure(width, height, @intCast(shown.len));
    for (shown, 0..) |tag, position| {
        paintTab(surface, tabs.at(@intCast(position)), desktop, tag);
    }

    paintAdd(surface, width, height, desktop);
    paintStatus(surface, width, height);
}

/// What the bar shows about the machine, and where.
///
/// One list, read by the painter and by the hit test, so a screen too narrow
/// for all of them drops the same one from both.
pub fn statusSlots(width: i32, height: i32, into: []status.Slot) []status.Slot {
    const area = Rect{ .x = 0, .y = edge(height).y, .w = width, .h = theme.current().bar_height };
    var wanted: [status.MAX]status.Indicator = undefined;
    return status.place(area, shownNow(&wanted), into);
}

/// In the order they sit, and only what this machine has: a desktop with no
/// pack should not carry an empty battery, and the row is the same list the
/// hit test reads. What is furthest left goes first on a narrow screen,
/// which is why the clock is last.
fn shownNow(into: []status.Indicator) []status.Indicator {
    var count: usize = 0;
    for ([_]status.Indicator{ .network, .sound, .battery, .clock }) |which| {
        if (count == into.len) break;
        // The power indicator stands for the pack and for the panel's lamp.
        // A machine with no battery but a backlight still has something to
        // change behind it, and hiding it would hide the brightness.
        if (which == .battery and pack == null and lamp == null) continue;
        into[count] = which;
        count += 1;
    }
    return into[0..count];
}

fn paintStatus(surface: Surface, width: i32, height: i32) void {
    const t = theme.current();
    var buf: [status.MAX]status.Slot = undefined;
    for (statusSlots(width, height, &buf)) |slot| {
        switch (slot.which) {
            .clock => {
                const open = showing.reading() == .clock;
                if (open) surface.fill(slot.area, t.accent);
                paintClock(surface, slot.area, open);
            },
            .network => paintNetwork(surface, slot.area),
            .sound => paintSound(surface, slot.area),
            .battery => paintBattery(surface, slot.area),
        }

        // Where the keyboard is, said the way every other control says it.
        if (keyboard_focus and focus_status == slot.which) {
            ui.paintFocusRing(surface, slot.area.inset(1), t.accent);
        }
    }
}

fn addRect(width: i32, height: i32, desktop: *const layout.Desktop) Rect {
    const t = theme.current();
    var tags: [layout.MAX_DESKTOPS]u8 = undefined;
    const shown = desktop.activeList(&tags);
    const last = tabRect(width, height, @intCast(shown.len), @intCast(shown.len - 1));
    return .{ .x = last.right(), .y = edge(height).y, .w = addWidth(), .h = t.bar_height - 1 };
}

/// A plus, drawn rather than lettered: at this size two strokes read better
/// than a glyph, and it is unambiguous in any font.
fn paintAdd(surface: Surface, width: i32, height: i32, desktop: *const layout.Desktop) void {
    if (desktop.firstInactive() == null) return;

    const t = theme.current();
    const area = addRect(width, height, desktop);
    const cx = area.x + @divTrunc(area.w, 2);
    const cy = area.y + @divTrunc(area.h, 2);

    surface.fill(.{ .x = cx - 4, .y = cy, .w = 9, .h = 1 }, t.bar_text);
    surface.fill(.{ .x = cx, .y = cy - 4, .w = 1, .h = 9 }, t.bar_text);
}

/// Menus, drawn after everything else.
///
/// A dropdown reaches below the bar and over the tiles, so painting it with
/// the strip would put it under whatever is drawn next. Overlays go last, by
/// definition.
/// Move an open menu's highlight to whatever the pointer is over.
///
/// True when it changed, so the manager knows to repaint. Motion does not
/// otherwise repaint anything, which is what keeps moving the pointer cheap.
pub fn hover(x: i32, y: i32, width: i32, height: i32, desktop: *const layout.Desktop) bool {
    switch (showing) {
        .none => return false,

        .windows => |tab| {
            var buf: [layout.MAX_WINDOWS]usize = undefined;
            const list = desktop.windowsOn(tab, &buf);

            var rows: [layout.MAX_WINDOWS]ui.MenuItem = undefined;
            for (list, 0..) |index, k| rows[k] = .{ .label = desktop.windows[index].name() };

            const before = window_menu.selected;
            window_menu.hover(menuRect(width, height, desktop, tab), rows[0..list.len], x, y);
            return window_menu.selected != before;
        },

        .launcher => {
            var rows: [MAX_LAUNCHER_ROWS]ui.MenuItem = undefined;
            const before = launcher.selected;
            const at = launcherPanel(width, height);

            var cat_rows: [MAX_LAUNCHER_ROWS]ui.MenuItem = undefined;
            const cats = categoryItems(&cat_rows);

            // Moving over a category shows it, which is what makes the rail
            // browsable rather than something to click through.
            const on_rail = if (launcher_query.len == 0) ui.Menu.rowAt(at.rail, cats, x, y) else null;
            if (on_rail) |row| {
                launcher_rail.selected = row;
                if (Category.parse(cats[row].label)) |which| {
                    if (which != launcher_category) {
                        launcher_category = which;
                        launcher.selected = 0;
                    }
                }
                return true;
            }
            launcher.hover(launcherList(at), menuItems(&rows), x, y);
            return launcher.selected != before;
        },

        .status => |which| switch (which) {
            .network => {
                var rows: [NET_ROWS]ui.MenuItem = undefined;
                const before = net_menu.selected;
                net_menu.hover(netPanel(width, height), netItems(&rows), x, y);
                return net_menu.selected != before;
            },
            .sound => {
                var rows: [SOUND_ROWS]ui.MenuItem = undefined;
                const before = sound_menu.selected;
                sound_menu.hover(strip.below(soundPanel(width, height)), soundItems(&rows), x, y);
                return sound_menu.selected != before;
            },
            .battery => {
                var rows: [POWER_ROWS]ui.MenuItem = undefined;
                const before = power_menu.selected;
                power_menu.hover(powerRows(powerPanel(width, height)), powerItems(&rows), x, y);
                return power_menu.selected != before;
            },
            // Nothing in the clock's panel can be chosen, so there is no
            // highlight for the pointer to move.
            .clock => return false,
        },

        .ending => {
            var rows: [ENDING_ROWS]ui.MenuItem = undefined;
            const before = ending_menu.selected;
            ending_menu.hover(endingPanel(width, height), endingItems(&rows), x, y);
            return ending_menu.selected != before;
        },
    }
}

/// Where whatever is open sits, or nothing when nothing is.
///
/// So that a caller repainting the desktop under a panel can ask whether
/// it went anywhere near it: without that, a terminal printing lines with
/// the launcher open rebuilt and redrew the whole panel on every line.
pub fn panelArea(width: i32, height: i32, desktop: *const layout.Desktop) Rect {
    return switch (showing) {
        .none => .{},
        .windows => |tab| menuRect(width, height, desktop, tab),
        .launcher => launcherPanel(width, height).panel,
        .status => |which| switch (which) {
            .network => netPanel(width, height),
            .sound => soundPanel(width, height),
            .battery => powerPanel(width, height),
            .clock => clockPanel(width, height),
        },
        .ending => endingPanel(width, height),
    };
}

pub fn paintOverlay(surface: Surface, width: i32, height: i32, desktop: *const layout.Desktop) void {
    switch (showing) {
        .none => {},

        .windows => |tab| {
            var buf: [layout.MAX_WINDOWS]usize = undefined;
            const list = desktop.windowsOn(tab, &buf);

            var rows: [layout.MAX_WINDOWS]ui.MenuItem = undefined;
            for (list, 0..) |index, k| rows[k] = .{ .label = desktop.windows[index].name() };

            window_menu.paint(surface, menuRect(width, height, desktop, tab), rows[0..list.len]);
        },

        .launcher => {
            const t = theme.current();
            var rows: [MAX_LAUNCHER_ROWS]ui.MenuItem = undefined;
            const at = launcherPanel(width, height);

            paintLauncherField(surface, at.field);

            var cat_rows: [MAX_LAUNCHER_ROWS]ui.MenuItem = undefined;
            // The rail goes when a query does the choosing: what is on show is
            // then everything that matches, and a category highlighted beside
            // it would be pointing at the wrong thing.
            if (launcher_query.len == 0) {
                launcher_rail.paint(surface, at.rail, categoryItems(&cat_rows));
            }
            launcher.paint(surface, launcherList(at), menuItems(&rows));
            paintLauncherFooter(surface, at.footer);

            // One edge around the whole panel, drawn last so the parts inside
            // it cannot paint over it.
            surface.frame(at.panel, t.bar_line);
        },

        .status => |which| switch (which) {
            .network => paintNetMenu(surface, width, height),
            .sound => paintSoundMenu(surface, width, height),
            .battery => paintPowerMenu(surface, width, height),
            .clock => paintClockMenu(surface, width, height),
        },

        .ending => {
            var rows: [ENDING_ROWS]ui.MenuItem = undefined;
            ending_menu.paint(surface, endingPanel(width, height), endingItems(&rows));
        },
    }
}

/// The launcher button, which carries the system's own mark.
fn paintLaunch(surface: Surface, height: i32) void {
    const t = theme.current();
    const area = launchRect(height);

    const open = showing == .launcher;
    if (open) surface.fill(area, t.accent);
    surface.iconCentred(area, .logo, if (open) t.accent_text else t.bar_text);
    surface.fill(.{ .x = area.right() - 1, .y = area.y + 2, .w = 1, .h = area.h - 4 }, t.bar_line);
}

/// A menu drops away from the bar: down from a bar at the top, up from one at
/// the bottom. Dropping it off the screen would be the alternative.
fn dropFrom(anchor: Rect, height: i32, size: Rect) Rect {
    const t = theme.current();
    var area = size;
    area.x = anchor.x;
    area.y = switch (settings.current().bar) {
        .top => t.bar_height,
        .bottom => height - t.bar_height - area.h,
    };
    return area;
}

/// Whether the manager's modifier is down, for the number chips.
var super_held = false;

/// Record the modifier's state. True when it changed, which is the caller's
/// cue to repaint the bar.
pub fn setSuperHeld(held: bool) bool {
    if (super_held == held) return false;
    super_held = held;
    return true;
}

fn paintTab(surface: Surface, area: Rect, desktop: *const layout.Desktop, tag: u8) void {
    const index = tag;
    const t = theme.current();
    const current = desktop.tag == index;
    const held = keyboard_focus and focus_tab == index;

    if (current) surface.fill(area, t.accent);
    if (held and !current) surface.fill(area, t.surface_hot);

    const color = if (current) t.accent_text else t.bar_text;
    const count = desktop.countOn(index);

    // The name of what is there, not the number of where it is.
    const label = if (desktop.representative(index)) |w|
        desktop.windows[w].name()
    else
        "empty";

    const text_area = Rect{
        .x = area.x + t.padding,
        .y = area.y,
        .w = area.w - t.padding * 2 - (if (count > 1) markerWidth() else 0),
        .h = area.h,
    };

    const clipped = surface.clipped(text_area);
    clipped.text(
        text_area.x,
        area.y + @divTrunc(area.h - Surface.textHeight(), 2),
        if (label.len == 0) "untitled" else label,
        // A desktop with nothing on it reads quieter, but only where quieter
        // is still legible: on the accent ground the dim ink is grey on blue,
        // and the tab you are looking at is the one that has to be readable.
        if (count == 0 and !current) t.text_dim else color,
    );

    if (super_held) {
        var digit: [1]u8 = .{'0' + layout.numberOf(tag)};
        surface.clipped(area).text(
            area.right() - markerWidth(),
            area.y + @divTrunc(area.h - Surface.textHeight(), 2),
            &digit,
            if (current) t.accent_text else t.text_dim,
        );
    } else
    // A desktop showing one window at full size says so, because otherwise
    // the tab of a stack of three and the tab of a stack of three with two
    // of them hidden are the same tab.
    if (count > 1) {
        if (desktop.tag == index and desktop.isMaximised()) {
            surface.icon(
                area.right() - markerWidth(),
                area.y + @divTrunc(area.h - Surface.iconSize(), 2),
                .maximised,
                color,
            );
        } else {
            paintStackMarker(surface, area, color);
        }
    }

    // A hairline between tabs, so two adjacent ones do not read as one. Full
    // height, because an inset one draws a notch into the accent rather than
    // an edge between two tabs.
    surface.fill(.{ .x = area.right() - 1, .y = area.y, .w = 1, .h = area.h }, t.bar_line);
}

/// Three short rules, the mark everything uses for "there is a list behind
/// this". Drawn rather than taken from the font: at this size a glyph is a
/// smudge, and three rules are three rules at any size.
fn paintStackMarker(surface: Surface, area: Rect, color: draw.Color) void {
    const width = markerWidth() - 3;
    const x = area.right() - markerWidth() + 1;
    const spacing = 3;
    var y = area.y + @divTrunc(area.h - (spacing * 2 + 1), 2);

    for (0..3) |_| {
        surface.fill(.{ .x = x, .y = y, .w = width, .h = 1 }, color);
        y += spacing;
    }
}

/// Which keyboard layout the keys mean, in the two letters the layout gives
/// for the purpose. Always shown: a machine whose keycaps disagree with its
/// layout is one where this is the first thing worth checking.
// ---------------------------------------------------------------------------
// Network
//
// What the machine is connected to, behind the one icon that says whether it
// is connected at all. The interface rows report rather than act, because
// there is nothing on a wire to change that the settings do not own; the
// networks a radio has heard are rows that join, the way the Settings pane's
// list and `net join` do, and the last row goes where the settings are.
// ---------------------------------------------------------------------------

var net_menu: ui.Menu = .{};
var ifaces: [MAX_IFACES]net.Listed = undefined;
var iface_texts: [MAX_IFACES][16]u8 = undefined;
var iface_count: usize = 0;
/// The first radio among them, and what it has heard.
var radio_index: ?usize = null;
var heard: [MAX_HEARD]net.Network = undefined;
var heard_texts: [MAX_HEARD][24]u8 = undefined;
var heard_count: usize = 0;
/// How many the service has, against how many are shown.
var heard_total: usize = 0;
var more_text: [24]u8 = undefined;

const MAX_IFACES = net.MAX_IFACES;
/// How many networks the menu offers: the strongest few, since netd hands
/// them over strongest first. A menu as long as the air is crowded is one
/// that covers the screen in a busy place, and what somebody wants from the
/// bar is the network they are near.
const MAX_HEARD = 5;
/// How far the menu counts what it is not showing, so "so many more" is a
/// number rather than a guess. Past this it stops asking.
const MAX_COUNTED = 32;
const NET_ROWS = MAX_IFACES + 1 + MAX_HEARD + 3;

fn netWidth() i32 {
    return theme.enlarged(216);
}

fn readNetwork() void {
    iface_count = if (net.interfaces(&ifaces)) |listed| listed.len else 0;
    radio_index = null;
    for (0..iface_count) |i| {
        if (ifaces[i].iface.kind == .radio) {
            radio_index = i;
            break;
        }
    }
    heard_count = 0;
    heard_total = 0;
    if (radio_index != null) {
        while (heard_count < MAX_HEARD) : (heard_count += 1) {
            heard[heard_count] = net.networkAt(heard_count) orelse break;
        }
        // The rest are counted and not kept: the menu says how many it is
        // leaving out, and the pane is where they are all listed.
        heard_total = heard_count;
        while (heard_total < MAX_COUNTED) : (heard_total += 1) {
            _ = net.networkAt(heard_total) orelse break;
        }
    }
}

/// The service said something changed: an address, a link, a network heard.
pub fn networkChanged() void {
    readNetwork();
}

/// Read it once at startup, before the first paint: the event only says what
/// changed after it, and a bar drawn before the first change would show an
/// empty menu until something moved.
pub fn begin() void {
    readNetwork();
    readEntries();
}

/// What the bar's icon shows: the interface actually carrying the network,
/// and whether anything is.
///
/// A radio that is only listening is not a connection. Drawing the air's icon
/// lit while a cable does the work says the opposite of what is happening, and
/// a machine with a radio fitted has one fitted whether or not it has joined
/// anything.
fn networkFace() struct { icon: eui_icon.Icon, live: bool } {
    var radio_carries = false;
    for (0..iface_count) |i| {
        if (ifaces[i].iface.up == 0 or ifaces[i].address.addr == 0) continue;
        // A cable that is carrying is the connection, ahead of a radio that
        // also is: it is the one somebody chose by plugging it in.
        if (ifaces[i].iface.kind != .radio) return .{ .icon = .ethernet, .live = true };
        radio_carries = true;
    }
    if (radio_carries) return .{ .icon = .wifi, .live = true };

    // Nothing is carrying. The icon says which way this machine goes when
    // something does, so that joining a network is not a change of shape.
    return .{ .icon = if (radio_index != null) .wifi else .ethernet, .live = false };
}

fn netItems(into: []ui.MenuItem) []ui.MenuItem {
    var count: usize = 0;
    for (0..iface_count) |i| {
        if (count == into.len) break;
        const address = ifaces[i].address.addr;
        const radio = ifaces[i].iface.kind == .radio;
        var detail: []const u8 = undefined;
        if (ifaces[i].iface.enabled == 0) {
            detail = "off";
        } else if (address != 0) {
            detail = ipv4.text(address, iface_texts[i][0..15]);
        } else if (radio and ifaces[i].iface.channel != 0) {
            var spelled = str.Builder{ .buf = &iface_texts[i] };
            spelled.text("channel ");
            spelled.number(ifaces[i].iface.channel);
            detail = spelled.done();
        } else {
            detail = if (ifaces[i].iface.up != 0) "no address" else "no link";
        }
        into[count] = .{
            .label = net.nameOf(&ifaces[i].iface),
            // The rows say what is; changing it is the settings' business.
            .kind = .disabled,
            .mark = .icon(if (radio) .wifi else .ethernet),
            .detail = detail,
        };
        count += 1;
    }

    if (count == 0 and into.len > 0) {
        into[count] = .{ .label = "No interfaces", .kind = .disabled, .mark = .icon(.ethernet) };
        count += 1;
    }

    // What the radio has heard, each a row that joins it.
    if (radio_index != null and heard_count > 0 and count + 1 + heard_count <= into.len) {
        into[count] = .{ .kind = .separator };
        count += 1;
        for (0..heard_count) |i| {
            var spelled = str.Builder{ .buf = &heard_texts[i] };
            spelled.text(heard[i].strength());
            spelled.text(", ");
            spelled.text(heard[i].security.spell());
            into[count] = .{
                .label = heard[i].name(),
                .kind = if (heard[i].security.joinable()) .item else .disabled,
                .mark = .icon(.wifi),
                .detail = spelled.done(),
            };
            count += 1;
        }
    }

    // What is not shown says so, and goes where the rest of them are. A
    // list silently cut is a list somebody scrolls for and never finds.
    if (heard_total > heard_count and count < into.len) {
        var spelled = str.Builder{ .buf = &more_text };
        spelled.number(@intCast(heard_total - heard_count));
        spelled.text(" more networks");
        into[count] = .{ .label = spelled.done(), .mark = .icon(.wifi) };
        count += 1;
    }

    if (count + 2 <= into.len) {
        into[count] = .{ .kind = .separator };
        into[count + 1] = .{ .label = "Network settings", .mark = .icon(.sliders) };
        count += 2;
    }
    return into[0..count];
}

/// Which heard network a menu row is, if it is one.
fn heardAt(row: usize) ?usize {
    const first = iface_count + 1;
    if (radio_index == null or heard_count == 0 or row < first or row >= first + heard_count) return null;
    return row - first;
}

/// Join a heard network: at once when it is open, and through the Settings
/// pane, which asks for the key, when it is protected. The pane opens on the
/// network section, so the row that was chosen here is the list it shows.
fn joinHeard(index: usize) void {
    const network = &heard[index];
    if (network.security != .open) {
        _ = sys.spawnDetached("/bin/settings", &.{ "settings", "network" }) catch {};
        return;
    }
    const radio = radio_index orelse return;
    var model = netconfig.Model.load();
    const ssid = lib.wifi.Ssid.of(network.name()) orelse return;
    if (model.join(radio, ssid, .none)) model.save() catch {};
}

fn netPanel(width: i32, height: i32) Rect {
    var buf: [status.MAX]status.Slot = undefined;
    const slots = statusSlots(width, height, &buf);

    var anchor = Rect{ .x = width, .y = edge(height).y, .w = 0, .h = theme.current().bar_height };
    for (slots) |slot| {
        if (slot.which == .network) anchor = slot.area;
    }

    var rows: [NET_ROWS]ui.MenuItem = undefined;
    const list = netItems(&rows);

    return popover.place(
        anchor,
        netWidth(),
        ui.Menu.sizeFor(list, netWidth()).h,
        .{ .x = 0, .y = 0, .w = width, .h = height },
        if (settings.current().bar == .top) .below else .above,
    );
}

fn paintNetwork(surface: Surface, area: Rect) void {
    const t = theme.current();
    const open = showing.reading() == .network;
    const face = networkFace();
    const ink = if (open)
        t.accent_text
    else if (face.live) t.bar_text else t.text_dim;

    if (open) surface.fill(area, t.accent);
    surface.iconCentred(area, face.icon, ink);
}

fn paintNetMenu(surface: Surface, width: i32, height: i32) void {
    var rows: [NET_ROWS]ui.MenuItem = undefined;
    net_menu.paint(surface, netPanel(width, height), netItems(&rows));
}

// ---------------------------------------------------------------------------
// Sound
//
// The level and the outputs, behind the one icon in the bar that says whether
// the machine can be heard. What is asked of the service is cached, because a
// paint happens whenever the pointer moves and the answers change only when
// somebody changes them.
// ---------------------------------------------------------------------------

var sound_menu: ui.Menu = .{};
var level: audio.VolumeInfo = .{ .percent = 0, .muted = 0 };
/// What to go back to. Silence is a level of zero rather than a flag beside
/// one, so unmuting has to remember what it was before it was nothing.
var level_before_silence: u8 = 50;
/// Which port each row names, filled by the same walk that builds the rows.
/// A rule names none. Kept beside the rows rather than worked out again,
/// because a second walk that disagreed would pick the wrong output.
var row_ports: [MAX_PORTS + 4]u16 = @splat(graph.NONE);
var sound_ports: [MAX_PORTS]audio.PortInfo = undefined;
var sound_port_count: usize = 0;
/// Each port's name with the device it belongs to in front of it, spelled
/// once when the ports are read: a machine with two sound cards has two
/// ports called "out", and a menu offering two rows of that names neither.
/// Kept here because a row's label is a slice and has to outlive the menu.
var sound_port_names: [MAX_PORTS][audio.PORT_SPELLED_MAX]u8 = undefined;
var sound_port_name_len: [MAX_PORTS]u8 = @splat(0);

/// Enough for the outputs and inputs a machine of this size has, plus the
/// programs playing through them.
const MAX_PORTS = 12;
/// Every port, and the headings and the settings row around them.
const SOUND_ROWS = MAX_PORTS + 4;
fn soundWidth() i32 {
    return theme.enlarged(224);
}

/// The strip above the rows: the icon, the slider and the percentage, inside
/// the same inset the rows below it use.
/// What the bar re-reads on the clock's own timer: what changes on its own
/// and has no event to say so. The network has one, and arrives through
/// `networkChanged` instead.
pub fn refresh() void {
    readSound();
    readPower();
}

// ---------------------------------------------------------------------------
// Battery
//
// What is left, and whether it is filling or emptying. The menu behind it
// carries the backlight, which is the one power setting a person changes
// often enough to want it in the bar.
// ---------------------------------------------------------------------------

var pack: ?platform.Battery = null;
var charge: u32 = 0;

fn readBattery() void {
    pack = platform.battery();
    charge = if (pack) |p| platform.charge(p) orelse 0 else 0;
}

fn paintBattery(surface: Surface, area: Rect) void {
    const t = theme.current();
    const open = showing.reading() == .battery;

    if (open) surface.fill(area, t.accent);

    // No pack, but a lamp: the picture says what the menu is about rather
    // than drawing an empty battery on a machine that has none.
    const p = pack orelse {
        if (lamp == null) return;
        surface.iconCentred(area, .display, if (open) t.accent_text else t.bar_text);
        return;
    };

    const icon_x = area.x + t.menu_padding;
    const icon_y = area.y + @divTrunc(area.h - Surface.iconSize(), 2);

    // Low enough that it is a thing to act on takes the warning colour, which
    // is the firmware's own threshold rather than a number chosen here.
    const low = p.low != 0 and p.remaining != platform.Battery.UNKNOWN and p.remaining <= p.low;
    const critical = p.critical != 0 or low;
    const ink = if (open)
        t.accent_text
    else if (critical)
        t.warning
    else
        t.bar_text;

    const which = eui_icon.battery(p.state() == .charging, critical);
    surface.icon(icon_x, icon_y, which, ink);

    // The charge inside the outline the picture leaves hollow. The bolt and
    // the bang fill their own cell, so neither gets a level drawn through it.
    if (eui_icon.holdsCharge(which)) {
        const inside = eui_icon.battery_inside;
        const filled = @divTrunc(@as(i32, inside.w) * @as(i32, @intCast(@min(charge, 100))), 100);
        if (filled > 0) surface.fill(.{
            .x = icon_x + inside.x,
            .y = icon_y + inside.y,
            .w = filled,
            .h = inside.h,
        }, ink);
    }

    var text: [5]u8 = @splat(0);
    const spelled = percentText(&text, @intCast(@min(charge, 100)));
    surface.text(
        area.right() - t.menu_padding - Surface.textWidth(spelled),
        area.y + @divTrunc(area.h - Surface.textHeight(), 2),
        spelled,
        ink,
    );
}

// ---------------------------------------------------------------------------
// The power menu
//
// What the pack is doing, and the one thing about power a person changes
// often enough to want it two clicks away: how bright the panel is.
// ---------------------------------------------------------------------------

var power_menu: ui.Menu = .{};
var lamp: ?platform.Backlight = null;

/// The level to come back to when the lamp is pressed a second time.
var lamp_was: u32 = 0;

fn readPower() void {
    readBattery();
    lamp = platform.backlight();
}

/// The level as the panel counts them. Not a percentage: the steps are the
/// panel's, and a percentage rounded onto sixteen of them makes some of them
/// unreachable.
fn lampText(buf: []u8) []const u8 {
    const panel = lamp orelse return "";
    var line = str.Builder{ .buf = buf };
    line.number(panel.level);
    line.text(" of ");
    line.number(panel.max);
    return line.done();
}

fn setLamp(step: u32) void {
    lamp = platform.setBacklight(step) orelse lamp;
}

/// Down to the dimmest the panel still shows something, and back again.
///
/// The dimmest is one rather than zero: a backlight at zero is a black screen,
/// and a control that can turn the screen off from the bar is a control that
/// will turn the screen off by accident.
fn toggleDim() void {
    const panel = lamp orelse return;
    if (panel.level > 1) {
        lamp_was = panel.level;
        setLamp(1);
    } else {
        setLamp(if (lamp_was > 1) lamp_was else panel.max);
    }
}

/// The pack's state and what is left of it, the lamp, and the settings row.
const POWER_ROWS = 8;

fn powerItems(into: []ui.MenuItem) []ui.MenuItem {
    var count: usize = 0;

    if (pack) |p| {
        if (count < into.len) {
            into[count] = .{
                .label = p.stateLabel(),
                .kind = .disabled,
                .mark = .icon(.battery),
                .detail = chargeText(),
            };
            count += 1;
        }
        if (p.runtimeLeft()) |left| {
            if (count < into.len) {
                into[count] = .{ .label = "Time left", .kind = .disabled, .detail = leftText(left) };
                count += 1;
            }
        }
        if (p.health()) |percent| {
            if (count < into.len) {
                into[count] = .{ .label = "Health", .kind = .disabled, .detail = healthText(percent) };
                count += 1;
            }
        }
    } else if (count < into.len) {
        into[count] = .{ .label = "No battery", .kind = .disabled, .mark = .icon(.battery) };
        count += 1;
    }

    if (count + 2 <= into.len) {
        into[count] = .{ .kind = .separator };
        into[count + 1] = .{ .label = "Power settings", .mark = .icon(.sliders) };
        count += 2;
    }
    return into[0..count];
}

var charge_text: [8]u8 = @splat(0);
var left_text: [16]u8 = @splat(0);
var health_text: [8]u8 = @splat(0);

fn chargeText() []const u8 {
    return percentText(&charge_text, @intCast(@min(charge, 100)));
}

fn leftText(left: platform.Battery.Left) []const u8 {
    var line = str.Builder{ .buf = &left_text };
    line.duration(@as(usize, left.hours) * 3600 + @as(usize, left.minutes) * 60);
    return line.done();
}

fn healthText(percent: u32) []const u8 {
    return percentText(&health_text, @intCast(@min(percent, 100)));
}

fn powerWidth() i32 {
    return theme.enlarged(210);
}

fn powerPanel(width: i32, height: i32) Rect {
    var buf: [status.MAX]status.Slot = undefined;
    const slots = statusSlots(width, height, &buf);

    var anchor = Rect{ .x = width, .y = edge(height).y, .w = 0, .h = theme.current().bar_height };
    for (slots) |slot| {
        if (slot.which == .battery) anchor = slot.area;
    }

    var rows: [POWER_ROWS]ui.MenuItem = undefined;
    const rows_high = ui.Menu.sizeFor(powerItems(&rows), powerWidth()).h;

    return popover.place(
        anchor,
        powerWidth(),
        (if (lamp != null) strip.height() else 0) + rows_high,
        .{ .x = 0, .y = 0, .w = width, .h = height },
        if (settings.current().bar == .top) .below else .above,
    );
}

/// Where the rows start: under the strip when there is a panel to dim, and at
/// the top when there is not. A machine with no backlight gets no groove for
/// a level it cannot set.
fn powerRows(panel: Rect) Rect {
    return if (lamp == null) panel else strip.below(panel);
}

fn paintPowerMenu(surface: Surface, width: i32, height: i32) void {
    const t = theme.current();
    const panel = powerPanel(width, height);

    if (lamp) |panel_light| {
        const bar_area = strip.of(panel);
        var buf: [16]u8 = @splat(0);
        const spelled = lampText(&buf);

        surface.fill(bar_area, t.surface);
        surface.frame(bar_area, t.line);

        const button = strip.button(bar_area);
        surface.icon(
            button.x,
            button.y + @divTrunc(button.h - Surface.iconSize(), 2),
            .display,
            t.text,
        );

        const groove = strip.track(bar_area, spelled);
        ui.paintSlider(
            surface,
            groove,
            .{ .min = 1, .max = @intCast(panel_light.max) },
            @intCast(panel_light.level),
            .idle,
            false,
            .{},
        );

        const number = strip.reading(bar_area, spelled);
        surface.text(number.x, number.y, spelled, t.text);
    }

    var rows: [POWER_ROWS]ui.MenuItem = undefined;
    power_menu.paint(surface, powerRows(panel), powerItems(&rows));
}

fn readSound() void {
    level = audio.master() orelse .{ .percent = 0, .muted = 0 };
    sound_port_count = audio.ports(&sound_ports).len;
    for (sound_ports[0..sound_port_count], 0..) |*port, i| {
        sound_port_name_len[i] = @intCast(audio.spellPort(port, &sound_port_names[i]).len);
    }
}

/// Whether the machine is making no sound, whichever way it was silenced.
fn silent() bool {
    return level.muted != 0 or level.percent == 0;
}

/// Silence it, or put it back to what it was. Mute is a level of zero here
/// rather than a flag beside a level, because a slider reading seventy on a
/// machine making no noise is a slider that is lying.
fn toggleSilence() void {
    const ok = if (silent()) blk: {
        const back = if (level_before_silence == 0) 50 else level_before_silence;
        break :blk audio.setMaster(back, false);
    } else blk: {
        level_before_silence = level.percent;
        break :blk audio.setMaster(0, true);
    };
    if (ok) readSound();
}

/// The rows: what can be played out of, then what can be recorded from. A
/// port is marked when it is the one in use. Silencing is the picture beside
/// the slider rather than a row of its own, because it is a thing done to
/// the level and it belongs where the level is.
fn soundItems(into: []ui.MenuItem) []ui.MenuItem {
    var count: usize = 0;
    row_ports = @splat(graph.NONE);

    const put = struct {
        fn one(list: []ui.MenuItem, at: *usize, item: ui.MenuItem, port: u16) void {
            if (at.* == list.len) return;
            list[at.*] = item;
            if (at.* < row_ports.len) row_ports[at.*] = port;
            at.* += 1;
        }
    }.one;

    for ([_]graph.Direction{ .sink, .source }) |want| {
        var any = false;
        // By pointer: the name is a slice into the table, and a slice into a
        // copy that goes out of scope with the loop is a row with no label.
        for (sound_ports[0..sound_port_count], 0..) |*port, i| {
            if (port.direction != want) continue;
            // A rule between the groups, never above the first: the strip
            // above them is already a boundary.
            if (!any and count > 0) put(into, &count, .{ .kind = .separator }, graph.NONE);
            any = true;
            put(into, &count, .{
                .label = sound_port_names[i][0..sound_port_name_len[i]],
                // The tick says which one the machine is using; the others
                // carry nothing, and the column keeps them lined up.
                .mark = if (port.default != 0) .icon(.check) else null,
            }, port.id);
        }
    }

    return into[0..count];
}

fn soundPanel(width: i32, height: i32) Rect {
    var buf: [status.MAX]status.Slot = undefined;
    const slots = statusSlots(width, height, &buf);

    var anchor = Rect{ .x = width, .y = edge(height).y, .w = 0, .h = theme.current().bar_height };
    for (slots) |slot| {
        if (slot.which == .sound) anchor = slot.area;
    }

    var rows: [SOUND_ROWS]ui.MenuItem = undefined;
    const list = soundItems(&rows);
    const rows_high = ui.Menu.sizeFor(list, soundWidth()).h;

    return popover.place(
        anchor,
        soundWidth(),
        strip.height() + rows_high,
        .{ .x = 0, .y = 0, .w = width, .h = height },
        if (settings.current().bar == .top) .below else .above,
    );
}

fn paintSound(surface: Surface, area: Rect) void {
    const t = theme.current();
    const which = eui_icon.volume(level.percent, level.muted != 0);
    const inside = showing.reading() == .sound;

    if (inside) surface.fill(area, t.accent);
    surface.iconCentred(area, which, if (inside) t.accent_text else t.bar_text);
}

fn paintSoundMenu(surface: Surface, width: i32, height: i32) void {
    const t = theme.current();
    const panel = soundPanel(width, height);
    const bar_area = strip.of(panel);

    var text: [5]u8 = @splat(0);
    const spelled = percentText(&text, level.percent);

    surface.fill(bar_area, t.surface);
    surface.frame(bar_area, t.line);

    // The picture is the mute: pressing what says how loud it is is how a
    // person silences it.
    const button = strip.button(bar_area);
    surface.icon(
        button.x,
        button.y + @divTrunc(button.h - Surface.iconSize(), 2),
        eui_icon.volume(level.percent, level.muted != 0),
        t.text,
    );

    const groove = strip.track(bar_area, spelled);
    ui.paintSlider(surface, groove, .{ .min = 0, .max = 100 }, level.percent, .idle, false, .{});

    const number = strip.reading(bar_area, spelled);
    surface.text(number.x, number.y, spelled, t.text);

    var rows: [SOUND_ROWS]ui.MenuItem = undefined;
    sound_menu.paint(surface, strip.below(panel), soundItems(&rows));
}

/// What a row of the sound menu does. Every row names a port, and choosing
/// one makes it the default in its own direction.
///
/// Reads what the walk that built the rows left in `row_ports`, which the
/// hit test has just done.
fn chooseSound(row: usize) void {
    if (row >= row_ports.len) return;
    const port = row_ports[row];
    if (port == graph.NONE) return;
    if (audio.makeDefault(port)) readSound();
}

fn percentText(buf: []u8, value: u8) []const u8 {
    var n: usize = 0;
    if (value >= 100) {
        buf[n] = '1';
        n += 1;
    }
    if (value >= 10) {
        buf[n] = '0' + @as(u8, @intCast(value / 10 % 10));
        n += 1;
    }
    buf[n] = '0' + @as(u8, @intCast(value % 10));
    buf[n + 1] = '%';
    return buf[0 .. n + 2];
}

// ---------------------------------------------------------------------------
// The clock's menu
//
// The bar has room for five characters, and five characters cannot say which
// day it is or whether the clock has ever been set. On a machine whose
// backup battery died years ago, both of those are things somebody looking at
// the clock actually wants to know.
// ---------------------------------------------------------------------------

var clock_menu: ui.Menu = .{};

/// The lines, held rather than built into the rows: a menu item borrows the
/// text it is given, so the text has to outlive the call that draws it.
var clock_date: [40]u8 = @splat(0);
var clock_time: [16]u8 = @splat(0);
var clock_date_len: usize = 0;
var clock_time_len: usize = 0;
var clock_source: [40]u8 = @splat(0);
var clock_source_len: usize = 0;

pub fn clockOpen() bool {
    return showing.reading() == .clock;
}

/// Read the clock and spell it out. Called whenever the menu is drawn, since
/// the whole point of it is a reading that moves.
fn readClock() void {
    clock_date_len = 0;
    clock_time_len = 0;

    const us = sys.realtimeMicros() orelse return;
    const when = time.wall(@divFloor(us, 1_000_000));

    clock_date_len = time.dayOf(&clock_date, when).len;

    var face: [8]u8 = undefined;
    var clock = str.Builder{ .buf = &clock_time };
    clock.text(time.clockSecondsOf(&face, when));
    clock.text(" ");
    clock.text(when.shift.name);
    clock_time_len = clock.done().len;
}

/// Where the reading came from, asked once when the menu opens.
///
/// It changes when the time service lands an answer, not while somebody is
/// looking at a menu, and it costs a call to another process.
///
/// Said as a sentence rather than as the token the kernel keeps. "ntp" is
/// what the clock calls its source; "from a time server" is what it means,
/// and this is the one place a person reads it.
fn readClockSource() void {
    clock_source_len = 0;

    var raw: [16]u8 = @splat(0);
    const said = info.ask("clock", &raw);
    if (said.len == 0) return;

    const sources = [_][2][]const u8{
        .{ "ntp", "NTP" },
        .{ "rtc", "Hardware clock" },
        .{ "manual", "Manual" },
    };
    var line = str.Builder{ .buf = &clock_source };
    line.text("Source: ");
    for (sources) |source| {
        if (std.mem.eql(u8, said, source[0])) break line.text(source[1]);
    } else line.text(said);
    clock_source_len = line.done().len;
}

/// The date, the time, a rule and where the clock is set from.
const CLOCK_ROWS = 4;

fn clockItems(into: []ui.MenuItem) []ui.MenuItem {
    var n: usize = 0;

    if (clock_date_len == 0) {
        into[n] = .{ .label = "Clock not set", .kind = .disabled, .mark = .icon(.clock) };
        return into[0 .. n + 1];
    }

    into[n] = .{ .label = clock_date[0..clock_date_len], .kind = .disabled, .mark = .icon(.clock) };
    n += 1;
    into[n] = .{ .label = clock_time[0..clock_time_len], .kind = .disabled };
    n += 1;

    if (clock_source_len > 0 and n < into.len) {
        into[n] = .{ .kind = .separator };
        n += 1;
        into[n] = .{ .label = clock_source[0..clock_source_len], .kind = .disabled };
        n += 1;
    }
    return into[0..n];
}

fn clockPanel(width: i32, height: i32) Rect {
    var buf: [status.MAX]status.Slot = undefined;
    const slots = statusSlots(width, height, &buf);

    var anchor = Rect{ .x = width, .y = edge(height).y, .w = 0, .h = theme.current().bar_height };
    for (slots) |slot| {
        if (slot.which == .clock) anchor = slot.area;
    }

    var rows: [CLOCK_ROWS]ui.MenuItem = undefined;
    const shown = clockItems(&rows);
    const size = ui.Menu.sizeFor(shown, linesWidth(shown));

    return popover.place(
        anchor,
        size.w,
        size.h,
        .{ .x = 0, .y = 0, .w = width, .h = height },
        if (settings.current().bar == .top) .below else .above,
    );
}

/// As wide as the longest line it holds. A date is as long as its month's
/// name, so a fixed width would be too wide in May and too narrow in
/// September.
fn linesWidth(rows: []const ui.MenuItem) i32 {
    const t = theme.current();
    var widest: i32 = 0;
    for (rows) |row| {
        var w = Surface.textWidth(row.label) + ui.markWidth();
        if (row.detail.len > 0) w += t.menu_padding + Surface.textWidth(row.detail);
        widest = @max(widest, w);
    }
    return widest + t.menu_padding * 2;
}

fn paintClockMenu(surface: Surface, width: i32, height: i32) void {
    readClock();
    var rows: [CLOCK_ROWS]ui.MenuItem = undefined;
    clock_menu.paint(surface, clockPanel(width, height), clockItems(&rows));
}

fn paintClock(surface: Surface, area: Rect, open: bool) void {
    const t = theme.current();
    var buf: [8]u8 = undefined;
    const us = sys.realtimeMicros() orelse return;
    const face = time.clock(&buf, @divFloor(us, 1_000_000));
    surface.textCentred(area, face, if (open) t.accent_text else t.bar_text);
}

fn menuRect(width: i32, height: i32, desktop: *const layout.Desktop, tab: u8) Rect {
    var tags: [layout.MAX_DESKTOPS]u8 = undefined;
    const shown = desktop.activeList(&tags);
    const position = desktop.positionOf(tab) orelse 0;
    const anchor = tabRect(width, height, @intCast(shown.len), @intCast(position));
    // Every row is a window's name, so what the size depends on is how many
    // there are rather than what they say.
    var rows: [layout.MAX_WINDOWS]ui.MenuItem = @splat(.{});
    const count = @min(@as(usize, desktop.countOn(tab)), rows.len);
    return dropFrom(
        anchor,
        height,
        ui.Menu.sizeFor(rows[0..count], @max(anchor.w, tabMaxWidth())),
    );
}

// ---------------------------------------------------------------------------
// Input
// ---------------------------------------------------------------------------

/// Route a click. Returns true if the bar consumed it.
pub const Action = union(enum) {
    none,
    /// The bar consumed the click and nothing else need happen.
    consumed,
    /// Close this window, asking its client first.
    close_window: usize,
    /// Close this desktop and everything on it.
    close_desktop: u8,
    /// Show this window: the launcher found it by name, wherever it is.
    focus_window: usize,
    /// Something the keys can already do, named in the launcher instead.
    verb: bindings.Action,
    /// End the session and hand the display back.
    quit,
    /// Stop with the memory alive, and come back to the same session.
    sleep,
    reboot,
    power_off,
    /// A choice on the ending's panel.
    ending: EndingChoice,
};

pub fn click(x: i32, y: i32, width: i32, height: i32, right: bool, desktop: *layout.Desktop) Action {

    // A panel is modal while it is open: a click outside dismisses it rather
    // than doing two things at once.
    switch (showing) {
        .none => {},

        .launcher => {
            var rows: [MAX_LAUNCHER_ROWS]ui.MenuItem = undefined;
            const at = launcherPanel(width, height);
            if (launcher_query.len == 0 and at.rail.contains(x, y)) return .consumed;
            // A key of the footer is pressed, as the keyboard would press it.
            if (at.footer.contains(x, y)) {
                switch (eui_keys.pressAt(at.footer, launcherKeys(), x, y)) {
                    .key => |pressed| _ = launcherKey(pressed.code, 0, pressed.mods, desktop),
                    .none, .character => {},
                }
                const asked = takePending();
                return if (asked == .none) .consumed else asked;
            }
            const chosen = launcher.itemAt(launcherList(at), menuItems(&rows), x, y);
            showing = .none;
            keyboard_focus = false;
            // The row is the nth of the category being shown, not the nth of
            // everything: the mapping is the one the list was built with.
            if (chosen) |row| {
                if (launcherChoice(row)) |choice| return activate(choice);
            }
            return .consumed;
        },

        .windows => |tab| {
            var buf: [layout.MAX_WINDOWS]usize = undefined;
            const list = desktop.windowsOn(tab, &buf);
            const area = menuRect(width, height, desktop, tab);

            var rows: [layout.MAX_WINDOWS]ui.MenuItem = undefined;
            for (list, 0..) |index, k| rows[k] = .{ .label = desktop.windows[index].name() };

            const chosen = ui.Menu.rowAt(area, rows[0..list.len], x, y);
            showing = .none;
            if (chosen) |row| {
                // Right-click closes the window the row names; left-click goes
                // to it. Two verbs, one list, no second menu.
                if (right) return .{ .close_window = list[row] };
                desktop.viewWindow(list[row]);
            }
            return .consumed;
        },

        .status => |which| return statusClick(which, x, y, width, height),

        .ending => {
            const area = endingPanel(width, height);
            if (area.contains(x, y)) {
                var rows: [ENDING_ROWS]ui.MenuItem = undefined;
                const row = ui.Menu.rowAt(area, endingItems(&rows), x, y) orelse return .consumed;
                return endingChoice(row);
            }
            // The bar waits with it. Anywhere else is a window's, and its
            // question may be the one the ending is waiting on.
            return if (contains(y, height)) .consumed else .none;
        },
    }

    if (!contains(y, height)) return .none;

    var status_buf: [status.MAX]status.Slot = undefined;
    if (status.at(statusSlots(width, height, &status_buf), x, y)) |which| {
        openStatus(which);
        return .consumed;
    }

    if (launchRect(height).contains(x, y)) {
        openLauncher(desktop);
        return .consumed;
    }

    if (desktop.firstInactive() != null and addRect(width, height, desktop).contains(x, y)) {
        _ = desktop.addDesktop();
        return .consumed;
    }

    var tags: [layout.MAX_DESKTOPS]u8 = undefined;
    const shown = desktop.activeList(&tags);
    const tabs = Tabs.measure(width, height, @intCast(shown.len));
    for (shown, 0..) |tag, position| {
        const area = tabs.at(@intCast(position));
        if (!area.contains(x, y)) continue;

        // Right-click closes the desktop; the marker opens its menu; the rest
        // of the tab switches to it.
        if (right) return .{ .close_desktop = tag };

        if (desktop.countOn(tag) > 1 and x >= area.right() - markerWidth()) {
            openWindows(tag, desktop);
        } else {
            desktop.view(tag);
        }
        return .consumed;
    }

    return .consumed;
}

/// A click while one of the readings is open.
///
/// These panels read rather than act, bar the row that leads to the settings
/// and the sliders two of them carry. Any other click puts the panel away,
/// which is what makes them modal.
fn statusClick(which: status.Indicator, x: i32, y: i32, width: i32, height: i32) Action {
    switch (which) {
        .network => {
            var rows: [NET_ROWS]ui.MenuItem = undefined;
            const list = netItems(&rows);
            const chosen = ui.Menu.rowAt(netPanel(width, height), list, x, y);
            showing = .none;
            // A heard network joins; the last row is where the settings are.
            if (chosen) |row| {
                if (list[row].kind == .item) {
                    if (heardAt(row)) |index| {
                        joinHeard(index);
                    } else {
                        openSettings(settingsFor(which));
                    }
                }
            }
        },

        .sound => {
            const at = soundPanel(width, height);
            const bar_area = strip.of(at);
            if (strip.button(bar_area).contains(x, y)) {
                toggleSilence();
                return .consumed;
            }

            // The groove: dragging the level is the thing this menu is opened
            // for most often, and it stays open while it is done. Setting a
            // level on a silenced machine is asking to hear that level, so it
            // stops being silent and keeps where the pointer put it.
            var text: [5]u8 = @splat(0);
            const groove = strip.track(bar_area, percentText(&text, level.percent));
            if (groove.contains(x, y)) {
                const wanted = slider.valueAt(groove, .{ .min = 0, .max = 100 }, x);
                if (audio.setMaster(@intCast(wanted), false)) readSound();
                return .consumed;
            }

            var rows: [SOUND_ROWS]ui.MenuItem = undefined;
            const list = soundItems(&rows);
            if (ui.Menu.rowAt(strip.below(at), list, x, y)) |row| {
                chooseSound(row);
                return .consumed;
            }
            showing = .none;
        },

        .battery => {
            const at = powerPanel(width, height);

            if (lamp) |panel_light| {
                const bar_area = strip.of(at);
                if (strip.button(bar_area).contains(x, y)) {
                    toggleDim();
                    return .consumed;
                }

                var buf: [16]u8 = @splat(0);
                const groove = strip.track(bar_area, lampText(&buf));
                if (groove.contains(x, y)) {
                    const range = slider.Range{ .min = 1, .max = @intCast(panel_light.max) };
                    setLamp(@intCast(slider.valueAt(groove, range, x)));
                    return .consumed;
                }
            }

            var rows: [POWER_ROWS]ui.MenuItem = undefined;
            const list = powerItems(&rows);
            const chosen = ui.Menu.rowAt(powerRows(at), list, x, y);
            showing = .none;
            // The one row that acts is the last: where the settings are.
            if (chosen) |row| {
                if (list[row].kind == .item) openSettings(settingsFor(which));
            }
        },

        // Nothing in the clock's panel acts. It is a reading, and any click
        // puts it away.
        .clock => showing = .none,
    }
    return .consumed;
}

/// Open the menu of the windows on `tab`.
fn openWindows(tab: u8, desktop: *const layout.Desktop) void {
    if (showing == .ending) return;
    var buf: [layout.MAX_WINDOWS]usize = undefined;
    const list = desktop.windowsOn(tab, &buf);

    var rows: [layout.MAX_WINDOWS]ui.MenuItem = undefined;
    for (list, 0..) |index, k| rows[k] = .{ .label = desktop.windows[index].name() };

    showing = .{ .windows = tab };
    window_menu.selectFirst(rows[0..list.len]);
}

/// Which settings section a reading belongs to. The clock has none of its
/// own, so for that one the application opens where it opens.
fn settingsFor(which: status.Indicator) ?panes.Section {
    return switch (which) {
        .network => .network,
        .sound => .audio,
        .battery => .power,
        .clock => null,
    };
}

/// Open the settings, at a section when one is named.
///
/// Named by the enum the application parses rather than by a string written
/// here, so a section renamed there is a build error rather than a row that
/// opens on the wrong pane.
fn openSettings(section: ?panes.Section) void {
    if (section) |which| {
        _ = sys.spawnDetached("/bin/settings", &.{ "settings", @tagName(which) }) catch {};
    } else {
        _ = sys.spawnDetached("/bin/settings", &.{"settings"}) catch {};
    }
}

/// Carry out a menu choice. Spawning happens here; anything that ends the
/// session is returned so the manager can put the display back first.
fn activate(choice: Found.What) Action {
    return switch (choice) {
        .entry => |index| activateEntry(index),
        .place => |where| blk: {
            const program = anchors.all[where.program];
            _ = sys.spawnDetached(
                program.path,
                &.{ program.name, program.anchors[where.anchor].arg },
            ) catch {};
            break :blk .consumed;
        },
        .window => |index| .{ .focus_window = index },
        .verb => |what| .{ .verb = what },
        .file => |index| blk: {
            if (index < file_count) _ = opening.start(files[index].pathSlice());
            break :blk .consumed;
        },
    };
}

/// Show where a file lives, in the file manager, at the folder holding it.
/// Anything that is not a file is opened as it would have been: there is
/// nowhere else to show a window or a key.
fn reveal(choice: Found.What) Action {
    const which = switch (choice) {
        .file => |index| index,
        else => return activate(choice),
    };
    if (which >= file_count) return .consumed;

    const path = files[which].pathSlice();
    const folder = path[0..@max(files[which].name_at -| 1, 1)];
    _ = sys.spawnDetached("/bin/efm", &.{ "efm", folder }) catch {};
    return .consumed;
}

fn activateEntry(index: usize) Action {
    if (index >= items.len) return .consumed;

    return switch (items[index].action) {
        .separator => .consumed,
        .run => |program| blk: {
            if (program.arg.len == 0) {
                _ = sys.spawnDetached(program.path, &.{program.name}) catch {};
            } else {
                _ = sys.spawnDetached(program.path, &.{ program.name, program.arg }) catch {};
            }
            break :blk .consumed;
        },
        .quit => .quit,
        .sleep => .sleep,
        .reboot => .reboot,
        .power_off => .power_off,
    };
}

pub const KeyResult = enum { ignored, handled, released };

/// What a keyboard choice asked for, since `key` returns only whether it was
/// consumed. Collected by the manager after the call.
var pending: Action = .none;

pub fn takePending() Action {
    const action = pending;
    pending = .none;
    return action;
}

/// A key while the launcher is open. Most of them go into the query: this
/// panel is for reaching a program by naming it, which is the difference
/// between a launcher and a menu.
fn launcherKey(code: sys.KeyCode, codepoint: u32, mods: sys.Modifiers, desktop: *layout.Desktop) KeyResult {
    var rows: [MAX_LAUNCHER_ROWS]ui.MenuItem = undefined;

    if (code == .backspace) {
        if (queryBackspace()) {
            launcher.selected = 0;
            refreshFound(desktop);
        }
        return .handled;
    }
    if (printable(codepoint)) {
        if (queryPush(codepoint)) {
            launcher.selected = 0;
            refreshFound(desktop);
        }
        return .handled;
    }
    // Escape clears a query before it closes the panel: one keystroke to
    // undo a search is what a person expects, and closing on the first
    // press throws away the panel as well.
    if (code == .escape and launcher_query.len != 0) {
        launcher_query.clear();
        launcher.selected = 0;
        refreshFound(desktop);
        return .handled;
    }

    // Left and right walk the categories, and so does tab, which is
    // what the drawings show: the rail is a list too, and a launcher
    // reachable only by pointer stops working when the touchpad does.
    //
    // The list itself needs no left and right. Its rows are dealt down
    // one column before the next, so the down arrow that reaches the
    // bottom of the first column reaches the top of the second.
    const forward = code == .right or code == .tab;
    if (launcher_query.len == 0 and (forward or code == .left)) {
        const all = std.enums.values(Category);
        const at = @backingInt(launcher_category);
        const step: usize = if (forward) 1 else all.len - 1;
        launcher_category = all[(at + step) % all.len];
        launcher_rail.selected = @backingInt(launcher_category);
        launcher.selected = 0;
        return .handled;
    }

    switch (launcher.key(code, menuItems(&rows))) {
        .chosen => {
            const chosen = launcher.selected;
            showing = .none;
            keyboard_focus = false;
            if (launcherChoice(chosen)) |choice| {
                // Held with shift, a file opens where it lives rather
                // than in whatever opens it: the answer to "where is
                // that?" as often as to "show me that".
                pending = if (mods.shift) reveal(choice) else activate(choice);
            }
            return .released;
        },
        .cancelled => {
            showing = .none;
            keyboard_focus = false;
            return .released;
        },
        .moved => return .handled,
        .ignored => return .ignored,
    }
}

/// Drive the bar from the keyboard. Everything the mouse can do here, the
/// keyboard can: a taskbar reachable only by pointer is a taskbar that stops
/// working the moment the touchpad does.
pub fn key(code: sys.KeyCode, codepoint: u32, mods: sys.Modifiers, desktop: *layout.Desktop) KeyResult {
    if (!keyboard_focus) return .ignored;

    // Whatever is open takes the keys while it stands, the way it takes the
    // clicks: one panel, one place that drives it.
    switch (showing) {
        .launcher => return launcherKey(code, codepoint, mods, desktop),
        .windows => |tab| return menuKey(code, desktop, tab),
        .status => |which| return statusMenuKey(code, which),
        .ending => return endingKey(code),
        .none => {},
    }
    if (focus_status) |which| return statusKey(code, desktop, which);

    switch (code) {
        .left => {
            // Left from the first tab reaches the V button, so the whole bar
            // is one traversal rather than two islands.
            if (desktop.positionOf(focus_tab) orelse 0 == 0) {
                openLauncher(desktop);
            } else {
                focus_tab = neighbourTab(desktop, focus_tab, -1);
            }
        },
        // Right from the last tab reaches the readings, which is the other
        // end of the same traversal.
        .right => {
            if (onLastTab(desktop)) {
                var buf: [status.MAX]status.Indicator = undefined;
                const readings = shownNow(&buf);
                if (readings.len > 0) focus_status = readings[0];
            } else {
                focus_tab = neighbourTab(desktop, focus_tab, 1);
            }
        },
        .down => {
            if (desktop.countOn(focus_tab) > 1) openWindows(focus_tab, desktop);
        },
        .enter, .space => {
            desktop.view(focus_tab);
            unfocus();
            return .released;
        },
        .escape => {
            unfocus();
            return .released;
        },
        else => return .ignored,
    }
    return .handled;
}

fn onLastTab(desktop: *const layout.Desktop) bool {
    var buf: [layout.MAX_DESKTOPS]u8 = undefined;
    const list = desktop.activeList(&buf);
    if (list.len == 0) return true;
    return (desktop.positionOf(focus_tab) orelse 0) == list.len - 1;
}

/// The keyboard is on one of the readings at the right end.
///
/// Along the readings this machine actually shows, so the walk cannot stop on
/// a reading that is not drawn.
fn statusKey(code: sys.KeyCode, desktop: *layout.Desktop, which: status.Indicator) KeyResult {
    var buf: [status.MAX]status.Indicator = undefined;
    const readings = shownNow(&buf);
    const at = std.mem.findScalar(status.Indicator, readings, which) orelse 0;

    switch (code) {
        .left => {
            if (at == 0) {
                focus_status = null;
                focus_tab = desktop.tag;
            } else {
                focus_status = readings[at - 1];
            }
        },
        // The last reading is the end of the walk: there is nothing to the
        // right of the clock.
        .right => {
            if (at + 1 < readings.len) focus_status = readings[at + 1];
        },
        .enter, .space, .down => openStatus(which),
        .escape => {
            unfocus();
            return .released;
        },
        else => return .ignored,
    }
    return .handled;
}

/// Open whatever a reading has to say, whichever way it was asked. The
/// reading is taken here rather than where the panel is drawn, so what goes
/// up is what the machine said at the moment it was asked for.
fn openStatus(which: status.Indicator) void {
    if (showing == .ending) return;
    var rows: [MAX_PANEL_ROWS]ui.MenuItem = undefined;
    const list = switch (which) {
        .sound => blk: {
            readSound();
            break :blk soundItems(rows[0..SOUND_ROWS]);
        },
        .network => blk: {
            readNetwork();
            break :blk netItems(rows[0..NET_ROWS]);
        },
        .battery => blk: {
            readPower();
            break :blk powerItems(rows[0..POWER_ROWS]);
        },
        .clock => blk: {
            readClock();
            readClockSource();
            break :blk clockItems(rows[0..CLOCK_ROWS]);
        },
    };

    showing = .{ .status = which };
    menuFor(which).selectFirst(list);
}

/// The most rows any of the readings' panels holds. One buffer serves all
/// four, since only one of them is ever open.
const MAX_PANEL_ROWS = @max(SOUND_ROWS, NET_ROWS, POWER_ROWS, CLOCK_ROWS);

/// The menu holding the highlight for a reading's panel.
fn menuFor(which: status.Indicator) *ui.Menu {
    return switch (which) {
        .sound => &sound_menu,
        .network => &net_menu,
        .battery => &power_menu,
        .clock => &clock_menu,
    };
}

/// The pack has reached the level somebody asked to be told about.
///
/// The warning is the reading itself, opened where the reading lives: a
/// message that said "battery low" and nothing else would send somebody to
/// this panel anyway.
///
/// Not over something already open. This arrives on a timer rather than from
/// anything the person at the machine did, and taking away the panel they
/// are reading to say the battery is low is worse than saying it a minute
/// later when they have closed it.
pub fn warnBattery() void {
    if (menuOpen()) return;
    openStatus(.battery);
}

/// Every one of these panels reads rather than acts, bar the one row that
/// leads to the settings, so the keys they take are the ones that put them
/// away and the one that follows that row.
fn statusMenuKey(code: sys.KeyCode, which: status.Indicator) KeyResult {
    switch (code) {
        .escape, .left => {
            showing = .none;
            return .handled;
        },
        .enter, .space => {
            const section = settingsFor(which);
            showing = .none;
            openSettings(section);
            unfocus();
            return .released;
        },
        else => return .ignored,
    }
}

fn menuKey(code: sys.KeyCode, desktop: *layout.Desktop, tab: u8) KeyResult {
    var buf: [layout.MAX_WINDOWS]usize = undefined;
    const list = desktop.windowsOn(tab, &buf);

    var rows: [layout.MAX_WINDOWS]ui.MenuItem = undefined;
    for (list, 0..) |index, k| rows[k] = .{ .label = desktop.windows[index].name() };

    switch (window_menu.key(code, rows[0..list.len])) {
        .chosen => {
            // Against the list as it is now: a window on this tab can exit
            // while its menu stands, and the highlight is not moved when it
            // does, so the chosen row could name a window past the end.
            if (window_menu.selected >= list.len) return .ignored;
            desktop.viewWindow(list[window_menu.selected]);
            unfocus();
            return .released;
        },
        .cancelled => {
            showing = .none;
            return .handled;
        },
        .moved => return .handled,
        .ignored => return .ignored,
    }
}

// ---------------------------------------------------------------------------
// The session ending
// ---------------------------------------------------------------------------

pub const EndingChoice = enum {
    /// Bring the window the ending waits on into view.
    show,
    cancel,
    /// Go on with windows still open.
    anyway,
};

/// What the manager says about an ending while it waits.
pub const EndingView = struct {
    /// "Shutting down".
    doing: []const u8,
    /// The window it waits on first, and how many more after it.
    waiting_for: []const u8,
    more: usize,
    /// The choice that goes on regardless, once it is offered.
    anyway: ?[]const u8,
};

/// The heading, the window waited on, a rule, Cancel and the way on.
const ENDING_ROWS = 5;
const ENDING_SHOW_ROW = 1;
const ENDING_CANCEL_ROW = 3;

var ending_menu: ui.Menu = .{};
var ending_doing: []const u8 = "";
var ending_anyway: ?[]const u8 = null;
var ending_waiting: [64]u8 = undefined;
var ending_waiting_len: usize = 0;

/// Show the ending, or say what has changed about it. Opened over whatever
/// panel stood, on Cancel.
pub fn showEnding(view: EndingView) void {
    ending_doing = view.doing;
    ending_anyway = view.anyway;
    var line = str.Builder{ .buf = &ending_waiting };
    line.text("Waiting for ");
    line.text(view.waiting_for);
    if (view.more > 0) {
        line.text(" and ");
        line.number(view.more);
        line.text(" more");
    }
    ending_waiting_len = line.done().len;

    if (showing == .ending) return;
    showing = .ending;
    ending_menu.selected = ENDING_CANCEL_ROW;
}

/// The ending is over, cancelled or refused.
pub fn endEnding() void {
    if (showing == .ending) showing = .none;
}

fn endingItems(into: []ui.MenuItem) []ui.MenuItem {
    into[0] = .{ .label = ending_doing, .kind = .disabled, .mark = .icon(.power) };
    into[ENDING_SHOW_ROW] = .{ .label = ending_waiting[0..ending_waiting_len] };
    into[2] = .{ .kind = .separator };
    into[ENDING_CANCEL_ROW] = .{ .label = "Cancel" };
    const anyway = ending_anyway orelse return into[0..4];
    into[4] = .{ .label = anyway };
    return into[0..ENDING_ROWS];
}

fn endingChoice(row: usize) Action {
    return switch (row) {
        ENDING_SHOW_ROW => .{ .ending = .show },
        ENDING_CANCEL_ROW => .{ .ending = .cancel },
        4 => .{ .ending = .anyway },
        else => .consumed,
    };
}

/// Beside the clock, which every bar has.
fn endingPanel(width: i32, height: i32) Rect {
    var buf: [status.MAX]status.Slot = undefined;
    var anchor = Rect{ .x = width, .y = edge(height).y, .w = 0, .h = edge(height).h };
    for (statusSlots(width, height, &buf)) |slot| {
        if (slot.which == .clock) anchor = slot.area;
    }

    var rows: [ENDING_ROWS]ui.MenuItem = undefined;
    const shown = endingItems(&rows);
    const size = ui.Menu.sizeFor(shown, linesWidth(shown));
    return popover.place(
        anchor,
        size.w,
        size.h,
        .{ .x = 0, .y = 0, .w = width, .h = height },
        if (settings.current().bar == .top) .below else .above,
    );
}

/// Escape cancels, as it puts away every other panel. Either way the keys
/// go back to the windows, where the questions about unsaved work are.
fn endingKey(code: sys.KeyCode) KeyResult {
    var rows: [ENDING_ROWS]ui.MenuItem = undefined;
    switch (ending_menu.key(code, endingItems(&rows))) {
        .chosen => {
            pending = endingChoice(ending_menu.selected);
            unfocus();
            return .released;
        },
        .cancelled => {
            pending = .{ .ending = .cancel };
            unfocus();
            return .released;
        },
        .moved => return .handled,
        .ignored => return .ignored,
    }
}
