//! The keys, named, along the bottom of a window.
//!
//! A program driven from the keyboard has to say so somewhere, and the row
//! along the bottom is where every such program has said it since function
//! keys had labels printed above them. The file manager, the editor, the
//! viewer and the launcher all want the same row, which is why the shape is
//! here and not in any of them.
//!
//! A key and what it does read as one thing, so the eye can skip along the
//! row. Two ways of saying it: a chip in the accent where the row is the
//! interface, as in a file manager driven entirely from these keys, and plain
//! coloured text where the row is a footnote under something else. What does
//! not fit is dropped rather than squeezed: half a word is worse than no
//! word, and the keys are ordered so the first ones are the ones worth
//! keeping.
//!
//! Every key a row names also names the press it stands for, and a click on
//! its chip or label presses that key. The click reaches the program by the
//! keyboard's path, so the row cannot do anything the keys do not.
//!
//! The placement is pure and tested here; the painting is the surface's.

const std = @import("std");
const draw = @import("draw.zig");
const theme = @import("theme.zig");
const widget = @import("widget.zig");

const Rect = draw.Rect;
const Surface = draw.Surface;
const KeyPress = widget.KeyPress;

/// Most keys one row names. Beyond this the row is a legend nobody reads.
pub const MAX = 10;

pub const Key = struct {
    /// What is pressed, as the keyboard has it: "Tab", "F5", "Esc".
    key: []const u8,
    /// What it does, in one word where one word will do.
    label: []const u8,
    /// The key a click on the chip or the label presses: the one `key`
    /// names, so a click and the keyboard reach the same code.
    press: KeyPress = .none,
};

/// How the chord is drawn.
pub const Style = enum {
    /// A filled chip in the accent. For a row that is the interface.
    chip,
    /// The accent as ink, on the bar's own ground. For a row that sits under
    /// something else and should not compete with it.
    plain,
};

/// Which end the row packs against.
pub const Align = enum { left, right };

/// Where one named key sits, once it is known to fit.
pub const Placed = struct {
    chip: Rect,
    /// Where the label starts, to the right of the chip.
    label_x: i32,
    key: []const u8,
    label: []const u8,
};

/// How wide a named key needs, chord and label and the air after it.
pub fn width(entry: Key, style: Style) i32 {
    const t = theme.current();
    return chipWidth(entry.key, style) + t.padding + Surface.textWidth(entry.label) + t.menu_padding;
}

fn chipWidth(key: []const u8, style: Style) i32 {
    // Plain text needs no room around it; a chip is a shape and does.
    return Surface.textWidth(key) + switch (style) {
        .chip => theme.current().padding,
        .plain => 0,
    };
}

/// Place as many keys as fit in `area`, left to right, stopping at the first
/// one that would run past `limit`.
///
/// `limit` is where the row must stop, which is not always its right edge: a
/// count or a message often sits at the other end, and a key drawn under it
/// is two things in one place.
pub fn place(area: Rect, limit: i32, entries: []const Key, style: Style, into: []Placed) []Placed {
    const t = theme.current();
    var n: usize = 0;
    var x = area.x + t.padding;

    for (entries) |entry| {
        if (n == into.len) break;

        const chip = Rect{
            .x = x,
            .y = area.y + t.padding,
            .w = chipWidth(entry.key, style),
            .h = @max(0, area.h - t.padding * 2),
        };
        const label_x = chip.right() + t.padding;
        if (label_x + Surface.textWidth(entry.label) > limit) break;

        into[n] = .{ .chip = chip, .label_x = label_x, .key = entry.key, .label = entry.label };
        n += 1;
        x = label_x + Surface.textWidth(entry.label) + t.menu_padding;
    }

    return into[0..n];
}

/// The same, packed against the right edge instead: the whole row measured
/// first, then laid out from where it has to start to end where it should.
pub fn placeRight(area: Rect, entries: []const Key, style: Style, into: []Placed) []Placed {
    const t = theme.current();

    var total: i32 = 0;
    for (entries) |entry| total += width(entry, style);

    const from = Rect{
        .x = @max(area.x, area.right() - t.padding - total),
        .y = area.y,
        .w = area.w,
        .h = area.h,
    };
    return place(from, area.right(), entries, style, into);
}

/// The strip along the bottom of a window: what the keys do, as chips from
/// the left, and one thing being said against the right edge.
///
/// Every window with keys along its bottom draws this, and each one drew it
/// for itself: the same two halves, placed and coloured three times over.
/// What is said on the right is dropped rather than overlapped when the keys
/// have taken the room, because a count running into a chip is worse than no
/// count.
pub fn bar(surface: Surface, area: Rect, entries: []const Key, said: []const u8) void {
    const t = theme.current();
    const after = paint(surface, area, entries, area.right(), .chip);
    if (said.len == 0) return;

    const said_w = Surface.textWidth(said);
    if (after + said_w >= area.right()) return;

    surface.text(
        area.right() - t.menu_padding - said_w,
        area.y + @divTrunc(area.h - Surface.textHeight(), 2),
        said,
        t.bar_text,
    );
}

/// `bar`, with every key also a button: a click on one presses its key
/// once the pass has ended.
pub fn windowBar(ctx: *widget.Context, area: Rect, entries: []const Key, said: []const u8) void {
    bar(ctx.surface, area, entries, said);
    pressIn(ctx, area, entries);
}

/// Press the key of the chip clicked this pass in a chip row at `area`, for
/// a caller that paints the row itself or only when it has changed.
pub fn pressIn(ctx: *widget.Context, area: Rect, entries: []const Key) void {
    var buf: [MAX]Placed = undefined;
    pressPlaced(ctx, place(area, area.right(), entries, .chip, &buf), entries);
}

/// Press the key of the placed entry clicked this pass, if any.
pub fn pressPlaced(ctx: *widget.Context, shown: []const Placed, entries: []const Key) void {
    if (!ctx.pressedThisPass()) return;
    const key = pressedAt(shown, entries, ctx.pointer_x, ctx.pointer_y);
    if (key == .none) return;
    ctx.press(key);
    // The pass the key's work shows in, as one from the keyboard gets.
    ctx.again();
}

/// The key a click at a point presses in a chip row at `area`, as `bar`
/// lays it out: for a program that takes its own clicks.
pub fn pressAt(area: Rect, entries: []const Key, x: i32, y: i32) KeyPress {
    var buf: [MAX]Placed = undefined;
    return pressedAt(place(area, area.right(), entries, .chip, &buf), entries, x, y);
}

/// The key a click at a point presses. `place` keeps the order of the
/// entries and drops only from the end, so a placed index is an entry index.
pub fn pressedAt(shown: []const Placed, entries: []const Key, x: i32, y: i32) KeyPress {
    const index = hit(shown, x, y) orelse return .none;
    return entries[index].press;
}

/// Which placed key is at a point: its chip and its label, the full height
/// of the chip.
pub fn hit(shown: []const Placed, x: i32, y: i32) ?usize {
    for (shown, 0..) |one, index| {
        const whole = Rect{
            .x = one.chip.x,
            .y = one.chip.y,
            .w = one.label_x + Surface.textWidth(one.label) - one.chip.x,
            .h = one.chip.h,
        };
        if (whole.contains(x, y)) return index;
    }
    return null;
}

/// The ground, the rule above it, and the keys that fit. Returns where the
/// row stopped, so a caller with something to say on the same line knows
/// what is left.
pub fn paint(surface: Surface, area: Rect, entries: []const Key, limit: i32, style: Style) i32 {
    const t = theme.current();

    surface.fill(area, t.bar);
    surface.fill(.{ .x = area.x, .y = area.y, .w = area.w, .h = 1 }, t.line);

    var buf: [MAX]Placed = undefined;
    return render(surface, place(area, limit, entries, style, &buf), area, style, t.bar_text) orelse
        area.x + t.padding;
}

/// Draw an already placed row, without touching the ground under it: what a
/// caller with something else on the same strip wants.
///
/// The ink is the caller's, because only the caller knows what the row is
/// sitting on: the same words in the bar's ink would be invisible on a pale
/// strip, and in the page's ink invisible on a dark one.
pub fn drawPlaced(surface: Surface, shown: []const Placed, area: Rect, style: Style, ink: draw.Color) void {
    _ = render(surface, shown, area, style, ink);
}

fn render(surface: Surface, shown: []const Placed, area: Rect, style: Style, ink: draw.Color) ?i32 {
    const t = theme.current();
    const baseline = area.y + @divTrunc(area.h - Surface.textHeight(), 2);

    for (shown) |one| {
        switch (style) {
            .chip => {
                surface.fill(one.chip, t.accent);
                surface.textCentred(one.chip, one.key, t.accent_text);
            },
            .plain => surface.text(one.chip.x, baseline, one.key, t.accent),
        }
        surface.text(one.label_x, baseline, one.label, ink);
    }

    if (shown.len == 0) return null;
    const last = shown[shown.len - 1];
    return last.label_x + Surface.textWidth(last.label) + t.menu_padding;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "keys are placed left to right, each after the last" {
    draw.useLinked();
    const area = Rect{ .x = 0, .y = 100, .w = 800, .h = 22 };
    const entries = [_]Key{
        .{ .key = "Tab", .label = "pane" },
        .{ .key = "Ret", .label = "open" },
        .{ .key = "F5", .label = "copy" },
    };

    var buf: [MAX]Placed = undefined;
    const shown = place(area, area.right(), &entries, .chip, &buf);
    try testing.expectEqual(@as(usize, 3), shown.len);

    for (shown, 0..) |one, i| {
        try testing.expect(one.label_x > one.chip.right());
        if (i > 0) try testing.expect(one.chip.x > shown[i - 1].chip.x);
        try testing.expect(one.chip.y >= area.y);
        try testing.expect(one.chip.bottom() <= area.bottom());
    }
}

test "what does not fit is dropped, not squeezed" {
    draw.useLinked();
    const entries = [_]Key{
        .{ .key = "Tab", .label = "pane" },
        .{ .key = "Ret", .label = "open" },
        .{ .key = "F5", .label = "copy" },
        .{ .key = "F6", .label = "move" },
    };

    const narrow = Rect{ .x = 0, .y = 0, .w = 90, .h = 22 };
    var buf: [MAX]Placed = undefined;
    const shown = place(narrow, narrow.right(), &entries, .chip, &buf);

    try testing.expect(shown.len < entries.len);
    for (shown) |one| {
        try testing.expect(one.label_x + Surface.textWidth(one.label) <= narrow.right());
    }
}

test "the limit is where the row stops, not the edge" {
    draw.useLinked();
    const area = Rect{ .x = 0, .y = 0, .w = 800, .h = 22 };
    const entries = [_]Key{
        .{ .key = "Tab", .label = "pane" },
        .{ .key = "Ret", .label = "open" },
        .{ .key = "F5", .label = "copy" },
    };

    var wide: [MAX]Placed = undefined;
    var tight: [MAX]Placed = undefined;
    const all = place(area, area.right(), &entries, .chip, &wide);
    const some = place(area, 100, &entries, .chip, &tight);

    try testing.expect(some.len < all.len);
}

test "a row with nowhere to put anything places nothing" {
    draw.useLinked();
    const none = Rect{ .x = 0, .y = 0, .w = 0, .h = 22 };
    var buf: [MAX]Placed = undefined;
    try testing.expectEqual(@as(usize, 0), place(none, none.right(), &.{
        .{ .key = "Tab", .label = "pane" },
    }, .chip, &buf).len);
}

test "no more keys are placed than the caller has room for" {
    draw.useLinked();
    const area = Rect{ .x = 0, .y = 0, .w = 4000, .h = 22 };
    const entries = [_]Key{
        .{ .key = "a", .label = "one" },
        .{ .key = "b", .label = "two" },
        .{ .key = "c", .label = "three" },
    };
    var two: [2]Placed = undefined;
    try testing.expectEqual(@as(usize, 2), place(area, area.right(), &entries, .chip, &two).len);
}

test "a press lands on the key whose chip or label is under it" {
    const area = Rect{ .x = 0, .y = 0, .w = 400, .h = 24 };
    const entries = [_]Key{ .{ .key = "F5", .label = "copy" }, .{ .key = "F6", .label = "move" } };
    var buf: [MAX]Placed = undefined;
    const shown = place(area, area.right(), &entries, .chip, &buf);
    const mid = shown[0].chip.y + 2;
    try testing.expectEqual(@as(?usize, 0), hit(shown, shown[0].chip.x + 1, mid));
    try testing.expectEqual(@as(?usize, 0), hit(shown, shown[0].label_x + 1, mid));
    try testing.expectEqual(@as(?usize, 1), hit(shown, shown[1].label_x + 1, mid));
    try testing.expectEqual(@as(?usize, null), hit(shown, 399, mid));
    try testing.expectEqual(@as(?usize, null), hit(shown, shown[0].chip.x + 1, area.bottom() + 5));
}

test "a click presses the key of the chip under it, and nothing where a key names no press" {
    const area = Rect{ .x = 0, .y = 0, .w = 400, .h = 24 };
    const entries = [_]Key{
        .{ .key = "F5", .label = "copy", .press = .{ .key = .{ .code = .f5 } } },
        .{ .key = "e", .label = "eject", .press = .{ .character = 'e' } },
        .{ .key = "\u{2190}\u{2192}", .label = "walk" },
    };
    var buf: [MAX]Placed = undefined;
    const shown = place(area, area.right(), &entries, .chip, &buf);
    const mid = shown[0].chip.y + 2;
    try testing.expectEqual(KeyPress{ .key = .{ .code = .f5 } }, pressedAt(shown, &entries, shown[0].label_x + 1, mid));
    try testing.expectEqual(KeyPress{ .character = 'e' }, pressedAt(shown, &entries, shown[1].chip.x + 1, mid));
    try testing.expectEqual(KeyPress.none, pressedAt(shown, &entries, shown[2].chip.x + 1, mid));
    try testing.expectEqual(KeyPress.none, pressedAt(shown, &entries, 399, mid));
}
