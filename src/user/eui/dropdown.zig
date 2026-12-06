//! A list to choose one entry from, closed until it is asked for.
//!
//! Where a row of toggles shows every value a setting may be, a list of more
//! than a few entries, or of entries a page wrote rather than the program,
//! is shown closed: a button that says the entry chosen, with the mark a
//! sorted column carries at its end saying there is a list under it. Pressed,
//! or given Enter or Space, it opens the list below itself, in the toolkit's
//! own menu, the chosen entry ticked; a row pressed or Enter on one chooses
//! it and closes the list, and a press anywhere else, or Escape, closes it
//! with the choice as it was. A list longer than the rows shown is scrolled,
//! by the keys, the wheel, or the bar at its side.
//!
//! One per program rather than one per control, as the context menu is: two
//! open at once is not a state any interface means to be in. The entries
//! are the caller's, and stay so while the list is open, which is as long as
//! the control that opened it is drawn: a control that goes takes its list
//! with it. The list is run and painted at the end of every pass, over
//! whatever the pass drew, so a program that draws a dropdown has nothing
//! more to do than draw it.
//!
//! Modal while it is open, as the context menu is: the press that chooses
//! a row does not also reach what is behind it, neither does the press that
//! dismisses it, and the keys pressed while it is open are its alone.
//!
//! Typing while it is open searches: the list keeps the entries that contain
//! what was typed, best match first, with the matched letters in the accent,
//! and the control shows what was typed in place of the choice. Backspace
//! takes a character back; Escape clears the search, then closes the list.
//!
//! An entry can carry a detail, drawn dim at the right of its row and of the
//! closed control: what its name leaves out, such as a keyboard layout's
//! top row of letters.

const std = @import("std");
const draw = @import("draw.zig");
const find = @import("lib").find;
const icons = @import("icon.zig");
const popover = @import("popover.zig");
const scroll = @import("scroll.zig");
const theme = @import("theme.zig");
const widget = @import("widget.zig");

const Rect = draw.Rect;
const Surface = draw.Surface;

/// The most entries a list offers; one given more offers its first this
/// many. A page's list of countries is a couple of hundred.
pub const ENTRIES_MAX = 256;

/// The most rows the open list shows at once, the rest being scrolled to.
pub const ROWS_MAX = 8;

/// The longest search, in bytes.
pub const QUERY_MAX = 32;

/// What a control is drawn with beyond its entries.
pub const Options = struct {
    /// A detail for each entry, by the same index; empty strings, or a
    /// shorter slice, leave entries without one.
    details: []const []const u8 = &.{},

    fn detailOf(self: Options, index: usize) []const u8 {
        return if (index < self.details.len) self.details[index] else "";
    }
};

var menu: widget.Menu = .{};
var items: [ENTRIES_MAX]widget.MenuItem = @splat(.{});
/// How many rows the list has: the entries that match the search, or the
/// one row saying none does.
var count: usize = 0;
/// Which entry each row stands for, for the first `matched` rows.
var rows: [ENTRIES_MAX]u16 = undefined;
var matched: usize = 0;
/// The caller's entries and options, while the list is open.
var listed: []const []const u8 = &.{};
var options: Options = .{};
/// The entry chosen when the list opened, which is ticked.
var ticked: usize = 0;
var query_buf: [QUERY_MAX]u8 = undefined;
var query_len: usize = 0;
/// The first row shown, where the list is longer than the rows shown.
var first: usize = 0;
/// The row the highlight is on, among all the entries.
var at: usize = 0;
/// Where the control that opened the list is, which the list hangs under.
var anchor: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
/// Which control opened it, so the list closes with the control and answers
/// no other one drawn later in the same pass.
var owner: ?usize = null;
/// What was chosen, until the control that opened the list takes it on its
/// next pass.
var picked: ?Pick = null;
var bar: scroll.State = .{};
/// Where the list was last painted.
var painted: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 };

const Pick = struct { owner: usize, index: usize };

pub fn isOpen() bool {
    return owner != null;
}

pub fn openedBy(entry: usize) bool {
    return owner == entry;
}

pub fn close() void {
    owner = null;
}

/// The control: a button saying `entries[chosen]`, which opens the list of
/// them. Returns which entry is chosen after this pass, which is `chosen`
/// unless the list was chosen from since the control was last drawn. The
/// entries are the caller's, and stay so while the list is open.
pub fn run(ctx: *widget.Context, where: Rect, entries: []const []const u8, chosen: usize) usize {
    return runWith(ctx, where, entries, chosen, .{});
}

/// `run`, with `with`'s details drawn beside the entries.
pub fn runWith(ctx: *widget.Context, where: Rect, entries: []const []const u8, chosen: usize, with: Options) usize {
    const entry = ctx.slotFor(where) orelse return chosen;
    const it = ctx.interact(entry, where);
    const index = ctx.indexOf(entry);

    var value = if (entries.len == 0) 0 else @min(chosen, entries.len - 1);
    if (picked) |pick| {
        if (pick.owner == index) {
            value = pick.index;
            picked = null;
        }
    }

    if (it.clicked or ctx.activatedByKey(entry)) {
        if (owner == index) close() else open(ctx, index, where, entries, value, with);
    }

    const opened = owner == index;
    const visual: widget.Visual = if (it.holding or opened) .active else if (it.over) .hot else .idle;
    // What it says is how it looks as much as the pointer is: a choice made
    // on the list is a repaint like any other.
    const look: i32 = @intCast(@min(value, std.math.maxInt(i32)));
    // Open, it is repainted every pass: the search is drawn over it, and
    // what is under the search has to come back when the search is cleared.
    if (opened or ctx.needsPaint(entry, visual) or entry.detail != look) {
        entry.visual = visual;
        entry.detail = look;
        const text = if (value < entries.len) entries[value] else "";
        paint(ctx.surface, where, text, with.detailOf(value), visual, it.focused);
        ctx.addDamage(where);
    }
    return value;
}

/// How tall the control is drawn: the height every control has.
pub fn height() i32 {
    return theme.current().control_height;
}

/// How wide the control needs to be to say its widest entry whole, with the
/// mark at its end.
pub fn widthFor(entries: []const []const u8) i32 {
    return widthWith(entries, .{});
}

/// `widthFor`, with room for each entry's detail beside it.
pub fn widthWith(entries: []const []const u8, with: Options) i32 {
    const t = theme.current();
    var widest: i32 = 0;
    for (entries, 0..) |text, i| widest = @max(widest, rowWidth(text, with.detailOf(i)));
    return widest + t.padding * 2 + widget.markWidth();
}

/// How wide a control is drawn in the room it has.
pub const Span = enum {
    /// As wide as its widest entry needs, never past the room.
    fit,
    /// Across the whole room, as a column of controls is.
    full,
};

/// The width a control of `entries` takes in `room` pixels.
pub fn widthIn(room: i32, span: Span, entries: []const []const u8, with: Options) i32 {
    return switch (span) {
        .fit => @min(room, widthWith(entries, with)),
        .full => room,
    };
}

/// An entry and its detail, with the gap between them.
fn rowWidth(text: []const u8, detail: []const u8) i32 {
    if (detail.len == 0) return Surface.textWidth(text);
    return Surface.textWidth(text) + theme.current().padding * 2 + Surface.textWidth(detail);
}

/// Open the list under `where`, the control at `index`, with `chosen` ticked.
fn open(ctx: *widget.Context, index: usize, where: Rect, entries: []const []const u8, chosen: usize, with: Options) void {
    listed = entries[0..@min(entries.len, ENTRIES_MAX)];
    options = with;
    ticked = chosen;
    query_len = 0;
    ctx.menu_text = 0;
    anchor = where;
    owner = index;
    bar = .{};
    painted = .{ .x = 0, .y = 0, .w = 0, .h = 0 };
    filter(chosen);
}

/// What has been typed.
pub fn query() []const u8 {
    return query_buf[0..query_len];
}

/// One candidate row while the list is filtered.
const Candidate = struct {
    entry: u16,
    hit: find.Match,

    fn before(_: void, a: Candidate, b: Candidate) bool {
        if (a.hit.score != b.hit.score) return a.hit.score > b.hit.score;
        return a.entry < b.entry;
    }
};

/// Fill the rows with the entries matching the search, best first, and put
/// the highlight on `keep` if it is among them, else on the first.
fn filter(keep: usize) void {
    var found: [ENTRIES_MAX]Candidate = undefined;
    matched = 0;
    for (listed, 0..) |text, i| {
        const hit = find.match(text, query()) orelse continue;
        found[matched] = .{ .entry = @intCast(i), .hit = hit };
        matched += 1;
    }
    // An empty search keeps the caller's order; a search ranks.
    if (query_len > 0) std.sort.insertion(Candidate, found[0..matched], {}, Candidate.before);

    at = 0;
    for (found[0..matched], 0..) |one, row| {
        rows[row] = one.entry;
        items[row] = .{
            .label = listed[one.entry],
            .detail = options.detailOf(one.entry),
            .mark = if (one.entry == ticked) .icon(.check) else null,
            .hit = if (query_len > 0) .{ .at = @intCast(one.hit.at), .len = @intCast(one.hit.len) } else .{},
        };
        if (one.entry == keep) at = row;
    }
    count = matched;
    if (matched == 0 and listed.len > 0) {
        items[0] = .{ .label = "No matches", .kind = .disabled };
        count = 1;
    }
    first = at -| (shown() - 1);
}

/// Add a typed character to the search.
fn typeIn(codepoint: u21) void {
    var bytes: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &bytes) catch return;
    if (query_len + len > query_buf.len) return;
    @memcpy(query_buf[query_len..][0..len], bytes[0..len]);
    query_len += len;
    filter(ticked);
}

/// Take the last character back off the search.
fn takeBack() void {
    if (query_len == 0) return;
    query_len -= 1;
    while (query_len > 0 and query_buf[query_len] & 0xC0 == 0x80) query_len -= 1;
    filter(ticked);
}

/// How many rows the open list shows.
fn shown() usize {
    return @min(count, ROWS_MAX);
}

/// The rows on show.
fn onShow() []const widget.MenuItem {
    return items[first..][0..shown()];
}

/// Where the list sits: under the control, kept on the surface, as wide as
/// the control or as its widest entry needs.
pub fn area(surface: Surface) Rect {
    const t = theme.current();
    var widest: i32 = anchor.w;
    for (listed, 0..) |text, i| {
        widest = @max(widest, rowWidth(text, options.detailOf(i)) + widget.markWidth() + t.menu_padding * 2 + scroll.WIDTH);
    }
    const screen = Rect{ .x = 0, .y = 0, .w = surface.width, .h = surface.height };
    const size = widget.Menu.sizeFor(onShow(), widest);
    return popover.place(anchor, size.w, size.h, screen, .below);
}

/// Where the bar that scrolls a long list stands, inside the list's edge.
fn barRect(where: Rect) Rect {
    return .{ .x = where.right() - 1 - scroll.WIDTH, .y = where.y + 1, .w = scroll.WIDTH, .h = where.h - 2 };
}

/// Bring the highlight to `row`, and the rows shown along with it.
fn highlight(row: usize) void {
    if (count == 0) return;
    at = @min(row, count - 1);
    if (at < first) first = at;
    if (at >= first + shown()) first = at + 1 - shown();
}

/// Close the list, and say what the pass came to: the row chosen, or none.
fn closed(ctx: *widget.Context, chosen: ?usize) void {
    if (chosen) |row| {
        if (row < matched) picked = .{ .owner = owner.?, .index = rows[row] };
    }
    close();
    ctx.damage();
    // The press belonged to the list whether or not it landed on a row.
    ctx.pressed = null;
}

/// Run the open list, if there is one, and paint it. Called at the end of
/// every pass by the context, so that it reaches over what the pass drew.
pub fn finish(ctx: *widget.Context) void {
    if (owner == null) return;
    if (count == 0) return closed(ctx, null);

    // A character typed searches. A space is a key that chooses until there
    // is a search to put it in.
    const typed = ctx.menu_text;
    ctx.menu_text = 0;
    if (typed >= 0x20 and typed != 0x7F and typed <= 0x10FFFF and !(typed == ' ' and query_len == 0)) {
        typeIn(@intCast(typed));
        bar = .{};
    }

    var where = area(ctx.surface);
    const long = count > shown();

    // The wheel over the list moves the rows shown; the bar beside them
    // moves them too, and is a control of its own.
    if (where.contains(ctx.pointer_x, ctx.pointer_y)) {
        const turned = ctx.takeWheel();
        if (turned != 0) {
            const most = count - shown();
            first = @intCast(std.math.clamp(@as(i32, @intCast(first)) + turned, 0, @as(i32, @intCast(most))));
        }
    }
    if (long) first = ctx.scrollbar(barRect(where), &bar, first, count, shown());
    first = @min(first, count - shown());
    if (at < first or at >= first + shown()) at = first;
    where = area(ctx.surface);

    // The highlight follows the pointer while it moves and the keys while
    // it rests, as the menu bar's dropdowns do. Both are answered before
    // the list is painted, so that what is painted is where they left it.
    if (ctx.pointer_moved) {
        if (menu.itemAt(where, onShow(), ctx.pointer_x, ctx.pointer_y)) |row| at = first + row;
    }
    if (ctx.pressedThisPass() or ctx.rightPressedThisPass()) {
        if (!(long and barRect(where).contains(ctx.pointer_x, ctx.pointer_y))) {
            if (menu.itemAt(where, onShow(), ctx.pointer_x, ctx.pointer_y)) |row| return closed(ctx, first + row);
            return closed(ctx, null);
        }
    }

    // The context keeps the keys pressed while the list is open apart from
    // the ones for the controls behind it.
    const key = ctx.menu_key;
    ctx.menu_key = .none;
    switch (key) {
        .backspace => takeBack(),
        .escape => if (query_len > 0) {
            query_len = 0;
            filter(ticked);
        } else return closed(ctx, null),
        .space => if (query_len == 0) return closed(ctx, at),
        .up => highlight(at -| 1),
        .down => highlight(at + 1),
        .page_up => highlight(at -| shown()),
        .page_down => highlight(at + shown()),
        .home => highlight(0),
        .end => highlight(count - 1),
        .enter => if (matched > 0) return closed(ctx, at),
        else => {},
    }

    where = area(ctx.surface);
    // A search that took rows away leaves what they covered showing the old
    // rows: the window under the list is repainted on the next pass.
    if (!std.meta.eql(where, painted)) {
        if (painted.h > where.h or painted.w > where.w) ctx.damage();
        painted = where;
    }
    menu.selected = at - first;
    menu.paint(ctx.surface, where, onShow());
    if (long) {
        // Painted over the rows, which the menu painted whole.
        _ = ctx.scrollbar(barRect(where), &bar, first, count, shown());
    }
    ctx.addDamage(where);
    if (query_len > 0) paintSearch(ctx.surface, anchor, query());
}

/// The control while a search is typed: a field saying what was typed, with
/// the caret after it.
fn paintSearch(surface: Surface, where: Rect, text: []const u8) void {
    const t = theme.current();
    surface.fillRounded(where, t.corner_radius, .all, t.surface_hot);
    surface.frameRounded(where, t.corner_radius, .all, t.accent);
    const baseline = where.y + @divTrunc(where.h - Surface.textHeight(), 2);
    const left = where.x + t.padding;
    surface.icon(left, Surface.iconTopFor(baseline), .search, t.text_dim);
    const text_x = left + Surface.iconSize() + t.gap;
    const room = where.right() - t.padding - text_x;
    if (room <= 0) return;
    surface.textFitted(text_x, baseline, room, text, t.text);
    const caret = @min(text_x + Surface.textWidth(text), where.right() - t.padding);
    surface.fill(.{ .x = caret, .y = baseline, .w = 1, .h = Surface.textHeight() }, t.text);
}

/// The closed control: a button's face and edge, its entry at the left and
/// the mark at the right.
fn paint(surface: Surface, where: Rect, text: []const u8, detail: []const u8, visual: widget.Visual, focused: bool) void {
    const t = theme.current();
    const face = switch (visual) {
        .active => t.surface_pressed,
        .hot => t.surface_hot,
        else => t.surface,
    };
    surface.fillRounded(where, t.corner_radius, .all, face);
    surface.frameRounded(where, t.corner_radius, .all, if (focused) t.accent else t.line);

    const mark = widget.markWidth();
    const baseline = where.y + @divTrunc(where.h - Surface.textHeight(), 2);
    var room = where.w - t.padding * 2 - mark;
    if (detail.len > 0 and rowWidth(text, detail) <= room) {
        const detail_w = Surface.textWidth(detail);
        surface.text(where.right() - t.padding - mark - detail_w, baseline, detail, t.text_dim);
        room -= detail_w + t.padding * 2;
    }
    if (room > 0) surface.textFitted(where.x + t.padding, baseline, room, text, t.text);
    surface.icon(where.right() - t.padding - Surface.iconSize(), Surface.iconTopFor(baseline), .sort_down, t.text);

    if (focused) widget.paintFocusRing(surface, where.inset(2), t.text_dim);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A surface and a context to draw on, with the faces text is measured in.
fn forTesting(pixels: []draw.Color, width: usize) widget.Context {
    draw.useLinked();
    const side: i32 = @intCast(width);
    return .init(Surface.init(pixels.ptr, side, @intCast(@divTrunc(pixels.len, width)), side));
}

const fruit = [_][]const u8{ "apple", "pear", "plum", "fig", "date", "lime", "kiwi", "yuzu", "sloe", "quince" };

/// A pass with the control drawn at `where`, saying `chosen`.
fn pass(ctx: *widget.Context, where: Rect, chosen: usize, buttons: widget.Buttons) usize {
    ctx.begin(where.x + 4, where.y + 4, buttons);
    const value = run(ctx, where, &fruit, chosen);
    ctx.end();
    return value;
}

test "a press on the control opens the list, and one on a row chooses it" {
    var pixels: [320 * 240]draw.Color = @splat(.{});
    var held = forTesting(&pixels, 320);
    const ctx = &held;
    const where = Rect{ .x = 8, .y = 8, .w = 120, .h = 24 };

    try testing.expectEqual(@as(usize, 1), pass(ctx, where, 1, .{}));
    _ = pass(ctx, where, 1, .{ .left = true });
    try testing.expect(!isOpen());
    // Released on itself: the list opens, with the chosen entry ticked.
    _ = pass(ctx, where, 1, .{});
    try testing.expect(isOpen());
    try testing.expectEqual(icons.Icon.check, items[1].mark.?.named);

    // A press on the third row, which is under the second, chooses it: the
    // control says so on its next pass.
    const list = area(ctx.surface);
    const row = menu.itemRect(list, onShow(), 2);
    ctx.begin(row.x + 4, row.y + 4, .{ .left = true });
    _ = run(ctx, where, &fruit, 1);
    ctx.end();
    try testing.expect(!isOpen());
    try testing.expectEqual(@as(usize, 2), pass(ctx, where, 1, .{}));
}

test "the keys walk the list and take a row, and Escape leaves the choice as it was" {
    var pixels: [320 * 240]draw.Color = @splat(.{});
    var held = forTesting(&pixels, 320);
    const ctx = &held;
    const where = Rect{ .x = 8, .y = 8, .w = 120, .h = 24 };
    _ = pass(ctx, where, 0, .{});
    _ = pass(ctx, where, 0, .{ .left = true });
    _ = pass(ctx, where, 0, .{});
    try testing.expect(isOpen());

    ctx.postKey(.down, .{});
    _ = pass(ctx, where, 0, .{});
    ctx.postKey(.down, .{});
    _ = pass(ctx, where, 0, .{});
    try testing.expectEqual(@as(usize, 2), at);
    ctx.postKey(.enter, .{});
    _ = pass(ctx, where, 0, .{});
    try testing.expect(!isOpen());
    try testing.expectEqual(@as(usize, 2), pass(ctx, where, 0, .{}));

    _ = pass(ctx, where, 2, .{ .left = true });
    _ = pass(ctx, where, 2, .{});
    try testing.expect(isOpen());
    ctx.postKey(.up, .{});
    _ = pass(ctx, where, 2, .{});
    ctx.postKey(.escape, .{});
    _ = pass(ctx, where, 2, .{});
    try testing.expect(!isOpen());
    try testing.expectEqual(@as(usize, 2), pass(ctx, where, 2, .{}));
}

test "a long list shows a few rows and scrolls to keep the highlight among them" {
    var pixels: [320 * 240]draw.Color = @splat(.{});
    var held = forTesting(&pixels, 320);
    const ctx = &held;
    const where = Rect{ .x = 8, .y = 8, .w = 120, .h = 24 };
    _ = pass(ctx, where, 9, .{});
    _ = pass(ctx, where, 9, .{ .left = true });
    _ = pass(ctx, where, 9, .{});
    try testing.expect(isOpen());
    try testing.expectEqual(@as(usize, ROWS_MAX), shown());
    // Opened on the last entry, the rows shown end with it.
    try testing.expectEqual(fruit.len - ROWS_MAX, first);
    ctx.postKey(.home, .{});
    _ = pass(ctx, where, 9, .{});
    try testing.expectEqual(@as(usize, 0), first);
    try testing.expectEqual(@as(usize, 0), at);
    close();
}

test "it closes with the control that opened it" {
    var pixels: [320 * 240]draw.Color = @splat(.{});
    var held = forTesting(&pixels, 320);
    const ctx = &held;
    const where = Rect{ .x = 8, .y = 8, .w = 120, .h = 24 };
    _ = pass(ctx, where, 0, .{});
    _ = pass(ctx, where, 0, .{ .left = true });
    _ = pass(ctx, where, 0, .{});
    try testing.expect(isOpen());

    // A pass that does not draw the control.
    ctx.begin(0, 0, .{});
    ctx.end();
    try testing.expect(!isOpen());
}

/// Open the list on `where` with `entries`, `chosen` ticked.
fn openOn(ctx: *widget.Context, where: Rect, entries: []const []const u8, chosen: usize, with: Options) void {
    close();
    for ([_]widget.Buttons{ .{}, .{ .left = true }, .{} }) |buttons| {
        ctx.begin(where.x + 4, where.y + 4, buttons);
        _ = runWith(ctx, where, entries, chosen, with);
        ctx.end();
    }
}

/// A pass with `entries` drawn, a key or a character posted first.
fn passWith(ctx: *widget.Context, where: Rect, entries: []const []const u8, chosen: usize) usize {
    ctx.begin(where.x + 4, where.y + 4, .{});
    const value = run(ctx, where, entries, chosen);
    ctx.end();
    return value;
}

test "typing searches the open list, best match first, and Enter takes it" {
    var pixels: [320 * 240]draw.Color = @splat(.{});
    var held = forTesting(&pixels, 320);
    const ctx = &held;
    const where = Rect{ .x = 8, .y = 8, .w = 120, .h = 24 };
    openOn(ctx, where, &fruit, 0, .{});
    try testing.expect(isOpen());

    ctx.postText('l');
    _ = passWith(ctx, where, &fruit, 0);
    // Apple, plum, lime and sloe have it. Lime starts with it, so it comes
    // first; plum and sloe tie, and keep the list's order; apple has it last.
    try testing.expectEqual(@as(usize, 4), matched);
    try testing.expectEqualStrings("lime", items[0].label);
    try testing.expectEqualStrings("plum", items[1].label);
    try testing.expectEqualStrings("sloe", items[2].label);
    try testing.expectEqualStrings("apple", items[3].label);
    try testing.expectEqual(@as(u16, 0), items[0].hit.at);

    ctx.pending = false;
    ctx.postText('u');
    _ = passWith(ctx, where, &fruit, 0);
    try testing.expectEqual(@as(usize, 1), matched);
    // Three rows fewer: what they covered is repainted on the next pass.
    try testing.expect(ctx.pending);
    try testing.expectEqualStrings("plum", items[0].label);

    ctx.postKey(.enter, .{});
    _ = passWith(ctx, where, &fruit, 0);
    try testing.expect(!isOpen());
    try testing.expectEqual(@as(usize, 2), passWith(ctx, where, &fruit, 0));
}

test "Backspace takes a character back, and Escape clears the search before closing" {
    var pixels: [320 * 240]draw.Color = @splat(.{});
    var held = forTesting(&pixels, 320);
    const ctx = &held;
    const where = Rect{ .x = 8, .y = 8, .w = 120, .h = 24 };
    openOn(ctx, where, &fruit, 3, .{});

    for ("zz") |c| {
        ctx.postText(c);
        _ = passWith(ctx, where, &fruit, 3);
    }
    try testing.expectEqual(@as(usize, 0), matched);
    try testing.expectEqual(widget.MenuItem.Kind.disabled, items[0].kind);
    // Enter on no match chooses nothing and leaves the list open.
    ctx.postKey(.enter, .{});
    _ = passWith(ctx, where, &fruit, 3);
    try testing.expect(isOpen());

    ctx.postKey(.backspace, .{});
    _ = passWith(ctx, where, &fruit, 3);
    try testing.expectEqualStrings("z", query());
    try testing.expectEqualStrings("yuzu", items[0].label);

    // A space with a search typed is part of it, not a choice.
    ctx.postKey(.space, .{});
    ctx.postText(' ');
    _ = passWith(ctx, where, &fruit, 3);
    try testing.expect(isOpen());
    try testing.expectEqualStrings("z ", query());

    ctx.postKey(.escape, .{});
    _ = passWith(ctx, where, &fruit, 3);
    try testing.expect(isOpen());
    try testing.expectEqual(@as(usize, 0), query().len);
    try testing.expectEqual(fruit.len, matched);
    // Cleared, the highlight is back on the ticked entry.
    try testing.expectEqual(@as(usize, 3), rows[at]);

    ctx.postKey(.escape, .{});
    _ = passWith(ctx, where, &fruit, 3);
    try testing.expect(!isOpen());
    try testing.expectEqual(@as(usize, 3), passWith(ctx, where, &fruit, 3));
}

test "a detail is drawn beside its entry, in the list and on the control, and widens both" {
    var pixels: [320 * 240]draw.Color = @splat(.{});
    var held = forTesting(&pixels, 320);
    const ctx = &held;
    const names = [_][]const u8{ "US", "Belgian" };
    const rows_of = [_][]const u8{ "QWERTY", "AZERTY" };
    const with = Options{ .details = &rows_of };
    try testing.expect(widthWith(&names, with) > widthFor(&names));

    const where = Rect{ .x = 8, .y = 8, .w = widthWith(&names, with), .h = 24 };
    // Nothing drawn where the detail goes until there is a detail.
    const detail_x = where.right() - theme.current().padding - widget.markWidth() - Surface.textWidth("AZERTY");
    const probe = Rect{ .x = detail_x, .y = where.y + 4, .w = Surface.textWidth("AZERTY"), .h = where.h - 8 };
    ctx.begin(0, 0, .{});
    _ = run(ctx, where, &names, 1);
    ctx.end();
    const plain = inked(ctx.surface, probe);
    ctx.damage();
    ctx.begin(0, 0, .{});
    _ = runWith(ctx, where, &names, 1, with);
    ctx.end();
    try testing.expect(inked(ctx.surface, probe) > plain);

    openOn(ctx, where, &names, 1, with);
    try testing.expectEqualStrings("AZERTY", items[1].detail);
    close();
}

test "a control fits its entries, or spans its room, and never overflows it" {
    const names = [_][]const u8{ "US", "Belgian" };
    const need = widthFor(&names);
    try testing.expectEqual(need, widthIn(need + 100, .fit, &names, .{}));
    try testing.expectEqual(need - 10, widthIn(need - 10, .fit, &names, .{}));
    try testing.expectEqual(need + 100, widthIn(need + 100, .full, &names, .{}));
}

/// How many pixels in `box` differ from its top-left one.
fn inked(surface: Surface, box: Rect) usize {
    const ground = surface.get(box.x, box.y);
    var n: usize = 0;
    var y = box.y;
    while (y < box.bottom()) : (y += 1) {
        var x = box.x;
        while (x < box.right()) : (x += 1) {
            if (!std.meta.eql(surface.get(x, y), ground)) n += 1;
        }
    }
    return n;
}
