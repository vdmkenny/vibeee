//! Editable text: a buffer, the lines it breaks into, and a control that edits
//! it.
//!
//! Split the way the terminal is, and for the same reason. The buffer and the
//! line walker are arithmetic over bytes with no window in sight, so they can
//! be tested on the host; the control on top of them is the part that needs a
//! surface and a keyboard.
//!
//! Soft wrapped rather than horizontally scrolled. On a panel 800 pixels wide
//! a document that runs off the side is a document read one scroll bar drag at
//! a time, and wrapping means the cursor only ever has to move in two
//! directions.
//!
//! Measured in pixels rather than columns, because the face is proportional.
//! A terminal is the only thing here that wants a grid, and it has its own.

const std = @import("std");
const draw = @import("draw.zig");
const scroll = @import("scroll.zig");
const eui_context_menu = @import("context_menu.zig");
const str = @import("lib").str;
const text_mod = @import("lib").text;
const theme = @import("theme.zig");
const widget = @import("widget.zig");

const Rect = draw.Rect;
const Surface = draw.Surface;
const KeyCode = widget.KeyCode;

// ---------------------------------------------------------------------------
// The buffer
// ---------------------------------------------------------------------------

/// Text in storage the caller owns.
///
/// A flat array, moved on every edit. A gap buffer would be faster and is not
/// needed: the documents this opens are kilobytes, and moving a few of those
/// is thousands of times less work than drawing the result.
pub const Buffer = struct {
    bytes: []u8,
    len: usize = 0,

    pub fn slice(self: *const Buffer) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn clear(self: *Buffer) void {
        self.len = 0;
    }

    /// Insert at a byte offset. False when it would not fit, which the caller
    /// has to notice: silently dropping what someone typed is worse than
    /// refusing it.
    pub fn insert(self: *Buffer, at: usize, text: []const u8) bool {
        if (self.len + text.len > self.bytes.len) return false;
        const point = @min(at, self.len);

        @memmove(
            self.bytes[point + text.len ..][0 .. self.len - point],
            self.bytes[point..self.len],
        );
        @memcpy(self.bytes[point..][0..text.len], text);
        self.len += text.len;
        return true;
    }

    pub fn remove(self: *Buffer, from: usize, to: usize) void {
        const start = @min(from, self.len);
        const end = @min(@max(to, start), self.len);
        if (end == start) return;

        @memmove(self.bytes[start..][0 .. self.len - end], self.bytes[end..self.len]);
        self.len -= end - start;
    }

    /// The offset of the character before `at`.
    pub fn before(self: *const Buffer, at: usize) usize {
        return text_mod.charBefore(self.bytes[0..self.len], at);
    }

    /// The offset of the character after `at`.
    pub fn after(self: *const Buffer, at: usize) usize {
        if (at >= self.len) return self.len;
        return at + text_mod.charWidth(self.bytes[0..self.len], at);
    }
};

// ---------------------------------------------------------------------------
// Lines
// ---------------------------------------------------------------------------

pub const Line = struct {
    start: usize,
    /// One past the last byte shown. A wrapped line's break is not shown, and
    /// neither is the newline that ends a hard one.
    end: usize,
    /// The offset the next line starts at, which skips a newline and does not
    /// skip a wrap.
    next: usize,
};

/// Walk the visual lines of `text` wrapped at `width` pixels.
///
/// One definition of a line, used by drawing and by cursor movement alike. Two
/// would drift, and the symptom is a cursor that draws in a different place
/// from the one it edits at.
pub const Lines = struct {
    text: []const u8,
    font: *const draw.Font,
    width: i32,
    pos: usize = 0,
    finished: bool = false,

    pub fn next(self: *Lines) ?Line {
        if (self.finished) return null;

        const start = self.pos;
        var i = start;
        var x: i32 = 0;
        // Where the last space was, so a break can fall between words.
        var space: ?usize = null;

        while (i < self.text.len) {
            const byte = self.text[i];
            if (byte == '\n') {
                self.pos = i + 1;
                if (self.pos > self.text.len) self.finished = true;
                return .{ .start = start, .end = i, .next = i + 1 };
            }

            const n = text_mod.charWidth(self.text, i);
            const advance: i32 = @intCast(self.font.measure(self.text[i..][0..n]));

            // Never breaks before the first character: a window narrower than
            // one glyph would otherwise produce lines that hold nothing and
            // never advance.
            if (x + advance > self.width and i > start) {
                // Breaking after the space keeps it on the line above, where a
                // trailing space is invisible, rather than starting the next
                // line with one.
                const at = if (space) |sp| sp + 1 else i;
                self.pos = at;
                return .{ .start = start, .end = at, .next = at };
            }

            if (byte == ' ') space = i;
            i += n;
            x += advance;
        }

        self.finished = true;
        return .{ .start = start, .end = self.text.len, .next = self.text.len };
    }
};

pub fn lines(text: []const u8, font: *const draw.Font, width: i32) Lines {
    return .{ .text = text, .font = font, .width = @max(width, 1) };
}

/// How many visual lines `text` occupies.
pub fn count(text: []const u8, font: *const draw.Font, width: i32) usize {
    var n: usize = 0;
    var it = lines(text, font, width);
    while (it.next()) |_| n += 1;
    return n;
}

/// Which visual line an offset falls on, and how far along it in pixels.
pub const Position = struct { line: usize, x: i32 };

pub fn positionOf(text: []const u8, font: *const draw.Font, width: i32, offset: usize) Position {
    var index: usize = 0;
    var it = lines(text, font, width);
    var last = Line{ .start = 0, .end = 0, .next = 0 };
    var last_index: usize = 0;

    while (it.next()) |line| : (index += 1) {
        // The first line that has not gone past the offset yet. `next` rather
        // than `end`, so an offset on a newline belongs to the line that
        // newline terminates rather than to the one after it.
        if (offset < line.next) {
            const upto = text[line.start..@min(@max(offset, line.start), line.end)];
            return .{ .line = index, .x = @intCast(font.measure(upto)) };
        }
        last = line;
        last_index = index;
    }

    // Past every line, which is where the cursor sits at the end of the text.
    // Reached by falling through rather than by a test inside the loop: a
    // document ending in a newline has a last line that is empty and holds
    // nothing to compare against, and treating the end of the text as part of
    // the line before it put the cursor at the end of the previous line until
    // the next character was typed.
    return .{ .line = last_index, .x = @intCast(font.measure(text[last.start..last.end])) };
}

/// The line at `index`, or the last one.
pub fn lineAt(text: []const u8, font: *const draw.Font, width: i32, index: usize) Line {
    var it = lines(text, font, width);
    var last = Line{ .start = 0, .end = 0, .next = 0 };
    var i: usize = 0;

    while (it.next()) |line| : (i += 1) {
        last = line;
        if (i == index) return line;
    }
    return last;
}

/// The offset nearest `x` pixels into a line.
///
/// Nearest rather than the one it falls inside, so clicking the right half of
/// a character puts the cursor after it, which is where a click there means.
pub fn offsetAt(text: []const u8, font: *const draw.Font, line: Line, x: i32) usize {
    var i = line.start;
    var pen: i32 = 0;

    while (i < line.end) {
        const n = text_mod.charWidth(text, i);
        const advance: i32 = @intCast(font.measure(text[i..][0..n]));
        if (x < pen + @divTrunc(advance, 2)) return i;
        pen += advance;
        i += n;
    }
    return line.end;
}

// ---------------------------------------------------------------------------
// The control
// ---------------------------------------------------------------------------

/// What an editable text area remembers between passes.
pub const Editor = struct {
    /// Shown as stars rather than as itself: a secret being typed. What is
    /// measured and painted is the stars, so the cursor and the selection
    /// stand where they would on the text they hide; the text itself is
    /// untouched, and a passphrase is what the buffer holds.
    masked: bool = false,
    /// Byte offset of the insertion point.
    cursor: usize = 0,
    /// Where a selection began, or null when there is none.
    anchor: ?usize = null,
    /// First visual line shown.
    scroll: usize = 0,
    /// The pixel column to aim for when moving up and down, so a cursor
    /// crossing a short line comes back to where it was rather than staying at
    /// its end.
    goal: ?i32 = null,
    /// A second press took the whole of a line, and the drag the button is
    /// still held for leaves it whole rather than cutting it down to wherever
    /// the pointer wanders.
    whole: bool = false,
    /// Set on any change to the text, for the caller's modified flag.
    edited: bool = false,
    /// Shown but not changed. Everything that reads still works: the cursor
    /// moves, a selection is made, a copy is taken. What a preview of a file
    /// wants, and what a log pane wants, and neither of them wants a second
    /// text control to get it.
    read_only: bool = false,
    /// What an empty field says, dimly, until something is typed: the shape
    /// of what goes there, or an example of it. Never part of the text.
    hint: []const u8 = "",
    /// Paint on the next pass whatever else: set by a change made after
    /// this pass painted, a command from the menu or a drag of the bar, so
    /// the next pass shows it without the whole window being repainted.
    repaint: bool = false,
    bar: scroll.State = .{},
    /// What each row showed when it was last painted, hashed, so a pass that
    /// changed one line paints one line.
    row_marks: [ROWS_MAX]i32 = @splat(0),
    /// What the rows were painted under: where they sit, how wide they wrap
    /// and whether the control has the keyboard. A row is compared with its
    /// mark only while this holds; a change to any of it moves or recolours
    /// every row.
    ground_mark: i32 = 0,
    /// What the last pass worked out by walking the whole text.
    layout: Layout = .{},

    pub fn selection(self: *const Editor) ?struct { from: usize, to: usize } {
        const anchor = self.anchor orelse return null;
        if (anchor == self.cursor) return null;
        return .{ .from = @min(anchor, self.cursor), .to = @max(anchor, self.cursor) };
    }

    /// Put the cursor somewhere, extending or dropping the selection.
    fn moveTo(self: *Editor, offset: usize, extend: bool) void {
        if (extend) {
            if (self.anchor == null) self.anchor = self.cursor;
        } else {
            self.anchor = null;
        }
        self.cursor = offset;
    }

    fn deleteSelection(self: *Editor, buffer: *Buffer) bool {
        const span = self.selection() orelse return false;
        buffer.remove(span.from, span.to);
        self.cursor = span.from;
        self.anchor = null;
        self.edited = true;
        return true;
    }

    /// Select the whole text, so that what is typed next replaces it.
    fn selectAll(self: *Editor, buffer: *const Buffer) bool {
        if (buffer.len == 0) return false;
        self.anchor = 0;
        self.cursor = buffer.len;
        self.goal = null;
        return true;
    }
};

/// What a pass works out by walking the whole text, kept for the passes
/// after. Counting the lines measures every letter of the text, and a pass
/// the pointer alone brought about has nothing to walk it for.
const Layout = struct {
    /// What the count and the place were worked out from.
    width: i32 = 0,
    len: usize = 0,
    cursor: usize = 0,
    /// How many visual lines the text wraps into at `width`.
    wrapped: usize = 0,
    /// The width the caret's place was worked out at, which is `width` or
    /// that and the scrollbar's when there is none.
    box_width: i32 = 0,
    /// Which line the caret is on and how far along it, or null until the
    /// width it is placed at is known.
    here: ?Position = null,

    /// Whether the count still describes the text.
    fn holds(self: Layout, width: i32, len: usize, cursor: usize) bool {
        return self.here != null and self.width == width and self.len == len and self.cursor == cursor;
    }
};

/// The face text is edited in. The interface face, not the terminal's: a
/// document is read, and a grid is for a program that draws one.
pub fn face() *const draw.Font {
    return draw.ui_font;
}

/// Which line and column an offset is at, counted from one because that is
/// how every other thing that says "line 9" counts.
pub const Place = struct { line: usize, column: usize };

pub fn placeOf(text: []const u8, offset: usize) Place {
    var at = Place{ .line = 1, .column = 1 };
    var i: usize = 0;
    while (i < offset and i < text.len) : (i += 1) {
        if (text[i] == '\n') {
            at.line += 1;
            at.column = 1;
        } else if (text[i] & 0xC0 != 0x80) {
            // Continuation bytes are the same character as the byte before
            // them, so a column is characters rather than bytes.
            at.column += 1;
        }
    }
    return at;
}

/// The inside of a text area: its frame and padding taken off.
/// How wide the mark that says where typing goes is. One pixel: on a panel
/// this dense a wider one is a block sitting in the words.
const CARET_WIDTH = 1;

pub fn inner(area: Rect) Rect {
    return area.inset(2);
}

/// The same, less the scrollbar, which is what the text actually wraps into.
fn writable(area: Rect, scrollable: bool) Rect {
    var box = inner(area);
    if (scrollable) box.w -= scroll.WIDTH;
    return box;
}

pub fn rowsIn(area: Rect) usize {
    const h: usize = @intCast(@max(inner(area).h, 1));
    return @max(h / @as(usize, face().height), 1);
}

/// An editable, scrolling, soft-wrapped text area.
/// The most a masked field shows: a secret is a line, never a document.
pub const MASK_MAX = 128;

/// The most rows painted one by one. A taller control paints whole.
const ROWS_MAX = 64;

/// What is measured and painted: the text, or a star per byte of it when the
/// editor hides what it holds. The mask is one byte per byte so every offset
/// in the text is the same offset in the mask.
pub fn shown(state: *const Editor, buffer: *const Buffer, mask: *[MASK_MAX]u8) []const u8 {
    if (!state.masked) return buffer.slice();
    const len = @min(buffer.len, MASK_MAX);
    @memset(mask[0..len], '*');
    return mask[0..len];
}

/// What an editor edits: a document, which a double click does nothing
/// special to, or a line, which a double click takes the whole of.
const Shape = enum { area, line };

pub fn edit(ctx: *widget.Context, area: Rect, state: *Editor, buffer: *Buffer) void {
    editAs(ctx, area, state, buffer, .area);
}

fn editAs(ctx: *widget.Context, area: Rect, state: *Editor, buffer: *Buffer, shape: Shape) void {
    const entry = ctx.slotFor(area) orelse return;
    const act = ctx.interact(entry, area);
    const entry_index = act.index;

    const rows = rowsIn(area);
    const line_height: i32 = @intCast(face().height);

    var mask: [MASK_MAX]u8 = undefined;
    const visible = shown(state, buffer, &mask);

    // Asked for by the caller: a text replaced after the last pass, a
    // command from the menu, a drag of the bar. Painted whole.
    const whole = state.repaint;
    state.repaint = false;
    var changed = whole;

    // Whether there is a scrollbar changes how wide the text may be, which
    // changes how many lines there are. Measured against the narrower width so
    // the answer cannot flip back and forth between the two.
    //
    // Counted again only when the text or the width could differ from what
    // was counted: a text the caller replaced, or one that is not the length
    // it was.
    const wrap_width = writable(area, true).w;
    if (whole or !state.layout.holds(wrap_width, visible.len, state.cursor)) {
        state.layout = .{
            .width = wrap_width,
            .len = visible.len,
            .cursor = state.cursor,
            .wrapped = count(visible, face(), wrap_width),
        };
    }
    const wrapped = state.layout.wrapped;
    const scrollable = wrapped > rows;
    const box = writable(area, scrollable);

    // Where the pointer is, in the text. One conversion, used by the click
    // that puts the cursor somewhere and by the drag that selects.
    const under = struct {
        fn at(state_in: *const Editor, text: []const u8, box_in: Rect, ctx_in: *const widget.Context, height: i32) usize {
            const line_index = state_in.scroll +
                @as(usize, @intCast(@max(@divTrunc(ctx_in.pointer_y - box_in.y, height), 0)));
            const line = lineAt(text, face(), box_in.w, line_index);
            return offsetAt(text, face(), line, ctx_in.pointer_x - box_in.x);
        }
    }.at;

    if (act.over and ctx.pressedThisPass()) {
        // A line pressed twice is a line to replace, and the second press
        // takes all of it. Otherwise a press puts the cursor where it lands,
        // and held with shift it extends what is selected rather than
        // starting again, which is how a long selection is made without
        // dragging across a screen this size.
        state.whole = shape == .line and act.clicks >= 2 and state.selectAll(buffer);
        if (!state.whole) state.moveTo(under(state, visible, box, ctx, line_height), ctx.key_mods.shift);
        state.goal = null;
        changed = true;
    }

    // Dragging selects. The press already put the cursor where it started,
    // so every move after it extends from there, unless the press took the
    // whole line.
    if (act.holding and !ctx.pressedThisPass() and !state.whole) {
        const to = under(state, visible, box, ctx, line_height);
        if (to != state.cursor) {
            state.moveTo(to, true);
            state.goal = null;
            changed = true;
        }
    }

    // The other button offers what can be done to the text, wherever the
    // pointer is: over a selection or not, the rows are the same and the ones
    // that do not apply do nothing.
    if (act.over and ctx.takeRightPress()) {
        eui_context_menu.open(ctx, entry_index, &MENU_ROWS);
        ctx.again();
    }

    if (act.over) {
        const wheel = ctx.takeWheel();
        if (wheel != 0) {
            const limit = wrapped -| rows;
            state.scroll = @min(if (wheel < 0) state.scroll + 3 else state.scroll -| 3, limit);
            changed = true;
        }
    }

    // The keyboard's way to the same menu: the key next to the space bar
    // that has this picture on it, and the chord for a keyboard without one.
    // A menu reachable only by pointer is a menu that stops working when the
    // touchpad does.
    const asked_for_menu = ctx.pending_key == .menu or
        (ctx.pending_key == .f10 and ctx.key_mods.shift);
    if (ctx.focus == entry_index and asked_for_menu) {
        ctx.pending_key = .none;
        const here = positionOf(visible, face(), box.w, state.cursor);
        const row: i32 = @intCast(here.line -| state.scroll);
        eui_context_menu.openAt(box.x + here.x, box.y + (row + 1) * line_height, entry_index, &MENU_ROWS);
        ctx.again();
    }

    if (ctx.takeKeyFor(entry)) |code| {
        if (key(state, buffer, code, ctx.key_mods, box.w, rows, ctx.clipboard)) changed = true;
    }
    if (ctx.takeTextFor(entry)) |codepoint| {
        if (insert(state, buffer, codepoint)) changed = true;
    }

    // Follow the cursor. Done after every input rather than in each branch, so
    // a caller that moved the cursor itself gets it too. The text may have
    // changed above, so what is shown is taken again, and the count and the
    // caret's place with it; a pass that changed nothing keeps both.
    const now = shown(state, buffer, &mask);
    if (changed) {
        state.layout = .{
            .width = wrap_width,
            .len = now.len,
            .cursor = state.cursor,
            .wrapped = count(now, face(), wrap_width),
        };
    }
    if (state.layout.here == null or state.layout.box_width != box.w) {
        state.layout.box_width = box.w;
        state.layout.here = positionOf(now, face(), box.w, state.cursor);
    }
    const here = state.layout.here.?;
    if (here.line < state.scroll) {
        state.scroll = here.line;
        changed = true;
    }
    if (here.line >= state.scroll + rows) {
        state.scroll = here.line + 1 - rows;
        changed = true;
    }

    // Whole when the frame or every row has to be painted: the control is
    // newly placed or damaged, focus moved, the text scrolled or wraps at
    // another width. Otherwise only the rows that would show something
    // else, which on a keystroke is the row the caret is on.
    const ground = groundMark(box, state.scroll, act.focused);
    if (whole or ctx.needsPaint(entry, .idle) or state.ground_mark != ground or rows > ROWS_MAX) {
        entry.visual = .idle;
        state.ground_mark = ground;
        paint(ctx.surface, area, box, state, buffer, rows, act.focused, here);
        ctx.addDamage(area);
    } else if (changed) {
        paintChanged(ctx, box, state, buffer, rows, act.focused, here);
    }

    // Last, so it stands over the text it belongs to.
    if (eui_context_menu.openedBy(entry_index)) {
        if (eui_context_menu.run(ctx)) |chosen| {
            // What can be done to the text is a command each, so a setting
            // chosen on a menu of none is a thing that cannot happen.
            const row = switch (chosen) {
                .row => |row| row,
                .value => return,
            };
            if (commandOf(row)) |command| {
                if (run(state, buffer, command, ctx.clipboard)) {
                    state.repaint = true;
                    ctx.again();
                }
            }
        }
    }

    // After the text, so it draws over the frame rather than under it.
    if (scrollable) {
        const bar = Rect{
            .x = inner(area).right() - scroll.WIDTH,
            .y = box.y,
            .w = scroll.WIDTH,
            .h = box.h,
        };
        const dragged = ctx.scrollbar(bar, &state.bar, state.scroll, wrapped, rows);
        if (dragged != state.scroll) {
            state.scroll = dragged;
            state.repaint = true;
            ctx.again();
        }
    }
}

/// What cut, copy and paste do, and what the other mouse button offers.
///
/// Held here rather than in each program: every text field on the system
/// should answer the same three chords, and a program that had to implement
/// them is a program that will implement two of them.
pub const Command = enum { cut, copy, paste, select_all };

pub fn run(state: *Editor, buffer: *Buffer, what: Command, clip: widget.Clipboard) bool {
    // Copying out of something that cannot be changed is the whole point of
    // being able to select in it; the rest of these change it.
    if (state.read_only and what != .copy and what != .select_all) return false;

    switch (what) {
        .copy => {
            const span = state.selection() orelse return false;
            clip.put(buffer.slice()[span.from..span.to]);
            return false;
        },
        .cut => {
            const span = state.selection() orelse return false;
            clip.put(buffer.slice()[span.from..span.to]);
            return state.deleteSelection(buffer);
        },
        .paste => {
            const text = clip.get();
            if (text.len == 0) return false;
            _ = state.deleteSelection(buffer);
            if (!buffer.insert(state.cursor, text)) return false;
            state.cursor += text.len;
            state.goal = null;
            state.edited = true;
            return true;
        },
        .select_all => return state.selectAll(buffer),
    }
}

/// A paragraph of text that is read, wrapped into `area` and nothing more.
///
/// Returns the height it took, so whatever comes under it knows where to
/// start: a page whose prose is one line longer in another language should
/// push what follows down rather than draw over it.
pub fn paragraph(surface: Surface, area: Rect, words: []const u8, ink: draw.Color) i32 {
    const line_height: i32 = @intCast(face().height);
    const clipped = surface.clipped(area);

    var y = area.y;
    var it = lines(words, face(), area.w);
    while (it.next()) |line| {
        clipped.text(area.x, y, words[line.start..line.end], ink);
        y += line_height;
    }
    return y - area.y;
}

/// Every chord a text field or a document answers, and what it does.
///
/// Here rather than in whatever draws a help page: these belong to the
/// toolkit, work in every window without any program asking for them, and a
/// list kept somewhere else is a list that says the old ones.
pub const CHORDS = [_]struct { chord: []const u8, says: []const u8 }{
    .{ .chord = "Ctrl+X", .says = "cut what is selected" },
    .{ .chord = "Ctrl+C", .says = "copy it" },
    .{ .chord = "Ctrl+V", .says = "paste" },
    .{ .chord = "Ctrl+A", .says = "select everything" },
    .{ .chord = "Ctrl+W", .says = "delete the word before the cursor" },
    .{ .chord = "Ctrl+U", .says = "delete to the start of the line" },
    .{ .chord = "Ctrl+Left, Ctrl+Right", .says = "move a word at a time" },
    .{ .chord = "Ctrl+Home, Ctrl+End", .says = "the start and end of the document" },
    .{ .chord = "Shift+any of these", .says = "select while moving" },
    .{ .chord = "Menu, Shift+F10", .says = "the menu the other mouse button opens" },
};

/// The rows the other mouse button opens, in the order every system puts
/// them, each with the chord that does the same thing.
const MENU_ROWS = [_]eui_context_menu.Row{
    .{ .command = .{ .label = "Cut", .mark = .icon(.cut), .detail = "Ctrl+X" } },
    .{ .command = .{ .label = "Copy", .mark = .icon(.copy), .detail = "Ctrl+C" } },
    .{ .command = .{ .label = "Paste", .mark = .icon(.paste), .detail = "Ctrl+V" } },
    .rule,
    .{ .command = .{ .label = "Select all", .mark = .icon(.select_all), .detail = "Ctrl+A" } },
};

fn commandOf(row: usize) ?Command {
    return switch (row) {
        0 => .cut,
        1 => .copy,
        2 => .paste,
        4 => .select_all,
        else => null,
    };
}

fn insert(state: *Editor, buffer: *Buffer, codepoint: u32) bool {
    if (state.read_only) return false;
    if (codepoint < 0x20 and codepoint != '\t') return false;

    var utf8: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(@intCast(codepoint), &utf8) catch return false;

    _ = state.deleteSelection(buffer);
    if (!buffer.insert(state.cursor, utf8[0..n])) return false;

    state.cursor += n;
    state.goal = null;
    state.edited = true;
    return true;
}

fn key(
    state: *Editor,
    buffer: *Buffer,
    code: KeyCode,
    mods: widget.Modifiers,
    width: i32,
    rows: usize,
    clip: widget.Clipboard,
) bool {
    const text = buffer.slice();
    const extend = mods.shift;

    // The three chords, before the keys they are held with mean anything
    // else: Ctrl+C is not a C, and a field that typed one would be a field
    // nobody could copy out of.
    if (mods.control) {
        const what: ?Command = switch (code) {
            .x => .cut,
            .c => .copy,
            .v => .paste,
            .a => .select_all,
            else => null,
        };
        if (what) |command| {
            _ = run(state, buffer, command, clip);
            return true;
        }

        // The two the shell answers, so a field and a prompt take the same
        // corrections: back over a word, and away with the line.
        switch (code) {
            .w => {
                if (state.read_only) return true;
                if (!state.deleteSelection(buffer)) {
                    const from = str.wordBefore(text, state.cursor);
                    if (from < state.cursor) {
                        buffer.remove(from, state.cursor);
                        state.cursor = from;
                        state.edited = true;
                    }
                }
                state.goal = null;
                return true;
            },
            .u => {
                if (state.read_only) return true;
                const here = positionOf(text, face(), width, state.cursor);
                const from = lineAt(text, face(), width, here.line).start;
                state.anchor = null;
                if (from < state.cursor) {
                    buffer.remove(from, state.cursor);
                    state.cursor = from;
                    state.edited = true;
                }
                state.goal = null;
                return true;
            },
            else => {},
        }
    }

    // A move is a change like any edit: the cursor, or what is selected, is
    // drawn somewhere else, and a field that did not paint it would look as
    // though the key had done nothing.
    switch (code) {
        .left => {
            const to = if (mods.control) str.wordBefore(text, state.cursor) else buffer.before(state.cursor);
            state.moveTo(to, extend);
            state.goal = null;
            return true;
        },
        .right => {
            const to = if (mods.control) str.wordAfter(text, state.cursor) else buffer.after(state.cursor);
            state.moveTo(to, extend);
            state.goal = null;
            return true;
        },
        .up => {
            vertical(state, text, width, -1, extend);
            return true;
        },
        .down => {
            vertical(state, text, width, 1, extend);
            return true;
        },
        .page_up => {
            vertical(state, text, width, -@as(i32, @intCast(rows)), extend);
            return true;
        },
        .page_down => {
            vertical(state, text, width, @intCast(rows), extend);
            return true;
        },
        // Held with the modifier the two ends are the document's, which is
        // what every editor has meant by it for thirty years.
        .home => {
            if (mods.control) {
                state.moveTo(0, extend);
            } else {
                const here = positionOf(text, face(), width, state.cursor);
                state.moveTo(lineAt(text, face(), width, here.line).start, extend);
            }
            state.goal = null;
            return true;
        },
        .end => {
            if (mods.control) {
                state.moveTo(text.len, extend);
            } else {
                const here = positionOf(text, face(), width, state.cursor);
                state.moveTo(lineAt(text, face(), width, here.line).end, extend);
            }
            state.goal = null;
            return true;
        },
        .enter, .kp_enter, .tab, .backspace, .delete => if (state.read_only) return false,
        else => {},
    }

    switch (code) {
        .enter, .kp_enter => {
            _ = state.deleteSelection(buffer);
            if (!buffer.insert(state.cursor, "\n")) return true;
            state.cursor += 1;
            state.goal = null;
            state.edited = true;
        },
        .tab => {
            _ = state.deleteSelection(buffer);
            if (!buffer.insert(state.cursor, "    ")) return true;
            state.cursor += 4;
            state.goal = null;
            state.edited = true;
        },
        .backspace => {
            if (!state.deleteSelection(buffer)) {
                const from = buffer.before(state.cursor);
                if (from == state.cursor) return true;
                buffer.remove(from, state.cursor);
                state.cursor = from;
                state.edited = true;
            }
            state.goal = null;
        },
        .delete => {
            if (!state.deleteSelection(buffer)) {
                buffer.remove(state.cursor, buffer.after(state.cursor));
                state.edited = true;
            }
            state.goal = null;
        },
        else => return false,
    }
    return true;
}

fn vertical(state: *Editor, text: []const u8, width: i32, by: i32, extend: bool) void {
    const here = positionOf(text, face(), width, state.cursor);
    const goal = state.goal orelse here.x;

    const target: usize = if (by < 0)
        here.line -| @as(usize, @intCast(-by))
    else
        here.line + @as(usize, @intCast(by));

    const line = lineAt(text, face(), width, target);
    state.moveTo(offsetAt(text, face(), line, goal), extend);
    // Kept across the move, so a run of Up keys tracks the original column
    // rather than the shortest line it passed through.
    state.goal = goal;
}

/// What one row of the control shows: a line of the text or nothing past
/// the last one, the part of it that is selected, and the caret when it
/// stands on this row.
const Row = struct {
    line: ?Line = null,
    /// The selected part of the line, as offsets from its start. Empty when
    /// `from` and `to` meet.
    from: usize = 0,
    to: usize = 0,
    /// The line's newline is inside the selection, shown as a marked space
    /// after it.
    newline_selected: bool = false,
    /// Where the caret stands on this row, or null when it stands elsewhere.
    caret_x: ?i32 = null,
    /// Shown dimly on the first row while the text is empty.
    hint: []const u8 = "",
};

/// The rows of the control in order, from the first shown to the last the
/// box has room for, past the end of the text included.
const RowWalk = struct {
    it: Lines,
    /// Which visual line the walker takes next.
    line_index: usize = 0,
    scroll: usize,
    rows: usize,
    row: usize = 0,
    span: ?struct { from: usize, to: usize },
    /// Where the caret is drawn, or null when it is not drawn at all.
    caret: ?Position,
    hint: []const u8,

    fn init(text: []const u8, width: i32, state: *const Editor, rows: usize, focused: bool, here: Position) RowWalk {
        const span = state.selection();
        return .{
            .it = lines(text, face(), width),
            .scroll = state.scroll,
            .rows = rows,
            .span = if (span) |sp| .{ .from = sp.from, .to = sp.to } else null,
            .caret = if (focused and span == null) here else null,
            .hint = if (text.len == 0) state.hint else "",
        };
    }

    fn next(self: *RowWalk) ?Row {
        if (self.row == self.rows) return null;
        const wanted = self.scroll + self.row;

        // The visual line this row shows, if the text reaches it.
        var line: ?Line = null;
        while (self.line_index <= wanted) {
            const got = self.it.next() orelse break;
            if (self.line_index == wanted) line = got;
            self.line_index += 1;
        }

        var out = Row{ .line = line };
        if (self.row == 0) out.hint = self.hint;
        if (line) |l| {
            if (self.span) |sp| {
                const from = @max(sp.from, l.start);
                const to = @min(sp.to, l.end);
                if (from < to) {
                    out.from = from - l.start;
                    out.to = to - l.start;
                }
                out.newline_selected = l.next > l.end and l.end >= sp.from and l.end < sp.to;
            }
        }
        if (self.caret) |at| {
            if (at.line == wanted) out.caret_x = at.x;
        }
        self.row += 1;
        return out;
    }
};

/// A row hashed: its letters, the part of them selected, and the caret
/// where it is on it.
fn rowMark(text: []const u8, row: Row) i32 {
    var h = widget.Fingerprint{};
    if (row.line) |line| {
        h.text(text[line.start..line.end]);
        h.number(row.from);
        h.number(row.to);
        h.flag(row.newline_selected);
    }
    h.flag(row.line != null);
    h.number(if (row.caret_x) |x| @as(usize, @intCast(x)) + 1 else 0);
    h.text(row.hint);
    return h.done();
}

/// What every row is painted under, hashed: the box the lines wrap into and
/// sit in, how far the text is scrolled, and whether the caret is drawn.
fn groundMark(box: Rect, scroll_at: usize, focused: bool) i32 {
    var h = widget.Fingerprint{};
    h.number(@as(u32, @bitCast(box.x)));
    h.number(@as(u32, @bitCast(box.y)));
    h.number(@as(u32, @bitCast(box.w)));
    h.number(@as(u32, @bitCast(box.h)));
    h.number(scroll_at);
    h.flag(focused);
    return h.done();
}

/// One row: its ground when asked for, the hint, the letters with the
/// selected ones on the accent, the mark for a selected newline, and the
/// caret.
fn paintRow(surface: Surface, box: Rect, y: i32, text: []const u8, row: Row, ground: ?draw.Color) void {
    const t = theme.current();
    const line_height: i32 = @intCast(face().height);
    if (ground) |colour| surface.fill(.{ .x = box.x, .y = y, .w = box.w, .h = line_height }, colour);

    // Clear of the caret, which sits at the start of an empty field and
    // would otherwise be drawn down the first letter of the hint: a caret
    // through an eight makes it a B.
    if (row.hint.len > 0) surface.text(box.x + CARET_WIDTH + 1, y, row.hint, t.text_dim);

    if (row.line) |line| {
        var x = box.x;
        var i = line.start;
        while (i < line.end) {
            const n = text_mod.charWidth(text, i);
            const piece = text[i..][0..n];
            const advance: i32 = @intCast(face().measure(piece));
            const at = i - line.start;
            const selected = at >= row.from and at < row.to;

            if (selected) {
                surface.fill(.{ .x = x, .y = y, .w = advance, .h = line_height }, t.accent);
            }
            surface.text(x, y, piece, if (selected) t.accent_text else t.text);

            x += advance;
            i += n;
        }

        // A newline inside the selection shows as a marked space, so a
        // multi-line selection does not look like it stops at each line end.
        if (row.newline_selected) {
            const space: i32 = @intCast(face().advance(' '));
            surface.fill(.{ .x = x, .y = y, .w = space, .h = line_height }, t.accent);
        }
    }

    // A bar between characters rather than a block over one: this is an
    // insertion point, and a block says the character under it is selected.
    if (row.caret_x) |cx| {
        surface.fill(.{ .x = box.x + cx, .y = y, .w = CARET_WIDTH, .h = line_height }, t.text);
    }
}

/// The frame and every row, and a mark of each row for the passes after.
fn paint(
    surface: Surface,
    area: Rect,
    box: Rect,
    state: *Editor,
    buffer: *const Buffer,
    rows: usize,
    focused: bool,
    here: Position,
) void {
    const t = theme.current();
    var mask: [MASK_MAX]u8 = undefined;
    const text = shown(state, buffer, &mask);
    const line_height: i32 = @intCast(face().height);

    surface.fillRounded(area, t.corner_radius, draw.Corners.all, t.surface_hot);
    surface.frameRounded(area, t.corner_radius, draw.Corners.all, if (focused) t.accent else t.line);

    const clipped = surface.clipped(box);
    var walk = RowWalk.init(text, box.w, state, rows, focused, here);
    var index: usize = 0;
    while (walk.next()) |row| : (index += 1) {
        paintRow(clipped, box, box.y + @as(i32, @intCast(index)) * line_height, text, row, null);
        if (index < ROWS_MAX) state.row_marks[index] = rowMark(text, row);
    }
}

/// The rows that would show something else than they did, and only those.
fn paintChanged(
    ctx: *widget.Context,
    box: Rect,
    state: *Editor,
    buffer: *const Buffer,
    rows: usize,
    focused: bool,
    here: Position,
) void {
    const t = theme.current();
    var mask: [MASK_MAX]u8 = undefined;
    const text = shown(state, buffer, &mask);
    const line_height: i32 = @intCast(face().height);

    const clipped = ctx.surface.clipped(box);
    var walk = RowWalk.init(text, box.w, state, rows, focused, here);
    var index: usize = 0;
    while (walk.next()) |row| : (index += 1) {
        const mark = rowMark(text, row);
        if (mark == state.row_marks[index]) continue;
        state.row_marks[index] = mark;

        const y = box.y + @as(i32, @intCast(index)) * line_height;
        paintRow(clipped, box, y, text, row, t.surface_hot);
        ctx.addDamage(.{ .x = box.x, .y = y, .w = box.w, .h = line_height });
    }
}

/// What a field starts as, and what it says while empty.
pub const FieldOptions = struct {
    initial: []const u8 = "",
    /// Shown dim while nothing has been typed.
    hint: []const u8 = "",
    /// Shown as stars: a key, a passphrase.
    secret: bool = false,
};

/// A one-line field with its own storage: what a question about a name, an
/// address or a key is typed into.
///
/// The three parts a field needs travel together, because a caller keeping
/// them apart has to remember to point the buffer at the storage before the
/// first pass, and a buffer pointing at nothing is a field that silently
/// takes no letters. Every field on this system is one of these; `field`
/// below is what one draws with, for the rare caller whose storage is
/// somewhere else already.
pub fn Field(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        pub const CAPACITY = capacity;

        storage: [capacity]u8 = @splat(0),
        buffer: Buffer = .{ .bytes = &.{} },
        editor: Editor = .{},

        /// Point the buffer at the storage and fill it. Called before the
        /// first pass, because a struct cannot point at itself before it
        /// exists.
        pub fn init(self: *Self, with: FieldOptions) void {
            self.buffer = .{ .bytes = &self.storage };
            self.buffer.clear();
            _ = self.buffer.insert(0, with.initial[0..@min(with.initial.len, capacity)]);
            self.editor = .{ .cursor = self.buffer.len, .hint = with.hint, .masked = with.secret };
        }

        /// Replace what it holds, leaving what it is: the hint, and whether
        /// it hides what is typed.
        pub fn set(self: *Self, value: []const u8) void {
            if (self.buffer.bytes.len == 0) self.buffer = .{ .bytes = &self.storage };
            self.buffer.clear();
            _ = self.buffer.insert(0, value[0..@min(value.len, capacity)]);
            self.editor.cursor = self.buffer.len;
            self.editor.anchor = null;
            // Set from outside, after whatever pass painted it last, so the
            // next pass shows it without the window being painted over.
            self.editor.repaint = true;
        }

        /// The same, but leaving the start of it showing rather than the end.
        /// What a field that names a place wants: the end of a long address is
        /// the part that says least about where it goes.
        pub fn setFromStart(self: *Self, value: []const u8) void {
            self.set(value);
            self.editor.cursor = 0;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.buffer.slice();
        }

        pub fn clear(self: *Self) void {
            self.set("");
        }

        /// Select all it holds, so that what is typed next replaces it:
        /// what moving the keyboard into an address or a search wants.
        pub fn selectAll(self: *Self) void {
            if (self.editor.selectAll(&self.buffer)) self.editor.repaint = true;
        }

        /// Draw it and take what is typed. True on the pass Enter was
        /// pressed, which is what a field is usually waiting for.
        pub fn run(self: *Self, ctx: *widget.Context, area: Rect) bool {
            // A field nobody called `init` on still holds what is typed.
            if (self.buffer.bytes.len == 0) self.buffer = .{ .bytes = &self.storage };
            return field(ctx, area, &self.editor, &self.buffer);
        }
    };
}

/// A one-line text field.
///
/// The same editor with Enter meaning "done" rather than "new line". Returns
/// true on the pass where Enter was pressed, which is what a field is usually
/// waiting for.
pub fn field(ctx: *widget.Context, area: Rect, state: *Editor, buffer: *Buffer) bool {
    // Enter is taken before the editor sees it, so it never lands in the text.
    const entry = ctx.slotFor(area) orelse return false;
    var accepted = false;

    if (ctx.focus == ctx.indexOf(entry)) {
        if (ctx.pending_key == .enter or ctx.pending_key == .kp_enter) {
            ctx.pending_key = .none;
            accepted = true;
        }
    }

    editAs(ctx, area, state, buffer, .line);
    return accepted;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "a move is a change the field paints, and held with shift it selects" {
    var storage: [16]u8 = undefined;
    var buffer = Buffer{ .bytes = &storage };
    buffer.clear();
    _ = buffer.insert(0, "hello");
    var state = Editor{ .cursor = 5 };

    try testing.expect(key(&state, &buffer, .left, .{}, 200, 1, .{}));
    try testing.expectEqual(@as(usize, 4), state.cursor);
    try testing.expect(state.selection() == null);

    try testing.expect(key(&state, &buffer, .left, .{ .shift = true }, 200, 1, .{}));
    const span = state.selection().?;
    try testing.expectEqual(@as(usize, 3), span.from);
    try testing.expectEqual(@as(usize, 4), span.to);
}

test "a second press on a line takes all of it, and the drag after leaves it so" {
    // The interface face comes from the font pack when a program starts,
    // and a test has none, so it borrows the face built in for tests.
    draw.ui_font = &@import("lib").font.spleen_8x16;
    var pixels: [96 * 24]draw.Color = @splat(.{});
    var ctx = widget.Context.init(Surface.init(&pixels, 96, 24, 96));
    var line: Field(16) = .{};
    line.init(.{ .initial = "hello" });
    const area = Rect{ .x = 0, .y = 0, .w = 96, .h = 24 };

    const pass = struct {
        fn at(c: *widget.Context, l: *Field(16), a: Rect, x: i32, down: bool) void {
            c.begin(x, 12, .{ .left = down });
            _ = l.run(c, a);
            c.end();
        }
    }.at;

    // One press puts the cursor down and selects nothing.
    ctx.postPress(10, 12, 1_000_000);
    pass(&ctx, &line, area, 10, true);
    pass(&ctx, &line, area, 10, false);
    try testing.expect(line.editor.selection() == null);

    // A second close behind it takes the whole line.
    ctx.postPress(10, 12, 1_200_000);
    pass(&ctx, &line, area, 10, true);
    const all = line.editor.selection().?;
    try testing.expectEqual(@as(usize, 0), all.from);
    try testing.expectEqual(@as(usize, 5), all.to);

    // The button still held, the pointer wanders, and all of it stays taken.
    pass(&ctx, &line, area, 40, true);
    try testing.expectEqual(@as(usize, 5), line.editor.selection().?.to);
    try testing.expectEqual(@as(usize, 0), line.editor.selection().?.from);
}

test "a keystroke paints the row it changed and no other" {
    draw.ui_font = &@import("lib").font.spleen_8x16;
    const W = 200;
    const H = 40;
    var pixels: [W * H]draw.Color = @splat(.{});
    var ctx = widget.Context.init(Surface.init(&pixels, W, H, W));
    var storage: [32]u8 = undefined;
    var buffer = Buffer{ .bytes = &storage };
    buffer.clear();
    _ = buffer.insert(0, "ab\ncd");
    var state = Editor{ .cursor = 5 };
    // Two rows: the area less its frame and padding holds two lines of the face.
    const area = Rect{ .x = 0, .y = 0, .w = W, .h = 36 };

    const pass = struct {
        fn quiet(c: *widget.Context, a: Rect, s: *Editor, b: *Buffer) usize {
            c.begin(10, 10, .{});
            edit(c, a, s, b);
            c.end();
            return c.damageList().len;
        }
    }.quiet;

    // A press puts the caret on the first row and gives the control the
    // keyboard, and the passes after it paint nothing.
    ctx.postPress(10, 10, 1_000_000);
    ctx.begin(10, 10, .{ .left = true });
    edit(&ctx, area, &state, &buffer);
    ctx.end();
    var settled = false;
    for (0..3) |_| {
        if (pass(&ctx, area, &state, &buffer) == 0) {
            settled = true;
            break;
        }
    }
    try testing.expect(settled);

    // A pixel of the second row's ground, set to something no paint uses.
    const sentinel = draw.Color.hex(0x123456);
    const second_row_y = inner(area).y + @as(i32, @intCast(face().height)) + 4;
    const watched = @as(usize, @intCast(second_row_y)) * W + 150;
    pixels[watched] = sentinel;

    ctx.postText('x');
    ctx.begin(10, 10, .{});
    edit(&ctx, area, &state, &buffer);
    ctx.end();

    try testing.expectEqualStrings("axb\ncd", buffer.slice());
    try testing.expectEqual(sentinel, pixels[watched]);
    const damage = ctx.damageList();
    try testing.expectEqual(@as(usize, 1), damage.len);
    try testing.expect(damage[0].bottom() <= second_row_y);
}

test "the text is walked again only when it could have changed" {
    draw.ui_font = &@import("lib").font.spleen_8x16;
    const W = 200;
    const H = 40;
    var pixels: [W * H]draw.Color = @splat(.{});
    var ctx = widget.Context.init(Surface.init(&pixels, W, H, W));
    var storage: [32]u8 = undefined;
    var buffer = Buffer{ .bytes = &storage };
    buffer.clear();
    _ = buffer.insert(0, "ab\ncd");
    var state = Editor{ .cursor = 5 };
    const area = Rect{ .x = 0, .y = 0, .w = W, .h = 36 };

    const pass = struct {
        fn run(c: *widget.Context, a: Rect, s: *Editor, b: *Buffer, down: bool) void {
            c.begin(10, 10, .{ .left = down });
            edit(c, a, s, b);
            c.end();
        }
    }.run;

    ctx.postPress(10, 10, 1_000_000);
    pass(&ctx, area, &state, &buffer, true);
    pass(&ctx, area, &state, &buffer, false);
    try testing.expectEqual(@as(usize, 2), state.layout.wrapped);

    // A newline typed is a line more, seen by the pass that typed it.
    ctx.postKey(.enter, .{});
    pass(&ctx, area, &state, &buffer, false);
    try testing.expectEqual(@as(usize, 3), state.layout.wrapped);
    try testing.expectEqual(buffer.len, state.layout.len);

    // A pass with nothing typed keeps the count.
    pass(&ctx, area, &state, &buffer, false);
    try testing.expectEqual(@as(usize, 3), state.layout.wrapped);

    // A text the caller replaced, of the same length, is counted afresh.
    buffer.clear();
    _ = buffer.insert(0, "abcdef");
    state.cursor = 6;
    state.repaint = true;
    pass(&ctx, area, &state, &buffer, false);
    try testing.expectEqual(@as(usize, 1), state.layout.wrapped);
}

test "a field nobody called init on takes what is typed" {
    draw.useLinked();
    var pixels: [120 * 40]draw.Color = @splat(.{});
    var ctx = widget.Context.init(Surface.init(&pixels, 120, 40, 120));
    var line: Field(8) = .{ .editor = .{ .hint = "Try" } };
    const where = Rect{ .x = 0, .y = 0, .w = 120, .h = 24 };

    // The first pass gives the only control the keyboard.
    ctx.begin(0, 0, .{});
    _ = line.run(&ctx, where);
    ctx.end();
    ctx.begin(0, 0, .{});
    ctx.postText('x');
    _ = line.run(&ctx, where);
    ctx.end();
    try testing.expectEqualStrings("x", line.slice());
}
