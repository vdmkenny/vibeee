//! libeui controls: the shared widget set.
//!
//! This is the `comctl` of the system. Anything that puts an interface on
//! screen, the compositor's own furniture included, draws it from here, so a
//! button looks and behaves the same everywhere and a new application gets the
//! whole look by asking for controls rather than by drawing rectangles.
//!
//! **Immediate-mode API, retained-mode painting.** Nuklear's calling
//! convention is the good part: a control is a function call that returns
//! whether it was activated, so there is no widget tree to keep in sync with
//! the program's own state. Nuklear's repaint model is the bad part on this
//! machine: redrawing everything every frame costs 1.5 MB of writes at 800x480
//! and the memory bandwidth to do that sixty times a second does not exist
//! here.
//!
//! So the calls are immediate and the painting is not. A control is identified
//! by where it is, its visual state is remembered between passes, and it is
//! only drawn when that state changes or when something else has damaged the
//! area under it. A pass over an interface where nothing happened writes no
//! pixels at all.

const std = @import("std");
const draw = @import("draw.zig");

const bar = @import("slider.zig");
const steps = @import("stepper.zig");
const tally = @import("pips.zig");
const gauge = @import("meter.zig");
const icons = @import("icon.zig");
const foot = @import("footer.zig");
const rails = @import("rail.zig");
const theme = @import("theme.zig");
const scroll_mod = @import("scroll.zig");
const tbl = @import("table.zig");
const context_menu = @import("context_menu.zig");
const dropdown = @import("dropdown.zig");

const Rect = draw.Rect;
const Surface = draw.Surface;

pub const Buttons = @import("lib").syscalls.Buttons;
pub const Modifiers = @import("lib").syscalls.Modifiers;

/// A key as a program receives it: a key by its code, with what was held,
/// or a character, which is how a letter is named on every layout.
pub const KeyPress = union(enum) {
    none,
    key: struct { code: KeyCode, mods: Modifiers = .{} },
    character: u21,
};

/// Keys the toolkit acts on itself, matching kernel/input.zig KeyCode.
pub const KeyCode = @import("lib").syscalls.KeyCode;

/// How soon after one press of the main button the next has to come to make
/// a double click, and how near it has to land. A thumb on a touchpad this
/// small is slower than a hand on a mouse, so the time is generous.
const DOUBLE_US: u64 = 500 * 1000;
const CLICK_SLOP = 4;

/// Where and when the main button last went down.
const Press = struct { x: i32 = 0, y: i32 = 0, at_us: u64 = 0 };

/// How a control looks right now. Kept per control so a pass can tell whether
/// anything needs redrawing.
pub const Visual = enum { idle, hot, active, checked, checked_hot };

/// How much of the eye a control asks for, which is about what it does
/// rather than about what state it is in.
pub const Emphasis = enum {
    /// The ordinary control surface, which is almost everything.
    plain,
    /// A step back, for a control that acts on what the plain ones made.
    quiet,
    /// The accent, for the one control that finishes what the others began.
    /// At most one of these belongs in a group, or none of them stands out.
    strong,
};

/// One control's identity and remembered state.
///
/// Identified by position rather than by a name or an index: a control is
/// where it is on screen, two controls cannot occupy the same place, and it
/// spares every caller inventing stable ids.
pub const Entry = struct {
    x: i16 = 0,
    y: i16 = 0,
    used: bool = false,
    /// The look last painted here, or null when nothing has been. A control
    /// that moved is a new slot at the new place, and the look it computes
    /// may well match the one a slot would otherwise start with: an idle
    /// button that moved would then decide it had nothing to do and leave
    /// the ground where it now sits unpainted.
    visual: ?Visual = null,
    /// Whatever the control needs to notice a change beyond its visual state:
    /// the filled width of a progress bar, for instance. Compared, not
    /// interpreted.
    detail: i32 = 0,
    /// Cleared at the start of each pass; anything not touched has gone away.
    seen: bool = false,
    /// Can take keyboard focus. A label cannot; a button can.
    focusable: bool = false,
    /// Where it stands in Tab order: a sidebar before the content beside it.
    region: Region = .main,
    /// The tint it was last painted in. One worn in other colours than last
    /// time paints again, whatever state it is in.
    tint: theme.Tint = .{},
};

/// Tab order goes by region first, then top to bottom and left to right.
pub const Region = enum(u1) { side, main };

const MAX_WIDGETS = 64;

/// Damage rectangles kept before the list collapses to its bounding box.
/// Sixteen matches what the compositor caps a frame at (design §10.3).
const MAX_DAMAGE = 16;

/// Where cut, copy and paste go.
///
/// A toolkit cannot know what a clipboard is: on this system it is a page the
/// window manager holds, and in a program with no manager it is this process
/// and nothing more. So the two operations are handed in, and the fallback
/// below is a buffer of our own, which makes cut and paste work inside one
/// window before anything else exists.
pub const Clipboard = struct {
    get: *const fn () []const u8 = ownGet,
    put: *const fn (text: []const u8) void = ownPut,

    /// What one window can hold on its own. The manager's is larger; this is
    /// what a program keeps when nobody is arbitrating.
    var own: [1024]u8 = @splat(0);
    var own_len: usize = 0;

    fn ownGet() []const u8 {
        return own[0..own_len];
    }

    fn ownPut(text: []const u8) void {
        own_len = @min(text.len, own.len);
        @memcpy(own[0..own_len], text[0..own_len]);
    }
};

pub const Context = struct {
    surface: Surface,

    /// Cut, copy and paste. Set by whatever connects this program to the
    /// system; on its own it is a buffer inside this process.
    clipboard: Clipboard = .{},

    /// Where the pointer is and what is held, as of this pass.
    pointer_x: i32 = 0,
    pointer_y: i32 = 0,
    buttons: Buttons = .{},
    /// Buttons as of the previous pass, so a press and a release can be told
    /// apart from a button merely being held.
    previous: Buttons = .{},

    /// The control the pointer went down on. A click belongs to it until the
    /// button comes back up, which is what lets someone press a button, drag
    /// away and release without activating it.
    pressed: ?usize = null,
    /// Which of a run of presses of the main button the last one was: two
    /// close together in time and place are a double click. Counted by
    /// `postPress`, from when the frame says each press happened.
    clicks: u8 = 0,
    last_press: Press = .{},
    /// Whether the other button's press has been acted on already. A press
    /// that opened something must not also be the press that answers it,
    /// and what a pass opens is drawn later in the same pass: the control
    /// that opens takes the press, and what runs after sees none. The
    /// keyboard's way to the same menus clears `pending_key` for exactly
    /// this reason.
    right_press_taken: bool = false,

    /// Keyboard state for this pass. A key is consumed by whichever control
    /// has focus, so a pass sees it at most once. `.none` is the ABI's own
    /// word for no key, which is what an unconsumed pass has.
    pending_key: KeyCode = .none,
    key_mods: Modifiers = .{},
    /// A key pressed while the context menu is open, which is the menu's. The
    /// keyboard is where the menu is then, as the pointer is: no control
    /// behind it sees the key, or what the key typed.
    menu_key: KeyCode = .none,
    /// A character typed while a dropdown is open, which searches its list.
    menu_text: u32 = 0,
    /// A key a control pressed on the person's behalf this pass, as a
    /// clicked key of a key bar does. Whatever runs the passes delivers it
    /// after the pass, through the same path as a key from the keyboard.
    queued: KeyPress = .none,

    /// Wheel notches this pass, negative for away from the user. Consumed by
    /// whichever control the pointer is over, since that is what a wheel means.
    pending_wheel: i8 = 0,

    /// A character this pass, separate from the key that produced it: a text
    /// control wants what the layout made, and everything else wants to know
    /// which key was pressed. Zero for a key that produces no character.
    pending_text: u32 = 0,

    /// The control with keyboard focus, as an index into `entries`. Kept
    /// across passes: focus is state, and losing it every frame would make Tab
    /// useless.
    focus: ?usize = null,
    /// Focus moved, so this pass repaints every control: the one losing it
    /// as well as the one taking it.
    focus_moved: bool = false,
    /// Focus moved since this pass began, so the next one repaints too:
    /// a move between passes (Tab) or late in a pass (a click) is after
    /// some controls were drawn.
    refocused: bool = false,
    /// The next control drawn should take the keyboard, if nothing has it.
    focus_wanted: bool = false,
    /// A Tab moved the keyboard on this pass. The same press arrives as a
    /// character too, and a key that moved the keyboard typed nothing.
    tabbed: bool = false,
    /// Whether the pointer is somewhere else than it was last pass. What
    /// follows the pointer follows it when it moves and leaves the keyboard
    /// alone when it rests, which is the difference between a highlight that
    /// tracks a hand and one that snaps back under a resting one.
    pointer_moved: bool = false,

    /// Everything must redraw this pass.
    damaged: bool = true,
    /// Damage asked for during a pass, which applies to the next one.
    ///
    /// Separate from `damaged` because a control that changes something
    /// asks for a repaint *after* the pass has already decided what to draw:
    /// folding the two together loses the request, and the caller sees a
    /// window whose controls updated and whose background did not.
    pending: bool = false,
    /// Another pass asked for, without everything being repainted: for a
    /// control whose change something drawn before it in this pass has yet
    /// to see. The pass runs at once and each control repaints only what
    /// differs, which is the difference between a listing whose cursor moved
    /// and a window that flashes whole.
    pending_pass: bool = false,

    /// What changed this pass, in screen coordinates. A compositor sends these
    /// rather than the whole surface: design/10-gui.md §10.3, and the
    /// difference between an idle interface costing nothing and costing a
    /// megabyte and a half a frame.
    damage_rects: [MAX_DAMAGE]Rect = @splat(.{}),
    damage_count: usize = 0,
    damage_overflowed: bool = false,

    entries: [MAX_WIDGETS]Entry = @splat(.{}),
    /// What this window's ground is painted with on a full redraw.
    ground: Ground = .surface,

    pub fn init(surface: Surface) Context {
        return .{ .surface = surface };
    }

    /// What a window's own ground is painted with when the whole of it has to
    /// be redrawn.
    ///
    /// Here rather than in every program, because every program had the same
    /// line and the way it fails is silent: a window that forgets it shows
    /// whatever the last thing to own those pixels drew, and one that paints
    /// it twice flickers. `.none` is for a program that paints every pixel
    /// itself, which a terminal does.
    pub const Ground = enum { surface, desktop, none };

    pub fn initOn(surface: Surface, ground: Ground) Context {
        return .{ .surface = surface, .ground = ground };
    }

    /// Start a pass. `x`, `y` and `buttons` are the pointer as it is now.
    pub fn begin(self: *Context, x: i32, y: i32, buttons: Buttons) void {
        if (self.pending) {
            self.damaged = true;
            self.pending = false;
        }
        self.pending_pass = false;

        self.previous = self.buttons;
        self.buttons = buttons;
        self.right_press_taken = false;
        self.pointer_moved = x != self.pointer_x or y != self.pointer_y;
        self.pointer_x = x;
        self.pointer_y = y;

        self.damage_count = 0;
        self.damage_overflowed = false;
        self.focus_moved = self.refocused;
        self.refocused = false;
        self.tabbed = false;

        for (&self.entries) |*e| e.seen = false;

        // The ground last of the bookkeeping and first of the drawing: after
        // the damage list is cleared, so the rectangle it registers survives
        // the pass, and before anything is drawn on top of it.
        if (self.damaged) {
            const t = theme.current();
            switch (self.ground) {
                .surface => self.surface.fill(self.bounds(), t.surface),
                .desktop => self.surface.fill(self.bounds(), t.desktop),
                .none => {},
            }
            // The fill is damage like any other. Without it a pass that
            // clears the window and draws less than was there leaves the
            // difference on screen: nothing else names those pixels.
            if (self.ground != .none) self.addDamage(self.bounds());
        }
    }

    /// The whole of what this context draws on.
    pub fn bounds(self: *const Context) Rect {
        return .{ .x = 0, .y = 0, .w = self.surface.width, .h = self.surface.height };
    }

    /// Offer a key to this pass. Tab and Shift+Tab move focus; anything else
    /// is left for the focused control to act on, or while the context menu
    /// is open, for the menu.
    pub fn postKey(self: *Context, code: KeyCode, mods: Modifiers) void {
        if (context_menu.isOpen() or dropdown.isOpen()) {
            self.menu_key = code;
            self.key_mods = mods;
            return;
        }
        if (code == .tab) {
            self.moveFocus(if (mods.shift) .backward else .forward);
            self.tabbed = true;
            return;
        }
        self.pending_key = code;
        self.key_mods = mods;
    }

    /// Offer wheel movement to this pass.
    pub fn postScroll(self: *Context, dy: i8) void {
        self.pending_wheel +|= dy;
    }

    /// Offer a typed character to this pass. While a dropdown is open it
    /// searches the list; while the context menu is open it goes nowhere.
    pub fn postText(self: *Context, codepoint: u32) void {
        if (dropdown.isOpen()) {
            self.menu_text = codepoint;
            return;
        }
        if (context_menu.isOpen()) return;
        if (self.tabbed and codepoint == '\t') {
            self.tabbed = false;
            return;
        }
        self.pending_text = codepoint;
    }

    /// The main button went down at `x`, `y`, at `at_us` on the system's
    /// clock. A press soon after the last that lands beside it is the next
    /// of a run, which is how a control tells a double click from two clicks.
    pub fn postPress(self: *Context, x: i32, y: i32, at_us: u64) void {
        const near = @abs(x - self.last_press.x) <= CLICK_SLOP and @abs(y - self.last_press.y) <= CLICK_SLOP;
        const soon = self.clicks > 0 and at_us -| self.last_press.at_us <= DOUBLE_US;
        self.clicks = if (near and soon) self.clicks +| 1 else 1;
        self.last_press = .{ .x = x, .y = y, .at_us = at_us };
    }

    /// Say which modifiers the keyboard holds now, as a key going up says as
    /// well as one going down. What a click reads: a Shift let go of is a
    /// click that puts the cursor down rather than one that extends.
    pub fn postModifiers(self: *Context, mods: Modifiers) void {
        self.key_mods = mods;
    }

    /// What changed this pass.
    pub fn damageList(self: *const Context) []const Rect {
        return self.damage_rects[0..self.damage_count];
    }

    const Direction = enum { forward, backward };

    fn moveFocus(self: *Context, direction: Direction) void {
        var order: [MAX_WIDGETS]usize = undefined;
        var n: usize = 0;
        for (&self.entries, 0..) |*e, i| {
            if (e.used and e.focusable) {
                order[n] = i;
                n += 1;
            }
        }
        if (n == 0) return;

        // Tab order follows position, top to bottom then left to right, which
        // is the order the interface reads in. Insertion order would follow
        // whatever the drawing code happened to do first.
        var i: usize = 1;
        while (i < n) : (i += 1) {
            var j = i;
            while (j > 0 and self.before(order[j], order[j - 1])) : (j -= 1) {
                const swap = order[j];
                order[j] = order[j - 1];
                order[j - 1] = swap;
            }
        }

        // From nothing, or from a control that no longer takes focus: the
        // first in the direction of travel.
        var at: usize = switch (direction) {
            .forward => 0,
            .backward => n - 1,
        };
        if (self.focus) |current| {
            for (order[0..n], 0..) |index, k| {
                if (index != current) continue;
                at = switch (direction) {
                    .forward => (k + 1) % n,
                    .backward => (k + n - 1) % n,
                };
            }
        }

        self.focus = order[at];
        self.refocus();
    }

    fn before(self: *const Context, a: usize, b: usize) bool {
        const ea = self.entries[a];
        const eb = self.entries[b];
        if (ea.region != eb.region) return @backingInt(ea.region) < @backingInt(eb.region);
        if (ea.y != eb.y) return ea.y < eb.y;
        return ea.x < eb.x;
    }

    /// Finish a pass, releasing state for controls that were not drawn.
    pub fn end(self: *Context) void {
        // A dropdown's open list is the last thing drawn, over everything
        // the pass drew, and takes the pointer and the keys before the
        // slots are settled.
        dropdown.finish(self);
        for (&self.entries, 0..) |*e, i| {
            if (!e.used or e.seen) continue;
            e.* = .{};
            // The context menu goes with the control that opened it, rather
            // than staying open where nothing draws it with the keyboard
            // still its.
            if (context_menu.openedBy(i)) context_menu.close();
            if (dropdown.openedBy(i)) dropdown.close();
        }

        // A window with nothing focused gives the keyboard to whatever comes
        // first in its reading order. Otherwise a program whose only control
        // is a document opens with the cursor in it and every keystroke
        // going nowhere, and the way out is to click on the thing that was
        // obviously already waiting to be typed into.
        if (self.focus == null) self.moveFocus(.forward);
        self.focus_wanted = false;

        self.damaged = false;
        self.pending_key = .none;
        self.pending_wheel = 0;
        self.pending_text = 0;

        if (!self.buttons.left) self.pressed = null;
    }

    /// Repaint everything on the next pass.
    ///
    /// Takes effect at the next `begin`, so a control asking for it mid-pass
    /// gets a whole clean pass rather than half of one.
    pub fn damage(self: *Context) void {
        self.pending = true;
    }

    /// Press a key on the person's behalf, once this pass has ended.
    pub fn press(self: *Context, key: KeyPress) void {
        self.queued = key;
    }

    /// The key pressed on the person's behalf this pass, if any, and none
    /// after.
    pub fn takePress(self: *Context) KeyPress {
        const key = self.queued;
        self.queued = .none;
        return key;
    }

    /// Ask for another pass, without asking for everything to be repainted.
    pub fn again(self: *Context) void {
        self.pending_pass = true;
    }

    /// Whether the pass that just ended asked for another, of either kind.
    fn refocus(self: *Context) void {
        self.focus_moved = true;
        self.refocused = true;
        // Mid-pass, the controls already drawn repaint on another pass now.
        self.pending_pass = true;
    }

    pub fn wantsPass(self: *const Context) bool {
        return self.pending or self.pending_pass;
    }

    /// Repaint everything in *this* pass. For a caller that knows before it
    /// starts, such as one that has just been resized.
    pub fn damageNow(self: *Context) void {
        self.damaged = true;
    }

    pub fn pressedThisPass(self: *const Context) bool {
        return self.buttons.left and !self.previous.left;
    }

    pub fn releasedThisPass(self: *const Context) bool {
        return !self.buttons.left and self.previous.left;
    }

    /// The other button, which opens things rather than choosing them.
    pub fn rightPressedThisPass(self: *const Context) bool {
        return self.buttons.right and !self.previous.right and !self.right_press_taken;
    }

    /// The same, taken: the caller has acted on the press, and nothing
    /// later in this pass sees one.
    pub fn takeRightPress(self: *Context) bool {
        if (!self.rightPressedThisPass()) return false;
        self.right_press_taken = true;
        return true;
    }

    // -----------------------------------------------------------------------
    // For control authors
    //
    // Controls large enough to live in their own file reach the pass machinery
    // through these. Nothing outside the toolkit should call them.
    // -----------------------------------------------------------------------

    /// Record that `area` needs sending to the screen.
    ///
    /// Overlapping rectangles are merged when they touch, and the whole list
    /// collapses to one bounding rectangle once it overflows: past a certain
    /// number of small rectangles the bookkeeping costs more than the pixels.
    pub fn addDamage(self: *Context, area: Rect) void {
        if (area.isEmpty()) return;

        for (self.damage_rects[0..self.damage_count]) |*existing| {
            if (!existing.intersect(area).isEmpty()) {
                existing.* = existing.unite(area);
                return;
            }
        }

        if (self.damage_count == MAX_DAMAGE) {
            self.damage_overflowed = true;
            var all = self.damage_rects[0];
            for (self.damage_rects[1..]) |r| all = all.unite(r);
            self.damage_rects[0] = all.unite(area);
            self.damage_count = 1;
            return;
        }

        self.damage_rects[self.damage_count] = area;
        self.damage_count += 1;
    }

    /// Give the keyboard to the next control drawn, when nothing has it yet.
    ///
    /// For a window with one obvious place to type: the line in a chat
    /// client, the box in a search. Without it the keyboard goes to whatever
    /// is drawn first, which is usually a list nobody wants to type into.
    pub fn focusNext(self: *Context) void {
        self.focus_wanted = true;
    }

    /// Take the pending key if this control has focus.
    /// Take the wheel movement for this pass, if it has not been taken.
    pub fn takeWheel(self: *Context) i8 {
        const value = self.pending_wheel;
        self.pending_wheel = 0;
        return value;
    }

    /// Take the character for this pass, if `entry` has focus.
    pub fn takeTextFor(self: *Context, entry: *const Entry) ?u32 {
        if (self.focus != self.indexOf(entry) or self.pending_text == 0) return null;
        const cp = self.pending_text;
        self.pending_text = 0;
        return cp;
    }

    fn takeKey(self: *Context, index: usize) ?KeyCode {
        if (self.focus != index or self.pending_key == .none) return null;
        const code = self.pending_key;
        self.pending_key = .none;
        return code;
    }

    pub fn slotFor(self: *Context, area: Rect) ?*Entry {
        const x: i16 = @intCast(@max(@min(area.x, 32767), -32768));
        const y: i16 = @intCast(@max(@min(area.y, 32767), -32768));

        var free: ?*Entry = null;
        for (&self.entries) |*e| {
            if (e.used and e.x == x and e.y == y) return e;
            if (!e.used and free == null) free = e;
        }

        const slot = free orelse return null;
        slot.* = .{ .x = x, .y = y, .used = true };
        return slot;
    }

    pub fn indexOf(self: *const Context, entry: *const Entry) usize {
        return (@intFromPtr(entry) - @intFromPtr(&self.entries)) / @sizeOf(Entry);
    }

    pub fn takeKeyFor(self: *Context, entry: *const Entry) ?KeyCode {
        return self.takeKey(self.indexOf(entry));
    }

    /// What a pass did to a control.
    ///
    /// The pointer and keyboard handling every activatable control shares
    /// lives in one place: a control that gets any part of it subtly wrong is
    /// a control that behaves unlike the rest of the toolkit for no reason a
    /// person could guess.
    pub const Interaction = struct {
        index: usize,
        over: bool,
        /// Held down on itself, so it should look pressed.
        holding: bool,
        focused: bool,
        /// Released on itself.
        ///
        /// The keyboard's equivalent is `activatedByKey`, kept separate
        /// because taking the key here would take it from a control that
        /// wanted to read it: a text area needs Enter to mean a new line.
        clicked: bool,
        /// Which of a run of presses the press this pass is, where it landed
        /// on this control: two for a double click, and none on a pass
        /// without a press.
        clicks: u8,
    };

    /// Make the control at `area` paint on this pass whatever it looked like
    /// on the last: what a pane asks of the controls in it when it has
    /// painted its own ground over where they were.
    pub fn repaintAt(self: *Context, area: Rect) void {
        const entry = self.slotFor(area) orelse return;
        entry.visual = null;
    }

    /// Whether the control at `area` has the keyboard.
    pub fn focusedAt(self: *Context, area: Rect) bool {
        const entry = self.slotFor(area) orelse return false;
        return self.focus == self.indexOf(entry);
    }

    /// Give the keyboard to whatever control occupies `area`.
    ///
    /// For a window that opens with something already active: a file manager
    /// whose listing does not answer the arrow keys until it has been clicked
    /// is a file manager that looks broken for the first second of its life.
    /// Takes effect on the pass that draws the control there.
    pub fn focusAt(self: *Context, area: Rect) void {
        const entry = self.slotFor(area) orelse return;
        const index = self.indexOf(entry);
        if (self.focus == index) return;
        self.focus = index;
        self.refocus();
    }

    pub fn interact(self: *Context, entry: *Entry, area: Rect) Interaction {
        entry.seen = true;
        entry.focusable = true;
        if (recoloured(entry)) entry.visual = null;

        const index = self.indexOf(entry);

        // A window that named where the keyboard belongs gives it to that
        // control the first time it is drawn.
        if (self.focus_wanted and self.focus == null) {
            self.focus_wanted = false;
            self.focus = index;
            self.refocus();
        }
        // Under the pointer only where it can be seen: a control a pane has
        // scrolled half out of view does not answer for the half the pane
        // hides, which is over whatever is drawn there instead.
        const over = area.contains(self.pointer_x, self.pointer_y) and
            self.surface.clip.contains(self.pointer_x, self.pointer_y);

        if (over and self.pressedThisPass()) {
            self.pressed = index;
            // Clicking also focuses, so the keyboard picks up where the
            // pointer left off rather than somewhere else entirely.
            if (self.focus != index) {
                self.focus = index;
                self.refocus();
            }
        }

        return .{
            .index = index,
            .over = over,
            .holding = self.pressed == index and self.buttons.left,
            .focused = self.focus == index,
            .clicked = over and self.pressed == index and self.releasedThisPass(),
            .clicks = if (over and self.pressedThisPass()) self.clicks else 0,
        };
    }

    /// Whether the focused control was activated from the keyboard, which is
    /// the whole point of focus existing.
    ///
    /// Takes the key only when it is one of the two that mean "press this", so
    /// a control that reads the rest itself still gets them.
    pub fn activatedByKey(self: *Context, entry: *const Entry) bool {
        if (self.focus != self.indexOf(entry)) return false;
        if (self.pending_key != .enter and self.pending_key != .space) return false;

        self.pending_key = .none;
        return true;
    }

    /// Whether a control has to be drawn this pass.
    ///
    /// One that looks the way it did last pass is left alone, which is what
    /// keeps the damage list short enough to be worth sending.
    pub fn needsPaint(self: *const Context, entry: *const Entry, visual: Visual) bool {
        return visual != entry.visual or self.damaged or self.focus_moved;
    }

    /// Whether `entry` was last painted in another tint than the one worn
    /// now, noting that it is about to be painted in this one. Asked by
    /// `interact` for every control that answers; a control that is only a
    /// picture of something asks it beside whether that something changed.
    pub fn recoloured(entry: *Entry) bool {
        const worn = theme.wearing();
        if (std.meta.eql(entry.tint, worn)) return false;
        entry.tint = worn;
        return true;
    }

    fn hotOr(over: bool, comptime on: Visual, comptime off: Visual) Visual {
        return if (over) on else off;
    }

    // -----------------------------------------------------------------------
    // Controls
    // -----------------------------------------------------------------------

    /// A push button. Returns true on the pass where it is released, having
    /// been pressed on itself.
    pub fn button(self: *Context, area: Rect, text: []const u8) bool {
        return self.buttonAs(area, text, .plain);
    }

    /// A picture to press, flat on the strip it sits in until the pointer
    /// comes to it: the back and forward keys of a browser, the tools along
    /// a strip. A row of framed buttons reads as a row of separate
    /// decisions, and a strip of tools is one thing.
    ///
    /// True on the pass where it is released, having been pressed on
    /// itself. One that is not `enabled` is drawn in the dim ink a menu
    /// gives an item that cannot be chosen, and neither answers nor takes
    /// the keyboard.
    pub fn tool(self: *Context, area: Rect, which: icons.Icon, enabled: bool) bool {
        const entry = self.slotFor(area) orelse return false;
        const it: Interaction = if (enabled) self.interact(entry, area) else inert: {
            entry.seen = true;
            entry.focusable = false;
            if (recoloured(entry)) entry.visual = null;
            break :inert .{
                .index = self.indexOf(entry),
                .over = false,
                .holding = false,
                .focused = false,
                .clicked = false,
                .clicks = 0,
            };
        };
        const activated = enabled and (it.clicked or self.activatedByKey(entry));

        const visual: Visual = if (it.holding) .active else hotOr(it.over, .hot, .idle);
        // The picture and whether it answers are how it looks as much as the
        // pointer is, so a key going dim or a reload turning into a stop is
        // a repaint like any other.
        const look: i32 = @as(i32, @backingInt(which)) * 2 + @intFromBool(enabled);
        if (self.needsPaint(entry, visual) or entry.detail != look) {
            entry.visual = visual;
            entry.detail = look;
            paintTool(self.surface, area, which, visual, it.focused, enabled);
            self.addDamage(area);
        }
        return activated;
    }

    /// The same, saying which of a strip is in use: a rail of drawing tools
    /// where one is chosen, rather than a row of separate keys.
    pub fn toolChosen(self: *Context, area: Rect, which: icons.Icon, chosen: bool) bool {
        const entry = self.slotFor(area) orelse return false;
        const it = self.interact(entry, area);
        const activated = it.clicked or self.activatedByKey(entry);

        const visual: Visual = if (it.holding)
            .active
        else if (chosen)
            hotOr(it.over, .checked_hot, .checked)
        else
            hotOr(it.over, .hot, .idle);

        const look: i32 = @as(i32, @backingInt(which)) * 2 + @intFromBool(chosen);
        if (self.needsPaint(entry, visual) or entry.detail != look) {
            entry.visual = visual;
            entry.detail = look;
            paintTool(self.surface, area, which, visual, it.focused, true);
            self.addDamage(area);
        }
        return activated;
    }

    /// A button whose ground says what kind of thing it is.
    ///
    /// A keypad is the case that needs it: the digits are the ordinary
    /// surface, what is done to them stands one step back, and the single
    /// key that finishes a sum takes the accent. Three grounds tell them
    /// apart before a word is read.
    pub fn buttonAs(self: *Context, area: Rect, text: []const u8, weight: Emphasis) bool {
        const entry = self.slotFor(area) orelse return false;
        const it = self.interact(entry, area);

        const activated = it.clicked or self.activatedByKey(entry);

        const visual: Visual = if (it.holding) .active else hotOr(it.over, .hot, .idle);
        // A label is part of the drawing, so a button repaints when its text
        // changes and not only when the pointer state does.
        const look = textMark(text);
        if (self.needsPaint(entry, visual) or entry.detail != look) {
            entry.visual = visual;
            entry.detail = look;
            paintButtonAs(self.surface, area, text, visual, it.focused, weight, .only);
            self.addDamage(area);
        }

        return activated;
    }

    /// One option out of a set where exactly one is chosen, drawn as a button
    /// that stays down. At this size that reads better than a radio dot and
    /// costs no extra width.
    ///
    /// Returns true on the pass where it is picked. The caller owns the
    /// selection, so a group is a loop over the options with `selected` taken
    /// from whatever the caller already stores.
    /// A row of toggles, one per tag of an enum, returning what is chosen
    /// after this pass.
    ///
    /// The type is the list. An enum already says what its choices are, so a
    /// caller naming them beside it would be naming them twice, and a choice
    /// added to the type turns up here without anyone being told.
    ///
    /// Each toggle is as wide as its own name needs: one fixed width either
    /// truncates the longest name or wastes the room the shortest does not use.
    pub fn choice(self: *Context, area: Rect, chosen: anytype) @TypeOf(chosen) {
        return self.choiceOf(area, chosen, &.{});
    }

    /// The same, with the words a person reads rather than the names the
    /// code uses. `labels` is indexed by the enum's own numbering; an empty
    /// list, or one too short, falls back to the tag.
    ///
    /// Two spellings of one list would drift, so the labels come from wherever
    /// the values are declared rather than being written out again here.
    pub fn choiceOf(self: *Context, area: Rect, chosen: anytype, labels: []const []const u8) @TypeOf(chosen) {
        const T = @TypeOf(chosen);
        const names = @typeInfo(T).@"enum".field_names;
        const values = @typeInfo(T).@"enum".field_values;

        var picked = chosen;
        var x = area.x;

        inline for (names, values, 0..) |name, raw, i| {
            const text = if (i < labels.len) labels[i] else name;
            const width = segmentWidth(text);
            const value: T = @fromBackingInt(@intCast(raw));
            const seat = Seat.of(i, names.len);
            if (self.segment(.{ .x = x, .y = area.y, .w = width, .h = area.h }, text, chosen == value, seat)) {
                picked = value;
            }
            x = seat.nextX(x, width);
        }
        return picked;
    }

    /// The same, over words a program has of its own rather than over the
    /// tags of a type: what a menu row carries, where the values a setting
    /// may be are drawn from a table somewhere else.
    ///
    /// Returns which of them was chosen, if one was.
    ///
    /// Each is drawn again on every pass, rather than only when what it shows
    /// has changed, because what these stand on is a row the menu paints
    /// under them on every pass: a toggle that kept its looks is a toggle
    /// painted over. A row of them is two or three small buttons, so drawing
    /// them again costs less than the bookkeeping to know better.
    pub fn toggles(self: *Context, area: Rect, labels: []const []const u8, at: usize) ?usize {
        var picked: ?usize = null;
        var x = area.x;

        for (labels, 0..) |text, i| {
            const width = segmentWidth(text);
            const seat = Seat.of(i, labels.len);
            const where = Rect{ .x = x, .y = area.y, .w = width, .h = area.h };
            self.repaintAt(where);
            if (self.segment(where, text, i == at, seat)) picked = i;
            x = seat.nextX(x, width);
        }
        return picked;
    }

    /// The same, offering only some of the values.
    ///
    /// A closed set does not mean every one of it belongs in every row: the
    /// intervals a screen may dim after and the ones it may switch off after
    /// are the same set, and neither row wants all of it. What is not offered
    /// stays a legal value in the file, which is what keeps the set closed.
    pub fn choiceAmong(
        self: *Context,
        area: Rect,
        chosen: anytype,
        values: []const @TypeOf(chosen),
        labels: []const []const u8,
    ) @TypeOf(chosen) {
        var picked = chosen;
        var x = area.x;

        for (values, 0..) |value, i| {
            const text = if (i < labels.len) labels[i] else @tagName(value);
            const width = segmentWidth(text);
            const seat = Seat.of(i, values.len);
            if (self.segment(.{ .x = x, .y = area.y, .w = width, .h = area.h }, text, chosen == value, seat)) {
                picked = value;
            }
            x = seat.nextX(x, width);
        }
        return picked;
    }

    /// How a slider is drawn, beyond where it is.
    pub const SliderStyle = struct {
        /// What the filled part takes. The accent unless a caller has a
        /// reason to differ: three channels of a colour read apart when each
        /// is drawn in its own, and read as one control when they are not.
        fill: ?theme.Color = null,
        /// Values worth stopping at, marked on the track. For a range whose
        /// middle means nothing: a picture of where the answers are beats a
        /// number somebody has to land on by feel.
        notches: []const i32 = &.{},
        /// What the control sits on. The knob stands taller than the track
        /// it runs along, so the ground it leaves behind has to be put back
        /// as it moves; a caller drawing on anything but the ordinary
        /// surface says so here.
        background: ?theme.Color = null,
        /// When the value the caller is handed actually moves.
        commit: Commit = .live,
    };

    /// A slider's value follows the pointer while it is held, which for a
    /// value the caller can set as fast as it changes is what a person
    /// expects. A value that costs something to set is another matter: a
    /// drag is dozens of motions, and a setting that takes a conversation
    /// with the firmware turns those into a queue the hand outruns. Such a
    /// control moves the knob under the pointer and hands over the value
    /// where the gesture rests: when it is pressed, and when it is let go.
    pub const Commit = enum { live, on_rest };

    /// A value along a range: dragged with the pointer, nudged with the
    /// arrows when focused.
    ///
    /// The geometry is `eui.slider`'s, so where the knob is drawn and what a
    /// press at a point asks for are the same arithmetic and the knob never
    /// jumps when it is grabbed.
    ///
    /// Returns what the value is after this pass, so a caller stores what it
    /// gets back the way it does with `choice`.
    pub fn slider(self: *Context, area: Rect, range: bar.Range, value: i32, style: SliderStyle) i32 {
        const entry = self.slotFor(area) orelse return range.clamp(value);
        const it = self.interact(entry, area);

        var next = range.clamp(value);
        // Held anywhere along it, the knob comes to the pointer: on a screen
        // this size, hunting for a nine pixel grip is worse than moving it.
        if (it.holding) next = bar.valueAt(area, range, self.pointer_x);

        // What the caller is handed, which is the knob's own position only
        // where this control's value is cheap to set.
        var handed = next;
        if (style.commit == .on_rest and it.holding and
            !self.pressedThisPass() and !self.releasedThisPass())
        {
            handed = range.clamp(value);
        }

        if (it.focused) {
            switch (self.pending_key) {
                .left => {
                    next = range.clamp(next - bar.step(range));
                    self.pending_key = .none;
                },
                .right => {
                    next = range.clamp(next + bar.step(range));
                    self.pending_key = .none;
                },
                else => {},
            }
        }

        const visual: Visual = if (it.holding) .active else hotOr(it.over, .hot, .idle);
        // The value is what the picture is of, so a change to it repaints
        // even when nothing about the pointer moved.
        if (self.needsPaint(entry, visual) or entry.detail != next) {
            entry.visual = visual;
            entry.detail = next;
            paintSlider(self.surface, area, range, next, visual, it.focused, style);
            self.addDamage(area);
        }

        return handed;
    }

    pub fn toggle(self: *Context, area: Rect, text: []const u8, selected: bool) bool {
        return self.segment(area, text, selected, .only);
    }

    /// The same, as one of a joined row. `seat` says which corners are its
    /// own and which it shares with a neighbour.
    pub fn segment(self: *Context, area: Rect, text: []const u8, selected: bool, seat: Seat) bool {
        const entry = self.slotFor(area) orelse return false;
        const it = self.interact(entry, area);

        const activated = it.clicked or self.activatedByKey(entry);

        const visual: Visual = if (selected)
            hotOr(it.over, .checked_hot, .checked)
        else if (it.holding)
            .active
        else
            hotOr(it.over, .hot, .idle);

        if (self.needsPaint(entry, visual)) {
            entry.visual = visual;
            paintButtonAs(self.surface, area, text, visual, it.focused, .plain, seat);
            self.addDamage(area);
        }

        return activated;
    }

    /// A switch: on or off, for a row that has no width to spare for a
    /// labelled toggle. `on` is the caller's state; the returned value is
    /// what it should be after this pass.
    ///
    /// What it is for is said by the row it sits at the end of, so it
    /// carries no text of its own. Where there is room for a word, the
    /// labelled `toggle` says more.
    pub fn onOff(self: *Context, area: Rect, on: bool) bool {
        const entry = self.slotFor(area) orelse return on;
        const it = self.interact(entry, area);

        const value = if (it.clicked or self.activatedByKey(entry)) !on else on;
        const visual: Visual = if (value)
            hotOr(it.over, .checked_hot, .checked)
        else if (it.holding)
            .active
        else
            hotOr(it.over, .hot, .idle);

        if (self.needsPaint(entry, visual)) {
            entry.visual = visual;
            paintSwitch(self.surface, area, value, visual, it.focused);
            self.addDamage(area);
        }

        return value;
    }

    /// A checkbox. `checked` is the caller's state; the returned value is what
    /// it should be after this pass.
    pub fn checkbox(self: *Context, area: Rect, text: []const u8, checked: bool) bool {
        const entry = self.slotFor(area) orelse return checked;
        const it = self.interact(entry, area);

        const value = if (it.clicked or self.activatedByKey(entry)) !checked else checked;
        const visual: Visual = if (value)
            hotOr(it.over, .checked_hot, .checked)
        else
            hotOr(it.over, .hot, .idle);

        if (self.needsPaint(entry, visual)) {
            entry.visual = visual;
            paintCheckbox(self.surface, area, text, value, it.over, it.focused);
            self.addDamage(area);
        }

        return value;
    }

    /// A vertical scrollbar. Returns where the view should scroll to.
    pub fn scrollbar(
        self: *Context,
        area: Rect,
        state: *scroll_mod.State,
        at: usize,
        total: usize,
        visible: usize,
    ) usize {
        return scroll_mod.vertical(self, area, state, at, total, visible);
    }

    /// A scrolling table of rows. Returns the row activated this pass, or null.
    pub fn table(
        self: *Context,
        area: Rect,
        state: *tbl.State,
        columns: []const tbl.Column,
        rows: []const tbl.Row,
    ) ?usize {
        return tbl.run(self, area, state, columns, rows);
    }

    /// A look you can choose, drawn as a small picture of what it does: the
    /// ground it paints the desktop with, the strip its bar takes, and a mark
    /// in its highlight.
    ///
    /// A theme named in words makes somebody try each one to find out what it
    /// is; a tile shows them.
    pub const Sample = struct {
        label: []const u8,
        ground: draw.Color,
        strip: draw.Color,
        /// A window on the desktop, or nothing where the tile is about the
        /// strip rather than about what is under it.
        mark: ?draw.Color = null,
        /// Which edge the strip runs along. What makes the same tile serve
        /// for "this is the theme" and for "this is where the bar goes":
        /// drawn rather than named, because the answer is a picture.
        strip_at: Edge = .top,
    };

    pub const Edge = enum { top, bottom };

    /// The design's tile, at a hundred per cent.
    pub const SAMPLE_WIDTH: i32 = 52;
    pub const SAMPLE_HEIGHT: i32 = 34;

    pub fn sampleHeight() i32 {
        return theme.enlarged(SAMPLE_HEIGHT) + theme.current().padding + Surface.textHeight();
    }

    /// How wide a row of `count` tiles is, for a caller placing something
    /// beside it.
    pub fn samplesWidth(self: *const Context, count: usize) i32 {
        _ = self;
        const t = theme.current();
        const step = theme.enlarged(SAMPLE_WIDTH) + t.padding;
        return @as(i32, @intCast(count)) * step - t.padding;
    }

    /// A row of them. Returns which is chosen, which is `chosen` unless one
    /// was pressed this pass.
    pub fn samples(self: *Context, area: Rect, items: []const Sample, chosen: usize) usize {
        const t = theme.current();
        const tile_w = theme.enlarged(SAMPLE_WIDTH);
        const step = tile_w + t.padding;

        var picked = chosen;
        for (items, 0..) |item, index| {
            const at = Rect{
                .x = area.x + @as(i32, @intCast(index)) * step,
                .y = area.y,
                .w = tile_w,
                .h = sampleHeight(),
            };
            if (at.right() > area.right()) break;

            const entry = self.slotFor(at) orelse continue;
            const it = self.interact(entry, at);
            if (it.clicked or self.activatedByKey(entry)) picked = index;

            const visual: Visual = if (index == chosen)
                hotOr(it.over, .checked_hot, .checked)
            else
                hotOr(it.over, .hot, .idle);

            if (self.needsPaint(entry, visual)) {
                entry.visual = visual;
                paintSample(self.surface, at, item, index == chosen, it.focused);
                self.addDamage(at);
            }
        }
        return picked;
    }

    /// A row of colours to choose from. Returns which one is chosen, which is
    /// `chosen` unless one was pressed this pass.
    ///
    /// Colours rather than names: a person picking a highlight is picking
    /// what it looks like, and a list of words makes them try each one to
    /// find out.
    pub fn swatches(self: *Context, area: Rect, colours: []const draw.Color, chosen: usize) usize {
        const t = theme.current();
        const size = area.h;
        const step = size + t.padding;

        var picked = chosen;
        for (colours, 0..) |colour, index| {
            const at = Rect{
                .x = area.x + @as(i32, @intCast(index)) * step,
                .y = area.y,
                .w = size,
                .h = size,
            };
            if (at.right() > area.right()) break;

            const entry = self.slotFor(at) orelse continue;
            const it = self.interact(entry, at);
            if (it.clicked or self.activatedByKey(entry)) picked = index;

            const visual: Visual = if (index == chosen)
                hotOr(it.over, .checked_hot, .checked)
            else
                hotOr(it.over, .hot, .idle);

            if (self.needsPaint(entry, visual)) {
                entry.visual = visual;
                paintSwatch(self.surface, at, colour, index == chosen, it.over, it.focused);
                self.addDamage(at);
            }
        }
        return picked;
    }

    /// Static text. Repainted only when something has damaged it, since a
    /// label has no state of its own to change.
    /// The column of sections down the side of a window. Returns which one
    /// is chosen, which is `chosen` unless a row was clicked this pass.
    ///
    /// The whole column is drawn here rather than row by row by the caller,
    /// because the ground behind the rows, the hairline down its edge and
    /// the strip at its foot are one thing: a caller that had to remember to
    /// draw the hairline is a caller that will one day forget.
    pub fn rail(self: *Context, area: Rect, items: []const rails.Item, chosen: usize, caption: []const u8) usize {
        const t = theme.current();

        if (self.damaged) {
            self.surface.fill(area, t.surface_pressed);
            self.surface.fill(.{ .x = area.right(), .y = area.y, .w = 1, .h = area.h }, t.line);
            self.paintRailFooter(area, caption);
        }

        // One Tab stop, on the chosen row; Up and Down move the choice.
        var picked = chosen;
        const indented = rails.marked(items);
        for (items, 0..) |item, index| {
            const at = rails.rowRect(area, index);
            const entry = self.slotFor(at) orelse continue;
            const it = self.interact(entry, at);
            entry.region = .side;
            entry.focusable = index == chosen;

            if ((it.clicked or self.activatedByKey(entry)) and index != chosen) picked = index;
            if (it.focused and index == chosen) {
                if (self.takeKeyFor(entry)) |key| switch (key) {
                    .up => picked = chosen -| 1,
                    .down => picked = @min(chosen + 1, items.len - 1),
                    else => self.pending_key = key,
                };
            }

            const visual: Visual = if (index == chosen)
                hotOr(it.over, .checked_hot, .checked)
            else
                hotOr(it.over, .hot, .idle);

            // What a row draws is not only its state: the place it stands
            // for can change under it while it stays the row it was, and a
            // row that only repainted on state would keep the old name.
            const signature = rowFingerprint(item);
            if (self.needsPaint(entry, visual) or entry.detail != signature) {
                entry.visual = visual;
                entry.detail = signature;
                paintRow(self.surface, at, item, visual, .{
                    .indented = indented,
                    .divider = index + 1 < items.len,
                    .ground = t.surface_pressed,
                    .focused = it.focused,
                });
                self.addDamage(at);
            }
        }
        if (picked != chosen) self.focusAt(rails.rowRect(area, picked));
        return picked;
    }

    /// The strip along the bottom of a window. Returns which action was
    /// pressed, if any.
    ///
    /// `primary` is the one that does the thing the window is for, drawn
    /// filled so it is findable without reading: on a strip of two buttons,
    /// which one is Save should not be a sentence you have to parse.
    pub fn footer(
        self: *Context,
        area: Rect,
        message: []const u8,
        labels: []const []const u8,
        primary: usize,
    ) ?usize {
        const t = theme.current();
        const bar_rect = foot.strip(area);

        if (self.damaged) {
            self.surface.fill(bar_rect, t.bar);
            self.surface.fill(.{ .x = bar_rect.x, .y = bar_rect.y, .w = bar_rect.w, .h = 1 }, t.line);
        }

        var cells: [8]Rect = undefined;
        const buttons = foot.place(bar_rect, labels, &cells);

        self.footerMessage(foot.messageRect(bar_rect, buttons), message);

        var pressed: ?usize = null;
        for (buttons, 0..) |at, index| {
            const entry = self.slotFor(at) orelse continue;
            const it = self.interact(entry, at);
            if (it.clicked or self.activatedByKey(entry)) pressed = index;

            const visual: Visual = if (index == primary)
                hotOr(it.over, .checked_hot, .checked)
            else if (it.holding)
                .active
            else
                hotOr(it.over, .hot, .idle);

            if (self.needsPaint(entry, visual)) {
                entry.visual = visual;
                paintButton(self.surface, at, labels[index], visual, it.focused);
                self.addDamage(at);
            }
        }
        return pressed;
    }

    /// What the window has to say, on the bar's own ground rather than the
    /// window's: the strip is part of the chrome, not part of the pane.
    fn footerMessage(self: *Context, area: Rect, text: []const u8) void {
        const entry = self.slotFor(area) orelse return;
        entry.seen = true;

        const signature = fingerprint(text);
        if (self.damaged or entry.detail != signature) {
            entry.detail = signature;
            const t = theme.current();
            self.surface.fill(area, t.bar);
            self.surface.clipped(area).text(area.x, area.y, text, t.bar_text);
            self.addDamage(area);
        }
    }

    /// One row of a list: a picture, a name, and whether it is the one in
    /// use. The rail is a column of these with chrome around it; a settings
    /// pane wants the row on its own.
    pub fn row(self: *Context, area: Rect, item: rails.Item, selected: bool) bool {
        const entry = self.slotFor(area) orelse return false;
        const it = self.interact(entry, area);
        const chosen = it.clicked or self.activatedByKey(entry);

        const visual: Visual = if (selected)
            hotOr(it.over, .checked_hot, .checked)
        else
            hotOr(it.over, .hot, .idle);

        const signature = rowFingerprint(item);
        if (self.needsPaint(entry, visual) or entry.detail != signature) {
            entry.visual = visual;
            entry.detail = signature;
            paintRow(self.surface, area, item, visual, .{
                .indented = item.icon != null,
                .ground = theme.current().surface,
            });
            self.addDamage(area);
        }
        return chosen;
    }

    fn paintRailFooter(self: *Context, area: Rect, text: []const u8) void {
        if (text.len == 0) return;
        const t = theme.current();
        const strip = rails.footer(area);
        self.surface.fill(.{ .x = strip.x, .y = strip.y, .w = strip.w, .h = 1 }, t.line);
        self.surface.clipped(strip).text(
            strip.x + t.menu_padding,
            strip.y + t.padding + 1,
            text,
            t.text_dim,
        );
    }

    /// A dim label and the field it names, side by side on one row: what a
    /// setting that is typed rather than chosen looks like. Returns true on
    /// the pass Enter was pressed in the field.
    ///
    /// The label takes a fixed share of the width so a column of these lines
    /// its fields up under each other, which is the whole reason a form reads
    /// as a form rather than as a stack of unrelated boxes.
    pub fn fieldRow(self: *Context, area: Rect, name: []const u8, line: anytype) bool {
        const width = labelWidth(area.w);
        self.labelDim(.{ .x = area.x, .y = area.y, .w = width, .h = area.h }, name);
        return line.run(self, .{
            .x = area.x + width,
            .y = area.y,
            .w = area.w - width,
            .h = area.h,
        });
    }

    /// How much of a row its label takes: a third, and never so much that
    /// the field beside it is too narrow to read what was typed.
    fn labelWidth(total: i32) i32 {
        return @min(@divTrunc(total, 3), theme.current().control_height * 4);
    }

    pub fn label(self: *Context, area: Rect, text: []const u8) void {
        self.labelIn(area, text, theme.current().text);
    }

    /// The same, in the quieter ink: a caption, a unit, the line under a
    /// heading that says what the heading is.
    pub fn labelDim(self: *Context, area: Rect, text: []const u8) void {
        self.labelIn(area, text, theme.current().text_dim);
    }

    pub fn labelIn(self: *Context, area: Rect, text: []const u8, ink: draw.Color) void {
        self.labelFace(area, text, ink, .ui);
    }

    /// A page's or a dialog's own heading, in the large face and bold: what
    /// a window says it is for. As tall as `Surface.titleHeight`.
    pub fn title(self: *Context, area: Rect, text: []const u8) void {
        self.labelFace(area, text, theme.current().text, .title);
    }

    const Face = enum { ui, title };

    fn labelFace(self: *Context, area: Rect, text: []const u8, ink: draw.Color, face: Face) void {
        const entry = self.slotFor(area) orelse return;
        entry.seen = true;

        // Repainted when it has been drawn over, when what it says or the ink
        // it says it in has changed, and when it is worn in other colours: a
        // label showing a count is still a label.
        var print = Fingerprint{};
        print.text(text);
        print.number(ink.word());
        const signature = print.done();
        if (recoloured(entry) or self.damaged or entry.detail != signature) {
            entry.detail = signature;
            const t = theme.current();
            self.surface.fill(area, t.surface);
            // Fitted rather than clipped: a label cut by the edge of its
            // area ends mid-letter, and half a letter reads as a fault
            // rather than as words that did not fit.
            const clipped = self.surface.clipped(area);
            switch (face) {
                .ui => clipped.textFitted(area.x, area.y, area.w, text, ink),
                .title => clipped.titleFittedAs(area.x, area.y, area.w, text, ink, .bold),
            }
            self.addDamage(area);
        }
    }

    /// A row of a list: text that is read and never touched.
    ///
    /// Drawn straight onto the surface rather than kept as a control. A
    /// control is a thing with state worth remembering between passes, and a
    /// list of forty rows has none: keeping them would spend the pass's whole
    /// table on rows that only ever say the same thing, and the rows past the
    /// end of it would silently not be drawn at all.
    pub fn rowText(self: *Context, area: Rect, text: []const u8, ink: draw.Color) void {
        self.surface.clipped(area).text(area.x, area.y, text, ink);
    }

    /// A filled bar, for anything with a proportion to show.
    /// A tally of `filled` of `count` pips. Returns what the tally should be
    /// after this pass: a pip pressed fills up to itself, the last filled one
    /// pressed again empties itself, and left and right step it when focused.
    pub fn pips(self: *Context, area: Rect, count: usize, filled: usize) usize {
        const entry = self.slotFor(area) orelse return @min(filled, count);
        const it = self.interact(entry, area);

        var next = @min(filled, count);
        if (it.clicked) {
            if (tally.at(area, count, self.pointer_x, self.pointer_y)) |index| next = tally.pressed(next, index);
        }
        if (it.focused) {
            if (self.pending_key == .left and next > 0) {
                next -= 1;
                self.pending_key = .none;
            } else if (self.pending_key == .right and next < count) {
                next += 1;
                self.pending_key = .none;
            }
        }

        const visual: Visual = if (it.holding) .active else hotOr(it.over, .hot, .idle);
        const shown: i32 = @intCast(next);
        if (self.needsPaint(entry, visual) or entry.detail != shown) {
            entry.visual = visual;
            entry.detail = shown;
            paintPips(self.surface, area, count, next, it.focused);
            self.addDamage(area);
        }
        return next;
    }

    /// An exact number with a step down and a step up. Returns what the
    /// value should be after this pass, kept within `range`.
    pub fn stepper(self: *Context, area: Rect, range: bar.Range, value: i32) i32 {
        const part = steps.parts(area);
        var next = range.clamp(value);
        if (self.buttonAs(part.less, "-", .quiet)) next = range.clamp(next - 1);
        if (self.buttonAs(part.more, "+", .quiet)) next = range.clamp(next + 1);

        // The number between them is a picture of the value: repainted when
        // the value moves, or when the pass repaints everything.
        const entry = self.slotFor(part.value) orelse return next;
        entry.seen = true;
        if (recoloured(entry) or self.damaged or entry.detail != next) {
            entry.detail = next;
            paintNumber(self.surface, part.value, next);
            self.addDamage(part.value);
        }
        return next;
    }

    /// How a progress bar is filled. The accent unless a caller says
    /// otherwise: a bar that has turned into a warning is red, and says so
    /// in the one colour the theme keeps for it.
    pub const ProgressStyle = struct {
        colour: ?draw.Color = null,
    };

    pub fn progress(self: *Context, area: Rect, fraction: u8, style: ProgressStyle) void {
        const entry = self.slotFor(area) orelse return;
        entry.seen = true;

        // Compared on the filled width and the colour: what shows is pixels
        // in a colour, and two percentages that round to the same width in
        // the same colour need no repaint.
        const colour = style.colour orelse theme.current().accent;
        const filled = filledWidth(area, fraction);
        const shown: i32 = filled ^ @as(i32, @bitCast(colour));

        if (recoloured(entry) or self.damaged or entry.detail != shown) {
            entry.detail = shown;
            paintBar(self.surface, area, fraction, colour);
            self.addDamage(area);
        }
    }
};

// ---------------------------------------------------------------------------
// Painting
//
// Separate from the control functions so the look lives in one place: changing
// how a button is drawn should not mean touching how it behaves.
// ---------------------------------------------------------------------------

/// A row of pips: the filled ones in the accent, the rest as empty wells.
/// Squares rather than dots, because a circle at ten pixels on this panel
/// is a blur and a square with a hairline is a shape.
fn paintPips(surface: Surface, area: Rect, count: usize, filled: usize, focused: bool) void {
    const t = theme.current();
    surface.fill(area, t.surface);
    for (0..count) |i| {
        const well = tally.cell(area, i);
        const on = i < filled;
        surface.fill(well, if (on) t.accent else t.surface_hot);
        surface.frame(well, if (on) t.accent else t.line);
    }
    if (focused) paintFocusRing(surface, area, t.text_dim);
}

/// The number between a stepper's buttons, centred on the surface.
fn paintNumber(surface: Surface, area: Rect, value: i32) void {
    const t = theme.current();
    surface.fill(area, t.surface);
    var digits: [12]u8 = undefined;
    const text = std.mem.print(&digits, "{d}", .{value}) catch "";
    surface.textCentred(area, text, t.text);
}

/// A level read rather than set: the fill, the peak it has recently
/// touched, and the mark where it stops being loud.
///
/// Painted rather than run through a pass, because nothing about it answers
/// the pointer. Public for the same reason `paintSlider` is: the bar draws
/// them too and they must be the same picture.
pub fn paintMeter(surface: Surface, area: Rect, level: u8, peak: u8) void {
    const t = theme.current();

    surface.fill(area, t.surface_pressed);
    surface.frame(area, t.line);
    surface.fill(gauge.fill(area, level), if (gauge.over(level)) t.warning else t.accent);
    // The scale mark under the peak, so a peak sitting on the limit is still
    // legible as a peak.
    surface.fill(gauge.limit(area), t.warning);
    surface.fill(gauge.peak(area, peak), if (gauge.over(peak)) t.warning else t.text);
}

/// Public because a slider is wanted in places that have no widget pass to
/// run it: the window manager draws one in a bar menu and reads the pointer
/// itself, and it must be the same picture as the one an application gets.
pub fn paintSlider(surface: Surface, area: Rect, range: bar.Range, value: i32, visual: Visual, focused: bool, style: Context.SliderStyle) void {
    const t = theme.current();

    // The ground first, because the knob stands taller than the groove and
    // the last place it stood is otherwise still drawn there.
    surface.fill(area, style.background orelse t.surface);

    const groove = bar.track(area);
    surface.fill(groove, t.surface_pressed);
    surface.frame(groove, t.line);
    surface.fill(bar.filled(area, range, value), style.fill orelse t.accent);

    // The values worth stopping at, marked under the track where they cannot
    // be mistaken for part of the level.
    for (style.notches) |at| {
        const mark = bar.knob(area, range, at);
        surface.fill(.{
            .x = mark.x + @divTrunc(mark.w, 2),
            .y = groove.bottom() + 1,
            .w = 1,
            .h = theme.enlarged(3),
        }, t.text_dim);
    }

    const grip = bar.knob(area, range, value);
    surface.fill(grip, switch (visual) {
        .active => t.surface_pressed,
        .hot => t.surface_hot,
        else => t.surface,
    });
    surface.frame(grip, if (focused or visual == .active) t.accent else t.border);
}

/// A rail row: a band of colour and a label, with no edge of its own.
///
/// Selection is the strong state and hover is the weak one, so a hovered row
/// that is not selected is only a lighter ground: a rail where hovering looked
/// like choosing would tell you that you had already clicked.
/// How a row is dressed: what it sits on, whether its label is indented for a
/// picture column, and whether it carries a hairline to the next one.
const RowStyle = struct {
    ground: draw.Color,
    indented: bool = false,
    divider: bool = false,
    focused: bool = false,
};

/// The badge at the right of a row, saying how much is waiting there.
fn paintCount(surface: Surface, row: Rect, item: rails.Item, selected: bool) ?Rect {
    const at = rails.badge(row, item.count) orelse return null;
    const t = theme.current();
    // On the chosen row the accent is already the ground, so the badge takes
    // the ink colour instead and stays legible.
    const ground = if (selected) t.accent_text else if (item.urgent) t.warning else t.text_dim;
    const ink = if (selected) t.accent else t.accent_text;

    var room: [4]u8 = undefined;
    const label = rails.spellCount(item.count, &room);
    surface.fillRounded(at, t.corner_radius, draw.Corners.all, ground);
    surface.clipped(at).text(
        at.x + @divTrunc(at.w - Surface.textWidth(label), 2),
        at.y + @divTrunc(at.h - Surface.textHeight(), 2),
        label,
        ink,
    );
    return at;
}

/// A row of colour and a label, with no edge of its own.
///
/// Selection is the strong state and hover is the weak one, so a hovered row
/// that is not selected is only a lighter ground: a list where hovering looked
/// like choosing would tell you that you had already clicked.
fn paintRow(surface: Surface, area: Rect, item: rails.Item, visual: Visual, style: RowStyle) void {
    const t = theme.current();
    const selected = visual == .checked or visual == .checked_hot;
    const ground = switch (visual) {
        // Already the chosen row: hovering it has nothing left to say.
        .checked, .checked_hot => t.accent,
        .hot => t.surface_hot,
        else => style.ground,
    };

    const ink = if (selected) t.accent_text else t.text;
    surface.fill(area, ground);

    const badge = paintCount(surface, area, item, selected);
    // The label stops before the badge rather than running under it.
    const room: Rect = if (badge) |mark|
        .{ .x = area.x, .y = area.y, .w = mark.x - area.x, .h = area.h }
    else
        area;

    const clipped = surface.clipped(room);
    const left = area.x + t.menu_padding + rails.indentOf(item.depth);
    const baseline = area.y + @divTrunc(area.h - Surface.textHeight(), 2);
    if (item.mark) |which| clipped.mark(left, Surface.iconTopFor(baseline), which, ink);
    clipped.text(
        left + if (style.indented) markWidth() else 0,
        baseline,
        item.label,
        ink,
    );

    // A hairline between one row and the next, drawn by the row above it so
    // it is repainted whenever that row is: a divider left behind by a
    // highlight moving away is a line that slowly rubs out.
    if (style.divider) {
        surface.fill(.{ .x = area.x, .y = area.bottom() - 1, .w = area.w, .h = 1 }, t.line);
    }
    if (style.focused) paintFocusRing(surface, area.inset(2), ink);
}

/// How much of a bar a percentage fills.
pub fn filledWidth(area: Rect, fraction: u8) i32 {
    return @divTrunc(area.w * @as(i32, @min(fraction, 100)), 100);
}

/// A bar with a proportion of it filled.
///
/// One painting for every bar that is not a control: the progress a window
/// shows, the readings across the top of a monitor. An edge around it, or an
/// empty bar on a pale surface reads as a smudge rather than as a bar with
/// nothing in it.
pub fn paintBar(surface: Surface, area: Rect, fraction: u8, colour: draw.Color) void {
    const t = theme.current();
    surface.fill(area, t.surface_pressed);
    surface.fill(
        .{ .x = area.x, .y = area.y, .w = filledWidth(area, fraction), .h = area.h },
        colour,
    );
    surface.frame(area, t.line);
}

/// Where a control sits among the ones it is joined to.
///
/// A row of choices is drawn as one shape rather than as several: the
/// outside is rounded, the corners between neighbours stay square, and each
/// one overlaps the last by the width of a line so the two share an edge
/// instead of drawing one each.
/// How wide a row of toggles naming `labels` is, so a caller can place one
/// before it draws it: the arithmetic `toggles` uses, kept in one place so
/// the two cannot disagree about where a row of them ends.
pub fn togglesWidth(labels: []const []const u8) i32 {
    var wide: i32 = 0;
    for (labels, 0..) |text, i| wide = Seat.of(i, labels.len).nextX(wide, segmentWidth(text));
    return wide;
}

/// How wide one toggle named `text` is: its word, and the air a control
/// needs either side of one.
fn segmentWidth(text: []const u8) i32 {
    return Surface.textWidth(text) + theme.current().padding * 3;
}

pub const Seat = enum {
    /// Joined to nothing on either side, which is what an ordinary control
    /// is: both ends are its own and both are rounded.
    only,
    first,
    middle,
    last,

    fn corners(self: Seat) draw.Corners {
        return switch (self) {
            .only => draw.Corners.all,
            .first => draw.Corners.leading,
            .middle => draw.Corners.square,
            .last => draw.Corners.trailing,
        };
    }

    /// Where the next one starts, given where this one does and how wide it
    /// is. Neighbours share the line between them.
    fn nextX(self: Seat, x: i32, width: i32) i32 {
        return x + width - if (self == .only) 0 else theme.current().border_width;
    }

    /// Which seat the `index`th of `count` takes.
    fn of(index: usize, count: usize) Seat {
        if (count <= 1) return .only;
        if (index == 0) return .first;
        return if (index + 1 == count) .last else .middle;
    }
};

fn paintButton(surface: Surface, area: Rect, text: []const u8, visual: Visual, focused: bool) void {
    paintButtonAs(surface, area, text, visual, focused, .plain, .only);
}

fn paintButtonAs(
    surface: Surface,
    area: Rect,
    text: []const u8,
    visual: Visual,
    focused: bool,
    weight: Emphasis,
    seat: Seat,
) void {
    const t = theme.current();
    const on = visual == .checked or visual == .checked_hot or weight == .strong;

    // Every weight answers the pointer the same way, a step towards the
    // light, except the accent, which has no lighter shade to step to and
    // answers with its edge instead.
    const face = switch (weight) {
        .plain => switch (visual) {
            .active => t.surface_pressed,
            .checked, .checked_hot => t.accent,
            .hot => t.surface_hot,
            else => t.surface,
        },
        .quiet => switch (visual) {
            .active => t.surface_pressed,
            .hot => t.surface,
            else => t.surface_pressed,
        },
        .strong => t.accent,
    };
    const ink = if (on) t.accent_text else if (weight == .quiet) t.text_dim else t.text;

    const corners = seat.corners();
    surface.fillRounded(area, t.corner_radius, corners, face);
    // A selected control under the pointer takes a stronger edge: there is no
    // lighter accent to shift to, and it still has to answer the pointer.
    surface.frameRounded(area, t.corner_radius, corners, switch (visual) {
        .checked_hot => t.text,
        .hot, .active => if (weight == .strong) t.text else if (focused) t.accent else t.line,
        else => if (focused) t.accent else if (weight == .strong) t.accent else t.line,
    });
    surface.textCentred(area, text, ink);

    if (focused) paintFocusRing(surface, area.inset(2), if (on) t.accent_text else t.text_dim);
}

/// A tool: the strip's own ground until the pointer is over it, then the
/// lighter step and an edge, as a menu bar's items answer.
fn paintTool(surface: Surface, area: Rect, which: icons.Icon, visual: Visual, focused: bool, enabled: bool) void {
    const t = theme.current();
    const face = switch (visual) {
        .active, .checked => t.surface_pressed,
        .hot, .checked_hot => t.surface_hot,
        else => t.surface,
    };
    const chosen = visual == .checked or visual == .checked_hot;
    surface.fillRounded(area, t.corner_radius, .all, face);
    if (visual != .idle) {
        surface.frameRounded(area, t.corner_radius, .all, if (chosen) t.accent else t.line);
    }
    surface.iconCentred(area, which, if (enabled) t.text else t.text_dim);
    if (focused) paintFocusRing(surface, area.inset(2), t.text_dim);
}

/// A dotted rectangle marking keyboard focus. Dotted rather than solid so it
/// reads as focus rather than as a border the control always had.
/// The tile: the desktop's ground, the bar's strip across the top, and a
/// block of the highlight sitting on the ground the way a window would.
fn paintSample(surface: Surface, area: Rect, item: Context.Sample, chosen: bool, focused: bool) void {
    const t = theme.current();
    const tile = Rect{
        .x = area.x,
        .y = area.y,
        .w = area.w,
        .h = theme.enlarged(Context.SAMPLE_HEIGHT),
    };

    surface.fill(area, t.surface);

    // The border first, and everything else inside it. Painted the other way
    // round, a bar strip the colour of the border reads as a bar wider than
    // the desktop under it.
    const edge: i32 = if (chosen) 2 else 1;
    surface.fill(tile, if (chosen) t.accent else t.border);

    const inner = tile.inset(edge);
    surface.fill(inner, item.ground);

    const strip = theme.enlarged(7);
    const strip_y = switch (item.strip_at) {
        .top => inner.y,
        .bottom => inner.bottom() - strip,
    };
    surface.fill(.{ .x = inner.x, .y = strip_y, .w = inner.w, .h = strip }, item.strip);

    // The window on the desktop, on whichever side of the strip is left.
    const mark_y = switch (item.strip_at) {
        .top => inner.y + strip + theme.enlarged(4),
        .bottom => inner.y + theme.enlarged(4),
    };
    if (item.mark) |colour| {
        surface.fill(.{
            .x = inner.x + theme.enlarged(5),
            .y = mark_y,
            .w = theme.enlarged(16),
            .h = theme.enlarged(8),
        }, colour);
    }

    const label_y = tile.bottom() + t.padding;
    const width = Surface.textWidth(item.label);
    surface.text(
        tile.x + @divTrunc(tile.w - width, 2),
        label_y,
        item.label,
        if (chosen) t.text else t.text_dim,
    );

    if (focused) paintFocusRing(surface, inner, t.accent_text);
}

/// One colour, and whether it is the one in use.
///
/// The mark is a ring around the chosen colour rather than a tick inside it:
/// a tick has to be drawn in something, and on ten different colours there is
/// no something that works on all of them.
fn paintSwatch(surface: Surface, area: Rect, colour: draw.Color, chosen: bool, hot: bool, focused: bool) void {
    const t = theme.current();
    const radius = t.corner_radius;
    surface.fillRounded(area, radius, draw.Corners.all, t.surface);

    const inner = if (chosen) area.inset(3) else area.inset(1);
    surface.fillRounded(inner, radius, draw.Corners.all, colour);
    surface.frameRounded(inner, radius, draw.Corners.all, t.line);

    // A ring of its own rather than `borderInset`: that draws square, and a
    // square ring around a rounded chip would show a corner of daylight
    // between the two.
    if (chosen) {
        surface.frameRounded(area, radius, draw.Corners.all, t.text);
        surface.frameRounded(area.inset(1), radius, draw.Corners.all, t.text);
    }
    if (!chosen and hot) surface.frameRounded(area, radius, draw.Corners.all, t.text_dim);
    if (focused) paintFocusRing(surface, area.inset(1), t.text);
}

/// The dotted ring that says where the keyboard is.
///
/// Used by the controls in here and by anything else that can be walked to,
/// so a focused thing looks focused wherever it lives.
pub fn paintFocusRing(surface: Surface, area: Rect, color: draw.Color) void {
    var x = area.x;
    while (x < area.right()) : (x += 2) {
        surface.set(x, area.y, color);
        surface.set(x, area.bottom() - 1, color);
    }
    var y = area.y;
    while (y < area.bottom()) : (y += 2) {
        surface.set(area.x, y, color);
        surface.set(area.right() - 1, y, color);
    }
}

/// A switch's track, measured from the control height so it grows with
/// everything else: a control's height less its padding either side, and
/// wide enough for the knob to travel its own width again.
pub fn switchTrack(area: Rect) Rect {
    const t = theme.current();
    const h = @max(t.control_height - theme.enlarged(8), theme.enlarged(10));
    const w = h + @divTrunc(h * 3, 4);
    return .{
        .x = area.x,
        .y = area.y + @divTrunc(area.h - h, 2),
        .w = w,
        .h = h,
    };
}

/// How much width a switch wants, for a caller laying out the row it ends.
pub fn switchWidth() i32 {
    return switchTrack(.{ .x = 0, .y = 0, .w = 0, .h = 0 }).w;
}

fn paintSwitch(surface: Surface, area: Rect, on: bool, visual: Visual, focused: bool) void {
    const t = theme.current();
    surface.fill(area, t.surface);

    const track = switchTrack(area);
    const radius = t.corner_radius;
    const corners = draw.Corners.all;

    // The same faces a button answers with, so a switch and a button in one
    // row read as the same material.
    const face = switch (visual) {
        .active => t.surface_pressed,
        .checked, .checked_hot => t.accent,
        .hot => t.surface_hot,
        else => t.surface,
    };
    surface.fillRounded(track, radius, corners, face);

    // The accent has no lighter shade to step to, so a switch that is on
    // answers the pointer with its edge, the way a button does.
    const edge = if (visual == .checked_hot)
        t.text
    else if (on or focused)
        t.accent
    else
        t.line;
    surface.frameRounded(track, radius, corners, edge);

    // The knob travels; it does not grow. Rounded one step less than the
    // track, so the two curves sit inside each other rather than touching.
    const inset: i32 = 2;
    const size = track.h - inset * 2;
    const knob = Rect{
        .x = if (on) track.right() - size - inset else track.x + inset,
        .y = track.y + inset,
        .w = size,
        .h = size,
    };
    surface.fillRounded(knob, @max(radius - 1, 1), corners, if (on) t.accent_text else t.text_dim);

    if (focused) paintFocusRing(surface, area, t.text_dim);
}

fn paintCheckbox(surface: Surface, area: Rect, text: []const u8, checked: bool, hot: bool, focused: bool) void {
    const t = theme.current();
    surface.fill(area, t.surface);

    const size: i32 = 12;
    const box = Rect{
        .x = area.x + 1,
        .y = area.y + @divTrunc(area.h - size, 2),
        .w = size,
        .h = size,
    };

    // Filled with the accent when set, rather than ticked: at twelve pixels a
    // check mark is a smudge, and a solid block reads at a glance.
    surface.fill(box, if (checked) t.accent else if (hot) t.surface_hot else t.surface_pressed);
    surface.frame(box, if (focused) t.accent else t.line);

    // A filled square rather than a tick: this face carries no check mark, and
    // a glyph the font lacks draws as a notdef box, which reads as an error.
    if (checked) surface.fill(box.inset(3), t.accent_text);

    surface.text(
        box.right() + t.padding,
        area.y + @divTrunc(area.h - draw.Surface.textHeight(), 2),
        text,
        t.text,
    );

    if (focused) paintFocusRing(surface, area, t.text_dim);
}

// ---------------------------------------------------------------------------
// Menu
//
// A list of choices with one highlighted. Two things wanted it, a taskbar
// dropdown and an application launcher, which is the threshold at which it
// stops being drawing and starts being a control.
// ---------------------------------------------------------------------------

/// A cheap hash of what a control would draw, for deciding whether to draw it.
///
/// Comparing the result against last pass is the only check that is both cheap
/// and right for a control whose contents change under it: a table refreshed
/// twice a second, a label showing a count.
pub const Fingerprint = struct {
    value: u32 = 2166136261,

    pub fn text(self: *Fingerprint, bytes: []const u8) void {
        for (bytes) |c| self.byte(c);
        // A separator, so two fields that ran together cannot hash the same as
        // the same characters split differently.
        self.byte(0);
    }

    pub fn number(self: *Fingerprint, value: usize) void {
        var v = value;
        var i: usize = 0;
        while (i < @sizeOf(usize)) : (i += 1) {
            self.byte(@truncate(v));
            v >>= 8;
        }
    }

    pub fn flag(self: *Fingerprint, value: bool) void {
        self.byte(@intFromBool(value));
    }

    fn byte(self: *Fingerprint, c: u8) void {
        self.value = (self.value ^ c) *% 16777619;
    }

    pub fn done(self: *const Fingerprint) i32 {
        return @bitCast(self.value);
    }
};

/// The fingerprint of a piece of text, for a control that repaints on its own
/// label changing.
fn textMark(text: []const u8) i32 {
    var mark = Fingerprint{};
    mark.text(text);
    return @bitCast(mark.value);
}

/// The fingerprint of one string, which is what a label needs.
/// Everything a row draws, as one number. What is not here cannot make a row
/// repaint, so a field added to `rail.Item` is added here too.
fn rowFingerprint(item: rails.Item) i32 {
    var h = Fingerprint{};
    h.text(item.label);
    h.number(item.depth);
    h.number(item.count);
    h.flag(item.urgent);
    h.flag(item.mark != null);
    if (item.mark) |which| h.text(which.bits());
    return h.done();
}

pub fn fingerprint(bytes: []const u8) i32 {
    var h = Fingerprint{};
    h.text(bytes);
    return h.done();
}

/// How tall one row of a menu is. A theme value rather than a constant,
/// because it is a decision about how the interface feels rather than about
/// what fits.
pub fn rowHeight() i32 {
    return theme.current().menu_row_height;
}

/// A rule is not a row. It is a hairline with a little air either side, and
/// giving it the height of a row is what leaves the items around it looking
/// pushed off centre.
pub const SEPARATOR_HEIGHT: i32 = 9;

/// How tall one item sits.
pub fn heightOf(item: MenuItem) i32 {
    return if (item.kind == .separator) SEPARATOR_HEIGHT else rowHeight();
}

/// One row. A separator is a row that cannot be chosen rather than a special
/// case in the caller: the keyboard has to skip it, the pointer has to ignore
/// it, and both of those are the control's business.
pub const MenuItem = struct {
    label: []const u8 = "",
    kind: Kind = .item,
    /// Drawn right-aligned and dim: the chord that does the same thing, or
    /// what the setting a row changes is now. A menu is where people find out
    /// a command has a shortcut.
    detail: []const u8 = "",
    /// A picture before the label: what the row is, or a tick saying it is
    /// the one in use. The column exists for the whole menu or for none of
    /// it, so rows without a picture still line up with the rows that have
    /// one.
    mark: ?icons.Mark = null,
    /// The run of `label` that matched what was typed, drawn in the accent.
    /// A list that reorders itself as letters arrive is only trustworthy if
    /// each row can say what in it was matched.
    hit: Run = .{},

    pub const Kind = enum { item, separator, disabled };

    /// A span of the label, as a byte offset and a length.
    pub const Run = struct {
        at: u16 = 0,
        len: u16 = 0,

        pub fn isEmpty(self: Run) bool {
            return self.len == 0;
        }
    };

    pub fn selectable(self: MenuItem) bool {
        return self.kind == .item;
    }
};

/// The picture column's width when a menu has one: the icon and the gap
/// after it.
/// The picture column: the icon and the gap after it. A function rather than
/// a constant, because both halves grow with the interface, and the same
/// shape indents anything that puts a picture before its contents.
pub fn markWidth() i32 {
    return Surface.iconSize() + theme.current().gap;
}

pub const Menu = struct {
    /// Which row is highlighted. Survives between passes: a menu that forgot
    /// where the selection was every frame could not be driven by keyboard.
    selected: usize = 0,
    /// What the rows sit on. A role rather than a colour, so it follows the
    /// theme: a column of categories beside a list reads as a separate place
    /// when it is a shade darker, and as one long list when it is not.
    ground: Ground = .surface,
    /// How many columns the rows are dealt into, filling one column before
    /// starting the next.
    ///
    /// One by default, because that is what a menu is. More than one is for a
    /// panel wide enough that a single column of short rows would waste half
    /// of it, which is the launcher's problem once there are ten programs.
    /// Multi-column menus carry no separators: a rule across one column of
    /// two says nothing.
    columns: u8 = 1,

    /// Put the highlight on the first row that can be chosen.
    ///
    /// Called when a menu goes on the screen. One that opened where the
    /// highlight was left last time highlights a row nobody pointed at, and
    /// one that opened on row zero highlights a heading in any list that
    /// starts with one.
    ///
    /// Whether a menu is on the screen at all is the caller's, not held
    /// here: the caller is what decides to paint it, and a second answer
    /// kept beside that decision is one that can disagree with it.
    pub fn selectFirst(self: *Menu, items: []const MenuItem) void {
        self.selected = 0;
        for (items, 0..) |item, i| {
            if (item.selectable()) {
                self.selected = i;
                return;
            }
        }
    }

    /// How large a menu needs to be, so a caller can place it before drawing
    /// it. Takes the items rather than a count, because a rule is shorter
    /// than a row and a menu that assumed otherwise would be too tall by the
    /// difference.
    pub fn sizeFor(items: []const MenuItem, width: i32) Rect {
        return sizeForColumns(items, width, 1);
    }

    pub fn sizeForColumns(items: []const MenuItem, width: i32, columns: u8) Rect {
        if (columns <= 1) {
            var height: i32 = 2;
            for (items) |item| height += heightOf(item);
            return .{ .x = 0, .y = 0, .w = width, .h = height };
        }
        return .{
            .x = 0,
            .y = 0,
            .w = width,
            .h = 2 + @as(i32, @intCast(perColumn(items.len, columns))) * rowHeight(),
        };
    }

    /// How many rows a column holds when `count` items are dealt into
    /// `columns`. The last column is the short one.
    fn perColumn(count: usize, columns: u8) usize {
        if (columns <= 1) return count;
        const cols: usize = columns;
        return @divCeil(count, cols);
    }

    /// Move the selection to whatever the pointer is over.
    ///
    /// Called before painting, so the highlight follows the cursor as well as
    /// the arrow keys: a menu whose highlight sat still while the pointer
    /// moved over it looks like a menu that has stopped responding.
    pub fn hover(self: *Menu, area: Rect, items: []const MenuItem, x: i32, y: i32) void {
        if (self.itemAt(area, items, x, y)) |row| self.selected = row;
    }

    pub fn paint(self: *const Menu, surface: Surface, area: Rect, items: []const MenuItem) void {
        const t = theme.current();
        // One row with a picture indents them all, so the labels line up
        // whether or not the row beside them has one.
        const indented = marked(items);

        surface.fill(area, switch (self.ground) {
            .surface => t.surface,
            .sunken => t.surface_pressed,
        });
        surface.frame(area, t.line);

        for (items, 0..) |item, row| {
            const line = self.itemRect(area, items, row);

            if (item.kind == .separator) {
                // A hairline centred in the row, rather than a row of drawn
                // characters: it is a rule, not text, and it should not look
                // like something that could be chosen.
                surface.fill(.{
                    .x = line.x + t.menu_padding,
                    .y = line.y + @divTrunc(line.h, 2),
                    .w = line.w - t.menu_padding * 2,
                    .h = 1,
                }, t.line);
                continue;
            }

            const highlighted = row == self.selected and item.selectable();
            if (highlighted) surface.fill(line, t.accent);

            const baseline = line.y + @divTrunc(line.h - Surface.textHeight(), 2);
            const clipped = surface.clipped(line);
            const ink = if (highlighted) t.accent_text else if (item.kind == .disabled) t.text_dim else t.text;

            if (item.mark) |which| {
                clipped.mark(line.x + t.menu_padding, Surface.iconTopFor(baseline), which, ink);
            }

            const text_x = line.x + t.menu_padding + if (indented) markWidth() else 0;
            paintLabel(clipped, text_x, baseline, item, ink, highlighted);

            if (item.detail.len > 0) {
                clipped.text(
                    line.right() - t.menu_padding - Surface.textWidth(item.detail),
                    baseline,
                    item.detail,
                    if (highlighted) t.accent_text else t.text_dim,
                );
            }
        }
    }

    /// The label, with whatever in it matched drawn in the accent.
    ///
    /// Three pieces rather than one, and one piece when nothing matched: a
    /// row on a list nobody has typed at should cost exactly what it did
    /// before this existed.
    fn paintLabel(surface: Surface, x: i32, baseline: i32, item: MenuItem, ink: draw.Color, highlighted: bool) void {
        const t = theme.current();
        const at: usize = item.hit.at;
        const len: usize = item.hit.len;
        if (item.hit.isEmpty() or at + len > item.label.len) {
            surface.text(x, baseline, item.label, ink);
            return;
        }

        // On a highlighted row the accent is already the ground, so what
        // matched is told apart by weight of colour rather than by hue.
        const hit_ink = if (highlighted) t.accent_text else t.accent;

        const lead = item.label[0..at];
        const hit = item.label[at .. at + len];

        var at_x = x;
        surface.text(at_x, baseline, lead, ink);
        at_x += Surface.textWidth(lead);
        surface.text(at_x, baseline, hit, hit_ink);
        at_x += Surface.textWidth(hit);
        surface.text(at_x, baseline, item.label[at + len ..], ink);
    }

    /// Whether any row carries a picture. A menu of plain rows is not
    /// indented for a column nothing uses.
    fn marked(items: []const MenuItem) bool {
        for (items) |item| {
            if (item.mark != null) return true;
        }
        return false;
    }

    /// Which row a point falls on, or null if it misses the menu or lands on
    /// something that cannot be chosen.
    pub fn rowAt(area: Rect, items: []const MenuItem, x: i32, y: i32) ?usize {
        if (!area.contains(x, y)) return null;

        var top = area.y + 1;
        for (items, 0..) |item, row| {
            const height = heightOf(item);
            if (y < top + height) return if (item.selectable()) row else null;
            top += height;
        }
        return null;
    }

    /// Which item a point falls on, whichever shape the menu has.
    pub fn itemAt(self: *const Menu, area: Rect, items: []const MenuItem, x: i32, y: i32) ?usize {
        if (self.columns <= 1) return rowAt(area, items, x, y);
        if (!area.contains(x, y)) return null;

        for (items, 0..) |item, index| {
            if (cellRect(area, items, self.columns, index).contains(x, y)) {
                return if (item.selectable()) index else null;
            }
        }
        return null;
    }

    pub const Ground = enum { surface, sunken };

    pub const KeyAction = enum { ignored, moved, chosen, cancelled };

    /// Drive the selection. The caller acts on `chosen`, because only it knows
    /// what the rows mean.
    pub fn key(self: *Menu, code: KeyCode, items: []const MenuItem) KeyAction {
        if (items.len == 0) return .cancelled;

        switch (code) {
            .up => {
                self.step(items, -1);
                return .moved;
            },
            .down => {
                self.step(items, 1);
                return .moved;
            },
            .enter, .space => {
                return if (items[@min(self.selected, items.len - 1)].selectable()) .chosen else .ignored;
            },
            .escape => return .cancelled,
            else => return .ignored,
        }
    }

    /// Move the selection, skipping anything that cannot be chosen.
    ///
    /// Bounded by the item count so a menu of nothing but separators cannot
    /// spin here forever.
    fn step(self: *Menu, items: []const MenuItem, direction: i32) void {
        const count: i32 = @intCast(items.len);
        var at: i32 = @intCast(@min(self.selected, items.len - 1));

        var tries: i32 = 0;
        while (tries < count) : (tries += 1) {
            at = @mod(at + direction + count, count);
            if (items[@intCast(at)].selectable()) {
                self.selected = @intCast(at);
                return;
            }
        }
    }

    fn rowRect(area: Rect, items: []const MenuItem, row: usize) Rect {
        var top = area.y + 1;
        for (items[0..row]) |item| top += heightOf(item);
        return .{ .x = area.x + 1, .y = top, .w = area.w - 2, .h = heightOf(items[row]) };
    }

    /// The same, for a menu dealt into columns. Kept apart from `rowRect`
    /// rather than folded into it: a list and a grid answer differently and
    /// one function pretending to do both is how a hit test starts landing a
    /// column over.
    fn cellRect(area: Rect, items: []const MenuItem, columns: u8, index: usize) Rect {
        const rows = perColumn(items.len, columns);
        const width = @divTrunc(area.w - 2, @as(i32, columns));
        const column: i32 = @intCast(if (rows == 0) 0 else index / rows);
        const row: i32 = @intCast(if (rows == 0) 0 else index % rows);
        return .{
            .x = area.x + 1 + column * width,
            .y = area.y + 1 + row * rowHeight(),
            .w = width,
            .h = rowHeight(),
        };
    }

    /// Where one item is, whichever shape the menu has.
    pub fn itemRect(self: *const Menu, area: Rect, items: []const MenuItem, index: usize) Rect {
        return if (self.columns <= 1)
            rowRect(area, items, index)
        else
            cellRect(area, items, self.columns, index);
    }
};

const testing = std.testing;

/// A context with nowhere to draw, for the parts that decide rather than
/// paint. Past the first pass, where everything paints because nothing on the
/// surface is known yet.
fn forTesting(pixels: *[16]draw.Color) Context {
    return .{ .surface = Surface.init(pixels, 4, 4, 4), .damaged = false };
}

test "a control that moved paints where it moved to" {
    var pixels: [16]draw.Color = @splat(.{});
    var ctx = forTesting(&pixels);

    // Where it was: a first pass paints it, and a second with nothing changed
    // does not.
    const was = Rect{ .x = 10, .y = 100, .w = 60, .h = 24 };
    const first = ctx.slotFor(was).?;
    try testing.expect(ctx.needsPaint(first, .idle));
    first.visual = .idle;
    try testing.expect(!ctx.needsPaint(first, .idle));

    // A table above it grew, so the same control is asked for lower down. It
    // looks exactly as it did, which is what used to leave it undrawn.
    const now = Rect{ .x = 10, .y = 126, .w = 60, .h = 24 };
    const moved = ctx.slotFor(now).?;
    try testing.expect(moved != first);
    try testing.expect(ctx.needsPaint(moved, .idle));
}

test "a slot the pass did not touch is given up, and the next claim of it paints" {
    var pixels: [16]draw.Color = @splat(.{});
    var ctx = forTesting(&pixels);

    const area = Rect{ .x = 4, .y = 40, .w = 60, .h = 24 };
    const entry = ctx.slotFor(area).?;
    entry.visual = .idle;
    entry.seen = true;

    // The sweep at the end of a pass keeps what was drawn.
    for (&ctx.entries) |*e| {
        if (e.used and !e.seen) e.* = .{};
    }
    try testing.expect(!ctx.needsPaint(ctx.slotFor(area).?, .idle));

    // A pass that does not ask for it gives the slot up, so whatever claims
    // that place next starts with nothing painted there.
    for (&ctx.entries) |*e| e.seen = false;
    for (&ctx.entries) |*e| {
        if (e.used and !e.seen) e.* = .{};
    }
    try testing.expect(ctx.needsPaint(ctx.slotFor(area).?, .idle));
}

test "presses close together on one spot are a run, and one late or elsewhere starts another" {
    var pixels: [16]draw.Color = @splat(.{});
    var ctx = forTesting(&pixels);

    ctx.postPress(100, 40, 1_000_000);
    try testing.expectEqual(@as(u8, 1), ctx.clicks);
    ctx.postPress(101, 41, 1_200_000);
    try testing.expectEqual(@as(u8, 2), ctx.clicks);
    ctx.postPress(101, 41, 1_400_000);
    try testing.expectEqual(@as(u8, 3), ctx.clicks);

    // Too long after the last starts again, and so does a press elsewhere.
    ctx.postPress(101, 41, 3_000_000);
    try testing.expectEqual(@as(u8, 1), ctx.clicks);
    ctx.postPress(101, 41, 3_100_000);
    try testing.expectEqual(@as(u8, 2), ctx.clicks);
    ctx.postPress(160, 41, 3_200_000);
    try testing.expectEqual(@as(u8, 1), ctx.clicks);
}

test "a control worn in other colours paints again, and only the once" {
    var pixels: [16]draw.Color = @splat(.{});
    var ctx = forTesting(&pixels);
    const area = Rect{ .x = 4, .y = 40, .w = 60, .h = 24 };

    const entry = ctx.slotFor(area).?;
    _ = ctx.interact(entry, area);
    entry.visual = .idle;
    try testing.expect(!ctx.needsPaint(entry, .idle));

    const before = theme.wear(.{ .ground = theme.Color.hex(0xFFFFCC) });
    defer theme.unwear(before);
    _ = ctx.interact(entry, area);
    try testing.expect(ctx.needsPaint(entry, .idle));
    entry.visual = .idle;
    _ = ctx.interact(entry, area);
    try testing.expect(!ctx.needsPaint(entry, .idle));
}

test "Tab visits a sidebar once, then the content beside it, and Up and Down move the sidebar" {
    var pixels: [16]draw.Color = @splat(.{});
    var ctx = forTesting(&pixels);
    const items = [_]rails.Item{ .{ .label = "A" }, .{ .label = "B" }, .{ .label = "C" } };
    const side = Rect{ .x = 0, .y = 0, .w = 100, .h = 200 };
    // Above the chosen row, which a y-only order would visit first.
    const control = Rect{ .x = 120, .y = rails.rowRect(side, 0).y, .w = 60, .h = 24 };

    var chosen: usize = 1;
    const Pass = struct {
        fn run(c: *Context, at: *usize, s: Rect, i: []const rails.Item, b: Rect) void {
            c.begin(-1, -1, .{});
            at.* = c.rail(s, i, at.*, "");
            _ = c.button(b, "OK");
            c.end();
        }
    };
    Pass.run(&ctx, &chosen, side, &items, control);
    try testing.expect(ctx.focusedAt(rails.rowRect(side, 1)));

    ctx.postKey(.tab, .{});
    Pass.run(&ctx, &chosen, side, &items, control);
    try testing.expect(ctx.focusedAt(control));

    ctx.postKey(.tab, .{});
    Pass.run(&ctx, &chosen, side, &items, control);
    try testing.expect(ctx.focusedAt(rails.rowRect(side, 1)));

    ctx.postKey(.down, .{});
    Pass.run(&ctx, &chosen, side, &items, control);
    Pass.run(&ctx, &chosen, side, &items, control);
    try testing.expectEqual(@as(usize, 2), chosen);
    try testing.expect(ctx.focusedAt(rails.rowRect(side, 2)));

    ctx.postKey(.tab, .{});
    Pass.run(&ctx, &chosen, side, &items, control);
    try testing.expect(ctx.focusedAt(control));
}

test "a Tab between passes repaints the control losing focus and the one taking it" {
    var pixels: [16]draw.Color = @splat(.{});
    var ctx = forTesting(&pixels);
    const first = Rect{ .x = 0, .y = 0, .w = 60, .h = 24 };
    const second = Rect{ .x = 0, .y = 40, .w = 60, .h = 24 };

    for (0..2) |_| {
        ctx.begin(-1, -1, .{});
        _ = ctx.button(first, "A");
        _ = ctx.button(second, "B");
        ctx.end();
    }
    try testing.expect(ctx.focusedAt(first));

    ctx.postKey(.tab, .{});
    ctx.begin(-1, -1, .{});
    const losing = ctx.slotFor(first).?;
    try testing.expect(ctx.needsPaint(losing, losing.visual.?));
}

test "a title is drawn in the large face, below where a label of the same words ends" {
    draw.useLinked();
    var pixels: [200 * 60]draw.Color = @splat(.{});
    var ctx = Context.init(Surface.init(&pixels, 200, 60, 200));

    // The lowest row each inks, against the surface's own colour.
    const lowest = struct {
        fn of(surface: Surface, area: Rect) i32 {
            var bottom: i32 = -1;
            var y = area.y;
            while (y < area.bottom()) : (y += 1) {
                var x = area.x;
                while (x < area.right()) : (x += 1) {
                    if (!std.meta.eql(surface.get(x, y), theme.current().surface)) bottom = y;
                }
            }
            return bottom;
        }
    }.of;

    const label = Rect{ .x = 0, .y = 0, .w = 100, .h = Surface.titleHeight() };
    const heading = Rect{ .x = 100, .y = 0, .w = 100, .h = Surface.titleHeight() };
    ctx.begin(0, 0, .{});
    ctx.label(label, "Welcome");
    ctx.title(heading, "Welcome");
    ctx.end();
    try testing.expect(lowest(ctx.surface, heading) > lowest(ctx.surface, label));
    try testing.expect(lowest(ctx.surface, label) >= 0);
}
