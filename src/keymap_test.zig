//! Keymap tests.
//!
//! These run on the host, which matters: dead-key composition and AltGr levels
//! are exactly the kind of logic that is tedious to verify by typing on real
//! hardware, and impossible to verify quickly.

const std = @import("std");
const input = @import("kernel/input.zig");
const keymap = @import("kernel/keymap.zig");

const Mods = input.Modifiers;
const registry = @import("keymaps/registry.zig");
const layouts = @import("keymaps/layout.zig");

fn use(name: registry.Name) void {
    keymap.setLayout(@backingInt(name));
}

fn press(code: input.KeyCode, mods: Mods) keymap.Output {
    return keymap.translate(code, mods);
}

fn expectChar(expected: u21, out: keymap.Output) !void {
    try std.testing.expectEqual(expected, out.codepoint);
}

test "us-international: plain letters and shift" {
    use(.us_intl);
    keymap.resetCompose();
    try expectChar('a', press(.a, .{}));
    try expectChar('A', press(.a, .{ .shift = true }));
    try expectChar('1', press(.n1, .{}));
    try expectChar('!', press(.n1, .{ .shift = true }));
}

test "us-international: dead key composes" {
    use(.us_intl);
    keymap.resetCompose();

    // Apostrophe is dead: it emits nothing and waits.
    const acute = press(.apostrophe, .{});
    try expectChar(0, acute);
    try std.testing.expect(acute.dead_pending);
    try std.testing.expect(keymap.deadPending());

    try expectChar(0xE9, press(.e, .{})); // é
    try std.testing.expect(!keymap.deadPending());
}

test "us-international: dead key followed by space is the literal" {
    use(.us_intl);
    keymap.resetCompose();
    _ = press(.apostrophe, .{});
    try expectChar('\'', press(.space, .{}));
}

test "us-international: dead key that cannot combine emits both" {
    use(.us_intl);
    keymap.resetCompose();
    _ = press(.apostrophe, .{});

    // There is no acute-accented 'q', so the accent and the letter both appear
    // rather than either being swallowed.
    const out = press(.q, .{});
    try expectChar('\'', out);
    try std.testing.expectEqual(@as(u21, 'q'), out.extra);
}

test "us-international: doubling a dead key gives the accent alone" {
    use(.us_intl);
    keymap.resetCompose();
    _ = press(.apostrophe, .{});
    // Compose.pre: <dead_acute> <dead_acute> : "´".
    try expectChar(0xB4, press(.apostrophe, .{}));
    try std.testing.expect(!keymap.deadPending());
}

test "belgian azerty: letters are transposed" {
    use(.be_azerty);
    keymap.resetCompose();
    // The key where Q sits on a US keyboard produces 'a' on AZERTY.
    try expectChar('a', press(.q, .{}));
    try expectChar('z', press(.w, .{}));
    try expectChar('q', press(.a, .{}));
    try expectChar('m', press(.semicolon, .{}));
}

test "belgian azerty: digits need shift" {
    use(.be_azerty);
    keymap.resetCompose();
    try expectChar('&', press(.n1, .{}));
    try expectChar('1', press(.n1, .{ .shift = true }));
    try expectChar(0xE9, press(.n2, .{})); // é
    try expectChar('2', press(.n2, .{ .shift = true }));
}

test "belgian azerty: programming symbols live behind altgr" {
    use(.be_azerty);
    keymap.resetCompose();
    try expectChar('@', press(.n2, .{ .altgr = true }));
    try expectChar('#', press(.n3, .{ .altgr = true }));
    try expectChar('{', press(.n9, .{ .altgr = true }));
    try expectChar('}', press(.n0, .{ .altgr = true }));
    try expectChar('[', press(.bracket_left, .{ .altgr = true }));
    try expectChar(']', press(.bracket_right, .{ .altgr = true }));
    try expectChar('\\', press(.iso_extra, .{ .altgr = true }));
    try expectChar('|', press(.n1, .{ .altgr = true }));
}

test "caps lock cancels with shift rather than compounding" {
    use(.us_intl);
    keymap.resetCompose();
    try expectChar('A', press(.a, .{ .caps_lock = true }));
    try expectChar('a', press(.a, .{ .caps_lock = true, .shift = true }));
    // Caps Lock must not affect digits or punctuation.
    try expectChar('1', press(.n1, .{ .caps_lock = true }));
}

test "control beats composition" {
    use(.us_intl);
    keymap.resetCompose();
    _ = press(.apostrophe, .{});

    // Ctrl+C is an interrupt, not a candidate for a cedilla.
    try expectChar(3, press(.c, .{ .control = true }));
    try std.testing.expect(!keymap.deadPending());
}

test "every layout defines the keys a shell needs" {
    // A layout missing letters or Enter would be unusable, and the failure
    // would show up as keys silently doing nothing.
    const required = [_]input.KeyCode{
        .a, .b, .c, .z, .n0, .n9, .space, .enter, .backspace, .minus, .period,
    };
    for (0..keymap.layoutCount()) |i| {
        keymap.setLayout(i);
        for (required) |code| {
            keymap.resetCompose();
            const out = keymap.translate(code, .{});
            if (out.codepoint == 0 and !out.dead_pending) {
                std.debug.print("layout '{s}' produces nothing for key .{s}\n", .{
                    keymap.layoutNames(i).?, @tagName(code),
                });
                return error.LayoutIncomplete;
            }
        }
    }
    use(.us_intl);
}

test "each layout's top row is read from its own table" {
    try std.testing.expectEqualStrings("QWERTY", registry.top_rows[@backingInt(registry.Name.us_intl)]);
    try std.testing.expectEqualStrings("AZERTY", registry.top_rows[@backingInt(registry.Name.be_azerty)]);
}

test "caps lock capitalises a letter beyond ASCII and leaves other keys" {
    use(.de);
    keymap.resetCompose();
    try expectChar(0xDC, press(.bracket_left, .{ .caps_lock = true })); // Ü
    try expectChar(0xFC, press(.bracket_left, .{ .caps_lock = true, .shift = true })); // ü
    // ß has no capital on its key's second level: not a letter to caps.
    try expectChar(0xDF, press(.minus, .{ .caps_lock = true }));
}

test "a dead key on the fourth level composes from the Compose table" {
    use(.de);
    keymap.resetCompose();
    // symbols/de: AC11 level 4 is dead_caron. Compose.pre: <dead_caron> <c> : "č".
    const caron = press(.apostrophe, .{ .altgr = true, .shift = true });
    try std.testing.expect(caron.dead_pending);
    try expectChar(0x10D, press(.c, .{}));
}

test "a dead key and a space type the spacing accent the Compose table gives" {
    use(.fr);
    keymap.resetCompose();
    // symbols/fr: AD11 is dead_circumflex. Compose.pre: <dead_circumflex> <space> : "^".
    _ = press(.bracket_left, .{});
    try expectChar('^', press(.space, .{}));
}

test "control on a layout without Latin letters takes the US letter on the key" {
    use(.ru);
    keymap.resetCompose();
    // symbols/ru: AB03 is Cyrillic es. Ctrl on it is Ctrl+C.
    try expectChar(0x441, press(.c, .{}));
    try expectChar(3, press(.c, .{ .control = true }));
}

fn deliveredAs(name: registry.Name, code: input.KeyCode) input.KeyCode {
    return registry.all[@backingInt(name)].deliveredAs(code);
}

test "a letter key is delivered as the letter it types, and the key it pushed off takes the freed code" {
    // symbols/be: AC01 types q, AD01 a, AD02 z, AB01 w, AC10 m, AB07 comma.
    try std.testing.expectEqual(input.KeyCode.a, deliveredAs(.be_azerty, .q));
    try std.testing.expectEqual(input.KeyCode.q, deliveredAs(.be_azerty, .a));
    try std.testing.expectEqual(input.KeyCode.z, deliveredAs(.be_azerty, .w));
    try std.testing.expectEqual(input.KeyCode.w, deliveredAs(.be_azerty, .z));
    try std.testing.expectEqual(input.KeyCode.m, deliveredAs(.be_azerty, .semicolon));
    try std.testing.expectEqual(input.KeyCode.semicolon, deliveredAs(.be_azerty, .m));
    // Keys that are not letters keep their place.
    try std.testing.expectEqual(input.KeyCode.n1, deliveredAs(.be_azerty, .n1));
    try std.testing.expectEqual(input.KeyCode.f5, deliveredAs(.be_azerty, .f5));
    // symbols/de: Y and Z trade places.
    try std.testing.expectEqual(input.KeyCode.z, deliveredAs(.de, .y));
    try std.testing.expectEqual(input.KeyCode.y, deliveredAs(.de, .z));
    // Without Latin letters, the key keeps the US letter on it.
    try std.testing.expectEqual(input.KeyCode.c, deliveredAs(.ru, .c));
}

test "on every layout, a key that types a Latin letter is delivered as that letter" {
    for (registry.all) |layout| {
        for (std.enums.values(input.KeyCode)) |code| {
            const entry = layout.lookup(code) orelse continue;
            const letter = layouts.letterCode(entry.levels.base) orelse continue;
            try std.testing.expectEqual(letter, layout.deliveredAs(code));
        }
    }
}

test "on every layout, a key that types no Latin letter keeps its place unless a letter took it" {
    for (registry.all) |layout| {
        for (std.enums.values(input.KeyCode)) |code| {
            if (layout.lookup(code)) |entry| {
                if (layouts.letterCode(entry.levels.base) != null) continue;
            }
            const named = layout.deliveredAs(code);
            if (named == code) continue;
            // Moved only because a letter key now carries this code.
            var taken = false;
            for (std.enums.values(input.KeyCode)) |other| {
                if (other != code and layout.deliveredAs(other) == code) taken = true;
            }
            try std.testing.expect(taken);
        }
    }
}

test "every layout delivers each key as a code no other key is delivered as" {
    for (registry.all) |layout| {
        var seen = std.EnumSet(input.KeyCode).empty;
        for (std.enums.values(input.KeyCode)) |code| {
            const named = layout.deliveredAs(code);
            try std.testing.expect(!seen.contains(named));
            seen.insert(named);
        }
    }
    // On the US layout every key is where its letter is.
    for (std.enums.values(input.KeyCode)) |code| {
        try std.testing.expectEqual(code, deliveredAs(.us, code));
    }
}

test "control answers the key a letter is delivered as, and no key that types none" {
    keymap.resetCompose();
    use(.be_azerty);
    // The key printed A, where Q is on a US keyboard.
    try expectChar(1, press(.q, .{ .control = true }));
    // The comma key sits where M is on a US keyboard, and is no M.
    try expectChar(',', press(.m, .{ .control = true }));
    use(.tr);
    // symbols/tr: the dotless i is on the US I key, the dotted i beside L.
    try expectChar(9, press(.apostrophe, .{ .control = true }));
}
