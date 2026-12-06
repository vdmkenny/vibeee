#!/usr/bin/env python3
"""Generate src/keymaps/ from xkeyboard-config, xorgproto and libX11.

    tools/mkkeymaps.py XKB_CONFIG_DIR KEYSYMDEF_H COMPOSE_PRE OUT_DIR

Sources, pinned:
  xkeyboard-config 2.49   symbols/*, rules/base.xml   (the layouts, their names)
  xorgproto 2026.1        include/X11/keysymdef.h     (keysym to Unicode)
  libX11 1.8.14           nls/en_US.UTF-8/Compose.pre (what a dead key composes)

Writes one file per layout in LAYOUTS, `shipped.zig` listing them, and
`compose.zig` with the dead keys the layouts use and their compositions.
Everything written is generated: change this script or its sources instead.
"""

import os
import re
import sys
import unicodedata
import xml.etree.ElementTree as ET

# Every layout shipped: (config name, xkb layout, xkb variant, bar tag).
# The config name is what `input.keymap` holds. The tag is the xkb layout's
# name, with a variant's first letter after it.
LAYOUTS = [
    ("us", "us", "", "US"),
    ("us_intl", "us", "intl", "USI"),
    ("gb", "gb", "", "GB"),
    ("ie", "ie", "", "IE"),
    ("de", "de", "", "DE"),
    ("at", "at", "", "AT"),
    ("ch", "ch", "", "CH"),
    ("ch_fr", "ch", "fr", "CHF"),
    ("fr", "fr", "", "FR"),
    ("be_azerty", "be", "", "BE"),
    ("nl", "nl", "", "NL"),
    ("es", "es", "", "ES"),
    ("latam", "latam", "", "LA"),
    ("pt", "pt", "", "PT"),
    ("br", "br", "", "BR"),
    ("it", "it", "", "IT"),
    ("dk", "dk", "", "DK"),
    ("no", "no", "", "NO"),
    ("se", "se", "", "SE"),
    ("fi", "fi", "", "FI"),
    ("is", "is", "", "IS"),
    ("ca", "ca", "", "CA"),
    ("pl", "pl", "", "PL"),
    ("cz", "cz", "", "CZ"),
    ("sk", "sk", "", "SK"),
    ("hu", "hu", "", "HU"),
    ("ro", "ro", "", "RO"),
    ("hr", "hr", "", "HR"),
    ("si", "si", "", "SI"),
    ("tr", "tr", "", "TR"),
    ("ee", "ee", "", "EE"),
    ("lv", "lv", "", "LV"),
    ("lt", "lt", "", "LT"),
    ("gr", "gr", "", "GR"),
    ("ru", "ru", "", "RU"),
    ("ua", "ua", "", "UA"),
    ("bg", "bg", "", "BG"),
]

# xkb key names to the ABI's KeyCode names. The keys a layout sets; the rest
# (modifiers, function keys, the keypad) are the same in every layout.
KEYS = {"TLDE": "grave", "BKSL": "backslash", "AC12": "backslash", "LSGT": "iso_extra", "SPCE": "space"}
for i, name in enumerate("n1 n2 n3 n4 n5 n6 n7 n8 n9 n0 minus equal".split(), 1):
    KEYS["AE%02d" % i] = name
for i, name in enumerate("q w e r t y u i o p bracket_left bracket_right".split(), 1):
    KEYS["AD%02d" % i] = name
for i, name in enumerate("a s d f g h j k l semicolon apostrophe".split(), 1):
    KEYS["AC%02d" % i] = name
for i, name in enumerate("z x c v b n m comma period slash".split(), 1):
    KEYS["AB%02d" % i] = name
ORDER = list(dict.fromkeys(KEYS.values()))

LEVELS = 4


def keysyms(path):
    """Keysym names to codepoints, from the U+ comments keysymdef.h carries."""
    table = {}
    pattern = re.compile(r"^#define XK_(\w+)\s+0x([0-9a-fA-F]+)\s*/\*[ (]*U\+([0-9A-Fa-f]+)")
    for line in open(path, encoding="utf-8"):
        m = pattern.match(line)
        if m:
            table.setdefault(m.group(1), int(m.group(3), 16))
    return table


class Symbols:
    def __init__(self, root, syms):
        self.root = root
        self.syms = syms
        self.cache = {}

    def sections(self, name):
        if name in self.cache:
            return self.cache[name]
        text = open(os.path.join(self.root, "symbols", name), encoding="utf-8").read()
        text = re.sub(r"//[^\n]*", "", text)
        found = {}
        default = None
        for m in re.finditer(r'((?:\w+\s+)*)xkb_symbols\s+"([^"]+)"\s*\{', text):
            depth, at = 1, m.end()
            while depth:
                depth += {"{": 1, "}": -1}.get(text[at], 0)
                at += 1
            found[m.group(2)] = text[m.end():at - 1]
            if "default" in m.group(1).split():
                default = m.group(2)
        found["__default"] = default or next(iter(found))
        self.cache[name] = found
        return found

    def resolve(self, ref, keys):
        """Apply `file(section)` to `keys`, a dict of KeyCode name to levels."""
        m = re.match(r"(\w+)(?:\((\w+)\))?$", ref)
        if not m:
            return
        name, section = m.group(1), m.group(2)
        if not os.path.exists(os.path.join(self.root, "symbols", name)):
            return
        sections = self.sections(name)
        body = sections[section or sections["__default"]]
        for stmt in re.finditer(r'include\s+"([^"]+)"|(?:(replace|override|augment)\s+)?key\s+<(\w+)>\s*\{([^}]*)\}', body):
            if stmt.group(1):
                for part in re.split(r"[+|]", stmt.group(1)):
                    if part:
                        self.resolve(part, keys)
                continue
            code = KEYS.get(stmt.group(3))
            if code is None:
                continue
            levels = self.levels(stmt.group(4))
            if levels is None:
                continue
            old = keys.get(code, [None] * LEVELS)
            mode = stmt.group(2) or "override"
            new = list(old)
            for i, sym in enumerate(levels[:LEVELS]):
                if mode == "augment" and old[i] is not None:
                    continue
                if sym is not None:
                    new[i] = sym
            if mode == "replace":
                new = (levels + [None] * LEVELS)[:LEVELS]
            keys[code] = new

    def levels(self, body):
        m = re.search(r"symbols\[\s*group1\s*\]\s*=\s*\[([^\]]*)\]", body, re.I) or re.search(r"(?<!\w)\[([^\]]*)\]", body)
        if not m:
            return None
        out = []
        for word in [w.strip() for w in m.group(1).split(",")]:
            out.append(None if word in ("", "NoSymbol", "any") else word)
        return out


def meaning(sym, syms):
    """A keysym as ('char', codepoint), ('dead', name) or None."""
    if sym is None or sym == "VoidSymbol":
        return None
    if sym.startswith("dead_"):
        return ("dead", sym[5:])
    m = re.match(r"U([0-9A-Fa-f]{4,6})$", sym)
    if m:
        return ("char", int(m.group(1), 16))
    if len(sym) == 1:
        return ("char", ord(sym))
    m = re.match(r"0x0*100([0-9A-Fa-f]{4})$", sym)
    if m:
        return ("char", int(m.group(1), 16))
    if sym in syms:
        return ("char", syms[sym])
    return None


def names(xkb):
    tree = ET.parse(os.path.join(xkb, "rules", "base.xml")).getroot()
    found = {}
    for layout in tree.iter("layout"):
        item = layout.find("configItem")
        found[(item.findtext("name"), "")] = item.findtext("description")
        for variant in layout.iter("variant"):
            v = variant.find("configItem")
            found[(item.findtext("name"), v.findtext("name"))] = v.findtext("description")
    return found


def is_letter(base, shift):
    if base is None or shift is None or base[0] != "char" or shift[0] != "char":
        return False
    lower, upper = chr(base[1]), chr(shift[1])
    return lower != upper and lower.upper() == upper and unicodedata.category(lower) == "Ll"


def zig_char(cp):
    if cp == 0:
        return "0"
    if 0x20 < cp < 0x7F and chr(cp) not in "'\\":
        return "'%s'" % chr(cp)
    return "0x%X" % cp


def write_layout(out, config, layout, variant, tag, keys, syms, title, deads):
    lines = []
    for code in ORDER:
        levels = keys.get(code)
        if not levels:
            continue
        said = [meaning(s, syms) for s in levels]
        chars = [m[1] if m and m[0] == "char" else 0 for m in said]
        dead = [m[1] if m and m[0] == "dead" else None for m in said]
        if not any(chars) and not any(dead):
            continue
        for d in dead:
            if d:
                deads.add(d)
        fields = [".levels = .{ .base = %s, .shift = %s, .altgr = %s, .shift_altgr = %s }" % tuple(zig_char(c) for c in chars)]
        for name, d in zip(("dead_base", "dead_shift", "dead_altgr", "dead_shift_altgr"), dead):
            if d:
                fields.append(".%s = .%s" % (name, d))
        if is_letter(said[0], said[1]):
            fields.append(".letter = true")
        shown = " ".join(chr(c) if c > 0x20 else "-" for c in chars)
        lines.append("        .{ .%s, .{ %s } }, // %s" % (code, ", ".join(fields), shown))

    source = "symbols/%s(%s)" % (layout, variant or "basic")
    with open(os.path.join(out, config + ".zig"), "w", encoding="utf-8") as f:
        f.write("//! %s.\n//!\n" % title)
        f.write("//! Generated by tools/mkkeymaps.py from xkeyboard-config 2.49's\n")
        f.write("//! %s. Do not edit.\n\n" % source)
        f.write('const l = @import("layout.zig");\n\n')
        f.write("pub const layout = l.Layout{\n")
        f.write('    .name = "%s",\n    .tag = "%s",\n    .keys = &.{\n' % (title, tag))
        f.write("\n".join(lines) + "\n")
        f.write("    },\n};\n")


def compose(path, syms, deads):
    """Two-key sequences that start with a dead key the layouts use."""
    pairs = {}
    pattern = re.compile(r'^<dead_(\w+)>\s+<(\w+)>\s*:\s*"((?:[^"\\]|\\.)*)"')
    for line in open(path, encoding="utf-8"):
        m = pattern.match(line)
        if not m or m.group(1) not in deads:
            continue
        result = m.group(3).encode().decode("unicode_escape").encode("latin-1").decode("utf-8")
        if len(result) != 1:
            continue
        second = m.group(2)
        if second.startswith("dead_"):
            if second[5:] == m.group(1):
                pairs.setdefault((m.group(1), "double"), ord(result))
            continue
        key = meaning(second, syms)
        if key is None or key[0] != "char":
            continue
        pairs.setdefault((m.group(1), key[1]), ord(result))
    return pairs


def write_compose(out, deads, pairs):
    order = sorted(deads)
    with open(os.path.join(out, "compose.zig"), "w", encoding="utf-8") as f:
        f.write("//! The dead keys the shipped layouts have, and what each composes.\n//!\n")
        f.write("//! Generated by tools/mkkeymaps.py from libX11 1.8.14's\n")
        f.write("//! nls/en_US.UTF-8/Compose.pre, the two-key sequences that begin with one\n")
        f.write("//! of these. Do not edit.\n\n")
        f.write("/// A key that types nothing itself and changes the character after it.\n")
        f.write("pub const Dead = enum(u8) {\n    none = 0,\n")
        for d in order:
            f.write("    %s,\n" % d)
        f.write("};\n\n")
        f.write("/// A dead key, the character typed after it, and what the two make.\n")
        f.write("pub const Composition = struct { dead: Dead, after: u21, makes: u21 };\n\n")
        f.write("pub const compositions = [_]Composition{\n")
        for (d, after), makes in sorted(pairs.items(), key=lambda p: (p[0][0], str(p[0][1]))):
            if after == "double":
                continue
            f.write("    .{ .dead = .%s, .after = 0x%X, .makes = 0x%X }, // %s\n" % (d, after, makes, chr(makes)))
        f.write("};\n\n")
        f.write("/// What a dead key types when the same dead key follows it, or 0 for\n")
        f.write("/// nothing: the accent on its own.\n")
        f.write("pub fn doubled(dead: Dead) u21 {\n    return switch (dead) {\n")
        for d in order:
            f.write("        .%s => 0x%X,\n" % (d, pairs.get((d, "double"), pairs.get((d, 0x20), 0))))
        f.write("        .none => 0,\n    };\n}\n")


def main():
    xkb, keysymdef, compose_pre, out = sys.argv[1:5]
    syms = keysyms(keysymdef)
    symbols = Symbols(xkb, syms)
    titles = names(xkb)
    deads = set()
    for config, layout, variant, tag in LAYOUTS:
        keys = {}
        symbols.resolve("%s(%s)" % (layout, variant) if variant else layout, keys)
        write_layout(out, config, layout, variant, tag, keys, syms, titles[(layout, variant)], deads)
    write_compose(out, deads, compose(compose_pre, syms, deads))
    with open(os.path.join(out, "shipped.zig"), "w", encoding="utf-8") as f:
        f.write("//! Every layout shipped, by the name `input.keymap` holds. Generated by\n")
        f.write("//! tools/mkkeymaps.py. Do not edit.\n\n")
        f.write("pub const list = .{\n")
        for config, _, _, _ in sorted(LAYOUTS, key=lambda e: titles[(e[1], e[2])]):
            f.write('    .{ "%s", @import("%s.zig").layout },\n' % (config, config))
        f.write("};\n")


main()
