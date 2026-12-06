//! Drawing onto a 32-bit surface.
//!
//! The bottom of `libeui`: a surface, a clip rectangle, and the handful of
//! primitives everything else is built from. It knows nothing about windows,
//! events or the compositor, which is what lets the compositor and an
//! application draw with the same code into different memory.
//!
//! XRGB8888 only, and the sixteen-ish colours the panel shows without
//! dithering. The 701's panel is 6-bit plus frame-rate control, so a gradient
//! is a shimmer; flat colour on exact levels is both cheaper and better
//! looking (design/10-gui.md §2).

const std = @import("std");
const fontlib = @import("lib").font;
const icons = @import("icon.zig");
const theme = @import("theme.zig");
const packed_bits = @import("lib").bitmap;

pub const Color = theme.Color;

/// The interface face. Proportional on purpose: a fixed grid is what a
/// terminal needs and what a button label should not look like.
pub const Font = fontlib.Font;

/// The faces, which are not linked into a program: they are read from one
/// file into one segment, and every window that draws points at the same
/// glyphs. `use` is what points them there, and the window manager's reply is
/// where the bytes come from.
///
/// Undefined until then on purpose. A program that draws before it has a
/// window has nowhere to draw either, and faulting is a better answer than
/// text nobody can see.
var faces: fontlib.pack.Faces = undefined;

/// Interface text: proportional, because everything but a terminal reads
/// better that way at this size.
pub var ui_font: *const Font = undefined;
/// The same family at sixteen pixels, for what is set large: a name at the
/// top of a sheet, a figure on a tile. A larger drawing of the same letters,
/// not the small ones doubled, which on this panel reads as blocks rather than
/// as type. Two sizes are the whole scale: `text` for everything read, and
/// `title` for what is set large; a section's heading is `eui.heading`, words
/// at text size with a rule under them.
pub var title_font: *const Font = undefined;

/// Where columns have to line up. The interface family's own fixed-advance
/// face, so a shell and a button label speak in one voice; the console keeps
/// Spleen, which was drawn for a framebuffer console and stays there.
pub var mono_font: *const Font = undefined;

/// Point the toolkit at the faces in `bytes`, which stay mapped for as long
/// as anything draws. False for anything that is not a font pack, which is a
/// program that must not go on to draw.
pub fn use(bytes: []const u8) bool {
    faces = fontlib.pack.read(bytes) orelse return false;
    point();
    return true;
}

/// Point at the faces linked into this binary rather than at a pack.
///
/// For a test that needs a face's metrics and has no window manager to get
/// them from. Nothing in the system calls it: a program takes its faces from
/// the manager, and referencing the tables anywhere a program reaches is what
/// would put fifty kilobytes of glyphs back into every binary.
pub fn useLinked() void {
    faces = .{ fontlib.ark_ui_12, fontlib.ark_ui_16, fontlib.ark_mono_12 };
    point();
}

fn point() void {
    ui_font = &faces[@backingInt(fontlib.pack.Face.ui)];
    title_font = &faces[@backingInt(fontlib.pack.Face.title)];
    mono_font = &faces[@backingInt(fontlib.pack.Face.mono)];

    const band = ui_font.inkBand('H') orelse
        fontlib.Band{ .top = 0, .bottom = ui_font.height - 1 };
    cap_middle = @intCast(@divTrunc(band.twiceMiddle() + 1, 2));
}

/// Half way down a capital letter, in rows of the face. Set with the faces.
var cap_middle: i32 = 0;

/// Walking a string as characters rather than bytes. Lives in `lib` because
/// the font's own measuring needs it and the kernel's console draws from the
/// same faces.
pub const Codepoints = fontlib.Codepoints;
pub const codepoints = fontlib.codepoints;

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    w: i32 = 0,
    h: i32 = 0,

    pub fn right(self: Rect) i32 {
        return self.x + self.w;
    }

    pub fn bottom(self: Rect) i32 {
        return self.y + self.h;
    }

    pub fn isEmpty(self: Rect) bool {
        return self.w <= 0 or self.h <= 0;
    }

    pub fn contains(self: Rect, px: i32, py: i32) bool {
        return px >= self.x and px < self.right() and py >= self.y and py < self.bottom();
    }

    /// The overlap of two rectangles, empty if they do not touch.
    pub fn intersect(self: Rect, other: Rect) Rect {
        const x0 = @max(self.x, other.x);
        const y0 = @max(self.y, other.y);
        const x1 = @min(self.right(), other.right());
        const y1 = @min(self.bottom(), other.bottom());
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    /// The smallest rectangle containing both. Used to merge damage.
    pub fn unite(self: Rect, other: Rect) Rect {
        if (self.isEmpty()) return other;
        if (other.isEmpty()) return self;

        const x0 = @min(self.x, other.x);
        const y0 = @min(self.y, other.y);
        const x1 = @max(self.right(), other.right());
        const y1 = @max(self.bottom(), other.bottom());
        return .{ .x = x0, .y = y0, .w = x1 - x0, .h = y1 - y0 };
    }

    pub fn inset(self: Rect, by: i32) Rect {
        return .{ .x = self.x + by, .y = self.y + by, .w = self.w - 2 * by, .h = self.h - 2 * by };
    }
};

/// How many bytes a surface of this shape occupies, or null for one that
/// cannot exist: nothing wide or tall, a stride shorter than a row, or a size
/// past what a length can say.
///
/// Pure, and the whole of what a compositor checks before it reads a pixel
/// from memory a client described: the shape is the client's word and the
/// segment's size is the kernel's, and this is where the two are compared.
///
/// Thirty-two bits regardless of the host, because that is the width of a
/// segment's size on the machine this runs on, and a check that passed on a
/// wider host and failed on the target would be no check.
pub fn spanBytes(width: u16, height: u16, stride: u16) ?u32 {
    if (width == 0 or height == 0 or stride < width) return null;
    const rows = std.math.mul(u32, stride, height) catch return null;
    return std.math.mul(u32, rows, @sizeOf(u32)) catch null;
}

/// Somewhere to draw: pixels, geometry, and the region drawing is confined to.
///
/// The clip travels with the surface rather than being passed to every call,
/// because a widget draws a dozen primitives and every one of them must be
/// confined to the same place. Forgetting once is a widget that paints over
/// its neighbour.
/// Which corners of a rectangle are rounded.
///
/// Named one at a time rather than as a single radius, because what joins
/// two controls into one shape is the corners between them staying square.
pub const Corners = packed struct(u4) {
    top_left: bool = false,
    top_right: bool = false,
    bottom_left: bool = false,
    bottom_right: bool = false,

    pub const square: Corners = .{};
    pub const all: Corners = .{
        .top_left = true,
        .top_right = true,
        .bottom_left = true,
        .bottom_right = true,
    };
    /// The leading pair, for the first of a joined row.
    pub const leading: Corners = .{ .top_left = true, .bottom_left = true };
    /// The trailing pair, for the last of one.
    pub const trailing: Corners = .{ .top_right = true, .bottom_right = true };

    pub fn any(self: Corners) bool {
        return @as(u4, @bitCast(self)) != 0;
    }
};

/// How far in a rounded corner's row begins, `dy` rows from the outer edge.
///
/// The quarter circle in whole pixels: a pixel belongs to the shape when its
/// centre is inside the arc, which is the test written in doubled coordinates
/// so it is integers throughout. The radii this is drawn at are single
/// figures, so walking out from the edge costs less than a square root.
pub fn cornerInset(radius: i32, dy: i32) i32 {
    if (radius <= 0 or dy < 0 or dy >= radius) return 0;

    const d = 2 * radius;
    const ky = 2 * dy + 1 - d;

    var x: i32 = 0;
    while (x < radius) : (x += 1) {
        const kx = 2 * x + 1 - d;
        if (kx * kx + ky * ky <= d * d) return x;
    }
    return radius;
}

/// The radius a rectangle can actually carry: never past half of either side,
/// and nothing at all when no corner asked for it.
fn roundingFor(area: Rect, radius: i32, corners: Corners) i32 {
    if (radius <= 0 or !corners.any() or area.w <= 0 or area.h <= 0) return 0;
    return @min(radius, @min(@divTrunc(area.w, 2), @divTrunc(area.h, 2)));
}

/// How many pixels one move carries.
///
/// Thirty-two bytes: two SSE2 stores on the machine this targets, and an
/// unrolled word loop where there is no vector unit. `@memcpy` and `@memset`
/// are not used for this. In `ReleaseSmall` the compiler emits a call to
/// compiler-rt's byte-at-a-time copy, and a pixel moved a byte at a time is
/// four bus transactions where the framebuffer wanted one.
const RUN = 8;
const Run = @Vector(RUN, u32);

/// Copy `count` pixels. The two ends do not overlap.
fn copyRun(to: [*]Color, from: [*]const Color, count: usize) void {
    var i: usize = 0;
    while (i + RUN <= count) : (i += RUN) {
        const chunk: Run = @bitCast(from[i..][0..RUN].*);
        to[i..][0..RUN].* = @bitCast(chunk);
    }
    while (i < count) : (i += 1) to[i] = from[i];
}

/// Set `count` pixels to one colour.
fn fillRun(to: [*]Color, count: usize, color: Color) void {
    const wide: Run = @splat(@as(u32, @bitCast(color)));
    var i: usize = 0;
    while (i + RUN <= count) : (i += RUN) to[i..][0..RUN].* = @bitCast(wide);
    while (i < count) : (i += 1) to[i] = color;
}

/// How heavy text is drawn. The faces have one weight; bold is that weight
/// struck twice, a pixel apart, and set a pixel wider per glyph, as
/// terminals embolden a bitmap face that has no bold of its own.
pub const Weight = enum {
    regular,
    bold,

    /// What each glyph takes beyond its advance, in the face's pixels.
    pub fn extra(self: Weight) usize {
        return switch (self) {
            .regular => 0,
            .bold => 1,
        };
    }
};

pub const Surface = struct {
    pixels: [*]Color,
    width: i32,
    height: i32,
    /// Pixels per scanline, which is not the width.
    stride: i32,
    clip: Rect,

    pub fn init(pixels: [*]Color, width: i32, height: i32, stride: i32) Surface {
        return .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .stride = stride,
            .clip = .{ .x = 0, .y = 0, .w = width, .h = height },
        };
    }

    /// A view of the same pixels confined to `area`.
    pub fn clipped(self: Surface, area: Rect) Surface {
        var out = self;
        out.clip = self.clip.intersect(area);
        return out;
    }

    pub fn set(self: Surface, x: i32, y: i32, color: Color) void {
        if (!self.clip.contains(x, y)) return;
        self.pixels[@intCast(y * self.stride + x)] = color;
    }

    /// The colour at a point, or black outside the surface. For anything that
    /// has to put back what it drew over, which without a hardware cursor
    /// plane is how a pointer moves without the screen being redrawn.
    pub fn get(self: Surface, x: i32, y: i32) Color {
        if (x < 0 or y < 0 or x >= self.width or y >= self.height) return .{};
        return self.pixels[@intCast(y * self.stride + x)];
    }

    /// A raised or sunken edge `thickness` wide: `top_left` along the top and
    /// left sides, `bottom_right` along the other two. Swapping the two
    /// colours turns a raised edge into a sunken one.
    pub fn bevel(self: Surface, area: Rect, thickness: i32, top_left: Color, bottom_right: Color) void {
        if (thickness <= 0 or area.w <= 0 or area.h <= 0) return;
        self.fill(.{ .x = area.x, .y = area.y, .w = area.w, .h = thickness }, top_left);
        self.fill(.{ .x = area.x, .y = area.y, .w = thickness, .h = area.h }, top_left);
        self.fill(.{ .x = area.x, .y = area.bottom() - thickness, .w = area.w, .h = thickness }, bottom_right);
        self.fill(.{ .x = area.right() - thickness, .y = area.y, .w = thickness, .h = area.h }, bottom_right);
    }

    /// Fill `area`, rounding the corners `corners` names.
    pub fn fillRounded(self: Surface, area: Rect, radius: i32, corners: Corners, color: Color) void {
        const r = roundingFor(area, radius, corners);
        if (r == 0) return self.fill(area, color);

        // The middle, at full width, and then the two bands the corners eat
        // into, a row at a time.
        self.fill(.{ .x = area.x, .y = area.y + r, .w = area.w, .h = area.h - 2 * r }, color);

        var dy: i32 = 0;
        while (dy < r) : (dy += 1) {
            const cut = cornerInset(r, dy);
            const top_left = if (corners.top_left) cut else 0;
            const top_right = if (corners.top_right) cut else 0;
            self.fill(.{
                .x = area.x + top_left,
                .y = area.y + dy,
                .w = area.w - top_left - top_right,
                .h = 1,
            }, color);

            const low_left = if (corners.bottom_left) cut else 0;
            const low_right = if (corners.bottom_right) cut else 0;
            self.fill(.{
                .x = area.x + low_left,
                .y = area.bottom() - 1 - dy,
                .w = area.w - low_left - low_right,
                .h = 1,
            }, color);
        }
    }

    /// Draw the outline of `area` with the same corners `fillRounded` gives it.
    pub fn frameRounded(self: Surface, area: Rect, radius: i32, corners: Corners, color: Color) void {
        const r = roundingFor(area, radius, corners);
        if (r == 0) return self.frame(area, color);

        // The straight runs, each starting where its corner leaves off.
        const top_left = if (corners.top_left) r else 0;
        const top_right = if (corners.top_right) r else 0;
        const low_left = if (corners.bottom_left) r else 0;
        const low_right = if (corners.bottom_right) r else 0;

        self.fill(.{ .x = area.x + top_left, .y = area.y, .w = area.w - top_left - top_right, .h = 1 }, color);
        self.fill(.{
            .x = area.x + low_left,
            .y = area.bottom() - 1,
            .w = area.w - low_left - low_right,
            .h = 1,
        }, color);
        self.fill(.{ .x = area.x, .y = area.y + top_left, .w = 1, .h = area.h - top_left - low_left }, color);
        self.fill(.{
            .x = area.right() - 1,
            .y = area.y + top_right,
            .w = 1,
            .h = area.h - top_right - low_right,
        }, color);

        // The arcs. Each row runs from its own inset out to where the row
        // above it started, so a corner whose inset falls by more than one
        // pixel a row is still a closed line rather than a dotted one.
        var dy: i32 = 0;
        while (dy < r) : (dy += 1) {
            const cut = cornerInset(r, dy);
            const above = if (dy == 0) r else cornerInset(r, dy - 1);
            const run = @max(above - cut, 1);
            if (corners.top_left) self.fill(.{ .x = area.x + cut, .y = area.y + dy, .w = run, .h = 1 }, color);
            if (corners.top_right) self.fill(.{
                .x = area.right() - cut - run,
                .y = area.y + dy,
                .w = run,
                .h = 1,
            }, color);
            if (corners.bottom_left) self.fill(.{
                .x = area.x + cut,
                .y = area.bottom() - 1 - dy,
                .w = run,
                .h = 1,
            }, color);
            if (corners.bottom_right) self.fill(.{
                .x = area.right() - cut - run,
                .y = area.bottom() - 1 - dy,
                .w = run,
                .h = 1,
            }, color);
        }
    }

    /// Fill what is inside `area` but outside `inner`.
    ///
    /// For anything that puts a picture in a space larger than itself and
    /// owns the ground around it. Clearing the whole space and drawing over
    /// it does the same in two passes, but anything reading the surface in
    /// between sees the clear: on a framebuffer read by a compositor, that
    /// is a black flash across the picture.
    pub fn fillAround(self: Surface, area: Rect, inner: Rect, color: Color) void {
        const kept = area.intersect(inner);
        if (kept.isEmpty()) return self.fill(area, color);

        self.fill(.{ .x = area.x, .y = area.y, .w = area.w, .h = kept.y - area.y }, color);
        self.fill(.{
            .x = area.x,
            .y = kept.bottom(),
            .w = area.w,
            .h = area.bottom() - kept.bottom(),
        }, color);
        self.fill(.{ .x = area.x, .y = kept.y, .w = kept.x - area.x, .h = kept.h }, color);
        self.fill(.{
            .x = kept.right(),
            .y = kept.y,
            .w = area.right() - kept.right(),
            .h = kept.h,
        }, color);
    }

    pub fn fill(self: Surface, area: Rect, color: Color) void {
        const r = self.clip.intersect(area);
        if (r.isEmpty()) return;

        var y = r.y;
        while (y < r.bottom()) : (y += 1) {
            // A row at a time, with no clipping test inside it.
            const row = self.pixels + @as(usize, @intCast(y * self.stride + r.x));
            fillRun(row, @intCast(r.w), color);
        }
    }

    /// Copy a rectangle of `source` onto this surface, `at` being where the
    /// source's origin lands, confined to `limit` and this surface's clip.
    ///
    /// The compositor's whole job, so it is the one path that must not be
    /// written per pixel: every bound is settled before the loops, and each
    /// row is one run.
    pub fn copyFrom(self: Surface, source: Surface, at_x: i32, at_y: i32, limit: Rect) void {
        const target = copyTarget(self, source, at_x, at_y, limit) orelse return;

        var y = target.y;
        while (y < target.bottom()) : (y += 1) {
            const from = source.pixels + @as(usize, @intCast((y - at_y) * source.stride + (target.x - at_x)));
            const to = self.pixels + @as(usize, @intCast(y * self.stride + target.x));
            copyRun(to, from, @intCast(target.w));
        }
    }

    /// Move the pixels of `area` up by `dy` rows, or down where `dy` is
    /// negative. The band uncovered keeps what it held, for the caller to
    /// paint.
    ///
    /// What a scrolling view does instead of drawing every row again: the
    /// rows staying on screen are drawn already, and moving one is a single
    /// run where drawing its text is a glyph at a time. Rows go in the order
    /// that reads each before anything lands on it, so the source is never
    /// overwritten first; a row is never its own neighbour's memory, so each
    /// one is a plain copy.
    pub fn shift(self: Surface, area: Rect, dy: i32) void {
        const target = area.intersect(self.clip);
        if (target.isEmpty() or dy == 0 or @abs(dy) >= target.h) return;

        const width: usize = @intCast(target.w);
        if (dy > 0) {
            var y = target.y;
            while (y < target.bottom() - dy) : (y += 1) self.moveRow(target.x, y + dy, y, width);
        } else {
            var y = target.bottom() - 1;
            while (y >= target.y - dy) : (y -= 1) self.moveRow(target.x, y + dy, y, width);
        }
    }

    fn moveRow(self: Surface, x: i32, from_y: i32, to_y: i32, width: usize) void {
        const from = self.pixels + @as(usize, @intCast(from_y * self.stride + x));
        const to = self.pixels + @as(usize, @intCast(to_y * self.stride + x));
        copyRun(to, from, width);
    }

    /// Where a copy actually lands: the placement clipped by the limit, this
    /// surface's clip, and what the source actually has. Null when nothing
    /// survives. Settling every bound here is what leaves the loops above
    /// with no branches in them.
    fn copyTarget(self: Surface, source: Surface, at_x: i32, at_y: i32, limit: Rect) ?Rect {
        const placed = Rect{ .x = at_x, .y = at_y, .w = source.width, .h = source.height };
        const target = placed.intersect(limit).intersect(self.clip);
        return if (target.isEmpty()) null else target;
    }

    pub fn frame(self: Surface, area: Rect, color: Color) void {
        self.fill(.{ .x = area.x, .y = area.y, .w = area.w, .h = 1 }, color);
        self.fill(.{ .x = area.x, .y = area.bottom() - 1, .w = area.w, .h = 1 }, color);
        self.fill(.{ .x = area.x, .y = area.y, .w = 1, .h = area.h }, color);
        self.fill(.{ .x = area.right() - 1, .y = area.y, .w = 1, .h = area.h }, color);
    }

    /// A border of `width` pixels drawn *inside* `area`, so a window never
    /// changes size by gaining or losing one.
    pub fn borderInset(self: Surface, area: Rect, width: i32, color: Color) void {
        var i: i32 = 0;
        while (i < width) : (i += 1) self.frame(area.inset(i), color);
    }

    /// Draw one glyph with its top-left at (x, y).
    pub fn glyph(self: Surface, x: i32, y: i32, code: u21, color: Color) void {
        self.glyphIn(ui_font, x, y, code, color);
    }

    /// One glyph from a face of the caller's choosing. What a terminal uses,
    /// since a grid needs the monospaced face and everything else does not.
    pub fn glyphIn(self: Surface, face: *const Font, x: i32, y: i32, code: u21, color: Color) void {
        self.glyphScaled(face, x, y, code, color, theme.textScale());
    }

    fn glyphScaled(self: Surface, face: *const Font, x: i32, y: i32, code: u21, color: Color, scale: i32) void {
        const bits = face.glyph(code) orelse face.fallback();
        self.bitmapAt(x, y, bits, face.width, face.height, face.row_bytes, color, scale);
    }

    /// A picture in the icons' format, at their size, through the same
    /// expansion a letter takes.
    pub fn picture(self: Surface, x: i32, y: i32, glyph_bits: icons.Glyph, color: Color) void {
        self.bitmapAt(x, y, glyph_bits, icons.WIDTH, icons.HEIGHT, icons.ROW_BYTES, color, theme.textScale());
    }

    /// A mark: a named icon or a program's own picture.
    pub fn mark(self: Surface, x: i32, y: i32, which: icons.Mark, color: Color) void {
        self.picture(x, y, which.bits(), color);
    }

    pub fn icon(self: Surface, x: i32, y: i32, which: icons.Icon, color: Color) void {
        self.picture(x, y, icons.of(which), color);
    }

    /// A named picture in the middle of `area`: a key, a button, a place on
    /// a bar.
    pub fn iconCentred(self: Surface, area: Rect, which: icons.Icon, color: Color) void {
        const size = iconSize();
        self.icon(area.x + @divTrunc(area.w - size, 2), area.y + @divTrunc(area.h - size, 2), which, color);
    }

    /// The same picture, drawn `times` larger. For a mark that stands for the
    /// machine rather than sitting beside a word.
    pub fn iconLarge(self: Surface, x: i32, y: i32, which: icons.Icon, color: Color, times: i32) void {
        self.bitmapAt(x, y, icons.of(which), icons.WIDTH, icons.HEIGHT, icons.ROW_BYTES, color, theme.textScale() * times);
    }

    pub fn iconLargeSize(times: i32) i32 {
        return iconSize() * times;
    }

    /// How large a picture is drawn, which grows with the letters beside it.
    /// Where a picture goes so it lines up with text drawn at `y`: centred
    /// between the capital height and the baseline, measured from the face.
    pub fn iconTopFor(y: i32) i32 {
        return y + cap_middle * theme.textScale() - @divTrunc(iconSize(), 2);
    }

    pub fn iconSize() i32 {
        return @as(i32, @intCast(icons.WIDTH)) * theme.textScale();
    }

    /// One-bit rows expanded onto the surface. The one place a bitmap becomes
    /// pixels, so a letter and an icon cannot disagree about which bit is the
    /// leftmost.
    pub fn bitmap(
        self: Surface,
        x: i32,
        y: i32,
        bits: []const u8,
        width: usize,
        height: usize,
        row_bytes: usize,
        color: Color,
    ) void {
        self.bitmapAt(x, y, bits, width, height, row_bytes, color, 1);
    }

    /// The same, drawn `times` larger in both directions.
    pub fn bitmapAt(
        self: Surface,
        x: i32,
        y: i32,
        bits: []const u8,
        width: usize,
        height: usize,
        row_bytes: usize,
        color: Color,
        times: i32,
    ) void {
        if (times != 1) {
            // A pixel of the face becomes a square of them. Whole numbers
            // only: the face is a bitmap, and anything that is not a whole
            // number of pixels is a blurred letter.
            //
            // The clip is settled once here, as it is below, and the squares
            // are written rather than asked for one call each: at a
            // magnification that turns this on, every glyph and every
            // picture on the screen comes through here, and a letter
            // scrolled off the edge cost a call per lit pixel to find that
            // out.
            const target = self.clip.intersect(.{
                .x = x,
                .y = y,
                .w = @as(i32, @intCast(width)) * times,
                .h = @as(i32, @intCast(height)) * times,
            });
            if (target.isEmpty()) return;

            // Only the rows and columns of the face that land inside it.
            const first_row = @max(0, @divFloor(target.y - y, times));
            const last_row = @min(@as(i32, @intCast(height)), @divFloor(target.bottom() - 1 - y, times) + 1);
            const first_col = @max(0, @divFloor(target.x - x, times));
            const last_col = @min(@as(i32, @intCast(width)), @divFloor(target.right() - 1 - x, times) + 1);

            var row = first_row;
            while (row < last_row) : (row += 1) {
                const start = @as(usize, @intCast(row)) * row_bytes;
                // Every square in this row of the face spans the same lines.
                const top = @max(target.y, y + row * times);
                const bottom = @min(target.bottom(), y + row * times + times);

                var col = first_col;
                while (col < last_col) : (col += 1) {
                    if (!packed_bits.lit(bits[start..], @intCast(col))) continue;

                    const left = @max(target.x, x + col * times);
                    const right = @min(target.right(), x + col * times + times);
                    var line_y = top;
                    while (line_y < bottom) : (line_y += 1) {
                        const line = self.pixels + @as(usize, @intCast(line_y * self.stride + left));
                        fillRun(line, @intCast(right - left), color);
                    }
                }
            }
            return;
        }

        // The clip is settled once, outside the loops: a terminal paints
        // thousands of glyphs a scroll, and a bounds test per pixel of each
        // was a measurable share of every repaint.
        const target = self.clip.intersect(.{
            .x = x,
            .y = y,
            .w = @intCast(width),
            .h = @intCast(height),
        });
        if (target.isEmpty()) return;

        var row = target.y;
        while (row < target.bottom()) : (row += 1) {
            const start = @as(usize, @intCast(row - y)) * row_bytes;
            const line = self.pixels + @as(usize, @intCast(row * self.stride));

            var col = target.x;
            while (col < target.right()) : (col += 1) {
                if (!packed_bits.lit(bits[start..], @intCast(col - x))) continue;
                line[@intCast(col)] = color;
            }
        }
    }

    pub fn text(self: Surface, x: i32, y: i32, message: []const u8, color: Color) void {
        self.textIn(ui_font, x, y, message, color);
    }

    pub fn textIn(self: Surface, face: *const Font, x: i32, y: i32, message: []const u8, color: Color) void {
        self.textScaled(face, x, y, message, color, theme.textScale());
    }

    /// The one word a window is about, drawn `times` the size of everything
    /// else. There is one face, so a heading is that face magnified by a
    /// whole number: the alternative is a second font in memory to say one
    /// word slightly larger.
    ///
    /// A multiple of the interface's own size rather than an absolute one,
    /// so a heading stays a heading when the whole interface is scaled up.
    /// `message` set large, in the title face at the interface's scale.
    pub fn title(self: Surface, x: i32, y: i32, message: []const u8, color: Color) void {
        self.textScaled(title_font, x, y, message, color, theme.textScale());
    }

    pub fn titleWidth(message: []const u8) i32 {
        return titleWidthAs(message, .regular);
    }

    pub fn titleWidthAs(message: []const u8, weight: Weight) i32 {
        return @as(i32, @intCast(title_font.measureSpaced(message, weight.extra()))) * theme.textScale();
    }

    pub fn titleHeight() i32 {
        return @as(i32, @intCast(title_font.height)) * theme.textScale();
    }

    /// Where a line of text sits so that its baseline is a title's, for the
    /// words set beside one.
    pub fn besideTitle(y: i32) i32 {
        return y + (@as(i32, @intCast(title_font.ascent)) - @as(i32, @intCast(ui_font.ascent))) * theme.textScale();
    }

    fn textScaled(self: Surface, face: *const Font, x: i32, y: i32, message: []const u8, color: Color, scale: i32) void {
        self.textWeighted(face, x, y, message, color, scale, .regular);
    }

    fn textWeighted(self: Surface, face: *const Font, x: i32, y: i32, message: []const u8, color: Color, scale: i32, weight: Weight) void {
        var pen = x;
        var it = codepoints(message);
        while (it.next()) |cp| {
            self.glyphScaled(face, pen, y, cp, color, scale);
            if (weight == .bold) self.glyphScaled(face, pen + scale, y, cp, color, scale);
            // Per glyph, not per cell: the interface face is proportional, and
            // advancing by the cell width would space it like a terminal. The
            // advance grows with the letters, or they overlap.
            pen += @as(i32, @intCast(face.advance(cp) + weight.extra())) * scale;
        }
    }

    /// Width of `message` in pixels, for centring and for sizing a control to
    /// its label.
    /// Measured at the size it will be drawn: every caller that centres a
    /// label or sizes a control to one asks here, so the answer has to be
    /// the answer for the screen rather than for the face.
    /// Text drawn to fit a width, cut with an ellipsis where it does not.
    ///
    /// A cell that overruns its column paints over the one beside it, which
    /// reads as two values run together rather than as one too long. So
    /// anything drawn into a measured space comes through here.
    pub fn textFitted(self: Surface, x: i32, y: i32, room: i32, message: []const u8, color: Color) void {
        self.fittedIn(ui_font, x, y, room, message, color, .regular);
    }

    /// `textFitted` at a weight.
    pub fn textFittedAs(self: Surface, x: i32, y: i32, room: i32, message: []const u8, color: Color, weight: Weight) void {
        self.fittedIn(ui_font, x, y, room, message, color, weight);
    }

    /// The same in the title face, for the words a tile states rather than
    /// the ones it labels.
    pub fn titleFitted(self: Surface, x: i32, y: i32, room: i32, message: []const u8, color: Color) void {
        self.fittedIn(title_font, x, y, room, message, color, .regular);
    }

    /// `titleFitted` at a weight.
    pub fn titleFittedAs(self: Surface, x: i32, y: i32, room: i32, message: []const u8, color: Color, weight: Weight) void {
        self.fittedIn(title_font, x, y, room, message, color, weight);
    }

    fn fittedIn(self: Surface, face: *const fontlib.Font, x: i32, y: i32, room: i32, message: []const u8, color: Color, weight: Weight) void {
        const scale = theme.textScale();
        const room_glyphs: usize = @intCast(@max(@divTrunc(room, scale), 0));
        const cut = face.fitSpaced(message, room_glyphs, weight.extra());

        self.textWeighted(face, x, y, message[0..cut.len], color, scale, weight);
        if (cut.cut) {
            const at = x + @as(i32, @intCast(face.measureSpaced(message[0..cut.len], weight.extra()))) * scale;
            self.textWeighted(face, at, y, "\u{2026}", color, scale, weight);
        }
    }

    pub fn textWidth(message: []const u8) i32 {
        return textWidthAs(message, .regular);
    }

    pub fn textWidthAs(message: []const u8, weight: Weight) i32 {
        return @as(i32, @intCast(ui_font.measureSpaced(message, weight.extra()))) * theme.textScale();
    }

    pub fn textHeight() i32 {
        return @as(i32, @intCast(ui_font.height)) * theme.textScale();
    }

    pub fn textCentred(self: Surface, area: Rect, message: []const u8, color: Color) void {
        const x = area.x + @divTrunc(area.w - textWidth(message), 2);
        const y = area.y + @divTrunc(area.h - textHeight(), 2);
        self.text(x, y, message, color);
    }
};

// ---------------------------------------------------------------------------
// Tests
//
// Small in-memory surfaces, checked pixel by pixel. The copy is the
// compositor's whole job, so where a row starts and stops is exactly what
// must not be wrong.
// ---------------------------------------------------------------------------

const testing = @import("std").testing;

const SIDE = 8;

fn flat(pixels: *[SIDE * SIDE]Color, value: Color) Surface {
    @memset(pixels, value);
    return Surface.init(pixels, SIDE, SIDE, SIDE);
}

test "a copy lands where it was placed and nowhere else" {
    var dst_pixels: [SIDE * SIDE]Color = undefined;
    var src_pixels: [SIDE * SIDE]Color = undefined;
    const dst = flat(&dst_pixels, Color.hex(0x111111));
    var src = flat(&src_pixels, Color.hex(0x999999));
    src.width = 3;
    src.height = 2;

    dst.copyFrom(src, 2, 3, .{ .x = 0, .y = 0, .w = SIDE, .h = SIDE });

    for (0..SIDE) |y| {
        for (0..SIDE) |x| {
            const inside = x >= 2 and x < 5 and y >= 3 and y < 5;
            const want: Color = if (inside) .hex(0x999999) else .hex(0x111111);
            try testing.expectEqual(want, dst_pixels[y * SIDE + x]);
        }
    }
}

test "the limit and the clip both confine a copy" {
    var dst_pixels: [SIDE * SIDE]Color = undefined;
    var src_pixels: [SIDE * SIDE]Color = undefined;
    var dst = flat(&dst_pixels, Color.hex(0x111111));
    const src = flat(&src_pixels, Color.hex(0x999999));

    dst.clip = .{ .x = 1, .y = 1, .w = 5, .h = 5 };
    dst.copyFrom(src, 0, 0, .{ .x = 3, .y = 0, .w = SIDE, .h = 4 });

    for (0..SIDE) |y| {
        for (0..SIDE) |x| {
            // Only where the placement, the limit and the clip all agree.
            const inside = x >= 3 and x < 6 and y >= 1 and y < 4;
            const want: Color = if (inside) .hex(0x999999) else .hex(0x111111);
            try testing.expectEqual(want, dst_pixels[y * SIDE + x]);
        }
    }
}

test "a copy hanging off every edge keeps to the surface" {
    var dst_pixels: [SIDE * SIDE]Color = undefined;
    var src_pixels: [SIDE * SIDE]Color = undefined;
    const dst = flat(&dst_pixels, Color.hex(0x111111));
    const src = flat(&src_pixels, Color.hex(0x999999));

    // Off the top-left and off the bottom-right: both must clamp, and a
    // negative placement must skip the right amount of the source.
    dst.copyFrom(src, -3, -3, .{ .x = 0, .y = 0, .w = SIDE, .h = SIDE });
    dst.copyFrom(src, 6, 6, .{ .x = 0, .y = 0, .w = SIDE, .h = SIDE });

    try testing.expectEqual(Color.hex(0x999999), dst_pixels[0]);
    try testing.expectEqual(Color.hex(0x999999), dst_pixels[4 * SIDE + 4]);
    try testing.expectEqual(Color.hex(0x111111), dst_pixels[5 * SIDE + 5]);
    try testing.expectEqual(Color.hex(0x999999), dst_pixels[7 * SIDE + 7]);
}

test "a surface's span is its rows by its stride in words, and only for a real shape" {
    try std.testing.expectEqual(@as(?u32, 800 * 600 * 4), spanBytes(800, 600, 800));
    // A stride wider than the row counts the padding, which the reader will
    // step over and the memory must therefore hold.
    try std.testing.expectEqual(@as(?u32, 1024 * 600 * 4), spanBytes(800, 600, 1024));

    try testing_null(spanBytes(0, 600, 800));
    try testing_null(spanBytes(800, 0, 800));
    // A stride shorter than a row would have rows overlap.
    try testing_null(spanBytes(800, 600, 799));
    // Past what a segment's size can say: four gigabytes, on any host.
    try testing_null(spanBytes(65535, 65535, 65535));
}

fn testing_null(got: ?u32) !void {
    try std.testing.expectEqual(@as(?u32, null), got);
}

test "the ground around a picture is filled, and the picture is not touched" {
    var pixels: [SIDE * SIDE]Color = undefined;
    const surface = flat(&pixels, Color.hex(0x111111));

    const whole = Rect{ .x = 0, .y = 0, .w = SIDE, .h = SIDE };
    const middle = Rect{ .x = 2, .y = 2, .w = 4, .h = 4 };
    surface.fillAround(whole, middle, Color.hex(0x999999));

    // Every corner and edge is ground.
    try testing.expectEqual(Color.hex(0x999999), pixels[0]);
    try testing.expectEqual(Color.hex(0x999999), pixels[1 * SIDE + 3]);
    try testing.expectEqual(Color.hex(0x999999), pixels[3 * SIDE + 1]);
    try testing.expectEqual(Color.hex(0x999999), pixels[3 * SIDE + 6]);
    try testing.expectEqual(Color.hex(0x999999), pixels[6 * SIDE + 3]);

    // What the picture covers is left as it was found.
    try testing.expectEqual(Color.hex(0x111111), pixels[2 * SIDE + 2]);
    try testing.expectEqual(Color.hex(0x111111), pixels[5 * SIDE + 5]);
}

test "a picture covering everything leaves no ground, and one covering nothing is all ground" {
    var pixels: [SIDE * SIDE]Color = undefined;
    const surface = flat(&pixels, Color.hex(0x111111));
    const whole = Rect{ .x = 0, .y = 0, .w = SIDE, .h = SIDE };

    surface.fillAround(whole, whole, Color.hex(0x999999));
    try testing.expectEqual(Color.hex(0x111111), pixels[0]);
    try testing.expectEqual(Color.hex(0x111111), pixels[SIDE * SIDE - 1]);

    // Nothing shown means the whole space is ground, rather than nothing
    // drawn at all: a picture that failed to load must not leave the last
    // one behind it.
    surface.fillAround(whole, .{ .x = 0, .y = 0, .w = 0, .h = 0 }, Color.hex(0x999999));
    try testing.expectEqual(Color.hex(0x999999), pixels[0]);
    try testing.expectEqual(Color.hex(0x999999), pixels[SIDE * SIDE - 1]);
}

test "a corner's rows step in as the arc says" {
    // Worked out by hand from the pixel centres: the row at the very edge
    // starts two pixels in, the next one, and then the arc has met the side.
    try testing.expectEqual(@as(i32, 2), cornerInset(4, 0));
    try testing.expectEqual(@as(i32, 1), cornerInset(4, 1));
    try testing.expectEqual(@as(i32, 0), cornerInset(4, 2));
    try testing.expectEqual(@as(i32, 0), cornerInset(4, 3));

    // A single pixel taken off the corner is the smallest round there is.
    try testing.expectEqual(@as(i32, 1), cornerInset(2, 0));
    try testing.expectEqual(@as(i32, 0), cornerInset(2, 1));

    // Nothing is rounded by a radius of nothing, and nothing outside the
    // band is inset at all.
    try testing.expectEqual(@as(i32, 0), cornerInset(0, 0));
    try testing.expectEqual(@as(i32, 0), cornerInset(4, 4));
    try testing.expectEqual(@as(i32, 0), cornerInset(4, -1));
}

test "a rounded fill takes the corners it is given and leaves the others" {
    var pixels: [SIDE * SIDE]Color = undefined;
    const surface = flat(&pixels, Color.hex(0x111111));
    const whole = Rect{ .x = 0, .y = 0, .w = SIDE, .h = SIDE };

    surface.fillRounded(whole, 2, Corners.leading, Color.hex(0x999999));

    // The two leading corners are cut away and the trailing two are not.
    try testing.expectEqual(Color.hex(0x111111), pixels[0]);
    try testing.expectEqual(Color.hex(0x111111), pixels[(SIDE - 1) * SIDE]);
    try testing.expectEqual(Color.hex(0x999999), pixels[SIDE - 1]);
    try testing.expectEqual(Color.hex(0x999999), pixels[SIDE * SIDE - 1]);

    // And the middle is filled either way.
    try testing.expectEqual(Color.hex(0x999999), pixels[(SIDE / 2) * SIDE]);
}

test "a rounded frame closes, corner to corner" {
    var pixels: [SIDE * SIDE]Color = undefined;
    const surface = flat(&pixels, Color.hex(0x111111));
    const whole = Rect{ .x = 0, .y = 0, .w = SIDE, .h = SIDE };

    surface.frameRounded(whole, 2, Corners.all, Color.hex(0x999999));

    // Every row and column of the outline has ink where the shape reaches
    // it: the corner pixel is gone, the one beside it is not.
    try testing.expectEqual(Color.hex(0x111111), pixels[0]);
    try testing.expectEqual(Color.hex(0x999999), pixels[1]);
    try testing.expectEqual(Color.hex(0x999999), pixels[SIDE]);

    // The straight runs are there, and the inside is untouched.
    try testing.expectEqual(Color.hex(0x999999), pixels[SIDE / 2]);
    try testing.expectEqual(Color.hex(0x111111), pixels[SIDE + 1]);
}

test "no corners means the plain rectangle, whatever the radius" {
    var rounded: [SIDE * SIDE]Color = undefined;
    var plain: [SIDE * SIDE]Color = undefined;
    const a = flat(&rounded, Color.hex(0x111111));
    const b = flat(&plain, Color.hex(0x111111));
    const whole = Rect{ .x = 0, .y = 0, .w = SIDE, .h = SIDE };

    a.fillRounded(whole, 3, Corners.square, Color.hex(0x999999));
    b.fill(whole, Color.hex(0x999999));
    try testing.expectEqualSlices(Color, &plain, &rounded);
}

test "a shift moves the rows that stay and leaves the uncovered band alone" {
    var pixels: [4 * 6]Color = undefined;
    for (&pixels, 0..) |*p, i| p.* = @bitCast(@as(u32, @intCast(i / 4)));
    const surface = Surface.init(&pixels, 4, 6, 4);
    const area = Rect{ .x = 0, .y = 1, .w = 4, .h = 4 };

    surface.shift(area, 2);
    // Rows 1 and 2 now hold what rows 3 and 4 did; rows 3 and 4 are the
    // band the caller paints, and still hold what they had.
    const rowOf = struct {
        fn at(s: Surface, y: i32) u32 {
            return @bitCast(s.get(0, y));
        }
    }.at;
    try std.testing.expectEqual(@as(u32, 0), rowOf(surface, 0));
    try std.testing.expectEqual(@as(u32, 3), rowOf(surface, 1));
    try std.testing.expectEqual(@as(u32, 4), rowOf(surface, 2));
    try std.testing.expectEqual(@as(u32, 5), rowOf(surface, 5));

    surface.shift(area, -1);
    // Down one: each row takes the one above it, bottom first.
    try std.testing.expectEqual(@as(u32, 3), rowOf(surface, 2));
    try std.testing.expectEqual(@as(u32, 4), rowOf(surface, 3));
    try std.testing.expectEqual(@as(u32, 0), rowOf(surface, 0));
}

test "a shift as tall as the area is nothing to move" {
    var pixels: [2 * 2]Color = @splat(@bitCast(@as(u32, 7)));
    const surface = Surface.init(&pixels, 2, 2, 2);
    surface.shift(.{ .x = 0, .y = 0, .w = 2, .h = 2 }, 2);
    try std.testing.expectEqual(@as(u32, 7), @as(u32, @bitCast(surface.get(1, 1))));
}

test "an icon beside text is centred on the capitals" {
    useLinked();
    const capital = ui_font.inkBand('H').?;
    const centre_twice = 2 * Surface.iconTopFor(0) + Surface.iconSize();
    const capital_twice: i32 = @intCast(capital.twiceMiddle());
    try std.testing.expect(@abs(centre_twice - capital_twice) <= 1);
}

test "bold is a pixel wider a glyph, and inks the column after a regular glyph's last" {
    useLinked();
    try testing.expectEqual(Surface.textWidth("Hi") + 2 * theme.textScale(), Surface.textWidthAs("Hi", .bold));

    var regular_px: [40 * 30]Color = @splat(.{});
    var bold_px: [40 * 30]Color = @splat(.{});
    const regular = Surface.init(&regular_px, 40, 30, 40);
    const bold = Surface.init(&bold_px, 40, 30, 40);
    const ink = Color{ .r = 255, .g = 255, .b = 255 };
    regular.textFittedAs(0, 0, 40, "I", ink, .regular);
    bold.textFittedAs(0, 0, 40, "I", ink, .bold);

    // The rightmost column each inks.
    const rightmost = struct {
        fn of(surface: Surface) i32 {
            var most: i32 = -1;
            for (0..30) |y| for (0..40) |x| {
                if (surface.get(@intCast(x), @intCast(y)).word() == ink.word()) most = @max(most, @as(i32, @intCast(x)));
            };
            return most;
        }
    }.of;
    try testing.expectEqual(rightmost(regular) + 1, rightmost(bold));
}
