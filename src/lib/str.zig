//! String helpers, shared by everything.
//!
//! Each of these existed three or four times over before this file did, once
//! per tool that needed it. A shared copy is not just less code: it is one
//! place for the edge cases to be right.
//!
//! In `lib` rather than with the rest of userspace because it is pure
//! computation. Formatting a number is the same work in a kernel, in a toolkit
//! drawing a file size, and in a terminal answering a cursor position report,
//! and each of those had written it out again for want of somewhere to reach.

const std = @import("std");

/// Whether `text` begins with `prefix`. Shorter than the prefix is not.
/// Whether two strings say the same thing, folded for case.
///
/// Whether `a` sorts before `b`, folded for case.
///
/// Leading decimal digits as a number. Stops at the first non-digit rather
/// than failing, because every caller is reading a field it already trusts.
/// Whether two strings say the same thing, folded for case.
///
/// What a suffix comparison wants, and a name from a volume written on
/// another machine: `README.TXT` and `readme.txt` are one file's name written
/// twice.
pub fn eqlFold(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(a, b);
}

/// Whether `a` sorts before `b`, folded for case.
///
/// What a list of names ordered by name means: somebody looking for "Files"
/// does not care that it was written with a capital.
pub fn before(a: []const u8, b: []const u8) bool {
    return std.ascii.lessThanIgnoreCase(a, b);
}

/// A decimal number, or nothing when the text is not one.
///
/// Nothing rather than zero. "off" and "0" are different answers, and a reader
/// that gives zero for both turns a word it did not understand into an
/// instruction: `backlight off` set the panel to its lowest step. A run of
/// digits too long for the machine's word is not a number either, and this is
/// a thirty-two bit machine.
pub fn unsigned(text: []const u8) ?usize {
    return std.fmt.parseInt(usize, text, 10) catch null;
}

/// A hexadecimal number, or nothing when the text is not one.
///
/// No prefix: these are the fields of a hardware table and of a driver's match
/// line, where a number is written as its digits alone.
pub fn hex(text: []const u8) ?usize {
    return std.fmt.parseInt(usize, text, 16) catch null;
}

/// Whether a byte is part of a word, for the movement and the deletion that
/// step over one. Letters, digits, and the underscore that holds an
/// identifier together; anything above ASCII counts, because the alternative
/// is stopping in the middle of a word written in a language that needs
/// those bytes.
pub fn inWord(c: u8) bool {
    return switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_' => true,
        else => c >= 0x80,
    };
}

/// The start of the word at or before `at`. Runs of separators are crossed
/// first, so a cursor sitting after a space takes the word before it rather
/// than the space.
pub fn wordBefore(text: []const u8, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and !inWord(text[i - 1])) i -= 1;
    while (i > 0 and inWord(text[i - 1])) i -= 1;
    return i;
}

/// The end of the word at or after `at`.
pub fn wordAfter(text: []const u8, at: usize) usize {
    var i = @min(at, text.len);
    while (i < text.len and !inWord(text[i])) i += 1;
    while (i < text.len and inWord(text[i])) i += 1;
    return i;
}

/// The start of the field at or before `at`: the same walk with whitespace
/// as the only separator.
///
/// What a command line means by a word. A path is one thing to somebody
/// typing it, and a deletion that stopped at every slash would take four
/// presses to undo one argument.
pub fn fieldBefore(text: []const u8, at: usize) usize {
    var i = @min(at, text.len);
    while (i > 0 and isSpace(text[i - 1])) i -= 1;
    while (i > 0 and !isSpace(text[i - 1])) i -= 1;
    return i;
}

pub fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r';
}

/// Split on runs of whitespace, writing into `words`. Returns how many.
///
/// For text a program wrote, where a word never contains a space. A line a
/// person typed goes through `splitCommand`, which also has quoting.
pub fn splitWords(text: []const u8, into: [][]const u8) usize {
    var it = words(text);
    var count: usize = 0;
    while (count < into.len) : (count += 1) {
        into[count] = it.next() orelse break;
    }
    return count;
}

/// Split a line the way a person wrote it, writing the words into `into`
/// and answering how many there are, or null for a line whose quoting
/// does not close.
///
/// Runs of whitespace separate words. A word may be wrapped in double
/// quotes, and then the whitespace inside it is part of it: a network
/// password may have a space at either end, and a shell with no way to say
/// so is a shell that cannot set one. Inside quotes a backslash makes the
/// next character ordinary, which is the only way to write a quote or a
/// backslash itself; nowhere else is a backslash special.
///
/// The words are cut out of `text` in place, because removing a quote
/// leaves a word shorter than the run it came from and nothing here has a
/// second buffer to put it in. A caller keeping the words is keeping
/// slices of that buffer.
pub fn splitCommand(text: []u8, into: [][]const u8) ?usize {
    var count: usize = 0;
    var at: usize = 0;
    while (count < into.len) {
        while (at < text.len and isSpace(text[at])) at += 1;
        if (at == text.len) break;

        // Written back over the word being read, which is never ahead of
        // it: a quote or an escape removed is a byte the word does not
        // have, so the writing point only ever falls behind the reading
        // point.
        const start = at;
        var put = at;
        var quoted = false;
        while (at < text.len) : (at += 1) {
            const c = text[at];
            if (quoted and c == '\\' and at + 1 < text.len) {
                at += 1;
                text[put] = text[at];
                put += 1;
                continue;
            }
            if (c == '"') {
                quoted = !quoted;
                continue;
            }
            if (!quoted and isSpace(c)) break;
            text[put] = c;
            put += 1;
        }
        // A quote that never closed is a line whose words nobody can know,
        // and guessing at them is how a password reaches the air with half
        // of it missing.
        if (quoted) return null;

        into[count] = text[start..put];
        count += 1;
    }
    return count;
}

/// Iterate lines, without the terminator. A final line with no newline still
/// counts, which is what makes it safe over a truncated read.
/// Split on a single separator byte.
///
/// One iterator rather than one per separator: lines, tab-separated columns and
/// comma-separated lists are the same traversal, and having three near-copies
/// of it was three places for the end-of-input case to differ.
///
/// A trailing separator does not produce a final empty piece, so "a\n" is one
/// line rather than two, which is what every caller here wants and what the
/// alternative kept getting wrong.
pub const Splitter = struct {
    text: []const u8,
    separator: u8,
    pos: usize = 0,

    pub fn next(self: *Splitter) ?[]const u8 {
        if (self.pos >= self.text.len) return null;
        const start = self.pos;
        while (self.pos < self.text.len and self.text[self.pos] != self.separator) self.pos += 1;
        const piece = self.text[start..self.pos];
        if (self.pos < self.text.len) self.pos += 1;
        return piece;
    }
};

pub fn split(text: []const u8, separator: u8) Splitter {
    return .{ .text = text, .separator = separator };
}

pub fn lines(text: []const u8) Splitter {
    return split(text, '\n');
}

/// Tab-separated fields, which is how the kernel returns tabular information:
/// it emits the values and leaves column widths to whoever displays them.
pub fn fields(text: []const u8) Splitter {
    return split(text, '\t');
}

/// Whitespace-separated words, for text people wrote: runs of blanks are
/// one separator and never yield empty words, unlike a single-byte split.
pub const WordSplitter = struct {
    text: []const u8,
    pos: usize = 0,

    pub fn next(self: *WordSplitter) ?[]const u8 {
        while (self.pos < self.text.len and isSpace(self.text[self.pos])) self.pos += 1;
        if (self.pos >= self.text.len) return null;
        const start = self.pos;
        while (self.pos < self.text.len and !isSpace(self.text[self.pos])) self.pos += 1;
        return self.text[start..self.pos];
    }
};

pub fn words(text: []const u8) WordSplitter {
    return .{ .text = text };
}

/// Drop leading and trailing whitespace.
pub fn trim(text: []const u8) []const u8 {
    var rest = text;
    while (rest.len > 0 and isSpace(rest[0])) rest = rest[1..];
    while (rest.len > 0 and isSpace(rest[rest.len - 1])) rest = rest[0 .. rest.len - 1];
    return rest;
}

/// Trim the ends and reduce every internal run of whitespace to one space,
/// rewriting `text` in place and returning the shortened slice.
///
/// A byte only ever moves earlier than it was read from, so the write index
/// stays behind the read index and the two never collide.
pub fn collapseSpaces(text: []u8) []u8 {
    var out: usize = 0;
    var gap = false;
    for (trim(text)) |c| {
        if (isSpace(c)) {
            gap = true;
            continue;
        }
        if (gap and out > 0) {
            text[out] = ' ';
            out += 1;
        }
        gap = false;
        text[out] = c;
        out += 1;
    }
    return text[0..out];
}

/// Strip leading spaces, reporting whether there were any.
///
/// Indentation carries meaning in the kernel's tabular output, an indented
/// row is a volume within the disk above it.
pub fn stripIndent(text: []const u8) struct { text: []const u8, indented: bool } {
    var rest = text;
    while (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
    return .{ .text = rest, .indented = rest.len != text.len };
}

/// Whether `needle` appears in `haystack`, ignoring the difference between
/// upper and lower case.
///
/// What a person typing into a search field means: nobody types the capital
/// in "Files" and expects to be told there is no such program. ASCII only,
/// which is what the names in this system are.
pub fn containsFold(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    var start: usize = 0;
    while (start + needle.len <= haystack.len) : (start += 1) {
        var i: usize = 0;
        while (i < needle.len) : (i += 1) {
            if (std.ascii.toLower(haystack[start + i]) != std.ascii.toLower(needle[i])) break;
        } else return true;
    }
    return false;
}

/// `value` in base ten, written into `buf` and returned as the slice it
/// occupies, or as much of it as fits.
///
/// A number is not text until somebody writes it down, and this is where. The
/// digits come from `std.fmt`, which knows how to make them; what is here is
/// the answer a caller with a fixed buffer wants, which is a slice rather than
/// an error to handle at every use.
pub fn decimal(buf: []u8, value: usize) []const u8 {
    return std.mem.print(buf, "{d}", .{value}) catch buf[0..0];
}

/// Whether a short name is stored upper-cased because FAT had nowhere to record
/// its case.
///
/// A name with any lowercase in it came from a long-name record, which does
/// preserve case, so it is left alone. That is the rule Windows and macOS
/// apply, and it means `README.TXT` on disk reads as `readme.txt` while
/// `MyNotes.md` keeps its shape.
pub fn caseless(text: []const u8) bool {
    for (text) |c| {
        if (c >= 'a' and c <= 'z') return false;
    }
    return true;
}

/// A name written the way it should be read, in place.
///
/// FAT stores a short name upper-cased because the format has nowhere to
/// record case. That is a fact about the medium, not about the file, so the
/// kernel undoes it wherever a name leaves it and nothing downstream has to
/// know the medium was ever involved.
pub fn lowerName(name: []u8) void {
    if (!caseless(name)) return;
    for (name) |*c| c.* = std.ascii.toLower(c.*);
}

/// Building a short string in a fixed buffer.
///
/// For text that goes somewhere other than standard output: a window's status
/// line, a config file, a label. Silently stops at the end of the buffer,
/// because every caller here is composing something whose length it already
/// knows and a truncated label beats a fallible one.
pub const Builder = struct {
    buf: []u8,
    len: usize = 0,
    /// Something written did not fit. A builder truncates rather than
    /// failing, which is right for a line of output and wrong for a path: a
    /// caller that has to know asks here rather than comparing lengths and
    /// guessing.
    cut: bool = false,

    pub fn text(self: *Builder, s: []const u8) void {
        const n = @min(s.len, self.buf.len - self.len);
        if (n < s.len) self.cut = true;
        @memcpy(self.buf[self.len..][0..n], s[0..n]);
        self.len += n;
    }

    pub fn byte(self: *Builder, c: u8) void {
        if (self.len < self.buf.len) {
            self.buf[self.len] = c;
            self.len += 1;
        } else {
            self.cut = true;
        }
    }

    /// Everything numeric goes through here, and a caller composing something
    /// this has no word for uses it directly.
    ///
    /// `std.Io.Writer` renders the digits; what this adds is the builder's own
    /// answer to running out of room, which is to keep what fitted and
    /// remember that the rest did not. A writer that returned an error instead
    /// would put that decision at every call site rather than at the one place
    /// that can act on it.
    pub fn print(self: *Builder, comptime fmt: []const u8, args: anytype) void {
        var writer = std.Io.Writer.fixed(self.buf[self.len..]);
        writer.print(fmt, args) catch {
            self.cut = true;
        };
        self.len += writer.end;
    }

    pub fn number(self: *Builder, value: usize) void {
        self.print("{d}", .{value});
    }

    /// A fixed width of hexadecimal digits, zero-padded. What every
    /// hardware identifier is written as, so it is written once.
    pub fn hex(self: *Builder, value: usize, digits: usize) void {
        self.print("{[value]x:0>[digits]}", .{ .value = value, .digits = digits });
    }

    /// A number and its unit, the pair that always travels together.
    /// A size as a person reads it: three figures and a unit.
    ///
    /// Under a kilobyte it is a plain count, because "34" is a number of
    /// bytes and a unit after it says nothing. Above that, one decimal while
    /// the figure is small enough for it to mean something: the difference
    /// between 4.0M and 4.9M is a decision somebody might make, and the one
    /// between 379K and 380K is not.
    /// A number with its sign, `+7` or `-2`, the way a bonus is written.
    pub fn signed(self: *Builder, value: isize) void {
        self.byte(if (value < 0) '-' else '+');
        self.number(@abs(value));
    }

    /// A number that may be negative, with a sign only when it is.
    pub fn integer(self: *Builder, value: isize) void {
        self.print("{d}", .{value});
    }

    /// A count of hundredths as a number with two places, `5.00`: what a
    /// weight in pounds is kept as, so half a pound is exact.
    pub fn hundredths(self: *Builder, value: usize) void {
        self.print("{d}.{d:0>2}", .{ value / 100, value % 100 });
    }

    pub fn bytes(self: *Builder, value: usize) void {
        const K = 1024;
        if (value < K) return self.number(value);

        const unit: u8 = if (value < K * K) 'K' else if (value < K * K * K) 'M' else 'G';
        const scale: usize = switch (unit) {
            'K' => K,
            'M' => K * K,
            else => K * K * K,
        };

        // Tenths, so the rounding happens once and in one place. In sixty-
        // four bits, because a `usize` here is thirty-two: ten times four
        // hundred and ten mebibytes is past what one holds, and this machine
        // has more memory than that to report.
        const tenths: usize = @intCast(@as(u64, value) * 10 / scale);
        self.number(tenths / 10);
        if (tenths < 1000) {
            self.byte('.');
            self.number(tenths % 10);
        }
        self.byte(unit);
    }

    pub fn quantity(self: *Builder, value: usize, unit: []const u8) void {
        self.number(value);
        self.byte(' ');
        self.text(unit);
    }

    /// A span of time as a person says it: the largest unit that applies
    /// and the ones below it, and never a leading "0h".
    ///
    /// Here rather than in each caller because uptime is shown by the shell,
    /// by the monitor and by a command, and three spellings of the same
    /// number is three chances for two of them to disagree.
    pub fn duration(self: *Builder, seconds: usize) void {
        const hours = seconds / 3600;
        const minutes = (seconds % 3600) / 60;

        if (hours > 0) {
            self.number(hours);
            self.text("h ");
        }
        if (hours > 0 or minutes > 0) {
            self.number(minutes);
            self.text("m ");
        }
        self.number(seconds % 60);
        self.byte('s');
    }

    /// Hand the unused tail to something that formats for itself, and take up
    /// however much of it was used. For a value whose shape belongs to whoever
    /// holds it rather than to this.
    pub fn delegate(self: *Builder, f: *const fn (*std.Io.Writer) void) void {
        var stream = std.Io.Writer.fixed(self.buf[self.len..]);
        f(&stream);
        self.len += stream.end;
    }

    /// Whether everything written fits. A caller building a path asks
    /// this: a path cut short names something else.
    pub fn whole(self: *const Builder) bool {
        return !self.cut;
    }

    pub fn done(self: *const Builder) []const u8 {
        return self.buf[0..self.len];
    }
};

test "a size larger than a tenth of the address space still reads as itself" {
    var buf: [32]u8 = undefined;

    // Half a gibibyte, which is what this machine has: ten times it is past
    // what thirty-two bits hold.
    var half = Builder{ .buf = &buf };
    half.bytes(512 * 1024 * 1024);
    try std.testing.expectEqualStrings("512M", half.done());

    var three = Builder{ .buf = &buf };
    three.bytes(3 * 1024 * 1024 * 1024 / 2);
    try std.testing.expectEqualStrings("1.5G", three.done());

    // And the sizes below it read as they always did.
    var small = Builder{ .buf = &buf };
    small.bytes(1536);
    try std.testing.expectEqualStrings("1.5K", small.done());
    var tiny = Builder{ .buf = &buf };
    tiny.bytes(999);
    try std.testing.expectEqualStrings("999", tiny.done());
}

test "hex reads both cases, and anything else is not a number" {
    try std.testing.expectEqual(@as(?usize, 0x8086), hex("8086"));
    try std.testing.expectEqual(@as(?usize, 0x100e), hex("100e"));
    try std.testing.expectEqual(@as(?usize, 0x100E), hex("100E"));
    try std.testing.expectEqual(@as(?usize, null), hex("1f:extra"));
    try std.testing.expectEqual(@as(?usize, null), hex(""));
    try std.testing.expectEqual(@as(?usize, null), hex("zz"));
}

test "a word that is not a number reads as none rather than as zero" {
    try std.testing.expectEqual(@as(?usize, 0), unsigned("0"));
    try std.testing.expectEqual(@as(?usize, 42), unsigned("42"));

    // The distinction the whole thing is for: `backlight off` asks for
    // something this cannot answer, and zero is an answer.
    try std.testing.expectEqual(@as(?usize, null), unsigned("off"));
    try std.testing.expectEqual(@as(?usize, null), unsigned(""));
    try std.testing.expectEqual(@as(?usize, null), unsigned("12abc"));
    try std.testing.expectEqual(@as(?usize, null), unsigned("-1"));

    // Too long for the machine's word is not a number either. This one is
    // twenty digits, which no thirty-two bit and no sixty-four bit usize
    // holds, so the answer is the same on the host as on the target.
    try std.testing.expectEqual(@as(?usize, null), unsigned("99999999999999999999"));
}

test "collapseSpaces trims the ends and reduces every internal run to one" {
    // A CPUID brand string, which pads a run before the clock speed.
    var brand = "Intel(R) Celeron(R) M processor          900MHz".*;
    try std.testing.expectEqualStrings(
        "Intel(R) Celeron(R) M processor 900MHz",
        collapseSpaces(&brand),
    );

    var padded = "   spaced   out   ".*;
    try std.testing.expectEqualStrings("spaced out", collapseSpaces(&padded));

    var tabs = "a\t\t b".*;
    try std.testing.expectEqualStrings("a b", collapseSpaces(&tabs));

    var blank = "     ".*;
    try std.testing.expectEqualStrings("", collapseSpaces(&blank));

    var single = "x".*;
    try std.testing.expectEqualStrings("x", collapseSpaces(&single));
}

test "a number becomes its digits, and a buffer too small gives none" {
    var buf: [24]u8 = undefined;
    try std.testing.expectEqualStrings("0", decimal(&buf, 0));
    try std.testing.expectEqualStrings("255", decimal(&buf, 255));

    // Nothing rather than the first few: half a number reads as a different
    // number, where half a label still reads as the label.
    var tiny: [2]u8 = undefined;
    try std.testing.expectEqualStrings("", decimal(&tiny, 12345));
}

test "the builder writes hardware identifiers at a fixed width" {
    var buf: [16]u8 = @splat(0);
    var text = Builder{ .buf = &buf };
    text.hex(0x8086, 4);
    text.byte(':');
    text.hex(0x2668, 4);
    try std.testing.expectEqualStrings("8086:2668", text.done());

    var short: [8]u8 = @splat(0);
    var padded = Builder{ .buf = &short };
    padded.hex(0x0C, 2);
    try std.testing.expectEqualStrings("0c", padded.done());
}

/// How many leading characters of `text` are in `set`.
///
/// The first half of tokenising: a run of separators to step over. Named
/// for what C calls it, because the callers that want it are C's.
pub fn spanOfAny(text: []const u8, set: []const u8) usize {
    var n: usize = 0;
    while (n < text.len and hasByte(set, text[n])) n += 1;
    return n;
}

/// How many leading characters of `text` are *not* in `set`, which is the
/// other half: the token itself.
pub fn spanUntilAny(text: []const u8, set: []const u8) usize {
    var n: usize = 0;
    while (n < text.len and !hasByte(set, text[n])) n += 1;
    return n;
}

/// Where the first character of `text` that is in `set` sits.
pub fn indexOfAny(text: []const u8, set: []const u8) ?usize {
    const at = spanUntilAny(text, set);
    return if (at == text.len) null else at;
}

/// Whether a set of characters holds one. Distinct from `contains`,
/// which asks the same about a substring.
pub fn hasByte(set: []const u8, byte: u8) bool {
    for (set) |c| {
        if (c == byte) return true;
    }
    return false;
}

/// The longest leading part of `text` that reads as a number, in the
/// shape C accepts: a sign, digits with at most one point among them,
/// and an exponent that must itself have digits to be part of it.
///
/// Length rather than a value, because the caller wants both: the number
/// to parse and where it stopped, and finding the end twice would be two
/// answers to one question.
pub fn numberSpan(text: []const u8) usize {
    var at: usize = 0;
    if (at < text.len and (text[at] == '+' or text[at] == '-')) at += 1;

    var digits: usize = 0;
    while (at < text.len and isDigit(text[at])) : (at += 1) digits += 1;

    if (at < text.len and text[at] == '.') {
        at += 1;
        while (at < text.len and isDigit(text[at])) : (at += 1) digits += 1;
    }
    // No digits at all is not a number, whatever else was there.
    if (digits == 0) return 0;

    // An exponent counts only if it has digits of its own; `1e` is the
    // number one followed by a letter.
    if (at < text.len and (text[at] == 'e' or text[at] == 'E')) {
        var after = at + 1;
        if (after < text.len and (text[after] == '+' or text[after] == '-')) after += 1;

        var exponent_digits: usize = 0;
        while (after < text.len and isDigit(text[after])) : (after += 1) exponent_digits += 1;
        if (exponent_digits > 0) at = after;
    }
    return at;
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

test "a run of characters is measured from a set, either way round" {
    try std.testing.expectEqual(@as(usize, 3), spanOfAny("aabxyz", "ab"));
    try std.testing.expectEqual(@as(usize, 0), spanOfAny("xyz", "ab"));
    try std.testing.expectEqual(@as(usize, 0), spanOfAny("", "ab"));
    try std.testing.expectEqual(@as(usize, 6), spanOfAny("aabbaa", "ab"));

    try std.testing.expectEqual(@as(usize, 3), spanUntilAny("xyzab", "ab"));
    try std.testing.expectEqual(@as(usize, 0), spanUntilAny("ab", "ab"));
    try std.testing.expectEqual(@as(usize, 5), spanUntilAny("xyzuv", "ab"));

    try std.testing.expectEqual(@as(usize, 3), indexOfAny("xyzab", "ab").?);
    try std.testing.expect(indexOfAny("xyz", "ab") == null);
    // An empty set matches nothing, so nothing is ever found in it.
    try std.testing.expect(indexOfAny("xyz", "") == null);
}

test "the leading number is measured in the shape C accepts" {
    try std.testing.expectEqual(@as(usize, 3), numberSpan("123"));
    try std.testing.expectEqual(@as(usize, 4), numberSpan("-123abc"));
    try std.testing.expectEqual(@as(usize, 5), numberSpan("3.125"));
    try std.testing.expectEqual(@as(usize, 2), numberSpan(".5"));
    try std.testing.expectEqual(@as(usize, 2), numberSpan("5."));
    try std.testing.expectEqual(@as(usize, 6), numberSpan("1.5e10"));
    try std.testing.expectEqual(@as(usize, 7), numberSpan("1.5e-10"));
    try std.testing.expectEqual(@as(usize, 8), numberSpan("+1.5E+10x"));

    // An exponent with no digits is not part of the number.
    try std.testing.expectEqual(@as(usize, 1), numberSpan("1e"));
    try std.testing.expectEqual(@as(usize, 1), numberSpan("1e+"));
    try std.testing.expectEqual(@as(usize, 3), numberSpan("1.5e"));

    // Nothing that is not a number is one.
    try std.testing.expectEqual(@as(usize, 0), numberSpan(""));
    try std.testing.expectEqual(@as(usize, 0), numberSpan("abc"));
    try std.testing.expectEqual(@as(usize, 0), numberSpan("-"));
    try std.testing.expectEqual(@as(usize, 0), numberSpan("."));
    try std.testing.expectEqual(@as(usize, 0), numberSpan("+.e5"));
}

test "a duration reads as a person says it" {
    var buf: [32]u8 = undefined;
    const cases = [_]struct { seconds: usize, text: []const u8 }{
        .{ .seconds = 0, .text = "0s" },
        .{ .seconds = 31, .text = "31s" },
        .{ .seconds = 60, .text = "1m 0s" },
        .{ .seconds = 3599, .text = "59m 59s" },
        .{ .seconds = 3600, .text = "1h 0m 0s" },
        .{ .seconds = 3661, .text = "1h 1m 1s" },
        .{ .seconds = 90061, .text = "25h 1m 1s" },
    };
    for (cases) |case| {
        var built = Builder{ .buf = &buf };
        built.duration(case.seconds);
        try @import("std").testing.expectEqualStrings(case.text, built.done());
    }
}

test "a search matches whatever case it was typed in" {
    const expect = @import("std").testing.expect;
    try expect(containsFold("Files", "fil"));
    try expect(containsFold("Files", "FIL"));
    try expect(containsFold("Files", "iles"));
    try expect(containsFold("eeefetch", "fetch"));
    // Nothing typed matches everything, which is what an empty field means.
    try expect(containsFold("Files", ""));

    try expect(!containsFold("Files", "x"));
    try expect(!containsFold("Files", "filesystem"));
    try expect(!containsFold("", "a"));
}

test "a size reads as three digits and a unit" {
    var buf: [16]u8 = undefined;

    const cases = [_]struct { value: usize, said: []const u8 }{
        // Bytes are a count, not a measurement with a unit.
        .{ .value = 0, .said = "0" },
        .{ .value = 34, .said = "34" },
        .{ .value = 999, .said = "999" },
        // Small figures carry a decimal, because it says something.
        .{ .value = 1024, .said = "1.0K" },
        .{ .value = 1024 * 34, .said = "34.0K" },
        .{ .value = 1024 * 1024, .said = "1.0M" },
        .{ .value = 1024 * 1024 * 1024 * 3, .said = "3.0G" },
        // Three figures do not.
        .{ .value = 1024 * 379, .said = "379K" },
        .{ .value = 1024 * 1024 * 511, .said = "511M" },
    };

    for (cases) |case| {
        var line = Builder{ .buf = &buf };
        line.bytes(case.value);
        try std.testing.expectEqualStrings(case.said, line.done());
    }

    // Rounded down rather than up: a file said to be 2M that is not yet 2M is
    // a listing that cannot be trusted about the ones that are.
    var line = Builder{ .buf = &buf };
    line.bytes(1024 * 1024 * 2 - 1);
    try std.testing.expectEqualStrings("1.9M", line.done());
}

test "names sort by what they say, not by their capitals" {
    try std.testing.expect(std.ascii.lessThanIgnoreCase("apple", "banana"));
    try std.testing.expect(!std.ascii.lessThanIgnoreCase("banana", "apple"));

    // Case is not part of the order.
    try std.testing.expect(std.ascii.lessThanIgnoreCase("Apple", "banana"));
    try std.testing.expect(std.ascii.lessThanIgnoreCase("apple", "Banana"));
    try std.testing.expect(!std.ascii.lessThanIgnoreCase("Banana", "apple"));

    // A prefix comes before what extends it, and nothing comes before itself.
    try std.testing.expect(std.ascii.lessThanIgnoreCase("file", "files"));
    try std.testing.expect(!std.ascii.lessThanIgnoreCase("files", "file"));
    try std.testing.expect(!std.ascii.lessThanIgnoreCase("file", "file"));
    try std.testing.expect(!std.ascii.lessThanIgnoreCase("File", "file"));

    // Nothing sorts before something.
    try std.testing.expect(std.ascii.lessThanIgnoreCase("", "a"));
    try std.testing.expect(!std.ascii.lessThanIgnoreCase("a", ""));
}

test "a word is what somebody means by one" {
    try std.testing.expect(inWord('a'));
    try std.testing.expect(inWord('Z'));
    try std.testing.expect(inWord('7'));
    try std.testing.expect(inWord('_'));
    // Anything above ASCII is part of a word, or a deletion would stop in the
    // middle of one written in a language that needs those bytes.
    try std.testing.expect(inWord(0xC3));

    try std.testing.expect(!inWord(' '));
    try std.testing.expect(!inWord('-'));
    try std.testing.expect(!inWord('/'));
    try std.testing.expect(!inWord('.'));
}

test "a bonus carries its sign, a total only a minus, and hundredths two places" {
    var buf: [32]u8 = undefined;
    var line = Builder{ .buf = &buf };
    line.signed(7);
    line.byte(' ');
    line.signed(-2);
    line.byte(' ');
    line.signed(0);
    try std.testing.expectEqualStrings("+7 -2 +0", line.done());

    line = Builder{ .buf = &buf };
    line.integer(-3);
    line.byte(' ');
    line.integer(18);
    try std.testing.expectEqualStrings("-3 18", line.done());

    line = Builder{ .buf = &buf };
    line.hundredths(500);
    line.byte(' ');
    line.hundredths(1005);
    line.byte(' ');
    line.hundredths(7);
    try std.testing.expectEqualStrings("5.00 10.05 0.07", line.done());
}

test "the word before the cursor crosses what is between them first" {
    const line = "the quick brown fox";

    // From the end of a word: back to the start of that word.
    try std.testing.expectEqual(@as(usize, 16), wordBefore(line, line.len));
    // From just after a space: past the space, to the word before it.
    try std.testing.expectEqual(@as(usize, 10), wordBefore(line, 16));
    // From the very start there is nowhere to go.
    try std.testing.expectEqual(@as(usize, 0), wordBefore(line, 0));
    // From the middle of a word: to that word's start.
    try std.testing.expectEqual(@as(usize, 4), wordBefore(line, 7));

    // Trailing separators are crossed before the word is.
    try std.testing.expectEqual(@as(usize, 0), wordBefore("one   ", 6));
}

test "a quoted word keeps its spaces, and an unclosed quote is refused" {
    var into: [8][]const u8 = undefined;

    // A network password may have a space at either end. A shell with no
    // way to say so cannot set one, and the settings file can carry it.
    var spaced = "cfg set net.if1_psk \"  two words  \"".*;
    const count = splitCommand(&spaced, &into).?;
    try std.testing.expectEqual(@as(usize, 4), count);
    try std.testing.expectEqualStrings("cfg", into[0]);
    try std.testing.expectEqualStrings("net.if1_psk", into[2]);
    try std.testing.expectEqualStrings("  two words  ", into[3]);

    // A quote and a backslash are written with a backslash, and only
    // inside quotes is a backslash anything but a character.
    var escaped = "a \"say \\\"hi\\\" \\\\\" c:\\path".*;
    const escaped_count = splitCommand(&escaped, &into).?;
    try std.testing.expectEqual(@as(usize, 3), escaped_count);
    try std.testing.expectEqualStrings("say \"hi\" \\", into[1]);
    try std.testing.expectEqualStrings("c:\\path", into[2]);

    // Quoting can start and stop inside one word.
    var joined = "one\" two \"three".*;
    try std.testing.expectEqual(@as(usize, 1), splitCommand(&joined, &into).?);
    try std.testing.expectEqualStrings("one two three", into[0]);

    // An empty word is a word: it is how a setting is cleared.
    var empty = "cfg set net.if1_psk \"\"".*;
    try std.testing.expectEqual(@as(usize, 4), splitCommand(&empty, &into).?);
    try std.testing.expectEqualStrings("", into[3]);

    // A quote that never closes is a line whose words nobody can know.
    var unclosed = "cfg set net.if1_psk \"half a".*;
    try std.testing.expectEqual(@as(?usize, null), splitCommand(&unclosed, &into));

    // Nothing, and only blanks, are no words rather than an error.
    var blanks = "   ".*;
    try std.testing.expectEqual(@as(usize, 0), splitCommand(&blanks, &into).?);
}

test "the word after the cursor runs to the end of it" {
    const line = "the quick brown";
    try std.testing.expectEqual(@as(usize, 3), wordAfter(line, 0));
    // From the space: over it and through the word after.
    try std.testing.expectEqual(@as(usize, 9), wordAfter(line, 3));
    try std.testing.expectEqual(line.len, wordAfter(line, line.len));
    try std.testing.expectEqual(line.len, wordAfter(line, 10));
}

test "a field is what a command line means by a word" {
    // A path is one thing to somebody typing it, so the whole of it goes.
    const line = "cat /home/user/notes.txt";
    try std.testing.expectEqual(@as(usize, 4), fieldBefore(line, line.len));
    try std.testing.expectEqual(@as(usize, 0), fieldBefore(line, 3));

    // Which is where it differs from the prose rule, that stops at the dot.
    try std.testing.expect(wordBefore(line, line.len) > fieldBefore(line, line.len));

    // Trailing spaces are crossed first, like the other one.
    try std.testing.expectEqual(@as(usize, 0), fieldBefore("one   ", 6));
    try std.testing.expectEqual(@as(usize, 0), fieldBefore("", 0));
}

/// A short name kept by value: the bytes and how many of them are real, so
/// the struct holding one stays copyable and nothing dangles.
///
/// The length and which characters a name may hold are the caller's. A
/// driver's name and an audio port's are both names of this shape and
/// differ only in those two things, which is why neither owns the shape.
/// A network name is not one of these: it carries whatever bytes an access
/// point advertises, including none.
pub fn Name(comptime max: usize, comptime allows: fn (u8) bool) type {
    return struct {
        const Self = @This();

        text: [MAX]u8 = @splat(0),
        len: u8 = 0,

        pub const MAX = max;

        /// The name, or null when it is empty, too long, or holds a
        /// character this kind of name does not: a typo is better refused
        /// than stored.
        pub fn of(name: []const u8) ?Self {
            if (name.len == 0 or name.len > MAX) return null;
            for (name) |c| {
                if (!allows(c)) return null;
            }
            var out = Self{ .len = @intCast(name.len) };
            @memcpy(out.text[0..name.len], name);
            return out;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.text[0..@min(self.len, MAX)];
        }

        pub fn isEmpty(self: *const Self) bool {
            return self.len == 0;
        }

        pub fn is(self: *const Self, other: []const u8) bool {
            return std.mem.eql(u8, self.slice(), other);
        }

        pub fn eql(self: Self, other: Self) bool {
            return std.mem.eql(u8, self.slice(), other.slice());
        }
    };
}

test "a name is kept whole, and one that does not fit the rules is refused" {
    const Word = Name(4, struct {
        fn allows(c: u8) bool {
            return c >= 'a' and c <= 'z';
        }
    }.allows);

    const kept = Word.of("abcd").?;
    try std.testing.expectEqualStrings("abcd", kept.slice());
    try std.testing.expect(kept.is("abcd"));
    try std.testing.expect(!kept.is("abc"));
    try std.testing.expect(kept.eql(Word.of("abcd").?));
    try std.testing.expect(!kept.eql(Word.of("abc").?));

    try std.testing.expectEqual(@as(?Word, null), Word.of(""));
    try std.testing.expectEqual(@as(?Word, null), Word.of("abcde"));
    try std.testing.expectEqual(@as(?Word, null), Word.of("ab1"));

    // A name nothing has written is empty and answers to nothing.
    const none = Word{};
    try std.testing.expect(none.isEmpty());
    try std.testing.expectEqualStrings("", none.slice());
}

/// The code point one whole UTF-8 sequence encodes.
///
/// `bytes` is exactly the sequence: as many bytes as
/// `std.unicode.utf8ByteSequenceLength` said its first byte leads, one to
/// four. A continuation byte that is not one, an overlong form, a surrogate
/// half and a value past U+10FFFF are malformed.
pub fn codepoint(bytes: []const u8) error{Malformed}!u21 {
    return switch (bytes.len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*) catch error.Malformed,
        3 => std.unicode.utf8Decode3(bytes[0..3].*) catch error.Malformed,
        4 => std.unicode.utf8Decode4(bytes[0..4].*) catch error.Malformed,
        else => unreachable,
    };
}

test "a code point is read from a sequence of each length, and a malformed one is refused" {
    try std.testing.expectEqual(@as(u21, 'a'), try codepoint("a"));
    try std.testing.expectEqual(@as(u21, 0xE9), try codepoint("\xC3\xA9"));
    try std.testing.expectEqual(@as(u21, 0x2500), try codepoint("\xE2\x94\x80"));
    try std.testing.expectEqual(@as(u21, 0x1F600), try codepoint("\xF0\x9F\x98\x80"));
    try std.testing.expectError(error.Malformed, codepoint("\xC3A"));
    try std.testing.expectError(error.Malformed, codepoint("\xE0\x80\x80"));
    try std.testing.expectError(error.Malformed, codepoint("\xED\xA0\x80"));
    try std.testing.expectError(error.Malformed, codepoint("\xF4\x90\x80\x80"));
}

/// `piece` written `times` over, at compile time: what a test wants when it
/// needs a name exactly as long as a limit allows, or one past it.
pub inline fn repeat(comptime piece: []const u8, comptime times: usize) [piece.len * times]u8 {
    comptime {
        var out: [piece.len * times]u8 = undefined;
        for (0..times) |i| @memcpy(out[i * piece.len ..][0..piece.len], piece);
        return out;
    }
}
