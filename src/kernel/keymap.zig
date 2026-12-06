//! Keyboard layouts: keycode plus modifiers to Unicode.
//!
//! The layouts are xkeyboard-config's, generated into src/keymaps/ with the
//! dead keys they use and what libX11's Compose table makes of each. The
//! default is US-International, because that is what gets touch-typed
//! whatever the keycaps say; switching is a hotkey rather than a rebuild.
//!
//! Compose state lives here, in exactly one place. Every text surface, the
//! terminal, a password field, an editor, therefore behaves identically,
//! which it would not if each widget implemented its own.

const input = @import("input.zig");
const l = @import("../keymaps/layout.zig");
const registry = @import("../keymaps/registry.zig");
const compose = @import("../keymaps/compose.zig");

const KeyCode = input.KeyCode;
const Modifiers = input.Modifiers;

pub const Dead = l.Dead;
pub const Entry = l.Entry;
pub const Levels = l.Levels;

/// Every layout, compiled to dense lookup tables. See keymaps/layout.zig for
/// adding one.
pub const layouts = &registry.all;

var active: usize = @backingInt(registry.default);

pub fn current() *const l.Compiled {
    return &layouts[active];
}

/// Names of every available layout, for a settings list.
pub fn layoutNames(index: usize) ?[]const u8 {
    if (index >= layouts.len) return null;
    return layouts[index].name;
}

pub fn layoutCount() usize {
    return layouts.len;
}

pub fn setLayout(index: usize) void {
    if (index < layouts.len) active = index;
}

/// Cycle to the next layout. Bound to a hotkey so switching does not require
/// finding a settings dialog with the wrong layout active.
pub fn cycleLayout() *const l.Compiled {
    active = (active + 1) % layouts.len;
    return current();
}

// ---------------------------------------------------------------------------
// Dead-key composition
// ---------------------------------------------------------------------------

var pending: Dead = .none;

/// What `dead` and then `after` type, or null when the Compose table has no
/// such pair.
fn composed(dead: Dead, after: u21) ?u21 {
    for (compose.compositions) |c| {
        if (c.dead == dead and c.after == after) return c.makes;
    }
    return null;
}

/// What a dead key types on its own: with a space after it, as the Compose
/// table has it. Zero where the table has nothing.
fn spacing(dead: Dead) u21 {
    return composed(dead, ' ') orelse 0;
}

/// The control code an ASCII letter makes, or null for anything else.
fn controlOf(ch: u21) ?u21 {
    if (ch >= 'a' and ch <= 'z') return ch - 'a' + 1;
    if (ch >= 'A' and ch <= 'Z') return ch - 'A' + 1;
    return null;
}

/// The letter the US layout puts on `code`. A layout whose letters are not
/// Latin still answers Ctrl+C on the key marked C, as Windows does by giving
/// its keys the Latin positions' virtual keys and GTK by taking accelerators
/// from the first Latin layout.
fn latinAt(code: KeyCode) u21 {
    const latin = &layouts[@backingInt(registry.Name.us)];
    const entry = latin.lookup(code) orelse return 0;
    return entry.levels.base;
}

pub const Output = struct {
    /// Codepoint to deliver, or 0 for none.
    codepoint: u21 = 0,
    /// A second codepoint, when a failed composition emits the dead key's own
    /// character followed by the key that did not combine.
    extra: u21 = 0,
    /// True while a dead key is waiting, so a status indicator can show it.
    dead_pending: bool = false,
};

/// Clear any half-finished composition. Called when focus moves, so a dead key
/// pressed in one field cannot leak into the next.
pub fn resetCompose() void {
    pending = .none;
}

pub fn deadPending() bool {
    return pending != .none;
}

/// Translate a key press into characters.
pub fn translate(code: KeyCode, mods: Modifiers) Output {
    const entry = current().lookup(code) orelse return .{ .dead_pending = pending != .none };

    // Pick the level. AltGr wins over shift for the third and fourth levels.
    const dead: Dead = if (mods.altgr and mods.shift)
        entry.dead_shift_altgr
    else if (mods.altgr)
        entry.dead_altgr
    else if (mods.shift)
        entry.dead_shift
    else
        entry.dead_base;

    var ch: u21 = if (mods.altgr and mods.shift and entry.levels.shift_altgr != 0)
        entry.levels.shift_altgr
    else if (mods.altgr)
        entry.levels.altgr
    else if (mods.shift)
        entry.levels.shift
    else
        entry.levels.base;

    // Caps Lock affects letters only, and cancels with Shift rather than
    // compounding: shift+caps on a letter gives lowercase.
    if (mods.caps_lock and !mods.altgr and entry.letter) {
        ch = if (mods.shift) entry.levels.base else entry.levels.shift;
    }

    // Control turns a letter into its control code, and must beat composition:
    // Ctrl+C is not a candidate for a cedilla.
    if (mods.control) {
        if (controlOf(ch) orelse controlOf(latinAt(code))) |control| {
            pending = .none;
            return .{ .codepoint = control };
        }
    }

    if (dead != .none) {
        // Pressing the same dead key twice types the accent on its own.
        if (pending == dead) {
            pending = .none;
            const twice = compose.doubled(dead);
            return .{ .codepoint = if (twice != 0) twice else spacing(dead) };
        }
        pending = dead;
        return .{ .dead_pending = true };
    }

    if (pending != .none) {
        const waiting = pending;
        pending = .none;

        if (composed(waiting, ch)) |made| return .{ .codepoint = made };

        // No combination exists: emit the accent and the character separately
        // rather than swallowing either.
        const accent = spacing(waiting);
        if (accent == 0) return .{ .codepoint = ch };
        return .{ .codepoint = accent, .extra = ch };
    }

    return .{ .codepoint = ch };
}
